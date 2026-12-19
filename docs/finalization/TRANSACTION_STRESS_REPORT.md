> **Reviewed HEAD:** `7feddd3c20d50e48cdeae86e166039721572ab24` (2026-12-19)
> **Güncel tam süit (HEAD `7feddd3`; 112 kapı listesi sabit):** Windows FPC 3.2.4 i386 `111 PASS / 1 SKIP / 0 FAIL` (`build/s9/gates_full32.log`, 4341 PASS / 0 FAIL / 11 SKIP alt kontrol), WSL FPC 3.2.2 `linux-x86_64` `108 PASS / 4 SKIP / 0 FAIL` (`build/s9/gates_wsl11.log`, 4267 PASS / 0 FAIL / 9 SKIP alt kontrol); Windows tek SKIP `pg_client_matrix` (gerçek PostgreSQL istemcisi yok); WSL SKIP'leri `pg_client_matrix`, `interop_external` (pyarrow yok), `fixtures_openssl`, `selftest_openssl` (OpenSSL DLL yolu verilmedi) — SKIP'ler PASS sayılmadı. Makine okunur: `docs/finalization/gate_summary.csv` (112 satır, Windows koşusu) + `notrun_register.csv` (9 satır). Önceki Win32 3.2.2 / Win64 3.2.2 / WSL tur 6 / WSL tur 10 sayıları bu HEAD'de yeniden koşulmadı (tarihseldir).
> **Tur A–E yazma performansı (`write_gates`, HEAD `d8d290c`, 1 ısınma + 5 tekrar, `PROFILE_MATCH=yes`, `ERRORS=0`, Windows FPC 3.2.4 i386, Python 3.14.0, SQLite 3.50.4; `build/s9/wg_A_full_d8d/`, `build/s9/wg_B_full_d8d/`):** p50 VDB/SQLite oranı — Profil A (`DurableOnFlush=1` ↔ WAL+FULL): bulk 100K 1,608x PASS, bulk 1M 2,126x PASS, autocommit 10K 1,203x PASS, autocommit 100K 1,156x PASS, point_delete 0,270x PASS, range_delete_500 3,333x **FAIL**, range_delete_10k 10,562x **FAIL**, update_10k 10,113x **FAIL**; Profil B (`DurableOnFlush=0` ↔ WAL+NORMAL): 2,446x PASS, 2,484x PASS, 2,321x PASS, 1,974x PASS, 2,182x PASS, 8,809x **FAIL**, 15,221x **FAIL**, 13,533x **FAIL**. Karar: **`FAIL — WRITE PERFORMANCE STILL BLOCKING`** (3× release eşiği range_delete_500/10k ve update_10k'da aşılıyor). Adalet sınırları: VDB `CheckpointBytes=8 MB` otomatik checkpoint vs SQLite WAL checkpoint zamanlaması birebir aynı değil (`wal_bytes` raporlandı); VDB `TPkOrdCache` prefill sırasında dolar, testte ayrıca `BuildPkIdx` ısıtması yapılmadı; SQLite tarafı Python `sqlite3` yalnız `cur.execute`/commit süresidir. H31 bitişik undo tamponu denendi, ölçülebilir kazanç yok, geri alındı.
> **Son değişiklikler:** H26 (`0899ee1`), H27 (`47e0af8`), H28a/b/c (`f8f734f`, `ce55d82`, `a03445b`), H29 (`1206e1c` PK ordinal cache + PK BETWEEN hızlı DELETE/UPDATE), H30 (`ec370b9` heap `PutWithOld`), `d8d290c` (repl grup dizini fsync'i taşıma partisi sonunda bir kez; WSL `repl_v3` d11 düzeldi: 270 PASS / 0 FAIL / 0 NOTRUN), `4f6e009` (`writer_reservation_liveness` eşzamanlılık ölçümü `GetTickCount64` → QPC/clock_gettime mikrosaniye; Windows suite 111 PASS).

# VDB V3 - Transaction Stress Raporu

Tarih: 2026-11-24
Kapsam: 1000 islem (transaction) dongusu
Platform: Windows (i386-win32, fpc 3.2.4)

## Amac

Uzun sureli karisik islem yuku altinda su ozellikleri dogrulamak:
atomiklik, izolasyon, birincil anahtar (PK) ihlali davranisi, ifade hatasi
sonrasi geri alma, cift/kismi satir olusmamasi ve commit/rollback gecikmesi.

## Yontem

- Arac: `tests/tx_stress/tx_stress.lpr` (saf native).
- 1000 dongu; her dongude karisik islem kalibi kosulur:
  commit, rollback, PK ihlali, ifade hatasi, cakisma denemesi.
- Her 50 dongude tam `VERIFY` calistirilir; sonda dosya kapatilip
  yeniden acilarak kalicilik kontrol edilir (Z1..Z6).
- Sureler `GetTickCount` tabanli olculur (mikrosaniye).

## Sonuclar

Kaynak log: `build/tx1000.log`.

```
SONUC: 34 PASS, 0 FAIL
PASS Z2 satir sayisi korundu - 999/999
PASS Z3 kontrol toplami korundu - 28076/28076
PASS Z4 cift/kismi satir yok - distinct=999 satir=999
PASS Z5 VERIFY temiz - sayfa=10 serbest=0 heap=9 tasma=0 trunk=0 anahtar=1000 lsn=835
PASS Z6 SONUC: tum tx donguleri temiz - 1000 dongu
```

Gecikme olcumleri (mikrosaniye):

```
commit   n=333  p50=1275  p95=1855  max=3434  ort_ilk50=1102  ort_son500=1194
rollback n=501  p50=187   p95=275   max=402   ort_ilk50=198   ort_son500=194
```

Hata yollari:

```
pk_ihlali_tetik=167  ifade_hatasi_tetik=167
cakisma_kabul=0      cakisma_red=166     izolasyon_ihlali=0
```

Yani 167 PK ihlali denemesi tetiklendi ve test bunlarin reddedildigini
dogruladi (34 PASS / 0 FAIL); 167 ifade hatasi temiz geri alindi,
166 cakisma reddedildi ve hicbir cakisma kabul edilmedi (kayip guncelleme
yok).

## Notlar (durust sinirlar)

- Olcumler tek makine, tek disk, soguk olmayan onbellek kosullarindadir;
  baska donanimda farkli cikar. Karsilastirmali bir benchmark degildir.
- `commit` gecikmesi `DurableOnFlush` varsayilan ayariyla olculmustur;
  fsync maliyeti disk ve isletim sistemi ayarlarina baglidir.
- Es zamanli coklu surec yuku bu raporda ayrica olculmemistir
  (bkz. `multi_writer` kapisi ayri kosar).

## Tekrar uretme

```
build\btx.cmd
build\ttx\tx_stress.exe 1000
```
