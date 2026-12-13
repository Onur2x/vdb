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
