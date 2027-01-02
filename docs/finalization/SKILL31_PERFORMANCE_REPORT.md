# SKILL31 Performans Raporu

## Kapsam, platform ve yöntem

- Profil A: VDB `DurableOnFlush=1` ↔ SQLite `journal_mode=WAL` + `synchronous=FULL`; Profil B veya dayanıklılık kapalı sonuç kullanılmadı.
- Resmi karşılaştırma: Windows, FPC 3.2.4 i386-win32 (`FPC-i386`), Python 3.14.0, SQLite 3.50.4, AMD Ryzen 7 7730U (16 CPU), Windows 11 10.0.26300. Windows x64 FPC bulunmadığından Windows x64 NOT-RUN; WSL x86_64 sonuçları ayrıdır ve Windows sonuçlarıyla karıştırılmaz.
- Resmi benchmark: `tests/bench_scale/write_gates.py`, 30 ölçüm + 5 warmup, dönüşümlü sıra, her rep taze DB, aynı şema/SQL/veri, p50/p95/p99/min/max, COUNT/SUM/MIN/MAX/checksum, hata sayısı, fsync/WAL sayaçları.
- Kaynak HEAD: `c069b0ab009027a5840cd8af6abea27c3d899eb1`. Resmi §6 koşusu `out_final2` metadata dosyasında HEAD `3656c33` yazar (koşu, §6 commit'lenmeden hemen önce aynı kaynak çalışma ağacı üzerinde derlenen binary ile yapıldı); §6 commit'ten sonra üretim kodu değişmedi. Binary SHA256 `build/s31/s4/bench/write_gates.exe`: `9d18075ac77b9dd7fc20238df7880887e0004968f0dc8469060d22ba16e6271d`. `write_gates.py` binary SHA'sını kendisi kaydetmiyor — §8 açık sınırı. Kaynak SHA256: `write_gates.py` `365c5a3d202d473f0f2e98ddd59d097031afaee4a2c1e64978a26011f68d0c51`, `write_gates.lpr` `44e2799178fd6c21762195ca1f1d89b850439a9b19661a8029813475afa18b14`.

## §3 PK-only INSERT toplu yazma

**Değişiklikler (`377b8ee`):** `IVdbBatchFlatNew` (IVdbBackend'e dokunmadan), `TPkOrdCache` StoreGen, `FastLiteralInsert` skipExists/pkMono/tampon yeniden kullanımı, lazy FlatSet, heap Bloom filtresi ve `BatchPutWithOld` kova hızlı yolu, `PageInsertKVFast`, checkpoint pending imaj tekrar yazımını atlama.

**Ölçümler/kanıtlar:**
- 5M `bulk_pkonly` chunk1m Profil A (Win i386, 1 rep): VDB ~3.23s vs SQLite ~2.48s (~1.30×); checksum eşleşti.
- WSL x86_64'te 500K/1M tek-tx ve chunk1m 1M zamanlama sonuçlarında p50/p95 1.5× hedefi karşılanmadı (1M `bulk_pkonly` doğruluk/reopen testi ön-fix bozuktu; post-fix 3/3 PASS, ancak hız hedefi hâlâ karşılanmadı); 5M/10M tek-tx WAL sert sınırı nedeniyle (`175296324 > 67108864`, `TVdbPageEngine.DoCommit`) başarısız oldu.
- Win i386'da 5M/10M tek-tx ve 10M chunk1m `EOutOfMemory` (rc=217) ile sonuçlandı.
- Bu hedefler karşılanmadığı için §3 kabulü WSL x86_64 ve Windows i386 için tam PASS değildir; WAL/dayanıklılık sınırları gevşetilmedi.

## §4 Range DELETE disk indeks pruning (~)

**Değişiklikler (`8ff83fa`):** PK min/max sınırlarıyla disk indeks çocuk budama, genişletilmiş iç çocuk sınır hücreleri, `DeletePkRangeNode` hızlı Int64 aralık filtresi, kısmi tüm-silmede canlı indekse doğrudan uygulama, `FastDeletePkRange` m≥256 doğrudan ham aralık silme, §2 stale/retire semantiği tam silmede korunur.

**Resmi Profil A 30 rep/5 warmup oranları (VDB/SQLite p50 / p95 / p99):**

| Workload | p50 | p95 | p99 | gate_3x |
|---|---:|---:|---:|---|
| `range_delete_500` | 1.335 | 1.245 | 4.516 | PASS |
| `range_delete_idx_500` | **1.559** | 0.513 | 0.533 | PASS |
| `range_delete_10k` | 1.475 | **1.601** | 1.176 | PASS |
| `range_delete_idx_10k` | 0.653 | 0.403 | 0.383 | PASS |
| `range_delete_100k` | 1.192 | 1.649 | 1.621 | PASS |
| `range_delete_idx_100k` | 0.421 | 0.442 | 0.629 | PASS |

Tüm checksum'lar SQLite ile eşleşti. `range_delete_idx_500` p50 (1.559×) ve `range_delete_10k` p95 (1.601×) 1.5× hedefini kaçırdı; bu başarısızlık kabul edilmedi ve raporlandı. Sınır testi 22/22 PASS (genişletilmiş test 32/0 PASS).

## §5 Point DELETE transaction

**Değişiklikler (`3656c33`):** İkincil indeksi olmayan ve FK referansı bulunmayan tablolarda `Delete` satır değerlerini çözmeden/şifresini açmadan `ReadRowPkOnlyT` ile varlık/başlık/PK/kolon sınırı doğrular; hash çakışması korunur; indeks/FK varsa tam yol ve `CheckRestrict`/`IdxDelRow` çalışır. `s.FastDml := True` denemesi fayda vermediği için geri alındı.

**Resmi Profil A 30 rep/5 warmup:**
- `point_delete_tx`: VDB p50 2028us / SQLite 1659us = **1.222×** (≤1.25 hedefi PASS); p95 0.470×, p99 0.454×; checksum eşleşti; gate_3x PASS.
- `point_delete` autocommit p50 1.083×.
- `tests/s31_point_delete/s31_point_delete.lpr`: 614 PASS / 0 FAIL (1/10/100/200/1000 silme; 0/1/2/4 ikincil indeks; tek tx/autocommit/rollback/crash+reopen/`VerifyEx`).

## §6 Autocommit INSERT ve group commit

**Değişiklikler (`c069b0a`):**
1. `VDbBackendV3.pas`: depo nesli önbelleği `FLastStoreGen/FLastStoreGenValid`; `GetStoreGen` kilit almadan önbellekten döner; `MarkFlatBatchKnownNew` ve `CommitBatch` (`ReleaseDataWrite` sonrası `FEngCs` altında `TryReadGen`) önbelleği günceller. Ölçülen gen çağrısı maliyeti ~5.6us → ~0.1us; PkOrd ipucu toplamı ~7.5us → ~2.1us.
2. `VDbTable.pas`: `PrepareDiskIdxCommit` kirli indeks yoksa kilit altında hızlı çıkar; `FastLiteralInsert` autocommit yolunda `BeginBatchDml` varlık taramasından önce çağrılır (`bi=1`; hata halinde `AbortBatch`), böylece monoton PK hızlı yolu ve PkOrd ipuçları kullanılabilir. Her INSERT kendi transaction'ı ve ayrı fsync'i olarak kalır; açık işlem davranışı değişmez.

**Önce (baseline, 10 rep/2 warmup, `build/s31/s6/out_before/write_gates_summary.csv`):**
- 10K VDB p50 3,977,328us vs SQLite 3,564,321us = 1.116×.
- 100K VDB p50 39,688,596us vs SQLite 35,759,091us = 1.110×.

**Sonra (resmi 30 rep/5 warmup, `build/s31/s6/out_final2/write_gates_summary.csv`):**
- 10K VDB p50 3,899,548us p95/p99 3,955,444/3,958,925 min 3,755,375 max 3,958,925; SQLite p50 3,567,885us p95/p99 3,616,947/3,631,524; oranlar **1.093 / 1.094 / 1.090** PASS; checksum 183744563453323003 eşleşti. fsync 10000, WAL 41,808,644 bayt, checkpoint 4, await_us 3,168,727.
- 100K VDB p50 39,073,446us p95/p99 39,248,685/39,288,463 min 38,441,592 max 39,288,463; SQLite p50 36,170,450us p95/p99 36,318,130/36,379,667; oranlar **1.080 / 1.081 / 1.080** PASS; checksum 5772200516085585595 eşleşti. fsync 100000, WAL 418,353,980 bayt, checkpoint 49, await_us 31,846,508.
- Profil ayrıştırması (400 op scratch `prof4`): ELAPSED ~395us/op; fsync/AwaitDurable ~304–316us/op; `CommitNoSync/DoCommit` ~20us/op; FastLiteralInsert toplam ~41us (parse ~0.3, meta/begin ~0.7, ins ~0.1, commit ~40us); dış SQL/executor wrapper ~15–17us. Tek writer'da fsync baskın olduğu için kalan optimizasyonlar bu raporda iddia edilmedi.

**Group commit matrisi (`tests/s30_group_commit`, tek paylaşılan engine, N yazar thread):** Win `build/s31/s6/gc/matrix_win.txt` ve WSL `build/s31/s6/gc/matrix_wsl.txt`: 1/2/4/8/16/32 yazar × 1K/10K tx tümü PASS, failed=0, reopen `VerifyEx(vmFull)` + count PASS. Win 32w/10K: ok=320000, fsync/tx=0.085, avg_group=11.7, p50_commit~545us; WSL 32w/10K: ok=320000, fsync/tx=0.229, avg_group=4.4, p50_commit~20.1ms, p95~20.8ms (WSL `AwaitDurableInner` follower 20ms bekleme kuyruğu nedeniyle yüksek kuyruk gecikmeleri; veri kaybı/yanlış başarı yok).

**Gerçek bağımsız SQL bağlantıları (`tests/s31_group_commit`, her yazar kendi backend/TVSql bağlantısı, otomatik commit INSERT, duplicate PK reddi, reopen VerifyEx):** Win 12 hücrenin tamamı PASS (`build/s31/s9/win/matrix_win.txt`): 1w/1K ok=1000 391ms 2551 tx/s; 32w/10K ok=320000 296000ms 1081 tx/s (retries=1, failed=0, dup_false_success=0). WSL'de tamamlanan hücreler PASS; tüm WSL hücrelerinin son durumu `SKILL31_TEST_MATRIX.md` içinde dürüstçe belirtilmiştir. Gerçek eşzamanlı bağlantılarda her bağlantının ayrı fsync'i olduğu için ölçek tek writer fsync maliyetiyle sınırlıdır.

## §7 64-bit ve bellek ölçeklemesi

- Windows x64 FPC bu ortamda yok → **NOT-RUN**; Windows i386 5M/10M tek-tx ve 10M chunk1m `EOutOfMemory` rc=217.
- WSL x86_64 `tests/s30_scale64` ölçümleri (`build/s31/s7/wsl/s7_results.txt`; ayrıntılı tablo `SKILL31_TEST_MATRIX.md`):
  - 1M `bulk_pkonly` tek tx: **ön-fix FAIL** (reopen `yanlis sayfa imaji` rc=217, arka plan checkpoint yarışı), **post-fix PASS** 3/3 (ELAPSED 4.43–4.64s, COMMIT 1.90–1.98s, reopen 1.47–1.54s, COUNT 1M, SUM 499,999,500,000, RSS ~348MB, DB ~33.3MB).
  - 1M `bulk_insert`: PASS; ELAPSED 10.43s, COMMIT 6.46s, FSYNCS=1, WAL_FRAMES=11872, WAL 48.87MB, RSS 465,912 KB, reopen 2.61s, verify 2.53s, DB ~48.6MB.
  - 5M `bulk_pkonly` chunk=1M: PASS; ELAPSED 40.43s, FSYNCS=5, WAL_FRAMES=42593, WAL 175.31MB, RSS 872,612 KB, reopen 10.70s, verify 10.08s, DB ~174.4MB.
  - 10M `bulk_pkonly` chunk=1M: PASS; ELAPSED 78.99s, FSYNCS=10, WAL_FRAMES=85706, WAL 352.77MB, RSS 1,510,148 KB, reopen 22.24s, verify 20.36s, DB ~351.0MB.
  - 10M `bulk_insert` chunk=1M: PASS; ELAPSED 102.09s, FSYNCS=10, WAL_FRAMES=125784, WAL 517.73MB, RSS 1,759,024 KB, reopen 30.11s, verify 27.55s, DB ~515.1MB.
  - 5M/10M `bulk_pkonly` tek tx: **FAIL** WAL sert/tampon sınırı (`175296324 > 67108864`, `268437308 > 268435456`) rc=217; WAL sınırı gevşetilmedi.
  - 10M `delete_idx` (prefill chunk=1M): **FAIL** DELETE tek tx `WAL tampon siniri asildi (268437308 > 268435456)`; prefill RSS 3,037,628 KB.
  - 10M `delete_rollback`: PASS; prefill 312.68s, RSS 6,067,940 KB, ELAPSED 135.82s, ROLLBACK 130.81s, WAL yazımı 0, reopen 25.74s, verify 23.35s, COUNT 10M, SUM eşleşti.
  - 10M `update_all` chunk=1M (10 commit): PASS; prefill 320.61s, ELAPSED 474.31s, COMMIT 362.84s, FSYNCS=10, WAL_FRAMES=125776, WAL 517.69MB, RSS 4,127,640 KB (final 4,650,016 KB), reopen 28.57s, verify 25.43s, COUNT/SUM eşleşti.
  - Dosya boyutları (`du -sb`): 10M indeksli (iki `.dix` 194 MiB + 251 MiB) toplam 980,918,272 B. Harness'ın `DB_BYTES_*` alanları 0 yazdı (ölçüm eksiği; boyutlar ayrıca ölçüldü). WSL 10M `update_all`/`delete_rollback` RSS ~4.1–6.1GB; bellek tavanı ciddi bir açık konudur.
- Kontrollü OOM/rollback testi `tests/oom/oom.lpr` (fault injection, gerçek OS OOM değil) SKILL30 `oom` kapısında Win/WSL PASS; gerçek bellek tükenmesi testi bu ortamda yapılmadı. WSL 1.8GB+ RSS ve yedek kopya/indeks temsilleri incelendi; tavanın ana kaynağı satır/indeks çalışma kümeleri ve 10M prefill/update bellek tutuşudur, bu raporda bellek optimizasyonu iddia edilmez.

## §8 Benchmark denetimi

`tests/bench_scale/write_gates.py` kaynak denetimi: Profil A `DurableOnFlush=1` ↔ SQLite `WAL+synchronous=FULL`; taze DB; aynı şema/SQL/veri; dönüşümlü sıra (rep 0 VDB önce, tek rep SQLite önce); warmup 5 + 30 ölçüm; doğrulamalar zamanlama dışında; checksum FNV-1a 64 parçalı ve sıralı; hata sayısı kaydı; VDB iç sayaçları fsync/WAL/commit/await/checkpoint kaydedilir, SQLite stdlib iç sayaçları -1/NA'dır; kaynak SHA kaydedilir. VDB lehine kanıtlanmış değişiklik yoktur. Eksikler: binary SHA otomatik kaydedilmiyor (yukarıda ayrı hesaplandı) ve SQLite fsync/WAL iç sayaçları Python sqlite3 API'sinde yoktur; Python API ile VDB native CLI çağrı farkı bilinen sınırdır.

## Komutlar

```bash
# Resmi bench derleme
build/s31/s4/build_bench.bat
# Resmi Profile A koşu
C:\Python314\python.exe -u -X utf8 tests/bench_scale/write_gates.py --profile A --vdb-exe build/s31/s4/bench/write_gates.exe --out build/s31/s6/out_final2 --workdir build/s31/s6/work_final2 --reps 30 --warmup 5 --workloads autocommit_insert --compiler FPC-i386 --vdb-platform win32/i386
# Opsiyonel hızlı koşu
write_gates.py --profile A --vdb-exe build\s31\s4\bench\write_gates.exe --out ... --workdir ... --reps 5 --warmup 1 --workloads autocommit_insert --compiler FPC-i386 --vdb-platform win32/i386
```

## Bilinen sınırlar ve açık sorunlar

- Windows x64 NOT-RUN; Win i386 5M/10M OOM; WSL x86_64 5M/10M tek-tx WAL limiti; WSL §3 500K/1M hedefleri karşılanmadı; §4 iki alt metrik 1.5×'i kaçırdı.
- §6 tek writer hedefi karşılandı; fsync/AwaitDurable tek writer maliyetinin baskın kısmıdır ve fırsatçı optimizasyonlar dayanıklılık semantiği bozulmadan sınırlıdır.
- WSL group commit testleri uzun sürer; tamamlanmayan hücreler PASS sayılmaz.
- Performans hedefleri bir bütün olarak sağlanmadığından §12 performans kararı "hedefler tam karşılandı" olamaz.


---

# SKILL32 — Performans ve Nihai Ölçüm Güncellemesi (2026-12-30)

> Yukarıdaki SKILL31 (`c069b0a` dönemi) performans bölümleri tarihsel kayıt olarak korunmuştur.
> Bu bölüm güncel kaynakla (taban HEAD `67df999f`, SKILL32 çalışma ağacı), yalnız Profile A
> (VDB `DurableOnFlush=1` ↔ SQLite `journal_mode=WAL` + `synchronous=FULL`), 30 tekrar + 5 warmup,
> dönüşümlü sıra ile alınan sonuçları içerir. Win i386 ve WSL x86_64 ayrıdır.

## Ortam / SHA

- Win i386: FPC 3.2.4-rc1 i386-win32, Windows 11, AMD Ryzen 7 7730U (16 CPU); Python 3.14.0 `sqlite3` 3.50.4.
- WSL x86_64: FPC 3.2.4 x86_64-linux, Linux (WSL); ayrı ölçüm.
- Binary SHA256: `write_gates.exe` (Win) `141a45846eced13691c4225820045de9d9046e8654284ea6f449e9eeab45946d` (24,140,472 B); kaynak SHA'lar `SKILL31_SOURCE_AUDIT.md` SKILL32 bölümü ve `build\s32\sha256_final.json`.
- Windows x64: FPC `x86_64-win64` yok → **NOT-RUN**.

## §4/§5 Windows i386 resmi Profil A (30 rep + 5 warmup)

Kanıt: `build\s32\bench\bench_summary.txt`, `run_bench_final.log`, `out_deletes/`, `out_pkonly_single_small/`, `out_pkonly_single_large/`, `out_pkonly_chunk1m/`, `out_autocommit/`. Tüm tamamlanan setlerde `PROFILE_MATCH=yes`, `ERRORS=0`, COUNT/SUM/checksum eşit.

### DELETE (hedef: Range p50/p95 ≤1.5×, p99 ≤2×; Point p50 ≤1.25×, p95 ≤1.5×, p99 ≤2×)

| İş yükü | p50 vdb/sql us (×) | p95 (×) | p99 (×) | Değerlendirme |
|---|---:|---:|---:|---|
| point_delete 100K | 79909/71648 (1.115) | 90329/83193 (1.086) | 92727/90164 (1.028) | PASS |
| point_delete_tx 100K | 2225/1758 (**1.266**) | 3100/2966 (1.045) | 3623/3282 (1.104) | **FAIL** (p50 > 1.25) |
| range_delete_500 | 625/469 (1.333) | 1282/739 (**1.735**) | 3185/998 (**3.191**) | **FAIL** (p95/p99) |
| range_delete_10k | 1775/1119 (**1.586**) | 3274/1922 (**1.703**) | 3373/1936 (1.742) | **FAIL** (p50/p95) |
| range_delete_100k | 9762/7492 (1.303) | 14246/12553 (1.135) | 20940/13798 (1.518) | PASS |
| range_delete_idx_500 | 2105/1274 (**1.652**) | 2660/1990 (1.337) | 2791/2830 (0.986) | **FAIL** (p50) |
| range_delete_idx_10k | 4616/7155 (0.645) | 6316/13016 (0.485) | 8911/14100 (0.632) | PASS |
| range_delete_idx_100k | 18512/44221 (0.419) | 32648/87677 (0.372) | 56238/349967 (0.161) | PASS |

### PK-only INSERT (hedef: 1M p50/p95 ≤1.5×, p99 ≤2×; 100K/500K/1M/5M/10M tek tx ve chunk=1M ayrı)

| İş yükü | N | p50 (×) | p95 (×) | p99 (×) | Değerlendirme |
|---|---:|---:|---:|---:|---|
| bulk_pkonly tek tx | 100K | 56836/47011 (1.209) | 65929/82009 (0.804) | 87140/86638 (1.006) | PASS (hedef yalnız 1M) |
| bulk_pkonly tek tx | 500K | 358644/299692 (1.197) | 477468/349047 (1.368) | 529482/417315 (1.269) | PASS |
| bulk_pkonly tek tx | 1M | 757648/595347 (1.273) | 1030725/625232 (**1.649**) | 1064349/803344 (1.325) | **FAIL** (p95 > 1.5) |
| bulk_pkonly tek tx | 5M | rc=217 OOM (0/30 VDB) | — | — | **FAIL/INCOMPLETE** |
| bulk_pkonly tek tx | 10M | rc=217 OOM (0/30 VDB) | — | — | **FAIL/INCOMPLETE** |
| bulk_pkonly_chunk1m | 100K | 52542/43052 (1.220) | 55335/44577 (1.241) | 56820/45143 (1.259) | PASS |
| bulk_pkonly_chunk1m | 500K | 280177/243175 (1.152) | 286932/247884 (1.158) | 360012/248809 (1.447) | PASS |
| bulk_pkonly_chunk1m | 1M | 609906/491735 (1.240) | 622894/505054 (1.233) | 627143/509686 (1.230) | PASS |
| bulk_pkonly_chunk1m | 5M/10M | rc=217 OOM (0/30 VDB) | — | — | **FAIL/INCOMPLETE** |

- Chunk=1M her commit ayrı tx olduğundan tek tx benchmark'ı ile eşdeğer değildir; ayrı raporlandı.
- 5M/10M VDB rep/warmup tümü `rc=217 EOutOfMemory`; SQLite 30/30 tamamlandı; `ERROR=INCOMPLETE bulk_pkonly N=5000000 vdb=0/30 sqlite=30/30`.

### Autocommit (§6 tek yazar, hedef p50 ≤1.1×)

| İş yükü | p50 (×) | p95 (×) | p99 (×) | Değerlendirme |
|---|---:|---:|---:|---|
| autocommit_insert 10K | 3698898/3506436 (1.055) | 3736222/3595606 (1.039) | 3755403/3596556 (1.044) | PASS |
| autocommit_insert 100K | 38568458/36131693 (1.067) | 38901051/36416094 (1.068) | 38920942/36491075 (1.067) | PASS |

- Çok-yazarlı autocommit (paylaşılan engine, `s30_group_commit`) Win ve WSL sonuçları `SKILL31_MULTI_SESSION_REPORT.md` SKILL32 bölümündedir; tek yazarda fsync/tx=1.0, avg_group=1.0 (yapay gruplama yok).

## §4/§5 WSL x86_64 resmi Profil A

WSL x86_64'te 30 tekrar + 5 warmup ile koşulan setler (hepsi `RC=0`, `reps=30/30`, COUNT/SUM/checksum eşit; kanıt `build/s32/bench_wsl_runs/chain.log` ve `{deletes,pkonly_small,pkonly_1m,chunk1m,autocommit10k}/out/write_gates_summary.csv`):

- Ortam: FPC 3.2.4 x86_64-linux, WSL2 Linux 6.6.87.2, AMD Ryzen 7 7730U (16 CPU); Python 3.10.12 `sqlite3` **3.37.2** (Windows SQLite 3.50.4'ten farklı sürüm — karşılaştırma bu farkla sınırlıdır).
- `write_gates_meta.json`: head `67df999f...`, compiler `FPC 3.2.4 x86_64-linux`, platform `Linux;python=3.10.12;sqlite=3.37.2;vdb=linux/x86_64`, order alternating, profile A.

### WSL DELETE (hedef: Range p50/p95 ≤1.5×, p99 ≤2×; Point p50 ≤1.25×, p95 ≤1.5×, p99 ≤2×)

| İş yükü | p50 (×) | p95 (×) | p99 (×) | Değerlendirme |
|---|---:|---:|---:|---|
| point_delete 100K | 1.562 | 1.528 | 1.568 | **FAIL** (p50/p95) |
| point_delete_tx 100K | 1.051 | 1.191 | 0.782 | PASS |
| range_delete_500 | 1.451 | 1.348 | 1.264 | PASS |
| range_delete_10k | 1.908 | 1.713 | 1.973 | **FAIL** (p50/p95) |
| range_delete_100k | 2.024 | 2.081 | 2.042 | **FAIL** (p50/p95/p99) |
| range_delete_idx_500 | 2.617 | 2.755 | 2.937 | **FAIL** (p50/p95/p99) |
| range_delete_idx_10k | 1.041 | 1.021 | 1.024 | PASS |
| range_delete_idx_100k | 0.473 | 0.479 | 0.470 | PASS |

### WSL PK-only INSERT ve chunk=1M (hedef 1M: p50/p95 ≤1.5×, p99 ≤2×)

| İş yükü | N | p50 (×) | p95 (×) | p99 (×) | Değerlendirme |
|---|---:|---:|---:|---:|---|
| bulk_pkonly tek tx | 100K | 2.624 | 2.572 | 2.554 | PASS (hedef yalnız 1M; bilgi) |
| bulk_pkonly tek tx | 500K | 1.681 | 1.692 | 1.692 | PASS (hedef yalnız 1M; bilgi) |
| bulk_pkonly tek tx | 1M | 1.714 | 1.720 | 1.864 | **FAIL** (p50/p95) |
| bulk_pkonly tek tx | 5M/10M | — | — | — | **NOT-RUN** (WSL varsayılan WAL limiti/256 MB tampon tavanı; benchmark koşulmadı) |
| bulk_pkonly_chunk1m | 100K | 2.649 | 2.641 | 2.727 | PASS (hedef yalnız 1M; bilgi) |
| bulk_pkonly_chunk1m | 500K | 1.696 | 1.693 | 1.704 | PASS (hedef yalnız 1M; bilgi) |
| bulk_pkonly_chunk1m | 1M | 1.708 | 1.676 | 1.723 | **FAIL** (p50/p95) |
| bulk_pkonly_chunk1m | 5M/10M | — | — | — | **NOT-RUN** (WAL limiti) |

- 1M tek tx WSL: VDB p50 3,598,923 us / SQLite 2,099,873 us; WAL yazımı 33,450,752 B, 8127 çerçeve, fsync=1, checkpoint 0. 1M chunk1m: VDB 3,582,971 us / SQLite 2,098,073 us.
- 5M/10M WSL benchmark NOT-RUN'dır; `s30_scale64` kanıtı 5M tek tx'in varsayılan 64 MB WAL limitinde `ecLimit`, 10M tek tx'in 256 MB tampon tavanında reddedildiğini gösterir (bkz. §3).

### WSL Autocommit (hedef p50 ≤1.1×)

| İş yükü | p50 (×) | p95 (×) | p99 (×) | Değerlendirme |
|---|---:|---:|---:|---|
| autocommit_insert 10K | 1.653 | 1.663 | 1.649 | **FAIL** (p50 > 1.1) |
| autocommit_insert 100K | — | — | — | **NOT-RUN** |

- WSL 10K autocommit: VDB p50 26,752,383 us / SQLite 16,182,468 us; fsync=10000, WAL 8,267,364 B, 10109 çerçeve, checkpoint 1 (302 ms).

## §4 WSL x86_64 1M PK-only darboğaz profili

- `s32_mem_profile` 1M pkonly tek tx (WSL): OP_ELAPSED 5.40 s; OP_COMMIT_US 2.24 s; CHECKPOINT_US 1.50 s; REOPEN_US 1.52 s; VERIFY_US 1.61 s; ORACLE_US 2.49 s (komut satırı toplamı ayrı ölçülür; çakışan kısımlar vardır). chunk=100k: OP_COMMIT_US 0.19 s, elapsed 4.37 s, checkpoint 1.49 s, reopen 1.57 s, verify 1.47 s → tek tx'te commit+sıkıştırma (WAL 33.5 MB, 8127 çerçeve) tek tx'te 2.24 s, chunk'lıda 0.19 s; tek tx farkı ~2 s.
- `s30_scale64` WSL pk1m_nowal: ELAPSED 4.52 s, COMMIT 1.94 s, FSYNCS=1, WAL_FRAMES=8127 (WAL ~33.3 MB), REOPEN 1.48 s, VERIFY 1.56 s, RSS 347,944 KB. Keşif: WAL/commit ve disk I/O (WSL 9p) baskın; heap 143 MB, indeks 37.75 MB, Bloom kaydı index_mem içinde; parser/PK/heap kova/Bloom için ayrı ayrıştırma yapılmadı — toplam içi residual (elapsed − commit − checkpoint) ~2.2–3.0 s arasındadır; bu bileşenlerin tek tek süreleri ölçülmedi (NOT-RUN/ölçülmedi olarak belirtilir).
- Win i386 1M: OP_ELAPSED 1.21 s, OP_COMMIT_US 252 ms, checkpoint 86 ms, reopen 231 ms, verify 295 ms, oracle 262 ms → WSL'de commit (2.24 s), checkpoint (1.50 s), reopen (1.52 s) ve verify (1.61 s) belirgin şekilde yavaş; disk/fsync/9p gecikmesi ana darboğaz.

## §3 büyük tx sonuçları (özet)

- Design B: 64 MB WAL/tx limiti (`VDB_WAL_MAX_BYTES`), `ecLimit` ret, otomatik bölme yok; 256 MB WAL tampon sert tavanı (`VDB_WAL_BUF_MAX`). Ayrıntı `SKILL31_SOURCE_AUDIT.md` SKILL32 bölümü.
- WSL: 5M tek tx varsayılan limitte `WAL boyu siniri asildi (175296324 > 67108864)` rc=217; `nowalcap` ile 5M tek tx PASS; 10M tek tx `WAL tampon siniri asildi (268437308 > 268435456)` rc=217; 10M chunk=1M PK-only/indeksli UPDATE PASS; 10M indeksli DELETE tek tx tampon sınırı rc=217; 10M update_all RSS 4.13 GB.
- Win i386: 2M pkonly tek tx `EOutOfMemory` rc=217; 5M/10M tek tx ve chunk1m OOM rc=217.

## Bilinen sınırlar

- Windows x64 NOT-RUN; Win i386 ve WSL x86_64 sonuçları karıştırılmadı.
- Win resmi benchmark'ta DELETE hedefleri (point_delete_tx p50, range_delete_500 p95/p99, range_delete_10k p50/p95, range_delete_idx_500 p50) ve 1M PK-only p95 hedefi aşıldı; 5M/10M OOM. Performans hedefleri bir bütün olarak karşılanmadı.
- WSL resmi benchmark için 30 rep tüm workload seti tamamlanamadı; tamamlananlar aşağıda/tabloda, tamamlanmayanlar NOT-RUN'dur (aşağıdaki bölüm).
- Ölçüm yalnız bu makinededir; garanti değildir.

# SKILL33 — G Benchmark Denetimi ve İstatistikler (2026-12-31)

> Yukarıdaki SKILL31/SKILL32 performans kayıtları tarihsel olarak korunmuştur. Bu bölüm
> SKILL33 A–G kaynak durumunu, benchmark kimliğini ve ham ölçümlerden üretilen tam
> istatistikleri ekler.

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


## Yöntem ve veri kalitesi

- Resmi benchmark: `tests/bench_scale/write_gates.py` (Profil A, dönüşümlü sıra, her rep taze DB, 5 warmup + 30 ölçüm, iki motor aynı süreçte sıralı). Tüm koşularda `ERRORS=0`, `PROFILE_MATCH=yes`, `REPS_MIN_OK=yes`.
- `p50/p95/p99` ham `elapsed_us` değerlerinden `sorted[round((n-1)*p/100)]` ile yeniden hesaplandı ve `write_gates_summary.csv` ile tüm hücrelerde eşleşti (`build/s33/G/bench_audit.py`, `bench_audit.json`). `min`, `max`, `mean`, `std` (örnek, n−1) aynı ham ölçümlerden hesaplandı; n=30, fail=0, warmup=5 tablolarda ayrıca görünür.
- Oran = VDB / SQLite; `gate` runner'ın 3× güvenlik kapısıdır, SKILL33 D hedeflerinin (p50 ≤1.10×, p95 ≤1.20×, p99 ≤1.25×) yerine geçmez. D hedef değerlendirmesi `build/s33/change_D.md` içindedir.
- **Aykırı değerler açık:** Win `point_delete` VDB p99 312,055 us (p50 77,272; max 312,055; std 42,811) tek aykırı tekrarla 3.896×; WSL `autocommit_insert` 10K VDB p99 47,927,146 us; WSL `range_delete_500` SQLite p99 16,783 us (p50 3,809); WSL `bulk_pkonly_chunk1m` 1M'de her iki motorda geniş kuyruk (SQLite max 10,720,697; VDB max 17,687,231).
- **Ham dosya provenance:** Win D baseline ham dosyaları (`bench_win_runs/deletes/out`) ezilmiş, yalnız `build/s33/D_all_baseline.txt` özeti var. Win C pkonly/chunk ham dosyaları (`bench_win_runs/pkonly_small|pkonly_1m|chunk1m/out`, mtime 06:33–06:45, HEAD `e59ce2c`) `change_C.md` (mtime 03:01) değerleriyle uyuşmuyor; aşağıdaki tablolar mevcut ham dosyalardan üretilmiştir, tarihsel C rapor değerleri doğrulanamaz (provenance açığı). WSL D baseline (`bench_wsl_runs/deletes/out`) korunmuştur.
- **WSL compiler düzeltmesi:** metadata `FPC 3.2.4 x86_64-linux` yazar; gerçek build logu `FPC 3.2.2+dfsg-9ubuntu1` (Windows: `3.2.4-rc1` i386). Eski SKILL32/C metinlerindeki 3.2.4 ifadesi bu nedenle yanlıştır.
- Windows i386 (SQLite 3.50.4) ve WSL x86_64 (SQLite 3.37.2) tabloları ayrıdır; Windows x64 NOT-RUN. 5M/10M Profil A benchmark'ları WAL limiti/tampon tavanı nedeniyle NOT-RUN.

## C aşaması ham ölçüm istatistikleri (produksiyon kodu değişmedi)

### Windows i386 — C autocommit (small) (`bench_win_runs\autocommit_small\out`)

HEAD metadata: `0ed6029a37f4f3248c85fac31efbe422a2fea92d`; compiler metadata: `FPC 3.2.4 i386`; platform: `Windows;python=3.14.0;sqlite=3.50.4;vdb=win32/i386`; durability: `vdb_durable=1;sqlite_wal_sync=FULL`; order: `alternating`; ERRORS=0; REPS/WARMUP=30/5; PROFILE_MATCH=yes; REPS_MIN_OK=yes.

| İş yükü | N | Motor | n | fail | p50 us | p95 us | p99 us | min us | max us | mean us | std us | Oran p50/p95/p99 | gate | tx |
|---|---:|---|---:|---:|---:|---:|---:|---:|---:|---:|---:|---|---|---|
| autocommit_insert | 10000 | sqlite | 30 | 0 | 3522358 | 3629422 | 3668027 | 3431502 | 3668027 | 3533846.3 | 55605.1 | // |  | autocommit_10000 |
| autocommit_insert | 10000 | vdb | 30 | 0 | 3761897 | 3899836 | 4018050 | 3694179 | 4018050 | 3776614.3 | 71585.4 | 1.068/1.075/1.095 | PASS | autocommit_10000 |
| autocommit_insert | 100000 | sqlite | 30 | 0 | 35639146 | 42141223 | 43020307 | 33597983 | 43020307 | 37043265.7 | 2658436.1 | // |  | autocommit_100000 |
| autocommit_insert | 100000 | vdb | 30 | 0 | 42132925 | 48110825 | 50215257 | 38796254 | 50215257 | 42884491.1 | 3189591.7 | 1.182/1.142/1.167 | PASS | autocommit_100000 |

### Windows i386 — C PK-only (100K/500K) (`bench_win_runs\pkonly_small\out`)

HEAD metadata: `e59ce2cb932d94cc255e5a826ca06bf82a70c5d0`; compiler metadata: `FPC 3.2.4 i386`; platform: `Windows;python=3.14.0;sqlite=3.50.4;vdb=win32/i386`; durability: `vdb_durable=1;sqlite_wal_sync=FULL`; order: `alternating`; ERRORS=0; REPS/WARMUP=30/5; PROFILE_MATCH=yes; REPS_MIN_OK=yes.

| İş yükü | N | Motor | n | fail | p50 us | p95 us | p99 us | min us | max us | mean us | std us | Oran p50/p95/p99 | gate | tx |
|---|---:|---|---:|---:|---:|---:|---:|---:|---:|---:|---:|---|---|---|
| bulk_pkonly | 100000 | sqlite | 30 | 0 | 42631 | 44112 | 44293 | 42030 | 44293 | 42834.3 | 661.7 | // |  | single_tx |
| bulk_pkonly | 100000 | vdb | 30 | 0 | 53067 | 58488 | 64534 | 51535 | 64534 | 53838.2 | 2509.3 | 1.245/1.326/1.457 | PASS | single_tx |
| bulk_pkonly | 500000 | sqlite | 30 | 0 | 241077 | 261988 | 266386 | 233598 | 266386 | 242099.8 | 6651.2 | // |  | single_tx |
| bulk_pkonly | 500000 | vdb | 30 | 0 | 278094 | 286998 | 288970 | 273496 | 288970 | 279574.8 | 3736.7 | 1.154/1.095/1.085 | PASS | single_tx |

### Windows i386 — C PK-only 1M (`bench_win_runs\pkonly_1m\out`)

HEAD metadata: `e59ce2cb932d94cc255e5a826ca06bf82a70c5d0`; compiler metadata: `FPC 3.2.4 i386`; platform: `Windows;python=3.14.0;sqlite=3.50.4;vdb=win32/i386`; durability: `vdb_durable=1;sqlite_wal_sync=FULL`; order: `alternating`; ERRORS=0; REPS/WARMUP=30/5; PROFILE_MATCH=yes; REPS_MIN_OK=yes.

| İş yükü | N | Motor | n | fail | p50 us | p95 us | p99 us | min us | max us | mean us | std us | Oran p50/p95/p99 | gate | tx |
|---|---:|---|---:|---:|---:|---:|---:|---:|---:|---:|---:|---|---|---|
| bulk_pkonly | 1000000 | sqlite | 30 | 0 | 483961 | 494835 | 509907 | 473264 | 509907 | 486043.3 | 7478.2 | // |  | single_tx |
| bulk_pkonly | 1000000 | vdb | 30 | 0 | 607521 | 622630 | 693993 | 600658 | 693993 | 611268.6 | 16342.3 | 1.255/1.258/1.361 | PASS | single_tx |

### Windows i386 — C chunk=1M (`bench_win_runs\chunk1m\out`)

HEAD metadata: `e59ce2cb932d94cc255e5a826ca06bf82a70c5d0`; compiler metadata: `FPC 3.2.4 i386`; platform: `Windows;python=3.14.0;sqlite=3.50.4;vdb=win32/i386`; durability: `vdb_durable=1;sqlite_wal_sync=FULL`; order: `alternating`; ERRORS=0; REPS/WARMUP=30/5; PROFILE_MATCH=yes; REPS_MIN_OK=yes.

| İş yükü | N | Motor | n | fail | p50 us | p95 us | p99 us | min us | max us | mean us | std us | Oran p50/p95/p99 | gate | tx |
|---|---:|---|---:|---:|---:|---:|---:|---:|---:|---:|---:|---|---|---|
| bulk_pkonly_chunk1m | 100000 | sqlite | 30 | 0 | 43488 | 47422 | 48451 | 41971 | 48451 | 43911.5 | 1519.3 | // |  | chunks_1m_1 |
| bulk_pkonly_chunk1m | 100000 | vdb | 30 | 0 | 53384 | 56923 | 57936 | 51784 | 57936 | 53774.6 | 1550.9 | 1.228/1.2/1.196 | PASS | chunks_1m_1 |
| bulk_pkonly_chunk1m | 500000 | sqlite | 30 | 0 | 243489 | 250622 | 281812 | 235334 | 281812 | 244769.5 | 8040.3 | // |  | chunks_1m_1 |
| bulk_pkonly_chunk1m | 500000 | vdb | 30 | 0 | 287416 | 297109 | 336367 | 280309 | 336367 | 288398 | 9899.2 | 1.18/1.185/1.194 | PASS | chunks_1m_1 |
| bulk_pkonly_chunk1m | 1000000 | sqlite | 30 | 0 | 491837 | 513377 | 519925 | 480835 | 519925 | 493214.9 | 9163.2 | // |  | chunks_1m_1 |
| bulk_pkonly_chunk1m | 1000000 | vdb | 30 | 0 | 612023 | 637790 | 651361 | 604636 | 651361 | 615813.7 | 10229.9 | 1.244/1.242/1.253 | PASS | chunks_1m_1 |

### Windows i386 — D final (deletes_final) (`bench_win_runs\deletes_final\out`)

HEAD metadata: `e59ce2cb932d94cc255e5a826ca06bf82a70c5d0`; compiler metadata: `FPC 3.2.4 i386`; platform: `Windows;python=3.14.0;sqlite=3.50.4;vdb=win32/i386`; durability: `vdb_durable=1;sqlite_wal_sync=FULL`; order: `alternating`; ERRORS=0; REPS/WARMUP=30/5; PROFILE_MATCH=yes; REPS_MIN_OK=yes.

| İş yükü | N | Motor | n | fail | p50 us | p95 us | p99 us | min us | max us | mean us | std us | Oran p50/p95/p99 | gate | tx |
|---|---:|---|---:|---:|---:|---:|---:|---:|---:|---:|---:|---|---|---|
| point_delete | 100000 | sqlite | 30 | 0 | 71053 | 79833 | 80099 | 66766 | 80099 | 71590.7 | 2989.3 | // |  | autocommit_200 |
| point_delete | 100000 | vdb | 30 | 0 | 77272 | 89489 | 312055 | 72775 | 312055 | 86453.0 | 42811.1 | 1.088/1.121/3.896 | PASS | autocommit_200 |
| point_delete_tx | 100000 | sqlite | 30 | 0 | 1651 | 2018 | 2183 | 1584 | 2183 | 1718.2 | 144.0 | // |  | single_tx |
| point_delete_tx | 100000 | vdb | 30 | 0 | 2117 | 2204 | 2218 | 2079 | 2218 | 2131.1 | 37.5 | 1.282/1.092/1.016 | PASS | single_tx |
| range_delete_100k | 100000 | sqlite | 30 | 0 | 6980 | 7472 | 8127 | 6749 | 8127 | 7041.1 | 288.2 | // |  | single_tx |
| range_delete_100k | 100000 | vdb | 30 | 0 | 9022 | 9541 | 9546 | 8798 | 9546 | 9089.7 | 239.9 | 1.293/1.277/1.175 | PASS | single_tx |
| range_delete_10k | 100000 | sqlite | 30 | 0 | 1058 | 1386 | 1434 | 1027 | 1434 | 1110 | 108.6 | // |  | single_tx |
| range_delete_10k | 100000 | vdb | 30 | 0 | 1662 | 1809 | 1905 | 1596 | 1905 | 1681 | 77.1 | 1.571/1.305/1.328 | PASS | single_tx |
| range_delete_500 | 100000 | sqlite | 30 | 0 | 455 | 600 | 995 | 389 | 995 | 476.5 | 107.8 | // |  | single_tx |
| range_delete_500 | 100000 | vdb | 30 | 0 | 550 | 672 | 826 | 520 | 826 | 569.4 | 62.3 | 1.209/1.12/0.83 | PASS | single_tx |
| range_delete_idx_100k | 100000 | sqlite | 30 | 0 | 38091 | 39229 | 39256 | 37132 | 39256 | 38039.8 | 535.5 | // |  | single_tx |
| range_delete_idx_100k | 100000 | vdb | 30 | 0 | 16796 | 18016 | 20067 | 16198 | 20067 | 16984.6 | 700.7 | 0.441/0.459/0.511 | PASS | single_tx |
| range_delete_idx_10k | 100000 | sqlite | 30 | 0 | 6388 | 6968 | 7401 | 6243 | 7401 | 6476.1 | 252.9 | // |  | single_tx |
| range_delete_idx_10k | 100000 | vdb | 30 | 0 | 4329 | 4639 | 4750 | 4058 | 4750 | 4348.7 | 180.5 | 0.678/0.666/0.642 | PASS | single_tx |
| range_delete_idx_500 | 100000 | sqlite | 30 | 0 | 1244 | 1790 | 1948 | 1163 | 1948 | 1289.3 | 172.0 | // |  | single_tx |
| range_delete_idx_500 | 100000 | vdb | 30 | 0 | 1989 | 2314 | 2388 | 1674 | 2388 | 2021.7 | 160.3 | 1.599/1.293/1.226 | PASS | single_tx |

### WSL x86_64 — C autocommit 10K (`bench_wsl_runs\autocommit10k\out`)

HEAD metadata: `0ed6029a37f4f3248c85fac31efbe422a2fea92d`; compiler metadata: `FPC 3.2.4 x86_64-linux`; platform: `Linux;python=3.10.12;sqlite=3.37.2;vdb=linux/x86_64`; durability: `vdb_durable=1;sqlite_wal_sync=FULL`; order: `alternating`; ERRORS=0; REPS/WARMUP=30/5; PROFILE_MATCH=yes; REPS_MIN_OK=yes.

| İş yükü | N | Motor | n | fail | p50 us | p95 us | p99 us | min us | max us | mean us | std us | Oran p50/p95/p99 | gate | tx |
|---|---:|---|---:|---:|---:|---:|---:|---:|---:|---:|---:|---|---|---|
| autocommit_insert | 10000 | sqlite | 30 | 0 | 18125409 | 18932164 | 19011456 | 16035189 | 19011456 | 18181692.6 | 497112.7 | // |  | autocommit_10000 |
| autocommit_insert | 10000 | vdb | 30 | 0 | 30142283 | 31703083 | 47927146 | 29809443 | 47927146 | 30923996.5 | 3250426.0 | 1.663/1.675/2.521 | PASS | autocommit_10000 |

### WSL x86_64 — C PK-only (100K/500K) (`bench_wsl_runs\pkonly_small\out`)

HEAD metadata: `0ed6029a37f4f3248c85fac31efbe422a2fea92d`; compiler metadata: `FPC 3.2.4 x86_64-linux`; platform: `Linux;python=3.10.12;sqlite=3.37.2;vdb=linux/x86_64`; durability: `vdb_durable=1;sqlite_wal_sync=FULL`; order: `alternating`; ERRORS=0; REPS/WARMUP=30/5; PROFILE_MATCH=yes; REPS_MIN_OK=yes.

| İş yükü | N | Motor | n | fail | p50 us | p95 us | p99 us | min us | max us | mean us | std us | Oran p50/p95/p99 | gate | tx |
|---|---:|---|---:|---:|---:|---:|---:|---:|---:|---:|---:|---|---|---|
| bulk_pkonly | 100000 | sqlite | 30 | 0 | 148465 | 159495 | 162275 | 144164 | 162275 | 149518 | 4683.1 | // |  | single_tx |
| bulk_pkonly | 100000 | vdb | 30 | 0 | 391013 | 435567 | 444760 | 377007 | 444760 | 395542.2 | 16158.3 | 2.634/2.731/2.741 | PASS | single_tx |
| bulk_pkonly | 500000 | sqlite | 30 | 0 | 1467931 | 1595100 | 1628133 | 1430087 | 1628133 | 1496235.3 | 57022.4 | // |  | single_tx |
| bulk_pkonly | 500000 | vdb | 30 | 0 | 2581467 | 2722108 | 2758186 | 2492066 | 2758186 | 2595019.0 | 75981.2 | 1.759/1.707/1.694 | PASS | single_tx |

### WSL x86_64 — C PK-only 1M (`bench_wsl_runs\pkonly_1m\out`)

HEAD metadata: `0ed6029a37f4f3248c85fac31efbe422a2fea92d`; compiler metadata: `FPC 3.2.4 x86_64-linux`; platform: `Linux;python=3.10.12;sqlite=3.37.2;vdb=linux/x86_64`; durability: `vdb_durable=1;sqlite_wal_sync=FULL`; order: `alternating`; ERRORS=0; REPS/WARMUP=30/5; PROFILE_MATCH=yes; REPS_MIN_OK=yes.

| İş yükü | N | Motor | n | fail | p50 us | p95 us | p99 us | min us | max us | mean us | std us | Oran p50/p95/p99 | gate | tx |
|---|---:|---|---:|---:|---:|---:|---:|---:|---:|---:|---:|---|---|---|
| bulk_pkonly | 1000000 | sqlite | 30 | 0 | 2376271 | 3101622 | 3582225 | 2316960 | 3582225 | 2525392.4 | 308241.0 | // |  | single_tx |
| bulk_pkonly | 1000000 | vdb | 30 | 0 | 4094645 | 5596883 | 5710553 | 3991264 | 5710553 | 4316354.6 | 520248.8 | 1.723/1.805/1.594 | PASS | single_tx |

### WSL x86_64 — C chunk=1M (`bench_wsl_runs\chunk1m\out`)

HEAD metadata: `0ed6029a37f4f3248c85fac31efbe422a2fea92d`; compiler metadata: `FPC 3.2.4 x86_64-linux`; platform: `Linux;python=3.10.12;sqlite=3.37.2;vdb=linux/x86_64`; durability: `vdb_durable=1;sqlite_wal_sync=FULL`; order: `alternating`; ERRORS=0; REPS/WARMUP=30/5; PROFILE_MATCH=yes; REPS_MIN_OK=yes.

| İş yükü | N | Motor | n | fail | p50 us | p95 us | p99 us | min us | max us | mean us | std us | Oran p50/p95/p99 | gate | tx |
|---|---:|---|---:|---:|---:|---:|---:|---:|---:|---:|---:|---|---|---|
| bulk_pkonly_chunk1m | 100000 | sqlite | 30 | 0 | 150323 | 155370 | 160902 | 146326 | 160902 | 151217.9 | 2972.5 | // |  | chunks_1m_1 |
| bulk_pkonly_chunk1m | 100000 | vdb | 30 | 0 | 387541 | 396674 | 397318 | 379834 | 397318 | 388336.4 | 5269.4 | 2.578/2.553/2.469 | PASS | chunks_1m_1 |
| bulk_pkonly_chunk1m | 500000 | sqlite | 30 | 0 | 1184204 | 1918607 | 2060693 | 1164253 | 2060693 | 1276958.2 | 215985.5 | // |  | chunks_1m_1 |
| bulk_pkonly_chunk1m | 500000 | vdb | 30 | 0 | 2016695 | 2863538 | 5922936 | 1924099 | 5922936 | 2218945.5 | 732606.1 | 1.703/1.493/2.874 | PASS | chunks_1m_1 |
| bulk_pkonly_chunk1m | 1000000 | sqlite | 30 | 0 | 2379290 | 10325659 | 10720697 | 2352446 | 10720697 | 3222716.5 | 2408611.9 | // |  | chunks_1m_1 |
| bulk_pkonly_chunk1m | 1000000 | vdb | 30 | 0 | 4088707 | 16912260 | 17687231 | 4008001 | 17687231 | 5456295.7 | 3966511.6 | 1.718/1.638/1.65 | PASS | chunks_1m_1 |

### WSL x86_64 — D son (deletes_D1) (`bench_wsl_runs\deletes_D1\out`)

HEAD metadata: `e59ce2cb932d94cc255e5a826ca06bf82a70c5d0`; compiler metadata: `FPC 3.2.4 x86_64-linux`; platform: `Linux;python=3.10.12;sqlite=3.37.2;vdb=linux/x86_64`; durability: `vdb_durable=1;sqlite_wal_sync=FULL`; order: `alternating`; ERRORS=0; REPS/WARMUP=30/5; PROFILE_MATCH=yes; REPS_MIN_OK=yes.

| İş yükü | N | Motor | n | fail | p50 us | p95 us | p99 us | min us | max us | mean us | std us | Oran p50/p95/p99 | gate | tx |
|---|---:|---|---:|---:|---:|---:|---:|---:|---:|---:|---:|---|---|---|
| point_delete | 100000 | sqlite | 30 | 0 | 373990 | 385040 | 386849 | 348329 | 386849 | 370373.5 | 12178.4 | // |  | autocommit_200 |
| point_delete | 100000 | vdb | 30 | 0 | 585880 | 614343 | 623490 | 537118 | 623490 | 580097 | 20391.3 | 1.567/1.596/1.612 | PASS | autocommit_200 |
| point_delete_tx | 100000 | sqlite | 30 | 0 | 5686 | 6262 | 6351 | 5220 | 6351 | 5681.9 | 225.7 | // |  | single_tx |
| point_delete_tx | 100000 | vdb | 30 | 0 | 5827 | 6244 | 6396 | 5441 | 6396 | 5846.1 | 235.6 | 1.025/0.997/1.007 | PASS | single_tx |
| range_delete_100k | 100000 | sqlite | 30 | 0 | 117414 | 119919 | 120199 | 107757 | 120199 | 116233.9 | 3617.0 | // |  | single_tx |
| range_delete_100k | 100000 | vdb | 30 | 0 | 239606 | 252214 | 255552 | 217814 | 255552 | 237884.3 | 11017.5 | 2.041/2.103/2.126 | PASS | single_tx |
| range_delete_10k | 100000 | sqlite | 30 | 0 | 20225 | 21038 | 21056 | 18499 | 21056 | 20110.0 | 661.2 | // |  | single_tx |
| range_delete_10k | 100000 | vdb | 30 | 0 | 39024 | 40830 | 41972 | 35724 | 41972 | 38698.2 | 1526.9 | 1.929/1.941/1.993 | PASS | single_tx |
| range_delete_500 | 100000 | sqlite | 30 | 0 | 3809 | 4840 | 16783 | 3555 | 16783 | 4296.0 | 2370.1 | // |  | single_tx |
| range_delete_500 | 100000 | vdb | 30 | 0 | 5634 | 6424 | 6618 | 5072 | 6618 | 5743.4 | 400.3 | 1.479/1.327/0.394 | PASS | single_tx |
| range_delete_idx_100k | 100000 | sqlite | 30 | 0 | 589194 | 604035 | 612154 | 571799 | 612154 | 590041.8 | 8107.6 | // |  | single_tx |
| range_delete_idx_100k | 100000 | vdb | 30 | 0 | 276175 | 286135 | 287959 | 253668 | 287959 | 273443.2 | 10240.0 | 0.469/0.474/0.47 | PASS | single_tx |
| range_delete_idx_10k | 100000 | sqlite | 30 | 0 | 68594 | 72188 | 77482 | 50587 | 77482 | 67352.0 | 4602.1 | // |  | single_tx |
| range_delete_idx_10k | 100000 | vdb | 30 | 0 | 69497 | 77819 | 77900 | 61726 | 77900 | 69715.3 | 3841.8 | 1.013/1.078/1.005 | PASS | single_tx |
| range_delete_idx_500 | 100000 | sqlite | 30 | 0 | 12901 | 13445 | 13475 | 11613 | 13475 | 12755.6 | 521.7 | // |  | single_tx |
| range_delete_idx_500 | 100000 | vdb | 30 | 0 | 33696 | 43804 | 58230 | 28471 | 58230 | 35107.7 | 5359.3 | 2.612/3.258/4.321 | PASS | single_tx |

### WSL x86_64 — D baseline (deletes) (`bench_wsl_runs\deletes\out`)

HEAD metadata: `0ed6029a37f4f3248c85fac31efbe422a2fea92d`; compiler metadata: `FPC 3.2.4 x86_64-linux`; platform: `Linux;python=3.10.12;sqlite=3.37.2;vdb=linux/x86_64`; durability: `vdb_durable=1;sqlite_wal_sync=FULL`; order: `alternating`; ERRORS=0; REPS/WARMUP=30/5; PROFILE_MATCH=yes; REPS_MIN_OK=yes.

| İş yükü | N | Motor | n | fail | p50 us | p95 us | p99 us | min us | max us | mean us | std us | Oran p50/p95/p99 | gate | tx |
|---|---:|---|---:|---:|---:|---:|---:|---:|---:|---:|---:|---|---|---|
| point_delete | 100000 | sqlite | 30 | 0 | 459341 | 531800 | 573225 | 409337 | 573225 | 470909.8 | 35645.2 | // |  | autocommit_200 |
| point_delete | 100000 | vdb | 30 | 0 | 711483 | 838594 | 894125 | 655584 | 894125 | 736792.9 | 54315.2 | 1.549/1.577/1.56 | PASS | autocommit_200 |
| point_delete_tx | 100000 | sqlite | 30 | 0 | 6710 | 9274 | 11441 | 5625 | 11441 | 6963.4 | 1180.0 | // |  | single_tx |
| point_delete_tx | 100000 | vdb | 30 | 0 | 7360 | 9264 | 9913 | 6141 | 9913 | 7480.8 | 958.1 | 1.097/0.999/0.866 | PASS | single_tx |
| range_delete_100k | 100000 | sqlite | 30 | 0 | 144823 | 164335 | 188623 | 131501 | 188623 | 145913.0 | 9800.6 | // |  | single_tx |
| range_delete_100k | 100000 | vdb | 30 | 0 | 288111 | 349395 | 351418 | 278136 | 351418 | 293951.1 | 17573.4 | 1.989/2.126/1.863 | PASS | single_tx |
| range_delete_10k | 100000 | sqlite | 30 | 0 | 24717 | 28900 | 30848 | 21414 | 30848 | 24904.3 | 2189.0 | // |  | single_tx |
| range_delete_10k | 100000 | vdb | 30 | 0 | 48163 | 64052 | 70618 | 43275 | 70618 | 49135.4 | 5782.4 | 1.949/2.216/2.289 | PASS | single_tx |
| range_delete_500 | 100000 | sqlite | 30 | 0 | 4467 | 6151 | 6786 | 3777 | 6786 | 4752 | 821.0 | // |  | single_tx |
| range_delete_500 | 100000 | vdb | 30 | 0 | 6833 | 11426 | 13053 | 5560 | 13053 | 7595.8 | 1834.7 | 1.53/1.858/1.924 | PASS | single_tx |
| range_delete_idx_100k | 100000 | sqlite | 30 | 0 | 565614 | 663306 | 667189 | 557394 | 667189 | 576447.4 | 27196.8 | // |  | single_tx |
| range_delete_idx_100k | 100000 | vdb | 30 | 0 | 267503 | 282249 | 316861 | 262117 | 316861 | 270357.1 | 10159.8 | 0.473/0.426/0.475 | PASS | single_tx |
| range_delete_idx_10k | 100000 | sqlite | 30 | 0 | 66659 | 86054 | 87845 | 63747 | 87845 | 72086.7 | 8512.3 | // |  | single_tx |
| range_delete_idx_10k | 100000 | vdb | 30 | 0 | 66870 | 88998 | 90266 | 64222 | 90266 | 72323.3 | 8763.9 | 1.003/1.034/1.028 | PASS | single_tx |
| range_delete_idx_500 | 100000 | sqlite | 30 | 0 | 14183 | 17218 | 23727 | 13063 | 23727 | 14886.3 | 1950.7 | // |  | single_tx |
| range_delete_idx_500 | 100000 | vdb | 30 | 0 | 36567 | 41274 | 44288 | 32365 | 44288 | 36890.2 | 2817.1 | 2.578/2.397/1.867 | PASS | single_tx |


## D aşaması ve D baseline (DELETE) özeti

- D final Win (`deletes_final`) ve WSL (`deletes_D1`) tabloları yukarıda tam istatistiklerle yer alır; WSL baseline (`deletes`) da tam istatistiklerle yer alır. D hedefleri tam karşılanmamıştır: Win'de `point_delete_tx` p50 1.282×, `range_delete_10k` p50 1.571×, `range_delete_idx_500` p50 1.599×; WSL'de `point_delete` p50 1.567×, `range_delete_500` 1.479×, `range_delete_10k` 1.929×, `range_delete_100k` 2.041×, `range_delete_idx_500` 2.612× hedef dışıdır. `range_delete_idx_10k` WSL 1.013× ve `range_delete_idx_100k` WSL 0.469× hedef içidir. Tüm hücrelerde veri oracle/COUNT/SUM/checksum ve runner gate PASS'tir.
- D kaynak değişikliği `VDbPageStore.pas` Unix `pread` WSL'de mutlak p50 kazancı sağlamıştır (baseline → D son: `point_delete` 711,483 → 585,880 us; `range_delete_10k` 48,163 → 39,024 us; `range_delete_100k` 288,111 → 239,606 us); Win D koşuları dirty ağaçta yapılmış olsa da Windows `pread` dalı derlenmez. D ayrıntıları ve kök nedenleri `build/s33/change_D.md` içindedir.
- Win D baseline ham ölçümleri ezildiği için bu raporda Win D baseline min/max/mean/std tablosu yoktur; yalnız özet oranlar `build/s33/D_all_baseline.txt` ve `change_D.md` içinde korunur. Bu, G3/G4 kapsamında açık bir izlenebilirlik sorunudur.
---

# SKILL33 — H Performans Regression Karşılaştırması (2026-12-31)

> Önceki SKILL31/SKILL32/SKILL33-G kayıtları tarihsel olarak korunmuştur. Bu ek H4'ün SKILL32 ↔ SKILL33 (C/D) aynı Profil A karşılaştırmasını ve H5 performans kararını ekler.

Kod durumu: HEAD `8779d05703852a43c903b3f72f5381799e1b38e4` (`8779d05`); A `2ba797f`, F `ae78ecc`, B/E `e59ce2c`, D `8779d05`. H'de üretim kodu değiştirilmedi; `VDbExecutor.pas` kullanıcı CRLF değişikliği dokunulmadı. Tüm H testleri Win32/i386 ve WSL x86_64'te taze derlenip koşuldu; Windows x64 FPC yok → NOT-RUN. Rapor: `build/s33/H/change_H.md`.

## H4 karşılaştırması (oran = VDB/SQLite, küçük iyi; 30 tekrar + 5 warmup, alternating)

SKILL32 Win binary SHA256 `141a4584...`; güncel C/D `ERRORS=0`, `PROFILE_MATCH=yes`, gate PASS. Tam istatistikler `build/s33/G/stats_tables.md`; H raporu `build/s33/H/change_H.md` §4 H4.

### Windows i386

| İş yükü | SKILL32 p50/p95/p99 | Güncel p50/p95/p99 | Sonuç |
|---|---|---|---|
| DELETE point 100K | 1.115/1.086/1.028 PASS | 1.088/1.121/3.896 FAIL p99 | p99 tek aykırı 312 ms |
| DELETE point_tx 100K | 1.266/1.045/1.104 FAIL p50 | 1.282/1.092/1.016 FAIL p50 | p50 oranı kötü (VDB 2225→2117 us; SQLite daha hızlı) |
| DELETE range_500 | 1.333/1.735/3.191 FAIL | 1.209/1.120/0.830 PASS | iyileşme |
| DELETE range_10k | 1.586/1.703/1.742 FAIL | 1.571/1.305/1.328 FAIL p50 | p50 hâlâ hedef üstü |
| DELETE range_100k | 1.303/1.135/1.518 PASS | 1.293/1.277/1.175 PASS | p95 oranı kötü |
| DELETE idx_500 | 1.652/1.337/0.986 FAIL p50 | 1.599/1.293/1.226 FAIL p50 | hâlâ hedef üstü |
| DELETE idx_10k | 0.645/0.485/0.632 PASS | 0.678/0.666/0.642 PASS | oranlar kötüleşti |
| DELETE idx_100k | 0.419/0.372/0.161 PASS | 0.441/0.459/0.511 PASS | oranlar kötüleşti |
| PK 100K | 1.209/0.804/1.006 | 1.245/1.326/1.457 | oranlar kötü |
| PK 500K | 1.197/1.368/1.269 | 1.154/1.095/1.085 | iyileşme |
| PK 1M | 1.273/1.649/1.325 FAIL p95 | 1.255/1.258/1.361 PASS | p95 hedefi kapandı; p99 oranı hafif kötü |
| PK 5M/10M | FAIL OOM | NOT-RUN (resmi) | PASS değil |
| chunk 100K | 1.220/1.241/1.259 | 1.228/1.200/1.196 | p50 hafif kötü |
| chunk 500K | 1.152/1.158/1.447 | 1.180/1.185/1.194 | p50/p95 kötü |
| chunk 1M | 1.240/1.233/1.230 | 1.244/1.242/1.253 | hafif kötü |
| autocommit 10K | 1.055/1.039/1.044 PASS | 1.068/1.075/1.095 PASS | hafif kötü, hedefte |
| autocommit 100K | 1.067/1.068/1.067 PASS | 1.182/1.142/1.167 FAIL p50 | VDB ~%9.2 yavaş, SQLite ~%1.4 hızlı; C'de üretim değişikliği yok |

### WSL x86_64

| İş yükü | SKILL32 p50/p95/p99 | Güncel p50/p95/p99 | Sonuç |
|---|---|---|---|
| DELETE point 100K | 1.562/1.528/1.568 FAIL | 1.567/1.596/1.612 FAIL | hafif kötü |
| DELETE point_tx 100K | 1.051/1.191/0.782 PASS | 1.025/0.997/1.007 PASS | p50/p95 iyi, p99 kötü |
| DELETE range_500 | 1.451/1.348/1.264 PASS | 1.479/1.327/0.394 PASS | p50 hafif kötü |
| DELETE range_10k | 1.908/1.713/1.973 FAIL | 1.929/1.941/1.993 FAIL | hafif kötü |
| DELETE range_100k | 2.024/2.081/2.042 FAIL | 2.041/2.103/2.126 FAIL | hafif kötü |
| DELETE idx_500 | 2.617/2.755/2.937 FAIL | 2.612/3.258/4.321 FAIL | p95/p99 kötü |
| DELETE idx_10k | 1.041/1.021/1.024 PASS | 1.013/1.078/1.005 PASS | p95 kötü |
| DELETE idx_100k | 0.473/0.479/0.470 PASS | 0.469/0.474/0.470 PASS | hafif iyi |
| PK 100K | 2.624/2.572/2.554 | 2.634/2.731/2.741 | kötü |
| PK 500K | 1.681/1.692/1.692 | 1.759/1.707/1.694 | p50/p95 kötü |
| PK 1M | 1.714/1.720/1.864 FAIL p50/p95 | 1.723/1.805/1.594 FAIL p50/p95 | p50/p95 kötü, p99 iyi |
| chunk 100K | 2.649/2.641/2.727 | 2.578/2.553/2.469 | iyileşme |
| chunk 500K | 1.696/1.693/1.704 | 1.703/1.493/2.874 | p99 varyans/aykırı |
| chunk 1M | 1.708/1.676/1.723 FAIL p50/p95 | 1.718/1.638/1.650 FAIL p50 | p95/p99 iyi, p50 hâlâ üstü |
| autocommit 10K | 1.653/1.663/1.649 FAIL | 1.663/1.675/2.521 FAIL | p99 aykırı |
| PK/chunk 5M/10M | NOT-RUN | NOT-RUN | PASS değil |
| autocommit 100K | NOT-RUN | NOT-RUN | PASS değil |

- D `pread` WSL baseline→final p50 VDB: point 711,483→585,880 (-17.7%), point_tx 7,360→5,827 (-20.8%), range_500 6,833→5,634 (-17.5%), range_10k 48,163→39,024 (-19.0%), range_100k 288,111→239,606 (-16.8%), idx_500 36,567→33,696 (-7.9%), idx_10k 66,870→69,497 (+3.9% yavaş), idx_100k 267,503→276,175 (+3.2% yavaş). Win D baseline ham verisi kayıp olduğundan Win baseline→final mutlak fark hesaplanamadı.
- **UPDATE performansı:** Profil A UPDATE benchmark'ı SKILL32 ve SKILL33'te yok → **NOT-RUN**; UPDATE doğruluğu PASS.
- **H5 performans kararı:** INSERT **CONDITIONALLY READY** (Win 1M hedefi PASS; WSL 1M/chunk1M p50/p95 FAIL; Win autocommit 100K ve WSL 10K FAIL; 5M/10M NOT-RUN; darboğazlar açıklandı); DELETE **CONDITIONALLY READY** (Win/WSL birçok hücre hedef üstü, tüm gate PASS, fsync/heap/indeks darboğazları açıklandı); UPDATE **NOT-RUN**.



---

# SKILL33 — H-x64 Windows x64 Profil A Temel Ölçümleri (2026-12-31)

> Önceki SKILL31/SKILL32/SKILL33-G/SKILL33-H kayıtları tarihsel olarak korunmuştur. SKILL32'de Windows x64 sonucu yoktu; bu bölüm x64 için yeni Profil A temelini ekler (regresyon karşılaştırması değildir).

Kod durumu: HEAD `5e5ac835096d14b9e5eda5a490fa3ef0f26df3b2` (`5e5ac83`); çalışma ağacında kullanıcı `VDbExecutor.pas` CRLF değişikliği var (dokunulmadı, stage edilmedi). Windows x64 FPC bulundu: `C:\lazarus\fpc\3.2.4\bin\i386-win32\ppcx64.exe`, banner `Free Pascal Compiler version 3.2.2 [2026/02/20] for x86_64`, `Target OS: Win64 for x64`; RTL için `-FuC:\lazarus\fpc\3.2.4\units\x86_64-win64` ve `...\*` verildi. Ayrıntı: `build/s33/H/x64_report.md`; build özeti `build/s33/H/x64_build_summary.json`; test logları `build/s33/H/x64_gates.log`, `x64_oracle/run.log`, `x64_wtl/run.log`; benchmark `build/s33/H/x64_bench/runs/*/out/`.

## H4 x64 — Profil A, 30 tekrar + 5 warmup, alternating (oran = VDB/SQLite; küçük iyi)

| İş yükü | N | VDB p50/p95/p99 us | SQLite p50/p95/p99 us | Oran p50/p95/p99 | gate |
|---|---:|---:|---:|---|---|
| autocommit_insert | 10000 | 3749313/3845112/3846885 | 3511661/3606656/3695629 | 1.068/1.066/1.041 | PASS |
| bulk_pkonly | 100000 | 56137/58535/60458 | 42399/43116/43633 | 1.324/1.358/1.386 | PASS |
| bulk_pkonly | 500000 | 290032/316012/318272 | 242689/248791/258979 | 1.195/1.270/1.229 | PASS |
| bulk_pkonly | 1000000 | 638586/663411/711859 | 485396/494961/500310 | 1.316/1.340/1.423 | PASS |
| bulk_pkonly_chunk1m | 100000 | 56184/57898/58529 | 42836/45008/45819 | 1.312/1.286/1.277 | PASS |
| bulk_pkonly_chunk1m | 500000 | 293823/338674/442721 | 241672/252798/265969 | 1.216/1.340/1.665 | PASS |
| bulk_pkonly_chunk1m | 1000000 | 640547/660380/668326 | 491081/500095/505855 | 1.304/1.321/1.321 | PASS |
| point_delete | 100000 | 80239/90949/91266 | 70212/75983/79560 | 1.143/1.197/1.147 | PASS |
| point_delete_tx | 100000 | 2724/2996/3057 | 1651/2013/2298 | 1.650/1.488/1.330 | PASS |
| range_delete_500 | 100000 | 599/1114/1152 | 425/486/599 | 1.409/2.292/1.923 | PASS |
| range_delete_10k | 100000 | 2079/3049/3215 | 1079/1274/1356 | 1.927/2.393/2.371 | PASS |
| range_delete_100k | 100000 | 10901/11606/13523 | 6980/7606/8707 | 1.562/1.526/1.553 | PASS |
| range_delete_idx_500 | 100000 | 2269/2571/2596 | 1292/2476/2485 | 1.756/1.038/1.045 | PASS |
| range_delete_idx_10k | 100000 | 4785/5466/6388 | 6336/6754/7186 | 0.755/0.809/0.889 | PASS |
| range_delete_idx_100k | 100000 | 19317/20451/20688 | 38283/40647/41534 | 0.505/0.503/0.498 | PASS |

- x64 `autocommit_insert 100K` resmi 30+5 **NOT-RUN**; x64 `5M/10M` Profil A **NOT-RUN**; UPDATE performans benchmark'ı **NOT-RUN**.
- x64'te SKILL32 karşılaştırma tabanı olmadığından "hızlanma/yavaşlama" iddiası yapılmaz; temel ölçüm olarak raporlanır. DELETE oranları birçok iş yükünde Win i386'dakine benzer şekilde hedef üstüdür; PK-only 1M p50/p95/p99 1.316/1.340/1.423'tür. Genel H4/H5 kararı değişmez: **CONDITIONALLY READY**.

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
