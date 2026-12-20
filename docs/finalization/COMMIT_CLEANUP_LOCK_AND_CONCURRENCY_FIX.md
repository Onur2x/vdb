> **Reviewed HEAD:** `239e471e2e75e6b96c55e2f7e01e7ded1a3a790f` (2026-12-20)
> **Güncel tam süit (HEAD `239e471`; 112 kapı listesi sabit):** Windows FPC 3.2.4 i386 `111 PASS / 1 SKIP / 0 FAIL` (`build/s9/gates_full32.log`, 4341 PASS / 0 FAIL / 11 SKIP alt kontrol), WSL FPC 3.2.2 `linux-x86_64` `108 PASS / 4 SKIP / 0 FAIL` (`build/s9/gates_wsl13.log`, taze çalışma dizini); Windows tek SKIP `pg_client_matrix` (gerçek PostgreSQL istemcisi yok); WSL SKIP'leri `pg_client_matrix`, `interop_external` (pyarrow yok), `fixtures_openssl`, `selftest_openssl` (OpenSSL DLL yolu verilmedi) — SKIP'ler PASS sayılmadı. Ara WSL logları (`gates_wsl11.log` eski artık dizin; `gates_wsl12.log` `repl_v3 d11` kilit zaman aşımı, aynı ikili 5 taze dizinde 270 PASS / 0 FAIL) silinmedi, tarihsel kayıttır. Makine okunur: `docs/finalization/gate_summary.csv` (112 satır, Windows koşusu) + `notrun_register.csv` (9 satır). Önceki Win32 3.2.2 / Win64 3.2.2 / WSL tur 6 / tur 10 / `7feddd3` sayıları bu HEAD'de yeniden koşulmadı (tarihseldir).
> **SKILL25 range DELETE/UPDATE (`write_gates`, 1 ısınma + 30 tekrar, `PROFILE_MATCH=yes`, `ERRORS=0`, Windows FPC 3.2.4 i386, Python 3.14.0, SQLite 3.50.4; ölçüm HEAD `da4f3e3`, sonrasında `239e471` yalnız `wal_limit` güvenlik düzeltmesi — ölçümler yeniden koşulmadı):** p50 VDB/SQLite oranı — Profil A (`DurableOnFlush=1` ↔ WAL+FULL): bulk 100K 2,467x, bulk 1M 2,889x, autocommit 10K 1,043x, autocommit 100K 1,081x, point_delete 1,077x, range_delete_500 1,489x, range_delete_10k 2,417x, range_delete_100k 2,566x, update_10k 2,259x, update_100k 2,558x (10/10 ≤3x PASS); Profil B (`DurableOnFlush=0` ↔ WAL+NORMAL): 2,417x, 2,856x, 2,790x, 2,378x, 2,248x, 2,963x, 2,892x, 2,549x, 2,544x, 2,653x (10/10 ≤3x PASS). Nihai ≤1,25x hedefi FAIL (0/10, oranlar ~1,49x–2,96x); Profil A p95/p99 `range_delete_10k` 4,158x/3,400x ve `update_100k` 3,545x/3,689x >3x. Karar: **`FAIL — WRITE PERFORMANCE STILL BLOCKING`** (ilk zorunlu ≤3x p50 kapısı ayrıca PASS). Çıktılar `build/s9/skill25_base_A/`, `skill25_base_B/` (baseline `bd09b6a`), `skill25_final_A/`, `skill25_final_B/`; ayrıntı `docs/finalization/SKILL25_RANGE_DML_REPORT.md`. Doğruluk: `tests/skill25_dml` 78 PASS / 0 FAIL (`build/s9/s25dml_run.log`, HEAD `da4f3e3`), WSL 14 zorunlu regresyon 14/14 PASS (`build/s9/s25_regs1.log`); `wal_limit` 25 PASS / 0 FAIL (`239e471`). Adalet sınırları: VDB `CheckpointBytes=8 MB` otomatik checkpoint vs SQLite WAL checkpoint zamanlaması birebir aynı değil; VDB WAL byte süreç içi sayaçla ölçülmedi (NOT-RUN), `wal_bytes` commit sonrası 0 raporlanır; `TPkOrdCache` prefill'de dolar; SQLite tarafı Python `sqlite3` `cur.execute`/commit süresidir. H31 geri alındı.
> **Son değişiklikler:** `0fb4bd3` (flat batch write-set), `bd09b6a` (page-local UPDATE doğruluk, CRC seal `InstallPage`, 100K gates), `da4f3e3` (`FreeEmptyPages` FindFrame yeniden okuma + `BatchDeleteWithOld` tek geçiş tombstone), `239e471` (`AddPending` LSN yükseltmesinde `PageSeal`; `wal_limit` kurtarma sonrası CRC hatası düzeldi). `docs/finalization/SKILL25_RANGE_DML_REPORT.md` bu HEAD'de eklenen SKILL25 teslim raporudur.

