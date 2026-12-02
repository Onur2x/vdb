# VDB — Kod Tabanlı Teknik İnceleme ve AI Geliştirme Skill'i

**İncelenen depo:** https://github.com/Onur2x/vdb  
**İncelenen dal:** `main`  
**İnceleme anındaki HEAD:** `4303490cebaba922b879ec9177507bdf6e931fed`  
**Son commit:** 2 Aralık 2026 — `SKILL11A: basarisiz commit temizligi dosya kilidinden ayrildi ve eszamanli yazma testleri`  
**Kapsam:** Pascal kaynak kodu, test kodu, CI yapılandırması, son commit/diff ve çalışma geçmişi. Markdown belgeleri bulgu üretmek için esas alınmamıştır.

> Bu dosya, kod üzerinde çalışacak AI ajanına verilecek teknik inceleme ve geliştirme talimatıdır. Amaç VDB'yi yalnızca çok özellikli göstermek değil; veri bütünlüğü, hata sonrası davranış, güvenlik, uyumluluk, performans ve işletilebilirlik açısından ölçülebilir biçimde olgunlaştırmaktır.

---

## 1. AI ajanı için bağlayıcı çalışma kuralları

1. **Önce kodu anla, sonra değiştir.** README, yol haritası, rapor veya başka bir MD dosyasındaki iddiayı doğrulanmış gerçek kabul etme. Gerçek davranışı `.pas`, `.lpr`, `.sh`, CI dosyaları ve testler üzerinden doğrula.
2. Her bulguyu şu biçimde yaz:
   - Dosya ve satır aralığı
   - Etkilenen fonksiyon/prosedür
   - Yeniden üretilebilir senaryo
   - Gerçek etki ve hata sınıfı
   - Önerilen düzeltme
   - Düzeltmeyi kanıtlayan test
3. **Varsayım ile kanıtı ayır.** Koddan kesin ispatlanamayan hususu “incelenmeli / doğrulanmalı” diye işaretle. Tahmini kusuru kesin hata diye sunma.
4. Bir hatayı yalnızca hata mesajını bastırarak, exception yutarak, retry sayısını artırarak veya testi gevşeterek çözme.
5. Her düzeltme için önce kusuru yakalayan regresyon testi yaz. Test, eski kodda başarısız olmalı; yeni kodda geçmelidir (mümkünse negatif kontrol).
6. WAL, checkpoint, transaction, freelist, encryption, replication ve recovery gibi kritik kodlarda geniş çaplı refactor yapmadan önce mevcut invariant'ları çıkar ve testlerle sabitle.
7. Her değişiklikten sonra ilgili kapıları, tam test paketini ve uygun soak/crash testlerini çalıştır. **SKIP, NOT-RUN ve PASS birbirine karıştırılmayacak.**
8. Çalıştırılmamış testi geçmiş gibi raporlama. Ortam nedeniyle atlanan her test için sebep, platform ve etkilenen risk açıkça yazılmalı.
9. Testte `Sleep` ile zamanlama şansı üretme. Yarış durumları için bariyer, event, fault injection ve deterministik senkronizasyon kullan.
10. Kaynak kodu değiştirmeden önce ve sonra davranış farkını, etkilenen dosyaları ve commit'i kaydet. Bir düzeltme başka bir invariant'ı bozuyorsa değişikliği geri alıp kök nedeni yeniden ele al.
11. Veritabanı motoru için “production-ready”, “ACID tamam”, “PostgreSQL uyumlu” veya “güvenli” gibi genel iddiaları ancak açık kapsam, test ve kanıt varsa kullan.
12. Gizli anahtar, parola, test credential'ı veya gerçek kullanıcı verisini loglama. Hata tanısı için güvenli ve maskelenmiş bilgiler kullan.

## 2. Depo ve mimari hakkında koddan doğrulanan tablo

VDB, Free Pascal ile yazılmış ilişkisel veritabanı motorudur. Kod ağacında SQL parser/executor, tablo/indeks katmanı, sayfa tabanlı depolama, WAL, transaction/write-set yönetimi, ağ sunucuları, PostgreSQL wire katmanı, kriptografi, replikasyon, backup/restore ve test araçları bulunuyor.

Önemli kaynak birimleri:

| Alan | Ana kod |
|---|---|
| SQL parser / AST / executor | `VDbParser.pas`, `VDbAst.pas`, `VDbExecutor.pas`, `VDbSql.pas` |
| Tablo ve backend | `VDbTable.pas`, `VDbBackendApi.pas`, `VDbBackendV3.pas`, `VDbBackendV2.pas` |
| Sayfa motoru / heap / WAL | `VDbPageEngine.pas`, `VDbPageStore.pas`, `VDbPageHeap.pas`, `VDbPageWal.pas` |
| İndeksler | `VDbBTree.pas`, `VDbBTreeDisk.pas`, `VDbDiskIdx.pas`, `VDbIdxFile.pas` |
| Ağ / TCP SQL | `VDbNet.pas`, `VDbSqlServer.pas`, `VDbClientNet.pas` |
| PostgreSQL wire | `VDbPgWire.pas` |
| Kriptografi / TLS | `VDbCrypt.pas`, `VDbCrypto*.pas`, `VDbKdf.pas`, `VDbTls.pas` |
| Replikasyon | `VDbReplication.pas`, `VDbReplV3.pas`, `VDbCdc.pas` |
| Test kapıları | `tests/run_gates.sh`, `tests/*` |

Mimari kapsam geniş; fakat bazı temel birimler çok büyük. Örneğin `VDbExecutor.pas` yaklaşık 931 KB, `VDbTable.pas` yaklaşık 560 KB, `VDbBackendV3.pas` yaklaşık 244 KB, `VDbPageStore.pas` yaklaşık 218 KB. Bu tek başına kusur değildir; ancak değişikliklerin yan etki riskini ve kod inceleme maliyetini yükseltir. Modülerleştirme yapılacaksa davranış değişikliğiyle aynı commit'e sıkıştırılmamalı.

### Güçlü görünen ve test altyapısı bulunan alanlar

- Sayfa imajlı WAL, commit kaydı, fsync, checkpoint ve crash-recovery akışları.
- Başarısız commit/abort temizliği ve write-set yaşam döngüsü.
- Çoklu oturum, yazar rezervasyonu, kilit/busy ayrımı.
- AES-GCM tabanlı şifreleme ve kriptografik rastgelelik için ayrı test birimleri.
- SQL özellikleri, network limitleri, PostgreSQL wire testleri, yedek/geri yükleme, disk dolması, bozuk sayfa ve soak testleri.
- CI yapılandırmasında Ubuntu ve Windows işleri; canlı PostgreSQL diferansiyel testi ayrı iş olarak tanımlanmış.

Bu güçlü noktalar, motorun tüm üretim koşullarında doğrulandığı anlamına gelmez. Aşağıdaki açıklar ayrıca ele alınmalıdır.

---

## 3. Öncelikli bulgular

### P1 — Replikasyon TCP protokolü kimlik doğrulama ve şifreli taşıma olmadan dinliyor

**Kanıt:**
- `VDbReplication.pas`, `TVdbWalSenderThread.Execute`: `VdbTcpListen(FPort)` kullanılıyor.
- `VDbNet.pas`: bu overload tüm arayüzlere, yani `0.0.0.0` adresine bind eder.
- `TVdbWalSenderThread.ServeClient`: istemciden `VDBR` magic, protokol sürümü ve slot adı alıyor; başarılı slot adı eşleşmesinden sonra akışı başlatıyor.
- Bu el sıkışma akışında parola, client certificate, TLS kurulumu veya kriptografik kimlik doğrulama görünmüyor. Segment bütünlüğü CRC32 ile kontrol ediliyor; CRC32 kimlik doğrulama veya kötü niyetli değiştirmeye karşı MAC değildir.

**Etki:** Replikasyon portuna erişebilen ağ istemcisi, slot adını biliyorsa WAL segmentlerini alabilir. Ağ üzerindeki trafik gizli değildir ve aktif saldırgana karşı doğrulanmış değildir. Veritabanı değişiklik kayıtları hassas veri içerebilir. Bu nedenle ağ erişimi olan bir ortamda replikasyon protokolü güvenli kabul edilmemeli.

**İstenen çalışma:**
1. Replikasyon için TLS 1.2+ (tercihen TLS 1.3) desteği ekle veya güvenilir TLS katmanı zorunluluğunu teknik olarak uygula.
2. İstemci kimlik doğrulaması ekle: en azından güçlü secret tabanlı challenge-response; mümkünse mTLS. Parola/secret düz metin gönderilmemeli.
3. Slot bazlı yetkilendirme uygula: kim hangi slotu okuyabilir, hangi standby hangi primary'ye bağlanabilir?
4. Kimlik doğrulama başarısızlıklarında rate limit, gecikme/lockout ve güvenli audit kaydı uygula.
5. Varsayılan bind adresini loopback yap veya açıkça verilmiş bind host olmadan remote listener başlatma. Remote açılış için güvenli taşıma ve kimlik doğrulama zorunlu olsun.
6. TLS/kimlik doğrulama olmadan bağlantı kurmayı testte reddet. Güvenli mod varsayılan olmalı; “insecure” seçenekleri açıkça tehlikeli ve test dışı konfigürasyon olmalı.

