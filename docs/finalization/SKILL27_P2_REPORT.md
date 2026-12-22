# SKILL27 P2 — Range UPDATE sayfa-içi INT yaması ve konum ipuçları

> **Durum:** P2 tamamlandı; kaynak değişiklikleri ve bu rapor `origin main`'e push edildi. P3'e geçiş için P2 doğrulama kapıları yeşil.
> **Kapsam:** SKILL27 §3 P2 zorunlu testleri, §10 UPDATE 10K/100K hedefleri, §11 regresyon ve tam 112-kapı süiti, §12 ölçüm tablosu. P3/P4/P5/P6/P7 bu raporun dışındadır.
> **Ortam:** Windows FPC 3.2.4 i386, Python 3.14.0, SQLite 3.50.4; WSL ayrı raporlanır.

## 1. Sonuç özeti

| Hedef | Profil A (durable=1 / FULL) | Profil B (durable=0 / NORMAL) | Sonuç |
|---|---:|---:|---|
| UPDATE 10K p50 ≤1,5× | 1.304× (2.720 / 2.086 µs) | 1.327× (2.090 / 1.575 µs) | **PASS** |
| UPDATE 10K p95 ≤1,5× | 0.871× (3.524 / 4.049 µs) | 1.357× (2.204 / 1.624 µs) | **PASS** |
| UPDATE 10K p99 ≤2,0× | 0.322× (4.582 / 14.227 µs) | 1.332× (2.229 / 1.673 µs) | **PASS** |
| UPDATE 100K p50 ≤1,5× | 1.418× (15.983 / 11.274 µs) | 1.397× (14.318 / 10.247 µs) | **PASS** |
| UPDATE 100K p95 ≤1,5× | 1.394× (17.018 / 12.211 µs) | 1.401× (14.719 / 10.505 µs) | **PASS** |
| UPDATE 100K p99 ≤2,0× | 1.438× (18.209 / 12.664 µs) | 1.396× (14.751 / 10.563 µs) | **PASS** |
| P1 bulk INSERT 100K gerilemedi (≤1,5×) | 1.355× (110.258 / 81.346 µs) | 1.350× (106.573 / 78.956 µs) | **PASS** |

- Resmi ölçüm: 1 ısınma + 30 tekrar, `ERRORS=0`, `REPS_MIN_OK=yes`, `PROFILE_MATCH=yes`; tüm checksum/count/sum/probe SQLite ile birebir aynı.
- `update_10k` ve `update_100k` her iki profilde de §10 eşiklerini sağladı; P2 öncesi (P1) oranları sırasıyla A 2.284×/2.605×, B 2.832×/3.150× idi.
- `update_indexed` / `update_unindexed` benchmark iş yükleri **BLOCKED/NOT-RUN**: `write_gates.lpr` `SetupSchema('idx')` aynı ilk kolona (`grp`) iki indeks (`ix_bench_grp`, `ix_bench_grp_val`) kurmaya çalışıyor; VDB mevcut kuralı `EVDbException: kolonda index var: grp` (rc=217) veriyor. Bu iki iş yükü PASS sayılmadı; ölçüm yapılmadı. İndeksli tablo UPDATE doğruluğu `skill25_dml` I1–I4b testleriyle (küçük veri, farklı şema) ayrıca doğrulandı.
- 1M bulk ve 10M ölçümü P2'de yapılmadı (P4/P5 kapsamı); bu rapor 1M/10M performansı iddia etmez. VDB V3 "SQLite seviyesi / production-ready" ilan edilmez.

## 2. Uygulanan değişiklikler

### 2.1 Değişen dosyalar

