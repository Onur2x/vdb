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

# SKILL33 — Çoklu Oturum / Dayanıklılık Denetimi (2026-12-31)

> Yukarıdaki SKILL31/SKILL32 çoklu oturum kayıtları tarihsel olarak korunmuştur. G aşaması
> yeni eşzamanlılık kapısı koşmadı; bu bölüm SKILL33 A–D kaynak durumunu, benchmark kimliğini
> ve denetim bulgularını ekler.

- A commit'i (`2ba797f`) incremental WAL recover ve concurrency refresh düzeltmesini içerir; B/E (`e59ce2c`) bellek profili/WAL limit doğrulamasını; F (`ae78ecc`) VerifyEx ölü-slot raporlamasını; D (`8779d05`) Unix sayfa okumasında `pread` kullanımını ekler. G üretim kodu değiştirmedi.
- G aşamasında yeni çoklu oturum testi/benchmark'ı çalıştırılmadı; D aşaması kanıtları (özet) `SKILL31_TEST_MATRIX.md` SKILL33 bölümündedir: Win 28/28 kapı, WSL 28/28 kapı, WTL 29/29 Win+WSL, bağımsız oracle 20/20 Win+WSL. Bu sonuçlar G'de yeniden koşulmadı ve H'de yeniden doğrulanacaktır.
- SKILL32'den devralınan açık sınırlar korunur: WSL W=32/T=1000 zaman aşımı (rc=124) FAIL, W=4/8/16/32 × T=10000 NOT-RUN; Windows x64 NOT-RUN. Bu turda hiçbir NOT-RUN/FAIL PASS sayılmadı.
- G denetiminde benchmark metadata'sının dirty durumu kaydetmediği, WSL compiler etiketinin yanlış olduğu ve bazı ham D/C dosyalarının ezildiği tespit edildi (ayrıntı `SKILL31_SOURCE_AUDIT.md` ve `OPEN_ISSUES.md`). Dayanıklılık davranışı hakkında G'de yeni PASS iddiası yoktur.

## SKILL33 benchmark kimliği (G1/G3, 2026-12-31)

| Alan | Değer |
|---|---|
| Repo / branch | `D:\veritabani` / `main` |
| Güncel HEAD | `8779d05703852a43c903b3f72f5381799e1b38e4` (`8779d05` D; zincir `0ed6029` → `2ba797f` A → `ae78ecc` F → `e59ce2c` B/E → `8779d05` D) |
| Benchmark metadata HEAD | D koşuları `e59ce2c`; C koşuları `0ed6029` veya `e59ce2c` |
| Dirty working tree | D koşuları **dirty**: `VDbPageStore.pas` Unix `pread` (commit öncesi) + `VDbExecutor.pas` kullanıcı CRLF değişikliği; Windows'ta `pread` derlenmez, WSL'de derlenir. C koşularında dirty durumu metadata'da yok (kayıtlı değil); C'de üretim kodu değişmedi. |
| Compiler (Windows) | **FPC 3.2.4-rc1 [2025/11/08] i386-win32** (metadata `FPC 3.2.4 i386`) |
| Compiler (WSL) | **FPC 3.2.2+dfsg-9ubuntu1 [2022/04/11] x86_64-linux**; metadata'daki `FPC 3.2.4 x86_64-linux` etiketi yanlıştır (çağıran string); build logu belirleyicidir |
| Compiler flags | `-Mdelphi -Sh -Fu. -FU<çıktı dizini> -o<exe>`; optimizasyon bayrağı yok |
| CPU / RAM | Win: AMD Ryzen 7 7730U, 16 CPU; 16,474,505,216 B RAM. WSL: 16 CPU (metadata `x86_64`); 7,975,665,664 B RAM |
| OS / FS | Win 11 10.0.26300, AMD64, `D:` NTFS; WSL Linux 6.6.87.2-microsoft-standard-WSL2, kök `ext4`, `/mnt/d` `9p` (DrvFs) |
| SQLite / Python | Win SQLite 3.50.4 / Python 3.14.0; WSL SQLite 3.37.2 / Python 3.10.12 (karıştırılmaz) |
| Durability | Profil A: VDB `DurableOnFlush=1`; SQLite `journal_mode=WAL` + `synchronous=FULL`; tüm koşular `PROFILE_MATCH=yes` |
| Dataset / schema | `bench (id INTEGER PRIMARY KEY, val INTEGER)` (pkonly/chunk); `bench (id INTEGER PRIMARY KEY, grp INTEGER, val INTEGER, txt TEXT)` (autocommit/DELETE), `grp=i mod 10`, `val=i`, `txt='row-i'`; indeksli DELETE'te `ix_bench_grp(grp)` + `ix_bench_val(val)`; id=0..N-1 |
| Transaction boyutu | `single_tx`, `autocommit_200`, `autocommit_10000`, `autocommit_100000`, `chunks_1m_1` (tablolarda `tx`) |
| Warmup / tekrar | Tüm hücreler 5 warmup + 30 ölçülen tekrar; `REPS_MIN_OK=yes`; başarılı 30/30, başarısız 0, `ERRORS=0` |
| Benchmark hash | `write_gates.py` SHA256 `365c5a3d202d473f0f2e98ddd59d097031afaee4a2c1e64978a26011f68d0c51`; `write_gates.lpr` SHA256 `44e2799178fd6c21762195ca1f1d89b850439a9b19661a8029813475afa18b14` |
| Sıra | `alternating`; her tekrar taze DB; iki motor aynı koşu düzeninde |

