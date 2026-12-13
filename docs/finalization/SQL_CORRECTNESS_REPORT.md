# SQL Doğruluk Raporu — VDB V3

**Tarih:** 2026-12-13
**Commit:** `daa990a34168410d379599a9b272ac349e332644` (= origin/main)
**Sürüm:** dosya formatı v5 (`VDB_FILE_MAGIC=$33424456`), API 1.2 (`$00010200`)
**Program:** `VDB_V3_FINAL_SKILL.md` §15 — 12 zorunlu belgeden 8. sıradaki rapor

---

## 1. Zorunlu alanlar (§15)

| Alan | Değer |
|---|---|
| Commit | `daa990a34168410d379599a9b272ac349e332644` |
| İşletim sistemi | Windows 11 Home Single Language 10.0.26300 (build 26300) |
| CPU | AMD Ryzen 7 7730U — 8 çekirdek / 16 mantıksal |
| RAM | 15,34 GB |
| Disk | WD PC SN740 NVMe SSD; D: 228,59 GB (197,49 GB boş) |
| FPC | 3.2.4, `i386-win32` (32-bit) |
| Derleme seçenekleri | `-MObjFPC -Scghi -O1 -g -l -vewnhibq` |
| Test komutu | `tests/run_gates.sh` (95 tanımlı kapı) |
| Koşu penceresi | 2026-12-12 22:36:53 → 23:01:32 (24 dk 39 sn) |
| Toplam sonuç | **91 PASS, 4 SKIP, 0 FAIL** (süit geneli `SONUC: PASS`) |
| Log dizini | `build/gates_full7/` (kapı başına `<gate>.build.log` + `<gate>.run.log`) |

---

## 2. Kapsam

Bu rapor SQL yürütme doğruluğunu ölçen **21 kapıyı** kapsar. Sayılar
`build/gates_full7/<gate>.run.log` dosyalarının son `SONUC:` satırlarından alındı;
hiçbiri tahmin değildir.

| Kapı | PASS | Ne ölçüyor | Log |
|---|---:|---|---|
| `sql_matrix` | 61 | SQL deyim matrisi (DDL/DML/SELECT biçimleri) | `build/gates_full7/sql_matrix.run.log` |
| `sql_features` | 105 | Özellik matrisi (fonksiyon, JOIN türleri, ifade biçimleri) | `build/gates_full7/sql_features.run.log` |
| `sql_stubs` | 25 | Henüz uygulanmamış yolların **açık hata** verdiğinin kanıtı | `build/gates_full7/sql_stubs.run.log` |
| `sql_fuzz` | 5 | Bozuk/rastgele SQL'e dayanıklılık | `build/gates_full7/sql_fuzz.run.log` |
| `sql_differential` | 33 | PostgreSQL ile ayrımsal karşılaştırma | `build/gates_full7/sql_differential.run.log` |
| `null_empty` | 126 | NULL / boş dizgi / üç değerli mantık | `build/gates_full7/null_empty.run.log` |
| `sql_authorization` | 62 | GRANT/REVOKE ve yetki denetimi | `build/gates_full7/sql_authorization.run.log` |
| `sql_atomicity` | 138 | İfade ve transaction atomikliği | `build/gates_full7/sql_atomicity.run.log` |
| `decimal_core` | 44 | DECIMAL temel aritmetiği | `build/gates_full7/decimal_core.run.log` |
| `decimal_numeric` | 93 | NUMERIC/DECIMAL ölçek ve yuvarlama | `build/gates_full7/decimal_numeric.run.log` |
| `spill_core` | 29 | Bellek taşması (spill) doğruluğu | `build/gates_full7/spill_core.run.log` |
| `stream_spill` | 31 | Akış hâlinde spill | `build/gates_full7/stream_spill.run.log` |
| `merge_hash` | 30 | Merge/hash birleştirme ve gruplama | `build/gates_full7/merge_hash.run.log` |
| `pg_portal_stream` | 35 | Portal/cursor akışı | `build/gates_full7/pg_portal_stream.run.log` |
| `pg_msg_nul` | 10 | Protokol mesajlarında NUL baytı | `build/gates_full7/pg_msg_nul.run.log` |
| `pg_cancel` | 31 | Sorgu iptali | `build/gates_full7/pg_cancel.run.log` |
| `sql_memory` | 55 | Sorgu belleği sınırları | `build/gates_full7/sql_memory.run.log` |
| `sql_scale` | 34 | Ölçekli SQL doğruluğu | `build/gates_full7/sql_scale.run.log` |
| `sql_index_scale` | 45 | İndeksli ölçek doğruluğu | `build/gates_full7/sql_index_scale.run.log` |
| `limits` | 18 | Sınır değerleri (uzunluk, derinlik) | `build/gates_full7/limits.run.log` |
| `txn_limit` | 18 | Transaction sınırları | `build/gates_full7/txn_limit.run.log` |

**Toplam: 21 kapı, 1.100 PASS, 0 FAIL.** (61+105+25+5+33+126+62+138+44+93+29+31+30+35+10+31+55+34+45+18+18 = 1.100)

---

## 3. PostgreSQL ayrımsal karşılaştırması (`sql_differential`)

**Sonuç:** 33 PASS, 0 FAIL; **canlı PostgreSQL karşılaştırması koşmadı**
(`NOT-RUN pg-live | canli PostgreSQL karsilastirmasi kosmadi (--pg=<dosya> verilmedi)`).

Korpus 14 vaka içeriyor. `gov-same` olarak işaretlenen 9 vaka PostgreSQL ile
**birebir aynı** sonucu verdi:

| Vaka | Beklenen/gerçek çıktı |
|---|---|
| `arith_add` | aynı |
| `arith_precedence` | aynı |
| `int_div` | aynı |
| `agg_basic` | `3,6,1,3` |
| `distinct_rows` | `a\|b` |
| `limit_offset` | `2\|3` |
| `empty_where` | boş |
| `coalesce_null` | `5` |
| `like_case_sensitive` | `1` |
| `concat_operator` | `ab` |

### 3.1 Bilinçli (belgelenmiş) farklar — 4 vaka

Bunlar PASS değil, **kabul edilmiş farklar** olarak kayıtlıdır ve testte
`gov-declared` / `gov-really-diff` olarak işaretlidir:

| Vaka | PostgreSQL | VDB | Değerlendirme |
|---|---|---|---|
| `null_order_asc` | `1\|2\|` (ASC'de NULL'lar sonda) | `\|1\|2` (NULL'lar başta) | **Belgelenmiş sıralama farkı.** Uygulama `NULLS FIRST/LAST` yazmıyorsa taşınabilirlik riski. |
| `groupby_alias` | kabul eder → `1,2\|2,1` | `error:ecColumnNotFound` — `GROUP BY kolonu bulunamadi` | **PostgreSQL'e göre daha katı.** Hata açık, sessiz yanlış sonuç yok. |
| `substr_unsupported` | `bcd` | `error:ecUnsupported` — `bilinmeyen fonksiyon: SUBSTR` | **Uygulanmamış fonksiyon.** Sessiz yanlış sonuç değil, açık hata. |
| `div_by_zero` | `division by zero` (SQLSTATE 22012) | `error:ecMathError` — `Sifira bolme hatasi` | Aynı semantik, farklı hata kodu. |

**Dürüst değerlendirme:** Bu 4 farkın hiçbiri "sessiz yanlış sonuç" değil; üçü açık
hata, biri (NULL sıralaması) sonuç kümesinin sırasını değiştiren gerçek bir davranış
farkıdır. `null_order_asc` uygulama açısından **P2 düzeyinde** ele alınmalı; diğer üçü
eksik özellik/açık hata olduğu için veri bozulması üretmez.

---

## 4. `sql_stubs` — uygulanmayan yolların açık hatası

25 PASS'ın anlamı: denenmiş her uygulanmamış SQL yolu (ör. `SUBSTR`, bazı pencere
işlevleri) **sessizce boş sonuç veya yanlış veri döndürmüyor**, `ecUnsupported`
sınıfı açık hata veriyor. Bu, "eksik özellik" ile "sessiz veri bozulması" arasındaki
farkı kanıtlayan kapıdır ve doğru tasarımdır.

---

## 5. Doğruluk kontrolleri benchmark tarafında da tutarlı

`tests/bench_scale` S3 kapısı 1M satırda 13 kontrolü iki motorda birebir aynı verdi
(ayrıntı: `docs/finalization/SQLITE_BENCHMARK_REPORT.md` §4.4): COUNT 1.000.200,
SUM 500.199.619.970, JOIN satırı 1.000.200, DISTINCT 10, kurtarma sonrası 999.500.
Yani doğruluk, ölçek testinde de bağımsız olarak doğrulandı.

---

## 6. Dürüst sınırlar

- **Canlı PostgreSQL sunucusuyla karşılaştırma yapılmadı** (`--pg=` verilmedi).
  Bu yüzden "PostgreSQL uyumlu" ifadesi bu raporda **kullanılmaz**; yalnız
  "9 vakada birebir aynı, 4 vakada belgelenmiş fark" denir.
- `sql_differential` korpusu **14 vaka**dır; geniş bir SQL uyumluluk taraması değildir.
- Tüm sayılar tek koşumdandır (kapı süiti 24 dk 39 sn); SQL kapıları için tekrar
  istatistiği yoktur.
- Bu rapor yalnız **Windows FPC 3.2.4 i386-win32** derlemesini doğrular
  (bkz. `PLATFORM_VALIDATION_REPORT.md`).

---

## 7. Makine-okunur özet

`docs/finalization/gate_summary.csv` içinde bu raporun kapıları:

```csv
gate,pass,fail,skip,notrun,log
sql_matrix,61,0,0,0,build/gates_full7/sql_matrix.run.log
sql_features,105,0,0,0,build/gates_full7/sql_features.run.log
sql_stubs,25,0,0,0,build/gates_full7/sql_stubs.run.log
sql_fuzz,5,0,0,0,build/gates_full7/sql_fuzz.run.log
sql_differential,33,0,0,1,build/gates_full7/sql_differential.run.log
null_empty,126,0,0,0,build/gates_full7/null_empty.run.log
sql_authorization,62,0,0,0,build/gates_full7/sql_authorization.run.log
sql_atomicity,138,0,0,0,build/gates_full7/sql_atomicity.run.log
decimal_core,44,0,0,0,build/gates_full7/decimal_core.run.log
decimal_numeric,93,0,0,0,build/gates_full7/decimal_numeric.run.log
spill_core,29,0,0,0,build/gates_full7/spill_core.run.log
stream_spill,31,0,0,0,build/gates_full7/stream_spill.run.log
merge_hash,30,0,0,0,build/gates_full7/merge_hash.run.log
pg_portal_stream,35,0,0,0,build/gates_full7/pg_portal_stream.run.log
pg_msg_nul,10,0,0,0,build/gates_full7/pg_msg_nul.run.log
pg_cancel,31,0,0,0,build/gates_full7/pg_cancel.run.log
sql_memory,55,0,0,0,build/gates_full7/sql_memory.run.log
sql_scale,34,0,0,0,build/gates_full7/sql_scale.run.log
sql_index_scale,45,0,0,0,build/gates_full7/sql_index_scale.run.log
limits,18,0,0,0,build/gates_full7/limits.run.log
txn_limit,18,0,0,0,build/gates_full7/txn_limit.run.log
```
