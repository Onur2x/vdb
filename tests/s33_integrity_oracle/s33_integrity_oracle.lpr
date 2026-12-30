program s33_integrity_oracle;
{ SKILL33 §6 (F): Bagimsiz veri butunlugu oracle'i + VerifyEx birlikte.
  Senaryolar:
  1) Eszamanli INSERT (4 yazar, PK + UNIQUE + ikincil indeks)
  2) Eszamanli UPDATE (4 yazar, indeksli kolon + deger)
  3) Eszamanli DELETE (4 yazar)
  4) Duplicate PK reddi (oracle degismez)
  5) Duplicate UNIQUE reddi (tekildiz ve UPDATE cakismasi)
  6) ROLLBACK (INSERT/UPDATE/DELETE geri alinir)
  7) COMMIT PRE_SYNC / POST_SYNC cokmesi + reopen oracle
  8) CHECKPOINT BEFORE_FLUSH / AFTER_FLUSH cokmesi + reopen oracle
  9) WAL limit asimi: net ret, rollback, onceki commit'ler korunur
  10) Checkpoint + reopen + VerifyEx + ikincil indeks/UNIQUE/PK oracle

  Her senaryoda bagimsiz SQL oracle: COUNT, SUM(id), SUM(seq), SUM(v),
  MIN(id), MAX(id), COUNT(DISTINCT id), eksik ID probe, PK probe,
  tam sirali dataset + FNV hash, ikincil indeks sorgusu, PK/UNIQUE ret,
  VerifyEx(vmFull, True), reopen sonrasi tekrar.
  Kullanim: s33_integrity_oracle [dizin] }
{$mode delphi}{$H+}

uses
  {$IFDEF UNIX}cthreads, BaseUnix,{$ENDIF}
  {$IFDEF WINDOWS}Windows,{$ENDIF}
  SysUtils, Classes, SyncObjs, Process, VDbMM, VDbBackendApi, VDbBackendV3,
  VDbPageEngine, VDbTable, VDbSql, VDbErr, VDbFactory;

const
  MAXID = 1000;
  CRASH_BASE = 60;
  CRASH_CHILD = 100;
  CRASH_EXIT = 17;
  MAX_RETRY = 500;
  LOCK_WAIT_MS = 30000;
  FNVBASE = 2166136261;
  FNVBODY = 16777619;

type
  TOpKind = (okInsert, okUpdate, okDelete);

var
  GPass, GFail: Integer;
  GExe, GDb, GDir: string;
  ExpP: array[1..MAXID] of Boolean;
  GExpSeq: array[1..MAXID] of Int64;
  GExpV: array[1..MAXID] of Int64;
  GStart: TEvent;

procedure Chk(const AName: string; ACond: Boolean; const ADetail: string);
begin
  if ACond then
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

procedure WipeDir(const D: string);
var
  sr: TSearchRec;
begin
  ForceDirectories(D);
  if FindFirst(IncludeTrailingPathDelimiter(D) + '*', faAnyFile, sr) = 0 then
  begin
    repeat
      if (sr.Name <> '.') and (sr.Name <> '..') then
        SysUtils.DeleteFile(IncludeTrailingPathDelimiter(D) + sr.Name);
    until FindNext(sr) <> 0;
    FindClose(sr);
  end;
end;

function IsCrashRc(ARc: Integer): Boolean;
begin
  Result := (ARc = CRASH_EXIT) or (ARc = -9) or (ARc = 9) or (ARc = 137);
end;

function QInt(Sq: TVSql; const ASql: string): Int64;
var
  r: TSqlResult;
begin
  Result := -1;
  r := Sq.Exec(ASql);
  if (Length(r.Rows) = 1) and (Length(r.Rows[0]) >= 1) then
    Result := StrToInt64Def(Trim(r.Rows[0][0]), -1);
end;

procedure ResetExp;
var
  i: Integer;
begin
  for i := 1 to MAXID do
  begin
    ExpP[i] := False;
    GExpSeq[i] := 0;
    GExpV[i] := 0;
  end;
end;

procedure InsAll(Sq: TVSql; AFrom, ATo: Integer);
var
  i: Integer;
begin
  for i := AFrom to ATo do
  begin
    Sq.Exec(Format('INSERT INTO t (id, grp, seq, v) VALUES (%d, %d, %d, %d)',
      [i, i mod 10, (i) * 7, (i) * 10 + 1]));
    ExpP[i] := True;
    GExpSeq[i] := (i) * 7;
    GExpV[i] := (i) * 10 + 1;
  end;
end;

function VerifyDbRo(const APath: string; out ARep: string): Boolean;
var
  BeC: TVdbBackendV3;
begin
  ARep := '';
  Result := False;
  BeC := nil;
  try
    try
      BeC := TVdbBackendV3.CreateReadOnly(APath);
      Result := BeC.Engine.VerifyEx(vmFull, True, ARep);
    except
      on E: Exception do
      begin
        ARep := E.ClassName + ': ' + E.Message;
        Result := False;
      end;
    end;
  finally
    BeC := nil;
  end;
end;

function IsTransient(const AMsg: string): Boolean;
begin
  Result := (Pos('yazma cakismasi', AMsg) > 0) or
    (Pos('mesgul', AMsg) > 0) or (Pos('busy', AMsg) > 0) or
    (Pos('onbellek tazelenemez', AMsg) > 0) or
    (Pos('kilit', AMsg) > 0);
