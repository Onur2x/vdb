program s32_mem_profile;
{ SKILL32 §2: gercek bellek profili (Windows i386 + Linux x86_64).

  Kullanim:
    s32_mem_profile <db> <mode> <N> [durable=1] [chunk=N|opRows]

  mode:
    pkonly          (id PK, val) tek tx veya chunk=N
    idx_insert      (id PK, grp, val, txt) + iki indeks, chunk=N
    update_all      (std + iki indeks), UPDATE val=val+1 tum tablo (chunk=N)
    delete_range    (std + iki indeks), DELETE aralik opRows (chunk=0 tek tx)
    delete_rollback (std + iki indeks), DELETE aralik opRows + ROLLBACK

  Olcumler (islem oncesi / islem sonrasi / tepe):
    RSS (Windows WorkingSetSize/PeakWorkingSetSize, Linux VmRSS/VmHWM),
    WAL tampon bayt/cerceve, dirty page sayisi, heap kapasitesi/indeks
    bellegi, FPC heap tahsis baytlari, reopen/VerifyEx sureleri, dosya
    boyutlari, bagimsiz COUNT/SUM oracle.

  Bu program bir PERFORMANS KAPISI degil, olcum/kanit aracidir. Yapi
  dogrulamasi (VerifyEx) tek basina yeterli degildir; COUNT/SUM oracle'i
  ve reopen sonrasi ayni oracle zorunludur. }
{$mode delphi}{$H+}

uses
  {$IFDEF UNIX}cthreads,{$ENDIF}
  {$IFDEF MSWINDOWS}Windows,{$ENDIF}
  SysUtils, Classes,
  VDbTypes, VDbFactory, VDbBackendApi, VDbBackendV3, VDbPageEngine,
  VDbPageWal, VDbPageHeap, VDbPageStore, VDbTable, VDbSql;

{$IFDEF WINDOWS}
type
  TDword = LongWord;
  TProcessMemoryCounters = record
    cb: TDword;
    PageFaultCount: TDword;
    PeakWorkingSetSize: PtrUInt;
    WorkingSetSize: PtrUInt;
    QuotaPeakPagedPoolUsage: PtrUInt;
    QuotaPagedPoolUsage: PtrUInt;
    QuotaPeakNonPagedPoolUsage: PtrUInt;
    QuotaNonPagedPoolUsage: PtrUInt;
    PagefileUsage: PtrUInt;
    PeakPagefileUsage: PtrUInt;
  end;
function GetCurrentProcess: PtrUInt; stdcall; external 'kernel32.dll';
function GetProcessMemoryInfo(hProcess: PtrUInt;
  ppsmemCounters: Pointer; cb: TDword): LongBool; stdcall;
  external 'psapi.dll' name 'GetProcessMemoryInfo';
{$ENDIF}

{$IFDEF UNIX}
type
  TPosixTimespec = record
    tv_sec: Int64;
    tv_nsec: Int64;
  end;
function PosixClockGettime(clk: LongInt; tp: Pointer): LongInt; cdecl;
  external 'c' name 'clock_gettime';
{$ENDIF}

function NowUs: Int64;
{$IFDEF MSWINDOWS}
var
  f, t: Int64;
{$ELSE}
var
  ts: TPosixTimespec;
{$ENDIF}
begin
{$IFDEF MSWINDOWS}
  QueryPerformanceFrequency(f);
  QueryPerformanceCounter(t);
  Result := (t * 1000000) div f;
{$ELSE}
  PosixClockGettime(1, @ts);
  Result := Int64(ts.tv_sec) * 1000000 + Int64(ts.tv_nsec) div 1000;
{$ENDIF}
end;

function CurrentRssBytes: Int64;
{$IFDEF WINDOWS}
var
  mc: TProcessMemoryCounters;
begin
  FillChar(mc, SizeOf(mc), 0);
  mc.cb := SizeOf(mc);
  if GetProcessMemoryInfo(GetCurrentProcess(), @mc, SizeOf(mc)) then
    Result := Int64(mc.WorkingSetSize)
  else
    Result := -1;
end;
{$ELSE}
var
  sl: TStringList;
  i, p: Integer;
  line: string;
