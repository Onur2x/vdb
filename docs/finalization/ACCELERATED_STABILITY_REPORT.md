> **Reviewed HEAD:** `239e471e2e75e6b96c55e2f7e01e7ded1a3a790f` (2026-12-20)
> **Güncel tam süit (HEAD `239e471`; 112 kapı listesi sabit):** Windows FPC 3.2.4 i386 `111 PASS / 1 SKIP / 0 FAIL` (`build/s9/gates_full32.log`, 4341 PASS / 0 FAIL / 11 SKIP alt kontrol), WSL FPC 3.2.2 `linux-x86_64` `108 PASS / 4 SKIP / 0 FAIL` (`build/s9/gates_wsl13.log`, taze çalışma dizini); Windows tek SKIP `pg_client_matrix` (gerçek PostgreSQL istemcisi yok); WSL SKIP'leri `pg_client_matrix`, `interop_external` (pyarrow yok), `fixtures_openssl`, `selftest_openssl` (OpenSSL DLL yolu verilmedi) — SKIP'ler PASS sayılmadı. Ara WSL logları (`gates_wsl11.log` eski artık dizin; `gates_wsl12.log` `repl_v3 d11` kilit zaman aşımı, aynı ikili 5 taze dizinde 270 PASS / 0 FAIL) silinmedi, tarihsel kayıttır. Makine okunur: `docs/finalization/gate_summary.csv` (112 satır, Windows koşusu) + `notrun_register.csv` (9 satır). Önceki Win32 3.2.2 / Win64 3.2.2 / WSL tur 6 / tur 10 / `7feddd3` sayıları bu HEAD'de yeniden koşulmadı (tarihseldir).
> **SKILL25 range DELETE/UPDATE (`write_gates`, 1 ısınma + 30 tekrar, `PROFILE_MATCH=yes`, `ERRORS=0`, Windows FPC 3.2.4 i386, Python 3.14.0, SQLite 3.50.4; ölçüm HEAD `da4f3e3`, sonrasında `239e471` yalnız `wal_limit` güvenlik düzeltmesi — ölçümler yeniden koşulmadı):** p50 VDB/SQLite oranı — Profil A (`DurableOnFlush=1` ↔ WAL+FULL): bulk 100K 2,467x, bulk 1M 2,889x, autocommit 10K 1,043x, autocommit 100K 1,081x, point_delete 1,077x, range_delete_500 1,489x, range_delete_10k 2,417x, range_delete_100k 2,566x, update_10k 2,259x, update_100k 2,558x (10/10 ≤3x PASS); Profil B (`DurableOnFlush=0` ↔ WAL+NORMAL): 2,417x, 2,856x, 2,790x, 2,378x, 2,248x, 2,963x, 2,892x, 2,549x, 2,544x, 2,653x (10/10 ≤3x PASS). Nihai ≤1,25x hedefi FAIL (0/10, oranlar ~1,49x–2,96x); Profil A p95/p99 `range_delete_10k` 4,158x/3,400x ve `update_100k` 3,545x/3,689x >3x. Karar: **`FAIL — WRITE PERFORMANCE STILL BLOCKING`** (ilk zorunlu ≤3x p50 kapısı ayrıca PASS). Çıktılar `build/s9/skill25_base_A/`, `skill25_base_B/` (baseline `bd09b6a`), `skill25_final_A/`, `skill25_final_B/`; ayrıntı `docs/finalization/SKILL25_RANGE_DML_REPORT.md`. Doğruluk: `tests/skill25_dml` 78 PASS / 0 FAIL (`build/s9/s25dml_run.log`, HEAD `da4f3e3`), WSL 14 zorunlu regresyon 14/14 PASS (`build/s9/s25_regs1.log`); `wal_limit` 25 PASS / 0 FAIL (`239e471`). Adalet sınırları: VDB `CheckpointBytes=8 MB` otomatik checkpoint vs SQLite WAL checkpoint zamanlaması birebir aynı değil; VDB WAL byte süreç içi sayaçla ölçülmedi (NOT-RUN), `wal_bytes` commit sonrası 0 raporlanır; `TPkOrdCache` prefill'de dolar; SQLite tarafı Python `sqlite3` `cur.execute`/commit süresidir. H31 geri alındı.
> **Son değişiklikler:** `0fb4bd3` (flat batch write-set), `bd09b6a` (page-local UPDATE doğruluk, CRC seal `InstallPage`, 100K gates), `da4f3e3` (`FreeEmptyPages` FindFrame yeniden okuma + `BatchDeleteWithOld` tek geçiş tombstone), `239e471` (`AddPending` LSN yükseltmesinde `PageSeal`; `wal_limit` kurtarma sonrası CRC hatası düzeldi). `docs/finalization/SKILL25_RANGE_DML_REPORT.md` bu HEAD'de eklenen SKILL25 teslim raporudur.

