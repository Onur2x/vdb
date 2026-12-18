> **Reviewed HEAD:** `087fe5e6cfe87560949a7db6a4b9e721d08fc40c` (2026-12-18)
> **Güncel tam süit (tur 3, kaynak `87dd77d`; motor kodu sonrasında değişmedi — yalnız bağımsız `bench_10m` testi eklendi, 112 kapı listesi sabit):** 112 kapı → Windows FPC 3.2.4 i386 `111 PASS / 1 SKIP / 0 FAIL` (`build/s9/gates_full30.log`), Windows FPC 3.2.2 i386 `111 PASS / 1 SKIP / 0 FAIL` (`build/s9/gates_win322d.log`), Win64 FPC 3.2.2 `x86_64-win64` `111 PASS / 1 SKIP / 0 FAIL` (`build/s9/gates_win64d.log`), WSL FPC 3.2.2 `linux-x86_64` `108 PASS / 4 SKIP / 0 FAIL` (`build/s9/gates_wsl6.log`); 4341 PASS / 0 FAIL / 11 SKIP alt kontrol; tek SKIP nedeni `pg_client_matrix` (gerçek PostgreSQL istemcisi yok); WSL SKIP'leri `pg_client_matrix`, `interop_external` (pyarrow yok), `fixtures_openssl`, `selftest_openssl` (OpenSSL DLL yolu verilmedi). Makine okunur: `docs/finalization/gate_summary.csv` (112 satır) + `notrun_register.csv` (9 satır).
> **10M odaklı 64-bit test seti (`087fe5e`, `tests/bench_10m/bench_10m.lpr`):** Win64 FPC 3.2.2 `ppcx64` `x86_64-win64`, `B10M_10000000_r4` (C: çalışma dizini, `DurableOnFlush=0`, varsayılan 64 MB WAL): 310 s, **13 PASS / 0 FAIL**, RC=0; 10M toplu INSERT 67,68 s, ikincil indeks 30,00 s, bileşik indeks 32,27 s, nokta p50 58 µs, range p50 47,5 ms (1 uç tarama 8,755 s), COUNT(*) 3,35 s, GROUP BY 4,55 s, aggregate JOIN 25,37 s, UPDATE 1.000 satır 7,95 s, DELETE 100 satır 12,51 s, yedek 515.141.632 bayt/3,09 s, restore 7,60 s, recovery_open 7,82 s; RSS 4.812.259.328, tepe 6.469.918.720. `B10M_10000000_r1` (D: disk doldu, WAL yazma hatası) ve `r2` (RC=127 path) kanıtı korunur; `r3` sıralanmamış yüzdelik nedeniyle `r4` ile değiştirildi (tarihsel). **10M tam 42 fazlı SQLite karşılaştırmalı benchmark NOT-RUN.**
> **Aggregate JOIN 2M tavanı düzeltmesi (`87dd77d`):** `VDbExecutor.pas` `TryJoinAgg`/`EmitMatch` 2M eşleşme tavanı yalnız non-aggregate yolda kalır (aggregate satır materyalize etmez); sayaçlar Int64. Kırmızı `build/s9/lim_red_join` 28 PASS/3 FAIL (`L9a/L9c/L9e` `ecLimit JOIN sonucu cok buyuk`), yeşil `build/s9/lim_green` 31 PASS/0 FAIL (`L9a/L9c=2000100`, `L9b/L9d=ecLimit`, `L9e=0`).
> **Win64 büyük veri (`87dd77d` + `bench_scale` `VDB_BENCH_WAL_MAX_BYTES`):** FPC 3.2.2 `ppcx64` `x86_64-win64`; `B64_2000000_wal1g_r2` (63 s) ve `B64_5000000_wal1g_r2` (170 s), profil B (`DurableOnFlush=0` ↔ SQLite `synchronous=NORMAL`), `VDB_BENCH_WAL_MAX_BYTES=1 GiB` açıkça ayarlı: 42 faz, 11 PASS/0 FAIL, 13/13 doğruluk kontrolü iki motorda eşit, S7 4.999.500, S8 50/0, S8b doğru, S9 toplam=81.400 yanlış=0. 5M: RSS 2.514.391.040, tepe 4.245.078.016. Varsayılan 64 MB WAL tavanı tek büyük UPDATE'te yetmedi (`B64_2000000_r1`/`B64_5000000_r1` 14 fazda `WAL boyu siniri asildi` NOT-RUN kanıtı korunur).
> **32/64-bit denetimi tur 2 (`0b7aed3`):** Önceki kanıt korunur (WAL tampon sert tavanı, `InstallPage` `VDB_MAX_PAGES`, `NextLSN` sarma, `VDbIdxFile` 2 GB, `VDbUndo` Int64, Arrow/Events/Replication/ChangeLog sınırları; WSL Valgrind 11 hedef `build/s9/valgrind4/` 0 hata, 0 definitely lost).
> **SKILL23 turları ek kanıtlar:** 15 dk soak `build/s9/soak900g` (HEAD `3834f5a`) 12 PASS/0 FAIL; 1 saat soak `build/s9/soak3600a` (HEAD `471bc06`) 12 PASS/0 FAIL; WSL Valgrind Memcheck 11 hedef `build/s9/valgrind4/` 0 hata, 0 definitely lost; heaptrc 12 hedef (`build/s9/heaptrc/`); benchmark/SQLite A/B `bench_new`, `bench_extra_out`, `bench_workloads` (HEAD `471bc06`); 6h/24h soak, 10M tam benchmark, gerçek PostgreSQL, ARM/macOS/BSD, 32-bit Linux/big-endian NOT-RUN (`notrun_register.csv`).
> **STALE:** Bu belgenin aşağıdaki eski tarihli/SHA'lı bölümleri tarihsel kayıttır; güncel durum bu blokta ve sona eklenen SKILL23 bölümlerindendir.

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
