# SKILL28 P1 — UPDATE benchmark engelinin kaldırılması ve hedefe ulaşma

> **Durum:** P1 kod değişiklikleri, testler ve ölçümler tamamlandı. Profil A (durable=1 / SQLite WAL FULL) 10K ve 100K UPDATE iş yüklerinin tamamı (indexed/unindexed, tek-kolon ve tüm-satır) p50/p95 ≤1,5× ve p99 ≤2× hedefleri içinde. P0 denetim raporu ayrı dosyadadır: `docs/finalization/SKILL28_P0_AUDIT.md`.
> **Kapsam:** SKILL28 P0 (7 soru), P1 şema düzeltmesi + yeni workload'lar + P1 testleri + P1 hızlandırma + §11 regresyon (13 kapı) + tam 112-kapı süiti. P2 Range DELETE önceki raporun (SKILL27 P3) kapsamındadır; P3 (checkpoint + 1M/10M bulk INSERT) bu raporun dışındadır.
> **Önceki/yeni HEAD:** önceki `b6f01fe1d7847c389aa36d32580c5c98c394820d` (SKILL27 P3); bu değişikliklerin üzerine commit edilecek.
> **Ortam:** Windows FPC 3.2.4 i386, Python 3.14.0, SQLite 3.50.4; WSL (Linux) regresyon için ayrı raporlanır. Windows ve WSL ağır süitleri ve benchmark exe'leri eşzamanlı koşturulmadı.

## 1. Sonuç özeti

### 1.1 Profil A (durable=1 / SQLite WAL FULL), N=100000, 1 ısınma + 30 tekrar (`p1_ab_30_final2`)

Aynı çalıştırmada VDB ile SQLite oranı (`ratio_vdb_over_sqlite_p50`); hedef p50/p95 ≤1,5×, p99 ≤2,0×.

| İş yükü | Başlangıç HEAD (P1 öncesi) p50/p95/p99 µs ve oran | Yeni p50/p95/p99 µs | SQLite (yeni koşu) p50/p95/p99 µs | Yeni oran p50/p95/p99 | Sonuç |
|---|---:|---:|---:|---:|---|
| `update_indexed` (grp=3, 10K satır) | 190497/193091/193843; 10.34/9.94/9.86× | 21715 / 24233 / 24728 | 18995 / 20251 / 22484 | 1.143 / 1.197 / 1.100 | **PASS** |
| `update_indexed_100k` (tüm N satır) | 2197794/2318389/2372516; 19.02/18.46/17.38× | 46528 / 56945 / 57154 | 102936 / 111010 / 128640 | 0.452 / 0.513 / 0.444 | **PASS** |
| `update_unindexed` (grp=3, 10K satır) | 66064/81752/111076; 6.80/7.42/9.71× | 10236 / 11372 / 12166 | 9191 / 10014 / 10852 | 1.114 / 1.136 / 1.121 | **PASS** |
| `update_unindexed_100k` (tüm N satır) | 577602/606603/607439; 8.92/6.18/5.73× | 35803 / 41331 / 44617 | 61446 / 68765 / 71641 | 0.583 / 0.601 / 0.623 | **PASS** |

Başlangıç sütunu (`build/s9/p1_ab_cur_win`, P1 hızlandırma öncesi aynı harness/schema) VDB'nin eski yavaş yolu gösterir; tüm checksum/count/sum değerleri VDB ve SQLite'ta birebir aynıdır (`chk=True`).

### 1.2 Profil A, N=10000, 1 ısınma + 30 tekrar

