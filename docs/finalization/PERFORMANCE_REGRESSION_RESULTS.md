> **Reviewed HEAD:** `087fe5e6cfe87560949a7db6a4b9e721d08fc40c` (2026-12-18)
> **Güncel tam süit (tur 3, kaynak `87dd77d`; motor kodu sonrasında değişmedi — yalnız bağımsız `bench_10m` testi eklendi, 112 kapı listesi sabit):** 112 kapı → Windows FPC 3.2.4 i386 `111 PASS / 1 SKIP / 0 FAIL` (`build/s9/gates_full30.log`), Windows FPC 3.2.2 i386 `111 PASS / 1 SKIP / 0 FAIL` (`build/s9/gates_win322d.log`), Win64 FPC 3.2.2 `x86_64-win64` `111 PASS / 1 SKIP / 0 FAIL` (`build/s9/gates_win64d.log`), WSL FPC 3.2.2 `linux-x86_64` `108 PASS / 4 SKIP / 0 FAIL` (`build/s9/gates_wsl6.log`); 4341 PASS / 0 FAIL / 11 SKIP alt kontrol; tek SKIP nedeni `pg_client_matrix` (gerçek PostgreSQL istemcisi yok); WSL SKIP'leri `pg_client_matrix`, `interop_external` (pyarrow yok), `fixtures_openssl`, `selftest_openssl` (OpenSSL DLL yolu verilmedi). Makine okunur: `docs/finalization/gate_summary.csv` (112 satır) + `notrun_register.csv` (9 satır).
> **10M odaklı 64-bit test seti (`087fe5e`, `tests/bench_10m/bench_10m.lpr`):** Win64 FPC 3.2.2 `ppcx64` `x86_64-win64`, `B10M_10000000_r4` (C: çalışma dizini, `DurableOnFlush=0`, varsayılan 64 MB WAL): 310 s, **13 PASS / 0 FAIL**, RC=0; 10M toplu INSERT 67,68 s, ikincil indeks 30,00 s, bileşik indeks 32,27 s, nokta p50 58 µs, range p50 47,5 ms (1 uç tarama 8,755 s), COUNT(*) 3,35 s, GROUP BY 4,55 s, aggregate JOIN 25,37 s, UPDATE 1.000 satır 7,95 s, DELETE 100 satır 12,51 s, yedek 515.141.632 bayt/3,09 s, restore 7,60 s, recovery_open 7,82 s; RSS 4.812.259.328, tepe 6.469.918.720. `B10M_10000000_r1` (D: disk doldu, WAL yazma hatası) ve `r2` (RC=127 path) kanıtı korunur; `r3` sıralanmamış yüzdelik nedeniyle `r4` ile değiştirildi (tarihsel). **10M tam 42 fazlı SQLite karşılaştırmalı benchmark NOT-RUN.**
> **Aggregate JOIN 2M tavanı düzeltmesi (`87dd77d`):** `VDbExecutor.pas` `TryJoinAgg`/`EmitMatch` 2M eşleşme tavanı yalnız non-aggregate yolda kalır (aggregate satır materyalize etmez); sayaçlar Int64. Kırmızı `build/s9/lim_red_join` 28 PASS/3 FAIL (`L9a/L9c/L9e` `ecLimit JOIN sonucu cok buyuk`), yeşil `build/s9/lim_green` 31 PASS/0 FAIL (`L9a/L9c=2000100`, `L9b/L9d=ecLimit`, `L9e=0`).
> **Win64 büyük veri (`87dd77d` + `bench_scale` `VDB_BENCH_WAL_MAX_BYTES`):** FPC 3.2.2 `ppcx64` `x86_64-win64`; `B64_2000000_wal1g_r2` (63 s) ve `B64_5000000_wal1g_r2` (170 s), profil B (`DurableOnFlush=0` ↔ SQLite `synchronous=NORMAL`), `VDB_BENCH_WAL_MAX_BYTES=1 GiB` açıkça ayarlı: 42 faz, 11 PASS/0 FAIL, 13/13 doğruluk kontrolü iki motorda eşit, S7 4.999.500, S8 50/0, S8b doğru, S9 toplam=81.400 yanlış=0. 5M: RSS 2.514.391.040, tepe 4.245.078.016. Varsayılan 64 MB WAL tavanı tek büyük UPDATE'te yetmedi (`B64_2000000_r1`/`B64_5000000_r1` 14 fazda `WAL boyu siniri asildi` NOT-RUN kanıtı korunur).
> **32/64-bit denetimi tur 2 (`0b7aed3`):** Önceki kanıt korunur (WAL tampon sert tavanı, `InstallPage` `VDB_MAX_PAGES`, `NextLSN` sarma, `VDbIdxFile` 2 GB, `VDbUndo` Int64, Arrow/Events/Replication/ChangeLog sınırları; WSL Valgrind 11 hedef `build/s9/valgrind4/` 0 hata, 0 definitely lost).
> **SKILL23 turları ek kanıtlar:** 15 dk soak `build/s9/soak900g` (HEAD `3834f5a`) 12 PASS/0 FAIL; 1 saat soak `build/s9/soak3600a` (HEAD `471bc06`) 12 PASS/0 FAIL; WSL Valgrind Memcheck 11 hedef `build/s9/valgrind4/` 0 hata, 0 definitely lost; heaptrc 12 hedef (`build/s9/heaptrc/`); benchmark/SQLite A/B `bench_new`, `bench_extra_out`, `bench_workloads` (HEAD `471bc06`); 6h/24h soak, 10M tam benchmark, gerçek PostgreSQL, ARM/macOS/BSD, 32-bit Linux/big-endian NOT-RUN (`notrun_register.csv`).
> **STALE:** Bu belgenin aşağıdaki eski tarihli/SHA'lı bölümleri tarihsel kayıttır; güncel durum bu blokta ve sona eklenen SKILL23 bölümlerindendir.

