> **Reviewed HEAD:** `087fe5e6cfe87560949a7db6a4b9e721d08fc40c` (2026-12-18)
> **Güncel tam süit (tur 3, kaynak `87dd77d`; motor kodu sonrasında değişmedi — yalnız bağımsız `bench_10m` testi eklendi, 112 kapı listesi sabit):** 112 kapı → Windows FPC 3.2.4 i386 `111 PASS / 1 SKIP / 0 FAIL` (`build/s9/gates_full30.log`), Windows FPC 3.2.2 i386 `111 PASS / 1 SKIP / 0 FAIL` (`build/s9/gates_win322d.log`), Win64 FPC 3.2.2 `x86_64-win64` `111 PASS / 1 SKIP / 0 FAIL` (`build/s9/gates_win64d.log`), WSL FPC 3.2.2 `linux-x86_64` `108 PASS / 4 SKIP / 0 FAIL` (`build/s9/gates_wsl6.log`); 4341 PASS / 0 FAIL / 11 SKIP alt kontrol; tek SKIP nedeni `pg_client_matrix` (gerçek PostgreSQL istemcisi yok); WSL SKIP'leri `pg_client_matrix`, `interop_external` (pyarrow yok), `fixtures_openssl`, `selftest_openssl` (OpenSSL DLL yolu verilmedi). Makine okunur: `docs/finalization/gate_summary.csv` (112 satır) + `notrun_register.csv` (9 satır).
> **10M odaklı 64-bit test seti (`087fe5e`, `tests/bench_10m/bench_10m.lpr`):** Win64 FPC 3.2.2 `ppcx64` `x86_64-win64`, `B10M_10000000_r4` (C: çalışma dizini, `DurableOnFlush=0`, varsayılan 64 MB WAL): 310 s, **13 PASS / 0 FAIL**, RC=0; 10M toplu INSERT 67,68 s, ikincil indeks 30,00 s, bileşik indeks 32,27 s, nokta p50 58 µs, range p50 47,5 ms (1 uç tarama 8,755 s), COUNT(*) 3,35 s, GROUP BY 4,55 s, aggregate JOIN 25,37 s, UPDATE 1.000 satır 7,95 s, DELETE 100 satır 12,51 s, yedek 515.141.632 bayt/3,09 s, restore 7,60 s, recovery_open 7,82 s; RSS 4.812.259.328, tepe 6.469.918.720. `B10M_10000000_r1` (D: disk doldu, WAL yazma hatası) ve `r2` (RC=127 path) kanıtı korunur; `r3` sıralanmamış yüzdelik nedeniyle `r4` ile değiştirildi (tarihsel). **10M tam 42 fazlı SQLite karşılaştırmalı benchmark NOT-RUN.**
> **Aggregate JOIN 2M tavanı düzeltmesi (`87dd77d`):** `VDbExecutor.pas` `TryJoinAgg`/`EmitMatch` 2M eşleşme tavanı yalnız non-aggregate yolda kalır (aggregate satır materyalize etmez); sayaçlar Int64. Kırmızı `build/s9/lim_red_join` 28 PASS/3 FAIL (`L9a/L9c/L9e` `ecLimit JOIN sonucu cok buyuk`), yeşil `build/s9/lim_green` 31 PASS/0 FAIL (`L9a/L9c=2000100`, `L9b/L9d=ecLimit`, `L9e=0`).
> **Win64 büyük veri (`87dd77d` + `bench_scale` `VDB_BENCH_WAL_MAX_BYTES`):** FPC 3.2.2 `ppcx64` `x86_64-win64`; `B64_2000000_wal1g_r2` (63 s) ve `B64_5000000_wal1g_r2` (170 s), profil B (`DurableOnFlush=0` ↔ SQLite `synchronous=NORMAL`), `VDB_BENCH_WAL_MAX_BYTES=1 GiB` açıkça ayarlı: 42 faz, 11 PASS/0 FAIL, 13/13 doğruluk kontrolü iki motorda eşit, S7 4.999.500, S8 50/0, S8b doğru, S9 toplam=81.400 yanlış=0. 5M: RSS 2.514.391.040, tepe 4.245.078.016. Varsayılan 64 MB WAL tavanı tek büyük UPDATE'te yetmedi (`B64_2000000_r1`/`B64_5000000_r1` 14 fazda `WAL boyu siniri asildi` NOT-RUN kanıtı korunur).
> **32/64-bit denetimi tur 2 (`0b7aed3`):** Önceki kanıt korunur (WAL tampon sert tavanı, `InstallPage` `VDB_MAX_PAGES`, `NextLSN` sarma, `VDbIdxFile` 2 GB, `VDbUndo` Int64, Arrow/Events/Replication/ChangeLog sınırları; WSL Valgrind 11 hedef `build/s9/valgrind4/` 0 hata, 0 definitely lost).
> **SKILL23 turları ek kanıtlar:** 15 dk soak `build/s9/soak900g` (HEAD `3834f5a`) 12 PASS/0 FAIL; 1 saat soak `build/s9/soak3600a` (HEAD `471bc06`) 12 PASS/0 FAIL; WSL Valgrind Memcheck 11 hedef `build/s9/valgrind4/` 0 hata, 0 definitely lost; heaptrc 12 hedef (`build/s9/heaptrc/`); benchmark/SQLite A/B `bench_new`, `bench_extra_out`, `bench_workloads` (HEAD `471bc06`); 6h/24h soak, 10M tam benchmark, gerçek PostgreSQL, ARM/macOS/BSD, 32-bit Linux/big-endian NOT-RUN (`notrun_register.csv`).
> **STALE:** Bu belgenin aşağıdaki eski tarihli/SHA'lı bölümleri tarihsel kayıttır; güncel durum bu blokta ve sona eklenen SKILL23 bölümlerindendir.

# Final Audit Raporu — VDB V3

**Tarih:** 2026-12-13
**Commit:** `daa990a34168410d379599a9b272ac349e332644` (= `origin/main`)
**Sürüm:** dosya formatı v5 (`VDB_FILE_MAGIC=$33424456`), API 1.2 (`$00010200`),
extension 1.0, SHM 1
**Program:** `VDB_V3_FINAL_SKILL.md` §15 — 12 zorunlu belgeden 1. sıradaki rapor
(audit özeti)

