# Dosya Tabanlı Replikasyon — Operasyon ve Uyumluluk

Bu belge SKILL18 Task 10'un istedigi operasyonel ve uyumluluk
dokumantasyonunu saglar. Amac iddia degil, **kosan kanitla eslesen
sozlesme**dir: her davranis `VDbReplV3.pas` icinde bir cagri noktasina,
`tests/repl_v3/repl_v3.lpr` icinde bir kontrole baglanir. Bu belge
production sertifikasi, FIPS dogrulamasi veya "hazir" iddiasi icermez.

Ilgili belgeler: `docs/engineering/BACKUP_RESTORE.md` (yedek/WAL),
`docs/architecture/CRYPTO_ADR.md` (kripto kararlari),
`docs/engineering/WAL_RECOVERY_AUDIT.md` (gunluk kurtarma).

Kanit ozeti: `tests/repl_v3/repl_v3.lpr` bugun **268 kontrol** (Linux'ta
`/proc` kimlik kontrolu ile 270) kosar ve `tests/run_gates.sh` icinde
kayitlidir; hedefli 11 kapi + genis regresyon 9 kapi (repl_v3 dahil) Windows
fpc 3.2.4 ve WSL fpc 3.2.2'de PASS'tir.

---

## 1. Temel sinir: dosya tabanli replikasyon konsensus degildir

Replikasyon bir **dizin** uzerinden calisir (yerel disk, ag paylasimi,
rsync benzeri kopyalama). `TCP akisi, TLS tasima, lider secimi, quorum ve
otomatik failover YOKTUR.` Bu sistem:

- **otomatik failover yapmaz**; terfi (`PROMOTE`) operatorun acik
  kararidir.
- **split-brain'i ag protokoluyle engellemez**; yalniz kalici devir
  (epoch) sayaci ve rol dosyasi ile eski birincilin isini zorlastirir.
- **consensus tabanli bir kume degildir**; "azami bir yazilabilir dugum"
  garantisi operasyon disiplinine baglidir.

Ikincil dugum varsayilan olarak **salt-okunur**'dur, ancak bu bir yazilim
kilidi degil rol sozlesmesidir; asagidaki bolum bunun nasil zorlandigini
anlatir.

---

## 2. Roller ve zorunlu salt-okunur davranis

Rol modeli `TVdbReplRole = (vrrNone, vrrPrimary, vrrStandby)` ve her
slotun `Running: Boolean` alanidir (`VDbReplV3.pas`, `TVdbReplSlotInfo`).

| Durum | Rol | Running | Yazma |
|---|---|---|---|
| Replikasyon kapali | `vrrNone` | False | serbest |
| Birincil calisiyor | `vrrPrimary` | True | serbest |
| Ikincil calisiyor | `vrrStandby` | True | **RED** (`EVdbBackendV3: replikasyon standby`) |
| Ikincil `STOP` edilmis | `vrrStandby` | False | **RED** (salt-okunur kalir) |
| Birincil `STOP` edilmis | `vrrNone` | False | serbest |

Zorlama noktalari:

- `TVdbBackendV3.RequireWritable` her kullanici kaynakli yazma yolunda
  cagrilir (`Put`, `Delete`, batch, DDL, checkpoint vb.); rol `vrrStandby`
  ise istisna firlatir.
- Kalici rol dosyasi `<db>.repl/mode` (`WritePolicy`) backend acilisinda
  okunur; yani `STOP` sonrasi yeniden acilan bir ikincil hala salt-okunurdur.
- Ic replikasyon uygulamasi `ReplSuspendLog(True)` + `FReplApplying`
  ozel kapsami uzerinden gecer; kullanici yazma yolu bu kapsami taklit
  edemez.

**R-57 sozlesmesi:** `STOP REPLICATION` bir ikincili sessizce yazilabilir
yapmaz. Ikincide rol `vrrStandby` korunur (`Running=False`), yazmak icin
acikca `PROMOTE` gerekir. Birincide rol `vrrNone` olur (yazma zaten
serbestti).

---

## 3. Terfi (PROMOTE) ve fencing sinirlari

**Terfi yalniz `VdbReplPromoteFenced(ABe, <kanit>, msg)` ile yapilir.**
Kisa imza `VdbReplPromote(ABe, msg)` korunur ama **her zaman reddeder**;
cagirani acik mesajla kanitli yola yonlendirir. Boylece "farkinda olmadan
kanitsiz terfi" kodu yazilamaz.

