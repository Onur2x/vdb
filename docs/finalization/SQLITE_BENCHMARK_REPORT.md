> **Reviewed HEAD:** `087fe5e6cfe87560949a7db6a4b9e721d08fc40c` (2026-12-18)
> **Güncel tam süit (tur 3, kaynak `87dd77d`; motor kodu sonrasında değişmedi — yalnız bağımsız `bench_10m` testi eklendi, 112 kapı listesi sabit):** 112 kapı → Windows FPC 3.2.4 i386 `111 PASS / 1 SKIP / 0 FAIL` (`build/s9/gates_full30.log`), Windows FPC 3.2.2 i386 `111 PASS / 1 SKIP / 0 FAIL` (`build/s9/gates_win322d.log`), Win64 FPC 3.2.2 `x86_64-win64` `111 PASS / 1 SKIP / 0 FAIL` (`build/s9/gates_win64d.log`), WSL FPC 3.2.2 `linux-x86_64` `108 PASS / 4 SKIP / 0 FAIL` (`build/s9/gates_wsl6.log`); 4341 PASS / 0 FAIL / 11 SKIP alt kontrol; tek SKIP nedeni `pg_client_matrix` (gerçek PostgreSQL istemcisi yok); WSL SKIP'leri `pg_client_matrix`, `interop_external` (pyarrow yok), `fixtures_openssl`, `selftest_openssl` (OpenSSL DLL yolu verilmedi). Makine okunur: `docs/finalization/gate_summary.csv` (112 satır) + `notrun_register.csv` (9 satır).
> **10M odaklı 64-bit test seti (`087fe5e`, `tests/bench_10m/bench_10m.lpr`):** Win64 FPC 3.2.2 `ppcx64` `x86_64-win64`, `B10M_10000000_r4` (C: çalışma dizini, `DurableOnFlush=0`, varsayılan 64 MB WAL): 310 s, **13 PASS / 0 FAIL**, RC=0; 10M toplu INSERT 67,68 s, ikincil indeks 30,00 s, bileşik indeks 32,27 s, nokta p50 58 µs, range p50 47,5 ms (1 uç tarama 8,755 s), COUNT(*) 3,35 s, GROUP BY 4,55 s, aggregate JOIN 25,37 s, UPDATE 1.000 satır 7,95 s, DELETE 100 satır 12,51 s, yedek 515.141.632 bayt/3,09 s, restore 7,60 s, recovery_open 7,82 s; RSS 4.812.259.328, tepe 6.469.918.720. `B10M_10000000_r1` (D: disk doldu, WAL yazma hatası) ve `r2` (RC=127 path) kanıtı korunur; `r3` sıralanmamış yüzdelik nedeniyle `r4` ile değiştirildi (tarihsel). **10M tam 42 fazlı SQLite karşılaştırmalı benchmark NOT-RUN.**
> **Aggregate JOIN 2M tavanı düzeltmesi (`87dd77d`):** `VDbExecutor.pas` `TryJoinAgg`/`EmitMatch` 2M eşleşme tavanı yalnız non-aggregate yolda kalır (aggregate satır materyalize etmez); sayaçlar Int64. Kırmızı `build/s9/lim_red_join` 28 PASS/3 FAIL (`L9a/L9c/L9e` `ecLimit JOIN sonucu cok buyuk`), yeşil `build/s9/lim_green` 31 PASS/0 FAIL (`L9a/L9c=2000100`, `L9b/L9d=ecLimit`, `L9e=0`).
> **Win64 büyük veri (`87dd77d` + `bench_scale` `VDB_BENCH_WAL_MAX_BYTES`):** FPC 3.2.2 `ppcx64` `x86_64-win64`; `B64_2000000_wal1g_r2` (63 s) ve `B64_5000000_wal1g_r2` (170 s), profil B (`DurableOnFlush=0` ↔ SQLite `synchronous=NORMAL`), `VDB_BENCH_WAL_MAX_BYTES=1 GiB` açıkça ayarlı: 42 faz, 11 PASS/0 FAIL, 13/13 doğruluk kontrolü iki motorda eşit, S7 4.999.500, S8 50/0, S8b doğru, S9 toplam=81.400 yanlış=0. 5M: RSS 2.514.391.040, tepe 4.245.078.016. Varsayılan 64 MB WAL tavanı tek büyük UPDATE'te yetmedi (`B64_2000000_r1`/`B64_5000000_r1` 14 fazda `WAL boyu siniri asildi` NOT-RUN kanıtı korunur).
> **32/64-bit denetimi tur 2 (`0b7aed3`):** Önceki kanıt korunur (WAL tampon sert tavanı, `InstallPage` `VDB_MAX_PAGES`, `NextLSN` sarma, `VDbIdxFile` 2 GB, `VDbUndo` Int64, Arrow/Events/Replication/ChangeLog sınırları; WSL Valgrind 11 hedef `build/s9/valgrind4/` 0 hata, 0 definitely lost).
> **SKILL23 turları ek kanıtlar:** 15 dk soak `build/s9/soak900g` (HEAD `3834f5a`) 12 PASS/0 FAIL; 1 saat soak `build/s9/soak3600a` (HEAD `471bc06`) 12 PASS/0 FAIL; WSL Valgrind Memcheck 11 hedef `build/s9/valgrind4/` 0 hata, 0 definitely lost; heaptrc 12 hedef (`build/s9/heaptrc/`); benchmark/SQLite A/B `bench_new`, `bench_extra_out`, `bench_workloads` (HEAD `471bc06`); 6h/24h soak, 10M tam benchmark, gerçek PostgreSQL, ARM/macOS/BSD, 32-bit Linux/big-endian NOT-RUN (`notrun_register.csv`).
> **STALE:** Bu belgenin aşağıdaki eski tarihli/SHA'lı bölümleri tarihsel kayıttır; güncel durum bu blokta ve sona eklenen SKILL23 bölümlerindendir.

# SQLite ile Adil Benchmark — VDB V3

**Tarih:** 2026-12-13 (ilk ölçüm) / 2026-12-13 (P1-A sonrası tazeleme)
**Kod tabani (commit):** `daa990a34168410d379599a9b272ac349e332644` (origin/main)
**Uygulanan program:** `VDB_V3_FINAL_SKILL.md` §4 (AŞAMA 2)
**Durum:** ölçümler tamam; sınıflandırma ve darboğaz analizi bu belgede.

> **Revizyon notu (P1-A/P1-C sonrası).** §1-§10 metni `daa990a` tabanlı **ilk** ölçümü
> anlatır ve tarihsel kayıt olarak **değiştirilmedi**. §8.1'de "kanıtlı" denen rollback
> kök nedeni artık **düzeltildi**; düzeltme sonrası taze 5k/100k ölçümü **§11**'de,
> düzeltme öncesi/sonrası karşılaştırması yine §11'de verilir. §11'in kod tabanı
> `7f5df19` + P1-A çalışma ağacıdır.

---

## 1. Yönetici özeti

Bu belge VDB ile SQLite'ı **aynı makinede, aynı veri kümesinde, aynı işlemlerle** karşılaştırır.
Kural: eşdeğer olmayan ayarlar aynı başlık altında karşılaştırılmaz (§4.1).

Üç sonuç öne çıkıyor:

1. **Yazma tarafı ciddi açık.** Tek satırlık bir `UPDATE` + `ROLLBACK` 1M satırda VDB'de
   40 saniye, SQLite'ta 11 mikrosaniye. Sebep kanıtlıydı: rollback'te ikincil indeksler
   veriden **yeniden kuruluyordu** (`VDbTable.pas` `TVTableDb.AbortBatch`). **Bu kök neden
   P1-A'da düzeltildi** (§11): 100k'da 178 s → **31 ms**, p50 3,4 s → **0,6 ms**, ve maliyet
   artık satır sayısıyla büyümüyor. Açık kapanmadı ama 100k'da 50x'e (SQLite'a karşı)
   indi; yazma yolunun geri kalanı (UPDATE/DELETE/commit) hâlâ 150-380x.
2. **Alt sorgu (`IN (SELECT ...)`) 100.000 satırda bellek tüketip çöküyor** (`Out of memory`,
   32-bit). 20.000 satırda sorgu başına 14,9 saniye. SQLite 100.000 satırda 6,5 ms.
3. **Okuma tarafı karışık.** `GROUP BY` neredeyse eşit (1,2x), **ikincil indeks araması
   VDB'de daha hızlı** (100k'da 8,7x), ama `PK aralık taraması`, `JOIN` ve `imleç akışı`
   1M'de 800-12.000 kat yavaş.

Depolama verimliliği eşit: 1M satırda VDB 48,64 MB, SQLite 48,51 MB (%0,27 fark).

**Bu belge bir başarı raporu değil.** VDB bugün SQLite'ın yerine geçebilecek bir motor değil;
hangi iş yüklerinde ne kadar geride olduğunu ölçen bir teşhis raporu.

---

## 2. Ortam (ölçüldü)

| Bileşen | Değer |
|---|---|
| İşletim sistemi | Microsoft Windows 11 Home Single Language 10.0.**26300** (build 26300) |
| CPU | AMD Ryzen 7 7730U with Radeon Graphics — 8 çekirdek / 16 mantıksal |
| RAM | 15,34 GB |
| Disk | WD PC SN740 SDDPNQD-512G-1006, **NVMe SSD**, 476,94 GB |
| D: sürücüsü | 228,59 GB toplam, 197,49 GB boş (ölçüm anında) |
| Derleyici | FPC **3.2.4**, `i386-win32` (32-bit) |
| Derleme bayrakları | `-MObjFPC -Scghi -O1 -g -l -vewnhibq` (`tests/run_gates.sh` ile aynı) |
| Ölçüm zamanı | 2026-12-12 23:32 — 2026-12-13 (yerel, +03:00) |

Ölçüm aracı `tests/bench_scale/bench_scale.lpr` + `tests/bench_scale/sqlite_scale.py`;
ek işlemler için `build/s9/bench_extra/` (VDB tarafı Pascal, SQLite tarafı Python,
**birebir aynı sabitler ve aynı işlem sırası**). Zaman kaynağı: `QueryPerformanceCounter`.

---

## 3. Profiller (adım adım, adlarıyla)

İki profil **ayrı ayrı** koşuldu; sonuçlar hiçbir yerde birbirine karıştırılmadı.

### Profil A — tam dayanıklılık (Test A)

