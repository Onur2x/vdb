> **Reviewed HEAD:** `0b7aed3ff10b125e32a83d2d156274c5684de707` (2026-12-17)
> **Güncel tam süit (32/64-bit denetimi tur 2, HEAD `0b7aed3`):** 112 kapı → Windows FPC 3.2.4 i386 `111 PASS / 1 SKIP / 0 FAIL` (`build/s9/gates_full29.log`), Windows FPC 3.2.2 i386 `111 PASS / 1 SKIP / 0 FAIL` (`build/s9/gates_win322c.log`), Win64 FPC 3.2.2 `x86_64-win64` `111 PASS / 1 SKIP / 0 FAIL` (`build/s9/gates_win64c.log`), WSL FPC 3.2.2 `linux-x86_64` `108 PASS / 4 SKIP / 0 FAIL` (`build/s9/gates_wsl5.log`); 4335 PASS / 0 FAIL / 11 SKIP alt kontrol; tek SKIP nedeni `pg_client_matrix` (gerçek PostgreSQL istemcisi yok); WSL SKIP'leri `pg_client_matrix`, `interop_external` (pyarrow yok), `fixtures_openssl`, `selftest_openssl` (OpenSSL DLL yolu verilmedi). Makine okunur: `docs/finalization/gate_summary.csv` (112 satır) + `notrun_register.csv` (9 satır).
> **32/64-bit denetimi tur 2 (`0b7aed3`):** 7 latent taşma şüphesi kırmızı/yeşil test ile kapatıldı: `VDbPageWal` WAL commit tampon sert tavanı (`VDB_WAL_BUF_MAX` 256 MB, Int64 ofset) — kırmızı `build/s9/wl_red` 20 PASS/5 FAIL, yeşil `wl_green` 25 PASS/0 FAIL; `VDbPageStore.InstallPage` `VDB_MAX_PAGES` tavanı — kırmızı `ipc_red` (C2/C3 FAIL), yeşil `ipc_green` 11 PASS/0 FAIL; `VDbPageStore.NextLSN` LSN sarma yerine kontrollü `ecLimit`, `VDbIdxFile` 2 GB sınırı, `VDbUndo` Int64 offset, `VDbArrow/VDbEvents/VDbReplication/VDbChangeLog` 2 GB / 256 MB kontrolleri — kırmızı `lim_red` 21 PASS/4 FAIL, yeşil `lim_green` 25 PASS/0 FAIL. WSL Valgrind Memcheck 11 hedef yeni HEAD'de rc=0, 0 hata, 0 definitely lost (`build/s9/valgrind3/`).
> **SKILL23 turları ek kanıtlar:** 15 dk soak `build/s9/soak900g` (HEAD `3834f5a`) 12 PASS/0 FAIL; 1 saat soak `build/s9/soak3600a` (HEAD `471bc06`, sonrasında yalnız `VDbPageEngine.Close` `closeOk := False` düzeltmesi `9b731aa`) 12 PASS/0 FAIL; WSL Valgrind Memcheck 11 hedef `9b731aa`'da 0 hata, 0 definitely lost (`build/s9/valgrind2/`); heaptrc 12 hedef (`build/s9/heaptrc/`); benchmark/SQLite A/B `bench_new`, `bench_extra_out`, `bench_workloads` (HEAD `471bc06`); 6h/24h soak, 2M/5M/10M büyük veri, gerçek PostgreSQL, ARM/macOS/BSD, 32-bit Linux/big-endian NOT-RUN (`notrun_register.csv`).
> **STALE:** Bu belgenin aşağıdaki eski tarihli/SHA'lı bölümleri tarihsel kayıttır; güncel durum bu blokta ve sona eklenen SKILL23 bölümlerindedir.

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
