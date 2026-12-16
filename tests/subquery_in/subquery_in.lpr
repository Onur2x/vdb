program subquery_in;
{ SKILL22 §3 (P1-B) KALICI REGRESYON KAPISI — IN/ANY/EXISTS alt sorgusu.

  ARIZA (olculdu, build/s9/bench_extra_out/A ve build/s9/p1b_probe):
    SELECT COUNT(*) FROM bench WHERE val IN (SELECT id FROM dim)   (dim = 100)
      1k    ->  239 ms
      5k    ->  1,70 s
      20k   -> 14,64 s
      100k  -> Out of memory  (32-bit surec, bench_extra)
  Sonuc DOGRU idi; bozuk olan maliyet/bellekti.

  KOK NEDEN (VDbExecutor.EvalExpr, TSqlInNode dali):
    1) subR := SubResult(inN.SubSelect, Row, ColNames) — OuterRow daima
       dolu oldugu icin SubResult onbellegi (yalniz OuterRow=nil iken
       calisir) devre disi kaliyordu: iliskisiz alt sorgu HER DIS SATIR
       icin yeniden kosuyordu (N kez tam alt sorgu + N sonuc kumesi).
    2) ct <> VCT_STR iken (INT kolonlar) her dis satir icin M satirlik
       CIZGISEL tarama yapiliyordu (O(N*M), VDbCmpValEx ile).
    Ayni kusur ANY/SOME/ALL (TSqlQuantNode) ve EXISTS/skaler
    (TSqlSubqueryNode) dallarinda da vardi.

  DUZELTME:
    * iliskisiz alt sorgu SubResult(..., nil, nil) ile TEK KEZ kosar ve
      FSubCache'ten gelir; iliskili alt sorgu (F-03) aynen her satir icin
      kosar (dogru olan budur).
    * VCT_INT kovalari kanonik IntToStr anahtariyla FInSetInt'te tutulur
      (O(1) arama). Bir deger tam-sayiya cevrilemezse '' isaretcisi ile
      tip-duyarli CIZGISEL yola donulur -> semantik degismez.

  BU KAPI NEYI OLCER (gercek tablo, gercek SQL):
    A1 IN (alt sorgu) dogru sonuc (INT kolon)
    A2 IN (alt sorgu) maliyeti satir sayisina YAKLASIK DOGRUSAL
    A3 IN (alt sorgu) ayni isin duz kosulla ayni SONUCU verir
    A4 NOT IN + NULL -> 0 satir (uc degerli mantik)
    A5 IN + NULL -> eslesen satirlar (NULL eslesmez, hata yok)
    A6 TEXT kolon IN (alt sorgu) dogru
    A7 REAL kolon IN (alt sorgu) dogru (kanonik olmayan yol, cizgisel)
    A8 iliskili alt sorgu (IN) dogru — onbellek KULLANILMAMALI
    A9 EXISTS (iliskisiz) dogru
    A10 skaler alt sorgu (iliskisiz) dogru
    A11 ANY (alt sorgu) dogru
    A12 alt sorguda yinelenen degerler sonucu degistirmez
}
{$mode delphi}{$H+}
uses
  {$IFDEF UNIX}cthreads,{$ENDIF}
  SysUtils, Classes
  {$IFDEF WINDOWS}, Windows{$ELSE}, Unix{$ENDIF}
  , VDbFactory, VDbBackendApi, VDbBackendV3, VDbTable, VDbSql, VDbErr;

const
  N_ROWS = 20000;
  N_SMALL = 5000;
  REPS = 3;

var
  GDir, GDir2: string;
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

function One(const r: TSqlResult): string;
begin
  if (Length(r.Rows) > 0) and (Length(r.Rows[0]) > 0) then
    Result := r.Rows[0][0]
  else
    Result := '<bos>';
end;

function Q(E: TEnv; const ASql: string): string;
begin
  Result := One(E.Sq.Exec(ASql));
end;

procedure Run(E: TEnv; const ASql: string);
begin
  E.Sq.Exec(ASql);
end;

function MedianUs(E: TEnv; const ASql: string): Int64;
var
  t: array[0..REPS - 1] of Int64;
  i, j: Integer;
  sw: Int64;
begin
  Q(E, ASql);
  for i := 0 to REPS - 1 do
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
  Result := t[REPS div 2];
end;

procedure FillRows(E: TEnv; const ATable: string; AFrom, ATo: Integer);
var
  i, k: Integer;
  b: string;
