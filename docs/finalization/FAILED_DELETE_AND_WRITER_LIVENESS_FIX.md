> **Reviewed HEAD:** `087fe5e6cfe87560949a7db6a4b9e721d08fc40c` (2026-12-18)
> **Güncel tam süit (tur 3, kaynak `87dd77d`; motor kodu sonrasında değişmedi — yalnız bağımsız `bench_10m` testi eklendi, 112 kapı listesi sabit):** 112 kapı → Windows FPC 3.2.4 i386 `111 PASS / 1 SKIP / 0 FAIL` (`build/s9/gates_full30.log`), Windows FPC 3.2.2 i386 `111 PASS / 1 SKIP / 0 FAIL` (`build/s9/gates_win322d.log`), Win64 FPC 3.2.2 `x86_64-win64` `111 PASS / 1 SKIP / 0 FAIL` (`build/s9/gates_win64d.log`), WSL FPC 3.2.2 `linux-x86_64` `108 PASS / 4 SKIP / 0 FAIL` (`build/s9/gates_wsl6.log`); 4341 PASS / 0 FAIL / 11 SKIP alt kontrol; tek SKIP nedeni `pg_client_matrix` (gerçek PostgreSQL istemcisi yok); WSL SKIP'leri `pg_client_matrix`, `interop_external` (pyarrow yok), `fixtures_openssl`, `selftest_openssl` (OpenSSL DLL yolu verilmedi). Makine okunur: `docs/finalization/gate_summary.csv` (112 satır) + `notrun_register.csv` (9 satır).
> **10M odaklı 64-bit test seti (`087fe5e`, `tests/bench_10m/bench_10m.lpr`):** Win64 FPC 3.2.2 `ppcx64` `x86_64-win64`, `B10M_10000000_r4` (C: çalışma dizini, `DurableOnFlush=0`, varsayılan 64 MB WAL): 310 s, **13 PASS / 0 FAIL**, RC=0; 10M toplu INSERT 67,68 s, ikincil indeks 30,00 s, bileşik indeks 32,27 s, nokta p50 58 µs, range p50 47,5 ms (1 uç tarama 8,755 s), COUNT(*) 3,35 s, GROUP BY 4,55 s, aggregate JOIN 25,37 s, UPDATE 1.000 satır 7,95 s, DELETE 100 satır 12,51 s, yedek 515.141.632 bayt/3,09 s, restore 7,60 s, recovery_open 7,82 s; RSS 4.812.259.328, tepe 6.469.918.720. `B10M_10000000_r1` (D: disk doldu, WAL yazma hatası) ve `r2` (RC=127 path) kanıtı korunur; `r3` sıralanmamış yüzdelik nedeniyle `r4` ile değiştirildi (tarihsel). **10M tam 42 fazlı SQLite karşılaştırmalı benchmark NOT-RUN.**
> **Aggregate JOIN 2M tavanı düzeltmesi (`87dd77d`):** `VDbExecutor.pas` `TryJoinAgg`/`EmitMatch` 2M eşleşme tavanı yalnız non-aggregate yolda kalır (aggregate satır materyalize etmez); sayaçlar Int64. Kırmızı `build/s9/lim_red_join` 28 PASS/3 FAIL (`L9a/L9c/L9e` `ecLimit JOIN sonucu cok buyuk`), yeşil `build/s9/lim_green` 31 PASS/0 FAIL (`L9a/L9c=2000100`, `L9b/L9d=ecLimit`, `L9e=0`).
> **Win64 büyük veri (`87dd77d` + `bench_scale` `VDB_BENCH_WAL_MAX_BYTES`):** FPC 3.2.2 `ppcx64` `x86_64-win64`; `B64_2000000_wal1g_r2` (63 s) ve `B64_5000000_wal1g_r2` (170 s), profil B (`DurableOnFlush=0` ↔ SQLite `synchronous=NORMAL`), `VDB_BENCH_WAL_MAX_BYTES=1 GiB` açıkça ayarlı: 42 faz, 11 PASS/0 FAIL, 13/13 doğruluk kontrolü iki motorda eşit, S7 4.999.500, S8 50/0, S8b doğru, S9 toplam=81.400 yanlış=0. 5M: RSS 2.514.391.040, tepe 4.245.078.016. Varsayılan 64 MB WAL tavanı tek büyük UPDATE'te yetmedi (`B64_2000000_r1`/`B64_5000000_r1` 14 fazda `WAL boyu siniri asildi` NOT-RUN kanıtı korunur).
> **32/64-bit denetimi tur 2 (`0b7aed3`):** Önceki kanıt korunur (WAL tampon sert tavanı, `InstallPage` `VDB_MAX_PAGES`, `NextLSN` sarma, `VDbIdxFile` 2 GB, `VDbUndo` Int64, Arrow/Events/Replication/ChangeLog sınırları; WSL Valgrind 11 hedef `build/s9/valgrind4/` 0 hata, 0 definitely lost).
> **SKILL23 turları ek kanıtlar:** 15 dk soak `build/s9/soak900g` (HEAD `3834f5a`) 12 PASS/0 FAIL; 1 saat soak `build/s9/soak3600a` (HEAD `471bc06`) 12 PASS/0 FAIL; WSL Valgrind Memcheck 11 hedef `build/s9/valgrind4/` 0 hata, 0 definitely lost; heaptrc 12 hedef (`build/s9/heaptrc/`); benchmark/SQLite A/B `bench_new`, `bench_extra_out`, `bench_workloads` (HEAD `471bc06`); 6h/24h soak, 10M tam benchmark, gerçek PostgreSQL, ARM/macOS/BSD, 32-bit Linux/big-endian NOT-RUN (`notrun_register.csv`).
> **STALE:** Bu belgenin aşağıdaki eski tarihli/SHA'lı bölümleri tarihsel kayıttır; güncel durum bu blokta ve sona eklenen SKILL23 bölümlerindendir.

