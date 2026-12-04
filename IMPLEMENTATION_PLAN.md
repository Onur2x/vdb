# VDB V3 - Uygulama Plani (IMPLEMENTATION_PLAN)

**Baslangic commit:** `4303490` (SKILL11A, push edilmis)
**Bulgular:** `REVIEW_FINDINGS.md`
**Kural:** Bir asama kapanmadan sonrakine gecilmez. Her asama kendi PASS /
FAIL / SKIP / NOT-RUN sayilarini ve log yolunu uretir.

## 0. Baglayici ilkeler

1. Once kodu anla, sonra degistir. Her degisiklikten once o davranisi
   dusuren bir test yazilir (negatif kontrol), sonra duzeltme yapilir.
2. Hata mesaji bastirilmaz, istisna yutulmaz, retry sayisi artirilmaz,
   test gevsetilmez, `Sleep` ile yaris cozulmez.
3. Kritik kodda (WAL, checkpoint, txn, freelist, sifreleme, replikasyon,
   kurtarma) once **invariant** yazilir: "her zaman dogru olmasi gereken
   sey" cumle halinde, sonra kod ona gore denetlenir.
4. `IVdbBackend` arayuzune metot eklenmez (test kancalari haric, arayuz
   disinda).
5. `git reset`, `git clean`, `checkout --`, `restore`, toplu stash
   kullanilmaz. Commit/push icin her seferinde izin alinir.
6. SKILL10 checkpoint ve SKILL11/11A duzeltmeleri korunur.
7. "Production-ready" gibi kanitsiz iddia yazilmaz.

---

## Asama A - Durumu yeniden dogrula ve baseline al

**Durum:** TAMAM.

| Is | Durum |
|---|---|
| `bench_scale` ile `tx_rollback` baseline (5k/20k/80k) | YAPILDI |
| `bench_scale` diger fazlar (join, update, index, bulk) | YAPILDI |
| Kapi paketinin yeniden kosusu | YAPILDI (74 kapi PASS, 0 FAIL, 4 SKIP) |
| P1'leri (R-01, R-02) dusuren test | YAPILDI (R-01 kapisi; R-02 bekliyor) |
| Replikasyon canli test duzenegi | YAPILDI (`sec6`) |
| CI matrisi dogrulamasi | YAPILDI (statik) |

**Cikis kriteri karsilandi:** `tests/run_gates.sh build/gates11h` ->
74 kapi PASS, 0 FAIL; 4 SKIP gerekcesiyle birlikte
`REVIEW_FINDINGS.md` bolum 11.2'de. `tx_rollback` baseline `REVIEW_FINDINGS.md`
bolum 6'da tablo halinde.

---

## Asama B - Replikasyon guvenligi (P1)

Sira: **B1 -> B2 -> B3**. Her biri ayri commit.

### B1. Kimlik dogrulama (R-01) - TAMAM

**Durum: KAPANDI.** Negatif kontrol once kirmizi, sonra duzeltme, sonra
yesil. Ayrinti `REVIEW_FINDINGS.md` bolum 2.1.

| Kontrol | Once | Sonra |
|---|---|---|
| Sirsiz istemci reddi | FAIL (status=0) | PASS (status=2) |
| Reddedilene akis gitmemesi | FAIL (heartbeat) | PASS |
| Loopback dinleme | FAIL (LAN kabul) | PASS |
| Yanlis sir reddi | NOTRUN | PASS (status=2) |
| Dogru sir kabulu | NOTRUN | PASS (status=0) |
| Fonksiyonel akis | - | PASS (applied=1, 5/5 satir) |
| **Toplam** | 4 PASS / 3 FAIL / 2 NOTRUN | **18 PASS / 0 FAIL** |

Uygulanan: protokol v2, 32 bayt kriptografik challenge,
HMAC-SHA256(secret, challenge||slot), sabit zamanli karsilastirma,
fail-closed, `VdbResolveListenHost(..., True, ...)` ile loopback
varsayilani.

