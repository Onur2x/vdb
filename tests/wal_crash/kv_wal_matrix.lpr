program kv_wal_matrix;

{ PHASE-2 kalici kapi: KV (kayit defteri) WAL - TVDb.WriteAheadWAL /
  ReplayWAL crash matrisi.

  Sayfa WAL'den FARKLI bir yol: burada kayit defteri (.wal, magic 'WALR')
  dogrudan ana dosyaya uygulanir ve basarili replay .wal'i siler.
  Skill 4.1/4.2 bozuk/kesik kuyruk, CRC, magic ve idempotentlik
  davranislarinin TEST ile kanitlanmasini ister.

  Senaryolar:
   K1  iki kayit yazilir -> sayim 2 -> replay uygular ve .wal silinir
   K2  ikinci replay idempotent (veri degismez, .wal yok)
   K3  kesik kayit (yarim kuyruk) -> onceki kayit uygulanir, sonraki atilir
   K4  CRC bozulmasi -> hicbir kayit uygulanmaz
   K5  bozuk magic -> hicbir kayit uygulanmaz
   K6  DEL kaydi deger tasiyamaz (reddedilir, .wal'da iz birakmaz)
   K7  VDB_MAX_VALUE ustu deger reddedilir
   K8  replay sonrasi kalicilik: yeniden acilista veri yerinde
   K9  WAL arsivleme sirasi / WAL-only yazimlarin arsivlenmemesi
   K10 basarisiz CommitBatch .wal'a yazdigi kayitlari geri almali
   K11 SyncWrite=False batch yerinde yazimda da ana dosyayi fsync etmeli
   K12 yeniden baslatmada WAL LSN sayaci kaldigi yerden devam etmeli
   K13 yeni .wal dosyasinin dizin girdisi de fsync edilmeli
   K14 CommitBatch eski savepoint'leri temizlemeli
   K15 paralel taramalar tablo anahtar dizinini yarista bozmamali (R-36)
   K16 basarisiz REKEY .key dosyasini eski anahtara dondurmeli
   K17 Verify commit edilmemis kuyrugu OK saymamali (R-38)
   K18 WAL damgasi gercek milisaniye olmali (R-39)

  Cikis kodu = FAIL sayisi. }

{$mode delphi}{$H+}

uses
  {$IFDEF UNIX}cthreads,{$ENDIF}
  SysUtils, Classes, SyncObjs, VDbCore, VDbSync, VDbBackendApi, VDbCrc32;

const
  { TVDbWalHead packed: Magic(4) Key(8) Flags(1) ValLen(4) Crc(4)
    LSN(8) WalStamp(8) = 37 bayt. }
  KV_HDR = 37;
  OFF_MAGIC = 0;
  OFF_VALLEN = 13;
  OFF_CRC = 17;
  { R-36: tablo anahtar dizini yaris testi icin satir sayisi. }
  K15_ROWS = 8000;
  K15_SCAN_THREADS = 3;
  K15_SCANS_PER_THREAD = 60;
  OFF_LSN = 21;
  OFF_STAMP = 29;

var
  GPass, GFail: Integer;

procedure Chk(const AName: string; ACond: Boolean; const ADetail: string);
begin
  if ACond then
  begin
    Inc(GPass);
    WriteLn('PASS ', AName);
  end
  else
  begin
    Inc(GFail);
    WriteLn('FAIL ', AName, ' - ', ADetail);
  end;
end;

function TestDir: string;
begin
  Result := IncludeTrailingPathDelimiter(ExtractFilePath(ParamStr(0))) + 'tmp';
  if not DirectoryExists(Result) then
    ForceDirectories(Result);
end;

function FreshDir(const AName: string): string;
begin
  Result := IncludeTrailingPathDelimiter(TestDir + 'kv_' + AName);
  if DirectoryExists(Result) then
  begin
    if FileExists(Result + 'veritabani.odb') then DeleteFile(Result + 'veritabani.odb');
    if FileExists(Result + 'veritabani.wal') then DeleteFile(Result + 'veritabani.wal');
  end
  else
    ForceDirectories(Result);
end;

function BytesOf(const S: string): TBytes;
var
  i: Integer;
begin
  SetLength(Result, Length(S));
  for i := 1 to Length(S) do
    Result[i - 1] := Byte(S[i]);
end;

function StrOf(const B: TBytes): string;
var
  i: Integer;
begin
  Result := '';
  for i := 0 to High(B) do
    Result := Result + Char(B[i]);
end;

procedure PatchFile(const AFile: string; AOffset: Int64;
  const ABytes: array of Byte);
var
  S: TFileStream;
begin
  S := TFileStream.Create(AFile, fmOpenReadWrite or fmShareDenyNone);
  try
    S.Position := AOffset;
    S.WriteBuffer(ABytes[0], Length(ABytes));
  finally
    S.Free;
  end;
end;

{ Bayti SABIT degerle ezmek yerine XOR'lar: hedef bayt zaten o degerdeyse
  "bozma" hicbir sey degistirmez ve kapi sessizce yanlis PASS/FAIL uretir
  (olculdu: k4_crc, CRC bayti $FF iken kayit saglam kaliyordu). }
procedure XorPatchFile(const AFile: string; AOffset: Int64; AMask: Byte);
var
  S: TFileStream;
  b: Byte;
begin
  S := TFileStream.Create(AFile, fmOpenReadWrite or fmShareDenyNone);
  try
    S.Position := AOffset;
    S.ReadBuffer(b, 1);
    b := b xor AMask;
    S.Position := AOffset;
    S.WriteBuffer(b, 1);
  finally
    S.Free;
  end;
end;

procedure ShrinkFile(const AFile: string; ANewSize: Int64);
var
  S: TFileStream;
begin
  S := TFileStream.Create(AFile, fmOpenReadWrite or fmShareDenyNone);
  try
    S.Size := ANewSize;
  finally
    S.Free;
  end;
end;

function FileSizeOf(const AFile: string): Int64;
var
  S: TFileStream;
begin
  S := TFileStream.Create(AFile, fmOpenRead or fmShareDenyNone);
  try
    Result := S.Size;
  finally
    S.Free;
  end;
end;

{ R-31: acik veritabani dosyasinin boyutu. Windows'ta TVDb ana dosyayi
  paylasima kapali tutar; ikinci tutamac acilamaz, bu yuzden dizin
  kaydindan (tutamac gerektirmeyen) boyut okunur. }
function FileSizeNoOpen(const AFile: string): Int64;
var
  sr: TSearchRec;
begin
  Result := -1;
  if FindFirst(AFile, faAnyFile, sr) = 0 then
  try
    Result := sr.Size;
  finally
    FindClose(sr);
  end;
end;

function HasKey(Db: TVDb; AKey: QWord; out AValue: string): Boolean;
var
  v: TBytes;
begin
  Result := Db.Get(AKey, v);
  if Result then
    AValue := StrOf(v)
  else
    AValue := '';
end;

{ ------------------------------ K9 yardimcilari --------------------------- }

type
  { VDbFlushDir kancasi: arsiv dizini fsync edilirken aktif .wal'in
    boyutunu okur. R-29'un sarti, arsiv segmenti kalici olmadan .wal'in
    KIRPILMAMASIDIR; eski kodda kanca aninda .wal coktan 0'di. }
  TWalProbe = class
  public
    WatchDir: string;
    WalPath: string;
    Seen: Boolean;
    SeenDir: string;
    WalSizeAtFlush: Int64;
    procedure FlushDir(const ADir: string);
  end;

procedure TWalProbe.FlushDir(const ADir: string);
begin
  if SameText(ExcludeTrailingPathDelimiter(ADir),
              ExcludeTrailingPathDelimiter(WatchDir)) then
  begin
    Seen := True;
    SeenDir := ADir;
    WalSizeAtFlush := FileSizeOf(WalPath);
  end;
end;

procedure ClearArchive(const ADir: string);
var
  sr: TSearchRec;
begin
  if not DirectoryExists(ADir) then Exit;
  if FindFirst(IncludeTrailingPathDelimiter(ADir) + '*', faAnyFile, sr) = 0 then
  try
    repeat
      if (sr.Name <> '.') and (sr.Name <> '..') then
        DeleteFile(IncludeTrailingPathDelimiter(ADir) + sr.Name);
    until FindNext(sr) <> 0;
  finally
    FindClose(sr);
  end;
  RemoveDir(ADir);
end;

{ --------------------------------- K1 ------------------------------------- }

procedure K1_WriteReplayDurability;
var
  dir, wp, v: string;
  Db: TVDb;
  pre: TBytes;
begin
  dir := FreshDir('k1');
  Db := TVDb.Create;
  try
    Db.Open(dir);
    Chk('k1/write1', Db.WriteAheadWAL(1, BytesOf('alpha')), 'yazma basarisiz');
    Chk('k1/write2', Db.WriteAheadWAL(2, BytesOf('beta')), 'yazma basarisiz');
    wp := Db.WalPath;
    Chk('k1/count', Db.WalRecordCount = 2,
      'WalRecordCount=' + IntToStr(Db.WalRecordCount));
    Chk('k1/has-wal', Db.HasWAL, 'HasWAL False');
    Chk('k1/not-applied-yet', not Db.Get(1, pre),
      'replay oncesi gorunur oldu');
    Chk('k1/replay', Db.ReplayWAL, 'ReplayWAL False');
    Chk('k1/wal-removed', not FileExists(wp), '.wal silinmedi');
    Chk('k1/value1', HasKey(Db, 1, v) and (v = 'alpha'), 'k1=''' + v + '''');
    Chk('k1/value2', HasKey(Db, 2, v) and (v = 'beta'), 'k2=''' + v + '''');
  finally
    Db.Free;
  end;

  { K8: kalicilik - yeniden acilis }
  Db := TVDb.Create;
  try
    Db.Open(dir);
    Chk('k8/reopen-value1', HasKey(Db, 1, v) and (v = 'alpha'),
      'reopen k1=''' + v + '''');
    Chk('k8/reopen-value2', HasKey(Db, 2, v) and (v = 'beta'),
      'reopen k2=''' + v + '''');
  finally
    Db.Free;
  end;
end;

{ --------------------------------- K2 ------------------------------------- }

procedure K2_ReplayIdempotent;
var
  dir, v: string;
  Db: TVDb;
begin
  dir := FreshDir('k2');
  Db := TVDb.Create;
  try
    Db.Open(dir);
    Db.WriteAheadWAL(10, BytesOf('x'));
    Chk('k2/replay1', Db.ReplayWAL, 'ilk replay False');
    Chk('k2/replay2', Db.ReplayWAL, 'ikinci replay False (idempotent olmali)');
    Chk('k2/value', HasKey(Db, 10, v) and (v = 'x'), 'v=''' + v + '''');
    Chk('k2/no-wal', not Db.HasWAL, '.wal geri geldi');
  finally
    Db.Free;
  end;
end;

{ --------------------------------- K3 ------------------------------------- }

procedure K3_TornRecord;
var
  dir, wp, v: string;
  Db: TVDb;
  before: Int64;
begin
  dir := FreshDir('k3');
  Db := TVDb.Create;
  try
    Db.Open(dir);
    Db.WriteAheadWAL(1, BytesOf('abc'));
    Db.WriteAheadWAL(2, BytesOf('def'));
    wp := Db.WalPath;
    before := FileSizeOf(wp);
    Chk('k3/size', before = 2 * (KV_HDR + 3),
      'boyut=' + IntToStr(before));
  finally
    Db.Free;
  end;
  { Ikinci kaydin son 10 bayti kesilir: yarim kayit. }
  ShrinkFile(wp, before - 10);

  Db := TVDb.Create;
  try
    Db.Open(dir);
    Chk('k3/replay', Db.ReplayWAL, 'ReplayWAL False');
    Chk('k3/first-applied', HasKey(Db, 1, v) and (v = 'abc'),
      'v=''' + v + '''');
    Chk('k3/second-dropped', not HasKey(Db, 2, v), 'yarim kayit uygulandi');
    Chk('k3/wal-removed', not FileExists(wp), '.wal silinmedi');
  finally
    Db.Free;
  end;
end;

{ ------------------------------ K4 / K5 ----------------------------------- }

function CorruptionCase(const AName: string; AOffset: Int64;
  const ABytes: array of Byte; AXor: Boolean = False): Boolean;
var
  dir, wp, v: string;
  Db: TVDb;
begin
  dir := FreshDir(AName);
  Db := TVDb.Create;
  try
    Db.Open(dir);
    Db.WriteAheadWAL(1, BytesOf('abc'));
    wp := Db.WalPath;
  finally
    Db.Free;
  end;
  if AXor then
    XorPatchFile(wp, AOffset, ABytes[0])
  else
    PatchFile(wp, AOffset, ABytes);

  Result := False;
  Db := TVDb.Create;
  try
    Db.Open(dir);
    Chk(AName + '/replay-returns', Db.ReplayWAL,
      'ReplayWAL False (bozuk kuyruk True donmeli)');
    Result := not HasKey(Db, 1, v);
    Chk(AName + '/not-applied', Result, 'bozuk kayit uygulandi: v=''' + v + '''');
    Chk(AName + '/wal-removed', not FileExists(wp), '.wal silinmedi');
  finally
    Db.Free;
  end;
end;

procedure K4_CrcCorruption;
var
  b: array[0..0] of Byte;
begin
  b[0] := $FF;
  CorruptionCase('k4_crc', OFF_CRC, b, True);
end;

procedure K5_BadMagic;
var
  b: array[0..3] of Byte;
begin
  b[0] := 0; b[1] := 0; b[2] := 0; b[3] := 0;
  CorruptionCase('k5_magic', OFF_MAGIC, b);
end;

{ ------------------------------ K6 / K7 ----------------------------------- }

procedure K6_DelWithValueRejected;
var
  dir: string;
  Db: TVDb;
begin
  dir := FreshDir('k6');
  Db := TVDb.Create;
  try
    Db.Open(dir);
    Chk('k6/rejected',
      not Db.WriteAheadWAL(1, BytesOf('abc'), VDB_FLAG_DEL),
      'DEL + deger kabul edildi');
    Chk('k6/no-record', Db.WalRecordCount = 0,
      'WalRecordCount=' + IntToStr(Db.WalRecordCount));
    Chk('k6/del-empty-ok', Db.WriteAheadWAL(2, nil, VDB_FLAG_DEL),
      'bos DEL reddedildi');
    Chk('k6/one-record', Db.WalRecordCount = 1,
      'WalRecordCount=' + IntToStr(Db.WalRecordCount));
  finally
    Db.Free;
  end;
end;

procedure K7_OversizedValueRejected;
var
  dir: string;
  Db: TVDb;
  big: TBytes;
begin
  dir := FreshDir('k7');
  Db := TVDb.Create;
  try
    Db.Open(dir);
    SetLength(big, VDB_MAX_VALUE + 1);
    Chk('k7/rejected', not Db.WriteAheadWAL(1, big),
      'VDB_MAX_VALUE ustu deger kabul edildi');
    Chk('k7/no-record', Db.WalRecordCount = 0,
      'WalRecordCount=' + IntToStr(Db.WalRecordCount));
  finally
    Db.Free;
  end;
end;

{ --------------------------------- K9 ------------------------------------- }

{ R-29: arsiv segmenti kalici olduktan SONRA .wal kirpilir. Kanca, arsiv
  dizini fsync edilirken .wal'in henuz kirpilmamis oldugunu olcer; eski
  sirada (kirp -> fsync) bu deger 0 cikiyordu. Ayrica fsync basarisiz
  oldugunda .wal'in korunmasi ve WAL-only yazimlarin arsivlenmemesi
  (replay icin aktif gunlukte kalmasi) dogrulanir. }
procedure K9_WalArchiveOrder;
var
  dir, arch, wp, v: string;
  Db: TVDb;
  Probe: TWalProbe;
  n: Integer;
begin
  dir := FreshDir('k9');
  arch := IncludeTrailingPathDelimiter(dir + 'archive');
  ClearArchive(arch);
  Db := TVDb.Create;
  Probe := TWalProbe.Create;
  try
    Db.Open(dir);
    Db.SetArchiveDir(arch);
    Db.SetWalSegmentMax(1);
    Db.WALEnabled := True;
    wp := Db.WalPath;
    Probe.WatchDir := arch;
    Probe.WalPath := wp;
    VdbFlushDirHook := Probe.FlushDir;

    Db.Put(1, BytesOf('alpha'));
    Chk('k9a/archive-fsync-seen', Probe.Seen,
      'arsiv dizini fsync cagrilmadi');
    Chk('k9a/wal-not-truncated-before-fsync', Probe.WalSizeAtFlush > 0,
      'arsiv fsync aninda .wal boyutu=' + IntToStr(Probe.WalSizeAtFlush));
    Chk('k9a/wal-truncated-after', FileExists(wp) and (FileSizeOf(wp) = 0),
      'boyut=' + IntToStr(FileSizeOf(wp)));
    Chk('k9a/one-segment', Length(Db.ListWalArchive) = 1,
      'segment=' + IntToStr(Length(Db.ListWalArchive)));
    Chk('k9a/value', HasKey(Db, 1, v) and (v = 'alpha'), 'v=''' + v + '''');

    { Arsiv dizini fsync'i basarisiz olursa .wal KIRPILMAMALI. }
    VdbFlushDirForceFail := True;
    Db.Put(2, BytesOf('beta'));
    Chk('k9b/value-before-rotate', HasKey(Db, 2, v) and (v = 'beta'),
      'v=''' + v + '''');
    Chk('k9b/wal-kept-on-fsync-fail', FileSizeOf(wp) > 0,
      'boyut=' + IntToStr(FileSizeOf(wp)));
    Chk('k9b/segment-created', Length(Db.ListWalArchive) = 2,
      'segment=' + IntToStr(Length(Db.ListWalArchive)));
    VdbFlushDirForceFail := False;
    n := Db.MaybeRotateWal(True);
    Chk('k9b/forced-rotate', (n > 0) and (FileSizeOf(wp) = 0),
      'seg=' + IntToStr(n) + ' boyut=' + IntToStr(FileSizeOf(wp)));
  finally
    VdbFlushDirHook := nil;
    VdbFlushDirForceFail := False;
    Probe.Free;
    Db.Free;
  end;
end;

{ Public WriteAheadWAL ana dosyaya yazmaz; .wal'i arsivlemek kaydi normal
  ReplayWAL'in goremeyecegi yere tasimak olurdu. }
procedure K9_WalOnlyDoesNotRotate;
var
  dir, arch, wp, v: string;
  Db: TVDb;
begin
  dir := FreshDir('k9c');
  arch := IncludeTrailingPathDelimiter(dir + 'archive');
  ClearArchive(arch);
  Db := TVDb.Create;
  try
    Db.Open(dir);
    Db.SetArchiveDir(arch);
    Db.SetWalSegmentMax(1);
    wp := Db.WalPath;
    Chk('k9c/write1', Db.WriteAheadWAL(1, BytesOf('one')), 'yazma basarisiz');
    Chk('k9c/write2', Db.WriteAheadWAL(2, BytesOf('two')), 'yazma basarisiz');
    Chk('k9c/no-rotate', Length(Db.ListWalArchive) = 0,
      'arsiv segmenti=' + IntToStr(Length(Db.ListWalArchive)));
    Chk('k9c/wal-records', Db.WalRecordCount = 2,
      'kayit=' + IntToStr(Db.WalRecordCount));
    Chk('k9c/wal-size', FileSizeOf(wp) = 2 * (KV_HDR + 3),
      'boyut=' + IntToStr(FileSizeOf(wp)));
    Chk('k9c/replay', Db.ReplayWAL, 'ReplayWAL False');
    Chk('k9c/value1', HasKey(Db, 1, v) and (v = 'one'), 'v=''' + v + '''');
    Chk('k9c/value2', HasKey(Db, 2, v) and (v = 'two'), 'v=''' + v + '''');
    Chk('k9c/wal-removed', not FileExists(wp), '.wal silinmedi');
  finally
    Db.Free;
  end;
end;

{ R-30: basarisiz CommitBatch ana dosyayi geri alirken .wal'a yazdigi
  kayitlari da kesmeli; aksi halde ReplayWAL ROLLBACK edilmis islemi
  yeniden uygular. Yerinde yazim yolunda undo isareti yazimini, .undo
  yolunu DIZIN yaparak deterministik olarak basarisiz kil. }
procedure K10_FailedCommitWal;
var
  dir, wp, undoPath, v: string;
  Db: TVDb;
  big: TBytes;
  preSize: Int64;
  failed: Boolean;
begin
  dir := FreshDir('k10');
  undoPath := IncludeTrailingPathDelimiter(dir) + 'veritabani.odb.undo';
  if FileExists(undoPath) then DeleteFile(undoPath);
  Db := TVDb.Create;
  try
    Db.Open(dir);
    Db.WALEnabled := True;
    wp := Db.WalPath;

    { WAL'de replay edilebilir taban kayitlar birak; arsiv yok. }
    Db.Put(100, BytesOf('base'));
    Chk('k10/setup-base', HasKey(Db, 100, v), 'Put(100) basarisiz');

    { Yerinde yazimin kullanacagi olu bolgeyi olustur: buyuk deger yaz,
      sonra sil. Commit basarili olunca olu bolge serbest listeye girer. }
    SetLength(big, 4096);
    FillChar(big[0], Length(big), Ord('x'));
    Db.Put(7, big);
    Chk('k10/setup-big', HasKey(Db, 7, v), 'Put(7) basarisiz');
    Chk('k10/setup-del', Db.Delete(7), 'Delete(7) basarisiz');
    preSize := FileSizeOf(wp);
    Chk('k10/setup-wal', preSize > 0,
      'commit oncesi .wal boyutu=' + IntToStr(preSize));

    { In-place batch'in undo isareti yazimi basarisiz olsun. }
    CreateDir(undoPath);
    failed := False;
    Db.BeginBatch;
    try
      Db.Put(1, BytesOf('one'));
      Db.Put(2, BytesOf('two'));
      try
        Db.CommitBatch;
      except
        failed := True;
      end;
    finally
      if Db.InBatch then Db.AbortBatch;
    end;
    Chk('k10/commit-failed', failed, 'CommitBatch hata vermedi');
    Chk('k10/wal-truncated', FileSizeOf(wp) = preSize,
      'boyut=' + IntToStr(FileSizeOf(wp)) + ' beklenen=' + IntToStr(preSize));
    Chk('k10/rolled-back', not HasKey(Db, 1, v), 'anahtar 1 hala okunuyor');
    Chk('k10/rolled-back-2', not HasKey(Db, 2, v), 'anahtar 2 hala okunuyor');
  finally
    Db.Free;
  end;

  { .undo dizinini kaldir; yeniden acip replay et. }
  if DirectoryExists(undoPath) then RemoveDir(undoPath);
  Db := TVDb.Create;
  try
    Db.Open(dir);
    Chk('k10/replay', Db.ReplayWAL, 'ReplayWAL False');
    Chk('k10/no-resurrect-1', not HasKey(Db, 1, v),
      'ROLLBACK edilen anahtar 1 replay ile geri geldi');
    Chk('k10/no-resurrect-2', not HasKey(Db, 2, v),
      'ROLLBACK edilen anahtar 2 replay ile geri geldi');
    Chk('k10/baseline-kept', HasKey(Db, 100, v) and (v = 'base'),
      'v=''' + v + '''');
  finally
    Db.Free;
  end;
end;

{ R-31: SyncWrite=False iken yerinde yazim yapan bir CommitBatch yine de
  DAYANIKLI olmali (P-DUR). Eski kod ana dosyayi fsync etmeden undo'yu
  commit edip siliyordu; crash halinde yarim yerinde yazim geri alinamazdi.
  Ana dosya fsync'i VDbFlushStream uzerinden olculur: kanca yalnizca undo
  akisini gorurse (kucuk boyut) test KIRMIZI, ana dosyayi da gorurse YESIL. }
type
  TStreamProbe = class
  public
    Sizes: TStringList;
    constructor Create;
    destructor Destroy; override;
    procedure Flush(S: THandleStream; ASize: Int64);
  end;

constructor TStreamProbe.Create;
begin
  Sizes := TStringList.Create;
end;

destructor TStreamProbe.Destroy;
begin
  Sizes.Free;
  inherited;
end;

procedure TStreamProbe.Flush(S: THandleStream; ASize: Int64);
begin
  Sizes.Add(IntToStr(ASize));
end;

{ R-34: yeni .wal dosyasi olusturuldugunda dizin girdisinin de fsync
  edildigini olcer. Eski kod yalniz dosya icerigini fsync ediyordu. }
type
  TDirProbe = class
  public
    Dirs: TStringList;
    constructor Create;
    destructor Destroy; override;
    procedure Flush(const ADir: string);
  end;

constructor TDirProbe.Create;
begin
  Dirs := TStringList.Create;
end;

destructor TDirProbe.Destroy;
begin
  Dirs.Free;
  inherited;
end;

procedure TDirProbe.Flush(const ADir: string);
begin
  Dirs.Add(ADir);
end;

procedure K11_SyncWriteOffBatchDurable;
var
  dir, dbPath, undoPath, v: string;
  Db: TVDb;
  big: TBytes;
  probe: TStreamProbe;
begin
  dir := FreshDir('k11');
  dbPath := IncludeTrailingPathDelimiter(dir) + 'veritabani.odb';
  undoPath := dbPath + '.undo';
  if FileExists(undoPath) then DeleteFile(undoPath);
  Db := TVDb.Create;
  try
    Db.Open(dir);
    Db.WALEnabled := False;
    Db.SyncWrite := True;

    { Olu bolge: buyuk deger yaz, sil. }
    SetLength(big, 4096);
    FillChar(big[0], Length(big), Ord('x'));
    Db.Put(7, big);
    Chk('k11/setup-big', HasKey(Db, 7, v), 'Put(7) basarisiz');
    Chk('k11/setup-del', Db.Delete(7), 'Delete(7) basarisiz');

    { Ilk batch INPLACE baslik bayragini bir kez yazar; olcum ikinci
      batch'te temiz kalsin. }
    Db.BeginBatch;
    try
      Db.Put(8, BytesOf('a'));
      Db.Put(9, BytesOf('b'));
      Db.CommitBatch;
    finally
      if Db.InBatch then Db.AbortBatch;
    end;
    Chk('k11/setup-inplace',
      HasKey(Db, 8, v) and (v = 'a') and HasKey(Db, 9, v) and (v = 'b'),
      'kurulum batch verisi yanlis');

    { Asil olcum: SyncWrite kapali yerinde yazim batch'i. }
    Db.SyncWrite := False;
    probe := TStreamProbe.Create;
    try
      VdbFlushStreamHook := probe.Flush;
      Db.BeginBatch;
      try
        Db.Put(10, BytesOf('c'));
        Db.Put(11, BytesOf('d'));
        Db.CommitBatch;
      finally
        if Db.InBatch then Db.AbortBatch;
      end;
    finally
      VdbFlushStreamHook := nil;
    end;
    try
      Chk('k11/main-fsync', probe.Sizes.IndexOf(
        IntToStr(FileSizeNoOpen(dbPath))) >= 0,
        'fsync boyutlari=[' + probe.Sizes.CommaText + '] db boyutu=' +
        IntToStr(FileSizeNoOpen(dbPath)) +
        ' (ana dosya fsync edilmemis olabilir)');
    finally
      probe.Free;
    end;
    Chk('k11/undo-removed', not FileExists(undoPath), '.undo kaldi');
    Chk('k11/values',
      HasKey(Db, 10, v) and (v = 'c') and HasKey(Db, 11, v) and (v = 'd'),
      'batch verisi okunamadi');
  finally
    Db.Free;
  end;

  { Yeniden acilista veri yerinde (WAL kapali). }
  Db := TVDb.Create;
  try
    Db.Open(dir);
    Chk('k11/reopen',
      HasKey(Db, 10, v) and (v = 'c') and HasKey(Db, 11, v) and (v = 'd'),
      'yeniden acilista veri yok');
  finally
    Db.Free;
  end;
end;

function LastWalLsn(const AFile: string): QWord;
{ R-33 test yardimcisi: gecerli kayitlarin son LSN'i. Test dosyalari
  bozulmadan uretildigi icin yalnizca magic + uzunluk siniri kontrol
  edilir (replay'in CRC dogrulamasi teste ayrica gerekmiyor). }
var
  fs: TFileStream;
  hdr: array[0..KV_HDR - 1] of Byte;
  sz, pos: Int64;
  magic: LongWord;
  valLen: LongWord;
  lsn: QWord;
begin
  Result := 0;
  if not FileExists(AFile) then Exit;
  fs := TFileStream.Create(AFile, fmOpenRead or fmShareDenyNone);
  try
    sz := fs.Size;
    pos := 0;
    while pos + KV_HDR <= sz do
    begin
      fs.Position := pos;
      fs.ReadBuffer(hdr, KV_HDR);
      Move(hdr[OFF_MAGIC], magic, SizeOf(magic));
      if magic <> $57414C52 then Break;   // 'WALR'
      Move(hdr[OFF_VALLEN], valLen, SizeOf(valLen));
      Move(hdr[OFF_LSN], lsn, SizeOf(lsn));
      if pos + KV_HDR + Int64(valLen) > sz then Break;
      Result := lsn;
      pos := pos + KV_HDR + Int64(valLen);
    end;
  finally
    fs.Free;
  end;
end;

function MaxWalLsnInDir(const ADir: string): QWord;
var
  sr: TSearchRec;
  p: string;
  q: QWord;
begin
  Result := 0;
  if not DirectoryExists(ADir) then Exit;
  if FindFirst(IncludeTrailingPathDelimiter(ADir) + 'veritabani_*.wal',
    faAnyFile, sr) = 0 then
  try
    repeat
      if (sr.Attr and faDirectory) = 0 then
      begin
        p := IncludeTrailingPathDelimiter(ADir) + sr.Name;
        q := LastWalLsn(p);
        if q > Result then Result := q;
      end;
    until FindNext(sr) <> 0;
  finally
    FindClose(sr);
  end;
end;

function WalStampsOf(const AFile: string): TQWordArray;
{ R-39 test yardimcisi: gecerli kayitlarin WalStamp degerleri (sirayla). }
var
  fs: TFileStream;
  hdr: array[0..KV_HDR - 1] of Byte;
  sz, pos: Int64;
  magic: LongWord;
  valLen: LongWord;
  stamp: QWord;
  n: Integer;
begin
  Result := nil;
  if not FileExists(AFile) then Exit;
  fs := TFileStream.Create(AFile, fmOpenRead or fmShareDenyNone);
  try
    sz := fs.Size;
    pos := 0;
    n := 0;
    while pos + KV_HDR <= sz do
    begin
      fs.Position := pos;
      fs.ReadBuffer(hdr, KV_HDR);
      Move(hdr[OFF_MAGIC], magic, SizeOf(magic));
      if magic <> $57414C52 then Break;   // 'WALR'
      Move(hdr[OFF_VALLEN], valLen, SizeOf(valLen));
      if pos + KV_HDR + Int64(valLen) > sz then Break;
      Move(hdr[OFF_STAMP], stamp, SizeOf(stamp));
      SetLength(Result, n + 1);
      Result[n] := stamp;
      Inc(n);
      pos := pos + KV_HDR + Int64(valLen);
    end;
  finally
    fs.Free;
  end;
end;

procedure K18_WalStampMillisecond;
{ R-39: WalStamp gercek milisaniye olmali. Eski kod saniye cozunurlugu
  veriyordu; 20-25 ms arayla yazilan kayitlar ayni damgayi (delta=0) ya da
  tam 1000 ms (delta=1000) tasiyordu. Yeni kodda delta ~25 ms olmali. }
var
  dir, dbPath, wp: string;
  Db: TVDb;
  st: TQWordArray;
  n: Integer;
  d1, d2: QWord;
begin
  dir := FreshDir('k18');
  dbPath := IncludeTrailingPathDelimiter(dir) + 'veritabani.odb';
  wp := ChangeFileExt(dbPath, '.wal');
  if FileExists(wp) then DeleteFile(wp);
  Db := TVDb.Create;
  try
    Db.Open(dir);
    Db.WALEnabled := True;
    Db.Put(1, BytesOf('a'));
    Sleep(25);
    Db.Put(2, BytesOf('b'));
    Sleep(25);
    Db.Put(3, BytesOf('c'));
    st := WalStampsOf(wp);
    n := Length(st);
    Chk('k18/wal-records', n >= 3, 'WAL kayit sayisi=' + IntToStr(n));
    if n >= 3 then
    begin
      d1 := st[n - 2] - st[n - 3];
      d2 := st[n - 1] - st[n - 2];
      Chk('k18/ms-resolution',
        (d1 > 3) and (d1 < 900) and (d2 > 3) and (d2 < 900),
        Format('delta1=%d delta2=%d damgalar=[%d,%d,%d]',
          [d1, d2, st[n - 3], st[n - 2], st[n - 1]]));
    end
    else
      Chk('k18/ms-resolution', False,
        'uc kayit yok, damga olculemedi');
  finally
    Db.Free;
  end;
end;

procedure K12_LsnContinuesAfterRestart;
var
  dir, dbPath, wp, arch: string;
  Db: TVDb;
  lsn1, lsn2: QWord;
begin
  { A) Aktif .wal: replay edilmemis kayitlar yeniden acilista LSN
    tabanini yukseltmeli. }
  dir := FreshDir('k12');
  dbPath := IncludeTrailingPathDelimiter(dir) + 'veritabani.odb';
  wp := ChangeFileExt(dbPath, '.wal');
  if FileExists(wp) then DeleteFile(wp);
  Db := TVDb.Create;
  try
    Db.Open(dir);
    Db.WALEnabled := True;
    Db.Put(1, BytesOf('a'));
    Db.Put(2, BytesOf('b'));
    lsn1 := LastWalLsn(wp);
    Chk('k12/wal-written', lsn1 > 0,
      'aktif .wal LSN okunamadi (boyut=' + IntToStr(FileSizeOf(wp)) + ')');
  finally
    Db.Free;
  end;

  Db := TVDb.Create;
  try
    Db.Open(dir);
    Db.WALEnabled := True;
    Db.Put(3, BytesOf('c'));
    lsn2 := LastWalLsn(wp);
    Chk('k12/wal-lsn-monotonic', (lsn1 > 0) and (lsn2 > lsn1),
      Format('once=%d sonra=%d', [lsn1, lsn2]));
  finally
    Db.Free;
  end;

  { B) Arsiv: aktif .wal bosalmis olsa bile arsivdeki en buyuk LSN
    taban olmali. }
  dir := FreshDir('k12a');
  dbPath := IncludeTrailingPathDelimiter(dir) + 'veritabani.odb';
  wp := ChangeFileExt(dbPath, '.wal');
  arch := IncludeTrailingPathDelimiter(dir) + 'arch';
  ClearArchive(arch);
  Db := TVDb.Create;
  try
    Db.Open(dir);
    Db.SetWalSegmentMax(1);
    Db.SetArchiveDir(arch);
    Db.WALEnabled := True;
    Db.Put(10, BytesOf('x'));
    Db.Put(11, BytesOf('y'));
    lsn1 := MaxWalLsnInDir(arch);
    Chk('k12/archive-written', lsn1 > 0,
      'arsiv segmenti/LSN olusmadi');
  finally
    Db.Free;
  end;

  Db := TVDb.Create;
  try
    Db.Open(dir);
    Db.SetArchiveDir(arch);
    Db.WALEnabled := True;
    Db.Put(12, BytesOf('z'));
    lsn2 := LastWalLsn(wp);
    Chk('k12/archive-lsn-monotonic', (lsn1 > 0) and (lsn2 > lsn1),
      Format('arsiv max=%d yeni=%d', [lsn1, lsn2]));
  finally
    Db.Free;
  end;
end;

{ R-34: yeni .wal dosyasinin ADI da kalici olmali; dosya icerigi fsync
  edilse bile dizin girdisi fsync edilmezse UNIX'te crash sonrasi dosya
  gorunmeyebilir. Kanca, .wal dizininin fsync edildigini dogrular. }
procedure K13_NewWalDirDurable;
var
  dir, dbPath, wp, v: string;
  Db: TVDb;
  probe: TDirProbe;
begin
  dir := FreshDir('k13');
  dbPath := IncludeTrailingPathDelimiter(dir) + 'veritabani.odb';
  wp := ChangeFileExt(dbPath, '.wal');
  if FileExists(wp) then DeleteFile(wp);
  Db := TVDb.Create;
  try
    Db.Open(dir);
    Db.WALEnabled := True;
    probe := TDirProbe.Create;
    try
      VdbFlushDirHook := probe.Flush;
      Db.Put(1, BytesOf('a'));
    finally
      VdbFlushDirHook := nil;
    end;
    try
      Chk('k13/wal-created', FileExists(wp), '.wal olusmadi');
      Chk('k13/dir-fsync',
        probe.Dirs.IndexOf(ExtractFileDir(wp)) >= 0,
        'fsync edilen dizinler=[' + probe.Dirs.CommaText + '] beklenen=' +
        ExtractFileDir(wp));
      Chk('k13/value', HasKey(Db, 1, v) and (v = 'a'),
        'yazilan deger okunamadi');
    finally
      probe.Free;
    end;
  finally
    Db.Free;
  end;
end;

{ R-35: CommitBatch onceki islemden kalan savepoint'leri temizlemeli.
  Temizlenmezse sonraki islemde RollbackToSavepoint, ONCEKI islemin
  FIndex/FSeq kopyasini geri yukler: commit edilmis satirlar indeksten
  silinir (veri kaybi) ve IndexSnapshot bellegi sizar. }
procedure K14_CommitClearsSavepoints;
var
  dir, v, msg: string;
  Db: TVDb;
  rejected: Boolean;
begin
  dir := FreshDir('k14');
  Db := TVDb.Create;
  try
    Db.Open(dir);
    Db.WALEnabled := False;
    Db.Put(1, BytesOf('one'));

    Db.BeginBatch;
    try
      Db.Put(2, BytesOf('two'));
      Db.Savepoint('sp');
      Db.Put(3, BytesOf('three'));
      Db.CommitBatch;
    finally
      if Db.InBatch then Db.AbortBatch;
    end;
    Chk('k14/commit-values',
      HasKey(Db, 1, v) and HasKey(Db, 2, v) and HasKey(Db, 3, v),
      'commit sonrasi satirlar eksik');

    { Yeni islem: eski 'sp' artik gecerli OLMAMALI. }
    Db.BeginBatch;
    try
      Db.Put(4, BytesOf('four'));
      rejected := False;
      msg := '';
      try
        Db.RollbackToSavepoint('sp');
      except
        on E: Exception do
        begin
          rejected := True;
          msg := E.Message;
        end;
      end;
      Chk('k14/stale-savepoint-gone', rejected,
        'onceki islemin savepoint''i hala gecerli');
      Chk('k14/data-intact',
        HasKey(Db, 1, v) and HasKey(Db, 2, v) and HasKey(Db, 3, v),
        'bayat savepoint geri yuklemesi commit edilmis satirlari bozdu: ' + msg);
    finally
      if Db.InBatch then Db.AbortBatch;
    end;
  finally
    Db.Free;
  end;

  Db := TVDb.Create;
  try
    Db.Open(dir);
    Chk('k14/reopen',
      HasKey(Db, 1, v) and HasKey(Db, 2, v) and HasKey(Db, 3, v) and
      (not HasKey(Db, 4, v)),
      'yeniden acilista satirlar yanlis (4 geri alinmis olmali)');
  finally
    Db.Free;
  end;
end;

var
  GRaceCS: TCriticalSection;
  GRaceErr, GRaceBad, GRaceScans: Integer;

function TagAll(PlainValue: PByte; ValueLen: Integer): Integer;
begin
  Result := 0;
end;

type
  TScanRacer = class(TThread)
  private
    FDb: TVDb;
    FIter: Integer;
  protected
    procedure Execute; override;
  public
    constructor Create(ADb: TVDb; AIter: Integer);
  end;

constructor TScanRacer.Create(ADb: TVDb; AIter: Integer);
begin
  FDb := ADb;
  FIter := AIter;
  FreeOnTerminate := False;
  inherited Create(False);
end;

procedure TScanRacer.Execute;
var
  i, n: Integer;
  keys: TQWordArray;
  vals: TValArray;
begin
  for i := 1 to FIter do
  begin
    n := -1;
    try
      FDb.ScanAll(keys, vals, 0);
      n := Length(keys);
    except
      on E: Exception do
      begin
        GRaceCS.Enter;
        try
          Inc(GRaceErr);
          WriteLn('FAIL k15/exception - ', E.ClassName, ': ', E.Message);
        finally
          GRaceCS.Leave;
        end;
        Exit;
      end;
    end;
    GRaceCS.Enter;
    try
      Inc(GRaceScans);
      if n <> K15_ROWS then
      begin
        Inc(GRaceBad);
        if GRaceBad <= 3 then
          WriteLn('FAIL k15/bad-count - beklenen=', K15_ROWS, ' gelen=', n);
      end;
    finally
      GRaceCS.Leave;
    end;
  end;
end;

{ R-36: tablo anahtar dizini yaris testi. }
procedure K15_TableKeysRaceSafe;
var
  dir, v: string;
  Db: TVDb;
  workers: array[0..K15_SCAN_THREADS - 1] of TScanRacer;
  w, i: Integer;
  keys: TQWordArray;
  vals: TValArray;
begin
  dir := FreshDir('k15');
  Db := TVDb.Create;
  try
    Db.Open(dir);
    Db.WALEnabled := False;
    Db.SyncWrite := False;
    Db.RowTagFunc := TagAll;
    for i := 1 to K15_ROWS do
      Db.Put(QWord(i), BytesOf('v' + IntToStr(i)));
    Chk('k15/setup', Db.Count = K15_ROWS,
      'kurulum satir sayisi=' + IntToStr(Db.Count));

    GRaceCS := TCriticalSection.Create;
    try
      GRaceErr := 0;
      GRaceBad := 0;
      GRaceScans := 0;
      for w := 0 to K15_SCAN_THREADS - 1 do
      begin
        workers[w] := TScanRacer.Create(Db, K15_SCANS_PER_THREAD);
      end;
      { Ana parcacik dizini tekrar tekrar kirletir: her tarama yeniden
        kurulumla karsilasir. }
      for i := 1 to K15_SCANS_PER_THREAD do
      begin
        Db.RowTagFunc := TagAll;
        Sleep(1);
      end;
      for w := 0 to K15_SCAN_THREADS - 1 do
      begin
        workers[w].WaitFor;
        workers[w].Free;
      end;
    finally
      GRaceCS.Free;
    end;

    Chk('k15/no-exception', GRaceErr = 0,
      'tarama is parcacigi istisna verdi: ' + IntToStr(GRaceErr));
    Chk('k15/counts', GRaceBad = 0,
      'yanlis satir sayisi: ' + IntToStr(GRaceBad) + '/' +
      IntToStr(GRaceScans));
    Chk('k15/scans-ran', GRaceScans > 0,
      'hic tarama kosmadi');

    Db.ScanAll(keys, vals, 0);
    Chk('k15/final-scan', Length(keys) = K15_ROWS,
      'son tarama satir sayisi=' + IntToStr(Length(keys)));
    Chk('k15/data-intact', HasKey(Db, 1, v) and HasKey(Db, K15_ROWS, v),
      'ilk/son satir kayboldu');
  finally
    Db.Free;
  end;
end;

{ R-37: REKEY, .key dosyasini DB degisiminden ONCE kuruyordu. ReplaceWith
  basarisiz olursa DB eski anahtarla sifreli kalirken .key yeni anahtari
  tasiyordu -> DB acilamaz. Test, ReplaceWith'i deterministik olarak
  bozar (.bak adini dizin yapar) ve .key'in eski anahtara dondugunu olcer. }
procedure K16_RekeyRestoresKeyOnFailure;
var
  dir, dbPath, keyPath, keyTmp, v, msg: string;
  Db, Db2: TVDb;
  raised: Boolean;
begin
  dir := FreshDir('k16');
  dbPath := IncludeTrailingPathDelimiter(dir) + 'veritabani.odb';
  keyPath := ChangeFileExt(dbPath, '.key');
  keyTmp := ChangeFileExt(dbPath, '.rekey.key');
  if FileExists(keyPath) then DeleteFile(keyPath);
  if FileExists(keyPath + '.bak') then DeleteFile(keyPath + '.bak');
  if FileExists(keyTmp) then DeleteFile(keyTmp);
  if DirectoryExists(dbPath + '.bak') then RemoveDir(dbPath + '.bak');

  Db := TVDb.Create;
  try
    Db.Open(dir);
    Db.WALEnabled := False;
    Chk('k16/keyfile', Db.CreateKeyFile(keyPath, 'eskisifre1'), '.key olusmadi');
    Db.Put(1, BytesOf('gizli'));
    Chk('k16/encrypted', Db.HasEncryptedRecords, 'kayit sifrelenmedi');
  finally
    Db.Free;
  end;

  { ReplaceWith'in ilk adimi RenameFile(FPath, bakPath); .bak bir DIZIN
    ise bu adim kesin basarisiz olur (FileExists dizinde False doner,
    DeleteFile atlanir). }
  ForceDirectories(dbPath + '.bak');

  Db := TVDb.Create;
  try
    Db.Open(dir);
    Db.WALEnabled := False;
    Chk('k16/load-key', Db.OpenKeyFile(keyPath, 'eskisifre1'), 'eski parola .key acmadi');
    raised := False;
    msg := '';
    try
      Db.RekeyWithPassword('yenisifre2');
    except
      on E: Exception do
      begin
        raised := True;
        msg := E.Message;
      end;
    end;
    Chk('k16/failed-rekey-raised', raised,
      'REKEY hata vermedi (beklenen: ReplaceWith basarisiz)');
    Chk('k16/key-restored', FileExists(keyPath), '.key dosyasi yok');
    Chk('k16/no-stale-key-bak', not FileExists(keyPath + '.bak'),
      'eski .key yedegi diskte kaldi');
    Chk('k16/no-temp-key', not FileExists(keyTmp), '.rekey.key kaldi');
    Chk('k16/no-temp-db', not FileExists(dbPath + '.tmp'), '.odb.tmp kaldi');
    Chk('k16/db-intact', HasKey(Db, 1, v) and (v = 'gizli'),
      'DB eski anahtarla okunamadi: ' + msg);
  finally
    Db.Free;
  end;

  Db2 := TVDb.Create;
  try
    Db2.Open(dir);
    Chk('k16/old-password-works', Db2.OpenKeyFile(keyPath, 'eskisifre1'),
      'eski parola .key dosyasini acmadi');
    Chk('k16/new-password-rejected', not Db2.OpenKeyFile(keyPath, 'yenisifre2'),
      'yeni parola .key dosyasini acti');
  finally
    Db2.Free;
  end;

  { Pozitif yol: engel kaldirilinca REKEY basarili olmali. }
  RemoveDir(dbPath + '.bak');
  Db := TVDb.Create;
  try
    Db.Open(dir);
    Db.WALEnabled := False;
    Chk('k16/rekey-load', Db.OpenKeyFile(keyPath, 'eskisifre1'), 'eski parola yuklenemedi');
    Db.RekeyWithPassword('yenisifre2');
    Chk('k16/rekey-ok', Db.OpenKeyFile(keyPath, 'yenisifre2'),
      'yeni parola .key dosyasini acmadi');
    Chk('k16/old-password-gone', not FileExists(keyPath + '.bak'),
      'eski .key diskte kaldi');
    Chk('k16/rekey-value', HasKey(Db, 1, v) and (v = 'gizli'),
      'REKEY sonrasi veri okunamadi');
  finally
    Db.Free;
  end;

  Db2 := TVDb.Create;
  try
    Db2.Open(dir);
    Chk('k16/reopen-new-key', Db2.OpenKeyFile(keyPath, 'yenisifre2')
      and HasKey(Db2, 1, v) and (v = 'gizli'),
      'yeniden acilista yeni anahtarla veri okunamadi');
  finally
    Db2.Free;
  end;
end;

{ R-38: Verify, commit edilmemis kuyrugu "OK" sayiyordu. K17 dosyayi
  (a) oldugu gibi ve (b) son BATCHEND'i silinmis + blok footer'i tasinmis
  halde VerifyPath ile dogrular: (b) icin "COMMIT YOK" beklenir. }
type
  TK17Rec = record
    Off: Int64;
    ValLen: LongWord;
    Flags: Byte;
  end;
  TK17Recs = array of TK17Rec;

const
  K17_HDR = 29;   // TVDbRecHead: Magic4 Crc4 Seq8 Key8 ValLen4 Flags1
  K17_OFF_VALLEN = 24;
  K17_OFF_FLAGS = 28;

function K17Parse(const AFile: string; out Recs: TK17Recs): Boolean;
var
  b: TBytes;
  S: TFileStream;
  pos, next: Int64;
  magic: LongWord;
  n: Integer;
begin
  Result := False;
  Recs := nil;
  S := TFileStream.Create(AFile, fmOpenRead or fmShareDenyNone);
  try
    SetLength(b, S.Size);
    if Length(b) > 0 then S.ReadBuffer(b[0], Length(b));
  finally
    S.Free;
  end;
  if Length(b) < VDB_HDR_SIZE then Exit;
  pos := VDB_HDR_SIZE;
  n := 0;
  while pos + K17_HDR <= Length(b) do
  begin
    Move(b[pos], magic, 4);
    if magic <> VDB_MAGIC then Break;
    SetLength(Recs, n + 1);
    Recs[n].Off := pos;
    Move(b[pos + K17_OFF_VALLEN], Recs[n].ValLen, 4);
    Recs[n].Flags := b[pos + K17_OFF_FLAGS];
    next := pos + K17_HDR + Int64(Recs[n].ValLen);
    if next > Length(b) then Exit;
    Inc(n);
    pos := next;
  end;
  Result := n > 0;
end;

{ Kaynak dosyanin son BATCHEND'ini atar, yerine o batch'in kayitlarini
  kapsayan bir blok footer'i koyar. Sonuc: dosya BATCHEND iceren ama
  commit edilmemis kuyrukla biten bir dosyadir (crash ara durumu). }
function K17MakeUncommitted(const ASrc, ADst: string; out BlockStart: Int64;
  out TailBytes: Int64): Boolean;
var
  recs: TK17Recs;
  b, outb: TBytes;
  S, fs: TFileStream;
  beIdx: Integer;
  crc: LongWord;
  mw: LongWord;
  footerOff: Int64;
begin
  Result := False;
  BlockStart := 0;
  TailBytes := 0;
  if not K17Parse(ASrc, recs) then Exit;
  { Beklenen kuyruk: ... PUT PUT BATCHEND BLOCKCRC }
  if Length(recs) < 4 then Exit;
  footerOff := recs[High(recs)].Off;
  if recs[High(recs)].Flags <> VDB_FLAG_BLOCKCRC then Exit;
  beIdx := High(recs) - 1;
  if recs[beIdx].Flags <> VDB_FLAG_BATCHEND then Exit;

  S := TFileStream.Create(ASrc, fmOpenRead or fmShareDenyNone);
  try
    SetLength(b, S.Size);
    if Length(b) > 0 then S.ReadBuffer(b[0], Length(b));
  finally
    S.Free;
  end;
  { Footer'in Key alani blok baslangicidir (AppendBlockFooter). }
  Move(b[footerOff + 16], BlockStart, 8);
  if (BlockStart < VDB_HDR_SIZE) or (BlockStart >= recs[beIdx].Off) then Exit;
  TailBytes := recs[beIdx].Off - BlockStart;

  SetLength(outb, recs[beIdx].Off + K17_HDR);
  Move(b[0], outb[0], recs[beIdx].Off);
  crc := VDbCrc32Init;
  crc := VDbCrc32Update(crc, outb[BlockStart], Integer(TailBytes));
  crc := VDbCrc32Final(crc);
  { footer: Magic, Crc=blok CRC, Seq=0, Key=blok basi, ValLen=0, BLOCKCRC }
  mw := VDB_MAGIC;
  Move(mw, outb[recs[beIdx].Off], 4);
  Move(crc, outb[recs[beIdx].Off + 4], 4);
  FillChar(outb[recs[beIdx].Off + 8], 8 + 8 + 4, 0);
  Move(QWord(BlockStart), outb[recs[beIdx].Off + 16], 8);
  outb[recs[beIdx].Off + K17_OFF_FLAGS] := VDB_FLAG_BLOCKCRC;
  if FileExists(ADst) then DeleteFile(ADst);
  fs := TFileStream.Create(ADst, fmCreate);
  try
    fs.WriteBuffer(outb[0], Length(outb));
  finally
    fs.Free;
  end;
  Result := True;
end;

procedure K17_VerifyReportsUncommittedTail;
var
  dir, dbPath, broken, rep: string;
  Db: TVDb;
  blockStart, tailBytes: Int64;
begin
  dir := FreshDir('k17');
  dbPath := IncludeTrailingPathDelimiter(dir) + 'veritabani.odb';
  broken := IncludeTrailingPathDelimiter(dir) + 'uncommitted.odb';
  Db := TVDb.Create;
  try
    Db.Open(dir);
    Db.WALEnabled := False;
    Db.SyncWrite := False;
    Db.Put(1, BytesOf('a'));
    Db.BeginBatch;
    try
      Db.Put(2, BytesOf('b'));
      Db.Put(3, BytesOf('c'));
      Db.CommitBatch;
    finally
      if Db.InBatch then Db.AbortBatch;
    end;
    Chk('k17/setup', Db.Count = 3, 'kurulum satir sayisi=' + IntToStr(Db.Count));
  finally
    Db.Free;
  end;

  { Temiz dosya: VerifyPath "OK" demeli. }
  Db := TVDb.Create;
  try
    Chk('k17/clean-ok', Db.VerifyPath(dbPath, rep) and (Copy(rep, 1, 2) = 'OK'),
      'temiz dosya raporu=' + rep);
    Chk('k17/missing', (not Db.VerifyPath(broken + '.yok', rep)) and
      (Pos('dosya yok', rep) > 0), 'eksik dosya raporu=' + rep);
  finally
    Db.Free;
  end;

  Chk('k17/craft', K17MakeUncommitted(dbPath, broken, blockStart, tailBytes),
    'commit edilmemis kuyruk kurgulanamadi');
  Db := TVDb.Create;
  try
    Chk('k17/uncommitted-detected',
      (not Db.VerifyPath(broken, rep)) and (Copy(rep, 1, 10) = 'COMMIT YOK'),
      'commit edilmemis kuyruk raporu=' + rep);
  finally
    Db.Free;
  end;
end;

{ --------------------------------- main ----------------------------------- }
begin
  GPass := 0;
  GFail := 0;
  WriteLn('VDB KV-WAL crash matrix');
  try
    K1_WriteReplayDurability;
    K2_ReplayIdempotent;
    K3_TornRecord;
    K4_CrcCorruption;
    K5_BadMagic;
    K6_DelWithValueRejected;
    K7_OversizedValueRejected;
    K9_WalArchiveOrder;
    K9_WalOnlyDoesNotRotate;
    K10_FailedCommitWal;
    K11_SyncWriteOffBatchDurable;
    K12_LsnContinuesAfterRestart;
    K13_NewWalDirDurable;
    K14_CommitClearsSavepoints;
    K15_TableKeysRaceSafe;
    K16_RekeyRestoresKeyOnFailure;
    K17_VerifyReportsUncommittedTail;
    K18_WalStampMillisecond;
  except
    on E: Exception do
    begin
      Inc(GFail);
      WriteLn('FAIL exception: ', E.ClassName, ': ', E.Message);
    end;
  end;

  WriteLn('');
  WriteLn(IntToStr(GPass), ' passed / ', IntToStr(GFail), ' failed');
  if GFail = 0 then
    WriteLn('RESULT: PASS')
  else
    WriteLn('RESULT: FAIL');
  Halt(GFail);
end.
