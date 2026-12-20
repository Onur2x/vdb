> **Reviewed HEAD:** `239e471e2e75e6b96c55e2f7e01e7ded1a3a790f` (2026-12-20)
> **Güncel tam süit (HEAD `239e471`; 112 kapı listesi sabit):** Windows FPC 3.2.4 i386 `111 PASS / 1 SKIP / 0 FAIL` (`build/s9/gates_full32.log`, 4341 PASS / 0 FAIL / 11 SKIP alt kontrol), WSL FPC 3.2.2 `linux-x86_64` `108 PASS / 4 SKIP / 0 FAIL` (`build/s9/gates_wsl13.log`, taze çalışma dizini); Windows tek SKIP `pg_client_matrix` (gerçek PostgreSQL istemcisi yok); WSL SKIP'leri `pg_client_matrix`, `interop_external` (pyarrow yok), `fixtures_openssl`, `selftest_openssl` (OpenSSL DLL yolu verilmedi) — SKIP'ler PASS sayılmadı. Ara WSL logları (`gates_wsl11.log` eski artık dizin; `gates_wsl12.log` `repl_v3 d11` kilit zaman aşımı, aynı ikili 5 taze dizinde 270 PASS / 0 FAIL) silinmedi, tarihsel kayıttır. Makine okunur: `docs/finalization/gate_summary.csv` (112 satır, Windows koşusu) + `notrun_register.csv` (9 satır). Önceki Win32 3.2.2 / Win64 3.2.2 / WSL tur 6 / tur 10 / `7feddd3` sayıları bu HEAD'de yeniden koşulmadı (tarihseldir).
> **SKILL25 range DELETE/UPDATE (`write_gates`, 1 ısınma + 30 tekrar, `PROFILE_MATCH=yes`, `ERRORS=0`, Windows FPC 3.2.4 i386, Python 3.14.0, SQLite 3.50.4; ölçüm HEAD `da4f3e3`, sonrasında `239e471` yalnız `wal_limit` güvenlik düzeltmesi — ölçümler yeniden koşulmadı):** p50 VDB/SQLite oranı — Profil A (`DurableOnFlush=1` ↔ WAL+FULL): bulk 100K 2,467x, bulk 1M 2,889x, autocommit 10K 1,043x, autocommit 100K 1,081x, point_delete 1,077x, range_delete_500 1,489x, range_delete_10k 2,417x, range_delete_100k 2,566x, update_10k 2,259x, update_100k 2,558x (10/10 ≤3x PASS); Profil B (`DurableOnFlush=0` ↔ WAL+NORMAL): 2,417x, 2,856x, 2,790x, 2,378x, 2,248x, 2,963x, 2,892x, 2,549x, 2,544x, 2,653x (10/10 ≤3x PASS). Nihai ≤1,25x hedefi FAIL (0/10, oranlar ~1,49x–2,96x); Profil A p95/p99 `range_delete_10k` 4,158x/3,400x ve `update_100k` 3,545x/3,689x >3x. Karar: **`FAIL — WRITE PERFORMANCE STILL BLOCKING`** (ilk zorunlu ≤3x p50 kapısı ayrıca PASS). Çıktılar `build/s9/skill25_base_A/`, `skill25_base_B/` (baseline `bd09b6a`), `skill25_final_A/`, `skill25_final_B/`; ayrıntı `docs/finalization/SKILL25_RANGE_DML_REPORT.md`. Doğruluk: `tests/skill25_dml` 78 PASS / 0 FAIL (`build/s9/s25dml_run.log`, HEAD `da4f3e3`), WSL 14 zorunlu regresyon 14/14 PASS (`build/s9/s25_regs1.log`); `wal_limit` 25 PASS / 0 FAIL (`239e471`). Adalet sınırları: VDB `CheckpointBytes=8 MB` otomatik checkpoint vs SQLite WAL checkpoint zamanlaması birebir aynı değil; VDB WAL byte süreç içi sayaçla ölçülmedi (NOT-RUN), `wal_bytes` commit sonrası 0 raporlanır; `TPkOrdCache` prefill'de dolar; SQLite tarafı Python `sqlite3` `cur.execute`/commit süresidir. H31 geri alındı.
> **Son değişiklikler:** `0fb4bd3` (flat batch write-set), `bd09b6a` (page-local UPDATE doğruluk, CRC seal `InstallPage`, 100K gates), `da4f3e3` (`FreeEmptyPages` FindFrame yeniden okuma + `BatchDeleteWithOld` tek geçiş tombstone), `239e471` (`AddPending` LSN yükseltmesinde `PageSeal`; `wal_limit` kurtarma sonrası CRC hatası düzeldi). `docs/finalization/SKILL25_RANGE_DML_REPORT.md` bu HEAD'de eklenen SKILL25 teslim raporudur.

# Eşzamanlılık Raporu — VDB V3

