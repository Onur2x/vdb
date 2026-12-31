# SKILL31 Kaynak Denetimi ve Değişiklik Özeti

## Kapsam ve yöntem

Bu rapor `VDB_V3_SKILL31.md` kapsamında VDB V3 kaynak kodunda yapılan değişiklikleri, kök nedenlerini, önce/sonra davranışını ve doğrulama kanıtlarını kaynak kodu incelemesine dayanarak özetler. Yalnızca Profil A kullanılmıştır: VDB `DurableOnFlush=1`, SQLite `journal_mode=WAL` + `synchronous=FULL`. Dayanıklılık, fsync, WAL doğrulaması, rollback, savepoint, checkpoint, kısıtlar, verifier veya recovery gevşetilmemiştir. `IVdbBackend` arayüzüne yeni metot eklenmemiş, V2 değiştirilmemiş, yeni SQL özelliği eklenmemiştir.

- Kaynak HEAD SHA: `c069b0ab009027a5840cd8af6abea27c3d899eb1` (`c069b0a`); önceki tamamlanmış adımlar `3656c33`, `8ff83fa`, `377b8ee`, `ec12b5f`, `97bb832`.
- Resmi Windows derleyici: FPC 3.2.4 i386-win32, `-MObjFPC -Scghi -O1 -g -l -vewnhibq`.
- WSL derleyici/ortam: FPC 3.2.4 x86_64-linux; SQLite 3.50.4 (Profil A karşılaştırmaları Windows i386 üzerinde).

## §1 — Çoklu oturum veri bütünlüğü

**Değişen dosyalar/fonksiyonlar (`97bb832`):**
- `VDbPageStore.pas`: VFT2 freelist trunk başlığı ve LSN alanı; `StaleOnDisk`, `Flush`, `InstallPage`, trunk/heap bayat yazma reddi; trunk başlık okuma/yazma yardımcıları.
- `VDbPageEngine.pas`: trunk LSN üretimi/doğrulaması ve commit sırasında trunk güncellemesi.
- `VDbPageWal.pas`: VFT2 trunk kayıt biçimi sabitleri.
- `VDbBackendV3.pas`, `VDbTable.pas`: yabancı commit sonrası bellek indeks damgası/etiket sayaçlarının tazelenmesi, `FlushIdxPending`/`FlushDiskIdxOnCommit` kendi commit'ini terfi ettirmesi, bayat disk tutucunun `Stale` işaretlenmesi, yabancı tazelemede `DataStamp` ilerletilmesi ve zone map önbelleğinin eski min/max ile sayfa budamaması.
- `tests/s31_multi_session/s31_multi_session.lpr` (S01–S12) ve VFT2 konumuna uyarlanan freelist/page_integrity/integrity_check/incremental_trunk testleri.

**Kök neden:** VFT1 freelist trunk sayfalarında LSN bulunmaması nedeniyle, bir oturumun kapanışı/flush'u başka bir oturumun daha yeni trunk/heap commit'ini bayat kopyayla ezebiliyordu; ayrıca yabancı commit sonrası bellek indeks damgası/zone map eski kalabiliyordu.

**Önce/sonra:** Önce çoklu oturum kapanışında freelist/trunk ve indeks tutarlılığı bozulabiliyordu; sonra VFT2 LSN ve damga tazeleme ile bayat yazma reddedilir, eski VFT1 okunur/yükseltilir. `tests/s31_multi_session` Win/WSL s2extra kapısında PASS; ayrıntı ve çıktılar `SKILL31_MULTI_SESSION_REPORT.md` ve `SKILL31_TEST_MATRIX.md` içindedir.

## §2 — Disk indeks yaşam döngüsü

**Değişen dosyalar/fonksiyonlar (`ec12b5f`):**
- `VDbTable.pas`: `TDixHolder` okuyucu referans sayımı ve güvenli retire/silme; `PersistDiskIdx` atomik `VDbReplaceFile`; `PruneDiskIdxFiles` sahipsiz `.dix/.dix.tmp` temizliği; `FDixNeedRebuild` ve `RebuildPendingDiskIdx`; damga yarışı için `PendingStamp`, `FlushDiskIdxOnCommit` guard, `BuildOneIndex` öncesi/sonrası damga kontrolü, `SetIdxSkipFromEntries` opsiyonel damga doğrulaması; `DROP INDEX` ve replace yaşam döngüsü.
- `VDbDiskIdx.pas`: `TryOpenExpect`, meta dayanıklılık/damga doğrulaması.
- `VDbSync.pas`: `VDbStreamIdentity`, `VDbReplaceFile`, `VDbOpenStreamNoFlock`.
- `tests/s31_index_lifecycle/s31_index_lifecycle.lpr` (A–F).

**Kök neden:** Açık okuyucu varken `.dix` dosyasının silinmesi/replace edilmesi ve commit damgası ile indeks oluşturma arasındaki yarış, bayat/bozuk disk indeksi bırakabiliyor; rollback veya temizlik hatası sonrası indeks heap'ten yeniden kurulmalıydı.

**Önce/sonra:** Önce aktif okur sırasında silme/replace ve damga yarışı yanlış indeks/stale dosya riski taşıyordu; sonra referans sayımı ile dosya yaşam süresi güvenli, stale/bozuk indeks kapanışta heap'ten yeniden kurulur, atomik replace ve sahipsiz dosya temizliği uygulanır. Ayrıntılar `SKILL31_INDEX_LIFECYCLE_REPORT.md` içindedir.

## §3 — PK-only INSERT toplu yazma

