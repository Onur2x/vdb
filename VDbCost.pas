unit VDbCost;

{ R-15 Full: Cost-Based Optimizer (CBO) — MALIYET MODELI.

  Bu birim SAF bir maliyet/karar modelidir; hicbir veri yapisina veya
  dosyaya erismez. Hem EXPLAIN planlayicisi (`VDbExecutor.ExecExplain`)
  hem de gercek satir secimi (`VDbExecutor.NarrowRows`) AYNI karar
  fonksiyonlarini kullanir; boylece plan metni ile yurutulen plan
  tutarlidir.

  Neden ayri birim?
    * Maliyet sabitleri ve secicilik formulleri tek yerde toplanir.
    * Model, AST'den bagimsiz olarak birim duzeyinde test edilebilir.
    * Mutasyon testi icin TEK karar noktasi (VdbIndexIsSelective) vardir.

  Model (PostgreSQL'in basitlestirilmis "seq_page_cost/random_page_cost"
  benzeri):
    - Sirali tarama: satir basina VDB_C_SEQ_ROW.
    - Indeks tarama: sabit acilis + satir basina probe + (index-only degilse)
      tabloya rastgele erisim (VDB_C_IDX_FETCH).
    - Indeks yalnizca tabloyu kapsiyorsa (index-only) rastgele erisim
      yoktur; bu yuzden cok daha secici olmayan durumlarda bile kazanir.

  Karar: bir indeks dilimi ancak toplam maliyeti sirali taramadan KUCUKSE
  kullanilir. Kaba sonuc: normal indekste ~%20, index-only'de ~%80
  secicilik esigi.
}

{$mode delphi}{$H+}

interface

uses SysUtils;

