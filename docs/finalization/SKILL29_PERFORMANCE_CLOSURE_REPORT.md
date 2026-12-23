# SKILL29 — Write Performance Closure (P0 DELETE aşaması)

> **Durum:** PARTIAL — SOME WORKLOADS STILL FAIL. Bu raporda yalnızca tamamlanan P0 DELETE aşaması ve harness güçlendirmesi belgelenir; Bulk INSERT 1M/10M checkpoint, autocommit INSERT (1,1×), point DELETE 1,25× hedefi kapatılmadı. SKILL29 §7 kabul kriterlerinin tamamı sağlanmadı; VDB V3 production-ready ilan edilmez.
> **Başlangıç HEAD:** `b0747d53f42012a0939cca4520e19635ffe4f0d7` (SKILL28 P1 Range DELETE).
> **Kapsam:** Yalnız V3. V2 koduna dokunulmadı. `IVdbBackend` arayüzüne metot eklenmedi; durability/fsync/WAL/rollback/savepoint semantiği düşürülmedi.
> **Ortam:** Windows FPC 3.2.4 i386 (O1), Python 3.14.0, SQLite 3.50.4; WSL (Linux) regresyonu ayrı raporlanır. Profil A: VDB `DurableOnFlush=1` ↔ SQLite WAL + `synchronous=FULL`.

## 1. Sonuç özeti

### 1.1 Indexed Range DELETE (Profil A, N=100000)

Ölçüm: `build/s9/s29_final30` (5 ısınma + 30 ölçüm, `--order alternating`, her tekrar taze DB, her tekrar checksum doğrulaması, `ERRORS=0`, `REPS_MIN_OK=yes`). Tüm checksum'lar VDB=SQLite (`data imzaları` eşit). SKILL29 §7 hedefi p50/p95/p99 ≤1,5/1,5/2×.

| İş yükü | VDB p50/p95/p99 µs | SQLite p50/p95/p99 µs | Oran p50/p95/p99 | SKILL29 hedefi |
|---|---:|---:|---:|---|
| `range_delete_idx_500` | 4347 / 4878 / 5639 | 1258 / 1774 / 2972 | 3.455 / 2.750 / 1.897 | **FAIL** (p50/p95) |
| `range_delete_idx_10k` | 18830 / 20216 / 20503 | 6384 / 6961 / 7205 | 2.950 / 2.904 / 2.846 | **FAIL** |
| `range_delete_idx_100k` | 108291 / 114822 / 124777 | 37979 / 40355 / 41195 | 2.851 / 2.845 / 3.029 | **FAIL** |

Önceki 30-tekrar SKILL28 P1 tabanı (aynı 100K şema, eski harness sırası): 500 3.385/3.116/3.128×; 10K 3.598/3.345/3.251×; 100K 3.498/3.499/3.527×. Yeni alternatif-sıralı harness ile 10K ve 100K'da p50 oranı sırasıyla 3,60→2,95× ve 3,50→2,85× düştü; 500'de kalıcılık (fsync) maliyeti baskın olduğu için oran 3,46×'te kaldı.

### 1.2 Diğer iş yükleri (aynı koşu, Profil A)

| İş yükü | VDB p50/p95/p99 µs | SQLite p50/p95/p99 µs | Oran p50/p95/p99 | SKILL29 hedefi | Durum |
|---|---:|---:|---:|---|---|
| `range_delete_500` | 577 / 680 / 923 | 452 / 722 / 746 | 1.277 / 0.942 / 1.237 | ≤1,5/1,5/2× | PASS |
| `range_delete_10k` | 1653 / 2703 / 2816 | 1069 / 1556 / 1740 | 1.546 / 1.737 / 1.618 | ≤1,5/1,5/2× | FAIL (p50/p95) |
| `range_delete_100k` | 9072 / 18738 / 23438 | 6954 / 8783 / 17817 | 1.305 / 2.133 / 1.315 | ≤1,5/1,5/2× | FAIL (p95) |
| `point_delete` (200 autocommit) | 75429 / 85554 / 88471 | 69108 / 77225 / 77890 | 1.091 / 1.108 / 1.136 | ≤1,25/1,5/2× | PASS |
| `point_delete_tx` (tek tx) | 2474 / 2650 / 2780 | 1577 / 2493 / 3185 | 1.569 / 1.063 / 0.873 | ≤1,25/1,5/2× | FAIL (p50) |
| `bulk_insert` 100K | 109306 / 134531 / 159566 | 83322 / 98986 / 180757 | 1.312 / 1.359 / 0.883 | ≤1,25/1,5/2× | FAIL (p50) |
| `update_indexed` | 21905 / 24713 / 25551 | 18023 / 24008 / 43170 | 1.215 / 1.029 / 0.592 | ≤1,5/1,5/2× | PASS |
| `update_unindexed` | 9894 / 10688 / 12001 | 8675 / 9580 / 9654 | 1.141 / 1.116 / 1.243 | ≤1,5/1,5/2× | PASS |

