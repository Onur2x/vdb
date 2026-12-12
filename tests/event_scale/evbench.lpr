program evbench;
{ SKILL21 §3 - ADIM 1: OLCME (segment kodu yazmadan once).
  Mevcut tek-dosya olay gunlugunun maliyetini olcer:
    - PUBLISH her cagride TUM gunlugu okuyup TUM gunlugu yeniden yaziyor.
    - Olculen: yukleme (restart recovery), publish gecikmesi p50/p95/p99,
      publish basina yazilan bayt, write amplification, surec bellegi,
      hiz fazinda gerceklesen hiz, paralel publisher davranisi ve
      tahmini kilit beklemesi.
  Uretim koduna test kancasi EKLENMEZ; her sey genel API + dosya boyutu
  uzerinden olculur.
  Cikti: <outdir>/evbench.csv (virgullu) + stdout ozeti.
  Kullanim: evbench [outdir]   (varsayilan: gecerli dizin) }
{$mode delphi}{$H+}
uses
  {$IFDEF UNIX}cthreads,{$ENDIF}
  {$IFDEF MSWINDOWS}Windows,{$ENDIF}
  SysUtils, Classes, DateUtils, DynLibs,
  VDbEvents, VDbSync;

const
  CSV_NAME = 'evbench.csv';
  SAMPLE_COUNT = 20;        { boyut fazinda publish orneklemi }
  RATE_SECONDS = 5;         { hiz fazi suresi (saniye) }
  RATE_BASE_N = 10000;      { hiz ve paralel fazlarinda taban gunluk boyu }
  PAR_BASE_N = 10000;
  PAR_PER_THREAD = 20;      { paralel fazda thread basina publish }

type
  TDoubleArr = array of Double;

  { Her thread KENDI TVdbEventStore ornegini kullanir: es zamanlilik
    dosya kilidi uzerinden olculur (paylasilan nesne veri yarisi olurdu). }
  TPublishThread = class(TThread)
  private
    FDir: string;
    FKey: TBytes;
    FCount: Integer;
    FOk, FFail: Integer;
    FSumMs, FMaxMs: Double;
  protected
    procedure Execute; override;
  public
    constructor Create(const ADir: string; const AKey: TBytes; ACount: Integer);
    property Ok: Integer read FOk;
    property Fail: Integer read FFail;
    property SumMs: Double read FSumMs;
    property MaxMs: Double read FMaxMs;
  end;

var
  GCSV: TStringList;
  GPass, GFail: Integer;
  GOutDir: string;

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

{ Mikrosaniye alti cozunurluklu, platformdan bagimsiz saat (ms). }
function NowMs: Double;
begin
  Result := Now * MSecsPerDay;
end;

function FmtF(AValue: Double): string;
begin
  Result := FormatFloat('0.###', AValue);
end;

{ EvBench'de uretim Esc'i kullanilamiyor (unit icinde). Ayni sozlesme:
  %, TAB, CR, LF kacislanir. }
function EscText(const S: string): string;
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
      #9: Result := Result + '%T';
      #13: Result := Result + '%R';
      #10: Result := Result + '%N';
    else
      Result := Result + c;
    end;
  end;
end;

function MakePayload(AIndex: Integer): string;
begin
  Result := 'p' + IntToStr(AIndex) + '-' + StringOfChar('x', 40);
end;

function MakeChannel(AIndex: Integer): string;
begin
  Result := 'bench' + IntToStr(AIndex mod 8);
end;

procedure PrepDir(const ADir: string);
var
  sr: TSearchRec;
  r: Integer;
  p: string;
begin
  if DirectoryExists(ADir) then
  begin
    p := IncludeTrailingPathDelimiter(ADir);
    r := FindFirst(p + '*', faAnyFile, sr);
    while r = 0 do
    begin
      try
        if (sr.Name <> '.') and (sr.Name <> '..') then
        begin
          FileSetAttr(p + sr.Name, faAnyFile and not faReadOnly);
          SysUtils.DeleteFile(p + sr.Name);
        end;
      finally
        r := FindNext(sr);
      end;
    end;
    FindClose(sr);
  end;
  ForceDirectories(ADir);
