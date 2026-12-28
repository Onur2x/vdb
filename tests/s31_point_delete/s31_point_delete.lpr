program s31_point_delete;
{ SKILL31 §5 point DELETE correctness tests.
  Kapsam: 1/10/100/200/1000 silme; 0/1/2/4 ikincil indeks;
  tek islem / autocommit / rollback / cokme + yeniden acilis + VerifyEx. }
{$mode delphi}{$H+}
uses
  {$IFDEF UNIX}cthreads,{$ENDIF}
  SysUtils, Classes, VDbTypes, VDbBackendApi, VDbPageEngine, VDbBackendV3,
  VDbTable, VDbSql;

const
  NROWS = 6000;
  ROLLBACK_FROM = 5101;
  ROLLBACK_COUNT = 200;
  CRASH_FROM = 5401;
  CRASH_COUNT = 200;

type
  TEnv = record
    BeC: TVdbBackendV3;
    Be: IVdbBackend;
    Tb: TVTableDb;
    Sq: TVSql;
  end;

var
  GDir: string;
  GPass, GFail: Integer;
  GDel: array[0..NROWS + 10] of Boolean;

procedure Chk(const AName: string; ACond: Boolean; const ADetail: string = '');
begin
  if ACond then
  begin
    Inc(GPass);
    WriteLn('PASS ', AName);
  end
  else
  begin
    Inc(GFail);
    WriteLn('FAIL ', AName, '  ', ADetail);
  end;
  Flush(Output);
end;

procedure Wipe(const ADir: string);
var
  sr: TSearchRec;
begin
  ForceDirectories(ADir);
  if FindFirst(IncludeTrailingPathDelimiter(ADir) + '*', faAnyFile, sr) = 0 then
  begin
    repeat
      if (sr.Name <> '.') and (sr.Name <> '..') then
        DeleteFile(IncludeTrailingPathDelimiter(ADir) + sr.Name);
    until FindNext(sr) <> 0;
    FindClose(sr);
  end;
end;

procedure ResetDel;
var
  i: Integer;
begin
  for i := 0 to High(GDel) do GDel[i] := False;
end;

procedure OpenEnv(const ADir: string; out E: TEnv);
begin
  ForceDirectories(ADir);
  E.BeC := TVdbBackendV3.Create(IncludeTrailingPathDelimiter(ADir) + 't.odb');
  E.BeC.DurableOnFlush := True;
  E.Be := E.BeC;
  E.Tb := TVTableDb.CreateBackend(E.Be);
  E.Tb.Open(ADir);
  E.Sq := TVSql.Create(E.Tb);
end;

procedure CloseEnv(var E: TEnv);
begin
  FreeAndNil(E.Sq);
  FreeAndNil(E.Tb);
  E.Be := nil;
  E.BeC := nil;
end;

procedure Run(Sq: TVSql; const ASql: string);
begin
  Sq.Exec(ASql);
end;

function Q(Sq: TVSql; const ASql: string): string;
var
  r: TSqlResult;
begin
  r := Sq.Exec(ASql);
  if (Length(r.Rows) = 0) or (Length(r.Rows[0]) = 0) then Exit('<bos>');
  Result := Trim(r.Rows[0][0]);
end;

function VerifyPath(const ADb: string; out ARep: string): Boolean;
var
  Own: IVdbBackend;
  Be: TVdbBackendV3;
begin
  Result := False;
  ARep := '';
  Own := TVdbBackendV3.CreateReadOnly(ADb);
  try
    Be := Own as TVdbBackendV3;
    Result := Be.Engine.VerifyEx(vmFull, True, ARep);
  except
    on E: Exception do
      ARep := E.ClassName + ': ' + E.Message;
  end;
  Be := nil;
  Own := nil;
end;

function DelCount: Integer;
var
  i: Integer;
begin
  Result := 0;
  for i := 0 to NROWS do
    if GDel[i] then Inc(Result);
end;

function ExpectMod(AMod, AVal: Integer): Integer;
var
  i: Integer;
begin
  Result := 0;
  for i := 1 to NROWS do
    if (not GDel[i]) and ((i mod AMod) = AVal) then Inc(Result);
end;

procedure CheckIndexCounts(E: TEnv; const ATag: string; AIndexes: Integer);
var
  s: string;
  k: Integer;
