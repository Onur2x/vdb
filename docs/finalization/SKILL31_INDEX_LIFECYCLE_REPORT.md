# SKILL31 İndeks Yaşam Döngüsü Raporu

## Değişen dosya ve fonksiyonlar

`ec12b5f` (§2):
- `VDbTable.pas`: `TDixHolder` okuyucu referans sayımı; retire sonrası son referans bitince dosya kimliği + meta damga/imza doğrulanarak güvenli silme; `DROP INDEX` ve replace yollarında aynı yaşam döngüsü; `PersistDiskIdx` atomik `VDbReplaceFile` ve hata halinde tmp temizliği; `PruneDiskIdxFiles` yalnız semada olmayan sahipsiz `.dix/.dix.tmp` ve bozuk/eski meta dosyalarını temizler, canlı anahtardaki stale dosyaya dokunmaz; `FDixNeedRebuild` ve `RebuildPendingDiskIdx`; `PendingStamp`, `FlushDiskIdxOnCommit` guard, `BuildOneIndex` öncesi/sonrası damga doğrulaması, `SetIdxSkipFromEntries` opsiyonel `AStamp` doğrulaması.
- `VDbDiskIdx.pas`: `TryOpenExpect` + meta durability/stamp doğrulaması.
- `VDbSync.pas`: `VDbStreamIdentity`, `VDbReplaceFile`, `VDbOpenStreamNoFlock`.
- `tests/s31_index_lifecycle/s31_index_lifecycle.lpr` (A–F).

`8ff83fa` (§4) ve `c069b0a` (§6) disk indeks commit hızlı yolları bu yaşam döngüsünü koruyacak şekilde eklendi; tam giriş silmede stale/retire semantiği korunur, kısmi tüm-silme canlı indekse doğrudan uygulanır.

## Kök neden

1. Açık bir okuyucu `.dix` dosyasını kullanırken index drop/replace veya temizlik dosyayı silebiliyor; Unix benzeri ortamlarda açık handle üzerinden yanlış/eski içerik okunabiliyor veya dosya kimliği değişiyordu.
2. `PersistDiskIdx` doğrudan yazma sırasında yarım kalan dosya bırakabiliyordu.
3. Commit damgası ile indeks oluşturma arasındaki yarışta, eski damgayla üretilen indeks yeni commit sonrası canlı gibi kalabiliyordu.
4. Rollback/bozuk meta/drop sonrası indeksin heap'ten yeniden kurulması gerekiyordu; sahipsiz eski `.dix` kalıntıları yeni indeksle karışabiliyordu.

## Çözüm

- `TDixHolder` referans sayımı ile dosya retire edilir, son okuyucu bırakınca dosya kimliği ve meta damga/imza doğrulanarak silinir. `DROP INDEX` ve replace aynı yolu kullanır.
- `PersistDiskIdx` atomik replace ile yazar; eski tutucu retire edilir; hata halinde geçici dosya temizlenir.
- `PruneDiskIdxFiles` yalnız semada olmayan sahipsiz dosyaları ve bozuk/eski meta dosyalarını temizler; canlı anahtardaki stale dosyaya dokunmaz.
- Damga yarışı için `PendingStamp`, flush guard, önce/sonra damga kontrolü ve persist damga doğrulaması eklendi.
- Stale/bozuk/drop/rollback sonrası kapanışta heap'ten `RebuildPendingDiskIdx` çalışır.

## Test komutları

```bash
# Win/WSL s2extra içinde s31_index_lifecycle
build/s31/s2extra_win.bat
build/s31/s2extra_wsl.bat
# Yeni §9 kapı seti
build/s31/gates31_win.bat
build/s31/gates31_wsl.bat
# Doğrudan örnekler
build/s31/s9/win/... # ilgili build çıktısı; ayrıntı build/s31/s9/win/pk.log vb.
```

## Test çıktıları

- Win `build/s31/s2extra_win.log`: `PASS=7 SKIP=0 FAIL=0`; `s31_index_lifecycle` 33 PASS / 0 FAIL; `disk_index_integration` 50/0; `disk_index_crash` 56/0; `disk_index_scale` 17/0.
- WSL `build/s31/s2extra_wsl.log`: `PASS=7 SKIP=0 FAIL=0`; `s31_index_lifecycle` 34 PASS / 0 FAIL.
- `s31_index_lifecycle` kapsamı: A aktif okuyucu varken stale `.dix` ertelenmesi/silinmesi; B rollback; C bozuk `.dix` rebuild; D `DROP INDEX` aktif okuyucu; E `PersistDiskIdx`/replace aktif okuyucu; F temizlik hatası sonrası heap/commit bozulmaması.
- `stale_idx` SKILL30 15 kapısında Win ve WSL PASS (stale bellek/disk indeks yabancı commit sonrası yanlış sonuç döndürmemeli).
- `disk_index_crash` (`dixcrash`) Win/WSL s2extra PASS; crash matrisi precommit, `heap` (heap commit tamamlandı, indeks dosyasına dokunulmadı), prepage, midpages, postpage, premeta, postmeta aşamalarını kapsar; reopen `VerifyEx(vmFull,True)` ve heap/index tutarlılığı doğrulanır (56 PASS / 0 FAIL Win).

## Önce/sonra