end;

function FileSizeOf(const APath: string): Int64;
var
  sr: TSearchRec;
begin
  Result := 0;
  if FindFirst(APath, faAnyFile, sr) = 0 then
  begin
    Result := sr.Size;
    FindClose(sr);
  end;
end;

{ Gercek calisma kumesi (Windows) / RSS (Unix). Windows'ta deger
  PROCESS_MEMORY_COUNTERS.WorkingSetSize'dir; Unix'te /proc/self/status
  VmRSS. Ikisi de KB. }
function ProcRssKB: Int64;
{$IFDEF UNIX}
var
  sl: TStringList;
  i: Integer;
  ln: string;
{$ENDIF}
{$IFDEF MSWINDOWS}
type
  TPMC = record
    cb: DWORD;
    PageFaultCount: DWORD;
    PeakWorkingSetSize: PtrUInt;
    WorkingSetSize: PtrUInt;
    QuotaPeakPagedPoolUsage: PtrUInt;
    QuotaPagedPoolUsage: PtrUInt;
    QuotaPeakNonPagedPoolUsage: PtrUInt;
    QuotaNonPagedPoolUsage: PtrUInt;
    PagefileUsage: PtrUInt;
    PeakPagefileUsage: PtrUInt;
  end;
  TGetProcMem = function(hProcess: THandle; var pmc: TPMC;
    cb: DWORD): LongBool; stdcall;
var
  lib: TLibHandle;
  fn: Pointer;
  proc: TGetProcMem;
  pmc: TPMC;
{$ENDIF}
begin
  Result := 0;
  {$IFDEF UNIX}
  sl := TStringList.Create;
  try
    try
      sl.LoadFromFile('/proc/self/status');
    except
      Exit;
    end;
    for i := 0 to sl.Count - 1 do
    begin
      ln := sl[i];
      if Pos('VmRSS:', ln) = 1 then
      begin
        ln := Trim(Copy(ln, Length('VmRSS:') + 1, MaxInt));
        ln := Trim(StringReplace(ln, 'kB', '', [rfReplaceAll]));
        Result := StrToInt64Def(ln, 0);
        Exit;
      end;
    end;
  finally
    sl.Free;
  end;
  {$ENDIF}
  {$IFDEF MSWINDOWS}
  lib := LoadLibrary('kernel32.dll');
  fn := nil;
  if lib <> NilHandle then
    fn := GetProcedureAddress(lib, 'K32GetProcessMemoryInfo');
  if fn = nil then
  begin
    if lib <> NilHandle then FreeLibrary(lib);
    lib := LoadLibrary('psapi.dll');
    if lib = NilHandle then Exit;
    fn := GetProcedureAddress(lib, 'GetProcessMemoryInfo');
  end;
  if fn = nil then Exit;
  proc := TGetProcMem(fn);
  FillChar(pmc, SizeOf(pmc), 0);
  pmc.cb := SizeOf(pmc);
  if proc(GetCurrentProcess, pmc, SizeOf(pmc)) then
    Result := Int64(pmc.WorkingSetSize) div 1024;
  {$ENDIF}
end;

{ Duz metin gunlugu dogrudan yazar (tohum). Uretim bicimi:
  VDBEVENTS 1 + "seq \t esc(channel) \t published \t esc(payload)". }
function SeedLog(const APath: string; ACount: Integer): Boolean;
var
  sl: TStringList;
  i: Integer;
  err: string;
