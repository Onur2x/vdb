> **Reviewed HEAD:** `239e471e2e75e6b96c55e2f7e01e7ded1a3a790f` (2026-12-20)
> **Güncel tam süit (HEAD `239e471`; 112 kapı listesi sabit):** Windows FPC 3.2.4 i386 `111 PASS / 1 SKIP / 0 FAIL` (`build/s9/gates_full32.log`, 4341 PASS / 0 FAIL / 11 SKIP alt kontrol), WSL FPC 3.2.2 `linux-x86_64` `108 PASS / 4 SKIP / 0 FAIL` (`build/s9/gates_wsl13.log`, taze çalışma dizini); Windows tek SKIP `pg_client_matrix` (gerçek PostgreSQL istemcisi yok); WSL SKIP'leri `pg_client_matrix`, `interop_external` (pyarrow yok), `fixtures_openssl`, `selftest_openssl` (OpenSSL DLL yolu verilmedi) — SKIP'ler PASS sayılmadı. Ara WSL logları (`gates_wsl11.log` eski artık dizin; `gates_wsl12.log` `repl_v3 d11` kilit zaman aşımı, aynı ikili 5 taze dizinde 270 PASS / 0 FAIL) silinmedi, tarihsel kayıttır. Makine okunur: `docs/finalization/gate_summary.csv` (112 satır, Windows koşusu) + `notrun_register.csv` (9 satır). Önceki Win32 3.2.2 / Win64 3.2.2 / WSL tur 6 / tur 10 / `7feddd3` sayıları bu HEAD'de yeniden koşulmadı (tarihseldir).
> **SKILL25 range DELETE/UPDATE (`write_gates`, 1 ısınma + 30 tekrar, `PROFILE_MATCH=yes`, `ERRORS=0`, Windows FPC 3.2.4 i386, Python 3.14.0, SQLite 3.50.4; ölçüm HEAD `da4f3e3`, sonrasında `239e471` yalnız `wal_limit` güvenlik düzeltmesi — ölçümler yeniden koşulmadı):** p50 VDB/SQLite oranı — Profil A (`DurableOnFlush=1` ↔ WAL+FULL): bulk 100K 2,467x, bulk 1M 2,889x, autocommit 10K 1,043x, autocommit 100K 1,081x, point_delete 1,077x, range_delete_500 1,489x, range_delete_10k 2,417x, range_delete_100k 2,566x, update_10k 2,259x, update_100k 2,558x (10/10 ≤3x PASS); Profil B (`DurableOnFlush=0` ↔ WAL+NORMAL): 2,417x, 2,856x, 2,790x, 2,378x, 2,248x, 2,963x, 2,892x, 2,549x, 2,544x, 2,653x (10/10 ≤3x PASS). Nihai ≤1,25x hedefi FAIL (0/10, oranlar ~1,49x–2,96x); Profil A p95/p99 `range_delete_10k` 4,158x/3,400x ve `update_100k` 3,545x/3,689x >3x. Karar: **`FAIL — WRITE PERFORMANCE STILL BLOCKING`** (ilk zorunlu ≤3x p50 kapısı ayrıca PASS). Çıktılar `build/s9/skill25_base_A/`, `skill25_base_B/` (baseline `bd09b6a`), `skill25_final_A/`, `skill25_final_B/`; ayrıntı `docs/finalization/SKILL25_RANGE_DML_REPORT.md`. Doğruluk: `tests/skill25_dml` 78 PASS / 0 FAIL (`build/s9/s25dml_run.log`, HEAD `da4f3e3`), WSL 14 zorunlu regresyon 14/14 PASS (`build/s9/s25_regs1.log`); `wal_limit` 25 PASS / 0 FAIL (`239e471`). Adalet sınırları: VDB `CheckpointBytes=8 MB` otomatik checkpoint vs SQLite WAL checkpoint zamanlaması birebir aynı değil; VDB WAL byte süreç içi sayaçla ölçülmedi (NOT-RUN), `wal_bytes` commit sonrası 0 raporlanır; `TPkOrdCache` prefill'de dolar; SQLite tarafı Python `sqlite3` `cur.execute`/commit süresidir. H31 geri alındı.
> **Son değişiklikler:** `0fb4bd3` (flat batch write-set), `bd09b6a` (page-local UPDATE doğruluk, CRC seal `InstallPage`, 100K gates), `da4f3e3` (`FreeEmptyPages` FindFrame yeniden okuma + `BatchDeleteWithOld` tek geçiş tombstone), `239e471` (`AddPending` LSN yükseltmesinde `PageSeal`; `wal_limit` kurtarma sonrası CRC hatası düzeldi). `docs/finalization/SKILL25_RANGE_DML_REPORT.md` bu HEAD'de eklenen SKILL25 teslim raporudur.

