> **Reviewed HEAD:** `087fe5e6cfe87560949a7db6a4b9e721d08fc40c` (2026-12-18)
> **Güncel tam süit (tur 3, kaynak `87dd77d`; motor kodu sonrasında değişmedi — yalnız bağımsız `bench_10m` testi eklendi, 112 kapı listesi sabit):** 112 kapı → Windows FPC 3.2.4 i386 `111 PASS / 1 SKIP / 0 FAIL` (`build/s9/gates_full30.log`), Windows FPC 3.2.2 i386 `111 PASS / 1 SKIP / 0 FAIL` (`build/s9/gates_win322d.log`), Win64 FPC 3.2.2 `x86_64-win64` `111 PASS / 1 SKIP / 0 FAIL` (`build/s9/gates_win64d.log`), WSL FPC 3.2.2 `linux-x86_64` `108 PASS / 4 SKIP / 0 FAIL` (`build/s9/gates_wsl6.log`); 4341 PASS / 0 FAIL / 11 SKIP alt kontrol; tek SKIP nedeni `pg_client_matrix` (gerçek PostgreSQL istemcisi yok); WSL SKIP'leri `pg_client_matrix`, `interop_external` (pyarrow yok), `fixtures_openssl`, `selftest_openssl` (OpenSSL DLL yolu verilmedi). Makine okunur: `docs/finalization/gate_summary.csv` (112 satır) + `notrun_register.csv` (9 satır).
> **10M odaklı 64-bit test seti (`087fe5e`, `tests/bench_10m/bench_10m.lpr`):** Win64 FPC 3.2.2 `ppcx64` `x86_64-win64`, `B10M_10000000_r4` (C: çalışma dizini, `DurableOnFlush=0`, varsayılan 64 MB WAL): 310 s, **13 PASS / 0 FAIL**, RC=0; 10M toplu INSERT 67,68 s, ikincil indeks 30,00 s, bileşik indeks 32,27 s, nokta p50 58 µs, range p50 47,5 ms (1 uç tarama 8,755 s), COUNT(*) 3,35 s, GROUP BY 4,55 s, aggregate JOIN 25,37 s, UPDATE 1.000 satır 7,95 s, DELETE 100 satır 12,51 s, yedek 515.141.632 bayt/3,09 s, restore 7,60 s, recovery_open 7,82 s; RSS 4.812.259.328, tepe 6.469.918.720. `B10M_10000000_r1` (D: disk doldu, WAL yazma hatası) ve `r2` (RC=127 path) kanıtı korunur; `r3` sıralanmamış yüzdelik nedeniyle `r4` ile değiştirildi (tarihsel). **10M tam 42 fazlı SQLite karşılaştırmalı benchmark NOT-RUN.**
> **Aggregate JOIN 2M tavanı düzeltmesi (`87dd77d`):** `VDbExecutor.pas` `TryJoinAgg`/`EmitMatch` 2M eşleşme tavanı yalnız non-aggregate yolda kalır (aggregate satır materyalize etmez); sayaçlar Int64. Kırmızı `build/s9/lim_red_join` 28 PASS/3 FAIL (`L9a/L9c/L9e` `ecLimit JOIN sonucu cok buyuk`), yeşil `build/s9/lim_green` 31 PASS/0 FAIL (`L9a/L9c=2000100`, `L9b/L9d=ecLimit`, `L9e=0`).
> **Win64 büyük veri (`87dd77d` + `bench_scale` `VDB_BENCH_WAL_MAX_BYTES`):** FPC 3.2.2 `ppcx64` `x86_64-win64`; `B64_2000000_wal1g_r2` (63 s) ve `B64_5000000_wal1g_r2` (170 s), profil B (`DurableOnFlush=0` ↔ SQLite `synchronous=NORMAL`), `VDB_BENCH_WAL_MAX_BYTES=1 GiB` açıkça ayarlı: 42 faz, 11 PASS/0 FAIL, 13/13 doğruluk kontrolü iki motorda eşit, S7 4.999.500, S8 50/0, S8b doğru, S9 toplam=81.400 yanlış=0. 5M: RSS 2.514.391.040, tepe 4.245.078.016. Varsayılan 64 MB WAL tavanı tek büyük UPDATE'te yetmedi (`B64_2000000_r1`/`B64_5000000_r1` 14 fazda `WAL boyu siniri asildi` NOT-RUN kanıtı korunur).
> **32/64-bit denetimi tur 2 (`0b7aed3`):** Önceki kanıt korunur (WAL tampon sert tavanı, `InstallPage` `VDB_MAX_PAGES`, `NextLSN` sarma, `VDbIdxFile` 2 GB, `VDbUndo` Int64, Arrow/Events/Replication/ChangeLog sınırları; WSL Valgrind 11 hedef `build/s9/valgrind4/` 0 hata, 0 definitely lost).
> **SKILL23 turları ek kanıtlar:** 15 dk soak `build/s9/soak900g` (HEAD `3834f5a`) 12 PASS/0 FAIL; 1 saat soak `build/s9/soak3600a` (HEAD `471bc06`) 12 PASS/0 FAIL; WSL Valgrind Memcheck 11 hedef `build/s9/valgrind4/` 0 hata, 0 definitely lost; heaptrc 12 hedef (`build/s9/heaptrc/`); benchmark/SQLite A/B `bench_new`, `bench_extra_out`, `bench_workloads` (HEAD `471bc06`); 6h/24h soak, 10M tam benchmark, gerçek PostgreSQL, ARM/macOS/BSD, 32-bit Linux/big-endian NOT-RUN (`notrun_register.csv`).
> **STALE:** Bu belgenin aşağıdaki eski tarihli/SHA'lı bölümleri tarihsel kayıttır; güncel durum bu blokta ve sona eklenen SKILL23 bölümlerindendir.

# VDB V3 - Soak Kapi Denetimi ve SKILL9 Bulgu Ozeti

Tarih: 2026-11-27
Kapsam: SKILL9 kabul kriterleri, tam kapi suite'i ve uzun soak kosulari
Platform: Windows (i386-win32, fpc 3.2.4). Linux kosulari bu raporda YOKTUR.

## 1. Amac

SKILL9'un dort incelemesinin (dirty frame / tam yenileme, freelist uyelik
indeksi, deterministik regresyon testi, soak testinin kendi dogrulugu)
kapandigini kanitlamak ve her bulgu icin kok neden -> duzeltme -> test ->
sonuc zincirini kaydetmek. SKIP ve NOT-RUN satirlari PASS sayilmaz.

## 2. Bulgu listesi (ozet)

| # | Bulgu | Dosya / metot | Kapi | Sonuc |
|---|-------|---------------|------|-------|
| F1 | Cift sayfa tahsisi (freelist kok nedeni) | VDbPageStore.LoadMeta/SaveMeta/FreeIndex* | freelist_repro, freelist_multiwriter | PASS |
| F2 | Kirli cerceve tam yenilemede korunuyordu | VDbPageStore.DropCacheForFullRefresh, VDbPageEngine.StoreRefreshed | dirty_refresh, freelist_multiwriter | PASS |
| F3 | Sema katalogu tazelemede bosaliyordu ('tablo yok') | VDbTable.LoadSchema | freelist_multiwriter thr/proc | PASS |
| F4 | Otomatik commit'te tek satirlik INSERT atomik degildi | VDbExecutor.ExecFastLiteralInsert / ExecFastParamInsert | freelist_multiwriter (V5/V6) | PASS |
| F5 | Sema tazeleme RBAC/RLS koleksiyonlarini temizlemiyordu | VDbTable.LoadSchema | sql_authorization | PASS |
| F6 | Acilista bayat sayfa (gorunum LSN tabani) | VDbPageEngine.Open | bench_scale | PASS |
| F7 | bench_scale gecici ret siniflandirmasi eksikti | tests/bench_scale (TWriteWorker) | bench_scale | PASS |
| F8 | Soak testinde hata sayaci final karara bagli degildi | tests/soak_phased | soak_phased W5/T10/W2 | PASS |
| F9 | Bayat WAL imaji DAHA YENI temiz cercevenin uzerine kuruluyordu (sessiz satir kaybi) | VDbPageStore.InstallPage | stale_image_guard, soak_phased W3 | PASS |
| F10 | Yazar rezervasyonu islem BASINDA bloklayinca ayni surecte iki yazma oturumu kilitleniyordu (Fix 9d gerilemesi) | VDbBackendV3.BeginBatch/CommitBatch | serializable_tx S1..S20, soak_phased | PASS |