**Kabul kriteri:** Yetkisiz istemci slot adı bilse bile hiçbir WAL verisi alamamalı; ağ trafiği şifreli ve karşılıklı doğrulanmış olmalı; güvenlik testleri pozitif ve negatif senaryoları içermeli.

### P1 — Replikasyon alıcısında tek mesaj için 1 GiB bellek tahsisi sınırı var

**Kanıt:** `VDbReplication.pas`, `TVdbWalReceiverThread.Execute` içinde `dataLen > $40000000` kontrolü var; sınırın altındaki verinin tamamı `SetLength(data, Integer(dataLen))` ile belleğe alınıyor. Gönderici tarafında da segmentin tamamı `SetLength(data, fs.Size)` ile belleğe yükleniyor.

**Etki:** Replikasyon portuna erişebilen istemci, büyük uzunluk alanı göndererek alıcıda çok büyük bellek tahsisi ve servis kesintisi oluşturabilir. Gönderici de olağan dışı büyüklükte arşiv segmentinde RAM baskısı yaşayabilir. Bu risk, protokolün kimlik doğrulamasız olmasıyla birleşince daha önemlidir.

**İstenen çalışma:**
- Segment boyutu için gerçek kullanım ve format sınırlarına dayalı, yapılandırılabilir ama düşük bir üst limit belirle.
- Mümkünse segmenti sabit boyutlu chunk'larla akıt; tüm dosyayı RAM'e alma.
- Uzunluk, dosya boyutu, integer dönüşümü ve toplam aktarım bütçesini taşma kontrolleriyle doğrula.
- Aynı anda kabul edilen istemci sayısı, toplam RAM bütçesi, bağlantı başına timeout ve idle timeout tanımla.
- Çok büyük, sıfır, negatif/taşan ve protokol dışı uzunluklar için fuzz/regresyon testleri ekle.

**Kabul kriteri:** Kötü niyetli veya bozuk uzunluk alanı süreç belleğini sınırsız büyütememeli; normal büyük segmentler sınırlı bellekle aktarılabilmeli.

### P2 — Replikasyon slot dosyası güncellemesi atomik dayanıklılık açısından incelenmeli

**Kanıt:** `VDbReplication.pas` içindeki `SlotFileUpdate`, mevcut `.replslots` dosyasını `TStringList.LoadFromFile` ile okuyup `SaveToFile` ile doğrudan üzerine yazıyor. Bu akışta geçici dosyaya yazma + fsync + atomik rename protokolü görünmüyor; eşzamanlı yazarlara yönelik dosya kilidi de bu fonksiyonun içinde görünmüyor.

**Etki:** Süreç/işletim sistemi çökmesi veya aynı slot dosyasına eşzamanlı güncelleme sırasında slot kaydı kesilebilir, kaybolabilir veya eski değerle üzerine yazılabilir. Sonuç yeniden gönderim, gereksiz WAL saklama veya replikasyon ilerleme bilgisinin bozulması olabilir.

**İstenen çalışma:**
- Slot dosyası formatını sürümlendir; checksum ve bozuk kayıt kurtarma davranışı tanımla.
- Temp dosya → flush/fsync → atomik rename → dizin fsync sırasını uygula.
- Dosya düzeyinde kilitleme veya tek yazıcı sahibi modeli kur.
- Slot state geçişlerini monotonik doğrula; `RestartLSN`/`ConfirmedLSN` geriye veya doğrulanmamış ileriye gitmemeli.
- Çökme enjeksiyonuyla her yazma aşamasında test et.

### P2 — PostgreSQL wire uyumluluğu tam PostgreSQL uyumluluğu olarak sunulmamalı

**Kanıt:** Kod/commit geçmişinde şu sınırlamalar açıkça belirtilmiş:
- Extended protocol tarafında yalnız SELECT kabul ediliyor; parametreli INSERT/UPDATE/DELETE destek kapsamı dışında.
- `Describe Statement` için PostgreSQL'in beklediği tam RowDescription davranışı tamamlanmamış.
- COPY davranışı PostgreSQL'in varsayılan text/tab biçimi yerine CSV odaklı.
- ORDER BY sonucunda NULL maskesinin kaybolduğu bir sınırlama belirtilmiş.
- CI'daki gerçek istemci matrisi ortamda istemci bulunmadığında SKIP olabiliyor; SKIP uyumluluk kanıtı değildir.

**Etki:** psql veya özel wire testlerinin geçmesi; JDBC, Npgsql, psycopg, libpq ve gerçek uygulama sürücülerinin tüm özelliklerde uyumlu olduğu anlamına gelmez.

