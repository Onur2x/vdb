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
