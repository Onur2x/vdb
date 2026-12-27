program s30_group_commit;
{ SKILL30 §3.2: grup commit matrisi. Paylasilan TEK TVdbPageEngine uzerinde
  N yazici thread, her biri A TX yapar:
    kilit al (lock bekleme olculur)
    Engine.Insert(tekil anahtar, kucuk deger)
    Engine.CommitNoSync(lsn)
    kilidi birak
    Engine.AwaitDurable(lsn)
  Commit gecikmesi = kilit alindiktan sonra duyurabilir olma (AwaitDurable
  bitisi). Toplam gecikme = islem basindan duyurabilir olmaya. Boylece grup
  commit'in fsync'leri paylasmasi ve kilit kuyrugu ayri gorulur.

  Kullanim: s30_group_commit <db> <writers> <tx_per_writer>
  Cikti: RESULT ... KEY=VALUE satiri + PASS/FAIL satirlari. }
{$mode delphi}{$H+}

uses
  {$IFDEF UNIX}cthreads, BaseUnix,{$ENDIF}
  {$IFDEF MSWINDOWS}Windows,{$ENDIF}
  SysUtils, Classes, SyncObjs,
  VDbTypes, VDbFactory, VDbBackendApi, VDbBackendV3, VDbPageEngine,
  VDbPageWal;

const
  CRASH_EXIT = 17;

var
  GEng: TVdbPageEngine;
  GLock: TCriticalSection;
  GStart: TEvent;
  GWriters, GTxPerWriter: Integer;
  GPass, GFail: Integer;

type
  TInts = array of Int64;

  TWriter = class(TThread)
  public
    Idx: Integer;
    Commits: TInts;
    Totals: TInts;
    Waits: TInts;
    Ok, Failed: Integer;
    ErrMsg: string;
    MaxFsync: Int64;
    constructor Create(AIdx: Integer);
    procedure Execute; override;
  end;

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
end;

function Percentile(const A: TInts; APct: Integer): Int64;
var
  b: TInts;
  i, j, n, k: Integer;
  t: Int64;
begin
  n := Length(A);
  if n = 0 then Exit(0);
  SetLength(b, n);
  for i := 0 to n - 1 do b[i] := A[i];
  for i := 1 to n - 1 do
  begin
    t := b[i];
    j := i - 1;
    while (j >= 0) and (b[j] > t) do
    begin
      b[j + 1] := b[j];
      Dec(j);
    end;
    b[j + 1] := t;
  end;
  k := (n * APct) div 100;
  if k >= n then k := n - 1;
  Result := b[k];
end;

procedure Wipe(const ADir: string);
var
  sr: TSearchRec;
  d: string;
begin
  ForceDirectories(ADir);
  d := IncludeTrailingPathDelimiter(ADir);
  if FindFirst(d + '*', faAnyFile, sr) = 0 then
  begin
    repeat
      if (sr.Name <> '.') and (sr.Name <> '..') then
      begin
        if (sr.Attr and faDirectory) <> 0 then
          Wipe(d + sr.Name)
        else
          SysUtils.DeleteFile(d + sr.Name);
      end;
    until FindNext(sr) <> 0;
    FindClose(sr);
  end;
end;

function MkVal(const S: string): TBytes;
begin
  SetLength(Result, Length(S));
  if Length(S) > 0 then Move(S[1], Result[0], Length(S));
end;

constructor TWriter.Create(AIdx: Integer);
begin
  inherited Create(True);
  Idx := AIdx;
  SetLength(Commits, GTxPerWriter);
  SetLength(Totals, GTxPerWriter);
  SetLength(Waits, GTxPerWriter);
  Ok := 0;
  Failed := 0;
  MaxFsync := 0;
end;

procedure TWriter.Execute;
var
  i: Integer;
  key: QWord;
  lsn: LongWord;
  t0, t1, t2, t3: Int64;
  b: TBytes;
  fs0, fs1: Int64;
begin
  try
    GStart.WaitFor(INFINITE);
    for i := 0 to GTxPerWriter - 1 do
    begin
      key := QWord(Idx + 1) * 100000000 + QWord(i + 1);
      b := MkVal('g' + IntToStr(i));
      t0 := NowUs;
      GLock.Enter;
      t1 := NowUs;
      if not GEng.Insert(key, b) then
      begin
        Inc(Failed);
        GLock.Leave;
        Continue;
      end;
      if not GEng.CommitNoSync(lsn) then
      begin
        Inc(Failed);
        GLock.Leave;
        Continue;
      end;
      { WAL sert tavani (64MB) asilmadan periyodik checkpoint. Kilit
        altinda yapilir; checkpoint commit'leri duraklatir ve bu gecikmeye
        yansir (durusuz sonuc raporlanir). }
      if GEng.Wal.Bytes > 32 * 1024 * 1024 then
        GEng.Checkpoint(True);
      GLock.Leave;
      t2 := NowUs;
      GEng.AwaitDurable(lsn);
      t3 := NowUs;
      fs0 := GEng.Wal.TotalFsyncCount;
      if fs0 > MaxFsync then MaxFsync := fs0;
      Commits[i] := t3 - t2;
      Totals[i] := t3 - t0;
      Waits[i] := t1 - t0;
      Inc(Ok);
    end;
  except
    on E: Exception do
    begin
      ErrMsg := E.ClassName + ': ' + E.Message;
      Inc(Failed);
    end;
  end;
end;

var
  Be: IVdbBackend;
  dir, db: string;
  writers: array of TWriter;
  i, j, totalOk, totalFailed: Integer;
  allCommits, allTotals, allWaits: TInts;
  t0, t1, elapsed: Int64;
  fsBefore, fsAfter, bytesBefore, bytesAfter, framesBefore, framesAfter: Int64;
  txPerS: Double;
  fsyncPerCommit, avgGroup: Double;
  e0, e1: string;
