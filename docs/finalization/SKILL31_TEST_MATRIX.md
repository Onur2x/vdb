# SKILL31 Test Matrisi ve Kanıt Dizini

Bu dosya SKILL31 kapsamındaki tüm test/ölçüm sonuçlarını PASS, FAIL, SKIP ve NOT-RUN ayrımıyla listeler. SKIP veya NOT-RUN hiçbir zaman PASS sayılmaz. Profil A: VDB `DurableOnFlush=1` ↔ SQLite `journal_mode=WAL` + `synchronous=FULL`. Dayanıklılık, fsync, WAL, rollback, savepoint, checkpoint, kısıt, verifier veya recovery gevşetilmemiştir.

## Kaynak/ortam

- Başlangıç HEAD'i: `c069b0ab009027a5840cd8af6abea27c3d899eb1` (`c069b0a`).
- Bu matristeki post-fix kapılar, çalışma ağacındaki SKILL31 §9 düzeltmeleriyle (aşağıda) derlenmiştir; commit SHA'sı commit sonrası raporda güncellenir.
- Windows: FPC 3.2.4 i386-win32, `-MObjFPC -Scghi -O1 -g -l -vewnhibq`; SQLite 3.50.4; Python 3.14.0; Windows 11 (Ryzen 7 7730U).
- WSL: FPC 3.2.4 x86_64-linux (x86_64 Linux ABI), aynı makinede WSL2.
- Windows x64 FPC bu ortamda yok (`C:\lazarus\fpc\3.2.4\bin` altında yalnız `i386-win32`, `i386-linux`, `x86_64-linux`) → Windows x64 testleri **NOT-RUN**.

## 1. Kapı sonuçları (post-fix)

| Kapı seti | Platform | Komut | Sonuç | Kanıt |
|---|---|---|---|---|
| SKILL30 15 kapı | Windows i386 | `build\s31\gates15_win.bat` | **PASS** 15/15, SKIP=0, FAIL=0 | `build/s31/gates15_win.log` |
| SKILL30 15 kapı | WSL x86_64 | `wsl.exe bash /mnt/d/veritabani/build/s31/gates15.sh` | **PASS** 15/15, SKIP=0, FAIL=0 | `build/s31/gates15_wsl.log` |
| SKILL30 s2extra 7 test | Windows i386 | `build\s31\s2extra_win.bat` | **PASS** 7/7, SKIP=0, FAIL=0 | `build/s31/s2extra_win.log` |
| SKILL30 s2extra 7 test | WSL x86_64 | `wsl.exe bash /mnt/d/veritabani/build/s31/s2extra.sh` | **PASS** 7/7, SKIP=0, FAIL=0 | `build/s31/s2extra_wsl.log` |
| SKILL31 §9 10 yeni kapı | Windows i386 | `build\s31\gates31_win.bat` | **PASS** 10/10, SKIP=0, FAIL=0 | `build/s31/gates31_win.log` |
| SKILL31 §9 10 yeni kapı | WSL x86_64 | `build\s31\gates31_wsl.bat` | **PASS** 10/10, SKIP=0, FAIL=0 | `build/s31/gates31_wsl.log` |

### s2extra ayrıntıları