# COMMIT TEMIZLIK YOLU, TEMIZLIK KILIDI VE GERCEK ESZAMANLILIK (SKILL11A / F19)

Tarih: 2026-12-02
Kapsam: VDB V3 (V2 kapsam disi)
Baslangic HEAD: `4d6e23d` (SKILL11)
Durum: SKILL11'in biraktigi iki acik kusur kapatildi: (1) basarisiz
COMMIT'in temizlik yolu, yazar rezervasyonu alinamadiginda dosya kilidi
yuzunden dusuyor ve yazma kumesini birakiyordu; (2) temizlik yolu iki
surec cekistiginde hicbir test tarafindan calistirilmiyordu. Her ikisi de
kapatildi ve iki surecli deterministik testle kanitlandi. Ayrica suite
genelinde ilk kez GERCEK thread ve GERCEK iki OS sureci eszamanli yazma
testleri eklendi. Negatif kontrol yapildi: duzeltme geri alindiginda yeni
testler kirmizi yanar. Bilinen acik kusur yok; cozulmeyen riskler
bolum 11.

---

## 1. Kisa ozet

SKILL11 basarisiz COMMIT'ten sonra yazma kumesini temizliyordu, ancak
temizlik icin veri dosyasinin PAYLASIMLI kilit alinmasini bekliyordu
(`FEngCs.Enter` -> `TakeSharedLock`). Rezervasyonun kendisi alinamadiginda
(`AcquireWriteHold` basarisiz) `FHoldDepth` sifir kalir, dolayisiyla
`AcquireRead` dosya kilidini gercekten ister. Ayni anda baska bir surec
veri dosyasinda TAM kilit tutuyorsa:

* temizlik `'veritabani mesgul: paylasimli kilit alinamadi'` ile duser,
* yazma kumesi `FSets` icinde kalir (hayalet satir + duplicate PK),
* asil rezervasyon hatasi ikinci istisnayla degistirilir,
* SQL katmaninin ikinci temizlik denemesi (`try AbortBatch; except end`)
  hatayi YUTAR, yani kusur yalniz olusmaz, sessiz de kalir.

SKILL11A'nin ana fikri: **temizlik yalniz bellek durumuna dokunur.**
`FSets`, tag sayaclari, havuz ve `ReleaseWriteHold` surec ici veridir; bu
is icin dosya kilidi ne gerekli ne de dogru. Bu yuzden temizlik, dosya
kilidi istemeyen yeni bir kapi girisinden (`EnterCleanup`) yapiliyor.

Ikinci kusur: SKILL11'in iki kapisi da tek thread ve SIRALI senaryolardi.
Bu yuzden "18 PASS" ve "31 PASS" eszamanlilik hakkinda kanit uretmiyordu.
SKILL11A once kusuru deterministik olarak URETEN iki surecli test, sonra
gercek thread ve iki surecli eszamanli yazma testleri ekledi.

---

## 2. Bulgu 1 - temizlik yolunun dosya kilidine bagli olmasi

### 2.1 Neden yalniz rezervasyon alinamadiginda kiriliyor

`VDbPageStore.pas` davranisi belirleyici:

