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
