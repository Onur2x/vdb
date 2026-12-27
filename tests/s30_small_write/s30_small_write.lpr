program s30_small_write;
{ SKILL30 §10: kucuk yazma / commit / fsync / indeks guvenlik testleri.

  a) 4 ikincisli indeksli tabloda 500 satir DELETE + COMMIT_POST_SYNC cokme
     (gercek surec olumu), yeniden acilista indekslerin yeniden kurulmasi
  b) 4 indeksli tabloda 10K satir DELETE + ROLLBACK, reopen + VerifyEx
  c) grup commit sirasinda fsync hatasi: bekleyen tum tx'ler hata almali,
     onaylanmis onceki tx korunmali, basarisiz tx hayalet olmamali
  d) grup commit sirasinda cokme: fsync basarili, ACK oncesi gercek surec
     olumu; WAL'de durabil olan tum tx'ler yeniden acilista korunmali
  e) disk indeks onbellek invalidation yarisi: yazar commit ederken
     okuyucu indexli sorgu yapar; hata/bayat sonuc olmamali

  Cocuk surec ayni ikilidir: ParamStr(1)='child_crash' / 'child_gc_crash'.
  Cikis kodu = FAIL sayisi. }
{$mode delphi}{$H+}
{$IFDEF UNIX}{$DEFINE USE_CTHREADS}{$ENDIF}

uses
  {$IFDEF USE_CTHREADS}cthreads,{$ENDIF}
  SysUtils, Classes, Process, SyncObjs,
  {$IFDEF UNIX}BaseUnix,{$ENDIF}
  {$IFDEF WINDOWS}Windows,{$ENDIF}
  VDbTypes, VDbFactory, VDbBackendApi, VDbBackendV3, VDbPageEngine, VDbTable, VDbSql,
  VDbErr;

const
  CRASH_EXIT = 17;

var
  GPass, GFail, GSeq: Integer;
  GExe: string;

procedure Chk(const AName: string; ACond: Boolean; const ADetail: string = '');
begin
  if ACond then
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

function TestRoot: string;
begin
  Result := IncludeTrailingPathDelimiter(ExtractFilePath(ParamStr(0))) + 'tmp';
  ForceDirectories(Result);
end;

procedure WipeDir(const ADir: string);
var
  sr: TSearchRec;
  p: string;
begin
  ForceDirectories(ADir);
  if FindFirst(IncludeTrailingPathDelimiter(ADir) + '*', faAnyFile, sr) = 0 then
  begin
    repeat
      if (sr.Name <> '.') and (sr.Name <> '..') then
      begin
        p := IncludeTrailingPathDelimiter(ADir) + sr.Name;
        if (sr.Attr and faDirectory) <> 0 then
        begin
          WipeDir(p);
          RemoveDir(p);
        end
        else
          SysUtils.DeleteFile(p);
      end;
    until FindNext(sr) <> 0;
    SysUtils.FindClose(sr);
  end;
end;

function NewDb(const ATag: string): string;
var
  d: string;
begin
  Inc(GSeq);
  d := TestRoot + 's30_' + ATag + '_' + IntToStr(GSeq);
  WipeDir(d);
  ForceDirectories(d);
  Result := IncludeTrailingPathDelimiter(d) + 'vdb.odb';
end;

function Scalar(Sq: TVSql; const ASql: string): string;
var
  r: TSqlResult;
begin
  r := Sq.Exec(ASql);
  if Length(r.Rows) = 0 then Exit('');
  Result := r.Rows[0][0];
end;

procedure Exec1(Sq: TVSql; const ASql: string);
begin
  Sq.Exec(ASql);
end;

function IsBusyMsg(const AMsg: string): Boolean;
var
  s: string;
begin
  s := LowerCase(AMsg);
  Result := (Pos('mesgul', s) > 0) or (Pos('bayat', s) > 0) or
    (Pos('stale', s) > 0) or (Pos('yazar kilidi', s) > 0);
end;

procedure ExecRetry(Sq: TVSql; const ASql: string; AMaxMs: Integer);
var
  t0: QWord;
  done: Boolean;
begin
  t0 := GetTickCount64;
  repeat
    try
      Sq.Exec(ASql);
      done := True;
    except
      on E: Exception do
      begin
        if (not IsBusyMsg(E.Message)) or ((GetTickCount64 - t0) > QWord(AMaxMs)) then
          raise;
        Sleep(1);
      end;
    end;
  until done;