Ayrintili kok neden analizleri: `FREELIST_ROOT_CAUSE.md` (F1),
`DIRTY_FRAME_REFRESH_FIX.md` (F2, F3, F5, F6),
`MULTI_WRITER_REGRESSION.md` (F1 regresyon kapisi, F4).

## 3. F1 - Freelist cift tahsisi

- Kok neden: `LoadMeta` disk meta sayfasini KOSULSUZ benimsiyordu; WAL ile
  commit eden oturumun bellekteki `FPageCount` degeri ilerlemisken disk
  basligi geride kaliyor, tazeleme sayaci geriletiyor ve `ExtendFile` ayni
  sayfayi ikinci kez dagitiyordu.
- Onceki davranis: `ALLOCBAD p=26 live=2` tek kosuda 16 kez.
- Yeni davranis: disk meta yalniz `diskLsn >= FLSN` ise BIR BUTUN benimsenir;
  `SaveMeta` kosulu `diskLsn > FLSN`; freelist indeksi era denetimli
  (`FFreeEra` / `FFreeIndexEra`, `FreeIndexInvalidate/Valid/Ensure`).
- Test: `tests/freelist_repro`, `tests/freelist_multiwriter` (V2/V3/V4).
- Komut: `build\s9\freelist_multiwriter\freelist_multiwriter.exe seq|thr|proc`
- Sonuc: PASS. `seq` 56/0, `thr` 6/0, `proc` 7/0; 28/28 tekrar temiz.
- Kalan risk: kural LSN karsilastirmasina dayanir; WAL'in elle silinmesi
  ayri bir ariza sinifidir (bu raporda incelenmedi). Era denetimi surec
  bellegi icindedir, surecler arasi tutarlilik LSN ile saglanir.

## 4. F2 - Kirli cerceve / tam yenileme

- Kok neden: `DropCache` yalniz temiz cerceveleri atiyordu. Korunan kirli
  cerceve bir sonraki commit'te yeni LSN aldigi icin `StaleOnDisk` denetimi
  devre disi kaliyor, bayat imaj diske yazilabiliyordu.
- Onceki davranis: yabanci commit sonrasi bayat icerik yazma riski; tazeleme
  sonrasi sema katmani eski gorunumde kaliyordu.
- Yeni davranis: `DropCacheForFullRefresh` pinli veya `TxnMark = FTxnId`
  kirli cerceve varsa hata verir (fail-closed), aksi halde TUM cerceveler
  atilir; `StoreRefreshed` needFull yolunda Recover/SetLSN/SetViewLsn/
  InstallPending/FHeap.Open/FOnFullRefresh sirasi uygulanir.
- Test: `tests/dirty_refresh`, `tests/freelist_multiwriter` (R=6/10 bayat
  cerceve senaryosu), tam suite icindeki WAL/checkpoint kapilari.
- Sonuc: PASS (`tests/dirty_refresh` 5 PASS / 0 FAIL).
- Kalan risk: tam tazeleme pahalidir (tum onbellek dusurulur); dogruluk icin
  bilincli tercih.

## 5. F3 - Sema katalogunun tazelenmesi

- Kok neden: `LoadSchema` katalog sozluklerini `FKvB.Get` cagrisindan ONCE
  temizliyordu; `Get` 'mesgul' attiginda katalog bos kaliyor ve tum tablolar
  kaybolmus gibi gorunuyordu (`tablo yok: t`).
- Yeni davranis: once OKU sonra mutasyon; basarisizlikta snapshot geri
  kurulur; `bigFile` modunda okunamazsa `ecSchemaCorrupt` (fail-closed);
  gecici hatalar ('mesgul', `EVdbPageStale` cifti) sinirli retry (60 x 2 ms).
- Test: `tests/freelist_multiwriter` thr/proc, `tests/sql_authorization`.
- Sonuc: PASS ('tablo yok' hatasi 0).
- Kalan risk: retry siniri asilirsa hata acikca yukselir; sessiz varsayim yok.

## 6. F4 - Atomik olmayan tek satirlik INSERT

- Kok neden: hizli literal/parametreli INSERT yolu tek satirda batch
  acmiyordu; `PutPtr` otomatik commit dali satiri motora uyguluyor, ardindan
  `Flush` -> `FEng.Commit` yabanci commit gorunce hata atiyor, satir bellekte
  kaliyor ve yeniden deneme `duplicate PK` aliyordu.
- Onceki davranis: fazla/eksik satir (V5 `sayi=452 beklenen=450`,
  `sayi=401 beklenen=429`) ve kararsiz kapi (8 kosuda 4 FAIL).
- Yeni davranis: tek ve cok satir ayni atomik yolda (BeginBatch /
  CommitBatch / AbortBatch); hata yolunda motora hicbir sey uygulanmaz.
- Test: `tests/freelist_multiwriter` V5/V6 kapilari.
- Sonuc: PASS; duzeltme sonrasi 28/28 kosu temiz, `duplicate PK` 0.
- Kalan risk: kapi satir SAYISINI ve silinen kimlikleri dogrular; her satirin
  icerigini satir satir karsilastirmaz.

## 7. F5 - RBAC/RLS koleksiyonlari

- Kok neden: sema tazelemesinde `ParseLines` yeniden ayristiriyor, ancak
  yalniz `FTables`/`FById`/`FNextId` temizleniyordu; `FRlsOn.Add` ayni
  anahtari ikinci kez ekleyip `EListError: Duplicates not allowed in
  dictionary` atiyor, `FGrants`/`FPolicies` her tazelemede sisisiyordu.
- Onceki davranis: `sql_authorization` AU2/AU5/AU7 cevresinde 4 FAIL.
- Yeni davranis: `ParseLines` oncesi dort koleksiyon temizlenir; anlik
  goruntu alinir; hata yolunda geri kurulur; eski `schema.dat` ice aktarma
  yolu da temizler.
- Test: `tests/sql_authorization`.
- Sonuc: PASS (62 PASS / 0 FAIL).
- Kalan risk: yetki artimi (grant) davranisi tazelemede korunur; kapi bunu
  AU1..AU12 ile denetler.

## 8. F6 - Acilista bayat sayfa

- Kok neden: baska oturumun checkpoint'i sayfalari yazmis ama basligi
  ilerletmemisken `st.Commits = 0` ise FLSN eski kaliyor; heap taramasinin
  ilk okumasi bayat sayfa gorup oturum hic acilamiyordu.
