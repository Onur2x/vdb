# SKILL28 P0 — P2 Sonrası Bağımsız Kod Denetimi (7 Soru)

> **Kapsam:** SKILL28 §2 (P0) — `PatchIntRows`, `BatchPatchGetFlat`, `BatchLocate`, `BatchDirFind`, `FBatchHit`, `FBatchMissIdx`, `PkOrdFillHints`, `TPkOrdCache.HintPage/HintSlot`, `VdbPatchIntRow`, `ApplyBatch`, `BatchPutWithOld`, `RevertFlatPutDone` üzerinden 7 soru.
> **Yöntem:** Yalnız kaynak kod kanıtı; kanıtlanmayan davranış güvenli sayılmadı. Tespit edilen iki kod açığı (Q5, Q7) kaynak düzeyinde kapatıldı ve testle doğrulandı (aşağıda ilgili başlıklar).
> **Önceki HEAD:** `b6f01fe` (SKILL27 P3) — P0 düzeltmeleri bu çalışma ağacındaki değişikliklerle birlikte commit edilecek.

## Özet

| Soru | Sonuç | Kanıt |
|---|---|---|
| Q1 — Yanlış konum ipucu fallback'i | **EVET** (doğrulandı) | `BatchPatchGetFlat` / `BatchGetFlat` / `BatchPutWithOld` / `BatchDeleteWithOldEx` |
| Q2 — Silinmiş/taşınmış satırın eski ipucu ile yanlış satır güncelleme | **HAYIR** (anahtar doğrulaması + fallback) | tüm hintli yollarda `ck <> Keys[ci]` kontrolü |
| Q3 — Aynı transaction'da PK değişikliği + UPDATE cache tutarlılığı | **EVET** | UPDATE'te PK değişimi yasak; silme/ekleme cache'i geçersiz kılar |
| Q4 — Rollback/savepoint sonrası eski ipuçları | **EVET** (geçersizleştiriliyor) | `RollbackToSavepoint`, `AbortBatch`, `RebuildIndexes` |
| Q5 — OOM'da heap/undo/tag/write-set birlikte geri alma | **AÇIK KAPATILDI** (kod düzeltmesi + `oom` testleri) | `ApplyBatch`, `VDbPageHeap`, `VDbPageStore`, `VDbPage`; OM8/OM9 |
| Q6 — Slice-by-16 CRC eski algoritmayla aynı mı | **EVET** | `VDbCrc32` + `page_integrity` CRC4–CRC8 kapıları |
| Q7 — 32-bit integer taşması / işaretli dönüşüm | **AÇIK KAPATILDI** (kod düzeltmesi) | `VdbPatchTextConstRow`, `VdbPatchIntRow`, indeksli UPDATE okuma yolu |

---

## Q1. Konum ipucu yanlışsa doğru fallback çalışıyor mu?

**Cevap: EVET.** Her ipucu kullanan yol, ipucu doğrulanmadan önce hedef hücrenin gerçek anahtarını `Keys[ci]` ile karşılaştırır; tutmayan ipucu dizin aramasına (`BatchDirFind` / `BatchDirFindEx` / `PutWithOld`) düşer.