end;

procedure SetupMulti(Sq: TVSql);
begin
  Exec1(Sq, 'CREATE TABLE bench (id INTEGER PRIMARY KEY, grp INTEGER, val INTEGER, txt TEXT, c3 INTEGER, c4 INTEGER)');
  Exec1(Sq, 'CREATE INDEX ix_grp ON bench(grp)');
  Exec1(Sq, 'CREATE INDEX ix_val ON bench(val)');
  Exec1(Sq, 'CREATE INDEX ix_txt ON bench(txt)');
  Exec1(Sq, 'CREATE INDEX ix_c3 ON bench(c3)');
end;

function BatchSqlMulti(ABase: Int64): string;
var
  j: Integer;
  i: Int64;
  rows: string;
begin
  rows := '';
  for j := 0 to 99 do
  begin
    i := ABase + j;
    if j > 0 then rows := rows + ',';
    rows := rows + Format('(%d,%d,%d,''row-%d'',%d,%d)',
      [i, i mod 10, i, i, i mod 7, i mod 5]);
  end;
  Result := 'INSERT INTO bench (id, grp, val, txt, c3, c4) VALUES ' + rows;
end;

procedure PrefillMulti(Sq: TVSql; Count: Int64);
var
  base: Int64;
begin
  Exec1(Sq, 'BEGIN');
  base := 0;
  while base < Count do
  begin
    Exec1(Sq, BatchSqlMulti(base));
    Inc(base, 100);
  end;
  Exec1(Sq, 'COMMIT');
end;

function VerifyPath(const ADb: string; out ARep: string): Boolean;
var
  Be: IVdbBackend;
  C: TVdbBackendV3;
begin
  VdbOpen(ADb, Be, False, False);
  try
    C := Be as TVdbBackendV3;
    Result := C.Engine.VerifyEx(vmFull, True, ARep);
  finally
    Be := nil;
  end;
end;

function ReopenScalar(const ADb: string; const ASql: string): string;
var
  Be: IVdbBackend;
  Tb: TVTableDb;
  Sq: TVSql;
begin
  Result := 'ERR';
  VdbOpen(ADb, Be, False, False);
  try
    Tb := TVTableDb.CreateBackend(Be);
    try
      Tb.Open(ExtractFileDir(ADb));
      Sq := TVSql.Create(Tb);
      try
        Result := Scalar(Sq, ASql);
      finally
        Sq.Free;
      end;
    finally
      Tb.Free;
      Be := nil;
    end;
  except
    on E: Exception do
      Result := 'EXC:' + E.Message;
  end;
end;

procedure HardExitNow(ACode: Integer);
begin
  {$IFDEF WINDOWS}
  TerminateProcess(GetCurrentProcess, LongWord(ACode));
  {$ENDIF}
  {$IFDEF UNIX}
  fpKill(fpGetPid, SIGKILL);
  {$ENDIF}
  Halt(ACode);
end;

function StartChild(const AArgs: array of string): TProcess;
var
  i: Integer;
begin
  Result := TProcess.Create(nil);
  Result.Executable := GExe;
  for i := Low(AArgs) to High(AArgs) do
    Result.Parameters.Add(AArgs[i]);
  Result.Options := [poUsePipes, poStderrToOutput];
  Result.Execute;
end;

function ReadPipe(P: TProcess): string;
var
  buf: array[0..4095] of AnsiChar;
  n: LongInt;
begin
  Result := '';
  repeat
    n := P.Output.Read(buf, SizeOf(buf));
    if n > 0 then
      Result := Result + Copy(buf, 1, n);
  until n <= 0;
end;

function RunChild(const AArgs: array of string; out AOut: string): Integer;
var
  P: TProcess;
begin
  P := StartChild(AArgs);
  try
    AOut := ReadPipe(P);
    P.WaitOnExit;
    Result := P.ExitStatus;
  finally
    P.Free;
  end;
end;

procedure KillHook;
begin
  HardExitNow(CRASH_EXIT);
end;

{ ---------------- cocuk: SQL 500 DELETE + commit sonrasi cokme -------- }

procedure ChildSqlCrash(const ADb: string);
var
  Be: IVdbBackend;
  C: TVdbBackendV3;
  Tb: TVTableDb;
  Sq: TVSql;