end;

function TryExecRetry(Sq: TVSql; const ASql: string; out AMsg: string): Boolean;
var
  attempt: Integer;
begin
  Result := False;
  AMsg := '';
  for attempt := 1 to MAX_RETRY do
  begin
    try
      Sq.Exec(ASql);
      Result := True;
      Exit;
    except
      on E: Exception do
      begin
        AMsg := E.ClassName + ': ' + E.Message;
        if not IsTransient(E.Message) then Exit;
        Sleep(1);
      end;
    end;
  end;
end;

{ --- Bagimsiz SQL oracle + VerifyEx + reopen --- }
function OracleCheck(const ANote: string; out ADetail: string): Boolean;
var
  BeC: TVdbBackendV3;
  Be: IVdbBackend;
  Tb: TVTableDb;
  Sq: TVSql;
  r: TSqlResult;
  i, j, rows: Integer;
  expCnt, expSum, expSeq, expV, expMin, expMax: Int64;
  gotCnt, gotSum, gotSeq, gotV, gotMin, gotMax, gotDistinct: Int64;
  fnv: LongWord;
  firstId, secondId: Integer;
  ok, allOk: Boolean;
  rep, msg, s: string;
  s1: string;
begin
  allOk := True;
  ADetail := '';
  expCnt := 0; expSum := 0; expSeq := 0; expV := 0;
  expMin := 0; expMax := 0;
  for i := 1 to MAXID do
    if ExpP[i] then
    begin
      if expCnt = 0 then expMin := i;
      expMax := i;
      Inc(expCnt);
      Inc(expSum, i);
      Inc(expSeq, GExpSeq[i]);
      Inc(expV, GExpV[i]);
    end;

  BeC := TVdbBackendV3.Create(GDb, False, 512, 4000);
  Be := BeC;
  Be.DurableOnFlush := True;
  Tb := TVTableDb.CreateBackend(Be);
  Tb.Open(GDir);
  Sq := TVSql.Create(Tb);
  try
    r := Sq.Exec('SELECT COUNT(*), COALESCE(SUM(id),0), COALESCE(SUM(seq),0), ' +
      'COALESCE(SUM(v),0), COALESCE(MIN(id),0), COALESCE(MAX(id),0), ' +
      'COUNT(DISTINCT id) FROM t');
    gotCnt := -1; gotSum := -1; gotSeq := -1; gotV := -1;
    gotMin := -1; gotMax := -1; gotDistinct := -1;
    if (Length(r.Rows) = 1) and (Length(r.Rows[0]) >= 7) then
    begin
      gotCnt := StrToInt64Def(Trim(r.Rows[0][0]), -1);
      gotSum := StrToInt64Def(Trim(r.Rows[0][1]), -1);
      gotSeq := StrToInt64Def(Trim(r.Rows[0][2]), -1);
      gotV := StrToInt64Def(Trim(r.Rows[0][3]), -1);
      gotMin := StrToInt64Def(Trim(r.Rows[0][4]), -1);
      gotMax := StrToInt64Def(Trim(r.Rows[0][5]), -1);
      gotDistinct := StrToInt64Def(Trim(r.Rows[0][6]), -1);
    end;
    if (gotCnt <> expCnt) or (gotSum <> expSum) or (gotSeq <> expSeq) or
       (gotV <> expV) or (gotMin <> expMin) or (gotMax <> expMax) or
       (gotDistinct <> expCnt) then
    begin
      allOk := False;
      ADetail := ADetail + Format(' [agg got cnt=%d sum=%d seq=%d v=%d min=%d max=%d dist=%d exp cnt=%d sum=%d seq=%d v=%d min=%d max=%d]',
        [gotCnt, gotSum, gotSeq, gotV, gotMin, gotMax, gotDistinct,
         expCnt, expSum, expSeq, expV, expMin, expMax]);
    end;

    { Siralı tam dataset + FNV hash + ikincil indeks/UNIQUE probe }
    fnv := FNVBASE;
    r := Sq.Exec('SELECT id, grp, seq, v FROM t ORDER BY id');
    rows := Length(r.Rows);
    j := 0;
    if rows <> expCnt then
    begin
      allOk := False;
      ADetail := ADetail + Format(' [rows=%d exp=%d]', [rows, expCnt]);
    end;
    for i := 0 to rows - 1 do
    begin
      if Length(r.Rows[i]) >= 4 then
      begin
        s := r.Rows[i][0] + '|' + r.Rows[i][1] + '|' + r.Rows[i][2] + '|' + r.Rows[i][3] + ';';
        for j := 1 to Length(s) do
        begin
          fnv := fnv xor Ord(s[j]);
          fnv := (fnv * FNVBODY) and $FFFFFFFF;
        end;
      end;
    end;

    { Her beklenen satir icin PK probe ve ikincil indeks sorgusu }
    for i := 1 to MAXID do
      if ExpP[i] then
      begin
        r := Sq.Exec(Format('SELECT seq, v FROM t WHERE id = %d', [i]));
        if (Length(r.Rows) <> 1) or (Length(r.Rows[0]) < 2) or
           (StrToInt64Def(Trim(r.Rows[0][0]), -2) <> GExpSeq[i]) or
           (StrToInt64Def(Trim(r.Rows[0][1]), -2) <> GExpV[i]) then
        begin
          allOk := False;
          ADetail := ADetail + Format(' [pk probe id=%d]', [i]);
          Break;
        end;
        r := Sq.Exec(Format('SELECT id FROM t WHERE seq = %d', [GExpSeq[i]]));
        if (Length(r.Rows) <> 1) or (Trim(r.Rows[0][0]) <> IntToStr(i)) then
        begin
          allOk := False;
          ADetail := ADetail + Format(' [ix probe seq=%d id=%d rows=%d]',
            [GExpSeq[i], i, Length(r.Rows)]);
          Break;
        end;
      end;

    { Eksik ID probe: ilk 5 beklenmeyen ID COUNT=0 olmali }
    j := 0;
    for i := 1 to MAXID do
      if not ExpP[i] then
      begin
        if QInt(Sq, Format('SELECT COUNT(*) FROM t WHERE id = %d', [i])) <> 0 then
        begin
          allOk := False;
          ADetail := ADetail + Format(' [missing id=%d present]', [i]);
        end;
        Inc(j);
        if j >= 5 then Break;
      end;

    { Duplicate PK reddi: mevcut ilk ID tekrar eklenemez }
    firstId := 0;
    secondId := 0;
    for i := 1 to MAXID do
      if ExpP[i] then
      begin
        if firstId = 0 then firstId := i
        else if (secondId = 0) and ((i mod 10) = (firstId mod 10)) then
          secondId := i;
      end;
    if firstId > 0 then
    begin
      ok := True;
      try
        Sq.Exec(Format('INSERT INTO t (id, grp, seq, v) VALUES (%d, 9, 999999, 1)',
          [firstId]));
      except
        on E: Exception do
        begin
          ok := False;
          if Pos('duplicate', LowerCase(E.Message)) = 0 then
          begin
            allOk := False;
            ADetail := ADetail + ' [pk dup wrong msg ' + E.Message + ']';
          end;
        end;
      end;
      if ok then
      begin
        allOk := False;
        ADetail := ADetail + ' [pk dup accepted]';
        try Sq.Exec(Format('DELETE FROM t WHERE id = %d', [firstId])); except end;
      end;
    end;

    { Duplicate UNIQUE reddi (PK farkli, grp/seq ayni) + UPDATE cakismasi }
    if firstId > 0 then
    begin
      ok := True;
      try
        Sq.Exec(Format('INSERT INTO t (id, grp, seq, v) VALUES (900, %d, %d, 1)',
          [firstId mod 10, GExpSeq[firstId]]));
      except
        on E: Exception do
        begin
          ok := False;
          if Pos('unique', LowerCase(E.Message)) = 0 then
          begin
            allOk := False;
            ADetail := ADetail + ' [ux dup wrong msg ' + E.Message + ']';
          end;
        end;
      end;
      if ok then
      begin
        allOk := False;
        ADetail := ADetail + ' [ux dup accepted]';
        try Sq.Exec('DELETE FROM t WHERE id = 900'); except end;
      end;
    end;
    if (firstId > 0) and (secondId > 0) and ((firstId mod 10) = (secondId mod 10)) then
    begin
      ok := True;
      try
        Sq.Exec(Format('UPDATE t SET seq = %d WHERE id = %d',
          [GExpSeq[firstId], secondId]));
      except
        on E: Exception do ok := False;
      end;
      if ok then
      begin
        allOk := False;
        ADetail := ADetail + ' [ux update conflict accepted]';
        try Sq.Exec(Format('UPDATE t SET seq = %d WHERE id = %d',
          [GExpSeq[secondId], secondId])); except end;
      end;
    end;
  finally
    FreeAndNil(Sq);
    FreeAndNil(Tb);
    Be := nil;
    BeC := nil;
  end;

  ok := VerifyDbRo(GDb, rep);
  if not ok then
  begin
    allOk := False;
    ADetail := ADetail + ' [VerifyEx FAIL: ' + rep + ']';
  end;
  ADetail := Format('%s cnt=%d sum=%d seq=%d v=%d fnv=%s rep={%s} ok=%d %s',
    [ANote, expCnt, expSum, expSeq, expV, IntToHex(fnv, 8), rep, Ord(ok), ADetail]);
  Result := allOk;
