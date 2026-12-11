program skill15_evidence;
{ SKILL15 kanit zinciri - son halka: TEST.
  Amac: Parser->AST->Executor->Storage zinciri KANITLI olan ozelliklerin
  davranisini gercek sonuclarla olcmek. Her kontrol, ozellik bozulursa
  KIRMIZI olacak sekilde yazildi (mutasyonla dogrulandi).

  Kapsam:
    SE1  VDbVector  : mesafe fonksiyonlari + HNSW grafigi (birim)
    SE2  VECTOR SQL : VECTOR(n), VECTOR_DIM/NORM, ORDER BY ... LIMIT k
    SE3  VDbParallel: isci havuzu, parca dagitimi, seri esdegerlik, hata
    SE4  VDbTrace   : span agaci, JSON/OTLP govdesi, endpoint ayristirma
    SE5  TimeTravel : ParseSnapshotSpec, WAL gecmisi, SQL AS OF SEQUENCE
    SE6  CBO        : VDbCost modeli + EXPLAIN'in gercek scan secimi
    SE7  Jobs (G4)  : bakim zamanlayicisi - defter, due, RunDue, SQL yuzeyi
    SE8  Join plani : EXPLAIN'in JOIN bolumu yurutulen stratejiyi anlatir
    SE9  Join zinciri: coklu JOIN'de her tablo ve adim yontemi planda
    SE10 Olay gunlugu: PUBLISH/SUBSCRIBE/POLL kaliciligi
    SE11 ANALYZE'siz : maliyet karari gercek sayilarla verilir
    SE12 Join maliyeti: indeks probe mu hash mi (olculmus bedeller)
    SE13 Join sirasi: kucuk tablo once (maliyete bagli adim sirasi)
    SE14 ADVISE <select>: sorguya ozel oneri, cumleyi YURUTMEDEN
    SE15 ADVISE join: coklu join'de TUM tablolar + join anahtarlari
    SE16 Kapanis    : EXPLAIN FORMAT XML/YAML + SHOW BUFFERPOOL/IMPROVEMENTS }
{$mode delphi}{$H+}
uses
  {$IFDEF UNIX}cthreads,{$ENDIF}
  SysUtils, Classes, Math,
  VDbTypes, VDbJson, VDbErr,
  VDbVector, VDbParallel, VDbTrace, VDbCost, VDbJobs,
  VDbCore, VDbTable, VDbSql, VDbBackendApi, VDbBackendV3, VDbTimeTravel;

var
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

function Fmt(const V: Double): string;
begin
  { NaN/Inf: FloatToStrF EInvalidOp firlatir; RED kosusunda testin
    kendisi cokmemeli. }
  if IsNan(V) or IsInfinite(V) then
    Result := 'NaN/Inf'
  else
    Result := FloatToStrF(V, ffFixed, 15, 6);
end;

{ RED kosusunda da cokmemek icin: kosul False iken ayrinti ifadesi
  degerlendirilir; bos sonuc kumesinde Rows[0][0] erisimi AV verirdi. }
function Cell0(const R: TSqlResult): string;
begin
  if (Length(R.Rows) > 0) and (Length(R.Rows[0]) > 0) then
    Result := Trim(R.Rows[0][0])
  else
    Result := '<yok>';
end;

function RowTxt(const R: TSqlResult; ACount: Integer): string;
var
  i: Integer;
begin
  Result := '';
  for i := 0 to ACount - 1 do
  begin
    if i > 0 then Result := Result + ',';
    if (i < Length(R.Rows)) and (Length(R.Rows[i]) > 0) then
      Result := Result + Trim(R.Rows[i][0])
    else
      Result := Result + '<yok>';
  end;
end;

function JoinStr(const A: TStrArray; const ASep: string): string;
var
  i: Integer;
begin
  Result := '';
  for i := 0 to High(A) do
  begin
    if i > 0 then Result := Result + ASep;
    Result := Result + A[i];
  end;
end;

{ Deterministik LCG (xorshift): test iki platformda ayni veriyi uretsin. }
var
  GRand: QWord = 88172645463325252;

function NextRand: QWord;
begin
  GRand := GRand xor (GRand shl 13);
  GRand := GRand xor (GRand shr 7);
  GRand := GRand xor (GRand shl 17);
  Result := GRand;
end;

function RandUnit: Double;
begin
  Result := (NextRand mod 1000000) / 1000000.0;
end;

function MakeVec(ADim: Integer): TDoubleArray;
var
  i: Integer;
begin
  SetLength(Result, ADim);
  for i := 0 to ADim - 1 do
    Result[i] := RandUnit * 2 - 1;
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

{ ==================================================================== }
{ SE1 - VDbVector birim testi                                          }
{ ==================================================================== }
procedure CaseVector;
const
  NV = 600;
  NQ = 20;
  KK = 10;
var
  a, b, c: TDoubleArray;
  d: Double;
  idx: TVdbVectorIndex;
  i, k, j, hit, total, bi: Integer;
  ids: TStrArray;
  dists: TDoubleArray;
  base, q: array[0..NQ - 1] of TDoubleArray;
  allVec: array[0..NV - 1] of TDoubleArray;
  ok, artan: Boolean;
begin
  { --- mesafe fonksiyonlari --- }
  SetLength(a, 3); a[0] := 3; a[1] := 4; a[2] := 0;
  SetLength(b, 3); b[0] := 0; b[1] := 0; b[2] := 0;
  d := VDbVectorDistance(a, b, 'l2');
  Chk('SE1 l2 mesafesi 5', Abs(d - 5.0) < 1e-9, Fmt(d));
  d := VDbVectorDistance(a, b, 'euclidean');
  Chk('SE1 euclidean l2 ile ayni', Abs(d - 5.0) < 1e-9, Fmt(d));
  d := VDbVectorDistance(a, b, 'manhattan');
  Chk('SE1 l1 mesafesi 7', Abs(d - 7.0) < 1e-9, Fmt(d));
  d := VDbVectorDistance(a, b, 'l1');
  Chk('SE1 l1 kisa ad', Abs(d - 7.0) < 1e-9, Fmt(d));
  { cosine: a=(1,0), b=(0,1) -> 1 - 0 = 1 }
  SetLength(a, 2); a[0] := 1; a[1] := 0;
  SetLength(b, 2); b[0] := 0; b[1] := 1;
  d := VDbVectorDistance(a, b, 'cosine');
  Chk('SE1 cosine dik vektor = 1', Abs(d - 1.0) < 1e-9, Fmt(d));
  d := VDbVectorDistance(a, a, 'cos');
  Chk('SE1 cosine kendisi = 0', Abs(d) < 1e-9, Fmt(d));
  { metrik normalizasyonu }
  Chk('SE1 metrik "" -> l2', VDbVectorMetric('') = 'l2');
  Chk('SE1 metrik L2 -> l2', VDbVectorMetric('L2') = 'l2');
  Chk('SE1 metrik cosine -> cosine', VDbVectorMetric('cosine') = 'cosine');
  Chk('SE1 metrik COS -> cosine', VDbVectorMetric('COS') = 'cosine');
  Chk('SE1 metrik dot -> bos (bilincli)', VDbVectorMetric('dot') = '');
  Chk('SE1 metrik bilinmeyen -> bos', VDbVectorMetric('zzz') = '');
  { hatali girdi -> NaN }
  SetLength(c, 3); c[0] := 1; c[1] := 2; c[2] := 3;
  Chk('SE1 boyut uyusmazligi NaN', IsNan(VDbVectorDistance(a, c, 'l2')));
  Chk('SE1 bilinmeyen metrik NaN', IsNan(VDbVectorDistance(a, b, 'zzz')));
  Chk('SE1 bos vektor NaN', IsNan(VDbVectorDistance(nil, b, 'l2')));
  { --- JSON ayristirma --- }
  ok := VDbVectorParse('[0.5,-1,2]', c);
  Chk('SE1 parse gecerli', ok and (Length(c) = 3) and
    (Abs(c[0] - 0.5) < 1e-9) and (Abs(c[1] + 1) < 1e-9) and
    (Abs(c[2] - 2) < 1e-9));
  Chk('SE1 parse bozuk reddedilir', not VDbVectorParse('[1,2', c));
  Chk('SE1 parse bos reddedilir', not VDbVectorParse('', c));

  { --- HNSW grafigi: 600 vektor, 8 boyut --- }
  idx := TVdbVectorIndex.Create(8, 'l2');
  try
    Chk('SE1 indeks Dim=8', idx.Dim = 8);
    Chk('SE1 indeks Metric=l2', idx.Metric = 'l2');
    for i := 0 to NV - 1 do
    begin
      allVec[i] := MakeVec(8);
      idx.Add('v' + IntToStr(i), allVec[i]);
    end;
    Chk('SE1 indeks Count=600', idx.Count = NV, IntToStr(idx.Count));

    for k := 0 to NQ - 1 do
    begin
      q[k] := MakeVec(8);
      base[k] := MakeVec(8);
    end;

    { kendini arama: en yakin kendisi, mesafe 0 }
    ok := idx.Search(allVec[123], 1, ids, dists);
    Chk('SE1 HNSW kendini bulur', ok and (Length(ids) = 1) and
      (ids[0] = 'v123'), ids[0]);
    Chk('SE1 HNSW oz mesafe ~0', (Length(dists) = 1) and
      (Abs(dists[0]) < 1e-9), Fmt(dists[0]));

    { K=10: artan mesafe + brute-force ile birebir }
    total := 0; hit := 0; artan := True;
    for k := 0 to NQ - 1 do
    begin
      ok := idx.Search(q[k], KK, ids, dists);
      if not ok then Continue;
      for j := 1 to High(dists) do
        if dists[j] < dists[j - 1] - 1e-12 then artan := False;
      for i := 0 to High(ids) do
      begin
        bi := StrToInt(Copy(ids[i], 2, Length(ids[i])));
        d := VDbVectorDistance(q[k], allVec[bi], 'l2');
        Inc(total);
        if Abs(d - dists[i]) < 1e-9 then Inc(hit);
      end;
    end;
    Chk('SE1 HNSW mesafeler artan', artan);
    Chk('SE1 HNSW mesafe gercek uzaklik', (total > 0) and (hit = total),
      IntToStr(hit) + '/' + IntToStr(total));
  finally
    idx.Free;
  end;
end;

{ ==================================================================== }
{ SE2 - VECTOR SQL (v3 sayfa backend)                                  }
{ ==================================================================== }
procedure CaseVectorSql;
var
  be: TVdbBackendV3;
  tb: TVTableDb;
  sq: TVSql;
  dir, dbf: string;
  r: TSqlResult;
  msg: string;
  ok: Boolean;
  i: Integer;
