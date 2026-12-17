unit VDbEvents;

{ SK15-08: KALICI OLAY GUNLUGU (G5 ilk dilimi: publish/subscribe, POLL).

  TASARIM GEREKCESI (olculen):
    G5'in "push" varyanti (PgWire uzerinden istemciye async bildirim)
    VDbPgWire.pas'ta mumkun DEGIL: sokete yalnizca o baglantinin kendi
    parcacigi yazar, baska thread'den yazma icin kilit yoktur. Bu yuzden
    burada PUSH YOKTUR; olaylar diske yazilir ve her abone KENDI
    imlecinden POLL ile okur. Boylece oturum/thread durumu gerekmez ve
    sessiz yaris yerine acik bir "en az bir kez teslim" sozlesmesi olur.

  KALICILIK (duz metin; VDbJobs.pas emsali):
    <db dizini>vdb_events.log
      ilk satir  VDBEVENTS 1
      her olay   seq TAB channel TAB published_unix TAB payload
    <db dizini>vdb_subs.txt
      ilk satir  VDBSUBS 1
      her abone  name TAB channel TAB cursor_seq TAB created_unix TAB
                 delivered TAB last_delivered_unix
    Alan icindeki TAB/CR/LF ve '%' kacislanir. Yazim ".tmp" + eski dosyayi
    ".bak" yapma + rename ile yapilir; yarim yazilmis dosya birakilmaz.

  RETANSIYON (fail-closed):
    Otomatik temizlik YOKTUR. Gunluk VDB_EVENTS_MAX olaya ulasirsa PUBLISH
    HATA VERIR; sessizce en eski olayi dusurup "olay kayboldu" demez.
    Boylece "lost event" muhasebesi gerekmez: teslim edilmeyen olay
    gunlukte DURUR. Sinir, olculmus bir eksiklik olarak belgelenmistir.

  TESLIM SOZLESMESI:
    Abonelik olusturulurken imlec = o anki son seq'dir (gecmis olaylar
    aboneye gitmez). POLL imleci ILERLETIR ve once diske yazar; yazim
    basarisizsa ne satir doner ne de imlec ilerler (yanlis "teslim edildi"
    iddiasi yok; yeniden okuma tekrar teslim eder = en az bir kez). }

{$mode delphi}{$H+}

interface

uses
  SysUtils, Classes, DateUtils, VDbSync, VDbCryptoCore, VDbCryptoRandom,
  VDbBase64, VDbCrc32;

