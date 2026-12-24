# SKILL29 — Write Performance Closure

> **Karar: PARTIAL — SOME WORKLOADS STILL FAIL.** SKILL29 §7 hedeflerinin tamamı sağlanmadı: `range_delete_idx_500` (~3,18×), `range_delete_10k` (p50 1,529×), `point_delete_tx` (p50 1,385×), `autocommit_insert` 10K/100K (p50 ~1,13×) hedeflerin üzerindedir; 10M ölçümü yapılmadı. VDB V3 production-ready ilan edilmez.
> **Başlangıç HEAD:** `b0747d53f42012a0939cca4520e19635ffe4f0d7` (SKILL28 P1 Range DELETE).
> **Ölçüm/doğrulama HEAD:** `4d63b26d8ae1efe0f2f715818691b295d911efb2` (`4d63b26 SKILL29: 1M olcek/dayaniklilik testleri ve fsync/yaris duzeltmeleri`).
> **Kapsam:** Yalnız V3. V2 koduna dokunulmadı. `IVdbBackend` arayüzüne metot eklenmedi. Durability/fsync/WAL/rollback/savepoint/checkpoint/constraint/verifier/recovery kapatılmadı; eşik/test/veri hacmi gevşetilmedi; SKIP/NOT-RUN sonuçları PASS sayılmadı.
> **Ortam:** Windows 11 (AMD Ryzen 7 7730U, 16 mantıksal CPU), FPC 3.2.4 i386 (`-O1`), Python 3.14.0, SQLite 3.50.4. Profil A: VDB `DurableOnFlush=1` ↔ SQLite `journal_mode=WAL` + `synchronous=FULL`. Profil B kullanılmadı. WSL (Linux) regresyonu ayrıca raporlanır.

## 1. Performans ölçümleri (SKILL29 §5, Profil A)

### 1.1 Yöntem ve kaynak

- Komut: `build\s9\write_gates\write_gates.exe --profile A --warmup 5 --reps 30 --order alternating` (her tekrar taze DB, tekrarlar eşleştirilmiş/alternating sıralı, `measured=1` 30 satır/ motor/iş yükü).
- Çıktı dizinleri: `build/s9/s29_meas_100k` (100K, 11 iş yükü), `build/s9/s29_meas_auto` (autocommit 10K/100K), `build/s9/s29_meas_1m` (bulk_insert/bulk_pkonly/bulk_idx 1M).
- Doğrulama: her iş yükü/size için 30/30 eşleşmiş tekrar vardır, `count/sum/sum_grp/min_val/max_val/min_id/max_id/checksum` VDB=SQLite uyuşmazlığı 0'dır, `ERRORS=0`. Outlier silinmedi; tüm 30 ölçüm min/max ile birlikte verilmiştir.
- Kaynak SHA: `HEAD=4d63b26d8ae1efe0f2f715818691b295d911efb2`; `write_gates.py` SHA-256 `4872ebb1d2d135b2c8a16a5a9e1e15fe8af57377032e8465cfff06f4d82a2afd`; `write_gates.lpr` SHA-256 `3a68b5bd1fd260f26f9f8844894292066444cb35c0b055d7ba97c300d463e563`.
- Ölçümler µs (VDB/SQLite). Oran = VDB/SQLite. Hedefler SKILL29 §7: Bulk INSERT 100K ≤1,25/1,5/2×; Bulk INSERT 1M/10M ≤1,5/1,5/2×; Indexed/Unindexed UPDATE ≤1,5/1,5/2×; Point DELETE ≤1,25/1,5/2×; Range DELETE ve Indexed Range DELETE ≤1,5/1,5/2×; Autocommit INSERT ≤1,1/1,5/2× (p50/p95/p99).

### 1.2 N=100000 (30 tekrar + 5 ısınma, alternating)

