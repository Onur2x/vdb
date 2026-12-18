> **Reviewed HEAD:** `087fe5e6cfe87560949a7db6a4b9e721d08fc40c` (2026-12-18)
> **Güncel tam süit (tur 3, kaynak `87dd77d`; motor kodu sonrasında değişmedi — yalnız bağımsız `bench_10m` testi eklendi, 112 kapı listesi sabit):** 112 kapı → Windows FPC 3.2.4 i386 `111 PASS / 1 SKIP / 0 FAIL` (`build/s9/gates_full30.log`), Windows FPC 3.2.2 i386 `111 PASS / 1 SKIP / 0 FAIL` (`build/s9/gates_win322d.log`), Win64 FPC 3.2.2 `x86_64-win64` `111 PASS / 1 SKIP / 0 FAIL` (`build/s9/gates_win64d.log`), WSL FPC 3.2.2 `linux-x86_64` `108 PASS / 4 SKIP / 0 FAIL` (`build/s9/gates_wsl6.log`); 4341 PASS / 0 FAIL / 11 SKIP alt kontrol; tek SKIP nedeni `pg_client_matrix` (gerçek PostgreSQL istemcisi yok); WSL SKIP'leri `pg_client_matrix`, `interop_external` (pyarrow yok), `fixtures_openssl`, `selftest_openssl` (OpenSSL DLL yolu verilmedi). Makine okunur: `docs/finalization/gate_summary.csv` (112 satır) + `notrun_register.csv` (9 satır).
> **10M odaklı 64-bit test seti (`087fe5e`, `tests/bench_10m/bench_10m.lpr`):** Win64 FPC 3.2.2 `ppcx64` `x86_64-win64`, `B10M_10000000_r4` (C: çalışma dizini, `DurableOnFlush=0`, varsayılan 64 MB WAL): 310 s, **13 PASS / 0 FAIL**, RC=0; 10M toplu INSERT 67,68 s, ikincil indeks 30,00 s, bileşik indeks 32,27 s, nokta p50 58 µs, range p50 47,5 ms (1 uç tarama 8,755 s), COUNT(*) 3,35 s, GROUP BY 4,55 s, aggregate JOIN 25,37 s, UPDATE 1.000 satır 7,95 s, DELETE 100 satır 12,51 s, yedek 515.141.632 bayt/3,09 s, restore 7,60 s, recovery_open 7,82 s; RSS 4.812.259.328, tepe 6.469.918.720. `B10M_10000000_r1` (D: disk doldu, WAL yazma hatası) ve `r2` (RC=127 path) kanıtı korunur; `r3` sıralanmamış yüzdelik nedeniyle `r4` ile değiştirildi (tarihsel). **10M tam 42 fazlı SQLite karşılaştırmalı benchmark NOT-RUN.**
> **Aggregate JOIN 2M tavanı düzeltmesi (`87dd77d`):** `VDbExecutor.pas` `TryJoinAgg`/`EmitMatch` 2M eşleşme tavanı yalnız non-aggregate yolda kalır (aggregate satır materyalize etmez); sayaçlar Int64. Kırmızı `build/s9/lim_red_join` 28 PASS/3 FAIL (`L9a/L9c/L9e` `ecLimit JOIN sonucu cok buyuk`), yeşil `build/s9/lim_green` 31 PASS/0 FAIL (`L9a/L9c=2000100`, `L9b/L9d=ecLimit`, `L9e=0`).
> **Win64 büyük veri (`87dd77d` + `bench_scale` `VDB_BENCH_WAL_MAX_BYTES`):** FPC 3.2.2 `ppcx64` `x86_64-win64`; `B64_2000000_wal1g_r2` (63 s) ve `B64_5000000_wal1g_r2` (170 s), profil B (`DurableOnFlush=0` ↔ SQLite `synchronous=NORMAL`), `VDB_BENCH_WAL_MAX_BYTES=1 GiB` açıkça ayarlı: 42 faz, 11 PASS/0 FAIL, 13/13 doğruluk kontrolü iki motorda eşit, S7 4.999.500, S8 50/0, S8b doğru, S9 toplam=81.400 yanlış=0. 5M: RSS 2.514.391.040, tepe 4.245.078.016. Varsayılan 64 MB WAL tavanı tek büyük UPDATE'te yetmedi (`B64_2000000_r1`/`B64_5000000_r1` 14 fazda `WAL boyu siniri asildi` NOT-RUN kanıtı korunur).
> **32/64-bit denetimi tur 2 (`0b7aed3`):** Önceki kanıt korunur (WAL tampon sert tavanı, `InstallPage` `VDB_MAX_PAGES`, `NextLSN` sarma, `VDbIdxFile` 2 GB, `VDbUndo` Int64, Arrow/Events/Replication/ChangeLog sınırları; WSL Valgrind 11 hedef `build/s9/valgrind4/` 0 hata, 0 definitely lost).
> **SKILL23 turları ek kanıtlar:** 15 dk soak `build/s9/soak900g` (HEAD `3834f5a`) 12 PASS/0 FAIL; 1 saat soak `build/s9/soak3600a` (HEAD `471bc06`) 12 PASS/0 FAIL; WSL Valgrind Memcheck 11 hedef `build/s9/valgrind4/` 0 hata, 0 definitely lost; heaptrc 12 hedef (`build/s9/heaptrc/`); benchmark/SQLite A/B `bench_new`, `bench_extra_out`, `bench_workloads` (HEAD `471bc06`); 6h/24h soak, 10M tam benchmark, gerçek PostgreSQL, ARM/macOS/BSD, 32-bit Linux/big-endian NOT-RUN (`notrun_register.csv`).
> **STALE:** Bu belgenin aşağıdaki eski tarihli/SHA'lı bölümleri tarihsel kayıttır; güncel durum bu blokta ve sona eklenen SKILL23 bölümlerindendir.