begin
  if ParamCount < 3 then
  begin
    WriteLn(ErrOutput, 'kullanim: s30_group_commit <db> <writers> <tx_per_writer>');
    Halt(2);
  end;
  db := ParamStr(1);
  GWriters := StrToIntDef(ParamStr(2), 4);
  GTxPerWriter := StrToIntDef(ParamStr(3), 1000);
  if (GWriters < 1) or (GTxPerWriter < 1) then Halt(2);
  dir := ExtractFileDir(db);
  Wipe(dir);
  ForceDirectories(dir);

  VdbOpen(db, Be, True, False);
  Be.DurableOnFlush := True;
  GEng := (Be as TVdbBackendV3).Engine;
  GLock := TCriticalSection.Create;
  GStart := TEvent.Create(nil, True, False, '');
  try
    fsBefore := GEng.Wal.TotalFsyncCount;
    bytesBefore := GEng.Wal.TotalBytesWritten;
    framesBefore := GEng.Wal.TotalFramesWritten;

    SetLength(writers, GWriters);
    for i := 0 to GWriters - 1 do
      writers[i] := TWriter.Create(i);
    t0 := NowUs;
    for i := 0 to GWriters - 1 do
      writers[i].Start;
    GStart.SetEvent;
    for i := 0 to GWriters - 1 do
      writers[i].WaitFor;
    t1 := NowUs;

    fsAfter := GEng.Wal.TotalFsyncCount;
    bytesAfter := GEng.Wal.TotalBytesWritten;
    framesAfter := GEng.Wal.TotalFramesWritten;

    totalOk := 0;
    totalFailed := 0;
    SetLength(allCommits, GWriters * GTxPerWriter);
    SetLength(allTotals, GWriters * GTxPerWriter);
    SetLength(allWaits, GWriters * GTxPerWriter);
    j := 0;
    for i := 0 to GWriters - 1 do
    begin
      Inc(totalOk, writers[i].Ok);
      Inc(totalFailed, writers[i].Failed);
      if writers[i].ErrMsg <> '' then
        WriteLn('WRITER_ERR idx=', i, ' ', writers[i].ErrMsg);
      for j := 0 to High(writers[i].Commits) do
        if i * GTxPerWriter + j < Length(allCommits) then
        begin
          allCommits[i * GTxPerWriter + j] := writers[i].Commits[j];
          allTotals[i * GTxPerWriter + j] := writers[i].Totals[j];
          allWaits[i * GTxPerWriter + j] := writers[i].Waits[j];
        end;
      writers[i].Free;
    end;
    SetLength(allCommits, totalOk);
    SetLength(allTotals, totalOk);
    SetLength(allWaits, totalOk);

    elapsed := t1 - t0;
    if elapsed < 1 then elapsed := 1;
    txPerS := totalOk * 1000000.0 / elapsed;
    if totalOk > 0 then
      fsyncPerCommit := (fsAfter - fsBefore) / totalOk
    else
      fsyncPerCommit := 0;
    if (fsAfter - fsBefore) > 0 then
      avgGroup := totalOk / (fsAfter - fsBefore)
    else
      avgGroup := 0;

    WriteLn(Format('RESULT writers=%d tx_per_writer=%d total_tx=%d ok=%d failed=%d ' +
      'elapsed_us=%d tx_per_s=%.1f p50_commit_us=%d p95_commit_us=%d ' +
      'p99_commit_us=%d p50_total_us=%d p95_total_us=%d p99_total_us=%d ' +
      'p50_lock_us=%d p95_lock_us=%d p99_lock_us=%d fsyncs=%d ' +
      'fsync_per_commit=%.4f avg_group=%.1f wal_bytes=%d wal_frames=%d',
      [GWriters, GTxPerWriter, GWriters * GTxPerWriter, totalOk, totalFailed,
       elapsed, txPerS,
       Percentile(allCommits, 50), Percentile(allCommits, 95), Percentile(allCommits, 99),
       Percentile(allTotals, 50), Percentile(allTotals, 95), Percentile(allTotals, 99),
       Percentile(allWaits, 50), Percentile(allWaits, 95), Percentile(allWaits, 99),
       fsAfter - fsBefore, fsyncPerCommit, avgGroup,
       bytesAfter - bytesBefore, framesAfter - framesBefore]));

    Chk('gc_all_ok', totalFailed = 0, Format('ok=%d failed=%d', [totalOk, totalFailed]));
    Chk('gc_fsync_shared', (fsAfter - fsBefore) <= totalOk,
      Format('fsync=%d tx=%d', [fsAfter - fsBefore, totalOk]));
    Chk('gc_wal_written', (bytesAfter - bytesBefore) > 0,
      Format('bytes=%d frames=%d', [bytesAfter - bytesBefore, framesAfter - framesBefore]));
  finally
    GStart.Free;
    GLock.Free;
    Be := nil;
  end;

  { Yeniden acma: tum anahtarlar durabil ve VerifyEx temiz olmali. }
  VdbOpen(db, Be, False, False);
  try
    if not (Be as TVdbBackendV3).Engine.VerifyEx(vmFull, True, e1) then
      e0 := e1 else e0 := '';
    Chk('gc_reopen_verify', e0 = '', e1);
    Chk('gc_reopen_count', Be.Count = GWriters * GTxPerWriter,
      Format('count=%d', [Be.Count]));
    Be := nil;
  finally
    Be := nil;
  end;

  WriteLn(Format('SONUC: %d PASS, %d FAIL', [GPass, GFail]));
  if GFail > 0 then Halt(1);
end.
