unit VDbBackendV3;

{ VDB v3 - Sayfa motorunu IVDbBackend'e baglayan backend (Sprint 2 / 2.4)

  Ust katman (VDbTable/VDbSql/VDbExecutor) bu arayuzu tanir; altinda
  4 KB sayfa motoru + sayfa imajli WAL vardir.

  ISLEM (BATCH) MODELI - tek yazar, bellek ustu kaplama:
    BeginBatch  : kaplama acilir (yazma yok)
    Put/Delete  : once KAPLAMAYA yazilir (okuma da kaplamayi gorur)
    CommitBatch : kaplama sirayla motora uygulanir, Commit(True) + esik
                  asilmissa Checkpoint
    AbortBatch  : kaplama atilir; motora HICBIR SEY yazilmadi -> gercek
                  geri alma (v2'deki "tablo indeksleri onarilmaz" sorunu yok)

  Kaplamanin bedeli bellek: 200k satirlik toplu yuklemede ~10 MB. WAL
  tamponu da ayni sinirda; v3.1'de cerceveler WAL dosyasina indeksli
  yazilacak ve kaplama kalkacak.

  SILME/GUNCELLEME: heap Delete/Update O(1) (slot kararli, baytlar yerinde).
  SAYIM: Count = heap.Count + kaplama farki (O(1)).

  DESTEKLENMEYEN (v3.0): kayit sifreleme (Sprint 3.4), range tarama
  (v3.1 B+tree), replication (ecNotSupported).
}

{$mode delphi}{$H+}

interface

uses
  SysUtils, Classes, SyncObjs, Generics.Collections,
  VDbBackendApi, VDbPage, VDbPageStore, VDbPageHeap, VDbPageWal, VDbPageEngine,
  VDbIdxFile, VDbSync, VDbCrypt, VDbChangeLog, VDbErr, VDbReplV3;

const
  { Bu boyuttan buyuk WAL'de commit sonrasi checkpoint yapilir. Cok kucuk
    deger her commit'te tam sayfa yazimi demek; cok buyuk deger cokme
    sonrasi replay suresini buyutur. }
  VDB_V3_CHECKPOINT_BYTES = 8 * 1024 * 1024;

  { R-yeni: nokta okuma kumesi (anahtar -> son okuma nesli) ust siniri.
    Asilinca yeni anahtar izlenmez ve VerifyNoConflict konservatif olarak
    StartGen'e duser (pencere YINE kapanir; anahtar hassasiyeti kaybolur).
    4096 slot ~128 KB'dir ve cache'te kalir; buyuk okuma islemlerinde
    (100k+) haritayi sismekten boyle kacinilir. Olcum: 100k okumali tek
    islemde ust sinir yokken +%5, 4096 ile olcum gurultusu icinde. }
  RYENI_MAX_READS = 4096;

type
  EVdbBackendV3 = class(Exception);

  { v3.9: motor kilidi. ONCEDEN duz `TCriticalSection` idi ve ic ice
    cagrilar (ScanAll -> ScanCb -> OwnSet gibi) yalnizca kritik bolumun
    YENIDEN GIRISLI olmasi VARSAYIMINA dayaniyordu. Artik her is parcacigi
    TUTTUGU kilitlerin yiginini (threadvar) tasir:
      - Ayni is parcacigindan giris: derinlik artar, kritik bolume HIC
        girilmez -> "kritik bolum yeniden girisli" varsayimi KALMADI.
      - Baska is parcacigindan giris: normal karsilikli dislama (bekler).
      - Paylasilan alanlar (FDepth/FMaxDepth) yeniden giris KARARINDA
        okunmaz (yalnizca sahibi ve test erisimcileri okur); boylece zayif
        bellek sirali platformlarda eski sahip degerini gorup yanlislikla
        "yeniden giris" sayma riski de yoktur.
      - Derinlik sifira donmezse Leave eksiktir; `Depth` testte yakalar. }
  TVdbGateNotify = procedure of object;

  TVdbGate = class
  private
    FCs: TCriticalSection;
    FDepth: Integer;
    FMaxDepth: Integer;
  public
    { v3.16: islem kapsamli sayfa deposu kilidi icin kancalar. Derinlik
      0 -> 1 gecisinde OnFirstEnter, 1 -> 0 gecisinde OnLastLeave cagrilir.
      Boylece kilit yonetimi TEK noktadan (FEngCs) yapilir. }
    OnFirstEnter: TVdbGateNotify;
    OnLastLeave: TVdbGateNotify;
    constructor Create;
    destructor Destroy; override;
    procedure Enter;
    function TryEnter: Boolean;
    procedure Leave;
    { SKILL11A: TEMIZLIK girisi. Yalnizca SUREC ICI karsilikli dislama
      saglar: OnFirstEnter/OnLastLeave CAGRILMAZ (yani veri dosyasinda
      paylasimli kilit ALINMAZ) ve threadvar kapi yiginina kayit EKLEMEZ
      (Leave ile uyusmazlik olusmaz). Amac: iptal/basarisiz-commit
      temizligi yalniz BELLEK durumuna dokunur (FSets, havuz, sayaclar);
      bunun icin baska bir SURECIN tam kilidi beklenmemelidir. Korunan tek
      sey FCs kritik bolumudur ve FSets/OwnSet de ayni kritik bolumu
      kullanir, bu yuzden surec ici serilestirme korunur.
      Ayni is parcacigi kapinin NORMAL sahibiyse giris no-op olur.
      Donus: True = FCs alindi, cikista LeaveCleanup(True) cagrilmali. }
    function EnterCleanup: Boolean;
    procedure LeaveCleanup(AEntered: Boolean);
    function Depth: Integer;
    function MaxDepth: Integer;
    { R3: bu kilidi TUTAN is parcacigi bu mu? FDepth paylasilan alandir
      (baska is parcaciginin derinligini de gosterir); ters cevrilme
      denetimi yalniz KENDI threadvar yiginina bakmalidir. }
    function HeldByCurrentThread: Boolean;
  end;

  { P-70: yazma kumesi icin anahtar -> indeks haritasi. FPC TDictionary
    her Add'de yigindan dugum ayirir; toplu INSERT'te satir basina
    TryGetValue + Add icin olculen ~0,156 us. Bu tablo DUZ acik-sondalama:
    paralel diziler, bellek ayirma yalnizca buyume aninda, sondalama
    kumesi dizide yandas (VDbPageStore hash tablosu ile ayni desen).
    Silme geriye-kaydirmali (VDbPageStore.HashDel ile ayni algoritma). }
  TVdbKvIdxPair = record
    Key: QWord;
    Value: Integer;
  end;

  { SKILL29: anahtar/deger/durum TEK slotta (16 B) — ExistsMany ve toplu
    doldurmada sondalama tek cache satirina dokunur (once 3 ayri dizi). }
  TVdbKvIdxSlot = record
    Key: QWord;
    Value: Integer;
    Used: Byte;
  end;

  TVdbKvIdxMap = class;

  TVdbKvIdxEnum = class
  private
    FMap: TVdbKvIdxMap;
    FPos: Integer;
    FCurrent: TVdbKvIdxPair;
  public
    constructor Create(AMap: TVdbKvIdxMap);
    function MoveNext: Boolean;
    property Current: TVdbKvIdxPair read FCurrent;
  end;

  TVdbKvIdxMap = class
  private
    FSlots: array of TVdbKvIdxSlot;   // Used: 0 = bos, 1 = dolu
    { SKILL29: 512KB bloom filtresi; ExistsMany'de olmayan anahtarlar
      for slot tablosuna (32MB) dokunmadan elenir. Yalnizca yanlis pozitif
      uretebilir; ekleme yollarinda her anahtar isaretlenir. }
    FBloom: array of LongWord;
    FCap: Integer;          // kapasite (2'nin kuvveti; 0 = tablo yok)
    FCount: Integer;
    function EnumNext(var Pos: Integer; out Key: QWord; out Val: Integer): Boolean;
    procedure BloomSetH(H1: LongWord);
    procedure PutFree(Key: QWord; Val: Integer);
    procedure Grow;
    procedure GrowTo(NCap: Integer);
    procedure EnsureCapacity(MinCount: Integer);
  public
    function TryGetValue(Key: QWord; out Value: Integer): Boolean;
    { SKILL31 §3: hash'i da dondurur; ExistsMany sonrasi AppendFlatPutBatch
      ayni hash'i tekrar hesaplamaz. }
    function TryGetValueH(Key: QWord; out H1: LongWord;
      out Value: Integer): Boolean;
    function ContainsKey(Key: QWord): Boolean;
    { Add: anahtar varsa uzerine yazar (cagiranlar miss'ten sonra ekler;
      TDictionary.Add'in cift-anahtar hatasi davranisi hic kullanilmiyor). }
    procedure Add(Key: QWord; Value: Integer);
    procedure AddOrSetValue(Key: QWord; Value: Integer);
    { SKILL27 P2: toplu anahtar->indeks doldurma (deger = sira). Kapasite
      bir kez ayarlanir, satir basina Grow/kapasite kontrolu yoktur. }
    procedure AddIndices(const Keys: array of QWord);
    { SKILL31 §3: ilk Count anahtari ekler (lazy FlatSet'i geri kurar). }
    procedure AddIndicesRange(const Keys: array of QWord; Count: Integer);
    { SKILL29: mevcut girisleri koruyarak Base+i degerleriyle ekler. }
    procedure AddIndicesFrom(const Keys: array of QWord; Base: Integer);
    { SKILL31 §3: onceden hesaplanmis hash'lerle toplu ekleme. }
    procedure AddIndicesFromHashed(const Keys: array of QWord;
      Base: Integer; const Hashes: array of LongWord);
    procedure Remove(Key: QWord);
    procedure Clear;
    function Count: Integer;
    function Capacity: Integer;
    function GetEnumerator: TVdbKvIdxEnum;
  end;

  { R-yeni: okuma kumesi slot'u. Deger 0 = BOS; dolu slotta nesil + 1
    saklanir. Boylece ayri durum dizisi gerekmez ve her sondalama TEK
    cache satirina dokunur (olculen ek maliyetin ana kaynagi buydu).
    P-146: StoreGen = okuma anindaki CANLI `.gen` degeri (backend'ler
    arasi okuma damgasi). Yalnizca iyimser kumelerde doldurulur. }
  TVdbKvGenSlot = record
    Key: QWord;
    Val: Int64;
    StoreGen: QWord;
    { P1-1: okumanin TABLO kapsami (tablo kimligi); -1 = bilinmiyor.
      Kapsam bilinirse cakisma denetimi YALNIZ o tablonun sayacina bakar. }
    Scope: Integer;
  end;

  { R-yeni: okuma kumesi icin anahtar -> commit nesli haritasi. P-70
    TVdbKvIdxMap deseninin Int64 degerli kardesidir: duz acik sondalama;
    TDictionary'nin ~126 B/anahtar maliyeti YOK (24 B/slot, yuk <= 3/4).
    Yalnizca acik yazma kumesi varken yapilan nokta okumalarinda kullanilir. }
  TVdbKvGenMap = class
  private
    FSlots: array of TVdbKvGenSlot;
    FCap: Integer;          // kapasite (2'nin kuvveti; 0 = tablo yok)
    FCount: Integer;
    procedure PutFree(Key: QWord; Val: Int64; AStoreGen: QWord;
      AScope: Integer);
    procedure Grow;
  public
    function TryGetValue(Key: QWord; out Value: Int64): Boolean;
    { P-146: deger ile birlikte okuma anindaki store neslini de dondurur. }
    function TryGetValueEx(Key: QWord; out Value: Int64;
      out AStoreGen: QWord): Boolean;
    { P1-1: deger, store nesli ve KAPSAM (tablo) birlikte. AScope = -1
      ise kapsam bilinmiyor (global sayac). }
    function TryGetValueScoped(Key: QWord; out Value: Int64;
      out AStoreGen: QWord; out AScope: Integer): Boolean;
    { Anahtar varsa degerini gunceller, yoksa ekler (son okuma gecerlidir). }
    procedure AddOrSetValue(Key: QWord; Value: Int64);
    { P-146: deger ve store neslini birlikte yazar (tek sondalama). }
    procedure AddOrSetValueEx(Key: QWord; Value: Int64; AStoreGen: QWord);
    procedure AddOrSetValueScoped(Key: QWord; Value: Int64;
      AStoreGen: QWord; AScope: Integer);
    procedure Clear;
    function Count: Integer;
    function Capacity: Integer;
  end;

  TVdbBackendV3 = class;

  { P-178: arka plan checkpoint is parcacigi. Basit bir uyandirma olayi
    bekler; sinyal geldiginde (veya 500 ms yoklamada esik hala asilmissa)
    BACKEND'in checkpoint isini yapar. Is parcacigi backend'den ONCE
    sonlandirilir (bkz. TVdbBackendV3.Destroy). }
  TVdbCheckpointThread = class(TThread)
  private
    FWake: PRTLEvent;
    FBackend: TVdbBackendV3;
  protected
    procedure Execute; override;
  public
    constructor Create(ABackend: TVdbBackendV3);
    destructor Destroy; override;
    procedure Signal;
  end;

  TVdbBackendV3 = class(TInterfacedObject, IVDbBackend,
    IVdbBatchExists, IVdbBatchIntPatch, IVdbBatchLoc, IVdbBatchLocDir,
    IVdbBatchInsertHints, IVdbBatchDeleteHinted, IVdbBatchFlatAppend,
    IVdbBatchFlatNew,
    IVdbStoreRefreshNotify, IVdbReplHost, IVdbDiagHost, IVdbStoreKeyProvider,
    IVdbReadGate, IVdbBatchDml)
  private
    type
      TBatchRec = record
        Present: Boolean;
        { P-38: deger artik tek tamponda (ValBuf) saklanir. Value yalnizca
          Before/savepoint kayitlarinda kullanilir (eski motor degeri);
          Recs girislerinde nil'dir ve refcount maliyeti yoktur. }
        Value: TBytes;
        ValOff: Integer;   // ValBuf icindeki baslangic
        ValLen: Integer;   // deger uzunlugu (bayt)
        { P-36: yalnizca Map degerlerinde gecerli — Order/Recs dizisindeki
          indeks. Boylece ayni anahtar ikinci kez yazildiginda (Put/Delete)
          paralel Recs girisi O(1) guncellenir; ApplyBatch artik satir basina
          Map aramasi yapmaz. }
        Idx: Integer;
        { B-06: before-image'in yakalandigi andaki FCommitGen. Yabanci
          defter denetimi bu nesle gore yapilir: yabanci commit bundan
          SONRA geldiyse cakisma, ONCE geldiyse (before-image o commit'in
          degerini tasiyorsa) yoktur. Yalniz Before kayitlarinda anlamlidir. }
        CapGen: Int64;
      end;
      { v3.2 savepoint gunlugu: bir anahtarin savepoint'ten ONCEKI hali.
        HadBefore=False ise anahtar FBatch'te hic yoktu; geri almada
        FBatch'ten SILINIR (bos bir "Present=False" kaydi birakmak
        Delete'in "once var miydi" yanitini bozardi). }
      TSavepointKeyRec = record
        HadBefore: Boolean;
        Rec: TBatchRec;
      end;
      { v3.2: tek bir savepoint. Journal yalnizca O savepoint'ten sonra
        DEGISEN anahtarlari tutar (tum partiyi kopyalamak 200k satirlik
        partide her SAVEPOINT'te O(n) bellek demekti). }
      TSavepointRec = record
        Name: string;
        OrderLen: Integer;                 // FOrder'in savepoint anindaki uzunlugu
        Journal: TDictionary<QWord, TSavepointKeyRec>;
        { SKILL29: FBatchTagDelta kopyasi. Dizi olarak tutulur: ortuk statement
          kapsami her cumlede sozluk ayirmaz; tipik olarak 0-1 giris. }
        TagDelta: array of TPair<Integer, Int64>;
        { v3.57: TRUE ise bu kayit kullanici SAVEPOINT'i degil, bir SQL
          cumlesinin ORTUK kapsamidir (explicit transaction icinde statement
          atomikligi). Isim aramasi bunlari ATLAR; kapanis Id ile yapilir.
          Journal'da HadBefore=False kaydi TUTULMAZ: kapsam acilirken alinan
          OrderLen kirpildiginda o anahtarlar zaten dusuyor (PutPtr ve Delete
          "Map'te yoksa Order'a ekle" kuralini uygular). Boylece toplu INSERT
          satir basina gunluk girisi odemez; maliyet yalnizca GERCEKTEN
          degistirilen eski anahtarlar kadardir. }
        Internal: Boolean;
        Id: Integer;
      end;
      { v3.15: SNAPSHOT ISOLATION (okuma gorunurlugu).
        Acik islemi olan bir oturum, BASLADIGI andaki goruntuyu okumalidir.
        Baska bir oturum commit ederken degisen anahtarlarin commit SONRASI
        hali burada tutulur; okuyucu kendi StartGen'ine gore eski degeri
        secer. Bellek penceresi = en uzun ortak acik islem (FSets bosalinca
        temizlenir).

        Base*: anahtarin ILK post-image'indan ONCEKI deger (FUndo'ya ilk kez
        girerken motordan okunur). Bir okuyucunun StartGen'i ilk post'un
        Gen'inden kucukse gordugu deger Base'tir; bu, "arada baska commit
        olduysa onun da post'u vardir" degismezi sayesinde dogrudur. }
      TSnapPost = record
        Gen: Int64;              // post-image'i ureten commit'in gen'i
        Present: Boolean;
        Value: TBytes;
      end;
      TSnapRec = record
        BaseGen: Int64;
        BasePresent: Boolean;
        BaseValue: TBytes;
        Posts: array of TSnapPost;
      end;
      { Commit sirasinda toplanan bekleyen post-image'ler: uygulama
        BASARISIZ olursa sahte gecmis yazilmaz. }
      TSnapPend = record
        Key: QWord;
        Rec: TBatchRec;
        BaseKnown: Boolean;
        Base: TBatchRec;
      end;
      { v3.4: OTURUM BASINA YAZMA KUMESI (cok oturumlu yazma).
        Once tek bir global parti tamponu vardi ve ikinci oturum yazmaya
        kalkinca "baska bir oturumun acik islemi var" hatasi aliyordu. Artik
        her oturum KENDI kumesinde biriktirir; motor ancak COMMIT'te
        degisir. Boylece iki oturum birbirinin commit edilmemis yazisini
        gormez ve birbirini islem suresi boyunca BLOKLAMAZ.

        Before: anahtarin ILK yazimdan onceki MOTOR degeri. Commit'te motor
        degeri hala ayni mi diye karsilastirilir; degistiyse kayip guncelleme
        riski vardir ve commit ACIK hatayla durur (veri kaybi yok). }
      TWriteSet = class
        Session: Cardinal;
        { P-38: Map yalnizca anahtar -> Recs indeksi saklar (4 bayt/giris).
          ONCEDEN TBatchRec sakliyordu (16 bayt/giris + TBytes refcount).
          1M satirda sozluk 24MB -> 12MB; her giriste cache miss azalir.
          P-70: duz acik-sondalama tablo — dugum ayirmasi yok. }
        Map: TVdbKvIdxMap;
        Order: TList<QWord>;
        { P-36: Order ile ES uzunluklu, indeks eslesmeli kayit listesi.
          ApplyBatch/SnapCapture döngüsü artik Map.TryGetValue yapmaz;
          dogrudan Recs[i] okur (satir basina bir hash aramasi eksilir). }
        Recs: TList<TBatchRec>;
        { P-38: deger tamponu — tum yazma degerleri tek TBytes icinde
          ardisik saklanir. 1M kucuk heap alokasyonu ortadan kalkar;
          ApplyBatch'te okuma artik ardisik bellekten (cache-dostu). }
        ValBuf: TBytes;
        ValLen: Integer;  // ValBuf'ta kullanilan bayt sayisi
        Before: TDictionary<QWord, TBatchRec>;
        TagDelta: TDictionary<Integer, Int64>;
        Savepoints: TList<TSavepointRec>;
        { v3.6: BeginBatch anindaki global commit sayaci. Before-image
          SEYREK tutulur (bkz. NoteBefore): yalnizca cakismanin MUMKUN
          oldugu durumda kaydedilir. Bu alan, "ben basladiktan sonra baska
          oturum commit etti mi" sorusunu yanitlar. }
        StartGen: Int64;
        { R-yeni: bu oturum acikken YAPILAN nokta okumalarinin (Get/Exists)
          anahtar -> son okuma nesli haritasi. Kendi yazimizi geri okuma
          (Map-hit) izlenmez. Yalnizca write-set acikken dolar; islem disi
          okuma yolunda maliyet SIFIRDIR (S = nil dallanmasi). }
        ReadGen: TVdbKvGenMap;
        { R-yeni: write-set acikken yapilan ilk TARAMANIN nesli; -1 = yok.
          Tarama satir basina izlenmez, tek alanliktir (ikinci katman). }
        ScanGen: Int64;
        { R-yeni: okuma kumesi ust siniri asildi. True ise VerifyNoConflict
          anahtar hassasiyetini kaybeder ve konservatif olarak StartGen'e
          duser (pencere yine kapanir). }
        ReadOverflow: Boolean;
        { P-146: write-set acikken yapilan ilk TARAMANIN canli store nesli;
          0 = yok. Per-key damgasi olmayan anahtarlarda konservatif esik. }
        StoreScanGen: QWord;
        { P1-1: taramanin TABLO kapsami; -1 = bilinmiyor (global sayac). }
        ScanScope: Integer;
        { P1-1: ilk tarama anindaki GLOBAL sayac. Kapsam yukseltmesinde
          (ikinci farkli tablo / etiketi cozulemeyen satir) esik olur:
          her iki taramadan da eski oldugu icin konservatiftir. }
        ScanGlobalStamp: QWord;
        { P-146: okuma kumesi tasdigi anda alinan canli store nesli; 0 = yok.
          Tasma sonrasi kaydedilemeyen anahtarlarda konservatif esik. }
        StoreOverflowStamp: QWord;
        { v3.6: "artik before-image GEREKLI" bayragi. Yalnizca biz acikken
          BASKA bir oturum commit ederse True olur (o commit'ten sonra motor
          degerleri degismis olabilir). Bayrak True olana kadar satir basina
          ne kilit ne motor okumasi yapilir; boylece tek yazarli toplu
          INSERT'te MVCC maliyeti SIFIRA iner. }
        NeedBefore: Boolean;
        { v3.15: basladigimizdan beri BASKA bir oturum commit etti mi?
          Oyleyse okumalar StartGen anindaki goruntuye sabitlenir. Alan
          kilit altinda True yapilir, sahibi kilitsiz okur (Boolean yazimi
          yirtilmaz). }
        SnapDirty: Boolean;
        { v3.18: IYIMSER MOD. BeginBatch aninda yazar rezervasyonu
          ALINAMADIYSA (baska bir surec acik islem tutuyor) islem yine
          acilir: yazimlar bellekte birikir, goruntu sabitlenir (okuma
          tazelemesi ertelenir) ve cakisma denetimi commit aninda anahtar
          bazinda yapilir. Ayni anahtara iki surec yazdiysa commit ACIK
          hatayla durur (veri kaybi YOK). Farkli anahtarlar: iki surec de
          commit eder; yazarlar artik TAMAMEN sirali degildir. }
        Optimistic: Boolean;
        { SKILL9 (Fix 9o): yazar rezervasyonu SU AN bu kumede mi tutuluyor?
          BeginBatch rezervasyonu BEKLEMEDEN dener; alabilirse islem boyunca
          tutar (seri yol, sifir ek maliyet). Alamazsa kume rezervasyonsuz
          acilir (baska oturumun acik islemi engellenmez) ve rezervasyon
          COMMIT aninda BLOKLAYARAK alinir. Commit'te rezervasyon alininca
          `.gen` nesli degismisse depo KENDI kendini tazeler
          (RefreshUnderExclusive -> tam tazeleme), bu yuzden sayfa imajlari
          daima en guncel tabandan kurulur. Iyimser mod (before-image +
          ertelenmis tazeleme) KULLANILMAZ: olculen 719 satirlik kaybin
          kaynagi buydu. }
        Reserved: Boolean;
        { SKILL25: bu kume hizli DML toplu girisiyle (BatchDeleteKeys/
          BatchPutFlat) dolduruldu; ApplyBatch page-local toplu uygulama
          yolunu kullanabilir. Semantik her zaman aynidir. }
        FastDml: Boolean;
        { SKILL25: saf toplu silme/guncelleme plani. Order/Recs/Map/ValBuf
          dolmadan once tum anahtarlar duz dizilerde tutulur; herhangi bir
          okuma/karma islem gelirse MaterializeFlat ile klasik kumeye cevrilir.
          FlatPut=True ise degerler ValBuf + FlatValOff/FlatValLen'dedir;
          False ise yalniz silme anahtarlaridir. }
        FlatActive: Boolean;
        FlatPut: Boolean;
        FlatN: Integer;
        FlatKeys: array of QWord;
        FlatValOff: array of Integer;
        FlatValLen: array of Integer;
        FlatHintPage: array of LongWord;
        FlatHintSlot: array of Integer;
        FlatHintDir: array of LongWord;
        { SKILL31 §3: ExistsMany ile ayni motor neslinde yoklugu dogrulanan
          anahtarlar. ApplyBatch motor nesli degismediyse BatchDirFind'i
          atlar; degistiyse normal yola duser (semantik degismez). }
        FlatNew: array of Boolean;
        FlatNewGen: QWord;
        FlatNewGenValid: Boolean;
        LastExistsKeys: array of QWord;
        LastExistsFlags: array of Boolean;
        LastExistsHashes: array of LongWord;
        LastExistsN: Integer;
        LastExistsGen: QWord;
        LastExistsGenValid: Boolean;
        { SKILL26 P1: flat put kumesindeki anahtarlar -> flat indeks. Flat
          buyurken Exists/PutPtr anahtari materialize etmeden bulur. }
        FlatSet: TVdbKvIdxMap;
        { SKILL27 P2: FlatSet gecerli mi? PatchIntRows toplu aralik
          guncellemesinde kurulum maliyetini atlamak icin False birakir;
          FlatSet'e guvenen hizli yollar bu durumda materialize eder. }
        FlatSetValid: Boolean;
        { SKILL31 §3: FlatSet bilerek bos birakildi; FlatKeys[0..FlatN-1]
          anahtarlari orada siralariyla temsil edilir. Herhangi bir
          arama/ekleme/silme oncesi EnsureFlatSet ile geri kurulur. }
        FlatSetLazy: Boolean;
        { F-45 (SKILL6 01): bu YAZMA KUMESI icin SERIALIZABLE dogrulamasi.
          BeginBatch'te oturumun bekleyen bayragindan kopyalanir; commit
          aninda YALNIZ bu kume okunur. Ayni backend'i paylasan diger
          baglantilarin izolasyon ayari bu karari ETKILEMEZ. }
        Serializable: Boolean;
        { F-42: BeginBatch anindaki CANLI store commit nesli (`.gen` sayaci).
          SERIALIZABLE islemde commit aninda bu deger degistiyse arada
          baska bir islem (baska surec dahil) commit etmistir; commit
          ecSerializationFailure ile durur. 0 = okunamadi (konservatif). }
        StartStoreGen: QWord;
        { F-45: StartStoreGen guvenilir okunabildi mi? False ise nesil
          dogrulanamaz ve SERIALIZABLE commit KONSERVATIF olarak reddedilir;
          boylece "okunamadi" sessizce "degismedi" sayilmaz. }
        StartStoreGenOk: Boolean;
        constructor Create(ASession: Cardinal);
        destructor Destroy; override;
        { v3.24: havuzdan geri kullanilacak kume. Konteynerleri ATMAZ,
          yalnizca bosaltir; boylece her islemde 5 konteyner yeniden
          ayrilmaz (olculen: TWriteSet.Create ~2 us/commit). }
        procedure ResetFor(ASession: Cardinal);
      end;
    var
      FEng: TVdbPageEngine;
      FPath: string;
      { v3.2: cok okuyucu / tek yazici. }
      FReadOnly: Boolean;
      FBusyMs: Integer;
      { F-45 (SKILL6 01): SERIALIZABLE artik backend genelinde DEGIL, oturum
        ve islem bazlidir. Executor BEGIN'den hemen once SetTxIsolation
        cagirir; bayrak burada OTURUM kimligiyle saklanir, BeginBatch onu
        yeni yazma kumesine kopyalayip siler. Eski tek alanli tasarim, ayni
        backend'i paylasan iki baglantinin (PG wire'da her baglanti ayni
        TVTableDb'yi kullanir) birbirinin izolasyon kararini bozmasina yol
        aciyordu: bir baglanti SERIALIZABLE sectiginde digerinin READ
        COMMITTED commit'i yanlislikla 40001 aliyordu. }
      FPendingSerializable: TDictionary<Cardinal, Boolean>;
      { v3.63 (SKILL5 7.1): surecler arasi BAKIM kilidi icin bekleme suresi.
        Dosya degistirme (Compact/Restore/Rekey) baslamadan once canli
        dosya uzerinde tam kilit alinir; baska bir surec dosyayi acik
        tutuyorsa en fazla bu sure beklenir, sonra REDDEDILIR. }
      FMaintenanceLockMs: Integer;
      { v3.4: oturum kimligi -> o oturumun acik yazma kumesi. }
      FSets: TDictionary<Cardinal, TWriteSet>;
      { v3.6: commit sayaci + "baskasi dokundu" defteri.
        FCommitGen her basarili commit'te artar. FAlien, baska bir yazma
        kumesi ACIKKEN commit edilen anahtarlari (anahtar -> o commit'in
        gen degeri) tutar. Before-image seyrek tutuldugu icin, hizli yolda
        yazilmis bir anahtarin cakismasi bu defterden anlasilir. Defter
        yalnizca ortada acik kume varken dolar ve hic kume kalmayinca
        temizlenir. }
      FCommitGen: Int64;
      { v3.57: ortuk statement kapsamlarinin kimlik sayaci (Internal savepoint
        Id'si). Yalnizca artar; tasma pratikte imkansiz, tasarsa kimlik
        aramasi bulamaz ve kapsam sessizce kapanir (veri kaybi yok). }
      FStmtScopeSeq: Integer;
      FAlien: TDictionary<QWord, Int64>;
      { v3.15: snapshot gecmisi — anahtar basina post-image zinciri. }
      FUndo: TDictionary<QWord, TSnapRec>;
      { v3.15: tarama basina kurulan "snapshot'ta farkli olan anahtarlar"
        haritasi; motor geri cagirimi bu anahtarlari atlar, tarama sonunda
        snapshot hali eklenir. Tarama disinda nil. }
      FSnapMap: TDictionary<QWord, TBatchRec>;
      { v3.15: commit sirasinda toplanan bekleyen post-image'ler. }
      FPendSnap: TList<TSnapPend>;
      { v3.24: kapanan yazma kumelerinin havuzu. Kume nesnesi ve icindeki
        konteynerler yeniden kullanilir; havuz FEngCs altinda tutulur. }
      FSetPool: TList<TWriteSet>;
      { Motor erisimini (ve FSets'i) serilestiren ic kilit. TEK backend
        birden fazla is parcacigi tarafindan paylasilabilsin diye; islemler
        ARASINDA tutulmaz (uzun islem baska oturumu kilitlemez). }
      FEngCs: TVdbGate;
      { v4: MANTIKSAL DEGISIM GUNLUGU. Her commit'in satir duzeyi
        kayitlarini <db>.log\ altina yazar; PITR (RECOVER TO TIMESTAMP,
        AS OF TIMESTAMP/VERSION) ve replikasyon bunun uzerine kurulur.
        Gunluk kapaliysa (dizin olusturulamadi) yazma yolu DEGISMEZ. }
      FLog: TVdbChangeLog;
      FLogInGroup: Boolean;
      FLogProblem: string;
      { R2-C-2: C-6 istisna yolunda birincil commit hatasinin yaninda
        olusan ikincil durabilite (fsync) hatasi. Bos = sorun yok. }
      FLastCommitProblem: string;
      { SKILL11A: basarisiz commit'in BELLEK temizligi bile yapilamadiysa
        (or. temizlik kilidi alinamadi) yazma kumesi FSets'te kalabilir. Bu
        durumda oturum SESSIZCE kullanilmaya devam ETMEZ: sonraki commit
        hayalet kumeyi kalicilastirabilecegi icin butun yazmalar reddedilir
        ve neden `FUnusableReason`da acikca tasinir. Kapatip yeniden acmak
        temiz bir oturum verir; hayalet kume o oturumla birlikte duser. }
      FUnusable: Boolean;
      FUnusableReason: string;
      FLogBaseSeq: Int64;
      { v4 replikasyon: uygulama penceresinde yerel gunluge yazim kapali. }
      FLogSuspended: Boolean;
      { SK19-08: YALNIZ TEST kancasi. True iken LogFinish, EndGroup yerine
        yapay bir hata uretir (FLogProblem dolar). Uretimde daima False. }
      FDebugFaultAtLogFinish: Boolean;
      { B/3 devami: LogPut'un guncelleme yolunda satir basina TBytes
        ayirmamak icin nesne omurlu tampon. TVdbChangeLog.AddPut degeri
        ANINDA grup tamponuna kopyalar ve referansi disarida tutmaz;
        dolayisiyla tamponu yeniden kullanmak yazilan baytlari degistirmez. }
      FLogNewBuf: TBytes;
      { v3.19: degisim gunlugu her commit'te fsync edilsin mi? (bkz. asagidaki
        DurableChangeLog ozelligi ve VDbChangeLog.SyncGroups) }
      FDurableChangeLog: Boolean;
      { v3.32 TEK DOSYA: degisim gunlugu acilsin mi? Varsayilan False.
        Acikken `<db>.gen` + `<db>.log/` olusur (PITR/replikasyon); kapaliyken
        dizinde yalniz `.odb` kalir ve PITR/replikasyon net hata verir. }
      FChangeLogEnabled: Boolean;
      { v4: PITR replay'i sirasinda hedef motor (gecici dosya) ve son
        hata nedeni. Replay geri cagirimi bu alanlari kullanir. }
      FReplayEng: TVdbPageEngine;
      FReplayErr: string;
      FReplayLastSeq: Int64;
      FReplayLastTs: Int64;
      { P-184: yukaridaki PITR durum alanlarini es zamanli Restore
        cagrilarindan korur. }
      FReplayCs: TVdbGate;
      { P-DUR v2: Flush'ta fsync yapilsin mi? True = mevcut P-DUR sozlesmesi
        (her autocommit yaziminda fsync). False = fsync checkpoint'e ertelenir
        (SQLite synchronous=NORMAL davranisi; surec cokmesinde guvenli, isletim
        sistemi cokmesinde son commit'ler kaybolabilir). }
      FDurableOnFlush: Boolean;
      { SKILL13: replikasyon rolu ZORUNLU yazma politikasidir. Standby iken
        kullanici yazimlari reddedilir; yalnizca replikasyon uygulayicisi
        yazabilir. FReplEpoch monoton artan devirdir (fencing): eski devirdeki
        birincil yazamaz.
        SK19-01: uygulama izni GLOBAL Boolean DEGIL, is parcacigi kapsamli
        bir kapi (FReplApplyGate). Boylece ayni backend'e bagli BASKA bir
        oturum/thread, apply sirasinda yazma iznini DEVRALAMAZ. }
      FReplRole: TVdbReplRole;
      FReplEpoch: QWord;
      { SK19-07: <db>.repl\mode BOZUKSA rol BILINMEZ; fail-closed olarak
        yazma reddedilir (okuma serbest kalir). Bos degilse nedenini tasir. }
      FReplPolicyErr: string;
      FReplPolicyBroken: Boolean;
      FReplApplyGate: TVdbGate;
      { Sprint 3.12: parti anahtarlarinin GELIS SIRASI. TDictionary
        dolasimi rastgele oldugu icin ApplyBatch sayfalara sicramali
        yaziyordu (olculen: 200k toplu yazim 8,0 us/satir; sirali
        yazimda motor 1,7 us/satir). Ayni veri, ayni atomiklik;
        yalniz uygulama sirasi giris sirasi olur.
        v3.4: bu alanlar artik OTURUM BASINA yazma kumesindedir; asagidaki
        ozellikler cagiran oturumun kumesine cozulur (yoksa nil/False). }
      FRowTag: TVDbRowTagFunc;
      FBeforeCommit: TDbCommitHook;
      FCheckpointBytes: Int64;
      { v3.44 / SKILL3 §6.3: WAL icin SERT bayt tavani. 0 = kapali.
        Motor acikken hem motorun `WalMaxBytes`ine hem buraya yazilir;
        motor yeniden kurulursa (Open) deger tekrar uygulanir. }
      FWalMaxBytes: Int64;
      { P-178: ARKA PLAN CHECKPOINT. Acikken esik asildiginda checkpoint
        commit yolunda DEGIL, kendi is parcaciginda yapilir. Is parcacigi
        kilidi commit ile AYNI sirada alir (once depo yazma kilidi, sonra
        FEngCs); acik islem/parti varken checkpoint ERTELENIR (kirli
        cercevelerin diske yazilmasi yarim islemi kalicilastirirdi). }
      FCheckpointBg: Boolean;
      FBgCkThread: TVdbCheckpointThread;
      FBgCkRuns: Int64;
      FBgCkErr: string;
      FBgCkPending: Integer;   // Interlocked: is parcaciginin uyanmasi bekleniyor
      FDirty: Boolean;
      FPoolPages: Integer;
      FScanKeys: TQWordArray;
      FScanVals: TValArray;
      FScanN: Integer;
      FScanCap: Integer;
      FScanFilter: Integer;
      { SKILL30: ApplyBatch'in tek-satirlik autocommit yolunda her commit'te
        6 dinamik dizi tahsis etmemesi icin yeniden kullanilan calisma
        tamponlari. Yalniz FEngCs altindaki ApplyBatch dokunur. }
      putPtrs: array of PByte;
      putLens: array of Integer;
      putDone: array of Boolean;
      putIns: array of Boolean;
      putOldOffs: array of Integer;
      putOldLens: array of Integer;
      { P1-1: filtreli tarama sirasinda etiketi cozulemeyen bir satir
        gorulduyse True; tarama sonunda kapsam damgasi global esige yukseltilir. }
      FScanUnknownTag: Boolean;
      { v3.9: tarama boyunca cagiran oturumun yazma kumesi BIR kez cozulur.
        ONCEDEN ScanCb her satirda BatchIsMine + BatchMap cagirip 3 kez
        OwnSet (kilit + oturum sozlugu aramasi) yapiyordu. }
      FScanSet: TWriteSet;
      { P-22 (2026-10-29): parti yazma kumesi onbellegi. OwnSet her cagrisinda
        FEngCs + FSets.TryGetValue yapiyordu; INSERT yolu satir basina 3 kez
        cagirir (InBatch -> GetBatchOpen -> OwnSet, Exists icinde FSets lookup,
        Put -> OwnSet). Onbellek ile tek oturumlu toplu yazmada kilit tamamen
        atlanir. Cok oturumlu kullanimda yanlis oturum SID'inden duser. }
      FBatchSet: TWriteSet;
      FBatchSetSid: Cardinal;
      { SKILL29: son basarili toplu INSERT commit'inin actigi anahtarlarin
        heap konum ipuclari (yalniz ayni oturumun hemen sonraki
        PkOrdFillHints cagrisi icin; TakeInsertHints ile tuketilir). }
      FHintKeys: TQWordArray;
      FHintPages: TLongWordArray;
      FHintSlots: TInt32Array;
      FHintDirs: TLongWordArray;
      FHintSession: Cardinal;
      FHintValid: Boolean;
      { SKILL31 §6: son commit sirasinda FEngCs altinda okunan depo nesli.
        GetStoreGen bu degeri kilitsiz dondurur; PkOrd onbellegi ayni nesli
        bekledigini MarkFlatBatchKnownNew'de kilit altinda dogrular, yani
        bayat/torn bir deger yalnizca guvenli "atlama yok" sonucu uretir. }
      FLastStoreGen: QWord;
      FLastStoreGenValid: Boolean;
      { SKILL29: FHint* alanlarini koruyan kisa kilit. TakeInsertHints
        FEngCs ALMAZ; boylece arka plan checkpoint sirasinda bloke olmaz. }
      FHintCs: TCriticalSection;
      { v3.1: ScanRawIterAll dogrudan akitilir (satir basina dizi buyutmesi
        ve toplu kopyalama YOK). }
      FStreamCb: TVDbRawCb;
      FStreamUser: Pointer;
      { v3.3: sayfa numarali akitma (sayfa duzeyi zone map). }
      FStreamPageCb: TVDbRawPageCb;
      FStreamPageUser: Pointer;
      FStreamAbort: Boolean;
      FStreamFilter: Integer;
      { v3.1: satir etiketi icin tarama basina BIR kez ayrilan kucuk tampon
        (satir basina tahsis YOK). }
      FStreamTagBuf: TBytes;
      FCompactEng: TVdbPageEngine;
      FCompactN: Int64;
      { Sprint 3.4: acilis anahtari (parola Open'da turetilir, sonra
        yalniz ham anahtar tutulur; VACUUM/RESTORE yeniden acarken kullanilir). }
      FKey: TBytes;
      FPassword: string;
      FHasPassword: Boolean;
      { v3.1: tablo basina canli satir sayaci. TAM TARAMAYLA AYNI YUKLEMI
        kullanir (FRowTag), kalici DEGILDIR: acilista bir kez tam taramayla
        kurulur, yazma yolunda artimli guncellenir. Bayatlama/cokme riski
        yoktur (dogru kaynak her zaman motorun kendisidir). }
      FTagCounts: TDictionary<Integer, Int64>;
      FTagBuf: TBytes;
      { v3.10: ApplyBatch sirasinda etiket farki ARA SOZLUKTE degil, dogrudan
        FTagCounts'a yazilir. Ara sozluk (BatchTagDelta) yalnizca parti
        surerken (yazma kumesi acikken) gerekliydi; uygulama aninda zaten
        FEngCs altindayiz ve MergeTagDeltas hemen ardindan geliyordu —
        satir basina iki ek sozluk islemi bosa gidiyordu. }
      FInApply: Boolean;
      { P-150 B-4: yalniz test ariza enjeksiyonu; 0 = kapali. }
      FDebugApplyFaultAfter: Integer;
      { SKILL11: yalniz test ariza enjeksiyonu; uygulama SONRASI hata. }
      FDebugFaultAfterApply: Boolean;
      { SK19-02: yalniz test ariza enjeksiyonu; WAL fsync (AwaitDurable)
        aninda hata. ChangeLog/WAL durabilite SIRASINI sinar. }
      FDebugFaultAtWalFsync: Boolean;
      { P-69: apply sirasinda etiket KOSUCUSU. Toplu INSERT'te ardisik
        satirlar ayni etiketi tasir; satir basina iki sozluk islemi
        (TryGetValue + AddOrSetValue) yerine kosucu sayaci birikir,
        FlushTagRun grubu bitince BIR kez yazilir. Etiket -1..65535
        araliginda olabildiginden gecerlilik ayri bayrakta. }
      FApplyTagRun: Integer;
      FApplyTagRunCnt: Int64;
      FApplyTagRunOn: Boolean;
      { Sayac kuruldu mu? False ise tutulan harita guvenilmez; ilk COUNT
        isteginde tam taramayla kurulur. }
      FTagCountsValid: Boolean;
      { SKILL9 (Fix 9b) - SAYACIN TABANI. Sayac OTURUM YERELDIR: acilista
        bir kez kurulur ve yalnizca BU oturumun yazmalariyla guncellenir.
        Baska bir oturum ayni tabloya satir eklediginde sayac sessizce
        ESKIR; olculen ariza: 126.351 satirli tabloda `COUNT(*)` 0 dondu
        (ana oturum ayni sayida satiri ekleyip silince anahtar sayacdan
        silindi, diger oturumun satirlari hic sayilmadi). Bu yuzden sayac
        yalnizca TABANI hala guncelken guvenilirdir:
          FTagCountsDurableLsn = o sirada okunan durabil LSN
          FTagCountsOwnLsn     = o sirada motorun oturum LSN'i
        Baska bir oturum commit ettiginde durabil LSN ilerler; tazeleme
        gorunumu ilerlettiginde oturum LSN'i degisir. Ikisinden biri
        tutmuyorsa CountTable -1 doner ve yurutucu DOGRULAMALI tam tarama
        yapar (fail-closed: yanlis sayim yerine pahali dogru sayim). }
      FTagCountsDurableLsn: QWord;
      FTagCountsOwnLsn: QWord;
      { v3.2: otomatik sikistirma (H25). Varsayilan KAPALI; commit'ten SONRA
        yalniz esik asilinca calisir. Hata commit'i bozmaz. }
      FAutoCompactOn: Boolean;
      FAutoCompactRatio: Double;
      FAutoCompactMinBytes: Int64;
      FAutoCompactCount: Int64;
      FAutoCompactBusy: Boolean;
      FLastAutoCompactError: string;
      { v3.7: gunluk budama (retention). Varsayilan KAPALI; AutoCompact gibi. }
      FLogPruneOn: Boolean;
      FLogPruneDays: Integer;
      FLogPruneBases: Integer;
      FLogPruneErr: string;
      procedure MaybeLogPrune;
      function ValBytes: Int64;
      { v3.24 DUZELTME: True = VACUUM gerceklesti. Cagiran, eski motorun
        LSN'iyle durabilite bekleyemez (asagiya bakiniz). }
      function MaybeAutoCompact: Boolean;
      function AutoCompactBody(out OldBytes, NewBytes: Int64;
        MaxDeadRatio: Double; MinBytes: Int64): Boolean;
      { v3.4: cagiran oturumun yazma kumesi var mi? (eski BatchIsMine) }
      function BatchIsMine: Boolean;
      { v3.4: artik baska oturumun acik islemi HATA degildir; her oturum
        kendi kumesinde calisir. Yalniz salt-okunur denetimi kalir. }
      procedure RequireBatchWrite;
      { v3.4: oturum basina yazma kumesine cozulen erisimciler. }
      function OwnSet: TWriteSet;
      { SKILL25: saf flat plani klasik Order/Recs/Map kumesine cevirir. }
      procedure MaterializeFlat(S: TWriteSet);
      { SKILL31 §3: lazy FlatSet'i FlatKeys'ten yeniden kurar. }
      procedure EnsureFlatSet(S: TWriteSet);
      { SKILL25: kume bos ve yan etkisiz toplu DML icin uygun mu? }
      function CanStartFlat(S: TWriteSet): Boolean;
      procedure AppendFlatPut(S: TWriteSet; Key: QWord; Data: PByte;
        DataLen: Integer);
      { v3.24: yazma kumesi havuzu (bkz. FSetPool). }
      function AcquireSet(ASession: Cardinal): TWriteSet;
      procedure ReleaseSet(S: TWriteSet);
      { SKILL11A: CAGIRAN kapiyi (normal giris ya da EnterCleanup) TUTUYOR
        olmalidir. Kume havuza alindiysa True, alinmadiysa False doner;
        False ise cagiran kapiyi BIRAKTIKTAN SONRA S.Free etmelidir. }
      function ReleaseSetHeld(S: TWriteSet): Boolean;
      { SKILL11A: yazma kumesini FSets'ten dusuren TEK temizlik noktasi.
        CAGIRAN kapiyi (normal giris ya da EnterCleanup) TUTUYOR olmalidir.
        Donusu ReleaseSetHeld ile aynidir. }
      function DiscardSetHeld(S: TWriteSet): Boolean;
      function GetBatchMap: TVdbKvIdxMap;
      function GetBatchOrder: TList<QWord>;
      function GetBatchTagDelta: TDictionary<Integer, Int64>;
      function GetSavepoints: TList<TSavepointRec>;
      function GetBatchOpen: Boolean;
      property BatchMap: TVdbKvIdxMap read GetBatchMap;
      property BatchOrder: TList<QWord> read GetBatchOrder;
      property BatchTagDelta: TDictionary<Integer, Int64> read GetBatchTagDelta;
      property Savepoints: TList<TSavepointRec> read GetSavepoints;
      property BatchOpen: Boolean read GetBatchOpen;

    procedure InitBackend(const ADbPath: string; ACreate: Boolean;
      APoolPages: Integer; AReadOnly: Boolean = False;
      ABusyMs: Integer = VDB_DEF_BUSY_MS);
    { v3.2: salt-okunur oturumda yazma denemelerini acik hataya cevirir. }
    procedure RequireWritable(AAllowUnusable: Boolean = False);
    { SKILL13: <db>.repl\mode dosyasindan kalici replikasyon rolunu yukler. }
    procedure LoadReplPolicy;
    { Sprint C (4.2): motor POISONED ise (kurtarma basarisiz) okuma da
      yazma da reddedilir; butunluk garanti edilemez. }
    procedure EnsureEngineUsable;
    function NewEngine(const APath: string): TVdbPageEngine;
    function GetEncrypted: Boolean;
    function GetIsReadOnly: Boolean;
    function GetBusyTimeoutMs: Integer;
    function GetExclusiveAccess: Boolean;
    procedure SetExclusiveAccess(AValue: Boolean);
    { --- v4: mantiksal degisim gunlugu --- }
    function LogTag(P: PByte; L: Integer): Integer;
    procedure OpenChangeLog;
    procedure EnsureLogBase(AFlags: LongWord; const AReason: string);
    procedure LogPut(AKey: QWord; const AOld: TBytes; ANew: PByte; ANewLen: Integer);
    procedure LogDel(AKey: QWord; const AOld: TBytes);
    { SKILL25: eski deger isaretci+uzunluk — kopya TBytes yok. }
    procedure LogPutOldPtr(AKey: QWord; AOld: PByte; AOldLen: Integer;
      ANew: PByte; ANewLen: Integer);
    procedure LogDelPtr(AKey: QWord; AOld: PByte; AOldLen: Integer);
    procedure LogFinish;
    procedure LogAbort;
    procedure LogReplayCb(const E: TVdbLogEntry);
    function BuildLogSnapshotBody(TimestampMs, Version: Int64;
      const DestPath: string;
      out ActualTsMs, ActualSeq: Int64): Boolean;
    procedure ApplyBatch;
    { v3.4: anahtarin ILK yazimdan onceki motor degerini saklar (cakisma
      denetimi icin). }
    procedure NoteBefore(S: TWriteSet; Key: QWord);
    { R-yeni: write-set acikken yapilan motor/snapshot nokta okumasini
      kaydeder (FEngCs cagiran tarafindan tutulur). }
    procedure RecordRead(S: TWriteSet; Key: QWord;
      AScope: Integer; AStoreGen: QWord); inline;
    { P1-1: nokta okumasinin gozlemini kaydeder. AStoreGen deger okumadan
      ONCE orneklenmistir; kapsam ancak global sayac okuma penceresinde
      degismediyse guvenilirdir. FEngCs cagirandan. }
    procedure ObservePointRead(S: TWriteSet; Key: QWord;
      const Value: TBytes; Present: Boolean; G0: QWord);
    { R-yeni: write-set acikken yapilan taramanin neslini kaydeder;
      AScope = tablo kimligi (bilinmiyorsa -1). }
    procedure RecordScan(S: TWriteSet; AScope: Integer); inline;
    procedure EscalateScanScope(S: TWriteSet);
    { v3.4: commit ONCESI cakisma denetimi. Hicbir sey uygulanmadan once
      tum anahtarlar karsilastirilir; boylece yarim uygulama olmaz. }
    procedure VerifyNoConflict(S: TWriteSet);
    { --- v3.15: snapshot isolation (okuma gorunurlugu) --- }
    function SnapActive: Boolean;
    function SnapView(const S: TWriteSet; Key: QWord;
      out Present: Boolean; out Value: TBytes): Boolean;
    procedure SnapBuild(const S: TWriteSet);
    procedure SnapCapture(const S: TWriteSet);
    procedure SnapApplyPending;
    function EffectiveCount: Integer;
    procedure MaybeCheckpoint;
    { v3.44: sert WAL tavani erisimcileri (motor acikken iki tarafa da yazilir). }
    function GetWalMaxBytes: Int64;
    procedure SetWalMaxBytes(AValue: Int64);
    { P-178: arka plan checkpoint is parcacigi govdesi. Kilidi commit ile
      AYNI sirada alir; islem/parti acikken ERTELER. }
    procedure RunBackgroundCheckpoint;
    procedure SetCheckpointBackground(AValue: Boolean);
    procedure StopCheckpointThread;
    function PassFilter(Key: QWord; const Value: TBytes;
      TableFilter: Integer): Boolean; overload;
    function PassFilter(Key: QWord; Data: PByte; DataLen: Integer;
      TableFilter: Integer): Boolean; overload;
    procedure ScanCb(Key: QWord; const Value: TBytes);
    { v3.2: AS OF tarama geri cagirimi. Canli partinin kaplamasi BILEREK
      karistirilmaz: anlik goruntu yalniz commit edilmis sayfalardan gelir. }
    procedure AsOfCb(Key: QWord; const Value: TBytes);
    { v3.1: streaming tarama geri cagirimi (sifir-kopya: Data sayfa icindedir). }
    procedure StreamCbRaw(Key: QWord; Data: PByte; Len: Integer);
    { v3.3: sayfa numarali akitma (sayfa duzeyi zone map budamasi).
      P7-D: False donusu motor taramasini aninda durdurur. }
    function StreamCbRawPaged(Key: QWord; Data: PByte; Len: Integer;
      PageNo: LongWord): Boolean;
    { v3.1: etiket sayaci yardimcilari. }
    function TagOf(Data: PByte; Len: Integer): Integer;
    procedure TagAdd(Tag: Integer; Delta: Int64);
    { P-69: etiket kosucusunu FTagCounts'a isler (bir sozluk islemi). }
    procedure FlushTagRun;
    procedure TagBuildCb(Key: QWord; Data: PByte; Len: Integer);
    procedure RebuildTagCounts;
    function LoadTagCountsFromIdx: Boolean;
    { SKILL9 (Fix 9b): sayacin tabanini (durabil + oturum LSN) damgalar. }
    procedure NoteTagCountsBase;
    procedure GetTagSummary(out Tags: TVdbIdxTagArray);
    procedure MergeTagDeltas;
    { Sprint 3.3: VACUUM/Compact yardimcilari. }
    procedure CompactCb(Key: QWord; const Value: TBytes);
    { SKILL9 (Fix 9bx): bakim oncesi acik yazma islemi yoklamasi. }
    procedure RequireNoOpenWriteTxn;
    procedure SwapDbFile(const NewFilePath: string);
    { v3.2: ALTER DATABASE KEY. Yeni dosya yeni anahtar/parola ile yazilir;
      basarisizlikta ESKI kimlik bilgileri geri kurulur (dosya .bak'tan
      donerken yeni parolayla acmaya calismak backend'i kilitsiz birakirdi). }
    procedure SwapDbFileWith(const NewFilePath: string;
      const AKey: TBytes; const APassword: string; AHasPassword: Boolean);
    { v3.2: savepoint yardimcilari. }
    procedure JournalKey(S: TWriteSet; Key: QWord);
    procedure ClearSavepoints;
    function FindSavepoint(const Name: string): Integer;
    { v3.57: ortuk statement kapsami yardimcilari. }
    function FindInternalScope(AId: Integer): Integer;
    procedure RollbackScopeAt(ix: Integer);
  public
    { ADbPath: .odb dosya yolu. ACreate=True ise yoksa olusturur.
      ABusyMs: yazar kilidi icin bekleme (ms); 0 = bekleme yok.
      v3.2: cok okuyucu / tek yazici. }
    constructor Create(const ADbPath: string; ACreate: Boolean = True;
      APoolPages: Integer = VDB_DEF_POOL;
      ABusyMs: Integer = VDB_DEF_BUSY_MS);

    { Sprint 3.4: sifreli v3 dosyasi. Anahtar 32 baytlık AES-256'dir;
      parola verilirse PBKDF2-SHA256 ile turetilir. Sifresiz dosyaya
      anahtar vermek net hatadir. }
    { v3.18: sifreli dosyada da yazar kilidi bekleme suresi verilebilir;
      boylece cok surecli yazma sifreli dosyada da calisir. }
    constructor CreateWithKey(const ADbPath: string; const AKey: TBytes;
      ACreate: Boolean = True; APoolPages: Integer = VDB_DEF_POOL;
      ABusyMs: Integer = VDB_DEF_BUSY_MS);
    constructor CreateWithPassword(const ADbPath, APassword: string;
      ACreate: Boolean = True; APoolPages: Integer = VDB_DEF_POOL;
      ABusyMs: Integer = VDB_DEF_BUSY_MS);

    { v3.2: SALT-OKUNUR acilis. Dosya paylasimli kilit ile acilir: birden cok
      okuyucu ayni anda calisabilir, yazar (tam kilit) bekler. Hicbir yazma
      yapilmaz; WAL imajlari bellek katmanindan okunur, degisim gunlugu
      ACILMAZ (okuyucu <db>.log'a yazmaz).
      ABusyMs yalnizca kayit amaclidir (okuyucu kilidi beklemez). }
    constructor CreateReadOnly(const ADbPath: string;
      APoolPages: Integer = VDB_DEF_POOL; ABusyMs: Integer = VDB_DEF_BUSY_MS);
    destructor Destroy; override;

    property Engine: TVdbPageEngine read FEng;
    { SKILL9 (Fix 2b): IVDbStoreRefreshNotify uygulamasi. Yalnizca kayit
      tutulur; geri cagrim motorun tam tazeleme sonunda ateslenir. }
    procedure SetFullRefreshHandler(AProc: TVdbFullRefreshProc; AUser: Pointer);
    { SKILL13: IVdbReplHost uygulamasi (IVdbBackend'e metot eklenmez). }
    function ReplLogKey: TBytes;
    { v3: tasima grubu basligina yazilan veritabani kimligi. }
    function ReplDbId: QWord;
    procedure ReplEnsureDurableLog;
    procedure ReplEnsureLogBase;
    procedure ReplSetApply(AValue: Boolean);
    procedure ReplSetRole(ARole: TVdbReplRole; AEpoch: QWord);
    procedure ReplGetRole(out ARole: TVdbReplRole; out AEpoch: QWord);
    property IsReadOnly: Boolean read FReadOnly;
    property BusyMs: Integer read FBusyMs;
    { v3.63 (SKILL5 7.1): bakim kilidi bekleme suresi (ms, varsayilan 3000).
      Dosya degistirme baslamadan once OS seviyesinde tam kilit denenir;
      alinamazsa degistirmeye BASLANMAZ ve hata doner (fail-closed). }
    property MaintenanceLockMs: Integer
      read FMaintenanceLockMs write FMaintenanceLockMs;
    { Sprint 3.4: sayfa sifreleme durumu ve anahtar parmak izi (8 hex). }
    property Encrypted: Boolean read GetEncrypted;
    { SKILL16: IVdbStoreKeyProvider uygulamasi (arayuz listesinde). Ham
      acilis anahtarini SALT OKUNUR verir; kopya uretir, cagiran serbest
      birakir. Duz metin depoda bos dizi. }
    function GetStoreKey: TBytes;
    function KeyFingerprint: string;
    { Checkpoint esigi (bayt). 0 = yalnizca kapanis/Flush'ta. }
    property CheckpointBytes: Int64 read FCheckpointBytes write FCheckpointBytes;
    { v3.44 / SKILL3 §6.3: WAL icin SERT bayt tavani (0 = kapali).
      Yumusak esikten (`CheckpointBytes`) farki: asildiginda commit
      REDDEDILIR (`ecLimit`), yani WAL sinirsiz buyuyemez. Tavanin yarisina
      gelince `MaybeCheckpoint` senkron checkpoint ile WAL'i budar. }
    property WalMaxBytes: Int64 read GetWalMaxBytes write SetWalMaxBytes;
    { P-178: esik asildiginda checkpoint'i ARKA PLANDA yap. Varsayilan
      False (davranis degismez). Acikken commit, checkpoint I/O'sunu
      beklemez; checkpoint kendi is parcaciginda, ayni kilit sirasiyla
      yapilir ve acik islem/parti varken ERTELENIR (veri butunlugu). }
    property CheckpointBackground: Boolean
      read FCheckpointBg write SetCheckpointBackground;
    { P-178: arka planda tamamlanan checkpoint sayisi ve son hata metni. }
    property BackgroundCheckpointRuns: Int64 read FBgCkRuns;
    property BackgroundCheckpointError: string read FBgCkErr;
    { P-DUR v2: Flush'ta fsync yapilsin mi? True = her autocommit yaziminda
      fsync (tam dayaniklilik). False = fsync checkpoint'e ertelenir (SQLite
      synchronous=NORMAL). Olculen fark: fsync ~360 us/islem. }
    property DurableOnFlush: Boolean read FDurableOnFlush write FDurableOnFlush;
    { v3.32 TEK DOSYA: degisim gunlugu (PITR/replikasyon) acik mi? Varsayilan
      False: `<db>.gen` ve `<db>.log/` olusmaz, dizinde yalniz `.odb` kalir.
      Acmadan once veritabani KAPALI olmali (acilista okunur). }
    property ChangeLogEnabled: Boolean
      read FChangeLogEnabled write FChangeLogEnabled;
    { SKILL13: degisim gunlugunu ACIK veritabani uzerinde, ilk yazimdan
      ONCE acar. Once ayarlanip sonra acilamayan `ChangeLogEnabled`
      ozelliginin aksine bu yol GERCEKTEN calisir: taban imaji mevcut
      commit'li durumdan alinir. ADurable=True iken her grup fsync edilir
      (replikasyon icin ZORUNLU). Basarisizlikta acik istisna firlatilir:
      sessizce duz metne donulmez. }
    procedure EnableChangeLog(const ADurable: Boolean = True);
    { P-58c: tek surecli erisim modu. True iken dosya kilidi syscall'lari
      atlanir (LockReserve + LockExclusive + UnlockGen + UnlockStream).
      Uygulama tek surec oldugunu BILIYORSA acar. Varsayilan False. }
    property ExclusiveAccess: Boolean
      read GetExclusiveAccess write SetExclusiveAccess;

    procedure Put(Key: QWord; const Value: TBytes);
    procedure PutPtr(Key: QWord; Data: PByte; DataLen: Integer);   // P-65
    function Get(Key: QWord; out Value: TBytes): Boolean;
    function Delete(Key: QWord): Boolean;
    function Exists(Key: QWord): Boolean;
    function Count: Integer;

    procedure ScanAll(out Keys: TQWordArray; out Vals: TValArray;
      TableFilter: Integer = -1);
    { v3.1: tablo basina canli satir sayisi (O(1)). Tam taramayla AYNI
      yuklem: TableFilter<0 ise tum anahtarlar. Etiket cozucusu yoksa -1. }
    function CountTable(TableFilter: Integer): Int64;
    function ScanRawIterAll(TableFilter: Integer;
      Cb: TVDbRawCb; User: Pointer): Boolean;
    { v3.3: sayfa numarali ham tarama; `Skip[i] <> 0` sayfalar hic acilmaz. }
    function ScanRawIterAllPaged(TableFilter: Integer;
      Skip: PByte; SkipCount: Integer;
      Cb: TVDbRawPageCb; User: Pointer): Boolean;
    { v3.3: veri surum damgasi (zone map onbellegi icin). }
    function DataStamp: QWord;

    { v3.2: AS OF — WAL penceresindeki ilk Sequence commit'in sonundaki
      tutarli goruntuden (TableFilter'a uyan) satirlari okur. Anlik goruntu
      gecici bir kopya uzerinde kurulur (canli dosyaya dokunulmaz). }
    function ScanAllAt(TableFilter, Sequence: Integer;
      out Keys: TQWordArray; out Vals: TValArray;
      out ActualSequence: Integer): Boolean;
    function AsOfMaxSequence: Integer;

    procedure BeginBatch;
    procedure CommitBatch;
    procedure AbortBatch;
    procedure Flush;
    procedure BeginWrite;   // P-58b
    procedure EndWrite;     // P-58b
    function GetInBatch: Boolean;
    { v3.4: acik yazma islemi 0 veya 1 tane mi? (DDL/SAVEPOINT kosulu) }
    function SoleWriter: Boolean;
    function StoreGenStamp: Int64;
    { SKILL12: tablo basina durabil commit sayaci (disk indeks damgasi). }
    function StoreScopeStamp(Scope: Integer): Int64;
    { R3: cagiran is parcacigi FEngCs'i tutuyor mu (kilit ters cevrilmesi
      denetimi). Tembel indeks insasi bu durumda FIdxBuildCs ALMAZ. }
    function EngineGateHeld: Boolean;
    { IVdbReadGate: okuma dongusu kapsaminda motor kapisini tut. }
    procedure EnterReadGate;
    procedure LeaveReadGate;

    { v3.2: ALTER DATABASE KEY — dosya yeni parola ile yeniden sifrelenir.
      Acik parti varken reddedilir; islem atomiktir (tmp + .bak). }
    procedure Rekey(const NewPassword: string);

    { --- v3.2: yonetim / olcum (v2 TVDb API esdegeri) --- }
    function GetDeadBytes: Int64;
    function GetDataFileSize: Int64;
    function GetAutoCompactEnabled: Boolean;
    procedure SetAutoCompactEnabled(AValue: Boolean);
    function GetAutoCompactRatio: Double;
    procedure SetAutoCompactRatio(AValue: Double);
    function GetAutoCompactMinBytes: Int64;
    procedure SetAutoCompactMinBytes(AValue: Int64);
    function GetAutoCompactCount: Int64;
    function GetLastAutoCompactError: string;
    { R2-C-2: son CommitBatch'te olusan commit/durabilite sorunlari.
      Bos = son commit temiz. Birlesik hata metni yukari da firlatilir;
      bu erisim, istisnayi yakalayan ust katmanin yarim durumu
      raporlayabilmesi icindir. }
    function GetLastCommitProblem: string;
    function AutoCompact(out OldBytes, NewBytes: Int64;
      MaxDeadRatio: Double; MinBytes: Int64): Boolean;
    { v4: gunluk / PITR }
    function LogSupported: Boolean;
    function LogStatus: string;
    function LogRangeInfo(out MinSeq, MaxSeq: Int64;
      out MinTsMs, MaxTsMs: Int64; out BaseCount: Integer): Boolean;
    function BuildLogSnapshot(TimestampMs, Version: Int64;
      const DestPath: string;
      out ActualTsMs, ActualSeq: Int64): Boolean;
    function ScanAllAtLogTime(TableFilter: Integer;
      TimestampMs, Version: Int64;
      out Keys: TQWordArray; out Vals: TValArray;
      out ActualTsMs, ActualSeq: Int64): Boolean;
    function ArchiveLogSet(const DestDir: string): Int64;
    { v3.7: gunluk budama }
    function GetLogPruneEnabled: Boolean;
    procedure SetLogPruneEnabled(AValue: Boolean);
    function GetLogPruneKeepDays: Integer;
    procedure SetLogPruneKeepDays(AValue: Integer);
    function GetLogPruneKeepBases: Integer;
    procedure SetLogPruneKeepBases(AValue: Integer);
    function LogPrune(out ADroppedSegments, ADroppedBaseFiles: Integer;
      out ABytesFreed: Int64; out AErr: string): Boolean;
    function GetLastLogPruneError: string;
    { v4: replikasyon }
    function ReplSupported: Boolean;
    { SK19-08: ReplSupported "mimari yetenek"tir; ReplHealthy ise gunluk
      zincirinin SU AN yazilabilir oldugunu soyler (son hata yok, askida
      degil). START/PUMP/PRUNE ve saglik raporu bunu kullanir. }
    function ReplHealthy: Boolean;
    { SK19-08: YALNIZ TEST. LogFinish'te yapay hata uretir. }
    procedure DebugSetFaultAtLogFinish(AValue: Boolean);
    { SK19-07: politika dosyasi bozuksa yazma fail-closed reddedilir;
      bu ozellik teshis icin nedeni gosterir (bos = sorun yok). }
    property ReplPolicyError: string read FReplPolicyErr;
    procedure ReplSuspendLog(ASuspend: Boolean);
    function ReplAppendGroup(const ARaw: TBytes; out AErr: string): Boolean;


    { v3.2: SAVEPOINT. Parti kaplamasi UZERINDE calisir; motora hicbir sey
      yazilmadigi icin geri alma yalnizca kaplama gunlugu ile yapilir. }
    procedure Savepoint(const Name: string);
    function RollbackToSavepoint(const Name: string): Boolean;
    function ReleaseSavepoint(const Name: string): Boolean;
    { v3.57: ORTUK statement kapsami (explicit transaction icinde statement
      atomikligi). Cagiran: SQL katmani, her yazma cumlesinin cevresinde.
      Sozlesme:
        * BeginStmtScope: acik yazma kumesi YOKSA -1 doner (yapilacak is yok).
        * ReleaseStmtScope: basarili cumleden sonra; veri COMMIT EDILMEZ.
        * RollbackStmtScope: hata yolunda; yalnizca BU cumlenin yazimlari
          kaplamadan dusurulur (onceki cumlelerin yazimlari KORUNUR).
        * Kimlik bulunamazsa (cumle icinde COMMIT/ROLLBACK oldu) sessizce
          doner. Istisna firlatmaz: asil hatayi maskelememeli. }
    function BeginStmtScope: Integer;
    procedure ReleaseStmtScope(AId: Integer);
    procedure RollbackStmtScope(AId: Integer);

    function EnsureColumnKey: QWord;
    function ColumnKeyId: QWord;
    function ColumnKeyPath: string;
    function FileEncrypted: Boolean;
    procedure SetBeforeCommit(Proc: TDbCommitHook);
    function GetDirty: Boolean;
    function GetDurableOnFlush: Boolean;
    procedure SetDurableOnFlush(AValue: Boolean);
    procedure WaitForeignTxn(ASessionId: Cardinal);
    procedure RefreshBatchSnapshot;
    { F-45 (SKILL6 01): islem bazli SERIALIZABLE bayragi. BEGIN'den hemen
      once cagrilir; yalniz o oturumun baslatacagi yazma kumesini etkiler. }
    procedure SetTxIsolation(ASerializable: Boolean);
    function GetFilePath: string;
    procedure SetRowTagFunc(AValue: TVDbRowTagFunc);

    { Sprint 3.1: sayfa motorunun tam butunluk denetimi (CRC + freelist
      + heap + tasma zincirleri). Acik parti varsa denetim yapilmaz. }
    function Verify(out Report: string): Boolean;
    { v3.9: kilit gozlemi (test/teshis). Normalde 0; her genel islemden
      sonra 0 olmali. MaxDepth, ic ice girislerin ulastigi en yuksek
      derinligi gosterir (orn. ScanAll -> ScanCb -> OwnSet = 2). }
    function DebugLockDepth: Integer;
    { v3.16: FEngCs kancalari -> islem kapsamli sayfa deposu kilidi. }
    procedure StoreReadEnter;
    procedure StoreReadLeave;
    function DebugLockMaxDepth: Integer;
    { SKILL25: opsiyonel toplu DML (IVdbBatchDml). Satir-satir
      Delete/Get/PutPtr ile ayni yazma kumesi semantigi. }
    procedure BatchDeleteImpl(const Keys: array of QWord; AllExist: Boolean;
      out ADeleted: Integer);
    procedure BatchDeleteImplHinted(const Keys: array of QWord; AllExist: Boolean;
      const HintPages: array of LongWord; const HintSlots: array of Integer;
      const HintDirs: array of LongWord; out ADeleted: Integer);
    procedure BatchDeleteKeys(const Keys: array of QWord; out ADeleted: Integer);
    procedure BatchDeleteExistingKeys(const Keys: array of QWord;
      out ADeleted: Integer);
    procedure BatchDeleteExistingKeysHinted(const Keys: array of QWord;
      const HintPages: array of LongWord; const HintSlots: array of Integer;
      const HintDirs: array of LongWord; out ADeleted: Integer);
    procedure BatchGetFlat(const Keys: array of QWord; var Buf: TBytes;
      out Offs: array of Integer; out Lens: array of Integer;
      out HintPages: array of LongWord; out HintSlots: array of Integer);
    procedure BatchPutFlat(const Keys: array of QWord; var Buf: TBytes;
      const Offs: array of Integer; const Lens: array of Integer;
      const HintPages: array of LongWord; const HintSlots: array of Integer);
    { SKILL29: flat put kumesine yeni anahtarlari toplu ekler
      (IVdbBatchFlatAppend). Kosullar uymazsa False ve degisiklik yok. }
    function AppendFlatPutBatch(const Keys: array of QWord;
      const Data: TBytes; const Offs, Lens: array of Integer;
      out AAppended: Integer): Boolean;
    { SKILL31 §3: kesin artan yeni PK'lar icin varlik sorgusunu atlayan
      ic bilgi isareti (IVdbBatchFlatNew). }
    function MarkFlatBatchKnownNew(const Keys: array of QWord;
      AExpectedGen: QWord): Boolean;
    function GetStoreGen(out G: QWord): Boolean;
    { SKILL27 P2: toplu INT aralik UPDATE (IVdbBatchIntPatch). Tek sayfa
      gecisinde oku+guncelle; sonuc flat yazma kumesine baglanir. }
    function PatchIntRows(const Keys: array of QWord;
      const InPages: array of LongWord; const InSlots: array of Integer;
      PatchFn: TVdbRowPatchFunc; ColIdx: Integer; SetMode: Boolean;
      Op: Char; Operand: Int64; out AUpdated: Integer): Boolean;
    procedure GetLocations(const Keys: array of QWord;
      out Pages: TLongWordArray; out Slots: TInt32Array);
    procedure GetLocationsDir(const Keys: array of QWord;
      out Pages: TLongWordArray; out Slots: TInt32Array;
      out Dirs: TLongWordArray);
    function TakeInsertHints(out Keys: TQWordArray;
      out Pages: TLongWordArray; out Slots: TInt32Array;
      out Dirs: TLongWordArray): Boolean;
    { SKILL26 P1: toplu varlik sorgusu (IVdbBatchExists). Exists ile ayni
      semantik; kilit/own-set bir kez alinir. }
    procedure ExistsMany(const Keys: array of QWord;
      var Flags: array of Boolean);
    { R-06: kilit teshisi (IVdbDiagHost). Salt okunur; kilit almaz. }
    procedure DiagLockInfo(out AInfo: TVdbDiagLockInfo);
    { P-150 B-4: YALNIZ testler icin ariza enjeksiyonu. N > 0 ise
      ApplyBatch N yazimi uyguladiktan sonra yapay istisna firlatir;
      0 = kapali (uretim varsayilani). Yarim uygulama geri alma yolunu
      kapida dogrulamak icindir. }
    procedure DebugSetApplyFaultAfter(N: Integer);
    { SKILL11: YALNIZ testler icin. True ise toplu yazim motora UYGULANDIKTAN
      sonra, motor commit'i (WAL) yazilmadan once yapay istisna firlatilir.
      "Uygulandi ama commit edilemedi" sinifini deterministik uretir;
      CommitBatch'in syncLsn = 0 kurtarma yolunu (RecoverAfterDurabilityFailure)
      dogrular. False = kapali (uretim varsayilani). }
    procedure DebugSetFaultAfterApply(AValue: Boolean);
    { SK19-02: yalniz test. WAL fsync (AwaitDurable) aninda yapay hata;
      ChangeLog'un WAL'den ONCE kalici olmadigini dogrular. }
    procedure DebugSetFaultAtWalFsync(AValue: Boolean);

    { Sprint 3.2: checkpoint sonrasi bayt-bayt yedek; geri yukleme dosyayi
      atomik degistirir (eski dosya .bak kalir), WAL/idx temizlenir, motor
      yeniden acilir. Ust katman semayi yeniden yuklemelidir. }
    procedure BackupTo(const DestPath: string);
    { P-181: taban yedege gore yalnizca degisen sayfalari yazar; sonuc
      yine tam .odb'dir. }
    procedure BackupIncrementalTo(const BasePath, DestPath: string;
      out PagesCopied, PagesTotal: LongWord);
    { P-181: yedek dosyasinin fiziksel butunluk denetimi. }
    function VerifyBackup(const Path: string; out Report: string): Boolean;
    { P-184 (C-10): acilis kurtarma uyarisi (bos = temiz). }
    function WalRecoveryWarning: string;
    procedure RestoreFrom(const SrcPath: string);
    { P-182: v3 motor metrikleri (Prometheus satirlari). }
    function MetricsText: string;
    { SKILL2 §20.2 (G2): onbellek metrikleri (isabet orani, kirli
      sayfa, flush sayisi/sayfa/suresi). v3 gercek sayaclari doner. }
    function GetCacheStats: TVdbCacheStats;

    { Sprint 3.3: VACUUM - canli kayitlar yeni ve sikisik dosyaya yazilir,
      atomik olarak yerine konur; bos sayfalar/olu baytlar dosyadan duser.
      Eski dosya .bak kalir. Ust katman semayi yeniden yuklemelidir. }
    procedure Compact(out OldBytes, NewBytes: Int64);
  end;

{$IFDEF APPLPROF}
  { P-72 arastirma birimi (bkz. implementation): ApplyBatch'in Insert /
  etiket / gunluk yollarinin QPC alt zamanlari. }
  procedure AppProfReset;
  procedure AppProfUs(out InsUs, TagUs, LogUs: Double; out N: Int64);
{$ENDIF}

var
  { SK19-02 (yalniz test) sirali kanit: ChangeLog grubu BASARIYLA yazildigi
    (ve durabil modda fsync edildigi) ANDA motorun commit LSN'i ve o sirada
    DURABIL olan en buyuk LSN. Dogru sirada WAL once fsync edildigi icin
    Durabil >= Lsn olur; eski sirada gunluk once yazilip WAL sonra fsync
    edildigi icin Lsn > Durabil cikar. Uretimde okunmaz/yazilmaz. }
  VdbDebugLogAtFinishLsn: LongWord = 0;
  VdbDebugLogAtFinishDurable: LongWord = 0;

implementation

{$IFDEF APPLPROF}
{ P-72 arastirma: ApplyBatch icindeki ucisan yollarin (Insert/Tag/Log)
  QPC tabanli alt zamanlarindan paylarini gormek icin olcum birimi.
  p67diag -dAPPLPROF ile okur. Normal surum hicbir sey bilmez.
  Windows birimi KASITLI cekilmez: SysUtils.DeleteFile'i golgeledigi
  biliniyor (22 cagri noktasi); yalnizca iki API external alinir. }
procedure QueryPerformanceCounter(var lpPerformanceCount: Int64);
  stdcall; external 'kernel32' name 'QueryPerformanceCounter';
function QueryPerformanceFrequency(var lpFrequency: Int64): LongBool;
  stdcall; external 'kernel32' name 'QueryPerformanceFrequency';
var
  APQpf: Int64 = 0;
  APIns: Int64 = 0;
  APTag: Int64 = 0;
  APLog: Int64 = 0;
  APN: Int64 = 0;

function APQpc: Int64; forward;

function APQpc: Int64;
var
  c: Int64;
begin
  if APQpf = 0 then
    QueryPerformanceFrequency(APQpf);
  QueryPerformanceCounter(c);
  Result := c;
end;

procedure AppProfReset;
begin
  APIns := 0;
  APTag := 0;
  APLog := 0;
  APN := 0;
end;

procedure AppProfUs(out InsUs, TagUs, LogUs: Double; out N: Int64);
var
  q: Double;
begin
  if APQpf = 0 then
    QueryPerformanceFrequency(APQpf);
  q := 1000000 / APQpf;
  InsUs := APIns * q;
  TagUs := APTag * q;
  LogUs := APLog * q;
  N := APN;
end;
{$ENDIF}

var
  { v3.2: AS OF gecici dosya adlari icin surec ici sayac (okuyucular PARALEL
    calisir; sabit ad cakismaya ve yarisa yol acardi). }
  GAsOfCounter: LongInt = 0;


function TVdbBackendV3.GetEncrypted: Boolean;
begin
  Result := (FEng <> nil) and FEng.Encrypted;
end;

function TVdbBackendV3.KeyFingerprint: string;
begin
  if FEng <> nil then Result := FEng.KeyFingerprint
  else Result := '';
end;

function TVdbBackendV3.GetStoreKey: TBytes;
begin
  Result := nil;
  if not Encrypted then Exit;
  SetLength(Result, Length(FKey));
  if Length(FKey) > 0 then Move(FKey[0], Result[0], Length(FKey));
end;

procedure TVdbBackendV3.InitBackend(const ADbPath: string; ACreate: Boolean;
  APoolPages: Integer; AReadOnly: Boolean; ABusyMs: Integer);
begin
  FPath := ADbPath;
  FReadOnly := AReadOnly;
  FBusyMs := ABusyMs;
  { v3.63 (SKILL5 7.1): bakim kilidi varsayilan bekleme suresi. }
  FMaintenanceLockMs := 3000;
  FSets := TDictionary<Cardinal, TWriteSet>.Create;
  FPendingSerializable := TDictionary<Cardinal, Boolean>.Create;
  FSetPool := TList<TWriteSet>.Create;
  FAlien := TDictionary<QWord, Int64>.Create;
  FUndo := TDictionary<QWord, TSnapRec>.Create;
  FPendSnap := TList<TSnapPend>.Create;
  FCommitGen := 0;
  FStmtScopeSeq := 0;
  FEngCs := TVdbGate.Create;
  FEngCs.OnFirstEnter := StoreReadEnter;
  FEngCs.OnLastLeave := StoreReadLeave;
  FHintCs := TCriticalSection.Create;
  FReplayCs := TVdbGate.Create;  { P-184 }
  { SK19-01: is parcacigi kapsamli replikasyon uygulama izni. }
  FReplApplyGate := TVdbGate.Create;
  FTagCounts := TDictionary<Integer, Int64>.Create;
  { v3.2: otomatik sikistirma v2 ile AYNI varsayilanlar (KAPALI). }
  FAutoCompactOn := False;
  FAutoCompactRatio := 0.35;
  FAutoCompactMinBytes := 4 * 1024 * 1024;
  FAutoCompactCount := 0;
  FAutoCompactBusy := False;
  FLastAutoCompactError := '';
  FLogPruneOn := False;
  FLogPruneDays := 30;
  FLogPruneBases := 2;
  FLogPruneErr := '';
  FDirty := False;
  FCheckpointBytes := VDB_V3_CHECKPOINT_BYTES;
  { v3.44 / SKILL3 §6.3: WAL sert tavani varsayilan ACIK (64 MB). }
  FWalMaxBytes := VDB_WAL_MAX_BYTES;
  { SKILL28 P1: arka plan checkpoint varsayilan ACIK. WAL commit'i
    durabil olduktan sonra checkpoint I/O'su commit kritik bolumunu
    bekletmez; sert WAL tavani yaklasinca MaybeCheckpoint yine senkron
    checkpoint yapar. Parcacik ilk esik asiminda tembel baslatilir. }
  FCheckpointBg := True;
  FBgCkThread := nil;
  FBgCkRuns := 0;
  FBgCkErr := '';
  FBgCkPending := 0;
  FDurableOnFlush := True;   { P-DUR v2: varsayilan tam dayaniklilik }
  { v3.32 TEK DOSYA: degisim gunlugu varsayilan KAPALI (opt-in). }
  FChangeLogEnabled := False;
  FPoolPages := APoolPages;
  FEng := NewEngine(ADbPath);
  try
    FEng.Open(ACreate, AReadOnly, ABusyMs);
    { v3.44: sert WAL tavani her motor kurulusunda uygulanir. }
    FEng.WalMaxBytes := FWalMaxBytes;
  except
    FreeAndNil(FEng);
    raise;
  end;
  { Parola modunda turetilmis ham anahtar; VACUUM/RESTORE yeniden acarken
    ayni anahtar kullanilir. }
  FKey := Copy(FEng.Store.Key, 0, Length(FEng.Store.Key));
  FPassword := '';
  FHasPassword := False;
  { v3.1: satir sayaci. FRowTag bu noktada henuz atanmamis olabilir;
    TVTableDb.CreateBackend hemen ardindan atar ve SetRowTagFunc sayaci
    .idx ozetinden (tarama YAPMADAN) yukler. Ozet yoksa ilk COUNT isteginde
    bir kez tam taramayla kurulur. }
  FTagCountsValid := False;
  FEng.OnTagSummary := GetTagSummary;
  { v4: degisim gunlugu. FRowTag bu noktada atanmamis olabilir; etiket
    cozucusu yoksa TableId -1 yazilir (replay KV duzeyinde oldugu icin
    dogruluk ETKILENMEZ). }
  FLog := nil;
  FLogInGroup := False;
  FLogSuspended := False;
  FDurableChangeLog := False;
  FLogProblem := '';
  FLogBaseSeq := 0;
  { SKILL13: kalici replikasyon rolu (mode dosyasi) acilista geri yuklenir;
    boylece standby yazma yasagi yeniden acilista da gecerlidir. }
  FReplRole := vrrNone;
  FReplEpoch := 0;
  LoadReplPolicy;
  { v3.32 TEK DOSYA: degisim gunlugu (PITR/replikasyon altyapisi) artik
    OPT-IN. Varsayilan kapali oldugu icin `<db>.gen` dosyasi ve `<db>.log/`
    dizini olusmaz; dizinde yalniz `.odb` kalir. Kapaliyken PITR/replikasyon
    istekleri net hata verir (LogStatus), sessiz yalan yok. }
  { v3.2: salt-okunur okuyucu degisim gunlugune YAZMAZ ve taban imaji
    uretmez; <db>.log dizini okuyucu tarafindan olusturulmaz. }
  if FReadOnly then
  begin
    FLogProblem := 'salt-okunur oturum: degisim gunlugu kapali';
    Exit;
  end;
  if not FChangeLogEnabled then
  begin
    FLogProblem := 'degisim gunlugu kapali (opt-in: ChangeLogEnabled)';
    Exit;
  end;
  OpenChangeLog;
end;

function TVdbBackendV3.NewEngine(const APath: string): TVdbPageEngine;
begin
  if FHasPassword then
    Result := TVdbPageEngine.CreateWithPassword(APath, FPassword, FPoolPages)
  else if Length(FKey) > 0 then
    Result := TVdbPageEngine.CreateWithKey(APath, FKey, FPoolPages)
  else
    Result := TVdbPageEngine.Create(APath, FPoolPages);
end;

procedure TVdbBackendV3.SetFullRefreshHandler(AProc: TVdbFullRefreshProc;
  AUser: Pointer);
begin
  { SKILL9 (Fix 2b): yalnizca kayit. Motor bunu tam tazeleme sonunda
    (kilitleri altinda) cagirir. }
  if FEng <> nil then
    FEng.SetOnFullRefresh(AProc, AUser);
end;

{ --------------------------------------------------- v4: degisim gunlugu }

function TVdbBackendV3.LogTag(P: PByte; L: Integer): Integer;
begin
  if not Assigned(FRowTag) then Exit(-1);
  if (L = 0) or (P = nil) then Exit(-1);
  Result := FRowTag(P, L);
end;

procedure TVdbBackendV3.EnsureLogBase(AFlags: LongWord;
  const AReason: string);
var
  name, dest, baseDir: string;
  seq: Int64;
begin
  if (FLog = nil) or (not FLog.Enabled) then Exit;
  { Taban imaj DURABIL olmali: once checkpoint (WAL veri dosyasina iner),
    sonra depo handle'i uzerinden kopya. }
  FEng.Checkpoint(True);
  baseDir := IncludeTrailingPathDelimiter(FLog.Dir) + 'base';
  ForceDirectories(baseDir);
  seq := FLog.LastSeq + 1;
  { v3.18 DUZELTME — SUREÇLER ARASI DOSYA ADI CAKISMASI (olculdu: 8
    paralel yazarda "Unable to create ...b-468-452.odb.tmp"). Ad yalniz
    (seq, lsn) ikilisinden uretiliyordu; iki surec AYNI ikiliyi hesaplayinca
    ayni gecici dosyaya yazmaya calisiyordu. Surec kimligi eklendi; ad artik
    surecler arasi benzersiz. Okuma yolu adi COZMEZ: ad BASE kaydinin
    icinde saklanir (WriteBase/ABaseName). }
  name := 'b-' + VDbProcessToken + '-' + IntToStr(seq) + '-' +
    IntToStr(FEng.Store.LSN) + '.odb';
  dest := IncludeTrailingPathDelimiter(baseDir) + name;
  if FileExists(dest) then
    if not DeleteFile(dest) then
    begin
      FLogProblem := 'gunluk taban dosyasi silinemedi: ' + dest;
      Exit;
    end;
  FEng.Store.CopyCommittedTo(dest);
  FLogBaseSeq := FLog.WriteBase(FEng.Store.LSN, VDbFileBytes(dest),
    VdbLogNowMs, AFlags, name);
  if FLogBaseSeq <= 0 then
    FLogProblem := 'taban isareti yazilamadi (' + AReason + ')';
end;

procedure TVdbBackendV3.OpenChangeLog;
var
  rd: TVdbLogReader;
  bases: TVdbLogBaseArray;
  lastSeq: Int64;
  lastLsn: LongWord;
  hasGroup: Boolean;
begin
  FLog := TVdbChangeLog.Create;
  FLog.SyncGroups := FDurableChangeLog;
  try
    FLog.Open(FPath, True, FKey);
  except
    on E: Exception do
    begin
      { Gunluk ACIKCA kapali: yazma yolu degismez, ama PITR/replikasyon
        istekleri net hata verir (sessiz yalan yok). }
      FLogProblem := 'degisim gunlugu acilamadi: ' + E.Message;
      Exit;
    end;
  end;
  if not FLog.Enabled then
  begin
    FLogProblem := FLog.LastError;
    if FLogProblem = '' then FLogProblem := 'degisim gunlugu kapali';
    Exit;
  end;
  FLogProblem := '';
  rd := TVdbLogReader.Create(FPath, FKey);
  try
    bases := rd.ListBases;
    if Length(bases) = 0 then
    begin
      { Bu dosya icin gunlugun baslangici: taban imajini SIMDI al. }
      EnsureLogBase(0, 'ilk taban');
      Exit;
    end;
    { Gunluk ile motor ayni noktada mi? Son grubun END kaydindaki motor
      LSN'i ile canli LSN karsilastirilir. Farkli ise: ya commit ile gunluk
      yazimi arasinda cokme oldu (BOSLUK) ya da dosya degistirildi
      (VACUUM/RESTORE) ve isaret yazilamadi. Iki durumda da yeni bir NESIL
      KOPMASI tabani yazilir: bu andan ONCESI icin PITR REDDEDILIR, sonrasi
      icin tam calisir. }
    hasGroup := rd.LastState(lastSeq, lastLsn);
    if hasGroup and (lastLsn <> FEng.Store.LSN) then
      EnsureLogBase(1, 'gunluk/motor LSN uyusmazligi: gunluk ' +
        IntToStr(lastLsn) + ' motor ' + IntToStr(FEng.Store.LSN));
  finally
    rd.Free;
  end;
end;

procedure TVdbBackendV3.EnableChangeLog(const ADurable: Boolean);
begin
  if FReadOnly then
    raise EVdbBackendV3.Create('salt-okunur veritabani: degisim gunlugu acilamaz');
  if FLog <> nil then
  begin
    if ADurable then
    begin
      FDurableChangeLog := True;
      FLog.SyncGroups := True;
    end;
    Exit;
  end;
  FChangeLogEnabled := True;
  FDurableChangeLog := ADurable;
  OpenChangeLog;
  if (FLog = nil) or (not FLog.Enabled) then
    raise EVdbBackendV3.Create('degisim gunlugu acilamadi: ' + FLogProblem);
end;

procedure TVdbBackendV3.LogPut(AKey: QWord; const AOld: TBytes; ANew: PByte; ANewLen: Integer);
begin
  if FLogSuspended then Exit;
  if (FLog = nil) or (not FLog.Enabled) then Exit;
  if not FLogInGroup then
  begin
    FLog.BeginGroup;
    FLogInGroup := True;
  end;
  { P-68: yeni-deger yolu (eski deger yok — toplu INSERT'in ezici
    cogunlugu) ayirmasiz: deger dogrudan gunluk grup tamponuna kopyalanir.
    Eski deger varsa (guncelleme) TBytes yolu kalir. }
  if (Length(AOld) = 0) and (ANewLen > 0) then
    FLog.AddPutPtr(LogTag(ANew, ANewLen), AKey, ANew, ANewLen)
  else
  begin
    { P-38: ANew pointer olarak gelir; TBytes yalnizca gunluk acikken
      kullanilir. B/3 devami: tampon NESNE omurludur; satir basina ayirma
      yerine yalnizca boyu degistiginde SetLength cagrilir. AddPut degeri
      aninda kopyaladigi icin icerik kullanimdan sonra degismez. }
    if ANewLen > 0 then
    begin
      if Length(FLogNewBuf) <> ANewLen then
        SetLength(FLogNewBuf, ANewLen);
      Move(ANew^, FLogNewBuf[0], ANewLen);
      FLog.AddPut(LogTag(ANew, ANewLen), AKey, AOld, FLogNewBuf);
    end
    else
      FLog.AddPut(LogTag(ANew, ANewLen), AKey, AOld, nil);
  end;
end;

procedure TVdbBackendV3.LogDel(AKey: QWord; const AOld: TBytes);
begin
  if FLogSuspended then Exit;
  if (FLog = nil) or (not FLog.Enabled) then Exit;
  if not FLogInGroup then
  begin
    FLog.BeginGroup;
    FLogInGroup := True;
  end;
  if Length(AOld) > 0 then
    FLog.AddDel(LogTag(@AOld[0], Length(AOld)), AKey, AOld)
  else
    FLog.AddDel(LogTag(nil, 0), AKey, AOld);
end;

procedure TVdbBackendV3.LogPutOldPtr(AKey: QWord; AOld: PByte;
  AOldLen: Integer; ANew: PByte; ANewLen: Integer);
begin
  if FLogSuspended then Exit;
  if (FLog = nil) or (not FLog.Enabled) then Exit;
  if not FLogInGroup then
  begin
    FLog.BeginGroup;
    FLogInGroup := True;
  end;
  if (AOldLen = 0) and (ANewLen > 0) then
    FLog.AddPutPtr(LogTag(ANew, ANewLen), AKey, ANew, ANewLen)
  else
  begin
    if ANewLen > 0 then
    begin
      if Length(FLogNewBuf) <> ANewLen then
        SetLength(FLogNewBuf, ANewLen);
      Move(ANew^, FLogNewBuf[0], ANewLen);
      FLog.AddPutOldPtr(LogTag(ANew, ANewLen), AKey, AOld, AOldLen,
        @FLogNewBuf[0], ANewLen);
    end
    else
      FLog.AddPutOldPtr(LogTag(ANew, ANewLen), AKey, AOld, AOldLen, nil, 0);
  end;
end;

procedure TVdbBackendV3.LogDelPtr(AKey: QWord; AOld: PByte; AOldLen: Integer);
begin
  if FLogSuspended then Exit;
  if (FLog = nil) or (not FLog.Enabled) then Exit;
  if not FLogInGroup then
  begin
    FLog.BeginGroup;
    FLogInGroup := True;
  end;
  if AOldLen > 0 then
    FLog.AddDelPtr(LogTag(AOld, AOldLen), AKey, AOld, AOldLen)
  else
    FLog.AddDelPtr(LogTag(nil, 0), AKey, nil, 0);
end;

procedure TVdbBackendV3.LogFinish;
var
  seq, ts: Int64;
begin
  if FLogSuspended then Exit;
  if (FLog = nil) or (not FLog.Enabled) or (not FLogInGroup) then Exit;
  { SK19-08: yalniz TEST. Gercek disk/fsync hatasini taklit eder: yarim grup
    iptal edilir ve FLogProblem dolar; commit'in kendisi etkilenmez. }
  if FDebugFaultAtLogFinish then
  begin
    FLog.AbortGroup;
    FLogProblem := 'test enjeksiyonu: gunluk yazilamadi';
    FLogInGroup := False;
    Exit;
  end;
  if not FLog.EndGroup(FEng.Store.LSN, seq, ts) then
  begin
    { Gunluk yazilamadi: VERI kaybi YOK; commit WAL'e yazildi ancak fsync
      HENUZ yapilmadi -- durabilite CommitBatch sonundaki AwaitDurable ile
      saglanir. Yalniz PITR/replikasyon bu noktadan sonra guvenilmez.
      Acikca isaretle. }
    FLogProblem := FLog.LastError;
    if FLogProblem = '' then FLogProblem := 'gunluk yazilamadi';
  end
  else
  begin
    { SK19-02 (yalniz test): sirali kanit degerleri - grup yazildigi anda
      motor LSN'i ile durabil LSN karsilastirilabilsin. }
    VdbDebugLogAtFinishLsn := FEng.Store.LSN;
    VdbDebugLogAtFinishDurable := FEng.DurableLsn;
    { SK19-02 (yalniz test): grup WAL durabil iken YAZILDI ve (durabil
      modda) fsync edildi; istemciye ACK verilmedi. }
    FEng.DebugFireCrashPoint(VDB_CRASH_STAGE_COMMIT_AFTER_LOG);
  end;
  FLogInGroup := False;
end;

procedure TVdbBackendV3.LogAbort;
begin
  if FLogInGroup and (FLog <> nil) then
    FLog.AbortGroup;
  FLogInGroup := False;
end;


{ ==================================================== v3.9: motor kilidi }

{ Bu is parcaciginin O AN tuttugu kilitler (ic ice girisler icin yigin).
  Yalnizca SAHIP is parcacigi okur/yazar: paylasilan alanlar kritik bolum
  DISINDA hic okunmaz. Boylece "kritik bolum yeniden girisli" varsayimi da,
  zayif bellek sirali platformlarda eski sahip degerini gorup yanlislikla
  yeniden giris sayma riski de ortadan kalkar. }
threadvar
  VdbGateHeld: array[0..7] of TVdbGate;
  VdbGateHeldN: Integer;
  { SKILL9 (Fix 9bc): bu is parcaciginin HER kapi icin kendi derinligi.
    OLCULEN KUSUR (f9bb): derinlik paylasilan FDepth alaninda tutuluyordu
    ama yigin threadvar'di. Iki ic ice giris + iki cikista yigindan TEK
    kayit dusuruluyor, digeri BAYAT kaliyordu. Sonraki giris bayat kaydi
    gorup FCs.Enter ve OnFirstEnter'i ATLIYOR; baska bir parcacigin Leave'i
    FDepth sifira inmedigi icin OnLastLeave'i atliyordu. Sonuc: AcquireRead
    ile ReleaseRead eslesmiyor, FReadDepth=1 ve VERI DOSYASINDA PAYLASIMLI
    KILIT oturum BOSTA iken asili kaliyor (olculen: rd=1 sh=1 os=S,
    yazicilar 30 s x 5 = 211 s aclik, 0 satir). Derinlik artik her
    parcacigin kendi kaydinda; FDepth yalnizca rapor icin eslenir. }
  VdbGateDepth: array[0..7] of Integer;
  { SKILL11A: bu is parcaciginin tuttugu TEMIZLIK girisleri. Normal kapi
    yiginindan AYRIDIR: temizlik girisinde OnFirstEnter/OnLastLeave
    cagrilmaz ve dosya kilidi alinmaz. Ayri tutulmasinin nedeni, ayni
    parcacigin normal kapi girisiyle temizlik girisinin birbirine
    karismamasidir (Leave/LeaveCleanup eslesmesi bozulmasin). }
  VdbCleanupHeld: array[0..7] of TVdbGate;
  VdbCleanupDepth: array[0..7] of Integer;
  VdbCleanupHeldN: Integer;

constructor TVdbGate.Create;
begin
  inherited Create;
  FCs := TCriticalSection.Create;
  FDepth := 0;
  FMaxDepth := 0;
end;

destructor TVdbGate.Destroy;
begin
  FCs.Free;
  inherited Destroy;
end;

function TVdbGate.Depth: Integer;
begin
  Result := FDepth;
end;

function TVdbGate.MaxDepth: Integer;
begin
  Result := FMaxDepth;
end;

function TVdbGate.HeldByCurrentThread: Boolean;
var
  i: Integer;
begin
  { Yalniz bu is parcaciginin yiginina bakilir; FDepth paylasilan bir
    alandir ve baska bir sahibin derinligini yansitabilir. }
  for i := 0 to VdbGateHeldN - 1 do
    if VdbGateHeld[i] = Self then
      Exit(True);
  Result := False;
end;

procedure TVdbGate.Enter;
var
  i: Integer;
begin
  { Yeniden giris: AYNI is parcacigi bu kilidi zaten tutuyor. Yalnizca
    KENDI threadvar yiginimiza bakariz; kritik bolume girilmez. }
  for i := 0 to VdbGateHeldN - 1 do
    if VdbGateHeld[i] = Self then
    begin
      { SKILL9 (Fix 9bc): derinlik PARCACIGA ozel tutulur; paylasilan
        FDepth yalnizca eslenir (bkz. threadvar yorumu). }
      Inc(VdbGateDepth[i]);
      Inc(FDepth);
      if FDepth > FMaxDepth then FMaxDepth := FDepth;
      Exit;
    end;
  FCs.Enter;
  FDepth := 1;
  if FDepth > FMaxDepth then FMaxDepth := FDepth;
  if VdbGateHeldN > High(VdbGateHeld) then
  begin
    { Beklenmeyen derinlik: kilitlenmektense acik hata. }
    FDepth := 0;
    FCs.Leave;
    raise EVdbBackendV3.Create(
      'kilit hatasi: ic ice kilit yigini doldu (>' +
      IntToStr(High(VdbGateHeld) + 1) + ')');
  end;
  VdbGateHeld[VdbGateHeldN] := Self;
  VdbGateDepth[VdbGateHeldN] := 1;
  Inc(VdbGateHeldN);
  if Assigned(OnFirstEnter) then
  try
    OnFirstEnter;
  except
    Dec(VdbGateHeldN);
    VdbGateHeld[VdbGateHeldN] := nil;
    VdbGateDepth[VdbGateHeldN] := 0;
    FDepth := 0;
    FCs.Leave;
    raise;
  end;
end;

function TVdbGate.TryEnter: Boolean;
var
  i: Integer;
begin
  { SKILL31 §9: arka plan checkpoint kilidi BEKLEMEDEN alir. Alinamazsa
    cagiran isi erteler; boylece rezervasyon tutarken FEngCs bekleyen bir
    thread, FEngCs tutup rezervasyon bekleyen thread ile kilitlenmez. }
  for i := 0 to VdbGateHeldN - 1 do
    if VdbGateHeld[i] = Self then
    begin
      Inc(VdbGateDepth[i]);
      Inc(FDepth);
      if FDepth > FMaxDepth then FMaxDepth := FDepth;
      Exit(True);
    end;
  if not FCs.TryEnter then Exit(False);
  FDepth := 1;
  if FDepth > FMaxDepth then FMaxDepth := FDepth;
  if VdbGateHeldN > High(VdbGateHeld) then
  begin
    FDepth := 0;
    FCs.Leave;
    Exit(False);
  end;
  VdbGateHeld[VdbGateHeldN] := Self;
  VdbGateDepth[VdbGateHeldN] := 1;
  Inc(VdbGateHeldN);
  if Assigned(OnFirstEnter) then
  try
    OnFirstEnter;
  except
    Dec(VdbGateHeldN);
    VdbGateHeld[VdbGateHeldN] := nil;
    VdbGateDepth[VdbGateHeldN] := 0;
    FDepth := 0;
    FCs.Leave;
    raise;
  end;
  Result := True;
end;

procedure TVdbGate.Leave;
var
  i, j: Integer;
begin
  { SKILL9 (Fix 9bc): cikis, BU parcacigin kendi kaydina gore yapilir.
    Eski kod paylasilan FDepth'e bakiyordu; iki ic ice giris + iki cikista
    yiginda bayat kayit kaliyor, sonraki giris kapiyi/OnFirstEnter'i atliyor
    ve paylasimli kilit bosta asili kaliyordu (olculen: rd=1 os=S, 211 s
    aclik). Artik derinlik parcaciga ozel; FDepth yalnizca eslenir. }
  i := -1;
  for j := 0 to VdbGateHeldN - 1 do
    if VdbGateHeld[j] = Self then
    begin
      i := j;
      Break;
    end;
  if i < 0 then
    raise EVdbBackendV3.Create('kilit hatasi: sahip olunmayan kilitten cikis');
  Dec(VdbGateDepth[i]);
  if FDepth > 0 then Dec(FDepth);
  if VdbGateDepth[i] > 0 then Exit;
  { Bu parcacigin son cikisi: kaydi yigindan dusur (yuva kayabilir). }
  for j := i to VdbGateHeldN - 2 do
  begin
    VdbGateHeld[j] := VdbGateHeld[j + 1];
    VdbGateDepth[j] := VdbGateDepth[j + 1];
  end;
  Dec(VdbGateHeldN);
  VdbGateHeld[VdbGateHeldN] := nil;
  VdbGateDepth[VdbGateHeldN] := 0;
  FDepth := 0;
  try
    if Assigned(OnLastLeave) then OnLastLeave;
  finally
    FCs.Leave;
  end;
end;

function TVdbGate.EnterCleanup: Boolean;
var
  i: Integer;
begin
  { Once: bu parcacik kapinin NORMAL sahibi mi? O zaman FCs zaten
    tutuluyor ve dosya kilidi de alinmis; temizlik icin ek giris gerekmez. }
  if HeldByCurrentThread then
    Exit(False);
  for i := 0 to VdbCleanupHeldN - 1 do
    if VdbCleanupHeld[i] = Self then
    begin
      Inc(VdbCleanupDepth[i]);
      Exit(True);
    end;
  FCs.Enter;
  if VdbCleanupHeldN > High(VdbCleanupHeld) then
  begin
    FCs.Leave;
    raise EVdbBackendV3.Create(
      'kilit hatasi: temizlik kilidi yigini doldu (>' +
      IntToStr(High(VdbCleanupHeld) + 1) + ')');
  end;
  VdbCleanupHeld[VdbCleanupHeldN] := Self;
  VdbCleanupDepth[VdbCleanupHeldN] := 1;
  Inc(VdbCleanupHeldN);
  Result := True;
end;

procedure TVdbGate.LeaveCleanup(AEntered: Boolean);
var
  i, j: Integer;
begin
  if not AEntered then Exit;
  i := -1;
  for j := 0 to VdbCleanupHeldN - 1 do
    if VdbCleanupHeld[j] = Self then
    begin
      i := j;
      Break;
    end;
  if i < 0 then
    raise EVdbBackendV3.Create(
      'kilit hatasi: sahip olunmayan temizlik kilidinden cikis');
  Dec(VdbCleanupDepth[i]);
  if VdbCleanupDepth[i] > 0 then Exit;
  for j := i to VdbCleanupHeldN - 2 do
  begin
    VdbCleanupHeld[j] := VdbCleanupHeld[j + 1];
    VdbCleanupDepth[j] := VdbCleanupDepth[j + 1];
  end;
  Dec(VdbCleanupHeldN);
  VdbCleanupHeld[VdbCleanupHeldN] := nil;
  VdbCleanupDepth[VdbCleanupHeldN] := 0;
  FCs.Leave;
end;

function TVdbBackendV3.DebugLockDepth: Integer;
begin
  Result := FEngCs.Depth;
end;

function TVdbBackendV3.EngineGateHeld: Boolean;
begin
  { R3: yalniz BU is parcaciginin tuttugu kilit sayilir; baska bir
    parcacigin FEngCs sahipligi tembel insayi engellememelidir. }
  Result := FEngCs.HeldByCurrentThread;
end;

procedure TVdbBackendV3.EnterReadGate;
begin
  FEngCs.Enter;
end;

procedure TVdbBackendV3.LeaveReadGate;
begin
  FEngCs.Leave;
end;

procedure TVdbBackendV3.StoreReadEnter;
begin
  { SKILL9 (Fix 9ba, TESHIS): FEngCs kapisi ilk kez alinirken veri dosyasinda
    PAYLASIMLI kilit alinir (bkz. FEngCs.OnFirstEnter). Aclik olcumunde ana
    is parcacigi 201 sn boyunca `rd=1 os=S` tutuyordu; bu iz kapiyi ALIP
    birakmadigini (kapi sizintisi) mu yoksa kapi icinde bir yerde bekledigini
    ayirir. Uretimde maliyet tek string atamasi. }
  VDbSyncProbe('gate:enter');
  if FEng <> nil then
  begin
    { SKILL9 (Fix 9be, TESHIS): kapi giris/cikisini depo kilit defterine de
      yaz; boylece AcquireRead/ReleaseRead eslesmesi kapiyla AYNI satirlarda
      gorunur (once yalniz per-thread senk= kaydinda ayriydi). }
    FEng.Store.NoteL('gate:in');
    FEng.Store.AcquireRead;
  end;
end;

procedure TVdbBackendV3.StoreReadLeave;
begin
  VDbSyncProbe('gate:leave');
  if FEng <> nil then
  begin
    FEng.Store.NoteL('gate:out');
    FEng.Store.ReleaseRead;
  end;
end;

function TVdbBackendV3.DebugLockMaxDepth: Integer;
begin
  Result := FEngCs.MaxDepth;
end;

procedure TVdbBackendV3.DiagLockInfo(out AInfo: TVdbDiagLockInfo);
begin
  { R-06: yalniz okur; kilit ALMAZ, sayac degistirmez. }
  AInfo.LockDepth := DebugLockDepth;
  AInfo.LockMaxDepth := DebugLockMaxDepth;
  AInfo.MaintenanceLockMs := FMaintenanceLockMs;
end;

procedure TVdbBackendV3.DebugSetApplyFaultAfter(N: Integer);
begin
  FDebugApplyFaultAfter := N;
end;

procedure TVdbBackendV3.DebugSetFaultAfterApply(AValue: Boolean);
begin
  FDebugFaultAfterApply := AValue;
end;

procedure TVdbBackendV3.DebugSetFaultAtWalFsync(AValue: Boolean);
begin
  FDebugFaultAtWalFsync := AValue;
end;

constructor TVdbBackendV3.Create(const ADbPath: string; ACreate: Boolean;
  APoolPages: Integer; ABusyMs: Integer);
begin
  inherited Create;
  FKey := nil;
  FPassword := '';
  FHasPassword := False;
  InitBackend(ADbPath, ACreate, APoolPages, False, ABusyMs);
end;

constructor TVdbBackendV3.CreateWithKey(const ADbPath: string;
  const AKey: TBytes; ACreate: Boolean; APoolPages: Integer;
  ABusyMs: Integer);
begin
  inherited Create;
  FKey := Copy(AKey, 0, Length(AKey));
  FPassword := '';
  FHasPassword := False;
  InitBackend(ADbPath, ACreate, APoolPages, False, ABusyMs);
end;

constructor TVdbBackendV3.CreateWithPassword(const ADbPath, APassword: string;
  ACreate: Boolean; APoolPages: Integer; ABusyMs: Integer);
begin
  inherited Create;
  FKey := nil;
  FPassword := APassword;
  FHasPassword := True;
  InitBackend(ADbPath, ACreate, APoolPages, False, ABusyMs);
end;

constructor TVdbBackendV3.CreateReadOnly(const ADbPath: string;
  APoolPages: Integer; ABusyMs: Integer);
begin
  inherited Create;
  FKey := nil;
  FPassword := '';
  FHasPassword := False;
  InitBackend(ADbPath, False, APoolPages, True, ABusyMs);
end;

function TVdbBackendV3.GetIsReadOnly: Boolean;
begin
  Result := FReadOnly;
end;

function TVdbBackendV3.GetBusyTimeoutMs: Integer;
begin
  Result := FBusyMs;
end;

procedure TVdbBackendV3.EnsureEngineUsable;
begin
  if FEng <> nil then
    FEng.EnsureUsable;
end;

procedure TVdbBackendV3.LoadReplPolicy;
var
  role: TVdbReplRole;
  ep: QWord;
  err: string;
  st: TVdbReplPolicyState;
begin
  FReplRole := vrrNone;
  FReplEpoch := 0;
  FReplPolicyErr := '';
  FReplPolicyBroken := False;
  st := VdbReplReadPolicy(FPath, role, ep, err);
  case st of
    vrpMissing:
      { Politika hic kurulmamis: eski davranis aynen (rol yok). }
      ;
    vrpValid:
      begin
        FReplRole := role;
        FReplEpoch := ep;
      end;
    vrpCorrupt:
      begin
        { SK19-07: BOZUK politika = rol BILINMIYOR. Sessizce vrrNone'a
          dusurmek standby korumasini tamamen kaldirirdi (fail-open).
          Bu yuzden yazma fail-closed reddedilir; teshis metni saklanir.
          Okuma ve ABORT etkilenmez. Acik bir START/STOP/PROMOTE rolu
          yeniden yazdiginda durum temizlenir (ReplSetRole). }
        FReplPolicyBroken := True;
        FReplPolicyErr := err;
        if FReplPolicyErr = '' then FReplPolicyErr := 'bilinmeyen hata';
      end;
  end;
end;

procedure TVdbBackendV3.RequireWritable(AAllowUnusable: Boolean = False);
begin  { Sprint C (4.2): POISONED motor (kurtarma basarisiz) yazma kabul etmez. }
  EnsureEngineUsable;
  { SKILL11A: temizligi tamamlanamamis oturum yazmaya devam edemez; aksi
    halde FSets'te kalan kume sonraki commit ile kalicilasirdi. ABORT bu
    kuraldan muaftir: amaci tam da o kumeyi atmaktir, ikinci bir temizlik
    sansi hak eder. }
  if FUnusable and (not AAllowUnusable) then
    raise EVdbBackendV3.Create(
      'oturum kullanilamaz: ' + FUnusableReason);
  if FReadOnly then
    raise EVdbBackendV3.Create(
      'salt-okunur veritabani: yazma yapilamaz (READONLY acilis)');
  { SK19-07: rol politikasi BOZUKSA rol BILINMIYOR demektir; eskiden rol
    sessizce vrrNone kaliyor ve standby yasagi UYGULANMIYORDU (fail-open).
    Simdi yazma fail-closed reddedilir. ABORT/temizlik (AAllowUnusable)
    muaftir: o yol veriye yazmaz, yarim kumeyi atar. }
  if FReplPolicyBroken and (not AAllowUnusable) then
    raise EVdbBackendV3.Create(
      'replikasyon rol politikasi bozuk: ' + FReplPolicyErr +
      ' (yazma reddedildi; <db>.repl\mode yeniden yazilmali)');
  { SKILL13: standby rolu BILGI degil, ZORUNLU yazma politikasidir. Yalnizca
    replikasyon uygulayicisi yazabilir; kullanici DML/DDL reddedilir.
    STOP REPLICATION rolu temizler.
    SK19-01: izin is parcacigi kapsamlidir; BASKA bir oturum/thread, apply
    sirasinda bu kontrolu gecerek standby korumasini ASAMAZ. }
  if (FReplRole = vrrStandby) and
     (not FReplApplyGate.HeldByCurrentThread) then
    raise EVdbBackendV3.Create(
      'replikasyon standby: yazma yapilamaz');
end;

destructor TVdbBackendV3.Destroy;
var
  pair: TPair<Cardinal, TWriteSet>;
  i: Integer;
begin
  { P-178: arka plan checkpoint parcacigi ONCE durdurulur; FEngCs ve motor
    ondan sonra serbest birakilir. Parcacik checkpoint'in ORTASINDA ise
    WaitFor bitmesini bekler (guvenli). }
  StopCheckpointThread;
  { v3.4: kapanista yarim islemler YAZILMAZ; acik yazma kumeleri atilir. }
  { R2-B-2: batch onbellegi kapanista da temizlenir; FSets asagida
    serbest birakildigi icin isaretci sarkmasin. }
  FBatchSet := nil;
  FBatchSetSid := 0;
  if FSets <> nil then
    for pair in FSets do
      pair.Value.Free;
  FreeAndNil(FSets);
  FreeAndNil(FPendingSerializable);
  if FSetPool <> nil then
  begin
    for i := 0 to FSetPool.Count - 1 do
      FSetPool[i].Free;
    FreeAndNil(FSetPool);
  end;
  FreeAndNil(FAlien);
  FreeAndNil(FUndo);
  FreeAndNil(FSnapMap);
  FreeAndNil(FPendSnap);
  FEngCs.Free;
  FHintCs.Free;
  FReplApplyGate.Free;  { SK19-01: kapanista acik izin kalmaz }
  FReplayCs.Free;  { P-184 }
  LogAbort;               // yarim grup yazilmaz
  FreeAndNil(FLog);       // gunluk fsync + kapat
  FreeAndNil(FEng);       // Close: commit + checkpoint + idx
  FreeAndNil(FTagCounts);
  inherited Destroy;
end;

{ ------------------------------------------- P-70: duz anahtar->indeks haritasi }

{ Anahtarlar FNV ciktisidir ama dagilimi garanti degil; splitmix64
  sonlandiricisiyla karistirip dusuk bitlere iniyoruz. }
function KvHash32(k: QWord): LongWord;
var
  x: LongWord;
begin
  { i386'da 64-bit carpim runtime yardimcisi cagiriyordu; 32-bit
    karistirici ayni dagilimi cok daha ucuza verir. }
  x := LongWord(k) xor LongWord(k shr 32);
  x := x xor (x shr 16);
  x := x * LongWord($7FEB352D);
  x := x xor (x shr 15);
  x := x * LongWord($846CA68B);
  Result := x xor (x shr 16);
end;

constructor TVdbKvIdxEnum.Create(AMap: TVdbKvIdxMap);
begin
  inherited Create;
  FMap := AMap;
  FPos := -1;
end;

function TVdbKvIdxEnum.MoveNext: Boolean;
begin
  Result := False;
  if FMap = nil then Exit;
  Result := FMap.EnumNext(FPos, FCurrent.Key, FCurrent.Value);
end;

function TVdbKvIdxMap.EnumNext(var Pos: Integer; out Key: QWord;
  out Val: Integer): Boolean;
begin
  Result := False;
  Inc(Pos);
  while Pos < FCap do
    if FSlots[Pos].Used <> 0 then
    begin
      Key := FSlots[Pos].Key;
      Val := FSlots[Pos].Value;
      Exit(True);
    end
    else
      Inc(Pos);
end;

procedure TVdbKvIdxMap.BloomSetH(H1: LongWord);
var
  b: LongWord;
begin
  if FBloom = nil then
  begin
    SetLength(FBloom, 131072);
    FillChar(FBloom[0], 131072 * SizeOf(LongWord), 0);
  end;
  b := H1 and $3FFFFF;
  FBloom[b shr 5] := FBloom[b shr 5] or (LongWord(1) shl (b and 31));
end;

procedure TVdbKvIdxMap.PutFree(Key: QWord; Val: Integer);
var
  h: LongWord;
begin
  h := KvHash32(Key) and LongWord(FCap - 1);
  while FSlots[h].Used <> 0 do
    h := (h + 1) and LongWord(FCap - 1);
  FSlots[h].Key := Key;
  FSlots[h].Value := Val;
  FSlots[h].Used := 1;
end;

procedure TVdbKvIdxMap.Grow;
var
  ncap: Integer;
begin
  ncap := FCap * 2;
  if ncap = 0 then ncap := 256;
  GrowTo(ncap);
end;

procedure TVdbKvIdxMap.GrowTo(NCap: Integer);
var
  i: Integer;
  oldSlots: array of TVdbKvIdxSlot;
begin
  if NCap <= FCap then Exit;
  oldSlots := FSlots;
  FSlots := nil;
  FCap := NCap;
  SetLength(FSlots, NCap);
  FCount := 0;
  for i := 0 to High(oldSlots) do
    if oldSlots[i].Used <> 0 then
    begin
      PutFree(oldSlots[i].Key, oldSlots[i].Value);
      Inc(FCount);
    end;
end;

procedure TVdbKvIdxMap.EnsureCapacity(MinCount: Integer);
var
  ncap: Integer;
begin
  ncap := 256;
  while MinCount * 4 >= ncap * 3 do
  begin
    ncap := ncap * 2;
    if ncap <= 0 then Exit;
  end;
  if FCount = 0 then
  begin
    { Bos harita: kapasiteyi istenen toplu boyuta gore yeniden ayarla.
      Onceki buyuk islemden kalan genis tablo (or. 65536 yuva) 10K toplu
      islemde bosuna cache satiri tutuyordu; kucuk tablo ayni girdi
      sayisinda daha az bellek erisimi demek. }
    if ncap <> FCap then
    begin
      FSlots := nil;
      FCap := ncap;
      SetLength(FSlots, ncap);
    end;
    Exit;
  end;
  if ncap > FCap then GrowTo(ncap);
end;

function TVdbKvIdxMap.TryGetValue(Key: QWord; out Value: Integer): Boolean;
var
  h1: LongWord;
begin
  Result := TryGetValueH(Key, h1, Value);
end;

function TVdbKvIdxMap.TryGetValueH(Key: QWord; out H1: LongWord;
  out Value: Integer): Boolean;
var
  h, b: LongWord;
begin
  Result := False;
  H1 := KvHash32(Key);
  if (FCap = 0) or (FCount = 0) then Exit;
  if FBloom <> nil then
  begin
    b := H1 and $3FFFFF;
    if (FBloom[b shr 5] and (LongWord(1) shl (b and 31))) = 0 then Exit;
  end;
  h := H1 and LongWord(FCap - 1);
  while FSlots[h].Used <> 0 do
  begin
    if FSlots[h].Key = Key then
    begin
      Value := FSlots[h].Value;
      Exit(True);
    end;
    h := (h + 1) and LongWord(FCap - 1);
  end;
end;

function TVdbKvIdxMap.ContainsKey(Key: QWord): Boolean;
var
  dummy: Integer;
begin
  Result := TryGetValue(Key, dummy);
end;

procedure TVdbKvIdxMap.Add(Key: QWord; Value: Integer);
var
  h, h1: LongWord;
begin
  if (FCap = 0) or (FCount * 4 >= FCap * 3) then
    Grow;
  h1 := KvHash32(Key);
  BloomSetH(h1);
  h := h1 and LongWord(FCap - 1);
  while FSlots[h].Used <> 0 do
  begin
    if FSlots[h].Key = Key then
    begin
      FSlots[h].Value := Value;   { cagiran miss'ten sonra ekler; savunmaci uste yazma }
      Exit;
    end;
    h := (h + 1) and LongWord(FCap - 1);
  end;
  FSlots[h].Key := Key;
  FSlots[h].Value := Value;
  FSlots[h].Used := 1;
  Inc(FCount);
end;

procedure TVdbKvIdxMap.AddOrSetValue(Key: QWord; Value: Integer);
begin
  Add(Key, Value);
end;

procedure TVdbKvIdxMap.AddIndices(const Keys: array of QWord);
var
  i, n, cap: Integer;
  k: QWord;
  h, h1: LongWord;
begin
  n := Length(Keys);
  if n = 0 then Exit;
  EnsureCapacity(n);
  cap := FCap;
  for i := 0 to n - 1 do
  begin
    k := Keys[i];
    h1 := KvHash32(k);
    BloomSetH(h1);
    h := h1 and LongWord(cap - 1);
    while FSlots[h].Used <> 0 do
    begin
      if FSlots[h].Key = k then
      begin
        FSlots[h].Value := i;
        Break;
      end;
      h := (h + 1) and LongWord(cap - 1);
    end;
    if FSlots[h].Used = 0 then
    begin
      FSlots[h].Key := k;
      FSlots[h].Value := i;
      FSlots[h].Used := 1;
      Inc(FCount);
    end;
  end;
end;

procedure TVdbKvIdxMap.AddIndicesRange(const Keys: array of QWord;
  Count: Integer);
var
  i, n, cap: Integer;
  k: QWord;
  h, h1: LongWord;
begin
  n := Count;
  if n > Length(Keys) then n := Length(Keys);
  if n <= 0 then Exit;
  EnsureCapacity(n);
  cap := FCap;
  for i := 0 to n - 1 do
  begin
    k := Keys[i];
    h1 := KvHash32(k);
    BloomSetH(h1);
    h := h1 and LongWord(cap - 1);
    while FSlots[h].Used <> 0 do
    begin
      if FSlots[h].Key = k then
      begin
        FSlots[h].Value := i;
        Break;
      end;
      h := (h + 1) and LongWord(cap - 1);
    end;
    if FSlots[h].Used = 0 then
    begin
      FSlots[h].Key := k;
      FSlots[h].Value := i;
      FSlots[h].Used := 1;
      Inc(FCount);
    end;
  end;
end;

procedure TVdbKvIdxMap.AddIndicesFrom(const Keys: array of QWord;
  Base: Integer);
var
  i, n, cap: Integer;
  k: QWord;
  h, h1: LongWord;
begin
  n := Length(Keys);
  if n = 0 then Exit;
  EnsureCapacity(FCount + n);
  cap := FCap;
  for i := 0 to n - 1 do
  begin
    k := Keys[i];
    h1 := KvHash32(k);
    BloomSetH(h1);
    h := h1 and LongWord(cap - 1);
    while FSlots[h].Used <> 0 do
    begin
      if FSlots[h].Key = k then
      begin
        FSlots[h].Value := Base + i;
        Break;
      end;
      h := (h + 1) and LongWord(cap - 1);
    end;
    if FSlots[h].Used = 0 then
    begin
      FSlots[h].Key := k;
      FSlots[h].Value := Base + i;
      FSlots[h].Used := 1;
      Inc(FCount);
    end;
  end;
end;

procedure TVdbKvIdxMap.AddIndicesFromHashed(const Keys: array of QWord;
  Base: Integer; const Hashes: array of LongWord);
var
  i, n, cap: Integer;
  k: QWord;
  h, h1: LongWord;
begin
  n := Length(Keys);
  if n = 0 then Exit;
  if Length(Hashes) <> n then
  begin
    AddIndicesFrom(Keys, Base);
    Exit;
  end;
  EnsureCapacity(FCount + n);
  cap := FCap;
  for i := 0 to n - 1 do
  begin
    k := Keys[i];
    h1 := Hashes[i];
    BloomSetH(h1);
    h := h1 and LongWord(cap - 1);
    while FSlots[h].Used <> 0 do
    begin
      if FSlots[h].Key = k then
      begin
        FSlots[h].Value := Base + i;
        Break;
      end;
      h := (h + 1) and LongWord(cap - 1);
    end;
    if FSlots[h].Used = 0 then
    begin
      FSlots[h].Key := k;
      FSlots[h].Value := Base + i;
      FSlots[h].Used := 1;
      Inc(FCount);
    end;
  end;
end;

procedure TVdbKvIdxMap.Remove(Key: QWord);
var
  h, j: LongWord;
  k: QWord;
  v: Integer;
begin
  if FCap = 0 then Exit;
  h := KvHash32(Key) and LongWord(FCap - 1);
  while FSlots[h].Used <> 0 do
  begin
    if FSlots[h].Key = Key then
    begin
      FSlots[h].Used := 0;
      Dec(FCount);
      { Dogrusal sondalamada kume butunlugu: bosalan slottan sonraki
        dolu girisler geriden tasinir (VDbPageStore.HashDel ile ayni). }
      j := (h + 1) and LongWord(FCap - 1);
      while FSlots[j].Used <> 0 do
      begin
        k := FSlots[j].Key;
        v := FSlots[j].Value;
        FSlots[j].Used := 0;
        Dec(FCount);
        PutFree(k, v);
        Inc(FCount);
        j := (j + 1) and LongWord(FCap - 1);
      end;
      Exit;
    end;
    h := (h + 1) and LongWord(FCap - 1);
  end;
end;

procedure TVdbKvIdxMap.Clear;
begin
  if FCount = 0 then Exit;
  FillChar(FSlots[0], FCap * SizeOf(TVdbKvIdxSlot), 0);
  if FBloom <> nil then
    FillChar(FBloom[0], 131072 * SizeOf(LongWord), 0);
  FCount := 0;
end;

function TVdbKvIdxMap.Count: Integer;
begin
  Result := FCount;
end;

function TVdbKvIdxMap.Capacity: Integer;
begin
  Result := FCap;
end;

function TVdbKvIdxMap.GetEnumerator: TVdbKvIdxEnum;
begin
  Result := TVdbKvIdxEnum.Create(Self);
end;

{ ------------------------------------------ R-yeni: okuma nesli haritasi }

procedure TVdbKvGenMap.PutFree(Key: QWord; Val: Int64; AStoreGen: QWord;
  AScope: Integer);
var
  h: LongWord;
begin
  h := KvHash32(Key) and LongWord(FCap - 1);
  while FSlots[h].Val <> 0 do
    h := (h + 1) and LongWord(FCap - 1);
  FSlots[h].Key := Key;
  FSlots[h].Val := Val;
  FSlots[h].StoreGen := AStoreGen;
  FSlots[h].Scope := AScope;
end;

procedure TVdbKvGenMap.Grow;
var
  ncap, i: Integer;
  oldSlots: array of TVdbKvGenSlot;
begin
  ncap := FCap * 2;
  if ncap = 0 then ncap := 256;
  oldSlots := FSlots;
  FSlots := nil;
  FCap := ncap;
  SetLength(FSlots, ncap);
  FCount := 0;
  for i := 0 to High(oldSlots) do
    if oldSlots[i].Val <> 0 then
    begin
      PutFree(oldSlots[i].Key, oldSlots[i].Val, oldSlots[i].StoreGen,
        oldSlots[i].Scope);
      Inc(FCount);
    end;
end;

function TVdbKvGenMap.TryGetValue(Key: QWord; out Value: Int64): Boolean;
var
  h: LongWord;
begin
  Result := False;
  if FCap = 0 then Exit;
  h := KvHash32(Key) and LongWord(FCap - 1);
  while FSlots[h].Val <> 0 do
  begin
    if FSlots[h].Key = Key then
    begin
      Value := FSlots[h].Val - 1;
      Exit(True);
    end;
    h := (h + 1) and LongWord(FCap - 1);
  end;
end;

procedure TVdbKvGenMap.AddOrSetValue(Key: QWord; Value: Int64);
begin
  AddOrSetValueEx(Key, Value, 0);
end;

function TVdbKvGenMap.TryGetValueEx(Key: QWord; out Value: Int64;
  out AStoreGen: QWord): Boolean;
var
  h: LongWord;
begin
  Result := False;
  AStoreGen := 0;
  if FCap = 0 then Exit;
  h := KvHash32(Key) and LongWord(FCap - 1);
  while FSlots[h].Val <> 0 do
  begin
    if FSlots[h].Key = Key then
    begin
      Value := FSlots[h].Val - 1;
      AStoreGen := FSlots[h].StoreGen;
      Exit(True);
    end;
    h := (h + 1) and LongWord(FCap - 1);
  end;
end;

function TVdbKvGenMap.TryGetValueScoped(Key: QWord; out Value: Int64;
  out AStoreGen: QWord; out AScope: Integer): Boolean;
var
  h: LongWord;
begin
  Result := False;
  AStoreGen := 0;
  AScope := -1;
  if FCap = 0 then Exit;
  h := KvHash32(Key) and LongWord(FCap - 1);
  while FSlots[h].Val <> 0 do
  begin
    if FSlots[h].Key = Key then
    begin
      Value := FSlots[h].Val - 1;
      AStoreGen := FSlots[h].StoreGen;
      AScope := FSlots[h].Scope;
      Exit(True);
    end;
    h := (h + 1) and LongWord(FCap - 1);
  end;
end;

procedure TVdbKvGenMap.AddOrSetValueEx(Key: QWord; Value: Int64;
  AStoreGen: QWord);
begin
  AddOrSetValueScoped(Key, Value, AStoreGen, -1);
end;

procedure TVdbKvGenMap.AddOrSetValueScoped(Key: QWord; Value: Int64;
  AStoreGen: QWord; AScope: Integer);
var
  h: LongWord;
begin
  if (FCap = 0) or (FCount * 4 >= FCap * 3) then
    Grow;
  Inc(Value);   // 0 rezerve: bos slot
  h := KvHash32(Key) and LongWord(FCap - 1);
  while FSlots[h].Val <> 0 do
  begin
    if FSlots[h].Key = Key then
    begin
      FSlots[h].Val := Value;
      FSlots[h].StoreGen := AStoreGen;
      FSlots[h].Scope := AScope;
      Exit;
    end;
    h := (h + 1) and LongWord(FCap - 1);
  end;
  FSlots[h].Key := Key;
  FSlots[h].Val := Value;
  FSlots[h].StoreGen := AStoreGen;
  FSlots[h].Scope := AScope;
  Inc(FCount);
end;

procedure TVdbKvGenMap.Clear;
begin
  if FCount = 0 then Exit;
  FillChar(FSlots[0], FCap * SizeOf(TVdbKvGenSlot), 0);
  FCount := 0;
end;

function TVdbKvGenMap.Count: Integer;
begin
  Result := FCount;
end;

function TVdbKvGenMap.Capacity: Integer;
begin
  Result := FCap;
end;

{ ------------------------------------------------ v3.4: oturum yazma kumesi }

constructor TVdbBackendV3.TWriteSet.Create(ASession: Cardinal);
begin
  inherited Create;
  Session := ASession;
  Map := TVdbKvIdxMap.Create;
  FlatSet := TVdbKvIdxMap.Create;
  Order := TList<QWord>.Create;
  Recs := TList<TBatchRec>.Create;
  ValBuf := nil;
  ValLen := 0;
  Before := TDictionary<QWord, TBatchRec>.Create;
  TagDelta := TDictionary<Integer, Int64>.Create;
  Savepoints := TList<TSavepointRec>.Create;
  StartGen := 0;
  ReadGen := TVdbKvGenMap.Create;
  ScanGen := -1;
  ReadOverflow := False;
  StoreScanGen := 0;
  ScanScope := -1;
  ScanGlobalStamp := 0;
  StoreOverflowStamp := 0;
  StartStoreGen := 0;
  StartStoreGenOk := False;
  Serializable := False;
  FlatNewGen := 0;
  FlatNewGenValid := False;
  LastExistsN := 0;
  LastExistsGen := 0;
  LastExistsGenValid := False;
end;

destructor TVdbBackendV3.TWriteSet.Destroy;
var
  i: Integer;
begin
  for i := 0 to Savepoints.Count - 1 do
    Savepoints[i].Journal.Free;
  Savepoints.Free;
  TagDelta.Free;
  Before.Free;
  ReadGen.Free;
  Recs.Free;
  Order.Free;
  Map.Free;
  FlatSet.Free;
  inherited Destroy;
end;

procedure TVdbBackendV3.TWriteSet.ResetFor(ASession: Cardinal);
var
  i: Integer;
begin
  for i := 0 to Savepoints.Count - 1 do
    Savepoints[i].Journal.Free;
  Savepoints.Clear;
  TagDelta.Clear;
  Before.Clear;
  Recs.Clear;
  Order.Clear;
  Map.Clear;
  FlatSet.Clear;
  FlatSetValid := False;
  FlatSetLazy := False;
  ReadGen.Clear;
  ScanGen := -1;
  ReadOverflow := False;
  StoreScanGen := 0;
  ScanScope := -1;
  ScanGlobalStamp := 0;
  StoreOverflowStamp := 0;
  ValLen := 0;   // ValBuf kapasitesi korunur, yalnizca uzunluk sifirlanir
  FlatActive := False;
  FlatPut := False;
  FlatN := 0;
  Session := ASession;
  StartGen := 0;
  NeedBefore := False;
  SnapDirty := False;
  Optimistic := False;
  Reserved := False;
  FastDml := False;
  StartStoreGen := 0;
  StartStoreGenOk := False;
  Serializable := False;
  FlatNewGen := 0;
  FlatNewGenValid := False;
  LastExistsN := 0;
  LastExistsGen := 0;
  LastExistsGenValid := False;
end;

function TVdbBackendV3.AcquireSet(ASession: Cardinal): TWriteSet;
begin
  Result := nil;
  FEngCs.Enter;
  try
    if (FSetPool <> nil) and (FSetPool.Count > 0) then
    begin
      Result := FSetPool[FSetPool.Count - 1];
      FSetPool.Delete(FSetPool.Count - 1);
      Result.ResetFor(ASession);
    end
    else
      Result := TWriteSet.Create(ASession);
  finally
    FEngCs.Leave;
  end;
end;

function TVdbBackendV3.ReleaseSetHeld(S: TWriteSet): Boolean;
begin
  { Buyuk partiler havuzda TUTULMAZ: konteyner kapasitesi kalici olarak
    sisirilmis kalmasin (200k satirlik partiden sonra bellek sismesi).
    R-yeni: buyuk OKUMA kumesi de havuzda tutulmaz; aksi halde bir
    milyonluk okuma haritasi islem sonrasi kalici olarak siserdi. }
  Result := (FSetPool <> nil) and (FSetPool.Count < 8) and
    (S.Map.Capacity <= 16384) and (S.ReadGen.Capacity <= 16384) and
    (Length(S.FlatKeys) <= 16384) and (S.FlatSet.Capacity <= 16384);
  if Result then
    FSetPool.Add(S);
end;

procedure TVdbBackendV3.ReleaseSet(S: TWriteSet);
var
  keep: Boolean;
begin
  FEngCs.Enter;
  try
    keep := ReleaseSetHeld(S);
  finally
    FEngCs.Leave;
  end;
  if not keep then S.Free;
end;

function TVdbBackendV3.DiscardSetHeld(S: TWriteSet): Boolean;
begin
  FSets.Remove(S.Session);
  if S.TagDelta <> nil then S.TagDelta.Clear;
  { SKILL9 (Fix 9bs): atilan kumenin etiket deltalari sayacta kalirsa sessiz
    sayim kaymasi olusur. Hangi girislerin bu kumeye ait oldugu guvenilir
    bicimde ayrilamadigi icin sayac GECERSIZ kilinir; sonraki COUNT gercek
    icerikten yeniden kurulur. Butun atma yollari bunu ister. }
  FTagCountsValid := False;
  FBatchSet := nil;
  FBatchSetSid := 0;
  if FSets.Count = 0 then FUndo.Clear;
  Result := ReleaseSetHeld(S);
end;

function TVdbBackendV3.OwnSet: TWriteSet;
var
  sid: Cardinal;
begin
  { P-22: onbellek — tek oturumlu toplu yazmada kilit tamamen atlanir.
    FBatchSet yalniz BeginBatch'te yazilir, Commit/Abort'ta temizlenir;
    kendi oturumumuzun disinda hicbir is parcacigi dokunmaz.
    R2-B-2: okuyucu ONCE isaretciyi, SONRA SID'i okur (yayin sirasinin
    tersi). Yazici SID'i isaretciden once yazar, temizlemede isaretciyi
    once siler; boylece yarim cift gorulmez. Ayni oturum kimliginin iki
    thread'de kullanilmasi desteklenmez (bkz. kilit_sirasi.md bolum 3). }
  Result := FBatchSet;
  if (Result <> nil) and (FBatchSetSid = VdbBackendSessionId) then Exit;
  Result := nil;
  if FSets = nil then Exit;
  { P-61: bos kume — kilide girmeden cik. TryGetValue sonucu zaten nil olur. }
  if FSets.Count = 0 then Exit;
  sid := VdbBackendSessionId;
  FEngCs.Enter;
  try
    FSets.TryGetValue(sid, Result);
  finally
    FEngCs.Leave;
  end;
end;

procedure TVdbBackendV3.MaterializeFlat(S: TWriteSet);
var
  i, oldIdx: Integer;
  rec: TBatchRec;
begin
  if (S = nil) or (not S.FlatActive) then Exit;
  if S.FlatN > 0 then
  begin
    S.Map.EnsureCapacity(S.Map.Count + S.FlatN);
    for i := 0 to S.FlatN - 1 do
    begin
      rec.Present := S.FlatPut;
      rec.Value := nil;
      if S.FlatPut then
      begin
        rec.ValOff := S.FlatValOff[i];
        rec.ValLen := S.FlatValLen[i];
      end
      else
      begin
        rec.ValOff := -1;
        rec.ValLen := 0;
      end;
      if S.Map.TryGetValue(S.FlatKeys[i], oldIdx) then
      begin
        rec.Idx := oldIdx;
        S.Recs[oldIdx] := rec;
      end
      else
      begin
        rec.Idx := S.Order.Count;
        S.Order.Add(S.FlatKeys[i]);
        S.Recs.Add(rec);
        S.Map.Add(S.FlatKeys[i], rec.Idx);
      end;
    end;
  end;
  S.FlatActive := False;
  S.FlatPut := False;
  S.FlatN := 0;
  S.FlatSet.Clear;
  S.FlatSetValid := False;
  S.FlatSetLazy := False;
  SetLength(S.FlatKeys, 0);
  SetLength(S.FlatValOff, 0);
  SetLength(S.FlatValLen, 0);
  SetLength(S.FlatHintPage, 0);
  SetLength(S.FlatHintSlot, 0);
  SetLength(S.FlatHintDir, 0);
end;

procedure TVdbBackendV3.EnsureFlatSet(S: TWriteSet);
begin
  if (S = nil) or (not S.FlatSetLazy) then Exit;
  S.FlatSet.Clear;
  if S.FlatN > 0 then
    S.FlatSet.AddIndicesRange(S.FlatKeys, S.FlatN);
  S.FlatSetLazy := False;
end;

function TVdbBackendV3.CanStartFlat(S: TWriteSet): Boolean;
var
  i: Integer;
begin
  Result := False;
  if (S = nil) or S.FlatActive then Exit;
  if (S.Map.Count <> 0) or (S.Order.Count <> 0) or (S.Recs.Count <> 0) then Exit;
  if (S.Before.Count <> 0) or S.NeedBefore or S.SnapDirty or S.Optimistic then
    Exit;
  if FDebugApplyFaultAfter > 0 then Exit;
  { Statement kapsami sifir uzunluklu bir savepoint olusturur; kume bos
    oldugu icin rollback flat plani temizleyerek ayni sonucu verir. Onceki
    kayitli savepoint varsa (OrderLen > 0) flat kullanilmaz. }
  for i := 0 to S.Savepoints.Count - 1 do
    if S.Savepoints[i].OrderLen <> 0 then Exit;
  Result := True;
end;

procedure TVdbBackendV3.AppendFlatPut(S: TWriteSet; Key: QWord; Data: PByte;
  DataLen: Integer);
var
  idx, newCap: Integer;
begin
  idx := S.FlatN;
  if (idx >= Length(S.FlatKeys)) or (idx >= Length(S.FlatValOff)) or
     (idx >= Length(S.FlatValLen)) or (idx >= Length(S.FlatHintPage)) or
     (idx >= Length(S.FlatHintSlot)) or (idx >= Length(S.FlatHintDir)) or
     (idx >= Length(S.FlatNew)) then
  begin
    newCap := Length(S.FlatKeys) * 2;
    if newCap < 16 then newCap := 16;
    if newCap < idx + 1 then newCap := idx + 1;
    SetLength(S.FlatKeys, newCap);
    SetLength(S.FlatValOff, newCap);
    SetLength(S.FlatValLen, newCap);
    SetLength(S.FlatHintPage, newCap);
    SetLength(S.FlatHintSlot, newCap);
    SetLength(S.FlatHintDir, newCap);
    SetLength(S.FlatNew, newCap);
  end;
  S.FlatKeys[idx] := Key;
  S.FlatValOff[idx] := S.ValLen;
  S.FlatValLen[idx] := DataLen;
  S.FlatHintPage[idx] := 0;
  S.FlatHintSlot[idx] := -1;
  S.FlatHintDir[idx] := 0;
  { SKILL31 §3: bu yol ExistsMany "yeni" kanitini bilmez (guncelleme
    olabilir); ayni tampondan kalan bayrak "yeni" sayilmamali. }
  S.FlatNew[idx] := False;
  if DataLen > 0 then
  begin
    if S.ValLen + DataLen > Length(S.ValBuf) then
      SetLength(S.ValBuf, (S.ValLen + DataLen) * 2 + 256);
    Move(Data^, S.ValBuf[S.ValLen], DataLen);
    Inc(S.ValLen, DataLen);
  end;
  if S.FlatSetLazy then EnsureFlatSet(S);
  S.FlatSet.AddOrSetValue(Key, idx);
  S.FlatN := idx + 1;
end;

function TVdbBackendV3.GetStoreGen(out G: QWord): Boolean;
begin
  G := 0;
  EnsureEngineUsable;
  { SKILL31 §6: CommitBatch FEngCs altinda son nesli yakalar. Burada kapıyı
    tekrar almak OnFirstEnter/OnLastLeave uzerinden paylasimli dosya kilidi
    alip birakiyordu (olculen ~5,6 us/tek satir autocommit). Onbellek yoksa
    eski guvenli yol korunur. }
  if FLastStoreGenValid then
  begin
    G := FLastStoreGen;
    Exit(True);
  end;
  FEngCs.Enter;
  try
    Result := FEng.Store.TryReadGen(G);
    if Result then
    begin
      FLastStoreGen := G;
      FLastStoreGenValid := True;
    end;
  finally
    FEngCs.Leave;
  end;
end;

function TVdbBackendV3.MarkFlatBatchKnownNew(
  const Keys: array of QWord; AExpectedGen: QWord): Boolean;
var
  s: TWriteSet;
  n, i: Integer;
  g: QWord;
begin
  Result := False;
  EnsureEngineUsable;
  RequireBatchWrite;
  n := Length(Keys);
  if n = 0 then Exit;
  FEngCs.Enter;
  try
    s := OwnSet;
    if (s = nil) or (not s.Reserved) or s.NeedBefore or s.Optimistic or
       s.SnapDirty or s.Serializable or (s.Before.Count > 0) then
      Exit;
    if s.FlatActive then
    begin
      if not (s.FlatPut and s.FlatSetValid) then Exit;
    end
    else if not CanStartFlat(s) then
      Exit;
    if not FEng.Store.TryReadGen(g) then Exit;
    FLastStoreGen := g;
    FLastStoreGenValid := True;
    { SKILL31 §3: PkOrd onbellegi yabanci commit'ten once kurulmus olabilir.
      Cagiranin gordugu depo nesli canli nesille ayni degilse atlama yok. }
    if (AExpectedGen = 0) or (g <> AExpectedGen) then Exit;
    SetLength(s.LastExistsKeys, n);
    SetLength(s.LastExistsFlags, n);
    for i := 0 to n - 1 do
    begin
      s.LastExistsKeys[i] := Keys[i];
      s.LastExistsFlags[i] := False;
    end;
    s.LastExistsN := n;
    s.LastExistsGen := g;
    s.LastExistsGenValid := True;
    SetLength(s.LastExistsHashes, 0);
    Result := True;
  finally
    FEngCs.Leave;
  end;
end;

function TVdbBackendV3.AppendFlatPutBatch(const Keys: array of QWord;
  const Data: TBytes; const Offs, Lens: array of Integer;
  out AAppended: Integer): Boolean;
var
  s: TWriteSet;
  n, i, idx, newCap, baseVal, totalLen, cum, ln, off0: Integer;
  contig, batchNew: Boolean;
begin
  Result := False;
  AAppended := 0;
  n := Length(Keys);
  if n = 0 then Exit(True);
  if (Length(Offs) <> n) or (Length(Lens) <> n) then Exit;
  RequireBatchWrite;
  s := OwnSet;
  if s = nil then Exit;
  if not (((s.FlatActive and s.FlatPut and s.FlatSetValid) or
           ((not s.FlatActive) and CanStartFlat(s))) and
          (not s.NeedBefore) and (s.Before.Count = 0)) then Exit;
  if not s.FlatActive then
  begin
    s.FlatPut := True;
    s.FlatActive := True;
    s.FlatN := 0;
    s.FlatSet.Clear;
    s.FlatSetValid := True;
    s.FlatSetLazy := False;
  end;
  idx := s.FlatN;
  totalLen := 0;
  contig := True;
  off0 := Offs[0];
  for i := 0 to n - 1 do
  begin
    ln := Lens[i];
    if (ln < 0) or (Offs[i] < 0) then Exit;
    if i > 0 then
      if Offs[i] <> Offs[i - 1] + Lens[i - 1] then contig := False;
    if ln > 0 then
    begin
      if Offs[i] + ln > Length(Data) then Exit;
      Inc(totalLen, ln);
    end;
  end;
  if (idx + n > Length(s.FlatKeys)) or
     (idx + n > Length(s.FlatValOff)) or
     (idx + n > Length(s.FlatValLen)) or
     (idx + n > Length(s.FlatHintPage)) or
     (idx + n > Length(s.FlatHintSlot)) or
     (idx + n > Length(s.FlatHintDir)) or
     (idx + n > Length(s.FlatNew)) then
  begin
    newCap := Length(s.FlatKeys) * 2;
    if newCap < 16 then newCap := 16;
    while newCap < idx + n do newCap := newCap * 2;
    SetLength(s.FlatKeys, newCap);
    SetLength(s.FlatValOff, newCap);
    SetLength(s.FlatValLen, newCap);
    SetLength(s.FlatHintPage, newCap);
    SetLength(s.FlatHintSlot, newCap);
    SetLength(s.FlatHintDir, newCap);
    SetLength(s.FlatNew, newCap);
  end;
  { SKILL31 §3: ExistsMany'nin bu ifade icin motor nesli ayni kaldiginda
    "yok" dedigi anahtarlari isaretle. ApplyBatch yalniz tumu isaretli ve
    nesil hala guvenilirse (veya yazar rezervasyonu bizdeyse) dizin aramasini
    atlar; aksi halde normal BatchDirFind yolu calisir. }
  batchNew := s.LastExistsGenValid and (s.LastExistsN = n);
  if batchNew then
    for i := 0 to n - 1 do
      if (not s.LastExistsFlags[i]) and (s.LastExistsKeys[i] = Keys[i]) then
        Continue
      else
      begin
        batchNew := False;
        Break;
      end;
  if batchNew then
  begin
    if not s.FlatNewGenValid then
    begin
      s.FlatNewGen := s.LastExistsGen;
      s.FlatNewGenValid := True;
    end;
    { SKILL31 §3: islem ilk flat partisiyle basliyor ve tum anahtarlar
      kesin yeni ise FlatSet'i simdilik bos tut (lazy). Sonraki arama/
      ekleme/silme ihtiyacinda FlatKeys'ten bir kez kurulur. }
    if (idx = 0) and (not s.FlatSetLazy) and (s.FlatSet.Count = 0) then
      s.FlatSetLazy := True;
  end;
  baseVal := s.ValLen;
  if totalLen > 0 then
  begin
    if baseVal + totalLen > Length(s.ValBuf) then
      SetLength(s.ValBuf, (baseVal + totalLen) * 2 + 256);
    if contig then
      Move(Data[off0], s.ValBuf[baseVal], totalLen)
    else
    begin
      cum := 0;
      for i := 0 to n - 1 do
      begin
        ln := Lens[i];
        if ln > 0 then
        begin
          Move(Data[Offs[i]], s.ValBuf[baseVal + cum], ln);
          Inc(cum, ln);
        end;
      end;
    end;
  end;
  Move(Pointer(@Keys[0])^, s.FlatKeys[idx], n * SizeOf(QWord));
  Move(Pointer(@Lens[0])^, s.FlatValLen[idx], n * SizeOf(Integer));
  FillChar(s.FlatHintPage[idx], n * SizeOf(LongWord), 0);
  FillChar(s.FlatHintSlot[idx], n * SizeOf(Integer), $FF);
  FillChar(s.FlatHintDir[idx], n * SizeOf(LongWord), 0);
  FillChar(s.FlatNew[idx], n, Ord(batchNew));
  if contig then
  begin
    for i := 0 to n - 1 do
      if Lens[i] > 0 then
        s.FlatValOff[idx + i] := baseVal + (Offs[i] - off0)
      else
        s.FlatValOff[idx + i] := 0;
  end
  else
  begin
    cum := 0;
    for i := 0 to n - 1 do
    begin
      ln := Lens[i];
      if ln > 0 then s.FlatValOff[idx + i] := baseVal + cum
      else s.FlatValOff[idx + i] := 0;
      Inc(cum, ln);
    end;
  end;
  Inc(s.ValLen, totalLen);
  { SKILL31 §3: ExistsMany bu ifade icin hash'leri zaten hesapladi; ayni
    anahtarlar oldugu (batchNew + LastExistsKeys eslesmesi) dogrulandi. }
  if not (batchNew and s.FlatSetLazy) then
  begin
    EnsureFlatSet(s);
    if batchNew and (Length(s.LastExistsHashes) = n) then
      s.FlatSet.AddIndicesFromHashed(Keys, idx, s.LastExistsHashes)
    else
      s.FlatSet.AddIndicesFrom(Keys, idx);
  end;
  s.FlatN := idx + n;
  AAppended := n;
  Result := True;
end;

function TVdbBackendV3.GetBatchMap: TVdbKvIdxMap;
var
  s: TWriteSet;
begin
  s := OwnSet;
  if s = nil then Result := nil
  else
  begin
    if s.FlatActive then MaterializeFlat(s);
    Result := s.Map;
  end;
end;

function TVdbBackendV3.GetBatchOrder: TList<QWord>;
var
  s: TWriteSet;
begin
  s := OwnSet;
  if s = nil then Result := nil
  else
  begin
    if s.FlatActive then MaterializeFlat(s);
    Result := s.Order;
  end;
end;

function TVdbBackendV3.GetBatchTagDelta: TDictionary<Integer, Int64>;
var
  s: TWriteSet;
begin
  s := OwnSet;
  if s = nil then Result := nil else Result := s.TagDelta;
end;

function TVdbBackendV3.GetSavepoints: TList<TSavepointRec>;
var
  s: TWriteSet;
begin
  s := OwnSet;
  if s = nil then Result := nil else Result := s.Savepoints;
end;

function TVdbBackendV3.GetBatchOpen: Boolean;
begin
  { P-22: onbellek kontrolu — kilit yok. Onbellek dusurse (cok oturumlu)
    OwnSet'in kilitleme yoluna duser. R2-B-2: once isaretci, sonra SID
    okunur (yayin sirasinin tersi); ayni oturum kimliginin iki thread'de
    kullanilmasi desteklenmez. }
  Result := (FBatchSet <> nil) and (FBatchSetSid = VdbBackendSessionId);
  if Result then Exit;
  Result := OwnSet <> nil;
end;

{ --------------------------------------------------------------- yardimci }

function TVdbBackendV3.PassFilter(Key: QWord; const Value: TBytes;
  TableFilter: Integer): Boolean;
var
  tag: Integer;
begin
  if TableFilter < 0 then Exit(True);
  if not Assigned(FRowTag) then Exit(True);
  if Length(Value) > 0 then tag := FRowTag(@Value[0], Length(Value))
  else tag := FRowTag(nil, 0);
  if tag < 0 then FScanUnknownTag := True;
  Result := (tag < 0) or (tag = TableFilter);
end;

function TVdbBackendV3.PassFilter(Key: QWord; Data: PByte; DataLen: Integer;
  TableFilter: Integer): Boolean;
var
  tag: Integer;
begin
  if TableFilter < 0 then Exit(True);
  if not Assigned(FRowTag) then Exit(True);
  tag := FRowTag(Data, DataLen);
  if tag < 0 then FScanUnknownTag := True;
  Result := (tag < 0) or (tag = TableFilter);
end;

function TVdbBackendV3.EffectiveCount: Integer;
var
  pair: TVdbKvIdxPair;
  spair: TPair<QWord, TSnapRec>;
  s: TWriteSet;
  sp: Boolean;
  sv: TBytes;
  n: Integer;
  idx: Integer;
begin
  FEngCs.Enter;
  try
    n := FEng.Count;
    s := OwnSet;
    if (s <> nil) and s.FlatActive then MaterializeFlat(s);
    if s <> nil then
      for pair in s.Map do
      begin
        { Kaplamadaki her kayit: eskiden var miydi?
          P-38: Map Integer (Recs indeksi) saklar; Present Recs'ten okunur. }
        idx := pair.Value;
        if s.Recs[idx].Present then
        begin
          if not FEng.Contains(pair.Key) then Inc(n);
        end
        else if FEng.Contains(pair.Key) then
          Dec(n);
      end;
    { v3.15: snapshot duzeltmesi. Kendi kaplamamizda olmayan, BASKA oturumun
      snapshot'tan sonra degistirdigi anahtarlar icin motor durumu ile
      snapshot durumunun gorunurluk farki sayilir. }
    if (s <> nil) and s.SnapDirty and (FUndo <> nil) then
      for spair in FUndo do
      begin
        if s.Map.ContainsKey(spair.Key) then Continue;
        if not SnapView(s, spair.Key, sp, sv) then Continue;
        if sp <> FEng.Contains(spair.Key) then
        begin
          if sp then Inc(n) else Dec(n);
        end;
      end;
    Result := n;
  finally
    FEngCs.Leave;
  end;
end;

function TVdbBackendV3.GetWalMaxBytes: Int64;
begin
  Result := FWalMaxBytes;
end;

procedure TVdbBackendV3.SetWalMaxBytes(AValue: Int64);
begin
  if AValue < 0 then
    AValue := 0;
  FWalMaxBytes := AValue;
  if FEng <> nil then
    FEng.WalMaxBytes := AValue;
end;

procedure TVdbBackendV3.MaybeCheckpoint;
var
  hard: Boolean;
begin
  if FEng = nil then Exit;
  { v3.44: SERT tavan icin ERKEN TAHLIYE. Motor tavani asan commit'i
    REDDETTIGI icin basarili bir commit'ten sonra `Bytes <= tavan` her zaman
    dogrudur; yani "tavan asildi" durumu pratikte hic olusmaz ve tavan
    esiginde checkpoint denemek OLu KOD olurdu. Bu yuzden tavanin YARISINA
    gelince (arka plan modunda bile) senkron checkpoint yapilir: WAL'in
    durabil kismi budanir, boylece kucuk commit'ler tavana yaklasip
    reddedilmez. Tek istisna tek basina tavanin uzerinde olan bir islemdir;
    o commit motor tarafindan `ecLimit` ile reddedilir (veri kaybi yok).
    Yumusak esik (8 MB) normalde cok daha once devreye girer. }
  hard := (FWalMaxBytes > 0) and (FEng.Wal.Bytes >= FWalMaxBytes div 2);
  if not hard then
  begin
    if FCheckpointBytes <= 0 then Exit;
    if FEng.Wal.Bytes < FCheckpointBytes then Exit;
    { P-178: arka plan modunda commit yalnizca is parcacigini uyandirir;
      checkpoint I/O'su commit'in kritik bolumunde beklemez. }
    if FCheckpointBg then
    begin
      if FBgCkThread = nil then
        FBgCkThread := TVdbCheckpointThread.Create(Self);
      InterlockedExchange(FBgCkPending, 1);
      FBgCkThread.Signal;
      Exit;
    end;
  end;
  { Acik islem varken checkpoint YAPILAMAZ: kirli sayfalar diske iner ve
    yarim islem kalicilasir. Bu durumda tavan asilmissa bir sonraki commit
    motorun kontrolunde `ecLimit` ile reddedilir (veri kaybi olmaz). }
  if FEng.InTxn then Exit;
  FEng.Checkpoint(True);
  { v3.7: "checkpoint sonrasi otomatik budama". Hata commit'i BOZMAZ;
    LastLogPruneError'da gorunur. }
  MaybeLogPrune;
end;

{ P-178: arka plan checkpoint govdesi. KILIT SIRASI commit ile AYNIDIR:
  once depo yazma kilidi (AcquireDataWrite), sonra FEngCs. Ters sira
  (FEngCs -> AcquireDataWrite) bir yazarla kilitlenme uretirdi.

  Ertelenen durumlar: acik islem (FEng.InTxn) ve acik parti. Flush, KIRLI
  cerceveleri TxnMark'a BAKMADAN yazar; yarim islemin sayfalari diske
  inerse checkpoint anlami bozulur. Bu durumda hicbir sey yapilmaz; bir
  sonraki commit sinyali yeniden dener. WAL verisi kaybolmaz. }
procedure TVdbBackendV3.RunBackgroundCheckpoint;
var
  canRun: Boolean;
begin
  if (FEng = nil) or (not FCheckpointBg) then Exit;
  if InterlockedExchange(FBgCkPending, 0) = 0 then Exit;
  if FEng.Store.ReadOnly then Exit;
  { SKILL31 §9: arka plan checkpoint ONCE FEngCs'i BEKLEMEDEN almali.
    Once rezervasyon alip FEngCs beklemek, FEngCs tutup rezervasyon bekleyen
    bir thread ile karsilikli kilitlenme yaratir (or. BackupTo/Checkpoint).
    Kilit sirasi: FEngCs (denemeli) -> rezervasyon (denemeli) -> veri kilidi
    -> checkpoint. Alinamayan adim isi erteler; kismi kilidi geri birakir. }
  try
    if not FEngCs.TryEnter then
    begin
      InterlockedExchange(FBgCkPending, 1);
      Exit;
    end;
  except
    InterlockedExchange(FBgCkPending, 1);
    Exit;
  end;
  try
    try
      if not FEng.Store.TryAcquireWriteHold then
      begin
        InterlockedExchange(FBgCkPending, 1);
        Exit;
      end;
    except
      InterlockedExchange(FBgCkPending, 1);
      Exit;
    end;
    try
      { Rezervasyon bizdeyken baska yazar commit edemez; veri kilidi kisa
        sure icin alinir. Alinamazsa ERTELE. }
      try
        FEng.Store.AcquireDataWrite;
      except
        InterlockedExchange(FBgCkPending, 1);   // sonraki yoklamada yeniden dene
        Exit;
      end;
      try
        canRun := (not FEng.InTxn) and (not BatchOpen) and
          (FCheckpointBytes > 0) and (FEng.Wal.Bytes >= FCheckpointBytes);
        if (not canRun) and (FEng.InTxn or BatchOpen) then
          InterlockedExchange(FBgCkPending, 1);   // islem bitince yeniden dene
        if canRun then
        begin
          try
            FEng.Checkpoint(True);
            Inc(FBgCkRuns);
            FBgCkErr := '';
            MaybeLogPrune;
          except
            on E: Exception do
              FBgCkErr := E.Message;   // commit yolu bundan etkilenmez
          end;
        end;
      finally
        FEng.Store.ReleaseDataWrite;
      end;
    finally
      FEng.Store.ReleaseWriteHold;
    end;
  finally
    FEngCs.Leave;
  end;
end;

procedure TVdbBackendV3.SetCheckpointBackground(AValue: Boolean);
begin
  if FCheckpointBg = AValue then Exit;
  FCheckpointBg := AValue;
  if AValue then
  begin
    if FBgCkThread = nil then
      FBgCkThread := TVdbCheckpointThread.Create(Self);
  end
  else
    StopCheckpointThread;
end;

procedure TVdbBackendV3.StopCheckpointThread;
begin
  if FBgCkThread = nil then Exit;
  FBgCkThread.Terminate;
  FBgCkThread.Signal;
  FBgCkThread.WaitFor;
  FreeAndNil(FBgCkThread);
end;

{ ------------------------------------------------- arka plan checkpoint parcacigi }

constructor TVdbCheckpointThread.Create(ABackend: TVdbBackendV3);
begin
  FBackend := ABackend;
  FWake := RTLEventCreate;
  FreeOnTerminate := False;
  inherited Create(False);
end;

destructor TVdbCheckpointThread.Destroy;
begin
  if FWake <> nil then
    RTLEventDestroy(FWake);
  inherited Destroy;
end;

procedure TVdbCheckpointThread.Signal;
begin
  RTLEventSetEvent(FWake);
end;

procedure TVdbCheckpointThread.Execute;
begin
  while not Terminated do
  begin
    RTLEventWaitFor(FWake, 500);
    RTLEventResetEvent(FWake);
    if Terminated then Break;
    { Zaman asimi yoklamasi yalnizca ERTELENEN is icin calisir. }
    if FBackend.FBgCkPending = 0 then Continue;
    try
      FBackend.RunBackgroundCheckpoint;
    except
      { Buraya normalde gelinmez (govde kendi hatalarini yutar);
        beklenmeyen hata is parcacigini OLDURMEZ. }
    end;
  end;
end;

procedure TVdbBackendV3.MaybeLogPrune;
var
  rd: TVdbLogReader;
  oldest, cut: Int64;
  pr: TVdbLogPruneResult;
  err: string;
  hadOld: Boolean;
begin
  if not FLogPruneOn then Exit;
  if FReadOnly then Exit;
  if (FLog = nil) or (not FLog.Enabled) then Exit;
  if FLogPruneDays <= 0 then Exit;         { zaman kurali yoksa onek sinirsiz }
  cut := VdbLogNowMs - Int64(FLogPruneDays) * Int64(86400000);
  hadOld := False;
  oldest := 0;
  rd := TVdbLogReader.Create(FPath, FKey);
  try
    hadOld := rd.OldestGroupTsMs(oldest);
  finally
    rd.Free;
  end;
  if (not hadOld) or (oldest >= cut) then Exit;
  { Suresi dolmus bir ONEK var: once onu KAPSAYAN yeni taban imaji alinir,
    sonra onek silinir. Taban olmadan silmek PITR'i kirardi. }
  EnsureLogBase(0, 'budama tabani');
  if VdbLogPruneAt(FPath, cut, FLogPruneBases, pr, err, FKey) then
    FLogPruneErr := ''
  else
    FLogPruneErr := err;
end;

procedure TVdbBackendV3.ApplyBatch;
const
  { B-4: geri alma kayitlari icin yigin ici tampon. Tek satirlik
    islemlerde (en sik yol) hic heap tahsisi yapilmaz; yalniz bu
    esigi asan toplu yazimlar tam boy dinamik dizi ayirir. }
  UNDO_INLINE = 16;
type
  { Bir uygulanmis yazimin geri alinmasi icin gereken en az bilgi.
    Kind: 0 = eklendi, 1 = guncellendi, 2 = silindi.
    OldTag/NewTag: -1 = etiket islemi yok; OldTag -2 = eski deger bostu.
    PACKED: toplu ekleme yolunda satir basina yazilan bayt sayisi 32 -> 17.
    Eski deger bu kaydin ICINDE TUTULMAZ; yalniz guncelleme/silme
    satirlarinda ayri diziye yazilir (toplu eklemede hic dokunulmaz). }
  TUndoRec = packed record
    Key: QWord;
    OldTag: Integer;
    NewTag: Integer;
    OldOff: Integer;
    OldLen: Integer;
    Kind: Byte;
  end;
var
  allIns: Boolean;
  i: Integer;
  key: QWord;
  rec: TBatchRec;
  s: TWriteSet;
  ok, wasInserted: Boolean;
  oldTag, newTag: Integer;
  oldVal: TBytes;
  oldOff, oldLen: Integer;
  oldPtr: PByte;
  vptr: PByte;
  vlen: Integer;
  uInline: array[0..UNDO_INLINE - 1] of TUndoRec;
  uHeap: array of TUndoRec;
  applyOld: TBytes;
  applyOldUsed: Integer;
  slowOff, slowLen: Integer;
  uUseHeap: Boolean;
  uN: Integer;
  u: ^TUndoRec;
  { P1-1: bu commit'in degistirdigi TABLOLAR (kapsam sayaclarini ilerletmek
    icin). Tipik commit tek tablo; satir basina maliyet tek bir karsilastirma. }
  scTags: array[0..15] of Integer;
  scN: Integer;
  scOver: Boolean;
  scK: Integer;
  { APPLPROF: ApplyBatch icindeki Insert/Tag/Log alt zamanlari. Bildirim
    eksikti; tanı derlemesi (-dAPPLPROF) bu yuzden derlenmiyordu. Uretim
    derlemesinde hic yok. }
  {$IFDEF APPLPROF}
  apt, apStart: Int64;
  {$ENDIF}
  { SKILL25: page-local toplu uygulama (yalniz hizli DML kumeleri). }
  fastGo, anyPutFail: Boolean;
  knownNew: Boolean;
  knownNewGen: QWord;
  tagOn, haveScopeTag: Boolean;
  lastScopeTag: Integer;
  haveLastScopeTag: Boolean;
  lastAddedScopeTag: Integer;
  oldNeed: Integer;
  cnt, putN, delN, fj, flatN: Integer;
  putKeys, delKeys: array of QWord;
  putMap, delMap: array of Integer;
  delDone: array of Boolean;
  delOldOffs, delOldLens: array of Integer;
  rowOldOff, rowOldLen: array of Integer;
  rowIns, rowDone: array of Boolean;
  { SKILL28 P0/Q5: hangi toplu motor cagrisinin uygulandigi; hata yolunda
    UndoApplied yerine ilgili tam geri alma yordami secilir. }
  flatPutTried, flatDelTried: Boolean;
  fastGoPutTried, fastGoDelTried, fastGoTried: Boolean;
  flatPutCnt, flatDelCnt: Integer;

  procedure AppendSlowOld(const AVal: TBytes; out AOff, ALen: Integer);
  begin
    AOff := applyOldUsed;
    ALen := Length(AVal);
    if ALen <= 0 then Exit;
    { SKILL28 P0/Q5: applyOldUsed ancak SetLength+Move basarili olunca
      ilerler; tahsis hatasi yarim dilim birakmaz. }
    if applyOldUsed + ALen > Length(applyOld) then
      SetLength(applyOld, (applyOldUsed + ALen) * 2 + 256);
    Move(AVal[0], applyOld[AOff], ALen);
    Inc(applyOldUsed, ALen);
  end;

  procedure AddScopeTag(T: Integer);
  var
    k: Integer;
  begin
    if T < 0 then Exit;
    if haveLastScopeTag and (T = lastAddedScopeTag) then Exit;
    for k := 0 to scN - 1 do
      if scTags[k] = T then
      begin
        lastAddedScopeTag := T;
        haveLastScopeTag := True;
        Exit;
      end;
    if scN < Length(scTags) then
    begin
      scTags[scN] := T;
      Inc(scN);
    end
    else
      scOver := True;
    lastAddedScopeTag := T;
    haveLastScopeTag := True;
  end;

  { B-4: yarim uygulamayi motorda geri alir. Uygulanmis islemler TERS
    sirada geri alinir; ikincil hatalar yutulur (asil hata maskelenmez). }
  procedure RevertFlatPutDone(ACount: Integer);
  var
    k, off, len: Integer;
  begin
    if Length(putDone) < ACount then ACount := Length(putDone);
    for k := ACount - 1 downto 0 do
      if putDone[k] then
      try
        if putIns[k] then FEng.Delete(s.FlatKeys[k])
        else
        begin
          off := putOldOffs[k];
          len := putOldLens[k];
          if (len > 0) and (off >= 0) and (off + len <= Length(applyOld)) then
            FEng.Update(s.FlatKeys[k], @applyOld[off], len)
          else
            FEng.Update(s.FlatKeys[k], nil, 0);
        end;
      except
      end;
  end;

  { SKILL28 P0/Q5: fastGo yolunda uygulanmis tum put/sil islemlerini geri al.
    Undo kayitlari henuz yazilmamis olsa bile eski imaj applyOld'da durur. }
  procedure RevertFastPutDone(ACount: Integer);
  var
    k, off, len: Integer;
  begin
    if Length(putDone) < ACount then ACount := Length(putDone);
    for k := ACount - 1 downto 0 do
      if putDone[k] then
      try
        if putIns[k] then FEng.Delete(putKeys[k])
        else
        begin
          off := putOldOffs[k];
          len := putOldLens[k];
          if (len > 0) and (off >= 0) and (off + len <= Length(applyOld)) then
            FEng.Update(putKeys[k], @applyOld[off], len)
          else
            FEng.Update(putKeys[k], nil, 0);
        end;
      except
      end;
  end;

  procedure RevertFastDeleteDone(ACount: Integer);
  var
    k, off, len: Integer;
  begin
    if Length(delDone) < ACount then ACount := Length(delDone);
    for k := ACount - 1 downto 0 do
      if delDone[k] then
      try
        off := delOldOffs[k];
        len := delOldLens[k];
        if (len > 0) and (off >= 0) and (off + len <= Length(applyOld)) then
          FEng.Insert(delKeys[k], @applyOld[off], len)
        else
          FEng.Insert(delKeys[k], nil, 0);
      except
      end;
  end;

  { SKILL27 P3/OOM: toplu silme yarim kalirsa silinmis satirlari eski
    degerleriyle motora geri koyar (delDone=True olanlar). }
  procedure RevertFlatDeleteDone(ACount: Integer);
  var
    k: Integer;
    off, len: Integer;
  begin
    for k := ACount - 1 downto 0 do
      if delDone[k] then
      try
        off := delOldOffs[k];
        len := delOldLens[k];
        if (len > 0) and (off + len <= Length(applyOld)) then
          FEng.Insert(s.FlatKeys[k], @applyOld[off], len)
        else
          FEng.Insert(s.FlatKeys[k], nil, 0);
      except
      end;
  end;

  procedure UndoApplied;
  var
    k: Integer;
    ur: ^TUndoRec;
    op: PByte;
    ol: Integer;
  begin
    for k := uN - 1 downto 0 do
    begin
      if uUseHeap then ur := @uHeap[k] else ur := @uInline[k];
      op := nil;
      ol := ur^.OldLen;
      if (ol > 0) and (ur^.OldOff >= 0) and
         (ur^.OldOff + ol <= Length(applyOld)) then
        op := @applyOld[ur^.OldOff]
      else
        ol := 0;
      case ur^.Kind of
        0:
          begin
            try
              FEng.Delete(ur^.Key);
            except
            end;
            if ur^.NewTag >= 0 then TagAdd(ur^.NewTag, -1);
          end;
        1:
          begin
            try
              FEng.Update(ur^.Key, op, ol);
            except
            end;
            if ur^.NewTag >= 0 then
            begin
              if ur^.OldTag = -2 then TagAdd(ur^.NewTag, -1)
              else if ur^.OldTag <> ur^.NewTag then
              begin
                TagAdd(ur^.NewTag, -1);
                TagAdd(ur^.OldTag, 1);
              end;
            end;
          end;
        2:
          begin
            try
              FEng.Insert(ur^.Key, op, ol);
            except
            end;
            if ur^.OldTag >= 0 then TagAdd(ur^.OldTag, 1);
          end;
      end;
    end;
  end;

begin
{$IFDEF APPLPROF}
  apStart := APQpc;
{$ENDIF}
  s := OwnSet;
  if s = nil then Exit;
  if s.FlatActive then flatN := s.FlatN else flatN := s.Order.Count;
  if flatN = 0 then Exit;
  { Giris sirasi: sayfalara ARDISIK yazilir (rastgele dolasim = sayfa
    sicramasi = yavas toplu yazim).
    P-36: rec dogrudan Recs[i]'den okunur — satir basina Map.TryGetValue
    aramasi tamamen kalkar.
    P-38: deger ValBuf'tan dogrudan pointer ile gecirilir — satir basina
    TBytes tahsisi + refcount artirimi yok.
    B-4: her uygulanmis yazim geri alma kaydiyla eslenir; dongu ortasinda
    hata cikarsa motor yarim uygulanmis halde BIRAKILMAZ (asagidaki
    except). Kayit maliyeti satir basina birkac yazimdir. }
  uUseHeap := flatN > UNDO_INLINE;
  if uUseHeap then
  begin
    SetLength(uHeap, flatN);
  end;
  uN := 0;
  scN := 0;
  scOver := False;
  haveLastScopeTag := False;
  lastAddedScopeTag := -1;
  applyOldUsed := 0;
  flatPutTried := False;
  flatDelTried := False;
  fastGoPutTried := False;
  fastGoDelTried := False;
  fastGoTried := False;
  flatPutCnt := 0;
  flatDelCnt := 0;
  try
  fastGo := (not s.FlatActive) and s.FastDml and (s.Order.Count >= 2) and
    (FDebugApplyFaultAfter <= 0);
  if s.FlatActive then
  begin
    cnt := s.FlatN;
    if s.FlatPut then
    begin
      { SKILL26 P1: flat diziler buyume icin kapasite fazlasi tasiyabilir;
        motor High(Keys) kadarini okur, bu yuzden FlatN'e kirpilir. }
      { SKILL30: motor yalniz FlatKeys uzunlugunu (Length(Keys)) kadar isler;
        diger dizilerin kapasitesi korunur. Boylece tek satirlik autocommit
        INSERT'te her commit'te 6 dinamik dizi yeniden tahsis edilmez. }
      if Length(s.FlatKeys) > cnt then
        SetLength(s.FlatKeys, cnt);
      if Length(putPtrs) <> cnt then SetLength(putPtrs, cnt);
      if Length(putLens) <> cnt then SetLength(putLens, cnt);
      if Length(putDone) <> cnt then SetLength(putDone, cnt);
      if Length(putIns) <> cnt then SetLength(putIns, cnt);
      if Length(putOldOffs) <> cnt then SetLength(putOldOffs, cnt);
      if Length(putOldLens) <> cnt then SetLength(putOldLens, cnt);
      oldNeed := 0;
      for i := 0 to cnt - 1 do
      begin
        putLens[i] := s.FlatValLen[i];
        if putLens[i] > 0 then
        begin
          putPtrs[i] := @s.ValBuf[s.FlatValOff[i]];
          Inc(oldNeed, putLens[i]);
        end
        else
          putPtrs[i] := nil;
      end;
      { SKILL30: eski imaj yoksa (salt INSERT) hic ayirma; AppendOld
        zaten gerektiginde buyutur. 4096'lik on tahsis tek satirlik
        autocommit INSERT'te her commit'te bosa gidiyordu. }
      if (oldNeed > 0) and
         (oldNeed + (oldNeed shr 2) + 256 > Length(applyOld)) then
        SetLength(applyOld, oldNeed + (oldNeed shr 2) + 256);
      flatPutCnt := cnt;
      flatPutTried := True;
      knownNew := (Length(s.FlatNew) >= cnt);
      if knownNew then
        for i := 0 to cnt - 1 do
          if not s.FlatNew[i] then
          begin
            knownNew := False;
            Break;
          end;
      if knownNew and (not s.Reserved) then
      begin
        if not (s.FlatNewGenValid and FEng.Store.TryReadGen(knownNewGen) and
                (knownNewGen = s.FlatNewGen)) then
          knownNew := False;
      end;
{$IFDEF APPLPROF}
      apt := APQpc;
{$ENDIF}
      FEng.BatchPutWithOld(s.FlatKeys, putPtrs, putLens, putDone, putIns,
        applyOld, applyOldUsed, putOldOffs, putOldLens,
        s.FlatHintPage, s.FlatHintSlot, s.FlatHintDir, knownNew);
{$IFDEF APPLPROF}
      APIns := APIns + (APQpc - apt);
{$ENDIF}
      anyPutFail := False;
      for fj := 0 to cnt - 1 do
        if not putDone[fj] then
        begin
          anyPutFail := True;
          Break;
        end;
      if anyPutFail then
        raise EVdbBackendV3.Create(
          'toplu yazim basarisiz: page-local guncelleme');
{$IFDEF APPLPROF}
      apt := APQpc;
{$ENDIF}
      tagOn := FTagCountsValid;
      for i := 0 to cnt - 1 do
      begin
        if not putDone[i] then Continue;
        key := s.FlatKeys[i];
        oldOff := putOldOffs[i];
        oldLen := putOldLens[i];
        if (oldLen > 0) and (oldOff + oldLen <= Length(applyOld)) then
          oldPtr := @applyOld[oldOff]
        else
        begin
          oldPtr := nil;
          oldLen := 0;
        end;
        vlen := s.FlatValLen[i];
        if vlen > 0 then vptr := @s.ValBuf[s.FlatValOff[i]] else vptr := nil;
        if putIns[i] then
        begin
          { SKILL27 P2/OOM: geri alma kaydi etiket islemlerinden ONCE
            yazilir; etiket/log tahsisi patlarsa satir yine geri alinir. }
          if uUseHeap then u := @uHeap[uN] else u := @uInline[uN];
          u^.Key := key;
          u^.Kind := 0;
          u^.OldTag := 0;
          u^.NewTag := -1;
          u^.OldOff := 0;
          u^.OldLen := 0;
          Inc(uN);
          newTag := -1;
          if vlen > 0 then
          begin
            if tagOn then
            begin
              newTag := TagOf(vptr, vlen);
              AddScopeTag(newTag);
              TagAdd(newTag, 1);
            end
            else
              { SKILL26 P1: kapsam nesli etiket sayaci gecerli olmasa da
                ilerlemeli; yoksa yabanci commit'in indeks damgasi tazelenmez. }
              AddScopeTag(TagOf(vptr, vlen));
          end;
          u^.NewTag := newTag;
        end
        else
        begin
          if uUseHeap then u := @uHeap[uN] else u := @uInline[uN];
          u^.Key := key;
          u^.Kind := 1;
          u^.OldTag := -1;
          u^.NewTag := -1;
          u^.OldOff := oldOff;
          u^.OldLen := oldLen;
          Inc(uN);
          oldTag := -1;
          if tagOn then oldTag := -2;
          if (vlen > 0) and (oldLen > 0) then
          begin
            if tagOn then oldTag := TagOf(oldPtr, oldLen)
            else AddScopeTag(TagOf(oldPtr, oldLen));
          end;
          if tagOn then AddScopeTag(oldTag);
          newTag := -1;
          if vlen > 0 then
          begin
            if tagOn then
            begin
              newTag := TagOf(vptr, vlen);
              AddScopeTag(newTag);
              if oldTag = -2 then TagAdd(newTag, 1)
              else if oldTag <> newTag then
              begin
                TagAdd(oldTag, -1);
                TagAdd(newTag, 1);
              end;
            end
            else
              AddScopeTag(TagOf(vptr, vlen));
          end;
          u^.OldTag := oldTag;
          u^.NewTag := newTag;
        end;
      end;
{$IFDEF APPLPROF}
      APTag := APTag + (APQpc - apt);
      APN := APN + cnt;
      apt := APQpc;
{$ENDIF}
      if (FLog <> nil) and FLog.Enabled and (not FLogSuspended) then
        for i := 0 to cnt - 1 do
        begin
          if not putDone[i] then Continue;
          key := s.FlatKeys[i];
          oldOff := putOldOffs[i];
          oldLen := putOldLens[i];
          if (oldLen > 0) and (oldOff + oldLen <= Length(applyOld)) then
            oldPtr := @applyOld[oldOff]
          else
          begin
            oldPtr := nil;
            oldLen := 0;
          end;
          vlen := s.FlatValLen[i];
          if vlen > 0 then vptr := @s.ValBuf[s.FlatValOff[i]] else vptr := nil;
          if putIns[i] then
            LogPutOldPtr(key, nil, 0, vptr, vlen)
          else
            LogPutOldPtr(key, oldPtr, oldLen, vptr, vlen);
        end;
{$IFDEF APPLPROF}
      APLog := APLog + (APQpc - apt);
{$ENDIF}
    end
    else
    begin
      if Length(s.FlatKeys) > cnt then
      begin
        SetLength(s.FlatKeys, cnt);
        SetLength(s.FlatHintPage, cnt);
        SetLength(s.FlatHintSlot, cnt);
        SetLength(s.FlatHintDir, cnt);
      end;
      { SKILL30: satir basina ~49-60 bayt eski imaj; 32 bayt ilk tahsis
        10K+ silmede OldBuf'u 4 kez buyutup kopyaliyordu. 64 bayt + 4KB
        tek tahsiste karsilar; yine yetmezse ReserveOld %25 buyutur. }
      if cnt * 64 + 4096 > Length(applyOld) then
        SetLength(applyOld, cnt * 64 + 4096);
      SetLength(delDone, cnt);
      SetLength(delOldOffs, cnt);
      SetLength(delOldLens, cnt);
      flatDelCnt := cnt;
      flatDelTried := True;
{$IFDEF APPLPROF}
      apt := APQpc;
{$ENDIF}
      FEng.BatchDeleteWithOldHinted(s.FlatKeys, delDone, applyOld,
        applyOldUsed, delOldOffs, delOldLens,
        s.FlatHintPage, s.FlatHintSlot, s.FlatHintDir);
{$IFDEF APPLPROF}
      APIns := APIns + (APQpc - apt);
      apt := APQpc;
{$ENDIF}
      tagOn := FTagCountsValid;
      haveScopeTag := False;
      lastScopeTag := 0;
      for i := 0 to cnt - 1 do
      begin
        if not delDone[i] then Continue;
        key := s.FlatKeys[i];
        oldOff := delOldOffs[i];
        oldLen := delOldLens[i];
        if (oldLen > 0) and (oldOff + oldLen <= Length(applyOld)) then
          oldPtr := @applyOld[oldOff]
        else
        begin
          oldPtr := nil;
          oldLen := 0;
        end;
        oldTag := -1;
        if (oldLen > 0) and Assigned(FRowTag) then
          oldTag := FRowTag(oldPtr, oldLen);
        { SKILL27 P3/OOM: geri alma kaydi etiket islemlerinden ONCE
          yazilir; etiket tahsisi patlarsa satir yine geri alinir. }
        if uUseHeap then u := @uHeap[uN] else u := @uInline[uN];
        u^.Key := key;
        u^.Kind := 2;
        if tagOn then u^.OldTag := oldTag else u^.OldTag := -1;
        u^.NewTag := -1;
        u^.OldOff := oldOff;
        u^.OldLen := oldLen;
        Inc(uN);
        if oldLen > 0 then
        begin
          if (not haveScopeTag) or (oldTag <> lastScopeTag) then
          begin
            AddScopeTag(oldTag);
            lastScopeTag := oldTag;
            haveScopeTag := True;
          end;
          if tagOn then
          begin
            if FInApply and FApplyTagRunOn and (FApplyTagRun = oldTag) then
              FApplyTagRunCnt := FApplyTagRunCnt - 1
            else
              TagAdd(oldTag, -1);
          end;
        end;
      end;
{$IFDEF APPLPROF}
      APTag := APTag + (APQpc - apt);
      APN := APN + cnt;
      apt := APQpc;
{$ENDIF}
      if (FLog <> nil) and FLog.Enabled and (not FLogSuspended) then
        for i := 0 to cnt - 1 do
        begin
          if not delDone[i] then Continue;
          key := s.FlatKeys[i];
          oldOff := delOldOffs[i];
          oldLen := delOldLens[i];
          if (oldLen > 0) and (oldOff + oldLen <= Length(applyOld)) then
            oldPtr := @applyOld[oldOff]
          else
          begin
            oldPtr := nil;
            oldLen := 0;
          end;
          LogDelPtr(key, oldPtr, oldLen);
        end;
{$IFDEF APPLPROF}
      APLog := APLog + (APQpc - apt);
{$ENDIF}
    end;
  end
  else if fastGo then
  begin
    fastGoTried := True;
    cnt := s.Order.Count;
    SetLength(rowOldOff, cnt);
    SetLength(rowOldLen, cnt);
    SetLength(rowIns, cnt);
    SetLength(rowDone, cnt);
    putN := 0;
    delN := 0;
    SetLength(putKeys, cnt);
    SetLength(putPtrs, cnt);
    SetLength(putLens, cnt);
    SetLength(putMap, cnt);
    SetLength(delKeys, cnt);
    SetLength(delMap, cnt);
    for i := 0 to cnt - 1 do
    begin
      rowDone[i] := False;
      rowIns[i] := False;
      rowOldOff[i] := 0;
      rowOldLen[i] := 0;
      rec := s.Recs[i];
      if rec.Present then
      begin
        putKeys[putN] := s.Order[i];
        if rec.ValLen > 0 then
          putPtrs[putN] := @s.ValBuf[rec.ValOff]
        else
          putPtrs[putN] := nil;
        putLens[putN] := rec.ValLen;
        putMap[putN] := i;
        Inc(putN);
      end
      else
      begin
        delKeys[delN] := s.Order[i];
        delMap[delN] := i;
        Inc(delN);
      end;
    end;
    if putN > 0 then
    begin
      SetLength(putKeys, putN);
      SetLength(putPtrs, putN);
      SetLength(putLens, putN);
      SetLength(putMap, putN);
      SetLength(putDone, putN);
      SetLength(putIns, putN);
      SetLength(putOldOffs, putN);
      SetLength(putOldLens, putN);
      fastGoPutTried := True;
{$IFDEF APPLPROF}
      apt := APQpc;
{$ENDIF}
      FEng.BatchPutWithOld(putKeys, putPtrs, putLens, putDone, putIns,
        applyOld, applyOldUsed, putOldOffs, putOldLens, s.FlatHintPage,
        s.FlatHintSlot, s.FlatHintDir, False);
{$IFDEF APPLPROF}
      APIns := APIns + (APQpc - apt);
{$ENDIF}
      anyPutFail := False;
      for fj := 0 to putN - 1 do
        if not putDone[fj] then
        begin
          anyPutFail := True;
          Break;
        end;
      if anyPutFail then
        raise EVdbBackendV3.Create(
          'toplu yazim basarisiz: page-local guncelleme');
      for fj := 0 to putN - 1 do
      begin
        rowDone[putMap[fj]] := True;
        rowIns[putMap[fj]] := putIns[fj];
        rowOldOff[putMap[fj]] := putOldOffs[fj];
        rowOldLen[putMap[fj]] := putOldLens[fj];
      end;
    end;
    if delN > 0 then
    begin
      SetLength(delKeys, delN);
      SetLength(delMap, delN);
      SetLength(delDone, delN);
      SetLength(delOldOffs, delN);
      SetLength(delOldLens, delN);
      fastGoDelTried := True;
{$IFDEF APPLPROF}
      apt := APQpc;
{$ENDIF}
      FEng.BatchDeleteWithOld(delKeys, delDone, applyOld, applyOldUsed,
        delOldOffs, delOldLens);
{$IFDEF APPLPROF}
      APIns := APIns + (APQpc - apt);
{$ENDIF}
      for fj := 0 to delN - 1 do
        if delDone[fj] then
        begin
          rowDone[delMap[fj]] := True;
          rowOldOff[delMap[fj]] := delOldOffs[fj];
          rowOldLen[delMap[fj]] := delOldLens[fj];
        end;
    end;
{ Faz 2a: etiket + geri alma kayitlari (tum satirlar icin once). }
{$IFDEF APPLPROF}
    apt := APQpc;
{$ENDIF}
    for i := 0 to cnt - 1 do
    begin
      if not rowDone[i] then Continue;
      key := s.Order[i];
      rec := s.Recs[i];
      oldOff := rowOldOff[i];
      oldLen := rowOldLen[i];
      if (oldLen > 0) and (oldOff + oldLen <= Length(applyOld)) then
        oldPtr := @applyOld[oldOff]
      else
      begin
        oldPtr := nil;
        oldLen := 0;
      end;
      if rec.Present then
      begin
        vlen := rec.ValLen;
        if vlen > 0 then vptr := @s.ValBuf[rec.ValOff] else vptr := nil;
        if rowIns[i] then
        begin
          { SKILL28 P0/Q5: geri alma kaydi etiket tahsislerinden ONCE yazilir;
            OOM'da satir yine geri alinir. }
          newTag := -1;
          if vlen > 0 then newTag := TagOf(vptr, vlen);
          if uUseHeap then u := @uHeap[uN] else u := @uInline[uN];
          u^.Key := key;
          u^.Kind := 0;
          u^.OldTag := 0;
          u^.NewTag := newTag;
          u^.OldOff := 0;
          u^.OldLen := 0;
          Inc(uN);
          if vlen > 0 then
          begin
            AddScopeTag(newTag);
            TagAdd(newTag, 1);
          end;
        end
        else
        begin
          oldTag := -2;
          if (vlen > 0) and (oldLen > 0) then
            oldTag := TagOf(oldPtr, oldLen);
          newTag := -1;
          if vlen > 0 then newTag := TagOf(vptr, vlen);
          if uUseHeap then u := @uHeap[uN] else u := @uInline[uN];
          u^.Key := key;
          u^.Kind := 1;
          u^.OldTag := oldTag;
          u^.NewTag := newTag;
          u^.OldOff := oldOff;
          u^.OldLen := oldLen;
          Inc(uN);
          AddScopeTag(oldTag);
          if vlen > 0 then
          begin
            AddScopeTag(newTag);
            if oldTag = -2 then TagAdd(newTag, 1)
            else if oldTag <> newTag then
            begin
              TagAdd(oldTag, -1);
              TagAdd(newTag, 1);
            end;
          end;
        end;
      end
      else
      begin
        oldTag := -1;
        if oldLen > 0 then oldTag := TagOf(oldPtr, oldLen);
        if uUseHeap then u := @uHeap[uN] else u := @uInline[uN];
        u^.Key := key;
        u^.Kind := 2;
        u^.OldTag := oldTag;
        u^.NewTag := -1;
        u^.OldOff := oldOff;
        u^.OldLen := oldLen;
        Inc(uN);
        if oldLen > 0 then
        begin
          AddScopeTag(oldTag);
          TagAdd(oldTag, -1);
        end;
      end;
    end;
{ Faz 2b: degisim gunlugu satir sirasiyla (hata olursa UndoApplied
      tum degisiklikleri geri alir; undo kayitlari tamamdir). }
{$IFDEF APPLPROF}
    APTag := APTag + (APQpc - apt);
    APN := APN + cnt;
    apt := APQpc;
{$ENDIF}
    for i := 0 to cnt - 1 do
    begin
      if not rowDone[i] then Continue;
      key := s.Order[i];
      rec := s.Recs[i];
      oldOff := rowOldOff[i];
      oldLen := rowOldLen[i];
      if (oldLen > 0) and (oldOff + oldLen <= Length(applyOld)) then
        oldPtr := @applyOld[oldOff]
      else
      begin
        oldPtr := nil;
        oldLen := 0;
      end;
      if rec.Present then
      begin
        if rec.ValLen > 0 then vptr := @s.ValBuf[rec.ValOff] else vptr := nil;
        if rowIns[i] then LogPutOldPtr(key, nil, 0, vptr, rec.ValLen)
        else LogPutOldPtr(key, oldPtr, oldLen, vptr, rec.ValLen);
      end
      else
        LogDelPtr(key, oldPtr, oldLen);
    end;
{$IFDEF APPLPROF}
    APLog := APLog + (APQpc - apt);
{$ENDIF}
  end
  else
  for i := 0 to s.Order.Count - 1 do
  begin
    { P-150 B-4: yalniz testler. N yazim uygulandiktan sonra yapay hata. }
    if (FDebugApplyFaultAfter > 0) and (uN >= FDebugApplyFaultAfter) then
      raise EVdbBackendV3.Create('test: enjekte edilen toplu yazim hatasi');
    key := s.Order[i];
    rec := s.Recs[i];
    vlen := rec.ValLen;
    if vlen > 0 then
      vptr := @s.ValBuf[rec.ValOff]
    else
      vptr := nil;
    if rec.Present then
    begin
      { H30: tek dizin sondalamasi: anahtar yoksa ekler, varsa gunceller
        ve eski degeri dondurur (eski Insert+TryGet+Update uclu aramasi
        yerine). }
      oldVal := nil;
{$IFDEF APPLPROF}
      apt := APQpc;
{$ENDIF}
      ok := FEng.PutWithOld(key, vptr, vlen, wasInserted, oldVal);
{$IFDEF APPLPROF}
      APIns := APIns + (APQpc - apt);
{$ENDIF}
      if not ok then
        raise EVdbBackendV3.Create(Format(
          'toplu yazim basarisiz: anahtar $%.16x', [key]));
      if wasInserted then
      begin
        { v3.1: yeni satir -> etiket sayaci +1; SKILL28 P0/Q5: geri alma
          kaydi etiket/gunluk tahsislerinden once yazilir. }
        newTag := -1;
        if vlen > 0 then newTag := TagOf(vptr, vlen);
        if uUseHeap then u := @uHeap[uN] else u := @uInline[uN];
        u^.Key := key;
        u^.Kind := 0;
        u^.OldTag := 0;
        u^.NewTag := newTag;
        u^.OldOff := 0;
        u^.OldLen := 0;
        Inc(uN);
{$IFDEF APPLPROF}
        apt := APQpc;
{$ENDIF}
        if vlen > 0 then
        begin
          AddScopeTag(newTag);
          TagAdd(newTag, 1);
        end;
{$IFDEF APPLPROF}
        APTag := APTag + (APQpc - apt);
        apt := APQpc;
{$ENDIF}
        LogPut(key, nil, vptr, vlen);
{$IFDEF APPLPROF}
        APLog := APLog + (APQpc - apt);
        Inc(APN);
{$ENDIF}
      end
      else
      begin
        { Var olan anahtar: PutWithOld eski degeri zaten dondurdu; yeniden
          okuma/arama yok. SKILL28 P0/Q5: eski imaj once applyOld'a alinir;
          tahsis patlarsa yarim kalan satir hemen eski haline dondurulur. }
        try
          AppendSlowOld(oldVal, slowOff, slowLen);
        except
          try
            if Length(oldVal) > 0 then
              FEng.Update(key, @oldVal[0], Length(oldVal))
            else
              FEng.Update(key, nil, 0);
          except
          end;
          raise;
        end;
        oldTag := -2;
        if (vlen > 0) and (Length(oldVal) > 0) then
          oldTag := TagOf(@oldVal[0], Length(oldVal));
        newTag := -1;
        if vlen > 0 then newTag := TagOf(vptr, vlen);
        if uUseHeap then u := @uHeap[uN] else u := @uInline[uN];
        u^.Key := key;
        u^.Kind := 1;
        u^.OldTag := oldTag;
        u^.NewTag := newTag;
        u^.OldOff := slowOff;
        u^.OldLen := slowLen;
        Inc(uN);
        AddScopeTag(oldTag);
        if vlen > 0 then
        begin
          AddScopeTag(newTag);
          if oldTag = -2 then TagAdd(newTag, 1)
          else if oldTag <> newTag then
          begin
            TagAdd(oldTag, -1);
            TagAdd(newTag, 1);
          end;
        end;
        LogPut(key, oldVal, vptr, vlen);
      end;
    end
    else
    begin
      { Silmeden ONCE eski deger: etiket sayaci ve degisim gunlugu icin.
        Tek dizin aramasi + tek sayfa erisimi (DeleteWithOld); yoksa
        gunluge yazilmaz. }
      oldVal := nil;
      if FEng.DeleteWithOld(key, oldVal) then
      begin
        { SKILL28 P0/Q5: eski imaj once applyOld'a alinir; tahsis patlarsa
          silinen satir hemen geri yazilir. }
        try
          AppendSlowOld(oldVal, slowOff, slowLen);
        except
          try
            if Length(oldVal) > 0 then
              FEng.Insert(key, @oldVal[0], Length(oldVal))
            else
              FEng.Insert(key, nil, 0);
          except
          end;
          raise;
        end;
        if Length(oldVal) > 0 then
          oldTag := TagOf(@oldVal[0], Length(oldVal))
        else
          oldTag := -1;
        if uUseHeap then u := @uHeap[uN] else u := @uInline[uN];
        u^.Key := key;
        u^.Kind := 2;
        u^.OldTag := oldTag;
        u^.NewTag := -1;
        u^.OldOff := slowOff;
        u^.OldLen := slowLen;
        Inc(uN);
        if Length(oldVal) > 0 then
        begin
          AddScopeTag(oldTag);
          TagAdd(oldTag, -1);
        end;
        LogDel(key, oldVal);
      end;
    end;
  end;
  { P1-1: TABLO KAPSAMLI NESIL. Basarili uygulamadan sonra, once GLOBAL
    sayac sonra kapsam sayaclari ilerletilir. Bu SIRA onemlidir: okuyucu
    "global degismediyse kapsam da degismedi" cikarimini ancak bu sirayla
    guvenle yapabilir (bkz. ObservePointRead). Kapsam sayaci yabanci bir
    commit'i yalnizca ILGILI tabloyu okuyan islemlere bildirir; boylece
    farkli tabloya yazan baska bir surec sahte cakisma uretmez. }
  if scN > 0 then
    FEng.Store.BumpCommitGen(Slice(scTags, scN));
  { 16'dan fazla farkli tablo tek commit'te: tum kapsam yuvalarini
    ilerlet (nadir, konservatif; dogruluk kaybi yok). }
  if scOver then
    for scK := 0 to VDB_GEN_SCOPE_SLOTS - 1 do
      FEng.Store.BumpGenScope(scK);
  except
    { B-4: dongu ortasinda hata (motor veya gunluk) -> uygulanmis
      yazimlari TERSTEN geri al; yarim islem motorda kalmasin. Ikincil
      geri alma hatalari yutulur, asil istisna korunur. Yarim gunluk
      grubu da atilir; cagiran AbortBatch zaten ayni seyi yapacak.
      SKILL27 P2/OOM: flat yolda etiket guncellemesi satir geri alimiyla
      ic ice yurudugunden, hata sonrasi turetilmis sayac gecersiz kilinir;
      sonraki COUNT gercek icerikten yeniden kurar (hayalet sayim yok). }
    { SKILL28 P0/Q5: etiket sayaclari her hata yolunda gecersiz kilinir;
      UndoApplied icindeki TagAdd artik no-op'tur (dagarcik tahsisi
      yapmaz) ve sayim sonraki istekte gercek icerikten yeniden kurulur.
      Uygulanmis motor yazimlari yolun kendi geri alma yordamiyla
      dondurulur; fastGo'da undo kayitlari henuz yazilmamis olabilir. }
    FTagCountsValid := False;
    try
      if flatPutTried then
        RevertFlatPutDone(flatPutCnt)
      else if flatDelTried then
        RevertFlatDeleteDone(flatDelCnt)
      else if fastGoTried then
      begin
        if fastGoDelTried then RevertFastDeleteDone(delN);
        if fastGoPutTried then RevertFastPutDone(putN);
      end
      else
        UndoApplied;
    except
    end;
    LogAbort;
    raise;
  end;
  if flatPutTried and (flatPutCnt > 0) then
  begin
    allIns := True;
    for i := 0 to flatPutCnt - 1 do
      if not putIns[i] then
      begin
        allIns := False;
        Break;
      end;
    if allIns and (Length(s.FlatHintPage) >= flatPutCnt) and
       (Length(s.FlatHintSlot) >= flatPutCnt) and
       (Length(s.FlatHintDir) >= flatPutCnt) then
    begin
      FHintCs.Enter;
      try
        FHintKeys := s.FlatKeys;
        FHintPages := s.FlatHintPage;
        FHintSlots := s.FlatHintSlot;
        FHintDirs := s.FlatHintDir;
        FHintSession := s.Session;
        FHintValid := True;
      finally
        FHintCs.Leave;
      end;
    end;
  end;
  s.Map.Clear;
  s.Order.Clear;
  s.Recs.Clear;
  s.FlatActive := False;
  s.FlatPut := False;
  s.FlatN := 0;
  s.FlatSet.Clear;
  s.FlatSetValid := False;
  s.FlatSetLazy := False;
  { SKILL30: FlatHint dizilerinin kapasitesi korunur (AppendFlatPutBatch
    eklenen satirlar icin degerlerini zaten yazar); her autocommit'te
    yeniden tahsis edilmez. }
  s.ValLen := 0;   // P-38: ValBuf kapasitesi korunur, icerik bosaltildi
  FDirty := True;
end;

{ ------------------------------------------------------------------ kayit }

{ --- v3.2: oturum yalitimi ---------------------------------------- }

function TVdbBackendV3.BatchIsMine: Boolean;
begin
  { v3.4: artik "benim acik yazma kumem var mi" demektir. Baska oturumun
    acik islemi beni ilgilendirmez: onun yazma kumesi motora YANSIMADI. }
  Result := OwnSet <> nil;
end;

procedure TVdbBackendV3.RequireBatchWrite;
begin
  { v3.4: baska oturumun acik islemi HATA DEGIL (her oturum kendi kumesinde
    calisir). Burada yalnizca salt-okunur denetimi kalir. }
  RequireWritable;
end;

procedure TVdbBackendV3.RecordRead(S: TWriteSet; Key: QWord;
  AScope: Integer; AStoreGen: QWord);
var
  rg, rg0: Int64;
  sg, sg0: QWord;
  sc0: Integer;
begin
  { Yalnizca write-set ACIKKEN cagrilir; islem disi okuma yolu buraya
    girmez. FEngCs cagiran tarafindan tutulur; FCommitGen/StartGen sabit.
    P1-1: AStoreGen cagiran tarafindan OKUMADAN ONCE orneklenir (kapsamli
    damga ancak boyle guvenli olur); AScope = -1 ise global sayac. }
  if S = nil then Exit;
  { Tasma sonrasi anahtar hassasiyeti kayboldu; yeni kayit gereksiz. }
  if S.ReadOverflow then Exit;
  { P-146: CANLI store nesli yalnizca iyimser kumede anlamlidir. Seri
    kumede rezervasyon baska commit'i engelledigi icin damga alinmaz. }
  if S.Optimistic then sg := AStoreGen else sg := 0;
  if not S.Optimistic then AScope := -1;
  { R-yeni: gozlem NESLI. Okuma anindaki FCommitGen kaydedilir; snapshot
    goruntusu sabitlenmis olsa bile (SnapView) islem yeni bir yabanci
    commit'i ancak BUNDAN SONRA gelen bir nesille gorur. Boylece hedef
    pencere (okuma -> yabanci commit -> yazma) yakalanir; yabanci commit
    ZATEN olmusken yapilan okuma v3.6 4b semantigini bozmaz (esik alien
    nesliyle esitlenir, deger karsilastirmasi devreye girer). }
  rg := FCommitGen;
  if S.ReadGen.Count >= RYENI_MAX_READS then
  begin
    { Ust sinir asildi: bundan sonra anahtar hassasiyeti birakilir ve
      konservatif (StartGen) esik kullanilir. Harita buyumez. P-146:
      tasma ANINDAKI store nesli kaydedilir; tasma sonrasi kaydedilemeyen
      anahtarlar icin konservatif esik olur. Ilk deger korunur (en eski
      gozlem daha konservatiftir). }
    S.ReadOverflow := True;
    if S.Optimistic and (S.StoreOverflowStamp = 0) then
      S.StoreOverflowStamp := sg;
    Exit;
  end;
  { P-145: ayni anahtar birden fazla okunursa EN ESKI gozlem korunur.
    Aksi halde araya giren yabanci commit sonrasi yapilan ic okuma
    (or. TVTableDb.Delete icindeki ReadRow) esigi guncelleyip
    on-okuma penceresini maskeler. Daha eski esik yalnizca DAHA
    konservatif cakisma uretir; pencereyi genisletmez.
    P-146: StoreGen de ayni kayda AIT oldugu icin en eski Val ile
    birlikte korunur (aksi halde damga degerden yeni kalirdi). }
  if S.ReadGen.TryGetValueScoped(Key, rg0, sg0, sc0) and (rg0 <= rg) then Exit;
  S.ReadGen.AddOrSetValueScoped(Key, rg, sg, AScope);
end;

procedure TVdbBackendV3.ObservePointRead(S: TWriteSet; Key: QWord;
  const Value: TBytes; Present: Boolean; G0: QWord);
{ P1-1: nokta okumasinin TABLO kapsamini belirler. Kapsam, degerin satir
  etiketinden (FRowTag) okunur; anahtar yoksa/bos ise kapsam bilinmez.
  KAPSAMLI DAMGANIN GECERLILIGI: deger okumasi ile G0 ornegi arasinda
  baska bir surec commit etmediyse (global sayac ayni) kapsamli sayac da
  degismemistir — ApplyBatch GLOBAL sayaci kapsam sayaclarindan ONCE
  ilerlettigi icin bu cikarim gecerlidir. Aksi halde global damga
  (G0) kullanilir: konservatif yon, veri kaybi yok. }
var
  sc: Integer;
  g1: QWord;
begin
  if S = nil then Exit;
  if not S.Optimistic then
  begin
    RecordRead(S, Key, -1, 0);
    Exit;
  end;
  { Kapsam bolgesi yoksa (eski/salt-okunur `.gen`) kapsamli damga
    kullanilamaz; global damga guvenli yoldur. }
  if not FEng.Store.GenScopeReady then
  begin
    RecordRead(S, Key, -1, G0);
    Exit;
  end;
  if (not Present) or (Length(Value) = 0) then
  begin
    RecordRead(S, Key, -1, G0);
    Exit;
  end;
  sc := TagOf(@Value[0], Length(Value));
  if sc < 0 then
  begin
    RecordRead(S, Key, -1, G0);
    Exit;
  end;
  g1 := FEng.Store.ReadGen;
  if g1 <> G0 then
  begin
    RecordRead(S, Key, -1, G0);
    Exit;
  end;
  RecordRead(S, Key, sc, FEng.Store.ReadGenScope(sc));
end;

procedure TVdbBackendV3.RecordScan(S: TWriteSet; AScope: Integer);
var
  g: Int64;
begin
  if S = nil then Exit;
  if S.ScanGen < 0 then
  begin
    { R-yeni: ilk taramanin gozlem nesli (RecordRead ile ayni gerekce). }
    g := FCommitGen;
    S.ScanGen := g;
    { P-146/P1-1: tarama ile okunan anahtarlarin per-key damgasi yoktur;
      ilk taramanin canli store nesli esik olur. Kapsam (tablo) biliniyorsa
      YALNIZ o tablonun sayaci, bilinmiyorsa GLOBAL sayac kullanilir.
      Yukseltme icin ilk taramadaki global deger de saklanir. }
    if S.Optimistic then
    begin
      S.ScanGlobalStamp := FEng.Store.ReadGen;
      if not FEng.Store.GenScopeReady then AScope := -1;
      if AScope >= 0 then
      begin
        S.ScanScope := AScope;
        S.StoreScanGen := FEng.Store.ReadGenScope(AScope);
      end
      else
      begin
        S.ScanScope := -1;
        S.StoreScanGen := S.ScanGlobalStamp;
      end;
    end;
    Exit;
  end;
  { Sonraki taramalar: kapsam ayniysa yeterli; farkliysa ya da bir tarama
    kapsamsizsa konservatif olarak GLOBAL esige dus (ilk tarama anindaki
    deger: her iki taramadan da eski). }
  if S.Optimistic then
    if (AScope < 0) or (S.ScanScope < 0) or (AScope <> S.ScanScope) then
    begin
      S.ScanScope := -1;
      S.StoreScanGen := S.ScanGlobalStamp;
    end;
end;

procedure TVdbBackendV3.EscalateScanScope(S: TWriteSet);
{ P1-1: tarama sirasinda etiketi COZULEMEYEN (FRowTag < 0) bir satir
  gorulduyse kaynak tablo bilinmiyor demektir; kapsamli damga yetersiz
  kalir, GLOBAL esige dusulur. }
begin
  if (S = nil) or (not S.Optimistic) then Exit;
  if S.ScanScope >= 0 then
  begin
    S.ScanScope := -1;
    S.StoreScanGen := S.ScanGlobalStamp;
  end;
end;

procedure TVdbBackendV3.NoteBefore(S: TWriteSet; Key: QWord);
var
  rec: TBatchRec;
  v: TBytes;
begin
  if S = nil then Exit;
  { v3.6 HIZLI YOL: biz acikken BASKA bir oturum commit etmediyse, motor
    degeri BeginBatch anindaki degerle AYNIDIR; before-image gereksiz.
    Bu bir kilit/sozluk islemi bile yapmaz (bayrak yalnizca yabanci commit
    tarafindan, FEngCs altinda True yapilir). 200k satirlik partide 200k
    gereksiz motor okumasi + 200k sozluk kaydi kalkar. }
  if not S.NeedBefore then Exit;
  FEngCs.Enter;
  try
    if S.Before.ContainsKey(Key) then Exit;
    rec.Present := FEng.TryGet(Key, v);
    rec.Value := v;
    { B-06: yakalama nesli. FCommitGen FEngCs altinda artar; burada da
      FEngCs tutuldugu icin deger tutarlidir. }
    rec.CapGen := FCommitGen;
    S.Before.AddOrSetValue(Key, rec);
  finally
    FEngCs.Leave;
  end;
end;

procedure TVdbBackendV3.VerifyNoConflict(S: TWriteSet);
var
  i: Integer;
  key: QWord;
  b, cur: TBatchRec;
  curVal: TBytes;
  gen: Int64;
  same: Boolean;
  alienVar: Boolean;
  hasBefore: Boolean;
  hasRead: Boolean;
  capGen, obsGen, rg: Int64;
  readScope: Integer;
  curStore, stamp, sg, sgS: QWord;
begin
  if S = nil then Exit;
  { v3.6: ne before-image ne yabanci commit varsa yapacak is yok. }
  if (S.Before.Count = 0) and (FAlien.Count = 0) then Exit;
  if S.FlatActive then MaterializeFlat(S);
  { P-146: BACKEND'LER/SURECLER ARASI OKUMA DAMGASI. Donguden ONCE tek bir
    CANLI `.gen` okunur (GenStamp onbellegi degil; baska backend'in commit'i
    aninda gorunur). Bu noktada WriteHold ve AcquireDataWrite tutuldugu
    icin deger sabittir. Yalnizca iyimser kumede denetlenir: seri kumede
    rezervasyon baska yazari zaten disarida tutar. curStore = 0 ise
    (esleme/sayac yok) denetim atlanir, eski davranis korunur. }
  curStore := 0;
  if S.Optimistic then curStore := FEng.Store.ReadGen;
  { FAlien genellikle bos; anahtar basina sozluk aramasindan kacin. }
  alienVar := FAlien.Count > 0;
  for i := 0 to S.Order.Count - 1 do
  begin
    key := S.Order[i];
    { B-06: YABANCI DEFTER DENETIMI her anahtar icin, before-image'li
      anahtarda da yapilir; ama YAKALAMA NESLINE gore. Before-image yazma
      aninda (NoteBefore) yakalanir. Yabanci commit bundan SONRA geldiyse
      onceki deger artik gecersizdir: cakisma (deger karsilastirmasi bunu
      genelde gorur, ABA'da -- ayni deger yeniden yazildiginda -- gormez;
      nesil kesin ayirir). Yabanci commit ONCE geldiyse before-image o
      commit'in degerini TASIR; oturum yeni degeri gorerek yazmistir, bu
      v3.6 "ilk commit kazanir / deger karsilastirmasi" semantigidir
      (v3sqlchk 4b). Before-image yoksa esik StartGen'dir (hizli yol).
      FEngCs cagiran (CommitBatch) tarafindan tutulur. }
    hasBefore := S.Before.TryGetValue(key, b);
    if hasBefore then capGen := b.CapGen else capGen := S.StartGen;
    { R-yeni: esik min(CapGen, okuma nesli). Uygulama anahtari yakalama
      anindan DAHA ESKI bir nesilde okuduysa, o arada gelen yabanci commit
      NoteBefore'un gordugu degerle ayni olsa bile cakismadir (sessiz
      guncelleme kaybi). ReadGen'de anahtar yoksa write-set acikken yapilan
      tarama nesli (ScanGen) konservatif esik olur. Okuma kumesi tasmissa
      en konservatif esik StartGen'dir. }
    obsGen := capGen;
    hasRead := S.ReadGen.TryGetValueScoped(key, rg, sg, readScope);
    if hasRead and (rg < obsGen) then obsGen := rg;
    { P-145: anahtar okumasi bulunsa bile tarama nesli esigi ASLA
      yukseltmez. On-okuma tam tarama ile yapildiysa anahtar icin
      per-key kayit yoktur; yazim icindeki ic okuma daha yeni bir nesil
      yazmis olabilir. Ilk tarama yabanci commit'ten onceyse pencere
      aciktir (konservatif yon: yalnizca ek cakisma). }
    if (S.ScanGen >= 0) and (S.ScanGen < obsGen) then
      obsGen := S.ScanGen;
    if S.ReadOverflow and (S.StartGen < obsGen) then
      obsGen := S.StartGen;
    { P-146: STORE DAMGASI DENETIMI (mevcut esik mantigina EK; onu
      degistirmez). Okuma anindaki canli `.gen` damgasindan SONRA baska bir
      backend/surec commit ettiyse sessiz guncelleme kaybi riski vardir:
      ABA'da deger karsilastirmasi esit gorunur, FAlien ise yalnizca ayni
      backend'i gorur. Anahtar basina kayit yoksa (tarama/tasma) en kucuk
      POZITIF esik (StoreScanGen, StoreOverflowStamp) konservatif olarak
      kullanilir; ikisi de yoksa anahtar hic okunmamistir -> denetim yok. }
    if S.Optimistic then
    begin
      if hasRead and (readScope >= 0) then
      begin
        { P1-1: anahtarin kendi TABLO kapsamli damgasi. Global sayac yerine
          yalnizca bu tablonun sayaci karsilastirilir; baska tabloya yapilan
          commit artik ilgisiz islemi durdurmaz. }
        sgS := FEng.Store.ReadGenScope(readScope);
        if (sgS > 0) and (sgS > sg) then
          raise EVdbBackendV3.CreateFmt(
            'yazma cakismasi: $%.16x baska bir oturum tarafindan degistirildi ' +
            '(islem geri alindi)', [key]);
      end
      else if (not hasRead) and (S.ScanScope >= 0) then
      begin
        { Tarama da kapsamliysa ayni kural: yalnizca o tablonun sayaci. }
        sgS := FEng.Store.ReadGenScope(S.ScanScope);
        if (sgS > 0) and (sgS > S.StoreScanGen) then
          raise EVdbBackendV3.CreateFmt(
            'yazma cakismasi: $%.16x baska bir oturum tarafindan degistirildi ' +
            '(islem geri alindi)', [key]);
      end
      else if curStore > 0 then
      begin
        { Kapsam bilinmiyor: eski davranis (GLOBAL sayac). Kapsamli bir
          tarama varsa global karsiligi (ScanGlobalStamp) kullanilir;
          kapsamli sayac ile global sayac KARSILASTIRILAMAZ. }
        if hasRead then
          stamp := sg
        else
        begin
          stamp := 0;
          if S.ScanScope >= 0 then
            stamp := S.ScanGlobalStamp
          else if S.StoreScanGen > 0 then
            stamp := S.StoreScanGen;
          if (S.StoreOverflowStamp > 0) and
             ((stamp = 0) or (S.StoreOverflowStamp < stamp)) then
            stamp := S.StoreOverflowStamp;
        end;
        if (stamp > 0) and (curStore > stamp) then
          raise EVdbBackendV3.CreateFmt(
            'yazma cakismasi: $%.16x baska bir oturum tarafindan degistirildi ' +
            '(islem geri alindi)', [key]);
      end;
    end;
    if alienVar and FAlien.TryGetValue(key, gen) and (gen > obsGen) then
      raise EVdbBackendV3.CreateFmt(
        'yazma cakismasi: $%.16x baska bir oturum tarafindan degistirildi ' +
        '(islem geri alindi)', [key]);
    if not hasBefore then
      Continue;   { hizli yol: yabanci defter denetimi yukarida yapildi }
    curVal := nil;
    FEngCs.Enter;
    try
      cur.Present := FEng.TryGet(key, curVal);
    finally
      FEngCs.Leave;
    end;
    cur.Value := curVal;
    if cur.Present <> b.Present then
      raise EVdbBackendV3.CreateFmt(
        'yazma cakismasi: $%.16x baska bir oturum tarafindan degistirildi ' +
        '(islem geri alindi)', [key]);
    if not b.Present then Continue;
    if Length(cur.Value) <> Length(b.Value) then
      raise EVdbBackendV3.CreateFmt(
        'yazma cakismasi: $%.16x baska bir oturum tarafindan degistirildi ' +
        '(islem geri alindi)', [key]);
    same := True;
    if Length(b.Value) > 0 then
      same := CompareMem(@cur.Value[0], @b.Value[0], Length(b.Value));
    if not same then
      raise EVdbBackendV3.CreateFmt(
        'yazma cakismasi: $%.16x baska bir oturum tarafindan degistirildi ' +
        '(islem geri alindi)', [key]);
  end;
end;

procedure TVdbBackendV3.Put(Key: QWord; const Value: TBytes);
begin
  if Length(Value) > 0 then
    PutPtr(Key, @Value[0], Length(Value))
  else
    PutPtr(Key, nil, 0);
end;

procedure TVdbBackendV3.PutPtr(Key: QWord; Data: PByte; DataLen: Integer);
{ P-65: govde. Put bunu TBytes'tan sarar; hot yol (EncodeRowInto + FEncBuf)
  tahsis etmeden buraya iner. }
var
  rec: TBatchRec;
  oldIdx: Integer;
  oldTag, newTag: Integer;
  oldVal: TBytes;
  s: TWriteSet;
begin
  { B-13: RequireBatchWrite zaten RequireWritable cagirir; cift cagri
    gereksiz. }
  RequireBatchWrite;
  { v3.6: OwnSet tek kez alinir (ONCEDEN BatchOpen + NoteBefore(OwnSet,..)
    satir basina IKI kilit + IKI sozluk aramasi yapiyordu). }
  s := OwnSet;
  if s <> nil then
  begin
    { SKILL26 P1: flat put kumesi basladiysa/yetiyorsa yeni anahtar
      materialize edilmeden dogrudan flat diziye eklenir. Mevcut anahtar
      (guncelleme) veya NoteBefore/SnapDirty geregi klasik yola duser. }
    if s.FlatActive and s.FlatPut and s.FlatSetValid and
       (not s.NeedBefore) and (s.Before.Count = 0) then
    begin
      EnsureFlatSet(s);
      if not s.FlatSet.TryGetValue(Key, oldIdx) then
      begin
        AppendFlatPut(s, Key, Data, DataLen);
        Exit;
      end;
      MaterializeFlat(s);
    end
    else if (not s.FlatActive) and (not s.NeedBefore) and
            (s.Before.Count = 0) and CanStartFlat(s) then
    begin
      s.FlatPut := True;
      s.FlatActive := True;
      s.FlatN := 0;
      s.FlatSet.Clear;
      s.FlatSetValid := True;
      s.FlatSetLazy := False;
      AppendFlatPut(s, Key, Data, DataLen);
      Exit;
    end;
    if s.FlatActive then MaterializeFlat(s);
    { v3.4: cakisma denetimi icin ILK yazimdan onceki motor degeri (v3.6:
      yalnizca gerektiginde, bkz. NoteBefore). }
    NoteBefore(s, Key);
    JournalKey(s, Key);
    rec.Present := True;
    { P-38: deger tek tampona (ValBuf) kopyalanir; TBytes refcount
      artirilmaz. Recs girisi yalnizca (ValOff, ValLen) saklar — record
      kopyasi ucuz (refcount yok). }
    rec.ValOff := s.ValLen;
    rec.ValLen := DataLen;
    if rec.ValLen > 0 then
    begin
      if s.ValLen + rec.ValLen > Length(s.ValBuf) then
        SetLength(s.ValBuf, (s.ValLen + rec.ValLen) * 2 + 256);
      Move(Data^, s.ValBuf[s.ValLen], rec.ValLen);
      Inc(s.ValLen, rec.ValLen);
    end;
    rec.Value := nil;   // Recs'te TBytes tutulmaz (refcount = 0)
    { P-38: Map yalnizca anahtar -> Recs indeksi saklar (4 bayt). }
    if s.Map.TryGetValue(Key, oldIdx) then
    begin
      rec.Idx := oldIdx;
      s.Recs[oldIdx] := rec;
    end
    else
    begin
      rec.Idx := s.Order.Count;
      s.Order.Add(Key);
      s.Recs.Add(rec);
      s.Map.Add(Key, rec.Idx);
    end;
    Exit;
  end;
  { v3.16: otomatik commit yazimi — tam kilit (baska surecle sirayla). }
  FEng.Store.AcquireWrite;
  try
  FEngCs.Enter;
  try
    { Tek anahtar yolu: once eklemeyi dene (Insert zaten varlik denetimi
      yapar), yalniz cakismada guncelle. Boylece anahtar basina bir hash
      aramasi eksilir. }
    if FEng.Insert(Key, Data, DataLen) then
    begin
      if DataLen > 0 then
        TagAdd(TagOf(Data, DataLen), 1);
      FDirty := True;
      if DataLen > 0 then
        LogPut(Key, nil, Data, DataLen)
      else
        LogPut(Key, nil, nil, 0);
      Exit;
    end;
    { Anahtar zaten var: etiket DEGISEBILIR (DROP TABLE + ayni PK ile yeniden
      CREATE -> ayni anahtar, farkli TableId). Eski deger hem etiket hem de
      degisim gunlugu icin okunur. }
    oldVal := nil;
    FEng.TryGet(Key, oldVal);
    oldTag := -2;
    if (DataLen > 0) and (Length(oldVal) > 0) then
      oldTag := TagOf(@oldVal[0], Length(oldVal));
    if not FEng.Update(Key, Data, DataLen) then
      raise EVdbBackendV3.Create('ekleme/guncelleme basarisiz');
    if DataLen > 0 then
    begin
      newTag := TagOf(Data, DataLen);
      if oldTag = -2 then TagAdd(newTag, 1)
      else if oldTag <> newTag then
      begin
        TagAdd(oldTag, -1);
        TagAdd(newTag, 1);
      end;
    end;
    FDirty := True;
    if DataLen > 0 then
      LogPut(Key, oldVal, Data, DataLen)
    else
      LogPut(Key, oldVal, nil, 0);
  finally
    FEngCs.Leave;
  end;
  finally
    FEng.Store.ReleaseWrite;
  end;
end;

{ ==================== SKILL25: toplu DML ==================== }

procedure TVdbBackendV3.BatchDeleteImpl(const Keys: array of QWord;
  AllExist: Boolean; out ADeleted: Integer);
begin
  BatchDeleteImplHinted(Keys, AllExist, [], [], [], ADeleted);
end;

procedure TVdbBackendV3.BatchDeleteImplHinted(const Keys: array of QWord;
  AllExist: Boolean; const HintPages: array of LongWord;
  const HintSlots: array of Integer; const HintDirs: array of LongWord;
  out ADeleted: Integer);
var
  s: TWriteSet;
  i, oldIdx: Integer;
  rec: TBatchRec;
  had, doNote, mapEmpty: Boolean;
begin
  ADeleted := 0;
  RequireBatchWrite;
  s := OwnSet;
  if s = nil then
  begin
    for i := 0 to High(Keys) do
      if Delete(Keys[i]) then Inc(ADeleted);
    Exit;
  end;
  if s.FlatActive then MaterializeFlat(s);
  s.FastDml := True;
  if AllExist and (Length(Keys) > 0) and CanStartFlat(s) then
  begin
    { SKILL25: saf toplu silme — Order/Recs/Map/ValBuf'a kopya yok.
      SKILL27 P3: konum ipuclari (sayfa/slot/dizin) flat kumeye tasinir;
      tutmayan ipuclari heap tarafinda normal aramaya duser. }
    SetLength(s.FlatKeys, Length(Keys));
    Move(Keys[0], s.FlatKeys[0], Length(Keys) * SizeOf(QWord));
    if (Length(HintPages) >= Length(Keys)) or
       (Length(HintSlots) >= Length(Keys)) or
       (Length(HintDirs) >= Length(Keys)) then
    begin
      SetLength(s.FlatHintPage, Length(Keys));
      SetLength(s.FlatHintSlot, Length(Keys));
      SetLength(s.FlatHintDir, Length(Keys));
      { SKILL27 P3: tam uzunlukta ipucu dizilerini Move ile tasi. }
      if Length(HintPages) >= Length(Keys) then
        Move(HintPages[0], s.FlatHintPage[0], Length(Keys) * SizeOf(LongWord))
      else
      begin
        FillChar(s.FlatHintPage[0], Length(Keys) * SizeOf(LongWord), 0);
        if Length(HintPages) > 0 then
          Move(HintPages[0], s.FlatHintPage[0],
            Length(HintPages) * SizeOf(LongWord));
      end;
      if Length(HintSlots) >= Length(Keys) then
        Move(HintSlots[0], s.FlatHintSlot[0], Length(Keys) * SizeOf(Integer))
      else
      begin
        FillChar(s.FlatHintSlot[0], Length(Keys) * SizeOf(Integer), $FF);
        if Length(HintSlots) > 0 then
          Move(HintSlots[0], s.FlatHintSlot[0],
            Length(HintSlots) * SizeOf(Integer));
      end;
      if Length(HintDirs) >= Length(Keys) then
        Move(HintDirs[0], s.FlatHintDir[0], Length(Keys) * SizeOf(LongWord))
      else
      begin
        FillChar(s.FlatHintDir[0], Length(Keys) * SizeOf(LongWord), 0);
        if Length(HintDirs) > 0 then
          Move(HintDirs[0], s.FlatHintDir[0],
            Length(HintDirs) * SizeOf(LongWord));
      end;
    end
    else
    begin
      SetLength(s.FlatHintPage, 0);
      SetLength(s.FlatHintSlot, 0);
      SetLength(s.FlatHintDir, 0);
    end;
    s.FlatPut := False;
    s.FlatN := Length(Keys);
    s.FlatActive := True;
    ADeleted := Length(Keys);
    Exit;
  end;
  doNote := s.NeedBefore or (s.Savepoints.Count > 0);
  mapEmpty := s.Map.Count = 0;
  if s.Order.Capacity < s.Order.Count + Length(Keys) then
    s.Order.Capacity := s.Order.Count + Length(Keys);
  if s.Recs.Capacity < s.Recs.Count + Length(Keys) then
    s.Recs.Capacity := s.Recs.Count + Length(Keys);
  s.Map.EnsureCapacity(s.Map.Count + Length(Keys));
  FEngCs.Enter;
  try
    for i := 0 to High(Keys) do
    begin
      if doNote then
      begin
        NoteBefore(s, Keys[i]);
        JournalKey(s, Keys[i]);
      end;
      rec.Present := False;
      rec.Value := nil;
      rec.ValOff := -1;
      rec.ValLen := 0;
      if ((not AllExist) or (not mapEmpty)) and
         s.Map.TryGetValue(Keys[i], oldIdx) then
      begin
        had := s.Recs[oldIdx].Present;
        rec.Idx := oldIdx;
        s.Recs[oldIdx] := rec;
      end
      else
      begin
        if AllExist then had := True
        else had := FEng.Contains(Keys[i]);
        rec.Idx := s.Order.Count;
        s.Order.Add(Keys[i]);
        s.Recs.Add(rec);
        s.Map.Add(Keys[i], rec.Idx);
      end;
      if had then Inc(ADeleted);
    end;
  finally
    FEngCs.Leave;
  end;
end;

procedure TVdbBackendV3.BatchDeleteKeys(const Keys: array of QWord;
  out ADeleted: Integer);
begin
  BatchDeleteImpl(Keys, False, ADeleted);
end;

procedure TVdbBackendV3.BatchDeleteExistingKeys(const Keys: array of QWord;
  out ADeleted: Integer);
begin
  BatchDeleteImpl(Keys, True, ADeleted);
end;

procedure TVdbBackendV3.BatchDeleteExistingKeysHinted(const Keys: array of QWord;
  const HintPages: array of LongWord; const HintSlots: array of Integer;
  const HintDirs: array of LongWord; out ADeleted: Integer);
begin
  BatchDeleteImplHinted(Keys, True, HintPages, HintSlots, HintDirs, ADeleted);
end;

procedure TVdbBackendV3.BatchGetFlat(const Keys: array of QWord;
  var Buf: TBytes; out Offs: array of Integer; out Lens: array of Integer;
  out HintPages: array of LongWord; out HintSlots: array of Integer);
var
  n, i, idx, total, ln: Integer;
  s: TWriteSet;
  v: TBytes;
begin
  n := Length(Keys);
  Buf := nil;
  for i := 0 to n - 1 do
  begin
    if i <= High(Offs) then Offs[i] := 0;
    if i <= High(Lens) then Lens[i] := -1;
    if i <= High(HintPages) then HintPages[i] := 0;
    if i <= High(HintSlots) then HintSlots[i] := -1;
  end;
  if n = 0 then Exit;
  EnsureEngineUsable;
  s := OwnSet;
  if (s <> nil) and s.FlatActive then
  begin
    FEngCs.Enter;
    try
      if s.FlatActive then MaterializeFlat(s);
    finally
      FEngCs.Leave;
    end;
  end;
  if (s <> nil) and (s.Optimistic or s.SnapDirty) then
  begin
    total := 0;
    for i := 0 to n - 1 do
      if Get(Keys[i], v) then
      begin
        Offs[i] := total;
        Lens[i] := Length(v);
        if Length(v) > 0 then
        begin
          if total + Length(v) > Length(Buf) then
            SetLength(Buf, (total + Length(v)) * 2 + 256);
          Move(v[0], Buf[total], Length(v));
          Inc(total, Length(v));
        end;
      end;
    Exit;
  end;
  FEngCs.Enter;
  try
    s := OwnSet;
    if (s <> nil) and s.FlatActive then MaterializeFlat(s);
    if (s = nil) or (s.Map.Count = 0) then
    begin
      FEng.BatchGetFlat(Keys, Buf, Offs, Lens, HintPages, HintSlots);
      Exit;
    end;
    total := 0;
    for i := 0 to n - 1 do
    begin
      if (s <> nil) and s.Map.TryGetValue(Keys[i], idx) then
      begin
        if not s.Recs[idx].Present then Continue;
        ln := s.Recs[idx].ValLen;
        Offs[i] := total;
        Lens[i] := ln;
        if ln > 0 then
        begin
          if total + ln > Length(Buf) then
            SetLength(Buf, (total + ln) + ((total + ln) shr 3) + 256);
          Move(s.ValBuf[s.Recs[idx].ValOff], Buf[total], ln);
          Inc(total, ln);
        end;
      end
      else
      begin
        v := nil;
        if FEng.TryGet(Keys[i], v) then
        begin
          ln := Length(v);
          Offs[i] := total;
          Lens[i] := ln;
          if ln > 0 then
          begin
            if total + ln > Length(Buf) then
              SetLength(Buf, (total + ln) + ((total + ln) shr 3) + 256);
            Move(v[0], Buf[total], ln);
            Inc(total, ln);
          end;
        end;
      end;
    end;
  finally
    FEngCs.Leave;
  end;
end;

procedure TVdbBackendV3.BatchPutFlat(const Keys: array of QWord;
  var Buf: TBytes; const Offs, Lens: array of Integer;
  const HintPages: array of LongWord; const HintSlots: array of Integer);
var
  s: TWriteSet;
  i, oldIdx, ln, needLen: Integer;
  rec: TBatchRec;
  doNote: Boolean;
begin
  if Length(Keys) = 0 then Exit;
  RequireBatchWrite;
  s := OwnSet;
  if s = nil then
  begin
    for i := 0 to High(Keys) do
    begin
      ln := Lens[i];
      if ln > 0 then
        PutPtr(Keys[i], Pointer(@Buf[Offs[i]]), ln)
      else
        PutPtr(Keys[i], nil, 0);
    end;
    Exit;
  end;
  if s.FlatActive then MaterializeFlat(s);
  s.FastDml := True;
  if (Length(Keys) > 0) and CanStartFlat(s) then
  begin
    { SKILL25: saf toplu guncelleme. Cagiran tamponu (Buf) devralinir:
      kopyalama ve ikinci bir ValBuf tahsisi yok; degerler Buf icindeki
      Offs konumlarindan okunur. Buf cagiranda nil'lenir (sahiplik backend). }
    SetLength(s.FlatKeys, Length(Keys));
    SetLength(s.FlatValOff, Length(Keys));
    SetLength(s.FlatValLen, Length(Keys));
    SetLength(s.FlatHintPage, Length(Keys));
    SetLength(s.FlatHintSlot, Length(Keys));
    for i := 0 to High(Keys) do
    begin
      ln := Lens[i];
      s.FlatKeys[i] := Keys[i];
      s.FlatValLen[i] := ln;
      if ln > 0 then s.FlatValOff[i] := Offs[i]
      else s.FlatValOff[i] := 0;
      if i <= High(HintPages) then s.FlatHintPage[i] := HintPages[i]
      else s.FlatHintPage[i] := 0;
      if i <= High(HintSlots) then s.FlatHintSlot[i] := HintSlots[i]
      else s.FlatHintSlot[i] := -1;
    end;
    SetLength(s.FlatHintDir, 0);
    s.ValBuf := Buf;
    Buf := nil;
    s.ValLen := Length(s.ValBuf);
    s.FlatPut := True;
    s.FlatN := Length(Keys);
    s.FlatActive := True;
    s.FlatSet.Clear;
    s.FlatSet.AddIndices(Keys);
    s.FlatSetValid := True;
    s.FlatSetLazy := False;
    Exit;
  end;
  doNote := s.NeedBefore or (s.Savepoints.Count > 0);
  if s.Order.Capacity < s.Order.Count + Length(Keys) then
    s.Order.Capacity := s.Order.Count + Length(Keys);
  if s.Recs.Capacity < s.Recs.Count + Length(Keys) then
    s.Recs.Capacity := s.Recs.Count + Length(Keys);
  s.Map.EnsureCapacity(s.Map.Count + Length(Keys));
  needLen := s.ValLen;
  for i := 0 to High(Keys) do
    if Lens[i] > 0 then Inc(needLen, Lens[i]);
  if needLen > Length(s.ValBuf) then
    SetLength(s.ValBuf, needLen + (needLen shr 3) + 256);
  for i := 0 to High(Keys) do
  begin
    if doNote then
    begin
      NoteBefore(s, Keys[i]);
      JournalKey(s, Keys[i]);
    end;
    ln := Lens[i];
    rec.Present := True;
    rec.ValOff := s.ValLen;
    rec.ValLen := ln;
    if ln > 0 then
    begin
      if s.ValLen + ln > Length(s.ValBuf) then
        SetLength(s.ValBuf, (s.ValLen + ln) + ((s.ValLen + ln) shr 3) + 256);
      Move(Buf[Offs[i]], s.ValBuf[s.ValLen], ln);
      Inc(s.ValLen, ln);
    end;
    rec.Value := nil;
    if s.Map.TryGetValue(Keys[i], oldIdx) then
    begin
      rec.Idx := oldIdx;
      s.Recs[oldIdx] := rec;
    end
    else
    begin
      rec.Idx := s.Order.Count;
      s.Order.Add(Keys[i]);
      s.Recs.Add(rec);
      s.Map.Add(Keys[i], rec.Idx);
    end;
  end;
end;

function TVdbBackendV3.PatchIntRows(const Keys: array of QWord;
  const InPages: array of LongWord; const InSlots: array of Integer;
  PatchFn: TVdbRowPatchFunc; ColIdx: Integer; SetMode: Boolean; Op: Char;
  Operand: Int64; out AUpdated: Integer): Boolean;
var
  n, i, j, changed: Integer;
  s: TWriteSet;
  buf: TBytes;
  offs, lens: array of Integer;
  hintPages: array of LongWord;
  hintSlots: array of Integer;
  ok: Boolean;
begin
  Result := False;
  AUpdated := 0;
  n := Length(Keys);
  if n = 0 then Exit(True);
  RequireBatchWrite;
  EnsureEngineUsable;
  FEngCs.Enter;
  try
    s := OwnSet;
    if s = nil then Exit;
    if s.FlatActive then MaterializeFlat(s);
    if not CanStartFlat(s) then Exit;
    SetLength(offs, n);
    SetLength(lens, n);
    SetLength(hintPages, n);
    SetLength(hintSlots, n);
    for i := 0 to n - 1 do
    begin
      offs[i] := 0;
      lens[i] := -1;
      hintPages[i] := 0;
      hintSlots[i] := -1;
    end;
    { SKILL27 P2: on tahsis — cogu UPDATE satiri boy degistirmez; olcumlu
      ortalama ~48B/satir, 56B/satir + 1KB tek seferde yeterli. }
    SetLength(buf, n * 56 + 1024);
    FEng.BatchPatchGetFlat(Keys, InPages, InSlots, PatchFn, ColIdx, SetMode,
      Op, Operand, buf, offs, lens, hintPages, hintSlots, changed, ok);
    if not ok then Exit;
    if changed = 0 then
    begin
      AUpdated := 0;
      Result := True;
      Exit;
    end;
    SetLength(s.FlatKeys, changed);
    if changed = n then
    begin
      { Tum satirlar degisti: ara dizileri kopyalamadan dogrudan devral. }
      for i := 0 to n - 1 do
        s.FlatKeys[i] := Keys[i];
      s.FlatValOff := offs;
      s.FlatValLen := lens;
      s.FlatHintPage := hintPages;
      s.FlatHintSlot := hintSlots;
      offs := nil;
      lens := nil;
      hintPages := nil;
      hintSlots := nil;
    end
    else
    begin
      j := 0;
      for i := 0 to n - 1 do
        if lens[i] >= 0 then
        begin
          s.FlatKeys[j] := Keys[i];
          offs[j] := offs[i];
          lens[j] := lens[i];
          hintPages[j] := hintPages[i];
          hintSlots[j] := hintSlots[i];
          Inc(j);
        end;
      SetLength(offs, changed);
      SetLength(lens, changed);
      SetLength(hintPages, changed);
      SetLength(hintSlots, changed);
      s.FlatValOff := offs;
      s.FlatValLen := lens;
      s.FlatHintPage := hintPages;
      s.FlatHintSlot := hintSlots;
      offs := nil;
      lens := nil;
      hintPages := nil;
      hintSlots := nil;
    end;
    SetLength(s.FlatHintDir, 0);
    s.ValBuf := buf;
    buf := nil;
    s.ValLen := Length(s.ValBuf);
    s.FastDml := True;
    s.FlatPut := True;
    s.FlatN := changed;
    s.FlatActive := True;
    s.FlatSet.Clear;
    s.FlatSetValid := False;
    s.FlatSetLazy := False;
    AUpdated := changed;
    Result := True;
  finally
    FEngCs.Leave;
  end;
end;

procedure TVdbBackendV3.GetLocations(const Keys: array of QWord;
  out Pages: TLongWordArray; out Slots: TInt32Array);
var
  n: Integer;
begin
  n := Length(Keys);
  SetLength(Pages, n);
  SetLength(Slots, n);
  if n = 0 then Exit;
  EnsureEngineUsable;
  FEngCs.Enter;
  try
    FEng.BatchLocate(Keys, Pages, Slots);
  finally
    FEngCs.Leave;
  end;
end;

procedure TVdbBackendV3.GetLocationsDir(const Keys: array of QWord;
  out Pages: TLongWordArray; out Slots: TInt32Array;
  out Dirs: TLongWordArray);
var
  n: Integer;
begin
  n := Length(Keys);
  SetLength(Pages, n);
  SetLength(Slots, n);
  SetLength(Dirs, n);
  if n = 0 then Exit;
  EnsureEngineUsable;
  FEngCs.Enter;
  try
    FEng.BatchLocateDir(Keys, Pages, Slots, Dirs);
  finally
    FEngCs.Leave;
  end;
end;

function TVdbBackendV3.TakeInsertHints(out Keys: TQWordArray;
  out Pages: TLongWordArray; out Slots: TInt32Array;
  out Dirs: TLongWordArray): Boolean;
var
  curSid: Cardinal;
begin
  Result := False;
  Keys := nil;
  Pages := nil;
  Slots := nil;
  Dirs := nil;
  EnsureEngineUsable;
  curSid := VdbBackendSessionId;
  FHintCs.Enter;
  try
    if (not FHintValid) or (FHintSession <> curSid) then
    begin
      FHintValid := False;
      SetLength(FHintKeys, 0);
      SetLength(FHintPages, 0);
      SetLength(FHintSlots, 0);
      SetLength(FHintDirs, 0);
      Exit;
    end;
    FHintValid := False;
    if (Length(FHintKeys) = 0) or
       (Length(FHintPages) < Length(FHintKeys)) or
       (Length(FHintSlots) < Length(FHintKeys)) or
       (Length(FHintDirs) < Length(FHintKeys)) then
    begin
      SetLength(FHintKeys, 0);
      SetLength(FHintPages, 0);
      SetLength(FHintSlots, 0);
      SetLength(FHintDirs, 0);
      Exit;
    end;
    Keys := FHintKeys;
    Pages := FHintPages;
    Slots := FHintSlots;
    Dirs := FHintDirs;
    SetLength(FHintKeys, 0);
    SetLength(FHintPages, 0);
    SetLength(FHintSlots, 0);
    SetLength(FHintDirs, 0);
    Result := True;
  finally
    FHintCs.Leave;
  end;
end;

function TVdbBackendV3.SnapActive: Boolean;
var
  s: TWriteSet;
begin
  s := OwnSet;
  Result := (s <> nil) and s.SnapDirty;
end;

function TVdbBackendV3.SnapView(const S: TWriteSet; Key: QWord;
  out Present: Boolean; out Value: TBytes): Boolean;
{ Anahtarin StartGen anindaki hali motordan FARKLI mi? Farkliysa True doner
  ve Present/Value snapshot degerini tasir. Aksi halde False: motor degeri
  (guncel) dogrudur ve cagiran normal okuma yolunu kullanir.

  Uc durum:
   - hic post yok / en yeni post bile StartGen'den eski -> motor = snapshot
   - StartGen'den sonra post var, ondan once de post var -> o post
   - StartGen ilk post'tan once -> Base (o commit'ten onceki deger) }
var
  sr: TSnapRec;
  i: Integer;
begin
  Present := False;
  Value := nil;
  Result := False;
  if (S = nil) or (not S.SnapDirty) then Exit;
  FEngCs.Enter;
  try
    if (FUndo = nil) or (not FUndo.TryGetValue(Key, sr)) then Exit;
    i := High(sr.Posts);
    if i < 0 then Exit;
    if sr.Posts[i].Gen <= S.StartGen then Exit;   // motor = snapshot
    while (i >= 0) and (sr.Posts[i].Gen > S.StartGen) do Dec(i);
    if i >= 0 then
    begin
      Present := sr.Posts[i].Present;
      if Present then
        Value := Copy(sr.Posts[i].Value, 0, Length(sr.Posts[i].Value));
    end
    else
    begin
      Present := sr.BasePresent;
      if Present then
        Value := Copy(sr.BaseValue, 0, Length(sr.BaseValue));
    end;
    Result := True;
  finally
    FEngCs.Leave;
  end;
end;

procedure TVdbBackendV3.SnapBuild(const S: TWriteSet);
{ Tarama icin: snapshot'i motordan farkli olan anahtarlarin listesi.
  Cagiran FEngCs'i TUTUYOR olmali (tarama zaten kilit altinda). }
var
  pair: TPair<QWord, TSnapRec>;
  present: Boolean;
  v: TBytes;
  rec: TBatchRec;
begin
  { B-01: sahiplik cagiran TARAMADADIR. Tarama girisinde onceki baglam
    yedeklenip FSnapMap nil'e cekildigi icin burada serbest birakilan sey
    yalnizca bu cagrinin (varsa onceki) kendi haritasidir; dis taramanin
    haritasi savedSnap'tedir ve buraya hic gelmez. }
  FreeAndNil(FSnapMap);
  if (S = nil) or (not S.SnapDirty) then Exit;
  FSnapMap := TDictionary<QWord, TBatchRec>.Create;
  for pair in FUndo do
    if SnapView(S, pair.Key, present, v) then
    begin
      rec.Present := present;
      rec.Value := v;
      FSnapMap.AddOrSetValue(pair.Key, rec);
    end;
end;

procedure TVdbBackendV3.SnapCapture(const S: TWriteSet);
{ Commit ONCESI: uygulanacak anahtarlarin post-image'i ve (gerekiyorsa)
  commit oncesi motor degeri toplanir. FEng hala ESKI degeri tasir. }
var
  i: Integer;
  rec: TBatchRec;
  pend: TSnapPend;
  v: TBytes;
begin
  FPendSnap.Clear;
  for i := 0 to S.Order.Count - 1 do
  begin
    { P-36: rec dogrudan Recs[i]'den — Map aramasi yok.
      P-38: deger Rec.Value'da degil, S.ValBuf icindeki [ValOff..ValOff+ValLen]
      araliginda tutulur; snapshot'a gercek kopyasi alinir. }
    rec := S.Recs[i];
    pend.Key := S.Order[i];
    pend.Rec.Present := rec.Present;
    if rec.ValLen > 0 then
    begin
      SetLength(pend.Rec.Value, rec.ValLen);
      Move(S.ValBuf[rec.ValOff], pend.Rec.Value[0], rec.ValLen);
    end
    else
      pend.Rec.Value := nil;
    pend.BaseKnown := False;
    pend.Base.Present := False;
    pend.Base.Value := nil;
    if (FUndo = nil) or (not FUndo.ContainsKey(pend.Key)) then
    begin
      pend.BaseKnown := True;
      pend.Base.Present := FEng.TryGet(pend.Key, v);
      if pend.Base.Present then
        pend.Base.Value := Copy(v, 0, Length(v));
    end;
    FPendSnap.Add(pend);
  end;
end;

procedure TVdbBackendV3.SnapApplyPending;
{ Uygulama BASARILI olduktan sonra cagrilir (FCommitGen artmis durumda). }
var
  i, n: Integer;
  pend: TSnapPend;
  sr: TSnapRec;
  post: TSnapPost;
begin
  for i := 0 to FPendSnap.Count - 1 do
  begin
    pend := FPendSnap[i];
    if not FUndo.TryGetValue(pend.Key, sr) then
    begin
      sr.BaseGen := FCommitGen - 1;
      sr.BasePresent := pend.Base.Present;
      sr.BaseValue := pend.Base.Value;
      SetLength(sr.Posts, 0);
    end;
    post.Gen := FCommitGen;
    post.Present := pend.Rec.Present;
    post.Value := pend.Rec.Value;
    n := Length(sr.Posts);
    SetLength(sr.Posts, n + 1);
    sr.Posts[n] := post;
    FUndo.AddOrSetValue(pend.Key, sr);
  end;
  FPendSnap.Clear;
end;

function TVdbBackendV3.Get(Key: QWord; out Value: TBytes): Boolean;
var
  idx: Integer;
  pres: Boolean;
  s: TWriteSet;
  G0: QWord;
begin
  EnsureEngineUsable;
  FEngCs.Enter;
  try
    s := OwnSet;
    if (s <> nil) and s.FlatActive then MaterializeFlat(s);
    if (s <> nil) and s.Map.TryGetValue(Key, idx) then
    begin
      if s.Recs[idx].Present then
      begin
        if s.Recs[idx].ValLen > 0 then
        begin
          SetLength(Value, s.Recs[idx].ValLen);
          Move(s.ValBuf[s.Recs[idx].ValOff], Value[0], s.Recs[idx].ValLen);
        end
        else
          Value := nil;
        Exit(True);
      end;
      Value := nil;
      Exit(False);
    end;
    { v3.15: acik islemde BASKA oturum commit ettiyse kendi anlik goruntumuz
      gecerlidir; motor degeri okunmaz. }
    if (s <> nil) and s.SnapDirty and SnapView(s, Key, pres, Value) then
    begin
      { R-yeni: okuma kumesi — snapshot gozlemi. Deger motordan degil
        anlik goruntuden geldi; kapsam guvenle cozulemez -> global damga. }
      if s.Optimistic then G0 := FEng.Store.ReadGen else G0 := 0;
      RecordRead(s, Key, -1, G0);
      Exit(pres);
    end;
    { R-yeni: motor gozlemi (write-set acikken). Kendi yazimizi geri okuma
      yukaridaki Map-hit erken donuslerindedir ve IZLENMEZ.
      P1-1: global sayac OKUMADAN ONCE orneklenir (bkz. ObservePointRead). }
    if s <> nil then
    begin
      if s.Optimistic then G0 := FEng.Store.ReadGen else G0 := 0;
      Result := FEng.TryGet(Key, Value);
      ObservePointRead(s, Key, Value, Result, G0);
      Exit;
    end;
    Result := FEng.TryGet(Key, Value);
  finally
    FEngCs.Leave;
  end;
end;

function TVdbBackendV3.Delete(Key: QWord): Boolean;
var
  rec: TBatchRec;
  oldIdx: Integer;
  had: Boolean;
  oldVal: TBytes;
  s: TWriteSet;
begin
  RequireBatchWrite;
  s := OwnSet;
  if s <> nil then
  begin
    if s.FlatActive then MaterializeFlat(s);
    NoteBefore(s, Key);
    JournalKey(s, Key);
    rec.Present := False;
    rec.Value := nil;
    rec.ValOff := -1;
    rec.ValLen := 0;
    { P-38: Map yalnizca anahtar -> Recs indeksi saklar. }
    if s.Map.TryGetValue(Key, oldIdx) then
    begin
      had := s.Recs[oldIdx].Present;
      rec.Idx := oldIdx;
      s.Recs[oldIdx] := rec;
    end
    else
    begin
      had := FEng.Contains(Key);
      rec.Idx := s.Order.Count;
      s.Order.Add(Key);
      s.Recs.Add(rec);
      s.Map.Add(Key, rec.Idx);
    end;
    Exit(had);
  end;
  { v3.16: otomatik commit silme — tam kilit. }
  FEng.Store.AcquireWrite;
  try
  FEngCs.Enter;
  try
    { v3.1: etiket sayaci icin once eski deger (yalnizca silinen anahtar). }
    if FEng.TryGet(Key, oldVal) then
    begin
      Result := FEng.Delete(Key);
      if Length(oldVal) > 0 then
        TagAdd(TagOf(@oldVal[0], Length(oldVal)), -1);
      if Result then
        LogDel(Key, oldVal);
    end
    else
      Result := FEng.Delete(Key);
    if Result then
      FDirty := True;
  finally
    FEngCs.Leave;
  end;
  finally
    FEng.Store.ReleaseWrite;
  end;
end;

function TVdbBackendV3.Exists(Key: QWord): Boolean;
var
  s: TWriteSet;
  idx: Integer;
  tmp: TBytes;
  pres: Boolean;
  sid: Cardinal;
  G0: QWord;
begin
  EnsureEngineUsable;
  { P-22: write set onbellek — parti icindeki anahtarlari kilitsiz bul.
    R2-B-2: once isaretci, sonra SID okunur (yayin sirasinin tersi);
    ayni oturum kimliginin iki thread'de kullanilmasi desteklenmez. }
  s := FBatchSet;
  if (s <> nil) and (FBatchSetSid = VdbBackendSessionId) then
  begin
    if s.FlatActive and s.FlatPut and s.FlatSetValid then
    begin
      { SKILL26 P1: flat put anahtari materialize etmeden bulunur. }
      EnsureFlatSet(s);
      if s.FlatSet.TryGetValue(Key, idx) then Exit(True);
    end
    else
    begin
      if s.FlatActive then
      begin
        FEngCs.Enter;
        try
          if s.FlatActive then MaterializeFlat(s);
        finally
          FEngCs.Leave;
        end;
      end;
      if s.Map.TryGetValue(Key, idx) then Exit(s.Recs[idx].Present);
    end;
  end
  else
    s := nil;
  FEngCs.Enter;
  try
    if s = nil then
    begin
      s := nil;
      if FSets <> nil then
      begin
        sid := VdbBackendSessionId;
        FSets.TryGetValue(sid, s);
      end;
      if (s <> nil) and s.FlatActive then
      begin
        if s.FlatPut and s.FlatSetValid then
        begin
          EnsureFlatSet(s);
          if s.FlatSet.TryGetValue(Key, idx) then Exit(True);
        end
        else
          MaterializeFlat(s);
      end;
      if (s <> nil) and (not s.FlatActive) and s.Map.TryGetValue(Key, idx) then
        Exit(s.Recs[idx].Present);
    end;
    if (s <> nil) and s.FlatActive and s.SnapDirty then
      MaterializeFlat(s);
    { v3.15: snapshot gorunurlugu — Get ile ayni karar. }
    if (s <> nil) and s.SnapDirty then
    begin
      tmp := nil;
      if SnapView(s, Key, pres, tmp) then
      begin
        if s.Optimistic then G0 := FEng.Store.ReadGen else G0 := 0;
        RecordRead(s, Key, -1, G0);
        Exit(pres);
      end;
    end;
    { R-yeni: varlik okumasi da yazma kararini etkiler; motor gozlemi
      olarak izlenir (Map-hit erken donusleri izlenmez). Deger elimizde
      olmadigi icin tablo kapsami cozulemez -> global damga (P1-1). }
    if s <> nil then
    begin
      if s.Optimistic then G0 := FEng.Store.ReadGen else G0 := 0;
      RecordRead(s, Key, -1, G0);
    end;
    Result := FEng.Contains(Key);
  finally
    FEngCs.Leave;
  end;
end;

procedure TVdbBackendV3.ExistsMany(const Keys: array of QWord;
  var Flags: array of Boolean);
var
  s: TWriteSet;
  idx, lim, i: Integer;
  tmp: TBytes;
  pres: Boolean;
  G0: QWord;
  key: QWord;
  h1: LongWord;

  procedure RecordExists;
  var
    k: Integer;
  begin
    if s = nil then Exit;
    if not FEng.Store.TryReadGen(s.LastExistsGen) then
    begin
      s.LastExistsGenValid := False;
      s.LastExistsN := 0;
      SetLength(s.LastExistsHashes, 0);
      Exit;
    end;
    SetLength(s.LastExistsKeys, lim);
    SetLength(s.LastExistsFlags, lim);
    for k := 0 to lim - 1 do
    begin
      s.LastExistsKeys[k] := Keys[k];
      s.LastExistsFlags[k] := Flags[k];
    end;
    s.LastExistsN := lim;
    s.LastExistsGenValid := True;
  end;

begin
  EnsureEngineUsable;
  lim := Length(Keys);
  if Length(Flags) < lim then lim := Length(Flags);
  FEngCs.Enter;
  try
    s := OwnSet;
    if (s <> nil) and s.FlatActive and
       ((not s.FlatPut) or s.SnapDirty or (not s.FlatSetValid)) then
      MaterializeFlat(s);
    { SKILL29: toplu eklemede okuma gecmisi tasmis ve motor bosken (yaygin
      toplu INSERT) satir basina dallanma/RecordRead/Contains kalkar. }
    if (s <> nil) and s.FlatActive and s.FlatPut and (not s.SnapDirty) and
       (not s.Optimistic) and s.ReadOverflow then
    begin
      EnsureFlatSet(s);
      if Length(s.LastExistsHashes) <> lim then
        SetLength(s.LastExistsHashes, lim);
      if FEng.Count = 0 then
      begin
        for i := 0 to lim - 1 do
        begin
          Flags[i] := s.FlatSet.TryGetValueH(Keys[i], h1, idx);
          s.LastExistsHashes[i] := h1;
        end;
      end
      else
      begin
        for i := 0 to lim - 1 do
        begin
          Flags[i] := s.FlatSet.TryGetValueH(Keys[i], h1, idx);
          s.LastExistsHashes[i] := h1;
        end;
        FEng.FillContainsMissing(Keys, Flags, lim);
      end;
      RecordExists;
      Exit;
    end;
    if s <> nil then
      SetLength(s.LastExistsHashes, 0);
    for i := 0 to lim - 1 do
    begin
      key := Keys[i];
      if (s <> nil) and s.FlatActive and s.FlatPut then
      begin
        EnsureFlatSet(s);
        if s.FlatSet.TryGetValue(key, idx) then
        begin
          Flags[i] := True;
          Continue;
        end;
      end
      else if (s <> nil) and s.Map.TryGetValue(key, idx) then
      begin
        Flags[i] := s.Recs[idx].Present;
        Continue;
      end;
      if (s <> nil) and s.SnapDirty then
      begin
        tmp := nil;
        if SnapView(s, key, pres, tmp) then
        begin
          if s.Optimistic then G0 := FEng.Store.ReadGen else G0 := 0;
          RecordRead(s, key, -1, G0);
          Flags[i] := pres;
          Continue;
        end;
      end;
      if s <> nil then
      begin
        if s.Optimistic then G0 := FEng.Store.ReadGen else G0 := 0;
        RecordRead(s, key, -1, G0);
      end;
      Flags[i] := FEng.Contains(key);
    end;
    RecordExists;
  finally
    FEngCs.Leave;
  end;
end;

function TVdbBackendV3.Count: Integer;
begin
  EnsureEngineUsable;
  Result := EffectiveCount;
end;

{ ----------------------------------------------------------------- tarama }

procedure TVdbBackendV3.ScanCb(Key: QWord; const Value: TBytes);
begin
  { v3.9: yazma kumesi tarama basinda BIR kez cozuldu (FScanSet). ONCEDEN
    her satirda BatchIsMine + BatchMap cagriliyordu; ikisi de OwnSet
    uzerinden kilit + oturum sozlugu aramasi yapiyordu (satir basina 3). }
  if (FScanSet <> nil) and FScanSet.Map.ContainsKey(Key) then Exit;
  { v3.15: snapshot'ta motordan farkli olan anahtar motor tarafinda ATLANIR;
    dogru hali tarama sonunda eklenir. }
  if (FSnapMap <> nil) and FSnapMap.ContainsKey(Key) then Exit;
  if not PassFilter(Key, Value, FScanFilter) then Exit;
  { v3.1: her satirda SetLength(+1) YAPILMAZ (200k satirda O(n^2) kopya
    ve yeniden tahsis). Kapasite ikiye katlanir. }
  if FScanN >= FScanCap then
  begin
    if FScanCap < 256 then FScanCap := 256 else FScanCap := FScanCap * 2;
    SetLength(FScanKeys, FScanCap);
    SetLength(FScanVals, FScanCap);
  end;
  FScanKeys[FScanN] := Key;
  FScanVals[FScanN] := Value;
  Inc(FScanN);
end;

procedure TVdbBackendV3.ScanAll(out Keys: TQWordArray; out Vals: TValArray;
  TableFilter: Integer);
var
  pair: TPair<QWord, TBatchRec>;
  i: Integer;
  rec: TBatchRec;
  savedSnap: TDictionary<QWord, TBatchRec>;
  savedKeys: TQWordArray;
  savedVals: TValArray;
  savedN, savedCap, savedFilter: Integer;
  savedSet: TWriteSet;
  savedUnknown: Boolean;
begin
  EnsureEngineUsable;
  { v3.4: tarama tamponlari (FScanKeys/FScanN) BACKEND alanidir; ayni
    backend'i paylasan oturumlar ayni anda tararsa birbirini bozardi.
    Kilit tarama boyunca tutulur. v3.9: geri cagirim ayni is parcaciginda
    oldugu icin TVdbGate bunu ACIKCA yeniden giris sayar (derinlik 2);
    kritik bolumun kendisi yeniden girisli olmak zorunda degildir.
    B-01: kullanici geri cagirimi icinden alt sorgu calisirsa ic tarama
    ayni alanlari ezer. Bu yuzden onceki tarama baglami kilit ALTINDA
    kaydedilir, kendi baglamimiz kurulur, cikista geri yuklenir. Boylece
    ic tarama dis taramanin FSnapMap'ini serbest BIRAKMAZ (UAF yok). }
  FEngCs.Enter;
  try
    savedSnap := FSnapMap;
    FSnapMap := nil;
    savedKeys := FScanKeys;
    FScanKeys := nil;
    savedVals := FScanVals;
    FScanVals := nil;
    savedN := FScanN;
    FScanN := 0;
    savedCap := FScanCap;
    FScanCap := 0;
    savedFilter := FScanFilter;
    savedSet := FScanSet;
    FScanSet := nil;
    savedUnknown := FScanUnknownTag;
    FScanUnknownTag := False;

    FScanFilter := TableFilter;
    { v3.9: oturumun yazma kumesi tarama boyunca sabit (kilit zaten bizde). }
    FScanSet := OwnSet;
    if (FScanSet <> nil) and FScanSet.FlatActive then
      MaterializeFlat(FScanSet);
    { R-yeni: write-set acikken ilk taramanin nesli (satir basina maliyet
      yok). Izin verilen ikinci katman; PK disi WHERE penceresini kapatir. }
    RecordScan(FScanSet, TableFilter);
    { v3.15: snapshot gorunurlugu — motordan farkli anahtarlar bir kez
      hesaplanir (yalnizca baska oturum commit ettiyse). }
    SnapBuild(FScanSet);

    { Motor tarafi: kaplamada islem gormus anahtarlar atlanir. }
    FEng.ScanAll(ScanCb);

    { v3.15: snapshot tarafi: motorun atladigi anahtarlarin StartGen hali. }
    if FSnapMap <> nil then
    begin
      for pair in FSnapMap do
      begin
        if not pair.Value.Present then Continue;
        if (FScanSet <> nil) and FScanSet.Map.ContainsKey(pair.Key) then Continue;
        if not PassFilter(pair.Key, pair.Value.Value, TableFilter) then Continue;
        if FScanN >= FScanCap then
        begin
          if FScanCap < 256 then FScanCap := 256 else FScanCap := FScanCap * 2;
          SetLength(FScanKeys, FScanCap);
          SetLength(FScanVals, FScanCap);
        end;
        FScanKeys[FScanN] := pair.Key;
        FScanVals[FScanN] := Copy(pair.Value.Value, 0, Length(pair.Value.Value));
        Inc(FScanN);
      end;
      FreeAndNil(FSnapMap);
    end;

    { Kaplama tarafi: en guncel deger.
      P-38: Map Integer saklar; deger Recs[i] + ValBuf uzerinden okunur. }
    if FScanSet <> nil then
      for i := 0 to FScanSet.Order.Count - 1 do
      begin
        rec := FScanSet.Recs[i];
        if not rec.Present then Continue;
        if rec.ValLen > 0 then
        begin
          if not PassFilter(FScanSet.Order[i], @FScanSet.ValBuf[rec.ValOff],
            rec.ValLen, TableFilter) then Continue;
        end
        else if not PassFilter(FScanSet.Order[i], nil, 0, TableFilter) then Continue;
        if FScanN >= FScanCap then
        begin
          if FScanCap < 256 then FScanCap := 256 else FScanCap := FScanCap * 2;
          SetLength(FScanKeys, FScanCap);
          SetLength(FScanVals, FScanCap);
        end;
        FScanKeys[FScanN] := FScanSet.Order[i];
        if rec.ValLen > 0 then
        begin
          SetLength(FScanVals[FScanN], rec.ValLen);
          Move(FScanSet.ValBuf[rec.ValOff], FScanVals[FScanN][0], rec.ValLen);
        end
        else
          FScanVals[FScanN] := nil;
        Inc(FScanN);
      end;

    { P1-1: etiketi cozulemeyen satir gorulduyse tablo kapsami guvenilmez;
      kaynak tablo bilinmedigi icin GLOBAL esige yukselt. }
    if FScanUnknownTag then EscalateScanScope(FScanSet);

    SetLength(FScanKeys, FScanN);
    SetLength(FScanVals, FScanN);
    Keys := FScanKeys;
    Vals := FScanVals;
    FScanKeys := nil;
    FScanVals := nil;
    FScanN := 0;
    FScanCap := 0;
    FScanSet := nil;
  finally
    { B-01: yalnizca KENDI snapshot haritamizi serbest birak; dis taramanin
      haritasi savedSnap'te duruyor. Ardindan onceki baglami geri yukle. }
    FreeAndNil(FSnapMap);
    FScanKeys := savedKeys;
    FScanVals := savedVals;
    FScanN := savedN;
    FScanCap := savedCap;
    FScanFilter := savedFilter;
    FScanUnknownTag := savedUnknown;
    FScanSet := savedSet;
    FSnapMap := savedSnap;
    FEngCs.Leave;
  end;
end;

procedure TVdbBackendV3.AsOfCb(Key: QWord; const Value: TBytes);
begin
  if not PassFilter(Key, Value, FScanFilter) then Exit;
  if FScanN >= FScanCap then
  begin
    if FScanCap < 256 then FScanCap := 256 else FScanCap := FScanCap * 2;
    SetLength(FScanKeys, FScanCap);
    SetLength(FScanVals, FScanCap);
  end;
  FScanKeys[FScanN] := Key;
  FScanVals[FScanN] := Value;
  Inc(FScanN);
end;

{ Dosyayi bayt bayt kopyalar (hedef varsa silinir). }
procedure AsOfCopyFile(const Src, Dest: string);
var
  a, b: TFileStream;
begin
  if FileExists(Dest) then
    if not DeleteFile(Dest) then
      raise EVdbBackendV3.Create('AS OF: gecici dosya silinemedi: ' + Dest);
  a := TFileStream.Create(Src, fmOpenRead or fmShareDenyNone);
  try
    b := TFileStream.Create(Dest, fmCreate);
    try
      b.CopyFrom(a, 0);
      VDbFlushStream(b);
    finally
      b.Free;
    end;
  finally
    a.Free;
  end;
end;

function TVdbBackendV3.AsOfMaxSequence: Integer;
begin
  { WAL penceresindeki onaylanmis commit sayisi (son checkpoint'ten beri). }
  Result := FEng.Wal.CommitCount;
end;

function TVdbBackendV3.ScanAllAt(TableFilter, Sequence: Integer;
  out Keys: TQWordArray; out Vals: TValArray;
  out ActualSequence: Integer): Boolean;
var
  tmp, tmpWal, tmpIdx: string;
  total, n: Integer;
  eng: TVdbPageEngine;
begin
  Keys := nil;
  Vals := nil;
  ActualSequence := 0;
  Result := False;
  if FEng = nil then Exit;
  EnsureEngineUsable;

  { Taban = son checkpoint'teki dosya; WAL = tabandan beri commit edilmis
    sayfa imajlari. Ikisinin kopyasi uzerinde sinirli kurtarma, N anindaki
    TUTARLI goruntuyu verir. Canli dosyalar yalniz OKUNUR. }
  total := FEng.Wal.CommitCount;
  if total <= 0 then
  begin
    { Gecmis yok: cagiran (VDbExecutor) v2 ile ayni mesaji verir. }
    ActualSequence := -1;
    Exit(True);
  end;
  n := Sequence;
  if n < 0 then n := 0;
  if n > total then n := total;
  ActualSequence := n;

  tmp := FPath + '.asof' + IntToStr(GetProcessID) + '_' +
    IntToStr(InterlockedIncrement(GAsOfCounter));
  tmpWal := tmp + '.wal';
  tmpIdx := tmp + '.idx';
  if FileExists(tmpIdx) then DeleteFile(tmpIdx);
  eng := nil;
  try
    { Taban kopyasi deponun KENDI handle'i uzerinden yapilir: dosya tam
      aralik kilidiyle kilitlidir (VDbLockStream), baska bir handle'dan
      okuma Windows'ta sessizce 0 bayt dondurur. }
    FEng.Store.CopyBaseImageTo(tmp);
    if n > 0 then
      AsOfCopyFile(FPath + '.wal', tmpWal)
    else if FileExists(tmpWal) then
      DeleteFile(tmpWal);

    eng := NewEngine(tmp);
    eng.RecoverLimit := n;
    try
      eng.Open(False);
    except
      { Yarim acilmis gecici motor: dosya kilitlerini birak, dosyalar silinsin. }
      try
        eng.SimulateCrash;
      except
      end;
      eng.Free;
      eng := nil;
      raise;
    end;
    try
      { v3.9: FScan* alanlari BACKEND genelindedir ve ScanAll de ayni
        alanlari kullanir. ONCEDEN bu bolge kilitsizdi: ayni backend'de
        es zamanli ScanAllAt + ScanAll (ya da iki ScanAllAt) birbirinin
        tamponunu bozabiliyordu. Kilit yalniz tamponun kullanildigi
        bolgede tutulur; gecici motorun kurulumu/kapanisi disaridadir. }
      FEngCs.Enter;
      try
        FScanKeys := nil;
        FScanVals := nil;
        FScanN := 0;
        FScanCap := 0;
        FScanFilter := TableFilter;
        eng.ScanAll(AsOfCb);
        SetLength(FScanKeys, FScanN);
        SetLength(FScanVals, FScanN);
        Keys := FScanKeys;
        Vals := FScanVals;
        FScanKeys := nil;
        FScanVals := nil;
        FScanN := 0;
        FScanCap := 0;
        Result := True;
      finally
        FEngCs.Leave;
      end;
    finally
      try
        eng.Close;
      except
        { gecici dosya: kapanis hatasi sonucu bozmaz }
      end;
      eng.Free;
      eng := nil;
    end;
  finally
    if eng <> nil then
    begin
      try
        eng.SimulateCrash;
      except
      end;
      eng.Free;
    end;
    if FileExists(tmpWal) then DeleteFile(tmpWal);
    if FileExists(tmpIdx) then DeleteFile(tmpIdx);
    { v3.16: gecici motor da <db>.gen sayac dosyasi olusturur. }
    if FileExists(tmp + '.gen') then DeleteFile(tmp + '.gen');
    if FileExists(tmp) then DeleteFile(tmp);
  end;
end;

procedure TVdbBackendV3.StreamCbRaw(Key: QWord; Data: PByte; Len: Integer);
var
  tag: Integer;
begin
  if FStreamAbort then Exit;
  if BatchIsMine and BatchMap.ContainsKey(Key) then Exit;
  { v3.15: snapshot'ta motordan farkli anahtarlar motor tarafinda atlanir. }
  if (FSnapMap <> nil) and FSnapMap.ContainsKey(Key) then Exit;
  { PassFilter'in sifir-kopya esdegeri: satir etiketi degerin ILK baytlarindan
    cikar. P-38: FRowTag PByte aldigindan ara tampona kopyalama YOK. }
  if (FStreamFilter >= 0) and Assigned(FRowTag) then
  begin
    tag := FRowTag(Data, Len);
    if tag < 0 then FScanUnknownTag := True;
    if (tag >= 0) and (tag <> FStreamFilter) then Exit;
  end;
  if not FStreamCb(Key, Data, Len, FStreamUser) then
    FStreamAbort := True;
end;

function TVdbBackendV3.ScanRawIterAll(TableFilter: Integer;
  Cb: TVDbRawCb; User: Pointer): Boolean;
var
  pair: TPair<QWord, TBatchRec>;
  bs: TWriteSet;
  i, n: Integer;
  bkey: QWord;
  brec: TBatchRec;
  bptr: PByte;
  blen: Integer;
  savedCb: TVDbRawCb;
  savedUser: Pointer;
  savedAbort: Boolean;
  savedFilter: Integer;
  savedUnknown: Boolean;
  savedSnap: TDictionary<QWord, TBatchRec>;
begin
  EnsureEngineUsable;
  { v3.1: sonuc kumesi ARTIK BIRIKTIRILMEZ; satirlar dogrudan geri cagirima
    akitilir ve sayfa ici hucre KOPYALANMAZ. Eski yol her satirda iki dinamik
    diziyi SetLength(+1) ile buyutuyor (200k satirda O(n^2) kopya + 200k
    yeniden tahsis), ayrica satir basina deger icin bir TBytes ayiriyordu.
    Gorunurluk/eleme kurallari AYNI: once motor (kaplamada islem gormus
    anahtarlar atlanir), sonra kaplama. }
  { v3.4: akitma durumu BACKEND alanidir; ayni backend'i paylasan oturumlar
    ayni anda tararsa birbirini bozardi -> tarama boyunca kilit. }
  FEngCs.Enter;
  try
    { B-01: onceki tarama baglami yalniz kilit ALTINDA kaydedilir (kilit
      disi yarisi yok) ve cikista geri yuklenir; ic tarama dis taramanin
      geri cagirimini/haritasini ezmez. }
    savedCb := FStreamCb;
    savedUser := FStreamUser;
    savedAbort := FStreamAbort;
    savedFilter := FStreamFilter;
    savedUnknown := FScanUnknownTag;
    FScanUnknownTag := False;
    savedSnap := FSnapMap;
    FSnapMap := nil;
    FStreamCb := Cb;
    FStreamUser := User;
    FStreamAbort := False;
    FStreamFilter := TableFilter;
    if Length(FStreamTagBuf) < 8 then SetLength(FStreamTagBuf, 8);
    { R-yeni: tarama nesli (ikinci katman). }
    bs := OwnSet;
    if (bs <> nil) and bs.FlatActive then MaterializeFlat(bs);
    RecordScan(bs, TableFilter);
    SnapBuild(bs);
    FEng.ScanAllRaw(StreamCbRaw);
    if FStreamAbort then Exit(False);

    { v3.15: snapshot tarafi: motorun atladigi anahtarlarin StartGen hali. }
    if FSnapMap <> nil then
      for pair in FSnapMap do
      begin
        if not pair.Value.Present then Continue;
        if BatchIsMine and BatchMap.ContainsKey(pair.Key) then Continue;
        if not PassFilter(pair.Key, pair.Value.Value, TableFilter) then Continue;
        n := Length(pair.Value.Value);
        if n > 0 then
        begin
          if not Cb(pair.Key, @pair.Value.Value[0], n, User) then Exit(False);
        end
        else if not Cb(pair.Key, nil, 0, User) then Exit(False);
      end;

    if BatchOpen then
    begin
      { P-38: Map Integer saklar; deger ValBuf'tan pointer ile okunur. }
      bs := OwnSet;
      if bs <> nil then
        for i := 0 to bs.Order.Count - 1 do
        begin
          bkey := bs.Order[i];
          brec := bs.Recs[i];
          if not brec.Present then Continue;
          blen := brec.ValLen;
          if blen > 0 then
            bptr := @bs.ValBuf[brec.ValOff]
          else
            bptr := nil;
          if not PassFilter(bkey, bptr, blen, TableFilter) then Continue;
          if not Cb(bkey, bptr, blen, User) then Exit(False);
        end;
    end;
    Result := True;
  finally
    { B-01: kendi haritamizi serbest birak, onceki baglami geri yukle.
      Exit(False) yollari da buradan gecer; kilit dengesi korunur. }
    FreeAndNil(FSnapMap);
    { P1-1: etiketi cozulemeyen satir gorulduyse kapsamli tarama damgasi
      yetersiz; GLOBAL esige yukselt (erken cikis yollari dahil). }
    if FScanUnknownTag then EscalateScanScope(OwnSet);
    FScanUnknownTag := savedUnknown;
    FStreamCb := savedCb;
    FStreamUser := savedUser;
    FStreamAbort := savedAbort;
    FStreamFilter := savedFilter;
    FSnapMap := savedSnap;
    FEngCs.Leave;
  end;
end;

{ ------------------------------------------------- v3.3: sayfa zone map }

function TVdbBackendV3.StreamCbRawPaged(Key: QWord; Data: PByte;
  Len: Integer; PageNo: LongWord): Boolean;
var
  tag: Integer;
begin
  if FStreamAbort then Exit(False);
  if BatchIsMine and BatchMap.ContainsKey(Key) then Exit(True);
  if (FStreamFilter >= 0) and Assigned(FRowTag) then
  begin
    { P-38: FRowTag PByte aldigindan ara tampona kopyalama YOK. }
    tag := FRowTag(Data, Len);
    if tag < 0 then FScanUnknownTag := True;
    if (tag >= 0) and (tag <> FStreamFilter) then Exit(True);
  end;
  if not FStreamPageCb(Key, Data, Len, PageNo, FStreamPageUser) then
  begin
    FStreamAbort := True;
    Exit(False);
  end;
  Result := True;
end;

function TVdbBackendV3.ScanRawIterAllPaged(TableFilter: Integer;
  Skip: PByte; SkipCount: Integer;
  Cb: TVDbRawPageCb; User: Pointer): Boolean;
var
  savedCb: TVDbRawPageCb;
  savedUser: Pointer;
  savedAbort: Boolean;
  savedFilter: Integer;
  savedUnknown: Boolean;
begin
  EnsureEngineUsable;
  { Toplu yazim acikken bekleyen kayitlarin sayfasi YOKTUR ve harita da
    guvenilmez; cagiran tam taramaya duser. }
  if BatchOpen then Exit(False);
  FEngCs.Enter;
  try
    { R-yeni: tarama nesli (ikinci katman). BatchOpen yukarida elendigi
      icin pratikte S = nil; yine de tek noktadan kaydedilir. }
    savedUnknown := FScanUnknownTag;
    FScanUnknownTag := False;
    RecordScan(OwnSet, TableFilter);
    { B-01: yalniz kilit ALTINDA yaz; onceki baglami kaydet, cikista geri
      yukle. Ic tarama dis taramanin geri cagirimini/abort bayragini ezmez. }
    savedCb := FStreamPageCb;
    savedUser := FStreamPageUser;
    savedAbort := FStreamAbort;
    savedFilter := FStreamFilter;
    FStreamPageCb := Cb;
    FStreamPageUser := User;
    FStreamAbort := False;
    FStreamFilter := TableFilter;
    if Length(FStreamTagBuf) < 8 then SetLength(FStreamTagBuf, 8);
    FEng.ScanAllRawPaged(StreamCbRawPaged, Skip, SkipCount);
    Result := not FStreamAbort;
  finally
    if FScanUnknownTag then EscalateScanScope(OwnSet);
    FScanUnknownTag := savedUnknown;
    FStreamPageCb := savedCb;
    FStreamPageUser := savedUser;
    FStreamAbort := savedAbort;
    FStreamFilter := savedFilter;
    FEngCs.Leave;
  end;
end;

function TVdbBackendV3.DataStamp: QWord;
begin
  if FEng = nil then Exit(0);
  { v3.3: motorun ICERIK damgasi. Her motor ornegi essiz taban alir; damga
    yalnizca veri degistiren commit'te ilerler (salt-okunur islem commit'i
    haritayi bosa cikarmaz). }
  Result := FEng.DataStamp;
end;

{ ------------------------------------------------- v3.1: etiket sayaci }

function TVdbBackendV3.TagOf(Data: PByte; Len: Integer): Integer;
{ Satir etiketi = degerin ilk baytlari (FRowTag). Sema kaydi -1 doner.
  P-38: FRowTag PByte aldigindan ara tampona kopyalama YOK — dogrudan
  deger baytlari isaret edilir (satir basina 16 baytlik kopya kalkar). }
begin
  if not Assigned(FRowTag) then Exit(-1);
  if (Data = nil) or (Len <= 0) then Exit(-1);
  Result := FRowTag(Data, Len);
end;

procedure TVdbBackendV3.TagAdd(Tag: Integer; Delta: Int64);
var
  cur: Int64;
begin
  if Delta = 0 then Exit;
  { Sayac henuz kurulmadiysa yazma yolu haritayi KIRLETMEZ. }
  if not FTagCountsValid then Exit;
  if BatchOpen and (not FInApply) then
  begin
    if not BatchTagDelta.TryGetValue(Tag, cur) then cur := 0;
    BatchTagDelta.AddOrSetValue(Tag, cur + Delta);
    Exit;
  end;
  if FInApply then
  begin
    { P-69: ayni etiket ust uste gelirse sozluge HIC dokunulmaz —
      kosucu sayacinda birikir. Farkli etiket onceki kosucuyu bosaltir
      (iki sozluk islemi; eski yolla ayni). FlushTagRun apply sonunda
      cagrilir (CommitBatch'in finally blogu). }
    if FApplyTagRunOn and (Tag = FApplyTagRun) then
    begin
      FApplyTagRunCnt := FApplyTagRunCnt + Delta;
      Exit;
    end;
    FlushTagRun;
    FApplyTagRun := Tag;
    FApplyTagRunCnt := Delta;
    FApplyTagRunOn := True;
    Exit;
  end;
  if not FTagCounts.TryGetValue(Tag, cur) then cur := 0;
  cur := cur + Delta;
  if cur <= 0 then FTagCounts.Remove(Tag)
  else FTagCounts.AddOrSetValue(Tag, cur);
end;

procedure TVdbBackendV3.FlushTagRun;
var
  cur: Int64;
begin
  if not FApplyTagRunOn then Exit;
  FApplyTagRunOn := False;
  { Sayac gecersizse TagAdd kosucuyu doldurmamistir; temiz durum. }
  if not FTagCountsValid then Exit;
  if not FTagCounts.TryGetValue(FApplyTagRun, cur) then cur := 0;
  cur := cur + FApplyTagRunCnt;
  if cur <= 0 then FTagCounts.Remove(FApplyTagRun)
  else FTagCounts.AddOrSetValue(FApplyTagRun, cur);
  FApplyTagRun := 0;
  FApplyTagRunCnt := 0;
end;

procedure TVdbBackendV3.TagBuildCb(Key: QWord; Data: PByte; Len: Integer);
var
  tag: Integer;
  cur: Int64;
begin
  tag := TagOf(Data, Len);
  if not FTagCounts.TryGetValue(tag, cur) then cur := 0;
  FTagCounts.AddOrSetValue(tag, cur + 1);
end;

procedure TVdbBackendV3.NoteTagCountsBase;
begin
  if (FEng = nil) then Exit;
  FTagCountsDurableLsn := FEng.Store.DurableLsn;
  FTagCountsOwnLsn := FEng.Store.LSN;
end;

procedure TVdbBackendV3.RebuildTagCounts;
{ Sayaci motorun GERCEK iceriginden yeniden kurar. Kalici bir kayit yoktur;
  bu yuzden cokme/bayatlik kaynakli yanlis sayim mumkun degildir. Pahali
  (tam tarama); yalnizca .idx ozeti yoksa/guvenilmezse cagrilir. }
begin
  FTagCounts.Clear;
  FTagCountsValid := False;
  if FEng = nil then Exit;
  if not Assigned(FRowTag) then Exit;
  FEng.ScanAllRaw(TagBuildCb);
  FTagCountsValid := True;
  NoteTagCountsBase;
end;

function TVdbBackendV3.LoadTagCountsFromIdx: Boolean;
{ `.idx` ozeti dizinle AYNI LSN'de yazildi; idx taze ise ozet de tutarlidir.
  Bos ozet yalnizca bos veritabaninda guvenilirdir (bkz. IdxTagsValid). }
var
  tags: TVdbIdxTagArray;
  i: Integer;
begin
  Result := False;
  FTagCounts.Clear;
  FTagCountsValid := False;
  if (FEng = nil) or (not Assigned(FRowTag)) then Exit;
  if not FEng.IdxTagsValid then Exit;
  tags := FEng.IdxTags;
  for i := 0 to High(tags) do
    if tags[i].Count > 0 then
      FTagCounts.AddOrSetValue(tags[i].Tag, tags[i].Count);
  FTagCountsValid := True;
  Result := True;
  NoteTagCountsBase;
end;

procedure TVdbBackendV3.GetTagSummary(out Tags: TVdbIdxTagArray);
var
  pair: TPair<Integer, Int64>;
  n: Integer;
begin
  SetLength(Tags, 0);
  if not FTagCountsValid then Exit;   // guvenilmez ozet YAZILMAZ
  SetLength(Tags, FTagCounts.Count);
  n := 0;
  for pair in FTagCounts do
  begin
    if pair.Value <= 0 then Continue;
    Tags[n].Tag := pair.Key;
    Tags[n].Count := pair.Value;
    Inc(n);
  end;
  SetLength(Tags, n);
end;

procedure TVdbBackendV3.MergeTagDeltas;
var
  pair: TPair<Integer, Int64>;
  cur: Int64;
begin
  if (BatchTagDelta = nil) or (BatchTagDelta.Count = 0) then Exit;
  if not FTagCountsValid then
  begin
    BatchTagDelta.Clear;
    Exit;
  end;
  for pair in BatchTagDelta do
  begin
    if not FTagCounts.TryGetValue(pair.Key, cur) then cur := 0;
    cur := cur + pair.Value;
    if cur <= 0 then FTagCounts.Remove(pair.Key)
    else FTagCounts.AddOrSetValue(pair.Key, cur);
  end;
  BatchTagDelta.Clear;
end;

function TVdbBackendV3.CountTable(TableFilter: Integer): Int64;
var
  cur: Int64;
begin
  EnsureEngineUsable;
  Result := -1;
  { Acik kaplama varsa bekleyen degisiklikler sayaca YANSIMAZ; cagiran
    (yurutucu) bu durumda tam tarama yapar. }
  if BatchIsMine then Exit;
  FEngCs.Enter;
  try
    if TableFilter < 0 then Exit(FEng.Count);
    if not Assigned(FRowTag) then Exit;
    { Sayac .idx ozetinden geldiyse burada tarama YOK; yoksa bir kez kurulur. }
    if not FTagCountsValid then
      RebuildTagCounts;
    if not FTagCountsValid then Exit;
    { SKILL9 (Fix 9b): sayac OTURUM YERELDIR. Tabani degistiyse (baska bir
      oturum commit etti ya da gorunum ilerledi) sessiz yanlis sayim yerine
      -1 don ve yurutucuye DOGRULAMALI tam tarama yaptir. }
    if (FEng.Store.DurableLsn <> FTagCountsDurableLsn) or
       (FEng.Store.LSN <> FTagCountsOwnLsn) then Exit;
    if FTagCounts.TryGetValue(TableFilter, cur) then Result := cur
    else Result := 0;
  finally
    FEngCs.Leave;
  end;
end;

{ ------------------------------------------------------------------ islem }

procedure TVdbBackendV3.BeginBatch;
var
  s: TWriteSet;
  sid: Cardinal;
  gotSer: Boolean;
  gotReserve: Boolean;
begin
  RequireWritable;
  sid := VdbBackendSessionId;
  FEng.Store.NoteEv('bb:giris');
  { SKILL9 (Fix 9d/9o) - YAZARLAR SAYFA DUZEYINDE SERILESTIRILIR.
    Olculen kayip (60 s coklu yazici): yazici 124181 INSERT bildirdi,
    yeniden acilista 123462 satir vardi -> 719 ONAYLI SATIR SESSIZCE
    KAYBOLDU. Anahtar cakismasi yoktu; kayip SAYFA duzeyindeydi (iki
    oturum ayni sayfayi farkli tabanlardan yazdi).
    Fix 9d rezervasyonu BEGIN'de BLOKLAYARAK aliyordu; bu, ayni surecte
    iki yazilabilir backend acan mesru kullanimi (ve serializable_tx
    kapisini) kirdi: ikinci BEGIN 30 sn bekleyip 'mesgul' hatasi veriyordu.
    Fix 9o: rezervasyon BEGIN'de BEKLEMEDEN denenir. Alinirsa islem
    boyunca tutulur (eski seri yol aynen korunur). Alinamazsa islem
    rezervasyonsuz acilir; yazimlar zaten bellekte birikir (Asil sayfa
    yazimi ApplyBatch'te, COMMIT icinde olur). Rezervasyon COMMIT aninda
    BLOKLAYARAK alinir ve alinir alinmaz `.gen` nesli degistiyse depo
    TAM tazeleme yapar (AcquireWriteHold -> RefreshUnderExclusive ->
    StoreRefreshed). Boylece ApplyBatch daima en guncel tabandan kurulur.
    Iyimser mod (before-image + ertelenmis tazeleme) ARTIK KULLANILMAZ. }
  gotReserve := FEng.Store.TryAcquireWriteHold;
  try
  FEngCs.Enter;
  try
    { SKILL9 (Fix 9h): tazeleme, yazma rezervasyonu ALINDIYSA islem basinda
      yapilir; rezervasyon tutuldugu icin commit'e kadar gecerlidir.
      P2-RACE: tazeleme FEngCs kapisi ALTINDA yapilir; ayni backend'i
      paylasan baska bir thread'in commit/WAL erisimiyle FWal.FStream
      konumu yarisamaz (olculen: EReadError / VFW1 sihirli sayi). }
    if gotReserve and FEng.Store.HoldRefreshed then
      if FEng.RefreshForeign then
      begin
        { SKILL31 §1: yabanci commit'ler motora alindi; oturum ici etiket
          sayaci artik bu gorunumu yansitmiyor. Kendi commit'imiz sonunda
          NoteTagCountsBase ile bayat sayaci guncel sanmasin. }
        FTagCountsValid := False;
        if BatchTagDelta <> nil then BatchTagDelta.Clear;
      end;
    if FSets.TryGetValue(sid, s) then
    begin
      { F-45: islem zaten aciksa SET TRANSACTION yok sayilir; bekleyen
        bayrak bir sonraki BEGIN'i yanlislikla etkilemesin diye silinir. }
      FPendingSerializable.Remove(sid);
      { Bu cagri icin alinan fazladan rezervasyon derinligi birakilir;
        acik kumenin kendi rezervasyonu korunur. }
      if gotReserve then
      begin
        FEng.Store.ReleaseWriteHold;
        gotReserve := False;
      end;
      Exit;
    end;
    s := AcquireSet(sid);
    s.StartGen := FCommitGen;
    { F-45 (SKILL6 01): SERIALIZABLE bayragi OTURUM bazli bekleyen
      kayittan bu YAZMA KUMESINE kopyalanir ve kayit silinir. Boylece
      ayni backend'i paylasan baska bir baglanti SET TRANSACTION
      SERIALIZABLE yaptiginda bu islem etkilenmez. }
    s.Serializable := False;
    if FPendingSerializable.TryGetValue(sid, gotSer) then
    begin
      s.Serializable := gotSer;
      FPendingSerializable.Remove(sid);
    end;
    { F-42: SERIALIZABLE dogrulamasi icin CANLI store nesli de saklanir.
      FCommitGen yalnizca bu surec/sunucudaki commit'leri sayar; `.gen`
      sayaci baska surecin commit'ini de gorur. }
    s.StartStoreGenOk := FEng.Store.TryReadGen(s.StartStoreGen);
    { SKILL9 (Fix 9o): rezervasyon BEGIN'de alinabildiyse islem boyunca
      bizde kalir; alinamadiysa COMMIT aninda bloklayarak alinir. Iyimser
      mod KULLANILMAZ. SKILL29: rezervasyon BEGIN'de alinamadiysa (baska
      yazar etkin) bu kume icin before-image ZORUNLUDUR; aksi halde baska
      surecin ayni PK'yi commit etmesi COMMIT'te gorulmez ve sessizce
      ezilir (olculen: ayni PK yarisinda 4/4 basarili, tek satir). }
    s.Optimistic := False;
    s.NeedBefore := not gotReserve;
    s.Reserved := gotReserve;
    FSets.AddOrSetValue(sid, s);
    { P-22: onbellek - sonraki OwnSet/GetBatchOpen cagrilari kilitsiz.
      R2-B-2 yayin sirasi: once SID, sonra isaretci (isaretci en son).
      Boylece kilitsiz okuyucu isaretciyi gordugunde SID de hazirdir. }
    FBatchSetSid := sid;
    FBatchSet := s;
  finally
    FEngCs.Leave;
  end;
  except
    { Yazma kumesi kurulamadiysa rezervasyon SIZMAZ. }
    if gotReserve then FEng.Store.ReleaseWriteHold;
    raise;
  end;
end;

procedure TVdbBackendV3.CommitBatch;
var
  s: TWriteSet;
  i: Integer;
  fpair: TPair<Cardinal, TWriteSet>;
  syncLsn: LongWord;
  { C-6: commit yolunda yakalanan istisna; kilitler birakilip durabilite
    beklendikten SONRA yeniden yukseltilir. }
  pendExc, tmpExc: TObject;
  msg: string;
  recErr: string;
  { F-45: SERIALIZABLE nesil okumasi (okunamazsa konservatif reddet). }
  serGenNow: QWord;
  serGenOk: Boolean;
  { SKILL9 (Fix 9u): commit kaydi WAL'e yazildi VE fsync tamamlandi mi?
    Yalnizca bu bayrak True iken "durabil commit sonrasi istisna" ifadeyi
    DUSURMEZ; fsync'in kendisi basarisizsa (bayrak False) hata yukari
    cikmaya devam eder. }
  durableOk: Boolean;
  { SKILL9 (Fix 9bg, OLCULEN ACLIK KOK NEDENI): FEngCs.Enter ile onun
    Leave'i arasina giren `AcquireDataWrite` istisna atarsa (30 s tam kilit
    zaman asimi) satir 4371'deki try'ye hic girilmez; Leave CALISMAZ.
    Kapi (ve dolayisiyla okuma derinligi + paylasimli kilit) sonsuza kadar
    acik kalir; sonraki her islem reentry olur ve yazici 211 s ac kalir.
    Bu bayrak, hangi istisna yolundan cikilirsa cikilsin kapiyi birakir. }
  engcsHeld: Boolean;
  { SKILL9 (Fix 9bm, TESHIS): basarisiz commit uygulanmis satirlari gorunumde
    birakiyor mu? ApplyBatch calisti mi, commit tamamlandi mi; thrown yol
    finally'de olculur. }
  applied: Boolean;
  commitOk: Boolean;
  { SKILL11: commit yolunda rezervasyon BU cagrida mi alindi (ya da
    BeginBatch'ten mi devralindi)? Yalniz gercekten tutuluyorsa birakilir;
    alim istisna ile bittiyse ReleaseWriteHold cagrilmaz (baska oturumun
    rezervasyonunu dusurmemek icin). }
  holdHeld: Boolean;
  { SKILL11A: basarisiz commit temizliginin yerel durumu. `cleanupSet`
    FSets'ten cikarilan kume; `cleanupEntered` temizlik kilidinin BU cagrida
    alinip alinmadigi; `cleanupKeep` havuzda tutulup tutulmadigi;
    `cleanupDone` temizligin tamamlandigi; `cleanupErr` temizlik hatasi. }
  cleanupSet: TWriteSet;
  cleanupN: Integer;
  cleanupEntered: Boolean;
  cleanupKeep: Boolean;
  cleanupDone: Boolean;
  cleanupErr: string;
begin
  FHintCs.Enter;
  try
    FHintValid := False;
    SetLength(FHintKeys, 0);
    SetLength(FHintPages, 0);
    SetLength(FHintSlots, 0);
    SetLength(FHintDirs, 0);
  finally
    FHintCs.Leave;
  end;
  RequireWritable;
  s := OwnSet;
  if s = nil then
    Exit;
  syncLsn := 0;
  pendExc := nil;
  recErr := '';
  durableOk := False;
  engcsHeld := False;
  applied := False;
  commitOk := False;
  holdHeld := s.Reserved;
  { SKILL11A: temizlik yerelleri MUTLAKA sifirlanir; aksi halde basarili
    commit yolunda cop isaretci `if cleanupSet <> nil` kontrolunden gecer. }
  cleanupSet := nil;
  cleanupN := 0;
  cleanupEntered := False;
  cleanupKeep := False;
  cleanupDone := False;
  cleanupErr := '';
  { SKILL9 (Fix 9d/9o): rezervasyon BEGIN'de alinamadiysa (baska oturum
    acik islem tutuyordu) COMMIT aninda BLOKLAYARAK alinir. Kilit sirasi
    BeginBatch ile ayni (once rezervasyon, sonra FEngCs) -- kilitlenme yok.
    Rezervasyon alinir alinmaz `.gen` nesli degistiyse depo KENDI KENDINI
    TAM tazeler (RefreshUnderExclusive -> StoreRefreshed); boylece
    ApplyBatch en guncel tabandan kurulur ve sayfa duzeyinde kayip olmaz.
    SKILL11: blok ARTIK asagidaki try'nin ICINDE. Onceden try'nin disindaydi;
    rezervasyon alinamazsa CommitBatch hicbir temizlik yapmadan cikiyor,
    yazma kumesi FSets'te + FBatchSet'te YAYINDA kaliyordu. Cagiran
    AbortBatch'i cagirmayi atlarsa (veya o da kapi girisinde kilit
    catismasina takilirsa) sonraki ifadeler bu kume icinde calisir; basarisiz
    ifadenin satiri gorunumde kalir ve ayni PK ile yeniden INSERT
    'duplicate PK' alir (olculdu: s11x). Basarisiz COMMIT kume birakmaz. }
  try
  if not s.Reserved then
  begin
    FEng.Store.Trace('cm:hold');
    VDbSyncProbe('cm:hold-bekliyor');
    if not FEng.Store.TryAcquireWriteHold then
    begin
      FEng.Store.NoteEv('cm:hold-blok');
      FEng.Store.AcquireWriteHold;
    end;
    VDbSyncProbe('cm:hold-alindi');
    s.Reserved := True;
    holdHeld := True;
  end;
  VDbSyncProbe('cm:engcs-bekliyor');
  FEngCs.Enter;
  engcsHeld := True;
  VDbSyncProbe('cm:engcs-alindi');
  FEng.Store.NoteEv('cm:enter');
  { R2-C-2: yeni commit denemesi onceki teshis metnini temizler. FEngCs
    altinda yazilir; GetLastCommitProblem de ayni kilit altinda okur. }
  FLastCommitProblem := '';
  { v3.18: VERI kilidi YALNIZ bu pencerede (uygulama + motor commit).
    Islem boyunca tutulan sey yalniz YAZAR REZERVASYONUDUR; bu yuzden
    uzun bir islem okuyuculari bloklamaz (olculdu: 2 sn'lik islem
    sirasinda 20 okuma, en yuksek gecikme tek haneli ms). }
  FEng.Store.AcquireDataWrite;
  FEng.Store.NoteEv('cm:dw');
  FEng.Store.Trace('commit:body');
  try
    { SKILL9 (Fix 9h/9o): tazeleme, rezervasyon alinmasiyla BIRLIKTE olur.
      BeginBatch'te rezervasyon alindiysa (Fix 9h) tazeleme orada yapildi ve
      rezervasyon islem boyunca tutuldu. Rezervasyon ancak COMMIT'te alindiysa
      tazelemeyi `AcquireWriteHold` yapar: `.gen` nesli degistiyse
      RefreshUnderExclusive -> StoreRefreshed TAM tazeleme calisir. Her iki
      durumda da ApplyBatch en guncel tabandan kurulur; bayat imaj diske
      yazilmaz. }
    if Assigned(FBeforeCommit) then
      FBeforeCommit;        // kisit denetimi: hata firlatirsa kaplama durur
    { v3.18 dilim 6: iyimser modda surec ICI baska bir kume commit ettiyse
      before-image'lar baska bir yazimdan SONRA yakalanmis olabilir; temkinli
      davran ve cakisma bildir (sessiz ezme yerine acik hata). }
    if s.Optimistic and (FCommitGen <> s.StartGen) then
      raise EVdbBackendV3.Create(
        'yazma cakismasi: islem surerken ayni oturumda baska bir yazma ' +
        'kumesi commit etti; islem yeniden denenmeli');
    { v3.4: cakisma denetimi UYGULAMADAN ONCE yapilir: yarim uygulama yok. }
    VerifyNoConflict(s);
    { F-45 (SKILL6 01): SERIALIZABLE. Yalniz BU yazma kumesi SERIALIZABLE
      sectiyse denetlenir; ayni backend'i paylasan baska baglantinin
      izolasyon ayari bu karari ETKILEMEZ. Bu islem basladigindan beri
      BASKA bir islem commit ettiyse (ayni surecte FCommitGen, baska surecte
      canli `.gen` sayaci degisti) commit REDDEDILIR: 40001, islem yeniden
      denenmeli. REPEATABLE READ'de bu denetim YOKTUR (bugunku davranis
      aynen kalir). Kontrol VerifyNoConflict'TAN SONRA ve ApplyBatch'TEN
      ONCE: hicbir satir uygulanmamis olur (yarim commit yok).
      Nesil BASLANGICTA okunamadiysa (StartStoreGenOk=False) veya commit
      aninda okunamiyorsa "degismedi" VARSAYILMAZ: konservatif olarak
      reddedilir; boylece dogrulanamayan bir nesil sessizce gecmez. }
    if s.Serializable then
    begin
      serGenOk := FEng.Store.TryReadGen(serGenNow);
      if (not s.StartStoreGenOk) or (not serGenOk) or
         (FCommitGen <> s.StartGen) or (serGenNow <> s.StartStoreGen) then
        raise EVDbException.Create(ecSerializationFailure,
          'seri hale getirme hatasi (40001): islem basladiktan sonra baska ' +
          'bir islem commit etti; islem yeniden denenmeli');
    end;
    { v3.6: yabanci anahtar defteri. ONEMLI: ApplyBatch yazma kumesini
      TEMIZLER (Map/Order), bu yuzden kayit ONDAN ONCE alinir. Biz commit
      ederken BASKA bir kume hala aciksa, o kume hizli yolda yazmis olabilir
      (before-image yok); dokundugumuz anahtarlar gen degeriyle deftere
      birakilir. Gen bir sonraki degere yazilir; sayac ancak uygulama
      basarili olursa artar (basarisizlikta yalnizca FAZLA cakisma gorunur,
      veri kaybi degil). }
    if FSets.Count > 1 then
    begin
      { v3.6: acik kumeler artik before-image kaydetmek ZORUNDA (motor
        degerleri bu commit ile degisti). Bayrak kilit altinda yazilir;
        kume sahibi kilitsiz okudugu icin en kotu ihtimalle tek satir gec
        fark edilir, o satiri da FAlien defteri yakalar. }
      if s.FlatActive then MaterializeFlat(s);
      for fpair in FSets do
        if fpair.Value <> s then
        begin
          fpair.Value.NeedBefore := True;
          { v3.15: acik oturumlarin okuma goruntusu artik sabitlenmeli. }
          fpair.Value.SnapDirty := True;
        end;
      for i := 0 to s.Order.Count - 1 do
        FAlien.AddOrSetValue(s.Order[i], FCommitGen + 1);
      { v3.15: post-image'ler ONCEDEN toplanir (FEng hala eski degeri
        tasiyor), uygulama basarili olursa gecmise islenir. }
      SnapCapture(s);
    end;
    { SKILL31 §1: yabanci bir commit'in etiket sayacini bayatlattigi
      durumda kendi commit'imiz sonunda sayaci guncel sanmayalim. }
    if FTagCountsValid and
       ((FEng.Store.DurableLsn <> FTagCountsDurableLsn) or
        (FEng.Store.LSN <> FTagCountsOwnLsn)) then
    begin
      FTagCountsValid := False;
      if BatchTagDelta <> nil then BatchTagDelta.Clear;
    end;
    FInApply := True;
    try
      ApplyBatch;
    finally
      FInApply := False;
      { P-69: etiket kosucusunu sayaca isle — hata yolunda da: motora
        yazilan satirlar icin sayac tutarli kalsin. }
      FlushTagRun;
    end;
    applied := True;
    FEng.Store.NoteEv('cm:applied');
    { v3.41 / SKILL3 12.1 (olculdu: disk_full DF8c): parti ici etiket
      degisimleri ONCEDEN burada, motor commit'inden ONCE sayaca isleniyordu.
      Commit basarisiz olunca (or. WAL yazimi disk dolu) sayac +10 kaliyor,
      `SELECT COUNT(*)` durabil olmayan satirlari sayiyor, oysa motor/heap
      taramasi ve yeniden acilis onlari gormuyordu. Artik delta yalnizca
      commit BASARILI olduktan sonra islenir (asagida, CommitNoSync sonrasi). }
    Inc(FCommitGen);
    { v3.15: ancak uygulama basarili olduktan sonra snapshot gecmisine yaz. }
    SnapApplyPending;
    { v3.4: yazma kumesi commit ile KAPANIR (eski kodda BatchOpen:=False
      bu noktadaydi; otomatik sikistirma acik parti gormemeli). }
    FSets.Remove(s.Session);
    { P-22: onbellek temizle. R2-B-2 temizleme sirasi: once isaretci,
      sonra SID; okuyucu nil isaretci gordugunde SID'e bakmaz. }
    FBatchSet := nil;
    FBatchSetSid := 0;
    if FSets.Count = 0 then
    begin
      FAlien.Clear;
      { v3.15: okuyucu kalmadi -> snapshot gecmisi de gerekmez. }
      FUndo.Clear;
    end;
    { v3.24: kume artik kullanilmiyor; havuz KILIT ALTINDA (kilit sirasi
      gate -> depo olarak korunur), boylece iplik guvenli ve kilit ters
      cevrilmesi yok. }
    ReleaseSet(s);
    s := nil;
    if FDirty then
    begin
      { v3.19 GRUP COMMIT: WAL'e yaz ama fsync ETME. fsync kritik bolumun
        DISINDA, asagida ve GRUP halinde yapilir; boylece ayni anda commit
        eden thread'ler TEK fsync'i paylasir (olculen: fsync commit'in
        ~%60'i; P=4'te 1,05x'ten fazlasi hedeflenir). }
      { v3.41 / SKILL3 §12.1 (olculdu: disk_full DF8): WAL commit YAZIMI
        basarisiz olursa uygulanmis bellek imaji geri alinmazsa, commit
        "basarisiz" raporlanirken satirlar gorunur kalir ve sonraki
        checkpoint onlari diske yazar (HAYALET COMMIT). Bu yuzden
        `CommitNoSync` de ayni yakalama blogunda: pendExc kurulur ve
        kurtarma asagida (syncLsn = 0 dali) yapilir. }
      try
        { SKILL11 test kancasi: toplu yazim motora UYGULANDI, yazma kumesi
          KAPANDI, motor commit'i (WAL) HENUZ yazilmadi. Uretimdeki gercek
          "uygulandi ama commit edilemedi" penceresi budur (CommitNoSync
          basarisizligi); asagidaki syncLsn = 0 kurtarma yolunu sinar. }
        if FDebugFaultAfterApply then
          raise EVdbBackendV3.Create(
            'test: uygulama sonrasi enjekte edilen toplu yazim hatasi');
        FEng.CommitNoSync(syncLsn);
        { v3.41 / SKILL3 12.1: etiket sayaclari YALNIZCA durabil commit
          sonrasi islenir; basarisiz commit sayaci kirletmez. }
        MergeTagDeltas;
        FDirty := False;
        { SK19-02: DURABIL gunluk modunda WAL fsync'i ChangeLog yazimindan
          ONCE yapilir. Boylece degisim gunlugu, WAL durabil olmadan kalici
          OLAMAZ: "WAL'de olmayan commit" replikasyon/PITR ile yayilmaz
          (hayalet commit penceresi kapanir). Aksi yondeki kayip (WAL durabil,
          gunluk eksik) veri kaybi degildir; FLogProblem ile gorunur.
          Maliyet: bu modda fsync kapi altinda beklenir (grup commit kazanci
          azalir); durabil gunluk opt-in oldugu icin varsayilan yol etkilenmez. }
        if FDurableChangeLog and (syncLsn <> 0) then
        begin
          if FDebugFaultAtWalFsync then
            raise EVdbBackendV3.Create(
              'test: WAL fsync hatasi (enjekte)');
          FEng.AwaitDurable(syncLsn);
          durableOk := True;
          syncLsn := 0;   { WAL zaten durabil; asagida tekrar beklenmez }
        end;
        { C-6: LogFinish/MaybeCheckpoint istisna atarsa durabilite beklemesi
          ATLANMAMALI. Istisnayi burada yakala; kilitler birakildiktan sonra
          AwaitDurable garanti edilir ve hata yeniden yukseltilir. }
        { SKILL9 (Fix 9r): COMMIT ARTIK WAL'DE DURABIL. Asagidaki bakim
          adimlari (log, checkpoint, otomatik sikistirma) basarisiz olursa
          commit BASARISIZ SAYILMAZ. Aksi halde cagiran islem "tekrarlanabilir"
          hatayi gorup ayni INSERT'i yeniden denerdi ve satir ikinci kez
          uygulanip 'duplicate PK' uretirdi (olculdu: coklu yazici soak,
          HATA=2317). Checkpoint'in basarisiz olmasi veri kaybi degildir:
          veri WAL'de durabildir ve sonraki commit/checkpoint yeniden dener.
          Hata YUTULMAZ: LastCommitProblem'de gorunur. }
        try
          FEng.Store.Trace('commit:maint');
          LogFinish;
          { MaybeCheckpoint kendi icinde WAL bariyerini (AwaitDurable) yapar;
            WAL budanirsa syncLsn zaten durabil hale gelir. }
          MaybeCheckpoint;
          { v3.24: VACUUM olduysa syncLsn ESKI motora aitti; yeni motorun
            WAL'i bos oldugu icin beklemek sonsuz dongu olurdu (olculdu:
            70.000 fsync/s, ilerleme yok). VACUUM zaten Checkpoint(True) ile
            her seyi fsync etti. }
          FEng.Store.Trace('commit:compact');
          if MaybeAutoCompact then
            syncLsn := 0;
          FEng.Store.Trace('commit:auto');
        except
          on E: Exception do
            FLastCommitProblem := 'commit sonrasi bakim hatasi: ' + E.Message;
        end;
      except
        pendExc := TObject(AcquireExceptionObject);
      end;
    end;
  finally
    FEng.Store.Trace('commit:rel');
    FEng.Store.ReleaseDataWrite;
    { SKILL31 §6: FEngCs hala elimizde ve kapi kapanmadan once depo neslini
      yakala; ReleaseDataWrite az once BumpGen yapti. Boylece PkOrdFillHints
      ayni nesli kilit almadan okuyabilir. }
    if FEng.Store.TryReadGen(FLastStoreGen) then
      FLastStoreGenValid := True;
    FEng.Store.Trace('commit:reldone');
    FEngCs.Leave;
    engcsHeld := False;
  end;
  { v3.19: durabilite beklemesi kilitlerin DISINDA. C-6: commit yolu
    istisnayla bitse bile (syncLsn <> 0) bekleme GARANTI edilir.

    SKILL22 W-2: DurableOnFlush=False (SQLite synchronous=NORMAL karsiligi)
    iken bu fsync checkpoint'e/kapanisa ERTELENIR. `Flush` yolu zaten ayni
    sozlesmeyi uyguluyordu (bkz. 5320-5327), ama toplu commit yolu bu
    bayragi yok sayip HER commit'te WAL'i fsync ediyordu. Olculen bedel
    (build/s9/w1_probe, 100k satir, profil B): tek satir UPDATE autocommit
    6,4-7,0 ms; bu surenin ~4,8 MB'lik `t.odb.wal` FlushFileBuffers'i.
    Opt-in durabil gunluk (FDurableChangeLog) yolu fsync'i yukarida zaten
    yapip syncLsn'i sifirlar; orada davranis degismez. }
  if (syncLsn <> 0) and FDurableOnFlush then
  begin
    { SKILL9 (Fix 9av, TESHIS): aclik kosusunda ana oturum 'commit:compact'
      etiketiyle 201 sn gorunuyor ve PAYLASIMLI kilidi birakmiyor. O etiket
      en son MaybeAutoCompact oncesi kurulur; sonrasinda hicbir etiket
      kurulmadigi icin takilmanin yeri bilinmiyordu. Asamalar ayrilir. }
    FEng.Store.Trace('commit:await');
    VDbSyncProbe('cm:await-bekliyor');
    try
      if FDebugFaultAtWalFsync then
        raise EVdbBackendV3.Create('test: WAL fsync hatasi (enjekte)');
      FEng.AwaitDurable(syncLsn);
      VDbSyncProbe('cm:await-bitti');
      { SKILL9 (Fix 9u): fsync TAMAM. Bundan sonra olusan istisna veri
        kaybi degil, yalnizca bakim/temizlik sorunudur. }
      durableOk := True;
    except
      { R2-C-2: ikincil AwaitDurable (fsync) hatasi ARTIK YUTULMAZ.
        ONCEDEN `tmpExc.Free` ile sessizce atiliyordu: istemci yalniz
        gunluk hatasini gorup "veri WAL'de durabil" sanabilirdi; oysa fsync
        yapilmamistir ve cokmede onayli veri kaybolabilir. Iki hata da
        birlesik metinle yukari tasinir ve FLastCommitProblem'de saklanir. }
      if pendExc = nil then
      begin
        pendExc := TObject(AcquireExceptionObject);
        FEngCs.Enter;
        try
          { P1-3: basarisiz commit'in bellek imaji gecersiz (WAL geri
            kirpildi). Gorunumu durabil tabandan yeniden kur; aksi halde
            kapanis/checkpoint bu sayfalari yazar ve HAYALET COMMIT olur. }
          try
            FEng.RecoverAfterDurabilityFailure;
          except
            on E2: Exception do
              recErr := 'gorunum kurtarma hatasi: ' + E2.Message;
          end;
          { v3.41 / SKILL3 12.1: basarisiz commit'in etiket sayaci da
            gecersizdir; sonraki COUNT(*) durabil tabandan yeniden kurar. }
          FTagCountsValid := False;
          if BatchTagDelta <> nil then BatchTagDelta.Clear;
          if pendExc is Exception then
            FLastCommitProblem := 'durabilite hatasi: ' + Exception(pendExc).Message
          else
            FLastCommitProblem := 'durabilite hatasi: ' + pendExc.ClassName;
          if recErr <> '' then
            FLastCommitProblem := FLastCommitProblem + '; ' + recErr;
        finally
          FEngCs.Leave;
        end;
      end
      else
      begin
        tmpExc := TObject(AcquireExceptionObject);
        if pendExc is Exception then
          msg := Exception(pendExc).Message
        else
          msg := pendExc.ClassName;
        msg := 'commit hatasi: ' + msg;
        if tmpExc is Exception then
          msg := msg + '; durabilite hatasi: ' + Exception(tmpExc).Message
        else
          msg := msg + '; durabilite hatasi: ' + tmpExc.ClassName;
        pendExc.Free;
        tmpExc.Free;
        FEngCs.Enter;
        try
          { P1-3: gecikmeli durabilite hatasi da ayni temizligi ister. }
          try
            FEng.RecoverAfterDurabilityFailure;
          except
            on E2: Exception do
              msg := msg + '; gorunum kurtarma hatasi: ' + E2.Message;
          end;
          { v3.41 / SKILL3 12.1: gecikmeli durabilite hatasinda da sayac
            gecersizdir. }
          FTagCountsValid := False;
          if BatchTagDelta <> nil then BatchTagDelta.Clear;
          FLastCommitProblem := msg;
        finally
          FEngCs.Leave;
        end;
        pendExc := EVdbBackendV3.Create(msg);
      end;
    end;
  end;
  { v3.41 / SKILL3 §12.1: WAL commit yazimi basarisiz olduysa (syncLsn = 0)
    diskte durabil bir sey YOK; bellek imaji gecersizdir. Kurtarilmazsa
    kapanis/checkpoint "basarisiz" commit'in satirlarini yazar (HAYALET
    COMMIT; olculdu: disk_full DF8). Orijinal istisna (ornegin kontrollu
    `ecIOError`) tipiyle yeniden yukseltilir. }
  if (pendExc <> nil) and (syncLsn = 0) then
  begin
    if pendExc is Exception then
      msg := Exception(pendExc).Message
    else
      msg := pendExc.ClassName;
    FEngCs.Enter;
    try
      try
        FEng.RecoverAfterDurabilityFailure;
      except
        on E2: Exception do
          msg := msg + '; gorunum kurtarma hatasi: ' + E2.Message;
      end;
      { v3.41 / SKILL3 12.1: WAL yazimi basarisiz; sayac gecersiz. }
      FTagCountsValid := False;
      if BatchTagDelta <> nil then BatchTagDelta.Clear;
      FLastCommitProblem := 'commit hatasi: ' + msg;
      { SKILL11: "uygulandi ama commit edilemedi" yolunda yazma kumesi
        kapanmadan istisna cikmis olabilir (or. uygulama ile kume kapanisi
        arasinda beklenmeyen hata). Kume ACIK kalirsa oturum silinmis
        gorur ve SONRAKI commit bu degisikligi kalici yapar. Motor durabil
        tabandan geri alindigi icin kume tamamen ATILIR. }
      if s <> nil then
      begin
        cleanupSet := s;
        s := nil;
        cleanupKeep := DiscardSetHeld(cleanupSet);
      end;
    finally
      FEngCs.Leave;
    end;
  end;
  if pendExc <> nil then
  begin
    { SKILL9 (Fix 9u) - DURABLE-THEN-RAISE YASAGI.
      OLCULEN HATA (soak, 15 s, 10 kosuda 1): `CommitNoSync` commit kaydini
      WAL'e yazip `ASyncLsn`'i doldurduktan SONRA bir istisna atiyordu
      (DoCommit'in commit sonrasi adimlari). Backend `pendExc` kurup
      durabiliteyi bekliyor, sonra burada HATAYI YUKSELTIYORDU. Satir
      durabil oldugu halde ifade basarisiz donuyor, cagiran AYNI INSERT'i
      yeniden deniyor ve `duplicate PK` aliyordu (olcum: id 22 durabil,
      ifade hicbir zaman basarili donmedi; taze okuma satir=1 fazla).
      Artik fsync tamamlandiysa (durableOk) commit BASARILI sayilir; sorun
      `FLastCommitProblem`'de gorunur kalir ve sayac tabani gecersiz
      kilinir. fsync basarisizsa (durableOk = False) hata AYNEN yukari
      cikar: durabil olmayan commit sessizce basarili sayilmaz. }
    if durableOk then
    begin
      if pendExc is Exception then
        msg := Exception(pendExc).Message
      else
        msg := pendExc.ClassName;
      FEngCs.Enter;
      try
        FLastCommitProblem := 'commit sonrasi istisna (durabil): ' + msg;
        FTagCountsValid := False;
        if BatchTagDelta <> nil then BatchTagDelta.Clear;
      finally
        FEngCs.Leave;
      end;
      pendExc.Free;
      pendExc := nil;
    end
    else
      raise Exception(pendExc);
  end;
  { SKILL9 (Fix 9b): basarili commit sonrasi sayacin tabani guncellenir.
    DurableOnFlush acikken durabil LSN de ilerler; kapaliyken oturum LSN'i
    ilerler. Boylece kendi yazmalarimiz sayaci gecersiz kilmaz; BASKA
    oturumun commit'i ise taban uyusmazligi olarak yakalanir. }
  { SKILL9 (Fix 9s): durabil commit TAMAM. Bu noktadan sonra bir istisna
    ifadeyi DUSURMEZ; yoksa cagiran ayni INSERT'i yeniden dener ve
    duplicate PK alir. Sorun FLastCommitProblem'da gorunur kalir. }
  try
    if FTagCountsValid then
      NoteTagCountsBase;
  except
    on E: Exception do
      FLastCommitProblem := 'commit sonrasi sayac tabani: ' + E.Message;
  end;
  commitOk := True;
  FEng.Store.NoteEv('cm:ok');
  VDbSyncProbe('cm:bitti');
  finally
    { SKILL9 (Fix 9o): commit basarisiz olsa da kume ACIK kalabilir; tutulan
      rezervasyon bayragi SIFIRLANMALI, aksi halde AbortBatch ikinci kez
      birakmaya calisir ve ayni depoyu paylasan baska oturumun
      rezervasyonunu dusurebilir. }
    s := OwnSet;
    { SKILL9 (Fix 9bq): commit HIC uygulanmadan basarisiz olduysa (ornegin
      AcquireDataWrite paylasimli kilidi alamadi) bekleyen kume ACIK kalirsa
      basarisiz ifadenin satirlari oturum gorunumunde gorunur ve SONRAKI
      basarili commit ile KALICI olur; ayni ifadenin yeniden denemesi de
      'duplicate PK' alir (olculdu: f9bo/f9bp). Temizlik BURADA yapilir:
      kapi hala bu parcacikta oldugu icin AbortBatch'in kapi girisinde
      kilit catismasina takilip temizligi kacirmasi onlenir. }
    { SKILL11: kosulda `(not applied)` VARDI; bu, "toplu yazim motora
      UYGULANDI ama motor commit'i yazilamadi" durumunu disarida birakiyordu.
      O durumda ApplyBatch'in etkisi RecoverAfterDurabilityFailure ile geri
      alinir, ANCAK yazma kumesi FSets'te ACIK kalir: oturum hala silinmis
      gorur (hayalet satir), sonraki basarili commit bu eski degisikligi
      KALICI yapar (olculdu: afterapply taze=[21]) ve ayni PK ile yeniden
      INSERT 'duplicate PK' alir. Basarisiz commit'in kumesi HER IKI halde
      de atilmalidir.
      SKILL11 (ek): temizlik ONCEDEN `engcsHeld` sartina bagliydi. Kume
      kapanisi ile motor commit'i arasinda bir istisna cikarsa ic finally
      kapiyi BIRAKMIS olur (engcsHeld = False) ve temizlik atlanir; kume
      yine acik kalirdi. Kapi gerekirse burada YENIDEN alinir (kilit sirasi
      gate -> havuz korunur). }
    if (not commitOk) and (s <> nil) then
    begin
      { SKILL11A: temizlik ARTIK dosya kilidi ISTEMEZ. Once `FEngCs.Enter`
        -> AcquireRead -> TakeSharedLock cagriliyordu; rezervasyonun kendisi
        alinamadiginda (baska surec `.gen`i ve veri dosyasinin TAM kilidini
        tutuyor) bu giris aninda basarisiz oluyordu (VDB_DEF_BUSY_MS = 0).
        Sonuc: kume FSets'te kaliyor, TEMIZLIK HIC CALISMIYOR, ustelik asil
        rezervasyon hatasi ikinci istisnayla degisiyordu. Temizlik yalniz
        BELLEK durumuna dokunur (FSets/havuz/tag sayaci) ve ReleaseWriteHold
        yalniz FWriteCs kullanir; dosya kilidi gereksizdir ve tam da ariza
        kaynagiydi. `EnterCleanup` surec ici serilestirme saglar (FCs),
        dosya kilidi almaz, threadvar kapi yiginina kayit eklemez. }
      cleanupSet := s;
      s := nil;
      cleanupN := cleanupSet.Order.Count;
      cleanupDone := False;
      cleanupKeep := False;
      cleanupErr := '';
      cleanupEntered := FEngCs.EnterCleanup;
      try
        try
          { SKILL9 (Fix 9bs): atilan kumenin etiket deltalari sayacta
            kalirsa sessiz sayim kaymasi olusur (olculdu: f9bq, oturum
            sayimi ile yeniden acilis arasinda +10/-1 fark). Hangi delta
            girislerinin bu kumeye ait oldugu guvenilir bicimde
            ayrilamadigi icin sayac GECERSIZ kilinir (DiscardSetHeld
            yapar); sonraki COUNT gercek icerikten yeniden kurulur. }
          cleanupKeep := DiscardSetHeld(cleanupSet);
          cleanupDone := True;
          FEng.Store.NoteEv(Format('cm:iptal n=%d', [cleanupN]));
        except
          on E: Exception do
          begin
            { Temizlik hatasi ASIL hatayi DEGISTIRMEZ (asil istisna hala
              disarida yukseliyor). Ama sessiz de kalmaz: neden saklanir ve
              oturum yazmaya KAPANIR, aksi halde FSets'te kalan kume sonraki
              commit ile kalicilasirdi. }
            cleanupErr := E.ClassName + ': ' + E.Message;
            FLastCommitProblem := 'temizlik hatasi: ' + cleanupErr;
            FUnusable := True;
            FUnusableReason := 'basarisiz commit temizligi: ' + cleanupErr;
            FEng.Store.NoteEv('cm:temizlik-hata');
          end;
        end;
      finally
        FEngCs.LeaveCleanup(cleanupEntered);
      end;
      { Havuzda tutulmadiysa Free en dis finally'de (kapi DISINDA) yapilir. }
    end;
    if not commitOk then
    begin
      FHintCs.Enter;
      try
        FHintValid := False;
      finally
        FHintCs.Leave;
      end;
    end;
    if s <> nil then s.Reserved := False;
    if holdHeld then FEng.Store.ReleaseWriteHold;
    { Fix 9bg: yukaridaki ic finally'ye hic girilmediyse (AcquireDataWrite
      istisnasi) kapiyi burada birak; aksi halde okuma kilidi sizar. }
    if engcsHeld then
    begin
      FEngCs.Leave;
      engcsHeld := False;
    end;
    { SKILL11A: atilan kume havuzda tutulmadiysa burada (kapi DISINDA ve
      butun kilitler birakildiktan sonra) serbest birakilir. Kucuk kumeler
      havuza doner; Free gerekmez. }
    if cleanupSet <> nil then
    begin
      if not cleanupKeep then
        cleanupSet.Free;
      cleanupSet := nil;
    end;
    { Fix 9bm (TESHIS): uygulanmis ama tamamlanmamis commit. }
    if applied and (not commitOk) then
      FEng.Store.NoteEv('cm:FAIL-applied');
  end;
end;

procedure TVdbBackendV3.AbortBatch;
var
  s, cleanupSet: TWriteSet;
  reserved, cleanupEntered, cleanupKeep: Boolean;
  cleanupErr: string;
begin
  FEng.Store.NoteEv('ab:giris');
  { SKILL11A: AbortBatch, oturum "kullanilamaz" isaretliyken de calisir;
    amaci tam olarak o kumeyi temizlemektir. Diger butun yazma yollari
    FUnusable iken reddedilir. }
  RequireWritable(True);
  FEng.Store.NoteEv('ab:rw');
  s := OwnSet;
  if s = nil then
  begin
    FEng.Store.NoteEv('ab:yok');
    Exit;
  end;
  reserved := s.Reserved;
  cleanupSet := nil;
  cleanupKeep := False;
  cleanupErr := '';
  try
    { SKILL11A: temizlik ONCEDEN `EnterGateForCleanup` ile veri dosyasinin
      PAYLASIMLI kilidini almaya calisiyordu; baska surec TAM kilidi tutarken
      bu aninda basarisiz oluyor ve cagiranin `except end`i hatayi yutunca
      kume SESSIZCE kaliyordu (olculdu: s11x/r3). Temizlik yalniz bellek
      durumuna dokunur; dosya kilidi gerekmez. `EnterCleanup` surec ici
      serilestirme (FCs) saglar, dosya kilidi almaz. }
    cleanupSet := s;
    s := nil;
    cleanupEntered := FEngCs.EnterCleanup;
    try
      try
        LogAbort;             // yarim islem gunluge SIZMAZ
        FEng.Store.NoteEv('ab:log');
        FEng.Store.NoteEv(Format('ab:batch n=%d', [cleanupSet.Order.Count]));
        { v3.41 / SKILL3 12.1 + SKILL9 (Fix 9bs): iptal edilen partinin etiket
          deltalari atilir ve sayac GECERSIZ kilinir. DiscardSetHeld bunlari
          birlikte yapar (FSets'ten cikarma, delta temizligi, batch onbellegi,
          FUndo, havuz). }
        cleanupKeep := DiscardSetHeld(cleanupSet);
        cleanupSet := nil;
      except
        on E: Exception do
        begin
          { Temizlik hatasi ARTIK YUTULMAZ: neden saklanir ve oturum yazmaya
            kapanir. Cagiran `except end` ile yutsa bile sonraki yazma denemesi
            acik bir "oturum kullanilamaz" hatasi verir; sessiz hayalet kume
            olusmaz. }
          cleanupErr := E.ClassName + ': ' + E.Message;
          FLastCommitProblem := 'iptal temizligi hatasi: ' + cleanupErr;
          FUnusable := True;
          FUnusableReason := 'iptal temizligi: ' + cleanupErr;
          FEng.Store.NoteEv('ab:temizlik-hata');
        end;
      end;
    finally
      FEngCs.LeaveCleanup(cleanupEntered);
    end;
  finally
    { SKILL9 (Fix 9o): rezervasyon yalniz BEGIN'de alinabildiyse bizde;
      alinamadiysa birakilacak bir sey yok. Ertelenmis tazeleme artik
      kullanilmadigi icin EndDeferRefresh zararsiz (sayac 0). }
    FEng.Store.EndDeferRefresh;
    if reserved then FEng.Store.ReleaseWriteHold;
    if (cleanupSet <> nil) and (not cleanupKeep) then
      cleanupSet.Free;
  end;
end;

procedure TVdbBackendV3.Flush;
var
  syncLsn: LongWord;
begin
  { P-61: FDirty kontrolu ONCE — bos Flush'ta BatchOpen/OwnSet zinciri
    (FEngCs + dictionary arama) tamamen atlanir. Olculen: bos Flush 1,76 us
    -> 0,01 us. Mantik esittir: FDirty=False ise yapilacak is yok. }
  if not FDirty then Exit;
  if BatchOpen then Exit;
  { P-DUR sozlesmesi yalniz DAYANIKLILIK ister: commit WAL'e yazilip fsync
    edilir. 2026-10-25 (Sprint 3.12): ONCEDEN burada tam `Checkpoint` de
    yapiliyordu; SQL katmani her autocommit yazimdan sonra Flush cagirdigi
    icin tek satirlik INSERT tum sayfalari veri dosyasina geri yaziyordu.
    Olculen bedel: autocommit INSERT 0,42 ms (v2) -> 1,17 ms (v3) — kabul
    hedefi 0,55 ms asiliyordu. Artik checkpoint YALNIZ esik asilinca
    (`MaybeCheckpoint`), acik cagrida, kapanista, yedekte ve VACUUM'da
    yapilir; veri dosyasi motor acikken bayat olabilir, dogru kaynak WAL'dir.

    P-DUR v2 (DurableOnFlush=False): fsync checkpoint'e ertelenir. WAL'e
    yazim yapilir ama disk bariyeri cekilmez; MaybeCheckpoint esik asilinca
    veya kapanista fsync eder. Olculen fark: fsync ~360 us/islem. }
  { v3.16: motor commit'i sayfa yazar -> tam kilit gerekir. }
  FEng.Store.AcquireWrite;
  try
    FEngCs.Enter;
    try
      { Ic FDirty kontrolu: kilit alinirken baska oturum flush etmis olabilir. }
      if FDirty then
      begin
        if FDurableOnFlush then
          FEng.Commit(True)
        else
        begin
          { SQLite synchronous=NORMAL: WAL'e yaz, fsync etme.
            fsync MaybeCheckpoint veya kapanis ile yapilir. }
          FEng.CommitNoSync(syncLsn);
        end;
        FDirty := False;
        LogFinish;
        MaybeCheckpoint;
        MaybeAutoCompact;     // v3.2 (H25): autocommit yolu
      end;
    finally
      FEngCs.Leave;
    end;
  finally
    FEng.Store.ReleaseWrite;
  end;
end;

procedure TVdbBackendV3.BeginWrite;
begin
  FEng.Store.AcquireWrite;
end;

procedure TVdbBackendV3.EndWrite;
begin
  FEng.Store.ReleaseWrite;
end;

function TVdbBackendV3.GetInBatch: Boolean;
begin
  Result := BatchOpen;
end;

function TVdbBackendV3.StoreGenStamp: Int64;
begin
  { v3.18: yalnizca BELLEK okumasi (bkz. TVDbPageStore.GenStamp). }
  Result := Int64(FEng.Store.GenStamp);
end;

function TVdbBackendV3.StoreScopeStamp(Scope: Integer): Int64;
begin
  { SKILL12: tablo basina durabil commit sayaci. `.gen` kapsam alani
    yoksa (salt-okunur acilis, dosya silinmis) 0 doner; cagiran damga
    uyusmazligini gorup indeksi yeniden insa eder. }
  Result := Int64(FEng.Store.ReadGenScope(Scope));
end;

function TVdbBackendV3.SoleWriter: Boolean;
begin
  { v3.4: sema (FTables/FSchemaDirty) ve savepoint yiginlari TVTableDb'de
    GLOBALDIR. Bu yuzden DDL / SAVEPOINT yalnizca tek yazma islemi varken
    yapilir; coklu yazmada bunlar ACIK hatayla reddedilir (sessiz karisiklik
    yerine). }
  if FSets = nil then Exit(True);
  FEngCs.Enter;
  try
    Result := FSets.Count <= 1;
  finally
    FEngCs.Leave;
  end;
end;

{ --------------------------------------------------- v3.2: SAVEPOINT }

function TVdbBackendV3.FindSavepoint(const Name: string): Integer;
var
  i: Integer;
begin
  Result := -1;
  if Savepoints = nil then Exit;
  for i := Savepoints.Count - 1 downto 0 do
    { v3.57: ortuk statement kapsamlari kullanici adi tasimaz. }
    if (not Savepoints[i].Internal) and SameText(Savepoints[i].Name, Name) then
      Exit(i);
end;

function TVdbBackendV3.FindInternalScope(AId: Integer): Integer;
var
  i: Integer;
begin
  Result := -1;
  if Savepoints = nil then Exit;
  for i := Savepoints.Count - 1 downto 0 do
    if Savepoints[i].Internal and (Savepoints[i].Id = AId) then
      Exit(i);
end;

procedure TVdbBackendV3.ClearSavepoints;
var
  i: Integer;
  sp: TSavepointRec;
begin
  if Savepoints = nil then Exit;
  for i := 0 to Savepoints.Count - 1 do
  begin
    sp := Savepoints[i];
    sp.Journal.Free;
  end;
  Savepoints.Clear;
end;

{ Key ilk kez (bu savepoint'ten sonra) degistirilmeden ONCE cagrilir:
  her aktif savepoint icin anahtarin o andaki halini bir kez saklar.
  Maliyet yalnizca savepoint VARKEN ve anahtar basina BIR kez olur.
  v3.22: yazma kumesi PARAMETRE olarak alinir. ONCEDEN `Savepoints` ozelligi
  (2 kez: nil denetimi + Count) her cagrida `OwnSet` yapiyordu; her OwnSet
  gate dongusu acip kapattigi icin okuma kilidi + tazelik denetimi yeniden
  odeniyordu. Put basina olculen: JournalKey 18,5 us (2 x OwnSet ~9,3 us).
  Cagiranlar zaten `s`yi elinde tutuyor. }
procedure TVdbBackendV3.JournalKey(S: TWriteSet; Key: QWord);
var
  i, idx: Integer;
  sp: TSavepointRec;
  je: TSavepointKeyRec;
  sps: TList<TSavepointRec>;
begin
  if S = nil then Exit;
  sps := S.Savepoints;
  if (sps = nil) or (sps.Count = 0) then Exit;
  for i := 0 to sps.Count - 1 do
  begin
    sp := sps[i];
    if (sp.Journal <> nil) and sp.Journal.ContainsKey(Key) then Continue;
    { P-38: Map Integer (Recs indeksi) saklar; TBatchRec Recs'ten okunur.
      ValOff/ValLen ValBuf'a isaret eder; ValBuf ekleme-yonlu oldugu icin
      geri alma sirasinda deger hala oradadir. }
    if S.Map.TryGetValue(Key, idx) then
    begin
      { SKILL29: sp bir KAYIT KOPYASI; tembel sozluk olusturulunca kayit
        listeye geri yazilmali, yoksa tutucu kaybolur. }
      if sp.Journal = nil then
      begin
        sp.Journal := TDictionary<QWord, TSavepointKeyRec>.Create;
        sps[i] := sp;
      end;
      je.HadBefore := True;
      je.Rec := S.Recs[idx];
      sp.Journal.AddOrSetValue(Key, je);
    end
    else
    begin
      { v3.57: ortuk statement kapsami (Internal) yeni anahtar icin gunluk
        girisi YAZMAZ. Anahtar birazdan Order'a eklenecek ve kapsam
        kapanirken OrderLen'e kirpilarak dusurulecek; toplu INSERT'te
        satir basina sozluk girisi = O(n) bellek demekti. }
      if sp.Internal then Continue;
      if sp.Journal = nil then
      begin
        sp.Journal := TDictionary<QWord, TSavepointKeyRec>.Create;
        sps[i] := sp;
      end;
      je.HadBefore := False;
      je.Rec.Present := False;
      je.Rec.Value := nil;
      je.Rec.ValOff := -1;
      je.Rec.ValLen := 0;
      je.Rec.Idx := -1;
      sp.Journal.AddOrSetValue(Key, je);
    end;
  end;
end;

procedure TVdbBackendV3.Savepoint(const Name: string);
var
  sp: TSavepointRec;
  pair: TPair<Integer, Int64>;
  k: Integer;
begin
  RequireBatchWrite;
  if FindSavepoint(Name) >= 0 then
    raise EVdbBackendV3.CreateFmt('savepoint zaten var: %s', [Name]);
  { SQL standardi: SAVEPOINT acik islem yoksa ORTUK islem baslatir. }
  if not BatchOpen then BeginBatch;
  sp.Name := Name;
  sp.Internal := False;
  sp.Id := 0;
  sp.OrderLen := BatchOrder.Count;
  sp.Journal := TDictionary<QWord, TSavepointKeyRec>.Create;
  SetLength(sp.TagDelta, BatchTagDelta.Count);
  k := 0;
  for pair in BatchTagDelta do
  begin
    sp.TagDelta[k] := pair;
    Inc(k);
  end;
  Savepoints.Add(sp);
end;

procedure TVdbBackendV3.RollbackScopeAt(ix: Integer);
var
  i: Integer;
  sp: TSavepointRec;
  st: TWriteSet;
  pair: TPair<QWord, TSavepointKeyRec>;
  tp: TPair<Integer, Int64>;
  flatTrunc: Boolean;
begin
  sp := Savepoints[ix];
  st := OwnSet;
  flatTrunc := False;
  if (st <> nil) and st.FlatActive then
  begin
    if st.FlatPut and (sp.OrderLen <= st.FlatN) then
    begin
      { SKILL26 P1: flat put kumesi statement sinirlari arasinda buyuyebilir.
        Kapsam geri alinirken yalniz sonradan eklenen anahtarlar kirpilir. }
      if st.FlatSetValid and (not st.FlatSetLazy) then
        for i := sp.OrderLen to st.FlatN - 1 do
          st.FlatSet.Remove(st.FlatKeys[i]);
      if sp.OrderLen = 0 then
      begin
        st.FlatActive := False;
        st.FlatPut := False;
        st.FlatN := 0;
        st.FlatSet.Clear;
        st.FlatSetValid := False;
        st.FlatSetLazy := False;
        SetLength(st.FlatKeys, 0);
        SetLength(st.FlatValOff, 0);
        SetLength(st.FlatValLen, 0);
        SetLength(st.FlatHintPage, 0);
        SetLength(st.FlatHintSlot, 0);
        SetLength(st.FlatHintDir, 0);
        st.ValLen := 0;
      end
      else
      begin
        SetLength(st.FlatKeys, sp.OrderLen);
        SetLength(st.FlatValOff, sp.OrderLen);
        SetLength(st.FlatValLen, sp.OrderLen);
        SetLength(st.FlatHintPage, sp.OrderLen);
        SetLength(st.FlatHintSlot, sp.OrderLen);
        if Length(st.FlatHintDir) > sp.OrderLen then
          SetLength(st.FlatHintDir, sp.OrderLen);
        st.FlatN := sp.OrderLen;
        st.ValLen := st.FlatValOff[st.FlatN - 1] + st.FlatValLen[st.FlatN - 1];
      end;
      flatTrunc := True;
    end
    else
    begin
      { Flat silme plani yalniz kume tamamen bosken (OrderLen=0) baslar;
        savepoint'e geri donus tum flat yazimlarini geri alir. JournalKey
        bu yolda cagrilmadigi icin sp.Journal bos kalir. }
      st.FlatActive := False;
      st.FlatPut := False;
      st.FlatN := 0;
      st.FlatSet.Clear;
      st.FlatSetValid := False;
      st.FlatSetLazy := False;
      SetLength(st.FlatHintPage, 0);
      SetLength(st.FlatHintSlot, 0);
      SetLength(st.FlatHintDir, 0);
      st.ValLen := 0;
    end;
  end;
  { 1) Savepoint'ten sonra degisen anahtarlari o andaki haline dondur.
    HadBefore=False olanlar BatchMap'te hic yoktu -> kaydi da silinir ve
    cakisma denetimindeki "onceki deger" kaydi da unutulur (aksi halde
    artik yazmadigim bir anahtar icin bosuna cakisma gorunurdu). }
  if (not flatTrunc) and (sp.Journal <> nil) then
  for pair in sp.Journal do
  begin
    if pair.Value.HadBefore then
    begin
      { P-36: paralel Recs girisi de eski haline doner. Idx, gunluge
        alindigi andaki Order indeksidir; Order yalnizca OrderLen UZERINDEN
        kirpildigi icin bu indeks hala gecerlidir.
        P-38: Map Integer (Recs indeksi) saklar; deger ValBuf'tan okunur. }
      if (st <> nil) and (pair.Value.Rec.Idx >= 0) and
         (pair.Value.Rec.Idx < st.Recs.Count) then
      begin
        st.Recs[pair.Value.Rec.Idx] := pair.Value.Rec;
        st.Map.AddOrSetValue(pair.Key, pair.Value.Rec.Idx);
      end;
    end
    else
    begin
      BatchMap.Remove(pair.Key);
      if st <> nil then st.Before.Remove(pair.Key);
    end;
  end;
  { 2) BatchOrder'i savepoint uzunluguna kirp. Girisler yalnizca "BatchMap'te
    yokken" eklendigi ve savepoint disinda silinmedigi icin kirpma tam
    olarak sonradan eklenen girisleri atar. Recs de es uzunlukta kirpilir.
    v3.57: kuyruktaki anahtarlar Map'ten ve Before'dan da dusurulur. Kullanici
    savepoint'inde bu zaten 1. adimda (HadBefore=False) yapiliyordu; ortuk
    statement kapsaminda gunlukte kayit olmadigi icin TEK yol budur. }
  if not flatTrunc then
  begin
    while BatchOrder.Count > sp.OrderLen do
    begin
      if st <> nil then st.Before.Remove(BatchOrder[BatchOrder.Count - 1]);
      BatchMap.Remove(BatchOrder[BatchOrder.Count - 1]);
      BatchOrder.Delete(BatchOrder.Count - 1);
    end;
    if st <> nil then
      while st.Recs.Count > sp.OrderLen do
        st.Recs.Delete(st.Recs.Count - 1);
  end;
  { 3) Etiket deltalari da savepoint haline doner. }
  BatchTagDelta.Clear;
  for tp in sp.TagDelta do
    BatchTagDelta.AddOrSetValue(tp.Key, tp.Value);
  { 4) SONRAKI savepoint'ler atilir; HEDEF kalir (SQLite davranisi:
    ayni noktaya tekrar donulebilir ve RELEASE edilebilir). }
  for i := Savepoints.Count - 1 downto ix + 1 do
  begin
    sp := Savepoints[i];
    sp.Journal.Free;
    Savepoints.Delete(i);
  end;
end;

function TVdbBackendV3.RollbackToSavepoint(const Name: string): Boolean;
var
  ix: Integer;
begin
  RequireBatchWrite;
  ix := FindSavepoint(Name);
  if ix < 0 then Exit(False);
  RollbackScopeAt(ix);
  Result := True;
end;

function TVdbBackendV3.ReleaseSavepoint(const Name: string): Boolean;
var
  ix, i: Integer;
  sp: TSavepointRec;
begin
  RequireBatchWrite;
  ix := FindSavepoint(Name);
  if ix < 0 then Exit(False);
  for i := Savepoints.Count - 1 downto ix do
  begin
    sp := Savepoints[i];
    sp.Journal.Free;
    Savepoints.Delete(i);
  end;
  Result := True;
end;

{ ------------------------------------------------- v3.57: statement kapsami }

function TVdbBackendV3.BeginStmtScope: Integer;
var
  sp: TSavepointRec;
  pair: TPair<Integer, Int64>;
  st: TWriteSet;
  k: Integer;
begin
  Result := -1;
  { Yalnizca ACIK bir yazma kumesi (explicit transaction) varsa anlamlidir;
    otomatik commit yolunda zaten tam kilit + tek yazim var. }
  if not BatchOpen then Exit;
  if Savepoints = nil then Exit;
  Inc(FStmtScopeSeq);
  sp.Name := '';
  sp.Internal := True;
  sp.Id := FStmtScopeSeq;
  st := OwnSet;
  if (st <> nil) and st.FlatActive then
    sp.OrderLen := st.FlatN
  else
    sp.OrderLen := BatchOrder.Count;
  { SKILL29: Journal ilk gercek gunluk girdisinde (JournalKey) tembel acilir;
    INSERT'in yeni anahtarlari gunluk yazmadigi icin toplu yukte HIC ayilmaz.
    TagDelta kucuk bir dizi kopyasidir (sozluk ayirma/yikma yok). }
  sp.Journal := nil;
  SetLength(sp.TagDelta, BatchTagDelta.Count);
  k := 0;
  for pair in BatchTagDelta do
  begin
    sp.TagDelta[k] := pair;
    Inc(k);
  end;
  Savepoints.Add(sp);
  Result := sp.Id;
end;

procedure TVdbBackendV3.ReleaseStmtScope(AId: Integer);
var
  ix, i: Integer;
  sp: TSavepointRec;
begin
  ix := FindInternalScope(AId);
  if ix < 0 then Exit;   { islem icinde COMMIT/ROLLBACK olmus: yapilacak is yok }
  { Veri COMMIT EDILMEZ; yalnizca geri donme noktasi dusurulur. Kapsam
    icinde acilmis kayitlar (prosedur govdesindeki SAVEPOINT) da gider. }
  for i := Savepoints.Count - 1 downto ix do
  begin
    sp := Savepoints[i];
    sp.Journal.Free;
    Savepoints.Delete(i);
  end;
end;

procedure TVdbBackendV3.RollbackStmtScope(AId: Integer);
var
  ix: Integer;
begin
  ix := FindInternalScope(AId);
  if ix < 0 then Exit;   { islem icinde COMMIT/ROLLBACK olmus: yapilacak is yok }
  try
    RollbackScopeAt(ix);
  except
    { Hata yolu: kapsam geri alinamazsa bile ASIL istisna maskelenmemeli
      (AbortBatch cagrilarindaki B-6 kuralinin aynisi). }
  end;
end;

{ ------------------------------------------------------ sema / sifreleme }

function TVdbBackendV3.ColumnKeyPath: string;
begin
  Result := ChangeFileExt(FPath, '.colkey');
end;

function TVdbBackendV3.EnsureColumnKey: QWord;
var
  id: QWord;
begin
  { v3.2: .colkey bicimi v2 ile AYNI olmali (VDbCrypt): ilk 8 bayt sihir,
    sonra anahtar kimligi, sonra DPAPI ile korunmus 32 baytlik anahtar.
    Dosya varsa yuklenir (anahtar SUREC KAYIT DEFTERINE yazilir; satir
    kodlayicisi degeri onunla muhurler), yoksa uretilir. }
  if FileExists(ColumnKeyPath) then
  begin
    id := 0;
    if not VDbColumnKeyLoadFile(ColumnKeyPath, id) then
      raise EVdbBackendV3.Create('kolon anahtari yuklenemedi: ' +
        ColumnKeyPath);
    Exit(id);
  end;
  id := 0;
  if not VDbColumnKeyCreateFile(ColumnKeyPath, id) then
    raise EVdbBackendV3.Create('kolon anahtari olusturulamadi: ' +
      ColumnKeyPath);
  Result := id;
end;

function TVdbBackendV3.FileEncrypted: Boolean;
begin
  { v3.2: kolon sifrelemesi dosya sifrelemesine dayanir; sayfa deposu
    parola/anahtar ile acildiysa True. }
  Result := (FEng <> nil) and FEng.Store.Encrypted;
end;

function TVdbBackendV3.ColumnKeyId: QWord;
var
  id: QWord;
begin
  Result := 0;
  if not FileExists(ColumnKeyPath) then Exit;
  { Yukleme AYNI ZAMANDA anahtari surce kayit defterine yazar; sifreli
    kolon degerlerinin cozulmesi icin bu sart. }
  id := 0;
  if not VDbColumnKeyLoadFile(ColumnKeyPath, id) then
    raise EVdbBackendV3.Create('kolon anahtari yuklenemedi: ' +
      ColumnKeyPath);
  Result := id;
end;

procedure TVdbBackendV3.SetBeforeCommit(Proc: TDbCommitHook);
begin
  FBeforeCommit := Proc;
end;

procedure TVdbBackendV3.SetRowTagFunc(AValue: TVDbRowTagFunc);
begin
  FRowTag := AValue;
  if FEng = nil then Exit;
  { v3.1: sayac kaynagi, en iyiden en pahaliya:
      1) `.idx` ozeti (dizinle ayni LSN) -> tarama YOK
      2) bos veritabani (0 anahtar)     -> dogru taban 0, tarama YOK
      3) aksi halde                     -> ilk COUNT isteginde bir kez tarama }
  if FEng.IdxTagsValid then
    LoadTagCountsFromIdx
  else if FEng.Count = 0 then
  begin
    FTagCounts.Clear;
    FTagCountsValid := True;
    NoteTagCountsBase;
  end
  else
    FTagCountsValid := False;
end;

function TVdbBackendV3.GetDirty: Boolean;
var
  s: TWriteSet;
begin
  Result := FDirty;
  if Result then Exit;
  s := OwnSet;
  Result := (s <> nil) and ((s.Map.Count > 0) or (s.FlatN > 0));
end;

function TVdbBackendV3.GetDurableOnFlush: Boolean;
begin
  Result := FDurableOnFlush;
end;

procedure TVdbBackendV3.SetDurableOnFlush(AValue: Boolean);
begin
  FDurableOnFlush := AValue;
end;

function TVdbBackendV3.GetExclusiveAccess: Boolean;
begin
  Result := FEng.Store.ExclusiveAccess;
end;

procedure TVdbBackendV3.SetExclusiveAccess(AValue: Boolean);
begin
  FEng.Store.ExclusiveAccess := AValue;
end;

procedure TVdbBackendV3.WaitForeignTxn(ASessionId: Cardinal);
begin
  { v3.0 tek yazar: beklenecek yabanci islem yok. }
end;

procedure TVdbBackendV3.RefreshBatchSnapshot;
begin
  { v3.0'da snapshot/MVCC yok: parti icinde her okuma en guncel kaplamayi
    ve motoru gorur; ilerletilecek gorunurluk penceresi yok. }
end;

procedure TVdbBackendV3.SetTxIsolation(ASerializable: Boolean);
var
  sid: Cardinal;
begin
  { F-45 (SKILL6 01): bayrak YALNIZ bu oturum icin saklanir; BEGIN'de
    ilgili yazma kumesine kopyalanip silinir. Paylasilan tek bir alan
    olmadigi icin ayni backend'i kullanan diger baglantilar etkilenmez.
    Kilitli bolge cok kisa: sozluk erisimi disinda is yoktur. }
  sid := VdbBackendSessionId;
  FEngCs.Enter;
  try
    FPendingSerializable.AddOrSetValue(sid, ASerializable);
  finally
    FEngCs.Leave;
  end;
end;

function TVdbBackendV3.GetFilePath: string;
begin
  Result := FPath;
end;

function TVdbBackendV3.Verify(out Report: string): Boolean;
begin
  { Acik partideki degisiklikler henuz durabil degil; denetim yalnizca
    onaylanmis durumu kapsar. Sessizce commit etmek yerine acikca reddet. }
  if BatchOpen then
  begin
    Report := 'acik parti varken VERIFY yapilamaz (once COMMIT/ROLLBACK)';
    Exit(False);
  end;
  FEngCs.Enter;
  try
    Result := FEng.Verify(Report);
  finally
    FEngCs.Leave;
  end;
end;

procedure TVdbBackendV3.BackupTo(const DestPath: string);
begin
  if BatchOpen then
    raise EVdbBackendV3.Create('acik parti varken yedek alinamaz (once COMMIT/ROLLBACK)');
  { Bellekte commit edilmemis degisiklik varsa once durabil hale getir. }
  FEngCs.Enter;
  try
    if FDirty then
    begin
      FEng.Commit(True);
      FDirty := False;
      LogFinish;
    end;
    { Checkpoint dosyayi tamamlar ve WAL'i budar: kopya kendi kendine yeter. }
    FEng.Checkpoint(True);
    FEng.Store.CopyCommittedTo(DestPath);
  finally
    FEngCs.Leave;
  end;
end;

procedure TVdbBackendV3.BackupIncrementalTo(const BasePath, DestPath: string;
  out PagesCopied, PagesTotal: LongWord);
begin
  PagesCopied := 0;
  PagesTotal := 0;
  if BatchOpen then
    raise EVdbBackendV3.Create('acik parti varken yedek alinamaz (once COMMIT/ROLLBACK)');
  FEngCs.Enter;
  try
    if FDirty then
    begin
      FEng.Commit(True);
      FDirty := False;
      LogFinish;
    end;
    FEng.Checkpoint(True);
    FEng.Store.CopyCommittedIncrementalTo(BasePath, DestPath,
      PagesCopied, PagesTotal);
  finally
    FEngCs.Leave;
  end;
end;

function TVdbBackendV3.MetricsText: string;
var
  st: TVDbStoreStats;
  sl: TStringList;

  procedure Add(const Name, Typ, Val: string);
  begin
    sl.Add('# TYPE ' + Name + ' ' + Typ);
    sl.Add(Name + ' ' + Val);
  end;

begin
  { P-182: motor sayaclari tek karelik goruntudur. Cagiran (TVSql
    GetMetricsText) zaten oturum baglamindadir; FEngCs altinda toplanir. }
  FEngCs.Enter;
  try
    st := FEng.Store.Stats;
    sl := TStringList.Create;
    try
      Add('vdb_v3_page_cache_hits_total', 'counter', IntToStr(st.PageHits));
      Add('vdb_v3_page_cache_misses_total', 'counter', IntToStr(st.PageMisses));
      Add('vdb_v3_page_cache_pages', 'gauge', IntToStr(st.PoolPages));
      Add('vdb_v3_page_cache_used', 'gauge', IntToStr(st.PoolUsed));
      Add('vdb_v3_page_reads_total', 'counter', IntToStr(st.Reads));
      Add('vdb_v3_page_writes_total', 'counter', IntToStr(st.Writes));
      Add('vdb_v3_page_evictions_total', 'counter', IntToStr(st.Evictions));
      { SKILL2 §20.2 (G2): onbellek sagligi. Hit ratio 0..1 (gauge),
        kirli cerceve sayisi, flush sayaci/sayfa sayisi/suresi. }
      if (st.PageHits + st.PageMisses) > 0 then
        Add('vdb_v3_page_cache_hit_ratio', 'gauge',
          FormatFloat('0.0000', st.PageHits / (st.PageHits + st.PageMisses)))
      else
        Add('vdb_v3_page_cache_hit_ratio', 'gauge', '0.0000');
      Add('vdb_v3_page_cache_dirty_pages', 'gauge', IntToStr(st.DirtyPages));
      Add('vdb_v3_page_flushes_total', 'counter', IntToStr(st.FlushCount));
      Add('vdb_v3_page_flush_pages_total', 'counter', IntToStr(st.FlushPages));
      Add('vdb_v3_page_flush_last_ms', 'gauge', IntToStr(st.FlushLastMs));
      Add('vdb_v3_page_flush_duration_ms_total', 'counter',
        IntToStr(st.FlushTotalMs));
      Add('vdb_v3_wal_commits_total', 'counter', IntToStr(FEng.CommitCount));
      Add('vdb_v3_checkpoints_total', 'counter', IntToStr(FEng.CheckpointCount));
      Add('vdb_v3_checkpoint_last_ms', 'gauge', IntToStr(FEng.CheckpointLastMs));
      Add('vdb_v3_checkpoint_duration_ms_total', 'counter',
        IntToStr(FEng.CheckpointTotalMs));
      { P-184 (C-10): kesik/bozuk WAL kuyrugu = bazi onayli commit'ler
        uygulanmadi; izlenemezse sessiz veri kaybi gibi gorunur. }
      if FEng.WalRecoveryWarning <> '' then
        Add('vdb_v3_wal_torn_tail', 'gauge', '1')
      else
        Add('vdb_v3_wal_torn_tail', 'gauge', '0');
      Result := sl.Text;
    finally
      sl.Free;
    end;
  finally
    FEngCs.Leave;
  end;
end;

function TVdbBackendV3.GetCacheStats: TVdbCacheStats;
var
  st: TVDbStoreStats;
begin
  FillChar(Result, SizeOf(Result), 0);
  if FEng = nil then Exit;
  FEngCs.Enter;
  try
    st := FEng.Store.Stats;
    Result.Supported := True;
    Result.Hits := st.PageHits;
    Result.Misses := st.PageMisses;
    Result.PoolPages := st.PoolPages;
    Result.PoolUsed := st.PoolUsed;
    Result.DirtyPages := st.DirtyPages;
    Result.FlushCount := st.FlushCount;
    Result.FlushPages := st.FlushPages;
    Result.FlushLastMs := st.FlushLastMs;
    Result.FlushTotalMs := st.FlushTotalMs;
  finally
    FEngCs.Leave;
  end;
end;

function TVdbBackendV3.VerifyBackup(const Path: string;
  out Report: string): Boolean;
begin
  FEngCs.Enter;
  try
    Result := FEng.Store.VerifyBackupImage(Path, Report);
  finally
    FEngCs.Leave;
  end;
end;

{ P-184 (C-10): acilis kurtarmasinda WAL kuyrugu kesik/bozuk ise acik
  uyari metni; bos = temiz. Sunucu (vdbserver) acilista bunu yuzeye
  cikarir, /metrics vdb_v3_wal_torn_tail sayaci bildirir. }
function TVdbBackendV3.WalRecoveryWarning: string;
begin
  if FEng = nil then Exit('');
  Result := FEng.WalRecoveryWarning;
end;

procedure TVdbBackendV3.RestoreFrom(const SrcPath: string);
var
  tmp: string;
  src, dst: TFileStream;
  hdr: array[0..75] of Byte;
  magic, ver, flags: LongWord;
  rep: string;
  i: Integer;
begin
  RequireWritable;
  if BatchOpen then
    raise EVdbBackendV3.Create('acik parti varken geri yukleme yapilamaz');
  if not FileExists(SrcPath) then
    raise EVdbBackendV3.Create('RESTORE: yedek dosyasi bulunamadi: ' + SrcPath);
  if SameFileName(ExpandFileName(SrcPath), ExpandFileName(FPath)) then
    raise EVdbBackendV3.Create('RESTORE: kaynak ile hedef ayni dosya');
  src := TFileStream.Create(SrcPath, fmOpenRead or fmShareDenyNone);
  try
    if src.Size < SizeOf(hdr) then
      raise EVdbBackendV3.Create('RESTORE: kaynak dosya cok kisa');
    src.ReadBuffer(hdr, SizeOf(hdr));
  finally
    src.Free;
  end;
  Move(hdr[0], magic, SizeOf(magic));
  Move(hdr[4], ver, SizeOf(ver));
  if (magic <> VDB_FILE_MAGIC) or
     ((ver <> VDB_FILE_VER) and (ver <> VDB_FILE_VER_V3) and
      (ver <> VDB_FILE_VER_V4)) then
    raise EVdbBackendV3.Create('RESTORE: kaynak v3 sayfa motoru dosyasi degil');

  { Sifreleme bicimi ve anahtar kaynakla AYNI olmali; aksi halde geri
    yuklenen dosya acilamaz ya da yanlis anahtarla sessizce kalirdi. }
  Move(hdr[VDB_META_FLAGS], flags, SizeOf(flags));
  if (flags and VDB_META_FLAG_ENC) <> 0 then
  begin
    if not FEng.Store.Encrypted then
      raise EVdbBackendV3.Create(
        'RESTORE: kaynak sifreli, hedef sifresiz (once sifreli olarak acin)');
    for i := 0 to 15 do
      if hdr[VDB_META_KEYCHECK + i] <> FEng.Store.KeyCheck[i] then
        raise EVdbBackendV3.Create(
          'RESTORE: yedek farkli anahtarla sifrelenmis (anahtar dogrulayici tutmadi)');
  end
  else if FEng.Store.Encrypted then
    raise EVdbBackendV3.Create(
      'RESTORE: kaynak sifresiz, hedef sifreli');

  { V3 Phase-4: imaj sayfa butunlugu DOGRULANMADAN canli dosyanin uzerine
    yazilmamali. Aksi halde bozuk bir yedek sessizce geri yuklenir; veritabani
    acilista patlar ya da bozuk sayfalarla calisir. Bugune kadar RestoreFrom
    yalniz basligi (magic/ver/sifreleme) kontrol ediyordu. }
  if not FEng.Store.VerifyBackupImage(SrcPath, rep) then
    raise EVdbBackendV3.Create('RESTORE: ' + rep);

  { Calisan durumu diske indir; sonra motoru kapat. }
  FEngCs.Enter;
  try
    if FDirty then
    begin
      FEng.Commit(True);
      FDirty := False;
      LogFinish;
    end;
    FEng.Checkpoint(True);

    tmp := FPath + '.restore.tmp';
    if FileExists(tmp) then DeleteFile(tmp);
    src := TFileStream.Create(SrcPath, fmOpenRead or fmShareDenyNone);
    try
      dst := TFileStream.Create(tmp, fmCreate);
      try
        dst.CopyFrom(src, 0);
        VDbFlushStream(dst);
      finally
        dst.Free;
      end;
    finally
      src.Free;
    end;

    SwapDbFile(tmp);
  finally
    FEngCs.Leave;
  end;
  { v4: RESTORE dosya icerigini BASTAN yazar: nesil kopmasi. Bu andan
    onceki zamanlar icin PITR reddedilir; sonrasi tam calisir. }
  EnsureLogBase(1, 'RESTORE');
end;

procedure TVdbBackendV3.CompactCb(Key: QWord; const Value: TBytes);
begin
  if not FCompactEng.Insert(Key, Value) then
    raise EVdbBackendV3.Create(Format(
      'VACUUM: anahtar $%.16x yeni dosyaya yazilamadi', [Key]));
  Inc(FCompactN);
end;

procedure TVdbBackendV3.Compact(out OldBytes, NewBytes: Int64);
var
  tmp: string;
  newEng: TVdbPageEngine;
  tagsWere: Boolean;
begin
  RequireWritable;
  if BatchOpen then
    raise EVdbBackendV3.Create('acik parti varken VACUUM yapilamaz');
  FEngCs.Enter;
  try
  { SKILL9 (Fix 9bx) SIRA: bakim kilidi yoklamasi motor isinden ONCE.
    Olculen: baska bir oturumun ACIK yazma islemi varken once
    `FEng.Checkpoint` cagriliyordu; checkpoint artik yazar rezervasyonu
    istedigi icin hata `yazar rezervasyonu alinamadi` olarak ve ANINDA
    (busy timeout 0) geliyordu; kapinin bekledigi ret mesaji
    'bakim kilidi alinamadi' idi (maint_lock ML2b). Ayrica dogru davranis
    da budur: acik yazma islemi varken bakim HIC baslamaz. }
  RequireNoOpenWriteTxn;
  if FDirty then
  begin
    FEng.Commit(True);
    FDirty := False;
    LogFinish;
  end;
  FEng.Checkpoint(True);
  FEng.Store.Trace('bakim:compact');
  { Sprint 3.10: CANLI dosyayi ikinci kez ACMA — Unix'te flock cakisir. }
  OldBytes := VDbFileBytes(FPath);

  tmp := FPath + '.compact.tmp';
  if FileExists(tmp) then DeleteFile(tmp);
  newEng := NewEngine(tmp);
  try
    try
      newEng.Open(True);
      FCompactEng := newEng;
      FCompactN := 0;
      try
        FEng.ScanAll(CompactCb);
      finally
        FCompactEng := nil;
      end;
      newEng.Close;   // checkpoint + idx; dosya tam ve kendi kendine yeter
    finally
      FreeAndNil(newEng);
    end;
  except
    { Yarim kalan gecici dosya bir sonraki VACUUM'u etkilemesin. }
    if FileExists(tmp) then DeleteFile(tmp);
    raise;
  end;

  { Kaynak dosya ve yeni dosya ayni canli anahtar kumesini tasimali. }
  tagsWere := FTagCountsValid;
  if FCompactN <> FEng.Count then
  begin
    if FileExists(tmp) then DeleteFile(tmp);
    raise EVdbBackendV3.Create(Format(
      'VACUUM: anahtar sayisi tutmuyor (yazilan %d, kaynak %d)',
      [FCompactN, FEng.Count]));
  end;

  SwapDbFile(tmp);
  { v3.1: VACUUM anahtar kumesini KORUR (yukarida dogrulandi); sayac da
    gecerli kalir -> VACUUM sonrasi COUNT(*) yine O(1). }
  FTagCountsValid := tagsWere;
  NewBytes := VDbFileBytes(FPath);
  { v4: VACUUM mantiksal icerigi KORUR (yukarida sayi dogrulandi); ayni
    nesil icinde yeni bir checkpoint tabani yazilir, PITR zinciri kopmaz. }
  EnsureLogBase(0, 'VACUUM');
  finally
    FEngCs.Leave;
  end;
end;

procedure TVdbBackendV3.Rekey(const NewPassword: string);
var
  tmp: string;
  newEng: TVdbPageEngine;
  n: Int64;
  tagsWere: Boolean;
begin
  RequireWritable;
  if BatchOpen then
    raise EVdbBackendV3.Create('acik parti varken ALTER DATABASE KEY yapilamaz');
  FEngCs.Enter;
  try
  if not FEng.Store.Encrypted then
    raise EVdbBackendV3.Create(
      'dosya sifresiz: ALTER DATABASE KEY icin once sifreli dosya gerekir');
  if Trim(NewPassword) = '' then
    raise EVdbBackendV3.Create('ALTER DATABASE KEY: yeni parola bos olamaz');
  if FDirty then
  begin
    FEng.Commit(True);
    FDirty := False;
    LogFinish;
  end;
  FEng.Checkpoint(True);

  tmp := FPath + '.rekey.tmp';
  if FileExists(tmp) then DeleteFile(tmp);
  { Yeni dosya YENI parola ile olusturulur: kayitlar cozulmus halde
    taramadan gelir, yazarken yeni anahtarla sifrelenir. }
  newEng := TVdbPageEngine.CreateWithPassword(tmp, NewPassword, FPoolPages);
  try
    try
      newEng.Open(True);
      FCompactEng := newEng;
      FCompactN := 0;
      n := 0;
      try
        FEng.ScanAll(CompactCb);
      finally
        FCompactEng := nil;
      end;
      n := FCompactN;
      newEng.Close;   // checkpoint + idx
    finally
      FreeAndNil(newEng);
    end;
  except
    if FileExists(tmp) then DeleteFile(tmp);
    raise;
  end;

  if n <> FEng.Count then
  begin
    if FileExists(tmp) then DeleteFile(tmp);
    raise EVdbBackendV3.Create(Format(
      'ALTER DATABASE KEY: anahtar sayisi tutmuyor (yazilan %d, kaynak %d)',
      [n, FEng.Count]));
  end;

  tagsWere := FTagCountsValid;
  SwapDbFileWith(tmp, nil, NewPassword, True);
  { Anahtar kumesi KORUNDU (yukarida dogrulandi) -> sayac gecerli. }
  FTagCountsValid := tagsWere;
  { v4: ALTER KEY yalniz sifreleme bicimini degistirir; mantiksal icerik
    ayni -> ayni nesilde yeni taban. }
  EnsureLogBase(0, 'ALTER DATABASE KEY');
  finally
    FEngCs.Leave;
  end;
end;

{ --- v3.2: yonetim / otomatik sikistirma (H25 esdegeri) --- }

function TVdbBackendV3.ValBytes: Int64;
begin
  if FEng = nil then Exit(0);
  Result := Int64(FEng.Store.PageCount) * Int64(FEng.Store.PageSize);
end;

function TVdbBackendV3.GetDeadBytes: Int64;
begin
  if FEng = nil then Exit(0);
  { v3'te "olu" alan = freelist'teki sayfalar: silinen/guncellenen satirin
    bosalttigi sayfa yeniden kullanilabilir, ama VACUUM'a kadar dosyada
    durur. (Heap ici bosluk freelist'e donustugu anda burada sayilir.) }
  Result := Int64(FEng.Store.FreeCount) * Int64(FEng.Store.PageSize);
end;

function TVdbBackendV3.GetDataFileSize: Int64;
begin
  Result := ValBytes;
end;

function TVdbBackendV3.GetAutoCompactEnabled: Boolean;
begin
  Result := FAutoCompactOn;
end;

procedure TVdbBackendV3.SetAutoCompactEnabled(AValue: Boolean);
begin
  FAutoCompactOn := AValue;
end;

function TVdbBackendV3.GetAutoCompactRatio: Double;
begin
  Result := FAutoCompactRatio;
end;

procedure TVdbBackendV3.SetAutoCompactRatio(AValue: Double);
begin
  if AValue <= 0 then AValue := 0.35;
  if AValue > 1 then AValue := 1;
  FAutoCompactRatio := AValue;
end;

function TVdbBackendV3.GetAutoCompactMinBytes: Int64;
begin
  Result := FAutoCompactMinBytes;
end;

procedure TVdbBackendV3.SetAutoCompactMinBytes(AValue: Int64);
begin
  if AValue < 0 then AValue := 0;
  FAutoCompactMinBytes := AValue;
end;

function TVdbBackendV3.GetAutoCompactCount: Int64;
begin
  Result := FAutoCompactCount;
end;

function TVdbBackendV3.GetLastAutoCompactError: string;
begin
  Result := FLastAutoCompactError;
end;

function TVdbBackendV3.GetLastCommitProblem: string;
begin
  { Yazma noktalari FEngCs altinda; okuma da ayni kilitle serilestirilir. }
  FEngCs.Enter;
  try
    Result := FLastCommitProblem;
  finally
    FEngCs.Leave;
  end;
end;

function TVdbBackendV3.AutoCompactBody(out OldBytes, NewBytes: Int64;
  MaxDeadRatio: Double; MinBytes: Int64): Boolean;
var
  sz, dead: Int64;
begin
  Result := False;
  OldBytes := 0;
  NewBytes := 0;
  if FEng = nil then Exit;
  if BatchOpen then Exit;      // parti icinde VACUUM olmaz (veri kaplamada)
  sz := ValBytes;
  if sz <= 0 then Exit;
  if sz < MinBytes then Exit;
  dead := GetDeadBytes;
  if dead <= 0 then Exit;
  if (Double(dead) / Double(sz)) < MaxDeadRatio then Exit;
  Compact(OldBytes, NewBytes);
  Result := True;
end;

function TVdbBackendV3.AutoCompact(out OldBytes, NewBytes: Int64;
  MaxDeadRatio: Double; MinBytes: Int64): Boolean;
begin
  Result := AutoCompactBody(OldBytes, NewBytes, MaxDeadRatio, MinBytes);
end;

function TVdbBackendV3.MaybeAutoCompact: Boolean;
// H25: commit tamamlandiktan SONRA. Karar O(1); yalniz esik asilirsa dosya
// bir kez bastan yazilir. Hata commit'i BOZMAZ (veri zaten fsync'li);
// yalnizca LastAutoCompactError'a yazilir.
//
// v3.24: VACUUM moturu DEGISTIRIR (FEng yeni dosyayla yeniden kurulur).
// Basarili VACUUM her seyi fsync etmistir (Checkpoint(True) + yeni dosyanin
// yazimi), yani o ana kadar commit edilen veri DURABILDIR. Ama VACUUM'dan
// ONCE alinmis bir LSN yeni motorda ANLAMSIZDIR: yeni WAL bos oldugu icin
// FDurableLsn o LSN'e hicbir zaman ulasmaz. Cagiran bunu bilmek zorunda
// oldugundan sonuc dondurulur (True = VACUUM yapildi).
var
  o, n: Int64;
begin
  Result := False;
  if (not FAutoCompactOn) or FAutoCompactBusy then Exit;
  if BatchOpen or (FEng = nil) then Exit;
  if GetDeadBytes <= 0 then Exit;
  if ValBytes < FAutoCompactMinBytes then Exit;
  if (Double(GetDeadBytes) / Double(ValBytes)) < FAutoCompactRatio then Exit;
  FAutoCompactBusy := True;
  try
    try
      AutoCompactBody(o, n, FAutoCompactRatio, FAutoCompactMinBytes);
      Inc(FAutoCompactCount);
      FLastAutoCompactError := '';
      Result := True;
    except
      on E: Exception do
        FLastAutoCompactError := E.Message;
    end;
  finally
    FAutoCompactBusy := False;
  end;
end;

{ SKILL9 (Fix 9bx): `.gen` uzerindeki yazar rezervasyonu bir baska oturumun
  ACIK yazma islemi tarafindan tutuluyorsa bakim (VACUUM/Compact) hic
  baslamaz; SwapDbFileWith'in kullandigi ayni fail-closed yoklama ve ayni
  ret mesaji. FMaintenanceLockMs kadar 10 ms araliklarla denenir. }
procedure TVdbBackendV3.RequireNoOpenWriteTxn;
var
  genProbe: THandleStream;
  t0: QWord;
begin
  if not FileExists(FPath + '.gen') then Exit;
  genProbe := VDbOpenProbeStream(FPath + '.gen');
  try
    t0 := GetTickCount64;
    while not VDbLockStream(genProbe) do
    begin
      if GetTickCount64 - t0 >= QWord(FMaintenanceLockMs) then
        raise EVdbBackendV3.Create(
          'bakim kilidi alinamadi: acik bir yazma islemi var (' + FPath +
          '); ' + IntToStr(FMaintenanceLockMs) + ' ms beklendi, dosya ' +
          'DEGISTIRILMEDI. Islemleri bitirip yeniden deneyin');
      Sleep(10);
    end;
  finally
    { THandleStream.Free handle'i KAPATMAZ: kilidi acikca birakmazsak bu
      surec, `.gen` uzerindeki tam kilidi proses omru boyunca tutar ve
      sonraki her yazar rezervasyonu (checkpoint/commit) kendi kendine
      cakisir (olculen: ML1 tek surecte VACUUM "yazar rezervasyonu
      alinamadi"). SwapDbFileWith ile ayni desen. }
    VDbUnlockStream(genProbe);
    genProbe.Free;
  end;
end;

procedure TVdbBackendV3.SwapDbFile(const NewFilePath: string);
begin
  SwapDbFileWith(NewFilePath, FKey, FPassword, FHasPassword);
end;

{ v3.2: yeni kimlik bilgileriyle dosya degistirme. Basarisizlikta ESKI
  kimlik geri kurulur; aksi halde .bak'tan donen ESKI dosya yeni parolayla
  acilmaya calisilir ve backend FEng=nil ile kilitsiz kalirdi. }
procedure TVdbBackendV3.SwapDbFileWith(const NewFilePath: string;
  const AKey: TBytes; const APassword: string; AHasPassword: Boolean);
var
  bak, wal, idx, gen: string;
  gs: TFileStream;
  z: QWord;
  genOk: Boolean;
  oldKey: TBytes;
  oldPass: string;
  oldHas: Boolean;
  { v3.63 (SKILL5 7.1): bakim kilidi probe'u ve bekleme sayaci. }
  probe: THandleStream;
  genProbe: THandleStream;
  t0: QWord;
  bakimReddi: Boolean;
  liveDir, newDir: string;
  geriDonusFsync: Boolean;
  { F-47 (SKILL6 06): dizin girdisini kalici hale getirir. Basarisizlikta
    HATA verir: Unix'te fsync yapilamadiysa rename/silme cokme sonrasi
    kaybolabilir; "basarili" demek veri kaybi riskini gizler. }
  procedure FlushDir(const ADir, AWhat: string);
  begin
    if ADir = '' then Exit;
    if not VDbFlushDir(ADir) then
      raise EVdbBackendV3.Create(
        'dosya degistirme: dizin fsync basarisiz (' + AWhat + '): ' + ADir);
  end;
begin
  oldKey := FKey;
  oldPass := FPassword;
  oldHas := FHasPassword;
  bak := FPath + '.bak';
  wal := FPath + '.wal';
  idx := FPath + '.idx';
  liveDir := ExtractFileDir(FPath);
  newDir := ExtractFileDir(NewFilePath);
  probe := nil;
  genProbe := nil;
  bakimReddi := False;
  geriDonusFsync := True;
  { v3.63 (SKILL5 7.1) SURECLER ARASI BAKIM KILIDI.
    SORUN: buradaki `FEngCs` yalnizca SUREC ICI kilittir. Dosya degistirme
    canli dosyayi kapatip rename ederken, BASKA bir surec hala eski inode'u
    acik tutuyor olabilir; Linux'ta acik fd eski inode'a baglidir, yani o
    surec artik `.bak` inode'una yazar ve iki surec FARKLI fiziksel
    dosyalara yazar (sessiz veri kaybi).
    COZUM iki katmanli:
    (1) ACIK YAZMA ISLEMI: islem suresince `.gen` uzerindeki yazar
        rezervasyonu tutulur. O kilidi BIZIM MOTORUMUZ KAPANMADAN once
        yoklariz (asagidaki ilk blok). SIRA KRITIK: Unix'te Store.Close
        `.gen`i SILER (v3.32 tek dosya); motoru once kapatsak probe
        dosyayi hic bulamaz, kontrol sessizce atlanir ve acik bir islem
        commit etmek uzereyken bakim onu eski inode uzerinde yakalar
        (olculen Linux hatasi: Compact 24 ms'de basarili oldu, cocuk
        islem commit etti, 5 satir kayboldu).
    (2) ACIK OTURUM/HANDLE: motor kapandiktan sonra canli dosya uzerinde
        OS seviyesinde TAM kilit alinir; acik handle tutan her surec bu
        kilitle cakisir.
    Her iki kilit de `FMaintenanceLockMs` boyunca 10 ms araliklarla
    yoklanir; ALINAMAZSA degistirmeye BASLANMAZ (fail-closed). Kilitler yeni
    motor acilmadan hemen once birakilir: ayni surecte yeni handle'in
    kendi kilidi bizimkiyle cakisirdi; birakma ile motorun kilidi arasindaki
    mikro-pencere de fail-closed'dir (rakip once alirsa `Open` hata verir ve
    asagidaki `except` ESKI dosyayi geri kurar). }
  try
    t0 := GetTickCount64;
    if FileExists(FPath + '.gen') then
    begin
      genProbe := VDbOpenProbeStream(FPath + '.gen');
      while not VDbLockStream(genProbe) do
      begin
        if GetTickCount64 - t0 >= QWord(FMaintenanceLockMs) then
        begin
          bakimReddi := True;
          raise EVdbBackendV3.Create(
            'bakim kilidi alinamadi: acik bir yazma islemi var (' + FPath +
            '); ' + IntToStr(FMaintenanceLockMs) + ' ms beklendi, dosya ' +
            'DEGISTIRILMEDI. Islemleri bitirip yeniden deneyin');
        end;
        Sleep(10);
      end;
    end;
    FreeAndNil(FEng);
    FEng := nil;
    if FileExists(FPath) then
    begin
      probe := VDbOpenProbeStream(FPath);
      while not VDbLockStream(probe) do
      begin
        if GetTickCount64 - t0 >= QWord(FMaintenanceLockMs) then
        begin
          bakimReddi := True;
          raise EVdbBackendV3.Create(
            'bakim kilidi alinamadi: baska bir surec veritabanini acik ' +
            'tutuyor (' + FPath + '); ' + IntToStr(FMaintenanceLockMs) +
            ' ms beklendi, dosya DEGISTIRILMEDI. Diger oturumlari ' +
            'kapatip yeniden deneyin');
        end;
        Sleep(10);
      end;
    end;
    { v3.63 (SKILL5 7.1): `.gen` uzerindeki YAZAR REZERVASYONU yukarida,
      motor kapanmadan ONCE yoklandi — Unix'te Store.Close `.gen`i siler. }
    FKey := Copy(AKey, 0, Length(AKey));
    FPassword := APassword;
    FHasPassword := AHasPassword;
    if FileExists(bak) then DeleteFile(bak);
    if not RenameFile(FPath, bak) then
      raise EVdbBackendV3.Create('dosya degistirme: mevcut dosya .bak yapilamadi');
    { F-47 (SKILL6 06): `.bak` rename'i kalici olmali; aksi halde cokme
      sonrasi ne canli dosya ne .bak yerinde bulunabilir. }
    FlushDir(liveDir, 'eski dosya .bak yapildi');
    try
      if not RenameFile(NewFilePath, FPath) then
        raise EVdbBackendV3.Create('dosya degistirme: yeni dosya yerine konamadi');
      FlushDir(liveDir, 'yeni dosya yerine kondu');
      if newDir <> liveDir then
        FlushDir(newDir, 'yeni dosya kaynak dizinden cikti');
    except
      RenameFile(bak, FPath);
      raise;
    end;
    { Yeni dosyanin WAL'i ve dizini ESKI dosyaya aittir; asla kullanilmaz. }
    if FileExists(wal) then DeleteFile(wal);
    if FileExists(idx) then DeleteFile(idx);
    { Uretim sirasinda yeni dosyanin yaninda olusan gecici WAL/.idx de
      kalici olmamali: yoksa sonraki acilis onlari bu dosyaya ait sanar. }
    if FileExists(NewFilePath + '.wal') then DeleteFile(NewFilePath + '.wal');
    if FileExists(NewFilePath + '.idx') then DeleteFile(NewFilePath + '.idx');
    { F-47 (SKILL6 06): silinen yan dosyalar da dizin fsync'i ister; aksi
      halde cokme sonrasi ESKI WAL geri gelip yeni dosyaya uygulanabilir. }
    FlushDir(liveDir, 'eski WAL/.idx silindi');
    if newDir <> liveDir then
      FlushDir(newDir, 'gecici WAL/.idx silindi');
    { v3.63: `.gen` probe'u BURADA birakilir: asagida `.gen` baska bir
      handle'dan yazilir ve Windows'ta bayt aralik kilidi ayni surecte
      farkli handle'dan yapilan yazmayi da engeller (oz-kilitlenme). }
    if genProbe <> nil then
    begin
      VDbUnlockStream(genProbe);
      FreeAndNil(genProbe);
    end;
    { C-2: yeni dosyanin LSN uzayi bastan baslar; eski `.gen` dosyasindaki
      offset 8 durabil LSN'i bayat kalirsa AwaitDurable fsync'i ATLAR ve
      fsync edilmemis commit "durabil" onaylanir. Nesil sayacini (offset 0)
      KORU; yalniz durabil LSN alanini (offset 8) sifirla. .gen yoksa ya da
      16 bayttan kisaysa OpenEx alani zaten 0 ile olusturur/genisletir. }
    gen := FPath + '.gen';
    if FileExists(gen) then
    begin
      genOk := False;
      try
        gs := TFileStream.Create(gen, fmOpenReadWrite or fmShareDenyNone);
        try
          if gs.Size >= 16 then
          begin
            z := 0;
            gs.Position := 8;
            gs.WriteBuffer(z, 8);
            { Sifirlama da kalici olmali; aksi halde cokme sonrasi bayat
              deger geri gelebilir. }
            VDbFlushStream(gs);
          end;
          genOk := True;
        finally
          gs.Free;
        end;
      except
        genOk := False;
      end;
      if not genOk then
      begin
        { Baska surec .gen'i paylasiyor olabilir; silmek de basarisiz
          olabilir. Bayat durabil LSN ile DEVAM ETMEK yanlis "durabil"
          onayi uretir; acik hata ver (cagiran .bak'tan geri doner). }
        if not DeleteFile(gen) then
          raise EVdbBackendV3.Create(
            'dosya degistirme: .gen durabil LSN sifirlanamadi');
      end;
    end;
    { F-47 (SKILL6 06): .gen iceriginin sifirlanmasi/silinmesi de kalici
      olmali; bayat durabil LSN cokme sonrasi fsync'i atlatir. }
    FlushDir(liveDir, '.gen durabil LSN sifirlandi');
    { v3.63: bakim kilidi, yeni motor acilmadan BIRAKILIR (bkz. ustteki
      yorum). Buradan sonra koruma motorun kendi `LockExclusive` kilididir. }
    if probe <> nil then
    begin
      VDbUnlockStream(probe);
      FreeAndNil(probe);
    end;
    FEng := NewEngine(FPath);
    try
      FEng.Open(False);
    except
      FreeAndNil(FEng);
      raise;
    end;
    { Turetilmis ham anahtar (parola modunda da) yeni dosyaya aittir. }
    FKey := Copy(FEng.Store.Key, 0, Length(FEng.Store.Key));
    { v3.44: dosya degisiminden sonra sert WAL tavani yeniden uygulanir. }
    FEng.WalMaxBytes := FWalMaxBytes;
    { v3.1: icerik degismis olabilir (RESTORE/REKEY) -> sayac guvenilmez.
      VACUUM cagirani (Compact) anahtar kumesinin AYNI oldugunu dogrular ve
      bayragi geri kurar. Harita SILINMEZ: bayrak False iken yazma yolu onu
      kirletmez, ilk COUNT isteginde tam taramayla yeniden kurulur. }
    FEng.OnTagSummary := GetTagSummary;
    FTagCountsValid := False;
  except
    { v3.63: probe her durumda serbest birakilir. }
    if genProbe <> nil then
    begin
      VDbUnlockStream(genProbe);
      FreeAndNil(genProbe);
    end;
    if probe <> nil then
    begin
      VDbUnlockStream(probe);
      FreeAndNil(probe);
    end;
    { Yarim kalan degistirmede .bak'tan ve ESKI kimlikle don. }
    if FEng = nil then
    begin
      FKey := oldKey;
      FPassword := oldPass;
      FHasPassword := oldHas;
      try
        if FileExists(bak) then
        begin
          if FileExists(FPath) then DeleteFile(FPath);
          RenameFile(bak, FPath);
          { F-47 (SKILL6 06): geri donus rename'i de kalici olmali. Burada
            hata YUKSELTILMEZ (zaten hata yolundayiz); sonuc yalniz
            yutulmaz, asagidaki hata metni basarisizliga gore secilir. }
          geriDonusFsync := VDbFlushDir(liveDir);
        end;
        if FileExists(FPath) then
        begin
          FEng := NewEngine(FPath);
          FEng.Open(False);
          FEng.OnTagSummary := GetTagSummary;
          FTagCountsValid := False;
        end;
      except
        on E2: Exception do
        begin
          FreeAndNil(FEng);
          { v3.43 DUZELTME (olculen hata): geri donus de patlarsa sessiz
            kalmak backend'i FEng=nil ile birakirdi; acik hata ver. }
          { v3.63: islem BAKIM KILIDI yuzunden reddedildiyse ana neden
            odur; eski dosyanin geri kurulamamasinin nedeni de genellikle
            kilidi tutan diger surectir. Mesajda ikisi de korunur. }
          if bakimReddi then
            raise EVdbBackendV3.Create(
              'bakim kilidi alinamadi ve eski motor yeniden acilamadi: ' +
              E2.ClassName + ': ' + E2.Message);
          raise EVdbBackendV3.Create(
            'dosya degistirme basarisiz ve eski dosya geri kurulamadi: ' +
            E2.ClassName + ': ' + E2.Message);
        end;
      end;
      if FEng = nil then
      begin
        if bakimReddi then
          raise EVdbBackendV3.Create(
            'bakim kilidi alinamadi: baska bir surec veritabanini acik ' +
            'tutuyor (' + FPath + '); dosya DEGISTIRILMEDI');
        raise EVdbBackendV3.Create(
          'dosya degistirme basarisiz: eski dosya geri kurulamadi: ' + FPath);
      end;
      { F-47 (SKILL6 06): eski dosya geri kuruldu AMA geri donus rename'i
        dizin fsync'i ile kalici hale getirilemedi. Bilmek onemli: cokme
        sonrasi bu geri donus kaybolabilir. Sessizce yutmak yerine yukari
        tasinir (islem zaten basarisiz; veri kaybi riski gizlenmez). }
      if not geriDonusFsync then
        raise EVdbBackendV3.Create(
          'dosya degistirme basarisiz ve geri donus rename''i kalici hale ' +
          'getirilemedi (dizin fsync): eski dosya acildi ancak cokme ' +
          'sonrasi kaybolabilir: ' + FPath);
    end;
    { v3.43 DUZELTME (olculen hata): bu `except` hatayi YUTUYORDU. Dosya
      degistirme (VACUUM/RESTORE/REKEY) basarisiz oldugunda cagiran basari
      saniyordu: Linux'ta VACUUM hicbir sey yapmadan "basarili" donuyor ve
      eski boyut bildiriliyordu. Simdi hata yukari tasinir. }
    raise;
  end;
end;

{ ==================================================== v4: gunluk / PITR }

type
  { Bir gunluk araligini ozetleyen ziyaretci. }
  TLogRangeVisit = class
  public
    Seen: Boolean;
    FirstSeq: Int64;
    FirstTs: Int64;
    LastSeq: Int64;
    LastTs: Int64;
    Applied: Int64;
    Reason: string;
    procedure Visit(const E: TVdbLogEntry);
  end;

procedure TLogRangeVisit.Visit(const E: TVdbLogEntry);
begin
  if E.Kind = VDBLOG_KIND_BASE then Exit;
  if not Seen then
  begin
    Seen := True;
    FirstSeq := E.Seq;
    FirstTs := E.TsMs;
  end;
  LastSeq := E.Seq;
  LastTs := E.TsMs;
end;

procedure TVdbBackendV3.LogReplayCb(const E: TVdbLogEntry);
begin
  if FReplayEng = nil then Exit;
  if E.Kind = VDBLOG_KIND_BASE then Exit;
  try
    if E.Kind = VDBLOG_KIND_DEL then
    begin
      FReplayEng.Delete(E.Key);
      FReplayLastSeq := E.Seq;
      FReplayLastTs := E.TsMs;
      Exit;
    end;
    { PUT: anahtar varsa guncelle, yoksa ekle. Ayni anahtarin birden fazla
      kaydi sirayla gelir (son kazanir). }
    if FReplayEng.Contains(E.Key) then
      FReplayEng.Update(E.Key, E.NewVal)
    else
      FReplayEng.Insert(E.Key, E.NewVal);
    FReplayLastSeq := E.Seq;
    FReplayLastTs := E.TsMs;
  except
    on Ex: Exception do
      FReplayErr := Format('anahtar $%.16x: %s', [E.Key, Ex.Message]);
  end;
end;

function TVdbBackendV3.LogSupported: Boolean;
begin
  Result := (FLog <> nil) and FLog.Enabled;
end;

function TVdbBackendV3.LogStatus: string;
begin
  if (FLog = nil) or (not FLog.Enabled) then
  begin
    Result := FLogProblem;
    if Result = '' then Result := 'degisim gunlugu kapali';
  end
  else
    Result := FLogProblem;   { bos = sorun yok }
end;

function TVdbBackendV3.LogRangeInfo(out MinSeq, MaxSeq: Int64;
  out MinTsMs, MaxTsMs: Int64; out BaseCount: Integer): Boolean;
var
  rd: TVdbLogReader;
  bases: TVdbLogBaseArray;
  v: TLogRangeVisit;
begin
  MinSeq := 0;
  MaxSeq := 0;
  MinTsMs := 0;
  MaxTsMs := 0;
  BaseCount := 0;
  Result := False;
  if not LogSupported then Exit;
  rd := TVdbLogReader.Create(FPath, FKey);
  try
    bases := rd.ListBases;
    BaseCount := Length(bases);
    if BaseCount > 0 then
    begin
      MinSeq := bases[0].Seq;
      MinTsMs := bases[0].TsMs;
      MaxSeq := bases[BaseCount - 1].Seq;
      MaxTsMs := bases[BaseCount - 1].TsMs;
    end;
    if BaseCount > 0 then
    begin
      { En son surumu bulmak icin SON tabandan ileri replay edilir. Ilk
        tabandan baslamak, arada olusan bir nesil kopmasinda (RESTORE /
        replika taban kurulumu) DURUR ve MaxSeq'i oldugundan kucuk
        bildirirdi; oysa kopmadan SONRAKI gruplar tam okunabilir. }
      v := TLogRangeVisit.Create;
      try
        rd.Replay(bases[BaseCount - 1].Seq, 0, 0, v.Visit, v.Applied, v.Reason);
        if v.Seen then
        begin
          MaxSeq := v.LastSeq;
          MaxTsMs := v.LastTs;
        end;
      finally
        v.Free;
      end;
    end;
    Result := (BaseCount > 0) or (MaxSeq > 0);
  finally
    rd.Free;
  end;
end;

function TVdbBackendV3.BuildLogSnapshotBody(TimestampMs, Version: Int64;
  const DestPath: string;
  out ActualTsMs, ActualSeq: Int64): Boolean;
var
  rd: TVdbLogReader;
  bases: TVdbLogBaseArray;
  i, pick: Integer;
  baseDir, srcBase: string;
  eng: TVdbPageEngine;
  early: Boolean;
  reason: string;
  applied: Int64;
begin
  ActualTsMs := 0;
  ActualSeq := 0;
  Result := False;
  if not LogSupported then
    raise EVdbBackendV3.Create('PITR: ' + LogStatus);
  if DestPath = '' then
    raise EVdbBackendV3.Create('PITR: hedef yol bos');
  rd := TVdbLogReader.Create(FPath, FKey);
  try
    bases := rd.ListBases;
    if Length(bases) = 0 then
      raise EVdbBackendV3.Create(
        'PITR: bu veritabani icin degisim gunlugu tabani yok ' +
        '(ilk taban acilista olusur)');
    { Hedefe uyan EN SON taban: zamani ve/veya surumu asmayan. }
    pick := -1;
    for i := 0 to Length(bases) - 1 do
    begin
      if (TimestampMs > 0) and (bases[i].TsMs > TimestampMs) then Continue;
      if (Version > 0) and (bases[i].Seq > Version) then Continue;
      pick := i;
    end;
    if pick < 0 then
      raise EVdbBackendV3.CreateFmt(
        'PITR: hedef (ts=%d, surum=%d) en eski tabandan once; ' +
        'en erken taban ts=%d surum=%d',
        [TimestampMs, Version, bases[0].TsMs, bases[0].Seq]);

    baseDir := IncludeTrailingPathDelimiter(rd.Dir) + 'base';
    srcBase := IncludeTrailingPathDelimiter(baseDir) + bases[pick].Name;
    if not FileExists(srcBase) then
      raise EVdbBackendV3.Create('PITR: taban imaji bulunamadi: ' + srcBase);
    AsOfCopyFile(srcBase, DestPath);
    { Hedef dosyanin ESKI yan dosyalari (wal/idx) yeni icerikle uyusmaz;
      temizlenmezlerse motor bayat indeksle acabilir. }
    if FileExists(DestPath + '.wal') then DeleteFile(DestPath + '.wal');
    if FileExists(DestPath + '.idx') then DeleteFile(DestPath + '.idx');

    eng := NewEngine(DestPath);
    try
      eng.Open(False);
    except
      eng.Free;
      raise;
    end;
    { P-184: PITR replay durumu (FReplayEng/Err/LastSeq/LastTs) nesne
      duzeyinde paylasilir; iki es zamanli Restore birbirinin motorunu
      ezerdi. Cagrilar yalnizca birbirini dislar. }
    FReplayCs.Enter;
    try
    FReplayEng := eng;
    FReplayErr := '';
    FReplayLastSeq := bases[pick].Seq;
    FReplayLastTs := bases[pick].TsMs;
    try
      early := rd.Replay(bases[pick].Seq, Version, TimestampMs, LogReplayCb,
        applied, reason);
      if FReplayErr <> '' then
        raise EVdbBackendV3.Create('PITR: ' + FReplayErr);
      if early and (Pos('nesil', reason) > 0) then
        raise EVdbBackendV3.CreateFmt(
          'PITR: gunlukte nesil kopmasi var, bu noktadan sonrasi ' +
          'kurtarilamaz (%s)', [reason]);
      eng.Commit(True);
      ActualTsMs := FReplayLastTs;
      ActualSeq := FReplayLastSeq;
      Result := True;
    finally
      FReplayEng := nil;
      try
        eng.Close;
      except
        { gecici hedef: kapanis hatasi sonucu bozmaz, dosya zaten yazildi }
      end;
      eng.Free;
    end;
    finally
      FReplayCs.Leave;
    end;
  finally
    rd.Free;
  end;
end;

function TVdbBackendV3.BuildLogSnapshot(TimestampMs, Version: Int64;
  const DestPath: string;
  out ActualTsMs, ActualSeq: Int64): Boolean;
begin
  Result := BuildLogSnapshotBody(TimestampMs, Version, DestPath,
    ActualTsMs, ActualSeq);
end;

function TVdbBackendV3.ScanAllAtLogTime(TableFilter: Integer;
  TimestampMs, Version: Int64;
  out Keys: TQWordArray; out Vals: TValArray;
  out ActualTsMs, ActualSeq: Int64): Boolean;
var
  tmp, tmpWal, tmpIdx: string;
  eng: TVdbPageEngine;
begin
  Keys := nil;
  Vals := nil;
  ActualTsMs := 0;
  ActualSeq := 0;
  Result := False;
  tmp := FPath + '.pitr' + IntToStr(GetProcessID) + '_' +
    IntToStr(InterlockedIncrement(GAsOfCounter));
  tmpWal := tmp + '.wal';
  tmpIdx := tmp + '.idx';
  eng := nil;
  try
    BuildLogSnapshotBody(TimestampMs, Version, tmp, ActualTsMs, ActualSeq);
    eng := NewEngine(tmp);
    try
      eng.Open(False);
    except
      try
        eng.SimulateCrash;
      except
      end;
      eng.Free;
      eng := nil;
      raise;
    end;
    { v3.9: FScan* backend genelinde; ScanAll/ScanAllAt ile ayni alanlar.
      Paylasilan tampon kilit altinda doldurulur (onceden kilitsizdi). }
    FEngCs.Enter;
    try
      FScanKeys := nil;
      FScanVals := nil;
      FScanN := 0;
      FScanCap := 0;
      FScanFilter := TableFilter;
      eng.ScanAll(AsOfCb);
      SetLength(FScanKeys, FScanN);
      SetLength(FScanVals, FScanN);
      Keys := FScanKeys;
      Vals := FScanVals;
      FScanKeys := nil;
      FScanVals := nil;
      FScanN := 0;
      FScanCap := 0;
    finally
      FEngCs.Leave;
    end;
    Result := True;
  finally
    if eng <> nil then
    begin
      try
        eng.Close;
      except
      end;
      eng.Free;
    end;
    if FileExists(tmpWal) then DeleteFile(tmpWal);
    if FileExists(tmpIdx) then DeleteFile(tmpIdx);
    { v3.16: gecici motor da <db>.gen sayac dosyasi olusturur. }
    if FileExists(tmp + '.gen') then DeleteFile(tmp + '.gen');
    if FileExists(tmp) then DeleteFile(tmp);
  end;
end;

function TVdbBackendV3.ArchiveLogSet(const DestDir: string): Int64;
var
  rd: TVdbLogReader;
  srcDir, dstDir, src, dst: string;
  sr: TSearchRec;
  n: Int64;
  a, b: TFileStream;

  procedure CopyOne(const ASrc, ADst: string);
  var
    x, y: TFileStream;
  begin
    if FileExists(ADst) then
      if not DeleteFile(ADst) then
        raise EVdbBackendV3.Create('ARCHIVE WAL: hedef silinemedi: ' + ADst);
    x := TFileStream.Create(ASrc, fmOpenRead or fmShareDenyNone);
    try
      y := TFileStream.Create(ADst, fmCreate);
      try
        y.CopyFrom(x, 0);
        VDbFlushStream(y);
        Inc(n, y.Size);
      finally
        y.Free;
      end;
    finally
      x.Free;
    end;
  end;

begin
  Result := 0;
  if not LogSupported then
    raise EVdbBackendV3.Create('ARCHIVE WAL: ' + LogStatus);
  rd := TVdbLogReader.Create(FPath, FKey);
  try
    srcDir := rd.Dir;
    if not DirectoryExists(srcDir) then
      raise EVdbBackendV3.Create('ARCHIVE WAL: gunluk dizini yok: ' + srcDir);
    dstDir := IncludeTrailingPathDelimiter(DestDir);
    ForceDirectories(dstDir);
    n := 0;
    if DirectoryExists(IncludeTrailingPathDelimiter(srcDir) + 'base') then
    begin
      ForceDirectories(dstDir + 'base');
      if FindFirst(IncludeTrailingPathDelimiter(srcDir) + 'base' + PathDelim +
        '*.odb', faAnyFile, sr) = 0 then
      begin
        repeat
          if (sr.Attr and faDirectory) = 0 then
          begin
            src := IncludeTrailingPathDelimiter(srcDir) + 'base' + PathDelim +
              sr.Name;
            dst := dstDir + 'base' + PathDelim + sr.Name;
            CopyOne(src, dst);
          end;
        until FindNext(sr) <> 0;
        FindClose(sr);
      end;
    end;
    if FindFirst(IncludeTrailingPathDelimiter(srcDir) + '*.vlog',
      faAnyFile, sr) = 0 then
    begin
      repeat
        if (sr.Attr and faDirectory) = 0 then
        begin
          src := IncludeTrailingPathDelimiter(srcDir) + sr.Name;
          dst := dstDir + sr.Name;
          CopyOne(src, dst);
        end;
      until FindNext(sr) <> 0;
      FindClose(sr);
    end;
    Result := n;
  finally
    rd.Free;
  end;
end;

{ ===================================================== v3.7: GUNLUK BUDAMA }

function TVdbBackendV3.GetLogPruneEnabled: Boolean;
begin
  Result := FLogPruneOn;
end;

procedure TVdbBackendV3.SetLogPruneEnabled(AValue: Boolean);
begin
  FLogPruneOn := AValue;
end;

function TVdbBackendV3.GetLogPruneKeepDays: Integer;
begin
  Result := FLogPruneDays;
end;

procedure TVdbBackendV3.SetLogPruneKeepDays(AValue: Integer);
begin
  if AValue < 0 then AValue := 0;
  FLogPruneDays := AValue;
end;

function TVdbBackendV3.GetLogPruneKeepBases: Integer;
begin
  Result := FLogPruneBases;
end;

procedure TVdbBackendV3.SetLogPruneKeepBases(AValue: Integer);
begin
  if AValue < 1 then AValue := 1;
  FLogPruneBases := AValue;
end;

function TVdbBackendV3.GetLastLogPruneError: string;
begin
  Result := FLogPruneErr;
end;

function TVdbBackendV3.LogPrune(out ADroppedSegments,
  ADroppedBaseFiles: Integer; out ABytesFreed: Int64;
  out AErr: string): Boolean;
var
  rd: TVdbLogReader;
  oldest, cut: Int64;
  pr: TVdbLogPruneResult;
  needBase: Boolean;
begin
  ADroppedSegments := 0;
  ADroppedBaseFiles := 0;
  ABytesFreed := 0;
  AErr := '';
  if not LogSupported then
  begin
    AErr := 'budama: ' + LogStatus;
    Result := False;
    Exit;
  end;
  if FReadOnly then
  begin
    AErr := 'budama: salt-okunur oturum';
    Result := False;
    Exit;
  end;
  FEngCs.Enter;
  try
    { Acik yazma islemi varken checkpoint/taban alinmaz: once bitirilmeli. }
    if BatchIsMine then
    begin
      AErr := 'budama: acik islem varken calistirilamaz';
      Result := False;
      Exit;
    end;
    if FLogPruneDays > 0 then
      cut := VdbLogNowMs - Int64(FLogPruneDays) * Int64(86400000)
    else
      cut := 0;
    needBase := False;
    if cut > 0 then
    begin
      oldest := 0;
      rd := TVdbLogReader.Create(FPath, FKey);
      try
        if rd.OldestGroupTsMs(oldest) and (oldest < cut) then
          needBase := True;
      finally
        rd.Free;
      end;
    end;
    if needBase then EnsureLogBase(0, 'budama tabani');
    Result := VdbLogPruneAt(FPath, cut, FLogPruneBases, pr, AErr, FKey);
    ADroppedSegments := pr.DroppedSegments;
    ADroppedBaseFiles := pr.DroppedBaseFiles;
    ABytesFreed := pr.BytesFreed;
    FLogPruneErr := AErr;
  finally
    FEngCs.Leave;
  end;
end;

{ ===================================================== v4: REPLIKASYON }

function TVdbBackendV3.ReplSupported: Boolean;
begin
  Result := (FLog <> nil) and FLog.Enabled;
end;

function TVdbBackendV3.ReplHealthy: Boolean;
begin
  { SK19-08: yetenek var + son hata yok + askida degil. FLogProblem,
    LogFinish/OpenChangeLog gibi yollarda dolar; kapatip yeniden acmak
    temizler (EnableChangeLog mevcut nesneyi yeniden kullanir). }
  { SK19-08: FLogSuspended YALNIZ uygulama sirasinda yerel yazimin
    gunluge islenmemesi icindir; ariza degildir. Saglik kararinda sayilmaz. }
  Result := (FLog <> nil) and FLog.Enabled and (FLogProblem = '');
end;

procedure TVdbBackendV3.DebugSetFaultAtLogFinish(AValue: Boolean);
begin
  FDebugFaultAtLogFinish := AValue;
end;

procedure TVdbBackendV3.ReplSuspendLog(ASuspend: Boolean);
begin
  if ASuspend then
  begin
    { Yarim kalmis bir yerel grup varsa kapatilmaz: iptal edilir. }
    if FLogInGroup then
    begin
      if FLog <> nil then FLog.AbortGroup;
      FLogInGroup := False;
    end;
  end;
  FLogSuspended := ASuspend;
end;

function TVdbBackendV3.ReplAppendGroup(const ARaw: TBytes;
  out AErr: string): Boolean;
var
  seq: Int64;
begin
  AErr := '';
  Result := False;
  if not ReplSupported then
  begin
    AErr := LogStatus;
    if AErr = '' then AErr := 'degisim gunlugu kapali';
    Exit;
  end;
  { SK19-08: gunluk ACKOlsa bile son yazim/fsync hatasi varsa yabanci grup
    KABUL EDILMEZ; aksi halde sagliksiz gunluge sessizce yazilmis olurdu. }
  if not ReplHealthy then
  begin
    AErr := LogStatus;
    if AErr = '' then AErr := 'degisim gunlugu sagliksiz';
    Exit;
  end;
  if BatchOpen then
  begin
    AErr := 'acik parti varken replika grubu eklenemez';
    Exit;
  end;
  seq := FLog.AppendForeignGroup(ARaw, FEng.Store.LSN);
  if seq <= 0 then
  begin
    AErr := FLog.LastError;
    if AErr = '' then AErr := 'gunluge eklenemedi';
    Exit;
  end;
  Result := True;
end;

{ ------------------------------------------------- SKILL13 replikasyon host }

function TVdbBackendV3.ReplLogKey: TBytes;
begin
  SetLength(Result, Length(FKey));
  if Length(FKey) > 0 then
    Move(FKey[0], Result[0], Length(FKey));
end;

function TVdbBackendV3.ReplDbId: QWord;
begin
  { DbId meta sayfadadir; motor kapaliyken 0 doner ve tasima baglamasi
    devre disi kalir (fail-closed degil, ama pratikte START/PUMP motor
    acikken cagrilir). }
  if FEng = nil then
    Result := 0
  else
    Result := FEng.Store.DbId;
end;

procedure TVdbBackendV3.ReplEnsureDurableLog;
begin
  { Replikasyon acikken degisim gunlugu DAYANIKLI olmak ZORUNDA: birincil
    commit'i standby'a ulasmadan kaybolmamali. }
  FDurableChangeLog := True;
  FDurableOnFlush := True;
  if FLog <> nil then
    FLog.SyncGroups := True;
end;

procedure TVdbBackendV3.ReplEnsureLogBase;
begin
  { R-62: ack'e bagli budama oncesi taze taban. Cagiran, acik islem
    olmadigini garanti eder (budama operasyonel bir bakim adimidir). }
  EnsureLogBase(0, 'replikasyon budama tabani');
end;

procedure TVdbBackendV3.ReplSetApply(AValue: Boolean);
begin
  { SK19-01: izin YALNIZ cagiran is parcacigina aittir. Ayni parcacik ic ice
    cagirirsa kapi yeniden girisli sayaci artirir; False tek kat indirir.
    BASKA bir parcacik False cagirirsa sahibin izni KAPANMAZ (dokunulmaz);
    boylece bir kullanici oturumu apply thread'inin iznini iptal edemez. }
  if AValue then
    FReplApplyGate.Enter
  else if FReplApplyGate.HeldByCurrentThread then
    FReplApplyGate.Leave;
end;

procedure TVdbBackendV3.ReplSetRole(ARole: TVdbReplRole; AEpoch: QWord);
begin
  FReplRole := ARole;
  FReplEpoch := AEpoch;
  { SK19-07: acik bir rol yazimi (START/STOP/PROMOTE, WritePolicy zaten
    basariyla tamamlandiktan sonra cagrilir) bozuk politika durumunu
    temizler; aksi halde dosya duzeltilse bile oturum yazmaya kapanik
    kalirdi. Sessiz onarim degil: rol dosyasi gecerli v2 olarak YENIDEN
    yazildi. }
  FReplPolicyErr := '';
  FReplPolicyBroken := False;
end;

procedure TVdbBackendV3.ReplGetRole(out ARole: TVdbReplRole;
  out AEpoch: QWord);
begin
  ARole := FReplRole;
  AEpoch := FReplEpoch;
end;

end.
