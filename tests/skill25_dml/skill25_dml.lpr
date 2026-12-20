program skill25_dml;
{ VDB SKILL25: page-local PK range DELETE/UPDATE dogruluk, atomiklik,
  rollback, crash/reopen, indeks, kisit/tetik/RLS/RETURNING ve 500/10K/100K/1M
  kapsam testi. Bagimsiz calisir; 112-kapili run_gates sayisini degistirmez.
  Cocuk modu (`crashchild`) commit sirasinda GERCEK surec olumu icin ayni
  ikiliyi kullanir. }
{$mode delphi}{$H+}
uses
  {$IFDEF UNIX}cthreads, BaseUnix,{$ENDIF}
  {$IFDEF MSWINDOWS}Windows,{$ENDIF}
  SysUtils, Classes, Process,
  VDbFactory, VDbBackendApi, VDbBackendV3, VDbTable, VDbSql, VDbErr,
  VDbPageEngine;

var
  GDir, GDb: string;
  GPass, GFail: Integer;
  GCrashCode: Integer = 9;

procedure Chk(const AName: string; AOk: Boolean; const ADetail: string = '');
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
end;

procedure Wipe(const D: string);
var
  sr: TSearchRec;
  d2, p: string;
begin
  d2 := IncludeTrailingPathDelimiter(D);
  ForceDirectories(d2);
  if FindFirst(d2 + '*', faAnyFile, sr) = 0 then
  begin
    repeat
      if (sr.Name <> '.') and (sr.Name <> '..') then
      begin
        p := d2 + sr.Name;
        if (sr.Attr and faDirectory) <> 0 then
        begin
          Wipe(p);
          RemoveDir(p);
        end
        else
          SysUtils.DeleteFile(p);
      end;
    until FindNext(sr) <> 0;
    FindClose(sr);
  end;
end;

type
  TEnv = record
    Be: TVdbBackendV3;
    Tb: TVTableDb;
    Sq: TVSql;
  end;

procedure OpenEnvAt(const ADir, ADbFile: string; out R: TEnv);
begin
  R.Be := TVdbBackendV3.Create(IncludeTrailingPathDelimiter(ADir) + ADbFile);
  R.Be.DurableOnFlush := False;
  R.Tb := TVTableDb.CreateBackend(R.Be);
  R.Tb.Open(ADir);
  R.Sq := TVSql.Create(R.Tb);
end;

procedure OpenEnv(const ADir: string; out R: TEnv);
begin
  OpenEnvAt(ADir, 't.odb', R);
end;

procedure CloseEnv(var E: TEnv);
begin
  FreeAndNil(E.Sq);
  FreeAndNil(E.Tb);
  E.Be := nil;
end;

procedure Run(E: TEnv; const ASql: string);
begin
  E.Sq.Exec(ASql);
end;

function Q(E: TEnv; const ASql: string): string;
var
  r: TSqlResult;
begin
  r := E.Sq.Exec(ASql);
  if (Length(r.Rows) = 0) or (Length(r.Rows[0]) = 0) then Exit('<bos>');
  Result := Trim(r.Rows[0][0]);
end;

function Qi(E: TEnv; const ASql: string): Int64;
begin
  Result := StrToInt64Def(Q(E, ASql), -1);
end;

function ExpectErr(E: TEnv; const ASql: string; out AErr: string): Boolean;
begin
  AErr := '';
  try
    E.Sq.Exec(ASql);
    Result := False;
  except
    on Ex: Exception do
    begin
      AErr := Ex.Message;
      Result := True;
    end;
  end;
end;

function RowSql(const ATbl: string; AId0, ACount: Integer): string;
var
  i: Integer;