begin
  Result := False;
  sl := TStringList.Create;
  try
    sl.Add(VDB_EVENTS_MAGIC);
    for i := 1 to ACount do
      sl.Add(IntToStr(i) + #9 + EscText(MakeChannel(i)) + #9 +
        IntToStr(1000 + i div 1000) + #9 + EscText(MakePayload(i)));
    Result := VDbStoreWriteLines(APath, sl, err);
    if not Result then
      Writeln('  ! tohum yazilamadi: ', err);
  finally
    sl.Free;
  end;
end;

function NewStore(const ADir: string): TVdbEventStore;
begin
  Result := TVdbEventStore.Create(IncludeTrailingPathDelimiter(ADir) +
    VDB_EVENTS_FILE, IncludeTrailingPathDelimiter(ADir) + VDB_SUBS_FILE, nil);
end;

{ SKILL21 §3: taban gunlugun diskte kapladigi toplam bayt = segmentler.
  Eski tek dosya okuma yolunda kullanilirsa yalniz segmentler sayilir. }
function SegBytes(const ADir: string): Int64;
var
  sr: TSearchRec;
  rc: Integer;
  p: string;
begin
  Result := 0;
  p := IncludeTrailingPathDelimiter(ADir);
  rc := FindFirst(p + 'seg-*.vlog', faAnyFile, sr);
  if rc = 0 then
  begin
    repeat
      if (sr.Attr and faDirectory) = 0 then
        Inc(Result, sr.Size);
    until FindNext(sr) <> 0;
    FindClose(sr);
  end;
end;

procedure SortArr(var A: TDoubleArr);
var
  i, j: Integer;
  t: Double;
begin
  for i := 1 to High(A) do
  begin
    t := A[i];
    j := i - 1;
    while (j >= 0) and (A[j] > t) do
    begin
      A[j + 1] := A[j];
      Dec(j);
    end;
    A[j + 1] := t;
  end;
end;

function Pct(const A: TDoubleArr; APercent: Double): Double;
var
  idx: Integer;
begin
  Result := 0;
  if Length(A) = 0 then Exit;
  idx := Round((Length(A) - 1) * APercent / 100.0);
  if idx < 0 then idx := 0;
  if idx > High(A) then idx := High(A);
  Result := A[idx];
end;

procedure Csv(const APhase: string; AN: Integer; const AItem: string;
  AValue: Double);
begin
  GCSV.Add(Format('%s,%d,%s,%s', [APhase, AN, AItem, FmtF(AValue)]));
end;

{ ------------------------------------------------------------ boyut fazi }
procedure PhaseSizes(const ABase: string);
const
  SIZES: array[0..3] of Integer = (1000, 10000, 50000, 100000);
var
  si, i, okCount, failCount, n: Integer;
  dir, evPath, subsPath: string;
  st: TVdbEventStore;
  seq: Int64;
  err: string;
  t0, t1: Double;
  loadMs, firstMs: Double;
  lat: TDoubleArr;
  fileBefore, fileAfter: Int64;
  segBefore, segAfter: Int64;
  amp, logical, rss, perPub: Double;
  newLineBytes: Int64;
begin
  for si := Low(SIZES) to High(SIZES) do
  begin
    n := SIZES[si];
    dir := IncludeTrailingPathDelimiter(ABase) + 'size_' + IntToStr(n);
    PrepDir(dir);
    evPath := IncludeTrailingPathDelimiter(dir) + VDB_EVENTS_FILE;
    subsPath := IncludeTrailingPathDelimiter(dir) + VDB_SUBS_FILE;
    if not SeedLog(evPath, n) then
    begin
      Chk('S' + IntToStr(n) + ' tohum yazildi', False, evPath);
      Continue;
    end;
    Chk('S' + IntToStr(n) + ' tohum yazildi',
      FileSizeOf(evPath) > 0, IntToStr(FileSizeOf(evPath)));

    { Yeni store: acilis = restart recovery (Load diski okur + decrypt +
      tum kayitlari parse eder). }
    st := TVdbEventStore.Create(evPath, subsPath, nil);
    try
      t0 := NowMs;
      if not st.Load then
      begin
        Chk('S' + IntToStr(n) + ' yukleme basarili', False, st.LastError);
        Continue;
      end;
      t1 := NowMs;
      loadMs := t1 - t0;
      Chk('S' + IntToStr(n) + ' yukleme basarili', True);
      Chk('S' + IntToStr(n) + ' yuklemede ' + IntToStr(n) + ' olay',
        st.EventCount = n, IntToStr(st.EventCount));
      Csv('size', n, 'load_ms', loadMs);
      Csv('size', n, 'events_after_load', st.EventCount);
      rss := ProcRssKB;
      Csv('size', n, 'rss_kb_after_load', rss);

      SetLength(lat, SAMPLE_COUNT);
      okCount := 0;
      failCount := 0;
      fileBefore := FileSizeOf(evPath);
      { Isinma publish'i: eski tek dosyadan segmentlere gecis (tek seferlik,
        O(N) tasima). Steady-state olcumu bundan SONRA baslar. }
      t0 := NowMs;
      firstMs := -1;
      if st.Publish(MakeChannel(n), MakePayload(n), 1999, seq, err) then
        firstMs := NowMs - t0
      else
        firstMs := -1;
      Csv('size', n, 'warmup_migration_ms', firstMs);
      segBefore := SegBytes(dir);
      for i := 0 to SAMPLE_COUNT - 1 do
      begin
        logical := Length(MakePayload(n + i)) +
          Length(MakeChannel(n + i)) + 20;
        newLineBytes := Round(logical);
        t0 := NowMs;
        if st.Publish(MakeChannel(n + i), MakePayload(n + i), 2000 + i,
          seq, err) then
        begin
          lat[okCount] := NowMs - t0;
          Inc(okCount);
        end
        else
        begin
          lat[SAMPLE_COUNT - 1 - failCount] := NowMs - t0;
          Inc(failCount);
        end;
      end;
      SortArr(lat);
      fileAfter := FileSizeOf(evPath);
      segAfter := SegBytes(dir);
      Chk('S' + IntToStr(n) + ' publish denemeleri olculdu',
        okCount + failCount = SAMPLE_COUNT,
        IntToStr(okCount) + '+' + IntToStr(failCount));

      Csv('size', n, 'publish_ok', okCount);
      Csv('size', n, 'publish_rejected', failCount);
      Csv('size', n, 'publish_p50_ms', Pct(lat, 50));
      Csv('size', n, 'publish_p95_ms', Pct(lat, 95));
      Csv('size', n, 'publish_p99_ms', Pct(lat, 99));
      Csv('size', n, 'publish_max_ms', Pct(lat, 100));
      Csv('size', n, 'publish_first_ms', firstMs);
      Csv('size', n, 'legacy_file_bytes', fileAfter);
      Csv('size', n, 'seg_bytes_after', segAfter);
      newLineBytes := Length(MakePayload(n)) + Length(MakeChannel(n)) + 20;
      if okCount > 0 then
      begin
        { SKILL21 §3: PUBLISH append-only. Ilk publish eski tek dosyayi
          segmentlere TASIR (tek seferlik O(N)); steady-state yazim yalniz
          eklenen kayit kadardir. Yazma amplifikasyonu bu yuzden
          (segment farki / mantiksal bayt). }
        perPub := (segAfter - segBefore) * 1.0 / okCount;
        amp := perPub / newLineBytes;
        Csv('size', n, 'bytes_written_per_publish', perPub);
        Csv('size', n, 'write_amplification', amp);
        Csv('size', n, 'logical_bytes_per_event', newLineBytes);
        Writeln(Format('  N=%-6d yukleme %8.1f ms | ilk publish (tasima) ' +
          '%7.1f ms | steady p50 %6.1f ms p95 %6.1f ms | segment %8.1f KB | ' +
          'amp x%.2f | RSS %6.0f KB',
          [n, loadMs, firstMs, Pct(lat, 50), Pct(lat, 95), segAfter / 1024.0,
           amp, rss]));
      end
      else
        Writeln(Format('  N=%-6d yukleme %8.1f ms | publish REDDEDILDI (%d/%d) ' +
          'ORT %8.1f ms | segment %8.1f KB | RSS %6.0f KB',
          [n, loadMs, failCount, SAMPLE_COUNT, Pct(lat, 50), segAfter / 1024.0,
           rss]));
      { Yayin sonrasi bellek (liste buyudu). }
      Csv('size', n, 'rss_kb_after_publish', ProcRssKB);
    finally
      st.Free;
    end;
  end;
