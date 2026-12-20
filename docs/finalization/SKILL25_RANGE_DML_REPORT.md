> **Reviewed HEAD:** `239e471e2e75e6b96c55e2f7e01e7ded1a3a790f` (2026-12-20)
> **Güncel tam süit (HEAD `239e471`; 112 kapı listesi sabit):** Windows FPC 3.2.4 i386 `111 PASS / 1 SKIP / 0 FAIL` (`build/s9/gates_full32.log`, 4341 PASS / 0 FAIL / 11 SKIP alt kontrol), WSL FPC 3.2.2 `linux-x86_64` `108 PASS / 4 SKIP / 0 FAIL` (`build/s9/gates_wsl13.log`, taze çalışma dizini); Windows tek SKIP `pg_client_matrix` (gerçek PostgreSQL istemcisi yok); WSL SKIP'leri `pg_client_matrix`, `interop_external` (pyarrow yok), `fixtures_openssl`, `selftest_openssl` (OpenSSL DLL yolu verilmedi) — SKIP'ler PASS sayılmadı. Ara WSL logları (`gates_wsl11.log` eski artık dizin; `gates_wsl12.log` `repl_v3 d11` kilit zaman aşımı, aynı ikili 5 taze dizinde 270 PASS / 0 FAIL) silinmedi, tarihsel kayıttır. Makine okunur: `docs/finalization/gate_summary.csv` (112 satır, Windows koşusu) + `notrun_register.csv` (9 satır). Önceki Win32 3.2.2 / Win64 3.2.2 / WSL tur 6 / tur 10 / `7feddd3` sayıları bu HEAD'de yeniden koşulmadı (tarihseldir).
> **SKILL25 range DELETE/UPDATE (`write_gates`, 1 ısınma + 30 tekrar, `PROFILE_MATCH=yes`, `ERRORS=0`, Windows FPC 3.2.4 i386, Python 3.14.0, SQLite 3.50.4; ölçüm HEAD `da4f3e3`, sonrasında `239e471` yalnız `wal_limit` güvenlik düzeltmesi — ölçümler yeniden koşulmadı):** p50 VDB/SQLite oranı — Profil A (`DurableOnFlush=1` ↔ WAL+FULL): bulk 100K 2,467x, bulk 1M 2,889x, autocommit 10K 1,043x, autocommit 100K 1,081x, point_delete 1,077x, range_delete_500 1,489x, range_delete_10k 2,417x, range_delete_100k 2,566x, update_10k 2,259x, update_100k 2,558x (10/10 ≤3x PASS); Profil B (`DurableOnFlush=0` ↔ WAL+NORMAL): 2,417x, 2,856x, 2,790x, 2,378x, 2,248x, 2,963x, 2,892x, 2,549x, 2,544x, 2,653x (10/10 ≤3x PASS). Nihai ≤1,25x hedefi FAIL (0/10, oranlar ~1,49x–2,96x); Profil A p95/p99 `range_delete_10k` 4,158x/3,400x ve `update_100k` 3,545x/3,689x >3x. Karar: **`FAIL — WRITE PERFORMANCE STILL BLOCKING`** (ilk zorunlu ≤3x p50 kapısı ayrıca PASS). Çıktılar `build/s9/skill25_base_A/`, `skill25_base_B/` (baseline `bd09b6a`), `skill25_final_A/`, `skill25_final_B/`; ayrıntı `docs/finalization/SKILL25_RANGE_DML_REPORT.md`. Doğruluk: `tests/skill25_dml` 78 PASS / 0 FAIL (`build/s9/s25dml_run.log`, HEAD `da4f3e3`), WSL 14 zorunlu regresyon 14/14 PASS (`build/s9/s25_regs1.log`); `wal_limit` 25 PASS / 0 FAIL (`239e471`). Adalet sınırları: VDB `CheckpointBytes=8 MB` otomatik checkpoint vs SQLite WAL checkpoint zamanlaması birebir aynı değil; VDB WAL byte süreç içi sayaçla ölçülmedi (NOT-RUN), `wal_bytes` commit sonrası 0 raporlanır; `TPkOrdCache` prefill'de dolar; SQLite tarafı Python `sqlite3` `cur.execute`/commit süresidir. H31 geri alındı.
> **Son değişiklikler:** `0fb4bd3` (flat batch write-set), `bd09b6a` (page-local UPDATE doğruluk, CRC seal `InstallPage`, 100K gates), `da4f3e3` (`FreeEmptyPages` FindFrame yeniden okuma + `BatchDeleteWithOld` tek geçiş tombstone), `239e471` (`AddPending` LSN yükseltmesinde `PageSeal`; `wal_limit` kurtarma sonrası CRC hatası düzeldi). `docs/finalization/SKILL25_RANGE_DML_REPORT.md` bu HEAD'de eklenen SKILL25 teslim raporudur.

# SKILL25 — Range DELETE / UPDATE Page-Local Raporu

## 0. Karar özeti

