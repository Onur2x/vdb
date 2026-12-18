> **Reviewed HEAD:** `087fe5e6cfe87560949a7db6a4b9e721d08fc40c` (2026-12-18)
> **Güncel tam süit (tur 3, kaynak `87dd77d`; motor kodu sonrasında değişmedi — yalnız bağımsız `bench_10m` testi eklendi, 112 kapı listesi sabit):** 112 kapı → Windows FPC 3.2.4 i386 `111 PASS / 1 SKIP / 0 FAIL` (`build/s9/gates_full30.log`), Windows FPC 3.2.2 i386 `111 PASS / 1 SKIP / 0 FAIL` (`build/s9/gates_win322d.log`), Win64 FPC 3.2.2 `x86_64-win64` `111 PASS / 1 SKIP / 0 FAIL` (`build/s9/gates_win64d.log`), WSL FPC 3.2.2 `linux-x86_64` `108 PASS / 4 SKIP / 0 FAIL` (`build/s9/gates_wsl6.log`); 4341 PASS / 0 FAIL / 11 SKIP alt kontrol; tek SKIP nedeni `pg_client_matrix` (gerçek PostgreSQL istemcisi yok); WSL SKIP'leri `pg_client_matrix`, `interop_external` (pyarrow yok), `fixtures_openssl`, `selftest_openssl` (OpenSSL DLL yolu verilmedi). Makine okunur: `docs/finalization/gate_summary.csv` (112 satır) + `notrun_register.csv` (9 satır).
> **10M odaklı 64-bit test seti (`087fe5e`, `tests/bench_10m/bench_10m.lpr`):** Win64 FPC 3.2.2 `ppcx64` `x86_64-win64`, `B10M_10000000_r4` (C: çalışma dizini, `DurableOnFlush=0`, varsayılan 64 MB WAL): 310 s, **13 PASS / 0 FAIL**, RC=0; 10M toplu INSERT 67,68 s, ikincil indeks 30,00 s, bileşik indeks 32,27 s, nokta p50 58 µs, range p50 47,5 ms (1 uç tarama 8,755 s), COUNT(*) 3,35 s, GROUP BY 4,55 s, aggregate JOIN 25,37 s, UPDATE 1.000 satır 7,95 s, DELETE 100 satır 12,51 s, yedek 515.141.632 bayt/3,09 s, restore 7,60 s, recovery_open 7,82 s; RSS 4.812.259.328, tepe 6.469.918.720. `B10M_10000000_r1` (D: disk doldu, WAL yazma hatası) ve `r2` (RC=127 path) kanıtı korunur; `r3` sıralanmamış yüzdelik nedeniyle `r4` ile değiştirildi (tarihsel). **10M tam 42 fazlı SQLite karşılaştırmalı benchmark NOT-RUN.**
> **Aggregate JOIN 2M tavanı düzeltmesi (`87dd77d`):** `VDbExecutor.pas` `TryJoinAgg`/`EmitMatch` 2M eşleşme tavanı yalnız non-aggregate yolda kalır (aggregate satır materyalize etmez); sayaçlar Int64. Kırmızı `build/s9/lim_red_join` 28 PASS/3 FAIL (`L9a/L9c/L9e` `ecLimit JOIN sonucu cok buyuk`), yeşil `build/s9/lim_green` 31 PASS/0 FAIL (`L9a/L9c=2000100`, `L9b/L9d=ecLimit`, `L9e=0`).
> **Win64 büyük veri (`87dd77d` + `bench_scale` `VDB_BENCH_WAL_MAX_BYTES`):** FPC 3.2.2 `ppcx64` `x86_64-win64`; `B64_2000000_wal1g_r2` (63 s) ve `B64_5000000_wal1g_r2` (170 s), profil B (`DurableOnFlush=0` ↔ SQLite `synchronous=NORMAL`), `VDB_BENCH_WAL_MAX_BYTES=1 GiB` açıkça ayarlı: 42 faz, 11 PASS/0 FAIL, 13/13 doğruluk kontrolü iki motorda eşit, S7 4.999.500, S8 50/0, S8b doğru, S9 toplam=81.400 yanlış=0. 5M: RSS 2.514.391.040, tepe 4.245.078.016. Varsayılan 64 MB WAL tavanı tek büyük UPDATE'te yetmedi (`B64_2000000_r1`/`B64_5000000_r1` 14 fazda `WAL boyu siniri asildi` NOT-RUN kanıtı korunur).
> **32/64-bit denetimi tur 2 (`0b7aed3`):** Önceki kanıt korunur (WAL tampon sert tavanı, `InstallPage` `VDB_MAX_PAGES`, `NextLSN` sarma, `VDbIdxFile` 2 GB, `VDbUndo` Int64, Arrow/Events/Replication/ChangeLog sınırları; WSL Valgrind 11 hedef `build/s9/valgrind4/` 0 hata, 0 definitely lost).
> **SKILL23 turları ek kanıtlar:** 15 dk soak `build/s9/soak900g` (HEAD `3834f5a`) 12 PASS/0 FAIL; 1 saat soak `build/s9/soak3600a` (HEAD `471bc06`) 12 PASS/0 FAIL; WSL Valgrind Memcheck 11 hedef `build/s9/valgrind4/` 0 hata, 0 definitely lost; heaptrc 12 hedef (`build/s9/heaptrc/`); benchmark/SQLite A/B `bench_new`, `bench_extra_out`, `bench_workloads` (HEAD `471bc06`); 6h/24h soak, 10M tam benchmark, gerçek PostgreSQL, ARM/macOS/BSD, 32-bit Linux/big-endian NOT-RUN (`notrun_register.csv`).
> **STALE:** Bu belgenin aşağıdaki eski tarihli/SHA'lı bölümleri tarihsel kayıttır; güncel durum bu blokta ve sona eklenen SKILL23 bölümlerindendir.