| Yer | Davranis |
|---|---|
| `AcquireRead` (2564) | `if FHoldDepth > 0 then Inc(FReadDepth); Exit;` - rezervasyon varken dosya kilidi HIC istenmez |
| `AcquireWriteHold` (2752-2800) | basarida `FHoldDepth := 1`; istisnada `UnlockGen` + `FReserved := False` - sizma yok |
| `LockReserve` (1864-1895) | `FBusyMs = 0` iken (varsayilan `VDB_DEF_BUSY_MS = 0`) aninda duser |
| `ReleaseWriteHold` (2803-2820) | yalniz `FWriteCs` + `UnlockGen`; dosya kilidi gerekmez |

Buradan cikan tablo:

| Durum | `engcsHeld` | `holdHeld` | 4815 `FEngCs.Enter` basarisiz olabilir mi? |
|---|---|---|---|
| Rezervasyon alindi, govde isledi | True | True | Hayir (`FHoldDepth > 0`) |
| Govdede istisna, kapi birakildi | False | True | Hayir (`FHoldDepth > 0`) |
| Rezervasyonun kendisi alinamadi | False | False | **Evet** |

Yani kusur gercek, ama olusma kosulu dardir: ayni anda hem yazar
rezervasyonunu hem veri dosyasinin tam kilidini tutan BASKA bir surec.
Tek surecte uretilemez, cunku rezervasyon ve `FHoldDepth` store (surec)
duzeyindedir; ayni store'u paylasan ikinci oturumda `AcquireWriteHold`
erken doner.

### 2.2 Eski kod

`VDbBackendV3.pas`, `CommitBatch` en dis `finally`:

```
if (not commitOk) and (s <> nil) then
begin
  if not engcsHeld then
    FEngCs.Enter;            <- dosya kilidi ister
  try
    FSets.Remove(s.Session);
    ...
  finally
    if not engcsHeld then
      FEngCs.Leave;
  end;
end;
```

`AbortBatch` ayni isi `EnterGateForCleanup` (30 s, yalniz
`'paylasimli kilit alinamadi'` metninde yeniden dener) ile yapiyordu. Iki
farkli mekanizma vardi ve `CommitBatch` tarafi korumasizdi.

### 2.3 Sessizlik: asil tehlike

`AbortBatch` cagrilari SQL katmaninda `try ... except end` ile sariliyor
(`VDbTable.pas:11281-11285`, `14144-14146`, `14863-14865`;
`VDbExecutor.pas:18910-18912`, `21027-21029`). 30 s sonunda kilit yine
alinamazsa istisna yutulur ve kume **sessizce** kalir. Kullanici bunu
yalnizca "ayni PK ikinci kez eklenemiyor" olarak gorur.

---

## 3. Duzeltme

Dosya: `VDbBackendV3.pas` (+346/-98 satir).

### 3.1 Temizlik kilidi: `EnterCleanup` / `LeaveCleanup`

`TVdbGate`'e eklendi:

* `OnFirstEnter` / `OnLastLeave` CAGRILMAZ - dolayisiyla **dosya kilidi
  istenmez**.
* `VdbGateHeld` / `VdbGateDepth` yiginina kayit EKLENMEZ - aksi halde
  `Leave` uyumsuzlugu dogardi. Ayri bir yigin kullanilir:
  `VdbCleanupHeld[0..7]`, `VdbCleanupDepth[0..7]`, `VdbCleanupHeldN`.
* Ayni thread normal kapiyi zaten tutuyorsa no-op (`HeldByCurrentThread`
  -> `False` doner, cikista hicbir sey yapilmaz).
* `FCs` kritik bolumunu kullanir; boylece `FSets` mutasyonlari `OwnSet`
  ile ayni surec ici kilin altinda kalir.
* Yigin dolarsa acikca duser: `'kilit hatasi: temizlik kilidi yigini doldu (>8)'`.

Sonuc: **dis surecin tam kilidi temizligi artik engelleyemez.** En kotu
bekleme, surec ici bir islemin kapi suresi kadardir.

### 3.2 Kume atma tek yerde: `DiscardSetHeld`