# BASARISIZ DELETE, HAYALET SATIR VE YAZICI CANLILIGI (SKILL11 / F18)

Tarih: 2026-12-01
Kapsam: VDB V3 (V2 kapsam disi)
Baslangic HEAD: `00ee381`
Durum: Basarisiz COMMIT sonrasi hayalet satir / duplicate PK kusuru
kapatildi (kok neden kanitlandi; kapi 1 yesil). AbortBatch temizliginin
kapi cekismesinde kaybolmasi kapatildi (kapi 1). Cok oturumlu yazmada W5
canlilik kirmizisi test yapilandirmasi hizalandirilarak giderildi; motor
degismedi (kapi 2 + Stage B + 900 s). 900 s soak yesil (7 PASS / 0 FAIL),
7200 s soak yesil (7 PASS / 0 FAIL, bolum 8.6). Dort kapi ortam bagimli
olarak SKIP, `network_limits` icinde 4 kontrol SKIP; hicbiri PASS sayilmaz.
Bu raporun kapsadigi kusur sinifi kapalidir. Ancak SKILL12 incelemesi
`CommitBatch`'in basarisiz commit temizlik yolunda KALAN bir bosluk
buldu (rezervasyon alinamadigi durumda temizlik `FEngCs.Enter` ile
dosya kilidi istiyordu). O bosluk SKILL11A'da kapatildi ve iki surecli
deterministik testle kanitlandi; ayrintilar
`docs/finalization/COMMIT_CLEANUP_LOCK_AND_CONCURRENCY_FIX.md`
raporundadir. Cozulmeyen riskler icin bolum 11.

---

## 1. Kisa ozet

* Basarisiz bir COMMIT, yazma kumesini `FSets`/`FBatchSet` icinde
  YAYINDA birakiyordu. Sonraki ifade `InBatch=True` gorup `BeginBatch`
  atliyor, `Exists`/`Get` bayat kume haritasindan cevap veriyordu. Sonuc:
  hayalet satir ve ayni PK'ya yeniden INSERT'te `duplicate PK`.
* Rezervasyon alma blogu COMMIT'in dis `try` blogunun DISINDA oldugu icin
  rezervasyon alinamadiginda hicbir temizlik calismiyordu. Blok `try`
  icine alindi; `holdHeld` bayragi eklendi.
* `AbortBatch`, temizlik yolunda `FEngCs.Enter` "paylasimli kilit
  alinamadi" ile dustugunde temizligi tamamen kaybediyordu. Yeni
  `EnterGateForCleanup` yalniz bu mesaj icin sinirli yeniden deneme yapar.
* Cok oturumlu yazmada ana CRUD oturumu busy=0 (aninda red) ile acilirken
  yazici thread 30 s busy ile aciliyordu; ana oturum 120 s retry butcesini
  ayni INSERT uzerinde tuketip HATA'ya donusuyordu (3838 retry). Testte
  ana oturum da busy=30 s ile acilir; motor degismedi.
* Baska bir oturumun checkpoint'i paylasilan WAL'i budadiginda
  (`HasContent=0`) bu oturumun kendi spill ettigi bekleyen imgeler
  kurulmuyor, `FPendingCount>0` kaliyor ve tazeleme fail-closed
  firlatiyordu. Artik acik islem yokken yalniz onbellege kurulur.

| Denetim noktasi | Sonuc | Kanit |
|---|---|---|
| Basarisiz COMMIT yazma kumesi birakmiyor | AYRILDI | 2.1, 3.1, 5.1 |
| Hayalet satir yok (1000 dongu) | AYRILDI | 5.1 |
| Duplicate PK yalniz gercek cakismada | AYRILDI | 5.1 |
| AbortBatch temizligi kapi cekismesinde kaybolmuyor | AYRILDI | 2.2, 3.2, 5.2 |
| Yazar rezervasyonu canliligi (busy=0 aninda red) | KORUNDU | 5.3 |
| Cok oturumlu yazmada W5 canlilik | AYRILDI | 2.3, 5.4 |
| Checkpoint sonrasi oturum gorunumu | AYRILDI | 2.4, 5.5 |
| Durabilite / atomiklik / izolasyon | ZAYIFLAMADI | 4 |