# VDB V3 - Performans Regresyon Sonuclari

Tarih: 2026-11-25
Kapsam: guncel calisma agaci vs HEAD baseline (ea535ce)
Platform: Windows (i386-win32, fpc 3.2.4), tek makine

## Amac ve durust cerceve

Amac, SKILL8 turunda aaca eklenen degisikliklerin performansi
yavaslatmadigini olcmektir. Ancak bu turda N kod degisikligi KALMADI:
calisma agaci ile HEAD arasindaki tek fark iki Turkce yorum blogudur
(VDbPageEngine.pas, VDbPageStore.pas). Yani iki ikili SEMANTIK OLARAK
AYNI kodu calistirir.

Bu nedenle bu olcum iki isi birden yapar:

1. Yorum degisikliginin performansa etkisi olmadigini gosterir.
2. Ayni kodun iki bagimsiz kosusunda olculen sapmayi (gurultu tabanini)
   ortaya koyar. Asagidaki "regresyon" isaretleri bu gurultunun
   gorunur halidir; kod kaynakli bir yavaslama oldugu IDDIA EDILMEZ.

Bu bir karsilastirmali benchmark degildir; baska donanimda farkli cikar.

## Yontem

- Olcum: `tests/bench_scale/bench_scale.lpr` (saf native fpc).
- Guncel agac: `-FuD:\veritabani` -> `build/tscC/bench_scale.exe`.
- HEAD: `git archive HEAD` -> `build/headperf` -> `build/tscH/bench_scale.exe`.
- Iki profil, her ikisi de iki agacta AYNI parametrelerle:
  - profA: `VDB_BENCH_VDB_DURABLE=1`, `VDB_BENCH_SQLITE_SYNC=FULL`
  - profB: `VDB_BENCH_VDB_DURABLE=0`, `VDB_BENCH_SQLITE_SYNC=NORMAL`
- Boyutlar: `"5000,100000"`. Kosular SERI (paralel yok).
- Her kosu: `SONUC: 19 PASS, 0 FAIL`, `EXITCODE=0`
  (`build/bcA.log`, `build/bcB.log`, `build/bhA.log`, `build/bhB.log`).
- Karsilastirma yalniz `vdb` motoru icin yapildi (SQLite degeri referans
  olarak ayni kosuda uretildi, karsilastirmaya katilmadi).
- Oran = guncel / HEAD. Oran > 1 guncel agacin daha YAVAS oldugunu
  gosterir. Esik: oran >= 1.10 -> "regresyon" olarak isaretlendi.
- 44 faz (22 faz x 2 boyut) karsilastirildi; p50 ve p95 ayri ayri.

## profA (tam dayaniklilik: VDB fsync/commit = SQLite FULL)

`KARSILASTIRILAN_FAZ=44 REGRESYON_P50=1 REGRESYON_P95=1`

Esigi asan tek faz:

| boyut | faz | n | guncel p50 | HEAD p50 | oran | guncel p95 | HEAD p95 | oran |
|---|---|---|---|---|---|---|---|---|
| 5000 | concurrent_writers | 50 | 54149 | 43735 | 1.24 | 54149 | 43735 | 1.24 |

Diger 43 fazin tamami 1.10 esiginin altinda; cogu 0.90-1.06 bandinda.
One cikan iyilesmeler (guncel daha hizli): tx_commit 5000 -> 0.78,
recovery_open 5000 -> 0.76, group_by 5000 -> 0.74.

## profB (dengeli: VDB fsync checkpoint'e ertelenir = SQLite NORMAL)

`KARSILASTIRILAN_FAZ=44 REGRESYON_P50=6 REGRESYON_P95=6`

Esigi asan fazlar:

| boyut | faz | n | guncel p50 | HEAD p50 | oran | guncel p95 | HEAD p95 | oran |
|---|---|---|---|---|---|---|---|---|
| 5000 | backup | 1 | 2723 | 1741 | 1.56 | 2723 | 1741 | 1.56 |
| 5000 | bulk_insert | 5000 | 41345 | 36577 | 1.13 | 41345 | 36577 | 1.13 |
| 5000 | recovery_open | 1 | 16494 | 9166 | 1.80 | 16494 | 9166 | 1.80 |
| 5000 | restore | 1 | 23996 | 13810 | 1.74 | 23996 | 13810 | 1.74 |
| 100000 | index_composite | 1 | 4125288 | 3469680 | 1.19 | 4125288 | 3469680 | 1.19 |
| 100000 | schema | 1 | 1737 | 1464 | 1.19 | 1737 | 1464 | 1.19 |

## Yorum (durust)

- Dort fazin `n` degeri 1'dir (backup, recovery_open, restore, schema):
  tek ornekten olculur, en gurultulu fazlardir. profA'da ayni fazlar
  0.76-1.02 bandinda cikarken profB'de 1.56-1.80 cikmasi, farkin kod
  degil zamanlama/onbellek/dosya sistemi kaynakli oldugunu gosterir.
- Iki agac SEMANTIK OLARAK AYNI oldugu icin, burada isaretlenen fazlardan
  hicbiri "gercek performans regresyonu" olarak sunulamaz. Dogru ifade:
  "olculen sapma, bu makinede tek kosuluk gurultu tabaninin sinirlari
  icindedir; kod kaynakli regresyon tespit edilmedi ve aranamaz, cunku
  karsilastirilan iki ikili ayni kodu calistirir."
- Ayni sekilde "hic regresyon yok" da iddia edilmez; n=1 fazlarda sapma
  olcumu bu makinede 1.5x'e kadar cikabilmektedir.
- VDB'nin SQLite'a gore mutlak yavasligi (orn. 100000 satirda join,
  range_scan, delete) bu raporun konusu DEGILDIR; eski `build/tsc/profA`
  olcumleri bu turda kullanilmadi.

## Olculmemis olanlar (NOT-RUN)

- Linux uzerinde ayni perf kosusu: NOT-RUN.
- Cok kosuluk (tekrar ortalamasi / guven araligi) olcum: NOT-RUN.
  Her faz icin tek kosu alinmistir.
- Farkli donanim / disk / isletim sistemi: NOT-RUN.
- Uzun sureli (2 saat) yuk altinda perf drift: NOT-RUN.
- Bellek profili ayri olcum: bench_scale S6 kapisi RSS/peak/heap degeri
  uretir, ancak karsilastirmali bellek regresyon analizi NOT-RUN.

## Tekrar uretme

```
build\mkheadperf.cmd
build\btscC.cmd
build\btscH.cmd
build\perfall.cmd
python build\cmpmd.py build\tscC\profA\bench_scale.csv build\tscH\profA\bench_scale.csv vdb
python build\cmpmd.py build\tscC\profB\bench_scale.csv build\tscH\profB\bench_scale.csv vdb
```

---

## SKILL23 §7/§8 — Performans Ölçüm ve Regresyon Turu (2026-12-17, HEAD `471bc068d3dff42ec4700bb74bd884c05956150b`)