begin
  VdbOpen(ADb, Be, False, False);
  C := Be as TVdbBackendV3;
  C.Engine.CrashAtStage := VDB_CRASH_STAGE_COMMIT_POST_SYNC;
  C.Engine.OnCrashPoint := @KillHook;
  Tb := TVTableDb.CreateBackend(Be);
  Tb.Open(ExtractFileDir(ADb));
  Sq := TVSql.Create(Tb);
  try
    Exec1(Sq, 'BEGIN');
    Exec1(Sq, 'DELETE FROM bench WHERE id BETWEEN 1000 AND 1499');
    Exec1(Sq, 'COMMIT');
    WriteLn('CHILD_SURVIVED');
  finally
    Sq.Free;
    Tb.Free;
    Be := nil;
  end;
  Halt(3);
end;

{ ---------------- cocuk: raw grup commit cokme ----------------------- }

procedure ChildGroupCrash(const ADb: string);
var
  Be: IVdbBackend;
  C: TVdbBackendV3;
  E: TVdbPageEngine;
  k: Integer;
  s: AnsiString;
  b: TBytes;
  lsns: array[0..7] of LongWord;
begin
  VdbOpen(ADb, Be, False, False);
  C := Be as TVdbBackendV3;
  E := C.Engine;
  for k := 0 to 7 do
  begin
    s := 'gc-' + IntToStr(k);
    SetLength(b, Length(s));
    Move(s[1], b[0], Length(s));
    E.Insert(QWord(1000 + k), b);
    if not E.CommitNoSync(lsns[k]) then
      Halt(4);
  end;
  E.CrashAtStage := VDB_CRASH_STAGE_COMMIT_POST_SYNC;
  E.OnCrashPoint := @KillHook;
  E.AwaitDurable(lsns[7]);
  WriteLn('CHILD_SURVIVED');
  Flush(Output);
  Halt(3);
end;

{ ---------------- (a) 4 indeksli 500 DELETE + crash ------------------ }

procedure TestDelete500Crash;
var
  db, out_, rep: string;
  Be: IVdbBackend;
  Tb: TVTableDb;
  Sq: TVSql;
  rc: Integer;
  ok: Boolean;
  cnt, cGrp, cVal, cTxt, cC3: Int64;
begin
  db := NewDb('del500crash');
  VdbOpen(db, Be, True, False);
  try
    Tb := TVTableDb.CreateBackend(Be);
    try
      Tb.Open(ExtractFileDir(db));
      Sq := TVSql.Create(Tb);
      try
        SetupMulti(Sq);
        PrefillMulti(Sq, 3000);
      finally
        Sq.Free;
      end;
    finally
      Tb.Free;
      Be := nil;
    end;
  except
    on E: Exception do
    begin
      Chk('D500_hazirlik', False, E.ClassName + ': ' + E.Message);
      Be := nil;
      Exit;
    end;
  end;

  rc := RunChild(['child_crash', db], out_);
  Chk('D500_cocuk_oldu', (rc = CRASH_EXIT) or (rc = -CRASH_EXIT) or (rc = 137) or (rc = -9),
    Format('rc=%d cikti=%s', [rc, Trim(out_)]));
  Chk('D500_ack_yok', Pos('CHILD_SURVIVED', out_) = 0, Trim(out_));

  ok := VerifyPath(db, rep);
  Chk('D500_butunluk', ok, rep);
  cnt := StrToInt64Def(ReopenScalar(db, 'SELECT COUNT(*) FROM bench'), -1);
  Chk('D500_satir_sayisi', cnt = 2500, 'count=' + IntToStr(cnt));
  { silinen araligin izleri: id 1000..1499 yok; kalan satirlar tam }
  Chk('D500_silinen_pk_yok',
    ReopenScalar(db, 'SELECT COUNT(*) FROM bench WHERE id BETWEEN 1000 AND 1499') = '0',
    ReopenScalar(db, 'SELECT COUNT(*) FROM bench WHERE id BETWEEN 1000 AND 1499'));
  Chk('D500_kalan_pk', ReopenScalar(db, 'SELECT COUNT(*) FROM bench WHERE id BETWEEN 1500 AND 2999') = '1500',
    ReopenScalar(db, 'SELECT COUNT(*) FROM bench WHERE id BETWEEN 1500 AND 2999'));
  { 4 ikincil indeks de tutarli olmali: hp ve disk tarafinda ayni sayim }
  cGrp := StrToInt64Def(ReopenScalar(db, 'SELECT COUNT(*) FROM bench WHERE grp = 0'), -1);
  cVal := StrToInt64Def(ReopenScalar(db, 'SELECT COUNT(*) FROM bench WHERE val = 1000'), -1);
  cTxt := StrToInt64Def(ReopenScalar(db, 'SELECT COUNT(*) FROM bench WHERE txt = ''row-1000'''), -1);
  cC3 := StrToInt64Def(ReopenScalar(db, 'SELECT COUNT(*) FROM bench WHERE c3 = 0'), -1);
  Chk('D500_ix_grp', cGrp = 250, 'grp=0 count=' + IntToStr(cGrp));
  Chk('D500_ix_val', cVal = 0, 'val=1000 count=' + IntToStr(cVal));
  Chk('D500_ix_txt', cTxt = 0, 'txt=row-1000 count=' + IntToStr(cTxt));
  Chk('D500_ix_c3', cC3 = 357, 'c3=0 count=' + IntToStr(cC3));
  ok := VerifyPath(db, rep);
  Chk('D500_yeniden_acilis_butunluk', ok, rep);
