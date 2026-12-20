> **Reviewed HEAD:** `239e471e2e75e6b96c55e2f7e01e7ded1a3a790f` (2026-12-20)
> **Güncel tam süit (HEAD `239e471`; 112 kapı listesi sabit):** Windows FPC 3.2.4 i386 `111 PASS / 1 SKIP / 0 FAIL` (`build/s9/gates_full32.log`, 4341 PASS / 0 FAIL / 11 SKIP alt kontrol), WSL FPC 3.2.2 `linux-x86_64` `108 PASS / 4 SKIP / 0 FAIL` (`build/s9/gates_wsl13.log`, taze çalışma dizini); Windows tek SKIP `pg_client_matrix` (gerçek PostgreSQL istemcisi yok); WSL SKIP'leri `pg_client_matrix`, `interop_external` (pyarrow yok), `fixtures_openssl`, `selftest_openssl` (OpenSSL DLL yolu verilmedi) — SKIP'ler PASS sayılmadı. Ara WSL logları (`gates_wsl11.log` eski artık dizin; `gates_wsl12.log` `repl_v3 d11` kilit zaman aşımı, aynı ikili 5 taze dizinde 270 PASS / 0 FAIL) silinmedi, tarihsel kayıttır. Makine okunur: `docs/finalization/gate_summary.csv` (112 satır, Windows koşusu) + `notrun_register.csv` (9 satır). Önceki Win32 3.2.2 / Win64 3.2.2 / WSL tur 6 / tur 10 / `7feddd3` sayıları bu HEAD'de yeniden koşulmadı (tarihseldir).
> **SKILL25 range DELETE/UPDATE (`write_gates`, 1 ısınma + 30 tekrar, `PROFILE_MATCH=yes`, `ERRORS=0`, Windows FPC 3.2.4 i386, Python 3.14.0, SQLite 3.50.4; ölçüm HEAD `da4f3e3`, sonrasında `239e471` yalnız `wal_limit` güvenlik düzeltmesi — ölçümler yeniden koşulmadı):** p50 VDB/SQLite oranı — Profil A (`DurableOnFlush=1` ↔ WAL+FULL): bulk 100K 2,467x, bulk 1M 2,889x, autocommit 10K 1,043x, autocommit 100K 1,081x, point_delete 1,077x, range_delete_500 1,489x, range_delete_10k 2,417x, range_delete_100k 2,566x, update_10k 2,259x, update_100k 2,558x (10/10 ≤3x PASS); Profil B (`DurableOnFlush=0` ↔ WAL+NORMAL): 2,417x, 2,856x, 2,790x, 2,378x, 2,248x, 2,963x, 2,892x, 2,549x, 2,544x, 2,653x (10/10 ≤3x PASS). Nihai ≤1,25x hedefi FAIL (0/10, oranlar ~1,49x–2,96x); Profil A p95/p99 `range_delete_10k` 4,158x/3,400x ve `update_100k` 3,545x/3,689x >3x. Karar: **`FAIL — WRITE PERFORMANCE STILL BLOCKING`** (ilk zorunlu ≤3x p50 kapısı ayrıca PASS). Çıktılar `build/s9/skill25_base_A/`, `skill25_base_B/` (baseline `bd09b6a`), `skill25_final_A/`, `skill25_final_B/`; ayrıntı `docs/finalization/SKILL25_RANGE_DML_REPORT.md`. Doğruluk: `tests/skill25_dml` 78 PASS / 0 FAIL (`build/s9/s25dml_run.log`, HEAD `da4f3e3`), WSL 14 zorunlu regresyon 14/14 PASS (`build/s9/s25_regs1.log`); `wal_limit` 25 PASS / 0 FAIL (`239e471`). Adalet sınırları: VDB `CheckpointBytes=8 MB` otomatik checkpoint vs SQLite WAL checkpoint zamanlaması birebir aynı değil; VDB WAL byte süreç içi sayaçla ölçülmedi (NOT-RUN), `wal_bytes` commit sonrası 0 raporlanır; `TPkOrdCache` prefill'de dolar; SQLite tarafı Python `sqlite3` `cur.execute`/commit süresidir. H31 geri alındı.
> **Son değişiklikler:** `0fb4bd3` (flat batch write-set), `bd09b6a` (page-local UPDATE doğruluk, CRC seal `InstallPage`, 100K gates), `da4f3e3` (`FreeEmptyPages` FindFrame yeniden okuma + `BatchDeleteWithOld` tek geçiş tombstone), `239e471` (`AddPending` LSN yükseltmesinde `PageSeal`; `wal_limit` kurtarma sonrası CRC hatası düzeldi). `docs/finalization/SKILL25_RANGE_DML_REPORT.md` bu HEAD'de eklenen SKILL25 teslim raporudur.

