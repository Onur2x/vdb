> **Reviewed HEAD:** `239e471e2e75e6b96c55e2f7e01e7ded1a3a790f` (2026-12-20)
> **Güncel tam süit (HEAD `239e471`; 112 kapı listesi sabit):** Windows FPC 3.2.4 i386 `111 PASS / 1 SKIP / 0 FAIL` (`build/s9/gates_full32.log`, 4341 PASS / 0 FAIL / 11 SKIP alt kontrol), WSL FPC 3.2.2 `linux-x86_64` `108 PASS / 4 SKIP / 0 FAIL` (`build/s9/gates_wsl13.log`, taze çalışma dizini); Windows tek SKIP `pg_client_matrix` (gerçek PostgreSQL istemcisi yok); WSL SKIP'leri `pg_client_matrix`, `interop_external` (pyarrow yok), `fixtures_openssl`, `selftest_openssl` (OpenSSL DLL yolu verilmedi) — SKIP'ler PASS sayılmadı. Ara WSL logları (`gates_wsl11.log` eski artık dizin; `gates_wsl12.log` `repl_v3 d11` kilit zaman aşımı, aynı ikili 5 taze dizinde 270 PASS / 0 FAIL) silinmedi, tarihsel kayıttır. Makine okunur: `docs/finalization/gate_summary.csv` (112 satır, Windows koşusu) + `notrun_register.csv` (9 satır). Önceki Win32 3.2.2 / Win64 3.2.2 / WSL tur 6 / tur 10 / `7feddd3` sayıları bu HEAD'de yeniden koşulmadı (tarihseldir).
> **SKILL25 range DELETE/UPDATE (`write_gates`, 1 ısınma + 30 tekrar, `PROFILE_MATCH=yes`, `ERRORS=0`, Windows FPC 3.2.4 i386, Python 3.14.0, SQLite 3.50.4; ölçüm HEAD `da4f3e3`, sonrasında `239e471` yalnız `wal_limit` güvenlik düzeltmesi — ölçümler yeniden koşulmadı):** p50 VDB/SQLite oranı — Profil A (`DurableOnFlush=1` ↔ WAL+FULL): bulk 100K 2,467x, bulk 1M 2,889x, autocommit 10K 1,043x, autocommit 100K 1,081x, point_delete 1,077x, range_delete_500 1,489x, range_delete_10k 2,417x, range_delete_100k 2,566x, update_10k 2,259x, update_100k 2,558x (10/10 ≤3x PASS); Profil B (`DurableOnFlush=0` ↔ WAL+NORMAL): 2,417x, 2,856x, 2,790x, 2,378x, 2,248x, 2,963x, 2,892x, 2,549x, 2,544x, 2,653x (10/10 ≤3x PASS). Nihai ≤1,25x hedefi FAIL (0/10, oranlar ~1,49x–2,96x); Profil A p95/p99 `range_delete_10k` 4,158x/3,400x ve `update_100k` 3,545x/3,689x >3x. Karar: **`FAIL — WRITE PERFORMANCE STILL BLOCKING`** (ilk zorunlu ≤3x p50 kapısı ayrıca PASS). Çıktılar `build/s9/skill25_base_A/`, `skill25_base_B/` (baseline `bd09b6a`), `skill25_final_A/`, `skill25_final_B/`; ayrıntı `docs/finalization/SKILL25_RANGE_DML_REPORT.md`. Doğruluk: `tests/skill25_dml` 78 PASS / 0 FAIL (`build/s9/s25dml_run.log`, HEAD `da4f3e3`), WSL 14 zorunlu regresyon 14/14 PASS (`build/s9/s25_regs1.log`); `wal_limit` 25 PASS / 0 FAIL (`239e471`). Adalet sınırları: VDB `CheckpointBytes=8 MB` otomatik checkpoint vs SQLite WAL checkpoint zamanlaması birebir aynı değil; VDB WAL byte süreç içi sayaçla ölçülmedi (NOT-RUN), `wal_bytes` commit sonrası 0 raporlanır; `TPkOrdCache` prefill'de dolar; SQLite tarafı Python `sqlite3` `cur.execute`/commit süresidir. H31 geri alındı.
> **Son değişiklikler:** `0fb4bd3` (flat batch write-set), `bd09b6a` (page-local UPDATE doğruluk, CRC seal `InstallPage`, 100K gates), `da4f3e3` (`FreeEmptyPages` FindFrame yeniden okuma + `BatchDeleteWithOld` tek geçiş tombstone), `239e471` (`AddPending` LSN yükseltmesinde `PageSeal`; `wal_limit` kurtarma sonrası CRC hatası düzeldi). `docs/finalization/SKILL25_RANGE_DML_REPORT.md` bu HEAD'de eklenen SKILL25 teslim raporudur.

# Crash Recovery Raporu — VDB V3

