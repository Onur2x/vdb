program sql_features;
{ v3.37 KALICI REGRESYON KAPISI - SKILL3 §9.1/§10.1 "eksik ozellik kapilari".
  Bu dosya, parser+executor'da UYGULANMIS ama hicbir kapida denenmemis SQL
  ozelliklerini gercek sonuclarla olcer. Amac "kod var" demek degil: her
  ozellik icin beklenen satir/kume karsilastirilir. Ozellik kirilirsa kapi
  kirmizi olur; boylece "uygulandi ama test edilmedi" listesi kuculur. }
{$mode delphi}{$H+}
uses
  {$IFDEF UNIX}cthreads,{$ENDIF}
  SysUtils, Classes, VDbFactory, VDbBackendApi, VDbBackendV3, VDbTable,
  VDbSql, VDbErr;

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
  if FindFirst(d2 + '*', faAnyFile, sr) = 0 then
  begin
    repeat
      if (sr.Name <> '.') and (sr.Name <> '..') then
        SysUtils.DeleteFile(d2 + sr.Name);
    until FindNext(sr) <> 0;
    FindClose(sr);
  end;
end;

function CellQ(Aq: TVSql; const ASql: string): string;
var
  r: TSqlResult;
begin
  Result := '<yok>';
  r := Aq.Exec(ASql);
  if (Length(r.Rows) > 0) and (Length(r.Rows[0]) > 0) then
    Result := Trim(r.Rows[0][0]);
end;

function IntQ(Aq: TVSql; const ASql: string): Int64;
var
  s: string;
begin
  s := CellQ(Aq, ASql);
  if not TryStrToInt64(s, Result) then Result := -1;
end;

{ Bir SQL cumlesini calistirir; hata olursa adini ve mesajini yazar. }
function TryExec(Aq: TVSql; const ASql: string; out AErr: string): Boolean;
begin
  AErr := '';
  try
    Aq.Exec(ASql);
    Result := True;
  except
    on E: Exception do
    begin
      AErr := E.ClassName + ': ' + E.Message;
      Result := False;
    end;
  end;
end;

var
  Be: TVdbBackendV3;
  Tb: TVTableDb;
  Sq: TVSql;
  err: string;

procedure OpenFresh(const AName: string);
begin
  GDir := GetTempDir + 'vdb_sf_' + AName + '_' + IntToStr(GetProcessID);
  Wipe(GDir);
  GDb := IncludeTrailingPathDelimiter(GDir) + 'sf.odb';
  Be := TVdbBackendV3.Create(GDb);
  Tb := TVTableDb.CreateBackend(Be);
  Tb.Open(GDir);
  Sq := TVSql.Create(Tb);
end;

procedure CloseAll;
begin
  FreeAndNil(Sq);
  FreeAndNil(Tb);
  Be := nil;
end;

{ 1-2: SAVEPOINT / ROLLBACK TO / RELEASE SAVEPOINT - kismi geri alma. }
procedure CaseSavepoint;
var
  ok: Boolean;
begin
  OpenFresh('sp');
  ok := TryExec(Sq, 'CREATE TABLE t (id INTEGER PRIMARY KEY, v TEXT)', err);
  Chk('SF1 tablo olustu', ok, err);
  Sq.Exec('BEGIN');
  Sq.Exec('INSERT INTO t (id, v) VALUES (1, ''a'')');
  ok := TryExec(Sq, 'SAVEPOINT sp1', err);
  Chk('SF1 SAVEPOINT kabul edildi', ok, err);
  Sq.Exec('INSERT INTO t (id, v) VALUES (2, ''b'')');
  ok := TryExec(Sq, 'ROLLBACK TO SAVEPOINT sp1', err);
  Chk('SF1 ROLLBACK TO SAVEPOINT kabul edildi', ok, err);
  Sq.Exec('COMMIT');
  Chk('SF1 savepoint sonrasi yalniz onceki satir kalir',
    IntQ(Sq, 'SELECT COUNT(*) FROM t') = 1,
    'satir=' + IntToStr(IntQ(Sq, 'SELECT COUNT(*) FROM t')));
  Chk('SF1 savepoint sonrasi id=1 duruyor',
    CellQ(Sq, 'SELECT v FROM t WHERE id = 1') = 'a');
  Chk('SF1 savepoint sonrasi id=2 geri alindi',
    IntQ(Sq, 'SELECT COUNT(*) FROM t WHERE id = 2') = 0);

  Sq.Exec('BEGIN');
  Sq.Exec('INSERT INTO t (id, v) VALUES (3, ''c'')');
  ok := TryExec(Sq, 'SAVEPOINT sp2', err);
  Chk('SF2 ikinci SAVEPOINT kabul edildi', ok, err);
  Sq.Exec('INSERT INTO t (id, v) VALUES (4, ''d'')');
  ok := TryExec(Sq, 'RELEASE SAVEPOINT sp2', err);
  Chk('SF2 RELEASE SAVEPOINT kabul edildi', ok, err);
  Sq.Exec('COMMIT');
  Chk('SF2 RELEASE sonrasi iki satir da kalir',
    IntQ(Sq, 'SELECT COUNT(*) FROM t WHERE id IN (3, 4)') = 2,
    'satir=' + IntToStr(IntQ(Sq, 'SELECT COUNT(*) FROM t WHERE id IN (3, 4)')));
  CloseAll;