end;

procedure CheckOracle(const AName: string; const ANote: string);
var
  d: string;
  ok: Boolean;
begin
  ok := OracleCheck(ANote, d);
  Chk(AName, ok, d);
end;

{ --- Eszamanli yazarlar --- }
type
  TIntegThread = class(TThread)
  public
    Kind: TOpKind;
    Idx: Integer;
    FromId, ToId: Integer;
    NewSeq, NewV: Int64;
    FOk, FFailed: Integer;
    FErr: string;
    constructor Create(AKind: TOpKind; AIdx, AFrom, ATo: Integer;
      ANewSeq, ANewV: Int64);
    procedure Execute; override;
  end;

constructor TIntegThread.Create(AKind: TOpKind; AIdx, AFrom, ATo: Integer;
  ANewSeq, ANewV: Int64);
begin
  Kind := AKind;
  Idx := AIdx;
  FromId := AFrom;
  ToId := ATo;
  NewSeq := ANewSeq;
  NewV := ANewV;
  FOk := 0;
  FFailed := 0;
  FErr := '';
  FreeOnTerminate := False;
  inherited Create(False);
end;

procedure TIntegThread.Execute;
var
  Be: IVdbBackend;
  Tb: TVTableDb;
  Sq: TVSql;
  i: Integer;
  id: Int64;
  sql, msg: string;
