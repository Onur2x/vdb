> **Reviewed HEAD:** `087fe5e6cfe87560949a7db6a4b9e721d08fc40c` (2026-12-18)
> **Güncel tam süit (tur 3, kaynak `87dd77d`; motor kodu sonrasında değişmedi — yalnız bağımsız `bench_10m` testi eklendi, 112 kapı listesi sabit):** 112 kapı → Windows FPC 3.2.4 i386 `111 PASS / 1 SKIP / 0 FAIL` (`build/s9/gates_full30.log`), Windows FPC 3.2.2 i386 `111 PASS / 1 SKIP / 0 FAIL` (`build/s9/gates_win322d.log`), Win64 FPC 3.2.2 `x86_64-win64` `111 PASS / 1 SKIP / 0 FAIL` (`build/s9/gates_win64d.log`), WSL FPC 3.2.2 `linux-x86_64` `108 PASS / 4 SKIP / 0 FAIL` (`build/s9/gates_wsl6.log`); 4341 PASS / 0 FAIL / 11 SKIP alt kontrol; tek SKIP nedeni `pg_client_matrix` (gerçek PostgreSQL istemcisi yok); WSL SKIP'leri `pg_client_matrix`, `interop_external` (pyarrow yok), `fixtures_openssl`, `selftest_openssl` (OpenSSL DLL yolu verilmedi). Makine okunur: `docs/finalization/gate_summary.csv` (112 satır) + `notrun_register.csv` (9 satır).
> **10M odaklı 64-bit test seti (`087fe5e`, `tests/bench_10m/bench_10m.lpr`):** Win64 FPC 3.2.2 `ppcx64` `x86_64-win64`, `B10M_10000000_r4` (C: çalışma dizini, `DurableOnFlush=0`, varsayılan 64 MB WAL): 310 s, **13 PASS / 0 FAIL**, RC=0; 10M toplu INSERT 67,68 s, ikincil indeks 30,00 s, bileşik indeks 32,27 s, nokta p50 58 µs, range p50 47,5 ms (1 uç tarama 8,755 s), COUNT(*) 3,35 s, GROUP BY 4,55 s, aggregate JOIN 25,37 s, UPDATE 1.000 satır 7,95 s, DELETE 100 satır 12,51 s, yedek 515.141.632 bayt/3,09 s, restore 7,60 s, recovery_open 7,82 s; RSS 4.812.259.328, tepe 6.469.918.720. `B10M_10000000_r1` (D: disk doldu, WAL yazma hatası) ve `r2` (RC=127 path) kanıtı korunur; `r3` sıralanmamış yüzdelik nedeniyle `r4` ile değiştirildi (tarihsel). **10M tam 42 fazlı SQLite karşılaştırmalı benchmark NOT-RUN.**
> **Aggregate JOIN 2M tavanı düzeltmesi (`87dd77d`):** `VDbExecutor.pas` `TryJoinAgg`/`EmitMatch` 2M eşleşme tavanı yalnız non-aggregate yolda kalır (aggregate satır materyalize etmez); sayaçlar Int64. Kırmızı `build/s9/lim_red_join` 28 PASS/3 FAIL (`L9a/L9c/L9e` `ecLimit JOIN sonucu cok buyuk`), yeşil `build/s9/lim_green` 31 PASS/0 FAIL (`L9a/L9c=2000100`, `L9b/L9d=ecLimit`, `L9e=0`).
> **Win64 büyük veri (`87dd77d` + `bench_scale` `VDB_BENCH_WAL_MAX_BYTES`):** FPC 3.2.2 `ppcx64` `x86_64-win64`; `B64_2000000_wal1g_r2` (63 s) ve `B64_5000000_wal1g_r2` (170 s), profil B (`DurableOnFlush=0` ↔ SQLite `synchronous=NORMAL`), `VDB_BENCH_WAL_MAX_BYTES=1 GiB` açıkça ayarlı: 42 faz, 11 PASS/0 FAIL, 13/13 doğruluk kontrolü iki motorda eşit, S7 4.999.500, S8 50/0, S8b doğru, S9 toplam=81.400 yanlış=0. 5M: RSS 2.514.391.040, tepe 4.245.078.016. Varsayılan 64 MB WAL tavanı tek büyük UPDATE'te yetmedi (`B64_2000000_r1`/`B64_5000000_r1` 14 fazda `WAL boyu siniri asildi` NOT-RUN kanıtı korunur).
> **32/64-bit denetimi tur 2 (`0b7aed3`):** Önceki kanıt korunur (WAL tampon sert tavanı, `InstallPage` `VDB_MAX_PAGES`, `NextLSN` sarma, `VDbIdxFile` 2 GB, `VDbUndo` Int64, Arrow/Events/Replication/ChangeLog sınırları; WSL Valgrind 11 hedef `build/s9/valgrind4/` 0 hata, 0 definitely lost).
> **SKILL23 turları ek kanıtlar:** 15 dk soak `build/s9/soak900g` (HEAD `3834f5a`) 12 PASS/0 FAIL; 1 saat soak `build/s9/soak3600a` (HEAD `471bc06`) 12 PASS/0 FAIL; WSL Valgrind Memcheck 11 hedef `build/s9/valgrind4/` 0 hata, 0 definitely lost; heaptrc 12 hedef (`build/s9/heaptrc/`); benchmark/SQLite A/B `bench_new`, `bench_extra_out`, `bench_workloads` (HEAD `471bc06`); 6h/24h soak, 10M tam benchmark, gerçek PostgreSQL, ARM/macOS/BSD, 32-bit Linux/big-endian NOT-RUN (`notrun_register.csv`).
> **STALE:** Bu belgenin aşağıdaki eski tarihli/SHA'lı bölümleri tarihsel kayıttır; güncel durum bu blokta ve sona eklenen SKILL23 bölümlerindendir.