const
  // Varsayilan maliyet sabitleri (birim: "satir okuma esdegeri").
  VDB_C_SEQ_ROW   = 1.0;   // sirali tarama, satir basina
  VDB_C_IDX_PROBE = 1.0;   // indekste aralik acma / probe
  VDB_C_IDX_FETCH = 4.0;   // indeks -> tablo rastgele erisim
  VDB_C_IDX_ONLY  = 0.2;   // index-only: tabloya hic gidilmez

  { SKILL22 P1-D: PRIMARY KEY araligi icin OLCULMUS maliyetler.
    PK indeksi Td.Idx listesinde degildir (daima ayri tutulur), bu yuzden
    yukaridaki VDB_C_IDX_FETCH ona hic uygulanmiyordu ve PK araligi
    buyuklugunden bagimsiz olarak "indeks secici" sayiliyordu.

    Olcum 1 - PK dilimi (indeks yolu, satir basina rastgele ReadRowEx):
      build/s9/p1d_plan, 30.000 satir t(id PK, val, grp)
        10 satirlik PK araligi            1469 us  = 147 us/satir
        100 satirlik PK araligi          13620 us  = 136 us/satir
        10000 satirlik PK araligi      1347497 us  = 135 us/satir

    Olcum 2 - TAM TARAMA iki ayri maliyet (build/s9/p1d_scan):
      30.000 satir: WHERE'siz akisli SUM      3531 us = 0.117 us/satir
                    filtreli (val, non-PK)   14004 us = 0.47 us/satir
                    filtreli (id = PK)      156572 us = 5.22 us/satir
      100.000 satir: WHERE'siz akisli SUM    14801 us = 0.148 us/satir
                    filtreli (val, non-PK)   80172 us = 0.80 us/satir
                    filtreli (id = PK)      558171 us = 5.58 us/satir

    DERS: PK filtresiyle tam tarama, WHERE'siz taramanin ~45 KATI pahalidir
    (satır basina 5,2-5,6 us). Nedeni: yuklem genel EvalBool ile cozulur,
    akisli yolun derlenmis ham agaci (TRawTree) kullanilmaz (bkz.
    OPEN_ISSUES P1-D/1 "kalan" notu). Bu yuzden PK dilimi kararinda SEQ
    tarafini VDB_C_SEQ_ROW ile degil VDB_C_PRED_ROW ile olcmek zorunludur;
    aksi halde 1000/100k gibi araliklar yanlislikla tam taramaya duserdi.

    Birim: VDB_C_SEQ_ROW = 1.0 birim = 0.117-0.148 us.
      PK fetch 135-140 us  -> ~1000 birim
      PK filtreli satir 5,2-5,6 us -> ~40 birim
    Oran ~25: 30k tabloda ~1200, 100k tabloda ~4000 satirlik dilime kadar
    indeks kazanir (olculen kirilma: 30k'da 1000 satir indeks lehine,
    10000 satir tam tarama lehine).

    GUNCELLEME (IVdbReadGate okuma kapsami): 135 us/satir olcumu her
    ReadRowEx'in ayri backend.Get cagrisiyla paylasimli dosya kilidi
    alip birakmasindan geliyordu. SQL okuyucusu artik dilim fetch
    dongusunu tek okuma kapsaminda tutuyor; ayni 100.000 satirlik
    tabloda 1000 satirlik PK dilimi 1684 us = ~1,7 us/satir
    (build/s9/diag_rw, 05b; RANGE val rows=1000). 1,7 us / 0,14 us
    ~= 12 birim; muhafazakar 15 birim kullanilir. }
  VDB_C_PK_FETCH  = 15.0;
  VDB_C_PRED_ROW  = 40.0;
  { Genel planda PK dilimi ile karsilastirilan sirali tarama satir maliyeti.
    Okuma kapsami sonrasi PK fetch 15 birime indi; eski VDB_C_PRED_ROW=40
    ile esik %37,5'e cikiyor ve pk_index_agg A10 (10000/30000) indekse
    dusuyordu. 4.0 birim ~%27 esik verir: 10000/100000 (%10) indeks,
    10000/30000 (%33) tam tarama (A10 beklentisi). }
  VDB_C_PK_SEQ_ROW = 4.0;

  { SKILL22 P1-D/2: AKISLI aggregate yolunun satir maliyeti.
    `TryStreamGroupBy` tum tabloyu ham akistan gecer ve WHERE'i derlenmis
    ham agacla (TRawTree) cozer; bu yuzden GENEL filteli yoldan ~8-10 kat
    ucuzdur ama dilimden bagimsiz olarak TUM tabloyu okur.

    Olcum (build/s9/p1d_bench_probe, bench_scale semasi: bench(id PK, grp,
    val, txt TEXT) + ix_grp + ix_(val,grp), 100.000 satir, ayni sorgu
    `SELECT COUNT(*), SUM(val) FROM bench WHERE id BETWEEN lo AND hi`):

      akisli (P1-D/1 oncesi bench_scale range_scan p50)   57.195 us = 0,57 us/satir
      genel + PK Index Scan (1000 satir dilim)           198.025 us
      genel + Seq Scan     (1000 satir dilim)            375.529 us

    Yani 1000 satirlik (%1) dilimde AKISLI yol kazanir; 10 satirlik dilimde
    indeks kazanir (10 x 1000 birim = 10.000 << 100.000 x 5 birim). Karar
    "PK kosulu var mi" degil, "indeks dilimi akisli tam taramasindan ucuz mu"
    olmalidir. 0,57 us / 0,117 us ~= 5 birim (muhafazakar). }
  VDB_C_STREAM_ROW = 5.0;

  { SK15-10: JOIN yol secimi icin OLCULMUS sabitler. Tek tablo taramasi
    icin yukaridaki sabitler yeterliydi, ama join'de her DIS satir icin
    ayri bir indeks araligi acilir ve her eslesen satir icin tablodan
    RASTGELE okunur; bunun bedeli olculdu (build/s9/probe9, probe9b):

      5000 x 5000 (her anahtar 10 eslesme): indeks probe 7203 ms,
        hash join 15 ms  -> ~480 kat
      1000 x 20000: indeks 547 ms, hash 31 ms
      100 x 100     : indeks 16 ms, hash 0 ms
      10 x 20000    : indeks 15 ms, hash 16 ms  (basabas)

    Sirali satir ~0.0015 ms oldugu icin (VDB_C_SEQ_ROW = 1.0 birim):
    indeks araligi acma ~1.44 ms = ~960 birim, eslesen satiri rastgele
    okuma ~0.144 ms = ~96 birim. Asagidaki degerler bu olcumun
    yuvarlanmis halidir; uydurma esik degil. }
  VDB_C_JOIN_PROBE = 960.0;   // dis satir basina indeks araligi acma
  VDB_C_JOIN_FETCH = 96.0;    // eslesen satir basina rastgele tablo okuma
  // Bellek emniyeti: hash tablosu sag tarafin tamamini tutar.
  VDB_JOIN_HASH_MAX_ROWS = 200000;

