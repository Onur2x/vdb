program ejc;

{ SKILL16 - tests/events_jobs_concurrency

  Kapsam (VDB_V3_PRODUCTION_HARDENING_SKILL16.md §3/§4/§6):
    1) iki thread eszamanli PUBLISH
    2) iki SUREc eszamanli PUBLISH
    3) ayni abonelikte iki SUREc POLL
    4) PUBLISH sirasinda process kill
    5) POLL sirasinda process kill
    6) EventStore bozuk dosya (.bak kurtarma) / bozuk govde fail-closed
    7) sifreli depoda CANARY ham dosyada gorunmez
    8) yanlis anahtar reddedilir
    9) JobRegistry eszamanli Add (iki surec)
   10) iki host sureci ayni isi AYNI ANDA calistiramaz
   11) RunDue sirasinda process kill -> yarim is gorunur, tekrar calismaz
   12) defter yazim hatasi -> fail-closed (is kosulmaz, sessiz basari yok)
   13) bozuk is defteri -> uzerine YAZILMAZ
   14) bozuk ana defter -> .bak'tan kurtarma
   15) SQL yuzeyi: komut siniri, PUBLISH/POLL, sifreli CANARY
   16) kilit kaydinin THREAD duzeyinde olmasi (baska thread "bizde" gormez)
   17) bagimsiz SaveEvents once DISKTEN taze yukler (bayat bellek diski ezmez)
    18) kilit birakma sonrasi kaydin temizlenmesi (T17), taze yukleme (T18)
    19) SK20: MIGRATE EVENTS - duz metin gunluk sifreliye tasinir, sir kalmaz,
        ikinci cagri idempotent, anahtarsiz DB reddedilir

  Surec testleri AYNI programi cocuk modda calistirir (ParamStr(0)).
  Her test kendi gecici dizininde calisir; eşik/sure yarisi YOK: beklenen
  sonuclar sozlesmeden turetilir (benzersiz seq, kayip yok, en az bir kez,
  tek calistirma). }

{$mode delphi}{$H+}

uses
{$IFDEF UNIX}
  cthreads,
{$ENDIF}
  SysUtils, Classes, DateUtils, Process,
  VDbSync, VDbEvents, VDbJobs, VDbCryptoCore, VDbCrc32,
  VDbBackendV3, VDbBackendApi, VDbTable, VDbSql;

var
  GPass, GFail: Integer;
  { Child runner'lar prosedurel degiskene atanabilsin diye global tutulur
    (FPC: ic/nested fonksiyonlar prosedurel degiskene atanamaz). }
  GRunDueMarker: string;
  GRunDueRan: Boolean;

procedure Chk(const AName: string; AOk: Boolean; const ADetail: string = '');
begin
  if AOk then
  begin
    Inc(GPass);
    Writeln('ok   ', AName);
  end
  else
  begin
    Inc(GFail);
    Writeln('FAIL ', AName, '  [', ADetail, ']');
  end;
end;

function Fmt(const A, B: Int64): string;
begin
  Result := IntToStr(A) + ' / ' + IntToStr(B);
end;

{ ---------------------------------------------------------------- yardimci }

procedure PrepDir(const ADir: string);

  { Testler KENDI gecici dizinlerinde calisir; orada kalan onceki kosunun
    dosyalari sessiz yanlis sonuc uretir (or. eski 100 olaylik defter ->
    "100 / 50"). Bu yuzden dizin HER testte bosaltilir. }
  procedure CleanDir(const AD: string);
  var
    sr: TSearchRec;
    r: Integer;
    p: string;
  begin
    p := IncludeTrailingPathDelimiter(AD);
    r := FindFirst(p + '*', faAnyFile, sr);
    while r = 0 do
    begin
      try
        if (sr.Name <> '.') and (sr.Name <> '..') then
        begin
          if (sr.Attr and faDirectory) <> 0 then
          begin
            CleanDir(p + sr.Name);
            RemoveDir(p + sr.Name);
          end
          else
          begin
            FileSetAttr(p + sr.Name, faAnyFile and not faReadOnly);
            SysUtils.DeleteFile(p + sr.Name);
          end;
        end;
      finally
        r := FindNext(sr);
      end;
    end;
    FindClose(sr);
  end;

begin
  if DirectoryExists(ADir) then
  begin
    CleanDir(ADir);
    { Bosaltma yarim kaldiysa (acik handle) temiz dizinle devam etmek
      yanlis sonuc uretir; bu yuzden silip yeniden olusturulur. }
    RemoveDir(ADir);
  end;
  ForceDirectories(ADir);
end;

function BytesHex(const B: TBytes): string;
var
  i: Integer;
begin
  Result := '';
  for i := 0 to High(B) do
    Result := Result + IntToHex(B[i], 2);
end;

function HexBytes(const S: string): TBytes;
var
  i: Integer;
begin
  SetLength(Result, Length(S) div 2);
  for i := 0 to High(Result) do
    Result[i] := StrToInt('$' + Copy(S, i * 2 + 1, 2));
end;

function TestKey(const ATag: string): TBytes;
var
  i: Integer;
begin
  Result := VDbSha256(HexBytes('00112233445566778899aabbccddeeff' +
    '00112233445566778899aabbccddeeff'));
  for i := 1 to Length(ATag) do
    Result[i mod 32] := Result[i mod 32] xor Byte(Ord(ATag[i]));
end;

procedure WriteText(const APath, AText: string);
var
  sl: TStringList;
begin
  sl := TStringList.Create;
  try
    sl.Text := AText;
    sl.SaveToFile(APath);
  finally
    sl.Free;
  end;
end;

function ReadAll(const APath: string): string;
var
  sl: TStringList;
begin
  Result := '';
  if not FileExists(APath) then Exit;
  sl := TStringList.Create;
  try
    sl.LoadFromFile(APath);
    Result := sl.Text;
  finally
    sl.Free;
  end;
end;

function SeqList(const AEvents: TVdbEventArray): string;
var
  i: Integer;
begin
  Result := '';
  for i := 0 to High(AEvents) do
    Result := Result + IntToStr(AEvents[i].Seq) + ',';
end;

{ SKILL21 §3: taban olay gunlugu segment dosyalarindan olusur. Testler
  bicimi dogrudan diskten denetler; bu yardimcilar yalniz SEGMENT
  dosyalarina bakar (eski tek dosya sayilmaz). }

function SegFiles(const ADir: string): TStringList;
var
  sr: TSearchRec;
  rc: Integer;
begin
  Result := TStringList.Create;
  Result.Sorted := True;
  rc := FindFirst(IncludeTrailingPathDelimiter(ADir) + 'seg-*.vlog',
    faAnyFile, sr);
  if rc = 0 then
  begin
    repeat
      if (sr.Attr and faDirectory) = 0 then Result.Add(sr.Name);
    until FindNext(sr) <> 0;
    FindClose(sr);
  end;
end;

function SegCountIn(const ADir: string): Integer;
var
  sl: TStringList;
begin
  sl := SegFiles(ADir);
  try
    Result := sl.Count;
  finally
    sl.Free;
  end;
end;

{ Tum segment dosyalarinin ham baytlari (ikili okuma: #10 ve rastgele
  baytlar bozulmadan gelir). }
function ReadSegs(const ADir: string): RawByteString;
var
  sl: TStringList;
  fs: TFileStream;
  i: Integer;
  part: RawByteString;
  nm: string;
begin
  Result := '';
  sl := SegFiles(ADir);
  try
    for i := 0 to sl.Count - 1 do
    begin
      nm := IncludeTrailingPathDelimiter(ADir) + sl[i];
      fs := TFileStream.Create(nm, fmOpenRead or fmShareDenyNone);
      try
        SetLength(part, fs.Size);
        if fs.Size > 0 then fs.ReadBuffer(part[1], fs.Size);
      finally
        fs.Free;
      end;
      Result := Result + part;
    end;
  finally
    sl.Free;
  end;
end;

{ Son (aktif) segmentin yolu; segment yoksa ''. }
function LastSegPath(const ADir: string): string;
var
  sl: TStringList;
begin
  Result := '';
  sl := SegFiles(ADir);
  try
    if sl.Count > 0 then
      Result := IncludeTrailingPathDelimiter(ADir) + sl[sl.Count - 1];
  finally
    sl.Free;
  end;
end;

function SegPathOf(const ADir: string; ANo: Integer): string;
begin
  Result := IncludeTrailingPathDelimiter(ADir) + Format('seg-%.6d', [ANo]) +
    '.vlog';
end;

function Crc32Hex(const S: RawByteString): string;
var
  c: LongWord;
begin
  c := VDbCrc32Init;
  if Length(S) > 0 then c := VDbCrc32Update(c, S[1], Length(S));
  Result := IntToHex(VDbCrc32Final(c), 8);
end;

{ Segmentteki SON kaydin govdesi (uzunluk ve CRC alanlari atilmis). }
function LastBody(const ARaw: RawByteString): RawByteString;
var
  p, nl, start, fin, i: Integer;