begin
  Result := -1;
  sl := TStringList.Create;
  try
    try
      sl.LoadFromFile('/proc/self/status');
    except
      Exit;
    end;
    for i := 0 to sl.Count - 1 do
    begin
      line := sl[i];
      if Copy(line, 1, 6) = 'VmRSS:' then
      begin
        line := Trim(Copy(line, 7, MaxInt));
        p := Pos(' ', line);
        if p > 0 then line := Copy(line, 1, p - 1);
        Result := StrToInt64Def(line, -1) * 1024;
        Exit;
      end;
    end;
  finally
    sl.Free;
  end;
end;
{$ENDIF}

function PeakRssBytes: Int64;
{$IFDEF WINDOWS}
var
  mc: TProcessMemoryCounters;
begin
  FillChar(mc, SizeOf(mc), 0);
  mc.cb := SizeOf(mc);
  if GetProcessMemoryInfo(GetCurrentProcess(), @mc, SizeOf(mc)) then
    Result := Int64(mc.PeakWorkingSetSize)
  else
    Result := -1;
end;
{$ELSE}
var
  sl: TStringList;
  i, p: Integer;
  line: string;
begin
  Result := -1;
  sl := TStringList.Create;
  try
    try
      sl.LoadFromFile('/proc/self/status');
    except
      Exit;
    end;
    for i := 0 to sl.Count - 1 do
    begin
      line := sl[i];
      if Copy(line, 1, 6) = 'VmHWM:' then
      begin
        line := Trim(Copy(line, 7, MaxInt));
        p := Pos(' ', line);
        if p > 0 then line := Copy(line, 1, p - 1);
        Result := StrToInt64Def(line, -1) * 1024;
        Exit;
      end;
    end;
  finally
    sl.Free;
  end;
end;
{$ENDIF}

function FileBytes(const APath: string): Int64;
var
  f: file;
begin
  Result := 0;
  if not FileExists(APath) then Exit;
  AssignFile(f, APath);
  try
    Reset(f, 1);
    try
      Result := FileSize(f);
    finally
      CloseFile(f);
    end;
  except
    Result := -1;
  end;
end;

function HeapUsedBytes: Int64;
var
  hs: THeapStatus;
begin
  try
    hs := GetHeapStatus;
    Result := Int64(hs.TotalAllocated);
  except
    Result := -1;
  end;
end;

var
  GDb, GMode, GArg5, GArg6: string;
  GN, GChunk, GOpRows: Int64;
  GDurable: Boolean;
  GPass, GFail: Integer;
  GPhase: string;

procedure EmitS(const AKey: string; AValue: Int64);
begin
  WriteLn(AKey, '=', AValue);
  Flush(Output);
end;

procedure EmitStr(const AKey, AValue: string);
begin
  WriteLn(AKey, '=', AValue);
  Flush(Output);
end;

procedure Chk(const AName: string; AOk: Boolean; const ADetail: string);
begin
  if AOk then
  begin
    Inc(GPass);
    WriteLn('PASS ', AName, ' ', ADetail);
  end
  else
  begin
    Inc(GFail);
    WriteLn('FAIL ', AName, ' ', ADetail);
  end;
  Flush(Output);
end;

procedure WipeDb(const ADb: string);
var
  sr: TSearchRec;
begin
  if FindFirst(ADb + '*', faAnyFile, sr) = 0 then
  begin
    repeat
      if (sr.Name <> '.') and (sr.Name <> '..') then
      begin
        if (sr.Attr and faDirectory) = 0 then
          SysUtils.DeleteFile(ExtractFileDir(ADb) + PathDelim + sr.Name);
      end;
    until FindNext(sr) <> 0;
    FindClose(sr);
  end;
end;

function Scalar(Sq: TVSql; const ASql: string): string;
var
  r: TSqlResult;
begin
  r := Sq.Exec(ASql);
  if (Length(r.Rows) > 0) and (Length(r.Rows[0]) > 0) then
    Result := r.Rows[0][0]
  else
    Result := '';
end;

procedure Exec1(Sq: TVSql; const ASql: string);
var
  r: TSqlResult;
begin
  r := Sq.Exec(ASql);
end;

function BatchSqlStd(ABase: Int64; ACount: Integer): string;
var
  j: Integer;
  i: Int64;
  rows: string;
begin
  rows := '';
  for j := 0 to ACount - 1 do
  begin
    i := ABase + j;
    if j > 0 then rows := rows + ',';
    rows := rows + Format('(%d,%d,%d,''row-%d'')', [i, i mod 10, i, i]);
  end;
  Result := 'INSERT INTO bench (id, grp, val, txt) VALUES ' + rows;
end;