begin
  for k := 0 to 2 do
  begin
    if AIndexes >= 1 then
    begin
      s := Q(E.Sq, 'SELECT COUNT(*) FROM bench WHERE a = ' + IntToStr(k));
      Chk(ATag + '.ix.a.' + IntToStr(k), s = IntToStr(ExpectMod(53, k)),
        'actual=' + s + ' exp=' + IntToStr(ExpectMod(53, k)));
    end;
    if AIndexes >= 2 then
    begin
      s := Q(E.Sq, 'SELECT COUNT(*) FROM bench WHERE b = ' + IntToStr(k));
      Chk(ATag + '.ix.b.' + IntToStr(k), s = IntToStr(ExpectMod(47, k)),
        'actual=' + s + ' exp=' + IntToStr(ExpectMod(47, k)));
    end;
    if AIndexes >= 4 then
    begin
      s := Q(E.Sq, 'SELECT COUNT(*) FROM bench WHERE c = ' + IntToStr(k));
      Chk(ATag + '.ix.c.' + IntToStr(k), s = IntToStr(ExpectMod(41, k)),
        'actual=' + s + ' exp=' + IntToStr(ExpectMod(41, k)));
      s := Q(E.Sq, 'SELECT COUNT(*) FROM bench WHERE d = ' + IntToStr(k));
      Chk(ATag + '.ix.d.' + IntToStr(k), s = IntToStr(ExpectMod(37, k)),
        'actual=' + s + ' exp=' + IntToStr(ExpectMod(37, k)));
    end;
  end;
  if AIndexes >= 1 then
  begin
    s := Q(E.Sq, 'SELECT COUNT(*) FROM bench WHERE a >= 0');
    Chk(ATag + '.ix.a.all', s = IntToStr(NROWS - DelCount),
      'actual=' + s + ' exp=' + IntToStr(NROWS - DelCount));
  end;
  if AIndexes >= 4 then
  begin
    s := Q(E.Sq, 'SELECT COUNT(*) FROM bench WHERE b BETWEEN 0 AND 100 AND c >= 0 AND d >= 0');
    Chk(ATag + '.ix.bcd.all', s = IntToStr(NROWS - DelCount),
      'actual=' + s + ' exp=' + IntToStr(NROWS - DelCount));
  end;
end;

procedure CreateSchema(E: TEnv; AIndexes: Integer);
var
  base, i: Int64;
  rows: string;
begin
  Run(E.Sq, 'CREATE TABLE bench (id INTEGER PRIMARY KEY, a INTEGER, b INTEGER, c INTEGER, d INTEGER, txt TEXT)');
  if AIndexes >= 1 then Run(E.Sq, 'CREATE INDEX ix_a ON bench(a)');
  if AIndexes >= 2 then Run(E.Sq, 'CREATE INDEX ix_b ON bench(b)');
  if AIndexes >= 4 then
  begin
    Run(E.Sq, 'CREATE INDEX ix_c ON bench(c)');
    Run(E.Sq, 'CREATE INDEX ix_d ON bench(d)');
  end;
  Run(E.Sq, 'BEGIN');
  base := 1;
  while base <= NROWS do
  begin
    rows := '';
    i := base;
    while (i < base + 100) and (i <= NROWS) do
    begin
      if rows <> '' then rows := rows + ',';
      rows := rows + Format('(%d,%d,%d,%d,%d,''r-%d'')',
        [i, i mod 53, i mod 47, i mod 41, i mod 37, i]);
      Inc(i);
    end;
    Run(E.Sq, 'INSERT INTO bench (id, a, b, c, d, txt) VALUES ' + rows);
    Inc(base, 100);
  end;
  Run(E.Sq, 'COMMIT');
end;

procedure DeleteBlock(E: TEnv; const ATag: string; AIndexes, AStart, N: Integer;
  ASingleTx: Boolean);
var
  k: Integer;
  r: TSqlResult;
  total: Integer;
  s: string;
begin
  total := 0;
  if ASingleTx then Run(E.Sq, 'BEGIN');
  for k := 0 to N - 1 do
  begin
    r := E.Sq.Exec('DELETE FROM bench WHERE id = ' + IntToStr(AStart + k));
    Inc(total, r.Affected);
    GDel[AStart + k] := True;
  end;
  if ASingleTx then Run(E.Sq, 'COMMIT');
  Chk(ATag + '.affected', total = N, 'actual=' + IntToStr(total));
  s := Q(E.Sq, 'SELECT COUNT(*) FROM bench');
  Chk(ATag + '.count', s = IntToStr(NROWS - DelCount),
    'actual=' + s + ' exp=' + IntToStr(NROWS - DelCount));
  s := Q(E.Sq, 'SELECT COUNT(*) FROM bench WHERE id = ' + IntToStr(AStart));
  Chk(ATag + '.gone.first', s = '0', 'actual=' + s);
  s := Q(E.Sq, 'SELECT COUNT(*) FROM bench WHERE id = ' + IntToStr(AStart + N));
  Chk(ATag + '.kept.next', s = '1', 'actual=' + s);
  r := E.Sq.Exec('DELETE FROM bench WHERE id = ' + IntToStr(AStart));
  Chk(ATag + '.redelete.zero', r.Affected = 0, 'actual=' + IntToStr(r.Affected));
  CheckIndexCounts(E, ATag, AIndexes);
