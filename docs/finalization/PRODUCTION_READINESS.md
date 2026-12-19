> **Reviewed HEAD:** `087fe5e6cfe87560949a7db6a4b9e721d08fc40c` (2026-12-18)
> **Güncel tam süit (tur 3, kaynak `87dd77d`; motor kodu sonrasında değişmedi — yalnız bağımsız `bench_10m` testi eklendi, 112 kapı listesi sabit):** 112 kapı → Windows FPC 3.2.4 i386 `111 PASS / 1 SKIP / 0 FAIL` (`build/s9/gates_full30.log`), Windows FPC 3.2.2 i386 `111 PASS / 1 SKIP / 0 FAIL` (`build/s9/gates_win322d.log`), Win64 FPC 3.2.2 `x86_64-win64` `111 PASS / 1 SKIP / 0 FAIL` (`build/s9/gates_win64d.log`), WSL FPC 3.2.2 `linux-x86_64` `108 PASS / 4 SKIP / 0 FAIL` (`build/s9/gates_wsl6.log`); 4341 PASS / 0 FAIL / 11 SKIP alt kontrol; tek SKIP nedeni `pg_client_matrix` (gerçek PostgreSQL istemcisi yok); WSL SKIP'leri `pg_client_matrix`, `interop_external` (pyarrow yok), `fixtures_openssl`, `selftest_openssl` (OpenSSL DLL yolu verilmedi). Makine okunur: `docs/finalization/gate_summary.csv` (112 satır) + `notrun_register.csv` (9 satır).
> **10M odaklı 64-bit test seti (`087fe5e`, `tests/bench_10m/bench_10m.lpr`):** Win64 FPC 3.2.2 `ppcx64` `x86_64-win64`, `B10M_10000000_r4` (C: çalışma dizini, `DurableOnFlush=0`, varsayılan 64 MB WAL): 310 s, **13 PASS / 0 FAIL**, RC=0; 10M toplu INSERT 67,68 s, ikincil indeks 30,00 s, bileşik indeks 32,27 s, nokta p50 58 µs, range p50 47,5 ms (1 uç tarama 8,755 s), COUNT(*) 3,35 s, GROUP BY 4,55 s, aggregate JOIN 25,37 s, UPDATE 1.000 satır 7,95 s, DELETE 100 satır 12,51 s, yedek 515.141.632 bayt/3,09 s, restore 7,60 s, recovery_open 7,82 s; RSS 4.812.259.328, tepe 6.469.918.720. `B10M_10000000_r1` (D: disk doldu, WAL yazma hatası) ve `r2` (RC=127 path) kanıtı korunur; `r3` sıralanmamış yüzdelik nedeniyle `r4` ile değiştirildi (tarihsel). **10M tam 42 fazlı SQLite karşılaştırmalı benchmark NOT-RUN.**
> **Aggregate JOIN 2M tavanı düzeltmesi (`87dd77d`):** `VDbExecutor.pas` `TryJoinAgg`/`EmitMatch` 2M eşleşme tavanı yalnız non-aggregate yolda kalır (aggregate satır materyalize etmez); sayaçlar Int64. Kırmızı `build/s9/lim_red_join` 28 PASS/3 FAIL (`L9a/L9c/L9e` `ecLimit JOIN sonucu cok buyuk`), yeşil `build/s9/lim_green` 31 PASS/0 FAIL (`L9a/L9c=2000100`, `L9b/L9d=ecLimit`, `L9e=0`).
> **Win64 büyük veri (`87dd77d` + `bench_scale` `VDB_BENCH_WAL_MAX_BYTES`):** FPC 3.2.2 `ppcx64` `x86_64-win64`; `B64_2000000_wal1g_r2` (63 s) ve `B64_5000000_wal1g_r2` (170 s), profil B (`DurableOnFlush=0` ↔ SQLite `synchronous=NORMAL`), `VDB_BENCH_WAL_MAX_BYTES=1 GiB` açıkça ayarlı: 42 faz, 11 PASS/0 FAIL, 13/13 doğruluk kontrolü iki motorda eşit, S7 4.999.500, S8 50/0, S8b doğru, S9 toplam=81.400 yanlış=0. 5M: RSS 2.514.391.040, tepe 4.245.078.016. Varsayılan 64 MB WAL tavanı tek büyük UPDATE'te yetmedi (`B64_2000000_r1`/`B64_5000000_r1` 14 fazda `WAL boyu siniri asildi` NOT-RUN kanıtı korunur).
> **32/64-bit denetimi tur 2 (`0b7aed3`):** Önceki kanıt korunur (WAL tampon sert tavanı, `InstallPage` `VDB_MAX_PAGES`, `NextLSN` sarma, `VDbIdxFile` 2 GB, `VDbUndo` Int64, Arrow/Events/Replication/ChangeLog sınırları; WSL Valgrind 11 hedef `build/s9/valgrind4/` 0 hata, 0 definitely lost).
> **SKILL23 turları ek kanıtlar:** 15 dk soak `build/s9/soak900g` (HEAD `3834f5a`) 12 PASS/0 FAIL; 1 saat soak `build/s9/soak3600a` (HEAD `471bc06`) 12 PASS/0 FAIL; WSL Valgrind Memcheck 11 hedef `build/s9/valgrind4/` 0 hata, 0 definitely lost; heaptrc 12 hedef (`build/s9/heaptrc/`); benchmark/SQLite A/B `bench_new`, `bench_extra_out`, `bench_workloads` (HEAD `471bc06`); 6h/24h soak, 10M tam benchmark, gerçek PostgreSQL, ARM/macOS/BSD, 32-bit Linux/big-endian NOT-RUN (`notrun_register.csv`).
> **STALE:** Bu belgenin aşağıdaki eski tarihli/SHA'lı bölümleri tarihsel kayıttır; güncel durum bu blokta ve sona eklenen SKILL23 bölümlerindendir.