# Soak Testi Raporu — VDB V3

| Alan | Değer |
|---|---|
| Kod tabanı (commit) | `daa990a34168410d379599a9b272ac349e332644` (= `origin/main`) |
| Sürüm | VDB V3; dosya formatı v5 (`$33424456`), API 1.2 (`$00010200`), extension 1.0, SHM 1 |
| İşletim sistemi | Windows 11 Home Single Language 10.0.26300 (build 26300) |
| CPU | AMD Ryzen 7 7730U, 8 çekirdek / 16 mantıksal |
| RAM | 15,34 GB |
| Disk | WD PC SN740 NVMe SSD; D: 228,59 GB (197,49 GB boş) |
| FPC | 3.2.4, `i386-win32` |
| Derleme seçenekleri | `-MObjFPC -Scghi -O1 -g -l -vewnhibq` |
| Test komutu | `tests/run_gates.sh soak` (tam koşu: `tests/run_gates.sh`) |
| Başlangıç / bitiş | 2026-12-12 22:36:53 → 23:01:32 (tüm kapı süiti penceresi, 95 kapı) |
| Bu kapının süresi | ~25 sn (log: `sure=25 sn`) |
| PASS | **20** |
| FAIL | **0** |
| SKIP | 0 |
| NOT-RUN | `1h`, `6h`, `24h` uzun soak koşuları |
| Log | `build/gates_full7/soak.run.log` (41 satır), özet `build/s9/gates_full7.log` |

---

## 1. Ne koşuldu, ne koşulmadı