| İş yükü | P1 öncesi koşu (`p1_ab_30_10k`) oran p50/p95/p99 | Son koşu (`p1_ab_30_10k_qsort`) VDB p50/p95/p99 µs | SQLite p50/p95/p99 µs | Oran p50/p95/p99 | Sonuç |
|---|---:|---:|---:|---:|---|
| `update_indexed` | 1.174/1.326/1.221 PASS | 1684 / 1925 / 2056 | 1735 / 1962 / 2144 | 0.971 / 0.981 / 0.959 | **PASS** |
| `update_indexed_100k` | 0.461/0.447/0.583 PASS | 4125 / 4577 / 5841 | 9151 / 10330 / 10670 | 0.451 / 0.443 / 0.547 | **PASS** |
| `update_unindexed` | **1.703/1.902/2.274 FAIL** | 1310 / 2168 / 2227 | 1136 / 1842 / 1850 | 1.153 / 1.177 / 1.204 | **PASS** |
| `update_unindexed_100k` | 1.188/1.150/1.115 PASS | 4016 / 4399 / 5155 | 3374 / 3775 / 3848 | 1.190 / 1.165 / 1.340 | **PASS** |

- `p1_ab_30_10k` FAIL'inin kök nedeni: `SortBatchHeapItems` radix yolu 1000 satırlık UPDATE'te 3×65536 sayım dizisi temizliği yüzünden QSort'tan yavaştı (probe: update ~673-832 µs, commit ~1158-1390 µs; commit içi: put ~123-150 µs, undotag ~27-31 µs, wal ~160-295 µs, fsync ~423-611 µs). Eşik altında (`ACount < 8192`) karşılaştırmalı QSort'a dönüş yapıldı; 10K'da tüm iş yükleri PASS, 100K'da radix yolu korunuyor (`p1_ab_30_final2`).
- Checksum'lar VDB ve SQLite'ta eşit (örn. 10K `update_unindexed` chk=1288023525576404073; 100K `update_indexed_100k` chk=4848785264561582049).
- Not: `p1_ab_30_10k` (FAIL) ve `p1_ab_30_10k_qsort` (PASS) koşuları sistem yükü dalgalı dönemlerde alındı; oran aynı koşudaki SQLite'a karşıdır. 10K `update_indexed` P1 öncesi koşuda da PASS idi, son koşuda da PASS.

### 1.3 Doğruluk (P1 testleri)
- `tests/skill25_dml/skill25_dml.lpr`: I5 (indexed update), I5b (indexed update + savepoint), I6 (commit sonrası indexed kolon güncelleme), R7 (yeniden açılışta indexed update + index integrity). Yeni build ile `p1_dml_run.sh`: **140 PASS, 0 FAIL** (`build/s9/p1_dml_run.log`).
- Yeni workload'lar: `update_indexed_100k` (`UPDATE bench SET grp = grp + 1 WHERE grp >= 0`, ops=N) ve `update_unindexed_100k` (`UPDATE bench SET txt = 'upd' WHERE grp >= 0`, ops=N); mevcut `update_indexed`/`update_unindexed` `grp = 3` (N/10 satır). Tümü `kind='idx'`.
- Indexed/unindexed UPDATE + ROLLBACK ve SAVEPOINT testleri skill25_dml içinde mevcut (R/rollback kümesi) ve 13-kapı regresyonunda geçti.

## 2. Uygulanan değişiklikler

### 2.1 Değişen dosyalar

`git diff --stat` (HEAD `b6f01fe`): 12 dosya, +1573 / -473.

