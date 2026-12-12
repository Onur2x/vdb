# VDB V3 - Kod Incelemesi Bulgulari (REVIEW_FINDINGS)

**Incelenen commit:** `4303490cebaba922b879ec9177507bdf6e931fed` (SKILL11A)
**Inceleme tarihi:** 2 Aralik 2026
**Yontem:** Kaynak kodu okuma + kendi olcumum (`tests/bench_scale`).
**Kapsam dokumani:** `VDB_KOD_INCELEME_VE_AI_GELISTIRME_SKILL.md`

## 0. Bu raporun siniri

| Konu | Durum |
|---|---|
| Kaynak kodu okumasi | YAPILDI |
| Bench olcumu (`tx_rollback`, `tx_commit`, diger fazlar) | YAPILDI (bu raporda sayilar var) |
| Kapi paketi yeniden kosusu | YAPILDI (74 kapi PASS, 0 FAIL, 4 SKIP) |
| Replikasyon guvenlik kapisi | YAPILDI (`tests/repl_security`, 18 PASS) |
| Replikasyon fonksiyonel (primary->standby) | YAPILDI (`sec6`, applied=1, 5/5 satir) |
| pg wire canli surucu matrisi | SKIP (gercek istemci yok) |
| macOS / ARM64 | NOT-RUN (CI'da yok) |

Durum etiketleri: **DOGRULANDI** (kaynaktan veya olcumden kanitlandi),
**KISMEN** (mekanizma dogru, kapsami dar), **INCELENMELI** (bakilmadi),
**OLCULMEDI** (mekanizma var, sayi yok).

---

## 1. Bulgu ozeti

| ID | Onem | Bulgu | Durum |
|---|---|---|---|
| R-01 | P1 | Replikasyon TCP'de kimlik dogrulama ve sifreli tasima yok; dinleyici `0.0.0.0` | **KISMEN DUZELTILDI** (HMAC kimlik dogrulama + loopback kapandi; TLS acik) |
| R-02 | P1 | Replikasyon alicisinda tek mesaj siniri 1 GiB; segment tamamen RAM'e aliniyor | DOGRULANDI |
| R-03 | P2 | Slot dosyasi atomik yazilmiyor (temp+fsync+rename yok) | DOGRULANDI |
| R-04 | P2 | Genisletilmis protokolde parametreli DML calismiyor (yalniz SELECT) | DOGRULANDI |
| R-05 | P2 | `ROLLBACK` maliyeti O(N log N): her iptalde tum indeksler veriden yeniden kuruluyor | **DOGRULANDI + OLCULDU** |
| R-06 | P2 | Platform matrisi yalniz Ubuntu x86_64 + Windows i386 | DOGRULANDI |
| R-07 | P2 | TCP SQL tek bayrakla guvensiz disa acilabiliyor | DOGRULANDI |
| R-08 | P3 | Buyuk birimlerin modulerligi | INCELENMELI |
| R-09 | P3 | `ORDER BY` NULL maskesi iddiasi | INCELENMELI |
| R-10 | P3 | `COPY` yalniz CSV odakli iddiasi | INCELENMELI |

Ek olarak bu olcum sirasinda dokumanda olmayan uc performans bulgusu cikti
(R-11, R-12, R-13). Bunlar R-05 ile ayni olcumden geldigi icin ayri
listeleniyor.

| ID | Onem | Bulgu | Durum |
|---|---|---|---|
| R-11 | P2 | `JOIN` ic ice dongu: 80k satirda 15.96 s (SQLite 4.3 ms, ~3.700x) | OLCULDU |
| R-12 | P2 | `UPDATE ... WHERE <indekssiz kolon>` tam tarama + satir basina is: 4.23 s | OLCULDU |
| R-13 | P2 | Bilesik indeks kurulumu 80k satirda 3.51 s (SQLite 30.6 ms, ~114x) | OLCULDU |
| R-14 | P2 | v3 backend yolunda SQL ile `START REPLICATION ... TCP PORT` calismiyor (`TVTableDb.CreateBackend` `FKv`'yi nil birakiyor) | **DOGRULANDI** (duzeltilmedi) |

Ikinci tur (cekirdek motor, Bolum 13). `CALISTIRILARAK` = kanit programiyla
yeniden uretildi; `STATIK` = yalniz kod okundu, calistirilmadi.

| ID | Onem | Bulgu | Durum |
|---|---|---|---|
| R-15 | P1 | `QUALIFY` hicbir satiri gecirmezse filtre uygulanmiyor, tum satirlar donuyor | DUZELTILDI |
| R-16 | P1 | View uzerine `INSERT ... SELECT`, SELECT'in kaynak tablosunu base tablo ile eziyor (yanlis veri) | DUZELTILDI |
| R-17 | P1 | View uzerine acik kolon listeli `INSERT` gecerli SQL oldugu halde reddediliyor | DUZELTILDI |
| R-18 | P1 | `TryJoinAgg` hizli yolunda `HasNulls` kapisi yok: JOIN+aggregate NULL semantigi bozuk | DUZELTILDI |
| R-19 | P1 | Paralel DECIMAL agregasyon birlestirmesi `SumD/MinD/MaxD` alanlarini atliyor, SUM/MIN/MAX 0 donuyor | DUZELTILDI |
| R-20 | P1 | Ozyinelemesiz `UNION ALL` CTE ozyinelemeli sayiliyor: 100000 tura kadar bos donuyor (DoS) | DUZELTILDI |
| R-21 | P1 | `FOR UPDATE` hizli yolda sessizce yok sayiliyor (kilit alinmiyor, hata da verilmiyor) | DUZELTILDI |
| R-22 | P1 | `INSERT INTO t () VALUES ()` / `DEFAULT VALUES` RLS `WITH CHECK` denetimini atliyor, satir yaziliyor | DUZELTILDI |
| R-23 | P2 | `INSERT ... RETURNING` yolunda `AFTER INSERT ... FOR EACH ROW` tetikleyicisi calismiyor | DUZELTILDI |
| R-24 | P1 | `INSTEAD OF INSERT` view tetikleyicisi INSERT yetki denetimini atliyor | DUZELTILDI |
| R-25 | - | `FSeenCteNames` sizintisi iddiasi | **REDDEDILDI** (test: sizinti yok; kod yolu olu) |
| R-26 | P1 | `CYCLE` satiri delta'ya geri yaziliyor: dongu kesilmiyor, zaman asimina kadar donuyor | DUZELTILDI |
| R-27 | P2 | `WITH RECURSIVE` anahtar sozcugu yok sayiliyor (parser `W`'yi sifirliyor) | DUZELTILDI |

Alt ajan okumalari (Bolum 13.18, hepsi **STATIK**):

| ID | Onem | Bulgu | Durum |
|---|---|---|---|
| R-28 | **P0** | `ApplySegment` BATCHEND yazmiyor: arsivden/PITR ile uygulanan kayitlar yeniden acilista kirpiliyor | **DUZELTILDI** (once CALISTIRILARAK DOGRULANDI) |
| R-29 | P1 | `MaybeRotateWal` rotasyonu ana dosya yazimindan once, arsiv kalici olmadan `.wal` kirpiliyor | DUZELTILDI |
| R-30 | P1 | Basarisiz `CommitBatch` WAL kayitlarini silmiyor: geri alinan islem `ReplayWAL` ile geri geliyor | DUZELTILDI (once CALISTIRILARAK DOGRULANDI) |
| R-31 | P1 | `FinalizeInPlaceWrite` `SyncWrite=False` iken fsync'siz undo commit ediyor | DUZELTILDI (once CALISTIRILARAK DOGRULANDI) |
| R-32 | P1 | `RestoreFrom`/`Reopen` `DetectFormat` atliyor; baslik/CRC/`FDataStart` dogrulanmiyor | DUZELTILDI (once CALISTIRILARAK DOGRULANDI) |
| R-33 | P2 | `FWalLSN` kalici degil, her acilista 1'den basliyor | DUZELTILDI (once CALISTIRILARAK DOGRULANDI) |
| R-34 | P2 | `.wal` ilk olusturulurken dizin girdisi fsync edilmiyor | DUZELTILDI (once CALISTIRILARAK DOGRULANDI) |
| R-35 | P2 | `CommitBatch` `ClearSavepoints` cagirmiyor: bayat snapshot sonraki isleme sizabilir | DUZELTILDI (once CALISTIRILARAK DOGRULANDI) |
| R-36 | P2 | `RebuildTableKeys` kilitsiz tarama listelerini serbest birakiyor (use-after-free) | DUZELTILDI (once CALISTIRILARAK DOGRULANDI) |
| R-37 | P3 | `RekeyWithPassword` yeni `.key`'i DB degismeden once kuruyor | DUZELTILDI (once CALISTIRILARAK DOGRULANDI) |
| R-38 | P3 | `Verify` BATCHEND/commit sart kosmuyor, kirpilacak kuyruga "OK" diyor | DUZELTILDI (once CALISTIRILARAK DOGRULANDI) |
| R-39 | P3 | `NowUnixMS` gercek ms degil (1 s kayma) | DUZELTILDI (once CALISTIRILARAK DOGRULANDI) |
| R-40 | P1 | `AcquireDataWrite` kilit yukseltmesi `try` disinda: busy'de kilit sessizce kayboluyor | DUZELTILDI (once CALISTIRILARAK DOGRULANDI) |
| R-41 | P2 | `ReleaseWrite`/`ReleaseDataWrite` sabit 5000 ms, hatayi yutuyor | DUZELTILDI (once CALISTIRILARAK DOGRULANDI) |
| R-42 | P3 | `AcquireWrite` yukseltme kurtarma dali olu kod | DUZELTILDI (once CALISTIRILARAK DOGRULANDI) |
| R-43 | P2 | `FHoldDepth` sahiplik bilmiyor (thread'ler birbirinin rezervasyonunu sayiyor) | DUZELTILDI (once CALISTIRILARAK DOGRULANDI) |
| R-44 | P2 | `AcquireDataWrite` `EnsureFileIdentity`/`RefreshIfStaleForce` sirasini atliyor | DUZELTILDI (once CALISTIRILARAK DOGRULANDI) |
| R-45 | P3 | `GenRefEnsure` kilitsiz tembel baslatma (cift init) | DUZELTILDI (once CALISTIRILARAK DOGRULANDI) |
| R-46 | P3 | `LoadMeta` `>=`, `SaveMeta` `>`: esit LSN'de sayfa sayisi geri gidebilir | DUZELTILDI (once CALISTIRILARAK DOGRULANDI) |
| R-47 | P1 | Artimli yedekte freelist trunk sayfasi LSN gibi okunuyor: degismis trunk kopyalanmiyor | DUZELTILDI (once CALISTIRILARAK DOGRULANDI) |
| R-48 | P2 | `InstallPage` `FPageCount`'u `GrowTo`'dan once yayinliyor: hata halinde yazilmamis sayfa sayilir | DUZELTILDI (once CALISTIRILARAK DOGRULANDI) |
| R-49 | P2 | `Close` kilidi alamasa da `.gen` dosyasini siliyor: nesil sayaci ikiye bolunuyor | DUZELTILDI (once CALISTIRILARAK DOGRULANDI) |
| R-50 | P2 | Yedek kopyalari capraz-surec anlik goruntu kilidi tutmuyor: karisik sayfa imaji | DUZELTILDI (once CALISTIRILARAK DOGRULANDI) |
| R-51 | P2 | `EndIoWrite`/`ReleaseWrite` paylasimli kilidi geri alamazsa `FReadDepth` pozitif kaliyor | DUZELTILDI (once CALISTIRILARAK DOGRULANDI) |
| R-52 | P2 | `TryPrefetched` `CheckReadImage`'i atliyor: bozuk/torn sayfa onbellege giriyor | DUZELTILDI (once CALISTIRILARAK DOGRULANDI) |
| R-53 | P0 | Ölü süreçten kalan replikasyon kilidi kalıcı kesinti (kilit devralınmıyor) | DÜZELTİLDİ, kırmızı→yeşil |
| R-54 | P1 | `CollectGroupFiles` her PUMP'ta tüm taşıma dizinini yeniden tarıyor: O(N²) verim düşüşü | DÜZELTİLDİ, kırmızı→yeşil |
| R-55 | P1 | ChangeLog `SeqRange`/`ExtractGroups` her çağrıda tüm segmentleri çözüyor: ikinci O(N²) | DÜZELTİLDİ, kırmızı→yeşil |
| R-56 | P1 | R-55 segment dizini süreç genelinde kilitsiz paylaşılıyor (eşzamanlı PUMP) | DÜZELTİLDİ, 82/82 |
| R-57 | P1 | `STOP REPLICATION` bir standby'yi sessizce yazılabilir yapıyordu (split-brain) | DÜZELTİLDİ (kırmızı→yeşil, iki platform) |
| R-58 | P2 | Tasima grubu DB/slot kimligine bagli degildi (ayni anahtarli baska DB/slot gruplari uygulanabilirdi) | DÜZELTİLDİ, format v3 (kırmızı→yeşil, iki platform) |
| R-59 | P2 | Tasima dizinindeki reparse/symlink (junction) noktalari denetlenmiyordu: okuma/yazma/restore tasima agacinin disina cikabiliyordu | DÜZELTİLDİ (kanonik icerme + baglanti reddi, kırmızı→yeşil, iki platform) |
| R-60 | P3 | SKILL18 Task10 operasyonel dokumantasyonu ayri belge olarak yoktu | TAMAMLANDI (`docs/engineering/REPLICATION_OPERATIONS.md`) |
| R-61 | P3 | SKILL18 Part D-3: replikasyon gecikme (lag) metrikleri ve saglik tanisi yoktu | EKLENDI (`VdbReplHealth`, kırmızı→yeşil, iki platform) |
| R-62 | P2 | Tasima dizini ve kaynak ChangeLog sonsuz buyuyordu; budama ikincilin kalici konumuna (ack) bagli degildi | EKLENDI (`VdbReplPrune` + imzali ack + `VdbLogPruneToSeq`, kırmızı→yeşil, iki platform) |
| R-63 | P3 | `EXPLAIN` yalniz metin plan donduruyordu; makine okunur (JSON) cikti yoktu | EKLENDI (`EXPLAIN [ANALYZE] FORMAT JSON`, kırmızı→yeşil, iki platform) |
| R-64 | P3 | Yol/sayfa duzeyinde salt-okunur teshis yuzeyi yoktu (`SHOW WAL`/`PAGE`/`HOTSPOTS`) | EKLENDI (dosya yolu/sayfa icerigi sizmayan ozet, kırmızı→yeşil, iki platform) |
| R-65 | P3 | Birlestirilmis salt-okunur saglik ozeti ve olgusal oneri yuzeyi yoktu (`SHOW HEALTH`/`ADVISE`) | EKLENDI (esik/alarm yok, arac islem yapmaz; kırmızı→yeşil, iki platform) |
| R-06 | P3 | Kilit teshisi yalniz dahili debug kancalarindaydi; SQL'den okunamayan kilit derinligi/bakim kilidi bekleme suresi (`SHOW LOCKS`) | EKLENDI (IVdbDiagHost + salt okunur `SHOW LOCKS`; kırmızı→yeşil, iki platform) |
| R-66 | P3 | `ANALYZE` ortalama satir uzunlugunu (`avg_row_len`) yalnizca ilk kolondan hesapliyordu; cok kolonlu tabloda deger cok kucuk cikiyordu | DÜZELTİLDİ (tum kolonlar + satir siniri kontrolu; kırmızı→yeşil, iki platform) |
| R-67 | P2 | `TBLSTATS` istatistik paketi min/max'i HAM yaziyordu; deger `\|`, `;`, `:` veya `,` icerince kayit bozuluyor, CBO seciciligi ve `SHOW STATS TABLE` yanlis oluyordu | DÜZELTİLDİ (ayrac-guvenli `TBLSTATS2` paket + eski kayitlarla geriye uyum; kırmızı→yeşil, iki platform) |
| R-68 | P3 | Tani yuzeylerinde boolean bicimi tutarsizdi (`SHOW HEALTH` kucuk harf `true/false`, digerleri `True/False`) ve `EXPLAIN ANALYZE` suresi `Integer`e kirpiliyordu (>24 gun tasma) | DÜZELTİLDİ (bicim birlestirildi kırmızı→yeşil iki platform; sure `Int64` — derleme duzeyi, calisma-zamani kirmizi uretilemez) |
| R-69 | P3 | `SHOW STATS TABLE` min/max gercek veri degerini gosteriyor; maskeleme talebi CBO aralik tahminiyle celisiyor | INCELENDI, DEGISTIRILMEDI (karar: min/max gercek kalir; CBO `StatsOf` bu degerlere bagli. Ayrintı §14.19) |
| SK19-01 | KRITIK | Standby yazma izni backend geneli tek Boolean'di; apply thread izin alinca baska oturum standby yasagini asabiliyordu (split-brain) | DÜZELTİLDİ (is parcacigi kapsamli `TVdbGate` izni; kırmızı→yeşil, iki platform; ayrıntı §14.20) |
| SK19-02 | KRITIK | ChangeLog fsync'i WAL `AwaitDurable`'dan once calisiyordu; WAL'de durabil olmayan commit gunlukte kalici olup hayalet commit uretebiliyordu | DÜZELTİLDİ (durabil gunluk modunda WAL fsync'i ChangeLog oncesi; kırmızı→yeşil, iki platform; 7 satırlı gercek surec-ölümü çökme matrisi R1-R7 ayrıca koşuldu - §14.21) |
| SK19-04 | KRITIK | `.vrgp` grubunda taban adi (BaseName) MAC kapsami disindaydi; ayni uzunlukta ad degistirilerek yanlis taban imajina yonlendirme yapilabiliyordu | DÜZELTİLDİ (ad MAC girdisine katildi, surum v4 + v3 reddi, sabit zamanli MAC, fazla bayt reddi; kırmızı→yeşil, iki platform; ayrıntı §14.22) |
| SK19-03 | KRITIK | Sifreli gunluk AES-CTR nonce salt'i `Randomize`/`Random(MaxInt)` + saat/tick karisimiydi (CSPRNG degil); ayni tikte acilan iki surec ayni nonce'lari uretebiliyordu -> CTR gizliligi kirilirdi | DÜZELTİLDİ (salt OS CSPRNG'den, hata fail-closed; sayac tasmasi reddi; on-disk bicim degismedi; kırmızı→yeşil, iki platform; ayrıntı §14.23) |
| SK19-05 | KRITIK | Tasima (`.vrgp`) nonce'u zaman+PID+sayac+tick karisimiydi; CSPRNG yok ve nonce tekrari kontrol edilmiyordu -> ayni anahtar+nonce = AES-CTR anahtar akisi yeniden kullanimi | DÜZELTİLDİ (nonce OS CSPRNG'den, surec ici halka ile tekrar reddi, hata fail-closed; on-disk bicim degismedi; kırmızı→yeşil, iki platform; ayrıntı §14.24) |
| SK19-07 | YÜKSEK | Bozuk/kesik `<db>.repl\mode` dosyasi sessizce `vrrNone` kabul ediliyordu; standby yazma yasagi kalkip backend yazilabilir acilabiliyordu (fail-open) | DÜZELTİLDİ (politika okumasi uc durumlu yok/gecerli/bozuk; surum 2 + zorunlu alan + yinelenen/bilinmeyen alan reddi + katı sayi dogrulama + CRC; bozukta yazma fail-closed, okuma serbest; kırmızı→yeşil, iki platform; ayrıntı §14.25) |
| SK19-08 | YÜKSEK | `ReplSupported` yalniz `(FLog<>nil) and FLog.Enabled` bakiyordu; `LogFinish` hatasindan (`FLogProblem`) sonra bile saglik `current` raporlanip PUMP/PRUNE calismaya devam edebiliyor, tasima zincirindeki eksik seq, seq-farki hesabinda gizlenebiliyordu | DÜZELTİLDİ (mimari yetenek ile runtime sagligi ayrildi: `Supported`/`Healthy`/`GapDetected`/`NeedsReseed`; yeni `vhsDegraded`; START/PUMP/PRUNE saglik guard'i; `CollectGroupFiles` ile gercek bosluk tespiti, atlama yok; `SHOW HEALTH`/`ADVISE` gercek durum; kırmızı→yeşil, iki platform; ayrıntı §14.26) |
| SK19-06 | YÜKSEK | `LogCryptoForSeg` duz metin segmenti kosulsuz kabul ediyordu; `Open` yalniz son segmenti denetleyip duz metni sessizce atlayarak yeni sifreli segment aciyordu -> sifreli veritabaninda eski gunluk kayitlari diskte acik kaliyor, karisik zincir uyari vermeden kabul ediliyordu | DÜZELTİLDİ (anahtar varken duz metin/karsik zincir fail-closed; tum segment zinciri dogrulanir; acik tek yonlu `VdbLogMigrateToEncrypted`: saf bayt transformu, `.mig` + anahtarla dogrulama + atomik rename, kesinti sonrasi yeniden calistirilabilir; kırmızı→yeşil, iki platform; ayrıntı §14.27) |
| SK19-09 | YÜKSEK | UNIX canlilik denetimi `/proc/<pid>` varligina bakiyordu; /proc olmayan UNIX'te canli surec olu sanilip `ReplTryBreakStaleLock` canli kilidi calabiliyordu (iki yazar). owner.txt'de surec kimligi yoktu, PID yeniden kullanimi ayirt edilemiyordu | DÜZELTİLDİ (POSIX `kill(pid,0)` + EPERM=canli/ESRCH=olu/diger=canli; Linux starttime token'i owner.txt'ye yazilir; yalniz iki token da okunup FARKLIysa devralma; desteklenmeyen platformda otomatik devralma kapali; kırmızı→yeşil, iki platform; ayrıntı §14.28) |
| SK19-10 | ORTA | `ReplLockAcquire` owner.txt yazimini try/except ile yutup yine de True donuyordu; kilit dizini elde edilip sahiplik kaniti yazilamazsa sahipsiz kilit sonsuza kadar kalabiliyor, kimligi olmayan kilit hicbir zaman guvenle devralinamiyordu | DÜZELTİLDİ (owner once `owner.txt.tmp`'ye yazilir, flush edilir, atomik rename ile `owner.txt` olur; herhangi bir adim basarisizsa acquire False + kilit dizini guvenle geri alinir/erisilemez ada tasinir; `.tmp` tek basina sahiplik sayilmaz; kırmızı→yeşil, iki platform; ayrıntı §14.29) |
| SK19-11 | YÜKSEK | Epoch disal fencing gibi sunuluyordu; oysa yalniz eski devirli gruplari reddediyordu. Bolunme sirasinda eski birincil yerel yazmaya devam edebiliyor, kanitsiz `PROMOTE` (ve `START ... PRIMARY`) sessizce ikinci birincil uretebiliyordu | DÜZELTİLDİ (kanit zorunlu `VdbReplPromoteFenced`, eski imza her zaman reddediyor, onay `<db>.repl/fence.log`'a yaziliyor, standby'yi `START` ile birincile cevirme reddediliyor; grup T split-brain'in kendiliginden iyilesmedigini kanitliyor; otomatik failover/HA iddiasi yok; ayrıntı §14.30) |
| SK19-12 | ORTA | `TVdbPageWal.Recover` icindeki yerel `AddTo`, her sayfa icin `pending`/`applied` dizisini bastan sona tarayip ayni sayfayi ariyordu; ayrica `+64`'luk buyume her adimda tum diziyi kopyaliyordu -> 100K sayfada O(N^2) (5.02 milyar karsilastirma, 71 s) | DÜZELTİLDİ (`PageNo -> dizi indeksi` acik adresleme hash'i + geometrik dizi buyumesi; ekleme sirasi ve "son imaj kazanir" davranisi aynen korunur; indeks her commit'te temizlenir; OOM'da kurtarma hicbir sayfa uygulamadan durur, tekrar denenebilir; kırmızı→yeşil, iki platform; ayrıntı §14.31) |
| SK15-01 | ORTA | `REFRESH MATERIALIZED VIEW CONCURRENTLY` sozdizimsel olarak kabul ediliyordu (`VDbParser.pas:4448-4452`, AST `Concurrently`) ama executor bayragi kullanmiyordu: view `ResetMaterializedView` + yeniden yukleme ile BLOKLAYARAK yenileniyordu. Komut "eszamanli" sozu verip baska davraniyordu (sessiz yanlis soz) | DÜZELTİLDİ (fail-closed `ecUnsupported`; `CONCURRENTLY` istenirse acik hata, veri degismez; `CONCURRENTLY` olmadan normal yenileme korunur; MATERIALIZED VIEW regresyon testi eklendi: CREATE/SELECT/REFRESH/CONCURRENTLY-red/veri-korunumu/yeniden-acilis/DROP; kırmızı→yeşil, iki platform; ayrıntı §14.32) |
| SK15-02 | ORTA | Vektor/HNSW (`VDbVector`), VECTOR SQL yuzyeyi, paralel isci havuzu (`VDbParallel`), tracing (`VDbTrace`) ve time-travel (`VDbTimeTravel`) kodda ve SQL yuzyeyinde vardi ama hicbir kapida gercek sonucla olculmuyordu; kanit zincirinin son halkasi (test) kopuktu. `AS OF SEQUENCE` yalniz v3 sayfa motorunda gercek gecmis uretir; v2 KV yolunda tablo yazimi WAL uretmedigi icin gecmis yoktur ve fail-closed olmaliydi — bu davranis da test edilmemisdi. | TEST EKLENDİ (`tests/skill15_evidence/skill15_evidence.lpr`, 89 kontrol: SE1 25 / SE2 7 / SE3 18 / SE4 20 / SE5 19). 5 kasitli mutasyonla kirmizi (80 PASS / 9 FAIL, iki platform, birebir ayni kontroller), restore sonrasi yesil (89/0, iki platform). Olculen sinirlar (KV WAL yok, HNSW esigi 512, export ag testi yok) dokumante edildi. Ayri karar gerekir: suite kalici kapi listesine eklenmedi (kapı sayıları sabit tutuluyor); ayrıntı §14.33 |
| SK15-03 | ORTA | SKILL15 denetimi "maliyet tabanli plan secimi yok" diyordu; gercekte `VDbCost` CBO'su hem `NarrowRows` icindeki gercek yurutme kararinda (6501-6517) hem `ExecExplain`'de vardi, ama hicbir kapida olculmuyordu. Gercek farklar: ANALYZE edilmemis tabloda maliyet karari yok; `TryIndexCount`/`TryIndexOrder` maliyete bakmaz (tasarim geregi); JOIN yurutme sirasi maliyete bakmaz (yalniz EXPLAIN metninde `VdbJoinOuterFirst`). | OLCULDU + DOKUMANTE EDILDI (§14.34; SE6 28 kontrol, suite 89 -> 117). Tek karar noktasi `VdbIndexIsSelective` mutasyonu iki platformda 112 PASS / 5 FAIL, restore sonrasi 117/0. Kod degisikligi yapilmadi: yurutmedeki scan secimi zaten CBO'lu; JOIN sirasi veri kaybi riski tasidigi icin ayri karar |
| SK15-04 | ORTA | G4 (job/schedule) ve G5 (event/pub-sub) gercekten yok (Parser/AST/Executor/Storage'da tek eslesme yok). Uygulamayi bloke eden olculen gercek: `VDbSql.pas`/`VDbExecutor.pas` icinde hicbir kilit yok (kilitler yalniz alt katmanlarda) — arka plan parcacigindan `TVSql.Exec` cagirmak yaris uretir. | KAPSAM OLCULDU, UYGULANMADI (§14.35; bilincli karar). Dogru sira: komut serilestirme noktasi -> kalici `jobs` tablosu + `SHOW JOBS` -> yalniz kuyruktan calisan zamanlayici -> sonra G5. Onerilen guvenli ilk dilim: zamanlayici yalniz bakim komutlari (ANALYZE/VACUUM/REINDEX/checkpoint/BACKUP) calistirsin; kullanici SQL'i ikinci adim |
| SK15-05 | ORTA | G4'un guvenli ilk dilimi YOKTU: kalici is defteri, `CREATE/DROP/ALTER JOB`, `SHOW JOBS` ve zamanlanmis bakim calistirma yolu. | UYGULANDI (§14.36): `VDbJobs.pas` (kalici defter + fail-closed komut siniri + `RunDue`), AST/Parser/Executor/TVTableDb yuzeyi. **Arka plan parcacigi YOK** (olculen kilit eksikligi nedeniyle); zamanlayici isbirlikli: host kendi thread'inden `RunDue` cagirir. SE7 39 kontrol (suite 172). Iki mutasyonla kirmizi 157/15 iki platformda birebir ayni, restore sonrasi 172/0; kapilar 11/11 + 9/9 |
| SK15-06 | ORTA | `EXPLAIN`'in JOIN bolumu **yurutulen stratejiyi yanlis anlatiyordu**: her join icin `Nested Loop Join` + iki `Seq Scan` yaziliyordu. Gercekte `MergeStep` (VDbExecutor.pas:9571-9830) ON'da kolon=kolon esitligi + sag kolonda PK/indeks varsa **indeksli nested loop**, esitlik var ama indeks yolu yoksa **hash join**, aksi halde klasik nested loop kullaniyor. Plan metni ile yurutme celisiyordu (sessiz yanlis soz; SK15-01 ile ayni sinif). | DUZELTILDI (§14.37): `ExecExplain` join bolumu `MergeStep` ile ayni kosullari degerlendirip gercek stratejiyi yazar (`Index Scan using <pk>` / `Index Scan on <t> (join key)` / `Hash Join (build: t)` / klasik `Nested Loop Join`); eski sahte "istatistige gore satir sirasi degistirme" kaldirildi. Veri yolu DEGISMEDI. SE8 14 kontrol + SE6'daki yanlis beklenti duzeltildi (suite 186). Kirmizi: strateji tespiti kapatildi -> 181/5 iki platformda birebir ayni; restore sonrasi 186/0; kapilar 11/11 + 9/9 |
| SK15-07 | ORTA | SK15-06 yalniz ILK join'i duzeltti; **coklu JOIN zinciri planda eksikti** (`sel.MoreJoins` tablolari hic yazilmiyordu, 3'lu join'de ucuncu tablo tamamen kayipti) ve **LEFT JOIN'de ilk adim yanlis etiketleniyordu** (`MergeStep` LEFT icin de indeks probe ederken plan klasik `Nested Loop Join` + iki `Seq Scan` diyordu). Ikisi de yurutme ile plan metninin celiskisi (SK15-01/06 ile ayni sinif). | DUZELTILDI (§14.38): `ExecExplain` join govdesi bastan yazildi; `JAccAppend`/`JClassify`/`JOnEq`/`JStepStrategy`/`AddSeq` yardimcilariyla `MergeStep` kurallari ADIM ADIM uygulanir. Zincir icin `step N: Index Scan using <t>_pkey` / `step N: Index Scan on <t> (join key)` / `step N: Hash Join (build: t)` / `step N: Seq Scan on <t>` yazilir; bilinmeyen sag tarafta `(method not reported)` (uydurma etiket yok). Ilk join bicimi geriye uyumlu korundu. Veri yolu DEGISMEDI. SE9 16 kontrol (suite 202). Kirmizi: `JStepStrategy` kapatildi -> 192/10 iki platformda birebir ayni; restore sonrasi 202/0; kapilar 11/11 + 9/9 |
| SK15-08 | ORTA | **G5 (event/pub-sub) hic yoktu** (§14.35): `PUBLISH` yok, `SUBSCRIBE` yok, istemciye olay teslimi yok. G5'in dogal teslimati (PgWire'a push) **soket katmaninda guvenli degildi**: `VDbPgWire.pas`'ta baska thread'den sokete yazmayi koruyan kilit yok. | UYGULANDI (§14.39): kalici olay gunlugu + abonelik imleci (poll). Yeni birim `VDbEvents.pas` (`vdb_events.log` + `vdb_subs.txt`, `.tmp`/`.bak` + rename, fail-closed sinir kontrolleri, retansiyon dolunca REDDET, `Cursor >= nextSeq` reddi). SQL yuzeyi: `PUBLISH <kanal> [, '<payload>']`, `SUBSCRIBE <ad> TO <kanal>`, `UNSUBSCRIBE <ad>`, `POLL EVENTS FROM <ad> [LIMIT n]`, `SHOW SUBSCRIPTIONS`. Teslim sozlesmesi **en az bir kez**, abonelik oncesi olay teslim EDILMEZ. SE10 32 kontrol (suite 234). Kirmizi: gecmis teslim + kanal filtresi kapatildi -> 228/6 iki platformda birebir ayni; restore sonrasi 234/0; kapilar 11/11 + 9/9. **Push YOK** (bilincli), es zamanli yazar kilidi YOK |
| SK15-09 | ORTA | **ANALYZE edilmemis tabloda maliyet karari YOKTU**: `NarrowRows`'daki indeks reddi yalniz `GetTableStats` basarili oldugunda calisiyordu; istatistiksiz tabloda WHERE'te indeksli kolon gorulunce indeks kosulsuz seciliyordu. Olcum (20.000 satir, ANALYZE yok): `WHERE v >= 0` indeksle **3421 ms**, tam tarama **16 ms** (~214 kat). EXPLAIN de ayni yonde yanlis yaziyordu. | DUZELTILDI (§14.40): istatistiksiz yol artik **gercek sayilarla** karar verir (`NoStatsIndexSelective`: indeksin gercek girdi sayisi + dilimin gercek satir sayisi -> `VdbIndexIsSelective`; partial/ifade indekste karar YOK, fail-safe). EXPLAIN, yurutmenin **kendi** kararini `FPlanProbe` sondasiyla alir (ikinci kopya mantik yok). Olcum sonrasi genis aralik **46 ms**; dar aralik indekste kaldi. SE11 16 kontrol (suite 250). Kirmizi `Exit(True)` -> 246/4 iki platformda birebir ayni; restore sonrasi 250/0; kapilar 11/11 + 9/9 |
| SK15-10 | ORTA | **JOIN yolu maliyete bakmiyordu**: esitlikli JOIN'de sag tarafta PK/indeks varsa yurutme kosulsuz indeks probe ediyordu (uc yolda da maliyet karsilastirmasi yoktu; `HashOK` kosulu `JoinIdxCol2 < 0` oldugu icin indeks varken hash hic secilemiyordu). Olcum (5000x5000, ayni 50.000 satir sonuc): indeks **7203 ms**, hash **15-31 ms** (~480 kat); 1000x20000'de 547 vs 31 ms; yalniz 1 satirlik dis tarafta indeks basabas. | DUZELTILDI (§14.41): `VDbCost`'a olculmus sabitler (`VDB_C_JOIN_PROBE=960`, `VDB_C_JOIN_FETCH=96`, `VDB_JOIN_HASH_MAX_ROWS=200000`) + `VdbJoinPrefersHash`; `JoinRowCountViaIdx` gercek satir sayisi okur (PK dahil, tahmin yok). `TryJoinAgg`/`TryStreamJoin`/`MergeStep` ayni karari kullanir; `JStepStrategy` ile EXPLAIN de ayni karari yazar (plan == yurutme). SE12 12 kontrol, SE6/SE8/SE9 plan beklentileri guncellendi (suite 262). Kirmizi `VdbJoinPrefersHash` kapatildi -> 246/16 iki platformda birebir ayni (EXPLAIN ANALYZE ayrintisinda indeks 5188/454 ms); restore sonrasi 262/0; kapilar 11/11 + 9/9 |
| SK15-11 | ORTA | **Coklu JOIN'de adim sirasi maliyete bakmiyordu**: adimlar yazim sirasinda yurutuluyordu ve ara sonuc sisiyordu. Olcum (`build/s9/probe11b`, 50000x50000, anahtar basina 1000 eslesme): `bigA JOIN bigB JOIN tiny` -> **`EVDbException: JOIN sonucu cok buyuk (2M sinir)`** (ara sonuc 50M satir, kullanilamaz); `bigA JOIN tiny JOIN bigB` -> 1.000.000 satir, 344 ms. Ayni sorgu, ayni sonuc; yalniz yazim sirasi. Yani bu yalniz yavaslik degil **kullanilabilirlik** kusuru. | DUZELTILDI (§14.42): yeni `ReorderJoinSteps` (acgozlu: ON kosulu birikmis tablolara bagli olan adaylardan GERCEK satir sayisi en kucuk olani once; `JoinRowCountViaIdx` indeks yoksa `Kv.TryGetTableRowCount`/`CountTable` yedegi). `ExecJoinScan` ve `ExecExplain` ayni sirayi kullanir (plan == yurutme). Fail-safe: tum join'ler INNER + nitelikli ON + `SELECT *` yok + USING/NATURAL/LATERAL/CTE/view/RLS yok; aksi halde yazilan sira korunur. SE13 12 kontrol (suite 274). Kirmizi `ReorderJoinSteps` kapatildi -> iki platformda birebir ayni 271/3; restore sonrasi 274/0; kapilar 11/11 + 9/9 |
| SK15-12 | ORTA | **`ADVISE <select>` belgede var, kodda YOKTU**: parser `ADVISE` cumlesini hic okumuyordu (`ParseAdmin` icinde kosulsuz `Exit(TSqlAdminStmt.Create(admAdvise))`), yani `ADVISE SELECT ...` "anlasilamayan ek" hatasi veriyordu. `ExecAdvise` de yalniz depolama/gunluk/replikasyon/onbellek gibi **genel** olgulari listeliyordu; sorguya ozel plan/indeks/istatistik onerisi uretmiyordu. | UYGULANDI (§14.43): `TSqlAdminStmt.AdviseSelect` (+ `Destroy`) ve parser'da `ADVISE [SELECT ...]` (yalniz SELECT kabul edilir, cumle **YURUTULMEZ**). `ExecAdvise` artik `ExecExplain`'in **ayni** plan metnini `plan` satirlari olarak verir (plan == yurutme), tablo basina istatistik onerisi (`ANALYZE <t>`) ve WHERE esitlik/aralik predikatindaki indekssiz kolon icin en fazla 3 `CREATE INDEX` onerisi uretir; nitelik belirsizse oneri yok. SE14 15 kontrol (suite 289). Kirmizi `AdviseQuery` kapatildi -> iki platformda birebir ayni 282/7; restore sonrasi 289/0; kapilar 11/11 + 9/9 |
| SK15-13 | ORTA | **ADVISE coklu JOIN'de sessizce eksikti**: `AdviseQuery` yalniz `FromTable` ve `Join.Table` icin `AdviseTable` cagiriyordu; **`MoreJoins` zincirindeki tablolar hic degerlendirilmiyordu** (3 tablolu sordugunda ucuncu tablo hakkinda tek satir yok) ve **join anahtarlarinin indeks durumu hic konusulmuyordu**. Yani SK15-12'nin yeni ozelligi kendi kapsaminda yanlis/eksik bilgi uretiyordu. | DUZELTILDI (§14.44): `MoreJoins` dongusu eklendi (her sag tablo icin istatistik + WHERE onerisi) ve yeni `ConsiderJoinKey` ON'daki `sag.kolon = ...` esitligi icin PK/indeks durumunu raporlar. Join onerisi **bilerek "CREATE INDEX" demez**: maliyet karsilastirmasi (SK15-10) cogu zaman hash'i sectigi icin yalniz "indeks tek basina yol degistirmez" der. SE15 15 kontrol (suite 304). Kirmizi `ConsiderJoinKey` + MoreJoins dongusu kapatildi -> iki platformda birebir ayni 298/6; restore sonrasi 304/0; kapilar 11/11 + 9/9 |
| SK15-14 | DUSUK | **Kapanis bosluklari**: belge `EXPLAIN FORMAT XML/YAML` ve `SHOW BUFFERPOOL`/`SHOW IMPROVEMENTS` adlarini aniyordu, kod yalniz `FORMAT JSON` ve `SHOW STATS`/`ADVISE` sunuyordu. Yeni davranis/olcum gerekmiyordu; eksik olan adlarin **ayni veriye** baglanmasiydi. | UYGULANDI (§14.45): `TSqlExplainFormat = (efText, efJson, efXml, efYaml)`; XML/YAML/JSON **ayni plan satirlarini verbatim** tasir (`format:"vdb-explain-1"`, dugum agaci yok). `SHOW BUFFERPOOL` = `SHOW STATS`in `cache_*`/`page_flush_*` alt kumesi (ayni `GetCacheStats`); motor desteklemiyorsa uydurma sifir yerine `ecUnsupported`. `SHOW IMPROVEMENTS` = `ADVISE` (yeni komut yok). SE16 28 kontrol (suite 332); `sql_features` SF10 eski "XML hata" beklentisi yeni sozlesmeye guncellendi (102 -> 105). Kirmizi XML/YAML dallari JSON'a yonlendirildi -> iki platformda birebir ayni 320/12; restore sonrasi 332/0; kapilar 11/11 + 9/9 |

---

## 2. R-01 - Replikasyon kimlik dogrulamasi ve TLS yok (P1)

**Dosya/satir**
- `VDbNet.pas:251-254` - `VdbTcpListen(APort)` -> `VdbTcpListen('0.0.0.0', APort, ABacklog)`
- `VDbReplication.pas:966` - `FListen := VdbTcpListen(FPort)` (host parametresi yok)
- `VDbReplication.pas:1046-1085` - `ServeClient` el sikismasi

**Kanit**
El sikismasi yalniz uc alan tasir: `NETR_MAGIC` (4 bayt), `NETR_PROTO`
(U32), `FSlotName` (string). Yanit: magic + proto + status. `st <>
NETR_STATUS_OK` ise "slot reddedildi". Parola, sertifika, challenge veya
HMAC adimi **yoktur**. `VDbReplication.pas` icinde `tls|ssl|password|
parola|auth|certificate|secret|challenge` aramasi yalniz slot/LSN
kelimelerine denk gelir.

**Etki**
Slot adini bilen ve porta erisebilen herkes tum WAL akisini okuyabilir.
Dinleyici `0.0.0.0` oldugu icin bu, varsayilan olarak tum arayuzler
demektir. WAL akisi satir verisinin tamamini icerir.

**Cozum onerisi**
1. Slot bazli paylasilan sir (en az 32 bayt) + HMAC-SHA256 challenge/response;
   karsilastirma sabit zamanli.
2. Istege bagli TLS (mevcut `VDbCrypto` altyapisi uzerinden) ve
   `RequireTls` bayragi; varsayilan dinleyici adresi `127.0.0.1`.
3. Yapilandirilmamis sirla uzak dinleme reddedilsin (fail-closed).

**Test**
Negatif kontrol sart: sirsiz istemci reddedilmeli, yanlis sir
reddedilmeli, dogru sir kabul edilmeli; hicbiri `NETR_STATUS_OK` ile
karismamali.

### 2.1 Durum: KISMEN DUZELTILDI (2 Aralik 2026)

**Once negatif kontrol yazildi ve KIRMIZI oldu** (`tests/repl_security`):
```
FAIL sec1_sir_kanitlanmadan_reddedildi - yanit status=0 (0=OK kabul edildi)
FAIL sec4_akis_baslamadi - reddedilen istemciye akis mesaji geldi (tur=2)
FAIL sec5_dinleme_loopback - loopback disi adres (172.27.80.1) KABUL edildi
SONUC: 4 PASS, 3 FAIL, 2 NOTRUN
```
Bu uc satir, uc ayri iddianin canli kanitidir: sirsiz istemci kabul
ediliyordu, akis (heartbeat) geliyordu ve LAN adresi dinleniyordu.

**Duzeltme (`VDbReplication.pas`)**
- Protokol v2: `NETR_PROTO = 2`, `NETR_CHALLENGE_LEN = 32`,
  `NETR_STATUS_BADAUTH = 2`.
- `SetReplicationAuthSecret` / `GetReplicationAuthSecret`; `REPL_MIN_SECRET_LEN = 16`.
- El sikismasi: MAGIC -> proto -> slot -> **32 bayt rastgele challenge
  (`VDbCryptRandom`)** -> istemci `HMAC-SHA256(secret, challenge||slot)` ->
  sunucu sabit zamanli karsilastirma (`ReplConstTimeEq`) -> status.
- `ServeClient`: v1 istemci, sirsiz slot, bozuk MAC -> `BADAUTH`; hicbir
  durumda akis baslamaz.
- Dinleme: `VdbResolveListenHost(FListenHost, True, err)` - trust modu
  yalniz loopback; varsayilan `127.0.0.1`. Uzak dinleme acikca istenir.
- Fail-closed: sir tanimli degilse `StartTcpSender` hic baslamaz.

**Sonuc: 18 PASS / 0 FAIL / 0 NOTRUN**
```
PASS sec1_sir_kanitlanmadan_reddedildi - status=2
PASS sec4_akis_baslamadi
PASS sec2_yanlis_sir_reddedildi - status=2
PASS sec3_dogru_sir_kabul - status=0
PASS sec5_dinleme_loopback - 172.27.80.1 reddedildi, 127.0.0.1 kabul
PASS sec6_akis_uygulandi - applied=1        (fonksiyonel: gercek akis)
PASS sec6_veri_kopyalandi - standby satir=5
PASS sec6_hata_yok - alici=[] gonderici=[]
```

`sec6` ayrica protokol degisikliginin gercek primary->standby akisini
bozmadigini kanitlar: WAL segmenti gonderildi, alindi, uygulandi ve
standby'de 5/5 satir gorundu.

**Acik kalan:** TLS/sifreli tasima (madde 2) yapilmadi. Bugun tasima
duz TCP'dir; kimlik dogrulama vardir, gizlilik yoktur. Bu yuzden durum
"kismen duzeltildi" olarak isaretlenmistir. Teslim edilen koruma:
yetkisiz okuma engellendi, ag dinleme kisitlandi.

---

## 3. R-02 - Replikasyon mesaj siniri ve bellek (P1)

**Dosya/satir**
- `VDbReplication.pas:1109` - `if dataLen > $40000000 then ... 'segment boyut siniri asildi'`
- `VDbReplication.pas:1114` - `SetLength(data, Integer(dataLen))`
- `VDbReplication.pas:1116` - `VdbRecvAll`
- `VDbReplication.pas:905` - gonderici `SetLength(data, fs.Size)` (tum segment RAM'de)

**Kanit**
Sinir kontrolu tahsisten **once** yapiliyor (dogru sira), ama esik
1 GiB'dir. Yani tek bir kotu niyetli veya bozuk mesaj, alicida 1 GiB'a
kadar tek parca tahsis ettirebilir. Gonderici de segmentin tamamini
bellege alir.

**Etki**
Bellek tukenmesi (DoS); buyuk segmentlerde alici ve gonderici tarafinda
eszamanli yuksek RSS.

**Cozum onerisi**
1. Esigi segment boyutuyla sinirla (`wal_segment_size`), sabit bir ust
   sinirla (orn. 16 MiB) ve yapilandirilabilir yap.
2. Alici ve gonderici akisli (chunked) okuma/yazmaya gecsin; segment
   bellege butun alinmasin.
3. Sinir asimi ayri bir durum koduyla raporlansin (protokol hatasi ile
   karismasin).

**Test**
Sinir-1 / sinir / sinir+1 mesajlari; bellek tepesi olcumu.

---

## 4. R-03 - Slot dosyasi atomik degil (P2)

**Dosya/satir**
- `VDbReplication.pas:766-793` - `SlotFileUpdate`

**Kanit**
`lines.LoadFromFile(AFile)` -> satir guncelle/ekle -> `lines.SaveToFile(AFile)`.
Temp dosya, fsync, rename veya dosya kilidi yok. Cagri yerleri: alicida
`slot.Active := True` sonrasi; gondericide **her ACK'te** (`~946-947`).

**Etki**
Yazma sirasinda cokme veya iki surecin eszamanli guncellemesi slot
dosyasini yarim/karisik birakabilir. Bu dosya `restart_lsn` tasidigi icin
bozulma WAL'in gereksiz yere yeniden gonderilmesine veya - daha kotusu -
erken kirpilmasina yol acabilir.

**Olumlu not:** ACK kirpma korumasi vardir (`~944`: `if ackLsn >
UInt64(n) then ackLsn := UInt64(n)`, P-185). Yani "olmayan LSN'i
kaydetme" riski kapatilmis; kalan risk atomiklik.

**Cozum onerisi**
Temp dosyaya yaz -> flush + fsync -> `MoveFileEx(MOVEFILE_REPLACE_EXISTING)`
ile rename; guncellemeyi surec ici kilit altinda yap. Bozuk/eski dosya
acilista reddedilsin (magic + surum + saglama).

**Test**
Yazma ortasinda surec oldurme (crash injection) -> acilista dosya ya eski
ya yeni haliyle okunmali; yarim satir kabul edilmemeli.

---

## 5. R-04 - Genisletilmis protokolde parametreli DML yok (P2)

**Dosya/satir**
- `VDbPgWire.pas:2635` Parse, `2694` Bind, `2832` Describe, `2891` Execute,
  `3002` Sync - hepsi mevcut
- `VDbPgWire.pas:2450-2477` - `ExecutePortal` -> `FSql.OpenCursor(P.Sql, ...)`
- `VDbSql.pas:3671` - `'OpenCursor yalniz SELECT kabul eder'`

**Kanit**
Bind'de parametre formati, NULL maskesi (`paramsNull`), OID varsayimi,
portal yasam dongusu ve `maxRows`/`PortalSuspended` gercekten uygulanmis.
Ancak Execute yolu `OpenCursor`'a gidiyor ve `OpenCursor` SELECT disinda
istisna firlatiyor. Dolayisiyla parametreli `INSERT/UPDATE/DELETE`
genisletilmis protokol uzerinden **calismiyor**.

**Etki**
PostgreSQL suruculeri (psycopg, asyncpg, Npgsql, JDBC) varsayilan olarak
genisletilmis protokol kullanir. Bu yuzden "PostgreSQL uyumlu" iddiasi
pratikte yalniz okuma icin gecerlidir; yazma yapan her surucu hata alir.

**Cozum onerisi**
`ExecutePortal`'da DML'i ayir: `OpenCursor` yerine parametreli
`ExecParams` yoluna git; `CommandComplete` etiketi ve etkilenen satir
sayisi uret. `Describe` icin gercek satir tanimi dondur (su an portal
tanimi sinirli).

**Test**
Gercek surucu matrisi kapisi (`pg_client_matrix`) bu senaryoyu icermeli:
parametreli INSERT -> SELECT ile dogrula -> parametreli UPDATE -> DELETE.
Su an bu kapi ortam nedeniyle SKIP.

---

## 6. R-05 - `ROLLBACK` maliyeti O(N log N) (P2, olculdu)

**Bu raporun en somut performans bulgusu.**

**Dosya/satir**
- `VDbTable.pas:8075` - `TVTableDb.AbortBatch`
- `VDbTable.pas:10269` - `TVTableDb.BuildOneIndex`
- `VDbTable.pas:10292` - `BuildIdxEntries` (tam tarama) + `SortIdxEntries*`
- `VDbSql.pas:1847-1849` - tasarim notu: "ROLLBACK'te TVTableDb.AbortBatch
  indeksleri veriden yeniden kurar."

**Kanit (kaynak)**
`AbortBatch` govdesi sonunda su dongu vardir:

```pascal
for kv in FTables do
  for j := 0 to High(kv.Value.Idx) do
    if not kv.Value.Idx[j].Invalid then
      BuildOneIndex(kv.Value, j);
```

`BuildOneIndex` once `BuildIdxEntries` ile **tum tabloyu tarar**, sonra
girdileri siralar. Yani tek bir `ROLLBACK`, veritabanindaki her tablonun
her indeksini sifirdan kurar. Koddaki gerekce yorumu aynen sudur:
"abort nadir, maliyet onemsiz".

**Kanit (olcum - bu incelemede yapildi)**
Komut: `bench_scale build/rb05 5000,20000,80000` (50 tekrar, ayni makine).
Sureler `p50_us` (mikrosaniye):

| Satir | 5.000 | 20.000 | 80.000 |
|---|---:|---:|---:|
| `tx_commit` (VDB) | 6.807 | 6.892 | 8.265 |
| `tx_rollback` (VDB) | 52.719 | 186.077 | **3.707.840** |
| `tx_rollback` (SQLite) | 10 | 11 | 11 |
| **VDB ic oran** (rollback/commit) | **7,7x** | **27x** | **449x** |

`tx_commit` boyutla neredeyse sabit kaliyor (6,8 -> 8,3 ms). `tx_rollback`
ise 5k -> 20k arasi 3,5x, 20k -> 80k arasi **19,9x** buyuyor. Commit sabit
kalirken rollback'in bu sekilde buyumesi, ek maliyetin **yalniz iptal
yolunda** oldugunu ve boyutla arttigini kanitlar. Bu, motorlar arasi
karsilastirmaya hic ihtiyac birakmayan bir kanittir.

**Dokumandaki iddianin durumu**
Dokuman "3,99 s / 10,92 us ~ 365.439x" diyor. Benim olcumum 80k satirda
**3,71 s** ve **337.076x** veriyor; 100k satirda 3,99 s'e ulasmasi
beklenir. Yani **iddia sayisal olarak gercektir** ve yeniden uretilmistir.

Ancak orani oldugu gibi kullanmak yanilticidir: olcumde
`PROFILE_MATCH=no` cikti (VDB `DurableOnFlush=1`, SQLite
`synchronous=NORMAL`). Bu fark `tx_commit` icin anlamlidir, 3,7 s'i
aciklayamaz. Bu yuzden dogru ifade **oran degil, motor ici asimetridir**:
ayni motorda commit 8 ms, rollback 3,7 s.

**Etki**
- Savepoint/rollback yogun uygulamalarda (ORM hata yollari, `try/except`
  ile geri alma) her iptal saniyeler surer.
- Hata yolu yavasladigi icin kilit tutma suresi uzar; eszamanli yazarlar
  busy ile reddedilir. Yani bu bir performans bulgusu oldugu kadar bir
  **canlilik** riskidir.
- `FUnusable` (SKILL11A) devreye girdiginde de ayni yol kullanilir.

**Cozum onerisi**
Iptal, indeksi yeniden kurmak yerine **yalniz iptal edilen degisiklikleri
geri almalidir**:
1. Batch sirasinda indeks girdileri icin bir geri alma gunlugu tut
   (eklenen anahtarlar, silinen anahtarlar, degisen anahtarlar).
2. `AbortBatch`'te bu gunlugu tersine uygula; `BuildOneIndex` cagirma.
3. Yeniden kurma yalniz (a) indeks `Invalid` ise, (b) CONCURRENTLY
   iptalinde, (c) sema geri yuklemesinde kalsin.
4. Gerekirse "kirli indeks" isareti + tembel yeniden kurma.

**Test**
- Regresyon: `failed_delete_consistency` (56 kontrol) ve `serializable_tx`
  ayni kalmali.
- Yeni esik: `tx_rollback` p50, ayni boyutta `tx_commit` p50'nin
  **20 katini** gecmemeli (bugun 449x). Bu esik bir *kabul kriteridir*,
  mevcut davranisi mesrulastirmaz.
- Dogruluk: iptal sonrasi indeks ile tam tarama ayni sonucu vermeli
  (indeksli SELECT = indekssiz SELECT), 1000 dongu.

---

## 7. R-06 - Platform matrisi (P2)

**Dosya/satir**
- `.github/workflows/ci.yml:38` - `os: [ubuntu-latest, windows-latest]`
- `.github/workflows/ci.yml:6-7` - yorum

**Kanit**
CI yalniz `ubuntu-latest` (x86_64) ve `windows-latest` (**i386**) uzerinde
kosuyor. macOS ve ARM64 yok.

**Dokumandaki hata**
Dokuman "windows x86_64" diyor. Gercek: **i386**. 64 bit Windows'ta
derleme/test yapilmiyor; bu, `Int64`/hizalama/`SizeOf(Pointer)` varsayimlari
icin gercek bir kor nokta.

**Cozum onerisi**
`windows-latest` matrisine 64 bit hedef ekle; macOS ve ARM64 (en az derleme)
ekle. Kapilar platform etiketli raporlansin.

---

## 8. R-07 - TCP SQL disa acilma (P2)

**Dosya/satir**
- `VDbSqlServer.pas:559-560` - `FBindHost := '127.0.0.1'; FAllowInsecureRemote := False;`
- `VDbSqlServer.pas:742-749` - `ExposureError`; `if FAllowInsecureRemote then Exit;`

**Kanit**
Varsayilan guvenli (loopback + bayrak kapali). Ancak tek bir bayrak
(`AllowInsecureRemote=True`) kimlik dogrulamasiz dinlemeyi aciyor.

**Etki**
Yapilandirma hatasi veya "hizli test" aliskanligi dogrudan acik bir SQL
portuna donusur. Uyari metni var ama zorunlu bir bariyer yok.

**Cozum onerisi**
Bu bayragi kaldir; yerine kimlik dogrulama zorunlu olsun. Kimlik
dogrulama yoksa uzak baglanti hic acilmasin. En azindan bayrak
kullanildiginda surec baslangicinda kalici uyari + denetim kaydi yazilsin.

---

## 9. R-11 / R-12 / R-13 - Olculen ek performans bulgulari (P2)

Hepsi ayni olcumden (`build/rb05/bench_scale.csv`), `p50_us`:

| Faz | 5.000 VDB | 80.000 VDB | 80.000 SQLite | Oran |
|---|---:|---:|---:|---:|
| `join` | 639.008 | 15.960.798 | 4.327 | ~3.690x |
| `update` (`WHERE grp=2`) | 141.374 | 4.228.873 | 10.803 | ~391x |
| `index_composite` | 33.757 | 3.506.072 | 30.628 | ~114x |
| `range_scan` | 2.312 | 42.019 | 45 | ~934x |
| `bulk_insert` | 407.309 | 7.396.764 | 46.017 | ~161x |

**Yorum (durust sinir)**
- `join` ic ice dongu gibi davraniyor: 4x boyut artisinda ~6,5x sure.
  Hash join veya indeksli ic dongu yok.
- `update`/`range_scan` indekssiz kolonda tam tarama yapiyor; `grp`
  kolonunda indeks yok (olcum semasinda). Bu bir *sema* etkisi olabilir,
  motor hatasi olmayabilir - bu yuzden **INCELENMELI** olarak isaretliyorum
  ve indeksli varyantla tekrar olculmesi gerekir.
- `bulk_insert` ve `index_composite` farki buyuk olcude profil farkindan
  (`DurableOnFlush=1` vs `NORMAL`) besleniyor olabilir; yine de 160x
  tamamen bununla aciklanamaz.
- `point_lookup` (118 -> 192 us), `order_by`, `scan`, `distinct`,
  `result_stream`, `delete` makul aralikta. Motorun tamami yavas degil;
  sorun belirli yollarda.

Bu uc bulgu **R-05 kadar kesin degildir**; Stage E'de ayri olcum ister.

---

## 10. INCELENMELI kalanlar

| ID | Konu | Neden bakilmadi |
|---|---|---|
| R-08 | Buyuk birimlerin modulerligi (`VDbSql.pas` 170 KB, `VDbTable.pas` cok buyuk) | Dosya bazli olcum yapilmadi |
| R-09 | `ORDER BY` NULL maskesi iddiasi | Kod yolu okunmadi |
| R-10 | `COPY` yalniz CSV odakli iddiasi | Kod yolu okunmadi |
| - | Bolum 4 derin dogrulama (WAL/commit, txn, heap/freelist, backup/PITR) | Bu tur kapsam disi |

Bunlar PASS sayilmaz; **INCELENMELI** olarak acik kalir.

---

## 10.1 R-14 - v3 backend yolunda SQL ile TCP replikasyon calismiyor (P2)

**Dosya/satir**
- `VDbTable.pas:6250` - `TVTableDb.CreateBackend`: `FKv := nil;`
- `VDbTable.pas:1160` - `property Kv: TVDb read FKv`
- `VDbExecutor.pas:25367` - `StartTcpSender(FT.Kv, ...)`

**Kanit**
`CreateBackend` yolunda `FKv` acikca nil yapiliyor, yalniz `FKvB`
ataniyor. Bu yuzden `StartTcpSender(FT.Kv, ...)` her zaman `'motor yok'`
hatasi verir. Bu, R-01 kapisi yazilirken kesfedildi: test `GTb.Kv` ile
`StartTcpSender` cagirdiginda defalarca `'motor yok'` aldi ve cekirdek
yola (`TVDb.Create` + `TVTableDb.Create`) gecmek zorunda kaldi.

**Etki**
v3 backend kullanan bir uygulama, SQL ile `START REPLICATION PRIMARY
TCP PORT ...` verdiginde calismaz. Replikasyon yalniz cekirdek `TVDb`
uzerinden kurulabilir. Bu, arayuz kullanicisi icin gorunmez bir
yetersizliktir.

**Durum**
DOGRULANDI, **duzeltilmedi**. R-01 kapisi cekirdek yolu kullanarak
kimlik dogrulamayi dogruluyor; R-14 ayri bir is olarak acik.

---

## 11. Test sayimi (bu tur)

### 11.1 Ilk inceleme turu (olcum)

| Kategori | Sayi |
|---|---|
| Kosulan kapi | 0 |
| Kosulan bench | 1 (`bench_scale`, 3 boyut, 50 tekrar) |
| PASS | 1 (bench kendi icinde 28 PASS, 0 FAIL) |
| FAIL | 0 |
| SKIP | 0 |
| NOT-RUN | 73 kapi + replikasyon/pgwire canli testleri |

### 11.2 R-01 duzeltmesi sonrasi (guncel)

Komut: `tests/run_gates.sh build/gates11h`.
Sonuc: **KOSAN KAPI: 74, SONUC: PASS, 0 FAIL.**

| Kategori | Sayi |
|---|---|
| Kosulan kapi | 74 |
| PASS | 70 |
| SKIP | 4 |
| FAIL | **0** |
| NOT-RUN | 0 (kapi duzeyinde) |

SKIP listesi (hicbiri PASS sayilmadi):
- `pg_client_matrix` - gercek istemci yok,
  gerekce `build/gates11h/pg_client_matrix/SKIP_REASON.txt`
- `fixtures_openssl` - `VDB_CRYPTO_DLL` yok
- `selftest_openssl` - `VDB_CRYPTO_DLL` yok
- `tls_client` - ayni neden

Ayrica `network_limits` kapisi icinde 4 kontrol SKIP
(97 PASS / 0 FAIL / 4 SKIP).

Yeni kapi: `repl_security` - **18 PASS / 0 FAIL / 0 NOTRUN**.

Bu, SKILL11/11A'daki 73 kapinin uzerine R-01 kapisinin eklenmesidir.
Onceki commit'lerin PASS sonucu da bu kosuyla bagimsiz olarak
dogrulanmis oldu.

---

## 12. Cozulemeyen riskler / acik noktalar

1. **Profil esitsizligi.** Olcumde VDB tam dayaniklilikta, SQLite
   `NORMAL`. Bu yuzden motorlar arasi oranlar **iddia olarak
   kullanilmamalidir**. Motor ici asimetri (commit vs rollback) bu
   kisittan etkilenmez ve asil kanit odur.
2. **Tek makine, tek dosya sistemi.** Olcumler yerel NTFS uzerinde.
3. **Replikasyon tasimasi sifresizdir.** R-01'in kimlik dogrulama ve
   dinleme kismi kapatildi; TLS yapilmadi. Duz TCP uzerinde trafik
   dinlenebilir (gizlilik yok), sadece yetkisiz *okuma* engellendi.
4. **R-14 acik.** v3 backend yolunda SQL ile TCP replikasyon baslatma
   calismiyor (`TVTableDb.CreateBackend` `FKv := nil`). Testler cekirdek
   yolu kullandi; SQL yolu duzeltilmedi.
5. **pg wire ve COPY/ORDER BY bulgulari statik okumaya dayanir**; canli
   surucu matrisi SKIP.

---

## 13. Ikinci tur - cekirdek motor hata avi (2 Aralik 2026)

### 13.0 Kapsam, yontem ve durust sinir

**Hedef:** cekirdek motor (WAL/checkpoint, sayfa/heap/btree, txn/kilit,
backend, SQL yurutucu, parser/AST, disk indeks, changelog). pgwire, parquet,
arrow, json, crypto/TLS, replikasyon, client, console, metrics bu turda
kapsam disi.

**Yontem:** 53 bagimsiz inceleme birimi + her bulgu icin celistirme gecisi
(workflow `core-engine-bug-hunt`, runId `wf_mOQ7yBf1lb1FQFQt`).

**Gerceklesen (durust kayit):** 53 birimden **yalniz 3'u tamamlandi**
(`exec02`, `exec05`, `exec07`; VDbExecutor 2701-18900 arasi). 14 birim
"Gunluk token limitiniz asildi" hatasiyla dustu, 36 birim hic baslamadi;
kosu `workflow.stop` ile durduruldu. **Bu kosu PASS sayilmaz.** Kalan 47
birim Bolum 13.15'te **INCELENMEDI** olarak listelenmistir.

**Kanit yontemi:** Bulgular `build/s9/proof_rel.lpr` adli gecici programa
(commit edilmez) yazilan yeniden uretimlerle **calistirilarak** dogrulandi.
Ilk kosu (R-24 eklendikten sonra, hicbir duzeltme yokken):

```
SONUC pass=10 fail=15
```

15 FAIL satiri **11 ayri bulguya** karsilik gelir: R-15, R-16 (2 olcum),
R-17, R-18 (2 olcum), R-19, R-20 (`R25` etiketiyle), R-21, R-22 (2 olcum:
RLS atlama + sessiz no-op), R-23, R-24 (2 olcum: yetki atlama + satirin
gercekten yazilmasi), R-26. Ayrica R-25 iddiasi bu kosuda **reddedildi**
(PASS) ve yerine R-27 bulundu.

Duzeltmelerden sonraki son kosu:

```
SONUC pass=25 fail=0      (RC=0)
```

25 kontrolun tamami PASS. R-15, R-16, R-17, R-18, R-19, R-20, R-21, R-22,
R-23, R-24 ve R-26 icin her bulgunun kendi negatif kontrolu kirmizidan
yesile dondu; R-25 (reddedilen iddia) ve pozitif kontroller de PASS kaldi.

**Onemli kayit - bayat derleme yanilgisi:** Ara bir kosuda `pass=17 fail=8`
goruldu ve R-18/R-19/R-20/R-22 duzeltmelerinin etkisiz oldugu sanildi. Ayni
kaynak yeniden derlenip kosuldugunda `pass=23 fail=2` verdi: onceki kosu
duzeltmelerin son hali derlenmeden alinmis bir ikili dosyaydi. Bu nedenle
"duzeltme ise yaramadi" sonucuna varmadan once **derlemenin gercekten
guncel oldugu** dogrulanmalidir. Bu dort bulgu icin ek kod degisikligi
gerekmedi.

Tam cikti: `build/s9/proof_rel.out`. Bu dosya build ciktisidir, commit
edilmez. Program `TVDbBackendV3.Create` + `TVTableDb.CreateBackend` +
`Tb.Open` + `TVSql.Create` kullanir; yani v3 backend yolu uzerinden
calisir.

**Arsiv/PITR kaniti (R-28, `VDbCore.pas`):** ayni programa `CaseArchive`
(parametre `a`) eklendi; `TVDb.Create` + `Open` + `WALEnabled := True` +
`SetArchiveDir` + 3 Put + `MaybeRotateWal(True)` ile uretilen segment
`ApplyWalSegmentFile` ile ikinci bir veritabanina uygulaniyor. Kontrol:
`R28 arsiv segment boyut=117 bayt, uygulanan=3 once=4 sonra=4` - **PASS**.
Duzeltme oncesi ayni olcum `once=4 sonra=1` idi (uygulanan 3 kayit, yeniden
acilista kirpildi). Toplam kontrol sayisi bu eklemeyle 27 oldu
(`SONUC pass=27 fail=0`).

**Tam kapi paketi (duzeltmelerden sonra):** `./tests/run_gates.sh
build/gates_r1` -> **74 kosan kapi, `SONUC: PASS`, 0 FAIL, RC=0**
(`build/s9/gates_r1.log`); 4 SKIP (`pg_client_matrix`, `fixtures_openssl`,
`selftest_openssl`, `tls_client`) ortam geregi (gercek pg istemcisi /
`VDB_CRYPTO_DLL` yok). Duzeltmeler regresyon yaratmadi.

Etiketler:
- **CALISTIRILARAK DOGRULANDI** - yeniden uretim calistirildi, beklenen ile
  gercek farkli cikti.
- **STATIK** - kod okundu, mekanizma acik; ancak yeniden uretim
  calistirilmadi. Duzeltmeden once testle kanitlanmalidir.

Bu turda motor dosyalari **degistirildi**: asagidaki bulgular icin duzeltme
uygulandi ve her biri kanit programinda kirmizidan yesile dondu. Duzeltilen
bulgular: R-15, R-16, R-17, R-18, R-19, R-20, R-21, R-22, R-23, R-24, R-26
(`VDbExecutor.pas`) ve R-28 (`VDbCore.pas`). R-27 (parser) ve alt ajanlardan
gelen PageStore/Core bulgulari (Bolum 13.18, R-29..R-52) hala **acik**.

### 13.1 R-15 - QUALIFY bos kume dondurmeli iken tum satirlari donduruyor (P1)

**Durum:** CALISTIRILARAK DOGRULANDI

**Dosya/satir**
- `VDbExecutor.pas:5238-5247` - QUALIFY filtresi
- `VDbExecutor.pas:5247` - `if qn = 0 then Exit;   // hicbir satir elenmedi`

**Mekanizma**
`qn` yalnizca kosulu **saglayan** satirlarda artiriliyor:

```pascal
if keep[qn] ... then
begin
  keep[qn] := i;
  Inc(qn);
end;
...
if qn = 0 then Exit;   // hicbir satir elenmedi
```

Kosulu saglayan satir yoksa `qn = 0` olur ve `Exit`, `Rows` dizisini
**hic kisaltmadan** cikar. Sonuc: filtre uygulanmamis tam kume doner.
Yorumun kendisi ("hicbir satir elenmedi") dalin ne yaptigini yanlis
anlatiyor: `qn = 0` "hicbir satir gecmedi" demektir, "hicbir satir
elenmedi" degil.

**Yeniden uretim**
```sql
CREATE TABLE q (id INTEGER PRIMARY KEY);
INSERT INTO q VALUES (1),(2),(3);
SELECT id, ROW_NUMBER() OVER (ORDER BY id) AS rn FROM q
QUALIFY rn = 99;   -- beklenen: 0 satir
```

**Beklenen / gercek**

| Sorgu | Beklenen | Gercek |
|---|---|---|
| `QUALIFY rn = 99` | 0 satir | **3 satir** |
| `QUALIFY rn = 2` (pozitif kontrol) | 1 satir | 1 satir (PASS) |

**Etki**
Yanlis sonuc kumesi. Uygulama "en son N kayit", "ilk N" gibi QUALIFY
filtrelerinde, filtre tutmadiginda tum tabloyu isler. Sessiz veri
sizintisi; hata uretmez.

**Oneri**
`qn = 0` dalinda cikmadan once `SetLength(Rows, 0)` ve
`SetLength(WinVals, 0)` yap. Pozitif kontrol testi kalici kapiya alinmali.

### 13.2 R-16 - View uzerine `INSERT ... SELECT` yanlis kaynaktan okuyor (P1)

**Durum:** CALISTIRILARAK DOGRULANDI

**Dosya/satir**
- `VDbExecutor.pas:18716-18718` -
  `if Stmt.SelectSrc <> nil then Stmt.SelectSrc.FromTable := baseTable;`

**Mekanizma**
View uzerine INSERT islenirken SELECT'in `FromTable` alani **kosulsuz**
olarak view'un base tablosuyla eziliyor. Kod, SELECT'in gercekten o view'i
mi okudugunu denetlemiyor. `INSERT INTO v SELECT ... FROM baska_tablo`
sorgusunda kaynak tablo base tablo olur.

**Yeniden uretim**
```sql
CREATE TABLE b (id INTEGER PRIMARY KEY, x TEXT);
INSERT INTO b VALUES (1,'p'),(2,'q');
CREATE VIEW v1 AS SELECT x FROM b;
CREATE TABLE o (x TEXT);
INSERT INTO o VALUES ('ZZ');
INSERT INTO v1 SELECT x FROM o;   -- kaynak o olmali
SELECT COUNT(*) FROM b WHERE x='ZZ';   -- beklenen 1
```

**Beklenen / gercek**

| Olcum | Beklenen | Gercek |
|---|---|---|
| `b` icinde `'ZZ'` | 1 | **0** |
| `b` toplam satir | 3 | **4** |
| INSERT edilen deger | `'ZZ'` | `'p','q'` (base tablodan yeniden) |

**Etki**
Veri bozulmasi: kaynak tablo yerine view'un tabanindaki satirlar
kopyalaniyor. Ayni satirlar cogaltilir, istenen veri hic yazilmaz. Hata
yok, uyari yok.

**Oneri**
Ezme yalnizca SELECT'in `FromTable`'i hedef view adiyla ayniysa
(`SameText`) yapilmali; degilse dokunulmamali.

### 13.3 R-17 - View uzerine acik kolon listeli INSERT reddediliyor (P1)

**Durum:** CALISTIRILARAK DOGRULANDI

**Dosya/satir**
- `VDbExecutor.pas:18697-18714` - acik kolon listesinin view kolonlarina
  eslenmesi
- `VDbExecutor.pas:18753-18759` - `cnames`'in kosulsuz ezilmesi

**Mekanizma**
18697-18714'te yapilan dogru esleme, 18753-18759'da `cnames` tum view
kolonlariyla tekrar eziliyor. Boylece `INSERT INTO v (x) VALUES (...)`
ifadesi view'un **tum** kolonlarini bekleyen bir INSERT'e donusuyor ve
deger sayisi uyusmadigi icin reddediliyor.

**Yeniden uretim**
```sql
CREATE TABLE b2 (id INTEGER PRIMARY KEY, x TEXT);
CREATE VIEW v2 AS SELECT id, x FROM b2;
INSERT INTO v2 (x) VALUES ('YY');   -- gecerli SQL
```

**Beklenen / gercek**

| Olcum | Beklenen | Gercek |
|---|---|---|
| INSERT | basarili, 1 satir | **EVDbException** |
| Hata metni | - | `b: sutun sayisi (2) deger sayisiyla (1) esit degil` |
| `b2` icinde `'YY'` | 1 | **0** |

**Etki**
Gecerli SQL reddediliyor. View uzerinden kismi kolon yazma pratikte
kullanilamaz; uygulama hatayi "kullanici hatasi" sanir.

**Oneri**
Ezme yalnizca `Length(Stmt.Columns) = 0` iken uygulanmali; acik liste
18697-18714'teki eslemeyi korumali.

### 13.4 R-18 - `TryJoinAgg` hizli yolunda `HasNulls` kapisi yok (P1)

**Durum:** CALISTIRILARAK DOGRULANDI

**Dosya/satir**
- `VDbExecutor.pas:17650` - `TryJoinAgg` cagrisi (HasNulls kontrolu yok)
- `VDbExecutor.pas:11705-12391` - govde; hicbir yerde `HasNulls` yok
- `VDbExecutor.pas:11891-11893` - "HasNulls kapisi var" yorumu, altinda
  kosulsuz `Inc(Pl.Cnt)`
- `VDbExecutor.pas:11916-11919` - MIN/MAX bos degeri gercek deger sayiyor

**Mekanizma**
Diger hizli yollar (`17751`, `17760`, `17771`, `17779`, `17786`, `17792`,
`17800`, `17817`) `not td.HasNulls` ile kapili. `TryJoinAgg` kapisiz
cagriliyor ve icinde de kapi yok. Iki taraftan biri NULL icerdiginde:
- `COUNT(kolon)` NULL satirlari da sayiyor (kosulsuz `Inc(Pl.Cnt)`),
- `MIN`/`MAX` bos degeri (`''`) gercek deger gibi karsilastiriyor.

Kosul: join kolonlarinda indeks olmali, yoksa hizli yol devreye girmiyor.

**Yeniden uretim**
```sql
CREATE TABLE ln (id INTEGER PRIMARY KEY, k INTEGER, v INTEGER);
INSERT INTO ln VALUES (1,1,10),(2,1,NULL),(3,1,30);
CREATE TABLE rn (id INTEGER PRIMARY KEY, k INTEGER);
INSERT INTO rn VALUES (1,1);
CREATE INDEX ix_ln_k ON ln (k);
CREATE INDEX ix_rn_k ON rn (k);
SELECT COUNT(v), SUM(v), MIN(v), MAX(v)
FROM ln INNER JOIN rn ON ln.k = rn.k;
```

**Beklenen / gercek**

| Ifade | Beklenen | Gercek |
|---|---|---|
| `COUNT(v)` | 2 | **3** |
| `MIN(v)` | 10 | **bos (`''`)** |
| `SUM(v)` | 40 | 40 (PASS) |
| `MAX(v)` | 30 | 30 (PASS) |

**Etki**
JOIN'li raporlarda `COUNT` sisiyor, `MIN` bos donuyor. Ayni sorgu
indekssizken dogru, indeksliyken yanlis calisiyor: plana bagli sonuc
farki. En tehlikeli tur, cunku uygulama gelistirirken dogru gorunur,
uretimde indeks eklendiginde bozulur.

**Oneri**
`TryJoinAgg` cagrisina `if tdL.HasNulls or tdR.HasNulls then Exit;`
kapisi; veya govde basinda ayni kontrol. Ardindan yukaridaki sorgu kalici
kapiya alinmali.

### 13.5 R-19 - Paralel DECIMAL agregasyon birlestirmesi alanlari atliyor (P1)

**Durum:** CALISTIRILARAK DOGRULANDI

**Dosya/satir**
- `VDbExecutor.pas:10982-11019` - isci planlari `SumD/SumDOk/MinD/MaxD`
  dolduruyor
- `VDbExecutor.pas:11504-11531` - birlestirme yalniz
  `Cnt/AvgCnt/INT(Ovf,SumI)/else SumF+SumC`
- `VDbExecutor.pas:11601-11602` - SUM icin `VdbDecToStr(plans[j].SumD)`
- `VDbExecutor.pas:11637`, `11646` - MIN `MinD`, MAX `MaxD`
- `VDbExecutor.pas:11088-11089` - `VDB_PAR_AGG_MIN_ROWS = 20000`,
  ust sinir 2000000

**Mekanizma**
Paralel agregasyon esigi asildiginda isciler DECIMAL alanlarini
dolduruyor, ancak birlestirme dongusu DECIMAL dalini hic ele almiyor.
Sonuc okunurken `plans[j].SumD` vb. kullanildigi icin ana planda bu
alanlar **0** kaliyor.

**Yeniden uretim**
```sql
CREATE TABLE d (id INTEGER PRIMARY KEY, v DECIMAL(10,2));
-- 3000 satir '1.50'  -> esik alti (seri yol)
-- 20000 satir '1.50' -> esik ustu (paralel yol)
SELECT SUM(v) FROM d;
```

**Beklenen / gercek**

| Satir | Beklenen | Gercek |
|---|---|---|
| 3000 | 4500.00 | 4500.00 (PASS) |
| 20000 | 30000.00 | **0** |

**Etki**
Veri hacmi buyudukce DECIMAL toplamlari sifira duser. Esik 20000 oldugu
icin kucuk test verisinde gorunmez; uretimde sessizce yanlis finansal
sonuc uretir. Ayni hata MIN/MAX icin de gecerli.

**Oneri**
Birlestirmeye `SumDOk/SumD` ve `VdbDecCmp` ile `MinD/MaxD` ekle; ya da
DECIMAL tiplerinde paralel yolu kapat. Iki esik alti/ustu karsilastiran
test zorunlu.

### 13.6 R-20 - Ozyinelemesiz `UNION ALL` CTE ozyinelemeli sayiliyor (P1)

**Durum:** CALISTIRILARAK DOGRULANDI (kanit ciktisinda `R25` etiketiyle)

**Dosya/satir**
- `VDbExecutor.pas:4878-4882` - `CteIsRecursive`
- `VDbExecutor.pas:5124` - `MaterializeCtes` kosulsuz `RunRecursiveCte`

**Mekanizma**
`CteIsRecursive` yalnizca `SetOp = sokUnionAll` ve `RightSelect <> nil`
bakiyor; CTE'nin **kendine referans verip vermedigini** denetlemiyor.
Iki dalli her `UNION ALL` CTE ozyinelemeli kabul ediliyor ve
`RunRecursiveCte`'ye gidiyor.

**Yeniden uretim**
```sql
WITH c AS (SELECT 1 AS n UNION ALL SELECT 2 AS n)
SELECT n FROM c;
```

**Beklenen / gercek**

| Olcum | Beklenen | Gercek |
|---|---|---|
| Sonuc | 2 satir (`1`,`2`) | **EVDbException** |
| Hata | - | `ozyinelemeli CTE derinlik siniri asildi (max 100000 tur)` |

**Etki**
Siradan bir CTE calismiyor; ayrica istisnadan once 100000 tur bos
islem yapiliyor. Kullanici girdisiyle tetiklenebilirse ucuz bir
hizmet-disi birakma (DoS) vektoru.

**Oneri**
Gercek self-reference denetimi: `RightSelect` (yinelemeli terim) icinde
CTE adi geciyor mu. Gecmiyorsa normal materialization yolu.

### 13.7 R-21 - `FOR UPDATE` hizli yolda sessizce yok sayiliyor (P1)

**Durum:** CALISTIRILARAK DOGRULANDI

**Dosya/satir**
- `VDbExecutor.pas:18463` - `LockSelectRows` yalnizca genel yolda
- `VDbExecutor.pas:17771-17822` - hizli yollar `Exit` ediyor
- `VDbExecutor.pas:16237-16503` - `TryStreamSelectChunk`'ta ForUpdate
  kapisi yok
- `VDbExecutor.pas:17325` - ForUpdate yalniz `TryVectorNarrow`'da
- `VDbExecutor.pas:14152-14154` - islem disinda `ecTransactionState`

**Mekanizma**
`FOR UPDATE` kilidi yalnizca genel yolun sonunda aliniyor. Hizli yollar
(stream, vector, LIMIT) sorguyu bundan once bitirip `Exit` ediyor. Bu
yollarda ne kilit aliniyor ne de "islem disi" hatasi veriliyor.

**Yeniden uretim**
```sql
SELECT id FROM q LIMIT 1 FOR UPDATE;   -- islem disi
SELECT * FROM q WHERE id = 1 FOR UPDATE;
```

**Beklenen / gercek**

| Sorgu | Beklenen | Gercek |
|---|---|---|
| `SELECT id ... LIMIT 1 FOR UPDATE` | `ecTransactionState` hatasi | **hata yok, 1 satir** (stream_select) |
| `SELECT * ... FOR UPDATE` | ayni hata | hata var (genel yol) |
| `SELECT * ... WHERE id=1 FOR UPDATE` | ayni hata | hata var (genel yol) |

`SELECT *` ile `SELECT id` ayni ifadede farkli davraniyor; bu da hatanin
kullaniciya "bazen calisiyor" gorunmesine yol aciyor.

**Etki**
Uygulama `FOR UPDATE` ile satiri kilitledigini sanir; kilit alinmaz.
Es zamanli iki islem ayni satiri okuyup gunceller -> kayip guncelleme
(lost update). Hata da verilmedigi icin fark edilmez.

**Oneri**
`ExecSelect` girisinde tek noktadan `if Stmt.ForUpdate then` kilidi
zorunlu kil; hizli yollarin basina `if Stmt.ForUpdate then Exit;` ekle.
Islem disi durumda hata korunmali.

### 13.8 R-22 - `INSERT INTO t () VALUES ()` RLS denetimini atliyor (P1)

**Durum:** CALISTIRILARAK DOGRULANDI

**Dosya/satir**
- `VDbExecutor.pas:18856-18857` - `rlsApplies := FT.RlsApplies(...)`,
  `needRls := rlsApplies or hasInsTrig;`
- `VDbExecutor.pas:19162-19179` - bos deger listesi dali; `RlsRequireInsert`
  cagrisi **yok**
- Karsilastirma: `18878`, `18997`, `19069`, `19097`, `19233`, `19259`,
  `19623`, `19785`, `20535` - bu yollarda `RlsRequireInsert` var

**Mekanizma**
`INSERT INTO t () VALUES ()` ve `INSERT INTO t DEFAULT VALUES`, bos
`ValuesRows[i]` olarak 19162 dalina duser. Dal BEFORE/AFTER tetikleyicisini
cagirir, `FT.Insert(Stmt.Table, [], NewRow, @td)` ile satiri yazar, ancak
RLS `WITH CHECK` denetimini hic yapmaz. Ayni tabloya acik kolon listesiyle
yazildiginda denetim calisiyor.

**Yeniden uretim**
```sql
CREATE TABLE rls_t (id INTEGER PRIMARY KEY, v INTEGER DEFAULT 0);
ALTER TABLE rls_t ENABLE ROW LEVEL SECURITY;
CREATE POLICY p_rls ON rls_t FOR INSERT WITH CHECK (v > 0);
CREATE ROLE app;
GRANT ALL ON rls_t TO app;
SET ROLE app;
INSERT INTO rls_t (v) VALUES (1);     -- kontrol: kabul
INSERT INTO rls_t (v) VALUES (0);     -- kontrol: reddedilmeli
INSERT INTO rls_t () VALUES ();       -- politika disi: v=0
INSERT INTO rls_t DEFAULT VALUES;     -- politika disi: v=0
SET ROLE NONE;
SELECT COUNT(*) FROM rls_t WHERE v = 0;   -- 0 olmali
```

**Beklenen / gercek**

| Kontrol | Beklenen | Gercek |
|---|---|---|
| `INSERT (v) VALUES (1)` | kabul | kabul (PASS) |
| `INSERT (v) VALUES (0)` | `ecPermissionDenied` | reddedildi (PASS) |
| `INSERT () VALUES ()` | `ecPermissionDenied` | **hata yok, satir yazildi** |
| `INSERT DEFAULT VALUES` | `ecPermissionDenied` | **hata yok, satir yazildi** |
| `COUNT(*) WHERE v=0` | 0 | **2** |
| toplam satir | 1 | **3** |

**Etki**
RLS politikasi olan tabloya, politika denetlenmeden satir yazilir. Yetkisiz
kullanici `WITH CHECK` sinirini atlar. Diger yedi INSERT yolunda denetim
oldugu icin hata yalnizca bu iki sozdiziminde ortaya cikar; uygulama
"politika var, guvendeyim" diye dusunurken acik kalir.

**Oneri**
19162 dalina, `FT.Insert` cagrisindan **once** diger yollarla ayni
`if needRls then RlsRequireInsert(Stmt.Table, cnames, NewRow);` ekle.
`cnames` bos oldugu icin `RlsRequireInsert` tablo sirasina esleyip tum
kolonlari bos birakir; `WITH CHECK` ifadesi varsayilan degerleri gormedigi
icin politika `v > 0` bos degeri reddeder - istenen davranis budur.
Kalici kapi: yukaridaki 6 satirlik senaryo.

### 13.9 R-23 - `INSERT ... RETURNING` yolunda AFTER ROW tetikleyicisi yok (P2)

**Durum:** DUZELTILDI (kanit: `PASS R23 ... RETURNING'siz=1 RETURNING'li=2`)

**Dosya/satir**
- `VDbExecutor.pas:19227-19252` - `hasReturning` dali (eski hali)
- `VDbExecutor.pas:19231-19234` - yalniz BEFORE tetikleyici + RLS
- `VDbExecutor.pas:19253-19265` - RETURNING'siz dal; 19263-19264'te AFTER var
- `VDbExecutor.pas:19087-19088` - cok satir yolunda AFTER var

**Mekanizma**
Tek satirli INSERT'te RETURNING varsa `FT.InsertReturning` cagriliyor ve
basari blogunda yalnizca BEFORE ROW tetikleyicisi calisiyor. AFTER ROW
tetikleyicisi yalniz RETURNING'siz dalda cagriliyor. Ayni INSERT'in iki
varyanti farkli yan etki uretiyor.

**Yeniden uretim**
```sql
CREATE TABLE art (id INTEGER PRIMARY KEY, v INTEGER);
CREATE TABLE art_seq (n INTEGER);
INSERT INTO art_seq (n) VALUES (0);
CREATE TRIGGER trg_art AFTER INSERT ON art FOR EACH ROW
  UPDATE art_seq SET n = n + 1;
INSERT INTO art (v) VALUES (5);            -- sayac 1
INSERT INTO art (v) VALUES (6) RETURNING id;   -- sayac 2 olmali
SELECT n FROM art_seq;
```

**Beklenen / gercek**

| Adim | Beklenen | Gercek |
|---|---|---|
| RETURNING'siz INSERT sonrasi `n` | 1 | 1 (PASS) |
| RETURNING'li INSERT sonrasi `n` | 2 | **1** |
| Tablodaki satir sayisi | 2 | 2 (satir yazildi, yan etki yok) |

**Etki**
Denetim kaydi, sayac, bildirim gibi AFTER tetikleyicilerine bagli is
mantigi, `RETURNING` kullanildiginda sessizce atlanir. Veri yazilir ama
turetilmis durum guncellenmez: sessiz tutarsizlik.

**Oneri**
19236 basari blogunda `if hasInsTrig then FireTriggers(..., Byte(ttAfter),
Byte(teInsert), ...)` cagrisini ekle; `outVals`/`NewRow` ile ayni satiri
gecir. Kalici kapi: RETURNING'li ve RETURNING'siz iki INSERT'i ayni testte
karsilastir.

**Uygulanan duzeltme (bu tur)**
`InsertReturning` basarili olduktan ve `returningRows[High(returningRows)] :=
retRow;` satirindan sonra AFTER ROW tetikleyicisi eklendi:

```pascal
{ R-23: RETURNING'li tek satirli INSERT de AFTER INSERT ROW calistirmali;
  RETURNING'siz dal ve cok satirli yol bunu zaten yapiyordu. }
if hasInsTrig then
  FireTriggers(Stmt.Table, Byte(ttAfter), Byte(teInsert), nil, NewRow,
    cnames, Res, True);
```

Kanit: ayni senaryo artik `RETURNING'siz=1 RETURNING'li=2` veriyor.

### 13.10 R-24 - `INSTEAD OF INSERT` yetki denetimini atliyor (P1)

**Durum:** CALISTIRILARAK DOGRULANDI

**Dosya/satir**
- `VDbExecutor.pas:18597` - fonksiyon govdesi baslangici
- `VDbExecutor.pas:18608-18685` - `INSTEAD OF INSERT` blogu
- `VDbExecutor.pas:18683` - `Exit;`
- `VDbExecutor.pas:18723` - `FT.RequirePriv(Stmt.Table, Ord(pkInsert))`

**Mekanizma**
Tek INSERT yetki denetimi 18723'te; `INSTEAD OF` dali 18683'te
`Exit` ile fonksiyondan cikiyor ve o satira hic ulasmiyor.

**Yeniden uretim**
```sql
CREATE TABLE io_base (id INTEGER PRIMARY KEY, v INTEGER);
CREATE VIEW io_v AS SELECT id, v FROM io_base;
CREATE ROLE ioapp;
GRANT ALL ON io_base TO ioapp;            -- base VAR, view YOK
CREATE TRIGGER trg_io INSTEAD OF INSERT ON io_v FOR EACH ROW
  INSERT INTO io_base (id, v) VALUES (NEW.id, NEW.v);
SET ROLE ioapp;
INSERT INTO io_v (id, v) VALUES (1, 10);  -- yetkisiz: reddedilmeli
SET ROLE NONE;
SELECT COUNT(*) FROM io_base;
```

| Olcum | Beklenen | Gercek |
|---|---|---|
| yetkisiz INSERT | ecPermissionDenied | hata yok |
| yetkili INSERT (pozitif kontrol) | basarili | basarili |
| `io_base` satir sayisi | 1 | **2** |

Cikti: `build/s9/proof_rel.out`
`FAIL R24 INSTEAD OF INSERT view yetkisini denetlemeli`
`PASS R24-pozitif yetkili rolde INSTEAD OF INSERT calisir`
`FAIL R24b sadece yetkili INSERT yazilmali (1 satir) satir=2`

**Etki**
`INSTEAD OF INSERT` tetikleyicisi olan view'a, INSERT yetkisi olmayan
kullanici yazabilir ve satir fiziksel olarak base tabloya duser.
Yetki yukseltme; pozitif kontrol mekanizmanin kuruldugunu, ikinci kontrol
ise yazmanin gercekten gerceklestigini gosterir.

**Oneri**
Yetki denetimini fonksiyon girisinde, dallanmadan once yap:
`FT.RequirePriv(Stmt.Table, Ord(pkInsert));` satirini 18599 civarina tasi
(veya 18608 `if` blogunun basina ekle). Kalici kapi: yetkisiz ve yetkili
rol icin iki INSERT ve tek satir sayimi.

### 13.11 R-25 - `FSeenCteNames` sizintisi iddiasi REDDEDILDI; yerine R-27

**Durum:** iddia REDDEDILDI; yeni bulgu R-27 CALISTIRILARAK DOLAYLI DOGRULANDI

**Onceki iddia:** `VDbExecutor.pas:270/5135/5137` alaninin sifirlanmadigi
ve `Pos(Nm, FSeenCteNames)` alt-dize eslesmesinin CTE'yi sessizce
materialize etmeden biraktigi.

**Test (kanit)**
```
WITH RECURSIVE zz AS (SELECT 2 AS x) SELECT x FROM zz;   -- PASS (1 satir)
WITH RECURSIVE ab AS (SELECT 1 AS x) SELECT x FROM ab;   -- 'ab;' eklenir
WITH RECURSIVE b  AS (SELECT 3 AS x) SELECT x FROM b;    -- PASS (1 satir)
```
Ikinci ve ucuncu sorgu calisti; sizinti **yok**. Tam cikti:
`build/s9/proof_rel.out` (`PASS R25 CTE adi sizintisi yok`).

**Neden sizinti yok - gercek kok neden**
`VDbParser.pas:5105-5115`:

```pascal
if PeekToken = 'RECURSIVE' then
begin
  NextToken(T);
  W.IsRecursive := True;
end
else
  W.IsRecursive := False;
repeat
  W := Default(TWithQuery);   // <-- 5115: IsRecursive SIFIRLANIYOR
  ...
```

`W := Default(TWithQuery)` dongunun **icinde** ve `IsRecursive := True`
atamasindan **sonra** calisiyor. Sonuc: `W.IsRecursive` her CTE icin
`False` olur. Dolayisiyla `VDbExecutor.pas:5131` (`if ...IsRecursive then`)
blogu hicbir zaman calismaz; `FSeenCteNames` hic yazilmaz. Sizinti kodu
**olu koddur**, iddia bu yuzden gerceklesmez.

### 13.11b R-27 - `WITH RECURSIVE` anahtar sozcugu yok sayiliyor (P2)

**Durum:** DUZELTILDI (kanit: `build\s9\sm_red.out` -> `build\s9\sm_green.out`)

**Dosya/satir (eski hali)**
- `VDbParser.pas:5105-5115` - `W.IsRecursive := True` sonra
  `W := Default(TWithQuery)` (bayrak her CTE'de sifirlaniyordu)
- `VDbExecutor.pas:4878-4882` - `CteIsRecursive` yalniz
  `SetOp = sokUnionAll and RightSelect <> nil` bakiyordu
- `VDbExecutor.pas:5124` - karar bu tahmine dayaniyordu

**Mekanizma**
Parser `RECURSIVE` anahtar sozcugunu okuyor ama tasiyamiyordu. Yurutucu de
"bu CTE ozyinelemeli mi" sorusunu sozdiziminden degil, **UNION ALL iki
dalli mi** seklinden tahmin ediyordu. Bu tek kok neden iki bulgunun
kaynagiydi:
1. R-20: ozyinelemesiz `UNION ALL` CTE yanlislikla ozyinelemeli sayiliyordu.
2. Gercek ozyinelemeli CTE `RECURSIVE` yazilmadan da, yazilarak da ayni
   sekilde calisiyordu; `RECURSIVE` niyeti denetlenmiyordu.

**Duzeltme**
- `VDbParser.pas` `ParseWith`: `Recursive: Boolean` yerel degiskeni eklendi;
  `RECURSIVE` bir kez okunup tum CTE listesi icin saklaniyor ve dongu
  icinde `W.IsRecursive := Recursive` ile her CTE'ye tasiniyor. Anahtar
  kelime listeye aittir, tek CTE'ye degil.
- `VDbExecutor.pas` `CteIsRecursive`: R-20'nin gercek self-reference
  denetimi (`SelRefsName`) korunuyor; ardindan bayrak yoksa **acik
  `ecSyntaxError`** veriliyor:
  `CTE kendine basvuruyor ancak WITH RECURSIVE belirtilmemis: <ad>`.
  Sessiz ozyineleme yok.
- `VDbAst.pas` `TWithQuery` yorumu guncellendi (RECURSIVE artik tasiniyor).
- `CteIsRecursive` False donerse mevcut `IsRecursive`/`maxIter=10` geri
  besleme yolu eskisi gibi calisir (davranis degismedi).

**Yeniden uretim / kanit**
- Kirmizi (`build\s9\sm_red.out`, duzeltme oncesi):
  `FAIL SM27 RECURSIVE olmadan self-ref CTE reddedilir hata yok (kabul
  edildi), satir=1`; `SONUC: 54 PASS, 1 FAIL`.
- Yesil (`build\s9\sm_green.out`, duzeltme sonrasi):
  `PASS SM27 ... ecSyntaxError: CTE kendine basvuruyor ancak WITH
  RECURSIVE belirtilmemis: r`; SM21/SM22/SM23 PASS;
  `SONUC: 55 PASS, 0 FAIL`.
- Windows kapilari: `sql_memory` 55 PASS; etkilenen kapilar PASS
  (`sql_matrix` 61, `sql_fuzz` 5, `sql_features` 32, `sql_scale` 34,
  `stream_spill` 31, `repl_v3` 82). Tam suite: FAIL yok, iki SKIP
  (`pg_client_matrix` gercek istemci yok, `tls_client` libssl yok).
- Linux (Ubuntu 22.04, fpc 3.2.2, taze derleme, cikti Linux yerel):
  `sql_memory` 55 PASS, `repl_v3` 82 PASS, `sql_stubs`/`sql_matrix`/
  `sql_fuzz`/`sql_features`/`sql_scale`/`stream_spill` PASS.

**Etki**
`WITH RECURSIVE` yazmak artik davranisi belirliyor: kendine basvuran CTE
`RECURSIVE` olmadan reddedilir (SQL standardi). R-20'nin duzeltmesiyle
birlikte hem yanlis pozitif (yinelemesiz UNION ALL) hem yanlis negatif
(bayraksiz ozyineleme) kapatildi.

**Kalan sinir (kapsam disi)**
`SelRefsName` yalniz `FromTable` / `Join.Table` / `MoreJoins` /
`RightSelect` icinde CTE adini arar; alt sorgu (subquery) icindeki
self-reference tespit edilmez. Bu R-27 kapsaminda degistirilmedi.

### 13.12 R-26 - `CYCLE` satiri delta'ya geri yaziliyor, dongu kesilmiyor (P1)

**Durum:** DUZELTILDI (kanit: `PASS R26 ... satir=4 sure_ms=0`)

**Dosya/satir (eski hali)**
- `VDbExecutor.pas:4893-4897` - yorum: "cycle satiri TEKRAR YAZILMAZ"
- `VDbExecutor.pas:5012-5037` - `isCyc` fark etmeksizin
  `deltaRows[i] := step; ... allRows[...] := step;`
- `VDbExecutor.pas:5021-5026` - dongu tespit edilip `isCyc := True`
  yapildiktan sonra satir yine delta'ya konuyor
- `VDbExecutor.pas:5020` - `stepR.Rows[i][cycIx]`, `cycIx` sinir kontrolu yok

**Mekanizma**
`CYCLE` kolonu daha once gorulmusse satir `is_cycle = True` isaretleniyor,
ancak 5034'te `deltaRows[i] := step` kosulsuz calisiyor ve 5035-5036'da
satir `allRows`'a ekleniyor. Daha once gorulen deger tekrar delta'ya
girdigi icin sonraki tur ayni satiri yeniden uretir: dongu kapanmaz.

**Yeniden uretim**
```sql
CREATE TABLE cyc_edges (src INTEGER, dst INTEGER);
INSERT INTO cyc_edges (src,dst) VALUES (1,2),(2,3),(3,1);
WITH RECURSIVE r(n) AS (
  SELECT 1
  UNION ALL
  SELECT e.dst FROM cyc_edges e INNER JOIN r ON e.src = r.n
) CYCLE n SET is_cycle USING path
SELECT n FROM r;
```

**Beklenen / gercek**

| Olcum | Beklenen | Gercek |
|---|---|---|
| Sonuc | 3-4 satir, milisaniyeler | **sonuc yok** |
| Hata | yok | `EVDbException: sorgu zaman asimi (20000 ms)` |
| Sure | < 100 ms | **20000 ms** (test zaman asimi) |

Test 20 saniyelik zaman asimina takildi; zaman asimi kaldirilirsa
`100000 tur` sinirina kadar donup `ecLimit` verir. Her iki durumda da
`CYCLE` kesmiyor.

**Uygulanan duzeltme (bu tur)**
`RunRecursiveCte` tur sonunda delta'yi bastan kuruyor; cycle satiri sonuca
yaziliyor ama **delta'ya konmuyor**:

```pascal
SetLength(deltaRows, 0);
...
allRows[...] := step;                 // sonuca her zaman yaz
if not isCyc then                     // R-26: cycle satiri delta'ya GIRMEZ
begin
  SetLength(deltaRows, Length(deltaRows) + 1);
  deltaRows[High(deltaRows)] := step;
end;
```

Kanit: ayni grafik artik `satir=4 sure_ms=0` veriyor (1, 2, 3 + is_cycle
satiri), zaman asimi yok.

**Etki**
`CYCLE` ile yazilmis her dongulu grafik sorgusu zaman asimi veya
`ecLimit` ile biter. Tek bir sorgu 20+ saniye CPU ve bellek tuketir;
cok kullanicili sistemde ucuz hizmet-disi birakma (DoS) vektoru.
Ozellik "calisiyor" gorunur (sozdizimi kabul edilir) ama hic sonuc
vermez.

**Oneri**
5021-5026 dalinda `isCyc = True` ise satiri `deltaRows`'a **koyma**;
satiri `allRows`'a ekleyip donguyu kir (yorumun tarif ettigi davranis).
`cycIx` icin `if (cycIx < 0) or (cycIx >= Length(stepR.Rows[i]))` gibi
sinir kontrolu ekle. Kalici kapi: yukaridaki 4 satirlik grafik.

### 13.13 Bu turda degisen dosyalar

**Motor kodu: `VDbExecutor.pas`** (tek dosya). Bu turda uygulanan
duzeltmeler, hepsi kanit programinda kirmizidan yesile dondu:

| Bulgu | Konum (yaklasik) | Duzeltme |
|---|---|---|
| R-15 | 5247 | `qn = 0` dalinda `Rows`/`WinVals` bosaltiliyor |
| R-24 | 18624 | `INSTEAD OF` dalinda govdeden once `RequirePriv` |
| R-21 | 17759-17826 | hizli yollara `not Stmt.ForUpdate` kapisi |
| R-16 | `ExecInsert` | SELECT yonlendirmesi yalniz view adi eslesirse |
| R-17 | `ExecInsert` | kolon ezme yalniz acik liste yoksa |
| R-18 | 12012 | `TryJoinAgg`: `HasNulls` kapisi |
| R-19 | ~11519 | DECIMAL `SumD`/`MinD`/`MaxD` birlesimi |
| R-20 | ~4878 | `CteIsRecursive` gercek self-reference denetimi |
| R-22 | ~19248 | bos kolon INSERT dalinda `RlsRequireInsert` |
| R-23 | ~19344 | RETURNING dalinda AFTER INSERT ROW |
| R-26 | ~5036-5075 | cycle satiri delta'ya konmuyor |

Gecici kanit dosyalari **commit edilmez**:

- `build/s9/proof_rel.lpr` (25 kontrol: R-15..R-26)
- `build/s9/proof_rel.sh`, `build/s9/pr_build.sh`
- `build/s9/proof_rel.out`
- `build/s9/chk3.py`, `build/s9/ls_pas.py`, `build/s9/asc.py`
- `build/s9/tani.sh` (R-18 tanisi)

### 13.14 Kanit programinin sinirlari

1. Program v3 backend yolunu (`TVDbBackendV3` + `TVTableDb.CreateBackend`)
   kullanir. Cekirdek `TVDb.Create` yolunda bazi bulgular farkli
   davranabilir; R-16/R-17/R-18/R-19/R-20/R-21 icin v3 yolu kanitlandi.
2. R-18'in hizli yolu ancak join kolonlarinda indeks varsa devreye girer;
   indekssiz ayni sorgu dogru calisir. Bu, bulgunun "plana bagli" oldugunu
   gosterir, gecersiz kilmaz.
3. Kapanis sirasi onemli: `FreeAndNil(Sq); FreeAndNil(Tb); Be := nil;`.
   `Be.Free` + `Tb.Close` birlikte cagrilirsa `EAccessViolation` alinir; bu
   testin kendi hatasidir, motor bulgusu degildir.
4. `proof_rel` ciktisinda 13 FAIL satiri vardir; bunlar **10 ayri bulguya**
   karsilik gelir (R-15, R-16, R-17, R-18, R-19, R-20, R-21, R-22, R-23,
   R-26). `R16b`, `R18b`, `R22b` ayni kokun ikinci olcumudur; FAIL satiri
   sayisi ile bulgu sayisi karistirilmamalidir.
5. R-22 testi icin oturumda `CREATE ROLE app; GRANT ALL; SET ROLE app`
   gerekir: gomulu (rolsuz) kullanimda `RlsApplies` fail-open degil,
   "gomulu kullanim" sayip RLS'i tamamen atlar. Sayimlar `SET ROLE NONE`
   sonrasinda yapilmalidir, aksi halde SELECT politikasi olmadigi icin
   tablo bos gorunur.
6. R-26 testi 20 saniyelik `QueryTimeoutMs` ile kosar; bulgu tam olarak
   "dongu kesilmiyor" oldugu icin testin zaman asimina takilmasi kanittir.

### 13.15 INCELENMEDI - bu turda hic bakilmayan birimler

Asagidaki 47 birim **hic baslamadi** veya **token limitiyle dustu**.
Bunlar PASS sayilmaz; hicbir iddia bu dosyalar icin yapilmamistir.

| Grup | Birimler | Durum |
|---|---|---|
| VDbExecutor (orTA/orta bloklar) | exec01, exec03, exec04, exec06, exec08, exec09, exec10 | DUSTU / BASLAMADI |
| VDbTable | tab01-tab06 | DUSTU / BASLAMADI |
| VDbBackendV3 | be301, be302, be303 | BASLAMADI |
| VDbCore (WAL/checkpoint) | core01, core02, core03 | BASLAMADI |
| VDbPageStore | ps01, ps02, ps03 | BASLAMADI |
| Page/heap | pe01, ph01 | BASLAMADI |
| Write/pool | pw01, pool01 | BASLAMADI |
| Btree | bt01, btd01 | BASLAMADI |
| Disk indeks | didx01, idx01 | BASLAMADI |
| Changelog | chg01 | BASLAMADI |
| SQL yurutucu ek | sql01, sql02 | BASLAMADI |
| Parser | par01, par02, par2_01 | BASLAMADI |
| AST | ast01 | BASLAMADI |
| Sync/spill | sync01, spill01 | BASLAMADI |
| Decimal | dec01 | BASLAMADI |
| Page/memory | page01, mm01 | BASLAMADI |
| Skip/api/range | skip01, api01, range01 | BASLAMADI |
| Undo | undo01 | BASLAMADI |
| Types | types01 | BASLAMADI |
| Page crypto | pcrypt01 | BASLAMADI |
| Hata yollari | err01 | BASLAMADI |
| Xprims | xprims01 | BASLAMADI |

Tamamlanan uc birim yalnizca `VDbExecutor.pas` 2701-18900 arasini
kapsar; bu dosyanin 18900 sonrasi ve diger tum cekirdek dosyalari
incelenmemistir.

### 13.16 Sirada ne var

1. **Calistirmali kanit bekleyen STATIK bulgu KALMADI.** Bu turdaki tum
   bulgular once kirmizi kontrolle dogrulanip sonra duzeltildi.
   (R-27, R-29, R-30, R-31, R-32, R-33, R-34, R-35, R-36, R-37, R-38, R-39, R-40, R-41, R-42, R-43, R-44, R-45, R-46, R-47, R-48, R-49, R-50, R-51 ve R-52 bu turda DUZELTILDI; kanitlari ilgili bolumlerde. R-36 ek olarak Linux konumsal okuma yarisi pread ile kapatildi, bkz. 13.18.9 "Ek (R-36b)".)
2. **R-27 (parser `IsRecursive` sifirlanmasi) DUZELTILDI.** Parser bayragi
   artik tum CTE listesine tasiyor; `RECURSIVE` olmadan kendine basvuran
   CTE `ecSyntaxError` ile reddediliyor (SM27). Kanit: `13.11b`.
3. Duzeltilenlerin listesi: R-15..R-26, R-28, R-24, R-23, R-26, R-21 - hepsi
   `proof_rel` ile once kirmizi, sonra yesil goruldu ve tam kapi paketi
   (74 kosan kapi, 0 FAIL) gecti.
4. Kalan birimler 3 eszamanli ajanla dalgalar halinde inceleniyor
   (bkz. 13.17).
5. R-01 commit'i hala yapilmadi (HEAD `4303490`); ayri izin bekliyor.

### 13.17 Devam eden ikinci dalga (3 eszamanli sinir)

Kullanici siniri: **ayni anda en fazla 3 inceleme ajani**. Durum:

| Dalga | Birim | Kapsam | Durum |
|---|---|---|---|
| 1 | core-a | `VDbCore.pas` 1-6662 (WAL/fsync/checkpoint/kurtarma) | BULGU (R-28..R-39) |
| 1 | ps-a | `VDbPageStore.pas` 1-3000 (kilit/handle) | BULGU (R-40..R-46) |
| 1 | ps-b | `VDbPageStore.pas` 3001-6016 | BULGU (R-47..R-52) |
| 2 | be3-a | `VDbBackendV3.pas` 1-3489 | KOSUYOR |
| 2 | be3-b | `VDbBackendV3.pas` 3490-6978 | KOSUYOR |
| 3 (planli) | tab-a/b | `VDbTable.pas` 1-8000 | BEKLIYOR |
| 3 (planli) | exe-d | `VDbExecutor.pas` 18901-22800 | BEKLIYOR |

Dalga sonuclari geldikce bu tabloya `PASS/BULGU/DUSTU` olarak islenir.
Bir dalga bitmeden sonraki dalga baslatilmaz; boylece eszamanli ajan
sayisi 3'u gecmez.

## 13.18 Alt ajan bulgulari - VDbCore ve VDbPageStore (STATIK)

Uc alt ajan `VDbCore.pas` ve `VDbPageStore.pas` dosyalarini satir satir
okudu. Bu bolumdeki bulgularin **hicbiri icin calistirma kaniti yok**;
hepsi **STATIK** etiketlidir. R-28 ayrica bu raporda satir satir elle
karsilastirildi (asagida kanit satirlari veriliyor), digerleri ajan
raporundan alinmistir. Duzeltmeden once her biri icin once kirmizi kontrol
yazilmalidir.

### 13.18.1 R-28 - `ApplySegment` BATCHEND yazmiyor: arsivden uygulanan veri yeniden acilista kirpiliyor (P0)

**Durum:** DUZELTILDI - once CALISTIRILARAK DOGRULANDI, sonra duzeltildi
(kanit: `PASS R28 ... uygulanan=3 once=4 sonra=4`; duzeltme oncesi
`once=4 sonra=1`)

**Dosya/satir**
- `VDbCore.pas:6118-6183` - `function TVDb.ApplySegment`
- `VDbCore.pas:6169-6174` - `BeginBatch` + `AppendRec(..., SkipWAL=True)`
- `VDbCore.pas:6181` - `if ownBatch then CommitBatch;`
- `VDbCore.pas:4672-4673` - `if PendingCount > 0 then AppendBatchEnd(False);`
- `VDbCore.pas:1432-1433, 2553-2558` - `AppendRec` `FPending`'e yazmaz
- `VDbCore.pas:5750` - `ReplayWAL` ayni tuzagi `AppendBatchEnd(False)` ile cozuyor

**Mekanizma**
`AppendRec` kaydi dogrudan dosyaya yazar; kuyrugu (`FPending`) yalniz
`Put`/`Delete` yollarindaki `PendingAdd` doldurur. `ApplySegment` batch
basinda `BeginBatch` cagirip kuyrugu bosaltiyor, sonra `AppendRec` ile
yaziyor. `CommitBatch` aninda `PendingCount = 0` oldugu icin BATCHEND
yazilmiyor. `ReplayWAL` ayni durumu 5750'de elle `AppendBatchEnd(False)`
cagirarak cozmus; `ApplySegment` bu cagriyi yapmiyor.

**Etki**
Uygulanan kayitlar ayni oturumda gorunur, ancak kapanip acilinca
`Recover` bunlari "BATCHEND'siz kuyruk" sayip `truncatePos :=
committedThrough` ile dosyayi fiziksel olarak kirpar. PITR /
`RECOVER FROM ARCHIVE` ile kurtarilan veri sessizce yok olur: **veri
kaybi**.

**En kucuk uretim (uygulanan kanit)**
Bos bir veritabanina once normal (BATCHEND'li) tek kayit yaz, sonra
`ApplyWalSegmentFile` ile 3 kayitlik harici segment uygula, kapat/ac.
Duzeltme oncesi olcum: `uygulanan=3 once=4 sonra=1` - uygulanan 3 kayit
yok oldu. Duzeltme sonrasi: `once=4 sonra=4`.

**Uygulanan duzeltme**
`VDbCore.pas:6181-6189`, `ApplySegment` sonunda:

```pascal
if ownBatch then
begin
  AppendBatchEnd(False);   // R-28: BATCHEND olmadan kayitlar kirpilir
  CommitBatch;
end;
```

**Oneri**
`CommitBatch`'ten once `ReplayWAL`'deki gibi `AppendBatchEnd(False)` cagir
(veya `ApplySegment` kayitlari `PendingAdd` uzerinden yazsin).

### 13.18.2 R-29 - `MaybeRotateWal`: rotasyon ana dosya yazimindan once ve arsiv kalici olmadan .wal bosaltiliyor (P1)

**Durum:** DUZELTILDI (kirmizi -> yesil kanitli)

**Dosya/satir (bulgu anindaki hal)**
- `VDbCore.pas:5933-5964` - `MaybeRotateWal`
- `VDbCore.pas:5958-5964` - `CopyFileRaw` -> `RenameFile` -> `fmCreate` (kirp) -> `VDbFlushDir`
- `VDbCore.pas:5248-5249` - rotasyon `AppendRec` ana dosyaya yazmadan once

**Mekanizma ve etki**
(a) Arsiv adi dizin fsync'i ile kalici yapilmadan `.wal` `fmCreate` ile
kirpiliyor; arada crash olursa hem arsiv adi hem kayit kaybolur.
(b) `WriteAheadWALCore` rotasyonu kayit ana dosyaya yazilmadan cagiriyor;
crash halinde kayit yalniz arsiv segmentinde kalir, normal `ReplayWAL`
onu goremez. fsync'lenmis kayit kurtarilamaz hale gelir.

**Duzeltme**
- `VDbCore.pas:445,1760-1769` - yeni `RotateWalAfterCommit`: yalniz
  `FWALEnabled` ve `FArchiveDir <> ''` iken `MaybeRotateWal(False)` cagirir.
  Adi ve yorumu, buraya yalniz ana dosya fsync edildikten sonra gelindigini
  belgeler.
- `VDbCore.pas:1752-1757` - `AppendBatchEnd(DoFlush=True)`:
  `VDbFlushStream(FS)` sonrasinda `RotateWalAfterCommit`.
- `VDbCore.pas:2524-2528` - `FinalizeInPlaceWrite`: yalniz `FSyncWrite=True`
  ise `RotateWalAfterCommit`; `SyncWrite=False` iken ana dosya kalici
  olmadigindan `.wal` kirpilmaz.
- `VDbCore.pas:4711-4718` - `CommitBatch` group commit: gercek
  `VDbFlushStream(FS)` sonrasinda `RotateWalAfterCommit`.
- `VDbCore.pas:5271-5275` - `WriteAheadWALCore` icindeki
  `MaybeRotateWal(False)` kaldirildi. Bu fonksiyon ana dosyaya yazimdan
  ONCE calisir; public WAL-only `WriteAheadWAL` artik aktif `.wal`i kirpmaz.
- `VDbCore.pas:5987-5993` - `MaybeRotateWal` yeni sira: kopya -> rename ->
  `VDbFlushDir(FArchiveDir)`; fsync basarisizsa `.wal` KIRPILMADAN cikilir.
  Ancak bundan sonra `fmCreate` ile yeni bos segment acilir.

**Davranis ozeti**
- Non-batch `Put`/`Delete` fsync yolu: `AppendBatchEnd(True)` -> ana fsync ->
  rotasyon. Group commit ertelenirse rotasyon yok.
- Yerinde yazim: yalniz `FSyncWrite=True` ise rotasyon.
- `CommitBatch` non-inplace: yalniz gercek fsync sonrasi rotasyon.
- `ReplayWAL`/`Recover` (`SkipWAL=True`) rotasyon tetiklemez.
- `VdbFlushDirForceFail=True` iken rename sonrasi durulur; `.wal` korunur
  (veri kaybi yok; tekrar denemede segment duplike olabilir).

**Yeniden uretim / kanit**
Test `tests/wal_crash/kv_wal_matrix.lpr` icine K9 eklendi:
`K9_WalArchiveOrder` (`TWalProbe` ile `VDbFlushDir` aninda `.wal` boyutunu
olcer; fsync hatasi senaryosu) ve `K9_WalOnlyDoesNotRotate` (public
`WriteAheadWAL` rotasyon yapmamali).

| Kosum | Sonuc |
|---|---|
| Eski `HEAD` agaci (`git archive`, K9'lu test) - `build/s9/kv_wal_red.out` | **43 PASS, 7 FAIL**: `k9a/wal-not-truncated-before-fsync` (boyut=0), `k9b/wal-kept-on-fsync-fail` (boyut=0), `k9c/no-rotate` (segment=2), `k9c/wal-records` (0), `k9c/wal-size` (0), `k9c/value1`, `k9c/value2` |
| Yeni kod Windows - `build/s9/kv_wal_green.out` | **50 PASS, 0 FAIL** |
| Yeni kod Linux (fpc 3.2.2, taze `/tmp/vdb_r29`) - `build/s9/linux_r29.out` | **50 PASS, 0 FAIL** |
| Windows hedefli 10 kapi (`kv_wal`, `wal_crash`, `wal_recovery`, `backup_restore`, `crash_points`, `multi_writer`, `wal_limit`, `repl_security`, `repl_v3`, `disk_index_crash`) | **10/10 PASS** |

**Kalan sinir (kapsam disi)**
- `MaybeRotateWal(True)` (BACKUP zorlamasi) fsync sirasini duzeltmeyi
  kullanir; ancak arsiv segmenti olusup fsync basarisiz olursa ayni segment
  numarasi tekrar denenebilir (R-16'dan kalan davranis).
- Public WAL-only `WriteAheadWAL` artik hic rotasyon yapmadigi icin, yalniz
  bu yolu kullanan istemcide arsiv buyumesi `MaybeRotateWal`/BACKUP cagrisina
  baglidir.

### 13.18.3 R-30 - Basarisiz `CommitBatch` WAL kayitlarini silmiyor: ROLLBACK edilen islem geri geliyor (P1)

**Durum:** DUZELTILDI (once CALISTIRILARAK DOGRULANDI)

**Dosya/satir (ilk bulgu)**
- `VDbCore.pas:4663-4665` - her kayit icin `AppendRec(..., SkipWAL=False)`
- `VDbCore.pas:4697-4720` - hata dalinda yalniz `FS.Size := savedSize`

**Mekanizma ve etki**
Ana dosya geri alinirken `.wal`'daki kayitlar birakiliyordu; WAL'da islem
siniri (commit isareti) olmadigi icin `ReplayWAL` bunlari uyguluyordu.
Kullanici `ROLLBACK` beklerken veri geri geliyordu (atomiklik ihlali).

**Duzeltme**
- `VDbCore.pas:389` - yeni `FWalGen: QWord` alani: aktif `.wal` segment
  nesli. Rotasyonda artar; geri alma yalniz ayni nesilde kirpar.
- `VDbCore.pas:453,1779-1803` - yeni `RollbackWalAfterFailedCommit(ASize,
  AGeneration)`: `FWalGen <> AGeneration` ise veya `.wal` yoksa cikar;
  `fs.Size := ASize` + `VDbFlushStream(fs)`. Kirpma fsync'li, yani crash'te
  eski uzunluk geri gelip kayitlari canlandiramaz.
- `VDbCore.pas:4699-4702` - `CommitBatch` fsync'ten ONCE
  `savedWalSize := CurrentWalSize; savedWalGen := FWalGen;` saklar.
- `VDbCore.pas:4784-4802` - hata dalinda ana dosya `savedSize`a alindiktan
  sonra `RollbackWalAfterFailedCommit` cagrilir. Kirpma hatasi sessiz
  yutulmaz: `ecIOError` ile orijinal hatayi da iceren mesaj firlatilir
  (`VDb: geri alma sonrasi WAL temizlenemedi: ...`).
- `VDbCore.pas:6055` - `MaybeRotateWal` basarili `fmCreate` sonrasi
  `Inc(FWalGen)`.
- `VDbCore.pas:6010` - `ReplayWAL` `.wal` okuma tutamaci
  `fmOpenRead or fmShareDenyNone`: Windows'ta `ReplayWAL` acikken
  `CurrentWalSize` ikinci tutamak acinca olusan paylasim ihlali giderildi.

**Yeniden uretim / kanit**
Test `tests/wal_crash/kv_wal_matrix.lpr` icine K10 eklendi:
`K10_FailedCommitWal`. `.undo` yolu dizin yapilarak commit'in deterministik
basarisiz olmasi saglanir; kontroller `setup-base`, `setup-big`, `setup-del`,
`setup-wal`, `commit-failed`, `wal-truncated`, `rolled-back`,
`rolled-back-2`, `replay`, `no-resurrect-1/2`, `baseline-kept`.

| Kosum | Sonuc |
|---|---|
| Eski `HEAD` agaci (`git archive`, K10'lu test) - `build/s9/kv_wal_r30_red.out` | **60 PASS, 2 FAIL**: `k10/wal-truncated` (boyut=4251, beklenen 4211), `k10/no-resurrect-1` (ROLLBACK edilen anahtar replay ile geri geldi) |
| Yeni kod Windows - `build/s9/kv_wal_r30_green.out` | **62 PASS, 0 FAIL, RESULT: PASS** |
| Yeni kod Linux (fpc 3.2.2, taze `/tmp/vdb_r30`) - `build/s9/linux_r30.out` | **62 PASS, 0 FAIL, RESULT: PASS, RC=0** |
| Windows hedefli 10 kapi (`kv_wal`, `wal_crash`, `wal_recovery`, `backup_restore`, `crash_points`, `multi_writer`, `wal_limit`, `repl_security`, `repl_v3`, `disk_index_crash`) | **10/10 PASS** |

**Kalan sinir (kapsam disi)**
- Kirpma yalniz ayni segment neslinde uygulanir; commit sirasinda rotasyon
  olmussa (bu yol `RotateWalAfterCommit`'i ancak basarili fsync sonrasi
  cagirir) eski kayitlar zaten arsivdedir ve bu fonksiyon onlara dokunmaz.
- WAL'da hala islem siniri (BATCHEND/COMMIT isareti) yoktur; bu duzeltme
  basarisiz batch'in kayitlarini boyut keserek temizler. Ileride WAL
  formatina commit isareti eklenirse bu kirpma yedek yol olarak kalabilir.


### 13.18.4 R-31 - `FinalizeInPlaceWrite` `SyncWrite=False` iken fsync'siz undo commit ediyor (P1)

**Durum:** DUZELTILDI (once CALISTIRILARAK DOGRULANDI)

**Dosya/satir (ilk bulgu)**
- `VDbCore.pas:2533-2562` - `FinalizeInPlaceWrite`: `if FSyncWrite` ise
  `VDbFlushStream(FS)`; degilse yalniz `FDirty := True;`. Her iki halde de
  hemen `VDbUndoCommit` -> `VDbUndoDelete`; `RotateWalAfterCommit` yalniz
  `FSyncWrite` dalinda.
- `VDbCore.pas:1557` - yerinde yazim yalniz `FInBatch and
  (FPending.Count > 1)` + bos span kosulunda devreye girer.
- `VDbCore.pas:4736-4739` - batch sonunda `FUsedInPlace` ise
  `FinalizeInPlaceWrite`; batch'in sadece-ekleme dali ise `SyncWrite'a
  BAKMADAN` fsync eder (P-DUR).

**Mekanizma ve etki**
`SyncWrite=False` iken cok satirli batch yerinde yazim yolunu secerse ana
dosya fsync EDILMEDEN undo commit edilip siliniyordu. Crash halinde ana
dosyada yarim/CRC'siz yerinde yazim kalir, geri alacak undo yoktur; `Recover`
yirtik kuyrugu keser ve onceki saglam veri de sessizce kaybolur. Ayni
`SyncWrite=False` batch'in append yolunda ise fsync kosulsuz yapildigi icin
tutarsizlik yalniz yerinde yazim dalindaydi.

**Duzeltme**
`FinalizeInPlaceWrite` artik ana dosyayi kosulsuz fsync eder; undo commit ve
`RotateWalAfterCommit` bu fsync'ten sonra gelir. Yerinde yazim optimizasyonu
(boş span yeniden kullanimi) korunur; bedeli `SyncWrite=False` batch basina
bir fsync'tir ve toplu commit zaten dayanikli olmak zorundadir.
- `VDbCore.pas:2541-2558` - R-31 aciklama yorumu; `VDbFlushStream(FS)` 2548,
  `FDirty := False` 2549, `FSyncWriteLast` 2550, `VDbUndoCommit` 2551-2552,
  `VDbUndoDelete` 2553, `RotateWalAfterCommit` 2558.
- `VDbSync.pas:14-16` - `TVdbFlushStreamHook` tipi + `VdbFlushStreamHook`
  degiskeni (test/kapi kancasi; uretimde nil).
- `VDbSync.pas:553-554` - `VDbFlushStream` fsync'ten once kancayi cagirir;
  kancasiz davranis degismez.
- `tests/wal_crash/kv_wal_matrix.lpr:596-701` - K11: `TStreamProbe` (596-618)
  fsync edilen akislarin boyutlarini toplar; `FileSizeNoOpen` (155) ana dosya
  TVDb tarafindan acik tutulurken `FindFirst` ile boyut verir.
  `K11_SyncWriteOffBatchDurable` (620-701) once `SyncWrite=True` ile bos span
  ve INPLACE basligi kurar, sonra `SyncWrite=False` ile cok satirli batch
  commit eder ve fsync boyutlari arasinda ana dosya boyutunu arar
  (`k11/main-fsync`), undo'nun silindigini (`k11/undo-removed`), veriyi
  (`k11/values`) ve yeniden acilisi (`k11/reopen`) dogrular.
- `tests/wal_crash/kv_wal_matrix.lpr:720` - K11 main'e eklendi.

**Kanit (kirmizi -> yesil)**

| Kosum | Sonuc |
|---|---|
| Eski HEAD `fdaa839`, ayni K11 + yalniz gozlem kancasi (`build\r31_old\tree\red_r31.out`) | **68 PASS / 1 FAIL** - `k11/main-fsync`: fsync boyutlari `[20,8160,8184,8204]`, db boyutu `4344` (yalniz undo fsync edilmis) |
| Yeni kod, Windows FPC 3.2.4 i386 | **69 PASS / 0 FAIL, RESULT: PASS** |
| Yeni kod, Linux fpc 3.2.2 ObjFPC (`build\s9\linux_r31.out`) | **69 PASS / 0 FAIL, RESULT: PASS, RC=0** |
| Windows hedefli 10 kapi (`kv_wal`, `wal_crash`, `wal_recovery`, `backup_restore`, `crash_points`, `multi_writer`, `wal_limit`, `repl_security`, `repl_v3`, `disk_index_crash`) | **10/10 PASS** |

**Kalan sinir (kapsam disi)**
- fsync'in yapildigi kanca ile gozlenir; gercek guc kesintisi simule edilmez
  (kirmizi kanit, fsync edilen akis kumesinin ana dosyayi icermedigini
  gosterir).
- `SyncWrite=False` iken cok satirli batch'te bir fsync bedeli vardir; tekil
  append yazimlarinda ek fsync yoktur, grup commit davranisi degismez.

### 13.18.5 R-32 - `RestoreFrom`/`Reopen` `DetectFormat` atliyor (P1)

**Durum:** DUZELTILDI (once CALISTIRILARAK DOGRULANDI)

**Ilk bulgu (duzeltme oncesi)**
- `VDbCore.pas:5103` - `ReplaceWith(tmp)` + `VDbFlushDir`
- `VDbCore.pas:1262-1276` - `Reopen` yalniz `Recover` cagiriyordu
- `VDbCore.pas:1144-1207` - normal `Open` yolu `DetectFormat` ile baslik
  CRC'si, surum ve `FDataStart` dogruluyordu

**Mekanizma ve etki**
Geri yukleme sonrasi baslik hic okunmuyordu; `FDataStart`/`FEncFlags` eski
dosyadan kaliyordu. Yanlis `FDataStart` ile `Recover` kayitlari okuyamaz,
"yirtik kuyruk" sayip dosyayi kirpar: sessiz veri kaybi. Bozuk baslik ise
sessizce kabul ediliyordu; basarisiz restore canli hedefi bozuk imajla
birakabiliyordu.

**Duzeltme**
- `VDbCore.pas:1288-1300` - `Reopen`, `Recover`'dan once `DetectFormat`
  cagiriyor; dogrulama hata verirse `FreeAndNil(FS); FLcked := False; raise;`
  ile dosya kapatilip kilit birakiliyor (boylece `ReplaceWith` `.bak`'tan geri
  donebiliyor).
- `VDbCore.pas:1342-1351` - `ReplaceWith` except dalinda yeni dosya
  dogrulanamadiysa hedefte birakilmiyor: `FileExists(bakPath)` ise mevcut hedef
  silinip `.bak` geri adlandiriliyor; adlandirma basarisizsa `ecIOError`.
- `VDbCore.pas:1352-1365` - geri alinan eski dosya yeniden acilip
  `DetectFormat` + `Recover` ile dogrulaniyor.
- Legacy (basliksiz) imajda `DetectFormat` -> `MigrateLegacy` ->
  ic ice `ReplaceWith(tmpPath)` akisi calisiyor; test bunu B29/B30 ile
  kapsiyor.

**Test**
- `tests/backup_restore/backup_restore.lpr:179` `DataBytes`;
  `:191` `CopyFromOffset` (basligi atip ham legacy imaj uretir).
- `:506-534` B25 kaynak + bozuk/legacy imaj hazirligi (`CorruptByte(R32Img, 12)`
  baslik CRC'si).
- `:553` B26 bozuk baslikli imaj reddedilmeli; `:554` B27 hedef korunmali;
  `:560` B28 basarisiz restore sonrasi yazilabilmeli; `:571` B29 basliksiz
  imaj restore edilmeli; `:572` B30 legacy satirlari korunmali.

**Kanit**

| Kosum | Sonuc |
|---|---|
| Eski HEAD `e42696c` (yalniz yeni test) | 28 PASS / 3 FAIL: B26 bozuk baslik kabul (`msg=` bos), B27 hedef bozuldu, B30 legacy satirlari kayboldu (20=False, 21=False) |
| Yeni Windows | 31 PASS / 0 FAIL |
| Linux fpc 3.2.2 | 31 PASS / 0 FAIL, RC=0 |
| Windows hedefli 10 kapi | 10/10 PASS (`backup_restore` dahil) |

**Kalan sinir (kapsam disi)**
- Gercek guc kesintisi simule edilmez; `ReplaceWith` + `.bak` + dizin fsync
  sirasinin crash davranisi ayri bir bulgu (R-34 ile iliskili) olarak kalir.
- Legacy migrasyonunda ic ice `ReplaceWith` calisir; test tek seviye legacy
  imaji kapsar, cok asamali zincir kapsanmaz.


### 13.18.6 R-33 - `FWalLSN` kalici degil, her acilista 1'den basliyor (P2)

**Durum:** DUZELTILDI (once CALISTIRILARAK DOGRULANDI)

**Ilk bulgu (duzeltme oncesi)**
- `VDbCore.pas:5220-5221` - `Inc(FWalLSN); h.LSN := FWalLSN;`
- `FWalLSN` baska yerde yalniz tanim (grep: 384, 5220, 5221)

**Etki**
Yeniden baslatma sonrasi LSN'ler tekrar eder; PITR/CDC/aralik secimi ve
"LSN artar" varsayimi gecersizlesir.

**Duzeltme**
- `VDbCore.pas:457-458` - private `MaxWalLsnInFile` / `LoadWalLsnFloor`
  bildirimleri.
- `VDbCore.pas:1831-1873` - `MaxWalLsnInFile`: `.wal` dosyasini
  `fmOpenRead or fmShareDenyNone` ile acar; magic, Flags (PUT/DEL), DEL'de
  `ValLen=0`, `ValLen <= VDB_MAX_VALUE`, kaydin dosyaya sigmasi ve CRC
  dogrulamasini ReplayWAL ile ayni kurallarla yapar. Yalniz gecerli
  kayitlarin en buyuk `h.LSN` degerini dondurur; bozuk/yirtik kuyrukta
  durur.
- `VDbCore.pas:1875-1900` - `LoadWalLsnFloor`: aktif `WalPath` varsa ve
  `FArchiveDir <> ''` ise `ListWalArchive` segmentlerini `ArchivePathFor`
  uzerinden tarar; `FWalLSN`'i bulunan en buyuk LSN'e yukseltir.
- `VDbCore.pas:2038-2043` - `Recover` ana `begin` blogunun basinda
  (ClearReadCache'ten once) `LoadWalLsnFloor` cagrilir; boylece ilk yeni
  WAL kaydi eski LSN'leri tekrar etmez.
- `VDbCore.pas:6240-6243` - `SetArchiveDir` sonunda `LoadWalLsnFloor`:
  arsiv Open'dan sonra ayarlanabildigi icin, yeniden baslatmada aktif
  `.wal` bosalmisken LSN tabani arsivden gelir.
- `VDbCore.pas:6359-6362` - `ApplySegment` uygulanan segmentteki en buyuk
  LSN'i sayaca tasir (`if h.LSN > FWalLSN then FWalLSN := h.LSN;`);
  PITR/`ApplyWalSegmentFile` sonrasi yeni kayitlar eski LSN uretmez.

**Test**
- `tests/wal_crash/kv_wal_matrix.lpr:705` `LastWalLsn` (tek `.wal`
  dosyasindaki son gecerli LSN); `:740` `MaxWalLsnInDir` (arsiv
  segmentlerinin maksimumu).
- `:764-833` `K12_LsnContinuesAfterRestart` iki asamali:
  - A) `Put(1)`, `Put(2)` sonrasi `k12/wal-written`; DB kapatilip yeni
    ornekle acilir, `Put(3)` sonrasi `k12/wal-lsn-monotonic`
    (`lsn2 > lsn1`).
  - B) `SetWalSegmentMax(1)` + `SetArchiveDir(arch)` ile `Put(10)`,
    `Put(11)` arsive tasinir, `k12/archive-written`; kapatilip
    `SetArchiveDir` ile yeniden acilir, `Put(12)` sonrasi
    `k12/archive-lsn-monotonic` (`arsiv max < yeni LSN`).
- `:855` main'de K11'den sonra `K12_LsnContinuesAfterRestart`.

**Kanit**

| Kosum | Sonuc |
|---|---|
| Eski HEAD `516b5be` (yalniz yeni test) | 71 PASS / 2 FAIL: `k12/wal-lsn-monotonic` (`once=2 sonra=1`), `k12/archive-lsn-monotonic` (`arsiv max=2 yeni=1`) |
| Yeni Windows | 73 PASS / 0 FAIL, `RESULT: PASS` |
| Linux fpc 3.2.2 | 73 PASS / 0 FAIL, `RESULT: PASS`, RC=0 |
| Windows hedefli 10 kapi | 10/10 PASS (`kv_wal`, `wal_crash`, `wal_recovery`, `backup_restore`, `crash_points`, `multi_writer`, `wal_limit`, `repl_security`, `repl_v3`, `disk_index_crash`) |

**Kalan sinir (kapsam disi)**
- LSN tabani `.wal` ve arsiv taramasina dayanir; ikisi de yoksa (replay
  `.wal`'i silmis ve arsiv kapali) sayac yine 0'dan baslar. Kesin kalici
  bir meta sayac ayri bir is olarak kalir.
- Gercek guc kesintisi simule edilmez; yeniden baslatma ayri `TVDb`
  ornegiyle modellenir.

### 13.18.7 R-34 - `.wal` ilk olusturulurken dizin girdisi fsync edilmiyor (P2)

**Durum:** DUZELTILDI (once CALISTIRILARAK DOGRULANDI)

**Ilk bulgu (dosya/satir)**
- `VDbCore.pas:5407-5424` (eski `5231-5240`) - `WriteAheadWALCore` yeni
  `.wal` dosyasini `fmCreate` ile aciyor, kaydi yazip `VDbFlushStream(fs)`
  ile fsync ediyor; ancak DIZIN girdisi (dosya adi) fsync edilmiyordu.

**Etki**
Ilk WAL kaydi fsync'li olsa da UNIX'te crash sonrasi dosya adi kaybolabilir;
o zaman kayit gorunmez olur ve ana dosyaya gecmis degisiklik WAL'siz kalir.

**Duzeltme**
- `VDbCore.pas:5389` - `newWal: Boolean;` alani.
- `VDbCore.pas:5392` - `newWal := False;`.
- `VDbCore.pas:5413-5419` - dosya yoksa dal `newWal := True` ve `fmCreate`;
  varsa `fmOpenReadWrite` (ekleme).
- `VDbCore.pas:5426-5436` - kayit yazilip `VDbFlushStream(fs)` yapildiktan
  SONRA, yalniz yeni dosyada `VDbFlushDir(ExtractFileDir(wp))` cagriliyor.
  Dizin fsync'i basarisizsa kayit geri aliniyor (`fs.Size := 0;
  VDbFlushStream(fs); Exit(False)`): ana dosyaya yazim yapilmaz ve basarisiz
  bildirilen islem replay ile geri gelmez.

**Test**
- `tests/wal_crash/kv_wal_matrix.lpr:626-647` - `TDirProbe` kancasi
  (`VdbFlushDirHook`) fsync edilen dizinleri toplar.
- `:868-905` - `K13_NewWalDirDurable`: temiz dizinde `WALEnabled := True`
  ile ilk `Put`; `k13/wal-created` `.wal` olustu, `k13/dir-fsync` kancada
  `.wal` dizini var, `k13/value` deger okunuyor.
- `:924` - main'de K13 cagrisi.

**Kanit**

| Kosum | Sonuc |
|---|---|
| Eski HEAD `de856b3` (yalniz yeni test) | 75 PASS / 1 FAIL: `k13/dir-fsync` - `fsync edilen dizinler=[]` |
| Yeni Windows | 76 PASS / 0 FAIL, `RESULT: PASS` |
| Linux fpc 3.2.2 | 76 PASS / 0 FAIL, `RESULT: PASS`, RC=0 |
| Windows hedefli 10 kapi | 10/10 PASS (`kv_wal`, `wal_crash`, `wal_recovery`, `backup_restore`, `crash_points`, `multi_writer`, `wal_limit`, `repl_security`, `repl_v3`, `disk_index_crash`) |

**Kalan sinir (kapsam disi)**
- Gercek guc kesintisi simule edilmez; dizin fsync sirasi kanca ile olculur.
- Dizin fsync'i basarisiz oldugunda dosya silinmez, yalniz kayit sifirlanir;
  bos `.wal` dosyasi kalabilir (replay icin zararsiz).

### 13.18.8 R-35 - `CommitBatch` `ClearSavepoints` cagirmiyor (P2)

**Durum:** DUZELTILDI (once CALISTIRILARAK DOGRULANDI)

**Ilk bulgu (duzeltme oncesi)**
- `VDbCore.pas:4613-4760` - `CommitBatch` (cagri yok)
- `VDbCore.pas:4762` - `AbortBatch` cagiriyor
- `VDbCore.pas:4909-4930` - `ClearSavepoints`

**Etki**
Onceki islemden kalan `IndexSnapshot` sonraki islemde
`RollbackToSavepoint` ile geri yuklenebilir: `FSeq` geri gider, offsetler
bayatlar; ayrica bellek sizintisi. Ayrica commit edilmis satirlar bayat
indeks kopyasi geri yuklendiginde indeksten dusuyordu (veri kaybi).

**Duzeltme**
- `VDbCore.pas:4909-4915` - `CommitBatch` `finally` blogunda, `TxnGateClose`
  sonrasi `ClearSavepoints;` cagriliyor. Hem basari hem hata dalinda calisir;
  `if committed then MaybeAutoCompact;` oncesine yerlestirildi.
- `VDbCore.pas:4948` - `AbortBatch` zaten `ClearSavepoints` cagiriyordu
  (degismedi).
- `VDbCore.pas:5095` - `ClearSavepoints` govdesi (degismedi): `IndexSnapshot`
  serbest birakir ve `FSavepoints.Clear` yapar; kilidi cagiran tutar.

**Test**
- `tests/wal_crash/kv_wal_matrix.lpr:910` `K14_CommitClearsSavepoints`.
- `:932` `k14/commit-values` (commit sonrasi 1,2,3 okunur).
- `:951` `k14/stale-savepoint-gone` - commit'ten once alinan `sp` savepoint'i
  yeni islemde `RollbackToSavepoint` ile reddedilmeli (`ecSavepointNotFound`).
- `:953` `k14/data-intact` - bayat savepoint geri yuklemesi commit edilmis
  satirlari bozmamali.
- `:966` `k14/reopen` - yeniden acilista 1,2,3 durur, yarim kalan 4 yok.
- `:995` main'e eklendi.

**Kanit**

| Kosum | Sonuc |
|---|---|
| Eski HEAD `efd5d25` (yalniz yeni test) | 78 PASS / 2 FAIL: `k14/stale-savepoint-gone` (onceki islemin savepoint'i hala gecerli), `k14/data-intact` (bayat savepoint commit edilmis satirlari bozdu) |
| Yeni Windows | 80 PASS / 0 FAIL |
| Linux fpc 3.2.2 | 80 PASS / 0 FAIL, RC=0 |
| Windows hedefli 10 kapi | 10/10 PASS |

**Kalan sinir (kapsam disi)**
- SQL katmani (`TVTableDb`) kendi savepoint listesini zaten temizliyordu;
  R-35 ham `TVDb` API'sindeki sizintiyi kapatir. Test dogrudan `TVDb`
  API'sini kullanir, SQL oturumlari arasi senaryo ayrica kapsanmaz.
- Savepoint'lerin es zamanli iki is parcacigi arasinda paylasilmasi
  desteklenmez (tek yazma kilidi ile serilestirilir).

### 13.18.9 R-36 - `RebuildTableKeys` kilitsiz tarama listeleri serbest birakiyor (P2, guven dusuk)

**Durum:** DUZELTILDI (once CALISTIRILARAK DOGRULANDI)

**Ilk bulgu (dosya/satir, duzeltme oncesi)**
- `VDbCore.pas:3782` - `ScanSnapshot` icinde `if FTableKeysDirty then RebuildTableKeys;`
  cagrisi `FLock` ALINMADAN yapiliyordu; hemen ardindan `FTableKeys` listeleri
  kilitsiz dolasiliyordu.
- `VDbCore.pas:4055` - `ScanRawIter` icinde ayni kilitsiz kurulum + dolasim.
- `VDbCore.pas:3577-3589` - `ClearTableKeys` listeleri `Free` ediyor, kilit
  almiyor; `RebuildTableKeys` de kilitsiz cagriliyordu.
- `VDbCore.pas:4413-4418` / `4390-4397` - `PrepareRawScan` kurulumu kilitli
  olsa da `Visit` kapanisi listeleri kilit disinda dolasip `tl.Count` okuyordu.
- `VDbCore.pas:4315-4320` - `TableKeyCount` `tl.Count` degerini kilitsiz okuyordu.

**Etki**
Iki paralel okuyucu (`ScanAll`/`ScanSnapshot`) ayni anda `FTableKeysDirty`
gorup `RebuildTableKeys` cagirabiliyor; biri listeleri `Free` ederken digeri
uzerinde dolasiyor -> use-after-free, `EArgumentOutOfRangeException` veya
sessiz yanlis satir sayisi. Yazici gerekmez; iki SELECT yeterli. Ayrica
`ClearTableKeys` icindeki erken `FTableKeysDirty := False` yarim kurulmus
listeyi "gecerli" gosteriyordu.

**Duzeltme**
- `VDbCore.pas:492-493` - yeni private bildirim
  `function CopyTableKeyList(TableId: Integer; out Keys: TQWordArray): Boolean;`
- `VDbCore.pas:3630-3655` - govde: `EnsureTableKeys` (kirliyse `FLock`
  altinda tek kez kurar) -> `FLock.Enter` -> listeyi `TQWordArray`'e kopyalar
  -> `FLock.Leave`. Kopya, liste `Free` edilse bile gecerlidir.
- `VDbCore.pas:3582-3597` - `ClearTableKeys` artik `FTableKeysDirty := False`
  YAPMIYOR (erken-False hatasi kaldirildi).
- `VDbCore.pas:3599-3628` - `RebuildTableKeys` bayragi yalnizca kurulum
  TAMAMEN bittikten sonra (veya `FRowTagFunc = nil` dalinda) dusuruyor.
- `VDbCore.pas:3828-3829` - `ScanSnapshot` `CopyTableKeyList(TableFilter,
  tkMain)` + `CopyTableKeyList(-1, tkUnlabeled)`; donguler yerel kopyalar
  uzerinde.
- `VDbCore.pas:4105-4106` - `ScanRawIter` ayni kopyalama; `direct`
  heuristigi korunuyor (`hasMain` yoksa `direct := True`).
- `VDbCore.pas:4483-4484` - `PrepareRawScan` ayni kopyalama; `cap` hesabi ve
  `VisitSource` yerel diziler uzerinden.
- `VDbCore.pas:4365+` - `TableKeyCount` `tl.Count` okumasini `FLock` altina
  aliyor.
- `ClearTableKeys` / `RebuildTableKeys` artik yalniz `EnsureTableKeys` (ve
  `PrepareRawScan`) uzerinden, yani `FLock` altinda cagriliyor.

**Test**
- `tests/wal_crash/kv_wal_matrix.lpr:44-46` - `K15_ROWS = 8000`,
  `K15_SCAN_THREADS = 3`, `K15_SCANS_PER_THREAD = 60`.
- `:990-1046` - `TScanRacer` is parcacigi: her turda `FDb.ScanAll(...)`,
  satir sayisini dogrular; istisna/yanlis sayi `GRaceErr`/`GRaceBad`'a yazilir.
- `:1049-1110` - `K15_TableKeysRaceSafe`: `RowTagFunc := TagAll`, 8000 kayit,
  ardindan 3 okuyucu paralel 60'ar tarama; ana is parcacigi bu sirada
  `RowTagFunc` atayip `FTableKeysDirty`'yi surekli True'ya cekiyor (yarisi
  zorlar). Kontroller `k15/setup`, `k15/no-exception`, `k15/counts`,
  `k15/scans-ran`, `k15/final-scan`, `k15/data-intact`.
- `:1134` - main'de cagri (K14'ten sonra).

**Kanit**

| Kosum | Sonuc |
|---|---|
| Eski HEAD `31e9b2f` (yalniz yeni test) | 84 PASS / 2 FAIL: `k15/no-exception` (tarama is parcacigi istisna verdi: 1), `k15/counts` (yanlis satir sayisi: 3/134); tanilama satirlari `k15/bad-count` (beklenen 8000, gelen 2992 / 5516 / 7801) ve `EArgumentOutOfRangeException` |
| Yeni Windows | 86 PASS / 0 FAIL, RESULT: PASS |
| Linux fpc 3.2.2 | 86 PASS / 0 FAIL, RESULT: PASS, RC=0 |
| Windows hedefli 10 kapi | 10/10 PASS |

**Kalan sinir (kapsam disi)**
- `FIndex`'in kilitsiz dolasimi bu bulgunun disinda (onceki tasarim; ayri
  bulgu gerekir).
- Kopyalama liste basina O(tablo) bellek ayirir; cok buyuk tablolarda tarama
  basina ek maliyet (dogruluk icin kabul edildi).
- Gercek guc kesintisi simule edilmez.

**Ek (R-36b) - Linux'ta konumsal okuma yarisi**

R-36 commit'inden sonra K15 Linux'ta FLAKY cikti: `k15/counts` 135/180,
`k15/bad-count` degerleri 0 / 64 / 1097. Enstrumantasyon, anahtar listesi
kopyalarinin DOGRU oldugunu gosterdi (`hasMain`/`hasUnlab` True, sozluk dolu);
kayiplar P-13 dosya okuma fazinda oluyordu.

Kok neden: `VDbPosRead` tasinabilir (UNIX) dali `FileSeek(H, Offset) +
FileRead(H, ...)` kullaniyordu; ikisi de dosyanin PAYLASILAN konum belirtecini
tasinir. Ayni handle uzerinde paralel iki tarama seek/read'i ic ice gecirince
kayitlar yanlis ofsetten okunuyor, `h.Magic`/`h.Key` uyusmuyor ve kayit
SESSIZCE atlaniyordu (bolum 3911-3916'daki "sessiz atla" kurali). Windows'ta
OVERLAPPED offset kullanildigi icin yaris yoktu; bu yuzden K15 Windows'ta
yesildi.

Duzeltme:
- `VDbCore.pas:3075-3092` - UNIX `VDbPosRead` artik POSIX `FpPRead`
  (= pread): konum belirtecini KULLANMAZ, paralel okumalar guvenli; hata
  halinde -1 donup cagiranin eski yoluna birakiyor. `implementation uses`
  satirina `{$IFDEF UNIX}BaseUnix{$ENDIF}` eklendi (`VDbCore.pas:873-874`).

Kanit (ayni test dosyasi, yalniz `VDbCore.pas` farki):
| Kosum | Sonuc |
|---|---|
| Linux, pread oncesi (3 kosu) | 101/1 FAIL (`k15/counts` 135/180), 102/0 PASS, 101/1 FAIL (`k15/counts` 16/180; gelen 0/64/1097) |
| Linux, pread sonrasi (3 ardisik kosu) | 102/0 PASS, RESULT: PASS, RC=0 (her biri) |
| Windows, pread sonrasi | 102/0 PASS, RESULT: PASS |
| Windows hedefli 10 kapi | 10/10 PASS |

Kalan sinir: mmap okuma yolu (`mmap`/`CheckReadImage`) bu duzeltmenin
disinda; K15 onu kullanmiyor.

### 13.18.10 R-37 - `RekeyWithPassword` yeni `.key`'i DB degismeden once kuruyor (P3)

**Durum:** DUZELTILDI (once CALISTIRILARAK DOGRULANDI)

**Dosya/satir (ilk bulgu)**
- `VDbCore.pas:5596-5700` - `RekeyWithPassword` tmp DB'yi yaziyor, `.key`
  dosyasini kosulsuz yeni anahtarla kuruyor, sonra `ReplaceWith(tmpPath)`
  cagiriyordu. Hata halinde `.key` geri alinmiyordu.

**Etki**
`ReplaceWith` basarisiz olursa DB eski sifreyle sifreli kalir ama yeni
`.key` yazilmis olur: DB bir daha acilamaz (veri erisilemez). Ayrica
`.odb.tmp` ve eski `.key` yedegi diskte kalirdi.

**Duzeltme**
- `VDbCore.pas:5696-5711` - `.key` degisimi korumali: once mevcut `KeyPath`
  `KeyPath + '.bak'`e tasiniyor (basarisizsa `ecIOError`), sonra
  `keyTmp -> KeyPath` rename ediliyor (basarisizsa `.bak` geri konup
  `ecIOError`).
- `VDbCore.pas:5712-5734` - `try` icinde `.key` dizini `VDbFlushDir` ile
  fsync edilip `ReplaceWith(tmpPath)` cagriliyor; `except` dalinda
  `.odb.tmp` siliniyor, yeni `.key` silinip `.bak` geri adlandiriliyor
  (silme/adlandirma basarisizsa orijinal hata mesajini de iceren
  `ecIOError`), sonra orijinal istisna yeniden atiliyor.
- `VDbCore.pas:5735-5737` - basarili yolda `.key.bak` siliniyor (eski
  parola diskte kalmaz).
- `VDbCore.pas:873-874` - (R-36b ile ayni commit) `implementation uses`:
  `{$IFDEF UNIX}BaseUnix{$ENDIF}`.

**Test**
- `tests/wal_crash/kv_wal_matrix.lpr:1118-1216` - `K16_RekeyRestoresKeyOnFailure`.
  Deterministik hata: `ForceDirectories(dbPath + '.bak')` (`.bak` adini DIZIN
  yapar; `ReplaceWith` icindeki `RenameFile(FPath, bakPath)` kesin basarisiz).
  Kontroller: `k16/keyfile` (1137), `k16/encrypted` (1139), `k16/load-key`
  (1153), `k16/failed-rekey-raised` (1165), `k16/key-restored` (1167),
  `k16/no-stale-key-bak` (1168), `k16/no-temp-key` (1170),
  `k16/no-temp-db` (1171), `k16/db-intact` (1172), `k16/old-password-works`
  (1181), `k16/new-password-rejected` (1183), `k16/rekey-load` (1195),
  `k16/rekey-ok` (1197), `k16/old-password-gone` (1199),
  `k16/rekey-value` (1201), `k16/reopen-new-key` (1210).
- Main'de `K15_TableKeysRaceSafe` sonrasi cagriliyor.

**Kanit**

| Kosum | Sonuc |
|---|---|
| Eski HEAD `548a28b` (yalniz yeni test) | 93 PASS / 6 FAIL: `k16/no-stale-key-bak` (eski `.key` yedegi kaldi), `k16/no-temp-db` (`.odb.tmp` kaldi), `k16/old-password-works` (eski parola `.key`'i acmadi), `k16/new-password-rejected` (yeni parola acti), `k16/rekey-load` (eski parola yuklenemedi), ardindan `EVDbException: VDb: once anahtar yukle` |
| Yeni Windows | 102 PASS / 0 FAIL, RESULT: PASS |
| Linux fpc 3.2.2 (3 ardisik kosu) | 102 PASS / 0 FAIL, RESULT: PASS, RC=0 (her biri) |
| Windows hedefli 10 kapi | 10/10 PASS (`kv_wal` dahil) |

**Kalan sinir (kapsam disi)**
- REKEY `.key` + DB degisimi iki ayri adimdir; ikisi arasinda guc kesintisi
  olursa `.key.bak` ile elle kurtarma gerekir (otomatik kurtarma yok).
- Sifreli kolon anahtari (`<db>.colkey`) REKEY kapsaminda degil (mevcut
  davranis korunuyor).

### 13.18.11 R-38 - `Verify` BATCHEND/commit sart kosmuyor (P3)

**Durum:** DUZELTILDI (once CALISTIRILARAK DOGRULANDI)

**Ilk bulgu (dosya/satir)**
- `VDbCore.pas:6708-6882` (R-38 oncesi) - `TVDb.Verify`: tum kayitlari
  (magic/CRC/uzunluk/seq/blog CRC) dogruluyor, ancak "son BATCHEND'den
  sonra commit edilmemis kayit var mi" sorusunu HIC sormuyordu.
- `VDbCore.pas:2050-2222` - `Recover` ise tam bu soruyu soruyor:
  `sawBatchEnd`/`committed`/`committedThrough` ile kuyrugu kesiyor.

**Etki (olculdu, tahmin degil)**
`Verify` yalniz ACIK veritabaninda cagrilabiliyordu ve `Open` her zaman
`Recover` cagirdigi icin, commit edilmemis kuyruk Verify'a hic ulasmiyordu:
`Open` kuyrugu sessizce kirpiyor, hemen ardindan `Verify` "OK" diyordu.
Yani yarim commit sonrasi veri kaybi ne hata ne uyari uretiyordu; ayrica
kapali bir dosya (yedek/arsiv kopyasi) icin "acmadan dogrula" yolu yoktu.

**Duzeltme**
- `VDbCore.pas:6716` - `TVDb.VerifyStream(S: TFileStream; out Report)`:
  dogrulama cekirdegi ayristirildi (kilit/CheckOpen yok), boylece acik
  dosya uzerinde de kapali dosya uzerinde de ayni mantik kosuyor.
- `VDbCore.pas:6800-6872` - Recover ile ayni kapsam takibi: blok
  footer'inda `if committed then committedThrough := next`; BATCHEND'de
  `committed := True; sawBatchEnd := True; committedThrough := next`;
  diger her kayitta `committed := False`.
- `VDbCore.pas:6903-6912` - rapor uretmeden ONCE (blok footer kontrolunden
  de once):
  ```pascal
  if sawBatchEnd and (committedThrough < fsize) then
  begin
    Report := Format('COMMIT YOK: %d byte commit edilmemis kuyruk ' +
      '(acilista kirpilacak; son commit @%d)', [fsize - committedThrough,
      committedThrough]);
    Exit;   // Result False
  end;
  ```
- `VDbCore.pas:6917` - `TVDb.Verify` artik yalniz `CheckOpen` + kilit +
  `VerifyStream(FS, Report)`.
- `VDbCore.pas:6929` - yeni public `TVDb.VerifyPath(const APath; out
  Report)`: dosyayi `fmOpenRead or fmShareDenyNone` ile acar, `Recover`
  CALISTIRMAZ ve dosyayi KIRPMAZ; yedek/arsiv kopyasi acilmadan
  dogrulanabiliyor. Dosya yoksa `BOZUK: dosya yok: ...`, acilamazsa
  `BOZUK: dosya acilamadi: ...`.

**Test** (`tests/wal_crash/kv_wal_matrix.lpr`)
- `:1235` `K17Parse` - ham dosyayi kayit kayit ayristirir
  (`K17_HDR = 29`, ValLen @24, Flags @28).
- `:1274` `K17MakeUncommitted` - gercek DB dosyasindan, son BATCHEND'i
  atip yerine ayni blogun yeni footer'ini yazan bozuk kopya uretir
  (footer CRC'si `VDbCrc32*` ile yeniden hesaplanir).
- `:1330` `K17_VerifyReportsUncommittedTail` - `k17/setup`,
  `k17/clean-ok` (temiz dosya `OK`), `k17/missing` (olmayan dosya),
  `k17/craft`, `k17/uncommitted-detected` (`COMMIT YOK` + False).
- `:1403` main'de K16'dan sonra cagrilir.

**Kanit**

| Kosum | Sonuc |
|---|---|
| Eski HEAD `bf5eadd` (yalniz yeni API'siz probe) | `probe38`: `verify=TRUE count=1 report=OK kayit=2 ...` -> commit edilmemis 2 kayit sessizce kirpildi, Verify "OK" dedi |
| Yeni Windows | 107 PASS / 0 FAIL (`k17/*` bes kontrol PASS) |
| Linux fpc 3.2.2 | 107 PASS / 0 FAIL, RC=0 |
| Windows hedefli 10 kapi | 10/10 PASS (`KOSAN KAPI: 10`, `SONUC: PASS`) |

Kirmizi kanit notu: eski agacta `VerifyPath` bulunmadigi icin yeni test
derlenemez; bu yuzden kirmizi kanit, eski API ile ayni senaryoyu kuran
`build\r38_old\probe38.lpr` ile alinmistir (cikti yukarida).

**Kalan sinir**
- `Verify` hala yalniz acik DB'de anlamli; kapali dosya icin `VerifyPath`
  kullanilmali (API ayrimi belgelendi).
- Yarim commit tespiti BATCHEND varligina dayanir; ileride WAL'da commit
  isareti eklenirse ayni kapsam mantigi oraya da tasinmali.
- `VerifyPath` dosyayi kopyalamaz; dogrulama sirasinda baska bir surec
  yazarsa sonuc o anki imaja aittir.

### 13.18.12 R-39 - `NowUnixMS` gercek milisaniye degil (P3)

**Durum:** DUZELTILDI (once CALISTIRILARAK DOGRULANDI)

**Ilk bulgu**
- `VDbCore.pas:5817-5824` (eski) - `a := DateTimeToUnix(Now) * 1000;`
  saniye cozunurlugu veriyordu; ayni saniyedeki tum WAL kayitlari ayni
  `WalStamp` degerini tasiyordu.
- PITR hedefi (`AStopStamp`, `ApplySegment`) bu yuzden 1 saniyeye kadar
  kayiyordu; CDC/zaman araligi secimi de ayni cozunurluge takiliyordu.

**Duzeltme**
- `VDbCore.pas:6135-6149` - `TVDb.NowUnixMS` artik
  `Int64(DateTimeToUnix(t)) * 1000 + MilliSecondOfTheSecond(t)` dondurur;
  `t := Now` tek kez okunur, saniye ve ms bilesenleri ayni andan gelir
  (R-39 yorumu 6136-6140). Negatif deger 0'a kenetlenir. `DateUtils`
  zaten interface `uses` listesinde.
- Denenen ve geri alinan yol: Windows `GetSystemTimeAsFileTime` +
  implementation `uses`'a `Windows` birimi; `Windows` birimi SyncObjs'in
  `TCriticalSection` tanimiyla cakisti (`identifier idents no member
  "Create"`). Bu yol tamamen kaldirildi, uses listesi degismedi.
- Kayit bicimi DEGISMEDI: `WalStamp` zaten QWord ms alani ve CRC'ye dahil;
  yalnizca uretilen degerin cozunurlugu arttı. Eski `.wal` dosyalari
  okunmaya devam eder.

**Test**
- `tests/wal_crash/kv_wal_matrix.lpr:51` `OFF_STAMP = 29` (KV_HDR = 37).
- `:802-838` `WalStampsOf` - `.wal` dosyasindaki gecerli kayitlarin
  `WalStamp` degerlerini toplar (magic + uzunluk siniri).
- `:839-880` `K18_WalStampMillisecond` - `WALEnabled := True` ile uc kayit
  yazar, aralarinda `Sleep(25)`; `k18/wal-records` en az 3 kayit ister;
  `k18/ms-resolution` ardisik damga farklarinin 3..900 ms araliginda
  olmasini ister (saniye cozunurlugunde fark 0 cikar).
- `:1487` main'de K17 sonrasi cagrilir.

**Kanit**

| Kosum | Sonuc |
|---|---|
| Eski HEAD `49ea3ff` (yalniz yeni test) | 108 PASS / 1 FAIL: `k18/ms-resolution - delta1=0 delta2=0 damgalar=[1796367589000,1796367589000,1796367589000]` |
| Yeni Windows | 109 PASS / 0 FAIL, `RESULT: PASS` |
| Linux fpc 3.2.2 | 109 PASS / 0 FAIL, `RESULT: PASS`, RC=0 |
| Windows hedefli 10 kapi | 10/10 PASS (`wal_recovery` 27/0, `backup_restore` 31/0, `crash_points` 36/0, `multi_writer` 12/0, `wal_limit` 19/0, `repl_security` 18/0, `repl_v3` 82/0, `disk_index_crash` 56/0) |

**Kalan sinir (kapsam disi)**
- Damga duvar saatinden gelir; sistem saati geri sicrarsa monotonik
  olmayabilir (LSN monotonikligi R-33 ile ayri guvence altinda).
- Hassasiyet platformun `Now` cozunurlugune baglidir (FPC Windows'ta ~ms,
  bazi sistemlerde daha kaba); test 3 ms alt siniriyla bu farki tolere eder.
- `NowUnixMS` her cagride bir sistem saati okumasi yapar; R-39 oncesi de
  ayni maliyet vardi, ek maliyet yok.


### 13.18.13 R-40 - `AcquireDataWrite` kilit yukseltmesi `try` disinda: busy'de kilit kaybi (P1)

**Durum:** DUZELTILDI (once CALISTIRILARAK DOGRULANDI)

**Ilk bulgu**
- `VDbPageStore.pas:2900-2944` (eski) - `AcquireDataWrite`
- `VDbPageStore.pas:2916-2925` (eski) - paylasimli kilit birakilir,
  `LockExclusive` ic `try` disinda cagrilir
- `VDbPageStore.pas:2928-2938` (eski) - temizlik yalniz
  `RefreshIfStaleForce` istisnasini yakalar
- `VDbBackendV3.pas:2461-2466` - arka plan checkpoint cagiran istisnayi
  bilincli yutuyor (erteleme)

**Mekanizma ve etki**
`LockExclusive` busy nedeniyle istisna atarsa paylasimli kilit zaten
birakilmis, `FReadDepth > 0` kalmis olur. Sonraki `ReleaseRead` "hala ic
ice" sanip kilidi hic birakmaz; okumalar kilitsiz, yazmalar korumasiz
devam eder. Ayni surecte ikinci el (backend) istisnayi yuttugu icin hata
gorunmez.

**Duzeltme**
- `VDbPageStore.pas:2922-2937` - `LockExclusive` artik ic `try`/`except`
  icinde. Busy dalinda `FReadDepth > 0` ise `TakeSharedLock` ile
  paylasimli kilit geri alinir ve `FLockedShared`/`FLocked` defteri
  hizalanir; istisna `raise` ile yukari tasinir.
- Mevcut kod tabani deseni birebir izlendi (`AcquireWrite`
  2467-2482, `RefreshUnderExclusive` 1996-2023, `EndIoWrite`
  2127-2131): kosulsuz `if FReadDepth > 0 then ... TakeSharedLock`.
  Yeni bir `hadShared` bayragi eklenmedi; fail-closed dal R-41'in konusu.
- Cagiranlar degistirilmedi: arka plan checkpoint
  (`VDbBackendV3.pas:2499-2562`) ve kapanis checkpoint
  (`VDbPageEngine.pas:1099-1134`) busy'de islemi bilincli erteler.
  Store duzeyinde defter tutarli kaldigi icin bu yutma artik kilitsiz
  okumaya yol acmaz; veri WAL'de kalir.

**Test**
- Yeni kapi: `tests/lock_upgrade_fail/lock_upgrade_fail.lpr` (LU0-LU11).
- `:145-193` yaris yok, deterministik: B `AcquireRead` ile paylasimli
  kilidi tutar; ayni dosyaya ikinci handle (C) paylasimli kilit alir
  (paylasimli+paylasimli uyumlu), boylece B'nin tam kilit istegi kesin
  bloklanir. `B.AcquireDataWrite` 200 ms `BusyTimeoutMs` ile cagrilir.
- `:197-199` **LU6** kurtarma sonrasi taze handle tam kilidi ALAMAMALI:
  asil kirmizi->yesil ayrimi. `:201-203` LU7 taze handle paylasimli
  kilidi alabilmeli (sizan tam kilit yok). `:205-211` LU8 (Windows)
  defter kaniti. `:214-227` `ReleaseRead` sonrasi LU9/LU10.
- Linux'ta `VDbLockHeld`/`LockBookProbe` flock'u gormedigi icin defter
  kaniti Windows'a kosullu; OS probe (LU6) platformdan bagimsiz.

**Kanit**

| Kosum | Sonuc |
|---|---|
| Eski HEAD `67954bc` (yalniz yeni test) | 10 PASS / 2 FAIL: `LU6 ... alindi=True`, `LU8 ... defter=False` |
| Yeni Windows | 12 PASS / 0 FAIL (`LU4` mesaji `gecen=203 ms`) |
| Linux fpc 3.2.2 | 10 PASS / 0 FAIL, RC=0 (LU8/LU10 Windows-only) |
| Windows ObjFPC (run_gates bayraklari) | 12 PASS / 0 FAIL |
| Windows hedefli 10 kapi | 10/10 PASS (`KOSAN KAPI: 10`, `SONUC: PASS`) |

Kapi `tests/run_gates.sh`'e kaydedildi (`build_gate lock_upgrade_fail`,
`run_gate lock_upgrade_fail`).

**Kalan sinir (kapsam disi)**
- Ayni korumasiz `LockExclusive` deseni `EnsureIoWrite`
  (`VDbPageStore.pas:2092-2112`) ve `RefreshUnderExclusive`
  (`1991-2026`) icinde de var; R-40 yalniz `AcquireDataWrite` yolunu
  kapatir.
- `TakeSharedLock` basarisiz olursa (paylasimli kilit geri alinamazsa)
  yine de sessiz kalir; bu R-41'in fail-closed kapsamidir.

### 13.18.14 R-41 - `ReleaseWrite`/`ReleaseDataWrite` sabit 5000 ms bekliyor, hatayi yutuyor (P2)

**Durum:** DUZELTILDI (once CALISTIRILARAK DOGRULANDI)

**Ilk bulgu**
- `VDbPageStore.pas:2724-2734` (eski) - `ReleaseWrite` paylasimli
  kilidi geri alma blogu
- `VDbPageStore.pas:2971-2981` (eski) - `ReleaseDataWrite` ayni blok
- `VDbPageStore.pas:1785-1800` - `TakeSharedLock` basarisizlikta `False`
  doner, istisna atmaz

**Mekanizma ve etki**
Tam kilit birakildiktan sonra paylasimli kilidi geri alma denemesi
sabit 5000 ms donguyle yapiliyor, oturumun `FBusyMs` butcesi yok
sayiliyordu. `VDbLockStream` basarisiz olursa donus degeri kontrol
edilmiyordu: istisna atilmiyor, `FLockedShared`/`FLocked` bayat
(`True`) kaliyor, oturum gercekte kilit yokken kilitli sanip kilitsiz
okumaya devam ediyordu. Kilit sessizce kayboluyordu; yavas baglanti
kuran bir yazar butceyi 5 s'ye cikarip gecikmeyi de buyutuyordu.

**Duzeltme**
- `VDbPageStore.pas:2731-2751` - `ReleaseWrite`: sabit dongu kaldirildi;
  geri alma `TakeSharedLock` ile `FBusyMs` butcesinde denenir. Basarisizsa
  `NoteL('rw:sh-yok')` + `EVdbPageStore` fail-closed istisnasi atilir
  (`veritabani mesgul: paylasimli kilit %d ms icinde geri alinamadi`).
- `VDbPageStore.pas:2999-3015` - `ReleaseDataWrite`: ayni desen
  (`rdw:sh-yok`).
- Defter tutarliligi: basarisizlikta `FLockedShared`/`FLocked` `False`
  kalir (kilit gercekten yok); `FReadDepth` kapanmamis OKUMA KAPSAMINI
  gosterir, kilit sahipligini degil (bkz. `AcquireRead`'in `FHoldDepth`
  yolu). Boylece `ReleaseRead` derinligi dogru kapatir ve kilit
  iddiasinda bulunmaz.
- Test kancasi: `FOnAfterWriteUnlock` (`VDbPageStore.pas:390-391`) ve
  `OnAfterWriteUnlock` property (`674-675`). Tam kilit birakildiktan
  hemen sonra, paylasimli kilit geri alinmadan once cagrilir; yalniz
  fail-closed yolunu deterministik sinamak icindir, uretimde atanmaz.

**Test**
- Yeni kapi: `tests/lock_release_fail/lock_release_fail.lpr` (LD0-LD13,
  LW0-LW13; ayni senaryo `AcquireDataWrite` ve `AcquireWrite` icin).
- `:132` `RunScenario`: `OpenEx(..., 200)` → `AcquireWriteHold` →
  `AcquireRead` → yazma penceresi → `:202-204` taze handle tam kilidi
  ALAMAZ (gercek EX kaniti).
- `:207-235` kanca tam kilidi alir; `ReleaseWrite`/`ReleaseDataWrite`
  cagrisi `FBusyMs=200` ile bloklanir. Kontroller: P4 istisna atti,
  P5 gecen < 3000 ms (eski 5000), P6 kanca gercekten blokladi, P7 mesaj
  "geri alinamadi", P8 `rd=1` korundu, P9 defter kilit iddia etmiyor,
  P10 sizan kilit yok, P11-P13 temizlik.

**Kanit**

| Kosum | Sonuc |
|---|---|
| Eski davranis (iki release blogu gecici geri alindi, kanca korundu) | 24 PASS / 8 FAIL: `LD4/LW4 gecen=5000 ms mesaj=[]`, `LD5/LW5`, `LD7/LW7` |
| Yeni Windows | 30 PASS / 0 FAIL (`LD4 gecen=219 ms`, `LW4 gecen=203 ms`) |
| Linux fpc 3.2.2 | 30 PASS / 0 FAIL, RC=0 |
| Windows ObjFPC (run_gates bayraklari) | 30 PASS / 0 FAIL |
| Windows hedefli 10 kapi | 10/10 PASS (`KOSAN KAPI: 10`, `SONUC: PASS`) |

Kirmizi kanit `git archive` yerine ayni agacta iki release blogunun eski
haline dondurulmesiyle alindi: kanca eski agacta bulunmadigi icin eski
agac gercek hatayi sinayamazdi; senaryo ve kontroller degismedi.

Kapi `tests/run_gates.sh`'e kaydedildi (`build_gate lock_release_fail`,
`run_gate lock_release_fail`).

**Kalan sinir (kapsam disi)**
- Fail-closed istisnadan sonra oturum icin "poison" bayragi yok; cagiran
  istisnayi oturum icin fatal kabul etmelidir. `CommitBatch`
  (`VDbBackendV3.pas`) istisnayi yukari tasir; arka plan/kapanis
  checkpoint yollari bunu bilincli erteler.
- R-42 ayni kilit yollarinda `FReadDepth`'i kosulsuz sifirlayarak
  defter modelini ayrica bozar; R-41 bunu duzeltmez.

### 13.18.15 R-42 - `AcquireWrite` yukseltme kurtarma dali olu kod (P3)

**Durum:** DUZELTILDI (once CALISTIRILARAK DOGRULANDI)

**Ilk bulgu** (duzeltme oncesi satir numaralari)
- `VDbPageStore.pas:2476-2480` - `except` icinde `if FReadDepth > 0 then`
- `VDbPageStore.pas:1871, 2037` - `ReleaseReadForUpgrade` kosulsuz
  `FReadDepth := 0`

**Mekanizma ve etki**
`AcquireWrite` yukseltme icin paylasimli kilidi birakir, sonra
`LockReserve`/`LockExclusive` ister. Her iki cagri da once
`ReleaseReadForUpgrade`'i cagirir; bu rutin kosulsuz `FReadDepth := 0`
yaptigi icin `except` icindeki `if FReadDepth > 0` kurtarma dali HIC
calismiyordu. Basarisiz yukseltmede paylasimli kilide donulmuyor, acik
okuma kapsami kilitsiz kaliyordu; ayni sekilde basarili yukseltmeden sonra
`ReleaseWrite`/`ReleaseDataWrite` "okuma kapsami var" bilgisini goremedigi
icin paylasimli kilidi geri almiyordu. Rezervasyon blogunun `try` disinda
olmasi ayri bir delikti: `LockReserve` hata verdiginde kurtarma yolu hic
calismiyordu. `AcquireWriteHold` de ayni deseni tasiyordu.

**Duzeltme**
- `ReleaseReadForUpgrade` (`VDbPageStore.pas:2037-2063`): `FReadDepth`/
  `FReadMark` artik sifirlanmaz. Rutin yalnizca OS paylasimli kilidini
  birakir; okuma kapsami hala acik oldugu icin cagiran kurtarma dalinda
  `if FReadDepth > 0` gercekten calisir. Erken cikislar (`FLockedExcl`,
  `FHoldDepth > 0`, `FWriteDepth > 0`) aynen korundu.
- `AcquireWrite` (`VDbPageStore.pas:2452-2502`): rezervasyon blogu
  (`LockReserve; FReserved := True`) `try` icine alindi; tek `except` hem
  rezervasyon hem tam kilit hatasini karsilar: rezervasyonu geri alir,
  `FReadDepth > 0` ise `TakeSharedLock` ile paylasimli kilide doner ve
  hatayi yukari tasir. Tazeleme hatasi temizligi (2511-2526) degismedi.
- `AcquireWriteHold` (`VDbPageStore.pas:2803-2836`): rezervasyon + kimlik
  dogrulama + tazeleme blogu dis `try`/`except` icine alindi; hata halinde
  rezervasyon `finally` ile sizmaz, `FReadDepth > 0` ise paylasimli kilit
  geri alinir. `LeaveCriticalSection` finally'si korundu.
- Cagiranlar (`CommitBatch`, arka plan checkpoint, kapanis checkpoint)
  degistirilmedi: istisna sozlesmesi ayni, yalniz defter artik tutarli.

**Test**
`tests/read_scope_upgrade/read_scope_upgrade.lpr` (yeni kapi; 38 kontrol,
Windows'a ozel RW6/RS7/RR6/RH6 disinda Linux'ta 34). Dort senaryo, her biri
ayri dosya:
- RW (`:RW0-RW9`): `AcquireRead` -> ikinci handle paylasimli kilit ->
  `AcquireWrite` mesgulde duser -> `DebugReadDepth = 1` korunur -> yeni
  handle TAM kilidi ALAMAZ (paylasimli kilit geri alindi) -> `ReleaseRead`
  sonrasi alir.
- RS (`:RS0-RS9`): kapsam icinde basarili `AcquireWrite`; `ReleaseWrite`
  sonrasi yeni handle hala TAM kilidi alamaz (paylasimliye dondu), `rd=1`.
- RR (`:RR0-RR8`): ikinci depo `.gen` rezervasyonunu tutarken `AcquireWrite`
  rezervasyon hatasi; `rd=1` ve paylasimli kilit korunur.
- RH (`:RH0-RH8`): ayni kurgu `AcquireWriteHold` icin.
Duzeltme sonrasi yeniden derlemede degisen kilit kapilari da elle kosturuldu:
`maint_lock` 19P, `gate_idle_lock` 14P, `lock_upgrade_fail` 12P,
`lock_release_fail` 30P; hepsi 0 FAIL.

**Kanit**

| Ortam | Sonuc |
|---|---|
| Once (HEAD `5a8d696` kodu, ayni test) | 26 PASS, 12 FAIL: RW4/RW5/RW6, RS5/RS6/RS7, RR4/RR5/RR6, RH4/RH5/RH6 |
| Yeni kod, Windows FPC 3.2.4 Delphi | 38 PASS, 0 FAIL |
| Yeni kod, Linux fpc 3.2.2 ObjFPC | 34 PASS, 0 FAIL, RC=0 |
| Yeni kod, Windows ObjFPC | 38 PASS, 0 FAIL |
| Hedefli 10 kapi (`build/s9/r29_subset.sh`) | 10/10 PASS |
| Kilit kapilari (maint_lock, gate_idle_lock, lock_upgrade_fail, lock_release_fail) | 19P/14P/12P/30P, 0 FAIL |

Kirmizi kanit yontemi: duzeltilmis dosya `build/s9/VDbPageStore.r42_fixed.pas`
olarak saklandi, `git show HEAD:VDbPageStore.pas` ile gercek HEAD kodu geri
yazildi (diff boss), test derlenip kosturuldu; ardindan duzeltilmis dosya
geri kopyalanip yesil teyit edildi.

Kapi `tests/run_gates.sh`'e eklendi (build blogu `lock_release_fail`
sonrasi, run blogu ayni sekilde).

**Kalan sinir**
- `RefreshUnderExclusive` (`1991-2026`) hala korumasiz `LockExclusive`
  cagirir; bu R-40'in kalan siniridir ve ayni sekilde paylasimli kilidin
  sessizce kaybolmasina yol acabilir.
- `TryAcquireWriteHold` icindeki `RefreshUnderExclusive` hatasi da ayni
  deseni tasir; rezervasyon `finally` ile korunur ama paylasimli kilit
  kurtarmasi bu bulgunun kapsaminda ele alinmadi.
- `TakeSharedLock` basarisiz olursa (R-41 fail-closed istisnasi) kurtarma
  dalinda da sessiz kalir; bu yol icin ayri bir fail-closed kurali yok.

### 13.18.16 R-43 - `FHoldDepth` sahiplik bilmiyor (P2)

**Durum:** DUZELTILDI (once CALISTIRILARAK DOGRULANDI)

**Ilk bulgu (eski satirlar)**
- `VDbPageStore.pas:2837-2841` (`AcquireRead` kisa yolu: `if FHoldDepth > 0`),
  `2762-2766` (`FHoldDepth := 1` tek bayrak), `2564-2571`

**Mekanizma ve etki**
`FHoldDepth`, "bu oturumda yazar rezervasyonu var, o yuzden kilidi tekrar
almaya gerek yok" iddiasini temsil eden bir derinlik sayacidir; kime ait
oldugunu tutmaz. Derinlik surec ici tum thread'leri kapsadigi icin
rezervasyonu tutan thread'den baska bir thread `AcquireRead` cagirdiginda
da kisa yola girer ve **paylasimli kilidi hic almaz**. Rezervasyonun
kendisi (`VDbLockGenReserve`, `.gen` offset) yalniz surecler arasi
serilestirme sagladigi icin surec ici es zamanli erisim korumasiz kalir:
yabanci thread'in okumasi kilitsiz calisir, ayni anda baska bir surec tam
kilit alabilir ve okunan sayfalar/sayfa onbellegi yarisi olusur.

**Duzeltme**
- **Sahiplik etiketi:** `VDbPageStore.pas:341` `FHoldOwner: TThreadID;`
  alani eklendi; `FHoldDepth > 0` artik "kilit gerekmez" demek icin tek
  basina yetmiyor, sahip thread de dogrulaniyor.
- **Thread kimligi:** `VDbPageStore.pas:1053` `VdbPageStoreThreadId`
  (`WINDOWS` dalinda `GetCurrentThreadId`, digerinde
  `TThread.CurrentThread.ThreadID`; `VDbXPrims.CurrentThreadID` 925-934
  deseninin aynisi).
- **Okuma kisa yolu:** `VDbPageStore.pas:2608`
  `if (FHoldDepth > 0) and (FHoldOwner = VdbPageStoreThreadId) then`.
  Yabanci thread artik normal yola duser: `TakeSharedLock` +
  `EnsureFileIdentity` + `RefreshIfStale` ve kilit gercekten elde
  edilemezse fail-closed istisna.
- **Etiketleme:** `AcquireWriteHold` `2823` ve `2847`, `TryAcquireWriteHold`
  `2917` ve `2934` (hem `FExclusiveAccess` hem rezervasyon dali),
  `ReleaseWriteHold` `2880` derinlik sifira inince temizler; constructor
  `1429`, `Close` `3446`, `CloseNoFlush` `3474` sifirlar.
- Cagiranlar (`VDbBackendV3`, `VDbPageEngine`) degismedi; davranis yalniz
  store icinde duzeltildi.

**Test**
Yeni kapi `tests/read_hold_owner/read_hold_owner.lpr` (build + run kaydi
`tests/run_gates.sh`). Ayri bir thread (`THoldThread`, `:137`) gercek
`AcquireWriteHold` alir ve bekler; ana thread bu sirada okuma yapar
(`:219` HO3 `rd=1`) ve taze bir handle ile **tam kilit almayi dener**
(`:223` HO4: `TryLock(..., False)` basarisiz olmali). Kontroller: HO0
acilis, HO1 rezervasyon, HO2 derinlik=1, HO2b sahip thread kisa yolu
(okurken=1, sonra=0), HO3 yabanci okuma kapsami, HO4/HO4b kilit gercekten
paylasimli (Windows'ta `LockBookProbe`), HO5 okuma kapaninca taze handle
tam kilidi alir, HO6 thread hatasiz indi, HO7 derinlik=0, HO8 kapanistan
sonra temiz. `BUSY_MS = 500`, `TEvent` tabanli iki yonlu el sIkIsma;
Sleep/yeniden deneme yok.

**Kanit**

| Ortam | Sonuc |
|---|---|
| Once (HEAD `ff9a5a7` kodu) | **9 PASS, 2 FAIL** — HO4 `alindi=True`, HO4b `defter=False` |
| Yeni, Windows FPC 3.2.4 Delphi | **11 PASS, 0 FAIL** (HO4b dahil) |
| Yeni, Linux fpc 3.2.2 ObjFPC (`/tmp/vdb_r43`) | **10 PASS, 0 FAIL**, RC=0 (HO4b Windows-only) |
| Yeni, Windows ObjFPC (`-MObjFPC -Scghi`) | **11 PASS, 0 FAIL** |
| Hedefli 10 kapi (`build/gates_r43`) | 10/10 PASS (`KOSAN KAPI: 10`, `SONUC: PASS`) |
| Kilit kapilari | maint_lock 19P, gate_idle_lock 14P, lock_upgrade_fail 12P, lock_release_fail 30P, read_scope_upgrade 38P, read_hold_owner 11P; `LOCKGATE FAILS=0` |

Kirmizi kanit gercek HEAD koduyla alindi: `git show HEAD:VDbPageStore.pas`
duzeltilmis dosyanin uzerine kopyalandi (`git diff --stat` bos), test
derlenip kosuldu, ardindan duzeltilmis dosya geri konup yesil teyit
edildi.

**Kalan sinir**
Yalniz **okuma** kisa yolu sahiplige baglandi. **Yazma** tarafinda
rezervasyon hala surec ici paylasilir: `AcquireWrite` ~2469
`if FHoldDepth = 0 then LockReserve` ve `AcquireWriteHold`'in
`FHoldDepth > 0` dalinda `Inc(FHoldDepth)` ile nesting yapar; yani baska
thread'in rezervasyonunu "bizde" sayar. Bu bilincli olarak degistirilmedi:
Fix 9o tasarimi surec ici es zamanli islemleri destekler ve her commit
`AcquireDataWrite -> LockExclusive -> RefreshIfStaleForce` ile zorunlu tam
tazeleme yaptigi icin sayfa duzeyinde kayip olusmaz;
`ReleaseWrite`/`ReleaseDataWrite`'in `(FHoldDepth = 0) and FReserved`
kosulu da baska thread'in rezervasyonunu erken birakmaz. Sonuc: `~2468`
civarindaki "FHoldDepth > 0 ise rezervasyon zaten BIZDE" yorumu yazma
yolu icin hala yanilticidir. Store duzeyinde thread'ler arasi es zamanli
okuma/yazma icin ek motor kapisi yoktur; bu duzeltme yalnizca okuma
kilidinin sessizce atlanmasini kapatir.

### 13.18.17 R-44 - `AcquireDataWrite` `EnsureFileIdentity`/`RefreshIfStaleForce` sirasini atliyor (P2)

**Durum:** DUZELTILDI (once CALISTIRILARAK DOGRULANDI)

**Ikinci okuma ile bagimsiz olarak dogrulandi:** `VDbPageStore.pas` 3001-6016
araligini inceleyen ikinci gecis de ayni kusuru buldu (2026-12-02, ayri ajan,
ayni kod yolu) - bkz. R-47 ile ayni rapor turu.

**Ilk bulgu (eski satirlar)**
- `VDbPageStore.pas:2923-2925` - `LockExclusive` sonrasi dogrudan
  `RefreshIfStaleForce` (kimlik denetimi yok)
- Karsilastir: `AcquireWrite` (~2529), `AcquireRead` (~2626),
  `AcquireWriteHold` (~2838) ayni yerde once `EnsureFileIdentity` cagiriyor

**Mekanizma ve etki**
Yol baska bir surecte degistirilmisse (VACUUM/Compact/Restore/Rekey ya da
UNIX'te dosya `unlink` edilip ayni yola yeni bir inode konmasi) depo
handle'i ESKI inode'u tutmaya devam eder. `AcquireDataWrite` kimlik denetimi
yapmadan `RefreshIfStaleForce` cagirinca tazeleme eski inode'u okur ve
ardindan gelen yazimlar da eski inode'a gider. Cagiran "yazdim" sanir; veri
artik yolun gosterdigi dosyada degildir = **sessiz veri kaybi**. Diger uc
yol bu yuzden once `EnsureFileIdentity` ile yolu dogruluyor.

**Duzeltme**
- `VDbPageStore.pas:3014-3032`: tam kilit alindiktan sonraki blokta sira
  diger yollarla ayni yapildi - once `EnsureFileIdentity` (`3020`), sonra
  `RefreshIfStaleForce` (`3021`). Kimlik degismisse istisna atilir.
- Hata dalinda kilit geri alinir: `VDbUnlockStream` + `FLockedExcl/FLocked`
  temizligi; `FReadDepth > 0` ise paylasimli kilide donulur (`3022-3031`).
  Boylece fail-closed davranis sizan tam kilit birakmaz.
- Cagiranlar (`VDbBackendV3`, `VDbPageEngine`) degismedi; davranis yalniz
  store icinde duzeltildi.

**Test**
Yeni kapi `tests/datawrite_identity/datawrite_identity.lpr` (build + run
kaydi `tests/run_gates.sh`). Iki bolum:
- **A) Saglik** (`RunHealth`, `:133`): normal depoda `OpenEx` -> `N0`,
  `AcquireDataWrite` -> `N1`, `AllocPage`/`Release`/`Flush` -> `N2`/`N3`,
  `ReleaseDataWrite` -> `N4`, `Close` -> `N5`. Yeni denetim saglikli oturumu
  yanlis reddetmemeli.
- **B) Kimlik degisimi** (`RunIdentity`, `:191`, yalniz `{$IFNDEF WINDOWS}`):
  depo acilir (`V0`), dosya dizin disina tasinir (`V1`), ayni yola 4096 baytlik
  isaret dosyasi = yeni inode konur (`V2`), `AcquireDataWrite` **istisna
  atmali** ve mesajda "degistirildi" gecmeli (`V3`), tam kilit sizmamis
  olmali (`V4`), `CloseNoFlush` ile temiz kapanis (`V5`), eski inode'daki
  kilit de birakilmis (`V6`). Windows'ta gercek kimlik degisimi mumkun
  degildir (handle'lar `FILE_SHARE_DELETE` istemez), bu yuzden B senaryosu
  UNIX'e kosulludur; kirmizi->yesil kanitin cekirdegi Linux kosusudur.
  Yaris/Sleep yok; tasima ve isaret yazimi deterministik.

**Kanit**

| Ortam | Sonuc |
|---|---|
| Once (HEAD `e0acbe8` kodu, Linux) | **12 PASS, 1 FAIL** - V3 FAIL: `yazildi=True tasinmis_boy=270336 once=4096` (yazim tasinmis inode'a gitti) |
| Yeni, Linux fpc 3.2.2 ObjFPC (`/tmp/vdb_r44`) | **13 PASS, 0 FAIL**, RC=0 |
| Yeni, Windows FPC 3.2.4 Delphi | **6 PASS, 0 FAIL** (B bolumu Windows-only disi) |
| Yeni, Windows ObjFPC (`-MObjFPC -Scghi`) | **6 PASS, 0 FAIL** |
| Hedefli 10 kapi (`build/gates_r44`) | 10/10 PASS (`KOSAN KAPI: 10`, `SONUC: PASS`) |
| Kilit kapilari (7) | maint_lock 19P, gate_idle_lock 14P, lock_upgrade_fail 12P, lock_release_fail 30P, read_scope_upgrade 38P, read_hold_owner 11P, datawrite_identity 6P; `LOCKGATE FAILS=0` |

Kirmizi kanit gercek HEAD koduyla alindi: `git show HEAD:VDbPageStore.pas`
duzeltilmis dosyanin uzerine kopyalandi (`git diff --stat` bos), test
derlenip kosuldu, ardindan duzeltilmis dosya geri konup yesil teyit edildi.

**Kalan sinir**
- `EnsureIoWrite` (`VDbPageStore.pas:2127-2147`) hala kimlik denetimi
  yapmiyor; bu ayri bir bulgu adayidir (bu duzeltmenin kapsami disinda).
- `RefreshUnderExclusive` (`2020-2026`) korumasiz `LockExclusive` cagiriyor;
  R-40'in kalan siniri olarak kayitli.

### 13.18.18 R-45 - `GenRefEnsure` kilitsiz tembel baslatma (P3)

**Durum:** DUZELTILDI (once CALISTIRILARAK DOGRULANDI)

**Dosya/satir**
- `VDbPageStore.pas:1104-1119` - eski `GenRefEnsure` icinde kosulsuz
  `InitCriticalSection(GGenRefCs)` + `GGenRefInit := True`
- `VDbPageStore.pas:6350-6366` - unit `initialization`/`finalization`
  (artik `GGenRefCs` de burada kurulur/yikilir)
- `VDbPageStore.pas:1041-1044` - yeni teshis erisimcisi
  `function VdbDebugGenRefReady: Boolean;` (yalniz kapi icin)

**Mekanizma ve etki (duzeltme oncesi)**
`GenRefAdd`/`GenRefRelease` ilk cagrida `GenRefEnsure` uzerinden
`InitCriticalSection` yapiyordu. Iki thread ayni anda ilk cagriyi yaparsa
kritik bolum IKI KEZ baslatilabilir; `.gen` paylasim defteri (acik depo
sayaci) bozulur ve `.gen` yanlislikla silinebilir/kalabilir. Yarisin
kendisi zor uretilir; yarisi MUMKUN KILAN durum (tembel kurulum) olculdu.

**Duzeltme**
Kurulum unit `initialization` bloguna tasindi:
`InitCriticalSection(GGenRefCs); GGenRefInit := True;`; `finalization` da
`GGenRefInit := False; DoneCriticalSection(GGenRefCs);`. `GenRefEnsure`
govdesi bosaltildi (cagrilar duruyor, no-op). Boylece kilit, unit yuklenirken
tek thread altinda kurulur; yaris penceresi kalmaz.

**Test**
`tests/genref_init/genref_init.lpr` (2 kontrol). Hicbir depo ACILMADAN,
program basinda `VdbDebugGenRefReady` sorgulanir: R451 kilit hazir
(False donerse tembel kurulum hala var demektir), R452 ikinci sorguda da
kalici.

**Kanit tablosu**

| Kosum | Sonuc |
|---|---|
| Duzeltme oncesi (HEAD `2a1327b` + yalniz teshis erisimcisi), Windows | R451/R452 **FAIL** (ready=False), 0P/2F |
| Duzeltme oncesi, Linux (fpc 3.2.2) | R451/R452 **FAIL**, 0P/2F |
| Duzeltilmis, Windows (Delphi modu, fpc 3.2.4) | **2 PASS, 0 FAIL** |
| Duzeltilmis, Linux (ObjFPC, fpc 3.2.2) | **2 PASS, 0 FAIL**, RC=0 |

Loglar: `build/s9/gri/run_green.log`, `build/s9/gri_red/run_red.log`,
`build/s9/r4546_linux_green.log`, `build/s9/r4546_linux_red.log`.

**Kalan sinir**
- Kapi yarisi taklit etmez (deterministik degil); yarisi mumkun kilan
  tembel kurulumun ORTADAN KALKTIGINI olcer.

**Guven:** yuksek

### 13.18.19 R-46 - `LoadMeta` `>=`, `SaveMeta` `>`: esit LSN'de sayfa sayisi geri gidebilir (P3, guven dusuk)

**Durum:** DUZELTILDI (once CALISTIRILARAK DOGRULANDI)

**Dosya/satir**
- `VDbPageStore.pas:1699-1707` - `LoadMeta`: eski `diskLsn >= FLSN`
- `VDbPageStore.pas:1792-1800` - `SaveMeta`: eski `diskLsn > FLSN`
- Her iki yerde yeni kural:
  `(diskLsn > FLSN) or ((diskLsn = FLSN) and (diskPages > FPageCount))`

**Mekanizma ve etki (duzeltme oncesi)**
Ayni LSN ile iki farkli sayfa sayisi iceren meta basligi olusabilir (bir
oturumun meta yazimi ile digerinin gorunumu). `LoadMeta` esitlikte diskteki
degeri kosulsuz benimsedigi icin DAHA KUCUK sayfa sayisi bellekte sayaci
geri dusuruyordu; `SaveMeta` esitlikte bellek kazandigi icin diskte DAHA
BUYUK sayfa sayisi varken bellekten kucuk deger diske yaziliyordu. Iki yonde
de `FPageCount` geri gidince `AllocPage` canli sayfalari yeniden tahsis eder
ve satirlari ezer (sessiz veri kaybi).

**Duzeltme**
Iki tarafta ayni monoton kural: meta bir butun olarak benimsenir; esitlikte
yalniz sayfa sayisi BUYUK olan kazanir. Boylece LSN de sayfa sayisi da asla
geri gitmez.

**Test**
`tests/meta_adopt/meta_adopt.lpr` (12 kontrol, iki yon). Test, depoyu acik
tutar ve `EndIoWrite` ile yalniz dosya kilidini birakir; disk basligini
baska handle ile AYNI LSN'de yamalar (CRC yeniden hesaplanir, dosya gerekli
boya uzatilir). Faz 1 (SaveMeta): bellek P0, disk P0+3; `Flush` sonrasi
diskteki buyuk deger korunmali (duzeltme oncesi bellekten P0 yaziliyordu).
Faz 2 (LoadMeta): depo acik ve bellekteki FLSN diskle ayni; disk P0-2'ye
yamalanip `.gen` sayaci ilerletilir, `AcquireRead` tazelemeyi tetikler;
sayfa sayaci geri gitmemeli.

**Kanit tablosu**

| Kosum | Sonuc |
|---|---|
| Duzeltme oncesi (HEAD `2a1327b`), Windows | **8 PASS, 4 FAIL** (R465, R466, R468, R472) |
| Duzeltme oncesi, Linux (fpc 3.2.2) | **8 PASS, 4 FAIL** (ayni dort kontrol) |
| Duzeltilmis, Windows (Delphi modu, fpc 3.2.4) | **12 PASS, 0 FAIL** |
| Duzeltilmis, Linux (ObjFPC, fpc 3.2.2) | **12 PASS, 0 FAIL**, RC=0 |
| Hedefli kapilar (`build/s9/r4546_gates.sh`, 11 kapi) | read_depth_restore 23P, prefetch_integrity 17P, install_page_count 7P, genref_init 2P, meta_adopt 12P, lock_release_fail 30P, read_scope_upgrade 38P, read_hold_owner 11P, gate_idle_lock 14P, datawrite_identity 6P, checkpoint_view_consistency 34P; **SONUC: PASS** |
| Genis regresyon (`build/s9/r4546_reg.sh`, 8 kapi) | single_file 35P, maint_lock 19P, backup_restore 31P, incremental_trunk 10P, close_gen_delete 9P, copy_read_lock 26P, failed_delete_consistency 56P, repl_v3 82P; **SONUC: PASS** |

Loglar: `build/s9/ma/run_green5.log`, `build/s9/ma_red/run_red.log`,
`build/s9/r4546_linux_green.log`, `build/s9/r4546_linux_red.log`,
`build/s9/r4546_gates.log`, `build/s9/r4546_reg.log`.

**Kalan sinir**
- Kapi, "ayni LSN + farkli sayfa sayisi" durumunu dogrudan kurar; gercek
  yarisin zamanlamasi taklit edilmez.
- `LoadMeta` yolu `.gen` sayaci ilerletilerek tetiklenir; bu, baska bir
  oturumun commit ettigi durumun gercek tetikleyicisidir.

**Guven:** yuksek (iki platformda her iki yonde red -> green)

### 13.18.20 R-47 - Artimli yedekte freelist trunk sayfasi LSN gibi okunuyor (P1)

**Durum:** DUZELTILDI (once CALISTIRILARAK DOGRULANDI)

**Dosya/satir**
- `VDbPageStore.pas:5624` (eski) - `if PageHdr(P)^.LSN > bm.Lsn then`
- `VDbPageStore.pas:117-120` - trunk bicimi: magic(0) + next(4) + count(8) +
  selfNo(12) + girdiler(16...); 20. bayt LSN degil, ikinci LongWord (ilk
  girdi 16'da, ikinci girdi 20'de)
- `VDbPage.pas:54-66` - `PageHdr(P)^.LSN` gercek VDbPage basliginda offset 20
- `VDbPageStore.pas:3634-3642` - `IsTrunkImage` zaten mevcut
- Duzeltme `VDbPageStore.pas:5624-5628` -
  `if IsTrunkImage(P) or (PageHdr(P)^.LSN > bm.Lsn) then`

**Mekanizma**
`GetRawPage` freelist trunk sayfalarini da dondurur. Trunk biciminde LSN alani
yoktur; `PageHdr(P)^.LSN` orada ikinci girdiyi (serbest sayfa numarasini)
okur. Trunk sayaci 0/1 iken bu deger genellikle 0'dir, `0 > bm.Lsn` yanlis
olur ve degismis trunk sayfasi kopyalanmaz. Karsilastirma `IsTrunkImage(P)`
korumasi olmadan yapiliyordu.

**Etki**
Artimli yedek yeni meta sayfasini (`FFreeTrunk`/`FFreeCount`) yazar ama eski
trunk imajini birakir. Geri yuklemede freelist ile sayfa imajlari celisir;
sonraki `AllocPage` canli satir tasiyan bir sayfayi tahsis edip `PageInit` ile
sifirlayabilir - sessiz veri kaybi. Tam yedek etkilenmez.

**En kucuk uretim**
LSN=L'de taban yedek al; bir sayfayi `FreePage` ile serbest birak (trunk
degisir); artimli yedek al; hedef imajdaki trunk tabandan gelir.

**Duzeltme**
Trunk sayfalari LSN karsilastirmasina sokulmadan kosulsuz kopyalanir. Trunk
imaji her zaman guncel imajdir; LSN alani olmadigi icin "tabandan sonra
degisti mi" sorusu anlamsizdir. Kosulsuz kopya sifreli yolda da ayni zarfi
uretir (mevcut sifreleme dali degismedi).

**Test**
`tests/incremental_trunk/incremental_trunk.lpr` (K0-K9):
- K0-K3: depo ac, 4 heap sayfasi tahsis et, taban yedek al
- K4-K5: son sayfayi `FreePage` ile serbest birak; trunk = o sayfa
- K6: artimli yedek al
- K7: taban imajda sayfa HALA heap imaji (senaryo gercekten degisiklik uretti)
- K8: hedef imajda sayfa TRUNK imaji (`$31544656`)
- K9: hedef trunk sayfasi kaynaktaki trunk imajiyla bayt bayt ayni

`tests/run_gates.sh`: `build_gate`/`run_gate incremental_trunk` kayitlari
eklendi. Hedefli R-47 kosusu `build/s9/r47_gates.sh`: backup_restore 31 PASS,
incremental_trunk 10 PASS, freelist 32 PASS, freelist_repro PASS;
`KOSAN KAPI: 4`, `SONUC: PASS`.

**Kanit**
| Kosu | Sonuc |
| Eski HEAD Windows (i386, Delphi modu) | 8 PASS, 2 FAIL - K8 `hedef_magic=$00015056`, K9 |
| Eski HEAD Linux (fpc 3.2.2) | 8 PASS, 2 FAIL - ayni K8/K9 |
| Yeni Windows | 10 PASS, 0 FAIL |
| Yeni Linux | 10 PASS, 0 FAIL, RC=0 |

Eski kodda `K6 kopyalanan=0`, yeni kodda `kopyalanan=1`: degisen trunk
sayfasi artik kopyalaniyor.

**Kalan sinir**
- Yalniz trunk sayfalari ele alindi; baska ham bicimli sayfa turu yok (meta
  sayfasi normal VDbPage bicimindedir).
- Sifreli artimli yedekte trunk kopyalama yolu ayni dallanmadan gecer; bu
  bulgu icin ayri sifreli kapi kosulmadi.
- `VerifyBackupImage` freelist zincirinin meta ile tutarliligini ayrica
  denetlemez; bu duzeltme kopyalama tarafini kapatir, dogrulama tarafi ayri
  iyilestirme adayidir.

**Guven:** yuksek (once kirmizi, sonra yesil)

### 13.18.21 R-48 - `InstallPage` `FPageCount`'u `GrowTo`'dan once yayinliyor (P2)

**Durum:** DUZELTILDI (once CALISTIRILARAK DOGRULANDI)

**Dosya/satir**
- `VDbPageStore.pas:6053-6074` - `InstallPage` yeni sayfa dali (duzeltilmis sira)
- `VDbPageStore.pas:4448-4454` - `ExtendFile` ayni dogru sirayi kullaniyor (v3.42)

**Mekanizma ve etki (duzeltme oncesi)**
`InstallPage` yeni bir sayfa kurarken ONCE `FPageCount := PageNo + 1`
yapiyor, SONRA `GrowTo(RequiredFileSize(FPageCount))` cagiriyordu. `GrowTo`
basarisiz olursa (disk dolu ya da 1 TiB `VDB_MAX_DB_BYTES` siniri) mantiksal
sayfa sayisi ve `FStructDirty` ilerlemis kaliyor, sayfa ne buyutulmus ne
yazilmis oluyordu. Sonraki `Flush`/`SaveMeta` ayni degeri diske yazarak
mantiksal sayfa sayisini fiziksel icerigin onune geciriyordu; ayrica `Flush`
basinda ayni `GrowTo` cagrisi patladigi icin depo `Close` ile temiz
kapatilamiyordu. `AViewOnly=False` yolunda tekrar denenecek cerceve kopyasi da
yoktur.

**Duzeltme**
`GrowTo(RequiredFileSize(PageNo + 1))` once cagrilir; yalniz basarili olursa
`FPageCount := PageNo + 1`, `FMetaDirty` ve `FStructDirty` isaretlenir. Boylece
basarisiz buyume defteri hic degistirmez ve depo kapatilabilir kalir.
`AViewOnly` yolunda (tazeleme; paylasimli kilit altinda disk buyutmesi
yapilmaz) `GrowTo` atlanir, mantiksal sayfa sayisi yine artar; fiziksel buyume
bir sonraki `Flush`'te yapilir.

**Test**
`tests/install_page_count/install_page_count.lpr` (7 kontrol). Diski
DOLDURMAZ: `VDB_MAX_DB_BYTES` sinirini kesin asan bir PageNo (268435456)
kullanilir; `GrowTo` sinir kontrolu IO'dan ONCE oldugu icin hic yazma
denenmez ve kesin `ecLimit` hatasi alinir.
- A: depo acilir, `InstallPage(268435456)` cagrilir -> istisna atar,
  `PageCount` DEGISMEDEN kalir, depo `Close` ile temiz kapanir.
- B (yanlis pozitif): gecerli yeni sayfa normal kurulur, `PageCount` bir
  artar, sayfa geri okunur ve basligi dogrudur.

Not: bu yerel Windows ortaminda adi `install*` ile baslayan `.exe` dosyalari
calistirilamiyor (MSYS `Permission denied`, ikili saglam). Bu yuzden kapilar
(`tests/run_gates.sh`, `build/s9/r48_gates.sh`) ayni ikiliyi `pc_guard.exe`
adina kopyalayip kosar; urunle ilgili degildir.

**Kanit tablosu**

| Kosum | Sonuc |
|---|---|
| Duzeltme oncesi (HEAD `551b85f`), Windows | 5 PASS, **2 FAIL** (A3 PageCount=268435457, A4 Close ecLimit) |
| Duzeltme oncesi, Linux (fpc 3.2.2) | 5 PASS, **2 FAIL** (ayni iki kontrol) |
| Duzeltilmis, Windows (Delphi modu, fpc 3.2.4) | **7 PASS, 0 FAIL** |
| Duzeltilmis, Linux (ObjFPC, fpc 3.2.2) | **7 PASS, 0 FAIL**, RC=0 |
| Hedefli kapilar (`build/s9/r48_gates.sh`) | 9 kapi **SONUC: PASS** (read_depth_restore 23P, prefetch_integrity 17P, install_page_count 7P, lock_release_fail 30P, read_scope_upgrade 38P, read_hold_owner 11P, gate_idle_lock 14P, datawrite_identity 6P, checkpoint_view_consistency 34P) |
| Genis regresyon (`build/s9/r48_reg.sh`) | 8 kapi **SONUC: PASS** (single_file 35P, maint_lock 19P, backup_restore 31P, incremental_trunk 10P, close_gen_delete 9P, copy_read_lock 26P, failed_delete_consistency 56P, repl_v3 82P) |

Loglar: `build/s9/ipc/run_red.log`, `build/s9/ipc/run_green.log`,
`build/s9/r48_linux_red.log`, `build/s9/r48_linux_green.log`,
`build/s9/r48_gates4.log`, `build/s9/r48_reg.log`. Kirmizi kanit
`build/s9/VDbPageStore.r48_red.pas` (= `git show HEAD:VDbPageStore.pas`) ile
alindi; duzeltilmis dosya `build/s9/VDbPageStore.r48_fixed.pas`.

**Kalan sinir**
- `AViewOnly` tazeleme yolunda fiziksel buyume hala bir sonraki `Flush`'e
  birakilir (paylasimli kilit altinda yazma yasak); bu bilincli tasarimdir.
- Sinir hatasi alinan cagri yeniden denenmelidir; otomatik yeniden deneme
  eklenmedi.

**Guven:** yuksek (her iki platformda red -> green reproduksiyon)

### 13.18.22 R-49 - `Close` kilidi alamasa da `.gen` dosyasini siliyor (P2)

**Durum:** DUZELTILDI (once CALISTIRILARAK DOGRULANDI)

**Dosya/satir**
- Eski kod: `VDbPageStore.pas:3377` (`keepExcl` erken hesaplaniyordu), `3399-3403`
  (`AcquireWrite` / `Flush(True)` / `TrimToLogical`), `3432-3439` (kosulsuz
  `.gen` silme; silme hatasi yutuluyordu).
- Duzeltme: `VDbPageStore.pas:3371` (`flushOk`), `3393-3398`, `3410`,
  `3414-3417`, `3443`.

**Mekanizma ve etki**
Silme, `AcquireWrite` veya `Flush(True)` istisna atsa da calisiyordu; `keepExcl`
hata sonrasi yeniden hesaplanmiyordu. Kodun kendi gerekcesi "tam kilit HALA
bizdeyken" silmektir, oysa `AcquireWrite` basarisizsa `FLockedExcl` False'tur.
POSIX'te baska surecin acik `.gen` inode'u unlink edilir; yeni oturumlar yeni
`.gen` olusturur, nesil sayaci ikiye bolunur ve `RefreshIfStaleForce` yabanci
commit'leri goremez - yazarlar birbirinin onayli sayfalarini ezebilir.

**Duzeltme**
`flushOk := False` silme kararindan once kurulur; yalniz `Flush(True)` ve
`TrimToLogical` ikisi de basarili olunca `flushOk := True` olur. Ic `finally`
hata yolunda `keepExcl := False` yapar; silme kosulu
`keepExcl and flushOk and FLockedExcl and (genPath <> '')` olur. Boylece
flush/kilic hatasinda `.gen` korunur, saglikli kapanista eski davranis
(tek dosya modunda silme) aynen surer.

**Test**
`tests/close_gen_delete/close_gen_delete.lpr` (G0-G7):
- G0/G0b: depo acilir, `.gen` vardir.
- G1: `OnWriteFault` tum yazmalari reddeder; `Close` istisna atar
  (`EVDbException: disk yazma hatasi: konum 4096, 4096 bayt`).
- G2: hata sonrasi `.gen` HALA vardir (eski kodda silinmisti).
- G3: ayni depo yeniden acilabilir.
- G4-G7: fault yokken saglikli `Close` istisna atmaz, `.gen` silinir,
  `.odb` yerinde kalir.
Test argumansiz da guvenlidir: calisma dizini `GetCurrentDir +
'close_gen_delete_data'` alt dizinine duser; `Wipe` bos/kok dizini reddeder.

**Kanit (red -> green)**

| Kosul | Sonuc |
|---|---|
| Eski HEAD, Windows Delphi modu | 8 PASS, 1 FAIL (G2 `boy=-1`) |
| Eski HEAD, Linux fpc 3.2.2 | 8 PASS, 1 FAIL (G2 `boy=-1`) |
| Duzeltilmis, Windows Delphi modu | 9 PASS, 0 FAIL |
| Duzeltilmis, Linux fpc 3.2.2 | 9 PASS, 0 FAIL, RC=0 |
| Hedefli 5 kapi | single_file 35P, maint_lock 19P, gate_idle_lock 14P, datawrite_identity 6P, close_gen_delete 9P; `KOSAN KAPI: 5`, `SONUC: PASS` |

Loglar: `build/s9/r49_win_red.log`, `build/s9/r49_linux_red.log`,
`build/s9/r49_win_green.log`, `build/s9/r49_linux_green.log`,
`build/s9/r49_gates.log`. Kirmizi/yesil kaynak yedekleri:
`build/s9/VDbPageStore.r49_head.pas`, `build/s9/VDbPageStore.r49_fixed.pas`.

**Kalan sinir**
- Duzeltme, `Close` icindeki `.gen` silmesini kapsar; `.gen` dosyasinin
  `CloseNoFlush` veya destructor yollarindaki davranisi ayri ele alinmadi.
- `GenRefOthers` ayni surec icindeki acik depolari korur; capraz surec
  korumasi yine tam kilit + `FLockedExcl` kosuluna dayanir.

**Guven:** yuksek (her iki platformda red -> green reproduksiyon)

### 13.18.23 R-50 - Yedek kopyalari capraz-surec anlik goruntu kilidi tutmuyor (P2)

**Durum:** DUZELTILDI (once CALISTIRILARAK DOGRULANDI)

**Dosya/satir**
- `VDbPageStore.pas:5418-5440` - `CopyCommittedTo`; duzeltme `5431-5440` (`AcquireRead` + yorum)
- `VDbPageStore.pas:5582-5630` - `CopyCommittedIncrementalTo`; duzeltme `5625-5630`
- `VDbPageStore.pas:5842-5858` - `CopyBaseImageTo`; duzeltme `5854-5858`
- Kanca: `TVdbCopyProbeProc` `164`, alan `455`, property `941`, cagrilar `5472` ve `5689`
- Cagiranlar (degismedi): `VDbBackendV3.pas:1274` (EnsureLogBase), `3966`,
  `5678`, `5700`

**Mekanizma ve etki (duzeltme oncesi)**
Uc kopya fonksiyonu da `AcquireRead` / `AcquireWriteHold` / `EnsureIoWrite`
cagirmiyor, `FStream`/`GetRawPage` uzerinden dogrudan okuyor. `BackupTo` once
`Checkpoint(True)` yapar ama checkpoint sonunda kilitler birakilir
(`VDbPageEngine.pas:2156-2158`); `FEngCs` yalniz surec icidir. Kopya surerken
baska surec commit/checkpoint yaparsa sayfalar karisik okunur ve hedef, meta
LSN'i ile sayfa LSN'leri celisen yarim commit icerebilir; sayfa CRC'leri tek
tek dogru oldugu icin `VERIFY` bunu yakalamayabilir.

**En kucuk uretim (olculen)**
Iki surec, tek depo:
1. Ebeveyn depoyu acar, 4 heap sayfasi tahsis eder, `Flush(True)` +
   `ReleaseWrite` (depo bosta).
2. Cocuk surec tam kilidi alir (`VDbLockStream(S, False)`), `ready` dosyasini
   yazar ve kilidi `HOLD_MS` boyunca tutar.
3. Ebeveyn bu sirada `CopyCommittedTo` / `CopyCommittedIncrementalTo` /
   `CopyBaseImageTo` cagirir.
4. Ikinci varyant: ebeveyn kopyalarken `OnCopyProbe` kancasi ilk sayfada cocuk
   sureci calistirir; cocuk tam kilidi almaya calisir.

Duzeltme oncesi: 2. adimda kopya **basarili** oluyordu (tam kilit varken bile
okuyordu) ve 4. adimda cocuk tam kilidi **aliyordu** (`rc=10 ALINDI`) - yani
kopya surerken yazar serbestti. Duzeltme sonrasi: 2. adimda kopya
`EVdbPageStore: veritabani mesgul: paylasimli kilit alinamadi` ile reddediliyor,
4. adimda cocuk `rc=11 MESGUL` aliyor.

**Duzeltme**
Uc fonksiyonun govdesi `AcquireRead; try ... finally ReleaseRead; end;` ile
sarildi. Paylasimli kilit yazarlarin tam kilidini bekletir, okuma-okuma es
zamanliligi korunur; yazma islemi icinden cagrilirsa `AcquireRead` (FWriteDepth
> 0 hizli yolu) yalniz sayaci artirir, ek isletim sistemi kilidi almaz. Artimli
kopyada taban imaj dogrulamalari (DbId/Enc/Salt/KeyCheck) kilitten **once**
yapilir; kilitsiz kalan tek sey meta degil, canli sayfalar ve taban bayt
kopyasidir, bunlar da artik kilit altinda. Hata yollarinda `ReleaseRead`
`finally` ile calisir; testte `DebugReadDepth` 0 kalir.

Test kancasi `OnCopyProbe` yalniz sayfa kopyalandiktan sonra cagrilir; uretim
kodunda atanmadigi icin davranis degismez.

**Test**
`tests/copy_read_lock/copy_read_lock.lpr` (26 kontrol; `BUSY_MS=400`,
`HOLD_MS=1500`, `ALLOC_COUNT=4`):
- `C0a-d`: 4 sayfa tahsisi, depo acik, depo bosta iken cocuk tam kilidi alir
  (on kosul: testin gercekten bos depo olctugunu kanitlar), taban yedegi.
- `C1a-e`: cocuk tam kilidi tutarken `CopyCommittedTo` reddedilir, hata metni
  "mesgul" icerir, cocuk normal cikar, hedef dosya birakilmaz.
- `C2a-c`: kanca ile kopya; kopya basarili, kanca tetiklenir, kopya surerken
  cocuk tam kilidi **alamaz** (`rc=11`).
- `C3`, `C3b`: hedef `VerifyBackupImage` ile dogrulanir, okuma derinligi 0.
- `C4a-d`: ayni olcum artimli kopya icin.
- `C5a-c`: `CopyBaseImageTo` tam kilit varken reddedilir (mesaj "mesgul").
- `C6a-b`: okuma derinligi 0, `.tmp` kalintisi yok.

Test kendi veri dizinini argumandan alir; argumansiz calisirsa
`<cwd>/copy_read_lock_data` alt dizinini kullanir ve `Length(GDir) < 7` ise
`Halt(2)` ile reddeder (bkz. "Test Wipe guvenlik kurali").

**Kanit tablosu**

| Kosum | Sonuc |
|---|---|
| Eski kod, Windows (kopya kilidi yok) | 20 PASS, **6 FAIL** (C1b, C1c, C1e, C2c `rc=10 ALINDI`, C4c `rc=10`, C5b) |
| Eski kod, Linux (fpc 3.2.2) | 20 PASS, **6 FAIL** (ayni kontroller) |
| Duzeltilmis, Windows (Delphi modu, fpc 3.2.4) | **26 PASS, 0 FAIL** |
| Duzeltilmis, Linux (ObjFPC, fpc 3.2.2) | **26 PASS, 0 FAIL**, RC=0 |
| Hedefli kapilar (`build/s9/r50_gates.sh`) | copy_read_lock 26P, backup_restore 31P, incremental_trunk 10P, datawrite_identity 6P, close_gen_delete 9P, maint_lock 19P; **SONUC: PASS** |
| Genis regresyon (`build/s9/r50_reg.sh`) | single_file 35P, gate_idle_lock 14P, checkpoint_view_consistency 34P, failed_delete_consistency 56P, repl_v3 82P, disk_index_integration 49P; **SONUC: PASS** |

Loglar: `build/s9/crl/run_green.log`, `build/s9/crl_red/run_red.log`,
`build/s9/r50_linux_green.log`, `build/s9/r50_linux_red.log`,
`build/s9/r50_gates.log`, `build/s9/r50_reg.log`. Kirmizi kanit, uc
`AcquireRead;` satirinin kopya govdesinden cikarilmasiyla uretilen
`build/s9/VDbPageStore.r50_red.pas` ile alindi; kirmizi kosuda
`EReadError: Stream read error` gorulen C5b bile "mesgul" metnini saglamadigi
icin FAIL sayildi (Windows); Linux'ta kilitsiz taban kopyasi hatasiz basarili
oldu.

**Kalan sinir**
- Kilit kopya suresince tutulur; cok buyuk depolarda kopya boyunca yazarlar
  bekler. Bu bilincli bir dogruluk/gecikme takasidir.
- `CopyCommittedIncrementalTo` taban dosyayi `AcquireRead` altinda okur ama
  taban dosyanin kendisi baska bir yedek sureci tarafindan degistirilebilir;
  taban imaj `VDbReadImageMeta` ile dogrulanir, bayt kopyasinin degismezligi
  ayrica garanti edilmez.
- Kopya sonrasi meta LSN'i ile maksimum sayfa LSN'i karsilastirilmaz; kilit
  bunu gereksiz kilar (kilit altinda yarim commit olusamaz).

**Guven:** yuksek (her iki platformda red -> green reproduksiyon)

### 13.18.24 R-51 - Paylasimli kilit geri alinamazsa `FReadDepth` pozitif kaliyor (P2)

**Durum:** DUZELTILDI (once CALISTIRILARAK DOGRULANDI)

**Dosya/satir**
- `VDbPageStore.pas:1852-1862` - yeni `FailSharedLockLost` (kapsami kapatir + acik hata)
- `VDbPageStore.pas:534` - sinif bildirimi (private)
- `VDbPageStore.pas:2208-2217` - `EndIoWrite` (`eiw`)
- `VDbPageStore.pas:2824-2833` - `ReleaseWrite` (`rw`)
- `VDbPageStore.pas:3128-3138` - `ReleaseDataWrite` (`rdw`)
- `VDbPageStore.pas:3052-3066` - `AcquireDataWrite` LockExclusive except (`adw`, istisna atmaz)
- `VDbPageStore.pas:3082-3093` - `AcquireDataWrite` kimlik/tazeleme except (`adw2`, istisna atmaz)
- `VDbPageStore.pas:2084-2093` - `RefreshUnderExclusive` (`rux`, istisna atmaz)

**Mekanizma ve etki (duzeltme oncesi)**
`TakeSharedLock` basarisiz olursa `FLockedShared` False kalir ama `FReadDepth`
pozitif kalir; sonraki `AcquireRead` "ic ice" hizli yolundan yalniz sayaci
artirip cikiyor ve kilidin elde olup olmadigini denetlemiyordu. Oturum kendini
kilitli sanarken isletim sistemi kilidi yoktu; baska bir surec tam kilitle
commit/checkpoint yaparken oturum kilitsiz okuyor, POSIX'te torn sayfa
okuyabiliyordu. `ReleaseWrite`/`ReleaseDataWrite` R-41 ile hatayi yutmayi
birakmisti ama kapsami kapatmiyordu; `EndIoWrite`, `AcquireDataWrite` kurtarma
dallari ve `RefreshUnderExclusive` sonucu hic denetlemiyordu.

**Duzeltme**
Tek bir yardimci eklendi: `FailSharedLockLost(ATag)` -> `FReadDepth := 0;
FReadMark := ''; NoteL(ATag + ':sh-yok');` ve acik `EVdbPageStore`
"veritabani mesgul: paylasimli kilit %d ms icinde geri alinamadi" hatasi.
`EndIoWrite`, `ReleaseWrite`, `ReleaseDataWrite` bunu cagirir; boylece
`FReadDepth > 0` ile `FLockedShared = False` durumu olusamaz ve kapanmis
kapsamda `ReleaseRead` zararsiz no-op olur (`FReadDepth <= 0` -> erken cikis).

Asil hatayi maskelememek icin istisna atan uc kurtarma noktasi
(`AcquireDataWrite` iki except dali, `RefreshUnderExclusive` finally'si) yeni
istisna atmaz; yalniz `FReadDepth := 0` + `FReadMark := ''` yapar ve ozgun
istisnayi `raise` ile yukari tasir. Bir sonraki `AcquireRead` kilidi yeniden
almak zorunda kalir.

Not: `FReadDepth` burada "kilit sahipligi" degil "acik okuma kapsami"dir
(R-41 karari). R-51 sonrasi kilit kaybinda kapsam kapatildigi icin
`tests/lock_release_fail` LD8/LW8 beklentisi `rd=1` yerine `rd=0` oldu; bu
gevsetme degil SIKILASTIRMADIR (kilitsiz acik kapsam artik kabul edilmiyor).

**Test**
`tests/read_depth_restore/read_depth_restore.lpr` (23 kontrol). Rezervasyon
(`AcquireWriteHold`) bilincli olarak KULLANILMAZ: v3.22 kisa yolu rezervasyon
varken paylasimli kilidi almaz, o zaman "baska surec tam kilidi alamaz" olcumu
anlamsizlasirdi. `OnAfterWriteUnlock` kancasi tam kilit birakildigi anda taze
handle ile TAM kilit alir; boylece paylasimli kilidin geri alinmasi kesin
basarisiz olur.
- A (ReleaseDataWrite) / B (ReleaseWrite): okuma kapsami acik (rd=1) ->
  Release istisna atar, mesaj "mesgul" -> kanca gercekten EX aldi ->
  `DebugReadDepth = 0` -> kanca tutarken yeni `AcquireRead` reddedilir ->
  kanca birakilinca taze handle EX alir (sizinti yok) -> kapanmis kapsamda
  `ReleaseRead` zararsiz, rd=0 -> yeniden `AcquireRead` rd=1 -> kapsam
  acikken taze handle EX alamaz.
- C (yanlis pozitif): kanca yokken `ReleaseWrite` basarili, rd=1 korunur,
  `ReleaseRead` sonrasi rd=0.

**Kanit tablosu**

| Kosum | Sonuc |
|---|---|
| Duzeltme oncesi (HEAD `ffb911d`), Windows | 19 PASS, **4 FAIL** (A5, A6, B5, B6; rd=1 kaliyor) |
| Duzeltme oncesi, Linux (fpc 3.2.2) | 19 PASS, **4 FAIL** (ayni dort kontrol) |
| Duzeltilmis, Windows (Delphi modu, fpc 3.2.4) | **23 PASS, 0 FAIL** |
| Duzeltilmis, Linux (ObjFPC, fpc 3.2.2) | **23 PASS, 0 FAIL**, RC=0 |
| `tests/lock_release_fail` (R-41 kapisi, yeni beklenti) | **30 PASS, 0 FAIL** |
| Hedefli kapilar (`build/s9/r51_gates.sh`) | read_depth_restore 23P, lock_release_fail 30P, read_scope_upgrade 38P, read_hold_owner 11P, gate_idle_lock 14P, datawrite_identity 6P, checkpoint_view_consistency 34P; **SONUC: PASS** |
| Genis regresyon (`build/s9/r51_reg.sh`) | single_file 35P, maint_lock 19P, backup_restore 31P, incremental_trunk 10P, close_gen_delete 9P, copy_read_lock 26P, failed_delete_consistency 56P, repl_v3 82P; **SONUC: PASS** |

Loglar: `build/s9/rdr/run_green.log`, `build/s9/rdr_red/run_red.log`,
`build/s9/r51_linux_green.log`, `build/s9/r51_linux_red.log`,
`build/s9/r51_gates.log`, `build/s9/r51_reg.log`. Kirmizi kanit
`build/s9/VDbPageStore.r51_red.pas` (= `git show HEAD:VDbPageStore.pas`) ile
alindi; duzeltilmis dosya `build/s9/VDbPageStore.r51_fixed.pas`.

**Kalan sinir**
- `AcquireDataWrite` ve `RefreshUnderExclusive` kurtarma dallarinda asil hata
  korunur; kapsam kapatildigi icin cagiran taraf yeniden denemek zorundadir.
- `EnsureIoWrite` private oldugundan kapi, ayni yardimciyi kullanan public
  yollari (`ReleaseWrite`, `ReleaseDataWrite`) olcer; `EndIoWrite` cagrisi kod
  olarak dogrulandi (`2216`), ayri bir test yolu eklenmedi.
- Fail-closed kapsam kapatma, acik bir okuma isleminin ortasinda olusursa o
  islem yeniden `AcquireRead` yapmalidir; sozlesme bu yonde netlestirildi.

**Guven:** yuksek (her iki platformda red -> green reproduksiyon)

### 13.18.25 R-52 - `TryPrefetched` sayfa imaji dogrulamasini atliyor (P2)

**Durum:** DUZELTILDI (once CALISTIRILARAK DOGRULANDI)

**Dosya/satir**
- `VDbPageStore.pas:4349-4388` - `TryPrefetched`; duzeltme 4373-4383
- `VDbPageStore.pas:3715-3738` - normal yoldaki `CheckReadImage` (magic, `PageNoOf(P)=PageNo`, CRC)
- `VDbPageStore.pas:3785` - `ReadPageAt` (3817'de `CheckReadImage` cagirir)

**Mekanizma ve etki (duzeltme oncesi)**
Onbellek on-okuma yolu butunluk denetimini atliyordu; on-okuma iscisi AYRI ve
KILITSIZ bir handle ile okudugu icin (`VdbPrefetchWorker`) imaj tam olarak bu
kontrolun yakalamasi gereken torn/yanlis sayfa imaji olabiliyordu. `TryPrefetched`
yalniz `Move` + `Inc(FReads)` + `CheckFreshRead` yapiyor, `CheckReadImage`
cagirmiyordu. Sonuc: baska bir sayfanin GECERLI (CRC tutan) imaji istenen
sayfa olarak oturuma giriyor, `GetPage`/`GetRawPage` sessizce yanlis satir
donduruyordu. Normal (kilitli) yolda ayni imaj `ecCorrupt` ile reddedilirdi.

**Duzeltme**
`Move` sonrasi, `Inc(FReads)` oncesine `CheckReadImage(PageNo, P)` eklendi;
`EVDbException` yakalanip `Exit` (Result False) ile onbellekten vazgecilir.
Boylece gecersiz on-okuma imaji oturuma SOKULMAZ; `LoadFrame` ayni sayfayi
`ReadPageAt` ile kilitli okur ve gercekten bozuksa kanonik `ecCorrupt`
("sayfa %d: yanlis sayfa imaji (baslikta %d)") hatasini verir. `CheckFreshRead`
davranisi (bayat sayfada `EVdbPageStale`) korunur. Bu, "on-okuma bir hiz
optimizasyonudur, dogruluk degildir" sozlesmesini gerceklestirir: hatali
on-okuma yalniz o sayfayi normal yola birakir.

**Test**
`tests/prefetch_integrity/prefetch_integrity.lpr` (17 kontrol). Depo olusturup
12 canli heap sayfasi yazar (`AllocPage` + `PageInit` + `Release(no, True)` ->
`Flush`), sonra diskte hedef sayfalarin imajini BASKA GECERLI bir sayfanin tam
imajiyla degistirir (CRC gecerli, baslik PageNo yanlis). Yeniden acar, kapsam
`AcquireRead`, `PrefetchForce := True`, `PrefetchWindow(1, PageCount-1)`,
`PrefetchedPages > 0` dogrulanir; sonra:
- S3 saglam kaynak `GetPage(A)` basarili ve baslik PageNo = A (yanlis pozitif yok),
- S4 `GetPage(B)` istisna atar ve mesaj "yanlis sayfa" der,
- S5 `GetRawPage(C)` (Dogrula=False) de ayni istisnayi atar.
Dogrulama bicimi (magic/CRC bozma) yerine GECERLI-yanlis-sayfa kopyasi
secildi: `PageCheckStruct` PageNo alanini karsilastirmadigi icin magic/CRC
bozma zaten `GetPage` tarafindan reddediliyordu ve kusuru gostermezdi; asil
eksik olan `CheckReadImage`'in PageNo denetimiydi.

**Kanit tablosu**

| Kosum | Sonuc |
|---|---|
| Duzeltme oncesi (`a414c0f`), Windows | 15 PASS, **2 FAIL** (S4, S5 `ok=True`; bozuk imaj kabul) |
| Duzeltme oncesi, Linux (fpc 3.2.2) | 15 PASS, **2 FAIL** (ayni iki kontrol) |
| Duzeltilmis, Windows (Delphi modu, fpc 3.2.4) | **17 PASS, 0 FAIL** |
| Duzeltilmis, Linux (ObjFPC, fpc 3.2.2) | **17 PASS, 0 FAIL**, RC=0 |
| Hedefli kapilar (`build/s9/r52_gates.sh`) | read_depth_restore 23P, prefetch_integrity 17P, lock_release_fail 30P, read_scope_upgrade 38P, read_hold_owner 11P, gate_idle_lock 14P, datawrite_identity 6P, checkpoint_view_consistency 34P; **SONUC: PASS** |
| Genis regresyon (`build/s9/r52_reg.sh`) | single_file 35P, maint_lock 19P, backup_restore 31P, incremental_trunk 10P, close_gen_delete 9P, copy_read_lock 26P, failed_delete_consistency 56P, repl_v3 82P; **SONUC: PASS** |

Loglar: `build/s9/pfi/run_green.log`, `build/s9/pfi_red/run_red.log`,
`build/s9/r52_linux_green.log`, `build/s9/r52_linux_red.log`,
`build/s9/r52_gates.log`, `build/s9/r52_reg.log`. Kirmizi kaynak
`build/s9/VDbPageStore.r52_red.pas` (= `a414c0f:VDbPageStore.pas`), duzeltilmis
`build/s9/VDbPageStore.r52_fixed.pas`.

**Kalan sinir**
- On-okuma imaji gecersizse sayfa normal yoldan ikinci kez okunur (kucuk hiz
  kaybi); dogruluk lehine bilincli tercih.
- Sifreli akista `VDbPageOpen` basarisizligi (zaten `Exit`) ile imaj
  dogrulama hatasi ayni sekilde "onbellege alma" ile sonuclanir; ayrim normal
  yolda ortaya cikar.

**Guven:** yuksek (her iki platformda red -> green reproduksiyon)

---

## 14. SKILL13 - V3 mantiksal replikasyon veri guvenligi sertlestirmesi

SKILL10/11/11A duzeltmeleri korunarak V3 replikasyonu (V2 `VDbReplication.pas`
kapsam disi) sertlestirildi. R-53/R-54/R-55 bu bolumde; degisikliklerin tamami
`VDbReplV3.pas`, `VDbBackendV3.pas`, `VDbChangeLog.pas` ve `tests/run_gates.sh`
icinde, testler `tests/repl_v3/` altinda.

### 14.1 R-53 - Olu surecten kalan replikasyon kilidi kalici kesinti (P0) - DUZELTILDI

**Durum:** DUZELTILDI (kirmizi -> yesil kanitli)

**Dosya/satir**
- `VDbReplV3.pas:222` - `ReplHostName` (Win `GetComputerNameW` / UNIX `fpUname`)
- `VDbReplV3.pas:246` - `ReplPidAlive` (Win `OpenProcess`+`GetExitCodeProcess`;
  `ERROR_ACCESS_DENIED` -> canli; UNIX `/proc/<pid>` `fpStat`)
- `VDbReplV3.pas:288` - `ReplTryBreakStaleLock` (owner `<pid> <ms> <host>`)
- `VDbReplV3.pas` - `ReplLockAcquire` zaman asiminda en fazla bir kez devralma

**Mekanizma ve etki**
Kilit `CreateDir` ile alinan bir dizin + `owner.txt` idi. Surec kilitliyken
cokerse (cokme testi, guc kesintisi, kill -9) dizin diskte kaliyor ve ayni slot
bir daha asla kilitlenemiyordu: replikasyon kalici olarak duruyor, tek care elle
dizin silmek. Bu bir kullanilabilirlik/veri tazeligi hatasi: standby sonsuza
kadar geride kaliyor, RPO sinirsiz buyuyor.

Devralma yalniz su kosullarda yapilir: owner dosyasi okunabilir, host AYNI
makine, pid OLU (ve kendi pid'imiz degil). Farkli host, canli pid veya okunamaz
owner -> dosyaya DOKUNULMAZ (bolunmus beyin korumasi). Devralma, benzersiz
`<kilit>.stale.<pid>.<ms>` adina atomik `RenameFile` ile yapilir; yaris
kaybeden surec kilidi alamaz. Kilit suresi (5000 ms) degismedi; devralma
zaman asimi sonrasi tek seferliktir (`broken` bayragi).

**Kanit**
- Devralma gecici olarak kapatildiginda: `FAIL e7_olu_kilit_devralindi`,
  `SONUC: 81 PASS, 1 FAIL` (`build\s9\rv3_red.out`).
- Acikken: `SONUC: 82 PASS, 0 FAIL` (`build\s9\rv3b.out`).
- `e8_canli_kilit_bozulmadi` PASS (canli pid'li kilit devralinmiyor).

**Test:** `tests/repl_v3/repl_v3.lpr` e7, e8.

**Guven:** yuksek (kirmizi->yesil)

### 14.2 R-54 - `CollectGroupFiles` her PUMP'ta tum dizini tariyor: O(N^2) (P1) - DUZELTILDI

**Durum:** DUZELTILDI (olcumle kanitli)

**Dosya/satir**
- `VDbReplV3.pas:1181-1217` - yeni `CollectGroupFiles(ADir, AAfter, AMax,
  out AFirst, AGapAt)`: sinirli ileri probe, dizin taramasi/onbellek YOK
- `VDbReplV3.pas:677-680` - `GroupFileName` kanonik `g-<seq:020d>.vrgp`
- `VDbReplV3.pas:1248`, `1264-1294`, `1357-1362` - `ApplyOnce` uyarlamasi ve
  bosluk hatasi

**Mekanizma ve etki**
Eski `CollectGroupFiles` her cagrida `g-*.vrgp` icin tum dizini `FindFirst`
ile tarayip sirali `TStringList`'e dolduruyordu. `ApplyOnce` her PUMP'ta bir kez
cagrildigi icin, tasima dizini buyudukce toplam is O(N^2) oluyordu. Olculen:
900 s soak'ta verim 23 satir/s -> ~3 satir/s (dogrusal dusus), ayni veri
miktarina ulasmak giderek uzuyor.

Dosya adlari kanonik oldugu icin bir sonraki dosya dogrudan `FileExists` ile
yoklanabilir: yol artik HER ZAMAN O(AMax) (AMax = `VDBREPL_BATCH` = 256),
dizin taramasi ve onbellek yok. `AAfter+1 .. AAfter+AMax` araliginda ilk eksik
seq `stopped` yapar; ondan SONRAKI ilk var olan dosya `laterSeq` olarak
kaydedilir ve `AGapAt := AAfter + Result.Count + 1` ile bosluk bildirilir.
Yayinci (ShipOnce) gruplari SIRAYLA yazar; AMax penceresi disindaki dosya
onceki partide yakalanir, dolayisiyla bu sinirli probe bosluk teshisi icin
yeterlidir.

**Onemli:** Ilk surumde tam tarama sonucu dizin damgasi (mtime+boyut) ile
onbelleklenmisti. Linux (WSL, `/mnt/d`, DrvFs/9p) uzerinde dizin mtime'i dosya
ekleme/silmede GUNCELLENMIYOR: b4'te silinen dosyayla yazilan onbellek b7'de
bayat kaldi ve sahte `sirada bosluk: 22 bekleniyor, ilk mevcut 5` uretti
(`b7_bosluk_onarildi`/`b8_tekrar_yok_sayildi` FAIL). Bu yuzden onbellek ve
dizin taramasi tamamen kaldirildi; platformdan bagimsiz dogru davranis.

Bosluk semantigi DEGISMEDI: kesintisiz onek uygulanir, `last_seq` kaydedilir,
ardindan `gapAt <> 0` ise `sirada bosluk: <gapAt> bekleniyor (kesintisiz onek
uygulandi)` hatasi verilir; hic onek yoksa `sirada bosluk: <gapAt> bekleniyor,
ilk mevcut <first>` bildirilir - ATLAMA YOK (b5 `last_seq = gap-1`, b6 satir yok).

**Kanit**
- Windows ve Linux 82/82 kapi PASS (b4/b5/b6, b7/b8, b10 dahil).
- Linux'ta onbellekli surum b7/b8 FAIL verdi; onbellek kaldirildiktan sonra
  82 PASS (`build/wv3/run.log`).
- `duration 300`: duzeltme oncesi 3220 satir / 10,7 satir/s -> sonrasi
  11961 satir / 39,9 satir/s (`build\s9\stress_idx300.out`).

**Test:** `tests/repl_v3/repl_v3.lpr` b4-b10; `repl_v3_stress.lpr duration`.

**Guven:** yuksek

### 14.3 R-55 - ChangeLog `SeqRange`/`ExtractGroups` her cagrida tum segmentleri cozuyor (P1) - DUZELTILDI

**Durum:** DUZELTILDI (olcumle kanitli)

**Dosya/satir**
- `VDbChangeLog.pas:1708` - `TVdbLogSegIdx` (segment basina kayit dizini)
- `VDbChangeLog.pas:1765` - `LogSegIdxEnsure` (yalniz buyuyen kuyrugu tarar)
- `VDbChangeLog.pas:1897` - `LogSegIdxFirstAfter` (ikili arama)
- `VDbChangeLog.pas:2028-2047` - `TVdbLogReader.SeqRange`
- `VDbChangeLog.pas:2049-2110` - `TVdbLogReader.ExtractGroups`

**Mekanizma ve etki**
R-54 giderildikten sonra verim hala dusuyordu (300 s'de 10,7 satir/s, dilimler
1274 -> 376). Profil, maliyetin SHIP tarafinda oldugunu gosterdi: PUMP basina
`SeqRange` + `ExtractGroups` cagriliyor ve her ikisi de tum gunluk segmentlerini
bastan sona okuyup her kaydin cercevesini/CRC/HMAC'ini dogruluyordu. Yani ikinci
bir O(N^2). 12 saatlik soak'ta bu, gunluk buyudukce replikasyonun kendini
frenlemesi demek.

Artik her segment icin (Seq, Pos, IsPoint) dizini tutulur; dosya yalniz
BUYUDUGUNDE kuyruk taranir ve her yeni kayit `ReadOneRecordRaw` ile ayni
cerceve/CRC/HMAC dogrulamasindan gecer (guvenlik gevsetilmedi). Dosya kuculurse
veya ayni boyutta damgasi degisirse onbellek sifirlanir. `ExtractGroups`
segment basligini okuduktan sonra `Idx.LastSeq <= FromSeq` ise segmenti atlar,
`LogSegIdxFirstAfter` ile konuma atlar ve konumdaki kaydin seq'ini `expectSeq`
ile KARSILASTIRIR; uyusmazsa guvenli tam taramaya duser (sessiz yanlis konum
riski yok). `SeqRange` artik O(segment sayisi).

**Kanit**
- 82/82 kapi PASS.
- `duration 300` (`build\s9\stress_idx300.out`): 11961 satir, 39,9 satir/s,
  dilimler 2306/2234/2740/2545/2136 - DUZ egri.
- `duration 180` (`build\s9\stress_idx180.out`): 8996 satir, 50,0 satir/s.

**Test:** `tests/repl_v3/repl_v3.lpr` (ChangeLog okuma yollari A-G);
`repl_v3_stress.lpr duration` verim egrisi.

**Guven:** yuksek

### 14.4 R-56 - Segment dizini surec genelinde kilitsiz paylasiliyor (P1) - DUZELTILDI

**Durum:** DUZELTILDI (derleme + 82/82 kapi)

**Dosya/satir**
- `VDbChangeLog.pas:1723-1728` - `GSegIdx` + yeni `GSegIdxGate: TCriticalSection`
- `VDbChangeLog.pas:2045-2057` - `SeqRange`: dizin okumasi kilit altinda
- `VDbChangeLog.pas:2095-2120` - `ExtractGroups`: `LogSegIdxEnsure`/`FirstAfter` kilit altinda
- `VDbChangeLog.pas:2535-2552` - `initialization`/`finalization` (kilit ve kayitlar serbest)

**Mekanizma ve etki**
R-55'in getirdigi dizin `GSegIdx: TList<TVdbLogSegIdx>` surec genelinde TEK
listedir ve anahtar `Path`'tir; kilidi yoktu. Ayni surecte iki is parcacigi
(ornegin iki ayri DB'nin PUMP'u ya da ayni DB'de es zamanli SHIP/APPLY)
`SeqRange`/`ExtractGroups` cagirdiginda `TList.Add` ve `Recs` dizisinin
`SetLength` ile yeniden boyutlandirilmasi yarisabilir; sonuc bellek bozulmasi
veya yanlis konumdur. Durabilite/atomiklik gevsetilmedi; yalniz bellek ici
dizin erisimi serilestirildi.

**Kanit**
- Derleme: 2552 satir (yalniz bilinen warning/note).
- `build\s9\repl_v3.exe > build\s9\rv3_h.out` -> `SONUC: 82 PASS, 0 FAIL, 0 NOTRUN`
  (d2 iki thread'li PUMP ve d11 iki surecli PUMP dahil).

**Test:** `tests/repl_v3/repl_v3.lpr` bolum D (d2 es zamanli PUMP), A-G genel.

**Guven:** orta-yuksek (kilit kapsami SeqRange/ExtractGroups ile sinirli; dizine
baska giris yolu yok)

### 14.5 Linux'ta onceden var olan kapi sonuclari (bu degisikliklerin regresyonu DEGIL)

**Durum:** KANITLANDI - HEAD kaynagiyla A/B karsilastirmasi

Linux tam kapi paketi (`build\s9\gates_linux.log`) `KOSAN KAPI: 74`,
`SONUC: FAIL` verdi. Basarisiz 3 kapi HEAD kaynagiyla da ayni sekilde
basarisiz oldugu icin bunlar bu calismanin regresyonu degildir:

| Kapi | HEAD (baseline) kosulari | Mevcut kosu |
|------|--------------------------|-------------|
| `gate_idle_lock` | 5/5 FAIL (6/8, 11/3, 11/3, 4/10, 8/6 PASS/FAIL) | 5/5 FAIL (11/3, 11/3, 4/10, 11/3, 11/3) |
| `writer_reservation_liveness` | 2/5 FAIL (`PASS=57 FAIL=3`) | 1/5 FAIL (`PASS=57 FAIL=3`) |
| `failed_delete_consistency` | `PASS=52 FAIL=4` | `PASS=52 FAIL=4` |
| `checkpoint_view_consistency` | 5/5 rc=217 (`EInOutError: Error setting stream size`) | 5/5 rc=217 (ayni) |

`gate_idle_lock` hatalarinin imzasi ayni: `EReadError: Stream read error`
bir worker thread'inin commit'inde; `IL1/IL2/IL5` bundan turetilen sayim
farklari. `IL3` (bosta OS kilidi kalinti) her iki kaynakta da kalici.
`checkpoint_view_consistency` beser kosuda da rc=217 (`EInOutError: Error
setting stream size`) verdi; `VDbEngine.pas` bu calismada degismedi.
A/B ozeti: her uc kapida da HEAD ve mevcut kaynak ayni davranis (bkz.
`build\s9\ab_out.txt`).
`tests/repl_security/repl_security.lpr` Linux'ta derlenmiyor (`Can't find unit
WinSock`, satir 34) - dosya HEAD'de commit'li ve bu calismada degismedi, yani
onceden var olan bir platform sinirlamasi.

**Guven:** yuksek (ayni test, ayni donanim, tek fark kaynak surumu)

### 14.6 R-57 - `STOP REPLICATION` standby'yi sessizce yazilabilir yapiyordu (P1) - DUZELTILDI

**Durum:** DUZELTILDI (once CALISTIRILARAK DOGRULANDI, iki platform)

**Dosya/satir**
- `VDbReplV3.pas` - `TVdbReplSlotInfo` (`Running` alani), `LoadSlot`,
  `SaveSlot`, `ActiveSlot`, `VdbReplStart`, `VdbReplStop`,
  `VdbReplPromote`, `VdbReplStatus`
- `VDbBackendV3.pas:1766-1774` - `RequireWritable` (degismedi; rol
  `vrrStandby` iken yazmayi reddediyor)

**Mekanizma ve etki (duzeltme oncesi)**
`VdbReplStop`, slot rolunu kosulsuz `vrrNone` yapiyor, kalici rol
dosyasini (`mode`) de `vrrNone` yaziyordu. Standby'de bu, backend'in
`RequireWritable` kapisini ACIYORDU: durdurulan ikincil dugum ayni veri
tabaninda yazmaya basliyor, birincil de yazmaya devam ediyorsa iki dugum
ayni anda ilerliyordu (split-brain; sessiz veri kaybi ve geri
birlestirilemeyen dallanma). Yeniden acilis da `vrrNone` okudugu icin
salt-okunur sozlesme kalici olarak kayboluyordu.

**Duzeltme**
Rol ile "kosuyor" ayridir:
- Slota `Running: Boolean` eklendi; slot dosyasina `running=0/1` yazilir.
  Eski slot dosyalarinda anahtar yoktur; yuklemede `Role <> vrrNone` ise
  `True` varsayilir (uyumluluk).
- `ActiveSlot` artik `(Role <> vrrNone) and Running` ister; STOP edilmis
  slot PUMP/STOP tarafindan "etkin" sayilmaz.
- `VdbReplStop`: standby'de slot rolu `vrrStandby` KORUNUR, `Running=False`
  yapilir ve kalici rol dosyasi da `vrrStandby` yazilir; backend'e
  `ReplSetRole(vrrStandby, epoch)` bildirilir. Boylece durdurulan standby
  salt-okunur kalir (hem ayni oturumda hem yeniden acilista). Primary'de
  rol `vrrNone` olur (yazma zaten serbestti).
- `VdbReplPromote`: STOP edilmis standby de terfi ettirilebilir. Etkin
  slot yoksa "rol atanmis TEK slot" aranir; birden fazla rol atanmissa
  terfi REDDEDILIR (belirsizlik). Terfi `Running=True` + `vrrPrimary`.
- `VdbReplStart`: "baska etkin slot var" denetimi artik `Running` ister;
  durdurulmus bir slot yeni START'i bloke etmez.
- `VdbReplStatus`: STOP edilmis tek rollu slotu `Running=False` ile
  raporlar (operasyonel gorunurluk).

**Test**
`tests/repl_v3/repl_v3.lpr` bolum F genisletildi:
- `f7_stop_sonrasi_yazma_reddedildi` - STOP sonrasi INSERT `standby`
  hatasiyla reddedilir,
- `f7b_stop_reopen_yasak` - kapat/yeniden ac sonrasi da reddedilir
  (rol dosyasi kalici),
- `f8_promote` - acik terfi basarili,
- `f9_promote_sonrasi_yazma` - terfi sonrasi yazma kabul edilir.
Eski beklenti (`f7_stop_sonrasi_yazma`: "yazma yeniden kabul edildi")
sozlesme geregi SIKILASTIRILDI; test gevsetilmedi.

**Kanit tablosu**

| Kosum | Sonuc |
|---|---|
| Duzeltme oncesi (HEAD `91422ab`), Windows | **81 PASS, 4 FAIL** (f7, f7b, f8, f9) |
| Duzeltme oncesi, Linux (fpc 3.2.2) | **81 PASS, 4 FAIL** (ayni dort kontrol) |
| Duzeltilmis, Windows (Delphi modu, fpc 3.2.4) | **85 PASS, 0 FAIL, 0 NOTRUN** |
| Duzeltilmis, Linux (ObjFPC, fpc 3.2.2) | **85 PASS, 0 FAIL, 0 NOTRUN** |
| Hedefli kapilar (`build/s9/r4546_gates.sh`, 11 kapi) | **SONUC: PASS** |
| Genis regresyon (`build/s9/r4546_reg.sh`, 8 kapi) | **SONUC: PASS** (repl_v3 85P) |

Loglar: `build/s9/repl/run_green.log`, `build/s9/repl_red/run_red.log`,
`build/s9/rpl03_linux_green.log`, `build/s9/rpl03_linux_red.log`,
`build/s9/rpl03_gates.log`, `build/s9/rpl03_reg.log`.

**Kalan sinir**
- Durdurulmus bir standby "rol atanmis" sayilir; ayni DB'de farkli adla
  yeni START, o slot DROP edilene kadar reddedilir. Bu bilincli tek-rol
  garantisidir; operasyonel olarak `STOP` + `DROP` gerekir.
- STOP, bir standby'yi "duraklatilmis standby" olarak birakir; otomatik
  terfi yoktur (acik `PROMOTE` sart). Bu, Task3-6'nin istedigi sozlesmedir.

**Guven:** yuksek (iki platformda kirmizi -> yesil)

### 14.7 SKILL18 belgesinin guncel koda karsi dogrulanmasi

**Durum:** DOGRULANDI (statik belge, HEAD `91422ab`)

`VDB_SKILL18_REPLICATION_HARDENING.md` (depo kokunde, commit disi) eski
bir HEAD'e (`dfe2fb2`) dayanan STATIK bir incelemedir. 12 bulgunun 11'i
guncel kaynakta ZATEN kapalidir; 1'i (RPL-03'un STOP maddesi) R-57 ile
kapatildi, RPL-02'nin kimlik baglama siniri da R-58 ile kapatildi. Bulgu -> kanit yolu:

| RPL | Durum | Guncel kaynakta kanit |
|---|---|---|
| RPL-01 ChangeLog sifreleme | KAPALI | `VDbChangeLog.pas` AES-256-CTR + HMAC-SHA256, amac-ayrik KDF, KeyId; `repl_v3` G grubu (canary, yanlis anahtar, bit flip) |
| RPL-02 grup dosyasi kimlik dogrulama | KAPALI (kimlik baglama R-58) | `WriteGroupFile`/`ReadGroupFile` v3: nonce+MAC (once MAC, sonra coz), fail-closed; DbId + slot IdCrc/MAC kapsaminda; `repl_v3` G + b12-b14 |
| RPL-03 standby salt-okunur | KAPALI (STOP boslugu R-57) | `RequireWritable`, `ReplSetApply`, `LoadReplPolicy`; `repl_v3` F (f1-f9) |
| RPL-04 slot/surec kilidi | KAPALI | `ReplLockAcquire` + bayat kilit devralma; CREATE/START/STOP/PROMOTE/DROP/PUMP kilitli; `repl_v3` D/E |
| RPL-05 slot atomik yazim | KAPALI | `ReplTempName` + `VDbFlushStream` + `ReplReplaceFile` + `VDbFlushDir`; hata halinde yalniz temp silinir |
| RPL-06 PUMP SaveSlot sonucu | KAPALI | `VdbReplPump`: `if not SaveSlot(...) then Exit(False)` |
| RPL-07 grup/kopya atomik | KAPALI | `WriteGroupFile`, `CopyFileAtomic` ayni temp+fsync+replace deseni |
| RPL-08 parser sinirlari | KAPALI | magic/surum/CRC/kind/flags/uzunluk/tam boyut/nonce/tag/DataCrc; `repl_v3` C |
| RPL-09 path traversal | KAPALI (reparse R-59) | `SafeBaseName` tek bilesen (ayrac, `..`, `:`, kontrol karakteri reddi) + `ReadGroupFile`/`ApplyOnce` zorunlu; kanonik icerme + yol boyunca baglanti reddi (`ReplPathInsideDir`/`ReplRejectReparse`); `repl_v3` C5 + H |
| RPL-10 replikasyonda ChangeLog durabilitesi | KAPALI | `ReplEnsureDurableLog` (START ve PROMOTE) |
| RPL-11 `run_gates.sh` OpenSSL env | KAPALI | `VDB_USER_CRYPTO_DLL` saklanir; kapilar gercekten kosar ya da SKIP |
| RPL-12 V3 replikasyon kapisi | KAPALI | `tests/repl_v3/repl_v3.lpr` (98 kontrol) + `run_gates.sh` kaydi |

**Kalan gercek sinirlar (dokumante edilmis, kapatilmadi)**
- ~~Grup dosyasi basligi DB/slot KIMLIGINE bagli degil~~ **DUZELTILDI (R-58,
  format v3):** baslik artik DbId + slot adini tasir, IdCrc ve (sifreli
  modda) MAC kapsamindadir; yanlis DB/slot grubu KABUL EDILMEZ. Bakiniz
  §14.8.
- `SafeBaseName` tek dosya adi oldugu icin dizin disina cikis yapisal
  olarak imkansizdir; ancak tasima dizinindeki bir reparse/symlink noktasi
  ayrica denetlenmez. Tasima dizinine yazabilen bir saldirgan grup
  dosyasini da degistirebileceginden (MAC bunu yakalar) bu, mevcut tehdit
  modelinde ek bir yetki vermez. **DUZELTILDI (R-59):** tasima yolu artik
  kanonik icerme + yol boyunca baglanti (reparse) reddi ile denetlenir;
  okuma, yazma ve taban RESTORE noktalarinda zorunludur. Bakiniz §14.9.
- ~~SKILL18 Task10'un istedigi operasyonel dokumantasyon ayri bir belge
  olarak yazilmadi~~ **TAMAMLANDI (R-60):**
  `docs/engineering/REPLICATION_OPERATIONS.md` — roller/salt-okunur,
  terfi/fencing, anahtar yasami, format surumleri, kilit sirasi, atomik
  replace, commit dayaniklilik sirasi, slot-save oncesi cokme kurtarmasi,
  yedek/geri yukleme ve "consensus degil" acik ifadesi. Bakiniz §14.10.

**Guven:** yuksek (her satir guncel kaynakta karsiligiyla eslesti)

### 14.8 R-58 - Tasima grubu DB/slot kimligine bagli degildi (P2) - DUZELTILDI

**Durum:** DUZELTILDI (once CALISTIRILARAK DOGRULANDI, iki platform)

**Dosya/satir**
- `VDbReplV3.pas` - `VDBREPL_VER_ID`/`VDBREPL_HDR_ID` ve `VDBREPL_ID_*`
  sabitleri; `TVdbReplHdr` (`DbId`, `SlotName`); `IVdbReplHost.ReplDbId`;
  `VdbReplDbId`; `WriteGroupFile` (`AOwnerDbId`, `AOwnerSlot`);
  `ReadGroupFile` (`AExpectDbId`, `AExpectSlot`); `TVdbReplSlotInfo`
  (`SourceDbId`); `ShipOnce`; `ApplyOnce`
- `VDbPageStore.pas` - `property DbId: QWord read FDbId;`
- `VDbBackendV3.pas` - `ReplDbId` (`FEng.Store.DbId`)

**Mekanizma ve etki (duzeltme oncesi)**
Grup basligi yalniz sira/tur/devir tasiyordu. Sifreli modda MAC anahtari DB
anahtarindan turedigi icin yanlis ANAHTAR reddediliyordu; ama ayni anahtari
paylasan iki farkli veritabani (veya ayni DB'nin iki farki slota ait
gruplari) birbirine uygulanabiliyordu. Tasima dizinine erisebilen bir
operatorun yanlis DB/slot dizinini gostermesi sessiz veri karisimina yol
acabilirdi.

**Duzeltme**
- Format v3: baslik 384 bayt (64 cekirdek + 320 kimlik blogu). Kimlik blogu
  DbId (QWord), slot adi uzunlugu, slot adi (256 bayt) ve IdCrc tasir.
  Sifreleme ayri surum degil `VDBREPL_FLAG_ENC` bayragidir; tek surum hem
  sifresiz hem sifreli tasir.
- `WriteGroupFile` slot adini zorunlu kilar (1..255); DbId + slot basliga
  yazilir, IdCrc tum basligi kapsar; sifreli modda MAC 384 baytin tamamini
  kapsar.
- `ReadGroupFile` yalniz v3 kabul eder; v1/v2 acik hata ile reddedilir
  ("eski surum... slot yeniden kurulmali"). IdCrc dogrulanir, DbId/slot
  beklentiyle karsilastirilir; MAC once dogrulanir sonra cozulur.
- Ikincil taraf kimligi `Slot.SourceDbId` ile BAGLAR (TOFU): ilk basarili
  grupta ogrenilir, sonra her grup ayni DbId'yi tasimak zorundadir. Ikincil
  kendi DbId'siyle karsilastirmaz (taban RESTORE oncesi farklidir).

**Test**
`tests/repl_v3/repl_v3.lpr`: `CraftV3` eklendi, `FixHeaderCrc` IdCrc de
onarir; `b9`/`b10`/`c5` v3 crafting'e cevrildi; yeni `b12` (baska DbId
reddi), `b13` (baska slot reddi), `b14` (v1 surum reddi); `g5` v3 +
sifreleme bayragi bekler; `g11` bit-flip konumu 384 basliga gore.

**Kanit tablosu**

| Kosum | Sonuc |
|---|---|
| Duzeltme oncesi (HEAD `fadffb3`), Windows | **74 PASS, 7 FAIL** (b9, b12, b13, b14, c5, g5, g11) |
| Duzeltme oncesi, Linux (fpc 3.2.2) | **74 PASS, 7 FAIL** (ayni yedi kontrol) |
| Duzeltilmis, Windows (Delphi modu, fpc 3.2.4) | **88 PASS, 0 FAIL, 0 NOTRUN** |
| Duzeltilmis, Linux (ObjFPC, fpc 3.2.2) | **88 PASS, 0 FAIL, 0 NOTRUN** |
| Hedefli kapilar (`build/s9/r4546_gates.sh`, 11 kapi) | **SONUC: PASS** |
| Genis regresyon (`build/s9/r4546_reg.sh`, 8 kapi) | **SONUC: PASS** (repl_v3 88P) |

Loglar: `build/s9/repl/run_green.log`, `build/s9/repl_red/run_red.log`,
`build/s9/rpl02b_linux_green.log`, `build/s9/rpl02b_linux_red.log`,
`build/s9/rpl02b_gates.log`, `build/s9/rpl02b_reg.log`.

**Kalan sinir**
- v1/v2 tasima dosyalari artik KABUL EDILMEZ. Bu bilincli bir uyumluluk
  kirilmasidir: kimliksiz gruplari kabul etmek baglamayi anlamsiz kilardi.
  Yari yolda kalan bir standby slotu yeniden kurulmalidir.
- Kaynak kimligi TOFU ile ogrenilir; ilk grubun guvenilir kanaldan gelmesi
  gerekir (tasima dizini zaten MAC ile korunur).

**Guven:** yuksek (iki platformda kirmizi -> yesil)

### 14.9 R-59 - Tasima dizinindeki reparse/symlink noktalari denetlenmiyordu (P2) - DUZELTILDI

**Durum:** DUZELTILDI (once CALISTIRILARAK DOGRULANDI, iki platform)

**Dosya/satir**
- `VDbReplV3.pas` - `ReplIsLink`, `ReplPathInsideDir`,
  `ReplRejectReparse`; uygulama noktalari `ReadGroupFile` (okumadan once),
  `ShipOnce` (tasima dizinine yazmadan once), `ApplyOnce` (taban RESTORE
  yolu: icerme + baglanti); teshis erisimcileri `VdbDebugPathInsideDir`,
  `VdbDebugRejectReparse`
- `tests/repl_v3/repl_v3.lpr` - H grubu (h0..h9), `MakeDirLink`,
  `RunCmdW`

**Mekanizma ve etki (duzeltme oncesi)**
`SafeBaseName` yalnizca TEK dosya adi oldugunu garanti ediyordu; bu yol
bilesenleriyle (`..`, ayrac, surucu) kacisi engelliyordu. Ancak tasima
dizini icindeki bir nokta (Windows junction veya Unix symlink) baska bir
agaca isaret ederse, `<dest>/<slot>/bases` uzerinden yapilan taban RESTORE
ve grup okuma/yazma o agactan islem goruyordu. Yani "tasima dizini" siniri
baglanti uzerinden asilabiliyordu. Ayni sekilde bir grup dosyasi baglanti
ise tasima disindaki bir dosya okunabilirdi.

**Duzeltme**
- `ReplIsLink`: Unix'te `fpLStat` + `S_IFLNK` (FileGetAttr baglantiyi
  cozerdi), Windows'ta `FileGetAttr and FILE_ATTRIBUTE_REPARSE_POINT
  ($400)`. Windows'ta `faSymLink` sabiti tasinabilirlik uyarisi verdigi
  icin deger dogrudan sabittir.
- `ReplPathInsideDir`: `ExpandFileName` ile `..` bilesenlerini cozer ve
  harf duyarsiz (Windows) onek karsilastirmasi yapar; kanonik icerme.
- `ReplRejectReparse`: yolu son bilesenden kok'e kadar dolasir; herhangi
  bir bilesen baglanti ise acik hatayla reddeder (yalniz son bilesene
  bakmak yetmez, ara dizin de baglanti olabilir).
- Uygulama: `ReadGroupFile` dosyayi acmadan once; `ShipOnce` tasima
  dizinini olusturduktan sonra yazmadan once; `ApplyOnce` taban imajini
  `RestoreFrom` cagirmadan once icerme + baglanti denetimi. Hata halinde
  islem REDDEDILIR (fail-closed).

**Test**
`tests/repl_v3/repl_v3.lpr`: yeni H grubu (h0..h9). h3/h4 kanonik icerme
kabul/`..` reddi; h5 Windows'ta `mklink /J`, Unix'te `fpSymLink` ile
`<slot>/bases` baglantisi kurar; h6 baglanti reddi; h7 temiz yol kabul;
h8/h9 baglantili tasima dizininden taban RESTORE'un REDDEDILDIGINI uctan
uca dogrular.

**Kanit tablosu**

| Kosum | Sonuc |
|---|---|
| Duzeltme oncesi (HEAD `5c9dd17`), Windows | **95 PASS, 3 FAIL** (h4, h6, h9) |
| Duzeltme oncesi, Linux (fpc 3.2.2) | **95 PASS, 3 FAIL** (ayni uc kontrol) |
| Duzeltilmis, Windows (Delphi modu, fpc 3.2.4) | **98 PASS, 0 FAIL, 0 NOTRUN** |
| Duzeltilmis, Linux (ObjFPC, fpc 3.2.2) | **98 PASS, 0 FAIL, 0 NOTRUN** |
| Hedefli kapilar (`build/s9/r4546_gates.sh`, 11 kapi) | **SONUC: PASS** |
| Genis regresyon (`build/s9/r4546_reg.sh`, 8 kapi) | **SONUC: PASS** (repl_v3 98P) |

Loglar: `build/s9/repl/run_h_green.log`, `build/s9/repl_red2/run_red.log`,
`build/s9/r59_linux_green.log`, `build/s9/r59_linux_red.log`,
`build/s9/r59_gates.log`, `build/s9/r59_reg.log`.

**Kalan sinir**
- Denetim yol bilesenlerini (dizin + dosya) kapsar; denetim ile gercek
  acma/yazma arasinda baglantinin sonradan degistirilmesi (TOCTOU) teorik
  bir yaris penceresidir. Tasima dizinine yazabilen bir saldirgan zaten
  grup MAC'ini de gecemedigi icin mevcut tehdit modelinde ek yetki
  vermez; tam kapatma platforma ozgu "yeniden parse etmeden ac" API'si
  gerektirir.
- Denetim `ExpandFileName` ile sembolik ust dizinleri cozer; cok uzun/ag
  yollari icin `guard` siniri (64 bilesen) asilirsa yol kabul edilir
  (pratikte tasima dizinleri sigdir).

**Guven:** yuksek (iki platformda kirmizi -> yesil)

### 14.10 R-60 - SKILL18 Task10 operasyonel dokumantasyonu yoktu (P3) - TAMAMLANDI

**Durum:** TAMAMLANDI (dokumantasyon; kod degisikligi yok)

**Dosya**
- `docs/engineering/REPLICATION_OPERATIONS.md` (yeni)

**Neden ayri belge**
Task10'un istedigi sozlesme (roller, terfi/fencing, anahtar yasami,
format surumleri, kilit sirasi, atomik replace, commit dayaniklilik
sirasi, slot-save oncesi cokme, yedek/geri yukleme) `REVIEW_FINDINGS`
icinde dagilmis ve test dosyalarina gomuluydu; operatorun tek yerden
okuyacagi bir belge yoktu.

**Icerik (11 madde)**
1. Dosya tabanli replikasyonun consensus/otomatik failover OLMADIGI acik
   ifadesi.
2. Rol tablosu (`vrrNone`/`vrrPrimary`/`vrrStandby` x `Running`) ve
   zorunlu salt-okunur davranis; `RequireWritable`, kalici `mode`,
   `FReplApplying` kapsami; R-57 STOP sozlesmesi.
3. PROMOTE akisi, tek-slot sarti, monoton epoch, `H.Epoch < S.Epoch`
   reddi; eski birincilin hala yazabilmesi siniri.
4. ChangeLog AES-256-CTR+HMAC-SHA256 ve `.vrgp` transport anahtari
   (`VDBREPL-TRANSPORT-v1`), `VDBREPL_FLAG_ENC`, anahtar yasam dongusu
   (rotasyon yok, kayip = kurtarilamaz, TOFU `SourceDbId`).
5. v1/v2 RED / v3 KABUL, 384 bayt kimlik bagli baslik, GENBREAK.
6. Iki kilit (`_db.lock`, `<slot>.slot.lock`), sahiplik, bayat devralma,
   "iki kilit ayni anda tutulmaz -> deadlock yok" kurali.
7. `ReplTempName` + `VDbFlushStream` + `ReplReplaceFile`
   (Win `MoveFileEx REPLACE_EXISTING|WRITE_THROUGH`, POSIX `rename`) +
   `VDbFlushDir`; hedef ya eski ya yeni tam dosya.
8. `ReplEnsureDurableLog` ve commit -> dayanikli gunluk -> ship sirasi.
9. Grup uygulandi/slot yazilmadan cokme: idempotent tekrar uygulama,
   at-least-once gunluk tekrari.
10. Yedek unsurlari (DB+WAL, `.slot`, `mode`, `bases/`), rutin yedek,
    geri yukleme adimlari, dogrulama.
11. Bilinen sinirlar tablosu.

**Kanit**
- Icerikteki her davranis guncel kaynakta karsiligiyla eslesti
  (`VDbReplV3.pas`, `VDbBackendV3.pas`, `VDbChangeLog.pas`); test
  sayilari (98 kontrol, 11+8 kapi) R-59 kosusuyla ayni.
- Bu bir dokumantasyon kalemidir; kirmizi/yesil test dongusu gerektirmez
  (davranis degismedi).

**Kalan sinir**
- Belge davranisi tarif eder; yeni ozellik eklenirse ilgili madde ve
  `repl_v3` kontrolu birlikte guncellenmelidir. Dokumanla kod arasinda
  otomatik tutarlilik kapisi yoktur (bilincli: Task10 dokumantasyon
  istedi, kod-kapi eslestirmesi istemedi).

**Guven:** yuksek (her madde kaynakla eslesti)

---

### 14.11 R-61 - SKILL18 Part D-3: gecikme/saglik tanisi yoktu (P3) - EKLENDI

**Durum:** EKLENDI (kirmizi→yesil, iki platform)

**Dosya/satir**
- `VDbReplV3.pas` - `TVdbReplHealthState`, `TVdbReplHealth`,
  `VdbReplHealth`, `TransportNewestSeq`
- `tests/repl_v3/repl_v3.lpr` - I grubu (i0..i11)
- `docs/engineering/REPLICATION_OPERATIONS.md` - §11

**Mekanizma ve etki (ekleme oncesi)**
Operator, birincilin ne kadar geride oldugunu ya da ikincilin tasima
dizinindeki gruplari uygulayip uygulamadigini yalniz `VdbReplStatus`in
`LastSeq`/`Shipped` sayaclari ve dosya listesinden tahmin edebiliyordu.
Ozellikle ikincil tarafta "tasima dizininde kac grup var, kaci uygulandi"
sorusunun dogrudan cevabi yoktu; tani icin elle dizin taramak gerekiyordu.

**Duzeltme**
`VdbReplHealth(db, H, msg)` salt-okunur tani ekler; hicbir dosya yazmaz,
kilit almaz, rol degistirmez.

- Birincil: `SourceSeq` = yerel ChangeLog'un en buyuk seq'i,
  `LocalSeq` = tasinan son seq, `GapSeqs` = fark.
- Ikincil: `SourceSeq` = tasima dizinindeki en buyuk grup seq'i
  (`g-*.vrgp` kanonik ad), `LocalSeq` = uygulanan son seq.
- `NewestGroupAgeMs` = en yeni tasima dosyasinin DOS zaman damgasindan
  yasi (2 sn cozunurluk, negatif 0'a kirpilir).
- `State`: `vhsNoSlot`, `vhsStopped` (R-57), `vhsNoTransport`,
  `vhsBacklog`, `vhsCurrent`.
- Esik/alarm YOKTUR; yorum operatorundur. Tasima dizini bir baglanti ise
  tani R-59 ile ayni sekilde REDDEDILIR (`TransportNewestSeq` ->
  `ReplRejectReparse`).

**Test (I grubu)**
- i0 slot yok; i1 birincil baslat; i2 tasinmamis kayit -> `Backlog`
  (`GapSeqs>=1`, `SourceSeq>LocalSeq`); i3 tasima; i4 `Current`,
  `GapSeqs=0`, yas>=0.
- i5 ikincil baslat; i6 tasima dizini dolu/uygulanmamis -> `Backlog`;
  i7 uygula; i8 `Current`, `LocalSeq=SourceSeq`.
- i9–i11 tasima dizini junction: slot baslar ama tani `False` +
  `baglanti` mesaji.

**Kanit (kirmizi→yesil)**

| Kosu | Sonuc | Log |
|---|---|---|
| Windows yesil | 110 PASS, 0 FAIL, 0 NOTRUN | `build/s9/repl/run_i_green.log` |
| Windows kirmizi (HEAD + stub) | 100 PASS, 1 FAIL (i2) | `build/s9/repl_red3/run_red.log` |
| Linux yesil (fpc 3.2.2) | 110 PASS, 0 FAIL | `/tmp/vdb_rpl02b_green_bfxgOl/run.log` |
| Linux kirmizi | 100 PASS, 1 FAIL (i2) | `/tmp/vdb_rpl02b_red_LVOULA/run.log` |
| Hedefli kapilar | 11/11 PASS | `build/s9/r61_gates.log` |
| Regresyon kapilari | 8/8 PASS (repl_v3 110) | `build/s9/r61_reg.log` |

Kirmizi kopya HEAD `6cac560` + yalniz tip/sozlesme ve `False` donen stub;
kaynak `_fixed` ile geri yuklendi (`fc /b` temiz).

**Kalan sinir**
- Esik, alarm ve otomatik failover yoktur (bilincli).
- `NewestGroupAgeMs` DOS zaman damgasina baglidir (yerel saat, ~2 sn).
- Ikincinin uygulama zamani kalici saklanmaz; tani yalniz en yeni grubun
  yasini verir, "ne zaman uygulandi" sorusunu cevaplamaz.
- Birincil `GapSeqs` seq araligidir, kayit sayisi degildir; gunluk
  kirpildiktan sonra "mevcut aralik" olarak okunmalidir.

**Guven:** yuksek (iki platformda kirmizi→yesil; kapilar yesil)

---

### 14.12 R-62 - SKILL18 Part D-4: saklama (retention) ack'e bagli degildi (P2) - EKLENDI

**Durum:** EKLENDI (kirmizi→yesil, iki platform)

**Dosya/satir**
- `VDbChangeLog.pas` - `PruneCore` (ortak cekirdek), `Prune`,
  `PruneToSeq`, `VdbLogPruneToSeq`
- `VDbReplV3.pas` - `TVdbReplPruneResult`, ack yardimcilari
  (`ReplFileSize`, `ReplHexOf`, `AckMacInput`, `AckMacOf`, `AckPathOf`,
  `WriteAck`, `ReadAck`), `IVdbReplHost.ReplEnsureLogBase`,
  `VdbReplPrune`, standby START/PUMP ack yazimi
- `VDbBackendV3.pas` - `ReplEnsureLogBase`
- `tests/repl_v3/repl_v3.lpr` - J grubu (j0a..j8f)
- `docs/engineering/REPLICATION_OPERATIONS.md` - §12

**Mekanizma ve etki (ekleme oncesi)**
Tasima dizinindeki `g-*.vrgp` grup dosyalari ve kaynak ChangeLog
sonsuza kadar buyuyordu. Var olan budama (`VdbLogPruneAt`) yalniz
ZAMANA bagliydi; "ikincil bu gruplari gercekten uyguladi mi" sorusuna
bagli bir saklama kurali yoktu. Operator elle dosya silerse, henuz
uygulanmamis bir grubu silip ikincili sessizce kalici olarak geride
birakabilirdi (veri kaybi riski).

**Duzeltme**
- `VdbLogPruneToSeq(db, MinSeq, KeepBases, ...)`: yalniz `MinSeq`'ten
  KUCUK gruplardan olusan ONEK segmentleri silinir. `keepFrom` =
  `max(en yeni taban seq, MinSeq)`; sonra `KeepBases` taban-tabani
  kurali uygulanir. En yeni segment asla silinmez; `MinSeq<=0` ->
  `False` + `gecersiz ack siniri`. `Prune` davranisi degismedi
  (`PruneCore(CutoffMs, 0, ...)`).
- Ack dosyasi `<slotDir>/ack`: `vdb.repl.ack=1`, `slot`, `source_db_id`,
  `seq`, `mac`. `mac = HMAC-SHA256(tkey, "VDBREPL-ACK-v1|<slot>|<dbid>|<seq>")`
  (hex). Atomik yazim (temp + `ReplReplaceFile` + `VdbFlushDir`).
  Ikincil START'ta ve her basarili PUMP'ta `SaveSlot` basarisindan
  SONRA yazar; yazilamazsa PUMP sonucu degismez, mesaja
  `[UYARI: ack yazilamadi: ...]` eklenir.
- `VdbReplPrune(db, R, msg)`: YALNIZ etkin birincil slotta. Slot kilidi
  + yeniden okuma, tasima dizini reparse reddi, ack dogrulama
  (`ReadAck`: surum, slot, `source_db_id`, `seq>=0`, MAC), ack'i
  `LastSeq`'e kirpma, `LastSeq >= logMax` degilse
  `tasinmamis grup var ... once PUMP` reddi, sonra `ReplEnsureLogBase`
  ile taze taban. Tasimada en kucuk seq (taban isareti) ve `seq>=ack`
  korunur; `bases/` dokunulmaz. Gunlukte `VdbLogPruneToSeq(ack,1)`.
  Ack yok/gecersizse HICBIR SEY silinmez (guvenli varsayilan).
- SQL yuzeyi YOKTUR: `PRUNE` anahtar sozcugu parser'a eklenmedi;
  budama yalniz API seviyesindedir (bilincli, belgede acikca yazili).

**Test (J grubu)**
- j0a birincil start; j0b ship; j0c ikincil start; j0d apply;
  j0e ack yazildi (`seq=41`).
- j1 bozuk MAC -> red (`ack imzasi gecersiz`); j1b grup sayisi
  degismedi (once=41 sonra=41).
- j2 ack yok -> red; dosya silinmedi.
- j3a/b yeniden tasindi/uygulandi; j3c ack=56; j3d budama basarili
  (54 grup); j3e `DroppedGroups=54`; j3f ack siniri korunur
  (ack=56, min=1).
- j4a taban isareti (min seq) korunur; j4b `bases/` dizini korunur.
- j5a/b budama sonrasi replikasyon calisir; j5c veri ayni (`'j60'`).
- j6 ikincil budama reddi (`birincil`).
- j7a ack yolu junction; j7b budama reddi (`baglanti`).
- j8a taban seq=1; j8a2 ikinci taban seq=12; j8b 8 segment;
  j8c `VdbLogPruneToSeq(lp,20,1)` -> 2 segment silindi; j8d 8->6;
  j8e son seq=32 (`lastWritten` ile esit); j8f sifir sinir reddi.

**Kanit (kirmizi→yesil)**

| Kosu | Sonuc | Log |
|---|---|---|
| Windows yesil | 139 PASS, 0 FAIL, 0 NOTRUN | `build/s9/repl/run_j_green2.log` |
| Windows kirmizi 1 (iki birim red) | 114 PASS, 1 FAIL (`j0e_ack_yazildi`) | fail-fast: `if ackSeq<1 then Exit` nedeniyle j1-j8 kosmadi |
| Windows kirmizi 2 (yalniz ChangeLog red) | 137 PASS, 2 FAIL (`j8c_seq_budandi`, `j8f_sifir_sinir_red`) | `build/s9/repl/run_j_red2.log` |
| Linux yesil (fpc 3.2.2) | 139 PASS, 0 FAIL | `/tmp/vdb_rpl02b_r62green_OURg9r/run.log` |
| Linux kirmizi 1 | 114 PASS, 1 FAIL (`j0e`) | `/tmp/vdb_rpl02b_r62red_l5TY1i/run.log` |
| Linux kirmizi 2 | 137 PASS, 2 FAIL | `/tmp/vdb_rpl02b_r62red2_N3nD7t/run.log` |
| Linux yesil 2 (restore sonrasi) | 139 PASS, 0 FAIL | `/tmp/vdb_rpl02b_r62green2_zg3x8w/run.log` |
| Hedefli kapilar | 11/11 PASS | `build/s9/r62_gates.log` |
| Regresyon kapilari | 8/8 PASS (repl_v3 139) | `build/s9/r62_reg.log` |

Kirmizi kopya HEAD `a222a23` + sozlesmeyi koruyan stub'lar
(`VdbReplPrune` ack kontrolsuz siler, `VdbLogPruneToSeq` no-op);
kaynak `_fixed` ile geri yuklendi (`fc /b` temiz). Yedekler:
`build/s9/VDbReplV3.pas.r62_fixed.pas`,
`build/s9/VDbChangeLog.pas.r62_fixed.pas`.

**Kalan sinir**
- SQL yuzeyi yok; budama yalniz API (`VdbReplPrune`).
- Otomatik/zamanlanmis budama yoktur; operator acikca cagirir.
- Tek etkin slot vardir: ack tek ikincilin konumudur. Cok ikincil icin
  en kucuk ack gerekir (bu surumde yok).
- Sifresiz DB'de `tkey` bostur: ack butunlugu degil, "guvenilir kanal"
  varsayimi gecerlidir (belgede yazili).
- Yeni/re-seed ikincil, budanmis onek yuzunden acik bosluk hatasi alir;
  sessiz atlama yoktur, yeniden tohumlama gerekir.
- Budama geri alinamaz; silinen segmentler/taban imajlari kurtarilamaz.

**Guven:** yuksek (iki platformda kirmizi→yesil; 11+8 kapi yesil)

---

### 14.13 R-63 - EXPLAIN FORMAT JSON yoktu (P3) - EKLENDI

**Durum:** EKLENDI (kirmizi→yesil, iki platform)

**Dosya/satir**
- `VDbAst.pas` - `TSqlExplainStmt.FormatJson: Boolean` (alan + ctor)
- `VDbParser.pas` - `ParseEx` EXPLAIN dali, `ANALYZE` sonrasi `FORMAT JSON`
  ayristirma; JSON disi format -> kontrollu `ecSyntaxError`
- `VDbExecutor.pas` - `ExecExplain` icinde `JsonQ`/`BuildJson` ve
  `FormatJson` JSON cikis dali; `Analyze` sayilari (`actualRows`, `execMs`)
- `tests/sql_features/sql_features.lpr` - `CaseExplainJson` (SF10, 13 kontrol)
- `kullanim.md` / `usage.md` - `EXPLAIN [ANALYZE] FORMAT JSON` ornekleri
- `build/s9/r4546_reg.sh` - `sql_features` regresyon kapisi (8 -> 9)

**Mekanizma ve etki (ekleme oncesi)**
`EXPLAIN` yalniz insan-okur metin plan donduruyordu (`Res.Fields[0] =
'QUERY PLAN'`, satir basina bir plan satiri). Bir uygulama/AI ajaninin plani
programatik okumasi icin yapisal bir bicim yoktu; ciktiyi metin ayristirmak
gerekiyordu. `EXPLAIN [ANALYZE] ...` kabul ediliyordu ama `FORMAT` sozcugu
parser'da taninmiyordu (`EXPLAIN sonrasi SELECT/INSERT/UPDATE/DELETE
bekleniyor, "FORMAT" bulundu`).

**Duzeltme**
- Sozdizimi: `EXPLAIN [ANALYZE] FORMAT JSON <ic cumle>`. Duz
  `EXPLAIN (FORMAT JSON)` (PostgreSQL parantez bicimi) **DESTEKLENMEZ**;
  bu bilincli bir sinirdir ve belgede acikca yazilidir. JSON disi bir
  `FORMAT <x>` kontrollu sozdizimi hatasi verir, sessiz yutma yoktur.
- Cikti: tek satir / tek hucre JSON:
  `{"format":"vdb-explain-1","analyze":<bool>,"plan":["..."],`
  `"actual_rows":<n|null>,"execution_ms":<n|null>}`.
  `plan` satirlari duz metin planin VERBATIM (aynen) dizisidir; uydurma
  maliyet/dugum agaci URETILMEZ. Alan adi `QUERY PLAN` kalir.
- `ANALYZE` kapaliyken `actual_rows`/`execution_ms` = `null` (uydurma
  sayi yok); `ANALYZE` acikken gercek satir sayisi ve olculen sure yazilir.
- `JsonQ` yerel yardimcisi JSON kacisi yapar (`"`, `\`, kontrol karakterleri
  `\uXXXX`); plan metnindeki tirnaklar gecerli JSON'da kacirilir.

**Test (SF10 - 13 kontrol)**
- `EXPLAIN FORMAT JSON ...` calisir; cikti tek satir tek hucre; alan adi
  `QUERY PLAN`; onek `{"format":"vdb-explain-1","analyze":false`.
- ANALYZE kapali: `actual_rows:null`, `execution_ms:null`.
- Plan satirlari verbatim: duz `EXPLAIN`in ilk satiri JSON `plan` dizisinde
  aynen bulunur.
- `EXPLAIN ANALYZE FORMAT JSON SELECT COUNT(*) ...`: `analyze:true`,
  `actual_rows`/`execution_ms` null degil.
- `EXPLAIN FORMAT XML ...` kontrollu hata (reddedilir).
- Duz `EXPLAIN SELECT ...` hala metin (JSON degil) - regresyon korunur.

**Kanit (kirmizi→yesil)**

| Kosu | Sonuc | Log |
|---|---|---|
| Windows yesil | 45 PASS, 0 FAIL | `build/s9/sqlf/run_green.log` |
| Windows kirmizi (HEAD, FORMAT yok) | 32 PASS, 1 FAIL (`SF10 ... "FORMAT" bulundu`) | `build/s9/sqlf/run_red.log` |
| Linux yesil (fpc 3.2.2) | 45 PASS, 0 FAIL | `/tmp/vdb_sqlf_r63green_6H2ien/run.log` |
| Linux kirmizi | 32 PASS, 1 FAIL | `/tmp/vdb_sqlf_r63red_X1T7Yy/run.log` |
| Linux yesil 2 (restore sonrasi) | 45 PASS, 0 FAIL | `/tmp/vdb_sqlf_r63green2_QLiPBb/run.log` |
| Hedefli kapilar | 11/11 PASS | `build/s9/r62_gates.log` |
| Regresyon kapilari | 9/9 PASS (repl_v3 139, sql_features 45) | `build/s9/r62_reg.log` |

Kirmizi kopya HEAD `833cca9` kaynaklaridir (FormatJson alani/JSON dali yok);
kaynak `_fixed` ile geri yuklendi (`fc /b` temiz). Yedekler:
`build/s9/VDbAst.pas.r63_fixed.pas`, `VDbParser.pas.r63_fixed.pas`,
`VDbExecutor.pas.r63_fixed.pas`; kirmizi: `build/s9/*.r63_red.pas`.

**Kalan sinir**
- `plan` yalniz var olan metin plan satirlarinin verbatim dizisidir; gercek
  bir maliyet/dugum hiyerarsi modeli (agac) yoktur.
- Yalniz `FORMAT JSON` vardir; `XML`/`YAML` yok. Parantezli
  `EXPLAIN (FORMAT JSON)` desteklenmez.
- `actual_rows`/`execution_ms` yalniz `ANALYZE` acikken doludur; `Analyze`
  olmadan plan calistirilmaz (mevcut F-20 davranisi korunur).

**Guven:** yuksek (iki platformda kirmizi→yesil; 11+9 kapi yesil)

---

### 14.14 R-64 - SHOW WAL / SHOW PAGE / SHOW HOTSPOTS yoktu (P3) - EKLENDI

**Durum:** EKLENDI (kirmizi→yesil, iki platform)

**Dosya/satir**
- `VDbAst.pas` - `TAdminKind`: `admShowWal`, `admShowPage`, `admShowHotspots`
- `VDbParser.pas` - `ParseAdmin` SHOW blogu: `SHOW WAL`, `SHOW PAGE`,
  `SHOW HOTSPOTS`; ortak sozdizimi hata mesaji guncellendi
- `VDbExecutor.pas` - `ExecShowWal`, `ExecShowPage`, `ExecShowHotspots`
  (bildirim + govde + `ExecAdmin` dispatch)
- `tests/sql_features/sql_features.lpr` - `CaseShowDiagnostics` (SF11,
  14 kontrol); baseline 45 -> 60 PASS
- `kullanim.md` / `usage.md` - `SHOW WAL`/`SHOW PAGE`/`SHOW HOTSPOTS`

**Mekanizma ve etki (ekleme oncesi)**
Operator, ChangeLog (WAL) araligini, olu bayt/sayfa sayaclarini ve hangi
kaynaklarin aktif oldugunu yalniz dosya sisteminden ya da `SHOW STATS`
gibi genel bir listeden elle ayiklayabiliyordu. WAL'in kapsadigi seq
araligi, taban sayisi ve budama ayarlari icin dogrudan bir SQL yuzeyi
yoktu.

**Duzeltme**
Uc SALT OKUNUR teshis yuzeyi eklendi. Hicbiri dosya YOLU, segment dosya
adi ya da sayfa ICERIGI dondurmez; yalniz sayi/durum verir.

- `SHOW WAL` (`metric|value`): `supported`, `status` (bos ise `ok`),
  `min_seq`, `max_seq`, `base_count`, `min_ts_ms`, `max_ts_ms`,
  `prune_enabled`, `prune_keep_days`, `prune_keep_bases`,
  `last_prune_error`. Gunluk yoksa `supported=0` + durum; sahte sayi
  uretilmez (`LogRangeInfo` False ise `no_log=1`).
- `SHOW PAGE` (`metric|value`): `data_file_bytes`, `dead_bytes`,
  `dead_ratio_pct`, `auto_compact_enabled`, `auto_compact_count` ve
  onbellek acikken `cache_hits`, `cache_misses`, `cache_hit_ratio`,
  `pool_pages`, `pool_used`, `dirty_pages`, `flush_count`, `flush_pages`,
  `flush_last_ms`, `flush_total_ms`; `cache_supported` her zaman yazilir.
- `SHOW HOTSPOTS` (`metric|value|note`): `cache_miss_ratio`,
  `dirty_pages`, `pool_used`, `dead_ratio`, `wal_span_seqs`,
  `wal_base_count`. **Siralama/agirlik iddiasi yoktur, esik/alarm
  uretmez**; yorum operatorundur. Veri yoksa `n/a` yazilir.

**Test (SF11 - 14 kontrol)**
- `SHOW WAL`: alanlar `metric|value`; gunluk testte ACIKCA acilir
  (`Be.EnableChangeLog(False)`), `supported=True`, en az 6 satir,
  `status` dolu, `min_seq`/`max_seq` sayisal.
- `SHOW PAGE`: en az 5 satir, `data_file_bytes`/`dead_bytes` sayisal,
  `cache_supported` alani var.
- `SHOW HOTSPOTS`: alanlar `metric|value|note`, en az 3 satir, `note`
  sutunu bos degil.
- Sizinti taramasi: uc yuzeyin hicbir hucresinde `.odb` ya da `:\`
  (dosya yolu) yok.
- `SHOW FOO` kontrollu `ecSyntaxError` verir.

**Kanit (kirmizi→yesil)**

| Kosu | Sonuc | Log |
|---|---|---|
| Windows yesil | 60 PASS, 0 FAIL | `build/s9/sqlf/run_r64_green.log` |
| Windows kirmizi (HEAD, komutlar yok) | 45 PASS, 1 FAIL (`SF11 ... TABLES, DATABASES, ... bekleniyor`) | `build/s9/sqlf/run_r64_red.log` |
| Linux yesil (fpc 3.2.2) | 60 PASS, 0 FAIL | `/tmp/vdb_sqlf_r64green_CVoEdK/run.log` |
| Linux kirmizi | 45 PASS, 1 FAIL | `/tmp/vdb_sqlf_r64red_htQb5G/run.log` |
| Linux yesil 2 (restore sonrasi) | 60 PASS, 0 FAIL | `/tmp/vdb_sqlf_r64green2_DCOhGx/run.log` |
| Hedefli kapilar | 11/11 PASS | `build/s9/r62_gates.log` |
| Regresyon kapilari | 9/9 PASS (repl_v3 139, sql_features 60) | `build/s9/r62_reg.log` |

Kirmizi kopya HEAD `47d5838` kaynaklaridir (yeni komutlar yok); kaynak
`_fixed` ile geri yuklendi (`fc /b` temiz). Yedekler:
`build/s9/VDbAst.pas.r64_fixed.pas`, `VDbParser.pas.r64_fixed.pas`,
`VDbExecutor.pas.r64_fixed.pas`; kirmizi `build/s9/*.r64_red.pas`.

**Kalan sinir**
- Uc yuzey de SALT OKUNUR ozet verir; sayfa bazli icerik, segment dosya
  adlari ve yollar bilincli olarak gizlenir (guvenlik).
- `SHOW HOTSPOTS` bir siralama/onem derecesi uretmez; esik/alarm yoktur
  (R-61 karariyla ayni ilke).
- Onbellek sayaclari yalniz motor `Supported` derse yazilir; v2 tarzi
  arka uclarda `cache_supported=False` gorulur.
- `SHOW PAGE` "sayfa" adini tasir ama sayfa icerigi degil, sayfa/onbellek
  sayaclarini verir.

**Guven:** yuksek (iki platformda kirmizi→yesil; 11+9 kapi yesil)

---

### 14.15 R-65 - SHOW HEALTH / ADVISE yoktu (P3) - EKLENDI

**Durum:** EKLENDI (kirmizi→yesil, iki platform)

**Dosya/satir**
- `VDbAst.pas` - `TAdminKind` sonuna `admShowHealth`, `admAdvise`
- `VDbParser.pas` - `ParseAdmin` basinda `ADVISE` dali; SHOW blogunda
  `HEALTH` dali; ortak SHOW hata mesajina `HEALTH`; `ParseEx`te
  `ADVISE` yonlendirmesi
- `VDbExecutor.pas` - `ExecShowHealth`, `ExecAdvise` (+ bildirim ve dispatch)
- `tests/sql_features/sql_features.lpr` - `CaseShowHealth` (SF12, 11 kontrol)
- `kullanim.md` / `usage.md` - `SHOW HEALTH;` / `ADVISE;` ornekleri (TR/EN)

**Mekanizma ve etki (ekleme oncesi)**
Operator sagligi anlamak icin `SHOW WAL`, `SHOW PAGE`, `SHOW HOTSPOTS`,
ayri replikasyon komutlari ve sayaclari tek tek topluyordu; "birlesik
durum nedir, ne yapmaliyim" sorusuna tek yuzeyde cevap yoktu.

**Duzeltme**
`SHOW HEALTH` (`metric | value | note`): veri dosyasi/olu bayt, onbellek
sayaclari (destekleniyorsa), WAL seq araligi/taban sayisi/son budama
hatasi ve `VdbReplHealth`ten replikasyon durumu (state/role/running/gap/
yas). Tani alinamazsa `n/a` yazilir, sahte sayi uretilmez.

`ADVISE` (`topic | finding | suggestion`): yalniz OLGUSAL durumlardan
turetilen oneriler - olu bayt > 0, otomatik sikistirma kapali, son
budama hatasi, gunluk kapali, replikasyon backlog/stopped/no_transport/
no_slot/current, onbellek isabet orani. Olumsuz olgu yoksa tek satir
"belirgin olumsuz olgu yok". **Esik/alarm yoktur; arac hicbir islem
YAPMAZ** (R-61 karariyla ayni ilke). Dosya yolu/segment adi/sayfa
icerigi dondurulmez; saglik/hata mesajinda mutlak yol isareti gorulurse
not `ayrinti gizlendi (yol icerebilir)` olarak kirpilir.

**Test (SF12 - 11 kontrol)**
- `SHOW HEALTH`: 3 alan, >=8 satir, `repl_state` var, `data_file_bytes`
  sayisal, `wal_supported` var, hicbir hucrede `.odb`/`:\` yok.
- `ADVISE`: 3 alan, >=1 satir, tum alanlar dolu, ikinci kosu ayni satir
  sayisi (salt okunur/idempotent), dosya yolu yok.
- Kirmizi (HEAD) surumde `SHOW HEALTH` parser'da taninmadigi icin
  `FAIL SF12 beklenmeyen hata`.

**Kanit (kirmizi→yesil)**

| Kosu | Sonuc | Log |
|---|---|---|
| Windows yesil | 71 PASS, 0 FAIL | `build/s9/sqlf/run_r65_green.log` |
| Windows kirmizi (HEAD, komutlar yok) | 60 PASS, 1 FAIL (`SF12 ... bekleniyor`) | `build/s9/sqlf/run_r65_red.log` |
| Windows yesil 2 (restore sonrasi) | 71 PASS, 0 FAIL | `build/s9/sqlf/run_r65_green2.log` |
| Linux yesil (fpc 3.2.2) | 71 PASS, 0 FAIL | `/tmp/vdb_sqlf_r65green_Sm0VJP/run.log` |
| Linux kirmizi | 60 PASS, 1 FAIL | `/tmp/vdb_sqlf_r65red_0EEHov/run.log` |
| Linux yesil 2 (restore sonrasi) | 71 PASS, 0 FAIL | `/tmp/vdb_sqlf_r65green2_voaaUa/run.log` |
| Hedefli kapilar | 11/11 PASS | `build/s9/r62_gates.log` |
| Regresyon kapilari | 9/9 PASS (repl_v3 139, sql_features 71) | `build/s9/r62_reg.log` |

Kirmizi kopya HEAD `3abaffc` kaynaklaridir; kaynak `_fixed` ile geri
yuklendi (`fc /b` temiz). Yedekler: `build/s9/VDbAst.pas.r65_fixed.pas`,
`VDbParser.pas.r65_fixed.pas`, `VDbExecutor.pas.r65_fixed.pas`,
`sql_features.lpr.r65_fixed.lpr`; kirmizi: `build/s9/*.r65_red.pas`.

**Kalan sinir**
- Esik, alarm, otomatik mudahale YOKTUR: sayilar ve olgular verilir,
  yorum ve karar operatorundur. `ADVISE` hicbir seyi degistirmez.
- Oneri kumesi bilincli olarak kucuk ve olgusaldir; "en iyi ayar" gibi
  tavsiyeler uretmez.
- Replikasyon tanisi R-61 `VdbReplHealth`e baglidir: slot yoksa/okunamazsa
  `repl_state=n/a` gorulur, bu bir ariza iddiasi degildir.
- `SHOW PAGE` adi tarihseldir; sayfa icerigi degil sayac ozeti verir.

**Guven:** yuksek (iki platformda kirmizi→yesil; 11+9 kapi yesil)

---

### 14.16 R-06 - Kilit teshisi SQL'den okunamiyordu (P3) - EKLENDI

**Durum:** EKLENDI (kirmizi→yesil, iki platform)

**Dosya/satir**
- `VDbBackendApi.pas` - yeni opsiyonel arayuz `IVdbDiagHost` +
  `TVdbDiagLockInfo` (LockDepth, LockMaxDepth, MaintenanceLockMs)
- `VDbBackendV3.pas` - `TVdbBackendV3` arayuz listesine `IVdbDiagHost`;
  `DiagLockInfo` uygulamasi (`DebugLockDepth`/`DebugLockMaxDepth`/
  `FMaintenanceLockMs` uzerinden, yalniz okur)
- `VDbAst.pas` - `TAdminKind` sonuna `admShowLocks`
- `VDbParser.pas` - `ParseAdmin` SHOW blogunda `LOCKS` dali; ortak SHOW
  hata mesajina `LOCKS`
- `VDbExecutor.pas` - `ExecShowLocks` (bildirim + govde + dispatch)
- `tests/sql_features/sql_features.lpr` - `CaseShowLocks` (SF13, 8 kontrol)
- `kullanim.md` / `usage.md` - `SHOW LOCKS;` ornegi (TR/EN)

**Mekanizma ve etki (ekleme oncesi)**
Kilit durumu yalniz dahili test/teshis kancalarinda vardi
(`DebugLockDepth`, `DebugLockMaxDepth`, `FMaintenanceLockMs`); bunlar
somut `TVdbBackendV3` sinifindaydi, `IVdbBackend` arayuzunde DEGILDI.
Bu yuzden SQL katmani (yalniz `IVdbBackend` goren executor) kilit
derinligini ya da bakim kilidi zaman asimini soramazdi. `MetricsText`
de kilit metrigi YAYINLAMAZ (yalniz sayfa/WAL/checkpoint sayaclari).

**Duzeltme**
- `IVdbBackend` arayuzune metot EKLENMEDI. Yeni opsiyonel arayuz
  `IVdbDiagHost` tanimlandi; `TVdbBackendV3` onu uygular. Executor
  `Supports(FT.Backend, IVdbDiagHost, dh)` ile alir (R-61/R-62'de
  `IVdbReplHost` icin kullanilan desenin aynisi).
- `SHOW LOCKS` (`metric | value | note`, SALT OKUNUR; kilit ALMAZ,
  sayac degistirmez):
  - `supported` = `True`/`False`; desteklenmiyorsa kalanlar `n/a` ve
    not "bu motor kilit teshisini desteklemiyor" (uydurma tablo YOK).
  - `lock_depth` (motor kapisi derinligi: 0 = bos, >0 = su an tutuluyor;
    **herhangi bir oturum** olabilir cunku `TVdbGate.Depth` paylasilan
    `FDepth` alanini okur), `lock_max_depth` (surec omrunde gorulmus en
    yuksek ic ice derinlik), `maintenance_lock_ms` (**yapilandirilmis**
    bakim kilidi zaman asimi; olculen bekleme DEGIL).
  - `busy` = `True`/`False` (LockDepth > 0 turetmesi; "motor kapisi su an
    tutuluyor" diye aciklar, belirli bir oturuma atfetmez).
- **Esik/alarm yoktur**; sayilar verilir, yorum operatorundur. Dosya
  yolu, segment adi ve sayfa icerigi dondurulmez.
- Tani komutu kilit tutulurken BLOKLANMASIN diye degerler senkron
  alinmadan okunur (bilinçli odunlesim). Bu, dosyanin "paylasilan alanlar
  kritik bolum disinda okunmaz" kuralindan sapan tek noktadir; sonuc en
  iyi caba bir anlik goruntudur (bkz. Kalan sinir).

**Test (SF13 - 8 kontrol)**
- `SHOW LOCKS`: 3 alan (`metric|value|note`), >=5 satir,
  `supported=True`, `lock_depth`/`lock_max_depth`/`maintenance_lock_ms`
  sayisal, islem disi `lock_depth=0`, alanlar dolu, hicbir hucrede
  `.odb`/`:\` yok.
- `SHOW NOPE` hala kontrollu `ecSyntaxError` verir (mesaj `LOCKS` ile
  guncellendi, davranis bozulmadi).
- Kirmizi (HEAD) surumde `SHOW LOCKS` parser'da taninmadigi icin
  `FAIL SF13 beklenmeyen hata`.

**Kanit (kirmizi→yesil)**

| Kosu | Sonuc | Log |
|---|---|---|
| Windows yesil | 79 PASS, 0 FAIL | `build/s9/sqlf/run_r06_green.log` |
| Windows kirmizi (HEAD, komut yok) | 71 PASS, 1 FAIL (`SF13 ... bekleniyor`) | `build/s9/sqlf/run_r06_red.log` |
| Windows yesil 2 (restore sonrasi) | 79 PASS, 0 FAIL | `build/s9/sqlf/run_r06_green2.log` |
| Linux yesil (fpc 3.2.2) | 79 PASS, 0 FAIL | `/tmp/vdb_sqlf_r06green_nIz7J8/run.log` |
| Linux kirmizi | 71 PASS, 1 FAIL | `/tmp/vdb_sqlf_r06red_OPQNfy/run.log` |
| Linux yesil 2 (restore sonrasi) | 79 PASS, 0 FAIL | `/tmp/vdb_sqlf_r06green2_aOh3OP/run.log` |
| Windows yesil 3 (metin duzeltmesi sonrasi) | 79 PASS, 0 FAIL | `build/s9/sqlf/run_r06_green3.log` |
| Linux yesil 3 (metin duzeltmesi sonrasi) | 79 PASS, 0 FAIL | `/tmp/vdb_sqlf_r06green3_MCh7Tr/run.log` |
| Hedefli kapilar | 11/11 PASS | `build/s9/r62_gates.log` |
| Regresyon kapilari | 9/9 PASS (repl_v3 139, sql_features 79) | `build/s9/r62_reg.log` |

Kirmizi kopya HEAD `6ae5a0d` kaynaklaridir; kaynak `_fixed` ile geri
yuklendi (`fc /b` temiz). Yedekler: `build/s9/VDbAst.pas.r06_fixed.pas`,
`VDbParser.pas.r06_fixed.pas`, `VDbExecutor.pas.r06_fixed.pas`,
`VDbBackendApi.pas.r06_fixed.pas`, `VDbBackendV3.pas.r06_fixed.pas`,
`sql_features.lpr.r06_fixed.lpr`; kirmizi: `build/s9/*.r06_red.pas`.

**Kalan sinir**
- Raporlanan sey yalniz motor kapisi (`FEngCs`) derinligi ve bakim kilidi
  zaman asimidir; satir/sayfa duzeyinde kilit SAHIPLERI listesi YOKTUR
  (kilidi tutan is parcacigi/sorgu kimligi izlenmiyor).
- `lock_depth` PAYLASILAN `FDepth` alanindan okunur: degeri, o an kapinin
  sahibi olan HERHANGI bir oturuma ait olabilir (yalniz bu oturum degil).
  `busy` bu yuzden "bu oturum kilitli" degil "motor kapisi su an dolu"
  demektir; belirli bir oturuma atfedilemez.
- Okuma senkronsuzdur (bloklamayan tani icin bilincli). Aligned 32-bit
  okuma pratikte atomiktir ama bellek sirasi garantisi yoktur: deger en
  iyi caba bir anlik goruntudur; okuma ile cikti arasinda kapi birakilip
  alinabilir. `lock_max_depth` surec omru boyunca monoton artar, sifirlanmaz.
- `maintenance_lock_ms` bir YAPILANDIRMA degeridir (varsayilan 3000 ms);
  gerceklesen bekleme suresini olcmez.
- Farkli motorlar `IVdbDiagHost` uygulamazsa `supported=False` + `n/a`
  gorulur; bu bir ariza iddiasi degildir.
- Esik/alarm/otomatik mudahale yoktur (R-61/R-65 ilkesiyle ayni).

**Guven:** yuksek (iki platformda kirmizi→yesil; 11+9 kapi yesil)

---

### 14.17 R-66/R-67 - ANALYZE istatistiklerinde iki gercek hata (P3/P2) - DUZELTILDI

**Durum:** DUZELTILDI (kirmizi→yesil, iki platform). Derin kod incelemesinde
bulundu; R-06 tesliminin ardindan yapilan satir satir taramada cikti.

**Dosya/satir**
- `VDbExecutor.pas` - `ExecAnalyze` (ortalama satir uzunlugu dongusu)
- `VDbMonitor.pas` - `StatsPackField` / `StatsUnpackField` (yeni);
  `RecordTableStats`, `GetTableStats`, `AnalyzedTableCount`
- `tests/sql_features/sql_features.lpr` - `CaseAnalyzeStats` (SF14, 10 kontrol);
  baseline 79 -> 89 PASS

**R-66 (P3): avg_row_len yalniz ilk kolonu olcuyordu**
`ExecAnalyze`, `rows[i]` TUM kolon degerlerini icerdigi halde toplama
`Length(rows[i][0])` ile yalnizca 0. kolonu sayiyordu. Cok kolonlu
tabloda `avg_row_len` gercekten cok kucuk cikiyordu (SF14: 111 yerine 1).
Ayrica `Length(rows[i]) = 0` olan satirda `rows[i][0]` tasma riski vardi
(ayni dosyada 24904'te baska bir dongude bu kontrol VARDI, burada YOKTU).
**Etki:** yalniz `SHOW STATS TABLE` ciktisi (CBO bu alani kullanmiyor);
veri bozulmasi yok, yanlis metrik.

**R-67 (P2): istatistik paketinde ayrac kacisi yoktu**
`RecordTableStats` kolon istatistigini
`colname:distinct,null,min,max[,mcv]` ve kaydi `TBLSTATS:ad|rows|avg|idx|ts|cols`
bicimiyle `|` `;` `:` `,` ayraclariyla paketliyordu. Min/max HAM yazildigi
icin degeri bu karakterlerden birini icerdiginde paket bozuluyordu:
- `|` -> TBLSTATS satiri bolunur, kayit okunamaz;
- `,` -> distinct/null/min/max alan kaymasi;
- `;` -> sahte kolon satirlari;
- `:` -> kolon adi bozulur.
Sonuc: CBO secicilik tahmini ve `SHOW STATS TABLE` yanlislasir. MCV
tarafi zaten guvenliydi (`VdbStatsPackMCV` degerleri bayt-bayt hex yazar);
yalniz min/max (ve tablo/kolon adi) kacissizdi.

**Duzeltme**
- `StatsPackField` = `'x'` + bayt-bayt hex; `StatsUnpackField` cozer.
  Hex ciktisi `[0-9A-F]` oldugundan `x` oneki benzersizdir; bos deger de
  (`'x'`) alan olarak korunur (bos alan kaymasi da onlenir).
- Yeni kayit oneki **`TBLSTATS2:`**; tablo adi, kolon adi, min ve max
  paketli yazilir. Distinct/null sayisal, MCV zaten hex.
- **Geriye uyum:** `GetTableStats` ve `AnalyzedTableCount` hem
  `TBLSTATS2:` (coz) hem eski `TBLSTATS:` (ham oku) kayitlarini kabul
  eder; eski istatistik dosyalari CALISMAYA DEVAM EDER. Eski kayitlarin
  zaten bozulmus satirlari geri getirilemez (veri kaybi yok; yeniden
  `ANALYZE` ile duzelir).

**Test (SF14 - 10 kontrol)**
- `wide (a,b,c)` tek satir ('x', 10×y, 100×z): `ANALYZE` -> `SHOW STATS
  TABLE wide` -> `avg_row_len >= 50` (eski kod 1 verirdi).
- `inj (id, v)`, `v = 'a|b;c:d,e'`: `ANALYZE` -> `SHOW STATS TABLE inj`
  -> 8 alan, satir var, `v` kolonu var, `min`/`max` degeri AYNEN
  `'a|b;c:d,e'`, `distinct = 1`, `nulls = 0` (eski kodda min/max bos,
  distinct 0).

**Kanit (kirmizi→yesil)**

| Kosu | Sonuc | Log |
|---|---|---|
| Windows yesil | 89 PASS, 0 FAIL | `build/s9/sqlf/run_sf14_green.log` |
| Windows kirmizi (HEAD, iki bug) | 85 PASS, 4 FAIL (`avg=1`; min/max bos; distinct=0) | `build/s9/sqlf/run_sf14_red.log` |
| Windows yesil 2 (restore sonrasi) | 89 PASS, 0 FAIL | `build/s9/sqlf/run_sf14_green2.log` |
| Linux yesil (fpc 3.2.2) | 89 PASS, 0 FAIL | `/tmp/vdb_sqlf_sf14green_VQnBrh/run.log` |
| Linux kirmizi | 85 PASS, 4 FAIL | `/tmp/vdb_sqlf_sf14red_OLPgNq/run.log` |
| Linux yesil 2 (restore sonrasi) | 89 PASS, 0 FAIL | `/tmp/vdb_sqlf_sf14green2_SXUBGp/run.log` |
| Hedefli kapilar | 11/11 PASS | `build/s9/r62_gates.log` |
| Regresyon kapilari | 9/9 PASS (repl_v3 139, sql_features 89) | `build/s9/r62_reg.log` |

Kirmizi kopya HEAD `997cb63` kaynaklaridir; kaynak `_fixed` ile geri
yuklendi (`fc /b` temiz). Yedekler:
`build/s9/VDbExecutor.pas.sf14_fixed.pas`,
`VDbMonitor.pas.sf14_fixed.pas`, `sql_features.lpr.sf14_fixed.lpr`;
kirmizi: `build/s9/*.sf14_red.pas`.

**Kalan sinir**
- Eski `TBLSTATS:` kayitlarinda min/max HAM okunmaya devam eder; ayrac
  iceren eski degerler icin bozulma surer (yeniden `ANALYZE` gerekir).
- `avg_row_len` yalniz metrik amaclidir; CBO kullanmaz.
- `StatsHexEncode` bayt-bayt calisir (AnsiString/UTF-8 baytlari); bu,
  MCV'nin zaten kullandigi kodlamayla aynidir.

**Guven:** yuksek (iki platformda kirmizi→yesil; 4 tam olarak iki buga
karsilik geldi; 11+9 kapi yesil)

---

### 14.18 R-68 - Tani boolean bicimi tutarsizligi + EXPLAIN suresi 32-bit (P3) - DUZELTILDI

**Durum:** DUZELTILDI (boolean bicimi: iki platformda kirmizi→yesil;
execMs: derleme duzeyi tip duzeltmesi — calisma-zamani kirmizi uretilemez).

**Dosya/satir**
- `VDbExecutor.pas` - `ExecShowHealth`: `cache_supported` / `wal_supported`
  degerleri `'true'`/`'false'` yerine `BoolToStr(..., True)` (`True`/`False`)
- `VDbExecutor.pas` - `ExecExplain`: `execMs` artik `Int64`; sure dogrudan
  `VdbTickMs - t0` ile atanir (`Integer(...)` kirpmasi kaldirildi)
- `tests/sql_features/sql_features.lpr` - SF12'ye 1 kontrol eklendi
  (boolean bicimi `True/False`); baseline 89 -> 90 PASS

**Mekanizma ve etki (duzeltme oncesi)**
1. `SHOW HEALTH` `cache_supported`/`wal_supported` kucuk harf `true/false`
   donduruyordu; `SHOW WAL`, `SHOW LOCKS`, `SHOW STATS` ise `BoolToStr(...,
   True)` ile `True/False` donduruyordu. Kirilma degil, API tutarsizligi;
   istemciler ayni anlami farkli bicimde goruyordu.
2. `ExecExplain` ANALYZE suresini `i := Integer(VdbTickMs - t0)` ile 32-bit
   `Integer`e kirpiyordu. 2^31 ms (~24.8 gun) ustunde deger negatife
   donebilirdi. Pratikte ulasilmasi zor, ama tip yanlisti.

**Duzeltme**
- Boolean: `SHOW HEALTH` digerleriyle ayni `BoolToStr(..., True)` bicimini
  kullanir. Cikti artik tum tani yuzeylerinde `True`/`False`.
- Sure: `execMs: Int64` ve `execMs := VdbTickMs - t0` (kirpma yok);
  JSON `execution_ms` ve metin `Execution Time:` ayni 64-bit degeri yazar.

**Test**
- SF12'ye eklendi: `wal_supported` ve `cache_supported` degerleri tam
  olarak `'True'` veya `'False'` olmali. HEAD'de deger `true` oldugundan
  kontrol KIRMIZI; duzeltmede YESIL (SF12 11 -> 12 kontrol, toplam 90).
- execMs 32-bit tasmasi testte uretilemez (>24 gun gercek sure gerekir);
  bu nedenle R-68'in sure kismi DERLEME DUZEYI tip duzeltmesi olarak
  dogrulanir, calisma-zamani kirmizi YOKTUR. Durustce boyle belgelendi.

**Kanit (kirmizi→yesil)**

| Kosu | Sonuc | Log |
|---|---|---|
| Windows yesil | 90 PASS, 0 FAIL | `build/s9/sqlf/run_r68_green.log` |
| Windows kirmizi (HEAD, `true/true`) | 89 PASS, 1 FAIL (`SF12 ... true/true`) | `build/s9/sqlf/run_r68_red.log` |
| Windows yesil 2 (restore sonrasi) | 90 PASS, 0 FAIL | `build/s9/sqlf/run_r68_green2.log` |
| Linux yesil (fpc 3.2.2) | 90 PASS, 0 FAIL | `/tmp/vdb_sqlf_r68green_Y3ZYTY/run.log` |
| Linux kirmizi | 89 PASS, 1 FAIL (`true/true`) | `/tmp/vdb_sqlf_r68red_Aw2TIj/run.log` |
| Linux yesil 2 (restore sonrasi) | 90 PASS, 0 FAIL | `/tmp/vdb_sqlf_r68green2_Y9xNKG/run.log` |
| Hedefli kapilar | 11/11 PASS | `build/s9/r62_gates.log` |
| Regresyon kapilari | 9/9 PASS (repl_v3 139, sql_features 90) | `build/s9/r62_reg.log` |

Kirmizi kopya HEAD `6bbf862` kaynagidir; kaynak `_fixed` ile geri
yuklendi (`fc /b` temiz). Yedekler:
`build/s9/VDbExecutor.pas.r68_fixed.pas`,
`sql_features.lpr.r68_fixed.lpr`; kirmizi: `build/s9/VDbExecutor.pas.r68_red.pas`.

**Kalan sinir**
- execMs tip duzeltmesi icin calisma-zamani kirmizi kanit yoktur (yalniz
  derleyici tipi ve kod incelemesi); >24 gun suren tek sorgu gercekte
  olculmedi.
- Boolean bicim degisikligi cikti bicimini degistirir; eski kucuk-harf
  degerine gore ayristiran istemci varsa etkilenir (SF12 harf buyuklugu
  kontrol etmiyordu, bu yuzden mevcut testler bozulmadi).

**Guven:** yuksek (boolean: iki platformda kirmizi→yesil; execMs: tip
duzeltmesi, iki platformda derlenip 90/90 yesil)

---

### 14.19 R-69 - `SHOW STATS TABLE` min/max gorunumu (P3) - DEGISIKLIK YAPILMADI (karar)

**Durum:** INCELENDI, BILINCLI OLARAK DEGISTIRILMEDI (karar kaydi)

**Dosya/satir**
- `VDbExecutor.pas:24486-24497` - `StatsOf`: CBO aralik seciciligi
  `ColStats[q].MinVal` / `MaxVal` degerlerini `VDbParseFloat` ile okur.
- `VDbExecutor.pas:26376-26377` - `SHOW STATS TABLE` bu degerleri dogrudan
  gorunume yazar.

**Mekanizma**
`SHOW STATS TABLE` min/max alanlari gercek veri degerlerini gosterir. Bu
degerler ayni zamanda CBO'nun sayisal aralik tahmininde (indeksli kolon +
`BETWEEN`/karsilastirma) kullanilir. Kalici istatistikte min/max'i
maskelemek (veya degistirmek) CBO'nun secicilik tahminini bozar; yani
teshis gorunumu icin yapilan bir gizleme dogrudan plan kalitesini
dusurur. Yalniz gorunum katmaninda (`Res.Rows[..][6/7]`) maskeleme teknik
olarak mumkundur ve CBO'yu etkilemez.

**Karar**
Kullanici karari: **dokunulmadi** - min/max gercek deger olarak kalir.
Gerekce: (a) CBO aynen calisir; (b) operatorun teshis icin gordugu
min/max, plan tahmininde kullanilan degerle aynidir (tutarlilik);
(c) bu yuzey yalniz `SHOW STATS TABLE` ile acikca istenen bir ciktidir.
Bu nedenle bu madde icin kod degisikligi ve commit YOKTUR.

**Kalan sinir**
- `SHOW STATS TABLE` hassas veri degerlerini (min/max) gostermeye devam
  eder; yetkilendirme/RLS modeli olmadigi icin bu yuzeyi kimin
  cagirabildigi ayrica ele alinmalidir. Ileride maskeleme gerekirse
  YALNIZ gorunum katmani degistirilmeli, depolanan istatistik
  DEGISTIRILMEMELIDIR.

**Guven:** yuksek (CBO bagimliligi kodda dogrulandi; karar kayitli)

---

### 14.20 SK19-01 - Standby yazma izni global Boolean'di (KRITIK) - DUZELTILDI

**Durum:** DUZELTILDI (kirmizi→yesil, iki platform)

**Dosya/satir**
- `VDbBackendV3.pas` - `FReplApplying: Boolean` alani kaldirildi; yerine
  `FReplApplyGate: TVdbGate` (is parcacigi kapsamli izin). `InitBackend`
  olusturur, `Destroy` serbest birakir.
- `VDbBackendV3.pas` - `RequireWritable`: standby kontrolu artik
  `FReplApplyGate.HeldByCurrentThread`; `ReplSetApply` kapiyi yalniz
  cagiran parcacik icin acar/kapatir.
- `tests/repl_v3/repl_v3.lpr` - grup F'ye `TForeignThread` + f8..f11.

**Mekanizma ve etki (once)**
`FReplApplying` backend genelinde tek Boolean'di. Replikasyon uygulayici
parcacik `ReplSetApply(True)` yaptiginda AYNI backend'e bagli baska bir
kullanici oturumu (ayri thread) `RequireWritable` icindeki
`not FReplApplying` kontrolunu gecerek standby yazma yasagini asabiliyordu
-> bolunme (split-brain) riski.

**Duzeltme**
- `TVdbGate` zaten thread-kapsamli yigin (`VdbGateHeld`/`Depth` threadvar)
  ve `HeldByCurrentThread` yalniz BU parcacigin kaydina bakar.
- `ReplSetApply(True)` -> `Enter`; `ReplSetApply(False)` yalniz sahipse
  `Leave` (baska parcacigin cagrisi sahibin iznini KAPATAMAZ).
- Exception/abort yollarinda `VDbReplV3` zaten `finally` ile
  `ReplSetApply(False)` cagirir; kapanista kapi serbest birakilir.

**Test (f8..f11, 4 kontrol)**
- f8: apply acikken YABANCI thread `Put` -> 'standby' ile reddedilir.
- f9: apply parcacigi `Put` -> basarili.
- f10: yabanci thread `ReplSetApply(False)` -> sahibin izni surer.
- f11: izin birakilinca apply parcacigi da reddedilir.
- Kirmizi (HEAD) surumde f8 ve f10 FAIL (141 P / 2 F).

**Kanit (kirmizi→yesil)**

| Kosu | Sonuc | Log |
|---|---|---|
| Windows yesil | 143 PASS, 0 FAIL | `build/s9/sk19_01_green.log` |
| Windows kirmizi (HEAD kodu + yeni test) | 141 PASS, 2 FAIL (f8,f10) | `build/s9/sk19_01_red.log` |
| Windows yesil 2 (restore sonrasi) | 143 PASS, 0 FAIL | `build/s9/sk19_repl2/repl_v3.run.log` |
| Linux yesil (fpc 3.2.2) | 143 PASS, 0 FAIL | `/tmp/vdb_rpl03_sk19_01_green_oTYx2o/run.log` |
| Linux kirmizi | 141 PASS, 2 FAIL | `/tmp/vdb_rpl03_sk19_01_red_ANAF6w/run.log` |
| Linux yesil 2 (restore sonrasi) | 143 PASS, 0 FAIL | `/tmp/vdb_rpl03_sk19_01_green2_6UiIPw/run.log` |
| Hedefli kapilar | 11/11 PASS | `build/s9/r62_gates.log` |
| Regresyon kapilari | 9/9 PASS (repl_v3 143, sql_features 90) | `build/s9/r62_reg.log` |

Windows kosucusu `build/s9/sk19_repl_run.sh`; kaynak yedekleri
`build/s9/VDbBackendV3.pas.sk19_01_fixed.pas`,
`build/s9/repl_v3.lpr.sk19_01_fixed.lpr`; kirmizi
`build/s9/VDbBackendV3.pas.sk19_01_red.pas` (`fc /b` temiz).

**Kalan sinir**
- Bu, TEK bir backend ornegi icindeki izin kapsamini duzeltir. Ayri
  SURECLER arasinda bolunme (split-brain) korumasi SK19-11 kapsamindadir
  (disal fencing/lease yok; epoch tek basina yeterli degil).
- `FReplRole` hala backend genelidir; rol degisimi (PROMOTE/STOP) tum
  oturumlari etkiler - bu kasitlidir.

**Guven:** yuksek (iki platformda kirmizi→yesil; 11+9 kapi yesil)

---

### 14.21 SK19-02 - ChangeLog WAL'den ONCE kalici olabiliyordu (KRITIK) - DUZELTILDI

**Durum:** DUZELTILDI (kirmizi→yesil, iki platform)

**Dosya/satir**
- `VDbBackendV3.pas` - `CommitBatch`: `FEng.CommitNoSync(syncLsn)` (WAL'e
  YAZAR, fsync ETMEZ) -> `MergeTagDeltas`/`FDirty:=False` -> `LogFinish`
  (`FLog.EndGroup`) -> sonunda `FEng.AwaitDurable(syncLsn)`. Duzeltme:
  `FDurableChangeLog and (syncLsn <> 0)` iken WAL fsync'i `LogFinish`ten
  ONCE yapilir.
- `VDbBackendV3.pas` - test kancasi `FDebugFaultAtWalFsync: Boolean` +
  `DebugSetFaultAtWalFsync` (bildirim + govde); enjeksiyon hem yeni blokta
  hem dis `AwaitDurable` try blogunda.
- `tests/repl_v3/repl_v3.lpr` - yeni grup K (`RunK`, k1..k6) + main cagrisi.

**Mekanizma ve etki (once)**
Durabil degisim gunlugu modunda `TVdbChangeLog.EndGroup` icinde
`FSyncGroups` -> `VDbFlushStream(FSeg)` ChangeLog fsync'i yapar. Bu,
`CommitBatch` sonundaki WAL `AwaitDurable` fsync'inden ONCE oluyordu.
Sonuc: WAL'de durabil OLMAYAN bir commit, degisim gunlugunde kalici
gorunebiliyordu. Replikasyon/PITR bu grubu yayarsa "hayalet commit"
olusur (dayanikli olmayan veri kopyaya/taban imajina gecer).

**Duzeltme**
Durabil gunluk modunda WAL fsync'i (`AwaitDurable`) ChangeLog yazimindan
ONCE yapilir; basarida `syncLsn := 0` ile sonda TEKRAR beklenmez. Boylece
degisim gunlugu, WAL durabil olmadan kalici olamaz. Ters yondeki kayip
(WAL durabil, gunluk eksik) veri kaybi degildir; `FLogProblem` ile
gorunur. Maliyet: bu modda fsync kapi altinda beklenir (grup commit
kazanci azalir); durabil gunluk opt-in oldugu icin varsayilan yol
etkilenmez.

**Test (grup K, 6 kontrol)**
- k1 gunluk okunuyor, k2 enjekte WAL fsync hatasi commit'i basarisiz
  kilar (hata yutulmaz; iki hata birlestirilerek yukari tasinir).
- k3 KRITIK: hatadan hemen sonra gunlukte HAYALET VERI grubu yok.
- k4 yeniden acilista gunluk tutarli (>= onceki seq; acilis/kapanis TABAN
  kaydi ekleyebilir, bu veri grubu degildir).
- k5 yeni commit seq'i ilerler, k6 yeni commit gorunur.
- Kirmizi (SK19-02 blogu yok) surumde yalniz k3 FAIL.

**Kanit (kirmizi→yesil)**

| Kosu | Sonuc | Log |
|---|---|---|
| Windows yesil | 149 PASS, 0 FAIL | `build/s9/sk19_02_green.log` |
| Windows kirmizi (blok yok + yeni test) | 148 PASS, 1 FAIL (k3) | `build/s9/sk19_02_red.log` |
| Windows yesil 2 (restore sonrasi) | 149 PASS, 0 FAIL | `build/s9/sk19_02_green2.log` |
| Linux yesil (fpc 3.2.2) | 149 PASS, 0 FAIL | `/tmp/vdb_rpl03_sk19_02_green_wzU00C/run.log` |
| Linux kirmizi | 148 PASS, 1 FAIL (k3) | `/tmp/vdb_rpl03_sk19_02_red_v6tFWh/run.log` |
| Linux yesil 2 (restore sonrasi) | 149 PASS, 0 FAIL | `/tmp/vdb_rpl03_sk19_02_green2_TXfdJl/run.log` |
| Hedefli kapilar | 11/11 PASS | `build/s9/r62_gates.log` |
| Regresyon kapilari | 9/9 PASS (repl_v3 149, sql_features 90) | `build/s9/r62_reg.log` |

Kirmizi mesaj: `FAIL k3_gunlukte_hayalet_grup_yok - once=3 sonra=4`.
Yedekler `build/s9/VDbBackendV3.pas.sk19_02_fixed.pas`,
`build/s9/repl_v3.lpr.sk19_02_fixed.lpr`; kirmizi
`build/s9/VDbBackendV3.pas.sk19_02_red.pas`.

**Kalan sinir**
- Bu duzeltme yalniz SIRA iliskisini garanti eder. Yerel WAL kurtarma
  davranisi (fsync edilmemis commit'in yeniden acilista gorunmesi) AYRI
  konudur ve bu gorevin kapsami disindadir.
- fsync'in kapi altinda beklenmesi grup commit kazancini bu opt-in modda
  azaltir; varsayilan (durabil gunluk kapali) yol etkilenmez.

**Guven:** yuksek (iki platformda kirmizi→yesil; 11+9 kapi yesil)

#### 14.21.1 Cokme matrisi - gercek surec olumu (SK19-02 tamamlama)

Denetim raporu SK19-02 icin ALTI cokme noktasini, her birinde birincil /
ChangeLog / tasima sirasi / ikincil verisinin KARSILASTIRILMASINI istiyordu.
Grup K (`repl_v3`) yalnizca WAL fsync hatasini enjekte ediyordu; ChangeLog
ile WAL arasindaki PENCERE (grup yazildi, ACK verilmedi) hic denenmemisti.
Bu alt bolum o boslugu kapatir.

**Yeni test:** `tests/sk19_02_matrix/sk19_02_matrix.lpr` - her satir AYRI bir
veritabani ciftinde (birincil + ikincil, taban 20 satir tasinmis) calisir ve
gerekli satirlarda COCUK SURECI GERCEKTEN OLDURUR (`TerminateProcess` /
`SIGKILL`; `Close`/`Destroy` CALISMAZ). Cocuk modu:
`sk19_02_matrix child <db> <stage>`.

**Yeni (yalniz test) altyapi**
- `VDbPageEngine.pas`: `VDB_CRASH_STAGE_COMMIT_AFTER_LOG = 12` (WAL durabil,
  gunluk grubu yazildi/fsync edildi, istemciye ACK YOK) + public
  `DebugFireCrashPoint(AStage)` (backend gibi baska unitler de nokta acabilir;
  uretimde `CrashAtStage = 0`).
- `VDbBackendV3.pas`: `LogFinish` icinde `EndGroup` BASARILI olduktan sonra
  stage 12 tetigi; siralama kaniti icin global `VdbDebugLogAtFinishLsn` /
  `VdbDebugLogAtFinishDurable` (grup yazildigi ANDAKI motor LSN'i ve o an
  durabil olan en buyuk LSN).

**Matris (R1-R7) ve beklenen/olculen**

| # | Cokme noktasi | Beklenen | Olculen (yesil) |
|---|---|---|---|
| R1 | stage 6: WAL kaydi yazildi, fsync YOK, gunluk yazilmadi | commit "durabil" sayilmaz; gunlukte yeni grup yok; fsync'siz commit sayfa onbelleginde kaldiysa (COUNT=30) yeniden acilis bunu TESPIT eder (nesil kopmasi) ve tasima reddedilir; ikincil tabanda (20) kalir | COUNT=20 veya 30 tutarli, gunluk seq tabanda, tasima 0 veya 'nesil kopmasi' reddi, ikincil=20 |
| R2 | stage 12: WAL DURABIL + gunluk grubu yazildi/fsync, ACK YOK | commit KORUNUR (COUNT=30), grup yazildi, yeniden acilista YENI nesil kopmasi YOK, grup tasinir, ikincil 30 ve satir kumeleri BIREBIR ayni | hepsi gecti |
| R3 | stage 7: WAL DURABIL, gunluk YAZILMADI | sayim/VERIFY temiz (COUNT=30), gunluk geride (seq=taban), yeniden acilis BOSLUGU TESPIT eder (Flags=1 BASE), tasima yapilmaz, ikincil 20 | hepsi gecti |
| R4 | gunluk yazma hatasi (`DebugSetFaultAtLogFinish`, cokme yok) | commit basarili (WAL durabil) ama saglik 'saglikli/current' DEMEZ; `State=vhsDegraded`, `NeedsReseed`; PUMP REDDEDILIR | hepsi gecti |
| R5 | yarim grup: son segment 8 bayt kesilir | okuyucu yalniz TAM gruplari tasir; ikincil yarim grubu UYGULAMAZ | shipped=1, ikincil=30 (40 DEGIL), birincil=40 |
| R6 | ACK oncesi olumden sonra AYNI toplu yazim tekrarlanir | satir COGALMAZ (idempotent), VERIFY temiz, ikincil 30, kumeler esit | hepsi gecti |
| R7 | SIRALAMA KANITI: gunluk grubu yazildigi ANDA | WAL o an DURABIL olmali (`oAnDurabil >= grupLSN`) | `grupLSN=3 oAnDurabil=3` |

**Kirmizi kanit (varyant: yalniz SK19-02 blogu devre disi)**
`build/s9/sk19_02_red_VDbBackendV3.pas` = duzeltilmis dosyanin AYNISI, tek
fark satir 4864 `if False and FDurableChangeLog and (syncLsn <> 0) then`
(pre-`LogFinish` fsync blogu kapali, `AwaitDurable` yine sona kalir). Iki
platformda AYNI 4 satir duser:

- `r7_gunluk_wal_durabil_sonra - grupLSN=3 oAnDurabil=0` (ASIL ayirt edici:
  eski sirada gunluk, WAL fsync'inden once yaziliyor)
- `r3_gunluk_geride - gunlukSeq=3 taban=2` (eski sirada stage 7'ye gelindiginde
  gunluk coktan yazilmis)
- `r3_bosluk_tespit_edildi - nesil kopmasi isareti=0`
- `r3_tasima_yok - shipped=1`

**Kanit (kirmizi→yesil, iki platform)**

| Kosu | Sonuc | Log |
|---|---|---|
| Windows kirmizi | 49 PASS, 4 FAIL, RC=1 | `build/s9/sk19_02_red/sk19_02_matrix.run.log` |
| Windows yesil | 53 PASS, 0 FAIL, RC=0 | `build/s9/sk19_02_green/sk19_02_matrix.run.log` |
| Windows yesil 2 (restore sonrasi) | 53 PASS, 0 FAIL, RC=0 | `build/s9/sk19_02_green2/sk19_02_matrix.run.log` |
| Linux kirmizi (fpc 3.2.2) | 49 PASS, 4 FAIL, RC=1 | `build/s9/sk19_02_linux_red.txt` |
| Linux yesil | 53 PASS, 0 FAIL, RC=0 | `build/s9/sk19_02_linux_green.txt` |
| Linux yesil 2 (restore sonrasi) | 53 PASS, 0 FAIL, RC=0 | `build/s9/sk19_02_linux_green2.txt` |
| Hedefli kapilar | 11/11 PASS | `build/s9/r62_gates_run.sh` |
| Regresyon kapilari | 9/9 PASS (repl_v3 268, sql_features 90) | `build/s9/r62_reg_run.sh` |

Geri yukleme `fc /b` ile dogrulandi ('no differences encountered'); yedekler
`build/s9/sk19_02_fixed_VDbBackendV3.pas`, `sk19_02_fixed_VDbPageEngine.pas`,
`sk19_02_fixed_matrix.lpr`. Kosucular: `build/s9/sk19_02_run.sh` (Windows,
fpc 3.2.4) ve `build/s9/linux_sk19_02.sh` (WSL, fpc 3.2.2).

**Kalan sinir**
- Surec olumu page cache'i KAYBETMEZ; bu matris "fsync edilmemis commit
  yeniden acilista kaybolur" senaryosunu URETEMEZ. Bu yuzden R1'de COUNT=30
  (commit gorunur) SERBEST birakilmistir; yasak olan TUTARSIZLIKTIR ve olculen
  sey sudur: gunluk durabil LSN'i asamaz, tasima ya durur ya nesil kopmasi
  yazar. Gercek guc kesintisi (fsync'in OS tamponunu bosaltmamasi) bu testin
  kapsami disindadir.
- R7 siralamayi surec ICINDE olcer (kanca degerleri); fsync'in OS/disk
  duzeyinde gercekten tamamlandigini ayrica kanitlamaz.
- Tek makine, tek dosya sistemi. Ag bolunmesi / quorum / harici fencing
  SK19-11 sinirinda kalir.
- Test `tests/run_gates.sh`e EKLENMEDI (kapi sayilari degismesin); bu yuzden
  normal kosuda otomatik calismaz.

**Guven:** yuksek (ayirt edici satir kirmizida iki platformda da dusuyor,
yesilde geciyor; 11+9 kapi yesil)

---

### 14.22 SK19-04 - `.vrgp` MAC taban adini kapsamiyordu (KRITIK) - DUZELTILDI

**Durum:** DUZELTILDI (kirmizi→yesil, iki platform)

**Dosya/satir**
- `VDbReplV3.pas` - `VDBREPL_VER_ID_V3 = 3` + `VDBREPL_VER_ID = 4`
  (v4 = taban adi MAC kapsaminda).
- `VDbReplV3.pas` - `ReplMacEqual` (sabit zamanli, 32 bayt XOR birikimi).
- `VDbReplV3.pas` - `WriteGroupFile` (~1170): `macIn` artik
  `VDBREPL_HDR_ID + 16 + dl + nb`; `ABaseName` baytlari da MAC girdisine
  kopyalanir. Dosya yazim SIRASI degismedi (hdr, nonce, enc, mac, ad).
- `VDbReplV3.pas` - `ReadGroupFile` (~1190-1425): v3 -> 'eski surum
  (taban adi MAC kapsami disinda); slot yeniden kurulmali'; sifreli dalda
  ad baytlari MAC dogrulamasindan ONCE ve `macIn` kurulmadan once okunur;
  `ReplMacEqual` ile karsilastirma; `S.Position <> S.Size` -> 'tasima
  dosyasi fazla bayt iceriyor'; `SafeBaseName` yalniz MAC'ten sonra.
- `tests/repl_v3/repl_v3.lpr` - yeni grup L (`RunL`, l0..l7).

**Mekanizma ve etki (once)**
MAC girdisi `hdr + nonce + ciphertext` idi; basliktaki `NameLen` (offset 44)
MAC kapsamindaydi ama taban adinin BAYTLARI degildi ve dosyaya MAC'ten SONRA
yaziliyordu. Ayni uzunlukta baska bir ad yazmak MAC'i bozmuyordu -> saldirgan
(veya disk bozulmasi) `.vrgp` BASE grubunu baska bir taban imajina
yonlendirebiliyordu; standby yanlis imaji restore ederdi.

**Duzeltme**
- Ad baytlari MAC/AAD girdisine katildi (v4).
- Surum yukseltildi; v3 dosyalari acikca REDDEDILIR (otomatik migration YOK;
  slot yeniden kurulmalidir).
- MAC karsilastirmasi sabit zamanli (`ReplMacEqual`).
- Fazla bayt ve ad kesigi reddedilir; `SafeBaseName` dogrulamasi yalniz MAC
  gectikten sonra calisir.

**Test (grup L, 8 kontrol)**
- l0 primary baslar; l1 BASE grubu taban adi tasir (`nb > 0`).
- l2 dogru tasima ile standby tabani kurar (kontrol).
- l3 ASIL KANIT: ayni uzunlukta sahte ad + `bases/<sahte>` imaji ->
  'kimlik dogrulama basarisiz' (eski kodda KABUL ediliyordu -> FAIL).
- l4 ad 1 bayt kesik -> red; l5 sona 1 bayt -> red (boyut tutmuyor).
- l6 ver=3 baslik -> 'eski surum' reddi (eski kodda KABUL -> FAIL).
- l7 onarim sonrasi dosya yine gecerli.

**Kanit (kirmizi→yesil)**

| Kosu | Sonuc | Log |
|---|---|---|
| Windows yesil | 157 PASS, 0 FAIL | `build/s9/sk19_04_green.log` |
| Windows kirmizi (HEAD kodu + yeni test) | 155 PASS, 2 FAIL (l3,l6) | `build/s9/sk19_04_red.log` |
| Windows yesil 2 (restore sonrasi) | 157 PASS, 0 FAIL | `build/s9/sk19_04_green2/repl_v3.run.log` |
| Linux yesil (fpc 3.2.2) | 157 PASS, 0 FAIL | `/tmp/vdb_rpl03_sk19_04_green_F4HkRF/run.log` |
| Linux kirmizi | 155 PASS, 2 FAIL (l3,l6) | `/tmp/vdb_rpl03_sk19_04_red_7a3KzZ/run.log` |
| Linux yesil 2 (restore sonrasi) | 157 PASS, 0 FAIL | `/tmp/vdb_rpl03_sk19_04_green2_qPxaFG/run.log` |
| Hedefli kapilar | 11/11 PASS | `build/s9/r62_gates.log` |
| Regresyon kapilari | 9/9 PASS (repl_v3 157, sql_features 90) | `build/s9/r62_reg.log` |

Yedekler `build/s9/VDbReplV3.pas.sk19_04_fixed.pas`,
`build/s9/repl_v3.lpr.sk19_04_fixed.lpr`; kirmizi
`build/s9/VDbReplV3.pas.sk19_04_red.pas` (HEAD + yalniz `VDBREPL_VER_ID_V3`
sabiti; `fc /b` fixed kopyalariyla temiz).

**Kalan sinir**
- Sifresiz (anahtarsiz) tasima modunda MAC/anahtar yoktur; ad butunlugu
  kriptografik olarak korunamaz. Orada yalniz boyut/fazla-bayt denetimi ve
  `SafeBaseName` kurallari gecerlidir.
- v3 dosyalari icin otomatik donusum yoktur: slot tasima dizini yeniden
  kurulmalidir (bilincli fail-closed karar).

**Guven:** yuksek (iki platformda kirmizi→yesil; 11+9 kapi yesil)

---

### 14.23 SK19-03 - Sifreli gunluk nonce CSPRNG degildi (KRITIK) - DUZELTILDI

**Durum:** DUZELTILDI (kirmizi→yesil, iki platform)

**Dosya/satir**
- `VDbChangeLog.pas` - `uses` icine `VDbCryptoTypes, VDbCryptoRandom` eklendi.
- `VDbChangeLog.pas` - `LogNonce` (~538): sayac `High(QWord)` ise
  `EVdbChangeLog` firlatilir ('nonce sayaci tukendi (sifreli yazim
  durduruldu)'). Sarmayi sessizce kabul etmek ayni salt altinda nonce'u
  TEKRARLARDI.
- `VDbChangeLog.pas` - `TVdbChangeLog.Open` (~874-905): `Randomize` /
  `Random(MaxInt)` / `VdbLogNowMs` xor `GetTickCount64` kaldirildi ->
  `VDbCryptoOsRandomBytes(saltBytes, 8)` + `ReadU64`. Kaynak hatasi /
  eksik bayt -> `FError := 'nonce salt uretilemedi (CSPRNG): ...'` + `Exit`
  (gunluk acilmaz; duz metin fallback YOK).
- `VDbChangeLog.pas` - test kancalari (`VdbLogDebugFailNonceRandom`,
  `VdbLogDebugNonceCounter`); uretimde False/0.
- `VDbCryptoRandom.pas` - `uses` duzeltmesi (`{$IFDEF MSWINDOWS}, Windows{$ENDIF}`):
  bu birim ilk kez derlendiginde `BOOL`/`GetLastError` bulunamiyordu (mevcut
  gizli derleme hatasi, SK19-03 ile ortaya cikti).
- `tests/repl_v3/repl_v3.lpr` - yeni grup M (`RunM`, m1..m9).

**Mekanizma ve etki (once)**
Nonce = salt(8) + sayac(8). Salt `Random(MaxInt)` + saat/tick karisimiydi;
`Randomize` LCG'yi `Now`/`GetTickCount64` ile tohumlar. Kriptografik
rastgelelik yoktu. Ayni saat tikinde/ayni tohumla acilan iki surec AYNI
salt'i ve (sayac 0'dan basladigi icin) AYNI nonce'lari uretebiliyordu -> ayni
anahtar + ayni nonce = AES-CTR anahtar akisi yeniden kullanimi. Bu, sifreli
degisim gunlugunun gizliligini tamamen kirar (bilinen acik metin XOR'u
kolayca geri verir).

**Duzeltme**
- Salt artik OS CSPRNG'sinden: Windows CryptoAPI (`CryptGenRandom`) /
  Unix `/dev/urandom` (`VDbCryptoRandom.VDbCryptoOsRandomBytes`; provider
  secildiyse onun CSPRNG'si). Zaman tabanli LCG fallback YOK.
- Kaynak hatasi FAIL-CLOSED: gunluk acilmaz (`FError`), sifreli yazim
  durur; duz metin fallback YAPILMAZ.
- Sayac `High(QWord)` ise yazim reddedilir (nonce tekrari imkansiz).
- On-disk bicim DEGISMEDI (nonce yine 16 bayt: salt 8 + sayac 8), bu yuzden
  surum yukseltmesi/migration gerekmedi; eski dosyalar ayni bicimde okunur.

**Test (grup M, 9 kontrol)**
- m1 (kontrol) sifreli gunluk normal yazilir.
- m2 ASIL KANIT: sayac tukendiginde (`High(QWord)`) sifreli yazim
  'nonce sayaci' hatasiyla REDDEDILIR (eski kodda sarma sessizce gecerdi).
- m3 tasma denemesinden sonra gunluk degismez (hayalet kayit yok).
- m4 tasma sonrasi normal yazim devam eder (yeniden acilis).
- m5 gunluk dizininde canary (duz metin sizinti) yok.
- m6 ASIL KANIT: CSPRNG hatasi FAIL-CLOSED (gunluk acilmaz, hata yukari).
- m7 CSPRNG hatasinda duz metin gunluk YAZILMAMIS.
- m8/m9 kaynak geri gelince yeniden acilir ve sifreli yazar; canary yok.

**Kanit (kirmizi→yesil)**

| Kosu | Sonuc | Log |
|---|---|---|
| Windows yesil | 166 PASS, 0 FAIL | `build/s9/sk19_03_green.log` |
| Windows kirmizi (HEAD kodu + yeni test) | 163 PASS, 3 FAIL (m2,m3,m6) | `build/s9/sk19_03_red.log` |
| Windows yesil 2 (restore sonrasi) | 166 PASS, 0 FAIL | `build/s9/sk19_03_green2/repl_v3.run.log` |
| Linux yesil (fpc 3.2.2) | 166 PASS, 0 FAIL | `/tmp/vdb_rpl03_sk19_03_green_5zuxmz/run.log` |
| Linux kirmizi | 163 PASS, 3 FAIL (m2,m3,m6) | `/tmp/vdb_rpl03_sk19_03_red4_yEdDnV/run.log` (`build/s9/sk19_03_linux_red.txt`) |
| Linux yesil 2 (restore sonrasi) | 166 PASS, 0 FAIL | `/tmp/vdb_rpl03_sk19_03_green2_tidlhH/run.log` (`build/s9/sk19_03_linux_green2.txt`) |
| Hedefli kapilar | 11/11 PASS | `build/s9/r62_gates.log` |
| Regresyon kapilari | 9/9 PASS (repl_v3 166, sql_features 90) | `build/s9/r62_reg.log` |

Kirmizi mesajlar: `FAIL m2_sayac_tasmasi_reddedildi`,
`FAIL m3_tasma_sonrasi_gunluk_degismedi - once=2 sonra=3`,
`FAIL m6_csprng_hatasi_fail_closed`. Yesil m2:
`EVdbChangeLog: degisim gunlugu: nonce sayaci tukendi (sifreli yazim
durduruldu)`; m6: `EVdbBackendV3: degisim gunlugu acilamadi: nonce salt
uretilemedi (CSPRNG): test enjeksiyonu`.
Yedekler `build/s9/VDbChangeLog.pas.sk19_03_fixed.pas`,
`build/s9/VDbCryptoRandom.pas.sk19_03_fixed.pas`,
`build/s9/repl_v3.lpr.sk19_03_fixed.lpr`; kirmizi
`build/s9/VDbChangeLog.pas.sk19_03_red.pas` (HEAD + yalniz test kancasi
bildirimleri; `fc /b` uc dosyada temiz).

**Kalan sinir**
- Bu duzeltme yerel gunluk nonce uretimini duzeltir. Salt artik CSPRNG'den
  gelir; ayni salt'in iki AYRI MAKINE/surecte tekrar etme olasiligi CSPRNG ciktisina baglidir (8 bayt salt, dogum gunu siniri
  ~2^32 nonce/salt cifti; pratikte yeterli). Cok yuksek hacimde salt
  rotasyonu ileride degerlendirilebilir.
- Sayac tukenmesi (2^64 kayit/salt) pratikte ulasilamaz; yine de fail-closed
  reddedilir.

**Guven:** yuksek (iki platformda kirmizi→yesil; 11+9 kapi yesil)

---

### 14.24 SK19-05 - Tasima (.vrgp) nonce'u CSPRNG degildi, tekrar korumasi yoktu (KRITIK) - DUZELTILDI

**Durum:** DUZELTILDI (kirmizi→yesil, iki platform)

**Dosya/satir**
- `VDbReplV3.pas` - `uses` icine `VDbCryptoTypes, VDbCryptoRandom` eklendi.
- `VDbReplV3.pas` - test kancalari `VdbReplDebugFixedNonce: TBytes`,
  `VdbReplDebugFailNonceRandom: Boolean` (interface; uretimde bos/False).
- `VDbReplV3.pas` - `VDBREPL_NONCE_TRIES = 8`, `VDBREPL_NONCE_RECENT = 1024`;
  `GReplNonceRing` / `GReplNoncePos` / `GReplNonceCount`.
- `VDbReplV3.pas` - `ReplNonceHash` (FNV-1a 64) ve
  `ReplFreshGroupNonce(out ANonce; out AErr)`.
- `VDbReplV3.pas` - `WriteGroupFile` imzasina `out AErr`; BASE / checkpoint /
  DATA olmak uzere 3 cagri yeri hata metnini yukari tasir.
- `tests/repl_v3/repl_v3.lpr` - yeni grup N (`RunN`, n1..n11 + n8b).

**Mekanizma ve etki (once)**
Sifreli tasima nonce'u `VdbLogNowMs xor (PID shl 32) xor sayac` + alt 8 bayt
`GetTickCount64` karisimiydi. Kriptografik rastgelelik yoktu ve uretilen
nonce'larin daha once kullanilip kullanilmadigi HIC kontrol edilmiyordu.
Ayni anahtar + ayni nonce = AES-CTR anahtar akisi yeniden kullanimi; iki grup
XOR'lanarak duz metin geri alinabilir (gizlilik tamamen kirilir). Zaman/tick
tekrar eden degerler uretebildigi icin bu yalniz teorik degildi.

**Duzeltme**
- Nonce artik OS CSPRNG'sinden (`VDbCryptoOsRandomBytes`, 16 bayt; Windows
  CryptoAPI / `/dev/urandom`). Kaynak hatasi FAIL-CLOSED: grup YAZILMAZ,
  `AErr := 'tasima nonce uretilemedi (CSPRNG): ...'` ile cagirana doner.
- Surec ici 1024 kayitlik halka (ring) ile son nonce'larin FNV-1a 64 hash'i
  tutulur; cakisma varsa en fazla `VDBREPL_NONCE_TRIES` kez yeniden uretilir,
  hala cakisiyorsa `'tasima nonce tekrari reddedildi (CSPRNG tekrar uretti)'`
  ile reddedilir. Sessiz kabul YOK.
- On-disk bicim DEGISMEDI (nonce yine 16 bayt) -> surum yukseltmesi gerekmedi;
  eski dosyalar ayni bicimde okunur.

**Test (grup N, 13 kontrol)**
- n1/n2 sifreli primary baslar ve pump calisir.
- n3 (iki kez) ayri veri gruplari tasinir.
- n4 nonce sayisi >= 3; n5 ilk nonce tamamen sifir degil.
- n6 hicbir nonce tekrar etmiyor (ciftli karsilastirma).
- n7 ASIL KANIT: CSPRNG hatasi FAIL-CLOSED (pump basarisiz, 'CSPRNG' mesaji).
- n8 hata sirasinda nonce/grup sayisi artmaz; n8b kanca temizlenince bekleyen
  grup normal nonce ile tasinir.
- n9 sabit nonce ile ilk yazim basarili.
- n10 ASIL KANIT: ayni nonce ikinci kez -> 'nonce tekrari' ile REDDEDILIR.
- n11 kanca temizlenince normal yazim devam eder.

**Kanit (kirmizi→yesil)**

| Kosu | Sonuc | Log |
|---|---|---|
| Windows yesil | 179 PASS, 0 FAIL | `build/s9/sk19_05_green.log` |
| Windows kirmizi (HEAD kodu + yeni test) | 176 PASS, 3 FAIL (n7,n8,n10) | `build/s9/sk19_05_red.log` |
| Windows yesil 2 (restore sonrasi) | 179 PASS, 0 FAIL | `build/s9/sk19_05_green2/repl_v3.run.log` |
| Linux yesil (fpc 3.2.2) | 179 PASS, 0 FAIL | `/tmp/vdb_rpl03_sk19_05_green_T89Ic7/run.log` (`build/s9/sk19_05_linux_green.txt`) |
| Linux kirmizi | 176 PASS, 3 FAIL (n7,n8,n10) | `/tmp/vdb_rpl03_sk19_05_red_uZNvda/run.log` (`build/s9/sk19_05_linux_red.txt`) |
| Linux yesil 2 (restore sonrasi) | 179 PASS, 0 FAIL | `/tmp/vdb_rpl03_sk19_05_green2_oGkpnR/run.log` (`build/s9/sk19_05_linux_green2.txt`) |
| Hedefli kapilar | 11/11 PASS | `build/s9/r62_gates.log` |
| Regresyon kapilari | 9/9 PASS (repl_v3 179, sql_features 90) | `build/s9/r62_reg.log` |

Kirmizi mesajlar: `FAIL n7_csprng_hatasi_fail_closed - PUMP: 1 grup tasindi`,
`FAIL n8_csprng_hatasinda_grup_yazilmadi - once=4 sonra=5`,
`FAIL n10_nonce_tekrari_reddedildi - PUMP: 1 grup tasindi`. Yesil n10:
`grup dosyasi yazilamadi (seq 7): tasima nonce tekrari reddedildi (CSPRNG
tekrar uretti)`.
Yedekler `build/s9/VDbReplV3.pas.sk19_05_fixed.pas`,
`build/s9/repl_v3.lpr.sk19_05_fixed.lpr`; kirmizi
`build/s9/VDbReplV3.pas.sk19_05_red.pas` (HEAD + yalniz test kancasi
bildirimleri; `fc /b` temiz).

**Kalan sinir**
- Tekrar halkasi SUREC ICIDIR (1024 kayit). Ayni anahtarla yazan birden fazla
  surec olsa bile cakisma olasiligi CSPRNG ciktisina baglidir (16 bayt -> ihmal
  edilebilir); ancak halka baska sureclerin nonce'larini gormez.
- Kalici (diskte tutulan) nonce defteri yoktur; yeniden baslatmada halka
  sifirlanir. 16 baytlik CSPRNG nonce'u icin bu pratikte yeterlidir.

**Guven:** yuksek (iki platformda kirmizi→yesil; 11+9 kapi yesil)

### 14.25 SK19-07 - Bozuk rol politikasi fail-open (YUKSEK) - DUZELTILDI

**Durum:** DUZELTILDI (kirmizi→yesil, iki platform)

**Dosya/satir**
- `VDbReplV3.pas` - yeni `TVdbReplPolicyState = (vrpMissing, vrpValid,
  vrpCorrupt)`; `VdbReplReadPolicy(...; out AErr): TVdbReplPolicyState`
  (eskiden `Boolean` idiyordu).
- `VDbReplV3.pas` - alan dogrulama yardimcilari `PolicyDecStrict`,
  `PolicyHexStrict`, `PolicyCrcOf` (CRC satir sonundan bagimsiz: yalniz
  `role=X#10epoch=Y`).
- `VDbReplV3.pas` - `WritePolicy` surum 2 yazar: `vdb.repl.mode=2`, `role=`,
  `epoch=`, `crc=%.8x`.
- `VDbBackendV3.pas` - yeni alanlar `FReplPolicyErr: string`,
  `FReplPolicyBroken: Boolean`; public `property ReplPolicyError: string`.
- `VDbBackendV3.pas` - `LoadReplPolicy` `case` ile uc durumlu okuma yapar;
  `vrpCorrupt` -> `FReplPolicyBroken := True` + neden metni.
- `VDbBackendV3.pas` - `RequireWritable`: `FReplPolicyBroken and (not
  AAllowUnusable)` -> yazma ACIK hatayla reddedilir; ABORT/temizlik
  (`AAllowUnusable`) muaftir.
- `VDbBackendV3.pas` - `ReplSetRole` bozuk durumu temizler (START/STOP/
  PROMOTE rolu zaten gecerli v2 olarak yeniden yazar).
- `tests/repl_v3/repl_v3.lpr` - yeni grup O (`RunO`, o1..o18).

**Mekanizma ve etki (once)**
`VdbReplReadPolicy` herhangi bir hata/surum/alan eksikliginde `False` donuyor,
`LoadReplPolicy` ise `FReplRole := vrrNone; FReplEpoch := 0` ile devam ediyordu.
Bozuk, kesik veya eski bir `mode` dosyasi `vrrNone` gibi okunuyor ve
`RequireWritable` standby yasagini UYGULAMIYORDU. Gecersiz rol `vrrNone`'a,
gecersiz epoch `0`'a sessizce dusuyordu; yinelenen alanda SON deger gecerli
sayiliyordu (saldirgan `role=standby` + `role=none` yazinca yazma acilirdi).

**Duzeltme**
- Okuma artik UC durumludur: dosya yok = politika hic kurulmamis (eski
  davranis), dosya gecerli = rol+epoch dogrulanmis, dosya VAR ama BOZUK =
  backend fail-closed. Bozuk dosya `vrrNone` SAYILMAZ.
- Politika bicimi surum 2: zorunlu `vdb.repl.mode=2`, `role`, `epoch`, `crc`.
  Surum 1 ACIKCA reddedilir ("eski surum (yeniden yazilmali)").
- Yinelenen alan, bilinmeyen alan, eksik zorunlu alan, gecersiz rol
  (`none|primary|standby` disinda) ve katı olmayan sayi (`-1`, bosluk, harf)
  REDDEDILIR. CRC uyusmazligi da butunluk hatasi olarak reddedilir.
- Bozuk durumda okuma serbesttir; yalniz YAZMA reddedilir ve teshis metni
  `ReplPolicyError` ile gorunur. Acik bir START/STOP/PROMOTE rolu yeniden
  yazdiginda durum temizlenir (sessiz onarim degil).

**Test (grup O, 18 kontrol)**
- o1 politika yok -> yazma serbest; o2 gecerli standby -> yazma kapali;
  o3 gecerli `none` -> yazma serbest.
- o4 bos dosya, o5 eksik epoch, o6 gecersiz rol, o7 negatif epoch,
  o8 yinelenen `role`, o9 bilinmeyen surum, o10 CRC uyusmazligi,
  o11 eski surum 1, o12 bilinmeyen alan, o13 `mode` yolu dizin -> HEPSI
  yazma reddi + beklenen teshis.
- o14 bozuk politikada OKUMA serbest; o15 teshis metni dolu.
- o16 onarim oncesi yazma kapali; o17 START REPLICATION (onarim) baslar;
  o18 onarim sonrasi yazma serbest ve `ReplPolicyError` bos.

**Kanit (kirmizi→yesil)**

| Kosu | Sonuc | Log |
|---|---|---|
| Windows yesil | 197 PASS, 0 FAIL | `build/s9/sk19_07_green` |
| Windows kirmizi (HEAD kodu + yeni test) | 186 PASS, 11 FAIL (o4-o13, o15) | `build/s9/sk19_07_red` |
| Windows yesil 2 (restore sonrasi) | 197 PASS, 0 FAIL | `build/s9/sk19_07_green2` |
| Linux yesil (fpc 3.2.2) | 197 PASS, 0 FAIL | `build/s9/sk19_07_linux_green.txt` |
| Linux kirmizi | 186 PASS, 11 FAIL (birebir ayni) | `build/s9/sk19_07_linux_red.txt` |
| Linux yesil 2 (restore sonrasi) | 197 PASS, 0 FAIL | `build/s9/sk19_07_linux_green2.txt` |
| Hedefli kapilar | 11/11 PASS | `build/s9/r62_gates.log` |
| Regresyon kapilari | 9/9 PASS (repl_v3 197, sql_features 90) | `build/s9/r62_reg.log` |

Kirmizi varyant: HEAD `VDbReplV3.pas` + HEAD `VDbBackendV3.pas` (yalniz
`FReplPolicyErr` alani ve `ReplPolicyError` property'si eklendi, davranis eski)
+ yeni test. Kirmizi mesajlar eski fail-open davranisini gosterir; orn.
`FAIL o_5_eksik_epoch_reddedildi`, `FAIL o_6_gecersiz_rol_reddedildi`,
`FAIL o_8_yinelenen_alan_reddedildi`, `FAIL o_15_bozuk_politika_teshis_dolu`.
Fixed dosyalar geri yuklendi; `fc /b` uc dosyada da temiz.

**Kalan sinir**
- CRC kriptografik butunluk DEGILDIR (anahtar yok); amaci sessiz bozulmayi
  fail-closed yapmaktir, saldirgani durdurmak degil. Politikayi degistirme
  yetkisi zaten dosya sistemi yetkisidir (repl dizini).
- Politika dosyasina ELLE yazilan surum 2 dosya gecerlidir (CRC acik);
  bu bilincli: operator dosyayi onarabilmelidir.
- Bozuk politika yalniz YAZMAYI kapatir; okuma ve ABORT devam eder. Bu
  fail-closed'in amaciyla uyumludur (veri kaybi riski yaratmaz).

**Guven:** yuksek (iki platformda kirmizi→yesil; 11+9 kapi yesil)

### 14.26 SK19-08 - ChangeLog hatasinda replikasyon saglikli gorunuyordu (YUKSEK) - DUZELTILDI

**Durum:** DUZELTILDI (kirmizi→yesil, iki platform)

**Dosya/satir**
- `VDbReplV3.pas` - `TVdbReplHealthState`'e `vhsDegraded` eklendi;
  `TVdbReplHealth`'e `Supported`, `Healthy`, `GapAt`, `GapDetected`,
  `NeedsReseed`, `LogProblem` alanlari eklendi (yalniz calisma-zamani;
  disk bicimi degismedi).
- `VDbReplV3.pas` - yeni `ReplRuntimeProblem(ABe): string`; START, PUMP ve
  PRUNE `ReplSupported` yerine bunu kullanir.
- `VDbReplV3.pas` - `VdbReplHealth` gercek gunluk sagligini ve tasima
  zincirindeki bosluklari hesaplar (`CollectGroupFiles`).
- `VDbBackendV3.pas` - yeni `ReplHealthy: Boolean`; `ReplAppendGroup` saglik
  guard'i; YALNIZ TEST kancasi `FDebugFaultAtLogFinish` +
  `DebugSetFaultAtLogFinish` (LogFinish yapay hata uretir).
- `VDbExecutor.pas` - `SHOW HEALTH`'e `repl_healthy`, `repl_supported`,
  `repl_gap_at`, `repl_gap_detected`, `repl_needs_reseed`, `repl_log_problem`;
  `state=degraded`; `ADVISE` icin `vhsDegraded` dali.
- `tests/repl_v3/repl_v3.lpr` - yeni grup P (`RunP`, p0..p15).

**Mekanizma ve etki (once)**
`ReplSupported` yalniz `(FLog <> nil) and FLog.Enabled` bakiyordu. `LogFinish`
basarisiz olunca `FLogProblem` ataniyordu ama nesne "etkin" kaldigi icin
replikasyon destekli gorunuyordu. `VdbReplHealth` ise yalniz seq farkina
bakiyordu: gunluk yazimi tamamen bozuk olsa bile `State=vhsCurrent`
raporlanabiliyordu. Ayrica eksik bir orta grup seq'i (orn. 3,4,6 -> 5 yok)
fark hesabinda `1` gibi gorunup GIZLENEBILIYORDU. Sonuc: operator eksik
veriyle replikasyonun guncel oldugunu sanabilirdi.

**Duzeltme**
- Kavramlar ayrildi: `Supported` (mimari yetenek), `Healthy` (su an
  saglikli), `GapDetected`/`GapAt` (tasima zincirinde gercek bosluk),
  `NeedsReseed` (slot ilerleyemez, yeniden kurulmali).
- `ReplHealthy = (FLog <> nil) and FLog.Enabled and (FLogProblem = '')`.
  **`FLogSuspended` BILEREK dahil edilmedi**: standby uygulamasinda yerel
  gunluk mesru olarak askiya alinir; bu bir ariza degildir. Ilk denemede
  eklenince apply yolu "sagliksiz" gorup 17 testi kirdi (a4,a5,b4,b5,b7,b8,
  b11,e1,e4,e7,g7,g11,p14).
- START/PUMP/PRUNE `ReplRuntimeProblem` ile bos olmayan neden dondurur ve
  guvenli reddeder; `ReplAppendGroup` de saglik guard'i tasir.
- `VdbReplHealth` gunluk problemi veya bosluk varsa `State := vhsDegraded`;
  `current`/`backlog`'u ezer (yalniz `no_transport` korunur). `Healthy=False`,
  `NeedsReseed=True`, `AMsg` nedeni ve eksik seq'i yazar.
- Bosluk `CollectGroupFiles(dir, S.LastSeq, VDBREPL_BATCH, first, gapAt)` ile
  bulunur: bu rutin boslukta DURUR, seq ATLAMAZ; `gapAt` ilk eksik seq'tir.
- `SHOW HEALTH` ve `ADVISE` gercek durumu gosterir; "yeniden kurulmali
  (RESEED); sequence ATLANMAZ" onerisi uretilir.

**Test (grup P, 16 kontrol)**
- p0-p2: saglikli birincil, tasima, `State=vhsCurrent`, `Healthy=True`,
  `LogProblem=''`, `GapDetected=False`.
- p3-p5: `DebugSetFaultAtLogFinish(True)` sonrasi commit BASARILI olur
  (commit etkilenmez) ama health `vhsDegraded`, `Healthy=False`,
  `LogProblem` dolu, `NeedsReseed=True`, `State <> vhsCurrent`.
- p6-p7: PUMP `'sagliksiz'` ve `ReplAppendGroup` `'gunluk'` ile reddedilir.
- p8: kanca kapatilir + backend kapatilip yeniden acilir (gercek kurtarma
  yolu) -> `Healthy=True`, `LogProblem=''`, `State <> vhsDegraded`.
- p9-p11: ikinci birincil/ikincil kurulumu.
- p12-p15: tasima dizininde ORTA grup dosyasi silinir -> `GapDetected=True`,
  `GapAt=eksik seq`, `NeedsReseed=True`, `vhsDegraded`; PUMP `'bosluk'` ile
  reddedilir; `LocalSeq < GapAt <= SourceSeq` (sequence ATLANMADI).

**Kanit (kirmizi→yesil)**

| Kosu | Sonuc | Log |
|---|---|---|
| Windows yesil | 213 PASS, 0 FAIL | `build/s9/sk19_08_green` |
| Windows kirmizi (HEAD kodu + yeni test) | 205 PASS, 8 FAIL (p2,p4,p5,p6,p7,p8,p13,p15) | `build/s9/sk19_08_red` |
| Windows yesil 2 (restore sonrasi) | 213 PASS, 0 FAIL | `build/s9/sk19_08_green2` |
| Linux yesil (fpc 3.2.2) | 213 PASS, 0 FAIL | `build/s9/sk19_08_linux_green.txt` |
| Linux kirmizi | 205 PASS, 8 FAIL (birebir ayni) | `build/s9/sk19_08_linux_red.txt` |
| Linux yesil 2 (restore sonrasi) | 213 PASS, 0 FAIL | `build/s9/sk19_08_linux_green2.txt` |
| Hedefli kapilar | 11/11 PASS | `build/s9/r62_gates.log` |
| Regresyon kapilari | 9/9 PASS (repl_v3 213, sql_features 90) | `build/s9/r62_reg.log` |

Kirmizi varyant: HEAD `VDbReplV3.pas` + HEAD `VDbBackendV3.pas`, yalniz
derleme sembolleri eklenerek (enum `vhsDegraded`, 6 record alani,
`FDebugFaultAtLogFinish`/`DebugSetFaultAtLogFinish`); eski `VdbReplHealth`
bu alanlari HESAPLAMAZ (sifir kalir), eski `LogFinish` kancayi yok sayar.
`VDbExecutor.pas` kirmizi varyantta degistirilmedi: repl_v3 testi Executor'u
derlemez/kullanmaz, dolayisiyla bu bulgu icin kanit yolu degildir.
Kirmizi mesajlar eski davranisi gosterir; orn. `FAIL p4_saglik_bozuk -
state=3 healthy=0 log=` (log problemi teshis edilmiyor, backlog raporlaniyor),
`FAIL p6_pump_sagliksiz_red - PUMP: 1 grup tasindi`, `FAIL p13_bosluk_tanisi -
state=3 healthy=0 gapat=0 beklenen=3`. Fixed dosyalar geri yuklendi; `fc /b`
dort dosyada da temiz.

**Kalan sinir**
- Hata kancasi `LogFinish` basarisizligini SIMULE eder; gercek disk-dolu /
  fsync arizasi `FLog.EndGroup`'un `False` donmesiyle ayni yolu izler
  (mevcut davranis), ancak gercek IO arizasi enjeksiyonu bu grupta yoktur.
- `FLogProblem` yalniz yeni bir `OpenChangeLog`/backend yeniden acilisiyla
  temizlenir; `EnableChangeLog` FLog zaten varsa erken cikis yapar. Bu
  bilinclidir: sorun kendiliginden "duzeldi" sayilmaz.
- Yeniden acilista LSN uyusmazligi varsa yeni NESIL tabani yazilir; bu acik
  bir PITR/gunluk zinciri siniridir (p8 bunu gorunur kilar), sessiz veri
  kaybi degildir.
- Saglik cagri aninda olculen bir SNAPSHOT'tir; surekli izleme degildir.
  `vhsDegraded` otomatik reseed YAPMAZ; yalniz acikca raporlar.
- `NeedsReseed` gunluk problemi durumunda slot calisiyorsa True'dur; operator
  gunlugu onarip yeniden baslatabilir, bu durumda reseed gerekmeyebilir.

**Guven:** yuksek (iki platformda kirmizi→yesil; 11+9 kapi yesil)

### 14.27 SK19-06 - Sifreli veritabani duz metin ChangeLog segmentlerini kabul ediyordu (YUKSEK) - DUZELTILDI

**Durum:** DUZELTILDI (kirmizi→yesil, iki platform)

**Dosya/satir**
- `VDbChangeLog.pas` - `LogCryptoForSeg` imzasina `AAllowPlain: Boolean = False`
  eklendi; anahtar verilmisse duz metin segment artik reddedilir (eski kosulsuz
  `Exit(True)` kaldirildi).
- `VDbChangeLog.pas` - yeni `LogSegNos`, `LogSegHeader`, `LogCheckSegChain`;
  `TVdbChangeLog.Open` TUM segment zincirini dogrular; son segment duz metinse
  sessiz atlama yerine `FError` + `Exit`.
- `VDbChangeLog.pas` - yeni `VdbLogMigrateToEncrypted` + yardimcilari
  `LogEncodeRecPlainToEnc`, `LogConvertSeg`, `LogVerifyEncSeg`; yalniz test
  kancasi `VdbLogDebugMigrateAbortAfter`.
- `tests/repl_v3/repl_v3.lpr` - yeni grup Q (`RunQ`, q1..q12); tasinabilir
  `CopyWhole` (WSL fpc'de Windows `CopyFile` birimi yok).

**Mekanizma ve etki (once)**
`LogCryptoForSeg` duz metin segmentte kosulsuz `Exit(True)` yapiyordu: sifreli
veritabaninda kalmis eski duz metin segmentler okunmaya devam ediyordu. `Open`
yalniz SON segmenti denetliyor, duz metinse sessizce `FreeAndNil(FSeg)` +
`OpenNewSeg(lastSeg + 1)` ile yeni sifreli segment aciyordu. Sonuc: (a) gecmis
kayitlar diskte duz metin kaliyordu (gizlilik siniri), (b) karisik zincir
(duz + sifreli) hicbir uyari olmadan kabul edilebiliyordu, (c) "sifrelendi"
sanilan veritabaninin eski bolumu acikti.

**Duzeltme**
- Fail-closed okuma: anahtar verilmisse TUM segmentler ENC ve ayni `KeyId`
  olmali; anahtar yoksa sifreli segment, anahtar varsa duz metin segment
  reddedilir; karisik zincir reddedilir. `AAllowPlain` yalniz acik migration
  yoluna plaintext okutur (varsayilan False).
- `Open` once `LogCheckSegChain` calistirir; hicbir segment yazilmadan once
  hata verir. Son segment duz metin olsa bile yeni segment ACILMAZ; `FError`
  acikca migration onerir.
- Acik, tek yonlu migration
  `VdbLogMigrateToEncrypted(ADbPath, AKey, out AErr, out AConverted)`:
  - SAF BAYT TRANSFORMU: mantiksal kayit yeniden kodlanmaz; baslik/seq/zaman/
    tur/tablo/anahtar aynen korunur, yalniz yuk nonce + AES-CTR + HMAC ile
    sarilir ve CRC yenilenir; segment basligi ENC + `KeyId` + CRC guncellenir;
  - her segment once `.mig`'e yazilir, ANAHTARLA bastan sona dogrulanir (kayit
    sayisi esitligi dahil), sonra `RenameFile` ile atomik yer degistirir;
    kaynak `.plain` olarak ancak basarili dogrulama ve rename'den sonra silinir;
  - ON DOGRULAMA: hicbir dosya degismeden once tum zincir tutarli ve sifreli
    segmentler bizim anahtarimizla yazilmis olmali; yanlis anahtar hicbir seyi
    degistirmez;
  - nonce salt OS CSPRNG'den (SK19-03 ile ayni kural), hata fail-closed;
  - kesinti sonrasi yeniden cagrilabilir: `.mig` her zaman yeniden uretilir,
    `.plain` yalniz asil dosya yokken geri alinir, ikisi birden varsa "elle
    inceleme" ile durur.
- Test kancasi `VdbLogDebugMigrateAbortAfter` yalniz testte >0; uretimde 0.

**Test (grup Q, 12 kontrol)**
- q1-q2 (ASIL KANIT): sifresiz gunluk + commit'ler; anahtarla acilis
  REDDEDILIR (`duz metin`).
- q3-q5: migration basarili (conv>=1); sonrasi sifreli acilis `LastSeq`
  korunur; `.mig`/`.plain` kalintisi yok, tum segmentler ENC.
- q6-q7: yanlis anahtarla acilis reddi; sifreli gunluge yanlis anahtarla
  migration reddi, dosya sayisi degismez, `.mig`/`.plain` olusmaz.
- q8: kucuk SegMax ile cok segment; kanca 1 segment sonrasi kesinti, ikinci
  kosu tamamlar, `LastSeq` kaybi yok.
- q9: karisik zincir (sifreliye duz metin segment eklenir) fail-closed;
  migration hepsini sifreli yapar.
- q10: zaten sifreli gunlukte migration NO-OP (conv=0).
- q11-q12: segmentler baska veritabanina kopyalanir; anahtarla acilir, sira ve
  seq araligi korunur.

**Kanit (kirmizi→yesil)**

| Kosu | Sonuc | Log |
|---|---|---|
| Windows yesil | 230 PASS, 0 FAIL | `build/s9/sk19_06_green` |
| Windows kirmizi (HEAD `VDbChangeLog.pas` + yeni test) | 220 PASS, 8 FAIL (q2,q3,q5,q7,q8b,q8c,q9a,q10) | `build/s9/sk19_06_red` |
| Windows yesil 2 (restore sonrasi) | 230 PASS, 0 FAIL | `build/s9/sk19_06_green2` |
| Linux yesil (fpc 3.2.2) | 230 PASS, 0 FAIL | `build/s9/sk19_06_linux_green.txt` |
| Linux kirmizi | 220 PASS, 8 FAIL (birebir ayni) | `build/s9/sk19_06_linux_red.txt` |
| Linux yesil 2 (restore sonrasi) | 230 PASS, 0 FAIL | `build/s9/sk19_06_linux_green2.txt` |
| Hedefli kapilar | 11/11 PASS | `build/s9/r62_gates.log` |
| Regresyon kapilari | 9/9 PASS (repl_v3 230, sql_features 90) | `build/s9/r62_reg.log` |

Kirmizi varyant: HEAD `VDbChangeLog.pas` + yalniz derleme sembolleri
(`VdbLogMigrateToEncrypted` stub -> `False`, `VdbLogDebugMigrateAbortAfter`
= 0); davranis eski, test dosyasi yeni. Kirmizi mesajlar eski davranisi
gosterir; orn. `FAIL q2_sifreli_acilis_duz_metin_red - ` (hata bos: duz metin
sessizce kabul), `FAIL q3_migration_basarili - conv=0 err=SK19-06 kirmizi
varyant: migration yok`, `FAIL q8b_kesinti_bildirildi`, ve
`FAIL q9a_karisik_zincir_kuruldu - hazirlik basarisiz`. Fixed dosya geri yuklendi; `fc /b` temiz.

**Kalan sinir**
- Migration acik bir operator islemidir; otomatik/politika tetikli degildir.
  Sifreli veritabaninda duz metin segment varsa `Open` fail-closed kalir ve
  migration cagrilana kadar gunluk kullanilamaz (guvenli taraf).
- Migration sirasinda ayni veritabani baska bir surec tarafindan
  ACILMAMALIDIR; bu islev kendi kilidini almaz. Yalniz backend kapaliyken
  cagrilmalidir.
- Donusum segment bazinda atomiktir; TUM gunluk icin all-or-nothing degildir.
  Kesintide bir kisim segment sifreli, kalan duz kalabilir; yeniden cagri
  tamamlar. Karisik ara durumda `Open` reddeder (sessiz kabul yok).
- Disk-dolu/fsync arizasinda kaynak `.plain` olarak kalabilir; migration bu
  durumda "elle inceleme" ile durur, veri kaybi olmaz.
- Sifreleme anahtarinin kaybi migration'i imkansiz kilar; anahtar yedegi
  disinda kurtarma yoktur (tasarim geregi).
- WSL fpc 3.2.2'de `CopyFile` bulunmadigi icin testte tasinabilir `CopyWhole`
  kullanildi; bu bir test altyapisi duzeltmesidir, urun kodu degil.

**Guven:** yuksek (iki platformda kirmizi→yesil; 11+9 kapi yesil)

### 14.28 SK19-09 - UNIX'te /proc yoksa canli kilit calinabiliyordu (YUKSEK) - DUZELTILDI

**Durum:** DUZELTILDI (kirmizi→yesil, iki platform)

**Dosya/satir**
- `VDbReplV3.pas` - `ReplPidAlive` imzasi `(const APid: LongWord; out AToken: string)`
  oldu; UNIX'te `/proc` yerine `fpKill(pid, 0)` kullanilir. Windows yolu
  (OpenProcess/GetExitCodeProcess) korunur, token bos doner.
- `VDbReplV3.pas` - yeni `ReplPidTakeoverSupported`, `ReplProcStartToken`,
  `ReplParseOwner`; `ReplTryBreakStaleLock` yeniden yazildi;
  `ReplLockAcquire` owner.txt'ye dorduncu alan olarak baslangic kimligini yazar.
- `VDbReplV3.pas` - arayuzde yalniz test kancalari:
  `VdbReplDebugPidTakeoverSupported`, `VdbReplDebugPidAlive`,
  `VdbReplDebugProcStartToken`.
- `tests/repl_v3/repl_v3.lpr` - `WriteStaleLockTok` yardimcisi ve yeni grup R
  (`RunR`, r1..r10 + r5b/r7a).

**Mekanizma ve etki (once)**
`ReplPidAlive` UNIX'te `fpStat('/proc/' + pid)` basarisina bakiyordu. `/proc`
dizini olmayan UNIX sistemlerinde (macOS/BSD, chroot, kisitli container) CANLI
bir surec de "dosya yok" olarak gorulur ve olu sayilirdi. `ReplTryBreakStaleLock`
bu yanitla kilidi `.stale.*` adina tasiyip siliyordu: ayni slotta iki surec ayni
anda yazabilir hale geliyordu (split-brain'in kilit katmani). Ayrica owner.txt
yalniz `<pid> <ms> <host>` icerdiginden PID yeniden kullanildiginda eski sahip
ile yeni surec ayirt edilemiyordu.

**Duzeltme**
- Windows: mevcut OpenProcess/PROCESS_QUERY_INFORMATION + GetExitCodeProcess;
  `ERROR_ACCESS_DENIED` "canli" sayilir.
- UNIX: `fpKill(pid, 0)`; donus 0 ise canli; hata `ESysEPERM` ise canli (surec
  var, baska kullanici); `ESysESRCH` ise olu; DIGER tum hatalarda canli kabul
  edilir (asla "emin degilken olu" deme kurali).
- `ReplPidTakeoverSupported`: Windows ve UNIX'te True; diger platformlarda
  False ve `ReplTryBreakStaleLock` hemen cikar - otomatik stale devralma
  tamamen kapalidir.
- PID yeniden kullanimi: owner.txt dorduncu alan `starttime` kimligidir. Linux'ta
  `/proc/<pid>/stat` son `)` sonrasindaki 20. alan (stat alan 22) okunur;
  okunamazsa bos. Eski uc alanli owner.txt token'siz kabul edilir ve canli
  gorunen kilit ASLA kirilmaz (muhafazakar).
- Devralma yalniz su kosulda: kayitli token ve guncel token ikisi de dolu ve
  FARKLI (PID yeniden kullanilmis ⇒ kayitli sahip artik yok). Ayni pid (kendi
  surecimiz) erken cikis kurali korunur.
- `ReplLockAcquire` owner satirina token ekler; mevcut uc alanli bicimle geriye
  uyumludur (bos token).

**Test (grup R, 12 kontrol)**
- r1: otomatik devralma bu platformda destekli.
- r2/r3: kendi pid canli; 999999 olu.
- r4: Linux pid 1 canli (EPERM yolu); Windows pid 4 canli (access-denied yolu).
- r5/r5b: Linux'ta starttime token'i dolu ve iki okumada ayni; Windows'ta bos
  (guvenli).
- r6: kendi pid + ESLESEN token -> kilit korunur (zaman asimi).
- r7: Linux'ta pid 1 + YANLIS token -> kilit devralinir; r7a pid 1 kimliginin
  okunabildigini dogrular. Windows'ta token yok -> kilit korunur.
- r8: bozuk owner.txt -> kilit korunur.
- r9: olu pid 999999 + token'li owner -> kilit devralinir (eski uc alanli
  ayristirici bunu okuyamaz; kirmizi varyantta bu yuzden FAIL).
- r10: owner.txt bir DIZIN (okunamaz) -> kilit korunur.
- Her basarisiz acquire `VDBREPL_LOCK_MS=5000` bekledigi icin grup R kosuya
  yaklasik 25 sn ekler.

**Kanit (kirmizi→yesil)**

| Kosu | Sonuc | Log |
|---|---|---|
| Windows yesil 2 (son test) | 240 PASS, 0 FAIL | `build/s9/sk19_09_green2` |
| Windows kirmizi (HEAD `VDbReplV3.pas` + yeni test) | 239 PASS, 1 FAIL (r9) | `build/s9/sk19_09_red2` |
| Linux yesil 2 (son test, fpc 3.2.2) | 242 PASS, 0 FAIL | `build/s9/sk19_09_linux_green2.txt` |
| Linux kirmizi | 238 PASS, 4 FAIL (r5, r7a, r7, r9) | `build/s9/sk19_09_linux_red.txt` |
| Hedefli kapilar | 11/11 PASS | `build/s9/r62_gates.log` |
| Regresyon kapilari | 9/9 PASS (repl_v3 240, sql_features 90) | `build/s9/r62_reg.log` |

Kirmizi varyant: HEAD `VDbReplV3.pas` + yalniz derleme sembolleri (uc test
kancasi; `ReplPidAlive` eski 1 argumanli /proc surumu, token bos; owner
ayristirici eski 3 alanli). Davranis eski, test dosyasi yeni. Kirmizi mesajlar
eski davranisi gosterir: Linux'ta `FAIL r5_baslangic_kimligi_var - tok=`,
`FAIL r7a_pid1_kimligi_okunabilir`, `FAIL r7_pid_yeniden_kullanimi_devralindi`,
`FAIL r9_kimlikli_olu_kilit_devralindi`; Windows'ta yalniz r9. Fixed dosya geri
yuklendi; `fc /b` temiz.

**Kalan sinir**
- `/proc` olmayan UNIX'te starttime token'i okunamaz. Canli surec korunur (kill
  yolu calisir) ama PID yeniden kullanimi ayirt edilemez; bu yuzden OLU surecin
  kilidi otomatik devralinmaz, elle temizlik gerekir. Bilincli guvenli taraf.
- Windows'ta token uretilmez; PID yeniden kullanimi tespiti yoktur. Olu surec
  OpenProcess ile kesin saptanip devralinir; canli gorunen kilit asla otomatik
  kirilmaz.
- `/proc` olmayan bir UNIX uzerinde GERCEK calisma zamani testi yoktur; o yol
  kod incelemesi + platform kapisi ile korunur, Linux'ta kill/EPERM/ESRCH
  davranisi pid 1 ve 999999 ile olculdu.
- owner.txt okunamazsa (izin/bozuk/dizin) kilit korunur; operatore kalir.
- Host adi eslesmiyorsa devralma yoktur (paylasimli diskte baska host'un
  kilidi).
- Bu bulgu yalniz canlilik/devralma kararini duzeltir; `ReplLockAcquire`'in
  owner.txt yazma hatasini yutup True donmesi SK19-10'da ele alinir.

**Guven:** yuksek (iki platformda kirmizi→yesil; 11+9 kapi yesil; sinirlar
acikca belgelendi)

### 14.29 SK19-10 - Kilit sahip dosyasi yazilamazsa sahipsiz kilit kaliyordu (ORTA) - DUZELTILDI

**Durum:** DUZELTILDI (kirmizi→yesil, iki platform)

**Dosya/satir**
- `VDbReplV3.pas` - `ReplLockAcquire` yeniden yazildi: owner metni once
  `owner.txt.tmp`'ye yazilir, `VDbFlushStream` ile diske indirilir, sonra
  atomik `RenameFile` ile `owner.txt` olur. Hata varsa `ReplLockAbandon`.
- `VDbReplV3.pas` - yeni `ReplLockAbandon(ALockDir, ATmpFile, out AErr)`:
  `.tmp` + `owner.txt` silinir, dizin `RemoveDir`; dizin silinemezse
  `.abandon.<pid>.<ms>` adina tasinip orada temizlenir; ikisi de olmazsa hata
  metni doner.
- `VDbReplV3.pas` - arayuzde YALNIZ test kancasi
  `VdbReplDebugFaultLockOwner: Integer` (0=normal, 1=olusturma, 2=yazma,
  3=flush, 4=rename hatasi).
- `tests/repl_v3/repl_v3.lpr` - yeni grup S (`RunS`, s1..s8).

**Mekanizma ve etki (once)**
`ReplLockAcquire` once `CreateDir` ile kilit dizinini aliyor, sonra owner.txt'yi
`try/except` icine alip TUM hatalari yutuyor, `Result := True` ise blok
DISINDA kosulsuz calisiyordu. Sonuc: sahiplik kaniti yazilamasa bile kilit
"alindi" sayiliyordu. owner.txt olmayan kilit dizini:
- otomatik stale devralma tarafindan ASLA kirilmaz (`owner.txt` yok -> cikis),
- bu yuzden surec cokerse/orneklenemezse slot KALICI olarak tikali kalir;
- yarim yazilmis owner.txt ise yanlis pid/host ile "canli sahip" izlenimi
  vererek teshisi yaniltir.

**Duzeltme**
- Sahiplik kaniti yazilamazsa acquire FAIL-CLOSED: `Result := False`,
  `AErr` = `kilit sahip dosyasi yazilamadi: <neden>; kilit geri alindi`.
- Siraslama: `.tmp` yaz -> flush -> atomik rename. Boylece `owner.txt` ya
  TAM vardir ya hic yoktur; yarim dosya gorunmez.
- Geri alma: `.tmp` ve `owner.txt` silinir, dizin kaldirilir; dizin
  silinemezse (acik tutamak/izin) kilit yolu `.abandon.*` adina tasinir,
  boylece yeni sahip normal yoldan ilerleyebilir ve kalinti sahipsiz kalir.
- Mevcut atomik devralma (SK19-09) ve zaman asimi davranisi degismedi.
- `.tmp` dosyasi tek basina sahiplik SAYILMAZ; `ReplTryBreakStaleLock` yalniz
  `owner.txt` okur, dolayisiyla yarim kalan gecici dosya kilidi canli
  gostermez.

**Test (grup S, 18 kontrol)**
- s1: normal acquire/release; is bitince kilit dizini kalmaz.
- s2..s5: olusturma/yazma/flush/rename hatasi enjeksiyonu; acquire reddedilir,
  hata metni beklenir, kilit dizini ve `.tmp` kalmaz, ardindan normal acquire
  BASARILI olur (kilit tikali degil).
- s6: sahipsiz kilit dizini (owner.txt yok) otomatik DEVRALINMAZ; kilit
  korunur, zaman asimi doner.
- s7: yalniz `owner.txt.tmp` varsa sahiplik sayilmaz; kilit korunur.
- s8: tum senaryolardan sonra kilit hala islevsel (normal pump basarili).

**Kanit (kirmizi→yesil)**

| Kosu | Sonuc | Log |
|---|---|---|
| Windows yesil | 258 PASS, 0 FAIL | `build/s9/sk19_10_green` |
| Windows kirmizi | 254 PASS, 4 FAIL (s2,s3,s4,s5) | `build/s9/sk19_10_red` |
| Windows yesil 2 (restore sonrasi) | 258 PASS, 0 FAIL | `build/s9/sk19_10_green2` |
| Linux yesil (fpc 3.2.2) | 260 PASS, 0 FAIL | `build/s9/sk19_10_linux_green.txt` |
| Linux kirmizi | 256 PASS, 4 FAIL (birebir ayni) | `build/s9/sk19_10_linux_red.txt` |
| Linux yesil 2 (restore sonrasi) | 260 PASS, 0 FAIL | `build/s9/sk19_10_linux_green2.txt` |
| Hedefli kapilar | 11/11 PASS | `build/s9/r62_gates.log` |
| Regresyon kapilari | 9/9 PASS (repl_v3 258, sql_features 90) | `build/s9/r62_reg.log` |

Kirmizi varyant: guncel `VDbReplV3.pas`te YALNIZ SK19-10 davranisi eski haline
getirildi (owner yazimi yutulur, acquire True doner; test kancasi var ama
yok sayilir). SK19-09 duzeltmesi yerinde kalir; boylece FAIL'ler yalnizca
SK19-10 davranisini gosterir: `FAIL s2_owner_olusturma_acquire_reddedildi -
ok=True ...`, ayni sekilde s3, s4, s5. Fixed dosya geri yuklendi; `fc /b` temiz.

**Kalan sinir**
- Geri alma da basarisiz olursa (dizin ne silinebiliyor ne tasinabiliyor)
  acquire yine False doner ama sahipsiz dizin kalabilir; `AErr` bunu
  `TEMIZLIK BASARISIZ` olarak acikca soyler. Boyle bir dizin otomatik
  devralinmaz; elle temizlik gerekir (bilincli guvenli taraf).
- `.abandon.*` kalintisi teshis dosyasidir; otomatik temizlenmez.
- Test kancalari (`VdbReplDebugFaultLockOwner`) uretimde 0'dir; basarisiz
  adimi yalniz testte zorlar.
- Bu bulgu acquire yolunu kapatir; kilit birakma (`ReplLockRelease`) zaten
  en-iyi-caba silmedir ve degistirilmedi.

**Guven:** yuksek (iki platformda kirmizi→yesil; 11+9 kapi yesil)

### 14.30 SK19-11 - Epoch disal fencing yerine gecmiyordu; kanitsiz terfi ikinci birincil uretebiliyordu (YUKSEK) - DUZELTILDI

**Durum:** DUZELTILDI. `VDbReplV3.pas`, `tests/repl_v3/repl_v3.lpr`,
`docs/engineering/REPLICATION_OPERATIONS.md`.

**Mekanizma ve etki (once):**
- `VdbReplPromote(ABe, msg)` tek bir "kanit" parametresi almadan terfi
  ediyordu; yalniz `_db.lock`, tek-slot ve `vrrStandby` kosullarina
  bakiyordu. Operatorun eski birincili durdurup durdurmadigi
  denetlenmiyor, hicbir yere yazilmiyordu.
- `VdbReplStart(ABe, True, ...)` bir `vrrStandby` slotu da dogrudan
  `vrrPrimary` yapabiliyordu; yani `PROMOTE` disinda ikinci bir terfi
  kapisi vardi ve o da kanitsizdi.
- Epoch yalnizca `H.Epoch < S.Epoch` olan **tasima gruplarini** reddeder.
  Bolunme sirasinda eski birincil hala yerel diskine yazabilir; yeni
  birincil de yazar. Sistem bunu kendiliginden cozemez. Eski dokuman
  bunu kismen soyluyordu ama kod "kanitsiz terfi" kapisini acik
  birakiyordu.

**Duzeltme:**
1. Tek terfi yolu `VdbReplPromoteFenced(ABe, AFenceEvidence, AMsg)`.
   `AFenceEvidence` bos/beyaz ise terfi REDDEDILIR ve mesaj operatoru
   kanitli yola yonlendirir. Kisa imza `VdbReplPromote` korunur ama
   her zaman `AFenceEvidence=''` ile cagirip reddeder.
2. Basarili terfide onay `<db>.repl/fence.log` dosyasina **eklenir**:
   `vdb.repl.fence=1 epoch=<n> slot=<ad> at_ms=<zaman> evidence=<kanit>`.
   `evidence` ilk 400 karaktere kirpilir, kontrol karakterleri bosluga
   cevrilir; satir flush edilir. Kayit yazilamazsa terfi geri alinmaz
   (rol zaten uygulandi) ama sonuc mesaji acik `[UYARI: fencing kaydi
   yazilamadi: ...]` icerir.
3. `VdbReplStart` icinde `AIsPrimary and (S.Role = vrrStandby)` icin
   erken red: `standby dugumu START ile birincile cevrilemez; harici
   fencing onayi ile PROMOTE gerekli`. Yeni slot / `vrrNone` /
   `vrrPrimary` etkilenmez.
4. Dokuman: §3 yeniden yazildi (kanit zorunlu, `fence.log`, bunun bir
   operator beyani oldugu, kriptografik fencing/lease/quorum olmadigi),
   §3.1 zorunlu operator proseduru, §3.2 split-brain kabul testi, §10.1
   yedek listesine `fence.log` eklendi, bayat "98 kontrol" sayisi
   guncellendi.

**Test (grup T, 9 kontrol):**
| Kontrol | Ne kanitlar |
|---|---|
| t1 | Kanitsiz `VdbReplPromote` reddedilir, mesajda `fencing` var |
| t2 | Bos/beyaz kanit reddedilir |
| t3 | Gercek kanitla `VdbReplPromoteFenced` basarili |
| t4 | Terfi sonrasi yeni birincil yazar |
| t5 | `<db>.repl/fence.log` var; `evidence=`, `epoch=`, kanit metni icinde |
| t6 | **Eski birincil hala yazar** (epoch onu durdurmaz; durust sinir) |
| t7 | Iki slot da `vrrPrimary`; yeni devir daha yuksek (kendiliginden iyilesme yok) |
| t8 | `START` ile standby→primary reddedilir, mesajda `PROMOTE` |
| t9 | Red sonrasi rol `vrrStandby` kalir |

f8 guncellendi: `f8_fencingsiz_promote_reddedildi` (yeni) + `f8_promote`
kanitli cagri ile. f9 degismedi.

**Kanit:**
| Kosu | Sonuc | Log |
|---|---|---|
| Windows yesil | 268 PASS, 0 FAIL | `build/s9/sk19_11_green` |
| Windows kirmizi | 259 PASS, 9 FAIL (f8 x3, t1,t2,t3,t5,t8,t9) | `build/s9/sk19_11_red` |
| Windows yesil 2 (restore sonrasi) | 268 PASS, 0 FAIL | `build/s9/sk19_11_green2` |
| Linux yesil (fpc 3.2.2) | 270 PASS, 0 FAIL | `build/s9/sk19_11_linux_green.txt` |
| Linux kirmizi | 261 PASS, 9 FAIL (birebir ayni) | `build/s9/sk19_11_linux_red.txt` |
| Linux yesil 2 (restore sonrasi) | 270 PASS, 0 FAIL | `build/s9/sk19_11_linux_green2.txt` |
| Hedefli kapilar | 11/11 PASS | `build/s9/r62_gates.log` |
| Regresyon kapilari | 9/9 PASS (repl_v3 268, sql_features 90) | `build/s9/r62_reg.log` |

Kirmizi varyant: guncel `VDbReplV3.pas`te YALNIZ SK19-11 davranisi eski
haline getirildi (kanit kapisi ve `fence.log` yazimi devre disi, START
guard'i devre disi; `VdbReplPromote` eski gibi terfi eder). SK19-09/10
duzeltmeleri yerinde kalir. Tipik FAIL'ler: `FAIL
f8_fencingsiz_promote_reddedildi - terfi tamam (slot: s1, devir: 1)`,
`FAIL t1_fencingsiz_promote_reddedildi - ...`, `FAIL t5_fencing_kaydi -
...fence.log`, `FAIL t8_start_ile_terfi_reddedildi - PRIMARY replikasyon
basladi ...`. t3 t2'nin ardindan rol degistigi icin kademeli FAIL olur;
t4/t6/t7 her iki surumde de PASS kalir (durust sinir kontrolu). Fixed
dosya geri yuklendi; `fc /b` temiz.

**Kalan sinir**
- `fence.log` kaniti **operator beyanidir**; yazilim eski birincilin
  gercekten oldugunu dogrulamaz. Kriptografik fencing token, lease,
  quorum veya uzak kilit servisi yoktur.
- Otomatik failover/HA yoktur ve bu bulguyla **eklenmedi**; terfi hala
  elle ve kanitlidir.
- Epoch hala yalniz eski devirli tasima gruplarini reddeder; eski
  birincilin yerel yazmasi ancak disal mudahale (kapatma/ag kesme) ile
  durur. Grup T bunu acikca gosterir (t6/t7).
- Geri donus (eski birincili yeniden katma) icin otomatik rollback/rejoin
  yoktur; operator slotu elle temizlemelidir (§3.1).
- `fence.log` yazimi basarisiz olsa bile terfi geri alinmaz; uyari
  verilir. Bu bilincli: yarim kalmis rol degisikligini geri almak daha
  risklidir.

**Guven:** yuksek (iki platformda kirmizi→yesil; 11+9 kapi yesil;
split-brain siniri testle ve dokumanla ayni sekilde anlatiliyor)

---

### 14.31 SK19-12 - `TVdbPageWal.Recover` sayfa dedup'i O(N^2) idi (ORTA) - DUZELTILDI

**Durum:** DUZELTILDI (iki platformda kirmizi→yesil; hedefli ve regresyon kapilari yesil)

**Dosya/satir**
- `VDbPageWal.pas`: `Recover` (~satir 1380-1580), yeni
  `TPendingIndex`/`PendingIndexFind`/`PendingIndexGrow`/`PendingIndexRawPut`/
  `PendingAddTo` (~satir 360-470), test kancalari `VdbWalDebugDedupProbes`
  ve `VdbWalDebugIndexFault` (~satir 350-356).
- `tests/wal_recover_scale/wal_recover_scale.lpr` (yeni, bagimsiz hedef).
- `build/s9/sk19_wal_run.sh`, `build/s9/linux_wal_scale.sh` (kosucular).

**Mekanizma ve etki (once)**
`Recover` kayitlari tararken `pending`, commit sinirinda bunlari `applied`
dizisine tasiyordu. Yerel `AddTo` her eklemede diziyi bastan sona tarayip
ayni `PageNo`'yu ariyordu (tekillik), ayrica kapasite `n + 64` ile
buyuyordu. Iki maliyet de sayfa sayisiyla karesel:
- dedup aramasi: applied'a N benzersiz sayfa eklenirken ~N^2/2 karsilastirma;
- dizi buyumesi: her +64 adiminda tum dizi kopyalanir.

Olcum (enjekte kancayla, davranis eski): 10K sayfada 52.490.000
karsilastirma / 790 ms, 100K sayfada 5.024.900.000 karsilastirma /
71.266 ms (Windows). Linux'ta 100K: 275.308 ms. Bellek zaten sayfa
imajlarindan geliyordu (~400 MB / 100K).

**Duzeltme**
- `PageNo -> dizi indeksi` acik adresleme hash tablosu (`Cap` 2'nin
  kuvveti, `Idx < 0` bos yuva; anahtar 0 = meta sayfa da gecerli oldugu
  icin ayri dolu isareti sart). Hash `(no * 2654435761) and (Cap-1)`,
  yuk %75'te ikiye katlanir ve yeniden dagitilir (P-71 buffer hash'iyle
  ayni desen).
- `PendingAddTo`: hash'te varsa imaj YERINDE guncellenir (son imaj
  kazanir), yoksa sayfa dizi SONUNA eklenir. Boylece uygulama sirasi
  (ilk gorulme sirasi, meta sayfa en sona) degismez; hash yalniz aramayi
  hizlandirir.
- Dizi buyumesi geometrik (`64`, sonra `n*2`); icerik/sira ayni.
- Commit sinirinda `pendingCount := 0` ile birlikte
  `PendingIndexClear(pendingIdx)` cagrilir; aksi halde eski indeksler
  yanlis yuvayi gosterirdi.
- Bellek ayirma hatasi: `PendingIndexGrow` basarisiz olursa istisna
  yukari cikar. `Apply` dongusu taramadan SONRA oldugu icin kurtarma
  hicbir sayfa uygulamadan durur (atomik); hata giderilince ayni WAL
  bastan kurtarilabilir. Kanca uretimde kapali (`Boolean = False`).

**Test (grup yok; ayri hedef `wal_recover_scale`, 27 kontrol)**
| Kontrol | Ne kanitlar |
|---|---|
| w1_10k (7) | 10K benzersiz sayfa: kurtarma, frames, torn-degil, sayi, sira, tam icerik, dedup-probes <= 40*N |
| w2_100k (7) | ayni set 100K sayfada |
| w3 (5) | ayni 3 sayfa 4000 kez yazilir: 3 kayit, sira 1,2,3, son imaj marker'i, frames=3 |
| w4 (3) | rastgele sirada 2000 sayfa havuzundan 2000 frame: bagimsiz dogrusal referansla birebir esitlik |
| w5 (5) | indeks ayirma hatasi: `EOutOfMemory`, uygulanan sayfa 0, hata sonrasi tekrar kurtarma 500 sayfa artan sirada |

Probes sayaci eski varyantta karsilastirma basina, yeni varyantta hash
yuva yoklamasi basina artar; esik (40*N) makine hizindan bagimsiz,
O(N) ile O(N^2) arasindaki farki olcer.

**Kanit:**
| Kosu | Sonuc | Log |
|---|---|---|
| Windows kirmizi | 25 PASS, 2 FAIL (w1/w2 dedup-probes) | `build/s9/sk19_12_red` |
| Windows yesil | 27 PASS, 0 FAIL | `build/s9/sk19_12_green` |
| Windows yesil 2 (restore sonrasi) | 27 PASS, 0 FAIL | `build/s9/sk19_12_green2` |
| Linux kirmizi (fpc 3.2.2) | 25 PASS, 2 FAIL (birebir ayni) | `build/s9/sk19_12_linux_red.txt` |
| Linux yesil | 27 PASS, 0 FAIL | `build/s9/sk19_12_linux_green.txt` |
| Linux yesil 2 (restore sonrasi) | 27 PASS, 0 FAIL | `build/s9/sk19_12_linux_green2.txt` |
| Hedefli kapilar | 11/11 PASS | `build/s9/r62_gates.log` |
| Regresyon kapilari | 9/9 PASS (repl_v3 268, sql_features 90) | `build/s9/r62_reg.log` |

Olcum ozeti (probes / sure):
| Kosu | 10K | 100K |
|---|---|---|
| Eski (kirmizi) | 52.490.000 / 790 ms | 5.024.900.000 / 71.266 ms |
| Yeni (yesil, Windows) | 51.514 / 137 ms | 595.830 / 1.248 ms |
| Yeni (yesil, Linux) | 51.514 / 209 ms | 595.830 / 2.309 ms |

Kirmizi varyant: `build/s9/sk19_12_red_VDbPageWal.pas` = eski kaynak +
yalniz iki test kancasi (probes sayaci ve OOM firlatma); davranis eskisi
gibi. Duzeltilmis dosya `build/s9/sk19_12_fixed_VDbPageWal.pas` geri
yuklendi; `fc /b` temiz. Test dosyasi kirmizi kosuda da ayniydi.

**Kalan sinir**
- Hash isareti dizi kapasitesini 2x buyutur; 100K sayfada indeks ~1 MB
  ek bellek kullanir (sayfa imajlarinin yaninda ihmal edilebilir).
- Probes/OOM kancalari yalniz test icindir; uretimde sifir/kapali.
- Olcum esik olarak yalniz karsilastirma sayisini dogrular; mutlak sure
  icin CI'da makineye bagli bir esik konmadi (yanlis kirilma uretirdi).
- Davranis esitligi testle (sira, son imaj, rastgele sira, tekrar
  kurtarma) ve regresyon kapilariyla dogrulandi; disk bicimi degismedi.
- Kapasite buyumesi sonrasinda `pending`/`applied` dizileri kucultulmez;
  bu eski davranisla aynidir.

**Guven:** yuksek (iki platformda kirmizi→yesil; karsilastirma sayisi
O(N^2)'den O(N)'e indi; 11+9 kapi yesil)

### 14.32 SK15-01 - `REFRESH MATERIALIZED VIEW CONCURRENTLY` sessizce bloklayan davranisa dusuyordu (ORTA) - DUZELTILDI

**Durum:** DUZELTILDI (iki platformda kirmizi→yesil; hedefli ve regresyon kapilari yesil)

**Dosya/satir**
- `VDbParser.pas:4448-4452` - `ParseRefreshMaterializedView` `CONCURRENTLY` bayragini ayristirir.
- `VDbAst.pas:692` - `TSqlRefreshMaterializedViewStmt.Concurrently: Boolean`.
- `VDbExecutor.pas` - `TVSqlExecutor.ExecRefreshMaterializedView` (~23345) basinda yeni fail-closed guard.
- `tests/sql_features/sql_features.lpr` - yeni `CaseMaterializedView` (SF15a…, 13 kontrol).

**Mekanizma ve etki (once)**
Parser bayragi kabul ediyor, AST'ye yaziyordu; ancak executor `Stmt.Concurrently`
alanini hic okumuyordu. Yol her durumda `FT.ResetMaterializedView` + satirlari
yeniden ekleme ile calisiyordu; yani view yenileme sirasinda BLOKLAYAN tam
yeniden yazma yapiliyordu. Kullaniciya "eszamanli yenilendi" izlenimi veren
komut, gercekte eszamanli olmayan bir islem yapiyordu. `TVTableDb.RefreshMaterializedView`
(`VDbTable.pas:15205-15214`) yalniz `MarkSchema` yapar ve executor tarafindan
cagrilmiyordu; gercek eszamanli (eski okuyuculari bloklamayan) yenileme altyapisi yok.

Etki: davranis yanlisti ama veri bozulmuyordu; asil sorun "soz verilen ile
yapilanin farkli olmasi" (sessiz yalan). Bu, V3 sertlestirme kuralina aykiri.

**Duzeltme**
`ExecRefreshMaterializedView` basina, `MaterializedViewExists` denetiminden once:

```pascal
if Stmt.Concurrently then
  raise EVDbException.Create(ecUnsupported,
    'REFRESH MATERIALIZED VIEW CONCURRENTLY desteklenmiyor: ' +
    'eszamanli yenileme yok; CONCURRENTLY olmadan calistirin');
```

- Fail-closed: istek reddedilir, hicbir katalog/satir degismez.
- `CONCURRENTLY` olmadan normal `REFRESH` davranisi aynen korunur (regresyon yok).
- Sozdizimi kaldirilmadi: parser/AST ayni kalir, hata yurutme asamasinda ve
  nedeni acikca soyler. Gelecekte gercek eszamanli yenileme eklenirse yalniz
  bu guard kaldirilir.
- `ecUnsupported` (`VDbErr.pas:56`, esleme `:138`) mevcut hata kodu; yeni kod
  eklenmedi.

**Test (SF15a…, 13 kontrol)**
| Kontrol | Ne kanitlar |
|---|---|
| SF15a/b | `CREATE MATERIALIZED VIEW mv AS SELECT id, v FROM src` sonrasi COUNT=3, id=2 -> 'b' |
| SF15c | kaynak tabloya satir eklendiginde MV HALA 3 (gercekten materyalize) |
| SF15d | `REFRESH MATERIALIZED VIEW mv` sonrasi COUNT=4 (yenileme calisiyor) |
| SF15e/f | `REFRESH ... CONCURRENTLY mv` BASARISIZ ve hata metni 'CONCURRENTLY' + 'desteklenmiyor' iceriyor |
| SF15g | CONCURRENTLY reddinden sonra veri HALA 4 (red yan etkisiz) |
| SF15h | yeniden acilis sonrasi MV kalici ve 4 satir |
| SF15i/j | `DROP MATERIALIZED VIEW mv` sonrasi yok; yeniden acilis sonrasi da yok |
| digerleri | yardimci dogrulamalar (satir sayisi/alan degerleri) |

**Kanit:**
| Kosu | Sonuc | Log |
|---|---|---|
| Windows kirmizi (duzeltme oncesi) | 101 PASS, 2 FAIL (SF15e/SF15f) | `build/s9/sqlf` kosusu |
| Windows yesil | 103 PASS, 0 FAIL | `build/s9/sqlf` kosusu |
| Windows yesil 2 (restore sonrasi) | 103 PASS, 0 FAIL | `build/s9/sqlf` kosusu |
| Linux kirmizi (fpc 3.2.2) | 101 PASS, 2 FAIL (birebir ayni) | `/tmp/vdb_sqlf_skill15_mv_red_Fj9HL3` |
| Linux yesil | 103 PASS, 0 FAIL | `/tmp/vdb_sqlf_skill15_mv_Db3fDi` |
| Linux yesil 2 (restore sonrasi) | 103 PASS, 0 FAIL | `/tmp/vdb_sqlf_skill15_mv_green2_vqTXac` |
| Hedefli kapilar (taze WORK) | 11/11 PASS | `build/s9/skill15_gates.log` |
| Regresyon kapilari (taze WORK) | 9/9 PASS (repl_v3 268, sql_features 103) | `build/s9/skill15_reg.log` |

Kirmizi varyant: `build/s9/skill15_fixed_VDbExecutor.pas` kopyasi uzerinde guard
`if False and Stmt.Concurrently then` yapildi (RED VARYANTI yorumuyla); duzeltilmis
dosya `copy /y` ile geri yuklendi, `fc /b` temiz.

**Kalan sinir**
- Gercek eszamanli yenileme (eski okuyuculari bloklamayan) YOK; bu duzeltme
  yalniz yanlis sozu kaldirir, ozelligi eklemez.
- Istek uzerine gercek `CONCURRENTLY` ayri bir is: gecici tablo + atomik takas
  veya delta uygulama + eski okuyucu yasam dongusu gerekir.
- SQL sozdizimi hala `CONCURRENTLY` kabul eder (parser), hata yurutmede ve
  nedeni acik; sozdizimsel reddetme secilmedi cunku gelecekteki uygulamayi
  kilitlememek tercih edildi.

**Guven:** yuksek (iki platformda kirmizi→yesil; negatif kontrol veri
degismedigini ve hata nedenini dogruluyor; 11+9 kapi yesil)

### 14.33 SK15-02 - Vector/HNSW, paralel, tracing ve time-travel davranisi test edilmemis (kanit zinciri kopuk) (ORTA) - TEST EKLENDI

**Durum:** TEST EKLENDI (iki platformda kirmizi→yesil: 80 PASS / 9 FAIL -> 89 PASS / 0 FAIL)

**Dosya/satir**
- `tests/skill15_evidence/skill15_evidence.lpr` - YENI bagimsiz kanit programi (SE1…SE5).
- Kapsanan kaynak: `VDbVector.pas` (`VDbVectorDistance/Metric/Parse`, `TVdbVectorIndex`),
  `VDbExecutor.pas` (`VECTOR_DIM/NORM/DISTANCE` ~4183-4230, `TryVectorNarrow` ~17381,
  `BuildAsOfRows` ~13899), `VDbParallel.pas` (`VdbParallelForChunked` ~410,
  `GetParallelPlanText`), `VDbTrace.pas` (JSON ~242, OTLP ~283-296,
  `VdbParseOtlpEndpoint`), `VDbTimeTravel.pas` (`ParseSnapshotSpec`, `HistoryCount`,
  `ExecSnapshot`), `VDbBackendV3.pas` (`ScanAllAt` ~4031).

**Mekanizma ve etki (once)**
Bu bes alt sistem SKILL15 denetiminde kodda ve SQL yuzyeyinde bulundu (Parser -> AST ->
Executor -> Storage zinciri tamam) ama zincirin son halkasi - patronu gercek sonucla
olcen test - hicbir kapida yoktu. "Uygulandi" demek ile "calisiyor" demek arasindaki
fark bu bes alanda kanitsizdi: HNSW'nin gercekten dogru komsulari dondurup dondurmedigi,
paralel parcalamanin satir kaybetmedigi/ustuste bindirmedigi, span agacinin ve OTLP
govdesinin gecerli oldugu, `AS OF SEQUENCE`'in gecmisi gercekten geri getirdigi
olculmuyordu. Bir regresyon sessizce gecerdi.

**Kapsam (89 kontrol)**
| Vaka | Kontrol | Ne kanitlar |
|---|---|---|
| SE1 `VDbVector` | 25 | l2/euclidean=5, l1/manhattan=7, cosine dik=1/kendisi=0; metrik normalizasyonu (''/L2 -> l2, cosine/COS -> cosine, `dot` -> '' bilincli, bilinmeyen -> ''); NaN yollari (boyut uyusmazligi, bilinmeyen metrik, nil); `VDbVectorParse` iyi/bozuk/bos; HNSW 600 vektor (`Dim/Metric/Count=600`, kayitli vektorle arama -> kendisi, mesafe 0, 20 sorgu x K=10: mesafeler artan + gercek uzaklikla birebir 200/200) |
| SE2 VECTOR SQL (v3) | 7 | `VECTOR(3)` kolonu, `VECTOR_DIM=3`, `VECTOR_NORM('[3,4,0]')=5`, `ORDER BY VECTOR_DISTANCE(e,'[1,0,0]') LIMIT 2` -> 1,3; `l1` metrik parametresi id=2 -> 2; yanlis boyut `'[1,2]'` reddi (`'VECTOR(3) bekleniyor: e'`) ve satir sayisinin korunmasi; 520 satirla HNSW yolu (ANN_MIN_ROWS=512) ilk=1 |
| SE3 `VDbParallel` | 18 | havuz kapali/acik, `ParallelWorkerCount=4`, 0..999 kareler toplami seri ile birebir, 8 parca her biri tam bir kez, `VdbParallelStats` (Submitted/Executed/Workers), kucuk aralik 5..14/3 parca toplam + parcalar birer kez, nil gorev reddi, isci hatasinin cagirana yukseltilmesi, `GetParallelPlanText` esik alti degismez / ustunde `Parallel ... (workers=4)`, kapatma sonrasi kapali + seri esdeger |
| SE4 `VDbTrace` | 20 | kapaliyken nil ve `[]`; root+child+attr; JSON 2 span + adlar + ozellikler; OTLP `resourceSpans`/`scopeSpans`/`service.name=vdb`/2 span; kok span `parentSpanId` TASIMAZ (tam 1); 12 ozellikte cokme yok; `Clear`; kapatma bayragi; `VdbParseOtlpEndpoint` (varsayilan 127.0.0.1:4318 `/v1/traces`, `http://collector:1234/x/y`, https red, port 0 red) |
| SE5 TimeTravel | 19 | `ParseSnapshotSpec` SEQUENCE/VERSION/TIMESTAMP/yok/bozuk; **KV (v2) olculen sinir**: tablo yazimi WAL uretmez -> `HistoryCount=0`, `AS OF SEQUENCE` fail-closed ('WAL gecmisi yok'), red sonrasi guncel okuma calisir; snapshot aktifken `ExecSnapshot` fail-closed ('TimeTravel ... calistirilamaz'), kapaninca SQL calisir; **v3 gercek WAL**: commit sayisi artar, guncel 'new', `AS OF SEQUENCE c1` -> 'old', silme sonrasi guncel 0 iken AS OF silinmis satiri 'old' gosterir |

**Kirmizi kanit (5 kasitli mutasyon)**
| Mutasyon (dosya) | Bozulan | Dusen kontrol | Windows | Linux |
|---|---|---|---|---|
| `VDbVector.pas` `VDbVectorMetric`: l1/manhattan -> `'l2'` | l1 metrigi yok sayilir | `SE1 l1 mesafesi 7` (5,000000), `SE1 l1 kisa ad` | FAIL | FAIL |
| `VDbExecutor.pas` ~4197 `VECTOR_DIM` -> `Length(va)+1` | boyut fonksiyonu yanlis | `SE2 VECTOR_DIM=3` (4) | FAIL | FAIL |
| `VDbParallel.pas` ~423 `chunks := 1` | parcalama kapanir | `SE3 her parca tam bir kez`, `SE3 kucuk aralik parcalari bir kez`, `SE3 isci hatasi cagirana yukseltilir` | FAIL | FAIL |
| `VDbTrace.pas` ~285 `if rec.ParentID <> ''` -> `if True` | kok span'a da parentSpanId | `SE4 OTLP kok parentSpanId yok` (2) | FAIL | FAIL |
| `VDbBackendV3.pas` ~4056 `n := Sequence` -> `n := total` | istenen an yok sayilir | `SE5 v3 AS OF SEQUENCE eski deger` (new), `SE5 v3 AS OF silinmis satiri gosterir` (`<yok>`) | FAIL | FAIL |

Sonuc (mutasyonlu): **80 PASS / 9 FAIL** — Windows ve Linux'ta birebir ayni 9 kontrol.
Mutasyonlar `copy /y build\s9\sk15red_*.pas` ile geri yuklendi; 5/5 dosya `fc /b`
"no differences encountered".

**Yesil kanit (restore sonrasi, commit edilen test dosyasiyla)**
| Kosu | Sonuc | Log |
|---|---|---|
| Windows (fpc 3.2.4, Delphi modu) | BUILD=0, RUN=0, **89 PASS / 0 FAIL** | `build/s9/ev/run.log` |
| Linux (fpc 3.2.2, ObjFPC) | BUILD=0, RUN=0, **89 PASS / 0 FAIL** | `/tmp/vdb_skill15_ev_ev_green3_fqlwLq` |
| Linux (onceki yesil, ayni sayilar) | 89 / 0 | `/tmp/vdb_skill15_ev_ev_green_ilr5yM` |

Test yaziminda ogrenilenler (testin kendisi de kanit gibi calisir): `Fmt` NaN/Inf'te
`EInvalidOp` firlatir -> NaN/Inf korumasi eklendi; `Chk`'in ayrinti ifadesi kosul False
iken de degerlendirilir -> bos sonuc kumesinde `Rows[0][0]` AV verirdi, `Cell0`/`RowTxt`
yardimcilari eklendi. Bunlar testin kendisini saglamlastirir, kontrol gevsetmez.

**Olculen sinirlar (gizlenmiyor)**
- **v2 KV yolu tablo yaziminda WAL uretmez** (`VDbTable.pas:9127`) -> KV uzerinde
  `HistoryCount=0` ve `AS OF SEQUENCE` fail-closed'dir. Time-travel/HISTORY yalniz v3
  sayfa motorunda gercek gecmis sunar. Bu bir hata degil, mimari sinir; test bunu
  "sessiz yanlis cevap vermiyor" seklinde dogrular.
- **HNSW esigi `ANN_MIN_ROWS=512`**: 512 ve altinda tam tarama (kesin) yolu kullanilir;
  HNSW yalniz 520 satirla tetiklendi. Kucuk tabloda ANN'e gerek olmadigi tasarim karari.
- **Ag testi yok**: `VDbTraceExportOTLP` gercek HTTP POST'u test edilmedi; yalniz govde
  (JSON/OTLP) ve endpoint ayristirma kaplandi. Ag cagrisi senkron ve istege bagli oldugu
  icin testte gercek soket disariya bagimlilik yaratirdi.
- **Recall esigi yerine birebir mesafe**: HNSW sonucunun gercek uzaklikla birebir
  eslestigi 200/200 olculuyor (K=10, 20 sorgu); "recall >= %80" gibi kaygan bir esik
  kullanilmadi.

**Kapi listesine eklenmedi (gerekce)**
Bu suite hedefli (11) veya regresyon (9) kapi setine EKLENMEDI: kapi sayilari sabit
tutuluyor ve yeni bir suite bu sayiyi degistirirdi. Suite bagimsiz kosulabilir
(`tests/skill15_evidence/`); kalici kapiya alinmasi ayri bir karar ve sayi guncellemesi
gerektirir (oneri: hedefli kapilara 12. giris olarak, ~15 sn).

**Guven:** yuksek (iki platformda mutasyonla kirmizi 80/9, restore sonrasi yesil 89/0,
dusen kontroller mutasyonla birebir eslesiyor; olculen sinirlar acikca yazildi)

### 14.34 SK15-03 - "Maliyet tabanli plan secimi yok" iddiasi kismen yanlis; CBO var ve olculdu, gercek eksik JOIN sirasi (ORTA) - OLCULDU + DOKUMANTE EDILDI

**Durum:** OLCULDU (SE6, 28 kontrol) + durum duzeltildi. Kod degisikligi YAPILMADI:
yurutmedeki indeks/tam-tarama secimi zaten maliyet tabanli; tek gercek eksik (JOIN
yurutme sirasi) davranis degistiren buyuk ve riskli bir is oldugu icin ayri karara birakildi.

**Dosya/satir**
- `VDbCost.pas` - saf maliyet modeli (217 satir): `VdbSeqScanCost`, `VdbIndexScanCost`,
  `VdbIndexIsSelective` (satir 118-127, TEK karar noktasi), `VdbChooseScan`,
  `VdbChooseScanForRows`, `VdbEstimateEqRows`, `VdbJoinOuterFirst`, `VdbFormatCost`.
  Sabitler: `VDB_C_SEQ_ROW=1.0`, `VDB_C_IDX_PROBE=1.0`, `VDB_C_IDX_FETCH=4.0`,
  `VDB_C_IDX_ONLY=0.2`.
- `VDbExecutor.pas:6501-6517` - **gercek yurutme karari**: `NarrowRows` icinde, tablo
  istatistigi varsa MCV/kapsama hesabiyla `VdbIndexIsSelective` cagrilir; secici degilse
  `Exit` -> cagiran tam tarama yapar.
- `VDbExecutor.pas:24278`, `24621`, `24680-24727` - `ExecExplain`: ayni karar
  fonksiyonlariyla plan metni + `(cost=... rows=...)`.

**Mekanizma ve etki (once)**
SKILL15 denetimi "maliyet tabanli plan secimi yok" diyordu. Bu **kismen yanlisti**:
CBO hem plan metninde hem gercek satir seciminde vardi. Eksik olan, bu davranisin
hicbir kapida olculmemesiydi - yani "var" iddiasi kanitsizdi ve bir regresyon
(maliyet karsilastirmasinin ters cevrilmesi) sessizce gecebilirdi.

**Kapsam (SE6, 28 kontrol)**
| Grup | Kontrol | Ne kanitlar |
|---|---|---|
| Model (11) | 11 | `VdbSeqScanCost(1000)=1000`; `VdbIndexScanCost(1000,1,False)=6`; `(1000,100,True)=121`; `VdbIndexIsSelective(1000,1)=True`, `(1000,900)=False`; `VdbEstimateEqRows(1000,10,0)=100`, `(1000,0,0)=4` (rows/(rows/4)); `VdbJoinOuterFirst(5,9)=True`, `(9,5)=False`; `VdbChooseScanForRows(1000,1000)=SeqScan`, `(1000,1)=IndexOnly`, indekssiz=SeqScan |
| Gercek yurutme (17) | 17 | v3 tablo, 1000 satir (`v = i mod 10`), `CREATE INDEX ix_c_v`; **istatistiksiz** EXPLAIN `cost=` yazmaz (olculen sinir); `ANALYZE c`; secici olmayan `v >= 0` -> `Seq Scan on c` + `rows=1000`; secici `v = 5` -> `Index Only Scan` + `ix_c_v`; PK esitligi -> `c_pkey`; `EXPLAIN ANALYZE`: Seq Scan `Actual Rows: 1000`, Index Only `Actual Rows: 100`; sonuc kumeleri 1000/100 satir (CBO yanlis cevap uretmiyor); JOIN plani `Nested Loop Join` ve iki taraf da `Seq Scan` (olculen sinir) |

**Kirmizi kanit (tek karar noktasi mutasyonu)**
| Mutasyon | Bozulan | Dusen kontrol | Windows | Linux |
|---|---|---|---|---|
| `VDbCost.pas:123` `VdbIndexIsSelective` -> `if False and (...)` (indeks hic secilmez) | maliyet karsilastirmasi devre disi | `SE6 1/1000 secici -> indeks secilir`, `SE6 az satir -> Index-Only secilir`, `SE6 ANALYZE sonrasi secici esitlik -> Index Only Scan`, `SE6 secici planda indeks adi`, `SE6 yurutulen plan Index Only Scan` | 112/5 | 112/5 |

Dikkat: `SE6 yurutulen index plani gercek 100 satir` mutasyonda **PASS kaldi** - CBO
yalniz plani degistirdi, sonuc kumesini bozmadi. Bu beklenen davranistir ve kanitin
"dogruluk degil plan secimi" olctugunu gosterir (kontrol gevsetilmedi).

**Yesil kanit (restore sonrasi)**
| Kosu | Sonuc | Log |
|---|---|---|
| Windows (fpc 3.2.4) | BUILD=0, RUN=0, **117 PASS / 0 FAIL** | `build/s9/ev/run.log` |
| Linux (fpc 3.2.2) | BUILD=0, RUN=0, **117 PASS / 0 FAIL** | `/tmp/vdb_skill15_ev_ev_cbo_green_5FOWwu` |

Mutasyon `copy /y` + `fc /b` ile geri alindi ("no differences encountered").

**Olculen sinirlar (gizlenmiyor)**
- **Istatistik yoksa maliyet karari yok**: `ANALYZE` oncesi EXPLAIN `cost=` yazmaz ve
  indeks kosulsuz kullanilir (olculdu: `Index Only Scan ... on c` maliyetsiz).
  Savunulabilir bir varsayilan; ama "her zaman CBO var" denemez.
- `TryIndexCount` (`COUNT(*)`) ve `TryIndexOrder` (ORDER BY + LIMIT) yolu maliyete
  bakmaz. Bunlar zaten indeksle kazanc saglamaya calisan ozel yollar; maliyetle
  reddetmek ters etki yapardi - tasarim geregi dogru.
- **JOIN yurutme sirasi maliyet tabanli DEGIL**: `VdbJoinOuterFirst` yalniz EXPLAIN
  metninde (24621) kullanilir; gercek nested-loop dis/ic tablo secimini degistirmez
  (olculdu: iki taraf da `Seq Scan`). Gercekten kapatilacak fark budur ve yurutme
  yolunu yeniden duzenlemek gerektirir (veri kaybi riski olan bir alan).

**Neden yurutme sirasi yazilmadi**
JOIN sirasini maliyete baglamak, satir uretimini dolasan yurutme yolunu yeniden
duzenlemeyi gerektirir; VDB'de veri kaybi riski kabul edilmiyor ve bu degisiklik
mevcut 9 regresyon kapisinin tamamini etkiler. Kanit olmadan boyle bir yeniden yazim
yapmak, tam da SKILL15'in "guvenilir olmayan iyilestirme" dedigi sey olurdu. Karar
kullaniciya birakildi (ayri is, ~gunler).

**Guven:** yuksek (mutasyonla kirmizi 112/5 iki platformda birebir ayni, restore
sonrasi yesil 117/0; iddia olculen kanitla duzeltildi, sinirlar acikca yazildi)

### 14.35 SK15-04 - G4 (job/schedule) ve G5 (event/pub-sub) gercekten YOK; once executor'un serilestirme noktasi gerekiyor (ORTA) - KAPSAM OLCULDU, UYGULANMADI

**Durum:** DOGRULANDI (yok) + engelleyici bulgu olculdu. Ozellik YAZILMADI: bilincli karar,
gerekce asagida. Uygulama icin kullanici onayi gerekiyor (buyuk ve riskli is).

**Dosya/satir (kanit)**
- Depo genelinde `LISTEN`/`NOTIFY`/`PUBLISH`/`CREATE JOB`/`SCHEDULE` icin Parser, AST,
  Executor veya Storage tarafinda **tek bir eslesme yok**; tek `LISTEN` gecisi
  `VDbAst.pas:1538`'de AST dugumunun serbest birakilmasiyla ilgili bir yorumdur
  (SQL anahtar sozcugu degil).
- Yeniden kullanilabilir mevcut altyapi (hepsi arka plan is parcacigi deseni):
  `VDbBackendV3.pas:202` `TVdbCheckpointThread` (RTL olayi + 500 ms yoklama, backend'den
  ONCE sonlandirilir), `VDbCdc.pas:73` `TVDbCdcThread` (WAL okuyucu), `VDbSqlServer.pas:68/86`
  oturum/kabul parcaciklari, `VDbParallel.pas:128` isci havuzu.

**Engelleyici bulgu (asil neden yazilmadi)**
Gercek bir `CREATE JOB ... AS <SQL>` ancak SQL'i arka plan parcacigindan calistirir.
Olculdu: **`VDbSql.pas` ve `VDbExecutor.pas` icinde hicbir kilit yok** —
`TCriticalSection`/`FLock.Enter` eslesmesi sifir. Kilitler yalnizca alt katmanlarda
(`VDbTable.pas:490-498` indeks/conc defter, `:609` satir kilidi, sayfa motoru, WAL,
paralel havuz). Yani calisan bir sorgunun deyim durumu (imlec, gecici sonuc, parametre,
plan onbellegi) korumasizdir; ikinci bir parcaciktan `TVSql.Exec` cagirmak, tam da
review defterinde tekrar tekrar duzeltilen sinifta bir yaris uretir.

**Neden bu haliyle yazilmadi**
- Yaris riski tasiyan yeni bir arka plan yurutme yolu eklemek, VDB'nin "veri kaybi
  riskini kabul etmez" kuraliyla ve "hata yutma / yarisi Sleep ile gizleme yasak"
  kuraliyla celisir.
- Dogru sira: (1) executor'a tek bir komut serilestirme noktasi (global komut kilidi ya
  da tek tuketicili komut kuyrugu), (2) kalici is tablosu (`jobs`: id, sql, next_run,
  state, last_error) + `SHOW JOBS`, (3) yalniz o kuyruktan calisan zamanlayici parcacik.
  G5 (pub/sub) bundan SONRA gelir: `NOTIFY` teslimati oturum/aktarim katmanina
  (`VDbSqlServer`/`VDbPgWire`) bagli durum ister; ayni komut kuyrugu olmadan yaris
  yuzeyi daha da buyur.

**Daha kucuk, guvenli ilk dilim (oneri)**
Zamanlayiciyi kullanici SQL'inden ayirmak: `jobs` tablosu + zamanlayici parcacik yalniz
**bakim komutlarini** (`ANALYZE`, `VACUUM`, `REINDEX`, checkpoint, `BACKUP`) calistirsin.
Bunlar zaten motorun kendi kilitleri altinda calisan islemlerdir ve executor'un
korunmasiz deyim durumunu paylasmaz. Boylece G4'un gorunur yarisi (zamanlanmis bakim +
`SHOW JOBS` + hata gecmisi) dusuk riskle teslim edilebilir; kullanici SQL'i zamanlama
ikinci adim olarak komut kuyruguna baglanir.

**Guven:** yuksek (yoklugu grep ile, engelleyici bulgu kilit aramasiyla dogrulandi;
iki platformda uygulanacak bir degisiklik olmadigi icin kirmizi/yesil kanit yok —
bu bir kod degisikligi degil, kapsam olcumudur)

### 14.36 SK15-05 - G4'un guvenli ilk dilimi: bakim zamanlayicisi (jobs + SHOW JOBS) (ORTA) - UYGULANDI

**Durum:** UYGULANDI (iki platformda kirmizi→yesil: 157 PASS / 15 FAIL -> 172 PASS / 0 FAIL)

**Neden arka plan parcacigi YOK.** §14.35'te olculdu: `VDbSql.pas`/`VDbExecutor.pas`
icinde hicbir kilit yok; arka plan parcacigindan `TVSql.Exec` cagirmak yaris uretir.
Bir zamanlayici parcacigi bu yarisi "Sleep ile gizleme" ya da yarisi yeniden ucretmek
anlamina gelirdi. Bunun yerine **isbirlikli (cooperative)** tasarim secildi: kalici is
defteri + SQL CRUD, ve calistirmayi **host kendi thread'inden** `TVdbJobRegistry.RunDue`
ile yapar. Boylece sozlesme acik; sessiz yaris yok.

**Dosya/satir**
- `VDbJobs.pas` - YENI birim (bagimlilik yalniz SysUtils/Classes; VDbSql/VDbExecutor'a
  bagimli degil -> dongu yok). `TVdbJob`, `TVdbJobRunInfo`, `TVdbJobRunFn`,
  `VdbJobCommandAllowed`/`Keyword`/`ParseIntervalSec`/`FormatInterval`, `TVdbJobRegistry`.
- `VDbAst.pas` - `TAdminKind` + `admCreateJob/admDropJob/admAlterJob/admShowJobs`;
  `TSqlAdminStmt` icin `JobName/JobCommand/JobAction/JobIntervalSec`.
- `VDbParser.pas` - `ParseAdmin` icinde `CREATE JOB <ad> EVERY <n> <SECOND|MINUTE|HOUR>
  RUN '<komut>'`, `DROP JOB`, `ALTER JOB ... ENABLE|DISABLE`, `SHOW JOBS`; hata
  mesajina `JOBS`; ana dispatch'te `U2='JOB'` dallari.
- `VDbTable.pas` - `property Dir: string read FDir;` (defter yolu; arayuze dokunmaz).
- `VDbExecutor.pas` - `uses VDbJobs`; `ExecCreateJob/ExecDropJob/ExecAlterJob/
  ExecShowJobs` + `JobRegistryPath` (`FT.Dir + VDB_JOBS_FILE`), dispatch kayitlari.

**Komut siniri (fail-closed).** Bir is yalnizca bakim komutu calistirabilir: ANALYZE,
VACUUM, REINDEX, CHECKPOINT, BACKUP. `;` iceren cok cumleli girdi ve diger tum komutlar
reddedilir. Amac: bir "is" tanimini keyfi SQL'e donusturmeyi engellemek.

**Kalicilik.** Duz metin defter (`vdb_jobs.txt`), ilk satir `VDBJOBS 1`, sonra TAB
ayrimli 9 alan; `%`/TAB/CR/LF kacisli. Yazim `.tmp` + eski dosya `.bak` + rename;
yarim yazilmis defter birakilmaz, eski defter silinmez.

**`RunDue` sozlesmesi.** Kosucu `nil` ise fail-closed: hicbir is "calismis gibi"
gosterilmez, `LastRunUnix`/`RunCount` GUNCELLENMEZ, `-1` doner. Due kumesi ONCE
sabitlenir (bir is en fazla bir kez). Kosucu exception'i yakalanir -> fail. Basarida
hata metni birakmak fail sayilir; basarisizlikta bos metin acik bir hata metnine
cevrilir.

**Kapsam (SE7, 39 kontrol)**
| Grup | Kontrol | Ne kanitlar |
|---|---|---|
| Komut siniri (10) | 10 | ANALYZE/VACUUM/REINDEX/CHECKPOINT/BACKUP kabul; INSERT/DROP TABLE/SELECT/`;`/bos red |
| Aralik (5) | 5 | `30 SECOND=30`, `5 minute=300`, `2 HOUR=7200`, `90=90`, `abc` red |
| Defter (7) | 7 | bos defter; ekle; ayni ad reddi; kotu komut eklenmez; Find harf duyarsiz; Find yok=-1; due=2 |
| Kalicilik + RunDue (14) | 14 | yeniden yukleme (ad/komut/enabled/LastRun/RunCount); runner nil fail-closed (LastRun degismez); RunDue 2 + runner gercekten cagrildi + rapor 2; RunCount=1/LastStatus=ok/LastRun; hemen sonra due=0, 60 sn sonra due=2; disable -> due=1; kalicilik; Remove |
| SQL yuzeyi (8) | 8 | `CREATE JOB` (Affected=1); `SHOW JOBS` 7 kolon + j1 satiri + komut + every_sec=3600 + enabled=1; `ALTER ... DISABLE` -> enabled=0; `DROP JOB` -> is yok; `CREATE JOB ... RUN 'INSERT ...'` hata + is olusturmaz |

**Kirmizi kanit (iki mutasyon)**
| Mutasyon | Bozulan | Windows | Linux |
|---|---|---|---|
| `VDbJobs.pas` `VdbJobCommandAllowed` -> `Exit(True)` (komut siniri yok sayilir) | izinli olmayan komutlar kabul | 157/15 | 157/15 |
| `VdbJobIsDue` `>=` -> `>` (sinir kaydirilir) | tam aralikta due hesaplari | (ayni kosu) | (ayni kosu) |

Dusen 15 kontrol iki platformda **birebir ayni**: `SE7 INSERT reddedilir`,
`DROP TABLE reddedilir`, `SELECT reddedilir`, `kotu komut eklenmez`,
`ilk firsatta due=2`, `kalici defter yeniden yuklenir`, `komut kalici`,
`RunDue 2 is calistirir`, `runner gercekten cagrildi`, `rapor 2 satir`,
`60 sn sonra due=2`, `devre disi sonrasi due=1`, `Remove sonrasi Count=1`,
`SQL kotu komut hata verir`, `SQL kotu komut is olusturmaz`.
`SE7 cok cumleli (;) reddedilir` PASS kaldi: `;` kontrolu anahtar sozcuk
hesabindan ONCE calisir, bu yuzden mutasyondan etkilenmez (beklenen; kontrol
gevsetilmedi). Mutasyonlar `copy /y` + `fc /b` ile geri alindi
("no differences encountered").

**Yesil kanit (restore sonrasi)**
| Kosu | Sonuc | Log |
|---|---|---|
| Windows (fpc 3.2.4) | BUILD=0, RUN=0, **172 PASS / 0 FAIL** | `build/s9/ev/run.log` |
| Linux (fpc 3.2.2) | BUILD=0, RUN=0, **172 PASS / 0 FAIL** | `/tmp/vdb_skill15_ev_ev_jobs_green_UX2JCd` |
| Kapilar (hedefli 11 / regresyon 9) | **11/11 PASS, 9/9 PASS** (sql_features 103/0, repl_v3 268/0) | `build/s9/gates_sk15c.log` / `reg_sk15c.log` |

**Olculen sinirlar (gizlenmiyor)**
- **Zamanlanmis otomatik tetikleme YOK**: motor kendi kendine `RunDue` cagirmaz.
  Host uygulamasi kendi dongusunden cagirmalidir; bu bilincli (kilit eksikligi).
- **Kullanici SQL'i zamanlanamaz**: yalniz bakim komutlari. Keyfi SQL, komut
  serilestirme noktasi eklenmeden guvenli degil (§14.35).
- **G5 (event/pub-sub) YOK**: teslimati oturum/aktarim katmanina baglar; ayri is.
- Defter duz metindir (sirlar degil, komut adlari icerir); sifreleme kapsami disinda.

**Guven:** yuksek (iki platformda iki mutasyonla kirmizi 157/15 birebir ayni, restore
sonrasi yesil 172/0; kapilar 11/11 + 9/9; sinirlar acikca yazildi)

### 14.37 SK15-06 - EXPLAIN'in JOIN bolumu yurutulen stratejiyi yanlis anlatiyordu (ORTA) - DUZELTILDI

**Durum:** DUZELTILDI (iki platformda kirmizi→yesil: 181 PASS / 5 FAIL -> 186 PASS / 0 FAIL)

**Bulgu.** `ExecExplain` JOIN dalinda (duzeltme oncesi `VDbExecutor.pas` ~24623)
HER join icin kosulsuz `Nested Loop Join` + iki `Seq Scan` yaziliyordu. Gercekte
yurutme yolu `MergeStep` (bkz. asagida) sunlari yapiyordu:
1. ON'da kolon=kolon esitligi VARSA ve SAG join kolonunda PK/indeks varsa
   (ve ON'da esitlikten baska kosul yoksa) -> **indeksli nested loop**
   (sol taranir, sagda indeks probe edilir).
2. Esitlik var ama indeks yolu uygulanamiyorsa -> **hash join**
   (sag taraf kovaya alinir, sol satirlar akitilir).
3. Aksi halde -> **klasik nested loop** (tam tarama x tam tarama).

Yani `EXPLAIN` "her sey tam tarama" derken motor indeks probe ediyor ya da hash
kullaniyordu. Bu, SK15-01 ile ayni siniftan bir **sessiz yanlis soz**. Ayrica eski
blokta "iki taraf ANALYZE edildiyse istatistige gore dis/ic sirayi degistir"
seklinde, `VdbJoinOuterFirst` adli ve YALNIZ EXPLAIN metninde kullanilan bir
gosterim vardi; gercek yurutmede boyle bir sira degisikligi YOKTU.

**Dosya/satir**
- `VDbExecutor.pas` - `ExecExplain` JOIN blogu (~24623) yeniden yazildi.
  Yeni yardimcilar: yerel `JoinClassifyRef` (ON kosulundaki kolon referansini
  tablo/kolon olarak siniflandirir; alias once, yoksa tek anlamli ad) ve
  `JoinFindEq` (AND agacinda kolon=kolon esitligini bulur, iki tablo-ici indeks
  dondurur). Yeni degiskenler `jTdL/jTdR/jAliasL/jAliasR/jIdxName/jEq/jOnExtra/
  jRelL/jRelR/jSrc`. Karar `MergeStep`'in `JoinIdxCol1/2`, `JoinUsePk`,
  `HashOK` kosullariyla ayni kurallara dayanir.
- Strateji metinleri: `Nested Loop Join` + `Index Scan using <t>_pkey on <t>`
  (PK) ya da `Index Scan on <t>  (join key)` (PK disi indeks); `Hash Join
  (build: <t>)`; aksi halde klasik `Nested Loop Join`.
- **Veri yolu DEGISMEDI**: yalniz raporlama (plan metni). `MergeStep`'e ve
  scan/probe koduna dokunulmadi.

**Kapsam (SE8, 14 kontrol) + SE6 duzeltmesi**
| Kontrol | Ne kanitlar |
|---|---|
| SE8 indekssiz esitlik -> Hash Join | indeks yokken plan `Hash Join (build: q)` |
| SE8 Hash Join indeks iddia etmez / iki Seq Scan | plan metni indeks yolu gostermez |
| SE8 Hash Join sonucu 1000 satir | plan ile GERCEK sonuc tutarli |
| SE8 ON ek kosullu join -> Hash Join | `ON ... AND p.k >= q.k` hash yolunu zorlar |
| SE8 ON ek kosullu sonuc 100 satir | sonuc dogru |
| SE8 esitliksiz join -> Nested Loop Join | `p.k > q.k` klasik yol; Hash yok |
| SE8 esitliksiz sonuc 4500 satir | sonuc dogru |
| SE8 indeksli esitlik -> Nested Loop Join | `CREATE INDEX ix_q_k` sonrasi indeksli NL |
| SE8 indeksli join sag tarafta indeks probe | `Index Scan on q ...` |
| SE8 indeksli join Hash iddia etmez | celiskili etiket yok |
| SE8 indeksli join sonucu degismez (1000) | veri yolu bozulmadi |
| SE8 PK join PK indeks adini gosterir | `Index Scan using q_pkey` |
| SE6 JOIN plani gercek indeks probe | eski yanlis "Seq Scan" beklentisi duzeltildi (PK uzerinden `c_pkey`) |

SE6'daki tek kontrol beklentisi `Seq Scan` -> `Index Scan using c_pkey` olarak
DUZELTILDI (gercek yurutme PK indeks probe ediyor). Suite 172 -> **186**.

**Kirmizi kanit (tek mutasyon, strateji tespiti kapatildi)**
`jEq := False;` eklendi (MergeStep kosullari degerlendirilmez -> eski davranis).
| Kosu | Sonuc |
|---|---|
| Windows (fpc 3.2.4) | **181 PASS / 5 FAIL** |
| Linux (fpc 3.2.2) | **181 PASS / 5 FAIL** (birebir ayni) |

Dusen 5 kontrol (iki platformda ayni): `SE6 JOIN plani gercek indeks probe
gosterir`, `SE8 indekssiz esitlik -> Hash Join`, `SE8 ON ek kosullu join -> Hash
Join`, `SE8 indeksli join plani sag tarafta indeks probe gosterir`,
`SE8 PK join plani PK indeks adini gosterir`. Linux log
`/tmp/vdb_skill15_ev_ev_join_red_rBZW5A`. Mutasyon `copy /y` + `fc /b` ile geri
alindi ("no differences encountered").

**Yesil kanit (restore sonrasi)**
| Kosu | Sonuc | Log |
|---|---|---|
| Windows (fpc 3.2.4) | BUILD=0, RUN=0, **186 PASS / 0 FAIL** | `build/s9/ev/run.log` |
| Linux (fpc 3.2.2) | BUILD=0, RUN=0, **186 PASS / 0 FAIL** | `/tmp/vdb_skill15_ev_ev_join_green_UuwVLQ` |
| Kapilar (hedefli 11 / regresyon 9) | **11/11 PASS, 9/9 PASS** (sql_features 103/0, repl_v3 268/0) | `build/s9/gates_sk15j.log` / `reg_sk15j.log` |

**Olculen sinirlar (gizlenmiyor)**
- **Plan metni yalniz raporlama**: `EXPLAIN` artik gercek stratejiyi anlatir ama
  bir planlama/maliyet karari URETMEZ; yurutme sirasi sabittir (sol surucu).
- **Coklu join zinciri**: `MoreJoins` icin yalniz ilk join etiketi ayrintili
  yazilir; zincirin tamami tek satirlik `Nested Loop Join` basligi altinda
  raporlanir (adim adim strateji etiketi yok).
  -> **SK15-07 ile giderildi (bkz. §14.38).**
- **JOIN sirasi hala maliyete bakmiyor**: dis/ic tablo secimi sabit; ANALYZE
  edilmis tablolarda bile surucu degismez (§14.34'te "ayri ve riskli is" olarak
  birakildi). Bu bolum yalnizca YANLIS RAPORU duzeltti.
- Karmasik ON kosullarinda (OR, alt sorgu, fonksiyon) esitlik siniflandirmasi
  tutmayabilir; o durumda metin klasik yola duser (yanlis "indeks" iddia etmez).

**Guven:** yuksek (iki platformda tek mutasyonla kirmizi 181/5 birebir ayni,
restore sonrasi yesil 186/0; kapilar 11/11 + 9/9; veri yolunun degismedigi SE8
sonuc satirlariyla ayrica kanitlandi)

### 14.38 SK15-07 - Coklu JOIN zinciri planda eksikti; LEFT JOIN yanlis etiketleniyordu (ORTA) - DUZELTILDI

**Durum:** DUZELTILDI (iki platformda kirmizi→yesil: 192 PASS / 10 FAIL -> 202 PASS / 0 FAIL)

**Bulgu.** SK15-06 yalniz ILK join'i duzeltti; iki ayri hata kaldi:

1. **Zincirdeki tablolar planda HIC gorunmuyordu.** `ExecExplain` yalniz
   `sel.FromTable` ve `sel.Join.Table` yaziyordu; `sel.MoreJoins` listesindeki
   her ek tablo sessizce atlaniyordu. Uc tablolu bir join'de plan "iki tablo"
   anlatiyor, ucuncusu tamamen kayipti. Yurutme ise `MergeStep` dongusunde
   (VDbExecutor.pas ~10375) zincirin tamamini isliyordu.
2. **LEFT JOIN'de ilk adim yanlis etiketleniyordu.** SK15-06'daki karar blogu
   yalniz `jtInner` icin calisiyordu. Oysa `MergeStep`'in indeksli nested loop
   yolu `jtInner` VE `jtLeft` icin gecerlidir (RIGHT/FULL haric). Yani
   `p LEFT JOIN q ON p.id = q.id` yurutmede `q_pkey` uzerinden probe ederken
   plan klasik "Nested Loop Join + iki Seq Scan" diyordu - SK15-06 ile ayni
   siniftan bir yanlis soz.

**Dosya/satir**
- `VDbExecutor.pas` - `ExecExplain` JOIN govdesi bastan yazildi (~24380-24560).
  Yerel `type TJoinPlanTab` (AliasEff, ColStart, `Names`: `VDbNorm` edilmis
  kolon adlari) + `const jpClassic=0; jpIndex=1; jpHash=2`.
  Yardimcilar: `JAccAppend` (birikmis sol tarafa tablo/kolon ekler),
  `JClassify` (`MergeStep.Taraf` ile ayni kural: nitelik varsa alias, yoksa tek
  anlamli ad; 1 = birikmis sol, 2 = sag tablo), `JOnEq` (AND agacinda ilk
  kolon=kolon esitligi), `JStepStrategy` (`MergeStep`'in `JoinIdxCol1/2`,
  `JoinUsePk`, `HashOK` kosullariyla birebir: USING/NATURAL/ON=nil -> klasik;
  esitlik yok -> klasik; tip uyusmazligi -> klasik; ek ON kosulu yok + CTE
  degil + RIGHT/FULL degil + PK -> indeks; ayni kosullarda PK disi indeks ->
  indeks; aksi halde INNER/LEFT -> hash), `AddSeq` (istatistik varsa
  `VdbFormatCost(SeqEst(...))` ekler).
- Zincir dongusu `for jStep := 1 to 1 + jMoreN` (`jMoreN :=
  sel.MoreJoins.Count`, nil korumali); her adimda `jJC` = `sel.Join` ya da
  `sel.MoreJoins[jStep-2]`, `jUsingNow` = ilgili `sel.JoinUsing[..].UsingCols`
  uzunlugu > 0.
- **Adim 1 bicimi geriye uyumlu korundu**: `Nested Loop Join` basligi +
  `  -> Seq Scan on <ilk tablo>` + `  -> Index Scan ...` / `Hash Join (build: t)`
  + iki `Seq Scan`. Adim >= 2 duz satir olarak yazilir:
  `  step N: Index Scan using <t>_pkey on <t>`,
  `  step N: Index Scan on <t>  (join key)`,
  `  step N: Hash Join (build: <t>)`,
  `  step N: Seq Scan on <t>` (+maliyet).
- Bilinmeyen sag taraf (CTE/gorsel/LATERAL) icin uydurma etiket yerine
  `  step N: join <t>  (method not reported)` / `Join on <t>  (method not
  reported)` yazilir; **fail-closed raporlama**.
- **Veri yolu DEGISMEDI**: `MergeStep` ve scan/probe kodu degismedi; yalniz
  plan metni duzeltildi.

**Olculen plan ciktilari (`build/s9/probe6.lpr`, build/ commit edilmez)**
| Sorgu | Plan |
|---|---|
| 2-way `p.id = q.id` | `Nested Loop Join` / `-> Seq Scan on p` / `-> Index Scan using q_pkey on q` |
| 2-way `p.k = q.k` (indekssiz) | `Hash Join (build: q)` + iki `Seq Scan` |
| 3-way PK zinciri | `... / step 2: Index Scan using r_pkey on r` |
| 3-way `q.k = r.k` | `step 2: Hash Join (build: r)`; sonuc 1000 |
| 4-way PK zinciri | `step 3: Index Scan using s_pkey on s` |
| `LEFT JOIN` + PK | `Index Scan using q_pkey on q` (eskiden klasik yaziyordu); sonuc 100 |
| `r.k`'ye indeks eklendikten sonra | `step 2: Index Scan on r  (join key)` |

**Kapsam (SE9, 16 kontrol)**
| Kontrol | Ne kanitlar |
|---|---|
| SE9 3lu PK zinciri 2. adimi raporlar | zincir artik planda gorunuyor |
| SE9 3lu PK zinciri 2. adim PK indeksi | `step 2: Index Scan using r_pkey on r` |
| SE9 3lu PK zinciri Hash Join iddia etmez | celiskili etiket yok |
| SE9 4lu zincirde 3. adim var / s tablosu planda | iki ek tablo da yazilir |
| SE9 indekssiz zincir adimi Hash Join | `step 2: Hash Join (build: r)` |
| SE9 indekssiz zincir adimi indeks iddia etmez | `Index Scan on r` yok |
| SE9 3lu zincir sonucu 1000 satir | plan ile GERCEK sonuc tutarli |
| SE9 esitliksiz zincir adimi klasik tarama | `p.k > r.k` -> `step 2: Seq Scan on r`, Hash yok |
| SE9 LEFT JOIN plani indeks probe gosterir | LEFT icin yanlis etiket duzeldi |
| SE9 LEFT JOIN sonucu 100 satir | sonuc dogru |
| SE9 indeks eklenince adim indeks probe olur / Hash iddiasi kalkar | strateji degisimi plana yansir |
| SE9 indeks sonrasi sonuc degismez (1000) | veri yolu bozulmadi |
| SE9 tek join bicimi korunur | geriye uyumluluk: `Nested Loop Join` var, `step 2` yok |

**Kirmizi kanit (tek mutasyon: `JStepStrategy` basinda `Exit;` -> her adim klasik)**
| Kosu | Sonuc |
|---|---|
| Windows (fpc 3.2.4) | **192 PASS / 10 FAIL** |
| Linux (fpc 3.2.2) | **192 PASS / 10 FAIL** (birebir ayni) |

Dusen 10 kontrol (iki platformda ayni): `SE6 JOIN plani gercek indeks probe
gosterir`, `SE8 indekssiz esitlik -> Hash Join`, `SE8 ON ek kosullu join ->
Hash Join`, `SE8 indeksli join plani sag tarafta indeks probe gosterir`,
`SE8 PK join plani PK indeks adini gosterir`, `SE9 3lu PK zinciri 2. adim PK
indeksi`, `SE9 4lu zincirde s tablosu planda`, `SE9 indekssiz zincir adimi Hash
Join`, `SE9 LEFT JOIN plani indeks probe gosterir`, `SE9 indeks eklenince
zincir adimi indeks probe olur`. Linux log
`/tmp/vdb_skill15_ev_ev_chain_red_Dxy9kj`. Mutasyon `copy /y` + `fc /b` ile geri
alindi ("no differences encountered").

**Yesil kanit (restore sonrasi)**
| Kosu | Sonuc | Log |
|---|---|---|
| Windows (fpc 3.2.4) | BUILD=0, RUN=0, **202 PASS / 0 FAIL** | `build/s9/ev/run.log` |
| Linux (fpc 3.2.2) | BUILD=0, RUN=0, **202 PASS / 0 FAIL** | `/tmp/vdb_skill15_ev_ev_chain_green_INLEZy` |
| Kapilar (hedefli 11 / regresyon 9) | **11/11 PASS, 9/9 PASS** (sql_features 103/0, repl_v3 268/0) | `build/s9/gates_sk15j.log` / `reg_sk15j.log` |

**Olculen sinirlar (gizlenmiyor)**
- **`step N:` bicimi yalnizca 2. adimdan itibaren**: ilk join SK15-06 bicimini
  korur (geriye uyumluluk; eski ciktilarla calisan okuyucular kirilmaz).
- **Adimlar duz satirdir**, ic ice agac girintisi yok: plan "hangi adim hangi
  yontem" sorusunu yanitlar, tam bir agac gorseli uretmez.
- **Bilinmeyen sag taraf** (CTE/gorsel/LATERAL) icin `(method not reported)`
  yazilir - yanlis iddia yerine bilinmiyor; bu bilincli bir sinirdir.
- **`FROM p JOIN (SELECT ...) z ON ...` alt sorgusu parser'da desteklenmiyor**
  (`"ON" bekleniyor`), bu yuzden turetilmis tablo join'i test EDILMEDI.
- **JOIN sirasi hala maliyete bakmiyor**: dis/ic tablo secimi sabit (sol
  surucu); bu bolum yalnizca plan metnini duzeltti (§14.34'te "ayri ve riskli
  is" olarak birakildi).

**Guven:** yuksek (iki platformda tek mutasyonla kirmizi 192/10 birebir ayni,
restore sonrasi yesil 202/0; kapilar 11/11 + 9/9; plan metinleri ayrica
`probe6` ile gozle dogrulandi; sonuc satirlari veri yolunun degismedigini
kanitlar)

### 14.39 SK15-08 - G5 ilk dilimi: kalici olay gunlugu + abonelik imleci (ORTA) - UYGULANDI

**Durum:** UYGULANDI (iki platformda kirmizi→yesil: 228 PASS / 6 FAIL -> 234 PASS / 0 FAIL)

**Bulgu.** G5 (event/pub-sub: `LISTEN`/`NOTIFY`/`PUBLISH`) **hic yoktu**
(§14.35'te olculmustu). Projede oturum/istemci kaydi tutan bir katman olmadigi
icin G5'in "dogal" teslimati PgWire uzerinden push olurdu; ancak `VDbPgWire.pas`
incelendiginde **baska thread'den sokete yazmayi koruyan kilit bulunmadi**
(`TVdbPgConn`/`TVdbPgServer` yalniz baglanti listesi icin kilit tutuyor). Bu
yuzden push yazmak veri kaybi/bozuk cikti riski tasirdi. Secilen yol: **kalici
olay gunlugu + abonelik imleci**; olay diske yazilir, abone kendi imlecinden
`POLL` eder. Oturum, thread ve soket gerekmez.

**Tasarim (yeni birim `VDbEvents.pas`, ~640 satir).**
- `vdb_events.log` (baslik `VDBEVENTS 1`): her satir
  `seq TAB channel TAB published_unix TAB payload`; `seq` kesin artan olmali.
- `vdb_subs.txt` (baslik `VDBSUBS 1`): her satir
  `name TAB channel TAB cursor_seq TAB created_unix TAB delivered TAB last_delivered_unix`.
- Yazim `.tmp` -> mevcut dosya `.bak` -> `RenameFile` (VDbJobs.Save emsali);
  `DeleteFile` yalniz kendi `.bak` dosyasi icin.
- **Teslim = en az bir kez**: `Poll` imleci ancak `SaveSubs` basarili olursa
  ilerletir; kayit basarisizsa bellek geri alinir ve olaylar `Res`e konmaz
  (yanlis "teslim edildi" yok).
- **Gecmis teslim edilmez**: `Subscribe` imleci `nextSeq - 1` yapar; abonelikten
  onceki olaylar okunmaz (bilincli; geriye donuk akit yok).
- **Fail-closed sinir kontrolleri**: bos/128'den uzun kanal, 4096'dan uzun
  payload, bos/64'ten uzun abone adi, ayni adla ikinci abonelik, `Cursor >=
  nextSeq` (gunlugun ilerisinde imlec) -> Turkce hata, yazim yok.
- **Retansiyon**: `VDB_EVENTS_MAX = 100000`. Gunluk doldugunda **en eski olay
  SILINMEZ**, yeni `PUBLISH` reddedilir (sessiz veri kaybi yok; kirpma yapan
  surum, imleci kirpilan aralikta kalan aboneye "kayip" demek zorunda kalirdi).

**Dosya/satir.**
- `VDbEvents.pas` (yeni): `Load` 245, `SaveEvents` 424, `SaveSubs` 443,
  `Publish` 464, `Subscribe` 519, `Unsubscribe` 574, `Poll` 593.
- `VDbAst.pas`: `TAdminKind` += `admPublish, admSubscribe, admUnsubscribe,
  admShowSubs, admPollEvents`; `TSqlAdminStmt` += `EvChannel, EvPayload,
  EvSubName: string; EvLimit: Integer`.
- `VDbParser.pas`: `ParseAdmin` icinde `PUBLISH`/`SUBSCRIBE`/`UNSUBSCRIBE`/
  `POLL EVENTS` dallari + `SHOW SUBSCRIPTIONS`; `SHOW` hata metni guncellendi.
- `VDbExecutor.pas`: `EventStorePath` 26753, `ExecPublish` 26758,
  `ExecSubscribe` 26779, `ExecUnsubscribe` 26800, `ExecShowSubscriptions`
  26820, `ExecPollEvents` 26859; dispatch (~26108).

**SQL yuzeyi**
| Cumle | Davranis |
|---|---|
| `PUBLISH <kanal> [, '<payload>']` | olayi gunluge yazar; `Affected=1`, mesajda `#<seq>` |
| `SUBSCRIBE <ad> TO <kanal>` | imleci son olaya kurar (gecmis gelmez) |
| `UNSUBSCRIBE <ad>` | aboneligi siler; yoksa `ecNotFound` |
| `POLL EVENTS FROM <ad> [LIMIT n]` | 4 kolon: `seq, channel, published_unix, payload`; imleci ilerletir |
| `SHOW SUBSCRIPTIONS` | 6 kolon: `name, channel, cursor_seq, delivered, created_unix, last_delivered_unix` |

**Kapsam (SE10, 32 kontrol)**
| Kontrol | Ne kanitlar |
|---|---|
| SE10 PUBLISH calisir / mesajda `#` | yayin yolu ve sira numarasi |
| SE10 bos kanal reddedilir | fail-closed girdi kontrolu |
| SE10 SUBSCRIBE calisir / ayni adi reddeder | abonelik defteri ve tekillik |
| SE10 SHOW SUBSCRIPTIONS 6 kolon / abone satiri | SQL yuzeyi |
| SE10 abonelik gecmisi teslim etmez (imlec son seq) | `Cursor := nextSeq-1` sozlesmesi |
| SE10 ilk POLL bos | gecmis akitilmaz |
| SE10 POLL yeni olayi teslim eder / 4 kolon / payload / kanal | teslim dogru |
| SE10 ikinci POLL ayni olayi tekrar vermez | imlec ilerler (en az bir kez, sonsuz tekrar degil) |
| SE10 LIMIT 1 tek satir, sirayla b1 sonra b2 | limit ve sirali teslim |
| SE10 baska kanal teslim edilmez | kanal filtresi |
| SE10 POLL sonrasi delivered=3 / imlec=4 | defter POLL ile guncellenir |
| SE10 yuzde iceren payload aynen doner | `Esc`/`Unesc` round-trip (`a%Tb%%c`) |
| SE10 payloadsiz PUBLISH bos payload teslim eder | opsiyonel payload |
| SE10 128+ kanal / 4096+ payload reddedilir | boyut sinirlari |
| SE10 kanal eslesmesi harf duyarsiz | `ORDERS` abonesi `orders` olayini alir |
| SE10 bilinmeyen abone POLL hatasi | fail-closed |
| SE10 UNSUBSCRIBE calisir / sonrasi POLL hata / bilinmeyen hata / tek abone kalir | silme yolu |
| SE10 POLL LIMIT 0 ve negatif reddedilir | parser sinir kontrolu |

**Kirmizi kanit (iki mutasyon: `Cursor := 0` + kanal filtresi kapali)**
| Kosu | Sonuc |
|---|---|
| Windows (fpc 3.2.4) | **228 PASS / 6 FAIL** |
| Linux (fpc 3.2.2) | **228 PASS / 6 FAIL** (birebir ayni; log `/tmp/vdb_skill15_ev_ev_events_red_YigHBy`) |

Dusen 6 kontrol (iki platformda ayni): `SE10 abonelik gecmisi teslim etmez
(imlec son seq)`, `SE10 ilk POLL bos (gecmis teslim edilmedi)`, `SE10 baska
kanal teslim edilmez`, `SE10 POLL sonrasi delivered=3`, `SE10 POLL sonrasi imlec
son orders seq (4)`, `SE10 kanal eslesmesi harf duyarsiz`. Mutasyon `copy /y` +
`fc /b` ile geri alindi ("no differences encountered").

**Yesil kanit (restore sonrasi)**
| Kosu | Sonuc | Log |
|---|---|---|
| Windows (fpc 3.2.4) | BUILD=0, RUN=0, **234 PASS / 0 FAIL** | `build/s9/ev/run.log` |
| Linux (fpc 3.2.2) | BUILD=0, RUN=0, **234 PASS / 0 FAIL** | `/tmp/vdb_skill15_ev_ev_events_green_5seFhE` |
| Kapilar (hedefli 11 / regresyon 9) | **11/11 PASS, 9/9 PASS** (sql_features 103/0, repl_v3 268/0) | `build/s9/gates_sk15j.log` / `reg_sk15j.log` |

**Olculen sinirlar (gizlenmiyor)**
- **Push YOK, istemciye async bildirim YOK**: istemci `POLL EVENTS` cagirmali.
  Bu bilincli: soket katmaninda thread-guvenli yazma kilidi olmadan push yazmak
  riskliydi (bkz. "Bulgu").
- **Es zamanli yazar kilidi YOK**: iki ayri surec ayni anda `PUBLISH` ederse
  **son yazan kazanir** (dosya butun olarak yeniden yazilir). Tek yazarlı
  (uygulama ici) kullanim icin tasarlandi.
- **Otomatik temizlik/retansiyon yok**: gunluk 100000 olayda dolup `PUBLISH`
  reddeder; silme/arsivleme yolu henuz yok (fail-closed tercih edildi).
- **`PUBLISH` bir job komutu olarak zamanlanamaz**: `VDbJobs` komut siniri
  yalnizca ANALYZE/VACUUM/REINDEX/CHECKPOINT/BACKUP kabul eder.
- **`POLL EVENTS` LIMIT tavani yok**: verilmezse executor 100 varsayar; buyuk
  limit toplu okuma yapar, sayfa/sayfalama yok.
- **Defterler duz metindir** (sifreleme yok), payload 4096 baytla sinirli.
- **JOIN sirasi hala maliyete bakmiyor** (SK15-06/07 yalniz raporlamayi
  duzeltti); bu bolum veri yoluna dokunmadi.

**Guven:** yuksek (iki platformda iki mutasyonla kirmizi 228/6 birebir ayni,
restore sonrasi yesil 234/0; kapilar 11/11 + 9/9; teslim sozlesmesi ve imlec
davranisi SE10'da ayri ayri olculdu)

### 14.40 SK15-09 - ANALYZE edilmemis tabloda maliyet karari yoktu: genis aralik ~214 kat yavas (ORTA) - DUZELTILDI

**Durum:** DUZELTILDI. Suite 234 -> **250 kontrol** (SE11 16 kontrol).
Windows fpc 3.2.4 ve WSL fpc 3.2.2: **250/0**; kirmizi 246/4 iki platformda
birebir ayni. Kapilar: hedefli **11/11**, regresyon **9/9**.

**Bulgu (kanit zinciri: Parser -> AST -> Executor -> Storage -> Test)**
`NarrowRows` (VDbExecutor.pas) WHERE'den indeks dilimi cikarip yolu secer.
Indeks secimini reddeden CBO kontrolu **yalnizca `GetTableStats` basarili
oldugunda** calisiyordu:

```
if GetTableStats(Td.Name, st) then
  ... VdbIndexIsSelective(st.RowCount, IdxSourceCountBounds(...), covAll) ...
```

`ANALYZE` edilmemis tabloda `hasStats = False` oldugu icin **hicbir maliyet
karari verilmiyordu**: WHERE'te indeksli bir kolon goruldugu an indeks yolu
kosulsuz seciliyordu. Ayni kor nokta EXPLAIN'de de vardi (kosulsuz
`Index Scan using ...` yaziyordu), yani plan metni ile yurutme ayni yonde
yanlis oluyordu (SK15-01/06/07 ile ayni sinif: sessiz yanlis soz).

**Olcum (build/s9/probe8, 20.000 satir, `ix_c_v(v)`, ANALYZE YOK)**
| Sorgu | Once | Sonra |
|---|---|---|
| `EXPLAIN ... WHERE v >= 0` (20000/20000 satir) | `Index Scan using ix_c_v` | `Seq Scan on c (Filter: ...)` |
| ayni sorgunun yurutmesi | **3421 ms** (tekrar 3438) | **46 ms** (tekrar 47) |
| `WHERE v >= 19990` (11 satir) | indeks, 0 ms | indeks, 0 ms (degismedi) |
| kapsamayan indeks (`SELECT id, pad`) genis | 3469/3484 ms | 62/47 ms |
| tam tarama referansi (`WHERE` yok) | 16 ms | 16 ms |

Yani istatistiksiz genis aralikta indeks, tam taramadan **~214 kat** yavasti.
Esik tahmini yok: karar, dilimin **gercek** satir sayisi ile indeksin **gercek**
girdi sayisindan veriliyor.

**Duzeltme (yalniz VDbExecutor.pas)**
1. Yeni yardimci `NoStatsIndexSelective(const Td; AIdxCol; const ASrc;
   ALoVal, AHiVal; AHasLo, AHasHi, ALoInc, AHiInc, ACovAll): Boolean`:
   `total := FT.IdxEntryCount(Td.TableId, ixPos)`;
   `slice := IdxSourceCountBounds(...)`;
   `Result := VdbIndexIsSelective(total, slice, ACovAll)`.
   **Fail-safe**: indeks konumu yok, indeks bellekte degil (`total <= 0`), ya da
   indeks **partial/ifade** indeksi (`Predicate`/`ExprText` dolu; orada girdi
   sayisi tablo satir sayisi degildir) ise karar **verilmez**, indeks korunur.
2. `NarrowRows`: `if GetTableStats ... then <mevcut H8+secicilik>` **else**
   `if not NoStatsIndexSelective(...) then Exit;` — istatistiksiz yol artik tam
   taramaya donebiliyor.
3. **EXPLAIN ile yurutme tek koddan beslenir**: yeni `FPlanProbe` alani. True
   iken `NarrowRows` ayni karari verir ama **satir okumaz/materyalize etmez**;
   PK nokta-arama ve PK `IN` yollari atlanir, karardan sonra `Exit(True)`.
   `ExecExplain` istatistiksiz dalda plan metnini bu sondadan alir
   (`Seq Scan ... (Filter: ...)` / `Index Scan using ...`). Ikinci bir kopya
   karar mantigi YOK.
   Once var olan sahte "istatistige gore satir sirasi degistirme" yok; burada
   yalniz yol secimi raporlaniyor.

**Kapsam (SE11 - `CaseNoStatsPlan`, 16 kontrol)**
| Kontrol | Ne olcuyor |
|---|---|
| tablo+indeks hazir, ANALYZE yok | kurulum (2000 satir) |
| genis aralik -> Seq Scan / indeks iddia etmez | duzeltmenin kendisi |
| genis aralik sonucu 2000 satir | cevap degismedi |
| EXPLAIN ANALYZE genis: Seq Scan + Actual Rows 2000 | **plan == yurutme** |
| dar aralik -> Index Scan; sonuc 11; ANALYZE Actual 11 | indeks hala kazanir |
| PK nokta aramasi `nsc_pkey` | PK yolu bozulmadi |
| tekil esitlik (1/2000) hala indeks | esitlik secici |
| kapsamayan indekste genis -> Seq Scan | index-only degil karar ayni |
| indekssiz kolonda Seq Scan + 1 satir | aday yok -> tam tarama |
| partial indeks yurutmede kullanilmaz + sonuc 200 | bkz. sinir #2 |

**Kirmizi kanit (mutasyon: `NoStatsIndexSelective` basina `Exit(True)`)**
| Kosu | Sonuc |
|---|---|
| Windows (fpc 3.2.4) | **246 PASS / 4 FAIL** |
| Linux (fpc 3.2.2) | **246 PASS / 4 FAIL** (`/tmp/vdb_skill15_ev_ev_nostats_red_E97xZ3`) |

Dusen 4 kontrol (iki platformda ayni): `SE11 istatistiksiz genis aralik ->
Seq Scan`, `SE11 genis aralik plani indeks iddia etmez`, `SE11 EXPLAIN ANALYZE
genis aralik Seq Scan yurutuyor` (ayrintida `Execution Time: 328 ms` — eski
yavaslik dogrudan gorunuyor), `SE11 kapsamayan indekste genis aralik -> Seq
Scan`. Mutasyon `copy /y` + `fc /b` ile geri alindi ("no differences
encountered").

**Yesil kanit (restore sonrasi)**
| Kosu | Sonuc | Log |
|---|---|---|
| Windows (fpc 3.2.4) | BUILD=0, RUN=0, **250 PASS / 0 FAIL** | `build/s9/ev/run.log` |
| Linux (fpc 3.2.2) | BUILD=0, RUN=0, **250 PASS / 0 FAIL** | `/tmp/vdb_skill15_ev_ev_nostats_green_lIEhjq` |
| Kapilar (hedefli 11 / regresyon 9) | **11/11 PASS, 9/9 PASS** (sql_features 103/0, repl_v3 268/0) | `build/s9/gates_sk15j.log` / `reg_sk15j.log` |

**Olculen sinirlar (gizlenmiyor)**
- **Test izolasyonu dersi**: `GetTableStats` istatistikleri SUREC-GLOBAL listede
  (`VDbMonitor.GTableStats`) ve **tablo adiyla** anahtarlanir; ayni surecte
  baska bir test ayni adla tabloyu ANALYZE ettiginde istatistik sizar. SE11 bu
  yuzden benzersiz adlar (`nsc`, `nspt`) kullanir. Bu, urun hatasi degil test
  kosusu kirliligidir; **ama** ayni adli iki ayri veritabaninda istatistigin
  karismasi gercek bir sinirdir (tek surec, tek ad alani varsayimi).
- **Partial/ifade indeksleri yurutmede aday DEGIL**: `FT.TryGetIdxSource`
  bunlari anahtarlamaz, dolayisiyla ne kullanilir ne de maliyet karari verilir.
  SE11 bunu olcer (Seq Scan + dogru 200 satir). Yani "partial indeksle hizlanma"
  bu motorda YOK; sessiz yanlis cevap da yok.
- **Karar tek esikli**: index-only icin `E < 0.83*N`, tablo-erisimli indeks icin
  `E < N/5` (VDbCost sabitleri). Esik ayari kullaniciya acik degil.
- **Istatistik hala daha iyi**: ANALYZE varsa secicilik MCV/min-max'tan tahmin
  edilir; SE11 yalnizca istatistik YOKKEN makul davranisi garanti eder.
- **JOIN sirasi hala maliyete bakmiyor** (SK15-06/07 yalniz raporlama); bu
  bolum join yoluna dokunmadi.
- **`IdxEntryCount` tembel insa eder**: indeks bellekte degilse `-1` doner ve
  karar verilmez (indeks korunur). Yani ilk sorguda karar verilemeyebilir;
  sonraki sorgularda indeks hazir olur.

**Guven:** yuksek (olcum once/sonra ayni makinede 3421 ms -> 46 ms; iki
platformda ayni mutasyonla ayni 4 kontrol dustu; EXPLAIN ANALYZE ile plan ve
yurutme ayni cikti; kapilar 11/11 + 9/9)

### 14.41 SK15-10 - JOIN yolu maliyete bakmiyordu: indeks probe hash'ten ~480 kat yavas (ORTA) - DUZELTILDI

**Durum:** DUZELTILDI. Suite 250 -> **262 kontrol** (SE12 12 kontrol; SE6/SE8/SE9
plan beklentileri yeni maliyet kararina gore guncellendi).
Windows fpc 3.2.4 ve WSL fpc 3.2.2: **262/0**; kirmizi 246/16 iki platformda
birebir ayni. Kapilar: hedefli **11/11**, regresyon **9/9**.

**Bulgu (kanit zinciri: Parser -> AST -> Executor -> Storage -> Test)**
Esitlikli bir JOIN'de sag tarafta PK ya da indeks varsa yurutme **kosulsuz**
indeks probe ediyordu (`TryJoinAgg` -> `TryStreamJoin` -> `MergeStep` zincirinde
maliyet karsilastirmasi yoktu; `HashOK` kosulu `JoinIdxCol2 < 0` oldugu icin
indeks varken hash yolu hic secilemiyordu). Bu bir *performans* hatasi, ama
EXPLAIN ile birlikte **sessiz yanlis soz** de uretiyordu: plan "Nested Loop Join
+ Index Scan" diyor, yurutme gercekten o yolu kullaniyordu — yalniz o yol pahali
oldugu icin yanlisti.

**Olcum (build/s9/probe9 + probe9b, ayni makine, ayni sonuc kumesi)**
Tablolar `id PK, k int`; `k = i mod N`; her anahtar 10 eslesme (5000x5000'de
50.000 satir sonuc):
| Durum | Once (indeks probe) | Sonra (hash) |
|---|---|---|
| 5000 x 5000, `ix_q_k(k)` VAR | **7203 ms** (tekrar 7204) | **31 ms** (tekrar 16) |
| 5000 x 5000, indeks YOK | 15 / 31 ms | 15 / 16 ms |
| 1000 x 20000 | 547 ms | 31 ms |
| 100 x 100 | 16 ms | 0 ms |
| 10 x 20000 (kucuk dis taraf) | 15 ms | 16 ms (basabas) |

Olculen birim maliyet (sirali satir ~0.0015 ms = 1 birim): indeks araligi acma
**~960 birim**, eslesen satiri rastgele okuma **~96 birim**. Yani indeks probe
yalniz dis taraf sag tarafa gore cok kucukken (1 satir) kazaniyor; aksi halde
hash hemen her zaman en az esit.

**Duzeltme**
1. `VDbCost.pas`: olculmus sabitler `VDB_C_JOIN_PROBE = 960.0`,
   `VDB_C_JOIN_FETCH = 96.0`, `VDB_JOIN_HASH_MAX_ROWS = 200000` ve uc fonksiyon:
   `VdbJoinIndexCost(NOuter, NInner, EstMatches)`,
   `VdbJoinHashCost(NOuter, NInner)`, `VdbJoinPrefersHash(...)`. Hash ancak
   **daha ucuzsa** ve sag taraf bellek sinirinin altindaysa secilir.
2. `VDbExecutor.pas` `JoinRowCountViaIdx(const Td): Int64`: bir tablonun satir
   sayisini **indeks kaynagindan gercek olarak** okur (PK varsa PK, yoksa ilk
   normal indeks; `IdxSourceCountBounds` sinirsiz = tam sayi). Tahmin URETMEZ;
   okunamazsa `-1` -> karar verilmez.
3. Uc yurutme yolu da ayni karari kullanir: `TryJoinAgg` (lookup tarafi pahaliysa
   `Result := False` ile genel yola birakir), `TryStreamJoin` (PK/indeks
   dallarina `not Sk10Hash` guard'i), `MergeStep` (indeks secildikten sonra
   maliyet karsilastirmasi).
4. **EXPLAIN hizalamasi**: `JStepStrategy` ayni karsilastirmayi yapar; birikmis
   sol taraf satir sayisi (`jPlanOuter`) adim adim guncellenir (hash -> toplam,
   klasik -> carpim, indeks -> korunur). Boylece plan metni yine yurutmenin
   kendisini anlatir (SK15-06/07 ilkesi).

**Kapsam (SE12 - `CaseJoinCost`, 12 kontrol)**
| Kontrol | Ne olcuyor |
|---|---|
| tablolar hazir (4000x4000 + 12000 + 100) | kurulum |
| buyuk x buyuk indeksli -> Hash Join / indeks iddia etmez | duzeltmenin kendisi |
| buyuk join sonucu 40000 satir | cevap degismedi |
| buyuk PK join -> Hash Join; sonuc 4000 | PK yolu da maliyete bakar |
| **1 satirlik** dis taraf x 12000 indeksli -> `Nested Loop Join` + `Index Scan on jt2 (join key)`; sonuc 12 | karar tek yonlu degil: indeks hala kazanabiliyor |
| 100 satirlik dis taraf x 12000 -> Hash Join; sonuc 1200 | esik gercekten calisiyor |
| EXPLAIN ANALYZE: Hash Join + `Actual Rows: 40000` | **plan == yurutme** |

**Kirmizi kanit (mutasyon: `VdbJoinPrefersHash` basina `Result := False; Exit;`)**
| Kosu | Sonuc |
|---|---|
| Windows (fpc 3.2.4) | **246 PASS / 16 FAIL** |
| Linux (fpc 3.2.2) | **246 PASS / 16 FAIL** (`/tmp/vdb_skill15_ev_ev_joincost_red_FgAa2N`) |

Dusen 16 kontrol iki platformda birebir ayni: SE6 iki JOIN plani kontrolu;
SE8 uc (kucuk tabloda indeksli/PK join planlari); SE9 bes (zincir adimlari,
LEFT JOIN, tek join bicimi); SE12 bes (buyuk join planlari, 100 satir dis taraf,
EXPLAIN ANALYZE plani). `SE12 tek satirlik dis taraf -> Nested Loop Join` PASS
kaldi — mutasyon yalniz "hash sec" kararini kapattigi icin indeks korunuyor;
bu, testin tek yonlu olmadiginin kaniti. Kirmizi kosuda `EXPLAIN ANALYZE`
ayrintisi indeks probe'un bedelini dogrudan gosterdi: Windows **5188 ms**,
Linux **454 ms** (yesil kosuda ayni sorgu hash ile ~16-31 ms).
Mutasyon `copy /y` + `fc /b` ile geri alindi ("no differences encountered").

**Yesil kanit (restore sonrasi)**
| Kosu | Sonuc | Log |
|---|---|---|
| Windows (fpc 3.2.4) | BUILD=0, RUN=0, **262 PASS / 0 FAIL** | `build/s9/ev/run.log` |
| Linux (fpc 3.2.2) | BUILD=0, RUN=0, **262 PASS / 0 FAIL** | `/tmp/vdb_skill15_ev_ev_joincost_green_v4dN4E` |
| Kapilar (hedefli 11 / regresyon 9) | **11/11 PASS, 9/9 PASS** (sql_features 103/0, repl_v3 268/0) | `build/s9/gates_sk15j.log` / `reg_sk15j.log` |

**Olculen sinirlar (gizlenmiyor)**
- **JOIN SIRASI hala maliyete bakmiyor**: bu is yalniz *yolu* (indeks probe mu
  hash mi) maliyete bagladi. Hangi tablonun dis taraf olacagi hala sabit kural
  -> **SK15-11 ile giderildi (bkz. §14.42).**
  (`TryJoinAgg` icinde `hasL/hasR`, WHERE tek tarafliligi, tablo sayisi) ile
  secilir; "kucuk tabloyu dis tarafa al" optimizasyonu YOK.
- **Eslesme sayisi tahmin edilmiyor**: olcumde eslesme bilinmedigi icin indeks
  LEHINE `1` varsayilir (en iyi durum). Anahtar cok tekrarlıysa indeks daha da
  pahali olur; karar bu yuzden indekse comert davranir, yanlis tarafa sapmaz.
- **Bellek siniri**: sag taraf `VDB_JOIN_HASH_MAX_ROWS` (200.000) satirdan
  buyukse hash secilmez (bellek emniyeti); indeks yolu korunur.
- **Sayilar okunamazsa karar verilmez**: PK'siz/indekssiz tablo, CTE, gorsel,
  LATERAL sag taraf -> eski davranis (fail-safe).
- **`JoinRowCountViaIdx` maliyeti**: indeks kaynagi yoksa/insa edilmemisse
  O(indeks) bir tarama yapabilir; karar basina bir kez cagrilir, sorgu basina
  sabit bir ek yuk (olcumde gorunur degil).
- **EXPLAIN zincir tahmini**: ikinci ve sonraki adimlarda sol taraf satir sayisi
  gercek akistan degil, adim adim **tahminle** biriktirilir (eslesme 1
  varsayimi). Tek join'de girdi gercek sayimdir.

**Guven:** yuksek (ayni sonuc kumesi icin 7203 ms -> 31 ms; iki platformda ayni
mutasyonla ayni 16 kontrol dustu; `EXPLAIN ANALYZE` plan ile yurutmeyi ayni
gosterdi; kucuk dis taraf durumu indeksin hala kazanabildigini kanitliyor)


---

### 14.42 SK15-11 - JOIN sirasi maliyete bakmiyordu: ayni sorgu bir yazimda 2M sinirina carpiyordu (ORTA) - DUZELTILDI

**Durum:** DUZELTILDI. Suite 262 -> **274** kontrol. Windows ve Linux'ta
**274 PASS / 0 FAIL**; hedefli 11/11, regresyon 9/9. Kirmizi kanit iki
platformda birebir ayni **271 PASS / 3 FAIL**.

**Bulgu.** Coklu JOIN'de adim sirasi yazim sirasiyla sabitti (`ExecJoinScan`
`Stmt.Join` -> `MoreJoins[0..]`). SK15-10 yalniz her adimin *yolunu*
maliyete bagladi; *hangi tablonun ne zaman birlestirilecegi* hala yazara
kalmisti. Ara sonuc sisince sonuc dogru olsa bile sorgu calismiyordu.

**Olcum (`build/s9/probe11b`, commit edilmez).** bigA/bigB 50000 satir
(`k = i mod 50`, anahtar basina 1000 eslesme), tiny 1 satir:

| Yazim | Sonuc | Sure |
|---|---|---|
| `bigA JOIN bigB JOIN tiny` | **`EVDbException: JOIN sonucu cok buyuk (2M sinir)`** (ara sonuc 50.000.000 satir) | 375 ms'de hata |
| `bigA JOIN tiny JOIN bigB` | 1.000.000 satir | 344 ms |
| (duzeltme sonrasi) her iki yazim | 1.000.000 satir, ayni kume; plan `Hash Join (build: tiny)` + `step 2: Hash Join (build: bigb)` | ~344 ms |

Kucuk olcekli kontrol (smA/smB 200 satir): iki yazim da ayni 400 satiri
veriyor — **siralama sonucu degistirmiyor**, yalniz ara sonucun boyutunu.

**Duzeltme (`VDbExecutor.pas`).**
1. Yeni `function TVSqlExecutor.ReorderJoinSteps(Stmt: TSqlSelectStmt; out AOrder: TIntArray): Boolean;` (satir ~6251): acgozlu siralama. Taban FROM; her turda ON kosulu **o ana kadar birlesmis tablolara + kendi tablosuna** atif yapan adaylar arasindan `JoinRowCountViaIdx` ile olculen **gercek** satir sayisi en kucuk olani secilir. Baglilik bit maskesiyle izlenir (`Int64`, 62 tablo siniri); atif `CollectRefs` ile toplanir (Literal/ColumnRef/BinaryOp/Unary/Cast/Collate/NullIf/Between/Coalesce/In/Case/FuncCall yurur; niteliksiz kolon veya alt sorgu -> reorder yok).
2. `JoinRowCountViaIdx` yedeklendi: indeks kaynagi yoksa `FT.Kv.TryGetTableRowCount`, o da yoksa `FT.Backend.CountTable`. Indekssiz kucuk tablonun sayisi bilinmedigi icin siralama karari verilemiyordu.
3. `ExecJoinScan` (~10727) reorder varsa adimlari `AOrder` sirasina gore `MergeStep`'e verir (`RestPreservesLeft` yerine True — reorder yalniz tum join'ler INNER iken mumkun).
4. `ExecExplain` ayni `ReorderJoinSteps` sonucunu kullanir; plan metni **yurutulen** sirayi gosterir (SK15-06/07/10 ilkesi).

**Fail-safe (biri saglanmazsa yazilan sira korunur):** en az 2 join; `SELECT *`
yok (kolon sirasi korunur); `SetOp=sokNone`, `RightSelect=nil`, `AsOf=saoNone`;
CTE/LATERAL/USING yok; FROM ve tum sag tablolar gercek tablo (view/RLS yok);
her join INNER, NATURAL degil, `LateralIdx=-1`, `OnCondition<>nil`; ON'daki
tum kolonlar nitelikli; tablo sayisi <= 62.

**Kapsam (SE13 `CaseJoinOrder`, 12 kontrol).** Tablolar `js1`/`js2` (5000
satir, `k = i mod 500`) + `jst` (1 satir, k=0); `js1 JOIN js2 JOIN jst`:

| Kontrol | Sonuc |
|---|---|
| kucuk tablo ilk adim olarak raporlanir (`jst` `js2`'den once) | DUZELTMENIN KANITI |
| ikinci adim `js2` uzerinde calisir (`step 2: Hash Join (build: js2)`) | adim sirasi gercekten degisti |
| taban `Seq Scan on js1` | FROM korunur |
| sirali sorgu sonucu 100 satir; iki yazim ayni sonuc | **semantik degismedi** |
| `SELECT *` yazilan sirayi korur + alti kolon | reorder devre disi |
| LEFT JOIN zincirinde reorder yok | semantik riski yok |
| `EXPLAIN ANALYZE` kucuk tabloyu ilk adimda gosterir + `Actual Rows: 100` | **plan == yurutme** |
| tek join `step 2` raporlamaz | kapsam disi bozulmadi |

**Kirmizi kanit (mutasyon: `ReorderJoinSteps` basina `SetLength(AOrder,0); Exit;`)**
| Kosu | Sonuc |
|---|---|
| Windows (fpc 3.2.4) | **271 PASS / 3 FAIL** |
| Linux (fpc 3.2.2) | **271 PASS / 3 FAIL** (`/tmp/vdb_skill15_ev_ev_joinorder_red_JoApoX`) |

Dusen 3 kontrol iki platformda birebir ayni: kucuk tablo ilk adim, ikinci adim
`js2`, `EXPLAIN ANALYZE` kucuk tabloyu ilk adimda gosterir. Kirmizi planda
`Hash Join (build: js2)` ilk sirada, `step 2: Hash Join (build: jst)` ikinci
sirada — yani yurutme/plan gercekten yazim sirasina donuyor. `SELECT *` ve
LEFT JOIN kontrolleri kirmizida da PASS (onlarin isi reorder'in **kapali**
kaldigini gostermek; negatif kontrol dogru davraniyor).
Mutasyon `copy /y` + `fc /b` ile geri alindi ("no differences encountered").

**Yesil kanit (restore sonrasi)**
| Kosu | Sonuc | Log |
|---|---|---|
| Windows (fpc 3.2.4) | BUILD=0, RUN=0, **274 PASS / 0 FAIL** | `build/s9/ev2/run.log` |
| Linux (fpc 3.2.2) | BUILD=0, RUN=0, **274 PASS / 0 FAIL** | `/tmp/vdb_skill15_ev_ev_joinorder_green_JDwp7I` |
| Kapilar (hedefli 11 / regresyon 9) | **11/11 PASS, 9/9 PASS** (sql_features 103/0, repl_v3 268/0) | `build/s9/gates_sk15j.log` / `reg_sk15j.log` |

**Olculen sinirlar (gizlenmiyor)**
- **Yalniz tum join'ler INNER iken** yeniden siralama yapilir. LEFT/RIGHT/FULL
  zincirinde semantik riski nedeniyle yazilan sira korunur (SK15-09/10 ile ayni
  fail-safe tutumu).
- **`SELECT *` haric**: kolon sirasi kaynak sirasina bagli oldugu icin
  `Columns.Count = 0` durumunda reorder YOK.
- **Niteliksiz ON kolonu haric**: hangi tabloya ait oldugu belirsizse reorder YOK.
- **USING/NATURAL/LATERAL/CTE/gorsel/RLS haric**; tablo sayisi 62 ile sinirli
  (bit maskesi).
- **Satir sayisi bilinmiyorsa sona atilir**: karar sirasinda `-1` donen tablo
  en sona konur (indeks yok + KV sayaci yok durumunda).
- **Acgozlu, tam optimal degil**: her adimda en kucuk *bagli* tablo secilir;
  dort ve daha fazla tabloda optimal sirayi aramaz (maliyet/karmasiklik dengesi).
- **Semantik degismez**: siralama yalniz birlesme *sirasini* degistirir; SQL
  sonuc kumesi ve satir kumesi aynidir (SE13 iki yazimin ayni sonucu verdigini
  ve satir sayisini dogruluyor).

**Guven:** yuksek (ayni sorgu bir yazimda hata verirken digerinde 1.000.000
satir donduruyordu; duzeltmeden sonra iki yazim ayni sonucu ayni surede veriyor;
kirmizi kanit iki platformda birebir ayni 3 kontrolu dusurdu; kapilar yesil)
### 14.43 SK15-12 - `ADVISE <select>` belgede vardi, kodda yoktu (ORTA) - UYGULANDI

**Durum:** UYGULANDI. Suite 274 -> **289** kontrol. Windows ve Linux'ta
**289 PASS / 0 FAIL**; hedefli 11/11, regresyon 9/9. Kirmizi kanit iki
platformda birebir ayni **282 PASS / 7 FAIL**.

**Bulgu.** `VDB_V3_PRODUCTION_HARDENING_SKILL15.md` (G2 Advisor) `ADVISE
<select>` cumlesini ornek olarak listeliyor. Parser ise `ADVISE` gorunce
cumlenin geri kalanini HIC okumuyordu (`ParseAdmin` icinde kosulsuz
`Exit(TSqlAdminStmt.Create(admAdvise))`), yani `ADVISE SELECT id FROM t ...`
"anlasilamayan ek" hatasi veriyordu. `ExecAdvise` de yalniz depolama
(`dead_bytes`, `auto_compact`), gunluk, replikasyon ve onbellek gibi **genel**
olgulari listeliyordu; sorguya ozel plan/indeks/istatistik onerisi yoktu.

**Duzeltme.**
1. `VDbAst.pas`: `TSqlAdminStmt`'a `AdviseSelect: TSqlStmtNode` alani +
   `destructor Destroy; override;` (sahiplik devralinir, serbest birakir).
2. `VDbParser.pas` (`ParseAdmin`): `ADVISE` dali `ADVISE [SELECT ...]` bicimini
   okur; `SELECT` disinda bir sozcuk gelirse net sozdizimi hatasi verir. Cumle
   **YURUTULMEZ**, yalniz AST olarak tutulur.
3. `VDbExecutor.pas` `ExecAdvise`: `AdviseQuery(ASel)` eklendi.
   - Plan: `ExecExplain`'in **ayni** ciktisi `plan` topic'li satirlar olarak
     eklenir (ikinci plan uretici yok -> plan == yurutme, SK15-06/07/10/11
     ilkesi).
   - Istatistik: her tablo icin `GetTableStats` varsa "istatistigi var
     (N satir)", yoksa `ANALYZE <t>` onerisi.
   - Indeks: WHERE'teki `kolon op literal` (Eq/Lt/Lte/Gt/Gte) predikatlarinda
     `FT.TryGetIdxSource` False ise `CREATE INDEX ON <t> (<c>)` onerisi;
     **en fazla 3** oneri. Nitelik belirsizse (capraz sorguda niteliksiz kolon,
     ya da ayni ada sahip iki kolon) oneri URETILMEZ.
   - Blok `Res.Fields` kurulumundan sonra calisir; genel olgular ardindan
     aynen eklenir (cumlesiz `ADVISE` eski davranisini korur).

**Olcum (`build/s9/probe12`/`probe12b`, commit edilmez), 300 satirli `av`:**

| Cagri | Cikti |
|---|---|
| `ADVISE SELECT id FROM av WHERE v = 7` | `plan` = `Seq Scan on av  (Filter: (v = 7))`; `istatistik`: ANALYZE edilmemis; `indeks`: `indeks yok: av.v` -> `CREATE INDEX ON av (v)` |
| ayni, nitelikli (`a.v = 7`) | ayni sonuclar |
| `CREATE INDEX` sonrasi | `indeks yok` satiri kalkar, plan `Index Scan using ...` |
| `ANALYZE` sonrasi | `ANALYZE edilmemis` kalkar, `istatistigi var (300 satir)` |

**Kapsam (SE14 `CaseAdvise`, 15 kontrol).** Tablo `adq` (300 satir, `id` PK,
`v`, `pad`); benzersiz ad (`GetTableStats` surec-global ve tablo adiyla
anahtarli):

| Kontrol | Sonuc |
|---|---|
| ADVISE SELECT 3 kolon + plan satiri | sorguya ozel oneri uretiliyor |
| **plan satirlari EXPLAIN ciktisiyla birebir ayni** | plan == yurutme |
| istatistiksiz tabloda ANALYZE onerisi; indekssiz kolonda CREATE INDEX onerisi | yeni yetenek |
| oneri cumleyi YURUTMEZ (`Affected` satir sayisi degil, `'oneri (yalniz bilgi)'`) | salt okunur |
| PK kolonda indeks onerisi YOK | zaten indeksli |
| indeks sonrasi oneri kalkar + plan indeksi gosterir + EXPLAIN ile ayni | oneri guncel |
| ANALYZE sonrasi istatistik onerisi kalkar, "istatistigi var" raporlanir | oneri guncel |
| cumlesiz ADVISE genel davranisi korur | geriye uyum |
| `ADVISE INSERT ...` parse hatasi | yalniz SELECT |

**Kirmizi kanit (mutasyon: `AdviseQuery` basina `Exit;`)**
| Kosu | Sonuc |
|---|---|
| Windows (fpc 3.2.4) | **282 PASS / 7 FAIL** |
| Linux (fpc 3.2.2) | **282 PASS / 7 FAIL** (`/tmp/vdb_skill15_ev_ev_advise_red_ARfgEJ`) |

Dusen 7 kontrol iki platformda birebir ayni: plan satiri uretir, plan EXPLAIN
ile ayni, ANALYZE onerisi, CREATE INDEX onerisi, indeks sonrasi plan indeksi,
indeks sonrasi plan EXPLAIN ayni, ANALYZE sonrasi istatistik VAR. "PK kolonda
oneri yok", "cumlesiz ADVISE", "INSERT parse hatasi", "indeks sonrasi oneri
kalkar", "ANALYZE sonrasi oneri kalkar" kontrolleri kirmizida da PASS — yani
negatif/geriye-uyum kontrolleri dogru yonde calisiyor (mutasyon onlari
etkilemiyor, cunku onlar "oneri YOK" iddiasini dogruluyor).
Mutasyon `copy /y` + `fc /b` ile geri alindi ("no differences encountered";
yedek `build/s9/sk15o_VDbExecutor.pas`).

**Yesil kanit (restore sonrasi)**
| Kosu | Sonuc | Log |
|---|---|---|
| Windows (fpc 3.2.4) | BUILD=0, RUN=0, **289 PASS / 0 FAIL** | `build/s9/ev2/run.log` |
| Linux (fpc 3.2.2) | BUILD=0, RUN=0, **289 PASS / 0 FAIL** | `/tmp/vdb_skill15_ev_ev_advise_green_jxCKa0` |
| Kapilar (hedefli 11 / regresyon 9) | **11/11 PASS, 9/9 PASS** (sql_features 103/0, repl_v3 268/0) | `build/s9/gates_sk15j.log` / `reg_sk15j.log` |

**Olculen sinirlar (gizlenmiyor)**
- **Yalniz `ADVISE SELECT ...`**: baska cumle turu kabul edilmez (INSERT/
  UPDATE/DELETE parse hatasi). `EXPLAIN`'in desteklemedigi bir SELECT de ayni
  sekilde hata verir.
- **Oneri advisory'dir**: `ADVISE` hicbir seyi DEGISTIRMEZ, indeks olusturmaz,
  ANALYZE calistirmaz; yalniz metin uretir. Uygulamak kullaniciya kalmistir.
- **Indeks onerisi sinirli**: yalniz WHERE'teki `kolon op literal` esitlik/
  aralik predikatlari; JOIN ON kosullari, fonksiyon icindeki kolonlar,
  OR dallari, `IN`, `LIKE` desenli aramalar icin oneri uretilmez. En fazla 3
  oneri.
- **Nitelik belirsizse oneri yok**: capraz sorguda niteliksiz kolon adi veya
  iki tabloda ayni ad -> hangi tablo oldugu bilinmedigi icin sessiz tahmin
  yerine oneri atlanir.
- **Plan metni tablo sayisiyla sinirli**: coklu join planinda `step N` satirlari
  SK15-07 bicimindedir; `ADVISE` bunlari oldugu gibi aktarir.
- **`SHOW IMPROVEMENTS` ve `EXPLAIN XML/YAML` hala YOK**: bu tur yalniz
  `ADVISE <select>` boslugunu kapatti; belgedeki diger G2/G3 maddeleri acik.
- **Genel olgular degismedi**: `ADVISE` (cumlesiz) hala depolama/gunluk/
  replikasyon/onbellek satirlarini uretir; bu tur onlarin mantigina dokunmadi.

**Guven:** yuksek (oneri plani yurutmenin kendi `ExecExplain` ciktisindan
geliyor, dolayisiyla plan ile yurutme ayrisamaz; SE14 plan esitligini birebir
karsilastiriyor; kirmizi kanit iki platformda ayni 7 kontrolu dusurdu; kapilar
yesil)

---

### 14.44 SK15-13 - ADVISE coklu join'de yalniz ilk iki tabloyu degerlendiriyordu (ORTA) - DUZELTILDI

**Durum:** once 289 kontrol / 0 FAIL, sonra 304 / 0.
Kirmizi: 298 PASS / 6 FAIL (Windows ve Linux birebir ayni).

**Bulgu.** SK15-12 ile gelen `ADVISE <select>`, tablo dongusunde yalniz
`ASel.FromTable` ve `ASel.Join.Table` icin `AdviseTable` cagiriyordu.
`ASel.MoreJoins` zincirindeki tablolar (3+ tablolu sorgunun ucuncu ve
sonrasi tablolari) **hic degerlendirilmiyordu**: kullanici `ADVISE` ile uc
tablolu bir sorgu sordugunda ucuncu tablo hakkinda tek satir gormuyordu ve
bunun eksik oldugu hicbir yerde yazmiyordu. Ayrica yeni ozelligin en onemli
kismi olan **join anahtarlarinin indeks durumu** hic konusulmuyordu; yani
sorgunun en pahali yeri hakkinda oneri yoktu.

Bu, SK15-12'nin kendi kapsaminda urettigi sessiz yanlis/eksik bilgidir
(SK15-01/SK15-06 ile ayni sinif: "eksik oldugunu soylememek").

**Dosya/satir**
- `VDbExecutor.pas`, `ExecAdvise` icindeki `AdviseQuery` (~satir 27015).
  Yeni `ConsiderJoinKey` (~satir 27070) ve yeniden yazilan tablo dongusu
  (~satir 27105).

**Duzeltme**
1. `ConsiderJoinKey(N, AliasR, TblR, TdR, AQualRequired)`: ON kosulunda AND
   agacini gezer, yalniz `sboEq`; **yalniz sag (yeni birlesen/probe) tarafin
   kolonu** ilgi alani. Nitelik varsa `SameText(TableQualifier, AliasR)`;
   yoksa yalniz tek tablolu/tek anlamli durumda (`AQualRequired = False`).
   `TdR.PkIndex = ci` -> cikis. `FT.TryGetIdxSource` True -> cikis.
   Aksi halde `AddRow('join', 'join kolonu indekssiz: <t>.<c>', ...)`;
   en fazla 3 join onerisi.
2. Join onerisi **bilerek "CREATE INDEX" demez**: SK15-10 olcumune gore
   esitlikli join'de hash cogu zaman daha ucuzdur, indeks tek basina yol
   degistirmez. Metin bunu acikca soyler ("indeks tek basina yol
   degistirmez: maliyet karsilastirmasi ... indeks lehine cikarsa kullanilir").
3. Tablo dongusu: FROM -> `ASel.Join` -> `ASel.MoreJoins` (nil korumali)
   sirasiyla her tablo icin `AdviseTable` + (gercek tablo ve view degilse)
   `ConsiderJoinKey`.

**Kapsam (SE15 `CaseAdviseJoin`, 15 kontrol)**
Tablolar `az1`,`az2` (id PK, k), `az3` (id PK, k, w); her biri 200 satir.
Sorgu: `az1 JOIN az2 ON az1.k = az2.k JOIN az3 ON az2.k = az3.k WHERE az3.w = 5`.

| Kontrol | Beklenen |
|---|---|
| uc tablo hazir | True |
| ADVISE SELECT 3 kolon | topic/finding/suggestion |
| ucuncu tablo istatistik satirinda | `tablo az3` |
| ikinci tablo istatistik satirinda | `tablo az2` |
| uc tablonun hepsi istatistikte | `CountTopic('istatistik') >= 3` |
| ucuncu tablo planda gorunur | plan satirinda `az3` |
| indekssiz WHERE kolonu | `indeks yok: az3.w` |
| join anahtari indekssiz (az2.k) | `join kolonu indekssiz: az2.k` |
| join anahtari indekssiz (az3.k) | `join kolonu indekssiz: az3.k` |
| join onerisi "indeks ekle" demez | `join` satirinda `CREATE INDEX` YOK |
| plan EXPLAIN ile birebir ayni | plan satirlari == EXPLAIN |
| oneri cumleyi yurutmez | 3 kolon + `oneri (yalniz bilgi)` |
| `CREATE INDEX ix_az3_k` sonrasi | az3.k satiri kalkar |
| diger join anahtari hala raporlanir | `az2.k` |
| PK join anahtarinda oneri yok | `az1.id = az2.id` -> `az2.id` YOK |

**Kirmizi kanit.** Iki satirlik mutasyon: `ConsiderJoinKey` basina
`if True then Exit;` ve MoreJoins dongusunun `begin`inden hemen sonra
`if True then Break;`.
Windows ve Linux **birebir ayni 298 PASS / 6 FAIL**. Dusenler: ucuncu tablo
istatistik onerisinde var; uc tablonun hepsi istatistik satirinda (ayrinti
`2`); indekssiz kolonda CREATE INDEX onerisi; join anahtari indekssiz (az2.k);
join anahtari indekssiz (az3.k); diger join anahtari hala raporlanir.
Negatif kontroller (plan == EXPLAIN, PK join onerisi yok, az3.k satiri kalkar,
cumleyi yurutmez) kirmizida da PASS — testin tek yonlu olmadiginin kaniti.
Linux log: `/tmp/vdb_skill15_ev_ev_advjoin_red_Fj4789`.
Yedek `build/s9/sk15p_VDbExecutor.pas`; restore `copy /y` + `fc /b` ->
"no differences encountered".

**Yesil**

| Kosu | Sonuc |
|---|---|
| Windows (`build/s9/ev_run2.sh`, fpc 3.2.4) | BUILD=0 RUN=0 **304 PASS / 0 FAIL** |
| Linux (`ev_linux.sh ev_advjoin_green`, fpc 3.2.2) | **304 / 0** (`/tmp/vdb_skill15_ev_ev_advjoin_green_YOShIC`) |
| Kapilar `build/s9/sk15j_gates.sh` | hedefli **11/11**, regresyon **9/9** (sql_features 103/0, repl_v3 268/0) |

**Olculen sinirlar**
- **Join onerisi bilincli olarak "indeks ekle" demez.** SK15-10 olcumune gore
  esitlikli join'de hash join hemen her zaman en az esit; indeks probe yalniz
  cok kucuk dis tarafta basabas. Bu yuzden metin "indeks tek basina yol
  degistirmez" der; yanlis bir "indeks ekle" tavsiyesi verilmez.
- **Yalniz iki predikat bicimi**: WHERE'te `kolon op literal` (esitlik ve
  aralik) ve ON'da `kolon = kolon` esitligi. `OR`, `IN`, `BETWEEN`, ifade
  indeksi adaylari degerlendirilmez.
- **En fazla 3 + 3 oneri**: WHERE indeks onerisi 3, join onerisi 3 ile
  sinirli (cikti sismesin).
- **Niteliksiz kolon capraz sorguda oneri uretmez**: hangi tabloya ait oldugu
  belirsizse sessiz tahmin yerine susar.
- **CTE / view / RLS**: `AdviseTable` ve `ConsiderJoinKey` yalniz gercek
  tabloda calisir; CTE ya da view sag tarafta ise o adim icin oneri yok.
- **Oneri advisory**: hicbir sey degistirmez, calistirmaz, esik/alarm yok.

**Guven:** yuksek (join onerisi olculmus maliyet gercegine dayaniyor ve
bilincli olarak yanlis tavsiye vermiyor; plan satirlari yine yurutmenin kendi
`ExecExplain` ciktisi; SE15 plan esitligini birebir karsilastiriyor; kirmizi
kanit iki platformda ayni 6 kontrolu dusurdu; kapilar yesil)



### 14.45 SK15-14 - Kapanis temizligi: EXPLAIN FORMAT XML/YAML + SHOW BUFFERPOOL/IMPROVEMENTS (DUSUK) - UYGULANDI

**Durum:** once 304 kontrol / 0 FAIL, sonra 332 / 0.
Kirmizi: 320 PASS / 12 FAIL (Windows ve Linux birebir ayni).

**Bulgu.** SKILL15 belgesi `EXPLAIN FORMAT XML`, `EXPLAIN FORMAT YAML`,
`SHOW BUFFERPOOL` ve `SHOW IMPROVEMENTS` adlarini geciyordu; kod bunlari
sunmuyordu:

1. `TSqlExplainStmt` yalniz `FormatJson: Boolean` tasiyordu, yani ikinci bir
   bicim eklemek alan eklemeyi gerektiriyordu; `EXPLAIN FORMAT XML` ve
   `FORMAT YAML` sozdizimi hatasi veriyordu. `tests/sql_features` SF10 bu eski
   davranisi "kontrollu hata" olarak SABITLEMISTI.
2. `SHOW BUFFERPOOL` parser'da yoktu; `SHOW STATS` icindeki `cache_*` /
   `page_flush_*` satirlari ayni bilgiyi tasidiği halde belgede gecen adla
   erisilemiyordu.
3. `SHOW IMPROVEMENTS` parser'da yoktu; `ADVISE` ayni veriyi uretiyordu.

Bu bir yanlis soz degil, **eksik yuzeydir**; yeni davranis/olcum gerekmez.
Bu yuzden kapsam "ayni veriye en az kodla bagla" olarak tutuldu.

**Dosya/satir**
- `VDbAst.pas`: yeni `TSqlExplainFormat = (efText, efJson, efXml, efYaml)`;
  `TSqlExplainStmt.Format` (`FormatJson` kaldirildi); `TAdminKind`a
  `admShowBufferPool`.
- `VDbParser.pas`: `EXPLAIN FORMAT JSON|XML|YAML` (baska bicim acik hata);
  `SHOW BUFFERPOOL`; `SHOW IMPROVEMENTS` -> `admAdvise`; SHOW hata metni
  guncellendi.
- `VDbExecutor.pas`: `XmlE`, `YamlQ`, `BuildXml`, `BuildYaml`, `BuildJson`;
  `ExecShowBufferPool` (+ dispatch); `ExecExplain` bicim dali.
- `tests/skill15_evidence/skill15_evidence.lpr`: SE16 `CaseExplainFormats`.
- `tests/sql_features/sql_features.lpr`: SF10 XML beklentisi guncellendi.

**Duzeltme**
1. `FormatJson` yerine `Format: TSqlExplainFormat`. Uc bicim de **ayni** plan
   satirlarini verbatim tasir; dugum agaci, tahmini cost veya ikinci bir plan
   kopyasi URETILMEZ. JSON zarfi degismedi (`format:"vdb-explain-1"`), eski
   JSON ciktisi birebir korunur.
2. XML zarf: `<?xml version="1.0" encoding="UTF-8"?>` + tek
   `<explain format="vdb-explain-1" analyze="true|false" ...>` belgesi; her
   plan satiri bir `<line>` ogesi. `& < > " '` kacilir; XML 1.0'da gecersiz
   denetim karakterleri (tab/LF/CR disinda `< 32`) bosluga cevrilir. ANALYZE
   sayilari yoksa `actual_rows`/`execution_ms` niteligi YAZILMAZ (XML'de null
   yoktur); bunun yerine `analyze="false"` durur.
3. YAML zarf: `format:`, `analyze:`, `actual_rows:`/`execution_ms:` (`null`
   olabilir) ve `plan:` listesi. Her plan satiri cift tirnakli skaler olarak
   yazilir (JSON kacis kurallari), boylece `:` / `-` / `#` plan metnini
   bozamaz.
4. `SHOW BUFFERPOOL`: `name|value` iki kolon, `SHOW STATS`in v3 dalindaki
   `cache_hits`, `cache_misses`, `cache_hit_ratio`, `cache_pool_pages`,
   `cache_pool_used`, `cache_dirty_pages`, `page_flushes`, `page_flush_pages`,
   `page_flush_last_ms`, `page_flush_duration_ms_total` satirlari (10).
   **Ayni `GetCacheStats`** kaynagi; ikinci olcum yok. `Supported=False` ise
   uydurma sifir yerine `ecUnsupported`.
5. `SHOW IMPROVEMENTS`: yeni komut/olcum EKLENMEZ; parser'da `admAdvise`ya
   eslenir, `ADVISE` ile ayni `topic|finding|suggestion` ciktisini verir.

**Kapsam (SE16 `CaseExplainFormats`, 28 kontrol)**
Tablo `e1` (id PK, v), 50 satir; `WHERE v = 3`.

| Kontrol | Beklenen |
|---|---|
| tablo hazir | True |
| duz EXPLAIN plan uretir | bos degil |
| duz EXPLAIN zarf icermez | `<explain` ve `"format"` YOK |
| JSON format surumu | `"format":"vdb-explain-1"` |
| JSON analyze=false | var |
| JSON plan satiri verbatim | duz plan metni JSON icinde aynen |
| JSON actual_rows null | var |
| XML bildirim ile baslar | `<?xml ...?>` konum 1 |
| XML explain zarfi | `<explain format="vdb-explain-1" analyze="false"` |
| XML plan satiri verbatim | `<line>` + duz plan + `</line>` |
| XML tek plan satiri | `<line>` sayisi 1 |
| XML `"<"` kacisi | `v &lt; 3` |
| XML ham `"< 3"` kalmaz | ham dizi YOK |
| XML analyze=true | var |
| XML actual_rows niteligi | var |
| XML Actual Rows satiri | `<line>Actual Rows: ` |
| YAML format surumu ile baslar | `format: "vdb-explain-1"` konum 1 |
| YAML plan listesi | `plan:` |
| YAML plan satiri cift tirnakli | `  - "<duz plan>"` |
| FORMAT CSV reddedilir | hata metni `JSON, XML veya YAML` |
| BUFFERPOOL iki kolon | name/value |
| BUFFERPOOL 10 gercek sayac | 10 satir |
| BUFFERPOOL adlari STATS alt kumesi | cache_/page_flush_ adlari STATS'da var |
| BUFFERPOOL havuz sayfa sayisi STATS ile ayni | deger esit |
| BUFFERPOOL isabet orani kendi sayaclarindan | hits/misses -> `0.0000` |
| IMPROVEMENTS uc kolon | topic/finding/suggestion |
| IMPROVEMENTS ADVISE ile ayni satir sayisi | esit |
| IMPROVEMENTS oneri mesaji | `oneri (yalniz bilgi)` |

**Kirmizi kanit.** `ExecExplain` bicim dalinda `efXml` ve `efYaml` dallari
`BuildJson`a yonlendirildi (iki satirlik mutasyon).
Windows ve Linux **birebir ayni 320 PASS / 12 FAIL**. Dusenler: XML bildirim
ile baslar; XML explain zarfi; XML plan satiri verbatim; XML tek plan satiri;
XML "<" kacisi; XML ham "< 3" kalmaz; XML analyze=true; XML actual_rows
niteligi; XML Actual Rows satiri; YAML format surumu ile baslar; YAML plan
listesi; YAML plan satiri cift tirnakli.
Negatif/ailesi farkli kontroller (JSON zarfi, CSV reddi, BUFFERPOOL 5,
IMPROVEMENTS 3, duz EXPLAIN 3) kirmizida da PASS — testin tek yonlu olmadigi
kaniti. Linux log: `/tmp/vdb_skill15_ev_red16_rCDIBO`.
Yedek `build/s9/VDbExecutor.pas.bak_sk1514`; restore `copy /y` + `fc /b` ->
"no differences encountered".

**Yesil**

| Kosu | Sonuc |
|---|---|
| Windows (`build/s9/ev_run2.sh`, fpc 3.2.4) | BUILD=0 RUN=0 **332 PASS / 0 FAIL** |
| Linux (`ev_linux.sh close_green16`, fpc 3.2.2) | **332 / 0** (`/tmp/vdb_skill15_ev_close_green16_uiFtor`) |
| Kapilar `build/s9/sk15j_gates.sh` | hedefli **11/11**, regresyon **9/9** (sql_features 105/0, repl_v3 268/0) |

**Olculen sinirlar**
- **Dugum agaci yok.** Uc bicim de ayni duz plan satirlarini tasir; XML/YAML
  "gercek plan agaci" izlenimi vermez, `format` surumu `vdb-explain-1` kalir.
- **XML tek belge**: kok `<explain>`; plan satiri metni VERBATIM, yalniz XML
  kacisi uygulanir. ANALYZE yokken `actual_rows` niteligi yoktur.
- **YAML cift tirnakli skaler**: JSON kacis kurallari kullanilir; tum plan
  satirlari guvenli. `actual_rows`/`execution_ms` ANALYZE yokken `null`.
- **BUFFERPOOL ikinci olcum acmaz**: `SHOW STATS` ile ayni `GetCacheStats`
  degerlerini okur. Motor desteklemiyorsa (v2) sifir uydurmaz, acik hata verir.
  `zone_pruned_pages` ve plan/auto-analyze sayaclari BUFFERPOOL kapsaminda
  DEGILDIR (onbellek/sayfa havuzu degil).
- **IMPROVEMENTS yeni komut degil**: `ADVISE`nin takma adi; cikti ve mesaj
  birebir ayni kaynaktan.
- **Eski beklenti degisti**: `sql_features` SF10 artik XML'in kabul edildigini
  ve `FORMAT CSV`nin reddedildigini dogrular (eski "XML hata" beklentisi
  sozlesme degisikligiyle guncellendi; test gevsetilmedi, tersine 1 -> 3
  kontrol).

**Guven:** yuksek (uc bicim ayni plan satirlarini tasiyor; XML kacisi ve YAML
skaleri testle dogrulandi; BUFFERPOOL sayaclari `SHOW STATS` ile ayni
kaynaktan ve havuz sayfa sayisi esitligi kontrol edildi; kirmizi kanit iki
platformda ayni 12 kontrolu dusurdu; kapilar yesil).

## 15. SKILL16 - Events/Jobs es zamanlilik, dayaniklilik ve sifreleme

**Durum:** UYGULANDI. Iki platformda yesil; **bes mutasyonla** kirmizi kanit
alindi ve geri alindi. Sartname §9.7 "commit/push yapma" diyordu; kullanici
acikca onayladi ("onayliyorum") ve ilk tur tek commit olarak `origin main`e
gonderildi (`57fd65d`). Bu bolumdeki **inceleme turu 2 ve 3** duzeltmeleri
ayri commit'tedir.

### 15.1 Kapsam ve tasarim karari

SKILL16 dort dilimden olusuyordu: (A) es zamanlilik + dayaniklilik, (B)
sifreleme, (C) job sozlesmesi, (D) kalici test kapisi + rapor. Onceki turlarda
G4 (job) ve G5 (event) icin ayrilan defterlerin **paylasilan bir yazim yolu ve
surec kilidi yoktu**: iki thread/surec ayni dosyaya yazdiginda kayip guncelleme,
yarim dosya ve sessiz veri kaybi mumkundu. Ayrica event verisi duz metindi.

Karar: **tek yazim yolu + tek kilit**. Tum defterler (events, subs, jobs,
repl_v3) `VDbSync.VDbStoreWriteLines` uzerinden yazilir; mutasyon oncesi
`TVdbStoreLock` alinir ve defter **diskten taze** yuklenir.

### 15.2 Bulgular ve duzeltmeler

1. **Ortak yazim yolu (`VDbSync.pas`).** `VDbStoreWriteLines` (~1059):
   benzersiz `.tmp` (`VDbTempPath`) + fsync + eski dosyayi `.bak` + atomik
   `VDbReplaceFile` + dizin fsync. Events/Jobs/ReplV3 icindeki yerel
   "tmp -> bak -> rename" kopyalari **kaldirildi** (iki uygulama riski yok).
2. **Surec kilidi (`VDbSync.pas` `TVdbStoreLock`, ~1218).** `<defter>.lock`
   dosyasi uzerinde; 10 000 ms timeout. Kilit alinamazsa **fail-closed**
   (`BeginWrite` False, mutasyon yok). Kilit altinda `Load` ile taze durum
   okunur; bellek/disk kendini duzeltir.
3. **Events sifreleme (`VDbEvents.pas`).** Amac-bagli anahtar turetmeli
   (`VDBEVT-ENC-v1` / `VDBEVT-MAC-v1`) **AES-256-CTR + HMAC-SHA256**
   (encrypt-then-MAC). Zarf `VDBEVTENC 1` / `VDBSUBSENC 1`; `keyid`, CSPRNG
   16 bayt nonce ve MAC satiri. **MAC once dogrulanir**, sonra cozulur; hata
   fail-closed (duz metin fallback YOK). Sifreli depoda duz metin yalniz acik
   `MigratePlaintext` ile okunur.
4. **`EvBytesStr` hata (kritik).** `B[i]` (0 tabanli dizi) yerine `B[i-1]`
   kullanilmaliydi; yoksa cozum ilk bayti kaybediyor ve baslik `DBEVENTS 1`
   oluyordu. Duzeltildi; T7/T8/T9'daki 8 yanlis hatanin kaynagi buydu.
5. **Job defteri V2 (`VDbJobs.pas`).** Baslik `VDBJOBS 2`, 11 alan (onceki
   9'a `run_id`, `run_state` eklendi). `VDBJOBS 1` okunur, yazim her zaman V2.
   `RunDue` kilit altinda; is `running` isaretlenir, RunId yazilir; cokme
   sonrasi yarim is "yarim kaldi" olarak gorunur ve tekrar calismaz.
   **Duzeltme (tur 2):** `RunId` bir **kimliktir**, tekillestirme mekanizmasi
   DEGILDIR; kod onu yalniz yazar, karsilastirmaz. Cift calistirmayi
   engelleyen sey **kilit + diskten taze yukleme**dir (ikinci host kilit
   altinda `LastRunUnix`i guncel gorur). Sahte exactly-once iddiasi yoktur.
6. **Bozuk defter sessizce ezilmez.** `Save` basligi gecersizse reddeder;
   tek istisna `.bak` kurtarma sonrasi onarimdir (`FRecoveredFromBak`).
7. **Anahtar kaynagi.** `IVdbBackend` arayuzune metot **eklenmedi**; yeni
   `IVdbStoreKeyProvider` (GUID `{7C1E4B92-3D5A-4F87-A6E2-9B0D5C3F8A21}`)
   ile `VDbBackendV3.GetStoreKey` alinir; `VDbExecutor` bunu event deposuna
   gecirir.
8. **Backend/executor kilit disiplini.** `Create/Drop/AlterJob`
   `BeginWrite` + mutate + `Save`; EventStore'un Publish/Subscribe/
   Unsubscribe/Poll yollari `BeginWrite` kilitlidir.

#### 15.2.1 Inceleme turlari 2-3 (bagimsiz kod incelemesi + kendi incelemem)

Sartname §1.1 "Load, Publish, Subscribe, Unsubscribe, Poll, **SaveEvents,
SaveSubs**" ve §3 "Load/Add/Remove/SetEnabled/Save/RunDue" ifadelerini
**harfiyen** istiyordu. Tur 1'de yalniz mutasyon yollari kilitliydi; asagidaki
maddeler bu bosluk ve bagimsiz incelemede cikan gercek kusurlardir. 17 ve 18
numarali maddeler tur 3'te (bu incelemenin devami) bulunup duzeltildi.

9. **`Load`/`SaveEvents`/`SaveSubs`/`MigratePlaintext` kilitsizdi.** Artik
   hepsi ortak kilidi alir. Ayni surecte kilit zaten tutuluyorsa (or.
   `Publish` -> `SaveEvents`, `BeginWrite` -> `Load`) ikinci kez dosya kilidi
   **alinmaz**: Windows `LockFileEx` tutamac basina, POSIX `flock` acik dosya
   tanimi basina calisir; ayni surecten ikinci tutamac kendisiyle catisirdi.
   Bunun icin `VDbSync.VDbStoreLockHeld(path)` eklendi (tutulan yollar
   defteri). Boylece cagiranlar degismeden calisir, disaridan yapilan
   `SaveEvents`/`Save` cagrilari da kilitlidir.
10. **Job defteri `Load`/`Save`/`Add`/`Remove`/`SetEnabled` kilitsizdi.**
    Artik her biri: kilit yoksa `kilit -> diskten taze yukle -> degistir ->
    yaz -> birak`; kilit zaten tutuluyorsa yalniz bellegi degistirir
    (cagiranin `Save`'i yazar). Bu, `VDbExecutor` ve testlerin
    `BeginWrite + Add + Save` akisini bozmadan §3'u karsilar.
11. **Surec ici kilit fazla kabadir (gercek kusur).** Once tek global kritik
    bolum `Acquire`dan `Release`e kadar tutuluyordu; kilit altinda uzun suren
    bir is (or. `VACUUM`) **ilgisiz** defterleri de sinirsiz bloke ediyordu
    (10000 ms timeout yalniz surecler arasi dosya kilidi icin gecerliydi).
    Artik kritik bolum **yol basina** (`GPathLocks`, 64 yuva, bosalan yuva
    yeniden kullanilir). Olay gunlugu ile is defteri birbirini beklemez.
12. **`CopyBak` tutamac sizintisi (gercek kusur).** Boyut uyusmazliginda
    `Exit`, `src`/`dst` `Free`lerini atliyordu; Windows'ta acik tutamac
    silinemeyen `.tmp` copu birakiyordu. Govde `try..finally` icine alindi.
13. **`tmpOk` baslatilmiyordu.** Hata yolunda "tmp sil" karari cop degere
    bagliydi (basarili yazimdan sonra dosya silinebiliyordu). `tmpOk := False`
    ve `replaced := False` acikca atanir.
14. **`VDbStoreWriteLines` O(n^2) biriktirme.** `data := data + satir` yerine
    iki gecis (uzunluk toplami + `SetLength` + `Move`). Not: her `Publish`
    yine tum gunlugu yeniden yazar (mimari sinir, VDB_EVENTS_MAX = 100000).
    Linux'ta `LineEnding[1]` **derlenmez** (Unix RTL'de karakter sabiti);
    bu yuzden `eol: string` yerel degiskeni kullanilir.
15. **Migration duz metin `.bak` sizintisi (gercek kusur, guvenlik).**
    `VDbStoreWriteLines` yeni dosyayi yazarken **onceki** ana dosyayi `.bak`a
    kopyalar; ilk migration yaziminda onceki dosya hala duz metindir, yani
    sifreli depoda `vdb_events.log.bak` duz metin kalirdi. Dosya silme
    yasak oldugu icin `.bak` silinemez; `MigratePlaintextCore` ikinci bir
    yazim yapar ve `.bak` sifreli ana dosyanin kopyasi olur. Test bunu
    dogrular (T9, 4 yeni kontrol).
16. **`VdbJobParseIntervalSec` Int64 tasmasi.** `num * n` tasip negatife
    donerek ust siniri atlayabiliyordu; kontrol `num > MAX div n` oldu.
17. **Tutulan kilit defteri SUREC duzeyindeydi, THREAD duzeyinde degil
    (gercek yaris, tur 3).** A thread'i kilidi tutarken B thread'i public
    `SaveEvents`/`SaveSubs`/`Load` cagirirsa "kilit bizde" sanip **kilitsiz**
    yazardi; ayni defteri iki thread es zamanli bozabilirdi. Duzeltme:
    `TVdbHeldLockRec`e `Owner: TThreadID` eklendi, `HeldLockAdd/Remove` sahibi
    de karsilastirir, `VDbStoreLockHeld` yalniz **ayni thread** icin True doner.
    Baska thread normal yoldan kilit ister (yol basina kritik bolumde bekler).
18. **Bagimsiz `SaveEvents`/`SaveSubs` kilidi aliyor ama DISKTEN TAZE
    YUKLEMIYORDU (gercek veri kaybi yolu, tur 3).** Cagiranin bayat (or. bos)
    bellek goruntusu diski ezip sessiz kayip yaratabiliyordu; §1.1'in
    "kilit -> taze yukle -> isle -> yaz" sirasini ihlal ediyordu. Duzeltme:
    kilidi kendisi alan dal artik once `LoadCore(False)` calistirir. Kilit
    zaten tutuluyorsa (`Publish`/`Subscribe` icinden) cekirdek dogrudan
    calisir, davranis degismez.

### 15.3 Degisen dosyalar

Pascal kaynaklari:
- `VDbSync.pas` - `VDbTempPath`, `VDbReplaceFile`, `VDbStoreWriteLines`,
  `TVdbStoreLock` (Acquire/Release), `VDbStoreLockHeld` (tutulan kilit yolu
  defteri), yol basina kritik bolum yardimcilari (`PathLocksInit`,
  `PathLockGet`, `PathLockPut`), test kancalari
  (`VdbStoreWriteFailBeforeReplace`, `VdbFlushDirForceFail`).
- `VDbEvents.pas` - sifreleme katmani, `SaveOne`/`LoadOne`, `.bak` kurtarma,
  `Load(AMigratePlain)`, `MigratePlaintext`, `LoadCore`/`SaveEventsCore`/
  `SaveSubsCore`/`MigratePlaintextCore` (kilit alinmisken calisan cekirdekler),
  kilitli mutasyonlar, `EvBytesStr` duzeltmesi.
- `VDbJobs.pas` - V2 defter, `BeginWrite`, V1+V2 okuma, `.bak` kurtarma,
  guard'li `Save`, kilitli `RunDue`, yarim is kurtarma, `LoadCore`/`SaveCore`/
  `AddCore`/`RemoveCore`/`SetEnabledCore`.
- `VDbReplV3.pas` - yazim `VDbStoreWriteLines`e delege edildi.
- `VDbBackendApi.pas` - `IVdbStoreKeyProvider`.
- `VDbBackendV3.pas` - `GetStoreKey`.
- `VDbExecutor.pas` - `EventStoreKey`, 5 Create cagrisi, job mutasyon kilidi.

Test kaynaklari:
- `tests/events_jobs_concurrency/ejc.lpr` - **yeni** paket (T1-T18).
  T17 kilit kaydinin thread duzeyinde olmasini, T18 bagimsiz `SaveEvents`in
  yazmadan once diskten taze yuklemesini dogrular.
- `tests/repl_v3/repl_v3_stress.lpr` - kisa deterministik `gate` modu
  (12 dongu + 4 es zamanli PUMP, 200 tasima).
- `tests/run_gates.sh` - `repl_v3_stress` ve `events_jobs_concurrency`
  kalici kapilari.

### 15.4 Test sonuclari (ayri ayri)

| Paket | Windows (fpc 3.2.4) | Linux/WSL (fpc 3.2.2) |
|---|---|---|
| `ejc.lpr` T1-T18 | BUILD=0, RUN=0, **105 PASS / 0 FAIL** | BUILD=0, RUN=0, **105 PASS / 0 FAIL** |
| Mevcut suite | **332 PASS / 0 FAIL** | **332 PASS / 0 FAIL** |
| `repl_v3_stress gate` | RUN=0, **PASS** (loops ~303 ms) | RUN=0, **PASS** (loops ~3999 ms) |
| Hedefli kapilar (11) | **11/11 PASS** | - |
| Regresyon kapilari (9) | **9/9 PASS** (sql_features 105/0, repl_v3 268/0) | - |

`ejc` kapsami: iki thread PUBLISH (T1), iki surec PUBLISH (T2), iki surec POLL
(T3), PUBLISH sirasinda kill (T4), POLL sirasinda kill (T5), bozuk dosya/.bak
ve sifreli govde fail-closed (T6), sifreli CANARY + yanlis anahtar (T7/T8),
es zamanli job Add (T9), iki host ayni isi ayni anda calistiramaz (T10), RunDue
kill sonrasi yarim is (T11), yazim hatasi fail-closed (T12), bozuk job defteri
uzerine yazilmaz (T13/T14), `.bak` kurtarma (T15), SQL yuzeyi (T16),
migration (duz metin -> sifreli, `.bak` dahil), kilit kaydinin thread
kapsamasi (T17) ve bayat bellek ezmesi (T18) kontrolleri. SKIP/NOTRUN yoktur;
105 kontrolun tamami PASS. Tur 1'de 91 kontrol vardi; tur 2'de migration
`.bak` sizintisi icin 4, tur 3'te T17/T18 icin 10 kontrol eklendi.

**Kapsam disi birakilan (durustce):** `tests/run_gates.sh` icindeki ~120 kapinin
**tamami** uctan uca kosulmadi; yalniz iki yeni kapi + 11 hedefli + 9 regresyon
kapisi kosuldu. Diger kapilar degismedi diye varsayilmadi, "kosulmadi" sayilir.

### 15.5 Kirmizi kanit (negatif kontroller)

| Mutasyon | Dusen kontroller | Sonuc |
|---|---|---|
| `TVdbStoreLock.Acquire` basina `if True then Exit` (kilit devre disi) | T1 iki thread PUBLISH hatasiz, T1 50 olay kalici | **25 / 50**; "Dosya baska bir islem tarafindan kullaniliyor" |
| `if not EvMacEqual(...)` -> `if False then` (MAC dogrulamasi kapali) | T6 sifreli govde bozulunca fail-closed; T8 degistirilmis dosya reddedilir; T8 tamper mesaji MAC | 3 FAIL |
| `MigratePlaintextCore` ikinci yazim cifti `if False and not ...` (migration `.bak` korumasi kapali) | T9 olay .bak duz metin degil; T9 olay .bak sifreli baslik; T9 abonelik .bak duz metin degil | 3 FAIL (`.bak` olusuyor ama duz metin kaliyor) |
| `VDbStoreLockHeld` sahiplik kontrolu kaldirildi (kilit defteri surec duzeyine indi) | T17 baska thread kilit BIZDE gormez | 1 FAIL (baska thread kilitsiz yazardi) |
| Bagimsiz `SaveEvents`ten `LoadCore(False)` cikarildi (taze yukleme kapali) | T18 taze yuklemede 2 olay korunur | 1 FAIL (`[0 / 2]`; bos bellek diski ezdi) |

Bes mutasyon da geri alindi; restore sonrasi iki platformda **105/0** tekrar
teyit edildi. Testler tek yonlu degildir: her mutasyonda ilgisiz kontroller
PASS kaldi (ornegin migration mutasyonunda 92, T17/T18 mutasyonlarinda 104
kontrol PASS'ti).

### 15.6 Olculen sinirlar (gizlenmiyor)

- **Teslimat sozlesmesi at-least-once**, exactly-once DEGIL. Push yoktur;
  abone kendi imlecinden POLL eder, ayni olay yeniden gelebilir.
- **Kilit dosyalari kalicidir** (`vdb_events.log.lock`, `vdb_jobs.txt.lock`)
  DB dizininde kalir; dizin icerigini tam listeleyen eski araclar etkilenebilir.
- **Dir-fsync hatasi replace SONRASINA denk gelebilir**: yazim basarisiz
  raporlanir ama yeni dosya yerinde kalabilir (atomik geri alma yok). Bu yuzden
  "eski dosya kesin korunur" iddiasi yalniz replace ONCESI hata icin gecerlidir.
- **`.bak` kurtarma sonrasi onarim istisnasi**: basligi gecersiz ana defter
  normalde ezilmez; yalniz `.bak`'tan basariyla kurtarilan defter onarim
  amaciyla yazilabilir.
- **MAC hatasinda `.bak` denenmez (bilincli)**: `.bak` kurtarma yalniz
  *basligi gecersiz* ana dosya icin devreye girer. Sifreli govde MAC
  dogrulamasindan gecemezse bu **kurcalama** sayilir ve fail-closed'dur;
  `.bak`a dusmek kurcalamayi gizlerdi (T8 tam olarak bunu yasaklar).
- **Ana dosya YOKSA `.bak`tan kurtarma yoktur**: defter bos acilir. Atomik
  replace ana dosyayi "kaybetmez"; dosyanin yoklugu disaridan silme/bozma
  isaretidir, sessiz kurtarma yapilmaz.
- **`EvHexQWord` gecersiz girdide 0 dondurur**: keyid ayristirmasi icin
  zararsizdir cunku butunlugu MAC korur, ama taninmayan anahtar kimligi
  "0" gibi gorunur.
- **Olay gunlugu ve abonelik dosyasi ayni turetilmis anahtarlari ve nonce
  uzayini paylasir**: ikisi de ayni DB anahtarindan amac etiketiyle turetilir;
  ayni anahtar/nonce cifti iki dosyada da gorulebilir (CTR+HMAC altinda
  guvenlik kaybi yaratmaz, ama tam bagimsizlik iddia edilmez).
- **Her `Publish` tum gunlugu yeniden yazar**: yazim yolu butun dosyayi
  uretir (VDB_EVENTS_MAX = 100000 satir). O(n^2) birlestirme kaldirildi ama
  O(n) tam yeniden yazim mimari sinir olarak kalir.
- **`MigratePlaintext` uretimde cagiran YOK (acik bosluk)**: yalniz Pascal
  API'sidir; SQL/CLI yuzeyi eklenmedi. Sifreli depoya gecis bugun ancak
  uygulama koduyla yapilabilir. Testleri (T9) vardir, kullanici erisimi yoktur.
- **Yol basina kilit yuvasi 64'tur**: ayni anda 64 farkli defter yolu
  kilitlenebilir; bosalan yuva yeniden kullanilir. 64'ten fazla *es zamanli*
  farkli defter ayni surecte denenirse fail-closed hata verir.
- **Sifreleme AES-256-CTR + HMAC-SHA256**; `VDbCryptoCore`da GCM yok. Nonce
  CSPRNG'dir; anahtar rotasyonu ve eski anahtarla okuma kapsam disidir.
  Anahtar yalniz `IVdbStoreKeyProvider`den gelir; anahtar yoksa duz metin depo
  kullanilir (acik tercih), yanlis anahtar fail-closed'dur.
- **Zamanlayici yok**: `RunDue` host tarafindan cagrilmalidir; motor kendi
  kendine tetiklemez.
- **Uzun soak ayri komuttur**: `run_gates.sh` yalniz kisa deterministik
  `gate` modunu kosar (hiz esigi yok).
- Windows'ta `cthreads` gerekmez; WSL ObjFPC'de `{$IFDEF UNIX} cthreads`
  zorunludur (yoksa "Runtime error 232").

## 16. SK20 - Olay gunlugu sifreleme gecisi icin uretim yuzeyi (MIGRATE EVENTS)

**Durum:** UYGULANDI. Iki platformda yesil (122/0). Bir mutasyonla kirmizi
kanit alindi ve geri alindi. **Commit/push bu bolum icin ayrica onay ister**
(kullanici onayi olmadan gonderilmedi).

### 16.1 Bosluk (neden gerekliydi)

§15.6'da durustce yazildigi gibi `TVdbEventStore.MigratePlaintext` yalniz
Pascal API'siydi: ne SQL ne CLI yuzeyi vardi, tek cagiran test dosyasiydi.
Yani duz metin bir veritabaninda olay gunlugu pratikte sifreliye
alinamiyordu; SKILL16'nin sifreleme katmani ancak yeni (sifreli) DB'lerde
isin goruyordu. SK20 bu boslugu kapatir.

### 16.2 Yuzey ve sozdizimi

```
MIGRATE EVENTS
MIGRATE EVENTS TO ENCRYPTED
```

- Ikinci bicim, acik niyeti zorunlu kilan esdeger yazimdir; `TO` sonrasi
  yalniz `ENCRYPTED` kabul edilir, baska bir sozcuk `ecSyntaxError` verir.
- Komut `TSqlAdminStmt` (`admMigrateEvents`) uzerinden AST + yurutucu
  yolundan gecer; `TVSqlExecutor.ExecMigrateEvents` calisir.
- Anahtar **veritabanindan** gelir (`EventStoreKey` -> `IVdbStoreKeyProvider`
  -> `GetStoreKey`). Ek bir anahtar parametresi yoktur; boylece anahtar
  SQL metnine ya da gunluge sizmaz.
- **Cozme (decrypt) yuzeyi bilincli olarak YOKTUR**: guvenlik dusuren bir
  komut sunulmaz.

### 16.3 Fail-closed kurallari (gizlenmiyor)

| Durum | Davranis |
|---|---|
| Veritabani sifreli degil (anahtar bos) | `ecInvalidArgument`: "olay gunlugu sifrelemesi icin veritabani anahtari gerekli (veritabani sifreli degil)" |
| Depo zaten sifreli | `Affected = 0`, mesaj "olay gunlugu zaten sifreli; degisiklik yapilmadi" (idempotent) |
| Migration basarisiz | `ecIOError`: "olay gunlugu tasinamadi: <neden>"; eski gecerli dosya korunur (T9 ayni sozlesmeyi dogrular) |
| Basarili | `Affected = 1`, mesaj "olay gunlugu sifreliye tasindi (olay=N)" |
| Duz metin fallback | YOKTUR; sifreli depo duz metni sessizce kabul etmez (T9) |

Dosya var mi/yok mu ayrimi icin `TVdbEventStore.StoreEncrypted` eklendi:
yalnizca `vdb_events.log` basligini (`VDBEVTENC 1`) okur; dosya yok ya da
okunamiyorsa `False` doner ve komut normal migration yolunu dener (o yol da
fail-closed'dur). Buyuk gunluk bellege alinmaz.

### 16.4 Bu turda bulunan gercek kusur (SK20-01)

Testler yazildiktan sonra `MIGRATE EVENTS` **calismadi**: yurutucuya hic
ulasmadan

```
EVDbException: MIGRATE VERIFY veya MIGRATE TO v3 bekleniyor (bulunan: EVENTS)
```

hatasi geliyordu. Kok neden: `VDbSql.pas` icindeki **TVSql admin hizli yolu**
(`TVSql.Exec`, ~satir 4670) `MIGRATE` sozcugunu AST/parser yolundan **once**
yakaliyor ve yalniz `VERIFY` / `TO v3` bicimlerini kabul ediyordu. Parser'a
eklenen dal bu yuzden SQL metni icin **erisilemezdi** (Pascal AST'si elle
kurulsa calisirdi; bu da hatayi gizleyebilirdi).

Duzeltme: `MIGRATE` dalinda her kabul edilen bicim kendi `Exit`'ini alir;
`EVENTS` icin **Exit YOKTUR**, bloktan cikilir ve cumle genel yol (plan
onbellegi + `FParser.ParseEx` + `FExecutor.Execute`) uzerinden yurutulur.
Hata mesaji da guncellendi: "MIGRATE VERIFY, MIGRATE TO v3 veya MIGRATE
EVENTS bekleniyor (bulunan: X)".

Bu, "test gecmiyorsa once gercek kok nedeni bul" kuralinin somut ornegidir:
test gevsetilmedi, parser degil **cagri zincirinin ustu** duzeltildi.

### 16.5 Degisen dosyalar

- `VDbAst.pas` - `TAdminKind`a `admMigrateEvents` (Turkce gerekce yorumuyla;
  "cozme yuzeyi yoktur" notu dahil).
- `VDbParser.pas` - ana deyim dagitimina `MIGRATE` dali (ikinci sozcuk
  `EVENTS` olmak zorunda) + `ParseAdmin` icinde `MIGRATE EVENTS [TO ENCRYPTED]`.
- `VDbSql.pas` - admin hizli yolundaki `MIGRATE` dali: `EVENTS` icin
  AST yoluna birakma (SK20-01).
- `VDbEvents.pas` - `TVdbEventStore.StoreEncrypted` (baslik okuma, fail-safe).
- `VDbExecutor.pas` - `ExecMigrateEvents` bildirimi, dagitim kaydi ve govdesi.
- `tests/events_jobs_concurrency/ejc.lpr` - **T19** (14 kontrol) + baslik
  kapsam listesi (19 senaryo).

### 16.6 Test sonuclari (ayri ayri)

| Test | Windows (fpc 3.2.4, i386-win32) | Linux (fpc 3.2.2, x86_64, WSL) |
|---|---|---|
| `tests/events_jobs_concurrency/ejc.lpr` T1-T19 | BUILD=0, RUN=0, **122 PASS / 0 FAIL** | BUILD=0, RUN=0, **122 PASS / 0 FAIL** |

T19 kontrolleri: duz metin hazirlik (yukleme/publish/abonelik/baslik/sir ham
dosyada), `MIGRATE EVENTS` (Affected=1), ikinci cagri idempotent (Affected=0),
"zaten sifreli" mesaji, migration sonrasi sirlarin ham dosyada **bulunmamasi**,
sifreli basliklar (olay + abonelik), verinin korunmasi (olay/abonelik/yuk
aynen), anahtarsiz DB'de komutun **reddedilmesi**, reddedilen komutun dosyayi
**degistirmemesi**. SKIP/NOTRUN yoktur.

### 16.7 Kirmizi kanit (negatif kontrol)

| Mutasyon | Sonuc |
|---|---|
| `ExecMigrateEvents` icinde `if not st.MigratePlaintext(err)` -> `if False and not ...` (migration etkisiz) | **9 FAIL**: "ikinci cagri idempotent", "ikinci cagri mesaji zaten sifreli", "migration sonrasi sir ham dosyada YOK", "sifreli baslik", "abonelik sifreli baslik", "yuklenir", "olay korunur [0 / 1]", "yuk aynen", "abonelik korunur [0 / 1]"; 113 kontrol PASS kaldi |

Mutasyon geri alindi; iki platformda yeniden **122/0** alindi. Ilgisiz
kontrollerin PASS kalmasi testlerin tek yonlu olmadigini gosterir.

### 16.8 Olculen sinirlar (gizlenmiyor)

- Komut **veritabani dizini basina** calisir; her DB icin ayri kosulmalidir.
  Toplu/otomatik gecis yoktur.
- Anahtar yalniz backend'den gelir; sifreli olmayan DB'de komut **calismaz**
  (bilincli). "Anahtarsiz sifrele" diye bir sey yoktur.
- **Yetki kontrolu yoktur**: `PUBLISH`/`SUBSCRIBE` gibi mevcut olay
  yuzeyleriyle ayni sekilde ayricalik istemez. Rol tabanli kisitlama bu
  turda eklenmedi.
- Migration **tek yonludur**; cozme komutu bilincli olarak sunulmaz.
- Basarisizlikta eski dosya korunur (T9), ancak `.bak`taki duz metin riski
  §15.2.1/15.6'da anlatildigi gibi ikinci yazimla kapatilmistir.
- Migration surerken **surec oldurulurse** depo ya tamamen duz metin ya da
  tamamen sifreli kalir (atomik replace); T9'un cocuk-surec kontrolu bunu
  dogrular. Yarim/karisik bicim uretilmez.
- Uzun gunluklerde migration tum dosyayi yeniden yazar (O(n)); ilerleme
  gostergesi/parcali gecis yoktur.

## 17. ONERILER_VE_HIZLANDIRMA2.md dogrulamasi (Sprint A-F)

**Durum:** Belge kapsamindaki isler kod tabaninda **buyuk olcude ZATEN
UYGULANMIS** durumda. Bu bolum, belgenin her basligini guncel koda karsi
kontrol edip kanitini yazar. Yeni bir sertlestirme turu acilmadi; amac
"belgede istenen yapildi mi?" sorusunu izlenebilir bicimde cevaplamak.

Onemli not: belge `ONERILER_VE_HIZLANDIRMA2.md` **surum kontrolune dahil
degildir** (untracked). Belgede onerilen isler onceki turlarda SPRINT A-F
olarak uygulanmis, ancak `REVIEW_FINDINGS.md` icinde bu belgeye dair **tek
bir kayit yoktu**; bu bolum o dokumantasyon boslugunu kapatir.

### 17.1 Yontem

1. Belgenin baslik listesi cikarildi (92 baslik, 19 ana bolum).
2. Her bolum icin kaynakta **acik `Sprint X (n.m)` isaretleri ve/veya
   dogrudan kod kaniti** arandi (`grep`), dosya:satir olarak kaydedildi.
3. Belgenin §13/§14'te istedigi testlerin gercekten var olan kapilara ve
   `tests/` dizinlerine karsilik gelip gelmedigi kontrol edildi.
4. Iddia edilen davranisin **kaniti olmayan** yerler "dogrulanmadi" olarak
   isaretlendi (asagida §17.4).

Sinir (gizlenmiyor): bu, satir satir semantik bir denetim degildir. Kanit
uc turdendir: (a) kodda amaca ozgu yorum/isaret + ilgili kod yolu,
(b) o davranisi olcen test kapisinin varligi ve `tests/run_gates.sh`'e bagli
olmasi, (c) tam kapi kosusunun sonucu.

### 17.2 Bolum bolum dogrulama

| Belge | Konu | Durum | Kanit (dosya:satir) |
|---|---|---|---|
| §3.1 | PGWire varsayilan kimlik acigi | KAPALI | `VDbPgWire.pas:3142` `FRequireTls := False`, `3146` `FBindHost := '127.0.0.1'` (varsayilan loopback), `3486-3506` `ExposureError` (kimlik dogrulama yok / TLS yok → hata), `3518-3532` `Start` hatada motoru/soketi ACMAZ, `3576-3577` `VdbResolveListenHost`; kapi `server_harden`, `auth_throttle` |
| §3.2 | Ozel TCP SQL oturum atlama | KAPALI | `VDbSqlServer.pas:114` "SessionId ARTIK YETKI KAYNAGI DEGIL", `172` iki ayar zorunlu, `291` her baglanti kimlik dogrulanmamis baslar, `385/395/404` LOGIN/LOGOUT'ta set, `612/658/659` sabit `admin/admin123` KALDIRILDI; kapi `server_harden`, `sql_authorization` |
| §3.3 | UPSERT UPDATE yetkisi | KAPALI | `VDbExecutor.pas:261-262,422` (ON CONFLICT DO UPDATE icin yetki/RLS/trigger), `23510+` ayni yol, `VDbTable.pas:63`, `15616` "catisma VARSA bu bir UPDATE'tir. Yazimdan ONCE", `15644` AFTER UPDATE ROW, `15658` INSERT WITH CHECK; kapi `sql_authorization`, `sql_atomicity` |
| §3.4 | MERGE RLS + tetikleyici | KAPALI | `VDbExecutor.pas:22723,22920,23077,23112,23165,23207,23238` (RLS USING ile gizlenen satir, BEFORE/AFTER STATEMENT, UPDATE ROW + WITH CHECK, INSERT ROW); kapi `sql_atomicity` |
| §3.5 | AFTER STATEMENT trigger commit sirasi | KAPALI | `VDbExecutor.pas:19114,19116,19173,19441,19503,19562,19708,19739,19909,21106,21159,22141,22368,22512,22570,22627,22636` ("COMMIT'ten ONCE" yorumlari, her yolun kendi batch'i); kapi `sql_atomicity` |
| §4.1 | WAL-before-data siralamasi | KAPALI | `VDbPageEngine.pas:1996` `Checkpoint`: once `AwaitDurable(FWal.WrittenLsn)` (2110) → bariyer dogrulamasi (2119-2122) → `FStore.Flush(DoSync)` (2138) → `FWal.Truncate(FStore.LSN)` (2156); commit tarafinda `VDbBackendV3.pas:4865` `CommitNoSync` → `4885/4951` `AwaitDurable` (fsync hatasi YUTULMAZ, R2-C-2); kapi `wal_crash`, `checkpoint_view_consistency` |
| §4.2 | Recovery sonrasi POISONED | KAPALI | `VDbPageEngine.pas:174,312,390,1230,1284,1463,1509` (kurtarma basarisizsa okuma VE yazma reddi), `VDbBackendV3.pas:683,1862`; kapi `wal_recovery`, `wal_crash` |
| §5.1 | Double-free | KAPALI | `VDbPageStore.pas:4966` "DOUBLE-FREE korumasi", `4982` canli sayfa korumasi, `4633+` uyelik indeksi, `5111`; kapi `freelist`, `freelist_multiwriter` |
| §5.2 | CollectFreePages dongu | KAPALI | `VDbPageStore.pas:4762` "VerifyFreeList ile AYNI kurallar", `4828` sayac/zincir karsilastirmasi sessizce gecilmez; kapi `freelist` |
| §6.1 | Disk B+tree CRC | KAPALI | `VDbBTreeDisk.pas:615` (kisa okuma + CRC hatasi artik sessiz degil), `769` her okunan sayfa CRC'den gecer; kapi `btree_integrity`, `btree_disk` |
| §6.2 | Yapisal dogrulama | KAPALI | `VDbBTreeDisk.pas:140,656` (slot offset/uzunluk, NKeys vb. CRC gecerli olsa bile dogrulanir) |
| §6.3 | Commit ve hata guvenligi | KAPALI | `VDbBTreeDisk.pas:769` + `VDbPageStore` yazim yollari; kapi `btree_integrity`, `disk_index_crash` |
| §7.1 | Frame sinirlari | KAPALI | `VDbPgWire.pas:235` "Sprint E (7.1+7.2+7.3)", `458` istek basina ag sinirlari; kapi `network_limits`, `net_fuzz` |
| §7.2 | Slow client / zaman asimi | KAPALI | `VDbPgWire.pas:2611` (sessiz Break kaldirildi), `3073` zaman asimlari kabul aninda; `VDbNet.pas:129` baglanti basina okuma/yazma zaman asimi; kapi `network_limits` |
| §7.3 | COPY FROM STDIN | KAPALI | `VDbPgWire.pas:1786` gecici dosya izinleri (Windows ACL / POSIX 0600); kapi `network_limits` |
| §7.4 | Baglanti yasam dongusu | KAPALI | `VDbPgWire.pas:235,3073` + `VDbSqlServer` oturum durumu; kapi `server_failure`, `pg_client_matrix` |
| §8.1 | Gercek streaming | KAPALI | `tests/region_stream`, `tests/stream_spill`, `tests/pg_portal_stream` kapilari; `VDbExecutor.pas:4155` sayisal cozumleme; **surec duzeyinde bellek olcumu**: `tests/stream_mem_probe` (asagida §17.4) |
| §8.2-8.3 | LIMIT/OFFSET, JOIN/MERGE olcegi | KAPALI | kapi `sql_scale`, `sql_index_scale`, `merge_hash` |
| §8.4 | Recursive CTE | KAPALI | `VDbExecutor.pas:5087` iptal denetimi, `5140` satir tavani, `5150` "SESSIZ KESME YOK"; kapi `sql_scale` |
| §8.5 | SQL sayisal dogruluk | KAPALI | `VDbExecutor.pas:2847` `-Low(Int64)`, `4155` once tam sayi, `VDbParser.pas:1514,2087` isaretli sayi birlikte, `VDbTable.pas:1858` tasma denetimi; kapi `decimal_core`, `decimal_numeric`, `sql_features` |
| §9 | Transaction ve concurrency | KAPALI (kapi duzeyinde) | `tests/serializable_tx`, `tx_stress`, `txn_limit`, `multi_writer`, `multiproc`, `writer_reservation_liveness` |
| §10 | Index/SQL storage butunlugu | KAPALI (kapi duzeyinde) | `tests/btree_integrity`, `disk_index_integration`, `disk_index_crash`, `sql_index_scale`, `page_corrupt`, `integrity_check` |
| §11 | Crypto ve dosya sifreleme | KAPALI | `VDbCryptoCore.pas` (AES-256/SHA-256/HMAC), `VDbCrypt.pas`, backend sifreleme + `IVdbStoreKeyProvider`; kapi `crypto_core`, `crypto_kat`, `crypto_interop`, `repl_security` |
| §12 | Bellek ve dosya kaynagi | KAPALI (kapi duzeyinde) | `tests/oom`, `limits`, `sql_memory`, `disk_full`, `spill_core` |
| §13 | Test stratejisi (§13.1-13.7) | KAPALI | Asagidaki §17.3 tablosu |
| §14 | Hata enjeksiyonu / crash testleri | KAPALI | `VDbPageEngine` `CrashPoint` sabitleri (`CP_BEFORE_RESERVE`, `CP_AFTER_RECOVER`, `CP_BEFORE_FLUSH`, `CP_AFTER_FLUSH`, `CP_BEFORE_TRUNC`, `CP_AFTER_TRUNC`...), `tests/crash_points`, `crash_stress`, `wal_crash` |

### 17.3 Belgenin istedigi testlerin karsiligi (gercek kapilar)

Belge §13.1-13.7 ve §14 icin test istiyor. Bunlarin tamami `tests/`
altinda gercek dizin olarak var ve `tests/run_gates.sh` icinde **build_gate +
run_gate** olarak baglidir:

| Belge basligi | Test dizini / kapi | run_gates.sh |
|---|---|---|
| §13.1 Security | `server_harden`, `auth_throttle`, `sql_authorization`, `repl_security` | 273-275, 169, 185 |
| §13.2 SQL atomicity | `sql_atomicity` | 170 |
| §13.3 WAL ordering | `wal_crash`, `wal_recovery`, `checkpoint_view_consistency`, `wal_limit` | 156-172, 280 |
| §13.4 Recovery poisoning | `wal_recovery` | 171 |
| §13.5 Storage integrity | `page_integrity`, `btree_integrity`, `freelist`, `page_corrupt`, `integrity_check` | 156-172, 272 |
| §13.6 Network limits | `network_limits`, `net_fuzz`, `server_failure` | 273-282 |
| §13.7 SQL memory | `sql_memory`, `limits`, `oom`, `txn_limit` | 269-278 |
| §14 Crash testleri | `crash_points`, `crash_stress`, `wal_crash`, `disk_index_crash` | 156+, 272 |

### 17.4 Acik kalan / dogrulanmayan noktalar (gizlenmiyor)

- §9, §10, §12 icin kanit **kapi duzeyindedir**: ilgili testler kosar ve
  yesildir, ancak bu turda o bolumlerin tum kod yollari satir satir
  denetlenmedi. Bu bir iddia degil, bir sinirdir.
- §8.1 "gercek streaming" bellek ust siniri **olculdu** (onceki turda
  acikti, simdi kapandi). Mevcut kapilar (`region_stream`, `stream_spill`,
  `pg_portal_stream`) yalniz **motorun ic muhasebesini** olcuyordu
  (`Cur.PeakBytes` gibi); **surec duzeyinde RSS** hic olculmemisti. Bu
  bosluk `tests/stream_mem_probe` ile kapatildi: duz `SELECT` akisi
  tuketilirken surec calisma kumesi orneklenir (Windows
  `psapi!GetProcessMemoryInfo` -> `WorkingSetSize`; Linux
  `/proc/self/status` -> `VmRSS`). Sonuc kumesi ~500 baytlik satirlarla
  buyutulur, tablo insaatindan SONRA taban okunur (insa maliyeti iddiaya
  karismaz):

  | Ortam | 50k satir (~23 MB sonuc) | 300k satir (~143 MB sonuc) |
  |---|---|---|
  | Windows fpc 3.2.4 i386-win32 | +1.23 MB | +1.80 MB |
  | WSL fpc 3.2.2 ObjFPC | +1.19 MB | +3.34 MB |

  Yani sonuc kumesi 6.2x buyurken surec bellegi ~1-3 MB bandinda kaliyor
  (24 MiB siniri ve 8 MiB plato siniri asilmiyor); 152 MB metin gercekten
  okundu (P4 saglamasi) ve imlec `FStreamed = True`. Iki platformda da
  **9 PASS / 0 FAIL**.

  Neden kapi degil: `tests/run_gates.sh` listesi sabit tutuluyor (kapilar
  kaynak degismeden kosar; bu bir **olcum kaniti**, kalici kapi degil).
  Tekrarlanabilir komutlar: `build/s9/stream_mem_win.sh` (Windows) ve
  `build/s9/stream_mem_linux.sh` (WSL). Sinir (durust): olcum duz
  `SELECT` akisi icindir; maddelesen bicimler (ORDER BY/GROUP BY/JOIN/
  pencere, `FStreamed = False`) bu olcumun kapsami disindadir ve
  `stream_spill`/`pg_portal_stream` kapilariyla butce tarafinda korunur.
- Belge §15'teki SPRINT G ("tam kaynak denetimi") bir **surectir**, tek bir
  kodu yoktur; bu turdaki incelemeler (SKILL16 inceleme turlari 2-3, SK20 ve
  bu bolum) o surecin parcasidir, "tamamlandi" diye isaretlenmez.
- `ONERILER_VE_HIZLANDIRMA.md` (surum 1) bu turda ayrica incelenmedi;
  yalniz `...2.md` dogrulandi.

### 17.5 Tam kapi kosusu

Bu bolum, depodaki ~120 kapilik kapi setinin **ilk kez uctan uca** kosulmasinin
kaydidir. Onceki turlarda kapilar tek tek veya kismen kosulmustu; tam kosu
yapilmadigi icin asagidaki iki kirmizi ancak simdi goruldu.

**Komut ve ortam**

```
sh tests/run_gates.sh build/gates_full2      # sarmalayici: build/s9/full_gates2.sh
```

Windows, fpc 3.2.4 (i386-win32), WORK dizini `build/gates_full2`, log
`build/s9/full_gates2.log`.

**Sonuc (ikinci kosu, duzeltmelerden sonra)**

| Olcum | Deger |
| --- | --- |
| Sure | 2164 s |
| Kosan kapi | 90 |
| PASS | 90 kapi (108 kontrol satiri) |
| FAIL | 0 |
| BUILD FAIL | 0 |
| MISSING | 0 |
| SKIP | 4 |

`SONUC: PASS`, `GATES_RC=0`.

**Ilk kosu (duzeltmelerden once), karsilastirma**

`GATES_RC=1`, 2067 s, KOSAN KAPI 90, PASS 108, **FAIL 1**, BUILD FAIL 0,
MISSING 0, SKIP 4. Tek kirmizi `disk_index_integration` (48 PASS / 1 FAIL)
icine `FAIL D7b yeniden acilista DiskIdxHits>0  once=1 sonra=1` idi.

**Kirmizi 1 — D7b, test sirasi kusuru (kaynak kusuru degil).**
`tests/disk_index_integration/dji.lpr` icinde taban `hits := Tb.DiskIdxHits;`
D6 sorgusundan **sonra** aliniyordu. Disk yolu tasarim geregi yalniz soguk
oturumun ILK sorgusunda calisir (sicak skiplist varken `TryGetDiskIdx`
cagrilmaz); D6 ilk sorgu oldugu icin sayaci 0 -> 1 yapiyor, taban 1 oluyor,
D7 sorgusu sicak listeye dusup sayaci artirmiyordu. Duzeltme: taban D6'dan
ONCE alinir (+ Turkce gerekce yorumu). Test iddiasi korundu, esik
gevsetilmedi. Ayni FAIL `7f3812e` worktree'sinde birebir tekrarlandi; yani
en az `ee5be42` (SKILL12) commit'inden beri kirmizi ve tam kosu yapilmadigi
icin gorulmemis.

**Kirmizi 2 — D8, gecersiz iddia (test kusuru).**
`Chk('D8 yeniden acilista YENIDEN INSA YOK', Tb.DiskIdxBuilds = 0, ...)`
yanlis olcuyordu: `DiskIdxBuilds` sayaci `TVTableDb` nesnesinin omru boyunca
**kumulatiftir**, ayrica DDL sonrasi tablo kapsam damgasi ilerledigi icin
DDL'i izleyen ilk soguk acilista indeks mesru olarak bir kez yeniden insa
edilebilir. Iddia kalici sozlesmeye cevrildi: ucuncu acilis yapilir, taban
`builds1 := Tb.DiskIdxBuilds;` ilk sorgudan once alinir ve
`Tb.DiskIdxBuilds = builds1` olculur (`D8` sonuc dogrulugu + `D8b` yeniden
insa yok). Kirmizi kanit alindi: iddia gecici olarak `builds1 + 1` yapilinca
`FAIL D8b` goruldu, sonra dosya yedekten geri yuklendi (`cmp` esit).
Windows'ta `disk_index_integration` **50 PASS / 0 FAIL**.

**SKIP'ler (PASS sayilmaz)**

| Kapi | Gerekce |
| --- | --- |
| `pg_client_matrix` | Gercek PostgreSQL istemcisi bulunamadi (`SKIP_REASON.txt`) |
| `fixtures_openssl` | `VDB_CRYPTO_DLL` tanimli degil |
| `selftest_openssl` | `VDB_CRYPTO_DLL` tanimli degil |
| `tls_client` | TLS istemci kosulu saglanmadi |

**Sinir.** Bu kosu kapilarin kostugunu ve yesil oldugunu gosterir; her kapinin
icindeki her iddianin satir satir semantik denetimi degildir (bkz. §17.1).
Bu kosuda ayni test Linux'ta (WSL, fpc 3.2.2) `D8b` icin kirmiziydi; kok
nedeni testte degil motorda olan bu bulgu §17.6'da kaydedildi ve **kapatildi**.

### 17.6 Bulgu: Linux'ta disk indeksi her acilista yeniden insa ediliyor - DUZELTILDI

**Durum:** KAPALI. Kok neden `VDbTable.pas` icinde bulundu, kaynak duzeltildi;
iki platformda yesil + kirmizi kanit alindi.

**Onceki yorumun duzeltmesi.** Bu bolumun ilk halinde "kapsam (scope) damgasi
`2 -> 1` geri gidiyor" diye iki ayri kusur varsayilmisti. **Bu yorum
yanlisti.** `dji.lpr` her senaryonun basinda `Wipe(GDir)` cagirir; bu `.gen`
dosyasini silip yeniden yaratir. Izlerdeki `DBGSCP size=24 need=32792`
satirlari tam olarak bunu gosterir: yeni `.gen` once 24 bayttir, kapsam
bolgesi genisletilir. Yani sayacin senaryolar arasinda `2 -> 1` gorunmesi
**kusur degil**, her senaryonun sifirdan temiz bir veritabani kurmasinin
sonucudur. Ayni sekilde `DBGOPENFAIL ... CRC bozuk` satirlari yalnizca
kasitli bozma senaryosunda (Dosya bozma testi) olusur; AB akisinda yoktur.

**Gercek kusur.** WSL olcumu (gecici `WriteLn(StdErr, ...)` izleriyle) su
sirayi gosterdi:

```
DBGSCP  size=32792 need=32792                     <- soguk acilis
DBGCHK  k=4294967297 fileStamp=6 expect=6 count=3000 ok=TRUE  <- disk GECERLI
DBGBUILD k=4294967297 name=ix_a                   <- BOSUNA tam yeniden insa
DBGWRITE k=4294967297 stamp=v6                    <- diske yeniden yazim
```

Disk indeksi dogrulanip gecerli bulunuyor (`ok=TRUE`), ama hemen ardindan
tam yeniden insa + diske yazim oluyor. Caller izlendi: `TVTableDb.IdxEntryCount`
(`VDbTable.pas:10741`). Planlayici `NoStatsIndexSelective`
(`VDbExecutor.pas:6176`, "kac girdi var" karari icin `IdxEntryCount` cagirir,
`VDbExecutor.pas:6190`) nedeniyle soguk oturumun ilk SELECT'inde bu yol
calisir. `IdxEntryCount` "indeks bellekte degil" gorunce **kosulsuz**
`BuildOneIndex` cagiriyordu (`VDbTable.pas:10802` civari). Bu, disk indeksi
gecerli oldugu halde her acilista tam yeniden insa + diske yazim demekti.

**Neden Windows'ta gorunmuyordu.** Ayni fazladan insa Windows'ta da olusuyordu,
ama acik `.dix` dosya kilidi yuzunden yeniden yazim sessizce basarisiz oluyor
(`RenameFile`/`DeleteFile` yolunda), yani olcumde `DiskIdxBuilds` artmiyordu.
Test yalniz sayaca baktigi icin Windows "yesil", Linux "kirmizi" gorunuyordu.
Kusur her iki platformda vardi; Linux'ta yazim basarili oldugu icin gorunur.

**Duzeltme (`VDbTable.pas`, `TVTableDb.IdxEntryCount`).** "Kac girdi var"
sorusu icin indeksi **bellege kurmak gerekmez**. Gecerli disk indeksi varsa
sayi dogrudan ondan okunur:

```pascal
if (not hasMem) and TryGetDiskIdx(k, t, IdxPos,
  IdxCtypeOfPos(t, IdxPos), IdxCtypesOf(t, IdxPos), src) then
begin
  Result := src.Disk.Count;
  Exit;
end;
```

`TryGetDiskIdx` basarili oldugunda `FDiskIdxHits` artar (gercek disk servisi
sayilir) ve `AttachDiskIdx` sayaci artmaz; yani `DiskIdxBuilds` bu yolda
degismez. Disk yoksa/gecersizse eski davranis aynen kalir (tembel insa).

**Kirmizi -> yesil kanit.**

| Kosul | Platform | Sonuc |
| --- | --- | --- |
| Duzeltme ONCESI (HEAD `c9aeb74`) | WSL fpc 3.2.2 | 49 PASS / 1 FAIL (`D8b once=0 sonra=1`) |
| Fast-path gecici devre disi (`and False`) | WSL fpc 3.2.2 | 49 PASS / 1 FAIL (`D8b once=0 sonra=1`) |
| Duzeltme ACIK | WSL fpc 3.2.2 (`build/s9/dji_linux.sh`) | **50 PASS / 0 FAIL** |
| Duzeltme ACIK | Windows fpc 3.2.4 (`build/s9/dji_fix.sh`) | **50 PASS / 0 FAIL** |

Kirmizi kanit, duzeltmenin etkisizlestirilmesiyle (`and False`) ayni D8b
hatasinin geri gelmesiyle alindi; duzeltme geri konunca iki platformda 50/0.

**Test tarafi.** `dji.lpr` D8/D8b iddialari degismedi: D8 "yeniden acilista
yeniden insa yok", D8b "tekrar acilista `DiskIdxBuilds` degismedi". Bunlar
kalici sozlesmedir; gevsetilmedi, silinmedi, esik yukseltilmedi.












## 18. SKILL21 §1 - POLL teslimat garantisi (ACK EVENTS)

### 18.1 Sorun

Onceki sozlesmede `POLL EVENTS FROM <abone>` sunucu tarafinda imleci
**sonuca bakmadan** ilerletip diske yaziyordu:

```pascal
FSubs[si].Cursor := newCursor;         // once imlec
FSubs[si].Delivered := oldDelivered + cnt;
if not SaveSubs then ...               // sonra disk
AEvents := take;                       // en son istemciye
```

Disk yazimi basarisiz olursa geri alma vardi, ama **yanit istemciye
ulasmadan** surec olur veya baglanti koparsa olaylar kayboluyordu: sunucu
"teslim edildi" diye kaydetmis, istemci ise hic gormemis. Bu, "en az bir
kez teslim" (at-least-once) garantisinin olmadigi anlamina gelir.

### 18.2 Yeni sozlesme

Teslimat durumu abonelik defterinde tutulur; iki dosya arasinda capraz
atomiklik gerekmez cunku her sey **tek dosyada** ve **tek atomik replace**
ile yazilir.

`TVdbSubscription` alanlari (eski 6 alanin ardina eklendi):

| Alan | Anlam |
| --- | --- |
| `DSeq` | Bu abonelik icin teslimat kimligi sayaci (kalici) |
| `PendId` | Acik (ACK bekleyen) teslimat kimligi; 0 = yok |
| `PendFrom` / `PendUpTo` | Acik teslimatin seq araligi (dahil) |
| `PendExpires` | Lease bitis unix saniyesi |
| `LastAckId` | En son ACK edilen kimlik (tekrar ACK icin) |

`vdb_subs.txt` satiri 12 alan oldu (eski 6 + yukaridaki 6). Eski 6 alanli
dosya **aynen okunur** (yeni alanlar 0). 7..11 alan yarim/eski bicim sayilir
ve fail-closed hata verir.

Akis:

1. **POLL, acik teslimat yokken**: imlecten sonraki kanala uyan en fazla
   `LIMIT` olay secilir; `PendId := DSeq + 1`, `PendFrom/PendUpTo` araligi,
   `PendExpires := simdi + 60 sn` yazilir. **Cursor ilerlemez.**
   Teslim edilecek olay yoksa hicbir sey yazilmaz, `delivery_id = 0` doner.
2. **POLL, lease gecerliyken tekrar**: ayni aralik, **ayni `delivery_id`**
   doner; diske yazim yok. Ag kopmasinda istemci ayni kimlikle yeniden
   sorar, cift teslimat kimligi uretilmez.
3. **POLL, lease dolmusken**: ayni aralik icin **yeni** kimlik ve yeni lease
   verilir (olaylar hala gunlukte, cunku imlec ilerlemedi).
4. **`ACK EVENTS <abone> DELIVERY <id>`**: `id = PendId` ise
   `Cursor := PendUpTo`, `Delivered += (PendUpTo - PendFrom + 1)`,
   `LastAckId := id`, `Pend* := 0`. Yazim basarisizsa tum alanlar geri
   alinir. `id = LastAckId` ve acik teslimat yoksa **idempotent**: dosya
   degismez, `Affected = 0`. Baska kimlik hata verir.

`Delivered` artik **onaylanmis** teslimat sayisidir (eskiden "gonderilmis"
idi). `SHOW SUBSCRIPTIONS` 6 -> 8 kolon (`pending_delivery`, `lease_expires`
sonda); `POLL` ciktisi 4 -> 6 kolon (`delivery_id`, `lease_expires_unix`
sonda). Mevcut kolon sirasi korundu, yalniz sona ekleme yapildi.

Lease suresi `VDB_EV_DELIVERY_LEASE_SEC = 60` sn. Bu bir **teslim
taahhudu** degil, "bu kadar sure baska teslimat uretme" penceresidir; ACK
gelmezse olay yeniden teslim edilir (at-least-once).

### 18.3 Kirmizi -> yesil kanit

`Ack` icindeki kimlik eslesmesi gecici olarak `and False` ile devre disi
birakildi:

| Kosul | Sonuc (`tests/events_delivery_migration`, 56 kontrol) |
| --- | --- |
| ACK yolu devre disi (`and False`) | **15 FAIL** (D3: 6, D4: 2, D6: 1, D10: 3, D11: 3), run RC 217 |
| ACK yolu acik | **56 PASS / 0 FAIL** |

Kirmizi kanit, ayni testlerin ACK olmadan gercekten kirmizi oldugunu
gosteriyor; testler gevsetilmedi, esik yukseltilmedi, SKIP'e cevrilmedi.
Gecici bozma geri alindi; kodda debug birakilmadi.

### 18.4 Uc derleyici

| Platform | edm (56) | ejc (122) | skill15_evidence (345) |
| --- | --- | --- | --- |
| Windows fpc 3.2.4 i386-win32 | 56 / 0 | 122 / 0 | 345 / 0 |
| Windows fpc 3.2.2 i386-win32 | 56 / 0 | 122 / 0 | 345 / 0 |
| WSL fpc 3.2.2 ObjFPC | 56 / 0 | 122 / 0 | 345 / 0 |

`ejc` (events/jobs es zamanlilik) yalniz `Poll` cagri imzasina uyarlandi;
senaryolar ve iddialar degismedi. `skill15_evidence` SE10 blogu **sozlesme
degisikligi** nedeniyle guncellendi: her POLL'dan sonra ACK, kolon sayilari
6/8, "ikinci POLL tekrar vermez" iddiasi "ACK sonrasi tekrar vermez" oldu.

### 18.5 Test kapisi

Yeni `tests/events_delivery_migration/edm.lpr` (D1..D13), `tests/run_gates.sh`
icinde `build_gate` + `run_gate` olarak bagli. Kapsam: ACK oncesi imlec
sabitligi, retry ayni kimlik, ACK'in imleci ilerletmesi, idempotent ACK,
rastgele/sifir kimlik reddi, baska abonelikte ayni kimlik reddi, lease
siniri ve dolumu, yeni ornegin acik teslimati kurtarmasi (surec olumu
esdegeri), iki ornegin ayni kimligi gormesi ve cift teslimat uretmemesi,
sirayla ACK, sifreli depo, eski 6 alanli dosya uyumu ve SQL yuzeyi.

### 18.6 Kapsam disi (acikca)

- Teslimat **sirasi** garantisi verilmez; yalniz at-least-once.
- Lease suresi sabit; yapilandirilabilir degil (istege bagli genisletme).
- MIGRATE EVENTS crash-guvenligi (§2) ve segmentli gunluk (§3) bu turda
  ele alinmadi.
- `ACK` yalniz abonelik basina tek acik teslimat tanir; paralel coklu
  teslimat (pencere) tasarimi bilincli olarak yok.

## 19. SKILL21 §2 - MIGRATE EVENTS crash-safe generation ve manifest

### 19.1 Sorun

MIGRATE EVENTS iki dosyayi (`vdb_events.log`, `vdb_subs.txt`) tek islem
gibi tasimiyordu. Eski uygulama once sifreli yaziyor, sonra `.bak` dosyasinin
da sifreli olmasi icin **ayni dosyalari ikinci kez** yaziyordu. Iki dosya
arasinda atomiklik yoktu:

- Bir dosya tasinip digeri tasinmadan surec olurse yarim migration kaliyordu.
- Ilk yazimda olusan `.bak` **duz metin** kopyaydi (ikinci yazim bunu
  duzeltiyordu ama arada pencere vardi).
- Hangi surumun gecerli oldugunu soyleyen tek bir kayit yoktu; acilis
  "ana dosya"ya bakiyordu.

### 19.2 Yeni sozlesme: tek aktif-generation pointer

Kalici yerlesim:

```text
<db dizini>/
  vdb_events.gen/
    ACTIVE                 (VDBEVACT 1 + generation=<N>)
    g-000001/
      manifest.txt         (VDBEVGEN 1, generation, state, events_bytes,
                            subs_bytes, last_seq)
      events               (VDBEVTENC 1 - sifreli zarf)
      subs                 (VDBEVTENC 1 - sifreli zarf)
```

- `ACTIVE` **yoksa** eski tek-dosya bicimi kullanilir (geriye uyumluluk).
- `ACTIVE` varsa defter yollari `g-<N>` altina cevrilir; dosya **icerigi**
  degismez (`VDBEVENTS 1` / `VDBEVTENC 1`), yalniz yol degisir.
- `ACTIVE` bozuk veya gosterdigi generation dosyalari eksikse **fail-closed**;
  sessizce duz metne veya bos deftere dusulmez.

Migration akisi (dokuman §2.1'in 12 adimi):

1. Migration kilidi (`TVdbStoreLock`) tum islem boyunca tutulur.
2. Iki acik metin defter tek kilit altinda okunur (`LoadCore(True)`).
3. Yeni sifreli surum **ayri** generation dizinine yazilir (`SaveEventsCore`,
   `SaveSubsCore`); eski dosyalar yerinde kalir.
4. Yazilan generation yeniden okunur: `EvDecryptLines` MAC'i dogrular.
5. Olay sayisi, abonelik sayisi ve son seq karsilastirilir; uyusmazsa geri
   alinir.
6. `manifest.txt` yazilir (`state=complete`).
7. **Tek atomik pointer degisikligi**: `ACTIVE` yazilir (`VDbStoreWriteLines`,
   tmp + fsync + replace).
8. Ana dizin fsync edilir (`VDbFlushDir`).
9. Ancak bundan sonra eski duz metin dosyalari ve `.bak`/`.tmp` kalintilari
   silinir (`PurgePlaintextArtifacts`).
10. Ikinci MIGRATE idempotenttir: veriye dokunulmaz, bellege yuklenir.

Silme politikasi yalniz migration'in **kendi** urettigi duz metin
defterlerini kapsar; baska hicbir dosya silinmez. Dizin fsync basarisiz
olursa duz metin dosyalari **silinmez** ve hata raporlanir.

### 19.3 Testler (D14..D22)

`tests/events_delivery_migration/edm.lpr` 56 -> **108 kontrol**:

| Test | Icerik |
| --- | --- |
| D14 | migration sonrasi generation dizini + ACTIVE + manifest; eski duz metin dosyalari SILINMIS; sayilar ayni; yeniden acilis |
| D15 | ikinci MIGRATE idempotent; yeni generation dizini acilmaz |
| D16 | yarim migration (generation var, ACTIVE yok) yok sayilir; duz metin okunur; migration tekrar calisir |
| D17 | ACTIVE var ama generation dosyalari yok -> fail-closed |
| D18 | ACTIVE basligi bozuk -> fail-closed |
| D19 | CANARY: migration sonrasi tum agacta (`*.log`, `.bak`, `.tmp`, generation) acik metin yok |
| D20 | yanlis anahtar fail-closed |
| D21 | generation dosyasinda tag satiri bozulunca MAC fail-closed |
| D22 | migration sonrasi ayni surecte PUBLISH generation'a yazar; yeniden acilista korunur |

7 kill noktasi icin ara durumlar testte dosya sistemi uzerinde **elle**
kurulur (D16/D17/D18); uretim koduna test kancasi eklenmedi.

### 19.4 Kirmizi -> yesil kanit

`WriteActiveGen` cagrisi gecici olarak `or True` ile etkisizlestirildi:

| Kosul | Sonuc (edm, 108 kontrol) |
| --- | --- |
| Aktif pointer yazimi devre disi | **13 FAIL** (D14 3, D15 1, D16 1, D19 2, D20 1, D21 1, D22 3), run RC 1 |
| Aktif pointer acik | **108 PASS / 0 FAIL** |

Kirmizi kanit, migration sonrasi temizlik ve CANARY iddialarinin gercekten
pointer'a bagli oldugunu gosteriyor. Gecici bozma geri alindi; kodda debug
birakilmadi.

### 19.5 Uc derleyici

| Platform | edm (108) | ejc (127) | skill15_evidence (345) |
| --- | --- | --- | --- |
| Windows fpc 3.2.4 i386-win32 | 108 / 0 | 127 / 0 | 345 / 0 |
| Windows fpc 3.2.2 i386-win32 | 108 / 0 | 127 / 0 | 345 / 0 |
| WSL fpc 3.2.2 ObjFPC | 108 / 0 | 127 / 0 | 345 / 0 |

`ejc` T9/T19 **sozlesme degisikligi** nedeniyle guncellendi: eski iddialar
"ana dosya ve `.bak` sifreli" idi; yeni sozlesmede ana duz metin dosyalari ve
`.bak` **silinir**, sifreli veri generation dizinindedir. Iddialar
gevsetilmedi; daha guclu hale geldi (dosyanin yoklugu + generation icerigi).
`ejc` 122 -> 127 kontrol.

### 19.6 Kapsam disi (acikca)

- Tek dosyali **sifreli** depo (ACTIVE yok, baslik `VDBEVTENC 1`) generation
  modeline tasinmaz; `StoreEncrypted` idempotent doner. Acik metin sizintisi
  yoktur, yalniz iki-dosya atomikligi bu eski bicim icin uygulanmaz.
- `manifest.txt` bilgi/teshis amaclidir; acilis karari `ACTIVE`den verilir.
  Icerik dogrulamasi yine dosya MAC'lariyla yapilir.
- §3 (segmentli append-only log, okuma indeksi, benchmark) bu turda
  yapilmadi.
- §3 (segmentli append-only log, okuma indeksi, benchmark) bu turda
  yapilmadi (bkz. §20).
- Fiziksel guvenli silme (SSD/flash) garantisi verilmez; sozlesme aktif ve
  normal yedek dosyalarinda acik metin kalmamasi uzerinedir.

## 20. SKILL21 §3 - Segmentli olay gunlugu, kirpma ve okuma indeksi

### 20.1 Olculen sorun

Benchmark (`tests/event_scale/evbench.lpr`) eski modeli olctu: her PUBLISH
tum gunlugu yeniden yaziyordu.

| N olay | publish p50 | diskte boyut | yazma amplifikasyonu |
| --- | --- | --- | --- |
| 1.000 | 5,0 ms | 61,3 KB | x872 |
| 10.000 | 6,0 ms | 632,6 KB | x8.874 |
| 50.000 | 5,0 ms | 3.249,8 KB | x45.586 |
| 100.000 | REDDEDILDI | 6.521,3 KB | - |

`VDB_EVENTS_MAX = 100000` dolu gunlukte PUBLISH reddedilir (otomatik temizlik
yok). 1.000 olay/sn hedefi eski modelde ulasilamaz durumdaydi.

### 20.2 Yeni bicim: segmentli append-only gunluk

```text
<db dizini>/
  seg-000001.vlog     VDBEVLOG 1   (duz)  /  VDBEVLENC 1 (sifreli)
  seg-000002.vlog
  ...
  vdb_events.log      (varsa ESKI tek dosya - SILINMEZ, yalniz okunur)
```

Her kayit tek satir:

```text
<govde uzunlugu> \t <crc32 hex> \t <govde> \n
govde (duz)     = seq \t esc(channel) \t published_unix \t esc(payload)
govde (sifreli) = keyid \t nonce \t tag \t ct          (segment basligindan)
```

- Segment esigi `VDB_EV_SEG_MAX_BYTES = 1048576`; `SegMaxBytes` property ile
  ayarlanabilir (testlerde kucultulur).
- PUBLISH **yalniz son segmente** append eder: O(1). Rotasyon esige gelince
  yeni `seg-NNNNNN.vlog` acilir.
- Segmentler **yalniz taban (duz) gunluge** aittir. §2 generation dosyalari
  tek dosya bicimini korur (sozlesme degismedi).
- Sifreli taban gunlukte kayit govdesi zarf olarak yazilir; baslik
  `VDBEVLENC 1` ve kayit basina authenticated tag vardir.

### 20.3 Bozulma politikasi (fail-closed / sinirli kurtarma)

| Durum | Davranis |
| --- | --- |
| Son segmentte `#10` ile **bitmemis** kesik kuyruk | Son saglam offset'e kirpilir; yazim devam eder |
| `#10` ile tamamlanmis ama CRC/MAC tutmayan kayit | **FAIL-CLOSED** (kirpma yok) |
| Son **olmayan** segmentte herhangi bir bozulma | **FAIL-CLOSED** |
| Baslik bozuk / taninmayan surum | **FAIL-CLOSED** |

Sessiz veri kaybi yok: yalniz gercekten yarim yazilmis kuyruk atilir; bunun
disinda bozulma acilisi durdurur ve segment adi hata mesajinda gecer.

### 20.4 Okuma indeksi ve geriye uyumluluk

- Acilista segmentler sirayla okunur; kanal basina `(seq, offset)` indeksi
  **bellekte yeniden uretilir**. POLL kanal filtresini tam tarama yerine bu
  indeksle yapar; sonuc tam tarama ile ayni olmak zorunda (D29).
- Segment yoksa eski tek dosya (`VDBEVENTS 1` / `VDBEVTENC 1`) okunur ve
  **silinmez**. Ilk yazimda `SegEnsure` mevcut kayitlari `seg-000001.vlog`
  dosyasina tasir; eski dosya yerinde kalir (D28).

### 20.5 Testler

`edm` 108 -> **238 kontrol** (D23..D33):

| Test | Icerik |
| --- | --- |
| D23 | PUBLISH tek segmente ekler; eski tek dosya yazilmaz; satir sayisi; yeniden acilis seq butunlugu |
| D24 | rotasyon: esik asilinca cok segment; her baslik gecerli; seq 1..20 bosluksuz |
| D25 | kesik kuyruk kirpilir, diske uygulanir, yeni seq kirpilan kaydin yerine yazilir |
| D26 | `#10` ile biten CRC bozuk kayit FAIL-CLOSED; dosya degismez |
| D27 | son olmayan segmentte bozulma FAIL-CLOSED; hata segmenti isaret eder |
| D28 | segment yoksa eski tek dosya okunur, SILINMEZ; ilk yazim tasir; icerik degismez |
| D29 | kanal indeksi tam tarama ile birebir ayni; yeniden acilista tutarli |
| D30 | dayaniklilik politikasi: varsayilan modda kuyruk bos; grup modunda kuyruk `SegSyncEvery` altinda kalir; `SegFlushNow` bosaltir; crash simulasyonunda fsync noktasindan sonrasi atilir, oncekiler kalir; kesik kuyruk kirpilir; ACK kuyrugu bosaltir |
| D31 | rotasyon + flush + seq butunlugu; grup modunda kuyruk esigi asilmaz |
| D32 | normal kapanis (destructor) bekleyen kuyrugu fsync eder; kapanista kirik kuyruk yok; yeniden acilista 3 olay korunur; grup modunda arada fsync yapilmaz |
| D33 | generation manifesti kimlik dogrulamasi: eksik/yarim/yanlis generation/bozuk baslik FAIL-CLOSED; onarilinca veri aynen acilir; sonraki PUBLISH manifesti gecersiz kilmaz |

`ejc` 127 -> **154 kontrol**: T6 (kesik kuyruk + disk dogrulamasi),
T6b (#10'la biten bozuk kayit), T6c (rotasyon + arada bozulma), T6d (sifreli
segment + kesik kuyruk + bozuk baslik), T7 (sifreli segment basligi), T8
(uzunluk+CRC yeniden hesaplanip yalniz MAC bozulur; seq boslugu), T9/T16/T19
segment tabanina tasindi.

### 20.6 Kirmizi -> yesil kanit

| Gecici bozma | Sonuc |
| --- | --- |
| Segment CRC kontrolu `if False and ...` | **4 FAIL** (D26 x2, D27 x2) |
| Kanal indeksi `if True then Exit` | **24 FAIL** (D1..D13 POLL/ACK zinciri), run RC 217 |
| `SegSyncDue` varsayilan modda `False` | **2 FAIL** (D30 varsayilan modda bekleyen yok, D30 grup modunda kuyruk acik) |
| ACK oncesi `SegFlush` etkisiz (`if False and ...`) | **1 FAIL** (D30 ack kuyrugu bosaltti) |
| Kuyruk yenileme atlandi (`i = High(nos)` -> hemen `Continue`) | **2 FAIL** (ejc T1 50 olay kalici 25/50, T2 50 olay kayipsiz 0/50) |
| Destructor flush kapatildi (`if False and ...`) | **1 FAIL** (D32 kapanis fsync yapti 0) |
| Hepsi geri alindi | **edm 216 / ejc 154 / s15 345, 0 FAIL** |

Gecici bozmalar geri alindi; kodda debug birakilmadi. Son satir, performans
icin degistirilen kuyruk-yenileme yolunun **davranis** sozlesmesinin hala
testlerle korundugunu gosterir: hizlandirma yalniz read-only yeniden acmayi
kaldirir, disaridan gelen eklemeleri gorme yukunu kaldirmaz.

### 20.7 Benchmark (yeni)

| N olay | yukleme | tasima (ilk publish) | steady p50 | steady p95 | segment | amp |
| --- | --- | --- | --- | --- | --- | --- |
| 1.000 | 10 ms | 12 ms | 0 ms | 2 ms | 73,6 KB | x1,06 |
| 10.000 | 34 ms | 51 ms | 0 ms | 4 ms | 741,6 KB | x1,07 |
| 50.000 | 196 ms | 209 ms | 1 ms | 1 ms | 3.788,5 KB | x1,07 |
| 100.000 | 387 ms | REDDEDILDI | - | - | 7.595,5 KB | - |

Yazma amplifikasyonu **x45.586 -> x1,07**. 100.000'de gunluk hala doludur
(`VDB_EVENTS_MAX`), bu yuzden publish reddedilir.

#### 20.7.1 Gercek dar bogaz: yazma tutamagi acikken read-only yeniden acma

Ilk segment surumunde publish basina ~5 ms olculdu. Batch fsync (grup
dayanikliligi) bunu **degistirmedi** (6,47 -> 6,16 ms), yani maliyet fsync'te
degildi. Mikro olcum (N=1000, ayni is):

| Varyant | ms/op |
| --- | --- |
| Acik dosyaya yaz + fsync | 0,297 |
| Acik dosyaya yalniz yaz | 0,000 |
| Her op: ac + yaz + kapat (fsync yok) | 4,797 |
| Her op: ac + yaz + fsync + kapat | 5,047 |
| Her op: yalniz ac + kapat | 0,016 |

Ilk sasirtan nokta: yalniz acmak 0,016 ms, ama acip **yazmak** 4,8 ms. Kok
neden, segment dogrulamasinda dosyayi her publish'te read-only yeniden
acmakti: yazma tutamagi acikken ayni dosyayi okumak icin acmak, Windows'ta
yazma onbellegini bosaltmaya zorluyor (~4 ms). Profil bunu bolge bazinda
dogruladi: `openSize=4067 us/op`, fsync ise `412 us/op`.

Duzeltme (davranis ayni, yalniz maliyet):

1. Aktif segmentin **yazma akisi acik tutulur** (`FSegStream`/`FSegStreamNo`);
   yalniz segment numarasi degisince kapatilir.
2. `SegRefreshTail` aktif segmentin boyunu **bu akistan** okur; read-only
   yeniden acma yalniz yeni/eski segmentler icin yapilir.
3. Disaridan gelen eklemeler yine gorulur: `FSegStream.Size` dosyanin gercek
   boyunu verir, `sz > start` ise yeni kayitlar okunur. Bu yolun testlerle
   korundugunu kirmizi kanitla gosterdik (asagida).

Sonuc (ayni is, N=1000 -> 20.000): publish basina **0,52 ms**, **~1.900
olay/sn**, olay sayisiyla BUYUMUYOR (O(n^2) yok).

#### 20.7.2 Dayaniklilik fazi (fsync politikasi)

`evbench` iki politikayi ayni is yukuyle olcer (2.000 olay, yayin kabulu ve
yeniden acilis sonrasi kalicilik dogrulanir):

| Politika | 2.000 olay | olay/sn | kuyruk |
| --- | --- | --- | --- |
| fsync her kayitta (`SegSyncEvery=1`, varsayilan) | 1.049-1.164 ms | **1.719-1.907** | 0 |
| fsync her 64 kayitta (grup) | 389-468 ms | **4.274-5.141** | 16 |

Aralik, ayni makinede tekrarlanan kosularin gercek sacilmasidir; kazancin
yonu (grup ~2,5x) her kosuda ayni.

Grup modunda en fazla `SegSyncEvery-1` kayit pencere icinde kalir; ACK oncesi
ve rotasyon oncesi zorunlu flush vardir, bu yuzden onaylanmis olay crash'te
kaybolmaz. Ayrica **normal kapanista** (destructor) bekleyen kuyruk fsync
edilir: kapanis kaybi yalniz surec/OS cokmesiyle, yani fsync penceresiyle
sinirlidir; okuma yollari (POLL vb.) kuyrugu BOSALTMAZ, pencere yalniz sayac/
zaman esigi, ACK, rotasyon ve kapanis ile kapanir (D30/D32). Testler fsync'in
gercekten yapildigini birimdeki `VdbEventFsyncs` tanilama sayaciyla dogrular
(D32: kapanis fsync yapti); sayac uretimde yalniz artan bir sayacidir. Sonuc: 1.000
olay/sn hedefi **varsayilan kayipsiz politikayla da tutuyor**; grup modu daha
yuksek hiz isteyenler icin istege bagli bir penceredir, zorunluluk degil.

Hiz hedefleri (guncel):

| Hedef | Once | Sonra |
| --- | --- | --- |
| 1 olay/sn | 1,2 /sn | 1,2 /sn |
| 100 olay/sn | 100,0 /sn | 100,0 /sn |
| 1.000 olay/sn | 171,4 /sn (tutmuyor) | **999,2-999,4 /sn** |
| steady p50 (50.000 olay) | 6 ms | 1 ms |
| 4 paralel publisher x 20 | 981-1.070 ms | 784-1.146 ms |
| 16 paralel publisher x 20 | 3.878-4.347 ms | 2.818-4.179 ms |

Paralel olcumler kosudan kosuya belirgin sacilir (tek-thread referans taban
cizgisi ayni kosuda 48-58 ms). Tek-thread steady hiz ve hedef yakalama
kararlidir; paralel duvar sureleri yalniz yon gosterir.

### 20.8 Kapilar ve derleyiciler

- `gates_full7`: 91 kapi PASS, RC 0, FAIL/SKIP yok.
- Uc derleyici: Windows 3.2.4, Windows 3.2.2, WSL 3.2.2 -> edm 238, ejc 154,
  s15 345, hepsi 0 FAIL.

### 20.9 Kapsam disi (acikca)

- Eski segment compaction ve periyodik checkpoint yok; `VDB_EVENTS_MAX`
  siniri ve dolu gunlukte fail-closed davranisi korunuyor.
- Bellek ici kanal indeksi acilista tam tarama ile kurulur; kalici (diskte)
  indeks yok. Acilis maliyeti N ile dogrusal (100.000 olay ~379 ms).

### 20.10 Generation manifesti aktivasyonun parcasidir (D33)

**Bulunan gercek bosluk:** §2.1 protokolu manifesti ACTIVE'den once yazar ve
§2.3 \"eksik manifest\" testini ister, ama `ResolvePaths` yalniz ACTIVE
basligini ve iki dosyanin VARLIGINI kontrol ediyordu. Manifest HIC okunmuyordu:
silinmis, yarim (`state=partial`) veya baska bir generation'i anlatan manifest
sessizce kabul ediliyor, yani \"hangi surumun etkin oldugu dogrulandi\" iddiasi
kagit uzerinde kaliyordu.

**Duzeltme (`VDbEvents.pas`, `ResolvePaths`):** ACTIVE okunduktan ve iki
dosyanin varligi dogrulandiktan sonra manifest de dogrulanir:

- dosya var mi,
- baslik `VDBEVGEN 1` mi,
- `generation=` satiri ACTIVE'deki numarayla AYNI mi,
- `state=complete` mi.

Herhangi biri tutmazsa `FResolveErr` yazilir ve yukleme **fail-closed** olur.
Byte sayaclari (`events_bytes`, `subs_bytes`) BILEREK dogrulanmaz: migration
anini anlatirlar ve migration sonrasi her PUBLISH onlari mesru olarak
degistirir. Dogrulanan sey kimliktir, anlik boyut degil.

**Kirmizi kanit (oncesi):** D33 yazildi, kod henuz dogrulamiyordu ->

| Test | Sonuc |
| --- | --- |
| D33 eksik manifest FAIL-CLOSED | **FAIL** (yukleme basarili oldu) |
| D33 hata mesaji manifest | **FAIL** |
| D33 yarim manifest FAIL-CLOSED | **FAIL** |
| D33 yarim manifest hata mesaji | **FAIL** |
| D33 yanlis generation FAIL-CLOSED | **FAIL** |
| D33 yanlis generation hata mesaji | **FAIL** |
| D33 bozuk manifest basligi FAIL-CLOSED | **FAIL** |

Yedi kirmizi -> duzeltme -> `238 PASS, 0 FAIL`. D33 sonunda manifest geri
yuklenip veri kaybi olmadigi ve migration sonrasi yapilan PUBLISH'lerin
manifesti gecersiz kilmadigi da dogrulanir (kimlik kontrolu, boyut degil).

Bu ayni zamanda §4'un istedigi \"migration manifest kontrolu kapatildiginda
crash testi kirmiziya donmeli\" kanitidir.

### 20.11 §4 kirmizi kanit: ACK mekanizmasi

§4 acikca \"ACK mekanizmasi kapatildiginda kayip penceresi testi kirmiziya
donmeli\" der. ACK'in imlec ilerletmesi gecici olarak etkisizlestirildi
(`FSubs[si].Cursor := FSubs[si].PendUpTo` -> kendisi):

| Test | Sonuc |
| --- | --- |
| D3 ACK sonrasi imlec | **FAIL** |
| D3 ACK sonrasi POLL bos | **FAIL** |
| D4 tekrar ACK hatasiz | **FAIL** |
| D4 tekrar ACK imleci bozmadi | **FAIL** |
| D10 imlec tek ilerledi | **FAIL** |
| D11 sifreli ACK sonrasi imlec | **FAIL** |
| D13 SQL ACK sonrasi POLL bos | **FAIL** |

Yedi kirmizi -> geri alindi -> yesil. Yani ACK'in imleci ilerletmesi tek bir
yerde bozulunca kayip penceresi ve cift tuketim sozlesmesi testleri aninda
kirmiziya donuyor; testler bu davranisi gercekten olcuyor.

### 20.12 §5 kabul kriterleri matrisi

Her kriter, onu gercekten olcen teste baglandi (SKIP/NOT-RUN yok):

| Kriter | Kapsayan testler | Durum |
| --- | --- | --- |
| ACK oncesi olay kaybolmuyor | edm D1, D8; ejc TestPollKill | PASS |
| ACK sonrasi ayni teslimat yeniden tuketilmiyor | edm D3, D10 | PASS |
| ACK tekrarlari idempotent | edm D4, D10 | PASS |
| Ag kopmasi olay kaybina yol acmiyor | edm D2, D7; ejc TestProcessPoll (T3) | PASS |
| Iki surec ayni teslimat cursor'unu ezemiyor | ejc TestProcessPoll (T3); edm D9, D10 | PASS |
| Migration yarida kesilse tutarli generation acilir | edm D16, D17, D18, D33; ejc TestMigration | PASS |
| Sifreli DB'de acik metin kalmiyor | edm D19; ejc TestCanary | PASS |
| Yanlis anahtar ve MAC bozulmasi reddediliyor | edm D20, D21; ejc TestWrongKeyAndTamper | PASS |
| Segmentli yapida yarim kayit guvenli tespit | edm D25, D26, D27; ejc T6/T6b/T6c/T6d | PASS |
| Mevcut V3 regression kapilari bozulmuyor | gates_full7: 91 kapi, RC 0 | PASS |
| Windows ve Linux sonuclari raporlaniyor | Win 3.2.4, Win 3.2.2, WSL 3.2.2 | PASS |

### 20.13 §6 rapor ozeti

1. **Degisen Pascal dosyalari:** `VDbEvents.pas` (teslimat makinesi, migration
   generation + manifest dogrulama, segmentli gunluk, fsync politikasi, kalici
   yazma akisi), `VDbSync.pas` (fsync/replace/lock yardimcilari), `VDbExecutor.pas`
   (SQL yuzeyi: POLL/ACK/SHOW SUBSCRIPTIONS/MIGRATE EVENTS), `VDbBackendV3.pas`
   (yuzey gecisi).
2. **Yeni SQL sozdizimi:** `POLL EVENTS <abonelik> MAX <n> [LEASE <sn>]` (6
   kolon), `ACK EVENTS <abonelik> DELIVERY <id>` (Affected), `SHOW SUBSCRIPTIONS`
   (8 kolon), `MIGRATE EVENTS` (2 kolon: olay/abonelik sayisi).
3. **Teslimat durum makinesi:** YOK -> POLL (acik teslimat: PendId, PendFrom,
   PendUpTo, PendExpires; Cursor SABIT) -> ACK (Cursor=PendUpTo, Delivered+=n,
   pend alanlari sifir) ; lease dolunca ayni aralik YENI DeliveryId ile; ayni
   kimlikle tekrar POLL ayni kimligi verir; yanlis kimlik reddedilir ve acik
   teslimat korunur; ACK tekrari idempotent (uygulanmadi, hata degil).
4. **Migration recovery durumlari:**

   | Durum | Davranis |
   | --- | --- |
   | Generation dosyalari var, ACTIVE yok | yarim migration yok sayilir, duz metin okunur (D16) |
   | ACTIVE var, generation dosyalari yok | FAIL-CLOSED (D17) |
   | ACTIVE basligi/satiri bozuk | FAIL-CLOSED (D18) |
   | Manifest eksik / basligi bozuk | FAIL-CLOSED (D33) |
   | Manifest `state=partial` | FAIL-CLOSED (D33) |
   | Manifest baska generation'i anlatiyor | FAIL-CLOSED (D33) |
   | Sifreli DB'de duz metin geri donus | yok; CANARY hicbir yan dosyada kalmaz (D19) |

5. **Benchmark oncesi/sonrasi:** §20.7 ve §20.7.1 tablolari (publish basina
   5,3 ms -> 0,52 ms; 1.000 olay/sn hedefi 171,4 -> 999,2).
6. **Crash testleri:** edm D16-D18/D33, D25-D27, D30-D32; ejc TestPublishKill,
   TestPollKill, TestCorruptFile, TestMigration - hepsi PASS.
7. **NOT-RUN:** yok. Bu turda listelenen tum testler kosuldu; `pg=not-run`
   yalniz SQL differential kapisinin PostgreSQL bacagi icin gecerlidir ve bu
   skill'in kapsami degildir.

## 21. SKILL18 dogrulamasi - replikasyon sertlestirmesi zaten kapali

`VDB_SKILL18_REPLICATION_HARDENING.md` incelemesini `dfe2fb2` / `4303490`
uzerinde yapmis (4 Aralik 2026) ve kendi deyisiyle STATIK bir calismadir;
derleme/kosu yapmamistir. Bu bolum, dokumandaki RPL-01..RPL-12 bulgularini
BUGUNKU koda karsi tek tek dogrular. Sonuc: **hepsi kapali**, hicbiri icin yeni
kod gerekmedi. Bu turda yapilan is kanit toplamak ve sozlesmeyi yaziya
gecirmektir; yeni bir yetenek iddia edilmiyor.

Bulgularin bir kismi `SKILL13`, `SKILL16` ve `SK19-01`..`SK19-11` kod
yorumlariyla isaretli; yani SKILL18'in PART B gorevleri daha once uygulanmis,
dokuman ise eski HEAD'e dayandigi icin bunlari "acik" sanmis.

### 21.1 Bulgu -> kanit matrisi

| Bulgu | Durum | Kanit (dosya:satir) | Kapsayan test |
| --- | --- | --- | --- |
| RPL-01 ChangeLog sifrelenmemis | KAPALI | `VDbChangeLog.pas`: `TVdbLogCrypto`, AES-256-CTR + HMAC-SHA256, `LogDerive`, `LogCryptoForSeg`, `LogNonce` (salt CSPRNG: `VDbCryptoOsRandomBytes`), `VdbLogMigrateToEncrypted`; sifreli DB'de duz segment reddi | `repl_v3` grup G (`g1`, `g9` canary, `g11`, `g12`) |
| RPL-02 `.vrgp` yalniz CRC32 | KAPALI | `VDbReplV3.pas` `WriteGroupFile`/`ReadGroupFile`: MAC 384 baytlik basligin tamamini + sifreli govdeyi kapsar (`macIn[VDBREPL_HDR_ID + 16 + dl]`, taban adi da kapsamda) | `repl_v3` grup C (`c10` baslik CRC, `c11`/`c12` MAC), grup G |
| RPL-03 standby yazma engeli yok | KAPALI | `VDbBackendV3.pas` `RequireWritable` (1861-1891): `FReadOnly`, `FReplPolicyBroken`, `vrrStandby` + `FReplApplyGate.HeldByCurrentThread`; `LoadReplPolicy` (1826-1859) `vrpCorrupt` -> fail-closed; `VDbReplV3.pas` STOP rolü korur (2851-2884), START ile terfi reddi (2765-2771), PROMOTE ayri (2923-2948) | `repl_v3` grup F, grup T (`t8`, `t9`) |
| RPL-04 surec kilidi yok | KAPALI | `VDbReplV3.pas` `SlotLockDir`, `ReplLockAcquire`, `owner.txt`, stale devralma (`RenameFile(ALockDir, stale)`); CREATE/START/STOP/PROMOTE/PUMP hepsi kilit altinda; `VdbReplPump` 3017-3061 kilidi ship/apply + `SaveSlot` + ACK boyunca tutar, kilit altinda slotu yeniden okur | `repl_v3` grup D (es zamanlilik) |
| RPL-05 `SaveSlot` delete-then-rename | KAPALI | `VDbReplV3.pas` 334-338: `VDbReplaceFile` (tek uygulama); gecici ad `ReplTempName`, `VDbFlushStream`, `VDbFlushDir` | `repl_v3` grup E (cokme/kurtarma) |
| RPL-06 PUMP `SaveSlot` sonucunu yoksayar | KAPALI | 5 cagri yerinin hepsi kontrol eder: 2542, 2798, 2870, 2959, 3036; PUMP hatasi `'slot konumu kaydedilemedi; PUMP BASARISIZ'` | `repl_v3` grup D/E |
| RPL-07 `WriteGroupFile` delete-then-rename | KAPALI | ayni `VDbReplaceFile` deseni | `repl_v3` grup C/E |
| RPL-08 parser sinir/tasma/trailing | KAPALI (SK19-04) | `ReadGroupFile`: `ReplRejectReparse`; `< VDBREPL_HDR_ID` reddi; magic/ver; `sl` aralik; DbId/slot kimligi; `H.DataLen > VDBREPL_MAX_DATA`, `H.NameLen > VDBREPL_MAX_NAME` Integer cast ONCESI; sifreli modda `S.Size <> HDR + 48 + dl + nb` tam esitlik; kesik nonce/govde/etiket | `repl_v3` grup C (`c6` kesik, `c7` dev govde, `c8` bilinmeyen tur, `c9` fazla bayt) |
| RPL-09 path traversal | KAPALI | `SafeBaseName` (~1012); okuma sirasinda dogrulama (~2075); `ApplyOnce` containment `'taban imaji tasima dizini disinda'` (~2449) | `repl_v3` grup C (`c5`) ve H (reparse) |
| RPL-10 replikasyonda dayaniksiz gunluk | KAPALI | `VDbBackendV3.pas` 7223-7231 `ReplEnsureDurableLog`: `FDurableChangeLog := True; FDurableOnFlush := True; FLog.SyncGroups := True`; cagri noktalari START (birincil) ve PROMOTE | `repl_v3` grup A/E |
| RPL-11 `run_gates.sh` kripto env kaybi | KAPALI | `run_gates.sh` 32-36 `VDB_USER_CRYPTO_DLL=${VDB_CRYPTO_DLL:-}`; 349 builtin testlerde unset; 490-496 OpenSSL kapilari gercek DLL ile, DLL yoksa `skip_gate` | kapi raporu (SKIP gerekceli) |
| RPL-12 V3 replikasyon kapisi yok | KAPALI | `tests/repl_v3/repl_v3.lpr` + `repl_v3_stress.lpr`; `run_gates.sh` 309/314 build, 444/447 run | kapi raporu `repl_v3` |

### 21.2 PART B gorevleri

| Gorev | Durum | Nerede |
| --- | --- | --- |
| 1 ChangeLog AEAD | tamam | `VDbChangeLog.pas` (amac-ozel KDF, nonce, KeyId, fail-closed) |
| 2 `.vrgp` kimlik dogrulama | tamam | `VDbReplV3.pas` v3 baslik (384 bayt), DbId + slot adi + IdCrc MAC kapsaminda |
| 3 standby salt-okunur | tamam | `RequireWritable` + thread-kapsamli `FReplApplyGate`; STOP rolü korur; PROMOTE ayri |
| 4 slot kilidi | tamam | dizin kilidi + stale devralma; PUMP kilit altinda |
| 5 atomik + kalici degistirme | tamam | `VDbReplaceFile` + benzersiz temp + fsync + dizin fsync |
| 6 parser/path sertlestirme | tamam | sinir kontrolleri, tam boyut esitligi, `SafeBaseName`, containment, reparse reddi |
| 7 dayanikli ChangeLog zorunlulugu | tamam | `ReplEnsureDurableLog` |
| 8 `run_gates.sh` kripto env | tamam | `VDB_USER_CRYPTO_DLL` |
| 9 `tests/repl_v3/` | tamam | 12 grup (A-F, G, H, I, J, P, R) + stress testi |
| 10 operasyonel dokumantasyon | tamam | `docs/engineering/REPLICATION_OPERATIONS.md` (517 satir: roller, fencing sinirlari, anahtar yasam dongusu, format surumleri, **kilit sirasi §6**, platform atomikligi §7, commit sirasi §8, kurtarma §9, yedek §10, "consensus degildir" §1) |

### 21.3 Bu turun bulgusu: kod bosluğu yok, belge bosluğu vardi

Dokumanin 12 bulgusunun tamami kodda kapali cikti. Tek gercek eksik, bu
eslesmenin YAZILI OLMAMASIYDI: RPL numaralari ile kod/test arasinda iz
surulemiyordu. Bu bolum o izi kuruyor.

**Durust sinirlar (degismedi):**

- Dokumanin PART C kriterleri "production hazir" demiyor; bu bolum de demiyor.
- Fencing bir operator beyanidir (`fence.log`), kriptografik kanit degildir;
  otomatik failover/quorum yoktur.
- Kilit `mkdir` atomikligine dayanir; paylasilan ag dosya sistemlerinde
  semantik dogrulanmalidir.
- En-az-bir-kez teslimat; exactly-once yok (veri idempotent oldugu icin
  tutarli).
- `repl_v3` icindeki `/proc` kimlik kontrolu Linux'a ozgudur (268 -> 270);
  Windows'ta 268 kosar.

### 21.4 Kapı koşusu (bu dogrulamanin kaniti)

`sh tests/run_gates.sh` (Windows fpc 3.2.4, guncel HEAD):

```
KOSAN KAPI: 91
SONUC: PASS
GATES_RC: 0
```

Replikasyonla dogrudan ilgili satirlar:

| Kapi | Sonuc |
| --- | --- |
| `repl_v3` | 268 PASS, 0 FAIL, 0 NOTRUN |
| `repl_v3_stress` | PASS |
| `crypto_interop_ext` | 30 PASS, 0 FAIL, 0 SKIP |
| `selftest_builtin` | PASS |

Komsu kapilar (regresyon yok):

| Kapi | Sonuc |
| --- | --- |
| `events_delivery_migration` | 238 PASS, 0 FAIL |
| `events_jobs_concurrency` | 154 PASS, 0 FAIL |
| `sql_differential` | 33 PASS, 0 FAIL (pg=not-run) |

**SKIP'ler (dordu de ortam kaynakli, kod kaynakli degil):**

| Kapi | Gerekce |
| --- | --- |
| `pg_client_matrix` | Sistemde gercek PostgreSQL istemcisi yok; gerekce `build/gates_full7/pg_client_matrix/SKIP_REASON.txt` |
| `fixtures_openssl` | `VDB_CRYPTO_DLL` tanimli degil |
| `selftest_openssl` | `VDB_CRYPTO_DLL` tanimli degil |
| `tls_client` | Bu kosuda TLS istemci ikilisi uretilmedi |

Bu SKIP'ler PASS sayilmaz; yukaridaki tabloda PASS olarak raporlanmadi.
OpenSSL yolu icin gereken sey tek bir ortam degiskenidir
(`VDB_CRYPTO_DLL=<dll yolu>`); kod tarafinda eksik yoktur.

