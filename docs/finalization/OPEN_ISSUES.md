# Açık Sorunlar — VDB V3

**Tarih:** 2026-12-13
**Kod tabanı:** `daa990a34168410d379599a9b272ac349e332644`
**Kaynak:** `docs/finalization/SQLITE_BENCHMARK_REPORT.md` (§4 AŞAMA 2) ve 95 kapı koşusu
(91 PASS, 4 SKIP, 0 FAIL — bkz. `docs/finalization/FINAL_AUDIT_REPORT.md`).

Bu dosya **düzeltilmemiş** sorunları listeler. FINAL_SKILL §2 gereği AŞAMA 2 yalnız
teşhis üretir; düzeltmeler AŞAMA 12'de (P0→P3) yapılacak. Her sorun için kırmızı kanıt
(dosya/satır) verilmiştir.

---

## P1-A — Rollback ikincil indeksleri veriden yeniden kuruyor (O(n·indeks))

**Etki:** Tek satırlık `UPDATE` + `ROLLBACK` 1M satırda **40 saniye** (p50); SQLite 11 µs.
5k'da 63 ms → 100k'da 3,19 s → 1M'de 39,97 s: satır sayısıyla **doğrusal**, yani rollback
maliyeti tablo boyutuna bağlı. Bir OLTP uygulamasında rollback nadir olsa da, hata
yollarında bu gecikme kabul edilemez (kilit tutulurken 40 sn).

**Kırmızı kanıt:**
- `VDbTable.pas` `TVTableDb.AbortBatch` satır 8079-8123: her tablonun her indeksi
  `BuildOneIndex` ile **veriden yeniden kurulur** (8119-8122).
- Aynı desen `TVTableDb.RebuildIndexes` (10885-10905).
- Yorum 8080-8082 varsayımı açıkça yazıyor: *"abort nadir, maliyet onemsiz"* — bu varsayım
  ölçümle çürütüldü.
- `VDbSql.pas:1847-1849` aynı tasarımı doğruluyor.
- `TVDb.AbortBatch` (`VDbCore.pas:5005-5032`) ucuz; pahalılık tablo/indeks katmanında.
- Ölçüm: `build/s9/bench/A/5000_100000/bench_scale.csv`, `build/s9/results/A_1000000/bench_scale.csv` (`tx_rollback`).

**Düzeltme yönü:** Rollback'te indeks değişikliklerini geri al (undo kaydı ile), tüm indeksi
veriden yeniden kurma. Yeni özellik değil, performans düzeltmesi.

**Regresyon testi (yazılacak):** 1M satırlık tabloda `BEGIN; UPDATE ... WHERE id=k; ROLLBACK;`
p50 < 5 ms olmalı ve rollback sonrası indeks araması doğru satırları dönmeli.

---

## P1-B — Alt sorgu (`IN (SELECT ...)`) süperlineer + 100k'da OOM