const
  VDB_EVENTS_FILE = 'vdb_events.log';
  VDB_EVENTS_MAGIC = 'VDBEVENTS 1';
  VDB_SUBS_FILE = 'vdb_subs.txt';
  VDB_SUBS_MAGIC = 'VDBSUBS 1';
  { SKILL16 sifreli bicim (ayni dosya, farkli baslik). Ic ice duz metin
    ayni eski bicimdir; sifreleme tum dosyayi sarar. }
  VDB_EVENTS_ENC_MAGIC = 'VDBEVTENC 1';
  VDB_SUBS_ENC_MAGIC = 'VDBSUBSENC 1';
  VDB_EV_ENC_NONCE = 16;
  VDB_EV_ENC_TAG = 32;
  { Retansiyon ust siniri: asilinca PUBLISH reddedilir (sessiz kirpma YOK). }
  VDB_EVENTS_MAX = 100000;
  VDB_EV_MAX_CHANNEL = 128;
  VDB_EV_MAX_PAYLOAD = 4096;
  VDB_EV_MAX_SUBNAME = 64;
  { SKILL16: defter kilidi icin en fazla bekleme. Kilit alinamazsa islem
    FAIL-CLOSED hata verir (kilitsiz yazim yok). }
  VDB_STORE_LOCK_TIMEOUT_MS = 10000;
  { SKILL21 §1: POLL teslimati ACK gelene kadar "acik" kalir. Teslimat
    paketinin (lease) gecerlilik suresi; sure dolunca olaylar YENI kimlikle
    yeniden teslim edilir (at-least-once). }
  VDB_EV_DELIVERY_LEASE_SEC = 60;
  { SKILL21 §2: iki dosyali (events + subs) migration'in ATOMIK olmasi icin
    tek aktif-generation pointer. Aktif generation yoksa ESKI tek-dosya
    bicimi (VDBEVENTS 1 / VDBEVTENC 1) kullanilir; yeni generation
    dizinindeki dosyalar AYNI bicimdir, yalniz yol degisir. Dosya sistemi
    iki replace'i atomik yapamadigi icin surum secimi tek pointer'dan olur. }
  VDB_EV_GEN_DIR = 'vdb_events.gen';
  VDB_EV_GEN_ACTIVE = 'ACTIVE';
  VDB_EV_GEN_MANIFEST = 'manifest.txt';
  VDB_EV_GEN_EVENTS = 'events';
  VDB_EV_GEN_SUBS = 'subs';
  VDB_EV_ACTIVE_MAGIC = 'VDBEVACT 1';
  VDB_EV_MANIFEST_MAGIC = 'VDBEVGEN 1';
  { SKILL21 §3: segmentli append-only gunluk. Sabit tek dosya bicimine geri
    DONULMEZ; PUBLISH yalniz son segmente ekler, tum gunlugu yeniden yazmaz.
    Her kayit: <uzunluk>#9<crc32>#9<govde>. Govde duz metinde
    seq#9kanal#9yayin#9yuk, sifreli depoda keyid/nonce/tag/ct zarfidir. }
  VDB_EV_SEG_EXT = '.vlog';
  VDB_EV_SEG_GLOB = 'seg-*.vlog';
  VDB_EV_SEG_MAX_BYTES = 1048576;
  VDB_EV_SEG_PLAIN_MAGIC = 'VDBEVLOG 1';
  VDB_EV_SEG_ENC_MAGIC = 'VDBEVLENC 1';

type
  { Amac-bagli anahtar turetimi (VDbChangeLog ile ayni desen). }
  TVdbEvCrypto = record
    Encrypted: Boolean;
    EncKey: TBytes;
    MacKey: TBytes;
    KeyId: QWord;
  end;
  TVdbEvent = record
    Seq: Int64;
    Channel: string;
    Payload: string;
    PublishedUnix: Int64;
  end;
  TVdbEventArray = array of TVdbEvent;

  TVdbSubscription = record
    Name: string;
    Channel: string;
    Cursor: Int64;          // ACK edilmis son seq (0 = hicbiri)
    CreatedUnix: Int64;
    Delivered: Integer;     // ACK edilmis teslimat sayisi
    LastDeliveredUnix: Int64;
    { SKILL21 §1: ACK tabanli teslimat durumu. Hepsi tek abonelik
      dosyasinda tutulur; tek atomik replace ile yazilir. }
    DSeq: Int64;            // bu abonelik icin teslimat kimligi sayaci
    PendId: Int64;          // acik (ACK bekleyen) teslimat kimligi; 0 = yok
    PendFrom: Int64;        // acik teslimatin ilk seq'i (dahil)
    PendUpTo: Int64;        // acik teslimatin son seq'i (dahil)
    PendExpires: Int64;     // lease bitis unix saniyesi
    LastAckId: Int64;       // en son ACK edilen kimlik (tekrar ACK icin)
    { SKILL22 §4: acik teslimatta GERCEKTEN gonderilen olay adedi. ACK,
      sayaci bu degerle dogrular ve artirir; global Seq aralik uzunlugu
      olay adedi degildir. 0 = bilinmiyor (eski 12 alanli dosya). }
    PendCount: Integer;
  end;
  TVdbSubscriptionArray = array of TVdbSubscription;
  { SKILL21 §3: segment listesi ve kanal->seq okuma indeksi. }
  TVdbIntArray = array of Integer;
  TVdbChanSeq = record
    Name: string;
    Seqs: array of Int64;
  end;
  TVdbChanSeqArray = array of TVdbChanSeq;

  TVdbEventStore = class
  private
    FEventsPath: string;
    FSubsPath: string;
    FEvents: TVdbEventArray;
    FSubs: TVdbSubscriptionArray;
    FLastErr: string;
    { Bir sonraki olaya verilecek seq. FEvents bos ise 1'dir. }
    FNextSeq: Int64;
    { SKILL16: amac-bagli anahtar (bos = duz metin defter, eski davranis). }
    FCrypto: TVdbEvCrypto;
    FMigratedPlain: Boolean;
    { SKILL21 §2: aktif generation modeli. FActiveGen = 0 ise eski tek
      dosya bicimi; > 0 ise dosyalar FGenDir/g-<N>/ altindadir. }
    FBaseDir: string;
    FGenDir: string;
    FActiveGen: Int64;
    FResolveErr: string;
    { SKILL21 §3: segmentli append-only gunluk. Segmentler defter
      dizinindedir; FSegMode=True ise gunluk segmentlerden okunur ve
      PUBLISH yalniz son segmente EKLER (tum dosyayi yeniden yazmaz). }
    FSegDir: string;
    FSegMode: Boolean;
    FSegActiveNo: Integer;
    FSegActiveSize: Int64;
    { Rotasyon esigi. Varsayilan VDB_EV_SEG_MAX_BYTES; isletim ve testler
      icin ayarlanabilir (govde/sozlesme degismez, yalniz segment boyu). }
    FSegMaxBytes: Integer;
    { SKILL21 §3 dayaniklilik politikasi. 1 = her kayitta fsync (varsayilan,
      kayipsiz). >1 = grup: fsync her N kayitta bir yapilir; en fazla N-1
      kayit "pencere" icinde kalir. Pencere yalniz fsync EDILMEMIS kuyrugu
      kapsar; ACK edilmis (yani okunmus) kayitlarin kaybi soz konusu degildir
      cunku ACK oncesi fsync zorunludur. }
    FSegSyncEvery: Integer;
    FSegSyncMs: Integer;
    FSegUnsynced: Integer;
    FSegLastSyncMs: QWord;
    { Aktif segmentin YAZMA akisi acik tutulur. Olculen: ayni dosyayi her
      publish'te yeniden acip kapatmak Windows'ta ~5 ms; acik akista yaz+fsync
      ~0,3 ms. Akis yalniz segment degisince kapatilir. }
    FSegStream: TFileStream;
    FSegStreamNo: Integer;
    FLogPath: string;
    { SKILL21 §3.2: kanal -> seq indeksi. Yalniz hizlandirma icindir;
      bozulursa/logla uyusmazsa gunlukten yeniden uretilir. }
    FChanIdx: TVdbChanSeqArray;
    function SegSyncDue: Boolean;
    function SegFlush(out AErr: string): Boolean;
    procedure SegInitPaths;
    function SegIsBaseLog: Boolean;
    function SegPath(ANo: Integer): string;
    function SegHeaderMagic: string;
    function SegPresent: Boolean;
    procedure ChanIdxReset;
    procedure ChanIdxAdd(const ACh: string; ASeq: Int64);
    function ChanIdxFind(const ACh: string): Integer;
    procedure MemAdd(const AEv: TVdbEvent);
    function EvIndexBySeq(ASeq: Int64): Integer;
    function PollRange(const ACh: string; AFrom, AUpTo: Int64; ALimit: Integer;
      out AEvs: TVdbEventArray): Boolean;
    function SegFrame(const AEv: TVdbEvent; out AErr: string): RawByteString;
    function SegParseFrame(const ALine: RawByteString; AEnc: Boolean;
      out AEv: TVdbEvent; out AErr: string): Integer;
    function SegReadRecords(const APath: string; ALast, AAllowPlain: Boolean;
      AStartOfs: Int64; out ATruncateTo: Int64; out AErr: string): Boolean;
    function SegList(out ANos: TVdbIntArray; out AErr: string): Boolean;
    function SegEnsure(out AErr: string): Boolean;
    function SegRefreshTail(out AErr: string): Boolean;
    function SegAppend(const AEv: TVdbEvent; out AErr: string): Boolean;
    function SegRotate(out AErr: string): Boolean;
    procedure SegCloseStream;
    function SegOpenStream(out AErr: string): Boolean;
    function BeginAppend(out AGuard: TVdbStoreLock; out AErr: string): Boolean;
    procedure ResolvePaths;
    function GenSubDir(AGen: Int64): string;
    function ActivePath: string;
    function ManifestPath(AGen: Int64): string;
    function ReadActiveGen(out AGen: Int64): Boolean;
    function WriteActiveGen(AGen: Int64; out AErr: string): Boolean;
    function WriteManifest(AGen: Int64; AState: string; out AErr: string): Boolean;
    function PurgePlaintextArtifacts(out AErr: string): Boolean;
    function IndexOfSub(const AName: string): Integer;
    procedure Seed;
    { SKILL16: mutasyonun TAMAMI ortak kilit altinda ve diskten TAZE
      yuklenmis durum uzerinden yapilir. Boylece iki surec/thread ayni
      seq'i uretemez ve birbirinin guncellemesini ezemez. }
    function LockPath: string;
    function AcquireLock(out AGuard: TVdbStoreLock; out AErr: string): Boolean;
    procedure EndWrite(var AGuard: TVdbStoreLock);
    function BeginWrite(out AGuard: TVdbStoreLock; out AErr: string): Boolean;
    { Kilit ALINMISKEN calisan cekirdekler. Genel metotlar "kilit zaten
      bende mi" bakip gerekirse kilit alir; ic cagrilar daima cekirdegi
      kullanir (ayni surecte ikinci dosya kilidi cakisir). }
    function LoadCore(AMigratePlain: Boolean): Boolean;
    function SaveEventsCore: Boolean;
    function SaveSubsCore: Boolean;
    function MigratePlaintextCore(out AErr: string): Boolean;
    { Iki dosya bicimini de cozer: duz metin (eski) veya sifreli zarf. }
    function SaveOne(const APath, APlainMagic, AEncMagic: string;
      SL: TStringList; out AErr: string): Boolean;
    function LoadOne(const APath, APlainMagic, AEncMagic: string;
      AMigratePlain: Boolean; out ASL: TStringList; out AErr: string): Boolean;
  public
    constructor Create(const AEventsPath, ASubsPath: string;
      const AKey: TBytes = nil);
    destructor Destroy; override;
    { Iki dosyayi da okur. Dosya yoksa bos (hata degil). Bozuk satir,
      azalan seq veya gunlugun ilerisinde imlec -> False + LastError.
      Sifreli depoda duz metin dosya ancak AMigratePlain=True ise kabul
      edilir (acik migration); aksi halde FAIL-CLOSED.
      SKILL16: kilit ALTINDA okur (yazmakta olan bir sureci beklemez,
      yarim/eski karisik goruntu olusmaz). }
    function Load(AMigratePlain: Boolean = False): Boolean;
    { Acik migration: duz metin dosyalari okuyup sifreli bicimde yeniden
      yazar. Basarisizlikta eski dosya DEGISMEZ (atomik yazim).
      SKILL16: migration'in TAMAMI tek kilit altinda. }
    function MigratePlaintext(out AErr: string): Boolean;
    { SK20: depo ZATEN sifreli bicimde mi? (Yalniz baslik okunur; dosya
      yok/okunamazsa False.) "MIGRATE EVENTS" komutunun idempotent
      davranmasi icin gerekir: zaten sifreliyse veriye DOKUNULMAZ. }
    function StoreEncrypted: Boolean;
    { SKILL16: dogrudan cagrildiginda da kilit alir; kilit zaten
      tutuluyorsa (Publish/Migrate icinden) yalniz cekirdegi kosar. }
    function SaveEvents: Boolean;
    function SaveSubs: Boolean;
    function LastError: string;
    function EventCount: Integer;
    function GetEvent(AIndex: Integer): TVdbEvent;
    function SubscriptionCount: Integer;
    function GetSubscription(AIndex: Integer): TVdbSubscription;
    function FindSubscription(const AName: string): Integer;
    { Olayi gunluge ekler ve diske yazar. Gunluk dolu ise REDDEDER.
      Basarisiz yazimda bellek de geri alinir (bellek/disk uyusmazligi yok). }
    function Publish(const AChannel, APayload: string; ANowUnix: Int64;
      out ASeq: Int64; out AErr: string): Boolean;
    { Yeni abonelik; imlec o anki son seq (gecmis teslim edilmez). }
    function Subscribe(const AName, AChannel: string; ANowUnix: Int64;
      out AErr: string): Boolean;
    function Unsubscribe(const AName: string): Boolean;
    { SKILL21 §1: Imlecten sonraki, kanala uyan en fazla ALimit olayi
      ACIK TESLIMAT olarak dondurur. Imlec ACK gelene kadar ILERLEMEZ.
      Acik teslimat yoksa yeni kimlik + lease verilip diske yazilir; ayni
      teslimat lease gecerliyken TEKRAR sorulursa AYNI kimlikle doner ve
      diske yazilmaz. Donen AEvents bos ise ADeliveryId = 0. }
    function Poll(const AName: string; ALimit: Integer; ANowUnix: Int64;
      out AEvents: TVdbEventArray; out ACursor: Int64;
      out ADeliveryId: Int64; out ALeaseExpires: Int64;
      out AErr: string): Boolean;
    { SKILL21 §1: Acik teslimati onaylar; imleci ilerletip Delivered'i
      artirir. Ayni kimlikle tekrar ACK idempotenttir (AAcked=False,
      dosya degismez). Bilinmeyen kimlik hata verir. }
    function Ack(const AName: string; ADeliveryId: Int64; ANowUnix: Int64;
      out AAcked: Boolean; out AErr: string): Boolean;
    { SKILL21 §3: segment rotasyon esigi (bayt). Yayinlanan kayitlar bu
      boyu asinca yeni segment acilir. 0 veya negatif = varsayilan. }
    property SegMaxBytes: Integer read FSegMaxBytes write FSegMaxBytes;
    { SKILL21 §3: kac kayitta bir fsync. 1 (varsayilan) = her kayit kalici.
      >1 = grup dayanikliligi; PUBLISH fsync'i bekletir, en fazla
      SegSyncEvery-1 kayit pencere icinde kalir. }
    property SegSyncEvery: Integer read FSegSyncEvery write FSegSyncEvery;
    { Grup modunda ek zaman tabani: son fsync'ten bu kadar ms gecince
      fsync yapilir (0 = kapali). }
    property SegSyncIntervalMs: Integer read FSegSyncMs write FSegSyncMs;
    { Henuz fsync edilmemis kayit sayisi (gozlem/teshis). }
    property SegUnsyncedRecords: Integer read FSegUnsynced;
    { Bekleyen kuyrugu hemen kalici hale getirir (grup modunda cagrilabilir).
      Herhangi bir hata fail-closed raporlanir. }
    function SegFlushNow(out AErr: string): Boolean;
  end;

{ Unix saniye (POLL/SHOW ciktilarinda kullanilir; testler de kullanir). }
function VdbEventNowUnix: Int64;

{ Tanilama sayaci: olay gunlugu icin yapilan basarili fsync'lerin toplami.
  Surec omru boyunca artar; dayaniklilik testleri kapanis/ACK/rotasyon
  yollarinda fsync'in gercekten yapildigini bununla dogrular. }
var
  VdbEventFsyncs: Int64;

implementation

{ SKILL21 §3: ileri bildirim (LoadCore'da kullanilir, govde asagida). }
function EvTruncateTo(const APath: string; ANewSize: Int64;
  out AErr: string): Boolean; forward;

function VdbEventNowUnix: Int64;
begin
  Result := DateTimeToUnix(Now, False);
end;

function Esc(const S: string): string;
var
  i: Integer;
  c: Char;
begin
  Result := '';
  for i := 1 to Length(S) do
  begin
    c := S[i];
    case c of
      '%': Result := Result + '%%';
      #9:  Result := Result + '%T';
      #13: Result := Result + '%R';
      #10: Result := Result + '%N';
    else
      Result := Result + c;
    end;
  end;
end;

function Unesc(const S: string): string;
var
  i: Integer;
  c: Char;
begin
  Result := '';
  i := 1;
  while i <= Length(S) do
  begin
    c := S[i];
    if (c = '%') and (i < Length(S)) then
    begin
      case S[i + 1] of
        '%': begin Result := Result + '%'; Inc(i, 2); Continue; end;
        'T': begin Result := Result + #9; Inc(i, 2); Continue; end;
        'R': begin Result := Result + #13; Inc(i, 2); Continue; end;
        'N': begin Result := Result + #10; Inc(i, 2); Continue; end;
      end;
    end;
    Result := Result + c;
    Inc(i);
  end;
end;

function SplitTab(const S: string): TStringList;
var
  i: Integer;
  cur: string;
begin
  Result := TStringList.Create;
  cur := '';
  for i := 1 to Length(S) do
    if S[i] = #9 then
    begin
      Result.Add(cur);
      cur := '';
    end
    else
      cur := cur + S[i];
  Result.Add(cur);
end;

function EvStrBytes(const S: string): TBytes;
var
  i: Integer;
begin
  SetLength(Result, Length(S));
  for i := 1 to Length(S) do
    Result[i - 1] := Ord(S[i]);
end;

{ SKILL21 §2: generation manifesti icin dosya boyutu (dosya yoksa 0). }
function EvFileSize64(const APath: string): Int64;
var
  fs: TFileStream;
begin
  Result := 0;
  if not FileExists(APath) then Exit;
  try
    fs := TFileStream.Create(APath, fmOpenRead or fmShareDenyNone);
    try
      Result := fs.Size;
    finally
      fs.Free;
    end;
  except
    Result := 0;
  end;
end;

function EvBytesStr(const B: TBytes): string;
var
  i: Integer;
begin
  SetLength(Result, Length(B));
  for i := 1 to Length(B) do
    Result[i] := Chr(B[i - 1]);
end;

procedure EvDerive(const AKey: TBytes; out C: TVdbEvCrypto);
var
  master, h: TBytes;
begin
  FillChar(C, SizeOf(C), 0);
  if Length(AKey) = 0 then Exit;
  if Length(AKey) > 64 then
    master := VDbSha256(AKey)
  else
  begin
    SetLength(master, Length(AKey));
    Move(AKey[0], master[0], Length(AKey));
  end;
  C.Encrypted := True;
  { Amac bagi: olay deposu anahtari gunluk/replikasyon anahtarlarindan
    AYRI turetilir (ayni ham anahtar farkli amaclarda kullanilmaz). }
  C.EncKey := VDbHmacSha256(master, EvStrBytes('VDBEVT-ENC-v1'));
  C.MacKey := VDbHmacSha256(master, EvStrBytes('VDBEVT-MAC-v1'));
  h := VDbSha256(master);
  Move(h[0], C.KeyId, 8);
end;

function EvMacEqual(const A, B: TBytes): Boolean;
var
  i, d: Integer;
begin
  Result := False;
  if (Length(A) <> Length(B)) or (Length(A) = 0) then Exit;
  d := 0;
  for i := 0 to High(A) do
    d := d or (A[i] xor B[i]);
  Result := d = 0;
end;

{ Bozuk base64 istisna firlatabilir; cozme yolu FAIL-CLOSED. }
function EvB64Dec(const S: string): TBytes;
begin
  Result := nil;
  try
    Result := VDbBase64Decode(S);
  except
    Result := nil;
  end;
end;

{ 16 haneli onaltilik keyid -> QWord. Gecersizse 0 (hicbir gercek keyid 0
  degildir: SHA-256'nin ilk 8 bayti 0 olabilir ama pratikte test edilir;
  yanlis anahtar yine MAC'te reddedilir). }
function EvHexQWord(const S: string): QWord;
var
  i: Integer;
  d: Integer;
begin
  Result := 0;
  if Length(S) <> 16 then Exit;
  for i := 1 to 16 do
  begin
    case S[i] of
      '0'..'9': d := Ord(S[i]) - Ord('0');
      'a'..'f': d := Ord(S[i]) - Ord('a') + 10;
      'A'..'F': d := Ord(S[i]) - Ord('A') + 10;
    else
      Exit;
    end;
    Result := (Result shl 4) or QWord(d);
  end;
end;

{ Duz metin satirlarini sifreli zarfa cevirip ATOMİK yazar.
  Zarf (tamamı ASCII):
    <ENC_MAGIC>
    keyid <16 hex>
    nonce <b64>
    tag   <b64>
    <b64 sifreli govde>
  MAC: keyid+nonce+govde satirlarinin ham baytlari uzerinde. Nonce her
  yazimda CSPRNG'den gelir; ayni anahtar altinda tekrar ihtimali ihmal
  edilebilir. Uretilemezse yazim FAIL-CLOSED. }
function EvEncryptLines(const AEncMagic: string; SL: TStringList;
  const C: TVdbEvCrypto; out ALines: TStringList; out AErr: string): Boolean;
var
  plain, nonce, ct, mac, macIn: TBytes;
  ctx: TVdbAes256Ctr;
begin
  Result := False;
  AErr := '';
  ALines := nil;
  plain := EvStrBytes(SL.Text);
  nonce := nil;
  if not VDbCryptoOsRandomBytes(nonce, VDB_EV_ENC_NONCE) then
  begin
    AErr := 'olay deposu: nonce uretilemedi (CSPRNG), sifreli yazim durduruldu';
    Exit;
  end;
  SetLength(ct, Length(plain));
  if Length(plain) > 0 then
  begin
    VDbAes256CtrInit(C.EncKey, @nonce[0], ctx);
    VDbAes256CtrCrypt(ctx, @plain[0], @ct[0], Length(plain));
  end;
  { MAC girdisi: baslik (tag satiri haric) + govde. }
  macIn := EvStrBytes(AEncMagic + #10 + 'keyid ' + IntToHex(C.KeyId, 16) +
    #10 + 'nonce ' + string(VDbBase64Encode(nonce)) + #10);
  SetLength(macIn, Length(macIn) + Length(ct));
  if Length(ct) > 0 then
    Move(ct[0], macIn[Length(macIn) - Length(ct)], Length(ct));
  mac := VDbHmacSha256(C.MacKey, macIn);
  ALines := TStringList.Create;
  ALines.Add(AEncMagic);
  ALines.Add('keyid ' + IntToHex(C.KeyId, 16));
  ALines.Add('nonce ' + string(VDbBase64Encode(nonce)));
  ALines.Add('tag ' + string(VDbBase64Encode(mac)));
  ALines.Add(string(VDbBase64Encode(ct)));
  Result := True;
end;

{ Sifreli zarfi cozer. Tag ONCE dogrulanir; yanlis anahtar, degistirilmis
  veya kesilmis dosya -> False (duz metin sizintisi yok). }
function EvDecryptLines(const AEncMagic: string; SL: TStringList;
  const C: TVdbEvCrypto; out APlain: TStringList; out AErr: string): Boolean;
var
  i: Integer;
  nonceB, tagB, ctB, mac, macIn: TBytes;
  keyId: QWord;
  ctx: TVdbAes256Ctr;
  ctStr, nonceStr, keyIdStr: string;
begin
  Result := False;
  AErr := '';
  APlain := nil;
  if SL.Count < 5 then
  begin
    AErr := 'olay deposu: sifreli dosya eksik/kesilmis';
    Exit;
  end;
  if Trim(SL[0]) <> AEncMagic then
  begin
    AErr := 'olay deposu: sifreli baslik gecersiz';
    Exit;
  end;
  keyIdStr := Copy(Trim(SL[1]), 7, 64);
  nonceStr := Copy(Trim(SL[2]), 7, 4096);
  if (not SameText(Copy(Trim(SL[1]), 1, 6), 'keyid ')) or
     (not SameText(Copy(Trim(SL[2]), 1, 6), 'nonce ')) or
     (not SameText(Copy(Trim(SL[3]), 1, 4), 'tag ')) then
  begin
    AErr := 'olay deposu: sifreli zarf alanlari gecersiz';
    Exit;
  end;
  nonceB := EvB64Dec(nonceStr);
  tagB := EvB64Dec(Copy(Trim(SL[3]), 5, 4096));
  ctStr := '';
  for i := 4 to SL.Count - 1 do
    ctStr := ctStr + Trim(SL[i]);
  ctB := EvB64Dec(ctStr);
  if (Length(nonceB) <> VDB_EV_ENC_NONCE) or (Length(tagB) <> VDB_EV_ENC_TAG) then
  begin
    AErr := 'olay deposu: sifreli zarf uzunlugu gecersiz';
    Exit;
  end;
  { Anahtar kimligi: yanlis anahtar erken ve NET reddedilir. }
  keyId := EvHexQWord(keyIdStr);
  if keyId <> C.KeyId then
  begin
    AErr := 'olay deposu: yanlis anahtar (keyid uyusmuyor)';
    Exit;
  end;
  macIn := EvStrBytes(AEncMagic + #10 + Trim(SL[1]) + #10 + Trim(SL[2]) + #10);
  SetLength(macIn, Length(macIn) + Length(ctB));
  if Length(ctB) > 0 then
    Move(ctB[0], macIn[Length(macIn) - Length(ctB)], Length(ctB));
  mac := VDbHmacSha256(C.MacKey, macIn);
  if not EvMacEqual(mac, tagB) then
  begin
    AErr := 'olay deposu: dosya degistirilmis veya anahtar yanlis (MAC uyusmuyor)';
    Exit;
  end;
  SetLength(ctB, Length(ctB));
  if Length(ctB) > 0 then
  begin
    VDbAes256CtrInit(C.EncKey, @nonceB[0], ctx);
    VDbAes256CtrCrypt(ctx, @ctB[0], @ctB[0], Length(ctB));
  end;
  APlain := TStringList.Create;
  APlain.Text := EvBytesStr(ctB);
  Result := True;
end;

constructor TVdbEventStore.Create(const AEventsPath, ASubsPath: string;
  const AKey: TBytes);
begin
  inherited Create;
  FEventsPath := AEventsPath;
  FSubsPath := ASubsPath;
  { SKILL21 §3: segmentli bicim YALNIZ taban (duz metin) gunluge aittir;
    generation dosyalari tek dosya bicimini korur. }
  FLogPath := AEventsPath;
  { SKILL21 §2: generation dizini, defter dosyalarinin bulundugu dizinin
    altindadir. ACTIVE varsa yollar generation'a cevrilir. }
  FBaseDir := ExtractFileDir(AEventsPath);
  FGenDir := IncludeTrailingPathDelimiter(FBaseDir) + VDB_EV_GEN_DIR;
  EvDerive(AKey, FCrypto);
  FMigratedPlain := False;
  FSegMaxBytes := VDB_EV_SEG_MAX_BYTES;
  FSegSyncEvery := 1;
  FSegSyncMs := 0;
  FSegUnsynced := 0;
  FSegLastSyncMs := 0;
  FSegStream := nil;
  FSegStreamNo := 0;
  Seed;
  ResolvePaths;
end;

procedure TVdbEventStore.Seed;
begin  SetLength(FEvents, 0);
  SetLength(FSubs, 0);
  FLastErr := '';
  FNextSeq := 1;
  { FSegUnsynced BURADA sifirlanmaz: Seed her yazimda (LoadCore) calisir,
    oysa fsync bekleyen kuyruk hala diske inmemistir. Sayac yalniz yeni
    surec/nesne acilisinda (constructor) sifirdir. }
end;

function TVdbEventStore.LastError: string;
begin
  Result := FLastErr;
end;

destructor TVdbEventStore.Destroy;
var
  lerr: string;
begin
  { Grup modunda bekleyen (fsync edilmemis) kayit varsa nesne olurken kalici
    hale getirilir: NORMAL kapanista kayip olmaz, crash kaybi yalniz fsync
    penceresi kadardir. Okuma yollari (Poll vb.) kuyrugu BOSALTMAZ; pencere
    yalniz sayac/zaman esigi, ACK, rotasyon ve kapanis ile kapanir. }
  if FSegUnsynced > 0 then SegFlush(lerr);
  SegCloseStream;
  inherited Destroy;
end;

procedure TVdbEventStore.SegCloseStream;
begin
  if FSegStream <> nil then
  begin
    try
      FSegStream.Free;
    except
      { Kapanis hatasi yazma basarisini geri almaz. }
    end;
    FSegStream := nil;
  end;
  FSegStreamNo := 0;
end;

function TVdbEventStore.SegOpenStream(out AErr: string): Boolean;
begin
  Result := False;
  AErr := '';
  if FSegActiveNo <= 0 then
  begin
    AErr := 'aktif segment yok';
    Exit;
  end;
  if (FSegStream <> nil) and (FSegStreamNo = FSegActiveNo) then
  begin
    Result := True;
    Exit;
  end;
  SegCloseStream;
  try
    FSegStream := TFileStream.Create(SegPath(FSegActiveNo),
      fmOpenReadWrite or fmShareDenyNone);
    FSegStreamNo := FSegActiveNo;
  except
    on E: Exception do
    begin
      SegCloseStream;
      AErr := 'segment acilamadi: ' + E.Message;
      Exit;
    end;
  end;
  Result := True;
end;

function TVdbEventStore.LockPath: string;
begin  { Olay gunlugu ve abonelik defteri TEK kilidi paylasir: iki dosya
    birlikte tutarli olmali, ayri kilitler kilit sirasi dogururdu. }
  Result := FEventsPath + '.lock';
end;

function TVdbEventStore.AcquireLock(out AGuard: TVdbStoreLock;
  out AErr: string): Boolean;
begin
  Result := False;
  AErr := '';
  AGuard := TVdbStoreLock.Create;
  if not AGuard.Acquire(LockPath, VDB_STORE_LOCK_TIMEOUT_MS, AErr) then
  begin
    FreeAndNil(AGuard);
    AErr := 'olay deposu kilitlenemedi: ' + AErr;
    Exit;
  end;
  Result := True;
end;

procedure TVdbEventStore.EndWrite(var AGuard: TVdbStoreLock);
begin
  if AGuard <> nil then
  begin
    AGuard.Release;
    FreeAndNil(AGuard);
  end;
end;

function TVdbEventStore.BeginWrite(out AGuard: TVdbStoreLock;
  out AErr: string): Boolean;
begin
  Result := False;
  AErr := '';
  if not AcquireLock(AGuard, AErr) then Exit;
  { Kilit altinda DISKTEN taze yukle: bellekteki bayat kopya uzerine
    yazmak kayip guncelleme demektir. }
  if not LoadCore(False) then
  begin
    AErr := 'olay deposu okunamadi: ' + FLastErr;
    EndWrite(AGuard);
    Exit;
  end;
  Result := True;
end;

function TVdbEventStore.EventCount: Integer;
begin
  Result := Length(FEvents);
end;

function TVdbEventStore.GetEvent(AIndex: Integer): TVdbEvent;
begin
  if (AIndex >= 0) and (AIndex < Length(FEvents)) then
    Result := FEvents[AIndex]
  else
    FillChar(Result, SizeOf(Result), 0);
end;

function TVdbEventStore.SubscriptionCount: Integer;
begin
  Result := Length(FSubs);
end;

function TVdbEventStore.GetSubscription(AIndex: Integer): TVdbSubscription;
begin
  if (AIndex >= 0) and (AIndex < Length(FSubs)) then
    Result := FSubs[AIndex]
  else
    FillChar(Result, SizeOf(Result), 0);
end;

function TVdbEventStore.IndexOfSub(const AName: string): Integer;
var
  i: Integer;
begin
  Result := -1;
  for i := 0 to High(FSubs) do
    if SameText(FSubs[i].Name, AName) then Exit(i);
end;

function TVdbEventStore.FindSubscription(const AName: string): Integer;
begin
  Result := IndexOfSub(AName);
end;

function TVdbEventStore.SaveOne(const APath, APlainMagic, AEncMagic: string;
  SL: TStringList; out AErr: string): Boolean;
var
  enc: TStringList;
begin
  Result := False;
  AErr := '';
  if not FCrypto.Encrypted then
  begin
    Result := VDbStoreWriteLines(APath, SL, AErr);
    Exit;
  end;
  enc := nil;
  try
    if not EvEncryptLines(AEncMagic, SL, FCrypto, enc, AErr) then Exit;
    Result := VDbStoreWriteLines(APath, enc, AErr);
  finally
    if enc <> nil then enc.Free;
  end;
end;

function TVdbEventStore.LoadOne(const APath, APlainMagic, AEncMagic: string;
  AMigratePlain: Boolean; out ASL: TStringList; out AErr: string): Boolean;
var
  raw: TStringList;
  head: string;
  bakOk: Boolean;
begin
  Result := False;
  AErr := '';
  ASL := nil;
  if not FileExists(APath) then Exit(True);   // dosya yok = bos defter
  raw := TStringList.Create;
  try
    try
      raw.LoadFromFile(APath);
    except
      on E: Exception do
      begin
        AErr := 'defter okunamadi: ' + E.Message;
        Exit;
      end;
    end;
    if raw.Count = 0 then
    begin
      AErr := 'defter bos';
      Exit;
    end;
    head := Trim(raw[0]);
    if head = AEncMagic then
    begin
      { Sifreli dosya: anahtar YOKSA duz metne dusmek yerine reddet. }
      if not FCrypto.Encrypted then
      begin
        AErr := 'defter sifreli ama anahtar verilmedi (duz metin fallback yok)';
        Exit;
      end;
      Result := EvDecryptLines(AEncMagic, raw, FCrypto, ASL, AErr);
      Exit;
    end;
    if head = APlainMagic then
    begin
      { Sifreli depoda duz metin ancak ACIK migration ile okunur. }
      if FCrypto.Encrypted and (not AMigratePlain) then
      begin
        AErr := 'defter duz metin ama depo sifreli (once acik migration gerekli)';
        Exit;
      end;
      ASL := TStringList.Create;
      ASL.Assign(raw);
      Result := True;
      Exit;
    end;
    { SKILL16: ana dosya bozuksa .bak kurtarma ONCELIGI: ana gecerliyse
      .bak'a dokunulmaz; ana bozuksa .bak okunur ve not dusulur. }
    bakOk := False;
    if FileExists(APath + '.bak') then
    begin
      raw.Clear;
      try
        raw.LoadFromFile(APath + '.bak');
      except
        bakOk := False;
      end;
      if (raw.Count > 0) and (Trim(raw[0]) = AEncMagic) then
      begin
        if FCrypto.Encrypted then
          bakOk := EvDecryptLines(AEncMagic, raw, FCrypto, ASL, AErr);
      end
      else if (raw.Count > 0) and (Trim(raw[0]) = APlainMagic) then
      begin
        if (not FCrypto.Encrypted) or AMigratePlain then
        begin
          ASL := TStringList.Create;
          ASL.Assign(raw);
          bakOk := True;
        end;
      end;
    end;
    if bakOk then
    begin
      AErr := 'ana defter bozuk, ".bak" surumunden kurtarildi';
      Result := True;
      Exit;
    end;
    AErr := 'defter basligi gecersiz (beklenen "' + APlainMagic + '" veya "' +
      AEncMagic + '")';
  finally
    raw.Free;
  end;
end;

function TVdbEventStore.Load(AMigratePlain: Boolean): Boolean;
var
  guard: TVdbStoreLock;
  lerr: string;
begin
  { SKILL16 §1.1: Load de ortak kilitten gecer. Kilit zaten bu surecte
    tutuluyorsa (BeginWrite/Migrate icinden) ikinci kez istenmez. }
  { SKILL21 §2: ACTIVE bozuksa kilitten ONCE fail-closed: kilit yolu da
    gecersiz generation dizinini gosterir, kilit hatasi asil nedeni
    gizlerdi. }
  if FResolveErr <> '' then
  begin
    FLastErr := FResolveErr;
    Exit(False);
  end;
  if VDbStoreLockHeld(LockPath) then
    Exit(LoadCore(AMigratePlain));
  if not AcquireLock(guard, lerr) then
  begin
    FLastErr := lerr;
    Exit(False);
  end;
  try
    Result := LoadCore(AMigratePlain);
  finally
    EndWrite(guard);
  end;
end;

function TVdbEventStore.LoadCore(AMigratePlain: Boolean): Boolean;
var
  sl, f: TStringList;
  i, k: Integer;
  nos: TVdbIntArray;
  truncTo: Int64;
  ev: TVdbEvent;
  sb: TVdbSubscription;
  lerr: string;
begin
  Result := False;
  FLastErr := '';
  FMigratedPlain := False;
  { SKILL21 §2: ACTIVE dosyasi bozuksa hangi surumun etkin oldugu
    BILINEMEZ; sessizce eski tek-dosya bicimine dusmek yanlis veri
    okumak demektir -> fail-closed. }
  if FResolveErr <> '' then
  begin
    FLastErr := FResolveErr;
    Exit;
  end;
  Seed;

  { --- 1) olay gunlugu --- }
  { SKILL21 §3: segmentler varsa gunluk ONLARDAN okunur (eski tek dosya
    yalnizca yok sayilir, SILINMEZ). Yoksa eski bicim okunur. }
  if SegIsBaseLog and SegPresent then
  begin
    FSegMode := True;
    { Disktan yeniden okuma: onbellekteki yazma akisi artik bayat. }
    SegCloseStream;
    if not SegList(nos, lerr) then
    begin
      FLastErr := 'olay gunlugu: ' + lerr;
      Exit(False);
    end;
    FSegActiveNo := nos[High(nos)];
    for k := 0 to High(nos) do
    begin
      truncTo := -1;
      if not SegReadRecords(SegPath(nos[k]), k = High(nos),
        AMigratePlain or (not FCrypto.Encrypted), 0, truncTo, lerr) then
      begin
        FLastErr := 'olay gunlugu: ' + lerr;
        Exit(False);
      end;
      if truncTo >= 0 then
      begin
        if not EvTruncateTo(SegPath(nos[k]), truncTo, lerr) then
        begin
          FLastErr := 'olay gunlugu: ' + lerr;
          Exit(False);
        end;
      end;
    end;
    with TFileStream.Create(SegPath(FSegActiveNo), fmOpenRead or fmShareDenyNone) do
    try
      FSegActiveSize := Size;
    finally
      Free;
    end;
    if Length(FEvents) > 0 then FNextSeq := FEvents[High(FEvents)].Seq + 1
    else FNextSeq := 1;
  end
  else
  begin
    FSegMode := False;
    SegCloseStream;
    FSegActiveNo := 0;
    FSegActiveSize := 0;
    if not LoadOne(FEventsPath, VDB_EVENTS_MAGIC, VDB_EVENTS_ENC_MAGIC,
      AMigratePlain, sl, lerr) then
    begin
      FLastErr := 'olay gunlugu: ' + lerr;
      Exit(False);
    end;
    if sl <> nil then
    begin
      try
        for i := 1 to sl.Count - 1 do
        begin
          if Trim(sl[i]) = '' then Continue;
          if sl[i][1] = '#' then Continue;
          f := SplitTab(sl[i]);
          try
            if f.Count <> 4 then
            begin
              FLastErr := Format('olay satiri %d: 4 alan bekleniyordu, %d bulundu',
                [i + 1, f.Count]);
              Exit(False);
            end;
            ev.Seq := StrToInt64Def(f[0], -1);
            ev.Channel := Unesc(f[1]);
            ev.PublishedUnix := StrToInt64Def(f[2], 0);
            ev.Payload := Unesc(f[3]);
            if (ev.Seq <= 0) or (ev.Channel = '') then
            begin
              FLastErr := Format('olay satiri %d: seq/kanal gecersiz', [i + 1]);
              Exit(False);
            end;
            if (Length(FEvents) > 0) and (ev.Seq <= FEvents[High(FEvents)].Seq) then
            begin
              FLastErr := Format('olay satiri %d: seq artmiyor (%d)', [i + 1, ev.Seq]);
              Exit(False);
            end;
            SetLength(FEvents, Length(FEvents) + 1);
            FEvents[High(FEvents)] := ev;
          finally
            f.Free;
          end;
        end;
        if Length(FEvents) > 0 then FNextSeq := FEvents[High(FEvents)].Seq + 1
        else FNextSeq := 1;
      finally
        sl.Free;
      end;
    end;
  end;

  { SKILL21 §3.2: okuma indeksi her acilista logtan YENIDEN uretilir. }
  ChanIdxReset;
  for i := 0 to High(FEvents) do
    ChanIdxAdd(FEvents[i].Channel, FEvents[i].Seq);

  { --- 2) abonelik defteri --- }
  if not LoadOne(FSubsPath, VDB_SUBS_MAGIC, VDB_SUBS_ENC_MAGIC,
    AMigratePlain, sl, lerr) then
  begin
    FLastErr := 'abonelik defteri: ' + lerr;
    Exit(False);
  end;
  if sl <> nil then
  begin
    try
      for i := 1 to sl.Count - 1 do
      begin
        if Trim(sl[i]) = '' then Continue;
        if sl[i][1] = '#' then Continue;
        f := SplitTab(sl[i]);
        try
          { SKILL21 §1: eski dosya 6 alan; teslimat durumu eklenmis dosya
            12 alan; SKILL22 §4 ile teslimat olay ADEDI eklendi -> 13 alan.
            7..11 alan yarim/eski bicim -> fail-closed. }
          if (f.Count <> 6) and (f.Count <> 12) and (f.Count <> 13) then
          begin
            FLastErr := Format(
              'abone satiri %d: 6, 12 veya 13 alan bekleniyordu, %d bulundu',
              [i + 1, f.Count]);
            Exit(False);
          end;
          sb.Name := Unesc(f[0]);
          sb.Channel := Unesc(f[1]);
          sb.Cursor := StrToInt64Def(f[2], -1);
          sb.CreatedUnix := StrToInt64Def(f[3], 0);
          sb.Delivered := StrToIntDef(f[4], 0);
          sb.LastDeliveredUnix := StrToInt64Def(f[5], 0);
          sb.DSeq := 0;
          sb.PendId := 0;
          sb.PendFrom := 0;
          sb.PendUpTo := 0;
          sb.PendExpires := 0;
          sb.LastAckId := 0;
          { SKILL22 §4: alan yoksa adet BILINMIYOR (0). }
          sb.PendCount := 0;
          if f.Count >= 12 then
          begin
            sb.DSeq := StrToInt64Def(f[6], -1);
            sb.PendId := StrToInt64Def(f[7], -1);
            sb.PendFrom := StrToInt64Def(f[8], -1);
            sb.PendUpTo := StrToInt64Def(f[9], -1);
            sb.PendExpires := StrToInt64Def(f[10], -1);
            sb.LastAckId := StrToInt64Def(f[11], -1);
            { SKILL22 §4: 13. alan teslimat olay ADEDI. 12 alanli eski
              dosyada 0 = bilinmiyor (ACK kanal bazinda yeniden sayar). }
            if f.Count >= 13 then
              sb.PendCount := StrToIntDef(f[12], -1)
            else
              sb.PendCount := 0;
            if (sb.DSeq < 0) or (sb.PendId < 0) or (sb.PendFrom < 0) or
               (sb.PendUpTo < 0) or (sb.PendExpires < 0) or
               (sb.LastAckId < 0) or (sb.PendCount < 0) then
            begin
              FLastErr := Format('abone satiri %d: teslimat alanlari bozuk',
                [i + 1]);
              Exit(False);
            end;
            if sb.PendId = 0 then
            begin
              if (sb.PendFrom <> 0) or (sb.PendUpTo <> 0) or
                 (sb.PendExpires <> 0) or (sb.PendCount <> 0) then
              begin
                FLastErr := Format(
                  'abone satiri %d: acik teslimat yok ama aralik dolu', [i + 1]);
                Exit(False);
              end;
            end
            else
            begin
              if (sb.PendFrom < 1) or (sb.PendFrom > sb.PendUpTo) then
              begin
                FLastErr := Format(
                  'abone satiri %d: acik teslimat araligi gecersiz', [i + 1]);
                Exit(False);
              end;
              { 13 alanli dosyada acik teslimat adedi POZITIF olmali. }
              if (f.Count >= 13) and (sb.PendCount < 1) then
              begin
                FLastErr := Format(
                  'abone satiri %d: acik teslimat adedi gecersiz', [i + 1]);
                Exit(False);
              end;
              if (sb.PendUpTo >= FNextSeq) or (sb.PendUpTo <= sb.Cursor) or
                 (sb.PendExpires < 1) then
              begin
                FLastErr := Format(
                  'abone satiri %d: acik teslimat araligi gunlugu asiyor',
                  [i + 1]);
                Exit(False);
              end;
            end;
            if (sb.PendId > sb.DSeq) or (sb.LastAckId > sb.DSeq) then
            begin
              FLastErr := Format(
                'abone satiri %d: teslimat kimligi sayactan buyuk', [i + 1]);
              Exit(False);
            end;
          end;
          if (sb.Name = '') or (sb.Channel = '') or (sb.Cursor < 0) then
          begin
            FLastErr := Format('abone satiri %d: ad/kanal/imlec gecersiz', [i + 1]);
            Exit(False);
          end;
          { Imlec gunlugun ilerisindeyse dosya tutarsizdir: sessizce
            "her sey teslim edildi" demek yerine fail-closed. }
          if sb.Cursor >= FNextSeq then
          begin
            FLastErr := Format(
              'abone satiri %d: imlec (%d) gunlugun ilerisinde (son seq %d)',
              [i + 1, sb.Cursor, FNextSeq - 1]);
            Exit(False);
          end;
          if IndexOfSub(sb.Name) >= 0 then
          begin
            FLastErr := Format('abone satiri %d: "%s" adi tekrarlanmis',
              [i + 1, sb.Name]);
            Exit(False);
          end;
          SetLength(FSubs, Length(FSubs) + 1);
          FSubs[High(FSubs)] := sb;
        finally
          f.Free;
        end;
      end;
    finally
      sl.Free;
    end;
  end;

  Result := True;
end;

{ Acik migration: duz metin defterleri okuyup sifreli yaz. Yazim atomik
  oldugu icin yarida kalirsa ESKI gecerli dosya yerinde kalir; bir sonraki
  acilis yine "once acik migration gerekli" der (sessiz kabul yok). }
function TVdbEventStore.MigratePlaintext(out AErr: string): Boolean;
var
  guard: TVdbStoreLock;
  lerr: string;
begin
  { SKILL16 §2: migration'in tamami tek kilit altinda. Aksi halde arada
    yayinlanan olay, okuma ile yazim arasinda KAYBOLURDU. }
  { SKILL21 §2: ACTIVE bozuksa kilitten once fail-closed (asil nedeni
    kilit hatasi gizlemesin). }
  if FResolveErr <> '' then
  begin
    AErr := FResolveErr;
    Exit(False);
  end;
  if VDbStoreLockHeld(LockPath) then
    Exit(MigratePlaintextCore(AErr));
  if not AcquireLock(guard, lerr) then
  begin
    AErr := lerr;
    Exit(False);
  end;
  try
    Result := MigratePlaintextCore(AErr);
  finally
    EndWrite(guard);
  end;
end;

function TVdbEventStore.GenSubDir(AGen: Int64): string;
begin
  Result := IncludeTrailingPathDelimiter(FGenDir) + Format('g-%.6d', [AGen]) +
    PathDelim;
end;

function TVdbEventStore.ActivePath: string;
begin
  Result := IncludeTrailingPathDelimiter(FGenDir) + VDB_EV_GEN_ACTIVE;
end;

function TVdbEventStore.ManifestPath(AGen: Int64): string;
begin
  Result := GenSubDir(AGen) + VDB_EV_GEN_MANIFEST;
end;

procedure TVdbEventStore.ResolvePaths;
var
  sl, msl: TStringList;
  n: Int64;
  ln: string;
begin
  FActiveGen := 0;
  FResolveErr := '';
  if not FileExists(ActivePath) then Exit;   // eski tek-dosya bicimi
  sl := TStringList.Create;
  try
    try
      sl.LoadFromFile(ActivePath);
    except
      on E: Exception do
      begin
        FResolveErr := 'aktif generation dosyasi okunamadi: ' + E.Message;
        Exit;
      end;
    end;
    if (sl.Count < 2) or (Trim(sl[0]) <> VDB_EV_ACTIVE_MAGIC) then
    begin
      FResolveErr := 'aktif generation basligi gecersiz';
      Exit;
    end;
    ln := Trim(sl[1]);
    if Copy(ln, 1, Length('generation=')) <> 'generation=' then
    begin
      FResolveErr := 'aktif generation satiri gecersiz';
      Exit;
    end;
    n := StrToInt64Def(Copy(ln, Length('generation=') + 1, MaxInt), -1);
    if n <= 0 then
    begin
      FResolveErr := 'aktif generation numarasi gecersiz';
      Exit;
    end;
    FActiveGen := n;
    FEventsPath := GenSubDir(n) + VDB_EV_GEN_EVENTS;
    FSubsPath := GenSubDir(n) + VDB_EV_GEN_SUBS;
    { SKILL21 §2: ACTIVE yalniz iki dosya da yazildiktan sonra yazilir.
      Dosyalardan biri yoksa surum secilemez; sessizce bos defter acmak
      yerine FAIL-CLOSED. }
    if (not FileExists(FEventsPath)) or (not FileExists(FSubsPath)) then
    begin
      FResolveErr := 'aktif generation dosyalari eksik: ' + GenSubDir(n);
      Exit;
    end;
    { SKILL21 §2: generation manifesti AKTIVASYONUN parcasidir. Protokol
      manifesti ACTIVE'den ONCE yazar; ACTIVE varken manifest eksik, yarim
      veya baska surumu anlatiyorsa hangi surumun etkin oldugu DOGRULANAMAZ
      -> fail-closed. Byte sayaclari migration anini anlatir ve sonraki
      yazimlarla mesru olarak degisir; bu yuzden yalniz kimlik (magic +
      generation + state) dogrulanir. }
    if not FileExists(ManifestPath(n)) then
    begin
      FResolveErr := 'generation manifesti eksik: ' + ManifestPath(n);
      Exit;
    end;
    msl := TStringList.Create;
    try
      try
        msl.LoadFromFile(ManifestPath(n));
      except
        on E: Exception do
        begin
          FResolveErr := 'generation manifesti okunamadi: ' + E.Message;
          Exit;
        end;
      end;
      if (msl.Count < 3) or (Trim(msl[0]) <> VDB_EV_MANIFEST_MAGIC) then
      begin
        FResolveErr := 'generation manifesti basligi gecersiz: ' +
          ManifestPath(n);
        Exit;
      end;
      if Trim(msl[1]) <> 'generation=' + IntToStr(n) then
      begin
        FResolveErr := 'generation manifesti baska surumu anlatiyor: ' +
          ManifestPath(n);
        Exit;
      end;
      if Trim(msl[2]) <> 'state=complete' then
      begin
        FResolveErr := 'generation manifesti tamamlanmamis: ' + ManifestPath(n);
        Exit;
      end;
    finally
      msl.Free;
    end;
  finally
    sl.Free;
  end;
end;

function TVdbEventStore.ReadActiveGen(out AGen: Int64): Boolean;
var
  sl: TStringList;
  n: Int64;
  ln: string;
begin
  Result := False;
  AGen := 0;
  if not FileExists(ActivePath) then Exit;
  sl := TStringList.Create;
  try
    try
      sl.LoadFromFile(ActivePath);
    except
      Exit;
    end;
    if (sl.Count < 2) or (Trim(sl[0]) <> VDB_EV_ACTIVE_MAGIC) then Exit;
    ln := Trim(sl[1]);
    if Copy(ln, 1, Length('generation=')) <> 'generation=' then Exit;
    n := StrToInt64Def(Copy(ln, Length('generation=') + 1, MaxInt), -1);
    if n <= 0 then Exit;
    AGen := n;
    Result := True;
  finally
    sl.Free;
  end;
end;

function TVdbEventStore.WriteActiveGen(AGen: Int64; out AErr: string): Boolean;
var
  sl: TStringList;
begin
  AErr := '';
  if not ForceDirectories(FGenDir) then
  begin
    AErr := 'generation dizini olusturulamadi: ' + FGenDir;
    Exit(False);
  end;
  sl := TStringList.Create;
  try
    sl.Add(VDB_EV_ACTIVE_MAGIC);
    sl.Add('generation=' + IntToStr(AGen));
    { TEK atomik pointer degisikligi: tum surum secimi bu dosyadan. }
    Result := VDbStoreWriteLines(ActivePath, sl, AErr);
  finally
    sl.Free;
  end;
end;

function TVdbEventStore.WriteManifest(AGen: Int64; AState: string;
  out AErr: string): Boolean;
var
  sl: TStringList;
  lastSeq: Int64;
begin
  AErr := '';
  if Length(FEvents) > 0 then lastSeq := FEvents[High(FEvents)].Seq
  else lastSeq := 0;
  sl := TStringList.Create;
  try
    sl.Add(VDB_EV_MANIFEST_MAGIC);
    sl.Add('generation=' + IntToStr(AGen));
    sl.Add('state=' + AState);
    sl.Add('events_bytes=' + IntToStr(
      EvFileSize64(GenSubDir(AGen) + VDB_EV_GEN_EVENTS)));
    sl.Add('subs_bytes=' + IntToStr(
      EvFileSize64(GenSubDir(AGen) + VDB_EV_GEN_SUBS)));
    sl.Add('last_seq=' + IntToStr(lastSeq));
    Result := VDbStoreWriteLines(ManifestPath(AGen), sl, AErr);
  finally
    sl.Free;
  end;
end;

function TVdbEventStore.PurgePlaintextArtifacts(out AErr: string): Boolean;
var
  cand: TStringList;
  i, rc: Integer;
  sr: TSearchRec;
  base, prefix: string;
begin
  Result := False;
  AErr := '';
  if FBaseDir <> '' then base := IncludeTrailingPathDelimiter(FBaseDir)
  else base := '';
  cand := TStringList.Create;
  try
    { Yalniz migration'in KENDI urettigi acik metin defterleri ve bunlarin
      yan dosyalari silinir; baska hicbir dosyaya dokunulmaz. }
    cand.Add(base + VDB_EVENTS_FILE);
    cand.Add(base + VDB_SUBS_FILE);
    cand.Add(base + VDB_EVENTS_FILE + '.bak');
    cand.Add(base + VDB_SUBS_FILE + '.bak');
    { SKILL21 §3: taban gunluk artik segment dosyalaridir; migration sonrasi
      duz metin segmentleri de silinir (kendi urettigimiz dosyalar). }
    rc := FindFirst(base + VDB_EV_SEG_GLOB, faAnyFile, sr);
    if rc = 0 then
    begin
      repeat
        if (sr.Name <> '.') and (sr.Name <> '..') then
          cand.Add(base + sr.Name);
      until FindNext(sr) <> 0;
      FindClose(sr);
    end;
    rc := FindFirst(base + 'seg-*.tmp', faAnyFile, sr);
    if rc = 0 then
    begin
      repeat
        if (sr.Name <> '.') and (sr.Name <> '..') then
          cand.Add(base + sr.Name);
      until FindNext(sr) <> 0;
      FindClose(sr);
    end;
    for i := 0 to 1 do
    begin
      if i = 0 then prefix := base + VDB_EVENTS_FILE + '.'
      else prefix := base + VDB_SUBS_FILE + '.';
      rc := FindFirst(prefix + '*.tmp', faAnyFile, sr);
      if rc = 0 then
      begin
        repeat
          if (sr.Name <> '.') and (sr.Name <> '..') then
            cand.Add(base + sr.Name);
        until FindNext(sr) <> 0;
        FindClose(sr);
      end;
    end;
    for i := 0 to cand.Count - 1 do
      if FileExists(cand[i]) then
        if not DeleteFile(cand[i]) then
        begin
          AErr := 'acik metin artik silinemedi: ' + cand[i];
          Exit;
        end;
    Result := True;
  finally
    cand.Free;
  end;
end;

function EvCrcHex(const S: RawByteString): string;
var
  c: LongWord;
begin
  c := VDbCrc32Init;
  if Length(S) > 0 then c := VDbCrc32Update(c, S[1], Length(S));
  Result := IntToHex(VDbCrc32Final(c), 8);
end;

{ S'i AOfs'ten baslayarak bir TAB'a kadar alir ve AOfs'i sonraki alana tasir. }
function EvTabField(const S: RawByteString; var AOfs: Integer): RawByteString;
var
  i: Integer;
begin
  i := AOfs;
  while (i <= Length(S)) and (S[i] <> #9) do Inc(i);
  Result := Copy(S, AOfs, i - AOfs);
  AOfs := i + 1;
end;

function EvReadRaw(const APath: string): RawByteString;
var
  fs: TFileStream;
begin
  Result := '';
  if not FileExists(APath) then Exit;
  fs := TFileStream.Create(APath, fmOpenRead or fmShareDenyNone);
  try
    { SKILL23 §5 (32/64 denetimi): 2 GB ustu dosyada SizeInt/ReadBuffer
      sayaci sessizce kirpilmasin. }
    if (fs.Size < 0) or (fs.Size > High(Integer)) then
      raise Exception.CreateFmt('Events: dosya 2 GB sinirini asiyor (%d bayt)',
        [fs.Size]);
    SetLength(Result, Integer(fs.Size));
    if fs.Size > 0 then fs.ReadBuffer(Result[1], Integer(fs.Size));
  finally
    fs.Free;
  end;
end;

{ Yarim kalan kuyrugu keser: iyi onek yeni gecici dosyaya yazilip atomik
  replace edilir (dosya silme yok; eski surum .bak olarak kalir). }
function EvTruncateTo(const APath: string; ANewSize: Int64;
  out AErr: string): Boolean;
var
  src, dst: TFileStream;
  buf: TBytes;
  tmp: string;
  n: Integer;
begin
  Result := False;
  AErr := '';
  tmp := VDbTempPath(APath);
  src := TFileStream.Create(APath, fmOpenRead or fmShareDenyNone);
  try
    dst := TFileStream.Create(tmp, fmCreate);
    try
      SetLength(buf, 65536);
      src.Seek(0, soBeginning);
      while src.Position < ANewSize do
      begin
        n := ANewSize - src.Position;
        if n > Length(buf) then n := Length(buf);
        src.ReadBuffer(buf[0], n);
        dst.WriteBuffer(buf[0], n);
      end;
      VDbFlushStream(dst);
    finally
      dst.Free;
    end;
  finally
    src.Free;
  end;
  if not VDbReplaceFile(tmp, APath) then
  begin
    AErr := 'segment kirpma dosyasi degistirilemedi: ' + APath;
    Exit;
  end;
  Result := True;
end;

procedure TVdbEventStore.SegInitPaths;
begin
  FSegDir := FBaseDir;
  if FSegDir = '' then FSegDir := '.';
end;

{ Segmentler yalnizca taban gunlugu temsil eder. Generation dosyasi veya
  abonelik dosyasi icin segment motoru DEVREYE GIRMEZ. }
function TVdbEventStore.SegIsBaseLog: Boolean;
begin
  Result := SameText(FEventsPath, FLogPath);
end;

function TVdbEventStore.SegPath(ANo: Integer): string;
begin
  Result := IncludeTrailingPathDelimiter(FSegDir) +
    Format('seg-%.6d', [ANo]) + VDB_EV_SEG_EXT;
end;

function TVdbEventStore.SegHeaderMagic: string;
begin
  if FCrypto.Encrypted then Result := VDB_EV_SEG_ENC_MAGIC
  else Result := VDB_EV_SEG_PLAIN_MAGIC;
end;

function TVdbEventStore.SegPresent: Boolean;
var
  sr: TSearchRec;
  rc: Integer;
begin
  SegInitPaths;
  Result := False;
  rc := FindFirst(IncludeTrailingPathDelimiter(FSegDir) + VDB_EV_SEG_GLOB,
    faAnyFile, sr);
  if rc = 0 then
  begin
    Result := True;
    FindClose(sr);
  end;
end;

procedure TVdbEventStore.ChanIdxReset;
begin
  SetLength(FChanIdx, 0);
end;

procedure TVdbEventStore.ChanIdxAdd(const ACh: string; ASeq: Int64);
var
  k, n: Integer;
begin
  k := ChanIdxFind(ACh);
  if k < 0 then
  begin
    k := Length(FChanIdx);
    SetLength(FChanIdx, k + 1);
    FChanIdx[k].Name := ACh;
    SetLength(FChanIdx[k].Seqs, 0);
  end;
  n := Length(FChanIdx[k].Seqs);
  SetLength(FChanIdx[k].Seqs, n + 1);
  FChanIdx[k].Seqs[n] := ASeq;
end;

function TVdbEventStore.ChanIdxFind(const ACh: string): Integer;
var
  i: Integer;
begin
  Result := -1;
  for i := 0 to High(FChanIdx) do
    if SameText(FChanIdx[i].Name, ACh) then Exit(i);
end;

procedure TVdbEventStore.MemAdd(const AEv: TVdbEvent);
var
  n: Integer;
begin
  n := Length(FEvents);
  SetLength(FEvents, n + 1);
  FEvents[n] := AEv;
  FNextSeq := AEv.Seq + 1;
  ChanIdxAdd(AEv.Channel, AEv.Seq);
end;

{ FEvents seq'e gore ARTAN sirali tutulur: ikili arama. }
function TVdbEventStore.EvIndexBySeq(ASeq: Int64): Integer;
var
  lo, hi, mid: Integer;
begin
  Result := -1;
  lo := 0;
  hi := High(FEvents);
  while lo <= hi do
  begin
    mid := (lo + hi) div 2;
    if FEvents[mid].Seq = ASeq then Exit(mid);
    if FEvents[mid].Seq < ASeq then lo := mid + 1
    else hi := mid - 1;
  end;
end;

{ Kanal indeksi uzerinden [AFrom, AUpTo] araligindaki olaylari sirayla
  toplar. ALimit <= 0 sinirsiz demektir. Indeks yalniz hizlandirir; sonuc
  FEvents taramasiyla AYNI olmak zorundadir (testler bunu dogrular). }
function TVdbEventStore.PollRange(const ACh: string; AFrom, AUpTo: Int64;
  ALimit: Integer; out AEvs: TVdbEventArray): Boolean;
var
  k, i, lo, hi, mid, cnt: Integer;
  seqs: array of Int64;
  ev: TVdbEvent;
begin
  Result := True;
  SetLength(AEvs, 0);
  k := ChanIdxFind(ACh);
  if k < 0 then Exit;
  seqs := FChanIdx[k].Seqs;
  { ilk seq >= AFrom }
  lo := 0;
  hi := High(seqs);
  while lo <= hi do
  begin
    mid := (lo + hi) div 2;
    if seqs[mid] < AFrom then lo := mid + 1
    else hi := mid - 1;
  end;
  cnt := 0;
  i := lo;
  while (i < Length(seqs)) and (seqs[i] <= AUpTo) do
  begin
    if (ALimit > 0) and (cnt >= ALimit) then Break;
    if EvIndexBySeq(seqs[i]) >= 0 then
    begin
      ev := FEvents[EvIndexBySeq(seqs[i])];
      SetLength(AEvs, cnt + 1);
      AEvs[cnt] := ev;
      Inc(cnt);
    end;
    Inc(i);
  end;
  Result := True;
end;

function TVdbEventStore.SegFrame(const AEv: TVdbEvent;
  out AErr: string): RawByteString;
var
  body, line: string;
  nonce, ct, mac, macIn: TBytes;
  ctx: TVdbAes256Ctr;
begin
  AErr := '';
  body := IntToStr(AEv.Seq) + #9 + Esc(AEv.Channel) + #9 +
    IntToStr(AEv.PublishedUnix) + #9 + Esc(AEv.Payload);
  if not FCrypto.Encrypted then
  begin
    Result := IntToStr(Length(body)) + #9 + EvCrcHex(body) + #9 + body + #10;
    Exit;
  end;
  nonce := nil;
  if not VDbCryptoOsRandomBytes(nonce, VDB_EV_ENC_NONCE) then
  begin
    AErr := 'segment: nonce uretilemedi (CSPRNG)';
    Exit;
  end;
  SetLength(ct, Length(body));
  if Length(body) > 0 then
  begin
    VDbAes256CtrInit(FCrypto.EncKey, @nonce[0], ctx);
    VDbAes256CtrCrypt(ctx, @body[1], @ct[0], Length(body));
  end;
  macIn := EvStrBytes(SegHeaderMagic + #10 + 'keyid=' +
    IntToHex(FCrypto.KeyId, 16) + ' nonce=' +
    string(VDbBase64Encode(nonce)) + #10);
  SetLength(macIn, Length(macIn) + Length(ct));
  if Length(ct) > 0 then
    Move(ct[0], macIn[Length(macIn) - Length(ct)], Length(ct));
  mac := VDbHmacSha256(FCrypto.MacKey, macIn);
  line := 'keyid=' + IntToHex(FCrypto.KeyId, 16) + ' nonce=' +
    string(VDbBase64Encode(nonce)) + ' tag=' + string(VDbBase64Encode(mac)) +
    ' ct=' + string(VDbBase64Encode(ct));
  Result := IntToStr(Length(line)) + #9 + EvCrcHex(line) + #9 + line + #10;
end;

{ 1 = saglam kayit; 0 = bozuk/kesik (AErr neden). Cagiran, son segmentte
  0 gorurse kuyrugu kirpar; arada gorurse FAIL-CLOSED. }
function TVdbEventStore.SegParseFrame(const ALine: RawByteString; AEnc: Boolean;
  out AEv: TVdbEvent; out AErr: string): Integer;
var
  ofs, ln, i, p: Integer;
  lenS, crcS, body, plain, tok, ctS, nonceS, tagS, keyS: RawByteString;
  f: array[0..3] of RawByteString;
  nonce, ct, mac, macIn: TBytes;
  keyId: QWord;
  ctx: TVdbAes256Ctr;
  fields: TStringList;
begin
  Result := 0;
  AErr := '';
  ofs := 1;
  lenS := EvTabField(ALine, ofs);
  crcS := EvTabField(ALine, ofs);
  body := Copy(ALine, ofs, MaxInt);
  ln := StrToIntDef(string(lenS), -1);
  if ln < 0 then
  begin
    AErr := 'kayit uzunlugu gecersiz';
    Exit;
  end;
  if Length(body) <> ln then
  begin
    AErr := 'kayit uzunlugu uyusmuyor';
    Exit;
  end;
  if not SameText(EvCrcHex(body), string(Trim(crcS))) then
  begin
    AErr := 'CRC uyusmuyor';
    Exit;
  end;
  if AEnc then
  begin
    { keyid=... nonce=... tag=... ct=... }
    if not FCrypto.Encrypted then
    begin
      AErr := 'sifreli segment anahtarsiz okunamaz';
      Exit;
    end;
    fields := TStringList.Create;
    try
      fields.Delimiter := ' ';
      fields.StrictDelimiter := True;
      fields.DelimitedText := string(body);
      if fields.Count <> 4 then
      begin
        AErr := 'sifreli kayit alan sayisi gecersiz';
        Exit;
      end;
      keyS := fields[0];
      nonceS := fields[1];
      tagS := fields[2];
      ctS := fields[3];
      if (Copy(keyS, 1, 6) <> 'keyid=') or (Copy(nonceS, 1, 6) <> 'nonce=') or
         (Copy(tagS, 1, 4) <> 'tag=') or (Copy(ctS, 1, 3) <> 'ct=') then
      begin
        AErr := 'sifreli kayit alan adlari gecersiz';
        Exit;
      end;
      nonce := EvB64Dec(Copy(string(nonceS), 7, MaxInt));
      mac := EvB64Dec(Copy(string(tagS), 5, MaxInt));
      ct := EvB64Dec(Copy(string(ctS), 4, MaxInt));
      if (Length(nonce) <> VDB_EV_ENC_NONCE) or
         (Length(mac) <> VDB_EV_ENC_TAG) then
      begin
        AErr := 'sifreli kayit zarf uzunlugu gecersiz';
        Exit;
      end;
      keyId := EvHexQWord(Copy(string(keyS), 7, MaxInt));
      if keyId <> FCrypto.KeyId then
      begin
        AErr := 'yanlis anahtar (segment keyid uyusmuyor)';
        Exit;
      end;
      macIn := EvStrBytes(SegHeaderMagic + #10 + string(keyS) + ' ' +
        string(nonceS) + #10);
      SetLength(macIn, Length(macIn) + Length(ct));
      if Length(ct) > 0 then Move(ct[0], macIn[Length(macIn) - Length(ct)], Length(ct));
      if not EvMacEqual(VDbHmacSha256(FCrypto.MacKey, macIn), mac) then
      begin
        AErr := 'segment degistirilmis veya anahtar yanlis (MAC uyusmuyor)';
        Exit;
      end;
      if Length(ct) > 0 then
      begin
        VDbAes256CtrInit(FCrypto.EncKey, @nonce[0], ctx);
        VDbAes256CtrCrypt(ctx, @ct[0], @ct[0], Length(ct));
      end;
      plain := EvBytesStr(ct);
      { Envelope tek satir olsa da gövdede #10 olabilir; guvenli taraf:
        aes ciktisi ham bayttir, EvBytesStr ile geri kurulur. }
    finally
      fields.Free;
    end;
  end
  else
  begin
    if Copy(body, 1, 6) = 'keyid=' then
    begin
      AErr := 'sifreli kayit anahtarsiz okunamaz';
      Exit;
    end;
    plain := body;
  end;

  ofs := 1;
  for i := 0 to 3 do
    f[i] := EvTabField(plain, ofs);
  if (Length(f[0]) = 0) or (Length(f[2]) = 0) then
  begin
    AErr := 'kayit alanlari eksik';
    Exit;
  end;
  AEv.Seq := StrToInt64Def(string(f[0]), -1);
  if AEv.Seq <= 0 then
  begin
    AErr := 'kayit seq gecersiz';
    Exit;
  end;
  AEv.Channel := Unesc(string(f[1]));
  AEv.PublishedUnix := StrToInt64Def(string(f[2]), 0);
  AEv.Payload := Unesc(string(f[3]));
  Result := 1;
end;

function TVdbEventStore.SegList(out ANos: TVdbIntArray;
  out AErr: string): Boolean;
var
  sr: TSearchRec;
  rc, i, j, n, t: Integer;
  nm: string;
begin
  Result := True;
  AErr := '';
  SetLength(ANos, 0);
  SegInitPaths;
  rc := FindFirst(IncludeTrailingPathDelimiter(FSegDir) + VDB_EV_SEG_GLOB,
    faAnyFile, sr);
  if rc <> 0 then Exit;
  repeat
    if (sr.Attr and faDirectory) = 0 then
    begin
      nm := sr.Name;
      if (Copy(nm, 1, 4) = 'seg-') and
         (Copy(nm, Length(nm) - Length(VDB_EV_SEG_EXT) + 1, MaxInt) = VDB_EV_SEG_EXT) then
      begin
        n := StrToIntDef(Copy(nm, 5, Length(nm) - 4 - Length(VDB_EV_SEG_EXT)), -1);
        if n <= 0 then
        begin
          AErr := 'segment adi gecersiz: ' + nm;
          FindClose(sr);
          Exit(False);
        end;
        SetLength(ANos, Length(ANos) + 1);
        ANos[High(ANos)] := n;
      end;
    end;
    rc := FindNext(sr);
  until rc <> 0;
  FindClose(sr);
  { kucuk liste: basit ekleme siralamasi }
  for i := 1 to High(ANos) do
  begin
    t := ANos[i];
    j := i - 1;
    while (j >= 0) and (ANos[j] > t) do
    begin
      ANos[j + 1] := ANos[j];
      Dec(j);
    end;
    ANos[j + 1] := t;
  end;
end;

function TVdbEventStore.SegReadRecords(const APath: string; ALast,
  AAllowPlain: Boolean; AStartOfs: Int64; out ATruncateTo: Int64;
  out AErr: string): Boolean;
var
  raw: RawByteString;
  pcur, nl, goodEnd, r: Integer;
  line: RawByteString;
  hdr: string;
  enc: Boolean;
  ev: TVdbEvent;
  perr: string;
begin
  Result := False;
  AErr := '';
  ATruncateTo := -1;
  raw := EvReadRaw(APath);
  if Length(raw) = 0 then
  begin
    AErr := 'segment bos: ' + APath;
    Exit;
  end;
  nl := Pos(#10, string(raw));
  if nl = 0 then
  begin
    if ALast then
    begin
      ATruncateTo := 0;
      Exit(True);
    end;
    AErr := 'segment basligi eksik: ' + APath;
    Exit;
  end;
  hdr := Trim(Copy(string(raw), 1, nl - 1));
  if hdr = VDB_EV_SEG_ENC_MAGIC then
  begin
    if not FCrypto.Encrypted then
    begin
      AErr := 'sifreli segment anahtarsiz okunamaz: ' + APath;
      Exit;
    end;
    enc := True;
  end
  else if hdr = VDB_EV_SEG_PLAIN_MAGIC then
  begin
    if not AAllowPlain then
    begin
      AErr := 'duz metin segment sifreli depoda kabul edilmedi: ' + APath;
      Exit;
    end;
    enc := False;
  end
  else
  begin
    AErr := Format('segment basligi gecersiz (%s): %s', [hdr, APath]);
    Exit;
  end;
  goodEnd := nl;
  pcur := nl + 1;
  { AStartOfs > 0: onek zaten bellekte (baska surec eklemis olabilir);
    yalniz yeni baytlar okunur. }
  if AStartOfs > 0 then
  begin
    if AStartOfs > Length(raw) then
    begin
      AErr := Format('segment beklenenden kucuk (%d < %d): %s',
        [Int64(Length(raw)), AStartOfs, APath]);
      Exit;
    end;
    pcur := AStartOfs + 1;
    goodEnd := AStartOfs;
  end;
  while pcur <= Length(raw) do
  begin
    nl := Pos(#10, Copy(string(raw), pcur, MaxInt));
    if nl = 0 then
    begin
      { Kesik son kayit: yalniz son segmentte acik kurtarma. }
      if ALast then
      begin
        ATruncateTo := goodEnd;
        Exit(True);
      end;
      AErr := Format('segment kesik kayit (offset %d): %s', [pcur - 1, APath]);
      Exit;
    end;
    nl := pcur + nl - 1;   { mutlak #10 konumu }
    line := Copy(raw, pcur, nl - pcur);
    r := SegParseFrame(line, enc, ev, perr);
    if r <> 1 then
    begin
      { Kayit #10 ile TAMAMLANMIS ama cozulemiyor/CRC tutmuyor: bu kesik
        yazim degil, bozulma/kurcalamadir. Sessizce kirpmak veri kaybi
        olur; FAIL-CLOSED. (Yalniz #10'suz kesik kuyruk kirpilir.) }
      AErr := Format('segment kaydi bozuk (offset %d): %s: %s',
        [pcur - 1, perr, APath]);
      Exit;
    end;
    if ev.Seq > FNextSeq then
    begin
      AErr := Format('segment sicil boslugu (beklenen %d, gelen %d): %s',
        [FNextSeq, ev.Seq, APath]);
      Exit;
    end;
    if ev.Seq = FNextSeq then MemAdd(ev);
    goodEnd := nl;
    pcur := nl + 1;
  end;
  Result := True;
end;

function TVdbEventStore.SegEnsure(out AErr: string): Boolean;
var
  nos: TVdbIntArray;
  sl: TStringList;
  tmp: string;
  fs: TFileStream;
  hdr, line: RawByteString;
  i: Integer;
begin
  Result := False;
  AErr := '';
  SegInitPaths;
  if SegPresent then
  begin
    FSegMode := True;
    if not SegList(nos, AErr) then Exit;
    if Length(nos) = 0 then
    begin
      AErr := 'segment listesi bos';
      Exit;
    end;
    if FSegActiveNo <> nos[High(nos)] then
    begin
      SegCloseStream;
      FSegActiveNo := nos[High(nos)];
    end;
    Result := True;
    Exit;
  end;
  if FSegMode then Exit(True);
  { Ilk kez: bellekteki tum olaylar segment 1'e ATOMIK olarak yazilir.
    Eski tek dosya SILINMEZ; yalniz artik okunmaz (segmentler onceliklidir). }
  SegCloseStream;
  FSegActiveNo := 1;
  hdr := SegHeaderMagic + #10;
  sl := nil;
  fs := nil;
  tmp := VDbTempPath(SegPath(FSegActiveNo));
  try
    fs := TFileStream.Create(tmp, fmCreate);
    fs.WriteBuffer(hdr[1], Length(hdr));
    for i := 0 to High(FEvents) do
    begin
      line := SegFrame(FEvents[i], AErr);
      if AErr <> '' then Exit;
      fs.WriteBuffer(line[1], Length(line));
    end;
    VDbFlushStream(fs);
    FSegActiveSize := fs.Size;
  finally
    fs.Free;
  end;
  if not VDbReplaceFile(tmp, SegPath(FSegActiveNo)) then
  begin
    AErr := 'ilk segment dosyasi yazilamadi';
    Exit;
  end;
  FSegMode := True;
  Result := True;
end;

{ Segment akisini kalici hale getirir ve tanilama sayacini artirir. }
procedure EvFsyncLog(fs: TFileStream);
begin
  VDbFlushStream(fs);
  Inc(VdbEventFsyncs);
end;

function TVdbEventStore.SegRotate(out AErr: string): Boolean;
var
  fs: TFileStream;
  hdr: RawByteString;
begin
  Result := False;
  AErr := '';
  { Onceki segmentte bekleyen kuyruk kalici olmadan numara ilerletilmez. }
  if not SegFlush(AErr) then Exit;
  { Eski segmentin yazma akisini kapatmadan yeni numaraya gecmeyiz. }
  SegCloseStream;
  Inc(FSegActiveNo);
  hdr := SegHeaderMagic + #10;
  try
    fs := TFileStream.Create(SegPath(FSegActiveNo), fmCreate);
    try
      fs.WriteBuffer(hdr[1], Length(hdr));
      EvFsyncLog(fs);
      FSegActiveSize := fs.Size;
    finally
      fs.Free;
    end;
  except
    on E: Exception do
    begin
      AErr := 'yeni segment acilamadi: ' + E.Message;
      Exit;
    end;
  end;
  FSegUnsynced := 0;
  FSegLastSyncMs := GetTickCount64;
  Result := True;
end;

{ SKILL21 §3: fsync zamanlamasi. Varsayilan (SegSyncEvery=1) her kayitta
  kalicidir; grup modunda sayac veya zaman esigi tetikler. }
function TVdbEventStore.SegSyncDue: Boolean;
begin
  Result := False;
  if FSegUnsynced <= 0 then Exit;
  if FSegSyncEvery <= 1 then
  begin
    Result := True;
    Exit;
  end;
  if FSegUnsynced >= FSegSyncEvery then
  begin
    Result := True;
    Exit;
  end;
  if (FSegSyncMs > 0) and
     (Int64(GetTickCount64) - Int64(FSegLastSyncMs) >= FSegSyncMs) then
    Result := True;
end;

{ Bekleyen kuyrugu diske indirir. Kilit gerekmez: yalniz kendi actigimiz
  segment dosyasinin OS tamponunu bosaltir. }
function TVdbEventStore.SegFlush(out AErr: string): Boolean;
var
  fs: TFileStream;
  own: Boolean;
begin
  Result := True;
  AErr := '';
  if (FSegUnsynced <= 0) or (FSegActiveNo = 0) then Exit;
  own := False;
  fs := nil;
  try
    if (FSegStream <> nil) and (FSegStreamNo = FSegActiveNo) then
      fs := FSegStream
    else
    begin
      fs := TFileStream.Create(SegPath(FSegActiveNo),
        fmOpenReadWrite or fmShareDenyNone);
      own := True;
    end;
    try
      EvFsyncLog(fs);
    finally
      if own then fs.Free;
    end;
  except
    on E: Exception do
    begin
      AErr := 'segment flush edilemedi: ' + E.Message;
      Result := False;
      Exit;
    end;
  end;
  FSegUnsynced := 0;
  FSegLastSyncMs := GetTickCount64;
end;

function TVdbEventStore.SegFlushNow(out AErr: string): Boolean;
begin
  Result := SegFlush(AErr);
end;

function TVdbEventStore.SegAppend(const AEv: TVdbEvent;
  out AErr: string): Boolean;
var
  line: RawByteString;
  sz: Int64;
begin
  Result := False;
  AErr := '';
  if not SegEnsure(AErr) then Exit;
  if (FSegMaxBytes > 0) and (FSegActiveSize >= FSegMaxBytes) then
    if not SegRotate(AErr) then Exit;
  line := SegFrame(AEv, AErr);
  if AErr <> '' then Exit;
  try
    if not SegOpenStream(AErr) then Exit;
    { Baska surec araya kayit eklemis olabilir; boyu tazele. Kilit bizde
      oldugu icin bu kontrol ile yazma arasina kimse giremez. }
    sz := FSegStream.Size;
    if sz <> FSegActiveSize then
    begin
      AErr := 'segment boyu beklenenden farkli';
      Exit;
    end;
    FSegStream.Seek(0, soEnd);
    FSegStream.WriteBuffer(line[1], Length(line));
    Inc(FSegActiveSize, Length(line));
    Inc(FSegUnsynced);
    if SegSyncDue then
    begin
      EvFsyncLog(FSegStream);
      FSegUnsynced := 0;
      FSegLastSyncMs := GetTickCount64;
    end;
  except
    on E: Exception do
    begin
      { Bozuk akisi birakma: sonraki yazim yeni bir handle acsin. }
      SegCloseStream;
      AErr := 'segment yazilamadi: ' + E.Message;
      Exit;
    end;
  end;
  Result := True;
end;

{ Kilit ALINMISKEN: baska sureclerin ekledigi kayitlari artimli olarak
  bellege alir. Yalniz boyutu/numarasi degisen segmentler okunur. }
function TVdbEventStore.SegRefreshTail(out AErr: string): Boolean;
var
  nos: TVdbIntArray;
  i: Integer;
  truncTo, start, sz: Int64;
  r0, r1: QWord;
begin
  Result := False;
  AErr := '';
  if not SegPresent then
  begin
    Result := True;
    Exit;
  end;
  FSegMode := True;
  if not SegList(nos, AErr) then Exit;
  if Length(nos) = 0 then
  begin
    Result := True;
    Exit;
  end;
  if FSegActiveNo = 0 then FSegActiveNo := nos[0];
  if nos[High(nos)] < FSegActiveNo then
  begin
    AErr := 'segment numaralari geriye gitti';
    Exit;
  end;
  for i := 0 to High(nos) do
  begin
    if nos[i] < FSegActiveNo then Continue;
    start := 0;
    if nos[i] = FSegActiveNo then start := FSegActiveSize;
    sz := 0;
    { Aktif segment zaten yazma icin ACIK: boyu ondan al. Ayni dosyayi
      read-only yeniden acmak, yazma tutamagi acikken Windows'ta ~4 ms
      (yazma onbellegini bosaltmaya zorluyor). }
    if (nos[i] = FSegActiveNo) and (i = High(nos)) and
       (FSegStream <> nil) and (FSegStreamNo = FSegActiveNo) then
      sz := FSegStream.Size
    else
      with TFileStream.Create(SegPath(nos[i]), fmOpenRead or fmShareDenyNone) do
      try
        sz := Size;
      finally
        Free;
      end;
    { Kendi yazdigimiz son segment hic degismediyse okunacak yeni bayt yok. }
    if (nos[i] = FSegActiveNo) and (i = High(nos)) and (sz = start) then
      Continue;
    truncTo := -1;
    if not SegReadRecords(SegPath(nos[i]), i = High(nos),
      not FCrypto.Encrypted, start, truncTo, AErr) then Exit;
    if truncTo >= 0 then
      if not EvTruncateTo(SegPath(nos[i]), truncTo, AErr) then Exit;
  end;
  if FSegActiveNo <> nos[High(nos)] then SegCloseStream;
  FSegActiveNo := nos[High(nos)];
  if (FSegStream <> nil) and (FSegStreamNo = FSegActiveNo) then
    FSegActiveSize := FSegStream.Size
  else
    with TFileStream.Create(SegPath(FSegActiveNo), fmOpenRead or fmShareDenyNone) do
    try
      FSegActiveSize := Size;
    finally
      Free;
    end;
  Result := True;
end;

function TVdbEventStore.BeginAppend(out AGuard: TVdbStoreLock;
  out AErr: string): Boolean;
begin
  Result := False;
  AErr := '';
  AGuard := nil;
  if FResolveErr <> '' then
  begin
    AErr := FResolveErr;
    Exit;
  end;
  if not AcquireLock(AGuard, AErr) then Exit;
  if not SegEnsure(AErr) then
  begin
    EndWrite(AGuard);
    Exit;
  end;
  if not SegRefreshTail(AErr) then
  begin
    EndWrite(AGuard);
    Exit;
  end;
  Result := True;
end;

function TVdbEventStore.StoreEncrypted: Boolean;
var
  fs: TFileStream;
  buf: AnsiString;
  n: Integer;
  nos: TVdbIntArray;
  lerr: string;
begin
  Result := False;
  { SKILL21 §3: segmentler varsa bicim ILK segmentin basligindan okunur. }
  if SegIsBaseLog and SegPresent then
  begin
    if not SegList(nos, lerr) then Exit;
    if Length(nos) = 0 then Exit;
    try
      fs := TFileStream.Create(SegPath(nos[0]), fmOpenRead or fmShareDenyNone);
      try
        n := Length(VDB_EV_SEG_ENC_MAGIC);
        SetLength(buf, n);
        if fs.Size < n then Exit;
        fs.ReadBuffer(buf[1], n);
      finally
        fs.Free;
      end;
    except
      Exit;
    end;
    Result := string(buf) = VDB_EV_SEG_ENC_MAGIC;
    Exit;
  end;
  if not FileExists(FEventsPath) then Exit;
  { Yalniz baslik kadar okunur: buyuk gunlugu bellege almak gereksiz.
    Basarisizlik "bilinmiyor" demektir; komut o zaman migration'i dener ve
    migration da fail-closed davranir. }
  fs := nil;
  try
    try
      fs := TFileStream.Create(FEventsPath, fmOpenRead or fmShareDenyNone);
      SetLength(buf, Length(VDB_EVENTS_ENC_MAGIC));
      n := fs.Read(buf[1], Length(buf));
      if n <> Length(buf) then Exit;
      Result := buf = VDB_EVENTS_ENC_MAGIC;
    finally
      fs.Free;
    end;
  except
    Result := False;
  end;
end;

function TVdbEventStore.MigratePlaintextCore(out AErr: string): Boolean;
var
  g, nEv, nSub, lastSeq: Int64;
  origEv, origSb: string;
begin
  Result := False;
  AErr := '';
  if not FCrypto.Encrypted then
  begin
    AErr := 'migration icin anahtar gerekli (depo duz metin)';
    Exit;
  end;
  if FResolveErr <> '' then
  begin
    AErr := FResolveErr;
    Exit;
  end;
  if FActiveGen > 0 then
  begin
    { Generation modeline zaten gecilmis: veriye DOKUNULMAZ. Bellekteki
      kopya bayat olabilir; cagiran taraf icerigi gorebilsin diye yukle. }
    if not StoreEncrypted then
    begin
      AErr := 'aktif generation var ama defter sifreli degil';
      Exit;
    end;
    if not LoadCore(False) then
    begin
      AErr := 'generation okunamadi: ' + FLastErr;
      Exit;
    end;
    Result := True;
    Exit;
  end;

  { 1) Iki acik metin defteri tek kilit altinda guvenli okunur. }
  if not LoadCore(True) then
  begin
    AErr := 'migration okunamadi: ' + FLastErr;
    Exit;
  end;
  nEv := Length(FEvents);
  if nEv > 0 then lastSeq := FEvents[High(FEvents)].Seq else lastSeq := 0;
  nSub := Length(FSubs);

  { 2) Yeni sifreli surum AYRI generation dizinine yazilir; eski dosyalar
    yerinde kalir, yani yarim kalan migration veri kaybetmez. }
  g := FActiveGen + 1;
  if not ForceDirectories(GenSubDir(g)) then
  begin
    AErr := 'generation dizini olusturulamadi: ' + GenSubDir(g);
    Exit;
  end;
  origEv := FEventsPath;
  origSb := FSubsPath;
  FEventsPath := GenSubDir(g) + VDB_EV_GEN_EVENTS;
  FSubsPath := GenSubDir(g) + VDB_EV_GEN_SUBS;
  if not SaveEventsCore then
  begin
    FEventsPath := origEv;
    FSubsPath := origSb;
    AErr := 'generation olay dosyasi yazilamadi: ' + FLastErr;
    Exit;
  end;
  if not SaveSubsCore then
  begin
    FEventsPath := origEv;
    FSubsPath := origSb;
    AErr := 'generation abonelik dosyasi yazilamadi: ' + FLastErr;
    Exit;
  end;

  { 3) Yazilan generation yeniden okunur: MAC dogrulamasi ve icerik
    karsilastirmasi (sayi + son seq) burada yapilir. }
  if not LoadCore(False) then
  begin
    FEventsPath := origEv;
    FSubsPath := origSb;
    AErr := 'generation dogrulanamadi: ' + FLastErr;
    Exit;
  end;
  if (Int64(Length(FEvents)) <> nEv) or (Int64(Length(FSubs)) <> nSub) then
  begin
    FEventsPath := origEv;
    FSubsPath := origSb;
    AErr := Format('generation sayilari uyusmuyor (olay %d -> %d, abonelik %d -> %d)',
      [nEv, Int64(Length(FEvents)), nSub, Int64(Length(FSubs))]);
    Exit;
  end;
  if (nEv > 0) and (FEvents[High(FEvents)].Seq <> lastSeq) then
  begin
    FEventsPath := origEv;
    FSubsPath := origSb;
    AErr := 'generation son seq uyusmuyor';
    Exit;
  end;

  { 4) Manifest yazilir, ardindan TEK atomik pointer degisikligiyle yeni
    surum etkin olur. Bu noktaya kadar hicbir sey etkin degildi. }
  if not WriteManifest(g, 'complete', AErr) then
  begin
    FEventsPath := origEv;
    FSubsPath := origSb;
    AErr := 'generation manifesti yazilamadi: ' + AErr;
    Exit;
  end;
  if not WriteActiveGen(g, AErr) then
  begin
    FEventsPath := origEv;
    FSubsPath := origSb;
    AErr := 'aktif generation yazilamadi: ' + AErr;
    Exit;
  end;
  FActiveGen := g;

  { 5) Parent dizin fsync: pointer kaydi dayanikli olmadan eski acik metin
    SILINMEZ (silinirse ve pointer kaybolursa veri kaybi olurdu). }
  if not VDbFlushDir(FBaseDir) then
  begin
    AErr := 'dizin fsync basarisiz; acik metin dosyalari SILINMEDI';
    Exit;
  end;

  { 6) Artik aktif olmayan acik metin defterleri silinir. }
  if not PurgePlaintextArtifacts(AErr) then Exit;

  AErr := '';
  Result := True;
end;

{ SKILL16: yazim artik tek yol (VDbSync.VDbStoreWriteLines): benzersiz
  tmp + fsync + .bak + atomik replace + dizin fsync. Eski yerel
  "tmp -> bak -> rename" kopyasi kaldirildi; iki uygulama riski yoktu. }

function TVdbEventStore.SaveEvents: Boolean;
var
  guard: TVdbStoreLock;
  lerr: string;
begin
  { SKILL16 §1.1: SaveEvents de ortak kilitten gecer. Kilit ALINMISKEN
    (or. Publish icinden) cekirdek dogrudan calisir; kilidi biz almaliysak
    sira "kilit -> DISKTEN taze yukle -> yaz"dir. Aksi halde BAYAT bellek
    goruntusu (or. baska bir surecin ekledigi olaylari bilmeyen bos dizi)
    diski ezer ve sessiz kayip olur. }
  if VDbStoreLockHeld(LockPath) then
    Exit(SaveEventsCore);
  if not AcquireLock(guard, lerr) then
  begin
    FLastErr := lerr;
    Exit(False);
  end;
  try
    if not LoadCore(False) then
    begin
      FLastErr := 'olay deposu okunamadi: ' + FLastErr;
      Exit(False);
    end;
    Result := SaveEventsCore;
  finally
    EndWrite(guard);
  end;
end;

function TVdbEventStore.SaveEventsCore: Boolean;
var
  sl: TStringList;
  i: Integer;
begin
  Result := False;
  FLastErr := '';
  { SKILL21 §3: segment modunda gunluk segmentlere yazilir; bu eski
    tek-dosya yazimi yalnizca migration'in generation kopyasi icin kalir. }
  if SegIsBaseLog and FSegMode then Exit(True);
  sl := TStringList.Create;
  try
    sl.Add(VDB_EVENTS_MAGIC);
    for i := 0 to High(FEvents) do
      sl.Add(IntToStr(FEvents[i].Seq) + #9 + Esc(FEvents[i].Channel) + #9 +
        IntToStr(FEvents[i].PublishedUnix) + #9 + Esc(FEvents[i].Payload));
    Result := SaveOne(FEventsPath, VDB_EVENTS_MAGIC, VDB_EVENTS_ENC_MAGIC, sl,
      FLastErr);
  finally
    sl.Free;
  end;
end;

function TVdbEventStore.SaveSubs: Boolean;
var
  guard: TVdbStoreLock;
  lerr: string;
begin
  { SKILL16 §1.1: SaveSubs de ortak kilitten gecer; bagimsiz cagrida
    "kilit -> taze yukle -> yaz" (SaveEvents ile ayni gerekce). }
  if VDbStoreLockHeld(LockPath) then
    Exit(SaveSubsCore);
  if not AcquireLock(guard, lerr) then
  begin
    FLastErr := lerr;
    Exit(False);
  end;
  try
    if not LoadCore(False) then
    begin
      FLastErr := 'olay deposu okunamadi: ' + FLastErr;
      Exit(False);
    end;
    Result := SaveSubsCore;
  finally
    EndWrite(guard);
  end;
end;

function TVdbEventStore.SaveSubsCore: Boolean;
var
  sl: TStringList;
  i: Integer;
begin
  Result := False;
  FLastErr := '';
  sl := TStringList.Create;
  try
    sl.Add(VDB_SUBS_MAGIC);
    for i := 0 to High(FSubs) do
      sl.Add(Esc(FSubs[i].Name) + #9 + Esc(FSubs[i].Channel) + #9 +
        IntToStr(FSubs[i].Cursor) + #9 + IntToStr(FSubs[i].CreatedUnix) + #9 +
        IntToStr(FSubs[i].Delivered) + #9 +
        IntToStr(FSubs[i].LastDeliveredUnix) + #9 +
        IntToStr(FSubs[i].DSeq) + #9 + IntToStr(FSubs[i].PendId) + #9 +
        IntToStr(FSubs[i].PendFrom) + #9 + IntToStr(FSubs[i].PendUpTo) + #9 +
        IntToStr(FSubs[i].PendExpires) + #9 +
        IntToStr(FSubs[i].LastAckId) + #9 +
        IntToStr(FSubs[i].PendCount));
    Result := SaveOne(FSubsPath, VDB_SUBS_MAGIC, VDB_SUBS_ENC_MAGIC, sl,
      FLastErr);
  finally
    sl.Free;
  end;
end;

function TVdbEventStore.Publish(const AChannel, APayload: string;
  ANowUnix: Int64; out ASeq: Int64; out AErr: string): Boolean;
var
  ch: string;
  ev: TVdbEvent;
  n: Integer;
  segLog: Boolean;
  guard: TVdbStoreLock;
  lerr: string;
begin
  Result := False;
  ASeq := 0;
  AErr := '';
  ch := Trim(AChannel);
  if ch = '' then
  begin
    AErr := 'kanal bos olamaz';
    Exit;
  end;
  if Length(ch) > VDB_EV_MAX_CHANNEL then
  begin
    AErr := Format('kanal adi en fazla %d karakter olabilir', [VDB_EV_MAX_CHANNEL]);
    Exit;
  end;
  if Length(APayload) > VDB_EV_MAX_PAYLOAD then
  begin
    AErr := Format('olay yuku en fazla %d karakter olabilir', [VDB_EV_MAX_PAYLOAD]);
    Exit;
  end;
  segLog := SegIsBaseLog;
  if segLog then
  begin
    if not BeginAppend(guard, lerr) then
    begin
      AErr := lerr;
      Exit;
    end;
  end
  else
  begin
    if not BeginWrite(guard, lerr) then
    begin
      AErr := lerr;
      Exit;
    end;
  end;
  try
    { SKILL16: kapasite karari TAZE durum uzerinden verilir. }
    if Length(FEvents) >= VDB_EVENTS_MAX then
    begin
      { Fail-closed: sessizce eski olayi dusurmek "kayip" demektir. }
      AErr := Format('olay gunlugu dolu (%d olay): en eski olay silinmedi, ' +
        'yeni olay REDDEDILDI', [VDB_EVENTS_MAX]);
      Exit;
    end;

    ev.Seq := FNextSeq;
    ev.Channel := ch;
    ev.Payload := APayload;
    ev.PublishedUnix := ANowUnix;

    if segLog then
    begin
      { SKILL21 §3: O(1) ekleme. Tum gunluk yeniden YAZILMAZ; yalniz son
        segmente bir kayit eklenir ve fsync edilir. }
      if not SegAppend(ev, lerr) then
      begin
        AErr := 'olay gunlugu yazilamadi: ' + lerr;
        Exit;
      end;
      MemAdd(ev);
    end
    else
    begin
      { Generation dosyasi tek dosya bicimini korur. }
      n := Length(FEvents);
      SetLength(FEvents, n + 1);
      FEvents[n] := ev;
      Inc(FNextSeq);
      if not SaveEvents then
      begin
        { Bellek/disk uyusmazligi birakma: eklenen olayi geri al. }
        SetLength(FEvents, n);
        Dec(FNextSeq);
        AErr := 'olay gunlugu yazilamadi: ' + FLastErr;
        Exit;
      end;
      ChanIdxAdd(ev.Channel, ev.Seq);
    end;
    ASeq := ev.Seq;
    Result := True;
  finally
    guard.Release;
    guard.Free;
  end;
end;

function TVdbEventStore.Subscribe(const AName, AChannel: string;
  ANowUnix: Int64; out AErr: string): Boolean;
var
  nm, ch: string;
  sb: TVdbSubscription;
  guard: TVdbStoreLock;
  lerr: string;
begin
  Result := False;
  AErr := '';
  nm := Trim(AName);
  ch := Trim(AChannel);
  if nm = '' then
  begin
    AErr := 'abonelik adi bos olamaz';
    Exit;
  end;
  if Length(nm) > VDB_EV_MAX_SUBNAME then
  begin
    AErr := Format('abonelik adi en fazla %d karakter olabilir', [VDB_EV_MAX_SUBNAME]);
    Exit;
  end;
  if ch = '' then
  begin
    AErr := 'kanal bos olamaz';
    Exit;
  end;
  if Length(ch) > VDB_EV_MAX_CHANNEL then
  begin
    AErr := Format('kanal adi en fazla %d karakter olabilir', [VDB_EV_MAX_CHANNEL]);
    Exit;
  end;
  if not BeginWrite(guard, lerr) then
  begin
    AErr := lerr;
    Exit;
  end;
  try
    { SKILL16: tekrar kontrolu ve imlec TAZE durumdan hesaplanir. }
    if IndexOfSub(nm) >= 0 then
    begin
      AErr := Format('"%s" adli abonelik zaten var', [nm]);
      Exit;
    end;

    sb.Name := nm;
    sb.Channel := ch;
    { Gecmis olaylar teslim edilmez: imlec = su anki son seq. }
    sb.Cursor := FNextSeq - 1;
    sb.CreatedUnix := ANowUnix;
    sb.Delivered := 0;
    sb.LastDeliveredUnix := 0;
    sb.DSeq := 0;
    sb.PendId := 0;
    sb.PendFrom := 0;
    sb.PendUpTo := 0;
    sb.PendExpires := 0;
    sb.PendCount := 0;
    sb.LastAckId := 0;

    SetLength(FSubs, Length(FSubs) + 1);
    FSubs[High(FSubs)] := sb;
    if not SaveSubs then
    begin
      SetLength(FSubs, Length(FSubs) - 1);
      AErr := 'abonelik defteri yazilamadi: ' + FLastErr;
      Exit;
    end;
    Result := True;
  finally
    guard.Release;
    guard.Free;
  end;
end;

function TVdbEventStore.Unsubscribe(const AName: string): Boolean;
var
  i, k: Integer;
  guard: TVdbStoreLock;
  lerr: string;
begin
  Result := False;
  FLastErr := '';
  if not BeginWrite(guard, lerr) then
  begin
    FLastErr := lerr;
    Exit;
  end;
  try
    i := IndexOfSub(AName);
    if i < 0 then
    begin
      FLastErr := 'abonelik bulunamadi: ' + AName;
      Exit;
    end;
    for k := i to High(FSubs) - 1 do
      FSubs[k] := FSubs[k + 1];
    SetLength(FSubs, Length(FSubs) - 1);
    if not SaveSubs then
    begin
      FLastErr := 'abonelik defteri yazilamadi: ' + FLastErr;
      Exit(False);
    end;
    Result := True;
  finally
    guard.Release;
    guard.Free;
  end;
end;

function TVdbEventStore.Poll(const AName: string; ALimit: Integer;
  ANowUnix: Int64; out AEvents: TVdbEventArray; out ACursor: Int64;
  out ADeliveryId: Int64; out ALeaseExpires: Int64;
  out AErr: string): Boolean;
var
  si, i, cnt: Integer;
  take: TVdbEventArray;
  newCursor, pfrom, pup, pid, pexp: Int64;
  oldDSeq, oldPend, oldFrom, oldUp, oldExp: Int64;
  oldCount: Integer;
  guard: TVdbStoreLock;
  lerr: string;
begin
  Result := False;
  AErr := '';
  SetLength(AEvents, 0);
  ACursor := 0;
  ADeliveryId := 0;
  ALeaseExpires := 0;
  if ALimit <= 0 then
  begin
    AErr := 'limit pozitif olmali';
    Exit;
  end;
  if not BeginWrite(guard, lerr) then
  begin
    AErr := lerr;
    Exit;
  end;
  try
    { SKILL16: imlec TAZE durumdan okunur. SKILL21 §1: imlec ACK
      gelene kadar ILERLEMEZ; teslimat ACK bekleyen olarak diske yazilir. }
    si := IndexOfSub(AName);
    if si < 0 then
    begin
      AErr := 'abonelik bulunamadi: ' + AName;
      Exit;
    end;

    newCursor := FSubs[si].Cursor;

    { 1) Gecerli lease'li acik teslimat: AYNI kimlik + AYNI aralik,
      diske yazim YOK (retry idempotent). }
    if (FSubs[si].PendId <> 0) and (ANowUnix <= FSubs[si].PendExpires) then
    begin
      pid := FSubs[si].PendId;
      pexp := FSubs[si].PendExpires;
      pfrom := FSubs[si].PendFrom;
      pup := FSubs[si].PendUpTo;
      cnt := 0;
      PollRange(FSubs[si].Channel, pfrom, pup, 0, take);
      cnt := Length(take);
      if cnt = 0 then
      begin
        AErr := 'acik teslimat olaylari gunlukte bulunamadi';
        Exit;
      end;
      AEvents := take;
      ACursor := newCursor;
      ADeliveryId := pid;
      ALeaseExpires := pexp;
      Result := True;
      Exit;
    end;

    { 2) Yeni teslimat: acik yoksa imlecten sonraki en fazla ALimit olay;
      lease'i dolmus acik varsa AYNI aralik (olaylar hala gunlukte). }
    if FSubs[si].PendId <> 0 then
    begin
      pfrom := FSubs[si].PendFrom;
      pup := FSubs[si].PendUpTo;
    end
    else
    begin
      cnt := 0;
      pfrom := 0;
      pup := 0;
      PollRange(FSubs[si].Channel, FSubs[si].Cursor + 1, High(Int64), ALimit,
        take);
      cnt := Length(take);
      if cnt > 0 then
      begin
        pfrom := take[0].Seq;
        pup := take[cnt - 1].Seq;
      end;
      if cnt = 0 then
      begin
        { Teslim edilecek yeni olay yok: imlec/dosya degismez. }
        ACursor := FSubs[si].Cursor;
        Result := True;
        Exit;
      end;
    end;

    cnt := 0;
    PollRange(FSubs[si].Channel, pfrom, pup, 0, take);
    cnt := Length(take);
    if cnt = 0 then
    begin
      AErr := 'teslimat araliginda olay bulunamadi';
      Exit;
    end;

    oldDSeq := FSubs[si].DSeq;
    oldPend := FSubs[si].PendId;
    oldFrom := FSubs[si].PendFrom;
    oldUp := FSubs[si].PendUpTo;
    oldExp := FSubs[si].PendExpires;
    oldCount := FSubs[si].PendCount;
    pid := oldDSeq + 1;
    FSubs[si].DSeq := pid;
    FSubs[si].PendId := pid;
    FSubs[si].PendFrom := pfrom;
    FSubs[si].PendUpTo := pup;
    FSubs[si].PendExpires := ANowUnix + VDB_EV_DELIVERY_LEASE_SEC;
    { SKILL22 §4: GERCEK teslimat adedi kalici olarak saklanir; ACK sayaci
      bu degerle dogrulanir (global Seq aralik uzunlugu olay adedi degil). }
    FSubs[si].PendCount := cnt;
    if not SaveSubs then
    begin
      FSubs[si].DSeq := oldDSeq;
      FSubs[si].PendId := oldPend;
      FSubs[si].PendFrom := oldFrom;
      FSubs[si].PendUpTo := oldUp;
      FSubs[si].PendExpires := oldExp;
      FSubs[si].PendCount := oldCount;
      AErr := 'abonelik defteri yazilamadi: ' + FLastErr;
      Exit;
    end;

    AEvents := take;
    ACursor := newCursor;
    ADeliveryId := pid;
    ALeaseExpires := FSubs[si].PendExpires;
    Result := True;
  finally
    guard.Release;
    guard.Free;
  end;
end;

function TVdbEventStore.Ack(const AName: string; ADeliveryId: Int64;
  ANowUnix: Int64; out AAcked: Boolean; out AErr: string): Boolean;
var
  si: Integer;
  guard: TVdbStoreLock;
  lerr: string;
  { SKILL22 §4: kanal bazinda gercek teslimat adedi. }
  cnt: Integer;
  take: TVdbEventArray;
  oldCursor, oldLast, oldAck: Int64;
  oldDelivered: Integer;
  oldPend, oldFrom, oldUp, oldExp: Int64;
  oldCount: Integer;
begin
  Result := False;
  AErr := '';
  AAcked := False;
  if ADeliveryId <= 0 then
  begin
    AErr := 'teslimat kimligi pozitif olmali';
    Exit;
  end;
  if not BeginWrite(guard, lerr) then
  begin
    AErr := lerr;
    Exit;
  end;
  try
    { SKILL21 §3: ACK oncesi bekleyen segment kuyrugu KALICI hale getirilir.
      Grup fsync modunda bile ACK edilen olaylar crash sonrasi kaybolmaz. }
    if FSegMode and not SegFlush(lerr) then
    begin
      AErr := lerr;
      Exit;
    end;
    si := IndexOfSub(AName);
    if si < 0 then
    begin
      AErr := 'abonelik bulunamadi: ' + AName;
      Exit;
    end;

    if FSubs[si].PendId = ADeliveryId then
    begin
      { SKILL22 §4 (NEW BUG): `Delivered` GERCEK ACK edilen olay adedini
        sayar. Global Seq aralik uzunlugu (PendUpTo - PendFrom + 1) olay
        ADEDI DEGILDIR: Seq tum kanallar icin artar, abonelik ise yalniz
        kendi kanalindaki olaylari alir. Ornek: orders kanalinda seq 1,3,5
        teslim edildiginde boy 3 iken eski hesap 5-1+1 = 5 veriyordu.
        Adet simdi gunlukten KANAL BAZINDA yeniden sayilir; bu ayni zamanda
        ACK oncesi gunluk tutarlilik denetimidir (BeginWrite gunlugu diskten
        tazeler). Teslimat araligindaki olaylar gunlukte yoksa (kayip/kesik
        gunluk) ACK SESSIZCE 0 saymaz: ACIK hata verir, durum degismez. }
      SetLength(take, 0);
      PollRange(FSubs[si].Channel, FSubs[si].PendFrom,
        FSubs[si].PendUpTo, 0, take);
      cnt := Length(take);
      if FSubs[si].PendCount > 0 then
      begin
        { POLL'da saklanan GERCEK adet ile gunlukten sayilan adet
          karsilastirilir. Uyusmazlik = gunluk kaybi/kesigi; sessizce
          yanlis sayim yapmak yerine ACK reddedilir. }
        if cnt <> FSubs[si].PendCount then
        begin
          AErr := Format('teslimat gunlugu ile tutarsiz (beklenen %d, ' +
            'bulunan %d); ACK reddedildi', [FSubs[si].PendCount, cnt]);
          Exit;
        end;
      end
      else
      begin
        { Eski 12 alanli dosya: adet bilinmiyor; kanal bazinda sayilir.
          Hic olay yoksa gunluk kaybi var demektir -> ACIK hata. }
        if cnt <= 0 then
        begin
          AErr := 'teslimat araligindaki olaylar gunlukte bulunamadi; ' +
            'ACK reddedildi (sessiz sayim yok)';
          Exit;
        end;
      end;
      if cnt <= 0 then
      begin
        AErr := 'teslimat araligindaki olaylar gunlukte bulunamadi; ' +
          'ACK reddedildi (sessiz sayim yok)';
        Exit;
      end;
      { Tasma denetimi: toplama Int64'te yapilir, sonuc Integer'a SIGMAZSA
        ACK reddedilir (sayac negatife donmez). }
      if Int64(FSubs[si].Delivered) + Int64(cnt) > High(Integer) then
      begin
        AErr := Format('teslimat sayaci tasmasi (Delivered=%d, +%d)',
          [FSubs[si].Delivered, cnt]);
        Exit;
      end;
      oldCursor := FSubs[si].Cursor;
      oldDelivered := FSubs[si].Delivered;
      oldLast := FSubs[si].LastDeliveredUnix;
      oldAck := FSubs[si].LastAckId;
      oldPend := FSubs[si].PendId;
      oldFrom := FSubs[si].PendFrom;
      oldUp := FSubs[si].PendUpTo;
      oldExp := FSubs[si].PendExpires;
      oldCount := FSubs[si].PendCount;
      FSubs[si].Cursor := FSubs[si].PendUpTo;
      Inc(FSubs[si].Delivered, cnt);
      FSubs[si].LastDeliveredUnix := ANowUnix;
      FSubs[si].LastAckId := ADeliveryId;
      FSubs[si].PendId := 0;
      FSubs[si].PendFrom := 0;
      FSubs[si].PendUpTo := 0;
      FSubs[si].PendExpires := 0;
      FSubs[si].PendCount := 0;
      if not SaveSubs then
      begin
        FSubs[si].Cursor := oldCursor;
        FSubs[si].Delivered := oldDelivered;
        FSubs[si].LastDeliveredUnix := oldLast;
        FSubs[si].LastAckId := oldAck;
        FSubs[si].PendId := oldPend;
        FSubs[si].PendFrom := oldFrom;
        FSubs[si].PendUpTo := oldUp;
        FSubs[si].PendExpires := oldExp;
        FSubs[si].PendCount := oldCount;
        AErr := 'abonelik defteri yazilamadi: ' + FLastErr;
        Exit;
      end;
      AAcked := True;
      Result := True;
      Exit;
    end;

    if (FSubs[si].PendId = 0) and (FSubs[si].LastAckId = ADeliveryId) then
    begin
      { Zaten onaylanmis: idempotent, dosya degismez. }
      Result := True;
      Exit;
    end;

    AErr := Format('teslimat %d bu abonelikte acik degil', [ADeliveryId]);
  finally
    guard.Release;
    guard.Free;
  end;
end;

end.