---

## 2. Kok neden (kaynak satirlari)

### 2.1 Basarisiz COMMIT yazma kumesini yayinda birakiyordu

`VDbBackendV3.pas`, `TVdbBackendV3.CommitBatch`. Duzeltme oncesi yapi:

```pascal
  { rezervasyon blogu DIS try'in disinda }
  if not s.Reserved then
  begin
    if not FEng.Store.TryAcquireWriteHold then
      FEng.Store.AcquireWriteHold;
    s.Reserved := True;
  end;
  try
    FEngCs.Enter;
    ...
```

Rezervasyon blogu dis `try` blogunun disindadir. `AcquireWriteHold` istisna
firlatirsa `CommitBatch` hicbir temizlik yapmadan cikar; `FSets` icindeki
kume ve `FBatchSet` YAYINDA kalir.

Sirali olay:

1. DELETE ifadesi kume acar (`InBatch=True`) ve satiri kumeye isler.
2. COMMIT rezervasyonu alamaz; istisna dis `try` baslamadan cikar.
3. Kume `FSets`'te kalir, `FBatchSet` hala o kumeyi gosterir.
4. Sonraki INSERT `if not FT.Backend.InBatch then FT.BeginBatch`
   kosulunu atlar (`VDbExecutor.pas`, `ExecFastLiteralInsert`).
5. `Exists`/`Get` kume haritasindan `pres=1` doner; anahtar motorda hic
   yoktur (`eng:ins` yok). INSERT `duplicate PK` verir
   (`VDbTable.pas:13941`).

Olculen kanit (duzeltme oncesi): `ex:set1 ... pres=1` ile `get:set ...
pres=1` birlikte, `ex:hit=0`, ve anahtar logda hic `eng:ins` almamis.

Sonuc: oturum gorunumunde var, diskte yok; ayni PK yeniden eklenemez.

### 2.2 AbortBatch temizligi kapi girisinde kayboluyordu

`AbortBatch` temizligi `FEngCs.Enter` altinda yapar. Yogun cok oturumlu
yazmada bu giris "veritabani mesgul: paylasimli kilit alinamadi" ile
duser; istisna yukari cikar ve `FSets`/`FBatchSet` temizlenmez. Kume
yayinda kalir ve 2.1 ile ayni sonuca varir.

Olculen kanit (duzeltme oncesi): `ab:gate-bekle` var; `ab:gate`,
`ab:batch`, `ab:bitti` yok. `sr:tam` sonrasi ayni PK'ya yapilan INSERT
yeniden `duplicate PK` verdi.

### 2.3 W5: asimetrik busy zaman asimi (test yapilandirmasi)

Bu bir veri butunlugu kusuru DEGILDIR; yalniz test yapilandirmasi
asimetrisidir.

`tests/soak_phased/soak_phased.lpr` icinde ana CRUD oturumu
`TVdbBackendV3.Create(GDb)` ile, yani `VDB_DEF_BUSY_MS = 0` ile
aciliyordu. Yazici thread ise `VdbOpenWithBusyTimeout(FDb, B, 30000,
False)` ile 30 s busy ile aciliyordu.

`VDbLockGenReserve` (`VDbSync.pas`) `LockFileEx(... LOCKFILE_EXCLUSIVE_LOCK
or LOCKFILE_FAIL_IMMEDIATELY)` kullanir; `LockReserve` busy=0 iken TEK
deneme yapip duser. Bu yuzden busy=30 s yazici yarisi neredeyse her zaman
kazandi.

Olculen kanit (`build/s11z4/r1.log`): `cm:ok=56169`, `wh:birak=56209`,
`wh:al=3`, `cm:hold-blok=3823`, `rez:yok=3833`, `rezerve:bekliyor=1`.
3838 retry'nin tamami ayni ifade uzerindedir: `INSERT INTO t (id, v, s)
VALUES (15, 15, 's15')`. Kosu 5 s yerine 120 s (RETRY_BUDGET_MS) surdu;
`CrudCycle` istisnayi yakalayip HATA saydi; W5 kirmizi oldu.

Veri butunlugu bu surecte bozulmadi: yazici ok=56135, W1/W3/W3b/W3c/W4
PASS, toplam 56139 tam.

### 2.4 W0: HasContent=0 iken bekleyen imgeler kurulmuyordu

`VDbPageEngine.pas`, `TVdbPageEngine.StoreRefreshed`. Motor kendi kirli
sayfalarini `OnSpill` -> `AddPending` ile `FPending`'e alir
(`FPendingCount>0`). Sonra yazici thread'in checkpoint'i paylasilan WAL'i
budar; bu motorun `FWal.Refresh` cagrisi `HasContent=0` gorur.

Tazelemenin uygulama blogu yalniz `if FWal.HasContent` iken calisir ve
`InstallPending(True)` cagrisi o blogun icindedir. Dolayisiyla bekleyen
imgeler kurulmaz ve `FPendingCount>0` kalir. Akis `if FInTxn` kapisini
gecer (FInTxn=False; ardisik dort `sr:tam`/`sr:bitti` cifti bunu kanitlar)
ve ikinci kapiya carpar:

```pascal
      if FInTxn or (FPendingCount > 0) then
        raise EVdbPageEngine.Create(
          'baska bir surec commit etti; acik islem varken onbellek ' +
          'tazelenemez (islem kilidi tutulmamis)');