**İstenen çalışma:**
1. Desteklenen PostgreSQL wire protokol özelliklerini bir uyumluluk matrisi halinde çıkar.
2. Her özellik için `supported`, `partial`, `unsupported`, `not-tested` ayrımı yap.
3. Extended protocol: Parse/Bind/Describe/Execute/Sync/Flush, parametre türleri, NULL, format code, portal yaşam döngüsü ve hata sonrası Sync davranışını tamamla.
4. SELECT dışı parametreli prepared statement desteğini planla; desteklenmiyorsa sürücüye doğru SQLSTATE ile açık hata ver.
5. Describe Statement/Portal, boş sonuç, NULL sıralama ve COPY text/CSV davranışını PostgreSQL referans sunucusuyla diferansiyel test et.
6. CI'da psql/libpq/psycopg gibi gerçek istemcileri kurup çalıştır; ortamda yoksa SKIP'i ayrı göster ve uyumluluk kapısını yeşil PASS gibi raporlama.

**Kabul kriteri:** “PostgreSQL uyumlu” ifadesi yalnızca test edilmiş özellik kapsamı için kullanılmalı; gerçek istemci matrisi tekrar edilebilir olmalı.

### P2 — Rollback performansında geçmişte çok büyük fark raporlanmış; güncel kodda tekrar ölçülmeli

**Kanıt:** 24 Kasım 2026 tarihli `ea535ce` commit mesajında, aynı dayanıklılık profiliyle yapılan VDB/SQLite karşılaştırmasında `tx_rollback` için VDB'nin rollback başına yaklaşık 3,99 saniye, SQLite'ın yaklaşık 10,92 mikrosaniye olduğu; yaklaşık 365.439 kat fark bulunduğu belirtilmiş. Bu tarihsel ölçümdür; güncel HEAD için yeniden ölçüm yapılmadan bugünkü performans sonucu olarak sunulmamalı.

**İstenen çalışma:**
- Güncel HEAD üzerinde aynı iş yüküyle rollback benchmark'ını yeniden çalıştır.
- Boş transaction, tek satır, çok satır, indeksli tablo, büyük write-set, nested/savepoint ve başarısız commit sonrası rollback senaryolarını ayır.
- Süreyi yalnız toplam fazdan değil, transaction başına p50/p95/p99 ve CPU/allocasyon/IO sayaçlarıyla ölç.
- Undo log, before-image, write-set temizliği, indeks geri alma ve sayfa kopyalama maliyetini profille.
- Rollback'i tam tablo taraması/kopyalama yapan bir yola dönüştüren gereksiz işlemleri kaldır; ancak atomiklik ve izolasyon garantilerini zayıflatma.
- SQLite kıyaslamasında aynı dayanıklılık/transaction garantilerini kullan.

**Kabul kriteri:** Güncel benchmark çıktısı, iş yükü ve dayanıklılık profili ile birlikte raporlanmalı; rollback için kabul edilebilir performans hedefi tanımlanmalı.

### P2 — Platform ve derleyici matrisi sınırlı

**Kanıt:** `.github/workflows/ci.yml` ana kapı matrisi Ubuntu ve Windows üzerinde çalışıyor; dosya yorumunda macOS ve ARM64'in henüz çalıştırılmadığı belirtiliyor. Windows/Linux derleyici sürümleri de farklı olabilir.

**İstenen çalışma:**
- FPC 3.2.4 ve kullanılan gerçek desteklenen sürümleri ayrı doğrula.
- Windows x86_64, Linux x86_64, Linux ARM64 ve macOS hedeflerini planla; desteklenmeyenleri açıkça “not tested” olarak göster.
- Dosya kilidi, fsync, mmap, socket timeout, rename ve directory fsync gibi platform bağımlı davranışlar için ayrı testler ekle.
- CI'da derleme, unit/gate testleri, entegrasyon, network, TLS, crash recovery ve soak sonuçlarını ayrı raporla.

### P2 — TCP SQL protokolünde uzak erişim güvenlik politikası güçlü ama yapılandırma riski devam ediyor

**Kanıt:** `VDbSqlServer.Start` kimlik bilgisi yoksa başlamıyor ve varsayılan bind `127.0.0.1`. `ExposureError`, TLS olmayan protokolde loopback dışı bind'i varsayılan olarak reddediyor; ancak `AllowInsecureRemote=True` ile bu kontrol aşılabiliyor. Login kullanıcı/parolası VDBS protokolünde gönderiliyor.

**İstenen çalışma:**
- Uzak erişim için TLS zorunluluğu ekle; yalnız “güvenilir tünel kullan” uyarısına dayanma.
- `AllowInsecureRemote` seçeneğini üretim build'inde kapatmayı veya çok açık ve denetlenebilir bir opt-in gerektirmeyi değerlendir.
- Kimlik doğrulama denemeleri, kullanıcı/rol yetkileri, sorgu yetkileri ve audit kayıtlarını test et.
- Login sonrasında her bağlantı için ayrı session/role state kullanıldığını doğrula; başka bağlantının yetkisi veya oturumu sızmamalı.

