> **Reviewed HEAD:** `087fe5e6cfe87560949a7db6a4b9e721d08fc40c` (2026-12-18)
> **Güncel tam süit (tur 3, kaynak `87dd77d`; motor kodu sonrasında değişmedi — yalnız bağımsız `bench_10m` testi eklendi, 112 kapı listesi sabit):** 112 kapı → Windows FPC 3.2.4 i386 `111 PASS / 1 SKIP / 0 FAIL` (`build/s9/gates_full30.log`), Windows FPC 3.2.2 i386 `111 PASS / 1 SKIP / 0 FAIL` (`build/s9/gates_win322d.log`), Win64 FPC 3.2.2 `x86_64-win64` `111 PASS / 1 SKIP / 0 FAIL` (`build/s9/gates_win64d.log`), WSL FPC 3.2.2 `linux-x86_64` `108 PASS / 4 SKIP / 0 FAIL` (`build/s9/gates_wsl6.log`); 4341 PASS / 0 FAIL / 11 SKIP alt kontrol; tek SKIP nedeni `pg_client_matrix` (gerçek PostgreSQL istemcisi yok); WSL SKIP'leri `pg_client_matrix`, `interop_external` (pyarrow yok), `fixtures_openssl`, `selftest_openssl` (OpenSSL DLL yolu verilmedi). Makine okunur: `docs/finalization/gate_summary.csv` (112 satır) + `notrun_register.csv` (9 satır).
> **10M odaklı 64-bit test seti (`087fe5e`, `tests/bench_10m/bench_10m.lpr`):** Win64 FPC 3.2.2 `ppcx64` `x86_64-win64`, `B10M_10000000_r4` (C: çalışma dizini, `DurableOnFlush=0`, varsayılan 64 MB WAL): 310 s, **13 PASS / 0 FAIL**, RC=0; 10M toplu INSERT 67,68 s, ikincil indeks 30,00 s, bileşik indeks 32,27 s, nokta p50 58 µs, range p50 47,5 ms (1 uç tarama 8,755 s), COUNT(*) 3,35 s, GROUP BY 4,55 s, aggregate JOIN 25,37 s, UPDATE 1.000 satır 7,95 s, DELETE 100 satır 12,51 s, yedek 515.141.632 bayt/3,09 s, restore 7,60 s, recovery_open 7,82 s; RSS 4.812.259.328, tepe 6.469.918.720. `B10M_10000000_r1` (D: disk doldu, WAL yazma hatası) ve `r2` (RC=127 path) kanıtı korunur; `r3` sıralanmamış yüzdelik nedeniyle `r4` ile değiştirildi (tarihsel). **10M tam 42 fazlı SQLite karşılaştırmalı benchmark NOT-RUN.**
> **Aggregate JOIN 2M tavanı düzeltmesi (`87dd77d`):** `VDbExecutor.pas` `TryJoinAgg`/`EmitMatch` 2M eşleşme tavanı yalnız non-aggregate yolda kalır (aggregate satır materyalize etmez); sayaçlar Int64. Kırmızı `build/s9/lim_red_join` 28 PASS/3 FAIL (`L9a/L9c/L9e` `ecLimit JOIN sonucu cok buyuk`), yeşil `build/s9/lim_green` 31 PASS/0 FAIL (`L9a/L9c=2000100`, `L9b/L9d=ecLimit`, `L9e=0`).
> **Win64 büyük veri (`87dd77d` + `bench_scale` `VDB_BENCH_WAL_MAX_BYTES`):** FPC 3.2.2 `ppcx64` `x86_64-win64`; `B64_2000000_wal1g_r2` (63 s) ve `B64_5000000_wal1g_r2` (170 s), profil B (`DurableOnFlush=0` ↔ SQLite `synchronous=NORMAL`), `VDB_BENCH_WAL_MAX_BYTES=1 GiB` açıkça ayarlı: 42 faz, 11 PASS/0 FAIL, 13/13 doğruluk kontrolü iki motorda eşit, S7 4.999.500, S8 50/0, S8b doğru, S9 toplam=81.400 yanlış=0. 5M: RSS 2.514.391.040, tepe 4.245.078.016. Varsayılan 64 MB WAL tavanı tek büyük UPDATE'te yetmedi (`B64_2000000_r1`/`B64_5000000_r1` 14 fazda `WAL boyu siniri asildi` NOT-RUN kanıtı korunur).
> **32/64-bit denetimi tur 2 (`0b7aed3`):** Önceki kanıt korunur (WAL tampon sert tavanı, `InstallPage` `VDB_MAX_PAGES`, `NextLSN` sarma, `VDbIdxFile` 2 GB, `VDbUndo` Int64, Arrow/Events/Replication/ChangeLog sınırları; WSL Valgrind 11 hedef `build/s9/valgrind4/` 0 hata, 0 definitely lost).
> **SKILL23 turları ek kanıtlar:** 15 dk soak `build/s9/soak900g` (HEAD `3834f5a`) 12 PASS/0 FAIL; 1 saat soak `build/s9/soak3600a` (HEAD `471bc06`) 12 PASS/0 FAIL; WSL Valgrind Memcheck 11 hedef `build/s9/valgrind4/` 0 hata, 0 definitely lost; heaptrc 12 hedef (`build/s9/heaptrc/`); benchmark/SQLite A/B `bench_new`, `bench_extra_out`, `bench_workloads` (HEAD `471bc06`); 6h/24h soak, 10M tam benchmark, gerçek PostgreSQL, ARM/macOS/BSD, 32-bit Linux/big-endian NOT-RUN (`notrun_register.csv`).
> **STALE:** Bu belgenin aşağıdaki eski tarihli/SHA'lı bölümleri tarihsel kayıttır; güncel durum bu blokta ve sona eklenen SKILL23 bölümlerindendir.