> Yukarıdaki bölümler tarihsel kayıttır (eski HEAD'ler, `perfall.cmd` çıktıları).
> Bu bölüm güncel turda AYNI HEAD ile yeniden derlenip koşulan ölçümleri ve
> kapatılmayan açıkları içerir. Tüm sayılar Windows FPC 3.2.4 i386 üzerinde,
> profil eşleşmesiyle (A: VDB `DurableOnFlush=1` ↔ SQLite `synchronous=FULL`;
> B: `DurableOnFlush=0` ↔ `synchronous=NORMAL`) alınmıştır.

### 1. Bu turda düzeltilen ölçüm hatası (gerçek regresyon değil, ölçüm kusuru)

- `perf_baseline` kapısı Windows'ta `GetTickCount64` kullanıyordu (~15,6 ms
  kuantizasyon) → yanlış FAIL. `NowUs`: Windows'ta `QueryPerformanceCounter`,
  UNIX'te `clock_gettime` (imza `LongInt` — commit `37148fb`). **Eşik 3,50
  DEĞİŞTİRİLMEDİ**; başarılı derleme/koşu kanıtı `gates_full27.log` (PASS) ve
  `gates_wsl3.log` (PASS).
- `run_gates.sh`: her koşuda `crypto_fixtures` exe ve `lib` temizlenir; Windows ve
  WSL süitleri eşzamanlı koşulmaz (`tests/crypto_fixtures/lib` yarışı önlendi).

### 2. Ana benchmark (bench_new, 5k/100k ×5 tekrar, 1M ×3 tekrar, A/B)

Kaynak: `build/s9/bench_new/agg_report.txt`, `bench_new_stats.csv` (252 satır),
`bench_new_metrics.csv` (1534 satır); ham koşular `build/s9/bench_new/runs/`.
Benchmark exe'si güncel HEAD ile yeniden derlendi (`BUILD_OK HEAD=471bc06`,
`SOURCE_SHA256`/`EXE_SHA256` script çıktısında; tazelik kontrolü PASS).
13/13 koşu RC=0 (`A_1M_r2` bu kez PASS — WAL açılış yarışı düzeltmesi sonrası).

Seçilmiş medyanlar (VDB / SQLite, **oransal regresyon** — pozitif = VDB yavaş):

| Faz | 1M Profil A | 1M Profil B | 100k Profil A |
|---|---:|---:|---:|
| `backup` | 188,96 ms / 21,94 ms (8,61x) | — | 21,17 ms / 3,73 ms (5,68x) |
| `bulk_insert` | 8,79 s / 696,74 ms (12,62x) | 5,18 s / 708,95 ms (7,31x) | 858,72 ms / 59,71 ms (14,38x) |
| `delete` | 1,75 s / 1,80 ms (972,84x) | 1,76 s / 1,50 ms (1174,36x) | 215,96 ms / 1,28 ms (168,19x) |
| `distinct` | 529,05 ms / 65,30 ms (8,10x) | — | 51,06 ms / 5,99 ms (8,52x) |
| `group_by` | 407,23 ms / 348,29 ms (1,17x) | 415,77 ms / 350,94 ms (1,18x) | 40,45 ms / 31,25 ms (1,29x) |
| `index_composite` | 1,99 s / 287,88 ms (6,91x) | — | 215,23 ms / 25,27 ms (8,52x) |
| `index_secondary` | 1,97 s / 269,47 ms (7,30x) | — | 185,27 ms / 30,63 ms (6,05x) |
| `join` | 2,32 s / 60,45 ms (38,32x) | 2,36 s / 59,74 ms (39,44x) | 230,84 ms / 5,53 ms (41,72x) |
| `order_by` | 1,05 s / 273,18 ms (3,84x) | — | 99,94 ms / 25,47 ms (3,92x) |
| `point_lookup` | 19,42 ms / 1,57 ms (12,34x) | — | 19,94 ms / 1,57 ms (12,68x) |
| `range_scan` | 629,58 ms / 1,01 ms (623,97x) | 630,55 ms / 1,03 ms (609,23x) | 1,10 s / 1,01 ms (1083,58x) |
| `recovery_open` | 586,11 ms / 8,78 ms (66,78x) | — | 57,98 ms / 2,71 ms (21,39x) |
| `restore` | 542,79 ms / 23,17 ms (23,42x) | — | 55,44 ms / 3,71 ms (14,95x) |
| `result_stream` | 840,93 ms / 321,50 ms (2,62x) | — | 76,55 ms / 31,04 ms (2,47x) |
| `scan` | 402,97 ms / 41,07 ms (9,81x) | — | 22,87 ms / 3,75 ms (6,10x) |
| `schema` | 2,41 ms / 2,42 ms (0,99x) | — | 2,55 ms / 2,33 ms (1,09x) |
| `single_insert` | 87,28 ms / 63,70 ms (1,37x) | 22,71 ms / 3,14 ms (7,24x) | — |
| `tx_commit` | 121,03 ms / 18,21 ms (6,65x) | 66,61 ms / 3,16 ms (21,08x) | — |
| `tx_rollback` | 10,54 ms / 614 µs (17,16x) | — | — |
| `update` | 4,62 s / 248,34 ms (18,61x) | 4,60 s / 247,00 ms (18,64x) | — |
| `concurrent_readers` | 461,19 ms (SQLite yok) | — | — |
| `concurrent_writers` | 1,04 s (SQLite yok) | — | — |

