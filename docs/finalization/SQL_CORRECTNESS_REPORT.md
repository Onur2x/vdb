> **Reviewed HEAD:** `239e471e2e75e6b96c55e2f7e01e7ded1a3a790f` (2026-12-20)
> **Güncel tam süit (HEAD `239e471`; 112 kapı listesi sabit):** Windows FPC 3.2.4 i386 `111 PASS / 1 SKIP / 0 FAIL` (`build/s9/gates_full32.log`, 4341 PASS / 0 FAIL / 11 SKIP alt kontrol), WSL FPC 3.2.2 `linux-x86_64` `108 PASS / 4 SKIP / 0 FAIL` (`build/s9/gates_wsl13.log`, taze çalışma dizini); Windows tek SKIP `pg_client_matrix` (gerçek PostgreSQL istemcisi yok); WSL SKIP'leri `pg_client_matrix`, `interop_external` (pyarrow yok), `fixtures_openssl`, `selftest_openssl` (OpenSSL DLL yolu verilmedi) — SKIP'ler PASS sayılmadı. Ara WSL logları (`gates_wsl11.log` eski artık dizin; `gates_wsl12.log` `repl_v3 d11` kilit zaman aşımı, aynı ikili 5 taze dizinde 270 PASS / 0 FAIL) silinmedi, tarihsel kayıttır. Makine okunur: `docs/finalization/gate_summary.csv` (112 satır, Windows koşusu) + `notrun_register.csv` (9 satır). Önceki Win32 3.2.2 / Win64 3.2.2 / WSL tur 6 / tur 10 / `7feddd3` sayıları bu HEAD'de yeniden koşulmadı (tarihseldir).
> **SKILL25 range DELETE/UPDATE (`write_gates`, 1 ısınma + 30 tekrar, `PROFILE_MATCH=yes`, `ERRORS=0`, Windows FPC 3.2.4 i386, Python 3.14.0, SQLite 3.50.4; ölçüm HEAD `da4f3e3`, sonrasında `239e471` yalnız `wal_limit` güvenlik düzeltmesi — ölçümler yeniden koşulmadı):** p50 VDB/SQLite oranı — Profil A (`DurableOnFlush=1` ↔ WAL+FULL): bulk 100K 2,467x, bulk 1M 2,889x, autocommit 10K 1,043x, autocommit 100K 1,081x, point_delete 1,077x, range_delete_500 1,489x, range_delete_10k 2,417x, range_delete_100k 2,566x, update_10k 2,259x, update_100k 2,558x (10/10 ≤3x PASS); Profil B (`DurableOnFlush=0` ↔ WAL+NORMAL): 2,417x, 2,856x, 2,790x, 2,378x, 2,248x, 2,963x, 2,892x, 2,549x, 2,544x, 2,653x (10/10 ≤3x PASS). Nihai ≤1,25x hedefi FAIL (0/10, oranlar ~1,49x–2,96x); Profil A p95/p99 `range_delete_10k` 4,158x/3,400x ve `update_100k` 3,545x/3,689x >3x. Karar: **`FAIL — WRITE PERFORMANCE STILL BLOCKING`** (ilk zorunlu ≤3x p50 kapısı ayrıca PASS). Çıktılar `build/s9/skill25_base_A/`, `skill25_base_B/` (baseline `bd09b6a`), `skill25_final_A/`, `skill25_final_B/`; ayrıntı `docs/finalization/SKILL25_RANGE_DML_REPORT.md`. Doğruluk: `tests/skill25_dml` 78 PASS / 0 FAIL (`build/s9/s25dml_run.log`, HEAD `da4f3e3`), WSL 14 zorunlu regresyon 14/14 PASS (`build/s9/s25_regs1.log`); `wal_limit` 25 PASS / 0 FAIL (`239e471`). Adalet sınırları: VDB `CheckpointBytes=8 MB` otomatik checkpoint vs SQLite WAL checkpoint zamanlaması birebir aynı değil; VDB WAL byte süreç içi sayaçla ölçülmedi (NOT-RUN), `wal_bytes` commit sonrası 0 raporlanır; `TPkOrdCache` prefill'de dolar; SQLite tarafı Python `sqlite3` `cur.execute`/commit süresidir. H31 geri alındı.
> **Son değişiklikler:** `0fb4bd3` (flat batch write-set), `bd09b6a` (page-local UPDATE doğruluk, CRC seal `InstallPage`, 100K gates), `da4f3e3` (`FreeEmptyPages` FindFrame yeniden okuma + `BatchDeleteWithOld` tek geçiş tombstone), `239e471` (`AddPending` LSN yükseltmesinde `PageSeal`; `wal_limit` kurtarma sonrası CRC hatası düzeldi). `docs/finalization/SKILL25_RANGE_DML_REPORT.md` bu HEAD'de eklenen SKILL25 teslim raporudur.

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