begin
  Run(E, 'BEGIN');
  k := 0;
  b := '';
  for i := AFrom to ATo do
  begin
    if k = 0 then b := 'INSERT INTO ' + ATable + ' (id, val, txt, f) VALUES '
    else b := b + ',';
    b := b + '(' + IntToStr(i) + ',' + IntToStr(i) + ',''v' +
      IntToStr(i mod 100) + ''',' + IntToStr(i) + ')';
    Inc(k);
    if k = 500 then
    begin
      Run(E, b);
      k := 0;
      b := '';
    end;
  end;
  if k > 0 then Run(E, b);
  Run(E, 'COMMIT');
end;

procedure BuildEnv(const ADir: string; N: Integer; out R: TEnv);
var
  i: Integer;
  b: string;
begin
  Wipe(ADir);
  OpenEnv(ADir, R);
  Run(R, 'CREATE TABLE t (id INTEGER PRIMARY KEY, val INTEGER, txt TEXT, f REAL)');
  FillRows(R, 't', 0, N - 1);
  Run(R, 'CREATE TABLE dim (id INTEGER PRIMARY KEY)');
  b := '';
  for i := 0 to 99 do
  begin
    if i > 0 then b := b + ',';
    b := b + '(' + IntToStr(i) + ')';
  end;
  Run(R, 'BEGIN');
  Run(R, 'INSERT INTO dim (id) VALUES ' + b);
  Run(R, 'COMMIT');
  { NULL iceren alt sorgu (A4/A5) }
  Run(R, 'CREATE TABLE dimn (id INTEGER)');
  Run(R, 'BEGIN');
  Run(R, 'INSERT INTO dimn (id) VALUES (0),(1),(2)');
  Run(R, 'INSERT INTO dimn (id) VALUES (NULL)');
  Run(R, 'COMMIT');
  { SKILL22 P1-B (A2): alt sorgu boyutu 1 vs 1000. Satir basina maliyet
    alt sorgu satir sayisindan BAGIMSIZ olmali; bagimliysa semi-join
    duzeltmesi kaybolmustur (ariza: 20k satirda 14,6 s). }
  Run(R, 'CREATE TABLE dim1 (id INTEGER PRIMARY KEY)');
  Run(R, 'BEGIN');
  Run(R, 'INSERT INTO dim1 (id) VALUES (0)');
  Run(R, 'COMMIT');
  Run(R, 'CREATE TABLE dim1k (id INTEGER PRIMARY KEY)');
  b := '';
  for i := 0 to 999 do
  begin
    if i > 0 then b := b + ',';
    b := b + '(' + IntToStr(i * 7) + ')';
  end;
  Run(R, 'BEGIN');
  Run(R, 'INSERT INTO dim1k (id) VALUES ' + b);
  Run(R, 'COMMIT');
  { TEXT alt sorgusu (A6) ve yinelenen degerler (A12) }
  Run(R, 'CREATE TABLE dimt (txt TEXT)');
  Run(R, 'BEGIN');
  Run(R, 'INSERT INTO dimt (txt) VALUES (''v5''),(''v7''),(''v7''),(''v99'')');
  Run(R, 'COMMIT');
end;

var
  E: TEnv;
  n, t20, t5: Int64;
  v: string;

begin
  GPass := 0;
  GFail := 0;
  GDir := GetTempDir + 'vdb_subq_' + IntToStr(GetProcessID);
  GDir2 := GDir + '_s';
  try
    BuildEnv(GDir, N_ROWS, E);
    try
      Chk('A0 fikstur hazir', Q(E, 'SELECT COUNT(*) FROM t') = IntToStr(N_ROWS),
        Q(E, 'SELECT COUNT(*) FROM t'));
      { val = id oldugu icin dim (0..99) tam 100 satir eslesir. }
      v := Q(E, 'SELECT COUNT(*) FROM t WHERE val IN (SELECT id FROM dim)');
      Chk('A1 IN (alt sorgu) dogru sonuc', v = '100', 'deger=' + v);

      t20 := MedianUs(E, 'SELECT COUNT(*) FROM t WHERE val IN (SELECT id FROM dim)');
      WriteLn('OLCUM IN(SELECT) ', N_ROWS, ' satir: ', t20, ' us');
      { SKILL22 P1-B: dogru referans, alt sorgu BOYUTUDUR. Semi-join
        duzeltmesi calisiyorsa satir basina maliyet alt sorgu satir
        sayisindan bagimsizdir (kume bir kez kurulur). Arizada maliyet
        O(N*M) idi; alt sorgu 1 -> 1000 satir olunca ~1000x artardi.
        Duz `val < 100` akisli hizli yola dustugu icin taban olamaz.}
      t5 := MedianUs(E, 'SELECT COUNT(*) FROM t WHERE val IN (SELECT id FROM dim1)');
      WriteLn('OLCUM IN(alt sorgu 1 satir): ', t5, ' us');
      n := MedianUs(E, 'SELECT COUNT(*) FROM t WHERE val IN (SELECT id FROM dim1k)');
      WriteLn('OLCUM IN(alt sorgu 1000 satir): ', n, ' us');
      Chk('A2 maliyet alt sorgu boyutundan bagimsiz (1 -> 1000 satir, 3x)',
        (t5 > 0) and (n < t5 * 3),
        'dim1=' + IntToStr(t5) + ' us dim1k=' + IntToStr(n) + ' us');
      Chk('A2b 20.000 satir tek sorgu 200 ms altinda (OOM/superlineer yok)',
        (t20 > 0) and (t20 < 200000), IntToStr(t20) + ' us');
      Chk('A3 IN (alt sorgu) duz kosulla ayni sonuc',
        v = Q(E, 'SELECT COUNT(*) FROM t WHERE val < 100'), 'v=' + v);

      { NULL semantigi: NOT IN + NULL -> 0 satir (UNKNOWN) }
      v := Q(E, 'SELECT COUNT(*) FROM t WHERE val NOT IN (SELECT id FROM dimn)');
      Chk('A4 NOT IN + NULL -> 0 satir', v = '0', 'deger=' + v);
      v := Q(E, 'SELECT COUNT(*) FROM t WHERE val IN (SELECT id FROM dimn)');
      Chk('A5 IN + NULL -> 3 satir', v = '3', 'deger=' + v);

      { TEXT kolonu: 0..19999 araliginda txt = v(i mod 100);
        v5, v7, v99 -> 200 + 200 + 200 = 600 satir }
      v := Q(E, 'SELECT COUNT(*) FROM t WHERE txt IN (SELECT txt FROM dimt)');
      Chk('A6 TEXT IN (alt sorgu) dogru', v = '600', 'deger=' + v);

      { REAL kolonu (kanonik olmayan tip -> cizgisel yol) }
      v := Q(E, 'SELECT COUNT(*) FROM t WHERE f IN (SELECT id FROM dim)');
      Chk('A7 REAL IN (alt sorgu) dogru', v = '100', 'deger=' + v);

      { Iliskili alt sorgu: her dis satir icin yeniden kosar (dogru yol) }
      v := Q(E, 'SELECT COUNT(*) FROM t WHERE val IN (SELECT id FROM dim WHERE dim.id = t.val)');
      Chk('A8 iliskili IN dogru', v = '100', 'deger=' + v);

      v := Q(E, 'SELECT COUNT(*) FROM t WHERE EXISTS (SELECT 1 FROM dim)');
      Chk('A9 EXISTS (iliskisiz) dogru', v = IntToStr(N_ROWS), 'deger=' + v);

      v := Q(E, 'SELECT (SELECT COUNT(*) FROM dim) FROM t WHERE id = 5');
      Chk('A10 skaler alt sorgu dogru', v = '100', 'deger=' + v);

      v := Q(E, 'SELECT COUNT(*) FROM t WHERE val = ANY (SELECT id FROM dim)');
      Chk('A11 ANY (alt sorgu) dogru', v = '100', 'deger=' + v);

      v := Q(E, 'SELECT COUNT(*) FROM t WHERE txt IN (''v7'')');
      Chk('A12 yinelenen deger sonucu degistirmez', v = '200', 'deger=' + v);
    finally
      CloseEnv(E);
    end;

    { Kucuk tabloda ayni sorgu: maliyet N ile dogrusal artmali. }
    BuildEnv(GDir2, N_SMALL, E);
    try
      t5 := MedianUs(E, 'SELECT COUNT(*) FROM t WHERE val IN (SELECT id FROM dim)');
      WriteLn('OLCUM IN(SELECT) ', N_SMALL, ' satir: ', t5, ' us');
      Chk('A13 maliyet satir sayisina dogrusal (20k/5k < 8x)',
        (t5 > 0) and (t20 < t5 * 8),
        '20k=' + IntToStr(t20) + ' us 5k=' + IntToStr(t5) + ' us');
    finally
      CloseEnv(E);
    end;
  finally
    Wipe(GDir);
    Wipe(GDir2);
  end;
  WriteLn('');
  WriteLn('SONUC: ', GPass, ' PASS, ', GFail, ' FAIL');
  if GFail > 0 then Halt(1);
end.
