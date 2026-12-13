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

**DURUM: TAMAM (kaynak düzeltmesi + yeşil kapı + 1M ölçümü).**

**Etki (düzeltme öncesi):** Tek satırlık `UPDATE` + `ROLLBACK` 1M satırda **40 saniye** (p50); SQLite 11 µs.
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

### UYGULANAN DÜZELTME (kaynak)

**Tasarım:** batch boyunca `FSkipIdx` (atlanabilir indeks ağacı) ve `FIdxUniq`
(değer→PK) üzerindeki HER mutasyon tersinir bir **undo günlüğü** kaydı olarak yazılır;
`ROLLBACK` bu kayıtları TERSTEN uygular. Tam yeniden inşa yalnız günlük geçersizse
(DDL, savepoint rollback, bellek sınırı).

- `VDbBTree.pas`: yeni `FindEntry(Key, Value; out E)` — undo için Cov (INCLUDE) alanı da
  gerektiğinden `Find` yetmiyordu.
- `VDbTable.pas`: `TIdxUndoEntry {Kind, KeyPos, Key, Pk, Cov, PrevPk, HadPrev}` +
  `TIdxUndoAdd/IdxUndoApply/IdxUndoClear/IdxUndoBoundary/IdxUndoInvalidate`;
  `VDB_IDX_UNDO_MAX = 500000` (aşılırsa günlük geçersiz → güvenli tam inşa, yarım
  rollback yok).
- Kayıt noktaları: `FlushIdxPending` (skiplist Add/Remove, pre-image `FindEntry` ile),
  `IdxAddRow`/`IdxDelRow`/`IdxAdd`/`IdxDel` (unique haritası).
- Commit sınırlarında günlük temizlenir — aksi halde commit'li veri sonraki bir
  `ROLLBACK` ile geri alınırdı (veri kaybı). `TVTableDb.CommitBatch` + 6 doğrudan
  `FKvB.CommitBatch` yolu kapsanır.
- `AbortBatch`: hızlı yol (yalnız değişen girdiler) + güvenli yol. DDL içeren batch'te
  (`FSchemaDirty`) hızlı yol KULLANILMAZ. Savepoint dönüşünde günlük geçersiz kılınır
  (bkz. aşağıdaki R12 bulgusu).
- `IdxAdd`'ta `op.Cov := ''` — record yeniden kullanımından eski Cov sızması düzeltildi.

**Kırmızı → yeşil (yeni kapı `tests/index_rollback/index_rollback.lpr`, 53 kontrol):**
- Kırmızı (hızlı yol geçici olarak kapatıldı, eski davranış): `R9 p50 = 94 ms`
  (30.000 satır), `1 FAIL`.
- Yeşil: `SONUC: 53 PASS, 0 FAIL`, `p50 = 0 ms`; R1-R8, R11 indeks içeriği birebir doğru;
  R10 eşzamanlı okuyucu yanlış değer görmedi; R12 savepoint tutarlı.
- Kapı yazılırken **gerçek bir hata** bulundu: `ROLLBACK TO SAVEPOINT` sonrası dış
  `ROLLBACK`, savepoint öncesi indeks anahtarlarını SİLMİYORDU (R12 kırmızı). Nedeni:
  savepoint dönüşü indeksleri o anki (henüz commit edilmemiş) veriden kurup günlüğü
  temizliyordu. Düzeltme: `RollbackToSavepoint` sonunda günlük geçersiz kılınır, dış
  rollback indeksleri veriden yeniden kurar.

**Gerçek iş yükü ölçümü (`bench_scale`, B profili, aynı kapı ve aynı makine):**

| Ölçek | `tx_rollback` toplam (50 işlem) | p50 |
|---|---|---|
| 5k önce → sonra | 5.891.929 µs → **31.733 µs** (186x) | 115.074 µs → **622 µs** |
| 100k önce → sonra | 178.077.641 µs (178 s) → **30.739 µs** (5.796x) | 3.400.830 µs → **609 µs** |
| 1M önce (b1m2) | 2.122.173.459 µs (2.122 s) | 42.319.145 µs (42,3 s) |
| **1M sonra (kabul testi)** | — | **0 ms** (ölçüm çözünürlüğü altında) |

