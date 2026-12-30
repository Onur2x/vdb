# SKILL31 Çoklu Oturum Güvenilirlik Raporu

## Değişen dosya ve fonksiyonlar

`97bb832` (SKILL31 P0):
- `VDbPageStore.pas`: VFT2 freelist trunk başlığı ve LSN; trunk sayfalarında `StaleOnDisk`, `Flush`, `InstallPage` bayat yazma reddi; trunk/heap LSN karşılaştırması.
- `VDbPageEngine.pas`: trunk LSN üretimi ve commit sırasında trunk kalıcılığı.
- `VDbPageWal.pas`: VFT2 trunk kayıt biçimi.
- `VDbBackendV3.pas` / `VDbTable.pas`: yabancı commit sonrası bellek indeks damgası ve etiket sayaçlarının tazelenmesi; `FlushIdxPending`/`FlushDiskIdxOnCommit` kendi commit'ini terfi ettirmesi; bayat disk tutucunun `Stale` işaretlenmesi; yabancı tazelemede `DataStamp` ilerletilmesi; zone map önbelleğinin eski min/max ile sayfa budamaması.
- `tests/s31_multi_session/s31_multi_session.lpr`: S01–S12 senaryoları.
- VFT2 trunk düzeni için `tests/freelist`, `tests/page_integrity`, `tests/integrity_check`, `tests/incremental_trunk` güncellendi.

## Kök neden

VFT1 freelist trunk sayfalarında LSN taşınmıyordu. A oturumu açıkken B oturumunun yeni bir trunk/heap durumu commit etmesi, ardından A'nın eski trunk kopyasını flush etmesi yeni veriyi gölgeleyebiliyor ve freelist/heap zinciri bozulabiliyordu. Ayrıca yabancı commit sonrası bazı bellek/önbellek damgaları eski kalabiliyordu.

## Düzeltme yaklaşımı

- Trunk sayfaları VFT2 başlığı + LSN ile yazılır; eski VFT1 okunur ve yazılırken VFT2'ye yükseltilir.
- Trunk ve heap arasında bayat yazma LSN ve dosya kimliği/stale kontrolleriyle reddedilir.
- Yabancı tazelemede bellek indeks damgası, etiket sayaçları ve `DataStamp` ilerletilir; zone map eski min/max ile yanlış budama yapamaz.
- Kapanış sırasında `FlushIdxPending`/`FlushDiskIdxOnCommit` kendi commit'ini terfi ettirir, bayat disk tutucusu `Stale` olur.

## Test komutları

Windows (Git Bash üzerinden `build/s31/s2extra_win.bat` içeriği `build/s31/s2extra.sh`):

```bash
build/s31/gates15_win.bat
build/s31/s2extra_win.bat
```

WSL:

```bash
wsl -e bash /mnt/d/veritabani/build/s31/gates15_wsl.bat
wsl -e bash /mnt/d/veritabani/build/s31/s2extra_wsl.bat
```

Yeni §9 testi:

```bash
build/s31/s9/win/gc/s31_group_commit.exe build/s31/s9/work/gc_w8_1000 8 1000
build/s31/s9/wsl/gc/s31_group_commit /mnt/d/veritabani/build/s31/s9/work/wsl_gc 8 1000
```

## Test çıktıları