| Dosya | Diff (+/-) | Rol |
|---|---:|---|
| `VDbBTree.pas` | +47 / -0 | `TVDbSkipVisitFunc` + `TVDbBTree.CollectRangeVisit` (CountRange + SeekLeafAt/LeftmostLeaf + leaf.Next zinciri; Visit False → erken çıkış). |
| `VDbBackendV3.pas` | +190 / -115 | ApplyBatch fastGo/UndoApplied ve etiket sayacı geçersizleştirme (P0 Q5 OOM); commit yolu düzeltmeleri; P1PROF/P1T temizlendi. |
| `VDbExecutor.pas` | +138 / -12 | `ExecUpdate` hızlı yolu, `ExtractIndexPredicate`/`ExtractSimpleTextUpdate`, PK/indexed hızlı yollar. |
| `VDbPage.pas` | +30 / -30 | `PageCompact` yığın `tmpBuf` (OOM); sayfa düzeltmeleri. |
| `VDbPageEngine.pas` | +7 / -1 | Checkpoint/durability yolu bağlantıları. |
| `VDbPageHeap.pas` | +406 / -303 | `SortBatchHeapItems` 16-bit radix + `<8192` QSort eşiği; `BatchPatchGetFlat`/`BatchPutWithOld`/`BatchDeleteWithOldEx`/`BatchDirFind` hint doğrulama ve fallback; pin-leak try/finally (OOM); APPLPROF debug blokları korundu. |
| `VDbPageStore.pas` | +53 / -2 | Pin-leak/OOM try/finally düzeltmeleri. |
| `VDbTable.pas` | +502 / -1 | `VdbPatchTextConstRow`, `TP1PkCollect`/`P1PkVisit` (dense PK hızlı toplama), `FastUpdateByIndexRange` (op→bounds, `CountBounds`, `CollectRangeVisit`), `TIdxSkip.CollectRangeVisit`, `InvalidateColIdxCache`; P0 Q7 taşma kontrolleri; P1PROF temizlendi. |
| `tests/bench_scale/write_gates.lpr` | +12 / -3 | Yeni UPDATE workload'ları (`update_indexed_100k`, `update_unindexed_100k`). |
| `tests/bench_scale/write_gates.py` | +14 / -5 | `sqlite_setup('idx')` şema düzeltmesi (VDB'de aynı ilk kolona ikinci indeks yasak olduğu için `ix_bench_grp_val` kaldırıldı; iki motorda `ix_bench_grp(grp)` + `ix_bench_val(val)` eşdeğer, VDB kuralı değiştirilmedi); yeni workload'lar + `--sizes` desteği. |
| `tests/oom/oom.lpr` | +142 / -1 | OM8a/b/c (fastGo put OOM), OM9a/b/c (fastGo delete OOM). |
| `tests/skill25_dml/skill25_dml.lpr` | +32 / -0 | I5, I5b, I6, R7 P1 testleri. |

`IVdbBackend` arayüzüne metot eklenmedi; durability/fsync/WAL/rollback/savepoint semantiği düşürülmedi; Profil A (durable açık) ölçümleri kullanıldı.

### 2.2 Yeni algoritma ve kaldırılan iş
1. **Şema:** SQLite ve VDB'de eşdeğer tek-kolon indeksler (`ix_bench_grp(grp)`, `ix_bench_val(val)`); çoklu-kolon indeks kaldırıldı. VDB indeks kuralı değiştirilmedi.
2. **Indexed UPDATE hızlı yolu (`FastUpdateByIndexRange`):** `TryGetIdxSource` ile indeksten PK toplama; `TIdxSkip.CollectRangeVisit` → `VDbBTree.CollectRangeVisit` (aralık taraması, leaf zinciri, erken çıkış); `P1PkVisit`: `VDbParseInt` ile PK parse, PK'lar yoğunsa (`Keys[last]-Keys[0]=Count-1`) `pos := iv-PkBase`, değilse binary search; string `TIdxEntries` kopyası yok; `CountBounds` ile sonuç doğrulaması; disk/arr düşüşleri eski genel yolda kalır.
3. **Metin sabit UPDATE:** `ExtractSimpleTextUpdate` / `VdbPatchTextConstRow` (len ≤126, ASCII kontrolü, taşma kontrolleri); `VdbPatchIntRow` sınırları (1..8 bayt).
4. **Toplu yazım sıralaması:** `SortBatchHeapItems` 3-geçiş 16-bit radix (anahtar `(QWord(FPage) shl 16) or Slot`, kararlı); `ACount < 8192` için QSort (10K FAIL düzeltmesi). `BatchPatchGetFlat`/`BatchPutWithOld` sayfa-bazlı toplu yazım ve hint doğrulaması; yanlış/bayat ipucu güvenli fallback.
5. **Arka plan checkpoint:** `InstallPageCheckpoint`/`ApplyCheckpoint` ve arka plan checkpoint iş parçacığı ile senkron checkpoint darboğazı hafifletildi (semantik değişmedi).
6. **OOM/taşma düzeltmeleri (P0 Q5/Q7):** `PageCompact` yığın tampon; pin-leak try/finally; ApplyBatch geri alma yolları; 32-bit taşma sınırları.
7. **Temizlik:** Geçici `P1T`, `P1PROF` ve `SKILL28 debug` kodu tamamen kaldırıldı (grep 0).

### 2.3 Geri alınan / başarısız denemeler
- `SortBatchHeapItems` radix sıralaması küçük N'de (10K tabloda 1000 satır) yavaştı; radix tamamen kaldırılmadı, `<8192` eşiği ile QSort'a dönüş eklendi.
- 10K başlangıç koşusunda `update_unindexed` 1.70/1.90/2.27× FAIL olarak dürüstçe kaydedildi; düzeltme sonrası PASS (`p1_ab_30_10k_qsort`).
- Profil değişkenlikleri: sistem yükü nedeniyle aynı kodun 10K koşuları farklı mutlak süreler verdi; sonuçlar her zaman aynı koşudaki SQLite oranıyla değerlendirildi, aykırı değer silinmedi.

## 3. Doğrulama ve regresyon

### 3.1 §11 zorunlu regresyon kapıları (13 kapı, Windows ve WSL ayrı)
Komutlar: `build/s9/p3_regs_win_final.sh` (log `build/s9/regs_s28_p1_final_win.log`), `build/s9/p3_regs_wsl_run_final.sh` (log `build/s9/p3_regs_wsl_final.log`). `-B` temiz derleme, `oom`/`dirty_refresh`/`skill25_dml` dahil.

- Windows: **13/13 PASS** (`P3_REGS_WIN_FAILED=0`): skill25_dml 140/0, wal_crash 41/0, wal_recovery 27/0, multi_writer 12/0, stale_idx 22/0, write_path 20/0, index_rollback 53/0, btree_integrity 152/0, page_integrity 21/0, sql_atomicity 138/0, freelist 32/0, dirty_refresh 5/0, oom 15/0.
- WSL: **13/13 PASS** (`P3_REGS_WSL_FAILED=0`); aynı test sayıları.

### 3.2 Tam 112-kapı süiti
Windows: `build/s9/p3_gates_win_final.sh` → `build/s9/gates_s28_p1_final_win.log`; WSL: `build/s9/p3_gates_wsl_run_final.sh` → `build/s9/gates_s28_p1_final_wsl.log`.
- Windows: **GATES_RC=0** — `PASS_COUNT=107`, `FAIL_COUNT=0`, `SKIP_COUNT=5` (5 SKIP: `fixtures_openssl`, `selftest_openssl`, `tls_client`, `repl_tls` — `VDB_CRYPTO_DLL`/OpenSSL DLL yok; `pg_client_matrix` — gerçek PostgreSQL istemcisi yok).
- WSL: **GATES_RC=0** — `PASS_COUNT=108`, `FAIL_COUNT=0`, `SKIP_COUNT=4` (`fixtures_openssl`, `selftest_openssl` — `VDB_CRYPTO_DLL` yok; `pg_client_matrix` — gerçek istemci yok; `interop_external` — python3 var ama `pyarrow` modülü yok). WSL'de `tls_client` (10/0) ve `repl_tls` (12/0) PASS.

## 4. Sınırlar
- 1M/10M bulk INSERT, autocommit/group commit, FastLiteralInsert çok süreçli aynı-PK, WAL `WalNowUs` taşması ve bulk INSERT p95/p99 ölçümleri P3-P7 kapsamındadır; bu rapor bunlar için performans iddia etmez.
- Ölçümler tek makinede (Windows x86 32-bit FPC) ve WSL regresyonuyla sınırlıdır; ARM/macOS/big-endian/soak yapılmadı. VDB V3 production-ready ilan edilmez.
- P2 indexed Range DELETE kabul hedefi dışı (önceki SKILL27 P3 raporu); bu rapor P1 UPDATE iş yüklerini kapsar.
