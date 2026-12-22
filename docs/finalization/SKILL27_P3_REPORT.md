# SKILL27 P3 — Range DELETE: sayfa-bazlı silme, konum ipuçları ve indeksli yol

> **Durum:** P3 kod değişiklikleri ve doğrulama kapıları tamamlandı; **indexed (ikincil indeksli) Range DELETE kabul hedefi dışındadır** (§3'e bakın). Kod ve bu rapor `origin main`'e push edilir.
> **Kapsam:** SKILL27 §4 P3 zorunlu testleri, §10 Range DELETE 10K/100K hedefleri, §11 regresyon ve tam 112-kapı süiti, §12 önce/sonra ölçüm tablosu, §13 raporlama. P4/P5/P6/P7 bu raporun dışındadır.
> **Önceki/yeni HEAD:** önceki `0ed0cb6a09f773315f2cb89ea16670a6254b954f` (SKILL27 P2); bu değişikliklerin üzerine commit edilecek.
> **Ortam:** Windows FPC 3.2.4 i386, Python 3.14.0, SQLite 3.50.4; WSL (Linux) ayrı raporlanır. Windows ve WSL ağır süitleri eşzamanlı koşturulmadı, benchmark exe'leri paralel koşturulmadı.

## 1. Sonuç özeti

### 1.1 Profil A (durable=1 / SQLite WAL FULL), N=100000, 1 ısınma + 30 tekrar

Aynı çalıştırmada VDB ile SQLite oranı (`ratio_vdb_over_sqlite_p50`); hedef p50/p95 ≤1,5×, p99 ≤2,0×.

| İş yükü | HEAD (baseline) p50/p95/p99 µs | Yeni p50/p95/p99 µs | SQLite (yeni koşu) p50/p95/p99 µs | Yeni oran p50/p95/p99 | Sonuç |
|---|---:|---:|---:|---:|---|
| `range_delete_500` (unindexed) | 646 / 1095 / 1278 | 589 / 698 / 2283 | 465 / 574 / 606 | 1.267 / 1.216 / **3.77** | p50,p95 **PASS**; p99 tek aykırı değer (max 2283, min 556) **FAIL** |
| `range_delete_10k` (unindexed) | 1721 / 2070 / 2234 | 1699 / 2094 / 2097 | 1144 / 1946 / 2182 | 1.485 / 1.076 / 0.961 | **PASS** (p50 sınırda) |
| `range_delete_100k` (unindexed) | 9159 / 15463 / 15859 | 9335 / 10505 / 11398 | 7031 / 7975 / 8643 | 1.328 / 1.317 / 1.319 | **PASS** |
| `range_delete_idx_500` (indexed) | 89010 / 92560 / 95278 | 90235 / 92586 / 92701 | 1331 / 2104 / 2293 | 67.8 / 44.0 / 40.4 | **FAIL** |
| `range_delete_idx_10k` (indexed) | 164778 / 173278 / 195212 | 163121 / 167356 / 172258 | 6416 / 7144 / 7334 | 25.4 / 23.4 / 23.5 | **FAIL** |
| `range_delete_idx_100k` (indexed) | 779207 / 809598 / 973089 | 778253 / 808532 / 815066 | 39208 / 41339 / 41937 | 19.8 / 19.6 / 19.4 | **FAIL** |

- **Unindexed Range DELETE 10K/100K:** 30 tekrarlık resmi A/B'de p50/p95/p99 hedefleri içinde. `range_delete_500` p99'u tek bir `2283 µs` aykırı değerden geliyor (dağılımın geri kalanı 556–~700 µs); bu dürüstçe FAIL olarak kaydedildi, aykırı değer silinmedi/elenmedi.
- **Indexed Range DELETE:** hızlı PK yolu çalışıyor ve doğruluk testleri yeşil, ancak ikincil indeksin kalıcı (disk) B+Tree güncellemesi satır başına ve commit başına çok pahalı; SQLite'a karşı 20–68× yavaş. Bu bir kabul hedefi açığıdır; PASS sayılmadı.
- Tüm checksum/count/sum/min/max değerleri VDB ve SQLite'ta birebir aynı (örn. `range_delete_100k` count=33333 sum=555527778 chk=14958776395818220822; `range_delete_10k` count=90000 sum=4616625000 sum_grp=405000 chk=14583417982282482312).
- 1M/10M ölçümü P3'te yapılmadı (P4/P5 kapsamı); bu rapor 1M/10M performansı iddia etmez. VDB V3 "SQLite seviyesi / production-ready" ilan edilmez.

## 2. Uygulanan değişiklikler

### 2.1 Değişen dosyalar

`git diff --stat` (HEAD `0ed0cb6`): 13 dosya, +1266 / -232.

| Dosya | Diff (+/-) | Rol |
|---|---:|---|
| `VDbBackendApi.pas` | +19 / -0 | Opsiyonel `IVdbBatchLocDir` (`GetLocationsDir`) ve `IVdbBatchDeleteHinted` (`BatchDeleteExistingKeysHinted`) arayüzleri. `IVdbBackend`'e metot **eklenmedi**. |
| `VDbBackendV3.pas` | +176 / -59 | `BatchDeleteExistingKeysHinted` / `BatchDeleteImplHinted` flat write-set silme (`FlatHintPage/FlatHintSlot/FlatHintDir`); `ApplyBatch` flat delete (`FEng.BatchDeleteWithOldHinted`); `CommitBatch` hata kurtarma yolu; geçici `APPLPROF` (`APBATCH`) temizlendi. |
| `VDbCrc32.pas` | +57 / -17 | Windows'ta `RtlComputeCrc32` (ntdll); diğer platformlarda slice-by-16 fallback; `VDbCrc32Of16` (WAL v2 16B başlık CRC). |
| `VDbExecutor.pas` | +4 / -2 | Range DELETE çağrılarında `CanFastPkRangeDelete(Table, True)` (indeksli hızlı yol); UPDATE çağrıları varsayılan `False` kalmaya devam ediyor. |
| `VDbPageEngine.pas` | +54 / -11 | `BatchDeleteWithOldHinted` yönlendirmesi; `RecoverAfterDurabilityFailure`/kurtarma yolu incelemesi; geçici `DCOMMIT` temizlendi. |
| `VDbPageHeap.pas` | +398 / -80 | `BatchDirFindEx` hint hızlı yolu (`FBatchOrdered`/`FBatchHasDup`); `BatchDeleteWithOldEx` sayfa-bazlı toplu silme, tombstone mark doğrulaması ve fallback; `BatchDirFind`/`BatchDeleteWithOld` uyum sarmalayıcıları; `PrefetchDirPtr` (`{$IF defined(CPUX86)}`); cell-loop micro-opt; geçici `BDIR`/`DBGDEL` enstrümantasyonu temizlendi (mevcut `{$IFDEF APPLPROF}` DBGDEL HEAD'de de vardı, dokunulmadı). |
| `VDbPageStore.pas` | +49 / -7 | **Kritik hata düzeltmesi:** `DiscardView`/`DropCache`/`DropCacheForFullRefresh` ve `LoadFrame`/`GetPageInternal`/`GetPageIdx` hata bloklarında `TxnListMark` (ve `TxnMark`) sıfırlama; `DropCache` sonunda `FTxnDirtyCount := 0`. |
| `VDbPageWal.pas` | +44 / -2 | `ReserveFrames(ACount)` + `BufHashReserve`; `VDbCrc32Of16`; WAL v2 16B başlık CRC kullanımı. |
| `VDbTable.pas` | +264 / -46 | `TPkOrdCache.HintDir` (+1 kodlama), `TPkOrdCache.NeedHints`; `PkOrdFillHints`; `FastDeletePkRange` hızlı collect + `Move` splice/compaction, indeksli yolda `BatchGetFlat`+`VDbDecodeRawRowP`; `IdxDelRowsBatch`; `CanFastPkRangeDelete(Table, AllowIndexed)`; geçici `CBPOST/FDPK/CBFLUSH/CBPREP` temizlendi. |
| `tests/bench_scale/write_gates.lpr` | +11 / -5 | `range_delete_idx_500/10k/100k` iş yükleri; `SetupSchema('idxdel')` iki tekil indeks; geçici `RDSPLIT` temizlendi. |
| `tests/bench_scale/write_gates.py` | +12 / -3 | `EXTRA_WORKLOADS` indexed range DELETE; `idxdel` şeması ve SQLite tarafı. |
| `tests/page_integrity/page_integrity.lpr` | +63 / -0 | `TestCrc32Gate`: slice-by-16 / `RtlComputeCrc32` / `VDbCrc32Of16` eski algoritmayla bit-bit eşdeğerlik kapısı. |
| `tests/skill25_dml/skill25_dml.lpr` | +117 / -0 | P3 §4 testleri: C2b/C3b/C4b indexed crash; D1–D9c indeksli range DELETE 500/10K/100K, ROLLBACK, SAVEPOINT, aynı aralığa tekrar DELETE, UNIQUE indeks silme/geri alma, 100K tam silme ve yeniden kullanım. |

### 2.2 Yeni algoritma ve kaldırılan iş

1. **Hint zinciri:** `TPkOrdCache.HintDir` (+1 kodlama, 0=bilinmiyor) → `PkOrdFillHints` (`IVdbBatchLocDir.GetLocationsDir`) → `FastDeletePkRange` (`IVdbBatchDeleteHinted.BatchDeleteExistingKeysHinted`) → `BatchDeleteImplHinted` flat write-set (`FlatHintPage/FlatHintSlot/FlatHintDir`) → `ApplyBatch` flat delete (`FEng.BatchDeleteWithOldHinted`) → `TVdbHeap.BatchDeleteWithOldEx` / `BatchDirFindEx`.
2. **Hint doğrulama maliyeti:** `FDir[hdi]` rastgele okuması kaldırıldı; `BatchDirFindEx` hintli yolda tüm ipuçları geçerliyse `FBatchItems` doğrudan doldurulur. Gerçek anahtar/sayfa/slot doğrulaması silme döngüsünde (`PageGetCell`/inline slot + `ck <> Keys[ci]`) yapılır; tutmayan ipucu retry → `DeleteWithOld` → `AppendDeletedOrRestore` fallback'ine gider.
3. **Sıralama:** `FBatchOrdered`/`FBatchHasDup` takip edilir; `BatchDeleteWithOldEx` `FBatchOrdered` ise `SortBatchHeapItems` atlanır.
4. **Sayfa-bazlı toplu silme:** Adaylar tek taramayla belirlenir (`FastDeletePkRange` lower_bound/upper_bound + mezar taşı atlama); heap tombstone işlemleri sayfa bazında gruplanır; aynı sayfada pin/unpin azaltılır (`GetPageIdx` sayfa başına bir kez); tombstone doğrulaması `FDir[di].Key = Keys[ci]` ve `Used=1`; uyuşmazsa `DirFind` fallback (`nMarkFallback`). Yalnız gerçekten silinen hücreler için `(FBatchMarkDir[m], ck)` toplanır. Boş sayfalar `FreeEmptyPages` ile toplu serbest bırakılır; freelist kuralları korunur.
5. **Index undo ve tekrar silme:** `IdxDelRowsBatch` tek `FIdxCs` altında satır sırasıyla `IdxDelRowLocked(T, Rows[i], Pks[i], -1)` çağırır; partial/ifade/UNIQUE/undo/PK lazy silme korunur. Aynı transaction içinde ikinci kez silinen satır `TIdxOp.IsDel` son durumuyla idempotent uygulanır (`FlushIdxPending` `lastOp`/`oldKeys`).
6. **İndeksli hızlı yol:** `FastDeletePkRange` `hasIdx` ise eski satırları `BatchGetFlat` ile `rawBuf`a toplar, `VDbDecodeRawRowP` ile `rows`/`pks` çözer; tid uyuşmazlığı/kısık satırda güvenle `Exit(False)` generic yola düşer. FK'si olan veya başka tablodan FK referansı alınan tablolar hızlı yoldan reddedilir.
7. **WAL ayırma:** `TVdbPageWal.ReserveFrames(ACount)` + `BufHashReserve` ile commit öncesi tek ayırma; `VDbCrc32Of16` WAL v2 16B başlık CRC; Windows `RtlComputeCrc32`, diğer platformlarda slice-by-16.
8. **Mikro-optimizasyonlar:** `FastDeletePkRange` collect fast path + `Move` splice/compaction; hint dizileri `Move`/`FillChar`; `FBatchMarkDir/FBatchMarkKey` kalıcı dizileri; `TPkOrdCache.NeedHints`; `PrefetchDirPtr` inline prefetch (yalnız 32-bit x86); cell-loop micro-opt (`bi` kopyası, inline `ReserveOld` OOM sırası korunarak, `empty := PH^.SlotCount = 0`).
9. **Kritik doğruluk düzeltmesi — `failed_delete_consistency`:** 112-kapı Windows süitinde deterministik FAIL ediyordu (`afterapply_sonraki_commit_tasimaz`: kurtarma sonrası INSERT 21 WAL'e yazılmasına karşın taze okuyucuda görünmüyordu). Kök neden: `DiscardView`/`DropCache`/`DropCacheForFullRefresh` sonrası `FFrames[i].TxnListMark` sıfırlanmıyordu; `TxnListMark = FTxnId` kalan çerçeveler yeni işlemde `FTxnDirty` listesine yeniden eklenmediği için kurtarma sonrası commit'in WAL sayfa kümesi eksik kalıyordu. Düzeltme: ilgili döngülerde `TxnListMark := 0` (ve hata bloklarında `TxnMark := 0; TxnListMark := 0`), `DropCache` sonunda `FTxnDirtyCount := 0`. Bu düzeltme aynı zamanda `failed_delete_consistency` testini 56 PASS / 0 FAIL yaptı (`build/s9/p3_fdc_run6.log`, `-B` temiz derleme).

### 2.3 Geri alınan / başarısız denemeler

- `PrefetchDirPtr` asm koşulu `{$IF defined(CPUX64 or CPUX86)}` iken WSL Linux x86_64 derlemesinde `Unknown identifier "EAX"` hatası verdi; `{$IF defined(CPUX86)}` yapıldı (yalnız 32-bit x86'da etkin).
- `SortBatchMarkPairs` radix sıralaması ve 3 dizili (key/markKey) deneme yavaşlattı/karmaşıklık getirdi → kaldırıldı.
- `VDbCrc32` `-O2/-O3` derlemesi 2.9 µs ölçüldü, varsayılan optimizasyondan yavaş → varsayılan derleme korundu; `RtlComputeCrc32` yalnız Windows'ta etkin, WSL/Linux slice-by-16 fallback kullanır (ayrı CRC mikro-benchmark logu kalıcı saklanmadı; eşdeğerlik `page_integrity` `TestCrc32Gate` ile 21/0 doğrulandı).
- `DropCacheForFullRefresh` içine yanlışlıkla `HashReset`/`LoadMeta` eklenmişti (bellekteki daha yeni sayfa sayısı/freelist/LSN'yi diskten geri alabilirdi); orijinal sade `FClock := 0` sonuna geri döndürüldü, yalnız `TxnListMark := 0` + `FTxnDirtyCount := 0` bırakıldı.
- `failed_delete_consistency` teşhisinde test dosyasına geçici `DBGFA`/`DBGDP` satırları eklendi; kök neden bulunduktan sonra tamamen kaldırıldı (`git diff -- tests/failed_delete_consistency/failed_delete_consistency.lpr` boş).
- `SetupSchema('idx')` çoklu kolon indeks `ix_bench_grp_val` VDB'de `EVDbException: kolonda index var: grp` veriyor (VDB kuralı: aynı ilk kolona ikinci indeks yasak); benchmark şeması değiştirilmedi, indexed DELETE için ayrı `idxdel` şeması (iki tekil indeks) kullanıldı.

## 3. Performans (§12 önce/sonra)

### 3.1 Ölçüm komutları ve loglar

- Çalıştırma: `build/s9/p3_ab_run.sh A <exe> <out> <tag> 30`; her çağrı `C:\Python314\python.exe tests\bench_scale\write_gates.py --profile A --vdb-exe ... --out ... --reps 30 --warmup 1 --workloads range_delete_500,range_delete_10k,range_delete_100k,range_delete_idx_500,range_delete_idx_10k,range_delete_idx_100k --sizes 100000 --tag ...`.
- Baseline: `build/s9/p3_base/write_gates.exe` (HEAD `0ed0cb6` kaynağı + güncel benchmark harness'ı, `build/s9/build_p3_base.sh` ile `-B` derlendi); yeni: temiz release `build/s9/write_gates/write_gates.exe` (`build/s9/build_wg.sh`, RC=0).
- Çıktılar: `build/s9/p3_ab_A_base/write_gates_summary.csv` (baseline), `build/s9/p3_ab_A_new/write_gates_summary.csv` (yeni), ham koşular `work/` ve `write_gates.csv`; her iş yükünde `ERRORS=0`, `REPS_MIN_OK=yes`, `PROFILE_MATCH=yes`, 30 tekrar + 1 ısınma.
- Profil A: VDB durable=1, SQLite `PRAGMA journal_mode=WAL; PRAGMA synchronous=FULL`; aynı veri/sema/SQL/indeks, gerçek checksum + COUNT/SUM/MIN/MAX doğrulaması.

### 3.2 Ayrıntılı önce/sonra (Profil A, N=100000, 30 tekrar)

| İş yükü | Sürüm | p50 µs | p95 µs | p99 µs | min–max µs | Rows/sec (p50) | WAL bytes yazılan | WAL frame | fsync (adet / p50 µs) | Dirty sayfa | Commit / WAL µs (p50) | DB boyutu |
|---|---|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|
| `range_delete_500` | HEAD | 646 | 1095 | 1278 | 551–1278 | 773,994 | 32,948 | 8 | 1 / 389 | 8 | 45 / 30 | 4,796,416 |
| | Yeni | 589 | 698 | 2283 | 556–2283 | 848,896 | 32,948 | 8 | 1 / 350 | 8 | 46 / 29 | 4,796,416 |
| `range_delete_10k` | HEAD | 1721 | 2070 | 2234 | 1617–2234 | 5,810,575 | 485,708 | 118 | 1 / 508 | 118 | 225 / 143 | 4,796,416 |
| | Yeni | 1699 | 2094 | 2097 | 1613–2097 | 5,885,815 | 485,708 | 118 | 1 / 489 | 118 | 226 / 142 | 4,796,416 |
| `range_delete_100k` | HEAD | 9159 | 15463 | 15859 | 8754–15859 | 10,918,223 | 3,198,152 | 777 | 1 / 1712 | 777 | 1478 / 887 | 4,796,416 |
| | Yeni | 9335 | 10505 | 11398 | 8765–11398 | 10,712,373 | 3,198,152 | 777 | 1 / 1610 | 777 | 1462 / 879 | 4,796,416 |
| `range_delete_idx_500` | HEAD | 89010 | 92560 | 95278 | 86577–95278 | 5,617 | 32,948 | 8 | 1 / 761 | 8 | 50 / 33 | 4,796,416 |
| | Yeni | 90235 | 92586 | 92701 | 88348–92701 | 5,541 | 32,948 | 8 | 1 / 807 | 8 | 50 / 33 | 4,796,416 |
| `range_delete_idx_10k` | HEAD | 164778 | 173278 | 195212 | 161360–195212 | 60,688 | 485,708 | 118 | 1 / 875 | 118 | 292 / 154 | 4,796,416 |
| | Yeni | 163121 | 167356 | 172258 | 158461–172258 | 61,304 | 485,708 | 118 | 1 / 903 | 118 | 289 / 152 | 4,796,416 |
| `range_delete_idx_100k` | HEAD | 779207 | 809598 | 973089 | 757872–973089 | 128,336 | 3,198,152 | 777 | 1 / 3502 | 777 | 1406 / 843 | 4,796,416 |
| | Yeni | 778253 | 808532 | 815066 | 756102–815066 | 128,493 | 3,198,152 | 777 | 1 / 3557 | 777 | 1429 / 860 | 4,796,416 |

- Notlar: `Rows/sec` ilgili iş yükünün silinen satır sayısına göre hesaplanan değerdir (500/10k/100k). WAL bytes/frames VDB tarafında p50; SQLite tarafında `wal_bytes_written` raporlanmıyor (`-1`). DB boyutu SQLite unindexed 4096 B, indexed ~4,726,784 B. Checkpoint sayısı her iki tarafta da bu iş yüklerinde 0 (tek işlem, küçük WAL); RAM ölçümü bu harness'ta yoktur (yok sayılmadı, ölçülmedi).
- Yorum: Unindexed 100K'da p95 15,463 → 10,505 µs ve p99 15,859 → 11,398 µs belirgin iyileşti (dağılım kuyruğu kısaldı); p50 aynı seviyede (gürültü içinde, 9,159 vs 9,335 µs). Indexed yolda kazanç yalnız ~%1–2 (10K: 164.8 → 163.1 ms), hızlı PK yolu ve doğruluk çalışıyor ama darboğaz ikincil indeksin kalıcı disk B+Tree güncellemesi (`RebuildDiskIdxBulk`/`BuildSorted` tüm ağacı yeniden yazma + satır başına indeks anahtarı üretimi). Bu optimizasyon P3 kapsamında tamamlanmadı.

### 3.3 Tamamlayıcı ölçüm: B+Tree silme sonrası boş yaprak / fragmentasyon

`build/s9/p3_btree_frag.lpr` + `build/s9/run_btree_frag.sh` (`TVDbBTree`, MaxKeys=96, N=100000; log `build/s9/p3_btree_frag/run.log`):

| Senaryo | Kalan anahtar | Yükseklik | Yaprak | Ortalama doluluk | `CheckInvariants` |
|---|---:|---:|---:|---:|---|
| load | 100000 | 3 | 2083 | %50.01 | "" |
| rand50 (50K rastgele sil) | 50000 | 3 | 857 | %60.77 | "" |
| range_head33 (baştan 2/3 sil) | 66667 | 3 | 1388 | %50.03 | "" |
| range_mid33 (ortadan 2/3 sil) | 66667 | 3 | 1388 | %50.03 | "" |
| delete_all | 0 | 1 | 1 | %0.00 | "" |
| delete90 (%90 sil) | 10000 | 3 | 208 | %50.08 | "" |
| reinsert90 (90K yeniden ekle) | 100000 | 3 | 2082 | %50.03 | "" |

Boş yapraklar toplanıyor, ağaç gereksiz büyümüyor, tüm senaryolarda değişmezler boş (ihlal yok).

## 4. Doğrulama ve regresyon

### 4.1 §11 zorunlu regresyon kapıları (12 kapı, Windows ve WSL ayrı)

Komutlar: `build/s9/p3_regs_win.sh` (log `build/s9/p3_regs_win.log`), `build/s9/p3_regs_wsl_run.sh` (log `build/s9/p3_regs_wsl.log`).

| Kapı | Windows | WSL |
|---|---|---|
| `skill25_dml` | 136 PASS / 0 FAIL | 136 PASS / 0 FAIL |
| `wal_crash` | 41 PASS / 0 FAIL | 41 PASS / 0 FAIL |
| `wal_recovery` | 27 PASS / 0 FAIL | 27 PASS / 0 FAIL |
| `multi_writer` | 12 PASS / 0 FAIL | 12 PASS / 0 FAIL |
| `stale_idx` | 22 PASS / 0 FAIL | 22 PASS / 0 FAIL |
| `write_path` | 20 PASS / 0 FAIL | 20 PASS / 0 FAIL |
| `index_rollback` | 53 PASS / 0 FAIL | 53 PASS / 0 FAIL |
| `btree_integrity` | 152 PASS / 0 FAIL | 152 PASS / 0 FAIL |
| `page_integrity` | 21 PASS / 0 FAIL | 21 PASS / 0 FAIL |
| `sql_atomicity` | 138 PASS / 0 FAIL | 138 PASS / 0 FAIL |
| `freelist` | 32 PASS / 0 FAIL | 32 PASS / 0 FAIL |
| `dirty_refresh` | 5 PASS / 0 FAIL | 5 PASS / 0 FAIL |
| **Sonuç** | `P3_REGS_WIN_FAILED=0` (12/12) | `P3_REGS_WSL_FAILED=0` (12/12) |

### 4.2 Tam 112-kapı süiti

- Windows: `build/s9/p3_gates_win.sh` (log `build/s9/gates_s27_p3_win.log`): `GATES_RC=0`, `PASS_COUNT=107`, `FAIL_COUNT=0`, `SKIP_COUNT=5`, `KOSAN KAPI: 107`, `SONUC: PASS`. (`failed_delete_consistency` düzeltme sonrası PASS.)
- WSL: `build/s9/p3_gates_wsl_run.sh` (log `build/s9/gates_s27_p3_wsl.log`): `GATES_RC=0`, `PASS_COUNT=108`, `FAIL_COUNT=0`, `SKIP_COUNT=4`, `KOSAN KAPI: 108`, `SONUC: PASS`. (`failed_delete_consistency` 56/0 PASS.)
- SKIP'ler (Windows): `pg_client_matrix`, `fixtures_openssl`, `selftest_openssl`, `tls_client`, `repl_tls`. SKIP'ler (WSL): `pg_client_matrix`, `interop_external` (pyarrow yok), `fixtures_openssl`, `selftest_openssl`. SKIP'ler PASS sayılmadı; gerçek PostgreSQL sunucusu, pyarrow ve OpenSSL DLL/fixture ortamı yok.
- `failed_delete_consistency` tekil koşu: `one_gate_b.sh fdc tests/failed_delete_consistency/failed_delete_consistency.lpr` → 56 PASS / 0 FAIL (`build/s9/p3_fdc_run6.log`).

### 4.3 P3 zorunlu özel testler

- `skill25_dml` P3 bölümü: DELETE 500/10K/100K (indexed ve unindexed), aynı transaction'da DELETE+INSERT, DELETE+ROLLBACK, DELETE+SAVEPOINT, aynı aralığa tekrar DELETE (Affected=0 + indeks tutarlı), UNIQUE indeks silme/geri alma, 100K tüm satırları silme ve indekslerin boş kalması + yeniden kullanım, indeksli crash recovery + yeniden açılış indeks tutarlılığı (C2b/C3b/C4b, D1–D9c).
- `page_integrity` `TestCrc32Gate`: CRC eşdeğerliği; 21 PASS / 0 FAIL.
- `btree_integrity` 152/0, `freelist` 32/0, `index_rollback` 53/0, `wal_crash` 41/0, `wal_recovery` 27/0.

## 5. SKILL27 §13 kapanış tablosu

| Kriter | Durum | Kanıt / not |
|---|---|---|
| Unindexed Range DELETE 10K p50/p95 ≤1,5×, p99 ≤2× | **PASS** | 30-rep A/B: p50 1.485, p95 1.076, p99 0.961 (p50 sınırda) |
| Unindexed Range DELETE 100K p50/p95 ≤1,5×, p99 ≤2× | **PASS** | p50 1.328, p95 1.317, p99 1.319 |
| `range_delete_500` p99 ≤2× | **FAIL** | Tek aykırı değer 2283 µs (p99 oranı 3.77×); p50/p95 PASS |
| Indexed Range DELETE 500/10K/100K p50/p95 ≤1,5×, p99 ≤2× | **FAIL** | SQLite'a karşı 20–68×; kalıcı disk indeksi darboğazı (bkz. §3.2) |
| Indexed/unindexed tüm P3 doğruluk testleri | **PASS** | `skill25_dml` 136/0 her iki platform; checksum/count/sum SQLite ile aynı |
| §11 12 kapı regresyon (Windows + WSL ayrı) | **PASS** | 12/12 her iki platform |
| Tam 112-kapı süiti (Windows) | **PASS** | RC=0, 107 PASS, 0 FAIL, 5 SKIP |
| Tam 112-kapı süiti (WSL) | **PASS** | RC=0, 108 PASS, 0 FAIL, 4 SKIP |
| 1M/10M bulk INSERT | **NOT-RUN** | P4/P5 kapsamı; bu rapor iddia etmez |
| Soak / ARM / macOS / 32-bit big-endian | **NOT-RUN** | Yapılmadı; iddia yok |
| VDB V3 production-ready ilanı | **Yapılmadı** | §13 gereği; indexed DELETE açığı ve 1M/10M/soak kanıtı yok |

## 6. Not: disk alanı temizliği

P3 süitleri sırasında D: diski doldu (`No space left on device`, %100). Yalnız bu çalışmanın kendi geçici build çıktıları (`build/s9/p3_probe`, `pi_crc`, `wg_prof`, `wg_appprof`, `p3_base`, `tmp_*` ve önceki tamamlanmış gate dizinleri `gates_full31/32`, `gates_moved`, `gates_s27_win`, `gates_s27_win2`, `gates_s27_wsl2`, `gates_wsl9..13`) silindi; kullanıcı verisi veya kaynak dosya silinmedi. Kalan büyük dizinler: `ipc_red` (~65 GB), `gates_wsl10` (~71 GB), `valgrind2..4`, `regs_s26_p0/p1`, `skill25_tmp`, `regs_s27_p3_wsl`, `regs_s27_p3_win`, `gates_s27_p3_win`. A/B baseline exe'si (`p3_base`) silindikten sonra `build_p3_base.sh` ile yeniden üretildi.