begin
  GStart.WaitFor(INFINITE);
  Be := nil;
  Tb := nil;
  Sq := nil;
  try
    try
      VdbOpenWithBusyTimeout(GDb, Be, LOCK_WAIT_MS, False, 512);
      Be.DurableOnFlush := True;
      Tb := TVTableDb.CreateBackend(Be);
      Tb.Open(GDir);
      Sq := TVSql.Create(Tb);
    except
      on E: Exception do
      begin
        FErr := 'open ' + E.ClassName + ': ' + E.Message;
        Exit;
      end;
    end;
    for i := FromId to ToId do
    begin
      id := i;
      case Kind of
        okInsert:
          sql := Format('INSERT INTO t (id, grp, seq, v) VALUES (%d, %d, %d, %d)',
            [id, id mod 10, id * 7, id * 10 + 1]);
        okUpdate:
          sql := Format('UPDATE t SET seq = %d, v = %d WHERE id = %d',
            [id * 7 + NewSeq, id * 10 + NewV, id]);
        okDelete:
          sql := Format('DELETE FROM t WHERE id = %d', [id]);
      end;
      if TryExecRetry(Sq, sql, msg) then
        Inc(FOk)
      else
      begin
        Inc(FFailed);
        if FErr = '' then FErr := msg;
      end;
    end;
  finally
    FreeAndNil(Sq);
    FreeAndNil(Tb);
    Be := nil;
  end;
end;

procedure RunWriters(AKind: TOpKind; const ANames: string);
begin
  // placeholder; gercek kosu RunWriters4 ile yapilir
end;

function RunThreads(AKind: TOpKind; ACount, AWriters: Integer;
  ANewSeq, ANewV: Int64): Boolean;
var
  th: array of TIntegThread;
  w, per, fromId, toId: Integer;
  totalOk, totalFail: Integer;
  err: string;
begin
  SetLength(th, AWriters);
  per := ACount div AWriters;
  for w := 0 to AWriters - 1 do
  begin
    fromId := w * per + 1;
    if w = AWriters - 1 then toId := ACount else toId := (w + 1) * per;
    th[w] := TIntegThread.Create(AKind, w, fromId, toId, ANewSeq, ANewV);
  end;
  GStart.SetEvent;
  totalOk := 0;
  totalFail := 0;
  err := '';
  for w := 0 to AWriters - 1 do
  begin
    th[w].WaitFor;
    Inc(totalOk, th[w].FOk);
    Inc(totalFail, th[w].FFailed);
    if (err = '') and (th[w].FErr <> '') then
      err := Format('w%d:%s', [w, th[w].FErr]);
  end;
  for w := 0 to AWriters - 1 do
    th[w].Free;
  WriteLn(Format('INFO writers kind=%d ok=%d failed=%d err=%s',
    [Ord(AKind), totalOk, totalFail, err]));
  Result := (totalFail = 0) and (totalOk = ACount);
end;

procedure OpenMain(out BeC: TVdbBackendV3; out Be: IVdbBackend;
  out Tb: TVTableDb; out Sq: TVSql);
begin
  BeC := TVdbBackendV3.Create(GDb, False, 512, 4000);
  Be := BeC;
  Be.DurableOnFlush := True;
  Tb := TVTableDb.CreateBackend(Be);
  Tb.Open(GDir);
  Sq := TVSql.Create(Tb);
end;

procedure CloseMain(var BeC: TVdbBackendV3; var Be: IVdbBackend;
  var Tb: TVTableDb; var Sq: TVSql);
begin
  FreeAndNil(Sq);
  FreeAndNil(Tb);
  Be := nil;
  BeC := nil;
end;

{ --- Crash cocuklari --- }
procedure KillHook;
begin
  {$IFDEF WINDOWS}
  TerminateProcess(GetCurrentProcess, LongWord(CRASH_EXIT));
  {$ENDIF}
  {$IFDEF UNIX}
  fpKill(fpGetPid, SIGKILL);
  {$ENDIF}
  Halt(CRASH_EXIT);
end;

function RunChild(const AArgs: array of string; out AOut: string): Integer;
var
  P: TProcess;
  i: Integer;
  buf: array[0..4095] of AnsiChar;
  n: LongInt;
begin
  AOut := '';
  P := TProcess.Create(nil);
  try
    P.Executable := GExe;
    for i := Low(AArgs) to High(AArgs) do
      P.Parameters.Add(AArgs[i]);
    P.Options := [poUsePipes, poStderrToOutput];
    P.Execute;
    repeat
      n := P.Output.Read(buf, SizeOf(buf));
      if n > 0 then
        AOut := AOut + Copy(buf, 1, n);
    until n <= 0;
    P.WaitOnExit;
    Result := P.ExitStatus;
  finally
    P.Free;
  end;
end;

procedure ChildCommitCrash(const ADb: string; AStage, AChildId: Integer);
var
  BeC: TVdbBackendV3;
  Be: IVdbBackend;
  Tb: TVTableDb;
  Sq: TVSql;
