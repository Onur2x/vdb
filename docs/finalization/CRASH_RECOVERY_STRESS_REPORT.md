> **Reviewed HEAD:** `0b7aed3ff10b125e32a83d2d156274c5684de707` (2026-12-17)
> **Güncel tam süit (32/64-bit denetimi tur 2, HEAD `0b7aed3`):** 112 kapı → Windows FPC 3.2.4 i386 `111 PASS / 1 SKIP / 0 FAIL` (`build/s9/gates_full29.log`), Windows FPC 3.2.2 i386 `111 PASS / 1 SKIP / 0 FAIL` (`build/s9/gates_win322c.log`), Win64 FPC 3.2.2 `x86_64-win64` `111 PASS / 1 SKIP / 0 FAIL` (`build/s9/gates_win64c.log`), WSL FPC 3.2.2 `linux-x86_64` `108 PASS / 4 SKIP / 0 FAIL` (`build/s9/gates_wsl5.log`); 4335 PASS / 0 FAIL / 11 SKIP alt kontrol; tek SKIP nedeni `pg_client_matrix` (gerçek PostgreSQL istemcisi yok); WSL SKIP'leri `pg_client_matrix`, `interop_external` (pyarrow yok), `fixtures_openssl`, `selftest_openssl` (OpenSSL DLL yolu verilmedi). Makine okunur: `docs/finalization/gate_summary.csv` (112 satır) + `notrun_register.csv` (9 satır).
> **32/64-bit denetimi tur 2 (`0b7aed3`):** 7 latent taşma şüphesi kırmızı/yeşil test ile kapatıldı: `VDbPageWal` WAL commit tampon sert tavanı (`VDB_WAL_BUF_MAX` 256 MB, Int64 ofset) — kırmızı `build/s9/wl_red` 20 PASS/5 FAIL, yeşil `wl_green` 25 PASS/0 FAIL; `VDbPageStore.InstallPage` `VDB_MAX_PAGES` tavanı — kırmızı `ipc_red` (C2/C3 FAIL), yeşil `ipc_green` 11 PASS/0 FAIL; `VDbPageStore.NextLSN` LSN sarma yerine kontrollü `ecLimit`, `VDbIdxFile` 2 GB sınırı, `VDbUndo` Int64 offset, `VDbArrow/VDbEvents/VDbReplication/VDbChangeLog` 2 GB / 256 MB kontrolleri — kırmızı `lim_red` 21 PASS/4 FAIL, yeşil `lim_green` 25 PASS/0 FAIL. WSL Valgrind Memcheck 11 hedef yeni HEAD'de rc=0, 0 hata, 0 definitely lost (`build/s9/valgrind3/`).
> **SKILL23 turları ek kanıtlar:** 15 dk soak `build/s9/soak900g` (HEAD `3834f5a`) 12 PASS/0 FAIL; 1 saat soak `build/s9/soak3600a` (HEAD `471bc06`, sonrasında yalnız `VDbPageEngine.Close` `closeOk := False` düzeltmesi `9b731aa`) 12 PASS/0 FAIL; WSL Valgrind Memcheck 11 hedef `9b731aa`'da 0 hata, 0 definitely lost (`build/s9/valgrind2/`); heaptrc 12 hedef (`build/s9/heaptrc/`); benchmark/SQLite A/B `bench_new`, `bench_extra_out`, `bench_workloads` (HEAD `471bc06`); 6h/24h soak, 2M/5M/10M büyük veri, gerçek PostgreSQL, ARM/macOS/BSD, 32-bit Linux/big-endian NOT-RUN (`notrun_register.csv`).
> **STALE:** Bu belgenin aşağıdaki eski tarihli/SHA'lı bölümleri tarihsel kayıttır; güncel durum bu blokta ve sona eklenen SKILL23 bölümlerindedir.

# VDB V3 - Crash Recovery Stress Raporu

Tarih: 2026-11-24
Kapsam: 100 zorla sonlandirma (crash) dongusu
Platform: Windows (i386-win32, fpc 3.2.4)

## Amac

Her dongude bir yazar surec, bilincli bir asama noktasinda (crash point)
surec sonlandirilir; ardindan dosya yeniden acilir, WAL kurtarmasi calisir
ve sonuc dogrulanir. Amac, "commit edildi" diye donen hicbir yazinin
kurtarma sonrasinda kaybolmadigini gostermektir.

## Yontem

- Arac: `tests/crash_stress/crash_stress.lpr` (saf native, harici DLL yok).
- API: basit KV yolu (`BeginBatch` / `Put` / `CommitBatch` / `Count` / `Verify`).
  SQL katmani bu testte kullanilmaz; amac depolama katmanidir.
- Dongu basina 30 anahtar yazilir; her dongude crash asamasi degisir:
  - `uncommitted`  (60 dongu): commit edilmeden once sonlandir.
  - `postcommit`   (20 dongu): commit dondukten hemen sonra sonlandir.
  - `checkpoint`   (20 dongu): checkpoint sirasinda sonlandir.
- Surec cikis kodu 9 ile oldurulur (kontrollu sonlandirma).
- Her donguden sonra: dosya acilir, `Count` ve `Verify` calistirilir,
  yazilabilirlik (yeniden yazma) denenir.

## Sonuclar

Kaynak log: `build/c100.log`.

```
SONUC: 101 PASS, 0 FAIL
CS SONUC: tum donguler temiz - 100 dongu
```

Her dongunun satiri ayni bicimdedir:

```
PASS C100 uncommitted - rc=9 count=30 beklenen=30 verify=yes yazilabilir=yes
```

Yani 100 dongunun tamaminda:

- kurtarma sonrasi anahtar sayisi beklenen degerle ayni (30/30),
- `Verify` temiz (sayfa/freelist/anahtar tutarli),
- dosya yeniden yazilabilir durumda (kalici kilit sizintisi yok).

## Sinirlar (durust not)

- Bu test surec-sonlandirma senaryosunu kapsar; isletim sistemi cokmesi,
  guc kesintisi ve disk denetim hatasi (bit rot) kapsam DISIDIR.
  Bunlar icin `build/c100.log` bir kanit degildir.
- 100 dongu, 30 anahtar/dongu olcegindedir. Cok daha buyuk veri hacminde
  kurtarma suresi olculmemistir.
- Test Windows uzerinde kosulmustur; Linux kosumu bu rapor icin
  tekrarlanmamistir.

## Tekrar uretme

```
build\bcrash.cmd
build\tcrash\crash_stress.exe 100
```