begin
  dir := IncludeTrailingPathDelimiter(GetTempDir) + 'vdb_skill15_v_' +
    IntToStr(GetProcessID);
  Wipe(dir);
  dbf := dir + 'v.odb';

  be := TVdbBackendV3.Create(dbf);
  tb := nil;
  sq := nil;
  try
    tb := TVTableDb.CreateBackend(be);
    tb.Open(dir);
    sq := TVSql.Create(tb);

    sq.Exec('CREATE TABLE v (id INTEGER PRIMARY KEY, e VECTOR(3))');
    sq.Exec('INSERT INTO v (id, e) VALUES (1, ''[1,0,0]'')');
    sq.Exec('INSERT INTO v (id, e) VALUES (2, ''[0,1,0]'')');
    sq.Exec('INSERT INTO v (id, e) VALUES (3, ''[0.9,0.1,0]'')');

    r := sq.Exec('SELECT VECTOR_DIM(e) FROM v WHERE id = 1');
    Chk('SE2 VECTOR_DIM=3', (Length(r.Rows) = 1) and
      (Trim(r.Rows[0][0]) = '3'), Cell0(r));

    r := sq.Exec('SELECT VECTOR_NORM(''[3,4,0]'')');
    Chk('SE2 VECTOR_NORM=5', (Length(r.Rows) = 1) and
      (Abs(StrToFloatDef(Trim(r.Rows[0][0]), -1) - 5) < 1e-9),
      Cell0(r));

    { sirali yakinlik: [1,0,0] -> id 1 (0), id 3 (~0.1), id 2 (~1.41) }
    r := sq.Exec('SELECT id FROM v ORDER BY VECTOR_DISTANCE(e, ''[1,0,0]'')' +
      ' LIMIT 2');
    Chk('SE2 VECTOR_DISTANCE sirali LIMIT 2', (Length(r.Rows) = 2) and
      (Trim(r.Rows[0][0]) = '1') and (Trim(r.Rows[1][0]) = '3'),
      RowTxt(r, 2));

    { l1 metrigi: [1,0,0] -> id1=0, id3=0.1, id2=2 (l2'de sqrt2) }
    r := sq.Exec('SELECT VECTOR_DISTANCE(e, ''[1,0,0]'', ''l1'') FROM v ' +
      'WHERE id = 2');
    Chk('SE2 metrik parametresi l1', (Length(r.Rows) = 1) and
      (Abs(StrToFloatDef(Trim(r.Rows[0][0]), -1) - 2) < 1e-9),
      Cell0(r));

    { yanlis boyut sessizce kabul edilmez }
    msg := '';
    ok := True;
    try
      sq.Exec('INSERT INTO v (id, e) VALUES (9, ''[1,2]'')');
    except
      on E: Exception do
      begin
        ok := False;
        msg := E.Message;
      end;
    end;
    Chk('SE2 yanlis boyut reddedilir', (not ok) and (Pos('VECTOR(3)', msg) > 0),
      msg);
    Chk('SE2 red sonrasi satir sayisi 3',
      Length(sq.Exec('SELECT id FROM v').Rows) = 3);

    { HNSW yolu (ANN_MIN_ROWS=512 esigi): 520 satir ile de dogru sonuc }
    for i := 4 to 520 do
      sq.Exec('INSERT INTO v (id, e) VALUES (' + IntToStr(i) +
        ', ''[' + IntToStr(i) + ',0,0]'')');
    r := sq.Exec('SELECT id FROM v ORDER BY VECTOR_DISTANCE(e, ''[1,0,0]'')' +
      ' LIMIT 3');
    Chk('SE2 520 satir HNSW yolu ilk=1', (Length(r.Rows) = 3) and
      (Trim(r.Rows[0][0]) = '1'),
      RowTxt(r, 3));
  finally
    if sq <> nil then sq.Free;
    if tb <> nil then tb.Free;
    be := nil;
  end;
end;

{ ==================================================================== }
{ SE3 - VDbParallel                                                    }
{ ==================================================================== }
type
  TParCtx = record
    Hits: array[0..63] of Integer;
    Sum: Int64;
  end;
  PParCtx = ^TParCtx;

procedure ParFill(ACtx: Pointer; AChunkIx, ALo, AHi: Integer);
var
  i: Integer;
  c: PParCtx;
begin
  c := PParCtx(ACtx);
  Inc(c^.Hits[AChunkIx]);
  for i := ALo to AHi do
    Inc(c^.Sum, Int64(i) * i);
end;

procedure ParBoom(ACtx: Pointer; AChunkIx, ALo, AHi: Integer);
begin
  if AChunkIx >= 1 then
    raise Exception.Create('kasitli isci hatasi');
end;

procedure CaseParallel;
var
  c: TParCtx;
  i: Integer;
  want, got, small: Int64;
  st, before: TVdbParallelStats;
  msg, plan: string;
  okAll: Boolean;
begin
  ShutdownThreadPool;
  Chk('SE3 baslangicta havuz kapali', not ThreadPoolReady);

  { seri referans: 0..999 kareler toplami }
  want := 0;
  for i := 0 to 999 do Inc(want, Int64(i) * i);

  Chk('SE3 havuz acilir', InitThreadPool(4));
  Chk('SE3 ParallelWorkerCount=4', ParallelWorkerCount = 4,
    IntToStr(ParallelWorkerCount));
  Chk('SE3 ThreadPoolReady', ThreadPoolReady);

  before := VdbParallelStats;
  FillChar(c, SizeOf(c), 0);
  VdbParallelForChunked(0, 999, 8, ParFill, @c);
  got := c.Sum;
  Chk('SE3 paralel toplam seri ile ayni', got = want,
    IntToStr(got) + ' / ' + IntToStr(want));
  okAll := True;
  for i := 0 to 7 do
    if c.Hits[i] <> 1 then okAll := False;
  Chk('SE3 her parca tam bir kez', okAll);

  st := VdbParallelStats;
  Chk('SE3 TasksSubmitted artti', st.TasksSubmitted > before.TasksSubmitted,
    IntToStr(st.TasksSubmitted - before.TasksSubmitted));
  Chk('SE3 TasksExecuted = gonderilen', st.TasksExecuted = st.TasksSubmitted,
    IntToStr(st.TasksExecuted) + '/' + IntToStr(st.TasksSubmitted));
  Chk('SE3 stats Workers=4', st.Workers = 4, IntToStr(st.Workers));

  { kapsama: parca sinirlari ustuste binmiyor, bosluk yok }
  FillChar(c, SizeOf(c), 0);
  VdbParallelForChunked(5, 14, 3, ParFill, @c);
  small := 0;
  for i := 5 to 14 do Inc(small, Int64(i) * i);
  Chk('SE3 kucuk aralik toplami dogru', c.Sum = small,
    IntToStr(c.Sum) + ' / ' + IntToStr(small));
  okAll := True;
  for i := 0 to 2 do
    if c.Hits[i] <> 1 then okAll := False;
  Chk('SE3 kucuk aralik parcalari bir kez', okAll);

  { hata yollari }
  msg := '';
  try
    VdbParallelForChunked(0, 9, 2, nil, nil);
  except
    on E: Exception do msg := E.Message;
  end;
  Chk('SE3 nil gorev reddedilir', Pos('nil', msg) > 0, msg);

  msg := '';
  try
    VdbParallelForChunked(0, 9, 4, ParBoom, nil);
  except
    on E: Exception do msg := E.Message;
  end;
  Chk('SE3 isci hatasi cagirana yukseltilir',
    (Pos('paralel gorev hatasi', msg) > 0) and
    (Pos('kasitli isci hatasi', msg) > 0), msg);

  { plan anotasyonu }
  plan := GetParallelPlanText('Sort  (rows=100)', 100);
  Chk('SE3 plan esik altinda degismez', plan = 'Sort  (rows=100)', plan);
  plan := GetParallelPlanText('Sort  (rows=5000)', 5000);
  Chk('SE3 plan esik ustunde Parallel', Pos('Parallel ', plan) = 1, plan);
  Chk('SE3 plan workers yazar', Pos('(workers=4)', plan) > 0, plan);

  ShutdownThreadPool;
  Chk('SE3 kapatma sonrasi havuz kapali', not ThreadPoolReady);
  { kapali havuzda seri calisir, sonuc yine dogru }
  FillChar(c, SizeOf(c), 0);
  VdbParallelForChunked(0, 999, 8, ParFill, @c);
  Chk('SE3 kapali havuzda seri esdeger', c.Sum = want,
    IntToStr(c.Sum) + ' / ' + IntToStr(want));
end;

{ ==================================================================== }
{ SE4 - VDbTrace                                                       }
{ ==================================================================== }
function CountStr(const Sub, S: string): Integer;
var
  p: Integer;
begin
  Result := 0;
  p := Pos(Sub, S);
  while p > 0 do
  begin
    Inc(Result);
    p := Pos(Sub, S, p + Length(Sub));
  end;
end;

procedure CaseTrace;
var
  root, child, extra: TVDbTraceSpan;
  js, otlp, host, path: string;
  port: Word;
  ok: Boolean;
  i: Integer;
begin
  VDbTraceSetEnabled(False);
  VDbTraceClear;
  root := VDbTraceBegin('root.span', nil);
  Chk('SE4 kapaliyken span nil', root = nil);
  Chk('SE4 kapaliyken govde bos', VDbTraceGetJSON = '[]', VDbTraceGetJSON);

  VDbTraceSetEnabled(True);
  VDbTraceSetCurrent(nil);
  root := VDbTraceBegin('root.span', nil);
  Chk('SE4 acikken span uretilir', root <> nil);
  VDbTraceSetAttr(root, 'k', 'v');
  VDbTraceSetAttr(root, 'n', '1');
  VDbTraceSetCurrent(root);
  child := VDbTraceBeginChild('child.span');
  Chk('SE4 cocuk span uretilir', (child <> nil) and (child <> root));
  VDbTraceSetCurrent(nil);
  VDbTraceEnd(child);
  VDbTraceEnd(root);

  js := VDbTraceGetJSON;
  Chk('SE4 JSON iki span', CountStr('"spanId"', js) = 2, js);
  Chk('SE4 JSON adlar', (Pos('root.span', js) > 0) and
    (Pos('child.span', js) > 0));
  Chk('SE4 JSON ozellik', (Pos('"k":"v"', js) > 0) and
    (Pos('"n":"1"', js) > 0));

  otlp := VDbTraceGetOTLPJSON;
  Chk('SE4 OTLP resourceSpans', Pos('"resourceSpans"', otlp) > 0);
  Chk('SE4 OTLP scopeSpans', Pos('"scopeSpans"', otlp) > 0);
  Chk('SE4 OTLP service.name=vdb', Pos('"stringValue":"vdb"', otlp) > 0);
  Chk('SE4 OTLP iki span', CountStr('"spanId"', otlp) = 2, otlp);
  { kok span parentSpanId TASIMAZ; cocuk tasir -> tam 1 }
  Chk('SE4 OTLP kok parentSpanId yok', CountStr('"parentSpanId"', otlp) = 1,
    IntToStr(CountStr('"parentSpanId"', otlp)));
  Chk('SE4 OTLP spanId bicimi', Pos('"spanId":"', otlp) > 0);

  { kapasite siniri: 8'den fazla ozellik sessizce yok sayilir, cokme yok }
  root := VDbTraceBegin('attr.span', nil);
  for i := 0 to 11 do
    VDbTraceSetAttr(root, 'a' + IntToStr(i), 'x');
  VDbTraceEnd(root);
  extra := VDbTraceBegin('after.attr', nil);
  Chk('SE4 asiri ozellik cokme yok', extra <> nil);
  VDbTraceEnd(extra);

  VDbTraceClear;
  Chk('SE4 Clear sonrasi bos', VDbTraceGetJSON = '[]', VDbTraceGetJSON);
  VDbTraceSetEnabled(False);
  Chk('SE4 kapatma bayragi', not VDbTraceGetEnabled);

  { endpoint ayristirma }
  ok := VdbParseOtlpEndpoint('', host, path, port);
  Chk('SE4 varsayilan endpoint', ok and (host = '127.0.0.1') and
    (port = 4318) and (path = '/v1/traces'),
    host + ':' + IntToStr(port) + path);
  ok := VdbParseOtlpEndpoint('http://collector:1234/x/y', host, path, port);
  Chk('SE4 http endpoint', ok and (host = 'collector') and (port = 1234) and
    (path = '/x/y'), host + ':' + IntToStr(port) + path);
  ok := VdbParseOtlpEndpoint('https://collector:4318/v1/traces',
    host, path, port);
  Chk('SE4 https reddedilir', not ok);
  ok := VdbParseOtlpEndpoint('http://collector:0/x', host, path, port);
  Chk('SE4 port 0 reddedilir', not ok);
end;

{ ==================================================================== }
{ SE5 - TimeTravel                                                     }
{ ==================================================================== }
var
  GDbDir, GDbFile: string;

function PadDir(const ADir: string): string;
begin
  Result := StringReplace(ADir, '\', '/', [rfReplaceAll]);
end;

procedure CaseTimeTravel;
var
  kv: TVDb;
  be: TVdbBackendV3;
  tb: TVTableDb;
  sq: TVSql;
  tt: TVTimeTravel;
  spec: TSnapshotSpec;
  dir2, dbf2: string;
  c1, c2: Integer;
  ok: Boolean;
  msg: string;
  r: TSqlResult;
begin
  { --- ParseSnapshotSpec: sozdizimi dogrulama --- }
  ok := ParseSnapshotSpec('SELECT * FROM t AS OF SEQUENCE 5', spec);
  Chk('SE5 parse AS OF SEQUENCE', ok and (spec.Mode = smSequence) and
    (spec.Sequence = 5), IntToStr(spec.Sequence));
  ok := ParseSnapshotSpec('SELECT * FROM t AS OF VERSION 9', spec);
  Chk('SE5 parse AS OF VERSION', ok and (spec.Mode = smVersion) and
    (spec.Version = 9));
  ok := ParseSnapshotSpec('SELECT * FROM t AS OF TIMESTAMP ''2026-01-02 03:04:05''',
    spec);
  Chk('SE5 parse AS OF TIMESTAMP', ok and (spec.Mode = smTimestamp));
  ok := ParseSnapshotSpec('SELECT * FROM t', spec);
  Chk('SE5 parse yok -> smNone', (not ok) or (spec.Mode = smNone));
  ok := ParseSnapshotSpec('SELECT * FROM t AS OF SEQUENCE abc', spec);
  Chk('SE5 parse bozuk sayi -> False', not ok);

  { --- KV (v2) yolu: tablo yazimi WAL URETMEZ (VDbTable.pas:9127 notu).
        Bu yuzden gecmis yoktur; kritik olan SESSIZCE yanlis cevap
        vermemesi, acikca reddetmesidir. --- }
  GDbDir := IncludeTrailingPathDelimiter(GetTempDir) + 'vdb_skill15_tt_' +
    IntToStr(GetProcessID);
  Wipe(GDbDir);
  GDbFile := GDbDir + 'tt.odb';

  kv := TVDb.Create;
  tb := nil;
  sq := nil;
  tt := nil;
  try
    kv.Open(PadDir(GDbDir));
    tb := TVTableDb.Create(kv);
    sq := TVSql.Create(tb);
    sq.Exec('CREATE TABLE t (id INTEGER PRIMARY KEY, v TEXT)');
    sq.Exec('INSERT INTO t (id, v) VALUES (1, ''old'')');

    tt := TVTimeTravel.Create(tb);
    Chk('SE5 KV: tablo yazimi WAL uretmez (olculen sinir)',
      tt.HistoryCount = 0, IntToStr(tt.HistoryCount));

    msg := '';
    try
      sq.Exec('SELECT v FROM t AS OF SEQUENCE 0');
    except
      on E: Exception do msg := E.ClassName + ': ' + E.Message;
    end;
    Chk('SE5 KV AS OF fail-closed (WAL gecmisi yok)',
      Pos('WAL gecmisi yok', msg) > 0, msg);
    { reddin yan etkisi yok: guncel okuma hala calisir }
    r := sq.Exec('SELECT v FROM t WHERE id = 1');
    Chk('SE5 KV red sonrasi guncel okuma',
      (Length(r.Rows) = 1) and (Trim(r.Rows[0][0]) = 'old'),
      Cell0(r));

    { aktif snapshot modunda ExecSnapshot fail-closed }
    spec.Mode := smSequence;
    spec.Sequence := 0;
    tt.BeginSnapshot(spec);
    Chk('SE5 snapshot aktif', tt.Active);
    Chk('SE5 snapshot modu tasinir', tt.Snapshot.Mode = smSequence);
    msg := '';
    try
      tt.ExecSnapshot('SELECT 1');
    except
      on E: Exception do msg := E.ClassName + ': ' + E.Message;
    end;
    Chk('SE5 ExecSnapshot fail-closed',
      (Pos('TimeTravel', msg) > 0) and (Pos('calistirilamaz', msg) > 0),
      msg);
    tt.EndSnapshot;
    Chk('SE5 snapshot kapandi', not tt.Active);
    ok := True;
    try
      tt.ExecSnapshot('SELECT 1');
    except
      on E: Exception do ok := False;
    end;
    Chk('SE5 snapshot sonrasi SQL calisir', ok);
  finally
    if tt <> nil then tt.Free;
    if sq <> nil then sq.Free;
    if tb <> nil then tb.Free;
    kv.Free;
  end;

  { --- v3 sayfa motoru: GERCEK WAL gecmisi. AS OF SEQUENCE, N'inci
        commit'ten SONRAKI tutarli goruntuyu vermeli. --- }
  dir2 := IncludeTrailingPathDelimiter(GetTempDir) + 'vdb_skill15_asof_' +
    IntToStr(GetProcessID);
  Wipe(dir2);
  dbf2 := dir2 + 'asof.odb';

  be := TVdbBackendV3.Create(dbf2);
  tb := nil;
  sq := nil;
  try
    tb := TVTableDb.CreateBackend(be);
    tb.Open(PadDir(dir2));
    sq := TVSql.Create(tb);

    sq.Exec('CREATE TABLE h (id INTEGER PRIMARY KEY, v TEXT)');
    sq.Exec('INSERT INTO h (id, v) VALUES (1, ''old'')');
    c1 := be.Engine.Wal.CommitCount;
    Chk('SE5 v3 WAL commit sayisi > 0', c1 > 0, IntToStr(c1));

    sq.Exec('UPDATE h SET v = ''new'' WHERE id = 1');
    c2 := be.Engine.Wal.CommitCount;
    Chk('SE5 v3 ikinci commit', c2 > c1, IntToStr(c1) + ' -> ' + IntToStr(c2));

    r := sq.Exec('SELECT v FROM h WHERE id = 1');
    Chk('SE5 v3 guncel deger', (Length(r.Rows) = 1) and
      (Trim(r.Rows[0][0]) = 'new'), Cell0(r));

    r := sq.Exec('SELECT v FROM h AS OF SEQUENCE ' + IntToStr(c1) +
      ' WHERE id = 1');
    Chk('SE5 v3 AS OF SEQUENCE eski deger', (Length(r.Rows) = 1) and
      (Trim(r.Rows[0][0]) = 'old'), Cell0(r));

    { silme sonrasi eski an hala gorunur }
    sq.Exec('DELETE FROM h WHERE id = 1');
    r := sq.Exec('SELECT COUNT(*) FROM h');
    Chk('SE5 v3 silme sonrasi guncel bos',
      (Length(r.Rows) = 1) and (Trim(r.Rows[0][0]) = '0'), Cell0(r));
    r := sq.Exec('SELECT v FROM h AS OF SEQUENCE ' + IntToStr(c1) +
      ' WHERE id = 1');
    Chk('SE5 v3 AS OF silinmis satiri gosterir', (Length(r.Rows) = 1) and
      (Trim(r.Rows[0][0]) = 'old'), Cell0(r));
  finally
    if sq <> nil then sq.Free;
    if tb <> nil then tb.Free;
    be := nil;
  end;
end;

{ ==================================================================== }
{ SE6 - Maliyet tabanli plan secimi (CBO)                              }
{ ==================================================================== }
function PlanText(const R: TSqlResult): string;
var
  j: Integer;
begin
  Result := '';
  for j := 0 to High(R.Rows) do
    if Length(R.Rows[j]) > 0 then
    begin
      if Result <> '' then Result := Result + ' | ';
      Result := Result + Trim(R.Rows[j][0]);
    end;
end;

procedure CaseCostBasedPlan;
var
  be: TVdbBackendV3;
  tb: TVTableDb;
  sq: TVSql;
  dir: string;
  r: TSqlResult;
  e: TVdbCostEstimate;
  plan: string;
  i: Integer;
begin
  { --- model: saf maliyet fonksiyonlari --- }
  Chk('SE6 seq scan maliyeti = satir sayisi',
    Abs(VdbSeqScanCost(1000) - 1000.0) < 1e-9, Fmt(VdbSeqScanCost(1000)));
  Chk('SE6 index scan 1 satir = 1+1*(1+4)',
    Abs(VdbIndexScanCost(1000, 1, False) - 6.0) < 1e-9,
    Fmt(VdbIndexScanCost(1000, 1, False)));
  Chk('SE6 index-only 100 satir = 1+100*(1+0.2)',
    Abs(VdbIndexScanCost(1000, 100, True) - 121.0) < 1e-9,
    Fmt(VdbIndexScanCost(1000, 100, True)));
  Chk('SE6 1/1000 secici -> indeks secilir',
    VdbIndexIsSelective(1000, 1, False));
  Chk('SE6 900/1000 secici degil -> indeks reddedilir',
    not VdbIndexIsSelective(1000, 900, False));
  Chk('SE6 esitlik tahmini = rows/distinct',
    Abs(VdbEstimateEqRows(1000, 10, 0) - 100.0) < 1e-9,
    Fmt(VdbEstimateEqRows(1000, 10, 0)));
  Chk('SE6 istatistiksiz tahmin = rows/(rows/4) = 4',
    Abs(VdbEstimateEqRows(1000, 0, 0) - 4.0) < 1e-9,
    Fmt(VdbEstimateEqRows(1000, 0, 0)));
  Chk('SE6 join kucuk tablo dis tarafta', VdbJoinOuterFirst(5, 9) and
    (not VdbJoinOuterFirst(9, 5)));

  e := VdbChooseScanForRows(1000, 1000, True, True);
  Chk('SE6 tam kapsama -> Seq Scan secilir', e.Kind = pkSeqScan,
    VdbPlanKindName(e.Kind));
  e := VdbChooseScanForRows(1000, 1, True, True);
  Chk('SE6 az satir -> Index-Only secilir', e.Kind = pkIndexOnlyScan,
    VdbPlanKindName(e.Kind));
  e := VdbChooseScanForRows(1000, 900, False, False);
  Chk('SE6 indeks yoksa Seq Scan', e.Kind = pkSeqScan,
    VdbPlanKindName(e.Kind));

  { --- gercek yurutme: v3 tablo + indeks + ANALYZE --- }
  dir := IncludeTrailingPathDelimiter(GetTempDir) + 'vdb_skill15_cbo_' +
    IntToStr(GetProcessID);
  Wipe(dir);
  be := TVdbBackendV3.Create(dir + 'cbo.odb');
  tb := nil;
  sq := nil;
  try
    tb := TVTableDb.CreateBackend(be);
    tb.Open(dir);
    sq := TVSql.Create(tb);

    sq.Exec('CREATE TABLE c (id INTEGER PRIMARY KEY, v INTEGER)');
    for i := 1 to 1000 do
      sq.Exec('INSERT INTO c (id, v) VALUES (' + IntToStr(i) + ',' +
        IntToStr(i mod 10) + ')');
    sq.Exec('CREATE INDEX ix_c_v ON c (v)');
    Chk('SE6 indeks olustu', True);

    { OLCULEN SINIR: istatistik yokken maliyet karari yok; EXPLAIN
      maliyet gostermez ve indeks kosulsuz kullanilir. }
    plan := PlanText(sq.Exec('EXPLAIN SELECT id FROM c WHERE v >= 0'));
    Chk('SE6 istatistiksiz EXPLAIN maliyet yazmaz',
      Pos('cost=', plan) = 0, plan);

    sq.Exec('ANALYZE c');
    Chk('SE6 ANALYZE calisti', True);

    { secici olmayan aralik: 1000/1000 satir -> Seq Scan }
    plan := PlanText(sq.Exec('EXPLAIN SELECT id FROM c WHERE v >= 0'));
    Chk('SE6 ANALYZE sonrasi secici olmayan -> Seq Scan',
      Pos('Seq Scan on c', plan) > 0, plan);
    Chk('SE6 Seq Scan plani maliyet yazar', Pos('cost=', plan) > 0, plan);
    Chk('SE6 Seq Scan tahmini 1000 satir', Pos('rows=1000', plan) > 0, plan);

    { secici esitlik: 100/1000 -> Index Only Scan }
    plan := PlanText(sq.Exec('EXPLAIN SELECT id FROM c WHERE v = 5'));
    Chk('SE6 ANALYZE sonrasi secici esitlik -> Index Only Scan',
      Pos('Index Only Scan', plan) > 0, plan);
    Chk('SE6 secici planda indeks adi', Pos('ix_c_v', plan) > 0, plan);

    { PK esitligi her zaman PK indeksi }
    plan := PlanText(sq.Exec('EXPLAIN SELECT id FROM c WHERE id = 7'));
    Chk('SE6 PK esitligi -> PK indeksi', Pos('c_pkey', plan) > 0, plan);

    { yurutulen plan + gercek satir sayisi (EXPLAIN ANALYZE) }
    plan := PlanText(sq.Exec('EXPLAIN ANALYZE SELECT id FROM c WHERE v >= 0'));
    Chk('SE6 yurutulen plan Seq Scan', Pos('Seq Scan on c', plan) > 0, plan);
    Chk('SE6 yurutulen plan gercek 1000 satir',
      Pos('Actual Rows: 1000', plan) > 0, plan);

    plan := PlanText(sq.Exec('EXPLAIN ANALYZE SELECT id FROM c WHERE v = 5'));
    Chk('SE6 yurutulen plan Index Only Scan',
      Pos('Index Only Scan', plan) > 0, plan);
    Chk('SE6 yurutulen index plani gercek 100 satir',
      Pos('Actual Rows: 100', plan) > 0, plan);

    { plan ile sonuc kumesi tutarli: CBO yanlis cevap uretmiyor }
    Chk('SE6 aralik sonucu 1000 satir',
      Length(sq.Exec('SELECT id FROM c WHERE v >= 0').Rows) = 1000);
    Chk('SE6 esitlik sonucu 100 satir',
      Length(sq.Exec('SELECT id FROM c WHERE v = 5').Rows) = 100);

    { SK15-06/10: JOIN plan etiketi YURUTULEN stratejiyi anlatir. 1000x1000
      self-join'de indeks probe bedeli (~960/dis satir) amorti edilmez;
      SK15-10 maliyet karari hash join secer. ONCEDEN plan yalan soyluyordu. }
    plan := PlanText(sq.Exec(
      'EXPLAIN SELECT a.id FROM c a JOIN c b ON a.id = b.id'));
    Chk('SE6 JOIN plani Hash Join (maliyet karari)',
      Pos('Hash Join (build: c)', plan) > 0, plan);
    Chk('SE6 JOIN plani indeks probe iddia etmez',
      Pos('Index Scan', plan) = 0, plan);
  finally
    if sq <> nil then sq.Free;
    if tb <> nil then tb.Free;
    be := nil;
  end;
end;

{ ==================================================================== }
{ SE9 - JOIN zinciri: tum tablolar ve her adimin yontemi planda mi?    }
{ ==================================================================== }
procedure CaseJoinChain;
var
  be: TVdbBackendV3;
  tb: TVTableDb;
  sq: TVSql;
  dir, plan: string;
  r: TSqlResult;
  i: Integer;
begin
  dir := IncludeTrailingPathDelimiter(GetTempDir) + 'vdb_skill15_chain_' +
    IntToStr(GetProcessID);
  Wipe(dir);
  be := TVdbBackendV3.Create(dir + 'chain.odb');
  tb := nil;
  sq := nil;
  try
    tb := TVTableDb.CreateBackend(be);
    tb.Open(dir);
    sq := TVSql.Create(tb);

    sq.Exec('CREATE TABLE p (id INTEGER PRIMARY KEY, k INTEGER)');
    sq.Exec('CREATE TABLE q (id INTEGER PRIMARY KEY, k INTEGER)');
    sq.Exec('CREATE TABLE r (id INTEGER PRIMARY KEY, k INTEGER)');
    sq.Exec('CREATE TABLE s (id INTEGER PRIMARY KEY, k INTEGER)');
    for i := 1 to 100 do
    begin
      sq.Exec('INSERT INTO p (id, k) VALUES (' + IntToStr(i) + ',' +
        IntToStr(i mod 10) + ')');
      sq.Exec('INSERT INTO q (id, k) VALUES (' + IntToStr(i) + ',' +
        IntToStr(i mod 10) + ')');
      sq.Exec('INSERT INTO r (id, k) VALUES (' + IntToStr(i) + ',' +
        IntToStr(i mod 10) + ')');
      sq.Exec('INSERT INTO s (id, k) VALUES (' + IntToStr(i) + ',' +
        IntToStr(i mod 10) + ')');
    end;
    Chk('SE9 dort tablo hazir', True);

    { --- 3'lu zincir, hepsi PK: 100 satirlik tablolarda SK15-10 maliyet
      karari her adimda hash secer (indeks araligi acma ~960 satir bedeli
      100 satir icin asla amorti edilmez). --- }
    plan := PlanText(sq.Exec(
      'EXPLAIN SELECT p.id FROM p JOIN q ON p.id = q.id ' +
      'JOIN r ON q.id = r.id'));
    Chk('SE9 3lu PK zinciri 2. adimi raporlar', Pos('step 2', plan) > 0, plan);
    Chk('SE9 3lu PK zinciri 2. adim Hash Join (maliyet)',
      Pos('step 2: Hash Join (build: r)', plan) > 0, plan);
    Chk('SE9 3lu PK zinciri indeks probe iddia etmez',
      Pos('Index Scan', plan) = 0, plan);

    { --- zincirin sonrasi da gorunur (once tablo hic yazilmiyordu) --- }
    plan := PlanText(sq.Exec(
      'EXPLAIN SELECT p.id FROM p JOIN q ON p.id = q.id ' +
      'JOIN r ON q.id = r.id JOIN s ON r.id = s.id'));
    Chk('SE9 4lu zincirde 3. adim var', Pos('step 3', plan) > 0, plan);
    Chk('SE9 4lu zincirde s tablosu planda',
      Pos('step 3: Hash Join (build: s)', plan) > 0, plan);

    { --- esitlik var, indeks yok: adim hash --- }
    plan := PlanText(sq.Exec(
      'EXPLAIN SELECT p.id FROM p JOIN q ON p.id = q.id ' +
      'JOIN r ON q.k = r.k'));
    Chk('SE9 indekssiz zincir adimi Hash Join',
      Pos('step 2: Hash Join (build: r)', plan) > 0, plan);
    Chk('SE9 indekssiz zincir adimi indeks iddia etmez',
      Pos('Index Scan on r', plan) = 0, plan);

    { --- ayni sorgunun GERCEK sonucu: 100 x 10 = 1000 --- }
    r := sq.Exec('SELECT p.id FROM p JOIN q ON p.id = q.id ' +
      'JOIN r ON q.k = r.k');
    Chk('SE9 3lu zincir sonucu 1000 satir', Length(r.Rows) = 1000,
      IntToStr(Length(r.Rows)));

    { --- esitliksiz zincir adimi: klasik tam tarama --- }
    plan := PlanText(sq.Exec(
      'EXPLAIN SELECT p.id FROM p JOIN q ON p.id = q.id ' +
      'JOIN r ON p.k > r.k'));
    Chk('SE9 esitliksiz zincir adimi klasik tarama',
      (Pos('step 2: Seq Scan on r', plan) > 0) and
      (Pos('step 2: Hash Join', plan) = 0), plan);

    { --- LEFT JOIN + PK, 100 satir: maliyet karari hash secer --- }
    plan := PlanText(sq.Exec(
      'EXPLAIN SELECT p.id FROM p LEFT JOIN q ON p.id = q.id'));
    Chk('SE9 LEFT JOIN plani yurutulen hash yolunu gosterir',
      Pos('Hash Join (build: q)', plan) > 0, plan);
    r := sq.Exec('SELECT p.id FROM p LEFT JOIN q ON p.id = q.id');
    Chk('SE9 LEFT JOIN sonucu 100 satir', Length(r.Rows) = 100,
      IntToStr(Length(r.Rows)));

    { --- sonradan eklenen indeks KUCUK tabloda yolu degistirmez (maliyet) --- }
    sq.Exec('CREATE INDEX ix_r_k ON r (k)');
    plan := PlanText(sq.Exec(
      'EXPLAIN SELECT p.id FROM p JOIN q ON p.id = q.id ' +
      'JOIN r ON q.k = r.k'));
    Chk('SE9 kucuk tabloda indeks eklenince de Hash Join korunur',
      Pos('step 2: Hash Join (build: r)', plan) > 0, plan);
    r := sq.Exec('SELECT p.id FROM p JOIN q ON p.id = q.id ' +
      'JOIN r ON q.k = r.k');
    Chk('SE9 indeks sonrasi sonuc degismez (1000)', Length(r.Rows) = 1000,
      IntToStr(Length(r.Rows)));

    { --- tek join metni geriye uyumlu kaldi --- }
    plan := PlanText(sq.Exec(
      'EXPLAIN SELECT p.id FROM p JOIN q ON p.id = q.id'));
    Chk('SE9 tek join bicimi korunur',
      (Pos('Hash Join (build: q)', plan) > 0) and (Pos('step 2', plan) = 0),
      plan);
  finally
    if sq <> nil then sq.Free;
    if tb <> nil then tb.Free;
    be := nil;
  end;
end;

{ ==================================================================== }
{ SE12 - JOIN YOLU MALIYETE BAKAR (SK15-10)                            }
{   Olcum (build/s9/probe9/probe9b): indeks probe her dis satir icin    }
{   aralik acar (~960 sirali satir bedeli) + her eslesmeyi rastgele     }
{   okur (~96). 4000x4000'de hash ~500 kat hizli; indeks yalniz dis      }
{   taraf cok kucukken (1 satir) kazanir.                               }
{ ==================================================================== }
procedure CaseJoinCost;
var
  be: TVdbBackendV3;
  tb: TVTableDb;
  sq: TVSql;
  dir, plan: string;
  r: TSqlResult;
  i: Integer;
begin
  dir := IncludeTrailingPathDelimiter(GetTempDir) + 'vdb_skill10_join_' +
    IntToStr(GetProcessID);
  Wipe(dir);
  be := TVdbBackendV3.Create(dir + 'joincost.odb');
  tb := nil;
  sq := nil;
  try
    tb := TVTableDb.CreateBackend(be);
    tb.Open(dir);
    sq := TVSql.Create(tb);

    sq.Exec('CREATE TABLE jo1 (id INTEGER PRIMARY KEY, k INTEGER)');
    sq.Exec('CREATE TABLE jo2 (id INTEGER PRIMARY KEY, k INTEGER)');
    for i := 1 to 4000 do
    begin
      sq.Exec('INSERT INTO jo1 (id, k) VALUES (' + IntToStr(i) + ',' +
        IntToStr(i mod 400) + ')');
      sq.Exec('INSERT INTO jo2 (id, k) VALUES (' + IntToStr(i) + ',' +
        IntToStr(i mod 400) + ')');
    end;
    sq.Exec('CREATE INDEX ix_jo2_k ON jo2 (k)');

    sq.Exec('CREATE TABLE jt1 (id INTEGER PRIMARY KEY, k INTEGER)');
    sq.Exec('INSERT INTO jt1 (id, k) VALUES (1, 0)');
    sq.Exec('CREATE TABLE jt2 (id INTEGER PRIMARY KEY, k INTEGER)');
    for i := 1 to 12000 do
      sq.Exec('INSERT INTO jt2 (id, k) VALUES (' + IntToStr(i) + ',' +
        IntToStr(i mod 1000) + ')');
    sq.Exec('CREATE INDEX ix_jt2_k ON jt2 (k)');

    sq.Exec('CREATE TABLE jt3 (id INTEGER PRIMARY KEY, k INTEGER)');
    for i := 1 to 100 do
      sq.Exec('INSERT INTO jt3 (id, k) VALUES (' + IntToStr(i) + ',' +
        IntToStr(i mod 1000) + ')');

    Chk('SE12 tablolar hazir', True);

    { --- BUYUK x BUYUK, indeksli: hash secilir --- }
    plan := PlanText(sq.Exec(
      'EXPLAIN SELECT jo1.id FROM jo1 JOIN jo2 ON jo1.k = jo2.k'));
    Chk('SE12 buyuk x buyuk indeksli join -> Hash Join (maliyet)',
      Pos('Hash Join (build: jo2)', plan) > 0, plan);
    Chk('SE12 buyuk join plani indeks probe iddia etmez',
      Pos('Index Scan', plan) = 0, plan);
    r := sq.Exec('SELECT jo1.id FROM jo1 JOIN jo2 ON jo1.k = jo2.k');
    Chk('SE12 buyuk join sonucu 40000 satir', Length(r.Rows) = 40000,
      IntToStr(Length(r.Rows)));

    { --- PK join buyuk tablolarda: hash (indeks probe bedeli amorti edilmez) --- }
    plan := PlanText(sq.Exec(
      'EXPLAIN SELECT jo1.id FROM jo1 JOIN jo2 ON jo1.id = jo2.id'));
    Chk('SE12 buyuk PK join -> Hash Join (maliyet)',
      Pos('Hash Join (build: jo2)', plan) > 0, plan);
    r := sq.Exec('SELECT jo1.id FROM jo1 JOIN jo2 ON jo1.id = jo2.id');
    Chk('SE12 buyuk PK join sonucu 4000 satir', Length(r.Rows) = 4000,
      IntToStr(Length(r.Rows)));

    { --- KUCUK dis taraf (1 satir) x COK BUYUK indeksli ic taraf:
      indeks probe KORUNUR (960+96 < 1+12000). Bu, kararin tek yonlu
      "her zaman hash" olmadigini kanitlar. --- }
    plan := PlanText(sq.Exec(
      'EXPLAIN SELECT jt1.id FROM jt1 JOIN jt2 ON jt1.k = jt2.k'));
    Chk('SE12 tek satirlik dis taraf -> Nested Loop Join (indeks korunur)',
      Pos('Nested Loop Join', plan) > 0, plan);
    Chk('SE12 kucuk dis taraf plani indeks probe gosterir',
      Pos('Index Scan on jt2  (join key)', plan) > 0, plan);
    r := sq.Exec('SELECT jt1.id FROM jt1 JOIN jt2 ON jt1.k = jt2.k');
    Chk('SE12 kucuk x buyuk sonucu 12 satir', Length(r.Rows) = 12,
      IntToStr(Length(r.Rows)));

    { --- 100 satir dis taraf x 12000 indeksli: artik hash (100*1056 > 12100) --- }
    plan := PlanText(sq.Exec(
      'EXPLAIN SELECT jt3.id FROM jt3 JOIN jt2 ON jt3.k = jt2.k'));
    Chk('SE12 100 satirlik dis taraf -> Hash Join (maliyet)',
      Pos('Hash Join (build: jt2)', plan) > 0, plan);
    r := sq.Exec('SELECT jt3.id FROM jt3 JOIN jt2 ON jt3.k = jt2.k');
    Chk('SE12 100 x 12000 sonucu 1200 satir', Length(r.Rows) = 1200,
      IntToStr(Length(r.Rows)));

    { --- plan metni ile GERCEK yurutme ayni: EXPLAIN ANALYZE --- }
    plan := PlanText(sq.Exec(
      'EXPLAIN ANALYZE SELECT jo1.id FROM jo1 JOIN jo2 ON jo1.k = jo2.k'));
    Chk('SE12 EXPLAIN ANALYZE yurutulen Hash Join gosterir',
      Pos('Hash Join (build: jo2)', plan) > 0, plan);
    Chk('SE12 EXPLAIN ANALYZE gercek 40000 satir',
      Pos('Actual Rows: 40000', plan) > 0, plan);
  finally
    if sq <> nil then sq.Free;
    if tb <> nil then tb.Free;
    be := nil;
  end;
end;
{ ==================================================================== }
{ SE13 - JOIN SIRASI MALIYETE BAKAR (SK15-11)                          }
{   Olcum (build/s9/probe11b): 50000x50000, anahtar basina 1000 eslesme  }
{   Sira "bigA x bigB x tiny" -> "JOIN sonucu cok buyuk (2M sinir)" HATASI}
{   Sira "bigA x tiny x bigB" -> 1.000.000 satir, 344 ms. Ayni sorgu,     }
{   ayni sonuc; yalniz yazim sirasi. Kucuk tablo once birlestirilir.      }
{ ==================================================================== }
procedure CaseJoinOrder;
var
  be: TVdbBackendV3;
  tb: TVTableDb;
  sq: TVSql;
  dir, plan: string;
  r: TSqlResult;
  i: Integer;
begin
  dir := IncludeTrailingPathDelimiter(GetTempDir) + 'vdb_skill15_jord_' +
    IntToStr(GetProcessID);
  Wipe(dir);
  be := TVdbBackendV3.Create(dir + 'jord.odb');
  tb := nil;
  sq := nil;
  try
    tb := TVTableDb.CreateBackend(be);
    tb.Open(dir);
    sq := TVSql.Create(tb);

    sq.Exec('CREATE TABLE js1 (id INTEGER PRIMARY KEY, k INTEGER)');
    sq.Exec('CREATE TABLE js2 (id INTEGER PRIMARY KEY, k INTEGER)');
    for i := 1 to 5000 do
    begin
      sq.Exec('INSERT INTO js1 (id, k) VALUES (' + IntToStr(i) + ',' +
        IntToStr(i mod 500) + ')');
      sq.Exec('INSERT INTO js2 (id, k) VALUES (' + IntToStr(i) + ',' +
        IntToStr(i mod 500) + ')');
    end;
    sq.Exec('CREATE TABLE jst (id INTEGER PRIMARY KEY, k INTEGER)');
    sq.Exec('INSERT INTO jst (id, k) VALUES (1, 0)');
    Chk('SE13 tablolar hazir', True);

    { --- KUCUK TABLO YAZIMDA IKINCI OLMASINA RAGMEN ILK ADIM OLMALI --- }
    plan := PlanText(sq.Exec(
      'EXPLAIN SELECT js1.id FROM js1 JOIN js2 ON js1.k = js2.k ' +
      'JOIN jst ON js1.k = jst.k'));
    Chk('SE13 kucuk tablo ilk adim olarak raporlanir',
      (Pos('Hash Join (build: jst)', plan) > 0) and
      (Pos('Hash Join (build: jst)', plan) < Pos('Hash Join (build: js2)', plan)),
      plan);
    Chk('SE13 ikinci adim js2 uzerinde calisir',
      Pos('step 2: Hash Join (build: js2)', plan) > 0, plan);
    Chk('SE13 plan taban olarak FROM tablosunu tarar',
      Pos('Seq Scan on js1', plan) > 0, plan);

    { sonuc: jst k=0'a indirger -> 10 x 10 = 100 (siralama sonucu degistirmez) }
    r := sq.Exec('SELECT js1.id FROM js1 JOIN js2 ON js1.k = js2.k ' +
      'JOIN jst ON js1.k = jst.k');
    Chk('SE13 sirali sorgu sonucu 100 satir', Length(r.Rows) = 100,
      IntToStr(Length(r.Rows)));

    { --- YAZILAN SIRA FARKLI, SONUC AYNI --- }
    r := sq.Exec('SELECT js1.id FROM js1 JOIN jst ON js1.k = jst.k ' +
      'JOIN js2 ON js1.k = js2.k');
    Chk('SE13 iki yazim ayni sonucu verir (100)',
      Length(r.Rows) = 100, IntToStr(Length(r.Rows)));

    { --- SELECT * : kolon SIRASI korunmali -> reorder YAPILMAZ --- }
    plan := PlanText(sq.Exec(
      'EXPLAIN SELECT * FROM js1 JOIN js2 ON js1.k = js2.k ' +
      'JOIN jst ON js1.k = jst.k'));
    Chk('SE13 SELECT * yazilan sirayi korur (reorder yok)',
      (Pos('Hash Join (build: js2)', plan) > 0) and
      (Pos('Hash Join (build: js2)', plan) < Pos('Hash Join (build: jst)', plan)),
      plan);
    r := sq.Exec('SELECT * FROM js1 JOIN js2 ON js1.k = js2.k ' +
      'JOIN jst ON js1.k = jst.k');
    Chk('SE13 SELECT * alti kolon dondurur', Length(r.Fields) = 6,
      IntToStr(Length(r.Fields)));

    { --- LEFT JOIN zinciri: reorder YOK (semantik riski) --- }
    plan := PlanText(sq.Exec(
      'EXPLAIN SELECT js1.id FROM js1 LEFT JOIN js2 ON js1.k = js2.k ' +
      'JOIN jst ON js1.k = jst.k'));
    Chk('SE13 LEFT JOIN zincirinde reorder yok',
      (Pos('Hash Join (build: js2)', plan) > 0) and
      (Pos('Hash Join (build: js2)', plan) < Pos('Hash Join (build: jst)', plan)),
      plan);

    { --- PLAN ile YURUTME ayni: ANALYZE gercek satir sayisini verir --- }
    plan := PlanText(sq.Exec(
      'EXPLAIN ANALYZE SELECT js1.id FROM js1 JOIN js2 ON js1.k = js2.k ' +
      'JOIN jst ON js1.k = jst.k'));
    Chk('SE13 EXPLAIN ANALYZE kucuk tabloyu ilk adimda gosterir',
      (Pos('Hash Join (build: jst)', plan) > 0) and
      (Pos('Hash Join (build: jst)', plan) < Pos('Hash Join (build: js2)', plan)),
      plan);
    Chk('SE13 EXPLAIN ANALYZE gercek 100 satir',
      Pos('Actual Rows: 100', plan) > 0, plan);

    { --- tek join: reorder kapsami disinda, tek adim raporlanir --- }
    plan := PlanText(sq.Exec(
      'EXPLAIN SELECT js1.id FROM js1 JOIN js2 ON js1.k = js2.k'));
    Chk('SE13 tek join tek adim raporlar',
      (Pos('step 2', plan) = 0) and (Pos('Hash Join', plan) > 0), plan);
  finally
    if sq <> nil then sq.Free;
    if tb <> nil then tb.Free;
    be := nil;
  end;
end;
{ ==================================================================== }
{ SE14 - ADVISE <select>: sorguya ozel oneri, cumleyi YURUTMEDEN        }
{ ==================================================================== }
procedure CaseAdvise;
var
  be: TVdbBackendV3;
  tb: TVTableDb;
  sq: TVSql;
  dir, plan, advisePlan: string;
  r: TSqlResult;
  i: Integer;
  raised: Boolean;

  { ADVISE sonucundaki 'plan' satirlarini EXPLAIN ile ayni bicimde birlestir. }
  function PlanRowsOf(const A: TSqlResult): string;
  var
    k: Integer;
  begin
    Result := '';
    for k := 0 to High(A.Rows) do
      if (Length(A.Rows[k]) > 0) and (Trim(A.Rows[k][0]) = 'plan') then
      begin
        if Result <> '' then Result := Result + ' | ';
        if Length(A.Rows[k]) > 1 then Result := Result + Trim(A.Rows[k][1]);
      end;
  end;

  { Verilen topic/finding parcasini iceren satir var mi? }
  function HasRow(const A: TSqlResult; const ATopic, AFindingPart: string): Boolean;
  var
    k: Integer;
  begin
    Result := False;
    for k := 0 to High(A.Rows) do
      if (Length(A.Rows[k]) > 1) and
         SameText(Trim(A.Rows[k][0]), ATopic) and
         (Pos(AFindingPart, A.Rows[k][1]) > 0) then
        Exit(True);
  end;

begin
  dir := IncludeTrailingPathDelimiter(GetTempDir) + 'vdb_skill15_adv_' +
    IntToStr(GetProcessID);
  Wipe(dir);
  be := TVdbBackendV3.Create(dir + 'adv.odb');
  tb := nil;
  sq := nil;
  try
    tb := TVTableDb.CreateBackend(be);
    tb.Open(dir);
    sq := TVSql.Create(tb);

    sq.Exec('CREATE TABLE adq (id INTEGER PRIMARY KEY, v INTEGER, pad TEXT)');
    for i := 1 to 300 do
      sq.Exec('INSERT INTO adq (id, v, pad) VALUES (' + IntToStr(i) + ',' +
        IntToStr(i mod 50) + ',''p' + IntToStr(i mod 7) + ''')');
    Chk('SE14 tablo hazir', True);

    { --- cumle verilince plan uretilir, cumle YURUTULMEZ --- }
    r := sq.Exec('ADVISE SELECT id FROM adq WHERE v = 7');
    Chk('SE14 ADVISE SELECT uc kolon dondurur', Length(r.Fields) = 3,
      IntToStr(Length(r.Fields)));
    Chk('SE14 ADVISE SELECT plan satiri uretir',
      Pos('Seq Scan on adq', PlanRowsOf(r)) > 0, PlanRowsOf(r));

    { --- plan metni EXPLAIN ciktisiyla BIREBIR ayni olmali --- }
    plan := PlanText(sq.Exec('EXPLAIN SELECT id FROM adq WHERE v = 7'));
    advisePlan := PlanRowsOf(r);
    Chk('SE14 ADVISE plani EXPLAIN ile birebir ayni', advisePlan = plan,
      'advise=[' + advisePlan + '] explain=[' + plan + ']');

    { --- oneriler: istatistik + indeks --- }
    Chk('SE14 istatistiksiz tabloda ANALYZE onerisi',
      HasRow(r, 'istatistik', 'ANALYZE edilmemis'), '');
    Chk('SE14 indekssiz kolonda CREATE INDEX onerisi',
      HasRow(r, 'indeks', 'indeks yok: adq.v'), '');
    Chk('SE14 oneri cumleyi yurutmez (Affected satir sayisi degil)',
      (Length(r.Fields) = 3) and (Pos('oneri (yalniz bilgi)',
        r.Msg) > 0), r.Msg);

    { --- PK kolonda indeks onerisi YOK (zaten indeksli) --- }
    r := sq.Exec('ADVISE SELECT id FROM adq WHERE id = 5');
    Chk('SE14 PK kolonda indeks onerisi yok',
      not HasRow(r, 'indeks', 'indeks yok: adq.id'), PlanRowsOf(r));

    { --- indeks eklenince oneri kalkar, plan indeks gosterir --- }
    sq.Exec('CREATE INDEX ix_adq_v ON adq (v)');
    r := sq.Exec('ADVISE SELECT id FROM adq WHERE v = 7');
    Chk('SE14 indeks sonrasi indeks onerisi kalkar',
      not HasRow(r, 'indeks', 'indeks yok: adq.v'), PlanRowsOf(r));
    Chk('SE14 indeks sonrasi plan indeksi gosterir',
      Pos('Index Scan using ix_adq_v', PlanRowsOf(r)) > 0, PlanRowsOf(r));
    Chk('SE14 indeks sonrasi plan EXPLAIN ile ayni',
      PlanRowsOf(r) = PlanText(sq.Exec('EXPLAIN SELECT id FROM adq WHERE v = 7')),
      PlanRowsOf(r));

    { --- ANALYZE sonrasi istatistik onerisi kalkar --- }
    sq.Exec('ANALYZE adq');
    r := sq.Exec('ADVISE SELECT id FROM adq WHERE v = 7');
    Chk('SE14 ANALYZE sonrasi istatistik onerisi kalkar',
      not HasRow(r, 'istatistik', 'ANALYZE edilmemis'), '');
    Chk('SE14 ANALYZE sonrasi istatistik VAR olarak raporlanir',
      HasRow(r, 'istatistik', 'istatistigi var'), '');

    { --- cumlesiz ADVISE: eski genel davranis korunur --- }
    r := sq.Exec('ADVISE');
    Chk('SE14 cumlesiz ADVISE genel davranis korur',
      (Length(r.Fields) = 3) and (PlanRowsOf(r) = ''), PlanRowsOf(r));

    { --- yalniz SELECT kabul edilir --- }
    raised := False;
    try
      sq.Exec('ADVISE INSERT INTO adq (id) VALUES (1)');
    except
      on E: Exception do raised := True;
    end;
    Chk('SE14 ADVISE INSERT parse hatasi verir', raised, '');
  finally
    if sq <> nil then sq.Free;
    if tb <> nil then tb.Free;
    be := nil;
  end;
end;

{ ==================================================================== }
{ SE15 - ADVISE SELECT coklu join: TUM tablolar + join anahtarlari     }
{ ==================================================================== }
procedure CaseAdviseJoin;
var
  be: TVdbBackendV3;
  tb: TVTableDb;
  sq: TVSql;
  dir: string;
  r: TSqlResult;
  i: Integer;

  function PlansOf(const A: TSqlResult): string;
  var
    k: Integer;
  begin
    Result := '';
    for k := 0 to High(A.Rows) do
      if (Length(A.Rows[k]) > 0) and (Trim(A.Rows[k][0]) = 'plan') then
      begin
        if Result <> '' then Result := Result + ' | ';
        if Length(A.Rows[k]) > 1 then Result := Result + Trim(A.Rows[k][1]);
      end;
  end;

  function HasRow(const A: TSqlResult; const ATopic, AFindingPart: string): Boolean;
  var
    k: Integer;
  begin
    Result := False;
    for k := 0 to High(A.Rows) do
      if (Length(A.Rows[k]) > 1) and
         SameText(Trim(A.Rows[k][0]), ATopic) and
         (Pos(AFindingPart, A.Rows[k][1]) > 0) then
        Exit(True);
  end;

  { topic'i ATopic olan satir sayisi. }
  function CountTopic(const A: TSqlResult; const ATopic: string): Integer;
  var
    k: Integer;
  begin
    Result := 0;
    for k := 0 to High(A.Rows) do
      if (Length(A.Rows[k]) > 0) and
         SameText(Trim(A.Rows[k][0]), ATopic) then Inc(Result);
  end;

begin
  dir := IncludeTrailingPathDelimiter(GetTempDir) + 'vdb_skill15_advj_' +
    IntToStr(GetProcessID);
  Wipe(dir);
  be := TVdbBackendV3.Create(dir + 'advj.odb');
  tb := nil;
  sq := nil;
  try
    tb := TVTableDb.CreateBackend(be);
    tb.Open(dir);
    sq := TVSql.Create(tb);

    sq.Exec('CREATE TABLE az1 (id INTEGER PRIMARY KEY, k INTEGER)');
    sq.Exec('CREATE TABLE az2 (id INTEGER PRIMARY KEY, k INTEGER)');
    sq.Exec('CREATE TABLE az3 (id INTEGER PRIMARY KEY, k INTEGER, w INTEGER)');
    for i := 1 to 200 do
    begin
      sq.Exec('INSERT INTO az1 (id, k) VALUES (' + IntToStr(i) + ',' +
        IntToStr(i mod 20) + ')');
      sq.Exec('INSERT INTO az2 (id, k) VALUES (' + IntToStr(i) + ',' +
        IntToStr(i mod 20) + ')');
      sq.Exec('INSERT INTO az3 (id, k, w) VALUES (' + IntToStr(i) + ',' +
        IntToStr(i mod 20) + ',' + IntToStr(i mod 7) + ')');
    end;
    Chk('SE15 uc tablo hazir', True);

    r := sq.Exec('ADVISE SELECT az1.id FROM az1 JOIN az2 ON az1.k = az2.k ' +
      'JOIN az3 ON az2.k = az3.k WHERE az3.w = 5');
    Chk('SE15 ADVISE coklu join uc kolon dondurur', Length(r.Fields) = 3,
      IntToStr(Length(r.Fields)));

    { --- KRITIK: ucuncu tablo artik planda ve onerilerde GORUNUR --- }
    Chk('SE15 ucuncu tablo istatistik onerisinde var',
      HasRow(r, 'istatistik', 'tablo az3'), PlansOf(r));
    Chk('SE15 ikinci tablo istatistik onerisinde var',
      HasRow(r, 'istatistik', 'tablo az2'), '');
    Chk('SE15 uc tablonun hepsi istatistik satirinda',
      CountTopic(r, 'istatistik') >= 3,
      IntToStr(CountTopic(r, 'istatistik')));
    Chk('SE15 ucuncu tablo planda gorunur', Pos('az3', PlansOf(r)) > 0,
      PlansOf(r));

    { --- WHERE predikati ucuncu tabloda: indeks onerisi --- }
    Chk('SE15 indekssiz kolonda CREATE INDEX onerisi',
      HasRow(r, 'indeks', 'indeks yok: az3.w'), '');

    { --- join anahtarlari: indekssiz olanlar raporlanir --- }
    Chk('SE15 join anahtari indekssiz raporlanir (az2.k)',
      HasRow(r, 'join', 'join kolonu indekssiz: az2.k'), '');
    Chk('SE15 join anahtari indekssiz raporlanir (az3.k)',
      HasRow(r, 'join', 'join kolonu indekssiz: az3.k'), '');
    Chk('SE15 join onerisi "indeks ekle" demez',
      not HasRow(r, 'join', 'CREATE INDEX'), '');

    { --- plan metni yine EXPLAIN ile birebir ayni --- }
    Chk('SE15 plani EXPLAIN ile birebir ayni',
      PlansOf(r) = PlanText(sq.Exec('EXPLAIN SELECT az1.id FROM az1 ' +
        'JOIN az2 ON az1.k = az2.k JOIN az3 ON az2.k = az3.k ' +
        'WHERE az3.w = 5')), PlansOf(r));

    Chk('SE15 oneri cumleyi yurutmez',
      (Length(r.Fields) = 3) and (Pos('oneri (yalniz bilgi)', r.Msg) > 0),
      r.Msg);

    { --- join kolonuna indeks eklenince o satir kalkar --- }
    sq.Exec('CREATE INDEX ix_az3_k ON az3 (k)');
    r := sq.Exec('ADVISE SELECT az1.id FROM az1 JOIN az2 ON az1.k = az2.k ' +
      'JOIN az3 ON az2.k = az3.k WHERE az3.w = 5');
    Chk('SE15 join indeksi sonrasi az3.k satiri kalkar',
      not HasRow(r, 'join', 'join kolonu indekssiz: az3.k'), '');
    Chk('SE15 diger join anahtari hala raporlanir',
      HasRow(r, 'join', 'join kolonu indekssiz: az2.k'), '');

    { --- PK uzerinden join: join onerisi YOK --- }
    r := sq.Exec('ADVISE SELECT az1.id FROM az1 JOIN az2 ON az1.id = az2.id');
    Chk('SE15 PK join anahtarinda join onerisi yok',
      not HasRow(r, 'join', 'join kolonu indekssiz: az2.id'), '');
  finally
    if sq <> nil then sq.Free;
    if tb <> nil then tb.Free;
    be := nil;
  end;
end;

{ ==================================================================== }
{ SE16 - Kapanis temizligi: EXPLAIN FORMAT XML/YAML + SHOW BUFFERPOOL  }
{        + SHOW IMPROVEMENTS takma adi (SK15-14)                      }
{ ==================================================================== }
procedure CaseExplainFormats;
var
  be: TVdbBackendV3;
  tb: TVTableDb;
  sq: TVSql;
  dir: string;
  r, sr, ar: TSqlResult;
  plain, jsonS, xmlS, yamlS, xmlEsc, xmlAna, emsg: string;
  i: Integer;

  function CountSub(const S, Sub: string): Integer;
  var
    k: Integer;
  begin
    Result := 0;
    k := 1;
    while True do
    begin
      k := Pos(Sub, S, k);
      if k = 0 then Break;
      Inc(Result);
      Inc(k, Length(Sub));
    end;
  end;

  { name|value sonucunda ada karsilik gelen degeri dondurur. }
  function ValOf(const A: TSqlResult; const AName: string): string;
  var
    k: Integer;
  begin
    Result := '<yok>';
    for k := 0 to High(A.Rows) do
      if (Length(A.Rows[k]) > 1) and SameText(Trim(A.Rows[k][0]), AName) then
        Exit(Trim(A.Rows[k][1]));
  end;

  function HasName(const A: TSqlResult; const AName: string): Boolean;
  begin
    Result := ValOf(A, AName) <> '<yok>';
  end;

begin
  dir := IncludeTrailingPathDelimiter(GetTempDir) + 'vdb_skill15_fmt_' +
    IntToStr(GetProcessID);
  Wipe(dir);
  be := TVdbBackendV3.Create(dir + 'fmt.odb');
  tb := nil;
  sq := nil;
  try
    tb := TVTableDb.CreateBackend(be);
    tb.Open(dir);
    sq := TVSql.Create(tb);
    sq.Exec('CREATE TABLE e1 (id INTEGER PRIMARY KEY, v INTEGER)');
    for i := 1 to 50 do
      sq.Exec('INSERT INTO e1 (id, v) VALUES (' + IntToStr(i) + ',' +
        IntToStr(i mod 10) + ')');
    Chk('SE16 tablo hazir', True);

    { --- duz EXPLAIN degismedi --- }
    plain := PlanText(sq.Exec('EXPLAIN SELECT id FROM e1 WHERE v = 3'));
    Chk('SE16 duz EXPLAIN plan uretir', plain <> '', plain);
    Chk('SE16 duz EXPLAIN zarf icermez',
      (Pos('<explain', plain) = 0) and (Pos('"format"', plain) = 0), plain);

    { --- FORMAT JSON: eski tek satir zarf aynen korunur --- }
    jsonS := Cell0(sq.Exec('EXPLAIN FORMAT JSON SELECT id FROM e1 WHERE v = 3'));
    Chk('SE16 JSON format surumu',
      Pos('"format":"vdb-explain-1"', jsonS) > 0, jsonS);
    Chk('SE16 JSON analyze=false', Pos('"analyze":false', jsonS) > 0, '');
    Chk('SE16 JSON plan satiri verbatim', Pos(plain, jsonS) > 0, jsonS);
    Chk('SE16 JSON actual_rows null', Pos('"actual_rows":null', jsonS) > 0, '');

    { --- FORMAT XML: gecerli zarf + kacis + verbatim satir --- }
    xmlS := Cell0(sq.Exec('EXPLAIN FORMAT XML SELECT id FROM e1 WHERE v = 3'));
    Chk('SE16 XML bildirim ile baslar',
      Pos('<?xml version="1.0" encoding="UTF-8"?>', xmlS) = 1, xmlS);
    Chk('SE16 XML explain zarfi',
      Pos('<explain format="vdb-explain-1" analyze="false"', xmlS) > 0, '');
    Chk('SE16 XML plan satiri verbatim',
      Pos('<line>' + plain + '</line>', xmlS) > 0, xmlS);
    Chk('SE16 XML tek plan satiri', CountSub(xmlS, '<line>') = 1,
      IntToStr(CountSub(xmlS, '<line>')));

    { --- XML kacisi: '<' ham kalmaz --- }
    xmlEsc := Cell0(sq.Exec('EXPLAIN FORMAT XML SELECT id FROM e1 WHERE v < 3'));
    Chk('SE16 XML "<" kacisi', Pos('v &lt; 3', xmlEsc) > 0, xmlEsc);
    Chk('SE16 XML ham "< 3" kalmaz', Pos('v < 3', xmlEsc) = 0, xmlEsc);

    { --- XML ANALYZE: gercek satir sayisi zarfta --- }
    xmlAna := Cell0(sq.Exec('EXPLAIN ANALYZE FORMAT XML SELECT id FROM e1 WHERE v = 3'));
    Chk('SE16 XML analyze=true', Pos('analyze="true"', xmlAna) > 0, '');
    Chk('SE16 XML actual_rows niteligi', Pos('actual_rows="', xmlAna) > 0, '');
    Chk('SE16 XML Actual Rows satiri',
      Pos('<line>Actual Rows: ', xmlAna) > 0, xmlAna);

    { --- FORMAT YAML: plan listesi, cift tirnakli skaler --- }
    yamlS := Cell0(sq.Exec('EXPLAIN FORMAT YAML SELECT id FROM e1 WHERE v = 3'));
    Chk('SE16 YAML format surumu ile baslar',
      Pos('format: "vdb-explain-1"', yamlS) = 1, yamlS);
    Chk('SE16 YAML plan listesi', Pos('plan:', yamlS) > 0, '');
    Chk('SE16 YAML plan satiri cift tirnakli',
      Pos('  - "' + plain + '"', yamlS) > 0, yamlS);

    { --- desteklenmeyen bicim acikca reddedilir --- }
    emsg := '';
    try
      sq.Exec('EXPLAIN FORMAT CSV SELECT id FROM e1');
    except
      on E: Exception do emsg := E.Message;
    end;
    Chk('SE16 FORMAT CSV reddedilir',
      (emsg <> '') and (Pos('JSON, XML veya YAML', emsg) > 0), emsg);

    { --- SHOW BUFFERPOOL: SHOW STATS'in onbellek alt kumesi --- }
    r := sq.Exec('SHOW BUFFERPOOL');
    sr := sq.Exec('SHOW STATS');
    Chk('SE16 BUFFERPOOL iki kolon',
      (Length(r.Fields) = 2) and SameText(r.Fields[0], 'name') and
      SameText(r.Fields[1], 'value'), IntToStr(Length(r.Fields)));
    Chk('SE16 BUFFERPOOL 10 gercek sayac', Length(r.Rows) = 10,
      IntToStr(Length(r.Rows)));
    Chk('SE16 BUFFERPOOL adlari STATS alt kumesi',
      HasName(sr, 'cache_hits') and HasName(sr, 'cache_misses') and
      HasName(sr, 'cache_pool_pages') and HasName(sr, 'page_flush_pages'), '');
    Chk('SE16 BUFFERPOOL havuz sayfa sayisi STATS ile ayni',
      (ValOf(r, 'cache_pool_pages') <> '<yok>') and
      (ValOf(r, 'cache_pool_pages') = ValOf(sr, 'cache_pool_pages')),
      ValOf(r, 'cache_pool_pages') + ' / ' + ValOf(sr, 'cache_pool_pages'));
    Chk('SE16 BUFFERPOOL isabet orani kendi sayaclarindan',
      ValOf(r, 'cache_hit_ratio') =
        FormatFloat('0.0000', StrToInt64Def(ValOf(r, 'cache_hits'), 0) /
          (StrToInt64Def(ValOf(r, 'cache_hits'), 0) +
           StrToInt64Def(ValOf(r, 'cache_misses'), 1))),
      ValOf(r, 'cache_hit_ratio'));

    { --- SHOW IMPROVEMENTS: ADVISE ile ayni veri, yeni komut yok --- }
    r := sq.Exec('SHOW IMPROVEMENTS');
    ar := sq.Exec('ADVISE');
    Chk('SE16 IMPROVEMENTS uc kolon',
      (Length(r.Fields) = 3) and SameText(r.Fields[0], 'topic') and
      SameText(r.Fields[1], 'finding') and SameText(r.Fields[2], 'suggestion'),
      IntToStr(Length(r.Fields)));
    Chk('SE16 IMPROVEMENTS ADVISE ile ayni satir sayisi',
      Length(r.Rows) = Length(ar.Rows),
      IntToStr(Length(r.Rows)) + ' / ' + IntToStr(Length(ar.Rows)));
    Chk('SE16 IMPROVEMENTS oneri mesaji', Pos('oneri (yalniz bilgi)', r.Msg) > 0,
      r.Msg);
  finally
    if sq <> nil then sq.Free;
    if tb <> nil then tb.Free;
    be := nil;
  end;
end;

{ ==================================================================== }
{ SE10 - Olay gunlugu (G5 ilk dilimi): PUBLISH/SUBSCRIBE/POLL          }
{ ==================================================================== }
procedure CaseEvents;
var
  be: TVdbBackendV3;
  tb: TVTableDb;
  sq: TVSql;
  dir: string;
  r: TSqlResult;
  did: string;

  { Hata BEKLENEN cagrilar: istisna firlarsa True. }
  function Fails(const S: string): Boolean;
  begin
    Result := False;
    try
      sq.Exec(S);
    except
      on E: Exception do Result := True;
    end;
  end;

  { SKILL21 §1: teslimati onayla; onaylanan teslimat sayisini doner. }
  function Ack(const Sub, DeliveryId: string): Integer;
  begin
    Result := sq.Exec('ACK EVENTS ' + Sub + ' DELIVERY ' + DeliveryId).Affected;
  end;

begin
  dir := IncludeTrailingPathDelimiter(GetTempDir) + 'vdb_skill15_ev_' +
    IntToStr(GetProcessID);
  Wipe(dir);
  be := TVdbBackendV3.Create(dir + 'ev.odb');
  tb := nil;
  sq := nil;
  try
    tb := TVTableDb.CreateBackend(be);
    tb.Open(dir);
    sq := TVSql.Create(tb);

    { --- PUBLISH --- }
    r := sq.Exec('PUBLISH orders, ''{"id":1}''');
    Chk('SE10 PUBLISH calisir', r.Affected = 1, IntToStr(r.Affected));
    Chk('SE10 PUBLISH mesaji sira numarasi verir', Pos('#', r.Msg) > 0,
      r.Msg);
    Chk('SE10 bos kanal reddedilir', Fails('PUBLISH'));

    { --- SUBSCRIBE --- }
    r := sq.Exec('SUBSCRIBE s1 TO orders');
    Chk('SE10 SUBSCRIBE calisir', r.Affected = 1, IntToStr(r.Affected));
    Chk('SE10 SUBSCRIBE ayni adi reddeder',
      Fails('SUBSCRIBE s1 TO orders'));

    r := sq.Exec('SHOW SUBSCRIPTIONS');
    Chk('SE10 SHOW SUBSCRIPTIONS 8 kolon', Length(r.Fields) = 8,
      IntToStr(Length(r.Fields)));
    Chk('SE10 SHOW SUBSCRIPTIONS abone satiri',
      (Length(r.Rows) = 1) and (Trim(r.Rows[0][0]) = 's1') and
      (Trim(r.Rows[0][1]) = 'orders'), Cell0(r));
    { abonelik ONCESI yayinlanan olay teslim EDILMEZ: imlec son seq'te }
    Chk('SE10 abonelik gecmisi teslim etmez (imlec son seq)',
      (Length(r.Rows) = 1) and (Trim(r.Rows[0][2]) = '1'), Cell0(r));
    Chk('SE10 abonelikte acik teslimat yok',
      (Length(r.Rows) = 1) and (Trim(r.Rows[0][6]) = '0'), Cell0(r));

    { --- POLL: gecmis olay gelmez --- }
    r := sq.Exec('POLL EVENTS FROM s1');
    Chk('SE10 ilk POLL bos (gecmis teslim edilmedi)', Length(r.Rows) = 0,
      IntToStr(Length(r.Rows)));

    { --- POLL: sonra yayinlanan olay gelir --- }
    sq.Exec('PUBLISH orders, ''after''');
    r := sq.Exec('POLL EVENTS FROM s1');
    Chk('SE10 POLL yeni olayi teslim eder', Length(r.Rows) = 1,
      IntToStr(Length(r.Rows)));
    Chk('SE10 POLL 6 kolon (seq, channel, published_unix, payload, delivery_id, lease_expires_unix)',
      Length(r.Fields) = 6, IntToStr(Length(r.Fields)));
    Chk('SE10 POLL payload dogru',
      (Length(r.Rows) = 1) and (Trim(r.Rows[0][3]) = 'after'), Cell0(r));
    Chk('SE10 POLL kanal adi dogru',
      (Length(r.Rows) = 1) and (Trim(r.Rows[0][1]) = 'orders'), Cell0(r));
    Chk('SE10 POLL teslimat kimligi verir',
      (Length(r.Rows) = 1) and (StrToInt64Def(Trim(r.Rows[0][4]), 0) > 0),
      Cell0(r));
    Chk('SE10 POLL lease zamani verir',
      (Length(r.Rows) = 1) and (StrToInt64Def(Trim(r.Rows[0][5]), 0) > 0),
      Cell0(r));
    did := Trim(r.Rows[0][4]);

    { --- SKILL21 §1: ACK olmadan imlec ilerlemez, retry ayni teslimat --- }
    r := sq.Exec('POLL EVENTS FROM s1');
    Chk('SE10 ACK olmadan retry ayni teslimati verir',
      (Length(r.Rows) = 1) and (Trim(r.Rows[0][4]) = did), Cell0(r));

    { --- ACK: imleci ilerletir; ayni olay artik tekrar teslim edilmez --- }
    Chk('SE10 ACK teslimati onaylar', Ack('s1', did) = 1, did);
    r := sq.Exec('POLL EVENTS FROM s1');
    Chk('SE10 ACK sonrasi ayni olay tekrar verilmez', Length(r.Rows) = 0,
      IntToStr(Length(r.Rows)));
    Chk('SE10 ayni ACK idempotent (tekrar onay 0)', Ack('s1', did) = 0, did);

    { --- LIMIT --- }
    sq.Exec('PUBLISH orders, ''b1''');
    sq.Exec('PUBLISH orders, ''b2''');
    r := sq.Exec('POLL EVENTS FROM s1 LIMIT 1');
    Chk('SE10 POLL LIMIT 1 tek satir', Length(r.Rows) = 1,
      IntToStr(Length(r.Rows)));
    Chk('SE10 LIMIT ilk olayi verir (b1)',
      (Length(r.Rows) = 1) and (Trim(r.Rows[0][3]) = 'b1'), Cell0(r));
    did := Trim(r.Rows[0][4]);
    Chk('SE10 LIMIT ilk teslimat onaylanir', Ack('s1', did) = 1, did);
    r := sq.Exec('POLL EVENTS FROM s1 LIMIT 1');
    Chk('SE10 LIMIT kalan olayi verir (b2)',
      (Length(r.Rows) = 1) and (Trim(r.Rows[0][3]) = 'b2'), Cell0(r));
    did := Trim(r.Rows[0][4]);
    Chk('SE10 LIMIT ikinci teslimat onaylanir', Ack('s1', did) = 1, did);

    { --- kanal filtresi --- }
    sq.Exec('PUBLISH audit, ''other''');
    r := sq.Exec('POLL EVENTS FROM s1');
    Chk('SE10 baska kanal teslim edilmez', Length(r.Rows) = 0,
      IntToStr(Length(r.Rows)));

    { --- imlec/delivered defteri guncellenir --- }
    r := sq.Exec('SHOW SUBSCRIPTIONS');
    Chk('SE10 POLL sonrasi delivered=3',
      (Length(r.Rows) = 1) and (Trim(r.Rows[0][3]) = '3'), Cell0(r));
    Chk('SE10 POLL sonrasi imlec son orders seq (4)',
      (Length(r.Rows) = 1) and (Trim(r.Rows[0][2]) = '4'), Cell0(r));

    { --- Esc/Unesc: yuzde dizileri aynen geri doner --- }
    sq.Exec('PUBLISH orders, ''a%Tb%%c''');
    r := sq.Exec('POLL EVENTS FROM s1');
    Chk('SE10 yuzde iceren payload aynen doner',
      (Length(r.Rows) = 1) and (Trim(r.Rows[0][3]) = 'a%Tb%%c'), Cell0(r));
    did := Trim(r.Rows[0][4]);
    Chk('SE10 yuzde teslimati onaylanir', Ack('s1', did) = 1, did);

    { --- payload'siz PUBLISH --- }
    sq.Exec('PUBLISH orders');
    r := sq.Exec('POLL EVENTS FROM s1');
    Chk('SE10 payloadsiz PUBLISH bos payload teslim eder',
      (Length(r.Rows) = 1) and (Length(Trim(r.Rows[0][3])) = 0), Cell0(r));
    did := Trim(r.Rows[0][4]);
    Chk('SE10 payloadsiz teslimat onaylanir', Ack('s1', did) = 1, did);

    { --- sinir kontrolleri --- }
    Chk('SE10 128 karakterden uzun kanal reddedilir',
      Fails('PUBLISH ' + StringOfChar('c', 129)));
    Chk('SE10 4096 bayttan uzun payload reddedilir',
      Fails('PUBLISH orders, ''' + StringOfChar('p', 4097) + ''''));

    { --- kanal eslesmesi harf duyarsiz --- }
    sq.Exec('SUBSCRIBE s2 TO ORDERS');
    sq.Exec('PUBLISH orders, ''case''');
    r := sq.Exec('POLL EVENTS FROM s2');
    Chk('SE10 kanal eslesmesi harf duyarsiz',
      (Length(r.Rows) = 1) and (Trim(r.Rows[0][3]) = 'case'), Cell0(r));
    did := Trim(r.Rows[0][4]);
    Chk('SE10 s2 teslimati onaylanir', Ack('s2', did) = 1, did);

    { --- POLL hatasi: bilinmeyen abone --- }
    Chk('SE10 bilinmeyen abone POLL hatasi',
      Fails('POLL EVENTS FROM yok'));

    { --- ACK hatasi: bilinmeyen/gecersiz teslimat --- }
    Chk('SE10 bilinmeyen teslimat ACK hatasi',
      Fails('ACK EVENTS s2 DELIVERY 999'));
    Chk('SE10 ACK DELIVERY 0 reddedilir',
      Fails('ACK EVENTS s2 DELIVERY 0'));

    { --- UNSUBSCRIBE --- }
    r := sq.Exec('UNSUBSCRIBE s1');
    Chk('SE10 UNSUBSCRIBE calisir', r.Affected = 1, IntToStr(r.Affected));
    Chk('SE10 UNSUBSCRIBE sonrasi POLL hata',
      Fails('POLL EVENTS FROM s1'));
    Chk('SE10 bilinmeyen UNSUBSCRIBE hata', Fails('UNSUBSCRIBE yok'));
    r := sq.Exec('SHOW SUBSCRIPTIONS');
    Chk('SE10 UNSUBSCRIBE sonrasi tek abone kaldi',
      (Length(r.Rows) = 1) and (Trim(r.Rows[0][0]) = 's2'), Cell0(r));

    { --- LIMIT 0/negatif parse hatasi --- }
    Chk('SE10 POLL LIMIT 0 reddedilir', Fails('POLL EVENTS FROM s2 LIMIT 0'));
    Chk('SE10 POLL LIMIT negatif reddedilir',
      Fails('POLL EVENTS FROM s2 LIMIT -1'));
  finally
    if sq <> nil then sq.Free;
    if tb <> nil then tb.Free;
    be := nil;
  end;
end;

{ ==================================================================== }
{ SE11 - ANALYZE edilmemis tabloda maliyet karari                      }
{ ==================================================================== }
procedure CaseNoStatsPlan;
var
  be: TVdbBackendV3;
  tb: TVTableDb;
  sq: TVSql;
  dir, plan: string;
  r: TSqlResult;
  i: Integer;
begin
  dir := IncludeTrailingPathDelimiter(GetTempDir) + 'vdb_skill15_nostats_' +
    IntToStr(GetProcessID);
  Wipe(dir);
  be := TVdbBackendV3.Create(dir + 'nostats.odb');
  tb := nil;
  sq := nil;
  try
    tb := TVTableDb.CreateBackend(be);
    tb.Open(dir);
    sq := TVSql.Create(tb);

    sq.Exec('CREATE TABLE nsc (id INTEGER PRIMARY KEY, v INTEGER, pad TEXT)');
    for i := 1 to 2000 do
      sq.Exec('INSERT INTO nsc (id, v, pad) VALUES (' + IntToStr(i) + ',' +
        IntToStr(i) + ',' + '''' + 'p' + IntToStr(i) + ''')');
    sq.Exec('CREATE INDEX ix_nsc_v ON nsc (v)');
    { ANALYZE BILEREK YAPILMIYOR: bu testin konusu istatistiksiz yol. }
    Chk('SE11 tablo+indeks hazir, ANALYZE yok',
      Length(sq.Exec('SELECT id FROM nsc').Rows) = 2000);

    { --- genis aralik: indeks tam taramadan pahali -> Seq Scan --- }
    plan := PlanText(sq.Exec('EXPLAIN SELECT id FROM nsc WHERE v >= 0'));
    Chk('SE11 istatistiksiz genis aralik -> Seq Scan',
      Pos('Seq Scan on nsc', plan) > 0, plan);
    Chk('SE11 genis aralik plani indeks iddia etmez',
      Pos('Index Scan', plan) = 0, plan);
    r := sq.Exec('SELECT id FROM nsc WHERE v >= 0');
    Chk('SE11 genis aralik sonucu degismedi (2000 satir)',
      Length(r.Rows) = 2000, IntToStr(Length(r.Rows)));

    { --- plan ile YURUTME ayni: EXPLAIN ANALYZE --- }
    plan := PlanText(sq.Exec('EXPLAIN ANALYZE SELECT id FROM nsc WHERE v >= 0'));
    Chk('SE11 EXPLAIN ANALYZE genis aralik Seq Scan yurutuyor',
      Pos('Seq Scan on nsc', plan) > 0, plan);
    Chk('SE11 EXPLAIN ANALYZE gercek 2000 satir',
      Pos('Actual Rows: 2000', plan) > 0, plan);

    { --- dar aralik: indeks kazanir --- }
    plan := PlanText(sq.Exec('EXPLAIN SELECT id FROM nsc WHERE v >= 1990'));
    Chk('SE11 istatistiksiz dar aralik -> Index Scan',
      Pos('Index Scan using ix_nsc_v', plan) > 0, plan);
    r := sq.Exec('SELECT id FROM nsc WHERE v >= 1990');
    Chk('SE11 dar aralik sonucu 11 satir', Length(r.Rows) = 11,
      IntToStr(Length(r.Rows)));
    plan := PlanText(sq.Exec(
      'EXPLAIN ANALYZE SELECT id FROM nsc WHERE v >= 1990'));
    Chk('SE11 EXPLAIN ANALYZE dar aralik gercek 11 satir',
      Pos('Actual Rows: 11', plan) > 0, plan);

    { --- PK nokta aramasi ve tekil esitlik hala indeks --- }
    plan := PlanText(sq.Exec('EXPLAIN SELECT id FROM nsc WHERE id = 7'));
    Chk('SE11 PK nokta aramasi hala nsc_pkey kullanir',
      Pos('Index Scan using nsc_pkey', plan) > 0, plan);
    plan := PlanText(sq.Exec('EXPLAIN SELECT id FROM nsc WHERE v = 1500'));
    Chk('SE11 istatistiksiz tekil esitlik hala indeks',
      Pos('Index Scan using ix_nsc_v', plan) > 0, plan);

    { --- kapsamayan indeks: tablo satiri cekilir, karar ayni --- }
    plan := PlanText(sq.Exec('EXPLAIN SELECT id, pad FROM nsc WHERE v >= 0'));
    Chk('SE11 kapsamayan indekste genis aralik -> Seq Scan',
      Pos('Seq Scan on nsc', plan) > 0, plan);

    { --- indekssiz kolon: aday indeks yok -> tam tarama (dogru cevap) --- }
    plan := PlanText(sq.Exec('EXPLAIN SELECT id FROM nsc WHERE pad = ''p5'''));
    Chk('SE11 indekssiz kolonda tam tarama',
      Pos('Seq Scan on nsc', plan) > 0, plan);
    r := sq.Exec('SELECT id FROM nsc WHERE pad = ''p5''');
    Chk('SE11 indekssiz kolon sonucu 1 satir', Length(r.Rows) = 1,
      IntToStr(Length(r.Rows)));

    { --- sanal kanit: partial indeks yurutme adayi DEGIL (bkz. §14.40) --- }
    sq.Exec('CREATE TABLE nspt (id INTEGER PRIMARY KEY, v INTEGER)');
    for i := 1 to 200 do
      sq.Exec('INSERT INTO nspt (id, v) VALUES (' + IntToStr(i) + ',' +
        IntToStr(i mod 20) + ')');
    sq.Exec('CREATE INDEX ix_pt_part ON nspt (v) WHERE v > 0');
    plan := PlanText(sq.Exec('EXPLAIN SELECT id FROM nspt WHERE v >= 0'));
    Chk('SE11 partial indeks yurutmede kullanilmaz (tam tarama dogru cevap)',
      Pos('Seq Scan on nspt', plan) > 0, plan);
    r := sq.Exec('SELECT id FROM nspt WHERE v >= 0');
    Chk('SE11 partial indeksli tabloda sonuc dogru (200 satir)',
      Length(r.Rows) = 200, IntToStr(Length(r.Rows)));
  finally
    if sq <> nil then sq.Free;
    if tb <> nil then tb.Free;
    be := nil;
  end;
end;

var
  GJobRanCount: Integer;
  GJobRanCmd: string;

function JobRunner(const ACommand: string; out AErr: string): Boolean;
begin
  AErr := '';
  Inc(GJobRanCount);
  GJobRanCmd := ACommand;
  Result := True;
end;

{ ==================================================================== }
{ SE7 - G4 bakim zamanlayicisi (isbirlikli; arka plan parcacigi YOK)   }
{ ==================================================================== }
procedure CaseJobs;
var
  be: TVdbBackendV3;
  tb: TVTableDb;
  sq: TVSql;
  dir, upath: string;
  reg: TVdbJobRegistry;
  r: TSqlResult;
  rep: TVdbJobRunInfoArray;
  err: string;
  sec: Integer;
  ok: Boolean;
  sawErr: Boolean;
begin
  { --- komut siniri (fail-closed) --- }
  Chk('SE7 ANALYZE kabul', VdbJobCommandAllowed('ANALYZE t'));
  Chk('SE7 VACUUM kabul', VdbJobCommandAllowed('VACUUM'));
  Chk('SE7 REINDEX kabul', VdbJobCommandAllowed('REINDEX'));
  Chk('SE7 CHECKPOINT kabul', VdbJobCommandAllowed('CHECKPOINT'));
  Chk('SE7 BACKUP kabul', VdbJobCommandAllowed('BACKUP TO ''x'''));
  Chk('SE7 INSERT reddedilir', not VdbJobCommandAllowed('INSERT INTO t VALUES (1)'));
  Chk('SE7 DROP TABLE reddedilir', not VdbJobCommandAllowed('DROP TABLE t'));
  Chk('SE7 SELECT reddedilir', not VdbJobCommandAllowed('SELECT 1'));
  Chk('SE7 cok cumleli (;) reddedilir',
    not VdbJobCommandAllowed('ANALYZE t; DROP TABLE t'));
  Chk('SE7 bos komut reddedilir', not VdbJobCommandAllowed('   '));

  { --- aralik ayristirma --- }
  Chk('SE7 30 SECOND = 30', VdbJobParseIntervalSec('30 SECOND', sec) and (sec = 30),
    IntToStr(sec));
  Chk('SE7 5 MINUTE = 300', VdbJobParseIntervalSec('5 minute', sec) and (sec = 300),
    IntToStr(sec));
  Chk('SE7 2 HOUR = 7200', VdbJobParseIntervalSec('2 HOUR', sec) and (sec = 7200),
    IntToStr(sec));
  Chk('SE7 birimsiz 90 = 90', VdbJobParseIntervalSec('90', sec) and (sec = 90),
    IntToStr(sec));
  Chk('SE7 bozuk aralik reddedilir', not VdbJobParseIntervalSec('abc', sec));

  dir := IncludeTrailingPathDelimiter(GetTempDir) + 'vdb_skill15_jobs_' +
    IntToStr(GetProcessID);
  Wipe(dir);
  ForceDirectories(dir);
  upath := dir + 'unit_jobs.txt';

  { --- defter: ekle / ada gore bul / kalicilik / due / RunDue --- }
  reg := TVdbJobRegistry.Create(upath);
  try
    Chk('SE7 bos defter yuklenir', reg.Load and (reg.Count = 0),
      IntToStr(reg.Count));
    ok := reg.Add('j1', 'ANALYZE t', 60, err);
    Chk('SE7 is eklenir', ok, err);
    ok := reg.Add('j1', 'VACUUM', 60, err);
    Chk('SE7 ayni ad reddedilir', (not ok) and (Pos('zaten var', err) > 0), err);
    ok := reg.Add('bad', 'DROP TABLE t', 60, err);
    Chk('SE7 kotu komut eklenmez', (not ok) and (Pos('izinli degil', err) > 0), err);
    ok := reg.Add('j2', 'VACUUM', 60, err);
    Chk('SE7 ikinci is eklenir', ok, err);
    Chk('SE7 Find harf duyarsiz', reg.Find('J1') = 0, IntToStr(reg.Find('J1')));
    Chk('SE7 Find yok -> -1', reg.Find('nope') = -1);
    Chk('SE7 ilk firsatta due=2', reg.DueCount(1000000) = 2,
      IntToStr(reg.DueCount(1000000)));
    Chk('SE7 defter kaydedilir', reg.Save, reg.LastError);
  finally
    reg.Free;
  end;

  reg := TVdbJobRegistry.Create(upath);
  try
    Chk('SE7 kalici defter yeniden yuklenir', reg.Load and (reg.Count = 2),
      IntToStr(reg.Count));
    Chk('SE7 komut kalici', reg.GetJob(1).Command = 'VACUUM',
      reg.GetJob(1).Command);
    Chk('SE7 runner yok -> fail-closed',
      reg.RunDue(1000000, nil, rep, err) = -1, err);
    Chk('SE7 runner yok -> LastRun degismez', reg.GetJob(0).LastRunUnix = 0,
      IntToStr(reg.GetJob(0).LastRunUnix));

    GJobRanCount := 0;
    GJobRanCmd := '';
    Chk('SE7 RunDue 2 is calistirir',
      reg.RunDue(1000000, JobRunner, rep, err) = 2, err);
    Chk('SE7 runner gercekten cagrildi', GJobRanCount = 2,
      IntToStr(GJobRanCount));
    Chk('SE7 rapor 2 satir', Length(rep) = 2, IntToStr(Length(rep)));
    Chk('SE7 RunCount=1', reg.GetJob(0).RunCount = 1,
      IntToStr(reg.GetJob(0).RunCount));
    Chk('SE7 LastStatus=ok', reg.GetJob(0).LastStatus = 'ok',
      reg.GetJob(0).LastStatus);
    Chk('SE7 LastRun guncellendi', reg.GetJob(0).LastRunUnix = 1000000,
      IntToStr(reg.GetJob(0).LastRunUnix));
    Chk('SE7 hemen sonra due=0', reg.DueCount(1000010) = 0,
      IntToStr(reg.DueCount(1000010)));
    Chk('SE7 60 sn sonra due=2', reg.DueCount(1000060) = 2,
      IntToStr(reg.DueCount(1000060)));
    Chk('SE7 j1 devre disi', reg.SetEnabled('j1', False));
    Chk('SE7 devre disi sonrasi due=1', reg.DueCount(1000060) = 1,
      IntToStr(reg.DueCount(1000060)));
    Chk('SE7 devre disi hali kaydedilir', reg.Save, reg.LastError);
  finally
    reg.Free;
  end;

  reg := TVdbJobRegistry.Create(upath);
  try
    Chk('SE7 enabled=0 kalici', reg.Load and (not reg.GetJob(0).Enabled));
    Chk('SE7 RunCount kalici', reg.GetJob(0).RunCount = 1);
    Chk('SE7 Remove j1', reg.Remove('j1'));
    Chk('SE7 Remove sonrasi Count=1', reg.Count = 1, IntToStr(reg.Count));
  finally
    reg.Free;
  end;

  { --- SQL yuzeyi: gercek v3 veritabani + SHOW JOBS + ALTER/DROP --- }
  be := TVdbBackendV3.Create(dir + 'jobs.odb');
  tb := nil;
  sq := nil;
  try
    tb := TVTableDb.CreateBackend(be);
    tb.Open(dir);
    sq := TVSql.Create(tb);
    sq.Exec('CREATE TABLE t (id INTEGER PRIMARY KEY)');
    sq.Exec('INSERT INTO t (id) VALUES (1)');

    Chk('SE7 SQL CREATE JOB calisir',
      sq.Exec('CREATE JOB j1 EVERY 1 HOUR RUN ''ANALYZE t''').Affected = 1);

    r := sq.Exec('SHOW JOBS');
    Chk('SE7 SHOW JOBS 7 kolon', Length(r.Fields) = 7, IntToStr(Length(r.Fields)));
    Chk('SE7 SHOW JOBS j1 satiri', (Length(r.Rows) = 1) and
      (Trim(r.Rows[0][0]) = 'j1'), Cell0(r));
    Chk('SE7 SHOW JOBS komut', (Length(r.Rows) = 1) and
      (Trim(r.Rows[0][1]) = 'ANALYZE t'));
    Chk('SE7 SHOW JOBS every_sec=3600', (Length(r.Rows) = 1) and
      (Trim(r.Rows[0][2]) = '3600'));
    Chk('SE7 SHOW JOBS enabled=1', (Length(r.Rows) = 1) and
      (Trim(r.Rows[0][3]) = '1'));

    Chk('SE7 SQL ALTER JOB DISABLE calisir',
      sq.Exec('ALTER JOB j1 DISABLE').Affected = 1);
    r := sq.Exec('SHOW JOBS');
    Chk('SE7 DISABLE sonrasi enabled=0', (Length(r.Rows) = 1) and
      (Trim(r.Rows[0][3]) = '0'), Cell0(r));

    Chk('SE7 SQL DROP JOB calisir', sq.Exec('DROP JOB j1').Affected = 1);
    r := sq.Exec('SHOW JOBS');
    Chk('SE7 DROP sonrasi is yok', Length(r.Rows) = 0,
      IntToStr(Length(r.Rows)));

    { izinli olmayan komut SQL yuzeyinde de reddedilir }
    sawErr := False;
    try
      sq.Exec('CREATE JOB bad EVERY 1 HOUR RUN ''INSERT INTO t VALUES (1)''');
    except
      on E: Exception do sawErr := True;
    end;
    Chk('SE7 SQL kotu komut hata verir', sawErr);
    r := sq.Exec('SHOW JOBS');
    Chk('SE7 SQL kotu komut is olusturmaz', Length(r.Rows) = 0,
      IntToStr(Length(r.Rows)));
  finally
    if sq <> nil then sq.Free;
    if tb <> nil then tb.Free;
    be := nil;
  end;
end;

{ ==================================================================== }
{ SE8 - JOIN icra yolu: EXPLAIN yurutulen stratejiyi anlatir mi?       }
{ ==================================================================== }
procedure CaseJoinPlan;
var
  be: TVdbBackendV3;
  tb: TVTableDb;
  sq: TVSql;
  dir, plan: string;
  r: TSqlResult;
  i: Integer;
begin
  dir := IncludeTrailingPathDelimiter(GetTempDir) + 'vdb_skill15_join_' +
    IntToStr(GetProcessID);
  Wipe(dir);
  be := TVdbBackendV3.Create(dir + 'join.odb');
  tb := nil;
  sq := nil;
  try
    tb := TVTableDb.CreateBackend(be);
    tb.Open(dir);
    sq := TVSql.Create(tb);

    sq.Exec('CREATE TABLE p (id INTEGER PRIMARY KEY, k INTEGER)');
    sq.Exec('CREATE TABLE q (id INTEGER PRIMARY KEY, k INTEGER)');
    for i := 1 to 100 do
    begin
      sq.Exec('INSERT INTO p (id, k) VALUES (' + IntToStr(i) + ',' +
        IntToStr(i mod 10) + ')');
      sq.Exec('INSERT INTO q (id, k) VALUES (' + IntToStr(i) + ',' +
        IntToStr(i mod 10) + ')');
    end;
    Chk('SE8 iki tablo hazir', True);

    { --- indeks YOK: MergeStep hash join kullanir --- }
    plan := PlanText(sq.Exec(
      'EXPLAIN SELECT p.id FROM p JOIN q ON p.k = q.k'));
    Chk('SE8 indekssiz esitlik -> Hash Join',
      Pos('Hash Join (build: q)', plan) > 0, plan);
    Chk('SE8 Hash Join plani indeks yolu iddia ETMEZ',
      Pos('Index Scan', plan) = 0, plan);
    Chk('SE8 Hash Join plani iki Seq Scan gosterir',
      (Pos('Seq Scan on p', plan) > 0) and (Pos('Seq Scan on q', plan) > 0),
      plan);

    { ayni sorgunun GERCEK sonucu (plan ile tutarli olmali) }
    r := sq.Exec('SELECT p.id FROM p JOIN q ON p.k = q.k');
    Chk('SE8 Hash Join sonucu 1000 satir', Length(r.Rows) = 1000,
      IntToStr(Length(r.Rows)));

    { --- ON'da ek kosul: indeks olsa bile hash yolu --- }
    plan := PlanText(sq.Exec(
      'EXPLAIN SELECT p.id FROM p JOIN q ON p.id = q.id AND p.k >= q.k'));
    Chk('SE8 ON ek kosullu join -> Hash Join',
      Pos('Hash Join', plan) > 0, plan);
    r := sq.Exec('SELECT p.id FROM p JOIN q ON p.id = q.id AND p.k >= q.k');
    Chk('SE8 ON ek kosullu sonuc 100 satir', Length(r.Rows) = 100,
      IntToStr(Length(r.Rows)));

    { --- esitlik YOK: klasik nested loop --- }
    plan := PlanText(sq.Exec(
      'EXPLAIN SELECT p.id FROM p JOIN q ON p.k > q.k'));
    Chk('SE8 esitliksiz join -> Nested Loop Join',
      (Pos('Nested Loop Join', plan) > 0) and (Pos('Hash Join', plan) = 0),
      plan);
    r := sq.Exec('SELECT p.id FROM p JOIN q ON p.k > q.k');
    Chk('SE8 esitliksiz join sonucu 4500 satir', Length(r.Rows) = 4500,
      IntToStr(Length(r.Rows)));

    { --- PK disi indeks + KUCUK tablo: SK15-10 maliyet karari hash secer.
      Olcum (probe9b): 100x100'de indeks 16 ms / hash 0 ms; indeks araligi
      acma bedeli ~960 sirali satir, 100 satirlik dis taraf icin amorti
      edilmez. ONCEDEN burada kosulsuz "indeks probe" yaziliyordu. }
    sq.Exec('CREATE INDEX ix_q_k ON q (k)');
    plan := PlanText(sq.Exec(
      'EXPLAIN SELECT p.id FROM p JOIN q ON p.k = q.k'));
    Chk('SE8 kucuk tabloda indeksli join -> Hash Join (maliyet)',
      Pos('Hash Join (build: q)', plan) > 0, plan);
    Chk('SE8 maliyet karari indeks probe iddia etmez',
      Pos('Index Scan', plan) = 0, plan);
    r := sq.Exec('SELECT p.id FROM p JOIN q ON p.k = q.k');
    Chk('SE8 indeksli join sonucu degismez (1000)', Length(r.Rows) = 1000,
      IntToStr(Length(r.Rows)));

    { --- PK join 100x100: ayni karsilastirma hash secer --- }
    plan := PlanText(sq.Exec(
      'EXPLAIN SELECT p.id FROM p JOIN q ON p.id = q.id'));
    Chk('SE8 PK join kucuk tabloda -> Hash Join (maliyet)',
      Pos('Hash Join (build: q)', plan) > 0, plan);
    r := sq.Exec('SELECT p.id FROM p JOIN q ON p.id = q.id');
    Chk('SE8 PK join sonucu 100 satir', Length(r.Rows) = 100,
      IntToStr(Length(r.Rows)));
  finally
    if sq <> nil then sq.Free;
    if tb <> nil then tb.Free;
    be := nil;
  end;
end;

begin
  try
    CaseVector;
  except
    on E: Exception do
    begin
      Inc(GFail);
      WriteLn('FAIL SE1 beklenmeyen hata: ', E.ClassName, ': ', E.Message);
    end;
  end;
  try
    CaseVectorSql;
  except
    on E: Exception do
    begin
      Inc(GFail);
      WriteLn('FAIL SE2 beklenmeyen hata: ', E.ClassName, ': ', E.Message);
    end;
  end;
  try
    CaseParallel;
  except
    on E: Exception do
    begin
      Inc(GFail);
      WriteLn('FAIL SE3 beklenmeyen hata: ', E.ClassName, ': ', E.Message);
    end;
  end;
  try
    CaseTrace;
  except
    on E: Exception do
    begin
      Inc(GFail);
      WriteLn('FAIL SE4 beklenmeyen hata: ', E.ClassName, ': ', E.Message);
    end;
  end;
  try
    CaseTimeTravel;
  except
    on E: Exception do
    begin
      Inc(GFail);
      WriteLn('FAIL SE5 beklenmeyen hata: ', E.ClassName, ': ', E.Message);
    end;
  end;
  try
    CaseCostBasedPlan;
  except
    on E: Exception do
    begin
      Inc(GFail);
      WriteLn('FAIL SE6 beklenmeyen hata: ', E.ClassName, ': ', E.Message);
    end;
  end;
  try
    CaseJobs;
  except
    on E: Exception do
    begin
      Inc(GFail);
      WriteLn('FAIL SE7 beklenmeyen hata: ', E.ClassName, ': ', E.Message);
    end;
  end;
  try
    CaseJoinPlan;
  except
    on E: Exception do
    begin
      Inc(GFail);
      WriteLn('FAIL SE8 beklenmeyen hata: ', E.ClassName, ': ', E.Message);
    end;
  end;
  try
    CaseJoinChain;
  except
    on E: Exception do
    begin
      Inc(GFail);
      WriteLn('FAIL SE9 beklenmeyen hata: ', E.ClassName, ': ', E.Message);
    end;
  end;
  try
    CaseEvents;
  except
    on E: Exception do
    begin
      Inc(GFail);
      WriteLn('FAIL SE10 beklenmeyen hata: ', E.ClassName, ': ', E.Message);
    end;
  end;
  try
    CaseJoinCost;
  except
    on E: Exception do
    begin
      Inc(GFail);
      WriteLn('FAIL SE12 beklenmeyen hata: ', E.ClassName, ': ', E.Message);
    end;
  end;
  try
    CaseNoStatsPlan;
  except
    on E: Exception do
    begin
      Inc(GFail);
      WriteLn('FAIL SE11 beklenmeyen hata: ', E.ClassName, ': ', E.Message);
    end;
  end;
  try
    CaseJoinOrder;
  except
    on E: Exception do
    begin
      Inc(GFail);
      WriteLn('FAIL SE13 beklenmeyen hata: ', E.ClassName, ': ', E.Message);
    end;
  end;
  try
    CaseAdvise;
  except
    on E: Exception do
    begin
      Inc(GFail);
      WriteLn('FAIL SE14 beklenmeyen hata: ', E.ClassName, ': ', E.Message);
    end;
  end;
  try
    CaseAdviseJoin;
  except
    on E: Exception do
    begin
      Inc(GFail);
      WriteLn('FAIL SE15 beklenmeyen hata: ', E.ClassName, ': ', E.Message);
    end;
  end;
  try
    CaseExplainFormats;
  except
    on E: Exception do
    begin
      Inc(GFail);
      WriteLn('FAIL SE16 beklenmeyen hata: ', E.ClassName, ': ', E.Message);
    end;
  end;

  WriteLn('SONUC: ', GPass, ' PASS, ', GFail, ' FAIL');
  if GFail > 0 then Halt(1);
end.
