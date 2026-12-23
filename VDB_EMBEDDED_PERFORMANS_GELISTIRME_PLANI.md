# VDB — Embedded Veritabanı Performans Geliştirme Planı

**Ürün yönü:** VDB, PostgreSQL sunucusu olmaya çalışmayacak. Önceliği SQLite gibi uygulamanın içine gömülen; hızlı açılan, düşük bellek kullanan, yerel disk üzerinde güvenilir transaction/recovery sağlayan ve yüksek performanslı bir veritabanı motoru olmaktır.

**Kapsam dışı (şimdilik):** PostgreSQL wire protocol, psql/libpq/psycopg/JDBC/Npgsql uyumluluğu ve PostgreSQL sunucu davranışları. Mevcut kodu sırf bu nedenle silme; ancak bu alana yeni geliştirme önceliği verme. Yalnızca embedded motorun derlenmesini, güvenliğini veya bakımını doğrudan etkileyen bir sorun varsa ayrıca değerlendir.

**Öncelik sırası:** Ölçüm altyapısı → indeksli DML → bulk INSERT/WAL → SELECT/Range Scan → JOIN/Planner → concurrency/recovery → embedded API ve platform olgunluğu.

---

## 1. Hedef ve değişmez ilkeler

VDB'nin hedefi tek bir mikro benchmark'ta SQLite'ı geçmek değil; aynı donanım, aynı veri, aynı sorgu ve eşdeğer dayanıklılık koşullarında rekabetçi olmaktır.

- Uygulama içine kütüphane olarak gömülebilmeli; ayrı sunucu süreci gerektirmemeli.
- Düşük açılış gecikmesi, düşük idle memory ve kontrollü peak memory sağlamalı.
- Tek süreçte çoklu bağlantı, çoklu okuyucu ve kontrollü yazıcı eşzamanlılığını desteklemeli.
- Transaction, WAL, crash recovery ve veri bütünlüğü hız uğruna zayıflatılmamalı.
- Her optimizasyon profil verisiyle gerekçelendirilmeli.
- Hızlı yolların açık önkoşulları ve güvenli fallback'i olmalı.
- Windows ve Linux birinci sınıf platformlar olmalı; ARM64/macOS sonraki doğrulama hedefleri olmalı.
- Eski testleri gevşeterek başarı elde edilmemeli.

## 2. Mevcut incelemeden başlangıç durumu

