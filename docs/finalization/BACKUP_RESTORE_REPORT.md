> **Reviewed HEAD:** `239e471e2e75e6b96c55e2f7e01e7ded1a3a790f` (2026-12-20)
> **Güncel tam süit (HEAD `239e471`; 112 kapı listesi sabit):** Windows FPC 3.2.4 i386 `111 PASS / 1 SKIP / 0 FAIL` (`build/s9/gates_full32.log`, 4341 PASS / 0 FAIL / 11 SKIP alt kontrol), WSL FPC 3.2.2 `linux-x86_64` `108 PASS / 4 SKIP / 0 FAIL` (`build/s9/gates_wsl13.log`, taze çalışma dizini); Windows tek SKIP `pg_client_matrix` (gerçek PostgreSQL istemcisi yok); WSL SKIP'leri `pg_client_matrix`, `interop_external` (pyarrow yok), `fixtures_openssl`, `selftest_openssl` (OpenSSL DLL yolu verilmedi) — SKIP'ler PASS sayılmadı. Ara WSL logları (`gates_wsl11.log` eski artık dizin; `gates_wsl12.log` `repl_v3 d11` kilit zaman aşımı, aynı ikili 5 taze dizinde 270 PASS / 0 FAIL) silinmedi, tarihsel kayıttır. Makine okunur: `docs/finalization/gate_summary.csv` (112 satır, Windows koşusu) + `notrun_register.csv` (9 satır). Önceki Win32 3.2.2 / Win64 3.2.2 / WSL tur 6 / tur 10 / `7feddd3` sayıları bu HEAD'de yeniden koşulmadı (tarihseldir).
> **SKILL25 range DELETE/UPDATE (`write_gates`, 1 ısınma + 30 tekrar, `PROFILE_MATCH=yes`, `ERRORS=0`, Windows FPC 3.2.4 i386, Python 3.14.0, SQLite 3.50.4; ölçüm HEAD `da4f3e3`, sonrasında `239e471` yalnız `wal_limit` güvenlik düzeltmesi — ölçümler yeniden koşulmadı):** p50 VDB/SQLite oranı — Profil A (`DurableOnFlush=1` ↔ WAL+FULL): bulk 100K 2,467x, bulk 1M 2,889x, autocommit 10K 1,043x, autocommit 100K 1,081x, point_delete 1,077x, range_delete_500 1,489x, range_delete_10k 2,417x, range_delete_100k 2,566x, update_10k 2,259x, update_100k 2,558x (10/10 ≤3x PASS); Profil B (`DurableOnFlush=0` ↔ WAL+NORMAL): 2,417x, 2,856x, 2,790x, 2,378x, 2,248x, 2,963x, 2,892x, 2,549x, 2,544x, 2,653x (10/10 ≤3x PASS). Nihai ≤1,25x hedefi FAIL (0/10, oranlar ~1,49x–2,96x); Profil A p95/p99 `range_delete_10k` 4,158x/3,400x ve `update_100k` 3,545x/3,689x >3x. Karar: **`FAIL — WRITE PERFORMANCE STILL BLOCKING`** (ilk zorunlu ≤3x p50 kapısı ayrıca PASS). Çıktılar `build/s9/skill25_base_A/`, `skill25_base_B/` (baseline `bd09b6a`), `skill25_final_A/`, `skill25_final_B/`; ayrıntı `docs/finalization/SKILL25_RANGE_DML_REPORT.md`. Doğruluk: `tests/skill25_dml` 78 PASS / 0 FAIL (`build/s9/s25dml_run.log`, HEAD `da4f3e3`), WSL 14 zorunlu regresyon 14/14 PASS (`build/s9/s25_regs1.log`); `wal_limit` 25 PASS / 0 FAIL (`239e471`). Adalet sınırları: VDB `CheckpointBytes=8 MB` otomatik checkpoint vs SQLite WAL checkpoint zamanlaması birebir aynı değil; VDB WAL byte süreç içi sayaçla ölçülmedi (NOT-RUN), `wal_bytes` commit sonrası 0 raporlanır; `TPkOrdCache` prefill'de dolar; SQLite tarafı Python `sqlite3` `cur.execute`/commit süresidir. H31 geri alındı.
> **Son değişiklikler:** `0fb4bd3` (flat batch write-set), `bd09b6a` (page-local UPDATE doğruluk, CRC seal `InstallPage`, 100K gates), `da4f3e3` (`FreeEmptyPages` FindFrame yeniden okuma + `BatchDeleteWithOld` tek geçiş tombstone), `239e471` (`AddPending` LSN yükseltmesinde `PageSeal`; `wal_limit` kurtarma sonrası CRC hatası düzeldi). `docs/finalization/SKILL25_RANGE_DML_REPORT.md` bu HEAD'de eklenen SKILL25 teslim raporudur.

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
