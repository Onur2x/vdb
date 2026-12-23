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

  { SKILL27 P2 §3: es zamanli okuyucu/yazar. VDB coklu surec modeli:
    okuyucu ayri bir surecte salt-okunur baglantiyla dongu yapar, yazici
    bu surecte commit eder. Her satir ya eski ya yeni degerde ve monoton
    olmalidir (ayni surecte iki baglanti motorun surec-ici kilit
    varsayimini bozar; bkz. rapor). }

function SqScalar(S: TVSql; const ASql: string): string;
var
  r: TSqlResult;
begin
  r := S.Exec(ASql);
  if (Length(r.Rows) = 0) or (Length(r.Rows[0]) = 0) then Exit('');
  Result := Trim(r.Rows[0][0]);
end;

function StartCredChild(const ADb, ADir, AStop, ARes: string): TProcess;
begin
  Result := TProcess.Create(nil);
  Result.Executable := ParamStr(0);
  Result.Parameters.Add('credchild');
  Result.Parameters.Add(ADb);
  Result.Parameters.Add(ADir);
  Result.Parameters.Add(AStop);
  Result.Parameters.Add(ARes);
  Result.Options := [];
  Result.Execute;
end;

procedure RunCredChild(const ADb, ADir, AStop, ARes: string);
var
  Be: IVdbBackend;
  Tb: TVTableDb;
  Sq: TVSql;
  i, id, wrong: Integer;
  cur: Int64;
  last: array[1..400] of Int64;
  s, info, err: string;
  sl: TStringList;
  j: Integer;
begin
  err := '';
  wrong := 0;
  info := '';
  i := 0;
  for j := 1 to 400 do last[j] := 0;
  try
    VdbOpenReadOnly(ADb, Be, 0, 5000);
    Tb := TVTableDb.CreateBackend(Be);
    try
      Tb.Open(ADir);
      Sq := TVSql.Create(Tb);
      try
        sl := TStringList.Create;
        try
          sl.Text := 'ready';
          sl.SaveToFile(ARes + '.ready');
        finally
          sl.Free;
        end;
        while not FileExists(AStop) do
        begin
          id := 1 + ((i * 7919) mod 400);
          s := SqScalar(Sq, 'SELECT val FROM cr WHERE id = ' + IntToStr(id));
          cur := StrToInt64Def(s, -1);
          Inc(i);
          if (cur < id) or (cur > id + 40) or (cur < last[id]) then
          begin
            Inc(wrong);
            if info = '' then
              info := Format('i=%d id=%d v=%d last=%d s=%s', [i, id, cur, last[id], s]);
          end;
          if cur > last[id] then last[id] := cur;
        end;
      finally
        Sq.Free;
      end;
    finally
      Tb.Free;
      Be := nil;
    end;
  except
    on E: Exception do
      err := E.Message;
  end;
  sl := TStringList.Create;
  try
    sl.Add(Format('reads=%d wrong=%d info=%s err=%s', [i, wrong, info, err]));
    sl.SaveToFile(ARes);
  finally
    sl.Free;
  end;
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

{ SKILL27 P2 §3: es zamanli salt-okunur okuyucu varken yazici acilisi/COMMIT
  kilidi bekleme sureli olmalidir (VDB_DEF_BUSY_MS = 0; SQLite busy_timeout
  esdegeri). Boylece okuyucunun kisa paylasimli kilidi yazari reddettirmez. }