# CHECKPOINT / WAL BUDAMA / OTURUM GORUNUMU TUTARLILIGI (SKILL10 / F17)

Tarih: 2026-11-30
Kapsam: VDB V3 (V2 kapsam disi)
Baslangic HEAD: `ff05855`
Durum: duzeltme uygulandi ve kapi yesil; ancak so turda bulunan oturum-gorunumu
kusuru ACIK (bolum 9). Uzun soak NOT-RUN.

---

## 1. Kisa ozet

F17/W3 sinifinin checkpoint tarafi kok nedenden kapatildi:

* Checkpoint, WAL'i **oturumun gorunum LSN'inden (ViewLsn)** taramaya
  basliyordu. Bu bir *oturum* siniridir, *kalicilik* siniri degildir. Baska
  bir oturumun onayli commit'leri bu sinirin ustunde kaliyor, checkpoint
  onlari uygulamadan WAL'i budayabiliyordu.
* Duzeltme: checkpoint tabani artik **kalici checkpoint siniri**
  (`FWal.HeaderLsn`) uzerinden kurulur. Bu sinir "veri dosyasi bu LSN'e kadar
  tamamen guncel ve fsync edilmis" demektir.
* Truncate hala **ana dosya fsync edildikten sonra** cagrilir; bu sira
  degistirilmedi ve kanitlandi (bolum 5.3).

Kullanici denetim noktalari icin dogrudan cevaplar:

| Denetim noktasi | Sonuc | Kanit |
|---|---|---|
| CHECKPOINT LSN ile ViewLsn ayrimi | AYRILDI | bolum 3, 5.1 |
| WAL hangi noktadan itibaren taraniyor | `FWal.HeaderLsn` (kalici sinir) | bolum 3, 5.2 |
| Truncate oncesi ana dosya fsync | VAR, sira korunuyor | bolum 5.3 |

---

## 2. Kok neden (kaynak satirlari)

### 2.1 Eski checkpoint akisi

`VDbPageEngine.pas`, `TVdbPageEngine.Checkpoint` (duzeltme oncesi surum):

```
FWal.Recover(ApplyRecoveredView, st, 0, FStore.ViewLsn, True);
```

`MinLSN` parametresi `FStore.ViewLsn`, yani **bu oturumun** eksiksiz uyguladigi
son commit. `TVdbPageWal.Recover` icinde:

```
if lsn <= MinLSN then  { kayit atlanir }
```

`VDbPageWal.pas` satir 1341-1343. Yani ViewLsn'in altindaki/ona esit her kayit
"zaten uygulanmis" varsayimiyla atlanir.

### 2.2 Neden yanlis

Iki backend ayni dosyayi acar. Her backend **kendi** motorunu kurar
(`VDbBackendV3.pas`, `InitBackend`, `FEng := NewEngine(ADbPath)`), yani
paylasilan store yoktur; her oturumun kendi `FViewLsn`'i vardir.

Sirali olay:

1. A taban satirlari yazar, checkpoint eder. WAL bosalir; ana dosya H1
   sinirina kadar guncel + fsync'li.
2. B acilir. B'nin ViewLsn'i = H1.
3. A yeni bir kumeyi commit eder. Commit **yalniz WAL'e** gider:
   `DoCommit` ana dosyaya hicbir sey yazmaz (VDbPageEngine.pas yorumu ve
   `FWal.AppendFrame` + `FWal.Commit`), sonra `SetViewLsn(FWal.WrittenLsn)`.
   A'nin LSN'i L2 > H1. B bunu gormedi, B'nin ViewLsn'i hala H1.