end;

{ 3: ON CONFLICT / UPSERT - cift anahtar veri butunlugu. }
procedure CaseUpsert;
var
  ok: Boolean;
begin
  OpenFresh('up');
  Sq.Exec('CREATE TABLE u (id INTEGER PRIMARY KEY, v TEXT)');
  Sq.Exec('INSERT INTO u (id, v) VALUES (1, ''ilk'')');
  ok := TryExec(Sq,
    'INSERT INTO u (id, v) VALUES (1, ''ikinci'') ON CONFLICT DO NOTHING', err);
  Chk('SF3 ON CONFLICT DO NOTHING kabul edildi', ok, err);
  Chk('SF3 DO NOTHING eski degeri korur',
    CellQ(Sq, 'SELECT v FROM u WHERE id = 1') = 'ilk',
    'v=' + CellQ(Sq, 'SELECT v FROM u WHERE id = 1'));
  Chk('SF3 DO NOTHING satir sayisini artirmaz', IntQ(Sq, 'SELECT COUNT(*) FROM u') = 1);

  ok := TryExec(Sq,
    'INSERT INTO u (id, v) VALUES (1, ''guncel'') ' +
    'ON CONFLICT (id) DO UPDATE SET v = ''guncel''', err);
  Chk('SF3 ON CONFLICT DO UPDATE kabul edildi', ok, err);
  Chk('SF3 DO UPDATE degeri gunceller',
    CellQ(Sq, 'SELECT v FROM u WHERE id = 1') = 'guncel',
    'v=' + CellQ(Sq, 'SELECT v FROM u WHERE id = 1'));
  Chk('SF3 DO UPDATE satir sayisini artirmaz', IntQ(Sq, 'SELECT COUNT(*) FROM u') = 1);
  CloseAll;
end;

{ 4-6: VACUUM / REINDEX / ANALYZE - bakim komutlari veriyi bozmamali. }
procedure CaseMaintenance;
var
  i, ok: Integer;
begin
  OpenFresh('mt');
  Sq.Exec('CREATE TABLE m (id INTEGER PRIMARY KEY, v TEXT)');
  for i := 1 to 60 do
    Sq.Exec('INSERT INTO m (id, v) VALUES (' + IntToStr(i) + ', ''v' + IntToStr(i) + ''')');
  Sq.Exec('CREATE INDEX ix_m_v ON m (v)');
  for i := 1 to 40 do
    Sq.Exec('DELETE FROM m WHERE id = ' + IntToStr(i));
  ok := IntQ(Sq, 'SELECT COUNT(*) FROM m');
  Chk('SF4 VACUUM oncesi 20 satir', ok = 20, 'satir=' + IntToStr(ok));

  Chk('SF4 VACUUM calisti', TryExec(Sq, 'VACUUM', err), err);
  ok := IntQ(Sq, 'SELECT COUNT(*) FROM m');
  Chk('SF4 VACUUM sonrasi satir sayisi korunur', ok = 20,
    'satir=' + IntToStr(ok));
  Chk('SF4 VACUUM sonrasi indeksli arama dogru',
    CellQ(Sq, 'SELECT id FROM m WHERE v = ''v50''') = '50',
    'id=' + CellQ(Sq, 'SELECT id FROM m WHERE v = ''v50'''));

  Chk('SF5 REINDEX calisti', TryExec(Sq, 'REINDEX', err), err);
  Chk('SF5 REINDEX sonrasi indeksli arama dogru',
    CellQ(Sq, 'SELECT id FROM m WHERE v = ''v55''') = '55',
    'id=' + CellQ(Sq, 'SELECT id FROM m WHERE v = ''v55'''));

  { ANALYZE tablo adi ister (`ANALYZE [TABLE] <tablo>`); sozdizimi
    parser'da boyle tanimli. Once sozdizimi hatasini, sonra dogru bicimi
    olcelim ki kapi davranisi belgelesin. }
  Chk('SF6 ANALYZE tablosuz reddedildi (kontrollu hata)',
    not TryExec(Sq, 'ANALYZE', err));
  Chk('SF6 ANALYZE calisti', TryExec(Sq, 'ANALYZE m', err), err);
  ok := IntQ(Sq, 'SELECT COUNT(*) FROM m');
  Chk('SF6 ANALYZE sonrasi satir sayisi korunur', ok = 20,
    'satir=' + IntToStr(ok));
  CloseAll;
end;

{ 7-8: WITH (CTE) ve WINDOW - sorgu anlambilimi. }
procedure CaseQueryFeatures;
var
  r: TSqlResult;
  ok: Boolean;