Adimlar:

1. `<kanit>` bos/beyaz ise terfi **REDDEDILIR**
   (`harici fencing onayi gerekli`). Kanit, operatorun eski birincili
   gercekten durdurdugunu bildigini belgelemesidir.
2. `_db.lock` alinir (bkz. §6).
3. Rol atanmis **tam olarak bir** slot aranir; `n=0` veya `n>1` ->
   terfi REDDEDILIR (belirsizlik sessizce cozulmez).
4. Yalniz `vrrStandby` terfi eder.
5. `S.Epoch := S.Epoch + 1`, rol `vrrPrimary`, `Running=True`.
6. `SaveSlot` + `WritePolicy(primary, epoch)` kalici yazilir; ikisi de
   atomiktir (§7).
7. `ReplEnsureDurableLog` cagrilir (§8).
8. Onay `<db>.repl/fence.log` dosyasina **eklenir**:
   `vdb.repl.fence=1 epoch=<n> slot=<ad> at_ms=<zaman> evidence=<kanit>`.
   Yazilamazsa terfi geri alinmaz (rol zaten uygulandi) ama mesaj
   `[UYARI: fencing kaydi yazilamadi: ...]` ile acikca uyarir.

`START REPLICATION` ile `vrrStandby` bir dugum **birincile cevrilemez**;
komut `PROMOTE gerekli (epoch tek basina yetmez)` diyerek reddeder. Yeni
slot, `vrrNone` ve `vrrPrimary` dugumler bu kapidan etkilenmez.

Fencing kurallari:

- Uygulama tarafinda `H.Epoch < S.Epoch` olan bir grup **REDDEDILIR**
  (`eski replikasyon devri`). Yani eski bir birincilin geciken gruplari
  yeni birincile sizamaz.
- Yeni bir birincil `MaxEpoch(mevcut slotlar) + 1` alir; devir monoton
  artar.
- `STOP` ve `PROMOTE` ayni `_db.lock` uzerinde serilesir; es zamanli iki
  terfi tek bir kazanana indirgenir.

**Sinirlar (durust):**

- `fence.log` kaydi bir **operator beyanidir**; kriptografik kanit,
  lease, quorum veya uzak kilit servisi **degildir**. Yazilim eski
  birincilin gercekten oldugunu dogrulayamaz.
- Epoch bir **devir sayacidir**, dagitik bir fencing token servisi
  degildir. Eski birincil hala calisiyorsa ve ag/disk erisimi varsa,
  yeni sahibin devrini gormeden yazmaya devam edebilir. Bunu yalnizca
  operatorun eski dugumu durdurmasi (guc/ag kesme, makine kapatma)
  engeller.
- Terfi otomatik degildir; hicbir zaman "birincil oldu" sinyaliyle
  kendiliginden tetiklenmez. **Otomatik failover / HA yoktur ve boyle
  sunulmaz.**
- `Epoch` slot basina ve rol dosyasinda tutulur; slot dosyasi silinirse
  devir gecmisi kaybolur (bkz. §10, yedek zorunlulugu).

### 3.1 Operator fencing proseduru (zorunlu sira)

1. Eski birincili **durdur**: uygulamayi kapat, gerekirse makineyi/agi
   kes. Yalniz `STOP` komutu yeterli **degildir** (surec yasamaya devam
   edebilir ve yerel yazma surer).
2. Eski birincilin yazamadigini **dogrula** (surec yok, disk/ag erisimi
   yok).
3. Ikincilde `PROMOTE` cagir ve kanit metnine ne yaptigini yaz
   (or. `"eski birincil A 12:40'ta kapatildi, ag baglantisi kesildi"`).
4. `fence.log` satirini kaydet; olay kaydina ekle.
5. Eski birincili geri getireceksen **once** onun slotunu/rolunu elle
   temizle; ayni `DbId`/slot ile iki birincil birakma.

### 3.2 Split-brain kabul testi

`tests/repl_v3/repl_v3.lpr` grup T bunu **iddia etmeden** gosterir:

- Kanitsiz `PROMOTE` ve bos kanit REDDEDILIR (t1, t2).
- Kanitli terfi kabul edilir ve `fence.log`'a yazilir (t3, t5).
- Terfi sonrasi yeni birincil yazar (t4).
- **Eski birincil de yazmaya devam eder (t6)** ve iki slot da
  `vrrPrimary` gorunur, yeni devir daha yuksektir (t7). Yani sistem
  split-brain'i **kendiliginden iyilestirmez**; epoch yalniz eski
  gruplarin sizmasini engeller.