# Üretim Hazırlığı (Production Readiness) — VDB V3

**Tarih:** 2026-12-13
**Commit:** `daa990a34168410d379599a9b272ac349e332644` (= `origin/main`)
**Sürüm:** dosya formatı v5 (`$33424456`), API 1.2 (`$00010200`), extension 1.0, SHM 1
**Program:** `VDB_V3_FINAL_SKILL.md` §15 — 12 zorunlu belgeden 12. sıradaki rapor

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
| Başlangıç / bitiş | 2026-12-12 22:36:53 → 23:01:32 |
| Test süresi | 24 dk 39 sn |
| PASS | 91 kapı / 3.723 kontrol |
| FAIL | 0 |
| SKIP | 4 kapı / 14 alt test |
| NOT-RUN | 7 (kapı içi) + 10 (kapı dışı) |
| Log | `build/s9/gates_full7.log`, `build/gates_full7/` |
| Makine-okunur | `docs/finalization/gate_summary.csv`, `notrun_register.csv` |

---

## 2. KARAR: **ÜRETİME HAZIR DEĞİL** (koşullu)

VDB V3 bugün **tek kullanıcılı, yerel, yedekli, ağsız** kullanım için yeterince
sağlam görünüyor. **Ağ üzerinden, TLS ile, çok kullanıcılı üretim** için **hazır
değil**. Gerekçeler aşağıda tek tek sayılmıştır; hiçbiri "muhtemelen sorun değil"
diye geçiştirilmemiştir.

### 2.1 Blokajlar (bunlar kapanmadan üretime çıkılmaz)

| # | Blokaj | Kanıt | Kapanış koşulu |
|---:|---|---|---|
| B1 | **TLS doğrulanmadı** | `tls_client.run.log`: `ATLANDI … libcrypto.3.dylib yuklenemedi`; `network_limits` 4 SKIP | Makinede OpenSSL kurulur/statik bağlanır; `tls_client` + NL15/NL22/NL23 PASS |
| B2 | **P1-C: eşzamanlı açılış hatası** | 1M + `durable=0`'da `WAL veritabani kimligi dogrulanamadi` (25 başarılı, 0 ret) | `DeriveDbId` retry bütçesi düzeltilir; 1M'de S8 PASS |
| B3 | **P1-B: alt sorgu OOM** | 100k'da `Out of memory`, 20k'da 14,87 s/sorgu (O(n^1,4)) | Planlayıcı/yürütücü düzeltilir veya açık dokümante sınır konur |
| B4 | **P1-A: ROLLBACK indeksleri yeniden kuruyor** | 1M'de 2.046 s vs 645 µs | `AbortBatch` fark tabanlı geri alma |
| B5 | **Uzun soak yok** | yalnız 25 sn (`soak.run.log`) | 1h + 6h + 24h soak PASS |
| B6 | **10M ölçek yok** | `bench_10m` NOT-RUN (32-bit) | 64-bit derleme veya 10M koşusu |

### 2.2 Blokaj olmayan ama bilinmesi gerekenler

| Konu | Durum | Etki |
|---|---|---|
| P1-D (JOIN/aralık/akış süperlineer) | hipotez, profili çıkarılmadı | 1M'de 138 s / 12 s / 309 s — büyük veride yavaş |
| P2 `bulk_insert` ~88 µs/satır | ölçüldü | 1M toplu yükleme ~134 s |
| P3 kapanış 7-57x yavaş | ölçüldü | günlük kullanımda hissedilir |
| 4 kapı SKIP (`pg_client_matrix`, `fixtures_openssl`, `selftest_openssl`, `tls_client`) | koşmadı | PostgreSQL istemci uyumu ve TLS kanıtlanmadı |
| Tam süit yalnız Win FPC 3.2.4 | 3 program × 3 derleyici | taşınabilirlik kısmi kanıt |
| ASan/Valgrind yok | NOT-RUN | bellek hataları görülmemiş olabilir |
| `null_order_asc` farkı (P2 düzeyi) | belgelenmiş | `ORDER BY` taşınabilirliği |

---

## 3. Hazır olanlar (kanıtlı)

| Alan | Kanıt | Rapor |
|---|---|---|
| Bütünlük | `btree_integrity` 152, `integrity_check` 32, `page_integrity` 14 | `CRASH_RECOVERY_REPORT.md` |
| Çökme kurtarma | 11 öldürme noktası, yarım işlem yok, `rc=9` | `CRASH_RECOVERY_REPORT.md` |
| Yedek / geri yükleme | 31 PASS; bozuk yedek reddi; **başarısız restore hedefi bozmuyor**; artımlı 0/1 sayfa | `BACKUP_RESTORE_REPORT.md` |
| SQL doğruluğu | 21 kapı / 1.100 PASS; 4 fark açık hata | `SQL_CORRECTNESS_REPORT.md` |
| Eşzamanlılık | 13 kapı / 709 PASS; LSN kesin artış | `CONCURRENCY_REPORT.md` |
| Replikasyon | `repl_v3` 268 PASS / 0 NOTRUN; şifresiz gönderici reddi | `SECURITY_REPORT.md` §7 |
| Kriptografi | 155 PASS (FIPS/RFC/NIST vektörleri) | `SECURITY_REPORT.md` §8 |
| Format | v3/v4 okunur, v2/v6+ reddedilir | `PLATFORM_VALIDATION_REPORT.md` §4 |
| Depolama | 1M'de VDB 48,64 MB vs SQLite 48,51 MB (%0,27) | `SQLITE_BENCHMARK_REPORT.md` |