### P2 — Büyük ve kritik birimlerin modülerliği / sahiplik modeli

**Kanıt:** `VDbExecutor.pas`, `VDbTable.pas`, `VDbBackendV3.pas`, `VDbPageStore.pas` ve `VDbPageWal.pas` çok büyük ve çok sayıda sorumluluğu taşıyor.

**İstenen çalışma:**
- Önce bağımlılık grafiği ve sorumluluk sınırlarını çıkar.
- SQL planlama, yürütme, expression değerlendirme, storage, transaction ve bakım işlerini mantıksal modüllere ayır.
- Her modülerleştirme adımı davranış değiştirmeyen küçük refactor olsun; aynı değişiklikte yeni özellik ekleme.
- Public API/format uyumluluğunu koru; dosya formatı değişikliklerini ayrıca sürümlendir.

---

## 4. Storage, WAL ve transaction için derin doğrulama planı

Aşağıdaki alanlar VDB'nin en kritik veri bütünlüğü sınırlarıdır. Mevcut testlerin varlığı yeterli sayılmamalı; testlerin gerçek failure mode'ları kapsayıp kapsamadığı koddan doğrulanmalı.

### 4.1 WAL ve commit protokolü

İncelenecek kod:
- `VDbPageEngine.pas`: `Commit`, `CommitNoSync`, `DoCommit`, `Checkpoint`, `RecoverAfterDurabilityFailure`
- `VDbPageWal.pas`: `Commit`, `SyncDurable`, `Recover`, `WalBodySafeToPrune`, `Truncate`
- `VDbPageStore.pas`: `Flush`, `SetDurableLsn`, meta page yazımı

Doğrulanacak invariant'lar:
- WAL commit kaydı fsync olmadan transaction başarılı/durable olarak raporlanmamalı.
- Checkpoint ana veri sayfalarını kalıcılaştırmadan WAL'i budamamalı.
- Torn write, yarım header, yarım payload, yanlış CRC, bozuk commit kaydı ve sırasız LSN güvenli biçimde ele alınmalı.
- Commit kaydı olmayan frame'ler asla görünür veya kalıcı hale gelmemeli.
- Meta sayfa ve veri sayfalarının uygulanma sırası dosya boyutu/sayfa sayısı invariant'ını bozmamalı.
- Fsync hatası sonrası motorun poisoned/unusable durumu, tüm API girişlerinde tutarlı uygulanmalı.
- Aynı WAL'i birden fazla oturum/işlem tararken checkpoint tabanı ve view LSN birbirine karıştırılmamalı.
- LSN taşması ve format sürümü geçişleri test edilmeli.

**Yeni testler:** Her WAL yazma/flush/checkpoint/truncate aşamasında gerçek process kill; yeniden açma; anahtar kümesi/checksum karşılaştırması; aynı senaryonun tekrarlı çalıştırılması.

### 4.2 Transaction ve eşzamanlılık

İncelenecek kod:
- `VDbBackendV3.pas`: `BeginBatch`, `CommitBatch`, `AbortBatch`, `ApplyBatch`, `VerifyNoConflict`, `DiscardSetHeld`
- `VDbPageStore.pas`: writer reservation, shared/exclusive lock, generation dosyası
- `VDbTable.pas`: SQL transaction/exception yolları

Doğrulanacak invariant'lar:
- Başarısız COMMIT sonrası write-set, tag delta, undo kaydı, batch pointer ve reservation temizliği eksiksiz olmalı.
- Cleanup hatası asıl hatayı maskelememeli; fakat sessizce de yutulmamalı.
- Başarısız transaction'ın satırları aynı oturumda, başka oturumda, yeni read-only oturumda ve reopen sonrası aynı görünürlükte olmalı.
- Aynı primary key yeniden eklenebilmelidir; duplicate hatası hayalet write-set'ten kaynaklanmamalı.
- Retry yalnız transient busy/lock hatalarında yapılmalı; CRC, corruption, IO ve transaction hataları retry ile gizlenmemeli.
- Lock sırası tüm kod yollarında aynı olmalı; ters kilit alma deadlock üretmemeli.
- Savepoint rollback ve nested transaction davranışı test edilmeli.
- SERIALIZABLE ve REPEATABLE READ davranışları ayrı test edilmeli; izolasyon seviyesi bağlantı bazında olmalı.

### 4.3 Heap, freelist ve indeks tutarlılığı