| İş yükü | VDB min / p50 / p95 / p99 / max | SQLite min / p50 / p95 / p99 / max | Oran p50 / p95 / p99 | Hedef | Durum |
|---|---:|---:|---:|---|---|
| `range_delete_500` | 520 / 590 / 1025 / 1335 / 1382 | 374 / 456 / 746 / 1625 / 1976 | 1.292 / 1.374 / 0.821 | 1.50/1.50/2.00 | PASS |
| `range_delete_10k` | 1618 / 1914 / 2797 / 3673 / 3987 | 1049 / 1252 / 1994 / 2165 / 2226 | 1.529 / 1.403 / 1.697 | 1.50/1.50/2.00 | **FAIL** (p50) |
| `range_delete_100k` | 8675 / 10876 / 15194 / 16190 / 16346 | 7526 / 8644 / 11213 / 12100 / 12137 | 1.258 / 1.355 / 1.338 | 1.50/1.50/2.00 | PASS |
| `range_delete_idx_500` | 3817 / 4382 / 5360 / 5879 / 6085 | 1187 / 1378 / 1733 / 1790 / 1800 | 3.179 / 3.092 / 3.285 | 1.50/1.50/2.00 | **FAIL** |
| `range_delete_idx_10k` | 8289 / 8576 / 9323 / 9362 / 9364 | 6230 / 6373 / 6909 / 7299 / 7443 | 1.346 / 1.349 / 1.283 | 1.50/1.50/2.00 | PASS |
| `range_delete_idx_100k` | 18372 / 18986 / 21332 / 22560 / 23024 | 37412 / 38392 / 39079 / 39236 / 39286 | 0.495 / 0.546 / 0.575 | 1.50/1.50/2.00 | PASS |
| `point_delete` (200 autocommit) | 73405 / 76460 / 82283 / 82670 / 82746 | 66047 / 71486 / 75977 / 76165 / 76185 | 1.070 / 1.083 / 1.085 | 1.25/1.50/2.00 | PASS |
| `point_delete_tx` (tek tx) | 2221 / 2265 / 2671 / 2851 / 2875 | 1487 / 1635 / 2159 / 2422 / 2505 | 1.385 / 1.237 / 1.177 | 1.25/1.50/2.00 | **FAIL** (p50) |
| `update_indexed` (10K satır) | 12112 / 13713 / 15771 / 16739 / 17088 | 18048 / 19500 / 20822 / 29791 / 33388 | 0.703 / 0.757 / 0.562 | 1.50/1.50/2.00 | PASS |
| `update_unindexed` (10K satır) | 12587 / 14096 / 17437 / 18462 / 18709 | 8896 / 10220 / 13914 / 14613 / 14740 | 1.379 / 1.253 / 1.263 | 1.50/1.50/2.00 | PASS |
| `bulk_insert` | 74410 / 82684 / 116257 / 122374 / 123558 | 89795 / 94318 / 145205 / 163507 / 168595 | 0.877 / 0.801 / 0.748 | 1.25/1.50/2.00 | PASS |

### 1.3 Autocommit INSERT (30 tekrar + 5 ısınma, alternating)

| İş yükü | N | VDB min / p50 / p95 / p99 / max | SQLite min / p50 / p95 / p99 / max | Oran p50 / p95 / p99 | Hedef | Durum |
|---|---:|---:|---:|---:|---|---|
| `autocommit_insert` | 10000 | 3904467 / 4060007 / 4338022 / 4525248 / 4600059 | 3394898 / 3584146 / 3701076 / 4367909 / 4639304 | 1.133 / 1.172 / 1.036 | 1.10/1.50/2.00 | **FAIL** (p50) |
| `autocommit_insert` | 100000 | 40105663 / 40930243 / 48413444 / 51753590 / 52967169 | 33652840 / 36142856 / 37065112 / 37898513 / 38156566 | 1.132 / 1.306 / 1.366 | 1.10/1.50/2.00 | **FAIL** (p50) |

