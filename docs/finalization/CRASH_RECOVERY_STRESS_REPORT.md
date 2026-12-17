> **Reviewed HEAD:** `9b731aab852ae2dac3e314cbe1ff91d4e448e9aa` (2026-12-17)
> **Güncel tam süit (SKILL23 turu, HEAD `9b731aa`):** 112 kapı → Windows FPC 3.2.4 i386 `111 PASS / 1 SKIP / 0 FAIL` (`build/s9/gates_full28.log`), Windows FPC 3.2.2 i386 `111 PASS / 1 SKIP / 0 FAIL` (`build/s9/gates_win322b.log`), Win64 FPC 3.2.2 `x86_64-win64` `111 PASS / 1 SKIP / 0 FAIL` (`build/s9/gates_win64b.log`), WSL FPC 3.2.2 `linux-x86_64` `108 PASS / 4 SKIP / 0 FAIL` (`build/s9/gates_wsl4.log`); 4318 PASS / 0 FAIL / 11 SKIP alt kontrol; tek SKIP nedeni `pg_client_matrix` (gerçek PostgreSQL istemcisi yok); WSL SKIP'leri `pg_client_matrix`, `interop_external` (pyarrow yok), `fixtures_openssl`, `selftest_openssl` (OpenSSL DLL yolu verilmedi). Makine okunur: `docs/finalization/gate_summary.csv` (112 satır) + `notrun_register.csv` (9 satır).
> **SKILL23 turu ek kanıtlar:** 15 dk soak `build/s9/soak900g` (HEAD `3834f5a`) 12 PASS/0 FAIL; 1 saat soak `build/s9/soak3600a` (HEAD `471bc06`, sonrasında yalnız `VDbPageEngine.Close` `closeOk := False` düzeltmesi `9b731aa`) 12 PASS/0 FAIL; WSL Valgrind Memcheck 11 hedef rc=0, 0 hata, 0 definitely lost (`9b731aa` düzeltmesi sonrası; `build/s9/valgrind2/`); heaptrc 12 hedef (`build/s9/heaptrc/`); benchmark/SQLite A/B `bench_new`, `bench_extra_out`, `bench_workloads` (HEAD `471bc06`); 6h/24h soak, 2M/5M/10M büyük veri, gerçek PostgreSQL, ARM/macOS/BSD, 32-bit Linux/big-endian NOT-RUN (`notrun_register.csv`).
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