- Onceki davranis: `bench_scale` S8'de `acilis: sayfa 56 bayat: disk LSN 734 >
  gorunum LSN 709`.
- Yeni davranis: acilista durabil LSN taban olarak alinir (`FDurableLsn`);
  durabil LSN altindaki sayfalar zaten fsync edilmis oldugu icin guvenli,
  ustundekiler hala `CheckFreshRead` ile reddedilir. GEVSETME degildir.
- Test: `tests/bench_scale` (S8 es zamanli yazici), `build/bsloop.sh 10`.
- Sonuc: PASS (10/10 kosu, 19 PASS / 0 FAIL).
- Kalan risk: `.gen` dosyasi bozulursa durabil LSN anlamsizlasir; bu durumda
  kurtarma fail-closed davranir.

## 9. F7 - bench_scale ret siniflandirmasi

- Kok neden: test yalniz 'mesgul'/'busy'/'onbellek tazelenemez' mesajlarini
  mesru ret sayiyordu. Motorun C-3 bayat-sayfa korumasi (`EVdbPageStale`) ve
  iyimser yazma cakismasi (`VerifyNoConflict`, ApplyBatch ONCESI) de
  reddeder ama veri yazmaz; bunlar SQLITE_BUSY ile ayni siniftir.
- Yeni davranis: ret kumesi = 'mesgul', 'busy', 'onbellek tazelenemez',
  ('bayat: disk lsn' VE 'onbellek tazelenmeli'), 'yazma cakismasi'. Ayrica
  `stage` etiketi (`acilis` -> `sema` -> `yazim`) ile hata asamasi raporlanir.
- Sonuc: PASS. bench_scale 19 PASS / 0 FAIL; tekrarli kosularda kararsizlik
  gorulmedi.
- Kalan risk: desen listesi mesaj metnine baglidir; motor mesaji degisirse
  test bunu FAIL olarak gosterir (maskeleme yok, dogru yon).

## 10. F8 - Soak testinin kendi dogrulugu

- Kok neden: `GTotalErrs` sayaci artiriliyor ancak final PASS/FAIL kapisina
  baglanmiyordu; hata olsa bile test PASS gorunebiliyordu.
- Yeni davranis: `T10 toplam islem hatasi sifir` (phased) ve `W5 toplam
  islem hatasi sifir` (write) kapilari eklendi; `W1` her yazici thread'ini
  ayri raporlar; `W2` planlanan surenin tamamlanmasini zorunlu kilar (erken
  sonlanma FAIL); `W4` VERIFY ve sayim sonucu karara dahildir.
- Retry sinifi yalniz beklenen mesgul/kilit reddidir; freelist, WAL, CRC,
  sayfa okuma ve veri butunlugu hatalari asla retry sayilmaz.
- Test: `tests/soak_phased` (modlar `quick`, `phased`, `write`).
- Sonuc: bu raporun 11. bolumundeki soak kosulari.

## 10A. F9 - Bayat WAL imaji temiz cerceve uzerine (Fix 9n)

- Olculen belirti (`soak_phased write`, 60 s, tek yazici): yazici 97934
  satir commit etti, taze salt-okunur oturum 97898 satir gordu. 36 satir
  (tek sayfa) ARADAN kayboldu; en son satir yerindeydi. Onceki kosularda
  ayni ariza `EVdbHeap: sayfa N taninmiyor (ne VDbPage ne trunk) - acilis
  taramasi` olarak da gorundu.
- Kok neden: `InstallPage` yerlesik cerceve dalinda eski kural YALNIZ kirli
  cerceveyi LSN ile koruyordu; temiz cerceve "her imajla degistirilebilir"
  sayiliyordu. WAL govdesi budanmadiginda (baslik LSN geride, olculdu:
  `header=100542 written=101548`) ayni sayfanin ESKI imaji, diskten gelen
  DAHA YENI imaji tasiyan temiz cercevenin uzerine kuruluyor, cerceve
  kirli isaretleniyor ve `Flush` ile diske yaziliyordu. Bu, iki LSN
  arasindaki commit'lerin satirlarini sayfa duzeyinde geri sarar.
- Yeni davranis: sayfa LSN'i MONOTONDUR. Gecerli iki VDbPage imajindan
  KUCUK LSN'li gelen imaj her zaman atilir (yerlesik imaj korunur); buyuk
  LSN'li imaj kabul edilir. Kural meta sayfa (`VDB_HDR_PAGE`) icin
  uygulanmaz; meta benimseme kurallari ayridir. Kosul:
  `(PageNo <> VDB_HDR_PAGE) and IsVdbPageImage(P) and`
  `IsVdbPageImage(frame) and (PageHdr(P)^.LSN <= PageHdr(frame)^.LSN)`.
- Test (deterministik, milisaniyeler): `tests/stale_image_guard`.
  - Temiz yerlesik cerceveye DAHA ESKI imaj -> atilir (icerik korunur).
  - Ayni durumda Flush + yeniden acilis -> eski imaj geri gelmez.
  - DAHA YENI imaj -> kabul edilir.
  - Yerlesik olmayan yol (DropCache sonrasi): diskteki daha yeni imaj
    `StaleOnDisk` ile korunur; yeniden acilis tutarli.
  - Sonuc: 8 PASS / 0 FAIL (`build/sig1.sh`, RC=0).
- Uzun kosu kaniti: `build/wtloop.sh 6` -> 12/12 kosu, her kosu
  `5 PASS, 0 FAIL`, toplam fail=0. Duzeltme oncesi ayni dongu 10 PASS /
  2 FAIL idi (biri 36 satirlik kayip, digeri 'sayfa taninmiyor').
- Kalan risk: kural sayfa LSN'ine dayanir; LSN damgasi bozulmus bir imaj
  (CRC gecse bile) yanlis siraya sokabilir. `PageCrcCalc` denetimi ve
  `StaleOnDisk` disk tarafinda bunu ayrica dogrular. Tam tazeleme hala
  pahalidir (tum onbellek dusurulur); bu bilincli bir dogruluk tercihidir.

## 10B. F10 - Yazar rezervasyonunun zamani (Fix 9d -> Fix 9o)

- Olculen gerileme: Fix 9d rezervasyonu `BeginBatch` icinde BLOKLAYARAK
  aliyordu. Ayni surecte iki yazilabilir backend acan `serializable_tx`
  kapisi A0'da `veritabani mesgul: yazar rezervasyonu alinamadi` ile
  cokuyordu (temiz HEAD: 28 PASS / 0 FAIL; Fix 9d sonrasi: 9 PASS / 1 FAIL).
  Belgelenen sozlesme: birden cok yazma oturumu ayni anda acik olabilir;
  cakisma COMMIT aninda karara baglanir (SERIALIZABLE: baslangic `.gen`
  nesli; anahtar: onceki imaj).
- Neden yine de sayfa duzeyinde serilestirme gerekli: olculen 719 satir
  kaybi, iki oturumun AYNI sayfayi farkli tabanlardan yazmasindan geliyordu.
  Tum sayfa degisiklikleri `ApplyBatch` icinde, yani COMMIT yolunda olusur;
  `Exec` yalnizca anahtarlari siraya dizer. Bu yuzden rezervasyonun COMMIT
  anina kadar tutulmasi sayfa guvenligi icin YETERLIDIR.
- Yeni davranis: `BeginBatch` rezervasyonu BLOKLAMADAN dener
  (`TryAcquireWriteHold`); alirsa tutar, alamazsa islem bellekte birikir.
  `CommitBatch` rezervasyonu gerekirse BLOKLAYARAK alir
  (`AcquireWriteHold`, busy timeout); `.gen` nesli degistiyse bu cagri
  `RefreshUnderExclusive -> StoreRefreshed` tam tazelemesini tetikler ve
  `ApplyBatch` her zaman en taze tabandan kurar. Iyimser mod (before-image
  + ertelenmis tazeleme) KALDIRILDI: 719 satirlik kaybin kaynagiydi.
- Kilit birakma: `TWriteSet.Reserved` bayragi tutulur; basarisiz commit'te
  bayrak sifirlanir ve `AbortBatch` rezervasyonu IKINCI kez birakmaz (aksi
  halde ayni depoyu paylasan baska oturumun rezervasyonu dusurulurdu).
- Test: `tests/serializable_tx` 28 PASS / 0 FAIL (S1..S20 + P1..P8;
  S7/S8/S9 40001 reddi, S13/S14 yanlis abort yok, S19 paylasilan backend).
  Coklu yazici veri kaybi dongusu `build/wtloop.sh 6` (bkz. bolum 11).
- Kalan risk: BEGIN'de rezervasyon alinamazsa islem bellekte birikir; cok
  uzun islemlerde bellek kullanimi artar (onceki iyimser modda da boyleydi).
  COMMIT'te bekleme suresi busy timeout ile sinirlidir.

## 10C. F11 - Commit sonrasi bakim hatasi ifadeyi dusurmesin (Fix 9r/9s)

- Olculen belirti: coklu yazici kosusunda ayni INSERT ifadesi icin 20 kez
  `yazar rezervasyonu alinamadi`, ardindan 50 kez `duplicate PK: 11`; satir
  durabil oldugu halde ifade hicbir zaman basarili donmuyordu.
- Kok neden: satir WAL'e durabil yazildiktan SONRA calisan bakim adimlari
  (`LogFinish`, `MaybeCheckpoint`, `MaybeAutoCompact`, sayac tabani,
  disk-indeks somurme/insa) istisna firlatabiliyor ve bu istisna ifadeyi
  basarisiz gosteriyordu. Cagiran (test ve uygulama) ayni INSERT'i yeniden
  deneyince satir zaten vardi: `duplicate PK`.
- Yeni davranis:
  - `CommitBatch`: durabil commit'ten sonraki bakim adimlari ayri
    `try..except` ile sarilir; hata `FLastCommitProblem`
    (`commit sonrasi bakim hatasi: ...`) olarak GORUNUR kalir, commit
    basarili sayilir.
  - `TVTableDb.CommitBatch`: `FKvB.CommitBatch` sonrasi `FlushDiskIdxOnCommit`,
    `PersistPendingDiskIdx`, `ClearSavepoints`, `ClearSchemaSnapshot` ayri
    ayri sarilir; hata `PostCommitError` alaninda birikir, ifade dusmez.
    Indeks damgasi uyusmazligi zaten veriden yeniden insa edilir.
  - `NoteTagCountsBase` hatasi da commit'i dusurmez (sayac gecersiz kalir).
- Test: `build/dbgtab.sh` 6 kosu; `duplicate PK` tekrarlanmadi. Kosulardan
  bazilari W5 (islem hatasi) ile FAIL kaldi; nedeni 10G'deki acik kusurdur.
- Kalan risk: bakim hatasi yalniz alanda gorunur; uygulama bu alani okumazsa
  indeks/sayac gecici olarak bayat kalabilir (sonraki checkpoint duzeltir).

## 10D. F12 - Durable-then-raise yasagi (Fix 9u)

- Kok neden: `DoCommit` icinde `ASyncLsn` WAL commit kaydi yazildiktan SONRA
  doldurulur. Sonraki adimlarda (gorunum LSN'i, `EndTxn`, sayac) olusan bir
  istisna `CommitBatch`'te `pendExc` olarak birikir; fsync tamamlandigi
  halde `raise` edilince ifade basarisiz gorunuyordu. Olculen imza: satir
  durabil, ifade hatali, `FLastCommitProblem` BOS.
- Yeni davranis: fsync tamamlandiysa (`durableOk = True`) commit basarili
  sayilir; hata `FLastCommitProblem := 'commit sonrasi istisna (durabil): ...'`
  olarak saklanir ve etiket sayaci gecersiz kilinir. fsync tamamlanmadiysa
  hata AYNEN yukari cikar (durabilite zayiflatilmaz).
- Test: `build/dbgtab.sh` 3 kosu ve `build/exp2.sh` 12 kosu; `duplicate PK`
  belirtisi bu dongulerde tekrarlanmadi.

## 10E. F13 - Sema onbelleginin bos katalogla kilitlenmesi (Fix 9t)

- Olculen belirti: `FAIL W1 ... tablo yok: t`; yazici 15 s'de 408 499 hata
  uretti, `taze_ro satir=0`. Diskte tablo VARDI (VERIFY temiz, katalog
  anahtari=1) ama oturumun sema onbellegi bostu.
- Kok neden: yazici, DDL diske inmeden acildiginda semayi bos katalogla
  yukluyor ve nesil degismedigi icin bir daha tazelemiyordu.
- Yeni davranis: bos katalog yuklendiginde `FSchemaLoadedGen := -1`
  ("kesin bayat") isaretlenir; `GetTable` tabloyu bulamazsa bir kez
  `RefreshSchemaIfStoreRefreshed`, hala yoksa ve katalog bossa bir kez
  `ReloadSchema` dener; ancak sonra `tablo yok` firlatir. Dolu katalogda
  ek I/O yoktur.
- Test: `build/dbgtab.sh` 8 kosu -> `tabloyok_kosu=0`; 10 kosuluk dongude
  bir kez daha goruldu (bkz. 10G), sonrasinda 12 kosuda tekrarlanmadi.

## 10F. F14 - Tazeleme neslinin erken tuketilmesi (Fix 9w)

- Olculen belirti: 69 ve 92 satirlik BITISIK kayip (tek sayfa, son satir
  yerinde); `stale_skip`, `yerel_islem`, `monoton_lsn` sayaclari 0; W2 ve
  W3 ayni eksigi gosteriyordu.
- Kok neden: `RefreshIfStaleForce` `FSigGen := ReadGen` atamasini tazeleme
  kancasindan (`FOnRefreshed`) ONCE yapiyordu. Kanca yarida hata verirse
  nesil yine ilerlemis kaliyor, sonraki her cagri hizli yoldan
  (`g = FSigGen`) cikiyor ve oturum SONSUZA KADAR bayat sayfa onbellegiyle
  yaziyordu. Bayat sayfa yeni LSN ile WAL'e/diske gidince diger oturumun
  durabil commit'leri sayfa duzeyinde siliniyordu.
- Yeni davranis: nesil kancadan SONRA benimsenir; kanca hata verirse eski
  nesle geri donulur (`FRefreshFailures`/`VdbStatRefreshFail` sayilir) ve
  hata yukari tasinir, boylece bir sonraki deneme tazelemeyi YENIDEN yapar.
  Tazeleme surerken baska oturum commit ettiyse nesil ilerletilmez.
- Test: `build/exp2.sh 12 10 dbgw3` -> `W3_FAIL=0` (12/12, sifir kayip).
  Duzeltme oncesi ayni dongude 1/8 kosuda 69 satir kayboluyordu.
- Kalan risk (ACIK): 12 kosunun 4'unde yazici hic satir yazamadi
  (`gecen=211s satir=0`); bu bir ADALET/performans borcudur (bkz. 10G).

## 10G. Bilinen acik kusur - basarisiz commit'in oturum gorunumunde kalmasi

- Belirti: nadir kosuda (12'de 1) ana oturumun canli gorunumunde 1 fazla
  satir (`W2 satir=62369 beklenen=62368`); yeniden acilista sayi DOGRU
  (`W3 PASS`). Yani satir DURABIL DEGIL, yalniz bellek gorunumunde.
  Sonuc: ayni id ile sonraki her deneme `duplicate PK` alir, `GNextId`
  kilitlenir ve `W5` FAIL olur.
- Daraltma: bu kosuda `tazeleme_hata=5` olculdu; `cp=[]` (commit sonrasi
  bakim/durabilite izi yok), `inBatch=0 dirty=0`. Kurtarma yolu
  (`RecoverAfterDurabilityFailure`) gorunumu ve heap'i yeniden kurar; geriye
  kalan en olasi neden, kurtarma yolunun KENDISININ hata vermesi ve
  tablo katmanindaki bellek imajinin gecersiz kilinmamasidir.
- Durum: DUZELTILDI (Fix 9bq + Fix 9bs; ayrinti 10G-1). Kabul kriterini
  (commit edilmis kayit kaybi) etkilemiyordu: satir durabil degildi ve
  yeniden acilista kayboluyordu. Yine de oturum ici atomiklik kusuruydu ve
  `W5` kapisini kararsiz birakiyordu.
- Yan etki (Fix 9ad-2 ile giderildi): bu kusur, ana oturumun 30 s busy
  timeout'unu asan kilit acigina donusup istisnanin en distaki try'larin
  disina kacmasiyla surecin rc=217 ile COKMESINE ve HICBIR sonuc satiri
  yazmamasina da yol aciyordu (olculen: f9ad run4, f9aa run19). Test artik
  ana akisi ve COUNT/checkpoint ornekleme cagrilarini koruyor; ayni durum
  `FAIL W0 ana akis istisnasiz tamamlandi` olarak gorunur, gizlenmez.

### 10G-1. Duzeltme (Fix 9bq + Fix 9bs)

- Olculen zincir (f9bo, f9bp): ana oturumun bir INSERT'i
  `bb:giris -> cm:enter -> (cm:dw YOK) -> veritabani mesgul: paylasimli
  kilit alinamadi` ile dusuyordu. Yani commit HIC uygulanmadan
  (ApplyBatch'e girmeden) `FEng.Store.AcquireDataWrite` asamasinda
  basarisiz oluyordu. `AbortBatch` cagriliyordu ama kendisi de ayni kilidi
  bekleyen `FEngCs.Enter` icinde dusuyordu (`ab:giris -> ab:rw -> (ab:gate
  YOK)`), dolayisiyla yazma kumesi (pending satir) oturumda KALIYORDU.
  Sonraki basarili commit o satiri da kalicilastiriyor, bir sonraki ayni
  id denemesi `duplicate PK` aliyordu.
- Duzeltme 1 (Fix 9bq): `CommitBatch`'in en dis `finally`'sinde, kapi hala
  tutulurken ve commit uygulanmamisken (`engcsHeld and not applied and not
  commitOk`) yazma kumesi `AbortBatch` ile ayni sekilde atilir
  (`FSets.Remove`, `TagDelta.Clear`, `FBatchSet := nil`, `FUndo.Clear`,
  `ReleaseSet`). Boylece temizlik, yeniden kapiya girmeye calisan ve
  dusebilen `AbortBatch`'e bagimli degildir.
- Duzeltme 2 (Fix 9bs): atilan kumeye ait tag delta'lari guvenilir sekilde
  ayrilamadigi icin `FTagCountsValid := False` yapilir; sonraki COUNT
  sayaci degil gercek icerigi tarar. Ayni gecersizlestirme `AbortBatch`'e de
  eklendi.
- Olcum: f9bq 6 kosu -> `dupPK` 308'den 0'a (kosu 3-6), 2 kosu tam yesil.
  f9bs 6 kosu -> 4 tam yesil, sayac sapmasi (+10/-1) sinifi kayboldu.
  Kalan iki kosuda farkli kusurlar goruldu (10L ve 10M).


## 10H. F15 - Checkpoint ile yazicilarin serilestirilmemesi (Fix 9ad)

- Olculen belirti: 10F sonrasi kalan kayip TAM OLARAK tek heap sayfasi ve
  bitisik satir bloguydu (24, 36 ve 46 satir; ornek bloklar
  `110006306..110006329`, `110005392..110005427`, `110001990..110002035`).
  Yazici commit'i BASARILI donuyor, `surec_toplam` teshis satirindaki TUM
  sayaclar (`stale_disk_skip`, `yerel_islem`, `monoton_lsn`,
  `tazeleme_hata`, `serbest_erteleme`, `serbest_cagri`, `yalniz_meta_commit`)
  0 kaliyordu; yani sessiz, sayac tutmayan bir yol.
- Daraltma (kontrollu deneyler, her biri 20 kosu x 10 s):
  - `VDB_NO_CHECKPOINT=1 VDB_NO_MAIN_WRITE=1`: 20/20 kayipsiz.
  - Yalniz `VDB_NO_MAIN_WRITE=1` (checkpoint acik): 20/20 kayipsiz.
  - Yalniz `VDB_NO_CHECKPOINT=1` (ana oturum yaziyor): 17 kosu, kayipsiz.
  - Varsayilan (checkpoint + ana oturum CRUD birlikte acik): 20 kosuda 1
    kayip (36 satir).
  Sonuc: kayip icin AYNI ANDA checkpoint ve es zamanli yazma gerekiyor.
- Elenen hipotezler (olcumle):
  - Serbest birakma yolu (Fix 9x/9aa): 17 kosuda `serbest_cagri=0`, yani
    `FreePage` hic cagrilmadi; kanca olu koddu (WrittenLsn baska surecin
    commit'ini gormez). Fix 9ab bu kapiyi `ReadGen <> GenStamp` ile
    degistirdi; yine de sayac 0 kaldi.
  - Yalniz-meta commit (DoCommit guvenlik agi): `yalniz_meta_commit=0`.
  - Pending imajin atilmasi (Fix 9z/9z2): bu duzeltmeler 12 kosuluk
    dongude kaybi 5/12'den 0/12'ye indirdi, ama tek sayfa kaybi 1/20
    oraninda surdu.
- Kok neden (kanitlanan kismi): checkpoint, WAL'i tarayip sayfalari dosyaya
  indirip WAL'i budarken YALNIZ dosya kilidini tutuyordu; yazar
  rezervasyonunu (gen kilidi) TUTMUYORDU. Bu nedenle baska oturumlar
  checkpoint'in tarama/budama penceresi icinde commit etmeye devam
  edebiliyor, checkpoint'in goruntu filigrani ile commit sirasi ic ice
  girebiliyordu. Checkpoint'in budadigi aralikta kalan onayli bir commit'in
  cerceveleri dosyaya inmeden WAL'den silinebiliyordu (tum sayaclar 0
  kaldigi icin sessiz).
- Yeni davranis: `Checkpoint` basinda yazar rezervasyonu alinir
  (`TryAcquireWriteHold`, alinamazsa bloklayan `AcquireWriteHold`) ve
  `finally` icinde `ReleaseWriteHold` ile birakilir. Checkpoint boyunca
  baska oturum commit edemez; WAL checkpoint suresince sakindir. Maliyet:
  checkpoint suresi kadar yazicilar bekler (performans oncelik degil, veri
  kaybi kabul edilemez).
- Test: `build/exp2.sh 40 10 f9ad` (checkpoint + ana CRUD acik, 1 yazici
  thread, 40 kosu x 10 s) -> `TOPLAM=40 W3_FAIL=0`; 31 kosuda gercek veri
  ile (16k-84k satir) kayipsiz. Oncesinde ayni duzende 20 kosuda 1 kayip
  vardi.
- Kalan risk (ACIK, veri kaybi DEGIL): ayni deneyde 8/40 kosuda yazici
  10 s'de 0 satir yazdi ve kosu `gecen=211s` surdu (kilit acigi + 120 s
  retry butcesi); 6 kosu 55-120 s arasinda uzadi. Bu bir ADALET/PERFORMANS
  borcudur: checkpoint rezervasyonu sirasinda ana oturumun CRUD'u uzun
  sure kilit bekliyor. Kayip degildir (W3 0=0 veya beklenen=beklenen).
- Aclik kok nedeni (Fix 9af, TEST kusuru - olculerek bulundu): soak
  surucusunde checkpoint kosulu `(elapsed mod 60) < 2` idi; yani her 60
  saniyelik pencerede 2 SANIYE boyunca HER TURDA (tur 5-15 ms, yani
  ~150-200 cagri) checkpoint calisiyordu. Niyet "60 saniyede bir
  checkpoint" idi. Fix 9ad'den sonra checkpoint yazar rezervasyonunu da
  tuttugu icin bu firtina yazicinin rezervasyonunu pencerenin basinda
  surekli kaptiriyor; sonuc `yazar rezervasyonu alinamadi` retry
  zincirleri, 30 s `yazar kilidi alinamadi` ve 0 satirli kosular.
  Olculen ornek (`build/s9/f9ae_3.log`, 20 satir): tek bir CRUD DELETE
  retry'si, ardindan W1 `yazar kilidi 30000 ms icinde alinamadi`,
  `yazici 0: ok=0 ret=0 hata=1`, `gecen=211s satir=0`, WAL log'unda 334
  commit ama tabloda 0 satir. Cozum: pencere basina EN FAZLA bir
  checkpoint (`GLastCpWin`), yani kosul `(elapsed div 60) <> GLastCpWin`.
  Test kapsami korunur: ilk checkpoint t=0'da, yani yazicilarla ayni anda
  baslar; kosu sonunda ayrica bir checkpoint vardir.
- Fix 9ae (denenip GERI ALINDI): `ReleaseWriteHold` sonrasina 0-2 ms
  `Sleep` eklenerek bekleyene kilit penceresi acilmasi denendi. Olcum
  (`build/exp2.sh 20 10 f9ae`, log `build/s9/exp_f9ae.log`):
  `TOPLAM=20 W3_FAIL=0` (kayip yok) ama 3 kosu `gecen=211s satir=0`,
  3 kosu `gecen=90s satir=0` - onceki 8/40 oranindan istatistiksel fark
  yok. Yani kilit birakma anindaki adalet degil, cagri FIRTINASI sorun;
  degisiklik fayda gostermedigi icin geri alindi (gereksiz kod birakilmaz).

## 10I. Aclik kok nedeni 1 - testte sizan salt-okunur backend (Fix 9an; TEST kusuru)

- Olculen belirti (f9am, 30 kosu x 10 s, 10 yazici thread): 3 kosuda yazici
  0 satir, `gecen=211s` (5-7 x 30 s busy timeout); kayip yok (`W3_FAIL=0`).
- Teshis (Fix 9am, yalniz teshis): kilit hata metnine `acik=%s` alani
  eklendi; `VDbSync.VDbNoteOpenStream`/`VDbOpenStreamsText` surec icindeki
  tum acik depo handle'larini `h<N>:<tur>@<yol>` olarak listeler. Olculen
  satir (`build/s9/f9am_15.log`): ayni `.odb` uzerinde UC handle
  (`h492` goreli yol = canli ana depo, `h536` ve `h556` MUTLAK yol) ve kilit
  defterinde `h536:S`, yani sizan bir salt-okunur backend PAYLASIMLI
  aralik kilidini tutuyor. Windows aralik kilitleri AYNI SUREC icinde farkli
  handle'lar arasinda da catisir; bu yuzden yazarin tam kilidi hic
  verilemiyor.
- Kok neden (olculdu, tahmin degil): `tests/soak_phased/soak_phased.lpr`
  icindeki `VerifyDb` ve `CountFreshRO` backend'i HAM SINIF degiskenine
  kuruyordu (`BeC := TVdbBackendV3.CreateReadOnly(...)`, sonra `BeC := nil`).
  `TVdbBackendV3 = class(TInterfacedObject, ...)` oldugu ve `_Release`/
  `NewInstance` ezilmedigi icin FPC 3.2.4 `TInterfacedObject.NewInstance`
  referans sayacini 1 ile baslatir; ham sinif degiskenine `nil` atamak
  NESNEYI YOK ETMEZ, yalniz isaretciyi siler. Olcum programi
  (`build/s9/leak_probe.lpr`): sinif degiskeni 3 handle acar, `nil` sonrasi
  hala 3 acik; arayuz degiskeni `nil` sonrasi 3 (dogru kapanis); tablo
  (`TVTableDb.CreateBackend`) sahibi oldugunda backend serbest kalir.
- Uretim kodu TEMIZ (tarandi): `VDbMigrate`, `VDbPgWire`, `yonetim/hadmain`,
  `VDbConsole`, `VDbFactory` backend'i `IVdbBackend` olarak tutar; sizinti
  yalniz test kodundaydi, ama 900 s / 7200 s soak kapilari da etkileniyordu.
- Duzeltme: `VerifyDb`/`CountFreshRO` (soak_phased), `VerifyDb` (soak),
  `CountRows`/`RowExists`/`CheckFullVerify` (freelist_multiwriter),
  `FreshHas`/`FreshCount` (dirty_refresh) backend'i `IVdbBackend` olarak
  sahiplenir (`Own := ...CreateReadOnly; Be := Own as TVdbBackendV3`) ve
  `Own := nil` ile kapatir. `CloseDb` ayrica tablo sahiplenmediyse backend'i
  kendisi serbest birakir (`hadTb` anlik goruntusu).
- Sonuc (f9an, 30 kosu): `TOPLAM=30 W3_FAIL=0` - sizinti gercekti ve
  kapandi; ANCAK aclik 3/30 kosuda surdu (run 7/13/28, 90-211 s, 0 satir).
  Yani sizan RO handle TEK neden degildi; ikinci neden 10J'dedir.

## 10J. Aclik kok nedeni 2 - kilit sirasi ters (ABBA; Fix 9ao)

- Olculen belirti (f9an kosu 13, `build/s9/f9an_13.log`): ana oturum
  rezervasyonu TUTUYOR (`hold=1 res=1`) ve veri dosyasinin tam kilidini
  bekliyor; yazar ise veri dosyasinin tam kilidini TUTUYOR (`defter=h548:X`,
  `probe=EX- SH-`) ve rezervasyonu bekliyor. Iki taraf da 30 s x 7 dener,
  toplam 211 s, yazici 0 satir. `probe=EX- SH-` farkli bir handle'dan
  alinir; ayni surecte de catistigi icin bu defter hatasi degil, gercek
  kilitlenmedir.
- Kok neden (kod okumasi): kilit sirasi tek yerde ters kuruluyordu.
  Normal sira `.gen` rezervasyonu -> veri tam kilidi
  (`AcquireWrite`, `CommitBatch`: `AcquireWriteHold` sonra
  `AcquireDataWrite`). Ancak Fix 9ad `Checkpoint`'in basina rezervasyon
  aliyor; `AcquireDataWrite`'i ONCEDEN tutan iki cagiran bu yuzden ters
  sirada (`veri -> .gen`) ilerliyordu:
  `TVDbBackendV3.RunBackgroundCheckpoint` (veri kilidi, sonra Checkpoint) ve
  `TVDbPageEngine` kapanis yolu (`EngineShutdown`: veri kilidi, sonra
  Checkpoint).
- Duzeltme (Fix 9ao): iki cagiran da artik ONCE rezervasyonu alir, SONRA
  veri kilidini: arka plan checkpoint'i `TryAcquireWriteHold` ile
  bloklamadan dener, alamazsa `FBgCkPending := 1` birakip cikar (30 s
  beklemez); kapanis yolu `TryAcquireWriteHold`/`AcquireWriteHold` ->
  `AcquireDataWrite` -> `Checkpoint(True)` sirasini kullanir ve iki kilidi
  de `finally` ile birakir. Boylece rezervasyon sahibi veri kilidini
  beklerken veri kilidi sahibinin rezervasyon beklemesi imkansizlasir.
- Sonuc (f9ao, 30 kosu x 10 s x 10 yazici): `TOPLAM=30 W3_FAIL=0`, kayip
  yok, `imaj_at`/`stale_skip` 0. ANCAK aclik 5/30 kosuda SURDU (kosu
  1/11/24/29/30: 211 s, 0 satir; kosu 6: 90 s; kosu 12: bilinen 10G
  sinifi `+1 satir`). Yani ters kilit sirasi gercek bir kusurdu ve
  kapatildi, ama acligin tek nedeni degildi; ucuncu neden 10K'dedir.

## 10K. Aclik kok nedeni 3-5 - bosta kalan paylasimli kilit (Fix 9bg)

- Oncul (neden 3, TEST kusuru): soak testinde salt-okunur backend siziyordu
  (Fix 9an ile sahiplik duzeltildi). Tek basina acligi cozmedi.
- Neden 4 (olculen): ana oturum ifadeler arasinda BOSTA iken bile
  `rd=1` ve `os=S` (paylasimli byte-range kilit) tutuyordu
  (`defter=... rdw:bitti rd=1 sh=1`, gercek OS yoklamasi `SH+`). Windows'ta
  byte araligi kilitleri AYNI surecte de catistigi icin yazicinin
  `OpenEx -> LockExclusive` cagrisi 30 s x 5 = 211 s boyunca alinamadi;
  testin `test:waitfor` satirinda 0 satir goruldu.
- Neden 5 (kok neden, kod + olcum): `CommitBatch` icinde sira
  `FEngCs.Enter -> FEng.Store.AcquireDataWrite` idi ve `AcquireDataWrite`
  ic try'nin DISINDA duruyordu. Bu cagri 30 s sonra kilit hatasiyla
  dustugunde dogrudan en dis `finally`'ye atliyor, `finally` ise yalnizca
  rezervasyonu birakiyordu; `FEngCs.Leave` HIC calismiyordu. Kapi derinligi
  kalici olarak 1'de kaliyor, bu yuzden sonraki her ifade "yeniden giris"
  sayiliyor, `OnFirstEnter`/`AcquireRead` bir daha cagrilmiyor ve sizan
  `rd=1` ile paylasimli kilit hic birakilmiyordu. `ReleaseDataWrite` her
  commit sonrasi `rd>0` gorup paylasimli kilidi YENIDEN aliyordu; yani
  oturum bosta iken kilit gercekten vardi.
- Duzeltme (Fix 9bg, yalnizca `VDbBackendV3.pas`): `engcsHeld` yerel
  bayragi eklendi; `FEngCs.Enter` sonrasi True, ic `finally`'de
  `FEngCs.Leave` ile False. En dis `finally` de artik
  `if engcsHeld then FEngCs.Leave` yapar. Boylece `AcquireDataWrite`
  (veya baska bir erken cikis) kapiyi asili birakamaz.
- Olcum (f9bg..f9bw, toplam 60+ seri kosu x 10 s, tek yazar): 211 s aclik
  bir daha GORULMEDI; `idlechk` satirlarinda `rd=1` sizmasi kayboldu.
  Kalici regresyon kapisi `tests/gate_idle_lock` bu kurali kilitler
  (bosta `VDbLockProbeText=EX+`, kilit defteri bos).
- Yan etki (beklenen): 9bg onceden sizan kapi yuzunden ERTELENEN tazeleme
  yollarini acti; boylece 10L ve 10M kusurlari gorunur hale geldi.

## 10L. F16 - Sifirlanmamis WAL istatistigi ile gorunum LSN sicramasi (Fix 9bt)

- Olculen belirti (f9bs run6, f9bt run3): WAL bosaltilmisken
  (`wal_ro: header=0 written=12 tail=12`) tam tazeleme sonrasi sema
  katalogu "dosya dolu ama katalog kaydi yok" hatasi veriyor ve
  `freelist tutarsiz: sayfa 1 serbest listede ama 11 canli hucre tasiyor`
  kalici hale geliyordu. Yeniden acilista da bozuktu (gercek disk kaybi).
- Kok neden (kod okumasi): `TVdbPageEngine.StoreRefreshed` icinde
  `st: TVdbWalStats` duz yerel kayittir; FPC onu SIFIRLAMAZ.
  `FWal.Recover(...)`/`SetWalStats(st)` yalnizca `if FWal.HasContent`
  icinde calisiyordu, ama `if st.Commits > 0 then SetViewLsn(st.AppliedLsn)`
  bu kosulun DISINDA, kosulsuz calisiyordu. WAL bosken cop `AppliedLsn`
  gorunum LSN'i olarak yaziliyor, oturum commit'lerin otesine atliyor;
  okumalar satirlari/katalog kaydini kaciriyor, serbest liste ile sayfa
  imaji celisiyordu.
- Duzeltme (Fix 9bt): `FillChar(st, SizeOf(st), 0)` `FWal`/`FStore` nil
  kontrolunden hemen sonra eklendi. Baska `st` kullanimlari da denetlendi:
  `Open` ve `RecoverAfterDurabilityFailureCore` yalnizca `HasContent`
  dallarinda kullanir.
- Olcum: f9bt 6 kosu -> 5 tam yesil, 1 kosuda farkli kusur (10M). Onceki
  12 kosuda 1 gorulen katalog/freelist bozulmasi 20+ kosuda tekrarlamadi.

## 10M. ACIK KUSUR (F17) - Checkpoint/WAL budama ile oturum gorunumu farki

- Belirti (f9bw run6/run7): oturum ici `COUNT(*)` ile yeniden acilan
  veritabani arasinda +10 / -10 satir farki. f9bw run7: oturum
  `ana=0` goruyor, reopen `ana_satir=10`; run6 tersi (oturum 10, disk 20).
  `taze_ro` (yeni salt-okunur backend) REOPEN ile AYNI sonucu veriyor,
  yani DURABIL VERI KAYBI YOK; kusur oturum gorunumunde.
- Olculen iz (build/s9/f9bw_7.log): yazar oturumunun checkpoint'i
  `cp:trunc lsn=54408` ile WAL'i buduyor; ana oturumun tam tazelemesi
  `sr:tam view=54407 lsn=54408 dur=54408 hdr=54408 hasContent=0` ->
  `sr:bitti commits=0 applied=0 view=54407` ile BOS WAL goruyor ve gorunumu
  disk imajindan kuruyor; o anda disk imajinda ana oturumun 10 satiri yok.
  Satirlar ancak daha sonra diske iniyor.
- Elenen hipotez: `StaleOnDisk` atmasi (Fix 9bv sayaci) -> f9bv'de 12
  kosunun yalnizca 1'inde `fl:bayat` var, +10/-10 farki olan kosularda 0.
  Yani fark, bayat imaj atmasindan gelmiyor.
- Durum: DUZELTILMEDI. Kok neden henuz kanitlanmadi; en guclu hipotez,
  bir oturumun checkpoint'inin WAL'i, baska CANLI oturumun commit ettigi
  sayfa imajlari ne diskte ne WAL'de kalmisken budamasidir (gorunum altinda
  bosluk). Aday duzeltme yonu: budamayi, budanan LSN'in altindaki commit'ler
  tum canli oturumlarda uygulanmis + flush edilmis olmadan yapmamak; ya da
  bos WAL'de tam tazelemeyi "once disk imajini dogrula, gorunumu geriye
  cekme" kuraliyla kapatmak. Bu kapatilmadan `W3` kapisi kirmizi kalabilir.
- Kabul kriterine etkisi: commit edilmis kayit KAYBI olarak gorulmedi
  (reopen ve taze RO dogru); ancak izolasyon/gorunum tutarliligi kusuru
  oldugu icin PASS sayilmaz ve gizlenmez.

## 10N. F18 - Bakim (VACUUM) sirasinda rezervasyon kapmasi (Fix 9bx)

- Belirti (tam suite, `maint_lock` ML2b): acik yazma islemi varken bakim
  REDDEDILMELI ve hata metni `bakim kilidi` icermeli. Olculen hata bambaska
  bir yerdendi: `sure_ms=0 hata=EVdbPageStore: veritabani mesgul: yazar
  rezervasyonu alinamadi (baska bir surec yaziyor)`.
- Kok neden: `TVdbBackendV3.Compact` once `FEng.Checkpoint(True)` cagiriyordu.
  Fix 9ad ile checkpoint artik yazar rezervasyonu (`.gen`) istiyor; baska
  oturumun acik yazma islemi rezervasyonu tuttugu icin checkpoint ANINDA
  (FBusyMs=0) dusuyor ve bakim kilidi yoklamasina hic sira gelmiyordu.
  HEAD'de checkpoint rezervasyon istemedigi icin bu sira kusuru gorunmuyordu;
  yani Fix 9ad'in yan etkisiydi (regresyon).
- Duzeltme (Fix 9bx):
  1. Yeni `RequireNoOpenWriteTxn`: `.gen` uzerinde `VDbOpenProbeStream` +
     `VDbLockStream`, `FMaintenanceLockMs` (3000 ms) boyunca 10 ms araliklarla
     yoklar; alamazsa `bakim kilidi alinamadi: acik bir yazma islemi var (...)`
     mesajiyla reddeder. `Compact` bunu `FEngCs.Enter` sonrasi, checkpoint'ten
     ONCE cagirir.
  2. Ilk surumde kilit birakilmiyordu: `THandleStream.Free` LockFileEx
     byte-range kilidini BIRAKMAZ; `VDbUnlockStream` acikca cagrilmali
     (SwapDbFileWith ile ayni desen). Eklenince ML1 de duzeldi.
  3. `TVDbPageStore.LockReserve` basina `if FReserved then Exit;` (ayni
     surecte kendi rezervasyonuyla cakismayi onler).
- Olcum: once 18 PASS / 1 FAIL -> sonra `SONUC: 19 PASS, 0 FAIL` (RC=0).
  Ayni siniftaki `bench_scale` 100000 asamasi da duzeldi: 19 PASS / 0 FAIL.

## 10O. F19 - Paylasilan backend'de commit kancasi ve EAccessViolation (Fix 9by)

- Belirti (`gate_idle_lock`, yeni kapi): her turda
  `EAccessViolation: Access violation`, bir satir kaybi (IL2 119/120,
  IL5 356/360). Kilit ozellikleri (IL3 `probe=[EX+]`, IL4 defter bos) PASS.
- Onemli: kusur YENI DEGIL. HEAD (f7798ec) uzerinde ayni kapi
  `9 PASS, 5 FAIL` ve ayni AV ile dusuyor; yani mevcut kodda zaten vardi,
  yeni kapi gorunur kildi.
- Kok neden: `TVTableDb.Open` her ornekte
  `FKvB.SetBeforeCommit(FCommitHook)` cagiriyordu; kanca bir METHOD POINTER
  (`procedure of object`). Ayni backend'i paylasan birden fazla `TVTableDb`
  (oturum basina bir tane) birbirinin kancasini EZIYOR, ornek yok edilince
  backend serbest birakilmis nesneye isaret ediyordu. Satir 8775
  (`TVTABLEDB__CHECKDEFERREDNOW`) commit sirasinda AV veriyordu; o commit'in
  satiri kayboluyordu.
- Duzeltme (Fix 9by, VDbTable.pas): kanca artik backend basina memoize edilen
  canli bir tasiyici (`TDeferredHook`, yalnizca `PtrUInt` kimlik tutar,
  backend'i canli tutmaz). `Run` global canli tablo listesini gezer, ayni
  backend'e ait ve o oturum icin bekleyen satiri olan tablolari bulup
  `CheckDeferredNow` cagirir. `Open` kayit ekler, `Destroy` ilk is olarak
  kaydi siler; liste/kritik bolum initialization/finalization'da yonetilir.
- Olcum: once 7 PASS / 7 FAIL (9 AV) -> sonra `SONUC: 14 PASS, 0 FAIL`
  (hem lineinfo teshis kosusu hem gercek kapi). `maint_lock` yeniden
  dogrulandi: 19 PASS / 0 FAIL.

## 11. Uzun soak kosulari (SERI)


Her kosu tek tek, paralel olmadan yapildi. Komutlar:

```
build/soak1.sh   VDB_WRITE_SECONDS=1800                      write  (tek yazar)
build/soak2.sh   VDB_WRITE_SECONDS=900  VDB_WRITE_THREADS=1  write  (coklu yazici)
build/soak3.sh   VDB_PHASED_SECONDS=7200 VDB_SOAK_THREADS=1  phased (fazli)
```

Sonuc: uzun soak kosulmadi (NOT-RUN).

Bu commit aninda uzun soak kosulari **NOT-RUN**'dir (PASS sayilmaz):

- `build/soak2.sh` (900 s, tek ek yazici thread): kosulmadi.
- `build/soak3.sh` (7200 s fazli): kosulmadi.

Yerine, ayni yazici modelini kullanan kisa seri kosular yapildi ve bunlar
kanit olarak sayilir (uzun soak yerine GECMEZ):

- f9bg/f9bs/f9bt/f9bv/f9bw serileri: 14 + 6 + 6 + 12 + 8 = 46 seri kosu,
  10 s sureli, `VDB_WRITE_THREADS=1`, `VDB_SOAK_DURABLE=1`.
  Bunlarda 211 s aclik YOK; kalan kusurlar 10M/F17 olarak kayitli.
- `build/wtloop.sh` (60 s'lik coklu yazici tekrar kosulari) ve
  `build/bsloop.sh`, `build/mwloop28.sh`, `build/auth1.sh` dongu kapilari
  uzun soak yerine sayilmaz.

Uzun soak kosulmadan "900 s / 7200 s dayaniklilik dogrulandi" DENMEZ.

Dongu kapisi `build/wtloop.sh 3` (6 x 60 s seri coklu yazici) KOSULDU ve
kirmizi kaldi; gizlenmiyor:

| Kosu | rc | Sonuc | Olculen |
|------|----|-------|---------|
| main/1 | 3 | 4 PASS / 3 FAIL | W3 once=30314 sonra=30313; W3b ayni; W5 HATA=326 RET=1847 |
| t2/1 | 1 | 6 PASS / 1 FAIL | W5 HATA=2 RET=4227 |
| main/2 | 3 | 4 PASS / 3 FAIL | W3 once=41922 sonra=41921; W5 HATA=1 RET=2916 |
| t2/2 | 1 | 6 PASS / 1 FAIL | W5 HATA=2 RET=4039 |
| main/3 | 0 | 7 PASS / 0 FAIL | tam yesil |
| t2/3 | 1 | 0 PASS / 1 FAIL | W0 `paylasimli kilit alinamadi` |

Ortak imza (main_1/t2_1/main_2/t2_3): ana oturum `hold=1 res=1 rd=1`
durumunda `yazar kilidi alinamadi`, ardindan 200'e yakin
`yazar rezervasyonu alinamadi` denemesi; yazici ise `s1:open:gen ... os=X`
asamasinda tam kilidi tutuyor. Yani ana oturumun beklemesiz (busy timeout 0)
acilis yolu ile yazicinin `.gen` acilis penceresi arasindaki canlilik
kusuru hala acik (10M/F17 ile ayni aile: oturum gorunumu ve hata sayaci
kirmizi, durabil veri korunuyor - `taze_ro` ve reopen ayni, W3c gecti).
`build/bsloop.sh`, `build/mwloop28.sh`, `build/auth1.sh` bu duzeltme
turunda kosulmadi (NOT-RUN).

## 12. Tam kapi suite'i

Kapi: `tests/run_gates.sh`. Komut:

```
C:\PROGRA~1\Git\bin\bash.exe tests/run_gates.sh build/gates
```

Sonuc: suite PASS (70 PASS / 4 SKIP / 0 FAIL).

Tam suite `build/gates2` is dizininde, `build/s9/suite7.log` dosyasina
yazildi. Sonuc: `PASS=70`, `SKIP=4`, `FAIL=0`, `KOSAN KAPI: 70`,
`SONUC: PASS`. Surecler seri kosuldu; hicbir kapi paralel calistirilmadi.

Ilk tam kosu (`build/s9/suite6.log`) DORT kirmizi kapi vermisti ve hepsi
gercek kusurdu, gizlenmedi:

| Kapi | suite6 | Kok neden | Duzeltme | suite7 |
|------|--------|-----------|----------|--------|
| maint_lock | 18/1 FAIL | Fix 9ad checkpoint'i rezervasyon istiyor; VACUUM checkpoint'te aninda dusuyordu | Fix 9bx (`RequireNoOpenWriteTxn` + `VDbUnlockStream`) | 19/0 PASS |
| bench_scale | 9/1 FAIL | ayni `.gen` rezervasyon sinifi (100000 asamasi) | Fix 9bx | 19/0 PASS |
| gate_idle_lock | 7/7 FAIL | paylasilan backend'de method-pointer commit kancasi eziliyordu (EAccessViolation + satir kaybi) | Fix 9by (`TDeferredHook`) | 14/0 PASS |
| sql_index_scale | 44/1 FAIL | tek kosuda gorulen aralikli hata; tek basina kosuda tekrarlamadi | kod degisikligi yok; suite7'de 45/0 | 45/0 PASS |

`gate_idle_lock` kusurunun YENI olmadigi HEAD baseline ile kanitlandi:
HEAD f7798ec uzerinde ayni kapi `9 PASS, 5 FAIL` ve ayni `EAccessViolation`
veriyor. Yani kapi mevcut bir hatayi gorunur kildi, regresyon uretmedi.

`sql_index_scale`: suite6'daki tek FAIL, kapi tek basina kosuldugunda
tekrarlamadi (45/0); suite7'de de 45/0. Aralikli olmasi nedeniyle
"duzeltildi" degil, "gozlendi, tekrarlamadi" olarak kayda gecirildi.

Bilinen SKIP'ler (PASS sayilmaz): `pg_client_matrix`, `fixtures_openssl`,
`selftest_openssl`, `tls_client`. Bu dort kapi OpenSSL/PostgreSQL istemci
matrisi gerektirir ve bu ortamda kosulmaz.

NOT-RUN (PASS sayilmaz): `linux_soak`, `linux_perf`, `os_cokmesi`, `bit_rot`,
24 saatlik soak. Bunlar bu raporda kanitlanmamis kabul edilir.

bench_scale icindeki `SIZE 1000000`, `SIZE 10000000` ve `SOAK 1h/6h/24h`
satirlari da NOT-RUN'dir; test bunlari `S10` kapisiyla acikca raporlar.

## 13. Kabul kriterleri durumu

| Kriter | Durum | Kanit |
|--------|-------|-------|
| Freelist bozulmasi deterministik testte uretilemiyor | PASS | freelist_multiwriter seq/thr/proc |
| Thread tabanli coklu yazici | PASS | thr 6/0, 20/20 tekrar |
| Surec tabanli coklu yazici | PASS | proc 7/0, 8/8 tekrar |
| WAL budanmisken tam yenileme | PASS | dirty_refresh, freelist_multiwriter R=6/10 |
| Eski kirli cache yeni commit'i ezemiyor | PASS | DropCacheForFullRefresh + dirty_refresh |
| Freelist uyelik indeksleri guncel | PASS | FreeIndex era + V2/V3 |
| Soak'ta beklenmeyen hata gizlenemiyor | PASS | W5/T10/W2 kapilari |
| 900 s ve 7200 s testleri | NOT-RUN | uzun soak kosulmadi; kisa seri kosular kanit sayilmaz (bolum 11) |
| Tum kapilar tekrar kosuldu | PASS | 70 PASS / 4 SKIP / 0 FAIL (suite7; bolum 13.1) |
| Veri butunlugu / crash recovery gerilemedi | PASS | suite7: page_integrity 14/0, btree_integrity 152/0, wal_recovery 27/0, crash_points 24/0, disk_index_crash 56/0, backup_restore 25/0, integrity_check 32/0, page_corrupt 8/0 |

### 13.1. Suite karsilastirmasi (kapi bazinda)

| Kapi | suite4/onceki | suite6 (ilk tam kosu) | suite7 (son) | Durum |
|------|---------------|-----------------------|--------------|-------|
| `maint_lock` (VACUUM) | PASS 19/0 | 18 PASS / 1 FAIL | 19 PASS / 0 FAIL | PASS |
| `bench_scale` (100000) | PASS | 9 PASS / 1 FAIL | 19 PASS / 0 FAIL | PASS |
| `gate_idle_lock` (bosta kilit) | yeni kapi | 7 PASS / 7 FAIL | 14 PASS / 0 FAIL | PASS |
| `sql_index_scale` | PASS 45/0 | 44 PASS / 1 FAIL | 45 PASS / 0 FAIL | PASS |
| Diger 66 kapi | PASS | PASS | PASS | PASS |
| Toplam | - | 110 PASS / 13 FAIL satiri | 70 PASS / 4 SKIP / 0 FAIL | PASS |


## 14. Son karar

Bu turun durumu, abartmadan:

- KAPANAN: coklu yazicida sayfa cift tahsisi ve commit edilmis kayit kaybi
  (freelist_multiwriter, stale_image_guard, serializable_tx, soak kapilari),
  211 s aclik (Fix 9bg), hayalet satir / duplicate PK (Fix 9bq+9bs),
  bos WAL'de gorunum LSN sicramasi (Fix 9bt), VACUUM rezervasyon kapmasi
  (Fix 9bx), paylasilan backend commit kancasi AV'si (Fix 9by).
- SUITE: 70 PASS / 4 SKIP / 0 FAIL (suite7). Dordu de onceden kirmiziya
  donen kapilar duzeltildi; SKIP'ler PASS sayilmaz.
- ACIK: 10M/F17 - checkpoint/WAL budama ile oturum gorunumu arasindaki
  +-10 satir farki ve bosta kalan ana oturumun beklemesiz acilis yolu
  (`wtloop 3`: 6 kosudan 5'i W3/W3b/W5/W0 ile kirmizi; durabil veri saglam).
  Ayrica 900 s ve 7200 s soak'lar NOT-RUN'dir.
- KARAR: Bu haliyle "uretim icin tam kapali" DENMEZ. Duzeltilen siniflar
  (veri kaybi, aclik, AV) kapali ve suite yesil; kalan oturum-gorunumu /
  canlilik kusuru 10M olarak acikca kayitli ve bir sonraki turda
  kapatilmalidir. SKIP ve NOT-RUN satirlari PASS sayilmamistir.