4. B checkpoint calistirir. Taban = B.ViewLsn = H1.
   * `Recover(MinLSN = H1)` L2 cercevelerini **uygulamaz**.
   * `Flush(DoSync)` ana dosyaya yalniz kendi onbellegindekini yazar.
   * `Truncate(FStore.LSN)` WAL'i L2 dahil siler.

Sonuc: ana dosyada A'nin kumesi yok, WAL'de de yok. A'nin **canli gorunumu**
ile disk/reopen gorunumu ayrisir. A'nin onbellegi kaybolursa (surec olur,
onbellek tahliye edilir) kayit fiziksel olarak da yok olur.

Bu, `FWal.Truncate` icindeki uyarinin ta kendisidir: WAL budama, ancak o LSN'e
kadar olan her sey ana dosyaya yazilip kalicilastirildiysa guvenlidir.

### 2.3 Neden ViewLsn "genellikle" ise yariyordu

`AcquireWriteHold` yazicilari checkpoint boyunca serilestirir (Fix 9ad) ve kilit
alma yolunda `RefreshUnderExclusive -> StoreRefreshed -> InstallPage(..., True)`
calisir; bu, yabanci commit cercevelerini **kirli** olarak onbellege kurar ve
sonraki `Flush` bunlari diske yazar. Bu yuzden oturum-ici senaryoda kayip
cogunlukla maskeleniyordu (bkz. bolum 8.2: `legacy_refresh_korudu`).
Maskeleme bir garanti degildir; hangi sayfalarin onbellekte kaldigina baglidir.
Taban yanlis oldugu surece bu bir sans meselesidir.

---

## 3. Duzeltme

`VDbPageEngine.pas`, `TVdbPageEngine.Checkpoint`:

```pascal
  { SKILL10 - KALICI CHECKPOINT SINIRI ile OTURUM GORUNUMU AYRIMI. }
  cpBase := FWal.HeaderLsn;
  if FDebugLegacyCpBase then
    cpBase := FStore.ViewLsn;
```

ve dongu icinde:

```pascal
  FWal.Recover(ApplyRecoveredView, st, 0, cpBase, True);
```

Ek olarak Truncate oncesi sinir korumasi:

```pascal
  if FStore.DurableLsn > FStore.LSN then FStore.SetLSN(FStore.DurableLsn);
  { SKILL10: baska bir oturumun daha ileri checkpoint siniri geri cekilmesin. }
  if FWal.HeaderLsn > FStore.LSN then FStore.SetLSN(FWal.HeaderLsn);
  FWal.Truncate(FStore.LSN);
```

Guncel satirlar (VDbPageEngine.pas):

| Ne | Satir |
|---|---|
| `Checkpoint` baslangici | 1965 |
| `CrashPoint(CP_BEFORE_RESERVE)` (kilit oncesi) | 1989 |
| `CrashPoint(CP_BEGIN)` / `CP_AFTER_RESERVE` | 1992 / 1993 |
| `cpBase := FWal.HeaderLsn` | 2047 |
| `FWal.Recover(..., cpBase, True)` | 2065 |
| `CrashPoint(CP_AFTER_RECOVER)` | 2074 |
| `AwaitDurable` + `SetDurableLsn` | 2075-2105 (2101) |
| `CrashPoint(CP_BEFORE_FLUSH)` | 2106 |
| `FStore.Flush(DoSync)` | 2107 |
| `CrashPoint(CP_AFTER_FLUSH)` | 2108 |
| DurableLsn / HeaderLsn clamp | 2116-2122 |
| `CrashPoint(CP_BEFORE_TRUNC)` | 2123 |
| `FWal.Truncate(FStore.LSN)` | 2125 |
| `CrashPoint(CP_AFTER_TRUNC)` / `CP_DONE` | 2129 / 2138 |

`HeaderLsn` anlami `VDbPageWal.pas` satir 167-175 yorumunda tanimlidir: WAL
basligindaki checkpoint LSN'i; veri dosyasi bu LSN'e kadar TAMAMEN gunceldir ve
Truncate oncesinde dosya fsync edilmistir. Yani dogru taban budur.

### 3.1 Neden bu taban guvenli

* `cpBase <= her onayli commit LSN'i` oldugu icin hicbir onayli commit
  atlanmaz (asil kusur buydu).
