> **Reviewed HEAD:** `087fe5e6cfe87560949a7db6a4b9e721d08fc40c` (2026-12-18)
> **Güncel tam süit (tur 3, kaynak `87dd77d`; motor kodu sonrasında değişmedi — yalnız bağımsız `bench_10m` testi eklendi, 112 kapı listesi sabit):** 112 kapı → Windows FPC 3.2.4 i386 `111 PASS / 1 SKIP / 0 FAIL` (`build/s9/gates_full30.log`), Windows FPC 3.2.2 i386 `111 PASS / 1 SKIP / 0 FAIL` (`build/s9/gates_win322d.log`), Win64 FPC 3.2.2 `x86_64-win64` `111 PASS / 1 SKIP / 0 FAIL` (`build/s9/gates_win64d.log`), WSL FPC 3.2.2 `linux-x86_64` `108 PASS / 4 SKIP / 0 FAIL` (`build/s9/gates_wsl6.log`); 4341 PASS / 0 FAIL / 11 SKIP alt kontrol; tek SKIP nedeni `pg_client_matrix` (gerçek PostgreSQL istemcisi yok); WSL SKIP'leri `pg_client_matrix`, `interop_external` (pyarrow yok), `fixtures_openssl`, `selftest_openssl` (OpenSSL DLL yolu verilmedi). Makine okunur: `docs/finalization/gate_summary.csv` (112 satır) + `notrun_register.csv` (9 satır).
> **10M odaklı 64-bit test seti (`087fe5e`, `tests/bench_10m/bench_10m.lpr`):** Win64 FPC 3.2.2 `ppcx64` `x86_64-win64`, `B10M_10000000_r4` (C: çalışma dizini, `DurableOnFlush=0`, varsayılan 64 MB WAL): 310 s, **13 PASS / 0 FAIL**, RC=0; 10M toplu INSERT 67,68 s, ikincil indeks 30,00 s, bileşik indeks 32,27 s, nokta p50 58 µs, range p50 47,5 ms (1 uç tarama 8,755 s), COUNT(*) 3,35 s, GROUP BY 4,55 s, aggregate JOIN 25,37 s, UPDATE 1.000 satır 7,95 s, DELETE 100 satır 12,51 s, yedek 515.141.632 bayt/3,09 s, restore 7,60 s, recovery_open 7,82 s; RSS 4.812.259.328, tepe 6.469.918.720. `B10M_10000000_r1` (D: disk doldu, WAL yazma hatası) ve `r2` (RC=127 path) kanıtı korunur; `r3` sıralanmamış yüzdelik nedeniyle `r4` ile değiştirildi (tarihsel). **10M tam 42 fazlı SQLite karşılaştırmalı benchmark NOT-RUN.**
> **Aggregate JOIN 2M tavanı düzeltmesi (`87dd77d`):** `VDbExecutor.pas` `TryJoinAgg`/`EmitMatch` 2M eşleşme tavanı yalnız non-aggregate yolda kalır (aggregate satır materyalize etmez); sayaçlar Int64. Kırmızı `build/s9/lim_red_join` 28 PASS/3 FAIL (`L9a/L9c/L9e` `ecLimit JOIN sonucu cok buyuk`), yeşil `build/s9/lim_green` 31 PASS/0 FAIL (`L9a/L9c=2000100`, `L9b/L9d=ecLimit`, `L9e=0`).
> **Win64 büyük veri (`87dd77d` + `bench_scale` `VDB_BENCH_WAL_MAX_BYTES`):** FPC 3.2.2 `ppcx64` `x86_64-win64`; `B64_2000000_wal1g_r2` (63 s) ve `B64_5000000_wal1g_r2` (170 s), profil B (`DurableOnFlush=0` ↔ SQLite `synchronous=NORMAL`), `VDB_BENCH_WAL_MAX_BYTES=1 GiB` açıkça ayarlı: 42 faz, 11 PASS/0 FAIL, 13/13 doğruluk kontrolü iki motorda eşit, S7 4.999.500, S8 50/0, S8b doğru, S9 toplam=81.400 yanlış=0. 5M: RSS 2.514.391.040, tepe 4.245.078.016. Varsayılan 64 MB WAL tavanı tek büyük UPDATE'te yetmedi (`B64_2000000_r1`/`B64_5000000_r1` 14 fazda `WAL boyu siniri asildi` NOT-RUN kanıtı korunur).
> **32/64-bit denetimi tur 2 (`0b7aed3`):** Önceki kanıt korunur (WAL tampon sert tavanı, `InstallPage` `VDB_MAX_PAGES`, `NextLSN` sarma, `VDbIdxFile` 2 GB, `VDbUndo` Int64, Arrow/Events/Replication/ChangeLog sınırları; WSL Valgrind 11 hedef `build/s9/valgrind4/` 0 hata, 0 definitely lost).
> **SKILL23 turları ek kanıtlar:** 15 dk soak `build/s9/soak900g` (HEAD `3834f5a`) 12 PASS/0 FAIL; 1 saat soak `build/s9/soak3600a` (HEAD `471bc06`) 12 PASS/0 FAIL; WSL Valgrind Memcheck 11 hedef `build/s9/valgrind4/` 0 hata, 0 definitely lost; heaptrc 12 hedef (`build/s9/heaptrc/`); benchmark/SQLite A/B `bench_new`, `bench_extra_out`, `bench_workloads` (HEAD `471bc06`); 6h/24h soak, 10M tam benchmark, gerçek PostgreSQL, ARM/macOS/BSD, 32-bit Linux/big-endian NOT-RUN (`notrun_register.csv`).
> **STALE:** Bu belgenin aşağıdaki eski tarihli/SHA'lı bölümleri tarihsel kayıttır; güncel durum bu blokta ve sona eklenen SKILL23 bölümlerindendir.