# VDB V3 - Hizlandirilmis Dayaniklilik Raporu (SKILL8)

Tarih: 2026-11-25
Kapsam: hizlandirilmis dayaniklilik kapilari (crash, islem, freelist, kirli
cerceve, fazli soak)
Platform: Windows (i386-win32, fpc 3.2.4)
Baz alinan surum: HEAD `ea535ce` (= `origin/main`)

## 1. Ozet (durust)

Kisa ve orta vadeli kapilar YESIL, tek uzun sureli kapi KIRMIZI:

| Kapi | Kapsam | Sonuc | Kanit |
|---|---|---|---|
| Tam kapi seti | 72 kapi | 68 PASS / 4 SKIP / 0 FAIL | `build/gates15.log` |
| Crash stress | 100 zorla sonlandirma | 101 PASS / 0 FAIL | `build/c100.log` |
| Islem stress | 1000 islem dongusu | 34 PASS / 0 FAIL | `build/tx1000.log` |
| Freelist repro | 1200/1500/4000 tur | fark=0, cift kayit=0 | `build/f30.log`, `build/f31.log`, `build/f33.log` |
| Kirli cerceve | 5 kontrol | 5 PASS / 0 FAIL | `build/dr_fix2.log` |
| Fazli soak | 900 s (kisaltilmis) | **FAIL** (T2/T4/T6/T7) | `build/soakS.log`, `build/soakH900.log` |
| Fazli soak | 7200 s (planlanan) | **FAIL** (concurrency fazi) | `build/soak2h.log` |

**Sonuc: urun "tam dayanikli" ILAN EDILMEZ.** Coklu yazici ile calisan uzun
sureli is yuku altinda freelist tutarsizligi olusmaktadir. Bu kusur bu
calismada DUZELTILMEDI (bkz. bolum 5).

## 2. Yontem

- Tum kosular saf `fpc` ile derlenen native ikililerle yapildi; harici DLL,
  veritabani motoru veya ucuncu taraf bagimlilik YOKTUR.
- Kosular SERI yapildi (ayni anda tek olcum); paralel olcum yoktur.
- Surecler arasi yarisa karsi her test kendi izole gecici dizininde kosar;
  kullanicinin gercek veritabani dosyalarina dokunulmaz.
- Olcumler `GetTickCount` tabanlidir (mikrosaniye); tek makine, tek disk.

## 3. Kapilarin ayrintisi

### 3.1 Tam kapi seti

`tests/run_gates.sh` ile 72 kapi derlenip kosuldu: 68 PASS, 4 SKIP, 0 FAIL
(`SUITE_EXIT=0`). SKIP nedenleri ortam eksikligidir, kapi hatasi degildir:

- `pg_client_matrix`: gercek PostgreSQL istemcisi bulunamadi.
- `fixtures_openssl`, `selftest_openssl`, `tls_client`: `VDB_CRYPTO_DLL`
  tanimli degil.

SKIP edilen kapilar PASS SAYILMAZ; bu dort kapi bu raporda dogrulanmamis
kabul edilir.