procedure OpenEnvBusy(const ADir: string; ABusyMs: Integer; out R: TEnv);
begin
  R.Be := TVdbBackendV3.Create(IncludeTrailingPathDelimiter(ADir) + 't.odb',
    False, 512, ABusyMs);
  R.Be.DurableOnFlush := False;
  R.Tb := TVTableDb.CreateBackend(R.Be);
  R.Tb.Open(ADir);
  R.Sq := TVSql.Create(R.Tb);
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
  if AMode = 'del' then
    Run(E, 'DELETE FROM ci WHERE id BETWEEN 25 AND 74');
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
  Run(E, 'CREATE TABLE ci (id INTEGER PRIMARY KEY, grp INTEGER, val INTEGER)');
  Run(E, 'CREATE INDEX ix_ci_grp ON ci(grp)');
  Run(E, 'CREATE INDEX ix_ci_val ON ci(val)');
  Run(E, 'BEGIN');
  for i := 0 to 99 do
    Run(E, Format('INSERT INTO ci (id, grp, val) VALUES (%d,%d,%d)',
      [i, i mod 10, i]));
  Run(E, 'COMMIT');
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
  { SKILL27 P3: indeksli tablo da ayni islemde atomik olmali; kirilma
    sonrasi ikincil indeks sorgulari satirlarla tutarli olmali. }
  Chk('C2b indexed delete crash atomic count',
    Qi(E, 'SELECT COUNT(*) FROM ci') = cnt,
    'ci=' + IntToStr(Qi(E, 'SELECT COUNT(*) FROM ci')) + ' c=' + IntToStr(cnt));
  if cnt = 50 then
    Chk('C3b indexed delete crash index consistent',
      (Qi(E, 'SELECT COUNT(*) FROM ci WHERE grp = 0') = 5) and
      (Qi(E, 'SELECT val FROM ci WHERE val = 50') = -1),
      'g0=' + IntToStr(Qi(E, 'SELECT COUNT(*) FROM ci WHERE grp = 0')))
  else
    Chk('C3b indexed delete crash index intact',
      (Qi(E, 'SELECT COUNT(*) FROM ci WHERE grp = 0') = 10) and
      (Qi(E, 'SELECT val FROM ci WHERE val = 50') = 50),
      'g0=' + IntToStr(Qi(E, 'SELECT COUNT(*) FROM ci WHERE grp = 0')));
  Run(E, 'DELETE FROM c WHERE id = 99');
  Chk('C4 delete crash writable', Qi(E, 'SELECT COUNT(*) FROM c') = cnt - 1, '');
  Run(E, 'DELETE FROM ci WHERE id = 99');
  Chk('C4b indexed delete crash writable',
    (Qi(E, 'SELECT COUNT(*) FROM ci') = cnt - 1) and
    (Qi(E, 'SELECT val FROM ci WHERE val = 99') = -1), '');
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
  P: TProcess;
  r: TSqlResult;
  err, dir, dir2, crRes, crStop, crLine, crErr: string;
  crOk, tmo: Integer;
  crReads, crWrong: Integer;
  crS: TStringList;
  i: Integer;
  ok: Boolean;
  beforeHash, t10kHash, hash1: QWord;
  long1, long2, got: string;