İncelenecek kod:
- `VDbPageHeap.pas`, `VDbBTree.pas`, `VDbBTreeDisk.pas`, `VDbDiskIdx.pas`, `VDbPageStore.pas`

Test edilmesi gerekenler:
- Sayfa bölünmesi/birleşmesi, overflow chain, boş sayfa geri kazanımı ve freelist trunk CRC.
- Aynı sayfanın iki farklı kayıt için tahsis edilmesi (double allocation) engellenmeli.
- Silme/güncelleme sonrası heap, primary index, secondary index ve COUNT sonuçları aynı olmalı.
- Crash anında yarım indeks yazımı sonrası indeks yeniden oluşturulabilmeli veya açıkça bozuk sayılmalı; sessiz yanlış sonuç vermemeli.
- `VERIFY` yalnız fiziksel sayfa CRC'sine bakmamalı; heap/index/FK/unique/freelist ilişkilerini de doğrulamalı.
- Backup/restore sonrasında tüm anahtar kümeleri ve indeks sorguları orijinalle aynı olmalı.

### 4.4 Backup, restore ve PITR

- Backup snapshot'ı aktif yazma sırasında tutarlı bir LSN sınırına dayanmalı.
- Backup dosyası checksum/manifest, format sürümü, DB kimliği ve gerekli metadata taşımalı.
- Restore hedef dosyayı yarım yazılmış halde bırakmamalı; staging + atomic swap yaklaşımı değerlendirilmeli.
- PITR için WAL segment sırası, eksik segment, bozuk segment, hedef zaman/LSN sınırı ve timezone davranışı test edilmeli.
- Yedekleme ve geri yükleme için büyük veri setinde RAM kullanımı sınırlı olmalı.
- Şifreli backup'ın anahtar yanlışlığı, kesilme ve bozulma senaryoları test edilmeli.

---

## 5. Güvenlik geliştirme listesi

1. **Threat model:** Embedded dosya, TCP SQL server, PostgreSQL wire, replication, backup dosyaları ve yönetim araçları ayrı saldırı yüzeyi olarak ele alınmalı.
2. **Kimlik doğrulama:** Parola saklama/KDF parametreleri, constant-time karşılaştırma, rate limit, kullanıcı kilidi ve parola değişimi test edilmeli.
3. **Yetkilendirme:** RBAC/rol, tablo/şema yetkisi, row-level security ve yönetici işlemleri gerçek yürütme yolunda uygulanmalı; yalnız parser'da kabul edilmesi yeterli değil.
4. **Şifreleme:** AES-GCM nonce tekrar riski, key derivation, key rotation/rekey crash güvenliği, yanlış anahtar, bozuk tag ve plaintext sızıntısı test edilmeli.
5. **TLS:** Sertifika doğrulama, hostname doğrulama, protokol/cipher seçimi, sertifika yenileme ve handshake timeout doğrulanmalı.
6. **Ağ girdileri:** Her uzunluk alanı, satır sayısı, nested mesaj, COPY, prepared statement ve portal bellek bütçesi sınırlı olmalı.
7. **SQL güvenliği:** SQL injection, dynamic identifier, parameter binding, prepared statement cache ve authorization bypass test edilmeli.
8. **Dosya güvenliği:** Symlink/path traversal, dosya izinleri, geçici dosya kalıntısı, backup hedefi ve replication inbox güvenli olmalı.
9. **Gizli veri:** Parola, key, nonce, SQL parametresi ve satır içeriği hata/trace/metrics loglarına yazılmamalı.
10. **Bağımlılıklar:** FPC, Lazarus, OpenSSL ve diğer harici bileşen sürümleri sabitlenmeli ve güncelleme taraması yapılmalı.

---

## 6. SQL motoru ve sürücü uyumluluğu

AI ajanı SQL özelliklerini yalnız parser'ın token kabul etmesiyle tamamlanmış saymamalı. Her özellik için şu zinciri doğrulamalı:

`Lexer → Parser → AST → Planner/Optimizer → Executor → Storage → Result metadata → Transaction semantics → Tests`

Özellikle:
- NULL semantiği, üç değerli mantık, collation ve Unicode.
- DECIMAL precision/scale taşmaları ve yuvarlama.
- JOIN türleri, correlated subquery, CTE/recursive CTE, window functions.
- ORDER BY + NULLS FIRST/LAST, LIMIT/OFFSET, DISTINCT, GROUP BY/HAVING.
- UPSERT/RETURNING, trigger, view, stored procedure ve generated columns.
- JSON/JSONB, XML/XPath, spatial/range/vector/FTS özellikleri.
- Foreign key, cascade, deferred constraint, unique ve check constraint.
- Prepared statement, parametre türü çıkarımı, NULL parametresi ve binary/text format.
- Cancellation/timeout ve statement rollback.
- SQLSTATE kodlarının tutarlı ve sürücü dostu olması.

