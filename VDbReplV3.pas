unit VDbReplV3;

{ VDB v4 - REPLIKASYON (mantiksal gunluk tasima / log shipping)

  MODEL
    Birincil (primary): her commit zaten <db>.log\ altina mantiksal bir
    grup yazar (anahtar + eski/yeni deger). PUMP REPLICATION, slot
    konumundan SONRAKI tam gruplari tasima dizinine TEK TEK dosya olarak
    birakir:  <dest>\<slot>\g-<seq:020d>.vrgp
    Ikincil (standby): ayni dizinden siradaki gruplari okur, CRC dogrular,
    TEK motor islemi olarak uygular ve kendi gunlugune YENIDEN
    numaralandirarak ekler. Konum slot dosyasindadir (uygulanan son seq).

  NEDEN BOYLE
    * Sayfa imaji degil MANTIKSAL kayit tasinir: iki dugumun sayfa
      geometrisi/WAL bicimi ayni olmak zorunda degil (surum gecisi kolay).
    * Grup = tek dosya: yarim kopya CRC + atomik yeniden adlandirma ile
      ayiklanir; kesik grup UYGULANMAZ (veri kaybi yok, tekrar denenir).
    * Uygulama IDEMPOTENT: degerler MUTLAK (eski -> yeni) oldugu icin ayni
      grup iki kez uygulansa da sonuc ayni. "commit basarili, konum
      guncellenmedi" durumunda tekrar uygulamak guvenlidir.
    * Grup uygulamasi tek motor islemidir; yarim grup sizmaz.

  ILK KURULUM
    Bir slotun ILK tasimasinda birincil, en yeni taban imajini da
    <dest>\<slot>\bases\ altina kopyalar ve ayni seq ile bir TABAN isareti
    birakir. Konumu 0 olan ikincil bu tabani RESTORE eder (kendi gunlugunde
    nesil kopmasi olusur: dogru davranis, cunku gecmisi birincilin gecmisi
    degildir) ve veri gruplariyla devam eder.

  SINIRLAR (durust)
    * Tasima bir DIZIN uzerindendir (yerel disk, ag paylasimi, rsync...).
      TCP akisi bu dilimde YOK.
    * Ikincil SALT OKUNUR degildir ve otomatik split-brain korumasi yoktur;
      orada yazma yapilmamalidir.
    * Nesil kopmasi (RESTORE) tasimayi REDDETTIRIR: slot yeniden
      kurulmalidir (sessiz sapma yerine acik hata).
    * Degisim gunlugu silinirse (kirpilmaz, ama operator silebilir) aradaki
      gruplar yoktur: PUMP bosluk gorunce DURUR, atlamaz.
}

{$mode delphi}{$H+}

interface

uses
  SysUtils, Classes, VDbBackendApi, VDbChangeLog, VDbCrc32, VDbSync,
  VDbCryptoTypes, VDbCryptoRandom, VDbCryptoCore
  {$IFDEF WINDOWS}, Windows{$ENDIF}
  {$IFDEF UNIX}, BaseUnix{$ENDIF};