end;

{ --------------------------------------------------------------- hiz fazi }
procedure PhaseRate(const ABase: string; ARate: Integer);
var
  dir, evPath, subsPath: string;
  st: TVdbEventStore;
  seq: Int64;
  err: string;
  t0, t1, target, now2, waitMs: Double;
  i, sent: Integer;
  lat: TDoubleArr;
  intervalMs, totalMs, achieved: Double;
begin
  dir := IncludeTrailingPathDelimiter(ABase) + 'rate_' + IntToStr(ARate);
  PrepDir(dir);
  evPath := IncludeTrailingPathDelimiter(dir) + VDB_EVENTS_FILE;
  subsPath := IncludeTrailingPathDelimiter(dir) + VDB_SUBS_FILE;
  if not SeedLog(evPath, RATE_BASE_N) then Exit;
  st := TVdbEventStore.Create(evPath, subsPath, nil);
  try
    if not st.Load then
    begin
      Chk('R' + IntToStr(ARate) + ' yukleme', False, st.LastError);
      Exit;
    end;
    intervalMs := 1000.0 / ARate;
    SetLength(lat, ARate * RATE_SECONDS + 8);
    sent := 0;
    t0 := NowMs;
    for i := 0 to ARate * RATE_SECONDS - 1 do
    begin
      target := t0 + i * intervalMs;
      now2 := NowMs;
      waitMs := target - now2;
      if waitMs > 0.5 then Sleep(Round(waitMs));
      t1 := NowMs;
      if st.Publish('rate', MakePayload(i), 3000 + i, seq, err) then
      begin
        lat[sent] := NowMs - t1;
        Inc(sent);
      end;
      if sent >= Length(lat) then Break;
    end;
    totalMs := NowMs - t0;
    SortArr(lat);
    if totalMs <= 0 then totalMs := 0.001;
    achieved := sent * 1000.0 / totalMs;
    Csv('rate', ARate, 'target_per_sec', ARate);
    Csv('rate', ARate, 'sent', sent);
    Csv('rate', ARate, 'achieved_per_sec', achieved);
    Csv('rate', ARate, 'elapsed_ms', totalMs);
    Csv('rate', ARate, 'publish_p50_ms', Pct(lat, 50));
    Csv('rate', ARate, 'publish_p95_ms', Pct(lat, 95));
    Csv('rate', ARate, 'publish_p99_ms', Pct(lat, 99));
    Csv('rate', ARate, 'rss_kb', ProcRssKB);
    Chk('R' + IntToStr(ARate) + ' hiz fazi tamamlandi', sent > 0,
      IntToStr(sent));
    Writeln(Format('  hedef %5d olay/sn | gonderilen %5d | gerceklesen %8.1f ' +
      '/sn | publish p50 %7.1f ms | p95 %7.1f ms',
      [ARate, sent, achieved, Pct(lat, 50), Pct(lat, 95)]));
  finally
    st.Free;
  end;