begin
  Result := 'INSERT INTO ' + ATbl + ' (id, grp, val, txt) VALUES ';
  for i := 0 to ACount - 1 do
  begin
    if i > 0 then Result := Result + ',';
    Result := Result + '(' + IntToStr(AId0 + i) + ',' +
      IntToStr((AId0 + i) mod 10) + ',' + IntToStr(AId0 + i) + ',''row-' +
      IntToStr(AId0 + i) + ''')';
  end;
end;

procedure Prefill(E: TEnv; const ATbl: string; ACount: Integer);
var
  i: Integer;
begin
  Run(E, 'BEGIN');
  i := 0;
  while i < ACount do
  begin
    Run(E, RowSql(ATbl, i, 500));
    Inc(i, 500);
  end;
  Run(E, 'COMMIT');
end;

function Checksum(E: TEnv; const ATbl: string): QWord;
var
  r: TSqlResult;
  i, j, k: Integer;
  h: QWord;
  s: string;
begin
  h := QWord(14695981039346656037);
  r := E.Sq.Exec('SELECT id, val FROM ' + ATbl + ' ORDER BY id');
  for i := 0 to Length(r.Rows) - 1 do
    for j := 0 to Length(r.Rows[i]) - 1 do
    begin
      s := Trim(r.Rows[i][j]) + ';';
      for k := 1 to Length(s) do
      begin
        h := h xor Ord(s[k]);
        h := h * QWord(1099511628211);
      end;
    end;
  Result := h;
end;

function LongText(const APrefix: string; ALen: Integer): string;
begin
  Result := APrefix + StringOfChar('x', ALen - Length(APrefix));
end;

procedure HardExitNow(ACode: Integer);
begin
  {$IFDEF MSWINDOWS}
  TerminateProcess(GetCurrentProcess, LongWord(ACode));
  {$ELSE}
  fpKill(fpGetPid, SIGKILL);
  {$ENDIF}
  Halt(ACode);
end;

procedure KillHook;
begin
  HardExitNow(GCrashCode);
end;

procedure RunCrashChild(const AMode, APath: string; AStage: Integer);
var
  E: TEnv;
  dir, fname: string;
  sql: string;
begin
  dir := ExtractFileDir(APath);
  fname := ExtractFileName(APath);
  OpenEnvAt(dir, fname, E);
  E.Be.Engine.CrashAtStage := AStage;
  E.Be.Engine.OnCrashPoint := @KillHook;
  if AMode = 'del' then
    sql := 'DELETE FROM c WHERE id BETWEEN 25 AND 74'
  else
    sql := 'UPDATE c SET val = val + 1 WHERE id BETWEEN 25 AND 74';
  Run(E, 'BEGIN');
  Run(E, sql);
  Run(E, 'COMMIT');
  WriteLn('CHILD SURVIVED ', AMode);
  Flush(Output);
  CloseEnv(E);
  Halt(3);
end;

function RunChildSelf(const AArgs: array of string): Integer;
var
  P: TProcess;
  i: Integer;
begin
  P := TProcess.Create(nil);
  try
    P.Executable := ParamStr(0);
    for i := Low(AArgs) to High(AArgs) do
      P.Parameters.Add(AArgs[i]);
    P.Options := [poWaitOnExit];
    P.Execute;
    P.WaitOnExit;
    Result := P.ExitStatus;
  finally
    P.Free;
  end;
end;

procedure CrashBase(const ADir: string);
var
  E: TEnv;
  i: Integer;
begin
  Wipe(ADir);
  OpenEnv(ADir, E);
  Run(E, 'CREATE TABLE c (id INTEGER PRIMARY KEY, val INTEGER)');
  for i := 0 to 99 do
    Run(E, Format('INSERT INTO c (id, val) VALUES (%d,%d)', [i, i]));
  CloseEnv(E);
end;

procedure TestCrash;
var
  E: TEnv;
  dir, err: string;
  rc: Integer;
  cnt, s, v25, v74: Int64;
begin
  { Commit sirasinda DELETE cokmesi: ya 100 ya 50 satir; ara durum yok. }
  dir := IncludeTrailingPathDelimiter(GDir) + 'crashdel';
  CrashBase(dir);
  rc := RunChildSelf(['crashchild', 'del', IncludeTrailingPathDelimiter(dir) + 't.odb', '6']);
  Chk('C1 delete crash child killed', (rc = 9) or (rc = -9), 'rc=' + IntToStr(rc));
  OpenEnv(dir, E);
  cnt := Qi(E, 'SELECT COUNT(*) FROM c');
  s := Qi(E, 'SELECT SUM(val) FROM c');
  Chk('C2 delete crash atomic count',
    (cnt = 100) or ((cnt = 50) and (s = 2475)), 'cnt=' + IntToStr(cnt) + ' sum=' + IntToStr(s));
  if cnt = 50 then
    Chk('C3 delete crash range gone', Qi(E, 'SELECT COUNT(*) FROM c WHERE id BETWEEN 25 AND 74') = 0, '')
  else
    Chk('C3 delete crash range intact', Qi(E, 'SELECT COUNT(*) FROM c WHERE id BETWEEN 25 AND 74') = 50, '');
  Run(E, 'DELETE FROM c WHERE id = 99');
  Chk('C4 delete crash writable', Qi(E, 'SELECT COUNT(*) FROM c') = cnt - 1, '');
  CloseEnv(E);

  { Commit sirasinda UPDATE cokmesi: tum satirlar eski ya da yeni degerde. }
  dir := IncludeTrailingPathDelimiter(GDir) + 'crashupd';
  CrashBase(dir);
  rc := RunChildSelf(['crashchild', 'upd', IncludeTrailingPathDelimiter(dir) + 't.odb', '6']);
  Chk('C5 update crash child killed', (rc = 9) or (rc = -9), 'rc=' + IntToStr(rc));
  OpenEnv(dir, E);
  cnt := Qi(E, 'SELECT COUNT(*) FROM c');
  s := Qi(E, 'SELECT SUM(val) FROM c');
  v25 := Qi(E, 'SELECT val FROM c WHERE id = 25');
  v74 := Qi(E, 'SELECT val FROM c WHERE id = 74');
  Chk('C6 update crash atomic',
    (cnt = 100) and ((s = 4950) or (s = 5000)) and
    (((v25 = 25) and (v74 = 74)) or ((v25 = 26) and (v74 = 75))),
    'cnt=' + IntToStr(cnt) + ' sum=' + IntToStr(s) + ' v25=' + IntToStr(v25) + ' v74=' + IntToStr(v74));
  Run(E, 'UPDATE c SET val = val + 1 WHERE id BETWEEN 0 AND 9');
  v25 := Qi(E, 'SELECT val FROM c WHERE id = 5');
  Chk('C7 update crash writable', v25 = 6, 'v5=' + IntToStr(v25));
  CloseEnv(E);
  { Bozuk dosya yeniden acilip SELECT calisiyor mu? }
  OpenEnv(dir, E);
  Chk('C8 update crash reopen', Qi(E, 'SELECT COUNT(*) FROM c') = 100, '');
  CloseEnv(E);
end;

var
  E, EB: TEnv;
  r: TSqlResult;
  err, dir, dir2: string;
  i: Integer;
  ok: Boolean;
  beforeHash, t10kHash: QWord;
  long1, long2, got: string;
begin
  if ParamCount >= 4 then
    if ParamStr(1) = 'crashchild' then
    begin
      RunCrashChild(ParamStr(2), ParamStr(3), StrToIntDef(ParamStr(4), 12));
      Exit;
    end;

  GPass := 0;
  GFail := 0;
  GDir := IncludeTrailingPathDelimiter(GetTempDir) + 'vdb_s25_' + IntToStr(GetProcessID);
  Wipe(GDir);
  OpenEnv(GDir, E);
  Run(E, 'CREATE TABLE t500 (id INTEGER PRIMARY KEY, grp INTEGER, val INTEGER, txt TEXT)');
  Prefill(E, 't500', 1500);
  Run(E, 'DELETE FROM t500 WHERE id BETWEEN 500 AND 999');
  Chk('B1 500 delete count', Qi(E, 'SELECT COUNT(*) FROM t500') = 1000, '');
  Chk('B1b 500 delete sample gone', Q(E, 'SELECT val FROM t500 WHERE id = 550') = '<bos>', '');
  Chk('B1c 500 delete full scan sum', Qi(E, 'SELECT SUM(val) FROM t500') = 749500,
    's=' + Q(E, 'SELECT SUM(val) FROM t500'));
  r := E.Sq.Exec('UPDATE t500 SET val = val + 1 WHERE id BETWEEN 100 AND 599');
  Chk('B2 500 update inside survivor', Qi(E, 'SELECT val FROM t500 WHERE id = 150') = 151,
    'v=' + Q(E, 'SELECT val FROM t500 WHERE id = 150') + ' cnt=' +
    Q(E, 'SELECT COUNT(*) FROM t500 WHERE id = 150') + ' aff=' +
    IntToStr(r.Affected) + ' plan=' + r.PlanUsed + ' msg=' + r.Msg);
  Chk('B2b 500 update deleted untouched', Q(E, 'SELECT val FROM t500 WHERE id = 550') = '<bos>', '');
  Run(E, 'UPDATE t500 SET val = val + 1 WHERE id BETWEEN 1000 AND 1499');
  Chk('B3 500 update tail', Qi(E, 'SELECT val FROM t500 WHERE id = 1000') = 1001,
    'v=' + Q(E, 'SELECT val FROM t500 WHERE id = 1000'));

  Run(E, 'CREATE TABLE t10k (id INTEGER PRIMARY KEY, grp INTEGER, val INTEGER, txt TEXT)');
  Prefill(E, 't10k', 20000);
  Run(E, 'UPDATE t10k SET val = val + 1 WHERE id BETWEEN 5000 AND 14999');
  Chk('B4 10k update count', Qi(E, 'SELECT COUNT(*) FROM t10k') = 20000, '');
  Chk('B4b 10k update sample', Qi(E, 'SELECT val FROM t10k WHERE id = 5000') = 5001,
    'v=' + Q(E, 'SELECT val FROM t10k WHERE id = 5000'));
  Chk('B4c 10k update outside', Qi(E, 'SELECT val FROM t10k WHERE id = 4999') = 4999, '');
  Run(E, 'DELETE FROM t10k WHERE id BETWEEN 5000 AND 14999');
  Chk('B5 10k delete count', Qi(E, 'SELECT COUNT(*) FROM t10k') = 10000, '');
  Chk('B5b 10k delete sample gone', Q(E, 'SELECT val FROM t10k WHERE id = 9000') = '<bos>', '');
  t10kHash := Checksum(E, 't10k');
  Chk('B6 checksum nonzero', t10kHash <> 0, 'h=' + IntToHex(t10kHash, 16));

  Run(E, 'CREATE TABLE t100k (id INTEGER PRIMARY KEY, grp INTEGER, val INTEGER, txt TEXT)');
  Prefill(E, 't100k', 100000);
  Run(E, 'UPDATE t100k SET val = val + 1 WHERE id BETWEEN 0 AND 99999');
  Chk('B7 100k update sum', Qi(E, 'SELECT SUM(val) FROM t100k') = 5000050000, '');
  Run(E, 'DELETE FROM t100k WHERE id BETWEEN 0 AND 99999');
  Chk('B8 100k delete count', Qi(E, 'SELECT COUNT(*) FROM t100k') = 0, '');
  Run(E, 'INSERT INTO t100k (id, grp, val, txt) VALUES (0,0,0,''reuse'')');
  Chk('B8b 100k reuse insert', Qi(E, 'SELECT COUNT(*) FROM t100k') = 1, '');

  Run(E, 'CREATE TABLE t1m (id INTEGER PRIMARY KEY, grp INTEGER, val INTEGER, txt TEXT)');
  Prefill(E, 't1m', 1000000);
  Chk('B9 1m prefill', Qi(E, 'SELECT COUNT(*) FROM t1m') = 1000000, '');
  Run(E, 'UPDATE t1m SET val = val + 1 WHERE id BETWEEN 0 AND 999999');
  Chk('B10 1m update sum', Qi(E, 'SELECT SUM(val) FROM t1m') = 500000500000, '');
  Run(E, 'DELETE FROM t1m WHERE id BETWEEN 0 AND 999999');
  Chk('B11 1m delete count', Qi(E, 'SELECT COUNT(*) FROM t1m') = 0, '');
  Chk('B11b 1m delete sample gone', Q(E, 'SELECT val FROM t1m WHERE id = 500000') = '<bos>', '');

  { Kenar durumlari }
  Run(E, 'CREATE TABLE edge (id INTEGER PRIMARY KEY, val INTEGER)');
  Run(E, 'INSERT INTO edge (id,val) VALUES (1,1),(2,2),(4,4),(5,5),(6,6),(9,9),(10,10)');
  Run(E, 'DELETE FROM edge WHERE id BETWEEN 100 AND 200');
  Chk('E1 empty range delete', Qi(E, 'SELECT COUNT(*) FROM edge') = 7, '');
  Run(E, 'UPDATE edge SET val = val + 1 WHERE id BETWEEN 10 AND 1');
  Chk('E2 reversed range update', Qi(E, 'SELECT val FROM edge WHERE id = 4') = 4, '');
  Run(E, 'DELETE FROM edge WHERE id BETWEEN 7 AND 7');
  Chk('E3 missing PK delete', Qi(E, 'SELECT COUNT(*) FROM edge') = 7, '');
  Run(E, 'UPDATE edge SET val = val + 1 WHERE id BETWEEN 4 AND 4');
  Chk('E4 single PK update', Qi(E, 'SELECT val FROM edge WHERE id = 4') = 5, '');
  Run(E, 'DELETE FROM edge WHERE id BETWEEN 5 AND 5');
  Chk('E5 single PK delete', Qi(E, 'SELECT COUNT(*) FROM edge') = 6, '');
  Run(E, 'CREATE TABLE single (id INTEGER PRIMARY KEY, val INTEGER)');
  Run(E, 'INSERT INTO single (id,val) VALUES (42,42)');
  Run(E, 'UPDATE single SET val = val + 1 WHERE id BETWEEN 42 AND 42');
  Run(E, 'DELETE FROM single WHERE id BETWEEN 42 AND 42');
  Chk('E6 single row table', Qi(E, 'SELECT COUNT(*) FROM single') = 0, '');
  Run(E, 'CREATE TABLE neg (id INTEGER PRIMARY KEY, val INTEGER)');
  Run(E, 'INSERT INTO neg (id,val) VALUES (-3,-3),(-2,-2),(-1,-1),(0,0),(1,1),(2,2),(3,3)');
  Run(E, 'UPDATE neg SET val = val + 10 WHERE id BETWEEN -2 AND 1');
  Chk('E7 negative update', Qi(E, 'SELECT val FROM neg WHERE id = 1') = 11, '');
  Run(E, 'DELETE FROM neg WHERE id BETWEEN -3 AND 0');
  Chk('E8 negative delete count', Qi(E, 'SELECT COUNT(*) FROM neg') = 3, '');
  Chk('E8b negative delete survivor', Qi(E, 'SELECT val FROM neg WHERE id = 1') = 11, '');
  Run(E, 'CREATE TABLE wide (id INTEGER PRIMARY KEY, val INTEGER)');
  Run(E, 'INSERT INTO wide (id,val) VALUES (1,1),(2,2),(3,3),(4,4),(5,5)');
  Run(E, 'DELETE FROM wide WHERE id BETWEEN -9223372036854775807 AND 9223372036854775807');
  Chk('E9 int64 bounds delete', Qi(E, 'SELECT COUNT(*) FROM wide') = 0, '');

  { Transaction, rollback }
  Run(E, 'CREATE TABLE txn (id INTEGER PRIMARY KEY, val INTEGER)');
  Run(E, 'BEGIN');
  for i := 0 to 20 do
    Run(E, Format('INSERT INTO txn (id,val) VALUES (%d,%d)', [i, i]));
  Run(E, 'COMMIT');
  Run(E, 'BEGIN');
  Run(E, 'UPDATE txn SET val = val + 100 WHERE id BETWEEN 5 AND 10');
  Run(E, 'DELETE FROM txn WHERE id BETWEEN 8 AND 12');
  Run(E, 'INSERT INTO txn (id,val) VALUES (8,800),(9,900),(10,1000)');
  Run(E, 'COMMIT');
  Chk('T1 tx count', Qi(E, 'SELECT COUNT(*) FROM txn') = 19, '');
  Chk('T1b tx update', Qi(E, 'SELECT val FROM txn WHERE id = 5') = 105, '');
  Chk('T1c tx delete', Q(E, 'SELECT val FROM txn WHERE id = 12') = '<bos>', '');
  Chk('T1d tx reinsert', Qi(E, 'SELECT val FROM txn WHERE id = 8') = 800, '');
  Chk('T1e tx inner insert', Qi(E, 'SELECT val FROM txn WHERE id = 10') = 1000, '');
  beforeHash := Checksum(E, 'txn');
  Run(E, 'BEGIN');
  Run(E, 'UPDATE txn SET val = val + 1 WHERE id BETWEEN 0 AND 20');
  Run(E, 'DELETE FROM txn WHERE id BETWEEN 0 AND 3');
  Run(E, 'INSERT INTO txn (id,val) VALUES (100,100)');
  Run(E, 'ROLLBACK');
  Chk('T2 update/delete/insert rollback hash', Checksum(E, 'txn') = beforeHash, '');
  Chk('T2b rollback count', Qi(E, 'SELECT COUNT(*) FROM txn') = 19, '');
  Chk('T2c rollback value', Qi(E, 'SELECT val FROM txn WHERE id = 0') = 0, '');
  Run(E, 'BEGIN');
  Run(E, 'DELETE FROM txn WHERE id BETWEEN 0 AND 20');
  Run(E, 'ROLLBACK');
  Chk('T3 delete rollback hash', Checksum(E, 'txn') = beforeHash, '');

  { CHECK / UNIQUE / trigger / FK / RLS / RETURNING }
  Run(E, 'CREATE TABLE chk (id INTEGER PRIMARY KEY, v INTEGER CHECK (v >= 0))');
  Run(E, 'BEGIN');
  for i := 0 to 20 do
    Run(E, Format('INSERT INTO chk (id,v) VALUES (%d,%d)', [i, i]));
  Run(E, 'COMMIT');
  ok := ExpectErr(E, 'UPDATE chk SET v = v - 100 WHERE id BETWEEN 10 AND 15', err);
  Chk('K1 check error', ok, err);
  Chk('K1b check atomic', (Qi(E, 'SELECT COUNT(*) FROM chk') = 21) and
    (Qi(E, 'SELECT v FROM chk WHERE id = 10') = 10), '');
  Run(E, 'UPDATE chk SET v = v + 1 WHERE id BETWEEN 10 AND 15');
  Chk('K1c check valid update', Qi(E, 'SELECT v FROM chk WHERE id = 15') = 16, '');

  Run(E, 'CREATE TABLE uq (id INTEGER PRIMARY KEY, u INTEGER UNIQUE)');
  Run(E, 'BEGIN');
  for i := 0 to 50 do
    Run(E, Format('INSERT INTO uq (id,u) VALUES (%d,%d)', [i, i]));
  Run(E, 'COMMIT');
  ok := ExpectErr(E, 'UPDATE uq SET u = u + 1 WHERE id BETWEEN 10 AND 20', err);
  Chk('K2 unique error', ok, err);
  Chk('K2b unique atomic', Qi(E, 'SELECT u FROM uq WHERE id = 10') = 10, '');
  Run(E, 'UPDATE uq SET u = u + 100 WHERE id BETWEEN 10 AND 20');
  Chk('K2c unique valid update', Qi(E, 'SELECT u FROM uq WHERE id = 20') = 120, '');

  Run(E, 'CREATE TABLE trg (id INTEGER PRIMARY KEY, val INTEGER)');
  Run(E, 'CREATE TABLE audit (id INTEGER PRIMARY KEY)');
  Run(E, 'BEGIN');
  for i := 0 to 20 do
    Run(E, Format('INSERT INTO trg (id,val) VALUES (%d,%d)', [i, i]));
  Run(E, 'COMMIT');
  Run(E, 'CREATE TRIGGER tru AFTER UPDATE ON trg FOR EACH STATEMENT AS ' +
    'BEGIN INSERT INTO audit (id) VALUES (1); END');
  Run(E, 'UPDATE trg SET val = val + 1 WHERE id BETWEEN 1 AND 10');
  Chk('K3 trigger update audit', Qi(E, 'SELECT COUNT(*) FROM audit') = 1, '');
  Run(E, 'CREATE TABLE trgd (id INTEGER PRIMARY KEY, val INTEGER)');
  Run(E, 'CREATE TABLE auditd (id INTEGER PRIMARY KEY)');
  Run(E, 'BEGIN');
  for i := 0 to 20 do
    Run(E, Format('INSERT INTO trgd (id,val) VALUES (%d,%d)', [i, i]));
  Run(E, 'COMMIT');
  Run(E, 'CREATE TRIGGER trdd AFTER DELETE ON trgd FOR EACH STATEMENT AS ' +
    'BEGIN INSERT INTO auditd (id) VALUES (1); END');
  Run(E, 'DELETE FROM trgd WHERE id BETWEEN 1 AND 10');
  Chk('K4 trigger delete audit', (Qi(E, 'SELECT COUNT(*) FROM auditd') = 1) and
    (Qi(E, 'SELECT COUNT(*) FROM trgd') = 11),
    'audit=' + IntToStr(Qi(E, 'SELECT COUNT(*) FROM auditd')) +
    ' trg=' + IntToStr(Qi(E, 'SELECT COUNT(*) FROM trgd')));

  Run(E, 'CREATE TABLE fp (id INTEGER PRIMARY KEY)');
  Run(E, 'BEGIN');
  for i := 0 to 20 do
    Run(E, Format('INSERT INTO fp (id) VALUES (%d)', [i]));
  Run(E, 'COMMIT');
  Run(E, 'CREATE TABLE fc (id INTEGER PRIMARY KEY, pid INTEGER REFERENCES fp(id))');
  Run(E, 'BEGIN');
  for i := 0 to 9 do
    Run(E, Format('INSERT INTO fc (id,pid) VALUES (%d,%d)', [i, 5 + i]));
  Run(E, 'COMMIT');
  ok := ExpectErr(E, 'DELETE FROM fp WHERE id BETWEEN 5 AND 14', err);
  Chk('K5 FK restrict delete error', ok, err);
  Chk('K5b FK restrict parent intact', Qi(E, 'SELECT COUNT(*) FROM fp') = 21, '');
  Run(E, 'UPDATE fc SET pid = pid + 1 WHERE id BETWEEN 0 AND 4');
  Chk('K5c FK child range update', Qi(E, 'SELECT pid FROM fc WHERE id = 4') = 10, '');

  Run(E, 'CREATE TABLE rls (id INTEGER PRIMARY KEY, v INTEGER)');
  Run(E, 'BEGIN');
  for i := 0 to 20 do
    Run(E, Format('INSERT INTO rls (id,v) VALUES (%d,0)', [i]));
  Run(E, 'COMMIT');
  Run(E, 'CREATE ROLE rlsr');
  Run(E, 'GRANT ALL ON TABLE rls TO rlsr');
  Run(E, 'ALTER TABLE rls ENABLE ROW LEVEL SECURITY');
  Run(E, 'CREATE POLICY pupd ON rls FOR UPDATE USING (id <= 5) WITH CHECK (v >= 0)');
  Run(E, 'SET ROLE rlsr');
  Run(E, 'UPDATE rls SET v = v + 1 WHERE id BETWEEN 0 AND 20');
  Run(E, 'SET ROLE NONE');
  Chk('K6 RLS update visible only', Qi(E, 'SELECT COUNT(*) FROM rls WHERE v = 1') = 6, '');
  Chk('K6b RLS update hidden untouched', Qi(E, 'SELECT COUNT(*) FROM rls WHERE id > 5 AND v = 0') = 15, '');

  Run(E, 'CREATE TABLE rlsd (id INTEGER PRIMARY KEY, v INTEGER)');
  Run(E, 'BEGIN');
  for i := 0 to 20 do
    Run(E, Format('INSERT INTO rlsd (id,v) VALUES (%d,0)', [i]));
  Run(E, 'COMMIT');
  Run(E, 'CREATE ROLE rlsdr');
  Run(E, 'GRANT ALL ON TABLE rlsd TO rlsdr');
  Run(E, 'ALTER TABLE rlsd ENABLE ROW LEVEL SECURITY');
  Run(E, 'CREATE POLICY pdel ON rlsd FOR DELETE USING (id <= 5)');
  Run(E, 'SET ROLE rlsdr');
  Run(E, 'DELETE FROM rlsd WHERE id BETWEEN 0 AND 20');
  Run(E, 'SET ROLE NONE');
  Chk('K7 RLS delete visible only', Qi(E, 'SELECT COUNT(*) FROM rlsd') = 15, '');
  Chk('K7b RLS delete kept hidden', Qi(E, 'SELECT COUNT(*) FROM rlsd WHERE id > 5') = 15, '');

  Run(E, 'CREATE TABLE ret (id INTEGER PRIMARY KEY, val INTEGER)');
  Run(E, 'BEGIN');
  for i := 0 to 20 do
    Run(E, Format('INSERT INTO ret (id,val) VALUES (%d,%d)', [i, i]));
  Run(E, 'COMMIT');
  r := E.Sq.Exec('UPDATE ret SET val = val + 1 WHERE id BETWEEN 3 AND 7 RETURNING id');
  Chk('K8 RETURNING update rows', Length(r.Rows) = 5, 'rows=' + IntToStr(Length(r.Rows)));
  Chk('K8b RETURNING update applied', Qi(E, 'SELECT val FROM ret WHERE id = 5') = 6, '');
  r := E.Sq.Exec('DELETE FROM ret WHERE id BETWEEN 3 AND 5 RETURNING id');
  Chk('K9 RETURNING delete rows', Length(r.Rows) = 3, 'rows=' + IntToStr(Length(r.Rows)));
  Chk('K9b RETURNING delete applied', Qi(E, 'SELECT COUNT(*) FROM ret') = 18, '');

  { Overflow / freelist / reopen }
  Run(E, 'CREATE TABLE ov (id INTEGER PRIMARY KEY, val INTEGER, txt TEXT)');
  long1 := LongText('L1-', 4000);
  long2 := LongText('L2-', 4000);
  Run(E, 'BEGIN');
  for i := 0 to 199 do
    Run(E, Format('INSERT INTO ov (id,val,txt) VALUES (%d,%d,''%s'')', [i, i, long1]));
  Run(E, 'COMMIT');
  Run(E, 'UPDATE ov SET val = val + 1 WHERE id BETWEEN 10 AND 19');
  got := Q(E, 'SELECT txt FROM ov WHERE id = 15');
  Chk('O1 overflow update preserves txt', (Length(got) = 4000) and (got = long1), 'len=' + IntToStr(Length(got)));
  Run(E, 'DELETE FROM ov WHERE id BETWEEN 10 AND 19');
  Chk('O2 overflow delete count', Qi(E, 'SELECT COUNT(*) FROM ov') = 190, '');
  Run(E, 'BEGIN');
  for i := 10 to 19 do
    Run(E, Format('INSERT INTO ov (id,val,txt) VALUES (%d,0,''%s'')', [i, long2]));
  Run(E, 'COMMIT');
  got := Q(E, 'SELECT txt FROM ov WHERE id = 15');
  Chk('O3 freelist reuse readback', (Length(got) = 4000) and (got = long2), 'len=' + IntToStr(Length(got)));

  { Kapat/ac: kalicilik + checksum + ornek PK }
  CloseEnv(E);
  OpenEnv(GDir, E);
  Chk('R1 reopen count t10k', Qi(E, 'SELECT COUNT(*) FROM t10k') = 10000, '');
  Chk('R2 reopen checksum t10k', Checksum(E, 't10k') = t10kHash, '');
  Chk('R3 reopen sample t10k', Qi(E, 'SELECT val FROM t10k WHERE id = 4000') = 4000, '');
  Chk('R4 reopen t1m empty', Qi(E, 'SELECT COUNT(*) FROM t1m') = 0, '');
  Chk('R5 reopen ov', (Qi(E, 'SELECT COUNT(*) FROM ov') = 200) and
    (Q(E, 'SELECT txt FROM ov WHERE id = 15') = long2), '');
  Chk('R6 reopen txn', Qi(E, 'SELECT val FROM txn WHERE id = 8') = 800, '');

  { Iki yazar / bayat nesil: B acikken A commit eder, B tazelenir ve tersi. }
  dir2 := IncludeTrailingPathDelimiter(GDir) + 'mw';
  Wipe(dir2);
  OpenEnv(dir2, E);
  Run(E, 'CREATE TABLE mw (id INTEGER PRIMARY KEY, val INTEGER)');
  Run(E, 'BEGIN');
  for i := 0 to 499 do
    Run(E, Format('INSERT INTO mw (id,val) VALUES (%d,%d)', [i, i]));
  Run(E, 'COMMIT');
  OpenEnv(dir2, EB);
  Chk('M1 B ilk gorunum', Qi(EB, 'SELECT COUNT(*) FROM mw') = 500, '');
  Run(E, 'BEGIN');
  Run(E, 'UPDATE mw SET val = val + 100 WHERE id BETWEEN 100 AND 199');
  Run(E, 'DELETE FROM mw WHERE id BETWEEN 200 AND 299');
  Run(E, 'COMMIT');
  Chk('M2 B stale refresh count', Qi(EB, 'SELECT COUNT(*) FROM mw') = 400, '');
  Chk('M2b B stale refresh updated', Qi(EB, 'SELECT val FROM mw WHERE id = 150') = 250, '');
  Run(EB, 'DELETE FROM mw WHERE id BETWEEN 0 AND 99');
  Chk('M3 A sees B commit', Qi(E, 'SELECT COUNT(*) FROM mw') = 300, '');
  CloseEnv(EB);
  CloseEnv(E);

  { Commit sirasinda gercek surec olumu (DELETE ve UPDATE). }
  TestCrash;

  WriteLn('SONUC: ', GPass, ' PASS, ', GFail, ' FAIL');
  if GFail > 0 then Halt(1);
end.