type
  { Planlayicinin secebilecegi tarama turleri. }
  TVdbPlanKind = (pkSeqScan, pkIndexScan, pkIndexOnlyScan, pkPkLookup);

  { Tek bir tarama/dugum icin maliyet tahmini. }
  TVdbCostEstimate = record
    Kind: TVdbPlanKind;
    EstRows: Double;      // beklenen cikti satiri
    StartupCost: Double;  // ilk satirdan once odenen maliyet
    TotalCost: Double;    // tum satirlar icin toplam maliyet
  end;

{ Bir esitlik (col = deger) kosulunun beklenen satir sayisi.
  DistinctCount <= 0 ise istatistik yok sayilir (RowCount/4 sezgisi). }
function VdbEstimateEqRows(RowCount, DistinctCount, NullCount: Int64): Double;

{ Sirali taramanin toplam maliyeti. }
function VdbSeqScanCost(RowCount: Int64): Double;

{ Indeks taramasinin toplam maliyeti. IndexOnly ise tabloya gidilmez. }
function VdbIndexScanCost(RowCount, EstRows: Int64; IndexOnly: Boolean): Double;

{ ---- TEK KARAR NOKTASI (mutasyon hedefi) ----
  Verilen satir sayisi ve tahmini eslesen satir icin indeks, sirali
  taramadan daha ucuz mu? }
function VdbIndexIsSelective(RowCount, EstRows: Int64; IndexOnly: Boolean): Boolean;

{ SKILL22 P1-D: PK (birincil anahtar) araligi icin ayni karar, ama PK
  diliminde satirlarin TABLODAN RASTGELE okundugu gercek bedelle
  (VDB_C_PK_FETCH). IndexOnly ise tabloya gidilmez, ucuz model gecerli. }
function VdbPkRangeIsSelective(RowCount, EstRows: Int64;
  IndexOnly: Boolean): Boolean;

{ SKILL22 P1-D/2: PK dilimini indeksten okumak, AKISLI tam taramadan
  (VDB_C_STREAM_ROW) daha ucuz mu? Akisli yol tum tabloyu okur. }
function VdbPkIndexBeatsStream(RowCount, EstRows: Int64): Boolean;

{ Kolon istatistiklerinden + kullanilabilir indeks bilgisinden tarama sec. }
function VdbChooseScan(RowCount, DistinctCount, NullCount: Int64;
  HasUsableIndex, IndexOnly: Boolean): TVdbCostEstimate;

{ Bilinen (mevcut indeksten olculen) eslesen satir sayisiyla tarama sec. }
function VdbChooseScanForRows(RowCount, EstRows: Int64;
  HasUsableIndex, IndexOnly: Boolean): TVdbCostEstimate;

{ Nested-loop JOIN'de LEFT (dis/driving tablo) solda mi olmali?
  Kucuk tablo dis tarafta olursa probe sayisi azalir. }
function VdbJoinOuterFirst(LeftRows, RightRows: Int64): Boolean;

{ SK15-10: Indeks probe yollu nested-loop'un maliyeti.
  NOuter dis satir, NInner sag tablo satiri, EstMatches anahtar basina
  beklenen eslesme (bilinmiyorsa 1 = indeks lehine en iyi varsayim). }
function VdbJoinIndexCost(NOuter, NInner, EstMatches: Int64): Double;