| Dosya | Diff (+/-) | Rol |
|---|---:|---|
| `VDbBackendApi.pas` | +40 / -0 | `TVdbRowPatchFunc` callback tipi; opsiyonel `IVdbBatchIntPatch` (`PatchIntRows`) ve `IVdbBatchLoc` (`GetLocations`) arayüzleri. `IVdbBackend`'e metot **eklenmedi**. |
| `VDbBackendV3.pas` | +281 / -124 | `PatchIntRows`; `ApplyBatch` flat-put hata/geri alma güvenliği (OOM düzeltmesi); `CommitBatch` sonrası `PkOrdFillHints` bakımı; CPUPROF geçici enstrümantasyonunun temizlenmesi. |
| `VDbPageEngine.pas` | +31 / -24 | `BatchPatchGetFlat`, `BatchLocate` yönlendirmeleri; CPUPROF temizliği. |
| `VDbPageHeap.pas` | +418 / -56 | `BatchPatchGetFlat` tek sayfa geçişinde oku+yamala; `BatchLocate`; `BatchDirFind(ARecordMarks=False)` hızlı arama (`FBatchHit`); `BatchPutWithOld` OOM/`AppendOld` geri alma güvenliği; CPUPROF temizliği. |
| `VDbTable.pas` | +568 / -53 | `TPkOrdCache` `HintPage/HintSlot`, `PkOrdFillHints`, `CanFastPkRangeDelete`, `FastUpdatePkRange`, `VdbPatchIntRow` (LEB128/zigzag INT yaması), `CreateTable` boş geçerli PK önbelleği, `FastLiteralInsert`/`PkOrdAdd` önbellek geçerlilik düzeltmeleri; CPUPROF temizliği. |
| `VDbCrc32.pas` | +26 / -3 | Slice-by-8 → slice-by-16 (bit-bit aynı sonuç; `build/s9/crc_check.lpr` → `CRC_CHECK_OK`). |
| `tests/skill25_dml/skill25_dml.lpr` | +329 / -2 | P2 §3 testleri: I1–I4b indeksli/indekssiz UPDATE, R1–R6 reopen, M1–M3 çoklu oturum/stale refresh, C1–C8 crash, CR1–CR6 eşzamanlı okuyucu/yazar. |

`VDbPageStore.pas` HEAD'deki `{$IFDEF CPUPROF}` bloklarına dokunulmadı (derleme dışı korumalı, P2 diff'i değil).

### 2.2 Yeni algoritma ve kaldırılan iş

1. **Tek sayfa geçişi:** Eski yol `BatchGetFlat` (sayfa oku + flat buffer kopyala) → ifade motorunda INT hesapla → `BatchPutFlat` (aynı sayfayı yeniden bul, satırı yeniden kodla, PutWithOld/undo/log). Yeni yol `IVdbBatchIntPatch.PatchIntRows` ile `FEng.BatchPatchGetFlat` üzerinden aynı sayfa geçişinde satırı okuyup `VdbPatchIntRow` callback'iyle yamalıyor ve sonucu mevcut flat write-set'e (`FlatPut`) bağlıyor. `ApplyBatch` mevcut `BatchPutWithOld` + undo/tag/log yolunu kullanmaya devam ediyor; durability/WAL/rollback semantiği değişmedi.
2. **Satır kodlama:** `VdbPatchIntRow` yalnız Ext satırlarını hızlı işler; `[FF FF][tablo][pkLen=0][pkIdx+1][kolonSayisi]` taraması ve tek bayt uzunluk kodlarıyla INT değerini LEB128/zigzag çözer; yeni boyut aynıysa tek `Move` + kod/yük yazımı. Legacy/uyumsuz satırda `False` → eski `BatchGetFlat`+`BatchPutFlat` yoluna düşer.
3. **Konum ipuçları:** `TPkOrdCache.HintPage/HintSlot`, commit sonrası `PkOrdFillHints` ile `IVdbBatchLoc.GetLocations` (`BatchDirFind ARecordMarks`) üzerinden doldurulur. `FastUpdatePkRange` ipuçlarını `PatchIntRows`'a geçirir; `BatchPatchGetFlat` ipuçlu satırı sayfa/hücre anahtar doğrulamasıyla işler, tutmayan/eksikleri `FBatchMissIdx` ile `BatchDirFind`'e düşürür.
4. **Mikro-optimizasyonlar:** `FastUpdatePkRange` yerinde satır yaması; satır kilidi yokken `vals` ayırma/`CheckRangeWritableInt` atlama; `inHintPages/inHintSlots` ön ayırma; `PatchIntRows changed=n` iken dizi devralma / `changed<n` iken yerinde sıkıştırma; `FlatSetValid` bayrağı; `BatchPatchGetFlat` Buf ön tahsisi; `VdbPatchIntRow` if-zincirli encode; `ApplyBatch` flat-put tag/log son-etiket önbelleği ve `applyOld` ön boyutlandırma; `BatchDirFind(ARecordMarks=False)` `FBatchHit` paketli dizi; `TVdbKvIdxMap.AddIndices`.
5. **Kritik doğruluk düzeltmeleri:**
   - `SortBatchHeapItems(var A; ACount)` yalnız ilk `ACount` (=cnt) öğeyi sıralar; `FBatchItems` bayat kalan öğeleri sızmaz.
   - `PkOrdAdd`/`FastLiteralInsert` önbellek yoksa `Valid:=False` ile yaratır; `CreateTable` INT PK için `Valid:=True, Count:=0` boş geçerli önbellek kurar; `PkOrdInvalidateAll`/RollbackToSavepoint/RebuildIndexes/AbortBatch/ReloadSchema geçersizleştirir.
   - `CanFastPkRangeDelete` ikincil indeks varken `False` → indeksli tablo UPDATE'i generic `UpdateWhere` yolundan gider.
   - `VDbCrc32` slice-by-16 bit-bit aynı CRC32 üretir.