| Alan | Değer |
|---|---|
| Kod tabanı (commit) | `daa990a34168410d379599a9b272ac349e332644` (= `origin/main`) |
| Sürüm | VDB V3; dosya formatı v5 (`$33424456`), API 1.2, extension 1.0, SHM 1 |
| İşletim sistemi | Windows 11 Home 10.0.26300 (build 26300) |
| CPU / RAM / Disk | Ryzen 7 7730U 8C/16T / 15,34 GB / WD SN740 NVMe SSD |
| FPC | 3.2.4, `i386-win32` |
| Derleme seçenekleri | `-MObjFPC -Scghi -O1 -g -l -vewnhibq` |
| Test komutu | `tests/run_gates.sh crash_points wal_recovery disk_index_crash page_integrity integrity_check` |
| Koşu penceresi | 2026-12-12 22:36:53 → 23:01:32 |
| PASS | **36** (crash_points) + 27 (wal_recovery) + 56 (disk_index_crash) + 14 (page_integrity) + 32 (integrity_check) |
| FAIL | **0** |
| SKIP | 0 |
| NOT-RUN | 0 (bu kapılarda) |
| Loglar | `build/gates_full7/crash_points.run.log`, `wal_recovery.run.log`, `disk_index_crash.run.log`, `page_integrity.run.log`, `integrity_check.run.log` |

---

## 1. Süreç öldürme senaryoları (crash_points, 36 PASS)

Her senaryoda süreç **`rc=9`** (zorla sonlandırma) ile öldürüldü, veritabanı yeniden
açıldı ve **üç şey** kontrol edildi: satır sayısı, `VERIFY` çıktısı, artık dosyalar.

| Senaryo | Satır | VERIFY |
|---|---|---|
| cp-1 | 30 / 30 | sayfa 2, serbest 0, heap 1, taşma 0, trunk 0, anahtar 30, lsn 3 |
| cp-2 | 30 / 30 | aynı |
| cp-3 | 30 / 30 | aynı |
| cp-4 | 30 / 30 | aynı |
| cp-5 | 30 / 30 | aynı |
| cp-8 | 30 / 30 | aynı |
| cp-9 | 30 / 30 | aynı |
| cp-10 | 30 / 30 | aynı |
| cp-11 | 30 / 30 | aynı |
| commit-6 | 30 (beklenen 20 **veya** 30) | aynı |
| commit-7 | 30 / 30 | aynı |
| **CP-W** | öldürmeden sonra yazma çalışıyor: anahtar 101 → 31 satır | sayfa 2, anahtar 31, lsn 4 |

Her senaryoda artık dosya yalnız `veritabani.odb` (kurtarma sonrası tek dosya).
`commit-6` için "20 veya 30" beklenmesi **doğru** davranıştır: commit sınırında
öldürüldüğü için işlem ya tamamen vardır ya hiç yoktur — yarım durum (21-29) kabul
edilmez, gözlenmedi.

## 2. WAL kurtarma ve disk indeksi

- `wal_recovery`: **27 PASS, 0 FAIL** — WAL'dan yeniden oynatma sonrası veri tutarlı.
- `disk_index_crash`: **56 PASS, 0 FAIL** — disk indeksi (`.dix`) çökme sonrası
  yeniden kuruluyor/doğrulanıyor.
- `disk_index_integration` 50, `disk_index_scale` 17, `freelist` 32, `page_corrupt` 8,
  `cache_pressure` 8 — hepsi PASS.
- `checkpoint_view_consistency` 34, `stale_image_guard` 8, `read_hold_owner` 11,
  `datawrite_identity` 6, `close_gen_delete` 9, `copy_read_lock` 26 — PASS.

## 3. Sayfa/indeks bütünlüğü

- `page_integrity` 14, `btree_integrity` **152**, `integrity_check` 32 — PASS.
- `format_compat` 28: v3/v4 okunur, v2/v6+ reddedilir (AŞAMA 1'de de doğrulandı).

## 4. Dürüst değerlendirme

- Çökme senaryoları **küçük veri kümeleriyle** (30 satır, 2 sayfa) koşuldu. Bu, kurtarma
  **mantığının** doğruluğunu kanıtlar; büyük veri kümesinde kurtarma **süresini** kanıtlamaz.
- 1M ölçeğinde kurtarma süresi benchmark'ta `recovery_open` olarak ölçüldü
  (A 1M: 648,6 ms; `docs/finalization/SQLITE_BENCHMARK_REPORT.md` §6) — ama bu
  **çökme sonrası kurtarma** değil, normal yeniden açılıştır.
- 11 farklı öldürme noktası + commit sınırı vakası, yarım işlem gözlenmedi. Bu iyi bir
  sonuçtur; ancak "her olası noktada" iddiası için nokta sayısı sınırlıdır.

## 5. Makine-okunur özet

`docs/finalization/gate_summary.csv`: `crash_points pass=36 fail=0`, `wal_recovery 27`,
`disk_index_crash 56`, `page_integrity 14`, `integrity_check 32`.