```
function DiscardSetHeld(S: TWriteSet): Boolean;
  FSets.Remove(S.Session);
  S.TagDelta.Clear;
  FTagCountsValid := False;
  FBatchSet := nil; FBatchSetSid := 0;
  if FSets.Count = 0 then FUndo.Clear;
  Result := ReleaseSetHeld(S);
```

`ReleaseSet` ikiye ayrildi: `ReleaseSetHeld` (cagiran kapiyi tutar, havuz
karari + `FSetPool.Add`) ve `ReleaseSet` (onu `FEngCs.Enter/Leave` icinde
cagirir; `keep=False` ise `S.Free` kapi DISINDA). Temizlik yollari artik
`ReleaseSet` degil `ReleaseSetHeld` kullaniyor; aksi halde ic ice
`FEngCs.Enter` normal kapi yolundan gidip dosya kilidi isterdi.

### 3.3 `CommitBatch` temizligi

* Yereller: `cleanupSet, cleanupN, cleanupEntered, cleanupKeep,
  cleanupDone, cleanupErr` - ve prologda **zorunlu sifirlama**
  (`holdHeld := s.Reserved` hemen sonrasi). Bu sifirlama olmadan duz
  INSERT'te cop isaretci `Free` cagirip EAccessViolation veriyordu; ilk
  derleme kosusunda tam olarak bu yasandi ve duzeltildi.
* Akis: `cleanupSet := s; s := nil;` -> `cleanupEntered :=
  FEngCs.EnterCleanup;` -> `try try cleanupKeep := DiscardSetHeld(...);
  cleanupDone := True; except on E: Exception do begin cleanupErr := ...;
  FLastCommitProblem := 'temizlik hatasi: ' + cleanupErr; FUnusable :=
  True; FUnusableReason := ...; end; end; finally
  FEngCs.LeaveCleanup(cleanupEntered); end;`
* **Asil istisna degismez.** Temizlik hatasi ayri bir alana yazilir; iki
  hata da tesihs edilebilir.
* `Free` en dis `finally`de, kapi DISINDA yapilir.
* `syncLsn = 0` kurtarma blogu da `DiscardSetHeld` kullaniyor.

### 3.4 `AbortBatch`

Ayni desen; `RequireWritable(True)` ile kullanilamaz oturumda da calisir.
Hata olursa `FLastCommitProblem := 'iptal temizligi hatasi: ...'` +
`FUnusable`. `EnterGateForCleanup` proseduru **tamamen silindi**; tek
temizlik mekanizmasi kaldi.

### 3.5 Oturum kullanilamaz isareti

`FUnusable: Boolean; FUnusableReason: string;` eklendi.
`RequireWritable` artik `EnsureEngineUsable` sonrasi:

```
if FUnusable and (not AAllowUnusable) then
  raise EVdbBackendV3.Create('oturum kullanilamaz: ' + FUnusableReason);
```

Boylece temizlik beklenmedik sekilde basarisiz olursa, hayalet kume
sonraki bir commit ile KALICILASAMAZ: oturum yazmaya kapanir ve neden
acikca bildirilir.

---

## 4. Testler

### 4.1 Kapi 1: `tests/failed_delete_consistency` - 56 PASS / 0 FAIL

31 eski kontrol korundu. Eklenen `SKILL11A-B` bolumu 25 kontrol uretir:

**`ScenarioProcCommit`** (iki surec, deterministik bariyer):

1. Ebeveyn `MakeBase` (id=11).
2. Cocuk surec `--child-lock`: db acar, `BeginBatch` (rezervasyon alir),
   `r1_hold.flag` birakir.
3. Ebeveyn `BeginBatch` + `Delete('t','11')`, `r2_batch.flag`.
4. Cocuk `Store.AcquireWrite` - rezervasyon zaten kendisinde oldugu icin
   `LockReserve` atlanir, veri dosyasinda TAM kilit alinir; `r3_excl.flag`.
5. Ebeveyn `CommitBatch` -> `AcquireWriteHold` basarisiz -> temizlik.
6. Ebeveyn `r4_done.flag`; cocuk kilitleri birakip cikar.
7. Tum okumalar **bu noktadan sonra** yapilir (acik oturumlar da
   paylasimli kilit ister).