- **`TVdbHeap.BatchPatchGetFlat`** (`VDbPageHeap.pas:2644`): ipucu verilen satırlar önce "phase 0"da `fromHint=True` ile işlenir. `GetPageIdx` başarısızsa (`2818–2825`), slot yoksa/hücre yoksa (`2739–2748`), anahtar farklıysa (`2749–2758`), uzunluk taşıyorsa (`2781–2789`) ilgili `ci` `FBatchMissIdx`'e eklenir. Phase 1'de (`2704–2715`) bu anahtarlar `BatchDirFind(missKeys)` ile dizinden yeniden bulunur.
- **`TVdbHeap.BatchGetFlat`** (`2531`): ipucu döndürmez, doğrudan `BatchDirFind` (`2555`) kullanır; sayfa içinde ayrıca `ck <> Keys[ci]` kontrolü vardır (`2587–2588`).
- **`TVdbHeap.BatchPutWithOld`** (`~3390–3648`): ipucu dizileri geçerliyse `FBatchItems` ipuçlarıyla doldurulur (`3445–3456`); ancak `PageGetCell` + `ck <> Keys[ci]` + `len` sınır kontrolleri geçmeyen satırlar için `Done[ci]` True yapılmaz (`3539–3563`). Döngü sonunda `Done[i]=False` olan her satır (`3609–3616`) `PutWithOld` ile anahtar üzerinden dizin araması yapar. Duplicate tespit edilirse tümü `PutWithOld` yedek yolundan gider (`3476–3510`).
- **`TVdbHeap.BatchDeleteWithOldEx`** (`2884`): `BatchDirFindEx(Keys, True, HintPages, HintSlots, HintDirs)` (`3029`) ipuçlarını doğrular; silme döngüsünde `bi.Slot >= slotCnt`, `PS^.Off = 0`, hücre anahtarı uyuşmazlığı gibi durumlarda ipucu kullanılan satır `AddRetryCaller(ci)` ile retry'a alınır (`3117–3148+`), retry `DeleteWithOld` → `AppendDeletedOrRestore` fallback'ine gider.
- **`FastUpdateByIndexRange` → `PatchIntRows`** (`VDbBackendV3.pas:4945+`): `TPkOrdCache.HintPage/HintSlot` (`VDbTable.pas:456–457`) `PkOrdFillHints` (`11058`) ile yalnız commit sonrası doldurulur; `HintPage=0` "bilinmiyor" demektir ve `BatchPatchGetFlat`'te `(InPages[i] <> 0)` koşulu (`2684`) sağlanmazsa doğrudan `FBatchMissIdx`'e gider (`2692–2696`).

## Q2. Silinmiş veya taşınmış satırın eski ipucu kullanılırsa yanlış satır güncellenebilir mi?

**Cevap: HAYIR.** İpucu `(sayfa, slot)` çiftidir; silinmiş/taşınmış bir satırın eski slotuna başka bir satır yerleşmiş olsa bile yazma/okuma öncesi hücre başlığındaki 64-bit anahtar `Keys[ci]` ile karşılaştırılır:

- `BatchPatchGetFlat:2749–2758` (`ck <> Keys[ci]` → miss),
- `BatchPutWithOld:3547–3553` (`ck <> Keys[ci]` → yedek `PutWithOld`),
- `BatchGetFlat:2587–2588` (`ck <> Keys[ci]` → atla),
- `BatchDeleteWithOldEx`: hücre anahtarı `Keys[ci]` ile karşılaştırılır; uyuşmazsa fallback.

Ayrıca `BatchPatchGetFlat` hiçbir zaman doğrulanmamış bir hücreye yazmaz: `PatchFn` çağrısı yalnız doğrulama geçtikten sonra (`2780–2812`) yapılır; yazma ayrı fazda `BatchPutWithOld` içinde yine anahtar doğrulamasıyla yapılır. `VdbPatchIntRow`/`VdbPatchTextConstRow` hedef kolonun yük sınırlarını da kontrol eder (bkz. Q7).

## Q3. Aynı transaction içinde PK değişikliği ve UPDATE birlikte gerçekleştiğinde cache doğru kalıyor mu?

**Cevap: EVET.**