**Koşuldu:** gömülü motor üzerinde **25 saniyelik** kısa soak koşusu (ayrı ağ sunucusu
soak'i değil — log satır 1 bunu açıkça yazıyor) + F-21 dizin doygunluğu fazı.

**Koşulmadı:** `SOAK 1h / 6h / 24h` — **NOT-RUN**, PASS sayılmaz. Bu koşular
`bench_scale` loglarında da `SOAK ... NOT-RUN` olarak basılıyor; bu raporda
"soak yapıldı" denirken **yalnız 25 saniyelik kısa koşu** kastedilir. Uzun süreli
sızıntı/doygunluk iddiası bu kanıtla kurulamaz.

## 2. Yük profili (logdan)

| Parametre | Değer |
|---|---|
| Süre | 25 sn |
| Parti boyu (BATCH) | 100 |
| Canlı satır hedefi | 2.000 (sabit) |
| Yeniden açılış | her 15 turda bir → toplam **24** |
| Checkpoint | her 20 turda bir → toplam **18** |
| Tamamlanan tur | **367** |
| Toplam işlem | ~**74.134** |

## 3. Sonuçlar (logdaki ölçüm satırları)

| Kontrol | Sonuç | Kanıt satırı |
|---|---|---|
| Isınma sonrası canlı satır | 2.000 | SO1 |
| Soak sonrası canlı satır **sabit** | 2.000 (367 tur) | SO2 |
| İş yükü hatası | **0** | SO3 |
| Yeterli örnek | 367 örnek / 367 tur | SO4 |
| Yığın (stack) büyümesi | 2.263 → 2.345 KB, fark **+81 KB** (eşik içinde) | SO5 |
| Tutamaç/FD sayısı | 140 → 140, fark **0** | SO6 |
| İş parçacığı sayısı | 4 → 4, fark **0** | SO7 |
| Dosya boyu (sabit yükte) | 365.613 → 630.075 B; tepe 1.096.936, son 196.608 | SO8 |
| Tur gecikmesi | p50 **63 ms**, p95 **79 ms**, maks 94 ms | SO9/OLCUM |
| WAL sert tavanı | tepe **732.928 B** vs tavan **67.108.864 B** (≈%1,1) | SO10 |
| Soak sonrası tam VERIFY | sayfa 44, serbest 0, heap 42, taşma 0, trunk 1, anahtar 2.001, lsn 389 | SO11 |
| Yeniden açılış sonrası satır | 2.000 | SO12 |
| Son eklenen satır okunabilir | `v=38700` | SO13 |
| Üç sayım tutarlılığı (checkpoint sonrası) | uyuşmazlık **0** (18 checkpoint) | SO16 |
| Üç sayım tutarlılığı (yeniden açılış sonrası) | uyuşmazlık **0** (24 açılış) | SO17 |

Dizin doygunluğu fazı (F-21): canlı 200, parti 20, tur 40, **hata 0**, yeniden açılışta
okunuyor (SO15a-d). Yeniden açılış bu fazda **yok**.

## 4. Dürüst değerlendirme

- **Olumlu:** 367 turda canlı satır sabit kaldı, tutamaç/thread sıfırlandı, WAL tavanın
  çok altında kaldı, 24 yeniden açılış ve 18 checkpoint'te üç sayım tutarlı, VERIFY temiz.
  Yığın +81 KB artış var ama eşik içinde ve sürekli büyüme eğilimi göstermiyor (tek
  koşunun ilk/son ortalaması).
- **Sınır:** 25 saniye **kısa** bir koşudur; saatler mertebesindeki sızıntıları
  (yavaş büyüyen heap, tutamaç sızıntısı, sayfa önbelleği parçalanması) **göstermez**.
  `SO5`'teki +81 KB fark bu yüzden "sızıntı yok" kanıtı değil, "bu pencerede sızıntı
  görülmedi" kanıtıdır.
- **Uzun soak NOT-RUN** olduğu için bu rapor üretim öncesi dayanıklılık iddiasını
  **tek başına** taşımaz. `1h/6h/24h` koşulmadan "24 saat stabil" denemez.

## 5. Makine-okunur özet

`docs/finalization/gate_summary.csv` içinde `soak` satırı: `pass=20, fail=0, skip=0,
notrun=3 (1h,6h,24h)`, `log=build/gates_full7/soak.run.log`.

---

## SKILL23 §4 — Uzun Soak Turu: 15 dk + 1 saat (2026-12-17, HEAD `471bc068d3dff42ec4700bb74bd884c05956150b`)

> Yukarıdaki 25 saniyelik kısa soak bölümü tarihsel kayıttır. Bu bölüm 15 dakikalık
> (900 s) ve 1 saatlik (3600 s) fazlı soak koşularının sonucudur. 6 saat ve 24 saat
> soak **koşulmadı (NOT-RUN)**; "24 saat stabil" ifadesi kullanılmaz.

### 4.1 Koşulan soak'lar

| Koşu | Süre | HEAD | Komut / mod | Sonuç | Kanıt |
|---|---|---|---|---|---|
| `soak900g` | 900 s (15 dk) | `3834f5a` | `soak_phased.exe phased`, `VDB_PHASED_SECONDS=900` | **12 PASS, 0 FAIL** | `build/s9/soak900g/run.log`, `db/metrics.csv` (90 örnek) |
| `soak3600a` | 3600 s (1 saat) | `471bc06` | `run_soak3600a.sh` → `soak_phased.exe phased`, `VDB_PHASED_SECONDS=3600`, `DurableOnFlush=1` | **12 PASS, 0 FAIL** | `build/s9/soak3600a/run.log`, `db/metrics.csv` (360 örnek) |
| 6h | 21600 s | — | — | **NOT-RUN** | — |
| 24h | 86400 s | — | — | **NOT-RUN** | — |

Not: 900 s koşu `3834f5a` HEAD'inde yapıldı; sonrasında `471bc06` (WAL açılış yarışı
düzeltmesi) geldi ve 3600 s koşu bu son HEAD'de yapıldı. 900 s koşu bu nedenle
STALE/önceki HEAD kanıtıdır; 3600 s koşu son HEAD'deki asıl kanıttır.

### 4.2 1 saatlik soak (`soak3600a`, HEAD `471bc06`) ayrıntısı

Fazlar: warmup 0 s → crud 450 s → concurrency 1350 s → wal_checkpoint 2250 s →
mixed 3000 s → final_verify 3450 s. `DurableOnFlush=1`.

