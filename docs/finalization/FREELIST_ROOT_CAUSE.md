> **Reviewed HEAD:** `239e471e2e75e6b96c55e2f7e01e7ded1a3a790f` (2026-12-20)
> **Güncel tam süit (HEAD `239e471`; 112 kapı listesi sabit):** Windows FPC 3.2.4 i386 `111 PASS / 1 SKIP / 0 FAIL` (`build/s9/gates_full32.log`, 4341 PASS / 0 FAIL / 11 SKIP alt kontrol), WSL FPC 3.2.2 `linux-x86_64` `108 PASS / 4 SKIP / 0 FAIL` (`build/s9/gates_wsl13.log`, taze çalışma dizini); Windows tek SKIP `pg_client_matrix` (gerçek PostgreSQL istemcisi yok); WSL SKIP'leri `pg_client_matrix`, `interop_external` (pyarrow yok), `fixtures_openssl`, `selftest_openssl` (OpenSSL DLL yolu verilmedi) — SKIP'ler PASS sayılmadı. Ara WSL logları (`gates_wsl11.log` eski artık dizin; `gates_wsl12.log` `repl_v3 d11` kilit zaman aşımı, aynı ikili 5 taze dizinde 270 PASS / 0 FAIL) silinmedi, tarihsel kayıttır. Makine okunur: `docs/finalization/gate_summary.csv` (112 satır, Windows koşusu) + `notrun_register.csv` (9 satır). Önceki Win32 3.2.2 / Win64 3.2.2 / WSL tur 6 / tur 10 / `7feddd3` sayıları bu HEAD'de yeniden koşulmadı (tarihseldir).
> **SKILL25 range DELETE/UPDATE (`write_gates`, 1 ısınma + 30 tekrar, `PROFILE_MATCH=yes`, `ERRORS=0`, Windows FPC 3.2.4 i386, Python 3.14.0, SQLite 3.50.4; ölçüm HEAD `da4f3e3`, sonrasında `239e471` yalnız `wal_limit` güvenlik düzeltmesi — ölçümler yeniden koşulmadı):** p50 VDB/SQLite oranı — Profil A (`DurableOnFlush=1` ↔ WAL+FULL): bulk 100K 2,467x, bulk 1M 2,889x, autocommit 10K 1,043x, autocommit 100K 1,081x, point_delete 1,077x, range_delete_500 1,489x, range_delete_10k 2,417x, range_delete_100k 2,566x, update_10k 2,259x, update_100k 2,558x (10/10 ≤3x PASS); Profil B (`DurableOnFlush=0` ↔ WAL+NORMAL): 2,417x, 2,856x, 2,790x, 2,378x, 2,248x, 2,963x, 2,892x, 2,549x, 2,544x, 2,653x (10/10 ≤3x PASS). Nihai ≤1,25x hedefi FAIL (0/10, oranlar ~1,49x–2,96x); Profil A p95/p99 `range_delete_10k` 4,158x/3,400x ve `update_100k` 3,545x/3,689x >3x. Karar: **`FAIL — WRITE PERFORMANCE STILL BLOCKING`** (ilk zorunlu ≤3x p50 kapısı ayrıca PASS). Çıktılar `build/s9/skill25_base_A/`, `skill25_base_B/` (baseline `bd09b6a`), `skill25_final_A/`, `skill25_final_B/`; ayrıntı `docs/finalization/SKILL25_RANGE_DML_REPORT.md`. Doğruluk: `tests/skill25_dml` 78 PASS / 0 FAIL (`build/s9/s25dml_run.log`, HEAD `da4f3e3`), WSL 14 zorunlu regresyon 14/14 PASS (`build/s9/s25_regs1.log`); `wal_limit` 25 PASS / 0 FAIL (`239e471`). Adalet sınırları: VDB `CheckpointBytes=8 MB` otomatik checkpoint vs SQLite WAL checkpoint zamanlaması birebir aynı değil; VDB WAL byte süreç içi sayaçla ölçülmedi (NOT-RUN), `wal_bytes` commit sonrası 0 raporlanır; `TPkOrdCache` prefill'de dolar; SQLite tarafı Python `sqlite3` `cur.execute`/commit süresidir. H31 geri alındı.
> **Son değişiklikler:** `0fb4bd3` (flat batch write-set), `bd09b6a` (page-local UPDATE doğruluk, CRC seal `InstallPage`, 100K gates), `da4f3e3` (`FreeEmptyPages` FindFrame yeniden okuma + `BatchDeleteWithOld` tek geçiş tombstone), `239e471` (`AddPending` LSN yükseltmesinde `PageSeal`; `wal_limit` kurtarma sonrası CRC hatası düzeldi). `docs/finalization/SKILL25_RANGE_DML_REPORT.md` bu HEAD'de eklenen SKILL25 teslim raporudur.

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