- **UPDATE ile PK değiştirilemiyor:** `VDbTable.pas:19113` civarında `// PK degistirilemez` — UPDATE yolu PK kolonunu güncellemeyi reddeder; dolayısıyla "UPDATE içinde PK değişimi" senaryosu oluşamaz.
- **PK değişikliği DELETE + INSERT ile olur:** `DeleteKnown` (`17403`), `Delete` (`17417`), `DeleteWhere` (`17557`) başarılı silmede `PkOrdInvalidate(t.TableId)` çağırır; `PkOrdCache` tümüyle geçersiz kılınır (`11030–11046`, `Keys/Hashes/Alive/HintPage/HintSlot/HintDir` temizlenir).
- **INSERT cache kuralı:** `PkOrdAdd` (`10979–11028`) yalnız kesin artan INT PK'da cache'i ilerletir; `V <= son anahtar` ise (`10996–11007`) cache'i geçersiz kılar. INT olmayan PK'da `PkOrdInvalidate` çağrılır (`VDbTable.pas:16901–16904`).
- **Oturum içi ikincil indeks cache'i:** Hızlı UPDATE sonrası `InvalidateColIdxCache(t.TableId, ColIdx)` (`11761`, tanım `11768`) hedef kolonu içeren tüm indekslerin oturum içi kopyalarını (mem index, skip list, pending op, unique map) geçersiz kılar; explicit transaction'da `IdxUndoInvalidate` de çağrılır (`11762–11763`).
- **Commit sonrası ipuçları:** Yeni ipuçları yalnız `CommitBatch` → `PkOrdFillHints` (`8626`, `11058`) ile ve commit edilmiş veri üzerinden doldurulur.

## Q4. Rollback ve Savepoint sonrası eski konum ipuçları geçersizleştiriliyor mu?

**Cevap: EVET.**