| Ayar | VDB | SQLite |
|---|---|---|
| Günlük modu | WAL (yerleşik, `.wal`) | `journal_mode=WAL` |
| Senkronizasyon | `DurableOnFlush=1` (her commit'te fsync) | `synchronous=FULL` |
| Diğer PRAGMA'lar | — | `page_size`, `cache_size`, `temp_store`, `locking_mode`, `foreign_keys`, `mmap_size`: **ayarlanmadı, SQLite varsayılanı** |

Araç çıktısı: `DURABILITY=vdb:DurableOnFlush=1` + `PROFILE_MATCH=yes`.

### Profil B — dengeli (Test B)

| Ayar | VDB | SQLite |
|---|---|---|
| Günlük modu | WAL (yerleşik, `.wal`) | `journal_mode=WAL` |
| Senkronizasyon | `DurableOnFlush=0` (fsync checkpoint'e ertelenir) | `synchronous=NORMAL` |

Araç çıktısı: `DURABILITY=vdb:DurableOnFlush=0 (fsync checkpoint'e ertelenir)` + `PROFILE_MATCH=yes`.

> **Dürüst sınır:** Profil B'de iki motor da "commit'te fsync yok" anlamında eşleşir, ancak
> VDB'nin WAL'ı kendi uygulaması, SQLite'ınki kendi uygulamasıdır; checkpoint zamanlamaları
> birebir aynı değildir. Bu yüzden B'nin sayıları **yalnız B içinde** anlamlıdır.

---

## 4. Veri kümesi ve işlemler (her iki motorda aynı)

- Tablo `bench(id INTEGER PK, grp INTEGER, val INTEGER, txt TEXT)`; 100 satırlık `dim(id, name)`.
- Satır içeriği: `id` 0..N-1, `grp = id mod 100`, `val = id*... ` (her iki tarafta **aynı üretici formül**),
  `txt` sabit uzunluklu metin.
- `dim`: 100 satır, `id` 0..99.
- Ölçekler: **5.000, 100.000, 1.000.000** (üçü de koşuldu). **10.000.000 koşulamadı** — §9.
- Tekrarlar: 5k/100k için ısınma + 5 ölçüm; 1M için **tek koşum** (süre nedeniyle, §9).

### Bölüm 4.4 — doğruluk kontrolü (benchmark geçerlilik şartı)

Her ölçekte iki motorun 13 kontrolü karşılaştırıldı (`tests/bench_scale/bench_scale.lpr` S3 kapısı).
1M'de birebir aynı çıktı:

| Kontrol | VDB | SQLite |
|---|---|---|
| COUNT (yük sonrası) | 1.000.200 | 1.000.200 |
| SUM(val) | 500.199.619.970 | 500.199.619.970 |
| Aralık COUNT / SUM | 1.000 / 200.499.500 | 1.000 / 200.499.500 |
| GROUP SUM / COUNT SUM | 500.199.519.900 / 1.000.200 | aynı |
| JOIN satırı | 1.000.200 | 1.000.200 |
| ORDER ilk / son | 1.000.199 / 0 | 1.000.199 / 0 |
| DISTINCT grp | 10 | 10 |
| İmleç satırı | 1.000.200 | 1.000.200 |
| COUNT / SUM (UPDATE sonrası) | 1.000.200 / 500.199.619.970 | aynı |
| COUNT / SUM (DELETE sonrası) | 999.500 / 499.499.725.250 | aynı |
| Kurtarma sonrası satır | 999.500 | 999.500 |

**Sonuç: §4.4 doğruluk şartı sağlanıyor.** Sayılar tutmadığı hiçbir ölçek yok.
`backup` boyutu 48.640.000 (VDB) vs 48.508.928 (SQLite) — %0,27, aynı veri.

### §4.3'ün 25 işlemi — kapsam matrisi

| # | İşlem | Durum | Nerede |
|---|---|---|---|
| 1 | DB oluşturma | ölçüldü | `schema` |
| 2 | İlk tablo | ölçüldü | `schema` (aynı faz) |
| 3 | Toplu INSERT | ölçüldü, **iki varyant** | `bulk_insert` (autocommit) + `bulk_1tx` (tek transaction) |
| 4 | Tekli INSERT | ölçüldü | `single_insert` |
| 5 | Transaction içinde çoklu INSERT | ölçüldü | `bulk_1tx` (`bench_extra`) |
| 6 | PK nokta araması | ölçüldü | `point_lookup` |
| 7 | PK aralık taraması | ölçüldü | `range_scan` |
| 8 | İkincil indeks araması | ölçüldü | `index_lookup` (`bench_extra`) |
| 9 | Tam tablo tarama | ölçüldü | `scan` |
| 10 | COUNT | ölçüldü | `scan` (COUNT+SUM) |
| 11 | SUM | ölçüldü | `scan` |
| 12 | GROUP BY | ölçüldü | `group_by` |
| 13 | ORDER BY | ölçüldü | `order_by` |
| 14 | DISTINCT | ölçüldü | `distinct` |
| 15 | JOIN | ölçüldü | `join` |
| 16 | Alt sorgu | ölçüldü | `subquery` (`bench_extra`) |
| 17 | UPDATE | ölçüldü | `update` |
| 18 | DELETE | ölçüldü | `delete` |
| 19 | UPSERT | ölçüldü | `upsert` (`bench_extra`, `ON CONFLICT DO UPDATE`) |
| 20 | Backup | ölçüldü | `backup` |
| 21 | Restore | ölçüldü | `restore` |
| 22 | Açılış | ölçüldü | `recovery_open` + `close` |
| 23 | Kapanış | ölçüldü | `close` (`bench_extra`) |
| 24 | Checkpoint | **kısmi** | `close` WAL boyu 0'a iniyor; ayrı süre ölçülmedi |
| 25 | WAL büyümesi/temizlenmesi | ölçüldü (boy) | `WAL_AFTER_LOAD` / `WAL_AFTER_CLOSE` |

> **Dürüst sınır:** #24 checkpoint'in *süresi* ayrı ölçülmedi; kapanış süresinin içinde.
> Ölçülen tek şey checkpoint sonrası WAL boyunun 0 olması.

---

## 5. Ölçüm yöntemi (aynı tutulanlar ve tutulamayanlar)

Aynı: makine, disk, veri üretici formülü, satır sayısı, tablo/indeks tanımı, sorgu metinleri,
transaction sınırları (profil içinde), zaman kaynağı, yüzdelik hesabı.

Tutulamayan / eksik (dürüstçe):
- **CPU süresi** VDB tarafında süreç birikimlidir (`GetProcessTimes`); SQLite tarafında
  karşılığı yok. Bu yüzden CPU **karşılaştırılmadı**, yalnız VDB için ham değer verildi.
- **min/maks**: CSV'de yok; 5 tekrarda `bench_stats.csv` içinde var (medyan/min/maks).
- Ayrı ısınma turu yalnız 5k/100k tekrar koşularında var; 1M'de yok.
- Diskte sayfa önbelleği ısınması koşular arasında sıfırlanmadı (OS önbelleği).

---

## 6. Sonuçlar

Süreler faz toplamıdır (`total_us`); küçük olan hızlıdır. Sütun `VDB/SQLite`
1'den büyükse VDB yavaş, 1'den küçükse VDB hızlıdır. **Kalın** = 100x ve üzeri.

- **5.000 / 100.000:** ısınma koşusu hariç **5 ölçümün medyanı**
  (`build/s9/bench_stats.csv`; min/maks da orada).
- **1.000.000:** **tek koşum** (süre nedeniyle, bkz. §9.3).

> **Uyarı — `Toplu INSERT` satırı iki motoru eşit koşmuyor.** VDB her 100 satırda
> ayrı commit ediyor (autocommit), SQLite tek transaction kullanıyor (`sqlite_scale.py`).
> Adil ölçüm `bulk_1tx` olarak §6.7'de verildi. Bu satır yine de kendi başına
> anlamlıdır (varsayılan kullanım), ama **apples-to-apples değildir**.

#### Profil A — 5,000 satır (5 ölçümün medyanı)

| işlem | VDB | SQLite | VDB/SQLite |
|---|---:|---:|---:|
| DB olusturma + ilk tablo | 13.1 ms | 2.5 ms | 5.22x |
| Toplu INSERT (harness: VDB autocommit) | 527.0 ms | 3.8 ms | **140x** |
| Tekli INSERT | 193.1 ms | 70.8 ms | 2.73x |
| Ikincil indeks insasi (CREATE INDEX) | 18.8 ms | 1.6 ms | 11.7x |
| Bilesik indeks insasi (CREATE INDEX) | 40.6 ms | 1.6 ms | 25.2x |
| PK nokta aramasi | 73.0 ms | 1.6 ms | 46.8x |
| PK aralik taramasi | 56.5 ms | 1.2 ms | 48.6x |
| GROUP BY | 1.9 ms | 979 us | 1.95x |
| JOIN | 34.8 ms | 325 us | **107x** |
| ORDER BY | 5.5 ms | 1.5 ms | 3.76x |
| DISTINCT | 2.4 ms | 286 us | 8.32x |
| Imlec ile sonuc akisi | 6.6 ms | 1.7 ms | 3.88x |
| COMMIT (tek satir UPDATE x50) | 466.5 ms | 18.5 ms | 25.1x |
| ROLLBACK (tek satir UPDATE x50) | 3.71 s | 656 us | **5651x** |
| UPDATE (grp=2) | 248.8 ms | 1.4 ms | **180x** |
| Tam tarama COUNT+SUM | 2.6 ms | 236 us | 11.0x |
| DELETE (500 satir) | 287.3 ms | 1.0 ms | **281x** |
| Eszamanli okuyucu (400 op) | 92.4 ms | - | - |
| Eszamanli yazici (50 op) | 108.6 ms | - | - |
| Yeniden acilis / kurtarma | 16.1 ms | 1.7 ms | 9.52x |
| Backup | 2.8 ms | 1.5 ms | 1.84x |
| Restore | 19.1 ms | 1.4 ms | 13.2x |

#### Profil A — 100,000 satır (5 ölçümün medyanı)

| işlem | VDB | SQLite | VDB/SQLite |
|---|---:|---:|---:|
| DB olusturma + ilk tablo | 19.1 ms | 2.6 ms | 7.28x |
| Toplu INSERT (harness: VDB autocommit) | 14.87 s | 69.2 ms | **215x** |
| Tekli INSERT | 252.5 ms | 70.7 ms | 3.57x |
| Ikincil indeks insasi (CREATE INDEX) | 300.2 ms | 37.3 ms | 8.06x |
| Bilesik indeks insasi (CREATE INDEX) | 3.18 s | 29.1 ms | **109x** |
| PK nokta aramasi | 235.0 ms | 1.6 ms | **146x** |
| PK aralik taramasi | 1.70 s | 1.2 ms | **1370x** |
| GROUP BY | 56.0 ms | 37.0 ms | 1.51x |
| JOIN | 812.4 ms | 6.4 ms | **127x** |
| ORDER BY | 142.9 ms | 29.0 ms | 4.93x |
| DISTINCT | 74.3 ms | 7.1 ms | 10.5x |
| Imlec ile sonuc akisi | 3.32 s | 35.6 ms | 93.2x |
| COMMIT (tek satir UPDATE x50) | 431.3 ms | 18.5 ms | 23.3x |
| ROLLBACK (tek satir UPDATE x50) | 189.36 s | 640 us | **295873x** |
| UPDATE (grp=2) | 5.97 s | 26.7 ms | **224x** |
| Tam tarama COUNT+SUM | 34.7 ms | 4.2 ms | 8.19x |
| DELETE (500 satir) | 608.2 ms | 1.4 ms | **444x** |
| Eszamanli okuyucu (400 op) | 148.0 ms | - | - |
| Eszamanli yazici (50 op) | 327.8 ms | - | - |
| Yeniden acilis / kurtarma | 85.8 ms | 3.3 ms | 26.3x |
| Backup | 34.5 ms | 3.9 ms | 8.90x |
| Restore | 82.6 ms | 3.9 ms | 21.4x |

#### Profil B — 5,000 satır (5 ölçümün medyanı)

| işlem | VDB | SQLite | VDB/SQLite |
|---|---:|---:|---:|
| DB olusturma + ilk tablo | 12.4 ms | 1.5 ms | 8.00x |
| Toplu INSERT (harness: VDB autocommit) | 519.2 ms | 3.3 ms | **157x** |
| Tekli INSERT | 192.7 ms | 4.2 ms | 46.4x |
| Ikincil indeks insasi (CREATE INDEX) | 19.6 ms | 1.1 ms | 17.8x |
| Bilesik indeks insasi (CREATE INDEX) | 39.6 ms | 1.2 ms | 33.5x |
| PK nokta aramasi | 73.3 ms | 1.5 ms | 47.6x |
| PK aralik taramasi | 55.4 ms | 1.2 ms | 47.6x |
| GROUP BY | 1.9 ms | 963 us | 1.94x |
| JOIN | 34.2 ms | 318 us | **108x** |
| ORDER BY | 5.3 ms | 1.5 ms | 3.62x |
| DISTINCT | 2.4 ms | 283 us | 8.33x |
| Imlec ile sonuc akisi | 6.5 ms | 1.7 ms | 3.82x |
| COMMIT (tek satir UPDATE x50) | 455.3 ms | 1.6 ms | **294x** |
| ROLLBACK (tek satir UPDATE x50) | 3.66 s | 631 us | **5802x** |
| UPDATE (grp=2) | 229.0 ms | 872 us | **263x** |
| Tam tarama COUNT+SUM | 2.9 ms | 216 us | 13.5x |
| DELETE (500 satir) | 294.7 ms | 618 us | **477x** |
| Eszamanli okuyucu (400 op) | 91.1 ms | - | - |
| Eszamanli yazici (50 op) | 99.1 ms | - | - |
| Yeniden acilis / kurtarma | 13.0 ms | 1.7 ms | 7.82x |
| Backup | 2.7 ms | 1.4 ms | 1.92x |
| Restore | 19.7 ms | 1.5 ms | 13.6x |

#### Profil B — 100,000 satır (5 ölçümün medyanı)

| işlem | VDB | SQLite | VDB/SQLite |
|---|---:|---:|---:|
| DB olusturma + ilk tablo | 16.6 ms | 1.7 ms | 9.82x |
| Toplu INSERT (harness: VDB autocommit) | 14.57 s | 66.5 ms | **219x** |
| Tekli INSERT | 245.9 ms | 4.2 ms | 58.8x |
| Ikincil indeks insasi (CREATE INDEX) | 314.2 ms | 38.1 ms | 8.25x |
| Bilesik indeks insasi (CREATE INDEX) | 3.15 s | 27.9 ms | **113x** |
| PK nokta aramasi | 229.3 ms | 1.6 ms | **145x** |
| PK aralik taramasi | 1.66 s | 1.2 ms | **1392x** |
| GROUP BY | 53.8 ms | 36.2 ms | 1.49x |
| JOIN | 779.4 ms | 6.4 ms | **122x** |
| ORDER BY | 142.8 ms | 28.6 ms | 5.00x |
| DISTINCT | 71.3 ms | 6.8 ms | 10.5x |
| Imlec ile sonuc akisi | 3.12 s | 34.6 ms | 90.1x |
| COMMIT (tek satir UPDATE x50) | 431.1 ms | 1.2 ms | **349x** |
| ROLLBACK (tek satir UPDATE x50) | 190.24 s | 668 us | **284791x** |
| UPDATE (grp=2) | 5.92 s | 27.3 ms | **217x** |
| Tam tarama COUNT+SUM | 29.7 ms | 4.1 ms | 7.20x |
| DELETE (500 satir) | 642.0 ms | 1.0 ms | **618x** |
| Eszamanli okuyucu (400 op) | 146.8 ms | - | - |
| Eszamanli yazici (50 op) | 362.4 ms | - | - |
| Yeniden acilis / kurtarma | 83.2 ms | 3.4 ms | 24.5x |
| Backup | 33.6 ms | 4.2 ms | 8.08x |
| Restore | 83.4 ms | 4.0 ms | 20.6x |

#### Profil A — 1,000,000 satır (tek koşum)

| işlem | VDB | SQLite | VDB/SQLite |
|---|---:|---:|---:|
| DB olusturma + ilk tablo | 12.0 ms | 2.2 ms | 5.52x |
| Toplu INSERT (harness: VDB autocommit) | 101.91 s | 737.0 ms | **138x** |
| Tekli INSERT | 169.5 ms | 66.7 ms | 2.54x |
| Ikincil indeks insasi (CREATE INDEX) | 2.05 s | 277.6 ms | 7.37x |
| Bilesik indeks insasi (CREATE INDEX) | 34.40 s | 297.1 ms | **116x** |
| PK nokta aramasi | 69.0 ms | 1.6 ms | 44.5x |
| PK aralik taramasi | 12.09 s | 1.0 ms | **11958x** |
| GROUP BY | 427.3 ms | 356.0 ms | 1.20x |
| JOIN | 138.25 s | 61.0 ms | **2267x** |
| ORDER BY | 1.06 s | 274.5 ms | 3.88x |
| DISTINCT | 534.8 ms | 62.9 ms | 8.50x |
| Imlec ile sonuc akisi | 309.00 s | 322.7 ms | **957x** |
| COMMIT (tek satir UPDATE x50) | 635.7 ms | 16.9 ms | 37.6x |
| ROLLBACK (tek satir UPDATE x50) | 2046.33 s | 645 us | **3172609x** |
| UPDATE (grp=2) | 51.54 s | 258.0 ms | **200x** |
| Tam tarama COUNT+SUM | 402.7 ms | 41.3 ms | 9.75x |
| DELETE (500 satir) | 1.89 s | 1.9 ms | **1004x** |
| Eszamanli okuyucu (400 op) | 550.1 ms | - | - |
| Eszamanli yazici (50 op) | 1.95 s | - | - |
| Yeniden acilis / kurtarma | 648.6 ms | 9.4 ms | 69.2x |
| Backup | 244.1 ms | 22.0 ms | 11.1x |
| Restore | 550.3 ms | 23.8 ms | 23.1x |

#### Profil B — 1,000,000 satır (tek koşum)

| işlem | VDB | SQLite | VDB/SQLite |
|---|---:|---:|---:|
| DB olusturma + ilk tablo | 11.9 ms | 1.8 ms | 6.53x |
| Toplu INSERT (harness: VDB autocommit) | 101.26 s | 725.3 ms | **140x** |
| Tekli INSERT | 181.7 ms | 3.3 ms | 54.3x |
| Ikincil indeks insasi (CREATE INDEX) | 2.27 s | 273.1 ms | 8.31x |
| Bilesik indeks insasi (CREATE INDEX) | 37.13 s | 284.1 ms | **131x** |
| PK nokta aramasi | 71.2 ms | 1.6 ms | 45.5x |
| PK aralik taramasi | 13.16 s | 1.1 ms | **12411x** |
| GROUP BY | 550.1 ms | 362.3 ms | 1.52x |
| JOIN | 149.08 s | 62.0 ms | **2404x** |
| ORDER BY | 1.20 s | 278.8 ms | 4.30x |
| DISTINCT | 594.5 ms | 63.4 ms | 9.38x |
| Imlec ile sonuc akisi | 277.05 s | 330.0 ms | **840x** |
| COMMIT (tek satir UPDATE x50) | 481.3 ms | 3.1 ms | **154x** |
| ROLLBACK (tek satir UPDATE x50) | 2179.12 s | 594 us | **3668552x** |
| UPDATE (grp=2) | 51.45 s | 247.5 ms | **208x** |
| Tam tarama COUNT+SUM | 430.1 ms | 53.0 ms | 8.11x |
| DELETE (500 satir) | 1.86 s | 1.5 ms | **1230x** |
| Eszamanli okuyucu (400 op) | 537.2 ms | - | - |
| Eszamanli yazici (50 op) | 838.9 ms | - | - |
| Yeniden acilis / kurtarma | 593.5 ms | 9.1 ms | 64.9x |
| Backup | 243.3 ms | 23.6 ms | 10.3x |
| Restore | 555.0 ms | 25.3 ms | 22.0x |

### 6.7 Ek işlemler (`bulk_1tx`, ikincil indeks araması, alt sorgu, UPSERT, kapanış)

`bench_scale`'de olmayan 5 işlem ayrı bir araçla ölçüldü (`build/s9/bench_extra/`,
VDB tarafı Pascal + SQLite tarafı Python, **aynı sabitler, aynı işlem sırası**:
`BATCH=100`, `DIM=100`, `LOOKUP_REPS=500`, `SUBQ_REPS=10`, `UPSERT_REPS=200`).
Süreler faz toplamıdır (µs), tekrar sayısı `ops` sütununda.
**Bu tablodaki her değer tek koşumdur** (5k/100k `r2`/`r3`, 1M `r3`); §6 ana tablolarındaki
5 tekrar medyanlarıyla küçük farklar gösterebilir. 1M `subquery`/`upsert` bilerek atlandı
(`BENCH_EXTRA_SKIP`), çünkü 100k'da OOM kanıtlanmıştı.

#### Profil A (tam dayanıklılık)

| İşlem | Ölçek | VDB | SQLite | VDB/SQLite |
|---|---|---:|---:|---:|
| Tek transaction'da toplu INSERT (`bulk_1tx`, 1 tx) | 5.000 | 415,3 ms | 3,59 ms | **116x** |
| | 100.000 | 8,76 s | 61,2 ms | **143x** |
| | 1.000.000 | **133,7 s** | 835,5 ms | **160x** |
| İkincil indeks araması (500 sorgu) | 5.000 | 9,67 ms | 6,91 ms | 1,40x |
| | 100.000 | **12,66 ms** | 109,6 ms | **0,12x (VDB 8,7x hızlı)** |
| | 1.000.000 | **17,60 ms** | 1.586,5 ms | **0,011x (VDB 90x hızlı)** |
| Alt sorgu `val IN (SELECT id FROM dim)` (10 sorgu) | 5.000 | 18,14 s | 3,41 ms | **5316x** |
| | 100.000 | **ölçülemedi (OOM)** | 65,3 ms | — |
| | 1.000.000 | ölçülmedi (bilinen OOM) | 1,12 s | — |
| UPSERT `ON CONFLICT(id) DO UPDATE` (200) | 5.000 | 2,43 s | 65,2 ms | 37,3x |
| | 100.000 | **ölçülemedi (OOM)** | 78,9 ms | — |
| | 1.000.000 | ölçülmedi (bilinen OOM) | 81,8 ms | — |
| Kapanış (`close`) | 5.000 | 15,95 ms | 2,29 ms | 6,96x |
| | 100.000 | 88,49 ms | 1,55 ms | **57,1x** |
| | 1.000.000 | 420,99 ms | 4,88 ms | **86,2x** |

#### Profil B (dengeli)

| İşlem | Ölçek | VDB | SQLite | VDB/SQLite |
|---|---|---:|---:|---:|
| `bulk_1tx` | 5.000 | 480,9 ms | 3,36 ms | **143x** |
| | 100.000 | 8,32 s | 60,1 ms | **139x** |
| | 1.000.000 | **133,6 s** | 759,4 ms | **176x** |
| İkincil indeks araması | 5.000 | 10,46 ms | 7,31 ms | 1,43x |
| | 100.000 | **10,60 ms** | 111,3 ms | **0,095x (VDB 10,5x hızlı)** |
| | 1.000.000 | **16,90 ms** | 1.538,5 ms | **0,011x (VDB 91x hızlı)** |
| Alt sorgu | 5.000 | 25,33 s | 3,04 ms | **8335x** |
| | 100.000 | **ölçülemedi (OOM)** | 66,6 ms | — |
| | 1.000.000 | ölçülmedi (bilinen OOM) | 940,0 ms | — |
| UPSERT | 5.000 | 3,12 s | 4,53 ms | **688x** |
| | 100.000 | **ölçülemedi (OOM)** | 17,4 ms | — |
| | 1.000.000 | ölçülmedi (bilinen OOM) | 6,09 ms | — |
| Kapanış | 5.000 | 20,30 ms | 2,35 ms | 8,64x |
| | 100.000 | 72,58 ms | 1,76 ms | **41,2x** |
| | 1.000.000 | 388,06 ms | 4,95 ms | **78,4x** |

> **Dürüst notlar**
> - 100.000 ve üzerinde VDB `subquery`/`upsert` **ölçülemedi**: 100.000'de her iki profilde
>   de `Out of memory` (bkz. §8.2). 1M'de bu iki faz bilerek atlandı
>   (`BENCH_EXTRA_SKIP=subquery,upsert`), çünkü aynı hatanın tekrarlanacağı 100k'da kanıtlanmıştı.
>   Bu satırlardaki SQLite değerleri **karşılaştırma değil**, yalnız referanstır.
> - VDB `bulk_1tx` 1M'de 133,7 s / 1M satır = **134 µs/satır**; 100k'da 87,6 µs/satır.
>   Yani satır başına maliyet ölçekle **artıyor** (indeks büyüdükçe bakım maliyeti).
> - 1M VDB veri+indeks boyu (`close` sonrası) **67,8 MB**; `ix_bench_grp` ikincil indeksi
>   ayrı `.dix` dosyasında tutuluyor.
> - `index_lookup` VDB'de indeks araması 500 sorguda 17 µs/sorgu; SQLite'ta 1M'de 3,17 ms/sorgu.
>   Bu, indeks **aramasının** hızlı olduğunu gösterir; sorun indeks **bakımında** (§8.1).


---

## 7. Sınıflandırma (§4.5, iş yükü bazında — tek genel skor yok)

Sınıf, **1M ölçeğindeki** orana göre verilir (§4.5): 0-10% yakın, 10-25% iyileştirme
gerekli, 25-50% belirgin açık, >50% ciddi açık. 5k ve 100k yan sütunlarda **eğilimi**
göstermek için var; sınıf onlardan türetilmedi. Tek bir genel skor **yok**.
5k/100k sütunları **5 ölçümün medyanından**, 1M sütunu **tek koşumdan** hesaplandı.

| İşlem | 5k | 100k | 1M | 1M sınıfı |
|---|---:|---:|---:|---|
| DB oluşturma + ilk tablo | 5,22x | 7,28x | 5,52x | Ciddi açık |
| Toplu INSERT (autocommit, harness) | **140x** | **215x** | **138x** | Ciddi açık |
| Tekli INSERT | 2,73x | 3,57x | 2,54x | Ciddi açık |
| İkincil indeks İNŞA | 11,7x | 8,06x | 7,37x | Ciddi açık |
| Bileşik indeks İNŞA | 25,2x | **109x** | **116x** | Ciddi açık |
| PK nokta araması | 46,8x | **146x** | 44,5x | Ciddi açık |
| PK aralık taraması | 48,6x | **1370x** | **11958x** | Ciddi açık |
| GROUP BY | 1,95x | 1,51x | 1,20x | İyileştirme gerekli |
| JOIN | **107x** | **127x** | **2267x** | Ciddi açık |
| ORDER BY | 3,76x | 4,93x | 3,88x | Ciddi açık |
| DISTINCT | 8,32x | 10,5x | 8,50x | Ciddi açık |
| İmleç sonuç akışı | 3,88x | 93,2x | **957x** | Ciddi açık |
| COMMIT (tek satır UPDATE) | 25,1x | 23,3x | 37,6x | Ciddi açık |
| ROLLBACK (tek satır UPDATE) | **5651x** | **295873x** | **3172609x** | Ciddi açık |
| UPDATE (toplu) | **180x** | **224x** | **200x** | Ciddi açık |
| Tam tarama + COUNT/SUM | 11,0x | 8,19x | 9,75x | Ciddi açık |
| DELETE (toplu) | **281x** | **444x** | **1004x** | Ciddi açık |
| Eşzamanlı okuyucular (4×100) | — | — | — | SQLite satırı yok (tek motor) |
| Eşzamanlı yazıcılar (2×25) | — | — | — | SQLite satırı yok (tek motor) |
| Açılış / kurtarma | 9,52x | 26,3x | 69,2x | Ciddi açık |
| Backup | 1,84x | 8,90x | 11,1x | Ciddi açık |
| Restore | 13,2x | 21,4x | 23,1x | Ciddi açık |

### 7.1 Sınıflandırmanın dürüst okuması

- **Yakın (0-10%) tek bir işlem yok.** `GROUP BY` en yakın: 1M'de %20, 100k'da %51, 5k'da %95.
  Buna "yakın" değil "iyileştirme gerekli" demek doğru olan.
- **Ciddi açık (>%50) 20 işlemde.** Bunların bir kısmı **harness eşitsizliğinden**
  (bulk_insert: VDB N/100 autocommit, SQLite tek commit) — düzeltilmiş ölçüm §6.7'de
  `bulk_1tx` ve o da 1M'de 160x, yani fark gerçek.
- **Ölçek büyüdükçe kötüleşenler** ayrı bir sınıf: `range_scan` (48,6x → 1.370x → 11.958x),
  `JOIN` (107x → 127x → 2.267x), imleç akışı (3,9x → 93x → 957x). Bu üçü doğrusal bir
  sabit katsayı değil, **algoritmik** bir sorun işareti (§8.5, P1-D — hipotez düzeyinde).
- **Dalgalananlar (tek yön yok):** `PK nokta araması` 46,8x → 146x → 44,5x;
  `Tekli INSERT` 2,73x → 3,57x → 2,54x; `İkincil indeks İNŞA` 11,7x → 8,06x → 7,37x.
  Bunlarda "ölçekle düzeliyor/kötüleşiyor" demek **veriye aykırı** olur; sabit bir
  katsayı mertebesinde kalıyorlar.
- **Ölçülemeyen iki satır** (`concurrent_readers/writers`) SQLite tarafında karşılığı
  olmadığı için oran verilmedi; VDB'nin mutlak süreleri §6 tablolarında var.
  Bunlar **PASS değil, kapsam dışı** sayılır.

### 7.2 Profil B'de değişen tek şey

Aynı tablo B için hesaplandığında sınıflar **değişmiyor**: `durable=0` + `synchronous=NORMAL`
`tx_rollback`'i düzeltmiyor (175,75 s vs 186,55 s @100k). Yani bu açıkların hiçbiri
**fsync/commit dayanıklılık ayarının** sonucu değil; yürütme yolunun kendisinde.

---

## 8. Darboğaz analizi (kanıtlı olanlar ve olmayanlar)

§4.5 "önce profil çıkar, sonra düzeltme yap" der. Aşağıda **kanıtlı** olanlarla
**kanıtlanmayan** hipotezler ayrı ayrı yazılı. Hiçbir düzeltme bu turda yapılmadı:
FINAL_SKILL §2 bu aşamada yalnız kanıt/teşhis ister; düzeltmeler AŞAMA 12'de (P1/P2/P3).

### 8.1 `tx_rollback` — en ağır ve **kanıtlı** (P1-A)

Ölçülen iş: `BEGIN` → `UPDATE bench SET val = val + 1 WHERE id = k` → `ROLLBACK` (tek satır).

| Ölçek | VDB (p50) | SQLite (p50) |
|---|---:|---:|
| 5.000 | 63 ms | ~11 µs |
| 100.000 | 3,19 s | 11 µs |
| 1.000.000 | **39,97 s** | 11 µs |

VDB doğrusal büyüyor, SQLite sabit. Kanıt kodda:

- `VDbTable.pas` → `TVTableDb.AbortBatch` (satır 8079-8123): geri almada her tablonun
  **her indeksini `BuildOneIndex` ile veriden yeniden kuruyor** (satır 8119-8122).
- Aynı desen `RebuildIndexes` (10885-10905).
- Kodun kendi yorumu (8080-8082): *"abort nadir, maliyet onemsiz"* — OLTP'de bu varsayım yanlış.
- `VDbSql.pas:1847-1849` da tasarımı doğruluyor: ROLLBACK'te indeksler veriden yeniden kurulur.
- KV katmanındaki `TVDb.AbortBatch` (`VDbCore.pas:5005-5032`) **ucuz**: undo replay + temizlik.
  Pahalılık tablo/indeks katmanında.

Yani maliyet = `n_satır × indeks_sayısı`. Düzeltme yönü: indeks değişikliklerini de
undo etmek (shadow/undo kaydı), veriden tam yeniden kurma yerine.

> **DURUM: DÜZELTİLDİ (P1-A).** Bu teşhisin önerdiği undo günlüğü uygulandı:
> `TIdxUndoEntry` + `IdxUndoApply` (`VDbTable.pas`), `TVDbBTree.FindEntry`, ve
> `AbortBatch` hızlı yolu. `BuildOneIndex` döngüsü artık yalnız günlük geçersizse
> (DDL / savepoint / limit aşımı) çalışıyor. Ölçüm ve kırmızı→yeşil kanıt: **§11**.
> Kapı: `tests/index_rollback` (53 kontrol).

### 8.2 `subquery` — **kanıtlı** davranış, 100k'da çöküyor (P1-B)

Sorgu: `SELECT COUNT(*) FROM bench WHERE val IN (SELECT id FROM dim)` (dim 100 satır).

| Ölçek | VDB | SQLite |
|---|---:|---:|
| 1.000 | 239 ms | 54 µs |
| 2.500 | 729 ms | 130 µs |
| 5.000 | 1,82 s | 341 µs |
| 20.000 | 14,87 s | koşulmadı |
| 100.000 | **`Out of memory` — sonuç yok** | 6,5 ms |

- 20x satırda 62x süre → **O(n^1,4-1,5)**, yani iç sorgu her dış satır için yeniden
  değerlendiriliyor ve sonuç kümesi birikiyor gibi davranıyor.
- 100.000'de **32-bit adres alanı tükeniyor**; profil A ve B'de **aynı** (motor hatası,
  dayanıklılık ayarıyla ilgisi yok). Doğruluk doğru: 5k'da sonuç 100 satır (beklenen).
- `bench_extra.out`'ta `STATUS=ERROR`, `ERROR=Out of memory`; CSV'de `subquery` ve
  `upsert` fazları yok, `close` var (istisna subquery adımında atıldı).
- Düzeltme yönü: `IN (alt sorgu)`'yu bir kez değerlendirip hash kümesine al, sonucu akıt;
  semi-join planı. Yeni özellik değil, mevcut sorgunun doğru yürütülmesi.

### 8.3 `bulk_insert` — harness eşitsizliği + **gerçek** satır maliyeti (P2)

`bench_scale` iki motoru burada eşit koşmuyor:

- VDB: her 100 satırlık `INSERT` ifadesi **ayrı autocommit** (`bench_scale.lpr:766-781`)
  → 1M'de 10.000 commit + fsync.
- SQLite: tüm satırlar tek `con.commit()` (`sqlite_scale.py:90-99`) → 1 transaction.

Bu yüzden `bulk_insert` satırı **apples-to-apples değil** ve §6 tablosunda öyle işaretlendi.
Adil ölçüm `bulk_1tx` (`bench_extra`, tek transaction):

| Ölçek | VDB `bulk_1tx` | SQLite | Oran |
|---|---:|---:|---:|
| 1.000 | 82,6 ms | 1,19 ms | 69x |
| 5.000 | 415,3 ms | 3,59 ms | 116x |
| 100.000 | **8,76 s** (A) / 8,32 s (B) | 61,2 ms | **143x** |

Adil koşuda da fark büyük. Ayrıca autocommit (13,76 s) → tek transaction (8,76 s)
yalnızca **%36** kazanç: yani fsync/commit maliyeti baskın değil, satır başına
~88 µs'lik gerçek yazma maliyeti var (indeks bakımı + undo + sayfa işleme).
Önceki "fark tamamen commit sınırıdır" hipotezi **kısmen** doğruydu; bu raporda düzeltildi.

### 8.4 İkincil indeks araması — VDB **daha hızlı** (olumlu bulgu)

`SELECT COUNT(*) FROM bench WHERE grp = k` (indeks kurulduktan sonra, 500 tekrar):

| Ölçek | VDB | SQLite | Sonuç |
|---|---:|---:|---|
| 5.000 | 9,67 ms | 6,91 ms | 1,4x yavaş |
| 100.000 | **12,66 ms** | 109,6 ms | **8,7x hızlı** |
| 5.000(B) | 9,55 ms | 4,43 ms | 2,2x yavaş |
| 100.000(B) | **10,60 ms** | 111,3 ms | **10,5x hızlı** |

Doğruluk: dönen satır sayısı `n/10` (5k→500, 100k→10.000) her iki motorda aynı.
Bu, B+Tree ikincil indeks aramasının **doğru ve hızlı** olduğunu gösteriyor; sorun
indeks **aramasında** değil, indeks **bakımında** (§8.1) ve tarama yollarında (§8.5).
Abartmamak gerekir: bu tek sorgu biçimi; genel okuma performansı §6'da.

### 8.5 `JOIN`, `range_scan`, imleç akışı — **hipotez** (P1-D)

| İşlem | 5k | 100k | 1M | Karşılaştırma başına maliyet (5k→1M) |
|---|---:|---:|---:|---|
| JOIN | 115x | 84x | **2267x** | 67 ns → 55 ns → **1,38 µs** |
| PK aralık taraması | 56x | 1048x | **11958x** | — |
| İmleç akışı | 4,4x | 61,6x | **957x** | — |

100k'dan sonra sıçrama var; sabit katsayılı bir yavaşlık değil. Kodda plan seçimi
`VDbExecutor.pas:24928-24962`: (1) sağ kolonda PK/indeks varsa indeksli nested loop,
(2) INNER/LEFT eşitlikte hash join, (3) aksi halde **klasik nested loop (tam tarama × tam tarama)**.
`VdbJoinPrefersHash` (24939-24946) hash'i tercih edebiliyor.

**Neden kanıtlanmadı:** `EXPLAIN QUERY PLAN` çıktısı bu turda alınmadı. Hipotez şu:
1M'de plan hash join yerine klasik nested loop'a düşüyor veya sonuç kümesi tamamen
materyalize ediliyor. **Bu bir hipotezdir, bulgu değildir.** AŞAMA 12'de `EXPLAIN` ile
doğrulanmadan düzeltme yapılmamalı.

### 8.6 `close` (kapanış) — P3

| Ölçek | VDB | SQLite |
|---|---:|---:|
| 5.000 | 15,9 ms | 2,29 ms |
| 100.000 | 88,5 ms (A) / 72,6 ms (B) | 1,55 ms / 1,76 ms |

Kapanışta WAL checkpoint + temizlik var (`WAL_AFTER_CLOSE=0` doğrulandı). Oran 7-57x.
Düşük öncelik: kapanış tek seferlik bir işlem.

### 8.7 `upsert` (`ON CONFLICT DO UPDATE`) — destekli ve doğru

Tüm ölçeklerde `VDB_<n>_UPSERT_OK=1` (satır sayısı korunuyor, `val0=1`), SQLite'ta da aynı.
Oran ~28-37x (1.000: 28x; 100.000: VDB 2,43 s vs SQLite 78,9 ms). Yani sözdizimi
`VDbParser.pas` `ParseOnConflict` (3005-3007, 3245-3299) ile gerçekten çalışıyor;
"ölçülemedi" değil, **yavaş**.

### 8.8 Profil çıkarma durumu (dürüst)

- **Yapılan:** kod okuma + ölçek eğrisi (5k/100k/1M/20k) + faz bazında süre ayrıştırma.
  `tx_rollback` ve `subquery` için kök neden **kod satırıyla** gösterildi.
- **Yapılmayan:** derleyici/satır düzeyinde örnekleme profili (sampling profiler),
  `EXPLAIN QUERY PLAN`, bellek ayırıcı istatistikleri. Bunlar olmadan
  JOIN/range_scan/result_stream için verilen neden **hipotez** kalır.

---

## 9. Koşulamayanlar (NOT-RUN) ve dürüst sınırlar

### 9.1 10.000.000 satır — KOŞULMADI

`SIZE 10000000 NOT-RUN` her koşu logunda basılıyor. Gerekçe **ölçüme dayanıyor**, tahmine değil:

1M'de tek başına harcanan süreler (Profil A):

| Faz | 1M süresi |
|---|---:|
| `tx_rollback` (50 tekrar) | 2046,33 s (34 dk) |
| `result_stream` | 309,00 s |
| `join` | 138,25 s |
| `bulk_insert` | 101,91 s |
| `update` | 51,54 s |
| `index_composite` | 34,40 s |
| `range_scan` | 12,09 s |
| **toplam koşu** | **59 dk 23 sn** (yalnız VDB tarafı; SQLite tarafı eklenince ~47-60 dk) |

10M'de bu fazların çoğu **satır sayısıyla doğrusaldan daha hızlı** büyüyor
(bkz. §7 ve §8 — rollback O(n·indeks), JOIN/range_scan/result_stream süperlineer).
Doğrusal varsayımla bile tek bir 10M koşusu >10 saat eder; süperlineer davranışla
bu süre katlanır. Ayrıca:

- Ölçüm aracı **32-bit** (`i386-win32`); 1M'de RSS 420 MB, tepe 706 MB. 10M'de
  veri kümesi tek başına ~486 MB'ı aşar ve `subquery` fazı 100k'da bile OOM veriyor.
- Makinede 15,34 GB RAM var; sayfa önbelleği + 32-bit adres alanı sınırı birlikte
  güvenilir bir 10M koşusuna izin vermiyor.

**FINAL_SKILL §4.2 açıkça yasaklıyor:** *"Daha küçük sonuçlardan 10 milyon kayıt
performansı çıkarma."* Bu yüzden burada 10M için **hiçbir sayı üretilmedi ve hiçbir
sonuç çıkarılmadı**; yalnız koşulamadığı bildiriliyor. **PASS sayılmaz.**

### 9.2 Uzun soak — KOŞULMADI

`SOAK 1h / 6h / 24h NOT-RUN` — AŞAMA 3'e aittir, bu raporda yer almaz.

### 9.3 1M tekrar sayısı

§4.3 "en az 5 tekrar + ayrı ısınma" ister. 5k/100k için bu **sağlandı**
(ısınma + 5 ölçüm, `build/s9/bench_stats.csv`). 1M için tek koşu ~47-59 dk sürdüğünden
5 tekrar + ısınma profil başına ~4,5 saat (A+B ~9 saat) eder; bu bütçe
**onaylanmadığı için 1M tek koşum olarak kaldı** ve bu, raporda açık bir sınır olarak
yazılıyor. 1M sayıları tek ölçümdür; %5-10 düzeyinde koşular arası sapma beklenmelidir.

### 9.4 Diğer eksikler

- `#24 Checkpoint` süresi ayrı ölçülmedi (kapanış süresinin içinde).
- CPU süresi iki motor arasında karşılaştırılamadı (VDB'de `GetProcessTimes` birikimli).
- `subquery` ve `upsert` 100k üzerinde VDB tarafında ölçülemedi (OOM, bkz. §8).

---

## 10. Ham veri ve yeniden üretim

### 10.1 Birleşik CSV

`docs/finalization/BENCHMARK_RESULTS.csv` — 304 satır, uzun biçim:

```
profile,engine,size,phase,ops,total_us,p50_us,p95_us,p99_us
```

- `profile` = `A` (FULL/durable=1) veya `B` (NORMAL/durable=0)
- `phase` = işlem adı (`bulk_insert`, `tx_rollback`, `bulk_1tx`, `subquery`, `upsert`, `close`, …)
- 5k/100k satırları **tek koşumdan** (ilk ölçüm) gelir; 5 tekrar medyanları ayrı dosyada.

Üretici: `build/s9/merge_bench.py` (4 `bench_scale` CSV'si + 12 `bench_extra` CSV'si).

### 10.2 Tekrar istatistikleri (5k / 100k)

`build/s9/bench_stats.csv` — 168 satır (4 profil×ölçek × 42 faz):

```
profile,engine,size,phase,ops,reps,total_us_median,total_us_min,total_us_max,total_us_mean,p50_median,p95_median,p99_median
```

- `reps=5` (ısınma koşusu `run00_warmup` median dışında)
- Üretici: `build/s9/aggregate_reps.py`
- Ham tekrarlar: `build/s9/bench_reps/<PROF>/5000_100000/run00_warmup|run01..run05/`

### 10.3 Ham koşu dizinleri

| Profil / ölçek | Dizin | İçerik |
|---|---|---|
| A 5k+100k | `build/s9/bench/A/5000_100000/` | `bench_scale.csv/.json/.out`, `run.log` |
| A 1M | `build/s9/results/A_1000000/` | `bench_scale.csv/.json/.out`, `run.log` |
| B 5k+100k | `build/s9/results/B_5000_100000/` | `bench_scale.csv/.json/.out`, `run.log` |
| B 1M | `build/s9/results/B_1000000/` + `build/s9/bench/B/1000000/` | `bench_scale.*`, `run.log` (**S8 FAIL**) |
| A extra 5k/100k | `build/s9/bench_extra_out/A/5000/r2`, `.../A/100000/r2` | `bench_extra_vdb.csv`, `bench_extra_sqlite.csv`, `.out` |
| A extra 1M | `build/s9/bench_extra_out/A/1000000/r3` | aynı (`SKIPPED=subquery,upsert`) |
| B extra 5k | `build/s9/bench_extra_out/B/5000/r3` | aynı |
| B extra 100k | `build/s9/bench_extra_out/B/100000/r2` | aynı (**subquery OOM**) |
| B extra 1M | `build/s9/bench_extra_out/B/1000000/r3` | aynı (`SKIPPED=subquery,upsert`) |

### 10.4 Yeniden üretim

```bash
# 5 tekrar + ısınma (5k/100k)
build/s9/bench_scale_reps.sh A 5000,100000 6
build/s9/bench_scale_reps.sh B 5000,100000 6
C:\Python314\python.exe build/s9/aggregate_reps.py

# bench_extra (tek koşum)
build/s9/bench_extra_run.sh A 5000,100000 r1
build/s9/bench_extra_run.sh B 5000,100000 r1
```

Bu betikler `build/` altındadır ve **commit edilmez**; rapordaki sayılar commit'li
`tests/bench_scale/` aracıyla da (tek koşum olarak) yeniden üretilebilir.

### 10.5 Ölçüm bütünlüğü notları

- **B 1M koşusu S8 kapısında FAIL'dir** (eşzamanlı açılış, bkz. §8 / `OPEN_ISSUES.md` P1-C).
  Bu koşunun faz sayıları **geçerlidir** (doğruluk kontrolleri §4.4'te birebir aynı),
  ancak **kapı olarak PASS sayılmaz**.
- Hiçbir ölçüm değeri elle düzeltilmedi; hiçbir satır silinmedi.
- `SKIP`/`NOT-RUN` satırları **PASS sayılmadı**.

---

## 11. P1-A / P1-C sonrası taze ölçüm (2026-12-13)

Bu bölüm, §1-§10'daki ilk ölçümden **sonra** yapılan iki kaynak düzeltmesinin
etkisini ölçer. Kod tabanı: `7f5df19` + P1-A çalışma ağacı (henüz commit edilmedi).

- **P1-A** — rollback'te indekslerin veriden yeniden kurulması kaldırıldı; yerine
  transaction bazlı undo günlüğü geldi (`VDbTable.pas`, `VDbBTree.FindEntry`).
- **P1-C** — eşzamanlı açılışta WAL DB kimliği okuması artık çağıranın `BusyMs`
  bütçesini kullanıyor (`VDbPageWal.DeriveDbId` deadline döngüsü). §8'deki
  "B 1M S8 FAIL" satırının nedeni buydu; `build/s9/bench_fix2/b1m2` koşusunda
  **PASS** (bkz `OPEN_ISSUES.md` P1-C).

### 11.1 Düzen

| | Değer |
|---|---|
| Profil | **B** (VDB `DurableOnFlush=0` / SQLite `synchronous=NORMAL`) |
| Araç | `tests/bench_scale/bench_scale.lpr` (değişmedi) |
| Önce | `build/s9/bench3/B/5000_100000{,_r2,_r3}` — **3 koşu medyanı** |
| Sonra | `build/s9/bench3/B/5000_100000_p1a` — **1 koşu** |
| Komut | `build/s9/bench_s22_cmp.sh B 5000,100000 p1a` → 19 PASS / 0 FAIL |
| Tablo | `build/s9/cmp_before_p1a.md`, `build/s9/cmp_after_p1a.md` |

### 11.2 Asıl sonuç: `tx_rollback`

| Ölçek | Önce (p50) | Sonra (p50) | Kazanç |
|---|---:|---:|---:|
| 5.000 | 115,1 ms | **0,62 ms** | 186x |
| 100.000 | 3.400,8 ms | **0,61 ms** | 5.576x |
| 1.000.000 | 42.319 ms (42,3 s) | **< 1 ms** (kapı: 0 ms) | > 40.000x |

Toplam (50 işlem):

| Ölçek | Önce | Sonra |
|---|---:|---:|
| 5.000 | 5,89 s | **31,7 ms** |
| 100.000 | 178,08 s | **30,7 ms** |

Kritik ayrıntı: **p50 artık satır sayısına bağlı değil** (5000'de 0,62 ms, 100k'da
0,61 ms, 1M'de < 1 ms). Eski davranış `n_satır` ile doğrusal büyüyordu. Bu, kazancın
gürültü değil **yapısal** olduğunun kanıtıdır.

1M kabul testi (`build/s9/p1a_1m.sh`, `VDB_IR_N=1000000`):
`BILGI R9 n=1000000 p50=0 ms`, `SONUC: 53 PASS, 0 FAIL` — SKILL22 §2'nin
"p50 < 5 ms" kabul ölçütü karşılandı.

SQLite'a karşı oran 100k'da **264.996x → 50,4x** oldu. Açık kapandı ama sıfırlanmadı:
kalan ~600 µs, sabit bir maliyet (transaction açma/kapama + KV undo replay).

### 11.3 100.000 satır — tüm fazlar, önce (3 koşu medyanı) vs sonra (1 koşu)

| İşlem | Önce VDB | Sonra VDB | SQLite | Önce oran | Sonra oran |
|---|---:|---:|---:|---:|---:|
| sema | 19,7 ms | 10,5 ms | 1,5 ms | 10,8x | 7,0x |
| toplu INSERT (1000 autocommit) | 17,80 s | 11,32 s | 61,4 ms | 255,7x | 184,5x |
| tek INSERT (200) | 310,3 ms | 188,7 ms | 3,5 ms | 63,6x | 54,6x |
| ikincil indeks kur | 452,0 ms | 209,2 ms | 35,4 ms | 11,2x | 5,9x |
| bileşik indeks kur | 3,53 s | 2,97 s | 25,2 ms | 127,5x | 118,1x |
| nokta okuma (500) | 220,4 ms | 140,0 ms | 1,6 ms | 138,1x | 89,3x |
| PK aralık taraması (20) | 1,99 s | 1,14 s | 1,1 ms | 1.752x | 1.090x |
| GROUP BY | 68,6 ms | 41,5 ms | 32,5 ms | 1,93x | 1,27x |
| JOIN | 951,3 ms | 541,0 ms | 5,8 ms | 145,1x | 93,1x |
| ORDER BY | 198,6 ms | 106,9 ms | 26,2 ms | 6,89x | 4,08x |
| DISTINCT | 89,3 ms | 52,9 ms | 6,4 ms | 11,8x | 8,26x |
| büyük sonuç akışı | 3,99 s | 2,13 s | 32,3 ms | 114,8x | 66,0x |
| COMMIT (50) | 644,6 ms | 343,4 ms | 1,1 ms | 520,2x | 305,8x |
| **ROLLBACK (50)** | **178,08 s** | **30,7 ms** | 610 µs | **264.996x** | **50,4x** |
| UPDATE | 4,93 s | 3,63 s | 24,7 ms | 168,1x | 147,2x |
| tam tarama | 27,1 ms | 22,7 ms | 3,9 ms | 6,40x | 5,85x |
| DELETE | 524,2 ms | 344,9 ms | 907 µs | 555,9x | 380,3x |
| eşzamanlı okuma (4x100) | 131,3 ms | 132,5 ms | — | (tek motor) | (tek motor) |
| eşzamanlı yazma (2x25) | 319,4 ms | 274,2 ms | — | (tek motor) | (tek motor) |
| yeniden açılış | 78,4 ms | 58,2 ms | 3,0 ms | 26,8x | 19,7x |
| yedekleme | 30,7 ms | 21,2 ms | 3,6 ms | 8,10x | 5,83x |
| geri yükleme | 74,0 ms | 58,2 ms | 3,4 ms | 20,3x | 17,1x |

### 11.4 Dürüst sınırlar (bu bölümün)

- **Yalnız `tx_rollback` yapısal olarak açıklanabilir.** Diğer satırlardaki iyileşme
  (ör. toplu INSERT 17,80 s → 11,32 s) **P1-A'ya atfedilemez**: bu fazlar rollback
  yapmıyor. Muhtemel neden makine yükü / disk önbelleği farkıdır. "Önce" üç koşunun
  medyanı, "sonra" **tek** koşudur; bu yüzden tek koşum farkı ölçüm gürültüsü sayılmalı.
- Tek koşum olması nedeniyle "sonra" sütunu için saçılma aralığı **yok**.
- `nokta okuma` ve `aralık tarama` hâlâ 89x / 1.090x — P1-A bunlara dokunmaz (P1-D).
- `subquery` bu koşumda ölçülmedi (P1-B açık).
- 1M için "sonra" değeri `tx_rollback` dışında ölçülmedi; §11.2'deki 1M satırı
  yalnız rollback kabul testidir (`tests/index_rollback`),
  tam `bench_scale` 1M koşusu değil.
- Depolama ve doğruluk değişmedi: `tests/index_rollback` R8 indeksli arama == tam
  tarama, R1-R7 satır verisi birebir.

### 11.5 Regresyon (P1-A sonrası, hepsi yeşil)

`wal_recovery` 27/0 · `multi_writer` 12/0 · `wal_crash` PASS · `kv_wal` PASS ·
`sql_matrix` 61/0 · `sql_differential` 33/0 (pg=not-run) · `btree_integrity` 152/0 ·
`page_integrity` 14/0 · `index_rollback` 53/0 · `wal_db_id` 12/0 ·
`events_delivered` 81/0.

Kapı sayısı **95 → 98** (`wal_db_id`, `events_delivered`, `index_rollback` eklendi);
P1-D/1 ile `pk_index_agg` de eklenince **99** oldu. Tam koşu
`build/s9/gates_full9.log` = **95 PASS, 4 SKIP, 0 FAIL**; `gate_summary.csv` ve
`notrun_register.csv` bu koşudan makine ile tazelendi (`build/s9/gate_summary9.py`).

---

## 12. P1-D sonrası taze ölçüm (2026-12-13)

P1-D, PK aralığında plan seçimini düzeltir: dar dilim (nokta, onlarca satır) PK
indeksinden, geniş dilim akışlı tam taramadan okunur. Bölüm iki turludur, çünkü
ilk tur gerçek iş yükünü bozdu ve bu ancak benchmark ile görüldü.

### 12.1 P1-D/1: kapı yeşil, gerçek iş yükü kırmızı

| Ölçek | `range_scan` p50 (taban) | P1-D/1 sonrası | Oran |
|---|---:|---:|---:|
| 5.000 | 2.355 µs | 20.296 µs | 8,62x kötü |
| 100.000 | 57.195 µs | 254.563 µs | 4,45x kötü |

P1-D/1 "PK'yı sınırlayan koşul varsa akışlı yolu kapat" diyordu; oysa 100.000
satırlık tabloda 1000 satırlık (%1) dilim için akışlı tam tarama indeksten
**3,1x**, seq taramadan **5,9x** hızlıydı (birebir şema sondası,
`build/s9/p1d_bench_probe/`: akışlı 57,2–63,8 ms, PK indeks 198,0 ms, seq 375,5 ms).
Neden: akışlı yol WHERE'i derlenmiş ham ağaçla (TRawTree) çözer, genel yol satır
başına `EvalBool` öder.

### 12.2 P1-D/2: maliyet karşılaştırması

`VDbCost.pas` `VdbPkIndexBeatsStream(RowCount, EstRows)` +
`VDB_C_STREAM_ROW = 5.0`; `VDbExecutor.pas` WHERE'den PK dilimini çıkarır
(`VdbPkSliceFromWhere`, BETWEEN/=/</<=/>/>=) ve `PkSliceBeatsStream` ile karar
verir. Sonuç kümesi değişmez (kapı A9 tam tarama ile karşılaştırır).

### 12.3 Gerçek benchmark — gerileme kapandı

Taze exe, `bench_s22_cmp.sh B 5000,100000 p1d3` (19 PASS / 0 FAIL):

| Faz (p50) | p1a taban | p1d3 | Oran |
|---|---:|---:|---:|
| 5.000 `range_scan` | 2.355 µs | **2.361 µs** | 1,00x |
| 100.000 `range_scan` | 57.195 µs | **54.377 µs** | 0,95x |
| 5.000 `point_lookup` | 119 µs | 121 µs | 1,02x |
| 100.000 `point_lookup` | 280 µs | 298 µs | 1,06x |
| 100.000 `group_by` | 41.450 µs | 40.402 µs | 0,97x |
| 100.000 `tx_commit` | 6.769 µs | 7.044 µs | 1,04x |
| 100.000 `tx_rollback` | 609 µs | 626 µs | 1,03x |

PK dilimi kazancı korunuyor: `pk_index_agg` nokta aggregate 8,2 ms → **225 µs**,
10.000 satırlık aralık 1.347 ms → **15,1 ms**; plan etiketleri geniş `Seq Scan`,
dar/nokta `Index Scan using <t>_pkey`. `range_scan` tabana döndü.

### 12.4 Dürüst sınırlar (bu bölümün)

- **Ölçüm tuzağı belgelendi:** `bench_s22_cmp.sh` exe'yi yeniden derlemiyordu;
  P1-D/2 sonrası ilk koşu (`p1d2`) bayat exe ile 5,2x gerileme gösterdi. Betiğe
  kaynak zaman damgasına bakan tazelik kontrolü + otomatik derleme eklendi
  (yorumda tuzağın tarihi ve nedeni yazılı). `p1d`, `p1d2` satırları bu yüzden
  tarihsel/bayat kayıttır, silinmedi.
- Kalibrasyon sabitleri (`VDB_C_STREAM_ROW`, `VDB_C_PK_FETCH`, `VDB_C_PRED_ROW`)
  tek makinede ölçüldü; başka donanımda kırılma noktası kayabilir.
- İkincil indekslerde stats'sız CBO hâlâ iyimser (P1-D kapsamı dışı;
  `VDB_C_IDX_FETCH` `SE11` beklentisini bozacağı için dokunulmadı).
- **Kapı sayıları:** P1-D/2 koduyla 99 kapılık suite yeniden derlenip koşuldu
  (`gates_full10.sh`) → 95 PASS, 4 SKIP, 0 FAIL; `gate_summary.csv` aynı
  (`gate_summary10.py`, 3.882 kontrol). `pk_index_agg` A4/A6b zamanlama
  kontrolleri sınırdadır: suite derlemesiyle aynı anda koşarsa yanlış kırmızı
  üretir (boş makinede 14 PASS / 0 FAIL).

---

## 13. P1-B sonrası taze ölçüm (2026-12-13)

Bu bölüm, `IN (SELECT ...)` alt sorgusundaki süperlineer maliyeti ve 100k'daki
`Out of memory` hatasını kapatan kaynak düzeltmesinin ölçümünü verir.

### 13.1 Kök neden (ölçümle)

İki kusur üst üste biniyordu:

1. `EvalExpr` alt sorguyu `SubResult(sel, Row, ColNames)` ile çağırıyordu; önbellek
   yalnız `OuterRow = nil` iken çalıştığı için **ilgisiz** alt sorgu her dış satır
   için yeniden koşuyordu (ve dış satır bağlamı sonucu bozabiliyordu).
2. INT/BOOL kolonlarda hash kovası yoktu; `ct <> VCT_STR` dalı her dış satır için
   M satırlık **çizgisel** tarama yapıyordu → O(N×M).

Aynı kusur `ANY/SOME/ALL` ve `EXISTS`/skaler alt sorgu dallarında da vardı.

### 13.2 Düzeltme

- `FInSetInt`: INT kanonik kovası (`IntToStr` anahtarı); çevrilemeyen değer varsa
  `''` işaretçisi ile tip duyarlı çizgisel yola güvenli düşüş (`'5.0'`/`'5'`
  semantiği korunur).
- İlgisiz alt sorgular `SubResult(..., nil, nil)` ile bir kez değerlendirilir →
  önbellek devreye girer (`IN`, `ANY/ALL`, `EXISTS`/skaler).

### 13.3 Sonuç (aynı sonda, `build/s9/p1b_probe`, dim = 100)

| Ölçek | Önce | Sonra |
|---|---:|---:|
| 5.000 | 1,70 s | **12,1 ms** |
| 20.000 | 14,64 s | **48,1 ms** |
| 100.000 | **Out of memory** | **252,7 ms** |
| 200.000 | — | **550,2 ms** |
| 1.000.000 | — | **2,78 s** (OOM yok, heap 49,2 MB sabit) |

Referans `val < 100` 209-230 µs. Alt sorgu boyutu 1/10/100/1000 satır için
20k dış satırda 1.575 / 1.618 / 1.696 / 2.341 µs → maliyet M'ye bağlı değil.

### 13.4 Dürüst sınırlar (bu bölümün)

- Kırmızı→yeşil kanıtı geçici `-dVDB_P1B_OLD` define'ı ile üretildi (eski yol
  kodda bırakılmadı): kırmızı 20k = 16,17 s, `A5` yanlış sonuç (0 yerine 3).
- Genel satır-satır değerlendirme yolu akışlı yoldan ~10x pahalı; akışlı yol IN
  alt sorgusunu desteklemiyor (ayrı iş).
- SQLite 100k'da ~6,5 ms → VDB hâlâ ~39x. 32-bit 1M'de 2,78 s > 500 ms hedefi.
- Ölçümler tek makinede; RSS ölçümü bu FPC/Windows kurulumunda yok (heap
  `TotalAllocated` + 1M'de sabit heap kullanıldı).

---

## 14. Yazma yolu sonrası taze ölçüm (2026-12-14)

Bu bölüm, commit yolundaki üç maliyet kaynağını ve ikincil indekste bulunan bir
**doğruluk** hatasını kapatan düzeltmelerin ölçümünü verir. Ayrıntılı kök neden
`docs/finalization/OPEN_ISSUES.md` §P1-E.

### 14.1 Kök nedenler (ölçümle)

Tek satırlık autocommit `UPDATE` 100k satırda **6,4-7,0 ms**; aynı iş transaction
içinde satır başına ~0,34 ms. Parçalı sonda (`build/s9/w1_probe`):

| Aşama | Ölçüm |
|---|---:|
| `TB peek` (indeks meta okuma) | 3-8 ms |
| `TB treecommit` | 0 ms |
| `flushdisk` toplamı | 4-6 ms |
| backend `CM prep/wal/maint/await` | ~0-1 ms |

1. **W-2:** `CommitBatch`, `DurableOnFlush=0` iken de her commit'te WAL fsync
   ediyordu (`Flush` yolu bayrağa uyuyordu). Ölçülen fsync sayısı 1 → **0**.
2. **W-3:** Her commit'te indeks meta sayfaları dosya **yeniden açılarak**
   okunuyordu; okuma açık akıştan yapılır oldu (ayrıntı: OPEN_ISSUES §P1-E).
3. **W-1:** Disk indeksinin kendi commit fsync'i `DurableOnFlush` sözleşmesine
   bağlandı (varsayılan tam dayanıklılık korunur).
4. **W-4 (doğruluk):** İki oturum arka arkaya commit ettiğinde ikincil indeksten
   okuyan sorgu sessizce eksik sonuç döndürüyordu (önbellekteki indeks tutucusu
   damga doğrulaması yapılmadan kullanılıyordu). Düzeltme: her erişimde
   memory-mapped `.gen` damgası okunur; bayatsa indeks yeniden açılır.

### 14.2 Sonuç — gerçek bench (`B` profili, 100k)

`build/s9/bench_s22_cmp.sh B 5000,100000 w2` (VDB `DurableOnFlush=0`,
SQLite `synchronous=NORMAL`):

| Faz | Önce (p50) | Sonra (p50) | Kazanç |
|---|---:|---:|---:|
| `tx_commit` | 7.044 µs | **841 µs** | 8,4x |
| `single_insert` | 819 µs | **483 µs** | 1,7x |
| `tx_commit` toplam (50 op) | 349.057 µs | **46.795 µs** | 7,5x |
| `bulk_insert` (100k, autocommit ölçümü) | 9,24 s | 8,91 s | ~%4 |
| `tx_rollback` | 626 µs | 635 µs | değişmedi |

Sonda (`build/s9/w1_probe`, N=100k, `DurableOnFlush=0`): tek indeksli UPDATE
**895 µs**, fsync=0; indekssiz kolon 532 µs; tek DELETE 476 µs; 200 UPDATE tek
tx 347 µs/satır; 200 UPDATE indekssiz tabloda 115 µs/satır. `DurableOnFlush=1`
profilinde tek UPDATE fsync=3 → sözleşme korunur.

### 14.3 Dürüst sınırlar (bu bölümün)

- `bulk_insert` (P2) ve `close` (P3) **kapanmadı**; satır başına maliyet ve
  kapanış checkpoint'i ayrı iş.
- Kazanç `tx_commit` hâlâ SQLite'ın üstünde (841 µs vs ~40-60 µs); kazanç
  commit başına sabit maliyetlerden (WAL, meta) geliyor, satır işlemeden değil.
- Ölçümler tek makinede, `B` profili; `A` (tam dayanıklılık) profili bu turda
  yeniden koşulmadı (fsync sayacı sonda ile doğrulandı).
- Kapı zamanlama eşiği kullanmaz (fsync ve peek **sayacı** ile deterministik);
  makine yükünden bağımsız.

## 15. Toplu yazma (P2) sonrası taze ölçüm (2026-12-14)

Bu bölüm, tek transaction içinde toplu `INSERT` maliyetini satır başına ~88 µs'den
indiren düzeltmenin ölçümüdür. Ayrıntılı kök neden `docs/finalization/OPEN_ISSUES.md`
§P2.

### 15.1 Kök neden (ölçümle)

Sonda `build/s9/w2_probe` (N=100k, tek tx, 100'lük çok satırlı `INSERT`,
`DurableOnFlush=0`):

| Vaka | Satır başına | Not |
|---|---:|---|
| PK'li çok satırlı INSERT | 85-92 µs | hedef yol |
| PK'siz (aynı tablo) | 85 µs | PK indeks bakımı maliyet değil |
| `SkipDupCheck=True` | 3,2-3,7 µs | ~81 µs tamamen `FKvB.Exists` |
| `Be.Exists` tek başına | 78-89 µs/çağrı | tx içinde ve dışında aynı |
| Exists içi engine/set/map/RecordRead/Contains/SnapView | 0,03-0,06 µs/satır | asıl iş bedava |
| `FEngCs.Enter` + `Leave` | ~80 µs/çağrı | kilit/dal maliyeti DEĞİL |

`FEngCs` kapısı zaten `ar:hold` hızlı yoluna giriyordu (100.003 çağrıda 100.002'si
hold, dosya kilidi yok). Maliyet, kapının her geçişinde çalışan teşhis defteri
`TVdbPageStore.NoteL` içindeydi: `LockLogOn` **her çağrıda**
`Trim(GetEnvironmentVariable('VDB_LOCKLOG'))` yapıyordu (~18 µs × satır başına ~5
çağrı). Düzeltme: ortam değişkeni süreç başına bir kez çözülüp önbelleğe alınır
(`GLockLogCache`), davranış değişmez.

### 15.2 Sonuç — gerçek bench (`B` profili, 100k)

`build/s9/bench_s22_cmp.sh B 5000,100000 p2` (VDB `DurableOnFlush=0`, SQLite
`synchronous=NORMAL`):

| Faz | Bölüm 14 (p50) | Şimdi (p50) | Kazanç |
|---|---:|---:|---:|
| `bulk_insert` (100k, tek tx) | 8,91 s | **518.744 µs** | 17,2x |
| `single_insert` | 483 µs | **107 µs** | 4,5x |
| `point_lookup` | 284 µs | **37 µs** | 7,7x |
| `tx_commit` | 841 µs | **436 µs** | 1,9x |
| `tx_rollback` | 635 µs | **189 µs** | 3,4x |
| `update` (tam tablo) | 3,53 s | **2,53 s** | 1,4x |
| `delete` (toplu) | 315 ms | **256 ms** | 1,2x |
| `concurrent_readers` (400) | 131 ms | **50 ms** | 2,6x |

5.000 satırda `bulk_insert` 436.907 → **22.363 µs** (19,5x). Okuma fazlarındaki
kazanç da aynı kökten: okuma yolu da her geçişte `NoteL` çağırıyordu.

SQLite ile fark (100k `bulk_insert`): **518.744 µs vs 59.364 µs → 8,7x**
(önceki 150x'den). Kalan fark satır başına ~4,6 µs; satır başına maliyet artık
SQLite'ın 100-200 katı değil, tek haneli katı.

### 15.3 Dürüst sınırlar (bu bölümün)

- **P2 kök neden 2 bu turda kapandı (§22):** ikincil indekse toplu yazım P4 `c40fcd6` toplu
  yeniden inşası (`RebuildDiskIdxBulk`/`BuildSorted`, ≥512 işlem) ile 85,09 µs/satırdan
  10,76-13,81 µs/satıra düştü; güçlendirilmiş `bulk_insert` kapısı bu turda `RebuildDiskIdxBulk`
  içinde gerçek bir `SetLength` hatası (karışık tx'te sessiz eksik indeks girdisi) buldu ve
  düzeltildi (§22).
- `update`/`delete` satır başına yolu hâlâ yavaş (2,53 s / 256 ms); bu bölümdeki
  düzeltme onları yalnız teşhis defteri payı kadar hızlandırdı.
- P3 (`close` 88,5 ms) değişmedi (§16).

---

## 16. Kapanış yolu (P3) sonrası taze ölçüm (2026-12-14)

Kapanışta checkpoint + WAL budama **kaldırılmadı** (tek dosya sözleşmesi, `WAL_AFTER_CLOSE=0`);
yalnız maliyeti ölçülüp bir kısmı düşürüldü. Ayrıntılı kök neden `OPEN_ISSUES.md` §P3.

### 16.1 Kapanış bütçesi (sonda `build/s9/p3_probe`, 100k)

| Katman / parça | Süre |
|---|---:|
| `TVTableDb.Destroy` (`FMemIdx.Free` ~12-15 ms + `FreeIdxSkips` ~7-8 ms) | ~21-23 ms |
| checkpoint `recover` (WAL taraması + sayfa uygulama) | 26,5 → **23,7 ms** |
| checkpoint `flush` (kirli sayfa yazımı) | ~8,7 ms |
| checkpoint `trunc` (`FWal.Truncate` + fsync) | ~5,8 ms |
| `DropSideFiles` (`.idx`/`.wal` silme) | ~5,8-6,4 ms |
| `TVDbPageStore.Close` (ikinci flush + trim) | ~1,9 ms |

`recover` içi: başlık 1,6 ms + yük 2,7 ms + CRC 2,3 ms + bekleyen liste 3,4 ms + 1157 tekil
sayfa uygulaması 5,8 ms + döngü/konum ~5,7 ms. Yani gerçek okuma yalnız ~4,3 ms; **küçük
`ReadFile` çağrıları varsayımı ölçümle çürütüldü.**

### 16.2 Düzeltme — döngü koşulundaki `FStream.Size`

`TVdbPageWal.Recover` döngüsü her karede `FStream.Size` okuyordu; `THandleStream.Size` her
erişimde `FileSeek(0, soFromEnd)` yapar (1164 kare). Boy döngüden önce bir kez `scanEnd`'e
alınır. Semantik değişmez: tarama sırasında dosya yalnız büyür ve büyüme sonraki artımsal
taramada (`FScanPos`) görülür. Kazanç: `recover` 26,5 → 23,7 ms.

### 16.3 Sonuç — gerçek bench (`A` profili, 100k, `bench_extra`)

| Faz | Önce | Şimdi | SQLite |
|---|---:|---:|---:|
| `close` | 88.489 µs | **42.563 µs** (2,08x) | 1.527 µs |
| `bulk_1tx` | 367.494 µs | 376.347 µs | 60.465 µs |
| `index_lookup` (500) | 10.090 µs | 9.916 µs | 110.803 µs |
| `subquery` (10) | 3.274.576 µs | 2.792.063 µs | 64.209 µs |
| `upsert` (200) | 21.263.065 µs | 18.627.642 µs | 75.050 µs |

Kapanış hâlâ SQLite'ın ~27,9 katı; fark artık tamamen yukarıdaki gerçek işlerden geliyor
(tablo yıkımı + checkpoint G/Ç'si), tek bir hata noktasından değil.

### 16.4 Dürüst sınırlar (bu bölümün)

- **Tablo yıkımı (~21-23 ms) kapatılmadı:** 100k girişlik bellek indeksi ve skiplist düğümleri
  tek tek serbest bırakılıyor. Arena/toplu serbest bırakma ayrı, riskli bir tasarım işi.
- `checkpoint flush`/`trunc` gerçek G/Ç'dir; kaldırılamaz (veri kaybı riski).
- Test yardımcılarındaki kapanış sızıntısı (`OpenEnv` managed-record dönüşü) düzeltildi; bu,
  altı kapıyı **güçlendirdi** — artık kapanış gerçekten çalışıyor.
- Yeni kalıcı kapı `tests/bulk_insert` zamanlama eşiği kullanmaz; doğruluk
  (satır sayıları, indeks sayımı, rollback, kalıcılık) ile karar verir.

## 17. Çok satırlı UPDATE (P4) sonrası taze ölçüm (2026-12-15)

Tek cümlelik çok satırlı `UPDATE` (100k tablo, `UPDATE bench SET val = val + 1 WHERE grp = 2`,
~9.980 satır) satır başına ~253 µs ile DELETE'in ~94 katı maliyetindeydi. Kök neden ölçümle
bulundu: daraltma ve satır döngüsü ucuzdu; zamanın tamamı commit içindeki **satır başına
`Tree.Remove` + `Tree.Insert`** idi (yaprak `DecodeLeaf`/`SetLeaf`, ~220 µs/satır).
Ayrıntılı kök neden ve düzeltme `OPEN_ISSUES.md` §P4.

### 17.1 Sonuç — gerçek bench (`B` profili, 100k, elma-elma)

| Faz | Önce (`B/5000_100000_p2`) | Şimdi (`B/100000_p5`) | Değişim |
|---|---:|---:|---:|
| **`update`** | **2.528.487 µs** | **671.242 µs** | **3,8x** |
| `delete` | 256.356 µs | 296.277 µs | ~1,16x kötü |
| `bulk_insert` | 518.744 µs | 530.137 µs | ~1,02x kötü |
| `tx_commit` | 28.380 µs | 28.484 µs | eşit |
| `tx_rollback` | 9.812 µs | 10.747 µs | ~1,1x kötü |

`A` profilinde `update` 669.082 µs (aynı mertebe). İzli sonda ölçümü (3,44 s → 0,636-0,668 s)
gerçek bench ile tutarlı.

### 17.2 VDB / SQLite (aynı koşu, `A/100000_p5`)

| Faz | VDB | SQLite | Oran |
|---|---:|---:|---:|
| `update` (~9.980 satır) | 669.082 µs | 26.095 µs | **~25,6x** (önce ~97x) |
| `delete` (~95k satır) | 289.483 µs | 1.267 µs | ~228x |
| `bulk_insert` | 913.933 µs | 64.972 µs | ~14x |
| `tx_commit` | 82.031 µs | 17.067 µs | ~4,8x |

UPDATE'teki fark bir çırpıda 97x'ten 25,6x'e indi; **kapanmadı**.

### 17.3 Dürüst sınırlar (bu bölümün)

- **Kalan ~250 ms skiplist uygulaması kapatılmadı:** bellek indeksi kanoniktir ve bekleyen kümeden
  beslenir; ertelenirse okuma yolunun "pending" semantiği değişirdi.
- **`Tree.All` ~150 ms:** 100k girdiyi string'lere çözmek. İkili (binary) sayfa kopyalayan bir yol
  tasarım değişikliği ister.
- `BuildSorted` 20-35 ms; artık çökme matrisine dahil (`DIX_CRASH_MID_PAGES`/`PRE_PAGE`/`POST_PAGE`).
- `delete` ve `tx_rollback` bu turda ~%10-16 yavaşladı (ölçüm gürültüsü mü, skiplist ertelemesinin
  yan etkisi mi ayrıca ölçülmedi). Küçük ve **tek yönlü olmayan** fark; P4 kazancının yanında
  kabul edilebilir, ama kayıt altında.
- Kalan fark esas olarak SQLite'ın B-tree sayfasını **yerinde** güncellemesinden gelir; VDB'nin
  "tek dosya + ayrı `.dix` + damga guard'ı" sözleşmesi korunarak kapatılması ayrı bir tasarım işi.

## 18. P5 — oturum içi bellek indeksinin damgası (2026-12-15)

Bu tur bir **performans** turu değil, **doğruluk** turudur. Ölçülen tek performans etkisi, P5'in ilk
hâlinin yol açtığı gerçek regresyon ve onun kapanışıdır.

### 18.1 Bulgu ve kanıt

Aynı süreçte iki oturum açıldığında, A oturumu indeksi ısıttıktan sonra B'nin commit'i A'nın
oturum içi kopyasını geçersiz kılmıyordu. Ölçülen durum (`build/s9/p4_diag` senaryo 6, 6000 satır,
`ix_u_g`): B `UPDATE u SET g = 1008 WHERE id = 3008` commit ettikten sonra A'nın indeksli
sayımı `g=1008 → 0`, `g=8 → 600`; heap ise `1` ve `599`. Yani **indeksli okuma sessizce eksik
satır döndürüyordu**. Kalıcı kapı `tests/stale_idx` bu durumu 22 kontrolle ölçer; eski kod
`c40fcd6` üzerinde **14 PASS / 8 FAIL**, düzeltmeyle **22 PASS / 0 FAIL**.

### 18.2 Regresyon turunda yakalanan gerçek performans kusuru

Düzeltmenin ilk hâli damgayı `ApplyOpsT` içinde her uygulamada siliyordu. Sonuç: okuma yolu damgayı
bulamayıp **her okumada** O(n) yeniden inşa ediyor, bu da undo günlüğünü geçersiz kılıp tek satırlık
`ROLLBACK`'i tam yeniden inşa yoluna düşürüyordu.

| Ölçüm (`tests/index_rollback`, R9) | Eski kod `c40fcd6` | P5 ilk hâli | P5 nihai |
|---|---:|---:|---:|
| tek satır rollback p50 | 0 ms | **78-94 ms** | **0 ms** |
| p50, 3.000 satır | 0 ms | 15 ms | 0 ms |
| `index_rollback` kapısı | 53/0 | **52/1** | **53/0** |

İki ayrı düzeltme gerekti: (1) `ApplyOpsT` içinde damga **korunur** (yalnız dizi kopyası bayattır,
skiplist orada tam günceldir), kendi commit'imizde damga `FlushDiskIdxOnCommit` + `RefreshMemIdxStamps`
ile tazelenir; (2) `AbortBatch` içinde damga **düşürülmez** — `IdxUndoApply` başarılıysa heap tx
öncesi durumdadır, yani tam olarak damganın temsil ettiği durumdur. İkinci madde olmadan rollback
doğruluğu bozuluyordu (45 PASS / 8 FAIL; R1/R2/R4/R6).

### 18.3 Nihai ölçüm ve kapılar

- Tam suite: **105 kapı → 101 PASS, 4 SKIP, 0 FAIL**, `checks_pass=4026` (`build/s9/gates_full17.log`).
- `tests/stale_idx`: 22/0 (yeni kalıcı kapı, 105.).
- `tests/index_rollback`: 53/0, R9 p50 = 0 ms (P4 öncesiyle aynı).
- `tests/update_path` (P4 kapısı): 55/0 — P4 kazancı korunuyor.
- `bench_extra` / P4 bench sayıları bu turda **tekrar ölçülmedi**; sıcak yolda P5'in ek maliyeti
  yoktur (damga yalnız kopya kurulurken/güncellenirken yazılır, okuma yolunda tek sözlük araması).

### 18.4 Dürüst sınırlar (bu bölümün)

- Yabancı commit'ten sonra **ilk** indeksli okuma kopyayı yeniden kurmak zorunda; bu O(n) bir
  maliyettir ve kaçınılmazdır (doğru cevap için indeksin yeniden kurulması gerekir).
- Damga `.gen` kapsamına bağlıdır; `.gen` artmadığı hâlde heap değişen bir yol varsa (bugün yok)
  guard görmez. Bu varsayım `VDbPageStore.ReadGenScope/BumpGenScope` sözleşmesine dayanır.
- P4'ten kalan `delete`/`tx_rollback` ~%10-16 farkı bu turda da ölçülmedi; açık kalem olarak duruyor.


## 19. P6 — kalan maliyet kalemleri: `VDbParseInt` hızlı yolu (2026-12-15)

Kapsam: P3/P4'te açık kalan kalemler — skiplist uygulaması (~250 ms), `Tree.All` (~150 ms),
`BuildSorted` (20-35 ms), `delete`/`tx_rollback` %10-16 farkı, P3 `TVTableDb.Destroy` (~21-23 ms).

### 19.1 Düzeltme ve ölçüm

`VDbParseInt` taşma denetimi her rakamda `div 10` (QWord bölme) yapıyordu; bu, INT anahtarlı her
indeks karşılaştırmasında (skiplist ekle/sil, disk birleştirme, toplu sıralama) iki kez çalışıyordu.
Düzeltme: 18 haneye kadar denetimsiz birikim; 19. haneden itibaren eski denetimli yol. Davranış
aynıdır (`sql_memory` CAST taşma reddi testleri geçer, `Low(Int64)` korunur).

| Profil B / 100k (`bench_scale`) | Taban (d5ac6d4) | `VDbParseInt` hızlı yolu | En iyi tekrar |
|---|---:|---:|---:|
| `update` | 707.910 µs | 657.852 µs | 594.978 µs (-%16) |
| `delete` | 317.824 µs | 307.139 µs | 281.587 µs (-%11) |
| `bulk_insert` | 556.591 µs | 517.957 µs | 534.877 µs |
| `tx_commit` | 29.118 µs | 28.617 µs | 28.095 µs |
| `tx_rollback` | 12.910 µs | 12.140 µs | 12.115 µs |

Aynı gün makine gürültüsü %20-50 bandındaydı (SQLite `update` 25,2-31,7k µs arası değişti);
yüzdeler yön göstergesidir, mekanizma kesindir.

### 19.2 Denenip geri alınan tasarımlar

- **Toplu skiplist yeniden kurma** (`FlushIdxSkipBulk`, eşik 512): derlendi, doğru çalıştı, ama
  update 820-1021k, delete 680-779k µs ile **regresyon**. Geçici iz (100k): `all=15 ms, keep=31,
  new=94, sort=78, merge=47, load=31` — karşılaştırma + 4× 100k string kopyalama artımsal
  `Insert`'ten pahalı. Tamamı geri alındı.
- **Sıralı `dels` dizisi + `BuildSorted` `EncodeLeafSlice`**: ölçüm gürültü içinde kaldı, kazanç
  doğrulanamadı, geri alındı.

### 19.3 Dürüst sınırlar (bu bölümün)

- `Tree.All` ~150 ms (100k × 3 string çözme; ikili kopyalama tasarım değişikliği) **kapatılmadı**.
- `BuildSorted` 20-35 ms (O(N) kodlama + yazma) **kapatılmadı**.
- `TVTableDb.Destroy` ~21-23 ms (`FMemIdx.Free` + `FreeIdxSkips`; arena/toplu serbest bırakma
  riskli tasarım işi) **kapatılmadı**.
- `delete`/`tx_rollback` farkı ölçüldü: `VDbParseInt` delete'i iki tarafta da iyileştirdi;
  `tx_rollback`'te ayrı bir regresyon kaynağı ölçülmedi (~12k µs, gürültü bandında).
- Tam suite (`build/s9/gates_full18.log`): **105 kapı → 101 PASS, 4 SKIP, 0 FAIL**, `checks_pass=4026`.
- Geçici `VDB_P6TRACE` izi koddan tamamen silindi (yalnız kalıcı `VDbParseInt` yorumu kaldı).

---

## 20. P7 — `result_stream` 1M imleçte O(n²) gezi (2026-12-16)

Kapsam: P1-D/3 — `TVdbRowCursor.NextChunk(256)` ile 1M satırı parça parça okuma.
İçerik zaten doğruydu; sorun performanstı.

### 20.1 Kırmızı kanıt (düzeltme öncesi)

`build/s9/p7_cur1m_run.sh` (1M satır, 256 satır/parça): toplam **351.768.201 µs (~351,8 s)**,
3.908 parça. Parça süreleri tarama ilerledikçe azalıyordu (chunk 1: 202.593 µs →
chunk 3500: 15.374 µs): her parça kalan tüm dosyayı baştan sona tarıyordu. Geçici `P7TRACE`
izi her parçanın tüm dosyayı ~125 ms'de gezdiğini gösterdi (`resume=0 scanms=125 stopPage=4`).

### 20.2 Kök neden ve düzeltme (kalıcı, iki kaynak dosya)

- `VDbPageHeap.pas`: `TScanRawPageProc` bir `procedure` idi; `TVdbHeap.ScanAllRawPaged`
  geri çağrımın `False` dönüşünü yok sayıyordu. Düzeltme: tür
  `function(...): Boolean of object`; `aborted` bayrağı ile normal hücre, overflow ve
  pencere döngülerinde `False` dönüşünde anında kırılır.
- `VDbBackendV3.pas`: parça dolunca `StreamCbRawPaged` yalnız `FStreamAbort := True` yapıp
  sonraki çağrılarda erken çıkıyordu; motor ise tüm sayfaları gezmeye devam ediyordu.
  Düzeltme: callback `Boolean` döndürür; `False` → `Exit(False)`; `ScanRawIterAllPaged`
  sonucu `not FStreamAbort`. Eski `ScanRawIterAll` (prosedür callback) etkilenmez.

### 20.3 Yeşil ölçüm ve kalıcı kapı

Aynı sonda (1M, 256 satır/parça): open 115 µs; chunk 1 340 µs, chunk 2 205, chunk 3 188,
chunk 500 199, chunk 1000 203, chunk 3500 223; **3.908 parça, 1.000.200 satır, toplam
828.255 µs (~0,83 s)** → **~425x hızlanma**.

Kalıcı kapı: `tests/result_stream/result_stream.lpr` (**106. kapı, 11 kontrol, zamanlama
eşiği yok**): S0 5.000 satır (1.000 bayt payload); S1 ilk `NextChunk(256)` sonrası erişilen
sayfa sayısı (cache hit+miss deltası) dosya sayfa sayısının 1/3'ünden küçük; S2/S3 tüm
parçalar eksiksiz, tekrarsız, payload birebir doğru, tükenmiş imleç tekrar `False`;
S4 `LIMIT 300` akışı.

| Kapı koşusu | Sonuç |
|---|---|
| Eski kod (`c40fcd6` worktree, `build/s9/rs_gate_red.sh`) | **10 PASS, 1 FAIL** — S1b `erisilen_sayfa=10025` (hits_delta=5000, misses_delta=5025; dosya 5071 sayfa, eşik 1690) |
| Düzeltilmiş kod (`build/s9/rs_gate_run.sh`) | **11 PASS, 0 FAIL** — S1b `erisilen_sayfa=460` (hits_delta=202, misses_delta=258) |
| Tam suite (`build/s9/gates_full19.log`) | **106 kapı → 102 PASS, 4 SKIP, 0 FAIL** — `checks_pass=4037`, `checks_fail=0`, `checks_skip=13`, `notrun=15` |

Regresyon: `reg_p4a` 20/0, 12/0, 17/0, 53/0; `p1a_reg` 11 kapı yeşil; `update_path` 55/0;
`skill15_chk` 345/0; `pkagg` 14/0. Geçici `P7TRACE` izleri `VDbExecutor.pas`'tan tamamen
temizlendi (`git diff --numstat` boş).

### 20.4 Açık kalan

1M JOIN maliyeti (sayım ~43,1 s; GROUP BY'lı JOIN ~6,36 s; WHERE'siz GROUP BY ~0,34 s)
P1-D/4'te kapatıldı (§21). `range_scan` 1M'de
CSV'deki 595-653 ms `bench_fix2` DB'sinde tekrarlanmadı (p50 ~34 ms); fark açıklanmadı,
düşük öncelikli açık not.

---

## 21. P1-D/4 — 1M JOIN maliyeti: akışlı JOIN aggregate + plan seçimi (2026-12-16)

Kapsam: 1M satır `bench` tablosu JOIN `dim` (100 satır) üzerinde COUNT ve GROUP BY'lı
JOIN sorguları; ek olarak çoklu JOIN'de iptal gözlenmesi.

### 21.1 Kırmızı kanıt (düzeltme öncesi güncel HEAD)

`build/s9/join_old_red.log` (1M `bench`, 100 `dim`, gerçek SQL):

| Sorgu | Eski süre | Satır |
|---|---:|---:|
| `SELECT COUNT(*) FROM bench b JOIN dim d ON b.grp = d.id` | **39.295.642 µs (39,3 s)** | 1 |
| `SELECT b.grp, COUNT(*) FROM bench b JOIN dim d ON b.grp = d.id WHERE d.id < 50 GROUP BY b.grp` | **6.446.475 µs (6,45 s)** | 10 |
| Tek tablo `SELECT grp, COUNT(*) FROM bench GROUP BY grp` (taban) | 337.000 µs (0,337 s) | 10 |

CSV'deki 43,1 s / 6,36 s ölçümleri bu koşuda 39,3 s / 6,45 s olarak tekrarlandı.

### 21.2 Kök neden ve düzeltme

1. **Plan seçimi (`TryJoinAgg`, `Sk10Hash`):** `DriveRight` dalında indeks probe'un matris
   katsayısı yalnız boyut oranına bağlıydı; 1M COUNT JOIN'de indeks probe seçiliyordu
   (39,3 s) oysa sağ taraf 100 satır ve hash'e sığıyor. Düzeltme: `Sk10Mat := Sk10In div
   Sk10Out` (en az 1); lookup tarafı PK ise katsayı 1; `Sk10Out <= VDB_JOIN_HASH_MAX_ROWS`
   ve hash maliyeti indeks maliyetinden küçükse `Sk10Hash := True`. Diğer dal
   `VdbJoinPrefersHash` ile aynı maliyet karşılaştırmasını kullanır.
2. **Akışlı aggregate (`TryStreamJoin` AggMode):** JOIN sonucu 1M satırlık string matrisine
   materyalize ediliyor, `ExecGroupBy` WHERE'i tekrar değerlendirip lineer `GroupKeys`
   araması yapıyordu (~3 s). Düzeltme: `ExecGroupBy` grup araması
   `GroupMap: TDictionary<string,Integer>` (tek kolon: ham hücre değeri, `#0` NULL; çok
   kolon: `Length(part)+':'+part`; ilk görülme sırası korunur). `TryStreamJoin` içinde
   AggMode: eşleşen her satır için `EmitMatch` → gerekirse `EvalBool(WhereClause)` →
   `AggAdd`; birleşik satır matrise yazılmaz, grup durumu `AggGroups`/`AggMap` üzerinde
   COUNT/SUM/AVG/MIN/MAX sayaçlarıyla güncellenir (INT `VDbParseInt`, FLOAT
   `VDbParseFloat` + NaN/inf koruması; hata → `ctx.Failed`). 2M sonuç sınırı `ecLimit`
   (`JOIN sonucu cok buyuk (2M sinir)`) korunur. LEFT JOIN'de eşleşmeyen satır `AggAdd`'a
   gider, `MatchCnt` artmaz. WHERE'in tüm AND yaprakları `lp`/`rp`'ye pushdown edildiyse
   (`wherePushed`) satır düzeyinde yeniden değerlendirilmez (`FilterWhere`), değilse
   değerlendirilir. HAVING / DISTINCT / pencere / QUALIFY / FOR UPDATE veya desteklenmeyen
   SELECT şekli (yalnız COUNT/SUM/AVG/MIN/MAX, DISTINCT/FILTER yok, argüman kolon ref,
   SUM/AVG INT/FLOAT/BOOL, MIN/MAX INT/FLOAT) → eski genel yol (`ExecJoinScan` +
   `ExecGroupBy`) aynen çalışır. Hash sağ taraf yüklemesinde tek taraflı sağ predicate
   filtresi (`rp`) uygulanır. `AggRes` çıktı tipleri: grup kolonu `ctM`, COUNT INT,
   SUM/AVG FLOAT, MIN/MAX argüman `ctM`; `SetPlanTag('stream_join_agg')`.
3. **Yan bulgu — çoklu JOIN'de iptal:** `ExecJoinScan`/`MergeStep` iç döngülerinde
   `TickAbort` yoktu; `pg_client_matrix` `wire.cancel_request` 25^4 satırlık 4 tablo
   JOIN'de iptal sonrası `sqlstate=None, baglanti_hala_calisiyor=False` veriyordu (HEAD'de
   de vardı, P7 ile ilgisiz). 5 dış JOIN döngüsüne `TickAbort` eklendi; yeni derlemede
   `wire.cancel_request OK - sqlstate=57014 baglanti_hala_calisiyor=True`,
   wire bacağı 15 OK / 0 FAIL / 1 SKIP.

### 21.3 Yeşil kanıt ve kalıcı kapı

`build/s9/p7_one1m/run.log` (güncel kod, 1M `bench` × 100 `dim`):

| Sorgu | Eski | Yeni | Hızlanma |
|---|---:|---:|---:|
| COUNT JOIN | 39,3 s | **3.259.034 µs (3,26 s)** | ~12x |
| WHERE `d.id < 50` GROUP BY JOIN | 6,45 s | **2.909.855 µs (2,91 s)** | ~2,2x |
| Tek tablo GROUP BY (regresyon) | 0,337 s | 0,329 s | aynı |

Kalıcı kapı: `tests/join_stream_agg/join_stream_agg.lpr` (**107. kapı, 14 kontrol,
zamanlama eşiği yok**; S1 INNER+sag WHERE pushdown COUNT/SUM/AVG/MIN/MAX, S2 LEFT NULL,
S3 iki taraflı WHERE, S4 GROUP BY'siz, S5 çok kolonlu, S6 HAVING, S7 ORDER BY DESC+LIMIT,
S8 boş sonuç, S9 NULL anahtar INNER/LEFT). Yerel koşu **14 PASS, 0 FAIL**.

Regresyon / tam suite (`build/s9/gates_full20.log`): **107 kapı → 103 PASS, 4 SKIP,
0 FAIL** — `checks_pass=4051`, `checks_fail=0`, `checks_skip=13`, `notrun=15`
(SKIP: `pg_client_matrix`, `fixtures_openssl`, `selftest_openssl`, `tls_client`).
`gate_idle_lock` önceki koşuda 3. turda aralıklı `EReadError 359/360` veriyordu; taze
derlemede ve bu tam suite'te **14 PASS, 0 FAIL** (test zayıflatılmadı, HEAD'de de aynı
aralıklı hata gözlendi).

Geçici `VDB_JTRACE` izleri ve süre değişkenleri `VDbExecutor.pas`'tan tamamen temizlendi;
`git diff` yalnız `VDbExecutor.pas`, yeni kapı ve `tests/run_gates.sh` kaydını içerir.

### 21.4 Açık kalan

`range_scan` 1M'de 595-653 ms'nin tekrarlanmaması (p50 ~34 ms) düşük öncelikli açık not.
P2 kök neden 2 §22'de kapandı (`RebuildDiskIdxBulk` SetLength düzeltmesi dahil). P3 `recover`
(~23,7 ms) ve P6 yapısal kalemler (`Tree.All` ~150 ms, `BuildSorted` 20-35 ms,
`TVTableDb.Destroy` ~21-23 ms) hâlâ açık.

---

## 22. P2 kök neden 2 — ikincil indekse toplu yazım + `RebuildDiskIdxBulk` SetLength hatası (2026-12-16)

### 22.1 Kırmızı kanıt

Sonda `build/s9/w2_probe/out_d1.txt` (kök neden 1 sonrası, P4 öncesi, 100k satır, tek tx,
PK + `CREATE INDEX ig ON t(g)`): **P5 8.508.703 µs = 85,09 µs/satır** (`INSERT=417.849`,
`COMMIT=8.090.854`). Diğer eski koşular: `out_c1` 6.979.737, `out_c2` 6.763.167, `out_r2`
7.193.782, `out_r4` 7.948.635 µs. Maliyet `FlushIdxPending` → `ApplyOpsToDisk` →
`TVDbDiskIdx.Insert`, girdi başına ~68 µs (`DecodeLeaf` + `SetLeaf` her satırda).

### 22.2 Düzeltme ve bulunan gerçek hata

- **P4 `c40fcd6` toplu yolu (kök neden 2'nin asıl çözümü):** `ApplyOpsToDisk` `BULK_MIN=512`
  ve üzeri işlem kümelerini `Holder.BulkOps`/`BulkOld` olarak commit anına erteler;
  `FlushDiskIdxOnCommit` → `RebuildDiskIdxBulk` eski girdileri `Tree.All` ile okur,
  silinenleri `BulkOld` anahtarıyla filtreler, yeni girdileri `SortDixEntries` ile sıralar,
  birleştirip `TVDbDiskIdx.BuildSorted` ile ağacı sıfırdan O(N) kurar. Küçük/tek satır kümeleri
  artımsal `Insert/Remove` yoluyla kalır.
- **Bu turda güçlendirilmiş kapıda çıkan hata:** `VDbTable.pas` `RebuildDiskIdxBulk` içinde
  `SetLength(ins, Holder.BulkOps.Count)` tüm operasyonlar için yer ayırıyor, `IsDel` olanlar
  yazılmadan atlanıyordu. `SortDixEntries(ins, Holder.Cmp)` dizinin tamamını (boş `Key=''`,
  `Val=''` yuvalar dahil) sıralayınca boşlar başa geliyor; birleştirme yalnız boşları ve en
  küçük gerçek girdileri alıp kalanları düşürüyordu. Karışık tx (3000 UPDATE + 3000 DELETE +
  1000 INSERT) sonrası `SELECT COUNT(*) FROM c WHERE g=107` **200** (doğru 500) döndü;
  `.dix` `Count/All` yine 13000 görünüyordu. Kırmızı kapı: `build/s9/p2gate.out` **46 PASS,
  1 FAIL — `F6c karisik tx indeks g=107 g=107 -> 200`**. Düzeltme: `SortDixEntries` öncesi
  `SetLength(ins, nIns);` (tek satır).

### 22.3 Yeşil ölçüm ve kalıcı kapı

| Ölçüm (P5, 100k, tek tx, PK+ikincil) | Değer |
|---|---:|
| Kırmızı `out_d1.txt` | 8.508.703 µs = 85,09 µs/satır |
| Ara yeşil `out_p2cur.txt` (toplu yol, SetLength öncesi) | 1.075.677 µs = 10,76 µs/satır (`INSERT=360.830`, `COMMIT=714.847`) |
| Düzeltme sonrası `out_p2run2.txt` | **1.381.097 µs = 13,81 µs/satır** (`INSERT=386.043`, `COMMIT=995.054`) |

P0 (yalnız PK) 354.262 µs; `fsync=1`, `walbayt=1.826.816`. Kazanç eski koda göre ~6-8x;
satır başına maliyet artık hedef aralıkta.

**Kalıcı kapı:** `tests/bulk_insert` (102. kapı, **47 kontrol**, zamanlama eşiği yok):
B0-B4 (20k çok satırlı INSERT, indeksli COUNT, PK nokta, `.dix` dosyası ve `TryOpen` ile
`Count/All/PageCount/Height`), F1-F2 (çakışan PK + rollback), F5/F5b (toplu UPDATE + `.dix`),
F3/F3c (kapat/aç + `.dix`), F4/F4c (toplu DELETE + `.dix`), **F6** (karışık toplu tx:
g=107=500, g=9=1700, 13000 satır, `.dix` 13000, kapat/aç sonrası aynı sonuç ve `.dix` 13000).
Önce 46 PASS/1 FAIL, sonra **47 PASS, 0 FAIL** (`build/s9/p2gate.out`).

Tam suite (P2 düzeltmesi sonrası, `build/s9/gates_full22.log`): **107 kapı → 103 PASS, 4 SKIP,
0 FAIL** (`gate_summary.csv`: 107 satır; `checks_pass=4086`, `checks_fail=0`, `checks_skip=13`,
`notrun=15`; SKIP: `pg_client_matrix`, `fixtures_openssl`, `selftest_openssl`, `tls_client`).

### 22.4 Yan bulgu — `gate_idle_lock` WAL yarışı (DÜZELTİLDİ)

İlk P2 tam suite koşusu (`build/s9/gates_full21.log`) yalnız `gate_idle_lock` kapısında
başarısız oldu (`11 PASS, 3 FAIL`: 3. tur `EReadError: Stream read error`, 359/360).
Bağımsız 12 koşuluk döngü (`build/s9/idle_loop.out`): 7 temiz, 5 hatalı; hatalar `EReadError`
ve `EVdbWal: gecersiz WAL sihirli sayisi: $31574656` (`$31574656` = `VDB_WAL_REC_FRAME` 'VFW1',
`ReadHeader` dosya başlığı yerine çerçeve başlığı okudu). Kök neden: aynı backend'i paylaşan
iki yazıcıdan biri `BeginBatch` içinde `TryAcquireWriteHold` sonrası `FEng.RefreshForeign`
çağrısını `FEngCs` kapısı dışında yapıyor; diğer iş parçacığı `FEngCs` altında commit/WAL
erişirken paylaşılan `FWal.FStream` konumu yarışıyordu. Düzeltme: `VDbBackendV3.BeginBatch`
içinde `RefreshForeign` `FEngCs.Enter` sonrasına alındı (ek kaynak: `VDbBackendV3.pas`).
Test zayıflatılmadı; aynı 12 koşu döngüsü **12/12 temiz (14 PASS, 0 FAIL)**
(`build/s9/idle_loop2.out`), tam suite `build/s9/gates_full22.log` → **107 kapı: 103 PASS,
4 SKIP, 0 FAIL** (`gate_idle_lock` 14/0).

## 23. P3 kapanış `recover` iyileştirmesi (2026-12-16)

P3'te kalan en büyük kalem checkpoint `recover` (~23,7 ms) idi. `VDbPageWal.Recover` WAL
gövdesini 128 KB'lik tamponla toplu okur (`EnsureBytes`; kare başına 2 küçük `ReadFile` +
`FStream.Position` yerine ~37 okuma), `raw`/`payload` kopyalarını azaltır (şifresiz yolda
`PendingAddTo` doğrudan tampondan okur) ve ilk COMMIT'te bekleyen dizi/hash'i `applied`'a
kopyalamadan devralır. `WalBodySafeToPrune` (Truncate) de aynı tamponla tarar; `FWalVer >= 2`
sayfa yükünü okumadan atlar. Torn-tail, MinLSN, artımsal tarama, CRC/PageSeal ve meta-son
uygulama semantiği korunur (`OPEN_ISSUES.md` §P3/Düzeltme 3).

### 23.1 Ölçüm (`build/s9/p3_runs.out`, `build/s9/p3_runs_clean.out`)

| Ölçüm (100k, `DurableOnFlush=0`) | Önce | Sonra |
|---|---:|---:|
| `Recover` tarama (`scan_us`) | ~18 ms | **6,8-7,0 ms** |
| `Recover` toplam | **23,7 ms** | **14,2-14,4 ms** (~%40) |
| `WalBodySafeToPrune`/`trunc` | ~5,8 ms | **~1,7-1,9 ms** |
| `CLOSE be` (5 temiz koşu) | 46,6 ms (tek ölçüm) | **32,8-39,3 ms** (medyan ~36,3 ms) |
| `CLOSE tb` (5 temiz koşu) | 31,0 ms (tek ölçüm) | **21,2-33,7 ms** (medyan ~25,0 ms) |

`WAL_BYTES_BEFORE=4782832` → kapanış sonrası `WAL_AFTER_CLOSE=0`, `DB_BYTES_AFTER=4739072`.
Kapanış süresi disk/antivirus gürültüsüne duyarlıdır; `recover` içi izli koşularda stabildir.

### 23.2 Doğrulama

Hedefli kapılar: `close_path` 17/0, `bulk_insert` 47/0, `gate_idle_lock` 14/0, `wal_crash`
41/0, `wal_recovery` 27/0, `crash_points` 36/0, `checkpoint_view_consistency` 34/0
(`build/s9/p3_gates.out`). Tam suite (`build/s9/gates_full23.log`): **107 kapı → 103 PASS,
4 SKIP, 0 FAIL** (`gate_summary.csv` makine ile yeniden üretildi: `checks_pass=4086`,
`checks_fail=0`, `checks_skip=13`, `notrun=15`; SKIP: `pg_client_matrix`, `fixtures_openssl`,
`selftest_openssl`, `tls_client`). Geçici `VDB_P3TRACE` sayaçları koddan temizlendi.

---

## 24. P6 — `Tree.All`, `BuildSorted`, toplu disk indeksi ve çok kolonlu karşılaştırma (2026-12-16)

P6'nın yapısal kalan kalemleri kapatıldı (Düzeltme 2; `OPEN_ISSUES.md` §P6). Kaynak değişiklikleri:
`VDbDiskIdx.BuildSorted` aday dizileri artık geometrik kapasiteyle büyür (`EncodeLeaf`/
`EncodeInt`/`LeafSize`/`IntSize` `ACount` dilim parametresi alır); `TVDbDiskIdx.All` yol yığınıyla
yaprak hücrelerini doğrudan sonuca yazar (`DecodeInt`/geçici kopya yok), sonuç `FNKeys` ile ön
ayrılır; `TVTableDb.RebuildDiskIdxBulk` silme eşleşmesini geçici `len:key+pk` string'i yerine
`BulkOld.TryGetValue(pk, oldKey) and (oldKey = Key)` ile yapar; çok kolonlu indeks
karşılaştırmasında `VDbIdxPartBounds`/`VDbIdxParseIntSlice`/`VDbIdxCmpSlice` parça kopyası ve
`StrToIntDef(Copy(..))` tahsisi olmadan `VDbIdxCmp` ile birebir aynı sonucu üretir
(`VDbIdxPartCmp`, `VDbIdxPartOf` aynı sınır kurallarını paylaşır). Geçici `VDB_P6TRACE` izleri
koddan tamamen silindi.

### 24.1 Ölçüm

Probe (`build/s9/p6_probe/p6_probe.lpr`, 100k girdi, 903 sayfa; baz `p6_probe_run.out`, son
`p6_probe_run3.out`):

| Ölçüm (100k) | Önce | Sonra |
|---|---:|---:|
| `BuildSorted` | 17,5-20,7 ms | **13,3-15,6 ms** |
| `Tree.All` | 35,4-37,2 ms | **18,8-21,5 ms** |
| `All` + `BuildSorted` | 19,2 ms | **13,8 ms** |

`bench_scale` profil B 100k (`build/s9/bench_B`, trace'li koşular `p6_trace4.out`):

| Metrik (µs) | Taban | P6 sonrası |
|---|---:|---:|
| `update` | 599.940 | **365.375** (-%39) |
| `delete` | 253.020 | **219.763** (-%13) |
| `bulk_insert` | 488.243 | 474.988 |
| `tx_commit` | 28.254 | 28.972 |
| `tx_rollback` | 10.388 | 10.293 |

Trace: update rebuild `all` 32,4 → 14,7 ms, `prep` 58,9 → 24,3 ms, `merge` 74,3 → 36,4 ms,
`build` 24,4 → 14,3 ms, commit 206,6 → 101,1 ms; delete `all` 30,4 → 13,9 ms, `merge` 26,2 →
19,7 ms, `build` 18,7 → 11,9 ms, commit 82,2 → 52,3 ms. Not: update'teki `skip` (~107 ms, P4'ten
kalan kanonik skiplist uygulaması) P6 kapsamı dışıdır; önceki toplu skiplist tasarımı regresyon
nedeniyle geri alınmıştı.

### 24.2 Doğrulama

Yeni kalıcı kapı `tests/multi_idx_cmp/multi_idx_cmp.lpr` (**117 PASS, 0 FAIL**): parça sınırı/
`PartOf` yeni+legacy+bozuk, `VDbIdxPartCmp`/`VDbIdxMultiCmp` diferansiyel testleri, çok kolonlu
indeksli tabloda 1200 satır toplu INSERT → 512+ satırlık toplu UPDATE/DELETE → `.dix`
`TryOpen`/`Count`/`All` (sıralı)/`Verify` ve kapat/aç sonrası sorgu doğrulaması. Hedefli kapılar
(`build/s9/p6_target.out`): `bulk_insert` 47/0, `update_path` 55/0, `index_rollback` 53/0,
`stale_idx` 22/0, `disk_index_integration` 50/0, `disk_index_scale` 17/0. Tam suite
(`build/s9/gates_full24.log`): **108 kapı → 104 PASS, 4 SKIP, 0 FAIL**
(`checks_pass=4203`, `checks_fail=0`, `checks_skip=13`, `notrun=15`; SKIP'ler yalnız
`pg_client_matrix`, `fixtures_openssl`, `selftest_openssl`, `tls_client`).

---

## 25. P6-devam — Toplu UPDATE skiplist ve `DeleteEntry` tek geçiş (2026-12-16)

P6 sonrası kalan iki kalem kapatıldı (`OPEN_ISSUES.md` §P6-devam). Kaynak değişiklikleri:
`VDbBTree.DeleteEntry` silinen girdinin tam kopyasını (`Cov` dahil) tek geçişte döndürür
(`DeleteRecEx` `var Old` + yerel `oldEntry`); yaprak ekleme/silme `Move` + `FillChar` ile
`FScratch` tamponu üzerinden sahiplik transferi yapar (kaynak yuvalar sıfırlanır, string
refcount bozulmaz); `TIdxSkip.RemoveEntry` + `FlushIdxPending` tek geçişle siler ve undo'yu
yalnız gerçekten silinen girdi için yazar; `VDbIdxCmp` VCT_INT/BOOL için `VDbIdxCanonInt`
kanonik tam sayı hızlı yolu kullanır (≤18 hane; uymayan her şey eski `VDbParseInt` +
`CompareStr` yoluna düşer). Geçici `VDB_TMP_TRACE` izleri koddan tamamen silindi.

### 25.1 Ölçüm

Probe (100k girdi, `DurableOnFlush=False`, ix_bench_grp, 10k satır UPDATE grp=2, autocommit;
`build/s9/tmp_probe/out.log` baz, `run3.out` düzeltme sonrası 3 koşu):

| Ölçüm | Önce | Sonra |
|---|---:|---:|
| `skiploop` (rem + add) | 63,3 ms | **38,8-42,8 ms** (`rem` 19,1-21,1 / `add` 14,5-16,3) |
| `prep` | 14,2 ms | 15,3-16,3 ms |
| `disk+tail` | 7,3 ms | 8,0-9,4 ms |
| `total` | 84,7 ms | **62,1-68,5 ms** |
| `UPDATE_GRP` | 314,1 ms | 299,5-314,8 ms |
| `Destroy freeidxskips` | 21,9 ms | 17,9-21,2 ms |
| `CLOSE tb` | 22,2 ms | 18,1-21,4 ms |

### 25.2 Doğrulama

Yeni kalıcı kapı `tests/bulk_update_idx/bulk_update_idx.lpr` (**37 PASS, 0 FAIL**; exe adı `bui`):
`TVDbBTree.DeleteEntry` alan/invariant/silme sırası testleri (MaxKeys 4/8/96), `VDbIdxCmp`
INT/BOOL diferansiyel testi, toplu UPDATE (eski anahtar kalkar), toplu UPDATE+ROLLBACK (Cov
dahil geri gelir), toplu UPDATE+DELETE aynı tx, BULK_MIN altı UPDATE/DELETE, kapat/aç sonrası
disk indeksi kalıcılığı. Hedefli kapılar (`build/s9/p7_run.out`): `multi_idx_cmp` 117/0,
`bulk_insert` 47/0, `update_path` 55/0, `index_rollback` 53/0, `stale_idx` 22/0,
`disk_index_integration` 50/0, `disk_index_scale` 17/0, `bulk_update_idx` 37/0. Tam suite
(`build/s9/gates_full25b.log`): **109 kapı → 105 PASS, 4 SKIP, 0 FAIL** (`checks_pass=4240`,
`checks_fail=0`, `checks_skip=13`, `notrun=15`; SKIP'ler `pg_client_matrix`, `fixtures_openssl`,
`selftest_openssl`, `tls_client`). İlk tam koşuda `copy_read_lock` bir kez geçici `sharing
violation` verdi (aynı exe 5/5 bireysel koşuda `26 PASS, 0 FAIL`); tekrar koşu temizdir.

---

## SKILL23 §7 — Güncel Benchmark Turu (2026-12-17, HEAD `471bc068d3dff42ec4700bb74bd884c05956150b`)

> Yukarıdaki bölümler eski SHA'lı tarihsel kayıttır (gates_full7, bench_fix2 vb.).
> Bu bölüm aynı HEAD ile yeniden derlenmiş exe'lerin ölçümleridir; eski değerler
> güncel gibi sunulmaz.

### 7.0 Tazelik ve ortam

- Exe'ler `build/s9/bench_new/bench_scale.exe` ve `build/s9/bench_extra/bench_extra.exe`
  HEAD `471bc06` ile derlendi; `run_bench_all.sh` başında `HEAD=471bc068...`,
  `SOURCE_SHA256=78eb8403...`, `EXE_SHA256=3fbcbab6...` yazdı. Derleme sonrası
  kaynak değişmedi (değişseydi süit yeniden koşulurdu; kaynak bu turda sabit kaldı).
- Windows 11, FPC 3.2.4 i386; SQLite tarafı Python 3.14 `sqlite3` (WAL).
- **Profil A:** VDB `DurableOnFlush=1` (her commit fsync) ↔ SQLite `synchronous=FULL`.
  **Profil B:** VDB `DurableOnFlush=0` (fsync checkpoint'e ertelenir) ↔ SQLite
  `synchronous=NORMAL`. Ortamda VDB/sqlite eşleşmesi `PROFILE_MATCH=yes`.
- Tekrarlar: 5k ve 100k → 5 tekrar (r1..r5); 1M → 3 tekrar (r1..r3); A ve B.
  13/13 koşu `RC=0` (ilk turda `A_1M_r2` `acilis: WAL dosyasi cok kucuk (0 bayt)`
  veriyordu; `471bc06` WAL açılış retry düzeltmesiyle yeniden koşuda PASS).
- Ham veri: `build/s9/bench_new/runs/<label>/`, birleştirilmiş
  `build/s9/bench_new/bench_new_stats.csv` (252 satır), `bench_new_metrics.csv`
  (1534 metric), `agg_report.txt` (medyan oranlar).

### 7.1 Doğruluk kontrolleri (iki motor birebir aynı)

1M'de (A ve B, VDB ve SQLite) 13 kontrol aynı: `COUNT_INSERT=1000000`,
`COUNT_AFTER_UPDATE=1000200`, `COUNT_AFTER_DELETE=999500`,
`SUM_AFTER_UPDATE=500199619970`, `SUM_AFTER_DELETE=499499725250`,
`DISTINCT_ROWS=10`, `GROUP_ROWS=10`, `GROUP_SUM=500199519900`,
`JOIN_ROWS=1000200`, `ORDER_ROWS=1000200`, `ORDER_FIRST=1000199`,
`ORDER_LAST=0`, `RANGE_COUNT=1000`, `RANGE_SUM=200499500`,
`RECOVER_ROWS=999500`, `STREAM_ROWS=1000200`, `SINGLE_INSERTED=200`,
`POINT=500000`. 100k ve 5k için aynı eşitlik geçerlidir.

### 7.2 Veri boyutu, RSS, CPU (1M, medyan)

| Ölçüm | VDB A/B | SQLite A/B | Açıklama |
|---|---:|---:|---|
| DB_BYTES | 48.640.000 | 48.508.928 | dosya boyu ~eşit (~46,4 MiB) |
| BACKUP_BYTES | 48.640.000 | 48.508.928 | yedek boyu = DB |
| WAL_BYTES (son) | 0 | 0 | kapanışta checkpoint/temizlik |
| RSS_BYTES | 397.733.888 (A) / 397.778.944 (B) | — (raporlamıyor) | VDB ölçüm sonu |
| PEAK_RSS_BYTES | 677.740.544 (A) / 677.687.296 (B) | 123.998.208 (A) / 123.990.016 (B) | VDB tepe ~5,5x SQLite |
| HEAP_BYTES | 99.104 | — | |
| CPU_USER_MS | 28.531 (A) / 27.781 (B) | — | VDB birikimli |
| CPU_SYS_MS | 4.312 (A) / 3.750 (B) | — | |
| CONC_WRITE_OK / REFUSED | 50 / 0 | — | eşzamanlı yazıcı davranışı |

100k: VDB RSS 50,75 MB, peak 95,63 MB (SQLite peak 28,53 MB). 5k: VDB RSS
14,27 MB, peak 24,22 MB (SQLite peak 19,85 MB). SQLite RSS/CPU raporlamıyor;
karşılaştırma yalnız ölçülen alanlarda yapılır.

Not: `DurableOnFlush=0` (B) iken fsync checkpoint'e ertelenir; checkpoint öncesi
anlık süreç çökmesinde son commit'ler kaybolabilir — bu, `synchronous=NORMAL`
ile aynı sözleşmedir; dosya bozulması değildir. `write_path` kapısı W1 bu
davranışı doğrular. A-B farkı yazma ağırlıklı fazlarda fsync maliyetini gösterir
(ör. 1M `single_insert` 87,28 ms → 22,71 ms; `tx_commit` 121,03 ms → 66,61 ms;
`bulk_insert` 8,79 s → 5,18 s).

### 7.3 Ana iş yükleri — medyan (VDB / SQLite, oran)

**Profil A, 1M (3 tekrar):**

| Faz | VDB | SQLite | Oran |
|---|---:|---:|---:|
| backup | 188,96 ms | 21,94 ms | 8,61x |
| bulk_insert | 8,79 s | 696,74 ms | 12,62x |
| delete | 1,75 s | 1,80 ms | **972,84x** |
| distinct | 529,05 ms | 65,30 ms | 8,10x |
| group_by | 407,23 ms | 348,29 ms | 1,17x |
| index_composite | 1,99 s | 287,88 ms | 6,91x |
| index_secondary | 1,97 s | 269,47 ms | 7,30x |
| join | 2,32 s | 60,45 ms | **38,32x** |
| order_by | 1,05 s | 273,18 ms | 3,84x |
| point_lookup | 19,42 ms | 1,57 ms | 12,34x |
| range_scan | 629,58 ms | 1,01 ms | **623,97x** |
| recovery_open | 586,11 ms | 8,78 ms | 66,78x |
| restore | 542,79 ms | 23,17 ms | 23,42x |
| result_stream | 840,93 ms | 321,50 ms | 2,62x |
| scan | 402,97 ms | 41,07 ms | 9,81x |
| schema | 2,41 ms | 2,42 ms | 0,99x |
| single_insert | 87,28 ms | 63,70 ms | 1,37x |
| tx_commit | 121,03 ms | 18,21 ms | 6,65x |
| tx_rollback | 10,54 ms | 614 µs | 17,16x |
| update | 4,62 s | 248,34 ms | 18,61x |
| concurrent_readers | 461,19 ms | — | — |
| concurrent_writers | 1,04 s | — | — |

**Profil B, 1M (3 tekrar):**

| Faz | VDB | SQLite | Oran |
|---|---:|---:|---:|
| backup | 194,39 ms | 22,04 ms | 8,82x |
| bulk_insert | 5,18 s | 708,95 ms | 7,31x |
| delete | 1,76 s | 1,50 ms | **1174,36x** |
| distinct | 536,10 ms | 64,80 ms | 8,27x |
| group_by | 415,77 ms | 350,94 ms | 1,18x |
| index_composite | 2,03 s | 292,56 ms | 6,95x |
| index_secondary | 1,96 s | 272,59 ms | 7,19x |
| join | 2,36 s | 59,74 ms | **39,44x** |
| order_by | 1,05 s | 280,88 ms | 3,74x |
| point_lookup | 19,66 ms | 1,38 ms | 14,21x |
| range_scan | 630,55 ms | 1,03 ms | **609,23x** |
| recovery_open | 576,31 ms | 8,96 ms | 64,31x |
| restore | 548,94 ms | 23,94 ms | 22,93x |
| result_stream | 850,96 ms | 325,64 ms | 2,61x |
| scan | 403,97 ms | 41,33 ms | 9,78x |
| schema | 1,38 ms | 1,70 ms | 0,81x |
| single_insert | 22,71 ms | 3,14 ms | 7,24x |
| tx_commit | 66,61 ms | 3,16 ms | 21,08x |
| tx_rollback | 10,54 ms | 604 µs | 17,45x |
| update | 4,60 s | 247,05 ms | 18,64x |
| concurrent_readers | 465,97 ms | — | — |
| concurrent_writers | 1,00 s | — | — |

**Profil A, 100k (5 tekrar, seçili):** bulk_insert 858,72 ms / 59,71 ms (14,38x);
delete 215,96 ms / 1,28 ms (168,19x); range_scan 1,10 s / 1,01 ms (1083,58x);
join 230,84 ms / 5,53 ms (41,72x); recovery_open 57,98 ms / 2,71 ms; restore
55,44 ms / 3,71 ms; group_by 40,45 ms / 31,25 ms (1,29x); update 316,30 ms /
23,50 ms (13,46x); scan 22,87 ms / 3,75 ms; point_lookup 19,94 ms / 1,57 ms;
order_by 99,94 ms / 25,47 ms; distinct 51,06 ms / 5,99 ms; result_stream 76,55 ms
/ 31,04 ms; tx_commit 81,18 ms / 16,74 ms; tx_rollback 10,37 ms / 572 µs;
single_insert 90,93 ms / 67,40 ms; backup 21,17 ms / 3,73 ms; schema 2,55 ms /
2,33 ms; index_secondary 185,27 ms / 30,63 ms; index_composite 215,23 ms / 25,27 ms.

**Profil A, 5k (5 tekrar, seçili):** range_scan 46,35 ms / 953 µs (48,64x); join
9,91 ms / 280 µs (35,39x); delete 28,44 ms / 930 µs (30,58x); bulk_insert 40,35 ms /
3,17 ms (12,71x); update 13,46 ms / 1,03 ms; tx_rollback 10,47 ms / 557 µs;
recovery_open 10,68 ms / 1,52 ms; restore 13,99 ms / 1,22 ms.

**Profil B, 100k (5 tekrar, seçili):** bulk_insert 493,26 ms / 58,21 ms (8,47x);
delete 220,19 ms / 909 µs (242,23x); range_scan 1,09 s / 1,00 ms (1082,67x);
join 240,07 ms / 5,57 ms (43,13x); recovery_open 59,21 ms / 2,73 ms; restore
58,33 ms / 3,41 ms; group_by 40,12 ms / 30,91 ms; update 318,07 ms / 24,16 ms;
single_insert 22,79 ms / 3,30 ms; tx_commit 25,49 ms / 1,12 ms.

**Profil B, 5k (5 tekrar, seçili):** delete 27,53 ms / 507 µs (54,30x);
range_scan 46,74 ms / 963 µs (48,54x); join 10,09 ms / 275 µs (36,67x);
bulk_insert 22,35 ms / 2,82 ms (7,92x); update 12,94 ms / 632 µs.

### 7.4 En büyük farkların dürüst analizi

- **`range_scan` (610-1084x):** sorgu `SELECT COUNT(*), SUM(val) FROM bench
  WHERE id BETWEEN rangeLo AND rangeHi` (`rangeLo=n/5`, 1000 satır; 20 tekrar).
  Aynı DB, aynı exe, aynı sorgu ile 1M'de p50 ~600-630 ms ölçüldü; SQLite'ın PK
  indeksli aralık taraması ~1,0 ms. VDB tarafı 20 tekrarda istikrarlı biçimde
  ~630 ms verdi (tekrarlanamayan bir ölçüm değil). **Kök neden bu turda izole
  edilmedi** — plan/EXPLAIN izi veya aralık taramasının PK aralığı yerine tam
  tablo taramasına düşüp düşmediği kanıtlanmadı; eski not `bench_fix2` DB'sinde
  ~34 ms p50 ölçmüştü. Bu bir **açık performans sorunu** olarak kayıtlıdır.
- **`delete` (168-1174x):** 100k/1M'de VDB 1,75-1,76 s, SQLite 1,5-1,8 ms.
  Silme yolunun indeks/skiplist güncelleme ve WAL maliyeti; kabul edilebilir bir
  yavaşlık değildir, açık kalem.
- **`join` (38-43x):** 1M'de 2,32-2,36 s vs ~60 ms. Eski SKILL23 notundaki 1M
  JOIN kıyası 3,26 s / 2,91 s idi; bu turda `bench_scale` join fazı 2,32 s
  (A) / 2,36 s (B) verdi. `bench_workloads.join_group_by` (GROUP BY'lı) 1M'de
  7,96 s (A) / 8,25 s (B) sürdü — plan seçimi ve hash join eşiği açık kalemdir.
- **`upsert` (bench_extra, 260-1280x):** 100k'da VDB 20,92 s (A) / 18,77 s (B),
  SQLite 80 ms / 15 ms; 200 adet autocommit `INSERT ... ON CONFLICT(id) DO
  UPDATE SET val=val+1` çalıştırılır. O(logn) indeks + WAL maliyetiyle
  açıklanamayacak kadar yavaş; açık kalem. 1M'de VDB bu fazı koşmadı
  (`BENCH_EXTRA_SKIP=subquery,upsert`, 100k OOM kanıtı nedeniyle).
- **`subquery` (bench_extra, 45-55x):** `SELECT COUNT(*) FROM bench WHERE val IN
  (SELECT id FROM dim)` 10 tekrar; 100k'da VDB ~3,1-3,2 s, SQLite ~68 ms. 1M'de
  VDB koşmadı (skip).
- **`index_lookup` (bench_extra):** 100k/1M'de VDB 9,4-11,0 ms, SQLite 116-1447 ms
  → VDB **0,01-0,08x daha hızlı** (SQLite alt sorgu planını kullanmıyor).
- **`correlated_subquery` (bench_workloads):** 5k'da 2,83 s; 100k'da 1745 s
  (~616x artış) → süperlineer; 100k üstünde ölçüm yapılamadı, dürüstçe
  `SKIPPED`. 100k/1M için performans iddiası yoktur.
- **`group_by` (1,17-1,30x) ve `schema` (~1x):** rakip düzeyine en yakın fazlar.
- **`recovery_open`/`restore` (21-67x):** VDB 1M'de yeniden açılış 576-586 ms,
  SQLite 8,8-9,0 ms; yedekleme 189-194 ms vs ~22 ms; geri yükleme 543-549 ms vs
  ~23-24 ms.

### 7.5 §7 tamamlayıcı iş yükleri — `bench_extra` (3 tekrar medyan)

`build/s9/bench_extra_out/<A|B>/<size>/r1..r3/{bench_extra_vdb.csv,
bench_extra_sqlite.csv}`; 21/21 koşu `VDB_RC=0`, `SQLITE_RC=0`; özet
`build/s9/bench_extra_out/bench_extra_stats.csv`.

| Profil/Boyut | Faz | VDB | SQLite | Oran |
|---|---|---:|---:|---:|
| A 5k | bulk_1tx | 19,71 ms | 3,40 ms | 5,79x |
| A 5k | close | 10,53 ms | 1,74 ms | 6,06x |
| A 5k | index_lookup | 8,96 ms | 6,73 ms | 1,33x |
| A 5k | subquery | 145,77 ms | 2,66 ms | 54,88x |
| A 5k | upsert | 1230,20 ms | 78,11 ms | 15,75x |
| A 100k | bulk_1tx | 401,58 ms | 64,57 ms | 6,22x |
| A 100k | close | 32,71 ms | 1,66 ms | 19,66x |
| A 100k | index_lookup | 9,77 ms | 116,07 ms | 0,08x |
| A 100k | subquery | 3176,95 ms | 68,77 ms | 46,19x |
| A 100k | upsert | 20918,93 ms | 80,25 ms | 260,68x |
| A 1M | bulk_1tx | 4398,12 ms | 704,95 ms | 6,24x |
| A 1M | close | 319,07 ms | 3,62 ms | 88,19x |
| A 1M | index_lookup | 10,00 ms | 1446,61 ms | 0,01x |
| A 1M | subquery | **NOT-RUN** (VDB skip) | 715,40 ms | — |
| A 1M | upsert | **NOT-RUN** (VDB skip) | 68,47 ms | — |
| B 5k | bulk_1tx | 17,53 ms | 2,89 ms | 6,07x |
| B 5k | close | 12,14 ms | 2,40 ms | 5,07x |
| B 5k | index_lookup | 8,81 ms | 6,69 ms | 1,32x |
| B 5k | subquery | 143,46 ms | 2,69 ms | 53,27x |
| B 5k | upsert | 916,40 ms | 3,80 ms | 241,10x |
| B 100k | bulk_1tx | 377,15 ms | 62,32 ms | 6,05x |
| B 100k | close | 37,71 ms | 1,71 ms | 22,09x |
| B 100k | index_lookup | 9,44 ms | 116,36 ms | 0,08x |
| B 100k | subquery | 3079,11 ms | 68,02 ms | 45,27x |
| B 100k | upsert | 18769,77 ms | 14,66 ms | 1280,60x |
| B 1M | bulk_1tx | 4401,42 ms | 723,08 ms | 6,09x |
| B 1M | close | 332,39 ms | 3,77 ms | 88,05x |
| B 1M | index_lookup | 11,04 ms | 1442,61 ms | 0,01x |
| B 1M | subquery | **NOT-RUN** (VDB skip) | 709,50 ms | — |
| B 1M | upsert | **NOT-RUN** (VDB skip) | 4,23 ms | — |

Not: İlk `run_bench_extra_all.sh` turunda her `(profil,boyut)` için 1 tekrarda
`SQLITE_RC=1` oluştu; kök neden aynı çıktı dizininde kalan eski `sqlite_<n>.db`
dosyasıydı (`table bench already exists`). Test aracındaki bu kalıntı temizlendi
ve 21 koşunun tamamı temiz koşuldu; önceki `RC=1` sonuçları kullanılmadı.

### 7.6 §7 tamamlayıcı iş yükleri — `bench_workloads` (HEAD 471bc06)

`build/s9/bench_workloads/runs/<A|B>_{5k,100k,1M_r1}/`; 6/6 koşu `RC=0`,
`WORKLOAD_OK=1`. Değerler toplam µs (parantezde işlem sayısı); A = DurableOnFlush=1,
B = 0.

| Faz | 5k A | 5k B | 100k A | 100k B | 1M A | 1M B |
|---|---:|---:|---:|---:|---:|---:|
| sec_idx_insert (200) | 275.548 | 53.876 | 307.194 | 86.088 | 370.870 | 156.508 |
| sec_idx_update (200) | 313.557 | 76.613 | 349.505 | 127.728 | 413.370 | 124.195 |
| sec_idx_lookup_after_update (200) | 3.489 | 3.468 | 3.852 | 4.120 | 4.332 | 4.191 |
| sec_idx_delete (200) | 260.177 | 55.268 | 308.362 | 74.328 | 284.397 | 68.273 |
| join_group_by (3) | 30.827 | 31.495 | 737.203 | 747.522 | 7.957.314 | 8.245.878 |
| in_subquery (5) | 79.782 | 78.916 | 2.489.609 | 2.538.895 | 18.327.425 | 18.818.601 |
| not_in_subquery (5) | 79.235 | 88.481 | 2.289.148 | 2.388.422 | 20.173.201 | 20.658.651 |
| correlated_subquery (1) | 2.833.970 | 2.843.361 | **SKIPPED** | **SKIPPED** | **SKIPPED** | **SKIPPED** |
| early_cursor_stop (20) | 3.932 | 3.346 | 4.782 | 5.417 | 5.140 | 4.127 |

- Tüm boyutlarda doğruluk: `BASE_COUNT=n`, `SEC_INSERTED=200`,
  `SEC_LOOKUP_GRP3=520/10020/100020` (beklenenle eşit), `SEC_DELETED_LEFT=n`,
  `JOINGROUP_ROWS=10 CNT=n SUM=n(n-1)/2`, `IN_SUBQ=n/2`, `NOT_IN=n/2`,
  `EARLY_STOP_ROWS=50`.
- `correlated_subquery`: `SELECT COUNT(*) FROM bench WHERE grp IN (SELECT id
  FROM dim WHERE dim.id = bench.grp)`; 5k'da 2,83 s, 100k'da 1745 s ölçüldü
  (ilk koşu, `build/s9/bench_workloads/runs/A_100k` öncesi); süperlineer olduğu
  için 100k/1M'de 1 saatlik koşu bütçesini aşmamak adına `SKIPPED` yazıldı, PASS
  sayılmadı.
- Secondary index yazma fazları A'da B'ye göre ~2,5-5x yavaş (fsync); okuma/plan
  fazları A≈B (fsync etkisiz).

### 7.7 §8 notları (bu turda yeni optimizasyon/ölçüm YAPILMADI)

- `TVTableDb.Destroy` bileşen ayrıştırması, arena/toplu serbest bırakma ve toplu
  UPDATE skiplist maliyeti: tarihsel ölçümler (önceki bölümler: Destroy ~21-33 ms,
  `FMemIdx.Free` ~12-15 ms + `FreeIdxSkips` ~7-8 ms) korunur; bu turda yeni
  ölçüm yapılmadı ve kaynak değiştirilmedi. Açık kalemdir.
- `range_scan` aynı DB/exe/cache/sorgu ile 20 tekrarda ~600-630 ms yeniden
  üretildi (yukarıda §7.4); kök neden açık.
- JOIN 1M/2M/kardinalite plan testi, hash join bellek sınırı/fallback: mevcut
  `merge_hash`, `join_stream_agg`, `stream_spill`, `sql_memory` kapıları PASS;
  bu turda 2M/kardinalite varyantı koşulmadı → **NOT-RUN** (açık kalem).
- JOIN/aggregate iptal: `pg_cancel` 31 PASS; bu turda ek iptal ölçümü yapılmadı.
- DurableOnFlush=0 checkpoint öncesi crash farkı: tarihsel `write_path` W1 ve
  benchmark sözleşmesi (yukarıda §7.2 notu) geçerlidir; bu turda yeni crash
  enjeksiyonu koşulmadı.

## SKILL23 §5/§7 (tur 3) — Win64'te 2M/5M Büyük Veri ve Aggregate JOIN Düzeltmesi (2026-12-18)

> Yukarıdaki bölümler tarihsel kayıttır. Bu bölüm 5f2ce07 sonrası çalışma ağacının
> kaynak düzeltmesiyle (JOIN aggregate 2M sınırı) koşulan yeni turun kanıtıdır.

### 1. Ölçülen kusur: aggregate JOIN 2M satır tavanına yanlış takılıyordu

`bench_scale` Win64 2M/5M ilk koşusunda `SELECT COUNT(*) FROM bench b JOIN dim d
ON b.grp=d.id WHERE d.id < 50` sorgusu `ecLimit: JOIN sonucu cok buyuk (2M sinir)`
hatasıyla NOT-RUN oldu. Kök neden: `VDbExecutor.pas` `TryJoinAgg` (`matchCnt`,
~13022) ve akışlı/hash join `EmitMatch` (`C^.MatchCnt`, ~13320) 2M eşleşme tavanını
**aggregate modunda da** uyguluyordu; oysa aggregate satır materyalize etmez
(`AggAdd` yalnız sayaç/toplam günceller). Non-aggregate JOIN tavanı gerçekten
materyalize eden yol olduğu için korunmuştur.

**Düzeltme (`VDbExecutor.pas`):**
- `TryJoinAgg`: `matchCnt: Int64`; tavan `if (not IsAgg) and (matchCnt >= 2000000)`.
- `EmitMatch`: tavan `if (not C^.AggMode) and (C^.MatchCnt >= 2000000)`; `TStreamJoinCtx.MatchCnt: Int64`.

**Kırmızı/yeşil (`tests/limits/limits_gate.lpr` L9):** 100×20001 satır aynı anahtar
(2.000.100 eşleşme):
- Kırmızı (eski `VDbExecutor`): 28 PASS, 3 FAIL (`L9a/L9c/L9e` `ecLimit JOIN sonucu cok buyuk`,
  L9b/L9d non-agg tavan PASS) → RC=1.
- Yeşil: 31 PASS, 0 FAIL → RC=0 (`L9a/L9c=2000100`, `L9b/L9d=ecLimit`, `L9e=0`).

### 2. Win64 2M/5M benchmark (FPC 3.2.2 `ppcx64` x86_64-win64)

- Exe: `build/s9/bench64/bench_scale.exe`; `EXE_SHA256=e88485974a16cf50e466923fc7ef6644d7b603ed25fb9c021dfc925a00bbb317`,
  `SOURCE_SHA256=6f62e3f895b6309566a68dcde6c8dcca8c3a929bf07b69d1a611d545a660749f`
  (HEAD 5f2ce07 + JOIN aggregate düzeltmesi + `VDB_BENCH_WAL_MAX_BYTES` desteği).
- Profil: B (`DurableOnFlush=0` ↔ SQLite `synchronous=NORMAL`); `VDB_BENCH_WAL_MAX_BYTES=1073741824`
  (1 GiB) açıkça verildi, `.out` dosyasında `WAL_MAX_BYTES=vdb:1073741824` yazılıdır.
- `B64_2000000_wal1g_r2`: 63 s, RC=0, 11 PASS / 0 FAIL, 42 faz satırı, 13/13 doğruluk
  kontrolü iki motorda eşit, S7=1.999.500, S8 50 başarılı/0 ret, S8b doğru, S9 toplam=81.400
  yanlış=0. RSS 1.008.988.160 (başlangıç? son) / tepe 1.693.978.624.
- `B64_5000000_wal1g_r2`: 170 s, RC=0, 11 PASS / 0 FAIL, 42 faz satırı; RSS 2.514.391.040,
  tepe 4.245.078.016; S7=4.999.500, S8 50/0, S8b doğru.
- Ölçülen VDB/SQLite oranları (5M, profil B): bulk_insert 29,48 s / 3,56 s (8,29x);
  index_secondary 14,43 s / 1,54 s (9,37x); index_composite 15,30 s / 1,94 s (7,90x);
  point_lookup p50 38 µs / 3 µs (12,75x); range_scan p50 28,2 ms / 47 µs (551x);
  group_by 2,14 s / 1,83 s (1,17x); join 11,12 s / 0,29 s (38,2x); order_by 5,39 s / 1,33 s (4,04x);
  distinct 2,50 s / 0,31 s (8,07x); result_stream 5,53 s / 1,58 s (3,50x);
  tx_commit 0,176 s / 0,003 s (55,6x); tx_rollback 0,011 s / 0,001 s (18,6x);
  update 28,46 s / 1,28 s (22,2x); scan 2,90 s / 0,20 s (14,7x); delete 10,09 s / 0,002 s;
  recovery_open 3,37 s / 0,031 s (109x); backup 1,03 s / 0,12 s (8,57x); restore 3,13 s / 0,13 s (24,5x).
- **Dürüst sınır — varsayılan WAL tavanı:** İlk 2M/5M koşusu varsayılan `WalMaxBytes=64 MB` ile
  tek büyük UPDATE'te (`grp=2`, satırların %10'u) `WAL boyu siniri asildi (101–257 MB > 64 MB)`
  verdi ve benchmark 14 fazda durdu; bu koşular (`B64_2000000_r1`, `B64_5000000_r1`) kanıt
  olarak korunur. 1 GiB açıkça ayarlanınca tam koşu geçti. Yani **varsayılan 64 MB WAL tavanı
  2M/5M ölçeğinde tek işlemde yetersizdir**; test/araç tavanı değiştirmedi, yalnız
  `VDB_BENCH_WAL_MAX_BYTES` ile açıkça raporladı.
- **order_by gözlemi:** 2M/5M'de `SELECT val FROM bench ORDER BY val DESC` 2.000.200 / 5.000.200
  satır döndürdü ve 2M sonuç satırı tavanına takılmadı (bu yolda tavan uygulanmıyor); bu
  davranış ayrıca ele alınmalıdır, ancak benchmark'ı engellemedi.
- **10M:** 64-bit'te henüz koşulmadı → NOT-RUN. 1M/2M/5M kademeli ölçüm tamamlandı.

### 3. Aynı turda 4 platform 112 kapı

Yeni HEAD'de (kaynak: JOIN aggregate düzeltmesi + bench_scale env) 4 platform tam süiti
sırayla koşuldu: Windows FPC 3.2.4 i386, Windows FPC 3.2.2 i386, Win64 ppcx64 3.2.2,
WSL FPC 3.2.2 linux-x86_64. Sonuçlar `reviewed_block.txt` / `gate_summary.csv` içindedir.

## SKILL23 §5 (tur 4) — 10M Odaklı 64-bit Büyük Veri Testi (`bench_10m`)

> Bu bölüm `087fe5e6cfe87560949a7db6a4b9e721d08fc40c` HEAD'inde eklenen bağımsız
> `tests/bench_10m/bench_10m.lpr` testinin kanıtıdır. 112 kapılık süite DAHİL DEĞİLDİR
> (kapı sayısı 112 sabit); ayrı standalone koşulmuştur.

### 1. Kapsam ve profil

SKILL23 §5'te 10M için istenen odaklı set: veri oluşturma (toplu INSERT), ikincil +
bileşik indeks, nokta sorgusu, aralık taraması, COUNT(*), GROUP BY, aggregate JOIN,
küçük UPDATE/DELETE, yedekleme, geri yükleme, yeniden açılış (kurtarma).
ORDER BY / DISTINCT / tam sonuç akışı gibi 10M satırı materyalize eden fazlar bu odaklı
sete bilinçli olarak DAHİL DEĞİLDİR (RAM sınırı; bunlar `bench_scale` kapısında 5k/100k/1M
ve Win64 2M/5M olarak ölçülür).

- Hedef: Win64 FPC 3.2.2 `ppcx64` `x86_64-win64`; `SOURCE_SHA256=2dd7e6bee895b4b36d28fe7cfbe51228dfa065fe5f6fd4d7928bcc695fdaee33`,
  `EXE_SHA256=01f8bd429e3c1f1936ce5df06380904c5c1f68c54c5f143a5d64e6404731738a`.
- Profil: `DurableOnFlush=0`, WAL tavanı **varsayılan** (64 MB) — küçük UPDATE/DELETE
  bu tavanın altında kaldı; `.out` `WAL_MAX_BYTES=vdb:default` yazar.
- Veri/çalışma dizini C: üzerinde (D: 0,5 GB boş; 10M çalışma dizini ~5 GB).

### 2. Sonuç: `B10M_10000000_r4` — 13 PASS, 0 FAIL, RC=0 (310 s)

| Faz | Ölçüm |
|---|---|
| schema | 1,76 ms |
| bulk_insert (10.000.000 satır, 100'lük batch) | 67,68 s |
| index_secondary `ix_bench_grp` | 30,00 s |
| index_composite `ix_bench_val_grp` | 32,27 s |
| point_lookup (100 tekrar, id=5.000.000) | toplam 16,6 ms; p50 58 µs, p95 80 µs, p99 251 µs |
| range_scan (10 tekrar, 1.000 satır aralığı) | toplam 9,19 s; p50 47,5 ms, p95/p99 8,755 s (1 tarama uç değer) |
| count_all (`COUNT(*)`) | 3,35 s |
| group_by (10 grup) | 4,55 s |
| aggregate JOIN (`bench JOIN dim`) | 25,37 s |
| update (1.000 satır, id < 1000) | 7,95 s |
| delete (100 satır, id >= 9.999.900) | 12,51 s |
| backup | 3,09 s; yedek 515.141.632 bayt (~491 MB) |
| restore | 7,60 s |
| recovery_open (yeniden açılış) | 7,82 s |

Doğruluk kontrolleri (hepsi PASS): INSERT=10.000.000; nokta `val=5.000.000`;
range `count=1000, sum=2.000.499.500`; `COUNT(*)=10.000.000`;
GROUP BY rows=10, count_sum=10.000.000, sum=49.999.995.000.000; JOIN=10.000.000;
UPDATE `id500=501, sum=500.500`; DELETE sonrası 9.999.900; güncelleme+silme sonrası
range/sum/JOIN tutarlı; yedek+geri yükleme+reopen tüm değerleri korudu (9.999.900).
Bellek: RSS 4.812.259.328 (4,81 GB), tepe RSS 6.469.918.720 (6,47 GB), yığın 658.273.472.

### 3. Dürüst sınırlar ve tarihsel denemeler

- **10M tam 42 fazlı benchmark (SQLite karşılaştırmalı) KOŞULMADI** → NOT-RUN.
  Bu bölüm 10M için yalnız odaklı test setini kanıtlar; 10M tam benchmark iddiası yoktur.
- `B10M_10000000_r1` (D: üzerinde): 63 s'de `WAL yazma hatasi: konum 7555868, 12368 bayt
  (Stream write error)` — çalışma dizini D: doldu (D: 245,4 GB toplam, 0,0 GB boş). Kanıt
  `build/s9/bench10m/runs/B10M_10000000_r1/` altında; çalışma dizini silinmeden C: temp'e
  taşındı (`bench10m_failedwork_r1`). Bu bir motor kusuru değil, ortam/disk sınırıdır.
- `B10M_10000000_r2`: RC=127 (script göreli exe yolu); script mutlak yola çevrildi.
- `B10M_10000000_r3`: 312 s, 13 PASS; yüzdelikler sıralanmamış diziden alınıyordu
  (p50/p95/p99 hatalı etiket). Sıralı `PctOf` düzeltmesinden sonra r4 koşuldu; r3
  tarihsel kayıt olarak korunur.
- **Gözlem (performans açığı):** 10M ölçeğinde 1.000 satırlık UPDATE 7,95 s, 100 satırlık
  DELETE 12,51 s sürdü; `range_scan` tekrarlarının biri 8,7 s (diğerleri ~47 ms).
  Bu, mevcut performans açıklarının 10M'de de görüldüğünü gösterir; kapatılmadı.

---

## Tur A–E — Yazma Performansı Kabul Kapıları (`write_gates`, 2026-12-19, HEAD `d8d290c`)

> Bu bölüm `VDB_V3_CRITICAL_WRITE_PERFORMANCE_SKILL.md` §7/§9 Tur A–E turunun
> güncel ölçümüdür. Önceki bölümler tarihsel kayıttır; bu bölümdeki sayılar
> `d8d290cc1b5925bdb14812487e489c8ff37486b1` HEAD'ine aittir.

### 1. Düzenek ve adalet

- Araç: `tests/bench_scale/write_gates.lpr` + `tests/bench_scale/write_gates.py`
  (`2b491ca`, `18caacc`). Her iki motor aynı şemayla
  (`bench(id INTEGER PRIMARY KEY, grp INTEGER, val INTEGER, txt TEXT)`), aynı satır
  verisiyle ve aynı işlem sınırıyla çalışır: `bulk_insert`, `range_delete_500`,
  `range_delete_10k`, `update_10k` tek tx; `autocommit_insert` satır başına tx;
  `point_delete` 200 ayrı tx.
- Profil eşleşmesi: **A** = VDB `DurableOnFlush=1` ↔ SQLite WAL + `synchronous=FULL`;
  **B** = VDB `DurableOnFlush=0` ↔ SQLite WAL + `synchronous=NORMAL`.
  `write_gates.out`: `PROFILE_MATCH=yes`, `ERRORS=0` (her iki profil).
- Yöntem (Skill §2): 1 ısınma + 5 bağımsız tekrar; P50/P95/P99; rows/s, tx/s;
  `db_bytes`/`wal_bytes`; her satırda `head`, `compiler`, `platform`, `durability`,
  `transaction`. Derleme: Windows FPC 3.2.4 i386 (`BENCH_SCALE_BUILD_RC=0`,
  `WRITE_GATES_BUILD_RC=0`); Python 3.14.0; SQLite 3.50.4.
- Ham çıktı: `build/s9/wg_A_full_d8d/` ve `build/s9/wg_B_full_d8d/`
  (`write_gates.csv`, `write_gates.json`, `write_gates_summary.csv/json`,
  `write_gates.out`).
- **Adalet sınırları (dürüst not):** (a) VDB `CheckpointBytes=8 MB` eşiğiyle otomatik
  checkpoint yapar; SQLite WAL checkpoint zamanlaması birebir aynı değildir
  (`wal_bytes` satır başına raporlanmıştır). (b) H29 hızlı PK-BETWEEN yolları
  `TPkOrdCache` (`FPkOrd`) ön-dolgusuna dayanır; bu önbellek testin kendi
  `InsertEx`/prefill sırasında dolar, ayrıca `BuildPkIdx` ısıtması yapılmamıştır.
  (c) SQLite tarafı Python `sqlite3` ile ölçülür; süre yalnız `cur.execute`/commit
  bölümüdür (doğrulama sorguları dışarıda). (d) H31 (bitişik undo tamponu) denendi,
  ölçülebilir kazanç vermedi ve geri alındı; bu koşular H31'siz `d8d290c` iledir.

### 2. Profil A (VDB `DurableOnFlush=1` ↔ SQLite WAL+FULL), 5 tekrar, µs

| İş yükü | Boyut | VDB p50 | VDB p95 | VDB p99 | SQLite p50 | SQLite p95 | SQLite p99 | Oran p50 | 3× kapısı |
|---|---:|---:|---:|---:|---:|---:|---:|---:|---|
| bulk_insert | 100.000 | 237.950 | 245.619 | 245.619 | 147.957 | 196.102 | 196.102 | 1,608x | PASS |
| bulk_insert | 1.000.000 | 3.077.102 | 4.240.875 | 4.240.875 | 1.447.336 | 1.692.027 | 1.692.027 | 2,126x | PASS |
| autocommit_insert | 10.000 | 4.191.553 | 4.972.594 | 4.972.594 | 3.482.839 | 3.519.555 | 3.519.555 | 1,203x | PASS |
| autocommit_insert | 100.000 | 43.881.546 | 44.786.572 | 44.786.572 | 37.957.959 | 39.771.582 | 39.771.582 | 1,156x | PASS |
| point_delete | 100.000 | 75.623 | 85.303 | 85.303 | 280.060 | 299.149 | 299.149 | 0,270x | PASS |
| range_delete_500 | 100.000 | 1.430 | 1.819 | 1.819 | 429 | 502 | 502 | **3,333x** | **FAIL** |
| range_delete_10k | 100.000 | 13.973 | 15.596 | 15.596 | 1.323 | 1.465 | 1.465 | **10,562x** | **FAIL** |
| update_10k | 100.000 | 40.089 | 43.171 | 43.171 | 3.964 | 4.210 | 4.210 | **10,113x** | **FAIL** |

### 3. Profil B (VDB `DurableOnFlush=0` ↔ SQLite WAL+NORMAL), 5 tekrar, µs

| İş yükü | Boyut | VDB p50 | VDB p95 | VDB p99 | SQLite p50 | SQLite p95 | SQLite p99 | Oran p50 | 3× kapısı |
|---|---:|---:|---:|---:|---:|---:|---:|---:|---|
| bulk_insert | 100.000 | 254.914 | 264.261 | 264.261 | 104.203 | 109.575 | 109.575 | 2,446x | PASS |
| bulk_insert | 1.000.000 | 3.379.887 | 4.539.456 | 4.539.456 | 1.360.858 | 1.535.821 | 1.535.821 | 2,484x | PASS |
| autocommit_insert | 10.000 | 765.790 | 804.844 | 804.844 | 329.917 | 350.499 | 350.499 | 2,321x | PASS |
| autocommit_insert | 100.000 | 6.371.801 | 8.403.065 | 8.403.065 | 3.227.243 | 3.394.932 | 3.394.932 | 1,974x | PASS |
| point_delete | 100.000 | 11.231 | 11.558 | 11.558 | 5.148 | 5.511 | 5.511 | 2,182x | PASS |
| range_delete_500 | 100.000 | 1.339 | 1.896 | 1.896 | 152 | 184 | 184 | **8,809x** | **FAIL** |
| range_delete_10k | 100.000 | 13.455 | 14.276 | 14.276 | 884 | 942 | 942 | **15,221x** | **FAIL** |
| update_10k | 100.000 | 24.292 | 24.796 | 24.796 | 1.795 | 1.946 | 1.946 | **13,533x** | **FAIL** |

Not: 5 tekrarlık örnekte p95/p99 indeks formülü (`round((n-1)*p/100)`) 5 eleman
için aynı uç değere (maks) düşer; p50 medyandır.

### 4. Tur C kök neden (ölçülen, kapatılmayan)

- `update_10k` / `range_delete_10k`: satır başına maliyet `FastUpdatePkRange` /
  `FastDeletePkRange` içinde get (~1,06 µs/satır) + binary patch (~0,17 µs/satır) +
  put (~0,47 µs/satır) + `ApplyBatch` `PutWithOld`/`DeleteWithOld` (~0,7–0,8 µs/satır)
  + WAL/commit'ten oluşur (profwrite 10K, H30). Ana kaynak heap anahtar uzayının
  rastgele hash dağılımıdır: `FastKeyHash` → `DirHash` ardışık PK'ları `FDir`
  (~6 MB, L3 dışında sık erişim) içinde rastgele yuvalara dağıtır; SQLite sıralı
  B-tree'de aynı aralık yakın sayfalarda kalır.
- `autocommit_insert` (B): commit başına ~40,7 µs (WAL okuma/yazma 20,2; hazırlık 10,3;
  checkpoint 5,9; `cm:apply` 5,9; datawrite 3,2; release 3,2 µs).
- `point_delete` (B) 2,18x PASS; bulk 100K/1M 2,1–2,5x PASS (marj dar).
- H31 (bitişik undo tamponu: `PutWithOldInto`/`DeleteWithOldInto`,
  `AppendOldToBuf`) denendi; `update_cold` UPD ~15,8–16,1 ms (H30 ~14,3 ms),
  `range_cold` 10K commit ~7,2 ms (H30 ~7,1 ms), quick B8 16,6/21,6 ms — belirgin
  kazanç yok, **geri alındı** (`build/s9/h31_reverted.diff`), üretim ağacına girmedi.

### 5. Tur E kararı

**`FAIL — WRITE PERFORMANCE STILL BLOCKING`**

- PASS: bulk INSERT 100K/1M (A/B), autocommit INSERT 10K/100K (A/B), PK point DELETE
  (A/B).
- FAIL: PK range DELETE 500 (3,33x A / 8,81x B), PK range DELETE 10K (10,56x A /
  15,22x B), UPDATE 10K (10,11x A / 13,53x B) — 3× release eşiği aşılıyor.
- Güvenlik/regresyon: WSL tam 112-kapı süiti `d8d290c` üzerinde `108 PASS / 4 SKIP /
  0 FAIL` (`build/s9/gates_wsl10.log`, `KOSAN KAPI: 108`, `FULL_SUITE_RC=0`;
  SKIP'ler `pg_client_matrix`, `interop_external`, `fixtures_openssl`,
  `selftest_openssl` — PASS sayılmadı); WSL `run_regs_one.sh` 14 kapı (Skill §8)
  `REGS_FAILED=0`; `run_literal_insert.sh` 14 PASS / 0 FAIL; `repl_v3` 270 PASS /
  0 FAIL / 0 NOTRUN (`d8d290c` dizin fsync düzeltmesiyle). Kalan yavaş yollar için
  derin motor değişikliği (PK-sıralı sayfa-yerel toplu silme/güncelleme veya dizin
  yapısı değişimi) gerekir; bu turda yapılmadı.