**Değişen dosyalar/fonksiyonlar (`377b8ee`):**
- `VDbBackendApi.pas`: yeni opsiyonel arayüz `IVdbBatchFlatNew` (`MarkFlatBatchKnownNew`, `GetStoreGen`); `IVdbBackend` değişmedi.
- `VDbBackendV3.pas`: `IVdbBatchFlatNew` uygulaması, `GetStoreGen`, `MarkFlatBatchKnownNew`, `ApplyBatch knownNew`, yazma kilidi altında stale-check atlama, lazy FlatSet (`EnsureFlatSet`/`AddIndicesRange`) ve rollback/reset tutarlılığı.
- `VDbTable.pas`: `TPkOrdCache.StoreGen/StoreGenValid`, `FastLiteralInsert` skipExists/pkMono/hızlı tampon yeniden kullanımı, `PkOrd` ipuçları.
- `VDbPageHeap.pas`, `VDbPage.pas`, `VDbPageEngine.pas`, `VDbPageStore.pas`: heap Bloom filtresi (8 bit/yuva, `FBloomDirty`, `ContainsMissing`), `BatchPutWithOld` kova yolu, reusable diziler, sıralı HintDirs/Done/Inserted, `PageInsertKVFast`, checkpoint pending imaj tekrar yazımını atlama.
- `tests/bench_scale/write_gates.lpr`, `write_gates.py`: `bulk_pkonly_chunk1m` 100K–10M ve WSL zamanlama ölçümleri.

**Kök neden:** PK-only tabloda varlık taraması, satır serileştirme ve heap kova yolu yüksek sabit maliyet ve ek kopyalar üretiyordu.

**Önce/sonra:** 1M/5M/10M hedeflerinde hızlanma ölçüldü; ancak WSL x86_64'te 500K/1M tek-tx ve chunk1m 1M p50/p95 1.5× hedefi karşılanmadı, 5M/10M tek-tx WAL sınırına takıldı; Windows i386 5M/10M tek-tx OOM (rc=217) verdi. Ölçümler ve dürüst başarısızlıklar `SKILL31_PERFORMANCE_REPORT.md` içindedir.

## §4 — Range DELETE disk indeks pruning ve sınırlar

**Değişen dosyalar/fonksiyonlar (`8ff83fa`):**
- `VDbDiskIdx.pas`: PK min/max sınırlarıyla çocuk budama; genişletilmiş iç çocuk sınır hücreleri; yaprak/iç düğüm PK sınırlarının korunması; `DeletePkRangeNode` içinde hızlı kanonik Int64 PK aralık ayrıştırma/filtreleme; yalnız daraltan silmede yaprak sınırlarının yeniden kullanımı; kısmi tüm-silme commit'lerinin canlı disk indeksine doğrudan uygulanması; tam giriş silmede §2 stale/retire semantiği.
- `VDbPageHeap.pas`: ilgili heap sınır yardımcısı.
- `VDbTable.pas`: `CommitBatch` içinde kısmi tüm-silme disk indeks commit yolu; `FastDeletePkRange` içinde m>=256 için doğrudan ham disk indeks aralık silme.

**Kök neden:** Aralık silmede disk indeksi düğümleri PK aralığı dışında da dolaşılıyor ve tam giriş silme yaşam döngüsü her kısmi silmede gereksiz maliyet üretiyordu.

**Önce/sonra:** Resmi Profil A 30 rep/5 warmup sonuçlarında çoğu senaryo gate_3x PASS ve checksum eşleşti; `range_delete_idx_500` p50 1.559× ve `range_delete_10k` p95 1.601× 1.5× hedefini kaçırdı. Sınır testleri 22/22 (sonradan genişletilmiş test 32/0) PASS. Ayrıntı `SKILL31_PERFORMANCE_REPORT.md` içindedir.

## §5 — Point DELETE transaction

**Değişen dosyalar/fonksiyonlar (`3656c33`):**
- `VDbTable.pas`: `TVTableDb.Delete` içinde, ikincil indeksi olmayan ve kendisine FK referansı bulunmayan tablolarda değer çözme/şifre çözme ve `CheckRestrict` atlanır; satır varlığı/başlık/PK/kolon sınırları `ReadRowPkOnlyT` ile doğrulanır; hash çakışması kontrolü korunur; indeks/FK varsa tam yol çalışır.
- `tests/s31_point_delete/s31_point_delete.lpr`: 1/10/100/200/1000 silme, 0/1/2/4 ikincil indeks, tek tx/autocommit/rollback/crash+reopen ve `VerifyEx` (614 PASS / 0 FAIL).

**Kök neden:** Nokta DELETE'te başlangıç satırının tüm değerlerini çözmek, indeks/FK yokken gereksiz CPU maliyeti oluşturuyordu.

**Önce/sonra:** Profil A 30 rep/5 warmup: `point_delete_tx` p50 2028/1659us = 1.222× (≤1.25 hedefi), p95 0.470×, p99 0.454×; checksum eşleşti; `point_delete` autocommit p50 1.083×. `s.FastDml := True` denemesi ölçülebilir fayda vermediği için geri alındı.

## §6 — Autocommit INSERT ve group commit

**Değişen dosyalar/fonksiyonlar (`c069b0a`):**
- `VDbBackendV3.pas`: `FLastStoreGen/FLastStoreGenValid`; `GetStoreGen` önbellekten `FEngCs` almadan döner, yoksa kilit altında gerçek nesli okur; `MarkFlatBatchKnownNew` ve `CommitBatch` (`ReleaseDataWrite` sonrası, `FEngCs` tutulurken) nesil önbelleğini günceller.
- `VDbTable.pas`: `PrepareDiskIdxCommit` `FIdxDirty.Count=0` iken `FIdxCs` altında hızlı çıkar; `FastLiteralInsert` autocommit yolunda `BeginBatchDml` varlık taramasından önce çağrılır (`bi=1`, hata halinde `AbortBatch`), açık işlemde `bi=0` davranışı değişmez. Her INSERT kendi transaction'ı ve kendi fsync'i olmaya devam eder; ardışık tek bağlantı commit'leri birleştirilmez.