# VDB V3 - Kirli Cerceve ve Tam Onbellek Yenileme Duzeltmesi

Tarih: 2026-11-27
Kapsam: SKILL9 / yabanci commit sonrasi onbellek tazeleme
Platform: Windows (i386-win32, fpc 3.2.4)

## 1. Belirti

Iki oturum ayni dosyaya yazarken, bir oturum commit ettiginde digeri
"baska bir surec commit etti" durumuna giriyor ve tazeleme gerekiyordu.
Eski yol yalnizca temiz cerceveleri atiyor, kirli cerceveleri koruyordu.
Sonuc:

- Kirli normal/meta cerceve korununca bir sonraki commit yeni LSN
  damgaliyor, `StaleOnDisk` denetimi devre disi kaliyor: bayat cerceve
  diske yazilabiliyordu.
- Tazeleme sonrasi sema katmani (katalog) eski oturumun gorunumunde
  kaliyor, `tablo yok: t` hatasi uretiyordu.

## 2. Kok neden

`TVdbPageStore.DropCache` yalniz temiz cerceveleri birakiyordu; kirli
cerceveyi korumak temel olarak guvensizdir (yukaridaki LSN damgalama
nedeniyle). Ayrica tam tazeleme yalniz sayfa deposunu yeniliyor, sema
katmanina haber vermiyordu.

Ikinci kok neden (`VDbTable.pas` / `LoadSchema`, teshis etiketi
`RFSCHEMA_EXC`): `LoadSchema` `FTables` katalogunu `FKvB.Get` cagrisindan
ONCE temizliyordu. `Get`, `EVdbPageStore 'veritabani mesgul: paylasimli
kilit alinamadi'` attiginda katalog bos kaliyor ve tum tablolar
kaybolmus gibi gorunuyordu.

## 3. Duzeltme

Dosya: `VDbPageStore.pas`

- `DropCacheForFullRefresh`: pinli cerceve varsa hata; `Dirty` ve
  `TxnMark = FTxnId` olan cerceve varsa hata; aksi halde TUM cerceveler
  atilir (kirli normal/meta dahil).

Dosya: `VDbPageEngine.pas`

- `StoreRefreshed` needFull yolu:
  - acik islem varsa fail-closed hata (bozulma degil, islem geri alinir);
  - `DropCacheForFullRefresh`;
  - `Recover(MinLSN = HeaderLsn)`;
  - `SetLSN` / `SetViewLsn`;
  - `InstallPending(True)`;
  - `FHeap.Open`;
  - `FOnFullRefresh` kancasi.

Dosya: `VDbPageEngine.pas` + `VDbBackendApi.pas` + `VDbBackendV3.pas` +
`VDbTable.pas` (sema kancasi)

- `TVdbFullRefreshEvent` / `SetOnFullRefresh` (motor).
- `IVDbStoreRefreshNotify` / `TVdbFullRefreshProc` (arayuz, GUID
  `{9F3C2A61-7B4E-4C58-9A11-6D2E8F0B4C73}`).
- `TVdbBackendV3` arayuzu uygular ve olayi iletir.
- `TVTableDb` tarafi: `FRefreshNotify`, `FStoreRefreshGen`,
  `FSchemaLoadedGen`, `TVdbStoreRefreshThunk`; `NoteStoreRefreshed`
  nesli artirir, `RefreshSchemaIfStoreRefreshed` katalogu yeniler.
  `Lock`, `Open`, `InitCore`, `AbortBatch` girislerinde cagrilir.

Dosya: `VDbTable.pas` / `LoadSchema`

- Once OKU, sonra mutasyon: `FTables` temizligi `FKvB.Get` basarili
  olduktan sonraya alindi.
- Yalniz GECICI hatalar icin sinirli retry (60 x 2 ms): 'mesgul'
  (paylasimli kilit alinamadi) ve 'bayat: disk LSN ... onbellek
  tazelenmeli' (EVdbPageStale, baska oturumun checkpoint'i). Baska hata
  maskelenmez; sinir asilirsa hata acikca yukselir.
- Basarisizlikta `oldTables` / `oldById` / `oldNext` anlik goruntusu geri
  kurulur (katalog asla yarim kalmaz).
- `bigFile` modunda katalog okunamazsa `ecSchemaCorrupt` (fail-closed).

Dosya: `VDbTable.pas` / `LoadSchema` (Fix 2f: RBAC/RLS koleksiyonlari)