begin
  BeC := TVdbBackendV3.Create(ADb, False, 512, 4000);
  Be := BeC;
  BeC.WalMaxBytes := 0;
  Tb := TVTableDb.CreateBackend(Be);
  Tb.Open(ExtractFileDir(ADb));
  Sq := TVSql.Create(Tb);
  Sq.Exec('BEGIN');
  Sq.Exec(Format('INSERT INTO t (id, grp, seq, v) VALUES (%d, %d, %d, %d)',
    [AChildId, AChildId mod 10, AChildId * 7, AChildId * 10 + 1]));
  BeC.Engine.CrashAtStage := AStage;
  BeC.Engine.OnCrashPoint := @KillHook;
  Sq.Exec('COMMIT');
  WriteLn('CHILD_SURVIVED');
  Flush(Output);
  Halt(3);
end;

procedure ChildCpCrash(const ADb: string; AStage, AChildId: Integer);
var
  BeC: TVdbBackendV3;
  Be: IVdbBackend;
  Tb: TVTableDb;
  Sq: TVSql;
begin
  BeC := TVdbBackendV3.Create(ADb, False, 512, 4000);
  Be := BeC;
  BeC.WalMaxBytes := 0;
  Tb := TVTableDb.CreateBackend(Be);
  Tb.Open(ExtractFileDir(ADb));
  Sq := TVSql.Create(Tb);
  Sq.Exec('BEGIN');
  Sq.Exec(Format('INSERT INTO t (id, grp, seq, v) VALUES (%d, %d, %d, %d)',
    [AChildId, AChildId mod 10, AChildId * 7, AChildId * 10 + 1]));
  Sq.Exec('COMMIT');
  BeC.Engine.CrashAtStage := AStage;
  BeC.Engine.OnCrashPoint := @KillHook;
  BeC.Engine.Checkpoint(True);
  WriteLn('CHILD_SURVIVED');
  Flush(Output);
  Halt(3);
end;

procedure InitCrashDb(const ADir, ADb: string);
var
  BeC: TVdbBackendV3;
  Be: IVdbBackend;
  Tb: TVTableDb;
  Sq: TVSql;
begin
  ForceDirectories(ADir);
  BeC := TVdbBackendV3.Create(ADb, True, 512, 4000);
  Be := BeC;
  Tb := TVTableDb.CreateBackend(Be);
  Tb.Open(ADir);
  Sq := TVSql.Create(Tb);
  try
    Sq.Exec('CREATE TABLE t (id INTEGER PRIMARY KEY, grp INTEGER, seq INTEGER, v INTEGER)');
    Sq.Exec('CREATE UNIQUE INDEX ux_t_grp_seq ON t(grp, seq)');
    Sq.Exec('CREATE INDEX ix_t_seq ON t(seq)');
    Sq.Exec('BEGIN');
    InsAll(Sq, 1, CRASH_BASE);
    Sq.Exec('COMMIT');
    BeC.Engine.Checkpoint(True);
  finally
    FreeAndNil(Sq);
    FreeAndNil(Tb);
    Be := nil;
    BeC := nil;
  end;
end;

procedure CrashScenario(const AName: string; AStage: Integer; AIsCp: Boolean;
  AChildMustExist, AAllowBoth: Boolean);
var
  cdir, cdb, out_, detail: string;
  rc, i: Integer;
  ok: Boolean;
  BeC: TVdbBackendV3;
  Be: IVdbBackend;
  Tb: TVTableDb;
  Sq: TVSql;
  cnt: Int64;
  childPresent: Boolean;
begin
  cdir := IncludeTrailingPathDelimiter(GDir) + 'crash_' + AName;
  cdb := cdir + PathDelim + 'crash.odb';
  WipeDir(cdir);
  InitCrashDb(cdir, cdb);
  ResetExp;
  for i := 1 to CRASH_BASE do
  begin
    ExpP[i] := True;
    GExpSeq[i] := (i) * 7;
    GExpV[i] := (i) * 10 + 1;
  end;
  if AIsCp then
    rc := RunChild(['child_cp', cdb, IntToStr(AStage), IntToStr(CRASH_CHILD)], out_)
  else
    rc := RunChild(['child_commit', cdb, IntToStr(AStage), IntToStr(CRASH_CHILD)], out_);
  GDb := cdb;
  GDir := cdir;
  childPresent := AChildMustExist;
  if AAllowBoth then
  begin
    // COMMIT_PRE_SYNC: fsync yok; surec cokmesinde OS sayfa onbellegi kalici
    // olabilir. Satir ya yoktur ya da tam ve tutarli olmalidir.
    OpenMain(BeC, Be, Tb, Sq);
    try
      cnt := QInt(Sq, 'SELECT COUNT(*) FROM t');
    finally
      CloseMain(BeC, Be, Tb, Sq);
    end;
    if cnt = CRASH_BASE + 1 then childPresent := True
    else if cnt <> CRASH_BASE then
    begin
      Chk(AName, False, Format('rc=%d unexpected count=%d', [rc, cnt]));
      Exit;
    end;
  end;
  if childPresent then
  begin
    ExpP[CRASH_CHILD] := True;
    GExpSeq[CRASH_CHILD] := (CRASH_CHILD) * 7;
    GExpV[CRASH_CHILD] := (CRASH_CHILD) * 10 + 1;
  end;
  ok := OracleCheck('crash=' + AName, detail);
  Chk(AName, ok and IsCrashRc(rc), Format('rc=%d child=%d %s out=%s',
    [rc, Ord(childPresent), detail, Trim(out_)]));