const
  VDBREPL_DIR_SUFFIX = '.repl';
  VDBREPL_MAGIC      = LongWord($31475256);  // 'VRG1'
  VDBREPL_VER        = 1;                    // sifresiz tasima (ESKI)
  VDBREPL_VER_ENC    = 2;                    // kimlik dogrulamali sifreli (ESKI)
  { v3: kimlik bagli tasima. Baslik 64 baytlik cekirdek + 320 baytlik
    kimlik blogu. Kimlik blogu DbId + slot adini tasir ve baslik CRC'sine
    ek olarak kendi IdCrc'si ile korunur; sifreli modda MAC zaten tum
    basligi kapsar. Eski v1/v2 dosyalari KIMLIK TASIMADIGI icin reddedilir
    (slot yeniden kurulur); sessizce kabul etmek baglamayi anlamsiz kilardi. }
  { SK19-04: v3'te taban adi (BaseName) BAYTLARI MAC kapsami disindaydi;
    yalniz uzunlugu baslikta korunuyordu. Ayni uzunlukta ad ikame edilerek
    MAC bozulmadan yanlis taban imajina yonlendirilebiliyordu. v4'te ad
    baytlari MAC/AAD girdisine girer. Eski v3 dosyalari REDDEDILIR (slot
    yeniden kurulmali); sessiz kabul MAC'in anlamini korumazdi. }
  VDBREPL_VER_ID_V3  = 3;                    // kimlik bagli (ad MAC kapsami disi)
  VDBREPL_VER_ID     = 4;                    // kimlik bagli + ad MAC kapsaminda
  VDBREPL_HDR        = 64;                   // v1/v2 cekirdek baslik
  VDBREPL_HDR_ID     = 384;                  // v3: 64 + 320 kimlik blogu
  VDBREPL_ID_OFF     = 64;                   // kimlik blogu baslangici
  VDBREPL_ID_DBID    = 64;                   // +0 : DbId (QWord)
  VDBREPL_ID_SLOTLEN = 72;                   // +8 : slot adi uzunlugu (U32)
  VDBREPL_ID_CRC     = 76;                   // +12: kimlik blogu CRC (U32)
  VDBREPL_ID_SLOT    = 80;                   // +16: slot adi (256 bayt)
  VDBREPL_ID_SLOTMAX = 255;
  VDBREPL_BATCH      = 256;                  // tek PUMP'ta azami grup
  VDBREPL_MAX_DATA   = 128 * 1024 * 1024;    // VDBLOG_GROUP_MAX ile ayni
  VDBREPL_MAX_NAME   = 255;
  VDBREPL_LOCK_MS    = 5000;

{$IFDEF WINDOWS}
  { Bu FPC surumunun windows biriminde MOVEFILE_WRITE_THROUGH bildirilmemis
    ("Identifier not found"); Win32 API degeri dogrudan tanimlanir. }
  VDBREPL_MOVEFILE_WRITE_THROUGH = $00000008;
{$ENDIF}

type
  TVdbReplRole = (vrrNone, vrrPrimary, vrrStandby);

  TVdbReplSlotInfo = record
    Name: string;
    Dest: string;         // tasima dizini (birincil: hedef, ikincil: kaynak)
    Role: TVdbReplRole;
    { RPL-03: rol ile "kosuyor" ayridir. STOP bir standby'de ROLU korur
      (salt-okunur kalir) ama Running=False yapar. Eski slot dosyalarinda
      bu anahtar yoktur; yuklemede Role<>vrrNone ise True varsayilir. }
    Running: Boolean;
    Epoch: QWord;         // monoton artan replikasyon devri (fencing)
    { v3: bu slotun KAYNAK veritabani kimligi (ikincil taraf). 0 = henuz
      ogrenilmedi; ilk basarili grupta bir kez baglanir (TOFU) ve sonra
      TUM gruplar bu DbId ile eslesmek zorundadir. }
    SourceDbId: QWord;
    LastSeq: Int64;       // tasinan (birincil) / uygulanan (ikincil) son seq
    LastTsMs: Int64;
    Shipped: Int64;       // birincil: tasinan grup sayisi (toplam)
    Applied: Int64;       // ikincil: uygulanan grup sayisi (toplam)
    UpdatedMs: Int64;
    LastMsg: string;
  end;

  TVdbReplSlotArray = array of TVdbReplSlotInfo;

  { R-61: gecikme/saglik tanisi. Sayilar gercek kaynaktan turetilir; esik
    veya otomatik karar YOKTUR. Yorum operatorundur (bkz.
    docs/engineering/REPLICATION_OPERATIONS.md).
      - Birincil: KaynakSeq = yerel degisim gunlugunun en buyuk seq'i
        (henuz tasinmamis kayitlar dahil), YerelSeq = tasinan son seq.
      - Ikincil:  KaynakSeq = tasima dizinindeki en buyuk grup seq'i,
        YerelSeq = uygulanan son seq.
    GapSeqs = KaynakSeq - YerelSeq (0'dan kucuk olamaz). }
  { SK19-08: vhsDegraded, "slot calisiyor gorunuyor ama gunluk/tasima zinciri
    SAGLIKLI DEGIL" durumudur. Eski kod yalniz seq farkina bakiyordu; ChangeLog
    yazimi basarisiz olsa bile State=vhsCurrent raporlanabiliyordu. }
  TVdbReplHealthState = (vhsNoSlot, vhsStopped, vhsNoTransport,
    vhsBacklog, vhsCurrent, vhsDegraded);

  TVdbReplHealth = record
    Name: string;
    Role: TVdbReplRole;
    Running: Boolean;
    Epoch: QWord;
    State: TVdbReplHealthState;
    SourceSeq: Int64;         // -1 = bilinmiyor / henuz yok
    LocalSeq: Int64;          // -1 = bilinmiyor
    GapSeqs: Int64;           // -1 = hesaplanamadi
    NewestGroupAgeMs: Int64;  // -1 = tasima dosyasi yok / bilinmiyor
    { SK19-08: mimari yetenek ile RUNTIME sagligi ayri alanlardir.
      Supported = gunluk nesnesi var (ReplSupported). Healthy = simdi
      yazilabilir/saglikli. GapAt = tasima zincirindeki ilk eksik seq
      (0 = bosluk yok). NeedsReseed = slot ilerleyemez, yeniden kurulmali. }
    Supported: Boolean;
    Healthy: Boolean;
    GapAt: Int64;
    GapDetected: Boolean;
    NeedsReseed: Boolean;
    LogProblem: string;
  end;

  { R-62: ack'e bagli budama sonucu. Sayilar GERCEK silmeden gelir; kismi
    silme olabilir (basarisizlikta AMsg nedeni soyler, sayilar yapilani
    gosterir). AckSeq = budamaya esas alinan (sinirlanmis) ikincil konumu. }
  TVdbReplPruneResult = record
    AckSeq: Int64;
    DroppedGroups: Integer;    // tasima dizininden silinen grup dosyasi
    DroppedSegments: Integer;  // kaynak degisim gunlugunden silinen segment
    DroppedBaseFiles: Integer;
    BytesFreed: Int64;
  end;

  { Backend'in replikasyon icin SAGLADIGI ozel yetenek. IVdbBackend'e metot
    EKLENMEZ; yalnizca bu unit'in ihtiyac duydugu anahtar/rol/durabilite
    kontrolleri bu arayuzle alinir. }
  IVdbReplHost = interface
    ['{7C0B1E44-9A1D-4F0B-9C11-2A5E3D4F6A01}']
    function ReplLogKey: TBytes;
    { v3: veritabani kimligi (meta sayfadaki DbId). Kimlik bagli tasimada
      grup basligindaki DbId ile karsilastirilir. }
    function ReplDbId: QWord;
    procedure ReplEnsureDurableLog;
    { R-62: budama oncesi TAZE taban alir (checkpoint + base imaji). Boylece
      budanan onek bir tabanla KAPSANIR; PITR zinciri kirilmaz. }
    procedure ReplEnsureLogBase;
    procedure ReplSetApply(AValue: Boolean);
    procedure ReplSetRole(ARole: TVdbReplRole; AEpoch: QWord);
    procedure ReplGetRole(out ARole: TVdbReplRole; out AEpoch: QWord);
  end;

{ <db>.repl dizini. }
function VdbReplSlotDir(const ADbPath: string): string;
function VdbReplCreate(ABe: IVdbBackend; const AName: string;
  out AMsg: string): Boolean;
function VdbReplDrop(ABe: IVdbBackend; const AName: string;
  out AMsg: string): Boolean;
function VdbReplList(ABe: IVdbBackend): TVdbReplSlotArray;
function VdbReplStart(ABe: IVdbBackend; AIsPrimary: Boolean;
  const AName, ADest: string; out AMsg: string): Boolean;
function VdbReplStop(ABe: IVdbBackend; out AMsg: string): Boolean;
{ Tek adim: birincilse grup tasir, ikincilse grup uygular.
  ABaseInstalled: bu adimda taban imaji RESTORE edildi (sema onbellegi
  gecersizdir; cagiran ReloadSchema yapmali). }
function VdbReplPump(ABe: IVdbBackend; out ACount: Int64;
  out ABaseInstalled: Boolean; out AMsg: string): Boolean;
function VdbReplStatus(ABe: IVdbBackend; out AInfo: TVdbReplSlotInfo): Boolean;
{ R-61: gecikme/saglik tanisi (SALT OKUNUR; hicbir sey yazmaz). False =
  raporlanacak slot yok ya da tasima yolu guvenlik denetiminden gecmedi
  (AMsg nedeni soyler). Basariliysa AInfo doldurulur ve State yorumlanir. }
function VdbReplHealth(ABe: IVdbBackend; out AInfo: TVdbReplHealth;
  out AMsg: string): Boolean;
{ R-62: ACK'E BAGLI BUDAMA. Yalniz etkin BIRINCIL slotta, ikincilin imzali
  konum bildirimi (ack) dogrulandiktan sonra calisir; ack yok/gecersizse
  HICBIR SEY silinmez. Tasima dizininde en kucuk seq (taban isareti) ve
  ack'ten yeni her grup korunur; kaynak gunlukte en yeni taban korunur.
  Otomatik degildir: operator acikca cagirir (REPLICATION_OPERATIONS.md). }
function VdbReplPrune(ABe: IVdbBackend; out AResult: TVdbReplPruneResult;
  out AMsg: string): Boolean;
{ v3: bu veritabaninin replikasyon kimligi (0 = alinamadi). Bagli tasimada
  grup basligi bu degerle karsilastirilir. }
function VdbReplDbId(ABe: IVdbBackend): QWord;
{ SK19-05: YALNIZ TEST kancalari. Uretimde bos/False kalir.
  VdbReplDebugFixedNonce: 16 bayt ise tasima nonce'u HEP bu deger olur
    (tekrar uretimi zorlamak icin).
  VdbReplDebugFailNonceRandom: True ise CSPRNG cagrisi basarisiz sayilir
    -> yazim fail-closed durur (sabit/zayif nonce ile DEVAM EDILMEZ). }
var
  VdbReplDebugFixedNonce: TBytes;
  VdbReplDebugFailNonceRandom: Boolean;
{ v3 teshis (test kapisi): tasima yolu guvenlik yardimcilari. }
function VdbDebugPathInsideDir(const ADir, APath: string): Boolean;
function VdbDebugRejectReparse(const APath: string; out AErr: string): Boolean;
{ SK19-09: kilit sahibi surec canliligi test/tani kancalari. Uretimde de
  AYNI guvenli davranisi gosterir: platform destegi, canlilik ve Linux
  surec baslangic kimligi. }
function VdbReplDebugPidTakeoverSupported: Boolean;
function VdbReplDebugPidAlive(const APid: LongWord): Boolean;
function VdbReplDebugProcStartToken(const APid: LongWord): string;
{ SK19-10: YALNIZ TEST kancasi. 0=normal; 1=owner dosyasi olusturma,
  2=yazma, 3=flush, 4=atomik yeniden adlandirma hatasi enjekte eder.
  Kilit sahip dosyasi yazilamazsa ACQUIRE BASARISIZ olmali ve kilit dizini
  guvenle geri alinmalidir; sahipsiz kilit birakilmaz. }
var
  VdbReplDebugFaultLockOwner: Integer;
{ Ikincil -> birincil terfi: devri (epoch) artirir, yazma kilidini kaldirir.
  SK19-11: Epoch TEK BASINA disal fencing DEGILDIR. Eski birincil ag
  bolunmesi sirasinda hala yazabiliyorsa yeni devri gormeden yerel yazmayi
  surdurebilir. Bu yuzden terfi yalnizca operatorun "eski birincil
  durduruldu" onayini TASIYAN VdbReplPromoteFenced ile yapilir; onay
  <db>.repl/fence.log dosyasina denetim kaydi olarak yazilir.
  Onaysiz VdbReplPromote cagrisi REDDEDILIR (sessizce terfi ETMEZ). }
function VdbReplPromoteFenced(ABe: IVdbBackend; const AFenceEvidence: string;
  out AMsg: string): Boolean;
function VdbReplPromote(ABe: IVdbBackend; out AMsg: string): Boolean;
{ Kalici rol politikasi (<db>.repl\\mode). Backend acilista bunu okur. }
{ SK19-07: politika okumasi UC DURUMLUDUR ve bozuk dosya SESSIZCE
  "rol yok" SAYILMAZ.
    vrpMissing = politika hic kurulmamis (mevcut davranis korunur),
    vrpValid   = dosya dogrulandi (rol + epoch guvenilir),
    vrpCorrupt = dosya var ama gecersiz -> cagiran FAIL-CLOSED davranir.
  Eski surum, yinelenen/bilinmeyen alan, eksik role/epoch, gecersiz rol,
  bozuk epoch ve CRC uyusmazligi bu durumun sebepleridir. }
type
  TVdbReplPolicyState = (vrpMissing, vrpValid, vrpCorrupt);

function VdbReplReadPolicy(const ADbPath: string; out ARole: TVdbReplRole;
  out AEpoch: QWord; out AErr: string): TVdbReplPolicyState;

implementation

const
  VDBREPL_KIND_DATA = 0;
  VDBREPL_KIND_BASE = 1;
  { v3: sifreli tasima ayri bir surum numarasi degil, basliktaki bayraktir.
    Bit0 taban grubunun "nesil kopmasi (RESTORE)" isaretidir; bit1 sifreleme
    (nonce+MAC govdesi vardir) demektir. Boylece tek surum (v3) hem sifresiz
    hem sifreli tasimayi TASIR ve okuyucu bunu basliktan anlar. }
  VDBREPL_FLAG_GENBREAK = 1;
  VDBREPL_FLAG_ENC      = 2;
  { SK19-05: tasima nonce uretimi (CSPRNG + tekrar korumasi). }
  VDBREPL_NONCE_TRIES   = 8;
  VDBREPL_NONCE_RECENT  = 1024;

type
  TVdbReplHdr = record
    Seq: Int64;
    TsMs: Int64;
    Kind: LongWord;
    Flags: LongWord;
    Gen: LongWord;
    DataLen: LongWord;
    DataCrc: LongWord;
    NameLen: LongWord;
    Epoch: QWord;
    DbId: QWord;          // v3: kaynak veritabani kimligi (0 = eski surum)
    SlotName: string;     // v3: kaynak slot adi
    BaseName: string;
  end;

{ ------------------------------------------------------------ yardimcilar }

procedure PutU32(var B: TBytes; Pos: Integer; V: LongWord);
begin
  Move(V, B[Pos], 4);
end;

function ReadU32(const B: TBytes; Pos: Integer): LongWord;
begin
  Move(B[Pos], Result, 4);
end;

procedure PutI64(var B: TBytes; Pos: Integer; V: Int64);
begin
  Move(V, B[Pos], 8);
end;

function ReadI64(const B: TBytes; Pos: Integer): Int64;
begin
  Move(B[Pos], Result, 8);
end;

function VdbReplSlotDir(const ADbPath: string): string;
begin
  Result := ADbPath + VDBREPL_DIR_SUFFIX;
end;

{ InterLockedIncrement `var LongInt` ister; sayac da LongInt tutulur
  (LongWord ile "Call by var ... Got LongWord expected LongInt" hatasi). }
var
  GReplTmpCounter: LongInt = 0;
  { SK19-05: son uretilen tasima nonce'larinin ozet halkasi; ayni nonce
    iki kez yazilmaz. Yalniz surec belleginde tutulur (yeniden baslatmada
    bosalir; CSPRNG zaten taze deger uretir). }
  GReplNonceRing: array[0..VDBREPL_NONCE_RECENT - 1] of QWord;
  GReplNoncePos: Integer = 0;
  GReplNonceCount: Integer = 0;

function ReplTempName(const APath: string): string;
begin
  { SKILL16: tek uygulama VDbSync.VDbTempPath. Replikasyon icin davranis
    ayni: <yol>.<pid>.<sayac>.tmp. }
  Result := VDbTempPath(APath);
end;

{ Gercek atomik yer degistirme: hedef HER ZAMAN ya eski ya yeni TAM dosyadir.
  SKILL16: tek uygulama VDbSync.VDbReplaceFile (Windows'da
  MoveFileEx(REPLACE_EXISTING|WRITE_THROUGH), POSIX'te rename()). }
function ReplReplaceFile(const ATmp, ADst: string): Boolean;
begin
  Result := VDbReplaceFile(ATmp, ADst);
end;

function ReplHostOf(ABe: IVdbBackend): IVdbReplHost;
begin
  if not Supports(ABe, IVdbReplHost, Result) then
    Result := nil;
end;

function ReplLogKeyOf(ABe: IVdbBackend): TBytes;
var
  H: IVdbReplHost;
begin
  Result := nil;
  H := ReplHostOf(ABe);
  if H <> nil then
    Result := H.ReplLogKey;
end;

function ReplLabel(const S: string): TBytes;
begin
  Result := nil;
  SetLength(Result, Length(S));
  if Length(S) > 0 then
    Move(S[1], Result[0], Length(S));
end;

function ReplTransportKeyOf(const ALogKey: TBytes): TBytes;
var
  master: TBytes;
begin
  Result := nil;
  if Length(ALogKey) = 0 then Exit;
  if Length(ALogKey) <= 64 then
    master := ALogKey
  else
    master := VDbSha256(ALogKey);
  Result := VDbHmacSha256(master, ReplLabel('VDBREPL-TRANSPORT-v1'));
end;

{ --- R-62: ikincil konum bildirimi (ack) --------------------------------- }

function ReplRejectReparse(const APath: string; out AErr: string): Boolean; forward;

function ReplFileSize(const APath: string): Int64;
var
  f: TFileStream;
begin
  Result := 0;
  try
    f := TFileStream.Create(APath, fmOpenRead or fmShareDenyNone);
    try
      Result := f.Size;
    finally
      f.Free;
    end;
  except
    Result := 0;
  end;
end;

function ReplHexOf(const B: TBytes): string;
const
  HEX: array[0..15] of Char = '0123456789abcdef';
var
  i: Integer;
begin
  SetLength(Result, Length(B) * 2);
  for i := 0 to High(B) do
  begin
    Result[i * 2 + 1] := HEX[B[i] shr 4];
    Result[i * 2 + 2] := HEX[B[i] and $0F];
  end;
end;

{ Alanlar '|' ile ayrilir; slot adi [A-Za-z0-9_-] oldugundan ayirici
  belirsizligi yoktur, seq/dbid sayisaldir. }
function AckMacInput(const ASlot: string; ADbId: QWord; ASeq: Int64): TBytes;
begin
  Result := ReplLabel('VDBREPL-ACK-v1|' + ASlot + '|' +
    UIntToStr(ADbId) + '|' + IntToStr(ASeq));
end;

function AckMacOf(const AKey: TBytes; const ASlot: string; ADbId: QWord;
  ASeq: Int64): string;
begin
  Result := ReplHexOf(VDbHmacSha256(AKey, AckMacInput(ASlot, ADbId, ASeq)));
end;

function AckPathOf(const ASlotDir: string): string;
begin
  Result := IncludeTrailingPathDelimiter(ASlotDir) + 'ack';
end;

{ SK19-11: terfi (PROMOTE) icin operatorun "eski birincil durduruldu"
  onayinin DENETIM kaydi. Bu bir dogrulama degildir: sistem disal fencing
  yapamaz; kayit, onayin kim tarafindan ve hangi devirde verildigini
  sonradan denetlenebilir kilar. }
function FenceLogPathOf(const ADbPath: string): string;
begin
  Result := IncludeTrailingPathDelimiter(VdbReplSlotDir(ADbPath)) + 'fence.log';
end;

{ Denetim satiri TEK satir olmali: kontrol karakterleri bosluga cevrilir,
  uzunluk sinirlanir. Boylece kanit metni dosya bicimini bozamaz. }
function FenceSafeText(const AText: string): string;
var
  i, n: Integer;
begin
  n := Length(AText);
  if n > 400 then n := 400;
  SetLength(Result, n);
  for i := 1 to n do
    if AText[i] < ' ' then
      Result[i] := ' '
    else
      Result[i] := AText[i];
end;

function WriteFenceRecord(const ADbPath, ASlot: string; AEpoch: QWord;
  const AEvidence: string; out AErr: string): Boolean;
var
  path, line: string;
  f: TFileStream;
begin
  Result := False;
  AErr := '';
  path := FenceLogPathOf(ADbPath);
  line := 'vdb.repl.fence=1 epoch=' + UIntToStr(AEpoch) +
    ' slot=' + ASlot + ' at_ms=' + IntToStr(VdbLogNowMs) +
    ' evidence=' + FenceSafeText(AEvidence) + LineEnding;
  try
    if not ForceDirectories(ExtractFileDir(path)) then
    begin
      AErr := 'fencing kayit dizini olusturulamadi';
      Exit;
    end;
    if FileExists(path) then
      f := TFileStream.Create(path, fmOpenReadWrite)
    else
      f := TFileStream.Create(path, fmCreate);
    try
      f.Seek(0, soEnd);
      f.WriteBuffer(line[1], Length(line));
      VDbFlushStream(f);
    finally
      f.Free;
    end;
    Result := True;
  except
    on E: Exception do
      AErr := E.Message;
  end;
end;

{ Ikincil, KALICI olarak uyguladigi konumu birincile imzali bildirir.
  Birincil budamayi yalniz bu dosyaya guvenerek yapar.
  Anahtar yoksa (sifresiz DB) bos anahtar kullanilir: o durumda tasima
  yolu zaten "guvenilir kanal" varsayimidir; belge bunu acikca soyler. }
function WriteAck(ABe: IVdbBackend; const S: TVdbReplSlotInfo;
  ASeq: Int64; out AErr: string): Boolean;
var
  dir, dst, tmp, txt: string;
  f: TFileStream;
  key: TBytes;
begin
  Result := False;
  AErr := '';
  if S.Dest = '' then
  begin
    AErr := 'ack: tasima dizini bos';
    Exit;
  end;
  dir := IncludeTrailingPathDelimiter(S.Dest) + S.Name;
  ForceDirectories(dir);
  dst := AckPathOf(dir);
  key := ReplTransportKeyOf(ReplLogKeyOf(ABe));
  txt := 'vdb.repl.ack=1' + LineEnding +
    'slot=' + S.Name + LineEnding +
    'source_db_id=' + UIntToStr(S.SourceDbId) + LineEnding +
    'seq=' + IntToStr(ASeq) + LineEnding +
    'mac=' + AckMacOf(key, S.Name, S.SourceDbId, ASeq) + LineEnding;
  tmp := ReplTempName(dst);
  try
    f := TFileStream.Create(tmp, fmCreate);
    try
      f.WriteBuffer(txt[1], Length(txt));
      VDbFlushStream(f);
    finally
      f.Free;
    end;
  except
    on E: Exception do
    begin
      SysUtils.DeleteFile(tmp);
      AErr := 'ack yazilamadi: ' + E.Message;
      Exit;
    end;
  end;
  Result := ReplReplaceFile(tmp, dst);
  if Result then
    VDbFlushDir(dir)
  else
  begin
    SysUtils.DeleteFile(tmp);
    AErr := 'ack yerine konulamadi: ' + dst;
  end;
end;

{ Birincil tarafi: ack'i OKUR ve DOGRULAR. Herhangi bir uyusmazlik acik
  hatadir; cagiran (VdbReplPrune) bu durumda HICBIR SEY silmez. }
function ReadAck(const ASlotDir, ASlot: string; AExpectedDbId: QWord;
  const AKey: TBytes; out ASeq: Int64; out AErr: string): Boolean;
var
  L: TStringList;
  i, p: Integer;
  k, v, ver, mac, expMac: string;
  dbid: QWord;
  haveSeq: Boolean;
begin
  Result := False;
  ASeq := 0;
  AErr := '';
  if not ReplRejectReparse(AckPathOf(ASlotDir), AErr) then Exit;
  if not FileExists(AckPathOf(ASlotDir)) then
  begin
    AErr := 'ack yok: ikincil henuz konum bildirmedi';
    Exit;
  end;
  ver := '';
  mac := '';
  dbid := 0;
  haveSeq := False;
  L := TStringList.Create;
  try
    try
      L.LoadFromFile(AckPathOf(ASlotDir));
    except
      on E: Exception do
      begin
        AErr := 'ack okunamadi: ' + E.Message;
        Exit;
      end;
    end;
    for i := 0 to L.Count - 1 do
    begin
      p := Pos('=', L[i]);
      if p <= 1 then Continue;
      k := Copy(L[i], 1, p - 1);
      v := Copy(L[i], p + 1, Length(L[i]) - p);
      if k = 'vdb.repl.ack' then ver := v
      else if k = 'slot' then
      begin
        if v <> ASlot then
        begin
          AErr := 'ack slot uyusmuyor: ' + v;
          Exit;
        end;
      end
      else if k = 'source_db_id' then dbid := StrToQWordDef(v, 0)
      else if k = 'seq' then
      begin
        ASeq := StrToInt64Def(v, -1);
        haveSeq := True;
      end
      else if k = 'mac' then mac := v;
    end;
  finally
    L.Free;
  end;
  if ver <> '1' then
  begin
    AErr := 'ack surumu desteklenmiyor: ' + ver;
    Exit;
  end;
  if AExpectedDbId = 0 then
  begin
    AErr := 'birincil veritabani kimligi yok';
    Exit;
  end;
  if dbid <> AExpectedDbId then
  begin
    AErr := 'ack kaynak kimligi uyusmuyor (beklenen ' +
      UIntToStr(AExpectedDbId) + ', gelen ' + UIntToStr(dbid) + ')';
    Exit;
  end;
  if (not haveSeq) or (ASeq < 0) then
  begin
    AErr := 'ack seq gecersiz';
    Exit;
  end;
  expMac := AckMacOf(AKey, ASlot, dbid, ASeq);
  if LowerCase(mac) <> expMac then
  begin
    AErr := 'ack imzasi gecersiz';
    Exit;
  end;
  Result := True;
end;

function ReplHostName: string;
{$IFDEF WINDOWS}
var
  buf: array[0..MAX_COMPUTERNAME_LENGTH + 1] of Char;
  n: DWORD;
begin
  n := SizeOf(buf);
  Result := '';
  if GetComputerName(PChar(@buf[0]), n) then
    Result := string(AnsiString(PAnsiChar(@buf[0])));
end;
{$ELSE}
var
  u: utsname;
begin
  Result := '';
  FillChar(u, SizeOf(u), 0);
  if fpUname(u) = 0 then
    Result := string(AnsiString(PAnsiChar(@u.nodename[0])));
end;
{$ENDIF}

{ SK19-09: baslangic kimligi ReplPidAlive'dan once bildirilir. }
function ReplProcStartToken(const APid: LongWord): string; forward;

{ Surec yasiyor mu? Yanlis cevap GUVENLI yone kacar: emin degilsek
  "yasiyor" deriz, kilidi ASLA bozmayiz.

  SK19-09: "/proc" VARSAYIMI KALDIRILDI. UNIX'te POSIX kill(pid, 0)
  kullanilir: 0 -> canli, EPERM -> canli (baska kullanici), ESRCH -> olu,
  diger hata -> belirsiz, guvenli yon "canli". Boylece /proc bulunmayan
  UNIX sistemlerinde canli surec yanlislikla "olu" sayilmaz. Ayrica Linux'ta
  surec baslangic kimligi (starttime) okunur; PID yeniden kullanimi ancak
  bu kimlikle ayirt edilebilir. }
function ReplPidAlive(const APid: LongWord; out AToken: string): Boolean;
{$IFDEF WINDOWS}
var
  h: THandle;
  code: DWORD;
begin
  Result := False;
  AToken := '';
  if APid = 0 then Exit;
  h := OpenProcess(PROCESS_QUERY_INFORMATION, False, APid);
  if h = 0 then
  begin
    { Erisim reddedildiyse surec vardir (baska kullanici hesabi). }
    Result := (GetLastError = ERROR_ACCESS_DENIED);
    Exit;
  end;
  try
    if GetExitCodeProcess(h, code) then
      Result := (code = STILL_ACTIVE);
  finally
    CloseHandle(h);
  end;
end;
{$ELSE}
var
  err: cint;
begin
  Result := False;
  AToken := '';
  if APid = 0 then Exit;
  if fpKill(APid, 0) = 0 then
    Result := True
  else
  begin
    err := fpGetErrno;
    if err = ESysEPERM then
      Result := True          // surec var, sinyal yetkisi yok (baska kullanici)
    else if err = ESysESRCH then
      Result := False         // boyle bir surec yok: olu
    else
      Result := True;         // belirsiz: guvenli yon
  end;
  if Result then AToken := ReplProcStartToken(APid);
end;
{$ENDIF}

{ SK19-09: otomatik stale-lock devralma yalniz gercek surec canliligi
  sorgulanabilen platformlarda aciktir. Desteklenmeyen platformda kalici
  kilit, iki yazarli bozulmadan iyidir. }
function ReplPidTakeoverSupported: Boolean;
begin
{$IFDEF WINDOWS}
  Result := True;
{$ELSE}
  {$IFDEF UNIX}
  Result := True;
  {$ELSE}
  Result := False;
  {$ENDIF}
{$ENDIF}
end;

{ SK19-09: Linux surec baslangic kimligi = /proc/<pid>/stat alan 22
  (starttime, sistem acilisindan beri tik). /proc yoksa bos doner; bos
  kimlik "yeniden kullanim ayirt edilemez" demektir ve kilit KIRILMAZ.
  comm alani bosluk/parantez tasiyabildigi icin SON ')' sonrasi sayilir:
  state=1, ppid=2, ... starttime=20. }
function ReplProcStartToken(const APid: LongWord): string;
{$IFDEF LINUX}
var
  path, txt: string;
  f: TFileStream;
  buf: array[0..4095] of AnsiChar;
  n, p, i, tok: Integer;
begin
  Result := '';
  if APid = 0 then Exit;
  path := '/proc/' + IntToStr(APid) + '/stat';
  if not FileExists(path) then Exit;
  txt := '';
  try
    f := TFileStream.Create(path, fmOpenRead or fmShareDenyNone);
    try
      n := f.Read(buf, SizeOf(buf));
      if n > 0 then SetString(txt, PAnsiChar(@buf[0]), n);
    finally
      f.Free;
    end;
  except
    Exit;
  end;
  p := 0;
  for i := Length(txt) downto 1 do
    if txt[i] = ')' then
    begin
      p := i;
      Break;
    end;
  if p <= 0 then Exit;
  tok := 0;
  i := p + 1;
  while i <= Length(txt) do
  begin
    while (i <= Length(txt)) and (txt[i] = ' ') do Inc(i);
    if i > Length(txt) then Break;
    Inc(tok);
    if tok = 20 then
    begin
      Result := '';
      while (i <= Length(txt)) and (txt[i] <> ' ') do
      begin
        Result := Result + txt[i];
        Inc(i);
      end;
      Exit;
    end;
    while (i <= Length(txt)) and (txt[i] <> ' ') do Inc(i);
  end;
end;
{$ELSE}
begin
  Result := '';
end;
{$ENDIF}

function VdbReplDebugPidTakeoverSupported: Boolean;
begin
  Result := ReplPidTakeoverSupported;
end;

function VdbReplDebugPidAlive(const APid: LongWord): Boolean;
var
  tok: string;
begin
  Result := ReplPidAlive(APid, tok);
end;

function VdbReplDebugProcStartToken(const APid: LongWord): string;
begin
  Result := ReplProcStartToken(APid);
end;

{ SK19-09: owner.txt bicimi: "<pid> <ms> <makine> [<baslangic kimligi>]".
  4. alan istege baglidir: eski kilit dosyalarinda yoktur. Eksik kimlik
  "PID yeniden kullanimi ayirt edilemez" demektir; canli pid KIRILMAZ. }
function ReplParseOwner(const ATxt: string; out APid: LongWord;
  out AHost, AToken: string): Boolean;
var
  txt, tok: string;
  i, n: Integer;
  toks: array[0..3] of string;
begin
  Result := False;
  APid := 0;
  AHost := '';
  AToken := '';
  txt := Trim(ATxt);
  n := 0;
  i := 1;
  while (i <= Length(txt)) and (n < 4) do
  begin
    while (i <= Length(txt)) and (txt[i] = ' ') do Inc(i);
    if i > Length(txt) then Break;
    tok := '';
    while (i <= Length(txt)) and (txt[i] <> ' ') do
    begin
      tok := tok + txt[i];
      Inc(i);
    end;
    toks[n] := tok;
    Inc(n);
  end;
  if n < 3 then Exit;
  APid := LongWord(StrToInt64Def(toks[0], 0));
  if APid = 0 then Exit;
  AHost := toks[2];
  if AHost = '' then Exit;
  if n >= 4 then AToken := toks[3];
  Result := True;
end;

{ Oldurulmus bir surecden kalan kilit dizinini devralir.

  GUVENLIK: kilit yalniz AYNI makinede ve sahibi OLU ise bozulur. Farkli
  makineden gelen bir kilit (ag paylasimi) asla bozulmaz: oradaki pid
  yerel pid ile karisir ve iki yazar olusurdu. Sahip bilgisi okunamiyorsa
  da bozulmaz; kalici kilit, iki yazarli bozulmadan iyidir.

  Atomiklik: dizin benzersiz bir ada rename edilir; rename'i kazanan tek
  surec temizler, kaybeden beklemede kalir. }
function ReplTryBreakStaleLock(const ALockDir, AHost: string): Boolean;
var
  ownerPath, txt, hostStr, recTok, curTok, stale: string;
  f: TFileStream;
  buf: array[0..511] of AnsiChar;
  n: Integer;
  pid: LongWord;
begin
  Result := False;
  if AHost = '' then Exit;
  if not ReplPidTakeoverSupported then Exit;
  ownerPath := IncludeTrailingPathDelimiter(ALockDir) + 'owner.txt';
  if not FileExists(ownerPath) then Exit;
  txt := '';
  try
    f := TFileStream.Create(ownerPath, fmOpenRead or fmShareDenyNone);
    try
      n := f.Read(buf, SizeOf(buf));
      if n > 0 then SetString(txt, PAnsiChar(@buf[0]), n);
    finally
      f.Free;
    end;
  except
    Exit;
  end;
  if not ReplParseOwner(txt, pid, hostStr, recTok) then Exit;
  { Ayni pid: bu surec icindeki baska bir thread kilidi tutuyor. }
  if pid = LongWord(GetProcessID) then Exit;
  if not SameText(hostStr, AHost) then Exit;
  if ReplPidAlive(pid, curTok) then
  begin
    { SK19-09: surec CANLI. Yalnizca kayitli ve simdiki baslangic kimligi
      IKISI DE varsa ve FARKLIysa PID yeniden kullanilmistir: eski sahip
      kesin OLUDUR, kilit guvenle devralinir. Kimlik eksikse (eski kilit
      dosyasi, /proc yok) yeniden kullanim ayirt EDILEMEZ -> kilit KIRILMAZ. }
    if (recTok = '') or (curTok = '') or (recTok = curTok) then Exit;
  end;
  stale := ALockDir + '.stale.' + IntToStr(GetProcessID) + '.' +
    IntToStr(VdbLogNowMs);
  if not SysUtils.RenameFile(ALockDir, stale) then Exit;
  SysUtils.DeleteFile(IncludeTrailingPathDelimiter(stale) + 'owner.txt');
  RemoveDir(stale);
  Result := True;
end;

function ReplLockAbandon(const ALockDir, ATmpFile: string; out AErr: string): Boolean;
var
  alt: string;
begin
  AErr := '';
  if ATmpFile <> '' then SysUtils.DeleteFile(ATmpFile);
  SysUtils.DeleteFile(IncludeTrailingPathDelimiter(ALockDir) + 'owner.txt');
  if RemoveDir(ALockDir) then Exit(True);
  { Dizin silinemiyorsa (acik tutamak/izin) kilit YOLUNU bosalt: kalinti
    dizin erisilemez bir ada tasinir, yeni sahip normal yoldan alabilir.
    Kalinti dizin sahipsizdir ve otomatik devralmayi etkilemez. }
  alt := ALockDir + '.abandon.' + IntToStr(GetProcessID) + '.' +
    IntToStr(VdbLogNowMs);
  if SysUtils.RenameFile(ALockDir, alt) then
  begin
    SysUtils.DeleteFile(IncludeTrailingPathDelimiter(alt) + 'owner.txt');
    RemoveDir(alt);
    Exit(True);
  end;
  AErr := 'kilit dizini temizlenemedi: ' + ALockDir;
  Result := False;
end;

function ReplLockAcquire(const ALockDir: string; out AErr: string): Boolean;
var
  waited: Integer;
  f: TFileStream;
  owner, tmpOwner, content, host, tok, cleanErr: string;
  broken: Boolean;

  procedure OwnerFault(const AMsg: string);
  begin
    raise Exception.Create('test: ' + AMsg);
  end;

begin
  AErr := '';
  host := ReplHostName;
  tok := ReplProcStartToken(GetProcessID);
  broken := False;
  waited := 0;
  while not CreateDir(ALockDir) do
  begin
    if waited >= VDBREPL_LOCK_MS then
    begin
      { Bos bir bekleme yerine bir kez olu sahip devralmayi dene. }
      if (not broken) and ReplTryBreakStaleLock(ALockDir, host) then
      begin
        broken := True;
        waited := 0;
        Continue;
      end;
      AErr := 'replikasyon kilidi zaman asimi: ' + ALockDir;
      Exit(False);
    end;
    Sleep(10);
    Inc(waited, 10);
  end;
  { SK19-10: sahip dosyasi kilidin TEK sahiplik kanitidir. Once gecici ada
    yazilir, flush edilir, sonra atomik olarak owner.txt'ye tasinir; boylece
    yarim yazilmis owner dosyasi (yanlis canli pid gibi) olusmaz. Herhangi
    bir adim basarisizsa kilit GERI ALINIR ve acquire False doner. }
  owner := IncludeTrailingPathDelimiter(ALockDir) + 'owner.txt';
  tmpOwner := owner + '.tmp';
  try
    if VdbReplDebugFaultLockOwner = 1 then
      OwnerFault('owner olusturma hatasi');
    f := TFileStream.Create(tmpOwner, fmCreate);
    try
      content := IntToStr(GetProcessID) + ' ' + IntToStr(VdbLogNowMs) + ' ' +
        host + ' ' + tok + LineEnding;
      if VdbReplDebugFaultLockOwner = 2 then
        OwnerFault('owner yazma hatasi');
      f.WriteBuffer(content[1], Length(content));
      if VdbReplDebugFaultLockOwner = 3 then
        OwnerFault('owner flush hatasi');
      VDbFlushStream(f);
    finally
      f.Free;
    end;
    if VdbReplDebugFaultLockOwner = 4 then
      OwnerFault('owner rename hatasi');
    if not SysUtils.RenameFile(tmpOwner, owner) then
      raise Exception.Create('owner.txt yeniden adlandirilamadi: ' + owner);
    Result := True;
  except
    on E: Exception do
    begin
      if ReplLockAbandon(ALockDir, tmpOwner, cleanErr) then
        AErr := 'kilit sahip dosyasi yazilamadi: ' + E.Message +
          '; kilit geri alindi'
      else
        AErr := 'kilit sahip dosyasi yazilamadi: ' + E.Message +
          '; TEMIZLIK BASARISIZ: ' + cleanErr;
      Result := False;
    end;
  end;
end;

procedure ReplLockRelease(const ALockDir: string);
begin
  SysUtils.DeleteFile(IncludeTrailingPathDelimiter(ALockDir) + 'owner.txt');
  RemoveDir(ALockDir);
end;

{ BaseName yalnizca TEK ve GUVENLI dosya adi olabilir; yol bilesenleri,
  surucu oneki, UNC, .. ve ayraclar REDDEDILIR. }
function SafeBaseName(const AName: string; out AErr: string): Boolean;
var
  i: Integer;
  c: Char;
begin
  AErr := '';
  Result := False;
  if (Length(AName) < 1) or (Length(AName) > VDBREPL_MAX_NAME) then
  begin
    AErr := 'taban adi uzunlugu gecersiz';
    Exit;
  end;
  if (AName = '.') or (AName = '..') then
  begin
    AErr := 'taban adi gecersiz';
    Exit;
  end;
  if (Pos('..', AName) > 0) or (Pos(':', AName) > 0) then
  begin
    AErr := 'taban adi yol iceriyor';
    Exit;
  end;
  for i := 1 to Length(AName) do
  begin
    c := AName[i];
    if (c = '/') or (c = '\') or (c < ' ') then
    begin
      AErr := 'taban adi ayrac iceriyor';
      Exit;
    end;
  end;
  Result := True;
end;

{ Yol bilesenlerinden biri baglanti (symlink/reparse) mi? Unix'te
  FileGetAttr baglantiyi COZER; bu yuzden lstat kullanilir. Windows'ta
  junction/symlink FILE_ATTRIBUTE_REPARSE_POINT tasir. }
function ReplIsLink(const APath: string): Boolean;
{$IFDEF UNIX}
var
  st: BaseUnix.Stat;
{$ELSE}
var
  a: Integer;
{$ENDIF}
begin
{$IFDEF UNIX}
  Result := (BaseUnix.fpLStat(APath, st) = 0) and
    ((st.st_mode and S_IFMT) = S_IFLNK);
{$ELSE}
  a := FileGetAttr(APath);
  { FILE_ATTRIBUTE_REPARSE_POINT = $400: junction ve symlink tasir.
    faSymLink sabiti tasinabilirlik uyarisi verdigi icin deger sabittir. }
  Result := (a <> -1) and ((a and $400) <> 0);
{$ENDIF}
end;

{ Kanonik icerme: APath, ADir agacinin ICINDE mi? ExpandFileName '..'
  bilesenlerini cozer; Windows'ta harf buyuklugu duyarsizdir. }
function ReplPathInsideDir(const ADir, APath: string): Boolean;
var
  d, p: string;
begin
  d := IncludeTrailingPathDelimiter(ExpandFileName(ADir));
  p := ExpandFileName(APath);
  {$IFDEF WINDOWS}
  d := LowerCase(d);
  p := LowerCase(p);
  {$ENDIF}
  Result := (Length(p) > Length(d)) and (Copy(p, 1, Length(d)) = d);
end;

{ Yol boyunca (dizinler ve son dosya) baglanti noktasi var mi? Yalniz son
  bilesene bakmak yetmez: ara dizin bir junction/symlink ise hedef agacin
  DISINA cikar. Boyle bir yoldan grup okumak/restore etmek REDDEDILIR. }
function ReplRejectReparse(const APath: string; out AErr: string): Boolean;
var
  p, parent: string;
  guard: Integer;
begin
  AErr := '';
  Result := False;
  p := ExcludeTrailingPathDelimiter(ExpandFileName(APath));
  guard := 0;
  while (p <> '') and (guard < 64) do
  begin
    if ReplIsLink(p) then
    begin
      AErr := 'tasima yolunda baglanti (reparse) noktasi var: ' + p;
      Exit;
    end;
    parent := ExcludeTrailingPathDelimiter(ExtractFileDir(p));
    if (parent = '') or (parent = p) then Break;
    p := parent;
    Inc(guard);
  end;
  Result := True;
end;

function SlotFileName(const AName: string): Boolean;
var
  i: Integer;
  c: Char;
begin
  Result := False;
  if (Length(AName) < 1) or (Length(AName) > 64) then Exit;
  for i := 1 to Length(AName) do
  begin
    c := AName[i];
    if not (c in ['a'..'z', 'A'..'Z', '0'..'9', '_', '-']) then Exit;
  end;
  Result := True;
end;

function SlotPathOf(ABe: IVdbBackend; const AName: string): string;
begin
  Result := IncludeTrailingPathDelimiter(VdbReplSlotDir(ABe.FilePath)) +
    AName + '.slot';
end;

function PolicyPathOf(const ADbPath: string): string;
begin
  Result := IncludeTrailingPathDelimiter(VdbReplSlotDir(ADbPath)) + 'mode';
end;

function SlotLockDir(ABe: IVdbBackend; const AName: string): string;
begin
  Result := SlotPathOf(ABe, AName) + '.lock';
end;

function RoleToStr(R: TVdbReplRole): string; forward;
function StrToRole(const S: string): TVdbReplRole; forward;

{ SK19-07: politika dosyasi alan dogrulama yardimcilari. Hepsi KATI:
  bosluk/negatif/artik karakter kabul etmez. }
function PolicyDecStrict(const S: string; out V: QWord): Boolean;
var
  i, d: Integer;
begin
  Result := False;
  V := 0;
  if Length(S) = 0 then Exit;
  for i := 1 to Length(S) do
  begin
    if (S[i] < '0') or (S[i] > '9') then Exit;
    d := Ord(S[i]) - Ord('0');
    if V > (High(QWord) - QWord(d)) div 10 then Exit;
    V := V * 10 + QWord(d);
  end;
  Result := True;
end;

function PolicyHexStrict(const S: string; out V: LongWord): Boolean;
var
  i, d: Integer;
  c: Char;
begin
  Result := False;
  V := 0;
  if Length(S) <> 8 then Exit;
  for i := 1 to 8 do
  begin
    c := S[i];
    if (c >= '0') and (c <= '9') then d := Ord(c) - Ord('0')
    else if (c >= 'a') and (c <= 'f') then d := Ord(c) - Ord('a') + 10
    else if (c >= 'A') and (c <= 'F') then d := Ord(c) - Ord('A') + 10
    else Exit;
    V := (V shl 4) or LongWord(d);
  end;
  Result := True;
end;

{ CRC, ANLAMLI icerik uzerinden hesaplanir (satir sonu ve alan sirasi
  bagimsiz). Boylece Windows'ta yazilip Linux'ta acilan dosya da gecerli
  kalir; yalniz rol/epoch degerlerinin bozulmasi yakalanir. CRC kriptografik
  butunluk degildir (anahtar yok); amac sessiz bozulmayi fail-closed yapmak. }
function PolicyCrcOf(const ARole, AEpoch: string): LongWord;
var
  body: string;
begin
  body := 'role=' + ARole + #10 + 'epoch=' + AEpoch;
  Result := VDbCrc32Of(body[1], Length(body));
end;

function VdbReplReadPolicy(const ADbPath: string; out ARole: TVdbReplRole;
  out AEpoch: QWord; out AErr: string): TVdbReplPolicyState;
var
  L: TStringList;
  i, p: Integer;
  k, v, f: string;
  ver, roleS, epochS, crcS: string;
  haveVer, haveRole, haveEpoch, haveCrc: Boolean;
  ev: QWord;
  cv, want: LongWord;
begin
  ARole := vrrNone;
  AEpoch := 0;
  AErr := '';
  Result := vrpMissing;
  f := PolicyPathOf(ADbPath);
  if DirectoryExists(f) then
  begin
    AErr := 'politika yolu dizin (dosya degil)';
    Result := vrpCorrupt;
    Exit;
  end;
  if not FileExists(f) then Exit;
  L := TStringList.Create;
  try
    try
      L.LoadFromFile(f);
    except
      on E: Exception do
      begin
        AErr := 'politika dosyasi okunamadi: ' + E.Message;
        Exit(vrpCorrupt);
      end;
    end;
    haveVer := False;
    haveRole := False;
    haveEpoch := False;
    haveCrc := False;
    ver := '';
    roleS := '';
    epochS := '';
    crcS := '';
    for i := 0 to L.Count - 1 do
    begin
      if Trim(L[i]) = '' then Continue;
      p := Pos('=', L[i]);
      if p <= 1 then
      begin
        AErr := Format('politika dosyasi bozuk (satir %d)', [i + 1]);
        Exit(vrpCorrupt);
      end;
      k := Trim(Copy(L[i], 1, p - 1));
      v := Trim(Copy(L[i], p + 1, MaxInt));
      if k = 'vdb.repl.mode' then
      begin
        if haveVer then
        begin
          AErr := 'politika dosyasi yinelenen alan: ' + k;
          Exit(vrpCorrupt);
        end;
        haveVer := True;
        ver := v;
      end
      else if k = 'role' then
      begin
        if haveRole then
        begin
          AErr := 'politika dosyasi yinelenen alan: ' + k;
          Exit(vrpCorrupt);
        end;
        haveRole := True;
        roleS := v;
      end
      else if k = 'epoch' then
      begin
        if haveEpoch then
        begin
          AErr := 'politika dosyasi yinelenen alan: ' + k;
          Exit(vrpCorrupt);
        end;
        haveEpoch := True;
        epochS := v;
      end
      else if k = 'crc' then
      begin
        if haveCrc then
        begin
          AErr := 'politika dosyasi yinelenen alan: ' + k;
          Exit(vrpCorrupt);
        end;
        haveCrc := True;
        crcS := v;
      end
      else
      begin
        AErr := 'politika dosyasi bilinmeyen alan: ' + k;
        Exit(vrpCorrupt);
      end;
    end;
    if not haveVer then
    begin
      AErr := 'politika dosyasi eksik alan: vdb.repl.mode';
      Exit(vrpCorrupt);
    end;
    if ver <> '2' then
    begin
      if ver = '1' then
        AErr := 'politika dosyasi eski surum (yeniden yazilmali)'
      else
        AErr := 'politika dosyasi surumu desteklenmiyor: ' + ver;
      Exit(vrpCorrupt);
    end;
    if not haveRole then
    begin
      AErr := 'politika dosyasi eksik alan: role';
      Exit(vrpCorrupt);
    end;
    if (roleS <> 'none') and (roleS <> 'primary') and (roleS <> 'standby') then
    begin
      AErr := 'politika dosyasi gecersiz rol: ' + roleS;
      Exit(vrpCorrupt);
    end;
    if not haveEpoch then
    begin
      AErr := 'politika dosyasi eksik alan: epoch';
      Exit(vrpCorrupt);
    end;
    if not PolicyDecStrict(epochS, ev) then
    begin
      AErr := 'politika dosyasi gecersiz epoch: ' + epochS;
      Exit(vrpCorrupt);
    end;
    if not haveCrc then
    begin
      AErr := 'politika dosyasi eksik alan: crc';
      Exit(vrpCorrupt);
    end;
    if not PolicyHexStrict(crcS, cv) then
    begin
      AErr := 'politika dosyasi gecersiz crc: ' + crcS;
      Exit(vrpCorrupt);
    end;
    want := PolicyCrcOf(roleS, epochS);
    if cv <> want then
    begin
      AErr := 'politika dosyasi butunluk hatasi (crc uyusmuyor)';
      Exit(vrpCorrupt);
    end;
    if roleS = 'primary' then ARole := vrrPrimary
    else if roleS = 'standby' then ARole := vrrStandby
    else ARole := vrrNone;
    AEpoch := ev;
    Result := vrpValid;
  finally
    L.Free;
  end;
end;

function WritePolicy(const ADbPath: string; ARole: TVdbReplRole;
  AEpoch: QWord): Boolean;
var
  txt, tmp, dst, roleS, epochS: string;
  crc: LongWord;
  f: TFileStream;
begin
  Result := False;
  dst := PolicyPathOf(ADbPath);
  ForceDirectories(ExtractFileDir(dst));
  { SK19-07: surum 2 - zorunlu alanlar + CRC. Eski (surum 1) bicim artik
    OKUNMAZ: bozuk/eski politika sessizce "rol yok" sayilamaz. }
  roleS := RoleToStr(ARole);
  epochS := UIntToStr(AEpoch);
  crc := PolicyCrcOf(roleS, epochS);
  txt := 'vdb.repl.mode=2' + LineEnding +
    'role=' + roleS + LineEnding +
    'epoch=' + epochS + LineEnding +
    'crc=' + Format('%.8x', [crc]) + LineEnding;
  tmp := ReplTempName(dst);
  try
    f := TFileStream.Create(tmp, fmCreate);
    try
      f.WriteBuffer(txt[1], Length(txt));
      VDbFlushStream(f);
    finally
      f.Free;
    end;
  except
    SysUtils.DeleteFile(tmp);
    Exit;
  end;
  Result := ReplReplaceFile(tmp, dst);
  if Result then
    VDbFlushDir(ExtractFileDir(dst))
  else
    SysUtils.DeleteFile(tmp);
end;

{ Tum slotlardaki en buyuk devir; yeni birincil bunun bir fazlasini alir. }
function MaxEpoch(const AArr: TVdbReplSlotArray): QWord;
var
  i: Integer;
begin
  Result := 0;
  for i := 0 to High(AArr) do
    if AArr[i].Epoch > Result then
      Result := AArr[i].Epoch;
end;

function RoleToStr(R: TVdbReplRole): string;
begin
  case R of
    vrrPrimary: Result := 'primary';
    vrrStandby: Result := 'standby';
  else
    Result := 'none';
  end;
end;

function StrToRole(const S: string): TVdbReplRole;
begin
  if S = 'primary' then Result := vrrPrimary
  else if S = 'standby' then Result := vrrStandby
  else Result := vrrNone;
end;

function LoadSlot(const APath: string; out S: TVdbReplSlotInfo): Boolean;
var
  L: TStringList;
  i, p: Integer;
  k, v: string;
  seenRunning: Boolean;
begin
  S.Name := '';
  S.Dest := '';
  S.Role := vrrNone;
  S.Running := False;
  S.Epoch := 0;
  S.SourceDbId := 0;
  S.LastSeq := 0;
  S.LastTsMs := 0;
  S.Shipped := 0;
  S.Applied := 0;
  S.UpdatedMs := 0;
  S.LastMsg := '';
  Result := False;
  if not FileExists(APath) then Exit;
  seenRunning := False;
  L := TStringList.Create;
  try
    try
      L.LoadFromFile(APath);
    except
      Exit;
    end;
    for i := 0 to L.Count - 1 do
    begin
      p := Pos('=', L[i]);
      if p <= 1 then Continue;
      k := Copy(L[i], 1, p - 1);
      v := Copy(L[i], p + 1, Length(L[i]) - p);
      if k = 'name' then S.Name := v
      else if k = 'dest' then S.Dest := v
      else if k = 'role' then S.Role := StrToRole(v)
      else if k = 'running' then
      begin
        S.Running := v <> '0';
        seenRunning := True;
      end
      else if k = 'epoch' then S.Epoch := StrToQWordDef(v, 0)
      else if k = 'source_db_id' then S.SourceDbId := StrToQWordDef(v, 0)
      else if k = 'last_seq' then S.LastSeq := StrToInt64Def(v, 0)
      else if k = 'last_ts' then S.LastTsMs := StrToInt64Def(v, 0)
      else if k = 'shipped' then S.Shipped := StrToInt64Def(v, 0)
      else if k = 'applied' then S.Applied := StrToInt64Def(v, 0)
      else if k = 'updated_ms' then S.UpdatedMs := StrToInt64Def(v, 0)
      else if k = 'last_msg' then S.LastMsg := v;
    end;
    if not seenRunning then
      S.Running := S.Role <> vrrNone;
    Result := S.Name <> '';
  finally
    L.Free;
  end;
end;

function SaveSlot(const APath: string; const S: TVdbReplSlotInfo): Boolean;
var
  L: TStringList;
  tmp, txt: string;
  f: TFileStream;
begin
  Result := False;
  ForceDirectories(ExtractFileDir(APath));
  L := TStringList.Create;
  try
    L.Add('vdb.repl.slot=1');
    L.Add('name=' + S.Name);
    L.Add('dest=' + S.Dest);
    L.Add('role=' + RoleToStr(S.Role));
    if S.Running then
      L.Add('running=1')
    else
      L.Add('running=0');
    L.Add('epoch=' + UIntToStr(S.Epoch));
    L.Add('source_db_id=' + UIntToStr(S.SourceDbId));
    L.Add('last_seq=' + IntToStr(S.LastSeq));
    L.Add('last_ts=' + IntToStr(S.LastTsMs));
    L.Add('shipped=' + IntToStr(S.Shipped));
    L.Add('applied=' + IntToStr(S.Applied));
    L.Add('updated_ms=' + IntToStr(S.UpdatedMs));
    L.Add('last_msg=' + S.LastMsg);
    txt := L.Text;
  finally
    L.Free;
  end;
  tmp := ReplTempName(APath);
  try
    f := TFileStream.Create(tmp, fmCreate);
    try
      if Length(txt) > 0 then
        f.WriteBuffer(txt[1], Length(txt));
      VDbFlushStream(f);
    finally
      f.Free;
    end;
  except
    SysUtils.DeleteFile(tmp);
    Exit;
  end;
  Result := ReplReplaceFile(tmp, APath);
  if Result then
    VDbFlushDir(ExtractFileDir(APath))
  else
    SysUtils.DeleteFile(tmp);
end;

function CopyFileAtomic(const ASrc, ADst: string): Boolean;
var
  src, dst: TFileStream;
  tmp: string;
begin
  Result := False;
  ForceDirectories(ExtractFileDir(ADst));
  tmp := ReplTempName(ADst);
  try
    src := TFileStream.Create(ASrc, fmOpenRead or fmShareDenyNone);
    try
      dst := TFileStream.Create(tmp, fmCreate);
      try
        dst.CopyFrom(src, 0);
        VDbFlushStream(dst);
      finally
        dst.Free;
      end;
    finally
      src.Free;
    end;
  except
    SysUtils.DeleteFile(tmp);
    Exit;
  end;
  Result := ReplReplaceFile(tmp, ADst);
  if Result then
    VDbFlushDir(ExtractFileDir(ADst))
  else
    SysUtils.DeleteFile(tmp);
end;

{ --- tasima dosyasi ------------------------------------------------------ }

function GroupFileName(const ADir: string; ASeq: Int64): string;
begin
  Result := IncludeTrailingPathDelimiter(ADir) + 'g-' +
    Format('%.20d', [ASeq]) + '.vrgp';
end;

{ 'g-00000000000000000007.vrgp' -> 7; gecersizse -1. }
function FileNameSeq(const AName: string): Int64;
begin
  if (Length(AName) < 5) or (Copy(AName, 1, 2) <> 'g-') then
  begin
    Result := -1;
    Exit;
  end;
  Result := StrToInt64Def(Copy(AName, 3, Length(AName) - 7), -1);
end;

function ReplMacEqual(const A, B: TBytes): Boolean;
var
  i: Integer;
  d: Byte;
begin
  { SK19-04: SABIT ZAMANLI MAC karsilastirmasi. `CompareMem` ilk farkli
    baytta donebilir; etiket karsilastirmasinda zamanlama sizintisi kabul
    edilmez. Uzunluk esit degilse de dongu sabit 32 adim calisir ve sonuc
    False doner. }
  Result := Length(A) = Length(B);
  d := 0;
  for i := 0 to 31 do
  begin
    if (i < Length(A)) and (i < Length(B)) then
      d := d or (A[i] xor B[i]);
  end;
  if d <> 0 then
    Result := False;
end;

{ SK19-05: tasima nonce'u CSPRNG'DEN gelir ve surec icinde tekrar
  KABUL EDILMEZ.

  ONCEKI DURUM: nonce = (VdbLogNowMs xor (PID shl 32) xor sayac) | tick.
  Bu kriptografik rastgelelik degildi: ayni milisaniyede, ayni PID ve ayni
  sayac degeriyle calisan iki yazim (ornegin iki thread ya da hizli
  yeniden baslatma) AYNI nonce'u uretebiliyordu; AES-CTR'de ayni anahtar +
  ayni nonce = anahtar akisi yeniden kullanimi -> sifreli tasima icerigi
  cozulebilir hale gelir.

  DUZELTME: 16 bayt OS CSPRNG (Windows CryptoAPI / /dev/urandom). Kaynak
  basarisiz olursa FAIL-CLOSED: grup yazilmaz, hata yukari tasinir; sabit
  ya da zaman tabanli nonce ile DEVAM EDILMEZ (duz metin fallback yok).

  EK KORUMA: son VDBREPL_NONCE_RECENT nonce'un ozeti halka tamponda
  tutulur; cakisan nonce en fazla VDBREPL_NONCE_TRIES kez yeniden
  uretilir, hala cakisiyorsa yazim REDDEDILIR. Boylece zayif/bozuk bir
  RNG sessizce nonce tekrarina donusemez. }
function ReplNonceHash(const N: TBytes): QWord;
var
  i: Integer;
begin
  Result := QWord(1469598103934665603);
  for i := 0 to High(N) do
  begin
    Result := Result xor QWord(N[i]);
    Result := Result * QWord(1099511628211);
  end;
end;

function ReplFreshGroupNonce(out ANonce: TBytes; out AErr: string): Boolean;
var
  tryIdx, j: Integer;
  h: QWord;
  seen: Boolean;
begin
  Result := False;
  AErr := '';
  for tryIdx := 1 to VDBREPL_NONCE_TRIES do
  begin
    ANonce := nil;
    if Length(VdbReplDebugFixedNonce) = 16 then
    begin
      SetLength(ANonce, 16);
      Move(VdbReplDebugFixedNonce[0], ANonce[0], 16);
    end
    else
    begin
      if VdbReplDebugFailNonceRandom then
      begin
        AErr := 'tasima nonce uretilemedi (CSPRNG): test enjeksiyonu';
        Exit;
      end;
      try
        if not VDbCryptoOsRandomBytes(ANonce, 16) then
        begin
          AErr := 'tasima nonce uretilemedi (CSPRNG): kaynak bos dondu';
          Exit;
        end;
      except
        on E: Exception do
        begin
          AErr := 'tasima nonce uretilemedi (CSPRNG): ' + E.Message;
          Exit;
        end;
      end;
      if Length(ANonce) <> 16 then
      begin
        AErr := 'tasima nonce uretilemedi (CSPRNG): eksik bayt';
        Exit;
      end;
    end;
    h := ReplNonceHash(ANonce);
    seen := False;
    for j := 0 to GReplNonceCount - 1 do
      if GReplNonceRing[j] = h then
      begin
        seen := True;
        Break;
      end;
    if not seen then
    begin
      GReplNonceRing[GReplNoncePos] := h;
      GReplNoncePos := (GReplNoncePos + 1) mod VDBREPL_NONCE_RECENT;
      if GReplNonceCount < VDBREPL_NONCE_RECENT then
        Inc(GReplNonceCount);
      Exit(True);
    end;
  end;
  AErr := 'tasima nonce tekrari reddedildi (CSPRNG tekrar uretti)';
end;

function WriteGroupFile(const ADir: string; ASeq, ATsMs: Int64;
  AKind, AFlags, AGen: LongWord; const ABaseName: string;
  const AData: TBytes; const AKey: TBytes; AEpoch: QWord;
  AOwnerDbId: QWord; const AOwnerSlot: string;
  out AErr: string): Boolean;
var
  hdr, enc, macIn, mac, nonce: TBytes;
  nb, dl, sl: Integer;
  dst: TFileStream;
  tmp: string;
  crc: LongWord;
  master, encKey, macKey: TBytes;
  ct: TVdbAes256Ctr;
  encMode: Boolean;
begin
  Result := False;
  AErr := '';
  nb := Length(ABaseName);
  dl := Length(AData);
  sl := Length(AOwnerSlot);
  if (sl = 0) or (sl > VDBREPL_ID_SLOTMAX) then Exit;
  encMode := Length(AKey) > 0;
  SetLength(hdr, VDBREPL_HDR_ID);
  FillChar(hdr[0], VDBREPL_HDR_ID, 0);
  PutU32(hdr, 0, VDBREPL_MAGIC);
  PutU32(hdr, 4, VDBREPL_VER_ID);
  PutI64(hdr, 8, ASeq);
  PutI64(hdr, 16, ATsMs);
  PutU32(hdr, 24, AKind);
  if encMode then
    PutU32(hdr, 28, AFlags or VDBREPL_FLAG_ENC)
  else
    PutU32(hdr, 28, AFlags);
  PutU32(hdr, 32, AGen);
  PutU32(hdr, 36, LongWord(dl));
  if dl > 0 then
    crc := VDbCrc32OfBytes(AData, dl)
  else
    crc := 0;
  PutU32(hdr, 40, crc);
  PutU32(hdr, 44, LongWord(nb));
  { Epoch (devir) v1'de de yazilir: eski devirden gelen grup fencing'i
    sifresiz tasimada da calisir. (CRC yalniz ilk 48 bayti kapsar; v1
    kimlik dogrulama zaten yok, epoch alani butunluk iddiasinda degil.) }
  PutI64(hdr, 52, Int64(AEpoch));
  crc := VDbCrc32OfBytes(hdr, 48);
  PutU32(hdr, 48, crc);

  { v3 kimlik blogu: DbId + slot adi. IdCrc, kimlik blogunun TAMAMINI
    kapsar (CRC alaninin kendisi sifir kabul edilir). }
  PutI64(hdr, VDBREPL_ID_DBID, Int64(AOwnerDbId));
  PutU32(hdr, VDBREPL_ID_SLOTLEN, LongWord(sl));
  Move(AOwnerSlot[1], hdr[VDBREPL_ID_SLOT], sl);
  PutU32(hdr, VDBREPL_ID_CRC, 0);
  crc := VDbCrc32OfBytes(hdr, VDBREPL_HDR_ID);
  PutU32(hdr, VDBREPL_ID_CRC, crc);
  { Kimlik blogu degistiginde cekirdek CRC'si degismez; ama blok artik
    basligin parcasi. IdCrc dogrulamasi ReadGroupFile'da yapilir. }

  if encMode then
  begin
    if Length(AKey) <= 64 then
      master := AKey
    else
      master := VDbSha256(AKey);
    encKey := VDbHmacSha256(master, ReplLabel('VDBREPL-ENC-v1'));
    macKey := VDbHmacSha256(master, ReplLabel('VDBREPL-MAC-v1'));
    { SK19-05: nonce artik CSPRNG'den ve tekrar korumali; bkz.
      ReplFreshGroupNonce. Kaynak hatasi FAIL-CLOSED: grup yazilmaz. }
    if not ReplFreshGroupNonce(nonce, AErr) then
      Exit;
    SetLength(enc, dl);
    if dl > 0 then
    begin
      Move(AData[0], enc[0], dl);
      VDbAes256CtrInit(encKey, @nonce[0], ct);
      VDbAes256CtrCrypt(ct, @enc[0], @enc[0], dl);
    end;
    { SK19-04: taban adi BAYTLARI da MAC girdisine girer. v3'te yalniz
      uzunlugu (NameLen) kapsamdaydi; ad ayni uzunlukta degistirilerek MAC
      bozulmadan yanlis taban imajina yonlendirilebiliyordu. }
    SetLength(macIn, VDBREPL_HDR_ID + 16 + dl + nb);
    Move(hdr[0], macIn[0], VDBREPL_HDR_ID);
    Move(nonce[0], macIn[VDBREPL_HDR_ID], 16);
    if dl > 0 then
      Move(enc[0], macIn[VDBREPL_HDR_ID + 16], dl);
    if nb > 0 then
      Move(ABaseName[1], macIn[VDBREPL_HDR_ID + 16 + dl], nb);
    mac := VDbHmacSha256(macKey, macIn);
    if Length(mac) <> 32 then Exit;
  end;

  tmp := ReplTempName(GroupFileName(ADir, ASeq));
  ForceDirectories(ADir);
  try
    dst := TFileStream.Create(tmp, fmCreate);
    try
      dst.WriteBuffer(hdr[0], VDBREPL_HDR_ID);
      if encMode then
      begin
        dst.WriteBuffer(nonce[0], 16);
        if dl > 0 then
          dst.WriteBuffer(enc[0], dl);
        dst.WriteBuffer(mac[0], 32);
      end
      else if dl > 0 then
        dst.WriteBuffer(AData[0], dl);
      if nb > 0 then
        dst.WriteBuffer(ABaseName[1], nb);
      VDbFlushStream(dst);
    finally
      dst.Free;
    end;
  except
    SysUtils.DeleteFile(tmp);
    Exit;
  end;
  Result := ReplReplaceFile(tmp, GroupFileName(ADir, ASeq));
  if not Result then
    SysUtils.DeleteFile(tmp);
  { Dizin fsync'ini cagiran (ShipOnce) parti sonunda BIR KEZ yapar:
    her grup icin ayri dir fsync, 9p/WSL'te 400 grupluk tek PUMP'u
    saniyelerce uzatip kardes surecin kilit zaman asimina yol aciyordu.
    Dosya verisi her grupta yine fsync edilir; ad kaliciligi ShipOnce
    donmeden ve slot konumu kaydedilmeden once tamamlanir. }
end;

function ReadGroupFile(const APath: string; const AKey: TBytes;
  AExpectDbId: QWord; const AExpectSlot: string;
  out H: TVdbReplHdr; out AData: TBytes; out AErr: string): Boolean;
var
  S: TFileStream;
  hdr, nonce, enc, macIn, mac, cdata: TBytes;
  crc: LongWord;
  idCrcStored: LongWord;
  nb, dl, ver, sl: Integer;
  master, encKey, macKey: TBytes;
  ct: TVdbAes256Ctr;
  encMode, baseRead: Boolean;
begin
  Result := False;
  AErr := '';
  AData := nil;
  baseRead := False;
  FillChar(H, SizeOf(H), 0);
  H.BaseName := '';
  H.SlotName := '';
  { Yol boyunca baglanti noktasi varsa hic okumadan reddet: aksi halde
    tasima dizini disindaki bir dosya "grup" gibi okunabilirdi. }
  if not ReplRejectReparse(APath, AErr) then Exit;
  S := TFileStream.Create(APath, fmOpenRead or fmShareDenyNone);
  try
    if S.Size < VDBREPL_HDR_ID then
    begin
      AErr := 'tasima dosyasi cok kisa: ' + ExtractFileName(APath);
      Exit;
    end;
    SetLength(hdr, VDBREPL_HDR_ID);
    if S.Read(hdr[0], VDBREPL_HDR_ID) <> VDBREPL_HDR_ID then
    begin
      AErr := 'tasima dosyasi okunamadi';
      Exit;
    end;
    if ReadU32(hdr, 0) <> VDBREPL_MAGIC then
    begin
      AErr := 'tasima dosyasi bozuk (magic)';
      Exit;
    end;
    ver := Integer(ReadU32(hdr, 4));
    if (ver <> VDBREPL_VER_ID) then
    begin
      { v1/v2 kimlik tasimaz; kabul etmek DB/slot baglamasini anlamsiz
        kilardi. Acik hata + slot yeniden kurulumu dogru yol. }
      if ver = VDBREPL_VER_ID_V3 then
        AErr := 'tasima dosyasi eski surum (taban adi MAC kapsami disinda); slot yeniden kurulmali'
      else if (ver = VDBREPL_VER) or (ver = VDBREPL_VER_ENC) then
        AErr := 'tasima dosyasi eski surum (kimlik bagli degil); slot yeniden kurulmali'
      else
        AErr := 'tasima dosyasi surumu desteklenmiyor';
      Exit;
    end;
    crc := VDbCrc32OfBytes(hdr, 48);
    if crc <> ReadU32(hdr, 48) then
    begin
      AErr := 'tasima dosyasi bozuk (baslik crc)';
      Exit;
    end;
    { v3 kimlik blogu: IdCrc dogrula, sonra DbId + slot adini beklentiyle
      karsilastir. Sifreli modda MAC zaten basligi kapsar; IdCrc ayrica
      sifresiz modda da blogu korur ve hatalari erken/ayirt edilebilir
      kilar. }
    idCrcStored := ReadU32(hdr, VDBREPL_ID_CRC);
    PutU32(hdr, VDBREPL_ID_CRC, 0);
    crc := VDbCrc32OfBytes(hdr, VDBREPL_HDR_ID);
    if crc <> idCrcStored then
    begin
      AErr := 'tasima dosyasi bozuk (kimlik crc)';
      Exit;
    end;
    { MAC dogrulamasi basligi AYNEN yazildigi gibi kapsamali: IdCrc geri
      konur. }
    PutU32(hdr, VDBREPL_ID_CRC, idCrcStored);
    H.DbId := QWord(ReadI64(hdr, VDBREPL_ID_DBID));
    sl := Integer(ReadU32(hdr, VDBREPL_ID_SLOTLEN));
    if (sl <= 0) or (sl > VDBREPL_ID_SLOTMAX) then
    begin
      AErr := 'tasima dosyasi gecersiz kimlik (slot uzunlugu)';
      Exit;
    end;
    SetLength(H.SlotName, sl);
    Move(hdr[VDBREPL_ID_SLOT], H.SlotName[1], sl);
    H.Seq := ReadI64(hdr, 8);
    H.TsMs := ReadI64(hdr, 16);
    H.Kind := ReadU32(hdr, 24);
    H.Flags := ReadU32(hdr, 28);
    H.Gen := ReadU32(hdr, 32);
    H.DataLen := ReadU32(hdr, 36);
    H.DataCrc := ReadU32(hdr, 40);
    H.NameLen := ReadU32(hdr, 44);
    { Epoch hem v1 hem v2 basliginda @52'dedir; v1'de CRC kapsami disinda. }
    H.Epoch := QWord(ReadI64(hdr, 52));
    { v3 kimlik beklentisi: grup BASKA bir veritabanindan ya da BASKA bir
      slottan geldiyse UYGULANMAZ. DbId meta sayfadaki kimliktir; ayni
      anahtari paylasan iki farkli veritabani bile karismaz. }
    if AExpectDbId <> 0 then
      if H.DbId <> AExpectDbId then
      begin
        AErr := 'tasima dosyasi baska veritabanina ait (kimlik uyusmuyor)';
        Exit;
      end;
    if (AExpectSlot <> '') and (H.SlotName <> AExpectSlot) then
    begin
      AErr := 'tasima dosyasi baska slota ait: ' + H.SlotName;
      Exit;
    end;
    if (H.Kind <> VDBREPL_KIND_DATA) and (H.Kind <> VDBREPL_KIND_BASE) then
    begin
      AErr := 'tasima dosyasi bilinmeyen tur';
      Exit;
    end;
    if (H.Flags and not LongWord(VDBREPL_FLAG_GENBREAK or VDBREPL_FLAG_ENC)) <> 0 then
    begin
      AErr := 'tasima dosyasi bilinmeyen bayrak';
      Exit;
    end;
    if H.Seq <= 0 then
    begin
      AErr := 'tasima dosyasi gecersiz seq';
      Exit;
    end;
    if H.DataLen > LongWord(VDBREPL_MAX_DATA) then
    begin
      AErr := 'tasima dosyasi gecersiz govde uzunlugu';
      Exit;
    end;
    if H.NameLen > LongWord(VDBREPL_MAX_NAME) then
    begin
      AErr := 'tasima dosyasi gecersiz ad uzunlugu';
      Exit;
    end;
    dl := Integer(H.DataLen);
    nb := Integer(H.NameLen);
    if (H.Kind = VDBREPL_KIND_DATA) and (nb > 0) then
    begin
      AErr := 'veri grubunda taban adi olamaz';
      Exit;
    end;
    encMode := (H.Flags and VDBREPL_FLAG_ENC) <> 0;
    if encMode then
    begin
      if Length(AKey) = 0 then
      begin
        AErr := 'tasima dosyasi sifreli; veritabani anahtari yok';
        Exit;
      end;
      if S.Size <> Int64(VDBREPL_HDR_ID) + 48 + dl + nb then
      begin
        AErr := 'tasima dosyasi boyutu tutmuyor';
        Exit;
      end;
      SetLength(nonce, 16);
      if S.Read(nonce[0], 16) <> 16 then
      begin
        AErr := 'tasima dosyasi kesik (nonce)';
        Exit;
      end;
      SetLength(enc, dl);
      if dl > 0 then
        if S.Read(enc[0], dl) <> dl then
        begin
          AErr := 'tasima dosyasi kesik (govde)';
          Exit;
        end;
      SetLength(cdata, 32);
      if S.Read(cdata[0], 32) <> 32 then
      begin
        AErr := 'tasima dosyasi kesik (etiket)';
        Exit;
      end;
      { SK19-04: taban adi BAYTLARI MAC dogrulamasindan ONCE okunur (MAC
        girdisinin parcasi oldugu icin). Ad henuz GUVENILMEZ; dogrulama
        basarili olmadan kullanilmaz (SafeBaseName en sonda calisir). }
      if nb > 0 then
      begin
        SetLength(H.BaseName, nb);
        if S.Read(H.BaseName[1], nb) <> nb then
        begin
          AErr := 'tasima dosyasi kesik (ad)';
          Exit;
        end;
        baseRead := True;
      end;
      if Length(AKey) <= 64 then
        master := AKey
      else
        master := VDbSha256(AKey);
      macKey := VDbHmacSha256(master, ReplLabel('VDBREPL-MAC-v1'));
      SetLength(macIn, VDBREPL_HDR_ID + 16 + dl + nb);
      Move(hdr[0], macIn[0], VDBREPL_HDR_ID);
      Move(nonce[0], macIn[VDBREPL_HDR_ID], 16);
      if dl > 0 then
        Move(enc[0], macIn[VDBREPL_HDR_ID + 16], dl);
      if nb > 0 then
        Move(H.BaseName[1], macIn[VDBREPL_HDR_ID + 16 + dl], nb);
      mac := VDbHmacSha256(macKey, macIn);
      if (Length(mac) <> 32) or (not ReplMacEqual(mac, cdata)) then
      begin
        AErr := 'tasima dosyasi kimlik dogrulama basarisiz (anahtar/bozulma)';
        Exit;
      end;
      encKey := VDbHmacSha256(master, ReplLabel('VDBREPL-ENC-v1'));
      SetLength(AData, dl);
      if dl > 0 then
      begin
        Move(enc[0], AData[0], dl);
        VDbAes256CtrInit(encKey, @nonce[0], ct);
        VDbAes256CtrCrypt(ct, @AData[0], @AData[0], dl);
      end;
    end
    else
    begin
      if S.Size <> Int64(VDBREPL_HDR_ID) + dl + nb then
      begin
        AErr := 'tasima dosyasi boyutu tutmuyor';
        Exit;
      end;
      if dl > 0 then
      begin
        SetLength(AData, dl);
        if S.Read(AData[0], dl) <> dl then
        begin
          AErr := 'tasima dosyasi kesik (govde)';
          Exit;
        end;
      end;
    end;
    if dl > 0 then
      if VDbCrc32OfBytes(AData, dl) <> H.DataCrc then
      begin
        AErr := 'tasima dosyasi bozuk (govde crc)';
        Exit;
      end;
    if nb > 0 then
    begin
      if not baseRead then
      begin
        SetLength(H.BaseName, nb);
        if S.Read(H.BaseName[1], nb) <> nb then
        begin
          AErr := 'tasima dosyasi kesik (ad)';
          Exit;
        end;
      end;
      { SK19-04: boyut sozlesmesi KESIN. Ad okunduktan sonra akista fazla
        bayt kalirsa dosya reddedilir (ekleme/uzatma saldirisi). }
      if S.Position <> S.Size then
      begin
        AErr := 'tasima dosyasi fazla bayt iceriyor';
        Exit;
      end;
      if H.Kind = VDBREPL_KIND_BASE then
        if not SafeBaseName(H.BaseName, AErr) then
        begin
          AErr := 'guvensiz taban adi: ' + AErr;
          Exit;
        end;
    end
    else if S.Position <> S.Size then
    begin
      AErr := 'tasima dosyasi fazla bayt iceriyor';
      Exit;
    end;
    Result := True;
  finally
    S.Free;
  end;
end;

{ --- grup uygulama ------------------------------------------------------- }

function ApplyRawGroup(ABe: IVdbBackend; const AData: TBytes;
  out AErr: string): Boolean;
var
  ents: TVdbLogEntryArray;
  i: Integer;
begin
  AErr := '';
  Result := False;
  if not VdbLogDecodeGroup(AData, ents) then
  begin
    AErr := 'grup cozulemedi (kesik/bozuk)';
    Exit;
  end;
  ABe.BeginBatch;
  try
    for i := 0 to High(ents) do
    begin
      if ents[i].Kind = VDBLOG_KIND_PUT then
        ABe.Put(ents[i].Key, ents[i].NewVal)
      else if ents[i].Kind = VDBLOG_KIND_DEL then
        ABe.Delete(ents[i].Key)
      else
      begin
        AErr := Format('grupta bilinmeyen kayit turu: %d', [ents[i].Kind]);
        ABe.AbortBatch;
        Exit;
      end;
    end;
    ABe.CommitBatch;
    Result := True;
  except
    on E: Exception do
    begin
      AErr := 'uygulama hatasi: ' + E.Message;
      try
        ABe.AbortBatch;
      except
      end;
    end;
  end;
end;

{ --- birincil: tasima ---------------------------------------------------- }

function ShipOnce(ABe: IVdbBackend; var S: TVdbReplSlotInfo;
  out AErr: string): Int64;
var
  rd: TVdbLogReader;
  minS, maxS: Int64;
  groups: TVdbLogRawGroupArray;
  bases: TVdbLogBaseArray;
  g: TVdbLogRawGroup;
  b: TVdbLogBase;
  i: Integer;
  more: Boolean;
  dir, src: string;
  tkey: TBytes;
  ownerId: QWord;
begin
  Result := 0;
  AErr := '';
  dir := '';
  if not ABe.ReplSupported then
  begin
    AErr := 'degisim gunlugu yok: ' + ABe.LogStatus;
    Exit;
  end;
  if S.Dest = '' then
  begin
    AErr := 'tasima dizini bos (START REPLICATION ... DEST)';
    Exit;
  end;
  tkey := ReplTransportKeyOf(ReplLogKeyOf(ABe));
  ownerId := VdbReplDbId(ABe);
  rd := TVdbLogReader.Create(ABe.FilePath, ReplLogKeyOf(ABe));
  try
    if not rd.SeqRange(minS, maxS) then
    begin
      AErr := 'gunluk bos (taban isareti yok)';
      Exit;
    end;
    dir := IncludeTrailingPathDelimiter(S.Dest) + S.Name;
    if not ForceDirectories(dir) then
    begin
      AErr := 'tasima dizini olusturulamadi: ' + dir;
      Exit;
    end;
    { Birincil de yazmadan once baglanti noktasini reddeder: tasima dizini
      disina yazmak (junction/symlink) sessiz veri sizintisi olurdu. }
    if not ReplRejectReparse(dir, AErr) then
      Exit;
    { Ilk tasima: taban imaji + isareti (ikincil kurulumu icin). }
    if S.Shipped = 0 then
    begin
      bases := rd.ListBases;
      if Length(bases) = 0 then
      begin
        AErr := 'taban imaji yok (gunluk yeni; BACKUP/VACUUM sonrasi tekrar denenebilir)';
        Exit;
      end;
      b := bases[High(bases)];
      if b.Seq > S.LastSeq then
      begin
        src := IncludeTrailingPathDelimiter(rd.Dir) + 'base' + PathDelim + b.Name;
        if not FileExists(src) then
        begin
          AErr := 'taban imaji bulunamadi: ' + src;
          Exit;
        end;
        ForceDirectories(IncludeTrailingPathDelimiter(dir) + 'bases');
        if not CopyFileAtomic(src, IncludeTrailingPathDelimiter(dir) +
          'bases' + PathDelim + b.Name) then
        begin
          AErr := 'taban imaji kopyalanamadi: ' + b.Name;
          Exit;
        end;
        if not WriteGroupFile(dir, b.Seq, b.TsMs, VDBREPL_KIND_BASE,
          b.Flags, b.Gen, b.Name, nil, tkey, S.Epoch, ownerId, S.Name,
          AErr) then
        begin
          AErr := 'taban isareti yazilamadi: ' + AErr;
          Exit;
        end;
        S.LastSeq := b.Seq;
        S.LastTsMs := b.TsMs;
        Inc(Result);
      end;
    end;
    { Veri gruplari + saf checkpoint isaretleri. }
    while S.LastSeq < maxS do
    begin
      if S.LastSeq + 1 < minS then
      begin
        AErr := Format('gunlukte bosluk: %d sonrasi gruplar yok (en eski %d); ' +
          'slot yeniden kurulmali', [S.LastSeq, minS]);
        Exit;
      end;
      groups := rd.ExtractGroups(S.LastSeq, VDBREPL_BATCH, more);
      if Length(groups) = 0 then Break;
      for i := 0 to High(groups) do
      begin
        g := groups[i];
        if g.Kind = VDBLOG_KIND_BASE then
        begin
          if (g.Flags and 1) <> 0 then
          begin
            AErr := 'nesil kopmasi (RESTORE) tasinamaz; slot yeniden kurulmali';
            Exit;
          end;
          { Saf checkpoint: veri degismedi, yalniz konum ilerler. }
          if not WriteGroupFile(dir, g.Seq, g.TsMs, VDBREPL_KIND_BASE,
            g.Flags, g.Gen, '', nil, tkey, S.Epoch, ownerId, S.Name,
            AErr) then
          begin
            AErr := 'checkpoint isareti yazilamadi: ' + AErr;
            Exit;
          end;
        end
        else
        begin
          if not WriteGroupFile(dir, g.Seq, g.TsMs, VDBREPL_KIND_DATA,
            0, 0, '', g.Data, tkey, S.Epoch, ownerId, S.Name, AErr) then
          begin
            AErr := 'grup dosyasi yazilamadi (seq ' + IntToStr(g.Seq) + '): ' +
              AErr;
            Exit;
          end;
        end;
        S.LastSeq := g.Seq;
        S.LastTsMs := g.TsMs;
        Inc(Result);
        if Result >= VDBREPL_BATCH * 4 then Exit;
      end;
      if not more then Break;
    end;
  finally
    rd.Free;
    if (dir <> '') and (Result > 0) then
      VDbFlushDir(dir);
  end;
end;

{ --- ikincil: uygulama --------------------------------------------------- }

{ AAfter'dan SONRAKI siradaki grup dosyalarini topla (artan sirada).

  Dosya adlari KANONIKTIR: g-<seq:020d>.vrgp. Bu yuzden bir sonraki dosya
  dogrudan yoklanabilir. ONCEDEN tum dizin taranip sirali TStringList'e
  ekleniyordu: her PUMP O(N log N) ve toplam O(N^2). Olculen sonuc: 900 s
  soak'ta verim 23 satir/s'den ~3 satir/s'ye dusuyordu (biriken tasima
  dizini). Artik maliyet HER ZAMAN O(AMax); dizin taramasi YOK.

  Onemli: dizin zaman damgasina dayali onbellek KULLANILMAZ. /mnt/d gibi
  DrvFs/9p birimlerinde dizin mtime'i dosya ekleme/silmede guncellenmedigi
  icin bayat "bos" karari veriyordu (Linux b7: silinen dosya geri gelince
  hala bos goruluyordu). Bunun yerine bosluktan sonrasini da AMax penceresi
  icinde yoklariz; pencere disinda bir dosyanin varligi zaten onceki
  partilerde yakalanir (yayinci gruplari SIRAYLA yazar).

  AFirst: AAfter'dan buyuk ILK MEVCUT seq (bosluk teshisi); is bittiyse 0.
  AGapAt: kesintisiz onekten SONRA beklenen ama bulunmayan ilk seq; yoksa 0.
  Result bos + AFirst>0 ise sirada bosluk vardir. }
function CollectGroupFiles(const ADir: string; AAfter: Int64; AMax: Integer;
  out AFirst, AGapAt: Int64): TStringList;
var
  k: Integer;
  nm: string;
  laterSeq: Int64;
  stopped: Boolean;
begin
  Result := TStringList.Create;
  AFirst := 0;
  AGapAt := 0;
  laterSeq := 0;
  stopped := False;
  if not DirectoryExists(ADir) then Exit;
  for k := 1 to AMax do
  begin
    nm := GroupFileName(ADir, AAfter + k);
    if FileExists(nm) then
    begin
      if stopped then
      begin
        { Bosluktan sonra bir dosya var: ilk boslukta dur, ATLAMA YOK. }
        laterSeq := AAfter + k;
        Break;
      end;
      if AFirst = 0 then AFirst := AAfter + k;
      Result.Add(ExtractFileName(nm));
    end
    else
      stopped := True;
  end;
  if laterSeq > 0 then
  begin
    if AFirst = 0 then AFirst := laterSeq;
    AGapAt := AAfter + Result.Count + 1;
  end;
end;

function ApplyOnce(ABe: IVdbBackend; var S: TVdbReplSlotInfo;
  out ABaseInstalled: Boolean; out AErr: string): Int64;
var
  dir, nm, bp: string;
  files: TStringList;
  i: Integer;
  first, gapAt, seq: Int64;
  H: TVdbReplHdr;
  data: TBytes;
  err: string;
  ok: Boolean;
  tkey: TBytes;
  host: IVdbReplHost;
  expectedId: QWord;
begin
  Result := 0;
  AErr := '';
  ABaseInstalled := False;
  if not ABe.ReplSupported then
  begin
    AErr := 'degisim gunlugu yok: ' + ABe.LogStatus;
    Exit;
  end;
  if S.Dest = '' then
  begin
    AErr := 'tasima dizini bos (START REPLICATION ... DEST)';
    Exit;
  end;
  host := ReplHostOf(ABe);
  tkey := ReplTransportKeyOf(ReplLogKeyOf(ABe));
  { v3: kaynak kimligi slot dosyasindan gelir; ikincil KENDI DbId'siyle
    karsilastirilmaz (taban RESTORE oncesi farklidir). 0 = ilk temas. }
  expectedId := S.SourceDbId;
  dir := IncludeTrailingPathDelimiter(S.Dest) + S.Name;
  files := CollectGroupFiles(dir, S.LastSeq, VDBREPL_BATCH, first, gapAt);
  try
    if (files.Count = 0) and (first = 0) then Exit;
    if (files.Count = 0) and (first > 0) then
    begin
      AErr := Format('sirada bosluk: %d bekleniyor, ilk mevcut %d',
        [S.LastSeq + 1, first]);
      Exit;
    end;
    if first <> S.LastSeq + 1 then
    begin
      AErr := Format('sirada bosluk: %d bekleniyor, ilk mevcut %d',
        [S.LastSeq + 1, first]);
      Exit;
    end;
    if host <> nil then
      host.ReplSetApply(True);
    try
    for i := 0 to files.Count - 1 do
    begin
      seq := FileNameSeq(files[i]);
      if seq <> S.LastSeq + 1 then
      begin
        { Bosluk: ATLAMA YOK. Onceki gruplar uygulandi, konum kaydedilecek;
          cagiran acik hata gorur. }
        AErr := Format('sirada bosluk: %d bekleniyor, ilk mevcut %d',
          [S.LastSeq + 1, seq]);
        Exit;
      end;
      nm := IncludeTrailingPathDelimiter(dir) + files[i];
      if not ReadGroupFile(nm, tkey, expectedId, S.Name, H, data, err) then
      begin
        AErr := err + ' (' + files[i] + ')';
        Exit;
      end;
      { Ilk basarili grup kaynak kimligini BAGLAR; sonraki her grup ayni
        DbId'yi tasimak zorundadir. Boylece ayni anahtari paylasan baska
        bir veritabaninin gruplari sessizce karismaz. }
      if S.SourceDbId = 0 then
      begin
        if H.DbId = 0 then
        begin
          AErr := 'tasima dosyasinda veritabani kimligi yok';
          Exit;
        end;
        S.SourceDbId := H.DbId;
        expectedId := H.DbId;
      end;
      if H.Seq <> seq then
      begin
        AErr := 'tasima dosyasinda seq uyusmazligi: ' + files[i];
        Exit;
      end;
      { Fencing: daha eski devirden gelen grup KABUL EDILMEZ. }
      if H.Epoch < S.Epoch then
      begin
        AErr := Format('eski replikasyon devri: grup %d, slot %d',
          [H.Epoch, S.Epoch]);
        Exit;
      end;
      if H.Epoch > S.Epoch then
        S.Epoch := H.Epoch;
      if H.Kind = VDBREPL_KIND_BASE then
      begin
        { Konum 0 = hic kurulmamis ikincil: taban imajini RESTORE et.
          Aksi halde saf checkpoint isaretidir; veri zaten ayni. }
        if (H.Flags and 1) <> 0 then
        begin
          AErr := 'nesil kopmasi tasinmis; taban elle kurulmali (RESTORE)';
          Exit;
        end;
        if S.LastSeq = 0 then
        begin
          if H.BaseName = '' then
          begin
            AErr := 'taban isaretinde imaj adi yok';
            Exit;
          end;
          bp := IncludeTrailingPathDelimiter(dir) + 'bases' + PathDelim + H.BaseName;
          { Kanonik icerme + baglanti denetimi: '<slot>/bases' bir junction
            ise restore BASKA bir agactan okur ve tasima dizini siniri
            anlamsiz kalir. }
          if not ReplPathInsideDir(IncludeTrailingPathDelimiter(dir) + 'bases', bp) then
          begin
            AErr := 'taban imaji tasima dizini disinda: ' + H.BaseName;
            Exit;
          end;
          if not ReplRejectReparse(bp, err) then
          begin
            AErr := err;
            Exit;
          end;
          if not FileExists(bp) then
          begin
            AErr := 'taban imaji yok: ' + bp;
            Exit;
          end;
          try
            ABe.RestoreFrom(bp);
          except
            on E: Exception do
            begin
              AErr := 'taban kurulumu basarisiz: ' + E.Message;
              Exit;
            end;
          end;
          ABaseInstalled := True;
          S.LastMsg := 'taban kuruldu (seq ' + IntToStr(seq) + ')';
        end;
        S.LastSeq := seq;
        S.LastTsMs := H.TsMs;
        Inc(Result);
        Continue;
      end;
      { Veri grubu: tek islem + yeniden numaralandirilmis gunluk kaydi. }
      ABe.ReplSuspendLog(True);
      try
        ok := ApplyRawGroup(ABe, data, err);
        if ok then
          ok := ABe.ReplAppendGroup(data, err);
      finally
        ABe.ReplSuspendLog(False);
      end;
      if not ok then
      begin
        AErr := err;
        Exit;
      end;
      S.LastSeq := seq;
      S.LastTsMs := H.TsMs;
      Inc(Result);
      if Result >= VDBREPL_BATCH then Break;
    end;
    { Kesintisiz onek uygulandi; ardindan bosluk varsa ATLAMA YOK, acik
      hata ile dur. Konum cagiranda kaydedilir (b5: last_seq = gap-1). }
    if gapAt <> 0 then
    begin
      AErr := Format('sirada bosluk: %d bekleniyor (kesintisiz onek uygulandi)',
        [gapAt]);
      Exit;
    end;
    finally
      if host <> nil then
        host.ReplSetApply(False);
    end;
  finally
    files.Free;
  end;
end;

{ --- genel --------------------------------------------------------------- }

function CreateSlotRaw(ABe: IVdbBackend; const AName: string;
  out AMsg: string): Boolean;
var
  S: TVdbReplSlotInfo;
  p: string;
begin
  AMsg := '';
  p := SlotPathOf(ABe, AName);
  if FileExists(p) then
  begin
    AMsg := 'slot zaten var: ' + AName;
    Exit(True);
  end;
  S.Name := AName;
  S.Dest := '';
  S.Role := vrrNone;
  S.Running := False;
  S.Epoch := 0;
  S.SourceDbId := 0;
  S.LastSeq := 0;
  S.LastTsMs := 0;
  S.Shipped := 0;
  S.Applied := 0;
  S.UpdatedMs := VdbLogNowMs;
  S.LastMsg := 'olusturuldu';
  if not SaveSlot(p, S) then
  begin
    AMsg := 'slot dosyasi yazilamadi: ' + p;
    Exit(False);
  end;
  AMsg := 'slot olusturuldu: ' + AName;
  Result := True;
end;

function VdbReplCreate(ABe: IVdbBackend; const AName: string;
  out AMsg: string): Boolean;
var
  lk, lkErr: string;
begin
  AMsg := '';
  if not SlotFileName(AName) then
  begin
    AMsg := 'slot adi gecersiz (1-64 karakter: A-Z, 0-9, _, -)';
    Exit(False);
  end;
  ForceDirectories(VdbReplSlotDir(ABe.FilePath));
  lk := SlotLockDir(ABe, AName);
  if not ReplLockAcquire(lk, lkErr) then
  begin
    AMsg := lkErr;
    Exit(False);
  end;
  try
    Result := CreateSlotRaw(ABe, AName, AMsg);
  finally
    ReplLockRelease(lk);
  end;
end;

function VdbReplDrop(ABe: IVdbBackend; const AName: string;
  out AMsg: string): Boolean;
var
  p, lk, lkErr: string;
  S: TVdbReplSlotInfo;
begin
  AMsg := '';
  if not SlotFileName(AName) then
  begin
    AMsg := 'slot adi gecersiz: ' + AName;
    Exit(False);
  end;
  ForceDirectories(VdbReplSlotDir(ABe.FilePath));
  lk := SlotLockDir(ABe, AName);
  if not ReplLockAcquire(lk, lkErr) then
  begin
    AMsg := lkErr;
    Exit(False);
  end;
  try
    p := SlotPathOf(ABe, AName);
    if not FileExists(p) then
    begin
      AMsg := 'slot yok: ' + AName;
      Exit(False);
    end;
    if LoadSlot(p, S) and (S.Role <> vrrNone) then
    begin
      AMsg := 'slot etkin, once STOP REPLICATION: ' + AName;
      Exit(False);
    end;
    if not SysUtils.DeleteFile(p) then
    begin
      AMsg := 'slot silinemedi: ' + p;
      Exit(False);
    end;
    AMsg := 'slot silindi: ' + AName;
    Result := True;
  finally
    ReplLockRelease(lk);
  end;
end;

function VdbReplList(ABe: IVdbBackend): TVdbReplSlotArray;
var
  sr: TSearchRec;
  dir, p: string;
  S: TVdbReplSlotInfo;
  n: Integer;
begin
  Result := nil;
  n := 0;
  dir := VdbReplSlotDir(ABe.FilePath);
  if not DirectoryExists(dir) then Exit;
  if SysUtils.FindFirst(IncludeTrailingPathDelimiter(dir) + '*.slot', faAnyFile, sr) = 0 then
  begin
    repeat
      if (sr.Attr and faDirectory) <> 0 then Continue;
      p := IncludeTrailingPathDelimiter(dir) + sr.Name;
      if not LoadSlot(p, S) then Continue;
      SetLength(Result, n + 1);
      Result[n] := S;
      Inc(n);
    until SysUtils.FindNext(sr) <> 0;
    SysUtils.FindClose(sr);
  end;
end;

function FindSlot(ABe: IVdbBackend; const AName: string;
  out S: TVdbReplSlotInfo; out APath: string): Boolean;
begin
  APath := SlotPathOf(ABe, AName);
  Result := LoadSlot(APath, S);
end;

function ActiveSlot(ABe: IVdbBackend; out S: TVdbReplSlotInfo;
  out APath: string; out AMsg: string): Boolean;
var
  arr: TVdbReplSlotArray;
  i, n: Integer;
begin
  Result := False;
  AMsg := '';
  arr := VdbReplList(ABe);
  n := 0;
  for i := 0 to High(arr) do
    if (arr[i].Role <> vrrNone) and arr[i].Running then
    begin
      Inc(n);
      S := arr[i];
    end;
  if n = 0 then
  begin
    AMsg := 'etkin replikasyon slotu yok (START REPLICATION gerekli)';
    Exit;
  end;
  if n > 1 then
  begin
    AMsg := Format('%d etkin slot var; tek slot birakilmali (STOP REPLICATION)', [n]);
    Exit;
  end;
  APath := SlotPathOf(ABe, S.Name);
  Result := True;
end;

function DbLockDir(ABe: IVdbBackend): string;
begin
  Result := IncludeTrailingPathDelimiter(VdbReplSlotDir(ABe.FilePath)) +
    '_db.lock';
end;

{ SK19-08: runtime saglik kontrolu. Mimari yetenek (ReplSupported) yeterli
  DEGILDIR: ChangeLog nesnesi acik olsa bile son yazim/fsync basarisiz
  olabilir (FLogProblem). Bu durumda START/PUMP/PRUNE sessizce devam
  etmemeli; bos olmayan bir neden dondurulur. }
function ReplRuntimeProblem(ABe: IVdbBackend): string;
var
  s: string;
begin
  Result := '';
  if not ABe.ReplSupported then
  begin
    s := ABe.LogStatus;
    if s = '' then s := 'degisim gunlugu yok';
    Result := 'degisim gunlugu yok: ' + s;
    Exit;
  end;
  s := ABe.LogStatus;
  if s <> '' then
    Result := 'degisim gunlugu sagliksiz: ' + s;
end;

function VdbReplStart(ABe: IVdbBackend; AIsPrimary: Boolean;
  const AName, ADest: string; out AMsg: string): Boolean;
var
  S: TVdbReplSlotInfo;
  p, other, lk, lkErr: string;
  arr: TVdbReplSlotArray;
  i: Integer;
  host: IVdbReplHost;
  ep: QWord;
  rp: string;
begin
  AMsg := '';
  rp := ReplRuntimeProblem(ABe);
  if rp <> '' then
  begin
    AMsg := 'REPLICATION: ' + rp;
    Exit(False);
  end;
  if not SlotFileName(AName) then
  begin
    AMsg := 'slot adi gecersiz: ' + AName;
    Exit(False);
  end;
  if ADest = '' then
  begin
    AMsg := 'tasima dizini bos';
    Exit(False);
  end;
  ForceDirectories(VdbReplSlotDir(ABe.FilePath));
  lk := DbLockDir(ABe);
  if not ReplLockAcquire(lk, lkErr) then
  begin
    AMsg := lkErr;
    Exit(False);
  end;
  try
    { Baska etkin slot kalmasin: iki rol ayni anda kosmaz. }
    arr := VdbReplList(ABe);
    for i := 0 to High(arr) do
      if arr[i].Running and (arr[i].Role <> vrrNone) and (arr[i].Name <> AName) then
      begin
        AMsg := 'baska etkin slot var: ' + arr[i].Name;
        Exit(False);
      end;
    if not FindSlot(ABe, AName, S, p) then
    begin
      if not CreateSlotRaw(ABe, AName, other) then
      begin
        AMsg := other;
        Exit(False);
      end;
      if not FindSlot(ABe, AName, S, p) then
      begin
        AMsg := 'slot dosyasi okunamadi: ' + p;
        Exit(False);
      end;
    end;
    { SK19-11: STOP edilmis bir standby (rol vrrStandby) START ile sessizce
      birincile cevrilemez; aksi halde disal fencing onayi atlanirdi. Tek
      yol VdbReplPromoteFenced'dir. (Yeni slot / vrrNone / vrrPrimary
      etkilenmez.) }
    if AIsPrimary and (S.Role = vrrStandby) then
    begin
      AMsg := 'REPLICATION: standby dugumu START ile birincile cevrilemez; ' +
        'harici fencing onayi ile PROMOTE gerekli (epoch tek basina yetmez)';
      Exit(False);
    end;
    host := ReplHostOf(ABe);
    S.Dest := ADest;
    if AIsPrimary then
    begin
      { Replikasyon acikken gunluk durabilitesi ZORUNLUDUR. }
      if host <> nil then
        host.ReplEnsureDurableLog;
      ep := MaxEpoch(VdbReplList(ABe)) + 1;
      S.Role := vrrPrimary;
    end
    else
    begin
      if S.Epoch = 0 then
        ep := MaxEpoch(VdbReplList(ABe))
      else
        ep := S.Epoch;
      S.Role := vrrStandby;
    end;
    if ep > 0 then
      S.Epoch := ep;
    S.UpdatedMs := VdbLogNowMs;
    S.LastMsg := 'baslatildi';
    S.Running := True;
    if not SaveSlot(p, S) then
    begin
      AMsg := 'slot dosyasi yazilamadi: ' + p;
      Exit(False);
    end;
    if not WritePolicy(ABe.FilePath, S.Role, S.Epoch) then
    begin
      AMsg := 'replikasyon rol dosyasi yazilamadi';
      Exit(False);
    end;
    if host <> nil then
      host.ReplSetRole(S.Role, S.Epoch);
    { R-62: ikincil KALICI konumunu hemen bildirir; birincil budamayi ancak
      bu imzali bildirim dogruysa yapar. Yazilamazsa baslatma yine de surer,
      uyari gorunur ve budama guvenli tarafta kalir (ack yok = silme yok). }
    if not AIsPrimary then
      if not WriteAck(ABe, S, S.LastSeq, other) then
        AMsg := AMsg + ' [UYARI: ack yazilamadi: ' + other + ']';
    if AIsPrimary then
      AMsg := Format('PRIMARY replikasyon basladi (slot: %s, dest: %s, konum: %d, devir: %d)',
        [AName, ADest, S.LastSeq, S.Epoch])
    else
      AMsg := Format('STANDBY replikasyon basladi (slot: %s, kaynak: %s, konum: %d, devir: %d)',
        [AName, ADest, S.LastSeq, S.Epoch]);
    Result := True;
  finally
    ReplLockRelease(lk);
  end;
end;

function VdbReplStop(ABe: IVdbBackend; out AMsg: string): Boolean;
var
  S: TVdbReplSlotInfo;
  p, lk, lkErr: string;
  host: IVdbReplHost;
  oldRole, polRole: TVdbReplRole;
begin
  AMsg := '';
  ForceDirectories(VdbReplSlotDir(ABe.FilePath));
  lk := DbLockDir(ABe);
  if not ReplLockAcquire(lk, lkErr) then
  begin
    AMsg := 'STOP: ' + lkErr;
    Exit(False);
  end;
  try
    if not ActiveSlot(ABe, S, p, AMsg) then
    begin
      AMsg := 'STOP: ' + AMsg;
      Exit(False);
    end;
    oldRole := S.Role;
    S.Running := False;
    { RPL-03 / SKILL18 Task3-6: STOP, bir STANDBY'yi SESSIZCE YAZILABILIR
      yapmamalidir. Rol vrrNone'a dusurulurse backend RequireWritable'dan
      gecer ve iki dugum ayni anda yazar (split-brain). Bu yuzden:
        - standby: slot rolu KORUNUR (Running=False ile kosmaz), kalici rol
          dosyasi da vrrStandby yazilir -> yeniden acilista salt-okunur kalir;
          yazmak icin acik PROMOTE gerekir,
        - primary: rol vrrNone -> yazma zaten serbest. }
    if oldRole = vrrStandby then
    begin
      S.Role := vrrStandby;
      polRole := vrrStandby;
    end
    else
    begin
      S.Role := vrrNone;
      polRole := vrrNone;
    end;
    S.UpdatedMs := VdbLogNowMs;
    S.LastMsg := 'durduruldu';
    if not SaveSlot(p, S) then
    begin
      AMsg := 'slot dosyasi yazilamadi: ' + p;
      Exit(False);
    end;
    if not WritePolicy(ABe.FilePath, polRole, S.Epoch) then
    begin
      AMsg := 'replikasyon rol dosyasi yazilamadi';
      Exit(False);
    end;
    host := ReplHostOf(ABe);
    if host <> nil then
      host.ReplSetRole(polRole, S.Epoch);
    if polRole = vrrStandby then
      AMsg := 'replikasyon durduruldu (salt-okunur standby; yazmak icin PROMOTE) (konum: ' +
        IntToStr(S.LastSeq) + ')'
    else
      AMsg := 'replikasyon durduruldu (slot: ' + S.Name + ', konum: ' +
        IntToStr(S.LastSeq) + ')';
    Result := True;
  finally
    ReplLockRelease(lk);
  end;
end;

function VdbReplPromoteFenced(ABe: IVdbBackend; const AFenceEvidence: string;
  out AMsg: string): Boolean;
var
  S: TVdbReplSlotInfo;
  p, lk, lkErr, fence, fenceErr: string;
  host: IVdbReplHost;
  arr: TVdbReplSlotArray;
  i, n: Integer;
begin
  AMsg := '';
  { SK19-11: onaysiz terfi YOK. Bos onay, "eski birincil durduruldu"
    kontrolunun atlandigi anlamina gelir; epoch bunu telafi etmez. }
  fence := Trim(AFenceEvidence);
  if fence = '' then
  begin
    AMsg := 'PROMOTE: harici fencing onayi gerekli. Epoch tek basina ' +
      'split-brain korumasi degildir; eski birincilin durduruldugunu ' +
      'dogrulayip VdbReplPromoteFenced(..., <kanit>) kullanin';
    Exit(False);
  end;
  ForceDirectories(VdbReplSlotDir(ABe.FilePath));
  lk := DbLockDir(ABe);
  if not ReplLockAcquire(lk, lkErr) then
  begin
    AMsg := 'PROMOTE: ' + lkErr;
    Exit(False);
  end;
  try
    { RPL-03: STOP edilmis bir standby (Running=False, Role=vrrStandby)
      de terfi ettirilebilmelidir; aksi halde STOP sonrasi dugum sonsuza
      kadar salt-okunur kalirdi. Etkin slot yoksa rol atanmis tek slot
      aranir; birden fazla rol varsa terfi REDDEDILIR (belirsiz). }
    arr := VdbReplList(ABe);
    n := 0;
    for i := 0 to High(arr) do
      if arr[i].Role <> vrrNone then
      begin
        Inc(n);
        S := arr[i];
      end;
    if n = 0 then
    begin
      AMsg := 'PROMOTE: rol atanmis slot yok (START REPLICATION gerekli)';
      Exit(False);
    end;
    if n > 1 then
    begin
      AMsg := Format('PROMOTE: %d rol atanmis slot var; tek slot birakilmali', [n]);
      Exit(False);
    end;
    p := SlotPathOf(ABe, S.Name);
    if S.Role <> vrrStandby then
    begin
      AMsg := 'PROMOTE: yalnizca standby terfi ettirilebilir';
      Exit(False);
    end;
    host := ReplHostOf(ABe);
    if host <> nil then
      host.ReplEnsureDurableLog;
    S.Epoch := S.Epoch + 1;
    S.Role := vrrPrimary;
    S.Running := True;
    S.UpdatedMs := VdbLogNowMs;
    S.LastMsg := 'terfi ettirildi';
    if not SaveSlot(p, S) then
    begin
      AMsg := 'PROMOTE: slot dosyasi yazilamadi';
      Exit(False);
    end;
    if not WritePolicy(ABe.FilePath, vrrPrimary, S.Epoch) then
    begin
      AMsg := 'PROMOTE: rol dosyasi yazilamadi';
      Exit(False);
    end;
    if host <> nil then
      host.ReplSetRole(vrrPrimary, S.Epoch);
    { Onay KALICI denetim kaydina yazilir. Yazilamazsa terfi geri alinmaz
      (rol zaten uygulandi) ama operator acik uyari gorur. }
    if not WriteFenceRecord(ABe.FilePath, S.Name, S.Epoch, fence, fenceErr) then
      AMsg := Format('terfi tamam (slot: %s, devir: %d) [UYARI: fencing ' +
        'kaydi yazilamadi: %s]', [S.Name, S.Epoch, fenceErr])
    else
      AMsg := Format('terfi tamam (slot: %s, devir: %d); harici fencing ' +
        'DOGRULANMADI, operator onayi kaydedildi', [S.Name, S.Epoch]);
    Result := True;
  finally
    ReplLockRelease(lk);
  end;
end;

function VdbReplPromote(ABe: IVdbBackend; out AMsg: string): Boolean;
begin
  { SK19-11: eski imza korunur ama ARTIK ONAYSIZ TERFI ETMEZ; cagirani
    acik mesajla VdbReplPromoteFenced'a yonlendirir. }
  Result := VdbReplPromoteFenced(ABe, '', AMsg);
end;

function VdbReplPump(ABe: IVdbBackend; out ACount: Int64;
  out ABaseInstalled: Boolean; out AMsg: string): Boolean;
var
  S: TVdbReplSlotInfo;
  p, err, lk, lkErr, ackWarn, rp: string;
  n: Int64;
begin
  ACount := 0;
  ABaseInstalled := False;
  AMsg := '';
  rp := ReplRuntimeProblem(ABe);
  if rp <> '' then
  begin
    AMsg := 'REPLICATION: ' + rp;
    Exit(False);
  end;
  ForceDirectories(VdbReplSlotDir(ABe.FilePath));
  { Slot adini once oku; kilit dosyasi ada baglidir. }
  if not ActiveSlot(ABe, S, p, AMsg) then Exit(False);
  lk := SlotLockDir(ABe, S.Name);
  if not ReplLockAcquire(lk, lkErr) then
  begin
    AMsg := lkErr;
    Exit(False);
  end;
  try
    { Kilit altinda slotu yeniden oku: baska bir PUMP/STOP araya giremez. }
    if not ActiveSlot(ABe, S, p, AMsg) then Exit(False);
    if S.Role = vrrPrimary then
      n := ShipOnce(ABe, S, err)
    else
      n := ApplyOnce(ABe, S, ABaseInstalled, err);
    ACount := n;
    if S.Role = vrrPrimary then
      Inc(S.Shipped, n)
    else
      Inc(S.Applied, n);
    S.UpdatedMs := VdbLogNowMs;
    if err <> '' then
      S.LastMsg := err
    else if n > 0 then
      S.LastMsg := Format('%d grup islendi (konum %d)', [n, S.LastSeq])
    else
      S.LastMsg := 'yeni grup yok';
    if not SaveSlot(p, S) then
    begin
      AMsg := 'slot konumu kaydedilemedi; PUMP BASARISIZ: ' + p;
      Exit(False);
    end;
    { R-62: ack, KALICI slot konumundan SONRA yazilir. Once yazmak, slot
      dosyasi kaydedilemezse birincile "uygulandi" yalani soylerdi. }
    ackWarn := '';
    if (S.Role = vrrStandby) and ((n > 0) or (err <> '')) then
      if not WriteAck(ABe, S, S.LastSeq, lkErr) then
        ackWarn := ' [UYARI: ack yazilamadi: ' + lkErr + ']';
    if err <> '' then
    begin
      AMsg := err + ackWarn;
      Exit(False);
    end;
    if S.Role = vrrPrimary then
      AMsg := Format('PUMP: %d grup tasindi (slot: %s, konum: %d)',
        [n, S.Name, S.LastSeq]) + ackWarn
    else
      AMsg := Format('PUMP: %d grup uygulandi (slot: %s, konum: %d)',
        [n, S.Name, S.LastSeq]) + ackWarn;
    Result := True;
  finally
    ReplLockRelease(lk);
  end;
end;

function VdbReplDbId(ABe: IVdbBackend): QWord;
var
  host: IVdbReplHost;
begin
  Result := 0;
  if ABe = nil then Exit;
  host := ReplHostOf(ABe);
  if host <> nil then
    Result := host.ReplDbId;
end;

function VdbDebugPathInsideDir(const ADir, APath: string): Boolean;
begin
  Result := ReplPathInsideDir(ADir, APath);
end;

function VdbDebugRejectReparse(const APath: string; out AErr: string): Boolean;
begin
  Result := ReplRejectReparse(APath, AErr);
end;

function VdbReplStatus(ABe: IVdbBackend; out AInfo: TVdbReplSlotInfo): Boolean;
var
  p, msg: string;
  arr: TVdbReplSlotArray;
  i, n: Integer;
begin
  AInfo.Name := '';
  AInfo.Dest := '';
  AInfo.Role := vrrNone;
  AInfo.Running := False;
  AInfo.Epoch := 0;
  AInfo.LastSeq := 0;
  AInfo.LastTsMs := 0;
  AInfo.Shipped := 0;
  AInfo.Applied := 0;
  AInfo.UpdatedMs := 0;
  AInfo.LastMsg := '';
  Result := ActiveSlot(ABe, AInfo, p, msg);
  if Result then Exit;
  { RPL-03: STOP edilmis standby de raporlanir (Running=False ile). }
  arr := VdbReplList(ABe);
  n := 0;
  for i := 0 to High(arr) do
    if arr[i].Role <> vrrNone then
    begin
      Inc(n);
      AInfo := arr[i];
    end;
  Result := n = 1;
end;

{ --- R-61: gecikme/saglik tanisi ----------------------------------------- }

{ Tasima dizinindeki en buyuk grup seq'i ve o dosyanin yasi. Dizin yoksa
  hata DEGILDIR (-1 doner): birincil henuz hicbir sey tasimamis olabilir.
  Dizin bir baglanti (reparse) ise TARAMA REDDEDILIR: aksi halde tani,
  R-59'un kapattigi kacis yolunu arka kapidan acardi. }
function TransportNewestSeq(const ADir: string; out ANewestSeq, AAgeMs: Int64;
  out AErr: string): Boolean;
var
  sr: TSearchRec;
  seq: Int64;
  found: Boolean;
begin
  Result := False;
  ANewestSeq := -1;
  AAgeMs := -1;
  AErr := '';
  if not DirectoryExists(ADir) then
  begin
    Result := True;
    Exit;
  end;
  if not ReplRejectReparse(ADir, AErr) then Exit;
  found := False;
  if SysUtils.FindFirst(IncludeTrailingPathDelimiter(ADir) + 'g-*.vrgp',
    faAnyFile, sr) = 0 then
  begin
    repeat
      if (sr.Attr and faDirectory) = 0 then
      begin
        seq := FileNameSeq(sr.Name);
        if (seq >= 0) and ((not found) or (seq > ANewestSeq)) then
        begin
          found := True;
          ANewestSeq := seq;
          { Yerel saat ile DOS zaman damgasi ayni tabandadir; 2 sn
            cozunurluk ve saat geri alma nedeniyle yas yakit gostergesidir,
            adli bir olcum degil. Negatif yas 0'a kirpilir. }
          AAgeMs := Round((Now - FileDateToDateTime(sr.Time)) * 86400000.0);
          if AAgeMs < 0 then
            AAgeMs := 0;
        end;
      end;
    until SysUtils.FindNext(sr) <> 0;
    SysUtils.FindClose(sr);
  end;
  Result := True;
end;

function VdbReplHealth(ABe: IVdbBackend; out AInfo: TVdbReplHealth;
  out AMsg: string): Boolean;
var
  S: TVdbReplSlotInfo;
  arr: TVdbReplSlotArray;
  p, msg, err, dir: string;
  n, i: Integer;
  rt: Boolean;
  rd: TVdbLogReader;
  minS, maxS, newest, age: Int64;
  first, gapAt: Int64;
  files: TStringList;
begin
  AInfo.Name := '';
  AInfo.Role := vrrNone;
  AInfo.Running := False;
  AInfo.Epoch := 0;
  AInfo.State := vhsNoSlot;
  AInfo.SourceSeq := -1;
  AInfo.LocalSeq := -1;
  AInfo.GapSeqs := -1;
  AInfo.NewestGroupAgeMs := -1;
  AInfo.Supported := False;
  AInfo.Healthy := False;
  AInfo.GapAt := 0;
  AInfo.GapDetected := False;
  AInfo.NeedsReseed := False;
  AInfo.LogProblem := '';
  AMsg := '';
  Result := False;

  rt := ActiveSlot(ABe, S, p, msg);
  if not rt then
  begin
    { R-57: STOP edilmis tek rol slotu da raporlanir (Running=False). }
    arr := VdbReplList(ABe);
    n := 0;
    for i := 0 to High(arr) do
      if arr[i].Role <> vrrNone then
      begin
        Inc(n);
        S := arr[i];
      end;
    if n = 0 then
    begin
      AMsg := 'etkin replikasyon slotu yok (START REPLICATION gerekli)';
      Exit;
    end;
    if n > 1 then
    begin
      AMsg := Format('%d slot rol tasiyor; tek slot birakilmali', [n]);
      Exit;
    end;
  end;

  AInfo.Name := S.Name;
  AInfo.Role := S.Role;
  AInfo.Running := S.Running;
  AInfo.Epoch := S.Epoch;
  AInfo.LocalSeq := S.LastSeq;
  { SK19-08: mimari yetenek ve RUNTIME sagligi ayridir. ChangeLog nesnesi
    acik olsa bile FLogProblem doluysa replikasyon saglikli DEGILDIR. }
  AInfo.Supported := ABe.ReplSupported;
  AInfo.LogProblem := ABe.LogStatus;
  AInfo.Healthy := AInfo.Supported and (AInfo.LogProblem = '');

  if not S.Running then
  begin
    AInfo.State := vhsStopped;
    Result := True;
    Exit;
  end;

  if S.Dest = '' then
  begin
    AInfo.State := vhsNoTransport;
    AInfo.Healthy := False;
    Result := True;
    Exit;
  end;

  dir := IncludeTrailingPathDelimiter(S.Dest) + S.Name;
  if not TransportNewestSeq(dir, newest, age, err) then
  begin
    AMsg := err;
    AInfo.State := vhsNoTransport;
    AInfo.Healthy := False;
    Exit;
  end;
  AInfo.NewestGroupAgeMs := age;

  if S.Role = vrrPrimary then
  begin
    if ABe.ReplSupported then
    begin
      rd := TVdbLogReader.Create(ABe.FilePath, ReplLogKeyOf(ABe));
      try
        if rd.SeqRange(minS, maxS) then
          AInfo.SourceSeq := maxS;
      finally
        rd.Free;
      end;
    end;
  end
  else
    AInfo.SourceSeq := newest;

  if (AInfo.SourceSeq >= 0) and (AInfo.LocalSeq >= 0) then
  begin
    AInfo.GapSeqs := AInfo.SourceSeq - AInfo.LocalSeq;
    if AInfo.GapSeqs < 0 then
      AInfo.GapSeqs := 0;
  end;

  { SK19-08: tasima zincirindeki GERCEK bosluk (eksik seq) aranir. Seq farki
    tek basina yetmez: 3,4,6 varsa fark 1 olur ama 5 KAYIPTIR ve sessizce
    atlanmamalidir. CollectGroupFiles boslukta durur, atlamaz. }
  files := CollectGroupFiles(dir, S.LastSeq, VDBREPL_BATCH, first, gapAt);
  try
    AInfo.GapAt := gapAt;
    AInfo.GapDetected := gapAt <> 0;
  finally
    files.Free;
  end;

  if AInfo.SourceSeq < 0 then
    AInfo.State := vhsNoTransport
  else if AInfo.GapDetected then
    AInfo.State := vhsDegraded
  else if AInfo.GapSeqs > 0 then
    AInfo.State := vhsBacklog
  else
    AInfo.State := vhsCurrent;

  { SK19-08: gunluk sorunu "current" raporlanmasini EZER. }
  if AInfo.LogProblem <> '' then
  begin
    if AInfo.State <> vhsNoTransport then
      AInfo.State := vhsDegraded;
    AInfo.Healthy := False;
  end;

  AInfo.Healthy := AInfo.Supported and (AInfo.LogProblem = '') and
    (not AInfo.GapDetected);
  AInfo.NeedsReseed := AInfo.GapDetected or
    ((AInfo.LogProblem <> '') and S.Running);

  if AInfo.LogProblem <> '' then
    AMsg := 'degisim gunlugu sagliksiz: ' + AInfo.LogProblem;
  if AInfo.GapDetected then
  begin
    if AMsg <> '' then AMsg := AMsg + '; ';
    AMsg := AMsg + Format(
      'tasima zincirinde bosluk: eksik seq %d (slot yeniden kurulmali)',
      [AInfo.GapAt]);
  end;
  Result := True;
end;


{ --- R-62: ack'e bagli budama -------------------------------------------- }

function VdbReplPrune(ABe: IVdbBackend; out AResult: TVdbReplPruneResult;
  out AMsg: string): Boolean;
var
  S: TVdbReplSlotInfo;
  p, lk, lkErr, dir, err, rp: string;
  tkey: TBytes;
  ackSeq, minSeq, seq, size: Int64;
  sr: TSearchRec;
  names: TStringList;
  i: Integer;
  pr: TVdbLogPruneResult;
  host: IVdbReplHost;
  rd: TVdbLogReader;
  logMin, logMax: Int64;
begin
  AResult.AckSeq := 0;
  AResult.DroppedGroups := 0;
  AResult.DroppedSegments := 0;
  AResult.DroppedBaseFiles := 0;
  AResult.BytesFreed := 0;
  AMsg := '';
  Result := False;
  rp := ReplRuntimeProblem(ABe);
  if rp <> '' then
  begin
    AMsg := 'PRUNE: ' + rp;
    Exit;
  end;
  if not ActiveSlot(ABe, S, p, AMsg) then
  begin
    AMsg := 'PRUNE: ' + AMsg;
    Exit;
  end;
  if S.Role <> vrrPrimary then
  begin
    AMsg := 'PRUNE: yalnizca birincil budama yapar (bu dugum: ' +
      RoleToStr(S.Role) + ')';
    Exit;
  end;
  if S.Dest = '' then
  begin
    AMsg := 'PRUNE: tasima dizini bos';
    Exit;
  end;
  lk := SlotLockDir(ABe, S.Name);
  if not ReplLockAcquire(lk, lkErr) then
  begin
    AMsg := 'PRUNE: ' + lkErr;
    Exit;
  end;
  try
    { Kilit altinda yeniden oku: baska bir PUMP/STOP araya giremez. }
    if not ActiveSlot(ABe, S, p, AMsg) then
    begin
      AMsg := 'PRUNE: ' + AMsg;
      Exit;
    end;
    if S.Role <> vrrPrimary then
    begin
      AMsg := 'PRUNE: slot degisti; yalnizca birincil budama yapar';
      Exit;
    end;
    dir := IncludeTrailingPathDelimiter(S.Dest) + S.Name;
    if not DirectoryExists(dir) then
    begin
      AMsg := 'PRUNE: tasima dizini yok: ' + dir;
      Exit;
    end;
    if not ReplRejectReparse(dir, err) then
    begin
      AMsg := 'PRUNE: ' + err;
      Exit;
    end;
    tkey := ReplTransportKeyOf(ReplLogKeyOf(ABe));
    if not ReadAck(dir, S.Name, VdbReplDbId(ABe), tkey, ackSeq, err) then
    begin
      AMsg := 'PRUNE REDDEDILDI: ' + err;
      Exit;
    end;
    if ackSeq < 1 then
    begin
      AMsg := 'PRUNE REDDEDILDI: ack henuz ilerlemedi (seq ' +
        IntToStr(ackSeq) + ')';
      Exit;
    end;
    { Slot konumundan ileri bir ack (bozuk/elle yazilmis) kabul edilmez. }
    if ackSeq > S.LastSeq then
      ackSeq := S.LastSeq;
    AResult.AckSeq := ackSeq;
    host := ReplHostOf(ABe);

    { Kaynak gunluk budanacaksa IKI onkosul:
      (a) birincil konumu gunlugun UCUNDA olmali; aksi halde tasinmamis
          gruplar budanip standby'a ulasamazdi,
      (b) budamadan once TAZE taban alinir; silinen onek bir tabanla
          kapsanir (PITR zinciri kirilmaz). }
    if host <> nil then
    begin
      rd := TVdbLogReader.Create(ABe.FilePath, ReplLogKeyOf(ABe));
      try
        if not rd.SeqRange(logMin, logMax) then
        begin
          AMsg := 'PRUNE REDDEDILDI: kaynak gunluk okunamadi';
          Exit;
        end;
      finally
        rd.Free;
      end;
      if S.LastSeq < logMax then
      begin
        AMsg := Format('PRUNE REDDEDILDI: tasinmamis grup var ' +
          '(konum %d, gunluk ucu %d); once PUMP', [S.LastSeq, logMax]);
        Exit;
      end;
      host.ReplEnsureLogBase;
    end;

    { Tasima dizini: EN KUCUK seq (taban isareti) ve ack'ten yeni her sey
      korunur. Ack'in altindaki ara gruplar zaten uygulanmistir; en kucuk
      dosya yeni ikincilin baslangic noktasidir. bases/ dizinine
      DOKUNULMAZ. }
    names := TStringList.Create;
    try
      minSeq := -1;
      if SysUtils.FindFirst(IncludeTrailingPathDelimiter(dir) + 'g-*.vrgp',
        faAnyFile, sr) = 0 then
      begin
        try
          repeat
            if (sr.Attr and faDirectory) = 0 then
            begin
              seq := FileNameSeq(sr.Name);
              if seq >= 0 then
              begin
                if (minSeq < 0) or (seq < minSeq) then
                  minSeq := seq;
                names.Add(sr.Name);
              end;
            end;
          until SysUtils.FindNext(sr) <> 0;
        finally
          SysUtils.FindClose(sr);
        end;
      end;
      for i := 0 to names.Count - 1 do
      begin
        seq := FileNameSeq(names[i]);
        if (minSeq >= 0) and (seq > minSeq) and (seq < ackSeq) then
        begin
          p := IncludeTrailingPathDelimiter(dir) + names[i];
          size := ReplFileSize(p);
          if not SysUtils.DeleteFile(p) then
          begin
            AMsg := Format('PRUNE: grup silinemedi: %s (tasima %d, gunluk %d silindi)',
              [names[i], AResult.DroppedGroups, AResult.DroppedSegments]);
            Exit;
          end;
          Inc(AResult.DroppedGroups);
          if size > 0 then
            Inc(AResult.BytesFreed, size);
        end;
      end;
    finally
      names.Free;
    end;

    { Kaynak gunluk: en yeni taban ve ack'ten yeni her grup korunur. }
    if not VdbLogPruneToSeq(ABe.FilePath, ackSeq, 1, pr, err,
      ReplLogKeyOf(ABe)) then
    begin
      AMsg := Format('PRUNE: tasima budandi (%d grup); kaynak gunluk budanamadi: %s',
        [AResult.DroppedGroups, err]);
      Exit;
    end;
    AResult.DroppedSegments := pr.DroppedSegments;
    AResult.DroppedBaseFiles := pr.DroppedBaseFiles;
    Inc(AResult.BytesFreed, pr.BytesFreed);
    AMsg := Format('PRUNE: ack %d; tasima %d grup, gunluk %d segment, ' +
      '%d taban imaji, %d bayt serbest',
      [AResult.AckSeq, AResult.DroppedGroups, AResult.DroppedSegments,
       AResult.DroppedBaseFiles, AResult.BytesFreed]);
    Result := True;
  finally
    ReplLockRelease(lk);
  end;
end;

end.