begin
  OpenFresh('qf');
  Sq.Exec('CREATE TABLE q (id INTEGER PRIMARY KEY, v TEXT)');
  Sq.Exec('INSERT INTO q (id, v) VALUES (1, ''a'')');
  Sq.Exec('INSERT INTO q (id, v) VALUES (2, ''a'')');
  Sq.Exec('INSERT INTO q (id, v) VALUES (3, ''b'')');

  ok := TryExec(Sq,
    'WITH x AS (SELECT id FROM q WHERE v = ''a'') SELECT COUNT(*) FROM x', err);
  Chk('SF7 WITH (CTE) calisti', ok, err);
  if ok then
    Chk('SF7 CTE sonucu dogru',
      CellQ(Sq, 'WITH x AS (SELECT id FROM q WHERE v = ''a'') ' +
        'SELECT COUNT(*) FROM x') = '2');

  ok := TryExec(Sq,
    'SELECT id, ROW_NUMBER() OVER (ORDER BY id) AS rn FROM q ORDER BY id', err);
  Chk('SF8 WINDOW/OVER calisti', ok, err);
  if ok then
  begin
    r := Sq.Exec('SELECT id, ROW_NUMBER() OVER (ORDER BY id) AS rn FROM q ORDER BY id');
    Chk('SF8 WINDOW satir sayisi 3', Length(r.Rows) = 3,
      'satir=' + IntToStr(Length(r.Rows)));
    if Length(r.Rows) = 3 then
      Chk('SF8 WINDOW rn 1..3',
        (Trim(r.Rows[0][1]) = '1') and (Trim(r.Rows[1][1]) = '2') and
        (Trim(r.Rows[2][1]) = '3'),
        Trim(r.Rows[0][1]) + ',' + Trim(r.Rows[1][1]) + ',' + Trim(r.Rows[2][1]));
  end;
  CloseAll;
end;

{ 9: ALTER TABLE RENAME - sema degisikligi veriyi bozmamali. }
procedure CaseAlterTable;
var
  ok: Boolean;
begin
  OpenFresh('at');
  Sq.Exec('CREATE TABLE a (id INTEGER PRIMARY KEY, v TEXT)');
  Sq.Exec('INSERT INTO a (id, v) VALUES (1, ''x'')');
  ok := TryExec(Sq, 'ALTER TABLE a RENAME TO a2', err);
  Chk('SF9 ALTER TABLE RENAME calisti', ok, err);
  if ok then
  begin
    Chk('SF9 yeniden adlandirilan tabloda satir duruyor',
      IntQ(Sq, 'SELECT COUNT(*) FROM a2') = 1,
      'satir=' + IntToStr(IntQ(Sq, 'SELECT COUNT(*) FROM a2')));
    Chk('SF9 eski ad artik yok',
      not TryExec(Sq, 'SELECT COUNT(*) FROM a', err));
  end;
  CloseAll;
end;

{ 10: R-63 EXPLAIN FORMAT JSON - tek satir JSON plan. }
procedure CaseExplainJson;
var
  r, rp: TSqlResult;
  ok: Boolean;
  j, plainFirst: string;