**Kök neden:** `GetStoreGen` her çağrıda `FEngCs` alıp paylaşımlı dosya kilidi alıp bırakıyordu (ölçülen ~5.6us → ~0.1us); ayrıca autocommit INSERT'te varlık taraması yazma kümesi açılmadan yapıldığı için PkOrd monoton PK hızlı yolu ve ipuçları kullanılamıyordu.

**Önce/sonra:** Resmi Profil A 30 rep/5 warmup `build/s31/s6/out_final2/write_gates_summary.csv`: 10K p50 1.093×, 100K p50 1.080× (≤1.1 hedefi karşılandı), checksumler eşleşti. Profilleme: fsync/AwaitDurable ~301–304us/op baskın; kalan maliyetler SQL wrapper ~15–17us, FastLiteralInsert parse/meta/begin/ins ve CommitBatch hazırlığı. Geçici APPLPROF sayaçları commit öncesi tamamen kaldırıldı.

## §9 yeni regresyon testleri ve çalışma ağacı düzeltmeleri

Bu raporun hazırlandığı HEAD'den (`c069b0a`) sonra çalışma ağacında eklenen dosyalar/değişiklikler:
- `tests/s31_group_commit/s31_group_commit.lpr`: bağımsız SQL bağlantıları ile gerçek eşzamanlı autocommit INSERT; retry sayısı, hata oranı, duplicate PK reddi, yanlış başarı=0, reopen `VerifyEx(vmFull,True)` + count/sum/probe.
- `tests/s31_pkonly_insert/s31_pkonly_insert.lpr`: PK-only tablo doğruluğu (autocommit, çoklu VALUES, rollback, commit, duplicate, sil+ekle, negatif/büyük PK, ikincil indeksli ayrı tablo, reopen).
- `tests/s31_range_delete_boundaries/s31_range_delete_boundaries.lpr`: aralık silme sınırları (INT64 min/max, negatif/pozitif, rollback, autocommit, indeksli/indekssiz, reopen).
- `build/s31/gates31.sh` (scratch runner): yeni §9 kapılarını (multi-session, stale_idx, index_lifecycle, pkonly, range_delete_boundaries, point_delete, group_commit, s30_group_commit, checkpoint_view_consistency, disk_index_crash `heap`) birleştirir.
- `VDbPageStore.pas` (§9 veri kaybı düzeltmesi):
  - `Flush(DoSync, AForceStaleCheck)`; `DropCacheForFullRefresh` çağrısı `Flush(False, True)` yapıldı. Böylece tam tazelemede rezervasyon tutulsa bile `StaleOnDisk` kontrolü atlanmaz; bayat kirli çerçeve yeni checkpoint sayfasını ezemez.
  - `AcquireWrite` ve `AcquireWriteHold`: `FHoldDepth > 0` iken `FHoldOwner <> mevcut thread` ise rezervasyon bırakılana kadar beklenir; başka thread'in rezervasyonu iç içe giriş sayılmaz.
  - `TryAcquireWriteHold`: `FHoldDepth > 0` ve sahip başka thread ise `False` döner.
- `VDbBackendV3.pas` (§9 arka plan checkpoint yarışı):
  - `TVdbGate.TryEnter` eklendi (`FCs.TryEnter` + threadvar yığını/OnFirstEnter/OnLastLeave tutarlılığı).
  - `RunBackgroundCheckpoint` kilit sırası `FEngCs.TryEnter` → `TryAcquireWriteHold` → `AcquireDataWrite` → `Checkpoint` olacak şekilde düzeltildi; alınamayan adımda kısmi kilit bırakılıp iş ertelenir. Rezervasyon tutarken `FEngCs` beklenerek oluşan kilitlenme ve aynı store'da iki thread'in eşzamanlı checkpoint/commit çalıştırması önlendi.

**Kök neden (W=8/T=10000 veri kaybı ve §7 1M PK-only reopen bozulması):** İki yarış aynı sınıftaydı: (a) `Flush`'ta rezervasyon altında `StaleOnDisk` atlaması, (b) `FHoldDepth`'in thread sahibi kontrol edilmeden iç içe sayılması ve arka plan checkpoint'in rezervasyon tutarken `FEngCs` beklemesi. Ön-fix W=8/T=10000 koşusunda 80.000 başarılı commit sonrası reopen 79.997 satır buldu (3 kayıp); ön-fix WSL 1M `bulk_pkonly` reopen 2/3 koşuda `yanlis sayfa imaji` rc=217 verdi. Post-fix 1M PK-only 3/3 PASS; post-fix WSL W=8/T=10000 PASS (`ok=80000/80000`, failed=0, reopen VerifyEx+COUNT/SUM/SUMSEQ, 11 PASS/0 FAIL, EXITCODE=0; `build/s31/s9/wsl/w8_fixed.log`). Ayrıntı `SKILL31_TEST_MATRIX.md` ve `SKILL31_MULTI_SESSION_REPORT.md` içindedir. Post-fix tüm 15+7+10 kapı Win/WSL PASS (`build/s31/gates15_*.log`, `s2extra_*.log`, `gates31_*.log`).

## Bilinen sınırlar ve açık sorunlar