# VDB vs SQLite — Karşılaştırma Özeti (Tek Bakışta)

**Amaç:** VDB ile SQLite arasındaki tüm karşılaştırma sonuçlarını tek belgede toplamak ve
hangi sayının hangi kaynaktan geldiğini göstermek. Bu belge yeni ölçüm üretmez; mevcut
kanıtları birebir aktarır. Ayrıntılı anlatım `SQLITE_BENCHMARK_REPORT.md` içindedir.

**Ortam (tüm turlar):** Windows 11, AMD Ryzen 7 7730U, 15,34 GB RAM, NVMe SSD;
Windows FPC 3.2.4/3.2.2 i386 ve Win64 FPC 3.2.2 `ppcx64`; SQLite tarafı Python 3.14
`sqlite3` (WAL). Oran = VDB / SQLite; **>1 VDB yavaş, <1 VDB hızlı**.

---

## 1. Karşılaştırmalar nerede? (dosya haritası)

| Ne | Dosya | Durum |
|---|---|---|
| Ana anlatı + analiz (5k/100k/1M, P turları) | `docs/finalization/SQLITE_BENCHMARK_REPORT.md` | Güncel §7 (SKILL23, HEAD `471bc06`) + eski §1-§10 (tarihsel) |
| İlk tur ham birleşik sonuçlar | `docs/finalization/BENCHMARK_RESULTS.csv` | **Tarihsel** (HEAD `daa990a`, 304 satır) |
| Güncel 5k/100k/1M ham sonuçlar (profil A/B) | `build/s9/bench_new/bench_new_stats.csv` (252 satır), `bench_new/runs/` | Güncel tur (HEAD `471bc06`) |
| Güncel ek işlemler (`bulk_1tx`, `index_lookup`, `subquery`, `upsert`, `close`) | `build/s9/bench_extra_out/bench_extra_stats.csv` | Güncel tur (HEAD `471bc06`) |
| Güncel tamamlayıcı iş yükleri (`join_group_by`, alt sorgular) | `build/s9/bench_workloads/runs/` | Güncel tur (HEAD `471bc06`) |
| Win64 2M/5M büyük veri oranları | `build/s9/docsec/bench64.md`, `build/s9/bench_ratio64.py`, `build/s9/bench64/runs/B64_{2000000,5000000}_wal1g_r2/bench_scale.csv` | Güncel tur (kaynak `87dd77d`) |
| Win64 10M odaklı test | `build/s9/docsec/bench10m.md`, `build/s9/bench10m/runs/B10M_10000000_r4/` | Güncel tur (`087fe5e`); **SQLite karşılaştırması YOK** |
| İlk tur ayrıntılı tablolar (VDB vs SQLite 5k/100k/1M) | `SQLITE_BENCHMARK_REPORT.md` §6, §6.7, §7 | §7 güncel; §6/§6.7 tarihsel |

---

## 2. Güncel 5k / 100k / 1M karşılaştırması (HEAD `471bc06`, §7)