Notlar:
- Bu koşu `--sizes 100000`; `range_delete_*` ve `point_delete*` tek tx/200 tx olarak 100K satırlık tabloda, `update_*` 100K satırlık tabloda `grp=3` (10K satır) günceller; `bulk_insert` 100K satır ekler (1M/10M ölçülmedi).
- `range_delete_idx_*` iki ikincil indeksli (grp, val) şema; `range_delete_*` indekssiz PK şeması.
- SKILL29 §7'deki Autocommit INSERT ≤1,1× hedefi bu koşuda ölçülmedi (önceki 3-tekrar keşifte ~1,91× idi; NOT-RUN/PASS değil).
- `gate_3x` sütunu bu raporun kabul değerlendirmesi değildir; değerlendirme SKILL29 §7 hedeflerine göre yukarıdaki tablolardadır.

## 2. Uygulanan değişiklikler

### 2.1 Değişen dosyalar

| Dosya | Rol |
|---|---|
| `VDbDiskIdx.pas` | Ölü `DeleteUnsorted` (hash kümesi + tüm ağaç taraması) kaldırıldı; `DeleteBatchNode` yaprakta tam-yaprak düşürme (full-leaf drop): önce tüm yaprağın D içinde olduğu doğrulanır, öyleyse `DecodeLeaf`/`EncodeLeaf`/COW yazımı yapmadan yaprak düşürülür; kısmi yapraklar eski sıralı filtreyle işlenir. Ayırıcı eski alt sınır kuralı ve commit-sonrası yazım kuralı korunur. |
| `VDbTable.pas` | `ApplyDeleteOpsToDisk` her zaman `SortDixEntries` + `DeleteBatch` kullanır; `SortDixEntries` sayısal (INT/BOOL) anahtar yolunda 4 geçişli 16-bit LSD radix sıralama ve eşit anahtar koşularında PK sıralı mı kontrolü ile string'i yalnız gerekli durumda karşılaştırır (değilse eski merge sort'a düşer); `VDbDecodeRawRowSelP` ile `FastDeletePkRange` yalnız indeks kolonları + PK'yı çözer, kullanılmayan kolonları (ör. `txt`) bayt atlayarak geçer (ifade/predicate/kapsam indeksinde eski tam decode'a düşer). |
| `tests/bench_scale/write_gates.py` | SKILL29 §5: `--order alternating` (varsayılan; her tekrarda VDB/SQLite sırası değişir), eşleştirilmiş tekrarlar, eksik tekrar denetimi (`INCOMPLETE`), `ratio_vdb_over_sqlite_p95/p99`, CPU/OS/disk metadata, kaynak SHA-256, `write_gates_meta.json`, `run_order` sütunu. Profil A/B ve checksum doğrulaması korunur. |

`VDB_V3_SKILL29.md` kapsamındaki `FastDeletePkRange`, `IdxDelRowsBatch`, heap `BatchDeleteWithOldEx`, commit/checkpoint ve autocommit maliyetleri ölçüldü; aşağıdaki sınırlar bölümünde kapatılmayanlar açıkça yazıldı.

### 2.2 Algoritma gerekçesi (ölçüm öncesi/sonrası)

Ölçümler `S29PROF` geçici enstrümantasyonuyla (commit öncesi kaldırıldı) alındı. 100K satır, `range_delete_idx_100k` (66.667 satır, iki ikincil indeks), Profil A:

| Aşama | Değişiklik öncesi (µs) | Sonra (µs) |
|---|---:|---:|
| Toplam (tek koşu) | 170.258 | 106.992 |
| `DeleteBatch` (iki indeks) | 56.349 | 21.030 |
| Satır decode | 35.071 | 26.871 |
| Sıralama (`SortDixEntries`) | 15.148 | 8.367 |
| `PrepareDiskIdxCommit` | — | 8.627 |
| Heap commit | 9.031 | 8.810 |
| Disk indeks commit | 3.643 | 4.401 |

1M satır, `range_delete_idx_100k` (100.000 satır): toplam 379.203 → 208.956 µs; `DeleteBatch` 157.475 → 42.306 µs.

- `DeleteUnsorted`'ın sabit 30.000 eşiği kaldırıldı: 100K/66K silmede tüm yaprakları taramak yerine sıralı `DeleteBatch` + full-leaf drop daha hızlı çıktı; 1M/100K silmede de tüm ağaç taraması maliyeti ortadan kalktı.
- Tam yaprak düşürme, aralık silmede yaprakların çoğunu COW yazımından kurtarır; kısmi yapraklarda davranış değişmez.

## 3. Doğrulama ve regresyon

### 3.1 §11 zorunlu regresyon kapıları (13 kapı, `-B` temiz derleme)

Komut: `build/s9/s29_regs_win.sh` → log `build/s9/s29_regs_win.log`; WSL: `build/s9/s29_regs_wsl_run.sh` → log `build/s9/s29_regs_wsl.log`.