end;

{ --- WAL limit senaryosu --- }
procedure WalLimitScenario;
var
  BeC: TVdbBackendV3;
  Be: IVdbBackend;
  Tb: TVTableDb;
  Sq: TVSql;
  f: TextFile;
  s: string;
  ldir: string;
  i: Integer;
  ok: Boolean;
  gotCnt: Int64;
  msg: string;
begin
  ldir := IncludeTrailingPathDelimiter(GDir) + 'wallimit';
  WipeDir(ldir);
  GDir := ldir;
  GDb := ldir + PathDelim + 'w.odb';
  ResetExp;
  ForceDirectories(ldir);
  BeC := TVdbBackendV3.Create(GDb, True, 512, 4000);
  Be := BeC;
  Tb := TVTableDb.CreateBackend(Be);
  Tb.Open(GDir);
  Sq := TVSql.Create(Tb);
  try
    Sq.Exec('CREATE TABLE t (id INTEGER PRIMARY KEY, grp INTEGER, seq INTEGER, v TEXT)');
    Sq.Exec('CREATE UNIQUE INDEX ux_t_grp_seq ON t(grp, seq)');
    Sq.Exec('CREATE INDEX ix_t_seq ON t(seq)');
    Sq.Exec('BEGIN');
    InsAll(Sq, 1, 20);
    Sq.Exec('COMMIT');
    BeC.Engine.Checkpoint(True);
  finally
    FreeAndNil(Sq);
    FreeAndNil(Tb);
    Be := nil;
    BeC := nil;
  end;

  // Limitli oturum: sinir 60000 bayt, 3000 baytlik 100 satir ekleme reddedilmeli
  BeC := TVdbBackendV3.Create(GDb, False, 512, 4000);
  Be := BeC;
  Be.DurableOnFlush := True;
  BeC.WalMaxBytes := 60000;
  Tb := TVTableDb.CreateBackend(Be);
  Tb.Open(GDir);
  Sq := TVSql.Create(Tb);
  msg := '';
  try
    Sq.Exec('BEGIN');
    SetLength(s, 3000);
    for i := 1 to Length(s) do s[i] := 'x';
    try
      for i := 21 to 120 do
        Sq.Exec(Format('INSERT INTO t (id, grp, seq, v) VALUES (%d, %d, %d, ''%s'')',
          [i, i mod 10, i * 7, s]));
      Sq.Exec('COMMIT');
      msg := 'COMMIT_ACCEPTED';
    except
      on E: Exception do
      begin
        msg := E.Message;
        try Sq.Exec('ROLLBACK'); except end;
      end;
    end;
    gotCnt := QInt(Sq, 'SELECT COUNT(*) FROM t');
  finally
    FreeAndNil(Sq);
    FreeAndNil(Tb);
    Be := nil;
    BeC := nil;
  end;
  Chk('wal_limit_rejected', (msg <> 'COMMIT_ACCEPTED') and (Pos('WAL', msg) > 0),
    'msg=' + msg);
  Chk('wal_limit_session_count', gotCnt = 20, Format('count=%d exp=20', [gotCnt]));
  ok := OracleCheck('wal_limit_reopen', msg);
  Chk('wal_limit_oracle_reopen', ok, msg);
end;

{ --- Negatif testler: olu slot raporu + bozuk CRC/magic --- }
function VerifyFailsOn(const APath: string; out AMsg: string): Boolean;
var
  BeC: TVdbBackendV3;
  rep: string;
begin
  Result := False;
  AMsg := '';
  BeC := nil;
  try
    try
      BeC := TVdbBackendV3.CreateReadOnly(APath);
      if BeC.Engine.VerifyEx(vmFull, True, rep) then
        AMsg := 'VerifyEx beklenmedik sekilde PASS: ' + rep
      else
      begin
        AMsg := rep;
        Result := True;
      end;
    except
      on E: Exception do
      begin
        AMsg := 'open ' + E.ClassName + ': ' + E.Message;
        Result := True;
      end;
    end;
  finally
    BeC := nil;
  end;
end;

procedure FlipByte(const AIn, AOut: string; AOff: Int64);
var
  fi, fo: TFileStream;
  b: Byte;
begin
  fi := TFileStream.Create(AIn, fmOpenRead or fmShareDenyNone);
  try
    fo := TFileStream.Create(AOut, fmCreate);
    try
      fi.Position := 0;
      fo.CopyFrom(fi, fi.Size);
      fi.Position := AOff;
      fi.ReadBuffer(b, 1);
      b := b xor $FF;
      fo.Position := AOff;
      fo.WriteBuffer(b, 1);
    finally
      fo.Free;
    end;
  finally
    fi.Free;
  end;
end;

procedure NegativeScenarios;
var
  ndir, ndb, cdir, cdb, c2, rep, msg: string;
  BeC: TVdbBackendV3;
  Be: IVdbBackend;
  Tb: TVTableDb;
  Sq: TVSql;
  r: TSqlResult;
  i, p: Integer;
  ok: Boolean;
  cnt, deadCnt: Int64;