function BatchSqlPk(ABase: Int64; ACount: Integer): string;
var
  j: Integer;
  i: Int64;
  rows: string;
begin
  rows := '';
  for j := 0 to ACount - 1 do
  begin
    i := ABase + j;
    if j > 0 then rows := rows + ',';
    rows := rows + Format('(%d,%d)', [i, i]);
  end;
  Result := 'INSERT INTO bench (id, val) VALUES ' + rows;
end;

procedure EmitStatSnapshot(const APrefix: string; Eng: TVdbPageEngine);
var
  hs: TVdbHeapStats;
  st: TVdbStoreStats;
  dirMem, bloomMem: Int64;
begin
  hs := Eng.Heap.Stats;
  st := Eng.Store.Stats;
  dirMem := Int64(hs.DirCapacity) * 16;   // TDirEntry: 16 bayt/girdi
  { SKILL33 B: FBloom = FCap shr 2 adet LongWord = FCap bayt = 8 bit/yuva.
    Eski *2 (16 bit/yuva) hesabi Bloom bellegini 2 kat sisiriyordu. }
  bloomMem := Int64(hs.DirCapacity) * 1;  // 8 bit/yuva
  EmitS(APrefix + '_RSS_BYTES', CurrentRssBytes);
  EmitS(APrefix + '_PEAK_RSS_BYTES', PeakRssBytes);
  EmitS(APrefix + '_HEAP_USED_BYTES', HeapUsedBytes);
  EmitS(APrefix + '_WAL_BUF_BYTES', Eng.Wal.Bytes);
  EmitS(APrefix + '_WAL_BUF_FRAMES', Eng.Wal.BufferedCount);
  EmitS(APrefix + '_DIRTY_PAGES', st.DirtyPages);
  EmitS(APrefix + '_POOL_PAGES', st.PoolPages);
  EmitS(APrefix + '_POOL_USED', st.PoolUsed);
  EmitS(APrefix + '_PAGE_HITS', st.PageHits);
  EmitS(APrefix + '_PAGE_MISSES', st.PageMisses);
  EmitS(APrefix + '_EVICTIONS', st.Evictions);
  EmitS(APrefix + '_HEAP_KEYS', hs.Keys);
  EmitS(APrefix + '_HEAP_PAGES', hs.HeapPages);
  EmitS(APrefix + '_HEAP_OVF_PAGES', hs.OverflowPages);
  EmitS(APrefix + '_HEAP_DIR_CAP', hs.DirCapacity);
  EmitS(APrefix + '_HEAP_DIR_MEM_BYTES', dirMem);
  EmitS(APrefix + '_HEAP_BLOOM_MEM_BYTES', bloomMem);
  EmitS(APrefix + '_HEAP_INDEX_MEM_BYTES', dirMem + bloomMem);
  EmitStr(APrefix + '_HEAP_DIR_LOAD', Format('%.4f', [hs.DirLoad]));
end;

var
  Be: IVdbBackend;
  BeC: TVdbBackendV3;
  Eng: TVdbPageEngine;
  Tb: TVTableDb;
  Sq: TVSql;
  dir, rep, cntS, sumS: string;
  mode: string;
  base, i, k, len, commits: Int64;
  lo, stopAt, opRows: Int64;
  t0, t1, tCommit, tCheckpoint, tReopen, tVerify, tOracle: Int64;
  elapsedUs, commitUs, checkpointUs, reopenUs, verifyUs, oracleUs: Int64;
  cnt, sumVal, expSum, expCnt: Int64;
  verifyOk: Boolean;
  fsync0, fsync1, frames0, frames1: Int64;
  useChunk: Boolean;

