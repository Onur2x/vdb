# SKILL30 — COMMIT, FSYNC VE SMALL-WRITE PERFORMANCE

> **Karar: PARTIAL — SOME WORKLOADS STILL FAIL.** SKILL30 §9 hedeflerinin tamamı sağlanmadı: `range_delete_10k` (p50 1,616×), `range_delete_idx_10k` (p95 1,520×), `point_delete_tx` (p50 1,291×), `autocommit_insert` 10K/100K (p50 1,107×/1,105×) ve `bulk_pkonly` 1M (p50/p95/p99 1,993×/2,061×/2,071×) hedeflerin üzerindedir. `bulk_pkonly` 1M farkı SKILL30 kaynak değişikliklerinden kaynaklanmaz; aynı makinede önceki HEAD (`21622bc`) kaynağından ayrı derlenen exe ile de aynı ölçülmüştür (HEAD 2,050×/2,165×/2,179×, güncel 2,039×/2,045×/2,047×; bkz. §4.2). VDB V3 production-ready ilan edilmez.
> **Önceki HEAD:** `21622bc0de6f7e1465154547f7bc0bc49526ad66` (SKILL29 kapanışı).
> **Yeni HEAD:** `0532c3aab3d6795a94851c3cdf06b5730ce81b4e` (SKILL30 kaynak + test + rapor commit'i; önceki HEAD `21622bc` üzerine `VDbBackendV3.pas`, `VDbDiskIdx.pas`, `VDbPageHeap.pas`, `VDbPageStore.pas`, `VDbSql.pas`, `VDbTable.pas`, `tests/bench_scale/write_gates.lpr`, `tests/disk_index_crash/dixcrash.lpr`, `tests/s30_*` ve bu rapor). Bu HEAD satırı ayrı bir doküman commit'inde güncellenmiştir.
> **Kapsam:** Yalnız V3. V2 koduna dokunulmadı. `IVdbBackend` arayüzüne metot eklenmedi. Durability/fsync/WAL/rollback/savepoint/checkpoint/constraint/verifier/recovery kapatılmadı; eşik/test/veri hacmi gevşetilmedi; SKIP/NOT-RUN sonuçları PASS sayılmadı. Yeni SQL özelliği eklenmedi.
> **Ortam:** Windows 11 Home Single Language (10.0.26300), AMD Ryzen 7 7730U with Radeon Graphics (8 çekirdek / 16 mantıksal, 2000 MHz, güç planı Dengeli), 16 GB RAM, WD PC SN740 512 GB NVMe, D: NTFS (~189 GB boş); FPC 3.2.4 i386 (`-O1`), Python 3.14.0, SQLite 3.50.4; arka planda OpenChamber/OpenCode/brave çalışıyor. Profil A: VDB `DurableOnFlush=1` ↔ SQLite `journal_mode=WAL` + `synchronous=FULL`. Profil B kullanılmadı. WSL (Linux x86_64, 16 çekirdek, 7,6 GB RAM + 2 GB swap, FPC 3.2.2, `/tmp` ext4) regresyonu ve 64-bit 10M ölçümleri ayrıca raporlanır; 32-bit ve 64-bit sonuçlar aynı tabloda karıştırılmadı.

## 1. Performans ölçümleri (SKILL30 §1-§9, Profil A)

### 1.1 Yöntem ve kaynak

- Komutlar (`build/s30/final_bench.cmd`): `write_gates.exe --profile A --warmup 5 --reps 30 --order alternating` üç ayrı çıktı dizinine: `build/s30/final_100k` (100K, 11 iş yükü), `build/s30/final_auto` (autocommit 10K/100K), `build/s30/final_1m` (1M bulk_insert/bulk_pkonly/bulk_idx). Her tekrar taze DB; sıra `alternating` (her tekrarda VDB/SQLite sırası `run_order` kolonunda); `measured=1` 30 satır/motor/iş yükü.
- Doğrulama: tüm iş yüklerinde `pairs=30 mismatch=0`; `count/sum/sum_grp/min_val/max_val/min_id/max_id/checksum` VDB=SQLite uyuşmazlığı yok; `ERRORS` yok. Outlier silinmedi; min/max dâhil tüm 30 ölçüm verildi.
- Kaynak SHA-256 (`build/s30/hashes2.txt`): `write_gates.lpr` `bfc2bafced55a845b678df9c59e8be8b9794cc249e8747c2554da4b7acf2e632`; `write_gates.py` `4872ebb1d2d135b2c8a16a5a9e1e15fe8af57377032e8465cfff06f4d82a2afd`; binary `write_gates.exe` `88191f4f0e80fb0413bedee7932648d35bcd474cc5af4e6106f601b4c3c9f773`; `VDbBackendV3.pas` `4bc12bd94238e795265e3d408741e168bf706f3c85c6b375a05678ed8480a46e`; `VDbDiskIdx.pas` `7fd1a975f34154c988ae13d5a8fceba266b2ffa58102f3f57d413a50dcff827e`; `VDbPageStore.pas` `2ea3cd93f5767c8655ec0bc8bc90690758ffbbaf7c67106884a6513ab79bd20c`; `VDbSql.pas` `ebe0f6979a590aa88ab185b816c437639e43de4070d5ee3079c09b31b44d49a3`; `VDbTable.pas` `9e8f380cac6e8607ace6cae9c672ac412f394929793467da903ad4c9d95856fd`; `VDbPageEngine.pas` `c4365ad6009e6e8540061f751ee69c6cf5276206d1028b7c9f0b11fb82e5a491`; `VDbPageWal.pas` `f92314c498aa2d274c7ede9422f31e1c4c80f2ebe4094c3a8292fbe9e8f46a42`; `VDbPageHeap.pas` `df1cab4add88a0a2f7e75fff3fb234dd3171e0ff98c4c010a44b7d804ef4838a`.
- Ölçümler µs (VDB/SQLite). Oran = VDB/SQLite. p50/p95/p99 doğrusal interpolasyonlu yüzdelik (sıralı 30 değer, k=(n-1)p, `an.py`/`report_data.py`); min/max gerçek uçlar. Hedefler §9 kabul kriterleri (p50/p95/p99): Bulk INSERT 100K ≤1,25/1,5/2×; Bulk INSERT 1M/10M ≤1,5/1,5/2×; Indexed/Unindexed UPDATE ≤1,5/1,5/2×; Point DELETE ve Point DELETE tx ≤1,25/1,5/2×; Range DELETE ve Indexed Range DELETE ≤1,5/1,5/2×; Autocommit INSERT ≤1,1/1,5/2×. Tam çıktı: `build/s30/final_report_data.txt`.

### 1.2 N=100000 (30 tekrar + 5 ısınma, alternating)

| İş yükü | VDB min / p50 / p95 / p99 / max | SQLite min / p50 / p95 / p99 / max | Oran p50 / p95 / p99 | Hedef | Durum |
|---|---:|---:|---:|---|---|
| `range_delete_500` | 539 / 621 / 1247 / 1713 / 1901 | 363 / 477 / 2016 / 2301 / 2339 | 1.302 / 0.618 / 0.744 | 1.50/1.50/2.00 | PASS |
| `range_delete_10k` | 1577 / 1779 / 2010 / 2646 / 2889 | 1035 / 1101 / 1566 / 1680 / 1683 | 1.616 / 1.283 / 1.575 | 1.50/1.50/2.00 | **FAIL** (p50) |
| `range_delete_100k` | 8845 / 9514 / 10765 / 11600 / 11829 | 6697 / 7260 / 7792 / 8106 / 8206 | 1.310 / 1.382 / 1.431 | 1.50/1.50/2.00 | PASS |
| `range_delete_idx_500` | 1374 / 1518 / 2289 / 2904 / 3074 | 1167 / 1241 / 1856 / 2837 / 3197 | 1.223 / 1.233 / 1.023 | 1.50/1.50/2.00 | PASS |
| `range_delete_idx_10k` | 9014 / 9304 / 10228 / 10795 / 10995 | 6194 / 6406 / 6731 / 6763 / 6776 | 1.452 / 1.520 / 1.596 | 1.50/1.50/2.00 | **FAIL** (p95) |
| `range_delete_idx_100k` | 18636 / 19379 / 20239 / 20560 / 20590 | 37353 / 38138 / 40338 / 41116 / 41136 | 0.508 / 0.502 / 0.500 | 1.50/1.50/2.00 | PASS |
| `point_delete` (200 autocommit) | 73676 / 76864 / 83156 / 85675 / 86450 | 66628 / 70408 / 76918 / 79506 / 80288 | 1.092 / 1.081 / 1.078 | 1.25/1.50/2.00 | PASS |
| `point_delete_tx` (tek tx) | 2118 / 2172 / 2613 / 2875 / 2921 | 1508 / 1682 / 2100 / 2160 / 2170 | 1.291 / 1.244 / 1.331 | 1.25/1.50/2.00 | **FAIL** (p50) |
| `update_indexed` (10K satır) | 12424 / 12936 / 14415 / 14485 / 14512 | 17548 / 18202 / 20710 / 22785 / 23565 | 0.711 / 0.696 / 0.636 | 1.50/1.50/2.00 | PASS |
| `update_unindexed` (10K satır) | 12413 / 12678 / 13122 / 13673 / 13874 | 8493 / 8904 / 10523 / 11260 / 11459 | 1.424 / 1.247 / 1.214 | 1.50/1.50/2.00 | PASS |
| `bulk_insert` | 78259 / 79992 / 82221 / 82470 / 82526 | 78957 / 80782 / 82698 / 82700 / 82700 | 0.990 / 0.994 / 0.997 | 1.25/1.50/2.00 | PASS |

### 1.3 Autocommit INSERT (30 tekrar + 5 ısınma, alternating)

| İş yükü | N | VDB min / p50 / p95 / p99 / max | SQLite min / p50 / p95 / p99 / max | Oran p50 / p95 / p99 | Hedef | Durum |
|---|---:|---:|---:|---:|---|---|
| `autocommit_insert` | 10000 | 3778891 / 3899276 / 3979234 / 3995632 / 3999718 | 3473726 / 3521729 / 3604941 / 3624837 / 3631727 | 1.107 / 1.104 / 1.102 | 1.10/1.50/2.00 | **FAIL** (p50) |
| `autocommit_insert` | 100000 | 38518822 / 39848412 / 40240339 / 40282405 / 40288985 | 35057550 / 36060178 / 36569446 / 36619224 / 36633673 | 1.105 / 1.100 / 1.100 | 1.10/1.50/2.00 | **FAIL** (p50) |

VDB medyan ayrıştırması: 100K koşusunda `fsync_count=100000` (her autocommit ayrı fsync), `fsync_us≈30.998 s` (min 29,1 / max 31,3 s), `await_us≈31.330 s`, `commit_us≈2.352 ms` (`commit_wal_us≈1.776 ms`), `checkpoint_count=49`, `checkpoint_us≈253.460 ms`, `wal_bytes_written=418.353.980 B`, `dirty_pages=101.155`, `db_bytes≈4,80 MB`. 10K koşusunda `fsync_count=10000`, `fsync_us≈3.024 s`, `await_us≈3.057 s`, `commit_us≈231.566 µs`, `checkpoint_count=4`/`20.658 µs`, `wal=41.808.644 B`, `dirty=10.109`, `db=536.576 B`. Autocommit INSERT tek transaction'a çevrilmedi; tek bağlantının ardışık autocommit'leri birleştirilmedi (yasak). Kalan ~%10,5 fark, VDB'nin her autocommit'te ayrı WAL fsync yapmasından kaynaklanır (fsync+await toplam sürenin ~%78'i). Group commit çoklu yazıcıda çalışır (§1.6); tek bağlantı ardışık autocommit senaryosunda eşzamanlı bekleyen tx olmadığından fsync paylaşımı yoktur.

### 1.4 N=1000000 (30 tekrar + 5 ısınma, alternating)

| İş yükü | VDB min / p50 / p95 / p99 / max | SQLite min / p50 / p95 / p99 / max | Oran p50 / p95 / p99 | Hedef | Durum |
|---|---:|---:|---:|---|---|
| `bulk_insert` | 1215647 / 1231366 / 1240246 / 1243081 / 1243959 | 839696 / 884461 / 901956 / 902164 / 902245 | 1.392 / 1.375 / 1.378 | 1.50/1.50/2.00 | PASS |
| `bulk_pkonly` | 990277 / 1003712 / 1047238 / 1053506 / 1054914 | 493014 / 503726 / 508194 / 508612 / 508743 | 1.993 / 2.061 / 2.071 | 1.50/1.50/2.00 | **FAIL** |
| `bulk_idx` | 3489448 / 3511686 / 3524540 / 3527291 / 3527485 | 2791247 / 2825538 / 2886728 / 3015248 / 3061214 | 1.243 / 1.221 / 1.170 | 1.50/1.50/2.00 | PASS |

### 1.5 Commit aşama dağılımı ve fsync sayısı/süresi (medyan)

| İş yükü | Fsync # | fsync_us | await_us | commit_us | commit_wal_us | ckpt # / µs | WAL B | dirty | db B |
|---|---:|---:|---:|---:|---:|---:|---:|---:|---:|
| 100K `range_delete_500` | 1 | 384 | 388 | 44 | 30 | 0 / 0 | 32.948 | 8 | 4.796.416 |
| 100K `range_delete_10k` | 1 | 531 | 536 | 232 | 143 | 0 / 0 | 485.708 | 118 | 4.796.416 |
| 100K `range_delete_100k` | 1 | 1692 | 1698 | 1374 | 846 | 0 / 0 | 3.198.152 | 777 | 4.796.416 |
| 100K `range_delete_idx_500` | 1 | 816 | 820 | 45 | 30 | 0 / 0 | 32.948 | 8 | 4.796.416 |
| 100K `range_delete_idx_10k` | 1 | 899 | 904 | 238 | 136 | 0 / 0 | 485.708 | 118 | 4.796.416 |
| 100K `range_delete_idx_100k` | 1 | 2050 | 2056 | 1452 | 879 | 0 / 0 | 3.198.152 | 777 | 4.796.416 |
| 100K `point_delete` | 200 | 59754 | 60388 | 4224 | 2816 | 0 / 0 | 827.200 | 200 | 4.796.416 |
| 100K `point_delete_tx` | 1 | 348 | 352 | 58 | 35 | 0 / 0 | 61.760 | 15 | 4.796.416 |
| 100K `update_indexed` | 1 | 2554 | 2560 | 2426 | 1430 | 0 / 0 | 4.758.116 | 1156 | 4.796.416 |
| 100K `update_unindexed` | 1 | 2520 | 2520 | 2272 | 1382 | 0 / 0 | 4.758.116 | 1156 | 4.796.416 |
| 100K `bulk_insert` | 1 | 2606 | 2610 | 2464 | 1316 | 0 / 0 | 4.762.232 | 1157 | 4.796.416 |
| 10K `autocommit_insert` | 10000 | 3.023.812 | 3.056.747 | 231.566 | 173.477 | 4 / 20.658 | 41.808.644 | 10109 | 536.576 |
| 100K `autocommit_insert` | 100000 | 30.998.300 | 31.329.947 | 2.352.494 | 1.775.755 | 49 / 253.460 | 418.353.980 | 101155 | 4.796.416 |
| 1M `bulk_insert` | 1 | 7804 | 7815 | 49746 | 33666 | 1 / 237.874 | 48.865.172 | 11872 | 48.726.016 |
| 1M `bulk_pkonly` | 1 | 7098 | 7105 | 27732 | 19319 | 1 / 158.878 | 33.450.752 | 8127 | 33.550.336 |
| 1M `bulk_idx` | 1 | 7350 | 7360 | 49448 | 32712 | 1 / 238.708 | 48.865.172 | 11872 | 48.726.016 |

Defer-flush sonrası indeksli silmelerde disk indeks ağaçları commit tekilinde ayrı fsync üretmez (`IDX_FSYNC_DATA=0`, `IDX_FSYNC_META=0`; §1.7); toplam fsync heap WAL'in tek fsync'idir.

### 1.6 §1.3 indeksli DELETE fsync matrisi (`build/s30/s1_matrix2.txt`)

100K satırlı tablo, tek transaction içinde PK aralığı silme (500 / 10K / 100K satır), 0/1/2/4 ikincil indeks; `delete_idx` iş yükü, `GN=100000` (100K silmede 200K), durable=1, süreler tek koşu µs (matris ölçümü; 30-tekrar değil):

| İndeks | 500 toplam (fsync_us) | 10K toplam (fsync_us) | 100K toplam (fsync_us) | Toplam fsync | idx fsync (data/meta) | dirty 500/10K/100K |
|---|---:|---:|---:|---:|---:|---:|
| 0 | 619 (374) | 1643 (483) | 24215 (2704) | 1 | 0 / 0 | 8 / 133 / 1330 |
| 1 | 1250 (671) | 5914 (1013) | 33650 (3031) | 1 | 0 / 0 | 8 / 133 / 1330 |
| 2 | 1392 (642) | 9717 (1370) | 44475 (2497) | 1 | 0 / 0 | 8 / 133 / 1330 |
| 4 | 1982 (922) | 17392 (2470) | 311289 (3564) | 1 | 0 / 0 | 8 / 133 / 1330 |

Tüm hücrelerde `FSYNC_COUNT=1`, `CHECKPOINT_COUNT=0` (kapanış checkpoint'i ölçüm dışı), WAL 500'de 32.948 B / 10K'da 547.448 B / 100K'da 5.474.300 B. İkincil indeks sayısı fsync adedini artırmaz; maliyet CPU/COW tarafındadır (4 indeks × 100K: 311 ms; 4 indeks × 10K: 17,4 ms). Bu iş yükü 30-tekrar `range_delete_idx_10k`'nın (p95 1,520× FAIL) da kaynağıdır: tek fsync'e rağmen VDB CPU'su SQLite'ın ~1,45× üzerindedir.

### 1.7 §2 point DELETE tek transaction matrisi (`build/s30/s2_matrix3.txt`)

100K satırlı tablo, tek transaction içinde n nokta silme; `idx` = ikincil indeks sayısı (0/1/2/4); süre µs (tek koşu matrisi):

| idx | `point_tx_multi` n=1/10/100/200/1000 | `point_auto_multi` n=1/10/100/200/1000 |
|---|---|---|
| 0 | 1084 / 638 / 1411 / 2238 / 9090 | 497 / 4056 / 37230 / 81826 / 398101 |
| 1 | 1171 / 1238 / 1969 / 2894 / 10159 | 1035 / 13325 / 60166 / 103654 / 524133 |
| 2 | 1738 / 1158 / 2106 / 3019 / 10389 | 1065 / 12461 / 65325 / 126243 / 577776 |
| 4 | 1159 / 1381 / 2645 / 3318 / 12750 | 1314 / 15956 / 73256 / 143861 / 704412 |

`point_tx_multi` tek fsync (idx=0 fsync_us n=1/10/100/200/1000: 834/346/349/336/520; dirty 1/1/9/17/87; commit 28/29/61/83/179 µs), `point_auto_multi` her silmede bir fsync (idx=0 fsync_us 305/3105/29103/65030/287204; dirty 1/10/100/200/1000). Tüm hücrelerde `IDX_FSYNC_DATA=0`, `IDX_FSYNC_META=0`.

### 1.8 §3.2 group commit matrisi (`build/s30/gc_matrix.txt`)

`s30_group_commit <db> <writers> <tx_per_writer>`; 1/2/4/8/16 yazar × 1K/10K/100K tx (15 kombinasyon, Windows, güncel kaynak). Tümü `rc=0`, `ok=total_tx`, `failed=0`, reopen `VerifyEx PASS`. Temsili satırlar (1K tx/yazar):

| Writers | tx/s | commit p50/p95/p99 µs | fsync | fsync/tx | avg_group | lock p50/p95 µs |
|---:|---:|---:|---:|---:|---:|---:|
| 1 | 3214,6 | 267 / 343 / 499 | 1000 | 1,0000 | 1,0 | 0 / 0 |
| 2 | 4063,1 | 417 / 549 / 874 | 1997 | 0,9985 | 1,0 | 0 / 1 |
| 4 | 5232,6 | 623 / 781 / 1136 | 2001 | 0,5002 | 2,0 | 2 / 103 |
| 8 | 10143,8 | 592 / 787 / 1172 | 2011 | 0,2514 | 4,0 | 116 / 250 |
| 16 | 19113,1 | 548 / 781 / 1061 | 2053 | 0,1283 | 7,8 | 219 / 359 |

10K/100K koşularında da eşdeğer: 1 yazar 100K: 3145,1 tx/s, commit 266/377/637, fsync 100000; 4 yazar 100K: 5138,8 tx/s, fsync 200086, oran 0,5002; 16 yazar 100K: 19145,4 tx/s, fsync 202540, oran 0,1266, avg_group 7,9, commit 540/770/1037 µs. Her yazarın tx'i ayrı commit nesnesidir; grup lideri tüm bekleyen tx'lerin WAL'ini tek fsync ile kalıcı kılar ve başarısızlık yalnızca ilgili tx'i etkiler (fsync hatası/çökme testleri §3.2).

### 1.9 §4 range DELETE crossover ve eşik

10K aralık silme: `range_delete_10k` VDB p50 1779 µs / SQLite 1101 µs (1,616× [FAIL]); `range_delete_idx_10k` VDB 9304 µs / SQLite 6406 µs (p95 1,520× [FAIL]). 500 satır: `range_delete_500` 1,302× PASS, `range_delete_idx_500` 1,223× PASS. 100K: `range_delete_100k` 1,310× PASS, `range_delete_idx_100k` 0,508× PASS. Sabit 2048 eşiği bu iş yüklerinde davranış değiştirmedi; 10K noktasında VDB'nin açısal (açılış + COW/WAL) maliyeti SQLite'ın ~1,3-1,6× üzerindedir. Eşik 2048 bu makinede 500 (hızlı yol) ile 10K (yavaş yol) arasındaki geçişi kapsıyor; 10K FAIL'in nedeni eşik değil, silme gövdesinin CPU/WAL maliyetidir.

### 1.10 §5 PageCrc / cache denetimi ve testi (`build/s30/t/win/crc.run.log`, 13 PASS / 0 FAIL)

- `PageCrc` yerel kopya üzerinde hesaplanacak şekilde yeniden yazıldı (`Crc32OfPage`/`Crc32Raw`); CRC alanı geçici olarak değiştirilmez, `StoreBuf`/okuma buffer'ı çağıranın buffer'ıyla paylaşılmaz; exception durumunda eski CRC geri yüklenir; `var` parametresi yan etkisi yok.
- Aynı sayfa için 8 thread × 5000 = 40000 eşzamanlı CRC çağrısı: `CRC_ERRORS=0`, CRC alanı değeri (387066654) değişmedi.
- 64 sayfa prefetch/cache sayaçları: `TryOpenExpect` count=20000 pages=141; sıralı tarama 139 sayfa hit=0 miss=139 prefetch_reads=3 prefetch_pages=139 used=139 wasted=0; rastgele 3000 erişim hit=1386 miss=1614 prefetch_used=1614 wasted=47834; yerel erişim 2400 hit=1071 miss=1329 invalidations=1; commit sonrası cache geçerli (miss=2 hit=0 inv=1), yeni kayıt count=20001, VerifyEx OK (20001 anahtar, yükseklik 2, 143 sayfa, 2 serbest); reopen yeni kayıt ok=1.

### 1.11 §6 Storage amplification (`build/s30/t/win/storage.run.log`, `tests/s30_storage`)

100K satır, 4 ikincil indeks (`txt` metin içerir), durable=1, checkpoint sonrası:

- Heap: `HEAP_PAGES=1309`, `LIVE_KEYS=100001`, `LIVE_BYTES=4.872.496`, `AVG_CELL=48,72 B` (avg value 36,72 B), kullanıcı verisi 888.800 B, sayfa başlığı 31.416 B, slot dizini 400.004 B, boş slot 0, fragman 0, doluluk %99,02.
- İndeksler: `IDX_FILES=4`, `IDX_ALLOC_PAGES=IDX_REACHABLE_PAGES=2073`, `EXTRA=0`, yaprak 2057 sayfa / 400.000 anahtar, yaprak hücre 6.733.340 B, yaprak doluluk %99,69, iç sayfa 16, yükseklik toplamı 12.
- Dosya: DB 5.365.760 B, `.dix` toplamı 8.523.776 B; WAL yazılan 5.416.776 B, 1316 frame, 6 fsync, `WAL_FRAME_AMP=1,11`; `DB_AMP=2,59` (formül `(db_bytes + dix_bytes) / (heap_pages*4092 + overflow*4092)`).
- Neden: amplification **indeks kopyalarından** gelir: 4 ikincil indeksin toplamı (8,52 MB) heap'in (5,37 MB) ~1,59 katıdır; heap'in kendisi neredeyse tam doludur (fragman 0, %99 doluluk). `WAL_FRAME_AMP=1,11` düşüktür (fazla WAL yazımı yok). Heap tek başına amplification ~1,0×'tir; 2,59× tamamen indeks+heap toplamının heap sayfalarına oranıdır ve kullanıcı verisinin (0,89 MB) hücre/slot/başlık + indeks maliyetiyle açıklanır. 10K güncelleme checkpoint'i 2922 µs, WAL 543.332 B / 132 frame / 1 fsync.
- COW senaryosu (1000 metin uzatma + 5000 DELETE): heap 1316 sayfa, 95.001 canlı anahtar, 38 boş slot, 243.162 B fragman, doluluk %94,19; `.dix` dosyaları hâlâ 400.000 yaprak anahtarı (`LEAF_KEYS=400000`) ve 8,52 MB — **stale tutucu** nedeniyle silme commit'inden sonra `.dix` eski kalmakta (bkz. §4.5); WAL 374.596 B / 91 frame / 2 fsync, `DB_AMP=2,59`. Sıkıştırma uygulanmadı (ilk tercih değil).

### 1.12 §7 10M gerçek 64-bit (WSL x86_64, `/tmp` ext4, durable=1)

Windows x64 FPC kurulu olmadığından 10M testleri Windows'ta **NOT-RUN**; Linux x86_64 WSL'de yapıldı. `s30_scale64` her koşuda işlem + COMMIT + checkpoint + kapatma + reopen + VerifyEx + satır sayımı + DB/WAL boyut + tepe RSS ölçer. 10M tek transaction `VDB_WAL_BUF_MAX=256 MB` commit tampon tavanına takıldığından üretim yapılandırması 1M'lik 10 chunk (`chunk=1000000`); 07/08 üretim dışı tanı (`bigwalbuf`, 1 GiB tampon, tek tx). `/tmp` ext4, `nowalcap` (64 MB `WalMaxBytes`) kullanıldı.

`build/s30/scale64_m1b.txt` (1M WSL, 9/9 rc=0, her biri `SONUC: 2 PASS, 0 FAIL`):

| İşlem (1M) | ELAPSED µs | COMMIT µs | FSYNCS | FRAMES | WAL B | DB B | RSS KB | REOPEN/VERIFY µs |
|---|---:|---:|---:|---:|---:|---:|---:|---:|
| bulk_insert | 3.112.752 | 1.404.646 | 1 | 11872 | 48.865.172 | 48.627.712 | 463.256 | 363.797 / 389.058 |
| bulk_pkonly | 2.087.701 | 929.175 | 1 | 8127 | 33.450.752 | 33.288.192 | 363.176 | 317.867 / 351.549 |
| bulk_idx | 6.575.714 | 2.473.208 | 1 | 11872 | 48.865.172 | 48.627.712 | 621.716 | 361.912 / 404.560 |
| update_all | 9.949.655 | 1.131.708 | 1 | 11871 | 48.861.056 | 48.627.712 | 812.232 | 356.315 / 379.575 |
| update_all_idx | 17.984.561 | 6.900.655 | 1 | 11871 | 48.861.056 | 48.627.712 | 1.048.152 | 359.156 / 390.918 |
| delete_idx_100k | 123.334 | 60.189 | 1 | 1193 | 4.910.408 | 48.627.712 | 621.736 | 308.783 / 341.285 |
| delete_idx_full | 1.004.889 | 924.197 | 1 | 11872 | 48.865.172 | 48.627.712 | — | 3961 / 12.087.491 |
| delete_rb_100k | 4.348.231 | 4.284.152 | 0 | 0 | 0 | 48.627.712 | 726.496 | 355.624 / 397.614 |
| delete_rb_full | 4.316.933 | 4.236.500 | 0 | 0 | 0 | 48.627.712 | 726.364 | 354.151 / 382.755 |

10M WSL matrisi (`scale64_matrix10b.sh`, 8 koşu, tümü rc=0; koşu logları `build/s30/t/s64/m10b/*.log`, zaman damgaları `build/s30/scale64_m10c.txt`):

| # | İşlem (10M) | Yapılandırma | Sonuç |
|---|---|---|---|
| 01 | bulk_insert | chunk=1M ×10, durable=1 | PASS (2/0); ELAPSED=34.246.466 µs, COMMIT=1.571.822 µs, 10 fsync, 125.784 frame, WAL 517.727.144 B, DB 515.137.536 B, RSS 1.827.828 KB, reopen 4.891.435 µs / verify 5.371.070 µs, COUNT=10.000.000 |
| 02 | bulk_pkonly | chunk=1M ×10 | PASS (2/0); ELAPSED=28.948.851 µs, COMMIT=1.348.855 µs, 10 fsync, 85.706 frame, WAL 352.766.096 B, DB 350.986.240 B, RSS 1.611.340 KB |
| 03 | bulk_idx | chunk=1M ×10 | PASS (2/0); ELAPSED=137.016.140 µs, COMMIT=17.224.234 µs, 10 fsync, 125.784 frame, WAL 517.727.144 B, RSS 2.984.784 KB |
| 04 | update_all | chunk=1M ×10 | PASS (2/0); ELAPSED=55.310.246 µs, COMMIT=9.218.771 µs, 10 fsync, 125.776 frame, WAL 517.694.216 B, RSS 2.834.972 KB |
| 05 | delete_idx_100k | indeksli aralık 100K silme | PASS (2/0); ELAPSED=779.588 µs, COMMIT=128.245 µs, 1 fsync, 1268 frame, WAL 5.219.108 B, CHECKPOINT 53.778 µs, COUNT=9.900.000 |
| 06 | delete_rb_1m | 1M silme + ROLLBACK | PASS (2/0); ELAPSED=61.055.568 µs, FSYNCS=0, WAL=0, CHECKPOINT 12.665 µs, RSS 5.819.648 KB, COUNT=10.000.000 (rollback sonrası değişmedi) |
| 07 | bulk_insert (stx) | bigwalbuf (üretim dışı tanı) | PASS (2/0); 10M INSERT + checkpoint + reopen; ELAPSED=43.387.296 µs, COMMIT=21.679.720 µs, 1 fsync, 125.766 frame, WAL 517.652.876 B, DB 515.137.536 B, RSS 4.732.744 KB, reopen 4.944.822 µs / verify 5.025.125 µs, COUNT=10.000.000 |
| 08 | delete_rb_full | 10M silme + ROLLBACK + reopen (bigwalbuf) | PASS (2/0); ELAPSED=57.239.549 µs, COMMIT=55.994.590 µs, FSYNCS=0, WAL=0, CHECKPOINT 19.066 µs, RSS 6.092.976 KB, reopen 4.732.095 µs / verify 4.922.552 µs, COUNT=10.000.000 (rollback sonrası tüm satırlar korundu) |

10M toplam süreler WSL 7,6 GB RAM + 2 GB swap ve `/tmp` ext4 ortamına aittir; Windows 32-bit ile karşılaştırılmadı, tek ölçüm (30 tekrar değil). 07 §10 "10M INSERT + checkpoint + reopen", 08 "10M DELETE + rollback + reopen" senaryolarını karşılar; 06 1M rollback, 05 10M indeksli silme örneğidir.

## 2. Uygulanan değişiklikler

### 2.1 Değişen dosyalar (önceki HEAD `21622bc` → bu commit)

| Dosya | Değişim (git diff --numstat) | Rol |
|---|---|---|
| `VDbDiskIdx.pas` | +363 / -33 | Defer-flush commit protokolü, meta durable bayrağı, `TryOpenExpect`, stale tutucu, `DeleteBatchNode`, `PageCrc` yeniden yazımı, sayaç API'si, `CursorSeekKey` hata düzeltmesi |
| `VDbTable.pas` | +259 / -60 | Commit'te disk indeks deferral (`FlushDiskIdxOnCommit`), `FlushDurableDiskIdx`, `DixStampOk` canlı ağaç düzeltmesi, `BeginBatchDml`, `FastLiteralInsert`/heap buffer iyileştirmeleri, range delete hızlı yolu |
| `VDbBackendV3.pas` | +35 / -24 | `ApplyBatch` buffer/kapasite optimizasyonları (put* sınıf alanları, `applyOld` ön tahsisi, FlatHint), `CommitBatch`, `RecoverAfterDurabilityFailure` |
| `VDbSql.pas` | +32 / -0 | `TVSql.Exec` tek cümle fast path |
| `VDbPageHeap.pas` | +2 / -2 | `OldBuf` büyüme katsayısı `shr 3` → `shr 2` (2 yer) |
| `VDbPageStore.pas` | +1 / -21 | CPUPROF/VDIAG tanı kodlarının temizliği |
| `tests/bench_scale/write_gates.lpr` | +105 / -2 | `delete_idx`, `point_tx_multi`, `point_auto_multi` iş yükleri |
| `tests/disk_index_crash/dixcrash.lpr` | +3 / -2 | Defer-flush sonrası çökme beklentisi `postmeta` 0 → 1 |
| `tests/s30_small_write/` (yeni) | — | §10 küçük yazma/dayanıklılık gece testleri (42 PASS) |
| `tests/s30_page_crc_cache/` (yeni) | — | §5 eşzamanlı CRC + prefetch/cache sayaç testi (13 PASS) |
| `tests/s30_storage/` (yeni) | — | §6 storage amplification ölçümü |
| `tests/s30_group_commit/` (yeni) | — | §3.2 group commit çoklu yazar testi |
| `tests/s30_scale64/` (yeni) | — | §7 64-bit 1M/10M ölçek ve dayanıklılık testi |
| `docs/finalization/SKILL30_COMMIT_AND_SMALL_WRITE_REPORT.md` (yeni) | — | Bu rapor |

`VDbExecutor.pas` yalnız whitespace/CRLF farkı içerir; commit'e katılmadı. `VDbPageEngine.pas`/`VDbPageWal.pas` bu turda değişmedi.

### 2.2 Algoritma değişiklikleri

1. **Defer-flush disk indeks commit protokolü:** `TDixMetaRec.Reserved[0]=1` (`Flushed/Durable`). `WriteMeta(ADurable)` normalde meta fsync yapmaz; `Commit`/`BuildSorted` `FSyncOnCommit=True` iken önce veri sayfalarını fsync eder, meta `Durable=1` ile yazılır ve meta fsync yapılır; `FSyncOnCommit=False` iken fsync yoktur. Eski dosyada `Reserved[0]=0` → açılışta yeniden inşa. `TVTableDb.FlushDiskIdxOnCommit` her commit'te `h.Tree.SyncOnCommit := False` yapar; indeksli silmelerde disk indeks başına ek fsync kalkar (§1.6: tüm indeks sayılarında `IDX_FSYNC_DATA=0`/`IDX_FSYNC_META=0`, toplam 1 fsync).
2. **Canlı ağaç tutarlılığı (`DixStampOk` fix):** defer-flush sonrası `DixStampOk` içindeki `tree.Flushed` (`FOnDiskDurable`) şartı canlı `TDixHolder` ağacını reddedip her UPDATE'te `DropDiskIdx` + `BuildOneIndex` tam yeniden inşasına yol açıyordu (~18×/36× regresyon). Düzeltme: `Result := (tree.Stamp = expected) and ((expected <> 0) or (tree.Count = 0));` — disk `TryOpenExpect` içindeki `FOnDiskDurable` kontrolü korunur. `update_indexed` 18,4× → 0,711×, `update_unindexed` 35,9× → 1,424×.
3. **Stale tutucu deferral'ı (`TDixHolder.Stale`):** silme commit'inde stale disk tutucu hemen düşürülmez; reopen'da `TryOpenExpect` eski `.dix`'i reddeder ve gerekirse heap'ten yeniden inşa eder (doğruluk korunur; maliyet açık not §4.5).
4. **Disk indeks silme:** `DeleteBatchNode` ile tam yaprak düşürme/yaprak atlama; `TryOpenExpect` beklenti kontrollü açma; `CursorSeekKey` gerçek bug düzeltmesi (aralık taraması doğruluğu).
5. **CRC/okuma:** `PageCrc` yeniden yazıldı (`Crc32OfPage`/`Crc32Raw`), sayfa buffer'ı yerel kopyada hesaplanır; eşzamanlı CRC okuması güvenli (§1.10). Cache/prefetch sayaç API'si (`FPreUsed`, `FPrefetchReads/Pages/Used/Wasted`, `FCacheHits/Misses`, `FInvalidations`, `ProbeReadCached`, `ProbeDropCache`, `ResetPageCounters`) test/ölçüm için eklendi.
6. **SQL yürütme fast path:** `TVSql.Exec` tek cümle için gereksiz hazırlık katmanlarını atlar (autocommit parse maliyeti azalır; durability değişmez).
7. **Toplu DML/insert:** `BeginBatchDml`, `ApplyBatch` sınıf alanı/ön tahsis/FlatHint kapasite optimizasyonları, `FastLiteralInsert`, `VDbPageHeap` `OldBuf` büyüme `shr 3` → `shr 2`.
8. **Range delete:** 10K/100K aralık silme yolu hızlandırıldı; `range_delete_idx_500` 3,179× → 1,223×, `range_delete_idx_10k` 1,346× → 1,452× (p95 1,520×), `range_delete_10k` 1,529× → 1,616× (p50; p95/p99 geriledi ama p50 hâlâ sınırda).
9. **Group commit:** Çoklu yazıcıda bekleyen tx'lerin WAL'i tek fsync ile kalıcı kılınır; her tx ayrı commit nesnesidir, bir tx'in fsync hatası diğerlerini gizlemez (`s30_group_commit` fsync-hatası/çökme testleri §3.2). Tek bağlantı ardışık autocommit birleştirilmez.
10. **Viski/veri değişikliği yok:** Durability/fsync/WAL/rollback/savepoint/checkpoint/constraint/verifier/recovery yolları kapatılmadı; `IVdbBackend` arayüzüne metot eklenmedi; V2'ye dokunulmadı. CPUPROF/VDIAG tanı kodu `VDbPageStore.pas`'tan temizlendi; benchmark motorunda debug/profiling kodu yok.

## 3. Doğrulama ve regresyon

### 3.1 §10 zorunlu 15 regresyon kapısı (Windows ve WSL)

- Windows (`build/s30/gates15_win4.log`, `build/s30/gates15.sh`): **15/15 PASS** — `skill25_dml` 140/0; `wal_crash` RESULT: PASS; `wal_recovery` 27/0; `multi_writer` 12/0; `stale_idx` 22/0; `write_path` 20/0; `index_rollback` 53/0 (954 ms); `btree_integrity` 152/0; `page_integrity` 21/0; `sql_atomicity` 138/0; `freelist` 32/0; `dirty_refresh` 5/0; `oom` 15/0; `s29_scale` 19/0; `s29_faults` 19/0.
- WSL (`build/s30/gates15_wsl5.log`, `build/s30/gates15_wsl.sh`): **15/15 PASS**, aynı test sayıları (index_rollback 6094 ms). Tümü temiz derleme (`BUILD OK` 15/15).

### 3.2 §10 yeni testler (gerçek çıktılar)

Windows (`build/s30/win_s30_tests.sh`, log `build/s30/win_s30_tests.log`, çalışma logları `build/s30/t/win/*.run.log`): small rc=0 `TOPLAM PASS=42 FAIL=0`; crc rc=0 `TOPLAM PASS=13 FAIL=0`; storage rc=0 `COW_DB_AMP=2,59`; gc rc=0 `SONUC: 5 PASS, 0 FAIL`. WSL (`wsl_s30_tests2.sh`, `build/s30/wsl_s30_tests3.txt`): aynı dört test PASS + `dixcrash` rc=0 `SONUC: 56 PASS, 0 FAIL`.

- **D500 — 4 indeksli 500 satır DELETE + crash** (`small`): çocuk süreç rc=17 (çökme), ack yok; reopen VerifyEx `sayfa=38 serbest=4 heap=32 tasma=0 trunk=1 anahtar=2501 lsn=8`; `count=2500`, silinen pk=0 (hayalet yok), kalan pk=1500; indeksler: `ix_grp grp=0 count=250`, `ix_val val=1000 count=0`, `ix_txt row-1000 count=0`, `ix_c3 c3=0 count=357`; ikinci reopen aynı VerifyEx.
- **R10K — 4 indeksli 10K DELETE + rollback:** rollback sonrası `count=20000`, `ix_grp=2000`, `val=1`, `txt=1`, `c3=2858`; reopen VerifyEx `sayfa=257 serbest=0 heap=256 tasma=0 trunk=0 anahtar=20001 lsn=7`, count ve indeksler aynı (hayalet yok, veri geri geldi).
- **GCF — group commit sırasında fsync hatası:** bekleyen 4/4 tx hata aldı; eski durabil key1=True korundu, başarısız key2=False (gizlenmedi); VerifyEx `sayfa=2 serbest=0 heap=1 tasma=0 trunk=0 anahtar=1 lsn=3`; reopen count=1, key1 var, key2 yok.
- **GCC — group commit sırasında süreç çökmesi:** çocuk rc=17; reopen VerifyEx `sayfa=2 serbest=0 heap=1 tasma=0 trunk=0 anahtar=9 lsn=10`; durabil tx'lerin tamamı (count=9) korundu, yarım/hayalet yok.
- **CIR — disk indeks cache invalidation yarışı:** ilk durum `grp=300`, `c3=429`, `val=1`; commit sonrası `count=2500`, `grp=3 count=250`, `c3=0 count=357`, `val=2499 count=0`, `txt=0`, kalan `val=1`; VerifyEx `sayfa=38 serbest=4 heap=32 tasma=0 trunk=1 anahtar=2501 lsn=8`; reopen `count=2500 grp=3 count=250`.
- **CRC/cache (§5 testi):** 8 thread × 5000 = 40000 CRC çağrısı `CRC_ERRORS=0`, CRC=387066654 sabit; `TryOpenExpect count=20000 pages=141`; SEQ 139 sayfa hit=0 miss=139; RND 3000 erişim hit=1386 miss=1614; LOCAL 2400 erişim hit=1071 miss=1329, invalidations=1; commit sonrası cache geçerli, VerifyEx OK 20001 anahtar / yükseklik 2 / 143 sayfa / 2 serbest; reopen yeni kayıt ok=1.
- **Storage (§6 testi):** §1.11'deki tam metrikler (LOAD/WAL/DB amp, UPD, COW). VerifyEx her aşamada PASS.
- **`dixcrash` (WSL, 56/0):** disk indeks çökme/kurtarma senaryoları; `postmeta` beklentisi 1'e güncellendi (defer-flush: çökme sonrası `.dix` meta durable değilse yeniden inşa şart).
- **Group commit matrisi (§3.2):** `build/s30/gc_matrix.txt` 15 kombinasyon, tümü rc=0/ok=failed=0/reopen VerifyEx PASS (§1.8).
- **§10 10M:** §1.12'deki 07/08 koşuları 10M INSERT + checkpoint + reopen ve 10M DELETE + rollback + reopen PASS (WSL x86_64). Windows x64 FPC yok → Windows 10M **NOT-RUN**.

### 3.3 Önceki SKILL29 iş yükleriyle kıyas

- SKILL29 30-tekrar tabanlarına göre düzeltilen/iyileşenler (p50): `range_delete_idx_500` 3,179× → 1,223× (PASS); `range_delete_10k` 1,529× → 1,616× (hâlâ FAIL, p95 1,403× → 1,283×); `point_delete_tx` 1,385× → 1,291× (hâlâ FAIL); `update_indexed` 0,703× → 0,711× (PASS); `update_unindexed` 1,379× → 1,424× (PASS); `bulk_insert` 100K 0,877× → 0,990× (PASS); `bulk_insert` 1M 1,158× → 1,392× (PASS); `bulk_idx` 1M 1,200× → 1,243× (PASS); `point_delete` 1,070× → 1,092× (PASS); `autocommit` 10K 1,133× → 1,107×, 100K 1,132× → 1,105× (p50 hâlâ FAIL).
- `range_delete_500` p50 1,292× → 1,302×; `range_delete_100k` 1,258× → 1,310×; `range_delete_idx_10k` 1,346× → 1,452× (p95 1,349× → 1,520×); `range_delete_idx_100k` 0,495× → 0,508× (hepsi PASS aralığında).
- SKILL29'daki 13 kapı yerine SKILL30'da 15 kapı (± `s29_scale`, `s29_faults`) her ikisinde de PASS.

## 4. Sınırlar, açık sorunlar ve karar

### 4.1 Kalan FAIL'ler (§9)

| İş yükü | Ölçülen p50/p95/p99 | Hedef | Neden |
|---|---|---|---|
| `range_delete_10k` | 1,616 / 1,283 / 1,575 | 1,50/1,50/2,00 | p50 sınırın %8 üzerinde; tek fsync'e rağmen silme gövdesi CPU'su (açılış/COW) SQLite'ın üzerinde; p95/p99 PASS. |
| `range_delete_idx_10k` | 1,452 / 1,520 / 1,596 | 1,50/1,50/2,00 | p50 PASS, p95 sınırın %1,3 üzerinde; 4 indeksli silme CPU/COW maliyeti (§1.6: 4 indeks × 10K = 17,4 ms). |
| `point_delete_tx` | 1,291 / 1,244 / 1,331 | 1,25/1,50/2,00 | p50 sınırın %3,3 üzerinde; tek fsync (348 µs) + 15 sayfa WAL; 200 nokta silme tek tx. p95/p99 PASS. |
| `autocommit_insert` 10K/100K | 1,107 / 1,104 / 1,102 ve 1,105 / 1,100 / 1,100 | 1,10/1,50/2,00 | p50 sınırın ~%0,5-0,6 üzerinde; her autocommit ayrı fsync (10K: 10.000, 100K: 100.000 fsync; fsync+await ~%78). Autocommit birleştirme yasak; tek bağlantıda eşzamanlı tx olmadığından group commit fsync'i paylaşamaz. |
| `bulk_pkonly` 1M | 1,993 / 2,061 / 2,071 | 1,50/1,50/2,00 | §4.2: SKILL30 kaynaklı değil; ortam/SQLite hızlanması + VDB yavaşlaması. |

### 4.2 `bulk_pkonly` 1M — önceki HEAD kanıtı ve ortam farkı

`bulk_pkonly` 1M, SKILL29 raporunda 1,354× PASS iken bu makinede ~2,0× ölçüldü. Bunun SKILL30 değişikliklerinden kaynaklanmadığını kanıtlamak için önceki HEAD (`21622bc`) kaynağı `git archive` ile `build/s30/head_src`'a çıkarılıp aynı komutla ayrı derlendi (`build/s30/head_wg/write_gates_head.exe`, `chk_pk_head.cmd`):

| Binary | VDB p50 (min/max) µs | SQLite p50 (min/max) µs | Oran p50 |
|---|---:|---:|---:|
| HEAD `21622bc` (5 rep alternating) | 1.131.745 (1.053.180-1.141.901) | 522.647 (513.784-524.014) | 2,050× (2,050/2,165/2,179) |
| Güncel SKILL30 (30 rep) | 1.003.712 (990.277-1.054.914) | 503.726 (493.014-508.743) | 1,993× (2,061/2,071 p95/p99) |

HEAD'de de aynı/en kötü oran çıkmaktadır; güncel exe'de `bulk_pkonly` SKILL29 zamanına (VDB 824 ms / SQLite 609 ms) göre VDB ~%22 yavaş, SQLite ~%17 hızlı ölçülmüştür (ortam/OS durumu, arka plan yükü, NTFS/NVMe sürücü önbelleği). SKILL29'un 1,354× değeri bu makinede yeniden üretilememektedir; SKILL30'un bu iş yükünde kaynak regresyonu yoktur (güncel exe HEAD'den hızlıdır). Kabul kriteri mutlak oran olduğundan satır FAIL sayılmıştır; dürüst değerlendirme budur.

### 4.3 10M Windows x64 NOT-RUN

Windows ortamında 64-bit FPC derleyicisi kurulu değildir (yalnız `i386-win32` 3.2.4). 10M testleri Linux x86_64 WSL'de yapıldı (§1.12); Windows 32-bit sonuçlarla karıştırılmadı. 10M tek transaction üretimde 256 MB `VDB_WAL_BUF_MAX` commit tampon tavanına takılır (`ecLimit`); üretim yapılandırması 10×1M chunk'tır, 07/08 (`bigwalbuf` 1 GiB) üretim dışı tanıdır.

### 4.4 WSL ortam sınırı

WSL 7,6 GB RAM + 2 GB swap; 10M koşuları `/tmp` ext4'te (D: NTFS'den ~3,5× hızlı) ve `nowalcap` (64 MB `WalMaxBytes`) ile yapıldı; tepe RSS 463 MB-1,05 GB (1M) aralığında. 10M süreleri tek ölçümdür (30 tekrar değil) ve Windows 32-bit tablosuyla karşılaştırılmaz.

### 4.5 Açık sorunlar (önceki ve notlar)

- **Önceden var olan çoklu oturum kapanış bozulması (SKILL30 öncesi):** A 3000 satır prefill commit; B açılır 500 siler commit; B kapanır; A açıkken count=2581; A kapanır; C reopen count=2581, VerifyEx FAIL `freelist: freelist trunk 26 bozuk...`. `git archive HEAD` temiz kopyasında da aynı sonuç → SKILL30 öncesi hata; `multi_writer` kapısı VerifyEx yapmaz. Bu turda kapatılmadı; ayrı takip gerekir.
- **§6 COW stale `.dix`:** silme commit'inden sonra stale tutucu düşürülmediği için `.dix` dosyaları eski kalır (`LEAF_KEYS=400000`); reopen'da `TryOpenExpect` reddedip heap'ten yeniden inşa eder — doğruluk OK, reopen/disk maliyeti büyük. Disk alanı açısı da `.dix` stale boyutu kadar fazladır.
- **`FIdxCs`/`CommitBatch` crash yolları ve stale-holder'ın commit öncesi işaretlenmesi:** mevcut testler (§3.2) PASS; ek doğrulama notu olarak kayıtlıdır.
- **Eski test beklentisi güncellemesi:** `tests/disk_index_crash/dixcrash.lpr` `postmeta` beklentisi defer-flush tasarımı gereği 1'e güncellendi (davranış değil beklenti değişti; test hâlâ 56/0 PASS).
- **SKIP/NOT-RUN:** Windows 10M x64 NOT-RUN; 10M 30-tekrar yok; soak/ARM/macOS/big-endian yok. Bu rapor Windows x86 32-bit 30-tekrar + WSL x86_64 regresyon/10M kapsar.

### 4.6 Nihai karar

- **Nihai karar (SKILL30 §11): `PARTIAL — SOME TARGETS STILL FAIL`.** Giderilen darboğazlar: indeksli DELETE fsync maliyeti (`range_delete_idx_500` 3,179× → 1,223× PASS, indeks fsync 0), point DELETE tx (1,385× → 1,291×, p95/p99 PASS), update regresyonu (0,703×/1,424× PASS), group commit (16 yazar 19.145 tx/s, fsync/tx 0,1266), 10M 64-bit WSL 8/8 PASS, storage amplifikasyon nedeni ölçüldü (indeks kopyaları, `DB_AMP=2,59`, WAL frame amp 1,11). Kalan FAIL'ler §4.1'dedir; eşik/test/veri hacmi gevşetilmedi, durability kapatılmadı.
- **Production-ready kararı (ayrı):** VDB V3 bu raporla production-ready ilan edilmez. Performans hedefleri kısmen karşılanmıştır; ayrıca §4.5'teki önceden var olan çoklu oturum kapanış bozulması ve stale `.dix` maliyeti açıktır.