# Platform Doğrulama Raporu — VDB V3

**Tarih:** 2026-12-13
**Commit:** `daa990a34168410d379599a9b272ac349e332644` (= origin/main)
**Sürüm:** dosya formatı v5 (`VDB_FILE_MAGIC=$33424456`), API 1.2 (`$00010200`), extension 1.0, SHM 1
**Program:** `VDB_V3_FINAL_SKILL.md` §15 — 12 zorunlu belgeden 10. sıradaki rapor

---

## 1. Zorunlu alanlar (§15)

| Alan | Değer |
|---|---|
| Commit | `daa990a34168410d379599a9b272ac349e332644` |
| İşletim sistemi | Windows 11 Home Single Language 10.0.26300 (build 26300); WSL2 Linux (x86_64) |
| CPU | AMD Ryzen 7 7730U — 8 çekirdek / 16 mantıksal |
| RAM | 15,34 GB |
| Disk | WD PC SN740 NVMe SSD; D: 228,59 GB (197,49 GB boş) |
| Derleyiciler | Windows FPC **3.2.4** i386-win32, Windows FPC **3.2.2** i386-win32, WSL FPC **3.2.2** linux-x86_64 |
| Derleme seçenekleri | `-MObjFPC -Scghi -O1 -g -l -vewnhibq` (üç derleyicide aynı) |
| Test komutu | `tests/run_gates.sh` (95 tanımlı kapı: 91 PASS, 4 SKIP) + `build/s9/edm_324.sh`, `edm_322.sh`, `edm_wsl.sh` (üç derleyici) |
| Koşu penceresi (kapı süiti) | 2026-12-12 22:36:53 → 23:01:32 (24 dk 39 sn) |
| Koşu penceresi (üç derleyici) | 2026-12-13 04:1x — 04:20 (üçü de tamam) |
| Log dizini | `build/gates_full7/`, `build/s9/edm324/`, `build/s9/edm322/`, `build/s9/edm_wsl/` |

---

## 2. EN ÖNEMLİ SINIR: kapı süiti yalnız TEK derleyicide koştu

`build/` altında yalnız `gates_full4`, `gates_full5`, `gates_full6`, `gates_full7`
vardır ve hepsi **Windows FPC 3.2.4 i386-win32** ile üretilmiştir.

Yani:

| Doğrulama | Windows 3.2.4 i386 | Windows 3.2.2 i386 | WSL 3.2.2 linux-x86_64 |
|---|---|---|---|
| 95 kapılı süit | **KOŞTU** (91 PASS / 4 SKIP) | **NOT-RUN** | **NOT-RUN** |
| Üç temsili program (edm/ejc/s15) | **KOŞTU** (737 PASS) | **KOŞTU** (737 PASS) | **KOŞTU** (737 PASS) |

**Bu raporda "üç derleyicide 95 kapı geçti" DENMEZ.** Denen şey: üç derleyicide
**aynı üç program** derlenip koştu ve üçünde de aynı PASS sayıları alındı.
Bu, "taşınabilirlik için güçlü bir sinyal"dir ama "tam kapsam" değildir.

---

## 3. Üç derleyici doğrulaması (bu turda, HEAD'de, taze)

Aynı üç program, aynı bayraklar, üç derleyici. Sonuçlar birebir aynı:

| Program | Ne test ediyor | Windows 3.2.4 | Windows 3.2.2 | WSL 3.2.2 |
|---|---|---:|---:|---:|
| `tests/events_delivery_migration/edm.lpr` | Olay teslimi + şema göçü | **238 / 0** | **238 / 0** | **238 / 0** |
| `tests/events_jobs_concurrency/ejc.lpr` | Olay/iş eşzamanlılığı | **154 / 0** | **154 / 0** | **154 / 0** |
| `tests/skill15_evidence/skill15_evidence.lpr` | Yetenek kanıt matrisi | **345 / 0** | **345 / 0** | **345 / 0** |
| **Toplam** | | **737 / 0** | **737 / 0** | **737 / 0** |

Her satırda `BUILD_RC=0` ve `RUN_RC=0`. Loglar:
`build/s9/edm324/<name>.build.log` + `.run.log`,
`build/s9/edm322/...`, `build/s9/edm_wsl/...`.

**Yorum:** 32-bit Windows ile 64-bit Linux arasında (işaretli tamsayı boyu, hizalama,
dosya yolu ayracı, `MOVEFILE` benzeri Windows sabitleri) fark çıkabilecek üç program
grubunda **fark çıkmadı**. Bu iyi bir sinyaldir; ancak bu üç program 95 kapının
tamamını temsil etmez.

---

## 4. Format / birlikte çalışabilirlik kapıları (Windows 3.2.4)

