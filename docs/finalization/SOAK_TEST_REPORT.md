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