**Etki:** `SELECT COUNT(*) FROM bench WHERE val IN (SELECT id FROM dim)` (dim 100 satır):
sorgu başına 1k → 239 ms, 2,5k → 729 ms, 5k → 1,82 s, 20k → **14,87 s**; 100k'da
**`Out of memory`** (32-bit süreç). SQLite 100k'da 6,5 ms.
Sonuç **doğru** (5k'da 100 satır eşleşiyor) — bozuk olan performans/bellek.

**Kırmızı kanıt:**
- `build/s9/bench_extra_out/A/100000/r2/bench_extra.out` satır 7-8: `STATUS=ERROR`, `ERROR=Out of memory`.
- `build/s9/bench_extra_out/A/100000/r2/bench_extra_vdb.csv`: `subquery` ve `upsert` satırı yok, `close` var.
- 20k ölçümü: `build/s9/bench_extra_out/A/20000/r2/bench_extra_vdb.csv`.
- 1k/2,5k/5k ölçümleri: `build/s9/bench_extra_out/A/<n>/r2/`.

**Hipotez (doğrulanmadı):** iç sorgu her dış satır için yeniden çalıştırılıyor ve/veya
sonuç kümesi tamamen materyalize ediliyor; bellek ≈ n_dış × n_iç.

**Düzeltme yönü:** `IN (alt sorgu)` için yarı-birleşim (semi-join) veya alt sorguyu bir kez
değerlendirip hash kümesi kur; sonucu satır satır akıt, biriktirme.
Doğrulama: `EXPLAIN QUERY PLAN` ile plan görülmeli (araç yoksa eklenmeli).

**Regresyon testi:** 1M satırda aynı sorgu tek seferde < 1 GB RSS ile, < 500 ms.

---

## P1-C — Eşzamanlı açılışta `WAL veritabanı kimliği doğrulanamadı` (100 ms retry bütçesi)

**Etki:** 1M satır + `DurableOnFlush=0` + 2 eşzamanlı yazıcı: bir yazıcı açılışta sert hata
aldı (`bench_scale` S8 FAIL: 25 başarılı, 0 ret — **veri kaybı yok**, işlem reddedilmedi/sessizce
yutulmadı, hata açıkça yükseldi). 5k/100k'da aynı yol geçti.

**Kırmızı kanıt:**
- `build/s9/bench/B/1000000/run.log` satır 8: `FAIL S8 1000000 es zamanli yazici: 25 basarili, 0 ret (veri kaybi yok)` + `BILGI S8 yazici hatasi: acilis: WAL veritabani kimligi dogrulanamadi (veri dosyasi okunamadi)`.
- `VDbPageWal.pas:755` — hata metninin tek kaynağı.
- `VDbPageWal.pas:531-601` `DeriveDbId`: `20 × 5 ms = 100 ms` retry, yalnız okuma hatasında;
  `S.Size < 36` veya açılış hatasında **retry yok**.
- `SetDatabaseId` (tanım 603, bildirim 269) repoda **hiç çağrılmıyor**; kimlik her açılışta
  veri dosyasından yeniden türetiliyor. `VDbPageEngine.pas:523` WAL'ı kimliksiz yaratıyor.

**Bilinen, belgelenmiş risk (yeni keşif değil):**
- `docs/finalization/DIRTY_FRAME_REFRESH_FIX.md` §5 (145-146): *"Windows'ta bayt-aralığı kilidi
  nedeniyle `DeriveDbId` retry'si süre ekler; tükenirse hata açıkça yükselir (sessiz varsayım yok)."*
- `docs/finalization/ACCELERATED_STABILITY_REPORT.md:108` aynı hatayı daha önce kaydetmiş.
- `VDB_V3_PRODUCTION_HARDENING_SKILL9.md:9` hata metnini listeliyor.

**Düzeltme yönü:** retry bütçesini sabit 100 ms yerine **deadline tabanlı** yap (çağıranın
`BusyMs`'i ile uyumlu, ör. 5000 ms) ve açılış/Size hatasını da yeniden dene. Kimlik gerçekten
okunamıyorsa hata yine açıkça yükselsin (güvenlik semantiği korunur).
Alternatif: motor bildiği kimliği `SetDatabaseId` ile WAL'a versin (store 8 baytlık `FDbId`,
WAL kimliği 16 bayt — eşleme gerekir).

**Regresyon testi:** başka bir handle ile veri dosyasının 0..35 baytını `LockFileEx` ile
>200 ms kilitleyip `VdbOpenWithBusyTimeout` çağırmak; açılış başarılı olmalı.

---

## P1-D — JOIN / aralık taraması / imleç akışı 1M'de süperlineer (kanıtlanmadı)

**Etki:** `JOIN` oranı 5k 115x → 100k 84x → **1M 2267x** (karşılaştırma başına 67 ns → 55 ns →
**1,38 µs**). `range_scan` 1048x → **11958x**. `result_stream` 61,6x → **957x**.
Üçü de 100k'dan sonra sıçrıyor: plan değişikliği veya belleğe sığmama işareti.

**Kanıt durumu:** **hipotez.** `VDbExecutor.pas:24928-24962` plan seçimi okundu (indeksli nested
loop / hash join / klasik nested loop); `VdbJoinPrefersHash` (24939-24946) satır sayılarına göre
hash'i tercih edebiliyor. Hangi planın 1M'de seçildiği **`EXPLAIN QUERY PLAN` ile doğrulanmadı** —
araç/çıktı yok.

**Sıradaki adım:** 1M'de üç sorgu için gerçek planı yakala (EXPLAIN çıktısı veya geçici
plan izleme), ardından darboğazı sınıflandır (planner mı, bellek mi, sayfa önbelleği mi).

---

## P2 — `bulk_insert` satır başına ~88 µs (harness düzeltildikten sonra da)

**Etki:** Tek transaction içinde 100k satır: VDB **8,76 s** vs SQLite **61 ms** (143x).
`bench_scale`'in autocommit ölçümü 13,76 s idi → tek transaction yalnızca ~%36 kazanç.
Yani farkın ana kısmı fsync/commit değil, **satır başına yazma maliyeti** (indeks bakımı,
undo, sayfa işleme).

**Kırmızı kanıt:** `build/s9/bench_extra_out/A/100000/r2/bench_extra_vdb.csv` (`bulk_1tx`).
Karşılaştırma: `build/s9/bench/A/5000_100000/bench_scale.csv` (`bulk_insert`).
**Not:** `bench_scale`'in `bulk_insert` sayısı iki motor arasında adil değildir (VDB N/100
commit, SQLite 1 commit); rapor bunu ayrıca işaretler, `bulk_1tx` adil ölçümdür.

---

## P3 — Kapanış (close) 7-57x yavaş

**Etki:** 100k'da 88,5 ms vs 1,5 ms. Kapanışta checkpoint/WAL temizliği maliyeti.
**Kanıt:** `build/s9/bench_extra_out/A/100000/r2/bench_extra_vdb.csv` (`close`), `..._sqlite.csv`.
**Not:** WAL'ın 0'a indiği doğrulandı (`WAL_AFTER_CLOSE=0`), yani temizlik yapılıyor; pahalı.

---

## Ölçüm kapsamı dışında kalanlar (bilgi)

- **10M ölçek koşulmadı** (gerekçe: rapor §9). PASS sayılmıyor.
- **Soak 1h/6h/24h koşulmadı** (AŞAMA 3'e ait).
- 1M için **tek koşum**; 5 tekrar yalnız 5k/100k'da.
- `#24 checkpoint` süresi ayrı ölçülmedi.
- CPU süresi iki motor arasında karşılaştırılamadı (VDB'de birikimli sayaç).