| Kapı | PASS | Ne doğruluyor | Log |
|---|---:|---|---|
| `portability` | 29 | Platformdan bağımsız davranış (yol, satır sonu, sayı biçimi) | `build/gates_full7/portability.run.log` |
| `single_file` | 35 | Tek dosya veritabanı bütünlüğü | `build/gates_full7/single_file.run.log` |
| `interop_format` | 27 | Dosya formatının farklı araçlarla okunması | `build/gates_full7/interop_format.run.log` |
| `interop_external` | 36 | Harici araçlarla karşılıklı çalışma | `build/gates_full7/interop_external.run.log` |
| `format_compat` | 28 | v3/v4 okunur, v2/v6+ reddedilir | `build/gates_full7/format_compat.run.log` |
| `region_stream` | 13 | Bölge akışı | `build/gates_full7/region_stream.run.log` |
| `prefetch_integrity` | 17 | Ön okuma bütünlüğü | `build/gates_full7/prefetch_integrity.run.log` |
| `install_page_count` | 7 | Kurulumda sayfa sayısı | `build/gates_full7/install_page_count.run.log` |
| `genref_init` | 2 | Nesil referansı başlangıcı | `build/gates_full7/genref_init.run.log` |
| `meta_adopt` | 12 | Meta benimseme | `build/gates_full7/meta_adopt.run.log` |
| `page_integrity` | 14 | Sayfa CRC/bütünlük | `build/gates_full7/page_integrity.run.log` |
| **Toplam** | **220** | | |

**Format uyumluluğu açıkça doğrulandı:** güncel biçim **v5**; **v3 ve v4 okunur**;
**v2 ve v6+ reddedilir** (sessiz yanlış okuma yok). `format_compat` 28 PASS bunu kapsar.

---

## 5. Kaynak/dayanıklılık kapıları (Windows 3.2.4)

| Kapı | PASS | Ne doğruluyor | Log |
|---|---:|---|---|
| `server_failure` | 30 | Sunucu hata yolları | `build/gates_full7/server_failure.run.log` |
| `disk_full` | 19 | Disk dolduğunda davranış | `build/gates_full7/disk_full.run.log` |
| `oom` | 9 | Bellek tükendiğinde davranış | `build/gates_full7/oom.run.log` |
| `cache_metrics` | 21 | Önbellek ölçümleri | `build/gates_full7/cache_metrics.run.log` |
| `btree_scale` | 15 | B+Tree ölçek davranışı | `build/gates_full7/btree_scale.run.log` |
| `wal_limit` | 19 | WAL boyut sınırı | `build/gates_full7/wal_limit.run.log` |
| `perf_baseline` | 16 | Performans taban çizgisi | `build/gates_full7/perf_baseline.run.log` |
| **Toplam** | **129** | | |

`oom` kapısının 9 PASS olması, 32-bit süreçte bellek tükenmesinin **kontrollü hata**
ürettiğini gösterir. Buna karşın §4 benchmark'ta `subquery` fazı 100k satırda
`Out of memory` ile düştü (bkz. `OPEN_ISSUES.md` P1-B): hata kontrollü, ama **sorgu
tamamlanmıyor**. İkisi çelişmiyor — kapı "çökmeden hata ver" diyor, benchmark
"bu sorgu bu boyutta çalışmıyor" diyor.

---

## 6. Benchmark araçlarının platformda çalışması

| Kapı | PASS | Log |
|---|---:|---|
| `bench_report` | 35 | `build/gates_full7/bench_report.run.log` |
| `bench_scale` | 19 | `build/gates_full7/bench_scale.run.log` |
| `bench_sqlite` | 24 | `build/gates_full7/bench_sqlite.run.log` |

Ayrıca `tests/bench_scale` 1M satıra kadar üç ölçekte koştu
(bkz. `SQLITE_BENCHMARK_REPORT.md`), yani 32-bit adres alanı 1M satırda yeterli oldu
(RSS 420 MB, tepe 706 MB). 10M'de yeterli olmayacağı gerekçelendirildi (§9.1 orada).

---

## 7. Doğrulanmayanlar (dürüst liste)

| Konu | Durum | Neden |
|---|---|---|
| 95 kapılı süit — Windows FPC 3.2.2 | **NOT-RUN** | Yalnız 3.2.4 logları mevcut |
| 95 kapılı süit — WSL FPC 3.2.2 linux-x86_64 | **NOT-RUN** | Yalnız 3 temsili program koşuldu |
| 64-bit derleme (x86_64-win64) | **NOT-RUN** | Bu turda derlenmedi |
| ARM / macOS / BSD | **NOT-RUN** | Ortam yok |
| 32-bit Linux | **NOT-RUN** | Ortam yok |
| Büyük-endian platform | **NOT-RUN** | Ortam yok |
| TLS (OpenSSL) | **DOĞRULANMADI** | `libcrypto` yüklenemedi — bkz. `SECURITY_REPORT.md` §2 |
| Windows dışı dosya kilidi semantiği | Kısmi | WSL'de yalnız 3 program; kilit davranışı test edilmedi |

---

## 8. Değerlendirme

- **Güçlü:** üç derleyicide aynı üç program **birebir aynı** sonucu verdi (737/0 × 3);
  format uyumluluğu (v3/v4 okunur, v2/v6+ reddedilir) 28 PASS ile doğrulandı;
  harici araçlarla karşılıklı çalışma 27+36 PASS.
- **Zayıf:** asıl güvenlik ağı olan 95 kapılı süit **yalnız bir derleyicide** koştu.
  "Üç derleyicide tam kapsam" iddiası bu kanıtla **kurulamaz**.