end;

{ ------------------------------------------- dayaniklilik politikasi fazi }
{ Ayni is yuku, iki fsync politikasi: her kayit (1) ve grup (64).
  Amac: grup fsync'in hiz kazancini ve pencere sinirini olcmek. }
procedure PhaseDurability(const ABase: string);
const
  DUR_N = 2000;
  MODES: array[0..1] of Integer = (1, 64);
var
  mi, i, sent: Integer;
  dir, evPath, subsPath, err: string;
  st: TVdbEventStore;
  seq: Int64;
  t0, total: Double;
begin
  for mi := 0 to 1 do
  begin
    dir := IncludeTrailingPathDelimiter(ABase) + 'dur_' + IntToStr(MODES[mi]);
    PrepDir(dir);
    evPath := IncludeTrailingPathDelimiter(dir) + VDB_EVENTS_FILE;
    subsPath := IncludeTrailingPathDelimiter(dir) + VDB_SUBS_FILE;
    sent := 0;
    st := TVdbEventStore.Create(evPath, subsPath, nil);
    try
      st.SegSyncEvery := MODES[mi];
      st.SegSyncIntervalMs := 0;
      if not st.Load then
      begin
        Chk('DUR' + IntToStr(MODES[mi]) + ' yukleme', False, st.LastError);
        Continue;
      end;
      t0 := NowMs;
      for i := 1 to DUR_N do
        if st.Publish('dur', MakePayload(i), 5000 + i, seq, err) then Inc(sent);
      total := NowMs - t0;
      if total < 1 then total := 1;
      Csv('durability', MODES[mi], 'total_ms', total);
      Csv('durability', MODES[mi], 'events_per_sec', sent * 1000.0 / total);
      Csv('durability', MODES[mi], 'unsynced_at_end', st.SegUnsyncedRecords);
      Chk('DUR' + IntToStr(MODES[mi]) + ' tum yayinlar kabul', sent = DUR_N,
        IntToStr(sent));
      Chk('DUR' + IntToStr(MODES[mi]) + ' pencere siniri',
        st.SegUnsyncedRecords < MODES[mi],
        IntToStr(st.SegUnsyncedRecords));
      Writeln(Format('  fsync her %-3d kayit | %d yayin %8.1f ms | ' +
        '%7.1f olay/sn | kuyruk %d', [MODES[mi], sent, total,
        sent * 1000.0 / total, st.SegUnsyncedRecords]));
      if st.SegUnsyncedRecords > 0 then
        Chk('DUR' + IntToStr(MODES[mi]) + ' flush', st.SegFlushNow(err), err);
    finally
      st.Free;
    end;
    st := TVdbEventStore.Create(evPath, subsPath, nil);
    try
      Chk('DUR' + IntToStr(MODES[mi]) + ' yeniden acilis', st.Load,
        st.LastError);
      Chk('DUR' + IntToStr(MODES[mi]) + ' tum olaylar kalici',
        st.EventCount = DUR_N, IntToStr(st.EventCount));
    finally
      st.Free;
    end;
  end;
end;

{ ------------------------------------------------- paralel publisher fazi }
procedure PhaseParallel(const ABase: string; AThreads: Integer);
var
  dir, evPath, subsPath: string;
  st: TVdbEventStore;
  seq: Int64;
  err: string;
  th: array of TPublishThread;
  i, totalOk, totalFail: Integer;
  t0, t1: Double;
  sumMs, maxMs, wallMs, approxWait: Double;
  serialP50: Double;
begin
  dir := IncludeTrailingPathDelimiter(ABase) + 'par_' + IntToStr(AThreads);
  PrepDir(dir);
  evPath := IncludeTrailingPathDelimiter(dir) + VDB_EVENTS_FILE;
  subsPath := IncludeTrailingPathDelimiter(dir) + VDB_SUBS_FILE;
  if not SeedLog(evPath, PAR_BASE_N) then Exit;
  st := TVdbEventStore.Create(evPath, subsPath, nil);
  try
    if not st.Load then
    begin
      Chk('P' + IntToStr(AThreads) + ' yukleme', False, st.LastError);
      Exit;
    end;
    { Tek thread referans gecikmesi (ayni gunluk boyu). }
    t0 := NowMs;
    st.Publish('ref', 'ref', 4000, seq, err);
    serialP50 := NowMs - t0;
  finally
    st.Free;
  end;

  SetLength(th, AThreads);
  t0 := NowMs;
  for i := 0 to AThreads - 1 do
    th[i] := TPublishThread.Create(dir, nil, PAR_PER_THREAD);
  for i := 0 to AThreads - 1 do
    th[i].WaitFor;
  t1 := NowMs;
  totalOk := 0;
  totalFail := 0;
  sumMs := 0;
  maxMs := 0;
  for i := 0 to AThreads - 1 do
  begin
    totalOk := totalOk + th[i].Ok;
    totalFail := totalFail + th[i].Fail;
    sumMs := sumMs + th[i].SumMs;
    if th[i].MaxMs > maxMs then maxMs := th[i].MaxMs;
    th[i].Free;
    th[i] := nil;
  end;
  wallMs := t1 - t0;
  Chk('P' + IntToStr(AThreads) + ' tum publish basarili',
    totalOk = AThreads * PAR_PER_THREAD,
    IntToStr(totalOk) + '+' + IntToStr(totalFail) + ' hata');
  Csv('parallel', AThreads, 'threads', AThreads);
  Csv('parallel', AThreads, 'per_thread', PAR_PER_THREAD);
  Csv('parallel', AThreads, 'wall_ms', wallMs);
  Csv('parallel', AThreads, 'serial_publish_ms', serialP50);
  Writeln(Format('  %2d paralel publisher x %d publish | duvar %8.1f ms ' +
    '| tek-thread referans %7.1f ms', [AThreads, PAR_PER_THREAD, wallMs,
    serialP50]));
  Csv('parallel', AThreads, 'ok', totalOk);
  Csv('parallel', AThreads, 'fail', totalFail);
  Csv('parallel', AThreads, 'sum_publish_ms', sumMs);
  Csv('parallel', AThreads, 'max_publish_ms', maxMs);
  if totalOk > 0 then
    approxWait := sumMs / totalOk - serialP50
  else
    approxWait := 0;
  Csv('parallel', AThreads, 'approx_lock_wait_ms', approxWait);
end;

{ ------------------------------------------------------------------ thread }
constructor TPublishThread.Create(const ADir: string; const AKey: TBytes;
  ACount: Integer);
begin
  inherited Create(True);
  FDir := ADir;
  FKey := AKey;
  FCount := ACount;
  FOk := 0;
  FFail := 0;
  FSumMs := 0;
  FMaxMs := 0;
  FreeOnTerminate := False;
  Start;
end;

procedure TPublishThread.Execute;
var
  st: TVdbEventStore;
  i: Integer;
  seq: Int64;
  err: string;
  t0, dt: Double;
begin
  st := TVdbEventStore.Create(IncludeTrailingPathDelimiter(FDir) +
    VDB_EVENTS_FILE, IncludeTrailingPathDelimiter(FDir) + VDB_SUBS_FILE, FKey);
  try
    if not st.Load then
    begin
      FFail := FCount;
      Exit;
    end;
    for i := 1 to FCount do
    begin
      t0 := NowMs;
      if st.Publish('par', MakePayload(i), 5000 + i, seq, err) then
        Inc(FOk)
      else
        Inc(FFail);
      dt := NowMs - t0;
      FSumMs := FSumMs + dt;
      if dt > FMaxMs then FMaxMs := dt;
    end;
  finally
    st.Free;
  end;
end;

var
  base: string;
  i: Integer;
  csvPath: string;
  sl: TStringList;
begin
  if ParamStr(1) <> '' then
    base := IncludeTrailingPathDelimiter(ParamStr(1))
  else
    base := IncludeTrailingPathDelimiter(GetCurrentDir);
  GOutDir := base;
  if not ForceDirectories(base) then
  begin
    Writeln('cikti dizini olusturulamadi: ', base);
    Halt(2);
  end;

  GPass := 0;
  GFail := 0;
  GCSV := TStringList.Create;

  Writeln('=== SKILL21 §3 adim 1: tek-dosya olay gunlugu OLCUMU ===');
  Writeln('  gunluk bicimi: ', VDB_EVENTS_MAGIC,
    ' | VDB_EVENTS_MAX = ', VDB_EVENTS_MAX);
  Writeln('  cikti dizini: ', base);

  Writeln('--- boyut fazi (yukleme + publish maliyeti) ---');
  PhaseSizes(base);

  Writeln('--- hiz fazi (hedef 1/100/1000 olay/sn, ', RATE_SECONDS, ' sn) ---');
  PhaseRate(base, 1);
  PhaseRate(base, 100);
  PhaseRate(base, 1000);

  Writeln('--- fsync politikasi fazi (her kayit vs grup) ---');
  PhaseDurability(base);

  Writeln('--- paralel publisher fazi ---');
  PhaseParallel(base, 4);
  PhaseParallel(base, 16);

  csvPath := base + CSV_NAME;
  sl := TStringList.Create;
  try
    sl.Add('phase,n,item,value');
    sl.AddStrings(GCSV);
    sl.SaveToFile(csvPath);
  finally
    sl.Free;
  end;
  Writeln('CSV: ', csvPath);

  Writeln;
  Writeln('SONUC: ', GPass, ' PASS, ', GFail, ' FAIL');
  GCSV.Free;
  if GFail > 0 then Halt(1);
end.