begin
  if ParamCount >= 4 then
    if ParamStr(1) = 'crashchild' then
    begin
      RunCrashChild(ParamStr(2), ParamStr(3), StrToIntDef(ParamStr(4), 12));
      Exit;
    end;
  if (ParamCount >= 5) and (ParamStr(1) = 'credchild') then
  begin
    RunCredChild(ParamStr(2), ParamStr(3), ParamStr(4), ParamStr(5));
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

  { SKILL27 P2 §3: SAVEPOINT + ROLLBACK TO (hizli PK aralik UPDATE yolu) }
  Run(E, 'CREATE TABLE sp (id INTEGER PRIMARY KEY, val INTEGER)');
  Run(E, 'BEGIN');
  for i := 0 to 199 do
    Run(E, Format('INSERT INTO sp (id,val) VALUES (%d,%d)', [i, i]));
  Run(E, 'COMMIT');
  beforeHash := Checksum(E, 'sp');
  { P1: islem basinda (OrderLen=0) savepoint -> flat hizli yol; ROLLBACK TO }
  Run(E, 'BEGIN');
  Run(E, 'SAVEPOINT sp0');
  Run(E, 'UPDATE sp SET val = val + 1 WHERE id BETWEEN 0 AND 99');
  Chk('P1 savepoint update visible in tx', Qi(E, 'SELECT val FROM sp WHERE id = 50') = 51,
    'v=' + Q(E, 'SELECT val FROM sp WHERE id = 50'));
  Run(E, 'ROLLBACK TO SAVEPOINT sp0');
  Chk('P2 savepoint rollback hash', Checksum(E, 'sp') = beforeHash, '');
  Chk('P2b savepoint rollback count', Qi(E, 'SELECT COUNT(*) FROM sp') = 200, '');
  Chk('P2c savepoint rollback value', Qi(E, 'SELECT val FROM sp WHERE id = 50') = 50, '');
  { Ayni islemde geri alma sonrasi yeni yazim ve commit }
  Run(E, 'UPDATE sp SET val = val + 5 WHERE id BETWEEN 100 AND 199');
  Run(E, 'COMMIT');
  Chk('P3 savepoint then commit update',
    (Qi(E, 'SELECT val FROM sp WHERE id = 150') = 155) and
    (Qi(E, 'SELECT val FROM sp WHERE id = 50') = 50), '');
  Run(E, 'UPDATE sp SET val = val - 5 WHERE id BETWEEN 100 AND 199');
  Chk('P3b restore hash after savepoint tests', Checksum(E, 'sp') = beforeHash, '');
  { P4: savepoint oncesi yazim varken (OrderLen>0, klasik yol) ROLLBACK TO }
  Run(E, 'BEGIN');
  Run(E, 'INSERT INTO sp (id,val) VALUES (500,500)');
  Run(E, 'SAVEPOINT s1');
  Run(E, 'UPDATE sp SET val = val + 7 WHERE id BETWEEN 0 AND 49');
  Chk('P4 nested savepoint sees update', Qi(E, 'SELECT val FROM sp WHERE id = 10') = 17,
    'v=' + Q(E, 'SELECT val FROM sp WHERE id = 10'));
  Run(E, 'ROLLBACK TO SAVEPOINT s1');
  Chk('P4b nested rollback reverts update', Qi(E, 'SELECT val FROM sp WHERE id = 10') = 10,
    'v=' + Q(E, 'SELECT val FROM sp WHERE id = 10'));
  Chk('P4c nested rollback keeps pre-savepoint insert',
    Qi(E, 'SELECT val FROM sp WHERE id = 500') = 500, '');
  Run(E, 'COMMIT');
  Chk('P4d nested commit persisted',
    (Qi(E, 'SELECT val FROM sp WHERE id = 10') = 10) and
    (Qi(E, 'SELECT val FROM sp WHERE id = 500') = 500), '');
  Run(E, 'DELETE FROM sp WHERE id = 500');
  { P5: ic ice iki savepoint (sa, sb) ve kademeli geri alma }
  Run(E, 'BEGIN');
  Run(E, 'UPDATE sp SET val = val + 1 WHERE id BETWEEN 0 AND 9');
  Run(E, 'SAVEPOINT sa');
  Run(E, 'UPDATE sp SET val = val + 1 WHERE id BETWEEN 0 AND 19');
  Run(E, 'SAVEPOINT sb');
  Run(E, 'UPDATE sp SET val = val + 1 WHERE id BETWEEN 0 AND 29');
  Run(E, 'ROLLBACK TO SAVEPOINT sb');
  Chk('P5 rollback to inner savepoint',
    (Qi(E, 'SELECT val FROM sp WHERE id = 5') = 7) and
    (Qi(E, 'SELECT val FROM sp WHERE id = 25') = 25),
    'v5=' + Q(E, 'SELECT val FROM sp WHERE id = 5') + ' v25=' + Q(E, 'SELECT val FROM sp WHERE id = 25'));
  Run(E, 'ROLLBACK TO SAVEPOINT sa');
  Chk('P5b rollback to outer savepoint',
    (Qi(E, 'SELECT val FROM sp WHERE id = 5') = 6) and
    (Qi(E, 'SELECT val FROM sp WHERE id = 15') = 15),
    'v5=' + Q(E, 'SELECT val FROM sp WHERE id = 5') + ' v15=' + Q(E, 'SELECT val FROM sp WHERE id = 15'));
  Run(E, 'COMMIT');
  Chk('P5c nested commit state',
    (Qi(E, 'SELECT val FROM sp WHERE id = 5') = 6) and
    (Qi(E, 'SELECT val FROM sp WHERE id = 15') = 15), '');
  Run(E, 'UPDATE sp SET val = val - 1 WHERE id BETWEEN 0 AND 9');
  Chk('P5d restore hash after nested savepoints', Checksum(E, 'sp') = beforeHash, '');

  { SKILL27 P2 §3: indeksli tabloda UPDATE (generic UpdateWhere yolu,
    update_indexed / update_unindexed profiliyle ayni sema ve SQL) }
  Run(E, 'CREATE TABLE iu (id INTEGER PRIMARY KEY, grp INTEGER, val INTEGER, txt TEXT)');
  Run(E, 'CREATE INDEX ix_iu_grp ON iu(grp)');
  Run(E, 'CREATE INDEX ix_iu_val ON iu(val)');
  Run(E, 'CREATE INDEX ix_iu_txt ON iu(txt)');
  Run(E, 'BEGIN');
  for i := 0 to 999 do
    Run(E, Format('INSERT INTO iu (id,grp,val,txt) VALUES (%d,%d,%d,''r%d'')',
      [i, i mod 10, i, i]));
  Run(E, 'COMMIT');
  beforeHash := Checksum(E, 'iu');
  Run(E, 'UPDATE iu SET val = val + 1 WHERE id BETWEEN 100 AND 199');
  Chk('I1 indexed table range update row', Qi(E, 'SELECT val FROM iu WHERE id = 150') = 151,
    'v=' + Q(E, 'SELECT val FROM iu WHERE id = 150'));
  Chk('I1b indexed table range update sum', Qi(E, 'SELECT SUM(val) FROM iu') = 499600, '');
  Chk('I1c grp index count', Qi(E, 'SELECT COUNT(*) FROM iu WHERE grp = 3') = 100, '');
  Chk('I1d updated val found via index', Qi(E, 'SELECT COUNT(*) FROM iu WHERE val = 151') = 1, '');
  Chk('I1e updated val consistent with txt index',
    (Qi(E, 'SELECT COUNT(*) FROM iu WHERE txt = ''r150'' AND val = 151') = 1) and
    (Qi(E, 'SELECT COUNT(*) FROM iu WHERE txt = ''r150'' AND val = 150') = 0), '');
  hash1 := Checksum(E, 'iu');
  Run(E, 'BEGIN');
  Run(E, 'UPDATE iu SET val = val + 1 WHERE id BETWEEN 200 AND 299');
  Chk('I2 indexed update visible', Qi(E, 'SELECT val FROM iu WHERE id = 250') = 251,
    'v=' + Q(E, 'SELECT val FROM iu WHERE id = 250'));
  Run(E, 'ROLLBACK');
  Chk('I2b indexed rollback hash', Checksum(E, 'iu') = hash1, '');
  Chk('I2c indexed rollback val index',
    (Qi(E, 'SELECT COUNT(*) FROM iu WHERE val = 250') = 1) and
    (Qi(E, 'SELECT val FROM iu WHERE id = 250') = 250), '');
  Run(E, 'BEGIN');
  Run(E, 'UPDATE iu SET grp = grp + 1 WHERE grp = 3');
  Chk('I3 indexed update old key gone', Qi(E, 'SELECT COUNT(*) FROM iu WHERE grp = 3') = 0, '');
  Chk('I3b indexed update new key count', Qi(E, 'SELECT COUNT(*) FROM iu WHERE grp = 4') = 200, '');
  Run(E, 'ROLLBACK');
  Chk('I3c indexed update rollback keys',
    (Qi(E, 'SELECT COUNT(*) FROM iu WHERE grp = 3') = 100) and
    (Qi(E, 'SELECT COUNT(*) FROM iu WHERE grp = 4') = 100), '');
  Chk('I3d indexed update rollback hash', Checksum(E, 'iu') = hash1, '');
  Run(E, 'BEGIN');
  Run(E, 'UPDATE iu SET txt = ''upd'' WHERE grp = 3');
  Chk('I4 unindexed col update', Qi(E, 'SELECT COUNT(*) FROM iu WHERE grp = 3 AND txt = ''upd''') = 100, '');
  Run(E, 'ROLLBACK');
  Chk('I4b unindexed col rollback', Qi(E, 'SELECT COUNT(*) FROM iu WHERE txt = ''upd''') = 0, '');
  { SKILL28 P1: UPDATE + SAVEPOINT ve commit'li indeksli kolon guncellemesi }
  Run(E, 'BEGIN');
  Run(E, 'SAVEPOINT isp');
  Run(E, 'UPDATE iu SET val = val + 5 WHERE id BETWEEN 0 AND 49');
  Run(E, 'SAVEPOINT isp2');
  Run(E, 'UPDATE iu SET grp = grp + 2 WHERE id BETWEEN 0 AND 24');
  Run(E, 'ROLLBACK TO SAVEPOINT isp2');
  Chk('I5 indexed update inner savepoint',
    (Qi(E, 'SELECT val FROM iu WHERE id = 10') = 15) and
    (Qi(E, 'SELECT grp FROM iu WHERE id = 10') = 0) and
    (Qi(E, 'SELECT COUNT(*) FROM iu WHERE val = 15') = 1), '');
  Run(E, 'ROLLBACK TO SAVEPOINT isp');
  Chk('I5b indexed update outer savepoint hash', Checksum(E, 'iu') = hash1, '');
  Run(E, 'COMMIT');
  Run(E, 'UPDATE iu SET grp = grp + 5 WHERE id BETWEEN 300 AND 399');
  Chk('I6 committed indexed col update',
    (Qi(E, 'SELECT grp FROM iu WHERE id = 350') = 5) and
    (Qi(E, 'SELECT COUNT(*) FROM iu WHERE grp = 3') = 90) and
    (Qi(E, 'SELECT COUNT(*) FROM iu WHERE grp = 8') = 100) and
    (Qi(E, 'SELECT COUNT(*) FROM iu WHERE grp = 5') = 100) and
    (Qi(E, 'SELECT COUNT(*) FROM iu WHERE grp = 13') = 10),
    'g350=' + Q(E, 'SELECT grp FROM iu WHERE id = 350') +
    ' c3=' + Q(E, 'SELECT COUNT(*) FROM iu WHERE grp = 3') +
    ' c8=' + Q(E, 'SELECT COUNT(*) FROM iu WHERE grp = 8'));

  { SKILL27 P3 §3: indeksli tabloda aralik DELETE (hizli PK yol + toplu
    ikincil indeks silme): 500 / 10K / 100K, ROLLBACK, SAVEPOINT, tekrar. }
  Run(E, 'CREATE TABLE idel (id INTEGER PRIMARY KEY, grp INTEGER, val INTEGER, txt TEXT)');
  Run(E, 'CREATE INDEX ix_idel_grp ON idel(grp)');
  Run(E, 'CREATE INDEX ix_idel_val ON idel(val)');
  Prefill(E, 'idel', 20000);
  Chk('D1 indexed delete baseline', Qi(E, 'SELECT COUNT(*) FROM idel') = 20000, '');
  Run(E, 'DELETE FROM idel WHERE id BETWEEN 5000 AND 5499');
  Chk('D2 indexed delete 500 count', Qi(E, 'SELECT COUNT(*) FROM idel') = 19500, '');
  Chk('D2b indexed delete 500 grp index',
    (Qi(E, 'SELECT COUNT(*) FROM idel WHERE grp = 3') = 1950) and
    (Qi(E, 'SELECT COUNT(*) FROM idel WHERE grp = 0') = 1950), '');
  Chk('D2c indexed delete 500 val index',
    (Qi(E, 'SELECT val FROM idel WHERE val = 5000') = -1) and
    (Qi(E, 'SELECT val FROM idel WHERE val = 4999') = 4999) and
    (Qi(E, 'SELECT val FROM idel WHERE val = 5500') = 5500), '');
  beforeHash := Checksum(E, 'idel');
  Run(E, 'BEGIN');
  Run(E, 'DELETE FROM idel WHERE id BETWEEN 10000 AND 19999');
  Chk('D3 indexed delete 10k tx count', Qi(E, 'SELECT COUNT(*) FROM idel') = 9500, '');
  Chk('D3b indexed delete 10k tx index',
    (Qi(E, 'SELECT val FROM idel WHERE val = 12000') = -1) and
    (Qi(E, 'SELECT COUNT(*) FROM idel WHERE grp = 0') = 950), '');
  Run(E, 'ROLLBACK');
  Chk('D4 indexed delete rollback hash', Checksum(E, 'idel') = beforeHash, '');
  Chk('D4b indexed delete rollback index',
    (Qi(E, 'SELECT COUNT(*) FROM idel') = 19500) and
    (Qi(E, 'SELECT val FROM idel WHERE val = 12000') = 12000) and
    (Qi(E, 'SELECT COUNT(*) FROM idel WHERE grp = 0') = 1950), '');
  Run(E, 'BEGIN');
  Run(E, 'SAVEPOINT dsp');
  Run(E, 'DELETE FROM idel WHERE id BETWEEN 10000 AND 14999');
  Chk('D5 indexed delete savepoint visible',
    (Qi(E, 'SELECT COUNT(*) FROM idel') = 14500) and
    (Qi(E, 'SELECT val FROM idel WHERE val = 12000') = -1), '');
  Run(E, 'ROLLBACK TO SAVEPOINT dsp');
  Chk('D5b indexed delete savepoint rollback',
    (Qi(E, 'SELECT COUNT(*) FROM idel') = 19500) and
    (Qi(E, 'SELECT val FROM idel WHERE val = 12000') = 12000) and
    (Checksum(E, 'idel') = beforeHash), '');
  Run(E, 'COMMIT');
  r := E.Sq.Exec('DELETE FROM idel WHERE id BETWEEN 5000 AND 5499');
  Chk('D6 repeated indexed delete zero affected',
    (r.Affected = 0) and (Qi(E, 'SELECT COUNT(*) FROM idel') = 19500), '');
  r := E.Sq.Exec('DELETE FROM idel WHERE id BETWEEN 10000 AND 19999');
  Chk('D6b indexed delete 10k affected', r.Affected = 10000, '');
  Chk('D6c indexed delete 10k index final',
    (Qi(E, 'SELECT COUNT(*) FROM idel') = 9500) and
    (Qi(E, 'SELECT COUNT(*) FROM idel WHERE grp = 0') = 950) and
    (Qi(E, 'SELECT COUNT(*) FROM idel WHERE grp = 3') = 950) and
    (Qi(E, 'SELECT val FROM idel WHERE val = 15000') = -1) and
    (Qi(E, 'SELECT val FROM idel WHERE val = 6000') = 6000), '');

  { Tekil (UNIQUE) ikincil indekste silme + geri alma + tekrar kullanim. }
  Run(E, 'CREATE TABLE uid (id INTEGER PRIMARY KEY, u INTEGER UNIQUE)');
  Run(E, 'BEGIN');
  for i := 0 to 99 do
    Run(E, Format('INSERT INTO uid (id,u) VALUES (%d,%d)', [i, i]));
  Run(E, 'COMMIT');
  Run(E, 'BEGIN');
  Run(E, 'DELETE FROM uid WHERE id BETWEEN 0 AND 9');
  Run(E, 'ROLLBACK');
  ok := ExpectErr(E, 'INSERT INTO uid (id,u) VALUES (1000,0)', err);
  Chk('D7 unique index delete rollback restores owner', ok, err);
  Chk('D7b unique index delete rollback count', Qi(E, 'SELECT COUNT(*) FROM uid') = 100, '');
  Run(E, 'DELETE FROM uid WHERE id BETWEEN 25 AND 74');
  Chk('D8 unique index delete count', Qi(E, 'SELECT COUNT(*) FROM uid') = 50, '');
  Chk('D8b unique index deleted key absent',
    (Qi(E, 'SELECT id FROM uid WHERE u = 50') = -1) and
    (Qi(E, 'SELECT COUNT(*) FROM uid WHERE u = 50') = 0), '');
  Run(E, 'INSERT INTO uid (id,u) VALUES (1001,50)');
  Chk('D8c unique key reusable after delete', Qi(E, 'SELECT id FROM uid WHERE u = 50') = 1001, '');

  Run(E, 'CREATE TABLE idel100k (id INTEGER PRIMARY KEY, grp INTEGER, val INTEGER, txt TEXT)');
  Run(E, 'CREATE INDEX ix_idel100k_grp ON idel100k(grp)');
  Run(E, 'CREATE INDEX ix_idel100k_val ON idel100k(val)');
  Prefill(E, 'idel100k', 100000);
  Run(E, 'DELETE FROM idel100k WHERE id BETWEEN 0 AND 99999');
  Chk('D9 indexed delete 100k count', Qi(E, 'SELECT COUNT(*) FROM idel100k') = 0, '');
  Chk('D9b indexed delete 100k indexes empty',
    (Qi(E, 'SELECT COUNT(*) FROM idel100k WHERE grp = 0') = 0) and
    (Qi(E, 'SELECT COUNT(*) FROM idel100k WHERE val = 50000') = 0), '');
  Run(E, 'INSERT INTO idel100k (id,grp,val,txt) VALUES (42,7,42,''reuse'')');
  Chk('D9c indexed delete 100k reuse',
    (Qi(E, 'SELECT COUNT(*) FROM idel100k') = 1) and
    (Qi(E, 'SELECT COUNT(*) FROM idel100k WHERE grp = 7') = 1) and
    (Qi(E, 'SELECT COUNT(*) FROM idel100k WHERE val = 42') = 1), '');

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
  { SKILL28 P1: yeniden acilis sonrasi indeksli UPDATE kalicilik + indeks }
  Chk('R7 reopen iu indexed update',
    (Qi(E, 'SELECT COUNT(*) FROM iu') = 1000) and
    (Qi(E, 'SELECT val FROM iu WHERE id = 150') = 151) and
    (Qi(E, 'SELECT COUNT(*) FROM iu WHERE val = 151') = 1) and
    (Qi(E, 'SELECT grp FROM iu WHERE id = 350') = 5) and
    (Qi(E, 'SELECT COUNT(*) FROM iu WHERE grp = 3') = 90) and
    (Qi(E, 'SELECT COUNT(*) FROM iu WHERE grp = 8') = 100), '');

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

  { SKILL27 P2 §3: es zamanli okuyucu ve yazar (ayni dosya, ayri surec) }
  dir2 := IncludeTrailingPathDelimiter(GDir) + 'conc';
  Wipe(dir2);
  OpenEnv(dir2, E);
  Run(E, 'CREATE TABLE cr (id INTEGER PRIMARY KEY, val INTEGER)');
  Run(E, 'BEGIN');
  for i := 1 to 400 do
    Run(E, Format('INSERT INTO cr (id,val) VALUES (%d,%d)', [i, i]));
  Run(E, 'COMMIT');
  CloseEnv(E);
  crRes := IncludeTrailingPathDelimiter(dir2) + 'conc_res.txt';
  crStop := IncludeTrailingPathDelimiter(dir2) + 'conc.stop';
  SysUtils.DeleteFile(crRes);
  SysUtils.DeleteFile(crRes + '.ready');
  SysUtils.DeleteFile(crStop);
  P := StartCredChild(IncludeTrailingPathDelimiter(dir2) + 't.odb', dir2, crStop, crRes);
  tmo := 0;
  while (not FileExists(crRes + '.ready')) and (tmo < 2000) do
  begin
    Sleep(5);
    Inc(tmo);
  end;
  crOk := 0;
  crErr := '';
  try
    OpenEnvBusy(dir2, 5000, E);
    try
      i := 0;
      tmo := 0;
      while (crOk < 40) and (crErr = '') and (tmo < 20000) do
      begin
        try
          Run(E, 'BEGIN');
          Run(E, 'UPDATE cr SET val = val + 1 WHERE id BETWEEN 1 AND 400');
          Run(E, 'COMMIT');
          Inc(crOk);
          i := 0;
        except
          on Ex: Exception do
          begin
            try Run(E, 'ROLLBACK'); except end;
            Inc(tmo);
            Inc(i);
            if i >= 200 then
              crErr := Ex.Message;
            Sleep(1);
          end;
        end;
      end;
    finally
      CloseEnv(E);
    end;
  except
    on Ex: Exception do
      crErr := Ex.Message;
  end;
  crS := TStringList.Create;
  try
    crS.Text := 'stop';
    crS.SaveToFile(crStop);
  finally
    crS.Free;
  end;
  P.WaitOnExit;
  P.Free;
  crReads := 0;
  crWrong := -1;
  crLine := '';
  if FileExists(crRes) then
  begin
    crS := TStringList.Create;
    try
      crS.LoadFromFile(crRes);
      if crS.Count > 0 then crLine := crS[0];
    finally
      crS.Free;
    end;
    crReads := StrToIntDef(Copy(crLine, Pos('reads=', crLine) + 6,
      Pos(' wrong=', crLine) - Pos('reads=', crLine) - 6), 0);
    crWrong := StrToIntDef(Copy(crLine, Pos('wrong=', crLine) + 6,
      Pos(' info=', crLine) - Pos('wrong=', crLine) - 6), -1);
  end;
  Chk('CR1 concurrent reader ok', (crReads > 0) and (crWrong = 0) and
    (Pos('err=', crLine) > 0) and (Copy(crLine, Pos('err=', crLine) + 4, 9999) = ''),
    crLine);
  Chk('CR2 concurrent writer committed', (crOk = 40) and (crErr = ''),
    'ok=' + IntToStr(crOk) + ' retries=' + IntToStr(tmo) + ' err=' + crErr);
  OpenEnv(dir2, E);
  Chk('CR3 final count', Qi(E, 'SELECT COUNT(*) FROM cr') = 400, '');
  Chk('CR4 final sum', Qi(E, 'SELECT SUM(val) FROM cr') = 96200,
    'sum=' + Q(E, 'SELECT SUM(val) FROM cr'));
  Chk('CR5 final samples',
    (Qi(E, 'SELECT val FROM cr WHERE id = 1') = 41) and
    (Qi(E, 'SELECT val FROM cr WHERE id = 400') = 440), '');
  beforeHash := Checksum(E, 'cr');
  CloseEnv(E);
  OpenEnv(dir2, E);
  Chk('CR6 reopen checksum', Checksum(E, 'cr') = beforeHash, '');
  CloseEnv(E);

  WriteLn('SONUC: ', GPass, ' PASS, ', GFail, ' FAIL');
  if GFail > 0 then Halt(1);
end.
