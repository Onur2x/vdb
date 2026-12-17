> **Reviewed HEAD:** `0b7aed3ff10b125e32a83d2d156274c5684de707` (2026-12-17)
> **Güncel tam süit (32/64-bit denetimi tur 2, HEAD `0b7aed3`):** 112 kapı → Windows FPC 3.2.4 i386 `111 PASS / 1 SKIP / 0 FAIL` (`build/s9/gates_full29.log`), Windows FPC 3.2.2 i386 `111 PASS / 1 SKIP / 0 FAIL` (`build/s9/gates_win322c.log`), Win64 FPC 3.2.2 `x86_64-win64` `111 PASS / 1 SKIP / 0 FAIL` (`build/s9/gates_win64c.log`), WSL FPC 3.2.2 `linux-x86_64` `108 PASS / 4 SKIP / 0 FAIL` (`build/s9/gates_wsl5.log`); 4335 PASS / 0 FAIL / 11 SKIP alt kontrol; tek SKIP nedeni `pg_client_matrix` (gerçek PostgreSQL istemcisi yok); WSL SKIP'leri `pg_client_matrix`, `interop_external` (pyarrow yok), `fixtures_openssl`, `selftest_openssl` (OpenSSL DLL yolu verilmedi). Makine okunur: `docs/finalization/gate_summary.csv` (112 satır) + `notrun_register.csv` (9 satır).
> **32/64-bit denetimi tur 2 (`0b7aed3`):** 7 latent taşma şüphesi kırmızı/yeşil test ile kapatıldı: `VDbPageWal` WAL commit tampon sert tavanı (`VDB_WAL_BUF_MAX` 256 MB, Int64 ofset) — kırmızı `build/s9/wl_red` 20 PASS/5 FAIL, yeşil `wl_green` 25 PASS/0 FAIL; `VDbPageStore.InstallPage` `VDB_MAX_PAGES` tavanı — kırmızı `ipc_red` (C2/C3 FAIL), yeşil `ipc_green` 11 PASS/0 FAIL; `VDbPageStore.NextLSN` LSN sarma yerine kontrollü `ecLimit`, `VDbIdxFile` 2 GB sınırı, `VDbUndo` Int64 offset, `VDbArrow/VDbEvents/VDbReplication/VDbChangeLog` 2 GB / 256 MB kontrolleri — kırmızı `lim_red` 21 PASS/4 FAIL, yeşil `lim_green` 25 PASS/0 FAIL. WSL Valgrind Memcheck 11 hedef yeni HEAD'de rc=0, 0 hata, 0 definitely lost (`build/s9/valgrind3/`).
> **SKILL23 turları ek kanıtlar:** 15 dk soak `build/s9/soak900g` (HEAD `3834f5a`) 12 PASS/0 FAIL; 1 saat soak `build/s9/soak3600a` (HEAD `471bc06`, sonrasında yalnız `VDbPageEngine.Close` `closeOk := False` düzeltmesi `9b731aa`) 12 PASS/0 FAIL; WSL Valgrind Memcheck 11 hedef `9b731aa`'da 0 hata, 0 definitely lost (`build/s9/valgrind2/`); heaptrc 12 hedef (`build/s9/heaptrc/`); benchmark/SQLite A/B `bench_new`, `bench_extra_out`, `bench_workloads` (HEAD `471bc06`); 6h/24h soak, 2M/5M/10M büyük veri, gerçek PostgreSQL, ARM/macOS/BSD, 32-bit Linux/big-endian NOT-RUN (`notrun_register.csv`).
> **STALE:** Bu belgenin aşağıdaki eski tarihli/SHA'lı bölümleri tarihsel kayıttır; güncel durum bu blokta ve sona eklenen SKILL23 bölümlerindedir.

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
