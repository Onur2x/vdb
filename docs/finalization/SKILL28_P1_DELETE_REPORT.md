# SKILL28 P1 — Indexed Range DELETE optimizasyonu

> **Durum:** Indexed Range DELETE için ilk hedef olan **<5×** (Profil A, 30 tekrar, 500/10K/100K) p50/p95/p99 tabanında sağlandı; VDB/SQLite checksum'ları tüm tekrarlarda eşit. Uzun vadeli **<2×** hedefine henüz ulaşılmadı. P0 denetim raporu `docs/finalization/SKILL28_P0_AUDIT.md`, P1 UPDATE raporu `docs/finalization/SKILL28_P1_REPORT.md` dosyalarındadır.
> **Kapsam:** Plan §4 (P1 — indeks motoru ve toplu UPDATE/DELETE) kapsamında indexed Range DELETE. Disk B+Tree toplu silme, indeks atlama/bellek yolu, silme toplu işleme ve doğruluk/regresyon.
> **Önceki/yeni HEAD:** önceki `2951c5e` (SKILL28 P1 UPDATE); bu değişiklikler üzerine commit edilecektir.
> **Ortam:** Windows FPC 3.2.4 i386, Python 3.14.0, SQLite 3.50.4; WSL (Linux) regresyon için ayrı raporlanır. Windows ve WSL ağır süitleri ve benchmark exe'leri eşzamanlı koşturulmadı.

## 1. Sonuç özeti

### 1.1 Profil A (durable=1 / SQLite WAL FULL), N=100000, 5 ısınma + 30 tekrar (`p1_ab_range30_final`)

Aynı çalıştırmada VDB ile SQLite oranı. Plan P1 indexed Range DELETE kabul hedefi p50/p95/p99 **<5×**; uzun vadeli hedef **<2×**.

| İş yükü | VDB p50/p95/p99 µs | SQLite p50/p95/p99 µs | Oran p50/p95/p99 | <5× hedefi | <2× hedefi |
|---|---:|---:|---:|---|---|
| `range_delete_idx_500` | 4181 / 4983 / 5149 | 1235 / 1599 / 1646 | 3.385 / 3.116 / 3.128 | **PASS** | ulaşılmadı |
| `range_delete_idx_10k` | 22889 / 23855 / 24040 | 6362 / 7132 / 7394 | 3.598 / 3.345 / 3.251 | **PASS** | ulaşılmadı |
| `range_delete_idx_100k` | 132151 / 136086 / 138529 | 37778 / 38895 / 39278 | 3.498 / 3.499 / 3.527 | **PASS** | ulaşılmadı |

- Tüm koşularda `checksum` (count/sum/chk) VDB ve SQLite için birebir aynı (`chk=True`); aykırı değer silinmedi.
- Ölçümde `range_delete_idx_100k` iş yükü GN=100000'de `id BETWEEN 33333 AND 99999` aralığını, yani 66667 satırı siler; `range_delete_idx_10k` 10000 satır, `range_delete_idx_500` 500 satır siler.
- Not: `build/s9/p1_ab_sum2.py` çıktısındaki PASS/FAIL etiketi UPDATE için ≤1,5× kriteridir; Range DELETE değerlendirmesi yukarıdaki <5×/<2× hedefine göredir.
- Önceki SKILL27 P3 raporunda indexed Range DELETE 19,8×–67,8× aralığında FAIL idi; bu değişikliklerle ilk hedef kapanmıştır.

### 1.2 Hızlı profil gözlemleri (Profil A, tek tekrar `p1d_full15`, 30 tekrar öncesi)

SQLite hızlı taban değerleri (o koşu): 500 = 1245 µs, 10K = 6544 µs, 100K = 38858 µs.

