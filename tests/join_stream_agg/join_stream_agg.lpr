program join_stream_agg;
{ SKILL22 (P1-D/4) KALICI REGRESYON KAPISI — akisli JOIN + GROUP BY/aggregate.

  OLCULEN HATA (1M satir, build/s9/join_old_red.log):
    SELECT b.grp, COUNT(*) FROM bench b JOIN dim d ON b.grp = d.id
      WHERE d.id < 50 GROUP BY b.grp          6.45 s (eski genel yol)
    SELECT COUNT(*) FROM bench b JOIN dim d ON b.grp = d.id
                                             43.1 s (eski indeks probe)
    TryJoinAgg 1M COUNT join                 39.3 s
  Cunku JOIN birlestirilmis 1M satiri string matrisine yaziyor, ardindan
  ExecGroupBy tekrar WHERE degerlendirip grupluyordu (~5-6 s).

  DUZELTME:
    TryStreamJoin icine akisli aggregate (AggMode): birlesik satirlar
    matrise yazilmaz; grup anahtari TDictionary'de aranir ve
    COUNT/SUM/AVG/MIN/MAX sayaclari satir basina guncellenir. Desteklenmeyen
    sekil (HAVING/DISTINCT/window vb.) eski genel yola duser.
    Ayrica TryJoinAgg yol secimi (Sk10Hash) ve ExecGroupBy GroupMap
    (lineer arama -> sozluk) duzeltildi.

  BU KAPI NEYI OLCER (zamanlama ESIGI YOK; gercek tablo, gercek SQL):
    S0 kurulum
    S1 INNER JOIN + sag tarafta pushdown WHERE + GROUP BY tek kolon
       COUNT/SUM/AVG/MIN/MAX/SUM(sag kolon)
    S2 LEFT JOIN eslesmeyen satirlar, COUNT(sag)/SUM(sag) NULL davranisi
    S3 iki tarafli (pushdown edilemeyen) WHERE akisli aggregate'te uygulanir
    S4 GROUP BY'siz JOIN aggregate tek satir
    S5 cok kolonlu GROUP BY
    S6 HAVING (genel yola dusus) dogru sonuc
    S7 ORDER BY + LIMIT gruplu JOIN sonucu
    S8 bos sonuc aggregate (COUNT 0, SUM NULL)
    S9 NULL birlesim anahtari INNER'da eslesmez, LEFT'te eslesmeyen sayilir
}
{$mode delphi}{$H+}
uses
  {$IFDEF UNIX}cthreads,{$ENDIF}
  SysUtils, Classes
  {$IFDEF WINDOWS}, Windows{$ENDIF}
  , VDbFactory, VDbBackendApi, VDbBackendV3, VDbTable, VDbSql, VDbErr;

var
  GDir: string;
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
  Flush(Output);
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

function GridOf(const r: TSqlResult): string;
var
  i, j: Integer;
  s: string;
begin
  Result := '';
  for i := 0 to High(r.Rows) do
  begin
    s := '';
    for j := 0 to High(r.Rows[i]) do
    begin
      if j > 0 then s := s + ',';
      s := s + r.Rows[i][j];
    end;
    if i > 0 then Result := Result + '|';
    Result := Result + s;
  end;
end;

function Q(E: TEnv; const ASql: string): string;
begin
  Result := GridOf(E.Sq.Exec(ASql));
end;

procedure ChkQ(const AName: string; E: TEnv; const ASql: string;
  const AExpect: string);
var
  got: string;
begin
  got := Q(E, ASql);
  Chk(AName, got = AExpect, 'beklenen=[' + AExpect + '] alinan=[' + got + ']');
end;

var
  E: TEnv;
