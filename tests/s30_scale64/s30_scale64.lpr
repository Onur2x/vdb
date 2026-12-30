program s30_scale64;
{ SKILL30 §7: 64-bit ortamda 1M/10M olcek testleri.
  Kullanim: s30_scale64 <db> <mode> <N> <durable> [opRows]
  mode:
    bulk_insert   (std: id PK, grp, val, txt)
    bulk_pkonly   (id PK, val)
    bulk_idx      (std + ix_grp, ix_val)
    update_all    (std + opsiyonel ix_grp, ix_val; arg5=1 ise indeksli)
    delete_idx    (std + ix_grp, ix_val; opRows aralik silme)
    delete_rollback (std + ix_grp, ix_val; opRows aralik sil + ROLLBACK)
  Her kosu: islem olcumu, COMMIT, checkpoint (ayri sure), kapatma, reopen,
  VerifyEx, satir sayimi, DB/WAL dosya boyutlari, tepe RSS.
  Cikti: KEY=VALUE satirlari + PASS/FAIL satirlari. }
{$mode delphi}{$H+}

uses
  {$IFDEF UNIX}cthreads, BaseUnix,{$ENDIF}
  {$IFDEF MSWINDOWS}Windows,{$ENDIF}
  SysUtils, Classes,
  VDbTypes, VDbFactory, VDbBackendApi, VDbBackendV3, VDbPageEngine,
  VDbPageWal, VDbTable, VDbSql;

var
  GDb, GMode: string;
  GN, GOpRows, GChunk: Int64;
  GDurable, GIdxUpdate: Boolean;
  GPass, GFail: Integer;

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

function FileBytes(const APath: string): Int64;
var
  f: file;
begin
  Result := 0;
  if not FileExists(APath) then Exit;
  FileMode := fmShareDenyNone;
  AssignFile(f, APath);
  Reset(f, 1);
  try
    Result := FileSize(f);
  finally
    CloseFile(f);
  end;
end;

function PeakRssKb: Int64;
var
  sl: TStringList;
  i: Integer;
  s: string;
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
      if Pos('VmHWM:', sl[i]) = 1 then
      begin
        s := Trim(Copy(sl[i], 7, MaxInt));
        s := Trim(Copy(s, 1, Pos(' ', s) - 1));
        Result := StrToInt64Def(s, -1);
        Break;
      end;
  finally
    sl.Free;
  end;
end;

procedure Chk(const AName: string; AOk: Boolean; const ADetail: string);
begin
  if AOk then
  begin
    Inc(GPass);
    WriteLn('PASS ', AName, ' | ', ADetail);
  end
  else
  begin
    Inc(GFail);
    WriteLn('FAIL ', AName, ' | ', ADetail);
  end;
  Flush(Output);
end;

procedure Emit(const AKey: string; AValue: Int64);
begin
  WriteLn(AKey, '=', AValue);
  Flush(Output);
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

var
  Be: IVdbBackend;
  Eng: TVdbPageEngine;
  Tb: TVTableDb;
  Sq: TVSql;
  dir, rep, cntS, sumS, errS: string;
  mode: string;
  base, ops, lo, i, chunkEnd, commits: Int64;
  k: Integer;
  t0, t1, tCommit, tCheckpoint, tReopen, tVerify: Int64;
  elapsedUs, commitUs, checkpointUs, reopenUs, verifyUs: Int64;
  fsync0, fsync1, frames0, frames1, walWr0, walWr1: Int64;
  dbBytes, walBytes, peakKb, cnt, sumVal: Int64;
  verifyOk: Boolean;
  snap0, snap1: array[0..7] of Int64;
