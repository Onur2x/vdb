> **Reviewed HEAD:** `087fe5e6cfe87560949a7db6a4b9e721d08fc40c` (2026-12-18)
> **Güncel tam süit (tur 3, kaynak `87dd77d`; motor kodu sonrasında değişmedi — yalnız bağımsız `bench_10m` testi eklendi, 112 kapı listesi sabit):** 112 kapı → Windows FPC 3.2.4 i386 `111 PASS / 1 SKIP / 0 FAIL` (`build/s9/gates_full30.log`), Windows FPC 3.2.2 i386 `111 PASS / 1 SKIP / 0 FAIL` (`build/s9/gates_win322d.log`), Win64 FPC 3.2.2 `x86_64-win64` `111 PASS / 1 SKIP / 0 FAIL` (`build/s9/gates_win64d.log`), WSL FPC 3.2.2 `linux-x86_64` `108 PASS / 4 SKIP / 0 FAIL` (`build/s9/gates_wsl6.log`); 4341 PASS / 0 FAIL / 11 SKIP alt kontrol; tek SKIP nedeni `pg_client_matrix` (gerçek PostgreSQL istemcisi yok); WSL SKIP'leri `pg_client_matrix`, `interop_external` (pyarrow yok), `fixtures_openssl`, `selftest_openssl` (OpenSSL DLL yolu verilmedi). Makine okunur: `docs/finalization/gate_summary.csv` (112 satır) + `notrun_register.csv` (9 satır).
> **10M odaklı 64-bit test seti (`087fe5e`, `tests/bench_10m/bench_10m.lpr`):** Win64 FPC 3.2.2 `ppcx64` `x86_64-win64`, `B10M_10000000_r4` (C: çalışma dizini, `DurableOnFlush=0`, varsayılan 64 MB WAL): 310 s, **13 PASS / 0 FAIL**, RC=0; 10M toplu INSERT 67,68 s, ikincil indeks 30,00 s, bileşik indeks 32,27 s, nokta p50 58 µs, range p50 47,5 ms (1 uç tarama 8,755 s), COUNT(*) 3,35 s, GROUP BY 4,55 s, aggregate JOIN 25,37 s, UPDATE 1.000 satır 7,95 s, DELETE 100 satır 12,51 s, yedek 515.141.632 bayt/3,09 s, restore 7,60 s, recovery_open 7,82 s; RSS 4.812.259.328, tepe 6.469.918.720. `B10M_10000000_r1` (D: disk doldu, WAL yazma hatası) ve `r2` (RC=127 path) kanıtı korunur; `r3` sıralanmamış yüzdelik nedeniyle `r4` ile değiştirildi (tarihsel). **10M tam 42 fazlı SQLite karşılaştırmalı benchmark NOT-RUN.**
> **Aggregate JOIN 2M tavanı düzeltmesi (`87dd77d`):** `VDbExecutor.pas` `TryJoinAgg`/`EmitMatch` 2M eşleşme tavanı yalnız non-aggregate yolda kalır (aggregate satır materyalize etmez); sayaçlar Int64. Kırmızı `build/s9/lim_red_join` 28 PASS/3 FAIL (`L9a/L9c/L9e` `ecLimit JOIN sonucu cok buyuk`), yeşil `build/s9/lim_green` 31 PASS/0 FAIL (`L9a/L9c=2000100`, `L9b/L9d=ecLimit`, `L9e=0`).
> **Win64 büyük veri (`87dd77d` + `bench_scale` `VDB_BENCH_WAL_MAX_BYTES`):** FPC 3.2.2 `ppcx64` `x86_64-win64`; `B64_2000000_wal1g_r2` (63 s) ve `B64_5000000_wal1g_r2` (170 s), profil B (`DurableOnFlush=0` ↔ SQLite `synchronous=NORMAL`), `VDB_BENCH_WAL_MAX_BYTES=1 GiB` açıkça ayarlı: 42 faz, 11 PASS/0 FAIL, 13/13 doğruluk kontrolü iki motorda eşit, S7 4.999.500, S8 50/0, S8b doğru, S9 toplam=81.400 yanlış=0. 5M: RSS 2.514.391.040, tepe 4.245.078.016. Varsayılan 64 MB WAL tavanı tek büyük UPDATE'te yetmedi (`B64_2000000_r1`/`B64_5000000_r1` 14 fazda `WAL boyu siniri asildi` NOT-RUN kanıtı korunur).
> **32/64-bit denetimi tur 2 (`0b7aed3`):** Önceki kanıt korunur (WAL tampon sert tavanı, `InstallPage` `VDB_MAX_PAGES`, `NextLSN` sarma, `VDbIdxFile` 2 GB, `VDbUndo` Int64, Arrow/Events/Replication/ChangeLog sınırları; WSL Valgrind 11 hedef `build/s9/valgrind4/` 0 hata, 0 definitely lost).
> **SKILL23 turları ek kanıtlar:** 15 dk soak `build/s9/soak900g` (HEAD `3834f5a`) 12 PASS/0 FAIL; 1 saat soak `build/s9/soak3600a` (HEAD `471bc06`) 12 PASS/0 FAIL; WSL Valgrind Memcheck 11 hedef `build/s9/valgrind4/` 0 hata, 0 definitely lost; heaptrc 12 hedef (`build/s9/heaptrc/`); benchmark/SQLite A/B `bench_new`, `bench_extra_out`, `bench_workloads` (HEAD `471bc06`); 6h/24h soak, 10M tam benchmark, gerçek PostgreSQL, ARM/macOS/BSD, 32-bit Linux/big-endian NOT-RUN (`notrun_register.csv`).
> **STALE:** Bu belgenin aşağıdaki eski tarihli/SHA'lı bölümleri tarihsel kayıttır; güncel durum bu blokta ve sona eklenen SKILL23 bölümlerindendir.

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
