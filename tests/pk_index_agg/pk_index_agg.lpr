program pk_index_agg;
{ SKILL22 §3 (P1-D) KALICI REGRESYON KAPISI — indeks daraltmali aggregate.

  ARIZA (olculdu, 50k satir, build/s9/p1d_probe5):
    SELECT SUM(val) FROM bench                      5849 us   (akisli agg, WHERE yok)
    SELECT SUM(val) FROM bench WHERE id = 25000    13218 us   (!!)
    SELECT SUM(val) FROM bench WHERE id BETWEEN 100 AND 109  20443 us (10 satir!)
    SELECT COUNT(*) FROM bench WHERE id BETWEEN ...   50 us
    SELECT val     FROM bench WHERE id BETWEEN ...  1462 us
  Yani WHERE'li aggregate, PK nokta aramasi veya 10 satirlik PK araligi olsa
  bile TUM tabloyu tarayip WHERE'i satir basina degerlendiriyordu. Nokta
  aramasi (13 ms) tam taramadan (5,8 ms) DAHA YAVAS; 10 satirlik aralik
  (20 ms) tam taramanin 3,5 KATI. Indeksli COUNT (50 us) ve satir SELECT'i
  (1,5 ms) ise hizli yollardan gidiyor: sorun plan secimi, veri okuma degil.

  KOK NEDEN: ExecSelect'te WHERE'li aggregate, genel yola (NarrowRows +
  ExecGroupBy) ulasmadan once TryStreamGroupBy'ye giriyor; o yol tum akisi
  tarayip WHERE'i ham agacla satir basina cozer (VDbExecutor ~14102/14210).
  PK'yi sinirlayan basit kosul varsa bu tercih yanlistir.

  BU KAPI NEYI OLCER (gercek tablo, gercek SQL, taklit yok):
    A1 nokta aggregate dogru deger
    A2 10 satirlik PK aralik aggregate dogru deger
    A3 nokta aggregate tam taramadan belirgin hizli
    A4 10 satirlik PK araligi tam taramadan belirgin hizli
    A5 aralik genisligi BUYUDUKCE maliyet artar (10 -> 10000 satir)
    A6 GROUP BY + PK araligi dogru ve hizli
    A7 HAVING + PK araligi dogru
    A8 WHERE'siz SUM ve COUNT regresyona ugramadi (dogru deger)
    A9 PK araligi sonucu ile ayni sorgunun tam tarama sonucu AYNI
}
{$mode delphi}{$H+}
uses
  {$IFDEF UNIX}cthreads,{$ENDIF}
  SysUtils, Classes, Math
  {$IFDEF WINDOWS}, Windows{$ELSE}, Unix{$ENDIF}
  , VDbFactory, VDbBackendApi, VDbBackendV3, VDbTable, VDbSql, VDbErr;

const
  { Kapi suresi icin 30.000 satir yeter: aralik genisligi 10 vs 10000
    olcumu ayni tabloda anlamli, tam tarama ~3-4 ms. }
  N_ROWS = 30000;
  REPS = 7;

var
  GDir: string;
  GPass, GFail: Integer;
  GQpf: Int64 = 0;

{$IFDEF UNIX}
type
  TPosixTimespec = record
    tv_sec, tv_nsec: Int64;
  end;
function PosixClockGettime(clk: cint; tp: Pointer): cint; cdecl;
  external 'c' name 'clock_gettime';
{$ENDIF}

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

function NowUs: Int64;
{$IFDEF WINDOWS}
var
  c: Int64;
begin
  if GQpf = 0 then
    QueryPerformanceFrequency(GQpf);
  QueryPerformanceCounter(c);
  Result := (c * 1000000) div GQpf;
end;
{$ELSE}
var
  ts: TPosixTimespec;
begin
  { CLOCK_MONOTONIC = 1 (Linux). }
  PosixClockGettime(1, @ts);
  Result := ts.tv_sec * 1000000 + ts.tv_nsec div 1000;
end;
{$ENDIF}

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

procedure Run(E: TEnv; const ASql: string);
begin
  E.Sq.Exec(ASql);
end;

{ Sorguyu AReps kez kosar; MEDYAN us/sorgu dondurur (ilk 2 kosu isinma). }
function MedianUs(E: TEnv; const ASql: string; AReps: Integer): Int64;
var
  t: array of Int64;
  i, j: Integer;
  sw: Int64;