6. **OOM regresyonu ve düzeltmesi (kırmızı → yeşil):**
   - Bulgu: Windows tam süitinde `oom` kapısı 6 PASS / 5 FAIL (`OM5 hayalet satir yok`, `OM6 hata sonrasi yazma devam etti`, `OM7 yeniden acilis`). Kök neden: `ApplyBatch` flat-put kolunda `BatchPutWithOld` içinde `PutWithOld` satırı motora uyguladıktan sonra `AppendOld` (dizi büyütme) OOM fırlatınca `Done[i]/Inserted[i]` henüz atanmamış oluyordu; `ApplyBatch` geri alma döngüsü yalnız `putDone` true satırları geri alıyor, dış `except` te `uN` undo kayıtları üzerinden çalıştığı için satır hayalet kalıyordu.
   - Düzeltme: `BatchPutWithOld` uygulanan satırı `AppendOld`'dan **önce** `Done/Inserted` ile işaretler; `AppendOld` istisnasında satırı anında geri alır (insert → Delete, update → eski değerle PutWithOld) ve `Done/Inserted`'ı temizleyip hatayı yükseltir. `AppendOld` büyüme koşulu `OldUsed + ALen > Length(OldBuf)` olarak düzeltildi. `ApplyBatch` `BatchPutWithOld` çağrısını `try/except` içine alıp `RevertFlatPutDone` ile `putDone` satırlarını geri alır; flat yolda istisna sonrası `FTagCountsValid := False` ile türetilmiş etiket sayaçları geçersiz kılınır. Undo kayıtları etiket işlemlerinden önce yazılır.
   - Sonuç: `build/s9/oom_fix` → `OOM_BUILD_RC=0`, `OOM_RUN_RC=0`, `OM5` satır=260 beklenen=260, `OM6` satır=270, `OM6b/OM7` PASS; tam süitte `oom` 9 PASS / 0 FAIL.

### 2.3 Geri alınan / başarısız denemeler

- `PrepareBatchOrder` eşiği `n<16384` denemesi yavaşlattı → geri alındı (`if (n < 128) or (cap < 64) then Exit` korunuyor).
- CPUPROF alt sayaç analizi geçiciydi; üretim kaynağından temizlendi (normal derleme etkilenmiyordu).

## 3. Performans (§12 önce/sonra, 1 ısınma + 30 tekrar)