begin
  { 1) Olu slot raporu: 10 satir ekle, 3 sil, checkpoint; VerifyEx PASS +
     raporda olu slot sayisi > 0 (eskiden sessizce atlaniyordu). }
  ndir := IncludeTrailingPathDelimiter(GDir) + 'deadslot';
  WipeDir(ndir);
  ndb := ndir + PathDelim + 'd.odb';
  BeC := TVdbBackendV3.Create(ndb, True, 512, 4000);
  Be := BeC;
  Tb := TVTableDb.CreateBackend(Be);
  Tb.Open(ndir);
  Sq := TVSql.Create(Tb);
  try
    Sq.Exec('CREATE TABLE t (id INTEGER PRIMARY KEY, v INTEGER)');
    Sq.Exec('BEGIN');
    for i := 1 to 10 do
      Sq.Exec(Format('INSERT INTO t (id, v) VALUES (%d, %d)', [i, i * 10]));
    Sq.Exec('COMMIT');
    Sq.Exec('DELETE FROM t WHERE id IN (3, 5, 8)');
    BeC.Engine.Checkpoint(True);
  finally
    FreeAndNil(Sq);
    FreeAndNil(Tb);
    Be := nil;
    BeC := nil;
  end;
  BeC := TVdbBackendV3.CreateReadOnly(ndb);
  try
    ok := BeC.Engine.VerifyEx(vmFull, True, rep);
  finally
    BeC := nil;
  end;
  deadCnt := -1;
  p := Pos(' olu=', rep);
  if p > 0 then
    deadCnt := StrToInt64Def(Trim(Copy(rep, p + 5, 20)), -1);
  Chk('dead_slot_reported', ok and (deadCnt > 0),
    Format('ok=%d olu=%d rep=%s', [Ord(ok), deadCnt, rep]));

  { 2) Bozuk CRC: veri sayfasindan 1 bayt degistirilir (CRC guncellenmez) ->
     VerifyEx(vmFull) FAIL etmeli. }
  cdir := IncludeTrailingPathDelimiter(GDir) + 'corrupt';
  WipeDir(cdir);
  cdb := cdir + PathDelim + 'c.odb';
  BeC := TVdbBackendV3.Create(cdb, True, 512, 4000);
  Be := BeC;
  Tb := TVTableDb.CreateBackend(Be);
  Tb.Open(cdir);
  Sq := TVSql.Create(Tb);
  try
    Sq.Exec('CREATE TABLE t (id INTEGER PRIMARY KEY, v INTEGER)');
    Sq.Exec('BEGIN');
    for i := 1 to 5 do
      Sq.Exec(Format('INSERT INTO t (id, v) VALUES (%d, %d)', [i, i * 10]));
    Sq.Exec('COMMIT');
    BeC.Engine.Checkpoint(True);
  finally
    FreeAndNil(Sq);
    FreeAndNil(Tb);
    Be := nil;
    BeC := nil;
  end;
  c2 := cdir + PathDelim + 'c_crc.odb';
  FlipByte(cdb, c2, 4096 + 100);
  ok := VerifyFailsOn(c2, msg);
  Chk('corrupt_crc_rejected', ok and (Pos('CRC', msg) > 0) or
    (ok and (Pos('bozuk', msg) > 0) or (Pos('taninmiyor', msg) > 0)),
    'msg=' + msg);

  { 3) Bozuk magic: sayfa 1 sihirli numarasi bozulur -> VerifyEx FAIL. }
  c2 := cdir + PathDelim + 'c_magic.odb';
  FlipByte(cdb, c2, 4096);
  ok := VerifyFailsOn(c2, msg);
  Chk('corrupt_magic_rejected', ok and (Pos('taninmiyor', msg) > 0),
    'msg=' + msg);

  { 4) Bozuk sayfa no: basliktaki PageNo degistirilir -> VerifyEx FAIL. }
  c2 := cdir + PathDelim + 'c_pageno.odb';
  FlipByte(cdb, c2, 4096 + 8);
  ok := VerifyFailsOn(c2, msg);
  Chk('corrupt_pageno_rejected', ok, 'msg=' + msg);
end;

{ --- Ana akis --- }
procedure InitBaseDb;
var
  BeC: TVdbBackendV3;
  Be: IVdbBackend;
  Tb: TVTableDb;
  Sq: TVSql;
begin
  GDir := IncludeTrailingPathDelimiter(GDir);
  GDb := GDir + 'main.odb';
  ResetExp;
  BeC := TVdbBackendV3.Create(GDb, True, 512, 4000);
  Be := BeC;
  Tb := TVTableDb.CreateBackend(Be);
  Tb.Open(GDir);
  Sq := TVSql.Create(Tb);
  try
    Sq.Exec('CREATE TABLE t (id INTEGER PRIMARY KEY, grp INTEGER, seq INTEGER, v TEXT)');
    Sq.Exec('CREATE UNIQUE INDEX ux_t_grp_seq ON t(grp, seq)');
    Sq.Exec('CREATE INDEX ix_t_seq ON t(seq)');
    BeC.Engine.Checkpoint(True);
  finally
    FreeAndNil(Sq);
    FreeAndNil(Tb);
    Be := nil;
    BeC := nil;
  end;