> ### REVİZYON (2026-12-13, taze tam suite)
>
> §1-§2 aşağıdaki **95 kapılık ilk tabanın** (`gates_full7`, commit `daa990a`)
> tarihsel kaydıdır; değiştirilmedi. Araya P1-A, P1-C ve event ACK `Delivered`
> düzeltmeleriyle **3 yeni kalıcı kapı** eklendi (`index_rollback`, `wal_db_id`,
> `events_delivered`) ve tam suite yeniden koşuldu:
>
> | Ölçü | İlk taban (`gates_full7`) | Taze koşu (`gates_full8`) |
> |---|---:|---:|
> | Tanımlı kapı | 95 | **98** |
> | PASS kapı | 91 | **94** |
> | SKIP kapı | 4 | **4** (aynı dördü) |
> | FAIL kapı | 0 | **0** |
> | Toplanan PASS kontrolü | 3.723 | **3.868** |
> | Toplanan SKIP alt testi | 14 | **11** |
> | NOT-RUN (kapı içi) | 7 | **7** |
> | Log | `build/s9/gates_full7.log` | `build/s9/gates_full8.log`, `build/gates_full8/<gate>.run.log` |
>
> `gate_summary.csv` ve `notrun_register.csv` bu taze koşudan **makine ile**
> yeniden üretildi (`build/s9/gate_summary8.py`). Doğru başlık artık:
> **98 tanımlı kapı → 94 PASS, 4 SKIP, 0 FAIL.** SKIP'ler PASS sayılmadı.
> 94 + 4 = 98; kapı dışı NOT-RUN kaydı 10 satır (`notrun_register.csv`).
>
> ### REVİZYON 2 (2026-12-13, P1-D düzeltmesi sonrası)
>
> P1-D/1 (PK aralığında plan seçimi) düzeltmesi ve ona ait kalıcı kapı
> `pk_index_agg` eklendikten sonra tam suite **yeniden** koşuldu:
>
> | Ölçü | Önceki (`gates_full8`) | Taze koşu (`gates_full9`) |
> |---|---:|---:|
> | Tanımlı kapı | 98 | **99** |
> | PASS kapı | 94 | **95** |
> | SKIP kapı | 4 | **4** (aynı dördü) |
> | FAIL kapı | 0 | **0** |
> | BUILD FAIL / MISSING | 0 / 0 | **0 / 0** |
> | Toplanan PASS kontrolü | 3.868 | **3.882** |
> | Toplanan SKIP alt testi | 11 | **11** |
> | NOT-RUN (kapı içi) | 7 | **7** |
> | Log | `build/s9/gates_full8.log` | `build/s9/gates_full9.log`, `build/gates_full9/<gate>.run.log` |
>
> `gate_summary.csv` / `notrun_register.csv` makine ile tazelendi
> (`build/s9/gate_summary9.py`: `gates=99 gate_pass=95 gate_skip=4 gate_fail=0
> checks_pass=3882 checks_fail=0 checks_skip=11 notrun=7`).
> Doğru başlık artık: **99 tanımlı kapı → 95 PASS, 4 SKIP, 0 FAIL.**
> 95 + 4 = 99.
>
> ### REVİZYON 8 (2026-12-15, P4 çok satırlı UPDATE düzeltmesi sonrası son koşu)
>
> P4 (`UPDATE ... WHERE` çok satırlı, satır başına ~253 µs, DELETE'in ~94 katı)
> kök nedeni ölçümle bulundu: daraltma ve satır döngüsü ucuzdu; zamanın tamamı
> `FT.CommitBatch` → `PrepareDiskIdxCommit` → `ApplyOpsToDisk` içinde, satır
> başına `Tree.Remove` + `Tree.Insert` (yaprak `DecodeLeaf`/`SetLeaf`, ~220 µs)
> idi. Kalıcı düzeltme: `BULK_MIN = 512` üstündeki kümeler ertelenip commit
> anında (heap commit'i başarılı olduktan sonra) `Tree.All` → silinenleri atla →
> `SortDixEntries` → **O(N) birleştirme** → `Tree.BuildSorted` ile tek toplu
> yeniden inşa ile uygulanır; küçük kümeler artımsal kalır (tek satırlık yazımda
> tüm ağacı taramak kazanç sağlamaz). Semantik korundu: aynı son-durum kümesi,
> aynı sıralama kuralı, aynı damga/imza, mevcut peek/damga guard'ı.
>
> Toplu yol `Tree.Commit`'i çağırmadığı için `disk_index_crash` kapısının
> çökme kancaları tetiklenmiyordu (kapı `CHILD SURVIVED` + `builds=0` ile
> kırmızıya döndü — test gevşetilmedi). Kancalar `TVDbDiskIdx.BuildSorted`
> yoluna taşındı: ilk sayfa yazımından sonra `DIX_CRASH_MID_PAGES`, sayfa
> yazımından önce `DIX_CRASH_PRE_PAGE`, meta yazımından önce
> `DIX_CRASH_POST_PAGE` (boş tablo yolu dahil) → kapı yine 56/0. Ayrıca
> `writer_reservation_liveness` eşzamanlılık kapısı yazmalar hızlanınca
> kırmızıya döndü (`ortusme_ms=0`); eşik düşürülmedi, eşzamanlılık
> deterministik hale getirildi (thread randevu bariyeri + tur başına CPU
> bırakma; süreç yolunda `cocuk_basladi.flag`) → 62 kontrol, 0 FAIL.
>
> | Ölçü | Önceki (`gates_full14`) | Taze koşu (`gates_full15`) |
> |---|---:|---:|
> | Tanımlı kapı | 103 | **104** |
> | PASS kapı | 99 | **100** |
> | SKIP kapı | 4 | **4** (aynı dördü) |
> | FAIL kapı | 0 | **0** |
> | BUILD FAIL / MISSING | 0 / 0 | **0 / 0** |
> | Toplanan PASS kontrolü | 3.947 | **4.004** |
> | Toplanan SKIP alt testi | 13 | **13** |
> | Log | `build/s9/gates_full14.log` | `build/s9/gates_full15.log`, `build/gates_full15/<gate>.run.log` |
>
> `gate_summary.csv` / `notrun_register.csv` makine ile tazelendi
> (`build/s9/gate_summary15.py`: `gates=104 gate_pass=100 gate_skip=4
> gate_fail=0 checks_pass=4004 checks_fail=0 checks_skip=13 notrun=15`).
> Doğru başlık artık: **104 tanımlı kapı → 100 PASS, 4 SKIP, 0 FAIL.** 100 + 4 = 104.
> Yeni kapı `update_path` suite içinde 55 PASS / 0 FAIL; `disk_index_crash` 56/0,
> `writer_reservation_liveness` 62/0.
>
> Gerçek bench (100k, `B` profili, elma-elma): `update` **2.528.487 → 671.242 µs**
> (3,8x); SQLite aynı işi 26.095 µs'de yapıyor → oran **~97x → ~25,6x**.
> `delete` 256.356 → 296.277, `bulk_insert` 518.744 → 530.137, `tx_commit`
> 28.380 → 28.484, `tx_rollback` 9.812 → 10.747 µs (delete/rollback ~%10-16
> yavaşladı; küçük ve tek yönlü olmayan fark, kayıt altında).
> Regresyon: `p1a_reg` 11/11, `skill15_chk` 345/0, `pkagg_run` 14/0,
> `subquery_in` 15/0, `write_path` 20/0, `bulk_insert` 12/0, `close_path` 17/0,
> `disk_index_crash` 56/0, `writer_reservation_liveness` 62/0 (5 tekrar, 5/5 yeşil).
> **Açık kalan:** skiplist uygulaması ~250 ms (kanonik bellek indeksi, ertelenmedi),
> `Tree.All` ~150 ms (100k girdiyi string'lere çözmek; ikili kopya yolu tasarım
> işi), `BuildSorted` 20-35 ms; kalan ~25x fark esas olarak SQLite'ın B-tree
> sayfasını yerinde güncellemesinden gelir. Ayrıca **bayat bellek indeksi**:
> yabancı commit sonrası bir oturumun bellek indeksi geçersiz kılınmıyor
> (indeks 0 / heap 300; P4'ten önce de var, tek satırlık artımsal yolda da aynı,
> kanıt `build/s9/p4_diag` senaryo 6) → P5 adayı, kapatılmadı. P3'ten devam eden
> tablo yıkımı ~21-23 ms (`FMemIdx` ~12-15 + `FreeIdxSkips` ~7-8) açık.
>
> ### REVİZYON 15 (2026-12-16, P6 yapısal maliyet düzeltmeleri sonrası son koşu)
>
> P6'nın yapısal kalan kalemleri kapatıldı (`VDbDiskIdx.pas`, `VDbTable.pas`):
> (1) `BuildSorted` aday dizileri geometrik kapasiteyle büyür; `EncodeLeaf`/`EncodeInt`/
> `LeafSize`/`IntSize` `ACount` dilim parametresi alır (sayfa küçülen kopyasız kodlama).
> (2) `TVDbDiskIdx.All` yol yığınıyla yaprak hücrelerini doğrudan sonuca yazar (iç sayfa
> `DecodeInt` + geçici dizi kopyası yok), `FNKeys` ile ön ayırma yapar.
> (3) `RebuildDiskIdxBulk` silme eşleşmesini `BulkOld.TryGetValue(pk, oldKey) and
> (oldKey = Key)` ile yapar (geçici `len:key+pk` string'i ve hash sözlüğü kaldırıldı).
> (4) Çok kolonlu indeks karşılaştırmasında `VDbIdxPartBounds`/`VDbIdxParseIntSlice`/
> `VDbIdxCmpSlice` parça kopyası ve `StrToIntDef(Copy(..))` olmadan `VDbIdxCmp` ile birebir
> aynı sonuç (INT/BOOL kopyasız; FLOAT/DECIMAL mevcut ayrıştırma; NULL/legacy/bozuk kurallar
> korunur). Geçici `VDB_P6TRACE` izleri tamamen silindi.
>
> Ölçüm (100k): probe `BuildSorted` 17,5-20,7 → **13,3-15,6 ms**, `All` 35,4-37,2 →
> **18,8-21,5 ms**, `All+BuildSorted` 19,2 → 13,8 ms; `bench_scale` B: `update` 599.940 →
> **365.375 µs** (-%39), `delete` 253.020 → **219.763 µs** (-%13), `bulk_insert` 488.243 →
> 474.988, `tx_commit` 28.254 → 28.972, `tx_rollback` 10.388 → 10.293 µs. Trace: update
> rebuild `all` 32,4→14,7, `prep` 58,9→24,3, `merge` 74,3→36,4, `build` 24,4→14,3, commit
> 206,6→101,1 ms; delete `all` 30,4→13,9, `merge` 26,2→19,7, `build` 18,7→11,9, commit
> 82,2→52,3 ms.
>
> Yeni kalıcı kapı `tests/multi_idx_cmp/multi_idx_cmp.lpr`: **117 PASS, 0 FAIL** (diferansiyel
> karşılaştırma + çok kolonlu indeksli toplu INSERT/UPDATE/DELETE, `.dix` `TryOpen`/`Count`/
> `All`/`Verify`, kapat/aç). Hedefli kapılar (`build/s9/p6_target.out`): `multi_idx_cmp` 117/0,
> `bulk_insert` 47/0, `update_path` 55/0, `index_rollback` 53/0, `stale_idx` 22/0,
> `disk_index_integration` 50/0, `disk_index_scale` 17/0. Tam suite
> (`build/s9/gates_full24.log`): **108 kapı → 104 PASS, 4 SKIP, 0 FAIL**
> (`checks_pass=4203`, `checks_fail=0`, `checks_skip=13`, `notrun=15`; SKIP'ler yalnız
> `pg_client_matrix`, `fixtures_openssl`, `selftest_openssl`, `tls_client`);
> `gate_summary.csv` makine ile yeniden üretildi; SKIP: `pg_client_matrix`,
> `fixtures_openssl`, `selftest_openssl`, `tls_client`.
>
> **Açık kalan:** `TVTableDb.Destroy` ~21-33 ms (`FMemIdx` ~12-15 + `FreeIdxSkips` ~7-8 ms;
> arena/toplu serbest bırakma riskli tasarım işi), update'te kanonik skiplist uygulaması
> (~107 ms; önceki toplu tasarım regresyondan geri alınmıştı), P3 `recover` kalan ~14,3 ms
> ve checkpoint G/Ç'si, `range_scan` 1M düşük öncelikli açık not.
>
> ### REVİZYON 16 (2026-12-16, P6-devam: toplu UPDATE skiplist + `DeleteEntry` tek geçiş)
>
> P6 sonrası kalan iki kalem kapatıldı (`VDbBTree.pas`, `VDbTable.pas`):
> (1) `TVDbBTree.DeleteEntry(const Key, Value; out E): Boolean` silinen girdinin tam kopyasını
> (`Cov` dahil) tek geçişte döndürür; `Delete` bunu çağırır; `DeleteRecEx` `var Old` + yerel
> `oldEntry` ile taşınır (özyinelemede doğrudan `out` alanları boşaltıyordu).
> (2) Yaprak ekleme/silme `Move` + `FillChar` + `FScratch: TVDbSkipEntryArray` ile sahiplik
> transferi yapar (kaynak yuvalar sıfırlanır; string refcount bozulmaz; tek adımlı `Move`
> varyantı `Cov=''`/AV verdiği için geri alındı).
> (3) `TIdxSkip.RemoveEntry` + `FlushIdxPending` tek geçiş silme (`FindEntry`+`Remove` ikilisi
> kaldırıldı; undo yalnız `haveUe` ise yazılır).
> (4) `VDbIdxCmp` VCT_INT/BOOL hızlı yolu: `VDbIdxCanonInt` kanonik tam sayıyı ayrıştırmadan
> karşılaştırır; uymayan her şey eski `VDbParseInt` + `CompareStr` yoluna düşer. Geçici
> `VDB_TMP_TRACE` izleri koddan tamamen silindi.
>
> Ölçüm (100k, `DurableOnFlush=False`, ix_bench_grp, 10k satır UPDATE grp=2; baz
> `build/s9/tmp_probe/out.log`, sonra 3 koşu `run3.out`): `skiploop` 63,3 → **38,8-42,8 ms**
> (`rem` 19,1-21,1 / `add` 14,5-16,3), `total` 84,7 → **62,1-68,5 ms**, `UPDATE_GRP`
> 299,5-314,8 ms, `Destroy freeidxskips` 17,9-21,2 ms, `CLOSE tb` 18,1-21,4 ms.
>
> Yeni kalıcı kapı `tests/bulk_update_idx/bulk_update_idx.lpr`: **37 PASS, 0 FAIL** (exe adı
> `bui`). Hedefli kapılar (`build/s9/p7_run.out`): `multi_idx_cmp` 117/0, `bulk_insert` 47/0,
> `update_path` 55/0, `index_rollback` 53/0, `stale_idx` 22/0, `disk_index_integration` 50/0,
> `disk_index_scale` 17/0, `bulk_update_idx` 37/0. Tam suite (`build/s9/gates_full25.log`):
> 109 kapı → **105 PASS, 4 SKIP, 0 FAIL** (`checks_pass=4240`, `checks_fail=0`, `checks_skip=13`,
> `notrun=15`; SKIP: `pg_client_matrix`, `fixtures_openssl`, `selftest_openssl`, `tls_client`).
> İlk koşuda `copy_read_lock` bir kez geçici `sharing violation` verdi; aynı exe 5/5 bireysel
> koşuda `26 PASS, 0 FAIL` (`build/s9/crl_rerun1..5.log`); tekrar tam koşu temizdir.
>
> **Açık kalan:** `TVTableDb.Destroy` (~FMemIdx + `FreeIdxSkips` ~18-22 ms; arena/toplu serbest
> bırakma riskli tasarım işi), P3 `recover` kalan ~14,3 ms (tarama + `InstallPage`) ve
> checkpoint G/Ç'si, `range_scan` 1M düşük öncelikli açık not.
>
> ### REVİZYON 14 (2026-12-16, P3 recover iyileştirmesi sonrası son koşu)
>
> P3'te kalan en büyük kalem checkpoint `recover` (~23,7 ms) düşürüldü. `VDbPageWal.pas`:
> (1) `Recover` WAL gövdesini 128 KB'lik tamponla toplu okur (`EnsureBytes`; kare başına iki
> küçük `ReadFile` + `FStream.Position` yerine ~37 okuma), `raw` yeniden kullanılır, şifresiz
> yolda ayrı `payload` kopyası kaldırıldı (`PendingAddTo` artık `PByte` alır; sayfa
> CRC/PageSeal doğrulaması ve kopyalama doğrudan tampondan yapılır; şifreli yol kendi
> `raw`/`plain`/`payload` kopyasını korur); ilk COMMIT'te bekleyen dizi/hash `applied`'a
> kopyalanmadan devralınır (sonraki commit'ler eski yolu kullanır). (2) `WalBodySafeToPrune`
> (Truncate) aynı tamponla tarar; `FWalVer >= 2`'de sayfa yükü okunmadan atlanır (`SkipBytes`,
> `Int64(payLen) > remaining → Break`). Torn-tail, MinLSN, artımsal tarama
> (`FScanPos`/`FScanHdrLsn`), `MaxCommits`, CRC/PageSeal, meta-son uygulama ve
> `FWrittenLsn` yalnız uygulamış commit LSN'i semantiği değişmedi. Geçici `VDB_P3TRACE`
> sayaçları koddan tamamen silindi.
>
> Ölçüm (100k, `DurableOnFlush=0`, `build/s9/p3_runs.out` izli 3 koşu,
> `build/s9/p3_runs_clean.out` 5 temiz koşu): `Recover` toplam **23,7 → 14,2-14,4 ms**
> (`scan_us` ~18 → **6,8-7,0 ms**, `apply_us` 1157 sayfa **6,0-6,2 ms**);
> `WalBodySafeToPrune`/`trunc` ~5,8 → **~1,7-1,9 ms**; `CLOSE be` 46,6 → **32,8-39,3 ms**
> (medyan ~36,3 ms), `CLOSE tb` 31,0 → **21,2-33,7 ms** (medyan ~25,0 ms). Kapanış süreleri
> disk gürültüsüne duyarlıdır; `WAL_BYTES_BEFORE=4782832` → kapanış sonrası `WAL_AFTER_CLOSE=0`,
> `DB_BYTES_AFTER=4739072`.
>
> Hedefli kapılar (`build/s9/p3_gates.out`): `close_path` 17/0, `bulk_insert` 47/0,
> `gate_idle_lock` 14/0, `wal_crash` 41/0, `wal_recovery` 27/0, `crash_points` 36/0,
> `checkpoint_view_consistency` 34/0. Tam suite (`build/s9/gates_full23.log`): **107 kapı →
> 103 PASS, 4 SKIP, 0 FAIL**; `gate_summary.csv` makine ile yeniden üretildi
> (`checks_pass=4086`, `checks_fail=0`, `checks_skip=13`, `notrun=15`); SKIP:
> `pg_client_matrix`, `fixtures_openssl`, `selftest_openssl`, `tls_client`.
>
> **Açık kalan:** P3 `recover` kalan ~14,3 ms (tarama ~6,9 ms + `InstallPage` ~6,1 ms; veri
> bütünlüğü doğrulamaları içerir), checkpoint `flush`/`trunc` gerçek G/Ç (kaldırılamaz),
> P6 yapısal kalemler (`Tree.All` ~150 ms, `BuildSorted` 20-35 ms, `TVTableDb.Destroy`
> ~21-33 ms), `range_scan` 1M düşük öncelikli açık not.
>
> ### REVİZYON 13 (2026-12-16, P2 kök neden 2 + `RebuildDiskIdxBulk` düzeltmesi sonrası son koşu)
>
> P2 kök neden 2 kapandı. Kırmızı: `build/s9/w2_probe/out_d1.txt` P5 (100k, tek tx, PK +
> ikincil indeks) **8.508.703 µs = 85,09 µs/satır** (`INSERT=417.849`, `COMMIT=8.090.854`).
> Asıl çözüm P4 `c40fcd6` ile gelen toplu disk indeksi yeniden inşasıydı (`ApplyOpsToDisk`
> `BULK_MIN=512` → `FlushDiskIdxOnCommit` → `RebuildDiskIdxBulk`: `Tree.All` + `BulkOld`
> filtresi + `SortDixEntries` + `BuildSorted` O(N)); küçük kümeler artımsal `Insert/Remove`.
> Yeşil: `out_p2cur.txt` 1.075.677 µs = 10,76 µs/satır, düzeltme sonrası `out_p2run2.txt`
> **1.381.097 µs = 13,81 µs/satır** (`INSERT=386.043`, `COMMIT=995.054`, P0 354.262 µs).
>
> Bu turda güçlendirilmiş `tests/bulk_insert` kapısı `VDbTable.pas` `RebuildDiskIdxBulk`
> içinde gerçek bir doğruluk hatası buldu: `SetLength(ins, Holder.BulkOps.Count)` silinen
> işlemler için de boş yuva ayırıyor, `SortDixEntries` boş `Key=''` yuvaları başa alınca
> birleştirme güncellenmiş girdileri düşürüyordu. Karışık tx (3000 UPDATE + 3000 DELETE +
> 1000 INSERT) sonrası `g=107` indeks sayımı **200** (doğru 500) dönüyordu; `.dix` Count/All
> 13000 görünüyordu. Kırmızı: **46 PASS, 1 FAIL — `F6c ... g=107 -> 200`**. Düzeltme:
> `SortDixEntries` öncesi `SetLength(ins, nIns);`. Yeşil: **47 PASS, 0 FAIL**
> (`build/s9/p2gate.out`).
>
> Kalıcı kapı `tests/bulk_insert` (102. kapı, **47 kontrol**, eşiksiz) artık doğrudan
> `TVDbDiskIdx.TryOpen` ile `.dix` `Count/All/PageCount/Height` doğrular (B4/F5b/F3c/F4c/F6d/F6g)
> ve karışık toplu tx + kapat/aç sonrası hem indeks sorgusunu hem `.dix` içeriğini kontrol eder.
>
> Ayrıca P2 tam suite'inin ilk koşusu (`build/s9/gates_full21.log`, yalnız `gate_idle_lock`
> 11 PASS/3 FAIL) gerçek bir WAL yarışını ortaya çıkardı: aynı backend'i paylaşan iki yazıcıdan
> biri `BeginBatch` içinde `TryAcquireWriteHold` sonrası `FEng.RefreshForeign`'i `FEngCs`
> kapısı DIŞINDA çağırıyor, diğer thread `FEngCs` altında commit/WAL erişirken paylaşılan
> `FWal.FStream` konumu yarışıyordu (`EReadError` / `EVdbWal gecersiz WAL sihirli sayisi
> $31574656` = VFW1 çerçeve başlığı). Bağımsız 12 koşu döngüsü 5 hatalıydı
> (`build/s9/idle_loop.out`). Düzeltme: `VDbBackendV3.BeginBatch` içinde `RefreshForeign`
> `FEngCs.Enter` sonrasına alındı (test zayıflatılmadı); aynı döngü **12/12 temiz, 14 PASS,
> 0 FAIL** (`build/s9/idle_loop2.out`).
>
> Tam suite (`build/s9/gates_full22.log`): **107 kapı → 103 PASS, 4 SKIP, 0 FAIL**
> (`gate_idle_lock` 14/0, `bulk_insert` 47/0; `checks_pass=4086`, `checks_fail=0`,
> `checks_skip=13`, `notrun=15`); SKIP: `pg_client_matrix`, `fixtures_openssl`,
> `selftest_openssl`, `tls_client`. `gate_summary.csv` 107 satır (makine ile yeniden üretildi).
>
> **Açık kalan:** P3 `recover` (~23,7 ms), P6 yapısal kalemler (`Tree.All` ~150 ms,
> `BuildSorted` 20-35 ms, `TVTableDb.Destroy` ~21-23 ms); `range_scan` 1M düşük öncelikli
> açık not.
>
> ### REVİZYON 12 (2026-12-16, P1-D/4 1M JOIN maliyeti düzeltmesi sonrası son koşu)
>
> P1-D/4 (1M JOIN maliyeti) kapandı. Kırmızı kanıt (güncel HEAD, 1M `bench` × 100 `dim`):
> COUNT JOIN **39,3 s** (39.295.642 µs), WHERE `d.id < 50` + GROUP BY'lı JOIN **6,45 s**
> (6.446.475 µs); tek tablo GROUP BY 0,337 s. Kök nedenler: (1) `TryJoinAgg` `Sk10Hash`
> `DriveRight` dalında indeks probe'un matris katsayısı yalnız boyut oranına bağlıydı —
> 100 satırlık sağ taraf hash'e sığdığı halde 1M x indeks probe seçiliyordu; `Sk10Mat :=
> max(1, Sk10In div Sk10Out)`, lookup PK ise 1, `Sk10Out <= VDB_JOIN_HASH_MAX_ROWS` ve
> hash maliyeti küçükse hash seçilir. (2) `TryStreamJoin` birleşik satırları matrise
> materyalize ediyor, `ExecGroupBy` WHERE'i tekrar değerlendirip lineer `GroupKeys`
> arıyordu; `ExecGroupBy` grup araması `GroupMap: TDictionary` oldu, `TryStreamJoin` içinde
> **AggMode** akışlı aggregate eklendi (`EmitMatch`/`AggAdd`: COUNT/SUM/AVG/MIN/MAX
> sayaçları satır başına; WHERE pushdown edildiyse `FilterWhere=False`, değilse
> `EvalBool`; HAVING/DISTINCT/pencere/QUALIFY/FOR UPDATE/desteklenmeyen şekil → eski
> genel yol; LEFT eşleşmeyen satır `AggAdd`'a gider `MatchCnt` artmaz; 2M `ecLimit`
> korunur; hash yüklemesinde tek taraflı sağ predicate `rp` filtresi). (3) Yan bulgu:
> `ExecJoinScan`/`MergeStep` JOIN döngülerinde `TickAbort` yoktu → `pg_client_matrix`
> `wire.cancel_request` `sqlstate=None` veriyordu; 5 döngüye `TickAbort` eklendi, yeni
> derlemede `sqlstate=57014`, bağlantı canlı.
>
> Yeşil: COUNT JOIN **3,26 s** (3.259.034 µs, ~12x), WHERE+GROUP BY JOIN **2,91 s**
> (2.909.855 µs, ~2,2x), tek tablo GROUP BY 0,329 s (regresyon yok). Kalıcı kapı:
> `tests/join_stream_agg/join_stream_agg.lpr` (**107. kapı, 14 kontrol, eşiksiz**; S1-S9:
> INNER+pushdown WHERE, LEFT NULL, iki taraflı WHERE, GROUP BY'siz, çok kolonlu, HAVING,
> ORDER BY+LIMIT, boş sonuç, NULL anahtar) → **14 PASS, 0 FAIL**.
>
> Regresyon / tam suite (`build/s9/gates_full20.log`): **107 kapı → 103 PASS, 4 SKIP,
> 0 FAIL**; `gate_summary15.py` çıktısı `gates=107 gate_pass=103 gate_skip=4 gate_fail=0
> checks_pass=4051 checks_fail=0 checks_skip=13 notrun=15`. SKIP listesi aynı dördü
> (`pg_client_matrix`, `fixtures_openssl`, `selftest_openssl`, `tls_client`).
> `gate_idle_lock` taze derlemede ve tam suite'te 14/0 (önceki koşuda 3. turda aralıklı
> `EReadError 359/360`; test zayıflatılmadı, HEAD'de de aynı aralıklı hata). Geçici
> `VDB_JTRACE` izleri ve süre değişkenleri `VDbExecutor.pas`'tan tamamen temizlendi.
>
> **Açık kalan:** `range_scan` 1M'de CSV'deki 595-653 ms `bench_fix2` DB'sinde tekrarlanmadı
> (p50 ~34 ms), düşük öncelikli açık not. P2 kök neden 2 (ikincil indekse toplu yazım
> ~85 µs/satır; `TVDbDiskIdx.Insert` ~68 µs/girdi), P3 `recover` (~23,7 ms) ve P6 yapısal
> kalemler (`Tree.All` ~150 ms, `BuildSorted` 20-35 ms, `TVTableDb.Destroy` ~21-23 ms)
> hâlâ açık.
>
> ### REVİZYON 11 (2026-12-16, P7 result_stream erken duruş düzeltmesi sonrası son koşu)
>
> P1-D/3 (`result_stream`, akışlı SELECT imleci) kapandı. Ölçülen hata: 1M satır,
> 256 satır/parça `NextChunk` toplamı **351,8 s** (3.908 parça; her parça kalan
> tüm dosyayı baştan tarıyordu). Kök neden: `VDbPageHeap.pas` `TScanRawPageProc`
> `procedure` idi — `ScanAllRawPaged` callback'in `False` dönüşünü yok sayıyordu;
> `VDbBackendV3.pas` `StreamCbRawPaged` yalnız `FStreamAbort := True` deyip
> sonraki çağrılarda erken çıkıyordu. Düzeltme: callback `Boolean` döndürür,
> `ScanAllRawPaged` hücre/overflow/pencere döngülerinde `False` → anında `Break`;
> backend `not FStreamAbort` döner. Aynı sonda yeşil: **828.255 µs (~0,83 s)**,
> 1.000.200 satır → **~425x**.
>
> Kalıcı kapı: `tests/result_stream/result_stream.lpr` (**106. kapı, 11 kontrol,
> zamanlama eşiği yok**): S1 ilk parçada erişilen sayfa (hit+miss) < dosya
> sayfası/3 (eski kod `erisilen_sayfa=10025`, yeni 460; eşik 1690 — kırmızı
> `c40fcd6` worktree'de 10 PASS/1 FAIL, yeşil 11/0); S2/S3 tüm parçalar
> eksiksiz/tekrarsız/payload birebir + tükenmiş imleç; S4 `LIMIT 300`.
>
> Regresyon: `reg_p4a` 20/0, 12/0, 17/0, 53/0; `p1a_reg` 11 kapı yeşil;
> `update_path` 55/0; `skill15_chk` 345/0; `pkagg` 14/0. Geçici `P7TRACE`
> izleri `VDbExecutor.pas`'tan tamamen temizlendi (yalnız `VDbPageHeap.pas` +
> `VDbBackendV3.pas` değişti). Tam suite (`build/s9/gates_full19.log`):
> **106 kapı → 102 PASS, 4 SKIP, 0 FAIL**; `gate_summary15.py` çıktısı
> `gates=106 gate_pass=102 gate_skip=4 gate_fail=0 checks_pass=4037
> checks_fail=0 checks_skip=13 notrun=15`. SKIP listesi aynı dördü
> (`pg_client_matrix`, `fixtures_openssl`, `selftest_openssl`, `tls_client`).
>
> **Açık kalan:** 1M JOIN maliyeti (sayım ~43,1 s; GROUP BY'lı JOIN ~6,36 s;
> WHERE'siz GROUP BY ~0,34 s) — sıradaki iş; `range_scan` 1M'de CSV'deki
> 595-653 ms `bench_fix2` DB'sinde tekrarlanmadı (p50 ~34 ms), düşük öncelikli
> açık not. P6'daki yapısal kalemler (`Tree.All` ~150 ms, `BuildSorted` 20-35 ms,
> `TVTableDb.Destroy` ~21-23 ms) ve P2 kök neden 2 / P3 recover hâlâ açık.
>
> ### REVİZYON 10 (2026-12-15, P6 kalan maliyet kalemleri turu sonrası son koşu)
>
> P3/P4'te açık kalan maliyet kalemleri (skiplist ~250 ms, `Tree.All` ~150 ms,
> `BuildSorted` 20-35 ms, `delete`/`tx_rollback` %10-16, `TVTableDb.Destroy`
> ~21-23 ms) ele alındı. **Kalıcı düzeltme (1 kalem):** `VDbParseInt` taşma
> denetimi her rakamda `div 10` (QWord bölme) yapıyordu; INT anahtarlı her
> indeks kıyaslamasında iki kez çalışıyordu. 18 haneye kadar denetimsiz
> birikim, 19+ hanede eski denetimli yol (davranış aynı; `sql_memory` CAST
> taşma testleri geçer). Ölçüm (profil B, 100k): update 707.910 → 657.852 µs
> (en iyi tekrar 594.978, -%16), delete 317.824 → 307.139 µs (en iyi 281.587,
> -%11); günün gürültüsü %20-50 bandında olduğundan yüzdeler yön göstergesi.
>
> **Denenip geri alınan (ölçümle reddedilen) iki tasarım:** toplu skiplist
> yeniden kurma (`FlushIdxSkipBulk`: update 820-1021k, delete 680-779k µs —
> regresyon; iz: `all=15 keep=31 new=94 sort=78 merge=47 load=31 ms`);
> `RebuildDiskIdxBulk` sıralı `dels` + `BuildSorted` `EncodeLeafSlice`
> (gürültü içinde kaldı, kazanç doğrulanamadı). İkisi de koddan tamamen geri
> alındı; geçici `VDB_P6TRACE` izi silindi (kalan tek değişiklik:
> `VDbParseInt` hızlı yolu ve kalıcı yorumu).
>
> **Kapatılmayan yapısal kalemler (dürüst sınır):** `Tree.All` ~150 ms (100k×3
> string çözme; ikili kopyalama tasarım değişikliği), `BuildSorted` 20-35 ms,
> `TVTableDb.Destroy` ~21-23 ms (`FMemIdx.Free` + `FreeIdxSkips`; arena/toplu
> serbest bırakma riskli tasarım işi). `delete`/`tx_rollback` farkı ölçüldü;
> `tx_rollback`'te ayrı regresyon kaynağı görülmedi (~12k µs, gürültü bandı).
>
> | Ölçü | Önceki (`gates_full17`) | Taze koşu (`gates_full18`) |
> |---|---:|---:|
> | Tanımlı kapı | 105 | **105** |
> | PASS kapı | 101 | **101** |
> | SKIP / FAIL / BUILD FAIL / MISSING | 4 / 0 / 0 / 0 | **4 / 0 / 0 / 0** |
> | Toplanan PASS kontrolü | 4.026 | **4.026** |
> | Toplanan SKIP alt testi | 13 | **13** |
> | NOT-RUN (kapı içi) | 15 | **15** |
> | Log | `build/s9/gates_full17.log` | `build/s9/gates_full18.log` |
>
> `gate_summary.csv` / `notrun_register.csv` `gate_summary15.py` ile tazelendi
> (`gates=105 gate_pass=101 gate_skip=4 gate_fail=0 checks_pass=4026
> checks_fail=0 checks_skip=13 notrun=15`). Regresyon: `reg_p4a` 20/0, 12/0,
> 17/0, 53/0; `p1a_reg` 11 kapı yeşil; `update_path` 55/0; `skill15_chk`
> 345/0; `pkagg` 14/0; `stale_idx` 22/0.
>
> ### REVİZYON 9 (2026-12-15, P5 bayat bellek indeksi düzeltmesi sonrası son koşu)
>
> P4 notundaki **"bayat bellek indeksi"** açık bulgusu kapatıldı. Ölçülen hata:
> aynı süreçte A oturumu indeksi ısıttıktan sonra B'nin commit'i A'nın oturum içi
> kopyasını geçersiz kılmıyordu → indeksli okuma **sessizce eksik satır**
> döndürüyordu (6000 satırlık tabloda `g=1008 → 0` / `g=8 → 600`; heap `1` / `599`).
> Kök neden: `TryGetIdxSource` ve `TryGetMemIndex` oturum içi kopyayı **hiçbir damga
> kontrolü yapmadan** döndürüyordu; damga/imza guard'ı yalnız disk yolunda
> (`DixStampOk`) vardı. Düzeltme: `FMemStamp` (IdxKey → `.gen` kapsam damgası);
> okuma yolunda damga karşılaştırılır, uyuşmazsa oturum içi kopyalar atılır ve disk
> yolu/yeniden inşa devreye girer; kendi commit'imizde damga `FlushDiskIdxOnCommit`
> + `RefreshMemIdxStamps` ile tazelenir.
>
> Regresyon turu **iki gerçek kusur** yakaladı ve ikisi de kapatıldı:
> (1) damga `ApplyOpsT` içinde her uygulamada siliniyordu → okuma her seferinde O(n)
> yeniden inşa ediyor, tek satır `ROLLBACK` p50 **0 → 78-94 ms** (`index_rollback`
> 53/0 → 52/1); damga artık korunur (yalnız dizi kopyası bayattır).
> (2) `AbortBatch` damgayı düşürüyordu → rollback doğruluğu bozuldu
> (`index_rollback` 45/8; R1/R2/R4/R6); `IdxUndoApply` başarılıysa heap tx öncesi
> durumdadır, yani damganın temsil ettiği durumdur → damga düşürülmez.
>
> | Ölçü | Önceki (`gates_full15`) | Taze koşu (`gates_full17`) |
> |---|---:|---:|
> | Tanımlı kapı | 104 | **105** |
> | PASS kapı | 100 | **101** |
> | SKIP kapı | 4 | **4** (aynı dördü) |
> | FAIL kapı | 0 | **0** |
> | BUILD FAIL / MISSING | 0 / 0 | **0 / 0** |
> | Toplanan PASS kontrolü | 4.004 | **4.026** |
> | Toplanan SKIP alt testi | 13 | **13** |
> | Log | `build/s9/gates_full15.log` | `build/s9/gates_full17.log`, `build/gates_full17/<gate>.run.log` |
>
> `gate_summary.csv` / `notrun_register.csv` makine ile tazelendi
> (`build/s9/gate_summary15.py`: `gates=105 gate_pass=101 gate_skip=4
> gate_fail=0 checks_pass=4026 checks_fail=0 checks_skip=13 notrun=15`).
> Doğru başlık artık: **105 tanımlı kapı → 101 PASS, 4 SKIP, 0 FAIL.** 101 + 4 = 105.
> Yeni kalıcı kapı `stale_idx` (22 kontrol, zamanlama eşiği yok) suite'in 105. kapısı;
> eski kod tabanında `c40fcd6` **14/8** kırmızı, düzeltmeyle **22/0**.
> Regresyon: `index_rollback` 53/0 (R9 p50 = 0 ms, 3.000 satırda da 0 ms),
> `update_path` 55/0 (P4 kazancı korunuyor), `write_path` 20/0, `bulk_insert` 12/0,
> `close_path` 17/0, `wal_recovery` 27/0, `multi_writer` 12/0, `sql_matrix` 61/0,
> `sql_differential` 33/0, `btree_integrity` 152/0, `page_integrity` 14/0,
> `wal_db_id` 12/0, `events_delivered` 81/0, `skill15_chk` 345/0, `pkagg_run` 14/0.
> P5 performans açısından nötrdür: sıcak yolda tek sözlük araması; maliyet yalnız
> yabancı commit sonrası **ilk** okumada kopyanın yeniden kurulmasıdır (kaçınılmaz).
> **Açık kalan (değişmedi):** skiplist uygulaması ~250 ms, `Tree.All` ~150 ms,
> `BuildSorted` 20-35 ms, `delete`/`tx_rollback` ~%10-16 farkı (ölçülmedi),
> P3 tablo yıkımı ~21-23 ms.
>
> ### REVİZYON 7 (2026-12-14, P3 kapanış yolu sonrası son koşu)
>
> P3 (`close` 88,5 ms) iki kalıcı düzeltmeyle ele alındı. Kök neden 1:
> `TVdbPageWal.Recover` döngüsü her karede `FStream.Size` okuyordu;
> `THandleStream.Size` her erişimde `FileSeek(0, soFromEnd)` yapar (ölçülen
> 1164 kare). Boy döngüden önce bir kez `scanEnd`'e alındı; semantik değişmedi
> (tarama sırasında dosya yalnız büyür, büyüme sonraki artımsal taramada
> görülür). Kök neden 2 (test altyapısı): altı kapının `function
> OpenEnv(...): TEnv;` yardımcısı FPC 3.2.4'te dönen managed record'un geçici
> kopyasını finalize etmiyordu → backend referansı süreç sonuna kadar canlı
> kalıyor, **kapanış hiç çalışmıyordu**; `procedure OpenEnv(..., out R: TEnv)`
> yapıldı. Bu testleri gevşetmedi, güçlendirdi. Yeni kalıcı kapı `close_path`
> (17 kontrol, zamanlama eşiği yok) eklendi ve 103 kapılık suite kendi kod
> tabanından yeniden derlenip koşuldu (`build/s9/gates_full14.sh`):
>
> | Ölçü | Önceki (`gates_full13`) | Taze koşu (`gates_full14`) |
> |---|---:|---:|
> | Tanımlı kapı | 102 | **103** |
> | PASS kapı | 98 | **99** |
> | SKIP kapı | 4 | **4** (aynı dördü) |
> | FAIL kapı | 0 | **0** |
> | BUILD FAIL / MISSING | 0 / 0 | **0 / 0** |
> | Toplanan PASS kontrolü | 3.930 | **3.947** |
> | Toplanan SKIP alt testi | 13 | **13** |
> | Log | `build/s9/gates_full13.log` | `build/s9/gates_full14.log`, `build/gates_full14/<gate>.run.log` |
>
> `gate_summary.csv` / `notrun_register.csv` makine ile tazelendi
> (`build/s9/gate_summary14.py`: `gates=103 gate_pass=99 gate_skip=4
> gate_fail=0 checks_pass=3947 checks_fail=0 checks_skip=13 notrun=15`).
> Doğru başlık artık: **103 tanımlı kapı → 99 PASS, 4 SKIP, 0 FAIL.** 99 + 4 = 103.
> Yeni kapı `close_path` suite içinde 17 PASS / 0 FAIL; `write_path` 20/0,
> `bulk_insert` 12/0.
>
> Gerçek bench (100k, `DurableOnFlush=0`): `close` **88.489 → 42.563 µs**
> (2,08x; SQLite 1.527 µs → hâlâ ~27,9x). Diğerleri: `bulk_1tx` 376.347,
> `index_lookup` 9.916, `subquery` 2.792.063, `upsert` 18.627.642 µs.
> Kapanışta WAL = 0 korunur (`WAL_AFTER_CLOSE=0`); checkpoint + WAL budama
> kaldırılmadı, ertelenmedi (tek dosya sözleşmesi, veri kaybı riski kabul
> edilmez).
> Regresyon: `p1a_reg` 11/11, `skill15_chk` 345/0, `pkagg_run` 14/0,
> `subquery_in` 15/0, `write_path` 20/0, `bulk_insert` 12/0, `close_path` 17/0.
> **Açık kalan:** tablo yıkımı ~21-23 ms (`FMemIdx` ~12-15 + `FreeIdxSkips`
> ~7-8; arena/toplu serbest bırakma ayrı tasarım işi), checkpoint `flush`
> ~8,7 ms ve `trunc` ~5,8 ms (gerçek G/Ç), recover kalan ~5,7 ms döngü gideri.
> Ayrıca P2 kök neden 2 (ikincil indekse toplu yazım ~68 µs/girdi) ve
> `update`/`delete` satır yolu açık.
>
> ### REVİZYON 6 (2026-12-14, P2 toplu yazma düzeltmesi sonrası son koşu)
>
> P2 (`bulk_insert` satır başına ~88 µs) kök neden 1 düzeltildi: teşhis defteri
> `VDbPageStore.LockLogOn` her `NoteL` çağrısında `GetEnvironmentVariable` +
> `Trim` yapıyordu (~18 µs × satır başına ~5 çağrı = ~90 µs/satır); değer artık
> süreç başına bir kez çözülüp önbelleğe alınıyor. Yan bulgu olarak `VDbDiskIdx`
> tampon dizilerindeki gizli O(N²) büyüme artımlı kapasiteye çevrildi. Yeni
> kalıcı kapı `bulk_insert` eklendi (12 kontrol, zamanlama eşiği yok) ve 102
> kapılık suite kendi kod tabanından yeniden derlenip koşuldu
> (`build/s9/gates_full13.sh`):
>
> | Ölçü | Önceki (`gates_full12`) | Taze koşu (`gates_full13`) |
> |---|---:|---:|
> | Tanımlı kapı | 101 | **102** |
> | PASS kapı | 97 | **98** |
> | SKIP kapı | 4 | **4** (aynı dördü) |
> | FAIL kapı | 0 | **0** |
> | BUILD FAIL / MISSING | 0 / 0 | **0 / 0** |
> | Toplanan PASS kontrolü | 3.918 | **3.930** |
> | Toplanan SKIP alt testi | 13 | **13** |
> | Log | `build/s9/gates_full12.log` | `build/s9/gates_full13.log`, `build/gates_full13/<gate>.run.log` |
>
> `gate_summary.csv` / `notrun_register.csv` makine ile tazelendi
> (`build/s9/gate_summary13.py`: `gates=102 gate_pass=98 gate_skip=4 gate_fail=0
> checks_pass=3930 checks_fail=0 checks_skip=13 notrun=15`).
> Doğru başlık artık: **102 tanımlı kapı → 98 PASS, 4 SKIP, 0 FAIL.** 98 + 4 = 102.
> Yeni kapı `bulk_insert` suite içinde 12 PASS / 0 FAIL; `write_path` yine
> 20 PASS / 0 FAIL. Gerçek bench'te (100k, tek tx) `bulk_insert`
> 8.908.408 → **518.744 µs** (17,2x; SQLite 59.364 µs → 8,7x),
> `single_insert` 97.618 → **22.875 µs**, `point_lookup` 143.200 → **19.186 µs**
> (okuma yolu da aynı defter maliyetini taşıyordu), `tx_commit` 46.795 → 28.380 µs,
> `tx_rollback` 31.859 → **9.812 µs**.
> Regresyon: `p1a_reg` 11/11 (index_rollback yazar çevrimi 200→2000; yazma yolu
> hızlandığı için eski 200 çevrim okuyucuya 5 örnek bırakmıyordu — gevşetme
> değil, yazara daha çok iş), `skill15_chk` 345/0, `pkagg_run` 14/0,
> `subquery_in` 15/0, `write_path` 20/0, `bulk_insert` 12/0.
> **Açık kalan:** P2 kök neden 2 (ikincil indekse toplu yazım, girdi başına
> ~68 µs — toplu birleştirme/sıfırdan ağaç inşası ayrı tasarım işi), P3 (close
> 88,5 ms), `update`/`delete` satır yolu. Hiçbiri bu koşuda kapanmadı.
>
> ### REVİZYON 5 (2026-12-14, yazma yolu sonrası son koşu)
>
> Yazma yolu düzeltmeleri (W-2 `CommitBatch` fsync sözleşmesi, W-3 indeks meta
> okumasının açık akıştan yapılması, W-1 disk indeks `SyncOnCommit`, W-4 ikincil
> indeks damga doğrulaması — ayrıntı `OPEN_ISSUES.md` §P1-E) ve kalıcı kapı
> `write_path` eklendikten sonra 101 kapılık suite **kendi kod tabanından**
> yeniden derlenip koşuldu (`gates_full12.sh`):
>
> | Ölçü | Önceki (`gates_full11`) | Taze koşu (`gates_full12`) |
> |---|---:|---:|
> | Tanımlı kapı | 100 | **101** |
> | PASS kapı | 96 | **97** |
> | SKIP kapı | 4 | **4** (aynı dördü) |
> | FAIL kapı | 0 | **0** |
> | BUILD FAIL / MISSING | 0 / 0 | **0 / 0** |
> | Toplanan PASS kontrolü | 3.897 | **3.918** |
> | Toplanan SKIP alt testi | 11 | **13** |
> | Log | `build/s9/gates_full11.log` | `build/s9/gates_full12.log`, `build/gates_full12/<gate>.run.log` |
>
> `gate_summary.csv` / `notrun_register.csv` makine ile tazelendi
> (`build/s9/gate_summary12.py`: `gates=101 gate_pass=97 gate_skip=4 gate_fail=0
> checks_pass=3918 checks_fail=0 checks_skip=13 notrun=15`).
> Doğru başlık artık: **101 tanımlı kapı → 97 PASS, 4 SKIP, 0 FAIL.** 97 + 4 = 101.
> Yeni kapı `write_path` suite içinde 20 PASS / 0 FAIL (zamanlama eşiği yok;
> fsync ve meta-peek **sayacı** ile deterministik). Gerçek bench'te `tx_commit`
> p50 7.044 µs → **841 µs** (8,4x), `single_insert` 819 → 483 µs.
> W-4 ayrıca **gerçek bir doğruluk hatası** kapattı: iki oturum arka arkaya commit
> ettiğinde ikincil indeksten okuyan sorgu sessizce eksik sonuç döndürüyordu.
> `bulk_insert` (P2) ve `close` (P3) kapanmadı.
>
> ### REVİZYON 4 (2026-12-13, P1-B sonrası son koşu)
>
> P1-B (`IN (SELECT ...)` ilgisiz alt sorgusunun her dış satırda yeniden koşması
> ve INT kolonlarda O(N×M) çizgisel tarama) düzeltildikten ve kalıcı kapı
> `subquery_in` eklendikten sonra 100 kapılık suite **kendi kod tabanından**
> yeniden derlenip koşuldu (`gates_full11.sh`):
>
> | Ölçü | Önceki (`gates_full10`) | Taze koşu (`gates_full11`) |
> |---|---:|---:|
> | Tanımlı kapı | 99 | **100** |
> | PASS kapı | 95 | **96** |
> | SKIP kapı | 4 | **4** (aynı dördü) |
> | FAIL kapı | 0 | **0** |
> | BUILD FAIL / MISSING | 0 / 0 | **0 / 0** |
> | Toplanan PASS kontrolü | 3.882 | **3.897** |
> | Toplanan SKIP alt testi | 11 | **11** |
> | NOT-RUN (kapı içi) | 7 | **7** |
> | Log | `build/s9/gates_full10.log` | `build/s9/gates_full11.log`, `build/gates_full11/<gate>.run.log` |
>
> `gate_summary.csv` / `notrun_register.csv` makine ile tazelendi
> (`build/s9/gate_summary11.py`: `gates=100 gate_pass=96 gate_skip=4 gate_fail=0
> checks_pass=3897 checks_fail=0 checks_skip=11 notrun=7`).
> Doğru başlık artık: **100 tanımlı kapı → 96 PASS, 4 SKIP, 0 FAIL.** 96 + 4 = 100.
> Yeni kapı `subquery_in` suite içinde 15 PASS / 0 FAIL; `pk_index_agg` 14 PASS / 0 FAIL.
> Zamanlama sınırı notu (A4/A6b) geçerliliğini koruyor.

> ### REVİZYON 3 (2026-12-13, P1-D/2 sonrası son koşu)
>
> P1-D/2 (PK dilimi kararını maliyet karşılaştırmasına çeviren `VdbPkIndexBeatsStream`
> + `VdbPkSliceFromWhere`) sonrası 99 kapılık suite **kendi kod tabanından** yeniden
> derlenip koşuldu (`gates_full10.sh`). Sonuç değişmedi: **99 kapı → 95 PASS, 4 SKIP,
> 0 FAIL, 0 BUILD FAIL, 0 MISSING**; toplanan 3.882 PASS / 0 FAIL / 11 SKIP, 7 NOT-RUN.
> `gate_summary.csv` + `notrun_register.csv` `build/s9/gate_summary10.py` ile tazelendi
> (aynı sayılar). Tek fark: `pk_index_agg`'ın A4/A6b zamanlama kontrolleri sınırdadır;
> suite derlemesiyle aynı anda koşarsa yanlış kırmızı üretir (bkz `OPEN_ISSUES.md`
> P1-D/2 "Kalan (e)"). Boş makinede kapı 14 PASS / 0 FAIL.

---

## 1. Zorunlu alanlar (§15)

| Alan | Değer |
|---|---|
| Commit | `daa990a34168410d379599a9b272ac349e332644` |
| Sürüm | VDB V3, format v5, API 1.2 |
| İşletim sistemi | Windows 11 Home Single Language 10.0.26300 (build 26300) |
| CPU | AMD Ryzen 7 7730U — 8 çekirdek / 16 mantıksal |
| RAM | 15,34 GB |
| Disk | WD PC SN740 NVMe SSD; D: 228,59 GB (197,49 GB boş) |
| FPC | 3.2.4, `i386-win32` (32-bit) |
| Derleme seçenekleri | `-MObjFPC -Scghi -O1 -g -l -vewnhibq` |
| Test komutu | `tests/run_gates.sh` |
| Başlangıç | 2026-12-12 22:36:53 |
| Bitiş | 2026-12-12 23:01:32 |
| Test süresi | 24 dk 39 sn |
| PASS | **91 kapı** |
| FAIL | **0** |
| SKIP | **4 kapı** |
| NOT-RUN | 7 (kapı içi alt test) + 10 (kapı dışı, `notrun_register.csv`) |
| Log dosyası | `build/s9/gates_full7.log`, `build/gates_full7/<gate>.run.log` |
| Makine-okunur özet | `docs/finalization/gate_summary.csv`, `docs/finalization/notrun_register.csv` |
| Hata açıklaması | Kapı süitinde **hiç FAIL yok**; açık hatalar kapı dışında: `OPEN_ISSUES.md` P1-A…P3 |

---

## 2. Kapı muhasebesi — bu raporun çekirdeği

Bu bölümdeki her sayı `build/s9/gates_full7.log` ve `build/gates_full7/` dizininden
**makine ile** sayıldı; hiçbiri elle yazılmadı.

| Ölçü | Değer | Kaynak |
|---|---:|---|
| `run_gates.sh` içindeki `run_gate` çağrısı | 96 satır / **95 benzersiz kapı** | `build/s9/count_gates.py` |
| Koşan kapı | **91** | `gates_full7.log` satır 191: `KOSAN KAPI: 91` |
| `PASS ` satırı | **91** | log satır başı sayımı |
| `SKIP` satırı | **4** | log satır başı sayımı |
| `FAIL` satırı | **0** | log satır başı sayımı |
| Süit geneli | `SONUC: PASS` | `gates_full7.log` satır 192 |
| `*.run.log` dosyası | **93** | `build/gates_full7/` |
| `gate_summary.csv` satırı | **93** | üretilen CSV |
| Toplanan PASS kontrolü | **3.723** | `gate_summary.csv` toplamı |
| Toplanan SKIP alt testi | **14** | `gate_summary.csv` toplamı |
| Toplanan NOT-RUN | **7** | `gate_summary.csv` toplamı |

**Doğru başlık: 95 tanımlı kapı → 91 PASS, 4 SKIP, 0 FAIL.**
"91/91 PASS" ifadesi **yanlıştır**; 4 kapı hiç koşmadı.

### 2.1 Koşmayan 4 kapı ve gerekçeleri

| Kapı | Durum | Gerekçe (logdan) | Log |
|---|---|---|---|
| `pg_client_matrix` | SKIP | "hiçbir gerçek istemci bulunamadı" (`psql`/`libpq` yok); kapı içinde 1 PASS, 6 SKIP | `build/gates_full7/pg_client_matrix/SKIP_REASON.txt` |
| `fixtures_openssl` | SKIP | `VDB_CRYPTO_DLL` yok → OpenSSL fikstürü üretilemedi | `gates_full7.log:187` |
| `selftest_openssl` | SKIP | aynı sebep (OpenSSL kütüphanesi yok) | `gates_full7.log:188` |
| `tls_client` | SKIP | `ATLANDI: OpenSSL yuklenemedi: libcrypto.3.dylib yuklenemedi` | `build/gates_full7/tls_client.run.log` |

Bu dördü **PASS sayılmadı**. Etkisi: TLS yolu ve canlı PostgreSQL istemci uyumu
bu turda **doğrulanmadı** (bkz. `SECURITY_REPORT.md` §2).

### 2.2 NOT-RUN (7) — kapı içi alt testler

`gate_summary.csv` → `notrun` kolonu:

| Kapı | NOT-RUN | Ne koşmadı |
|---|---:|---|
| `soak` | 3 | 1h / 6h / 24h uzun soak (yalnız 25 sn kısa soak) |
| `sql_differential` | 1 | canlı PostgreSQL karşılaştırması (`--pg=` verilmedi) |
| `tls_client` | 1 | TLS istemcisi hiç koşmadı |
| `network_limits` | 1 | NL15/NL22/NL23 TLS alt testleri |
| `crypto_kat` | 1 | sayfa zarfı için resmî RFC/NIST vektörü |

### 2.3 NOT-RUN (10) — kapı dışı, `notrun_register.csv`

`platform_91_gates_win322`, `platform_91_gates_wsl322`, `platform_x86_64_win64`,
`platform_arm_macos_bsd`, `platform_linux32_bigendian`, `bench_10m`,
`bench_subquery_upsert_1m`, `tls_replication`, `soak_long_1h_6h_24h`, `asan_valgrind`.

---

## 3. §15'in istediği 12 belge

| # | Belge | Durum |
|---:|---|---|
| 1 | `FINAL_AUDIT_REPORT.md` | **bu dosya** |
| 2 | `SQLITE_BENCHMARK_REPORT.md` | tamam |
| 3 | `BENCHMARK_RESULTS.csv` | tamam (304 satır) |
| 4 | `SOAK_TEST_REPORT.md` | tamam (kısa soak; uzun soak NOT-RUN) |
| 5 | `CRASH_RECOVERY_REPORT.md` | tamam |
| 6 | `BACKUP_RESTORE_REPORT.md` | tamam |
| 7 | `CONCURRENCY_REPORT.md` | tamam |
| 8 | `SQL_CORRECTNESS_REPORT.md` | tamam |
| 9 | `SECURITY_REPORT.md` | tamam (TLS doğrulanmadı) |
| 10 | `PLATFORM_VALIDATION_REPORT.md` | tamam (kapı süiti tek derleyicide) |
| 11 | `OPEN_ISSUES.md` | tamam (P1-A…P3) |
| 12 | `PRODUCTION_READINESS.md` | tamam |

Ek makine-okunur dosyalar: `gate_summary.csv` (93 kapı), `notrun_register.csv` (10 kayıt).

---

## 4. Ne doğrulandı (kanıtlı)

| Alan | Kanıt |
|---|---|
| Kapı süiti | 95 kapı, 91 PASS, 0 FAIL, 24 dk 39 sn |
| SQL doğruluğu | 21 kapı, 1.100 PASS; 4 belgelenmiş PostgreSQL farkı (açık hata, sessiz yanlış sonuç yok) |
| Bütünlük / kurtarma | `crash_points` 36 (11 öldürme noktası, yarım işlem yok), `btree_integrity` 152, `wal_recovery` 27 |
| Yedek / geri yükleme | 31 PASS; bozuk/kesik/yabancı yedek reddediliyor, **başarısız restore hedefi bozmuyor**; artımlı yedek 0/1 sayfa |
| Eşzamanlılık | 13 kapı 709 PASS; iki yazıcı WAL LSN `[18…29]` kesin artış |
| Replikasyon | `repl_v3` 268 PASS / 0 NOTRUN; `repl_security` 18 PASS (şifresiz gönderici reddedildi) |
| Kriptografi | `crypto_kat` 155 PASS (SHA-256 FIPS, HMAC RFC 4231, AES-256-GCM NIST CAVP) |
| Format uyumluluğu | v5 güncel; v3/v4 okunur; v2/v6+ reddedilir (28 PASS) |
| Ölçek | 1M satır iki motorda koştu; depolama %0,27 fark |

## 5. Ne doğrulanmadı (dürüst liste)

| Konu | Durum | Nerede |
|---|---|---|
| TLS (el sıkışma, sertifika, son tarihler) | **DOĞRULANMADI** — OpenSSL yüklenemedi | `SECURITY_REPORT.md` §2 |
| TLS'li replikasyon | **DOĞRULANMADI** | `SECURITY_REPORT.md` §7 |
| Canlı PostgreSQL istemci uyumu | **SKIP** — istemci yok | `pg_client_matrix` |
| Canlı PostgreSQL SQL karşılaştırması | **NOT-RUN** | `sql_differential` |
| 1h/6h/24h soak | **NOT-RUN** | `SOAK_TEST_REPORT.md` §1 |
| 10M satır | **NOT-RUN** — 32-bit adres alanı, 1M kanıtıyla gerekçeli | `SQLITE_BENCHMARK_REPORT.md` §9 |
| 95 kapı süiti × Windows FPC 3.2.2 / WSL 3.2.2 | **NOT-RUN** — yalnız 3 temsili program × 3 derleyici | `PLATFORM_VALIDATION_REPORT.md` §2 |
| ASan / Valgrind bellek denetimi | **NOT-RUN** | `notrun_register.csv` |
| 1M'de eşzamanlı açılış | **FAIL üretti** (P1-C, veri kaybı yok) | `OPEN_ISSUES.md` |

## 6. Açık hatalar (kapı dışı, benchmark'ın bulduğu)

Kapı süiti 0 FAIL verdi; aşağıdakiler **benchmark ve ölçek denemelerinde** çıktı ve
AŞAMA 12'ye bırakıldı. Hiçbiri gizlenmedi.

| Kod | Sorun | Etki |
|---|---|---|
| P1-A | ROLLBACK ikincil indeksleri veriden yeniden kuruyor | 1M'de 2.046 s vs 645 µs |
| P1-B | `IN (SELECT …)` süperlineer; 100k'da `Out of memory` | sorgu tamamlanmıyor |
| P1-C | Eşzamanlı açılışta `WAL kimliği doğrulanamadı` (100 ms retry) | 1M + `durable=0`'da açılış hatası, veri kaybı yok |
| P1-D | JOIN / aralık / imleç akışı süperlineer | 1M'de 138 s / 12 s / 309 s (hipotez, profil çıkarılmadı) |
| P2 | `bulk_insert` satır başına ~88 µs | 1M toplu yükleme 133,7 s |
| P3 | Kapanış 7-57x yavaş | günlük kullanımda hissedilir |

## 7. Sonuç

**Kapı süiti temiz: 95 tanımlı kapı, 91 PASS, 4 SKIP, 0 FAIL.** Bütünlük, kurtarma,
yedek/geri yükleme, eşzamanlılık ve SQL doğruluğu geniş biçimde kanıtlandı.

**Ancak "üretime hazır" denemez.** Gerekçeler `PRODUCTION_READINESS.md` §2'de:
TLS doğrulanmadı, 4 kapı koşmadı, P1-A…P1-D açık, uzun soak yok, 10M yok,
tam süit tek derleyicide koştu. Bu rapor bir **"durum tespiti"**dir, bir onay değildir.

---

## SKILL23 §0–§11 — Üretim Sertleştirme Turu Özeti (2026-12-17, HEAD `471bc068d3dff42ec4700bb74bd884c05956150b`)

> Yukarıdaki bölümler tarihsel kayıttır (eski HEAD/SHA, 95 kapılı süit, eski
> kararlar). Bu bölüm güncel turun durum tespitidir; eski içerik silinmemiştir.

### Turda değişen kaynak/testler (`1f5f671..471bc06`)

| Commit | Kapsam | Dosyalar | Kırmızı → yeşil kanıt |
|---|---|---|---|
| `3834f5a` | LoadSchema meşgul hatasını `ecSchemaCorrupt` ile maskeleme düzeltmesi | `VDbBackendV3.pas` (şema yükleme) | `schema_busy_retry` SB0–SB3 PASS |
| `bd22e6e` | `perf_baseline` mikrosaniye ölçüm (QPC / clock_gettime), `run_gates.sh` FPC_FLAGS + `crypto_fixtures/lib` temizliği | `tests/perf_baseline/perf_baseline.lpr`, `tests/run_gates.sh` | `perf_baseline` FAIL (GetTickCount64 ~15,6 ms kuantizasyon) → PASS; eşik 3,50 DEĞİŞMEDİ |
| `37148fb` | UNIX `clock_gettime` imzası `LongInt` | `tests/perf_baseline/perf_baseline.lpr` | Linux x86_64 derleme düzeltmesi; WSL süiti PASS |
| `471bc06` | Eşzamanlı ilk açılışta WAL 0-bayt yarışını retry ile kapatma + regresyon testi | `VDbPageWal.pas`, `tests/wal_open_race/wal_open_race.lpr` | Eski kod: A_1M_r2 S8 `WAL dosyasi cok kucuk (0 bayt)` (nadir, 8 koşuda 1); `wal_open_race` 12 thread×150 tur: 3 PASS, 0 FAIL |

`IVdbBackend` arayüzüne metot eklenmedi. Test eşikleri gevşetilmedi; SKIP/NOT-RUN
PASS sayılmadı.

### Gerçek hatalar ve kök nedenleri

1. **`perf_baseline` yanlış FAIL'i:** `GetTickCount64` Windows'ta ~15,6 ms
   çözünürlüklü; mikrosaniye ölçüm QPC/`clock_gettime`'a taşındı. Eşik değişmedi.
2. **`LoadSchema` meşgul hatası:** geçici kilit/meşgul hatası şema bozulması
   olarak maskeleniyordu; `ecSchemaBusy`/retry sınıflaması düzeltildi.
3. **WAL açılış yarışı:** iki süreç/thread aynı anda açılırken biri `.wal`
   dosyasını `fmCreate` ile oluşturup başlığı yazmadan diğeri `Open` edince
   `WAL dosyasi cok kucuk (0 bayt)` alıyordu. İlk denenen "Açık kilidini
   `AcquireWriteOpen` altına taşıma" yaklaşımı **DEADLOCK** üretti (WAL kimlik
   doğrulaması `.odb` meta sayfasını okur, Windows tam kilidi kendi okumasını
   engeller; 3 thread×3 tur 30 s, `yazar kilidi alinamadi`). Geri alındı.
   Gerçek düzeltme `TVdbPageWal.Open` içinde `FIdWaitMs` süresine kadar
   `Sleep(1)` + retry; dosya kısa/0 baytsa yeniden dene, süre dolunca başlığı
   yaz; boyut <4096 ise retry/raise.
4. **`bench_workloads` test hatası (test kodu):** FPC'de `for` sayacı `Int64`
   olunca `Ordinal expression expected`; sayaçlar `Integer` yapıldı.
5. **Benchmark script hatası (test kodu):** `bench_extra_run.sh` aynı dizinde
   kalan SQLite DB'si nedeniyle `table bench already exists` veriyordu; her
   tekrar öncesi dizin temizliği eklendi.

### Süit ve platform kanıtı (HEAD `471bc06`)

| Platform | Log | Sonuç |
|---|---|---|
| Windows FPC 3.2.4 i386 | `build/s9/gates_full27.log` | 112 kapı: 111 PASS, 1 SKIP (`pg_client_matrix`), 0 FAIL; 4318 kontrol PASS, 0 FAIL, 11 SKIP; `FULL_SUITE_RC=0` |
| Windows FPC 3.2.2 i386 | `build/s9/gates_win322.log` | 111 PASS, 1 SKIP, 0 FAIL; `FULL_SUITE_RC=0` |
| Win64 FPC 3.2.2 ppcx64 | `build/s9/gates_win64.log` | 111 PASS, 1 SKIP, 0 FAIL; `FULL_SUITE_RC=0` |
| WSL FPC 3.2.2 linux-x86_64 | `build/s9/gates_wsl3.log` | 108 PASS, 4 SKIP (`pg_client_matrix`, `interop_external`, `fixtures_openssl`, `selftest_openssl`), 0 FAIL; `FULL_SUITE_RC=0` |

Dört süit sırayla koşuldu (Windows ve WSL eşzamanlı değil — `tests/crypto_fixtures/lib`
paylaşımı). `gate_summary.csv` Windows 3.2.4 logundan yeniden üretildi: 112 satır
= `run_gates.sh` 112 kapısı; PASS+SKIP+FAIL = 112, NOT-RUN ayrı kayıtta.
Ayrıntı: `PLATFORM_VALIDATION_REPORT.md`, `gate_summary.csv`, `notrun_register.csv`.

### SKILL23 kapsam özeti

- **§2 Kanıt:** CSV'ler `gate_summary18.py` ile loglardan yeniden üretildi;
  `verify_csv.py` 112 satır / 111 PASS / 1 SKIP / 0 FAIL doğruladı.
- **§4 Soak:** 15 dk (`soak900g`, HEAD `3834f5a`) PASS; 1 saat soak bu turda
  koşuldu → `SOAK_TEST_REPORT.md` / `ACCELERATED_STABILITY_REPORT.md`. 6 saat ve
  24 saat **NOT-RUN**; "24 saat stabil" DENMEZ.
- **§5 Platform:** 4 platform + 32/64-bit denetimi (`build/s9/audit_32_64.md`);
  5k/100k/1M koşuldu; 2M/5M/10M **NOT-RUN**. 32-bit maksimum veri boyutu 64 GiB
  sayfa tavanı / pratikte adres alanı sınırı; 1M 397 MB RSS / 678 MB tepe.
- **§6 Bellek:** WSL Valgrind/heaptrc hedefleri → `SECURITY_REPORT.md`.
- **§7 Benchmark:** `bench_new` (5k/100k×5 tekrar, 1M×3 tekrar, A/B),
  `bench_extra`, `bench_workloads` → `SQLITE_BENCHMARK_REPORT.md` ve
  `PERFORMANCE_REGRESSION_RESULTS.md`. 10M **NOT-RUN**.
- **§8 Yapısal/perf:** `TVTableDb.Destroy`, arena, toplu UPDATE skiplist,
  range_scan kök nedeni, JOIN 1M/2M/kardinalite, hash join bellek sınırı, iptal
  → `OPEN_ISSUES.md` ve `PERFORMANCE_REGRESSION_RESULTS.md` (ölçülen/ölçülmeyen
  açıkça ayrıldı; optimizasyon iddiası yok).
- **§9 SQL/PG:** Gerçek PostgreSQL istemcisi yok → `pg_client_matrix` SKIP,
  `sql_differential` `pg=not-run`; 4 fark sınıflandırıldı →
  `SQL_CORRECTNESS_REPORT.md`.
- **§10–§11:** Karar matrisi ve nihai karar `PRODUCTION_READINESS.md`; 12
  teslimat aşağıda doğrulandı.

### §11 Teslimat doğrulaması

| # | Teslimat | Durum / dosya |
|---|---|---|
| 1 | Kaynak değişiklikleri listesi | Bu bölüm tablosu + `git log 1f5f671..471bc06` |
| 2 | Bulunan gerçek hatalar + kök nedenler | Bu bölüm §"Gerçek hatalar"; `FAILED_DELETE...` vb. tarihsel |
| 3 | Kırmızı/yeşil test kanıtları | `wal_open_race/run.log`, `run_gates.sh` logları, `bench_*` çıktıları |
| 4 | Güncel `gate_summary.csv` | 112 satır, 111 PASS / 1 SKIP / 0 FAIL |
| 5 | Güncel `notrun_register.csv` | Platform/Dil ortamı + 6h/24h + 10M + PG + 1M subquery/upsert |
| 6 | `PRODUCTION_READINESS.md` | Karar matrisi + tek karar (bu tur bölümü) |
| 7 | `FINAL_AUDIT_REPORT.md` | Bu bölüm |
| 8 | `SECURITY_REPORT.md` | TLS/ağ + bellek denetimi bölümü |
| 9 | `SOAK_TEST_REPORT.md` | 15 dk + 1 saat soak bölümü |
| 10 | `PLATFORM_VALIDATION_REPORT.md` | 4 platform + 32/64 bölümü |
| 11 | `SQLITE_BENCHMARK_REPORT.md` | Güncel benchmark bölümü |
| 12 | Son release karar matrisi | `PRODUCTION_READINESS.md` §"Karar Matrisi" |

**Bu rapor bir onay değildir.** Eksikler (gerçek PostgreSQL, 6h/24h soak, 2M/5M/10M,
32/64 latent taşmalar, performans farkları) `OPEN_ISSUES.md` ve
`PRODUCTION_READINESS.md`'de açıktır.