- **Öneri (AŞAMA 12 / sonraki iş):** `tests/run_gates.sh`'i Windows 3.2.2 ve WSL 3.2.2
  üzerinde de koşturmak. Bu, en yüksek getirili doğrulama boşluğudur; maliyeti ~25 dk × 2.

---

## 9. Makine-okunur özet

```csv
gate,pass,fail,skip,notrun,log
portability,29,0,0,0,build/gates_full7/portability.run.log
single_file,35,0,0,0,build/gates_full7/single_file.run.log
interop_format,27,0,0,0,build/gates_full7/interop_format.run.log
interop_external,36,0,0,0,build/gates_full7/interop_external.run.log
format_compat,28,0,0,0,build/gates_full7/format_compat.run.log
region_stream,13,0,0,0,build/gates_full7/region_stream.run.log
prefetch_integrity,17,0,0,0,build/gates_full7/prefetch_integrity.run.log
install_page_count,7,0,0,0,build/gates_full7/install_page_count.run.log
genref_init,2,0,0,0,build/gates_full7/genref_init.run.log
meta_adopt,12,0,0,0,build/gates_full7/meta_adopt.run.log
page_integrity,14,0,0,0,build/gates_full7/page_integrity.run.log
server_failure,30,0,0,0,build/gates_full7/server_failure.run.log
disk_full,19,0,0,0,build/gates_full7/disk_full.run.log
oom,9,0,0,0,build/gates_full7/oom.run.log
cache_metrics,21,0,0,0,build/gates_full7/cache_metrics.run.log
btree_scale,15,0,0,0,build/gates_full7/btree_scale.run.log
wal_limit,19,0,0,0,build/gates_full7/wal_limit.run.log
perf_baseline,16,0,0,0,build/gates_full7/perf_baseline.run.log
bench_report,35,0,0,0,build/gates_full7/bench_report.run.log
bench_scale,19,0,0,0,build/gates_full7/bench_scale.run.log
bench_sqlite,24,0,0,0,build/gates_full7/bench_sqlite.run.log
```

---

## SKILL23 §5 — Platform ve 32/64-bit Sertleştirme Turu (2026-12-17, HEAD `471bc068d3dff42ec4700bb74bd884c05956150b`)

> Bu bölüm güncel turun sonucudur. Yukarıdaki 95 kapılı tek-derleyici bölümleri
> tarihsel kayıttır ve bu turda yeniden ölçülmemiştir.

### 5.1 Dört platformda tam 112 kapılı süit (sırayla, birbirinden bağımsız)

Her süit `tests/run_gates.sh` üzerinden 112 kapının tamamını derleyip koşturdu.
Windows ve WSL süitleri aynı anda KOŞTURULMADI (`tests/crypto_fixtures/lib`
dizinini paylaşırlar). Loglar `build/s9/` altındadır (commit dışı).

| Platform | Derleyici | Log | 112 kapı sonucu | Kontroller |
|---|---|---|---|---|
| Windows 11 (10.0.26300) | FPC 3.2.4 `i386-win32` | `build/s9/gates_full27.log` | **111 PASS, 1 SKIP, 0 FAIL** | 4318 PASS, 0 FAIL, 11 SKIP |
| Windows 11 | FPC 3.2.2 `i386-win32` | `build/s9/gates_win322.log` | **111 PASS, 1 SKIP, 0 FAIL** | — |
| Windows 11 | FPC 3.2.2 `ppcx64` (`x86_64-win64`, Git x64 OpenSSL DLL) | `build/s9/gates_win64.log` | **111 PASS, 1 SKIP, 0 FAIL** | — |
| WSL Ubuntu 22.04 `x86_64` | FPC 3.2.2 `linux-x86_64` | `build/s9/gates_wsl3.log` | **108 PASS, 4 SKIP, 0 FAIL** | — |

Tek SKIP (Windows/Win64): `pg_client_matrix` — gerçek PostgreSQL istemcisi
(`psql`/`libpq`) yok. WSL'de ek olarak `interop_external` (python3 var, `pyarrow`
yok), `fixtures_openssl` ve `selftest_openssl` (`VDB_CRYPTO_DLL` yok) SKIP.
SKIP'ler PASS sayılmadı. Her süit sonunda `SONUC: PASS` ve `FULL_SUITE_RC=0`.

Aynı HEAD'de `gate_summary.csv` Windows 3.2.4 logundan yeniden üretildi:
112 satır → 111 PASS, 1 SKIP, 0 FAIL (`checks_pass=4318`, `checks_fail=0`,
`checks_skip=11`, `notrun=0`). Süit kapı sayısı ile CSV satır sayısı eşittir (112).

### 5.2 32/64-bit fark denetimi (`build/s9/audit_32_64.md`)

Salt okuma kod taraması (explore alt-agent). Bulgular:

- **Disk/WAL/indeks kayıtları 32/64 uyumlu:** tümü `packed` sabit genişlikte
  (LongWord/QWord/Int64/Word/Byte), pointer veya `Integer` alanı yok, disk
  formatında platform dalı yok. `CPU64`/`CPU32` dalları yalnız `VDbCore.pas:3031`
  (Overlapped), `VDbMetricsHttp.pas:213` (timeval), `VDbCryptoOpenSSL.pas:112`
  (DLL adı); format dalı yok. İki magic: VODB `$42444F56` v4, VDB3 `$33424456` v5.
