> **Reviewed HEAD:** `7feddd3c20d50e48cdeae86e166039721572ab24` (2026-12-19)
> **Güncel tam süit (HEAD `7feddd3`; 112 kapı listesi sabit):** Windows FPC 3.2.4 i386 `111 PASS / 1 SKIP / 0 FAIL` (`build/s9/gates_full32.log`, 4341 PASS / 0 FAIL / 11 SKIP alt kontrol), WSL FPC 3.2.2 `linux-x86_64` `108 PASS / 4 SKIP / 0 FAIL` (`build/s9/gates_wsl11.log`, 4267 PASS / 0 FAIL / 9 SKIP alt kontrol); Windows tek SKIP `pg_client_matrix` (gerçek PostgreSQL istemcisi yok); WSL SKIP'leri `pg_client_matrix`, `interop_external` (pyarrow yok), `fixtures_openssl`, `selftest_openssl` (OpenSSL DLL yolu verilmedi) — SKIP'ler PASS sayılmadı. Makine okunur: `docs/finalization/gate_summary.csv` (112 satır, Windows koşusu) + `notrun_register.csv` (9 satır). Önceki Win32 3.2.2 / Win64 3.2.2 / WSL tur 6 / WSL tur 10 sayıları bu HEAD'de yeniden koşulmadı (tarihseldir).
> **Tur A–E yazma performansı (`write_gates`, HEAD `d8d290c`, 1 ısınma + 5 tekrar, `PROFILE_MATCH=yes`, `ERRORS=0`, Windows FPC 3.2.4 i386, Python 3.14.0, SQLite 3.50.4; `build/s9/wg_A_full_d8d/`, `build/s9/wg_B_full_d8d/`):** p50 VDB/SQLite oranı — Profil A (`DurableOnFlush=1` ↔ WAL+FULL): bulk 100K 1,608x PASS, bulk 1M 2,126x PASS, autocommit 10K 1,203x PASS, autocommit 100K 1,156x PASS, point_delete 0,270x PASS, range_delete_500 3,333x **FAIL**, range_delete_10k 10,562x **FAIL**, update_10k 10,113x **FAIL**; Profil B (`DurableOnFlush=0` ↔ WAL+NORMAL): 2,446x PASS, 2,484x PASS, 2,321x PASS, 1,974x PASS, 2,182x PASS, 8,809x **FAIL**, 15,221x **FAIL**, 13,533x **FAIL**. Karar: **`FAIL — WRITE PERFORMANCE STILL BLOCKING`** (3× release eşiği range_delete_500/10k ve update_10k'da aşılıyor). Adalet sınırları: VDB `CheckpointBytes=8 MB` otomatik checkpoint vs SQLite WAL checkpoint zamanlaması birebir aynı değil (`wal_bytes` raporlandı); VDB `TPkOrdCache` prefill sırasında dolar, testte ayrıca `BuildPkIdx` ısıtması yapılmadı; SQLite tarafı Python `sqlite3` yalnız `cur.execute`/commit süresidir. H31 bitişik undo tamponu denendi, ölçülebilir kazanç yok, geri alındı.
> **Son değişiklikler:** H26 (`0899ee1`), H27 (`47e0af8`), H28a/b/c (`f8f734f`, `ce55d82`, `a03445b`), H29 (`1206e1c` PK ordinal cache + PK BETWEEN hızlı DELETE/UPDATE), H30 (`ec370b9` heap `PutWithOld`), `d8d290c` (repl grup dizini fsync'i taşıma partisi sonunda bir kez; WSL `repl_v3` d11 düzeldi: 270 PASS / 0 FAIL / 0 NOTRUN), `4f6e009` (`writer_reservation_liveness` eşzamanlılık ölçümü `GetTickCount64` → QPC/clock_gettime mikrosaniye; Windows suite 111 PASS).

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
