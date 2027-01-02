> **Reviewed HEAD:** `239e471e2e75e6b96c55e2f7e01e7ded1a3a790f` (2026-12-20)
> **Güncel tam süit (HEAD `239e471`; 112 kapı listesi sabit):** Windows FPC 3.2.4 i386 `111 PASS / 1 SKIP / 0 FAIL` (`build/s9/gates_full32.log`, 4341 PASS / 0 FAIL / 11 SKIP alt kontrol), WSL FPC 3.2.2 `linux-x86_64` `108 PASS / 4 SKIP / 0 FAIL` (`build/s9/gates_wsl13.log`, taze çalışma dizini); Windows tek SKIP `pg_client_matrix` (gerçek PostgreSQL istemcisi yok); WSL SKIP'leri `pg_client_matrix`, `interop_external` (pyarrow yok), `fixtures_openssl`, `selftest_openssl` (OpenSSL DLL yolu verilmedi) — SKIP'ler PASS sayılmadı. Ara WSL logları (`gates_wsl11.log` eski artık dizin; `gates_wsl12.log` `repl_v3 d11` kilit zaman aşımı, aynı ikili 5 taze dizinde 270 PASS / 0 FAIL) silinmedi, tarihsel kayıttır. Makine okunur: `docs/finalization/gate_summary.csv` (112 satır, Windows koşusu) + `notrun_register.csv` (9 satır). Önceki Win32 3.2.2 / Win64 3.2.2 / WSL tur 6 / tur 10 / `7feddd3` sayıları bu HEAD'de yeniden koşulmadı (tarihseldir).
> **SKILL25 range DELETE/UPDATE (`write_gates`, 1 ısınma + 30 tekrar, `PROFILE_MATCH=yes`, `ERRORS=0`, Windows FPC 3.2.4 i386, Python 3.14.0, SQLite 3.50.4; ölçüm HEAD `da4f3e3`, sonrasında `239e471` yalnız `wal_limit` güvenlik düzeltmesi — ölçümler yeniden koşulmadı):** p50 VDB/SQLite oranı — Profil A (`DurableOnFlush=1` ↔ WAL+FULL): bulk 100K 2,467x, bulk 1M 2,889x, autocommit 10K 1,043x, autocommit 100K 1,081x, point_delete 1,077x, range_delete_500 1,489x, range_delete_10k 2,417x, range_delete_100k 2,566x, update_10k 2,259x, update_100k 2,558x (10/10 ≤3x PASS); Profil B (`DurableOnFlush=0` ↔ WAL+NORMAL): 2,417x, 2,856x, 2,790x, 2,378x, 2,248x, 2,963x, 2,892x, 2,549x, 2,544x, 2,653x (10/10 ≤3x PASS). Nihai ≤1,25x hedefi FAIL (0/10, oranlar ~1,49x–2,96x); Profil A p95/p99 `range_delete_10k` 4,158x/3,400x ve `update_100k` 3,545x/3,689x >3x. Karar: **`FAIL — WRITE PERFORMANCE STILL BLOCKING`** (ilk zorunlu ≤3x p50 kapısı ayrıca PASS). Çıktılar `build/s9/skill25_base_A/`, `skill25_base_B/` (baseline `bd09b6a`), `skill25_final_A/`, `skill25_final_B/`; ayrıntı `docs/finalization/SKILL25_RANGE_DML_REPORT.md`. Doğruluk: `tests/skill25_dml` 78 PASS / 0 FAIL (`build/s9/s25dml_run.log`, HEAD `da4f3e3`), WSL 14 zorunlu regresyon 14/14 PASS (`build/s9/s25_regs1.log`); `wal_limit` 25 PASS / 0 FAIL (`239e471`). Adalet sınırları: VDB `CheckpointBytes=8 MB` otomatik checkpoint vs SQLite WAL checkpoint zamanlaması birebir aynı değil; VDB WAL byte süreç içi sayaçla ölçülmedi (NOT-RUN), `wal_bytes` commit sonrası 0 raporlanır; `TPkOrdCache` prefill'de dolar; SQLite tarafı Python `sqlite3` `cur.execute`/commit süresidir. H31 geri alındı.
> **Son değişiklikler:** `0fb4bd3` (flat batch write-set), `bd09b6a` (page-local UPDATE doğruluk, CRC seal `InstallPage`, 100K gates), `da4f3e3` (`FreeEmptyPages` FindFrame yeniden okuma + `BatchDeleteWithOld` tek geçiş tombstone), `239e471` (`AddPending` LSN yükseltmesinde `PageSeal`; `wal_limit` kurtarma sonrası CRC hatası düzeldi). `docs/finalization/SKILL25_RANGE_DML_REPORT.md` bu HEAD'de eklenen SKILL25 teslim raporudur.

# Açık Sorunlar — VDB V3

**Tarih:** 2026-12-16 (revizyon: P2 kök neden 2 + `RebuildDiskIdxBulk` SetLength + `gate_idle_lock` WAL yarış düzeltmesi)
**Kod tabanı:** `daa990a34168410d379599a9b272ac349e332644` (teşhis tabanı; düzeltmeler sonrası P4 `c40fcd6`, P5 `d5ac6d4`, P6 `9d8bf65`, P7 `6dca6f0`, P1-D/4 `b380193` + P2 kök neden 2 / `RebuildDiskIdxBulk` / `VDbBackendV3.BeginBatch` WAL yarış düzeltmesi çalışma ağacı)
**Kaynak:** `docs/finalization/SQLITE_BENCHMARK_REPORT.md` (§4 AŞAMA 2, §14 yazma yolu, §15 toplu yazma, §16 kapanış, §17 UPDATE yolu, §18 bellek indeksi damgası, §19 P6, §20 P7, §21 P1-D/4, §22 P2 kök neden 2) ve tam kapı koşusu
(**107 kapı → 103 PASS, 4 SKIP, 0 FAIL** — `build/s9/gates_full22.log`, bkz.
`docs/finalization/FINAL_AUDIT_REPORT.md` revizyon bloğu ve `gate_summary.csv`).
SKIP listesi: `pg_client_matrix`, `fixtures_openssl`, `selftest_openssl`, `tls_client`.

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

**DURUM: TAMAM (kaynak düzeltmesi + yeşil kapı `subquery_in` + 1M'de OOM'suz doğrulama).**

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

### DÜZELTİLDİ (P1-B) — 2026-12-13

**Kök neden (ölçümle doğrulandı, iki katman + üç çağrı yeri):**

1. **Alt sorgu önbelleği devre dışıydı.** `EvalExpr`'in `TSqlInNode` dalı
   `SubResult(inN.SubSelect, Row, ColNames)` çağırıyordu; `SubResult` ise
   önbelleği yalnız `OuterRow = nil` iken kullanıyor. Dış satır daima dolu
   olduğundan **ilgisiz (uncorrelated)** alt sorgu her dış satır için
   yeniden koşuyordu. Üstelik dış satır bağlamıyla koştuğu için sonucu
   **bozabiliyordu** (aşağıdaki A5 kırmızı kanıtı).
2. **INT/BOOL kolonlarda kova yoktu.** `ct <> VCT_STR` dalı her dış satır
   için M satırlık **çizgisel** tarama yapıyordu (`VDbCmpValEx`, O(N×M)).
   INT kolonlar `'5.0'` ile `'5'` ayrımı yüzünden metin kovasından bilinçli
   olarak dışlanmıştı; bu yüzden `bench.val` (INT) hep çizgisel yoldaydı.
3. Aynı kusur `TSqlQuantNode` (ANY/SOME/ALL) ve `TSqlSubqueryNode`
   (EXISTS / skaler) dallarında da vardı.

**Düzeltme (`VDbExecutor.pas`):**
- Yeni `FInSetInt: TDictionary<Pointer, TDictionary<string, Byte>>` —
  INT kanonik kovası (`IntToStr(Int64)` anahtarı). Kurulumda çevrilemeyen
  değer varsa `''` anahtarı eklenir ve arama **tip duyarlı çizgisel** yola
  düşer; yani `'5.0'`/`'5'` semantiği korunur (A7 kapısı).
- `Execute` kapsamında `FInSetInt` kurulur/yıkılır (`FInSetCache` ile aynı
  yaşam döngüsü, iç sözlükler `Free`).
- İlgisiz alt sorgular artık `SubResult(..., nil, nil)` ile **bir kez**
  çağrılır (`IN`, `ANY/ALL`, `EXISTS`/skaler dahil) → önbellek devreye girer.
- `''` anahtarı "hash'lenemez değer var" işaretçisidir; kanonik tam-sayı
  anahtarı asla `''` olamaz, dolayısıyla yanlış eşleşme imkânsız.

**Önce / sonra (aynı sonda, `build/s9/p1b_probe`, dim = 100 satır):**

| Ölçek | Önce | Sonra |
|---|---:|---:|
| 5.000 | 1.702.305 µs (1,70 s) | **12.132 µs** |
| 20.000 | 14.640.179 µs (14,64 s) | **48.133 µs** |
| 100.000 | **Out of memory** | **252.707 µs** |
| 200.000 | — (koşulamadı) | **550.231 µs** |
| 1.000.000 | — (koşulamadı) | **2.776.571 µs** (2,78 s, OOM yok, heap sabit 49,2 MB) |

Referans: `val < 100` (indeks yolu) 209-230 µs. Yani 20k'da IN alt sorgu
artık düz koşulun ~200 katı değil, ~200 µs mertebesinde bir ek yük.

**Boyut bağımsızlığı** (`build/s9/p1b_probe2`, 20k dış satır, alt sorgu
1 / 10 / 100 / 1000 satır): IN(select) **1.575 / 1.618 / 1.696 / 2.341 µs**
→ satır başına maliyet alt sorgu boyutundan bağımsız (1→1000 satır: 1,5x).
IN(literal liste) 288-459 µs (ayrıştırma + kova kurulumu farkı).

**Kırmızı → yeşil kanıt:**
- **Kırmızı** (`build/s9/subq_red_run.sh`, geçici `-dVDB_P1B_OLD` ile eski
  davranış, `build/s9/subq_red/red.txt`): 20k satır **16.170.245 µs**;
  **FAIL A2b** (16,17 s > 200 ms); **FAIL A5** (`IN` + NULL sonucu 0,
  doğrusu 3 — dış satır bağlamı bozulması); `SONUC: 13 PASS, 2 FAIL`.
- **Yeşil** (`tests/subquery_in`, eski yol koddan çıkarıldıktan sonra):
  **15 PASS / 0 FAIL**, `RUN_RC=0`; 20k = 63.260 µs.

**Kalıcı kapı:** `tests/subquery_in/subquery_in.lpr` (15 kontrol: doğruluk,
boyut bağımsızlığı, NULL/NOT IN üç değerli mantık, TEXT/REAL/ilişkili/
EXISTS/skaler/ANY, yinelenen değer, doğrusallık). `tests/run_gates.sh`'e
kaydedildi → kapı sayısı **100**.

**Tam suite (P1-B koduyla, taze):** `build/s9/gates_full11.sh` →
`GATES_RC=0`, **100 kapı → 96 PASS, 4 SKIP, 0 FAIL** (build fail / missing yok;
`build/s9/gates_full11.log`). `subquery_in` suite içinde 15 PASS / 0 FAIL,
`pk_index_agg` 14 PASS / 0 FAIL. Özet makine ile tazelendi
(`build/s9/gate_summary11.py`: `gates=100 gate_pass=96 gate_skip=4 gate_fail=0
checks_pass=3897 checks_fail=0 checks_skip=11 notrun=7`). SKIP'ler değişmedi:
`pg_client_matrix`, `fixtures_openssl`, `selftest_openssl`, `tls_client`.

**Kalan (kapatılmadı):**
(a) Genel satır-satır değerlendirme yolu akışlı yoldan hâlâ ~10x pahalı:
IN(select) ~3,2 µs/satır, `val < 100` (akışlı) ~0,012 µs/satır. Akışlı
yol IN alt sorgusunu desteklemiyor; birleştirmek ayrı iş.
(b) SQLite 100k'da ~6,5 ms; VDB 250 ms → hâlâ ~39x.
(c) 32-bit süreçte 1M 2,78 s (OOM yok ama 500 ms hedefinin üstünde).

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

**Durum (2026-12-16):** P1-D/1 ve P1-D/2 düzeltildi; **result_stream (P1-D/3) §P7'de kapatıldı**;
**1M JOIN maliyeti (P1-D/4) §P1-D/4'te kapatıldı** (1M JOIN sayımı 39,3 s → 3,26 s,
GROUP BY'lı JOIN 6,45 s → 2,91 s; akışlı JOIN aggregate + `Sk10Hash` + `GroupMap`).
`range_scan` 1M için mevcut `bench_fix2` DB'sinde p50 ~34 ms ölçüldü; CSV'deki 595-653 ms
tekrarlanmadı (fark henüz açıklanmadı, düşük öncelik).

**Etki:** `JOIN` oranı 5k 115x → 100k 84x → **1M 2267x** (karşılaştırma başına 67 ns → 55 ns →
**1,38 µs**). `range_scan` 1048x → **11958x**. `result_stream` 61,6x → **957x**.
Üçü de 100k'dan sonra sıçrıyor: plan değişikliği veya belleğe sığmama işareti.

**Kanıt durumu:** **hipotez.** `VDbExecutor.pas:24928-24962` plan seçimi okundu (indeksli nested
loop / hash join / klasik nested loop); `VdbJoinPrefersHash` (24939-24946) satır sayılarına göre
hash'i tercih edebiliyor. Hangi planın 1M'de seçildiği **`EXPLAIN QUERY PLAN` ile doğrulanmadı** —
araç/çıktı yok.

**Sıradaki adım:** 1M'de üç sorgu için gerçek planı yakala (EXPLAIN çıktısı veya geçici
plan izleme), ardından darboğazı sınıflandır (planner mı, bellek mi, sayfa önbelleği mi).

### DÜZELTİLDİ (P1-D/1) — WHERE'li aggregate PK aralığında tam taramayı hiç seçmiyordu

**Bulgu (ölçüldü, 30.000 satır `t(id PK, val, grp)`):** PK'yı sınırlayan bir `WHERE`
varken aggregate, PK daraltmasını (NarrowRows + indeks dilimi) hiç kullanmıyor; ya ham
akışla tüm tabloyu tarayıp WHERE'i satır başına çözüyordu ya da her satırı rastgele
`ReadRowEx` ile okuyordu. Nokta araması tam taramadan **yavaştı**:

| sorgu | düzeltme öncesi | düzeltme sonrası |
|---|---|---|
| `SUM(val)` tam tarama (taban) | 3.216 µs | 3.542 µs |
| `SUM(val) WHERE id = 15000` | 8.226 µs | **183 µs** |
| `SUM(val) WHERE id BETWEEN 100 AND 109` | 12.875 µs | **1.479 µs** |
| `SUM(val) WHERE id BETWEEN 100 AND 10099` | 1.347.497 µs | **117.188 µs** |
| `COUNT(*)` aynı aralık | 51 µs | 52 µs |

**Kök neden (iki katman):**
1. `ExecSelect` WHERE'li aggregate'ı genel yoldan **önce** `TryStreamGroupBy`'ye veriyordu;
   o yol tüm ham akışı tarar (`VDbExecutor.pas`, H13 dalı). PK kısıtı varsa bu tercih yanlış.
2. Genel yola düşüldüğünde `NoStatsIndexSelective` (CBO) PK için karar veremiyordu: PK
   indeksi (`t_pkey`) `Td.Idx` listesinde yok → `IdxPosOfCol = -1` → fonksiyon "seçici"
   varsayıp `Exit` ediyordu. Sonuç: dilim ne kadar geniş olursa olsun indeks yolu + satır
   başına ~135 µs rastgele okuma. Kırılma noktası ölçümle ~25 satır (10 satır: 1,47 ms <
   tam tarama 3,2 ms; 100 satır: 13,6 ms > tam tarama).