| Test | Sonuç | Kanıt satırı |
|---|---|---|
| T1 ısınma | PASS | 2000 satır |
| T2 eşzamanlı 3 iş parçacığı | PASS | t0: ok=24852, ret=1, hata=0; t1: ok=26660, ret=4, hata=0; t2: ok=360827, ret=0, hata=0 |
| T3 kesintisiz tamamlanma | PASS | planlanan=3600 s, geçen=3600 s, örnek=360 |
| T4 üç sayım yolu | PASS | hızlı=786702, tarama=786702, distinct=786702 |
| T5 yeniden açılış | PASS | dosya yeniden açılabiliyor |
| T6 yeniden açılışta satır sayısı | PASS | önce=786702, sonra=786702 |
| T7 yeniden açılışta kontrol toplamı | PASS | önce=392787719, sonra=392787719 |
| T8 yeniden açılış sonrası yazılabilirlik | PASS | — |
| T9 VERIFY | PASS | temiz: sayfa=7416, serbest=0, heap=7415, taşma=0, trunk=0, anahtar=786704, lsn=3230825 |
| T10 toplam işlem hatası | PASS | HATA=0, RET=33769 |

`TOPLAM_OPS=664249`, `HATA=0`, `RET=33769`. RET'ler kilit/busy zaman aşımı
retry'leridir (hata değil); thread 0/1'de birer kez "yazar rezervasyonu 30000 ms
içinde alınamadı" döndü ve test bunu hata saymadı (beklenen davranış).

### 4.3 Kaynak zaman serisi (`soak_stats.py build/s9/soak3600a/db/metrics.csv`)

| Metrik | 900 s (`soak900g`) | 3600 s (`soak3600a`) |
|---|---|---|
| Örnek satır | 90 | 360 (warmup 44, crud 90, concurrency 90, wal_checkpoint 75, mixed 45, final_verify 16) |
| RSS ilk → son | 13,88 MB → 33,42 MB | 13,98 MB → 89,35 MB |
| RSS tepe / peak | 33,92 MB / 34,42 MB | 89,38 MB / 89,88 MB |
| Tutamaç (handle) min..max | 139..166 | 139..167 |
| İş parçacığı (thread) min..max | 1..6 | 1..4 (sonda 1) |
| DB boyu tepe | 18,78 MB | 38,47 MB |
| WAL boyu tepe | 8,34 MB | 8,34 MB (tavan 64 MiB'in ~%12,4'ü) |
| HATA / RET | 0 / 8198 | 0 / 33769 |
| Toplam işlem | 262291 | 664249 |
| Final `heap_bytes` | — | 43,88 MB |
| Final VERIFY | sayfa=2678 heap=2676 trunk=1 anahtar=292069 lsn=886995 | sayfa=7416 heap=7415 trunk=0 anahtar=786704 lsn=3230825 |

Dürüst değerlendirme:

- **Olumlu:** 1 saat kesintisiz koşuda 0 işlem hatası; VERIFY temiz; yeniden açılışta
  satır sayısı ve kontrol toplamı birebir korundu; tutamaç bandı dar ve sabit
  (139..167; aynı 900 s koşusundaki bantla aynı); thread sayısı fazlara göre
  değişip sonda 1'e dönüyor; WAL tepe değeri 8,34 MB'de kalıyor (fazlara göre
  budanıyor, sınırsız büyümüyor).
- **Dikkat — RSS/db büyümesi:** RSS 14 MB'den 89 MB'ye, DB 38 MB'ye çıktı çünkü
  soak boyunca canlı satır sayısı 2000'den **786.702'ye** büyüdü (sabit yük soak'ı
  değil, büyüyen veri seti soak'ı). Bu nedenle RSS artışı tek başına sızıntı kanıtı
  değildir; tersine "sabit yükte sızıntı yok" iddiası bu koşuyla kurulamaz.
  sabit canlı satırlı kısa soak (25 s, 2000 satır) ve 900 s koşusu sınırlı kanıttır.
  Uzun süreli sabit yük sızıntı testi 6h/24h ile doğrulanmalıdır (NOT-RUN).
- **Sınır:** 1 saat, 6 saat ve 24 saatlik sızıntı/doygunluk iddiası için yeterli
  değildir. "24 saat stabil" DENMEZ. 6h ve 24h soak NOT-RUN'dur (SKILL23 §4).

### 4.4 Makine-okunur özet

- `soak3600a`: 12 PASS / 0 FAIL, `TOPLAM_OPS=664249`, `HATA=0`.
- `soak900g`: 12 PASS / 0 FAIL, `TOPLAM_OPS=262291`, `HATA=0`.
- `notrun_register.csv`: `soak_long_6h_24h` NOT-RUN (15 dk + 1 saat koşuldu).
