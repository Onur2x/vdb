> **SKILL26 P1 teslim raporu — HEAD `44fa1a0`** (`SKILL26 P1: hizli literal INSERT, flat put yazma kumesi, toplu ExistsMany`; `origin/main` senkron). P0 commit'i `b42e1ce` (`SKILL26 P0: benchmark correctness and write-metric counters`). P1 ölçümleri 1 ısınma + 30 tekrar, `ERRORS=0`, `REPS_MIN_OK=yes`, `PROFILE_MATCH=yes`; Windows FPC 3.2.4 i386, Python 3.14.0, SQLite 3.50.4. **Profil A `.out` HEAD_SHA `b42e1ce` gösterir**: A koşusu başladığında P1 kaynak ağacı commit edilmemişti, kullanılan `write_gates.exe` daha sonra `44fa1a0` olarak commit edilen kaynağın aynısıdır; commit koşu sırasında atıldı. Profil B `.out` HEAD_SHA `44fa1a0`. Baseline (`build/s9/skill26_base_A/_B`) P0 commit'i öncesi ağaçta `HEAD_SHA=5372d5b` ile alınmıştır.
> **Özet:** P1 bulk INSERT 100K hedefi (≤1,5×) her iki profilde PASS (`1,287×` A, `1,444×` B; baseline `2,792×`/`2,801×`); bulk 1M `1,929×`/`1,816×` (baseline `2,593×`/`2,629×`) — ≤1,5× hedefi **FAIL**; autocommit INSERT 100K Profil A `1,166×` — ≤1,1× hedefi **FAIL**. Profil B `gate_3x` 3 iş yükünde FAIL (`range_delete_10k` 3,348× önceden de FAIL, `range_delete_100k` 3,010×, `update_100k` 3,150×); bu iş yükleri P2/P3 kapsamındadır. Doğruluk/regresyon/crash: `skill25_dml` 78 PASS / 0 FAIL, WSL 14 kapı 14/14 PASS, `wal_crash` PASS. **Son karar (§13): FAIL — SKILL26 §10 ilk hedef tablosunun tamamı karşılanmadı; P1 kod doğrulaması PASS.**

# SKILL26 — P0/P1 Bulk INSERT Raporu

## 0. Karar özeti

- **P0 (tamamlandı, `b42e1ce`):** Benchmark doğruluğu (COUNT/SUM/MIN/MAX/FNV-1a 64 checksum/probe, her rep VDB==SQLite drift kontrolü) ve yazma metrik sayaçları (WAL byte/frame/fsync, commit/checkpoint/await süreleri) eklendi; baseline `build/s9/skill26_base_A/_B`.
- **P1 (uygulandı, `44fa1a0`):** Bulk literal INSERT hızlı yolu + flat put yazma kümesi + opsiyonel `IVdbBatchExists.ExistsMany` + kapsam-nesli (scope-tag) regresyon düzeltmesi. Bulk INSERT 100K p50 `268770 → 137219 us` (A, `2,792× → 1,287×`) ve `264474 → 136190 us` (B, `2,801× → 1,444×`); WAL/fsync/durability semantiği değiştirilmedi.
- **İlk hedef değerlendirmesi (SKILL26 §10):**
  - Bulk INSERT ≤1,5×: 100K PASS (A/B), 1M FAIL (A/B). 1M'de commit sonrası 1 otomatik checkpoint ~519–524 ms harcıyor; checkpoint hariç kaba oran ~1,48× ancak bu resmi bir PASS gerekçesi değildir.
  - Autocommit INSERT FULL ≤1,1×: 10K A `1,091×` PASS; 100K A `1,166×` FAIL (baseline da `1,137×` idi).
  - UPDATE/Range DELETE ≤1,5×: P2/P3 kapsamı; P1'de hedeflenmedi ve karşılanmadı.
  - Nihai hedef (p50 ≤1,25×, p95 ≤1,5×, p99 ≤2×): yalnız bazı iş yükleri p50'de yakın; tamamı FAIL.