### 3.2 Crash recovery stress

`tests/crash_stress` 100 dongu: 60 commit oncesi, 20 commit sonrasi, 20
checkpoint icinde sonlandirma. Her dongude kurtarma sonrasi anahtar sayisi
beklenen ile ayni (30/30), `Verify` temiz, dosya yeniden yazilabilir.
Ayrintili rapor: `CRASH_RECOVERY_STRESS_REPORT.md`.

### 3.3 Islem stress

`tests/tx_stress` 1000 dongu: atomiklik, izolasyon, PK ihlali, ifade hatasi,
cakisma. 34 PASS / 0 FAIL; commit p50 = 1275 us, p95 = 1855 us,
max = 3434 us; rollback p50 = 187 us; izolasyon ihlali = 0.
Ayrintili rapor: `TRANSACTION_STRESS_REPORT.md`.

### 3.4 Freelist repro (iki oturum)

Iki oturumlu silme/ekleme dongusu: 1200, 1500 ve tek oturumlu 4000 tur.
Tumunde `fark=0`, `KUME_FARKI` 0/0, `CIFT_KAYIT n=0`, `canli_hucre=0`,
`VERIFY` temiz.

NOT: Ayni repro HEAD uzerinde de temiz gecmektedir. Yani bu test, incelenen
kusurlar icin AYIRT EDICI bir kapi degildir; yalniz regresyon nobetcisidir.

### 3.5 Kirli cerceve kapisi

`tests/dirty_refresh`: A oturumu flush etmeden commit eder (cerceve kirli
kalir), B oturumu ayni sayfayi silip diske indirir, A tam tazeleme yapip
ayni sayfaya yazar. Beklenen: B'nin silmesi geri gelmez. Sonuc 5/5 PASS.
Bu kapinin once/sonra ayrimi uretilemedigi icin kapi "mevcut davranisi
kilitler", "duzeltmeyi kanitlar" diye sunulmaz.

### 3.6 Fazli soak (KIRMIZI)

Iki asamali dogrulama yapildi:

1. 7200 s planli kosu (`build/soak2h.log`) concurrency fazinda 3 hata verdi
   (freelist tutarsizligi, yazma sayfasi okunamadi, WAL kimligi
   dogrulanamadi) ve durduruldu.
2. Ayni kusurun kaynagini ayirmak icin 900 s'lik kisaltilmis kosu iki kez
   yapildi: guncel agac (`build/soakS.log`) ve HEAD (`build/soakH900.log`).

Sonuclar:

```
GUNCEL AGAC (900 s):
FAIL T2 eszamanli is parcacigi 0 - freelist bozuk: freelist trunk sihirli
     sayisi bozuk
FAIL T2 eszamanli is parcacigi 1 - yazma sayfasi okunamadi
FAIL T4 hizli=1616 tarama=2865 distinct=2865
FAIL T6 once=1616 sonra=2865
FAIL T7 once=1186703 sonra=1193006
SOAK_EXIT=217

HEAD (900 s):
FAIL T2 eszamanli is parcacigi 0 - freelist bozuk: freelist trunk sihirli
     sayisi bozuk
FAIL T2 eszamanli is parcacigi 1 - freelist bozuk: freelist trunk sihirli
     sayisi bozuk
FAIL T2 eszamanli is parcacigi 2 - WAL veritabani kimligi dogrulanamadi
PASS T4 hizli=3189 tarama=3189 distinct=3189
PASS T6 once=3189 sonra=3189
PASS T7 once=1419136 sonra=1419136
SOAK_EXIT=217
```

Yorum:

- Freelist bozulmasi **HEAD'de de vardir**; bu calismada eklenen
  degisikliklerin urunu degildir.
- Guncel agacta satir sayisinin tutarsiz olmasi (1616 / 2865) bu turda
  denenen `LoadMeta` monoton degisikliginin etkisidir; degisiklik geri
  alinmistir (bkz. bolum 5).