begin
  if ParamCount < 4 then
  begin
    WriteLn(ErrOutput, 'kullanim: s30_scale64 <db> <mode> <N> <durable> [opRows|idxFlag] [nowalcap] [chunk=N|bigwalbuf]');
    Halt(2);
  end;
  GDb := ParamStr(1);
  GMode := LowerCase(ParamStr(2));
  GN := StrToInt64(ParamStr(3));
  GDurable := ParamStr(4) <> '0';
  GOpRows := 0;
  if ParamCount >= 5 then GOpRows := StrToInt64(ParamStr(5));
  GChunk := 0;
  if ParamCount >= 7 then
  begin
    if Pos('chunk=', ParamStr(7)) = 1 then
      GChunk := StrToInt64(Copy(ParamStr(7), 7, MaxInt))
    else if ParamStr(7) = 'bigwalbuf' then
    begin
      { Yalniz tani: uretim 256MB commit tampon tavanini testte yukseltir. }
      VdbWalDebugCommitBufMax := 1024 * 1024 * 1024;
      WriteLn('NOTE=bigwalbuf VdbWalDebugCommitBufMax=1073741824 (uretim disi tani)');
    end;
  end;
  dir := ExtractFileDir(GDb);
  if dir <> '' then ForceDirectories(dir);
  WipeDb(GDb);
  mode := GMode;
  GIdxUpdate := GOpRows <> 0;

  VdbOpen(GDb, Be, True, False);
  Be.DurableOnFlush := GDurable;
  Eng := (Be as TVdbBackendV3).Engine;
  { 10M tek islem ~490MB WAL uretir; 64MB uretim tavani testte bilincli
    kaldirilir (6. arg nowalcap). Tavan davranisi ayri gate'lerde test edilir. }
  if (ParamCount >= 6) and (ParamStr(6) = 'nowalcap') then
    Eng.WalMaxBytes := 0;
  Tb := TVTableDb.CreateBackend(Be);
  Tb.Open(dir);
  Sq := TVSql.Create(Tb);
  try
    if mode = 'bulk_pkonly' then
    begin
      Exec1(Sq, 'CREATE TABLE bench (id INTEGER PRIMARY KEY, val INTEGER)');
    end
    else if (mode = 'bulk_idx') or (mode = 'delete_idx') or
            (mode = 'delete_rollback') or
            ((mode = 'update_all') and GIdxUpdate) then
    begin
      Exec1(Sq, 'CREATE TABLE bench (id INTEGER PRIMARY KEY, grp INTEGER, val INTEGER, txt TEXT)');
      Exec1(Sq, 'CREATE INDEX ix_grp ON bench(grp)');
      Exec1(Sq, 'CREATE INDEX ix_val ON bench(val)');
    end
    else
      Exec1(Sq, 'CREATE TABLE bench (id INTEGER PRIMARY KEY, grp INTEGER, val INTEGER, txt TEXT)');

    if (mode = 'bulk_insert') or (mode = 'bulk_pkonly') or (mode = 'bulk_idx') then
    begin
      { Bulk modlar: GChunk=0 ise tek transaction; >0 ise her GChunk satirda
        ayri commit (10M uretim yapilandirmasi: 1M'lik parcalar). }
      fsync0 := Eng.Wal.TotalFsyncCount;
      frames0 := Eng.Wal.TotalFramesWritten;
      walWr0 := Eng.Wal.TotalBytesWritten;
      commits := 0;
      ops := GN;
      t0 := NowUs;
      Exec1(Sq, 'BEGIN');
      base := 0;
      while base < GN do
      begin
        k := 100;
        if base + k > GN then k := Integer(GN - base);
        if mode = 'bulk_pkonly' then
          Exec1(Sq, BatchSqlPk(base, k))
        else
          Exec1(Sq, BatchSqlStd(base, k));
        Inc(base, k);
        if (GChunk > 0) and (base < GN) and ((base mod GChunk) = 0) then
        begin
          tCommit := NowUs;
          Exec1(Sq, 'COMMIT');
          Inc(commits);
          Exec1(Sq, 'BEGIN');
        end;
      end;
      tCommit := NowUs;
      Exec1(Sq, 'COMMIT');
      Inc(commits);
      t1 := NowUs;
      elapsedUs := t1 - t0;
      commitUs := t1 - tCommit;
      fsync1 := Eng.Wal.TotalFsyncCount;
      frames1 := Eng.Wal.TotalFramesWritten;
      walWr1 := Eng.Wal.TotalBytesWritten;
      Emit('ELAPSED_US', elapsedUs);
      Emit('COMMIT_US', commitUs);
      Emit('COMMIT_COUNT', commits);
      Emit('FSYNCS', fsync1 - fsync0);
      Emit('WAL_FRAMES', frames1 - frames0);
      Emit('WAL_WRITTEN', walWr1 - walWr0);
      Emit('OPS', ops);
    end
    else if (mode = 'update_all') or (mode = 'delete_idx') or (mode = 'delete_rollback') then
    begin
      { Prefill ayri commit'lerle (GN>1M ve GChunk=0 ise 1M'lik parcalar)
        yapilir; islem suresi yalniz UPDATE/DELETE tx'ini kapsar. }
      if GChunk > 0 then chunkEnd := GChunk else chunkEnd := 1000000;
      t0 := NowUs;
      base := 0;
      while base < GN do
      begin
        Exec1(Sq, 'BEGIN');
        if chunkEnd <= 0 then chunkEnd := GN;
        lo := base + chunkEnd;
        if lo > GN then lo := GN;
        while base < lo do
        begin
          k := 100;
          if base + k > lo then k := Integer(lo - base);
          Exec1(Sq, BatchSqlStd(base, k));
          Inc(base, k);
        end;
        Exec1(Sq, 'COMMIT');
      end;
      t1 := NowUs;
      Emit('PREFILL_US', t1 - t0);
      Emit('PEAK_RSS_KB_PREFILL', PeakRssKb);
      fsync0 := Eng.Wal.TotalFsyncCount;
      frames0 := Eng.Wal.TotalFramesWritten;
      walWr0 := Eng.Wal.TotalBytesWritten;
      Exec1(Sq, 'BEGIN');
      t0 := NowUs;
      commits := 1;
      if mode = 'delete_rollback' then
      begin
        lo := GN div 3;
        ops := GOpRows;
        if ops < 0 then begin lo := 0; ops := GN; end
        else if ops = 0 then ops := 100000;
        Exec1(Sq, Format('DELETE FROM bench WHERE id BETWEEN %d AND %d', [lo, lo + ops - 1]));
        tCommit := NowUs;
        Exec1(Sq, 'ROLLBACK');
        t1 := NowUs;
        elapsedUs := t1 - t0;
        commitUs := t1 - tCommit;
      end
      else if mode = 'update_all' then
      begin
        lo := 0;
        if GIdxUpdate and (GOpRows > 0) then
          ops := GOpRows
        else
          ops := GN;
        commits := 1;
        commitUs := 0;
        if GChunk > 0 then
        begin
          { GChunk>0: UPDATE araligi GChunk satirlik ayri tx'lerde uygulanir. }
          commits := 0;
          base := lo;
          while base < lo + ops do
          begin
            chunkEnd := base + GChunk;
            if chunkEnd > lo + ops then chunkEnd := lo + ops;
            Exec1(Sq, Format('UPDATE bench SET val = val + 1 WHERE id >= %d AND id < %d',
              [base, chunkEnd]));
            tCommit := NowUs;
            Exec1(Sq, 'COMMIT');
            Inc(commitUs, NowUs - tCommit);
            Inc(commits);
            base := chunkEnd;
            if base < lo + ops then Exec1(Sq, 'BEGIN');
          end;
          t1 := NowUs;
          elapsedUs := t1 - t0;
        end
        else
        begin
          Exec1(Sq, Format('UPDATE bench SET val = val + 1 WHERE id >= %d AND id < %d',
            [lo, lo + ops]));
          tCommit := NowUs;
          Exec1(Sq, 'COMMIT');
          t1 := NowUs;
          elapsedUs := t1 - t0;
          commitUs := t1 - tCommit;
        end;
      end
      else
      begin
        lo := GN div 3;
        ops := GOpRows;
        if ops < 0 then begin lo := 0; ops := GN; end
        else if ops = 0 then ops := 100000;
        Exec1(Sq, Format('DELETE FROM bench WHERE id BETWEEN %d AND %d', [lo, lo + ops - 1]));
        tCommit := NowUs;
        Exec1(Sq, 'COMMIT');
        t1 := NowUs;
        elapsedUs := t1 - t0;
        commitUs := t1 - tCommit;
      end;
      fsync1 := Eng.Wal.TotalFsyncCount;
      frames1 := Eng.Wal.TotalFramesWritten;
      walWr1 := Eng.Wal.TotalBytesWritten;
      Emit('ELAPSED_US', elapsedUs);
      Emit('COMMIT_US', commitUs);
      Emit('COMMIT_COUNT', commits);
      Emit('FSYNCS', fsync1 - fsync0);
      Emit('WAL_FRAMES', frames1 - frames0);
      Emit('WAL_WRITTEN', walWr1 - walWr0);
      Emit('OPS', ops);
    end
    else
    begin
      WriteLn(ErrOutput, 'bilinmeyen mode: ', mode);
      Halt(2);
    end;

    Emit('WAL_BYTES', FileBytes(GDb + '.wal'));
    Emit('DB_BYTES_PRE', FileBytes(GDb));

    t0 := NowUs;
    Eng.Checkpoint(True);
    t1 := NowUs;
    checkpointUs := t1 - t0;
    Emit('CHECKPOINT_US', checkpointUs);
    Emit('WAL_AFTER_CP', FileBytes(GDb + '.wal'));
    Emit('DB_BYTES_POST_CP', FileBytes(GDb));
    Emit('PEAK_RSS_KB', PeakRssKb);
  finally
    Sq.Free;
    Tb.Free;
    Be := nil;
  end;

  t0 := NowUs;
  VdbOpen(GDb, Be, False, False);
  t1 := NowUs;
  reopenUs := t1 - t0;
  Emit('REOPEN_US', reopenUs);
  try
    Eng := (Be as TVdbBackendV3).Engine;
    t0 := NowUs;
    verifyOk := Eng.VerifyEx(vmFull, True, rep);
    t1 := NowUs;
    verifyUs := t1 - t0;
    Emit('VERIFY_US', verifyUs);
    dbBytes := FileBytes(GDb);
    walBytes := FileBytes(GDb + '.wal');
    Tb := TVTableDb.CreateBackend(Be);
    Tb.Open(dir);
    Sq := TVSql.Create(Tb);
    try
      cntS := Scalar(Sq, 'SELECT COUNT(*) FROM bench');
      cnt := StrToInt64Def(cntS, -1);
      if mode = 'bulk_pkonly' then
        sumS := Scalar(Sq, 'SELECT SUM(val) FROM bench')
      else
        sumS := Scalar(Sq, 'SELECT SUM(val) FROM bench');
      sumVal := StrToInt64Def(sumS, -1);
    finally
      Sq.Free;
      Tb.Free;
    end;
    Emit('COUNT', cnt);
    Emit('SUM_VAL', sumVal);
    Emit('DB_BYTES_FINAL', dbBytes);
    Emit('WAL_BYTES_FINAL', walBytes);
    Emit('PEAK_RSS_KB_FINAL', PeakRssKb);
    Chk('verify', verifyOk, rep);
    if mode = 'delete_rollback' then
    begin
      cntS := Format('%d', [GN]);
      Chk('count_after_rollback', cnt = GN, Format('count=%d expect=%d', [cnt, GN]));
    end
    else if mode = 'delete_idx' then
    begin
      lo := GN div 3;
      ops := GOpRows;
      if ops < 0 then begin lo := 0; ops := GN; end
      else if ops = 0 then ops := 100000;
      Chk('count_after_delete', cnt = GN - ops,
        Format('count=%d expect=%d', [cnt, GN - ops]));
    end
    else
      Chk('count', cnt = GN, Format('count=%d expect=%d', [cnt, GN]));
  finally
    Be := nil;
  end;

  Emit('PEAK_RSS_KB_END', PeakRssKb);
  WriteLn(Format('SONUC: %d PASS, %d FAIL', [GPass, GFail]));
  Flush(Output);
  if GFail > 0 then Halt(1);
end.