Kontroller: `mp_cocuk_rezervasyon`, `mp_cocuk_tam_kilit`, `mp_cocuk_cikis`,
`mp_hata_uretim`, `mp_hata_rezervasyon`, `mp_hata_paylasimli_degil`,
`mp_temizlik_hatasi_yok`, `mp_temizlik_siniri`, `mp_hayalet_yok`,
`mp_yanlis_rezervasyon_birakilmadi`, `mp_ayni_pk_yeniden`,
`mp_anahtar_kumeleri`, `mp_verify`.

**`ScenarioProcAbort`**: ayni duzenek, `AbortBatch` icin. 12 kontrol
(`mpab_*`).

Olculen: `commit+temizlik_ms=0`, `abort_ms=0`; uretilen hata tam olarak
`veritabani mesgul: yazar rezervasyonu alinamadi`; anahtar kumeleri
`A=[11,900] taze=[11,900] reopen=[11,900]` (abort: `[11,901]`);
`VERIFY: fiziksel=3 sayfa=2 serbest=0 heap=1 tasma=0 trunk=0 anahtar=3
lsn=4`.

**Bariyer:** senkronizasyon dosya bayraklariyla. `Sleep(5)` yalniz
bekleme dongusunun adimidir; basari bir Sleep suresine bagli degil.

### 4.2 Kapi 2: `tests/writer_reservation_liveness` - 60 PASS / 0 FAIL

18 eski kontrol korundu. Eklenenler:

**Thread (gercek `TThread`, iki worker, `TEvent` baslangic bariyeri,
`TEndBarrier` bitis bariyeri):**

| Kosu | Thread | Anahtar | Sure | busy A/B | En uzun bekleme A/B | Cikti |
|---|---|---|---|---|---|---|
| `thr_same` | 2 | ayni (UPDATE id 1..3) | 187 ms | 0 / 0 | 31.000 us / 62.000 us | beklenen `1,2,3` |
| `thr_diff` | 2 | farkli (INSERT 1000+n, 2000+n) | 391 ms | 0 / 0 | 125.000 us / 47.000 us | beklenen 2005 anahtar |

**Surec (gercek `TProcess`, iki OS sureci, dosya bayrak bariyerleri):**

| Kosu | Surec | Anahtar | Sure | busy | Cikti |
|---|---|---|---|---|---|
| `prc_same` | 2 | ayni | 297 ms | 0 / 0 | `1,2,3` |
| `prc_diff` | 2 | farkli (3000+n, 4000+n) | 312 ms | 0 / 0 | beklenen 1505 anahtar |

Her kosuda dogrulanan: `_A_ilerledi`, `_B_ilerledi`, `_gercek_hata_yok`,
`_deneme_muhasebesi` (deneme = ok + busy + gercek), `_kilitlenme_yok`
(< 120 s), `_gercek_eszamanlilik` (iki tarafin yazma araliklari
ORTUSUYOR), `_anahtar_kumeleri` (A = B = oturum = beklenen),
`_taze_anahtar_kumesi`, `_reopen_anahtar_kumesi`, `_verify`.

Busy reddi ile gercek hata ayri sayilir (`_busy_ayri_sayildi`). Retry
sayisi, en uzun bekleme ve iki tarafin ilerleme kaniti raporlanir.

### 4.3 Negatif kontrol (duzeltmenin gercekten gerekli oldugunun kaniti)

`-dS11A_OLD_CLEANUP` tanimiyla eski temizlik yolu geri getirilip
derlendi. Kapi 1 **KIRMIZI**:

| Kontrol | Sonuc |
|---|---|
| `mp_hata_rezervasyon` | FAIL - asil rezervasyon hatasi kayboldu |
| `mp_hata_paylasimli_degil` | FAIL - `'paylasimli kilit alinamadi'` sizmasi |
| `mp_anahtar_kumeleri` | FAIL - `A=[900]`, 11 KAYBOLDU |
| `mp_verify` | FAIL |
| `mpab_hata_yok` | FAIL |
| `mpab_ayni_pk_yeniden` | EAccessViolation |