# VDB V3 - Freelist Bozulmasinin Kok Nedeni ve Duzeltmesi

Tarih: 2026-11-27
Kapsam: SKILL9 / coklu yazar freelist bozulmasi (cift sayfa tahsisi)
Platform: Windows (i386-win32, fpc 3.2.4)

## 1. Belirti

Iki bagimsiz backend ayni veritabani dosyasina sirayla yazdiginda
(freelist_repro, thr modu) su gozlendi:

- Ayni sayfa numarasi iki kez tahsis ediliyordu. Olcum: sayfa 26,
  `ALLOCBAD p=26 live=2`, tek bir kosuda 16 kez.
- Bozulma ancak sayfa numarasi yeniden kullanildiginda (heap buyumesi +
  checkpoint) ortaya cikiyordu; tek yazarli kosularda gorunmuyordu.

## 2. Kok neden

`VDbPageStore.pas` / `TVdbPageStore.LoadMeta`: disk meta sayfasi
KOSULSUZ benimseniyordu. Baslik (header) yalnizca `Flush`/`SaveMeta`
sirasinda yazildigi icin, WAL ile commit eden bir oturumun bellekteki
`FPageCount` degeri ilerlemis olsa da disk basligi geride kaliyordu.
Her tazeleme (`StoreRefreshed` -> `LoadMeta`) bu eski `FPageCount`
degerini benimsiyor, `ExtendFile` ayni sayfa numarasini ikinci kez
dagitiyordu.

Ikinci (bagli) sorun: serbest sayfa indeksi (free index) hangi meta
"salt okuma anina" (era) ait oldugunu bilmiyordu; meta tazelendiginde
indeks bayat kaliyor, `FreePage`/`AllocPage` yanlis uyeligi kullanarak
zinciri bozabiliyordu.

## 3. Duzeltme

Dosya: `VDbPageStore.pas`

- `LoadMeta`: disk meta ancak `diskLsn >= FLSN` ise BIR BUTUN olarak
  benimsenir (FPageCount + FFreeTrunk + FFreeCount + FLSN +
  `FreeIndexInvalidate`). Kosul saglanmazsa HICBIR alan benimsenmez;
  kismi benimseme yasaktir (kismi benimseme tam olarak bozulmanin
  kaynagiydi).
- `SaveMeta`: yazma tek kosula baglandi: `diskLsn > FLSN`. Boylece
  bellekteki daha ileri durum asla geri yazilmaz.
- Serbest indeks era denetimi: `FFreeEra` / `FFreeIndexEra`,
  `FreeIndexInvalidate`, `FreeIndexValid`, `FreeIndexEnsure` era
  karsilastirmasi yapar. `AllocPage` ve `FreePage` her kullanimdan once
  `FreeIndexEnsure` + `FreeIndexValid` cagirir; meta dallarina giren
  `InstallPage` indeksi gecersiz kilar.

## 4. Dogrulama

Arac: `tests/freelist_repro/freelist_repro.lpr` (saf native, iki backend
ayni dosya).

Duzeltme oncesi (kayit: `build/s9/`): `ALLOCBAD p=26 live=2` x16,
canli_hucre > 0, CIFT_KAYIT > 0.

Duzeltme sonrasi seri kosular:

```
seq: fark=0 canli_hucre=0 CIFT_KAYIT=0
     VERIFY_RAPOR sayfa=37 serbest=0 heap=36 tasma=0 trunk=0
     anahtar=4001 lsn=10002
thr: canli_hucre=0 CIFT_KAYIT=0 'tablo yok' hatasi=0
```

Ek olarak `tests/freelist_multiwriter` (bkz. MULTI_WRITER_REGRESSION.md)
her turda V1 tam VERIFY, V2 freelist zinciri ve V3 FreeCount kapilarini
kosar; 28/28 kosu temiz.

## 5. Kalan risk

- Duzeltme "disk meta ancak daha yeni LSN ile benimsenir" kuralina
  dayanir. LSN kaynagi WAL'dir; WAL dosyasinin elle silinmesi/bozulmasi
  ayri bir ariza sinifidir ve bu raporun kapsaminda incelenmemistir.
- Era denetimi tek bir surecin bellegi icindedir; surecler arasi
  tutarlilik LSN karsilastirmasi ile saglanir.