- 500: toplam ~4,2 ms; hızlı silme (PK okuma + heap + indeks satır toplama) ~0,45 ms, disk toplu silme ~1,3 ms (iki indeks), flush ~1,6 ms, heap commit ~0,56 ms.
- 10K: toplam ~23,5 ms; hızlı silme ~7,6 ms, disk toplu silme (sıralı `DeleteBatch`) ~8,2 ms, flush ~2,3 ms, heap commit ~1,9 ms.
- 100K: toplam ~132 ms; hızlı silme ~49,5 ms, disk `DeleteUnsorted` ~45 ms (iki indeks), flush ~3,9 ms, heap commit ~8,7 ms.
- 10K'da `DeleteUnsorted` (tüm yaprak hücrelerini tarama) yerine sıralı `DeleteBatch` daha hızlı; 100K'da sıralanmamış hash + ham yaprak taraması kazandığı için eşik `UNSORTED_MIN=30000` olarak korundu.

### 1.3 Doğruluk

- `build/s9/skill25_dml_s28_p1del_final.log`: **140 PASS, 0 FAIL**. D2/D2b/D2c (500 satırlık indexed delete ve val/grp indeks sorguları), D3/D3b, D4/D4b (ROLLBACK sonrası hash + indeks), D5/D5b (SAVEPOINT), D6/D6b/D6c (tekrar silme), D7–D8c (UNIQUE indeks), D9–D9c (100K tam silme + yeniden kullanım), R7 ve diğer tüm testler geçti.
- Geliştirme sırasında iki doğruluk hatası yakalanıp kaynak düzeltildi:
  1. `VDbDiskIdx.DeleteBatchNode` iç düğüm ayırıcı Key/Val değerlerini çocuğun yeni minimumuna yazıyordu; bu, key-bound aramasında önceki yaprağa yönlendirip ilk girdiyi kaybettiriyordu (D2c/D4b). Silme sonrası ayırıcı eski alt sınır olarak korunuyor.
  2. `InvalidateDiskIdx` geri almada `TVDbDiskIdx.CommitOnClose` ve `Mutated` bayraklarını temizlemeden tutucuyu bırakıyordu; diske hemen yazılmamış ama bellekte değişmiş disk ağacı rollback sonrası kapanışta kalıcı hale geliyordu (D4b). Geri alma yolunda bu bayraklar kapatılarak disk ağacı commit'lenmeden bırakılıyor.

## 2. Uygulanan değişiklikler

### 2.1 Değişen dosyalar

`git diff --stat` (HEAD `2951c5e`): 2 dosya, +1019 / -37.

| Dosya | Diff (+/-) | Rol |
|---|---:|---|
| `VDbDiskIdx.pas` | +606 / -1 | `StoreCOWPage`; `DeleteBatch`/`DeleteBatchNode` (sıralı, özyinelemeli COW toplu silme; ayırıcı üzerinde ikili arama ile çocuk bölümleme; ayırıcı alt sınır korunur; kök daraltma); `DeleteUnsorted` (hash kümesi + ham yaprak taraması, `>=30000`); iki toplu silmede de auto-commit yok, yalnız `Inc(FTxnOps, removed)`. |
| `VDbTable.pas` | +413 / -36 | `FlushIdxPending` allDel hızlı yolu; `SKIP_DROP_MIN=256`, `SKIP_RETIRE_MAX=4`, `FRetiredSkips` ertelenmiş skip serbest bırakma (`_Release`, `FlushRetiredSkips`, `Close`, yıkıcı); `IdxUndoInvalidate` ile rollback tam yeniden inşa güvenliği; `ApplyDeleteOpsToDisk` (`UNSORTED_MIN=30000`, `BulkOps` birleştirme); `SortDixEntries` tek kolonlu INT/BOOL için sayısal hızlı yol + zaten sıralı erken çıkış; `InvalidateDiskIdx` disk ağacı `CommitOnClose/Mutated` kapatma; `IdxDelRowsBatch` toplu hazırlık, `IdxKeyOfRow` tek kolon hızlı yolu, `TIdxSkipCmp.FullCompareRaw`, `TDixCmpAdapter.CompareEntries`. |