Son incelenen kaynak ağacı/commit: [`b6f01fe1d7847c389aa36d32580c5c98c394820d`](https://github.com/Onur2x/vdb/commit/b6f01fe1d7847c389aa36d32580c5c98c394820d). Önceki incelemede erişilebilen kod, CI ve benchmark raporlarına dayanır. Aşağıdaki eski benchmark oranları güncel commit'te yeniden ölçülmüş sonuçlar değildir; ilk görev güncel baseline üretmektir.

### Güçlü ilerlemeler
- Bulk INSERT ve UPDATE tarafında önceki sürümlere göre optimizasyonlar yapılmış.
- 100K indekssiz Range DELETE için önceki raporlarda VDB/SQLite oranı yaklaşık 1,33x seviyesine inmiş.
- WAL, transaction, replication ve büyük veri benchmark altyapısı geliştirilmiş.
- `failed_delete_consistency` testi son incelenen Windows CI koşusunda 56 PASS / 0 FAIL görünüyordu.

### Öncelikli açıklar
- Önceki ölçümlerde indeksli Range DELETE, SQLite'tan yaklaşık 19,8x–67,8x yavaş görünüyordu. İlk büyük performans hedefi bu olmalı.
- 1M bulk INSERT ölçümlerinde VDB/SQLite yaklaşık 1,82x–1,93x aralığındaydı; checkpoint süresi de kayda değer maliyet oluşturuyordu.
- Eski geniş karşılaştırmada JOIN ve PK Range Scan zayıf görünüyordu; güncel commit'te aynı koşullarla tekrar ölçülmeli.
- Son CI incelemesinde Ubuntu kapıları başarısızdı. Windows'ta geçen test Linux'ta geçmiş sayılmaz.
- Benchmark sonuçları farklı commit, mimari ve durability profillerinden gelebiliyor; tek ve tutarlı bir ölçüm matrisi gerekiyor.

---

## 3. P0 — Tekrarlanabilir benchmark ve profil altyapısı

**Amaç:** Optimizasyon kararlarını tahmine değil, güncel ve karşılaştırılabilir ölçüme dayandırmak.

### Yapılacaklar
- [ ] Her sonuçta commit SHA, FPC/derleyici sürümü, Release bayrakları, OS, CPU modeli, mimari ve depolama türünü kaydet.
- [ ] VDB ve SQLite'ı aynı makinede, aynı veri üreticisi ve deterministik seed ile ölç.
- [ ] Her senaryoda 5 ısınma + en az 20 ölçüm; median, p95 ve dağılım raporla.
- [ ] Cold-cache ve warm-cache sonuçlarını ayır; cache temizleme yöntemini belgele.
- [ ] Veri üretimi, bağlantı açma, dosya temizliği ve doğrulama sürelerinin benchmark'a dahil olup olmadığını belirt.
- [ ] Her test sonrası row count, checksum ve indeks doğrulaması yap.
- [ ] Release x86_64'ü birincil kıyas olarak kullan; i386 ve Debug sonuçlarını ayrı tut.
- [ ] SQLite sürümünü ve compile options, journal mode, synchronous, cache_size, page_size, mmap ayarlarını kaydet.
- [ ] VDB durability profili ile SQLite ayarlarını eşleştir. Eşdeğer değilse sonuçları aynı tabloda tek oran gibi sunma.
- [ ] Benchmark JSON/CSV ve makine bilgilerini CI artifact olarak sakla.

### Zorunlu benchmark matrisi

| İşlem | Boyutlar | Senaryolar |
|---|---|---|
| Open/Close | boş, 100K, 1M, 10M | açılış, schema yükleme, kapanış |
| INSERT | 1, 100, 10K, 100K, 1M, 5M, 10M | autocommit, transaction, prepared, bulk |
| SELECT | 10K–10M | PK lookup, range scan, full scan, projection |
| UPDATE | 1–100K | PK, indexed predicate, non-indexed predicate |
| DELETE | 1–1M | PK, indexed range, non-indexed range |
| JOIN | 10K–1M+ | equality, multi-key, selective, skewed |
| Aggregate/Sort | 100K–10M | COUNT/SUM/GROUP BY/ORDER BY |
| Concurrency | 1–16 reader, 1–4 writer | throughput, latency, lock wait |
| Recovery | küçük/büyük WAL | crash recovery, checkpoint, reopen |
| Memory | farklı cache/page boyutları | idle RSS, peak RSS, allocation |

### Kabul kriterleri
- Sonuçlar aynı commit SHA'ya bağlı ve tekrar üretilebilir olmalı.
- Veri doğrulaması başarısız olan benchmark geçerli sayılmamalı.
- CI, referans sürüme göre %10 üzeri regresyonu raporlamalı; eşik ölçüm gürültüsüne göre kalibre edilmeli.
- En iyi tek koşu değil, median ve dağılım esas alınmalı.

---

## 4. P1 — İndeks motoru ve toplu UPDATE/DELETE

**Amaç:** Mevcut bulgulara göre en büyük açık olan indeksli DML maliyetini azaltmak.

### İncelenecek kod alanları
- `VDbTable.pas`: `IdxDelRowsBatch`, `IdxDelRowLocked`, `FastDeletePkRange` ve indeks bakım yolları.
- `VDbPageHeap.pas`: heap/page seviyesinde toplu kayıt bulma, silme ve güncelleme.
- `VDbPageEngine.pas`: sayfa erişimi, cache ve dirty-page yönetimi.
- B+Tree/index modülleri: arama, split/merge, cursor ve bulk mutation.
- WAL/transaction modülleri: toplu değişikliklerin atomik ve kurtarılabilir uygulanması.

Dosya ve fonksiyon isimlerini güncel kaynakta doğrula; isim benzerliğine bakarak mimari varsayma.

### Yapılacaklar
- [ ] Indexed Range DELETE için profiler ile CPU, allocation, B+Tree lookup, page read/write ve WAL maliyetlerini ayır.
- [ ] `IdxDelRowsBatch` gerçekten toplu mu, yoksa satır başına tekrar indeks araması mı yapıyor, kanıtla.
- [ ] Silinecek anahtarları sırala; aynı indeks sayfasına ait değişiklikleri grupla.
- [ ] B+Tree için bulk delete/update API tasarla; aynı sayfayı tekrar tekrar yükleme ve dirty etme.
- [ ] WAL sırası, transaction atomicity ve recovery garantilerini koru.
- [ ] PK aralığı doğrudan biliniyorsa mümkün olan en kısa range yolunu kullan.
- [ ] Secondary index, composite/unique index, FK, CHECK ve trigger semantiğini koru.
- [ ] UPDATE'de eski/yeni indeks anahtarlarını batch halinde işle; anahtar değişmediyse gereksiz işi atla.
- [ ] Büyük işlemlerde sınırsız row-id listesi tutma; bounded batch ve memory budget kullan.
- [ ] Hızlı yolun önkoşulları sağlanmıyorsa güvenli genel yola dön.

### Testler
- [ ] 500 / 10K / 100K / 1M indeksli DELETE.
- [ ] Tek indeks, çoklu secondary index, composite index.
- [ ] Unique, FK, CHECK ve trigger bulunan tablolar.
- [ ] Commit, rollback, process crash ve reopen.
- [ ] Aynı satırı eşzamanlı güncelleyen/silen işlemler.
- [ ] Silme sonrası full verifier, index rebuild ve checksum.
- [ ] Deterministik randomized differential test.

### Performans hedefi
- İlk hedef: indexed Range DELETE oranını eski raporlardaki 19,8x–67,8x aralığından **5x altına** indirmek.
- İkinci hedef: **2x altı**.
- Uzun vadede aynı durability profilinde SQLite'a yaklaşmak.
- Sonuçları veri boyutu, indeks sayısı ve predicate selectivity bazında ayrı raporla.

---

## 5. P1 — Bulk INSERT ve WAL/checkpoint

**Amaç:** Milyonlarca satırda satır başına maliyeti ve checkpoint kaynaklı gecikmeyi azaltmak.

### Yapılacaklar
- [ ] INSERT hot path için CPU/allocation profili çıkar.
- [ ] Prepared statement yeniden kullanımını doğrula; her satırda parse/plan yapma.
- [ ] Multi-VALUES ve bulk API'yi düşük allocation'lı ortak insert pipeline'a bağla.
- [ ] Heap sayfasında boş alanı batch ayır; her satırda yeniden page search yapma.
- [ ] PK ve secondary index değişikliklerini batch uygula.
- [ ] WAL frame/buffer rezervasyonunu kontrollü önceden yap.
- [ ] Group commit'i ölç; fsync sayısını azaltırken commit dayanıklılığını koru.
- [ ] Checkpoint'i parçalara ayır; foreground latency etkisini azalt.
- [ ] Checkpoint sırasında reader/writer ilerlemesini ve WAL büyüme sınırlarını doğrula.
- [ ] Disk dolması, kısa yazma, flush hatası ve checkpoint crash senaryoları ekle.
- [ ] Bulk load/COPY benzeri yol varsa gerçekten page/index batch pipeline kullansın; satır satır INSERT sarmalayıcısı olmasın.

### Testler
- [ ] 10K / 100K / 1M / 5M / 10M satır.
- [ ] PK-only, 1 secondary index, 5 secondary index.
- [ ] Tek transaction, batch transaction, autocommit, prepared.
- [ ] Checkpoint öncesi/sırası/sonrası p50 ve p95.
- [ ] Crash injection, reopen, checksum, unique/FK doğrulaması.

### Performans hedefi
- 1M bulk INSERT için ilk hedef: eşdeğer durability profilinde SQLite süresinin **1,5 katını aşmamak**.
- Sonraki hedef: **1,2 katın altı**.
- Checkpoint p95 ayrıca ölçülmeli; toplam süre iyileşirken tekil gecikme kötüleşmemeli.
- Indexed-table INSERT ayrı benchmark kapısı olmalı.

---

## 6. P1 — SELECT, PK Range Scan ve streaming

**Amaç:** Büyük okumalarda gereksiz arama, decode, kopyalama ve disk erişimini azaltmak.

### Yapılacaklar
- [ ] PK lookup, PK range scan ve full scan'i ayrı profille.
- [ ] B+Tree cursor ile ardışık leaf sayfalarını kökten tekrar aramadan dolaş.
- [ ] Range scan'de page batch decode ve ölçüme dayalı prefetch kullan.
- [ ] Projection pushdown: istenmeyen kolonları decode etme.
- [ ] Gereksiz row/string/blob kopyalarını azalt; ownership/lifetime güvenliğini kanıtla.
- [ ] Heap/index cache hit/miss, page read, pin ve eviction metrikleri ekle.
- [ ] Warm-cache ve cold-cache'i ayrı optimize et.
- [ ] LIMIT/cursor sonuçlarında tüm kayıtları peşinen belleğe alma.
- [ ] Büyük sonuçlar için streaming iterator/cursor API sun.
- [ ] Covering index varsa heap erişimini atla.
- [ ] Query başına memory budget ve cancellation desteği ekle.

### Kabul kriterleri
- 1M ve 10M PK Range Scan için güncel SQLite karşılaştırması bulunmalı.
- Projection sorgusu seçilmeyen kolonları decode etmemeli.
- Streaming peak memory, tüm sonucu materialize eden yaklaşımdan belirgin düşük olmalı.
- Cache budget aşılmamalı.

---

## 7. P1 — JOIN ve Query Planner

**Amaç:** Küçük işlerde düşük overhead; büyük işlerde doğru join algoritması ve plan seçimi.

### Yapılacaklar
- [ ] Mevcut JOIN implementasyonunu kod üzerinden sınıflandır ve maliyetini ölç.
- [ ] Nested loop, index nested-loop ve hash join'i aynı veriyle kıyasla.
- [ ] Hash join'de küçük/build tarafını seç; bellek bütçesi ve skew yönetimini ekle.
- [ ] Büyük hash tablolarında bellek aşımına karşı partition/spill stratejisi belirle.
- [ ] Join order için row count ve kolon istatistiklerini kullan.
- [ ] ANALYZE/istatistik toplama altyapısını oluştur veya mevcut olanı doğrula.
- [ ] `EXPLAIN ANALYZE` ile tahminî/gerçek satır sayısı ve süreyi göster.
- [ ] Predicate/projection pushdown ve gereksiz materialization'ı azalt.
- [ ] Schema/statistics değişince plan cache invalidation uygula.

### Testler ve kabul
- [ ] 10K, 100K, 1M+ satırlı join.
- [ ] Equality, multi-key, selective predicate, NULL ve skewed data.
- [ ] Join sonucu SQLite ile karşılaştırılmalı.
- [ ] Planner kararı ve bellek tüketimi gözlemlenebilir olmalı.

---

## 8. P1 — Embedded concurrency ve bağlantı maliyeti

**Amaç:** Sunucuya dönüşmeden tek süreçte güvenli ve verimli çoklu bağlantı/thread kullanımı.

- [ ] Open/close ve schema load maliyetini ölç.
- [ ] Prepared statement yaşam döngüsü ve cache davranışını netleştir.
- [ ] WAL snapshot ve multi-reader davranışını doğrula.
- [ ] Single-writer/multiple-reader lock wait süresini ölç.
- [ ] Global lock ve kritik bölge kapsamlarını profiler ile küçült.
- [ ] Deadlock önleme, lock ordering, timeout ve busy retry politikası tanımla.
- [ ] Connection'ın thread-safety sözleşmesini açıkça belirt ve uygula.
- [ ] Reader/writer starvation testleri ekle.

**Test matrisi:** 1R/1W, 8R/1W, 16R/1W, 4R/4W, uzun read transaction + yoğun write, writer crash, busy timeout/cancellation.

---

## 9. P1 — Veri bütünlüğü, WAL ve crash recovery

Performans değişiklikleri aşağıdaki garantileri zayıflatamaz.

- [ ] Her write path'in WAL sırasını ve commit durability sınırını belgele.
- [ ] Torn page, short write, disk full, flush error ve process crash testleri ekle.
- [ ] Recovery idempotence ve yarıda kalan checkpoint recovery'sini doğrula.
- [ ] Heap/index/WAL consistency verifier ve güvenli rebuild yolu sağla.
- [ ] Windows/Linux atomic replace, fsync/FlushFileBuffers ve directory sync davranışlarını doğrula.
- [ ] Backup/restore ve dosya kopyalama tutarlılık garantisini tanımla.
- [ ] Format version ve migration testleri ekle.
- [ ] I/O hataları sessiz veri kaybı yerine açık hata olarak dönmeli.

**Kabul:** Crash injection sonrası row count, checksum ve index verifier geçmeli; Windows ve Linux sonuçları ayrı raporlanmalı.

---

## 10. P2 — Cache, bellek ve depolama düzeni

- [ ] Bounded page cache ve açık memory budget.
- [ ] LRU/clock eviction politikalarını gerçek workload'da karşılaştır.
- [ ] Dirty-page flush ve checkpoint etkileşimini ölç.
- [ ] Küçük allocation'ları yalnızca profiler kanıtıyla azalt; arena/slab'ı ölçmeden ekleme.
- [ ] String/blob/row decode kopyalarını azalt.
- [ ] 4K/8K/16K page size ve B+Tree fanout değerlerini ölç.
- [ ] Page split/merge, fill factor ve fragmentation metrikleri ekle.
- [ ] VACUUM/compaction gereksinimi ve online/offline davranışını tanımla.
- [ ] Büyük BLOB için overflow page ve streaming testleri ekle.
- [ ] Uzun süreli workload'da RSS ve heap büyümesini izle.

---

## 11. P2 — Embedded API ve geliştirici deneyimi

- [ ] Open/close, execute, prepare/bind/step/finalize API'sini sadeleştir ve belgele.
- [ ] Begin/commit/rollback/savepoint yaşam döngüsünü netleştir.
- [ ] Stabil hata kodları ve hata mesajları.
- [ ] Read-only, in-memory ve file-backed açılış modları.
- [ ] Busy timeout, cache budget, durability ve checkpoint ayarları için açık API.
- [ ] Güvenli shutdown/flush/close.
- [ ] Gerekliyse C ABI/FFI, ABI versioning ve ownership kuralları.
- [ ] Minimal örnek uygulamalar ve entegrasyon testleri.
- [ ] DB dosya formatı sürümü ve migration politikası.

---

## 12. P2 — Platform ve CI

- [ ] Linux ve Windows x86_64 Release build + correctness testleri zorunlu.
- [ ] Debug build correctness testleri.
- [ ] Desteklenen FPC sürümlerini sabitle ve matrise al.
- [ ] ARM64 doğrulaması ekle; macOS hedefleniyorsa ayrı CI işi.
- [ ] Platforma özgü lock/file API'lerini doğru koşullu derle.
- [ ] Test bağımlılıklarını otomatik kur; eksik bağımlılığı PASS sayma.
- [ ] Her SKIP için gerekçe ve çalıştırma koşulunu raporla.
- [ ] Flaky testleri ayrı takip et; retry ile hatayı gizleme.
- [ ] CI artifact: compiler log, test log, benchmark JSON/CSV ve profiler çıktısı.

PostgreSQL wire compatibility bu öncelik listesine dahil değildir.

---

## 13. Hedef performans kapıları

Bunlar **hedeflerdir, mevcut sonuç iddiası değildir**. Sprint 0'da güncel baseline alındıktan sonra kesinleştir.

| Alan | İlk hedef | Uzun vadeli hedef |
|---|---:|---:|
| 1M bulk INSERT | SQLite süresinin ≤1,5x'i | ≤1,2x |
| 100K indexed DELETE | ≤5x | ≤2x |
| 100K indexed UPDATE | ≤2x | ≤1,5x |
| PK point lookup | SQLite'a yakın | eşit veya daha hızlı |
| PK range scan | ≤2x | eşit veya daha hızlı |
| JOIN | ≤2x | eşit veya daha hızlı |
| GROUP BY / ORDER BY | ≤1,5x | eşit veya daha hızlı |
| Open empty DB | baseline'dan gerileme yok | düşük ms hedefi |
| Idle/peak memory | belgeli ve bounded | workload'a göre kontrollü |

İki ayrı kıyas tablosu üret:
1. **Eşdeğer dayanıklılık:** Benzer commit durability ve crash garantileri.
2. **Maksimum performans:** Her motorun gevşek/özel ayarları; üretim dayanıklılığıyla karıştırılmaz.

---

## 14. Uygulama fazları ve teslimatlar

### Sprint 0 — Baseline ve CI
- Güncel x86_64 Release benchmark raporu.
- SQLite/VDB durability eşleştirme tablosu.
- Linux/Windows CI hata listesi.
- En pahalı 10 fonksiyon için profiler çıktısı.
- Tek komutla benchmark runner.
**Çıkış:** Ölçümler tekrarlanabilir ve commit'e bağlı.

### Sprint 1 — İndeksli DML
- Indexed DELETE/UPDATE profiler raporu.
- Bulk index mutation tasarımı ve uygulaması.
- Rollback/crash/index verifier testleri.
- 500/10K/100K/1M benchmark.
**Çıkış:** Hız artarken correctness ve recovery eksiksiz.

### Sprint 2 — Bulk INSERT ve checkpoint
- Bulk insert pipeline.
- Prepared/batch testleri.
- WAL/checkpoint latency raporu.
- 1M/5M/10M sonuçları.
**Çıkış:** İlk INSERT hedefi ve checkpoint p95 hedefi karşılanır.

### Sprint 3 — Range Scan, cache ve streaming
- Page cursor/prefetch, projection pushdown.
- Streaming result API.
- Peak memory ve page cache raporu.
**Çıkış:** Büyük scan süresi ve bellek kullanımı ölçülebilir biçimde iyileşir.

### Sprint 4 — JOIN ve planner
- Join algoritma matrisi.
- İstatistik ve maliyet modeli.
- EXPLAIN ANALYZE ve skewed-data testleri.
**Çıkış:** Plan seçimi gözlemlenebilir ve benchmark ile doğrulanır.

### Sprint 5 — Embedded olgunluk
- API lifecycle/hata modeli.
- Crash/recovery/backup/restore matrisi.
- Uzun süreli concurrency ve memory testleri.
- Format migration politikası.
**Çıkış:** Uzun süreli embedded workload güvenilir çalışır.

---

## 15. AI kodlama ajanına çalışma talimatı

1. Önce gerçek kaynak kodu oku; README veya eski raporu kodun yerine kanıt sayma.
2. İşe başlarken branch, HEAD SHA, çalışma ağacı ve son CI durumunu kaydet.
3. Her bulguya dosya, fonksiyon, satır veya commit bağlantısı ekle.
4. Değişiklikten önce çağrı zinciri, lock sahipliği, transaction sınırı ve hata yollarını incele.
5. PostgreSQL wire protocol ve uzak istemci uyumluluğunu bu plan kapsamında geliştirme.
6. Önce baseline, sonra en küçük kod değişikliği, sonra correctness testleri ve benchmark.
7. Benchmark gürültüsü içindeki farkı iyileşme diye sunma; tekrar sayısını artır.
8. Test başarısızsa testleri gevşetme; ürün hatası/test varsayımı/platform sorunu ayrımını kanıtla.
9. Fsync, WAL, constraint, verifier veya recovery kapatarak hız kazanma.
10. Hızlı yolun önkoşullarını açıkça kontrol et ve güvenli fallback sağla.
11. Büyük işlemlerde bounded batch ve memory budget kullan.
12. Her optimizasyonda değişen dosyaları, algoritmayı, testleri, Windows/Linux sonuçlarını, p50/p95'i, CPU/allocation/I/O/RSS etkisini ve sınırlamaları raporla.
13. İlgisiz refactor'ları performans değişikliğine karıştırma.
14. WAL/DB formatı değişiyorsa migration ve geriye uyumluluk planı olmadan birleştirme.
15. Her sprint sonunda güncel benchmark raporunu ve tamamlanan maddeleri commit et.

---

## 16. Release kabul kriterleri

- [ ] Linux ve Windows Release correctness testleri geçiyor.
- [ ] Crash injection, recovery ve index verifier testleri geçiyor.
- [ ] Bulk INSERT, indexed UPDATE/DELETE, PK range scan, JOIN ve GROUP BY için güncel SQLite karşılaştırması var.
- [ ] Benchmarklar aynı commit ve makine koşullarında tekrar üretilebiliyor.
- [ ] Büyük veri testlerinde memory budget korunuyor.
- [ ] Multi-reader/writer testleri uzun süreli çalışıyor.
- [ ] Performans kazanımı durability zayıflatılarak elde edilmemiş.
- [ ] Önemli performans regresyonları CI'da yakalanıyor.
- [ ] Embedded API, backup/restore ve dosya formatı davranışları belgeli.

**Nihai yön:** VDB'nin önceliği PostgreSQL gibi davranmak değil; uygulamanın içine gömülen, az kaynak tüketen, hızlı açılan, hızlı okuyan/yazan ve süreç çökmesi ya da elektrik kesintisi sonrasında verisini koruyan güçlü bir embedded veritabanı olmaktır. İlk yatırım indeks motoru, bulk write, range scan ve JOIN performansına yapılmalıdır.
