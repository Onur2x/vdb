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