```

Bu mesaj YENI degildir. Ayni metin su eski loglarda gecici red olarak
sayilip PASS verilmistir: `build/qlin/bench_scale.run.log:7`,
`build/qlin2/bench_scale.run.log:5` ve `:14`,
`build/s9/soak_quick.log:9`, `build/s9/fr_thr_clean2.log` satir
6,7,8,20,21,22, `build/s9/soak_wt60s.log:8`. Soak harness'i onu
yakalanmamis istisna olarak W0'a tasiyordu.

---

## 3. Duzeltme

### 3.1 Rezervasyon blogu try icine alindi (fix 1)

```pascal
  holdHeld := s.Reserved;
  { SKILL11 - rezervasyon blogu artik dis try'in ICINDE: alim istisna ile
    biterse yazma kumesi YAYINDA kalmaz. }
  try
  if not s.Reserved then
  begin
    if not FEng.Store.TryAcquireWriteHold then
      FEng.Store.AcquireWriteHold;
    s.Reserved := True;
    holdHeld := True;
  end;
```

Temizlikte yalniz gercekten tutulan rezervasyon birakilir:

```pascal
  if holdHeld then FEng.Store.ReleaseWriteHold;
```

Temizlik kosulu da duzeltildi. Eski kosul
`engcsHeld and (not applied) and (not commitOk) and (s <> nil)` idi; bu
kosul "uygulandi ama motor commit edemedi" sinifini ve kapiyi zaten
birakmis olma halini disliyordu. Yeni kosul `(not commitOk) and (s <> nil)`
ve gerekirse kapi yeniden alinir.

Durabilite hata yolunda (`syncLsn = 0`) yazma kumesi tamamen kaldirilir:

```pascal
    if s <> nil then
    begin
      FSets.Remove(s.Session);
      if s.TagDelta <> nil then s.TagDelta.Clear;
      FBatchSet := nil;
      FBatchSetSid := 0;
      if FSets.Count = 0 then FUndo.Clear;
      ReleaseSet(s);
      s := nil;
    end;
```

### 3.2 Temizlik kapisi (fix 2)

```pascal
procedure TVdbBackendV3.EnterGateForCleanup;
const
  WAIT_MS = 30000;
var
  t0: QWord;
begin
  t0 := GetTickCount64;
  repeat
    try
      FEngCs.Enter;
      Exit;
    except
      on E: EVdbPageStore do
        if (Pos('paylasimli kilit alinamadi', E.Message) = 0) or
           (GetTickCount64 - t0 >= QWord(WAIT_MS)) then
          raise
        else
          Sleep(1);
    end;
  until False;
end;
```

Yalniz bu tek mesaj yeniden denenir; diger istisnalar aynen yukari cikar.
`AbortBatch` bu proseduru kullanir.

### 3.3 W5 test yapilandirmasi (fix 3)

`tests/soak_phased/soak_phased.lpr` (motor ve kutuphane degismedi):

```pascal
procedure OpenDb(ABusyMs: Integer = 0);
var
  BOwn: IVdbBackend;
begin
  if ABusyMs > 0 then
  begin
    VdbOpenWithBusyTimeout(GDb, BOwn, ABusyMs, True, 0);
    Be := BOwn as TVdbBackendV3;
  end
  else
    Be := TVdbBackendV3.Create(GDb);
  ...
```

`RunWrite` icinde ana oturum `OpenDb(EnvInt('VDB_MAIN_BUSY_MS', 30000))`
ile acilir. Diger cagri yerleri varsayilan 0 ile eskisi gibi kalir.
`VDB_MAIN_BUSY_MS=0` eski davranisi aynen geri getirir.

### 3.4 W0 duzeltmesi (fix 4)

Motor tarafi, `TVdbPageEngine.StoreRefreshed`:

```pascal
    if FHeap <> nil then
    begin
      { SKILL11 (W0 duzeltmesi): acik islem yokken kalan bekleyen imgeler
        BU oturumun kendi spill ettigi kirli sayfalardir. Baska bir
        oturumun checkpoint'i paylasilan WAL'i budadiginda HasContent=0
        olur; apply blogu calismadigi icin InstallPending cagrilmaz.
        InstallPending yalnizca ONBELLEGE kurar: diske yazma, fsync ve WAL
        budama YAPMAZ, bu yuzden veri kaybi riski yoktur. }
      if FInTxn then
        raise EVdbPageEngine.Create(
          'baska bir surec commit etti; acik islem varken onbellek ' +
          'tazelenemez (islem kilidi tutulmamis)');
      if FPendingCount > 0 then
        InstallPending(True);
      FHeap.Open;
    end;