- `START` ile standby terfisi REDDEDILIR, rol `vrrStandby` kalir
  (t8, t9).

Bu test "guvenli otomatik devir" degil, **sinirin dogru cizildigini**
kanitlar.

---

## 4. Sifreleme ve anahtar yasam dongusu

### 4.1 ChangeLog

- Sifreli modda gunluk kayitlari **AES-256-CTR + HMAC-SHA256** ile
  korunur (`VDbCryptoCore`; RPL-01).
- Anahtar backend'in `FKey` alanidir; `ReplLogKey` bunu disari verir.
- Anahtar yoksa sifreli gunluk acilmaz; duz metin sizintisi testte canary
  ile denetlenir (`g1`, `g9`).

### 4.2 `.vrgp` tasima gruplari

- Tasima anahtari gunluk anahtarindan turetilir:
  `ReplTransportKeyOf`, `HMAC-SHA256(master, "VDBREPL-TRANSPORT-v1")`.
  Gunluk anahtari 64 bayttan uzunsa once SHA-256 ile kisaltilir.
- Sifreleme **ayri bir surum degil**, `VDBREPL_FLAG_ENC` bayragidir.
  Baslik `VDBREPL_FLAG_ENC` ile isaretlenir; MAC 384 baytlik basligin
  tamamini ve sifreli govdeyi kapsar.
- Bozulma veya yanlis anahtar **fail-closed** davranir: grup reddedilir,
  veri uygulanmaz (`g11`, `g12`).

### 4.3 Anahtar yasam dongusu

| Olay | Davranis |
|---|---|
| Anahtar saglama | `VDB_USER_CRYPTO_DLL` ortam degiskeni / backend yapilandirmasi; RPL-11 ile korunur |
| Anahtar rotasyonu | **Desteklenmez**: eski gruplar eski anahtarla sifreli kalir; rotasyon icin slot yeniden kurulmalidir |
| Anahtar kaybi | Veri kurtarilamaz (AES anahtari yoksa sifreli gunluk/gruplar acilmaz) |
| Anahtar sizintisi | Tum sifreli gunluk ve tasima dosyalari aciga cikar; anahtar guvenli saklanmalidir |
| Ikincil kimlik | TOFU: `SourceDbId` ilk basarili grupta ogrenilir, sonra her grup ayni `DbId`'yi tasimalidir |

**Sinir:** Bu bir KMS/HKM degildir; anahtar saklama, erisim denetimi ve
rotasyon operasyonun sorumlulugundadir. FIPS/validated mode iddia
edilmez (bkz. `CRYPTO_ADR.md`).

---

## 5. Format surumleri ve eski uyumluluk politikasi

| Surum | Durum | Baslik | Aciklama |
|---|---|---|---|
| v1 (`VDBREPL_VER=1`) | **RED** | 64 bayt | sifresiz eski tasima |
| v2 (`VDBREPL_VER_ENC=2`) | **RED** | 64 bayt | sifreli eski tasima |
| v3 (`VDBREPL_VER_ID=3`) | **KABUL** | 384 bayt | DbId + slot adi + IdCrc bagli |

- v3 basligi: cekirdek 64 bayt (magic/surum/seq/ts/kind/flags/gen/boyut/
  base adi/CRC/nonce/tag/DataCrc) + kimlik blogu (`DbId` @64, slot adi
  @80, uzunluk @72, `IdCrc` @76). Kimlik blogu baslik MAC'ine dahildir.
- v1/v2 dosyalari **acik hatayla** reddedilir:
  `tasima dosyasi eski surum (kimlik bagli degil); slot yeniden kurulmali`.
  Sessizce kabul edilmez.
- Baska `DbId` -> `baska veritabanina ait (kimlik uyusmuyor)`; baska slot
  -> `baska slota ait: <ad>`. Ikincil kendi `DbId`'siyle degil, slotun
  ogrendigi `SourceDbId` ile karsilastirir.
- Dosya adi `g-<20 haneli seq>.vrgp`; taban imaji `<slot>/bases/` altinda.
- `VDBREPL_FLAG_GENBREAK`: nesil kopmasi isareti. Tasinmissa otomatik
  uygulama REDDEDILIR; taban elle `RESTORE` edilmelidir.