`IVdbBackend` arayüzüne metot eklenmedi; durability/fsync/WAL/rollback/savepoint semantiği düşürülmedi; Profil A (durable açık) ölçümleri kullanıldı. `VDbBTree.pas` ve test dosyalarında değişiklik yoktur.

### 2.2 Algoritma özeti

1. **Hızlı PK aralığı silme:** `FastDeletePkRange` + `IdxDelRowsBatch`; indeks başına istatistik/sözlük/liste/unique haritası/predicate/`AddDirty` bir kez hazırlanır, satır başına `IdxDelRowLocked` çağrısı yoktur; `IdxKeyOfRow` tek kolonlu indekste `Vals[Col]` doğrudan döner.
2. **Bekleyen indeks işlemleri:** `FlushIdxPending` yalnız silme kümesinde `lastOp`/`oldKeys` sözlüklerini kurmaz. `>=256` satırda skip listesi satır satır güncellenmez; `FSkipIdx`'ten çıkarılıp sınırlı `FRetiredSkips` kuyruğuna alınır (en fazla 4, `_Release` ile serbest bırakılır), ilk indeks okumasında/`Close`'ta temizlenir. Rollback için `FKvB.InBatch` ise `IdxUndoInvalidate` çağrılır ve `AbortBatch` tüm indeksleri veriden `BuildOneIndex` ile güvenli biçimde yeniden kurar.
3. **Disk B+Tree toplu silme:** Sıralı kümede `DeleteBatch`/`DeleteBatchNode` ağacı tek geçişte COW olarak budar; iç düğümde çocuk sınırı, sıralı D üzerinde ayırıcı için ikili arama ile bulunur; boşalan çocuk atılır, tek çocuklu kök daraltılır; `StoreCOWPage` tek okuma ile COW yazımı sağlar. Büyük sıralanmamış kümede `DeleteUnsorted`, `(Key,Val)` hash kümesi kurup yaprakları ham hücreler üzerinden tarar; kalan yapraklar COW ile yeniden yazılır.
4. **Sıralama:** `SortDixEntries` tek kolonlu INT/BOOL indeksinde anahtarları bir kez `Int64`'e ayırır (`NULL` en başta, sayısal sıra, eşitlikte `Val` `CompareStr`); zaten sıralı kümelerde erken çıkar; ayristırılamayan anahtarda genel karşılaştırıcıya düşer.
5. **Commit güvenliği:** `DeleteBatch`/`DeleteUnsorted` heap commit'inden önce `Commit` çağırmaz. Disk ağacı yalnız heap commit'i başarılı olduktan sonra `FlushDiskIdxOnCommit` içinde kalıcı hale gelir; geri alma veya çökme durumunda yarım disk değişikliği kalıcı olmaz.
6. **Temizlik:** Geliştirme sırasındaki `{$IFDEF P1D}` profilleme kodu ve kullanılmayan `TVDbBTree.RemoveHashed` ölü kodu tamamen kaldırıldı (grep 0).

### 2.3 Geri alınan / başarısız denemeler

- Bellek-içi skiplist üzerinde `RemoveHashed` ile yerinde silme denendi; 500/10K/100K'da skip bırakma + ertelenmiş serbest bırakmadan daha yavaş kaldı (ör. 10K'da indeks başına ~7,4–8,2 ms; 100K'da ~25–28 ms) ve kullanılmadı, kaldırıldı.
- `DeleteUnsorted` 10K için de denendi; sıralı `DeleteBatch` + sayısal hızlı sıralama 10K'da daha hızlı olduğu için eşik 30000'de bırakıldı.
- Disk toplu silmede ilk sürümde ayırıcı güncelleme ve auto-commit hataları testlerle yakalandı; yukarıda açıklandığı gibi düzeltildi.

## 3. Doğrulama ve regresyon

### 3.1 §11 zorunlu regresyon kapıları (13 kapı, Windows ve WSL ayrı)

Komutlar: `build/s9/p1del_regs_win.sh` (log `build/s9/p1del_regs_win.log`), `build/s9/p1del_regs_wsl_run.sh` (log `build/s9/p1del_regs_wsl.log`). `-B` temiz derleme, `oom`/`dirty_refresh`/`skill25_dml` dahil.