- Windows: `disk_index_integration` 50/0, `disk_index_crash` 56/0, `disk_index_scale` 17/0, `bulk_insert` 47/0, `multi_idx_cmp` 117/0, `s31_multi_session` PASS, `s31_index_lifecycle` 33/0.
- WSL: aynı set; `s31_index_lifecycle` 34/0 (UNIX'e özgü ek kontrol), diğerleri aynı PASS.

### gates31 ayrıntıları

Windows ve WSL'de aynı 10 kapı **PASS** (SKIP=0, FAIL=0):
1. `s31_multi_session` — PASS (S01–S12).
2. `stale_idx` — 22 PASS / 0 FAIL.
3. `s31_index_lifecycle` — Win 33/0, WSL 34/0.
4. `s31_pkonly_insert` — 23/0.
5. `s31_range_delete_boundaries` — FAIL_COUNT=0 (32 kontrol).
6. `s31_point_delete` — 614/0.
7. `s31_group_commit` — 11 PASS / 0 FAIL.
8. `s30_group_commit` — 5 PASS / 0 FAIL.
9. `checkpoint_view_consistency` — 34/0.
10. `disk_index_crash` (`heap` aşaması dahil) — 56/0.

## 2. §6 Resmi Profil A benchmark (Windows i386, 30 rep + 5 warmup)

| Workload | VDB p50 (us) | SQLite p50 (us) | Oran p50/p95/p99 | Hedef | Sonuç | Checksum |
|---|---:|---:|---|---|---|---|
| `autocommit_insert` 10K | 3,899,548 | 3,567,885 | 1.093 / 1.094 / 1.090 | p50 ≤1.1× | **PASS** | eşleşti |
| `autocommit_insert` 100K | 39,073,446 | 36,170,450 | 1.080 / 1.081 / 1.080 | p50 ≤1.1× | **PASS** | eşleşti |

Kanıt: `build/s31/s6/out_final2/write_gates_summary.csv`, `write_gates_meta.json`, `out_final2.log`. Binary SHA256 `9d18075ac77b9dd7fc20238df7880887e0004968f0dc8469060d22ba16e6271d`.

### §4 Range DELETE (30 rep / 5 warmup, Windows i386, Profil A)

| Workload | p50 | p95 | p99 | gate_3x | 1.5× hedef |
|---|---:|---:|---:|---|---|
| `range_delete_500` | 1.335 | 1.245 | 4.516 | PASS | — |
| `range_delete_idx_500` | **1.559** | 0.513 | 0.533 | PASS | p50 **FAIL** |
| `range_delete_10k` | 1.475 | **1.601** | 1.176 | PASS | p95 **FAIL** |
| `range_delete_idx_10k` | 0.653 | 0.403 | 0.383 | PASS | — |
| `range_delete_100k` | 1.192 | 1.649 | 1.621 | PASS | — |
| `range_delete_idx_100k` | 0.421 | 0.442 | 0.629 | PASS | — |

Checksum'lar eşleşti; iki alt metrik 1.5× hedefini kaçırdı. §5 `point_delete_tx` p50 1.222× (≤1.25 PASS); §3 WSL hedefleri ve Win OOM aşağıda.

## 3. §7 WSL x86_64 bellek/ölçek ölçümleri (`build/s31/s7/wsl/s7_results.txt`)

Ortam: WSL x86_64, `durable=1`, tek süreç; `tests/s30_scale64`. Not: harness'ın `DB_BYTES_*` alanları 0 yazdı (ölçüm hatası); dosya boyutları ayrıca `du/ls` ile alındı ve aşağıda verildi. Tüm PASS satırlarında reopen `VerifyEx(vmFull,True)`, COUNT ve SUM doğrulandı.

| Test | Sonuç | Önemli ölçümler |
|---|---|---|
| 1M `bulk_pkonly` (tek tx, durable) | **FAIL (ön-fix) → PASS (post-fix, 3/3 koşu)** | Ön-fix: commit OK, checkpoint ~3.14s, reopen `yanlis sayfa imaji` rc=217 (bkz. §4). Post-fix repro: ELAPSED 4.43–4.64s, COMMIT 1.90–1.98s, reopen 1.47–1.54s, COUNT 1,000,000, SUM 499,999,500,000, verify pages=8127 keys=1000001 lsn=3 PASS. (`repro_fix/work/r1..r3.log`) |
| 1M `bulk_insert` (tek tx) | **PASS** | ELAPSED 10.43s, COMMIT 6.46s, FSYNCS=1, WAL_FRAMES=11872, WAL 48,865,172 B, RSS 465,912 KB, reopen 2.61s, verify 2.53s, COUNT 1M, SUM 499,999,500,000, lsn=3 |
| 5M `bulk_pkonly` chunk=1M | **PASS** | ELAPSED 40.43s, COMMIT 4.54s, FSYNCS=5, WAL_FRAMES=42593, WAL 175,312,888 B, RSS 872,612 KB, reopen 10.70s, verify 10.08s, COUNT 5M, SUM 12,499,997,500,000, lsn=7 |
| 10M `bulk_pkonly` chunk=1M | **PASS** | ELAPSED 78.99s, COMMIT 4.63s, FSYNCS=10, WAL_FRAMES=85706, WAL 352,766,096 B, RSS 1,510,148 KB, reopen 22.24s, verify 20.36s, COUNT 10M, SUM 49,999,995,000,000, lsn=12 |
| 10M `bulk_insert` chunk=1M | **PASS** | ELAPSED 102.09s, COMMIT 6.49s, FSYNCS=10, WAL_FRAMES=125784, WAL 517,727,144 B, RSS 1,759,024 KB, reopen 30.11s, verify 27.55s, COUNT 10M, SUM 49,999,995,000,000, lsn=12 |
| 5M `bulk_pkonly` tek tx | **FAIL** | `EVDbException: WAL boyu siniri asildi (175296324 bayt > 67108864 bayt)` rc=217; WAL sınırı gevşetilmedi |
| 10M `bulk_pkonly` tek tx | **FAIL** | `WAL tampon siniri asildi (268437308 bayt > 268435456 bayt)` rc=217 |
| 10M `delete_idx` (prefill chunk=1M, tek DELETE tx) | **FAIL** | Prefill 312.66s, `PEAK_RSS_KB_PREFILL=3,037,628`; DELETE tx `WAL tampon siniri asildi (268437308 > 268435456)` rc=217 |
| 10M `delete_rollback` (rollback tx) | **PASS** | Prefill 312.68s, RSS 6,067,940 KB, ELAPSED 135.82s, COMMIT(ROLLBACK) 130.81s, WAL yazımı 0, reopen 25.74s, verify 23.35s, COUNT 10M, SUM 49,999,995,000,000, lsn=14 |
| 10M `update_all` chunk=1M (10 commit) | **PASS** | Prefill 320.61s, RSS prefill 3,037,580 KB, ELAPSED 474.31s, COMMIT 362.84s, FSYNCS=10, WAL_FRAMES=125776, WAL 517,694,216 B, RSS 4,127,640 KB, reopen 28.57s, verify 25.43s, COUNT 10M, SUM 50,000,005,000,000, lsn=24 |

Dosya boyutları (WSL `du -sb`, ilgili `.odb`/`.dix` dahil): 1M pkonly 33,296,384 B; 1M insert 48,635,904 B; 5M pkonly 174,440,448 B; 10M pkonly 350,994,432 B; 10M insert 515,145,728 B; 10M indeksli (iki `.dix`: 194 MiB + 251 MiB) toplam 980,918,272 B. 5M/10M tek-tx ve 10M delete_idx başarısız dizinlerde yalnız kısmi/boş dosya kaldı (16,384 B).

Windows i386'da `s30_scale64` 5M/10M tek-tx ve 10M chunk1m `EOutOfMemory` (rc=217) ile sonuçlandı; Windows x64 **NOT-RUN**. Kontrollü OOM/rollback: `tests/oom` fault-injection kapısı Win/WSL PASS (15/0), gerçek OS OOM testi yapılmadı.

## 4. §9 WSL W=8/T=10000 group-commit veri kaybı ve düzeltmeleri

### Ön-fix bulgu (FAIL)

`build/s31/s9/wsl/matrix_wsl_rest.txt`:
- Komut: `s31_group_commit <work> 8 10000`; `ok=80000 failed=0 retries=0 dup_rejected=8 dup_false_success=0 elapsed_ms=6264143 throughput=12.8 tx/s`.
- Reopen FAIL: count 79997/80000, sumw 279988/280000, sumseq 400014019/400040000; `SONUC: 8 PASS, 3 FAIL`, EXITCODE=1.
- Kayıp anahtarlar: `(w=1, seq=9165, id=2009165)`, `(w=5, seq=8298, id=6008298)`, `(w=6, seq=8518, id=7008518)`; `VerifyEx(vmFull,True)` PASS çıktı (mantıksal eksik satırı yakalamadı). Artifact `build/s31/s9/work/wsl_w8_t10000_r/gc.odb` (silinmeden önceki kayıt).

### Kök neden

İki ayrı yarış aynı sınıftı:
1. `TVDbPageStore.Flush`: §3 optimizasyonu `staleCheck := FHoldDepth <= 0` yapmıştı; `DropCacheForFullRefresh` `Flush(False)` çağırırken rezervasyon tutulabiliyordu, bayat kirli çerçeve yeni checkpoint sayfasını ezebiliyor ve WAL budandıktan sonra onaylı satırlar kayboluyordu. Düzeltme: `Flush(DoSync, AForceStaleCheck)`; `DropCacheForFullRefresh` `Flush(False, True)` çağırır.
2. `TVDbPageStore` rezervasyon sahipliği: `FHoldDepth > 0` süreç içi ortaktı ve thread sahibi (`FHoldOwner`) kontrol edilmiyordu. Arka plan checkpoint thread'i rezervasyonu aldığında ana thread `TryAcquireWriteHold`'u "iç içe giriş" sanıp aynı anda checkpoint/commit yapabiliyordu; ayrıca `RunBackgroundCheckpoint` rezervasyon tutarken `FEngCs` bekliyordu. Düzeltme:
   - `VDbPageStore.AcquireWrite`/`AcquireWriteHold`: `FHoldDepth > 0` ve `FHoldOwner <> mevcut thread` ise rezervasyon bırakılana kadar bekle.
   - `TryAcquireWriteHold`: yabancı thread sahibiyse `False` dön (iç içe sayma).
   - `VDbBackendV3.TVdbGate.TryEnter` eklendi; `RunBackgroundCheckpoint` sırası `FEngCs.TryEnter` → `TryAcquireWriteHold` → `AcquireDataWrite` → `Checkpoint`; alınamayan adımda kısmi kilit bırakılıp iş ertelenir (kilitlenme önlenir).

### Post-fix doğrulama

- 1M `bulk_pkonly` reopen yarışı: ön-fix 2/3 koşu `yanlis sayfa imaji` rc=217; post-fix 3/3 PASS (`build/s31/s7/repro_fix/work/r*.log`, özet yukarıda).
- WSL W=8/T=10000 post-fix: **PASS** (`build/s31/s9/wsl/w8_fixed.log`): `ok=80000/80000 failed=0 retries=0 dup_rejected=8 dup_false_success=0 elapsed_ms=11508515 throughput_tx_per_s=7.0`; reopen `VerifyEx` pages=713 keys=80001 lsn=80002, `count=80000/80000`, `sumw=280000/280000`, `sumseq=400040000/400040000`; `SONUC: 11 PASS, 0 FAIL`, `EXITCODE=0`. Bu, ön-fix 3 satır kaybının aynı parametrelerle giderildiğini gösterir; kalan hücreler aşağıdaki gibi NOT-RUN'dır.

### Group-commit matrisi

Windows i386 gerçek bağımsız bağlantılar (`build/s31/s9/win/matrix_win.txt`, ön-fix dönem kaydı): 12/12 hücre (1/2/4/8/16/32 yazar × 1K/10K tx) PASS; her hücrede failed=0, dup_false_success=0, reopen `VerifyEx(vmFull,True)`+count/sum/probe PASS. 32w/10K: ok=320000, 296000 ms, retries=1.

WSL x86_64 (`build/s31/s9/wsl/matrix_wsl.txt` + `matrix_wsl_rest.txt`, ön-fix):
- PASS: W=1/T=1000 (ok=1000, 3003 ms), W=1/T=10000 (ok=10000, 29066 ms), W=2/T=1000 (ok=2000, 13808 ms), W=2/T=10000 (ok=20000, 170126 ms), W=4/T=1000 (ok=4000, 46613 ms), W=4/T=10000 (ok=40000, 942044 ms, 42.5 tx/s).
- FAIL (ön-fix): W=8/T=10000 (yukarıda; 3 satır kayıp).
- NOT-RUN / tamamlanmadı: W=8/T=1000, W=16/T=1000, W=16/T=10000 (önceden 7200s'de kesildi), W=32/T=1000, W=32/T=10000. Bunlar PASS değildir.

## 5. §8 Benchmark denetimi

`tests/bench_scale/write_gates.lpr` ve `write_gates.py` kaynak denetimi tamamlandı: aynı şema/duyarlılık/tx/veri, rep başına taze DB, 5 warmup + 30 ölçüm, dönüşümlü sıra, p50/p95/p99/min/max, checksum/COUNT/SUM/MIN/MAX, hata sayısı, VDB fsync/WAL sayaçları, kaynak SHA. VDB lehine değişiklik bulunmadı. Eksikler: binary SHA otomatik kaydedilmiyor (ayrı hesaplandı), SQLite fsync/WAL iç sayaçları Python sqlite3 API'sinde yok (-1/NA), PK-only SQL/call asimetrisi belgelendi. Ayrıntı `SKILL31_SOURCE_AUDIT.md`/`SKILL31_PERFORMANCE_REPORT.md`.

## 6. Kayıp/eskimiş kanıt notu

- `build/s31/s9` dizini bir dönem dışarıdan silindiği için post-fix W=8 koşusunun ilk denemesi/logu kullanılamadı ve test yeniden derlenip çalıştırıldı; bu matriste yalnız mevcut loglara dayanılır.
- `build/` ve kök untracked raporlar commit edilmez; bu belgedeki yollar çalışma ortamındaki kanıt dosyalarını gösterir.


---

# SKILL32 — Test Matrisi Güncellemesi (2026-12-30)

> Yukarıdaki SKILL31 test matrisi tarihsel kayıt olarak korunmuştur. Bu bölüm
> SKILL32'nin final kaynakla üretilen kanıtlarını PASS/FAIL/SKIP/NOT-RUN olarak ekler.
> Güncel HEAD tabanı `67df999fbc16a0976bce7062d16810903bf16af1` (SKILL32 değişiklikleri
> çalışma ağacında; commit/push bu raporun kapsamında yapılmadı).

## 1. Kapı tabloları (final kaynak)

### Windows i386 (FPC 3.2.4-rc1 i386-win32)

| Set | Sonuç | Kanıt |
|---|---|---|
| SKILL31 15 kapı | **15/15 PASS** | `build\s32\gates_final\15\final\summary.txt` (skill25_dml 14.8s, wal_crash 2.0s, wal_recovery 1.8s, multi_writer 1.9s, stale_idx 1.6s, write_path 2.0s, index_rollback 3.0s, btree_integrity 1.9s, page_integrity 14.5s, sql_atomicity 2.9s, freelist 1.9s, dirty_refresh 2.2s, oom 2.6s, s29_scale 64.1s, s29_faults 2.7s) |
| s2extra 7 kapı | **7/7 PASS** | `build\s32\gates_final\s2\final\summary.txt` (disk_index_integration 2.7s, disk_index_crash 3.9s, disk_index_scale 5.9s, bulk_insert 2.4s, multi_idx_cmp 2.7s, s31_multi_session 33.4s, s31_index_lifecycle 0.7s) |
| gates31 10 kapı | **10/10 PASS** | `build\s32\gates_final\31\final\summary.txt` (s31_multi_session 23.8s, stale_idx 1.7s, s31_index_lifecycle 0.5s, s31_pkonly_insert 0.4s, s31_range_delete_boundaries 26.6s, s31_point_delete 4.8s, s31_group_commit 2.0s, s30_group_commit 1.5s, checkpoint_view_consistency 1.9s, disk_index_crash 2.4s) |
| WTL WAL tx limit | **29 PASS / 0 FAIL** | `build\s32\wtl_win\run4.log` |
| §1 group-commit 12 hücre | **12/12 PASS** | `build\s32\final6\matrix\matrix_win.txt` |
| §6 s30 çok-yazarlı | **6/6 PASS** | `build\s32\gc_multi_win\results.log` |
| Resmi Profil A benchmark | Karma (FAIL hedefler var) | `build\s32\bench\bench_summary.txt` |
| §3 ölçek testleri (nowalcap) | 1M testleri PASS; 5M/10M tek tx OOM rc=217 | `build\s32\scale_win2\*.log` |

### WSL x86_64 (FPC 3.2.4 x86_64-linux)

| Set | Sonuç | Kanıt |
|---|---|---|
| SKILL31 15 kapı | PASS 15/15 (`build\s32\gates_wsl\15_final.log`) | `build\s32\gates_wsl\15_final.log` |
| s2extra 7 kapı | PASS 7/7 (`build\s32\gates_wsl\s2_final.log`) | `build\s32\gates_wsl\s2_final.log` |
| gates31 10 kapı | PASS 10/10 (`build\s32\gates_wsl\31_final.log`) | `build\s32\gates_wsl\31_final.log` |
| WTL WAL tx limit | **29 PASS / 0 FAIL** | `build\s32\wtl_wsl2\run.log` |
| §1 group-commit | 7/12 PASS; W=32/T=1000 FAIL (rc=124, 2400 s timeout); W=4/8/16/32 × T=10000 **NOT-RUN** | `build\s32\gcwsl_final6\matrix\matrix_wsl.txt`, `matrix_wsl_t1000.txt` |
| §6 s30 çok-yazarlı | **6/6 PASS** | `build\s32\gc_multi_wsl\results.log` |
| §3 ölçek testleri | Karma; başarısızlar WAL limiti/ring | `build\s32\scale_wsl\results.log` |
| Resmi Profil A benchmark | Karma (FAIL hedefler var; 5M/10M ve autocommit 100K NOT-RUN) | `build\s32\bench_wsl_runs\{deletes,pkonly_small,pkonly_1m,chunk1m,autocommit10k}\out\write_gates_summary.csv` |

### Windows x64

**NOT-RUN** — FPC 3.2.4 `x86_64-win64` bu ortamda yok (`C:\lazarus\fpc\3.2.4\bin` altında yalnız i386-linux, i386-win32, x86_64-linux). WSL x86_64 sonuçları Windows x64 sayılmaz.

## 2. §1 Group-commit matrisi (özet)

- Win i386 12/12 PASS (W=1/2/4/8/16/32 × 1000/10000); her hücre `failed=0`, `dup_false_success=0`, 23/23 oracle PASS. W=32/T=10000 retries=69, 320000 ok, 603.8 tx/s. Ayrıntı `SKILL31_MULTI_SESSION_REPORT.md` SKILL32 bölümü.
- WSL x86_64: W=1/2 × 1000/10000 PASS (4 hücre); W=4/8/16 × 1000 PASS (3 hücre; her biri 23/0 oracle); W=32/T=1000 **FAIL** (rc=124, 2400 s zaman aşımı; PASS sayılmaz); W=4/8/16/32 × 10000 **NOT-RUN** (tamamlanmadı). Toplam 7/12 PASS, 1 FAIL, 4 NOT-RUN.

## 3. §3 WTL ve büyük tx kanıtı

- WTL (Win + WSL 29/29 PASS): `ecLimit` ret (`WAL boyu siniri asildi` / `WAL tampon siniri asildi`), otomatik parçalama yok, hayalet/yarım commit yok, `COMMIT_PRE_SYNC` crash (yok ya da tam), `COMMIT_POST_SYNC` crash (durabil), `CP_BEFORE_FLUSH` checkpoint crash sonrası commit korunur, OOM enjeksiyonu (skip=0) rollback + canlı oracle + WAL tamponu 0, reopen COUNT/SUM + VerifyEx. `COMMIT_AFTER_LOG` testi kaldırıldı: crash noktası yalnız replikasyon `FLog` etkinken `LogFinish` içinde tetikleniyor; test çocuğunda FLog kapalı.
- WSL x86_64 `s30_scale64` (`build\s32\scale_wsl\results.log`):
  - PASS: pk1m_nowal (COUNT 1M, SUM 499999500000, DB 33.29 MB, RSS 347,944 KB, reopen 1.48 s, verify 1.56 s); idx1m_nowal (DB 48.63 MB, RSS 624,724 KB); upd1m_idx_nowal (RSS 1,051,036 KB); del1m_nowal (COUNT 0); delrb1m_nowal (COUNT 1M korundu); pk5m_nowal_single (WalMaxBytes=0; COUNT 5M, RSS 1,973,352 KB); pk5m_nowal_chunk1m (FSYNCS=5, RSS 893,316 KB); pk10m_nowal_chunk1m (COUNT 10M, DB 350.99 MB, RSS 1,483,136 KB, reopen 18.62 s, verify 17.13 s); upd10m_idx_nowal_chunk1m (SUM_VAL 50000005000000, DB 515.14 MB, RSS 4,128,012 KB, reopen 24.70 s, verify 19.72 s).
  - FAIL (rc=217): pk5m_defaultcap `WAL boyu siniri asildi (175296324 > 67108864)` — varsayılan 64 MB limit; pk10m_nowal_single ve del10m_nowal `WAL tampon siniri asildi (268437308 > 268435456)` — 256 MB WAL tampon sert tavanı.
- Win i386: 1M pkonly/idx/update/delete/delete_rollback PASS (`build\s32\scale_win2`); 5M/10M tek tx ve 10M chunk1m `EOutOfMemory` rc=217 (önceki tur kanıtı; OOM başarı sayılmaz).

## 4. §2 Bellek profili (özet)

Ayrıntı `SKILL31_SOURCE_AUDIT.md` SKILL32 bölümü ve `build\s32\mem\win_summary.txt`, `build\s32\memwsl\wsl_summary.txt`.

| Senaryo | Win i386 | WSL x86_64 |
|---|---|---|
| pkonly 1M tek tx | PASS rc=0, peak RSS 353.1 MB, heap 138.8 MB, WAL buf 33.46 MB, index 37.75 MB, cp 85 ms, reopen 241 ms, verify 295 ms | PASS rc=0, peak RSS 356.0 MB, heap 143.4 MB, WAL buf 33.46 MB, cp 1.50 s, reopen 1.52 s, verify 1.61 s |
| pkonly 1M chunk=100k | PASS, peak 198.7 MB | PASS, peak 209.2 MB |
| idx_insert 500k tek tx | PASS, peak 303.9 MB | PASS, peak 354.9 MB |
| idx_insert 500k chunk=100k | PASS, peak 216.8 MB | PASS, peak 191.2 MB |
| update_all 200k tek tx | PASS, peak 207.5 MB | PASS, peak 241.7 MB |
| update_all 200k chunk=50k | PASS, peak 145.4 MB | PASS, peak 175.4 MB |
| delete_range 200k/100k | PASS, peak 140.8 MB | PASS, peak 151.8 MB |
| delete_rollback 200k/100k | PASS, peak 142.8 MB, keys 200001 korundu | PASS, peak 166.9 MB, keys 200001 korundu |
| pkonly 2M tek tx (Win) | FAIL rc=217 `EOutOfMemory` (32-bit sınır) | — |
| pkonly 5M tek tx | — | FAIL rc=217 `ecLimit WAL boyu siniri asildi (175296324 > 67108864)` |
| pkonly 5M chunk=500k | — | PASS, peak 835.8 MB, heap 468.5 MB, index 151.0 MB, reopen RSS 282.4 MB, DB 174.4 MB |
| update_all 1M chunk=1M | — | PASS, peak 1076.4 MB, reopen RSS 432.5 MB |
| delete_rollback 1M/1M | — | PASS, peak 746.9 MB, keys 1M korundu |

- Bellek kodu bu turda değiştirilmedi (düşük riskli kanıtlı kopya azaltma bulunamadı); zorunlu ihtiyaç hesabı: 1M pkonly heap ~139–143 MB + WAL 33.5 MB + checkpoint geçici ~67 MB → tepe RSS ~353–356 MB. Win 2M tek tx 32-bit OOM; WSL 5M chunk=500k 836 MB, update_all 1M 1076 MB, 10M update 4.13 GB.

## 5. §8 VerifyEx kapsamı ve bağımsız oracle

- VerifyEx (`VDbPageEngine.pas` 2488–2797) yalnız **yapısal** doğrulama yapar:
  - Açık işlem varken reddedilir.
  - `vmWal`: WAL başlık/CRC incelemesi; torn tail uyarıdır, bozulma sayılmaz; sayfalara/dosyaya dokunmaz.
  - `vmFull`/`vmIndex`/`vmQuick`: okunur-yazılır oturumda ve WAL/pending varsa normal modda önce `Checkpoint(True)` çalışır (dry-run'da atlanır ve rapor `(dry-run: acik commit denetlenmedi)` ekler).
  - Freelist zinciri (`VerifyFreeList`), tüm sayfalarda magic (`VDB_PAGE_MAGIC`), `PageNoOf=P` ve sayfa tipi (HEAP/OVERFLOW); CRC yalnız `vmFull` (`PageVerify`); trunk sayfaları atlanır.
  - `vmFull`/`vmIndex`: heap slot yürüyüşü (başarısız `PageGetCell` slotları sessizce atlanır), hücre başlığı, 8 bayt anahtar tekliliği, tasma işareti/zinciri (geçerli aralık, döngü sınırı, `VDB_PAGE_OVERFLOW` tipi, aynı tasma sayfası iki zincirde yasak, toplam bayt ilan edilen uzunlukla eşit, sahipsiz tasma sayfası yok), `keys = FHeap.Count`.
  - `vmQuick`: heap hücre/anahtar/tasma yürüyüşü YOK; yalnız sayfa kimliği/tipi + freelist.
  - Rapor: `sayfa=... serbest=... heap=... tasma=... trunk=... anahtar=... lsn=...`.
- **Kapsamadığı**: mantıksal COUNT/SUM/satır değerleri/ikincil indeks içeriği/SQL görünümü/UNIQUE/CHECK/benzersizlik kısıtları; atlanan slotlar; gerçek güç kesintisi (yalnız süreç ölümü simülasyonu). final5'te 3 kayıt kaybını VerifyEx PASS olarak geçirmişti.
- Kalıcı bağımsız oracle'lar `tests/s31_group_commit` içinde: her hücrede COUNT/SUM/SUMSEQ/MIN/MAX/checksum/probe, ikincil indeks (w-group count+sumseq) heap ile karşılaştırma, PK örnekleme, PK ve UNIQUE kısıt reddi ayrı, checkpoint+reopen sonrası aynı doğrulamalar, `VerifyEx(vmFull,True)`. WTL crash/limit/OOM testlerinde de COUNT/SUM/VerifyEx birlikte kullanılır.

## 6. Kayıp/eskimiş kanıt notu

- `build/` ve kök untracked raporlar ile WTL ilk hatalı koşudan kalan kök `child_*` dizinleri commit edilmez.
- `VDbExecutor.pas` CRLF farkı stage edilmez.

# SKILL33 — G Aşaması Test ve Kanıt Matrisi Eki (2026-12-31)

> Yukarıdaki SKILL31/SKILL32 test matrisi tarihsel olarak korunmuştur. G aşaması yeni test
> koşmadı; SKILL33 kapsamında üretilen/denetlenen kanıtları ve açık durumları ekler.

## G aşaması denetim kanıtları

- `build/s33/G/bench_audit.py` → `build/s33/G/bench_audit.json`, `bench_audit.txt`: 12 benchmark koşusunun ham `write_gates.csv` kayıtlarını denetler; tüm koşularda `ERRORS=0`, `PROFILE_MATCH=yes`, `REPS_MIN_OK=yes`, hücre başına 30 ölçülen + 5 warmup, `pct_all_match_summary=True`; 12 koşuda `error_markers_in_out=[]`.
- `build/s33/G/G_report.md`: G1 kimlik tablosu, G2 min/max/mean/std ve hata/başarılı tekrar, G3 platform ayrımı ve G4 rapor güncelleme kaydı.
- `build/s33/G/stats_tables.md`: C ve D için tam istatistik tabloları; `build/s33/G/fsinfo.py`: Windows RAM/FS kanıtı (16,474,505,216 B; `D:` NTFS).
- Build log kanıtları: `build/s33/bench_win/build.log` (FPC 3.2.4-rc1 i386), `build/s33/bench_wsl/build.log` (FPC 3.2.2+dfsg-9ubuntu1 x86_64); metadata'daki WSL 3.2.4 etiketi hatalıdır.
- G'de testler yeniden koşulmadı. D aşamasından devralınan ve G'de yalnız raporlanan test kanıtları: Win 28/28 kapı, WSL 28/28 kapı, WTL 29/29 Win+WSL, bağımsız oracle 20/20 Win+WSL; D3 silme kapsamı (`s31_point_delete` 614 PASS; `s31_range_delete_boundaries` FAIL_COUNT=0; `skill25_dml`/`index_rollback`/`multi_idx_cmp` 117/117/`checkpoint_view_consistency` 34/34). Bu sayılar H aşamasında yeniden doğrulanacaktır.

## SKILL33 durum tablosu (G itibarıyla)

| Alan | Durum | Kanıt / not |
|---|---|---|
| Win32/i386 derleme | PASS (önceki D kanıtı) | `build/s33/bench_win/build.log`; G'de yeni derleme yok |
| Linux x86_64 derleme | PASS (önceki D kanıtı) | `build/s33/bench_wsl/build.log`; FPC 3.2.2 |
| Windows x64 | **NOT-RUN** | FPC x86_64-win64 yok |
| Benchmark ölçüm kalitesi | PASS (denetim) | 12 koşu, 30+5, ERRORS=0, gate PASS; aykırılar raporlandı |
| Win D baseline ham veri | **KAYIP/EZİLMİŞ** | yalnız `D_all_baseline.txt` özeti; provenance açığı |
| C Win pkonly/chunk ham veri | **TUTARSIZ/EZİLMİŞ** | `change_C.md` değerleri ham dosyalarla uyuşmuyor |
| WSL D baseline/final ham veri | PASS (denetim) | `bench_wsl_runs/deletes` ve `deletes_D1` korunmuş |
| D performans hedefleri | **Kısmen / hedef dışı** | `change_D.md`; final readiness H'de |
| 5M/10M Profil A benchmark | **NOT-RUN** | WAL limiti/256 MB tampon tavanı |
| WSL 100K autocommit resmi 30+5 | **NOT-RUN** | C'de 10K koşuldu; 100K resmi tablo yok |

## SKILL33 benchmark kimliği (G1/G3, 2026-12-31)

| Alan | Değer |
|---|---|
| Repo / branch | `D:\veritabani` / `main` |
| Güncel HEAD | `8779d05703852a43c903b3f72f5381799e1b38e4` (`8779d05` D; zincir `0ed6029` → `2ba797f` A → `ae78ecc` F → `e59ce2c` B/E → `8779d05` D) |
| Benchmark metadata HEAD | D koşuları `e59ce2c`; C koşuları `0ed6029` veya `e59ce2c` |
| Dirty working tree | D koşuları **dirty**: `VDbPageStore.pas` Unix `pread` (commit öncesi) + `VDbExecutor.pas` kullanıcı CRLF değişikliği; Windows'ta `pread` derlenmez, WSL'de derlenir. C koşularında dirty durumu metadata'da yok (kayıtlı değil); C'de üretim kodu değişmedi. |
| Compiler (Windows) | **FPC 3.2.4-rc1 [2025/11/08] i386-win32** (metadata `FPC 3.2.4 i386`) |
| Compiler (WSL) | **FPC 3.2.2+dfsg-9ubuntu1 [2022/04/11] x86_64-linux**; metadata'daki `FPC 3.2.4 x86_64-linux` etiketi yanlıştır (çağıran string); build logu belirleyicidir |
| Compiler flags | `-Mdelphi -Sh -Fu. -FU<çıktı dizini> -o<exe>`; optimizasyon bayrağı yok |
| CPU / RAM | Win: AMD Ryzen 7 7730U, 16 CPU; 16,474,505,216 B RAM. WSL: 16 CPU (metadata `x86_64`); 7,975,665,664 B RAM |
| OS / FS | Win 11 10.0.26300, AMD64, `D:` NTFS; WSL Linux 6.6.87.2-microsoft-standard-WSL2, kök `ext4`, `/mnt/d` `9p` (DrvFs) |
| SQLite / Python | Win SQLite 3.50.4 / Python 3.14.0; WSL SQLite 3.37.2 / Python 3.10.12 (karıştırılmaz) |
| Durability | Profil A: VDB `DurableOnFlush=1`; SQLite `journal_mode=WAL` + `synchronous=FULL`; tüm koşular `PROFILE_MATCH=yes` |
| Dataset / schema | `bench (id INTEGER PRIMARY KEY, val INTEGER)` (pkonly/chunk); `bench (id INTEGER PRIMARY KEY, grp INTEGER, val INTEGER, txt TEXT)` (autocommit/DELETE), `grp=i mod 10`, `val=i`, `txt='row-i'`; indeksli DELETE'te `ix_bench_grp(grp)` + `ix_bench_val(val)`; id=0..N-1 |
| Transaction boyutu | `single_tx`, `autocommit_200`, `autocommit_10000`, `autocommit_100000`, `chunks_1m_1` (tablolarda `tx`) |
| Warmup / tekrar | Tüm hücreler 5 warmup + 30 ölçülen tekrar; `REPS_MIN_OK=yes`; başarılı 30/30, başarısız 0, `ERRORS=0` |
| Benchmark hash | `write_gates.py` SHA256 `365c5a3d202d473f0f2e98ddd59d097031afaee4a2c1e64978a26011f68d0c51`; `write_gates.lpr` SHA256 `44e2799178fd6c21762195ca1f1d89b850439a9b19661a8029813475afa18b14` |
| Sıra | `alternating`; her tekrar taze DB; iki motor aynı koşu düzeninde |

Ayrıntılı G denetimi: `build/s33/G/G_report.md`, ham istatistikler `build/s33/G/bench_audit.json` ve `build/s33/G/bench_audit.txt`.
---

# SKILL33 — H Test ve Kanıt Matrisi (2026-12-31)

> Önceki SKILL31/SKILL32/SKILL33-G test matrisi tarihsel olarak korunmuştur. Bu ek H aşamasının taze test sonuçlarını ekler.

Kod durumu: HEAD `8779d05703852a43c903b3f72f5381799e1b38e4` (`8779d05`); A `2ba797f`, F `ae78ecc`, B/E `e59ce2c`, D `8779d05`. H'de üretim kodu değiştirilmedi; `VDbExecutor.pas` kullanıcı CRLF değişikliği dokunulmadı. Tüm H testleri Win32/i386 ve WSL x86_64'te taze derlenip koşuldu; Windows x64 FPC yok → NOT-RUN. Rapor: `build/s33/H/change_H.md`.

## H taze test matrisi

| Kategori | Win32/i386 | Linux x86_64 | Windows x64 |
|---|---|---|---|
| Build (oracle tam derleme) | RC=0; 540 W / 0 E / 616 N | RC=0; 404 W / 0 E / 625 N | NOT-RUN |
| Build (30 log toplamı) | 13,207 W / 0 E | 9,857 W / 0 E | NOT-RUN |
| s33_integrity_oracle | 20/20 PASS | 20/20 PASS | NOT-RUN |
| s32_wal_tx_limit (WTL) | 29/29 PASS | 29/29 PASS | NOT-RUN |
| 28 gate testi | 28/28 PASS | 28/28 PASS | NOT-RUN |
| Temel/crash/WAL/checkpoint/multi-session/UNIQUE/PK/INSERT/DELETE/UPDATE/rollback/reopen | PASS | PASS | NOT-RUN |
| Büyük transaction WTL/B/E sınırları | PASS sınırlarda; 4M OOM | PASS sınırlarda; 10M buffer tavanı | NOT-RUN |
| 5M/10M resmi Profil A benchmark | NOT-RUN (SKILL32 OOM) | NOT-RUN | NOT-RUN |
| UPDATE performans benchmark | NOT-RUN | NOT-RUN | NOT-RUN |
| WSL T=10000 uzun matris hücreleri | — | NOT-RUN | — |

## 28 gate testi ayrıntısı (Win / WSL)

skill25_dml 140/140; wal_crash PASS/PASS; wal_recovery 27/27; multi_writer 12/12; stale_idx 22/22; write_path 20/20; index_rollback 53/53; btree_integrity 152/152; page_integrity 21/21; sql_atomicity 138/138; freelist 32/32; dirty_refresh 5/5; oom 15/15; s29_scale_durability 19/19; s29_faults 19/19; disk_index_integration 50/50; disk_index_crash 56/56; disk_index_scale 17/17; bulk_insert 47/47; multi_idx_cmp 117/117; s31_multi_session PASS/PASS; s31_index_lifecycle 33/34; s31_pkonly_insert 23/23; s31_range_delete_boundaries FAIL_COUNT=0/0; s31_point_delete 614/614; s31_group_commit 23/23; s30_group_commit 5/5; checkpoint_view_consistency 34/34 (tümü PASS, FAIL=0).

## H3 veri doğruluğu notu

`s33_integrity_oracle` bağımsız SQL oracle'ı (COUNT/SUM/seq/v/FNV/VerifyEx/reopen) Win ve WSL'de 20/20 PASS; benchmark gate'leri COUNT/SUM/checksum PASS. Ancak 28 eski gate testinin her biri ayrı bağımsız oracle çağırmıyor; kendi assert'leri + COUNT/SUM/VerifyEx kullanıyor. H3 "her testte bağımsız oracle" kısmen karşılandı. Ham kayıtlar `build/s33/H/`; ayrıntı `build/s33/H/change_H.md`.



---

# SKILL33 — H-x64 Windows x64 Test Matrisi Eki (2026-12-31)

> Önceki test matrisi tarihsel olarak korunmuştur. Bu ek Windows x64 satırlarını ekler; önceki "Windows x64 NOT-RUN" satırı bu ek ile güncellenir.

Kod durumu: HEAD `5e5ac835096d14b9e5eda5a490fa3ef0f26df3b2` (`5e5ac83`); çalışma ağacında kullanıcı `VDbExecutor.pas` CRLF değişikliği var (dokunulmadı, stage edilmedi). Windows x64 FPC bulundu: `C:\lazarus\fpc\3.2.4\bin\i386-win32\ppcx64.exe`, banner `Free Pascal Compiler version 3.2.2 [2026/02/20] for x86_64`, `Target OS: Win64 for x64`; RTL için `-FuC:\lazarus\fpc\3.2.4\units\x86_64-win64` ve `...\*` verildi. Ayrıntı: `build/s33/H/x64_report.md`; build özeti `build/s33/H/x64_build_summary.json`; test logları `build/s33/H/x64_gates.log`, `x64_oracle/run.log`, `x64_wtl/run.log`; benchmark `build/s33/H/x64_bench/runs/*/out/`.

| Kategori | Windows x64 (Win64/x64, HEAD 5e5ac83) |
|---|---|
| Build (31 log) | 10,285 warning / **0 error**; oracle 405 W, WTL 405 W |
| s33_integrity_oracle | **20/20 PASS** (Win i386/WSL ile aynı hashes) |
| s32_wal_tx_limit (WTL) | **29/29 PASS** |
| 28 gate testi | **28/28 PASS** |
| H2 kategorileri | Temel, crash recovery, WAL, checkpoint, multi-session, UNIQUE, PK, INSERT, DELETE, UPDATE, rollback, reopen PASS; büyük tx WTL limit/OOM PASS |
| 5M/10M resmi Profil A | **NOT-RUN** |
| autocommit 100K resmi 30+5 | **NOT-RUN** (autocommit 10K 30+5 PASS, 1.068/1.066/1.041) |
| UPDATE performans benchmark | **NOT-RUN** |
| Windows x64 performans SKILL32 karşılaştırması | SKILL32 x64 verisi yok → karşılaştırma yok; yeni temel ölçüm `SKILL31_PERFORMANCE_REPORT.md` H-x64 bölümünde |

NOT-RUN hücreler PASS sayılmadı. Gate logları `build/s33/H/x64_gates/<test>/{build,run}.log`; 28 gate özet `build/s33/H/x64_gates.log`.

---

# SKILL33 — Perf-2: UPDATE Ölçümü ve Taze Performans Tekrarları (2027-01-01)

> Önceki SKILL31/SKILL32/SKILL33-G/H/H-x64 kayıtları tarihsel olarak korunmuştur. Bu ek, H ve H-x64 eklerinde "UPDATE performans benchmark NOT-RUN" olarak açık kalan kalemi kapatır; ayrıca H’de hedef üstü görünen bazı hücrelerin taze tekrarlarını ekler.

Kod durumu: HEAD `7563a8d189ae1fa9d38a07a4985f1b39536a3fd3` (`7563a8d`); üretim kodu bu turda değiştirilmedi; çalışma ağacında yalnız kullanıcı `VDbExecutor.pas` CRLF değişikliği var (dokunulmadı, stage edilmedi). Benchmark kaynakları değişmedi: `write_gates.py` SHA256 `365c5a3d202d473f0f2e98ddd59d097031afaee4a2c1e64978a26011f68d0c51`, `write_gates.lpr` SHA256 `44e2799178fd6c21762195ca1f1d89b850439a9b19661a8029813475afa18b14`. Profil A: VDB `DurableOnFlush=1` ↔ SQLite `journal_mode=WAL` + `synchronous=FULL`; 30 tekrar + 5 warmup, alternating. Oran = VDB/SQLite (küçük iyi). Platformlar ayrı ölçülür; SQLite sürümü Windows 3.50.4, WSL 3.37.2; WSL çalışma dizini `/mnt/d` (9p/DrvFs). Hiçbir eşik/test/durability gevşetilmedi.

## A. UPDATE benchmark (tüm platformlar, resmi 30+5 alternating)

Kapsam notu: SKILL33 açık oran hedeflerini (p50<=1.10, p95<=1.20, p99<=1.25) yalnız INSERT (C) ve DELETE (D) için tanımlar; UPDATE için explicit oran hedefi yoktur. `gate_3x` yalnız güvenlik kapısıdır (<=3x). UPDATE doğruluğu ayrıca cnt/sum/checksum eşleşmesi ve ERRORS=0 ile doğrulandı.

### Windows i386 (Win32/i386)

- compiler: `FPC 3.2.4-rc1 [2025/11/08] i386`; platform: `Windows;python=3.14.0;sqlite=3.50.4;vdb=win32/i386`; ERRORS=0; tüm hücrelerde cnt/sum/chk eşleşmesi YES (30/30).

| İş yükü | N | VDB p50/p95/p99 us | SQLite p50/p95/p99 us | Oran p50/p95/p99 | gate_3x | cnt/sum/chk |
|---|---:|---:|---:|---|---|---|
| update_10k | 100000 | 2384/2763/3046 | 1978/2675/2689 | 1.205/1.033/1.133 | PASS | YES (30/30) |
| update_100k | 100000 | 13474/14893/22056 | 11152/12581/16711 | 1.208/1.184/1.320 | PASS | YES (30/30) |
| update_10k_autocommit | 100000 | 4335303/5254477/5296428 | 3507758/4082213/14309501 | 1.236/1.287/0.370 | PASS | YES (30/30) |
| update_indexed | 100000 | 13050/14055/14938 | 17935/19618/19804 | 0.728/0.716/0.754 | PASS | YES (30/30) |
| update_unindexed | 100000 | 12850/13873/13882 | 8793/9942/10317 | 1.461/1.395/1.346 | PASS | YES (30/30) |
| update_indexed_100k | 100000 | 55328/59984/61389 | 101222/104028/104740 | 0.547/0.577/0.586 | PASS | YES (30/30) |
| update_unindexed_100k | 100000 | 56711/61020/61342 | 59364/61108/62283 | 0.955/0.999/0.985 | PASS | YES (30/30) |

### Linux x86_64 (WSL2)

- compiler: `FPC 3.2.2+dfsg-9ubuntu1 [2022/04/11] x86_64-linux`; platform: `Linux;python=3.10.12;sqlite=3.37.2;vdb=linux/x86_64`; ERRORS=0; tüm hücrelerde cnt/sum/chk eşleşmesi YES (30/30).

| İş yükü | N | VDB p50/p95/p99 us | SQLite p50/p95/p99 us | Oran p50/p95/p99 | gate_3x | cnt/sum/chk |
|---|---:|---:|---:|---|---|---|
| update_10k | 100000 | 10553/14385/14611 | 22271/30982/32235 | 0.474/0.464/0.453 | PASS | YES (30/30) |
| update_100k | 100000 | 42324/47289/65016 | 130405/155750/188867 | 0.325/0.304/0.344 | PASS | YES (30/30) |
| update_10k_autocommit | 100000 | 37168111/40600603/41451015 | 22652793/25006238/26845952 | 1.641/1.624/1.544 | PASS | YES (30/30) |
| update_indexed | 100000 | 51851/65662/74394 | 452888/567397/628632 | 0.114/0.116/0.118 | PASS | YES (30/30) |
| update_unindexed | 100000 | 52313/72222/74156 | 251588/292844/325856 | 0.208/0.247/0.228 | PASS | YES (30/30) |
| update_indexed_100k | 100000 | 119422/139798/152806 | 734860/823105/840747 | 0.163/0.170/0.182 | PASS | YES (30/30) |
| update_unindexed_100k | 100000 | 119001/134776/140262 | 1960266/2125362/2202543 | 0.061/0.063/0.064 | PASS | YES (30/30) |

### Windows x64 (Win64/x64)

- compiler: `FPC 3.2.2 [2026/02/20] x86_64`; platform: `Windows;python=3.14.0;sqlite=3.50.4;vdb=win64/x64`; ERRORS=0; tüm hücrelerde cnt/sum/chk eşleşmesi YES (30/30).

| İş yükü | N | VDB p50/p95/p99 us | SQLite p50/p95/p99 us | Oran p50/p95/p99 | gate_3x | cnt/sum/chk |
|---|---:|---:|---:|---|---|---|
| update_10k | 100000 | 3009/5034/8784 | 2449/5277/7090 | 1.229/0.954/1.239 | PASS | YES (30/30) |
| update_100k | 100000 | 25678/39638/52695 | 25647/29991/30234 | 1.001/1.322/1.743 | PASS | YES (30/30) |
| update_10k_autocommit | 100000 | 7730015/9553821/10103960 | 5306976/5707464/5709027 | 1.457/1.674/1.770 | PASS | YES (30/30) |
| update_indexed | 100000 | 29914/70406/124953 | 54943/86718/115792 | 0.544/0.812/1.079 | PASS | YES (30/30) |
| update_unindexed | 100000 | 29289/47063/82494 | 24396/74790/100960 | 1.201/0.629/0.817 | PASS | YES (30/30) |
| update_indexed_100k | 100000 | 144834/203356/204302 | 312460/365366/378640 | 0.464/0.557/0.540 | PASS | YES (30/30) |
| update_unindexed_100k | 100000 | 141204/177274/188355 | 169291/196515/208031 | 0.834/0.902/0.905 | PASS | YES (30/30) |

**UPDATE değerlendirmesi:** Üç platformda 7 iş yükünün tamamı ölçüldü; tümü `gate_3x` PASS ve veri eşleşmesi YES. Win i386’da PK aralık UPDATE oranları ~1.21–1.32 (hedef tanımlı değil; `wal_bytes_written` 3.19 MB, fsync 1, commit medyan 1.47 ms), indeksli UPDATE’ler 0.55–0.73; autocommit UPDATE 1.24/1.29 (10000 fsync). Win x64’te PK aralık ~1.00–1.74, indeksli 0.46–1.08, autocommit 1.46–1.77 (10000 fsync, fsync medyan ~4.75 s). WSL’de /mnt/d 9p gecikmesi SQLite’ı çok yavaşlattığı için toplu UPDATE oranları 0.06–0.47; buna karşın 10000 ayrı fsync içeren autocommit UPDATE 1.54–1.64. Bu oranlar işlem içi VDB tarafında ek bir regresyon göstermez; asıl maliyet Profil A durability sözleşmesindeki fsync/commit’tir. H/H-x64 eklerindeki "UPDATE performansı NOT-RUN" satırları bu ek ile **geçersiz** olmuştur (tarihsel kayıt korunur).

## B. Taze performans tekrarları (Profil A, 30+5 alternating)

### Windows i386 DELETE (taze tekrar)

- compiler: `FPC 3.2.4-rc1 [2025/11/08] i386`; platform: `win32/i386`; ERRORS=0; cnt/sum/chk eşleşmesi YES (30/30).

| İş yükü | N | VDB p50/p95/p99 us | SQLite p50/p95/p99 us | Oran p50/p95/p99 | gate_3x | cnt/sum/chk |
|---|---:|---:|---:|---|---|---|
| point_delete | 100000 | 83125/95409/108414 | 73625/98398/109705 | 1.129/0.970/0.988 | PASS | YES (30/30) |
| point_delete_tx | 100000 | 2965/5188/5446 | 2183/4655/4920 | 1.358/1.115/1.107 | PASS | YES (30/30) |
| range_delete_500 | 100000 | 666/2738/2943 | 464/642/840 | 1.435/4.265/3.504 | PASS | YES (30/30) |
| range_delete_10k | 100000 | 2052/4781/5450 | 1321/2467/3275 | 1.553/1.938/1.664 | PASS | YES (30/30) |
| range_delete_100k | 100000 | 11143/19272/19567 | 8331/14723/14871 | 1.338/1.309/1.316 | PASS | YES (30/30) |
| range_delete_idx_500 | 100000 | 2247/3619/3658 | 1417/2188/2671 | 1.586/1.654/1.370 | PASS | YES (30/30) |
| range_delete_idx_10k | 100000 | 4761/7793/7830 | 7499/13731/17351 | 0.635/0.568/0.451 | PASS | YES (30/30) |
| range_delete_idx_100k | 100000 | 19753/23298/23555 | 45260/50955/57895 | 0.436/0.457/0.407 | PASS | YES (30/30) |

### Windows i386 autocommit_insert 100K (taze tekrar)

- compiler: `FPC 3.2.4-rc1 [2025/11/08] i386`; platform: `win32/i386`; ERRORS=0; cnt/sum/chk eşleşmesi YES (30/30).

| İş yükü | N | VDB p50/p95/p99 us | SQLite p50/p95/p99 us | Oran p50/p95/p99 | gate_3x | cnt/sum/chk |
|---|---:|---:|---:|---|---|---|
| autocommit_insert | 100000 | 41328045/45327676/47706777 | 38602534/40793509/41377968 | 1.071/1.111/1.153 | PASS | YES (30/30) |

### Windows x64 DELETE (taze tekrar)

- compiler: `FPC 3.2.2 [2026/02/20] x86_64`; platform: `win64/x64`; ERRORS=0; cnt/sum/chk eşleşmesi YES (30/30).

| İş yükü | N | VDB p50/p95/p99 us | SQLite p50/p95/p99 us | Oran p50/p95/p99 | gate_3x | cnt/sum/chk |
|---|---:|---:|---:|---|---|---|
| point_delete | 100000 | 84589/106200/107505 | 71262/82767/83269 | 1.187/1.283/1.291 | PASS | YES (30/30) |
| point_delete_tx | 100000 | 3039/4698/11524 | 2050/3426/4666 | 1.482/1.371/2.470 | PASS | YES (30/30) |
| range_delete_500 | 100000 | 746/1935/4753 | 538/1459/2642 | 1.387/1.326/1.799 | PASS | YES (30/30) |
| range_delete_10k | 100000 | 2935/4943/5576 | 1876/4121/4636 | 1.564/1.199/1.203 | PASS | YES (30/30) |
| range_delete_100k | 100000 | 14759/20408/26497 | 8698/14068/15712 | 1.697/1.451/1.686 | PASS | YES (30/30) |
| range_delete_idx_500 | 100000 | 2397/3820/4614 | 1399/2279/3024 | 1.713/1.676/1.526 | PASS | YES (30/30) |
| range_delete_idx_10k | 100000 | 5473/7520/8636 | 7976/13048/13397 | 0.686/0.576/0.645 | PASS | YES (30/30) |
| range_delete_idx_100k | 100000 | 22452/25862/30897 | 45150/49808/51929 | 0.497/0.519/0.595 | PASS | YES (30/30) |

### Linux x86_64 (WSL2) autocommit_insert 100K (taze tekrar)

- compiler: `FPC 3.2.2+dfsg-9ubuntu1 [2022/04/11] x86_64-linux`; platform: `linux/x86_64`; ERRORS=0; cnt/sum/chk eşleşmesi YES (30/30).

| İş yükü | N | VDB p50/p95/p99 us | SQLite p50/p95/p99 us | Oran p50/p95/p99 | gate_3x | cnt/sum/chk |
|---|---:|---:|---:|---|---|---|
| autocommit_insert | 100000 | 303595894/308374042/308778841 | 181807925/192283152/193742508 | 1.670/1.604/1.594 | PASS | YES (30/30) |

### Linux x86_64 (WSL2) 1M PK-only / chunk1m (taze tekrar)

- compiler: `FPC 3.2.2+dfsg-9ubuntu1 [2022/04/11] x86_64-linux`; platform: `linux/x86_64`; ERRORS=0; cnt/sum/chk eşleşmesi YES (30/30).

| İş yükü | N | VDB p50/p95/p99 us | SQLite p50/p95/p99 us | Oran p50/p95/p99 | gate_3x | cnt/sum/chk |
|---|---:|---:|---:|---|---|---|
| bulk_pkonly | 1000000 | 3988187/4125020/4150757 | 2297705/2455406/2455433 | 1.736/1.680/1.690 | PASS | YES (30/30) |
| bulk_pkonly_chunk1m | 1000000 | 3992134/4441194/4483659 | 2318030/2394345/2411058 | 1.722/1.855/1.860 | PASS | YES (30/30) |

**Tekrar değerlendirmesi:**

- **Windows i386 `autocommit_insert` 100K:** H’de 1.182/1.156/1.087 (p50 hedef üstü) görünen hücre taze resmi tekrarda **1.071/1.111/1.153** ölçüldü; SKILL33 hedefleri p50<=1.10, p95<=1.20, p99<=1.25 -> **PASS**. SKILL32 (1.067) ve C sonrası üretim değişmediği için H’deki açık varyanstı; üretim değişikliği gerekmedi.

- **Windows i386 `point_delete` p99:** H’deki 3.896x tek aykırı (312 ms) tekrar etmedi; taze p50/p95/p99 1.129/0.970/0.988. p50 1.129 > 1.10 hedefi, medyan farkı fsync (VDB 64.6 ms/200 fsync, 83.1 ms toplam).

- **Windows i386 DELETE diğerleri:** `point_delete_tx` 1.358, `range_delete_500` 1.435 (yüksek varyans, H’de 1.120), `range_delete_10k` 1.553, `range_delete_100k` 1.338, `range_delete_idx_500` 1.586 hedef üstü; `range_delete_idx_10k` 0.635 ve `range_delete_idx_100k` 0.436 hedef içi. Kök nedenler `change_D.md` §4.3: nokta/autocommit fsync, aralıkta `BatchDeleteWithOldEx` DBGDEL + ApplyBatch/WAL, indekslide `DeletePkRangeNode` ağaç taraması (küçük aralıkta ~845 us). D kapsamında üretim değişikliği yok; daha ileri hız batch silme veri yapılarının yeniden yazılmasını gerektirir.

- **Windows x64 DELETE:** Taze tekrarda da çoğu hücre hedef üstü (point_delete 1.187/1.283/1.291; point_delete_tx 1.482/1.371/2.470; range_delete_100k 1.697/1.451/1.686; range_delete_idx_500 1.713/1.676/1.526); `range_delete_idx_10k` 0.686 ve `range_delete_idx_100k` 0.497 hedef içi. H-x64 temel ölçümüyle uyumlu; SKILL32 x64 tabanı olmadığından regresyon iddiası yoktur.

- **Linux x86_64 `bulk_pkonly` / `bulk_pkonly_chunk1m` 1M:** Taze tekrarda 1.736/1.680/1.690 ve 1.722/1.855/1.860; H’deki 1M PK-only 1.723/1.805/1.594 ve chunk1m 1.718 hedef üstü sonuçları **tekrarlanabilir**; varyans değil. Kök neden C raporunda: 9p ortamında `TryReadGen` syscall tekrarı / Exists ~%73 ve dosya G/Ç gecikmesi. Üretim değişikliği bu turda yapılmadı.

- **Linux x86_64 (WSL2) `autocommit_insert` 100K:** Resmi 30+5 tamamlandı; VDB p50/p95/p99 303595894/308374042/308778841 us, SQLite 181807925/192283152/193742508 us, oran **1.670/1.604/1.594**, gate PASS, cnt/sum/chk YES (30/30). 100000 ayrı autocommit fsync /mnt/d (9p) üzerinde VDB fsync sözleşmesi maliyeti; SKILL33’te bu hücre için oran hedefi yoktur (autocommit 10K hedefi ayrı hücredir).


**Genel karar:** Final karar değişmez: **CONDITIONALLY READY**. UPDATE benchmark’ı artık tüm platformlarda ölçülüdür ve veri doğruluğu eşleşir; Win i386 `autocommit_insert` 100K hedefi taze resmi tekrarla PASS’tir; kalan hedef üstü hücreler (Win/WSL/x64 DELETE’lerin bir kısmı, WSL 1M PK-only/chunk1m) tekrarlanabilir olup kök nedenleri C/D raporlarında açıklanmıştır. 5M/10M Profil A, WSL §1 T=10000 uzun hücreleri, x64 5M/10M ve x64 `autocommit_insert` 100K hâlâ NOT-RUN’dur; NOT-RUN PASS sayılmaz.

---

# SKILL33 — Sıra 3: Büyük Transaction ve Bellek Sınırları (2027-01-01)

> Önceki SKILL31/SKILL32/SKILL33-G/H/H-x64/Perf-2 kayıtları tarihsel olarak korunmuştur. Bu ek, SKILL33 sıra 3 (büyük transaction / bellek) kapsamında 5M/10M tek tx davranışını ve mimari sınırları resmi/kanıt ölçümleriyle belgeler.

Kod durumu: HEAD `12429335643a8819fb935b9fff5ab3c1259362c5` (`1242933`); **üretim kodu bu turda değiştirilmedi**; `VDbExecutor.pas` kullanıcı CRLF değişikliği dokunulmadı/stage edilmedi. Design D (tx sırasında WAL’e artımlı yazma) bu turda **uygulanmadı**; öneri listesi maddesi 3’ün “sınırlar resmi benchmark’la belgelenmeli” yolu seçildi (gerekçe aşağıda ve `build/s33/perf/sira3_notes.md`).

**Yalnız benchmark harness değişikliği (ölçüm amaçlı):** `tests/bench_scale/write_gates.lpr` artık `VDB_BENCH_WAL_MAX_BYTES` ortam değişkenini okur: boşsa üretim varsayılanı (`VDB_WAL_MAX_BYTES` = 64 MB) korunur; `0` WAL boyu sınırını kapatır (bellek tampon tavanı `VDB_WAL_BUF_MAX` = 256 MB yine yürürlüktedir); geçersiz değer rc=2 ile reddedilir. `Be.DurableOnFlush` ve diğer kalıcılık ayarlarına **dokunulmadı**. `write_gates.py` çıktısına `VDB_BENCH_WAL_MAX_BYTES=` satırı ve `write_gates_meta.json` içine `vdb_bench_wal_max_bytes` alanı eklendi. Yeni SHA256: `write_gates.lpr` `e3efbad56411f5a9541b11bb6c090fec89c66eb5d3ebfc58f559cc729c7d9911`; `write_gates.py` `e399e8081a8adb5a49d7a39d5a577235bd66db8bbb3cfe1c9012ae073c5223e3`. Eski SHA’larla yapılmış tarihsel koşular (Perf-2 vb.) korunur; bu fark raporda açıkça belirtilmiştir. Binary’ler yeniden derlendi: Win i386 `78b2f5433ff890fade35445f936aa7051419d925750c6eda58f423ea263b1378`; Win x64 `d2b30befbed6c56f37754fded1599eb29daa98f802a99cca7fa7a122a168020c`; WSL `c1b188293164a0738540c8a8bcab45792bc819afa1bc704dbf6cf56ec36485bf`.

Profil A: VDB `DurableOnFlush=1` ↔ SQLite `journal_mode=WAL` + `synchronous=FULL`; 30 tekrar + 5 warmup, alternating. Oran = VDB/SQLite (küçük iyi). `gate_3x` yalnız güvenlik kapısıdır; SKILL33 hedefleri (p50<=1.10, p95<=1.20, p99<=1.25) INSERT (C) ve DELETE (D) içindir. Hiçbir eşik/durability ayarı gevşetilmedi; otomatik tx bölme yoktur.

## A. WSL x86_64 5M tek tx — resmi Profil A (30+5 alternating)

- compiler: `FPC 3.2.2+dfsg-9ubuntu1 [2022/04/11] x86_64-linux`; platform: `Linux;python=3.10.12;sqlite=3.37.2;vdb=linux/x86_64`; DURABILITY=`vdb_durable=1;sqlite_wal_sync=FULL`; ERRORS=0; `VDB_BENCH_WAL_MAX_BYTES=0`; cnt/sum/chk tüm tekrarlarda eşleşti.

| İş yükü | N | VDB p50/p95/p99 us | SQLite p50/p95/p99 us | Oran p50/p95/p99 | gate_3x | cnt/sum/chk |
|---|---:|---:|---:|---|---|---|
| bulk_pkonly | 5000000 | 85519120/91034743/93955762 | 54177913/55654831/56903761 | 1.578/1.636/1.651 | PASS | YES (30/30) |

- VDB metrikleri (p50): `db_bytes`=174657536, `wal_bytes`=4096, `wal_bytes_written_p50`=175283996, `wal_frames_written_p50`=42586, `fsync_count_p50`=1, `fsync_us_p50`=98000, `dirty_pages_p50`=42586, `commit_count_p50`=1, `commit_us_p50`=3920000, `commit_wal_us_p50`=3131000, `await_us_p50`=98000, `checkpoint_count_p50`=0.
- SQLite metrikleri: `db_bytes`=63258624, `wal_bytes_p50`=63637552; iç sayaçlar stdlib sqlite3 tarafından açıklanmaz (-1/NA).
- Ham kanıt: `build/s33/perf/sira3_wsl_5m/out`.

- **Değerlendirme:** WSL 5M tek tx resmi Profil A koşusu tamamlandı ve veri eşleşti; oran p50/p95/p99 1.578/1.636/1.651 — SKILL33 INSERT hedefleri aşılıyor, `gate_3x` PASS. Kök neden: tek tx 42.586 kirli sayfa/175.3 MB WAL, tek fsync (~3.9 s commit), 9p/DrvFs G/Ç ve WSL’de SQLite’ın daha hızlı olması; üretim değişikliği yapılmadı; Design D uygulanmadı.


## B. Windows x64 5M tek tx — resmi Profil A (30+5 alternating)

- compiler: `FPC 3.2.2 [2026/02/20] x86_64`; platform: `Windows;python=3.14.0;sqlite=3.50.4;vdb=win64/x64`; DURABILITY=`vdb_durable=1;sqlite_wal_sync=FULL`; ERRORS=0; `VDB_BENCH_WAL_MAX_BYTES=0`; cnt/sum/chk tüm tekrarlarda eşleşti.

| İş yükü | N | VDB p50/p95/p99 us | SQLite p50/p95/p99 us | Oran p50/p95/p99 | gate_3x | cnt/sum/chk |
|---|---:|---:|---:|---|---|---|
| bulk_pkonly | 5000000 | 8322609/10147122/11493484 | 7281330/7701945/7723648 | 1.143/1.317/1.488 | PASS | YES (30/30) |

- VDB metrikleri (p50): `db_bytes`=174657536, `wal_bytes`=4096, `wal_bytes_written_p50`=175283996, `wal_frames_written_p50`=42586, `fsync_count_p50`=1, `fsync_us_p50`=9495, `dirty_pages_p50`=42586, `commit_count_p50`=1, `commit_us_p50`=335766, `commit_wal_us_p50`=216533, `await_us_p50`=9517, `checkpoint_count_p50`=0.
- SQLite metrikleri: `db_bytes`=63258624, `wal_bytes_p50`=63637552; iç sayaçlar stdlib sqlite3 tarafından açıklanmaz (-1/NA).
- Ham kanıt: `build/s33/perf/sira3_x64_5m/out`.

- **Değerlendirme:** Windows x64 5M tek tx resmi Profil A koşusu tamamlandı (p50 oran 1.143, gate_3x PASS). SKILL33 INSERT hedefleri p50<=1.10, p95<=1.20, p99<=1.25; karar tablodadır. Üretim değişikliği yapılmadı.


## C. 10M tek tx — WAL tampon tavanı kanıtı (probe, resmi 30+5 değil)

WSL ve x64’te 10M tek tx `bulk_pkonly` `VDB_BENCH_WAL_MAX_BYTES=0` ile 1 tekrar/0 warmup koşuldu; resmi 30+5 değildir. Beklenen davranış: `VDB_WAL_BUF_MAX` = 256 MB nedeniyle `AppendBuffer` içinde `ecLimit`: `WAL tampon siniri asildi (268437308 bayt > 268435456 bayt)` (commit’ten önce tüm çerçeveler bellekte; WAL’e bayt yazılmaz, önceki commit’ler durabil kalır).


### WSL x86_64 10M tek tx probe

Probe 1 tekrar / 0 warmup (`--reps 1 --warmup 0`), resmi 30+5 **değildir**; PASS sayılmaz.

- Kayıtlar: PROFILE=, PROFILE_MATCH=yes, REPS=1, VDB_BENCH_WAL_MAX_BYTES=0, ERRORS=2.
- SQLite tamamlandı: `p50_us`=110338289 (1 tekrar), cnt=10000000, sum=49999995000000, chk=16674797380704366099, db_bytes=130252800, wal_bytes=131024272.
- VDB hata satırı: `vdb bulk_pkonly N=10000000 rep=0: vdb exe hata rc=217: ... EVDbException: WAL tampon siniri asildi (268437308 bayt > 268435456 bayt)`
- Özet: `INCOMPLETE bulk_pkonly N=10000000 vdb=0/1 sqlite=1/1`
- Sonuç: **FAIL/INCOMPLETE (probe)**; 256 MB WAL tampon tavanı (`VDB_WAL_BUF_MAX`) `ecLimit` ile kontrollü red; veri kaybı/yarım commit yok (Recover commit kaydı olmayan kuyruğu uygulamaz; ayrıntı `change_E.md`).
- Ham kanıt: `build/s33/perf/sira3_wsl_10m_probe/out`.

### Windows x64 10M tek tx probe

Probe 1 tekrar / 0 warmup (`--reps 1 --warmup 0`), resmi 30+5 **değildir**; PASS sayılmaz.

- Kayıtlar: PROFILE=, PROFILE_MATCH=yes, REPS=1, VDB_BENCH_WAL_MAX_BYTES=0, ERRORS=2.
- SQLite tamamlandı: `p50_us`=16411889 (1 tekrar), cnt=10000000, sum=49999995000000, chk=16674797380704366099, db_bytes=130252800, wal_bytes=131024272.
- VDB hata satırı: `vdb bulk_pkonly N=10000000 rep=0: vdb exe hata rc=217: ... EVDbException: WAL tampon siniri asildi (268437308 bayt > 268435456 bayt)`
- Özet: `INCOMPLETE bulk_pkonly N=10000000 vdb=0/1 sqlite=1/1`
- Sonuç: **FAIL/INCOMPLETE (probe)**; 256 MB WAL tampon tavanı (`VDB_WAL_BUF_MAX`) `ecLimit` ile kontrollü red; veri kaybı/yarım commit yok (Recover commit kaydı olmayan kuyruğu uygulamaz; ayrıntı `change_E.md`).
- Ham kanıt: `build/s33/perf/sira3_x64_10m_probe/out`.

## D. Win i386 5M/10M — mevcut resmi kayıt (bu turda tekrar koşulmadı)

- Önceki resmi koşular (`SKILL31_PERFORMANCE_REPORT.md`): Win i386 `bulk_pkonly` 5M/10M tek tx ve 10M chunk1m Profil A 30/30 VDB `rc=217 EOutOfMemory`, FAIL/INCOMPLETE (SQLite 30/30 tamamlandı). `change_B.md` ek tanı: 2M default WAL boyu limiti (`68848332 > 67108864`, OOM değil); `WalMaxBytes=0` ile 2M/3M PASS (831.9/1117.8 MB tepe), 4M checkpoint `EOutOfMemory` (tepe 1525.3 MB); RSS eğimi ~281-283 B/satır. Bu turda Win i386’da 5M/10M yeniden koşulmadı; OOM nedeni WAL tamponu değil, FPending/heap/checkpoint büyük bloklarıdır (Design D bu OOM’u çözmez).


## E. Harness sanity (Win i386 binary, küçük N)

- `env_1_tiny_limit: rc=217 stderr=An unhandled exception occurred at $0046B222: | EVDbException: WAL boyu siniri asildi (12328 bayt > 1 bayt) |   $0046B222 |   $0046A782 |   $0045D08C |   $004C4187 |   $004C49AA |   $004ED7A0 |   $00670370 |   $00689207 |   $005074D7 |   $005057E5 |   $00502A03 |   $00401DC0 |   $00402AB3 |   $00403`
- `env_0_unlimited: rc=0 out=COUNT=1000;`
- `env_blank_default: rc=0 out=COUNT=1000;`
- `env_invalid: rc=2 stderr=gecersiz VDB_BENCH_WAL_MAX_BYTES: abc`
- Yorum: env değeri `WalMaxBytes`’e gerçekten uygulanıyor (`1` bayt limiti commit’i `ecLimit` ile reddetti), `0` sınırsız ve boş değer üretim varsayılanı (64 MB) ile PASS; geçersiz değer rc=2. Profil A `DurableOnFlush=1` değişmedi.


## F. Mimari sınır kararı, Design D ve SKILL33 §11

- **Design D uygulanmadı; gerekçe:** (1) `VDbPageEngine.DoCommit` çerçeveleri commit anında tek seferde `FWal.AppendFrame` ile ekler (satır 2069/2080/2099/2115), `FWalMaxBytes` denetimi 2127-2132, `FWal.Commit` 2138. Tx sırasında diske akıtma commit kaydı olmadan WAL kuyruğu bırakır; `Recover` commit’siz kuyruğu uygulamasa da `Truncate`/`SyncTail`/`FTailPos`/grup commit fsync geri kırpma ve eşzamanlı yazar etkileşimleri yeni bir protokol ve tam crash matrisi gerektirir; ölçümsüz mimari değişiklik SKILL33 kural 4/6/10’a aykırıdır. (2) Design D 32-bit OOM’u çözmez (FPending 4 KB/sayfa + heap/bloom + checkpoint büyük blokları; 4M OOM checkpoint’te). (3) 10M tek tx sınırı 256 MB bellek tampon tavanıdır (`VDbPageWal.pas:61`); tavanı büyütmek RAM’i doğrusal artırır ve sınırı ölçümsüz ötelemek olur.

- **Kanıtlanan sınırlar:** 32-bit Win i386 için pratik üst sınır `WalMaxBytes=0` ile 3M PASS / 4M checkpoint OOM (~281-283 B/satır); varsayılan 64 MB WAL boyu limitiyle 2M tek tx limit aşımı. 64-bit WSL x86_64 için 5M tek tx PASS (tepe ~2.02 GB, post 1.48 GB, WAL 175.3 MB); 10M tek tx 256 MB WAL tampon tavanında `ecLimit` (veri kaybı yok, kontrollü ret). 10M chunk1m (ayrı tx’ler) WSL’de PASS (önceki kayıt); 10M tek tx resmi 30+5 koşusu limit nedeniyle tamamlanamaz.

- **SKILL33 §11 değerlendirmesi:** 32-bit bellek sınırları ölçüldü; 64-bit bellek tüketimi için kanıtlı mimari sınır belgelendi (5M PASS ~296 B/satır, 10M 256 MB WAL tampon tavanı); WAL büyük transaction davranışı doğrulandı (limit öncesi PASS, sınırda `ecLimit`, commit’siz kuyruk recovery’de uygulanmaz; `change_E.md`). Design D uygulanmadı ve tam E3 crash matrisi bu turda genişletilmedi.

- **Süreç notu:** Win i386 ve Win x64 benchmark binary derlemeleri yanlışlıkla paralel başlatıldı (kural “paralel derleme/benchmark yok”); ikisi de kısa sürede tamamlandı, benchmark’lar sıralı koşturuldu. Bu ihlal dürüstçe kaydedilir.


**Genel karar:** Final karar değişmez: **CONDITIONALLY READY**. 5M tek tx WSL ve Win x64 resmi Profil A ölçümü bu ekle kapanır (İPUCU: WSL x64 oranları INSERT hedeflerini aşıyor; Win x64 sonucu tabloda); 10M tek tx WAL tampon tavanından `ecLimit` ile FAIL/INCOMPLETE’dir (probe; resmi 30+5 değil) ve PASS sayılmaz; Win i386 5M/10M OOM resmi kaydı korunur; Design D uygulanmadı ve `OPEN_ISSUES.md`’de açık kalır. `notrun_register.csv` `bench_10m` satırı güncellenmiştir.

---

# SKILL33 — Sıra 4: Win x64 autocommit_insert 100K Profil A Ölçümü (2027-01-01)

> Önceki SKILL31/SKILL32/SKILL33-G/H/H-x64/Perf-2/Sıra 3 kayıtları tarihsel olarak korunmuştur. Bu ek, H, H-x64 ve Perf-2 eklerinde "Windows x64 `autocommit_insert` 100K NOT-RUN" olarak açık kalan kalemi kapatır.

Kod durumu: HEAD `763953f1c98ad14b227fb1be52b2bc7f94c6237e` (`763953f`); üretim kodu bu turda değiştirilmedi; çalışma ağacında yalnız kullanıcı `VDbExecutor.pas` CRLF değişikliği var (dokunulmadı, stage edilmedi). Benchmark kaynakları Sıra 3 sürümüyle aynı: `write_gates.py` SHA256 `e399e8081a8adb5a49d7a39d5a577235bd66db8bbb3cfe1c9012ae073c5223e3`, `write_gates.lpr` SHA256 `e3efbad56411f5a9541b11bb6c090fec89c66eb5d3ebfc58f559cc729c7d9911`. `write_gates.exe` (win64/x64) yeniden derlendi; SHA256 `d2b30befbed6c56f37754fded1599eb29daa98f802a99cca7fa7a122a168020c` (Sıra 3 x64 binary SHA256 ile aynı; derleme tekrarlanabilir). `VDB_BENCH_WAL_MAX_BYTES` ayarlanmadı (üretim varsayılanı 64 MB). Profil A: VDB `DurableOnFlush=1` ↔ SQLite `journal_mode=WAL` + `synchronous=FULL`; 30 tekrar + 5 warmup, alternating. Oran = VDB/SQLite (küçük iyi). Hiçbir eşik/test/durability gevşetilmedi.

## Windows x64 (Win64/x64) `autocommit_insert` 100K — resmi Profil A 30+5 alternating

- compiler: `FPC 3.2.2 [2026/02/20] x86_64`; platform: `Windows;python=3.14.0;sqlite=3.50.4;vdb=win64/x64`; ERRORS=0; cnt/sum/chk eşleşmesi YES (30/30).

| İş yükü | N | VDB p50/p95/p99 us | SQLite p50/p95/p99 us | Oran p50/p95/p99 | gate_3x | cnt/sum/chk |
|---|---:|---:|---:|---|---|---|
| autocommit_insert | 100000 | 60349457/63930007/65788133 | 50211137/55865257/193036287 | 1.202/1.144/0.341 | PASS | YES (30/30) |

- VDB: min 58072215 / max 65788133 us; rows/s p50 1657.0; db_bytes 4796416; wal_bytes 4096; `wal_bytes_written_p50` 418353980; `wal_frames_written_p50` 101155; `fsync_count_p50` 100000; `fsync_us_p50` 44946172; `commit_count_p50` 100000; `commit_us_p50` 4233722; `commit_wal_us_p50` 3330565; `await_us_p50` 45838980; `checkpoint_count_p50` 24.
- SQLite: min 47808269 / max 193036287 us; rows/s p50 1991.6; db_bytes 2347008; wal_bytes 4128272; iç metrikler NA(-1). SQLite p99 (193036287 us) p95'in (55865257 us) üzerinde belirgin bir aykırı değer içeriyor (max 193036287 us); VDB p99 sabit. Oran p99 bu nedenle 0.341 görünüyor.
- cnt=100000, sum=4999950000, checksum=5772200516085585595, probe=`50000|99999|1`; VDB ve SQLite 30/30 aynı. `write_gates.out`: PROFILE=A, PROFILE_MATCH=yes, DURABILITY=`vdb_durable=1;sqlite_wal_sync=FULL`, REPS=30, WARMUP=5, REPS_MIN_OK=yes, ORDER=alternating, `VDB_BENCH_WAL_MAX_BYTES=` (boş = varsayılan), TAG=sira4_x64_auto100k.
- **Değerlendirme:** Win x64 `autocommit_insert` 100K artık resmi 30+5 alternating Profil A ile **ÖLÇÜLÜ**; `gate_3x` PASS ve veri eşleşmesi YES (30/30). Oran p50 1.202, p95 1.144, p99 0.341. SKILL33 explicit oran hedefleri (p50<=1.10, p95<=1.20, p99<=1.25) INSERT (C) ve DELETE (D) için tanımlıdır; bu INSERT hücresinde p50 (1.202) ve p95 (1.144) hedef sınırları içinde değildir (p99 SQLite aykırı değeri nedeniyle 0.341). 100000 ayrı autocommit fsync vardır; VDB fsync medyanı 44.95 s/100K, commit 4.23 s, await 45.84 s. p50/p95 hedef üstü olarak kaydedilir; üretim değişikliği bu turda yapılmadı. NOT-RUN kalemi kapanmıştır, hedef PASS iddiası yoktur.

## Kalan açıklar
- Win x64 `autocommit_insert` 100K NOT-RUN satırı bu ek ile kapanmıştır (tarihsel kayıt korunur).
- Hâlâ açık: WSL §1 matrisi T=10000 uzun hücreleri; 10M tek tx resmi 30+5 (WAL tampon tavanı 256 MB → ecLimit; Sıra 3 probe kanıtı); Win/WSL/x64 DELETE bazı hücreleri ve WSL 1M PK-only/chunk1m oran hedefi üstü; provenance açıkları; `VerifyEx`/H3 oracle kapsamı; büyük transaction Design D uygulanmadı; build warning'leri.

**Genel karar:** Final karar değişmez: **CONDITIONALLY READY**. NOT-RUN PASS sayılmaz.

---

# SKILL33 — Sıra 5: Provenance Sertleştirmesi ve WSL W=4/T=10000 (2027-01-01)

> Önceki SKILL31/SKILL32/SKILL33-G/H/H-x64/Perf-2/Sıra 3/Sıra 4 kayıtları tarihsel olarak korunmuştur. Bu ek iki kalemi kapatır: benchmark provenance açıklarının bir kısmı (meta v2 alanları) ve WSL §1 matrisindeki W=4/T=10000 hücresi.

Kod durumu: HEAD `295a72b5eb9984eb9a603f11f33c0a10955fb350` (`295a72b`); üretim kodu bu turda değiştirilmedi; çalışma ağacında yalnız kullanıcı `VDbExecutor.pas` CRLF değişikliği var (dokunulmadı, stage edilmedi). Bu turda değiştirilen tek kaynak `tests/bench_scale/write_gates.py` (benchmark harness, üretim kodu değil): yeni SHA256 `5f32cdfd1e6eabf2e2b50d4998970881329eca2446d75498977772a8c91a67b0` (önceki `e399e8081a8adb5a49d7a39d5a577235bd66db8bbb3cfe1c9012ae073c5223e3`); `write_gates.lpr` değişmedi (`e3efbad56411f5a9541b11bb6c090fec89c66eb5d3ebfc58f559cc729c7d9911`). Hiçbir eşik/test/durability gevşetilmedi.

## A. Benchmark provenance sertleştirmesi (write_gates.py, meta schema v2)

- `write_gates.out` artık `GIT_DIRTY=yes|no|unknown`, `VDB_EXE_SHA256=<binary sha256>` ve `META_SCHEMA=2` satırlarını yazar.

- `write_gates_meta.json` artık `schema_version: 2`, `git_dirty`, `git_status_porcelain` (tam `git status --porcelain` listesi), `reps`, `warmup`, `tag`, `workloads`, `sizes_override`, `vdb_exe`, `vdb_exe_sha256`, `errors`, `error_count` alanlarını içerir. Önceki meta dosyaları bu alanları içermez (tarihsel kayıt korunur, geriye dönük değiştirilmedi).

- Sanity koşusu (`build/s33/perf/run_sira5_provenance_sanity.py`, `bulk_pkonly` N=1000, 1 tekrar, 0 warmup, Win x64 binary SHA256 `d2b30befbed6c56f37754fded1599eb29daa98f802a99cca7fa7a122a168020c`): RC=0, ERRORS=0, meta `schema_version=2`, `git_dirty=yes` (çalışma ağacında `VDbExecutor.pas` ve `write_gates.py` değişiklikleri vardı, açıkça raporlanır), `git_status_porcelain` listesi dolu, `head=295a72b...`, `vdb_exe_sha256` binary SHA ile eşleşti, `errors=[]`; VDB 2623 us, SQLite 1494 us; cnt/sum/chk eşleşti. Ham çıktı `build/s33/perf/sira5_provenance_sanity/out/`.

- Not: `write_gates.py` CLI argümanlarında `--compiler` gibi boşluk içeren değerler Windows cmd kabuğunda bozulabilir; runner script dosyasından (Python `subprocess`) çağrılmalıdır.

- Kapanan/azalan provenance açıkları: binary SHA, dirty bayrağı, git durumu, hata listesi, tekrar/warmup/tag/workload bilgisi artık her yeni koşunun meta dosyasında açıkça yer alır. Eski ham dosyaların (D/C uyuşmazlıkları, yanlış WSL FPC etiketi) geçmiş kayıtları geriye dönük düzeltilmedi.

## B. WSL §1 matrisi W=4/T=10000 (s31_group_commit, Linux x86_64)

- Derleme: `build/s33/wsl_build.sh`; WSL FPC 3.2.2, `s31_group_commit` + `s32_wal_tx_limit`, 145,513 satır, 63.7 s, 404 warning, 0 error; binary `build/s33/wsl/bin/s31_group_commit`.

- Koşu: `s31_group_commit work 4 10000` (4 yazar × 10,000 tx = 40,000 tx), WSL2 Linux x86_64, çalışma dizini `/mnt/d` (9p/DrvFs); ham log `build/s33/perf/sira5_wsl_w4_t10000/work/run.log`.

- Sonuç: **SONUC: 23 PASS, 0 FAIL**, RC=0; `RESULT writers=4 tx_per_writer=10000 total_tx=40000 ok=40000 failed=0 retries=0 dup_rejected=4 dup_false_success=0 elapsed_ms=692817 throughput_tx_per_s=57.7`.

- Doğrulama: `gc_tx_ok ok=40000/40000 failed=0`, `gc_dup_all_rejected 4/4`, `gc_false_success_zero false=0`; reopen `VerifyEx` (`sayfa=357 serbest=0 heap=356 tasma=0 trunk=0 anahtar=40001 lsn=40003 olu=0`), COUNT 40000/40000, SUM(w)=60000/60000, SUM/SEQ toplamları 200020000/200020000, id toplamı 100200020000/100200020000, min/max id ve seq, ikincil indeks w-group count+sumseq, PK/UNIQUE ihlal reddi (`UNIQUE ihlali: ux_gc_wseq`, satır eklenmedi), checkpoint+reopen `VerifyEx` ve oracle (`cnt=40000 sumw=60000 sumseq=200020000 sumid=100200020000`) PASS.

- WSL §1 matrisi durumu: W=4/T=10000 hücresi artık **PASS** (ölçüldü, 23/23 doğrulama). Kalan T=10000 hücreleri (W=8/16/32) bu turda koşulmadı -> NOT-RUN; PASS sayılmaz. Kalan hücreler çok uzun sürebilir (W=4 tek başına ~11.5 dk ölçüm penceresi).


**Genel karar:** Final karar değişmez: **CONDITIONALLY READY**. Bu ek iki kalemi kapatır/günceller: provenance meta v2 alanları ve WSL W=4/T=10000 PASS. Hâlâ açık: WSL W=8/16/32 T=10000 hücreleri (NOT-RUN), 10M tek tx resmi 30+5 (256 MB tampon tavanı, FAIL/INCOMPLETE), Win i386 5M/10M OOM, DELETE/PK-only bazı oran hedefleri, `VerifyEx`/H3 oracle kapsamı, Design D uygulanmadı, build warning’leri, eski ham dosya provenance uyuşmazlıkları.

---

# SKILL33 — Sıra 6: WSL W=8/T=10000 Group Commit Ölçümü (2027-01-01)

> Önceki SKILL31/SKILL32/SKILL33-G/H/H-x64/Perf-2/Sıra 3-5 kayıtları tarihsel olarak korunmuştur. Bu ek WSL §1 matrisinin W=8/T=10000 hücresinin taze ölçümünü ekler.

Kod durumu: HEAD `bad2be601a3ed900df09f7fc0f3b9b217b089bd0` (`bad2be6`); üretim kodu bu turda değiştirilmedi; çalışma ağacında yalnız kullanıcı `VDbExecutor.pas` CRLF değişikliği var (dokunulmadı, stage edilmedi). Test kaynağı `tests/s31_group_commit/s31_group_commit.lpr` SHA256 `3e6cd37923b29c8c67c604c25e30c734dd7bc679a5690d49acd0d3a19e94cc3d` (değişmedi); WSL binary `build/s33/wsl/bin/s31_group_commit` SHA256 `21d6663c768ec193f1dec336a0d2555567a7915a54f5dabe2739601a810a1828` (FPC 3.2.2, taze derleme). Çalışma dizini `/mnt/d` (9p/DrvFs).

## A. WSL x86_64 W=8/T=10000 (`s31_group_commit work 8 10000`)

- Komut: `s31_group_commit work 8 10000` (8 yazar × 10.000 tx = 80.000 tx), WSL2 Linux x86_64. Ham log: `build/s33/perf/sira6_wsl_w8_t10000/run.log`.

- **SONUÇ: FAIL** — `SONUC: 14 PASS, 9 FAIL`, `RC=1`. `RESULT writers=8 tx_per_writer=10000 total_tx=80000 ok=79956 failed=44 retries=22000 dup_rejected=8 dup_false_success=0 elapsed_ms=1984272 throughput_tx_per_s=40.3`.

- Hata (yazar w=6, 44 başarısız tx): `EVdbPageStore: sayfa 712 okunamadi (konum 2916352, dosya boyu 2916352, mantiksal sayfa 713, kilit paylasimli=0 tam=1, deneme 1): eksik okuma: 0/4096 bayt`. Yani eşzamanlı yazıcılar dosyayı büyütürken mantıksal sayfa 713 dosya sonunun ötesinde okunmaya çalışıldı; tx kontrollü hata ile geri döndü (0 bayt kısa okuma).

- Veri sonuçları: `gc_reopen_verify` ve `gc_checkpoint_reopen_verify` PASS (sayfa=712, serbest=0, heap=711, anahtar=79957, lsn=79959, olu=0) ancak mantıksal oracle **FAIL**: `gc_reopen_count` 79956/80000, `gc_reopen_sum_w` 279736/280000, `gc_reopen_sum_seq` 399600946/400040000, `gc_reopen_sum_id` 360091600946/360400040000, ikincil indeks w=6 cnt=9956/10000, `gc_reopen_secondary_index` FAIL, `gc_constraint_no_row_added` FAIL (79956/80000), `gc_checkpoint_oracle` FAIL. `gc_tx_ok` (79956/80000) ve `gc_tx_fail_zero` (failed=44) FAIL. `gc_false_success_zero` PASS (false=0): başarısız 44 tx yanlışlıkla başarılı sayılmadı ve veriye yansımadı; kayıp yalnız başarısız txlere aittir. `gc_all_open`, `gc_dup_all_rejected` (8/8), `gc_dup_not_overwrite`, `gc_reopen_min/max_id`, `gc_reopen_min/max_seq`, `gc_reopen_pk_sample`, `gc_pk_constraint_reject`, `gc_unique_constraint_reject`, `gc_wal_and_duration` PASS.

- Yorum: 44 tx kontrollü `EVdbPageStore` hatasıyla reddedildi; atomiklik/yanlış-başarı açısından veri bozulması veya hayalet satır yok, ancak W=8 eşzamanlı group-commit yükünde sayfa okuma/yeniden büyütme yarışı tx başarısızlığına yol açıyor (liveness/availability hatası). `VerifyEx` tek başına bu mantıksal eksikliği yakalamadı; oracle kontrolleri yakaladı. Kök neden bu turda giderilmedi, üretim kodu değiştirilmedi.

- Tarihsel karşılaştırma: eski final6 binary (`build/s32/gcwsl_final6/bin/s31_group_commit`, SHA256 `0e28c3ab...`) ile post-fix W=8/T=10000 PASS kaydı vardır (`SKILL31_TEST_MATRIX.md` §4; `build/s31/s9/wsl/w8_fixed.log`). Aynı test kaynağı (SHA `3e6cd379...`) ile taze HEAD kodu + taze binary (`21d6663c...`) bu hücrede FAIL verdi; bu bir regresyon sinyalidir ve ayrı kök-neden çalışması gerektirir. PASS sayılmaz.

## B. WSL §1 matrisi güncel durum

| Hücre | Durum | Kanıt |
|---|---|---|
| W=4/T=10000 | PASS (önceki Sıra 5) | 23 PASS/0 FAIL, 40.000 tx, `build/s33/perf/sira5_wsl_w4_t10000/work/run.log` |
| W=8/T=10000 | **FAIL** (bu ek) | 14 PASS/9 FAIL, failed=44, `eksik okuma: 0/4096 bayt`, `build/s33/perf/sira6_wsl_w8_t10000/run.log` |
| W=16/T=10000, W=32/T=10000 | NOT-RUN | koşulmadı |

**Genel karar:** Final karar değişmez: **CONDITIONALLY READY**. Bu ek W=8/T=10000 hücresini PASS olarak kapatmaz; taze kodda **FAIL** kaydı ve kök neden açığı eklenir. Açık kalanlar: W=8/T=10000 sayfa-okuma/eşzamanlı-büyütme yarışı (44 kontrollü tx hatası, veri kaybı/yanlış başarı yok; kök neden açık), W=16/32 T=10000 hücreleri (NOT-RUN), 10M tek tx resmi 30+5 (256 MB tampon tavanı, FAIL/INCOMPLETE), Win i386 5M/10M OOM, DELETE/PK-only bazı oran hedefleri, `VerifyEx`/H3 oracle kapsamı, Design D uygulanmadı, build warning’leri, provenance açıkları.

---

# SKILL33 — Sıra 7: WSL W=8/T=10000 TrimToLogical Gen Düzeltmesi ve Yeniden Ölçüm (2027-01-01)

> Önceki SKILL31/SKILL32/SKILL33-G/H/H-x64/Perf-2/Sıra 3-6 kayıtları tarihsel olarak korunmuştur. Bu ek Sıra 6'da FAIL veren WSL §1 W=8/T=10000 hücresinin kök nedenini, üretim kodundaki minimal düzeltmeyi ve taze binary ile yeniden ölçüm sonucunu ekler.

Kod durumu: önceki HEAD `5232b6ef94aa02aeb8f07426f8067d2eb237c870` (`5232b6e`); bu turda üretim kodu olarak YALNIZ `VDbPageStore.pas` değiştirildi (`TVDbPageStore.TrimToLogical` içinde `BumpGen` eklendi; dosya SHA256 `581ec1598533eb961db8b583521509bac4a60eeff9e1fffed3d08226c5562225`). Çalışma ağacındaki kullanıcı `VDbExecutor.pas` CRLF değişikliğine dokunulmadı, stage edilmedi. Test kaynağı `tests/s31_group_commit/s31_group_commit.lpr` SHA256 `3e6cd37923b29c8c67c604c25e30c734dd7bc679a5690d49acd0d3a19e94cc3d` (değişmedi); WSL binary `build/s33/wsl/bin/s31_group_commit` SHA256 `bd53a2015b7eceddea14ddb45fb2e707f1b95f2b118904feaf356172a697e16a` (FPC 3.2.2, taze derleme; `s32_wal_tx_limit` SHA256 `bd07d97bc1f0d91c33ec8a08a83e3333f21c5c24b5493ea3bba0042528810b70`). Çalışma dizini `/mnt/d` (9p/DrvFs).

## A. Kök neden (Sıra 6 FAIL: `eksik okuma: 0/4096 bayt`)

- Bir yazar oturumu kapanırken (`TVdbPageEngine.Close` → `Checkpoint(True)` → `TVDBPageStore.Close` → `Flush(True)` → `TrimToLogical`) dosya mantıksal sayfa sayısına kırpılıyordu; `TrimToLogical` dosyayı küçültüyor (`FStream.Size := want; FPhysSize := want`) ancak `.gen` nesil sayacını (`BumpGen`) artırmıyordu. Store.Close da `ReleaseWrite` çağırmadan `FWriteDepth := 0` yaptığı için gen hiç artmıyordu.

- Başka bir açık oturumun `FSigGen`i değişmediğinden `RefreshIfStaleForce` hızlı yolu (`g = FSigGen` ise çık) tazelemeyi atlıyor, oturumun önbellekteki eski (prealloc) `FPhysSize` değeri (ör. 768 sayfa) kalıyordu. Bu oturum yeni sayfa ayırdığında `ExtendFile` → `GrowTo(RequiredFileSize(FPageCount+1))` `if Required <= FPhysSize then Exit` kısayoluna düşüyor, dosya büyütülmüyor ama `FPageCount` artıyordu. Sonuç: meta 713 sayfa derken dosya 712 sayfaydı; sayfa 712 okununca EOF `eksik okuma: 0/4096 bayt`. Hata anında tam kilit oturumda olduğundan `ReadBytesAt` retry yapmadı; `TWriterThread.IsTransient` bu hatayı geçici saymadığından 44 tx reddedildi.

- Düzeltmenin kapsamı: küçültme de yazar değişikliğidir; `TrimToLogical` dosyayı gerçekten kısalttıktan sonra `BumpGen` çağırır. `TrimToLogical` yalnız `Store.Close` içinde yazma rezervasyonu/tam kilit altında çağrılır. Böylece diğer oturumlar gen artışını görür, `RefreshIfStaleForce`/`RefreshUnderExclusive` ile `FPhysSize`i `FStream.Size`den yeniler ve `GrowTo` doğru fiziksel boyutla çalışır. WAL/fsync/checkpoint/transaction garantileri zayıflatılmadı; otomatik tx bölme veya hata yutma eklenmedi.

## B. WSL x86_64 W=8/T=10000 yeniden ölçüm (`s31_group_commit work 8 10000`)

- Komut: `s31_group_commit work 8 10000` (8 yazar × 10.000 tx = 80.000 tx), WSL2 Linux x86_64, taze binary `bd53a201...`. Ham log: `build/s33/perf/sira7_wsl_w8_t10000/run.log`.

- **SONUÇ: PASS** — `SONUC: 23 PASS, 0 FAIL`, `RC=0`. `RESULT writers=8 tx_per_writer=10000 total_tx=80000 ok=80000 failed=0 retries=0 dup_rejected=8 dup_false_success=0 elapsed_ms=1755401 throughput_tx_per_s=45.6`. Ölçüm: 1.755,401 sn (~29,3 dk), ~45,6 tx/s.

- Tüm kontroller PASS: `gc_all_open`, `gc_tx_ok` 80000/80000, `gc_tx_fail_zero` failed=0, `gc_dup_all_rejected` 8/8, `gc_false_success_zero` false=0, `gc_wal_and_duration`, `gc_reopen_verify` (sayfa=713 serbest=0 heap=712 tasma=0 trunk=0 anahtar=80001 lsn=80003 olu=0), `gc_reopen_count` 80000/80000, `gc_reopen_sum_w` 280000/280000, `gc_reopen_sum_seq` 400040000/400040000, `gc_dup_not_overwrite`, `gc_reopen_min_id`/`max_id`/`sum_id` (1000001/8010000/360400040000), `gc_reopen_min_seq`/`max_seq` (1/10000), `gc_reopen_secondary_index` (w-group count+sumseq), `gc_reopen_pk_sample`, `gc_pk_constraint_reject`, `gc_unique_constraint_reject` (UNIQUE ihlali: ux_gc_wseq), `gc_constraint_no_row_added` cnt=80000/80000, `gc_checkpoint_reopen_verify` (sayfa=713 heap=712 anahtar=80001 lsn=80003), `gc_checkpoint_oracle` (cnt=80000 sumw=280000 sumseq=400040000 sumid=360400040000).

- Hızlı doğrulama (aynı taze binary): `s31_group_commit work 8 1000` → `SONUC: 23 PASS, 0 FAIL`, `RC=0`, `ok=8000/8000 failed=0 retries=0 dup_false_success=0 elapsed_ms=138147 throughput_tx_per_s=57.9`, `gc_reopen_verify` sayfa=72 heap=71 anahtar=8001; ham log `build/s33/perf/sira7_wsl_w8_t1000/run.log`.

- Sıra 6 karşılaştırması: aynı test kaynağıyla (`3e6cd379...`) eski binary `21d6663c...` W=8/T=10000 FAIL (14 PASS/9 FAIL, `ok=79956 failed=44 retries=22000`, `elapsed_ms=1984272`, ~40,3 tx/s) idi; düzeltilmiş binary `bd53a201...` ile aynı hücre PASS. Hata yok, retry yok, oracle kaybı yok.

## C. WSL §1 matrisi güncel durum

| Hücre | Durum | Kanıt |
|---|---|---|
| W=4/T=10000 | PASS (Sıra 5) | 23 PASS/0 FAIL, 40.000 tx, `build/s33/perf/sira5_wsl_w4_t10000/work/run.log` |
| W=8/T=1000 hızlı | PASS (Sıra 7) | 23 PASS/0 FAIL, 8.000 tx, retries=0, `build/s33/perf/sira7_wsl_w8_t1000/run.log` |
| W=8/T=10000 | **PASS** (Sıra 7, bu ek; Sıra 6 FAIL düzeltildi) | 23 PASS/0 FAIL, 80.000 tx, failed=0, retries=0, `build/s33/perf/sira7_wsl_w8_t10000/run.log` |
| W=16/T=10000, W=32/T=10000 | NOT-RUN | koşulmadı |

**Genel karar:** Final karar değişmez: **CONDITIONALLY READY**. Bu ek W=8/T=10000 hücresini PASS olarak kapatır ve Sıra 6 FAIL kök nedenini giderir. Açık kalanlar: W=16/32 T=10000 hücreleri (NOT-RUN; W=32/T=1000 geçmişte timeout FAIL), 10M tek tx resmi 30+5 (256 MB tampon tavanı, FAIL/INCOMPLETE, probe kanıtlı), Win i386 5M/10M OOM, DELETE/PK-only bazı oran hedefleri, `VerifyEx`/H3 oracle kapsamı, Design D uygulanmadı, build warning’leri, eski ham dosya provenance uyuşmazlıkları.

---

# SKILL33 — Sıra 8: WSL W=16/T=10000 Group Commit Ölçümü (2027-01-01)

> Önceki SKILL31/SKILL32/SKILL33-G/H/H-x64/Perf-2/Sıra 3-7 kayıtları tarihsel olarak korunmuştur. Bu ek WSL §1 matrisinin W=16/T=10000 hücresinin ölçümünü ekler.

Kod durumu: HEAD `e62eca6` (Sıra 7 `TrimToLogical` BumpGen düzeltmesi); bu turda üretim kodu değiştirilmedi. `VDbExecutor.pas` kullanıcı değişikliği dokunulmadı/stage edilmedi. Test kaynağı `tests/s31_group_commit/s31_group_commit.lpr` SHA256 `3e6cd37923b29c8c67c604c25e30c734dd7bc679a5690d49acd0d3a19e94cc3d`; WSL binary `build/s33/wsl/bin/s31_group_commit` SHA256 `bd53a2015b7eceddea14ddb45fb2e707f1b95f2b118904feaf356172a697e16a` (Sıra 7 taze derlemesi; bu turda yeniden derlenmedi). Çalışma dizini `/mnt/d` (9p/DrvFs).

## A. WSL x86_64 W=16/T=10000 (`s31_group_commit work 16 10000`)

- Hızlı doğrulama: `s31_group_commit work 16 1000` → 23 PASS/0 FAIL, RC=0, `ok=16000 failed=0 retries=0 dup_false_success=0 elapsed_ms=382252 throughput_tx_per_s=41.9`, `gc_reopen_verify` sayfa=143 heap=142 anahtar=16001; ham log `build/s33/perf/sira8_wsl_w16_t1000/run.log`.

- Resmi hücre: `s31_group_commit work 16 10000` (16 yazar × 10.000 tx = 160.000 tx), `timeout 7200`. Ham log: `build/s33/perf/sira8_wsl_w16_t10000/run.log`.

- **SONUÇ: PASS** — `SONUC: 23 PASS, 0 FAIL`, `RC=0`. `RESULT writers=16 tx_per_writer=10000 total_tx=160000 ok=160000 failed=0 retries=0 dup_rejected=16 dup_false_success=0 elapsed_ms=5193639 throughput_tx_per_s=30.8`. Ölçüm: 5.193,639 sn (~86,6 dk), ~30,8 tx/s.

- Tüm kontroller PASS: `gc_all_open`, `gc_tx_ok` 160000/160000, `gc_tx_fail_zero` failed=0, `gc_dup_all_rejected` 16/16, `gc_false_success_zero` false=0, `gc_wal_and_duration`, `gc_reopen_verify` (sayfa=1424 serbest=0 heap=1423 tasma=0 trunk=0 anahtar=160001 lsn=160003 olu=0), `gc_reopen_count` 160000/160000, `gc_reopen_sum_w` 1200000/1200000, `gc_reopen_sum_seq` 800080000/800080000, `gc_dup_not_overwrite`, `gc_reopen_min_id`/`max_id`/`sum_id` (1000001/16010000/1360800080000), `gc_reopen_min_seq`/`max_seq` (1/10000), `gc_reopen_secondary_index` (w-group count+sumseq), `gc_reopen_pk_sample`, `gc_pk_constraint_reject`, `gc_unique_constraint_reject` (UNIQUE ihlali: ux_gc_wseq), `gc_constraint_no_row_added` cnt=160000/160000, `gc_checkpoint_reopen_verify` (sayfa=1424 heap=1423 anahtar=160001 lsn=160003), `gc_checkpoint_oracle` (cnt=160000 sumw=1200000 sumseq=800080000 sumid=1360800080000).

## B. WSL §1 matrisi güncel durum

| Hücre | Durum | Kanıt |
|---|---|---|
| W=4/T=10000 | PASS (Sıra 5) | 23 PASS/0 FAIL, 40.000 tx, `build/s33/perf/sira5_wsl_w4_t10000/work/run.log` |
| W=8/T=10000 | PASS (Sıra 7) | 23 PASS/0 FAIL, 80.000 tx, failed=0, retries=0, ~45,6 tx/s, `build/s33/perf/sira7_wsl_w8_t10000/run.log` |
| W=16/T=10000 | **PASS** (Sıra 8, bu ek) | 23 PASS/0 FAIL, 160.000 tx, failed=0, retries=0, ~30,8 tx/s, `build/s33/perf/sira8_wsl_w16_t10000/run.log` |
| W=32/T=10000 | NOT-RUN | koşulmadı (W=32/T=1000 geçmişte timeout FAIL) |

**Genel karar:** Final karar değişmez: **CONDITIONALLY READY**. Açık kalanlar: W=32/T=10000 (NOT-RUN; W=32/T=1000 geçmişte timeout FAIL), 10M tek tx resmi 30+5 (256 MB tampon tavanı, FAIL/INCOMPLETE, probe kanıtlı), Win i386 5M/10M OOM, DELETE/PK-only bazı oran hedefleri, `VerifyEx`/H3 oracle kapsamı, Design D uygulanmadı, build warning’leri, eski ham dosya provenance uyuşmazlıkları.

---

# SKILL33 — Sıra 9: WSL W=32/T=10000 Group Commit Ölçümü (2027-01-02)

> Önceki SKILL31/SKILL32/SKILL33-G/H/H-x64/Perf-2/Sıra 3-8 kayıtları tarihsel olarak korunmuştur. Bu ek WSL §1 matrisinin son hücresi olan W=32/T=10000 ölçümünü ekler.

Kod durumu: HEAD `b4f4b6b`; bu turda üretim kodu değiştirilmedi (`VDbPageStore.pas` Sıra 7 `TrimToLogical` BumpGen düzeltmesi `e62eca6`'da). `VDbExecutor.pas` kullanıcı değişikliği dokunulmadı/stage edilmedi. Test kaynağı `tests/s31_group_commit/s31_group_commit.lpr` SHA256 `3e6cd37923b29c8c67c604c25e30c734dd7bc679a5690d49acd0d3a19e94cc3d`; WSL binary `build/s33/wsl/bin/s31_group_commit` SHA256 `bd53a2015b7eceddea14ddb45fb2e707f1b95f2b118904feaf356172a697e16a` (Sıra 7 taze derlemesi; bu turda yeniden derlenmedi). Çalışma dizini `/mnt/d` (9p/DrvFs).

## A. WSL x86_64 W=32/T=1000 hızlı doğrulama (`s31_group_commit work 32 1000`)

- **SONUÇ: PASS** — 23 PASS/0 FAIL, RC=0, `ok=32000 failed=0 retries=0 dup_rejected=32 dup_false_success=0 elapsed_ms=984414 throughput_tx_per_s=32.5`; `gc_reopen_verify` sayfa=284 heap=283 anahtar=32001; ham log `build/s33/perf/sira9_wsl_w32_t1000/run.log`. Tarihsel final6 W=32/T=1000 timeout FAIL (rc=124, 2400 s) taze kodda tekrarlanmadı: 984 s (~16,4 dk) içinde tamamlandı.

## B. WSL x86_64 W=32/T=10000 (`s31_group_commit work 32 10000`)

- İlk deneme (`build/s33/perf/sira9_wsl_w32_t10000/`) ~67. dakikada WSL VM'nin kapanmasıyla kesildi (uptime 0, `run.log` 0 bayt, çıktı tamponlanmış); bu test FAIL'i değil ortam kesintisidir, PASS/FAIL sayılmaz ve minimize edilmiş kanıt olarak korunur.

- Yeniden koşu (`build/s33/perf/sira9b_wsl_w32_t10000/`): `setsid`/`nohup` + `stdbuf -oL`, `timeout 14400`, 32 yazar × 10.000 tx = 320.000 tx. Ham log: `build/s33/perf/sira9b_wsl_w32_t10000/run.log`.

- **SONUÇ: PASS** — `SONUC: 23 PASS, 0 FAIL`, `RC=0`. `RESULT writers=32 tx_per_writer=10000 total_tx=320000 ok=320000 failed=0 retries=0 dup_rejected=32 dup_false_success=0 elapsed_ms=5551864 throughput_tx_per_s=57.6`. Ölçüm: 5.551,864 sn (~92,5 dk), ~57,6 tx/s.

- Tüm kontroller PASS: `gc_all_open`, `gc_tx_ok` 320000/320000, `gc_tx_fail_zero` failed=0, `gc_dup_all_rejected` 32/32, `gc_false_success_zero` false=0, `gc_wal_and_duration`, `gc_reopen_verify` (sayfa=2848 serbest=0 heap=2847 tasma=0 trunk=0 anahtar=320001 lsn=320003 olu=0), `gc_reopen_count` 320000/320000, `gc_reopen_sum_w` 4960000/4960000, `gc_reopen_sum_seq` 1600160000/1600160000, `gc_dup_not_overwrite`, `gc_reopen_min_id`/`max_id`/`sum_id` (1000001/32010000/5281600160000), `gc_reopen_min_seq`/`max_seq` (1/10000), `gc_reopen_secondary_index` (w-group count+sumseq), `gc_reopen_pk_sample`, `gc_pk_constraint_reject`, `gc_unique_constraint_reject` (UNIQUE ihlali: ux_gc_wseq), `gc_constraint_no_row_added` cnt=320000/320000, `gc_checkpoint_reopen_verify` (sayfa=2848 heap=2847 anahtar=320001 lsn=320003), `gc_checkpoint_oracle` (cnt=320000 sumw=4960000 sumseq=1600160000 sumid=5281600160000).

## C. WSL §1 matrisi (T=10000) güncel durum

| Hücre | Durum | Kanıt |
|---|---|---|
| W=4/T=10000 | PASS (Sıra 5) | 23 PASS/0 FAIL, 40.000 tx, `build/s33/perf/sira5_wsl_w4_t10000/work/run.log` |
| W=8/T=10000 | PASS (Sıra 7) | 23 PASS/0 FAIL, 80.000 tx, failed=0, retries=0, ~45,6 tx/s, `build/s33/perf/sira7_wsl_w8_t10000/run.log` |
| W=16/T=10000 | PASS (Sıra 8) | 23 PASS/0 FAIL, 160.000 tx, failed=0, retries=0, ~30,8 tx/s, `build/s33/perf/sira8_wsl_w16_t10000/run.log` |
| W=32/T=10000 | **PASS** (Sıra 9, bu ek) | 23 PASS/0 FAIL, 320.000 tx, failed=0, retries=0, ~57,6 tx/s, `build/s33/perf/sira9b_wsl_w32_t10000/run.log` |

**Genel karar:** Final karar değişmez: **CONDITIONALLY READY**. WSL §1 T=10000 hücreleri (W=4/8/16/32) tamamı PASS'tir. Açık kalanlar: 10M tek tx resmi 30+5 (256 MB tampon tavanı, FAIL/INCOMPLETE, probe kanıtlı), Win i386 5M/10M OOM, DELETE/PK-only bazı oran hedefleri, `VerifyEx`/H3 oracle kapsamı, Design D uygulanmadı, build warning’leri, eski ham dosya provenance uyuşmazlıkları, Windows x64 kapsamı.

---

# SKILL33 — Sıra 10: 10M Tek Transaction Resmi 30+5 Ölçümü ve 64-bit WAL Tampon Tavanı (2027-01-02)

> Önceki SKILL31/SKILL32/SKILL33-G/H/H-x64/Perf-2/Sıra 3-9 kayıtları tarihsel olarak korunmuştur. Bu ek Sıra 3'te açık kalan 10M tek transaction resmi 30+5 kalemini ve bunun için gereken 64-bit WAL tampon tavanı kararını belgeler.

## A. Üretim kodu değişikliği (tek satır kararı)

- `VDbPageWal.pas` `VDB_WAL_BUF_MAX`: `{$IFDEF CPU64}` için **512 MB**, diğer hedeflerde **256 MB** (değişmedi). Diğer her şey aynı: tampon `need > limit` olduğunda commit'e tek bayt yazılmadan kontrollü `ecLimit` (`WAL tampon siniri asildi`) verilir; otomatik tx bölme, WAL/fsync/checkpoint/transaction garantisi değişikliği YOK.

- Gerekçe: 10M tek tx resmi koşusunda 85.690 WAL çerçevesi / 352.700.060 bayt WAL yazıldı; 256 MB sert tavan bunu `ecLimit` ile reddediyordu (Sıra 3 probe: 268.437.308 > 268.435.456). 64-bit'te tampon ofsetleri `Int64`, `SetLength` `SizeInt` iledir ve adres alanı 512 MB'ı taşır; 32-bit davranışı bilinçli olarak değiştirilmedi (i386 OOM sınırı açık).

- Kaynak SHA256 `132e640e6c0aa3d50bbd29febf6e5dc2b6138bc8490deb966fc367a5d2f4a834` (`VDbPageWal.pas`); `VDbPageStore.pas` `581ec1598533eb961db8b583521509bac4a60eeff9e1fffed3d08226c5562225` (Sıra 7). `VDbExecutor.pas` kullanıcı CRLF değişikliği dokunulmadı/stage edilmedi.

- **Provenance (dürüst kayıt):** resmi koşular commit öncesi HEAD `0d40cfc70b9ad0ad0fefb4ae5c112e0096cd15ad` üzerinde, `VDbPageWal.pas` değişikliği henüz commit edilmemişken koşuldu; `write_gates.out` içinde `GIT_DIRTY=yes`, `HEAD_SHA=0d40cfc...`. Binary'ler bu kaynakla taze derlendi: WSL `write_gates` SHA256 `721b29b6eed9cbea5f53a9fc297f6838fe48605e9ab90a0690433188f1c082aa`; Win x64 `write_gates.exe` SHA256 `9418bdc7686f68f6b35c869b533fe3271aba4d1bf0ef0c02a059d31975be8ae6`. Değişiklik bu commit'te push edilir; koşular commit sonrası tekrarlanmadı.

### Regresyon ve derleme doğrulaması

- WSL `s32_wal_tx_limit` (tampon sınırı/ecLimit/hayalet satır/crash/reopen/VerifyEx): **29 PASS / 0 FAIL**, RC=0, binary SHA256 `71d32c7e2aa27ec323d986e3501a248147c80fa19153e46f7395689e9fd5ac8e`; ham log `build/s33/perf/sira10/s32_wal_tx_limit/run.log`. Sınır altı commit edilir, sınırı aşan işlem `ecLimit` ile reddedilir, reddedilen işlem hayalet satır bırakmaz, sınır kaldırılınca commit edilir, OOM/limit sonrası reopen `VerifyEx` PASS.

- WSL `s31_group_commit` hızlı smoke (`work 2 20`): 23 PASS / 0 FAIL, RC=0, `ok=40 failed=0 retries=0`, ham log `build/s33/perf/sira10/s31_smoke/run.log` (taze binary SHA256 `a99e2994e2bbe5e230b814992abb7d1295c0fd5398beb253ced2a63deed8d69b`).

- Win i386 `write_gates.exe` taze derleme: `BUILD_RC=0`, derleme logunda Error/Fatal yok (`build/s33/bench_win/build.log`). 32-bit tavan 256 MB olarak kaldı.

## B. WSL x86_64 10M tek tx resmi 30+5 (`bulk_pkonly`, N=10.000.000)

- Koşul: Profil A (`DurableOnFlush=1` ↔ SQLite `journal_mode=WAL` + `synchronous=FULL`), 30 tekrar + 5 warmup, alternating; `VDB_BENCH_WAL_MAX_BYTES=0` (WAL dosya boyu tavanı kapalı; bellek tampon sert tavanı 512 MB **aktif**). Komut/ham log: `build/s33/perf/sira10/wsl_10m_official/run.log`, çıktılar `.../out/`.

- **SONUÇ: PASS (gate_3x güvenlik kapısı)** — `ERRORS=0`, `REPS_MIN_OK=yes`, 70 kayıt (35 VDB + 35 SQLite; 5 warmup dahil) tamamında `cnt=10000000`, `sum=49999995000000`, `chk=16674797380704366099` birebir aynı.

| Motor | p50 (us) | p95 (us) | p99 (us) |
|---|---:|---:|---:|
| VDB | 51.543.000 | 54.157.428 | 54.208.546 |
| SQLite | 30.043.565 | 31.270.094 | 31.532.518 |

- Oran VDB/SQLite: p50 **1.716**, p95 **1.732**, p99 **1.719**; `gate_3x=PASS` (≤3× güvenlik kapısı). **SKILL33 INSERT (C) açık oran hedefleri (p50 ≤1.10×, p95 ≤1.20×, p99 ≤1.25×) KARŞILANMADI**; bu koşu hedefi değil, tek tx 10M çalışabilirliğini ve güvenlik kapısını kanıtlar.

- Sayaçlar (p50): WAL çerçevesi 85.690, WAL yazılan 352.700.060 bayt, fsync 1 (136.000 us), commit 2.712.000 us, commit_wal 2.015.000 us, dirty 85.690, checkpoint 0, DB 351.174.656 bayt, WAL 4.096 bayt. `VDB_BENCH_WAL_MAX_BYTES=0` meta dosyasında kayıtlı.

- 1-tekrar probe (30+5 öncesi): VDB 43.525.373 us / SQLite 26.558.272 us, cnt/sum/chk eşleşti (`build/s33/perf/sira10/wsl_10m_probe/run.log`).

## C. Windows x64 10M tek tx resmi 30+5 (`bulk_pkonly`, N=10.000.000)

- Koşul: Profil A, 30 tekrar + 5 warmup, alternating; `VDB_BENCH_WAL_MAX_BYTES=0` (bellek tampon sert tavanı 512 MB aktif). Komut/ham log: `build/s33/perf/sira10/x64_10m_official/run.log` (sarmalayıcı `build/s33/perf/sira10_x64_10m.log`), çıktılar `.../out/`.

- **SONUÇ: PASS (gate_3x güvenlik kapısı)** — `ERRORS=0`, `REPS_MIN_OK=yes`, 70 kayıt (35 VDB + 35 SQLite; 5 warmup dahil) tamamında `cnt=10000000`, `sum=49999995000000`, `chk=16674797380704366099` birebir aynı.

| Motor | p50 (us) | p95 (us) | p99 (us) |
|---|---:|---:|---:|
| VDB | 8.470.356 | 8.661.862 | 9.221.013 |
| SQLite | 5.889.078 | 6.100.993 | 6.222.079 |

- Oran VDB/SQLite: p50 **1.438**, p95 **1.420**, p99 **1.482**; `gate_3x=PASS`. **SKILL33 INSERT (C) açık oran hedefleri KARŞILANMADI** (p50/p95/p99 hedef üstü).

- Sayaçlar (p50): WAL çerçevesi 85.690, WAL yazılan 352.700.060 bayt, fsync 1 (8.670 us), commit 440.150 us, commit_wal 303.151 us, dirty 85.690, checkpoint 0, DB 351.174.656 bayt, WAL 4.096 bayt.

- 1-tekrar probe: VDB 11.234.660 us / SQLite 5.479.047 us, cnt/sum/chk eşleşti (`build/s33/perf/sira10/x64_10m_probe/out`).

## D. Kapsam sınırı ve açık kalanlar

- **Üretim varsayılanı uyarısı:** Ölçüm `VDB_BENCH_WAL_MAX_BYTES=0` (WAL boyu tavanı kapalı) ile yapıldı. Üretim varsayılanı `VDB_WAL_MAX_BYTES=64MB` iken 10M tek tx `DoCommit` içinde `WAL boyu siniri asildi (352700060 > 67108864)` ile reddedilir. Yani bu ek 64-bit'te 512 MB bellek tavanıyla 10M tek tx'in *çalıştığını* kanıtlar; üretim varsayılanıyla 10M tek tx desteği için `WalMaxBytes` / Design D kararı ayrıca verilmelidir. Otomatik parçalama yapılmadı.

- SKILL33 Görev B4 tam 10M bellek profili (RSS/peak RSS/allocation; update, delete, rollback, checkpoint, reopen dahil) bu ekte tamamlanmadı; yalnızca 10M tek tx insert süresi/WAL sayaçları ölçüldü (Sıra 3 `s30_scale64 bigwalbuf` tanı kaydı RSS ~4,73 GB'a işaret eder, resmi değildir).

- Win i386 5M/10M OOM, DELETE/PK-only diğer oran hedefleri, `VerifyEx`/H3 oracle kapsamı, Design D uygulanmadı, build warning'leri, eski ham dosya provenance uyuşmazlıkları, tam 10M 42 fazlı benchmark ve Windows x64 diğer hücreleri açık.

**Genel karar:** Değişmez: **CONDITIONALLY READY**. Sıra 10 kalemi (10M tek tx resmi 30+5, 512 MB CPU64 tampon tavanıyla, `VDB_BENCH_WAL_MAX_BYTES=0`) WSL x86_64 ve Win x64 PASS; üretim varsayılanı WAL boyu tavanı ve B4 tam bellek profili açık olarak belgelenmiştir.

---

# SKILL33 — Sıra 11: Windows i386 Büyük Transaction OOM Kök Nedeni ve WAL Kurtarma Bellek Düzeltmesi (2027-01-02)

> Önceki SKILL31/SKILL32/SKILL33-G/H/H-x64/Perf-2/Sıra 3-10 kayıtları tarihsel olarak korunmuştur. Bu ek Win i386 5M/10M OOM kalemini ölçümle inceler, 5M OOM kök nedenini giderir ve 32-bit üst sınırı yeniden belirler.

## A. Kök neden (ölçümlü)

- `s32_mem_profile pkonly 4M/5M` (`WalMaxBytes=0`, Durable=1) OOM'u `OOM_PHASE=checkpoint` aşamasında veriyordu. Insert+commit tamamlanıyor (4M post-op RSS 1.122 GB, 5M 1.490 GB), ancak `TVdbPageEngine.Checkpoint` → `FWal.Recover` WAL'i baştan tararken tüm sayfa imajlarını `TPendingArray` içinde biriktiriyor.

- Eski `TPending` kaydı `Data: TVdbPageBuf` (4 KB **satır içi**) tutuyordu. 34-43 bin sayfada geometrik büyüme `SetLength(n*2)` 134-175 MB bitişik diziyi yeni 268-350 MB bloğa kopyalarken eski blok da bellekte kalıyordu (geçici ikinci kopya); 32-bit adres alanında EOutOfMemory. 4M'de tepe 1.525 GB, 5M'de 1.665 GB OOM, 5M OOM anındaki `OOM_PEAK_RSS_BYTES=1.665.175.552`.

## B. Üretim kodu düzeltmesi (`VDbPageWal.pas`)

- `TVdbPageWal.TPending.Data` artık `PVdbPage` (her sayfa için ayrı `GetMem(..., VDB_PAGE_SIZE)` 4 KB blok). `TPendingArray` yalnız `(PageNo, işaretçi)` kayıtları taşır; büyümede büyük bitişik 4 KB'lik veri bloğu kopyalanmaz.

- Yeni `PendingFree`: sahiplik `pending`→`applied` aktarımından sonra ve kurtarma sonunda 4 KB blokları serbest bırakır. `PendingAddTo` hash indeksi büyümesini ayırmadan **önce** yapar (fault hook sonrası sızıntı yok).

- **Anlamsal değişiklik yok:** çerçeveler yine yalnız COMMIT kaydı okunduktan sonra uygulanır, meta sayfa en sonda, dedup/sıra aynı, WAL/fsync/checkpoint/transaction garantileri ve `ecLimit`/otomatik parçalama yasağı korunur. `VDbExecutor.pas` kullanıcı değişikliği dokunulmadı/stage edilmedi.

- Kaynak SHA256 `VDbPageWal.pas` `c72630d64f3689eefd782b80c01c79e7894779995085c8709002250d16947af5`; `VDbPageStore.pas` `581ec1598533eb961db8b583521509bac4a60eeff9e1fffed3d08226c5562225` (Sıra 7). Resmi koşular commit öncesi HEAD `1565f6d` + bu değişiklik (`GIT_DIRTY=yes` durumu); binary'ler taze derlendi: Win i386 `s32_mem_profile.exe` `0da932edd611a0ab935282a5cdaaa9b592d0cd59e841d87fb36f87db9ba34770`, Win i386 `s32_wal_tx_limit.exe` `11d55842b555ab315160803980dcf882d08670eff469ad4a13534385df48de93`, WSL `s32_mem_profile` `9ce632733c22ca8bab3425b965e4750c9d4a309e05854c3b8a12568f8cb2320e`, WSL `s32_wal_tx_limit` `21a0c5064745dd7fbb702c1fa8ebd8e7519f0bc99b80274a55c99a9808729e62`. Win x64 `write_gates.exe` taze derleme `30085d041002c96e8408fdeb88bad1b0c298c21303dac3fee39f9c2eaa3a4da6` (yalnız derleme doğrulaması; x64 resmi koşu tekrarlanmadı).

## C. Windows i386 ölçümü (`s32_mem_profile pkonly`, WalMaxBytes=0, Durable=1)

| N | Sonuç | Tepe RSS (bayt) | Post-op RSS (bayt) | WAL tamponu (bayt) | Kanıt |
|---|---|---:|---:|---:|---|
| 4M | **PASS** (önce FAIL OOM) | 1.262.362.624 | 1.122.586.624 | 139.816.424 | `build/s33/perf/sira11/pk4m_nowal/run.log` |
| 5M | **PASS** (önce FAIL OOM) | 1.665.175.552 | 1.489.920.000 | 175.296.344 | `build/s33/perf/sira11/pk5m_nowal2/run.log` |
| 6M | FAIL OOM (`insert_commit`) | 1.744.433.152 | — | — | `build/s33/perf/sira11/pk6_nowal/run.log` |
| 7M | FAIL OOM (`insert_commit`) | 2.020.978.688 | — | — | `build/s33/perf/sira11/pk7_nowal/run.log` |
| 10M | FAIL OOM (`insert_commit`) | 1.457.074.176 | — | — | `build/s33/perf/sira11/pk10_nowal/run.log` |

- 4M: checkpoint `CHECKPOINT_US=398.254`, `CHECKPOINT_OK=1`, reopen VerifyEx `sayfa=33966 heap=33965 anahtar=4000001`, oracle `COUNT=4000000`, `SUM=7999998000000` PASS.

- 5M: checkpoint `CHECKPOINT_US=462.355`, `CHECKPOINT_OK=1`, reopen VerifyEx `sayfa=42586 heap=42585 anahtar=5000001`, oracle `COUNT=5000000`, `SUM=12499997500000` PASS. **Önceki Sıra 3/B "Win i386 5M OOM" kaydı bu düzeltmeyle PASS olmuştur.**

- 6M/7M/10M artık `checkpoint` değil `insert_commit` aşamasında OOM: heap dizini + heap + WAL çerçeveleri 32-bit adres alanını dolduruyor (~281-300 B/satır; 6M'de tepe 1.744 GB). 10M 32-bit için mimari sınır: hatta tek başına ~1,57 GB heap kullanımı 64-bit'te ölçüldü (aşağıya bakın); 32-bit'te 10M tek tx mümkün değildir ve `FAIL/OOM` olarak kalır.

## D. 64-bit (WSL x86_64) 10M tek tx bellek profili — aynı düzeltmeyle

- `s32_mem_profile pkonly 10000000` (`WalMaxBytes=0`, Durable=1): **PASS** — peak RSS `3.186.016.256` bayt (~3,19 GB), post-op RSS `2.833.301.504` (~2,83 GB), post-op heap kullanımı `1.566.175.232`, WAL tamponu `352.712.408` bayt, `CHECKPOINT_OK=1` (`CHECKPOINT_US=15.821.605`), reopen RSS `550.707.200`, VerifyEx `sayfa=85690 serbest=0 heap=85689 tasma=0 trunk=0 anahtar=10000001 lsn=3 olu=0`, oracle `COUNT=10000000`, `SUM=49999995000000` PASS. Ham log `build/s33/perf/sira11/wsl_pk10m_nowal/run.log`.

- Bu, B4 10M insert bellek profilinin 64-bit tarafını (RSS/peak RSS/WAL/heap) tamamlar; 10M `update_all`/`delete`/`rollback` bellek profilleri Sıra 3/B kayıtlarındaki gibi açık.

## E. Regresyon

- `s32_wal_tx_limit` (WAL sınırı/ecLimit/hayalet satır/crash/reopen/VerifyEx/OOM enjeksiyonu): **WSL 29 PASS / 0 FAIL** (`build/s33/perf/sira11/wtl/run.log`) ve **Win i386 29 PASS / 0 FAIL** (`build/s33/perf/sira11/wtl_win/run/run.log`), RC=0.

- Derlemeler: WSL `s31_group_commit` + `s32_wal_tx_limit` RC=0, Win i386 `s32_mem_profile` + `s32_wal_tx_limit` RC=0, Win x64 `write_gates` RC=0. `s31_group_commit` smoke bu turda yeniden koşulmadı (önceki Sıra 10 smoke PASS; WTL kapsamı yeterli).

## F. Kalan açıklar

- Win i386 10M tek tx 32-bit adres alanı nedeniyle **mimari sınır** (6M'den itibaren OOM; 5M PASS). Varsayılan `WalMaxBytes=64MB` ile 2M tek tx hâlâ `ecLimit` (bilinçli; otomatik parçalama yok); ölçümler `WalMaxBytes=0` iledir.

- SKILL33 INSERT (C) açık oran hedefleri (Sıra 10: 1.438-1.716×) karşılanmadı; DELETE/PK-only diğer oran hedefleri, `VerifyEx`/H3 oracle kapsamı, Design D uygulanmadı, build warning'leri, eski ham dosya provenance uyuşmazlıkları, 10M `update/delete/rollback` bellek profilleri ve tam 42 fazlı benchmark açık.

**Genel karar:** Değişmez: **CONDITIONALLY READY**. Sıra 11, Win i386 5M tek tx OOM kök nedenini giderip 5M'yi PASS'e taşır; 4M de PASS'tir. 32-bit 10M artık kanıtlı mimari sınırdır (OOM). WSL x86_64 10M tek tx bellek profili PASS (tepe ~3,19 GB).

---

# SKILL33 — Sıra 12: 10M İndeksli DELETE Tek Transaction (512 MB CPU64 WAL Tampon Tavanı) (2027-01-02)

> Önceki SKILL31/SKILL32/SKILL33-G/H/H-x64/Perf-2/Sıra 3-11 kayıtları tarihsel olarak korunmuştur. Bu ek, Sıra 10'da CPU64 için 512 MB'a yükseltilen WAL tampon tavanının 10M indeksli DELETE tek tx senaryosunu doğrular.

## A. Bağlam

- `SKILL31_PERFORMANCE_REPORT.md` §7: 10M `delete_idx` (prefill chunk=1M) **FAIL** `WAL tampon siniri asildi (268437308 > 268435456)` rc=217; 256 MB CPU64 tampon tavanı. Sıra 10'da `VDB_WAL_BUF_MAX` CPU64 için 512 MB yapıldı (CPU32 256 MB değişmedi), `ecLimit`/atomiklik/otomatik tx bölme yok.

- Bu turda taze derlenen `s30_scale64` (`tests/s30_scale64/s30_scale64.lpr`, SHA `3c15eb8c94b4848604f1e0a399d8c85676612b869e941068bd1026735e741def`; binary SHA `dc61ca7dfb2274bf95114f94ac02677f4294d2adcc137952bf9b6a813e747d5b`) ile 10M `delete_idx` koşuldu. Kaynak `VDbPageWal.pas` SHA `c72630d64f3689eefd782b80c01c79e7894779995085c8709002250d16947af5` (Sıra 11 commit `7fffc69`); koşular HEAD `7fffc69`, çalışma ağacı temiz (yalnız kullanıcı `VDbExecutor.pas` değişikliği) ile yapıldı.

## B. Ölçüm (WSL x86_64, Profil A Durable=1, `WalMaxBytes=0` / `nowalcap`, prefill 1M chunk)

| Senaryo | opRows | Sonuç | ELAPSED_US | COMMIT_US | FSYNCS | WAL_FRAMES | WAL_WRITTEN (bayt) | PEAK RSS KB | COUNT | Kanıt |
|---|---:|---|---:|---:|---:|---:|---:|---:|---:|---|
| 10M indeksli DELETE (%10) | 1.000.000 | **PASS** | 8.930.280 | 8.351.936 | 1 | 12.660 | 52.108.580 | 4.866.668 (final) | 9.000.000 | `build/s33/perf/sira12/delete_idx_10m/run.log` |
| 10M indeksli DELETE (tümü) | 10.000.000 | **PASS** | 87.186.004 | 82.339.784 | 1 | 125.766 | 517.652.876 | 3.529.352 (final) | 0 | `build/s33/perf/sira12/delete_idx_10m_all/run.log` |

- Tümünü silme: prefill `PREFILL_US=315.015.883`, prefill tepe RSS `2.989.596 KB`; `ELAPSED_US=87.186.004`, `COMMIT_US=82.339.784`, `COMMIT_COUNT=1`, `FSYNCS=1`, `WAL_FRAMES=125.766`, `WAL_WRITTEN=517.652.876` bayt (~493,7 MB; 512 MB tavan 536.870.912 bayt altında, eski 256 MB tavanın üstünde). `CHECKPOINT_US=2.561`, `REOPEN_US=63.572`, `VERIFY_US=12.771.923`; VerifyEx `sayfa=125766 serbest=125639 heap=2 tasma=0 trunk=124 anahtar=1 lsn=15 olu=0`; `COUNT=0` beklenen 0, `SUM_VAL=-1` (boş tablo). `SONUC: 2 PASS, 0 FAIL`, `RC=0`.

- %10 silme: `COUNT=9.000.000` beklenen 9.000.000; `SUM_VAL=46.166.662.500.000`; VerifyEx `sayfa=125766 serbest=12644 heap=113108 tasma=0 trunk=13 anahtar=9000001 lsn=15 olu=45`; `SONUC: 2 PASS, 0 FAIL`, `RC=0`.

- Her iki koşuda da tek transaction, tek commit, tek fsync; WAL/fsync/checkpoint/durabilite garantileri aynen korunmuştur. `WAL_WRITTEN=517.652.876` bayt, Sıra 10'daki 512 MB CPU64 tampon tavanıyla kabul edilir; eski 256 MB tavan bu senaryoyu reddediyordu.

- Sınır notu: Üretim varsayılanı `WalMaxBytes=64MB` olduğundan 10M tek tx bu varsayılanla yine reddedilir (bilinçli tasarım; otomatik tx bölme yok). Ölçüm `WalMaxBytes=0` iledir. CPU32 tavanı 256 MB olarak kalmıştır; Win i386 10M zaten 32-bit adres alanı nedeniyle `insert_commit` OOM sınırındadır (Sıra 11).

## C. Regresyon / açık kalemler

- Kod değişikliği yoktur (yalnız ölçüm + belge); Sıra 11 `VDbPageWal.pas` SHA `c72630d6...` ve Sıra 10 `s32_wal_tx_limit` 29/29 PASS geçerlidir.

- Kapanan açık: 10M indeksli DELETE tek tx `ecLimit` (tampon sınırı) — 512 MB CPU64 tavanıyla WSL'de PASS.

- Açık kalanlar: SKILL33 INSERT (C) açık oran hedefleri (1.438-1.716×), DELETE/PK-only diğer oran hedefleri, üretim `WalMaxBytes=64MB` varsayılanı ile 10M tek tx reddi, B4 10M bellek profili (update/delete/rollback; insert tamam), `VerifyEx`/H3 oracle kapsamı, Design D uygulanmadı, build warning'leri, eski ham dosya provenance uyuşmazlıkları, Win i386 6M+ tek tx mimari OOM sınırı, Windows x64 10M delete resmi koşusu.

**Genel karar:** Değişmez: **CONDITIONALLY READY**. Sıra 12, 10M indeksli DELETE tek tx tampon sınırı engelini 512 MB CPU64 tavanıyla kaldırır (WSL PASS, oracle + VerifyEx).

---

# SKILL33 — Sıra 13: B4 10M Tam Bellek Profili — UPDATE / DELETE / ROLLBACK (WSL x86_64) (2027-01-02)

> Önceki SKILL31/SKILL32/SKILL33-G/H/H-x64/Perf-2/Sıra 3-12 kayıtları tarihsel olarak korunmuştur. Bu ek, B4 10M tam bellek profilinin WSL x86_64 tarafında UPDATE / DELETE / ROLLBACK ayaklarını ölçer.

## A. Ölçüm ortamı ve komut

- Araç: `tests/s32_mem_profile/s32_mem_profile.lpr` (SHA `15f36c518f17096eb6107674bd0f02cd4d3c427c0eff375183d450f745f79865`), taze binary `build/s33/perf/sira11/wsl/bin/s32_mem_profile` SHA `9ce632733c22ca8bab3425b965e4750c9d4a309e05854c3b8a12568f8cb2320e` (Sıra 11). Kaynak `VDbPageWal.pas` `c72630d6...` (Sıra 11 düzeltmesi), `VDbPageStore.pas` `581ec159...` (Sıra 7). Koşular HEAD `d8e00a9` (kod değişikliği yok) ile yapıldı.

- Ortam: WSL x86_64, RAM 7,6 GB + 2 GB swap, `/mnt/d` DrvFs; `WalMaxBytes=0` (üretim varsayılanı 64 MB bilinçli olarak kaldırıldı; ölçüm için), `Durable=1` (Profil A `DurableOnFlush=1`). Prefill `s32_mem_profile` içinde 1M chunk commit + checkpoint ile yapılır; işlem süresi yalnız UPDATE/DELETE tx'ini kapsar.

- Komutlar: `s32_mem_profile <db> update_all 10000000 1 chunk=1000000 0`, `... delete_rollback 10000000 1 10000000 0`, `... delete_range 10000000 1 10000000 0`. Kanıt: `build/s33/perf/sira13/update_all_chunk1m/run.log`, `build/s33/perf/sira13/delete_rollback_10m/run.log`, `build/s33/perf/sira13/delete_range_10m/run.log`.

## B. Sonuçlar

| Senaryo | Sonuç | OP_ELAPSED_US | OP_COMMIT_US | COMMITS/FSYNCS | WAL_FRAMES | POST_OP_RSS (B) | PEAK_RSS (B) | POST_CP_RSS (B) | POST_OP_HEAP_USED (B) | WAL tamponu (B) |
|---|---|---:|---:|---|---:|---:|---:|---:|---:|---:|
| `update_all` 10M, chunk=1M | **PASS** | 462.455.892 | 349.443.550 | 10/10 | 125.776 | 3.487.522.816 | 4.092.461.056 (END 4.763.336.704) | 3.487.522.816 | 1.482.211.520 | 4.096 |
| `delete_rollback` 10M (tüm tablo) | **PASS** | 138.731.653 | 134.467.842 | 0/0 | 0 | 6.012.153.856 | 6.092.017.664 (END 6.092.017.664) | 6.012.153.856 | 1.611.692.288 | 4.096 |
| `delete_range` 10M (tüm aralık, tek tx) | **PASS** | 43.785.752 | 39.743.717 | 1/1 | 84.390 | 3.606.843.392 | 3.683.946.496 (END 3.683.946.496) | 2.503.274.496 | 1.024.159.008 | 347.353.356 |

### `update_all` 10M chunk=1M

- Prefill `PREFILL_US=295.534.383`, prefill checkpoint OK; işlem öncesi `PRE_OP_RSS_BYTES=2.520.072.192`, `PRE_OP_PEAK_RSS_BYTES=2.976.108.544`, heap 983.746.656 B, heap indeks 285.212.672 B (dir 16.777.216 yuva × 16 B = 268.435.456 + Bloom 16.777.216), anahtar 10.000.001.

- İşlem sonrası `POST_OP_RSS_BYTES=3.487.522.816`, `POST_OP_PEAK_RSS_BYTES=4.092.461.056`, heap 1.482.211.520 B; `CHECKPOINT_OK=1`, `CHECKPOINT_US=4.323`; `REOPEN_US=26.648.119`, `RSS_BYTES_REOPEN=1.729.359.872`; `VERIFY_US=24.235.225`, VerifyEx `sayfa=125766 serbest=0 heap=125765 tasma=0 trunk=0 anahtar=10000001 lsn=24 olu=3` PASS; oracle `COUNT=10.000.000`, `SUM=50.000.005.000.000` beklenenle eşit PASS. `PEAK_RSS_BYTES_END=4.763.336.704`.

### `delete_rollback` 10M

- Prefill `PREFILL_US=304.359.861`, `PRE_OP_RSS_BYTES=2.666.868.736`, `PRE_OP_PEAK_RSS_BYTES=3.122.958.336`, heap 983.746.688 B.

- Tek tx DELETE tüm tablo + ROLLBACK: `OP_ELAPSED_US=138.731.653`; harness `OP_COMMIT_US` alanı bu modda ROLLBACK süresini ölçer = 134.467.842; `COMMITS=0`, `FSYNCS=0`, `WAL_FRAMES=0` (ROLLBACK WAL yazmadı/fsync yapmadı; kısmi commit yok). `POST_OP_RSS_BYTES=6.012.153.856`, `POST_OP_PEAK_RSS_BYTES=6.092.017.664`, heap 1.611.692.288 B. `CHECKPOINT_US=2.964`; `REOPEN_US=39.810.004`, `RSS_BYTES_REOPEN=4.235.714.560`; `VERIFY_US=39.829.372`, VerifyEx `sayfa=125766 serbest=0 heap=125765 tasma=0 trunk=0 anahtar=10000001 lsn=14 olu=0` PASS; `COUNT=10.000.000`, `SUM=49.999.995.000.000` ve `rollback_no_partial_commit` PASS. `PEAK_RSS_BYTES_END=6.092.017.664`.

- **Dürüst gözlem:** ROLLBACK'te tepe RSS ~6,09 GB (Sıra 12 öncesi SKILL31 kaydı ~6,07 GB ile tutarlı); WSL ortamı 7,6 GB RAM + 2 GB swap ile sınırda çalıştı. Bu bir bellek açığı olarak raporlanır (aşağıya bakın).

### `delete_range` 10M tek tx

- Prefill `PREFILL_US=303.617.798`, `PRE_OP_RSS_BYTES=2.742.018.048`, `PRE_OP_PEAK_RSS_BYTES=3.198.017.536`, heap 983.746.304 B.

- Tek tx DELETE (id 3.333.333..9.999.999, 6.666.667 satır): `OP_ELAPSED_US=43.785.752`, `OP_COMMIT_US=39.743.717`, `COMMITS=1`, `FSYNCS=1`, `WAL_FRAMES=84.390`, `POST_OP_WAL_BUF_BYTES=347.353.356` (~331 MB; 512 MB CPU64 tavanı altında). `POST_OP_RSS_BYTES=3.606.843.392`, `POST_OP_PEAK_RSS_BYTES=3.683.946.496`, heap 1.024.159.008 B; kalan anahtar 10M→3.333.334 (`POST_OP_HEAP_KEYS=3333334`), heap sayfası 41.378.

- `CHECKPOINT_OK=1`, `CHECKPOINT_US=19.481.995`, `POST_CP_RSS_BYTES=2.503.274.496` (checkpoint sonrası RSS 3,61→2,50 GB), `POST_CP_HEAP_USED_BYTES=677.914.624`; `REOPEN_US=10.716.425`, `RSS_BYTES_REOPEN=969.285.632`; `VERIFY_US=22.702.338`, VerifyEx `sayfa=125766 serbest=84304 heap=41378 tasma=0 trunk=83 anahtar=3333334 lsn=15 olu=0` PASS; `COUNT=3.333.333`, `SUM=5.555.552.777.778` beklenenle eşit PASS. `PEAK_RSS_BYTES_END=3.683.946.496`.

- Not: Harness `DB_BYTES=0`/`IDX_BYTES=0` yazdı (DB bir dizin; `FileBytes` dosya bekliyor — Sıra 3/B bilinen ölçüm eksiği). Ayrı `du -sk`: work dizini `update_all` 957.920 KB, `delete_rollback` 957.920 KB, `delete_range` 652.476 KB; `.dix` indeks dosyaları `vdbidx_4294967297.dix` 66.793.472 B ve `vdbidx_4294967298.dix` 86.204.416 B (delete_range sonrası).

## C. B4 kapsamı

- B4 10M insert bellek profili Sıra 11'de WSL x86_64 `s32_mem_profile pkonly 10000000` PASS ile tamamlanmıştı (tepe RSS 3.186.016.256, post 2.833.301.504 B, heap 1.566.175.232, WAL 352.712.408, checkpoint 15.821.605 us). Bu ekle update_all / delete_range / delete_rollback ayakları tamamlanır; WSL x86_64 10M B4 bellek profili **dört senaryoda da PASS** (oracle + VerifyEx).

- **Dürüst sınırlar:** Ölçümler `WalMaxBytes=0` iledir (üretim varsayılanı `WalMaxBytes=64MB` 10M tek tx'i reddeder; otomatik tx bölme yok). `delete_rollback` tepe RSS ~6,09 GB — 7,6 GB RAM'li WSL ortamında yüksek bellek tüketimi açıktır; Win i386 10M zaten 32-bit adres alanı OOM sınırındadır (Sıra 11). Update/delete/rollback için Win x64 resmi SERP koşusu yapılmadı (yalnız bellek profili WSL).

## D. Açık kalanlar

- SKILL33 INSERT (C) açık oran hedefleri (1.438-1.716×), DELETE/PK-only diğer oran hedefleri, üretim `WalMaxBytes=64MB` varsayılanı, `delete_rollback` yüksek RSS (~6,09 GB), `VerifyEx`/H3 oracle kapsamı, Design D uygulanmadı, build warning'leri, eski ham dosya provenance uyuşmazlıkları, Windows x64 10M delete/update/rollback resmi koşusu.

**Genel karar:** Değişmez: **CONDITIONALLY READY**. Sıra 13, B4 10M bellek profilinin UPDATE / DELETE / ROLLBACK ayaklarını ölçümlü PASS ile kapatır (WSL x86_64; `WalMaxBytes=0`).
