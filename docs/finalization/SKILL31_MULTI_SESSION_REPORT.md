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