VDB 100K detay (medyan): `fsync_count=100000` (her autocommit ayrı fsync), `fsync_us≈31,57 s`, `await_us≈31,9 s`, `checkpoint_count=49`, `checkpoint_us≈269 ms`, `commit_us≈2,34 s`, `commit_wal_us≈1,76 s`, `wal_bytes_written≈418,35 MB`, `dirty_pages=101155`, `db_bytes≈4,80 MB`. Autocommit INSERT tek transaction'a çevrilmedi; group commit yapılmadı (SKILL29 §4 kapsamı; durability anlamı korunmak zorunda olduğundan ulaşılamadı). Kalan fark büyük ölçüde VDB'nin her commit'te WAL fsync yapmasından kaynaklanır.

### 1.4 N=1000000 (30 tekrar + 5 ısınma, alternating)

| İş yükü | VDB min / p50 / p95 / p99 / max | SQLite min / p50 / p95 / p99 / max | Oran p50 / p95 / p99 | Hedef | Durum |
|---|---:|---:|---:|---|---|
| `bulk_insert` | 1054225 / 1112934 / 1301249 / 1451415 / 1484676 | 893231 / 961094 / 1092833 / 1302410 / 1369691 | 1.158 / 1.191 / 1.114 | 1.50/1.50/2.00 | PASS |
| `bulk_pkonly` | 692657 / 824438 / 1075931 / 1108563 / 1119845 | 529217 / 609099 / 871783 / 936079 / 948390 | 1.354 / 1.234 / 1.184 | 1.50/1.50/2.00 | PASS |
| `bulk_idx` | 3490257 / 4002212 / 5312730 / 5451408 / 5497164 | 2937437 / 3335206 / 5025669 / 8266844 / 9147029 | 1.200 / 1.057 / 0.659 | 1.50/1.50/2.00 | PASS |

### 1.5 SKILL29 §3 aşama dağılımı ve maliyet notları

1M `bulk_insert` VDB medyan ayrıştırması (`elapsed≈1,117 s`): prepare/gövde ≈0,815 s; `commit_us≈51,6 ms` (`commit_wal_us≈35,0 ms`); `await_us≈8,1 ms`; `fsync_count=1`; `checkpoint_count=1`, `checkpoint_us≈250,8 ms` (min 242 / max 352 ms); `wal_bytes_written≈48,87 MB`; `wal_frames_written=dirty_pages=11872`; `db_bytes≈48,73 MB` (SQLite `db_bytes≈24,88 MB`). Checkpoint benchmark dışına taşınmadı; kapanış checkpoint'i süreye dâhildir. 100K `bulk_insert`: `elapsed≈82,9 ms`, `commit_us≈2,7 ms`, `checkpoint_count=0`, `wal_bytes≈4,76 MB`, `dirty_pages=1157`, `fsync_count=1`, `db_bytes≈4,80 MB`.

- `range_delete_idx_500` maliyeti mimari tabanlıdır: heap WAL fsync (~455 µs) + 2 disk indeks × 2 fsync (~1,2 ms). Fsync kapatılmadan 1,5× hedefine ulaşılamaz; VDB fsync sayıları `build/s9/an29.py`/`row29.py` çıktısında kayıtlıdır (bu yük için VDB ~5 fsync/koşu).
- `range_delete_10k` ve `point_delete_tx` p50 sınırın az üzerinde; p95/p99 hedefleri sağlanmaktadır.
- 10M `bulk_insert`/`bulk_idx` **NOT-RUN** (yapılmadı; 32-bit süreçte CREATE INDEX bellek sınırına takılabilir — açıkça kayıtlıdır, PASS değildir).

## 2. Uygulanan değişiklikler

### 2.1 Commit geçmişi (başlangıç `b0747d53` → ölçüm `4d63b26`)