# Backup / Restore Raporu — VDB V3

| Alan | Değer |
|---|---|
| Kod tabanı (commit) | `daa990a34168410d379599a9b272ac349e332644` (= `origin/main`) |
| Sürüm | VDB V3; dosya formatı v5 (`$33424456`), API 1.2, extension 1.0, SHM 1 |
| İşletim sistemi | Windows 11 Home 10.0.26300 (build 26300) |
| CPU / RAM / Disk | Ryzen 7 7730U 8C/16T / 15,34 GB / WD SN740 NVMe SSD |
| FPC | 3.2.4, `i386-win32` |
| Derleme seçenekleri | `-MObjFPC -Scghi -O1 -g -l -vewnhibq` |
| Test komutu | `tests/run_gates.sh backup_restore incremental_trunk` |
| Koşu penceresi | 2026-12-12 22:36:53 → 23:01:32 |
| PASS | **31** (backup_restore) + 10 (incremental_trunk) |
| FAIL | **0** |
| SKIP | 0 |
| NOT-RUN | 0 |
| Loglar | `build/gates_full7/backup_restore.run.log`, `incremental_trunk.run.log` |

---

## 1. Tam yedek ve doğrulama (B0–B18)

| Kontrol | Sonuç |
|---|---|
| B1 yedek dosyası oluştu | `yedek.odb` |
| B2 `VerifyBackup` iyi yedeği kabul etti | `yedek saglam: 2 sayfa, DbId=$653C0EAA9D80B1E9, LSN=5` |
| B3 kaynak DB bütünlüğü | sayfa 2, serbest 0, heap 1, taşma 0, trunk 0, anahtar 4 |
| B4 yedek **bağımsız** açılabiliyor | 3 satır |
| B13/B14 restore sonrası veri ve içerik | 3 satır, `ilk=alpha` |
| B15 restore sonrası bütünlük | temiz |
| B16 restore sonrası yazılabilir | 4 satır |
| B17 restore edilenin yedeği de geçerli | `saglam`, LSN=6 |

**Reddetme yolları (hepsi doğru mesajla):**
B5/B6 bozuk sayfa → `sayfa 1: CRC tutmadi`; B7 kesik dosya → `dosya boyu 6144, beklenen 8192 (2 sayfa)`;
B8 olmayan kaynak; B9 yabancı biçim → `kaynak v3 sayfa motoru dosyasi degil`;
B10 aşırı kısa; B11 kaynak=hedef.
**B12 kritik:** reddedilen restore **hedefi bozmadı** (`count=1`), B24 aynı garantiyi bozuk
yedek için de veriyor (`count=5`).

## 2. Artımlı yedek (B19–B22)

| Kontrol | Sonuç |
|---|---|
| B19 tabandan fark yoksa sayfa kopyalamaz | kopyalanan **0** / toplam 2 |
| B20 değişen sayfayı kopyaladı | kopyalanan **1** / toplam 2 |
| B21 artımlı yedek kendi kendine yeterli | `saglam`, LSN=7 |
| B22 artımlı yedek satırları taşıyor | 5 satır |

`incremental_trunk`: **10 PASS** (trunk/zincir bütünlüğü).

## 3. R-32 başlık/uyum senaryoları (B25–B30)

- B25 kaynak imajlar: `img=116`, `legacy=187`
- B26 bozuk başlıklı imaj reddedildi (`dosya basligi CRC hatasi`)
- B27 başarısız restore hedefi korudu
- B28 başarısız restore sonrası hedef **yazılabilir** kaldı
- B29 başlıksız (legacy) imaj restore edildi, B30 satırları korundu (`20=True 21=True`)

## 4. Ölçek notu

Backup/restore **süreleri** benchmark'ta ölçüldü (`SQLITE_BENCHMARK_REPORT.md` §6):
1M satırda backup A 244,1 ms (SQLite 22,0 ms), restore 550,3 ms (SQLite 23,8 ms).
Buradaki kapı testleri **doğruluk** testidir, süre testi değil.

## 5. Dürüst değerlendirme

- Backup ve restore doğruluk/reddetme yolları kapsamlı: 31 + 10 kontrol, hepsi PASS,
  ve en önemlisi **başarısız restore hedefi bozmuyor**.
- Testler **küçük veri kümeleriyle** (2-5 sayfa) koşuldu. 1M ölçeğinde restore
  **süresi** ölçüldü ama 1M'lik bir yedeğin **doğrulanması** bu kapıda ayrıca test
  edilmedi; bu bir kapsam sınırıdır.
- Artımlı yedek yalnız değişen sayfayı kopyalıyor (0 ve 1 kopya vakaları kanıtlı).

## 6. Makine-okunur özet

`docs/finalization/gate_summary.csv`: `backup_restore pass=31 fail=0`,
`incremental_trunk pass=10 fail=0`.
