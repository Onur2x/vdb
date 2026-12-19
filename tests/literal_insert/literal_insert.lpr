program literal_insert;
{ H28 hizli literal INSERT yolu koruma testi.
  Cok satirli VALUES seridi (ExecFastLiteralInsert) + RLS ön-kontrolü +
  okuma kapisi (IVdbReadGate) + CHECK/FK erken cikis degisikliklerinden
  sonra semantigin degismedigini dogrular:
    L1  cok satirli bulk INSERT (1000 satir) sonrasi sayim
    L2  ayni batch icinde duplicate PK -> hata, atomiklik (0 satir eklenir)
    L3  mevcut satirla duplicate PK -> hata
    L4  CHECK ihlali -> hata, satir eklenmez
    L5  UNIQUE ihlali -> hata, satir eklenmez
    L6  FK ihlali -> hata, satir eklenmez
    L7  ikincil indeksli tabloda bulk INSERT -> indeks sayimi = heap sayimi
    L8  kapat/ac sonrasi kalicilik (satir sayisi + indeks sorgusu)
    L9  NULL iceren tablo genel yola duser, dogru sonuc
}
{$mode delphi}{$H+}
uses
  {$IFDEF UNIX}cthreads,{$ENDIF}
  SysUtils, Classes, VDbFactory, VDbBackendApi, VDbBackendV3, VDbTable, VDbSql,
  VDbErr;

var
  GDir, GDb: string;
  GPass, GFail: Integer;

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
  d2: string;
begin
  d2 := IncludeTrailingPathDelimiter(D);
  ForceDirectories(d2);
  if SysUtils.FindFirst(d2 + '*', faAnyFile, sr) = 0 then
  begin
    repeat
      if (sr.Name <> '.') and (sr.Name <> '..') then
        SysUtils.DeleteFile(d2 + sr.Name);
    until SysUtils.FindNext(sr) <> 0;
    SysUtils.FindClose(sr);
  end;
end;

type
  TEnv = record
    Be: IVdbBackend;
    Tb: TVTableDb;
    Sq: TVSql;
  end;

procedure OpenEnv(const ADir: string; out R: TEnv);
begin
  R.Be := TVdbBackendV3.Create(IncludeTrailingPathDelimiter(ADir) + 't.odb');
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

function Qi(E: TEnv; const ASql: string): Integer;
begin
  Result := StrToIntDef(Q(E, ASql), -1);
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

function Batch(const APrefix: string; AId0, ACount: Integer;
  const AExtra: string = ''): string;
var
  i: Integer;
begin
  Result := 'INSERT INTO ' + APrefix + ' (id, g, val, txt) VALUES ';
  for i := 0 to ACount - 1 do
  begin
    if i > 0 then Result := Result + ',';
    Result := Result + '(' + IntToStr(AId0 + i) + ',' +
      IntToStr((AId0 + i) mod 10) + ',' + IntToStr((AId0 + i) * 2) + ',' +
      '''row-' + IntToStr(AId0 + i) + '''';
    if AExtra <> '' then Result := Result + ',' + AExtra;
    Result := Result + ')';
  end;
end;

var
  E: TEnv;
  err: string;
  ok: Boolean;
  i: Integer;