| Commit | Özet |
|---|---|
| `176c285` | Bulk INSERT 1M optimizasyonları + regresyon düzeltmeleri |
| `59a825d` | Autocommit INSERT `PkOrd` ipucu taramasını doğrusal yap |
| `839a371` | İndeksli PK aralığı silmede doğrudan disk ağacı ve güncelleme hızlı yolu |
| `487e24c` | İndeksli PK aralığı silmede anahtar budama ve disk sayfa okuma iyileştirmesi |
| `72c8533` | Disk indeks silmede yaprak atlama ve CRC okuma iyileştirmesi |
| `4d63b26` | 1M ölçek/dayanıklılık testleri (§8) ve fsync/yarış düzeltmeleri |

### 2.2 Öne çıkan değişen dosyalar

| Dosya | Rol |
|---|---|
| `VDbDiskIdx.pas` | Ölü `DeleteUnsorted` kaldırıldı; `DeleteBatchNode` tam-yaprak düşürme, yaprak key-range atlama, `PageCrc`, `ReadPage/ReadPageSlow`, `DeletePkRangeNode`/`BuildPkCanonIntervals`/`CmpBytesStr`/`DixPkCanonInRange` iyileştirmeleri (commit'li). |
| `VDbTable.pas` | `FastDeletePkRange` eşiği 2048'e çıkarıldı; indeksli PK aralığı silme ve güncelleme hızlı yolu; heap `BatchDeleteWithOldEx` yolu. |
| `VDbBackendV3.pas` | `BeginBatch`: `NeedBefore := not gotReserve`; rezervasyon alınamayan BEGIN'de before-image zorunlu kılındı. Böylece aynı PK çoklu-süreç yarışında COMMIT'teki bloklayan `AcquireWriteHold` + tazeleme + `VerifyNoConflict` çakışmayı yakalar; tam 1 kazanan, veri ezme yok (S29-F4). |
| `VDbPageStore.pas` | `DiscardView` içinde `LoadMeta` öncesi `FLSN := 0` — başarısız commit'in LSN'i (ör. 203) disk meta'sından (202) büyük kalıp WAL kurtarmasında sayfaları/pending kopyalarını damgalamıyor; disk sayfaları 203, meta 202 kalarak reopen'da `EVdbPageStale` üretiyordu (WSL S29-4). |
| `VDbPageEngine.pas` | `RecoverAfterDurabilityFailureCore`: `if (st.Commits > 0) and (st.AppliedLsn > FStore.LSN) then FStore.SetLSN(st.AppliedLsn)` — görünüm LSN'i gerçekten uygulanan commit'lerin en büyüğüdür; `FWal.WrittenLsn` hata sonrası geri çekilmediği için Store/disk LSN ileri damgalanmaz. |
| `tests/s29_faults/s29_faults.lpr` | §8 F1..F4: büyük batch OOM, WAL yazım hatası (sert/kısa), commit ve checkpoint fsync hatası (`Engine.Wal.DebugSetSyncFault`), aynı PK çoklu süreç yarışı. |
| `tests/s29_scale_durability/s29_scale.lpr` | §8 S29-1..5: 1M indeksli DELETE+reopen+VerifyEx, 1M DELETE+ROLLBACK, 1M INSERT+crash injection, 1M INSERT+checkpoint+reopen, 1M INSERT+fsync hatası. |
| `tests/run_gates.sh` | `s29_scale` ve `s29_faults` kapıları eklendi (satır 611-612). |

`VDB_V3_SKILL29.md` kapsamındaki `FastDeletePkRange`, `IdxDelRowsBatch`, heap `BatchDeleteWithOldEx`, commit/checkpoint ve autocommit maliyetleri ölçüldü; kapatılmayanlar §4'te açıkça yazıldı. `VDbExecutor.pas` yalnız whitespace/CRLF farkı içerir (`git diff -w` boş); commit'e katılmadı.

## 3. Doğrulama ve regresyon

### 3.1 §11 zorunlu regresyon kapıları (13 kapı, temiz derleme)

- Windows (`build/s9/s29_regs_win.sh` → `build/s9/s29_regs_win_run.out`): **13/13 PASS**, `S29_REGS_WIN_FAILED=0`, `WIN13_RC=0`: skill25_dml 140/0, wal_crash 41/0, wal_recovery 27/0, multi_writer 12/0, stale_idx 22/0, write_path 20/0, index_rollback 53/0, btree_integrity 152/0, page_integrity 21/0, sql_atomicity 138/0, freelist 32/0, dirty_refresh 5/0, oom 15/0.
- WSL (`build/s9/s29_regs_wsl.sh` → `build/s9/s29_regs_wsl.log`): **13/13 PASS**, `S29_REGS_WSL_FAILED=0`, `WSL13_RC=0`; aynı test sayıları.

### 3.2 Tam kapı süiti (yeni s29 kapıları dâhil)

Windows (`build/s9/run_winfull.cmd` → `build/s9/run_full_win29.sh`; log `build/s9/gates_s29_win_full.log`, wrap `build/s9/gates_s29_win_wrap.log`): **PASS=109, SKIP=5, FAIL=0; `WIN_FULL_RC=0`; süit sonucu `SONUC: PASS`.** İki yeni kapı dâhil: `s29_scale` `TOPLAM PASS=19 FAIL=0`, `s29_faults` `TOPLAM PASS=19 FAIL=0`.
- SKIP'ler (5, PASS sayılmaz): `pg_client_matrix` (gerçek PostgreSQL istemcisi yok), `fixtures_openssl`, `selftest_openssl` (`VDB_CRYPTO_DLL` yok), `tls_client`, `repl_tls` (`libeay32.dll`/OpenSSL DLL yok).

WSL (`build/s9/run_wslfull.cmd` → `build/s9/run_full_wsl29.sh`; log `build/s9/gates_s29_wsl_full.log`, wrap `build/s9/gates_s29_wsl_wrap.log`): **PASS=110, SKIP=4, FAIL=0; `WSL_FULL_RC=0`; süit sonucu `SONUC: PASS`.** Yeni kapılar dâhil: `s29_scale` `TOPLAM PASS=19 FAIL=0`, `s29_faults` `TOPLAM PASS=19 FAIL=0`, `tls_client` 10/0 ve `repl_tls` 12/0 PASS. SKIP'ler (4, PASS sayılmaz): `pg_client_matrix` (gerçek istemci yok), `interop_external` (`pyarrow` modülü yok), `fixtures_openssl`, `selftest_openssl` (`VDB_CRYPTO_DLL` yok).

### 3.3 SKILL29 §8 yeni testler (gerçek çıktılar)

- Windows `build/s9/s29test_faults/s29_faults.exe` (`build/s9/s29_faults_run.log`): **19 PASS / 0 FAIL** — S29-F1 OOM 12/12 enjeksiyon, yarım değişiklik/hayalet yok, VerifyEx sayfa=2408 serbest=0 heap=7 tasma=2400 trunk=0 anahtar=1201 lsn=4; S29-F2 WAL sert yazım hatası (`konum 16484, 4136 bayt hits=1`) + kısa yazma (`4126/8252 bayt`) sonrası satır=50, reopen satır=50 hayalet yok, VerifyEx sayfa=2 serbest=0 heap=1 tasma=0 trunk=0 anahtar=51 lsn=3; S29-F3 commit fsync hatası ve checkpoint fsync hatası istisna verdi, satır=20 korunur/ hayalet yok, VerifyEx sayfa=2 serbest=0 heap=1 tasma=0 trunk=0 anahtar=21 lsn=4; S29-F4 aynı PK dört süreç yarışı: `success=1 fail=3 toplam=4`, `COUNT=1`, VerifyEx sayfa=2 serbest=0 heap=1 tasma=0 trunk=0 anahtar=2 lsn=3 (kaybedenler `yazma cakismasi: ... baska bir oturum tarafindan degistirildi`).
- Windows `build/s9/s29test_scale/s29_scale.exe` 1M (`build/s9/s29_scale_smoke.log`): **19 PASS / 0 FAIL** — base 1M 13265 ms; S29-1 indeksli DELETE sonrası satır=0, indeks taraması=0, reopen=0, VerifyEx sayfa=8847 serbest=8836 heap=1 tasma=0 trunk=9 anahtar=1 lsn=2004 (8203 ms); S29-2 DELETE+ROLLBACK sonrası satır=1000000, min=1 max=1000000, reopen korunur, VerifyEx sayfa=8847 serbest=0 heap=8846 tasma=0 trunk=0 anahtar=1000001 lsn=2003 (9125 ms); S29-3 1M INSERT + çökme enjeksiyonu: commit edilmiş satırlar korunur 1000000, commit edilmemiş hayalet 0, VerifyEx lsn=2003; S29-5 checkpoint sonrası reopen 1000000, VerifyEx lsn=2003 (S29-3/5 toplam 18578 ms); S29-4 WAL fsync hatası commit başarısız, 1M satır korunur, hayalet yok, VerifyEx lsn=2003.
- WSL taze derleme `build/s9/s29_wsl_tests.sh` (`build/s9/s29_wsl_tests_wrap.log`): `s29_faults` **PASS 19/0**, `s29_scale` 1M **PASS 19/0**, `S29_WSL_TESTS_FAILED=0`. WSL `s29_scale/run.log`: base 33683 ms, S29-1 29425 ms (lsn=2004), S29-2 30678 ms (lsn=2003), S29-3/5 60321 ms (lsn=2003), S29-4 lsn=2002; tüm VerifyEx değerleri Windows ile aynı (sayfa=8847 vb.).
- Bu testler §8'in istediği senaryoları kapsar: 1M indexed DELETE+reopen+integrity, 1M DELETE+rollback, 1M INSERT+crash injection, 1M INSERT+checkpoint+reopen, büyük batch OOM, WAL yazım hatası, fsync (commit + checkpoint) hatası, aynı PK çoklu süreç yarışı.

## 4. Sınırlar ve kapatılmayan SKILL29 hedefleri

- §7 kalan FAIL'ler: `range_delete_idx_500` p50 3,179× / p95 3,092× / p99 3,285×; `range_delete_10k` p50 1,529× (p95 1,403×, p99 1,697×); `point_delete_tx` p50 1,385× (p95 1,237×, p99 1,177×); `autocommit_insert` 10K p50 1,133×, 100K p50 1,132× / p95 1,306× / p99 1,366× (hedef p50 ≤1,10×).
- 10M `bulk_insert`/`bulk_idx` ölçülmedi (NOT-RUN; 32-bit süreçte CREATE INDEX bellek sınırına takılabilir). Soak, ARM/macOS/32-bit farklı mimari/big-endian çalıştırılmadı. Bu rapor Windows x86 32-bit ölçümü + WSL regresyonunu kapsar.
- Autocommit group commit yapılmadı; autocommit INSERT tek transaction'a çevrilmedi (yapay iyileştirme yasak). VDB her autocommit'te ayrı fsync yapar; 100K koşusunda `fsync_count=100000`. Fark bu maliyetten kaynaklanır.
- `range_delete_idx_500`'de heap WAL fsync + iki disk indeks commit fsync'leri (toplam ~5 fsync) mimari tabandır; fsync kapatılmadan 1,5×'e ulaşılmadı.
- Durability/fsync/WAL/rollback/savepoint/checkpoint/constraint/verifier/recovery yolları kapatılmadı; eşik, test ve veri hacmi gevşetilmedi. `IVdbBackend`'e metot eklenmedi; V2'ye dokunulmadı.
- SKIP'ler (Windows 5, WSL ayrıca listelenir) PASS sayılmaz. VDB V3 production-ready ilan edilmez.