begin
  GDir := IncludeTrailingPathDelimiter(ExtractFilePath(ParamStr(0)) + 'tmp');
  Wipe(GDir);

  WriteLn('== S0 kurulum');
  OpenEnv(GDir, E);
  Run(E, 'CREATE TABLE b (id INTEGER, k INTEGER, g INTEGER, v INTEGER)');
  Run(E, 'CREATE TABLE d (id INTEGER, k INTEGER, w INTEGER)');
  Run(E, 'INSERT INTO b VALUES (1,1,10,5),(2,1,10,7),(3,1,10,9),' +
         '(4,2,20,3),(5,2,20,6),(6,3,30,4),(7,4,40,8),(8,9,90,2),(9,NULL,50,1)');
  Run(E, 'INSERT INTO d VALUES (1,1,100),(2,1,200),(3,2,50),(4,4,10),(5,5,999)');

  WriteLn('== S1 INNER JOIN + sag WHERE pushdown + GROUP BY');
  ChkQ('S1a COUNT/SUM/AVG/MIN/MAX',
    E,
    'SELECT b.g, COUNT(*), SUM(b.v), AVG(b.v), MIN(b.v), MAX(b.v) ' +
    'FROM b JOIN d ON b.k = d.k WHERE d.id < 3 GROUP BY b.g',
    '10,6,42,7,5,9');
  ChkQ('S1b sag kolon aggregate SUM/COUNT',
    E,
    'SELECT b.g, SUM(d.w), COUNT(d.w) ' +
    'FROM b JOIN d ON b.k = d.k WHERE d.id < 3 GROUP BY b.g',
    '10,900,6');

  WriteLn('== S2 LEFT JOIN eslesmeyen satirlar');
  ChkQ('S2a LEFT COUNT(*) gruplar',
    E,
    'SELECT b.g, COUNT(*) FROM b LEFT JOIN d ON b.k = d.k ' +
    'GROUP BY b.g ORDER BY b.g',
    '10,6|20,2|30,1|40,1|50,1|90,1');
  ChkQ('S2b LEFT COUNT(sag)/SUM(sag) NULL',
    E,
    'SELECT b.g, COUNT(d.id), SUM(d.w) FROM b LEFT JOIN d ON b.k = d.k ' +
    'GROUP BY b.g ORDER BY b.g',
    '10,6,900|20,2,100|30,0,|40,1,10|50,0,|90,0,');

  WriteLn('== S3 iki tarafli WHERE (pushdown edilemez)');
  ChkQ('S3 WHERE akisli aggregate uygulanir',
    E,
    'SELECT b.g, COUNT(*) FROM b JOIN d ON b.k = d.k ' +
    'WHERE b.v + d.w > 205 GROUP BY b.g',
    '10,2');
  ChkQ('S3b WHERE sonrasi bos grup olusmaz',
    E,
    'SELECT b.g, COUNT(*) FROM b JOIN d ON b.k = d.k ' +
    'WHERE b.v + d.w > 100000 GROUP BY b.g',
    '');

  WriteLn('== S4 GROUP BY''siz JOIN aggregate');
  ChkQ('S4 tek satir COUNT/SUM/MIN/MAX',
    E,
    'SELECT COUNT(*), SUM(b.v), MIN(d.w), MAX(d.w) ' +
    'FROM b JOIN d ON b.k = d.k',
    '9,59,10,200');

  WriteLn('== S5 cok kolonlu GROUP BY');
  ChkQ('S5a iki kolon gruplama',
    E,
    'SELECT b.k, d.id, COUNT(*) FROM b JOIN d ON b.k = d.k ' +
    'GROUP BY b.k, d.id ORDER BY b.k, d.id',
    '1,1,3|1,2,3|2,3,2|4,4,1');
  ChkQ('S5b ayni grup tekrar tekrar',
    E,
    'SELECT b.k, d.id, SUM(b.v), MIN(b.v), MAX(b.v) ' +
    'FROM b JOIN d ON b.k = d.k GROUP BY b.k, d.id ORDER BY b.k, d.id',
    '1,1,21,5,9|1,2,21,5,9|2,3,9,3,6|4,4,8,8,8');

  WriteLn('== S6 HAVING');
  ChkQ('S6 HAVING genel yol dogru',
    E,
    'SELECT b.g, COUNT(*) FROM b JOIN d ON b.k = d.k ' +
    'GROUP BY b.g HAVING COUNT(*) > 2',
    '10,6');

  WriteLn('== S7 ORDER BY + LIMIT');
  ChkQ('S7 ORDER BY DESC LIMIT 2',
    E,
    'SELECT b.g, COUNT(*) FROM b JOIN d ON b.k = d.k ' +
    'GROUP BY b.g ORDER BY b.g DESC LIMIT 2',
    '40,1|20,2');

  WriteLn('== S8 bos sonuc aggregate');
  ChkQ('S8 COUNT 0 SUM NULL',
    E,
    'SELECT COUNT(*), SUM(b.v) FROM b JOIN d ON b.k = d.k ' +
    'WHERE d.w > 100000',
    '0,');

  WriteLn('== S9 NULL birlesim anahtari');
  ChkQ('S9a NULL anahtar INNER eslesmez',
    E,
    'SELECT COUNT(*) FROM b JOIN d ON b.k = d.k WHERE b.g = 50',
    '0');
  ChkQ('S9b NULL anahtar LEFT eslesmeyen sayilir',
    E,
    'SELECT b.g, COUNT(*), COUNT(d.id) FROM b LEFT JOIN d ON b.k = d.k ' +
    'WHERE b.g = 50 GROUP BY b.g',
    '50,1,0');

  CloseEnv(E);

  WriteLn;
  WriteLn('SONUC: ', GPass, ' PASS, ', GFail, ' FAIL');
  if GFail > 0 then
    Halt(1);
end.