Ölçüm dizinleri: `build/s9/bench3/B/5000_100000` (önce), `build/s9/bench3/B/5000_100000_p1a`
(sonra). Tüm bench_scale koşusu 4 dk → **28 s** kısaldı; 19 PASS / 0 FAIL korunuyor.

**1M kabul testi (istenen ölçüt p50 < 5 ms):** `VDB_IR_N=1000000` ile aynı kapı koşuldu,
`build/s9/one/index_rollback_1m` çıktısı:
`BILGI R9 n=1000000 p50=0 ms, 3000 satir p50=0 ms` → `SONUC: 53 PASS, 0 FAIL`
(91,4 s; sürenin tamamı 1M satırı yazma + indeks kurma hazırlığıdır, rollback değil).
Kabul kriteri sağlandı; ayrıca "maliyet satır sayısıyla büyümüyor" kontrolü de geçti.

**Regresyon (hepsi yeşil):** `wal_recovery` 27/0, `multi_writer` 12/0, `wal_crash` PASS,
`kv_wal` PASS, `sql_matrix` 61/0, `sql_differential` 33/0, `btree_integrity` 152/0,
`page_integrity` 14/0, `index_rollback` 53/0.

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

**DURUM: TAMAM (kaynak düzeltmesi + yeşil kapı + 1M uçtan uca doğrulama).**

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

**UYGULANAN DÜZELTME (kaynak):**

- `VDbPageWal.pas`: yeni `VDB_WAL_ID_WAIT_MS = 100` (varsayılan/eski davranış), yeni
  `FIdWaitMs` alanı ve `SetBusyTimeoutMs` / `BusyTimeoutMs`. `DeriveDbId` artık **deadline
  tabanlı**: `deadline := GetTickCount64 + FIdWaitMs`, her turda dosya yeniden açılır ve
  ÜÇ geçici durum (açılış istisnası, `Size < 36`, okuma istisnası) aynı bütçe altında
  `Sleep(5)` ile beklenir. Bütçe dolarsa kimlik yoktur → çağıran `ReadHeader`'da **açık
  hata** alır (fail-closed korunur). Kalıcı bozukluk (magic/kimlik) bekletilmez.
- `VDbPageEngine.pas` `Open`: `FWal.SetBusyTimeoutMs(ABusyMs)` — çağıranın `BusyMs`
  politikası kimlik okumasına geçer (bench_scale S8: 5000 ms).
- Hata metni ve güvenlik semantiği **değişmedi**.

**Yeni kalıcı kapı:** `tests/wal_db_id/wal_db_id.lpr` (W1..W6).
- Kırmızı (düzeltme öncesi): `SONUC: 7 PASS, 5 FAIL` (W1 bekleme yok, W3/W4 beklenen
  açık hata yok, W5 yanlış kimlik kabul).
- Yeşil (düzeltme sonrası): `SONUC: 12 PASS, 0 FAIL`; W1 süre 391 ms, W4 süre 313 ms
  (bütçe aşılmadı).
- Regresyon: `wal_recovery` 27/0, `multi_writer` 12/0, `wal_crash` PASS, `kv_wal` PASS.

**1M uçtan uca doğrulama (aynı S8 senaryosu, düzeltme sonrası):**
- `build/s9/bench_fix2/b1m2/run.log` satır 7: `PASS S8 1000000 es zamanli yazici: 50 basarili, 0 ret (veri kaybi yok)`
  — düzeltme öncesi 25 başarılı + 1 yazıcı açılış hatasıydı; şimdi **ret yok**.