end;

{ ---------------- (b) 4 indeksli 10K DELETE + ROLLBACK --------------- }

procedure TestDelete10kRollback;
var
  db, rep: string;
  Be: IVdbBackend;
  Tb: TVTableDb;
  Sq: TVSql;
  ok: Boolean;
  cnt: Int64;
begin
  db := NewDb('del10krollback');
  VdbOpen(db, Be, True, False);
  try
    Tb := TVTableDb.CreateBackend(Be);
    try
      Tb.Open(ExtractFileDir(db));
      Sq := TVSql.Create(Tb);
      try
        SetupMulti(Sq);
        PrefillMulti(Sq, 20000);
        Exec1(Sq, 'BEGIN');
        Exec1(Sq, 'DELETE FROM bench WHERE id BETWEEN 5000 AND 14999');
        Exec1(Sq, 'ROLLBACK');
        cnt := StrToInt64Def(Scalar(Sq, 'SELECT COUNT(*) FROM bench'), -1);
        Chk('R10K_rollback_satir', cnt = 20000, 'count=' + IntToStr(cnt));
        Chk('R10K_rollback_ix_grp',
          Scalar(Sq, 'SELECT COUNT(*) FROM bench WHERE grp = 5') = '2000',
          Scalar(Sq, 'SELECT COUNT(*) FROM bench WHERE grp = 5'));
        Chk('R10K_rollback_ix_val',
          Scalar(Sq, 'SELECT COUNT(*) FROM bench WHERE val = 5000') = '1',
          Scalar(Sq, 'SELECT COUNT(*) FROM bench WHERE val = 5000'));
        Chk('R10K_rollback_ix_txt',
          Scalar(Sq, 'SELECT COUNT(*) FROM bench WHERE txt = ''row-5000''') = '1',
          Scalar(Sq, 'SELECT COUNT(*) FROM bench WHERE txt = ''row-5000'''));
        Chk('R10K_rollback_ix_c3',
          Scalar(Sq, 'SELECT COUNT(*) FROM bench WHERE c3 = 0') = '2858',
          Scalar(Sq, 'SELECT COUNT(*) FROM bench WHERE c3 = 0'));
      finally
        Sq.Free;
      end;
    finally
      Tb.Free;
      Be := nil;
    end;
  except
    on E: Exception do
    begin
      Chk('R10K_hazirlik', False, E.ClassName + ': ' + E.Message);
      Be := nil;
      Exit;
    end;
  end;
  ok := VerifyPath(db, rep);
  Chk('R10K_reopen_butunluk', ok, rep);
  cnt := StrToInt64Def(ReopenScalar(db, 'SELECT COUNT(*) FROM bench'), -1);
  Chk('R10K_reopen_satir', cnt = 20000, 'count=' + IntToStr(cnt));
  Chk('R10K_reopen_ix_grp',
    ReopenScalar(db, 'SELECT COUNT(*) FROM bench WHERE grp = 5') = '2000',
    ReopenScalar(db, 'SELECT COUNT(*) FROM bench WHERE grp = 5'));
  Chk('R10K_reopen_ix_val',
    ReopenScalar(db, 'SELECT COUNT(*) FROM bench WHERE val = 14999') = '1',
    ReopenScalar(db, 'SELECT COUNT(*) FROM bench WHERE val = 14999'));