- `build/s31/s2extra_win.log`: `PASS=7 SKIP=0 FAIL=0`; `s31_multi_session` PASS, `s31_index_lifecycle` 33/0 PASS.
- `build/s31/s2extra_wsl.log`: `PASS=7 SKIP=0 FAIL=0`; `s31_multi_session` PASS, `s31_index_lifecycle` 34/0 PASS.
- `build/s31/gates15_win.log` ve `build/s31/gates15_wsl.log`: `PASS=15 SKIP=0 FAIL=0`.
- `tests/s31_multi_session` kapsamı: S01 A açıkken B INSERT+COMMIT+CLOSE; S02 DELETE; S03 UPDATE; S04 farklı sayfa; S05 aynı sayfa; S06 eski cache; S07/S08 kapanış-commit thread; S09 üç backend sıralaması; S10 süreç zorla sonlandırma + reopen; S11 checkpoint + backend kapanışı thread; S12 1000 tekrarlı hızlı stres. Temel koşu 250/0, 1000 tekrarlı stres PASS (kaynak ve önceki §1 raporu; güncel HEAD'de s2extra PASS).
- Gerçek eşzamanlı bağımsız SQL bağlantılarıyla group commit testi (`s31_group_commit`): Win'de 12 hücreli matris (1/2/4/8/16/32 yazar × 1K/10K tx) tamamı `failed=0`, `dup_false_success=0`, reopen `VerifyEx(vmFull,True)` + count/sum/probe PASS (`build/s31/s9/win/matrix_win.txt`).
- WSL x86_64 ön-fix: W=1/2/4 × 1K/10K hücreleri PASS; **W=8/T=10000 FAIL**: `ok=80000 failed=0 retries=0 dup_rejected=8 dup_false_success=0`, reopen `count=79997/80000`, `sumw=279988/280000`, `sumseq=400014019/400040000`, 3 kayıp satır `(w=1,seq=9165,id=2009165)`, `(w=5,seq=8298,id=6008298)`, `(w=6,seq=8518,id=7008518)`; `VerifyEx(vmFull,True)` PASS verdiği için mantıksal eksikliği yakalamadı (`build/s31/s9/wsl/matrix_wsl_rest.txt`).
- Aynı kök nedenin §7 belirtisi: WSL 1M `bulk_pkonly` tek tx reopen ön-fix 2/3 koşuda `EVDbException: sayfa ...: yanlis sayfa imaji` rc=217; arka plan checkpoint thread'i ile ana thread `FEng.Checkpoint(True)` aynı store rezervasyonunu `FHoldOwner` kontrolü olmadan iç içe sayıp eşzamanlı çalışıyordu; `RunBackgroundCheckpoint` rezervasyon tutarken `FEngCs` bekliyordu.
- Post-fix düzeltmeler: (1) `VDbPageStore.Flush(DoSync, AForceStaleCheck)` ve `DropCacheForFullRefresh` → `Flush(False, True)`; (2) `AcquireWrite`/`AcquireWriteHold` yabancı thread rezervasyonunu bekler, `TryAcquireWriteHold` yabancı sahipte `False` döner; (3) `TVdbGate.TryEnter` + `RunBackgroundCheckpoint` sırası `FEngCs.TryEnter` → `TryAcquireWriteHold` → `AcquireDataWrite` → `Checkpoint`. Post-fix 1M PK-only 3/3 PASS; post-fix WSL W=8/T=10000 **PASS**: `ok=80000/80000`, failed=0, `dup_false_success=0`, reopen `VerifyEx` pages=713 keys=80001 lsn=80002, count=80000/80000, sumw=280000/280000, sumseq=400040000/400040000, 11 PASS/0 FAIL, EXITCODE=0 (`build/s31/s9/wsl/w8_fixed.log`).
- Post-fix kapılar: Win/WSL `gates15` 15/0, `s2extra` 7/0, `gates31` 10/0 PASS (`build/s31/*.log`). WSL matrisinde W=8/T=1000, W=16/32 × 1K/10K hücreleri tamamlanmadı/NOT-RUN; PASS sayılmaz.

## Önce/sonra

- Önce: çoklu oturum kapanışında trunk/freelist üzerine bayat yazma riski; eski VFT1 kabul edilirken yeni commit'lerin ezilebilmesi.
- Sonra: VFT2 LSN ve stale kontrolleri ile bayat yazma reddi; çoklu oturum kapanış/açılış senaryolarında COUNT/SUM/MIN/MAX/PK/ikincil indeks/`VerifyEx`/freelist sonuçları tüm oturumlarda ve reopen sonrası aynı.

## Bilinen sınırlar ve açık sorunlar

- Windows x64 FPC bu ortamda bulunmadığı için Windows x64 testleri NOT-RUN'dır; WSL x86_64 sonuçları Windows i386'dan ayrıdır.
- `s31_multi_session` transient hatalarda sınırlı retry kullanır; retry dışı kalıcı hata testi PASS sayılmaz.
- WSL'de bağımsız bağlantılı yüksek eşzamanlılık testlerinde her bağlantının kendi fsync'i nedeniyle süre uzundur; kalan hücreler tamamlanmadan PASS iddia edilmez.
- §12 çoklu oturum kararı için tüm platformlarda kanıt ve yeni kapı sonuçları birlikte değerlendirilmelidir.


---

# SKILL32 — Çoklu Oturum ve Group Commit Güncellemesi (2026-12-30)

> Yukarıdaki SKILL31 (`c069b0a`/`67df999` öncesi) kayıtları tarihsel olarak korunmuştur.
> Bu bölüm SKILL32 §1 ve §6 ölçümlerini güncel kanıtla ekler.

## §1 12 hücreli group-commit matrisi (bağımsız SQL bağlantıları)

Test: `tests/s31_group_commit` — her yazar kendi backend/TVSql bağlantısı; her hücrede ok/failed/retries/duplicate rejection/false success/COUNT/SUM/SUMSEQ/MIN/MAX/PK probe/secondary-index/reopen/VerifyEx/checkpoint oracle. `VerifyEx` tek başına yeterli sayılmadı.

### Windows i386 — final6 TAMAM (12/12 PASS)

`build\s32\final6\matrix\matrix_win.txt`; her hücre `SONUC: 23 PASS, 0 FAIL`, `EXITCODE=0`, `failed=0`, `dup_false_success=0`.

| W | T | ok | retries | dup_rejected | elapsed_ms | tx/s | Sonuç |
|---:|---:|---:|---:|---:|---:|---:|---|
| 1 | 1000 | 1000 | 0 | 1 | 594 | 1680.7 | PASS |
| 1 | 10000 | 10000 | 0 | 1 | 5750 | 1738.8 | PASS |
| 2 | 1000 | 2000 | 0 | 2 | 1047 | 1908.4 | PASS |
| 2 | 10000 | 20000 | 0 | 2 | 9125 | 2191.5 | PASS |
| 4 | 1000 | 4000 | 0 | 4 | 2203 | 1814.9 | PASS |
| 4 | 10000 | 40000 | 0 | 4 | 19171 | 2086.4 | PASS |
| 8 | 1000 | 8000 | 0 | 8 | 4547 | 1759.0 | PASS |
| 8 | 10000 | 80000 | 0 | 8 | 41906 | 1909.0 | PASS |
| 16 | 1000 | 16000 | 0 | 16 | 9719 | 1646.1 | PASS |
| 16 | 10000 | 160000 | 0 | 16 | 122704 | 1303.9 | PASS |
| 32 | 1000 | 32000 | 0 | 32 | 22453 | 1425.1 | PASS |
| 32 | 10000 | 320000 | 69 | 32 | 529953 | 603.8 | PASS |

### Windows i386'da SKILL32 öncesi düzeltme

- W=32 AV kök nedeni `VdbIntToStrTo` içindeki süreç-global `LastIntVal/LastIntStr` önbelleğiydi → `threadvar` yapıldı.
- `VDbPageWal.Commit`: `Inc(FWrittenBytes, off)` → `FWrittenBytes := startPos + off;`.
- `CheckConstraints` UNIQUE `mapReady`/`hasUniq` ve `ScanRowsPartEx` korumaları; `FMemStamp/IndexStamp` geçici guard kaldırıldı.
- `FMemStamp` kaldırılmasının nedeni: final3 W=2/T=10000 takılması; `FWrittenBytes` düzeltmesinin nedeni: final5 W=32/T=1000'de w=11 `seq=2..32` 31 satır kaybı (kayıp diag koşularında tekrar üretilemedi, orijinal kanıt `build\s32\final5\test_w32_t1000` korunuyor). Final6 Win 12/12 ve WSL W=1/2 hücreleri temiz geçti; WSL kalan hücreler aşağıda.

### WSL x86_64 — kısmi: 7/12 PASS, 1 FAIL, 4 NOT-RUN

`build\s32\gcwsl_final6\matrix\matrix_wsl.txt` (T=10000 dahil edilenler) ve `matrix_wsl_t1000.txt` (T=1000 devam koşusu; binary SHA `0e28c3ab...`):

| W | T | ok | retries | dup_rejected | elapsed_ms | tx/s | Sonuç |
|---:|---:|---:|---:|---:|---:|---:|---|
| 1 | 1000 | 1000 | 0 | 1 | 12262 | 81.5 | PASS (23/0) |
| 1 | 10000 | 10000 | 0 | 1 | 137269 | 72.8 | PASS (23/0) |
| 2 | 1000 | 2000 | 0 | 2 | 16472 | 121.4 | PASS (23/0) |
| 2 | 10000 | 20000 | 0 | 2 | 457930 | 43.7 | PASS (23/0) |
| 4 | 1000 | 4000 | 0 | 4 | 116708 | 34.3 | PASS (23/0) |
| 8 | 1000 | 8000 | 1 | 8 | 609903 | 13.1 | PASS (23/0) |
| 16 | 1000 | 16000 | 0 | 16 | 1889019 | 8.5 | PASS (23/0) |
| 32 | 1000 | — | — | — | — | — | **FAIL** (rc=124, 2400 s zaman aşımı; PASS sayılmaz) |
| 4/8/16/32 × 10000 | — | — | — | — | — | — | **NOT-RUN** (tamamlanmadı) |

- WSL x86_64 performansı çok düşük (W=2/T=10000 43.7 tx/s, W=16/T=1000 8.5 tx/s; her bağlantı kendi fsync'ini yapar, WSL 9p/disk gecikmesi baskın). W=32/T=1000 2400 s içinde tamamlanamadı (rc=124) → FAIL; W=4/8/16/32 × T=10000 NOT-RUN.
- SKILL31 W=8/T=10000 veri kaybı ön-fix kaydı ve post-fix PASS (`build\s31\s9\wsl\w8_fixed.log`) tarihseldir; final6 koduyla W=8/T=10000 bu turda koşulmadı (NOT-RUN). W=8/T=1000 final6 PASS: ok=8000, failed=0, retries=1, dup_false_success=0.

## §6 Çok-yazarlı autocommit (paylaşılan engine, `tests/s30_group_commit`)

- Win i386 (`build\s32\gc_multi_win\results.log`; hepsi rc=0, failed=0, 5 PASS):

| W | tx/yazar | ok | tx/s | p50/p95/p99 commit_us | lock p50/p95/p99_us | fsync/tx | avg_group |
|---:|---:|---:|---:|---|---|---:|---:|
| 1 | 200 | 200 | 2754.3 | 305/378/856 | 0/0/1 | 1.0000 | 1.0 |
| 2 | 200 | 400 | 4594.9 | 382/507/983 | 0/0/1 | 0.9975 | 1.0 |
| 4 | 200 | 800 | 5700.3 | 594/771/1142 | 1/89/155 | 0.5012 | 2.0 |
| 8 | 200 | 1600 | 9984.2 | 596/801/1306 | 100/262/356 | 0.2519 | 4.0 |
| 16 | 100 | 1600 | 17497.0 | 595/907/1146 | 222/427/754 | 0.1325 | 7.5 |
| 32 | 100 | 3200 | 19550.0 | 624/998/2089 | 746/2034/3031 | 0.1087 | 9.2 |

- WSL x86_64 (`build\s32\gc_multi_wsl\results.log`; hepsi rc=0, failed=0, 5 PASS):

| W | tx/yazar | ok | tx/s | p50/p95/p99 commit_us | lock p50/p95/p99_us | fsync/tx | avg_group |
|---:|---:|---:|---:|---|---|---:|---:|
| 1 | 200 | 200 | 998.7 | 437/516/714 | 0/0/1 | 1.0000 | 1.0 |
| 2 | 200 | 400 | 1331.5 | 452/570/20087 | 0/0/138 | 0.9825 | 1.0 |
| 4 | 200 | 800 | 1598.2 | 1093/4399/20089 | 0/185/371 | 0.8075 | 1.2 |
| 8 | 200 | 1600 | 1998.0 | 1067/20070/20294 | 0/199/480 | 0.7769 | 1.3 |
| 16 | 100 | 1600 | 1996.4 | 1306/20330/20538 | 0/399/2024 | 0.5619 | 1.8 |
| 32 | 100 | 3200 | 2457.1 | 20044/20744/20968 | 0/489/3551 | 0.3816 | 2.6 |

- Tek yazar (1 writer): `fsync/tx=1.0`, `avg_group=1.0` (Win ve WSL) → ardışık tek-yazar autocommit tx'leri yapay olarak birleştirilmez; her tx kendi fsync'i ile dayanıklıdır.
- WSL'de `AwaitDurable` follower kuyruğu nedeniyle p95/p99 commit ~20 ms (20 ms'lik bekleme kuantumu); hata/kayıp yok.

## Bilinen sınırlar (SKILL32)

- Windows x64 FPC yok → tüm Windows x64 doğrulaması **NOT-RUN**; WSL x86_64 sonucu Windows x64 sayılmaz.
- WSL final6 matrisinde W=32/T=1000 zaman aşımı (rc=124) → FAIL; W=4/8/16/32 × T=10000 hücreleri NOT-RUN; tamamlanmadan PASS iddia edilmez.
- WSL yüksek eşzamanlılıkta her bağımsız bağlantı kendi fsync'ini yapar; throughput düşüktür (W=2/T=10000 43.7 tx/s).
