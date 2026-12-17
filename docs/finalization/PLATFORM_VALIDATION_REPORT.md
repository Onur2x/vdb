> **Reviewed HEAD:** `0b7aed3ff10b125e32a83d2d156274c5684de707` (2026-12-17)
> **Güncel tam süit (32/64-bit denetimi tur 2, HEAD `0b7aed3`):** 112 kapı → Windows FPC 3.2.4 i386 `111 PASS / 1 SKIP / 0 FAIL` (`build/s9/gates_full29.log`), Windows FPC 3.2.2 i386 `111 PASS / 1 SKIP / 0 FAIL` (`build/s9/gates_win322c.log`), Win64 FPC 3.2.2 `x86_64-win64` `111 PASS / 1 SKIP / 0 FAIL` (`build/s9/gates_win64c.log`), WSL FPC 3.2.2 `linux-x86_64` `108 PASS / 4 SKIP / 0 FAIL` (`build/s9/gates_wsl5.log`); 4335 PASS / 0 FAIL / 11 SKIP alt kontrol; tek SKIP nedeni `pg_client_matrix` (gerçek PostgreSQL istemcisi yok); WSL SKIP'leri `pg_client_matrix`, `interop_external` (pyarrow yok), `fixtures_openssl`, `selftest_openssl` (OpenSSL DLL yolu verilmedi). Makine okunur: `docs/finalization/gate_summary.csv` (112 satır) + `notrun_register.csv` (9 satır).
> **32/64-bit denetimi tur 2 (`0b7aed3`):** 7 latent taşma şüphesi kırmızı/yeşil test ile kapatıldı: `VDbPageWal` WAL commit tampon sert tavanı (`VDB_WAL_BUF_MAX` 256 MB, Int64 ofset) — kırmızı `build/s9/wl_red` 20 PASS/5 FAIL, yeşil `wl_green` 25 PASS/0 FAIL; `VDbPageStore.InstallPage` `VDB_MAX_PAGES` tavanı — kırmızı `ipc_red` (C2/C3 FAIL), yeşil `ipc_green` 11 PASS/0 FAIL; `VDbPageStore.NextLSN` LSN sarma yerine kontrollü `ecLimit`, `VDbIdxFile` 2 GB sınırı, `VDbUndo` Int64 offset, `VDbArrow/VDbEvents/VDbReplication/VDbChangeLog` 2 GB / 256 MB kontrolleri — kırmızı `lim_red` 21 PASS/4 FAIL, yeşil `lim_green` 25 PASS/0 FAIL. WSL Valgrind Memcheck 11 hedef yeni HEAD'de rc=0, 0 hata, 0 definitely lost (`build/s9/valgrind3/`).
> **SKILL23 turları ek kanıtlar:** 15 dk soak `build/s9/soak900g` (HEAD `3834f5a`) 12 PASS/0 FAIL; 1 saat soak `build/s9/soak3600a` (HEAD `471bc06`, sonrasında yalnız `VDbPageEngine.Close` `closeOk := False` düzeltmesi `9b731aa`) 12 PASS/0 FAIL; WSL Valgrind Memcheck 11 hedef `9b731aa`'da 0 hata, 0 definitely lost (`build/s9/valgrind2/`); heaptrc 12 hedef (`build/s9/heaptrc/`); benchmark/SQLite A/B `bench_new`, `bench_extra_out`, `bench_workloads` (HEAD `471bc06`); 6h/24h soak, 2M/5M/10M büyük veri, gerçek PostgreSQL, ARM/macOS/BSD, 32-bit Linux/big-endian NOT-RUN (`notrun_register.csv`).
> **STALE:** Bu belgenin aşağıdaki eski tarihli/SHA'lı bölümleri tarihsel kayıttır; güncel durum bu blokta ve sona eklenen SKILL23 bölümlerindedir.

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