Her özellik için PostgreSQL veya ilgili standardın referans davranışı belirlenmeli; VDB'nin desteklemediği davranış sessizce farklı sonuç üretmek yerine açıkça belgelenmiş uyumsuzluk olarak raporlanmalı.

---

## 7. Performans ve kaynak yönetimi

Performans iyileştirmesi doğruluk testlerinden bağımsız yapılamaz.

- Büyük tablo taraması, indeks lookup, range scan, JOIN, GROUP BY, sort, aggregation ve spill ayrı benchmark edilmeli.
- Query planner tahminleri gerçek cardinality ile karşılaştırılmalı; yanlış plan seçimi için `EXPLAIN`/`EXPLAIN ANALYZE` çıktısı sağlanmalı.
- Buffer pool hit/miss, dirty page, eviction, WAL bytes, checkpoint süresi, fsync sayısı, lock wait ve retry sayaçları ölçülmeli.
- Büyük sorgu sonuçları ve PostgreSQL portal'ları sınırlı bellekle stream edilmeli.
- Temp/spill dosyaları hata, cancel ve process crash sonrası temizlenmeli.
- Connection pool'da idle timeout, max lifetime, transaction leak ve shutdown davranışı test edilmeli.
- Uzun süreli testlerde RSS, heap, file descriptor/handle, thread sayısı ve WAL büyüme eğilimi ölçülmeli.
- Benchmark raporu CPU, RAM, disk, OS, FPC sürümü, build flags, dataset ve durability profile bilgilerini içermeli.
- SQLite/PostgreSQL karşılaştırması aynı veri tipi, indeks, transaction ve dayanıklılık ayarlarıyla yapılmalı.

---

## 8. Test ve CI için zorunlu kapı matrisi

Her kapının sonucu `PASS / FAIL / SKIP / NOT-RUN` olarak ayrı tutulmalı.

| Kapı | Minimum beklenen kanıt |
|---|---|
| Derleme | Desteklenen her OS/CPU/derleyici kombinasyonu |
| SQL correctness | SQL feature matrix + referans DB diferansiyeli |
| Transaction | Atomicity, isolation, savepoint, rollback |
| WAL/recovery | Crash injection ve reopen sonrası birebir veri doğrulaması |
| Storage | Page CRC, freelist, index, overflow, corruption |
| Concurrency | Gerçek thread + ayrı OS process; deadlock/liveness |
| Network | Fuzz, framing, timeout, connection limit, malformed input |
| Security | Auth bypass, TLS, RBAC, rate limit, path traversal |
| Backup/restore | Büyük veri, kesilme, bozuk backup, PITR |
| Replication | Disconnect/reconnect, duplicate, missing segment, slot crash |
| Performance | Sabit workload ve p50/p95/p99 |
| Soak | En az 1h/6h/24h planı; ölçülmeyen süre PASS değildir |

CI iş akışında:
- Canlı PostgreSQL servisi ile diferansiyel SQL testleri devam etmeli.
- Gerçek istemci matrisi kurulmalı; yoksa SKIP nedeni görünür kalmalı.
- TLS/crypto harici kitaplık gerektiriyorsa hem kitaplıklı hem kitaplıksız yol ayrı raporlanmalı.
- CI logları/artifact'ları hata ayıklamaya yetecek kadar tutulmalı; gizli veri içermemeli.
- Son commit'in CI sonucu tamamlanmadan “CI geçti” denmemeli.

---

## 9. Uygulama sırası

AI ajanı bütün sistemi tek seferde değiştirmesin. Şu sırayla ilerlesin:

### Aşama A — Mevcut durumun yeniden doğrulanması
- HEAD ve çalışma ağacını sabitle.
- Son değişikliklerin diff'ini oku.
- Tam gate paketini ve CI sonucunu kontrol et.
- P1 bulgularını testle yeniden üret.
- Başlangıç benchmark ve integrity baseline al.

### Aşama B — Replikasyon güvenliği
- TLS + kimlik doğrulama + slot yetkilendirmesi.
- Bind host güvenli varsayılanı.
- Segment boyutu ve RAM bütçesi.
- Slot state atomic persistence.
- Negatif güvenlik testleri.

### Aşama C — Transaction/WAL/storage doğruluğu
- Commit/abort cleanup, checkpoint ve crash noktaları.
- Çoklu süreç ve çoklu yazıcı.
- Heap/freelist/index invariants.
- Backup/restore ve PITR.

### Aşama D — SQL ve sürücü uyumluluğu
- PostgreSQL wire uyumluluk matrisi.
- Prepared/extended protocol ve COPY.
- SQL semantics differential tests.
- Gerçek istemci matrisi.