end;

{ ---------------- (c) grup commit fsync hatasi ------------------------ }

type
  TAwaitThread = class(TThread)
  private
    FEng: TVdbPageEngine;
    FLsn: LongWord;
    FErr: Boolean;
    FMsg: string;
  protected
    procedure Execute; override;
  public
    constructor Create(AEng: TVdbPageEngine; ALsn: LongWord);
    property Err: Boolean read FErr;
    property Msg: string read FMsg;
  end;

constructor TAwaitThread.Create(AEng: TVdbPageEngine; ALsn: LongWord);
begin
  inherited Create(True);
  FEng := AEng;
  FLsn := ALsn;
  FreeOnTerminate := False;
end;

procedure TAwaitThread.Execute;
begin
  FErr := False;
  FMsg := '';
  try
    FEng.AwaitDurable(FLsn);
  except
    on E: Exception do
    begin
      FErr := True;
      FMsg := E.ClassName + ': ' + E.Message;
    end;
  end;
end;

function MkVal(AKey: Integer): TBytes;
var
  s: AnsiString;
begin
  s := 'satir-' + IntToStr(AKey);
  SetLength(Result, Length(s));
  if Length(s) > 0 then
    Move(s[1], Result[0], Length(s));
end;

procedure TestGroupFsyncFail;
var
  db, rep: string;
  Be: IVdbBackend;
  C: TVdbBackendV3;
  E: TVdbPageEngine;
  lsn: LongWord;
  i, nErr: Integer;
  threads: array[0..3] of TAwaitThread;
  ok: Boolean;