| Alan | Değer |
|---|---|
| Kod tabanı (commit) | `daa990a34168410d379599a9b272ac349e332644` (= `origin/main`) |
| Sürüm | VDB V3; dosya formatı v5 (`$33424456`), API 1.2, extension 1.0, SHM 1 |
| İşletim sistemi | Windows 11 Home 10.0.26300 (build 26300) |
| CPU / RAM / Disk | Ryzen 7 7730U 8C/16T / 15,34 GB / WD SN740 NVMe SSD |
| FPC | 3.2.4, `i386-win32` |
| Derleme seçenekleri | `-MObjFPC -Scghi -O1 -g -l -vewnhibq` |
| Test komutu | `tests/run_gates.sh multiproc multi_writer maint_lock serializable_tx gate_idle_lock lock_upgrade_fail lock_release_fail read_scope_upgrade read_depth_restore failed_delete_consistency writer_reservation_liveness events_jobs_concurrency events_delivery_migration` |
| Koşu penceresi | 2026-12-12 22:36:53 → 23:01:32 |
| PASS | **709** (aşağıdaki tablo) |
| FAIL | **0** |
| SKIP | 0 |
| NOT-RUN | 0 |
| Loglar | `build/gates_full7/<gate>.run.log` (adlar aşağıda) |

---

## 1. Kapı bazında sonuçlar

| Kapı | PASS | Ne doğruluyor |
|---|---:|---|
| `multiproc` | 17 | Ayrı süreçler aynı dosyada; kilit ve görünürlük |
| `multi_writer` | 12 | İki oturum, WAL LSN kesin artışı, kapanış temizliği |
| `maint_lock` | 19 | Bakım kilidi (checkpoint/vacuum benzeri) |
| `serializable_tx` | 28 | Serileştirilebilirlik |
| `gate_idle_lock` | 14 | Boşta kilit bırakmama |
| `lock_upgrade_fail` | 12 | Kilit yükseltme başarısızlığı temiz |
| `lock_release_fail` | 30 | Kilit bırakma hatası yolu |
| `read_scope_upgrade` | 38 | Okuma kapsamı yükseltme |
| `read_depth_restore` | 23 | Okuma derinliği geri yükleme |
| `failed_delete_consistency` | 56 | Başarısız silme sonrası tutarlılık |
| `writer_reservation_liveness` | **60** | Yazıcı rezervasyonu canlılığı (kilitlenme yok) |
| `events_jobs_concurrency` | 154 | Olay/iş eşzamanlılığı |
| `events_delivery_migration` | 238 | Olay teslimi + göç |
| **toplam** | **709** | |

## 2. multi_writer ayrıntısı (logdan)

| Kontrol | Sonuç |
|---|---|
| MW1 iki oturum da commit etti | 12/12 |
| MW1 WAL LSN kesin artıyor | `[18 19 20 21 22 23 24 25 26 27 28 29]` |
| MW2 ikinci oturum kapanınca `.wal` korunur | 53.728 → 4.096 |
| MW2 `.gen` korunur | 32.792 |
| MW3 birinci oturum kendi 6 satırını korur | 6/6 |
| MW4 temiz kapanıştan sonra yalnız `.odb` | wal=0, gen=0 |
| MW4 taze oturum **tüm** satırları görür | 12/12 |
| MW5 yedek iki oturumun 18 satırını kalıcı kılar | 18/18 |
| MW6 restore 18 satırı korur | 18/18 |

Bu, WAL'ın iki yazıcı arasında **kayıp yaşamadan** LSN sırasıyla ilerlediğini gösteriyor.

## 3. Benchmark'taki eşzamanlılık ölçümü (VDB tek motor)

`bench_scale` S8/S9 kapıları (SQLite tarafında karşılığı yok, oran verilmez):

| Ölçek | Eşzamanlı okuyucu (4×100) | Eşzamanlı yazıcı (2×25) |
|---|---:|---:|
| 5.000 | 94,8 ms | 88,9 ms |
| 100.000 | 136,0 ms | 299,2 ms |
| 1.000.000 (A) | 550,1 ms | 1,95 s |
| 1.000.000 (B) | 537,2 ms | 838,9 ms |

**Bilinmesi gereken:** B 1M koşusunda S8 kapısı **FAIL** oldu — 2 eşzamanlı yazıcıdan biri
açılışta `WAL veritabani kimligi dogrulanamadi` hatası aldı (25 başarılı, 0 ret; **veri
kaybı yok**, hata açıkça yükseldi). Kök neden `VDbPageWal.pas:755` + `DeriveDbId`'nin
100 ms retry bütçesi; `docs/finalization/OPEN_ISSUES.md` **P1-C**. Yani eşzamanlılık
mantığı doğru çalışıyor ama 1M + `durable=0` altında açılış penceresi yetersiz kalabiliyor.

## 4. Dürüst değerlendirme

- 709 kontrol PASS, kilit yaşam döngüsünün (alma, yükseltme, bırakma, hata yolu) geniş
  bir bölümü kapsanıyor; `writer_reservation_liveness` 60 kontrolle kilitlenme olmadığını
  doğruluyor.
- Ancak **1M ölçeğinde eşzamanlı açılış** gerçek bir FAIL üretti (P1-C). Kapı testleri
  küçük veri kümeleriyle koştuğu için bu pencereyi yakalamadı; benchmark yakaladı.
  Bu rapor "eşzamanlılık kusursuz" demiyor; "kapı kapsamında 709/709 PASS, bilinen bir
  açılış penceresi var" diyor.
- SQLite ile **eşzamanlılık karşılaştırması yapılmadı** (SQLite tarafında aynı S8 senaryosu
  koşulmadı); bu yüzden burada SQLite'a karşı bir üstünlük/zayıflık iddiası yok.

## 5. Makine-okunur özet

`docs/finalization/gate_summary.csv` — 13 satır, hepsi `fail=0`; toplam 709 PASS.