Önce = P1 sonu (`77ce89e`, `build/s9/skill26_p1_A/_B`); sonra = P2 final (`build/s9/skill27_p2_A_final2/_B_final2`). Oran = VDB p50 / SQLite p50. Tüm satırlarda `ERRORS=0`, `REPS_MIN_OK=yes`, `PROFILE_MATCH=yes`; checksum/count/sum/probe SQLite ile eşit.

### 3.1 Profil A (`DurableOnFlush=1` ↔ WAL+FULL)

| İş yükü | Önce VDB p50 µs (oran) | Önce p95 / p99 µs | Sonra VDB p50 µs | SQLite p50 µs | Sonra oran | Sonra p95 / p99 µs | Sonra p95 / p99 oran | Rows/sec (p50) | WAL bytes / frames (p50) | fsync (adet / µs p50) | Checkpoint | DB bytes |
|---|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|
| update_10k | 5.707 (2.284×) | 17.334 / 18.245 | **2.720** | 2.086 | **1.304×** | 3.524 / 4.582 | 0.871 / 0.322 | 3.676.471 | 481.592 / 117 | 1 / 528 | 0 | 4.796.416 |
| update_100k | 39.915 (2.605×) | 41.219 / 60.485 | **15.983** | 11.274 | **1.418×** | 17.018 / 18.209 | 1.394 / 1.438 | 6.256.648 | 3.194.036 / 776 | 1 / 1.664 | 0 | 4.796.416 |
| bulk_insert 100K | 137.219 (1.287×) | 152.097 / 154.679 | **110.258** | 81.346 | **1.355×** | 138.254 / 140.365 | 1.699 / 1.720 | 906.964 | 4.762.232 / 1.157 | 1 / 3.551 | 0 | 4.796.416 |

Ek sayaçlar (p50): `update_10k commit_us=429`, `update_100k commit_us=4.016`, `bulk_insert commit_us=5.710`, `wal_bytes_file=5.256.172` (update_10k) / `7.968.616` (update_100k) / `4.774.580` (bulk). `update_10k` min=2.561, max=4.582 µs.

### 3.2 Profil B (`DurableOnFlush=0` ↔ WAL+NORMAL)

| İş yükü | Önce VDB p50 µs (oran) | Önce p95 / p99 µs | Sonra VDB p50 µs | SQLite p50 µs | Sonra oran | Sonra p95 / p99 µs | Sonra p95 / p99 oran | Rows/sec (p50) | WAL bytes / frames (p50) | fsync (adet / µs p50) | Checkpoint | DB bytes |
|---|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|
| update_10k | 5.689 (2.832×) | 6.017 / 7.307 | **2.090** | 1.575 | **1.327×** | 2.204 / 2.229 | 1.357 / 1.332 | 4.784.689 | 481.592 / 117 | 0 / 0 | 0 | 4.796.416 |
| update_100k | 41.458 (3.150×) | 38.580 / 44.130 | **14.318** | 10.247 | **1.397×** | 14.719 / 14.751 | 1.401 / 1.396 | 6.984.216 | 3.194.036 / 776 | 0 / 0 | 0 | 4.796.416 |
| bulk_insert 100K | 136.190 (1.444×) | 150.841 / 195.662 | **106.573** | 78.956 | **1.350×** | 108.001 / 109.250 | 1.337 / 1.346 | 938.324 | 4.762.232 / 1.157 | 0 / 0 | 0 | 4.796.416 |

Ek sayaçlar (p50): `update_10k commit_us=420`, `update_100k commit_us=4.075`, `bulk_insert commit_us=5.742`, `wal_bytes_file=4.096` (B profilinde commit sonrası WAL pencere dosyası; yazılan byte/frame yukarıdaki gibi).

### 3.3 Ara koşu ve gürültü notu