* `cpBase` kalici oldugu icin (`HeaderLsn` yalniz basarili bir Truncate'te
  ilerler, ve Truncate ancak fsync sonrasi cagrilir) taban "diskte var" demektir;
  tabanin altindaki kayitlari atlamak guvenlidir.
* Taban sabit tutulur (dongu icinde degismez), boylece repeat dongusu ayni
  sinirdan tutarli sekilde ilerler.

---

## 4. LSN'lerin gercek anlami

| LSN | Kim yazar | Anlami |
|---|---|---|
| `WrittenLsn` | `TVdbPageWal` | WAL'e **yazilmis** son commit siniri. Diske uygulanmis demek DEGIL. |
| `AppliedLsn` | `TVdbPageWal.Recover` (Stats) | Kurtarma sirasinda **gercekten uygulanan** son commit. Yalniz commit kaydi gunceller (Fix 9g). |
| `ViewLsn` | oturum (`SetViewLsn`) | Bu oturumun **eksiksiz uyguladigi** son commit. Oturuma ozel; kalicilik iddiasi tasimaz. |
| `DurableLsn` | `.gen` offset 8, `SetDurableLsn` | WAL fsync onayli sinir. Monoton artar (`InterlockedCompareExchange`). |
| `HeaderLsn` = checkpoint LSN | `TVdbPageWal.Truncate` | Ana dosyaya uygulanip **kalicilastirilmis** commit siniri. Checkpoint tabani budur. |

Kritik ayrim: `ViewLsn` bir oturum gorusudur, `HeaderLsn` bir kalicilik
sozlesmesidir. Checkpoint ikincisine dayanmalidir.

---

## 5. Kullanicinin denetim noktalari

### 5.1 CHECKPOINT LSN ile ViewLsn ayrimi

Ayrildi. Checkpoint tabani `FWal.HeaderLsn`. `ViewLsn` artik checkpoint
tabaninda kullanilmiyor; yalniz `FDebugLegacyCpBase` (test kancasi) ile
yeniden uretilebiliyor. Kapi bu farki olcer:

```
legacy: legacy_taban_view - taban=3 view=3 written=3
fix   : fix_taban_kalici - taban=2 hdr=2 written=3 (kalici sinirdan tarandi)
```

`fix` satirinda taban (2) = HeaderLsn (2) < WrittenLsn (3): checkpoint
kendisinden sonra gelen commit'i de kapsiyor. `legacy` satirinda taban
ViewLsn'e esit.

### 5.2 WAL hangi noktadan itibaren taraniyor

`FWal.Recover(ApplyRecoveredView, st, 0, cpBase, True)` ve
`cpBase = FWal.HeaderLsn`. Yani tarama **kalici checkpoint sinirindan**
baslar; bu sinirin altindaki kayitlar atlanir (zaten diskte), ustundeki tum
onayli commit'ler uygulanir.

Not: `StoreRefreshed` (oturum tazeleme yolu) `MinLSN = 0` ile tarar; orada
amac diskte olup bitmemis her seyi onbellege almak oldugu icin genis tarama
dogrudur. Iki yolun farki bilinclidir.

### 5.3 Truncate oncesi ana dosya fsync

VAR. Sira:

1. `FStore.Flush(DoSync)` - VDbPageEngine.pas satir 2107.
2. `TVdbPageStore.Flush`: her kirli cerceve icin `PageSeal` + `WritePageAt`
   (veya `StaleOnDisk` ise diskteki daha yeni imaj benimsenir), `FMetaDirty`
   ise `SaveMeta`, sonra:

   ```
   if DoSync then VDbFlushStream(FStream);
   ```

   VDbPageStore.pas satir 5040-5041.
3. `VDbFlushStream` -> `VDbSync.pas` satir 542-547:
   Windows `FlushFileBuffers(S.Handle)`, UNIX `FpFsync`.
4. Ancak bundan sonra `FWal.Truncate(FStore.LSN)` - satir 2125.

Dogrulama: `FWal.Truncate` icinde (`VDbPageWal.pas` satir 1669+) budama karari
`WalBodySafeToPrune(CheckpointLSN, maxLsn)` ile verilir; hedefin otesinde
herhangi bir gecerli kayit varsa **hicbir sey** budanmaz, baslik yazilmaz,
bellek tamponu atilmaz. `FWrittenLsn` maxLsn ile yukseltilmez (Fix 9g).

