> **Reviewed HEAD:** `239e471e2e75e6b96c55e2f7e01e7ded1a3a790f` (2026-12-20)
> **Güncel tam süit (HEAD `239e471`; 112 kapı listesi sabit):** Windows FPC 3.2.4 i386 `111 PASS / 1 SKIP / 0 FAIL` (`build/s9/gates_full32.log`, 4341 PASS / 0 FAIL / 11 SKIP alt kontrol), WSL FPC 3.2.2 `linux-x86_64` `108 PASS / 4 SKIP / 0 FAIL` (`build/s9/gates_wsl13.log`, taze çalışma dizini); Windows tek SKIP `pg_client_matrix` (gerçek PostgreSQL istemcisi yok); WSL SKIP'leri `pg_client_matrix`, `interop_external` (pyarrow yok), `fixtures_openssl`, `selftest_openssl` (OpenSSL DLL yolu verilmedi) — SKIP'ler PASS sayılmadı. Ara WSL logları (`gates_wsl11.log` eski artık dizin; `gates_wsl12.log` `repl_v3 d11` kilit zaman aşımı, aynı ikili 5 taze dizinde 270 PASS / 0 FAIL) silinmedi, tarihsel kayıttır. Makine okunur: `docs/finalization/gate_summary.csv` (112 satır, Windows koşusu) + `notrun_register.csv` (9 satır). Önceki Win32 3.2.2 / Win64 3.2.2 / WSL tur 6 / tur 10 / `7feddd3` sayıları bu HEAD'de yeniden koşulmadı (tarihseldir).
> **SKILL25 range DELETE/UPDATE (`write_gates`, 1 ısınma + 30 tekrar, `PROFILE_MATCH=yes`, `ERRORS=0`, Windows FPC 3.2.4 i386, Python 3.14.0, SQLite 3.50.4; ölçüm HEAD `da4f3e3`, sonrasında `239e471` yalnız `wal_limit` güvenlik düzeltmesi — ölçümler yeniden koşulmadı):** p50 VDB/SQLite oranı — Profil A (`DurableOnFlush=1` ↔ WAL+FULL): bulk 100K 2,467x, bulk 1M 2,889x, autocommit 10K 1,043x, autocommit 100K 1,081x, point_delete 1,077x, range_delete_500 1,489x, range_delete_10k 2,417x, range_delete_100k 2,566x, update_10k 2,259x, update_100k 2,558x (10/10 ≤3x PASS); Profil B (`DurableOnFlush=0` ↔ WAL+NORMAL): 2,417x, 2,856x, 2,790x, 2,378x, 2,248x, 2,963x, 2,892x, 2,549x, 2,544x, 2,653x (10/10 ≤3x PASS). Nihai ≤1,25x hedefi FAIL (0/10, oranlar ~1,49x–2,96x); Profil A p95/p99 `range_delete_10k` 4,158x/3,400x ve `update_100k` 3,545x/3,689x >3x. Karar: **`FAIL — WRITE PERFORMANCE STILL BLOCKING`** (ilk zorunlu ≤3x p50 kapısı ayrıca PASS). Çıktılar `build/s9/skill25_base_A/`, `skill25_base_B/` (baseline `bd09b6a`), `skill25_final_A/`, `skill25_final_B/`; ayrıntı `docs/finalization/SKILL25_RANGE_DML_REPORT.md`. Doğruluk: `tests/skill25_dml` 78 PASS / 0 FAIL (`build/s9/s25dml_run.log`, HEAD `da4f3e3`), WSL 14 zorunlu regresyon 14/14 PASS (`build/s9/s25_regs1.log`); `wal_limit` 25 PASS / 0 FAIL (`239e471`). Adalet sınırları: VDB `CheckpointBytes=8 MB` otomatik checkpoint vs SQLite WAL checkpoint zamanlaması birebir aynı değil; VDB WAL byte süreç içi sayaçla ölçülmedi (NOT-RUN), `wal_bytes` commit sonrası 0 raporlanır; `TPkOrdCache` prefill'de dolar; SQLite tarafı Python `sqlite3` `cur.execute`/commit süresidir. H31 geri alındı.
> **Son değişiklikler:** `0fb4bd3` (flat batch write-set), `bd09b6a` (page-local UPDATE doğruluk, CRC seal `InstallPage`, 100K gates), `da4f3e3` (`FreeEmptyPages` FindFrame yeniden okuma + `BatchDeleteWithOld` tek geçiş tombstone), `239e471` (`AddPending` LSN yükseltmesinde `PageSeal`; `wal_limit` kurtarma sonrası CRC hatası düzeldi). `docs/finalization/SKILL25_RANGE_DML_REPORT.md` bu HEAD'de eklenen SKILL25 teslim raporudur.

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