**TLS (B2) yapilmadi** - bu yuzden R-01 "kismen duzeltildi" olarak
isaretli. Tasima hala duz TCP; gizlilik yok, kimlik dogrulama var.

### B2. Sifreli tasima (R-01)
- Mevcut `VDbCrypto` altyapisiyla TLS; `RequireTls` bayragi.
- Sir + TLS bagimsiz katmanlar; ikisi de test edilir.

**Test:** TLS zorunlu iken duz TCP reddedilmeli; sertifika dogrulamasi
basarisiz istemci reddedilmeli.

### B3. Mesaj siniri ve akis (R-02)
- Esik `wal_segment_size` ve sabit ust sinir (varsayilan 16 MiB) ile
  sinirlanir; yapilandirilabilir.
- Alici/gonderici akisli (chunked) hale gelir; segment butun alinmaz.

**Invariant:** "Alici, bildirilen uzunluk ne olursa olsun, tek bir mesaj
icin sabit ust sinirdan fazla bellek ayirmaz."

**Test:** sinir-1 / sinir / sinir+1 mesaj; bellek tepesi olcumu.

**Cikis kriteri:** B1+B2+B3 testleri PASS; mevcut replikasyon kapilari
(esleme, ACK, restart_lsn) regresyonsuz; bellek tepesi olcumle
belgelenmis.

---

## Asama C - Islem / WAL / depolama

### C1. R-05 - Iptal maliyeti (en yuksek oncelikli performans isi)
**Invariant:** "Bir iptal, o islemde degisen satir/indeks girdisi sayisiyla
orantili is yapar; tablo boyutuyla orantili is yapmaz."

1. Batch sirasinda indeks geri alma gunlugu tut.
2. `AbortBatch` bu gunlugu tersine uygular; `BuildOneIndex` cagirmaz.
3. Yeniden kurma yalniz: indeks `Invalid`, CONCURRENTLY iptali, sema
   geri yuklemesi.
4. Dogruluk testi: iptal sonrasi indeksli SELECT = indekssiz SELECT
   (1000 dongu).

**Kabul esigi:** `tx_rollback` p50 <= 20 x `tx_commit` p50 (ayni boyut).
Bugun 449x. Bu esik *hedef*, mevcut davranisin onayi degil.

### C2. R-03 - Slot dosyasi atomikligi
temp + flush + fsync + rename; acilista magic/surum/saglama denetimi;
crash injection testi.

### C3. Bolum 4 derin dogrulama maddeleri
WAL/commit sirasi, checkpoint crash noktalari 8-11, heap/freelist
invariant'lari, backup/PITR siniri. Her biri icin invariant cumlesi +
test. Bulgu cikarsa R-ID verilir.

**Cikis kriteri:** `failed_delete_consistency` (56) ve
`writer_reservation_liveness` (60) regresyonsuz; yeni iptal testi PASS;
`tx_rollback` esigi karsilanmis veya gerekcesiyle raporlanmis.

---

## Asama D - SQL ve surucu uyumlulugu

### D1. R-04 - Genisletilmis protokolde DML
`ExecutePortal`'i DML icin `ExecParams` yoluna bagla; `CommandComplete`
ve etkilenen satir sayisi; `Describe` gercek satir tanimi.

**Test:** gercek surucu (en az bir Python, bir .NET/Java) ile
parametreli INSERT/UPDATE/DELETE. `pg_client_matrix` kapisi bu senaryoyu
icermeli ve SKIP ise **NOT-RUN** olarak raporlanmali.

### D2. R-09 / R-10 - `ORDER BY` NULL maskesi, `COPY` bicimleri
Once iddiayi kodla dogrula; dogruysa duzelt, yanlissa raporda duzelt.

**Cikis kriteri:** surucu matrisi PASS veya SKIP gerekceli; hicbir SKIP
PASS sayilmamis.

---