- Belirti: `sql_authorization` kapisi `EListError: Duplicates not allowed
  in dictionary` ile AU2/AU5/AU7'de 4 FAIL veriyordu (ayni kapi onceki
  kosuda PASS idi; tazeleme yolunun tetiklenmesine bagli).
- Kok neden: tazeleme ikinci gecisinde `ParseLines` ayni katalog metnini
  yeniden ayristiriyor; `LoadSchema` YALNIZ `FTables`/`FById`/`FNextId`
  temizliyordu. `FRlsOn.Add(kn, ...)` ayni anahtari ikinci kez ekleyince
  EListError atiyor (FPC 3.2.2 ICE workaround'u nedeniyle `.Add`), ayrca
  `FGrants`/`FPolicies` listeleri her tazelemede sessizce cogaliyordu
  (izin/politika sisisi).
- Duzeltme: `ParseLines` oncesi `FRoles.Clear; FGrants.Clear;
  FRlsOn.Clear; FPolicies.Clear;`; anlik goruntu `oldRoles`/`oldRls`
  sozluk kopyasi + `oldGrants`/`oldPol` dizileri; `except` yolunda ayni
  dort koleksiyon geri kurulur; `finally`'de kopyalar serbest birakilir.
  Eski `schema.dat` ice aktarma yolunda da ayni dort koleksiyon Clear
  edilir (anahtarlar cogalmasin).

Dosya: `VDbPageWal.pas` / `DeriveDbId`

- Ayni acik stream uzerinde 20 x 5 ms retry: Windows bayt-araligi kilidi
  okumayi gecici olarak reddedebiliyor.

Dosya: `VDbPageEngine.pas` / `Open` (Fix 2h - acilis gorunum LSN tabani)

- Belirti: iki es zamanli yazar acilirken biri hic acilamiyordu:
  `sayfa 56 bayat: disk LSN 734 > gorunum LSN 709 (baska surec
  checkpoint etmis; onbellek tazelenmeli)`. Hata yazim dongusune
  girmeden, ACILIS asamasinda olusuyordu (`bench_scale` S8; stage
  etiketi `acilis` ile kanitlandi).
- Kok neden: baska bir oturumun checkpoint'i veri sayfalarini ZATEN
  yazmis, basligi (meta sayfasi) henuz ilerletmemis olabiliyor. Kurtarma
  `st.Commits = 0` ise FLSN eski degerde kaliyor, heap taramasinin ilk
  okumasi bayat sayfa goruyor ve oturum hic acilamiyordu.
- Duzeltme: write-open dalinda `if st.Commits > 0 then
  FStore.SetLSN(FWal.WrittenLsn);` satirinin hemen ardindan,
  `FStore.SetViewLsn(...)` ONCESI:
  `FDurableLsn := FStore.DurableLsn; if (FDurableLsn <> 0) and
  (FStore.LSN < FDurableLsn) then FStore.SetLSN(FDurableLsn);`
- Gerekce: `.gen` icindeki durabil LSN yalnizca fsync BASARILI olduktan
  sonra ve monoton yazilir; diske inmis her sayfanin LSN'i bu degerden
  buyuk olamaz. Bu bir GEVSETME degildir: durabil LSN'in ustundeki
  sayfalar hala `CheckFreshRead` tarafindan reddedilir. FLSN'in de
  esitlenmesi zorunludur, aksi halde yeni commit daha kucuk LSN uretir
  ve LSN monotonlugu bozulur.
- Salt-okunur dal dokunulmadi (orada `FViewLsn` 0 kalirsa denetim zaten
  devre disidir).

## 4. Dogrulama

- `tests/dirty_refresh/dirty_refresh.lpr`: 5 PASS / 0 FAIL
  (`build/s9/dr_clean2.log`).
- `tests/sql_authorization`: 62 PASS / 0 FAIL (Fix 2f sonrasi izole kosum
  `build/s9/auth1`; AU2/AU5/AU7 artik RLS politika ihlali mesajini
  veriyor, EListError yok).
- `tests/freelist_multiwriter` thr/proc/seq: 'tablo yok' hatasi 0;
  `'onbellek tazelenemez'` artik yalnizca ACIK ISLEM varken olusur ve
  fail-closed olarak islemi geri aldirir (retry sayilir).
- Fix 2h sonrasi `tests/bench_scale` izole seri kosulari
  (`build/bsloop.sh`): acilis asamasindaki 'sayfa bayat' hatasi artik
  gorulmuyor.
- Tam suite: `tests/run_gates.sh` (bkz. SOAK_GATE_AUDIT.md).

## 5. Kalan risk

- Tam tazeleme pahalidir (tum onbellek dusurulur). Sik yabanci commit
  altinda bu bir performans maliyetidir; dogruluk icin bilincli tercih.
- Sema kancasi nesil sayaclariyla calisir; bir baglanti tazelemeyi
  kacirirsa bir sonraki `Lock`/`Open` girisinde yakalar.
- Windows'ta bayt-araligi kilidi nedeniyle `DeriveDbId` retry'si sure
  ekler; tukenirse hata acikca yukselir (sessiz varsayim yok).