**Uyumluluk politikasi:** v3 tek gecerli formattir; eski tasima dosyalari
icin geriye donuk okuyucu **yoktur**. Yukseltme = slotun yeniden
kurulmasi (yeni taban + yeni slot dosyasi). Bu bilincli bir kirilma
tercihidir: kimlik baglanmamis gruplarin sessizce kabulu split-brain ve
capraz-DB karisikligina yol acabilirdi.

---

## 6. Kilit sahipligi ve kilit sirasi

Iki kilit turu vardir; ikisi de **dizin tabanli** (`CreateDir` atomiktir).

| Kilit | Yol | Korudugu islemler |
|---|---|---|
| DB kilidi | `<db>.repl/_db.lock` | `START`, `STOP`, `PROMOTE` |
| Slot kilidi | `<db>.repl/<slot>.slot.lock` | `CREATE`, `PUMP` (ship/apply), slot yazimi |

Kurallar:

- **Kilit sirasi yoktur cunku hicbir kod yolu iki kilidi ayni anda
  tutmaz.** DB kilitli islemler (`START/STOP/PROMOTE`) slot kilidini
  almaz; `PUMP` yalniz slot kilidini alir. Bu yuzden kilit hiyerarsisi
  kaynakli deadlock olusamaz. Yeni kod eklerken iki kilidi ic ice almak
  yasaktir; gerekiyorsa once DB, sonra slot sirasi belgelenmelidir.
- Sahip dosyasi `owner.txt` (PID + zaman + host) yalnizca teshis icindir;
  kilidin kendisi dizindir.
- Zaman asiminda (`VDBREPL_LOCK_MS`) bir kez **bayat kilit devralma**
  denenir: sahip ayni host'ta ve PID olu ise kilit `.stale.*` adina
  tasinir ve birakilir; canli PID veya farkli host -> devralinmaz,
  zaman asimi hatasi doner.
- `PUMP` kilit altinda slotu **yeniden okur**; bu arada bir `STOP` veya
  baska `PUMP` araya giremez. `SaveSlot` basarisizsa `PUMP` acik hatayla
  durur (RPL-06), konum ilerlemis gibi gosterilmez.

**Sinir:** Dizin kilidi ag dosya sistemlerinde (NFS/SMB) her zaman
guvenilir atomiklik sunmayabilir; paylasilan tasima dizinlerinde kilit
semantigi icin dosya sisteminin `mkdir` atomikligi dogrulanmalidir.

---

## 7. Atomik dosya degisimi (platform basina)

Tum kalici yazimlar ayni deseni kullanir
(`SaveSlot`, `WritePolicy`, `WriteGroupFile`, `CopyFileAtomic`):

1. Benzersiz gecici ad: `<hedef>.<pid>.<sayac>.tmp` (`ReplTempName`).
2. Gecici dosyaya yaz + `VDbFlushStream` (**fsync**: veri diske inmeden
   donmez).
3. `ReplReplaceFile(tmp, dst)`:
   - **Windows:** `MoveFileExW(..., MOVEFILE_REPLACE_EXISTING or
     MOVEFILE_WRITE_THROUGH)`.
   - **POSIX:** `rename(2)`.