---

## 4. Kullanım senaryosuna göre hazırlık

| Senaryo | Durum | Gerekçe |
|---|---|---|
| Tek kullanıcı, yerel dosya, düzenli yedek | **Koşullu uygun** | 0 FAIL, yedek/geri yükleme ve kurtarma sağlam; P2/P3 yavaşlığı kabul edilebilirse |
| Yerel, çok süreçli yazıcı | **Koşullu** | 709 PASS ama P1-C açık (1M + `durable=0`) |
| Ağ üzerinden, TLS ile | **UYGUN DEĞİL** | B1: TLS hiç doğrulanmadı |
| TLS'li replikasyon | **UYGUN DEĞİL** | B1 + `tls_replication` NOT-RUN |
| 10M+ satır | **UYGUN DEĞİL** | B6, 32-bit adres alanı |
| Yoğun alt sorgu iş yükü | **UYGUN DEĞİL** | B3: 100k'da OOM |
| Yoğun ROLLBACK iş yükü | **UYGUN DEĞİL** | B4: 1M'de 2.046 s |

---

## 5. Üretime çıkış için sıralı plan

1. **Ölçüm altyapısını tamamla:** OpenSSL kur → `tls_client` + NL15/NL22/NL23 → B1 kapanır.
2. **P1-C düzelt:** `DeriveDbId` retry bütçesi + `SetDatabaseId` çağrısı → 1M S8 PASS.
3. **P1-A düzelt:** `TVTableDb.AbortBatch` fark tabanlı geri alma → ROLLBACK ölçümü.
4. **P1-B/P1-D profille:** alt sorgu ve JOIN planı; OOM'un kökü bulunmadan "sınır koy" yeterli değil.
5. **Uzun soak:** 1h → 6h → 24h (aynı `soak` kapısı, `SOAK_SURESI` ile).
6. **64-bit derleme + 10M** ölçümü (veya 10M'nin desteklenmediğini belgeleyip sınır koy).
7. **Tam süiti 3 derleyicide koştur** (~25 dk × 2 ek).
8. **Kademeli yayın:** tek kullanıcı → küçük ekip (yerel) → ağ (yalnız TLS + auth) →
   çok kullanıcılı. Her adımda geri dönüş: son doğrulanmış yedekten restore.

---

## 6. Geri dönüş (rollback) planı

- **Veri:** her yayın öncesi `VerifyBackup` ile doğrulanmış tam yedek; artımlı yedek
  zinciri `incremental_trunk` ile kontrol edilir.
- **Yazılım:** commit `daa990a` etiketli; geri dönüş `git` ile değil, **dağıtılan
  ikiliyi** önceki sürümle değiştirmekle yapılır.
- **Format:** geri dönüş **aynı format v5** içinde kalmalı; v6'ya yazılmış bir dosya
  v5 motoruyla açılmaz (format_compat bunu açıkça reddediyor).
- **Kabul:** geri dönüş sonrası `integrity_check` + `verify` temiz olmalı.

---

## 7. İzleme (üretimde bakılacaklar)

| Gösterge | Neden | Kanıt |
|---|---|---|
| WAL boyu | sert tavan 64 MiB; soak'ta tepe 732.928 B (%1,1) | `soak.run.log` SO10 |
| Tutamaç / thread sayısı | sızıntı göstergesi; soak'ta fark 0 | SO6/SO7 |
| Yeniden açılış süresi | 1M'de 648,6 ms | benchmark §6 |
| Kapanış süresi | P3: 7-57x yavaş | `OPEN_ISSUES.md` |
| `Verify` sonucu | bütünlük | her bakımda |

---

## 8. Sonuç

Kapı süiti **0 FAIL** verdi ve çekirdek veri güvenliği (bütünlük, kurtarma, yedek)
geniş biçimde kanıtlandı. Buna karşın **6 blokaj** açıktır ve bunların ikisi (TLS,
P1-C) doğrudan üretim hatası üretir.

**Karar: üretime hazır değil.** Tek kullanıcılı yerel kullanım **koşullu** olarak
mümkündür; ağ/TLS/çok kullanıcı/10M senaryoları için §5'teki sıra izlenmelidir.

Bu belge bir onay değil, **hazırlık durumunun dürüst fotoğrafıdır**.

---

## SKILL23 §10 — Son Release Karar Matrisi ve Karar (2026-12-17, HEAD `9b731aab852ae2dac3e314cbe1ff91d4e448e9aa`)

> Yukarıdaki 2026-12-13 tarihli "Üretime Hazır Değil" değerlendirmesi tarihsel
> kayıttır (o tarihte TLS doğrulanmamış, P1-A/B/C açıktı, soak 25 sn'ydi). Bu bölüm
> SKILL23 turunun son kanıtlarına dayanan güncel karar matrisidir.

### 10.1 Karar matrisi

| Alan | Release kanıtı (HEAD `9b731aa`, 2026-12-17) | Durum |
|---|---|---|
| P1-A/B/C ve Event ACK | `sql_scale`/`sql_index_scale`/`merge_hash`/`stream_spill`/`events_delivered` PASS; P1-B 100k OOM ve P1-A ROLLBACK maliyeti performans işi olarak açık; `bench_extra` 1M'de subquery/upsert **NOT-RUN** (100k OOM kanıtı) | Kısmi |
| B+Tree sahipliği | `btree_diff` managed-string differential PASS; Valgrind `btree_diff`/`btree_disk` 0 hata, 0 definitely lost; heaptrc 0 unfreed | Doğrulandı |
| Crash recovery | `wal_crash` 41 PASS, `crash_stress`, `backup_restore`, `page_corrupt` PASS; Valgrind `wal_matrix`/`backup_restore`/`page_corrupt` 0 hata | Doğrulandı |
| TLS | `tls_client` 10/0, `repl_tls` 12/0, `fixtures_openssl`/`selftest_openssl` PASS (Win/Win64 OpenSSL DLL), `crypto_interop` 33/0, `crypto_interop_ext` 30/0 | Doğrulandı |
| TLS replication | `repl_tls` 12/0, `repl_v3` 268-270/0, `repl_security` 18/0 | Doğrulandı |
| Çok süreçli yazıcı | `multi_writer`, `lock_*`, `schema_busy_retry` PASS; `wal_open_race` 3 PASS (12 thread × 150 tur 0 hata); Valgrind `repl_security`/`repl_v3` 0 hata; 3600 s soak concurrency fazı `hata=0` | Doğrulandı |
| 64-bit | Win64 FPC 3.2.2 `x86_64-win64` 111 PASS/1 SKIP; WSL FPC 3.2.2 `linux-x86_64` 108 PASS/4 SKIP; `portability` PASS; 32/64 disk formatı aynı | Doğrulandı (latent notlar var) |
| Büyük veri | 5k/100k/1M PASS; 2M/5M/10M **NOT-RUN**; 32-bit 10M `EOutOfMemory`; 32/64 audit'te 6 latent taşma şüphelisi düzeltilmedi | **Eksik** |
| Uzun çalışma | 15 dk soak (`3834f5a`) 12 PASS/0 FAIL; 1 saat soak (`471bc06`) 12 PASS/0 FAIL (`9b731aa` farkı tek satır `closeOk := False`, soak/benchmark kanıtı `471bc06`'da toplandı); 6h/24h **NOT-RUN** | Kısmi |
| Bellek güvenliği | WSL Valgrind 11 hedef: düzeltme sonrası 0 hata, 0 definitely lost (bkz. `SECURITY_REPORT.md`); `TVdbPageEngine.Close` `closeOk` başlatılmamış değeri düzeltildi; heaptrc 12 hedef (unfreed bloklar test çıkışında kapatılmayan oturumlar; `oom` -gh MM çatışması) | Doğrulandı (sınırlı hedef) |
| SQL uyumluluğu | `sql_differential` 33 PASS, `pg=not-run`; `pg_client_matrix` SKIP (gerçek PostgreSQL istemcisi yok); 4 fark sınıflandırıldı (`null_order_asc` P2, `groupby_alias` P3, `SUBSTR` P2, `div_by_zero` P3) | **Eksik (PG yok)** |
| Performans | Güncel ve adil SQLite A/B (5k/100k×5, 1M×3; Profil A `DurableOnFlush=1`/`FULL`, B `0`/`NORMAL`); büyük açıklar: range_scan ~609x, delete ~1174x, upsert 260-1280x, close ~88x, recovery_open ~64x, join ~38x | Ölçüldü, açıklar açık |
| Raporlar | Tek HEAD SHA (`9b731aa`), makineyle üretilmiş `gate_summary.csv` (112 satır: 111 PASS, 1 SKIP) ve `notrun_register.csv`; 24 md güncel blok + tarihsel bölümler | Doğrulandı |

### 10.2 Karar

**KARAR: KOŞULLU KULLANIMA HAZIR**

Gerekçe (dürüst):

- **Desteklenen kullanım:** Tek kullanıcılı / kontrollü yerel dosya kullanımı;
  düzenli, `VerifyBackup` ile doğrulanmış yedek alınması koşuluyla; ≤1M satır
  veri hacminde; performans açıkları (özellikle `range_scan`, `delete`, `upsert`,
  `close`, `recovery_open`, `join`) kabul edilebilir iş yüklerinde; 32-bit veya
  64-bit Windows/Linux istemci kullanımında.
- **Desteklenmeyen / önerilmeyen kullanım:**
  - Gerçek PostgreSQL'e karşı doğrulanmamış SQL uyumluluğu (canlı PG testi yok;
    `null_order_asc` gibi taşınabilirlik farkları var).
  - >1M satır / 2M-10M ölçek (NOT-RUN; 32-bit'te 10M OOM; 6 latent taşma
    şüphelisi açık).
  - 6 saat ve üzeri kesintisiz üretim yükü (6h/24h soak NOT-RUN; "24 saat stabil"
    denmez).
  - 1M ölçekte alt sorgu/upsert iş yükleri (100k'da OOM kanıtı, 1M NOT-RUN).
  - Ağ üzerinden çok kullanıcılı üretim onayı: TLS ve replikasyon kapıları
    doğrulandı, ancak gerçek PG istemcisi/uzun soak/10M doğrulanmadan bu kapsam
    için koşulsuz onay verilmez.
- **"ÜRETİME HAZIR" seçilmedi** çünkü gerçek PostgreSQL karşılaştırması, 6h/24h
  soak ve 2M/5M/10M büyük veri doğrulaması yoktur; 32/64 latent taşma şüphelileri
  açıktır.
- **"ÜRETİME HAZIR DEĞİL" seçilmedi** çünkü 4 platformda 112 kapılı süit
  (`9b731aa`) 0 FAIL verdi, TLS/replikasyon/crash recovery/bellek denetimi
  (Valgrind: 11 hedef, 0 hata, 0 definitely lost) doğrulandı ve 1 saatlik soak
  12 PASS/0 FAIL tamamlandı; çekirdek veri güvenliği açısından yerel kullanım
  için yeterli kanıt vardır.

### 10.3 Kalan işler (koşulsuz onaydan önce)

1. Gerçek PostgreSQL istemcisi/sunucusu ile `pg_client_matrix` + `sql_differential`
   canlı bacağı.
2. 2M / 5M / 10M kademeleri (64-bit ortamda) ve 32/64 audit bulgularının
   kapatılması.
3. 6 saat ve 24 saat soak.
4. `range_scan`/`delete`/`upsert`/`close`/`recovery_open`/`join` performans
   açıklarının kapatılması (her biri için kırmızı/yeşil test).
5. 1M alt sorgu/upsert OOM'unun kök nedeninin giderilmesi.

---

## SKILL23 §10 (güncelleme) — 32/64-bit Denetimi Tur 2 Sonrası (2026-12-17, HEAD `0b7aed3ff10b125e32a83d2d156274c5684de707`)

> 32/64-bit audit tur 2: 7 latent şüphe kırmızı/yeşil test ile kapatıldı
> (`VDbPageWal` WAL tampon tavanı + Int64 ofset, `InstallPage` `VDB_MAX_PAGES`
> tavanı, `NextLSN` LSN sarma yerine kontrollü `ecLimit`, `VDbIdxFile` 2 GB
> sınırı, `VDbUndo` Int64 offset, `VDbArrow/VDbEvents/VDbReplication/VDbChangeLog`
> 2 GB / 256 MB kontrolleri). Kırmızı kanıtlar: `build/s9/wl_red` (20 PASS/5 FAIL),
> `build/s9/ipc_red` (C2/C3 FAIL), `build/s9/lim_red` (21 PASS/4 FAIL); yeşil:
> `wl_green` 25/0, `ipc_green` 11/0, `lim_green` 25/0. 4 platform 112 kapı
> yeni HEAD'de yeniden koşuldu: Win 3.2.4 111/1/0, Win 3.2.2 111/1/0,
> Win64 111/1/0, WSL 108/4/0 (SKIP'ler aynı). Aşağıdaki bölüm bir önceki
> turun (`9b731aa`) karar matrisini tarihsel kayıt olarak korur; bu turda
> 32/64 latent şüpheliler kapandı, ancak büyük veri (2M/5M/10M), 6h/24h
> soak, gerçek PostgreSQL ve performans açıkları açık olduğu için karar
> değişmedi: **KOŞULLU KULLANIMA HAZIR**.

## SKILL23 §10 — Son Release Karar Matrisi ve Karar (2026-12-17, HEAD `9b731aab852ae2dac3e314cbe1ff91d4e448e9aa`)

> Yukarıdaki 2026-12-13 tarihli "Üretime Hazır Değil" değerlendirmesi tarihsel
> kayıttır (o tarihte TLS doğrulanmamış, P1-A/B/C açıktı, soak 25 sn'ydi). Bu bölüm
> SKILL23 turunun son kanıtlarına dayanan güncel karar matrisidir.

### 10.1 Karar matrisi

| Alan | Release kanıtı (HEAD `9b731aa`, 2026-12-17) | Durum |
|---|---|---|
| P1-A/B/C ve Event ACK | `sql_scale`/`sql_index_scale`/`merge_hash`/`stream_spill`/`events_delivered` PASS; P1-B 100k OOM ve P1-A ROLLBACK maliyeti performans işi olarak açık; `bench_extra` 1M'de subquery/upsert **NOT-RUN** (100k OOM kanıtı) | Kısmi |
| B+Tree sahipliği | `btree_diff` managed-string differential PASS; Valgrind `btree_diff`/`btree_disk` 0 hata, 0 definitely lost; heaptrc 0 unfreed | Doğrulandı |
| Crash recovery | `wal_crash` 41 PASS, `crash_stress`, `backup_restore`, `page_corrupt` PASS; Valgrind `wal_matrix`/`backup_restore`/`page_corrupt` 0 hata | Doğrulandı |
| TLS | `tls_client` 10/0, `repl_tls` 12/0, `fixtures_openssl`/`selftest_openssl` PASS (Win/Win64 OpenSSL DLL), `crypto_interop` 33/0, `crypto_interop_ext` 30/0 | Doğrulandı |
| TLS replication | `repl_tls` 12/0, `repl_v3` 268-270/0, `repl_security` 18/0 | Doğrulandı |
| Çok süreçli yazıcı | `multi_writer`, `lock_*`, `schema_busy_retry` PASS; `wal_open_race` 3 PASS (12 thread × 150 tur 0 hata); Valgrind `repl_security`/`repl_v3` 0 hata; 3600 s soak concurrency fazı `hata=0` | Doğrulandı |
| 64-bit | Win64 FPC 3.2.2 `x86_64-win64` 111 PASS/1 SKIP; WSL FPC 3.2.2 `linux-x86_64` 108 PASS/4 SKIP; `portability` PASS; 32/64 disk formatı aynı | Doğrulandı (latent notlar var) |
| Büyük veri | 5k/100k/1M PASS; 2M/5M/10M **NOT-RUN**; 32-bit 10M `EOutOfMemory`; 32/64 audit'te 6 latent taşma şüphelisi düzeltilmedi | **Eksik** |
| Uzun çalışma | 15 dk soak (`3834f5a`) 12 PASS/0 FAIL; 1 saat soak (`471bc06`) 12 PASS/0 FAIL (`9b731aa` farkı tek satır `closeOk := False`, soak/benchmark kanıtı `471bc06`'da toplandı); 6h/24h **NOT-RUN** | Kısmi |
| Bellek güvenliği | WSL Valgrind 11 hedef: düzeltme sonrası 0 hata, 0 definitely lost (bkz. `SECURITY_REPORT.md`); `TVdbPageEngine.Close` `closeOk` başlatılmamış değeri düzeltildi; heaptrc 12 hedef (unfreed bloklar test çıkışında kapatılmayan oturumlar; `oom` -gh MM çatışması) | Doğrulandı (sınırlı hedef) |
| SQL uyumluluğu | `sql_differential` 33 PASS, `pg=not-run`; `pg_client_matrix` SKIP (gerçek PostgreSQL istemcisi yok); 4 fark sınıflandırıldı (`null_order_asc` P2, `groupby_alias` P3, `SUBSTR` P2, `div_by_zero` P3) | **Eksik (PG yok)** |
| Performans | Güncel ve adil SQLite A/B (5k/100k×5, 1M×3; Profil A `DurableOnFlush=1`/`FULL`, B `0`/`NORMAL`); büyük açıklar: range_scan ~609x, delete ~1174x, upsert 260-1280x, close ~88x, recovery_open ~64x, join ~38x | Ölçüldü, açıklar açık |
| Raporlar | Tek HEAD SHA (`9b731aa`), makineyle üretilmiş `gate_summary.csv` (112 satır: 111 PASS, 1 SKIP) ve `notrun_register.csv`; 24 md güncel blok + tarihsel bölümler | Doğrulandı |

### 10.2 Karar

**KARAR: KOŞULLU KULLANIMA HAZIR**

Gerekçe (dürüst):

- **Desteklenen kullanım:** Tek kullanıcılı / kontrollü yerel dosya kullanımı;
  düzenli, `VerifyBackup` ile doğrulanmış yedek alınması koşuluyla; ≤1M satır
  veri hacminde; performans açıkları (özellikle `range_scan`, `delete`, `upsert`,
  `close`, `recovery_open`, `join`) kabul edilebilir iş yüklerinde; 32-bit veya
  64-bit Windows/Linux istemci kullanımında.
- **Desteklenmeyen / önerilmeyen kullanım:**
  - Gerçek PostgreSQL'e karşı doğrulanmamış SQL uyumluluğu (canlı PG testi yok;
    `null_order_asc` gibi taşınabilirlik farkları var).
  - >1M satır / 2M-10M ölçek (NOT-RUN; 32-bit'te 10M OOM; 6 latent taşma
    şüphelisi açık).
  - 6 saat ve üzeri kesintisiz üretim yükü (6h/24h soak NOT-RUN; "24 saat stabil"
    denmez).
  - 1M ölçekte alt sorgu/upsert iş yükleri (100k'da OOM kanıtı, 1M NOT-RUN).
  - Ağ üzerinden çok kullanıcılı üretim onayı: TLS ve replikasyon kapıları
    doğrulandı, ancak gerçek PG istemcisi/uzun soak/10M doğrulanmadan bu kapsam
    için koşulsuz onay verilmez.
- **"ÜRETİME HAZIR" seçilmedi** çünkü gerçek PostgreSQL karşılaştırması, 6h/24h
  soak ve 2M/5M/10M büyük veri doğrulaması yoktur; 32/64 latent taşma şüphelileri
  açıktır.
- **"ÜRETİME HAZIR DEĞİL" seçilmedi** çünkü 4 platformda 112 kapılı süit
  (`9b731aa`) 0 FAIL verdi, TLS/replikasyon/crash recovery/bellek denetimi
  (Valgrind: 11 hedef, 0 hata, 0 definitely lost) doğrulandı ve 1 saatlik soak
  12 PASS/0 FAIL tamamlandı; çekirdek veri güvenliği açısından yerel kullanım
  için yeterli kanıt vardır.

### 10.3 Kalan işler (koşulsuz onaydan önce)

1. Gerçek PostgreSQL istemcisi/sunucusu ile `pg_client_matrix` + `sql_differential`
   canlı bacağı.
2. 2M / 5M / 10M kademeleri (64-bit ortamda) ve 32/64 audit bulgularının
   kapatılması.
3. 6 saat ve 24 saat soak.
4. `range_scan`/`delete`/`upsert`/`close`/`recovery_open`/`join` performans
   açıklarının kapatılması (her biri için kırmızı/yeşil test).
5. 1M alt sorgu/upsert OOM'unun kök nedeninin giderilmesi.

## SKILL23 §10 (güncelleme 2) — Win64 2M/5M Büyük Veri ve Aggregate JOIN Düzeltmesi Sonrası (2026-12-18, HEAD `87dd77d`)

> Bu bölüm 32/64-bit denetimi tur 2 (`0b7aed3`) sonrasındaki tur 3'ün kanıtlarına
> dayanır. Yukarıdaki iki değerlendirme tarihsel kayıttır; bu bölüm güncel durumu
> verir.

### 10.4 Karar matrisi (güncelleme)

| Alan | Release kanıtı (HEAD `87dd77d`, 2026-12-18) | Durum |
|---|---|---|
| P1-A/B/C ve Event ACK | Önceki kanıt korunur; `sql_scale`/`sql_index_scale`/`merge_hash`/`stream_spill`/`events_delivered` PASS; P1-B 100k OOM ve P1-A ROLLBACK maliyeti açık; `bench_extra` 1M subquery/upsert NOT-RUN | Kısmi |
| B+Tree sahipliği | `btree_diff` PASS; Valgrind `btree_diff`/`btree_disk` 0 hata, 0 definitely lost (`build/s9/valgrind4/`) | Doğrulandı |
| Crash recovery | `wal_crash`/`crash_stress`/`backup_restore`/`page_corrupt` PASS; Valgrind 0 hata (`valgrind4`) | Doğrulandı |
| TLS | `tls_client`/`repl_tls`/`fixtures_openssl`/`selftest_openssl`/`crypto_interop*` PASS (Win/Win64) | Doğrulandı |
| TLS replication | `repl_tls`/`repl_v3`/`repl_security` PASS; Valgrind 0 hata (`valgrind4`) | Doğrulandı |
| Çok süreçli yazıcı | `multi_writer`/`lock_*`/`schema_busy_retry`/`wal_open_race` PASS; 1 saat soak concurrency hata=0 | Doğrulandı |
| 64-bit | Win64 FPC 3.2.2 `x86_64-win64` 2M/5M tam benchmark PASS (`B64_2000000_wal1g_r2`, `B64_5000000_wal1g_r2`); 4 platform 112 kapı: Win 3.2.4 111 PASS/1 SKIP, Win 3.2.2 111 PASS/1 SKIP, Win64 111 PASS/1 SKIP, WSL 108 PASS/4 SKIP (0 FAIL) | Doğrulandı |
| Büyük veri | 5k/100k/1M tam PASS; Win64 2M ve 5M tam PASS (profil B, `VDB_BENCH_WAL_MAX_BYTES=1 GiB` açıkça ayarlı); 10M **NOT-RUN**; varsayılan 64 MB WAL tavanı 2M/5M tek büyük UPDATE'te yetmiyor (`B64_*_r1` NOT-RUN kanıtı) | Kısmi (10M yok) |
| Uzun çalışma | 15 dk + 1 saat soak PASS; 6h/24h **NOT-RUN** | Kısmi |
| Bellek güvenliği | WSL Valgrind 11 hedef yeni HEAD'de 0 hata, 0 definitely lost (`valgrind4`) | Doğrulandı (sınırlı hedef) |
| SQL uyumluluğu | `pg_client_matrix` SKIP (gerçek PostgreSQL istemcisi yok); 4 fark sınıflandırıldı | **Eksik (PG yok)** |
| Performans | Win64 2M/5M VDB/SQLite oranları ölçüldü (5M: bulk_insert 8,3x, index_secondary 9,4x, point 12,8x, range_scan 551x, join 38x, order_by 4,0x, delete ~6680x, recovery_open 109x, update 22x); açıklar duruyor | Ölçüldü, açıklar açık |
| Raporlar | Tek HEAD SHA (`87dd77d`), `gate_summary.csv` (112 satır), `notrun_register.csv`, `docs/finalization` md'leri güncel blok + tarihsel bölümler | Doğrulandı |

### 10.5 Karar

**KARAR: KOŞULLU KULLANIMA HAZIR** (değişmedi)

Gerekçe (dürüst):

- **Bu turda kapananlar:** Aggregate JOIN 2M eşleşme tavanı yanlış uygulanıyordu
  (`TryJoinAgg`/`EmitMatch`); düzeltildi (non-aggregate tavanı korunur). Kırmızı
  `build/s9/lim_red_join` 28 PASS/3 FAIL, yeşil `lim_green` 31 PASS/0 FAIL.
  Win64'te 2M ve 5M tam benchmark (42 faz, SQLite ile aynı yük, 13/13 doğruluk
  kontrolü) tamamlandı.
- **Açık kalanlar:** 10M testi yok (64-bit'te henüz koşulmadı; SKILL23 gereği 10M
  testi yapılmadan 10M desteği iddia edilmez), 6h/24h soak yok, gerçek PostgreSQL
  yok, performans açıkları (`range_scan` ~551x, `delete` ~6680x, `recovery_open`
  ~109x, `join` ~38x, `update` 22x) duruyor, 1M subquery/upsert OOM'u açık.
  Ayrıca **varsayılan 64 MB WAL tavanı 2M/5M ölçeğinde tek büyük UPDATE için
  yetersizdir** (kullanıcının `WalMaxBytes` yükseltmesi gerekir; test bunu
  `VDB_BENCH_WAL_MAX_BYTES` ile açıkça ayarladı).
- **"ÜRETİME HAZIR" seçilmedi** çünkü 10M, 6h/24h soak ve gerçek PostgreSQL yok.
- **"ÜRETİME HAZIR DEĞİL" seçilmedi** çünkü 4 platformda 112 kapı 0 FAIL ve
  Win64'te 2M/5M tam benchmark + Valgrind 0 hata doğrulandı.

### 10.6 Kalan işler (koşulsuz onaydan önce)

1. 10M odaklı 64-bit test seti (oluşturma, indeks, nokta, range, COUNT, GROUP BY,
   JOIN, backup/restore, reopen) veya 10M tam benchmark.
2. 6 saat ve 24 saat soak.
3. Gerçek PostgreSQL istemcisi/sunucusu ile `pg_client_matrix` + `sql_differential`.
4. Performans açıkları (`range_scan`/`delete`/`upsert`/`close`/`recovery_open`/`join`)
   ve 1M subquery/upsert OOM'u.
5. Varsayılan WAL tavanının büyük toplu güncellemelerde davranışı (otomatik
   checkpoint/bölme veya belgelenmiş ayar rehberi).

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

## SKILL23 §10 (güncelleme 3) — 10M Odaklı 64-bit Test Seti Sonrası (2026-12-18, HEAD `087fe5e`)

> Önceki iki değerlendirme tarihsel kayıttır; bu bölüm güncel durumu verir.

### 10.7 Karar matrisi güncellemesi (10M odaklı set)

| Alan | Kanıt (HEAD `087fe5e`, 2026-12-18) | Durum |
|---|---|---|
| 64-bit / büyük veri | Win64 2M ve 5M tam 42 fazlı benchmark PASS (`B64_*_wal1g_r2`, 1 GiB WAL açıkça ayarlı); **10M odaklı test seti** `B10M_10000000_r4` 13 PASS/0 FAIL: INSERT 67,7 s, indeksler 30,0/32,3 s, nokta p50 58 µs, range p50 47,5 ms, COUNT 3,35 s, GROUP BY 4,55 s, JOIN 25,4 s, UPDATE 1.000 satır 7,95 s, DELETE 100 satır 12,51 s, yedek/geri yükleme/reopen PASS, tepe RSS 6,47 GB | Doğrulandı (odaklı set) |
| 10M tam benchmark | 42 fazlı SQLite karşılaştırmalı 10M koşusu yapılmadı | **NOT-RUN** |
| Uzun çalışma | 15 dk + 1 saat soak PASS; 6h/24h **NOT-RUN** | Kısmi |
| SQL uyumluluğu | `pg_client_matrix` SKIP (gerçek PostgreSQL yok) | **Eksik (PG yok)** |
| Performans | 10M'de UPDATE 1.000 satır 7,95 s ve DELETE 100 satır 12,51 s; 5M oranları (range_scan 551x, delete ~6680x, recovery_open 109x, join 38x) | Ölçüldü, açıklar açık |
| Raporlar | Tek HEAD `087fe5e`; 112 kapı süiti kaynak `87dd77d`'de 4 platformda 0 FAIL; `gate_summary.csv` 112 satır; `notrun_register.csv` 9 satır | Doğrulandı |

### 10.8 Karar

**KARAR: KOŞULLU KULLANIMA HAZIR** (değişmedi)

- **Bu turda kapanan:** 10M odaklı 64-bit test seti (SKILL23 §5) 13/13 PASS. 10M desteği
  artık odaklı set kapsamında kanıtlıdır; tam 42 fazlı 10M benchmark'ı yoktur.
- **Açık kalanlar:** 10M tam benchmark (NOT-RUN), 6h/24h soak, gerçek PostgreSQL,
  performans açıkları (10M'de küçük UPDATE/DELETE süreleri dahil), 1M subquery/upsert OOM,
  varsayılan 64 MB WAL tavanının büyük toplu güncellemelerde yetersizliği (ayar rehberi).
- "ÜRETİME HAZIR" seçilmedi: 6h/24h soak, gerçek PostgreSQL ve 10M tam benchmark yok.

## Tur A–E — Yazma Performansı Karar Güncellemesi (2026-12-19, HEAD `d8d290cc1b5925bdb14812487e489c8ff37486b1`)

> `VDB_V3_CRITICAL_WRITE_PERFORMANCE_SKILL.md` §7/§9 Tur A–E sonucudur. Önceki
> bölümler tarihseldir.

### 1. Tur E kararı

**`FAIL — WRITE PERFORMANCE STILL BLOCKING`**

Tam `write_gates` A/B koşuları (1 ısınma + 5 tekrar, p50, `PROFILE_MATCH=yes`,
`ERRORS=0`, Windows FPC 3.2.4 i386, SQLite 3.50.4; `build/s9/wg_A_full_d8d/`,
`build/s9/wg_B_full_d8d/`):

| İş yükü | Profil A oranı | Profil B oranı | 3× kapısı |
|---|---:|---:|---|
| bulk_insert 100K | 1,608x | 2,446x | PASS |
| bulk_insert 1M | 2,126x | 2,484x | PASS |
| autocommit_insert 10K | 1,203x | 2,321x | PASS |
| autocommit_insert 100K | 1,156x | 1,974x | PASS |
| point_delete 100K | 0,270x | 2,182x | PASS |
| range_delete_500 | **3,333x** | **8,809x** | **FAIL** |
| range_delete_10k | **10,562x** | **15,221x** | **FAIL** |
| update_10k | **10,113x** | **13,533x** | **FAIL** |

### 2. Kanıt ve dürüst sınırlar

- Güvenlik/regresyon: WSL tam 112-kapı süiti `d8d290c` üzerinde **108 PASS / 4 SKIP /
  0 FAIL** (`build/s9/gates_wsl10.log`, `KOSAN KAPI: 108`, `FULL_SUITE_RC=0`);
  SKIP'ler `pg_client_matrix`, `interop_external`, `fixtures_openssl`,
  `selftest_openssl` (PASS sayılmadı). `repl_v3` 270 PASS / 0 FAIL / 0 NOTRUN
  (`d8d290c` dizin fsync düzeltmesi). Windows 112-kapı süiti sonucu
  `build/s9/gates_full31.log` dosyasındadır (aynı HEAD `d8d290c`).
- H29/H30 optimizasyonları range_delete/update oranını önceki ~50–150x'ten
  ~10–15x'e indirdi; H31 (bitişik undo tamponu) kazanç vermedi ve geri alındı.
- Kalan farkın kökü heap dizininin rastgele hash dağılımıdır (`DirHash` ardışık
  PK'ları L3 dışındaki `FDir` içine saçar); SQLite sıralı B-tree'de aralık aynı
  sayfalarda kalır. 3× eşiğine inmek derin motor değişikliği gerektirir.
- Adalet notu: VDB otomatik checkpoint eşiği 8 MB; SQLite WAL checkpoint zamanlaması
  farklıdır (`wal_bytes` raporlanmıştır); VDB `TPkOrdCache` ön-dolgusu prefill
  sırasında dolar, testte ayrıca `BuildPkIdx` ısıtması yapılmamıştır.
- Bu karar yalnız yazma performansı kabul kapıları içindir; üretim hazırlığı kararı
  ayrıca 6h/24h soak, gerçek PostgreSQL, 10M tam benchmark ve WSL/Win64 performans
  ölçümlerine bağlıdır. "ÜRETİME HAZIR" değildir.