- **Latent (açık) taşma şüphelileri — kaynak düzeltmesi YAPILMADI:**
  1. `VDbPageWal.pas:1032/1040/1041/1247` `AppendBuffer`/`Commit` içinde
     `off/total/ncap: Integer` — tek işlemde ~521k+ kirli sayfa (>2 GB, x86_64)
     32-bit taşma; `VDB_MAX_TXN_PAGES=1048576`.
  2. `VDbUndo.pas:322/336` `Pointer(PtrUInt(pos))` — i386'da 4 GB üstü offset kırpma.
  3. `VDbPageStore.pas:6262-6268` `NextLSN` LongWord `$FFFFFFFF→1` sarma
     (`TVDbWalHead.LSN` QWord).
  4. `VDB_MAX_PAGES=$00FFFFFF` (16.777.215 × 4096 ≈ **64 GiB**); yorumdaki
     "16 TiB" ve `VDB_MAX_DB_BYTES=1 TiB` ile çelişki. `limits` kapısı tavanı
     doğrulamıyor; `InstallPage` (`VDbPageStore.pas:6108-6122`) tavan kontrolü
     yapmıyor.
  5. `VDbIdxFile.pas:269/279-281/390` LongWord çarpım / Int64→ReadBuffer 32-bit sayım.
  6. `VDbArrow.pas:1401-1403`, `VDbEvents.pas:1508-1509`, `VDbReplication.pas:1279-1280/1300`
     `fs.Size` → `SetLength`/`ReadBuffer`; `VDbChangeLog.pas:2200/2554/2600`
     `Integer(S.Size)`; `VDbBTree.pas:803-808` `SetLength(Arr,FCount)`; satır
     sayaçları `Integer` (`VDbBackendV3.pas:2511/3843`, `VDbTable.pas:1108`).