4. `VDbFlushDir` ile dizin girdisi de senkronlanir (POSIX'te rename
   sonrasi dizin fsync'i olmadan cokme eski adi gosterebilir).
5. Herhangi bir adim basarisizsa **yalniz gecici dosya** silinir; hedef
   dosya dokunulmaz.

**Garanti:** Hedef her zaman **ya eski ya yeni tam dosyadir**; yarim
yazilmis hedef gozlenmez (RPL-05/RPL-07). Gecici dosya ve hedef ayni
dosya sistemi uzerinde olmalidir; `rename` farkli birimler arasi tasimaz.

**Sinir:** `WRITE_THROUGH`/fsync donanim onbellegini garanti eder ama
disk firmware'inin kendi hata davranisi ve ag dosya sistemi semantigi
bu belgenin kapsami disindadir.

---

## 8. ChangeLog / DB commit dayaniklilik sirasi

`ReplEnsureDurableLog` (`VDbBackendV3`) replikasyon acikken zorunlu
kilidir:

- `FDurableChangeLog := True`, `FDurableOnFlush := True`,
  `FLog.SyncGroups := True`.
- Cagri noktalari: `VdbReplStart` (yalniz birincil) ve `VdbReplPromote`.

Siralama sozlesmesi:

1. Kullanici islemi DB sayfalarini degistirir.
2. Gunluk kaydi **dayanikli** yazilir (sync).
3. Commit tamamlanir; ancak ondan sonra `PUMP`/`ShipOnce` grubu tasima
   dizinine yazar.

Yani birincilde commit edilmis bir degisiklik, tasima dosyasina henuz
yazilmamis olsa bile gunlukte dayaniklidir; yeniden baslatmada `PUMP`
onu gonderir. Degisim gunlugu silinirse (operator mudahalesi) aradaki
gruplar yoktur ve `PUMP` bosluk gorunce **DURUR, atlamaz**.

Ayrintili WAL cerceve semantigi icin `WAL_RECOVERY_AUDIT.md` ve
`BACKUP_RESTORE.md` §2'ye bakiniz.

---

## 9. Grup uygulandi, slot kaydedilmeden cokme

Ikincilde `PUMP` akisi (`VDbReplPump` -> `ApplyOnce`):

1. Gruplar kesintisiz onek olarak okunur.
2. Veri grubu: `ApplyRawGroup` **tek batch/transaction** icinde uygulanir
   (hata -> `AbortBatch`, kismi uygulama olmaz).
3. Basariliysa `ReplAppendGroup` ile ikincilin kendi gunlugune yazilir.
4. `S.LastSeq`/`S.LastTsMs` **bellekte** ilerler.
5. En sonda `SaveSlot` ile konum kalici yazilir.

**Cokme senaryosu (grup uygulandi, `SaveSlot` olmadan):** slot dosyasi
eski `last_seq`'i gosterir. Yeniden `PUMP` ayni grubu tekrar okur ve
tekrar uygular.

- `PUT`/`DELETE` islemleri **idempotent** oldugu icin veri sonucu aynidir.
- `ReplAppendGroup` her seferinde yeni bir yerel seq alir; bu nedenle
  ikincilin gunlugunde ayni mantiksal grup **birden fazla** kez
  gorunebilir (en-az-bir-kez / at-least-once semantigi).
- Grup uygulanirken ikincil cokmusse `AbortBatch` ile yarim durum
  birakilmaz; bir sonraki `PUMP` temiz baslar.

**Sinir:** Bu tasarim tam olarak-bir-kez (exactly-once) degildir; veri
idempotent oldugu icin tutarlidir, fakat gunluk tekrarlari kabul edilir.
Taban `RESTORE` sirasinda `LastSeq=0` ise taban uygulanir; aksi halde
taban bir checkpoint isaretidir.

---

## 10. Yedekleme ve geri yukleme proseduru

### 10.1 Zorunlu unsurlar

Bir replikasyon kurulumunun tam yedegi **ucunu birlikte** icermelidir:

1. Veritabani dosyasi (ve WAL/ChangeLog'u) — bkz. `BACKUP_RESTORE.md`.
2. `<db>.repl/<slot>.slot` — rol, epoch, `source_db_id`, `last_seq`.
3. `<db>.repl/mode` — kalici rol/epoch politikasi.
4. `<db>.repl/fence.log` — terfi onaylari/kanitlari (denetim izi;
   yoksa da yedek gecerlidir ama terfi gecmisi kanitsiz kalir).

Slot dosyasi veya `mode` atlanirsa, geri yuklenen ikincil yanlis devirle
acilabilir ya da yanlis rol okuyabilir. Tasima dizinindeki `bases/` altinda
taban imaji varsa o da yedeklenmelidir.

### 10.2 Rutin yedek

- Veritabani **kapaliyken** dosya kopyasi en guvenli yoldur; acikken
  saglanan tutarli yedek icin projenin yedek API'si/kapisi kullanilir
  (`backup_restore` kapisi, B0-B24).
- Sifreli kurulumda **anahtar yedegi ayri ve guvenli** tutulur; anahtarsiz
  yedek acilamaz.

### 10.3 Geri yukleme

1. Veritabani dosyasini + ChangeLog'u yerine koy.
2. `.repl/<slot>.slot` ve `.repl/mode` dosyalarini geri koy.
3. Ikincil ise: `PROMOTE` **yapmadan** ac; rol dosyasi salt-okunur
   baslatir. Yazmak gerekiyorsa acik `PROMOTE` calistir.
4. Birincil ise: `START REPLICATION` ile slotu yeniden etkinlestir;
   `Epoch` monoton artar.
5. `GENBREAK` isaretli ya da taban gerektiren bir durumda otomatik
   uygulama reddedilir; taban imajini elle `RESTORE` et, sonra `PUMP`
   calistir.

### 10.4 Dogrulama

Geri yukleme sonrasi `Verify` ve `repl_v3` kapisinin ilgili kontrolleri
calistirilmalidir. "Basarili kopya" tek basina kanit degildir; okunabilir
ve dogrulanabilir olmasi gerekir.

---

## 11. Gecikme ve saglik tanisi (R-61)

`VdbReplHealth(db, H, msg)` **salt okunur** bir tanidir: hicbir dosya
yazmaz, kilit almaz, rol degistirmez. `False` donerse raporlanacak slot
yoktur ya da tasima yolu guvenlik denetiminden gecmemistir (`msg` nedeni
soyler; R-59).

| Alan | Birincil | Ikincil |
|---|---|---|
| `SourceSeq` | yerel ChangeLog'un en buyuk seq'i | tasima dizinindeki en buyuk grup seq'i |
| `LocalSeq` | tasinan son seq | uygulanan son seq |
| `GapSeqs` | `SourceSeq - LocalSeq` (`>= 0`) | ayni |
| `NewestGroupAgeMs` | en yeni `.vrgp` dosyasinin yasi | ayni |

Durumlar (`State`):

- `vhsNoSlot`: hicbir slot rol tasimiyor.
- `vhsStopped`: slot var ama `Running=False` (R-57); sayilar kismidir.
- `vhsNoTransport`: tasima dizini yok ya da kaynak seq bilinmiyor.
- `vhsBacklog`: `GapSeqs > 0`.
- `vhsCurrent`: `GapSeqs = 0`.

**Esik yoktur.** "Kac grup geride olmak kabul edilebilir" bir operasyon
politikasidir; arac yalniz gercek sayilari verir, otomatik alarm veya
failover uretmez. Birincil `GapSeqs` bir seq araligidir, kayit sayisi
degildir: iki seq arasinda birden fazla degisiklik olabilir.

Sinirlar:

- `NewestGroupAgeMs` DOS zaman damgasindan gelir: yerel saat, ~2 sn
  cozunurluk, saat geri alinirsa 0'a kirpilir. Yakit gostergesidir, adli
  bir olcum degildir.
- Gunluk kirpildiktan sonra birincil `SourceSeq` dusebilir; `GapSeqs`
  negatife inmez ama "gercek kayip" degil "mevcut aralik" olarak
  okunmalidir.
- Tani, ikincinin grubu ne zaman uyguladigini soylemez (uygulama zamani
  kalici saklanmaz); yalniz en yeni grubun yasini verir.
- Tasima dizini bir baglanti (reparse) ise tani REDDEDILIR; R-59 ile
  ayni sinir gecerledir.

---

## 12. Ack'e bagli saklama (retention) budamasi (R-62)

Tasima dizini (`<dest>/<slot>/g-<seq>.vrgp`) ve kaynak ChangeLog sonsuz
buyumesin diye **ikincilin kalici konumuna (ack)** bagli bir budama vardir.
Budama OTOMATIK DEGILDIR: operator acikca cagirir.

### 12.1 Ack dosyasi

Ikincil, `SaveSlot` basarili olduktan sonra `<dest>/<slot>/ack` dosyasini
atomik olarak yazar (gecici dosya + `MoveFileEx`/`rename` + dizin fsync):

```
vdb.repl.ack=1
slot=<slot adi>
source_db_id=<birincil DbId>
seq=<uygulanan son seq>
mac=<hex HMAC-SHA256>
```

`mac = HMAC-SHA256(tkey, "VDBREPL-ACK-v1|<slot>|<dbid>|<seq>")`, `tkey`
tasima gruplarinda kullanilan anahtardan (`VDBREPL-TRANSPORT-v1`) turetilir.
Ack, **kalici slot konumundan SONRA** yazilir: once yazmak, slot dosyasi
kaydedilemezse birincile "uygulandi" yalani soylerdi. Ack yazilamazsa PUMP
sonucu degismez; mesaja `[UYARI: ack yazilamadi: ...]` eklenir ve budama
guvenli tarafta kalir (ack yok = silme yok).

### 12.2 `VdbReplPrune` — API-seviyesi sinir

Budama **yalniz API'den** cagrilir:

```pascal
VdbReplPrune(db, Result, Msg)  // TVdbReplPruneResult
```

SQL yuzeyi YOKTUR: `PRUNE` anahtar sozcugu lexer/parser/dispatch degisikligi
gerektirir; bu surumde eklenmedi. Bir SQL komutu beklemeyin.

Onkosullar (hepsi saglanmazsa **hicbir sey silinmez**, `Msg` nedeni soyler):

1. Etkin slot **birincil** olmali (ikincil budama yapamaz).
2. Slot kilidi alinir ve slot kilit altinda yeniden okunur.
3. Tasima dizini mevcut ve reparse/symlink degil (R-59).
4. `ack` var, surum `1`, slot ve `source_db_id` eslesiyor, MAC gecerli,
   `seq >= 1`. Bozuk/eksik/imzasiz ack → RED.
5. `ack.seq` slotun `LastSeq`'ine kirpilir (ileri bir ack kabul edilmez).
6. `LastSeq >= logMax` olmali: tasinmamis grup varken budama reddedilir
   ("tasinmamis grup var ... once PUMP").
7. Budamadan once TAZE taban imaji alinir (`ReplEnsureLogBase`: checkpoint +
   BASE kaydi), boylece silinen onek bir tabanla kapsanir ve PITR zinciri
   kirilmaz.

Silme kurallari:

- Tasima dizini: en kucuk seq (taban isareti) ve `seq >= ack` olan her grup
  korunur; yalniz aradaki `minSeq < seq < ackSeq` dosyalari silinir.
  `bases/` dizinine **dokunulmaz**.
- Kaynak ChangeLog: `VdbLogPruneToSeq(path, ackSeq, KeepBases=1, ...)`.
  `keepFrom = max(en yeni taban seq, ackSeq)`, sonra `KeepBases` taban-tabani
  kurali; yalniz ONEK segmentler silinir, en yeni segment her zaman korunur.

### 12.3 Sonuclari ve operasyonel uyarilar

- Zaten ack'lemis bir ikincil budamadan sonra normal calismaya devam eder.
- **Yeni ya da yeniden kurulan (re-seed) bir ikincil** budanmis bir onegin
  altindan baslayamaz: PUMP acik bir bosluk hatasi verir ("sirada bosluk",
  "slot yeniden kurulmali"). Sessiz atlama YOKTUR; ikincil yeniden
  tohumlanmalidir (yeni taban + `START REPLICATION ... STANDBY`).
- Sifreli olmayan veritabaninda `tkey` bostur; MAC o durumda butunluk
  garantisi degil, "tasima yolu guvenilir kanal" varsayimidir. Guvenilmeyen
  bir dizinde sifreleme kullanin.
- `ack` dosyasi elle duzenlenirse MAC tutmaz ve budama reddedilir; budama
  icin ack'i elle "ileri sarmak" mumkun degildir (anahtar gerekir).
- Budama geri alinamaz; silinen grup dosyalari yedekten gelmedikce geri
  gelmez. Once `VdbReplHealth` ile gecikmeyi, sonra yedegi dogrulayin.

---

## 13. Bilinen sinirlar (ozet)

| Konu | Sinir |
|---|---|
| Failover | Otomatik degil; operator karari gerekir |
| Split-brain | Ag protokoluyle engellenmez; disiplin + epoch |
| Anahtar rotasyonu | Desteklenmez; slot yeniden kurulur |
| Eski format | v1/v2 okunmaz; yeniden kurulum gerekir |
| Tam olarak-bir-kez | Yok; idempotent en-az-bir-kez |
| Paylasilan FS kilidi | `mkdir` atomikligine baglidir |
| Reparse/symlink | Yol boyunca reddedilir (R-59); TOCTOU teorik penceresi kalir |
| Gecikme tanisi | Esik/alarm yok; DOS zaman cozunurlugu; uygulama zamani saklanmaz (R-61) |
| Saklama/budama | Ack'e bagli ve YALNIZ API (`VdbReplPrune`); SQL yuzeyi yok; geri alinamaz (R-62) |
| Sifresiz DB'de ack | Bos HMAC anahtari = butunluk degil, guvenilir kanal varsayimi (R-62) |
| Production statu | Sertifikasyon/iddia yok |

Bu belge bir davranis sozlesmesidir; yeni bir ozellik eklerken ilgili
maddeyi ve `tests/repl_v3/repl_v3.lpr` kontrolunu birlikte guncelleyin.
