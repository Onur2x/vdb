> **Reviewed HEAD:** `7feddd3c20d50e48cdeae86e166039721572ab24` (2026-12-19)
> **Güncel tam süit (HEAD `7feddd3`; 112 kapı listesi sabit):** Windows FPC 3.2.4 i386 `111 PASS / 1 SKIP / 0 FAIL` (`build/s9/gates_full32.log`, 4341 PASS / 0 FAIL / 11 SKIP alt kontrol), WSL FPC 3.2.2 `linux-x86_64` `108 PASS / 4 SKIP / 0 FAIL` (`build/s9/gates_wsl11.log`, 4267 PASS / 0 FAIL / 9 SKIP alt kontrol); Windows tek SKIP `pg_client_matrix` (gerçek PostgreSQL istemcisi yok); WSL SKIP'leri `pg_client_matrix`, `interop_external` (pyarrow yok), `fixtures_openssl`, `selftest_openssl` (OpenSSL DLL yolu verilmedi) — SKIP'ler PASS sayılmadı. Makine okunur: `docs/finalization/gate_summary.csv` (112 satır, Windows koşusu) + `notrun_register.csv` (9 satır). Önceki Win32 3.2.2 / Win64 3.2.2 / WSL tur 6 / WSL tur 10 sayıları bu HEAD'de yeniden koşulmadı (tarihseldir).
> **Tur A–E yazma performansı (`write_gates`, HEAD `d8d290c`, 1 ısınma + 5 tekrar, `PROFILE_MATCH=yes`, `ERRORS=0`, Windows FPC 3.2.4 i386, Python 3.14.0, SQLite 3.50.4; `build/s9/wg_A_full_d8d/`, `build/s9/wg_B_full_d8d/`):** p50 VDB/SQLite oranı — Profil A (`DurableOnFlush=1` ↔ WAL+FULL): bulk 100K 1,608x PASS, bulk 1M 2,126x PASS, autocommit 10K 1,203x PASS, autocommit 100K 1,156x PASS, point_delete 0,270x PASS, range_delete_500 3,333x **FAIL**, range_delete_10k 10,562x **FAIL**, update_10k 10,113x **FAIL**; Profil B (`DurableOnFlush=0` ↔ WAL+NORMAL): 2,446x PASS, 2,484x PASS, 2,321x PASS, 1,974x PASS, 2,182x PASS, 8,809x **FAIL**, 15,221x **FAIL**, 13,533x **FAIL**. Karar: **`FAIL — WRITE PERFORMANCE STILL BLOCKING`** (3× release eşiği range_delete_500/10k ve update_10k'da aşılıyor). Adalet sınırları: VDB `CheckpointBytes=8 MB` otomatik checkpoint vs SQLite WAL checkpoint zamanlaması birebir aynı değil (`wal_bytes` raporlandı); VDB `TPkOrdCache` prefill sırasında dolar, testte ayrıca `BuildPkIdx` ısıtması yapılmadı; SQLite tarafı Python `sqlite3` yalnız `cur.execute`/commit süresidir. H31 bitişik undo tamponu denendi, ölçülebilir kazanç yok, geri alındı.
> **Son değişiklikler:** H26 (`0899ee1`), H27 (`47e0af8`), H28a/b/c (`f8f734f`, `ce55d82`, `a03445b`), H29 (`1206e1c` PK ordinal cache + PK BETWEEN hızlı DELETE/UPDATE), H30 (`ec370b9` heap `PutWithOld`), `d8d290c` (repl grup dizini fsync'i taşıma partisi sonunda bir kez; WSL `repl_v3` d11 düzeldi: 270 PASS / 0 FAIL / 0 NOTRUN), `4f6e009` (`writer_reservation_liveness` eşzamanlılık ölçümü `GetTickCount64` → QPC/clock_gettime mikrosaniye; Windows suite 111 PASS).

# VDB V3 - Coklu Yazar Regresyon Kapisi

Tarih: 2026-11-27
Kapsam: iki veya daha fazla oturum ayni veritabanina uzun sure yazarken
        cift sayfa tahsisi ve commit edilmis kayit kaybi olmadiginin
        tekrarlanabilir gosterimi
Platform: Windows (i386-win32, fpc 3.2.4)

## 1. Amac

SKILL9'un gercek kilometre tasi: ayni dosyaya uzun sureli coklu yazar
yuku altinda

- hicbir sayfanin iki kez tahsis edilmedigini,
- hicbir commit edilmis kaydin kaybolmadigini

deterministik ve tekrarlanabilir kapilarla gostermek.

## 2. Arac

`tests/freelist_multiwriter/freelist_multiwriter.lpr` (saf native, harici
DLL yok).

Modlar:

- `seq` (varsayilan): iki backend ayni dosya, 10 tur. A her turda 40
  INSERT, B 25 DELETE; cift turlerde B checkpoint, 3'un katinda A
  checkpoint. R=4/8'de trunk devri (120 DELETE + 100 INSERT), R=6/10'da
  bayat cerceve senaryosu (20 INSERT sonrasi B checkpoint).
- `thr`: tek surec, iki yazar thread'i (8 s) + ana thread her 250 ms
  checkpoint.
- `proc`: iki ayri surec (cocuk `worker` modu, 6 s) + ana surec
  checkpoint.
- `worker`: cocuk surec modu (dogrudan cagrilmaz).

Kapilar:

- V1: tam `VerifyEx(vmFull, True, rep)` -- TAZE salt-okunur backend ile
  (sayfa, heap, CRC, trunk, serbest zincir, anahtar sayisi).
- V2: `AStore.VerifyFreeList(fp, err)` -- serbest zincir butunlugu.
- V3: `AStore.FreeCount = Length(fp)` -- meta ile zincir uyumu.
- V4: `PageCount` monoton artar (asla geri gitmez).
- V5: `CountRows` = beklenen satir sayisi (commit edilmis kayit kaybi
  yok / fazla satir yok).
- V6: silinen kimlikler geri gelmiyor (`RowExists` = False).

Gecici hatalar (`yazma cakismasi`, `mesgul`, `busy`,
`onbellek tazelenemez`) sinirli retry ile yeniden denenir; freelist, WAL,
CRC ve okuma hatalari ASLA retry edilmez, dogrudan FAIL'dir.

## 3. Bulunan gercek hata: atomik olmayan otomatik INSERT

Kapi ilk kosularda kararsizdi: 8 kosunun 4'u FAIL.

```
GERCEK_HATA EVDbException: duplicate PK: 110000351 tekrar=0
V5 sayi=452 beklenen=450   (fazla 2 satir)
V5 sayi=401 beklenen=429   (eksik 28 satir)
```

Kok neden (trace ile kanitlandi):

1. Hizli literal INSERT yolu (`TVSql.Exec`) yalniz `not InBatch` iken
   `ExecFastLiteralInsert` cagirir.
2. Bu fonksiyon TEK satirlik INSERT'te batch ACMIYORDU. `FT.Insert` ->
   `TVdbBackendV3.PutPtr`, `s = nil` (batch yok) dalinda satiri motora
   `FEng.Insert` ile UYGULUYOR ve `FDirty := True` yapiyordu.
3. Donuste `if Backend.Dirty then Backend.Flush` -> `FEng.Commit`,
   baska oturumun commit'ini gorunce `EVdbPageEngine 'baska bir surec
   commit etti; acik islem varken onbellek tazelenemez'` atiyordu.
4. Satir BELLEKTE kaliyordu. Cagiran hata goruyor, yeniden deniyor;
   `FKvB.Exists` artik true oldugu icin `duplicate PK` aliyordu. Satir
   sonraki basarili flush ile KALICI oluyordu: fazla satir ve sayac
   uyusmazligi.

Trace sayaclari (VDB_MW_TRACE=1, duzeltme oncesi): `PUTA` ~6200
(otomatik commit), `PUTB` 0 (batch). DELETE/UPDATE yollari zaten
`ownBatch := not InBatch; BeginBatch ... CommitBatch/AbortBatch`
desenini kullaniyordu; yalniz iki INSERT hizli yolu eksikti.

## 4. Duzeltme

Dosya: `VDbExecutor.pas`

- `ExecFastLiteralInsert`: tek ve cok satir AYNI atomik yolda. Batch
  yoksa `BeginBatch`; tum satirlar `FT.Insert`; basarida `CommitBatch`;
  hata yolunda `AbortBatch` ve asil hata yeniden yukseltilir.
- `ExecFastParamInsert`: ayni desen (`ownB := not InBatch`).

Sonuc: statement atomicity. Hata yolunda motora HICBIR SEY uygulanmaz;
commit anindaki cakisma `VerifyNoConflict` ile `ApplyBatch` ONCESI
yakalanir, `AbortBatch` temiz kapatir, yeniden deneme guvenlidir.

## 5. Sonuclar (duzeltme sonrasi, seri kosular)

```
seq : SONUC freelist_multiwriter mod=seq  PASS=56 FAIL=0
      final V1_verify sayfa=7 serbest=0 heap=6 tasma=0 trunk=0
      anahtar=591 lsn=1292; V5 sayi=590 beklenen=590;
      V6 kontrol=350 geri_gelen=0
thr : SONUC freelist_multiwriter mod=thr  PASS=6 FAIL=0
      t1 ins=4281 del=4231 hata=0 tekrar=20
      t2 ins=2761 del=2711 hata=0 tekrar=28 checkpoint=32
      V1_verify sayfa=5 serbest=0 heap=4 trunk=0 anahtar=401
proc: SONUC freelist_multiwriter mod=proc PASS=7 FAIL=0
      cikis1=0 cikis2=0; V1_verify sayfa=5 serbest=0 heap=4 trunk=0
```

Tekrarlanabilirlik: `thr` 20/20, `proc` 8/8 kosu temiz (28/28, `rc=0`,
`GERCEK_HATA`/`duplicate` sayisi 0). Tum kalan gecici hatalar gercek
iyimser `yazma cakismasi`; `'onbellek tazelenemez'` sayisi 0.

Onceki kararsizlikla karsilastirma: ayni kapi duzeltme oncesi 6 kosuda 1,
8 kosuda 4 kez FAIL veriyordu; artik 28/28 temiz.

## 6. Sinirlar (durust)

- Bu kapi iki yazar (thread veya surec) kullanir; 3+ yazar ve daha uzun
  sureli soak `soak_phased` ile ayrica kosulur (bkz. SOAK_GATE_AUDIT.md).
- Kapilar sayfa/heap/CRC/trunk butunlugunu ve satir sayisini denetler;
  her satirin ICERIGINI satir satir karsilastirmaz (V6 silinen
  kimlikleri, V5 sayiyi dogrular).
- Windows i386 uzerinde olculmustur; Linux kosusu bu raporda yoktur.

## 7. Tekrar uretme

```
build\s9_one.sh freelist_multiwriter tests/freelist_multiwriter/freelist_multiwriter.lpr
build\s9\freelist_multiwriter\freelist_multiwriter.exe seq  build\s9\mw_seq
build\s9\freelist_multiwriter\freelist_multiwriter.exe thr  build\s9\mw_thr
build\s9\freelist_multiwriter\freelist_multiwriter.exe proc build\s9\mw_proc
```