- **Mevcut çapraz testler:** `portability` (Windows i386 ↔ Linux x86_64 dosya
  aktarımı; Win64'te de PASS), `interop_format`/`interop_external`,
  `btree_scale`/`btree_disk`, `format_compat`, `install_page_count`, `limits`,
  `wal_limit`.
- **32-bit maksimum veri boyutu (belge):** motor tavanı ≈ 64 GiB sayfa alanı;
  32-bit süreç adres alanı ve RSS nedeniyle pratik sınır bunun altındadır.
  `bench_scale` 1M satırda 397 MB RSS / 678 MB tepe RSS ile tamamlandı.
  CI'da 10M `CREATE INDEX` i386'da `EOutOfMemory` kaydı vardır. 10M benchmark
  32-bit adres alanı nedeniyle **NOT-RUN** (SKILL23 §7).

### 5.3 Büyük veri kademeleri

| Boyut | Durum | Kanıt |
|---|---|---|
| 5k / 100k | PASS (5+5 tekrar A/B) | `build/s9/bench_new/` |
| 1M | PASS (3+3 tekrar A/B; tüm 11 kontrol PASS) | `build/s9/bench_new/runs/*_1M_r*` |
| 2M | **NOT-RUN** (bu turda koşulmadı) | — |
| 5M | **NOT-RUN** (bu turda koşulmadı) | — |
| 10M | **NOT-RUN** (32-bit adres alanı; 64-bit'te ayrı ortam gerekir) | — |

32-bit süreçte 1M satır doğrulandı; 2M/5M/10M ölçülmedi, dolayısıyla bu
boyutlar için performans veya stabilite iddiası YOKTUR.

### 5.4 Yeni regresyon testi ve gerçek hata

`tests/wal_open_race/wal_open_race.lpr` (commit `471bc06`): ana oturum kapanınca
boş `.wal` silinir; hemen ardından 12 thread × 150 tur eşzamanlı
`VdbOpenWithBusyTimeout(..., 5000, False)` açılışı yapar. Eski kodda nadiren
`WAL dosyasi cok kucuk (0 bayt)` hatası görülüyordu (bench_scale 1M S8'de
8 koşudan 1'inde 25 başarılı / 0 ret olmuştu). Düzeltme sonrası
`build/s9/wal_open_race/run.log`: WOR0 PASS, WOR1 PASS (`tur=150/150 tamam=150
walCokKucuk=0 diger=0`), WOR2 PASS → **3 PASS, 0 FAIL**.

---

## SKILL23 §5 (tur 2) — 32/64-bit Denetimi Düzeltmeleri ve Yeni HEAD Doğrulaması (2026-12-17, HEAD `0b7aed3ff10b125e32a83d2d156274c5684de707`)

> Yukarıdaki §5 bölümü (`471bc06`/`9b731aa` turları) tarihsel kayıttır. Bu bölüm,
> 32/64-bit denetiminin açık bıraktığı 7 latent taşma şüphesinin kırmızı/yeşil
> test ile kapatıldığı turun kanıtıdır (`build/s9/audit_32_64_round2.md`).

### Kapatılan şüpheler ve kanıt

| # | Şüphe | Düzeltme | Kırmızı (eski kod) | Yeşil (yeni kod) |
|---|---|---|---|---|
| 1 | `VDbPageWal` `off/total/ncap: Integer` taşması (~521k çerçeve) | `VDB_WAL_BUF_MAX = 256 MB` sert tavan, `off/ncap/need/total` Int64, `FillChar` PtrUInt çarpımı; aşımda commit'e tek bayt yazılmadan `ecLimit` | `build/s9/wl_red`: 20 PASS, 5 FAIL (WL10 tavansız commit, 455 satır) | `build/s9/wl_green`: 25 PASS, 0 FAIL (WL10 `WAL tampon siniri asildi (201704 bayt > 200000 bayt)`) |
| 2 | `VDbUndo` `Pointer(PtrUInt(pos))` 4 GB kırpma (i386) | `positions: array of Int64` | — (4 GB sentetik log pratik değil; yapısal düzeltme) | mevcut undo/rollback kapıları PASS |
| 3 | `VDbIdxFile` `Count*16` / `tagCount*12` taşması | Yüklemede Int64 2 GB kontrolleri (`sinir` mesajlı ret), SaveEx çarpım kontrolü, okuma/yazma Integer cast güvenli | `build/s9/lim_red`: 21 PASS, 4 FAIL (L7 LSN 1'e sardı; L8 `idx kayit bolumu cok kisa (-6442450944 bayt, 0 kayit)`) | `build/s9/lim_green`: 25 PASS, 0 FAIL |
| 4 | `VDB_MAX_PAGES` tavanı `InstallPage`'de yok | `if PageNo >= VDB_MAX_PAGES then raise EVDbException.CreateFmt(ecLimit, ...)` | `build/s9/ipc_red`: C2/C3 FAIL, PageCount=16777216 | `build/s9/ipc_green`: 11 PASS, 0 FAIL (C3 PageCount=1 korundu, C4 temiz kapanış) |
| 5 | `NextLSN` `$FFFFFFFF→1` sarma | Sarma yerine kontrollü `ecLimit` (`LSN siniri asildi (4294967295); yeni islem baslatilamaz`) | `lim_red` L7 FAIL | `lim_green` L7 PASS |
| 6 | `VDB_MAX_PAGES` yorum/sabit çelişkisi | Yorum: uygulanan tavan `$00FFFFFF` = 16 777 215 sayfa (~64 GiB); `VDB_MAX_DB_BYTES` 1 TiB üst tavan | — | `lim_green` L5 tutarlılık PASS (`Int64(VDB_MAX_PAGES)*4096 = 64 GiB - 4096`) |
| 7 | Arrow/Events/Replication/ChangeLog `fs.Size` → 32-bit kırpma | `fs.Size > High(Integer)` kontrollü hata; ChangeLog 256 MB kontrolü Int64 `S.Size` üzerinden cast öncesi (3 yer) | — (dev dosya gerekir; kod düzeltmesi) | tüm süitler PASS |

### Yeni HEAD'de 4 platform 112 kapılı süit (sırayla koşuldu)

| Platform | Derleyici | Log | 112 kapı | Kontroller |
|---|---|---|---|---|
| Windows 11 | FPC 3.2.4 `i386-win32` | `build/s9/gates_full29.log` | **111 PASS, 1 SKIP, 0 FAIL** | 4335 PASS, 0 FAIL, 11 SKIP |
| Windows 11 | FPC 3.2.2 `i386-win32` | `build/s9/gates_win322c.log` | **111 PASS, 1 SKIP, 0 FAIL** | — |
| Windows 11 | FPC 3.2.2 `ppcx64` `x86_64-win64` | `build/s9/gates_win64c.log` | **111 PASS, 1 SKIP, 0 FAIL** | — |
| WSL Ubuntu 22.04 `x86_64` | FPC 3.2.2 `linux-x86_64` | `build/s9/gates_wsl5.log` | **108 PASS, 4 SKIP, 0 FAIL** | — |

SKIP'ler önceki turla aynıdır (`pg_client_matrix`; WSL'de ek `interop_external`,
`fixtures_openssl`, `selftest_openssl`). Hiçbiri PASS sayılmadı.

### Bellek denetimi

`build/s9/wsl_valgrind3.sh` ile yeni HEAD'de 11 hedef Valgrind Memcheck:
tümü `rc=0`, `ERROR SUMMARY: 0 errors from 0 contexts`, `definitely lost: 0 bytes
in 0 blocks` (`build/s9/valgrind3/`).

### Karar

Karar değişmedi: **KOŞULLU KULLANIMA HAZIR**. 32/64 latent şüpheliler kapandı;
ancak 2M/5M/10M büyük veri, 6h/24h soak, gerçek PostgreSQL canlı karşılaştırması
ve performans açıkları hâlâ açıktır.

## SKILL23 §5/§7 (tur 3) — Win64'te 2M/5M Büyük Veri ve Aggregate JOIN Düzeltmesi (2026-12-18)

> Yukarıdaki bölümler tarihsel kayıttır. Bu bölüm 5f2ce07 sonrası çalışma ağacının
> kaynak düzeltmesiyle (JOIN aggregate 2M sınırı) koşulan yeni turun kanıtıdır.

### 1. Ölçülen kusur: aggregate JOIN 2M satır tavanına yanlış takılıyordu

`bench_scale` Win64 2M/5M ilk koşusunda `SELECT COUNT(*) FROM bench b JOIN dim d
ON b.grp=d.id WHERE d.id < 50` sorgusu `ecLimit: JOIN sonucu cok buyuk (2M sinir)`
hatasıyla NOT-RUN oldu. Kök neden: `VDbExecutor.pas` `TryJoinAgg` (`matchCnt`,
~13022) ve akışlı/hash join `EmitMatch` (`C^.MatchCnt`, ~13320) 2M eşleşme tavanını
**aggregate modunda da** uyguluyordu; oysa aggregate satır materyalize etmez
(`AggAdd` yalnız sayaç/toplam günceller). Non-aggregate JOIN tavanı gerçekten
materyalize eden yol olduğu için korunmuştur.

**Düzeltme (`VDbExecutor.pas`):**
- `TryJoinAgg`: `matchCnt: Int64`; tavan `if (not IsAgg) and (matchCnt >= 2000000)`.
- `EmitMatch`: tavan `if (not C^.AggMode) and (C^.MatchCnt >= 2000000)`; `TStreamJoinCtx.MatchCnt: Int64`.

**Kırmızı/yeşil (`tests/limits/limits_gate.lpr` L9):** 100×20001 satır aynı anahtar
(2.000.100 eşleşme):
- Kırmızı (eski `VDbExecutor`): 28 PASS, 3 FAIL (`L9a/L9c/L9e` `ecLimit JOIN sonucu cok buyuk`,
  L9b/L9d non-agg tavan PASS) → RC=1.
- Yeşil: 31 PASS, 0 FAIL → RC=0 (`L9a/L9c=2000100`, `L9b/L9d=ecLimit`, `L9e=0`).

### 2. Win64 2M/5M benchmark (FPC 3.2.2 `ppcx64` x86_64-win64)

- Exe: `build/s9/bench64/bench_scale.exe`; `EXE_SHA256=e88485974a16cf50e466923fc7ef6644d7b603ed25fb9c021dfc925a00bbb317`,
  `SOURCE_SHA256=6f62e3f895b6309566a68dcde6c8dcca8c3a929bf07b69d1a611d545a660749f`
  (HEAD 5f2ce07 + JOIN aggregate düzeltmesi + `VDB_BENCH_WAL_MAX_BYTES` desteği).
- Profil: B (`DurableOnFlush=0` ↔ SQLite `synchronous=NORMAL`); `VDB_BENCH_WAL_MAX_BYTES=1073741824`
  (1 GiB) açıkça verildi, `.out` dosyasında `WAL_MAX_BYTES=vdb:1073741824` yazılıdır.
- `B64_2000000_wal1g_r2`: 63 s, RC=0, 11 PASS / 0 FAIL, 42 faz satırı, 13/13 doğruluk
  kontrolü iki motorda eşit, S7=1.999.500, S8 50 başarılı/0 ret, S8b doğru, S9 toplam=81.400
  yanlış=0. RSS 1.008.988.160 (başlangıç? son) / tepe 1.693.978.624.
- `B64_5000000_wal1g_r2`: 170 s, RC=0, 11 PASS / 0 FAIL, 42 faz satırı; RSS 2.514.391.040,
  tepe 4.245.078.016; S7=4.999.500, S8 50/0, S8b doğru.
- Ölçülen VDB/SQLite oranları (5M, profil B): bulk_insert 29,48 s / 3,56 s (8,29x);
  index_secondary 14,43 s / 1,54 s (9,37x); index_composite 15,30 s / 1,94 s (7,90x);
  point_lookup p50 38 µs / 3 µs (12,75x); range_scan p50 28,2 ms / 47 µs (551x);
  group_by 2,14 s / 1,83 s (1,17x); join 11,12 s / 0,29 s (38,2x); order_by 5,39 s / 1,33 s (4,04x);
  distinct 2,50 s / 0,31 s (8,07x); result_stream 5,53 s / 1,58 s (3,50x);
  tx_commit 0,176 s / 0,003 s (55,6x); tx_rollback 0,011 s / 0,001 s (18,6x);
  update 28,46 s / 1,28 s (22,2x); scan 2,90 s / 0,20 s (14,7x); delete 10,09 s / 0,002 s;
  recovery_open 3,37 s / 0,031 s (109x); backup 1,03 s / 0,12 s (8,57x); restore 3,13 s / 0,13 s (24,5x).
- **Dürüst sınır — varsayılan WAL tavanı:** İlk 2M/5M koşusu varsayılan `WalMaxBytes=64 MB` ile
  tek büyük UPDATE'te (`grp=2`, satırların %10'u) `WAL boyu siniri asildi (101–257 MB > 64 MB)`
  verdi ve benchmark 14 fazda durdu; bu koşular (`B64_2000000_r1`, `B64_5000000_r1`) kanıt
  olarak korunur. 1 GiB açıkça ayarlanınca tam koşu geçti. Yani **varsayılan 64 MB WAL tavanı
  2M/5M ölçeğinde tek işlemde yetersizdir**; test/araç tavanı değiştirmedi, yalnız
  `VDB_BENCH_WAL_MAX_BYTES` ile açıkça raporladı.
- **order_by gözlemi:** 2M/5M'de `SELECT val FROM bench ORDER BY val DESC` 2.000.200 / 5.000.200
  satır döndürdü ve 2M sonuç satırı tavanına takılmadı (bu yolda tavan uygulanmıyor); bu
  davranış ayrıca ele alınmalıdır, ancak benchmark'ı engellemedi.
- **10M:** 64-bit'te henüz koşulmadı → NOT-RUN. 1M/2M/5M kademeli ölçüm tamamlandı.

### 3. Aynı turda 4 platform 112 kapı

Yeni HEAD'de (kaynak: JOIN aggregate düzeltmesi + bench_scale env) 4 platform tam süiti
sırayla koşuldu: Windows FPC 3.2.4 i386, Windows FPC 3.2.2 i386, Win64 ppcx64 3.2.2,
WSL FPC 3.2.2 linux-x86_64. Sonuçlar `reviewed_block.txt` / `gate_summary.csv` içindedir.

## SKILL23 §5 (tur 4) — 10M Odaklı 64-bit Büyük Veri Testi (`bench_10m`)

> Bu bölüm `087fe5e6cfe87560949a7db6a4b9e721d08fc40c` HEAD'inde eklenen bağımsız
> `tests/bench_10m/bench_10m.lpr` testinin kanıtıdır. 112 kapılık süite DAHİL DEĞİLDİR
> (kapı sayısı 112 sabit); ayrı standalone koşulmuştur.

### 1. Kapsam ve profil

SKILL23 §5'te 10M için istenen odaklı set: veri oluşturma (toplu INSERT), ikincil +
bileşik indeks, nokta sorgusu, aralık taraması, COUNT(*), GROUP BY, aggregate JOIN,
küçük UPDATE/DELETE, yedekleme, geri yükleme, yeniden açılış (kurtarma).
ORDER BY / DISTINCT / tam sonuç akışı gibi 10M satırı materyalize eden fazlar bu odaklı
sete bilinçli olarak DAHİL DEĞİLDİR (RAM sınırı; bunlar `bench_scale` kapısında 5k/100k/1M
ve Win64 2M/5M olarak ölçülür).

- Hedef: Win64 FPC 3.2.2 `ppcx64` `x86_64-win64`; `SOURCE_SHA256=2dd7e6bee895b4b36d28fe7cfbe51228dfa065fe5f6fd4d7928bcc695fdaee33`,
  `EXE_SHA256=01f8bd429e3c1f1936ce5df06380904c5c1f68c54c5f143a5d64e6404731738a`.
- Profil: `DurableOnFlush=0`, WAL tavanı **varsayılan** (64 MB) — küçük UPDATE/DELETE
  bu tavanın altında kaldı; `.out` `WAL_MAX_BYTES=vdb:default` yazar.
- Veri/çalışma dizini C: üzerinde (D: 0,5 GB boş; 10M çalışma dizini ~5 GB).

### 2. Sonuç: `B10M_10000000_r4` — 13 PASS, 0 FAIL, RC=0 (310 s)

| Faz | Ölçüm |
|---|---|
| schema | 1,76 ms |
| bulk_insert (10.000.000 satır, 100'lük batch) | 67,68 s |
| index_secondary `ix_bench_grp` | 30,00 s |
| index_composite `ix_bench_val_grp` | 32,27 s |
| point_lookup (100 tekrar, id=5.000.000) | toplam 16,6 ms; p50 58 µs, p95 80 µs, p99 251 µs |
| range_scan (10 tekrar, 1.000 satır aralığı) | toplam 9,19 s; p50 47,5 ms, p95/p99 8,755 s (1 tarama uç değer) |
| count_all (`COUNT(*)`) | 3,35 s |
| group_by (10 grup) | 4,55 s |
| aggregate JOIN (`bench JOIN dim`) | 25,37 s |
| update (1.000 satır, id < 1000) | 7,95 s |
| delete (100 satır, id >= 9.999.900) | 12,51 s |
| backup | 3,09 s; yedek 515.141.632 bayt (~491 MB) |
| restore | 7,60 s |
| recovery_open (yeniden açılış) | 7,82 s |

Doğruluk kontrolleri (hepsi PASS): INSERT=10.000.000; nokta `val=5.000.000`;
range `count=1000, sum=2.000.499.500`; `COUNT(*)=10.000.000`;
GROUP BY rows=10, count_sum=10.000.000, sum=49.999.995.000.000; JOIN=10.000.000;
UPDATE `id500=501, sum=500.500`; DELETE sonrası 9.999.900; güncelleme+silme sonrası
range/sum/JOIN tutarlı; yedek+geri yükleme+reopen tüm değerleri korudu (9.999.900).
Bellek: RSS 4.812.259.328 (4,81 GB), tepe RSS 6.469.918.720 (6,47 GB), yığın 658.273.472.

### 3. Dürüst sınırlar ve tarihsel denemeler

- **10M tam 42 fazlı benchmark (SQLite karşılaştırmalı) KOŞULMADI** → NOT-RUN.
  Bu bölüm 10M için yalnız odaklı test setini kanıtlar; 10M tam benchmark iddiası yoktur.
- `B10M_10000000_r1` (D: üzerinde): 63 s'de `WAL yazma hatasi: konum 7555868, 12368 bayt
  (Stream write error)` — çalışma dizini D: doldu (D: 245,4 GB toplam, 0,0 GB boş). Kanıt
  `build/s9/bench10m/runs/B10M_10000000_r1/` altında; çalışma dizini silinmeden C: temp'e
  taşındı (`bench10m_failedwork_r1`). Bu bir motor kusuru değil, ortam/disk sınırıdır.
- `B10M_10000000_r2`: RC=127 (script göreli exe yolu); script mutlak yola çevrildi.
- `B10M_10000000_r3`: 312 s, 13 PASS; yüzdelikler sıralanmamış diziden alınıyordu
  (p50/p95/p99 hatalı etiket). Sıralı `PctOf` düzeltmesinden sonra r4 koşuldu; r3
  tarihsel kayıt olarak korunur.
- **Gözlem (performans açığı):** 10M ölçeğinde 1.000 satırlık UPDATE 7,95 s, 100 satırlık
  DELETE 12,51 s sürdü; `range_scan` tekrarlarının biri 8,7 s (diğerleri ~47 ms).
  Bu, mevcut performans açıklarının 10M'de de görüldüğünü gösterir; kapatılmadı.