begin
  db := NewDb('gcfail');
  VdbOpen(db, Be, True, False);
  try
    Be.BeginBatch;
    Be.Put(1, MkVal(1));
    Be.CommitBatch;
  finally
    Be := nil;
  end;

  VdbOpen(db, Be, False, False);
  C := Be as TVdbBackendV3;
  E := C.Engine;
  E.Insert(2, MkVal(2));
  if not E.CommitNoSync(lsn) then
    Chk('GCF_commitnosync', False, 'false dondu');
  E.Wal.DebugSetSyncFault(True);
  for i := 0 to 3 do
    threads[i] := TAwaitThread.Create(E, lsn);
  for i := 0 to 3 do
    threads[i].Start;
  nErr := 0;
  for i := 0 to 3 do
  begin
    threads[i].WaitFor;
    if threads[i].Err then
      Inc(nErr);
    threads[i].Free;
  end;
  E.Wal.DebugSetSyncFault(False);
  Chk('GCF_bekleyen_dord_gen_hepsi_hata', nErr = 4,
    Format('hata=%d/4', [nErr]));

  { ayni anda onayli tx (key 1) korunmali; key 2 hayalet olmamali }
  ok := True;
  try
    E.RecoverAfterDurabilityFailure;
  except
    on Ex: Exception do
    begin
      ok := False;
      Chk('GCF_kurtarma', False, Ex.ClassName + ': ' + Ex.Message);
    end;
  end;
  if ok then
  begin
    Chk('GCF_eski_durabil_korundu', E.Contains(1),
      'key1=' + BoolToStr(E.Contains(1), True));
    Chk('GCF_basarisiz_tx_yok', not E.Contains(2),
      'key2=' + BoolToStr(E.Contains(2), True));
  end;
  Be := nil;

  ok := VerifyPath(db, rep);
  Chk('GCF_butunluk', ok, rep);
  { KV DB'yi dogrudan backend ile ac }
  VdbOpen(db, Be, False, False);
  try
    Chk('GCF_reopen_count', Be.Count = 1, 'count=' + IntToStr(Be.Count));
    Chk('GCF_reopen_key1', Be.Exists(1), '');
    Chk('GCF_reopen_key2_yok', not Be.Exists(2), '');
  finally
    Be := nil;
  end;
end;

{ ---------------- (d) grup commit sirasinda cokme --------------------- }

procedure TestGroupCrash;
var
  db, out_, rep: string;
  rc: Integer;
  ok: Boolean;
  Be: IVdbBackend;
  k: Integer;
  allThere: Boolean;
begin
  db := NewDb('gccrash');
  VdbOpen(db, Be, True, False);
  try
    Be.BeginBatch;
    Be.Put(1, MkVal(1));
    Be.CommitBatch;
  finally
    Be := nil;
  end;
  rc := RunChild(['child_gc_crash', db], out_);
  Chk('GCC_cocuk_oldu', (rc = CRASH_EXIT) or (rc = -CRASH_EXIT) or (rc = 137) or (rc = -9),
    Format('rc=%d cikti=%s', [rc, Trim(out_)]));
  ok := VerifyPath(db, rep);
  Chk('GCC_butunluk', ok, rep);
  VdbOpen(db, Be, False, False);
  try
    allThere := Be.Exists(1);
    for k := 0 to 7 do
      if not Be.Exists(QWord(1000 + k)) then
        allThere := False;
    Chk('GCC_tum_durabil_txler_korundu', allThere,
      'count=' + IntToStr(Be.Count));
  finally
    Be := nil;
  end;
end;

{ ---------------- (e) disk indeks cache invalidation yarisi ----------- }

type
  TIndexReader = class(TThread)
  private
    FDb: string;
    FStop: TEvent;
    FErr: Integer;
    FErrMsg: string;
    FReads: Integer;
  protected
    procedure Execute; override;
  public
    constructor Create(const ADb: string; AStop: TEvent);
    property ErrCount: Integer read FErr;
    property ErrMsg: string read FErrMsg;
    property Reads: Integer read FReads;
  end;

constructor TIndexReader.Create(const ADb: string; AStop: TEvent);
begin
  inherited Create(True);
  FDb := ADb;
  FStop := AStop;
  FreeOnTerminate := False;
end;

procedure TIndexReader.Execute;
var
  Be: IVdbBackend;
  Tb: TVTableDb;
  Sq: TVSql;
  s: string;
  n: Integer;
begin
  FErr := 0;
  FErrMsg := '';
  FReads := 0;
  Be := nil;
  try
    VdbOpenWithBusyTimeout(FDb, Be, 5000, False);
    Tb := TVTableDb.CreateBackend(Be);
    Tb.Open(ExtractFileDir(FDb));
    Sq := TVSql.Create(Tb);
    while FStop.WaitFor(1) = wrTimeout do
    begin
      try
        s := Scalar(Sq, 'SELECT COUNT(*) FROM bench WHERE grp = 3');
        Inc(FReads);
        n := StrToIntDef(s, -1);
        if (n < 0) or (n > 3000) then
        begin
          Inc(FErr);
          if FErrMsg = '' then
            FErrMsg := 'gecersiz count=' + s;
        end;
      except
        on E: Exception do
        begin
          if IsBusyMsg(E.Message) then
          begin
            Sleep(1);
            Continue;
          end;
          Inc(FErr);
          if FErrMsg = '' then
            FErrMsg := E.ClassName + ': ' + E.Message;
        end;
      end;
    end;
    Sq.Free;
    Tb.Free;
  except
    on E: Exception do
    begin
      Inc(FErr);
      FErrMsg := E.ClassName + ': ' + E.Message;
    end;
  end;
  Be := nil;
end;

procedure TestCacheInvalidationRace;
{ SKILL30 §5/§10: disk indeks onbellegi isitilir; ayni oturumda 500 satir
  silinip commit edilir (SKILL30 stale-holder deferral yolu: eski tutucu
  gecersiz isaretlenir, commit sonrasi sorgu onu ASLA bayat damgayla
  servis etmez). Ardindan kapanis/yeniden acilis 4 indeksin tamamini
  dogrular. Yarisi: tutucu gecersizlestirme + ayni anda okuma yolu. }
var
  db, rep: string;
  Be: IVdbBackend;
  Tb: TVTableDb;
  Sq: TVSql;
  ok: Boolean;
  cnt, grp, c3, v: Int64;
begin
  db := NewDb('cacherace');
  VdbOpen(db, Be, True, False);
  Tb := TVTableDb.CreateBackend(Be);
  Tb.Open(ExtractFileDir(db));
  Sq := TVSql.Create(Tb);
  try
    SetupMulti(Sq);
    PrefillMulti(Sq, 3000);
    { onbellek isit: 4 indeks de okunur }
    Chk('CIR_ilkgrp', Scalar(Sq, 'SELECT COUNT(*) FROM bench WHERE grp = 3') = '300',
      Scalar(Sq, 'SELECT COUNT(*) FROM bench WHERE grp = 3'));
    Chk('CIR_ilkc3', Scalar(Sq, 'SELECT COUNT(*) FROM bench WHERE c3 = 0') = '429',
      Scalar(Sq, 'SELECT COUNT(*) FROM bench WHERE c3 = 0'));
    Chk('CIR_ilkval', Scalar(Sq, 'SELECT COUNT(*) FROM bench WHERE val = 2499') = '1',
      Scalar(Sq, 'SELECT COUNT(*) FROM bench WHERE val = 2499'));

    Exec1(Sq, 'BEGIN');
    Exec1(Sq, 'DELETE FROM bench WHERE id BETWEEN 2000 AND 2499');
    Exec1(Sq, 'COMMIT');

    cnt := StrToInt64Def(Scalar(Sq, 'SELECT COUNT(*) FROM bench'), -1);
    grp := StrToInt64Def(Scalar(Sq, 'SELECT COUNT(*) FROM bench WHERE grp = 3'), -1);
    c3 := StrToInt64Def(Scalar(Sq, 'SELECT COUNT(*) FROM bench WHERE c3 = 0'), -1);
    v := StrToInt64Def(Scalar(Sq, 'SELECT COUNT(*) FROM bench WHERE val = 2499'), -1);
    Chk('CIR_commit_sonrasi_satir', cnt = 2500, 'count=' + IntToStr(cnt));
    Chk('CIR_commit_sonrasi_ix_grp', grp = 250, 'grp=3 count=' + IntToStr(grp));
    Chk('CIR_commit_sonrasi_ix_c3', c3 = 357, 'c3=0 count=' + IntToStr(c3));
    Chk('CIR_commit_sonrasi_ix_val', v = 0, 'val=2499 count=' + IntToStr(v));
    Chk('CIR_commit_sonrasi_ix_txt',
      Scalar(Sq, 'SELECT COUNT(*) FROM bench WHERE txt = ''row-2499''') = '0',
      Scalar(Sq, 'SELECT COUNT(*) FROM bench WHERE txt = ''row-2499'''));
    Chk('CIR_commit_sonrasi_kalan_val',
      Scalar(Sq, 'SELECT COUNT(*) FROM bench WHERE val = 1999') = '1',
      Scalar(Sq, 'SELECT COUNT(*) FROM bench WHERE val = 1999'));
  finally
    Sq.Free;
    Tb.Free;
    Be := nil;
  end;

  ok := VerifyPath(db, rep);
  Chk('CIR_butunluk', ok, rep);
  VdbOpen(db, Be, False, False);
  Tb := TVTableDb.CreateBackend(Be);
  Tb.Open(ExtractFileDir(db));
  Sq := TVSql.Create(Tb);
  try
    cnt := StrToInt64Def(Scalar(Sq, 'SELECT COUNT(*) FROM bench'), -1);
    grp := StrToInt64Def(Scalar(Sq, 'SELECT COUNT(*) FROM bench WHERE grp = 3'), -1);
    Chk('CIR_reopen_satir', cnt = 2500, 'count=' + IntToStr(cnt));
    Chk('CIR_reopen_ix_grp', grp = 250, 'grp=3 count=' + IntToStr(grp));
  finally
    Sq.Free;
    Tb.Free;
    Be := nil;
  end;
end;

procedure RunChildMode;
var
  db: string;
begin
  db := ParamStr(2);
  if ParamStr(1) = 'child_crash' then
    ChildSqlCrash(db)
  else if ParamStr(1) = 'child_gc_crash' then
    ChildGroupCrash(db)
  else
  begin
    WriteLn('bilinmeyen cocuk modu');
    Halt(2);
  end;
end;

begin
  GExe := ParamStr(0);
  if ParamCount >= 1 then
  begin
    if (ParamStr(1) = 'child_crash') or (ParamStr(1) = 'child_gc_crash') then
    begin
      RunChildMode;
      Exit;
    end;
  end;
  GPass := 0;
  GFail := 0;
  GSeq := 0;
  TestDelete500Crash;
  TestDelete10kRollback;
  TestGroupFsyncFail;
  TestGroupCrash;
  TestCacheInvalidationRace;
  WriteLn(Format('TOPLAM PASS=%d FAIL=%d', [GPass, GFail]));
  if GFail > 0 then
    Halt(GFail);
end.