begin
  OpenFresh('ej');
  Sq.Exec('CREATE TABLE q (id INTEGER PRIMARY KEY, v TEXT)');
  Sq.Exec('INSERT INTO q (id, v) VALUES (1, ''a'')');
  Sq.Exec('INSERT INTO q (id, v) VALUES (2, ''a'')');
  Sq.Exec('INSERT INTO q (id, v) VALUES (3, ''b'')');

  ok := TryExec(Sq,
    'EXPLAIN FORMAT JSON SELECT id FROM q WHERE v = ''a'' ORDER BY id', err);
  Chk('SF10 EXPLAIN FORMAT JSON calisti', ok, err);
  if not ok then
  begin
    CloseAll;
    Exit;
  end;
  r := Sq.Exec('EXPLAIN FORMAT JSON SELECT id FROM q WHERE v = ''a'' ORDER BY id');
  Chk('SF10 JSON tek satir tek hucre',
    (Length(r.Rows) = 1) and (Length(r.Rows[0]) = 1),
    Format('satir=%d hucre=%d', [Length(r.Rows),
      Length(r.Rows[0])]));
  if (Length(r.Rows) <> 1) or (Length(r.Rows[0]) <> 1) then
  begin
    CloseAll;
    Exit;
  end;
  j := Trim(r.Rows[0][0]);
  Chk('SF10 alan adi QUERY PLAN', Trim(r.Fields[0]) = 'QUERY PLAN',
    r.Fields[0]);
  Chk('SF10 JSON onek dogru',
    Pos('{"format":"vdb-explain-1","analyze":false', j) = 1,
    Copy(j, 1, 60));
  Chk('SF10 JSON ANALYZE kapali -> actual_rows null',
    Pos('"actual_rows":null', j) > 0);
  Chk('SF10 JSON ANALYZE kapali -> execution_ms null',
    Pos('"execution_ms":null', j) > 0);

  { Plan satirlari VERBATIM: duz metin EXPLAIN'in ilk satiri JSON plan
    dizisinde aynen bulunmali (uydurma dugum agaci/cost yok). }
  rp := Sq.Exec('EXPLAIN SELECT id FROM q WHERE v = ''a'' ORDER BY id');
  plainFirst := Trim(rp.Rows[0][0]);
  Chk('SF10 plan satirlari verbatim',
    (Length(plainFirst) > 0) and
    (Pos('"' + plainFirst + '"', j) > 0),
    plainFirst);

  ok := TryExec(Sq,
    'EXPLAIN ANALYZE FORMAT JSON SELECT COUNT(*) FROM q', err);
  Chk('SF10 EXPLAIN ANALYZE FORMAT JSON calisti', ok, err);
  if ok then
  begin
    r := Sq.Exec('EXPLAIN ANALYZE FORMAT JSON SELECT COUNT(*) FROM q');
    j := Trim(r.Rows[0][0]);
    Chk('SF10 JSON analyze:true', Pos('"analyze":true', j) > 0, Copy(j, 1, 60));
    Chk('SF10 ANALYZE actual_rows dolu (null degil)',
      (Pos('"actual_rows":null', j) = 0) and (Pos('"actual_rows":', j) > 0));
    Chk('SF10 ANALYZE execution_ms dolu (null degil)',
      (Pos('"execution_ms":null', j) = 0) and (Pos('"execution_ms":', j) > 0));
  end;

  { SK15-14: XML artik DESTEKLENIR (eski davranis kontrollu hata idi).
    Zarf gecerli olmali; desteklenmeyen bicim yine acikca reddedilir. }
  ok := TryExec(Sq, 'EXPLAIN FORMAT XML SELECT id FROM q', err);
  Chk('SF10 EXPLAIN FORMAT XML kabul edilir', ok, err);
  if ok then
    Chk('SF10 XML zarf gecerli',
      Pos('<?xml', Trim(Sq.Exec('EXPLAIN FORMAT XML SELECT id FROM q').Rows[0][0])) = 1,
      '');
  Chk('SF10 EXPLAIN FORMAT CSV kontrollu hata',
    not TryExec(Sq, 'EXPLAIN FORMAT CSV SELECT id FROM q', err),
    err);
  Chk('SF10 duz EXPLAIN hala metin (JSON degil)',
    Pos('{', Trim(Sq.Exec('EXPLAIN SELECT id FROM q').Rows[0][0])) <> 1);
  CloseAll;
end;

{ 11: R-64 SHOW WAL / SHOW PAGE / SHOW HOTSPOTS - salt okunur teshis. }
procedure CaseShowDiagnostics;
var
  r: TSqlResult;
  i: Integer;
  walOK, pageOK, hotOK, leak: Boolean;
  walRows, pageRows, hotRows: Integer;

  function Show(const ASql: string): TSqlResult;
  begin
    Result := Sq.Exec(ASql);
  end;

  function Val(const AR: TSqlResult; const AMetric: string): string;
  var
    k: Integer;
  begin
    Result := '<yok>';
    for k := 0 to High(AR.Rows) do
      if AR.Rows[k][0] = AMetric then
        Result := AR.Rows[k][1];
  end;

  function IsNum(const S: string): Boolean;
  var
    d: Double;
  begin
    Result := TryStrToFloat(S, d);
  end;