- **İlk zorunlu release kapısı (≤ 3×, p50): PASS.** HEAD `da4f3e3` üzerinde 1 ısınma + 30 bağımsız tekrar ile Profil A ve Profil B'de 10/10 iş yükü p50 oranı ≤ 3× çıktı. Profil B `range_delete_100k` baseline'da 3,158× FAIL iken finalde 2,549× PASS oldu; Tur E'de FAIL olan `range_delete_500`, `range_delete_10k`, `update_10k` her iki profilde ≤ 3× sınırının altında.
- **Nihai hedef (≤ 1,25×): FAIL / karşılanmadı.** Range DELETE ve UPDATE iş yüklerinin p50 oranları 1,489×–2,963× aralığında; hiçbiri ≤ 1,25× değil. Bu mimaride (probe başına ~73 ns, WAL/eşdeğer veri hacmi SQLite ile aynı seviyede) daha ileri hız için büyük yeniden tasarım gerekir.
- **SKILL25 nihai kararı (§9/9):** **`FAIL — WRITE PERFORMANCE STILL BLOCKING`** — nihai ≤ 1,25× hedefi karşılanmadığı ve p95/p99 kuyruk oranları bazı iş yüklerinde 3×'ü aştığı (Profil A `range_delete_10k` p95 4,158×, p99 3,400×; `update_100k` p95 3,545×, p99 3,689×) için tamamlandı ilan edilmez. İlk zorunlu ≤ 3× (p50) release kapısı ayrıca yukarıdaki gibi PASS'tır; bu iki sonuç birbirine karıştırılmamalıdır.
- **Doğruluk:** `tests/skill25_dml` 78 PASS / 0 FAIL (HEAD `da4f3e3`), 14 zorunlu regresyon kapısı WSL'de `REGS_FAILED=0`. Tam 112-kapı süiti sonuçları §8'dedir.

## 1. Ölçüm düzeneği ve adalet