---

## SKILL23 §9 — SQL/PostgreSQL Uyumluluğu Turu (2026-12-17, HEAD `471bc068d3dff42ec4700bb74bd884c05956150b`)

> Yukarıdaki bölümler tarihseldir (gates_full7, 95 kapı). Bu bölüm güncel turdaki
> 112 kapılı süitin SQL kapılarına ve `sql_differential` sınıflandırmasına aittir.

### 9.1 Gerçek PostgreSQL istemcisi: dürüst durum

- WSL Ubuntu 22.04 ve Windows ortamında `psql`, `pg_config`, `libpq`, `psycopg2`,
  `pg8000` ve `pip` YOKTUR (`sudo -n` parola istiyor). Gerçek bir PostgreSQL
  sunucusuna bağlanıp sorgu koşturmak bu turda mümkün olmadı.
- Bu nedenle:
  - `pg_client_matrix`: 77 SKIP — "hiçbir gerçek istemci bulunamadı"; telemetri
    tarafı 15 OK / 0 FAIL / 1 SKIP; toplam `1 PASS, 0 FAIL, 6 SKIP`. **PASS sayılmadı.**
  - `sql_differential`: 33 PASS, 0 FAIL, `pg=not-run`. Canlı PG bacağı **NOT-RUN**.
  - PG protokolü (CancelRequest, portal streaming, prepared statements, connection
    reuse) tarafı: `pg_cancel` 31 PASS, `pg_portal_stream` 35 PASS, `pg_msg_nul`
    10 PASS — bunlar kendi harness'larıyla doğrulanan protokol testleridir,
    gerçek bir PostgreSQL sunucusuna karşı doğrulama DEĞİLDİR.
- Bu yüzden bu raporda "PostgreSQL uyumlu" ifadesi kullanılmaz.

### 9.2 `sql_differential` 4 farkının sınıflandırması

| Vaka | VDB davranışı | PostgreSQL (referans) | Sınıf | Öncelik |
|---|---|---|---|---|
| `null_order_asc` | ASC'de NULL'lar sonda (`1\|2\|`) | ASC'de NULL'lar başta (`\|1\|2`) | **Uyumluluk farkı (bilinçli? değil — belgelenmiş sıralama farkı)** | **P2** — `NULLS FIRST/LAST` yazmayan taşınabilir uygulamalar için |
| `groupby_alias` | `SELECT a... GROUP BY alias` → `ecColumnNotFound` | Kabul eder | **Bilinçli daha katı tasarım / uyumluluk eksiği** (sessiz yanlış sonuç yok, açık hata) | P3 |
| `substr_unsupported` | `SUBSTR` → `ecUnsupported 'bilinmeyen fonksiyon: SUBSTR'` | Destekli | **Uygulanmamış özellik** (sessiz boş sonuç değil, açık hata — `sql_stubs` 25 PASS bu tasarımı doğruluyor) | P2 (özellik) |
| `div_by_zero` | `ecMathError 'Sifira bolme hatasi'` | SQLSTATE `22012` | **Hata kodu/SQLSTATE uyumsuzluğu** (hata sınıfı doğru, SQLSTATE eşlemesi yok) | P3 |

Sınıflandırma özeti: 1 gerçek uyumluluk farkı (P2, `null_order_asc`), 1 bilinçli
daha katı tasarım (`groupby_alias`), 1 uygulanmamış özellik (`SUBSTR`), 1 hata
kodu/SQLSTATE farkı (`div_by_zero`). Hiçbiri veri bozulması veya sessiz yanlış
sonuç üretmez; üçü açık hata verir, biri (NULL sıralaması) sonuç kümesinin
sırasını etkiler.

### 9.3 112 kapılı süitte SQL kapıları (Windows 3.2.4 i386, HEAD `471bc06`)

`sql_matrix`, `sql_features`, `sql_stubs`, `sql_fuzz`, `sql_differential`,
`null_empty`, `sql_authorization`, `sql_atomicity`, `decimal_core`,
`decimal_numeric`, `spill_core`, `stream_spill`, `merge_hash`, `pg_portal_stream`,
`pg_msg_nul`, `pg_cancel`, `sql_memory`, `sql_scale`, `sql_index_scale`, `limits`,
`txn_limit` — tamamı **PASS** (0 FAIL). Ayrıntı `gate_summary.csv`.
WSL'de `pg_client_matrix` SKIP; SQL kapıları PASS.

### 9.4 Dürüst sınır

- Canlı PostgreSQL'e karşı hiçbir karşılaştırma yapılmadı; collation, numeric/decimal
  yuvarlama, date/time, isolation seviyeleri, `LIMIT/OFFSET` ve SQLSTATE eşlemesi
  gerçek PG ile karşılaştırılmadı.
- `sql_differential` korpusu 14 vakadır; geniş bir uyumluluk taraması değildir.