- Konum ipucu + CRC değişikliklerinden önceki P2 ara koşusu (`build/s9/skill27_p2_A/_B`): A update_10k 4.795 µs (2.325×), update_100k 21.999 µs (1.946×); B update_10k 2.955 µs (1.891×), update_100k 19.655 µs (1.907×). Final koşu bu ara sonuçlara göre de belirgin iyileşme gösterdi.
- P1 `bulk_insert` sonucu P2'de gerilemedi; Profil A 137.219 → 110.258 µs, Profil B 136.190 → 106.573 µs. (Eski P2 ara koşusundaki B 99.348 µs değeri ile final 106.573 µs arasındaki fark koşu gürültüsü olarak değerlendirildi; her iki koşu da ≤1,5× hedefinin altında.)
- **RAM:** `write_gates` aracında RSS alanı yoktur; benchmark matrisinde RAM ölçülmedi. Ayrı tek koşu (`build/s9/s27_ram_p2.ps1`, Windows `PeakWorkingSet64`, `build/s9/ram_p2/`): update_10k ve update_100k, d=1/d=0 tüm durumlarda tepe çalışma kümesi **~68,6–68,7 MB**. SQLite RAM'i ölçülmedi; bu değer benchmark matrisinin parçası değildir.
- Checkpoint maliyeti bu iş yüklerinde 0'dır (100K satırlık tablo WAL eşiğini aşmıyor); PASS hesabından dışlanan bir checkpoint maliyeti yoktur.

### 3.4 Ölçüm komutları ve loglar

```
C:\Python314\python.exe tests\bench_scale\write_gates.py --profile A --vdb-exe D:\veritabani\build\s9\write_gates\write_gates.exe --out D:\veritabani\build\s9\skill27_p2_A_final2 --reps 30 --warmup 1 --workloads update_10k,update_100k,bulk_insert --sizes 100000 --tag P2_A_final2
C:\Python314\python.exe tests\bench_scale\write_gates.py --profile B --vdb-exe D:\veritabani\build\s9\write_gates\write_gates.exe --out D:\veritabani\build\s9\skill27_p2_B_final2 --reps 30 --warmup 1 --workloads update_10k,update_100k,bulk_insert --sizes 100000 --tag P2_B_final2
```
(Wrapper: `build/s9/s27_bench.sh`; loglar `build/s9/s27_bench_A_final2.log`, `s27_bench_B_final2.log`; özet CSV `build/s9/skill27_p2_A_final2/write_gates_summary.csv`, `..._B_final2/write_gates_summary.csv`.)

## 4. Doğrulama ve regresyon

| Kontrol | Sonuç | Kanıt / log |
|---|---|---|
| `tests/skill25_dml` Windows | **112 PASS, 0 FAIL** | `build/s9/run_skill25_dml.sh` → `build/s9/s25dml_run.log`; P2 testleri I1–I4b, R1–R6, M1–M3, C1–C8, CR1–CR6 dahil |
| `tests/skill25_dml` WSL | **112 PASS, 0 FAIL** | `build/s9/s27_s25_wsl_run.sh` → `build/s9/s25dml_wsl_outer2.log` |
| §11 Windows hedefleri | `wal_crash` PASS, `wal_recovery` 27/0, `multi_writer` 12/0, `stale_idx` 22/0, `write_path` 20/0, `index_rollback` 53/0, `btree_integrity` 152/0, `page_integrity` 14/0, `sql_atomicity` 138/0, `freelist` 32/0, `oom` 9/0, `dirty_refresh` 5/0 | `build/s9/gates_s27_win2.log`, `build/s9/regs_s27_dirty_win/run.log` |
| §11 WSL hedefleri | aynı kapıların tümü PASS, `oom` 9/0, `dirty_refresh` 5/0 | `build/s9/gates_s27_wsl2.log`, `build/s9/regs_s27_dirty_wsl/run.log` |
| Tam 112-kapı Windows | **107 PASS, 0 FAIL, 5 SKIP, 0 BUILD FAIL, 0 MISSING** (`GATES_RC=0`, koşan kapı 107) | `build/s9/s27_gates_win2.sh` → `build/s9/gates_s27_win2.log`; SKIP: `pg_client_matrix` (gerçek istemci yok), `fixtures_openssl`, `selftest_openssl`, `tls_client`, `repl_tls` (OpenSSL DLL yok) |
| Tam 112-kapı WSL | **108 PASS, 0 FAIL, 4 SKIP** (`GATES_RC=0`, koşan kapı 108) | `build/s9/s27_run_gates_wsl2.sh` → `build/s9/gates_s27_wsl2.log`; SKIP: `pg_client_matrix`, `interop_external` (pyarrow yok), `fixtures_openssl`, `selftest_openssl` |
| CRC doğrulama | `CRC_CHECK_OK` | `build/s9/crc_check.lpr` |
| P2 §3 test eşlemesi | 10K UPDATE: B2/B4 + update_10k; 100K UPDATE: B7 + update_100k; Indeksli UPDATE: I1–I3d (I1 val, I2 rollback, I3 grp anahtar taşıma); Indekssiz UPDATE: I4/I4b; UPDATE+ROLLBACK: T2/T2b/T2c, I2b; UPDATE+SAVEPOINT/ROLLBACK TO: P1–P5d; eşzamanlı okuyucu/yazar: CR1–CR6; UPDATE sırasında crash: C5–C8 | `build/s9/s25dml_run.log` |
| Benchmark doğrulama | 3 iş yükü × 2 profil × 30 tekrar checksum/count/sum/min/max/probe eşleşti, `ERRORS=0` | `skill27_p2_A_final2/_B_final2` CSV/JSON |
| 10M / soak / ARM / macOS / 32-bit / big-endian | **NOT-RUN** | P2 kapsamı dışı; iddia yok |