Yani yeni testler duzeltme olmadan kesin kirmizi yaniyor; test bos degil.

### 4.4 Tam paket

`tests/run_gates.sh build/gates11f` -> **KOSAN KAPI: 73, SONUC: PASS,
0 FAIL**. SKIP (PASS sayilmaz): `pg_client_matrix` (gercek istemci yok,
gerekce dosyasi var), `fixtures_openssl`, `selftest_openssl`,
`tls_client` (`VDB_CRYPTO_DLL` yok). `network_limits` icinde 4 kontrol
SKIP.

---

## 5. Korunan SKILL10/SKILL11 davranisi

Dokunulmadi: `HeaderLsn` tabanli checkpoint; commit -> pending uygulama ->
flush/fsync -> WAL truncate sirasi; `WalBodySafeToPrune`; CP crash
noktalari 8-11. `checkpoint_view_consistency`, `crash_points`,
`gate_idle_lock`, `wal_recovery` kapilari yesil.

SKILL11'in uc gercek duzeltmesi de korundu: rezervasyon blogunun `try`
icinde olmasi + `holdHeld`, `syncLsn=0` yolunda kumenin tamamen
atilmasi, `OpenDb(ABusyMs)` busy simetrisi ve `StoreRefreshed`
kosulunun `FInTxn` ile sinirlanmasi.

Kilit sirasi degismedi: **writer reservation -> engine gate.** Temizlik
kilidi bu siraya yeni bir halka eklemez (dosya kilidi almadigi icin).

---

## 6. Uzun testler (son kaynak agaci, teshis izi yok)

Bu kosular SKILL11A derlemesi uzerinde, hicbir gecici teshis izi
bulunmadan yapildi. SKILL11'deki `NoteEv` cagrilari kalici olay
kaydidir (motorun `VDB_LOCKLOG` halkasi), gecici iz degildir.

| Test | Sonuc |
|---|---|
| 20 x 10 s eszamanli yazma (thr=2) | 20/20 PASS |
| 10 x 45 s eszamanli yazma (thr=2) | 10/10 PASS |
| 900 s soak | KARSILANDI (BOLUM 6.3) |
| 7200 s soak | KARSILANDI (BOLUM 6.4) |

### 6.1 20 x 10 s eszamanli yazma

Komut: `tser.sh /d/veritabani/build/s11a2010 20 10 2` (20 kosu, 10 s,
2 yazici thread). Sonuc: **20/20 kosu RC=0, her kosuda 8 PASS / 0 FAIL.**
Yani toplam 160 PASS, 0 FAIL, 0 SKIP, 0 NOT-RUN.

Ornek kosu (r1): satir=8142 beklenen=8142; yeniden acilista 8142;
taze okuyucu 8142; diskte 8142; VERIFY sayfa=74 serbest=0 heap=73
tasma=0 trunk=0 anahtar=8143 lsn=8708; W5 HATA=0 RET=0.

Not: thread sayisi 2 oldugu icin her kosuda iki `PASS W1 yazici N`
satiri cikar; bu yuzden kosu basina PASS sayisi 8'dir (tek yazicili
onceki kosularda 7 idi).

### 6.2 10 x 45 s eszamanli yazma

Komut: `tser.sh /d/veritabani/build/s11a1045 10 45 2` (10 kosu, 45 s,
2 yazici thread). Sonuc: **10/10 kosu RC=0, her kosuda 8 PASS / 0 FAIL.**
Toplam 80 PASS, 0 FAIL, 0 SKIP, 0 NOT-RUN.

| Kosu | Satir | Beklenen (yazici) | Sonuc |
|---|---:|---:|---|
| r1 | 31457 | 31457 | 8 PASS |
| r2 | 31168 | 31168 | 8 PASS |
| r3 | 31009 | 31009 | 8 PASS |
| r4 | 31980 | 31980 | 8 PASS |
| r5 | 30896 | 30896 | 8 PASS |
| r6 | 26823 | 26816 | 8 PASS (asagiya bakin) |
| r7 | 30344 | 30344 | 8 PASS |
| r8 | 29952 | 29952 | 8 PASS |
| r9 | 30230 | 30230 | 8 PASS |
| r10 | 30299 | 30299 | 8 PASS |

