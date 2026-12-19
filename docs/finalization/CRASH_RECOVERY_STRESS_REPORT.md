> **Reviewed HEAD:** `7feddd3c20d50e48cdeae86e166039721572ab24` (2026-12-19)
> **Güncel tam süit (HEAD `7feddd3`; 112 kapı listesi sabit):** Windows FPC 3.2.4 i386 `111 PASS / 1 SKIP / 0 FAIL` (`build/s9/gates_full32.log`, 4341 PASS / 0 FAIL / 11 SKIP alt kontrol), WSL FPC 3.2.2 `linux-x86_64` `108 PASS / 4 SKIP / 0 FAIL` (`build/s9/gates_wsl11.log`, 4267 PASS / 0 FAIL / 9 SKIP alt kontrol); Windows tek SKIP `pg_client_matrix` (gerçek PostgreSQL istemcisi yok); WSL SKIP'leri `pg_client_matrix`, `interop_external` (pyarrow yok), `fixtures_openssl`, `selftest_openssl` (OpenSSL DLL yolu verilmedi) — SKIP'ler PASS sayılmadı. Makine okunur: `docs/finalization/gate_summary.csv` (112 satır, Windows koşusu) + `notrun_register.csv` (9 satır). Önceki Win32 3.2.2 / Win64 3.2.2 / WSL tur 6 / WSL tur 10 sayıları bu HEAD'de yeniden koşulmadı (tarihseldir).
> **Tur A–E yazma performansı (`write_gates`, HEAD `d8d290c`, 1 ısınma + 5 tekrar, `PROFILE_MATCH=yes`, `ERRORS=0`, Windows FPC 3.2.4 i386, Python 3.14.0, SQLite 3.50.4; `build/s9/wg_A_full_d8d/`, `build/s9/wg_B_full_d8d/`):** p50 VDB/SQLite oranı — Profil A (`DurableOnFlush=1` ↔ WAL+FULL): bulk 100K 1,608x PASS, bulk 1M 2,126x PASS, autocommit 10K 1,203x PASS, autocommit 100K 1,156x PASS, point_delete 0,270x PASS, range_delete_500 3,333x **FAIL**, range_delete_10k 10,562x **FAIL**, update_10k 10,113x **FAIL**; Profil B (`DurableOnFlush=0` ↔ WAL+NORMAL): 2,446x PASS, 2,484x PASS, 2,321x PASS, 1,974x PASS, 2,182x PASS, 8,809x **FAIL**, 15,221x **FAIL**, 13,533x **FAIL**. Karar: **`FAIL — WRITE PERFORMANCE STILL BLOCKING`** (3× release eşiği range_delete_500/10k ve update_10k'da aşılıyor). Adalet sınırları: VDB `CheckpointBytes=8 MB` otomatik checkpoint vs SQLite WAL checkpoint zamanlaması birebir aynı değil (`wal_bytes` raporlandı); VDB `TPkOrdCache` prefill sırasında dolar, testte ayrıca `BuildPkIdx` ısıtması yapılmadı; SQLite tarafı Python `sqlite3` yalnız `cur.execute`/commit süresidir. H31 bitişik undo tamponu denendi, ölçülebilir kazanç yok, geri alındı.
> **Son değişiklikler:** H26 (`0899ee1`), H27 (`47e0af8`), H28a/b/c (`f8f734f`, `ce55d82`, `a03445b`), H29 (`1206e1c` PK ordinal cache + PK BETWEEN hızlı DELETE/UPDATE), H30 (`ec370b9` heap `PutWithOld`), `d8d290c` (repl grup dizini fsync'i taşıma partisi sonunda bir kez; WSL `repl_v3` d11 düzeldi: 270 PASS / 0 FAIL / 0 NOTRUN), `4f6e009` (`writer_reservation_liveness` eşzamanlılık ölçümü `GetTickCount64` → QPC/clock_gettime mikrosaniye; Windows suite 111 PASS).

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
