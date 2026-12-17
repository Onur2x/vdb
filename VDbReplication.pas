unit VDbReplication;

{ R-17 Streaming Replication — WAL log-shipping + GERCEK TCP akisi (tam)

  Tasarim notu
  -----------
  Proje kurali "harici DLL yok, saf FPC" oldugu icin log-shipping
  modu agsiz ve deterministiktir (ag asagida). Tasima adimi:

    Primary: WALEnabled + Archive dizin acik. Her segment dolunca
             <base>_NNNNNNNN.wal arsive tasinir.
             `WalShipOnce` arsivdeki YENI segmentleri "ship" (hedef)
             dizinine kopyalar. Bu, streaming'in tasima adimidir.

    Standby: `WalApplyOnce` ship dizinindeki, daha once uygulanmamis
             segmentleri `TVDb.ApplyWalSegmentFile` ile kendi .odb'sine
             uygular. Bu, streaming'in uygulama adimidir.

  Gercek thread'li/ag'li dongu icin ayni iki adim bir arka plan
  thread'inde periyodik cagrilir (WalSenderLoop / WalReceiverLoop).
  Bu birim thread BASLATMAZ; `PUMP REPLICATION` ile adim SQL'den
  deterministik olarak tetiklenir (test edilebilirlik).

  Replikasyon slotlari kalicidir: `<DataDir>/.replslots` dosyasinda
  slot adi | restartLSN | confirmedLSN | active olarak saklanir.

  ---- R-17 FULL (2026-10-13): GERCEK TCP AKISI (VDbNet) ----
  Primary: `TVdbWalSenderThread` (START REPLICATION PRIMARY TCP
  PORT n SLOT 's') dinleme soketi acar, baglanan alicilarla el
  sikisir ve arsivdeki RestartLSN'den buyuk segmentleri protokolle
  AKITIR; her segmentten sonra ACK bekler. Motor DIKKATE ALINMAZ:
  yalnizca arsiv DOSYALARI okunur, primary SQL'e acik kalir.
  Standby: `TVdbWalReceiverThread` (START REPLICATION STANDBY TCP
  HOST 'h' PORT n SLOT 's') primary'ye baglanir, segmentleri alir,
  CRC32 dogrular ve `ApplyWalSegmentFile` ile aninda uygular. Akis
  sirasinda standby MOTORU BU THREAD'E AITTIR: baska cumle reddedilir
  (once STOP REPLICATION).
  Protokol: 'VDBR' magic + u32 surum el sikismasi; SEGMENT mesaji
  (ad, no, crc32, uzunluk, veri) + ACK (dogrulanmis LSN); boslukta
  HEARTBEAT; kapanista END.
  TCP thread'leri GLOBAL slot durumunu degil KENDI slot dosyasini
  (parametre) kullanir: ayni surecte bir primary ve bir standby
  AYNI ANDA akabilir (test tam boyle yapiyor). }

{$mode delphi}{$H+}

interface

uses SysUtils, Classes, VDbCore, VDbTypes, VDbNet, VDbCrc32,
  VDbCryptoCore, VDbCrypt, VDbTls;

type
  { Replikasyon rolleri }
  TReplicationRole = (rrNone, rrPrimary, rrStandby);

  { Replikasyon slotu. RestartLSN primary tarafinda en son GONDERILEN
    segment numarasi; ConfirmedLSN standby tarafinda en son UYGULANAN
    segment numarasidir. }
  TReplSlot = record
    SlotName: string;
    RestartLSN: Int64;
    ConfirmedLSN: Int64;
    Active: Boolean;
  end;

  TReplSlotArray = array of TReplSlot;

  { WAL gonderici/alıcı durumu }
  TReplicationState = record
    Role: TReplicationRole;
    PrimaryConnInfo: string;   // standby: ship dizini (primary arsivi)
    SlotName: string;          // replication slot adi
    LastLSN: Int64;            // son islenen segment (LSN)
    IsRunning: Boolean;
    ShippedCount: Integer;     // primary: gonderilen segment sayisi
    AppliedCount: Integer;     // standby: uygulanan segment sayisi
  end;

var
  GReplicationState: TReplicationState;

{ ---- Rol / durum ---- }
function StartReplicationPrimary(const SlotName, DestDir: string): Boolean;
function StartReplicationStandby(const ConnInfo, SlotName: string): Boolean;
function StopReplication: Boolean;
function GetReplicationStatus(out State: TReplicationState): Boolean;

{ ---- Slot yonetimi (kalici) ---- }
procedure SetReplicationDataDir(const ADir: string);
function GetReplicationDataDir: string;
{ P-185: agdan gelen segment adini beyaz listeyle dogrular. }
function SafeWalSegName(const nm: string): Boolean;
function CreateReplicationSlot(const SlotName: string): Boolean;
function DropReplicationSlot(const SlotName: string): Boolean;
function GetReplicationSlots: TReplSlotArray;
function FindReplicationSlot(const SlotName: string; out Slot: TReplSlot): Boolean;
function UpdateReplicationSlot(const Slot: TReplSlot): Boolean;
procedure SaveReplicationSlots;
procedure LoadReplicationSlots;

{ ---- Segment yardimcilari ---- }
{ 'foo_00000007.wal' -> 7 ; segment no yoksa 0. }
function SegmentNoOfFile(const AFileName: string): Int64;
{ Dizindeki tum *.wal dosyalarini (tam yol) segment numarasina gore
  ARTAN sirada dondurur. }
function ArchiveSegmentFiles(const ADir: string): TStrArray;