r6'da toplam satir beklenenden 7 fazladir. Nedeni ana oturumun
CRUD dongusudur: 45 s dolarken dongu yarida kesildi ve 10 ekle /
10 sil turunun 7 satiri oturumda kaldi (`BILGI crud-kalan del n=7`).
Bu bir veri kaybi degil, tam tersine tutarliligin kanitidir:

- `W3c` yazici kayitlarini ayri sayar: diskte=26816, beklenen=26816
  (birebir).
- `W3b` taze okuyucu = oturum = 26823.
- `W3` yeniden acilista once=26823, sonra=26823.
- `W4` VERIFY: sayfa=239, serbest=0, heap=238, tasma=0, trunk=0,
  anahtar=26824 (= 26823 satir + 1 sistem anahtari), lsn=28966.

Yani 7 satir gercekten vardir ve her uc bakistan (oturum, taze
okuyucu, yeniden acilis) ayni gorulur; yazici tarafi da tamdir.

### 6.3 900 s soak

Komut: `tser.sh /d/veritabani/build/s11a900 1 900 2` (1 kosu, 900 s,
2 yazici thread). Sonuc: **RC=0, 8 PASS / 0 FAIL.** Tek kosu oldugu icin
kosu basina PASS sayisi 8'dir (iki yazici). Toplam 8 PASS, 0 FAIL,
0 SKIP, 0 NOT-RUN.

| Kontrol | Sonuc |
|---|---|
| W1 yazici 0 / yazici 1 | PASS, hata=0 / hata=0 |
| W2 sure | planlanan=900 s, gecen=901 s |
| W2 satir | satir=296618, beklenen=296618 (birebir) |
| W3 yeniden acilis | once=296618, sonra=296618 |
| W3b taze okuyucu | taze=296618, oturum=296618 |
| W3c yazici kayitlari diskte | diskte=296618, beklenen=296618 |
| W4 VERIFY | sayfa=2625, serbest=0, heap=2624, tasma=0, trunk=0, anahtar=296619, lsn=314102 |
| W5 islem muhasebesi | HATA=0, RET=0 |

Bu kosu son kaynak agaci uzerinde yapildi (teshis izi yok). `soak_phased`
ikilisi SKILL11A kaynagindan derlendi; `VDbBackendV3.pas` degisikligi
00:45, ikili 01:57, kapi loglari 01:16/01:21 zaman damgalidir; yani
kosulan ikili de guncel kaynaktan uretildi.

### 6.4 7200 s soak

Komut: `tser.sh /d/veritabani/build/s11a7200 1 7200 2` (1 kosu, 7200 s,
2 yazici thread). Sonuc: **RC=0, 8 PASS / 0 FAIL.** Toplam 8 PASS, 0 FAIL,
0 SKIP, 0 NOT-RUN.

| Kontrol | Sonuc |
|---|---|
| W1 yazici 0 / yazici 1 | PASS, hata=0 / hata=0 |
| W2 sure | planlanan=7200 s, gecen=7208 s |
| W2 satir | satir=1176380, beklenen=1176380 (birebir) |
| W3 yeniden acilis | once=1176380, sonra=1176380 |
| W3b taze okuyucu | taze=1176380, oturum=1176380 |
| W3c yazici kayitlari diskte | diskte=1176380, beklenen=1176380 |
| W4 VERIFY | sayfa=10405, serbest=0, heap=10404, tasma=0, trunk=0, anahtar=1176381, lsn=1225777 |
| W5 islem muhasebesi | HATA=0, RET=0 |

Bu kosu da son kaynak agaci uzerinde yapildi: teshis izi yok, iki
yazici thread, dosya kilidi cekismesi altinda. 900 s'ye gore olcek
buyumesi dogrusal: satir 296618 -> 1176380 (~3.97x), sayfa 2625 ->
10405 (~3.96x), lsn 314102 -> 1225777 (~3.90x). Serbest sayfa, tasma
ve trunk her iki kosuda da sifirdir.