## Asama E - Performans (R-11, R-12, R-13)

1. Once **indeksli varyantla** yeniden olc: `update`/`range_scan`
   farkinin ne kadari sema, ne kadari motor.
2. `join`: hash join veya indeksli ic dongu.
3. `index_composite`: kurulum maliyeti (siralama + tahsis).
4. Profil esitlemesi: benchmark'ta iki motor **ayni** dayaniklilik
   seviyesinde kosmali (`DurableOnFlush=1` ile `synchronous=FULL`).
   Profil esit degilse rapor `PROFILE_MATCH=no` yazar ve oran iddiasi
   kullanilmaz - bu kural korunur.

**Cikis kriteri:** her faz icin once/sonra tablosu; hicbir faz
regresyona ugramamis.

---

## Asama F - Modulerlik ve surum

1. R-08: `VDbSql.pas` (170 KB) ve `VDbTable.pas` icindeki en buyuk
   birimleri olc, sorumluluk sinirlarini yaz, kademeli ayir.
2. Surum notu + migration notu (format degisikligi varsa).
3. Kapanis raporu: PASS/FAIL/SKIP/NOT-RUN, commit SHA'lari, acik riskler.

---

## Asama G - Cekirdek motor hata avi (R-15..R-52)

**Durum: KISMI.** Inceleme dalgalari suruyor; kanit programi ve tam kapi
kosusu yesil.

| Is | Durum |
|---|---|
| 53 inceleme birimi (ilk paralel kosu) | **3/53 tamamlandi** (VDbExecutor 2701-18900) |
| Gunluk token limiti | 14 birim dustu, 36 birim baslamadi; kosu `stopped` |
| Kanit programi (`build/s9/proof_rel`, commit edilmez) | YAZILDI, **27 kontrol** (25 SQL + 2 arsiv) |
| Calistirmali bulgular ve duzeltmeler | R-15, R-16, R-17, R-18, R-19, R-20, R-21, R-22, R-23, R-24, R-26 (`VDbExecutor.pas`) + R-28 (`VDbCore.pas`) -> **DUZELTILDI** (27/27 PASS) |
| Reddedilen iddia | R-25 (`FSeenCteNames` sizintisi yok; kod yolu olu) |
| Acik (calistirmali) | R-27 (`VDbParser.pas:5105-5115`, `WITH RECURSIVE` yok sayiliyor) |
| Alt ajan dalgalari (3 eszamanli) | Dalga 1: `VDbCore` + `VDbPageStore` 1-3000 + 3001-6016 -> R-29..R-52 (**STATIK**); dalga 2: `VDbBackendV3` 2 ajan kosuyor |
| Motor dosyasinda degisiklik | `VDbExecutor.pas` (11 bulgu), `VDbCore.pas` (R-28) |
| Kalan birimler | dalgalar halinde suruyor (Bolum 13.17) |

**Cikis kriteri (henuz saglanmadi):**
1. Her yeni bulgu icin once kirmizi test, sonra duzeltme, sonra yesil.
2. Duzeltme sonrasi `tests/run_gates.sh` tam kosu: 0 FAIL.
   Saglandi (2 Aralik 2026): 74 kosan kapi, `SONUC: PASS`, RC=0
   (`build/s9/gates_r1.log`); 4 SKIP ortam geregi. Yeni bulgular
   duzeltildikce tekrar kosulacak.
3. R-29..R-52 (STATIK) icin calistirmali kanit yazilip duzeltilmesi.

**Not:** R-01 commit'i hala yapilmadi (HEAD `4303490`); Asama B1 kodu
calisiyor ve 18/18 kapiyi geciyor ancak commit icin ayri izin bekliyor.
R-15..R-28 duzeltmeleri de ayni commit kapsamina girecek.

---

## Asama H - SKILL13: V3 replikasyon veri guvenligi sertlestirmesi