### Aşama E — Performans ve kaynak yönetimi
- Rollback darboğazını güncel kodda ölç.
- Planner, buffer pool, spill ve streaming optimizasyonları.
- Uzun soak ve yüksek eşzamanlılık.

### Aşama F — Modülerleştirme ve release hardening
- Büyük birimleri küçük ve test edilebilir modüllere ayır.
- Format/API sürümleme ve migration.
- Güvenli varsayılanlar, kurulum/upgrade/backup prosedürleri.
- Release checklist ve bilinen sınırlamalar.

Her aşama sonunda ayrı commit, test çıktısı ve kısa teknik rapor üret.

---

## 10. AI ajanının teslim etmesi gereken çıktı

Her çalışma turunda şu dosyaları/çıktıları üret:

1. `REVIEW_FINDINGS.md`: P0/P1/P2 bulgular; her bulguda dosya/satır, kanıt, etki, çözüm.
2. `IMPLEMENTATION_PLAN.md`: aşama, bağımlılık, risk, kabul kriteri.
3. Test kodu ve test komutları.
4. Test sonucu: PASS/FAIL/SKIP/NOT-RUN ayrı sayılar ve log yolu.
5. Benchmark önce/sonra tablosu.
6. Değişen dosyalar ve commit SHA.
7. Çözülemeyen riskler ve nedenleri.
8. API/dosya formatı değiştiyse migration/geriye uyumluluk notu.

**Yasak teslim biçimi:** “Her şey düzeldi”, “production-ready”, “tüm testler geçti” gibi kanıtsız genel ifadeler.

---

## 11. İncelemede kullanılan somut kaynaklar

- Repository HEAD: https://github.com/Onur2x/vdb/tree/4303490cebaba922b879ec9177507bdf6e931fed
- Son commit ve cleanup diff: https://github.com/Onur2x/vdb/commit/4303490cebaba922b879ec9177507bdf6e931fed
- `VDbReplication.pas`: https://github.com/Onur2x/vdb/blob/main/VDbReplication.pas
- `VDbNet.pas`: https://github.com/Onur2x/vdb/blob/main/VDbNet.pas
- `VDbSqlServer.pas`: https://github.com/Onur2x/vdb/blob/main/VDbSqlServer.pas
- `VDbPgWire.pas`: https://github.com/Onur2x/vdb/blob/main/VDbPgWire.pas
- `VDbPageEngine.pas`: https://github.com/Onur2x/vdb/blob/main/VDbPageEngine.pas
- `VDbPageWal.pas`: https://github.com/Onur2x/vdb/blob/main/VDbPageWal.pas
- `VDbPageStore.pas`: https://github.com/Onur2x/vdb/blob/main/VDbPageStore.pas
- `VDbBackendV3.pas`: https://github.com/Onur2x/vdb/blob/main/VDbBackendV3.pas
- `tests/run_gates.sh`: https://github.com/Onur2x/vdb/blob/main/tests/run_gates.sh
- CI: https://github.com/Onur2x/vdb/blob/main/.github/workflows/ci.yml
- Tarihsel rollback benchmark commit'i: https://github.com/Onur2x/vdb/commit/ea535ce11e64caddc40af7d2403ba85ca0056caa

## 12. İnceleme sınırı ve dürüst durum

- İnceleme, GitHub'daki `main` HEAD `4303490` üzerinden yapıldı. HEAD inceleme sırasında 2 Aralık 2026 tarihliydi.
- Son commit'in GitHub Actions CI çalışması inceleme anında **in progress** durumundaydı; sonucu tamamlanmış gibi kabul edilmedi.
- Bu inceleme kaynak kodu ve test kodunu statik olarak okudu; burada Free Pascal derleyicisiyle tüm testleri yerel ortamda çalıştırdığımı iddia etmiyorum.
- Son commit mesajındaki 73 PASS ve soak sonuçları commit açıklamasında raporlanmış sonuçlardır; bağımsız olarak bu oturumda yeniden çalıştırılmış sonuçlar değildir.
- Replikasyon güvenliği ve bellek sınırı bulguları doğrudan kaynak akışından çıkarılmıştır; bunlar ilk ele alınması gereken konulardır.
- Tarihsel rollback ölçümü güncel HEAD'de yeniden ölçülmeden güncel performans kusuru olarak kesinleştirilmemelidir.

**Ana hedef:** VDB'yi özellik sayısı üzerinden değil; veri kaybına dayanıklılık, tutarlı transaction semantiği, doğrulanmış ağ güvenliği, gerçek istemci uyumluluğu, ölçülmüş performans ve tekrarlanabilir test kanıtı üzerinden geliştirmek.