- Aynı koşuda: `PASS S8b` (yeniden açılış satır sayısı doğru), `PASS S7` (yedek+geri yükleme
  999500 satır), `PASS S9` (eşzamanlı okuyucu, yanlış=0), `SONUC: 11 PASS, 0 FAIL`.
- Koşu süresi 07:24:44 → 08:10:10 (~46 dk), profil `vdb DurableOnFlush=0 / sqlite
  synchronous=NORMAL`, 32-bit kapı. Önceki FAIL kanıtı `build/s9/bench/B/1000000/run.log`
  silinmedi.
- Not: bir önceki deneme (etiket `b1m`) 40 dakikalık araç zaman aşımıyla SIGTERM aldı ve
  kanıt üretmedi; yarım dizin `build/s9/bench_fix2/b1m` olduğu gibi bırakıldı, geçerli
  sonuç taze dizin `b1m2`'de.

---

## YENİ (SKILL22 §4) — Event ACK `Delivered` sayacı global Seq aralığını olay adedi sayıyor

**DURUM: TAMAM (kaynak düzeltmesi + yeşil kapı).**

**Etki:** `TVdbEventStore.Ack` sayacı `Inc(Delivered, PendUpTo - PendFrom + 1)` ile
artırıyordu. Seq tüm kanallarda global arttığı için tek kanallı abonelik, aralıktaki
BAŞKA kanalların olaylarını da sayıyordu (ör. 1,3,5 teslim → 3 yerine 5). Ayrıca
`Integer` taşmasında sayaç negatife dönüyordu (ölçüldü: -2147483648).

**Kırmızı kanıt:** `tests/events_delivered` düzeltme öncesi `SONUC: 56 PASS, 19 FAIL`
(E1 5, E2 10/4, E3 23, E4 3/6/7, E5 3, E6 3, E7 3/7, E9 negatif sayaç).

**UYGULANAN DÜZELTME (kaynak):**

- `TVdbSubscription.PendCount: Integer` — açık teslimatta GERÇEK olay adedi; `Poll`'da
  `Length(take)` ile yazılır, abonelik defterinde 13. alan olarak kalıcılaşır.
- Yükleme geriye uyumlu: 6 alan (eski), 12 alan (PendCount yok → 0 = bilinmiyor),
  13 alan. Tutarsız kombinasyonlar (PendId=0 iken adet dolu; PendId>0 iken adet < 1)
  fail-closed reddedilir.
- `Ack`: kilitten sonra `PollRange(channel, PendFrom, PendUpTo)` ile kanal bazında
  yeniden sayar; `PendCount > 0` ise **eşitlik zorunlu**, değilse
  `teslimat gunlugu ile tutarsiz (beklenen N, bulunan M); ACK reddedildi` ve sayaç/imleç
  değişmez. Eski 12 alanlı dosyada (adet bilinmiyor) sayım 0 ise ACK yine reddedilir
  (sessiz sayım yok).
- Taşma denetimi: `Int64(Delivered) + Int64(cnt) > High(Integer)` →
  `teslimat sayaci tasmasi`, sayaç bozulmaz.
- İdempotentlik ve lease yeniden teslimi korunur: tekrar ACK sayaç artırmaz; lease
  dolunca aynı aralık yeni kimlikle açılır, `PendCount` yeniden yazılır.

**Yeni kalıcı kapı:** `tests/events_delivered/events_delivered.lpr` (E1..E9 + E8b).
- Yeşil: `SONUC: 81 PASS, 0 FAIL`.
- E8: segment gövdesi kesilip sicil boşluğu oluşursa yükleme **reddedilir** (fail-closed).
- E8b: defterdeki adet 99'a bozulursa ACK `tutarsiz` hatası verir, sayaç/imleç 0 kalır.
- E9: `Delivered = MaxInt-1` → `tasma` hatası, sayaç bozulmaz.

**Regresyon:** `events_delivery_migration` 238/0, `events_jobs_concurrency` 154/0,
`event_scale` (evbench) 30/0.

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
