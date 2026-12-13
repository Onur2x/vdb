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