- Hicbir asamada "veri kaybi yok" denmez. Kanit veritabani dosyasi
  (`build/soak_fail_evidence/tmp/`) `vdbcheck --full` ile TEMIZ cikti
  (`sayfa=50 serbest=0 heap=49 tasma=0 trunk=0 anahtar=4600`), yani
  bozulma kalici dosyada degil, calisma zamani bellekteki freelist
  gorunumundedir. Bu, cift tahsis riski demektir ve veri kaybi riski
  olarak raporlanir.

## 4. Denenen ve geri alinan sertlestirmeler

Bu turda iki kod degisikligi denendi; ikisi de geri alindi. Agac, davranis
olarak HEAD ile aynidir; kalan fark yalnizca aciklayici yorumlardir.

### 4.1 `DropCacheAll` (tam tazelemede kirli cerceveleri de at)

- Motivasyon: tam tazeleme yolunda `DropCache` kirli cerceveleri tutuyor;
  bu oturumun eski imaji, dosyadaki daha yeni imajin uzerine yazilabiliyor.
- Denendi: `tests/dirty_refresh` 5/5 PASS verdi.
- Ancak tam kapi setinde `bench_report` kapisi kirmizi oldu
  (`gates14`): "sema yazimi reddedildi: diskteki 4 tablodan 1 tanesi
  listeden kayboldu (lc)". Kok neden: sema katmani store tazelemesinden
  haberdar edilmiyor; tazeleme sonrasi diskte 4 tablo, bellekte 3 tablo
  kalinca DDL reddediliyor.
- Geri alindi. Guvenli cozum sema tazeleme mimarisi gerektirir; bu
  calismanin kapsami disindadir.

### 4.2 `LoadMeta` monoton sayfa sayaci

- Motivasyon: tazeleme sirasinda sayfa sayacinin geri dusmesi ve ayni
  sayfanin yeniden tahsisi.
- Denendi: hedeflenen kusur hicbir kosuda deterministik olarak
  uretilemedi (HEAD de temiz gecti).
- Buna karsilik coklu yazici soak'unda satir sayisi tutarsizligini
  KOTULESTIRDI (guncel agac T4/T6/T7 FAIL, HEAD PASS). Nedeni: sayfa
  sayaci yerelden, freelist basi ise bayat diskten okunuyor; meta tek
  tutarli anlik goruntuden gelmiyor.
- Geri alindi.

## 5. Bilinen sinirlar (acik)

1. **Coklu yazici freelist tutarsizligi (ACIK, onceden mevcut).** Uzun
   sureli es zamanli yazma yukunde `freelist trunk sihirli sayisi bozuk`
   ve `sayfa N serbest listede ama M canli hucre tasiyor` hatalari olusuyor.
   HEAD'de de tekrarlanir. Duzeltilmedi.
2. **Sema tazeleme boslugu (ACIK, onceden mevcut).** Ikinci bir oturum
   tablo yaratip kapandiktan sonra birinci oturum DDL yazarsa, sema kaydi
   bayat onbellekten okunup yeni tablo semadan dusurulebilir. `DropCacheAll`
   bu durumu gorunur kiliyor ama sema katmani tazelenmedigi icin cozmuyor.
3. **Kirli cerceve yolu.** Tam tazelemede kirli cerceve korunur; WAL
   kurtarma cogu durumda daha yeni imaji geri kurar (`dirty_refresh` 5/5
   PASS), ancak WAL'de kurtarilacak kare kalmadiginda koruma yoktur.
4. Kapsam disi: isletim sistemi cokmesi, guc kesintisi, disk denetim hatasi
   (bit rot), 2 saatten uzun soak, 24 saatlik dayaniklilik iddiasi, cok
   buyuk veri hacminde kurtarma suresi.

## 6. Tekrar uretme

