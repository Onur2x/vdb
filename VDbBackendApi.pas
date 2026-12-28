unit VDbBackendApi;

{ VDB v3 - Backend arayuzu (Sprint 2 / 2.1)

  Amac: SQL katmani (VDbTable / VDbSql / VDbExecutor) motorun SOMUT tipini
  (TVDb) degil bu arayuzu tanisin. Boylece ayni SQL kodu hem v2 motoru
  (satir-kayit dosyasi) hem v3 sayfa motoru uzerinde calisir.

  Bu birim BILEREK cok az seye bagimlidir (yalniz SysUtils): v3 backend'i
  v2 motorunu link etmeden derlenebilsin.

  ONEMLI - SAHIPLIK: arayuz referans saymaz. Uygulayan nesne cagiran
  tarafindan yaratilir ve yine cagiran tarafindan serbest birakilir.
  TVDb gibi dogrudan Create/Free ile yonetilen nesnelerin yasam dongusunu
  degistirmemek icin bilincli tercih: `_AddRef` -1 doner, `_Release` 0
  doner (hicbir sey yapmaz). Arayuzu bir degiskende tutarken nesneyi
  serbest birakmak cagiranin sorumlulugudur.
}

{$mode delphi}{$H+}

interface

uses
  SysUtils;

type
  TQWordArray = array of QWord;
  TValArray = array of TBytes;
  TLongWordArray = array of LongWord;
  TInt32Array = array of Integer;

  { R-26: satirin icindeki TABLO ID'yi cozucu. KV katmani satir bicimini
    BILMEZ; cozucuyu VDbTable saglar.
      >= 0 : bu kayit o tabloya ait satir
      -1   : satir degil (semaya benzer ozel kayit) -> filtre uygulanmaz
    P-38: PByte + uzunluk — TBytes refcount'u tetiklemez, ValBuf icindeki
    baytlara dogrudan isaret edilebilir. }
  TVDbRowTagFunc = function(PlainValue: PByte; ValueLen: Integer): Integer;

  { P-18a: sifir-kopya tarama geri cagrisi. Buf, motorun ic tamponuna
    isaret eder — YALNIZ cagri sirasinda gecerlidir, saklanmamali.
    False => tarama durur. }
  TVDbRawCb = function(Key: QWord; Buf: PByte; Len: Integer;
    User: Pointer): Boolean;

  { v3.3: sayfa numarasi veren ham tarama geri cagirimi (sayfa duzeyi zone
    map). v3: PageNo = satirin bulundugu heap sayfasi. }
  TVDbRawPageCb = function(Key: QWord; Buf: PByte; Len: Integer;
    PageNo: LongWord; User: Pointer): Boolean;

  { R-11: COMMIT oncesi geri-cagirim (deferrable kisit denetimi). }
  TDbCommitHook = procedure of object;

  { v3.2: SQL oturum kimligi (thread yerel) SORUCUSU. VDbCore kendi
    initialization'inda buraya VDbGetTxnSession'i baglar. Boylece v3
    backend'i v2 motorunu link etmeden ayni oturum kimligini gorur.
    Baglanmamissa 0 doner (= oturum yok; eski global davranis). }
  TVdbSessionIdFunc = function: Cardinal;

  { SKILL2 §20.2 (G2): onbellek metriklerinin MOTORDAN BAGIMSIZ tasiyicisi.
    `Supported=False` ise alanlar sifirdir ve cagiran (SHOW STATS) bu blogu
    yazmaz; v2 kendi okuma onbellegini ayri raporlar. }
  TVdbCacheStats = record
    Supported: Boolean;
    Hits, Misses: Int64;
    PoolPages, PoolUsed, DirtyPages: Integer;
    FlushCount, FlushPages: Int64;
    FlushLastMs: Integer;
    FlushTotalMs: Int64;
  end;

  { SKILL9 (Fix 2b): tam onbellek tazeleme bildirimi. Motor v3 tam
    tazeleme yaptiginda cagrilir; SQL sema onbellegi (TVTableDb) bu
    bildirimle kendi katalogunu tazeler. `User` cagiranin baglamidir.
    Geri cagrim motor kilitleri altinda calisir: yalnizca BAYRAK kurulmali;
    I/O, kilit alma veya istisna YASAK. v2 bu arayuzu UYGULAMAZ. }
  TVdbFullRefreshProc = procedure(User: Pointer);

  IVDbStoreRefreshNotify = interface
    ['{9F3C2A61-7B4E-4C58-9A11-6D2E8F0B4C73}']
    procedure SetFullRefreshHandler(AProc: TVdbFullRefreshProc; AUser: Pointer);
  end;

  { R-06: kilit teshisi. IVdbBackend'e metot EKLENMEZ; SHOW LOCKS yalniz bu
    opsiyonel arayuzu destekleyen motorlarda GERCEK sayilari raporlar.
    Desteklenmiyorsa 'n/a' yazilir - uydurma kilit tablosu URETILMEZ. }
  TVdbDiagLockInfo = record
    LockDepth: Integer;        // motor kapisi derinligi (0 = bos; herhangi oturum)
    LockMaxDepth: Integer;     // surec omrunde gorulmus en yuksek derinlik
    MaintenanceLockMs: Integer; // bakim kilidi zaman asimi (yapilandirma, ms)
  end;

  IVdbDiagHost = interface
    ['{A3D6F1B8-2C74-4E9A-8B31-5F0C2E7D9146}']
    { Salt okunur. KILIT ALMAZ, yazmaz. Boylece tanili bir kilit tutulurken
      bile bloklanmaz; karsiliginda deger en iyi caba bir anlik goruntudur
      (paylasilan derinlik alani senkron alinmadan okunur). }
    procedure DiagLockInfo(out AInfo: TVdbDiagLockInfo);
  end;

  { M11: yalnizca temel KV islemleri (transaction/WAL/indeks disarida). }
  IVDbKvStore = interface
    ['{6D8B2E71-4C1A-4F6E-9E3B-7A5C0D2F1A44}']
    procedure Put(Key: QWord; const Value: TBytes);
    function Get(Key: QWord; out Value: TBytes): Boolean;
    function Delete(Key: QWord): Boolean;
    procedure ScanAll(out Keys: TQWordArray; out Vals: TValArray;
      TableFilter: Integer);
  end;

  { SKILL16: depo anahtarinin SALT OKUNUR saglayicisi. R-06 geregi
    IVDbBackend'e metot EKLENMEZ; istege bagli yetenek AYRI arayuzdedir.
    Sifreli olay defteri amac-bagli anahtar turetmek icin ham anahtari
    buradan alir. Duz metin depoda bos dizi doner. }
  IVdbStoreKeyProvider = interface
    ['{7C1E4B92-3D5A-4F87-A6E2-9B0D5C3F8A21}']
    function GetStoreKey: TBytes;
  end;

  { SKILL25: toplu DML icin OPSIYONEL arayuz. IVDbBackend'e metot EKLENMEZ;
    bu yetenegi desteklemeyen motorlar eski satir-satir yola duser.
    Semantik satir-satir PutPtr/Get/Delete cagrilariyla BIREBIR aynidir;
    yalniz kilit/own-set alma ve kopyalama toplu yapilir. }
  IVdbBatchDml = interface
    ['{E7A1C4D2-5B38-4F6A-9C2E-8D1F3A7B6C54}']
    procedure BatchDeleteKeys(const Keys: array of QWord; out ADeleted: Integer);
    { BatchDeleteKeys ile ayni; ancak cagiran, yazma kumesinde bulunmayan
      her anahtarin motorda VAR oldugunu garanti eder (or. PK sirali
      onbellekten gelen aralik). Boylece anahtar basina varlik aramasi
      yapilmaz; kume icinde onceden eklenmis/silimmis anahtarlar yine
      kume kaydina gore ele alinir. Anahtarlar TEKILDIR (or. PK sirali
      aralik; ayni anahtar iki kez gelmez). }
    procedure BatchDeleteExistingKeys(const Keys: array of QWord;
      out ADeleted: Integer);
    procedure BatchGetFlat(const Keys: array of QWord; var Buf: TBytes;
      out Offs: array of Integer; out Lens: array of Integer;
      out HintPages: array of LongWord; out HintSlots: array of Integer);
    procedure BatchPutFlat(const Keys: array of QWord; var Buf: TBytes;
      const Offs: array of Integer; const Lens: array of Integer;
      const HintPages: array of LongWord; const HintSlots: array of Integer);
  end;

  { SKILL26 P1: toplu varlik sorgusu icin OPSIYONEL arayuz. IVDbBackend'e
    metot EKLENMEZ; Exists ile ayni karar (yazma kumesi + snapshot +
    okuma defteri + motor) tek kilit altinda toplu hesaplanir. }
  IVdbBatchExists = interface
    ['{B5C3E9A1-6D72-4E58-8F0A-1C94D2B76E35}']
    procedure ExistsMany(const Keys: array of QWord;
      var Flags: array of Boolean);
  end;

  { SKILL27 P2: satir INT kolon yamasi geri cagirimi. Satir bicimini
    yalnizca VDbTable bilir; motor hUCRE yukunu oldugu gibi verir.
    Donus False => bu satir hizli yol disi (eski bicim/bozuk) => toplu
    islem geri alinir ve cagiran yavas yola duser.
    Unchanged=True => satir degismedi (or. NULL + aritmetik); NewLen=0.
    Aksi halde yeni satir NewBuf'a yazilir (max buyume: eski + 64 bayt),
    NewLen doner. Geri cagirim yalniz okuma yapar; motoru degistirmez. }
  TVdbRowPatchFunc = function(OldData: PByte; OldLen: Integer;
    ColIdx: Integer; SetMode: Boolean; Op: Char; Operand: Int64;
    NewBuf: PByte; NewCap: Integer; out NewLen: Integer;
    out Unchanged: Boolean): Boolean;

  { SKILL27 P2: aralik INT UPDATE icin OPSIYONEL birlesik okuma+yama
    arayuzu. IVDbBackend'e metot EKLENMEZ. Tek dizin aramasi + tek sayfa
    gecisinde eski satir yukleri yamanir ve yazma kumesine duz (flat)
    yazim kumesi olarak eklenir; Commit ApplyBatch mevcut BatchPutWithOld
    + undo/tag/log yoluyla uygular. Yazma kumesi baska islemler iceriyorsa
    veya guvenli degilse False doner (cagiran eski yola duser). }
  IVdbBatchIntPatch = interface
    ['{C4A8E2F7-1B63-4D95-A7E8-3F52C9D16B08}']
    { InPages/InSlots: Keys ile ayni hizada konum ipuclari (Page=0 =>
      bilinmiyor). Ipucu sayfa/hucrede anahtar dogrulanarak kullanilir;
      tutmayan veya eksik olanlar dizin aramasina duser (sonuc ayni). }
    function PatchIntRows(const Keys: array of QWord;
      const InPages: array of LongWord; const InSlots: array of Integer;
      PatchFn: TVdbRowPatchFunc; ColIdx: Integer; SetMode: Boolean;
      Op: Char; Operand: Int64; out AUpdated: Integer): Boolean;
  end;

  { SKILL27 P2: toplu anahtar konumu sorgusu (opsiyonel ayri arayuz;
    IVDbBackend'e metot eklenmez). Pages/Slots Keys ile ayni hizada
    doldurulur; bulunamayan anahtar icin Page=0 / Slot=-1 kalir. }
  IVdbBatchLoc = interface
    ['{7D2F5B91-3A64-4C1E-9E57-6B0A8D24F3C9}']
    procedure GetLocations(const Keys: array of QWord;
      out Pages: TLongWordArray; out Slots: TInt32Array);
  end;

  { SKILL27 P3: konum ipuclarina dizin girdisi de ekler (Dirs = dirIdx+1;
    0 => bilinmiyor). IVDbBackend'e metot eklenmez. }
  IVdbBatchLocDir = interface
    ['{4A9D6C13-F2B8-4E77-A1C5-8D3E0B62F914}']
    procedure GetLocationsDir(const Keys: array of QWord;
      out Pages: TLongWordArray; out Slots: TInt32Array;
      out Dirs: TLongWordArray);
  end;

  { SKILL29: basarili bir toplu INSERT commit'inde heap'in yeni actigi
    anahtarlarin (sayfa, slot, dizin) ipuclarini SQL katmanina tasir.
    IVDbBackend'e metot eklenmez; yalniz bu oturumun son commit'ine aittir. }
  IVdbBatchInsertHints = interface
    ['{8F3C2A57-9B14-4D6E-B2A8-7C5E1F90D3A6}']
    function TakeInsertHints(out Keys: TQWordArray;
      out Pages: TLongWordArray; out Slots: TInt32Array;
      out Dirs: TLongWordArray): Boolean;
  end;

  { SKILL29: ayni on-ekli flat put kumesine toplu yeni anahtar ekler.
    Anahtarlar bu yazma kumesinde YENI ve TEKIL olmalidir (cagiran
    dogrular); kosullar saglanmazsa False doner ve cagiran satir-satir
    PutPtr yoluna duser. IVDbBackend'e metot eklenmez. }
  IVdbBatchFlatAppend = interface
    ['{C1F4A9D2-6B7E-4E38-9A51-3D8C2F6BE704}']
    function AppendFlatPutBatch(const Keys: array of QWord;
      const Data: TBytes; const Offs, Lens: array of Integer;
      out AAppended: Integer): Boolean;
  end;

  { SKILL31 §3: PK'si kesin artan ve tablodaki tum canli PK'lardan buyuk
    yeni satirlar icin cagiran, varlik sorgusunu atlayarak toplu flat put
    kumesine "yeni" isaretini verir. Yalniz yazar rezervasyonu bu islemde
    tutuluyorken ve kume kosullari uygunsa True doner; aksi halde False
    (cagiran normal ExistsMany yoluna duser). IVDbBackend'e metot eklenmez. }
  IVdbBatchFlatNew = interface
    ['{D8A7F2C4-91B6-4E3A-A5D0-6F14C9B2E871}']
    { AExpectedGen: cagiranin PK ordinal onbelleginin gordugu deposal
      nesil; backend'in canli nesli bununla ayni degilse (yabanci commit
      olmus olabilir) False doner. }
    function MarkFlatBatchKnownNew(const Keys: array of QWord;
      AExpectedGen: QWord): Boolean;
    function GetStoreGen(out G: QWord): Boolean;
  end;

  { SKILL27 P3: PK sirali aralik silmede PkOrd onbellegindeki konum/dizin
    ipuclarini motora tasir. Anahtarlar tekildir ve motorda var oldugu
    garanti edilir (BatchDeleteExistingKeys ile ayni sozlesme). }
  IVdbBatchDeleteHinted = interface
    ['{B6E2F708-5C41-4A93-9D1E-3F7A2C80D6B5}']
    procedure BatchDeleteExistingKeysHinted(const Keys: array of QWord;
      const HintPages: array of LongWord; const HintSlots: array of Integer;
      const HintDirs: array of LongWord; out ADeleted: Integer);
  end;

  { Motorun SQL katmanina sundugu tam yuzey. VDbTable'in bugun TVDb
    uzerinden yaptigi cagrilarin tamami burada; boylece motor degisir,
    ust katman degismez. }
  IVDbBackend = interface
    ['{B4E1C7A2-9F31-4D68-8E5A-2C7B1D904E56}']
    { --- temel kayit islemleri --- }
    procedure Put(Key: QWord; const Value: TBytes);
    { P-65: TBytes tahsisini atlayan yazim. EncodeRowInto gibi yeniden
      kullanilan tamponlardan dogrudan yazmak icin — satir basina 1 alloc +
      1 shrink gider. TBytes surumu bunu sarar; motor katmani (FEng.Insert/
      Update) zaten PByte overload'ina sahiptir. }
    procedure PutPtr(Key: QWord; Data: PByte; DataLen: Integer);
    function Get(Key: QWord; out Value: TBytes): Boolean;
    function Delete(Key: QWord): Boolean;
    function Exists(Key: QWord): Boolean;
    function Count: Integer;

    { --- tarama --- }
    procedure ScanAll(out Keys: TQWordArray; out Vals: TValArray;
      TableFilter: Integer = -1);
    function ScanRawIterAll(TableFilter: Integer;
      Cb: TVDbRawCb; User: Pointer): Boolean;
    { v3.3: sayfa numarali ham tarama. `Skip[i] <> 0` olan sayfalar hic
      acilmaz (sayfa duzeyi zone map budamasi). v3: desteklenir; v2:
      False doner (cagiran tam taramaya duser). }
    function ScanRawIterAllPaged(TableFilter: Integer;
      Skip: PByte; SkipCount: Integer;
      Cb: TVDbRawPageCb; User: Pointer): Boolean;
    { v3.3: veri iceriginin surum damgasi. Zone map onbellegi bu damgaya
      baglidir: damga degistiyse harita gecersizdir. v2: DataSeqValue. }
    function DataStamp: QWord;
    { R3: cagiran is parcacigi motor kilidini (v3: FEngCs) TUTUYOR mu?
      Tembel indeks insasi FIdxBuildCs'i FEngCs'ten SONRA alir; FEngCs
      tutulurken FIdxBuildCs istenirse baska bir is parcacigiyla ters
      cevrilme (ABBA) olusabilir. VDbTable bu bayrakla insayi atlar ve
      cagiran tam taramaya duser. v2: kilit yok -> her zaman False. }
    function EngineGateHeld: Boolean;
    { v3.1: tablo basina canli satir sayisi (O(1) olabilir). Tam tarama ile
      AYNI yuklem. Acik kaplama veya desteklenmeyen yol -> -1 (cagiran
      tarama yapar). v2: -1 (dogrulanmis onbellek TVDb tarafindadir). }
    function CountTable(TableFilter: Integer): Int64;

    { --- v3.2: AS OF (sayfa imajli WAL uzerinde anlik goruntu) ---
      v3: Sequence = WAL penceresindeki COMMIT sayisi (0 = WAL tabani, yani
      son checkpoint; 1 = ilk commit sonrasi). Sinir asilirsa son commit'e
      kirpilir ve gercekte uygulanan sayi ActualSequence'dedir. Anlik
      goruntu GECICI bir kopya uzerinde kurulur; canli dosyaya yazilmaz ve
      gecici dosyalar is bitince silinir. v2: False doner (mantiksal WAL
      yolu dogrudan VDbExecutor'dadir). }
    function ScanAllAt(TableFilter, Sequence: Integer;
      out Keys: TQWordArray; out Vals: TValArray;
      out ActualSequence: Integer): Boolean;

    { AS OF SEQUENCE icin ust sinir. v3: WAL penceresindeki commit sayisi.
      v2: mantiksal WAL kayit sayisi (WalRecordCount). }
    function AsOfMaxSequence: Integer;

    { --- islem / toplu yazim --- }
    procedure BeginBatch;
    procedure CommitBatch;
    procedure AbortBatch;
    procedure Flush;
    { P-58b: yazma kilidi disardan tutulabilsin diye. BeginWrite dosya
      kilidini alir; Flush icindeki AcquireWrite/ReleaseWrite ic ice giris
      sayacini artirip azaltir (FWriteDepth>0 hizli yolu). EndWrite kilit
      serbest birakilir. Tek INSERT + Flush yolunda 4 dosya kilidi
      syscall'indan 2'ye duser. }
    procedure BeginWrite;
    procedure EndWrite;
    function GetInBatch: Boolean;
    property InBatch: Boolean read GetInBatch;
    { v3.4: bu backend'de acik yazma islemi TEK mi? (0 veya 1 islem).
      Sema/DDL/SAVEPOINT gibi GLOBAL duruma dokunan islemler bunu ister.
      v2 tek yazici oldugu icin her zaman True doner. }
    function SoleWriter: Boolean;
    { v3.18: bu oturumun gordugu son commit sayaci (surecler arasi tazelik
      damgasi). Baska bir surec commit ettiginde artar. Sema katmani bunu
      kullanarak FTables'i yeniden yukler (v3.18: surecler arasi DDL).
      v2: 0 (tek surec; damga yok). }
    function StoreGenStamp: Int64;
    { SKILL12: TABLO BASINA durabil commit sayaci (disk indeks damgasi).
      Disk indeksinin hangi heap durumuna ait oldugunu surecler arasi
      karsilastirmak icin kullanilir. `.gen` yoksa 0 doner; bu durumda
      damga uyusmaz ve indeks yeniden insa edilir (bayat servis YOK).
      v2: 0 (v2'de disk indeksi yoktur). }
    function StoreScopeStamp(Scope: Integer): Int64;

    { --- v3.2: SAVEPOINT / ROLLBACK TO / RELEASE SAVEPOINT ---
      Sozlesme (v2 TVDb ile AYNI, R-02):
        * Acik parti yoksa UYGULAMA baslatilir (SQL standardi: SAVEPOINT
          ortuk islem acar); sonraki COMMIT/ROLLBACK onu kapatir.
        * Ayni isimde ikinci SAVEPOINT hata verir (EVDbException
          ecDuplicateSavepoint); backend bunu Boolean ile degil istisna
          ile bildirir, cunku cagiran SQL katmani mesaji aynen gecirir.
        * ROLLBACK TO hedef savepoint'i KORUR (SQLite davranisi; ayni
          noktaya tekrar donulebilir), ondan SONRAKI savepoint'leri atar.
        * RELEASE hedefi ve sonrakileri atar; veriyi COMMIT ETMEZ.
        * Islem Commit/Abort edilince tum savepoint'ler dusurulur. }
    procedure Savepoint(const Name: string);
    function RollbackToSavepoint(const Name: string): Boolean;  // False: yok
    function ReleaseSavepoint(const Name: string): Boolean;     // False: yok

    { --- v3.57: ORTUK STATEMENT KAPSAMI (statement atomikligi) ---
      Explicit transaction icinde bir DML cumlesi yarida hata verirse o
      cumlenin yazimlari kaplamada KALIYORDU ve sonraki COMMIT bunlari
      kalici hale getiriyordu. Bu uc metot cumle cevresinde ortuk bir
      savepoint acar/kapatir:
        * BeginStmtScope: acik yazma kumesi yoksa -1 (yapilacak is yok).
        * ReleaseStmtScope: basarili cumleden sonra, veri COMMIT EDILMEZ.
        * RollbackStmtScope: hata yolunda yalnizca bu cumlenin yazimlarini
          dusurur; onceki cumlelerin yazimlari korunur.
      Kimlik bulunamazsa (cumle icinde COMMIT/ROLLBACK) sessizce doner.
      v3 backend: gercek uygulama; v2 backend: -1 / bos (V2 dondurulmus,
      davranisi DEGISMEZ). }
    function BeginStmtScope: Integer;
    procedure ReleaseStmtScope(AId: Integer);
    procedure RollbackStmtScope(AId: Integer);

    { --- v3.2: ALTER DATABASE KEY (anahtar/parola rotasyonu) ---
      v3: dosya butunu yeni parola ile yeniden sifrelenir (eski kayitlar
      cozulur, yeni anahtarla yazilir; gecici dosya + atomik degistirme).
      v2: kayit duzeyi anahtar (.key) yeniden uretilir.
      Dosya sifresizse / parti acikken hata verir. }
    procedure Rekey(const NewPassword: string);

    { --- sema / sifreleme kancalari --- }
    function EnsureColumnKey: QWord;
    function ColumnKeyId: QWord;
    function ColumnKeyPath: string;
    { v3.2: dosyanin BUTUNU sifreli mi?
      v2: kayit seviyesi anahtar yuklu mu (TVDb.IsEncrypted).
      v3: sayfa dosyasi parola/anahtar ile sifreli mi (Store.Encrypted).
      Kolon sifrelemesi v3'te dosya sifrelemesine dayanir; bu yuzden
      TVTableDb ENCRYPTED kolon isteginde v3'te bunu arar. }
    function FileEncrypted: Boolean;
    procedure SetBeforeCommit(Proc: TDbCommitHook);

    { --- motor durumu (Sprint 2.7) --- }
    { Commit edilmemis yazma var mi (Flush karari icin). }
    function GetDirty: Boolean;
    property Dirty: Boolean read GetDirty;
    { P-DUR v2: Flush'ta fsync yapilsin mi? True = her autocommit yaziminda
      fsync (tam dayaniklilik, P-DUR sozlesmesi). False = fsync checkpoint'e
      ertelenir (SQLite synchronous=NORMAL). Olculen fark: fsync ~360 us/islem.
      v2: True (tek yazici, her yazimda fsync). }
    function GetDurableOnFlush: Boolean;
    procedure SetDurableOnFlush(AValue: Boolean);
    property DurableOnFlush: Boolean read GetDurableOnFlush write SetDurableOnFlush;
    { P-58c: tek surecli erisim. True ise dosya kilidi syscall'lari ve
      ust katman MREW kilidi atlanir (tek is parcacigi sozlesmesi).
      Varsayilan False. }
    function GetExclusiveAccess: Boolean;
    procedure SetExclusiveAccess(AValue: Boolean);
    property ExclusiveAccess: Boolean read GetExclusiveAccess write SetExclusiveAccess;
    { v3 tek yazar: karsilik yok (no-op). v2'de baska oturumun acik
      islemi bitene kadar bekler. }
    procedure WaitForeignTxn(ASessionId: Cardinal);
    { READ COMMITTED icin gorunurluk penceresini ilerletir. v3'te
      snapshot/MVCC yok: no-op. }
    procedure RefreshBatchSnapshot;
    { F-45 (SKILL6 01): SERIALIZABLE artik ISLEM bazlidir, backend genelinde
      paylasilan bir alan DEGILDIR. Cagiran, BEGIN'den hemen once bu metodu
      cagirir; backend bayragi O OTURUM icin saklar, `BeginBatch` yeni yazma
      kumesine kopyalar ve siler. `CommitBatch` YALNIZ kendi kumesindeki
      degeri okur. Boylece ayni backend'i paylasan iki baglanti (PG wire'da
      her baglanti ayni TVTableDb'yi kullanir) birbirinin izolasyon kararini
      ETKILEYEMEZ. v2: yok sayilir (v2 davranisi degismez). }
    procedure SetTxIsolation(ASerializable: Boolean);
    { Veri dosyasinin tam yolu (goreli yollarin cozumu icin). }
    function GetFilePath: string;
    property FilePath: string read GetFilePath;

    { v3.2: cok okuyucu / tek yazici.
      IsReadOnly: oturum salt-okunur acildi (paylasimli kilit); yazma
      cagrilari acik hata verir.
      BusyTimeoutMs: yazar kilidi icin bekleme (ms); 0 = bekleme yok. }
    function GetIsReadOnly: Boolean;
    property IsReadOnly: Boolean read GetIsReadOnly;
    function GetBusyTimeoutMs: Integer;
    property BusyTimeoutMs: Integer read GetBusyTimeoutMs;

    { Satir icindeki tablo kimligini cozen fonksiyon (R-26 filtresi). }
    procedure SetRowTagFunc(AValue: TVDbRowTagFunc);

    { Sprint 3.1: dosya butunlugu denetimi. v2'de TVDb.Verify, v3'te
      sayfa motorunun tam taramasidir (CRC + freelist + heap + tasma).
      Report: tek satir ozet veya hata nedeni. }
    function Verify(out Report: string): Boolean;

    { Sprint 3.2: tutarli yedek (tek .odb) ve geri yukleme. Yedek, checkpoint
      sonrasi sayfa imajlarinin bayt-bayt kopyasidir; geri yukleme kaynak
      dosyayi atomik olarak yerine koyar ve eski dosyayi .bak birakir. }
    procedure BackupTo(const DestPath: string);
    { P-181: artimli yedek. Taban yedek (`BasePath`) ile ayni veritabanina
      ait olmali; sonuc tek, kendi kendine yeterli .odb'dir. }
    procedure BackupIncrementalTo(const BasePath, DestPath: string;
      out PagesCopied, PagesTotal: LongWord);
    { P-181: VERIFY BACKUP. Yedek dosyasinin baslik/meta CRC/sayfa
      butunlugunu depoyu acmadan denetler. }
    function VerifyBackup(const Path: string; out Report: string): Boolean;
    procedure RestoreFrom(const SrcPath: string);

    { P-182: motor tanilama metrikleri (Prometheus satirlari). v3: onbellek
      isabet/iskalama, sayfa okuma/yazma, checkpoint sayaci + sureleri, WAL
      commit sayisi. v2: bos metin (kendi sayaclari GetMetricsText'te). }
    function MetricsText: string;

    { SKILL2 §20.2 (G2): onbellek metrikleri (isabet orani, kirli sayfa,
      flush sayisi/sayfa/sure). v3 gercek sayaclari doldurur; v2
      Supported=False doner (v2'nin kendi okuma onbellegi vardir). }
    function GetCacheStats: TVdbCacheStats;

    { Sprint 3.3: VACUUM - canli kayitlari yeni, sikisik bir dosyaya yazar
      ve atomik olarak yerine koyar. Bos sayfalar/olu baytlar dosyadan
      gercekten dusulur. Eski dosya .bak kalir. }
    procedure Compact(out OldBytes, NewBytes: Int64);

    { --- v3.2: v2 yonetim API esdegeri (H25 otomatik sikistirma) ---
      v2'de TVDb uzerinde bulunan ayarlar artik backend sozlesmesindedir;
      boylece v3 sayfa motorunda da ayni isimlerle calisir.
        DeadBytes      : geri kazanilabilir olu bayt (v3: serbest sayfa*4096)
        DataFileSize   : veri dosyasinin bayt boyutu
      Otomatik sikistirma commit'ten SONRA, yalniz esik asildiginda ve
      AutoCompactEnabled=True iken calisir (VARSAYILAN KAPALI). }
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
    { Esik asilmissa Compact calistirir; calistiysa True. }
    function AutoCompact(out OldBytes, NewBytes: Int64;
      MaxDeadRatio: Double; MinBytes: Int64): Boolean;

    property DeadBytes: Int64 read GetDeadBytes;
    property DataFileSize: Int64 read GetDataFileSize;
    property AutoCompactEnabled: Boolean read GetAutoCompactEnabled
      write SetAutoCompactEnabled;
    property AutoCompactRatio: Double read GetAutoCompactRatio
      write SetAutoCompactRatio;
    property AutoCompactMinBytes: Int64 read GetAutoCompactMinBytes
      write SetAutoCompactMinBytes;
    property AutoCompactCount: Int64 read GetAutoCompactCount;
    property LastAutoCompactError: string read GetLastAutoCompactError;

    { --- v4: MANTIKSAL DEGISIM GUNLUGU + PITR ---
      Gunluk, her commit'in satir duzeyi eski/yeni degerlerini
      <db>.log\ altinda tutar (segmentler + taban imajlari). Boylece
      "T anindaki / N surumundeki durum" yeniden kurulabilir.
      v3: her veritabani icin acilista KENDILIGINDEN acilir.
      v2: LogSupported=False; diger metotlar False doner ya da acik hata
      verir (sessiz yalan yok). }
    function LogSupported: Boolean;
    { Gunluk kapaliysa/bozuksa NEDENI (bos = sorun yok). }
    function LogStatus: string;
    { Gunlugun kapsadigi aralik. False: gunluk yok ya da henuz kayit yok.
      MinTsMs: en eski taban/grubun zamani; MaxTsMs: son grubun zamani.
      MinSeq/MaxSeq: kalici surum numaralari (AS OF VERSION ile ayni uzay). }
    function LogRangeInfo(out MinSeq, MaxSeq: Int64;
      out MinTsMs, MaxTsMs: Int64; out BaseCount: Integer): Boolean;
    { Hedef zamana/surume kadar olan TUTARLI durumu DestPath'e .odb olarak
      yazar (canli dosyaya DOKUNMAZ). Actual*: gercekte ulasilan nokta
      (hedef en son kayittan ileriyse kirpilir). }
    function BuildLogSnapshot(TimestampMs, Version: Int64;
      const DestPath: string;
      out ActualTsMs, ActualSeq: Int64): Boolean;
    { Gunlukteki hedef noktada tam tarama (anlik goruntu gecici dosyada
      kurulur, is bitince silinir; canli dosya READ-ONLY). }
    function ScanAllAtLogTime(TableFilter: Integer; TimestampMs, Version: Int64;
      out Keys: TQWordArray; out Vals: TValArray;
      out ActualTsMs, ActualSeq: Int64): Boolean;
    { Gunlugun TAMAMINI (tum taban imajlari + segmentler) DestDir'e kopyalar;
      kopyalanan bayt sayisini doner. Bu set tek basina arsivdir: baska bir
      makinede ayni araliga PITR yapilabilir. }
    function ArchiveLogSet(const DestDir: string): Int64;

    { --- v3.7: GUNLUK BUDAMA (retention) ---
      Politika: "N gun VEYA K taban imaji — hangisi daha uzun bir gecmis
      tutuyorsa". Sinir segment duzeyinde uygulanir: yalniz bastan kesintisiz
      ONEK silinir; aktif (en yeni) segment, en yeni taban ve ondan sonraki
      gruplar HER ZAMAN korunur. Bozuk/okunamayan segmentte budama durur.
      LogPruneEnabled=True iken checkpoint SONRASI otomatik calisir; once
      gerekliyse yeni taban imaji alinir (aksi halde eski segmentler
      kapsamasiz kalirdi). Varsayilan KAPALI (AutoCompactEnabled gibi).
      LogPrune: elle calistirir (bayragi beklemez).
      v2: degisim gunlugu yok -> LogPrune False + acik hata metni. }
    function GetLogPruneEnabled: Boolean;
    procedure SetLogPruneEnabled(AValue: Boolean);
    function GetLogPruneKeepDays: Integer;
    procedure SetLogPruneKeepDays(AValue: Integer);
    function GetLogPruneKeepBases: Integer;
    procedure SetLogPruneKeepBases(AValue: Integer);
    function LogPrune(out ADroppedSegments, ADroppedBaseFiles: Integer;
      out ABytesFreed: Int64; out AErr: string): Boolean;
    function GetLastLogPruneError: string;
    property LogPruneEnabled: Boolean read GetLogPruneEnabled
      write SetLogPruneEnabled;
    property LogPruneKeepDays: Integer read GetLogPruneKeepDays
      write SetLogPruneKeepDays;
    property LogPruneKeepBases: Integer read GetLogPruneKeepBases
      write SetLogPruneKeepBases;
    property LastLogPruneError: string read GetLastLogPruneError;

    { --- v4: REPLIKASYON (mantiksal gunluk tasima) ---
      Model: birincil (primary) her commit'in mantiksal grubunu tasima
      dizinine yazar; ikincil (standby) bu gruplari KENDI motoruna uygular.
      Uygulama grup basina TEK motordur (atomik): yarim grup sizmaz.
      Replika uzerinde uygulanan degisiklikler yerel gunluge YENIDEN
      numaralandirilarak eklenir (her dugumun kendi seq uzayi).
      v2: ReplSupported=False; diger metotlar acik hata verir. }
    function ReplSupported: Boolean;
    { Yerel gunluge yazimi gecici kapatir (replika uygulama penceresi). }
    procedure ReplSuspendLog(ASuspend: Boolean);
    { Yabanci bir veri grubunu (ham baytlar) yerel gunluge ekler.
      Seq alanlari yerel siraya cevrilir; END kaydinin motor LSN'i canli
      LSN'dir. AErr: hata nedeni. Basarida True. }
    function ReplAppendGroup(const ARaw: TBytes; out AErr: string): Boolean;
  end;

  { v3.2: IVDbKvStore'un IVdbBackend uzerinden uygulanmasi. v2'de TVDb
    adaptoru (VDbCore.TVDbKvStore) vardi; artik motor SOMUT tipi taninmadan
    da ayni arayuz kullanilabilir. Nesne backend'i SAHIPLENMEZ. }
  { Opsiyonel okuma kapisi: cok satirli okuma dongulerinde motor kapisini
    (v3: FEngCs -> paylasimli dosya kilidi + tazelik denetimi) dongu boyunca
    BIR KEZ tutar. Ayni thread'de ic ice Get cagrilari hizli yola girer;
    boylece satir basina OS kilidi maliyeti olusmaz. v2 desteklemez. }
  IVdbReadGate = interface(IInterface)
    ['{7C2E9B10-4D6A-4F58-9A21-3E5D8C1B7F64}']
    procedure EnterReadGate;
    procedure LeaveReadGate;
  end;

  EVdbBackendApi = class(Exception);

  TVdbBackendKvStore = class(TInterfacedObject, IVDbKvStore)
  private
    FBe: IVdbBackend;
  public
    constructor Create(ABe: IVdbBackend);
    procedure Put(Key: QWord; const Value: TBytes);
    function Get(Key: QWord; out Value: TBytes): Boolean;
    function Delete(Key: QWord): Boolean;
    procedure ScanAll(out Keys: TQWordArray; out Vals: TValArray;
      TableFilter: Integer);
  end;

var
  { VDbCore baglar; nil ise oturum kimligi 0 sayilir. }
  VdbSessionIdFunc: TVdbSessionIdFunc = nil;

{ Etkin SQL oturum kimligi (0 = yok). Butun backend'ler ayni kaynagi
  kullanir; boylece v2/v3 davranisi ayni kalir. }
function VdbBackendSessionId: Cardinal;

implementation

function VdbBackendSessionId: Cardinal;
begin
  if Assigned(VdbSessionIdFunc) then Result := VdbSessionIdFunc()
  else Result := 0;
end;
{ ------------------------------------------------- TVdbBackendKvStore }

constructor TVdbBackendKvStore.Create(ABe: IVdbBackend);
begin
  inherited Create;
  if ABe = nil then
    raise EVdbBackendApi.Create('TVdbBackendKvStore: backend nil');
  FBe := ABe;
end;

procedure TVdbBackendKvStore.Put(Key: QWord; const Value: TBytes);
begin
  FBe.Put(Key, Value);
end;

function TVdbBackendKvStore.Get(Key: QWord; out Value: TBytes): Boolean;
begin
  Result := FBe.Get(Key, Value);
end;

function TVdbBackendKvStore.Delete(Key: QWord): Boolean;
begin
  Result := FBe.Delete(Key);
end;

procedure TVdbBackendKvStore.ScanAll(out Keys: TQWordArray;
  out Vals: TValArray; TableFilter: Integer);
begin
  FBe.ScanAll(Keys, Vals, TableFilter);
end;

end.