---

## 6. Uygulanan protokol ve sayaclar

Duzeltilmis checkpoint protokolu (islem sirasi):

1. `CrashPoint(CP_BEFORE_RESERVE)` - rezervasyon oncesi.
2. Yazma kilidi (`TryAcquireWriteHold` / `AcquireWriteHold`) - yazicilarla
   serilestirme; `CrashPoint(CP_BEGIN)`, `CrashPoint(CP_AFTER_RESERVE)`.
3. `cpBase := FWal.HeaderLsn` - kalici sinir.
4. `FPending` imajlarini `InstallPage` ile kur, `ClearPending`.
5. `FWal.Recover(..., cpBase)` - hedefe kadar tum onayli commit'ler.
   `CrashPoint(CP_AFTER_RECOVER)`.
6. `AwaitDurable(FWal.WrittenLsn)` + bariyer dogrulama -> `SetDurableLsn`.
7. `CrashPoint(CP_BEFORE_FLUSH)`; `FStore.Flush(DoSync)` (ana dosya fsync);
   `CrashPoint(CP_AFTER_FLUSH)`.
8. `SetLSN(max(DurableLsn, HeaderLsn))` clamp.
9. `CrashPoint(CP_BEFORE_TRUNC)`; `FWal.Truncate(FStore.LSN)`;
   `CrashPoint(CP_AFTER_TRUNC)`.
10. `CrashPoint(CP_DONE)`.

Raporlanan sayaclar (NoteEv / DebugLastCheckpoint):

* `cp:basi hdr=<H> view=<V> lsn=<L> written=<W> dur=<D>`
* `cp:trunc lsn=<L> view=<V> dur=<D> written=<W> hdr=<H>`
* `DebugLastCheckpoint(out Base, Hdr, View, Written)` - test kancasi.
* Satir sayilari: kapi her senaryoda checkpoint oncesi/sonrasi A ve B
  gorunumunu, taze RO sayimini ve reopen sayimini ayri ayri yazdirir.

Olculen tipik degerler (fix senaryosu): `taban=2 hdr=2 written=3`, yani
checkpoint kendisinden sonraki bir commit'i de kapsayacak sekilde taradi.

---

## 7. Degisen dosyalar

| Dosya | Degisiklik |
|---|---|
| `VDbPageEngine.pas` | +90 / -11: checkpoint tabani `HeaderLsn`, Truncate clamp, 4 yeni crash asamasi, `NoteEv` sayaclari, `DebugSetLegacyCheckpointBase` + `DebugLastCheckpoint` test kancalari |
| `tests/checkpoint_view_consistency/checkpoint_view_consistency.lpr` | YENI kapi (34 olcum) |
| `tests/crash_points/crash_points.lpr` | +5: cp asamalari 8..11 icin `RunStage` |
| `tests/run_gates.sh` | +8: kapi build (satir 177) + run (satir 300) |

Arayuz degismedi: `IVDbBackend`'e metot eklenmedi. Test kancalari
`TVdbPageEngine` uzerindedir, arayuz disidir.

---

## 8. Olcumler

### 8.1 Yeni kapi: checkpoint_view_consistency

`build/s9/g3.sh checkpoint_view_consistency tests/checkpoint_view_consistency/checkpoint_view_consistency.lpr`
-> BUILD OK, RC=0, **PASS=34 / FAIL=0**.

Kapsanan olcumler (senaryo basina):

* Ayni surecte iki backend: A'nin commit oncesi/sonrasi kendi gorunumu, B'nin
  checkpoint sonrasi gorunumu, A'nin checkpoint sonrasi CANLI gorunumu, taze
  ucuncu RO oturum, reopen sayimi, reopen anahtar taramasi, duplicate PK,
  VERIFY.
* Ayri OS sureci: iki cocuk surec ayri commit'ler yapar, ebeveyn checkpoint
  eder; taze sayim = 450, eksik = 0, reopen = 450, VERIFY temiz.
* Arka arkaya checkpoint: ikinci kume sonrasi tekrar checkpoint; taze eksiksiz,
  reopen = 450, VERIFY temiz.