begin
  GPass := 0;
  GFail := 0;
  GDir := IncludeTrailingPathDelimiter(GetTempDir) + 'vdb_literal_insert';
  Wipe(GDir);
  GDb := IncludeTrailingPathDelimiter(GDir) + 't.odb';

  OpenEnv(GDir, E);
  Run(E, 'CREATE TABLE li (id INTEGER PRIMARY KEY, g INTEGER, val INTEGER, txt TEXT)');

  { L1: 1000 satir tek cumlede }
  Run(E, Batch('li', 0, 1000));
  Chk('L1_bulk_1000', Qi(E, 'SELECT COUNT(*) FROM li') = 1000,
    'cnt=' + IntToStr(Qi(E, 'SELECT COUNT(*) FROM li')));

  { L2: ayni cumlede duplicate PK (id=1005 iki kez) -> hata, 0 satir eklenir }
  ok := ExpectErr(E, Batch('li', 1000, 10) + ',(1005,1,1,''dup'')', err);
  Chk('L2_batch_dup_error', ok and (Pos('duplicate', LowerCase(err)) > 0), err);
  Chk('L2_batch_dup_atomic', Qi(E, 'SELECT COUNT(*) FROM li') = 1000,
    'cnt=' + IntToStr(Qi(E, 'SELECT COUNT(*) FROM li')));

  { L3: mevcut satirla duplicate PK }
  ok := ExpectErr(E, 'INSERT INTO li (id, g, val, txt) VALUES (500,1,1,''x'')', err);
  Chk('L3_existing_dup_error', ok and (Pos('duplicate', LowerCase(err)) > 0), err);

  { L4: CHECK ihlali }
  Run(E, 'CREATE TABLE lc (id INTEGER PRIMARY KEY, v INTEGER CHECK (v >= 0))');
  Run(E, 'INSERT INTO lc (id, v) VALUES (1, 5),(2, 6)');
  ok := ExpectErr(E, 'INSERT INTO lc (id, v) VALUES (3, 7),(4, -1)', err);
  Chk('L4_check_error', ok and (Qi(E, 'SELECT COUNT(*) FROM lc') = 2), err);

  { L5: UNIQUE ihlali }
  Run(E, 'CREATE TABLE lu (id INTEGER PRIMARY KEY, u INTEGER UNIQUE)');
  Run(E, 'INSERT INTO lu (id, u) VALUES (1, 10),(2, 20)');
  ok := ExpectErr(E, 'INSERT INTO lu (id, u) VALUES (3, 30),(4, 10)', err);
  Chk('L5_unique_error', ok and (Qi(E, 'SELECT COUNT(*) FROM lu') = 2), err);

  { L6: FK ihlali }
  Run(E, 'CREATE TABLE lp (id INTEGER PRIMARY KEY)');
  Run(E, 'INSERT INTO lp (id) VALUES (1),(2)');
  Run(E, 'CREATE TABLE lr (id INTEGER PRIMARY KEY, pid INTEGER REFERENCES lp(id))');
  Run(E, 'INSERT INTO lr (id, pid) VALUES (1, 1),(2, 2)');
  ok := ExpectErr(E, 'INSERT INTO lr (id, pid) VALUES (3, 1),(4, 99)', err);
  Chk('L6_fk_error', ok and (Qi(E, 'SELECT COUNT(*) FROM lr') = 2), err);

  { L7: ikincil indeksli tabloda bulk INSERT (1000) -> indeks sayimi = heap }
  Run(E, 'CREATE TABLE lx (id INTEGER PRIMARY KEY, g INTEGER, val INTEGER, txt TEXT)');
  Run(E, 'CREATE INDEX lx_g ON lx(g)');
  Run(E, 'CREATE INDEX lx_v ON lx(val)');
  Run(E, Batch('lx', 0, 1000));
  Chk('L7_idx_heap_eq',
    Qi(E, 'SELECT COUNT(*) FROM lx') = 1000,
    'heap=' + IntToStr(Qi(E, 'SELECT COUNT(*) FROM lx')));
  Chk('L7_idx_scan_eq',
    Qi(E, 'SELECT COUNT(*) FROM lx WHERE g = 3') = 100,
    'g3=' + IntToStr(Qi(E, 'SELECT COUNT(*) FROM lx WHERE g = 3')));

  { L8: kapat/ac kalicilik }
  CloseEnv(E);
  OpenEnv(GDir, E);
  Chk('L8_reopen_rows', Qi(E, 'SELECT COUNT(*) FROM li') = 1000,
    'cnt=' + IntToStr(Qi(E, 'SELECT COUNT(*) FROM li')));
  Chk('L8_reopen_idx', Qi(E, 'SELECT COUNT(*) FROM lx WHERE g = 7') = 100,
    'g7=' + IntToStr(Qi(E, 'SELECT COUNT(*) FROM lx WHERE g = 7')));

  { L9: NULL tasiyan tablo genel yola duser, dogru sonuc }
  Run(E, 'CREATE TABLE ln (id INTEGER PRIMARY KEY, v TEXT)');
  Run(E, 'INSERT INTO ln (id, v) VALUES (1, ''a''),(2, NULL)');
  Chk('L9_null_rows', Qi(E, 'SELECT COUNT(*) FROM ln') = 2, '');
  Chk('L9_null_isnull', Qi(E, 'SELECT COUNT(*) FROM ln WHERE v IS NULL') = 1, '');
  Run(E, 'INSERT INTO ln (id, v) VALUES (3, ''c''),(4, NULL)');
  Chk('L9_null_after', Qi(E, 'SELECT COUNT(*) FROM ln') = 4, '');

  CloseEnv(E);
  WriteLn('SONUC: ', GPass, ' PASS, ', GFail, ' FAIL');
  if GFail > 0 then Halt(1);
end.