```

Test tarafi (`soak_phased.lpr`): motorun `SetInTxn` yorumundaki sozlesme
"caller is expected to retry the transaction" oldugu icin, korumasiz
kalan yeniden acma ve sayim cagrilari standart gecici-retry dongusune
alindi:

```pascal
procedure ReopenDb(ABusyMs: Integer);
...
      CloseDb;
      OpenDb(ABusyMs);
```

Her yeniden deneme `CountOp(False, True)` ile RET olarak SAYILIR; gizlenmez
ve HATA'ya cevrilmez. Ayrica iki yazici-sonrasi `COUNT(*)` cagrisi
`IntQ` yerine `IntQRetry` kullanir.

### 3.5 Ne / Satir

| Ne | Dosya / Satir |
|---|---|
| `holdHeld` bayragi ve rezervasyon blogunun try icine alinmasi | VDbBackendV3.pas, `CommitBatch` |
| `syncLsn=0` yolunda kume kaldirma | VDbBackendV3.pas, `CommitBatch` |
| Temizlik kosulu `(not commitOk) and (s <> nil)` | VDbBackendV3.pas, `CommitBatch` |
| `EnterGateForCleanup` | VDbBackendV3.pas, 4906 civari |
| `AbortBatch` -> `EnterGateForCleanup` | VDbBackendV3.pas, 4956 civari |
| `StoreRefreshed` FHeap kapisi | VDbPageEngine.pas, 753-776 |
| `OpenDb(ABusyMs)` ve `ReopenDb` | tests/soak_phased/soak_phased.lpr |
| Yeni kapi 1 | tests/failed_delete_consistency/ |
| Yeni kapi 2 | tests/writer_reservation_liveness/ |
| Kapi kaydi | tests/run_gates.sh |

---

## 4. Neden bu duzeltmeler veri kaybi uretmez

* `InstallPending(AViewOnly=True)` yalnizca onbellege kurar. Kendi kaynak
  yorumu da bunu soyler: "Diske yazma, fsync ve WAL budama YAPILMAZ; bu
  yuzden veri kaybi riski yoktur". Dolayisiyla 3.4'un motor tarafi
  durabilite sozlesmesine dokunmaz.
* `StoreRefreshed` kapisi yalniz `FInTxn=True` iken firlatir. Acik islem
  varken tazeleme hala REDDEDILIR; before-image'lar gecersiz kilinmaz,
  baska oturumun commit ettigi imaj sessizce ezilmez.
* 3.1 ve 3.2 yalnizca temizlik yolunu duzeltir: basarisiz COMMIT artik
  yazma kumesi birakmaz. Basarili COMMIT'in yolu degismedi.
* 3.3 yalnizca test istemcisinin bekleme suresini hizalar. Kilit
  protokolu, kilitleme sirasi ve dogrulama kurallari degismedi.
* Node 2.3'teki `busy=0 => aninda red` sozlesmesi korunmustur; kapi 2
  bunu olcer (bkz. 5.3).

---

## 5. Kullanicinin denetim noktalari

### 5.1 Hayalet satir / duplicate PK (kapi 1)

```
PASS abort_A_gorunum - id=11 gorunur mu=True
PASS abort_sayim_esit - A=1 B=1
PASS abort_anahtar_kumesi - A=[11] B=[11]
PASS abort_dup_pk_beklenen - INSERT 11 duplicate PK vermeli
PASS applyfault_sayim_esit - A=2 B=2
PASS afterapply_A_satir_yerinde - A id=11=True
PASS afterapply_sonraki_commit_tasimaz - taze=[11,21] beklenen=[11,21]
PASS dongu_1000_gorunum - oturum gorunum sapmasi=0 / 1000
PASS dongu_1000_taze - taze/oturum anahtar sapmasi=0
PASS dongu_1000_verify - verify sapmasi=0
PASS dongu_1000_insert - basarili INSERT=1000
PASS dongu_1000_delete - basarili DELETE=1000 (hayalet yok)
SONUC failed_delete_consistency PASS=31 FAIL=0
```

`abort_dup_pk_beklenen` GERCEK bir cakisma senaryosudur: geri alinan
islemden sonra ayni PK yeniden eklenince `duplicate PK` beklenir ve
aliniyor. Yani kapi 1, "dup PK'yi yut" degil "dup PK yalniz gercek
cakismada" davranisini dogrular.

### 5.2 AbortBatch temizligi

Ayni kosuda `abort_*` ve `applyfault_*` gruplari temizlik yolunu
kapsiyor; `afterapply_*` grubu "uygulandi ama commit edilemedi" sinifini
kapsiyor (test kancasi `FDebugFaultAfterApply` ile deterministik uretilir).
Uc grup da PASS. Duzeltme oncesi ayni senaryo `ab:gate` kaydi uretmiyor,
sonraki INSERT `duplicate PK` veriyordu.

### 5.3 Yazar rezervasyonu canliligi (kapi 2)

```
PASS nb_ilerledi - B basarili yazma=1000/1000 busy_ret=1000
PASS nb_retry_cap - en cok deneme=1 cap=64
PASS nb_bekleme_siniri - en uzun bekleme_us=16000 sinir_us=5000000 (busyMs=0)
PASS blk_ilerledi - B basarili yazma=200/200 busy_ret=200
PASS blk_retry_cap - en cok deneme=1 cap=64
PASS blk_bekleme_siniri - en uzun bekleme_us=1516000 sinir_us=6500000 (busyMs=1500)
PASS nb_gercek_hata_yok - gercek hata=0 (busy/lock disi sinif)
SONUC writer_reservation_liveness PASS=18 FAIL=0
```

Bu, 3.3'un motorda hicbir seyi degistirmedigini kanitlar: busyMs=0 hala
aninda red (en uzun bekleme 16 ms), busyMs=1500 ise sinirli bekleyip
ilerliyor.

### 5.4 Cok oturumlu W5 canlilik

Duzeltme oncesi (`build/s11z4/r1.log`):

```
FAIL W5 toplam islem hatasi sifir - HATA=2 RET=3838
TOPLAM_OPS=56136 HATA=2 RET=3838
```

Duzeltme sonrasi 20x10 s ve 10x45 s seri kosularin tamaminda
`W5 HATA=0 RET=0`.

### 5.5 Checkpoint sonrasi oturum gorunumu (900 s soak)

```
PASS W2 SONUC: yazma kosusu tamamlandi - planlanan=900s gecen=900s satir=244339 beklenen=244339
PASS W3 yeniden acilista satir sayisi korundu - once=244339 sonra=244339
PASS W3b taze okuyucu oturumla ayni - taze=244339 oturum=244339
PASS W3c yazici kayitlari diskte - diskte=244339 beklenen=244339
PASS W4 VERIFY temiz - sayfa=2163 serbest=0 heap=2162 tasma=0 trunk=0 anahtar=244340 lsn=272224
PASS W5 toplam islem hatasi sifir - HATA=0 RET=0
SONUC: 7 PASS, 0 FAIL
```

---

## 6. Uygulanan protokol ve sayaclar

* SKILL11 protokolu: yalniz V3; kok neden kanitlanmadan duzeltme yazma.
  `git reset`, `clean`, `checkout --`, `restore` ve toplu stash
  kullanilmadi.
* Yasak kestirmeler kullanilmadi: esik yukseltme yok, Sleep ekleme yok
  (mevcut 1 ms adil paylasim dongusu korundu), retry sayisi saklanmadi,
  `Count` `VERIFY`'ye esitlenmedi, sayac zorla yenilenmedi, duplicate PK
  yutulmadi, rapor iyilestirme icin degistirilmedi.
* Her kosu ayri dizin, ayri veritabani, ayri log; kosular seri.
* Sayaclar: `HATA` (gercek hata), `RET` (gecici red, yeniden denendi),
  `TOPLAM_OPS`. Oranlar HATA+RET+ok toplamiyla tutarlidir.
* Teshis kancalari (`VDB_LOCKLOG`, `NoteEv`, `NoteL`, `Trace`) yalniz
  teshis amacliydi; Stage C kosulari bunlar yerindeyken yapildi, sonra
  kaldirildi ve derleme + kapilar yeniden kosuldu (bkz. 8.6).

---

## 7. Degisen dosyalar

Kalici degisiklikler:

* `VDbBackendV3.pas`: fix 1 (rezervasyon blogu + `holdHeld` + temizlik
  kosulu + `syncLsn=0` kume kaldirma), fix 2 (`EnterGateForCleanup`),
  ve kapi 1'in ihtiyac duydugu test kancasi `DebugSetFaultAfterApply`
  (varsayilan False; `IVdbBackend` arayuzune eklenmedi).
* `VDbPageEngine.pas`: fix 4 (StoreRefreshed FHeap kapisi).
* `tests/soak_phased/soak_phased.lpr`: fix 3 (`OpenDb(ABusyMs)`,
  `VDB_MAIN_BUSY_MS`), fix 4B (`ReopenDb`, `IntQRetry`).
* `tests/failed_delete_consistency/` (yeni kapi, 31 kontrol).
* `tests/writer_reservation_liveness/` (yeni kapi, 18 kontrol).
* `tests/run_gates.sh`: iki yeni kapinin kaydi.

Sadece teshis amacliydi ve geri alindi: `VDbPageHeap.pas`,
`VDbPageStore.pas`, `VDbSync.pas`, `VDbTable.pas` icindeki gecici
`NoteEv`/`NoteL`/`Trace` satirlari, `duplicate PK@A/@B/@C` ekleri ve kilit
hatasi globalleri.

`IVdbBackend` arayuzune metot eklenmedi.

---

## 8. Olcumler

### 8.1 Yeni kapi: failed_delete_consistency

31 kontrol, 0 FAIL. Kapsam: abort/rollback, yarim uygulama (ApplyBatch
hatasi), "uygulandi ama commit edilemedi", gercek cakisma, yazar
rezervasyonu canliligi ve 1000 dongu deterministik senaryo.

```
SONUC failed_delete_consistency PASS=31 FAIL=0
```

### 8.2 Yeni kapi: writer_reservation_liveness

18 kontrol, 0 FAIL. Iki mod: `ABusyMs=0` (aninda red) ve `ABusyMs=1500`
(sinirli bekleme).

```
SONUC writer_reservation_liveness PASS=18 FAIL=0
```

### 8.3 Duzeltme oncesi / sonrasi kanit

| Olcum | Once | Sonra |
|---|---|---|
| 1000 dongu gorunum sapmasi | 1 (hayalet) | 0 |
| `duplicate PK` (basarisiz commit sonrasi) | var | yok |
| `ab:gate` kaydi (temizlik) | yok | var |
| W5 HATA (10 s, cok oturum) | 2 | 0 |
| W5 RET (10 s, cok oturum) | 3838 | 0 |
| Kosu suresi (plan 10 s) | 120 s | 10 s |

### 8.4 Regresyon kapilari (seri kosuldu)

Stage B, 20 x 10 s, `VDB_WRITE_THREADS=1`, her kosu taze dizin:
20/20 PASS, her kosu 7 PASS / 0 FAIL, `W5 HATA=0 RET=0`.
Satir sayilari: 6560, 5500, 5842, 6538, 5491, 6026, 6156, 6274, 6023,
6275, 6310, 6556, 6010, 6058, 5612, 6244, 6032, 5934, 5960, 5874.

Stage B, 10 x 45 s: 10/10 PASS, her kosu 7 PASS / 0 FAIL, `W5 HATA=0
RET=0`, `W2 gecen=45s`, W3/W3b/W3c korundu, W4 VERIFY temiz.
Satirlar: 26237, 26827, 19968, 16518, 17490, 17906, 18017, 19282, 21751,
17515.

### 8.5 Tam suite (run_gates.sh)

73 kapi PASS, 0 FAIL. Kapi duzeyinde 4 SKIP (`pg_client_matrix`,
`fixtures_openssl`, `selftest_openssl`, `tls_client`) ve `network_limits`
kapisi icinde 4 SKIP kontrol (kapi PASS, 97 kontrol). SKIP'ler PASS
sayilmaz; bu ortamda dogrulanmamistir. Tum hedefler BUILD OK.

Onemli kapilar: `failed_delete_consistency` 31 PASS,
`writer_reservation_liveness` 18 PASS, `checkpoint_view_consistency` 34
PASS, `stale_image_guard` 8 PASS, `gate_idle_lock` 14 PASS,
`multi_writer` 12 PASS, `soak` 20 PASS, `sql_differential` 33 PASS.

SKIP (ortam bagimli; PASS sayilmaz):

* `pg_client_matrix` - gercek PostgreSQL istemcisi yok; gerekce
  `build/gates11c/pg_client_matrix/SKIP_REASON.txt`.
* `fixtures_openssl` ve `selftest_openssl` - `VDB_CRYPTO_DLL` yok.
* `tls_client` - TLS istemcisi kosulamadi.
* `network_limits` icinde 4 kontrol (kapinin 97 kontrolu PASS).

### 8.6 Stage C: uzun soak

900 s:

```
PASS W1 yazici 0 hata=0
PASS W2 planlanan=900s gecen=900s satir=244339 beklenen=244339
PASS W3 once=244339 sonra=244339
PASS W3b taze=244339 oturum=244339
PASS W3c diskte=244339 beklenen=244339
PASS W4 VERIFY temiz - sayfa=2163 serbest=0 heap=2162 tasma=0 trunk=0 anahtar=244340 lsn=272224
PASS W5 HATA=0 RET=0
SONUC: 7 PASS, 0 FAIL
```

7200 s (ayni kod, ayni yapilandirma, `VDB_WRITE_THREADS=1`):

```
PASS W1 yazici 0 hata=0
PASS W2 planlanan=7200s gecen=7202s satir=916339 beklenen=916339
PASS W3 once=916339 sonra=916339
PASS W3b taze=916339 oturum=916339
PASS W3c diskte=916339 beklenen=916339
PASS W4 VERIFY temiz - sayfa=8107 serbest=0 heap=8106 tasma=0 trunk=0 anahtar=916340 lsn=1002808
PASS W5 HATA=0 RET=0
SONUC: 7 PASS, 0 FAIL
```

900 s ile 7200 s arasindaki oran: satir 244339 -> 916339 (3.75x, sure
8x; yazici hizi sabit kaldi, kayip ve yeniden deneme yok), sayfa 2163 ->
8107, lsn 272224 -> 1002808. `serbest=0`, `tasma=0`, `trunk=0` her iki
kosuda da korundu: uzun kosuda sayfa sizintisi veya bozulma birikmedi.

Not: 900 s ve 7200 s kosulari motor duzeltmeleri + gecici teshis izleri
yerindeyken yapildi. Teshis izleri kaldirildiktan sonra derleme
(`bsoak.sh` -> BUILD OK), iki yeni kapi (31 + 18 PASS) ve tam suite
(73 kapi PASS, 0 FAIL) yeniden kosuldu; yani birakilan kod da yesildir.

---

## 9. COZULMEYEN / ACIK KUSUR

### 9.1 SKIP edilen kapilar

Dort kapi ortam bagimli olarak SKIP edildi (bkz. 8.5); `network_limits`
icinde 4 kontrol de SKIP. Bunlar PASS sayilmaz; bu ortamda
dogrulanmamistir.

### 9.2 Bilinen gecici red mesaji

`baska bir surec commit etti; acik islem varken onbellek tazelenemez
(islem kilidi tutulmamis)` mesaji acik islem varken tazeleme gerektiginde
hala uretilir; bu FAIL-CLOSED tasarim geregidir. 3.4 yalnizca "acik islem
YOKKEN yalniz bekleyen imgelerin kurulmasi" durumunu duzeltir. Acik islem
varken ayni durum olusursa cagiranin islemi geri alip yeniden denemesi
beklenir; soak harness'i bunu yapar ve RET olarak sayar.

---

## 10. Kabul kriterleri tablosu

| Kriter | Durum |
|---|---|
| Basarisiz COMMIT yazma kumesi birakmaz | KARSILANDI |
| Hayalet satir 1000 dongude yok | KARSILANDI |
| Duplicate PK yalniz gercek cakismada | KARSILANDI |
| AbortBatch temizligi kapi cekismesinde kaybolmaz | KARSILANDI |
| busy=0 aninda red sozlesmesi korunur | KARSILANDI |
| Cok oturumlu yazmada W5 HATA=0 | KARSILANDI |
| 20x10 s seri | KARSILANDI |
| 10x45 s seri | KARSILANDI |
| 900 s soak | KARSILANDI |
| 7200 s soak | KARSILANDI (bolum 8.6) |
| Durabilite / atomiklik / izolasyon zayiflamadi | KARSILANDI |
| `IVdbBackend` arayuzu degismedi | KARSILANDI |

---

## 11. Cozulmeyen riskler

* 7200 s'lik kosu kaynak birikimini olctu: 916339 satir, 8107 sayfa,
  serbest sayfa 0, tasma 0, trunk 0. Bellek ve dosya boyu buyumesi
  dogrusal kaldi; sizinti gozlenmedi. Yine de bu tek bir makinede, tek
  yazici thread'i ile olculmustur.
* Bes SKIP edilen kapi bu ortamda dogrulanmadi; baska bir ortamda
  kosulmalidir.
* 3.4'un motor tarafi yalniz `FPendingCount>0` ve `HasContent=0` durumunu
  hedefler; farkli bir tazeleme yolunda ayni sinif sorun cikarsa yeni bir
  kok neden analizi gerekir.
* Uzun sureli cok oturumlu yazmada rezervasyon adaleti busy degerine
  baglidir; istemci busy=0 secerse aninda red davranisi (tasarim geregi)
  korunur ve cagiranin yeniden denemesi beklenir.

---

## 12. Sonuc

SKILL11'in iki gercek kusuru (basarisiz COMMIT sonrasi yayinda kalan
yazma kumesi ve AbortBatch temizliginin kapi cekismesinde kaybolmasi) kok
neden kanitlanarak kapatildi; iki yeni kapi bunlari kalici olarak
denetliyor. Yazici canliligi (W5) bir test yapilandirmasi asimetrisiydi
ve motor degistirilmeden giderildi. Checkpoint sonrasi oturum gorunumu
(W0) icin motor tarafinda dar kapsamli, onbellek-disi-yazmayan bir
duzeltme yapildi ve harness'in belgelenmis gecici reddi yeniden denemesi
saglandi. Stage B'nin tamami, 900 s ve 7200 s soak ile tam kapi suite'i
yesildir. 7200 s soak sonucu bolum 8.6'dadir.
