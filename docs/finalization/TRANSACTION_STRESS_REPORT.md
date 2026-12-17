> **Reviewed HEAD:** `0b7aed3ff10b125e32a83d2d156274c5684de707` (2026-12-17)
> **Güncel tam süit (32/64-bit denetimi tur 2, HEAD `0b7aed3`):** 112 kapı → Windows FPC 3.2.4 i386 `111 PASS / 1 SKIP / 0 FAIL` (`build/s9/gates_full29.log`), Windows FPC 3.2.2 i386 `111 PASS / 1 SKIP / 0 FAIL` (`build/s9/gates_win322c.log`), Win64 FPC 3.2.2 `x86_64-win64` `111 PASS / 1 SKIP / 0 FAIL` (`build/s9/gates_win64c.log`), WSL FPC 3.2.2 `linux-x86_64` `108 PASS / 4 SKIP / 0 FAIL` (`build/s9/gates_wsl5.log`); 4335 PASS / 0 FAIL / 11 SKIP alt kontrol; tek SKIP nedeni `pg_client_matrix` (gerçek PostgreSQL istemcisi yok); WSL SKIP'leri `pg_client_matrix`, `interop_external` (pyarrow yok), `fixtures_openssl`, `selftest_openssl` (OpenSSL DLL yolu verilmedi). Makine okunur: `docs/finalization/gate_summary.csv` (112 satır) + `notrun_register.csv` (9 satır).
> **32/64-bit denetimi tur 2 (`0b7aed3`):** 7 latent taşma şüphesi kırmızı/yeşil test ile kapatıldı: `VDbPageWal` WAL commit tampon sert tavanı (`VDB_WAL_BUF_MAX` 256 MB, Int64 ofset) — kırmızı `build/s9/wl_red` 20 PASS/5 FAIL, yeşil `wl_green` 25 PASS/0 FAIL; `VDbPageStore.InstallPage` `VDB_MAX_PAGES` tavanı — kırmızı `ipc_red` (C2/C3 FAIL), yeşil `ipc_green` 11 PASS/0 FAIL; `VDbPageStore.NextLSN` LSN sarma yerine kontrollü `ecLimit`, `VDbIdxFile` 2 GB sınırı, `VDbUndo` Int64 offset, `VDbArrow/VDbEvents/VDbReplication/VDbChangeLog` 2 GB / 256 MB kontrolleri — kırmızı `lim_red` 21 PASS/4 FAIL, yeşil `lim_green` 25 PASS/0 FAIL. WSL Valgrind Memcheck 11 hedef yeni HEAD'de rc=0, 0 hata, 0 definitely lost (`build/s9/valgrind3/`).
> **SKILL23 turları ek kanıtlar:** 15 dk soak `build/s9/soak900g` (HEAD `3834f5a`) 12 PASS/0 FAIL; 1 saat soak `build/s9/soak3600a` (HEAD `471bc06`, sonrasında yalnız `VDbPageEngine.Close` `closeOk := False` düzeltmesi `9b731aa`) 12 PASS/0 FAIL; WSL Valgrind Memcheck 11 hedef `9b731aa`'da 0 hata, 0 definitely lost (`build/s9/valgrind2/`); heaptrc 12 hedef (`build/s9/heaptrc/`); benchmark/SQLite A/B `bench_new`, `bench_extra_out`, `bench_workloads` (HEAD `471bc06`); 6h/24h soak, 2M/5M/10M büyük veri, gerçek PostgreSQL, ARM/macOS/BSD, 32-bit Linux/big-endian NOT-RUN (`notrun_register.csv`).
> **STALE:** Bu belgenin aşağıdaki eski tarihli/SHA'lı bölümleri tarihsel kayıttır; güncel durum bu blokta ve sona eklenen SKILL23 bölümlerindedir.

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
