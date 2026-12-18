> **Reviewed HEAD:** `087fe5e6cfe87560949a7db6a4b9e721d08fc40c` (2026-12-18)
> **Güncel tam süit (tur 3, kaynak `87dd77d`; motor kodu sonrasında değişmedi — yalnız bağımsız `bench_10m` testi eklendi, 112 kapı listesi sabit):** 112 kapı → Windows FPC 3.2.4 i386 `111 PASS / 1 SKIP / 0 FAIL` (`build/s9/gates_full30.log`), Windows FPC 3.2.2 i386 `111 PASS / 1 SKIP / 0 FAIL` (`build/s9/gates_win322d.log`), Win64 FPC 3.2.2 `x86_64-win64` `111 PASS / 1 SKIP / 0 FAIL` (`build/s9/gates_win64d.log`), WSL FPC 3.2.2 `linux-x86_64` `108 PASS / 4 SKIP / 0 FAIL` (`build/s9/gates_wsl6.log`); 4341 PASS / 0 FAIL / 11 SKIP alt kontrol; tek SKIP nedeni `pg_client_matrix` (gerçek PostgreSQL istemcisi yok); WSL SKIP'leri `pg_client_matrix`, `interop_external` (pyarrow yok), `fixtures_openssl`, `selftest_openssl` (OpenSSL DLL yolu verilmedi). Makine okunur: `docs/finalization/gate_summary.csv` (112 satır) + `notrun_register.csv` (9 satır).
> **10M odaklı 64-bit test seti (`087fe5e`, `tests/bench_10m/bench_10m.lpr`):** Win64 FPC 3.2.2 `ppcx64` `x86_64-win64`, `B10M_10000000_r4` (C: çalışma dizini, `DurableOnFlush=0`, varsayılan 64 MB WAL): 310 s, **13 PASS / 0 FAIL**, RC=0; 10M toplu INSERT 67,68 s, ikincil indeks 30,00 s, bileşik indeks 32,27 s, nokta p50 58 µs, range p50 47,5 ms (1 uç tarama 8,755 s), COUNT(*) 3,35 s, GROUP BY 4,55 s, aggregate JOIN 25,37 s, UPDATE 1.000 satır 7,95 s, DELETE 100 satır 12,51 s, yedek 515.141.632 bayt/3,09 s, restore 7,60 s, recovery_open 7,82 s; RSS 4.812.259.328, tepe 6.469.918.720. `B10M_10000000_r1` (D: disk doldu, WAL yazma hatası) ve `r2` (RC=127 path) kanıtı korunur; `r3` sıralanmamış yüzdelik nedeniyle `r4` ile değiştirildi (tarihsel). **10M tam 42 fazlı SQLite karşılaştırmalı benchmark NOT-RUN.**
> **Aggregate JOIN 2M tavanı düzeltmesi (`87dd77d`):** `VDbExecutor.pas` `TryJoinAgg`/`EmitMatch` 2M eşleşme tavanı yalnız non-aggregate yolda kalır (aggregate satır materyalize etmez); sayaçlar Int64. Kırmızı `build/s9/lim_red_join` 28 PASS/3 FAIL (`L9a/L9c/L9e` `ecLimit JOIN sonucu cok buyuk`), yeşil `build/s9/lim_green` 31 PASS/0 FAIL (`L9a/L9c=2000100`, `L9b/L9d=ecLimit`, `L9e=0`).
> **Win64 büyük veri (`87dd77d` + `bench_scale` `VDB_BENCH_WAL_MAX_BYTES`):** FPC 3.2.2 `ppcx64` `x86_64-win64`; `B64_2000000_wal1g_r2` (63 s) ve `B64_5000000_wal1g_r2` (170 s), profil B (`DurableOnFlush=0` ↔ SQLite `synchronous=NORMAL`), `VDB_BENCH_WAL_MAX_BYTES=1 GiB` açıkça ayarlı: 42 faz, 11 PASS/0 FAIL, 13/13 doğruluk kontrolü iki motorda eşit, S7 4.999.500, S8 50/0, S8b doğru, S9 toplam=81.400 yanlış=0. 5M: RSS 2.514.391.040, tepe 4.245.078.016. Varsayılan 64 MB WAL tavanı tek büyük UPDATE'te yetmedi (`B64_2000000_r1`/`B64_5000000_r1` 14 fazda `WAL boyu siniri asildi` NOT-RUN kanıtı korunur).
> **32/64-bit denetimi tur 2 (`0b7aed3`):** Önceki kanıt korunur (WAL tampon sert tavanı, `InstallPage` `VDB_MAX_PAGES`, `NextLSN` sarma, `VDbIdxFile` 2 GB, `VDbUndo` Int64, Arrow/Events/Replication/ChangeLog sınırları; WSL Valgrind 11 hedef `build/s9/valgrind4/` 0 hata, 0 definitely lost).
> **SKILL23 turları ek kanıtlar:** 15 dk soak `build/s9/soak900g` (HEAD `3834f5a`) 12 PASS/0 FAIL; 1 saat soak `build/s9/soak3600a` (HEAD `471bc06`) 12 PASS/0 FAIL; WSL Valgrind Memcheck 11 hedef `build/s9/valgrind4/` 0 hata, 0 definitely lost; heaptrc 12 hedef (`build/s9/heaptrc/`); benchmark/SQLite A/B `bench_new`, `bench_extra_out`, `bench_workloads` (HEAD `471bc06`); 6h/24h soak, 10M tam benchmark, gerçek PostgreSQL, ARM/macOS/BSD, 32-bit Linux/big-endian NOT-RUN (`notrun_register.csv`).
> **STALE:** Bu belgenin aşağıdaki eski tarihli/SHA'lı bölümleri tarihsel kayıttır; güncel durum bu blokta ve sona eklenen SKILL23 bölümlerindendir.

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