begin
  GPass := 0;
  GFail := 0;
  if ParamCount < 3 then
  begin
    WriteLn(ErrOutput,
      'kullanim: s32_mem_profile <db> <mode> <N> [durable=1] [chunk=N|opRows]');
    Halt(2);
  end;
  GDb := ParamStr(1);
  GMode := LowerCase(ParamStr(2));
  GN := StrToInt64(ParamStr(3));
  GDurable := True;
  if ParamCount >= 4 then GDurable := ParamStr(4) <> '0';
  GArg5 := '';
  if ParamCount >= 5 then GArg5 := ParamStr(5);
  if ParamCount >= 6 then
    WriteLn('WALMAX_ARG=', ParamStr(6));
  GChunk := 0;
  GOpRows := 0;
  useChunk := False;
  if Pos('chunk=', LowerCase(GArg5)) = 1 then
  begin
    useChunk := True;
    GChunk := StrToInt64(Copy(GArg5, 7, MaxInt));
  end
  else if GArg5 <> '' then
    GOpRows := StrToInt64(GArg5);
  dir := ExtractFileDir(GDb);
  if dir <> '' then ForceDirectories(dir);
  WipeDb(GDb);
  mode := GMode;

  GPhase := 'setup';
  try
  EmitS('RSS_BYTES_START', CurrentRssBytes);
  EmitS('HEAP_USED_BYTES_START', HeapUsedBytes);

  VdbOpen(GDb, Be, True, False);
  Be.DurableOnFlush := GDurable;
  BeC := Be as TVdbBackendV3;
  if ParamCount >= 6 then
    BeC.WalMaxBytes := StrToInt64(ParamStr(6));
  Eng := BeC.Engine;
  EmitStatSnapshot('OPEN', Eng);

  Tb := TVTableDb.CreateBackend(Be);
  Tb.Open(dir);
  Sq := TVSql.Create(Tb);
  try
    if mode = 'pkonly' then
      Exec1(Sq, 'CREATE TABLE bench (id INTEGER PRIMARY KEY, val INTEGER)')
    else
    begin
      Exec1(Sq, 'CREATE TABLE bench (id INTEGER PRIMARY KEY, grp INTEGER, val INTEGER, txt TEXT)');
      if (mode = 'idx_insert') or (mode = 'update_all') or
         (mode = 'delete_range') or (mode = 'delete_rollback') then
      begin
        Exec1(Sq, 'CREATE INDEX ix_grp ON bench(grp)');
        Exec1(Sq, 'CREATE INDEX ix_val ON bench(val)');
      end;
    end;

    if (mode = 'pkonly') or (mode = 'idx_insert') then
    begin
      { Prefill yok: islem tablonun tamamini olusturur. }
      commits := 0;
      fsync0 := Eng.Wal.TotalFsyncCount;
      frames0 := Eng.Wal.TotalFramesWritten;
      t0 := NowUs;
      GPhase := 'insert_begin';
      Exec1(Sq, 'BEGIN');
      base := 0;
      while base < GN do
      begin
        k := 100;
        if base + k > GN then k := Integer(GN - base);
        if mode = 'pkonly' then
          Exec1(Sq, BatchSqlPk(base, k))
        else
          Exec1(Sq, BatchSqlStd(base, k));
        Inc(base, k);
        if (base mod 250000) = 0 then
        begin
          EmitS('PROGRESS_ROWS', base);
          EmitS('PROGRESS_RSS_BYTES', CurrentRssBytes);
          EmitS('PROGRESS_HEAP_USED_BYTES', HeapUsedBytes);
          EmitS('PROGRESS_WAL_BUF_BYTES', Eng.Wal.Bytes);
          EmitS('PROGRESS_HEAP_DIR_CAP', Eng.Heap.Stats.DirCapacity);
          EmitS('PROGRESS_HEAP_KEYS', Eng.Heap.Stats.Keys);
          EmitS('PROGRESS_DIRTY_PAGES', Eng.Store.Stats.DirtyPages);
        end;
        if useChunk and (GChunk > 0) and (base < GN) and ((base mod GChunk) = 0) then
        begin
          GPhase := 'chunk_commit';
          tCommit := NowUs;
          Exec1(Sq, 'COMMIT');
          Inc(commits);
          GPhase := 'insert_begin';
          Exec1(Sq, 'BEGIN');
        end;
      end;
      GPhase := 'insert_commit';
      tCommit := NowUs;
      Exec1(Sq, 'COMMIT');
      Inc(commits);
      t1 := NowUs;
      elapsedUs := t1 - t0;
      commitUs := t1 - tCommit;
      EmitS('OP_ROWS', GN);
      EmitS('COMMITS', commits);
    end
    else if (mode = 'update_all') or (mode = 'delete_range') or
            (mode = 'delete_rollback') then
    begin
      { Prefill ayri: 1M'lik commit'ler (veya tek tx chunk=0). }
      GPhase := 'prefill_begin';
      t0 := NowUs;
      base := 0;
      Exec1(Sq, 'BEGIN');
      while base < GN do
      begin
        k := 100;
        if base + k > GN then k := Integer(GN - base);
        Exec1(Sq, BatchSqlStd(base, k));
        Inc(base, k);
        if (not useChunk) and (base < GN) and ((base mod 1000000) = 0) then
        begin
          Exec1(Sq, 'COMMIT');
          Exec1(Sq, 'BEGIN');
        end
        else if useChunk and (GChunk > 0) and (base < GN) and ((base mod GChunk) = 0) then
        begin
          Exec1(Sq, 'COMMIT');
          Exec1(Sq, 'BEGIN');
        end;
      end;
      GPhase := 'prefill_commit';
      Exec1(Sq, 'COMMIT');
      t1 := NowUs;
      EmitS('PREFILL_US', t1 - t0);
      { Prefill sonrasi tampon/checkpoint temiz; islem oncesi gercek RSS. }
      GPhase := 'prefill_checkpoint';
      if Eng.Checkpoint(True) then
        EmitS('PREFILL_CP_OK', 1)
      else
        EmitS('PREFILL_CP_OK', 0);
      EmitStatSnapshot('PRE_OP', Eng);

      commits := 0;
      opRows := GOpRows;
      lo := 0;
      fsync0 := Eng.Wal.TotalFsyncCount;
      frames0 := Eng.Wal.TotalFramesWritten;
      GPhase := 'op_begin';
      Exec1(Sq, 'BEGIN');
      t0 := NowUs;
      if mode = 'update_all' then
      begin
        if opRows <= 0 then opRows := GN;
        if useChunk and (GChunk > 0) then
        begin
          base := 0;
          while base < opRows do
          begin
            stopAt := base + GChunk;
            if stopAt > opRows then stopAt := opRows;
            Exec1(Sq, Format('UPDATE bench SET val = val + 1 WHERE id >= %d AND id < %d',
              [base, stopAt]));
            tCommit := NowUs;
            Exec1(Sq, 'COMMIT');
            Inc(commitUs, NowUs - tCommit);
            Inc(commits);
            base := stopAt;
            if base < opRows then Exec1(Sq, 'BEGIN');
          end;
          t1 := NowUs;
          elapsedUs := t1 - t0;
        end
        else
        begin
          GPhase := 'update_exec';
          Exec1(Sq, Format('UPDATE bench SET val = val + 1 WHERE id >= %d AND id < %d',
            [0, opRows]));
          GPhase := 'update_commit';
          tCommit := NowUs;
          Exec1(Sq, 'COMMIT');
          Inc(commits);
          t1 := NowUs;
          elapsedUs := tCommit - t0;
          commitUs := t1 - tCommit;
        end;
      end
      else
      begin
        if opRows <= 0 then opRows := 100000;
        lo := GN div 3;
        GPhase := 'delete_exec';
        Exec1(Sq, Format('DELETE FROM bench WHERE id BETWEEN %d AND %d',
          [lo, lo + opRows - 1]));
        tCommit := NowUs;
        if mode = 'delete_rollback' then
        begin
          GPhase := 'delete_rollback';
          Exec1(Sq, 'ROLLBACK');
          commits := 0;
        end
        else
        begin
          GPhase := 'delete_commit';
          Exec1(Sq, 'COMMIT');
          commits := 1;
        end;
        t1 := NowUs;
        elapsedUs := t1 - t0;
        commitUs := t1 - tCommit;
      end;
      fsync1 := Eng.Wal.TotalFsyncCount;
      frames1 := Eng.Wal.TotalFramesWritten;
      EmitS('OP_ROWS', opRows);
      EmitS('COMMITS', commits);
      EmitS('FSYNCS', fsync1 - fsync0);
      EmitS('WAL_FRAMES', frames1 - frames0);
    end
    else
    begin
      WriteLn(ErrOutput, 'bilinmeyen mode: ', mode);
      Halt(2);
    end;
    EmitS('OP_COMMIT_US', commitUs);
    if elapsedUs > 0 then
      EmitS('OP_ELAPSED_US', elapsedUs)
    else
      EmitS('OP_ELAPSED_US', 0);
    EmitStatSnapshot('POST_OP', Eng);

    GPhase := 'checkpoint';
    t0 := NowUs;
    if Eng.Checkpoint(True) then
      EmitS('CHECKPOINT_OK', 1)
    else
      EmitS('CHECKPOINT_OK', 0);
    t1 := NowUs;
    checkpointUs := t1 - t0;
    EmitS('CHECKPOINT_US', checkpointUs);
    EmitStatSnapshot('POST_CP', Eng);
  finally
    Sq.Free;
    Tb.Free;
    BeC := nil;
    Be := nil;
  end;

  { Reopen + VerifyEx + bagimsiz COUNT/SUM oracle. }
  GPhase := 'reopen';
  t0 := NowUs;
  VdbOpen(GDb, Be, False, False);
  t1 := NowUs;
  reopenUs := t1 - t0;
  EmitS('REOPEN_US', reopenUs);
  EmitS('RSS_BYTES_REOPEN', CurrentRssBytes);
  try
    Eng := (Be as TVdbBackendV3).Engine;
    GPhase := 'verify';
    t0 := NowUs;
    verifyOk := Eng.VerifyEx(vmFull, True, rep);
    t1 := NowUs;
    verifyUs := t1 - t0;
    EmitS('VERIFY_US', verifyUs);
    EmitStr('VERIFY_REPORT', rep);
    Tb := TVTableDb.CreateBackend(Be);
    Tb.Open(dir);
    Sq := TVSql.Create(Tb);
    try
      GPhase := 'oracle';
      t0 := NowUs;
      cntS := Scalar(Sq, 'SELECT COUNT(*) FROM bench');
      cnt := StrToInt64Def(cntS, -1);
      sumS := Scalar(Sq, 'SELECT SUM(val) FROM bench');
      sumVal := StrToInt64Def(sumS, -1);
      t1 := NowUs;
      oracleUs := t1 - t0;
    finally
      Sq.Free;
      Tb.Free;
    end;
    EmitS('REOPEN_ORACLE_US', oracleUs);
    EmitS('COUNT', cnt);
    EmitS('SUM_VAL', sumVal);
    if mode = 'pkonly' then
      expSum := GN * (GN - 1) div 2
    else if mode = 'update_all' then
      expSum := (GN * (GN - 1) div 2) + GN
    else if mode = 'delete_range' then
    begin
      if lo + opRows > GN then
      begin
        opRows := GN - lo;  // aralik tablo sonunda kirpilir
        if opRows < 0 then opRows := 0;
      end;
      expSum := (GN * (GN - 1) div 2) - ((lo + (lo + opRows - 1)) * opRows div 2)
    end
    else
      expSum := GN * (GN - 1) div 2;
    if (mode = 'delete_range') then expCnt := GN - opRows else expCnt := GN;
    EmitS('EXPECTED_COUNT', expCnt);
    EmitS('EXPECTED_SUM', expSum);
    Chk('verify', verifyOk, 'rapor=' + rep);
    Chk('oracle_count_sum', (cnt = expCnt) and (sumVal = expSum),
      Format('count=%d/%d sum=%d/%d', [cnt, expCnt, sumVal, expSum]));
    if mode = 'delete_rollback' then
      Chk('rollback_no_partial_commit', (cnt = GN) and (sumVal = expSum),
        Format('count=%d/%d sum=%d/%d', [cnt, GN, sumVal, expSum]));
  finally
    Be := nil;
  end;
  EmitS('DB_BYTES', FileBytes(GDb));
  EmitS('WAL_BYTES_FINAL', FileBytes(GDb + '.wal'));
  EmitS('IDX_BYTES', FileBytes(GDb + '.odb.idx') + FileBytes(GDb + '.idx'));
  EmitS('RSS_BYTES_END', CurrentRssBytes);
  EmitS('PEAK_RSS_BYTES_END', PeakRssBytes);
  WriteLn(Format('SONUC: %d PASS, %d FAIL', [GPass, GFail]));
  Flush(Output);
  if GFail > 0 then Halt(1);
  except
    on E: EOutOfMemory do
    begin
      EmitS('OOM', 1);
      EmitStr('OOM_PHASE', GPhase);
      EmitStr('OOM_CLASS', E.ClassName);
      EmitStr('OOM_MSG', E.Message);
      EmitS('OOM_RSS_BYTES', CurrentRssBytes);
      EmitS('OOM_PEAK_RSS_BYTES', PeakRssBytes);
      WriteLn('SONUC: 0 PASS, 1 FAIL (OOM)');
      Flush(Output);
      Halt(3);
    end;
    on E: Exception do
    begin
      EmitS('EXCEPTION', 1);
      EmitStr('EXC_PHASE', GPhase);
      EmitStr('EXC_CLASS', E.ClassName);
      EmitStr('EXC_MSG', E.Message);
      EmitS('EXC_RSS_BYTES', CurrentRssBytes);
      WriteLn('SONUC: 0 PASS, 1 FAIL (EXC)');
      Flush(Output);
      Halt(4);
    end;
  end;
end.