## 5. SKILL27 §13 kapanış tablosu

| Alan | Sonuç |
|---|---|
| Sıra | P2 (P3→P4→P5→P6→P7 sonraki adımlar) |
| Değişen dosyalar | `VDbBackendApi.pas`, `VDbBackendV3.pas`, `VDbCrc32.pas`, `VDbPageEngine.pas`, `VDbPageHeap.pas`, `VDbTable.pas`, `tests/skill25_dml/skill25_dml.lpr`; rapor `docs/finalization/SKILL27_P2_REPORT.md` |
| Önceki p50 | A: update_10k 5.707 µs (2.284×), update_100k 39.915 µs (2.605×), bulk 100K 137.219 µs (1.287×). B: update_10k 5.689 µs (2.832×), update_100k 41.458 µs (3.150×), bulk 100K 136.190 µs (1.444×) |
| Yeni p50 | A: update_10k 2.720 µs (1.304×), update_100k 15.983 µs (1.418×), bulk 100K 110.258 µs (1.355×). B: update_10k 2.090 µs (1.327×), update_100k 14.318 µs (1.397×), bulk 100K 106.573 µs (1.350×) |
| SQLite oranı | §10 UPDATE 10K/100K tüm p50/p95/p99 hedefleri **PASS**; bulk INSERT 100K **PASS**; indexed/unindexed benchmark **BLOCKED/NOT-RUN** |
| RAM | Benchmark aracında yok; ayrı tek koşu ~68,7 MB tepe çalışma kümesi (update_10k/100k, d=0/1) |
| Checksum | update_10k `5882835119337496892`; update_100k `7428139012341109643`; bulk_insert `5772200516085585595` — SQLite ile eşit |
| Başarısız senaryolar | Geliştirme sırasında `oom` 5 FAIL (yukarıda kök neden + düzeltme); `PrepareBatchOrder` eşik denemesi geri alındı; `update_indexed`/`update_unindexed` VDB indeks kuralı nedeniyle BLOCKED |
| Regresyon | Windows 107 PASS / 0 FAIL / 5 SKIP; WSL 108 PASS / 0 FAIL / 4 SKIP; `skill25_dml` Windows ve WSL 112 PASS / 0 FAIL; `dirty_refresh` 5/0 her iki ortamda |
| Karar | **P2 PASS** (kapsam içi §10 UPDATE hedefleri + P1 bulk koruması + doğruluk/durability/regresyon kapıları). Bu, VDB V3'ün SQLite seviyesi veya production-ready olduğu anlamına gelmez. |