Ayrıntılı G denetimi: `build/s33/G/G_report.md`, ham istatistikler `build/s33/G/bench_audit.json` ve `build/s33/G/bench_audit.txt`.
---

# SKILL33 — H Çoklu Oturum Regresyonu (2026-12-31)

> Önceki SKILL31/SKILL32/SKILL33-G kayıtları tarihsel olarak korunmuştur.

Kod durumu: HEAD `8779d05703852a43c903b3f72f5381799e1b38e4` (`8779d05`); A `2ba797f`, F `ae78ecc`, B/E `e59ce2c`, D `8779d05`. H'de üretim kodu değiştirilmedi; `VDbExecutor.pas` kullanıcı CRLF değişikliği dokunulmadı. Tüm H testleri Win32/i386 ve WSL x86_64'te taze derlenip koşuldu; Windows x64 FPC yok → NOT-RUN. Rapor: `build/s33/H/change_H.md`.

## H taze multi-session kanıtları (Win i386 ve WSL x86_64 ayrı)

- `s31_multi_session`: Win PASS, WSL PASS (taze derleme/koşu).
- `multi_writer`: Win 12 PASS 0 FAIL, WSL 12 PASS 0 FAIL.
- `s31_group_commit`: Win 23 PASS 0 FAIL, WSL 23 PASS 0 FAIL.
- `s30_group_commit`: Win 5 PASS 0 FAIL, WSL 5 PASS 0 FAIL.
- `s33_integrity_oracle` eşzamanlı 4 yazar: INSERT 100 (`cnt=100 sum=5050 seq=35350 v=50600 fnv=F5501C6B`), UPDATE 100 (`cnt=100 sum=5050 seq=35450 v=50700 fnv=AD48E996`), DELETE 40 (kalan 60; `sum=4230 seq=29670 v=42420 fnv=2B879C44`, `olu=40`), VerifyEx + reopen PASS; Win ve WSL aynı sonuç.
- Rollback oracle: `cnt=60 sum=4230 ... fnv=2B879C44`; crash commit/checkpoint + reopen `cnt=61 sum=1930 seq=13510 v=19361 fnv=D1EA83B7`; checkpoint+reopen `cnt=61 sum=4731 seq=33177 v=47431 fnv=C8EAF1F4`.

## Değerlendirme

Multi-session correctness test edilen senaryolarda **PASS**; ancak WSL §1 matrisinin T=10000 uzun hücreleri ve WSL 100K autocommit resmi 30+5 koşusu **NOT-RUN**. Bu nedenle alan kararı **CONDITIONALLY READY**. Group commit matrisi kriteri [ ] kısmi; `s31_group_commit`/`s30_group_commit` PASS olsa da matrisin tamamı koşulmadı.



---

# SKILL33 — H-x64 Windows x64 Çoklu Oturum Regresyonu (2026-12-31)

> Önceki kayıtlar tarihsel olarak korunmuştur.

Kod durumu: HEAD `5e5ac835096d14b9e5eda5a490fa3ef0f26df3b2` (`5e5ac83`); çalışma ağacında kullanıcı `VDbExecutor.pas` CRLF değişikliği var (dokunulmadı, stage edilmedi). Windows x64 FPC bulundu: `C:\lazarus\fpc\3.2.4\bin\i386-win32\ppcx64.exe`, banner `Free Pascal Compiler version 3.2.2 [2026/02/20] for x86_64`, `Target OS: Win64 for x64`; RTL için `-FuC:\lazarus\fpc\3.2.4\units\x86_64-win64` ve `...\*` verildi. Ayrıntı: `build/s33/H/x64_report.md`; build özeti `build/s33/H/x64_build_summary.json`; test logları `build/s33/H/x64_gates.log`, `x64_oracle/run.log`, `x64_wtl/run.log`; benchmark `build/s33/H/x64_bench/runs/*/out/`.

## H2/H3 x64 taze testler (Win64/x64)

- `s33_integrity_oracle`: **20 PASS, 0 FAIL**; eşzamanlı INSERT 100 (`fnv=F5501C6B`), UPDATE 100 (`fnv=AD48E996`), DELETE 40/kalan 60 (`fnv=2B879C44`, `olu=40`), rollback, crash/checkpoint reopen, WAL limit ret, dead slot ve bozuk sayfa reddi PASS. Win i386/WSL ile aynı hash'ler.
- `s31_multi_session` PASS; `multi_writer` 12 PASS; `s31_group_commit` 23 PASS; `s30_group_commit` 5 PASS; `s32_wal_tx_limit` (WTL) 29 PASS 0 FAIL (commit/checkpoint crash rc=17, limit/OOM ret + reopen oracle + VerifyEx).
- 28 gate: **28/28 PASS**; 0 fail/timeout. Sonuçlar Win i386 ve WSL x86_64'ten ayrıdır; x64 için SKILL32 karşılaştırma tabanı yoktur.
- WSL T=10000 uzun matris hücreleri ve WSL 100K autocommit resmi koşusu hâlâ NOT-RUN; multi-session alan kararı bu nedenle **CONDITIONALLY READY**.