Bu tablolar `SQLITE_BENCHMARK_REPORT.md` §7.3'ten birebir alınmıştır.
5k/100k = 5 tekrar medyanı; 1M = 3 tekrar medyanı. **Profil A** = VDB
`DurableOnFlush=1` ↔ SQLite `synchronous=FULL`; **Profil B** = VDB
`DurableOnFlush=0` (fsync checkpoint'e ertelenir) ↔ SQLite `synchronous=NORMAL`.

### 2.1 1.000.000 satır — ana iş yükleri (VDB / SQLite, oran)

| Faz | Profil A VDB | Profil A SQLite | A oran | Profil B VDB | Profil B SQLite | B oran |
|---|---:|---:|---:|---:|---:|---:|
| backup | 188,96 ms | 21,94 ms | 8,61x | 194,39 ms | 22,04 ms | 8,82x |
| bulk_insert | 8,79 s | 696,74 ms | 12,62x | 5,18 s | 708,95 ms | 7,31x |
| delete | 1,75 s | 1,80 ms | **972,84x** | 1,76 s | 1,50 ms | **1174,36x** |
| distinct | 529,05 ms | 65,30 ms | 8,10x | 536,10 ms | 64,80 ms | 8,27x |
| group_by | 407,23 ms | 348,29 ms | 1,17x | 415,77 ms | 350,94 ms | 1,18x |
| index_composite | 1,99 s | 287,88 ms | 6,91x | 2,03 s | 292,56 ms | 6,95x |
| index_secondary | 1,97 s | 269,47 ms | 7,30x | 1,96 s | 272,59 ms | 7,19x |
| join | 2,32 s | 60,45 ms | **38,32x** | 2,36 s | 59,74 ms | **39,44x** |
| order_by | 1,05 s | 273,18 ms | 3,84x | 1,05 s | 280,88 ms | 3,74x |
| point_lookup | 19,42 ms | 1,57 ms | 12,34x | 19,66 ms | 1,38 ms | 14,21x |
| range_scan | 629,58 ms | 1,01 ms | **623,97x** | 630,55 ms | 1,03 ms | **609,23x** |
| recovery_open | 586,11 ms | 8,78 ms | 66,78x | 576,31 ms | 8,96 ms | 64,31x |
| restore | 542,79 ms | 23,17 ms | 23,42x | 548,94 ms | 23,94 ms | 22,93x |
| result_stream | 840,93 ms | 321,50 ms | 2,62x | 850,96 ms | 325,64 ms | 2,61x |
| scan | 402,97 ms | 41,07 ms | 9,81x | 403,97 ms | 41,33 ms | 9,78x |
| schema | 2,41 ms | 2,42 ms | 0,99x | 1,38 ms | 1,70 ms | 0,81x |
| single_insert | 87,28 ms | 63,70 ms | 1,37x | 22,71 ms | 3,14 ms | 7,24x |
| tx_commit | 121,03 ms | 18,21 ms | 6,65x | 66,61 ms | 3,16 ms | 21,08x |
| tx_rollback | 10,54 ms | 614 µs | 17,16x | 10,54 ms | 604 µs | 17,45x |
| update | 4,62 s | 248,34 ms | 18,61x | 4,60 s | 247,05 ms | 18,64x |
| concurrent_readers | 461,19 ms | — | — | 465,97 ms | — | — |
| concurrent_writers | 1,04 s | — | — | 1,00 s | — | — |

> `concurrent_readers` / `concurrent_writers` yalnız VDB'de ölçülür; SQLite satırı yoktur,
> oran verilmez.

### 2.2 5k ve 100k oranları (özet, medyan)

| Faz | A 5k | A 100k | B 5k | B 100k |
|---|---:|---:|---:|---:|
| bulk_insert | 12,71x | 14,38x | 7,92x | 8,47x |
| delete | 30,58x | 168,19x | 54,30x | 242,23x |
| range_scan | 48,64x | 1083,58x | 48,54x | 1082,67x |
| join | 35,39x | 41,72x | 36,67x | 43,13x |
| group_by | 1,86x | 1,29x | 1,89x | 1,30x |
| update | 13,00x | 13,46x | 20,47x | 13,16x |
| recovery_open | 7,02x | 21,39x | 7,32x | 21,68x |
| restore | 11,44x | 14,95x | 11,87x | 17,13x |
| tx_commit | 4,29x | 4,85x | 16,50x | 22,76x |
| tx_rollback | 18,79x | 18,13x | 19,85x | 17,76x |
| point_lookup | 14,17x | 12,68x | 14,31x | 12,44x |
| scan | 8,43x | 6,10x | 9,37x | 6,28x |
| schema | 1,02x | 1,09x | 0,80x | 1,06x |

Tam 5k/100k tabloları (tüm fazlar, mutlak süreler) `SQLITE_BENCHMARK_REPORT.md` §7.3 ve
`build/s9/bench_new/bench_new_stats.csv` içindedir.

### 2.3 Ek işlemler (HEAD `471bc06`, 3 tekrar medyan; `bench_extra`)

| Faz | Profil | 5k VDB / SQLite | 100k VDB / SQLite | 1M VDB / SQLite |
|---|---|---:|---:|---:|
| bulk_1tx | A | 19,71 / 3,40 ms (5,79x) | 401,58 / 64,57 ms (6,22x) | 4.398,12 / 704,95 ms (6,24x) |
| bulk_1tx | B | 17,53 / 2,89 ms (6,07x) | 377,15 / 62,32 ms (6,05x) | 4.401,42 / 723,08 ms (6,09x) |
| index_lookup | A | 8,96 / 6,73 ms (1,33x) | 9,77 / 116,07 ms (**0,08x**) | 10,00 / 1.446,61 ms (**0,01x**) |
| index_lookup | B | 8,81 / 6,69 ms (1,32x) | 9,44 / 116,36 ms (**0,08x**) | 11,04 / 1.442,61 ms (**0,01x**) |
| subquery | A | 145,77 / 2,66 ms (54,88x) | 3.176,95 / 68,77 ms (46,19x) | **NOT-RUN** (VDB skip) / 715,40 ms |
| subquery | B | 143,46 / 2,69 ms (53,27x) | 3.079,11 / 68,02 ms (45,27x) | **NOT-RUN** (VDB skip) / 709,50 ms |
| upsert | A | 1.230,20 / 78,11 ms (15,75x) | 20.918,93 / 80,25 ms (260,68x) | **NOT-RUN** (VDB skip) / 68,47 ms |
| upsert | B | 916,40 / 3,80 ms (241,10x) | 18.769,77 / 14,66 ms (**1280,60x**) | **NOT-RUN** (VDB skip) / 4,23 ms |
| close | A | 10,53 / 1,74 ms (6,06x) | 32,71 / 1,66 ms (19,66x) | 319,07 / 3,62 ms (88,19x) |
| close | B | 12,14 / 2,40 ms (5,07x) | 37,71 / 1,71 ms (22,09x) | 332,39 / 3,77 ms (88,05x) |

> `index_lookup` <1: VDB SQLite'tan hızlı (1M'de ~90-91x).
> 1M `subquery`/`upsert` VDB tarafı bilerek atlandı (`BENCH_EXTRA_SKIP`); 100k'da aynı
> hataların (100k'da OOM) tekrarlanacağı kanıtlanmıştı. SQLite değerleri yalnız referanstır.

### 2.4 Tamamlayıcı iş yükleri (`bench_workloads`, HEAD `471bc06`, toplam µs)

SQLite karşılaştırması bu araçta yoktur; yalnız VDB A/B ve boyutlar arası ölçüm vardır.

| Faz | 5k A | 5k B | 100k A | 100k B | 1M A | 1M B |
|---|---:|---:|---:|---:|---:|---:|
| sec_idx_insert (200) | 275.548 | 53.876 | 307.194 | 86.088 | 370.870 | 156.508 |
| sec_idx_update (200) | 313.557 | 76.613 | 349.505 | 127.728 | 413.370 | 124.195 |
| join_group_by (3) | 30.827 | 31.495 | 737.203 | 747.522 | 7.957.314 | 8.245.878 |
| in_subquery (5) | 79.782 | 78.916 | 2.489.609 | 2.538.895 | 18.327.425 | 18.818.601 |
| not_in_subquery (5) | 79.235 | 88.481 | 2.289.148 | 2.388.422 | 20.173.201 | 20.658.651 |
| correlated_subquery (1) | 2.833.970 | 2.843.361 | **SKIPPED** | **SKIPPED** | **SKIPPED** | **SKIPPED** |
| early_cursor_stop (20) | 3.932 | 3.346 | 4.782 | 5.417 | 5.140 | 4.127 |

`correlated_subquery` 5k'da 2,83 s → 100k'da 1745 s; süperlineer olduğu için 100k/1M'de
`SKIPPED` (PASS değil).

---

## 3. Win64 büyük veri: 2M ve 5M (kaynak `87dd77d`, profil B, 1 GiB WAL)

FPC 3.2.2 `ppcx64` `x86_64-win64`; `DurableOnFlush=0` ↔ `synchronous=NORMAL`;
`VDB_BENCH_WAL_MAX_BYTES=1073741824` (1 GiB) açıkça verildi. Her iki koşu 42 faz,
11 PASS / 0 FAIL, 13/13 doğruluk kontrolü iki motorda eşit. Süreler `bench_scale.csv`
`total_us` değerleridir (`bench_ratio64.py` çıktısı).

| Faz | 2M VDB | 2M SQLite | 2M oran | 5M VDB | 5M SQLite | 5M oran |
|---|---:|---:|---:|---:|---:|---:|
| schema | 1,47 ms | 1,38 ms | 1,07x | 1,43 ms | 1,34 ms | 1,07x |
| bulk_insert | 11,405 s | 1,427 s | 7,99x | 29,483 s | 3,558 s | 8,29x |
| single_insert | 22,7 ms | 3,8 ms | 5,90x | 22,6 ms | 3,3 ms | 6,75x |
| index_secondary | 3,919 s | 0,614 s | 6,38x | 14,433 s | 1,541 s | 9,37x |
| index_composite | 3,731 s | 0,635 s | 5,88x | 15,298 s | 1,936 s | 7,90x |
| point_lookup | 18,7 ms | 1,5 ms | 12,74x | 19,1 ms | 1,5 ms | 12,75x |
| range_scan | 0,550 s | 1,0 ms | **554,90x** | 0,566 s | 1,0 ms | **551,32x** |
| group_by | 0,813 s | 0,687 s | 1,18x | 2,135 s | 1,829 s | 1,17x |
| join | 4,522 s | 0,117 s | **38,62x** | 11,116 s | 0,291 s | **38,18x** |
| order_by | 2,167 s | 0,543 s | 3,99x | 5,389 s | 1,333 s | 4,04x |
| distinct | 0,991 s | 0,126 s | 7,85x | 2,504 s | 0,310 s | 8,07x |
| result_stream | 1,811 s | 0,619 s | 2,92x | 5,530 s | 1,582 s | 3,50x |
| tx_commit | 84 ms | 2,8 ms | 24,07x | 176 ms | 3,2 ms | 55,57x |
| tx_rollback | 10,7 ms | 0,6 ms | 18,23x | 10,6 ms | 0,6 ms | 18,64x |
| update | 11,284 s | 0,499 s | 22,60x | 28,456 s | 1,282 s | 22,20x |
| scan | 1,170 s | 0,078 s | 15,06x | 2,896 s | 0,197 s | 14,67x |
| delete | 3,738 s | 1,5 ms | **2513,52x** | 10,093 s | 1,5 ms | **6679,84x** |
| recovery_open | 1,274 s | 14,9 ms | 85,63x | 3,371 s | 30,9 ms | 108,97x |
| backup | 0,465 s | 42,9 ms | 10,84x | 1,025 s | 119,5 ms | 8,57x |
| restore | 1,269 s | 52,2 ms | 24,31x | 3,125 s | 127,5 ms | 24,52x |

Bellek: 2M RSS 1.008.988.160 / tepe 1.693.978.624; 5M RSS 2.514.391.040 / tepe
4.245.078.016. Koşu süreleri: 2M 63 s, 5M 170 s.

**Dürüst sınır:** İlk 2M/5M koşuları varsayılan `WalMaxBytes=64 MB` ile tek büyük
UPDATE'te `WAL boyu siniri asildi (101–257 MB > 64 MB)` verip 14 fazda durdu
(`B64_2000000_r1`, `B64_5000000_r1`, kanıt korunur). Yani varsayılan 64 MB WAL tavanı
2M/5M ölçeğinde tek işlemde yetersizdir; 1 GiB açıkça verilerek tam koşu geçmiştir.

---

## 4. 10M durumu (`087fe5e`, `bench_10m`)

- `tests/bench_10m/bench_10m.lpr` bağımsız odaklı settir; 112 kapılık süite DAHİL DEĞİLDİR.
- `B10M_10000000_r4`: Win64 FPC 3.2.2 `ppcx64`, C: çalışma dizini, `DurableOnFlush=0`,
  varsayılan 64 MB WAL, 310 s, **13 PASS / 0 FAIL**, RC=0.
- **Bu sette SQLite karşılaştırması YOKTUR.** Yalnız VDB ölçümü vardır:
  bulk_insert 67,68 s; index_secondary 30,00 s; index_composite 32,27 s;
  point_lookup p50 58 µs; range_scan p50 47,5 ms (bir uç tarama 8,755 s);
  COUNT(*) 3,35 s; GROUP BY 4,55 s; aggregate JOIN 25,37 s; UPDATE 1.000 satır 7,95 s;
  DELETE 100 satır 12,51 s; backup 3,09 s (515.141.632 bayt); restore 7,60 s;
  recovery_open 7,82 s. RSS 4.812.259.328 / tepe 6.469.918.720.
- **10M tam 42 fazlı SQLite karşılaştırmalı benchmark NOT-RUN'dır.** 10M için SQLite'a
  karşı performans iddiası yoktur.
- Tarihsel: `B10M_10000000_r1` (D: doldu, WAL yazma hatası), `r2` (RC=127), `r3`
  (sıralanmamış yüzdelik) korunur; geçerli koşu `r4`'tür.

---

## 5. İlk tur (tarihsel, HEAD `daa990a`) — özet fark

`SQLITE_BENCHMARK_REPORT.md` §1-§10 ve `BENCHMARK_RESULTS.csv` ilk ölçümdür
(2026-12-13, `daa990a`); §7'deki güncel turun sayılarıyla karıştırılmamalıdır. İlk turun
1M Profil A tablosundan çarpıcı satırlar (tarihsel):

| Faz | VDB | SQLite | Oran |
|---|---:|---:|---:|
| range_scan | 12,09 s | 1,0 ms | 11.958x |
| join | 138,25 s | 61,0 ms | 2.267x |
| result_stream | 309,00 s | 322,7 ms | 957x |
| delete | 1,89 s | 1,9 ms | 1.004x |
| update | 51,54 s | 258,0 ms | 200x |
| tx_rollback | 2.046,33 s | 645 µs | 3.172.609x |
| group_by | 427,3 ms | 356,0 ms | 1,20x |
| index_lookup (100k) | 12,66 ms | 109,6 ms | 0,12x (VDB 8,7x hızlı) |

İlk turun 1M `subquery`/`upsert` satırları 32-bit OOM nedeniyle ölçülemedi; bu kök neden
sonraki turlarda ele alındı (§2.3'te 100k'da 45-55x subquery ve 261-1281x upsert ölçüldü,
1M'de VDB tarafı skip). İlk turun tam tabloları `SQLITE_BENCHMARK_REPORT.md` §6'da
değiştirilmeden durur.

---

## 6. Dürüst sınırlar ve açık kalemler

- **Profil B yalnız kendi içinde anlamlıdır:** iki motor da commit'te fsync yapmaz, ancak
  WAL uygulamaları ve checkpoint zamanlamaları birebir aynı değildir.
- **range_scan** VDB'de 5k'dan 5M'ye 610-11958x aralığında yavaş; kök neden (PK aralık
  taraması mı, tam tarama mı) bu turlarda izole edilmedi — açık performans kalemi.
- **delete, update, join, recovery_open, restore** ciddi açıklar olarak duruyor.
- **subquery/upsert:** 100k'da 32-bit OOM kanıtlanmıştı; 1M'de VDB tarafı koşulmadı
  (`SKIP`/`NOT-RUN`), SQLite sayıları yalnız referanstır.
- **10M tam benchmark, 6h/24h soak, gerçek PostgreSQL** NOT-RUN; karar hâlâ
  **KOŞULLU KULLANIMA HAZIR** (`PRODUCTION_READINESS.md`).
- Tüm eski tarihli/SHA'lı sonuçlar silinmez; bu belgedeki güncel sayılar `Reviewed HEAD`
  bloğundaki HEAD'e, tarihsel bölümler ise kendi SHA'larına aittir.

---

## 7. Tur A–E — Yazma Performansı Kabul Kapıları (2026-12-19, HEAD `d8d290cc1b5925bdb14812487e489c8ff37486b1`)

> Bu bölüm `VDB_V3_CRITICAL_WRITE_PERFORMANCE_SKILL.md` §7/§9 Tur A–E turunun
> güncel sonucudur. §2–§6'daki tablolar tarihseldir ve bu bölümdeki sayılarla
> karıştırılmamalıdır.

### 7.1 Ölçüm düzeneği ve adalet

- Araç: `tests/bench_scale/write_gates.lpr` + `tests/bench_scale/write_gates.py`
  (commit `2b491ca`; düzeltmeler `18caacc`). Her iki motor da aynı şema
  `bench(id INTEGER PRIMARY KEY, grp INTEGER, val INTEGER, txt TEXT)` ve aynı
  satır verisiyle, aynı işlem sınırıyla (bulk/range/update = tek tx; autocommit =
  satır başına tx; point_delete = 200 ayrı tx) koşar.
- Eşdeğer profiller: **A** = VDB `DurableOnFlush=1` ↔ SQLite WAL +
  `synchronous=FULL`; **B** = VDB `DurableOnFlush=0` ↔ WAL + `synchronous=NORMAL`.
  Her iki koşuda `write_gates.out` `PROFILE_MATCH=yes`, `ERRORS=0` yazar.
- Yöntem (Skill §2): 1 ısınma + 5 bağımsız tekrar; P50/P95/P99; rows/s, tx/s;
  `DB_BYTES`/`WAL_BYTES`; her CSV/JSON satırında HEAD SHA, derleyici, platform,
  durability ve transaction sütunları. Ham çıktı: `build/s9/wg_A_full_d8d/`,
  `build/s9/wg_B_full_d8d/` (`write_gates.csv`, `write_gates.json`,
  `write_gates_summary.csv/json`, `write_gates.out`).
- Komutlar:
  - `C:\Python314\python.exe tests\bench_scale\write_gates.py --profile A --vdb-exe build\s9\write_gates\write_gates.exe --out build\s9\wg_A_full_d8d --reps 5 --warmup 1 --tag h32_A_full_d8d`
  - aynı komut `--profile B --out build\s9\wg_B_full_d8d --tag h32_B_full_d8d`
  - Derleme: `build/s9/build_bench_scale.sh` (`BENCH_SCALE_BUILD_RC=0`,
    `WRITE_GATES_BUILD_RC=0`), Windows FPC 3.2.4 i386, Python 3.14.0, SQLite 3.50.4.
- **Adalet sınırları (dürüst not):** (a) VDB WAL üzerinde `CheckpointBytes=8 MB`
  eşiğiyle otomatik checkpoint yapar; SQLite da WAL checkpoint yapar ama zamanlamaları
  birebir aynı değildir; `WAL_BYTES` her satırda raporlanmıştır. (b) H29 hızlı
  PK-BETWEEN yolları `TPkOrdCache` (`FPkOrd`) ön-dolgusuna dayanır; bu önbellek aynı
  oturumdaki `InsertEx`/prefill sırasında dolar, testlerde ayrıca `BuildPkIdx`
  ısıtması YAPILMAMIŞTIR. (c) SQLite tarafı Python `sqlite3` üzerinden çalışır;
  ölçülen süre yalnız `cur.execute`/commit bölümüdür (doğrulama sorguları dışarıda).

### 7.2 Profil A (durable=1 ↔ SQLite WAL+FULL), p50 µs (5 tekrar)

| İş yükü | Boyut | VDB p50 | SQLite p50 | Oran (VDB/SQLite) | 3× kapısı |
|---|---:|---:|---:|---:|---|
| bulk_insert | 100.000 | 237.950 | 147.957 | 1,608x | PASS |
| bulk_insert | 1.000.000 | 3.077.102 | 1.447.336 | 2,126x | PASS |
| autocommit_insert | 10.000 | 4.191.553 | 3.482.839 | 1,203x | PASS |
| autocommit_insert | 100.000 | 43.881.546 | 37.957.959 | 1,156x | PASS |
| point_delete | 100.000 | 75.623 | 280.060 | 0,270x | PASS |
| range_delete_500 | 100.000 | 1.430 | 429 | **3,333x** | **FAIL** |
| range_delete_10k | 100.000 | 13.973 | 1.323 | **10,562x** | **FAIL** |
| update_10k | 100.000 | 40.089 | 3.964 | **10,113x** | **FAIL** |

### 7.3 Profil B (durable=0 ↔ SQLite WAL+NORMAL), p50 µs (5 tekrar)

| İş yükü | Boyut | VDB p50 | SQLite p50 | Oran (VDB/SQLite) | 3× kapısı |
|---|---:|---:|---:|---:|---|
| bulk_insert | 100.000 | 254.914 | 104.203 | 2,446x | PASS |
| bulk_insert | 1.000.000 | 3.379.887 | 1.360.858 | 2,484x | PASS |
| autocommit_insert | 10.000 | 765.790 | 329.917 | 2,321x | PASS |
| autocommit_insert | 100.000 | 6.371.801 | 3.227.243 | 1,974x | PASS |
| point_delete | 100.000 | 11.231 | 5.148 | 2,182x | PASS |
| range_delete_500 | 100.000 | 1.339 | 152 | **8,809x** | **FAIL** |
| range_delete_10k | 100.000 | 13.455 | 884 | **15,221x** | **FAIL** |
| update_10k | 100.000 | 24.292 | 1.795 | **13,533x** | **FAIL** |

### 7.4 H26–H30 optimizasyonları (uygulanan ve ölçülen)

| Commit | Değişiklik | Ölçülen etki (önce/sonra, aynı wheel) |
|---|---|---|
| `0d46eb3` | SQL satır döngülerinde motor okuma kapısı tutma + CBO | okuma yolu; regresyon kapıları yeşil |
| `50ef533` | PK indeksinde artımlı güncelleme + hızlı aralık toplama | PK indeks yapımı hızlandı |
| `85ee7cf` | SO5: `FlushIdxPending` ilk değeri alıyor (heap sızıntısı) | soak sızıntısı kapandı |
| `c5178b0` | WAL: okuma/pending sayfalarını güncel commit'e yeniden yazma | WAL şişmesi düzeltildi |
| `0899ee1` | H26: `FastKeyHash`, `ReadRowExT`, `UpdateRowInPlaceT` | nokta/aralık update hızlı şerit |
| `47e0af8` | H27: silmede tek dizin araması + tek sayfa erişimi (`DeleteWithOld`) | delete yolu kısaldı |
| `f8f734f` | H28: PK indeks ASCII hash doğrulaması + CPUPROF duvar saati | PK build hızlandı |
| `a03445b` | H28: literal INSERT hızlı şeridi (+ `literal_insert` kapısı 14 PASS) | insert hızlı şerit |
| `ce55d82` | H28b/c: dosya kimliği denetimi dizin bildirimiyle | açılış denetimi hızlandı |
| `1206e1c` | H29: `TPkOrdCache` + `FastDeletePkRange`/`FastUpdatePkRange` (binary patch) | update_10k 53,5x → ~12x; range_delete 150x → ~13x (quick B3→B7) |
| `ec370b9` | H30: heap `PutWithOld` (tek dizin sondalaması) | commit `cm:apply` 10.473 → 8.105 µs (profwrite 10K update) |
| `d8d290c` | repl: grup dizini fsync'i parti sonunda bir kez (WSL `repl_v3` d11) | `repl_v3` 270 PASS / 0 FAIL |

H31 (bitişik undo tamponu: `PutWithOldInto`/`DeleteWithOldInto`) denendi ve
ölçüldü (profwrite + quick B8): ölçülebilir kazanç yok (update_cold UPD ~15.8–16.1 ms
vs H30 14.3 ms; range_cold 10K commit ~7.2 ms vs 7.1 ms); **geri alındı**, üretim
ağacına girmedi (`build/s9/h31_reverted.diff`).

### 7.5 Tur C kök neden özeti (ölçülen, kapatılmayan)

- `update_10k`: satır başına maliyet `FastUpdatePkRange` get (~10,6 ms / 10K = 1,06 µs)
  + patch (~1,7 ms) + put (~4,7 ms) + `ApplyBatch` `PutWithOld` (~6,7–8,1 ms) +
  WAL/commit (~0,5–1 ms). Ana kalem heap anahtar uzayının rastgele hash dağılımı:
  `FastKeyHash` → `DirHash` ardışık PK'ları `FDir` (≈6 MB, L3 dışı) içinde rastgele
  yuvalara dağıtıyor; SQLite sıralı B-tree'de yakın sayfalarda kalıyor.
- `range_delete_10k`: aynı dizin sondalama + `DeleteWithOld` hücre silme; commit
  içinde `cm:apply` ~6,6 ms / 10K (H30).
- `autocommit_insert` (B): commit başına ~40,7 µs (WAL 20,2; hazırlık 10,3;
  checkpoint 5,9; `cm:apply` 5,9; datawrite 3,2; release 3,2 µs).
- `point_delete` (B) 2,18x PASS; bulk 100K/1M 2,1–2,5x PASS (marj dar).

### 7.6 Tur E kararı

**`FAIL — WRITE PERFORMANCE STILL BLOCKING`**

- PASS: bulk INSERT 100K/1M, autocommit INSERT 10K/100K (A ve B), point DELETE
  (A ve B).
- FAIL: PK range DELETE 500 (~3,3x A / ~8,8x B), PK range DELETE 10K (~10,6x A /
  ~15,2x B), UPDATE 10K (~10,1x A / ~13,5x B) — 3× release eşiği aşılıyor.
- Güvenlik/regresyon kanıtı: WSL `run_regs_one.sh` 14 kapı (Skill §8 listesi)
  REGS_FAILED=0; `run_literal_insert.sh` 14 PASS / 0 FAIL; WSL tam 112-kapı süiti
  `d8d290c`: 108 PASS / 4 SKIP / 0 FAIL (`build/s9/gates_wsl10.log`; SKIP'ler
  `pg_client_matrix`, `interop_external`, `fixtures_openssl`, `selftest_openssl` —
  PASS sayılmadı). Kalan yavaş yollar için derin motor değişikliği (sıralı sayfa-yerel
  toplu silme/güncelleme veya dizin yapısı değişimi) gerekir; bu turda yapılmadı.