{ ---- Asil log-shipping adimlari ---- }
{ Primary: ArchiveDir'deki, DestDir'de HENUZ olmayan segmentleri
  kopyalar. Slot.RestartLSN'i gunceller. Doner: basarili mi. }
function WalShipOnce(const ArchiveDir, DestDir, SlotName: string;
  out Shipped: Integer): Boolean;

{ Standby: SrcDir'deki, slot.ConfirmedLSN'den BUYUK numarali
  segmentleri ADb'ye uygular. Slot.ConfirmedLSN'i gunceller. }
function WalApplyOnce(ADb: TVDb; const SrcDir, SlotName: string;
  out Applied: Integer): Boolean;

{ Rol'e gore tek adim calistirir (SQL `PUMP REPLICATION`).
  Primary: shipDir'e gonderir; Standby: connInfo'dan uygular. }
function PumpReplication(ADb: TVDb; const ShipDir: string;
  out Count: Integer; out Msg: string): Boolean;

{ ==================== R-17 FULL: GERCEK TCP AKISI ==================== }

type
  { TCP WAL gonderici (primary tarafi). Arsiv dizinini dinler; baglanan
    alicilarla el sikisir ve RestartLSN'den buyuk arsiv segmentlerini
    protokolle akitar. Gonderici motoru HIC kullanmaz: yalnizca arsiv
    DOSYALARINI okur; primary, akis sirasinda SQL'e acik kalir. }
  TVdbWalSenderThread = class(TThread)
  private
    FPort: Word;
    FArchiveDir: string;
    FSlotName: string;
    FSlotFile: string;
    FListenHost: string;
    FListen: TVdbSocket;
    FClient: TVdbSocket;
    FAccepted: Integer;
    FSent: Integer;
    FLastErr: string;
    FRequireTls: Boolean;
    FTlsCert: string;
    FTlsKey: string;
    FTlsCtx: TVdbTlsContext;
    function ServeClient(ASock: TVdbSocket): Boolean;
  protected
    procedure Execute; override;
  public
    constructor Create(APort: Word; const AArchiveDir, ASlotName,
      ASlotFile: string; const AListenHost: string = '');
    { Terminate + dinleme/istemci soketlerini uyandir (kapanislari
      thread kendisi yapar). }
    procedure Stop;
    { Dinleme soketi kurulmus mu? (Execute'in ilk isi budur; kurulum
      basarisizsa thread hatayla biter.) }
    function ListenReady: Boolean;
    property Accepted: Integer read FAccepted;
    property Sent: Integer read FSent;
    property LastError: string read FLastErr;
    property Port: Word read FPort;
    property SlotName: string read FSlotName;
  end;

  { TCP WAL alicisi (standby tarafi). Primary'ye baglanir, segmentleri
    alir, CRC32 dogrular ve motor uzerinde aninda uygular. AKIS
    SIRASINDA MOTOR BU THREAD'E AITTIR: ayni motor uzerinde baska
    yurutucu cumlesi calistirilamaz (STOP REPLICATION ile birakilir). }
  TVdbWalReceiverThread = class(TThread)
  private
    FHost: string;
    FPort: Word;
    FSlotName: string;
    FSlotFile: string;
    FInboxDir: string;
    FDb: TVDb;
    FSock: TVdbSocket;
    FApplied: Integer;
    FLastErr: string;
    FConnected: Boolean;
    FRequireTls: Boolean;
    FTlsCa: string;
    FTlsHost: string;
  protected
    procedure Execute; override;
  public
    constructor Create(ADb: TVDb; const AHost: string; APort: Word;
      const ASlotName, ASlotFile: string);
    procedure Stop;
    property Applied: Integer read FApplied;
    property Connected: Boolean read FConnected;
    property LastError: string read FLastErr;
    property Host: string read FHost;
    property Port: Word read FPort;
    property SlotName: string read FSlotName;
  end;

const
  { Replikasyon kimlik dogrulama sirrinin asgari uzunlugu (karakter).
    Kisa sir HMAC'i zayiflatir; fail-closed olarak reddedilir. }
  REPL_MIN_SECRET_LEN = 16;

{ Slot icin paylasilan kimlik dogrulama sirrini ayarlar. Sirlar yalniz
  bellekte tutulur (dosyaya YAZILMAZ); her iki taraf ayni sirri kendi
  yapilandirmasindan yukler. Sir yoksa gonderici o slot icin HIC kimseyi
  kabul etmez (fail-closed). }
procedure SetReplicationAuthSecret(const ASlotName, ASecret: string);

{ SKILL23: TCP replikasyonunda TLS. Sunucu (primary) sertifika+anahtar,
  istemci (standby) CA + beklenen sunucu adi verir. TLS zorunlu
  yapildiginda (SetReplicationRequireTls(True)) eksik yapilandirma
  fail-closed reddedilir; TLS'siz protokol kabul edilmez. }
procedure SetReplicationTlsServer(const ACertFile, AKeyFile: string);
procedure SetReplicationTlsClient(const ACaFile, AHostName: string);
procedure SetReplicationRequireTls(ARequire: Boolean);

{ Slot icin ayarli sirri dondurur; yoksa bos dizgi. }
function GetReplicationAuthSecret(const ASlotName: string): string;

{ Bu DB icin TCP GONDERICI baslatir. Arsiv dizini bossa veya slot icin
  kimlik dogrulama sirri ayarli degilse False doner (fail-closed).
  AListenHost bos ise loopback'e baglanir; trust modunda (TLS yok) yalniz
  loopback adresine baglanilabilir. }
function StartTcpSender(ADb: TVDb; APort: Word; const ASlotName: string;
  out AErr: string; const AListenHost: string = ''): Boolean;

{ Bu DB'yi (standby) TCP ALICIYA devreder. Zaten aktifse False. Alici,
  yerel yapilandirmadaki sirla gondericiye kimlik kanitlar. }
function StartTcpReceiver(ADb: TVDb; const AHost: string; APort: Word;
  const ASlotName: string; out AErr: string): Boolean;

{ Bu DB'ye bagli TCP gonderici/aliciyi durdurur ve kaydi siler.
  Aktif kayit yoksa False. }
function StopTcpForDb(ADb: TVDb): Boolean;

{ DB bir TCP alicisinin elinde mi (akista mi)? }
function IsStreamingDb(ADb: TVDb): Boolean;

{ SHOW REPLICATION STATUS icin bu DB'nin TCP durumu. Kayit yoksa
  False; varsa rol, slot ve bilgi dizgisi dolar. }
function TcpReplStatus(ADb: TVDb; out AIsPrimary: Boolean;
  out ASlot, AInfo: string): Boolean;

{ Bu DB'ye bagli herhangi bir TCP gonderici/alici aktif mi? }
function TcpActiveForDb(ADb: TVDb): Boolean;

{ Test/izleme yardimcisi: bu DB'nin TCP alicisi su ana dek kac segment
  uyguladi? Alici kayitli degilse -1. }
function TcpRecvApplied(ADb: TVDb): Integer;

{ Tanimlama yardimcisi: bu DB'nin gonderici/alicisi bir hata ile
  durum bildirdiyse mesaji (yoksa ''). }
function TcpLastError(ADb: TVDb): string;

implementation

var
  GDataDir: string;      // slot dosyasi icin
  GSlots: TReplSlotArray;
  GSlotsLoaded: Boolean;

function SlotFilePath: string;
begin
  if GDataDir = '' then
    Result := '.replslots'
  else
    Result := IncludeTrailingPathDelimiter(GDataDir) + '.replslots';
end;

procedure InternLoadSlots;
var
  f: TextFile;
  line: string;
  parts: TStringList;
  n: Integer;
begin
  SetLength(GSlots, 0);
  if not FileExists(SlotFilePath) then Exit;
  AssignFile(f, SlotFilePath);
  Reset(f);
  try
    while not Eof(f) do
    begin
      Readln(f, line);
      if Trim(line) = '' then Continue;
      parts := TStringList.Create;
      try
        parts.Delimiter := '|';
        parts.DelimitedText := line;
        if parts.Count >= 4 then
        begin
          n := Length(GSlots);
          SetLength(GSlots, n + 1);
          GSlots[n].SlotName := parts[0];
          GSlots[n].RestartLSN := StrToInt64Def(parts[1], 0);
          GSlots[n].ConfirmedLSN := StrToInt64Def(parts[2], 0);
          GSlots[n].Active := StrToIntDef(parts[3], 0) <> 0;
        end;
      finally
        parts.Free;
      end;
    end;
  finally
    CloseFile(f);
  end;
end;

procedure EnsureSlotsLoaded;
begin
  if not GSlotsLoaded then
  begin
    InternLoadSlots;
    GSlotsLoaded := True;
  end;
end;

procedure LoadReplicationSlots;
begin
  InternLoadSlots;
  GSlotsLoaded := True;
end;

procedure SaveReplicationSlots;
var
  f: TextFile;
  i: Integer;
begin
  AssignFile(f, SlotFilePath);
  Rewrite(f);
  try
    for i := 0 to High(GSlots) do
      Writeln(f, Format('%s|%d|%d|%d',
        [GSlots[i].SlotName, GSlots[i].RestartLSN, GSlots[i].ConfirmedLSN,
         Ord(GSlots[i].Active)]));
  finally
    CloseFile(f);
  end;
end;

function GetReplicationSlots: TReplSlotArray;
begin
  EnsureSlotsLoaded;
  Result := GSlots;
end;

function FindReplicationSlot(const SlotName: string; out Slot: TReplSlot): Boolean;
var
  i: Integer;
begin
  EnsureSlotsLoaded;
  Result := False;
  Slot.SlotName := '';
  Slot.RestartLSN := 0;
  Slot.ConfirmedLSN := 0;
  Slot.Active := False;
  for i := 0 to High(GSlots) do
    if SameText(GSlots[i].SlotName, SlotName) then
    begin
      Slot := GSlots[i];
      Exit(True);
    end;
end;

function UpdateReplicationSlot(const Slot: TReplSlot): Boolean;
var
  i, n: Integer;
  found: Boolean;
begin
  EnsureSlotsLoaded;
  found := False;
  for i := 0 to High(GSlots) do
    if SameText(GSlots[i].SlotName, Slot.SlotName) then
    begin
      GSlots[i] := Slot;
      found := True;
      Break;
    end;
  if not found then
  begin
    n := Length(GSlots);
    SetLength(GSlots, n + 1);
    GSlots[n] := Slot;
  end;
  SaveReplicationSlots;
  Result := True;
end;

function CreateReplicationSlot(const SlotName: string): Boolean;
var
  sl: TReplSlot;
begin
  Result := False;
  if SlotName = '' then Exit;
  if FindReplicationSlot(SlotName, sl) then
  begin
    Result := True; // zaten var
    Exit;
  end;
  sl.SlotName := SlotName;
  sl.RestartLSN := 0;
  sl.ConfirmedLSN := 0;
  sl.Active := False;
  Result := UpdateReplicationSlot(sl);
end;

function DropReplicationSlot(const SlotName: string): Boolean;
var
  i, n: Integer;
begin
  EnsureSlotsLoaded;
  n := 0;
  for i := 0 to High(GSlots) do
    if not SameText(GSlots[i].SlotName, SlotName) then
    begin
      GSlots[n] := GSlots[i];
      Inc(n);
    end;
  SetLength(GSlots, n);
  SaveReplicationSlots;
  Result := True;
end;

function StartReplicationPrimary(const SlotName, DestDir: string): Boolean;
var
  sl: TReplSlot;
begin
  Result := False;
  if GReplicationState.Role <> rrNone then Exit;
  GReplicationState.Role := rrPrimary;
  GReplicationState.SlotName := SlotName;
  GReplicationState.PrimaryConnInfo := DestDir;
  GReplicationState.LastLSN := 0;
  GReplicationState.ShippedCount := 0;
  GReplicationState.AppliedCount := 0;
  GReplicationState.IsRunning := True;

  if FindReplicationSlot(SlotName, sl) then
    sl.Active := True
  else
  begin
    sl.SlotName := SlotName;
    sl.RestartLSN := 0;
    sl.ConfirmedLSN := 0;
    sl.Active := True;
  end;
  UpdateReplicationSlot(sl);
  Result := True;
end;

function StartReplicationStandby(const ConnInfo, SlotName: string): Boolean;
var
  sl: TReplSlot;
begin
  Result := False;
  if GReplicationState.Role <> rrNone then Exit;
  GReplicationState.Role := rrStandby;
  GReplicationState.PrimaryConnInfo := ConnInfo;
  GReplicationState.SlotName := SlotName;
  GReplicationState.LastLSN := 0;
  GReplicationState.ShippedCount := 0;
  GReplicationState.AppliedCount := 0;
  GReplicationState.IsRunning := True;

  if FindReplicationSlot(SlotName, sl) then
    sl.Active := True
  else
  begin
    sl.SlotName := SlotName;
    sl.RestartLSN := 0;
    sl.ConfirmedLSN := 0;
    sl.Active := True;
  end;
  UpdateReplicationSlot(sl);
  Result := True;
end;

function StopReplication: Boolean;
var
  sl: TReplSlot;
begin
  if (GReplicationState.SlotName <> '') and
     FindReplicationSlot(GReplicationState.SlotName, sl) then
  begin
    sl.Active := False;
    UpdateReplicationSlot(sl);
  end;
  GReplicationState.IsRunning := False;
  GReplicationState.Role := rrNone;
  GReplicationState.PrimaryConnInfo := '';
  GReplicationState.SlotName := '';
  Result := True;
end;

function GetReplicationStatus(out State: TReplicationState): Boolean;
begin
  State := GReplicationState;
  Result := True;
end;

procedure SetReplicationDataDir(const ADir: string);
begin
  if ADir <> GDataDir then
  begin
    GDataDir := ADir;
    GSlotsLoaded := False;
  end;
end;

function GetReplicationDataDir: string;
begin
  Result := GDataDir;
end;

{ P-185: agdan gelen segment dosya adi dogrulamasi (alici taraf). Kotu
  niyetli gonderici '..\\..' ya da cihaz adiyla inbox disina yazdirilabilirdi.
  Yalniz kisa, ayiracsiz, beyaz-liste adlar. }
function SafeWalSegName(const nm: string): Boolean;
var
  i: Integer;
  c: Char;
begin
  Result := (Length(nm) >= 1) and (Length(nm) <= 64);
  if not Result then Exit;
  if (nm = '.') or (nm = '..') then Exit(False);
  for i := 1 to Length(nm) do
  begin
    c := nm[i];
    if not (c in ['A'..'Z', 'a'..'z', '0'..'9', '_', '.', '-']) then
      Exit(False);
  end;
end;

function SegmentNoOfFile(const AFileName: string): Int64;
var
  b: string;
  p, q: Integer;
begin
  Result := 0;
  b := ChangeFileExt(ExtractFileName(AFileName), '');
  p := LastDelimiter('_', b);
  if p <= 0 then Exit;
  q := Length(b) - p;
  if q <= 0 then Exit;
  Result := StrToInt64Def(Copy(b, p + 1, q), 0);
end;

function ArchiveSegmentFiles(const ADir: string): TStrArray;
var
  sr: TSearchRec;
  lst: array of string;
  nos: array of Int64;
  i, j, n: Integer;
  tmp: string;
begin
  Result := nil;
  SetLength(Result, 0);
  if (ADir = '') or (not DirectoryExists(ADir)) then Exit;
  SetLength(lst, 0);
  SetLength(nos, 0);
  if FindFirst(IncludeTrailingPathDelimiter(ADir) + '*.wal',
    faAnyFile or faHidden or faSysFile, sr) = 0 then
  try
    repeat
      if (sr.Attr and faDirectory) <> 0 then Continue;
      n := SegmentNoOfFile(sr.Name);
      if n <= 0 then Continue;
      SetLength(lst, Length(lst) + 1);
      SetLength(nos, Length(nos) + 1);
      lst[High(lst)] := sr.Name;
      nos[High(nos)] := n;
    until FindNext(sr) <> 0;
  finally
    FindClose(sr);
  end;
  // Basit insertion sort (segment sayisi kucuk)
  for i := 1 to High(nos) do
  begin
    for j := i downto 1 do
    begin
      if nos[j] < nos[j - 1] then
      begin
        n := nos[j]; nos[j] := nos[j - 1]; nos[j - 1] := n;
        tmp := lst[j]; lst[j] := lst[j - 1]; lst[j - 1] := tmp;
      end
      else Break;
    end;
  end;
  SetLength(Result, Length(lst));
  for i := 0 to High(lst) do
    Result[i] := IncludeTrailingPathDelimiter(ADir) + lst[i];
end;

function CopyFileNoAhk(const ASrc, ADst: string): Boolean;
var
  fs, fd: TFileStream;
  buf: array[0..65535] of Byte;
  r: Integer;
begin
  Result := False;
  if not FileExists(ASrc) then Exit;
  fs := TFileStream.Create(ASrc, fmOpenRead or fmShareDenyNone);
  try
    fd := TFileStream.Create(ADst, fmCreate);
    try
      repeat
        r := fs.Read(buf, SizeOf(buf));
        if r > 0 then fd.WriteBuffer(buf, r);
      until r <= 0;
      Result := True;
    finally
      fd.Free;
    end;
  finally
    fs.Free;
  end;
end;

function WalShipOnce(const ArchiveDir, DestDir, SlotName: string;
  out Shipped: Integer): Boolean;
var
  files: TStrArray;
  i: Integer;
  sl: TReplSlot;
  base, dst: string;
  n: Int64;
begin
  Result := False;
  Shipped := 0;
  if (ArchiveDir = '') or (DestDir = '') then Exit;
  if not DirectoryExists(DestDir) then
    if not ForceDirectories(DestDir) then Exit;

  if not FindReplicationSlot(SlotName, sl) then
  begin
    sl.SlotName := SlotName;
    sl.RestartLSN := 0;
    sl.ConfirmedLSN := 0;
    sl.Active := True;
  end;

  files := ArchiveSegmentFiles(ArchiveDir);
  for i := 0 to High(files) do
  begin
    n := SegmentNoOfFile(files[i]);
    if n <= sl.RestartLSN then Continue; // zaten gonderildi
    base := ExtractFileName(files[i]);
    dst := IncludeTrailingPathDelimiter(DestDir) + base;
    if CopyFileNoAhk(files[i], dst) then
    begin
      Inc(Shipped);
      if n > sl.RestartLSN then sl.RestartLSN := n;
    end;
  end;
  UpdateReplicationSlot(sl);
  GReplicationState.LastLSN := sl.RestartLSN;
  GReplicationState.ShippedCount := GReplicationState.ShippedCount + Shipped;
  Result := True;
end;

function WalApplyOnce(ADb: TVDb; const SrcDir, SlotName: string;
  out Applied: Integer): Boolean;
var
  files: TStrArray;
  i: Integer;
  sl: TReplSlot;
  n: Int64;
begin
  Result := False;
  Applied := 0;
  if ADb = nil then Exit;
  if (SrcDir = '') or (not DirectoryExists(SrcDir)) then Exit;

  if not FindReplicationSlot(SlotName, sl) then
  begin
    sl.SlotName := SlotName;
    sl.RestartLSN := 0;
    sl.ConfirmedLSN := 0;
    sl.Active := True;
  end;

  files := ArchiveSegmentFiles(SrcDir);
  for i := 0 to High(files) do
  begin
    n := SegmentNoOfFile(files[i]);
    if n <= sl.ConfirmedLSN then Continue; // zaten uygulandi
    ADb.ApplyWalSegmentFile(files[i]);
    Inc(Applied);
    if n > sl.ConfirmedLSN then sl.ConfirmedLSN := n;
  end;
  UpdateReplicationSlot(sl);
  GReplicationState.LastLSN := sl.ConfirmedLSN;
  GReplicationState.AppliedCount := GReplicationState.AppliedCount + Applied;
  Result := True;
end;

function PumpReplication(ADb: TVDb; const ShipDir: string;
  out Count: Integer; out Msg: string): Boolean;
var
  n: Integer;
  arch: string;
begin
  Result := False;
  Count := 0;
  Msg := '';
  case GReplicationState.Role of
    rrPrimary:
      begin
        if ADb = nil then Exit;
        arch := ADb.GetArchiveDir;
        if arch = '' then
        begin
          Msg := 'PUMP: primary arsiv dizini ayarli degil (ARCHIVE WAL SET gerekli)';
          Exit;
        end;
        Result := WalShipOnce(arch, ShipDir, GReplicationState.SlotName, n);
        Count := n;
        Msg := Format('PRIMARY shipped=%d slot=%s -> %s',
          [n, GReplicationState.SlotName, ShipDir]);
      end;
    rrStandby:
      begin
        if ADb = nil then Exit;
        Result := WalApplyOnce(ADb, GReplicationState.PrimaryConnInfo,
          GReplicationState.SlotName, n);
        Count := n;
        Msg := Format('STANDBY applied=%d slot=%s <- %s',
          [n, GReplicationState.SlotName, GReplicationState.PrimaryConnInfo]);
      end;
  else
    Msg := 'PUMP: replikasyon aktif degil (START REPLICATION gerekli)';
  end;
end;

{ ============== R-17 FULL: TCP AKIS IMPLEMENTASYONU ============== }

const
  NETR_MAGIC: array[0..3] of Byte = ($56, $44, $42, $52); // "VDBR"
  { Kimlik dogrulamali protokol surumu. v1 (kimlik dogrulamasiz)
    SUREC SONUNDA KALDIRILDI: gonderici v1 istegini NETR_STATUS_BADAUTH
    ile reddeder, boylece istemci sessiz EOF yerine acik hata alir. }
  NETR_PROTO = 2;
  NETR_PROTO_LEGACY = 1;   // eski, kimlik dogrulamasiz surum (reddedilir)
  NETR_CHALLENGE_LEN = 32; // HMAC challenge uzunlugu (bayt)
  NETR_MSG_SEGMENT = 1;   // gonderici -> alici: segment verisi
  NETR_MSG_HEARTBEAT = 2; // gonderici -> alici: bosluk sinyali
  NETR_MSG_END = 3;       // gonderici -> alici: nazik kapanis
  NETR_ACK = 1;           // alici -> gonderici: segment uygulandi
  NETR_STATUS_OK = 0;
  NETR_STATUS_BADSLOT = 1;
  NETR_STATUS_BADAUTH = 2; // kimlik dogrulama yok/basarisiz/sir ayarsiz

{ ---- replikasyon kimlik dogrulama sirlari (yalniz bellek) ---- }

type
  TReplSecret = record
    SlotName: string;
    Secret: string;
  end;

var
  GSecrets: array of TReplSecret;

procedure SetReplicationAuthSecret(const ASlotName, ASecret: string);
var
  i: Integer;
begin
  if Trim(ASlotName) = '' then
    raise Exception.Create('replikasyon sirri: slot adi bos olamaz');
  if Length(ASecret) < REPL_MIN_SECRET_LEN then
    raise Exception.CreateFmt(
      'replikasyon sirri cok kisa: en az %d karakter gerekir',
      [REPL_MIN_SECRET_LEN]);
  for i := 0 to High(GSecrets) do
    if SameText(GSecrets[i].SlotName, ASlotName) then
    begin
      GSecrets[i].Secret := ASecret;
      Exit;
    end;
  SetLength(GSecrets, Length(GSecrets) + 1);
  GSecrets[High(GSecrets)].SlotName := ASlotName;
  GSecrets[High(GSecrets)].Secret := ASecret;
end;

function GetReplicationAuthSecret(const ASlotName: string): string;
var
  i: Integer;
begin
  Result := '';
  for i := 0 to High(GSecrets) do
    if SameText(GSecrets[i].SlotName, ASlotName) then
      Exit(GSecrets[i].Secret);
end;

{ ---- SKILL23: replikasyon TLS yapilandirmasi ve G/C sarmalayicisi ---- }

var
  GReplTlsRequired: Boolean = False;
  GReplTlsServerCert: string = '';
  GReplTlsServerKey: string = '';
  GReplTlsClientCa: string = '';
  GReplTlsClientHost: string = '';

procedure SetReplicationTlsServer(const ACertFile, AKeyFile: string);
begin
  GReplTlsServerCert := ACertFile;
  GReplTlsServerKey := AKeyFile;
end;

procedure SetReplicationTlsClient(const ACaFile, AHostName: string);
begin
  GReplTlsClientCa := ACaFile;
  GReplTlsClientHost := AHostName;
end;

procedure SetReplicationRequireTls(ARequire: Boolean);
begin
  GReplTlsRequired := ARequire;
end;

type
  { Duz TCP ya da TLS oturumu uzerinden ayni protokol G/C'si. }
  TReplIo = class
  private
    FSock: TVdbSocket;
    FSess: TVdbTlsSession;
  public
    constructor Create(ASock: TVdbSocket; ASess: TVdbTlsSession);
    function SendAll(const ABuf; ALen: Integer): Boolean;
    function RecvAll(var ABuf; ALen: Integer): Boolean;
    function SendU8(AV: Byte): Boolean;
    function RecvU8(out AV: Byte): Boolean;
    function SendU32(AV: Cardinal): Boolean;
    function RecvU32(out AV: Cardinal): Boolean;
    function SendU64(AV: UInt64): Boolean;
    function RecvU64(out AV: UInt64): Boolean;
    function SendStr(const S: string): Boolean;
    function RecvStr(out S: string): Boolean;
  end;

constructor TReplIo.Create(ASock: TVdbSocket; ASess: TVdbTlsSession);
begin
  inherited Create;
  FSock := ASock;
  FSess := ASess;
end;

function TReplIo.SendAll(const ABuf; ALen: Integer): Boolean;
var
  sent, n: Integer;
  p: PByte;
begin
  if ALen <= 0 then Exit(True);
  if FSess = nil then Exit(VdbSendAll(FSock, ABuf, ALen));
  p := @ABuf;
  sent := 0;
  while sent < ALen do
  begin
    n := FSess.Write(p + sent, ALen - sent);
    if n <= 0 then Exit(False);
    Inc(sent, n);
  end;
  Result := True;
end;

function TReplIo.RecvAll(var ABuf; ALen: Integer): Boolean;
var
  got, n: Integer;
  p: PByte;
begin
  if ALen <= 0 then Exit(True);
  if FSess = nil then Exit(VdbRecvAll(FSock, ABuf, ALen));
  p := @ABuf;
  got := 0;
  while got < ALen do
  begin
    n := FSess.Read(p + got, ALen - got);
    if n <= 0 then Exit(False);
    Inc(got, n);
  end;
  Result := True;
end;

function TReplIo.SendU8(AV: Byte): Boolean;
begin
  Result := SendAll(AV, 1);
end;

function TReplIo.RecvU8(out AV: Byte): Boolean;
begin
  Result := RecvAll(AV, 1);
end;

function TReplIo.SendU32(AV: Cardinal): Boolean;
var
  b: array[0..3] of Byte;
begin
  b[0] := Byte(AV and $FF);
  b[1] := Byte((AV shr 8) and $FF);
  b[2] := Byte((AV shr 16) and $FF);
  b[3] := Byte((AV shr 24) and $FF);
  Result := SendAll(b, 4);
end;

function TReplIo.RecvU32(out AV: Cardinal): Boolean;
var
  b: array[0..3] of Byte;
begin
  AV := 0;
  if not RecvAll(b, 4) then Exit(False);
  AV := Cardinal(b[0]) or (Cardinal(b[1]) shl 8) or
    (Cardinal(b[2]) shl 16) or (Cardinal(b[3]) shl 24);
  Result := True;
end;

function TReplIo.SendU64(AV: UInt64): Boolean;
var
  b: array[0..7] of Byte;
  i: Integer;
begin
  for i := 0 to 7 do
    b[i] := Byte((AV shr (8 * i)) and $FF);
  Result := SendAll(b, 8);
end;

function TReplIo.RecvU64(out AV: UInt64): Boolean;
var
  b: array[0..7] of Byte;
  i: Integer;
begin
  AV := 0;
  if not RecvAll(b, 8) then Exit(False);
  for i := 0 to 7 do
    AV := AV or (UInt64(b[i]) shl (8 * i));
  Result := True;
end;

function TReplIo.SendStr(const S: string): Boolean;
var
  n: Cardinal;
begin
  n := Cardinal(Length(S));
  if not SendU32(n) then Exit(False);
  if n = 0 then Exit(True);
  Result := SendAll(Pointer(S)^, Integer(n));
end;

function TReplIo.RecvStr(out S: string): Boolean;
var
  n: Cardinal;
begin
  S := '';
  if not RecvU32(n) then Exit(False);
  if n > VDBS_MAX_RECV_STR then Exit(False);
  if n = 0 then Exit(True);
  SetLength(S, Integer(n));
  Result := RecvAll(Pointer(S)^, Integer(n));
  if not Result then S := '';
end;

function ReplStrToBytes(const S: string): TBytes;
var
  i: Integer;
begin
  SetLength(Result, Length(S));
  for i := 1 to Length(S) do
    Result[i - 1] := Ord(S[i]);
end;

{ Sabit zamanli karsilastirma: uzunluk disinda hicbir bilgi sizdirmaz. }
function ReplConstTimeEq(const A, B: TBytes): Boolean;
var
  i, n, d: Integer;
begin
  n := Length(A);
  if Length(B) > n then n := Length(B);
  d := 0;
  for i := 0 to n - 1 do
  begin
    if (i < Length(A)) and (i < Length(B)) then
      d := d or (A[i] xor B[i])
    else
      d := d or 1;
  end;
  Result := d = 0;
end;

{ HMAC-SHA256(secret, challenge || slotName) }
function ReplAuthMac(const ASecret: string; const AChallenge: TBytes;
  const ASlotName: string): TBytes;
var
  data, s: TBytes;
  i, off: Integer;
begin
  SetLength(data, Length(AChallenge) + Length(ASlotName));
  off := 0;
  for i := 0 to High(AChallenge) do
  begin
    data[off] := AChallenge[i];
    Inc(off);
  end;
  s := ReplStrToBytes(ASlotName);
  for i := 0 to High(s) do
  begin
    data[off] := s[i];
    Inc(off);
  end;
  Result := VDbHmacSha256(ReplStrToBytes(ASecret), data);
end;

{ Kriptografik kaynaktan challenge. Uretilemezse el sikismasi reddedilir:
  tahmin edilebilir challenge tekrar oynatma saldirisina acik olurdu. }
function ReplNewChallenge(out AChallenge: TBytes; out AErr: string): Boolean;
begin
  AErr := '';
  SetLength(AChallenge, NETR_CHALLENGE_LEN);
  Result := VDbCryptRandom(AChallenge, NETR_CHALLENGE_LEN);
  if not Result then
    AErr := 'kriptografik rastgele uretilemedi (challenge)';
end;

{ Thread'lerin GLOBAL slot durumunu kullanmamasi icin: belirli bir slot
  DOSYASINDA arama/guncelleme (dosya tabanli, onbelleksiz). }
function SlotFileFind(const AFile, AName: string; out Slot: TReplSlot): Boolean;
var
  f: TextFile;
  line, nm: string;
  parts: TStringList;
  p: Integer;
begin
  Result := False;
  Slot.SlotName := '';
  Slot.RestartLSN := 0;
  Slot.ConfirmedLSN := 0;
  Slot.Active := False;
  if not FileExists(AFile) then Exit;
  AssignFile(f, AFile);
  try
    Reset(f);
  except
    Exit;
  end;
  try
    while not Eof(f) do
    begin
      Readln(f, line);
      p := Pos('|', line);
      if p <= 1 then Continue;
      nm := Copy(line, 1, p - 1);
      if not SameText(nm, AName) then Continue;
      parts := TStringList.Create;
      try
        parts.Delimiter := '|';
        parts.DelimitedText := line;
        if parts.Count >= 4 then
        begin
          Slot.SlotName := parts[0];
          Slot.RestartLSN := StrToInt64Def(parts[1], 0);
          Slot.ConfirmedLSN := StrToInt64Def(parts[2], 0);
          Slot.Active := StrToIntDef(parts[3], 0) <> 0;
          Result := True;
          Exit;
        end;
      finally
        parts.Free;
      end;
    end;
  finally
    CloseFile(f);
  end;
end;

procedure SlotFileUpdate(const AFile: string; const Slot: TReplSlot);
var
  lines: TStringList;
  i: Integer;
  found: Boolean;
  s: string;
begin
  lines := TStringList.Create;
  try
    if FileExists(AFile) then lines.LoadFromFile(AFile);
    found := False;
    for i := 0 to lines.Count - 1 do
    begin
      s := lines[i];
      if SameText(Copy(s, 1, Pos('|', s) - 1), Slot.SlotName) then
      begin
        lines[i] := Format('%s|%d|%d|%d', [Slot.SlotName, Slot.RestartLSN,
          Slot.ConfirmedLSN, Ord(Slot.Active)]);
        found := True;
        Break;
      end;
    end;
    if not found then
      lines.Add(Format('%s|%d|%d|%d', [Slot.SlotName, Slot.RestartLSN,
        Slot.ConfirmedLSN, Ord(Slot.Active)]));
    lines.SaveToFile(AFile);
  finally
    lines.Free;
  end;
end;

{ ---- TVdbWalSenderThread ---- }

constructor TVdbWalSenderThread.Create(APort: Word; const AArchiveDir,
  ASlotName, ASlotFile: string; const AListenHost: string = '');
begin
  FPort := APort;
  FArchiveDir := AArchiveDir;
  FSlotName := ASlotName;
  FSlotFile := ASlotFile;
  FListenHost := AListenHost;
  FListen := VDB_SOCK_INVALID;
  FClient := VDB_SOCK_INVALID;
  FAccepted := 0;
  FSent := 0;
  FLastErr := '';
  FRequireTls := GReplTlsRequired;
  FTlsCert := GReplTlsServerCert;
  FTlsKey := GReplTlsServerKey;
  FTlsCtx := nil;
  FreeOnTerminate := False;
  inherited Create(False);
end;

procedure TVdbWalSenderThread.Stop;
var
  l, c: TVdbSocket;
begin
  Terminate;
  l := FListen;
  FListen := VDB_SOCK_INVALID;
  { Unix: close() tek basina engellenmis accept()'i UYANDIRMAZ; soket
    kapanana kadar accept blokta kalir (sqltest'te STOP REPLICATION'in
    sonsuz beklemesinin nedeni). Once shutdown ile uyandir, sonra kapat.
    Windows'ta dinleme soketinde shutdown tanimli degildir (hata doner),
    accept'i kapatma uyandirir; iki cagri da zararsizdir. }
  VdbSockShutdown(l);
  VdbSockClose(l);
  { Aktif baglanti (ACK bekleme) shutdown ile uyandirilir; kapanisini
    Execute yapar. }
  c := FClient;
  VdbSockShutdown(c);
end;

function TVdbWalSenderThread.ListenReady: Boolean;
begin
  Result := FListen <> VDB_SOCK_INVALID;
end;

function TVdbWalSenderThread.ServeClient(ASock: TVdbSocket): Boolean;
var
  magic: array[0..3] of Byte;
  proto, crc, dataLen: Cardinal;
  slotName, nm, secret, aerr: string;
  slot: TReplSlot;
  files: TStrArray;
  i: Integer;
  n: Int64;
  ackLsn: UInt64;
  ack: Byte;
  fs: TFileStream;
  data: array of Byte;
  challenge, mac, expected: TBytes;
  sentAny: Boolean;
  io: TReplIo;
  sess: TVdbTlsSession;
  tlsErr: string;
begin
  Result := False;
  sess := nil;
  { SKILL23: TLS zorunluysa protokol el sikismasindan ONCE TLS el sikismasi. }
  if FRequireTls then
  begin
    if FTlsCtx = nil then
    begin
      FLastErr := 'TLS: sunucu baglami yok';
      Exit;
    end;
    if not FTlsCtx.Accept(ASock, sess, tlsErr, GetTickCount64 + 5000) then
    begin
      FLastErr := 'TLS el sikismasi basarisiz: ' + tlsErr;
      Exit;
    end;
  end;
  io := TReplIo.Create(ASock, sess);
  try
  { ---- el sikisma: alici -> gonderici ---- }
  if not io.RecvAll( magic, 4) then Exit;
  if (magic[0] <> NETR_MAGIC[0]) or (magic[1] <> NETR_MAGIC[1]) or
     (magic[2] <> NETR_MAGIC[2]) or (magic[3] <> NETR_MAGIC[3]) then
  begin
    FLastErr := 'TCP el sikisma: bozuk magic';
    Exit;
  end;
  if not io.RecvU32( proto) then Exit;
  if not io.RecvStr( slotName) then Exit;
  if not SameText(slotName, FSlotName) then
  begin
    { Bilinmeyen slot: reddet ve kapat. }
    io.SendAll( NETR_MAGIC, 4);
    io.SendU32( NETR_PROTO);
    io.SendU32( NETR_STATUS_BADSLOT);
    FLastErr := 'TCP: bilinmeyen slot "' + slotName + '"';
    Exit;
  end;
  { Eski (kimlik dogrulamasiz) protokol REDDEDILIR. Yanit yine de
    gonderilir ki istemci "baglanti koptu" yerine "kimlik dogrulama yok"
    sebebini gorsun. }
  if proto <> NETR_PROTO then
  begin
    io.SendAll( NETR_MAGIC, 4);
    io.SendU32( NETR_PROTO);
    io.SendU32( NETR_STATUS_BADAUTH);
    FLastErr := 'TCP el sikisma: desteklenmeyen protokol surumu ' +
      IntToStr(proto) + ' (kimlik dogrulamali protokol: ' +
      IntToStr(NETR_PROTO) + ')';
    Exit;
  end;
  { ---- kimlik dogrulama: challenge/response (HMAC-SHA256) ---- }
  secret := GetReplicationAuthSecret(FSlotName);
  if secret = '' then
  begin
    io.SendAll( NETR_MAGIC, 4);
    io.SendU32( NETR_PROTO);
    io.SendU32( NETR_STATUS_BADAUTH);
    FLastErr := 'TCP: slot "' + FSlotName +
      '" icin kimlik dogrulama sirri ayarli degil (fail-closed)';
    Exit;
  end;
  if not ReplNewChallenge(challenge, aerr) then
  begin
    io.SendAll( NETR_MAGIC, 4);
    io.SendU32( NETR_PROTO);
    io.SendU32( NETR_STATUS_BADAUTH);
    FLastErr := aerr;
    Exit;
  end;
  if not io.SendAll( challenge[0], Length(challenge)) then Exit;
  SetLength(mac, Length(challenge));
  if not io.RecvAll( mac[0], Length(mac)) then Exit;
  expected := ReplAuthMac(secret, challenge, FSlotName);
  if (not ReplConstTimeEq(mac, expected)) then
  begin
    io.SendAll( NETR_MAGIC, 4);
    io.SendU32( NETR_PROTO);
    io.SendU32( NETR_STATUS_BADAUTH);
    FLastErr := 'TCP: kimlik dogrulama basarisiz (slot "' + FSlotName + '")';
    Exit;
  end;
  if not SlotFileFind(FSlotFile, FSlotName, slot) then
  begin
    slot.SlotName := FSlotName;
    slot.RestartLSN := 0;
    slot.ConfirmedLSN := 0;
    slot.Active := False;
  end;
  slot.Active := True;
  SlotFileUpdate(FSlotFile, slot);
  { ---- el sikisma yanidi: gonderici -> alici ---- }
  if not io.SendAll( NETR_MAGIC, 4) then Exit;
  if not io.SendU32( NETR_PROTO) then Exit;
  if not io.SendU32( NETR_STATUS_OK) then Exit;

  { ---- akis dongusu ---- }
  while not Terminated do
  begin
    files := ArchiveSegmentFiles(FArchiveDir);
    sentAny := False;
    for i := 0 to High(files) do
    begin
      if Terminated then Break;
      n := SegmentNoOfFile(files[i]);
      if n <= slot.RestartLSN then Continue;  // zaten gonderildi
      try
        fs := TFileStream.Create(files[i], fmOpenRead or fmShareDenyNone);
        try
          { SKILL23 §5 (32/64 denetimi): tel protokolu U32 uzunluk tasir;
            2 GB ustu segment sessizce kirpilmadan once reddedilir. }
          if (fs.Size < 0) or (fs.Size > High(Integer)) then
            raise Exception.CreateFmt('segment 2 GB sinirini asiyor (%d bayt)',
              [fs.Size]);
          SetLength(data, Integer(fs.Size));
          if fs.Size > 0 then fs.ReadBuffer(Pointer(data)^, Integer(fs.Size));
        finally
          fs.Free;
        end;
      except
        on E: Exception do
        begin
          FLastErr := 'segment okunamadi (' + files[i] + '): ' + E.Message;
          Exit;
        end;
      end;
      if Length(data) > 0 then
        crc := VDbCrc32Of(Pointer(data)^, Length(data))
      else
        crc := 0;
      nm := ExtractFileName(files[i]);
      if not io.SendU8( NETR_MSG_SEGMENT) then Exit;
      if not io.SendStr( nm) then Exit;
      if not io.SendU64( UInt64(n)) then Exit;
      if not io.SendU32( crc) then Exit;
      dataLen := Cardinal(Length(data));
      if not io.SendU32( dataLen) then Exit;
      if dataLen > 0 then
        if not io.SendAll( Pointer(data)^, Integer(dataLen)) then Exit;
      { ---- ACK bekle ---- }
      if not io.RecvU8( ack) then Exit;
      if ack <> NETR_ACK then
      begin
        FLastErr := 'TCP: beklenmeyen mesaj (ACK degil)';
        Exit;
      end;
      if not io.RecvU64( ackLsn) then Exit;
      Inc(FSent);
      sentAny := True;
      { P-185: ACK kirpma — alici en fazla yeni gonderilen segment
        numarasini bildirebilir. Buyuk/uydurma ACK RestartLSN'yi ilerletirse
        gonderilmemis segmentler bir sonraki oturumda kalici atlanir
        (replokasyon veri kaybi). }
      if ackLsn > UInt64(n) then ackLsn := UInt64(n);
      if Int64(ackLsn) > slot.RestartLSN then
        slot.RestartLSN := Int64(ackLsn);
      SlotFileUpdate(FSlotFile, slot);
    end;
    if not sentAny then
    begin
      if not io.SendU8( NETR_MSG_HEARTBEAT) then Exit;
      Sleep(100);
    end;
  end;
  { Kibarca kapan. }
  io.SendU8( NETR_MSG_END);
  Result := True;
  finally
    io.Free;
    if sess <> nil then sess.Free;
  end;
end;

{ Bu, yol haritasindaki WalSenderLoop'un KENDISIDIR: dinle + kabul et +
  akit. TVdbWalSenderThread.Execute dogrudan burayi calistirir. }
procedure TVdbWalSenderThread.Execute;
var
  client: TVdbSocket;
  host, herr: string;
begin
  { Dinleme adresi: istenen bos ise GUVENLI varsayilan loopback'tir.
    Dis arayuze acilmak ACIKCA istenmelidir; o durumda bile sirlu
    kimlik dogrulama zorunludur (StartTcpSender fail-closed). }
  host := VdbResolveListenHost(FListenHost, True, herr);
  if herr <> '' then
  begin
    FLastErr := herr;
    Exit;
  end;
  FListen := VdbTcpListen(host, FPort, 16);
  if FListen = VDB_SOCK_INVALID then
  begin
    FLastErr := 'TCP dinleme kurulamadi (' + host + ':' + IntToStr(FPort) + ')';
    Exit;
  end;
  if FRequireTls then
  begin
    try
      FTlsCtx := TVdbTlsContext.CreateServer(FTlsCert, FTlsKey);
    except
      on E: Exception do
      begin
        FLastErr := 'TLS baglami kurulamadi: ' + E.Message;
        VdbSockClose(FListen);
        FListen := VDB_SOCK_INVALID;
        Exit;
      end;
    end;
  end;
  while not Terminated do
  begin
    client := VdbTcpAccept(FListen);
    if client = VDB_SOCK_INVALID then
    begin
      if Terminated then Break;
      Sleep(50);
      Continue;
    end;
    Inc(FAccepted);
    FClient := client;
    ServeClient(client);
    FClient := VDB_SOCK_INVALID;
    VdbSockClose(client);
  end;
  { FListen'i burada da kapat: Stop zaten kapattiysa FListen gecersizdir
    ve bu cagri etkisizdir; Stop hic cagrilmadiysa (yaris yol) sizinti
    kalmaz. }
  VdbSockClose(FListen);
  FreeAndNil(FTlsCtx);
end;

{ ---- TVdbWalReceiverThread ---- }

constructor TVdbWalReceiverThread.Create(ADb: TVDb; const AHost: string;
  APort: Word; const ASlotName, ASlotFile: string);
var
  dir: string;
begin
  FDb := ADb;
  FHost := AHost;
  FPort := APort;
  FSlotName := ASlotName;
  FSlotFile := ASlotFile;
  dir := ExtractFileDir(ASlotFile);
  if dir = '' then
    FInboxDir := '.replrecv'
  else
    FInboxDir := IncludeTrailingPathDelimiter(dir) + '.replrecv';
  ForceDirectories(FInboxDir);
  FSock := VDB_SOCK_INVALID;
  FApplied := 0;
  FLastErr := '';
  FConnected := False;
  FRequireTls := GReplTlsRequired;
  FTlsCa := GReplTlsClientCa;
  FTlsHost := GReplTlsClientHost;
  if FTlsHost = '' then FTlsHost := FHost;
  FreeOnTerminate := False;
  inherited Create(False);
end;

procedure TVdbWalReceiverThread.Stop;
begin
  Terminate;
  { Engellenmis recv'i uyandir; kapanisi Execute'in finally blogu yapar. }
  VdbSockShutdown(FSock);
end;

{ Bu, yol haritasindaki WalReceiverLoop'un KENDISIDIR: baglan + el
  sikis + al/uygula. }
procedure TVdbWalReceiverThread.Execute;
var
  magic: array[0..3] of Byte;
  proto, st, crcGot, crcCalc, dataLen: Cardinal;
  msg: Byte;
  nm, tmpPath, secret: string;
  segNo: UInt64;
  slot: TReplSlot;
  data, challenge, mac: TBytes;
  fs: TFileStream;
  tryN: Integer;
  ok: Boolean;
  io: TReplIo;
  sess: TVdbTlsSession;
  ctx: TVdbTlsContext;
  tlsErr: string;
begin
  { ---- baglan (gonderici henuz hazir olmayabilir: bir sure deneme) ---- }
  FSock := VDB_SOCK_INVALID;
  for tryN := 1 to 100 do
  begin
    if Terminated then Exit;
    FSock := VdbTcpConnect(FHost, FPort);
    if FSock <> VDB_SOCK_INVALID then Break;
    Sleep(50);
  end;
  if FSock = VDB_SOCK_INVALID then
  begin
    FLastErr := 'TCP baglanilamadi: ' + FHost + ':' + IntToStr(FPort);
    Exit;
  end;
  sess := nil;
  ctx := nil;
  io := nil;
  try
    FConnected := True;
    { SKILL23: TLS zorunluysa protokol el sikismasindan once TLS istemci
      el sikismasi; eksik yapilandirma fail-closed. }
    if FRequireTls then
    begin
      if FTlsCa = '' then
      begin
        FLastErr := 'TLS: istemci CA dosyasi ayarli degil';
        Exit;
      end;
      try
        ctx := TVdbTlsContext.CreateClient(FTlsCa, FTlsHost);
      except
        on E: Exception do
        begin
          FLastErr := 'TLS baglami kurulamadi: ' + E.Message;
          Exit;
        end;
      end;
      if not ctx.Connect(FSock, sess, tlsErr, GetTickCount64 + 5000) then
      begin
        FLastErr := 'TLS el sikismasi basarisiz: ' + tlsErr;
        Exit;
      end;
    end;
    io := TReplIo.Create(FSock, sess);
    { ---- el sikisma: alici -> gonderici ---- }
    secret := GetReplicationAuthSecret(FSlotName);
    if secret = '' then
    begin
      FLastErr := 'replikasyon kimlik dogrulama sirri ayarli degil';
      Exit;
    end;
    if not io.SendAll( NETR_MAGIC, 4) then
    begin FLastErr := 'el sikisma gonderilemedi'; Exit; end;
    if not io.SendU32( NETR_PROTO) then
    begin FLastErr := 'el sikisma gonderilemedi'; Exit; end;
    if not io.SendStr( FSlotName) then
    begin FLastErr := 'el sikisma gonderilemedi'; Exit; end;
    { ---- challenge/response ---- }
    SetLength(challenge, NETR_CHALLENGE_LEN);
    if not io.RecvAll( challenge[0], NETR_CHALLENGE_LEN) then
    begin FLastErr := 'kimlik dogrulama challenge alinamadi'; Exit; end;
    mac := ReplAuthMac(secret, challenge, FSlotName);
    if not io.SendAll( mac[0], Length(mac)) then
    begin FLastErr := 'kimlik dogrulama yaniti gonderilemedi'; Exit; end;
    { ---- el sikisma yanidi ---- }
    if not io.RecvAll( magic, 4) then
    begin FLastErr := 'el sikisma yanidi alinamadi'; Exit; end;
    if (magic[0] <> NETR_MAGIC[0]) or (magic[1] <> NETR_MAGIC[1]) or
       (magic[2] <> NETR_MAGIC[2]) or (magic[3] <> NETR_MAGIC[3]) then
    begin FLastErr := 'TCP el sikisma: bozuk magic'; Exit; end;
    if not io.RecvU32( proto) then
    begin FLastErr := 'protokol surumu alinamadi'; Exit; end;
    if proto <> NETR_PROTO then
    begin FLastErr := 'desteklenmeyen protokol surumu'; Exit; end;
    if not io.RecvU32( st) then
    begin FLastErr := 'durum alinamadi'; Exit; end;
    if st = NETR_STATUS_BADAUTH then
    begin FLastErr := 'kimlik dogrulama reddedildi (sir/slot)'; Exit; end;
    if st <> NETR_STATUS_OK then
    begin FLastErr := 'slot reddedildi (bilinmeyen slot)'; Exit; end;
    if not SlotFileFind(FSlotFile, FSlotName, slot) then
    begin
      slot.SlotName := FSlotName;
      slot.RestartLSN := 0;
      slot.ConfirmedLSN := 0;
      slot.Active := False;
    end;
    slot.Active := True;
    SlotFileUpdate(FSlotFile, slot);

    { ---- akis ---- }
    while not Terminated do
    begin
      if not io.RecvU8( msg) then
      begin
        FLastErr := 'baglanti koptu';
        Break;
      end;
      case msg of
        NETR_MSG_SEGMENT:
          begin
            if not io.RecvStr( nm) then Break;
            { P-185: inbox iceri kontrolu — guvenilmez ad reddedilir. }
            if not SafeWalSegName(nm) then
            begin
              FLastErr := 'segment adi gecersiz (inbox reddi): ' + nm;
              Break;
            end;
            if not io.RecvU64( segNo) then Break;
            if not io.RecvU32( crcGot) then Break;
            if not io.RecvU32( dataLen) then Break;
            if dataLen > $40000000 then
            begin
              FLastErr := 'segment boyut siniri asildi';
              Break;
            end;
            SetLength(data, Integer(dataLen));
            if dataLen > 0 then
              if not io.RecvAll( Pointer(data)^, Integer(dataLen)) then
                Break;
            if dataLen > 0 then
              crcCalc := VDbCrc32Of(Pointer(data)^, Integer(dataLen))
            else
              crcCalc := 0;
            if crcCalc <> crcGot then
            begin
              FLastErr := 'CRC hatasi: ' + nm;
              Break;
            end;
            { Idempotans: yalnizca ConfirmedLSN'den buyuk segmentler
              uygulanir. }
            if Int64(segNo) > slot.ConfirmedLSN then
            begin
              tmpPath := IncludeTrailingPathDelimiter(FInboxDir) + nm;
              ok := False;
              try
                fs := TFileStream.Create(tmpPath, fmCreate);
                try
                  if dataLen > 0 then
                    fs.WriteBuffer(Pointer(data)^, Integer(dataLen));
                finally
                  fs.Free;
                end;
                FDb.ApplyWalSegmentFile(tmpPath);
                ok := True;
              except
                on E: Exception do
                  FLastErr := 'segment uygulama hatasi: ' + E.Message;
              end;
              if not ok then
              begin
                { P-185: basarisiz uygulamada gecici dosya inbox'ta
                  yetim kalmasin. }
                DeleteFile(tmpPath);
                Break;
              end;
              DeleteFile(tmpPath);
              Inc(FApplied);
              slot.ConfirmedLSN := Int64(segNo);
              SlotFileUpdate(FSlotFile, slot);
            end;
            { ACK (atlanan idempotent segmentler icin de olumlu yanit). }
            if not io.SendU8( NETR_ACK) then Break;
            if not io.SendU64( segNo) then Break;
          end;
        NETR_MSG_HEARTBEAT:
          ;  { bosluk sinyali: sessizce gec }
        NETR_MSG_END:
          Break;
      else
        begin
          FLastErr := 'bilinmeyen mesaj turu: ' + IntToStr(msg);
          Break;
        end;
      end;
    end;
  finally
    FConnected := False;
    io.Free;
    if sess <> nil then sess.Free;
    ctx.Free;
    VdbSockClose(FSock);
    FSock := VDB_SOCK_INVALID;
  end;
end;

{ ---- TCP kayit defteri (yalnizca ANA thread erisir) ---- }

type
  TVdbNetRepl = record
    Db: TVDb;
    Sender: TVdbWalSenderThread;
    Receiver: TVdbWalReceiverThread;
  end;

var
  GNetRepl: array of TVdbNetRepl;

function NetReplIndexOf(ADb: TVDb): Integer;
var
  i: Integer;
begin
  Result := -1;
  if ADb = nil then Exit;
  for i := 0 to High(GNetRepl) do
    if GNetRepl[i].Db = ADb then
      Exit(i);
end;

function DbSlotFile(ADb: TVDb): string;
var
  dir: string;
begin
  dir := ExtractFileDir(ADb.FilePath);
  if dir = '' then
    Result := '.replslots'
  else
    Result := IncludeTrailingPathDelimiter(dir) + '.replslots';
end;

function StartTcpSender(ADb: TVDb; APort: Word; const ASlotName: string;
  out AErr: string; const AListenHost: string = ''): Boolean;
var
  ix: Integer;
  arch: string;
  snd: TVdbWalSenderThread;
  w: Integer;
begin
  Result := False;
  AErr := '';
  if ADb = nil then
  begin
    AErr := 'motor yok';
    Exit;
  end;
  ix := NetReplIndexOf(ADb);
  if (ix >= 0) and ((GNetRepl[ix].Sender <> nil) or
    (GNetRepl[ix].Receiver <> nil)) then
  begin
    AErr := 'bu veritabaninda TCP replikasyon zaten aktif';
    Exit;
  end;
  arch := ADb.GetArchiveDir;
  if arch = '' then
  begin
    AErr := 'arsiv dizini ayarli degil (once ARCHIVE WAL SET gerekir)';
    Exit;
  end;
  { Fail-closed: sir yoksa gonderici HIC baslamaz. Sessizce kimlik
    dogrulamasiz bir dinleyici acmak, bu duzeltmenin kapatmaya calistigi
    acigi geri getirirdi. }
  if GetReplicationAuthSecret(ASlotName) = '' then
  begin
    AErr := 'replikasyon kimlik dogrulama sirri ayarli degil ' +
      '(SetReplicationAuthSecret ile slot sirri tanimlanmali)';
    Exit;
  end;
  if GReplTlsRequired and
     ((GReplTlsServerCert = '') or (GReplTlsServerKey = '')) then
  begin
    AErr := 'replikasyon TLS zorunlu ama sunucu sertifikasi/anahtari yok';
    Exit;
  end;
  if ix < 0 then
  begin
    SetLength(GNetRepl, Length(GNetRepl) + 1);
    ix := High(GNetRepl);
    GNetRepl[ix].Db := ADb;
    GNetRepl[ix].Sender := nil;
    GNetRepl[ix].Receiver := nil;
  end;
  snd := TVdbWalSenderThread.Create(APort, arch, ASlotName, DbSlotFile(ADb),
    AListenHost);
  GNetRepl[ix].Sender := snd;
  { Dinlemenin kurulmasini bekle (Execute'in ilk isi): kurulum aninda
    belli olur. Port bos degilse thread hatayla biter ve biz False
    doneriz — cagiran, akisin basladigini GUVENLE varsayabilir. }
  for w := 1 to 40 do
  begin
    if snd.ListenReady or snd.Finished then Break;
    Sleep(50);
  end;
  if (not snd.ListenReady) or snd.Finished then
  begin
    AErr := 'dinleme kurulamadi: ' + snd.LastError;
    snd.Stop;
    snd.WaitFor;
    snd.Free;
    GNetRepl[ix].Sender := nil;
    if (GNetRepl[ix].Sender = nil) and (GNetRepl[ix].Receiver = nil) then
    begin
      GNetRepl[ix] := GNetRepl[High(GNetRepl)];
      SetLength(GNetRepl, Length(GNetRepl) - 1);
    end;
    Exit;
  end;
  Result := True;
end;

function StartTcpReceiver(ADb: TVDb; const AHost: string; APort: Word;
  const ASlotName: string; out AErr: string): Boolean;
var
  ix: Integer;
begin
  Result := False;
  AErr := '';
  if ADb = nil then
  begin
    AErr := 'motor yok';
    Exit;
  end;
  ix := NetReplIndexOf(ADb);
  if (ix >= 0) and ((GNetRepl[ix].Sender <> nil) or
    (GNetRepl[ix].Receiver <> nil)) then
  begin
    AErr := 'bu veritabaninda TCP replikasyon zaten aktif';
    Exit;
  end;
  if GReplTlsRequired and (GReplTlsClientCa = '') then
  begin
    AErr := 'replikasyon TLS zorunlu ama istemci CA dosyasi yok';
    Exit;
  end;
  if ix < 0 then
  begin
    SetLength(GNetRepl, Length(GNetRepl) + 1);
    ix := High(GNetRepl);
    GNetRepl[ix].Db := ADb;
    GNetRepl[ix].Sender := nil;
    GNetRepl[ix].Receiver := nil;
  end;
  GNetRepl[ix].Receiver := TVdbWalReceiverThread.Create(ADb, AHost, APort,
    ASlotName, DbSlotFile(ADb));
  Result := True;
end;

{ Slot dosyasinda slotu pasiflestir (STOP sonrasi kalicilik). }
procedure DeactivateSlotInFile(const AFile, AName: string);
var
  sl: TReplSlot;
begin
  if SlotFileFind(AFile, AName, sl) then
  begin
    sl.Active := False;
    SlotFileUpdate(AFile, sl);
  end;
end;

function StopTcpForDb(ADb: TVDb): Boolean;
var
  ix: Integer;
  snd: TVdbWalSenderThread;
  rcv: TVdbWalReceiverThread;
  sFile, sName: string;
begin
  Result := False;
  ix := NetReplIndexOf(ADb);
  if ix < 0 then Exit;
  snd := GNetRepl[ix].Sender;
  rcv := GNetRepl[ix].Receiver;
  if snd <> nil then
  begin
    sFile := snd.FSlotFile;
    sName := snd.FSlotName;
    snd.Stop;
    snd.WaitFor;
    snd.Free;
    GNetRepl[ix].Sender := nil;
    { Slotu kalici olarak pasiflestir (dosya moduyla ayni semantik).
      Thread DURDUKTAN sonra: slot dosyasina eszamanli yazis yok. }
    DeactivateSlotInFile(sFile, sName);
  end;
  if rcv <> nil then
  begin
    sFile := rcv.FSlotFile;
    sName := rcv.FSlotName;
    rcv.Stop;
    rcv.WaitFor;
    rcv.Free;
    GNetRepl[ix].Receiver := nil;
    DeactivateSlotInFile(sFile, sName);
  end;
  GNetRepl[ix] := GNetRepl[High(GNetRepl)];
  SetLength(GNetRepl, Length(GNetRepl) - 1);
  Result := True;
end;

function IsStreamingDb(ADb: TVDb): Boolean;
var
  ix: Integer;
begin
  ix := NetReplIndexOf(ADb);
  Result := (ix >= 0) and (GNetRepl[ix].Receiver <> nil);
end;

function TcpReplStatus(ADb: TVDb; out AIsPrimary: Boolean;
  out ASlot, AInfo: string): Boolean;
var
  ix: Integer;
begin
  Result := False;
  AIsPrimary := False;
  ASlot := '';
  AInfo := '';
  ix := NetReplIndexOf(ADb);
  if ix < 0 then Exit;
  if GNetRepl[ix].Sender <> nil then
  begin
    AIsPrimary := True;
    ASlot := GNetRepl[ix].Sender.SlotName;
    AInfo := Format('tcp://*:%d (sent=%d, accepted=%d)',
      [GNetRepl[ix].Sender.Port, GNetRepl[ix].Sender.Sent,
       GNetRepl[ix].Sender.Accepted]);
    Result := True;
  end
  else if GNetRepl[ix].Receiver <> nil then
  begin
    AIsPrimary := False;
    ASlot := GNetRepl[ix].Receiver.SlotName;
    AInfo := Format('tcp://%s:%d (applied=%d, connected=%s)',
      [GNetRepl[ix].Receiver.Host, GNetRepl[ix].Receiver.Port,
       GNetRepl[ix].Receiver.Applied,
       BoolToStr(GNetRepl[ix].Receiver.Connected, True)]);
    Result := True;
  end;
end;

function TcpActiveForDb(ADb: TVDb): Boolean;
var
  ix: Integer;
begin
  ix := NetReplIndexOf(ADb);
  Result := (ix >= 0) and ((GNetRepl[ix].Sender <> nil) or
    (GNetRepl[ix].Receiver <> nil));
end;

function TcpRecvApplied(ADb: TVDb): Integer;
var
  ix: Integer;
begin
  Result := -1;
  ix := NetReplIndexOf(ADb);
  if (ix >= 0) and (GNetRepl[ix].Receiver <> nil) then
    Result := GNetRepl[ix].Receiver.Applied;
end;

function TcpLastError(ADb: TVDb): string;
var
  ix: Integer;
begin
  Result := '';
  ix := NetReplIndexOf(ADb);
  if ix < 0 then Exit;
  if GNetRepl[ix].Sender <> nil then
    Result := GNetRepl[ix].Sender.LastError
  else if GNetRepl[ix].Receiver <> nil then
    Result := GNetRepl[ix].Receiver.LastError;
end;

procedure StopAllNetRepl;
var
  i: Integer;
begin
  for i := 0 to High(GNetRepl) do
  begin
    if GNetRepl[i].Sender <> nil then
    begin
      GNetRepl[i].Sender.Stop;
      GNetRepl[i].Sender.WaitFor;
      GNetRepl[i].Sender.Free;
      GNetRepl[i].Sender := nil;
    end;
    if GNetRepl[i].Receiver <> nil then
    begin
      GNetRepl[i].Receiver.Stop;
      GNetRepl[i].Receiver.WaitFor;
      GNetRepl[i].Receiver.Free;
      GNetRepl[i].Receiver := nil;
    end;
  end;
  SetLength(GNetRepl, 0);
end;

initialization
  GReplicationState.Role := rrNone;
  GReplicationState.IsRunning := False;
  GReplicationState.PrimaryConnInfo := '';
  GReplicationState.SlotName := '';
  GReplicationState.LastLSN := 0;
  GReplicationState.ShippedCount := 0;
  GReplicationState.AppliedCount := 0;
  GDataDir := '';
  SetLength(GSlots, 0);
  GSlotsLoaded := False;

finalization
  { Guvenlik agi: test/uygulama STOP REPLICATION demeyi unuttuysa
    kalan TCP thread'lerini durdurup temizle. }
  StopAllNetRepl;
end.
