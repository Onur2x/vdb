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

# SKILL33 — İndeks Yaşam Döngüsü Denetim Eki (2026-12-31)

> Yukarıdaki SKILL31/SKILL32 indeks yaşam döngüsü kayıtları tarihsel olarak korunmuştur.

- G aşamasında indeks kaynak kodu değiştirilmedi. SKILL33 A (`2ba797f`) concurrency/WAL recover, F (`ae78ecc`) VerifyEx ölü-slot raporu, B/E (`e59ce2c`) bellek/WAL limit doğrulaması ve D (`8779d05`) yalnız `VDbPageStore.pas` Unix `ReadBytesAt` `pread` değişikliğini içerir; D'nin Windows yolu değişmemiştir.
- D aşaması indeks/DELETE kapsam kanıtı (G'de yeniden koşulmadı, ayrıntı `SKILL31_TEST_MATRIX.md`): `tests/s31_point_delete` 614 PASS (0/1/2/4 ikincil indeks, rollback, crash+reopen+VerifyEx); `tests/s31_range_delete_boundaries` FAIL_COUNT=0 (indeksli/indekssiz, rollback, VerifyEx+reopen); `skill25_dml` UNIQUE silme/rollback/tekrar kullanım; `index_rollback` (`ux_b`); `multi_idx_cmp` 117/117; `checkpoint_view_consistency` 34/34; oracle `checkpoint_reopen_oracle`/`concurrent_delete`.
- Bilinen sınırlar değişmedi: Windows x64 NOT-RUN; `VerifyEx` yalnız yapısal doğrulama yapar, mantıksal indeks/UNIQUE/LSN doğrulaması bağımsız oracle ile yapılır; WSL 5M/10M benchmark NOT-RUN (WAL limiti/tampon tavanı). WSL compiler gerçekte FPC 3.2.2'dir (metadata etiketi 3.2.4 yanlış); build logu esas alınır.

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

# SKILL33 — H İndeks Yaşam Döngüsü Regresyonu (2026-12-31)

> Önceki SKILL31/SKILL32/SKILL33-G kayıtları tarihsel olarak korunmuştur.

Kod durumu: HEAD `8779d05703852a43c903b3f72f5381799e1b38e4` (`8779d05`); A `2ba797f`, F `ae78ecc`, B/E `e59ce2c`, D `8779d05`. H'de üretim kodu değiştirilmedi; `VDbExecutor.pas` kullanıcı CRLF değişikliği dokunulmadı. Tüm H testleri Win32/i386 ve WSL x86_64'te taze derlenip koşuldu; Windows x64 FPC yok → NOT-RUN. Rapor: `build/s33/H/change_H.md`.

## H taze indeks/yaşam döngüsü testleri

- `s31_index_lifecycle`: Win 33 PASS 0 FAIL, WSL 34 PASS 0 FAIL.
- `index_rollback`: Win 53 PASS 0 FAIL, WSL 53 PASS 0 FAIL.
- `btree_integrity`: Win 152 PASS 0 FAIL, WSL 152 PASS 0 FAIL.
- `multi_idx_cmp`: Win 117 PASS 0 FAIL, WSL 117 PASS 0 FAIL.
- `disk_index_integration`: Win 50 PASS 0 FAIL, WSL 50 PASS 0 FAIL.
- `disk_index_crash`: Win 56 PASS 0 FAIL, WSL 56 PASS 0 FAIL.
- `disk_index_scale`: Win 17 PASS 0 FAIL, WSL 17 PASS 0 FAIL.
- `s33_integrity_oracle`: PK/UNIQUE/ikincil indeks/karmaşık UPDATE/DELETE ve reopen senaryoları Win 20/20, WSL 20/20 PASS.

## D indeksli DELETE performans notu

- Win final `range_delete_idx_500` p50 1.599× (hedef üstü), `idx_10k` 0.678× ve `idx_100k` 0.441× (hedefte); WSL `idx_500` 2.612× / p95 3.258× / p99 4.321× (hedef üstü), `idx_10k` 1.013×, `idx_100k` 0.469×. WSL baseline→final `idx_10k` ~%3.9 ve `idx_100k` ~%3.2 yavaşladı; `idx_500` ~%7.9 hızlandı. İndeks doğruluğu PASS; indeksli DELETE hedefleri kısmen.



---

# SKILL33 — H-x64 Windows x64 İndeks Yaşam Döngüsü Regresyonu (2026-12-31)

> Önceki kayıtlar tarihsel olarak korunmuştur.

Kod durumu: HEAD `5e5ac835096d14b9e5eda5a490fa3ef0f26df3b2` (`5e5ac83`); çalışma ağacında kullanıcı `VDbExecutor.pas` CRLF değişikliği var (dokunulmadı, stage edilmedi). Windows x64 FPC bulundu: `C:\lazarus\fpc\3.2.4\bin\i386-win32\ppcx64.exe`, banner `Free Pascal Compiler version 3.2.2 [2026/02/20] for x86_64`, `Target OS: Win64 for x64`; RTL için `-FuC:\lazarus\fpc\3.2.4\units\x86_64-win64` ve `...\*` verildi. Ayrıntı: `build/s33/H/x64_report.md`; build özeti `build/s33/H/x64_build_summary.json`; test logları `build/s33/H/x64_gates.log`, `x64_oracle/run.log`, `x64_wtl/run.log`; benchmark `build/s33/H/x64_bench/runs/*/out/`.

## H2/H3 x64 taze indeks testleri

- `s31_index_lifecycle` 33 PASS 0 FAIL; `index_rollback` 53 PASS 0 FAIL; `btree_integrity` 152 PASS 0 FAIL; `multi_idx_cmp` 117 PASS 0 FAIL; `disk_index_integration` 50 PASS 0 FAIL; `disk_index_crash` 56 PASS 0 FAIL; `disk_index_scale` 17 PASS 0 FAIL; `s33_integrity_oracle` 20/20 PASS (ikincil indeks/UNIQUE/PK ret ve reopen dahil).
- Doğruluk tam PASS; indeksli DELETE performans oranları Win i386 benzeri (x64'te SKILL32 tabanı yok; `range_delete_idx_100k` 0.505×, `idx_10k` 0.755×, `idx_500` 1.756× p50). x64 performans hedef değerlendirmesi ayrı ve koşulludur.