end;

procedure RunMode(const AName: string; AIndexes: Integer; ASingleTx: Boolean);
const
  NS: array[0..4] of Integer = (1, 10, 100, 200, 1000);
var
  dir: string;
  E: TEnv;
  t: Integer;
  rep: string;
  s: string;
begin
  dir := IncludeTrailingPathDelimiter(GDir) + AName;
  Wipe(dir);
  ResetDel;
  OpenEnv(dir, E);
  try
    CreateSchema(E, AIndexes);
    Chk(AName + '.initial', Q(E.Sq, 'SELECT COUNT(*) FROM bench') = IntToStr(NROWS));
    for t := 0 to 4 do
      DeleteBlock(E, AName + '.n' + IntToStr(NS[t]), AIndexes,
        t * 1000 + 1, NS[t], ASingleTx);
    { Rollback: 200 silme geri alinir; satirlar ve indeksler korunur. }
    Run(E.Sq, 'BEGIN');
    for t := 0 to ROLLBACK_COUNT - 1 do
      Run(E.Sq, 'DELETE FROM bench WHERE id = ' + IntToStr(ROLLBACK_FROM + t));
    Run(E.Sq, 'ROLLBACK');
    s := Q(E.Sq, 'SELECT COUNT(*) FROM bench');
    Chk(AName + '.rollback.count', s = IntToStr(NROWS - DelCount),
      'actual=' + s);
    s := Q(E.Sq, 'SELECT COUNT(*) FROM bench WHERE id = ' +
      IntToStr(ROLLBACK_FROM));
    Chk(AName + '.rollback.row', s = '1', 'actual=' + s);
    CheckIndexCounts(E, AName + '.rollback', AIndexes);
  finally
    CloseEnv(E);
  end;
  Chk(AName + '.verify.closed', VerifyPath(dir + PathDelim + 't.odb', rep), rep);

  { Cokme: commit sonrasi SimulateCrash, yeniden acilis ve VerifyEx. }
  OpenEnv(dir, E);
  try
    Run(E.Sq, 'BEGIN');
    for t := 0 to CRASH_COUNT - 1 do
    begin
      Run(E.Sq, 'DELETE FROM bench WHERE id = ' + IntToStr(CRASH_FROM + t));
      GDel[CRASH_FROM + t] := True;
    end;
    Run(E.Sq, 'COMMIT');
    E.BeC.Engine.SimulateCrash;
  finally
    CloseEnv(E);
  end;
  Chk(AName + '.verify.after.crash', VerifyPath(dir + PathDelim + 't.odb', rep), rep);
  OpenEnv(dir, E);
  try
    s := Q(E.Sq, 'SELECT COUNT(*) FROM bench');
    Chk(AName + '.reopen.count', s = IntToStr(NROWS - DelCount),
      'actual=' + s + ' exp=' + IntToStr(NROWS - DelCount));
    s := Q(E.Sq, 'SELECT COUNT(*) FROM bench WHERE id = ' +
      IntToStr(CRASH_FROM));
    Chk(AName + '.reopen.crash.gone', s = '0', 'actual=' + s);
    s := Q(E.Sq, 'SELECT COUNT(*) FROM bench WHERE id = ' +
      IntToStr(ROLLBACK_FROM));
    Chk(AName + '.reopen.rollback.kept', s = '1', 'actual=' + s);
    CheckIndexCounts(E, AName + '.reopen', AIndexes);
  finally
    CloseEnv(E);
  end;
end;

begin
  if ParamCount >= 1 then GDir := ParamStr(1) else GDir := 'build\s31\s5\pd_work';
  GPass := 0;
  GFail := 0;
  try
    RunMode('i0_tx', 0, True);
    RunMode('i1_tx', 1, True);
    RunMode('i2_tx', 2, True);
    RunMode('i4_tx', 4, True);
    RunMode('i0_ac', 0, False);
    RunMode('i1_ac', 1, False);
    RunMode('i2_ac', 2, False);
    RunMode('i4_ac', 4, False);
  except
    on E: Exception do
    begin
      Inc(GFail);
      WriteLn('FAIL exception ', E.ClassName, ': ', E.Message);
      DumpExceptionBackTrace(Output);
    end;
  end;
  WriteLn('PASS_COUNT=', GPass, ' FAIL_COUNT=', GFail);
  Flush(Output);
  if GFail <> 0 then Halt(1);
end.