```
build\bfre.cmd
build\tfre\freelist_repro.exe seq

build\bdr.cmd
build\tdr\dirty_refresh.exe

build\bcrash.cmd
build\tcrash\crash_stress.exe 100

build\btx.cmd
build\ttx\tx_stress.exe 1000

build\bsoak.cmd
build\tsoak\soak_phased.exe            (mod: phased, VDB_PHASED_SECONDS)

C:\PROGRA~1\Git\bin\bash.exe build\sg15.sh   (tam kapi seti)
```

Sayilarin ham kaynagi `build/` altindaki loglardir; bu dizin surum
kontrolune DAHIL EDILMEZ.

---

## SKILL23 §4 — Hızlandırılmış/Fazlı Dayanıklılık Turu (2026-12-17, HEAD `471bc068d3dff42ec4700bb74bd884c05956150b`)

> Yukarıdaki SKILL8 dönemi (HEAD `ea535ce`) raporu tarihsel kayıttır; o dönemde
> fazlı soak KIRMIZI'ydı. Bu bölüm, sonraki sertleştirmelerden sonra aynı
> `tests/soak_phased` aracıyla koşulan güncel sonuçları özetler.

### 4.1 Fazlı soak geçmişi → güncel durum

| Dönem | HEAD | Süre | Sonuç | Kanıt |
|---|---|---|---|---|
| SKILL8 | `ea535ce` | 900 s | FAIL (T2/T4/T6/T7, freelist) | `build/soakS.log`, `build/soakH900.log` |
| SKILL8 | `ea535ce` | 7200 s | FAIL (concurrency) | `build/soak2h.log` |
| SKILL23 ara | `3834f5a` | 900 s (15 dk) | **12 PASS, 0 FAIL** | `build/s9/soak900g/run.log` |
| SKILL23 son | `471bc06` | 3600 s (1 saat) | **12 PASS, 0 FAIL** | `build/s9/soak3600a/run.log` |
| SKILL23 | — | 6h / 24h | **NOT-RUN** | — |

SKILL8'de görülen çoklu yazıcı freelist tutarsızlığı ve fazlı soak hataları, aradaki
düzeltme turlarından (freelist kök neden, çoklu yazıcı regresyonu, WAL açılış
yarışı `471bc06` vb.) sonra güncel kodda tekrarlanmadı: 900 s ve 3600 s koşuların
ikisinde de T2 eşzamanlı iş parçacıkları `hata=0` ile tamamlandı ve T9 VERIFY temiz
çıktı. Bu, "freelist sınıfı hatalar bu iki koşuda görülmedi" demektir; 6h/24h
koşulmadan daha uzun süreli iddia kurulamaz.

### 4.2 1 saat koşusunun özeti (ayrıntı: `SOAK_TEST_REPORT.md` §4)

- `soak_phased.exe phased`, `VDB_PHASED_SECONDS=3600`, `DurableOnFlush=1`,
  FPC 3.2.4 i386, Windows 11, HEAD `471bc06`.
- 12 PASS / 0 FAIL; 360 örnek; `TOPLAM_OPS=664249`, `HATA=0`, `RET=33769`.
- Son VERIFY: sayfa=7416, serbest=0, heap=7415, taşma=0, trunk=0, anahtar=786704,
  lsn=3230825.
- Kaynak eğilimi: handle 139..167 (sabit bant), thread 1..4 (sonda 1), WAL tepe
  8,34 MB (tavan 64 MiB), RSS 14 MB → 89 MB (canlı satır 2000 → 786.702 büyüdüğü
  için; sabit yük sızıntı kanıtı değil).

### 4.3 Dürüst sınırlar

- 6 saat ve 24 saat soak NOT-RUN; "24 saat stabil" denmez.
- 1 saatlik koşu yavaş sızan kaynakları (heap, handle, sayfa önbelleği parçalanması)
  kesin olarak dışlamaz.
- SKILL8 raporundaki diğer açık notlar (tam tazelemede kirli çerçeve yolu, sema
  tazeleme boşluğu) bu turda yeniden sınanmadı; `OPEN_ISSUES.md` güncel bölümüne
  bakılır.