- **Bloklayıcı bulgu yok / P1 doğrulandı mı?** P1 kodunun doğruluğu, veri bütünlüğü, crash recovery ve 14 zorunlu regresyon kapısı bakımından PASS. Ancak §10 ilk hedef tablosu tamamı sağlanmadığı için genel karar FAIL'dir; rapor bunu PASS diye sunmaz.

## 1. Ölçüm düzeneği ve adalet

| Alan | Değer |
|---|---|
| Değerlendirilen HEAD | `44fa1a0` (P1 commit; P0 `b42e1ce`) |
| Ölçülen çalışma ağacı | P1 kaynak ağacı (daha sonra `44fa1a0` commit'i) |
| Baseline HEAD_SHA | `5372d5b` (P0 commit'i öncesi ağaç; P0 baseline `b42e1ce` commit'inden önce alındı) |
| Araç | `tests/bench_scale/write_gates.lpr` / `write_gates.py` (P0'da düzeltilmiş doğruluk ve sayaçlar) |
| Tekrar | 1 warm-up + 30 bağımsız tekrar; `ERRORS=0`, `REPS_MIN_OK=yes`, `PROFILE_MATCH=yes` |
| Metrik | p50/p95/p99, min/max, rows/sec, tx/sec, DB/WAL bytes, WAL yazılan byte/frame, fsync/commit/await/checkpoint sayaç-süreleri |
| Profil A | VDB `DurableOnFlush=1` ↔ SQLite WAL + `synchronous=FULL` (`PROFILE_MATCH=yes`) |
| Profil B | VDB `DurableOnFlush=0` ↔ SQLite WAL + `synchronous=NORMAL`, `wal_autocheckpoint=1000` (`PROFILE_MATCH=yes`) |
| Platform | Windows, FPC 3.2.4 i386, Python 3.14.0, SQLite 3.50.4 |
| P1 çıktıları | `build/s9/skill26_p1_A/`, `build/s9/skill26_p1_B/` (her biri 620 kayıt; `write_gates_summary.csv/json`, `write_gates.csv/json/out`; loglar `build/s9/skill26_p1_A.log`, `skill26_p1_B.log`) |
| Baseline çıktıları | `build/s9/skill26_base_A/`, `build/s9/skill26_base_B/` |
| Komut | `C:\Python314\python.exe tests\bench_scale\write_gates.py --profile A\|B --vdb-exe D:\veritabani\build\s9\write_gates\write_gates.exe --out D:\veritabani\build\s9\skill26_p1_A\|B --reps 30 --warmup 1 --tag skill26_p1_A\|B` |

Adalet sınırları (dürüstlük notu):
- VDB `CheckpointBytes=8 MB` otomatik checkpoint zamanlaması SQLite WAL checkpoint zamanlamasıyla birebir aynı değildir (randomize edilmiş/otomatik farklı eşikler). Bu nedenle 1M ölçümünde VDB'de 1 checkpoint (~524 ms A / ~519 ms B) oluşurken SQLite'da bu süre oluşmaz; ölçüm aynı veri/sema/indeks/tx sınırı ve durability profilinde yapılmıştır, checkpoint zamanlaması farkı ayrıca raporlanır.
- SQLite tarafı Python `sqlite3` `cur.execute`/commit süresidir; VDB tarafı SQL yürütme + commit süresini ölçer. Aynı SQL metinleri iki motorda da parser+storage maliyetiyle ölçülür; string kurma süresi dışarıdadır.
- `write_gates` aracında RSS/RAM alanı yoktur; §4'teki RAM değeri ayrı bir tek-koşu Windows `PeakWorkingSet64` ölçümüdür (benchmark matrisinin parçası değildir). SQLite Python süreci RAM'i ölçülmedi.
- `build/s9/skill26_base_A/_B` P0 commit'i öncesi ağaçta alındı; P0 yalnız sayaç/doğruluk ekledi, motor yazma yolunu değiştirmedi.

## 2. P0 — benchmark doğruluğu ve baseline

- `write_gates.lpr/.py` gerçek `COUNT(*)`, `SUM(val)`, `SUM(grp)`, `MIN/MAX(val)`, `MIN/MAX(id)` ve FNV-1a 64 checksum (10K'lık `WHERE id BETWEEN ... ORDER BY id` parçaları, satır formatı `id|grp|val|txt\n`) doğrulaması yapar; doğrulama süre dışıdır.
- Her ölçümlü tekrarda VDB sonucu SQLite ile karşılaştırılır; uyuşmazlıkta `VERIFY` → exit 1. P1 koşularında tüm 10 iş yükü × 2 profil × 30 tekrarda checksum/count/sum/probe eşleşti, `ERRORS=0`.
- Motor sayaçları: `wal_bytes_written`, `wal_frames_written`, `fsync_count`, `fsync_us`, `dirty_pages`, `commit_count`, `commit_us`, `commit_wal_us`, `await_us`, `checkpoint_count`, `checkpoint_us`. SQLite iç sayaçları yoktur (`SQLITE_INTERNAL_METRICS=NA(-1)`).
- Baseline (`build/s9/skill26_base_A/_B`, HEAD_SHA `5372d5b`): Profil A 10/10 gate_3x PASS (p50 oranları 1,10×–2,79×); Profil B `range_delete_10k` 3,367× FAIL, diğerleri 2,07×–2,88× PASS. A `bulk_insert` 100K p50 `268770 us` vs SQLite `96274 us` = `2,792×`; 1M `3114108` vs `1200934` = `2,593×`. A bulk 100K WAL yazılan p50 `4762232` byte, `1157` frame, `1` fsync (`3996 us`), db `4796416` byte.

## 3. P1 tasarımı, değişen dosyalar ve geri alınan denemeler

### 3.1 Değişen dosyalar (`b42e1ce..44fa1a0`)

| Dosya | Eklenen/Silinen | Rol |
|---|---:|---|
| `VDbBackendApi.pas` | +9 / -0 | Opsiyonel `IVdbBatchExists = interface` (`ExistsMany`); `IVdbBackend`'e metot **eklenmedi** |
| `VDbBackendV3.pas` | +276 / -45 | `TWriteSet` flat put kümesi (`FlatSet`, `FlatKeys/ValOff/ValLen/HintPage/HintSlot`), `AppendFlatPut`, `PutPtr` flat başlangıç/ekleme, `Exists` flat arama, `ExistsMany`, `BatchPutFlat` FlatSet doldurma, `MaterializeFlat`/`RollbackScopeAt`/`BeginStmtScope`/`ApplyBatch` flat uyumu, kapsam-nesli düzeltmesi |
| `VDbTable.pas` | +477 / -0 | `TFastInsertCancelProc`, `TVTableDb.FastLiteralInsert`: düşük tahsisli doğrudan literal INSERT hızlı yolu; katı kapılar (aşağıda); kanonik INT/STR ayrıştırma, FNV anahtar, yerel açık-adresleme PK çakışma tespiti, `ExistsMany`/`Exists+Get+DecodeRow` ile aynı hata mesajları, `PutPtr` + AutoInc/PkOrdAdd inline, kendi batch/read-gate yönetimi |
| `VDbExecutor.pas` | +15 / -1 | `ExecFastLiteralInsert` içinde `VALUES` sonrası `FT.FastLiteralInsert(...)` kancası; başarısızlıkta yan etkisiz eski generic yola düşüş |

### 3.2 Hızlı yol kapıları (herhangi biri tutmazsa `False` → eski yol)

Tablo var; `HasNulls/IsView/IsMaterializedView` değil; before/after INSERT trigger yok; `PartType=''`; Checks/Fks/Idx yok; `PkIndex` geçerli ve PK `VCT_INT`; `HasIdxWork` yok; `RlsApplies` yok; tüm kolonlar `VCT_INT`/`VCT_STR`; `VecDim=0`; NotNull/Unique/Encrypted/Generated değil; `Identity=0`; `ColNames` boş ya da tam kolon sırasıyla `SameText` eşleşiyor. Literaller yalnız kanonik INT veya tek tırnaklı ASCII STR; NULL/TRUE/FALSE/float/UTF8/boş/baştaki-sondaki boşluk/`NULL` kelimesi → fallback. Duplicate PK ve mevcut DB çakışması eski yolla aynı istisna mesajlarıyla reddedilir; `FSkipDupCheck` kullanılmadı.

### 3.3 Geri alınan denemeler (kazanç yok)

- Heap fastpath (`BatchPutWithOld` yeni anahtar yolu): kazanç yok → geri alındı.
- Try1 (`ExecFastLiteralInsert` streaming + `CheckConstraints` basit hızlı yol): kazanç yok (~283 ms) → geri alındı.
- `PkOrdAdd`/AutoInc önbellek denemesi: ölçülebilir kazanç yok.

### 3.4 P1 sırasında bulunan ve düzeltilen regresyon

Flat put dalında kapsam etiketi (`AddScopeTag`) `tagOn := FTagCountsValid` altına bağlanmıştı. Mevcut DB'yi taze açan yabancı oturumda `FTagCountsValid=False` olunca yabancı commit `BumpCommitGen`'i çağırmıyor, diğer oturumların bellek içi indeks damgası (`FMemStamp` / `IndexStamp` = `ReadGenScope(TableId)`) bayat kalıyordu (`stale_idx` S1/S2 FAIL, `write_path` F8 FAIL). Düzeltme: flat put/delete dalında `AddScopeTag(TagOf/FRowTag(...))` artık `tagOn`'dan bağımsız her zaman çağrılıyor; `TagAdd`/sayaç güncellemeleri yine yalnız `FTagCountsValid` iken yapılıyor. Bu düzeltmeden sonra `stale_idx` 22 PASS / 0 FAIL, `write_path` 20 PASS / 0 FAIL ve WSL 14/14 PASS oldu.

## 4. Performans sonuçları (1 warmup + 30 tekrar)

Oran = VDB p50 / SQLite p50 (aynı profil). `gate_3x`: p50 oranı ≤3,0.

### 4.1 Profil A (`DurableOnFlush=1` ↔ WAL+FULL)

| İş yükü | Baseline VDB p50 µs | Baseline oran | P1 VDB p50 µs | P1 SQLite p50 µs | P1 oran | Baseline p95 µs | P1 p95 µs | P1 p95 oran | P1 p99 µs | P1 p99 oran | gate_3x |
|---|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|---|
| bulk_insert 100K | 268770 | 2,792 | **137219** | 106585 | **1,287** | 284340 | 152097 | 1,365 | 154679 | 1,375 | PASS |
| bulk_insert 1M | 3114108 | 2,593 | **2222856** | 1152301 | **1,929** | 4424000 | 2290028 | 1,917 | 2295609 | 1,820 | PASS |
| autocommit_insert 10K | 4325332 | 1,178 | **4280596** | 3922715 | **1,091** | 4550688 | 4813921 | 1,115 | 4998502 | 1,043 | PASS |
| autocommit_insert 100K | 45076947 | 1,137 | **45579094** | 39089666 | **1,166** | 47919998 | 46498993 | 1,150 | 48171570 | 1,191 | PASS |
| point_delete 100K | 87333 | 1,100 | **85359** | 74786 | **1,141** | 95227 | 90692 | 1,115 | 91247 | 1,065 | PASS |
| range_delete_500 | 829 | 1,434 | **753** | 501 | **1,503** | 1027 | 922 | 1,563 | 2547 | 4,155 | PASS |
| range_delete_10k | 3898 | 2,765 | **3380** | 1393 | **2,426** | 5100 | 5259 | 2,530 | 5379 | 2,501 | PASS |
| range_delete_100k | 26510 | 2,695 | **23580** | 8436 | **2,795** | 30976 | 29290 | 3,151 | 34782 | 2,445 | PASS |
| update_10k | 6254 | 2,387 | **5707** | 2499 | **2,284** | 7644 | 17334 | 4,389 | 18245 | 4,496 | PASS |
| update_100k | 39303 | 2,524 | **39915** | 15322 | **2,605** | 41219 | 51525 | 2,882 | 60485 | 3,362 | PASS |

A ek sayaçlar (p50):
- bulk 100K: `commit_us=9190`, `commit_wal_us=2155`, `await_us=4257`, `fsync_count=1`, `fsync_us=4246`, `db_bytes=4796416`, `wal_bytes_written=4762232`, `wal_frames_written=1157`, `dirty_pages=1157`, `rows/sec=728762.1`.
- bulk 1M: `commit_us=140462`, `commit_wal_us=44697`, `await_us=9826`, `fsync_us=9811`, `checkpoint_count=1`, `checkpoint_us=524360`, `db_bytes=48726016`, `wal_bytes_written=48865172`, `wal_frames_written=11872`, `rows/sec=449871.7`.
- autocommit 100K: `commit_us=3205189`, `await_us=35128709`, `fsync_count=100000`, `fsync_us=34728141`, `checkpoint_count=49`, `checkpoint_us=585707`.

### 4.2 Profil B (`DurableOnFlush=0` ↔ WAL+NORMAL)

| İş yükü | Baseline VDB p50 µs | Baseline oran | P1 VDB p50 µs | P1 SQLite p50 µs | P1 oran | Baseline p95 µs | P1 p95 µs | P1 p95 oran | P1 p99 µs | P1 p99 oran | gate_3x |
|---|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|---|
| bulk_insert 100K | 264474 | 2,801 | **136190** | 94289 | **1,444** | 291565 | 150841 | 0,993 | 195662 | 1,145 | PASS |
| bulk_insert 1M | 3093879 | 2,629 | **2157081** | 1188000 | **1,816** | 3151151 | 2337196 | 1,885 | 2496718 | 2,002 | PASS |
| autocommit_insert 10K | 644665 | 2,775 | **732247** | 345780 | **2,118** | 664592 | 745504 | 2,054 | 746013 | 2,047 | PASS |
| autocommit_insert 100K | 6658710 | 2,870 | **6225966** | 2204336 | **2,824** | 7273230 | 6847029 | 1,868 | 7687263 | 1,969 | PASS |
| point_delete 100K | 11963 | 2,070 | **11245** | 5956 | **1,888** | 12953 | 19900 | 2,537 | 19931 | 2,502 | PASS |
| range_delete_500 | 437 | 2,586 | **490** | 178 | **2,753** | 645 | 668 | 2,155 | 700 | 1,804 | PASS |
| range_delete_10k | 3397 | 3,367 | **3274** | 978 | **3,348** | 4075 | 4148 | 2,743 | 4572 | 3,008 | **FAIL** |
| range_delete_100k | 24334 | 2,884 | **24547** | 8154 | **3,010** | 26709 | 26678 | 2,960 | 26810 | 2,945 | **FAIL** |
| update_10k | 5270 | 2,654 | **5689** | 2009 | **2,832** | 6017 | 7268 | 2,911 | 7307 | 2,593 | PASS |
| update_100k | 36996 | 2,653 | **41458** | 13160 | **3,150** | 38580 | 43882 | 2,983 | 44130 | 2,939 | **FAIL** |

B ek sayaçlar (p50):
- bulk 100K: `commit_us=9123`, `commit_wal_us=2187`, `fsync_count=0`, `wal_bytes_written=4762232`, `wal_frames_written=1157`, `db_bytes=4796416`.
- bulk 1M: `commit_us=139962`, `commit_wal_us=42899`, `fsync_count=1`, `fsync_us=9721`, `checkpoint_count=1`, `checkpoint_us=518995`, `db_bytes=48726016`, `wal_bytes_written=48865172`, `wal_frames_written=11872`.

### 4.3 Yorum ve kalan riskler

- **Bulk 100K:** P1'in ana hedefi iki profilde de ≤1,5× sağlandı (A 1,287×, B 1,444×). VDB commit tarafı 100K'da ~9 ms; kalan süre SQL yürütme/ayrıştırma ve flat yazma kümesidir.
- **Bulk 1M:** Oran 1,929× (A) / 1,816× (B); iyileşme var (≈%29) ancak ≤1,5× hedefi karşılanmadı. 1M'de `checkpoint_us≈524 ms` (A) / `519 ms` (B) tek başına sürenin ~%23'ü; commit ~140 ms. Kalan maliyet büyük ölçüde 1M satırlık literal ayrıştırma/yazma kümesi ve büyük heap/checkpoint işidir. Bu P1 kapsamında kapatılmadı; P4/P5 konusu.
- **Autocommit INSERT 100K (A):** 1,166×, hedef 1,1×'in üzerinde; fsync/commit bütçesi baskın (100.000 fsync, `await_us≈35,1 s`). Baseline da hedefin üzerindeydi (1,137×).
- **Profil B gate_3x FAIL'leri:** `range_delete_10k` baseline'da da FAIL'di (3,367× → 3,348×), P3 kapsamı. `range_delete_100k` (2,884×→3,010×) ve `update_100k` (2,653×→3,150×) 3× sınırını az farkla aştı; VDB tarafı A'da `range_delete_100k` iyileşti (`26510→23580 us`), B'de VDB `24334→24547 us` (+%0,9) ve SQLite `8438→8154 us` (-%3,4) nedeniyle oran sınırı geçti. `update_100k` B'de VDB `36996→41458 us` (+%12), SQLite `13943→13160 us` (-%5,6). Bunun bir kısmı ölçüm gürültüsü olabilir; ayrıca `tagOn=False` dalında kapsam etiketi için eklenen `TagOf/FRowTag` çağrıları update/delete maliyetini bir miktar artırabilir. Sebep kesin ayrıştırılmadı; bu iş yükleri P2/P3 kapsamında yeniden ölçülmelidir. Test/eşik gevşetilmedi.
- **RAM:** `write_gates` aracında RSS metriği yok. Ayrı tek koşu (Windows `PeakWorkingSet64`, `build/s9/s26_ram_p1.ps1`): VDB `bulk_insert` 100K tepe çalışma kümesi **~68,2 MB** (d=1 ve d=0), 1M **~471,8 MB** (d=1 ve d=0). Bu değer 1M SQL metni + yazma kümesi/arabelleği yansıtır; benchmark matrisinin parçası değildir, SQLite RAM'i ölçülmedi. 1M'de ~472 MB tepe bellek yüksek bir maliyettir ve gelecekteki optimizasyonlar için risk kaydıdır.
- **10M iddiası yok:** SKILL25 §5 gereği 10M tam benchmark yapılmadı; bu raporda 10M performansı iddia edilmez.

## 5. Doğrulama, veri bütünlüğü ve crash testleri

| Kontrol | Sonuç | Kanıt |
|---|---|---|
| Derleme | RC=0 | `build/s9/build_wg.sh` (136481 satır) |
| Smoke 1000 | RC=0 | `ELAPSED_US=2032`, `CHECKSUM=16037004771198974059`, `PROBE=500\|999\|1`, `FSYNC_COUNT=1` (`s26_p1_smoke4.sh`) |
| `tests/skill25_dml` | **78 PASS / 0 FAIL** | RC=0; C1–C8 çocuk süreç `kill -9` crash/atomicity testleri dahil (`run_skill25_dml.sh`) |
| Windows `stale_idx` | 22 PASS / 0 FAIL | `s26_stale_win.sh` |
| WSL 14 kapı | **14/14 PASS**, `REGS_FAILED=0` | `s26_run_regs_wsl_p1.sh` → `build/s9/s26_regs_p1_wsl.log`: write_path 20, index_rollback 53, pk_index_agg 14, multi_idx_cmp 117, btree_diff 7, stale_idx 22, sql_atomicity 138, freelist 32, sql_index_scale 45, dirty_refresh 5, update_path 55, sql_features 105, `wal_crash` PASS, wal_recovery 27 |
| Benchmark veri doğrulama | 10/10 iş yükü × 2 profil × 30 tekrar checksum/count/sum/probe eşleşti; `ERRORS=0` | `build/s9/skill26_p1_A/_B/write_gates_summary.csv` |
| Full 112 kapı süiti | **NOT-RUN (P1 için yeniden koşulmadı)** | Minimum 14 zorunlu regresyon kapısı + `skill25_dml` koşuldu; tam süit sonucu SKILL25 raporundadır ve P1 için yeniden üretilmedi |

## 6. SKILL26 §13 son rapor tablosu

| Alan | Sonuç |
|---|---|
| Git HEAD | `44fa1a0` (`SKILL26 P1: hizli literal INSERT, flat put yazma kumesi, toplu ExistsMany`); P0 `b42e1ce`; ölçüm A `.out` HEAD_SHA `b42e1ce` (P1 ağacı commit öncesi), B `.out` `44fa1a0` |
| Değiştirilen dosyalar | `VDbBackendApi.pas` (+9/-0), `VDbBackendV3.pas` (+276/-45), `VDbTable.pas` (+477/-0), `VDbExecutor.pas` (+15/-1) |
| Önceki p50 | Profil A: bulk 100K `268770 us` (2,792×), bulk 1M `3114108 us` (2,593×), autocommit 10K `4325332 us` (1,178×), autocommit 100K `45076947 us` (1,137×). Profil B: bulk 100K `264474 us` (2,801×), bulk 1M `3093879 us` (2,629×) |
| Yeni p50 | Profil A: bulk 100K `137219 us` (1,287×), bulk 1M `2222856 us` (1,929×), autocommit 10K `4280596 us` (1,091×), autocommit 100K `45579094 us` (1,166×). Profil B: bulk 100K `136190 us` (1,444×), bulk 1M `2157081 us` (1,816×) |
| Önceki p95 | Profil A: bulk 100K `284340 us`, bulk 1M `4424000 us`, autocommit 100K `47919998 us`. Profil B: bulk 100K `291565 us`, bulk 1M `3151151 us` |
| Yeni p95 | Profil A: bulk 100K `152097 us`, bulk 1M `2290028 us`, autocommit 100K `46498993 us`. Profil B: bulk 100K `150841 us`, bulk 1M `2337196 us` |
| SQLite oranı | Bulk 100K: **1,287× A / 1,444× B** (hedef ≤1,5× PASS); bulk 1M: **1,929× A / 1,816× B** (FAIL); autocommit 10K A 1,091× PASS / 100K A 1,166× FAIL; A gate_3x 10/10 PASS; B gate_3x 7/10 PASS, 3 FAIL (`range_delete_10k` 3,348×, `range_delete_100k` 3,010×, `update_100k` 3,150×) |
| RAM kullanımı | Benchmark aracında RSS alanı yok (ölçülmedi). Ayrı tek koşu VDB tepe çalışma kümesi: 100K ~68,2 MB, 1M ~471,8 MB; SQLite RAM ölçülmedi |
| Checksum | Tüm 10 iş yükü × 2 profil × 30 tekrarda SQLite ile birebir eşleşti; örn. bulk 100K `5772200516085585595`, bulk 1M `5513908714914003675` |
| Crash testleri | `wal_crash` (WSL 14 kapı) PASS; `wal_recovery` 27 PASS; `skill25_dml` C1–C8 kill -9 crash/atomicity dahil 78 PASS / 0 FAIL |
| Regresyon testleri | WSL 14/14 PASS (`REGS_FAILED=0`), Windows `stale_idx` 22 PASS, `skill25_dml` 78 PASS; tam 112 kapı P1 için NOT-RUN |
| Son karar | **FAIL** — SKILL26 §10 ilk hedef tablosunun tamamı karşılanmadı (bulk 1M >1,5×, autocommit 100K A >1,1×, update/range hedefleri P2/P3, Profil B 3 adet gate_3x FAIL); P1'in bulk 100K optimizasyonu ve kod/veri/crash/regresyon doğrulaması PASS. P2'ye geçiş için P1 doğrulaması tamam; ancak performans hedefleri açık kalemdir. |