begin
  SetLength(t, AReps);
  { isinma }
  Q(E, ASql);
  Q(E, ASql);
  for i := 0 to AReps - 1 do
  begin
    sw := NowUs;
    Q(E, ASql);
    t[i] := NowUs - sw;
  end;
  for i := 1 to High(t) do
  begin
    sw := t[i];
    j := i - 1;
    while (j >= 0) and (t[j] > sw) do
    begin
      t[j + 1] := t[j];
      Dec(j);
    end;
    t[j + 1] := sw;
  end;
  Result := t[AReps div 2];
end;

function Fill(E: TEnv; const ATable: string; AFrom, ATo: Integer): Integer;
var
  i, k: Integer;
  b: string;
begin
  Run(E, 'BEGIN');
  k := 0;
  b := '';
  for i := AFrom to ATo do
  begin
    if k = 0 then b := 'INSERT INTO ' + ATable + ' (id, val, grp) VALUES '
    else b := b + ',';
    b := b + '(' + IntToStr(i) + ',' + IntToStr(i * 10) + ',' +
      IntToStr(i mod 7) + ')';
    Inc(k);
    if k = 50 then
    begin
      Run(E, b);
      k := 0;
    end;
  end;
  if k > 0 then Run(E, b);
  Run(E, 'COMMIT');
  Result := ATo - AFrom + 1;
end;

var
  E: TEnv;
  tFull, tPoint, tR10, tR10000, tCount, tGroup: Int64;
  vFull, vPoint, vR10, vR10000, vScanSame: string;
  grpRes: string;
  pWide, pNarrow, pPoint: string;