- Önce: aktif okuyucu sırasında dosya silme/replace ve damga yarışı yanlış veya stale disk indeksi bırakabiliyor; bozuk/yarım yazma sonrası indeks güvenilir değildi.
- Sonra: referans sayımlı güvenli retire/silme, atomik replace, damga doğrulamalı rebuild ve stale/bozuk dosya tespiti; `VerifyEx` tüm testlerde PASS ve sorgu sonuçları heap ile tutarlı.

## Bilinen sınırlar ve açık sorunlar

- Windows x64 testleri NOT-RUN (FPC x86_64-win64 yok); WSL sonuçları Windows i386'dan ayrıdır.
- `PruneDiskIdxFiles` yalnız sahipsiz/bozuk dosyaları temizler; bilinçli olarak canlı semadaki dosyalara dokunmaz.
- Disk indeks hata enjeksiyonu sınırlı sayıda kırılma noktası içerir; gerçek güç kesintisi testi `dixcrash` süreç sonlandırma simülasyonudur (Windows `TerminateProcess`, WSL `SIGKILL`), fiziksel disk hata simulasyonu değildir.
- Performans değişikliklerinin indeks yaşam döngüsünü bozmadığı yeni kapılar ve s2extra ile doğrulandı: post-fix `gates15` 15/0, `s2extra` 7/0, `gates31` 10/0 Win/WSL PASS (`build/s31/*.log`); ayrıntılar `SKILL31_TEST_MATRIX.md` içindedir.
- §9 düzeltmesi (`VDbPageStore` bayat flush/rezervasyon sahipliği ve `VDbBackendV3.RunBackgroundCheckpoint` kilit sırası) sonrasında tüm kapılar yeniden koşuldu; WSL 1M PK-only reopen bozulması post-fix 3/3 PASS. Post-fix WSL W=8/T=10000 PASS (`ok=80000/80000`, failed=0, reopen VerifyEx+COUNT/SUM/SUMSEQ, 11 PASS/0 FAIL, EXITCODE=0; `build/s31/s9/wsl/w8_fixed.log`); ayrıntı `SKILL31_TEST_MATRIX.md` içindedir.


---

# SKILL32 — İndeks Yaşam Döngüsü Güncellemesi (2026-12-30)

> Yukarıdaki SKILL31 indeks yaşam döngüsü kaydı tarihsel olarak korunmuştur; bu bölüm
> SKILL32 final kaynağıyla (taban HEAD `67df999f`, SKILL32 çalışma ağacı) kapı sonuçlarını ekler.

## Kapı sonuçları

- Windows i386 `s2extra` 7/7 PASS (`build\s32\gates_final\s2\final\summary.txt`): `disk_index_integration` 2.7 s, `disk_index_crash` 3.9 s, `disk_index_scale` 5.9 s, `bulk_insert` 2.4 s, `multi_idx_cmp` 2.7 s, `s31_multi_session` 33.4 s, `s31_index_lifecycle` 0.7 s.
- Windows i386 `gates31` 10/10 PASS (`build\s32\gates_final\31\final\summary.txt`): `s31_index_lifecycle` 0.5 s, `stale_idx` 1.7 s, `disk_index_crash` (`heap`) 2.4 s dahil.
- Windows i386 15 kapı 15/15 PASS (`build\s32\gates_final\15\final\summary.txt`).
- WSL x86_64: 15 kapı **15/15 PASS** (`build\s32\gates_wsl\15_final.log`, `OVERALL PASS`); s2extra 7 kapı PASS 7/7 (`build\s32\gates_wsl\s2_final.log`); gates31 10 kapı PASS 10/10 (`build\s32\gates_wsl\31_final.log`).
- §1 / §3 / §2 testleri indeks yaşam döngüsünü etkilemedi: WTL 29/29 Win+WSL; `s31_group_commit` Win 12/12, WSL 7/12 PASS + W=32/T=1000 FAIL (rc=124 timeout) + 4 NOT-RUN; `s30_scale64` WSL `idx1m_nowal` PASS (DB 48.63 MB, RSS 624,724 KB, reopen 2.00 s, verify 2.08 s), `upd10m_idx_nowal_chunk1m` PASS (DB 515.14 MB, RSS 4,128,012 KB).

## Değişikliklerin indeks yaşam döngüsüne etkisi

- `VDbTable.pas`: `CheckConstraints` UNIQUE dallarında `mapReady`/`hasUniq` ayrımı, bileşik UNIQUE map kurulumu, `ScanRowsPartEx` korumaları; anahtar yoksa yeniden `BuildOneIndex`/tam tarama yapılmaz. UNIQUE kısıt reddi `s31_group_commit` hücrelerinde `gc_unique_constraint_reject`/`gc_constraint_no_row_added` ile doğrulandı (`UNIQUE ihlali: ux_gc_wseq`).
- `VDbPageWal.pas`: `FWrittenBytes := startPos + off` düzeltmesi; WAL limit/rollback/crash testleri (WTL 29/29) indeksli DELETE/UPDATE/INSERT senaryolarını kapsar.
- `VDbSync.pas`: eager kritik bölüm başlatma/sonlandırma; çoklu oturum kapılarında (`s31_multi_session`, `multi_writer`, `disk_index_crash`) PASS.
- Disk indeks hata enjeksiyonu `dixcrash` süreç sonlandırma simülasyonudur (Win `TerminateProcess`, WSL `SIGKILL`); fiziksel disk hata simülasyonu değildir. Kalıcı sınırlar SKILL31 bölümünde korunmuştur.
- Windows x64: **NOT-RUN** (FPC `x86_64-win64` yok).