end;

procedure MainTests;
var
  BeC: TVdbBackendV3;
  Be: IVdbBackend;
  Tb: TVTableDb;
  Sq: TVSql;
  ok: Boolean;
  i: Integer;
  cnt: Int64;
  msg: string;
  ldir: string;
  s: string;
begin
  // 1) Eszamanli INSERT: 4 yazar x 25 = 100 satir
  GStart := TEvent.Create(nil, True, False, '');
  ok := RunThreads(okInsert, 100, 4, 0, 0);
  for i := 1 to 100 do
  begin
    ExpP[i] := True;
    GExpSeq[i] := (i) * 7;
    GExpV[i] := (i) * 10 + 1;
  end;
  Chk('concurrent_insert_ok', ok, 'ok=100 failed=0');
  CheckOracle('concurrent_insert_oracle', 'insert');

  // 2) Eszamanli UPDATE: 4 yazar, id 1..100 -> seq=id*7+1, v=id*10+2
  ok := RunThreads(okUpdate, 100, 4, 1, 2);
  for i := 1 to 100 do
  begin
    GExpSeq[i] := (i) * 7 + 1;
    GExpV[i] := (i) * 10 + 2;
  end;
  Chk('concurrent_update_ok', ok, 'ok=100 failed=0');
  CheckOracle('concurrent_update_oracle', 'update');

  // 3) Eszamanli DELETE: 4 yazar, id 1..40 silinir
  ok := RunThreads(okDelete, 40, 4, 0, 0);
  for i := 1 to 40 do ExpP[i] := False;
  Chk('concurrent_delete_ok', ok, 'ok=40 failed=0');
  CheckOracle('concurrent_delete_oracle', 'delete');

  // 4-5) Duplicate PK/UNIQUE reddi (OracleCheck icinde de var) + rollback
  OpenMain(BeC, Be, Tb, Sq);
  try
    // Acik transaction: ekle, guncelle, sil, sonra ROLLBACK
    Sq.Exec('BEGIN');
    Sq.Exec('INSERT INTO t (id, grp, seq, v) VALUES (500, 0, 3500, 5001)');
    Sq.Exec('UPDATE t SET v = 777 WHERE id = 50');
    Sq.Exec('DELETE FROM t WHERE id = 60');
    Sq.Exec('ROLLBACK');
    cnt := QInt(Sq, 'SELECT COUNT(*) FROM t');
  finally
    CloseMain(BeC, Be, Tb, Sq);
  end;
  Chk('rollback_count', cnt = 60, Format('count=%d exp=60', [cnt]));
  CheckOracle('rollback_oracle', 'rollback');

  // 6) Checkpoint + reopen oracle (OracleCheck zaten reopen ediyor)
  OpenMain(BeC, Be, Tb, Sq);
  try
    Sq.Exec('BEGIN');
    Sq.Exec('INSERT INTO t (id, grp, seq, v) VALUES (501, 1, 3507, 5011)');
    Sq.Exec('COMMIT');
    ExpP[501] := True;
    GExpSeq[501] := (501) * 7;
    GExpV[501] := (501) * 10 + 1;
    BeC.Engine.Checkpoint(True);
  finally
    CloseMain(BeC, Be, Tb, Sq);
  end;
  CheckOracle('checkpoint_reopen_oracle', 'checkpoint');

  // 7-8) Crash senaryolari (main DB'den bagimsiz cocuk DB)
  CrashScenario('crash_commit_pre_sync', VDB_CRASH_STAGE_COMMIT_PRE_SYNC, False, False, True);
  CrashScenario('crash_commit_post_sync', VDB_CRASH_STAGE_COMMIT_POST_SYNC, False, True, False);
  CrashScenario('crash_cp_before_flush', VDB_CRASH_STAGE_CP_BEFORE_FLUSH, True, True, False);
  CrashScenario('crash_cp_after_flush', VDB_CRASH_STAGE_CP_AFTER_FLUSH, True, True, False);

  // 9) WAL limit (ayri DB)
  WalLimitScenario;

  // 10-13) Negatif testler: olu slot raporu + bozuk CRC/magic/page no
  NegativeScenarios;
end;

begin
  if ParamStr(1) = 'child_commit' then
  begin
    ChildCommitCrash(ParamStr(2), StrToInt(ParamStr(3)), StrToInt(ParamStr(4)));
    Exit;
  end;
  if ParamStr(1) = 'child_cp' then
  begin
    ChildCpCrash(ParamStr(2), StrToInt(ParamStr(3)), StrToInt(ParamStr(4)));
    Exit;
  end;
  GExe := ParamStr(0);
  if ParamCount >= 1 then
    GDir := ParamStr(1)
  else
    GDir := ExtractFilePath(ParamStr(0)) + 'tmp/integrity_oracle';
  WipeDir(GDir);
  GDb := IncludeTrailingPathDelimiter(GDir) + 'main.odb';
  InitBaseDb;
  try
    MainTests;
  except
    on E: Exception do
    begin
      Inc(GFail);
      WriteLn('FAIL exception ', E.ClassName, ': ', E.Message);
    end;
  end;
  WriteLn(Format('SUMMARY PASS=%d FAIL=%d', [GPass, GFail]));
  Flush(Output);
  if GFail > 0 then Halt(1);
end.