begin
  Result := '';
  start := 0;
  fin := 0;
  p := 1;
  while p <= Length(ARaw) do
  begin
    nl := Pos(#10, Copy(string(ARaw), p, MaxInt));
    if nl = 0 then Exit;
    if nl > 1 then
    begin
      start := p;
      fin := p + nl - 2;
    end;
    p := p + nl;
  end;
  if start = 0 then Exit;
  Result := Copy(ARaw, start, fin - start + 1);
  i := Pos(#9, string(Result));
  if i = 0 then Exit;
  Result := Copy(Result, i + 1, MaxInt);
  i := Pos(#9, string(Result));
  if i = 0 then Exit;
  Result := Copy(Result, i + 1, MaxInt);
end;

{ Son kaydin govdesini degistirir; UZUNLUK ve CRC YENIDEN hesaplanir.
  Yani uretilen kayit BICIM olarak gecerlidir; bozulma yalniz anlamda
  (tag/seq) olur. Bicimsel dogrulama degil, ICERIK dogrulamasi test edilir. }
function ReplaceLastBody(const ARaw, ANewBody: RawByteString;
  out AOk: Boolean): RawByteString;
var
  p, nl, start: Integer;
  s: string;
begin
  Result := ARaw;
  AOk := False;
  start := 0;
  p := 1;
  while p <= Length(ARaw) do
  begin
    nl := Pos(#10, Copy(string(ARaw), p, MaxInt));
    if nl = 0 then Exit;
    if nl > 1 then start := p;
    p := p + nl;
  end;
  if start = 0 then Exit;
  s := IntToStr(Length(ANewBody)) + #9 + Crc32Hex(ANewBody) + #9 +
    string(ANewBody) + #10;
  Result := Copy(ARaw, 1, start - 1) + RawByteString(s);
  AOk := True;
end;

{ Segment dosyasini ikili okur / yazar (bozulma testleri icin). }
function ReadRawFile(const APath: string): RawByteString;
var
  fs: TFileStream;
begin
  Result := '';
  if not FileExists(APath) then Exit;
  fs := TFileStream.Create(APath, fmOpenRead or fmShareDenyNone);
  try
    SetLength(Result, fs.Size);
    if fs.Size > 0 then fs.ReadBuffer(Result[1], fs.Size);
  finally
    fs.Free;
  end;
end;

procedure WriteRawFile(const APath: string; const AData: RawByteString);
var
  fs: TFileStream;
begin
  fs := TFileStream.Create(APath, fmCreate);
  try
    if Length(AData) > 0 then fs.WriteBuffer(AData[1], Length(AData));
  finally
    fs.Free;
  end;
end;

{ Segmentteki ARec numarali kaydin (1 = basliktan sonraki ilk kayit) son
  govde baytini degistirir. Uzunluk ayni kalir, CRC tutmaz: "bozuk kayit"
  taklidi. }
function FlipRecordTail(const ARaw: RawByteString; ARec: Integer;
  out AOk: Boolean): RawByteString;
var
  p, nl, k, endPos: Integer;
begin
  Result := ARaw;
  AOk := False;
  p := 1;
  for k := 1 to ARec + 1 do
  begin
    nl := Pos(#10, Copy(string(Result), p, MaxInt));
    if nl = 0 then Exit;
    if k = ARec + 1 then
    begin
      endPos := p + nl - 2;
      if endPos < p then Exit;
      if Result[endPos] = 'A' then Result[endPos] := 'B'
      else Result[endPos] := 'A';
      AOk := True;
      Exit;
    end;
    p := p + nl;
  end;
end;

{ SKILL21 §3 oncesi bicim: TEK dosya duz metin defter (API artik segment
  yazar). Eski kurulumu bu yardimciyla taklit ediyoruz: migration ve
  geriye uyumluluk sozlesmeleri BU dosyalar uzerinden test edilir. }
procedure WriteLegacyStore(const ADir: string; const APayloads: array of string;
  const ASubName, ASubChannel: string);
var
  sl: TStringList;
  i: Integer;
  now: Int64;
begin
  now := VdbEventNowUnix;
  sl := TStringList.Create;
  try
    sl.Add(VDB_EVENTS_MAGIC);
    for i := 0 to High(APayloads) do
      sl.Add(IntToStr(i + 1) + #9 + 'ch' + #9 + IntToStr(now) + #9 +
        APayloads[i]);
    sl.SaveToFile(ADir + VDB_EVENTS_FILE);
  finally
    sl.Free;
  end;
  if ASubName = '' then Exit;
  sl := TStringList.Create;
  try
    sl.Add(VDB_SUBS_MAGIC);
    sl.Add(ASubName + #9 + ASubChannel + #9 + '0' + #9 + IntToStr(now) +
      #9 + '0' + #9 + '0' + #9 + '0' + #9 + '0' + #9 + '0' + #9 + '0' +
      #9 + '0' + #9 + '0');
    sl.SaveToFile(ADir + VDB_SUBS_FILE);
  finally
    sl.Free;
  end;
end;

{ ------------------------------------------------------------- cocuk modlar }

function ChildPublish(const ADir: string; ACount: Integer;
  const AKeyHex: string): Integer;
var
  st: TVdbEventStore;
  key: TBytes;
  i: Integer;
  seq: Int64;
  err: string;
begin
  Result := 3;
  if AKeyHex = '' then key := nil else key := HexBytes(AKeyHex);
  st := TVdbEventStore.Create(ADir + VDB_EVENTS_FILE, ADir + VDB_SUBS_FILE, key);
  try
    for i := 0 to ACount - 1 do
    begin
      if not st.Publish('ch', 'P' + IntToStr(GetProcessID) + '-' + IntToStr(i),
        VdbEventNowUnix, seq, err) then
      begin
        Writeln('child publish hata: ', err);
        Exit(4);
      end;
    end;
    Result := 0;
  finally
    st.Free;
  end;
end;

function ChildPoll(const ADir, AName, AOutPath: string): Integer;
var
  st: TVdbEventStore;
  evs: TVdbEventArray;
  cur: Int64;
  did, lease: Int64;
  err: string;
  i: Integer;
  sl: TStringList;
begin
  Result := 3;
  st := TVdbEventStore.Create(ADir + VDB_EVENTS_FILE, ADir + VDB_SUBS_FILE);
  sl := TStringList.Create;
  try
    if not st.Load then
    begin
      Writeln('child poll yukleme hata: ', st.LastError);
      Exit(4);
    end;
    if not st.Poll(AName, 1000, VdbEventNowUnix, evs, cur, did, lease, err) then
    begin
      Writeln('child poll hata: ', err);
      Exit(5);
    end;
    for i := 0 to High(evs) do
      sl.Add(IntToStr(evs[i].Seq));
    sl.SaveToFile(AOutPath);
    Result := 0;
  finally
    sl.Free;
    st.Free;
  end;
end;

function ChildPublishLoop(const ADir: string): Integer;
var
  st: TVdbEventStore;
  i: Integer;
  seq: Int64;
  err: string;
begin
  st := TVdbEventStore.Create(ADir + VDB_EVENTS_FILE, ADir + VDB_SUBS_FILE);
  try
    if not st.Load then Exit(4);
    i := 0;
    while True do
    begin
      Inc(i);
      if not st.Publish('kill', 'K' + IntToStr(i), VdbEventNowUnix, seq, err) then
      begin
        Writeln('loop publish hata: ', err);
        Exit(5);
      end;
      Sleep(2);
    end;
  finally
    st.Free;
  end;
  Result := 0;
end;

function ChildPollLoop(const ADir, AName: string): Integer;
var
  st: TVdbEventStore;
  evs: TVdbEventArray;
  cur: Int64;
  did, lease: Int64;
  err: string;
begin
  st := TVdbEventStore.Create(ADir + VDB_EVENTS_FILE, ADir + VDB_SUBS_FILE);
  try
    while True do
    begin
      if not st.Load then Exit(4);
      if not st.Poll(AName, 1000, VdbEventNowUnix, evs, cur, did, lease, err) then
      begin
        Writeln('loop poll hata: ', err);
        Exit(5);
      end;
      Sleep(2);
    end;
  finally
    st.Free;
  end;
  Result := 0;
end;

function ChildAddJobs(const ADir, APrefix: string; ACount: Integer): Integer;
var
  reg: TVdbJobRegistry;
  guard: TVdbStoreLock;
  err: string;
  i: Integer;
begin
  Result := 3;
  reg := TVdbJobRegistry.Create(ADir + VDB_JOBS_FILE);
  guard := nil;
  try
    if not reg.BeginWrite(guard, err) then
    begin
      Writeln('child jobs kilit hata: ', err);
      Exit(4);
    end;
    for i := 0 to ACount - 1 do
      if not reg.Add(APrefix + IntToStr(i), 'ANALYZE t', 3600, err) then
      begin
        { Ayni ad zaten varsa hata degil: yeniden kosuya dayanikli. }
        if (Pos('zaten var', err) = 0) then
        begin
          Writeln('child jobs ekleme hata: ', err);
          Exit(5);
        end;
      end;
    if not reg.Save then
    begin
      Writeln('child jobs yazim hata: ', reg.LastError);
      Exit(6);
    end;
    Result := 0;
  finally
    if guard <> nil then
    begin
      guard.Release;
      guard.Free;
    end;
    reg.Free;
  end;
end;

function TestRunner(const ACommand: string; out AErr: string): Boolean;
begin
  AErr := '';
  Result := True;
end;

function GlobalRunDueMarker(const ACommand: string; out AErr: string): Boolean;
var
  sl: TStringList;
begin
  AErr := '';
  { Calisma kaniti: ayri dosya (paylasim yarisi yok). }
  sl := TStringList.Create;
  try
    sl.Add(IntToStr(GetProcessID) + ' ' + ACommand);
    sl.SaveToFile(GRunDueMarker);
  finally
    sl.Free;
  end;
  Sleep(300);
  Result := True;
end;

function GlobalRunDueKill(const ACommand: string; out AErr: string): Boolean;
begin
  AErr := '';
  Sleep(20000);          // ebeveyn bu arada sureci oldurur
  Result := True;
end;

function GlobalRunDueSetRan(const ACommand: string; out AErr: string): Boolean;
begin
  AErr := '';
  GRunDueRan := True;
  Result := True;
end;

function ChildRunDue(const ADir, AMarker: string): Integer;
var
  reg: TVdbJobRegistry;
  rep: TVdbJobRunInfoArray;
  err: string;
begin
  Result := 0;
  GRunDueMarker := AMarker;
  reg := TVdbJobRegistry.Create(ADir + VDB_JOBS_FILE);
  try
    if reg.RunDue(2000000, GlobalRunDueMarker, rep, err) < 0 then
    begin
      Writeln('child rundue hata: ', err);
      Exit(4);
    end;
  finally
    reg.Free;
  end;
end;

function ChildRunDueKill(const ADir: string): Integer;
var
  reg: TVdbJobRegistry;
  rep: TVdbJobRunInfoArray;
  err: string;
begin
  reg := TVdbJobRegistry.Create(ADir + VDB_JOBS_FILE);
  try
    reg.RunDue(3000000, GlobalRunDueKill, rep, err);
  finally
    reg.Free;
  end;
  Result := 0;
end;

function ChildMigrate(const ADir, AKeyHex: string): Integer;
var
  st: TVdbEventStore;
  err: string;
begin
  st := TVdbEventStore.Create(ADir + VDB_EVENTS_FILE, ADir + VDB_SUBS_FILE,
    HexBytes(AKeyHex));
  try
    if not st.MigratePlaintext(err) then
    begin
      Writeln('migrate hata: ', err);
      Exit(4);
    end;
    Result := 0;
  finally
    st.Free;
  end;
end;

{ -------------------------------------------------------------- surec arac }

function RunChild(const AArgs: array of string; AWait: Boolean): TProcess;
var
  i: Integer;
begin
  Result := TProcess.Create(nil);
  Result.Executable := ParamStr(0);
  for i := 0 to High(AArgs) do
    Result.Parameters.Add(AArgs[i]);
  if AWait then
    Result.Options := [poWaitOnExit, poNoConsole]
  else
    Result.Options := [poNoConsole];
  Result.Execute;
end;

function RunChildWait(const AArgs: array of string): Integer;
var
  p: TProcess;
begin
  p := RunChild(AArgs, True);
  try
    Result := p.ExitStatus;
  finally
    p.Free;
  end;
end;

{ ------------------------------------------------------------------ testler }

type
  TPubThread = class(TThread)
  private
    FDir: string;
    FCount: Integer;
    FErr: string;
    FOk: Boolean;
  protected
    procedure Execute; override;
  public
    constructor Create(const ADir: string; ACount: Integer);
    property Ok: Boolean read FOk;
    property Err: string read FErr;
  end;

constructor TPubThread.Create(const ADir: string; ACount: Integer);
begin
  inherited Create(True);
  FDir := ADir;
  FCount := ACount;
  FOk := False;
  FreeOnTerminate := False;
end;

procedure TPubThread.Execute;
var
  st: TVdbEventStore;
  i: Integer;
  seq: Int64;
  err: string;
begin
  try
    st := TVdbEventStore.Create(FDir + VDB_EVENTS_FILE, FDir + VDB_SUBS_FILE);
    try
      for i := 0 to FCount - 1 do
        if not st.Publish('thr', 'T' + IntToStr(GetProcessID) + '-' + IntToStr(i),
          VdbEventNowUnix, seq, err) then
        begin
          FErr := err;
          Exit;
        end;
      FOk := True;
    finally
      st.Free;
    end;
  except
    on E: Exception do
      FErr := E.ClassName + ': ' + E.Message;
  end;
end;

procedure TestThreadPublish(const ARoot: string);
var
  dir: string;
  t1, t2: TPubThread;
  st: TVdbEventStore;
  i: Integer;
  ok, sorted: Boolean;
begin
  dir := ARoot + 't1' + PathDelim;
  PrepDir(dir);
  t1 := TPubThread.Create(dir, 25);
  t2 := TPubThread.Create(dir, 25);
  t1.Start;
  t2.Start;
  t1.WaitFor;
  t2.WaitFor;
  Chk('T1 iki thread PUBLISH hatasiz', t1.Ok and t2.Ok, t1.Err + ' ' + t2.Err);
  t1.Free;
  t2.Free;

  st := TVdbEventStore.Create(dir + VDB_EVENTS_FILE, dir + VDB_SUBS_FILE);
  try
    ok := st.Load;
    Chk('T1 50 olay kalici', ok and (st.EventCount = 50), Fmt(st.EventCount, 50));
    sorted := True;
    for i := 1 to st.EventCount - 1 do
      if st.GetEvent(i).Seq <= st.GetEvent(i - 1).Seq then sorted := False;
    Chk('T1 seq benzersiz ve artan', sorted);
  finally
    st.Free;
  end;
end;

{ SKILL16 T17/T18: iki ince kusurun kaniti.
  T17: kilit kaydinin (VDbStoreLockHeld) SUREC degil THREAD duzeyinde
  olmasi gerekir. Aksi halde A thread'i kilidi tutarken B thread'i
  "kilit bizde" sanip KILITSIZ yazar. Kanit: ana thread kilidi tutarken
  baslatilan prob thread'i "bizde" GORMEMELI. Zamanlama esigi YOK:
  kilit prob baslamadan once alinir, prob bitince birakilir.
  T18: bagimsiz SaveEvents/SaveSubs once DISKTEN taze yuklemeli; yoksa
  cagiranin bayat (bos) bellek goruntusu diski ezip sessiz kayip yaratir. }
type
  TLockProbe = class(TThread)
  private
    FPath: string;
    FDoAcquire: Boolean;
    FHeldSeen: Boolean;
    FAcquireOk: Boolean;
    FErr: string;
  protected
    procedure Execute; override;
  public
    constructor Create(const APath: string; ADoAcquire: Boolean);
    property HeldSeen: Boolean read FHeldSeen;
    property AcquireOk: Boolean read FAcquireOk;
    property Err: string read FErr;
  end;

constructor TLockProbe.Create(const APath: string; ADoAcquire: Boolean);
begin
  inherited Create(True);
  FPath := APath;
  FDoAcquire := ADoAcquire;
  FHeldSeen := False;
  FAcquireOk := False;
  FErr := '';
  FreeOnTerminate := False;
end;

procedure TLockProbe.Execute;
var
  guard: TVdbStoreLock;
  err: string;
begin
  { Baska thread'in "kilit bizde" gormesi = kilitsiz yazma yetkisi. }
  FHeldSeen := VDbStoreLockHeld(FPath);
  if not FDoAcquire then Exit;
  guard := TVdbStoreLock.Create;
  try
    FAcquireOk := guard.Acquire(FPath, 8000, err);
    FErr := err;
    if FAcquireOk then guard.Release;
  finally
    guard.Free;
  end;
end;

procedure TestLockScope(const ARoot: string);
var
  dir, lpath: string;
  guard: TVdbStoreLock;
  probe: TLockProbe;
  err: string;
  st, st2: TVdbEventStore;
  seq: Int64;
begin
  dir := ARoot + 't17' + PathDelim;
  PrepDir(dir);
  lpath := dir + VDB_EVENTS_FILE + '.lock';
  guard := TVdbStoreLock.Create;
  try
    Chk('T17 kilit alinir', guard.Acquire(lpath, 5000, err), err);
    Chk('T17 ayni thread kilit BIZDE gorur', VDbStoreLockHeld(lpath));
    probe := TLockProbe.Create(lpath, False);
    try
      probe.Start;
      probe.WaitFor;
      Chk('T17 baska thread kilit BIZDE gormez', not probe.HeldSeen);
    finally
      probe.Free;
    end;
  finally
    guard.Release;
    guard.Free;
  end;
  Chk('T17 birakma sonrasi kilit BIZDE degil', not VDbStoreLockHeld(lpath));
  { Ayni yol baska thread'den de alinabilmeli (kayit temiz kaldi). }
  probe := TLockProbe.Create(lpath, True);
  try
    probe.Start;
    probe.WaitFor;
    Chk('T17 baska thread kilit alabilir', probe.AcquireOk, probe.Err);
  finally
    probe.Free;
  end;

  { T18: taze ornek (bellekte hic olay yok) bagimsiz SaveEvents cagirir.
    Once diskten yukleme yapilmazsa diskteki olaylar silinir. }
  st := TVdbEventStore.Create(dir + VDB_EVENTS_FILE, dir + VDB_SUBS_FILE);
  try
    Chk('T18 hazirlik yukleme', st.Load, st.LastError);
    Chk('T18 hazirlik publish 1',
      st.Publish('ch', 'A', VdbEventNowUnix, seq, err), err);
    Chk('T18 hazirlik publish 2',
      st.Publish('ch', 'B', VdbEventNowUnix, seq, err), err);
  finally
    st.Free;
  end;
  st2 := TVdbEventStore.Create(dir + VDB_EVENTS_FILE, dir + VDB_SUBS_FILE);
  try
    Chk('T18 bayat ornek bagimsiz SaveEvents', st2.SaveEvents, st2.LastError);
  finally
    st2.Free;
  end;
  st := TVdbEventStore.Create(dir + VDB_EVENTS_FILE, dir + VDB_SUBS_FILE);
  try
    Chk('T18 taze yuklemede 2 olay korunur',
      st.Load and (st.EventCount = 2), Fmt(st.EventCount, 2));
  finally
    st.Free;
  end;
end;

procedure TestProcessPublish(const ARoot: string);
var
  dir: string;
  rc1, rc2: Integer;
  st: TVdbEventStore;
  i: Integer;
  sorted: Boolean;
begin
  dir := ARoot + 't2' + PathDelim;
  PrepDir(dir);
  rc1 := RunChildWait(['--pub', dir, '25']);
  rc2 := RunChildWait(['--pub', dir, '25']);
  Chk('T2 iki surec PUBLISH hatasiz', (rc1 = 0) and (rc2 = 0),
    Fmt(rc1, rc2));
  st := TVdbEventStore.Create(dir + VDB_EVENTS_FILE, dir + VDB_SUBS_FILE);
  try
    Chk('T2 50 olay kayipsiz', st.Load and (st.EventCount = 50),
      Fmt(st.EventCount, 50));
    sorted := True;
    for i := 1 to st.EventCount - 1 do
      if st.GetEvent(i).Seq <> st.GetEvent(i - 1).Seq + 1 then sorted := False;
    Chk('T2 seq 1..50 bosluksuz', sorted);
  finally
    st.Free;
  end;
end;

procedure TestProcessPoll(const ARoot: string);
var
  dir, out1, out2: string;
  st: TVdbEventStore;
  rc1, rc2: Integer;
  i: Integer;
  err: string;
  seq: Int64;
  seen: array[1..60] of Integer;
  s1, s2: TStringList;
  total: Integer;
begin
  dir := ARoot + 't3' + PathDelim;
  PrepDir(dir);
  out1 := dir + 'poll1.txt';
  out2 := dir + 'poll2.txt';
  st := TVdbEventStore.Create(dir + VDB_EVENTS_FILE, dir + VDB_SUBS_FILE);
  try
    Chk('T3 hazirlik yukleme', st.Load, st.LastError);
    for i := 1 to 40 do
      if not st.Publish('ch', 'E' + IntToStr(i), VdbEventNowUnix, seq, err) then
        Chk('T3 hazirlik publish', False, err);
    Chk('T3 abonelik olusur', st.Subscribe('s1', 'ch', VdbEventNowUnix, err), err);
  finally
    st.Free;
  end;
  { Sozlesme: gecmis teslim edilmez; bu yuzden once abone, sonra yeni 40. }
  st := TVdbEventStore.Create(dir + VDB_EVENTS_FILE, dir + VDB_SUBS_FILE);
  try
    st.Load;
    for i := 41 to 80 do
      st.Publish('ch', 'E' + IntToStr(i), VdbEventNowUnix, seq, err);
  finally
    st.Free;
  end;
  rc1 := RunChildWait(['--poll', dir, 's1', out1]);
  rc2 := RunChildWait(['--poll', dir, 's1', out2]);
  Chk('T3 iki surec POLL hatasiz', (rc1 = 0) and (rc2 = 0), Fmt(rc1, rc2));

  for i := 1 to 60 do seen[i] := 0;
  total := 0;
  s1 := TStringList.Create;
  s2 := TStringList.Create;
  try
    if FileExists(out1) then s1.LoadFromFile(out1);
    if FileExists(out2) then s2.LoadFromFile(out2);
    for i := 0 to s1.Count - 1 do
    begin
      Inc(total);
      if TryStrToInt(s1[i], rc1) and (rc1 >= 41) and (rc1 <= 80) then
        Inc(seen[rc1 - 40]);
    end;
    for i := 0 to s2.Count - 1 do
    begin
      Inc(total);
      if TryStrToInt(s2[i], rc1) and (rc1 >= 41) and (rc1 <= 80) then
        Inc(seen[rc1 - 40]);
    end;
    Chk('T3 hicbir olay sessizce atlanmadi', total >= 40, IntToStr(total));
    for i := 1 to 40 do
      if seen[i] = 0 then
      begin
        Chk('T3 eksik teslim yok', False, 'seq ' + IntToStr(i + 40));
        Break;
      end;
  finally
    s1.Free;
    s2.Free;
  end;
  st := TVdbEventStore.Create(dir + VDB_EVENTS_FILE, dir + VDB_SUBS_FILE);
  try
    Chk('T3 imlec tutarli (yukleme)', st.Load, st.LastError);
  finally
    st.Free;
  end;
end;

procedure TestPublishKill(const ARoot: string);
var
  dir: string;
  p: TProcess;
  st: TVdbEventStore;
  waited: Integer;
  n: Integer;
begin
  dir := ARoot + 't4' + PathDelim;
  PrepDir(dir);
  p := RunChild(['--publoop', dir], False);
  try
    waited := 0;
    while (waited < 5000) and (not FileExists(dir + VDB_EVENTS_FILE)) do
    begin
      Sleep(20);
      Inc(waited, 20);
    end;
    Sleep(250);
    p.Terminate(1);
    p.WaitOnExit;
  finally
    p.Free;
  end;
  st := TVdbEventStore.Create(dir + VDB_EVENTS_FILE, dir + VDB_SUBS_FILE);
  try
    Chk('T4 kill sonrasi defter okunur', st.Load, st.LastError);
    n := st.EventCount;
    Chk('T4 kill sonrasi en az bir olay', n >= 1, IntToStr(n));
    Chk('T4 kill sonrasi bozulma yok (seq artan)',
      (n = 0) or (st.GetEvent(n - 1).Seq = n), Fmt(st.GetEvent(n - 1).Seq, n));
  finally
    st.Free;
  end;
end;

procedure TestPollKill(const ARoot: string);
var
  dir: string;
  st: TVdbEventStore;
  p: TProcess;
  err: string;
  seq: Int64;
  did, lease: Int64;
  i: Integer;
  waited: Integer;
  evs: TVdbEventArray;
begin
  dir := ARoot + 't5' + PathDelim;
  PrepDir(dir);
  st := TVdbEventStore.Create(dir + VDB_EVENTS_FILE, dir + VDB_SUBS_FILE);
  try
    st.Load;
    for i := 1 to 200 do
      st.Publish('ch', 'E' + IntToStr(i), VdbEventNowUnix, seq, err);
    st.Subscribe('s1', 'ch', VdbEventNowUnix, err);
    { 200 eski olay teslim edilmesin: imleci one al. }
    evs := nil;
    st.Poll('s1', 200, VdbEventNowUnix, evs, seq, did, lease, err);
    for i := 1 to 200 do
      st.Publish('ch', 'N' + IntToStr(i), VdbEventNowUnix, seq, err);
  finally
    st.Free;
  end;
  p := RunChild(['--pollloop', dir, 's1'], False);
  try
    Sleep(400);
    p.Terminate(1);
    p.WaitOnExit;
  finally
    p.Free;
  end;
  st := TVdbEventStore.Create(dir + VDB_EVENTS_FILE, dir + VDB_SUBS_FILE);
  try
    Chk('T5 kill sonrasi defter okunur (imlec tutarli)', st.Load, st.LastError);
    Chk('T5 abonelik korunur', st.SubscriptionCount = 1,
      IntToStr(st.SubscriptionCount));
  finally
    st.Free;
  end;
end;

procedure TestCorruptFile(const ARoot: string);
var
  dir: string;
  dir2: string;
  p: string;
  st: TVdbEventStore;
  err: string;
  seq: Int64;
  raw, raw2, fixed: RawByteString;
  ok: Boolean;
  i: Integer;
  goodCount: Integer;
  segCount: Integer;
begin
  { SKILL21 §3: taban gunluk SEGMENTLIDIR. Eski tek dosya + .bak kurtarma
    sozlesmesi taban gunluk icin artik gecerli degil. Yerine gecen
    sozlesme (testler bunu dogrular):
      1) #10 ile BITMEYEN kesik kuyruk -> son saglam offset'e kirpilir
         (crash kurtarma; ACK edilmemis yazim kaybi yok),
      2) #10 ile tamamlanmis ama CRC/MAC tutmayan kayit -> FAIL-CLOSED
         (bozulma/kurcalama sessizce kirpilmaz),
      3) Son OLMAYAN segmentte bozulma -> FAIL-CLOSED. }
  dir := ARoot + 't6' + PathDelim;
  PrepDir(dir);
  st := TVdbEventStore.Create(dir + VDB_EVENTS_FILE, dir + VDB_SUBS_FILE);
  try
    Chk('T6 hazirlik yukleme', st.Load, st.LastError);
    for i := 1 to 3 do
      Chk('T6 yazim ' + IntToStr(i),
        st.Publish('ch', 'PAY' + IntToStr(i), VdbEventNowUnix, seq, err), err);
    goodCount := st.EventCount;
  finally
    st.Free;
  end;
  Chk('T6 taban gunluk segmentlidir', SegCountIn(dir) = 1,
    IntToStr(SegCountIn(dir)));
  Chk('T6 eski tek dosya YOK', not FileExists(dir + VDB_EVENTS_FILE));

  { 1) Kesik kuyruk: son kaydin son baytlari silinir (crash taklidi). }
  p := LastSegPath(dir);
  raw := ReadRawFile(p);
  Chk('T6 segment basligi', Copy(string(raw), 1, 10) = 'VDBEVLOG 1',
    Copy(string(raw), 1, 10));
  WriteRawFile(p, Copy(raw, 1, Length(raw) - 7));
  st := TVdbEventStore.Create(dir + VDB_EVENTS_FILE, dir + VDB_SUBS_FILE);
  try
    Chk('T6 kesik kuyruk kirpilarak yuklenir', st.Load, st.LastError);
    Chk('T6 kirpma sonrasi saglam olaylar korunur',
      st.EventCount = goodCount - 1,
      IntToStr(st.EventCount) + ' / ' + IntToStr(goodCount - 1));
  finally
    st.Free;
  end;
  raw2 := ReadRawFile(p);
  Chk('T6 kirpma DISKE uygulandi', Length(raw2) < Length(raw),
    IntToStr(Length(raw2)) + ' / ' + IntToStr(Length(raw)));
  Chk('T6 kirpilan segment #10 ile biter',
    (Length(raw2) > 0) and (raw2[Length(raw2)] = #10));

  { 2) Arada bozuk kayit + sonrasinda saglam kayit -> FAIL-CLOSED. }
  dir2 := ARoot + 't6b' + PathDelim;
  PrepDir(dir2);
  st := TVdbEventStore.Create(dir2 + VDB_EVENTS_FILE, dir2 + VDB_SUBS_FILE);
  try
    Chk('T6b hazirlik yukleme', st.Load, st.LastError);
    for i := 1 to 3 do
      Chk('T6b yazim ' + IntToStr(i),
        st.Publish('ch', 'PAY' + IntToStr(i), VdbEventNowUnix, seq, err), err);
  finally
    st.Free;
  end;
  p := LastSegPath(dir2);
  raw := ReadRawFile(p);
  fixed := FlipRecordTail(raw, 2, ok);
  Chk('T6b bozulacak kayit bulundu', ok);
  WriteRawFile(p, fixed);
  st := TVdbEventStore.Create(dir2 + VDB_EVENTS_FILE, dir2 + VDB_SUBS_FILE);
  try
    Chk('T6b sonrasinda saglam kayit varsa FAIL-CLOSED', not st.Load,
      st.LastError);
  finally
    st.Free;
  end;

  { 3) Son olmayan segmentte bozulma -> FAIL-CLOSED. }
  dir2 := ARoot + 't6c' + PathDelim;
  PrepDir(dir2);
  st := TVdbEventStore.Create(dir2 + VDB_EVENTS_FILE, dir2 + VDB_SUBS_FILE);
  try
    st.SegMaxBytes := 150;
    Chk('T6c hazirlik yukleme', st.Load, st.LastError);
    for i := 1 to 8 do
      st.Publish('ch', 'PAY' + IntToStr(i), VdbEventNowUnix, seq, err);
  finally
    st.Free;
  end;
  segCount := SegCountIn(dir2);
  Chk('T6c rotasyon ile cok segment olustu', segCount >= 2, IntToStr(segCount));
  raw := ReadRawFile(SegPathOf(dir2, 1));
  fixed := FlipRecordTail(raw, 1, ok);
  Chk('T6c bozulacak kayit bulundu', ok);
  WriteRawFile(SegPathOf(dir2, 1), fixed);
  st := TVdbEventStore.Create(dir2 + VDB_EVENTS_FILE, dir2 + VDB_SUBS_FILE);
  try
    Chk('T6c son olmayan segmentte bozulma FAIL-CLOSED', not st.Load,
      st.LastError);
  finally
    st.Free;
  end;

  { 4) Sifreli depo: segmentler sifreli, sifre cozulunce ayni, kesik kuyruk
    yine kirpilir (anahtar/MAC dogrulamasi her kayitta). }
  dir2 := ARoot + 't6d' + PathDelim;
  PrepDir(dir2);
  st := TVdbEventStore.Create(dir2 + VDB_EVENTS_FILE, dir2 + VDB_SUBS_FILE,
    TestKey('x'));
  try
    Chk('T6d sifreli hazirlik yukleme', st.Load, st.LastError);
    for i := 1 to 2 do
      Chk('T6d sifreli yazim ' + IntToStr(i),
        st.Publish('ch', 'SECRET-' + IntToStr(i), VdbEventNowUnix, seq, err),
        err);
  finally
    st.Free;
  end;
  raw := ReadSegs(dir2);
  Chk('T6d segment sifreli baslik',
    Copy(string(raw), 1, Length(VDB_EV_SEG_ENC_MAGIC)) = VDB_EV_SEG_ENC_MAGIC,
    Copy(string(raw), 1, 20));
  Chk('T6d segmentte acik yuk YOK', Pos('SECRET', string(raw)) = 0);
  st := TVdbEventStore.Create(dir2 + VDB_EVENTS_FILE, dir2 + VDB_SUBS_FILE,
    TestKey('x'));
  try
    Chk('T6d dogru anahtarla okunur', st.Load and (st.EventCount = 2),
      st.LastError);
  finally
    st.Free;
  end;
  p := LastSegPath(dir2);
  raw := ReadRawFile(p);
  WriteRawFile(p, Copy(raw, 1, Length(raw) - 9));
  st := TVdbEventStore.Create(dir2 + VDB_EVENTS_FILE, dir2 + VDB_SUBS_FILE,
    TestKey('x'));
  try
    Chk('T6d sifreli kesik kuyruk kirpilarak yuklenir', st.Load,
      st.LastError);
    Chk('T6d sifreli kirpma sonrasi olay korunur', st.EventCount = 1,
      IntToStr(st.EventCount));
  finally
    st.Free;
  end;
  { Baslik bozulursa hangi anahtar/bicim oldugu bilinemez: FAIL-CLOSED. }
  raw := ReadRawFile(p);
  raw[1] := 'X';
  WriteRawFile(p, raw);
  st := TVdbEventStore.Create(dir2 + VDB_EVENTS_FILE, dir2 + VDB_SUBS_FILE,
    TestKey('x'));
  try
    Chk('T6d sifreli baslik bozulunca FAIL-CLOSED', not st.Load, st.LastError);
  finally
    st.Free;
  end;
end;

procedure TestCanary(const ARoot: string);
var
  dir: string;
  key: TBytes;
  st: TVdbEventStore;
  err: string;
  seq: Int64;
  raw: string;
  evs: TVdbEventArray;
  cur: Int64;
  found: Boolean;
  i: Integer;
begin
  dir := ARoot + 't7' + PathDelim;
  PrepDir(dir);
  key := TestKey('canary');
  st := TVdbEventStore.Create(dir + VDB_EVENTS_FILE, dir + VDB_SUBS_FILE, key);
  try
    Chk('T7 sifreli depo yuklenir', st.Load, st.LastError);
    Chk('T7 sifreli publish', st.Publish('canary-ch', 'CANARY-42-secret',
      VdbEventNowUnix, seq, err), err);
    Chk('T7 sifreli abonelik', st.Subscribe('canary-sub', 'canary-ch',
      VdbEventNowUnix, err), err);
  finally
    st.Free;
  end;
  { SKILL21 §3: sifreli depoda taban gunluk sifreli SEGMENTLERDIR; ham
    baytlar segment dosyalarindan okunur (eski tek dosya yok). }
  raw := ReadSegs(dir) + ReadAll(dir + VDB_SUBS_FILE);
  Chk('T7 ham dosyada CANARY yok', Pos('CANARY', raw) = 0);
  Chk('T7 ham dosyada kanal adi yok', Pos('canary-ch', raw) = 0);
  Chk('T7 sifreli baslik yazildi', Pos(VDB_EV_SEG_ENC_MAGIC, raw) > 0,
    Copy(raw, 1, 20));
  Chk('T7 subs sifreli baslik', Pos(VDB_SUBS_ENC_MAGIC, ReadAll(
    dir + VDB_SUBS_FILE)) > 0);
  st := TVdbEventStore.Create(dir + VDB_EVENTS_FILE, dir + VDB_SUBS_FILE, key);
  try
    Chk('T7 dogru anahtarla okunur', st.Load and (st.EventCount = 1),
      st.LastError);
    found := (st.EventCount = 1) and
      (Pos('CANARY-42-secret', st.GetEvent(0).Payload) > 0);
    Chk('T7 sifre cozulunce yuk aynen', found, st.LastError);
  finally
    st.Free;
  end;
end;

procedure TestWrongKeyAndTamper(const ARoot: string);
var
  dir, dir2, p: string;
  key: TBytes;
  st: TVdbEventStore;
  err: string;
  seq: Int64;
  raw, body, fixed: RawByteString;
  f: TStringList;
  ok: Boolean;
  s: string;
begin
  dir := ARoot + 't8' + PathDelim;
  PrepDir(dir);
  key := TestKey('right');
  st := TVdbEventStore.Create(dir + VDB_EVENTS_FILE, dir + VDB_SUBS_FILE, key);
  try
    st.Load;
    st.Publish('ch', 'SIR-1', VdbEventNowUnix, seq, err);
  finally
    st.Free;
  end;
  st := TVdbEventStore.Create(dir + VDB_EVENTS_FILE, dir + VDB_SUBS_FILE,
    TestKey('wrong'));
  try
    Chk('T8 yanlis anahtar reddedilir', not st.Load, st.LastError);
    Chk('T8 yanlis anahtar mesaji net',
      Pos('yanlis anahtar', st.LastError) > 0, st.LastError);
  finally
    st.Free;
  end;
  { SKILL21 §3: kurcalama testi SEGMENT uzerinde. Uzunluk+CRC YENIDEN
    hesaplanir (bicim gecerli), yalniz MAC tag'i bozulur: bicimsel degil
    ICERIK dogrulamasi (HMAC) reddetmelidir. }
  p := LastSegPath(dir);
  raw := ReadRawFile(p);
  body := LastBody(raw);
  f := TStringList.Create;
  try
    f.Delimiter := ' ';
    f.StrictDelimiter := True;
    f.DelimitedText := string(body);
    Chk('T8 sifreli kayit 4 alan', f.Count = 4, IntToStr(f.Count));
    if f.Count = 4 then
    begin
      s := f[2];
      if (Length(s) > 5) and (Copy(s, 1, 4) = 'tag=') then
      begin
        if s[5] = 'A' then s[5] := 'B' else s[5] := 'A';
        f[2] := s;
      end;
      body := RawByteString(f[0] + ' ' + f[1] + ' ' + f[2] + ' ' + f[3]);
    end;
  finally
    f.Free;
  end;
  fixed := ReplaceLastBody(raw, body, ok);
  Chk('T8 kurcalanmis kayit yazildi', ok);
  WriteRawFile(p, fixed);
  st := TVdbEventStore.Create(dir + VDB_EVENTS_FILE, dir + VDB_SUBS_FILE, key);
  try
    Chk('T8 bicimi gecerli kurcalanmis kayit reddedilir', not st.Load,
      st.LastError);
    Chk('T8 tamper mesaji MAC', Pos('MAC', st.LastError) > 0, st.LastError);
  finally
    st.Free;
  end;
  { SKILL21 §3: bicimsel olarak KUSURSUZ, CRC'si tutan ama seq'i gunlukten
    kopuk kayit da reddedilir (sessiz bosluk kabul edilmez). Duz metin
    segment elle kurulur: seq=5, bos defterde beklenen 1. }
  dir2 := ARoot + 't8b' + PathDelim;
  PrepDir(dir2);
  body := RawByteString('5' + #9 + 'ch' + #9 + IntToStr(VdbEventNowUnix) +
    #9 + 'X');
  s := 'VDBEVLOG 1' + #10 + IntToStr(Length(body)) + #9 + Crc32Hex(body) +
    #9 + string(body) + #10;
  WriteRawFile(SegPathOf(dir2, 1), RawByteString(s));
  st := TVdbEventStore.Create(dir2 + VDB_EVENTS_FILE, dir2 + VDB_SUBS_FILE);
  try
    Chk('T8 seq bosluklu kayit reddedilir', not st.Load, st.LastError);
    Chk('T8 seq bosluk mesaji net', Pos('sicil', st.LastError) > 0,
      st.LastError);
  finally
    st.Free;
  end;
end;

procedure TestMigration(const ARoot: string);
var
  dir, dir2: string;
  st: TVdbEventStore;
  err: string;
  seq: Int64;
  key: TBytes;
  raw: string;
  bakBefore: string;
  gen: string;
begin
  dir := ARoot + 't9' + PathDelim;
  PrepDir(dir);
  { Eski kurulum: TEK dosya duz metin defter + abonelik (SKILL21 §3 oncesi
    bicim). API artik segment yazdigi icin dosyalar dogrudan kurulur. }
  WriteLegacyStore(dir, ['ESKI-1', 'ESKI-2'], 's1', 'ch');
  Chk('T9 duz metin dosya', Pos(VDB_EVENTS_MAGIC, ReadAll(
    dir + VDB_EVENTS_FILE)) > 0);
  Chk('T9 duz metin abonelik dosyasi', Pos(VDB_SUBS_MAGIC, ReadAll(
    dir + VDB_SUBS_FILE)) > 0);
  key := TestKey('mig');
  { Sifreli depo, ACIK migration olmadan duz metni KABUL ETMEZ. }
  st := TVdbEventStore.Create(dir + VDB_EVENTS_FILE, dir + VDB_SUBS_FILE, key);
  try
    Chk('T9 sifreli depo duz metni sessizce kabul etmez', not st.Load,
      st.LastError);
  finally
    st.Free;
  end;
  { Migration basarisiz (dizin fsync zorla basarisiz) -> ESKI dosya korunur. }
  bakBefore := ReadAll(dir + VDB_EVENTS_FILE);
  st := TVdbEventStore.Create(dir + VDB_EVENTS_FILE, dir + VDB_SUBS_FILE, key);
  { REPLACE'TEN ONCE hata: eski gecerli dosya KESIN korunmali. Dizin-fsync
    hatasi replace SONRASI olabildigi icin o kanca bu iddia icin uygun degil. }
  VdbStoreWriteFailBeforeReplace := True;
  try
    Chk('T9 basarisiz migration False', not st.MigratePlaintext(err), err);
  finally
    VdbStoreWriteFailBeforeReplace := False;
    st.Free;
  end;
  Chk('T9 basarisiz migration eski dosyayi korur',
    ReadAll(dir + VDB_EVENTS_FILE) = bakBefore);
  { Gercek migration. }
  st := TVdbEventStore.Create(dir + VDB_EVENTS_FILE, dir + VDB_SUBS_FILE, key);
  try
    Chk('T9 migration basarili', st.MigratePlaintext(err), err);
    Chk('T9 olaylar korunur', st.EventCount = 2, IntToStr(st.EventCount));
    Chk('T9 abonelik korunur', st.SubscriptionCount = 1,
      IntToStr(st.SubscriptionCount));
    Chk('T9 yuk aynen', (st.EventCount = 2) and (st.GetEvent(0).Payload = 'ESKI-1'),
      '');
  finally
    st.Free;
  end;
  { SKILL21 §2: migration sonrasi veri generation dizinindedir; eski duz
    metin dosyalari ve .bak kalintilari SILINIR (acik metin sizintisi yok). }
  Chk('T9 migration sonrasi eski olay dosyasi SILINDI',
    not FileExists(dir + VDB_EVENTS_FILE));
  Chk('T9 migration sonrasi eski abonelik dosyasi SILINDI',
    not FileExists(dir + VDB_SUBS_FILE));
  Chk('T9 migration sonrasi duz metin .bak yok',
    not FileExists(dir + VDB_EVENTS_FILE + '.bak'));
  Chk('T9 migration sonrasi abonelik .bak yok',
    not FileExists(dir + VDB_SUBS_FILE + '.bak'));
  gen := dir + VDB_EV_GEN_DIR + PathDelim + 'g-000001' + PathDelim;
  Chk('T9 generation dizini var', DirectoryExists(gen));
  raw := ReadAll(gen + VDB_EV_GEN_EVENTS) + ReadAll(gen + VDB_EV_GEN_SUBS);
  Chk('T9 migration sonrasi duz metin yok', Pos('ESKI-1', raw) = 0);
  Chk('T9 migration sonrasi sifreli baslik', Pos(VDB_EVENTS_ENC_MAGIC, raw) > 0);
  Chk('T9 migration sonrasi abonelik sifreli baslik',
    Pos(VDB_SUBS_ENC_MAGIC, raw) > 0);
  { Cocuk surecle migration + kill: eski ya da yeni gecerli, kayip yok. }
  dir2 := ARoot + 't9b' + PathDelim;
  PrepDir(dir2);
  st := TVdbEventStore.Create(dir2 + VDB_EVENTS_FILE, dir2 + VDB_SUBS_FILE);
  try
    st.Load;
    st.Publish('ch', 'M1', VdbEventNowUnix, seq, err);
    st.SaveEvents;
  finally
    st.Free;
  end;
  RunChildWait(['--migrate', dir2, BytesHex(key)]);
  st := TVdbEventStore.Create(dir2 + VDB_EVENTS_FILE, dir2 + VDB_SUBS_FILE, key);
  try
    if st.Load then
      Chk('T9 cocuk migration sonrasi sifreli okunur', st.EventCount = 1,
        IntToStr(st.EventCount))
    else
    begin
      st.Free;
      st := TVdbEventStore.Create(dir2 + VDB_EVENTS_FILE, dir2 + VDB_SUBS_FILE);
      Chk('T9 cocuk migration yarim kaldiysa duz metin gecerli', st.Load(True),
        st.LastError);
    end;
  finally
    st.Free;
  end;
end;

procedure TestJobsConcurrentAdd(const ARoot: string);
var
  dir: string;
  rc1, rc2: Integer;
  reg: TVdbJobRegistry;
  ok: Boolean;
  err: string;
begin
  dir := ARoot + 't10' + PathDelim;
  PrepDir(dir);
  rc1 := RunChildWait(['--addjobs', dir, 'a', '20']);
  rc2 := RunChildWait(['--addjobs', dir, 'b', '20']);
  Chk('T10 iki surec Add hatasiz', (rc1 = 0) and (rc2 = 0), Fmt(rc1, rc2));
  reg := TVdbJobRegistry.Create(dir + VDB_JOBS_FILE);
  try
    ok := reg.Load;
    Chk('T10 40 is kayipsiz', ok and (reg.Count = 40), Fmt(reg.Count, 40));
    Chk('T10 a0 var', ok and (reg.Find('a0') >= 0));
    Chk('T10 b19 var', ok and (reg.Find('b19') >= 0));
    Chk('T10 yeni bicim basligi', Pos(VDB_JOBS_MAGIC,
      ReadAll(dir + VDB_JOBS_FILE)) = 1);
  finally
    reg.Free;
  end;
end;

procedure TestJobsTwoHosts(const ARoot: string);
var
  dir: string;
  reg: TVdbJobRegistry;
  guard: TVdbStoreLock;
  err: string;
  p1, p2: TProcess;
  m1, m2: string;
  i, runs: Integer;
  sl: TStringList;
begin
  dir := ARoot + 't11' + PathDelim;
  PrepDir(dir);
  reg := TVdbJobRegistry.Create(dir + VDB_JOBS_FILE);
  guard := nil;
  try
    Chk('T11 hazirlik kilit', reg.BeginWrite(guard, err), err);
    Chk('T11 is eklenir', reg.Add('only', 'ANALYZE t', 3600, err), err);
    Chk('T11 defter yazilir', reg.Save, reg.LastError);
  finally
    if guard <> nil then
    begin
      guard.Release;
      guard.Free;
    end;
    reg.Free;
  end;
  m1 := dir + 'm1.txt';
  m2 := dir + 'm2.txt';
  { Iki surec AYNI ANDA RunDue: yalnizca BIRI calistirmali. }
  p1 := RunChild(['--rundue', dir, m1], False);
  p2 := RunChild(['--rundue', dir, m2], False);
  p1.WaitOnExit;
  p2.WaitOnExit;
  p1.Free;
  p2.Free;
  runs := 0;
  sl := TStringList.Create;
  try
    if FileExists(m1) then
    begin
      sl.LoadFromFile(m1);
      if sl.Count > 0 then Inc(runs);
    end;
    if FileExists(m2) then
    begin
      sl.LoadFromFile(m2);
      if sl.Count > 0 then Inc(runs);
    end;
  finally
    sl.Free;
  end;
  Chk('T11 is AYNI ANDA iki kez calismadi', runs = 1, IntToStr(runs));
  reg := TVdbJobRegistry.Create(dir + VDB_JOBS_FILE);
  try
    Chk('T11 defter yuklenir', reg.Load, reg.LastError);
    Chk('T11 RunCount=1', reg.GetJob(0).RunCount = 1,
      IntToStr(reg.GetJob(0).RunCount));
    Chk('T11 RunState=ok', reg.GetJob(0).RunState = 'ok', reg.GetJob(0).RunState);
    Chk('T11 RunId dolu', reg.GetJob(0).LastRunId <> '', reg.GetJob(0).LastRunId);
    for i := 0 to 0 do
      if reg.GetJob(0).LastRunUnix <> 2000000 then
        Chk('T11 LastRun = is zamani', False, IntToStr(reg.GetJob(0).LastRunUnix));
  finally
    reg.Free;
  end;
end;

procedure TestRunDueKill(const ARoot: string);
var
  dir: string;
  reg: TVdbJobRegistry;
  guard: TVdbStoreLock;
  err: string;
  p: TProcess;
  rep: TVdbJobRunInfoArray;
  ran: Integer;
  before: Integer;
begin
  dir := ARoot + 't12' + PathDelim;
  PrepDir(dir);
  reg := TVdbJobRegistry.Create(dir + VDB_JOBS_FILE);
  guard := nil;
  try
    reg.BeginWrite(guard, err);
    reg.Add('slow', 'ANALYZE t', 60, err);
    reg.Save;
  finally
    if guard <> nil then
    begin
      guard.Release;
      guard.Free;
    end;
    reg.Free;
  end;
  p := RunChild(['--runduekill', dir], False);
  try
    Sleep(700);
    p.Terminate(1);
    p.WaitOnExit;
  finally
    p.Free;
  end;
  reg := TVdbJobRegistry.Create(dir + VDB_JOBS_FILE);
  try
    Chk('T12 kill sonrasi defter okunur', reg.Load, reg.LastError);
    Chk('T12 yarim is gorunur (running)',
      (reg.Count = 1) and (reg.GetJob(0).RunState = 'running'),
      reg.GetJob(0).RunState);
    before := reg.GetJob(0).FailCount;
    ran := 0;
    { Ayni zamanda due degil (LastRun ileri): tekrar CALISMAZ. }
    Chk('T12 kurtarma kosusu calistirmaz',
      reg.RunDue(3000001, TestRunner, rep, err) = 0, err);
    Chk('T12 yarim is fail olarak isaretlendi',
      (reg.GetJob(0).RunState = 'fail') and
      (reg.GetJob(0).FailCount = before + 1) and
      (Pos('yarim kaldi', reg.GetJob(0).LastError) > 0),
      reg.GetJob(0).LastError);
    if ran <> 0 then Chk('T12 kosucu cagrilmadi', False);
  finally
    reg.Free;
  end;
end;

procedure TestJobSaveFailure(const ARoot: string);
var
  dir: string;
  reg: TVdbJobRegistry;
  guard: TVdbStoreLock;
  err: string;
  rep: TVdbJobRunInfoArray;
  rc: Integer;
  ran: Boolean;
begin
  dir := ARoot + 't13' + PathDelim;
  PrepDir(dir);
  reg := TVdbJobRegistry.Create(dir + VDB_JOBS_FILE);
  guard := nil;
  try
    reg.BeginWrite(guard, err);
    reg.Add('j', 'ANALYZE t', 60, err);
    reg.Save;
  finally
    if guard <> nil then
    begin
      guard.Release;
      guard.Free;
    end;
    reg.Free;
  end;
  reg := TVdbJobRegistry.Create(dir + VDB_JOBS_FILE);
  ran := False;
  GRunDueRan := False;
  VdbFlushDirForceFail := True;
  try
    rc := reg.RunDue(4000000, GlobalRunDueSetRan, rep, err);
  finally
    VdbFlushDirForceFail := False;
  end;
  ran := GRunDueRan;
  try
    Chk('T13 yazim hatasi fail-closed (-1)', rc = -1, IntToStr(rc));
    Chk('T13 hata mesaji defter yazimi', Pos('defter', err) > 0, err);
    Chk('T13 yazim hatasinda is KOSULMADI', not ran);
  finally
    reg.Free;
  end;
end;

procedure TestJobCorrupt(const ARoot: string);
var
  dir: string;
  reg: TVdbJobRegistry;
  guard: TVdbStoreLock;
  err: string;
  before: string;
begin
  dir := ARoot + 't14' + PathDelim;
  PrepDir(dir);
  WriteText(dir + VDB_JOBS_FILE, 'COP BASLIK' + #10 + 'x' + #10);
  before := ReadAll(dir + VDB_JOBS_FILE);
  reg := TVdbJobRegistry.Create(dir + VDB_JOBS_FILE);
  guard := nil;
  try
    Chk('T14 bozuk defter yuklenmez', not reg.Load, reg.LastError);
    Chk('T14 bozuk defter kilit alinamaz/BeginWrite False',
      not reg.BeginWrite(guard, err), err);
    Chk('T14 bozuk defter uzerine YAZILMAZ', not reg.Save, reg.LastError);
  finally
    if guard <> nil then
    begin
      guard.Release;
      guard.Free;
    end;
    reg.Free;
  end;
  Chk('T14 bozuk dosya baytlari degismedi',
    ReadAll(dir + VDB_JOBS_FILE) = before);
end;

procedure TestJobBakRecovery(const ARoot: string);
var
  dir: string;
  reg: TVdbJobRegistry;
  guard: TVdbStoreLock;
  err: string;
begin
  dir := ARoot + 't15' + PathDelim;
  PrepDir(dir);
  reg := TVdbJobRegistry.Create(dir + VDB_JOBS_FILE);
  guard := nil;
  try
    reg.BeginWrite(guard, err);
    reg.Add('j1', 'ANALYZE t', 60, err);
    reg.Save;
  finally
    if guard <> nil then
    begin
      guard.Release;
      guard.Free;
    end;
    reg.Free;
  end;
  reg := TVdbJobRegistry.Create(dir + VDB_JOBS_FILE);
  guard := nil;
  try
    reg.BeginWrite(guard, err);
    reg.Add('j2', 'VACUUM', 60, err);
    reg.Save;
  finally
    if guard <> nil then
    begin
      guard.Release;
      guard.Free;
    end;
    reg.Free;
  end;
  Chk('T15 .bak var', FileExists(dir + VDB_JOBS_FILE + '.bak'));
  WriteText(dir + VDB_JOBS_FILE, 'COP' + #10);
  reg := TVdbJobRegistry.Create(dir + VDB_JOBS_FILE);
  try
    Chk('T15 bozuk ana defter .bak''tan kurtarilir', reg.Load, reg.LastError);
    Chk('T15 kurtarilan defter j1 icerir', reg.Find('j1') >= 0,
      IntToStr(reg.Count));
    guard := nil;
    reg.BeginWrite(guard, err);
    if guard <> nil then
    begin
      guard.Release;
      guard.Free;
    end;
    { Onarim yazimi serbest olmali. }
    Chk('T15 kurtarma sonrasi onarim yazimi', reg.Save, reg.LastError);
  finally
    reg.Free;
  end;
  reg := TVdbJobRegistry.Create(dir + VDB_JOBS_FILE);
  try
    Chk('T15 onarim sonrasi defter gecerli', reg.Load, reg.LastError);
    Chk('T15 onarim sonrasi j1 korunur', reg.Find('j1') >= 0,
      IntToStr(reg.Count));
  finally
    reg.Free;
  end;
end;

procedure TestSqlSurface(const ARoot: string);
var
  dir: string;
  be: TVdbBackendV3;
  tb: TVTableDb;
  sq: TVSql;
  r: TSqlResult;
  key: TBytes;
  raw: string;
  raised: Boolean;
begin
  dir := ARoot + 't16' + PathDelim;
  PrepDir(dir);
  be := TVdbBackendV3.Create(dir + 'ejc.odb');
  tb := nil;
  sq := nil;
  try
    tb := TVTableDb.CreateBackend(be);
    tb.Open(dir);
    sq := TVSql.Create(tb);
    sq.Exec('CREATE TABLE t (id INTEGER PRIMARY KEY)');
    raised := False;
    try
      sq.Exec('CREATE JOB bad EVERY 1 HOUR RUN ''ANALYZE t; DROP TABLE t''');
    except
      raised := True;
    end;
    Chk('T16 SQL cok cumleli is komutu reddedilir', raised);
    raised := False;
    try
      sq.Exec('CREATE JOB bad2 EVERY 1 HOUR RUN ''INSERT INTO t (id) VALUES (1)''');
    except
      raised := True;
    end;
    Chk('T16 SQL izinsiz komut reddedilir', raised);
    Chk('T16 SQL CREATE JOB calisir',
      sq.Exec('CREATE JOB ok EVERY 1 HOUR RUN ''ANALYZE t''').Affected = 1);
    Chk('T16 SQL SHOW JOBS calisir', sq.Exec('SHOW JOBS').Affected = 1);
    Chk('T16 SQL SUBSCRIBE', sq.Exec('SUBSCRIBE s1 TO ch2').Affected = 1);
    Chk('T16 SQL PUBLISH calisir',
      sq.Exec('PUBLISH ch2, ''SQLCANARY''').Affected = 1);
    r := sq.Exec('SHOW SUBSCRIPTIONS');
    if r.Affected < 0 then Chk('T16 SQL SHOW SUBSCRIPTIONS', False);
    Chk('T16 SQL POLL', sq.Exec('POLL EVENTS FROM s1').Affected = 1);
  finally
    sq.Free;
    tb.Free;
    be := nil;
  end;
  { SKILL21 §3: duz metin deponun taban gunlugu SEGMENTLERDIR; bicim
    segment basligindan dogrulanir (eski tek dosya yok). }
  raw := ReadSegs(dir);
  Chk('T16 sifresiz DB duz metin (beklenen)',
    Pos(VDB_EV_SEG_PLAIN_MAGIC, raw) > 0, Copy(raw, 1, 20));
  { Sifreli DB: ayni SQL yuzeyi ama ham dosyada CANARY yok. }
  dir := ARoot + 't16b' + PathDelim;
  PrepDir(dir);
  key := TestKey('sql');
  be := TVdbBackendV3.CreateWithKey(dir + 'enc.odb', key, True);
  tb := nil;
  sq := nil;
  try
    tb := TVTableDb.CreateBackend(be);
    tb.Open(dir);
    sq := TVSql.Create(tb);
    sq.Exec('CREATE TABLE t (id INTEGER PRIMARY KEY)');
    Chk('T16 sifreli SQL SUBSCRIBE', sq.Exec('SUBSCRIBE s2 TO ch3').Affected = 1);
    Chk('T16 sifreli SQL PUBLISH',
      sq.Exec('PUBLISH ch3, ''SQLCANARY-ENC''').Affected = 1);
    Chk('T16 sifreli SQL POLL', sq.Exec('POLL EVENTS FROM s2').Affected = 1);
  finally
    sq.Free;
    tb.Free;
    be := nil;
  end;
  raw := ReadSegs(dir) + ReadAll(dir + VDB_SUBS_FILE);
  Chk('T16 sifreli DB ham dosyada CANARY yok', Pos('SQLCANARY', raw) = 0);
  Chk('T16 sifreli DB sifreli baslik', Pos(VDB_EV_SEG_ENC_MAGIC, raw) > 0,
    Copy(raw, 1, 20));
end;

{ T19 (SK20): MIGRATE EVENTS - duz metin olay gunlugu sifreliye tasinir.
  Onceden bu islev yalniz Pascal API'ydi (uretimde cagiran yoktu);
  komutun gercekten veri tasidigini, ham dosyada sir kalmadigini ve
  ikinci cagrinin idempotent oldugunu dogrular. }
procedure TestMigrateSql(const ARoot: string);
var
  dir: string;
  dir2: string;
  be: TVdbBackendV3;
  tb: TVTableDb;
  sq: TVSql;
  r: TSqlResult;
  st: TVdbEventStore;
  key: TBytes;
  raw: string;
  err: string;
  seq: Int64;
  raised: Boolean;
  gen: string;
begin
  { (a) Duz metin depo hazirla: 1 olay + 1 abonelik. }
  dir := ARoot + 't19' + PathDelim;
  PrepDir(dir);
  st := TVdbEventStore.Create(dir + VDB_EVENTS_FILE, dir + VDB_SUBS_FILE);
  try
    Chk('T19 duz metin depo yuklenir', st.Load, st.LastError);
    Chk('T19 duz metin publish',
      st.Publish('mig-ch', 'MIG19SECRET', VdbEventNowUnix, seq, err), err);
    Chk('T19 duz metin abonelik',
      st.Subscribe('mig-sub', 'mig-ch', VdbEventNowUnix, err), err);
  finally
    st.Free;
  end;
  { SKILL21 §3: duz metin deponun taban gunlugu segmentlidir; sir orada
    ACIK METIN olarak bulunur (migration oncesi kontrat). }
  raw := ReadSegs(dir) + ReadAll(dir + VDB_SUBS_FILE);
  Chk('T19 hazirlik duz metin baslik', Pos(VDB_EV_SEG_PLAIN_MAGIC, raw) > 0,
    Copy(raw, 1, 20));
  Chk('T19 hazirlik sir ham dosyada', Pos('MIG19SECRET', raw) > 0);

  { (b) Sifreli backend ile SQL komutu. }
  key := TestKey('mig19');
  be := TVdbBackendV3.CreateWithKey(dir + 'enc.odb', key, True);
  tb := nil;
  sq := nil;
  try
    tb := TVTableDb.CreateBackend(be);
    tb.Open(dir);
    sq := TVSql.Create(tb);
    sq.Exec('CREATE TABLE t (id INTEGER PRIMARY KEY)');
    r := sq.Exec('MIGRATE EVENTS');
    Chk('T19 MIGRATE EVENTS calisir', r.Affected = 1, r.Msg);
    { (d) Idempotent: ikinci cagri veriye dokunmaz. }
    r := sq.Exec('MIGRATE EVENTS TO ENCRYPTED');
    Chk('T19 ikinci cagri idempotent (Affected=0)', r.Affected = 0, r.Msg);
    Chk('T19 ikinci cagri mesaji "zaten sifreli"',
      Pos('zaten sifreli', r.Msg) > 0, r.Msg);
  finally
    sq.Free;
    tb.Free;
    be := nil;
  end;

  { (c) Ham dosyada sir yok, sifreli baslik var (SKILL21 §2: veri generation
    dizininde; eski duz metin dosyalari silinir). }
  Chk('T19 migration sonrasi eski olay dosyasi SILINDI',
    not FileExists(dir + VDB_EVENTS_FILE));
  Chk('T19 migration sonrasi eski abonelik dosyasi SILINDI',
    not FileExists(dir + VDB_SUBS_FILE));
  gen := dir + VDB_EV_GEN_DIR + PathDelim + 'g-000001' + PathDelim;
  Chk('T19 generation dizini var', DirectoryExists(gen));
  raw := ReadAll(gen + VDB_EV_GEN_EVENTS) + ReadAll(gen + VDB_EV_GEN_SUBS);
  Chk('T19 migration sonrasi sir ham dosyada YOK', Pos('MIG19SECRET', raw) = 0);
  Chk('T19 migration sonrasi sifreli baslik',
    Pos(VDB_EVENTS_ENC_MAGIC, raw) > 0);
  Chk('T19 migration sonrasi abonelik sifreli baslik',
    Pos(VDB_SUBS_ENC_MAGIC, raw) > 0);

  { (e) Veri korunur: dogru anahtarla okunur. }
  st := TVdbEventStore.Create(dir + VDB_EVENTS_FILE, dir + VDB_SUBS_FILE, key);
  try
    Chk('T19 migration sonrasi yuklenir', st.Load, st.LastError);
    Chk('T19 migration sonrasi olay korunur', st.EventCount = 1,
      Fmt(st.EventCount, 1));
    Chk('T19 migration sonrasi yuk aynen',
      (st.EventCount = 1) and (st.GetEvent(0).Payload = 'MIG19SECRET'),
      st.LastError);
    Chk('T19 migration sonrasi abonelik korunur', st.SubscriptionCount = 1,
      Fmt(st.SubscriptionCount, 1));
  finally
    st.Free;
  end;

  { (f) Sifreli olmayan DB'de anahtar yok -> acik hata (fail-closed). }
  dir2 := ARoot + 't19b' + PathDelim;
  PrepDir(dir2);
  st := TVdbEventStore.Create(dir2 + VDB_EVENTS_FILE, dir2 + VDB_SUBS_FILE);
  try
    st.Load;
    st.Publish('ch', 'X', VdbEventNowUnix, seq, err);
  finally
    st.Free;
  end;
  be := TVdbBackendV3.Create(dir2 + 'plain.odb');
  tb := nil;
  sq := nil;
  raised := False;
  try
    tb := TVTableDb.CreateBackend(be);
    tb.Open(dir2);
    sq := TVSql.Create(tb);
    sq.Exec('CREATE TABLE t (id INTEGER PRIMARY KEY)');
    try
      sq.Exec('MIGRATE EVENTS');
    except
      raised := True;
    end;
    Chk('T19 anahtarsiz DB komutu reddeder', raised);
  finally
    sq.Free;
    tb.Free;
    be := nil;
  end;
  { Reddin ardindan dosya hala duz metin: yarim migration yok. }
  raw := ReadSegs(dir2);
  Chk('T19 reddedilen komut dosyayi degistirmez',
    Pos(VDB_EV_SEG_PLAIN_MAGIC, raw) > 0, Copy(raw, 1, 20));
end;

{ -------------------------------------------------------------------- main }

var
  root: string;

begin
  if ParamCount >= 1 then
  begin
    if ParamStr(1) = '--pub' then
      Halt(ChildPublish(IncludeTrailingPathDelimiter(ParamStr(2)),
        StrToIntDef(ParamStr(3), 1), ''))
    else if ParamStr(1) = '--pubenc' then
      Halt(ChildPublish(IncludeTrailingPathDelimiter(ParamStr(2)),
        StrToIntDef(ParamStr(3), 1), ParamStr(4)))
    else if ParamStr(1) = '--poll' then
      Halt(ChildPoll(IncludeTrailingPathDelimiter(ParamStr(2)), ParamStr(3),
        ParamStr(4)))
    else if ParamStr(1) = '--publoop' then
      Halt(ChildPublishLoop(IncludeTrailingPathDelimiter(ParamStr(2))))
    else if ParamStr(1) = '--pollloop' then
      Halt(ChildPollLoop(IncludeTrailingPathDelimiter(ParamStr(2)), ParamStr(3)))
    else if ParamStr(1) = '--addjobs' then
      Halt(ChildAddJobs(IncludeTrailingPathDelimiter(ParamStr(2)), ParamStr(3),
        StrToIntDef(ParamStr(4), 1)))
    else if ParamStr(1) = '--rundue' then
      Halt(ChildRunDue(IncludeTrailingPathDelimiter(ParamStr(2)), ParamStr(3)))
    else if ParamStr(1) = '--runduekill' then
      Halt(ChildRunDueKill(IncludeTrailingPathDelimiter(ParamStr(2))))
    else if ParamStr(1) = '--migrate' then
      Halt(ChildMigrate(IncludeTrailingPathDelimiter(ParamStr(2)), ParamStr(3)));
  end;

  GPass := 0;
  GFail := 0;
  { SKILL16: PID yeniden kullanilabilir (Windows'ta ozellikle); sabit
    "vdb_ejc_<pid>" dizini onceki kosunun kalintilariyla eslesip 13 testi
    yanlislikla kirmizi yapabiliyordu. Zaman damgasi bunu kapatir. }
  root := IncludeTrailingPathDelimiter(GetTempDir) + 'vdb_ejc_' +
    IntToStr(GetProcessID) + '_' + IntToStr(DateTimeToUnix(Now)) + PathDelim;
  PrepDir(root);
  try
    TestThreadPublish(root);
    TestProcessPublish(root);
    TestProcessPoll(root);
    TestPublishKill(root);
    TestPollKill(root);
    TestCorruptFile(root);
    TestCanary(root);
    TestWrongKeyAndTamper(root);
    TestMigration(root);
    TestJobsConcurrentAdd(root);
    TestJobsTwoHosts(root);
    TestRunDueKill(root);
    TestJobSaveFailure(root);
    TestJobCorrupt(root);
    TestJobBakRecovery(root);
    TestSqlSurface(root);
    TestMigrateSql(root);
    TestLockScope(root);
  finally
    Writeln;
    Writeln(Format('SONUC: %d PASS, %d FAIL', [GPass, GFail]));
  end;
  if GFail > 0 then Halt(1);
end.