- Windows x64 FPC bu ortamda bulunmadığından Windows x64 testleri NOT-RUN'dır; WSL x86_64 ölçümleri Windows i386 sonuçlarından ayrı raporlanmalıdır.
- Windows i386 5M/10M tek-tx ve 10M chunk1m `EOutOfMemory` (rc=217); WSL x86_64 5M/10M tek-tx WAL sert sınırı (`175296324 > 67108864` / `268437308 > 268435456`), 10M `delete_idx` tek tx WAL tampon sınırı; WSL x86_64 §3 500K/1M hedefleri karşılanmadı; §4 iki senaryo 1.5× hedefini kaçırdı. §7'de 10M `delete_rollback` ve `update_all` PASS ancak RSS sırasıyla ~6.07 GB ve ~4.65 GB; `DB_BYTES_*` harness alanı 0 verdi (dosya boyutları ayrıca `du` ile ölçüldü).
- WSL group-commit matrisinde W=8/T=10000 ön-fix FAIL; diğer yüksek hücreler (W=8/T=1000, W=16/32 × 1K/10K) tamamlanmadı/NOT-RUN. Tamamlanmayan hücreler PASS sayılmaz.
- `VDB_V3_SKILL31.md` ve untracked kök raporlar commit edilmemiştir; `VDbExecutor.pas` yalnızca önceden var olan CRLF farkı nedeniyle stage edilmemiştir.
- §7 bellek/10M ölçümleri, §8 binary SHA kaydı ve WSL group-commit matrisi tamamlanma durumu `SKILL31_TEST_MATRIX.md` ve `SKILL31_PERFORMANCE_REPORT.md` içinde güncel kanıtlarla belirtilmiştir.


---

# SKILL32 — Kaynak ve Kanıt Denetimi (2026-12-30)

> Bu bölüm `VDB_V3_SKILL32.md` turunun kaynak/kanıt kaydıdır. Yukarıdaki
> `c069b0a` / SKILL31 bölümleri tarihsel kayıt olarak korunmuştur.

## Kaynak HEAD

- Çalışma ağacı tabanı: `67df999fbc16a0976bce7062d16810903bf16af1` (`main`).
- SKILL32 çalışma ağacı değişiklikleri (bu turda commit/push yapılmadı):
  - `VDbPageWal.pas`: `TVdbPageWal.Commit` içinde `Inc(FWrittenBytes, off)` yerine `FWrittenBytes := startPos + off;` (kısmi commit/append sonrası yazılan bayt sayacı düzeltmesi).
  - `VDbTable.pas`: `CheckConstraints` UNIQUE dallarında `mapReady`/`hasUniq` ayrımı ve bileşik UNIQUE map kurulumu; `ScanRowsPartEx` korumaları; `VdbIntToStrTo` süreç-global `LastIntVal/LastIntStr` önbelleği `threadvar` yapıldı (W=32 AV kök nedeni).
  - `VDbSync.pas`: `GLockCs/GOpenCs/GStoreCs` eager initialization/finalization.
  - `tests/s30_scale64/s30_scale64.lpr`: `FileBytes` açık WAL dosyasında `FileMode := fmShareDenyNone`.
  - `tests/s31_group_commit/s31_group_commit.lpr`: bağımsız SQL oracle'ları (COUNT/SUM/SUMSEQ/MIN/MAX/checksum/probe/secondary-index/reopen/VerifyEx), `DBG_AV` bloğu kaldırıldı.
  - Yeni testler: `tests/s32_wal_tx_limit/s32_wal_tx_limit.lpr` (WTL1–12, 13–18, 22–31; 29 test), `tests/s32_mem_profile/s32_mem_profile.lpr` (§2 bellek profili).
- `VDbExecutor.pas` yalnız önceden var olan CRLF farkı nedeniyle değişik görünür; SKILL32'de düzenlenmedi ve stage edilmedi.
- `VDbPageEngine.pas`, `VDbPageHeap.pas`, `VDbPageStore.pas`, `VDbBackendV3.pas` SKILL32'de değiştirilmedi (SHA'lar aşağıda).

## Ortam ve derleyiciler

| Ortam | Derleyici | Amaç | Durum |
|---|---|---|---|
| Windows 11 (AMD Ryzen 7 7730U, 16 CPU) | FPC 3.2.4-rc1 `i386-win32` (`C:\lazarus\fpc\3.2.4\bin\i386-win32\fpc.exe`) | Win i386 tüm test/benchmark | PASS/FAIL aşağıda |
| WSL x86_64 Linux | FPC 3.2.4 `x86_64-linux` | WSL x86_64 test/benchmark | PASS/FAIL aşağıda |
| Windows x64 | FPC `x86_64-win64` yok | §7 doğrulaması | **NOT-RUN** |

- SQLite: Python 3.14.0 stdlib `sqlite3` sürüm **3.50.4**.
- Profil A: VDB `DurableOnFlush=1` ↔ SQLite `journal_mode=WAL` + `synchronous=FULL`; Profile B / durability-off kullanılmadı.
- Profiller ayrı raporlanır; Win i386 ve WSL x86_64 sonuçları karıştırılmadı.

## Binary SHA256

