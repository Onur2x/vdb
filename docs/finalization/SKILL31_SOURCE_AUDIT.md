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
