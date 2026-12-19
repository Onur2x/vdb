> **Reviewed HEAD:** `7feddd3c20d50e48cdeae86e166039721572ab24` (2026-12-19)
> **Güncel tam süit (HEAD `7feddd3`; 112 kapı listesi sabit):** Windows FPC 3.2.4 i386 `111 PASS / 1 SKIP / 0 FAIL` (`build/s9/gates_full32.log`, 4341 PASS / 0 FAIL / 11 SKIP alt kontrol), WSL FPC 3.2.2 `linux-x86_64` `108 PASS / 4 SKIP / 0 FAIL` (`build/s9/gates_wsl11.log`, 4267 PASS / 0 FAIL / 9 SKIP alt kontrol); Windows tek SKIP `pg_client_matrix` (gerçek PostgreSQL istemcisi yok); WSL SKIP'leri `pg_client_matrix`, `interop_external` (pyarrow yok), `fixtures_openssl`, `selftest_openssl` (OpenSSL DLL yolu verilmedi) — SKIP'ler PASS sayılmadı. Makine okunur: `docs/finalization/gate_summary.csv` (112 satır, Windows koşusu) + `notrun_register.csv` (9 satır). Önceki Win32 3.2.2 / Win64 3.2.2 / WSL tur 6 / WSL tur 10 sayıları bu HEAD'de yeniden koşulmadı (tarihseldir).
> **Tur A–E yazma performansı (`write_gates`, HEAD `d8d290c`, 1 ısınma + 5 tekrar, `PROFILE_MATCH=yes`, `ERRORS=0`, Windows FPC 3.2.4 i386, Python 3.14.0, SQLite 3.50.4; `build/s9/wg_A_full_d8d/`, `build/s9/wg_B_full_d8d/`):** p50 VDB/SQLite oranı — Profil A (`DurableOnFlush=1` ↔ WAL+FULL): bulk 100K 1,608x PASS, bulk 1M 2,126x PASS, autocommit 10K 1,203x PASS, autocommit 100K 1,156x PASS, point_delete 0,270x PASS, range_delete_500 3,333x **FAIL**, range_delete_10k 10,562x **FAIL**, update_10k 10,113x **FAIL**; Profil B (`DurableOnFlush=0` ↔ WAL+NORMAL): 2,446x PASS, 2,484x PASS, 2,321x PASS, 1,974x PASS, 2,182x PASS, 8,809x **FAIL**, 15,221x **FAIL**, 13,533x **FAIL**. Karar: **`FAIL — WRITE PERFORMANCE STILL BLOCKING`** (3× release eşiği range_delete_500/10k ve update_10k'da aşılıyor). Adalet sınırları: VDB `CheckpointBytes=8 MB` otomatik checkpoint vs SQLite WAL checkpoint zamanlaması birebir aynı değil (`wal_bytes` raporlandı); VDB `TPkOrdCache` prefill sırasında dolar, testte ayrıca `BuildPkIdx` ısıtması yapılmadı; SQLite tarafı Python `sqlite3` yalnız `cur.execute`/commit süresidir. H31 bitişik undo tamponu denendi, ölçülebilir kazanç yok, geri alındı.
> **Son değişiklikler:** H26 (`0899ee1`), H27 (`47e0af8`), H28a/b/c (`f8f734f`, `ce55d82`, `a03445b`), H29 (`1206e1c` PK ordinal cache + PK BETWEEN hızlı DELETE/UPDATE), H30 (`ec370b9` heap `PutWithOld`), `d8d290c` (repl grup dizini fsync'i taşıma partisi sonunda bir kez; WSL `repl_v3` d11 düzeldi: 270 PASS / 0 FAIL / 0 NOTRUN), `4f6e009` (`writer_reservation_liveness` eşzamanlılık ölçümü `GetTickCount64` → QPC/clock_gettime mikrosaniye; Windows suite 111 PASS).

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