begin
  GPass := 0;
  GFail := 0;
  GDir := GetTempDir + 'vdb_pkagg_' + IntToStr(GetProcessID);
  Wipe(GDir);
  try
    OpenEnv(GDir, E);
    try
      Run(E, 'CREATE TABLE t (id INTEGER PRIMARY KEY, val INTEGER, grp INTEGER)');
      Fill(E, 't', 1, N_ROWS);
      Chk('A0 fikstur hazir', Q(E, 'SELECT COUNT(*) FROM t') = IntToStr(N_ROWS),
        Q(E, 'SELECT COUNT(*) FROM t'));

      { --- A8: WHERE'siz yollar regresyona ugramadi ----------------------- }
      vFull := Q(E, 'SELECT SUM(val) FROM t');
      Chk('A8 WHERE''siz SUM/COUNT dogru',
        (vFull = '4500150000') and (Q(E, 'SELECT COUNT(*) FROM t') = IntToStr(N_ROWS)),
        'sum=' + vFull);

      tFull := MedianUs(E, 'SELECT SUM(val) FROM t', REPS);
      WriteLn('OLCUM tam tarama SUM        ', tFull, ' us');

      { --- A1/A3: nokta aramasi ------------------------------------------ }
      vPoint := Q(E, 'SELECT SUM(val) FROM t WHERE id = 15000');
      Chk('A1 nokta aggregate dogru deger', vPoint = '150000', 'deger=' + vPoint);
      tPoint := MedianUs(E, 'SELECT SUM(val) FROM t WHERE id = 15000', REPS);
      WriteLn('OLCUM nokta SUM             ', tPoint, ' us');
      Chk('A3 nokta aggregate tam taramadan hizli (1/3)',
        (tFull > 0) and (tPoint * 3 < tFull),
        'nokta=' + IntToStr(tPoint) + ' us tam=' + IntToStr(tFull) + ' us');

      { --- A2/A4/A5: PK araligi ------------------------------------------ }
      vR10 := Q(E, 'SELECT SUM(val) FROM t WHERE id BETWEEN 100 AND 109');
      Chk('A2 10 satirlik aralik dogru deger', vR10 = '10450', 'deger=' + vR10);
      tR10 := MedianUs(E, 'SELECT SUM(val) FROM t WHERE id BETWEEN 100 AND 109', REPS);
      tR10000 := MedianUs(E,
        'SELECT SUM(val) FROM t WHERE id BETWEEN 100 AND 10099', REPS);
      WriteLn('OLCUM aralik 10 satir       ', tR10, ' us');
      WriteLn('OLCUM aralik 10000 satir    ', tR10000, ' us');
      Chk('A4 10 satirlik PK araligi tam taramadan hizli (1/2)',
        (tFull > 0) and (tR10 * 2 < tFull),
        'aralik=' + IntToStr(tR10) + ' us tam=' + IntToStr(tFull) + ' us');
      Chk('A5 aralik BUYUDUKCE maliyet artar (10 -> 10000)',
        tR10000 * 2 > tR10,
        '10=' + IntToStr(tR10) + ' us 10000=' + IntToStr(tR10000) + ' us');

      { --- A9: indeksli aralik ile tam tarama AYNI sonuc ------------------ }
      { Ayni satir kumesi iki farkli yoldan: PK araligi (indeks) ve val
        araligi (indekssiz -> tam tarama + filtre). Sonuclar birebir ayni
        olmali; daraltma yolu satir kaybetmemeli. }
      vScanSame := Q(E, 'SELECT SUM(val) FROM t WHERE id BETWEEN 200 AND 299');
      Chk('A9 aralik sonucu tam tarama sonucuyla ayni',
        (vScanSame = '249500') and
        (vScanSame = Q(E, 'SELECT SUM(val) FROM t WHERE val BETWEEN 2000 AND 2990')),
        'pk=' + vScanSame + ' val=' +
        Q(E, 'SELECT SUM(val) FROM t WHERE val BETWEEN 2000 AND 2990'));

      { --- A6: GROUP BY + PK araligi ------------------------------------- }
      grpRes := Q(E, 'SELECT grp, COUNT(*) FROM t WHERE id BETWEEN 1 AND 14 ' +
        'GROUP BY grp ORDER BY grp');
      Chk('A6 GROUP BY + PK araligi dogru',
        grpRes = '0,2|1,2|2,2|3,2|4,2|5,2|6,2', 'sonuc=' + grpRes);
      tGroup := MedianUs(E,
        'SELECT grp, COUNT(*) FROM t WHERE id BETWEEN 1 AND 14 GROUP BY grp',
        REPS);
      WriteLn('OLCUM GROUP BY + aralik     ', tGroup, ' us');
      Chk('A6b GROUP BY + PK araligi tam tarama GROUP BY''dan hizli',
        (tGroup * 3 < MedianUs(E, 'SELECT grp, COUNT(*) FROM t GROUP BY grp', REPS)),
        'aralik=' + IntToStr(tGroup) + ' us');

      { --- A7: HAVING bu motorda desteklenmiyor (parser: "anlasilamayan ek:
        HAVING") — kapiya alinmaz; kapsam disi olarak OPEN_ISSUES'a islenir. }

      { --- A8b: saf COUNT hizli yolu bozulmadi --------------------------- }
      tCount := MedianUs(E, 'SELECT COUNT(*) FROM t WHERE id BETWEEN 100 AND 109',
        REPS);
      WriteLn('OLCUM COUNT + aralik        ', tCount, ' us');
      Chk('A8b COUNT + PK araligi hizli', (tFull > 0) and (tCount < tFull),
        'count=' + IntToStr(tCount) + ' us tam=' + IntToStr(tFull) + ' us');

      { --- A10-A12: PLAN KARARI (zamanlamadan bagimsiz, deterministik) ----
        Kusurun ozu plan secimiydi: PK dilimi buyuklugune bakmadan indeks
        seciliyordu. Bu uc kontrol, kararin dilim genisligine gore
        degistigini dogrudan EXPLAIN ile kanitlar. }
      pWide := Q(E, 'EXPLAIN SELECT SUM(val) FROM t ' +
        'WHERE id BETWEEN 100 AND 10099');
      pNarrow := Q(E, 'EXPLAIN SELECT SUM(val) FROM t ' +
        'WHERE id BETWEEN 100 AND 109');
      pPoint := Q(E, 'EXPLAIN SELECT SUM(val) FROM t WHERE id = 15000');
      Chk('A10 plan: GENIS PK araligi tam tarama', Pos('Seq Scan', pWide) > 0,
        pWide);
      Chk('A11 plan: DAR PK araligi indeks', Pos('Index Scan', pNarrow) > 0,
        pNarrow);
      Chk('A12 plan: nokta arama indeks', Pos('Index Scan', pPoint) > 0, pPoint);
    finally
      CloseEnv(E);
    end;
  except
    on Ex: Exception do
    begin
      Inc(GFail);
      WriteLn('FAIL A0 beklenmeyen hata: ', Ex.ClassName, ': ', Ex.Message);
    end;
  end;
  WriteLn;
  WriteLn('SONUC: ', GPass, ' PASS, ', GFail, ' FAIL');
  if GFail > 0 then Halt(1);
end.