begin
  OpenFresh('diag');
  Sq.Exec('CREATE TABLE h (id INTEGER PRIMARY KEY, v TEXT)');
  { WAL yolu da kapsansin: degisim gunlugu bu testte ACIKCA acilir
    (varsayilan opt-in kapalidir). }
  Be.EnableChangeLog(False);
  Sq.Exec('INSERT INTO h (id, v) VALUES (1, ''x'')');
  Sq.Exec('INSERT INTO h (id, v) VALUES (2, ''y'')');

  { SHOW WAL }
  r := Show('SHOW WAL');
  walRows := Length(r.Rows);
  Chk('SF11 SHOW WAL alanlari', (Length(r.Fields) = 2) and
    (r.Fields[0] = 'metric') and (r.Fields[1] = 'value'),
    Format('alan=%d', [Length(r.Fields)]));
  Chk('SF11 SHOW WAL supported', Val(r, 'supported') = 'True',
    Val(r, 'supported'));
  Chk('SF11 SHOW WAL satir var', walRows >= 6,
    Format('satir=%d', [walRows]));
  Chk('SF11 SHOW WAL status alani', Val(r, 'status') <> '<yok>',
    Val(r, 'status'));
  Chk('SF11 SHOW WAL seq araligi sayisal',
    IsNum(Val(r, 'min_seq')) and IsNum(Val(r, 'max_seq')),
    Val(r, 'min_seq') + '..' + Val(r, 'max_seq'));
  walOK := (Pos('.odb', Val(r, 'status')) = 0) and
    (Pos(':\', Val(r, 'status')) = 0) and
    (Pos('/d/', Val(r, 'status')) = 0);
  Chk('SF11 SHOW WAL durumda dosya yolu yok', walOK, Val(r, 'status'));

  { SHOW PAGE }
  r := Show('SHOW PAGE');
  pageRows := Length(r.Rows);
  Chk('SF11 SHOW PAGE satir var', pageRows >= 5,
    Format('satir=%d', [pageRows]));
  Chk('SF11 SHOW PAGE data_file_bytes sayisal',
    IsNum(Val(r, 'data_file_bytes')), Val(r, 'data_file_bytes'));
  Chk('SF11 SHOW PAGE dead_bytes sayisal',
    IsNum(Val(r, 'dead_bytes')), Val(r, 'dead_bytes'));
  Chk('SF11 SHOW PAGE cache_supported alani',
    Val(r, 'cache_supported') <> '<yok>', Val(r, 'cache_supported'));

  { SHOW HOTSPOTS }
  r := Show('SHOW HOTSPOTS');
  hotRows := Length(r.Rows);
  Chk('SF11 SHOW HOTSPOTS alanlari', (Length(r.Fields) = 3) and
    (r.Fields[0] = 'metric') and (r.Fields[1] = 'value') and
    (r.Fields[2] = 'note'), Format('alan=%d', [Length(r.Fields)]));
  Chk('SF11 SHOW HOTSPOTS satir var', hotRows >= 3,
    Format('satir=%d', [hotRows]));
  hotOK := True;
  for i := 0 to High(r.Rows) do
    if Trim(r.Rows[i][2]) = '' then hotOK := False;
  Chk('SF11 SHOW HOTSPOTS note dolu', hotOK);

  { Sizinti taramasi: uc yuzeyin HICBIR hucresinde dosya yolu yok. }
  leak := False;
  r := Show('SHOW WAL');
  for i := 0 to High(r.Rows) do
    if (Pos('.odb', r.Rows[i][1]) > 0) or (Pos(':\', r.Rows[i][1]) > 0) then
      leak := True;
  r := Show('SHOW PAGE');
  for i := 0 to High(r.Rows) do
    if (Pos('.odb', r.Rows[i][1]) > 0) or (Pos(':\', r.Rows[i][1]) > 0) then
      leak := True;
  r := Show('SHOW HOTSPOTS');
  for i := 0 to High(r.Rows) do
    if (Pos('.odb', r.Rows[i][1]) > 0) or (Pos(':\', r.Rows[i][1]) > 0) then
      leak := True;
  Chk('SF11 hicbir yuzeyde dosya yolu yok', not leak);

  Chk('SF11 bilinmeyen SHOW kontrollu hata',
    not TryExec(Sq, 'SHOW FOO', err), err);
  CloseAll;
end;

procedure CaseShowHealth;
var
  r1, r2: TSqlResult;
  i, n1, n2: Integer;
  filled: Boolean;

  function Val(const AR: TSqlResult; const AMetric: string): string;
  var
    k: Integer;
  begin
    Result := '<yok>';
    for k := 0 to High(AR.Rows) do
      if AR.Rows[k][0] = AMetric then
        Result := AR.Rows[k][1];
  end;

  function IsNum(const S: string): Boolean;
  var
    d: Double;
  begin
    Result := TryStrToFloat(S, d);
  end;

  function HasLeak(const AR: TSqlResult): Boolean;
  var
    k, c: Integer;
  begin
    Result := False;
    for k := 0 to High(AR.Rows) do
      for c := 0 to High(AR.Rows[k]) do
        if (Pos('.odb', AR.Rows[k][c]) > 0) or
           (Pos(':\', AR.Rows[k][c]) > 0) then
          Result := True;
  end;

begin
  OpenFresh('hlth');
  Sq.Exec('CREATE TABLE hh (id INTEGER PRIMARY KEY, v TEXT)');
  Be.EnableChangeLog(False);
  Sq.Exec('INSERT INTO hh (id, v) VALUES (1, ''x'')');
  Sq.Exec('INSERT INTO hh (id, v) VALUES (2, ''y'')');

  { SHOW HEALTH }
  r1 := Sq.Exec('SHOW HEALTH');
  Chk('SF12 SHOW HEALTH alanlari', (Length(r1.Fields) = 3) and
    (r1.Fields[0] = 'metric') and (r1.Fields[1] = 'value') and
    (r1.Fields[2] = 'note'),
    Format('alan=%d', [Length(r1.Fields)]));
  Chk('SF12 SHOW HEALTH satir var', Length(r1.Rows) >= 8,
    Format('satir=%d', [Length(r1.Rows)]));
  Chk('SF12 SHOW HEALTH repl_state var',
    Val(r1, 'repl_state') <> '<yok>', Val(r1, 'repl_state'));
  Chk('SF12 SHOW HEALTH data_file_bytes sayisal',
    IsNum(Val(r1, 'data_file_bytes')), Val(r1, 'data_file_bytes'));
  Chk('SF12 SHOW HEALTH wal_supported var',
    Val(r1, 'wal_supported') <> '<yok>', Val(r1, 'wal_supported'));
  { R-68: boolean bicimi TUM tani yuzeylerinde ayni olmali: True/False.
    (HEAD'de SHOW HEALTH kucuk harf true/false donuyordu -> kirmizi.) }
  Chk('SF12 SHOW HEALTH boolean bicimi True/False',
    ((Val(r1, 'wal_supported') = 'True') or
     (Val(r1, 'wal_supported') = 'False')) and
    ((Val(r1, 'cache_supported') = 'True') or
     (Val(r1, 'cache_supported') = 'False')),
    Val(r1, 'wal_supported') + '/' + Val(r1, 'cache_supported'));
  Chk('SF12 SHOW HEALTH yolda dosya yolu yok', not HasLeak(r1));

  { ADVISE: salt okunur; ikinci kosu ayni sayida satir vermeli. }
  r1 := Sq.Exec('ADVISE');
  r2 := Sq.Exec('ADVISE');
  n1 := Length(r1.Rows);
  n2 := Length(r2.Rows);
  Chk('SF12 ADVISE alanlari', (Length(r1.Fields) = 3) and
    (r1.Fields[0] = 'topic') and (r1.Fields[1] = 'finding') and
    (r1.Fields[2] = 'suggestion'),
    Format('alan=%d', [Length(r1.Fields)]));
  Chk('SF12 ADVISE satir var', n1 >= 1, Format('satir=%d', [n1]));
  filled := n1 >= 1;
  for i := 0 to High(r1.Rows) do
    if (Trim(r1.Rows[i][0]) = '') or (Trim(r1.Rows[i][1]) = '') or
       (Trim(r1.Rows[i][2]) = '') then
      filled := False;
  Chk('SF12 ADVISE alanlar dolu', filled);
  Chk('SF12 ADVISE salt okunur (ayni sonuc)', n1 = n2,
    Format('birinci=%d ikinci=%d', [n1, n2]));
  Chk('SF12 ADVISE yolda dosya yolu yok', not HasLeak(r1) and not HasLeak(r2));
  CloseAll;
end;

{ SF13 (R-06): SHOW LOCKS - salt-okunur kilit teshisi. Gercek sayilar
  IVdbDiagHost'tan gelir; uydurma kilit tablosu yoktur. }
procedure CaseShowLocks;
var
  r: TSqlResult;
  i: Integer;
  depthOK, filled, leak: Boolean;

  function Val(const AR: TSqlResult; const AMetric: string): string;
  var
    k: Integer;
  begin
    Result := '<yok>';
    for k := 0 to High(AR.Rows) do
      if AR.Rows[k][0] = AMetric then
        Result := AR.Rows[k][1];
  end;

  function IsInt(const S: string): Boolean;
  var
    v: Integer;
  begin
    Result := TryStrToInt(S, v);
  end;

begin
  OpenFresh('locks');
  Sq.Exec('CREATE TABLE lk (id INTEGER PRIMARY KEY, v TEXT)');
  Sq.Exec('INSERT INTO lk (id, v) VALUES (1, ''z'')');

  r := Sq.Exec('SHOW LOCKS');
  Chk('SF13 SHOW LOCKS alanlari', (Length(r.Fields) = 3) and
    (r.Fields[0] = 'metric') and (r.Fields[1] = 'value') and
    (r.Fields[2] = 'note'), Format('alan=%d', [Length(r.Fields)]));
  Chk('SF13 SHOW LOCKS satir var', Length(r.Rows) >= 5,
    Format('satir=%d', [Length(r.Rows)]));
  Chk('SF13 SHOW LOCKS destekleniyor', Val(r, 'supported') = 'True',
    Val(r, 'supported'));
  depthOK := IsInt(Val(r, 'lock_depth')) and IsInt(Val(r, 'lock_max_depth')) and
    IsInt(Val(r, 'maintenance_lock_ms'));
  Chk('SF13 SHOW LOCKS sayisal alanlar', depthOK,
    Val(r, 'lock_depth') + '/' + Val(r, 'lock_max_depth') + '/' +
    Val(r, 'maintenance_lock_ms'));
  Chk('SF13 SHOW LOCKS islem disi depth=0', Val(r, 'lock_depth') = '0',
    Val(r, 'lock_depth'));
  filled := True;
  for i := 0 to High(r.Rows) do
    if (Trim(r.Rows[i][0]) = '') or (Trim(r.Rows[i][2]) = '') then
      filled := False;
  Chk('SF13 SHOW LOCKS alanlar dolu', filled);
  leak := False;
  for i := 0 to High(r.Rows) do
    if (Pos('.odb', r.Rows[i][1]) > 0) or (Pos(':\', r.Rows[i][1]) > 0) or
       (Pos('.odb', r.Rows[i][2]) > 0) or (Pos(':\', r.Rows[i][2]) > 0) then
      leak := True;
  Chk('SF13 SHOW LOCKS yolda dosya yolu yok', not leak);
  Chk('SF13 bilinmeyen SHOW hala kontrollu hata',
    not TryExec(Sq, 'SHOW NOPE', err), err);
  CloseAll;
end;

{ SF14 (BUG-A/BUG-B): ANALYZE istatistik paketi.
  - avg_row_len TUM kolonlari kapsamali (yalniz kolon 0 degil).
  - min/max degeri '|', ';', ':' veya ',' icerse de TBLSTATS paketi
    bozulmamali; SHOW STATS TABLE degeri aynen dondurmeli. }
procedure CaseAnalyzeStats;
var
  r: TSqlResult;
  i, vRow, avg: Integer;
begin
  OpenFresh('anlstats');

  { BUG-A: kolon 0 kisa (1), digerleri uzun (10 + 100). Tek satir, yani
    avg_row_len = tum kolon uzunluklarinin toplami olmali. Eski kod yalniz
    kolon 0'i sayip 1 veriyordu. }
  Sq.Exec('CREATE TABLE wide (a TEXT, b TEXT, c TEXT)');
  Sq.Exec('INSERT INTO wide (a, b, c) VALUES (''x'', ''' +
    StringOfChar('y', 10) + ''', ''' + StringOfChar('z', 100) + ''')');
  Chk('SF14 ANALYZE wide calisti', TryExec(Sq, 'ANALYZE wide', err), err);
  r := Sq.Exec('SHOW STATS TABLE wide');
  avg := StrToIntDef(r.Rows[0][2], -1);
  Chk('SF14 avg_row_len tum kolonlari kapsar', avg >= 50,
    'avg=' + IntToStr(avg));

  { BUG-B: min/max icinde tum ayraclar. Paket bozulursa distinct/min/max
    kayar; eski kodda distinct 0, min/max bos donuyordu. }
  Sq.Exec('CREATE TABLE inj (id INTEGER PRIMARY KEY, v TEXT)');
  Sq.Exec('INSERT INTO inj (id, v) VALUES (1, ''a|b;c:d,e'')');
  Chk('SF14 ANALYZE inj calisti', TryExec(Sq, 'ANALYZE inj', err), err);
  r := Sq.Exec('SHOW STATS TABLE inj');
  Chk('SF14 SHOW STATS TABLE 8 alan', Length(r.Fields) = 8,
    'alan=' + IntToStr(Length(r.Fields)));
  Chk('SF14 SHOW STATS TABLE satir sayisi', Length(r.Rows) >= 3,
    'satir=' + IntToStr(Length(r.Rows)));
  vRow := -1;
  for i := 0 to High(r.Rows) do
    if r.Rows[i][0] = 'v' then vRow := i;
  Chk('SF14 SHOW STATS TABLE v kolonu var', vRow >= 0,
    'vRow=' + IntToStr(vRow));
  if vRow >= 0 then
  begin
    Chk('SF14 min ayrac bozulmaz', r.Rows[vRow][6] = 'a|b;c:d,e',
      'min=' + r.Rows[vRow][6]);
    Chk('SF14 max ayrac bozulmaz', r.Rows[vRow][7] = 'a|b;c:d,e',
      'max=' + r.Rows[vRow][7]);
    Chk('SF14 distinct bozulmaz', r.Rows[vRow][4] = '1',
      'distinct=' + r.Rows[vRow][4]);
    Chk('SF14 nulls bozulmaz', r.Rows[vRow][5] = '0',
      'nulls=' + r.Rows[vRow][5]);
  end;
  CloseAll;
end;

{ SF15 (SKILL15): MATERIALIZED VIEW yasam dongusu + CONCURRENTLY fail-closed.
  Kanit zinciri: CREATE -> SELECT -> REFRESH -> kalicilik (yeniden acilis) -> DROP.
  SKILL15 denetimi: `CONCURRENTLY` ayristiriliyor ama eszamanli yenileme YOK
  (bloklayan reset). Bu yuzden komut sessizce farkli davranmak yerine
  fail-closed REDDEDILMELI; test bunu negatif kontrol olarak kilitler. }
procedure CaseMaterializedView;
var
  n: Int64;
  ok: Boolean;
begin
  OpenFresh('mv');
  Sq.Exec('CREATE TABLE src (id INTEGER PRIMARY KEY, v TEXT)');
  Sq.Exec('INSERT INTO src (id, v) VALUES (1, ''a'')');
  Sq.Exec('INSERT INTO src (id, v) VALUES (2, ''b'')');
  Sq.Exec('INSERT INTO src (id, v) VALUES (3, ''c'')');

  ok := TryExec(Sq, 'CREATE MATERIALIZED VIEW mv AS SELECT id, v FROM src', err);
  Chk('SF15 CREATE MATERIALIZED VIEW', ok, err);
  n := IntQ(Sq, 'SELECT COUNT(*) FROM mv');
  Chk('SF15 ilk materyalizasyon 3 satir', n = 3, 'n=' + IntToStr(n));
  Chk('SF15 MV icerik id=2', CellQ(Sq, 'SELECT v FROM mv WHERE id = 2') = 'b',
    'v=' + CellQ(Sq, 'SELECT v FROM mv WHERE id = 2'));

  { Kaynak degisir; MV eski materyalize degeri KORUMALI. }
  Sq.Exec('INSERT INTO src (id, v) VALUES (4, ''d'')');
  n := IntQ(Sq, 'SELECT COUNT(*) FROM mv');
  Chk('SF15 kaynak degisince MV sabit kalir', n = 3, 'n=' + IntToStr(n));

  ok := TryExec(Sq, 'REFRESH MATERIALIZED VIEW mv', err);
  Chk('SF15 REFRESH MATERIALIZED VIEW', ok, err);
  n := IntQ(Sq, 'SELECT COUNT(*) FROM mv');
  Chk('SF15 REFRESH sonrasi 4 satir', n = 4, 'n=' + IntToStr(n));

  { Negatif kontrol: CONCURRENTLY DESTEKLENMIYOR -> reddedilmeli. }
  ok := TryExec(Sq, 'REFRESH MATERIALIZED VIEW CONCURRENTLY mv', err);
  Chk('SF15 CONCURRENTLY fail-closed reddedilir', not ok,
    'ok=' + BoolToStr(ok, True) + ' err=' + err);
  Chk('SF15 CONCURRENTLY reddi nedeni bildirir', (not ok) and
    (Pos('CONCURRENTLY', err) > 0) and (Pos('desteklenmiyor', err) > 0), err);
  n := IntQ(Sq, 'SELECT COUNT(*) FROM mv');
  Chk('SF15 CONCURRENTLY reddi veriyi bozmaz', n = 4, 'n=' + IntToStr(n));

  { Kalicilik: yeniden acilis sonrasi MV ve satirlari yerinde. }
  CloseAll;
  Be := TVdbBackendV3.Create(GDb);
  Tb := TVTableDb.CreateBackend(Be);
  Tb.Open(GDir);
  Sq := TVSql.Create(Tb);
  n := IntQ(Sq, 'SELECT COUNT(*) FROM mv');
  Chk('SF15 yeniden acilis sonrasi MV 4 satir', n = 4, 'n=' + IntToStr(n));

  { DROP + kalicilik. }
  ok := TryExec(Sq, 'DROP MATERIALIZED VIEW mv', err);
  Chk('SF15 DROP MATERIALIZED VIEW', ok, err);
  ok := TryExec(Sq, 'SELECT COUNT(*) FROM mv', err);
  Chk('SF15 DROP sonrasi MV yok', (not ok) or (IntQ(Sq, 'SELECT COUNT(*) FROM mv') = -1), err);
  CloseAll;
  Be := TVdbBackendV3.Create(GDb);
  Tb := TVTableDb.CreateBackend(Be);
  Tb.Open(GDir);
  Sq := TVSql.Create(Tb);
  ok := TryExec(Sq, 'SELECT COUNT(*) FROM mv', err);
  Chk('SF15 yeniden acilis sonrasi MV hala yok',
    (not ok) or (IntQ(Sq, 'SELECT COUNT(*) FROM mv') = -1), err);
  CloseAll;
end;

begin
  GPass := 0;
  GFail := 0;
  try CaseSavepoint except
    on E: Exception do begin Inc(GFail);
      WriteLn('FAIL SF1 beklenmeyen hata: ', E.ClassName, ': ', E.Message); end;
  end;
  try CaseUpsert except
    on E: Exception do begin Inc(GFail);
      WriteLn('FAIL SF3 beklenmeyen hata: ', E.ClassName, ': ', E.Message); end;
  end;
  try CaseMaintenance except
    on E: Exception do begin Inc(GFail);
      WriteLn('FAIL SF4 beklenmeyen hata: ', E.ClassName, ': ', E.Message); end;
  end;
  try CaseQueryFeatures except
    on E: Exception do begin Inc(GFail);
      WriteLn('FAIL SF7 beklenmeyen hata: ', E.ClassName, ': ', E.Message); end;
  end;
  try CaseAlterTable except
    on E: Exception do begin Inc(GFail);
      WriteLn('FAIL SF9 beklenmeyen hata: ', E.ClassName, ': ', E.Message); end;
  end;
  try CaseExplainJson except
    on E: Exception do begin Inc(GFail);
      WriteLn('FAIL SF10 beklenmeyen hata: ', E.ClassName, ': ', E.Message); end;
  end;
  try CaseShowDiagnostics except
    on E: Exception do begin Inc(GFail);
      WriteLn('FAIL SF11 beklenmeyen hata: ', E.ClassName, ': ', E.Message); end;
  end;
  try CaseShowHealth except
    on E: Exception do begin Inc(GFail);
      WriteLn('FAIL SF12 beklenmeyen hata: ', E.ClassName, ': ', E.Message); end;
  end;
  try CaseShowLocks except
    on E: Exception do begin Inc(GFail);
      WriteLn('FAIL SF13 beklenmeyen hata: ', E.ClassName, ': ', E.Message); end;
  end;
  try CaseAnalyzeStats except
    on E: Exception do begin Inc(GFail);
      WriteLn('FAIL SF14 beklenmeyen hata: ', E.ClassName, ': ', E.Message); end;
  end;
  try CaseMaterializedView except
    on E: Exception do begin Inc(GFail);
      WriteLn('FAIL SF15 beklenmeyen hata: ', E.ClassName, ': ', E.Message); end;
  end;
  WriteLn;
  WriteLn('SONUC: ', GPass, ' PASS, ', GFail, ' FAIL');
  if GFail > 0 then Halt(1);
end.