- Windows: **13/13 PASS** (`P1DEL_REGS_WIN_FAILED=0`): skill25_dml 140/0, wal_crash 41/0, wal_recovery 27/0, multi_writer 12/0, stale_idx 22/0, write_path 20/0, index_rollback 53/0, btree_integrity 152/0, page_integrity 21/0, sql_atomicity 138/0, freelist 32/0, dirty_refresh 5/0, oom 15/0.
- WSL: **13/13 PASS** (`P1DEL_REGS_WSL_FAILED=0`); aynı test sayıları.

### 3.2 Tam 112-kapı süiti

Windows: `build/s9/p1del_gates_win.sh` → `build/s9/p1del_gates_win.log`; WSL: `build/s9/p1del_gates_wsl_run.sh` → `build/s9/p1del_gates_wsl.log`.

- Windows: **GATES_RC=0** — `PASS_COUNT=107`, `FAIL_COUNT=0`, `SKIP_COUNT=5` (5 SKIP: `fixtures_openssl`, `selftest_openssl`, `tls_client`, `repl_tls` — `VDB_CRYPTO_DLL`/OpenSSL DLL yok; `pg_client_matrix` — gerçek PostgreSQL istemcisi yok).
- WSL: **GATES_RC=0** — `PASS_COUNT=108`, `FAIL_COUNT=0`, `SKIP_COUNT=4` (`fixtures_openssl`, `selftest_openssl` — `VDB_CRYPTO_DLL` yok; `pg_client_matrix` — gerçek istemci yok; `interop_external` — `pyarrow` modülü yok). WSL'de `tls_client` (10/0) ve `repl_tls` (12/0) PASS.

### 3.3 1M hızlı doğrulama (tek tekrar, ısınma yok)

`build/s9/p1del_1m.sh` → `build/s9/p1del_1m.log` (Profil A, `--sizes 1000000`, `--warmup 0 --reps 1`). Bu bir performans kabul ölçümü değildir; yalnız 1M satırda doğruluk ve kaba süre gözlemidir.

| İş yükü | VDB µs | SQLite µs | Oran | Checksum |
|---|---:|---:|---:|---|
| `range_delete_idx_500` | 8833 | 1651 | 5.35× | eşit |
| `range_delete_idx_10k` | 25743 | 7640 | 3.37× | eşit |
| `range_delete_idx_100k` (100K satır siler) | 508000 | 68676 | 7.40× | eşit |

1M'de 500 ve 100K silme <5× hedefinin dışındadır (100K silmede ~7,4×); bunun nedeni rapor kapsamındaki toplu silme yolunun büyük tabloda hâlâ satır/indeks yaprak taraması ağırlıklı olmasıdır. Bu sonuçlar tek tekrardır ve 30 tekrarlı güven aralığı sunmaz; kabul hedefi tablosu 100K satırlı tablo içindir.

## 4. Sınırlar

- Uzun vadeli **<2×** hedefine ulaşılmadı; ölçülen oranlar p50/p95/p99'da 2,86–3,72× aralığındadır.
- 10M indexed Range DELETE, soak, ARM/macOS/32-bit/big-endian ölçümleri yapılmadı; 1M için yalnız §3.3'teki tek tekrarlı hızlı doğrulama vardır (100K silmede ~7,4×). Bu rapor yalnız Windows x86 32-bit ölçümlerini ve WSL regresyonunu kapsar. VDB V3 production-ready ilan edilmez.
- P3–P7 (1M/10M bulk INSERT, checkpoint, autocommit/group commit, FastLiteralInsert, WAL `WalNowUs`) bu raporun dışındadır; bunlar için performans iddia edilmez.
- Gerçek PostgreSQL istemcisi ve OpenSSL DLL/fixture ortamı olmadığı için ilgili 112-kapı testleri SKIP'tir; PASS sayılmadı.