| Binary | SHA256 | Bayt |
|---|---|---:|
| `build\s32\bench\bin\write_gates.exe` (Win i386 resmi benchmark) | `141a45846eced13691c4225820045de9d9046e8654284ea6f449e9eeab45946d` | 24140472 |
| `build\s32\final6\bin\s31_group_commit.exe` (Win i386 matris) | `6255d37e27436a6b8d69b11017f37f20c774be62eb0c466133308ce128ac09b4` | 23931239 |
| `build\s32\gcwsl_final6\bin\s31_group_commit` (WSL x86_64 matris) | `0e28c3abb1724817b2ae4ad59cebac0fecb7302a5ea0649f54635fba9cf26e5a` | 37013744 |
| `build\s32\bench_wsl\bin\write_gates` (WSL x86_64 resmi benchmark) | `d0d4f528a12fb0ddd32eb6cd0cd3ef9fd4cf87e599f6acdba67a74622563340e` | 37073408 |
| `build\s32\wtl_win\bin4\s32_wal_tx_limit.exe` (Win WTL) | `0ebdae89f7839e7f88fde1adcd9b95323c43eb57e60753b70ea3d5b62c61b16f` | 23768971 |
| `build\s32\wtl_wsl2\bin\s32_wal_tx_limit` (WSL WTL) | `72d1ad84af1fd470fb0121b8a9d8d653eb220e92be6b84c6dc05fa0d74d9cef9` | 37059064 |
| `build\s32\scale_win2\bin\s30_scale64.exe` (Win olcek) | `31f24cdeb55c5bfaa5f8b1e310d692273b22fb8506d3dc2f53e3bcc2fe829c57` | 24135512 |
| `build\s32\scale_wsl\bin\s30_scale64` (WSL olcek) | `194f433533130be85ac5cb8a52ff480b14810459a2e61d9a302fa273d87e5cd3` | 37066536 |
| `build\s32\gc_multi_wsl\bin\s30_group_commit` (WSL §6) | `ec6c7688d25e908dca99fc36eb8293da960e11456bddaee512aa210d263eccef` | 13924592 |

## Kaynak SHA256 (güncel çalışma ağacı)

| Dosya | SHA256 |
|---|---|
| `tests\bench_scale\write_gates.lpr` | `44e2799178fd6c21762195ca1f1d89b850439a9b19661a8029813475afa18b14` |
| `tests\bench_scale\write_gates.py` | `365c5a3d202d473f0f2e98ddd59d097031afaee4a2c1e64978a26011f68d0c51` |
| `tests\s31_group_commit\s31_group_commit.lpr` | `3e6cd37923b29c8c67c604c25e30c734dd7bc679a5690d49acd0d3a19e94cc3d` |
| `tests\s32_wal_tx_limit\s32_wal_tx_limit.lpr` | `1735a289b8a483578197f48531b1acfc8fc70abb6d9303f81660d3c296d92e77` |
| `tests\s32_mem_profile\s32_mem_profile.lpr` | `1f5f03d59e35071b27638d3dd46932fb8800b862bdf82ba5aa5fa874abb50a73` |
| `tests\s30_scale64\s30_scale64.lpr` | `3c15eb8c94b4848604f1e0a399d8c85676612b869e941068bd1026735e741def` |
| `tests\s30_group_commit\s30_group_commit.lpr` | `5c9efec3f9fd63796734673bd819bb805527a239567b27ef0cada0f02a405f5e` |
| `VDbPageEngine.pas` | `54e593bcaaaf485f29eaa4c97092134c185c7fbea74992d8630ef71961ab99e0` |
| `VDbPageWal.pas` | `be8d77da19739f2fd579f98aa373f6db90e9889f18a725550094f62403a7cea5` |
| `VDbPageHeap.pas` | `39839e9a021326340fbe7015619aee28cabd8ab5562722207895720600c902d0` |
| `VDbPageStore.pas` | `1925df37fdc47f7640c347b2686a1f1fc7cf6f4638bd78e4f747cca52366a579` |
| `VDbBackendV3.pas` | `bc7f548635129505c332ad4fb75c70a76b893ef180090965ddbbf49ae046d77b` |
| `VDbTable.pas` | `1ffc47a210bad173326214b417ef28aa09574192a24a8e341d955ece6107adcb` |
| `VDbSync.pas` | `93d03e276e4f7210e05b05e4a91ec696eae13659ef69d5da77c179013912cc50` |
| `VDB_V3_SKILL32.md` | `ccf289644a243c4317ec34e35be47016791a5747bc8c5dcd5008740fefa12bb5` |

## §3 WAL limit / Design B kararı