**Durum: TAMAM (gelistirme + dogrulama tamamlandi).** V2 `VDbReplication.pas` kapsam disi; SKILL10/11/11A
duzeltmeleri korundu; mevcut ozellikler yeniden yazilmadi.

| Is | Durum |
|---|---|
| ChangeLog kimlik dogrulamali sifreleme (AES-256-CTR + HMAC-SHA256, encrypt-then-MAC) | TAMAM (`VDbChangeLog.pas`) |
| Tasima dosyasi v2 (nonce + sifreli metin + HMAC, KeyId/epoch; HMAC CRC'den once) | TAMAM |
| Atomik dosya degistirme (Win `MoveFileExW`, POSIX `fpRename` + fsync + dizin flush) | TAMAM |
| OS surec duzeyinde kilit + olu surec devralma (R-53) | TAMAM, kirmizi->yesil |
| Epoch fencing; v1 (sifresiz) tasimada epoch yazilmamasi hatasi | TAMAM |
| Standby yazma reddi (`replikasyon standby: yazma yapilamaz`) | TAMAM |
| `IVdbReplHost` ozel arayuzu (`IVdbBackend` degismedi) | TAMAM |
| R-54: `CollectGroupFiles` O(N^2) | TAMAM, olcumle kanitli (sinirli ileri probe; dizin onbellegi Linux DrvFs'te yanlis oldugu icin kaldirildi) |
| R-55: ChangeLog segment kayit dizini O(N^2) | TAMAM, olcumle kanitli |
| R-56: Segment dizini kilitsiz paylasim (eszamanli PUMP) | TAMAM, TCriticalSection + 82/82 |
| `tests/repl_v3/repl_v3.lpr` - 82 kapi (A-G) | Windows 82 PASS, Linux 82 PASS, 0 FAIL, 0 NOTRUN |
| Windows tam kapi paketi (`tests/run_gates.sh`) | 75 kapi, PASS, RC=0 |
| `tests/repl_v3/repl_v3_stress.lpr` - loops/conc/duration | loops 1000, conc 20, duration PASS |
| `tests/run_gates.sh` repl_v3 entegrasyonu | TAMAM |
| 7200 s soak (SKILL13 §11 zorunlu) | PASS her iki platformda: Windows 396857 satir/55,1 satir/s, Linux ext4 351846 satir/48,9 satir/s, 2 saat duz egri |

**Cikis kriteri:** 0 FAIL tam kapi kosusu (Windows + Linux), soak sonucu,
§12 teslim raporu ve commit.

---

## Asama bagimlilik grafigi

```
A (baseline) --> B (replikasyon guvenligi) --> C (txn/WAL/storage)
                     |                              |
                     +--> D (SQL uyumluluk) <-------+
                                     |
                                     v
                              E (performans) --> F (modulerlik/surum)
```

B ile D paralel yuruyebilir (farkli dosyalar). C1 ile E cakisir
(ikisi de indeks yolu) -> **C1 once**.

## Risk kaydi

| Risk | Etki | Onlem |
|---|---|---|
| C1 indeks geri alma gunlugu yanlis olur | Sessiz veri bozulmasi | 1000 dongu + indeksli/indekssiz karsilastirma + mevcut 56/60 kapi |
| B3 akisli okuma protokolu bozar | Replikasyon durur | Eski protokol surumu korunur, surum muzakeresi |
| D1 surucu matrisi ortamda yok | SKIP -> NOT-RUN | Durust raporlama; PASS sayilmaz |
| Profil esitlemesi VDB'yi yavaslatir | Baseline kotulesir | Iki profil de olculur, ikisi de raporlanir |
| Kapsam buyur | Asama kapanmaz | Her asama ayri commit; kapanmayan asama raporlanir |

## Ilk somut adim (bu turdan sonra)

1. Asama A'nin kalani: 73 kapiyi kos, sonucu rapora isle.
2. Ardindan B1 icin dusuren testi yaz (negatif kontrol).

Bu iki adim tamamlanmadan B1 kodu yazilmaz.