{ SK15-10: Sag tarafi kovaya alan hash join'in maliyeti (iki tam tarama). }
function VdbJoinHashCost(NOuter, NInner: Int64): Double;

{ SK15-10: Bu join icin hash yolu indeks probe'dan daha mi ucuz?
  Sayilar bilinmiyorsa (<=0) veya sag taraf bellek sinirini asiyorsa
  False doner: mevcut (indeks) davranis korunur. }
function VdbJoinPrefersHash(NOuter, NInner, EstMatches: Int64;
  UniqueKey: Boolean): Boolean;

function VdbPlanKindName(K: TVdbPlanKind): string;
function VdbFormatCost(const E: TVdbCostEstimate): string;

implementation

function VdbEstimateEqRows(RowCount, DistinctCount, NullCount: Int64): Double;
var
  d: Int64;
  nn: Int64;
begin
  if RowCount <= 0 then Exit(1.0);
  d := DistinctCount;
  if d <= 0 then
    d := RowCount div 4;   // istatistik yok: rowcount/4 sezgisi
  if d < 1 then d := 1;
  nn := RowCount - NullCount;
  if nn < 0 then nn := 0;
  Result := nn / d;
  if Result < 1.0 then Result := 1.0;
end;

function VdbSeqScanCost(RowCount: Int64): Double;
begin
  if RowCount < 0 then RowCount := 0;
  Result := RowCount * VDB_C_SEQ_ROW;
end;

function VdbIndexScanCost(RowCount, EstRows: Int64; IndexOnly: Boolean): Double;
var
  fetch: Double;
begin
  if RowCount < 0 then RowCount := 0;
  if EstRows < 0 then EstRows := 0;
  if IndexOnly then fetch := VDB_C_IDX_ONLY else fetch := VDB_C_IDX_FETCH;
  Result := VDB_C_IDX_PROBE + EstRows * (VDB_C_IDX_PROBE + fetch);
end;

function VdbIndexIsSelective(RowCount, EstRows: Int64; IndexOnly: Boolean): Boolean;
begin
  if RowCount <= 0 then Exit(True);
  { MUTASYON NOKTASI: asil karar. `if False then` yapildiginda Result
    varsayilan False'ta kalir (indeks HIC secilmez) ve CBO testleri duser. }
  if VdbIndexScanCost(RowCount, EstRows, IndexOnly) < VdbSeqScanCost(RowCount) then
    Result := True
  else
    Result := False;
end;

function VdbPkRangeIsSelective(RowCount, EstRows: Int64;
  IndexOnly: Boolean): Boolean;
// SKILL22 P1-D: PK dilimi. IndexOnly'de tabloya gidilmez -> ucuz model.
// Aksi halde her satir rastgele okunur (VDB_C_PK_FETCH). Okuma kapsami
// (IVdbReadGate) sonrasi PK fetch 1,7 us/satira indi; bu yuzden genel
// planda SEQ tarafini eski VDB_C_PRED_ROW (5,2 us/satir, kapsamsiz
// EvalBool) ile degil gercek sirali tarama maliyetiyle karsilastiriyoruz.
// Aksi halde 15 < 40 oldugu icin tablonun tamamina yakin dilimler bile
// indeksten okunur seciliyordu (pk_index_agg A10). Akisli aggregate yolu
// icin ayri karar VdbPkIndexBeatsStream'dedir (VDB_C_STREAM_ROW).
begin
  if RowCount <= 0 then Exit(True);
  if IndexOnly then
    Result := VDB_C_IDX_PROBE + EstRows * (VDB_C_IDX_PROBE + VDB_C_IDX_ONLY) <
      VdbSeqScanCost(RowCount)
  else
    Result := VDB_C_IDX_PROBE + EstRows * (VDB_C_IDX_PROBE + VDB_C_PK_FETCH) <
      RowCount * VDB_C_PK_SEQ_ROW;
end;

function VdbPkIndexBeatsStream(RowCount, EstRows: Int64): Boolean;
begin
  if EstRows < 0 then EstRows := 0;
  if RowCount < 1 then RowCount := 1;
  Result := VDB_C_IDX_PROBE + EstRows * (VDB_C_IDX_PROBE + VDB_C_PK_FETCH) <
    RowCount * VDB_C_STREAM_ROW;
end;

function VdbChooseScan(RowCount, DistinctCount, NullCount: Int64;
  HasUsableIndex, IndexOnly: Boolean): TVdbCostEstimate;
var
  est: Int64;
begin
  if RowCount <= 0 then RowCount := 1;
  Result.Kind := pkSeqScan;
  Result.EstRows := RowCount;
  Result.StartupCost := 0;
  Result.TotalCost := VdbSeqScanCost(RowCount);
  if not HasUsableIndex then Exit;

  Result.EstRows := VdbEstimateEqRows(RowCount, DistinctCount, NullCount);
  est := Round(Result.EstRows);
  if est < 1 then est := 1;

  if VdbIndexIsSelective(RowCount, est, IndexOnly) then
  begin
    if IndexOnly then Result.Kind := pkIndexOnlyScan
    else Result.Kind := pkIndexScan;
    Result.StartupCost := VDB_C_IDX_PROBE;
    Result.TotalCost := VdbIndexScanCost(RowCount, est, IndexOnly);
  end
  else
  begin
    Result.Kind := pkSeqScan;
    Result.EstRows := RowCount;
    Result.StartupCost := 0;
    Result.TotalCost := VdbSeqScanCost(RowCount);
  end;
end;

function VdbChooseScanForRows(RowCount, EstRows: Int64;
  HasUsableIndex, IndexOnly: Boolean): TVdbCostEstimate;
begin
  Result.Kind := pkSeqScan;
  Result.EstRows := RowCount;
  Result.StartupCost := 0;
  Result.TotalCost := VdbSeqScanCost(RowCount);
  if not HasUsableIndex then Exit;
  if EstRows < 1 then EstRows := 1;

  if VdbIndexIsSelective(RowCount, EstRows, IndexOnly) then
  begin
    if IndexOnly then Result.Kind := pkIndexOnlyScan
    else Result.Kind := pkIndexScan;
    Result.EstRows := EstRows;
    Result.StartupCost := VDB_C_IDX_PROBE;
    Result.TotalCost := VdbIndexScanCost(RowCount, EstRows, IndexOnly);
  end
  else
  begin
    Result.Kind := pkSeqScan;
    Result.EstRows := RowCount;
    Result.StartupCost := 0;
    Result.TotalCost := VdbSeqScanCost(RowCount);
  end;
end;

function VdbJoinOuterFirst(LeftRows, RightRows: Int64): Boolean;
begin
  if LeftRows < 0 then LeftRows := 0;
  if RightRows < 0 then RightRows := 0;
  Result := LeftRows <= RightRows;
end;

function VdbJoinIndexCost(NOuter, NInner, EstMatches: Int64): Double;
begin
  if NOuter < 0 then NOuter := 0;
  if NInner < 0 then NInner := 0;
  if EstMatches < 1 then EstMatches := 1;
  // Dis satir basina bir aralik acilir; her eslesen satir rastgele okunur.
  Result := NOuter * VDB_C_JOIN_PROBE +
            (NOuter * EstMatches) * VDB_C_JOIN_FETCH;
end;

function VdbJoinHashCost(NOuter, NInner: Int64): Double;
begin
  if NOuter < 0 then NOuter := 0;
  if NInner < 0 then NInner := 0;
  // Iki taraf da bir kez sirali okunur, sonra kova eslesmesi.
  Result := (NOuter + NInner) * VDB_C_SEQ_ROW;
end;

function VdbJoinPrefersHash(NOuter, NInner, EstMatches: Int64;
  UniqueKey: Boolean): Boolean;
begin
  Result := False;
  if (NOuter <= 0) or (NInner <= 0) then Exit;     // bilinmiyor -> dokunma
  if NInner > VDB_JOIN_HASH_MAX_ROWS then Exit;    // bellek emniyeti
  if UniqueKey then EstMatches := 1;
  Result := VdbJoinHashCost(NOuter, NInner) <
            VdbJoinIndexCost(NOuter, NInner, EstMatches);
end;

function VdbPlanKindName(K: TVdbPlanKind): string;
begin
  case K of
    pkIndexScan:     Result := 'Index Scan';
    pkIndexOnlyScan: Result := 'Index Only Scan';
    pkPkLookup:      Result := 'Index Scan';
    else             Result := 'Seq Scan';
  end;
end;

function VdbFormatCost(const E: TVdbCostEstimate): string;
var
  fs: TFormatSettings;
begin
  // Yerel ayardan BAGIMSIZ bicim: plan metni her platformda ayni olmali
  // (ondalik ayirici '.'; aksi halde TR locale'de 'cost=0,00' gorunurdu).
  fs := DefaultFormatSettings;
  fs.DecimalSeparator := '.';
  Result := Format('(cost=%.2f..%.2f rows=%.0f)',
    [E.StartupCost, E.TotalCost, E.EstRows], fs);
end;

end.