5k Profil A (seçilmiş): `range_scan` 46,35 ms / 953 µs (48,64x), `join` 9,91 ms /
280 µs (35,39x), `delete` 28,44 ms / 930 µs (30,58x), `tx_rollback` 10,47 ms /
557 µs (18,79x).

### 3. Ek iş yükleri (bench_extra, 3 tekrar medyanı)

Kaynak: `build/s9/bench_extra_out/bench_extra_stats.csv`, ham koşular
`build/s9/bench_extra_out/<A|B>/<size>/r1..r3/`. 21/21 koşu VDB_RC=0 ve
SQLITE_RC=0. 1M'de VDB `subquery`/`upsert` **NOT-RUN** (100k'da OOM gözlemi;
`BENCH_EXTRA_SKIP=subquery,upsert`), SQLite değerleri ayrı sütunda verilmiştir.

| Faz | Profil | 5k VDB / SQLite | 100k VDB / SQLite | 1M VDB / SQLite |
|---|---|---:|---:|---:|
| `bulk_1tx` (tek tx) | A | 19,71 / 3,40 ms (5,79x) | 401,58 / 64,57 ms (6,22x) | 4,40 s / 704,95 ms (6,24x) |
| `bulk_1tx` | B | 17,53 / 2,89 ms (6,07x) | 377,15 / 62,32 ms (6,05x) | 4,40 s / 723,08 ms (6,09x) |
| `close` | A | 10,53 / 1,74 ms (6,06x) | 32,71 / 1,66 ms (19,66x) | 319,07 / 3,62 ms (88,19x) |
| `close` | B | 12,14 / 2,40 ms (5,07x) | 37,71 / 1,71 ms (22,09x) | 332,39 / 3,77 ms (88,05x) |
| `index_lookup` | A | 8,96 / 6,73 ms (1,33x) | 9,77 / 116,07 ms (**0,08x**) | 10,00 / 1446,61 ms (**0,01x**) |
| `index_lookup` | B | 8,81 / 6,69 ms (1,32x) | 9,44 / 116,36 ms (**0,08x**) | 11,04 / 1442,61 ms (**0,01x**) |
| `subquery` (`IN`) | A | 145,77 / 2,66 ms (54,88x) | 3,18 s / 68,77 ms (46,19x) | **NOT-RUN** / 715,40 ms |
| `subquery` (`IN`) | B | 143,46 / 2,69 ms (53,27x) | 3,08 s / 68,02 ms (45,27x) | **NOT-RUN** / 709,50 ms |
| `upsert` (autocommit) | A | 1,23 s / 78,11 ms (15,75x) | 20,92 s / 80,25 ms (260,68x) | **NOT-RUN** / 68,47 ms |
| `upsert` (autocommit) | B | 916,40 / 3,80 ms (241,10x) | 18,77 s / 14,66 ms (1280,60x) | **NOT-RUN** / 4,23 ms |

### 4. §7 tamamlayıcı iş yükleri (bench_workloads)

Kaynak: `build/s9/bench_workloads/runs/<label>/bench_workloads_vdb.csv` (koşu
başına tek tur; HEAD `471bc06`; toplam süre µs, ops parantezde). Tüm boyutlarda
`WORKLOAD_OK=1` (doğruluk: JOIN+GROUP BY 10 satır/`SUM=n(n-1)/2`, IN/NOT IN
sayıları, erken cursor 50 satır).

