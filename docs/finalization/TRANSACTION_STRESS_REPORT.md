> **Reviewed HEAD:** `87dd77d3fc5dd7821bf16f6d2df0b77510d35cf9` (2026-12-18)
> **Güncel tam süit (tur 3, HEAD `87dd77d`):** 112 kapı → Windows FPC 3.2.4 i386 `111 PASS / 1 SKIP / 0 FAIL` (`build/s9/gates_full30.log`), Windows FPC 3.2.2 i386 `111 PASS / 1 SKIP / 0 FAIL` (`build/s9/gates_win322d.log`), Win64 FPC 3.2.2 `x86_64-win64` `111 PASS / 1 SKIP / 0 FAIL` (`build/s9/gates_win64d.log`), WSL FPC 3.2.2 `linux-x86_64` `108 PASS / 4 SKIP / 0 FAIL` (`build/s9/gates_wsl6.log`); 4341 PASS / 0 FAIL / 11 SKIP alt kontrol; tek SKIP nedeni `pg_client_matrix` (gerçek PostgreSQL istemcisi yok); WSL SKIP'leri `pg_client_matrix`, `interop_external` (pyarrow yok), `fixtures_openssl`, `selftest_openssl` (OpenSSL DLL yolu verilmedi). Makine okunur: `docs/finalization/gate_summary.csv` (112 satır) + `notrun_register.csv` (9 satır).
> **Aggregate JOIN 2M tavanı düzeltmesi (`87dd77d`):** `VDbExecutor.pas` `TryJoinAgg`/`EmitMatch` 2M eşleşme tavanı yalnız non-aggregate yolda kalır (aggregate satır materyalize etmez); sayaçlar Int64. Kırmızı `build/s9/lim_red_join` 28 PASS/3 FAIL (`L9a/L9c/L9e` `ecLimit JOIN sonucu cok buyuk`), yeşil `build/s9/lim_green` 31 PASS/0 FAIL (`L9a/L9c=2000100`, `L9b/L9d=ecLimit`, `L9e=0`).
> **Win64 büyük veri (`87dd77d` + `bench_scale` `VDB_BENCH_WAL_MAX_BYTES`):** FPC 3.2.2 `ppcx64` `x86_64-win64`; `B64_2000000_wal1g_r2` (63 s) ve `B64_5000000_wal1g_r2` (170 s), profil B (`DurableOnFlush=0` ↔ SQLite `synchronous=NORMAL`), `VDB_BENCH_WAL_MAX_BYTES=1 GiB` açıkça ayarlı: 42 faz, 11 PASS/0 FAIL, 13/13 doğruluk kontrolü iki motorda eşit, S7 4.999.500, S8 50/0, S8b doğru, S9 toplam=81.400 yanlış=0. 5M: RSS 2.514.391.040, tepe 4.245.078.016. Varsayılan 64 MB WAL tavanı tek büyük UPDATE'te yetmedi (`B64_2000000_r1`/`B64_5000000_r1` 14 fazda `WAL boyu siniri asildi` NOT-RUN kanıtı korunur). 10M NOT-RUN.
> **32/64-bit denetimi tur 2 (`0b7aed3`):** Önceki kanıt korunur (WAL tampon sert tavanı, `InstallPage` `VDB_MAX_PAGES`, `NextLSN` sarma, `VDbIdxFile` 2 GB, `VDbUndo` Int64, Arrow/Events/Replication/ChangeLog sınırları; WSL Valgrind 11 hedef `build/s9/valgrind3/` 0 hata).
> **SKILL23 turları ek kanıtlar:** 15 dk soak `build/s9/soak900g` (HEAD `3834f5a`) 12 PASS/0 FAIL; 1 saat soak `build/s9/soak3600a` (HEAD `471bc06`) 12 PASS/0 FAIL; WSL Valgrind Memcheck 11 hedef `9b731aa`'da 0 hata, 0 definitely lost (`build/s9/valgrind2/`); heaptrc 12 hedef (`build/s9/heaptrc/`); benchmark/SQLite A/B `bench_new`, `bench_extra_out`, `bench_workloads` (HEAD `471bc06`); 6h/24h soak, 10M büyük veri (1M/2M/5M Win64 PASS), gerçek PostgreSQL, ARM/macOS/BSD, 32-bit Linux/big-endian NOT-RUN (`notrun_register.csv`).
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