- Windows: **13/13 PASS** (`S29_REGS_WIN_FAILED=0`): skill25_dml 140/0, wal_crash 41/0, wal_recovery 27/0, multi_writer 12/0, stale_idx 22/0, write_path 20/0, index_rollback 53/0, btree_integrity 152/0, page_integrity 21/0, sql_atomicity 138/0, freelist 32/0, dirty_refresh 5/0, oom 15/0.
- WSL: **13/13 PASS** (`S29_REGS_WSL_FAILED=0`); aynı test sayıları.

### 3.2 Tam 112-kapı süiti

Windows: `build/s9/s29_gates_win.sh` → `build/s9/s29_gates_win.log`; WSL: `build/s9/s29_gates_wsl_run.sh` → `build/s9/s29_gates_wsl.log`.

- Windows (ilk koşu): `GATES_RC=1`, koşan 107 kapının **106'sı PASS**, **1 FAIL (`bench_scale`)**, **5 SKIP**. `bench_scale` 19 kontrolden 18 PASS, 1 FAIL verdi: `S9 5000 es zamanli okuyucu dogru sonuc (yanlis=1) - toplam=81089` (4 okuyucu iş parçacığı × 100 sorgu = 400 `SELECT val FROM cw WHERE id = ?` sorgusundan biri yanlış değer döndürdü; test yazıcıları bu aşamadan sonra başlıyor). Aynı `bench_scale.exe` ile temiz dizinlerde 6 tekrar daha koşturuldu (`s29_bench_rerun.sh`, `s29_bench_reps.sh`): 6/6 `19 PASS, 0 FAIL`. Hata bu değişikliklerin dokunduğu silme yolunda değil, salt-okunur eşzamanlı okuma yolunda tek seferlik görülen bir yarış olarak kayıtlıdır; kök nedeni bu aşamada bulunamadı ve açık sorun olarak bırakıldı.
  - SKIP'ler (5): `pg_client_matrix` (gerçek PostgreSQL istemcisi yok), `fixtures_openssl`, `selftest_openssl`, `tls_client`, `repl_tls` (`VDB_CRYPTO_DLL`/OpenSSL DLL yok). PASS sayılmaz.
- WSL: **GATES_RC=0** — `PASS_COUNT=108`, `FAIL_COUNT=0`, `SKIP_COUNT=4` (`pg_client_matrix` — gerçek istemci yok; `interop_external` — `pyarrow` modülü yok; `fixtures_openssl`, `selftest_openssl` — `VDB_CRYPTO_DLL` yok). WSL'de `tls_client` (10/0) ve `repl_tls` (12/0) PASS. SKIP'ler PASS sayılmaz.

## 4. Sınırlar ve kapatılmayan SKILL29 hedefleri

- SKILL29 §7 hedefleri (p50/p95/p99): Bulk INSERT 100K ≤1,25/1,5/2×; Bulk INSERT 1M ≤1,5/1,5/2×; Bulk INSERT 10M ≤1,5/1,5/2×; Indexed/Unindexed UPDATE ≤1,5/1,5/2×; Point DELETE ≤1,25/1,5/2×; Range DELETE ≤1,5/1,5/2×; Indexed Range DELETE ≤1,5/1,5/2×; Autocommit INSERT ≤1,1/1,5/2×. Bu raporda yalnız DELETE ailesi iyileştirildi; Indexed Range DELETE dahi 1,5× hedefine ulaşmadı (ölçülen oranlar §1.1'de). Karar: **PARTIAL — SOME WORKLOADS STILL FAIL**.
- 500 satırlık indexed DELETE'de maliyetin önemli bölümü kalıcılık yazımlarıdır: heap WAL fsync (1) + her disk indeks commit'inde sayfa + meta fsync (2 × 2 indeks) = 5 fsync. Index türetilmiş veri olmasına rağmen fsync kapatılmadı; bu mimari konu SKILL29 kapsamında ayrı tasarım gerektirir.
- 1M satırlık yeni testler (1M indexed DELETE+reopen+integrity, 1M DELETE+rollback), 1M INSERT+crash injection, 1M INSERT+checkpoint+reopen, büyük batch OOM, WAL yazım hatası/fsync hatası, aynı PK çoklu süreç yarışı bu raporda eklenmedi/koşturulmadı (NOT-RUN; PASS sayılmaz).
- 10M ölçümleri, soak, ARM/macOS/32-bit/big-endian yapılmadı. Bu rapor Windows x86 32-bit ölçümü + WSL regresyonunu kapsar.
- SKILL29 §4 autocommit group commit, §3.3 checkpoint optimizasyonu, §2 heap sayfa-bazlı ek optimizasyonlar ve §6 çoklu süreç yarış analizi bu aşamada yapılmadı.
- Gerçek PostgreSQL istemcisi ve OpenSSL DLL/fixture yok; ilgili 112-kapı testleri SKIP'tir (PASS sayılmaz).