| Faz | 5k A | 5k B | 100k A | 100k B | 1M A | 1M B |
|---|---:|---:|---:|---:|---:|---:|
| `sec_idx_insert` (200) | 275,5 ms | 53,9 ms | 307,2 ms | 86,1 ms | 370,9 ms | 156,5 ms |
| `sec_idx_update` (200) | 313,6 ms | 76,6 ms | 349,5 ms | 127,7 ms | 413,4 ms | 124,2 ms |
| `sec_idx_lookup_after_update` (200) | 3,49 ms | 3,47 ms | 3,85 ms | 4,12 ms | 4,33 ms | 4,19 ms |
| `sec_idx_delete` (200) | 260,2 ms | 55,3 ms | 308,4 ms | 74,3 ms | 284,4 ms | 68,3 ms |
| `join_group_by` (3) | 30,8 ms | 31,5 ms | 737,2 ms | 747,5 ms | 7,96 s | 8,25 s |
| `in_subquery` (5) | 79,8 ms | 78,9 ms | 2,49 s | 2,54 s | 18,33 s | 18,82 s |
| `not_in_subquery` (5) | 79,2 ms | 88,5 ms | 2,29 s | 2,39 s | 20,17 s | 20,66 s |
| `correlated_subquery` (1) | 2,83 s | 2,84 s | **SKIPPED** | **SKIPPED** | **SKIPPED** | **SKIPPED** |
| `early_cursor_stop` (20) | 3,93 ms | 3,35 ms | 4,78 ms | 5,42 ms | 5,14 ms | 4,13 ms |

- A↔B aynı sonuç: bu fazlar fsync'e duyarlı değil (CPU/plan maliyeti); secondary
  index yazmaları A'da B'ye göre ~2,5–5x yavaş (fsync).
- `correlated_subquery` 5k'da 2,83 s, 100k'da **1745 s** (~616x süperlinear);
  100k üstünde `SKIPPED` olarak dürüstçe işaretlendi, PASS sayılmadı.

### 5. §8 kalemleri: bu turda yeni ölçüm YOK

Aşağıdakiler bu turda yeniden ölçülmedi; yukarıdaki tarihsel bölümlerdeki
değerler geçerliliğini korur ama bu turda doğrulanmamıştır:

- `TVTableDb.Destroy` bileşen ayrıştırması (~21–33 ms: `FMemIdx.Free` ~12–15 ms +
  `FreeIdxSkips` ~7–8 ms) ve arena/toplu serbest bırakma tasarımı — uygulanmadı.
  Yeni `close` ölçümü (1M: 319 ms A / 332 ms B) kapanış maliyetinin SQLite'a göre
  ~88x olduğunu gösteriyor; bileşen ayrıştırması bu turda yapılmadı.
- Toplu UPDATE skiplist maliyeti; agresif toplu yeniden kurma geri getirilmedi.
- `range_scan` kök nedeni: aynı DB/exe/sorgu ile 20 tekrarda ~600–630 ms üretildi
  (1000 satırlık `id BETWEEN` sorgusu); SQLite ~1 ms. Kök neden izole edilmedi
  (açık). Eski `bench_fix2` 34 ms ölçümü tekrarlanmadı.
- JOIN 2M / sağ kardinalite plan testi; hash join bellek sınırı/fallback — yeni
  ölçüm yapılmadı. 1M JOIN+GROUP BY ~8 s (workloads), 1M JOIN 2,32–2,36 s (bench_new).
- JOIN/aggregate iptal: `pg_cancel` 31 PASS, `merge_hash`/`join_stream_agg`/
  `stream_spill`/`sql_memory` süitte PASS (tarihsel `TickAbort` düzeltmesi).
- DurableOnFlush=0 checkpoint öncesi çökme: tanım gereği son commit'ler
  kaybolabilir (bozulma değil); `write_path` W1 PASS (fsync yok).

### 6. Dürüst sonuç

- Bu tur bir "hızlandırma" turu değil, ölçüm/kanıt turuydu; hiçbir kalem
  "optimize edildi" diye işaretlenmedi. Kapatılan tek performans kalemi
  `perf_baseline` ölçüm kusurudur (eşik değişmedi).
- VDB, SQLite'a göre `schema`/`group_by` dışında yazma, tarama, silme, kurtarma ve
  `range_scan`'de belirgin şekilde yavaştır (1M: `range_scan` ~609x, `delete`
  ~1174x, `close` ~88x, `recovery_open` ~67x, `join` ~38x); `index_lookup` ve
  `early_cursor_stop`'ta SQLite'tan hızlıdır. Bu farklar açık risklerdir.