* Bos WAL: bos WAL uzerinde 3 kez arka arkaya checkpoint; sayim = 50.
* Cok sayfa: satir govdesi 180 bayt, 200 satirlik kumeler cok sayfaya yayilir.

Kapi yalniz reopen dogru diye PASS vermez: A'nin canli gorunumu, taze RO ve
reopen ayni kumeyi gormek zorundadir. Rastgele `Sleep` yok; yaris siralamayla
(commit'lerin sirasi) ve `DebugSetLegacyCheckpointBase` kancasiyla deterministik
uretilir.

### 8.2 Duzeltme oncesi / sonrasi kanit

`legacy` senaryosu duzeltme oncesi tabani (`ViewLsn`) yeniden uretir:

```
legacy: legacy_taban_view - taban=3 view=3 written=3
        legacy_legacy_refresh_korudu - taze_eksik=0
        (kilitsiz tazeleme kurtardi; taban yine de yanlis - 6b)
fix   : fix_taban_kalici - taban=2 hdr=2 written=3 (kalici sinirdan tarandi)
        fix_taze_eksiksiz - taze_eksik=0
```

Durust yorum: legacy modda bu senaryoda **fiziksel kayip olmadi**, cunku yazma
kilidi alinirken `RefreshUnderExclusive -> StoreRefreshed` yabanci cerceveleri
kirli olarak onbellege kurup `Flush` ile diske yazdi (maskeleme). Bu yuzden
kapi "kayip uretildi" iddiasini ZORLAMAZ; olctugu asil kanit **taban farkidir**
(3 vs 2) ve `legacy` tabaninin yanlis oldugunun dogrudan gosterimidir.
Maskeleme garanti degildir: onbellek tahliyesi, surec olumu veya farkli
cerceve kumesi durumunda ayni taban kayba yol acar.

### 8.3 Crash matrisi

`tests/crash_points` cp asamalari 8..11 eklendi:
`CP_BEFORE_RESERVE`, `CP_AFTER_RESERVE`, `CP_AFTER_RECOVER`, `CP_BEFORE_TRUNC`.

Sonuc: **36 PASS / 0 FAIL** (onceki 24; +12).

Her asama icin cocuk surec `TerminateProcess` ile olduruldu (rc=9), ebeveyn
yeniden acti: `COUNT=30 beklenen=30`, `VERIFY` temiz
(`sayfa=2 heap=1 anahtar=30 lsn=3`); checkpoint sonrasi yazma calisiyor
(`anahtar 101 -> 31 satir lsn=4`). Yani 11 noktanin tamami icin onayli commit
kaybi yok, duplicate PK yok, yarim commit basarili gosterilmiyor.

| # | Asama | Kapsam |
|---|---|---|
| 1 | rezervasyon oncesi | `CP_BEFORE_RESERVE` (yeni) |
| 2 | rezervasyon sonrasi | `CP_AFTER_RESERVE` (yeni) |
| 3 | WAL kurtarma sirasinda | mevcut recover hata kancasi |
| 4 | WAL kurtarma sonrasi | `CP_AFTER_RECOVER` (yeni) |
| 5 | pending yerles sonrasi | `CP_BEGIN` sonrasi yol |
| 6 | flush oncesi | `CP_BEFORE_FLUSH` |
| 7 | flush sonrasi | `CP_AFTER_FLUSH` |
| 8 | fsync sonrasi | `CP_AFTER_FLUSH` (Flush(DoSync) sonrasi) |
| 9 | sinir yazilmadan once | `CP_BEFORE_TRUNC` (yeni) |
| 10 | truncate sonrasi | `CP_AFTER_TRUNC` |
| 11 | bitis | `CP_DONE` |

### 8.4 Regresyon kapilari (seri kosuldu)

| Kapi | Sonuc |
|---|---|
| checkpoint_view_consistency (yeni) | PASS 34 / 0 |
| dirty_refresh | PASS 5 / 0 |
| freelist_multiwriter (seq) | PASS 56 / 0 |
| stale_image_guard | PASS 8 / 0 |
| gate_idle_lock | PASS 14 / 0 |
| wal_recovery | PASS 27 / 0 |
| crash_points | PASS 36 / 0 |
| page_integrity | PASS 14 / 0 |
| backup_restore | PASS 25 / 0 |
| soak_phased (quick, 30 s) | PASS 12 / 0 |
| soak_phased (write, 45 s, 1 yazici) | **4 PASS / 3 FAIL** (bolum 9) |

`soak_phased quick` ayrintisi: T4 hizli=9576 tarama=9576 distinct=9576;
T6 once=9576 sonra=9576; T7 kontrol toplami 4632016 = 4632016;
T9 VERIFY temiz (sayfa=89 heap=88 anahtar=9578 lsn=21831); T10 HATA=0.

### 8.5 Tam suite (run_gates.sh) - yeni kapi dahil

`C:\PROGRA~1\Git\bin\bash.exe tests/run_gates.sh build/gates2`
-> `build/s9/suite8.log`:

```
PASS=71  SKIP=4  FAIL=0   KOSAN KAPI: 71   SONUC: PASS
```

Yeni kapi suite icinde kostu:

```
PASS checkpoint_view_consistency | SONUC checkpoint_view_consistency PASS=34 FAIL=0
```

Onceki suite (SKILL9) 70 kapi idi; SKILL10 kapisi ile 71 oldu. SKIP'ler
degismedi ve PASS sayilmadi: `pg_client_matrix` (gercek istemci yok),
`fixtures_openssl`, `selftest_openssl`, `tls_client` (`VDB_CRYPTO_DLL` yok).

---

## 9. COZULMEYEN / ACIK KUSUR

### 9.1 soak_phased write (45 s, VDB_WRITE_THREADS=1) KIRMIZI

```
SONUC: 4 PASS, 3 FAIL
planlanan=45s gecen=106s   TOPLAM_OPS=49103 HATA=1 RET=4075
PASS W1  yazici 0 hata=0
PASS W3c yazici kayitlari diskte - diskte=49102 beklenen=49102
FAIL W3  yeniden acilista satir sayisi korundu - once=49103 sonra=49102
FAIL W3b taze okuyucu oturumla ayni - taze=49102 oturum=49103
FAIL W5  toplam islem hatasi sifir - HATA=1 RET=4075
PASS W4  VERIFY temiz - sayfa=436 heap=435 anahtar=49103 lsn=49124
BILGI crud-hata faz=ins delbase=11 msg=EVDbException: duplicate PK: 11
BILGI teshis surec_toplam: ... tazeleme_hata=4 ... monoton_lsn=461
```

Yorum (abartisiz):

* Yazicinin urettigi **tum** satirlar diskte (W3c PASS). Kalici veri kaybi
  kanitlanmadi.
* Sapma +1: oturum 49103 goruyor, reopen 49102. Fark, ana oturumun CRUD
  satiridir (id=11). VERIFY ayni dosyada 49103 anahtar goruyor; yani anahtar
  duruyor ama COUNT onu saymiyor -> **gorunum/COUNT ile fiziksel anahtar kumesi
  ayrisiyor**.
* `duplicate PK: 11`: onceki turdaki DELETE basarisiz olmus, satir gorunur
  kalmis, sonraki INSERT catismis. Yani basarisiz islem satiri gorunumde
  birakiyor (9bq/9bs ailesi).
* Bu imza **onceden de vardi**: `build/wtloop.sh 3` (degisiklik oncesi HEAD
  `ff05855`) main/1 kosusunda `once=30314 sonra=30313`, `W3b taze=30313
  oturum=30314`, `W5 HATA=326`. Yani bu fix'in regresyonu degil; 10M/F17'nin
  oturum-gorunumu yuzu.
* 4000+ `yazar rezervasyonu alinamadi` retry ve 45 s yerine 106 s: canlilik
  tarafinda ayrica incelenmeli (beklemesiz acilis yolu ile `.gen` acilis
  penceresi arasindaki yaris, wtloop ile ayni imza).

Bu nedenle soak_phased write kapisi **PASS sayilmadi** ve 900 s / 7200 s
soak'lar icin "dayaniklilik dogrulandi" DENMEZ.

### 9.2 Legacy maskelemesi

Bolum 2.3: oturum-ici senaryoda yabanci commit'ler `RefreshUnderExclusive`
sayesinde cogu zaman diske iniyor. Bu, yanlis tabanin zararini gizleyebilir.
Duzeltme tabani dogru yaptigi icin maskeleme artik gereklilik degil, ek
guvencedir; ancak "legacy taban zararsizdir" sonucu CIKARILAMAZ.

### 9.3 Uzun soak

`build/soak2.sh` (900 s) ve `build/soak3.sh` (7200 s) bu turda **NOT-RUN**.
SKILL10 bolum 9 geregi bu kapi gecmeden uzun soak nihai PASS olarak raporlanamaz.

---

## 10. Kabul kriterleri tablosu

| Kriter | Durum | Kanit |
|---|---|---|
| f9bw `sr:tam ... hasContent=0` deterministik uretim | KISMI | taban farki deterministik olarak uretiliyor (bolum 8.2); legacy modda bu senaryoda fiziksel kayip maskelendi |
| Duzeltme oncesi hata / sonrasi sifir | PASS (taban duzeyinde) | `legacy taban=3 view=3` vs `fix taban=2 hdr=2` |
| A canli gorunum eksiksiz | PASS | `_A_canli` = 250 / 450 |
| Taze ucuncu oturum ayni | PASS | `taze_eksik=0`, `taze_count` = beklenen |
| Reopen satir + checksum ayni | PASS | `reopen_count` = taze, VERIFY temiz |
| Duplicate PK = 0 (kapi) | PASS | `duplicate_pk hata=0` |
| Freelist / katalog kaybi yok | PASS | VERIFY `serbest`/`trunk` tutarli |
| Checkpoint fsync basarisizsa WAL korunuyor | PASS (kod yolu) | `WalBodySafeToPrune` false -> hicbir sey budanmaz |
| Crash: onayli commit korunuyor | PASS | crash_points 36/0 |
| ViewLsn / AppliedLsn / kalici sinir arasinda bosluk yok | PASS | taban = HeaderLsn, monoton clamp |
| Ayni surec + ayri surec | PASS | kapi varyantlari |
| Eski yesil kilit/tx/freelist testleri gerilemedi | PASS | bolum 8.4 + tam suite 71 PASS / 4 SKIP / 0 FAIL (bolum 8.5) |
| soak_phased write yesil (W3/W3b/W5) | **FAIL** | bolum 9.1 |
| 900 s / 7200 s soak | **NOT-RUN** | bolum 9.3 |

---

## 11. Cozulmeyen riskler

1. Oturum gorunumu ile fiziksel anahtar kumesi arasindaki +1 sapma ve basarisiz
   DELETE'in satiri gorunumde birakmasi (bolum 9.1) - ACIK. Kalici veri kaybi
   degil, ama gorunum tutarliligi kusuru.
2. Canlilik: 45 s'lik kosunun 106 s surmesi ve 4000+ retry. Beklemesiz acilis
   yolu ile `.gen` acilis penceresi arasindaki yaris (wtloop ile ayni imza).
3. Legacy maskelemesi (bolum 9.2) - testlerde yanlis taban zararsiz gorunebilir.
4. Uzun soak kosulmadi (bolum 9.3).
5. `soak_phased` write kapisi suite'te (run_gates.sh) yok; ayrica kosuldu.
   `dirty_refresh`, `freelist_multiwriter` da suite kapsaminda degil.

---

## 12. Sonuc

Checkpoint tabani artik oturum gorunumu degil kalici checkpoint siniri; WAL
budama yalniz tum onayli commit'ler uygulanip ana dosya fsync edildikten sonra
yapiliyor. Bu, F17'nin checkpoint tarafindaki kok nedenini kapatir ve 34
olcumluk deterministik kapi ile dogrulanir. Tam suite bu degisiklikle
71 PASS / 4 SKIP / 0 FAIL (yeni kapi dahil); onceki 70 kapi gerilemedi.

Ancak oturum gorunumu/COUNT tarafindaki +1 sapma ve basarisiz DELETE kusuru
ACIK; soak_phased write bu yuzden kirmizi ve uzun soak NOT-RUN. Bu haliyle
"F17 tamamen kapandi" DENMEZ; "checkpoint/WAL budama kaynakli kayip sinifi
kapandi, oturum gorunumu sinifi acik" demek dogru olanidir.