- Mevcut `TVdbPageEngine.DoCommit` (`VDbPageEngine.pas` 2093–2107): tüm `TxnPages` + pending + meta çerçeveleri `FWal` tamponuna eklendikten sonra `FWalMaxBytes > 0` ise `walNeed := FWal.Bytes; if walNeed > FWalMaxBytes then raise EVDbException.CreateFmt(ecLimit, 'WAL boyu siniri asildi (%d bayt > %d bayt)', [walNeed, FWalMaxBytes]);`. Commit kaydı yazılmaz; temizlik `RecoverAfterDurabilityFailure` ile yapılır; önceki onaylı commit'ler korunur. Varsayılan `VDB_WAL_MAX_BYTES = 64*1024*1024` (64 MB); `WalMaxBytes := 0` kapatır. Otomatik parçalama yoktur.
- Ayrıca `TVdbPageWal.AppendBuffer` içindeki sert tampon tavanı (`VdbWalDebugCommitBufMax` veya `VDB_WAL_BUF_MAX`, varsayılan 256 MB) aşılırsa `ecLimit` `WAL tampon siniri asildi (%d bayt > %d bayt)` üretir.
- **Karar: Design B** (belgelenmiş max WAL/tx sınırı; commit öncesi net `ecLimit` ret; temiz rollback; önceki commit'ler korunur; otomatik bölme yok). Design A (güvenli segmentli büyük tx) bu turda uygulanmadı; riski yüksek ve kapsam dışı.
- Kanıt (WTL, `tests/s32_wal_tx_limit`, 29 PASS / 0 FAIL):
  - Win i386: `build\s32\wtl_win\bin4\s32_wal_tx_limit.exe` → `build\s32\wtl_win\run4.log` `SONUC: 29 PASS, 0 FAIL`.
  - WSL x86_64: `build\s32\wtl_wsl2\bin\s32_wal_tx_limit` → `build\s32\wtl_wsl2\run.log` `SONUC: 29 PASS, 0 FAIL`.
  - Kapsam: WTL1–12 sınır altı/üstü indeksli INSERT/DELETE/UPDATE, `ecLimit` ret, hayalet satır yok, WAL tamponu temiz, sınır kaldırılınca commit, checkpoint, reopen oracle+VerifyEx; WTL13–18 `COMMIT_PRE_SYNC` crash (yok ya da tam + VerifyEx) ve `COMMIT_POST_SYNC` crash (durabil satır korunur); WTL22–24 checkpoint `CP_BEFORE_FLUSH` crash sonrası commit korunur + VerifyEx; WTL25–26 WAL tampon limit aşımı ret + hayalet yok + rollback; WTL27–29 commit sırasında `MMInjectFault(4096, skip)` OOM enjeksiyonu (skip=0 vurdu) → rollback + canlı COUNT/SUM tutarlı + WAL tamponu 0; WTL30–31 reopen COUNT/SUM + VerifyEx.
- Büyük tx ölçek kanıtı (`tests/s30_scale64`, `nowalcap` WAL boyu limitini kapatır; WAL tampon sert tavanı 256 MB kalır):
  - Win i386 (`build\s32\scale_win2`): 1M pkonly/idx/update/delete/delete_rollback PASS; 5M/10M tek tx OOM (`EOutOfMemory` rc=217, önceki turdan).
  - WSL x86_64 (`build\s32\scale_wsl\results.log`): pk1m/idx1m/upd1m_idx/del1m/delrb1m PASS; `pk5m_defaultcap` `ecLimit WAL boyu siniri asildi (175296324 > 67108864)` rc=217; `pk5m_nowal_single` PASS (RSS 1,973,352 KB); `pk5m_nowal_chunk1m` PASS; `pk10m_nowal_chunk1m` PASS (RSS 1,483,136 KB); `pk10m_nowal_single` `ecLimit WAL tampon siniri asildi (268437308 > 268435456)` rc=217; `upd10m_idx_nowal_chunk1m` PASS (RSS 4,128,012 KB); `del10m_nowal` tek tx `ecLimit WAL tampon siniri asildi (268437308 > 268435456)` rc=217.
- Sonuç: 64 MB WAL/tx sınırı 5M PK-only'yi (175 MB) ve 10M PK-only/indeksli işlemleri (268 MB) reddeder; `WalMaxBytes:=0` ile 5M tek tx ve 10M chunk=1M çalışır, ancak 10M tek tx 256 MB tampon tavanına takılır ve 32-bit'te 2M civarı OOM görülür.

## §2 Bellek profili özeti (gerçek ölçüm)

Yaklaşım: `tests/s32_mem_profile` (PageStore/PageEngine/PageHeap/Page/WAL/dirty/indeks/heap/RSS/checkpoint/reopen/VerifyEx/oracle; Windows `GetProcessMemoryInfo`, Linux `VmRSS/VmHWM`), Win `build\s32\mem\win_summary.txt`, WSL `build\s32\memwsl\wsl_summary.txt`.

| Ölçüm | Win i386 (peak RSS) | WSL x86_64 (peak RSS) |
|---|---:|---:|
| pkonly 1M tek tx | 352.7 MB (post-op 285.4; heap 138.8; WAL buf 33.46; index 37.75; dirty 512; cp 86 ms; reopen 231 ms; verify 295 ms; oracle 262 ms; commit 252 ms; elapsed 1.21 s; DB 33.29 MB) | 356.0 MB (post-op 288.8; heap 143.4; WAL buf 33.46; index 37.75; dirty 512; cp 1.50 s; reopen 1.52 s; verify 1.61 s; oracle 2.49 s; commit 2.24 s; elapsed 5.40 s; DB 33.29 MB) |
| pkonly 1M chunk=100k | 198.7 MB (heap 115; WAL buf 33.54; cp 83 ms) | 209.2 MB (heap 116.0; WAL buf 33.5; cp 1.49 s) |
| idx_insert 500k tek tx | 303.9 MB (heap 79.1; WAL buf 24.38; index 18.87; DB 24.24 MB) | 354.9 MB (heap 62.6; WAL buf 24.38; index 18.87) |
| idx_insert 500k chunk=100k | 216.8 MB (heap 71) | 191.2 MB |
| update_all 200k tek tx | 207.5 MB (heap 47.3; WAL buf 4096; commit 1179 ms) | 241.7 MB (heap 52.3; WAL buf 9.66; commit 1.73 s) |
| update_all 200k chunk=50k | 145.4 MB (heap 125 post; WAL buf 9.68) | 175.4 MB |
| delete_range 200k/100k | 140.8 MB (heap 31.7; WAL buf 4.87; keys 100001) | 151.8 MB (heap 32.6; WAL buf 4.87) |
| delete_rollback 200k/100k | 142.8 MB (heap 31.6; keys 200001 korundu; PASS) | 166.9 MB (heap 42.4; keys 200001; PASS) |
| pkonly 2M (Win) / 5M tek tx (WSL) | rc=217 `EOutOfMemory` | rc=217 `ecLimit WAL boyu siniri asildi (175296324 > 67108864)` |
| pkonly 5M chunk=500k | — | 835.8 MB (post 735.1; heap 468.5; index 151.0; keys 5M; reopen RSS 282.4; reopen 8.76 s; verify 8.32 s; oracle 13.9 s; DB 174.4 MB) |
| update_all 1M chunk=1M | — | 1076.4 MB (pre 505.5; post 746.7; heap 201.3; reopen RSS 432.5; commit 11.57 s) |
| delete_rollback 1M/1M | — | 746.9 MB (pre 505.5; heap 197.3; keys 1M korundu; PASS) |

- Zorunlu bellek hesabı (1M pkonly tek tx): heap used ~139–143 MB (anahtar dizini 37.75 MB: 32 MB dir + 4 MB Bloom + kapasite; satır/dizin yapıları) + WAL tamponu 33.46 MB (WAL = 33.29 MB) + checkpoint sırasında ~67 MB geçici tepe (FOutBuf/WAL/InstallPending) → tepe RSS ~353–356 MB. Win 2M tek tx 32-bit adres alanında `EOutOfMemory`; 32-bit pratik sınır ~1M–2M satır (tam tx) olarak gözlenir.
- Gereksiz kopya azaltma: kod incelemesinde (`FOutBuf` commit sonrası >4 MB ise bırakılıyor; `TxnPages` yalnız değişen sayfalar; `BatchPutWithOld` eski satır kopyası WAL/undo için gerekli; checkpoint `InstallPending` geçici kopyaları gerekli) düşük riskli, kanıtlı bir kopya azaltma bulunamadı; bu turda bellek kodu değiştirilmedi. Açık: WSL 5M chunk=500k 836 MB, update_all 1M 1076 MB, 10M update 4.13 GB — bellek tavanı ciddi risk.

# SKILL33 — Kaynak Denetimi ve Benchmark Kimliği (2026-12-31)

> Yukarıdaki SKILL31/SKILL32 kayıtları tarihsel olarak korunmuştur. Bu bölüm SKILL33
> A–G çalışma ağacının kaynak/commit durumunu ve G benchmark rapor denetimini ekler.

## Kod ve commit durumu

- HEAD `8779d05703852a43c903b3f72f5381799e1b38e4` (`8779d05 perf(page): use POSIX pread for page reads on Unix`).
- Commit zinciri: `0ed6029` (SKILL32 raporu) → `2ba797f` (A: incremental WAL recover + concurrency refresh fix) → `ae78ecc` (F: VerifyEx dead-slot reporting/live-slot rejection) → `e59ce2c` (B/E: bellek profili tanıları ve WAL limit doğrulaması) → `8779d05` (D: Unix `ReadBytesAt` tek konumsal `pread`, EINTR retry, kısa okumada istisna; Windows yolu değişmedi).
- C aşaması üretim kodu değiştirmedi (geçici CINSERTPROF enstrümantasyonu tamamen çıkarıldı). G aşaması üretim kodu değiştirmedi; yalnız `build/s33/G/` denetim çıktıları ve bu rapor ekleri üretildi.
- `VDbExecutor.pas` kullanıcı CRLF değişikliği dokunulmadan bırakıldı, stage/commit edilmedi. `build/`, kök untracked raporlar ve `VDB_V3_SKILL*.md` commit edilmez.

## G denetimi bulguları

- Benchmark koşuları derlenmiş binary ile metadata HEAD'lerinden farklı çalışma ağacı durumunda yapıldı: D koşuları `e59ce2c` + commit edilmemiş `VDbPageStore.pas` `pread` değişikliği (Windows'ta bu dal derlenmez; WSL'de derlenir) + kullanıcı `VDbExecutor.pas` CRLF farkı ile dirty idi. C koşularında dirty durumu metadata'ya yazılmadı.
- **WSL compiler etiketi hatası:** `write_gates_meta.json` ve `write_gates.out` içinde WSL `COMPILER=FPC 3.2.4 x86_64-linux` yazıyor; oysa `build/s33/bench_wsl/build.log` ilk satırı `Free Pascal Compiler version 3.2.2+dfsg-9ubuntu1 [2022/04/11] for x86_64`. Bu etiket çağıranın verdiği string'dir. Windows build logu `3.2.4-rc1 [2025/11/08] for i386` der; metadata `FPC 3.2.4 i386` der. Eski SKILL32 metinlerindeki WSL 3.2.4 ifadeleri de bu nedenle hatalıdır; tarihsel metin değiştirilmeden bu düzeltme notu eklenmiştir.
- **Ham dosya bütünlüğü:** `build/s33/bench_win_runs/deletes/out` orijinal D baseline değil, `e59ce2c` HEAD'li erken bir D1 koşusudur; Win D baseline ham ölçümleri yoktur, yalnız `build/s33/D_all_baseline.txt` özeti korunur. `bench_win_runs/pkonly_small|pkonly_1m|chunk1m/out` dosyaları `change_C.md` yazıldıktan sonra (mtime 06:33–06:45) ezilmiş ve rapor tablosuyla uyuşmamaktadır; bu rapordaki tablolar mevcut ham dosyalardan üretilmiştir. Bu bir provenance açığıdır.
- **Ölçüm kalitesi:** 12 koşunun tamamında `ERRORS=0`, `PROFILE_MATCH=yes`, `REPS_MIN_OK=yes`, hücre başına 30 ölçülen + 5 warmup; p50/p95/p99 ham `elapsed_us` değerlerinden yeniden hesaplanıp özet CSV ile doğrulandı (`pct_all_match_summary=True`). Aykırı değerler (ör. Win `point_delete` VDB p99 312,055 us / 3.896×; WSL chunk 1M geniş kuyruk) gizlenmedi.
- **Platform ayrımı:** Windows i386 (SQLite 3.50.4, Python 3.14.0), WSL x86_64 (SQLite 3.37.2, Python 3.10.12); Windows x64 FPC yok → NOT-RUN. Sonuçlar `SKILL31_PERFORMANCE_REPORT.md` SKILL33 bölümünde ayrı tablolardadır.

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

# SKILL33 — H Kaynak ve Build Denetimi (2026-12-31)

> Önceki SKILL31/SKILL32/SKILL33-G kayıtları tarihsel olarak korunmuştur. Bu ek H aşamasının build/uygulama kayıtlarını ve izlenebilirlik sınırlarını ekler.

Kod durumu: HEAD `8779d05703852a43c903b3f72f5381799e1b38e4` (`8779d05`); A `2ba797f`, F `ae78ecc`, B/E `e59ce2c`, D `8779d05`. H'de üretim kodu değiştirilmedi; `VDbExecutor.pas` kullanıcı CRLF değişikliği dokunulmadı. Tüm H testleri Win32/i386 ve WSL x86_64'te taze derlenip koşuldu; Windows x64 FPC yok → NOT-RUN. Rapor: `build/s33/H/change_H.md`.

## H1 build kayıtları

| Platform | Compiler banner | Target | Taze tam derleme | Warning / Error / Note |
|---|---|---|---|---:|
| Win32/i386 | `Free Pascal Compiler version 3.2.4-rc1 [2025/11/08] for i386` | Win32 for i386 | `build/s33/H/build_oracle_win.log` | 540 / 0 / 616 |
| Win32/i386 | aynı | aynı | `build/s33/H/wtl_win/build.log` | 540 / 0 / 608 |
| Linux x86_64 | `Free Pascal Compiler version 3.2.2+dfsg-9ubuntu1 [2022/04/11] for x86_64` | Linux for x86-64 | `build/s33/H/build_oracle_wsl.log` | 404 / 0 / 625 |
| Linux x86_64 | aynı | aynı | `build/s33/H/wtl_wsl/build.log` | 404 / 0 / 617 |

- H ağacındaki 30 Win build log'unda toplam 13,207 warning ve **0 error**; 30 WSL log'unda 9,857 warning ve **0 error** (`build/s33/H/gate_build_summary.json`). Gate başına warning 1–541 (Win), 1–405 (WSL).
- Uyarı türleri (`warning_summary.json`): `function result variable of a managed type does not seem to be initialized` (55), `Implicit string type conversion UnicodeString→AnsiString` (21), gizlenen inherited `Create`/`Equals`/`GetHashCode`, aralık nedeniyle hep doğru karşılaştırma (6) ve diğer mevcut uyarılar. Uyarılar temizlenmedi; hata yok.
- Flags: `-Mdelphi -Sh -Fu. -FU<ayrı dizin> -o<exe>`; optimizasyon bayrağı yok. FPC 3.2.4/3.2.2 farkı korunmuştur; metadata'daki WSL `FPC 3.2.4` etiketi yanlıştır.

## H aşaması kaynak/izlenebilirlik bulguları

- H'de üretim kodu değişmedi; `git diff` yalnız kullanıcı `VDbExecutor.pas` CRLF ve belge eklerini içerir. D final benchmark koşuları `e59ce2c` + commit edilmemiş Unix `pread` dirty ağacında yapıldı; `pread` `8779d05` olarak commit edildi. H taze testleri `8779d05` ağacında koşuldu.
- G'den devralınan provenance açıkları sürüyor: `write_gates_meta.json` dirty/gerçek compiler/reps/hata/şema/binary hash kaydetmiyor; Win D baseline ham dosyaları ezilmiş; Win C pkonly/chunk ham dosyaları `change_C.md` değerlerinden farklı. Ayrıntı `OPEN_ISSUES.md` SKILL33 H bölümü.



---

# SKILL33 — H-x64 Kaynak, Build ve x64 Doğrulaması (2026-12-31)

> Önceki SKILL31/SKILL32/SKILL33-G/SKILL33-H kayıtları tarihsel olarak korunmuştur. Bu ek Windows x64 build/test/benchmark tamamlamasını ekler; önceki "Windows x64 FPC yok → NOT-RUN" satırı bu ek ile güncellenir (tarihsel metin silinmedi).

Kod durumu: HEAD `5e5ac835096d14b9e5eda5a490fa3ef0f26df3b2` (`5e5ac83`); çalışma ağacında kullanıcı `VDbExecutor.pas` CRLF değişikliği var (dokunulmadı, stage edilmedi). Windows x64 FPC bulundu: `C:\lazarus\fpc\3.2.4\bin\i386-win32\ppcx64.exe`, banner `Free Pascal Compiler version 3.2.2 [2026/02/20] for x86_64`, `Target OS: Win64 for x64`; RTL için `-FuC:\lazarus\fpc\3.2.4\units\x86_64-win64` ve `...\*` verildi. Ayrıntı: `build/s33/H/x64_report.md`; build özeti `build/s33/H/x64_build_summary.json`; test logları `build/s33/H/x64_gates.log`, `x64_oracle/run.log`, `x64_wtl/run.log`; benchmark `build/s33/H/x64_bench/runs/*/out/`.

## H1 x64 build

- 31 build log'u (28 gate + oracle + WTL + benchmark): toplam **10,285 warning, 0 error**, 15,322 note; hiçbir logda error/fatal yok. Oracle 405 W/0 E, WTL 405 W/0 E. Gate warning aralığı 1–405.
- Uyarı sınıfları Win32/i386 ile aynıdır (managed result variable 55, UnicodeString→AnsiString 21, gizli inherited Create 11, range 6 vb.); hatalar 0.
- Compiler sürümü Win32/i386 `3.2.4-rc1`, WSL `3.2.2+dfsg-9ubuntu1`, Win64 `3.2.2 [2026/02/20]`; sonuçlar karıştırılmadı.
- x64 benchmark HEAD `5e5ac83` dirty (`VDbExecutor.pas` CRLF); `ERRORS=0`, `PROFILE_MATCH=yes`, `REPS_MIN_OK=yes`, 30/30 ölçüm, data signature eşleşiyor; binary hash metadata'da hâlâ yok (G açığı sürer).
