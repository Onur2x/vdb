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
  VDbBase64;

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
  end;
  TVdbSubscriptionArray = array of TVdbSubscription;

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
  end;

{ Unix saniye (POLL/SHOW ciktilarinda kullanilir; testler de kullanir). }
function VdbEventNowUnix: Int64;

implementation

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
  { SKILL21 §2: generation dizini, defter dosyalarinin bulundugu dizinin
    altindadir. ACTIVE varsa yollar generation'a cevrilir. }
  FBaseDir := ExtractFileDir(AEventsPath);
  FGenDir := IncludeTrailingPathDelimiter(FBaseDir) + VDB_EV_GEN_DIR;
  EvDerive(AKey, FCrypto);
  FMigratedPlain := False;
  Seed;
  ResolvePaths;
end;

procedure TVdbEventStore.Seed;
begin
  SetLength(FEvents, 0);
  SetLength(FSubs, 0);
  FLastErr := '';
  FNextSeq := 1;
end;

function TVdbEventStore.LastError: string;
begin
  Result := FLastErr;
end;

function TVdbEventStore.LockPath: string;
begin
  { Olay gunlugu ve abonelik defteri TEK kilidi paylasir: iki dosya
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
  i: Integer;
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
            12 alan. 7..11 alan yarim/eski bicim -> fail-closed. }
          if (f.Count <> 6) and (f.Count < 12) then
          begin
            FLastErr := Format(
              'abone satiri %d: 6 veya 12 alan bekleniyordu, %d bulundu',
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
          if f.Count >= 12 then
          begin
            sb.DSeq := StrToInt64Def(f[6], -1);
            sb.PendId := StrToInt64Def(f[7], -1);
            sb.PendFrom := StrToInt64Def(f[8], -1);
            sb.PendUpTo := StrToInt64Def(f[9], -1);
            sb.PendExpires := StrToInt64Def(f[10], -1);
            sb.LastAckId := StrToInt64Def(f[11], -1);
            if (sb.DSeq < 0) or (sb.PendId < 0) or (sb.PendFrom < 0) or
               (sb.PendUpTo < 0) or (sb.PendExpires < 0) or
               (sb.LastAckId < 0) then
            begin
              FLastErr := Format('abone satiri %d: teslimat alanlari bozuk',
                [i + 1]);
              Exit(False);
            end;
            if sb.PendId = 0 then
            begin
              if (sb.PendFrom <> 0) or (sb.PendUpTo <> 0) or
                 (sb.PendExpires <> 0) then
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
  sl: TStringList;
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

function TVdbEventStore.StoreEncrypted: Boolean;
var
  fs: TFileStream;
  buf: AnsiString;
  n: Integer;
begin
  Result := False;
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
        IntToStr(FSubs[i].LastAckId));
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
  if not BeginWrite(guard, lerr) then
  begin
    AErr := lerr;
    Exit;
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
      SetLength(take, 0);
      for i := 0 to High(FEvents) do
      begin
        if FEvents[i].Seq < pfrom then Continue;
        if FEvents[i].Seq > pup then Break;
        if not SameText(FEvents[i].Channel, FSubs[si].Channel) then Continue;
        SetLength(take, cnt + 1);
        take[cnt] := FEvents[i];
        Inc(cnt);
      end;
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
      for i := 0 to High(FEvents) do
      begin
        if cnt >= ALimit then Break;
        if FEvents[i].Seq <= FSubs[si].Cursor then Continue;
        if not SameText(FEvents[i].Channel, FSubs[si].Channel) then Continue;
        if pfrom = 0 then pfrom := FEvents[i].Seq;
        pup := FEvents[i].Seq;
        Inc(cnt);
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
    SetLength(take, 0);
    for i := 0 to High(FEvents) do
    begin
      if FEvents[i].Seq < pfrom then Continue;
      if FEvents[i].Seq > pup then Break;
      if not SameText(FEvents[i].Channel, FSubs[si].Channel) then Continue;
      SetLength(take, cnt + 1);
      take[cnt] := FEvents[i];
      Inc(cnt);
    end;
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
    pid := oldDSeq + 1;
    FSubs[si].DSeq := pid;
    FSubs[si].PendId := pid;
    FSubs[si].PendFrom := pfrom;
    FSubs[si].PendUpTo := pup;
    FSubs[si].PendExpires := ANowUnix + VDB_EV_DELIVERY_LEASE_SEC;
    if not SaveSubs then
    begin
      FSubs[si].DSeq := oldDSeq;
      FSubs[si].PendId := oldPend;
      FSubs[si].PendFrom := oldFrom;
      FSubs[si].PendUpTo := oldUp;
      FSubs[si].PendExpires := oldExp;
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
  oldCursor, oldLast, oldAck: Int64;
  oldDelivered: Integer;
  oldPend, oldFrom, oldUp, oldExp: Int64;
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
    si := IndexOfSub(AName);
    if si < 0 then
    begin
      AErr := 'abonelik bulunamadi: ' + AName;
      Exit;
    end;

    if FSubs[si].PendId = ADeliveryId then
    begin
      oldCursor := FSubs[si].Cursor;
      oldDelivered := FSubs[si].Delivered;
      oldLast := FSubs[si].LastDeliveredUnix;
      oldAck := FSubs[si].LastAckId;
      oldPend := FSubs[si].PendId;
      oldFrom := FSubs[si].PendFrom;
      oldUp := FSubs[si].PendUpTo;
      oldExp := FSubs[si].PendExpires;
      FSubs[si].Cursor := FSubs[si].PendUpTo;
      Inc(FSubs[si].Delivered,
        Integer(FSubs[si].PendUpTo - FSubs[si].PendFrom + 1));
      FSubs[si].LastDeliveredUnix := ANowUnix;
      FSubs[si].LastAckId := ADeliveryId;
      FSubs[si].PendId := 0;
      FSubs[si].PendFrom := 0;
      FSubs[si].PendUpTo := 0;
      FSubs[si].PendExpires := 0;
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