Iki soak arasinda kaynak degismedi (`VDbBackendV3.pas` zaman damgasi
sabittir), bu yuzden iki sonuc ayni kod uzerinde alinmis iki olcektir.

---

## 7. Kabul kriterleri

| Kriter | Durum |
|---|---|
| Temizlik dosya kilidi istemiyor | KARSILANDI |
| Basarisiz commit kumesi FSets'te kalmiyor | KARSILANDI (iki surecli test) |
| Ayni PK yeniden eklenebiliyor | KARSILANDI |
| Asil istisna korunuyor | KARSILANDI (`mp_hata_rezervasyon`) |
| `FLastCommitProblem` dolu | KARSILANDI |
| Sessiz yutma yok | KARSILANDI (`FUnusable` + `RequireWritable`) |
| AbortBatch cekisme altinda test edildi | KARSILANDI (`mpab_*`) |
| Gercek thread eszamanliligi | KARSILANDI (`thr_*`) |
| Gercek surec eszamanliligi | KARSILANDI (`prc_*`) |
| Anahtar kumeleri oturum/taze RO/reopen | KARSILANDI |
| Kilitlenme / hayalet / cift tahsis / sessiz kayip yok | KARSILANDI |
| SKILL10 checkpoint korundu | KARSILANDI |
| Tam paket | KARSILANDI (73 PASS, 4 SKIP) |
| 20 x 10 s / 10 x 45 s | KARSILANDI (BOLUM 6.1, 6.2) |
| 900 s soak | KARSILANDI (BOLUM 6.3) |
| 7200 s soak | KARSILANDI (BOLUM 6.4) |

SKIP ve NOT-RUN hicbir satirda PASS sayilmadi.

---

## 8. Sinirlar

* Testler tek makinede kosuldu (yerel NTFS, tek host). Ag uzerinden
  paylasilan dosya sistemi (SMB/NFS) davranisi olculmedi.
* `prc_diff` ve `thr_diff` farkli anahtarlarla yaziyor; ayni anahtarda
  gercek cakisma senaryosu `prc_same` / `thr_same` ile UPDATE uzerinden
  kosuldu.
* Iki surecli temizlik testi rezervasyonun ALINAMADIGI yolu hedefler.
  Rezervasyon alindiktan sonraki temizlik yollari mevcut 31 kontratla
  kapsanir.
* Olcumler ayni donanimin yukune baglidir; "en uzun bekleme" degerleri
  ortam kosullarinda okunmalidir.

---

## 9. Bilinen acik kusur

Yok.

---

## 10. SKILL11 raporunda duzeltilen ifade

`docs/finalization/FAILED_DELETE_AND_WRITER_LIVENESS_FIX.md` satir 13'teki
"Bilinen acik kusur yok" ifadesi, SKILL11 kapanisinda bu kusur henuz
bilinmedigi icin yazilmisti. SKILL11A ile ifade dogru hale geldi: kusur
kapatildi ve kanitladi. Rapora SKILL11A'ya isaret eden bir not eklendi.

---

## 11. Cozulmeyen riskler

1. **Kaynak birikimi.** Uzun soak'larda satir/sayfa sayisi dogrusal
   buyuyor; serbest sayfa, tasma ve trunk sayaci sifir kaliyor. Bu bir
   sizinti gostergesi degil, ama tek makine/tek yazici sinirinda
   olculdu.
2. **Surec ici temizlik kilidi bekleyisi.** Ayni surecte kapi tutan uzun
   bir islem varsa temizlik onun bitmesini bekler. Dis surec artik
   engelleyemez; bu sinir bilinerek kabul edildi.
3. **`FUnusable` oturumu kapatir.** Temizlik beklenmedik sekilde
   basarisiz olursa oturum yazmaya kapanir. Bu bilincli bir guvenli taraf
   secimidir; kullanici hatayi gorur, veri bozulmaz.
4. **Ortam bagimli SKIP'ler.** Dort kapi `VDB_CRYPTO_DLL` / gercek
   istemci yoklugu nedeniyle SKIP. Bunlar bu raporda PASS sayilmadi.
