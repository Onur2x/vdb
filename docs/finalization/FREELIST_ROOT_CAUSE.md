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
