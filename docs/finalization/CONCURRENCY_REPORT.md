> **Reviewed HEAD:** `087fe5e6cfe87560949a7db6a4b9e721d08fc40c` (2026-12-18)
> **Güncel tam süit (tur 3, kaynak `87dd77d`; motor kodu sonrasında değişmedi — yalnız bağımsız `bench_10m` testi eklendi, 112 kapı listesi sabit):** 112 kapı → Windows FPC 3.2.4 i386 `111 PASS / 1 SKIP / 0 FAIL` (`build/s9/gates_full30.log`), Windows FPC 3.2.2 i386 `111 PASS / 1 SKIP / 0 FAIL` (`build/s9/gates_win322d.log`), Win64 FPC 3.2.2 `x86_64-win64` `111 PASS / 1 SKIP / 0 FAIL` (`build/s9/gates_win64d.log`), WSL FPC 3.2.2 `linux-x86_64` `108 PASS / 4 SKIP / 0 FAIL` (`build/s9/gates_wsl6.log`); 4341 PASS / 0 FAIL / 11 SKIP alt kontrol; tek SKIP nedeni `pg_client_matrix` (gerçek PostgreSQL istemcisi yok); WSL SKIP'leri `pg_client_matrix`, `interop_external` (pyarrow yok), `fixtures_openssl`, `selftest_openssl` (OpenSSL DLL yolu verilmedi). Makine okunur: `docs/finalization/gate_summary.csv` (112 satır) + `notrun_register.csv` (9 satır).
> **10M odaklı 64-bit test seti (`087fe5e`, `tests/bench_10m/bench_10m.lpr`):** Win64 FPC 3.2.2 `ppcx64` `x86_64-win64`, `B10M_10000000_r4` (C: çalışma dizini, `DurableOnFlush=0`, varsayılan 64 MB WAL): 310 s, **13 PASS / 0 FAIL**, RC=0; 10M toplu INSERT 67,68 s, ikincil indeks 30,00 s, bileşik indeks 32,27 s, nokta p50 58 µs, range p50 47,5 ms (1 uç tarama 8,755 s), COUNT(*) 3,35 s, GROUP BY 4,55 s, aggregate JOIN 25,37 s, UPDATE 1.000 satır 7,95 s, DELETE 100 satır 12,51 s, yedek 515.141.632 bayt/3,09 s, restore 7,60 s, recovery_open 7,82 s; RSS 4.812.259.328, tepe 6.469.918.720. `B10M_10000000_r1` (D: disk doldu, WAL yazma hatası) ve `r2` (RC=127 path) kanıtı korunur; `r3` sıralanmamış yüzdelik nedeniyle `r4` ile değiştirildi (tarihsel). **10M tam 42 fazlı SQLite karşılaştırmalı benchmark NOT-RUN.**
> **Aggregate JOIN 2M tavanı düzeltmesi (`87dd77d`):** `VDbExecutor.pas` `TryJoinAgg`/`EmitMatch` 2M eşleşme tavanı yalnız non-aggregate yolda kalır (aggregate satır materyalize etmez); sayaçlar Int64. Kırmızı `build/s9/lim_red_join` 28 PASS/3 FAIL (`L9a/L9c/L9e` `ecLimit JOIN sonucu cok buyuk`), yeşil `build/s9/lim_green` 31 PASS/0 FAIL (`L9a/L9c=2000100`, `L9b/L9d=ecLimit`, `L9e=0`).
> **Win64 büyük veri (`87dd77d` + `bench_scale` `VDB_BENCH_WAL_MAX_BYTES`):** FPC 3.2.2 `ppcx64` `x86_64-win64`; `B64_2000000_wal1g_r2` (63 s) ve `B64_5000000_wal1g_r2` (170 s), profil B (`DurableOnFlush=0` ↔ SQLite `synchronous=NORMAL`), `VDB_BENCH_WAL_MAX_BYTES=1 GiB` açıkça ayarlı: 42 faz, 11 PASS/0 FAIL, 13/13 doğruluk kontrolü iki motorda eşit, S7 4.999.500, S8 50/0, S8b doğru, S9 toplam=81.400 yanlış=0. 5M: RSS 2.514.391.040, tepe 4.245.078.016. Varsayılan 64 MB WAL tavanı tek büyük UPDATE'te yetmedi (`B64_2000000_r1`/`B64_5000000_r1` 14 fazda `WAL boyu siniri asildi` NOT-RUN kanıtı korunur).
> **32/64-bit denetimi tur 2 (`0b7aed3`):** Önceki kanıt korunur (WAL tampon sert tavanı, `InstallPage` `VDB_MAX_PAGES`, `NextLSN` sarma, `VDbIdxFile` 2 GB, `VDbUndo` Int64, Arrow/Events/Replication/ChangeLog sınırları; WSL Valgrind 11 hedef `build/s9/valgrind4/` 0 hata, 0 definitely lost).
> **SKILL23 turları ek kanıtlar:** 15 dk soak `build/s9/soak900g` (HEAD `3834f5a`) 12 PASS/0 FAIL; 1 saat soak `build/s9/soak3600a` (HEAD `471bc06`) 12 PASS/0 FAIL; WSL Valgrind Memcheck 11 hedef `build/s9/valgrind4/` 0 hata, 0 definitely lost; heaptrc 12 hedef (`build/s9/heaptrc/`); benchmark/SQLite A/B `bench_new`, `bench_extra_out`, `bench_workloads` (HEAD `471bc06`); 6h/24h soak, 10M tam benchmark, gerçek PostgreSQL, ARM/macOS/BSD, 32-bit Linux/big-endian NOT-RUN (`notrun_register.csv`).
> **STALE:** Bu belgenin aşağıdaki eski tarihli/SHA'lı bölümleri tarihsel kayıttır; güncel durum bu blokta ve sona eklenen SKILL23 bölümlerindendir.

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