- **`ROLLBACK TO SAVEPOINT`** (`RollbackToSavepoint`, `VDbTable.pas:8349–8382`): `FKvB.RollbackToSavepoint` (`8360`) → `PkOrdInvalidateAll` (`8361`) → `RebuildIndexes` (`8367`, `13250–13275`: tüm bellekteki indeksleri ve `FPkIdxDirty`'yi yeniden kurar, `IdxUndoBoundary`) → `IdxUndoInvalidate` (`8374`) → tüm tablolar için `FPkIdxDirty := True` (`8375–8381`). `TPkOrdCache`'in ipucu dizileri `PkOrdInvalidateAll` ile serbest bırakılır.
- **Tam ROLLBACK / `AbortBatch`** (`8683–8696`): ilk adım `PkOrdInvalidateAll`; ardından `FKvB.AbortBatch`, `InvalidateDiskIdx`, `ClearSavepoints`.
- **Index anahtarı değişimi:** `TriggerUpdate` / `InvalidateColIdxCache` yolu ve `RebuildIndexes` (`13255`) ipuçlarını geçersiz kılar; `PkOrdFillHints` yalnız `NeedHints=True` ve commit sonrası çalışır.
- Test kanıtı: `skill25_dml` I2/I2b/I2c (indexed UPDATE + ROLLBACK), I3/I3c/I3d (indeksli kolon UPDATE + ROLLBACK), I4/I4b (unindexed kolon UPDATE + ROLLBACK), I5/I5b (iç içe SAVEPOINT + ROLLBACK TO), R7 (yeniden açılış sonrası indeksli UPDATE kalıcılığı + indeks sorguları) — `build/s9/p1_dml_run.log`.

## Q5. OOM sırasında heap, undo, tag ve write-set birlikte geri alınıyor mu?

**Cevap: AÇIK KAPATILDI.** Denetimde bulunan açıklar kaynak düzeyinde düzeltildi; `oom` testleri 15 PASS / 0 FAIL.

Bulunan açıklar ve düzeltmeler:

1. **`ApplyBatch` fastGo yolu — yarım uygulama ve etiket sayaçları** (`VDbBackendV3.pas:3176–4063`):
   - Hangi toplu motor çağrısının uygulandığı `fastGo` ile izlenir; hata yolunda uygulanmış tüm put/sil işlemleri `UndoApplied` (yeni eklenen `fastGo` undo'su dahil) ile geri alınır (`3243+`).
   - Geri alma kaydı etiket tahsislerinden ÖNCE yazılır (`3795`, `3925`); eski imaj `applyOld`'a önce alınır (`3958`, `4007`); `applyOldUsed` yalnız `SetLength+Move` başarılı olunca artırılır (`3187`).
   - Etiket sayaçları (`TagAdd`/`TagDelta`) her hata yolunda geçersiz kılınır (`4063`); `FTagCountsValid := False`, `AbortBatch` temizliği ve `UndoApplied` sırası korunur.
2. **`VDbPageHeap` pin sızıntıları (checkpoint'i pinli sayfada kilitliyordu):**
   - `AllocPage` sonrası `SetLength(FPageType)` OOM'unda pin serbest bırakılmıyordu → `try/finally FStore.Release(pageNo, True)` (`1508`, `1594+`).
   - `BatchGetFlat` (`2579`), `BatchPatchGetFlat` (`2733`), `BatchPutWithOld` (`3532`), `BatchDeleteWithOldEx` (`3117`) içindeki `SetLength` OOM'larında `try/finally FStore.ReleaseIdx(...)` eklendi. OOM anında `anyCh/anyDel` yarı yazımı kirli bırakır; işlem geri alınır.
   - `ReadCellAt`/`ReadOverflow` benzeri pin sızıntıları `VDbPageStore.pas:4449`, `4632` (`GetPageIdx`/`TryGet` yolu: pin önce bırakılır, ardından `SetLength`/`ecLimit`) ve `VDbPageHeap:2363` düzeltildi.
3. **`VDbPage.PageCompact`:** `GetMem(4096)` OOM fırlatarak çağıranı (ör. checkpoint) yarım bırakabiliyordu → yığın `tmpBuf` kullanılıyor (`VDbPage.pas:427`).
4. **`VDbPageStore`:** hata bloklarında `TxnMark/TxnListMark` sıfırlama ve `DropCache` sonunda `FTxnDirtyCount := 0` (P3'te de düzeltilmişti; OOM sonrası bayat işlem işaretleri kalmıyor).

Test kanıtı (`tests/oom/oom.lpr`):
- OM1–OM7: temel veri, okuma/yazma OOM'u, hayalet satır yok, hata sonrası yazma/checkpoint, yeniden açılışta tüm onaylı satırlar + VERIFY temiz.
- **OM8a/OM8b/OM8c** (`oom.lpr:325–387`): `fastGo` toplu put (`BatchPutWithOld`) OOM enjeksiyonu; yarım güncelleme yok, ardından checkpoint başarılı.
- **OM9a/OM9b/OM9c** (`389–461`): `fastGo` toplu silme (`BatchDeleteWithOld`) OOM enjeksiyonu; yarım silme yok, ardından checkpoint başarılı.
- Son koşu: `build/s9/regs_s28_p1_win/oom/run.log` (15 PASS / 0 FAIL).

## Q6. CRC slice-by-16 tüm veri uzunluklarında eski CRC algoritmasıyla aynı mı?

**Cevap: EVET.** `VDbCrc32.pas`:

- Eski referans: `VDbCrc32UpdatePtrSlow` (`88–97`, bayt-bayt tablo CRC32).
- Hızlı yol: `VDbCrc32UpdatePtr` (`101–146`) — 16 baytlık bloklarda 4 bayt `Move` (hizalama güvenli, i386 hizasız okuma yok), kalan 8 ve 1–7 baytlık kuyruk; `VDbCrc32Of16` (`149–174`) 16 baytlık WAL başlığı için tek blok (yalnız `Move(P[0], w, 4)` + tek tek bayt indeksleme).
- Windows'ta `VDbCrc32Of` / `VDbCrc32Update` yerine `RtlComputeCrc32` (ntdll) kullanılır (`198–202`); bu da IEEE 802.3 CRC32 ile bit-bit aynıdır.

Test kapıları (`tests/page_integrity/page_integrity.lpr` `TestCrc32Gate`, `339–380`):
- CRC1–CRC3: bilinen vektörler (`"a"`, `"abc"`, boş girdi).
- **CRC4/CRC5:** 4 hizalama (`off=0..3`) × uzunluk `0..47`, hızlı `VDbCrc32UpdatePtr` == `VDbCrc32UpdatePtrSlow` ve `VDbCrc32Of` == hızlı referans.
- CRC6: 4096 bayt `VDbCrc32Of` == referans; **CRC7** `VDbCrc32Of16` == referans; **CRC8** hizasız `@b[1]` 4100 bayt hızlı == referans.

## Q7. 32-bit derlemede integer taşması veya işaretli dönüşüm problemi var mı?

**Cevap: AÇIK KAPATILDI.** Denetimde bulunan taşma/sınır açıkları düzeltildi; kalan yerlerde QWord/Int64 kullanımı ve sınır kontrolleri doğrulandı.

Düzeltilen / doğrulanan noktalar:

1. **`VdbPatchTextConstRow` (`VDbTable.pas:11388+`, koruma `11469–11475`):** Heşef kolonun yükü satır sınırında olmalı: `payStart` ve `payStart + vl` `OldLen`'e karşı denetlenir (`11470–11472`); kesik/bozuk satırda negatif `rest` veya taşan `Move` oluşmaz. Yeni uzunluk ≤126 (tek bayt uzunluk kodu), ASCII dışı metin genel yola bırakılır (`11476–11490+`).
2. **`VdbPatchIntRow` (`11838+`, koruma `11937–11940`):** INT yükü `1..8` bayt; `vl=0` veya `vl>8` bozuk/uyumsuz uzunlukta 32-bit kaydırma (`shl 32` vb.) taşması engellendi.
3. **İndeksli UPDATE okuma yolu (`VDbBackendV3.pas` / `PatchIntRows`):** `fastOk and (ct = VCT_INT) and (vl >= 1) and (vl <= 8)` koşuluyla okunan `vl` sınırlandı (diff hunk `@@ -11787,7 +12287`).
4. **Sıralama/radix anahtarı:** `SortBatchHeapItems` anahtarı `QWord(FPage) shl 16 or Slot` (`VDbPageHeap.pas:376`); 3 geçiş `pass=0..2` × 16 bit, QWord üzerinde; `CallerIdx` karşılaştırması QSort düşük N yolunda tie-break olarak korunur.
5. **İpucu dönüşümleri:** `BatchPatchGetFlat` `InSlots[i] >= 0` koşulunu arar (`2684`); `BatchPutWithOld` `HintSlots[i]` doğrudan `Word`'e atanır (`3453`) ancak `PageGetCell` slot sınırını kontrol ettiğinden negatif/büyük ipucu güvenli biçimde yedek yola düşer (`3539+`).
6. **PK/aralık hesapları:** `P1PkVisit` (`VDbTable.pas` `11600+`) doğrudan indeksleme için `Keys[last]-Keys[0] = Count-1` taşma kontrolü Int64 üzerinden yapılır; aksi halde ikili arama; `FPkOrd` indeksleri `Integer`.

## P0 Sonucu

- Q1, Q2, Q3, Q4, Q6: kaynak kodda kanıtlandı; ek değişiklik gerekmedi.
- Q5, Q7: dört dosyada (`VDbBackendV3.pas`, `VDbPageHeap.pas`, `VDbPageStore.pas`, `VDbPage.pas`, `VDbTable.pas`) hedefli düzeltmeler yapıldı; `oom` (15 PASS / 0 FAIL) ve §11 regresyon kapılarıyla doğrulandı.
- `ApplyBatch`/`BatchPatchGetFlat`/`BatchPutWithOld` imzaları ve `IVdbBackend` arayüzü değiştirilmedi; durability/fsync/WAL/rollback/savepoint semantiği düşürülmedi.