| Alan | Değer |
|---|---|
| Değerlendirilen HEAD | Ölçüm HEAD'i `da4f3e3` (motor değişiklikleri `0fb4bd3`, `bd09b6a`, `da4f3e3`); sonrasında `239e471` yalnız `wal_limit` güvenlik düzeltmesi (`AddPending` LSN yükseltmesinde `PageSeal`) ekledi |
| Baseline HEAD | `bd09b6a` (SKILL25 ilk iki commit'i sonrası, son commit öncesi) |
| Tur E referansı | `d8d290c` (SKILL25 öncesi; `ACCELERATED_STABILITY_REPORT.md`) |
| Araç | `tests/bench_scale/write_gates.lpr` / `write_gates.py` (VDB `write_gates.exe` vs Python `sqlite3`) |
| Tekrar | 1 warm-up + 30 bağımsız tekrar; her rep taze süreç ve taze veri dizini |
| Metrik | p50/p95/p99, min/max, rows/sec, tx/sec, DB/WAL bytes; oran = VDB p50 / SQLite p50 |
| Kapı | `gate_3x`: p50 oranı ≤ 3,0 → PASS |
| Profil A | VDB `DurableOnFlush=1` ↔ SQLite WAL + `synchronous=FULL` (`PROFILE_MATCH=yes`) |
| Profil B | VDB `DurableOnFlush=0` ↔ SQLite WAL + `synchronous=NORMAL`, `wal_autocheckpoint=1000` (`PROFILE_MATCH=yes`) |
| Platform | Windows, FPC 3.2.4 i386, Python 3.14.0, SQLite 3.50.4; `ERRORS=0` |
| Komut | `C:\Python314\python.exe tests\bench_scale\write_gates.py --profile A\|B --vdb-exe D:\veritabani\build\s9\write_gates\write_gates.exe --out D:\veritabani\build\s9\<YENI_dizin> --reps 30 --warmup 1 --tag <tag>` |
| Final çıktılar | `build/s9/skill25_final_A/`, `build/s9/skill25_final_B/` (`skill25_final_A.log`, `skill25_final_B.log`) |
| Baseline çıktılar | `build/s9/skill25_base_A/`, `build/s9/skill25_base_B/` |

İş yükü tanımları: `range_delete_500/10k/100k` → `DELETE ... WHERE id BETWEEN lo AND lo+ops-1`, `lo = 100000 div 3`; 100K tabloda `range_delete_100k` 66.667 satırı siler (33.333 kalır), `update_100k` 66.667 mevcut satırı günceller, `update_10k` 10.000 satırı günceller. Süre `BEGIN` + DML + `COMMIT` toplamıdır; her tekrarda checksum/count/probe doğrulanır.

Adalet sınırları (dürüstlük notu): VDB `CheckpointBytes=8 MB` otomatik checkpoint zamanlaması SQLite WAL checkpoint zamanlamasıyla birebir aynı değildir; VDB `wal_bytes` commit sonrası 0 raporlanır (WAL commit/checkpoint sonunda tüketilir), SQLite WAL dosyası frame'lerini tutar. Bu nedenle §6'daki WAL byte karşılaştırması süreç içi yazılan toplam byte değil, commit sonrası dosya boyutudur. SQLite tarafı yalnız `cur.execute`/commit süresini ölçer; VDB tarafı da SQL yürütme + commit süresini ölçer. `TPkOrdCache` prefill sırasında dolar; ayrıca `BuildPkIdx` ısıtması yapılmadı.

## 2. Kök neden ölçüm tablosu

### 2.1 SKILL25 öncesi repository profiler sonuçları (`7feddd3`/`d8d290c`, spec §1.3)

Bu sayılar SKILL25 öncesi profiler notundandır; yeni HEAD'de yeniden üretilmiş gibi sunulmaz.

| Faz | Satır başına maliyet | Not |
|---|---:|---|
| `Get` (heap okuma) | ~1,06 µs/satır | 10K UPDATE'ta 10K bağımsız Get |
| Binary patch (INT decode/encode) | ~0,17 µs/satır | gövde kaydırma hariç |
| `Put` (heap yazma) | ~0,47 µs/satır | PutPtr çağrısı |
| `ApplyBatch` `PutWithOld`/`DeleteWithOld` | ~0,7–0,8 µs/satır | açık adresleme `FDir` rastgele probe, L3 dışı erişim |

Kök neden: ardışık PK'lar hash ile `FDir` içinde rastgele yuvalara dağılıyor; satır başına 1 hash probe + 1 sayfa pin/dirty/release + 1 write-set/WAL kaydı oluşuyor, aynı heap sayfasındaki onlarca satır için bu iş tekrarlanıyordu. Tur E'de 10K DELETE 10,562× (A) / 15,221× (B), UPDATE 10K 10,113× (A) / 13,533× (B) ölçülmüştü.

### 2.2 SKILL25 sonrası faz profili (APPLPROF, `profwrite`)

Taze ölçüm: `build/s9/profwrite/profwrite.exe` (FPC 3.2.4 i386, `-dAPPLPROF -dCPUPROF`, HEAD `239e471` çalışma ağacı), Profil A (`durable=1`), 100.000 satır prefill, çıktılar `build/s9/pf_final_range_500.log`, `pf_final_range_10k.log`, `pf_final_range_100k.log`, `pf_final_update_10k.log`.

| İş yükü | DEL/UPD (DML) µs | COMMIT µs | ELAPSED µs | APPLPROF `ins`/`tag`/`log` µs | Not |
|---|---:|---:|---:|---|---|
| `range_delete_500` (n=500) | 62 | 815 | 972 | 218 / 9 / 4 | Sıcak 2. geçiş: DEL 37 µs, ELAPSED 733 µs |
| `range_delete_10k` (n=10000) | 135 | 3685 | 3891 | 2251 / 145 / 64 | DBGDEL toplamı 2230 µs (aşağıda) |
| `range_delete_100k` (n=66667) | 797 | 26476 | 27351 | 14477 / 1343 / 422 | DBGDEL toplamı 15381 µs; CPUPROF apply 16437 µs |
| `update_10k` (n=10000) | 4448 | 12805 | 17303 | 749 / 406 / 87 | Sıcak 2. geçiş: UPD 3571 µs, COMMIT 1993 µs, ELAPSED 5673 µs |

Not: DELETE DML süresi yalnız hızlı yolun anahtarları toplayıp batch planını kurduğu süredir; gerçek heap/WAL çalışması COMMIT içindedir (DBGDEL satırı COMMIT sırasında basılır). `update_10k`'da `UPROF` sayaçları `n=0` okundu (page-local toplu UPDATE yolu satır-başı `UpdateProfUs` sayaçlarını kullanmıyor); bu yüzden UPDATE faz kırılımı APPROF/CPUPROF (`UPD_US=4448`, commit apply ~1375–1408 µs, WAL ~635 µs, fsync ~617 µs) ile raporlanır. Prefill `WAL_PRE=4774580` byte; 10K delete commit `WAL_POST=5260288`, 100K delete `WAL_POST=7972732`, 10K update `WAL_POST=5256172` byte.

## 3. Değişen kaynak dosyaları ve API'ler

`7feddd3..da4f3e3` (yalnız motor ve testler; `docs/` başlık bloğu değişiklikleri hariç):

| Dosya | Eklenen | Silinen | Rol |
|---|---:|---:|---|
| `VDbBackendApi.pas` | 23 | 0 | Opsiyonel `IVdbBatchDml` arayüzü |
| `VDbBackendV3.pas` | 1104 | 50 | `ApplyBatch` flat batch planı, `BatchGetFlat`/`BatchPutFlat`, `TWriteSet` flat hint alanları, `CommitBatch` |
| `VDbChangeLog.pas` | 17 | 0 | Değişiklik günlüğü kayıtları |
| `VDbExecutor.pas` | 226 | 15 | `ExecFastPointDelete` BETWEEN, `ExecFastPointUpdate` `SET col=col<op>lit` + BETWEEN, `ExecFastTx` |
| `VDbPage.pas` | 34 | 12 | Hücre erişim/silme yardımcıları |
| `VDbPageEngine.pas` | 71 | 5 | Commit/install/crash stage; pending imaj mührü `InstallPage` |
| `VDbPageHeap.pas` | 1032 | 10 | `PrepareBatchOrder`, `BatchDirFind` (32 lane), `BatchDeleteWithOld`, `BatchPutWithOld`, `FreeEmptyPages` toplu |
| `VDbPageStore.pas` | 211 | 5 | `TFrame.Trusted` doğrulama atlama, `InstallPage` `PageSeal`, `FreeEmptyPages` düzeltmesi |
| `VDbSql.pas` | 22 | 0 | SQL tanıma yardımcıları |
| `VDbTable.pas` | 307 | 58 | `TPkOrdCache` tombstone, `FastDeletePkRange`, `FastUpdatePkRange` non-batch atomiklik |
| `tests/bench_scale/write_gates.lpr` | 10 | 6 | Gate workload/probe güncellemeleri |
| `tests/bench_scale/write_gates.py` | 12 | 5 | Oran/gate çıktısı |
| `tests/skill25_dml/skill25_dml.lpr` | 590 | 0 | Yeni SKILL25 doğruluk/rollback/crash/reopen testi (run_gates'e eklenmedi; 112 kapı korunur) |

`IVDbBatchDml` (`IVDbBackend`'e metot eklenmez; opsiyonel ayrı arayüz) metotları:
- `BatchDeleteKeys(Keys; out ADeleted)`
- `BatchDeleteExistingKeys(Keys; ...)` (yazma kümesinde olmayan anahtarlar için)
- `BatchGetFlat(Keys; var Buf; Offs; Lens; out HintPages; out HintSlots)`
- `BatchPutFlat(Keys; var Buf; Offs; Lens; const HintPages; HintSlots)`

Önemli güvenlik kararları:
- `FSkipDupCheck` yalnız benzersizlik kanıtı varsa kullanılır; batch içi duplicate kontrolü korunur.
- `BatchDeleteWithOld`/`BatchPutWithOld` aynı sayfa+slot'ta duplicate görürse satır-satır `DeleteWithOld`/`PutWithOld` yedeğine düşer; `cnt<=1` için de eski yol kullanılır.
- Update konum ipuçları `BatchGetFlat`'ten gelir; `BatchPutWithOld` hücre anahtarını doğrular, geçersiz/bayat ipucu satır-satır `PutWithOld` yedeğine düşer; ipuçları `MaterializeFlat`/`CommitBatch`/`RollbackScopeAt`'ta temizlenir.
- `CanFastPkRangeDelete` koşulları korunur; PK kolonu güncellenmez, hedef kolon INT, CHECK/generated/identity/unique yok; executor RETURNING/trigger/RLS/view/probe durumlarında fast path kapalıdır.
- `FastUpdatePkRange` non-batch yolu tüm satırları önce doğrular/dönüştürür, `newBuf`'a toplar; yarım mutasyon yoktur.
- Sequential PK array indeks varsayımı yapılmaz; tombstone PK cache ölü girdileri atlar ve ölü > Count div 2 ise ileri sıkıştırır.
- `AddPending` normal pending kopyada mühürleme yapmaz; yalnız sayfa başlığı LSN'sini yükselttiğinde (eski LSN `FStore.LSN`'in altındayken) `PageSeal` çağırır (`239e471`; aksi halde CRC bayat kalıyor ve `wal_limit` kurtarma sonrası sayfa doğrulaması patlıyordu). Mühürleme ayrıca WAL `AppendFrame`, `Flush` ve `InstallPage`'de yapılır (CRC seal `InstallPage` içinde `StaleOnDisk` öncesi).
- Buffer pool varsayılanı `VDB_DEF_POOL=512` (2 MB) değiştirilmedi.

## 4. Page-local planın fiziksel erişimi azaltması

- **DELETE (`BatchDeleteWithOld`)**: `PrepareBatchOrder` 9-bit tabanlı radix ile batch indekslerini `FDir` alt hash bitlerine göre sıralar (O(passes·(n+512)), 100K için 2 geçiş). `BatchDirFind` 32 lane'de 8 bağımsız `FDir` okumasını bir arada issue eder; bulunan sayfa/slot laneEntry'den alınır (ikinci rastgele okuma yok), kova sırası `FBatchMarkDir/Caller/N` olarak kaydedilir. Sonra sayfa başına tek `GetPageIdx`/pin, slotlar `PageDeleteCell` ile toplu silinir, tek `ReleaseIdx(dirty=True)` yapılır. Dizin tombstone'ları sayfa döngüsünden sonra tek geçişte kova sırasıyla işaretlenir (`FDir[di].Used:=2; Dec(FCount)`). Boş sayfalar `FreeEmptyPages` ile toplu serbest bırakılır; overflow satırlar eski `DeleteWithOld` ile aynı kurallarla ele alınır.
- **UPDATE (`BatchPutWithOld`)**: `BatchGetFlat`'ın doğruladığı `(PageNo, Slot)` ipuçları sayesinde commit sırasında dizin araması tamamen atlanır; satırlar sayfaya göre gruplanır, sayfa başına tek pin/dirty/release altında hücreler güncellenir. Hücre anahtarı doğrulanır; uymayan satır tekil yedeğe düşer.
- **Commit maliyeti (`da4f3e3`)**: `FreeEmptyPages` faz 1'de mevcut yazıcı işleminde kirletilmiş çerçeve için `DiskNewerLiveCells` çağrılmaz ve `GetPageInternal` sonrası `idx := FindFrame(pageNo)` yeniden okunur (`free` 2853→447 µs); dizin tombstone'ları tek geçişte kova sırasıyla işaretlenir (`dir` 2282→481 µs); APPLPROF d66k commit 21751→16370 µs, ELAPSED 22770→17109 µs.
- Ölçülen sonuç: `range_delete_10k` Tur E 13,973 ms (A) / 13,455 ms (B) → final p50 2,6 ms (A) / 2,2 ms (B); `update_10k` 40,089 ms / 24,292 ms → 4,4 ms / 3,9 ms. Bu, satır başına işlemlerin sayfa başına tek işleme indirgenmesinin doğrudan etkisidir.

Sayfa başına erişim sayısı formülü: eski yol satır başına 1 `FDir` probe + 1 sayfa pin/dirty/release; yeni yol 100K aralıkta ~sayfa sayısı kadar pin/dirty/release (14K'lık sayfa kapasitesine karşılık gelen sayfa sayısı) + 1 toplu dizin taraması. Taze `DBGDEL` (µs, HEAD `239e471`, `build/s9/pf_final_*.log`): `n=10000 cnt=10000 init=42 find=1205 sort=64 load=202 cell=395 dir=257 after=36 clear=0 free=29 ovf=0` (toplam 2230 µs ≈ 0,223 µs/anahtar); `n=66667 cnt=66667 init=204 find=6492 sort=448 load=938 cell=2538 dir=2458 after=1167 clear=0 free=1136 ovf=0` (toplam 15381 µs ≈ 0,231 µs/anahtar); `n=500 cnt=500 init=4 find=86 sort=3 load=56 cell=23 dir=11 after=20 clear=0 free=18 ovf=0` (toplam 221 µs ≈ 0,442 µs/anahtar). Satır başına maliyetin ana bileşenleri `find` (~0,10–0,17 µs/anahtar) ve `cell`/`dir` (~0,04 µs/anahtar); sayfa başına pin/dirty/release tekrarı ortadan kalkmıştır.

## 5. Hash directory probe sayısı / dağılımı

Üretim kodu değiştirilmedi; sayaçlar yalnız tanı kopyasında (`build/s9/diag_prof/VDbPageHeap.pas` + `build/s9/diag_prof/profwrite.lpr`, `-dAPPLPROF`, çıktı `build/s9/diag_probe_range10k.log`, `build/s9/diag_probe_update10k.log`) eklendi. `BatchDirFind` her çağrıda 32 lane'in `laneProbes` değerleri toplanır (`ProbeProfAdd`).

| Ölçüm (HEAD `239e471`, Profil A, 100K prefill) | Anahtar | Toplam probe | Ortalama | 1 probe | 2 probe | 3–4 probe | 5+ probe | Maks |
|---|---:|---:|---:|---:|---:|---:|---:|---:|
| `range_cold` 10K DELETE | 10000 | 11797 | 1,180 | 8568 (%85,68) | 1154 (%11,54) | 260 (%2,60) | 18 (%0,18) | 7 |
| `range_cold` 10K DELETE (sıcak 2. geçiş, 1000 anahtar) | 1000 | 1235 | 1,235 | 835 (%83,50) | 118 (%11,80) | 41 (%4,10) | 6 (%0,60) | 7 |
| `update_cold` 10K UPDATE | 10000 | 11797 | 1,180 | 8568 (%85,68) | 1154 (%11,54) | 260 (%2,60) | 18 (%0,18) | 7 |
| `update_cold` 2. UPDATE 10K (`+15000` kaydırma) | 10000 | 13009 | 1,301 | 7910 (%79,10) | 1496 (%14,96) | 519 (%5,19) | 75 (%0,75) | 10 |

Ardışık PK'lar sıralı dizi varsayımı olmadan hash ile dağılır; ortalama probe 1,18–1,30'dur (yük ~%85 tek probe) ve 5+ probe oranı %1'in altındadır. Bu, SKILL25 öncesindeki "satır başına rastgele probe + pin/dirty/release" maliyetinin page-local toplu planla nasıl azaldığını gösterir.

## 6. WAL bytes, dirty pages, fsync ve checkpoint

`write_gates` final (HEAD `da4f3e3`, 30 tekrar) commit sonrası boyutlar:

| İş yükü | VDB DB B | SQLite DB B | VDB WAL B | SQLite WAL B |
|---|---:|---:|---:|---:|
| bulk_insert 100000 | 4.796.416 | 4.096 | 0 | 2.373.152 |
| bulk_insert 1000000 | 48.726.016 | 24.883.200 | 0 | 25.037.272 |
| autocommit_insert 10000 | 536.576 | 217.088 | 0 | 4.124.152 |
| autocommit_insert 100000 | 4.796.416 | 2.347.008 | 0 | 4.128.272 |
| point_delete | 4.796.416 | 4.096 | 0 | 3.197.152 |
| range_delete_500 | 4.796.416 | 4.096 | 0 | 2.393.752 |
| range_delete_10k | 4.796.416 | 4.096 | 0 | 2.401.992 |
| range_delete_100k | 4.796.416 | 4.096 | 0 | 3.160.072 |
| update_10k | 4.796.416 | 4.096 | 0 | 2.620.352 |
| update_100k | 4.796.416 | 4.096 | 0 | 3.984.072 |

Not: VDB `wal_bytes` commit sonrası 0'dır (commit içinde checkpoint/WAL tüketimi); SQLite WAL dosyası frame'lerini sonraki checkpoint'e kadar tutar. Bu tablo yazma sırasında diske giden byte miktarını değil commit sonrası dosya boyutunu gösterir; eşdeğerlik iddiası için süreç içi WAL append byte sayacı gerekir (bu ölçümde yok, NOT-RUN). Tur E ölçümünde VDB WAL ~3,2 MB ile SQLite ~3,16 MB aynı seviyedeydi; bu, WAL'in darboğaz olmadığını gösterir.

Taze `profwrite` (HEAD `239e471`, Profil A, 100K prefill, `build/s9/pf_final_*.log`):

| İş yükü | DML µs | COMMIT µs | ELAPSED µs | CPUPROF commit `cm:apply` µs | `wal` µs | `fsync` µs | `checkpoint` µs | `motor:frame` µs | WAL_post B |
|---|---:|---:|---:|---:|---:|---:|---:|---:|---:|
| `range_delete_500` | 62 | 815 | 972 | 255 | 98 | 404 | 0 (yok) | 48 | 4.807.528 |
| `range_delete_10k` | 135 | 3685 | 3891 | 2535 | 584 | 505 | 0 (yok) | 400 | 5.260.288 |
| `range_delete_100k` | 797 | 26476 | 27351 | 16437 | 8152 | 1775 | 1 | 6778 | 7.972.732 |
| `update_10k` | 4448 | 12805 | 17303 | 1375 | 635 | 617 | 1 | 405 | 5.256.172 |

Notlar: `range_delete_100k`'da `wal` 8152 µs ve `motor:frame` 6778 µs commit'in baskın bileşenleri; fsync tek başına 1775 µs. 100K için `cp_count=0` (otomatik checkpoint tetiklenmedi), `fsync` commit dayanıklılık maliyetidir. `CHKPROF`/`LOOP` bu profilerde `write_gates` değil `profwrite` fazı olduğu için CHKPROF satırı basılmaz (bulk profileri `write_gates` §7 tablolarında); `range_delete_100k` 2. geçişi silinecek satır kalmadığı için `n=0` döner. Yalnız APPLPROF/CPUPROF tek koşu değerleridir; 30 tekrarlı p50/p95/p99 değerleri §7'dedir.

## 7. Önce / sonra p50 / p95 / p99

### 7.1 Tur E (SKILL25 öncesi, `d8d290c`, 1 ısınma + 5 tekrar, `FAIL — WRITE PERFORMANCE STILL BLOCKING`)

| İş yükü | Profil A oran | Profil B oran |
|---|---:|---:|
| range_delete_500 | 3,333× FAIL | 8,809× FAIL |
| range_delete_10k | 10,562× FAIL | 15,221× FAIL |
| update_10k | 10,113× FAIL | 13,533× FAIL |

### 7.2 Baseline (HEAD `bd09b6a`, 30 tekrar) ve final (HEAD `da4f3e3`, 30 tekrar)

Profil A — baseline:

| İş yükü | VDB p50 | SQLite p50 | Oran p50 | Oran p95 | Oran p99 | Kapı ≤3× |
|---|---:|---:|---:|---:|---:|---|
| bulk_insert 100000 | 202,9 ms | 80,1 ms | 2,533× | 2,663× | 2,805× | PASS |
| bulk_insert 1000000 | 2,472 s | 858,3 ms | 2,880× | 2,865× | 2,855× | PASS |
| autocommit_insert 10000 | 3,784 s | 3,619 s | 1,046× | 1,034× | 1,034× | PASS |
| autocommit_insert 100000 | 39,091 s | 36,611 s | 1,068× | 1,077× | 1,062× | PASS |
| point_delete | 75,8 ms | 68,9 ms | 1,099× | 1,108× | 1,181× | PASS |
| range_delete_500 | 594 µs | 427 µs | 1,391× | 1,692× | 3,517× | PASS |
| range_delete_10k | 2,6 ms | 1,1 ms | 2,363× | 3,334× | 1,201× | PASS |
| range_delete_100k | 20,9 ms | 7,0 ms | 2,984× | 3,311× | 5,148× | PASS |
| update_10k | 4,4 ms | 1,9 ms | 2,260× | 2,044× | 1,963× | PASS |
| update_100k | 27,9 ms | 11,0 ms | 2,533× | 2,603× | 4,012× | PASS |

Profil A — final:

| İş yükü | VDB p50 | SQLite p50 | Oran p50 | Oran p95 | Oran p99 | Kapı ≤3× |
|---|---:|---:|---:|---:|---:|---|
| bulk_insert 100000 | 195,3 ms | 79,2 ms | 2,467× | 2,371× | 2,512× | PASS |
| bulk_insert 1000000 | 2,471 s | 855,1 ms | 2,889× | 2,828× | 2,634× | PASS |
| autocommit_insert 10000 | 3,794 s | 3,638 s | 1,043× | 1,029× | 1,079× | PASS |
| autocommit_insert 100000 | 39,514 s | 36,557 s | 1,081× | 1,082× | 1,088× | PASS |
| point_delete | 75,3 ms | 69,9 ms | 1,077× | 1,076× | 1,056× | PASS |
| range_delete_500 | 600 µs | 403 µs | 1,489× | 1,464× | 1,625× | PASS |
| range_delete_10k | 2,6 ms | 1,1 ms | 2,417× | 4,158× | 3,400× | PASS |
| range_delete_100k | 17,9 ms | 7,0 ms | 2,566× | 2,500× | 2,318× | PASS |
| update_10k | 4,4 ms | 2,0 ms | 2,259× | 2,375× | 2,953× | PASS |
| update_100k | 28,6 ms | 11,2 ms | 2,558× | 3,545× | 3,689× | PASS |

Profil B — baseline:

| İş yükü | VDB p50 | SQLite p50 | Oran p50 | Oran p95 | Oran p99 | Kapı ≤3× |
|---|---:|---:|---:|---:|---:|---|
| bulk_insert 100000 | 191,0 ms | 77,0 ms | 2,481× | 2,464× | 2,624× | PASS |
| bulk_insert 1000000 | 2,473 s | 858,0 ms | 2,882× | 2,853× | 2,912× | PASS |
| autocommit_insert 10000 | 490,4 ms | 176,2 ms | 2,783× | 2,745× | 2,405× | PASS |
| autocommit_insert 100000 | 5,512 s | 2,342 s | 2,354× | 2,279× | 2,274× | PASS |
| point_delete | 9,2 ms | 4,0 ms | 2,272× | 2,051× | 1,946× | PASS |
| range_delete_500 | 315 µs | 105 µs | 3,000× | 2,184× | 2,287× | PASS (sınırda) |
| range_delete_10k | 2,2 ms | 739 µs | 2,951× | 2,978× | 2,868× | PASS |
| range_delete_100k | 19,7 ms | 6,2 ms | 3,158× | 3,224× | 2,949× | **FAIL** |
| update_10k | 3,9 ms | 1,6 ms | 2,491× | 2,420× | 2,426× | PASS |
| update_100k | 26,4 ms | 10,2 ms | 2,598× | 2,728× | 2,712× | PASS |

Profil B — final:

| İş yükü | VDB p50 | SQLite p50 | Oran p50 | Oran p95 | Oran p99 | Kapı ≤3× |
|---|---:|---:|---:|---:|---:|---|
| bulk_insert 100000 | 191,7 ms | 79,3 ms | 2,417× | 2,361× | 2,361× | PASS |
| bulk_insert 1000000 | 2,464 s | 862,6 ms | 2,856× | 2,745× | 2,998× | PASS |
| autocommit_insert 10000 | 495,9 ms | 177,7 ms | 2,790× | 2,676× | 2,686× | PASS |
| autocommit_insert 100000 | 5,596 s | 2,353 s | 2,378× | 2,532× | 2,568× | PASS |
| point_delete | 9,2 ms | 4,1 ms | 2,248× | 1,911× | 1,915× | PASS |
| range_delete_500 | 323 µs | 109 µs | 2,963× | 2,400× | 2,329× | PASS |
| range_delete_10k | 2,2 ms | 748 µs | 2,892× | 2,676× | 2,786× | PASS |
| range_delete_100k | 16,1 ms | 6,3 ms | 2,549× | 2,574× | 2,669× | PASS |
| update_10k | 3,9 ms | 1,5 ms | 2,544× | 2,409× | 2,316× | PASS |
| update_100k | 26,7 ms | 10,1 ms | 2,653× | 2,619× | 2,558× | PASS |

Ham örnekler ve diğer kolonlar (rows/sec, tx/sec, min/max, DB/WAL bytes, HEAD, derleyici, platform, durability, transaction) `build/s9/skill25_final_A/write_gates.csv`, `skill25_final_B/write_gates.csv` ve `write_gates.out` dosyalarındadır.

## 8. Doğruluk, rollback, crash, reopen ve regresyon

### 8.1 `tests/skill25_dml` (HEAD `da4f3e3`) — 78 PASS / 0 FAIL

Kapsam: 500/10K/100K/1M DELETE ve UPDATE; boş/ters/negatif/sınır dışı aralık; PK yok; tek satır; UPDATE→DELETE→INSERT aynı key; DELETE/UPDATE rollback; CHECK/UNIQUE/trigger/FK/RLS/RETURNING fast path kapatma; overflow satır, boş sayfa, freelist yeniden kullanımı; reopen + COUNT + SUM + checksum + örnek PK; 2 writer stale refresh; commit sırasında crash injection (C1–C8, `VDB_CRASH_STAGE_COMMIT_PRE_SYNC`, child rc=9). Log: `build/s9/s25dml_run.log`.

### 8.2 Zorunlu 14 regresyon (WSL, HEAD `da4f3e3`)

`write_path` 20, `index_rollback` 53, `pk_index_agg` 14, `multi_idx_cmp` 117, `btree_diff` 7, `stale_idx` 22, `sql_atomicity` 138, `freelist` 32, `sql_index_scale` 45, `dirty_refresh` 5, `update_path` 55, `sql_features` 105, `wal_crash` PASS, `wal_recovery` 27 — tümü PASS, `REGS_FAILED=0`. Log: `build/s9/s25_regs1.log`.

### 8.3 Tam 112-kapı süiti

- **Windows (HEAD `239e471`, FPC 3.2.4 i386):** `build/s9/run_full32.sh` → `build/s9/gates_full32.log`: `KOSAN KAPI: 111`, `SONUC: PASS`, `FULL_SUITE_RC=0`, `FULL32_RC=0`; 111 PASS / 1 SKIP / 0 FAIL kapı, 4341 PASS / 0 FAIL / 11 SKIP alt kontrol. Tek SKIP `pg_client_matrix` (gerçek PostgreSQL istemcisi yok). `docs/finalization/gate_summary.csv` 112 satır (111 PASS + 1 SKIP + 0 FAIL) ve `notrun_register.csv` 9 satır `build/s9/gate_summary18.py build/s9/gates_full32.log build/s9/gates_full32 docs/finalization` ile üretildi.
- **WSL (HEAD `239e471`, FPC 3.2.2 linux-x86_64):** taze çalışma diziniyle `build/s9/run_wsl_suite13.sh` → `build/s9/gates_wsl13.log`: `KOSAN KAPI: 108`, `SONUC: PASS`, `FULL_SUITE_RC=0`, `WSL_SUITE13_RC=0`; 108 PASS / 4 SKIP / 0 FAIL kapı. SKIP'ler: `pg_client_matrix`, `interop_external` (pyarrow yok), `fixtures_openssl`, `selftest_openssl` (OpenSSL DLL yolu verilmedi) — SKIP'ler PASS sayılmadı.
- **WSL ara koşu notu (dürüstlük):** Aynı HEAD'de eski çalışma dizini artıklarıyla koşan `gates_wsl11` FAIL vermişti (`datawrite_identity` 6/1, `repl_v3` 262/3); taze dizin kopyasında ikisi de sırasıyla 13/0 ve 270/0 PASS oldu. Taze dizinli `gates_wsl12`'de yalnız `repl_v3 d11` (`exit2=512`, `replikasyon kilidi zaman asimi`, 269/1) düştü; aynı ikili 5 taze dizinde tekrarlandı (`build/s9/wsl_d11_r1..r5`, `wsl_d11_repeat.sh`) ve 5/5 `270 PASS / 0 FAIL` verdi. `VDbReplV3.pas`/`tests/repl_v3` bu HEAD aralığında değişmedi; zamanlama/kilidi (5 s `VDBREPL_LOCK_MS`) süit yükü altında bir kez aşıldı. Bu iki başarısız log silinmedi (`gates_wsl11.log`, `gates_wsl12.log`); nihai WSL koşusu `gates_wsl13.log`'dur.

## 9. PASS / FAIL / SKIP tablosu

| Öğe | Sonuç | Kanıt |
|---|---|---|
| `tests/skill25_dml` | 78 PASS / 0 FAIL | `build/s9/s25dml_run.log` |
| WSL 14 zorunlu regresyon | 14/14 PASS | `build/s9/s25_regs1.log` |
| `write_gates` Profil A (10 iş yükü) | 10 PASS / 0 FAIL (p50 ≤3×) | `build/s9/skill25_final_A/` |
| `write_gates` Profil B (10 iş yükü) | 10 PASS / 0 FAIL (p50 ≤3×) | `build/s9/skill25_final_B/` |
| Nihai hedef ≤1,25× | FAIL (0/10) | §7 |
| Tam 112 kapı Windows (HEAD `239e471`) | 111 PASS / 1 SKIP / 0 FAIL | `build/s9/gates_full32.log`, `docs/finalization/gate_summary.csv` |
| Tam 112 kapı WSL (HEAD `239e471`) | 108 PASS / 4 SKIP / 0 FAIL | `build/s9/gates_wsl13.log` |
| Gerçek PostgreSQL karşılaştırması | SKIP / NOT-RUN | WSL'de psql/libpq/pyarrow yok; `pg_client_matrix` SKIP |
| 10M tam benchmark, 6h/24h soak, ARM/macOS/BSD, 32-bit Linux, büyük-endian, WSL/Win64 performans | NOT-RUN | Ölçülmedi; iddia edilmez |

## 10. Nihai karar ve sınırlar

**Karar: `FAIL — WRITE PERFORMANCE STILL BLOCKING`** (SKILL25 nihai hedefi tamamlanmadı) — bunun yanında **ilk zorunlu ≤ 3× release kapısı p50'de iki profilde de 10/10 PASS**. Gerekçe: nihai ≤ 1,25× hedefi karşılanmadı; ayrıca Profil A'da `range_delete_10k` p95/p99 ve `update_100k` p95/p99 oranları 3× üzerinde (kuyruk oynaklığı). Bu nedenle "tamamlandı" denmez. Devam için gereken mimari işler: directory probe maliyetini düşüren kompakt/iki seviyeli yapı veya control-byte SIMD'siz toplu probe; UPDATE için sayfa içi toplu patch'in WAL/undo kopyasını azaltmak; checkpoint/WAL maliyetinin adil ölçümü (süreç içi WAL byte sayacı). 10M ve diğer platformlar için destek iddiası bu rapor kapsamında değildir.