**Düzeltme (kaynak):**
- `VDbCost.pas`: `VDB_C_PK_FETCH = 1000.0` (ölçülen ~135 µs rastgele PK okuması ≈ 1000
  sıralı satır) + `VDB_C_PRED_ROW = 40.0` (ölçülen PK filtreli tam tarama satırı ≈ 5,2-5,6 µs
  ≈ 40 birim) + `VdbPkRangeIsSelective(RowCount, EstRows, IndexOnly)`.
  `VDB_C_PRED_ROW` şart: `build/s9/p1d_scan` ölçümü, PK kolonu filtresiyle tam taramanın
  satır başına **5,2 µs** (30k) / **5,6 µs** (100k) olduğunu, buna karşılık WHERE'siz akışlı
  taramanın 0,12-0,15 µs ve PK dışı kolon filtresinin 0,43-0,58 µs olduğunu gösterdi.
  Model yalnız `RowCount × 1,0` saysaydı, 1000 satır/100k gibi dilimleri yanlışlıkla tam
  taramaya düşürüyordu (ölçülen: 558 ms'ye karşı indeksle 141 ms). Global `VDB_C_IDX_FETCH`
  **değiştirilmedi** (ikincil indeks kalibrasyonu ayrı konu).
- `VDbExecutor.pas`: `TryStreamGroupBy` yalnız PK kısıtı **yokken** deneniyor
  (`VdbSelBoundsCol` ile PK kolonu sınanıyor); `NoStatsIndexSelective`'e PK dalı eklendi
  (`IdxSourceCountAll` + `IdxSourceCountBounds` → `VdbPkRangeIsSelective`); `NarrowRows`
  CBO kararı PK kolonunda aynı fonksiyonu kullanıyor (stats'lı ve stats'sız yol tutarlı).
  Sonuç kümesi değişmez: iki yol da aynı WHERE'i uygular (kapı A9 bunu doğrular).

**Kanıt:** kırmızı `build/s9/pkagg_red.txt` (8 PASS / 3 FAIL) → yeşil
`tests/pk_index_agg` **14 PASS / 0 FAIL** (`build/s9/pkagg_run.sh`). Plan kapıları:
geniş aralık `Seq Scan`, dar aralık ve nokta `Index Scan using t_pkey`. Regresyon:
`build/s9/p1a_reg.sh` 11/11 kapı geçti; `skill15_evidence` **345 PASS / 0 FAIL**
(SE6 PK eşitliği, SE11 istatistiksiz dar aralık ve PK nokta araması dahil).
Kapı `tests/run_gates.sh`'e eklendi: toplam **99 kapı**, tam koşu
`build/s9/gates_full9.log` = **95 PASS, 4 SKIP, 0 FAIL** (build/missing yok).

**100.000 satır sondası** (`build/s9/p1d_scan`, PK nokta/dilim, `val`/`grp` düz
kolonlar): nokta 201 µs; 10 satır 1,50 ms; 1000 satır %1 dilim **141 ms ve
`Index Scan using t_pkey`**; 3333 satır (%3,3) 501 ms. 30.000 satırda 1000 satır
149 ms (indeks), 10.000 satır 112 ms (tam tarama) — düzeltme öncesi 1.347 ms.

> **UYARI — bu sonda yanıltıcıydı.** Aşağıdaki P1-D/2 bölümü, aynı dilimin
> gerçek `bench_scale` şemasında (TEXT kolonlu, ikincil indeksli) **4,5x
> gerilediğini** gösterdi. Sondanın "gerileme yok" sonucu yalnız oyuncak şema
> için doğruydu; kapı + sonda yeşil olsa da gerçek iş yükü bozulmuştu.
> **İkinci tuzak:** P1-D/2 düzeltmesinden sonraki ilk bench koşusu (`p1d2`)
> hâlâ 5,2x gerilemiş göründü; oysa `build/s9/bench_s22_cmp.sh` exe'yi yeniden
> derlemiyordu ve koşu **P1-D/2 öncesi 17:43 exe'siyle** yapılmıştı
> (`VDbExecutor.pas` 18:45). Betiğe exe tazelik kontrolü + otomatik derleme
> eklendi; temiz koşu (`p1d3`) gerçek sonucu verdi (aşağıda).

### DÜZELTİLDİ (P1-D/2) — P1-D/1 gerçek `range_scan` iş yükünü 4,5x bozdu

**Bulgu (gerçek benchmark, `bench_s22_cmp.sh B 5000,100000 p1d`):** P1-D/1 sonrası
`range_scan` fazı **1.144.418 µs → 5.124.031 µs** (p50 57.195 → 254.563 µs).
Diğer bütün fazlar ±%10 bant içinde kaldı (gürültü), yani tek yapısal gerileme buydu.
P1-D/1 bu işlemde PK dilimini indekse vermişti; gerçek şemada indeks yolu daha
pahalıydı.

**Kök neden (birebir şema sondası, `build/s9/p1d_bench_probe/`):** Bench şeması
`bench(id INTEGER PRIMARY KEY, grp, val, txt TEXT)` + `ix_grp` + `ix_(val,grp)`,
100.000 satır, aynı sorgu `COUNT(*), SUM(val) ... WHERE id BETWEEN lo AND lo+999`:

| Yol | Süre (1000 satır) | Satır başına |
|---|---:|---:|
| Akışlı (`TryStreamGroupBy`, P1-D/1 öncesi) | **57,2–63,8 ms** | 0,57 µs |
| Genel + PK `Index Scan` (P1-D/1 sonrası) | 198,0 ms | 198 µs |
| Genel + `Seq Scan` | 375,5 ms | 3,76 µs |

Akışlı yol tüm tabloyu okur ama WHERE'i **derlenmiş ham ağaçla** (TRawTree) çözer;
genel yol `EvalBool` ile satır başına pahalı yüklem değerlendirmesi yapar. %1'lik
dilimde akışlı yol indeksten 3,1x, seq'ten 5,9x hızlıdır; 10 satırlık dilimde ise
indeks kazanır.

**Düzeltme (kaynak):**
- `VDbCost.pas`: `VDB_C_STREAM_ROW = 5.0` (ölçülen 0,57 µs/satır ÷ 0,117 µs taban
  = ~5 birim) + `VdbPkIndexBeatsStream(RowCount, EstRows)`:
  `EstRows × (VDB_C_IDX_PROBE + VDB_C_PK_FETCH) < RowCount × VDB_C_STREAM_ROW`.
- `VDbExecutor.pas`: `VdbPkCollectBounds` + `VdbPkSliceFromWhere` (WHERE'deki PK
  tamsayı sınırlarını AND ağacından toplar; `BETWEEN`, `=`, `<`, `<=`, `>`, `>=`,
  ters yazım `5 < id` dahil; OR/NOT/ifade/tek taraflı sınır → tahmin yok) ve
  `TVSqlExecutor.PkSliceBeatsStream` (dilim ≤ 0, toplam ≤ 0, dilim ≥ toplam,
  indeks kaynağı yok → akışlı korunur). `TryStreamGroupBy` kapısı artık bu maliyet
  karşılaştırmasını kullanıyor; P1-D/1'in kaba "PK koşulu varsa akışlıyı kapat"
  kuralı kaldırıldı. Tahmin üst sınırdır (seyrek PK'da fazla tahmin → akışlı seçilir).

**Kanıt:** `build/s9/p1d_bench_probe_run.sh costgate` → range_scan 1000 satır
**63.835 µs** (P1-D/1 öncesi 57 ms ile aynı sınıf), nokta **200 µs**, %3,3 dilim
62.237 µs. `tests/pk_index_agg` **14 PASS / 0 FAIL**: nokta 225 µs, 10 satır 1.515 µs
(indeks), 10.000 satır **15.133 µs** (P1-D/1'de 111.888 µs → 7,4x iyi), GROUP BY +
aralık 2.076 µs, COUNT + aralık 77 µs. Regresyon: `p1a_reg.sh` 11/11,
`skill15_evidence` 345 PASS / 0 FAIL (SE6, SE11).

**Gerçek benchmark doğrulaması — P1-D/2 GERİLEMEYİ KAPATTI:**
Taze exe ile `bench_s22_cmp.sh B 5000,100000 p1d3` (19 PASS / 0 FAIL, dizin
`build/s9/bench3/B/5000_100000_p1d3/`). `range_scan` p50, tabana göre oran:

| Ölçek | p1a (taban) | p1d (P1-D/1) | p1d2 (bayat exe) | **p1d3 (P1-D/2)** |
|---|---:|---:|---:|---:|
| 5.000 | 2.355 µs | 20.296 µs (x8,62) | 18.330 µs (x7,78) | **2.361 µs (x1,00)** |
| 100.000 | 57.195 µs | 254.563 µs (x4,45) | 299.754 µs (x5,24) | **54.377 µs (x0,95)** |

Diğer fazlar p1d3'te tabanla gürültü bandında: 5000'de point_lookup x1,02,
group_by x0,94, tx_commit x1,02, tx_rollback x1,00, delete x0,64, update x0,99;
100k'da point_lookup x1,06, group_by x0,97, tx_commit x1,04, tx_rollback x1,03,
delete x0,93, update x0,95. İz koşusu (`pksb_trace.sh`, 100k) kararı doğruladı:
`20 PKSB total=100200 slice=1000 beats=FALSE` → akışlı yol, 54.568 µs.

Yani PK dilimi kazancı korunurken (nokta 8,2 ms → 225 µs; 10.000 satır 1.347 ms →
15 ms) `range_scan` gerilemesi tamamen kapandı.

**Kalan (kapatılmadı):**
(b) İkincil indekslerde stats'sız CBO hâlâ iyimser (`VDB_C_IDX_FETCH` global kalibrasyonu
`SE11` beklentisini bozacağı için dokunulmadı).
(c) Bu bölümün özgün hipotezi (1M JOIN/`result_stream` süperlineerliği) ayrıca açık.
(d) `VDB_C_STREAM_ROW = 5.0` ve `VDB_C_PK_FETCH = 1000.0` tek makinede ölçüldü; başka
donanımda akışlı/indeks kırılma noktası kayabilir. Sınır kontrolü `pk_index_agg` A10/A11
(geniş/dar plan etiketi) ile korunuyor, ama sabitlerin kendisi kalibre edilmedi.
(e) **`pk_index_agg` A4/A6b zamanlama kapıları sınırdadır.** Ölçüm: boş makinede 10 satır
1.515-1.621 µs, tam tarama 3.322-3.590 µs (marj ~%10); 99 kapılık suite'in derleme
aşaması sürerken (tek `fpc.exe` yükte) aynı kapı 2.238 µs / 4.446 µs ile **2 FAIL**
verdi (A4 2.238 > 2.223; A6b 3.610 > ~2.9). Yani kırılma kodda değil ölçüm
koşulundadır. Karar: eşik gevşetilmedi; kapı **boş makinede** koşulur. Suite sonrası
tekrar koşu yeşil: **14 PASS / 0 FAIL** (tam tarama 3.590 µs, 10 satır 1.621 µs).
Bu kapıyı başka bir testle paralel koşturmak yanlış kırmızı üretir.

**Taze tam suite (P1-D/2 koduyla):** `gates_full10.sh` → **99 kapı, 95 PASS, 4 SKIP,
0 FAIL, 0 BUILD FAIL, 0 MISSING** (`build/s9/gates_full10.log`); `pk_index_agg`
**14 PASS / 0 FAIL**, `index_rollback` 53/0, `events_delivered` 81/0. `gate_summary.csv`
ve `notrun_register.csv` bu koşudan makine ile yeniden üretildi
(`build/s9/gate_summary10.py`: aynı sonuç — `gates=99 gate_pass=95 gate_skip=4
gate_fail=0 checks_pass=3882`).

---

## P1-E — Yazma yolu: her commit'te WAL fsync + indeks meta kontrolü (DÜZELTİLDİ)

**DURUM: TAMAM (W-1, W-2, W-3, W-4 kaynak düzeltmeleri + 101. kapı `write_path` 20/0).**

**Bulgu (ölçüldü, `build/s9/w1_probe`, 100k satır, `DurableOnFlush=0`):**
Tek satırlık autocommit `UPDATE` **6,4-7,0 ms**; aynı iş bir transaction içinde satır başına
~0,34 ms. Fark commit yolunda. Parçalı sonda (`err_trace.txt`) maliyeti ikiye ayırdı:

| Aşama | Ölçüm |
|---|---|
| `TB peek` (indeks meta kontrolü) | 3-8 ms |
| `TB treecommit` (indeks commit) | 0 ms |
| `flushdisk` toplamı | 4-6 ms |
| backend `CM prep/wal/maint/await` | ~0-1 ms |

**Kök neden 1 (W-2):** `TVdbBackendV3.CommitBatch` toplu commit yolunda `syncLsn <> 0`
iken `DurableOnFlush` bayrağını **yok sayıp** HER commit'te WAL'i fsync ediyordu;
`Flush` yolu ise bayrağa uyuyordu. `VDbSync.VdbFlushStreamHook` ile sayıldı: 1 → 0.

**Kök neden 2 (W-3):** `VDbTable.FlushDiskIdxOnCommit` her mutasyonlu disk indeksi için
`VDbDixPeekMeta` çağırıyordu; o da `VDbOpenStreamNoFlock` ile **dosyayı her commit'te
yeniden açıp** iki meta sayfası okuyordu. Bu okuma zaten açık akıştan yapılabilir.
Yeni `TVDbDiskIdx.PeekMetaOnStream` aynı doğrulamayı (`Magic/Ver/PageSize/Height/Crc`,
en yüksek `Seq`) açık `FStream` üzerinden yapar ve konumu geri alır; Windows'ta dosya
açıkken silinemez (`FILE_SHARE_DELETE` yok), dolayısıyla tanıtıcı yerinde kalır. UNIX'te
unlink mümkün olduğu için `{$IFDEF UNIX}` altında eski taze-açan kontrol korunur.

**Kök neden 3 (W-1):** `TVDbDiskIdx` commit fsync'i `DurableOnFlush` sözleşmesine bağlı
değildi. `SyncOnCommit` eklendi (varsayılan `True` = tam dayanıklılık); `WriteMeta` ve
`Commit` koşullu fsync eder; `VDbTable` bunu **commit anında** okur.

**Ayrıca bulunan GERÇEK DOĞRULUK HATASI (W-4, önceden vardı):**
İki oturum arka arkaya commit ettiğinde ikincil indeksten okuyan sorgu **sessizce eksik**
sonuç döndürüyordu. Ölçüm: A oturumu `id=10`'u, B oturumu `id=11`'i commit eder;
A'da `SELECT g WHERE id=11` = 501 (heap doğru) ama `SELECT COUNT(*) WHERE g=501` = **0**
(indeks eksik). Sebep: `TryGetDiskIdx` önbellekteki tutucuyu **damga doğrulamadan**
döndürüyordu; doğrulama yalnız ilk attach'ta yapılıyordu. Düzeltme: `IndexStamp`
(memory-mapped `.gen`'den 1 QWord, dosya açma maliyeti yok) okunup `DixStampOk` ile
karşılaştırılır; bayatsa `DropDiskIdx` + dosyadan yeniden açma (o yol damgayı tekrar
doğrular). Kilit sırası commit yoluyla aynı (`FIdxCs` → `h.Lock`), deadlock yok.

**Kazanç (gerçek bench, `B` profili, 100k, `build/s9/bench_s22_cmp.sh B 5000,100000 w2`):**

| Faz | Önce (p50) | Sonra (p50) |
|---|---|---|
| `tx_commit` | 7.044 µs | **841 µs** (8,4x) |
| `single_insert` | 819 µs | **483 µs** |
| `tx_commit` toplam (50 op) | 349.057 µs | **46.795 µs** |
| `bulk_insert` (100k) | 9,24 s | 8,91 s |
| `tx_rollback` | 626 µs | 635 µs (değişmedi, beklenen) |

Sonda (`w1i`, 100k): tek UPDATE 895 µs, `DurableOnFlush=0` fsync=0, indekssiz kolon 532 µs,
200 UPDATE tek tx 347 µs/satır. `DurableOnFlush=1`'de tek UPDATE fsync=3 (sözleşme korunur).

**Kalıcı kapı:** `tests/write_path` (101. kapı): 20 kontrol, **zamanlama eşiği yok** —
fsync `VdbFlushStreamHook` ile, meta kontrolü `VDbDixMetaPeekCounters` ile deterministik
sayılır. Kapsam: W1/W2 fsync sözleşmesi, W3/W4 taze-açan peek = 0, kapat/aç kalıcılığı,
tek/aralık DELETE, rollback, indeksli sayım = heap sayımı, iki oturum commit'i.

**Kalan (kapatılmadı):** P3'ün kalan maliyeti (tablo yıkımı ~21-23 ms, checkpoint flush/trunc)
ve P6 yapısal kalemler (`Tree.All`, `BuildSorted`, `TVTableDb.Destroy`) — ayrıntılar bu dosyada.

---

## P2 — `bulk_insert` satır başına ~88 µs — **DÜZELTİLDİ (kök neden 1 + kök neden 2)**

**Etki (ölçülen, düzeltmeden önce):** Tek transaction içinde 100k satır: VDB **8,76 s** vs
SQLite **61 ms** (143x). `bench_scale`'in autocommit ölçümü 13,76 s idi → tek transaction
yalnızca ~%36 kazanç.

### Kök neden 1 — teşhis defterinin ortam değişkeni sorgusu (DÜZELTİLDİ)

`VDbPageStore.LockLogOn` her `NoteL` çağrısında `Trim(GetEnvironmentVariable('VDB_LOCKLOG'))`
yapıyordu. `NoteL` sıcak yolda (satır başına ~5 çağrı) ve bu ikili işlem Windows'ta **~18 µs**.
Yani defter kapalıyken bile satır başına ~90 µs'lik bir maliyet vardı; ölçülen 85-88 µs/satır
tam olarak buydu.

**Düzeltme:** değer süreç başına **bir kez** çözülüp önbelleğe alınır (`GLockLogCache`;
`-1` = çözülmedi, `0` = kapalı, `1` = açık). Davranış aynıdır: değer zaten süreç boyunca
sabittir.

**Yeşil kanıt (sonda, `build/s9/w2_run.sh`, 100k, tek tx, `DurableOnFlush=0`):**

| Faz | Önce | Sonra |
|---|---|---|
| P0 çok satırlı INSERT, PK var | 83.660 µs/1000 | **4.219 µs/1000** (23x) |
| P4 tek satırlı INSERT | 94.588 µs/1000 | **12.196 µs/1000** |
| P6 aynı INSERT, çakışma denetimi kapalı | ~3.000 µs/1000 | 3.912 µs/1000 (değişmedi, beklenen) |

Bağımsız kanıt: geçici sayaçlarla (sonradan silindi) `AcquireRead` çağrı 100.003 → `hold`
dalı 100.002, kilit dalı 1; `AcquireRead` 0,17 µs/çağrı, `NoteL` 0,20 µs/çağrı. Yani kilit
yolu zaten ucuzdu; maliyet tamamen ortam sorgusuydu.

**Gerçek bench (`bench_s22_cmp.sh B 5000,100000 p2`, 19 PASS/0 FAIL):**

| Faz (vdb, 100k) | Önce (`w2`) | Sonra (`p2`) |
|---|---|---|
| `bulk_insert` | 8.908.408 µs | **518.744 µs** (17,2x) |
| `single_insert` | 97.618 µs | **22.875 µs** (4,3x) |
| `tx_commit` | 46.795 µs | **28.380 µs** |
| `update` | 3.525.935 µs | **2.528.487 µs** |
| `delete` | 314.774 µs | **256.356 µs** |

### Kök neden 2 — ikincil indekse toplu yazım (DÜZELTİLDİ)

Sondada PK + ikincil indeksli aynı INSERT eski kodda **~85 µs/satır** idi (`P5`). Zaman
çizelgesi: `INSERT=418 ms`, `COMMIT=8,09 s`; `TCB prepare≈6,4-8,8 s` → `FLP n=100000
skiplist=464 ms, sözlük=175 ms, disk=6.848 ms` (6,848 s), heap commit 53-80 ms, ağaç `Commit`
9-24 ms. Yani maliyet `ApplyOpsToDisk` → `TVdbDiskIdx.Insert` içinde, girdi başına ~68 µs:
her Insert yaprağı `DecodeLeaf` ile string'lere çözüp `SetLeaf` ile yeniden kodluyordu.

**Düzeltme (P4 `c40fcd6` ile gelen toplu yol + bu turda bulunan hata):** `ApplyOpsToDisk`
`BULK_MIN=512` ve üzeri işlem kümelerini commit anına erteler; `FlushDiskIdxOnCommit` →
`RebuildDiskIdxBulk` eski girdileri `Tree.All` ile okur, silinenleri `BulkOld` anahtarıyla
filtreler, yeni girdileri `SortDixEntries` ile sıralar, ikisini birleştirip
`BuildSorted` ile ağacı sıfırdan O(N) inşa eder. Tek satır yolu `TVDbDiskIdx.Insert` olarak
kalır. Böylece kök neden 2'nin 68 µs/girdi maliyeti ortadan kalktı.

**Bu turda bulunan gerçek doğruluk hatası (F6, güçlendirilmiş kapıda kırmızı):**
`RebuildDiskIdxBulk` `ins` dizisini `SetLength(ins, Holder.BulkOps.Count)` ile **tüm**
operasyonlar için ayırıyor, `IsDel` olanları atlıyordu; `SortDixEntries` dizinin tamamını
(sonundaki boş `Key=''`/`Val=''` yuvalar dahil) sıralayınca boş yuvalar başa geliyor, birleştirme
döngüsü bunları ve yalnız en küçük gerçek girdileri alıp kalan güncellenmiş girdileri
**sessizce düşürüyordu**. Karışık tx (3000 UPDATE + 3000 DELETE + 1000 INSERT) sonrası
`SELECT COUNT(*) FROM c WHERE g=107` yanlış **200** dönüyordu (doğru 500; heap PK'de değer 107).
Kırmızı: `build/s9/p2gate.out` eski koşu **46 PASS, 1 FAIL — `F6c karisik tx indeks g=107
g=107 -> 200`**; `.dix` `Count/All` yine 13000 göründüğü için yalnız ağaç içeriği doğrulayan
kontroller değil, gerçek indeks sorgusu gerekliydi. Düzeltme: `VDbTable.pas`
`RebuildDiskIdxBulk` içinde `SortDixEntries` öncesi `SetLength(ins, nIns);` (tek satır).

**Yeşil kanıt (sonda, `build/s9/w2_probe/out_p2cur.txt`, 100k, tek tx, PK + `CREATE INDEX`):**

| Ölçüm | Kırmızı (`out_d1.txt`, eski kod) | Yeşil (güncel kod) |
|---|---:|---:|
| P5 toplam | **8.508.703 µs = 85,09 µs/satır** | **1.381.097 µs = 13,81 µs/satır** (`p2run2`, düzeltme sonrası) |
| P5 INSERT | 417.849 µs | 386.043 µs |
| P5 COMMIT | 8.090.854 µs | 995.054 µs |

Ara ölçüm (`p2cur`, düzeltme öncesi aynı toplu yol): 1.075.677 µs = 10,76 µs/satır; iki ölçüm
de eski koda göre ~6-8x ve hedef satır başına tek haneli µs. P0 (yalnız PK) 354.262 µs.

**Yan bulgu (DÜZELTİLDİ, latent):** `VDbDiskIdx` tampon dizileri her yeni sayfa/işlem için
`SetLength(..., N+1)` yapıyordu = O(N²) kopya (100k girdili bir indekste binlerce sayfa).
Artık kapasite ikiye katlanarak büyür (`FPageBufN/FPageBufCap/FFreeCap/FPendingCap`).

**Kalıcı kapı:** `tests/bulk_insert` (102. kapı): **47 kontrol**, **zamanlama eşiği yok**.
Kapsam: tek tx'te 20.000 satırlık çok satırlı INSERT sonrası sayım + PK içeriği, ikincil
indeksli COUNT = heap COUNT, diske yazılmış `.dix` ve `TVDbDiskIdx.TryOpen` ile `Count/All/PageCount/Height`
doğrulaması (B4/F5b/F3c), çakışan PK hatası + geri alma, ROLLBACK, kapat/aç kalıcılığı,
toplu UPDATE (anahtar değişimi), toplu DELETE sonrası indeks = heap, **karışık toplu tx**
(3000 UPDATE + 3000 DELETE + 1000 INSERT) sonrası g=107=500, g=9=1700, 13000 satır ve
kapat/aç sonrası aynı sonuç + `.dix` 13000. Kırmızı 46/1, yeşil 47/0 (`build/s9/p2gate.out`).

**Kırmızı kanıt (başlangıç):** `build/s9/bench_extra_out/A/100000/r2/bench_extra_vdb.csv`
(`bulk_1tx`); sonda `build/s9/w2_probe/out_*.txt` (`out_d1.txt` P5 8,51 s).
**Not:** `bench_scale`'in `bulk_insert` sayısı iki motor arasında tam adil değildir (VDB N/100
commit, SQLite 1 commit); `bench_extra` `bulk_1tx` adil ölçüdür.

### Yan bulgu (DÜZELTİLDİ) — `gate_idle_lock` aralıklı `EReadError` / `VFW1` WAL yarışı

P2 tam suite koşusu (`build/s9/gates_full21.log`) yalnız `gate_idle_lock` kapısında başarısız
oldu (`11 PASS, 3 FAIL`: 3. tur `EReadError: Stream read error`, 359/360 satır). Bağımsız
döngü (`build/s9/idle_loop.sh`, 12 koşu, önceki `build/s9/idle_loop.out`): **7 temiz, 5 hatalı**
— hatalar `EReadError` ve `EVdbWal: gecersiz WAL sihirli sayisi: $31574656` (`$31574656` =
`VDB_WAL_REC_FRAME` 'VFW1', yani `ReadHeader` WAL dosya başlığı yerine çerçeve başlığı okudu).
Kök neden: aynı `TVdbBackendV3` nesnesini paylaşan iki yazıcı iş parçacığından biri
`BeginBatch` içinde `TryAcquireWriteHold` sonrası `FEng.RefreshForeign` çağrısını **`FEngCs`
kapısı dışında** yapıyordu; diğer iş parçacığı `FEngCs` altında commit/WAL erişirken paylaşılan
`FWal.FStream` konumu yarışıyordu (`ReadHeader` `Position:=0` + `ReadBuffer(4096)` arasına
başka bir erişim giriyor; boş WAL'de `EReadError`, çerçeveli WAL'de `VFW1`). Düzeltme:
`VDbBackendV3.BeginBatch` içinde `RefreshForeign` `FEngCs.Enter` sonrasına alındı (WAL
tazeleme aynı kapı altında serileşir); test zayıflatılmadı. Yeşil: aynı 12 koşu döngüsü
**12/12 temiz, 14 PASS, 0 FAIL** (`build/s9/idle_loop2.out`); tam suite
`build/s9/gates_full22.log` → **107 kapı: 103 PASS, 4 SKIP, 0 FAIL** (`gate_idle_lock` 14/0,
`bulk_insert` 47/0; `checks_pass=4086`, `checks_fail=0`, `checks_skip=13`, `notrun=15`).

---

## P3 — Kapanış (close) 7-57x yavaş — **DÜZELTİLDİ (kısmen), kalan maliyet belgelendi**

**Etki (ölçülen, düzeltmeden önce):** 100k'da **88.489 µs** vs SQLite 1.551 µs. Kapanışta
checkpoint/WAL temizliği maliyeti.
**Kanıt:** `build/s9/bench_extra_out/A/100000/r2/bench_extra_vdb.csv` (`close`), `..._sqlite.csv`.
**Not:** WAL'ın 0'a indiği doğrulandı (`WAL_AFTER_CLOSE=0`), yani temizlik yapılıyor; pahalı.

### Kapanış bütçesi (sonda `build/s9/p3_probe`, 100k, `DurableOnFlush=0`)

Kapanış iki ayrı katmanda ölçüldü (mikrosaniye, QPC):

| Aşama | Süre |
|---|---|
| `TVDbSql.Destroy` | 0,1 ms |
| `TVTableDb.Destroy` (sözlükler + bellek indeksleri) | ~21-23 ms |
| `TVdbPageEngine.Close` = checkpoint + yan dosya silme + store kapat | ~46-49 ms |

Motor tarafının iç dağılımı:

| Parça | Süre | Ne yapıyor |
|---|---|---|
| checkpoint `recover` | **26,5 → 23,7 → 14,2-14,4 ms** | WAL'i baştan sona tarar, sayfaları uygular |
| checkpoint `flush` | ~6,8-8,7 ms | kirli sayfaları veri dosyasına yazar |
| checkpoint `trunc` | ~5,8 → **~1,7-1,9 ms** | `FWal.Truncate` (boy 4096 + başlık + fsync) |
| `DropSideFiles` | ~5,8-6,4 ms | `.idx` / `.wal` silme, boy sorgusu |
| `TVDbPageStore.Close` | ~1,9 ms | ikinci `Flush(True)`, trim, `.gen` kapatma |

`recover`'in içi (geçici sayaçlarla, sonradan silindi): `hdr` oku 1,6 ms + yük oku 2,7 ms +
sayfa CRC 2,3 ms + bekleyen liste 3,4 ms + tekil sayfa uygulama 5,8 ms (1157 sayfa, ~4,8 µs/sayfa)
+ döngü/konum gideri ~5,7 ms. Yani **küçük `ReadFile` çağrıları varsayımı yanlıştı**: gerçek
okuma toplamı yalnız ~4,3 ms.

### Düzeltme 1 (KALICI) — döngü koşulundaki `FStream.Size`

`TVdbPageWal.Recover` döngüsü `while FStream.Position < FStream.Size do` idi. `THandleStream.Size`
her erişimde `FileSeek(0, soFromEnd)` sistem çağrısı yapar; bu **kare başına bir kez** (ölçülen
1164 kare) tetikleniyordu. Boy bir kez `scanEnd`'e okunur; tarama boyunca dosya yalnız
büyüyebildiği ve büyüme sonraki artımsal taramada (`FScanPos`) görüldüğü için semantik değişmez.
Ölçülen kazanç: `recover` 26,5 → 23,7 ms, kapanış toplamı ~3 ms azaldı.

### Düzeltme 2 (KALICI, test altyapısı) — kapı yardımcılarında kapanış sızıntısı

Altı kapının (`write_path`, `close_path`, `bulk_insert`, `index_rollback`, `pk_index_agg`,
`subquery_in`) `function OpenEnv(...): TEnv;` biçimindeki yardımcısı, FPC 3.2.4'te döndürülen
managed record'un geçici kopyasını finalize etmiyordu → backend referansı süreç sonuna kadar
canlı kalıyor, **kapanış hiç çalışmıyordu**. Kanıt: düz yerel değişkenli sonda
`WAL be=nil sonrası=0` (doğru), record döndüren fonksiyonlu sonda `wal=864400` (kapanmadı).
Düzeltme: `procedure OpenEnv(..., out R: TEnv)`. Bu, testleri **güçlendirdi**: `write_path`
F2/F3 ve `close_path` K1/K5 artık gerçekten kapatıp açıyor (gevşetme değil).

### Düzeltme 3 (KALICI) — `Recover` ve `WalBodySafeToPrune` tamponlu WAL taraması + ilk commit devralma

`VDbPageWal.pas`:

1. **`Recover` 128 KB tamponlu okuma:** her karede iki ayrı `FStream.Read` (başlık + yük)
   ve `FStream.Position` okuması yerine WAL gövdesi 128 KB'lik `buf` ile toplu okunur
   (`EnsureBytes`; ~4,8 MB gövde için ~37 okuma). Kalan bayt sayacı (`remaining`, `streamLeft`)
   ile `goodPos := scanEnd - remaining` hesaplanır; MinLSN atlama yolu tampon içinde ilerler,
   gerekiyorsa `FStream.Position` ile dosyada atlar. Kare başına `SetLength(raw)` tahsisi
   kaldırıldı (`raw` yeniden kullanılır); şifresiz yolda `payload` kopyası kaldırıldı (sayfa
   CRC/PageSeal doğrulaması ve `PendingAddTo` doğrudan `@buf[payloadOff]`'tan okur;
   `PendingAddTo` artık `PByte` alır). Şifreli yol kendi `raw`/`plain`/`payload` kopyasını
   korur.
2. **İlk commit devralma:** ilk COMMIT'te `(appliedCount = 0) and (pendingCount > 0)` ise
   `pending` dizisi ve `pendingIdx` hash'i `applied`/`appliedIdx`'e devralınır (her sayfa için
   4 KB kopya + hash yeniden ekleme yapılmaz). Sonraki commit'ler ve boş commit'ler eski
   yolu (`PendingAddTo` + `PendingIndexClear`) kullanır; birleşik benzersizlik korunur.
3. **`WalBodySafeToPrune` (Truncate):** aynı 128 KB tamponlu okuyucu; `FWalVer >= 2`'de CRC
   yalnız başlık üzerinden hesaplandığından sayfa yükü okunmadan tampon içinde atlanır
   (`SkipBytes`; dosya sonu kontrolü `Int64(payLen) > remaining → Break` ile korunur).
   `FStream.Position` `finally` içinde eski konuma döner.
4. **Semantik:** torn-tail, MinLSN atlama, artımsal tarama (`FScanPos`/`FScanHdrLsn`),
   `MaxCommits` kesme, CRC/PageSeal doğrulaması, meta-son uygulama, `FWrittenLsn` yalnız
   uygulanmış commit LSN'i kuralı değişmedi.

**Kırmızı/yeşil ölçüm** (`build/s9/p3_runs.out` 3 süreç izli koşu; `build/s9/p3_runs_clean.out`
5 temiz koşu; `DurableOnFlush=0`, N=100k, aynı sonda):

| Ölçüm | Önce | Sonra |
|---|---:|---:|
| `Recover` tarama | ~18 ms (toplam 23,7 ms) | **6,8-7,0 ms** (`scan_us`) |
| `Apply` (1157 sayfa `InstallPage`) | ~5,8 ms | **6,0-6,2 ms** (`apply_us`) |
| `Recover` toplam | **23,7 ms** | **14,2-14,4 ms** (~%40 azalma) |
| `WalBodySafeToPrune` / `trunc` | ~5,8 ms | **~1,7-1,9 ms** |
| `CLOSE be` (5 temiz koşu) | 46,6 ms (tek ölçüm) | **32,8-39,3 ms**, medyan ~36,3 ms |
| `CLOSE tb` (5 temiz koşu) | 31,0 ms (tek ölçüm) | **21,2-33,7 ms**, medyan ~25,0 ms |

Not: kapanış süreleri disk/antivirus gürültüsünden etkilenir; `be` 5 koşuda 32,8-39,3 ms
aralığında, `tb` 21,2-33,7 ms aralığındadır. Yük ve WAL çıktısı sabit: `DB_BYTES_BEFORE=4796416`,
`WAL_BYTES_BEFORE=4782832`, kapanış sonrası `DB_BYTES_AFTER=4739072`, `WAL_AFTER_CLOSE=0`.
Geçici `VDB_P3TRACE` sayaçları iş bitince koddan tamamen silindi.

### Yeşil kanıt

| Ölçüm | Önce | Sonra |
|---|---|---|
| `bench_extra` `close` (100k, profil A) | 88.489 µs | **42.563 µs** (2,08x) |
| SQLite `close` referansı | 1.551 µs | 1.527 µs |
| sonda kapanış toplamı | ~72 ms | **~68 ms** (tb 21,1 + be 46,7) |

Kapanışta **WAL = 0** korunur (`WAL_AFTER_CLOSE=0`); "tek dosya" sözleşmesi ve mevcut
crash/checkpoint kapıları değişmedi.

### Kalan maliyet (kapatılmadı, dürüst sınır)

1. **`TVTableDb.Destroy` ~21-23 ms:** `FMemIdx.Free` (100k girişlik dinamik dizi) ~11,5-14,9 ms +
   `FreeIdxSkips` (skiplist düğümleri) ~7-8 ms. Çözüm arena/toplu serbest bırakma gerektirir;
   ayrı ve riskli bir tasarım işi (P6'da kapatılmadı; bkz. §P6).
2. **checkpoint `flush` 8,7 ms + `trunc` 5,8 ms:** ikisi de gerçek G/Ç. `flush` kirli sayfa
   yazımıdır (kaçınılmaz); `trunc` WAL başlığını yeniden yazıp fsync eder.
3. **`recover` 23,7 ms → 14,2-14,4 ms:** Düzeltme 3 sonrası kalan parçalar tarama ~6,9 ms
   (4,8 MB toplu okuma + 1157 sayfa CRC/PageSeal + `PendingAddTo` kopyası) ve kayıtlı 1157
   sayfanın `InstallPage` uygulaması ~6,1 ms (`StaleOnDisk` disk imajı okuma + CRC + çerçeve
   kurulumu). Her ikisi de veri bütünlüğü doğrulaması içerir; kaldırılmadı.
   **Kalan maliyet:** `TVTableDb.Destroy` ~21-33 ms (medyan ~25 ms) ve checkpoint G/Ç'si
   (`flush` ~7-8 ms + `trunc` ~1,8 ms) hâlâ toplamın büyük kısmıdır.

**Neden checkpoint kaldırılmadı/ertelenmedi:** kapanışta checkpoint + WAL budama zorunludur
("tek dosya", `WAL_AFTER_CLOSE=0` kapıları, v3.18 veri kaybı düzeltmesi, SKILL9 Fix 9ad,
SKILL10 kalıcı checkpoint sınırı). Ertelemek veri kaybı riski demektir; kabul edilmedi.

**Tam suite (`build/s9/gates_full23.log`):** **107 kapı → 103 PASS, 4 SKIP, 0 FAIL**
(`gate_idle_lock` 14/0, `bulk_insert` 47/0, `close_path` 17/0; `gate_summary.csv` makine ile
yeniden üretildi: `checks_pass=4086`, `checks_fail=0`, `checks_skip=13`, `notrun=15`; SKIP:
`pg_client_matrix`, `fixtures_openssl`, `selftest_openssl`, `tls_client`).

**Kalıcı kapı:** `tests/close_path` (103. kapı): 17 kontrol, **zamanlama eşiği yok** — dosya
boyu ve içerik tabanlı. Kapsam: K0 WAL gövdesi kapanış öncesi var, K1 kapanış sonrası
WAL ≤ 4096, K2 yeniden açılışta sayım, K3/K3b indeksli sayım = heap sayımı, K4 PK nokta
okuması, K5 ikinci çevrim, K6 +100 satır kalıcılığı, K7 DELETE sonrası kalıcılık + indeks/heap
tutarlılığı, K8 kalıntı `.tmp` yok / veri dosyası var / WAL boş.

---

## P4 — Çok satırlı UPDATE 94x yavaş — **DÜZELTİLDİ**, kalan maliyet belgelendi

**Etki (ölçülen, düzeltmeden önce):** `bench_scale` 100k'da tek cümle
`UPDATE bench SET val = val + 1 WHERE grp = 2` (~9.980 satır) **2.528.487 µs** — satır başına
~253 µs. Aynı tabloda `DELETE ... WHERE id >= keep` (95k satır) 256.356 µs (~2,7 µs/satır).
Yani **UPDATE, DELETE'in ~94 katı** maliyetindeydi; SQLite aynı işi ~26.000 µs'de yapıyordu.

**Kanıt:** `build/s9/bench3/B/5000_100000_p2/bench_scale.csv` (`update`), `.../p5/...`.

### Kök neden (ölçümle, sonda `build/s9/w1_probe`, 100k, `-dVDB_TRACE_W4`)

Sondanın ilk bulgusu varsayımı çürüttü: daraltma ve satır döngüsü **zaten ucuzdu**.
`NarrowRows` gerçekten daraltıyordu (rows = pks = 9.980, `exact=TRUE`, `scan=0`); satır döngüsü +
`RowMatches` ~1 ms, `UpdateRowInPlace` toplamı ~55 ms. Zamanın **tamamı** `FT.CommitBatch`
içindeydi: 2,8-3,8 s.

| Parça (commit içi) | Süre | Ne yapıyor |
|---|---|---|
| `diskprepare` (`PrepareDiskIdxCommit`) | **2,0-2,8 s** | satır başına `Tree.Remove` + `Tree.Insert` |
| `kvcommit` | 30-140 ms | heap commit |
| `flushdisk` | 7-10 ms | disk indeks damgası |

`ApplyOpsToDisk` her satır için ağacı ayrı ayrı güncelliyordu: her op, yaprak sayfayı
`DecodeLeaf` ile string'lere çözüp `SetLeaf` ile yeniden kodluyordu — **satır başına ~220 µs**.

### Düzeltme (KALICI) — büyük kümeler commit anında tek toplu yeniden inşa

`VDbTable.pas`:

1. **`TDixHolder.BulkOps` / `BulkOld`** — sözlük tutucuları (pk → son durum op; pk →
   **commitlenmiş** eski anahtar). `Create`'te `nil`, `Destroy`'da serbest.
2. **`ApplyOpsToDisk(..., var ATook: Boolean)`** — `BULK_MIN = 512`. Bu eşiği aşan küme
   dosyaya **hemen yazılmaz**; tutucuya devredilir (`AddOrSetValue` ile sonraki kümelerle
   birleşir). Küçük kümeler artımsal kalır: tek satırlık yazımda tüm ağacı taramak kazanç
   sağlamaz. `ATook=True` ise sözlüklerin sahipliği tutucuya geçer (çift `Free` yok).
3. **`SortDixEntries`** — yalnız *yeni* girdiler için bottom-up merge sort: yerleşik girdiler
   zaten ağaç sırasındadır, birleştirme O(N).
4. **`RebuildDiskIdxBulk`** — (a) yerleşik girdiler `Tree.All` ile sıralı okunur, (b) silinenler
   atlanır, (c) yeni girdiler sıralanıp iki sıralı dizi `CompareEntries` ile **O(N) birleştirilir**,
   (d) ağaç `Tree.BuildSorted` ile sıfırdan yazılır.
5. **`FlushDiskIdxOnCommit`** — `if h.BulkOps <> nil then RebuildDiskIdxBulk(...) else h.Tree.Commit;`

**Semantik korundu:** aynı son-durum kümesi, aynı sıralama kuralı (`Holder.Cmp`), aynı damga/imza
(`Signature`), mevcut peek/damga guard'ı ve `SyncOnCommit` ataması. Küme **commit anında, heap
commit'i başarılı olduktan sonra** uygulanır; rollback/çökme durumunda dosyaya hiçbir şey
yazılmamış olur (tutucular atılır).

### Çökme güvenliği (bu düzeltmenin açtığı boşluk, kapatıldı)

Toplu yol `Tree.Commit`'i **çağırmadığı** için `disk_index_crash` kapısının `prepage` /
`midpages` / `postpage` çökme kancaları hiç tetiklenmiyordu (kapı `CHILD SURVIVED` +
`builds=0` ile kırmızıya döndü — test gevşetilmedi). Kancalar `TVDbDiskIdx.BuildSorted` yoluna
taşındı: ilk sayfa yazımından sonra `DIX_CRASH_MID_PAGES`, sayfa yazımından önce
`DIX_CRASH_PRE_PAGE`, meta yazımından önce `DIX_CRASH_POST_PAGE` (boş tablo yolu dahil).
Yani **toplu yeniden inşa da aynı çökme matrisine tabi**; kapı yine 56/56 PASS.

### Yan bulgu kapanışı (test altyapısı, gevşetme değil)

`writer_reservation_liveness` eşzamanlılık kapısı, yazmalar hızlanınca kırmızıya döndü: ebeveyn
işi çocuğun süreç açılışından (~50 ms) önce bitiyor, ölçülen örtüşme negatife düşüyordu
(`ortusme_ms=-46/-47`). Eşik **düşürülmedi**; eşzamanlılık deterministik hale getirildi: çocuk
yazmaya başladığında `cocuk_basladi.flag` yazar, ebeveyn kendi turlarına başlamadan bu bayrağı
bekler (`WaitFlag`, 30 s). Yeni kontrol `*_cocuk_yazmaya_basladi` eklendi → 62 kontrol, 0 FAIL.

### Yeşil kanıt

| Ölçüm (100k, profil B, elma-elma) | Önce | Sonra |
|---|---|---|
| `update` | 2.528.487 µs | **671.242 µs** (3,8x) |
| `delete` | 256.356 µs | 296.277 µs |
| `bulk_insert` | 518.744 µs | 530.137 µs |
| `tx_commit` | 28.380 µs | 28.484 µs |

Profil A'da `update` 669.082 µs. SQLite aynı koşuda 26.095 µs → oran **~97x → ~25,6x**.
İzli ölçümde 3,44 s → 0,636-0,668 s ile tutarlı.

### Kalan maliyet (P6'da ölçüldü; ayrıntı ve denenen tasarımlar için §P6)

1. **Skiplist uygulaması ~250 ms** — kanonik *bellek* indeksi; ertelenmedi (okuma yolu bekleyen
   kümeden beslenir, atlanırsa "pending" semantiği değişirdi). P6: `VDbParseInt` hızlı yolu ile
   kıyaslama maliyeti düştü; toplu yeniden kurma denemesi ölçümle reddedildi.
2. **`Tree.All` ~150 ms** — 100k girdiyi string'lere çözmek. Sayfa ikilisi (binary) kopyalayan bir
   yol tasarım değişikliği gerektirir (P6'da kapatılmadı).
3. **`BuildSorted` 20-35 ms** — O(N) kodlama + yazma (P6'da kapatılmadı).
4. Kalan ~25x farkın büyük kısmı SQLite'ın B-tree sayfa düzenini yerinde güncellemesinden gelir;
   VDB'nin "tek dosya + ayrı `.dix` + damga guard'ı" sözleşmesini koruyarak bunu kapatmak ayrı bir
   tasarım işidir.

**Kalıcı kapı:** `tests/update_path/upd_path.lpr` (104. kapı): **55 kontrol, zamanlama eşiği yok**.
Kapsam: U0 kurulum, U1 tüm satırların anahtarı değişir (yeni anahtar indekste, eskisi gitti),
U2 tek tx'te iki toplu UPDATE (yalnız son değer kalır), U3 toplu UPDATE + ROLLBACK, U4 toplu +
`BULK_MIN` altı küçük ifade aynı tx'te (kuyruk birleştirme), U5 toplu UPDATE + toplu DELETE
(hayalet girdi yok), U6 UNIQUE toplu çakışma → hata + rollback + tutarlılık, U7 kapat/aç
kalıcılığı, U8 iki oturum (B'nin toplu commit'i taze oturumda doğru okunur, A'nın heap görünümü
taze), U9 indeks = heap süpürme.
**Adlandırma notu:** bu makinede `update*` ile başlayan exe adları çalıştırılamıyor
(RC=126 "Permission denied"), bu yüzden kaynak `upd_path.lpr`, exe `upd_path`.

### KAPANDI (P5) — yabancı commit sonrası bellek indeksi bayatlığı

Bu bölüm P4 turunda **açık bulgu** olarak kaydedilmişti; P5 turunda kök nedeni bulunup
kapatıldı (aşağıdaki P5 bölümü). Kısa özet: bir oturum indeksini ısıttıktan sonra **başka**
oturum commit ederse, ilk oturumun bellek indeksi bayat kalıyordu (indeks 0 satır, heap 300
satır — sessiz eksik satır). Kanıt `build/s9/p4_diag` senaryo 6: A ısınma `g=8 → 600`; B commit;
A indeks `g=1008 → 0`, A indeks `g=8 → 600`, heap `pk 3008 g=1008`. Kalıcı kapı artık
`tests/stale_idx` (105. kapı).

---

## P5 — Yabancı commit sonrası oturum içi bellek indeksi bayat — **DÜZELTİLDİ**

**Etki (ölçülen):** İndeksli okuma **sessizce yanlış** sonuç veriyordu: aynı oturumda, yabancı
bir commit'ten sonra `SELECT COUNT(*) ... WHERE g = 1008` indeks yoluyla **0**, heap taraması
**300** döndürüyordu. Veri kaybı yok; ama uygulama eski/eksik satır kümesi görüyordu. Bu, P4'ten
önce de vardı (`BULK_MIN` altındaki artımsal yolda da oluşuyor).

**Kök neden:** `TryGetIdxSource` ve `TryGetMemIndex`, oturum içi `FSkipIdx` (skiplist) ve
`FMemIdx` (dizi ön belleği) kopyalarını **hiçbir damga kontrolü yapmadan** döndürüyordu.
Disk ağacının damga/imza guard'ı (`DixStampOk`) yalnız disk ağacı okunduğunda devreye giriyor;
yabancı commit `.gen` kapsam damgasını artırıyor ama oturum içi kopyaları geçersiz kılmıyordu.
Yani kopyaların *hangi heap durumuna* ait olduğu tutulmuyordu.

### Düzeltme (KALICI) — kopyalar `.gen` damgasına bağlanır

`VDbTable.pas`:

1. **`FMemStamp: TDictionary<Int64, Int64>`** — `IdxKey` → kopyanın kurulduğu andaki `.gen`
   kapsam damgası. `Create`'te kurulur, `Destroy`'da serbest bırakılır.
2. **`NoteMemIdxStamp(k)` / `DropMemIdxStamp(k)`** — damga yaz/sil. `DropMemIdxStamp` kendi
   içinde `FIdxCs` alır (bu yüzden `FIdxCs` tutulurken çağrılmaz).
3. **Okuma yolu guard'ı** — `TryGetIdxSource` ve `TryGetMemIndex` damgayı karşılaştırır
   (`IndexStamp(TableId)`; `FKvB = nil` ise 0). Uyuşmazsa `FSkipIdx` girdisi `_Release` edilir,
   `FMemIdx` / `FMemStamp` temizlenir ve disk yolu (kendi guard'ı ile) ya da yeniden inşa
   devreye girer.
4. **Damga yazımı** — `SetIdxSkipFromEntries` kopyayı kurduğu damgayı yazar;
   `TryGetMemIndex`'in skiplist'ten malzeme ettiği dizi de güncel damgaya bağlanır.
5. **Kendi commit'imizde tazeleme** — `FlushDiskIdxOnCommit` damgayı tazeler; ayrıca
   `RefreshMemIdxStamps` (`CommitBatch` içinde, heap commit'inden sonra) bellekteki kopyaların
   damgasını tazeler. Aksi halde her kendi commit'imizden sonra gereksiz disk yoluna düşülürdü.

**Semantik:** indexli okuma artık **her zaman** heap ile aynı satır kümesini verir; bayat kopya
atılır, doğru kaynak (disk ya da yeniden inşa) devreye girer.

### Kırmızı → yeşil kanıt

| Kanıt | Eski kod (`c40fcd6`) | Yeni kod |
|---|---|---|
| `tests/stale_idx` (22 kontrol) | **14 PASS, 8 FAIL** (S1b indeks=600/heap=599; S1c 0/1; S2b 600/300; S2c 0/3000; S3a/S3b 0/3000) | **22 PASS, 0 FAIL** |
| `p4_diag` senaryo 6 | A indeks `g=1008 → 0`, `g=8 → 600` | `1` ve `599` (heap ile aynı) |

### Regresyon turunda yakalanan gerçek performans kusuru (düzeltildi)

P5'in ilk hali `index_rollback` kapısını **kırmızıya düşürdü**: `R9 tek satır rollback p50 < 5 ms`
→ **78-94 ms** (eski kod 0 ms). Kök neden: `ApplyOpsT` bekleyen işlemleri skiplist'e uyguladıktan
sonra damgayı *siliyordu*; damga bulunamayınca okuma yolu her seferinde O(n) yeniden inşa
yapıyor, bu da undo günlüğünü geçersiz kılıp ROLLBACK'i tam yeniden inşa yoluna düşürüyordu.
Düzeltme: (a) `ApplyOpsT` damgayı **korur** (`NoteMemIdxStamp`) — skiplist orada tam günceldir,
yalnız dizi kopyası bayattır; (b) kendi commit'imizde `RefreshMemIdxStamps`.

İkinci turda damga korunurken **ROLLBACK doğruluğu** bozuldu (`45 PASS, 8 FAIL`: R1/R2/R4/R6 —
"a='a1'" 1 satır yerine 0 satır). Kök neden `AbortBatch`: başarılı `IdxUndoApply`'den sonra
`DropMemIdxStamp` çağrılıyordu; damga düşünce sonraki okuma hem diziyi hem **geri alınmış
skiplist'i** atıyor, `FEngCs` tutulurken yeniden inşa da yapılamadığı için **boş indeks**
sunuluyordu. Düzeltme: `AbortBatch` damgayı **düşürmez** (undo sonrası heap tx öncesi durumdadır,
yani damganın temsil ettiği durumdadır); yalnız bayat dizi kopyası (`FMemIdx.Remove`) atılır.

### Yeşil kanıt (nihai, debug izleri temizlendikten sonra)

| Kapı | Sonuç |
|---|---|
| `tests/stale_idx` | **22 PASS, 0 FAIL** |
| `tests/index_rollback` | **53 PASS, 0 FAIL**, `p50=0 ms` (3000 → 30000 satır büyümesi yok) |
| `tests/update_path` | 55 PASS, 0 FAIL (U8d/U9 indeks=heap=300) |
| `reg_p4a` (write_path, bulk_insert, close_path) | 20/0, 12/0, 17/0 |
| `p1a_reg` (11 kapı) | wal_recovery 27/0, multi_writer 12/0, wal_crash PASS, kv_wal PASS, sql_matrix 61/0, sql_differential 33/0, btree_integrity 152/0, page_integrity 14/0, wal_db_id 12/0, events_delivered 81/0 |
| `skill15_chk` / `pkagg` | 345/0 / 14/0 |
| **Tam suite (`gates_full17`)** | **105 kapı: 101 PASS, 4 SKIP, 0 FAIL** — `checks_pass=4026`, `checks_fail=0` |

**Kalıcı kapı:** `tests/stale_idx/stale_idx.lpr` (105. kapı, **22 kontrol, zamanlama eşiği yok**):
S0 kurulum; S1 yabancı **tek satırlık** commit sonrası A'nın indeksli sayımı heap ile aynı
(eski sınıf 599, yeni sınıf 1); S2 yabancı **toplu** commit (3000 satır, `BULK_MIN` üstü) sonrası
aynı; S3 A'nın **kendi** commit'i damgayı tazeler (doğruluk korunur); S4 kapat/aç; S5 tüm
sınıfların indeks toplamı = satır sayısı (çift/kayıp girdi yok).

**Kalan maliyet:** yabancı commit sonrası ilk indeksli okuma, kopyayı yeniden kurmak zorundadır
(disk ağacından okuma ya da yeniden inşa). Bu, doğruluk için kaçınılmaz; sıcak yolda ek maliyet
yok (damga eşitse kopya kullanılır).

---

## P6 — Kalan maliyet kalemleri (P3/P4 artıkları) — **DÜZELTİLDİ (yapısal 3 kalem + ParseInt)/kalan Destroy ölçümle belgelendi (Düzeltme 1)**

**Kapsam:** P3'te kalan `TVTableDb.Destroy` ~21-23 ms; P4'te kalan skiplist uygulaması ~250 ms,
`Tree.All` ~150 ms, `BuildSorted` 20-35 ms ve `delete`/`tx_rollback` %10-16 farkı.

### Düzeltme 1 (KALICI) — `VDbParseInt` hızlı yolu (tüm INT anahtarlı karşılaştırmalar)

`VDbTable.pas` `VDbParseInt` (satır 1927): taşma denetimi her rakamda
`if uq > (lim - QWord(d)) div 10 then Exit(False);` biçiminde bir **QWord bölmesi** yapıyordu.
Bu bölme; `VDbIdxCmp` (INT/BOOL anahtar) → `TIdxSkipCmp.FullCompare` → skiplist ekle/sil,
`TDixCmpAdapter.CompareEntries` → `SortDixEntries` / `RebuildDiskIdxBulk` birleştirmesi ve
disk ağacı aramaları gibi **her kıyaslamada iki kez** çalışıyordu (100k'lık toplu UPDATE'te
milyonlarca kez). Düzeltme: **18 haneye kadar** (`<= 999.999.999.999.999.999 < High(Int64)`)
denetimsiz birikim; 19. haneden itibaren eski denetimli (taşmalı) yol aynen çalışır. Davranış
değişmez (taşma reddi, negatif `Low(Int64)` özel durumu, baştaki/sondaki boşluklar).

**Ölçüm (profil B, 100k satır, `bench_scale`):**

| Metrik | Taban (d5ac6d4) | `VDbParseInt` hızlı yolu |
|---|---|---|
| `update` | 707.910 µs | **657.852 µs** (-%7; aynı gün en iyi tekrar 594.978 µs, -%16) |
| `delete` | 317.824 µs | **307.139 µs** (en iyi tekrar 281.587 µs, -%11) |
| `bulk_insert` | 556.591 µs | 517.957 µs |
| `tx_commit` | 29.118 µs | 28.617 µs |
| `tx_rollback` | 12.910 µs | 12.140 µs |

Dürüst sınır: aynı gün makinede koşu gürültüsü %20-50 aralığında değişti (SQLite `update`
25,2-31,7k µs arası); bu yüzden yüzde değerleri yön göstergesidir, ölçülen tekrar aralığı
verilmiştir. Mekanizma kesindir (bölme kalkar), davranış mevcut `sql_memory` taşma/CAST
testleriyle (`CAST('9999999999999999999999' ...)` reddi) korunur.

### Denenip GERİ ALINAN iki tasarım (ölçümle reddedildi)

1. **Toplu skiplist yeniden kurma (`FlushIdxSkipBulk`, `lastOp.Count >= 512`):**
   `TVDbBTree.All` + silinenleri at + yeni girdileri sırala + O(N) birleştir + `LoadSorted`.
   Derlendi, doğru çalıştı; ancak `bench_scale` update **820-1021k µs**, delete **680-779k µs**,
   bulk_insert **560-590k µs** —**belirgin regresyon**. Geçici iz (`VDB_P6TRACE`): 100k için
   `all=15 ms, keep=31, new=94, sort=78, merge=47, load=31` — karşılaştırma (~0,4-0,5 µs/kıyas)
   artı 4 kez 100k string kopyalaması artımsal `Insert`'ten pahalı. **Tümü geri alındı.**
2. **`RebuildDiskIdxBulk` sıralı `dels` dizisi + `BuildSorted` `EncodeLeafSlice`:**
   Derlendi; ölçüm 752-1272k update / 346-535k delete ile gürültü içinde kaldı ve geri alındı
   (davranış aynı, kazanç doğrulanamadı; doğrulanmayan tasarım değişikliği bırakılmadı).

### Düzeltme 2 (KALICI) — `TVDbDiskIdx.All` ve `BuildSorted` yapısal maliyetleri

**Kırmızı kanıt (`build/s9/p6_probe_run.out`, 100k girdi, 903 sayfa):** `BuildSorted`
17,5-20,7 ms; `All` 35,4-37,2 ms; `bench_scale` B 100k (`p6_trace`): `update` 599.940 µs,
`delete` 253.020 µs; trace: `All` 32,4 ms / 30,4 ms, `BuildSorted` 24,4 / 18,7 ms,
`merge` 74,3 / 26,2 ms.

- `VDbDiskIdx.BuildSorted` (1416): yaprak/iç sayfa aday dizileri `SetLength(E, cnt+1)`,
  `SetLength(S, j+1)`, `SetLength(cur, j+1)`, `SetLength(nxt, j+1)` ile her girişte büyüyordu
  (FPC'de her büyüme tüm kayıt dizisini kopyalar; refcount işlemleri). Artık geometrik
  kapasite (`eCap` 64→×2, `curCap` 64→×2, `sCap` 16→×2, `nxtCap` 16→×2); `EncodeLeaf`,
  `EncodeInt`, `LeafSize`, `IntSize` özel metotları `ACount` parametresiyle dilimin yalnız ilk
  `ACount` girdisini kodlar/boyutlar (tüm çağrılar güncel). Sayfa bölme sınırı, `CrashPoint`
  (`PRE_PAGE`/`MID_PAGES`/`POST_PAGE`), `WriteMeta`, `DropCache` ve imza aynen korunur.
- `VDbDiskIdx.All` (2008): `CursorFirst`/`CursorNext` her yaprak geçişinde iç sayfayı
  `DecodeInt` ile tümüyle çözüp geçici `TVDbDixEntries`'e kopyalıyordu; sonuç dizisi de
  `AppendEntry` ile 64'ten ikiye katlanıyordu. Artık kendi yol yığınıyla (`pathNo`/`pathIdx`)
  yaprak hücreleri doğrudan `ReadLeafCell` ile sonuca yazılır, üst seviyede yalnız sıradaki
  çocuk işaretçisi `IntChildAt` ile okunur; sonuç boyutu `FNKeys` (makul üst sınır
  `FPageCount * (DIX_PAGE_SIZE div 16)` içindeyse) ile önceden ayrılır, gerekirse ×2 büyür.
  Derinlik/boş sayfa hata davranışı ve sıralı çıktı korunur.
- `VDbTable.RebuildDiskIdxBulk` (12943): silinecek eski girdiler için
  `IntToStr(Length(Key)) + ':' + Key + Val` geçici string'i ve `TDictionary<string,Boolean>`
  yerine `Holder.BulkOld.TryGetValue(old[i].Val, oldKey) and (oldKey = old[i].Key)` eşleşmesi
  (pk tekil; semantik aynı, tahsis/hash yok).
- `VDbTable` çok kolonlu indeks karşılaştırması: `VDbIdxPartBounds` (parça sınırlarını
  kopyalamadan bulur; yeni `<uzunluk>:<deger>` ve eski `#1` biçimi), `VDbIdxParseIntSlice`
  (`VDbParseInt` ile birebir boşluk/işaret/18 hane hızlı yol/taşma kuralı), `VDbIdxCmpSlice`
  (INT/BOOL'da kopyasız, FLOAT/DECIMAL'da mevcut ayrıştırma, diğerlerinde bayt karşılaştırma)
  eklendi; `VDbIdxPartCmp` artık iki `VDbIdxPartBounds` + `VDbIdxCmpSlice` çağırır;
  `VDbIdxPartOf` aynı kuralları `VDbIdxPartBounds` üzerinden uygular. Böylece
  `SortDixEntries`/`RebuildDiskIdxBulk` birleştirmesi ve disk ağacı karşılaştırmaları her
  parça için `StrToIntDef(Copy(...))` + `Copy` tahsisi yapmaz.

**Yeşil ölçüm:** Probe 100k girdi (`p6_probe_run3.out`): `BuildSorted` **13,3-15,6 ms**,
`All` **18,8-21,5 ms**, `All+BuildSorted` 19,2 → 13,8 ms. `bench_scale` B 100k
(`build/s9/p6_trace4.out`): `update` 599.940 → **365.375 µs** (-%39), `delete` 253.020 →
**219.763 µs** (-%13), `bulk_insert` 488.243 → 474.988, `tx_commit` 28.254 → 28.972,
`tx_rollback` 10.388 → 10.293 µs. Trace: update rebuild `all` 32,4 → 14,7 ms, `prep` 58,9 →
24,3 ms, `merge` 74,3 → 36,4 ms, `build` 24,4 → 14,3 ms, commit 206,6 → 101,1 ms; delete
`all` 30,4 → 13,9, `merge` 26,2 → 19,7, `build` 18,7 → 11,9, commit 82,2 → 52,3 ms.
Geçici `VDB_P6TRACE` izleri koddan tamamen silindi (kalıcı `VDbParseInt` yorumu dışında iz yok).

**Kalıcı kapı `tests/multi_idx_cmp/multi_idx_cmp.lpr`** (run_gates'e eklendi, 108. kapı):
A1-A4 `VDbIdxPartOf` yeni/eski/bozuk/taşma; B1 `VDbIdxPartCmp` ile
`VDbIdxCmp(VDbIdxPartOf(..))` diferansiyel testi (24 anahtar × Part 0..2 × VCT_INT/BOOL/STR/
FLOAT/DECIMAL; NULL, negatif, boşluk, `+`, `007`, 18/19 hane, Int64 sınırları, FLOAT/DECIMAL,
bozuk/legacy dahil); B2 `VDbIdxMultiCmp` parça parça diferansiyel; C1-C9 uçtan uca SQL:
çok kolonlu `ix_ab(a,b)`, 1200 satır toplu INSERT, indeksli sayımlar, kapat/aç; 512+ satırlık
toplu UPDATE (`RebuildDiskIdxBulk`→`BuildSorted`) ve toplu DELETE, her aşamada `.dix` `TryOpen`,
`Count`, `All` (sıralı), `Verify` ve kapat/aç sonrası korunma → **117 PASS, 0 FAIL**.

### Kalan kalem (kapatılmadı — yapısal, dürüst sınır)

1. **`TVTableDb.Destroy` ~21-33 ms:** `FMemIdx.Free` (~11,5-14,9 ms: 100k giriş × 3 string
   refcount serbest bırakma) + `FreeIdxSkips` (~7-8 ms: skiplist düğümleri). Arena/toplu serbest
   bırakma ayrı ve riskli tasarım işi; P3'teki değerlendirme geçerliliğini koruyor.
2. **Toplu skiplist uygulaması ~107-250 ms (update'te):** P4'te kalan `skip` maliyeti; P6
   kapsamındaki önceki toplu skiplist tasarımı regresyondan dolayı geri alınmıştı (yukarıda).
   Artımsal `Insert`/`Remove` yolu korunur; kanonik bellek indeksi tasarım kararıdır.
3. **`delete`/`tx_rollback` %10-16 farkı:** ölçüldü — `VDbParseInt` hızlı yolu delete'i
   iki tarafta da iyileştirdi; tx_rollback farkı ~10k µs'de koşu gürültüsü içindedir, ayrı bir
   regresyon kaynağı ölçülmedi.

### Regresyon ve tam suite (P6 sonrası)

| Kapı | Sonuç |
|---|---|
| `reg_p4a` (write_path, bulk_insert, close_path, index_rollback) | 20/0, 12/0, 17/0, 53/0 (p50=0 ms) |
| `p1a_reg` (10 kapı) | wal_recovery 27/0, multi_writer 12/0, wal_crash PASS, kv_wal PASS, sql_matrix 61/0, sql_differential 33/0, btree_integrity 152/0, page_integrity 14/0, index_rollback 53/0, wal_db_id 12/0, events_delivered 81/0 |
| `tests/update_path` | **55 PASS, 0 FAIL** |
| `skill15_chk` / `pkagg` | 345/0 / 14/0 |
| `tests/stale_idx` | **22 PASS, 0 FAIL** (tam suite içinde) |
| **Tam suite (`build/s9/gates_full18.log`)** | **105 kapı: 101 PASS, 4 SKIP, 0 FAIL** — `checks_pass=4026`, `checks_fail=0` |

**Geçici iz temizliği:** `VDB_P6TRACE` izi geri alınan blokla birlikte koddan tamamen silindi
(`grep -n "VDB_P6\|P6TRACE\|EncodeLeafSlice\|SKIP_BULK_MIN\|FlushIdxSkipBulk" VDbTable.pas VDbDiskIdx.pas`
→ yalnız kalıcı `VDbParseInt` yorumu eşleşir).

---

## P6-devam — Toplu UPDATE skiplist uygulaması ve `DeleteEntry` tek geçiş — **DÜZELTİLDİ**

**Kapsam:** P6 sonrası açık kalan iki kalem: (1) toplu UPDATE'te kanonik bellek indeksi
(`skip`) maliyeti (~107 ms / 250 ms ölçümleri), (2) `TIdxSkip` üzerinde silme+undo kopyası
için `FindEntry` + `Remove` ikili tam ağaç geçişi.

**Kırmızı kanıt (100k girdi, `DurableOnFlush=False`, ix_bench_grp, 10k satır UPDATE grp=2;
`build/s9/tmp_probe/out.log`, tek autocommit UPDATE):**
`prep=14,162 ms`, `skiploop=63,295 ms`, `disk+tail=7,261 ms`, `total=84,719 ms`;
`UPDATE_GRP=314,100 ms` civarı, `find=10000`. `skiploop` içinde `FindEntry` + `Remove`
aynı düğümü iki kez geziyordu; ayrıca yaprak içi kaydırmalar string referansı koruyan
atama döngüsüyle yapılıyordu ve `VDbIdxCmp` INT/BOOL anahtarlarını her kıyaslamada
`VDbParseInt` ile ayrıştırıyordu.

**Düzeltme (KAYNAK, kalıcı):**
- `VDbBTree.pas`: `DeleteEntry(const Key, Value; out E): Boolean` eklendi; silinen girdinin
  TAM kopyasını (`Key`/`Value`/`Cov`) tek geçişte döndürür, `Delete` bunu çağırır.
  `DeleteRecEx(N; const E; var Old: TVDbSkipEntry)` `Old`'u `var` ile taşır (özyinelemede
  doğrudan `out` alanları boşaltıyordu); `DeleteEntry` yerel `oldEntry` ile çalışır ve `E`'yi
  yalnız başarıda doldurur, başarısızlıkta `E` boş kalır.
- `VDbBTree.pas`: yaprak kaydırma `Move` + `FillChar` ile **sahiplik transferi** yapar;
  `FScratch: TVDbSkipEntryArray` (`Create`'te `FMaxKeys+2`) iki adımlı tampon olarak kullanılır
  (kaynak yuvalar sıfırlanır, referans sayımı bozulmaz). Ekleme ve silmede döngüsel string
  ataması kaldırıldı. Tek adımlı `Move` (kaynağı sıfırlamadan) string refcount'unu bozup
  `FindEntry`'de `Cov=''`/AV verdirdiği için geri alındı; iki adımlı `FScratch` yolu B+tree
  kapılarında doğrulandı.
- `VDbTable.pas`: `TIdxSkip.RemoveEntry(Key, Pk; out E)` `List.DeleteEntry`'yi çağırır;
  `FlushIdxPending` artık `FindEntry` + `Remove` ikilisi yerine tek `RemoveEntry` kullanır;
  undo girdisi yalnız gerçekten silinen (`haveUe`) girdi için yazılır (Cov dahil aynen korunur).
- `VDbTable.pas`: `VDbIdxCmp` VCT_INT/BOOL için `VDbIdxCanonInt` hızlı yolu: kanonik ondalık
  tam sayı (opsiyonel `-`, boşluksuz, `+` yok, baş sıfır yok, tek `0` pozitif, ≤18 hane)
  ayrıştırmadan işaret/uzunluk/bayt sırasıyla karşılaştırılır; bu biçime uymayan her anahtar
  eski `VDbParseInt` + `CompareStr` yoluna düşer. Davranış birebir aynıdır (18 hane sınırı
  `VDbParseInt` ile aynı).

**Yeşil ölçüm (aynı sonda, 3 koşu; `build/s9/tmp_probe/run3.out`):**
`skiploop` 63,3 → **38,8-42,8 ms** (`rem` 19,1-21,1 / `add` 14,5-16,3 ms); `prep` 15,3-16,3 ms;
`disk+tail` 8,0-9,4 ms; `total` 84,7 → **62,1-68,5 ms**; `UPDATE_GRP` 299,5-314,8 ms.
Kapanışta `Destroy freeidxskips` 17,9-21,2 ms, `CLOSE tb` 18,1-21,4 ms, `CLOSE be`
8,5-12,6 ms (`skipdict`/`freediskidx`/`memidx`/`memstamp` ~0,01-0,14 ms).

**Kalıcı kapı `tests/bulk_update_idx/bulk_update_idx.lpr`** (run_gates'e eklendi, 109. kapı;
exe adı `bui` — bu makinede `bulk_update_idx.exe` Permission denied verebildiği için):
D1/D2 `TVDbBTree.DeleteEntry` alan eşitliği (Key/Value/Cov), silme sonrası `Count`/invariant,
MaxKeys 4/8/96 ile tüm silme sırası, olmayan girdide `False` + `E` boş; D3 eski `Delete`
sözleşmesi; C1 `VDbIdxCmp` VCT_INT/BOOL diferansiyel (31 anahtar × 31 × 2; kanonik, baş sıfır,
boşluk, `+`, 18/19 hane, taşma, bozuk, NULL); U1 toplu UPDATE (autocommit) eski anahtar
kalmıyor; U2 toplu UPDATE + ROLLBACK (Cov dahil geri gelir); U3 toplu UPDATE + DELETE aynı tx;
U4 BULK_MIN altı UPDATE/DELETE; U5 kapat/aç sonrası disk indeksi kalıcı → **37 PASS, 0 FAIL**.
Hedefli kapılar (`build/s9/p7_run.out`): `multi_idx_cmp` 117/0, `bulk_insert` 47/0,
`update_path` 55/0, `index_rollback` 53/0, `stale_idx` 22/0, `disk_index_integration` 50/0,
`disk_index_scale` 17/0, `bulk_update_idx` 37/0.

**Geçici iz temizliği:** `VDbTable.pas` içindeki tüm `VDB_TMP_TRACE` iz kodu kaldırıldı
(`grep` → 0 eşleşme); `VDbBTree.pas` `DeleteRecEx` kullanılmayan değişkeni temizlendi.

**Tam suite (`build/s9/gates_full25b.log`):** 109 kapı → **105 PASS, 4 SKIP, 0 FAIL**
(`checks_pass=4240`, `checks_fail=0`, `checks_skip=13`, `notrun=15`; SKIP'ler yalnız
`pg_client_matrix`, `fixtures_openssl`, `selftest_openssl`, `tls_client`). İlk tam koşu
(`build/s9/gates_full25.log`) `copy_read_lock` kapısında bir kez `child_ready.txt: sharing
violation` (exit 217) verdi; aynı exe ayrı dizinlerde 5/5 kez `26 PASS, 0 FAIL` döndü
(`build/s9/crl_rerun1..5.log`), test değiştirilmedi — aralıklı Windows dosya paylaşım
zamanlaması; tekrarlanan tam koşu temiz geçti.

**Açık kalan:** `TVTableDb.Destroy` (~FMemIdx + `FreeIdxSkips` ~18-22 ms), P3 `recover`
(~14,3 ms: tarama + `InstallPage`) ve checkpoint G/Ç'si, `range_scan` 1M düşük öncelikli açık not.

---

## P7 — `result_stream` 1M imleçte O(n²) gezi — **DÜZELTİLDİ**

**Kapsam:** P1-D/3 (`result_stream`): `TVdbRowCursor.NextChunk(256)` ile 1M satırı parça parça
okuma. İçerik zaten doğruydu; sorun **performanstı**.

**Kırmızı kanıt (düzeltme öncesi, `build/s9/p7_cur1m_run.sh`, 1M satır, 256 satır/parça):**
toplam **351.768.201 µs (~351,8 s)**, 3.908 parça. Parça süreleri tarama ilerledikçe
azalıyordu (chunk 1: 202.593 µs → chunk 3500: 15.374 µs): her parça kalan tüm dosyayı
baştan sona tarıyordu. Geçici `P7TRACE` izi her parçanın tüm dosyayı ~125 ms'de gezdiğini
gösterdi (`resume=0 scanms=125 stopPage=4`, `resume=4 scanms=125 stopPage=7`).

**Kök neden:**
- `VDbPageHeap.pas`: `TScanRawPageProc` bir **`procedure`** idi (Boolean dönüş yok);
  `TVdbHeap.ScanAllRawPaged` geri çağrımın `False` dönüşünü yok sayıyordu.
- `VDbBackendV3.pas`: parça dolunca `StreamCbRawPaged` yalnız `FStreamAbort := True` yapıp
  sonraki çağrılarda erken çıkıyordu; motor ise tüm sayfaları (1M satır) gezmeye devam
  ediyordu. Sonuç: her `NextChunk` kalan dosyanın tamamını bedavaya tarıyordu.

**Düzeltme (KAYNAK, kalıcı):**
- `VDbPageHeap.pas`: `TScanRawPageProc = function(...): Boolean of object`;
  `ScanAllRawPaged` `aborted` bayrağı ile normal hücre, overflow ve pencere döngülerinde
  `False` dönüşünde **anında** kırılır (üst döngü `if aborted then Break`).
- `VDbBackendV3.pas`: `StreamCbRawPaged` `Boolean` döndürür; callback `False` → `Exit(False)`;
  `ScanRawIterAllPaged` sonucu `not FStreamAbort` olur. Eski `ScanRawIterAll` (Boolean olmayan
  `procedure` callback yolu) etkilenmez.

**Yeşil kanıt (aynı sonda, 1M, 256 satır/parça):** open 115 µs; chunk 1 340 µs, chunk 2 205,
chunk 3 188, chunk 500 199, chunk 1000 203, chunk 3500 223; **3.908 parça, 1.000.200 satır,
toplam 828.255 µs (~0,83 s)** → **~425x hızlanma**.

**Kalıcı kapı:** `tests/result_stream/result_stream.lpr` (**106. kapı, 11 kontrol, zamanlama
eşiği yok**):
- S0: 5.000 satır (`payload` 1.000 bayt) → dosyada ~5.071 sayfa.
- S1: ilk `NextChunk(256)` sonrası erişilen sayfa sayısı (cache hit + miss deltası)
  dosya sayfa sayısının 1/3'ünden küçük olmalı. Eski kod her sayfayı iki kez gezer
  (hit+miss ~2× dosya); yeni kod yalnız ilk prefetch penceresi + meta sayfalarına dokunur.
- S2/S3: tüm parçalar eksiksiz, tekrarsız, sıralı ve payload birebir doğru; parça boyutları,
  parça sayısı, toplam satır; tükenmiş imleç tekrar `False`.
- S4: `LIMIT 300` akışlı imleci doğru satırlarla besler, sonrasında boş döner.

**Kırmızı → yeşil (kapı):**
- Eski kod tabanı (`c40fcd6` worktree, `build/s9/rs_gate_red.sh`): **10 PASS, 1 FAIL** —
  S1b `erisilen_sayfa=10025` (hits_delta=5000, misses_delta=5025; dosya 5071 sayfa, eşik 1690).
- Düzeltilmiş kod (`build/s9/rs_gate_run.sh`): **11 PASS, 0 FAIL** — S1b
  `erisilen_sayfa=460` (hits_delta=202, misses_delta=258).

**Regresyon ve tam suite (P7 sonrası):**

| Kapı | Sonuç |
|---|---|
| `reg_p4a` (write_path, bulk_insert, close_path, index_rollback) | 20/0, 12/0, 17/0, 53/0 |
| `p1a_reg` (10 kapı + 1) | wal_recovery 27/0, multi_writer 12/0, wal_crash PASS, kv_wal PASS, sql_matrix 61/0, sql_differential 33/0, btree_integrity 152/0, page_integrity 14/0, index_rollback 53/0, wal_db_id 12/0, events_delivered 81/0 |
| `tests/update_path` | **55 PASS, 0 FAIL** |
| `skill15_chk` / `pkagg` | 345/0 / 14/0 |
| `tests/result_stream` | **11 PASS, 0 FAIL** |
| **Tam suite (`build/s9/gates_full19.log`)** | **106 kapı: 102 PASS, 4 SKIP, 0 FAIL** — `checks_pass=4037`, `checks_fail=0`, `checks_skip=13` |

**Geçici iz temizliği:** `VDbExecutor.pas` içindeki tüm `P7TRACE`/`p7t`/`p7m` izleri
kaldırıldı (`grep -n "P7TRACE\|p7t\|p7m" VDbExecutor.pas` → eşleşme yok, rc=1);
`git diff --numstat VDbExecutor.pas` boş (yalnız `VDbPageHeap.pas` ve `VDbBackendV3.pas`
değişti). P7 commit'i yalnız bu iki kaynak dosya + yeni kapı + `run_gates.sh` + dokümanları içerir.

**Açık kalan (bu turda kapatılmadı):** 1M JOIN maliyeti (sayım ~43,1 s; GROUP BY'lı JOIN
~6,36 s; WHERE'siz GROUP BY ~0,34 s) — P1-D/4'te kapatıldı (aşağıya bakınız).
`range_scan` 1M'de 595-653 ms'nin tekrarlanmaması düşük öncelikli açık not.

**Ayrıca (P1-D/4):** `pg_client_matrix` `wire.cancel_request` hatası (çoklu JOIN'de iptal
gözlenmiyordu) JOIN döngülerine eklenen `TickAbort` ile düzeltildi; aynı turda `gate_idle_lock`
taze derlemede ve tam suite'te **14 PASS, 0 FAIL** verdi (önceden aralıklı EReadError;
test zayıflatılmadı).

---

## P1-D/4 — 1M JOIN maliyeti (akışlı aggregate + plan seçimi) DÜZELTİLDİ

**Kırmızı kanıt (eski kod, 1M satır `bench` × 100 satır `dim`, `build/s9/join_old_red.log`):**
`SELECT COUNT(*) FROM bench b JOIN dim d ON b.grp = d.id` → **39.295.642 µs = 39,3 s**
(CSV'deki 43,1 s'nin tekrarlanması); `SELECT b.grp, COUNT(*) FROM bench b JOIN dim d
ON b.grp = d.id WHERE d.id < 50 GROUP BY b.grp` → **6.446.475 µs = 6,45 s**.
Tek tablo `GROUP BY grp` 0,337 s (regresyon tabanı).

**Kök nedenler:**
1. `TryJoinAgg` plan seçimi (`Sk10Hash`): `DriveRight` dalında indeks probe'un matris
   katsayısı yalnız boyut oranına bağlı hesaplanıyordu; 1M COUNT JOIN'de indeks probe
   seçildi (39,3 s) oysa sağ taraf 100 satır ve hash'e sığıyor. `Sk10Mat := max(1, Sk10In
   div Sk10Out)`; lookup tarafı PK ise katsayı 1; `Sk10Out <= VDB_JOIN_HASH_MAX_ROWS` ve
   hash maliyeti indeks maliyetinden küçükse `Sk10Hash := True`.
2. `TryStreamJoin` birleşik satırları string matrisine materyalize ediyor, ardından
   `ExecGroupBy` WHERE'i tekrar değerlendirip lineer `GroupKeys` aramasıyla grupluyordu
   (~3 s). Çözüm: `ExecGroupBy`'da grup araması `GroupMap: TDictionary<string,Integer>`
   (tek kolonda hücre değeri, `#0` NULL; çok kolonda `uzunluk:değer` birleşik anahtar;
   ilk-görülme sırası korunur), `TryStreamJoin` içinde **AggMode** akışlı aggregate
   (`AggAdd` + `EmitMatch`): birleşik satır matrise yazılmadan grup anahtarı sozlukte
   aranır, COUNT/SUM/AVG/MIN/MAX sayaçları satır başına güncellenir. WHERE tüm yaprakları
   `lp`/`rp`'ye pushdown edildiyse yeniden değerlendirilmez (`FilterWhere`), değilse
   `EvalBool(WhereClause, ...)` ile satır düzeyinde uygulanır. HAVING / DISTINCT / pencere /
   QUALIFY / FOR UPDATE veya desteklenmeyen SELECT şekli → eski genel yol (`ExecJoinScan` +
   `ExecGroupBy`) aynen çalışır; LEFT JOIN'de eşleşmeyen satırlar `AggAdd`'a gider,
   `MatchCnt` sayılmaz. Hash sağ taraf yüklemesinde tek taraflı sağ predicate filtresi (`rp`)
   uygulanır.
3. `ExecJoinScan`/`MergeStep` iç döngülerinde `TickAbort` yoktu; çoklu JOIN sırasında gelen
   iptal isteği ilk `SELECT 1`'e kadar görülmüyordu (pg_client_matrix `wire.cancel_request`
   `sqlstate=None`, bağlantı hâlâ çalışıyor=False). 5 JOIN döngüsüne `TickAbort` eklendi.

**Yeşil kanıt (`build/s9/p7_one1m/run.log`, güncel kod):**
| Sorgu | Eski | Yeni |
|---|---|---|
| `SELECT COUNT(*) FROM bench b JOIN dim d ON b.grp = d.id` | 39,3 s | **3.259.034 µs = 3,26 s** |
| `... JOIN ... WHERE d.id < 50 GROUP BY b.grp` | 6,45 s | **2.909.855 µs = 2,91 s** |
| Tek tablo `SELECT grp, COUNT(*) FROM bench GROUP BY grp` | 0,337 s | 0,329 s (regresyon yok) |

**Kalıcı kapı:** `tests/join_stream_agg/join_stream_agg.lpr` (S1-S9: INNER+pushdown WHERE,
LEFT NULL, pushdown edilemeyen WHERE, GROUP BY'siz, çok kolonlu, HAVING, ORDER BY+LIMIT, boş
sonuç, NULL anahtar; **14 PASS, 0 FAIL**; zamanlama eşiği yok).

**Geçici iz temizliği:** tüm `VDB_JTRACE` izleri ve geçici süre değişkenleri kaldırıldı
(`grep -n "VDB_JTRACE" VDbExecutor.pas` → eşleşme yok).

**Regresyon / tam suite (`build/s9/gates_full20.log`):** **107 kapı → 103 PASS, 4 SKIP,
0 FAIL** — `checks_pass=4051`, `checks_fail=0`, `checks_skip=13`, `notrun=15`
(`gate_summary.csv` 107 satır). SKIP: `pg_client_matrix`, `fixtures_openssl`,
`selftest_openssl`, `tls_client` (ortamda istemci/OpenSSL yok). `join_stream_agg`
14/0, `gate_idle_lock` 14/0, `pg_client_matrix` wire bacağı 15 OK / 1 SKIP
(`wire.cancel_request OK - sqlstate=57014`).

**Kapsam dışı kalan (bilgi):** `git diff` yalnız `VDbExecutor.pas`, yeni kapı ve
`tests/run_gates.sh` kaydı; `pg_client_matrix` gerçek istemci bacakları ortamda istemci
olmadığı için SKIP.

---

## Ölçüm kapsamı dışında kalanlar (bilgi)

- **10M ölçek koşulmadı** (gerekçe: rapor §9). PASS sayılmıyor.
- **Soak 1h/6h/24h koşulmadı** (AŞAMA 3'e ait).
- 1M için **tek koşum**; 5 tekrar yalnız 5k/100k'da.
- `#24 checkpoint` süresi ayrı ölçülmedi.
- CPU süresi iki motor arasında karşılaştırılamadı (VDB'de birikimli sayaç).

---

## SKILL23 §8 / §10 — Açık Konular ve Riskler (2026-12-17, HEAD `471bc068d3dff42ec4700bb74bd884c05956150b`)

> Yukarıdaki bölümler tarihsel kayıttır. Bu bölüm bu turda doğrulanan/ölçülen ve
> açık kalan kalemlerin güncel listesidir. Ölçülmeyen hiçbir kalem "optimize edildi"
> veya "kapandı" sayılmadı.

### 1. Bu turda kapatılan gerçek hatalar

| Kalem | Kök neden | Kanıt |
|---|---|---|
| Eşzamanlı ilk açılışta `WAL dosyasi cok kucuk (0 bayt)` (nadir; bench 1M S8'de 8 koşuda 1) | `.wal` `fmCreate` ile yaratılıp başlık yazılmadan diğer açıcının `Open` etmesi | `VDbPageWal.Open` retry; `tests/wal_open_race` 3 PASS / 0 FAIL |
| `LoadSchema` geçici meşgul hatasını şema bozulması olarak maskeleme | hata sınıflaması | `schema_busy_retry` SB0–SB3 PASS (commit `3834f5a`) |
| `perf_baseline` yanlış FAIL | `GetTickCount64` ~15,6 ms kuantizasyon | QPC/`clock_gettime` mikrosaniye; eşik 3,50 değişmedi (commit `bd22e6e`, `37148fb`) |

### 2. 32/64-bit latent taşma şüphelileri (kaynak düzeltmesi YAPILMADI)

Salt okuma denetim: `build/s9/audit_32_64.md`. Disk/WAL/indeks kayıt formatları
`packed` sabit genişlikte ve 32/64 uyumlu; ancak aşağıdaki bellek içi/geçici
sayaçlar 64-bit'te 2 GB üstü tek işlem/veri ile taşma riski taşır:

1. `VDbPageWal.pas` `AppendBuffer`/`Commit`: `off/total/ncap: Integer` — tek
   işlemde ~521k+ kirli sayfa (>2 GB, x86_64) 32-bit taşma.
2. `VDbUndo.pas`: `Pointer(PtrUInt(pos))` — i386'da 4 GB üstü offset kırpma.
3. `VDbPageStore.pas` `NextLSN`: LongWord `$FFFFFFFF→1` sarma (`TVDbWalHead.LSN` QWord).
4. `VDB_MAX_PAGES=$00FFFFFF` (≈ 64 GiB) — yorumdaki "16 TiB" ve
   `VDB_MAX_DB_BYTES=1 TiB` ile çelişki; `limits` kapısı tavanı doğrulamıyor,
   `InstallPage` tavan kontrolü yapmıyor.
5. `VDbIdxFile.pas` LongWord çarpım / Int64→ReadBuffer 32-bit sayım.
6. `fs.Size` → `SetLength`/`ReadBuffer` (`VDbArrow`, `VDbEvents`, `VDbReplication`),
   `VDbChangeLog` `Integer(S.Size)`, `VDbBTree` `SetLength(Arr,FCount)`, satır
   sayaçları `Integer` (`VDbBackendV3`, `VDbTable`).

**Etki:** 1M satırlık benchmark ve 112 kapılı süit dört platformda bu sınırlara
değmeden geçti. Büyük veri/uzun süreli 64-bit kullanım için bu kalemler
düzeltilmeden "64-bit'te sınırsız ölçek" iddiası verilemez.

### 3. Kapsam dışı kalan / NOT-RUN kalan doğrulamalar

- **Gerçek PostgreSQL:** `psql`/`libpq`/`psycopg2`/`pip` yok → `pg_client_matrix` SKIP
  (77 SKIP), `sql_differential` `pg=not-run`. 4 SQL farkı sınıflandırıldı
  (`SQL_CORRECTNESS_REPORT.md`): `null_order_asc` P2 gerçek uyumluluk farkı;
  `groupby_alias` bilinçli daha katı; `SUBSTR` uygulanmamış (açık `ecUnsupported`);
  `div_by_zero` SQLSTATE eşlemesi yok.
- **Uzun soak:** 15 dk (`soak900g`) + 1 saat (`soak3600a`; sonuç `SOAK_TEST_REPORT.md`).
  6 saat ve 24 saat **NOT-RUN**; "24 saat stabil" DENMEZ.
- **Büyük veri:** 5k/100k/1M koşuldu; 2M/5M/10M **NOT-RUN** (10M 32-bit adres alanı;
  64-bit'te ayrı ortam gerekir).
- **Diğer platformlar:** ARM / macOS / BSD, 32-bit Linux, büyük-endian ortamı yok.
- **1M `subquery`/`upsert` (bench_extra):** 100k'da gözlenen OOM/maliyet kanıtı
  nedeniyle 1M'de `BENCH_EXTRA_SKIP=subquery,upsert` ile atlandı; VDB değeri NOT-RUN,
  SQLite değeri raporda ayrı verilmiştir (kıyas oranı hesaplanmadı).
- **§8 yapısal kalemler:** `TVTableDb.Destroy` bileşen ayrıştırması (`FMemIdx.Free`
  ~12–15 ms + `FreeIdxSkips` ~7–8 ms, toplam ~21–33 ms), arena/toplu serbest
  bırakma tasarımı, toplu UPDATE skiplist maliyeti, hash join bellek sınırı/fallback
  ve JOIN 2M/kardinalite plan testi bu turda YENİDEN ÖLÇÜLMEDİ; önceki turlardaki
  ölçümler yukarıdaki tarihsel bölümlerdedir ve bu turda doğrulanmamıştır.
  `merge_hash`, `join_stream_agg`, `stream_spill`, `sql_memory`, `pg_cancel`
  kapıları süitte PASS'tır (JOIN/aggregate iptal döngüleri `TickAbort`).

### 4. Ölçülen performans açıkları (kapatılmadı — dürüst kayıt)

Tümü aynı HEAD, aynı makine, aynı profil eşleşmesiyle ölçüldü
(`SQLITE_BENCHMARK_REPORT.md`, `build/s9/bench_new/`, `build/s9/bench_extra_out/`,
`build/s9/bench_workloads/runs/`).

| İş yükü | VDB / SQLite (medyan) | Not |
|---|---:|---|
| `range_scan` 1M (Profil B) | 630,55 ms / 1,03 ms ≈ **609x** | Aynı DB/exe/sorgu 20 tekrarda ~600–630 ms; SQLite indeks aralığı; VDB tarafı tam tarama yapıyor olabilir, kök neden bu turda izole EDİLMEDİ. Eski not: `bench_fix2` DB'sinde p50 ~34 ms ölçülmüş, tekrarlanmamış. |
| `range_scan` 100k (A) | 1,10 s / 1,01 ms ≈ **1084x** | — |
| `delete` 1M (B) | 1,76 s / 1,50 ms ≈ **1174x** | Audit/temizlik maliyeti; kök neden bu turda incelenmedi |
| `upsert` 100k (B) | 18,77 s / 14,66 ms ≈ **1281x** (A: 260,68x) | Autocommit tek satır upsert; 1M'de VDB NOT-RUN |
| `subquery` (`IN (SELECT ...)`) 100k (A) | 3,18 s / 68,77 ms ≈ **46,2x** | 1M'de VDB NOT-RUN |
| `join` 1M (A) | 2,32 s / 60,45 ms ≈ **38,3x** | GROUP BY'lı JOIN kıyası eski raporda 3,26 s / 2,91 s |
| `update` 1M (A) | 4,62 s / 248,34 ms ≈ **18,6x** | — |
| `point_lookup` 1M (A) | 19,42 ms / 1,57 ms ≈ **12,3x** | — |
| `recovery_open` 1M (A) | 586,11 ms / 8,78 ms ≈ **66,8x** | — |
| `close` 1M (A) | 319,07 ms / 3,62 ms ≈ **88,2x** | `TVTableDb.Destroy`/kapanış maliyeti |
| `correlated_subquery` | 5k: 2,83 s → 100k: 1745 s (**superlinear**) | 100k/1M'de `SKIPPED`; PASS sayılmadı |
| `index_lookup` 100k/1M | VDB 0,08x / 0,01x (VDB **hızlı**) | SQLite'da `IN` alt sorgusu taranıyor; VDB lehine fark |

VDB'nin SQLite'tan hızlı olduğu kalemler de vardır (`schema` 1,0x, `group_by` ~1,17x,
`index_lookup` 100k/1M, `single_insert` A 1,37x). Bu tablo optimize edilmiş bir
sonuç değil, ölçüm fotoğrafıdır.

### 5. Dürüst sınırlar

- 112 kapılı süit dört platformda 0 FAIL ile geçti; SKIP'ler (gerçek PG, `pyarrow`,
  OpenSSL DLL) PASS sayılmadı.
- Benchmark yalnız Windows FPC 3.2.4 i386 ile ölçüldü; WSL/Win64 için performans
  ölçümü YAPILMADI.
- Bu belge bir üretim onayı değildir; karar `PRODUCTION_READINESS.md` §"SKILL23 §10
  Karar Matrisi"ndedir.

## Tur A–E — Yazma Performansı Kabul Kapıları (2026-12-19, HEAD `d8d290cc1b5925bdb14812487e489c8ff37486b1`)

> Bu bölüm `VDB_V3_CRITICAL_WRITE_PERFORMANCE_SKILL.md` §7/§9 turunun güncel
> durumudur; yukarıdaki bölümler tarihsel kayıttır. Tam sayılar
> `SQLITE_BENCHMARK_REPORT.md` §"Tur A–E" ve `VDB_VS_SQLITE_KARSILASTIRMA.md` §7'dedir.

### 1. Release kapıları (1 ısınma + 5 tekrar, p50, VDB/SQLite)

| İş yükü | Profil A (durable=1 ↔ WAL+FULL) | Profil B (durable=0 ↔ WAL+NORMAL) | 3× kapısı |
|---|---:|---:|---|
| bulk_insert 100K | 1,608x | 2,446x | PASS |
| bulk_insert 1M | 2,126x | 2,484x | PASS |
| autocommit_insert 10K | 1,203x | 2,321x | PASS |
| autocommit_insert 100K | 1,156x | 1,974x | PASS |
| point_delete 100K | 0,270x | 2,182x | PASS |
| range_delete_500 | **3,333x** | **8,809x** | **FAIL** |
| range_delete_10k | **10,562x** | **15,221x** | **FAIL** |
| update_10k | **10,113x** | **13,533x** | **FAIL** |

`PROFILE_MATCH=yes`, `ERRORS=0`; ham çıktı `build/s9/wg_A_full_d8d/` ve
`build/s9/wg_B_full_d8d/`. 3× sınırı aşıldığı için Tur E kararı
**`FAIL — WRITE PERFORMANCE STILL BLOCKING`**.

### 2. H26–H30 / H31 kaydı

- Uygulanan ve push'lu: H26 (`0899ee1`, `FastKeyHash`/`ReadRowExT`/`UpdateRowInPlaceT`),
  H27 (`47e0af8`, silmede tek dizin araması + tek sayfa erişimi), H28a/b/c
  (`f8f734f`, `ce55d82`, `a03445b`), H29 (`1206e1c`, `TPkOrdCache` + PK BETWEEN
  hızlı DELETE/UPDATE), H30 (`ec370b9`, heap `PutWithOld` tek dizin sondalaması).
- H31 (bitişik undo tamponu `PutWithOldInto`/`DeleteWithOldInto`, `AppendOldToBuf`):
  ölçüldü, kazanç yok (update_cold UPD ~15,8–16,1 ms vs H30 ~14,3 ms; range_cold
  10K commit ~7,2 ms vs ~7,1 ms), **geri alındı** (`build/s9/h31_reverted.diff`).
- WSL `repl_v3` d11 FAIL kök nedeni: `WriteGroupFile` her grupta `VDbFlushDir`
  çağırıyordu; WSL 9p'de 400 grup dir fsync'i >5 s süren kardeş süreç
  `VDBREPL_LOCK_MS=5000` kilit zaman aşımına düşüyordu. Çözüm (`d8d290c`):
  dizin fsync'i `ShipOnce` sonunda parti başına bir kez; dosya verisi her grupta
  fsync. `run_repl_one.sh`: 270 PASS / 0 FAIL / 0 NOTRUN.

### 3. Açık kalan kalemler (kapatılmadı)

- **PK range DELETE 500/10K** (A ve B): `FastDeletePkRange` satır döngüsü +
  commit `ApplyBatch` `DeleteWithOld`; heap dizini `DirHash` rastgele dağılım
  (~6 MB `FDir`, L3 dışı). Gereken: PK-sıralı sayfa-yerel toplu silme veya dizin
  yapısı değişikliği.
- **UPDATE 10K** (A ve B): `FastUpdatePkRange` get + binary patch + put +
  `ApplyBatch` `PutWithOld`; aynı rastgele dizin maliyeti.
- **Autocommit durable=0 10K**: 2,321x PASS fakat marj orta; commit başına ~40,7 µs'de
  WAL 20,2 µs, hazırlık 10,3 µs, checkpoint 5,9 µs.
- **Bulk 100K/1M ve point_delete**: PASS fakat marj dar (2,1–2,5x); checkpoint
  zamanlaması (`CheckpointBytes=8 MB` vs SQLite WAL) ve `TPkOrdCache` ön-dolgu
  adaleti belgelenmiştir.
- Ölçüm yalnız Windows FPC 3.2.4 i386 içindir; WSL/Win64 performans ölçümü
  YAPILMADI. 10M tam benchmark, 6h/24h soak, gerçek PostgreSQL ve 1M subquery/upsert
  hâlâ NOT-RUN/açık.


---

# SKILL32 — Açık Konular ve Nihai Karar (2026-12-30)

> **Güncel kaynak tabanı:** `67df999fbc16a0976bce7062d16810903bf16af1` (`main`) + SKILL32 çalışma ağacı
> değişiklikleri (commit/push bu raporun kapsamında yapılmadı). Önceki **Reviewed HEAD**
> `239e471e2e75e6b96c55e2f7e01e7ded1a3a790f` ve SKILL31 `c069b0a` kayıtları yukarıda tarihsel
> olarak korunmuştur; bu bölümdeki ölçümler önceki commit'lerin sonucu olarak sunulmamıştır.

## Güncel kanıt özeti (PASS/FAIL/SKIP/NOT-RUN)

| Alan | Win i386 | WSL x86_64 | Windows x64 |
|---|---|---|---|
| SKILL31 15 kapı | PASS 15/15 (`build\s32\gates_final\15\final\summary.txt`) | PASS 15/15 (`build\s32\gates_wsl\15_final.log`) | **NOT-RUN** |
| s2extra 7 kapı | PASS 7/7 (`build\s32\gates_final\s2\final\summary.txt`) | PASS 7/7 (`build\s32\gates_wsl\s2_final.log`) | **NOT-RUN** |
| gates31 10 kapı | PASS 10/10 (`build\s32\gates_final\31\final\summary.txt`) | PASS 10/10 (`build\s32\gates_wsl\31_final.log`) | **NOT-RUN** |
| WTL WAL limit/crash/OOM | PASS 29/29 (`build\s32\wtl_win\run4.log`) | PASS 29/29 (`build\s32\wtl_wsl2\run.log`) | **NOT-RUN** |
| §1 group-commit 12 hücre | PASS 12/12 (`build\s32\final6\matrix\matrix_win.txt`) | PASS 7/12; W=32/T=1000 FAIL (rc=124, 2400 s timeout); kalan 4 **NOT-RUN** | **NOT-RUN** |
| §6 s30 çok-yazarlı autocommit | PASS 6/6 (`build\s32\gc_multi_win\results.log`) | PASS 6/6 (`build\s32\gc_multi_wsl\results.log`) | **NOT-RUN** |
| §3 ölçek (s30_scale64) | 1M PASS; 5M/10M OOM rc=217 | 1M PASS; 5M defaultcap ecLimit; 10M chunk1M PASS; 10M single/del10m 256MB cap; kısmi | **NOT-RUN** |
| §2 bellek profili | 8 PASS + 1 OOM (2M) | 11 PASS + 1 ecLimit (5M tek tx) | **NOT-RUN** |
| §4/§5 resmi benchmark | Karma; hedef aşanlar FAIL | Karma; DELETE/PK-only/autocommit 10K hedefleri aşıldı, 5M/10M ve autocommit 100K NOT-RUN (`build\s32\bench_wsl_runs\chain.log`) | **NOT-RUN** |

- Ayrıntı ve SHA'lar: `SKILL31_SOURCE_AUDIT.md`, `SKILL31_TEST_MATRIX.md`, `SKILL31_PERFORMANCE_REPORT.md`,
  `SKILL31_MULTI_SESSION_REPORT.md`, `SKILL31_INDEX_LIFECYCLE_REPORT.md` SKILL32 bölümleri.
- Kanıt dosyaları: `build\s32\bench\bench_summary.txt`, `build\s32\scale_wsl\results.log`,
  `build\s32\scale_win2\`, `build\s32\mem\win_summary.txt`, `build\s32\memwsl\wsl_summary.txt`,
  `build\s32\gates_final\`, `build\s32\gates_wsl\`, `build\s32\gc_multi_win\results.log`,
  `build\s32\gc_multi_wsl\results.log`, `build\s32\final6\matrix\matrix_win.txt`,
  `build\s32\gcwsl_final6\matrix\matrix_wsl.txt`, `build\s32\gcwsl_final6\matrix\matrix_wsl_t1000.txt`, `build\s32\sha256_final.json`.

## §8 VerifyEx kapsamı ve sınırları (özet)

- VerifyEx yalnız yapısal bütünlük kontrol eder: freelist zinciri, sayfa magic/CRC (CRC yalnız `vmFull`),
  sayfa numarası/tipi, heap hücre başlığı/anahtar tekilliği/tasma zinciri toplam baytı/sahipsiz tasma yok,
  `keys = Heap.Count`, sonunda `Checkpoint(True)` (dry-run'da atlanır). `vmWal` yalnız WAL başlık/CRC
  incelemesi yapar; torn tail bozulma sayılmaz. `vmQuick` heap hücre yürüyüşü yapmaz.
- Kapsamadığı: mantıksal COUNT/SUM/satır değerleri, ikincil indeks içeriği, SQL görünümü, UNIQUE/CHECK/benzersizlik
  kısıtları, atlanan `PageGetCell` slotları; final5'te 3 kayıt kaybında PASS vermişti.
- Bu nedenle her crash/concurrency testinde kalıcı bağımsız oracle'lar kullanılır: COUNT/SUM/SUMSEQ/MIN/MAX/checksum/probe,
  ikincil indeks sonuçlarının heap ile karşılaştırılması, PK ve UNIQUE kısıtlarının ayrı testi, checkpoint+reopen sonrası
  aynı doğrulamalar (`tests/s31_group_commit`, `tests/s32_wal_tx_limit`).

## SKILL32 §10 — Nihai kararlar

1. **Crash recovery ve durability güvenilir mi? → Koşullu; tam güvenilir değil.**
   - Kanıt: WTL 29/29 PASS Win+WSL (`COMMIT_PRE_SYNC` crash sonrası işlem yok ya da tam, `COMMIT_POST_SYNC`
     crash sonrası durabil satır korunur, `CP_BEFORE_FLUSH` checkpoint crash sonrası commit korunur,
     `ecLimit` ret sonrası hayalet/yarım commit yok, OOM enjeksiyonu rollback + canlı oracle + WAL tamponu 0,
     reopen COUNT/SUM + VerifyEx); Win+WSL gates15 `wal_crash`/`wal_recovery`/`s29_faults`/`oom` PASS.
   - Sınır: geçmişte final5 W=32/T=1000'de 31 satır kaybı (VerifyEx PASS verdi; `FWrittenBytes` düzeltmesi
     sonrası final6 Win 12/12 ve WSL W=1/2 PASS), SKILL31 W=8/T=10000 ön-fix 3 kayıt kaybı (post-fix PASS);
     WSL W=32/T=1000 zaman aşımı (rc=124) FAIL, W=4/8/16/32 × T=10000 NOT-RUN; yalnız süreç ölümü simülasyonu (gerçek güç kesintisi testi yok).
2. **Çoklu oturum güvenilir mi? → Kısmen doğrulandı; üretim için yeterli kanıt yok.**
   - Kanıt: Win 15+7+10 kapı PASS; Win 12/12 bağımsız bağlantılı matris PASS (`failed=0`, `dup_false_success=0`,
     tüm oracle'lar); WSL 7/12 PASS, W=32/T=1000 FAIL (rc=124 timeout), W=4/8/16/32 × T=10000 NOT-RUN; yapılan düzeltmeler (`Flush(False,True)`, rezervasyon
     sahibi, `RunBackgroundCheckpoint` kilit sırası, threadvar) sonrası Win matrisi temiz.
3. **Büyük transaction desteği yeterli mi? → Hayır; Design B limitleriyle sınırlı.**
   - Design B: 64 MB WAL/tx (`VDB_WAL_MAX_BYTES`), commit öncesi `ecLimit` ret
     (`WAL boyu siniri asildi (175296324 bayt > 67108864 bayt)`), temiz rollback, önceki commit'ler korunur,
     otomatik bölme yok; ayrıca 256 MB WAL tampon sert tavanı (`WAL tampon siniri asildi (268437308 > 268435456)`).
   - Kanıt: WTL 29/29; WSL `pk5m_defaultcap` rc=217, `pk10m_nowal_single`/`del10m_nowal` rc=217, `nowalcap`
     `pk5m_nowal_single` PASS, `pk10m_nowal_chunk1m`/`upd10m_idx_nowal_chunk1m` PASS; Win 2M pkonly OOM.
4. **32-bit bellek sınırı nedir? → Tek tx ~1M satır / ~350 MB tepe; 2M'de OOM.**
   - Kanıt: Win i386 1M pkonly peak RSS 352.7 MB (heap 138.8 MB, WAL buf 33.46 MB, index 37.75 MB) PASS;
     2M tek tx `rc=217 EOutOfMemory`; 5M/10M benchmark OOM (`0/30`). Hesaplanan zorunlu ihtiyaç: heap ~139 MB +
     WAL 33.5 MB + checkpoint geçici ~67 MB.
5. **64-bit bellek sınırı nedir? → 1M 356 MB; 5M chunk=500k 836 MB; update 1M 1076 MB; 10M update 4.13 GB; 10M rollback ~6 GB.**
   - Kanıt: WSL `s32_mem_profile` (peak RSS: 356.0 MB, 835.8 MB, 1076.4 MB; 5M single default `ecLimit`);
     WSL `s30_scale64` `upd10m_idx_nowal_chunk1m` RSS 4,128,012 KB, `pk10m_nowal_chunk1m` 1,483,136 KB;
     SKILL31 10M delete_rollback ~6.07 GB; 10M tek tx 256 MB tampon tavanı.
6. **PK-only INSERT hedefi karşılandı mı? → Hayır.**
   - Win 1M p50 1.273× (OK), **p95 1.649× (>1.5 FAIL)**, p99 1.325× (OK); 5M/10M OOM; chunk1m 100K/500K/1M
     hedef içi (1.220–1.447×); WSL resmi Profil A 1M tek tx p50/p95/p99 1.714/1.720/1.864× → **FAIL**
     (p50/p95 > 1.5); chunk1m 1M 1.708/1.676/1.723× → **FAIL** (p50/p95); 5M/10M NOT-RUN.
   - Darboğaz (Win 1M): WAL/checkpoint/commit baskın; WSL'de 9p/disk gecikmesi (1M commit 2.24 s,
     checkpoint 1.50 s, reopen 1.52 s, verify 1.61 s; chunk'lı commit 0.19 s).
7. **DELETE hedefleri karşılandı mı? → Hayır (Win i386 resmi 30+5).**
   - `point_delete_tx` p50 1.266× (>1.25); `range_delete_500` p95 1.735×, p99 3.191×; `range_delete_10k`
     p50 1.586×, p95 1.703×; `range_delete_idx_500` p50 1.652×; `point_delete`, `range_delete_100k`,
     `range_delete_idx_10k/100k` hedef içi. WSL: `point_delete` p50/p95/p99 1.562/1.528/1.568× FAIL,
     `point_delete_tx` 1.051/1.191/0.782× PASS, `range_delete_500` 1.451/1.348/1.264× PASS,
     `range_delete_10k` 1.908/1.713/1.973× FAIL, `range_delete_100k` 2.024/2.081/2.042× FAIL,
     `range_delete_idx_500` 2.617/2.755/2.937× FAIL, `range_delete_idx_10k` 1.041/1.021/1.024× PASS,
     `range_delete_idx_100k` 0.473/0.479/0.470× PASS (WSL SQLite 3.37.2; Win 3.50.4).
8. **Autocommit hedefi karşılandı mı? → Win i386'da Evet; WSL'de Hayır (10K p50 1.653× FAIL, 100K NOT-RUN); çok-yazarlı grup commit Win/WSL PASS.**
   - Win 10K p50 1.055×, 100K p50 1.067× (≤1.1×), COUNT/SUM/checksum eşit; tek yazar `fsync/tx=1.0`,
     `avg_group=1.0` (yapay gruplama yok); s30 çok-yazarlı Win/WSL 6/6 PASS (W=32 Win 19550 tx/s, WSL 2457 tx/s).
9. **Windows x64 doğrulaması tamamlandı mı? → Hayır, NOT-RUN.**
   - FPC 3.2.4 `x86_64-win64` bu ortamda yok; 15+7+10 kapı, 12 hücre, 1M/5M/10M, crash/checkpoint/index/OOM/WAL
     testleri Windows x64'te NOT-RUN. WSL x86_64 sonuçları Windows x64 sonucu olarak kullanılmadı.
10. **VDB V3 production-ready mi? → Hayır.**
    - Gerekçe: Windows x64 doğrulaması yok; WSL group-commit matrisi 7/12 PASS, 1 FAIL (W=32/T=1000 timeout), 4 NOT-RUN; DELETE ve 1M PK-only
      p95 hedefleri aşıldı; 32-bit 2M OOM, 5M/10M tek tx WAL limiti/tampon tavanı, 64-bit 10M RSS ~4–6 GB;
      geçmiş veri kaybı olayları (final5 31 satır; SKILL31 W=8/T=10000 3 kayıt) ve yalnız süreç ölümü
      simülasyonu; tüm bunlar bir arada değerlendirildiğinde veri bütünlüğü, recovery, çoklu oturum ve performans
      hedefleri ayrı ayrı kanıtlanmamıştır.

# SKILL33 — G Benchmark Denetimi Açık Sorunları (2026-12-31)

> Üstteki SKILL31/SKILL32 açık sorun kayıtları tarihsel olarak korunmuştur. Bu bölüm
> `8779d05` HEAD'li SKILL33 A–G kaynak durumu ve G benchmark denetimi için açık sorunları ekler.

1. **Benchmark kimliği izlenebilirlik açığı.**
   - `write_gates_meta.json` dirty working tree durumunu, gerçek compiler sürümünü (çağıran string yazılıyor), reps/warmup/hata sayısını, şemayı ve binary hash'ini kaydetmiyor. Dirty durum/ERRORS/reps yalnız `write_gates.out` ve build loglarından doğrulanabiliyor; binary SHA256 kaydı yok.
   - WSL koşularında metadata `COMPILER=FPC 3.2.4 x86_64-linux` diyor; gerçek `build/s33/bench_wsl/build.log` **FPC 3.2.2+dfsg-9ubuntu1**. Win gerçek banner `3.2.4-rc1 [2025/11/08] i386`. Eski SKILL32 ve `change_C.md` metinlerindeki WSL 3.2.4 ifadeleri de yanlış; düzeltme notu eklendi, tarihsel metin silinmedi.
   - G kapsamında runner'a otomatik dirty/compiler/binary-hash alanları eklenmedi (ölçüm aracı değiştirilmedi); bu açık H/final readiness değerlendirmesinde dikkate alınmalıdır.

2. **Ham ölçüm dosyası kaybı/ezilmesi (provenance).**
   - `build/s33/bench_win_runs/deletes/out` orijinal D baseline değil, `e59ce2c` HEAD'li erken bir D1 koşusudur; Win D baseline ham `write_gates.csv/json` kaybolmuştur. Yalnız `build/s33/D_all_baseline.txt` özeti ve `change_D.md` tablosu vardır; Win D baseline için min/max/std doğrulanamaz.
   - `bench_win_runs/pkonly_small|pkonly_1m|chunk1m/out` dosyaları `change_C.md` (03:01) sonrasında (06:33–06:45) ezilmiştir; mevcut ham dosyalar `change_C.md` Win pkonly/chunk tablosuyla uyuşmuyor (ör. 100K pkonly rapor 1.219/1.276/1.175, ham 1.245/1.326/1.457; 1M rapor 1.219/1.199/1.167, ham 1.255/1.258/1.361). C raporunun o hücreleri doğrulanamaz; aşağıdaki G raporu mevcut ham dosyaları esas alır.
   - Win C autocommit ve tüm WSL C/D dosyaları korunmuştur; WSL D baseline/final karşılaştırması geçerlidir.

3. **Dirty ağaçta ölçüm.**
   - D koşuları `e59ce2c` + commit edilmemiş `VDbPageStore.pas` Unix `pread` değişikliği + kullanıcı `VDbExecutor.pas` CRLF farkı ile yapıldı; `8779d05` commit'i ölçümden sonra atıldı. Windows'ta `pread` dalı derlenmediğinden Windows D ikilisi kaynak olarak `8779d05` ile aynı işlevsel yolu kullanır; WSL'de `pread` dalı derlenmiştir. C koşularında dirty durumu metadata'da kayıtlı değildir.

4. **Aykırı değerler ve ölçüm varyansı (gizlenmedi).**
   - Win `point_delete` VDB p99 312,055 us (p50 77,272; max 312,055; std 42,811; SQLite p99 80,099) tek aykırı tekrarla 3.896×; ortalamayı da yukarı çekiyor.
   - WSL `autocommit_insert` 10K VDB p99/max 47,927,146 us (p50 30,142,283; std 3,250,426); WSL `range_delete_500` SQLite p99 16,783 us (p50 3,809); WSL `bulk_pkonly_chunk1m` 1M SQLite max 10,720,697 / VDB max 17,687,231 (std 2,408,612 / 3,966,512). Bu hücrelerde tekrar sayısı 30+5 olsa da kuyruk/varyans yüksektir.

5. **Platform ve performans sınırları (H'ye devreden).**
   - Windows x64 FPC yok → tüm Windows x64 test/benchmark'ları **NOT-RUN**; WSL x86_64 sonuçları Windows x64 yerine kullanılmaz.
   - SQLite sürümleri farklı: Win 3.50.4, WSL 3.37.2; karşılaştırma aynı platform içinde anlamlıdır, sürümlere göre ayrı yorumlanır.
   - D DELETE hedefleri iki platformda da tam karşılanmadı (Win'de 3, WSL'de 5 iş yükü p50 hedef dışı; ayrıntı `change_D.md`). WSL 5M/10M Profil A, WSL 100K autocommit resmi 30+5 koşusu ve Windows x64 kapsamı NOT-RUN'dır.
   - G aşaması yeni test kapısı koşmadı; D'nin test kanıtları H'de yeniden doğrulanmalıdır. Final readiness kararı (READY / CONDITIONALLY READY / NOT READY) H aşamasında ve §11 kriterleriyle verilecektir; bu bölüm tek başına production-ready iddiası değildir.
---

# SKILL33 — H Açık Sorunlar ve Nihai Karar (2026-12-31)

> Önceki SKILL31/SKILL32/SKILL33-G açık sorun kayıtları tarihsel olarak korunmuştur. Bu bölüm H final regression/readiness açık sorunlarını ve nihai kararı ekler.

Kod durumu: HEAD `8779d05703852a43c903b3f72f5381799e1b38e4` (`8779d05`); A `2ba797f`, F `ae78ecc`, B/E `e59ce2c`, D `8779d05`. H'de üretim kodu değiştirilmedi; `VDbExecutor.pas` kullanıcı CRLF değişikliği dokunulmadı. Tüm H testleri Win32/i386 ve WSL x86_64'te taze derlenip koşuldu; Windows x64 FPC yok → NOT-RUN. Rapor: `build/s33/H/change_H.md`.

## H açık sorunları

1. **Windows x64 NOT-RUN.** FPC `x86_64-win64` yok; Windows x64 build/test/benchmark yapılmadı; PASS değil ve READY'i engelliyor.
2. **Büyük transaction sınırları.** Win i386 2M varsayılan WAL limiti `ecLimit`, 3M nowal PASS, 4M nowal checkpoint `EOutOfMemory` (tepe 1.525 GB); WSL 5M nowal PASS (tepe 2.02 GB), 10M 256 MB WAL tampon tavanı; Design D uygulanmadı; 5M/10M resmi Profile A NOT-RUN.
3. **Performans hedefleri tam karşılanmadı.** Win DELETE point p99 3.896×, point_tx p50 1.282×, range10k p50 1.571×, idx500 p50 1.599×; WSL point/range10k/range100k/idx500 hedef üstü; WSL 1M PK-only/chunk1M p50/p95 hedef üstü; Win autocommit 100K p50 1.182×, WSL 10K p50 1.663×; Win 1M PK-only p95 1.258× PASS. WSL baseline→final idx10k/idx100k %3–4 yavaşladı.
4. **UPDATE performansı NOT-RUN.** Profile A UPDATE benchmark'ı yok (SKILL32'de de yok); doğruluk testleri PASS.
5. **Verifier tek başına mantıksal kayıp tespit etmiyor.** `VerifyEx` yapısal + ölü slot raporu; dataset/ikincil indeks/UNIQUE/LSN doğrulaması bağımsız oracle ile yapılıyor; §11 kriteri karşılanmadı.
6. **WSL multi-session/group commit matrisi eksik.** `s31_multi_session`, `s31_group_commit`, `s30_group_commit` Win/WSL PASS; WSL §1 T=10000 uzun hücreleri ve WSL 100K autocommit resmi 30+5 NOT-RUN.
7. **Provenance açıkları.** `write_gates_meta.json` dirty/gerçek compiler/reps/hata/şema/binary hash yok; WSL metadata `FPC 3.2.4` yanlış (gerçek 3.2.2); Win D baseline ham dosyaları kayıp; Win C pkonly/chunk ham verisi `change_C.md` ile tutarsız; D final `e59ce2c` + commit edilmemiş `pread` dirty ağaçta ölçüldü (sonradan `8779d05` commit). Benchmark raporlarının doğru commit SHA taşıması kriteri bu nedenle [ ].
8. **H3 kapsamı.** Bağımsız oracle 20/20 Win/WSL PASS; 28 eski gate testinin her biri ayrı bağımsız oracle çağırmıyor; H3 kısmen.
9. **Build warning'leri.** Win 540 / WSL 404 warning, 0 error; uyarılar temizlenmedi, kaydedildi.

## H5 final readiness

| Alan | Karar |
|---|---|
| 1 Crash recovery | PASS / READY (test edilen yazılım crash kapsamı) |
| 2 Transaction durability | PASS / READY (Profile A) |
| 3 Multi-session correctness | CONDITIONALLY READY |
| 4 Large transaction support | CONDITIONALLY READY |
| 5 Memory scalability | CONDITIONALLY READY |
| 6 INSERT performance | CONDITIONALLY READY (hedefler kısmen) |
| 7 DELETE performance | CONDITIONALLY READY (hedefler kısmen) |
| 8 UPDATE performance | NOT-RUN |
| 9 Windows i386 | CONDITIONALLY READY |
| 10 Windows x64 | NOT-RUN |
| 11 Linux x86_64 | CONDITIONALLY READY |

**Nihai karar: CONDITIONALLY READY.** Win32/i386 ve Linux x86_64'te taze build 0 error, oracle 20/20, WTL 29/29, 28/28 gate PASS; veri bütünlüğü/crash regresyonu başarısızlığı yok. READY değildir: Windows x64 NOT-RUN; 5M/10M resmi Profile A NOT-RUN/limit/OOM; UPDATE performansı NOT-RUN; performans hedefleri tam değil; WSL matrisi kısmen NOT-RUN; H3 her testte bağımsız oracle kapsamı eksik; VerifyEx tek başına mantıksal kayıp tespit etmiyor; provenance açıkları sürüyor. Ayrıntı `build/s33/H/change_H.md`.

## §11 on üç kriter (H sonu)

- [x] WSL W=32 timeout kök nedeni bulundu ve giderildi (A `2ba797f`; taze `s31_multi_session` PASS; T=10000 NOT-RUN notu).
- [ ] Group commit matrisi tamamlandı (Win/WSL s30/s31 PASS; WSL T=10000 hücreleri NOT-RUN).
- [x] Bağımsız veri oracle testleri mevcut (Win/WSL 20/20).
- [ ] Verifier mantıksal veri kaybını tespit edebiliyor (yapısal; oracle gerekli).
- [x] 32-bit bellek sınırları ölçüldü (2M/3M/4M; ~281–283 B/satır).
- [x] 64-bit bellek tüketimi iyileştirildi veya kanıtlı mimari sınırı belgelendi (iyileştirme yok; 5M/10M sınırları belgeli).
- [x] WAL büyük transaction davranışı doğrulandı (WTL 29/29; 5M/10M resmi Profile A NOT-RUN).
- [x] PK-only INSERT benchmark hedefleri karşılandı veya darboğaz açıklandı (Win 1M PASS; WSL hedef üstü, darboğaz açıklandı; 5M/10M OOM/NOT-RUN).
- [x] DELETE benchmark hedefleri karşılandı veya darboğaz açıklandı (kısmen; darboğazlar D'de açıklandı).
- [x] Crash ve recovery testleri son kaynakta tekrarlandı (H taze HEAD `8779d05`).
- [ ] Benchmark raporları doğru commit SHA taşıyor (G/H provenance açıkları; metadata dirty/wrong compiler).
- [x] Windows x64 sonucu PASS veya açık NOT-RUN (açık NOT-RUN).
- [x] Final readiness raporu hazırlandı (H raporu + belge ekleri).



---

# SKILL33 — H-x64 Windows x64 Kapanışı ve Kalan Açıklar (2026-12-31)

> Önceki SKILL31/SKILL32/SKILL33-G/SKILL33-H kayıtları tarihsel olarak korunmuştur. Bu ek, H'de "Windows x64 FPC yok → NOT-RUN" olarak açık tutulan kalemi kısmen kapatır.

Kod durumu: HEAD `5e5ac835096d14b9e5eda5a490fa3ef0f26df3b2` (`5e5ac83`); çalışma ağacında kullanıcı `VDbExecutor.pas` CRLF değişikliği var (dokunulmadı, stage edilmedi). Windows x64 FPC bulundu: `C:\lazarus\fpc\3.2.4\bin\i386-win32\ppcx64.exe`, banner `Free Pascal Compiler version 3.2.2 [2026/02/20] for x86_64`, `Target OS: Win64 for x64`; RTL için `-FuC:\lazarus\fpc\3.2.4\units\x86_64-win64` ve `...\*` verildi. Ayrıntı: `build/s33/H/x64_report.md`; build özeti `build/s33/H/x64_build_summary.json`; test logları `build/s33/H/x64_gates.log`, `x64_oracle/run.log`, `x64_wtl/run.log`; benchmark `build/s33/H/x64_bench/runs/*/out/`.

## Kısmen kapanan

1. **Windows x64 derleme/regresyon:** `ppcx64.exe` (FPC 3.2.2 [2026/02/20], Win64/x64) ile 31 log: 10,285 warning / 0 error; oracle 20/20, WTL 29/29, 28 gate 28/28 PASS. Bu kalem artık test/build açısından kapandı; Win i386/WSL'den bağımsız kaydedildi.
2. **Windows x64 performans:** Profil A yeni temel ölçüm alındı (autocommit 10K, PK-only 100K/500K/1M, chunk1m 100K/500K/1M, DELETE 8 iş yükü; 30+5 alternating, ERRORS=0, gate PASS). SKILL32'de x64 tabanı yoktu; bu nedenle regresyon karşılaştırması değildir.

## Açık kalan (final karar CONDITIONALLY READY)

1. Windows x64 `autocommit_insert 100K` resmi 30+5 **NOT-RUN**; x64 `5M/10M` Profil A **NOT-RUN**.
2. UPDATE performans benchmark'ı tüm platformlarda **NOT-RUN**.
3. WSL §1 matrisi T=10000 uzun hücreleri ve WSL 100K autocommit resmi 30+5 **NOT-RUN**.
4. Performans hedefleri bütün olarak karşılanmadı (Win/WSL/x64 DELETE birçok hücrede; WSL PK 1M; Win autocommit 100K; WSL autocommit 10K). Win 1M PK p95 hedefi PASS.
5. Verifier `VerifyEx` tek başına mantıksal veri kaybını/ikincil indeks/UNIQUE/LSN'i doğrulamaz; veri bütünlüğü kanıtı bağımsız SQL oracle + VerifyEx birlikte PASS'tır.
6. H3: eski 28 gate'in her biri ayrı bağımsız SQL oracle çağırmıyor; gate assert'leri + COUNT/SUM/checksum/VerifyEx kullanılıyor.
7. Provenance: `write_gates_meta.json` dirty/gerçek compiler/reps/hata/şema/binary hash kaydetmiyor; WSL metadata FPC 3.2.4 yanlış (gerçek 3.2.2); Win D baseline ham dosyaları ezilmiş; Win C pkonly/chunk ham dosyaları raporla uyuşmuyor. x64 benchmark HEAD `5e5ac83` dirty (`VDbExecutor.pas` CRLF).
8. Büyük transaction: Design D (artımlı WAL flush) uygulanmadı; Win i386 2M varsayılan limitte `ecLimit`, 4M nowal checkpoint OOM; WSL 5M nowal PASS, 10M 256 MB tampon tavanı; otomatik bölme yok.
9. Build warning'leri (Win i386 540, WSL 404, x64 405 tam derleme) temizlenmedi; error 0.
10. x64 için `autocommit_insert 100K`, 5M/10M ve UPDATE ölçülmeden x64 performans READY denemez.

---

# SKILL33 — Perf-2: UPDATE Ölçümü ve Taze Performans Tekrarları (2027-01-01)

> Önceki SKILL33-G/H/H-x64 kayıtları tarihsel olarak korunmuştur. Bu ek H-x64 "Açık kalan" listesini günceller.

Kod durumu: HEAD `7563a8d189ae1fa9d38a07a4985f1b39536a3fd3`; üretim kodu değişmedi; `VDbExecutor.pas` kullanıcı değişikliği dokunulmadı/stage edilmedi. Ayrıntı ve tablolar: `SKILL31_PERFORMANCE_REPORT.md` Perf-2 eki; ham kanıtlar `build/s33/perf/update_report.md`, `build/s33/perf/recheck_report.md`.

## Kapanan / güncellenen maddeler

1. **UPDATE performans benchmark’ı tüm platformlarda artık ÖLÇÜLÜ** (Win i386, WSL x86_64, Win x64; 7 iş yükü, Profil A 30+5 alternating, ERRORS=0, cnt/sum/chk YES 30/30, tümü gate_3x PASS). Eski "UPDATE NOT-RUN" satırları geçersizdir. SKILL33’te UPDATE için explicit oran hedefi yoktur.

2. **Win i386 `autocommit_insert` 100K hedefi PASS**: H’deki 1.182x p50 açığı taze resmi tekrarda 1.071/1.111/1.153 (p50<=1.10, p95<=1.20, p99<=1.25) ile kapandı; varyanstı, üretim değişikliği gerekmedi.

3. **Win i386 `point_delete` p99 3.896x aykırısı** taze tekrarda tekrar etmedi (p99 0.988); p50 1.129 hedef üstü, fsync kaynaklı.

4. **WSL 1M PK-only/chunk1m** taze tekrarda 1.736/1.680/1.690 ve 1.722/1.855/1.860 ölçüldü; hedef üstü sonuç tekrarlanabilir, kök neden C raporunda (9p `TryReadGen`/syscall + dosya G/Ç).

5. **WSL `autocommit_insert` 100K resmi 30+5** tamamlandı (tablo Perf-2 ekinde); PASS sayılan gate ve veri eşleşmesi eşlik eder.

6. **Hâlâ açık:** WSL §1 matrisi T=10000 uzun hücreleri; 5M/10M resmi Profil A (Win OOM/limit, WSL tampon tavanı, x64 NOT-RUN); x64 `autocommit_insert` 100K NOT-RUN; Win/WSL/x64 DELETE bazı hücreleri hedef üstü (kök neden D raporu); provenance açıkları (meta dirty/compiler alanları, eski ham dosyalar); `VerifyEx`/H3 oracle kapsamı; büyük transaction Design D uygulanmadı; build warning’leri.

7. **Final karar değişmez: CONDITIONALLY READY.**

---

# SKILL33 — Sıra 3: Büyük Transaction ve Bellek Sınırları (2027-01-01)

> Önceki SKILL33-G/H/H-x64/Perf-2 kayıtları tarihsel olarak korunmuştur. Bu ek sıra 3 (büyük transaction / bellek) bulgularını ve sınır kararını günceller.

Kod durumu: HEAD `12429335643a8819fb935b9fff5ab3c1259362c5`; üretim kodu değişmedi; `VDbExecutor.pas` dokunulmadı/stage edilmedi. Yalnız benchmark harness’e ölçüm amaçlı `VDB_BENCH_WAL_MAX_BYTES` desteği eklendi (boş = üretim varsayılanı 64 MB; Profil A `DurableOnFlush=1` değişmedi). Ayrıntı ve tablolar: `SKILL31_PERFORMANCE_REPORT.md` Sıra 3 eki; ham kanıtlar `build/s33/perf/sira3_*`.

## Sıra 3 durumu

1. **WSL x86_64 5M tek tx resmi Profil A (30+5 alternating, WAL max=0)**: tamamlandı; cnt/sum/chk 30/30 eşleşti, ERRORS=0; oran p50/p95/p99 1.578/1.636/1.651, gate_3x PASS; INSERT hedefleri (1.10/1.20/1.25) aşılıyor.

2. **Windows x64 5M tek tx resmi Profil A (30+5 alternating, WAL max=0)**: tamamlandı; ERRORS=0; oran p50/p95/p99 1.143/1.317/1.488, gate_3x PASS (tablo raporda).

3. **10M tek tx**: WSL ve Win x64 probe (1 tekrar, resmi 30+5 değil) `VDB_WAL_BUF_MAX`=256 MB nedeniyle `ecLimit` (`WAL tampon siniri asildi (268437308 > 268435456)`); FAIL/INCOMPLETE (probe), PASS değil. Win i386 5M/10M resmi OOM kaydı (rc=217) korunur; 4M checkpoint OOM (≈281-283 B/satır).

4. **Harness sanity**: `VDB_BENCH_WAL_MAX_BYTES=1` commit’i `ecLimit` ile reddetti; `0`/boş PASS; geçersiz rc=2; Profil A durability değişmedi.

5. **Design D uygulanmadı**; gerekçe: DoCommit çerçeveleri commit anında ekler, artımlı yazma yeni crash/tx protokolü + tam E3 matrisi ister; 32-bit OOM’u çözmez; 256 MB tampon tavanı RAM’i doğrusal artırmadan aşılamaz. SKILL33 §11: 32-bit sınırlar ölçüldü, 64-bit kanıtlı mimari sınır belgelendi, WAL büyük tx davranışı doğrulandı.

6. **Süreç notu**: Win i386/x64 binary derlemeleri yanlışlıkla paralel başlatıldı; benchmark’lar sıralı koştu. Raporlandı.

7. **Hâlâ açık:** Design D ve E3 tam crash matrisi (limit sınırı/reopen); 10M tek tx resmi 30+5 (limit nedeniyle FAIL/INCOMPLETE); WSL §1 T=10000 uzun hücreleri; x64 `autocommit_insert` 100K NOT-RUN; bazı DELETE/PK-only oran hedefleri; provenance açıkları; `VerifyEx`/H3 oracle kapsamı; build warning’leri.

8. **Final karar değişmez: CONDITIONALLY READY.**

---

# SKILL33 — Sıra 4: Win x64 autocommit_insert 100K Profil A Ölçümü (2027-01-01)

> Önceki SKILL33-G/H/H-x64/Perf-2/Sıra 3 kayıtları tarihsel olarak korunmuştur. Bu ek H/H-x64/Perf-2 "Windows x64 autocommit_insert 100K NOT-RUN" maddesini kapatır.

Kod durumu: HEAD `763953f1c98ad14b227fb1be52b2bc7f94c6237e`; üretim kodu değişmedi; `VDbExecutor.pas` kullanıcı değişikliği dokunulmadı/stage edilmedi. Ayrıntı ve tablo: `SKILL31_PERFORMANCE_REPORT.md` Sıra 4 eki; ham kanıt `build/s33/perf/sira4_x64_auto100k/out/`.

- **Kapanan madde:** Win x64 `autocommit_insert` 100K resmi Profil A 30+5 alternating tamamlandı (ERRORS=0, cnt/sum/chk YES 30/30, gate_3x PASS). Oran p50/p95/p99 = 1.202/1.144/0.341 (SQLite p99 aykırı değeri 193.0 s); p50 hedefi 1.10 üzerinde, hedef üstü olarak kayıtlı.

- **Hâlâ açık:** WSL §1 matrisi T=10000 uzun hücreleri; 10M tek tx resmi 30+5 (limit); DELETE/PK-only bazı hücreleri hedef üstü; provenance; `VerifyEx`/H3 oracle kapsamı; Design D uygulanmadı; build warning'leri.

- **Final karar değişmez: CONDITIONALLY READY.**

---

# SKILL33 — Sıra 5: Provenance Sertleştirmesi ve WSL W=4/T=10000 (2027-01-01)

> Önceki SKILL33-G/H/H-x64/Perf-2/Sıra 3/Sıra 4 kayıtları tarihsel olarak korunmuştur.

Kod durumu: HEAD `295a72b5eb9984eb9a603f11f33c0a10955fb350`; üretim kodu değişmedi; `VDbExecutor.pas` kullanıcı değişikliği dokunulmadı/stage edilmedi. Ayrıntı: `SKILL31_PERFORMANCE_REPORT.md` Sıra 5 eki; ham kanıtlar `build/s33/perf/sira5_provenance_sanity/`, `build/s33/perf/sira5_wsl_w4_t10000/`.

1. **Provenance (kısmen kapandı):** `write_gates.py` (SHA256 `5f32cdfd1e6eabf2e2b50d4998970881329eca2446d75498977772a8c91a67b0`) artık `GIT_DIRTY`, `VDB_EXE_SHA256`, `META_SCHEMA=2` ve meta v2 alanlarını (`schema_version`, `git_dirty`, `git_status_porcelain`, `reps`, `warmup`, `tag`, `workloads`, `sizes_override`, `vdb_exe`, `vdb_exe_sha256`, `errors`, `error_count`) yazar; sanity PASS (RC=0, ERRORS=0, cnt/sum/chk eşleşti; `git_dirty=yes` dürüstçe kayıtlı). Eski ham dosyaların geçmiş uyuşmazlıkları geriye dönük düzeltilmedi.

2. **WSL §1 matrisi W=4/T=10000 PASS:** 40,000 tx (4×10,000), 23 PASS / 0 FAIL, `ok=40000/40000`, `failed=0`, `dup_false_success=0`, elapsed 692,817 ms (~57.7 tx/s), reopen + checkpoint `VerifyEx` ve COUNT/SUM/SUMSEQ/id/secondary index/PK/UNIQUE oracle PASS.

3. **Hâlâ açık:** WSL W=8/16/32 T=10000 hücreleri (NOT-RUN); 10M tek tx resmi 30+5 (256 MB tampon tavanı, FAIL/INCOMPLETE); Win i386 5M/10M OOM; DELETE/PK-only bazı oran hedefleri; `VerifyEx`/H3 oracle kapsamı; Design D uygulanmadı; build warning’leri.

4. **Final karar değişmez: CONDITIONALLY READY.**

---

# SKILL33 — Sıra 6: WSL W=8/T=10000 Group Commit Ölçümü (2027-01-01)

> Önceki SKILL33-G/H/H-x64/Perf-2/Sıra 3-5 kayıtları tarihsel olarak korunmuştur.

Kod durumu: HEAD `bad2be601a3ed900df09f7fc0f3b9b217b089bd0`; üretim kodu değişmedi; `VDbExecutor.pas` kullanıcı değişikliği dokunulmadı/stage edilmedi. Ayrıntı ve tablo: `SKILL31_PERFORMANCE_REPORT.md` Sıra 6 eki; ham log `build/s33/perf/sira6_wsl_w8_t10000/run.log`.

## Bulgular

1. **WSL W=8/T=10000 taze kodda FAIL:** `s31_group_commit work 8 10000` → 14 PASS/9 FAIL, `ok=79956 failed=44 retries=22000 dup_rejected=8 dup_false_success=0`, elapsed 1.984.272 ms (~40.3 tx/s). Hata: `EVdbPageStore: sayfa 712 okunamadi (konum 2916352, dosya boyu 2916352, mantiksal sayfa 713, kilit paylasimli=0 tam=1, deneme 1): eksik okuma: 0/4096 bayt` (yazar w=6, eşzamanlı dosya büyütme sırasında sayfa dosya sonunun ötesinde).

2. **Veri bütünlüğü:** `gc_false_success_zero` PASS (false=0) — 44 başarısız tx veriye yansımadı/kayıp yalnız reddedilen tx'lerde; ancak mantıksal oracle FAIL (count 79956/80000, sumw 279736/280000, sumseq 399600946/400040000, w=6 ikincil indeks 9956/10000) ve `VerifyEx` bu eksikliği tek başına yakalamadı.

3. **Tarihsel:** eski final6 binary post-fix W=8 PASS kaydı (`0e28c3ab...`) vardı; aynı test kaynağıyla taze HEAD binary (`21d6663c...`) FAIL → regresyon sinyali, ayrı kök-neden çalışması gerekir. PASS sayılmaz.

4. **WSL §1 matrisi:** W=4/T=10000 PASS (Sıra 5); W=8/T=10000 FAIL (bu ek); W=16/32 T=10000 NOT-RUN. `notrun_register.csv` güncellendi.

5. **Final karar değişmez: CONDITIONALLY READY.** Yeni açık: W=8/T=10000 sayfa okuma/büyütme yarışı (kök neden açık); önceki açıklar (W=16/32, 10M tek tx, Win i386 5M/10M OOM, DELETE/PK-only oranları, VerifyEx/H3, Design D, build warning’leri, provenance) korunur.

---

# SKILL33 — Sıra 7: WSL W=8/T=10000 TrimToLogical Gen Düzeltmesi ve Yeniden Ölçüm (2027-01-01)

> Önceki SKILL33-G/H/H-x64/Perf-2/Sıra 3-6 kayıtları tarihsel olarak korunmuştur.

Kod durumu: önceki HEAD `5232b6e`; üretim kodu olarak yalnız `VDbPageStore.pas` değişti (`TrimToLogical` içinde `BumpGen`; SHA256 `581ec159...`); `VDbExecutor.pas` kullanıcı değişikliği dokunulmadı/stage edilmedi. Ayrıntı ve tablo: `SKILL31_PERFORMANCE_REPORT.md` Sıra 7 eki; ham loglar `build/s33/perf/sira7_wsl_w8_t10000/run.log` ve `build/s33/perf/sira7_wsl_w8_t1000/run.log`.

## Bulgular

1. **Sıra 6 WSL W=8/T=10000 FAIL kök nedeni bulundu ve düzeltildi:** `TVDBPageStore.TrimToLogical` dosyayı küçültürken `.gen` nesil sayacını artırmıyordu; diğer oturumlar `RefreshIfStaleForce` hızlı yolunda tazelemeyi atlayıp eski `FPhysSize` ile `GrowTo` erken çıkışına düşüyor, meta 713 sayfa derken dosya 712 sayfada kalıyor ve `eksik okuma: 0/4096 bayt` oluşuyordu. Düzeltme: küçültme sonrası `BumpGen` çağrılır (yalnız `Store.Close` içinde yazma rezervasyonu/tam kilit altında çağrılan yerde; WAL/fsync/checkpoint/tx garantileri değişmedi).

2. **WSL W=8/T=10000 taze binary yeniden ölçümü PASS:** `s31_group_commit work 8 10000`, binary SHA `bd53a201...` → 23 PASS/0 FAIL, `ok=80000 failed=0 retries=0 dup_rejected=8 dup_false_success=0 elapsed_ms=1755401 throughput_tx_per_s=45.6`, RC=0. Tüm mantıksal oracle ve `VerifyEx` kontrolleri PASS (sayfa=713 heap=712 anahtar=80001). Hızlı W=8/T=1000 da PASS (23/0, 8000 tx, 138.147 ms, ~57,9 tx/s).

3. **WSL §1 matrisi:** W=4/T=10000 PASS (Sıra 5); W=8/T=10000 PASS (Sıra 7 bu ek); W=16/32 T=10000 NOT-RUN. Sıra 6 FAIL kaydı tarihsel olarak korunur; `notrun_register.csv` `wsl_matrix_t10000` satırı güncellendi.

4. **Final karar değişmez: CONDITIONALLY READY.** Açık kalanlar: W=16/32 T=10000 (NOT-RUN), 10M tek tx resmi 30+5 (256 MB tampon tavanı, FAIL/INCOMPLETE), Win i386 5M/10M OOM, DELETE/PK-only bazı oran hedefleri, `VerifyEx`/H3 oracle kapsamı, Design D uygulanmadı, build warning’leri, eski ham dosya provenance uyuşmazlıkları.

---

# SKILL33 — Sıra 8: WSL W=16/T=10000 Group Commit Ölçümü (2027-01-01)

> Önceki SKILL33-G/H/H-x64/Perf-2/Sıra 3-7 kayıtları tarihsel olarak korunmuştur.

Kod durumu: HEAD `e62eca6`; bu turda üretim kodu değişmedi; `VDbExecutor.pas` kullanıcı değişikliği dokunulmadı/stage edilmedi. Ayrıntı ve tablo: `SKILL31_PERFORMANCE_REPORT.md` Sıra 8 eki; ham loglar `build/s33/perf/sira8_wsl_w16_t10000/run.log` ve `build/s33/perf/sira8_wsl_w16_t1000/run.log`.

## Bulgular

1. **WSL W=16/T=10000 PASS:** `s31_group_commit work 16 10000` → 23 PASS/0 FAIL, RC=0, `ok=160000 failed=0 retries=0 dup_rejected=16 dup_false_success=0 elapsed_ms=5193639 throughput_tx_per_s=30.8`; tüm mantıksal oracle ve `VerifyEx` kontrolleri PASS (sayfa=1424 heap=1423 anahtar=160001). Hızlı W=16/T=1000 da PASS (23/0, 16000 tx, 382.252 ms, ~41,9 tx/s).

2. **WSL §1 matrisi:** W=4/T=10000 PASS (Sıra 5); W=8/T=10000 PASS (Sıra 7); W=16/T=10000 PASS (Sıra 8); W=32/T=10000 NOT-RUN. `notrun_register.csv` `wsl_matrix_t10000` satırı güncellendi.

3. **Final karar değişmez: CONDITIONALLY READY.** Açık kalanlar: W=32/T=10000 (NOT-RUN; W=32/T=1000 geçmişte timeout FAIL), 10M tek tx resmi 30+5 (256 MB tampon tavanı, FAIL/INCOMPLETE), Win i386 5M/10M OOM, DELETE/PK-only bazı oran hedefleri, `VerifyEx`/H3 oracle kapsamı, Design D uygulanmadı, build warning’leri, eski ham dosya provenance uyuşmazlıkları.

---

# SKILL33 — Sıra 9: WSL W=32/T=10000 Group Commit Ölçümü (2027-01-02)

> Önceki SKILL33-G/H/H-x64/Perf-2/Sıra 3-8 kayıtları tarihsel olarak korunmuştur.

Kod durumu: HEAD `b4f4b6b`; bu turda üretim kodu değişmedi; `VDbExecutor.pas` kullanıcı değişikliği dokunulmadı/stage edilmedi. Ayrıntı ve tablo: `SKILL31_PERFORMANCE_REPORT.md` Sıra 9 eki; ham loglar `build/s33/perf/sira9b_wsl_w32_t10000/run.log` ve `build/s33/perf/sira9_wsl_w32_t1000/run.log`.

## Bulgular

1. **WSL W=32/T=1000 hızlı doğrulama PASS:** `s31_group_commit work 32 1000` → 23 PASS/0 FAIL, RC=0, `ok=32000 failed=0 retries=0 elapsed_ms=984414 throughput_tx_per_s=32.5`; tarihsel final6 W=32/T=1000 timeout FAIL (rc=124, 2400 s) taze kodda tekrarlanmadı.

2. **WSL W=32/T=10000 PASS:** `s31_group_commit work 32 10000` (taze binary `bd53a201...`, sağlam koşu `sira9b`) → 23 PASS/0 FAIL, RC=0, `ok=320000 failed=0 retries=0 dup_rejected=32 dup_false_success=0 elapsed_ms=5551864 throughput_tx_per_s=57.6`; tüm mantıksal oracle ve `VerifyEx` kontrolleri PASS (sayfa=2848 heap=2847 anahtar=320001). İlk deneme (`sira9`) ~67. dakikada WSL VM kapanmasıyla kesildi (ortam kesintisi; PASS/FAIL sayılmaz, kanıt korunur).

3. **WSL §1 matrisi (T=10000) tamamlandı:** W=4 (Sıra 5), W=8 (Sıra 7), W=16 (Sıra 8), W=32 (Sıra 9) hepsi PASS. `notrun_register.csv` `wsl_matrix_t10000` satırı güncellendi.

4. **Final karar değişmez: CONDITIONALLY READY.** Açık kalanlar: 10M tek tx resmi 30+5 (256 MB tampon tavanı, FAIL/INCOMPLETE), Win i386 5M/10M OOM, DELETE/PK-only bazı oran hedefleri, `VerifyEx`/H3 oracle kapsamı, Design D uygulanmadı, build warning’leri, eski ham dosya provenance uyuşmazlıkları, Windows x64 kapsamı.

---

# SKILL33 — Sıra 10: 10M Tek Transaction Resmi 30+5 Ölçümü ve 64-bit WAL Tampon Tavanı (2027-01-02)

> Önceki SKILL33-G/H/H-x64/Perf-2/Sıra 3-9 kayıtları tarihsel olarak korunmuştur.

Kod durumu: HEAD `0d40cfc` + bu turda `VDbPageWal.pas` `VDB_WAL_BUF_MAX` CPU64 512 MB / CPU32 256 MB değişikliği (resmi koşular commit öncesi `GIT_DIRTY=yes` ile yapıldı; binary SHA'ları `SKILL31_PERFORMANCE_REPORT.md` Sıra 10 eki). `VDbExecutor.pas` kullanıcı değişikliği dokunulmadı/stage edilmedi.

## Bulgular

1. **10M tek tx resmi 30+5 (WSL x86_64) PASS (gate_3x):** `bulk_pkonly` N=10M, Profil A, 30+5, `VDB_BENCH_WAL_MAX_BYTES=0`; `ERRORS=0`, 70/70 kayıt cnt/sum/chk aynı; VDB p50/p95/p99 51.543.000/54.157.428/54.208.546 us, SQLite 30.043.565/31.270.094/31.532.518 us, oran 1.716/1.732/1.719, `gate_3x=PASS`; WAL 85.690 çerçeve / 352.700.060 bayt.

2. **10M tek tx resmi 30+5 (Win x64) PASS (gate_3x):** aynı koşul; `ERRORS=0`, 70/70 kayıt cnt/sum/chk aynı; VDB p50/p95/p99 8.470.356/8.661.862/9.221.013 us, SQLite 5.889.078/6.100.993/6.222.079 us, oran 1.438/1.420/1.482, `gate_3x=PASS`.

3. **Üretim kodu:** `VDbPageWal.pas` 64-bit sert WAL tampon tavanı 256 MB → 512 MB (32-bit 256 MB kaldı; ecLimit/atomiklik değişmedi). Regresyon: `s32_wal_tx_limit` 29 PASS/0 FAIL; `s31_group_commit` smoke 23 PASS/0 FAIL; Win i386 derleme RC=0.

4. **Dürüst sınırlar:** SKILL33 INSERT (C) açık oran hedefleri (1.10/1.20/1.25) karşılanmadı (ratio 1.438-1.716). Ölçüm `VDB_BENCH_WAL_MAX_BYTES=0` iledir; üretim varsayılanı `WalMaxBytes=64MB` iken 10M tek tx reddedilir — bu ayrı tasarım kararı açık. B4 tam 10M bellek profili (RSS/peak RSS, update/delete/rollback/checkpoint/reopen) açık; Win i386 5M/10M OOM, DELETE/PK-only oranları, VerifyEx/H3, Design D, build warning'leri açık.

5. **Final karar değişmez: CONDITIONALLY READY.** `notrun_register.csv` `bench_10m` satırı güncellendi.

---

# SKILL33 — Sıra 11: Windows i386 Büyük Transaction OOM Kök Nedeni ve WAL Kurtarma Bellek Düzeltmesi (2027-01-02)

> Önceki SKILL33-G/H/H-x64/Perf-2/Sıra 3-10 kayıtları tarihsel olarak korunmuştur.

Kod durumu: HEAD `1565f6d` + bu turda `VDbPageWal.pas` WAL kurtarma `TPending.Data` blok işaretçisi düzeltmesi (resmi koşular commit öncesi yapıldı; SHA'lar `SKILL31_PERFORMANCE_REPORT.md` Sıra 11 eki). `VDbExecutor.pas` kullanıcı değişikliği dokunulmadı/stage edilmedi.

## Bulgular

1. **Kök neden:** `TVdbPageWal.Recover` `TPendingArray` içinde satır içi 4 KB `TVDbPageBuf` tutuyordu; `SetLength(n*2)` 134-175 MB diziyi kopyalarken geçici ikinci kopya 32-bit'te checkpoint OOM'una yol açıyordu (`OOM_PHASE=checkpoint`).

2. **Düzeltme:** `TPending.Data` artık `PVdbPage` ayrı 4 KB blok; dizi yalnız işaretçi kaydı taşır; `PendingFree` blokları serbest bırakır. Anlamsal değişiklik yok (commit sonrası uygulama, meta en sonda, dedup/sıra aynı).

3. **Win i386 sonuçları:** 4M **PASS** (tepe 1.262 GB, oracle+VerifyEx), 5M **PASS** (tepe 1.665 GB, oracle+VerifyEx; önceki OOM kapandı), 6M/7M/10M **FAIL OOM (`insert_commit`)** — 32-bit adres alanı mimari sınırı.

4. **WSL x86_64 10M bellek profili PASS:** tepe RSS 3.186.016.256, post 2.833.301.504, heap kullanımı 1.566.175.232, WAL 352.712.408, checkpoint 15.821.605 us, VerifyEx+oracle PASS.

5. **Regresyon:** `s32_wal_tx_limit` WSL 29/29 ve Win i386 29/29 PASS; tüm derlemeler RC=0. Final karar değişmez: **CONDITIONALLY READY**.

---

# SKILL33 — Sıra 12: 10M İndeksli DELETE Tek Transaction (512 MB CPU64 WAL Tampon Tavanı) (2027-01-02)

> Önceki SKILL33-G/H/H-x64/Perf-2/Sıra 3-11 kayıtları tarihsel olarak korunmuştur.

Kod durumu: HEAD `7fffc69`, kod değişikliği yok; yalnız ölçüm + belge. `VDbExecutor.pas` kullanıcı değişikliği dokunulmadı.

- **Kapanan açık:** 10M indeksli DELETE tek tx `ecLimit` (`WAL tampon siniri asildi 268437308 > 268435456`). Sıra 10 CPU64 tavanı 512 MB ile WSL x86_64 `s30_scale64 delete_idx 10000000 1 -1 nowalcap` **PASS**: WAL 517.652.876 B, 125.766 çerçeve, tek tx/tek commit/tek fsync, ELAPSED 87.186.004 us, COMMIT 82.339.784 us, PEAK RSS 3.529.352 KB, COUNT=0, VerifyEx PASS (`sayfa=125766 serbest=125639 heap=2 tasma=0 trunk=124 anahtar=1 olu=0`). Kısmi %10 silme (opRows=1M) PASS (COUNT=9.000.000, VerifyEx PASS).

- **Dürüst sınır:** Ölçüm `WalMaxBytes=0` iledir; üretim varsayılanı `WalMaxBytes=64MB` 10M tek tx'i reddeder (otomatik tx bölme yok). Win i386 10M `insert_commit` OOM mimari sınır (Sıra 11).

- **Açık kalanlar:** INSERT oran hedefleri (1.438-1.716×), DELETE/PK-only diğer oranlar, B4 10M update/delete/rollback bellek profili, VerifyEx/H3 oracle kapsamı, Design D, build warning'leri, provenance. Final karar değişmez: **CONDITIONALLY READY**.

---

# SKILL33 — Sıra 13: B4 10M Tam Bellek Profili — UPDATE / DELETE / ROLLBACK (WSL x86_64) (2027-01-02)

> Önceki SKILL33-G/H/H-x64/Perf-2/Sıra 3-12 kayıtları tarihsel olarak korunmuştur.

Kod durumu: HEAD `d8e00a9`, kod değişikliği yok; yalnız ölçüm + belge. `VDbExecutor.pas` kullanıcı değişikliği dokunulmadı.

- **Kapanan açık:** B4 10M tam bellek profili (WSL x86_64) — `update_all` chunk=1M, `delete_range` tek tx ve `delete_rollback` 10M **PASS** (oracle + VerifyEx); insert ayağı Sıra 11 PASS. Ayrıntılı sayılar `SKILL31_PERFORMANCE_REPORT.md` Sıra 13 eki.

- **Dürüst açık:** `delete_rollback` tepe RSS 6.092.017.664 B (~6,09 GB; 7,6 GB RAM + 2 GB swap WSL sınırı); ölçümler `WalMaxBytes=0` iledir (üretim varsayılanı 64MB 10M tek tx'i reddeder); Win x64 10M delete/update/rollback resmi koşusu yapılmadı; harness `DB_BYTES=0` bilinen ölçüm eksiği (du -sk ile ayrıca ölçüldü).

- **Diğer açık kalanlar:** INSERT oran hedefleri (1.438-1.716×), DELETE/PK-only diğer oranlar, VerifyEx/H3 oracle kapsamı, Design D, build warning'leri, provenance. Final karar değişmez: **CONDITIONALLY READY**.
