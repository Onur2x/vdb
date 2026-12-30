unit VDbTable;

{ V2 tablo katmani: VDb (UInt64->Bytes) ustunde tablo.
  key = FNV1a64(lower(table)+#0+pk)  (ust $FFFFFF0000000000 araligi ayrilmis, sema icin)
  value = [u16 tableId][u16 pkLen][pk][u16 colCount] + colCount kez: [u8 ctype][i32 vlen][vbytes]  (vlen=-1 => NULL)
  katalog tek dosyada: ayrilmis VDB_SCHEMA_KEY altinda KV kaydi olarak, fsync'li
  ctype: 0=int64, 1=float64, 2=str utf8, 3=bool
}

{$mode delphi}

interface

uses
  Classes, SysUtils, SyncObjs, Generics.Collections, VDbCore, VDbCrypt, VDbErr,
  VDbBackendApi, VDbBackendV2,
  VDbText, VDbTypes, VDbSkipList, VDbBTree, VDbDiskIdx;

type
  // Use Pointer for TSqlSelectStmt parameters to avoid circular dependency with VDbAst
  // VDbText: F-18 ifade indeksi (LOWER/UPPER/LENGTH) - bagimsiz birim,
  // dongu riski yok (VDbText hicbir motor birimini kullanmaz).
  PDummy = ^Integer; // dummy to satisfy type section

const
  VCT_INT = 0;
  VCT_FLOAT = 1;
  VCT_STR = 2;
  VCT_BOOL = 3;
  VCT_DATE = 4;     // ISO yyyy-mm-dd metin
  VCT_DATETIME = 5; // ISO yyyy-mm-dd hh:nn:ss metin
  VCT_TIME = 6;     // ISO hh:nn:ss metin
  // Ã‡ok kolonlu indeks anahtarlarÄ±nÄ±n ayÄ±rÄ±cÄ±sÄ± (yalnÄ±zca bellekte)
  VDB_IDX_SEP = #1;
  VCT_BLOB = 7;     // ham byte
  // F2-12: ON DELETE/UPDATE CASCADE zinciri ozguc doner (Delete ->
  // CheckRestrict -> Delete -> ...). CYCLE varsa (a -> b -> a) sonsuza
  // kadar doner (yigin tasmasi + sinirsiz silme). Azami derinlik.
  VDB_MAX_CASCADE_DEPTH = 32;
  { SKILL22 §2 (P1-A): rollback indeks undo gunlugu boyut siniri. Gunluk
    bundan fazla kayit tutarsa GUVENLI yola (tam yeniden insa) donulur;
    yarim rollback birakilmaz. ~500k kayit ~60 MB. }
  VDB_IDX_UNDO_MAX = 500000;

  // Sema tek dosyada: katalog ayrilmis key altinde KV icinde durur.
  // 0 kullanilir cunku VDbHashKey asla 0 uretmez (bak: asagida).
  VDB_SCHEMA_KEY: QWord = 0;
  VDB_SCHEMA_TAG = 'VSCH1';

  { P-147: toplu DML (DeleteWhere/UpdateWhere) on-okuma penceresi kapi
    kancasi. Yalnizca test kapisi (genchk) tarafindan atanir; nil iken
    maliyet iki isaretci denetimidir. Asamalar VDbExecutor'daki
    VdbDmlProbe ile ayni anlamdadir:
      VDB_TABLE_DML_PROBE_BEFORE = aday/tarama okumasindan hemen once
      VDB_TABLE_DML_PROBE_AFTER  = okumadan hemen sonra, yazimdan once }
  VDB_TABLE_DML_PROBE_BEFORE = 0;
  VDB_TABLE_DML_PROBE_AFTER  = 1;

type
  TVdbTableDmlProbe = procedure(Stage: Integer) of object;

var
  { P-147: nil iken uretim yolu degismez. }
  VdbTableDmlProbe: TVdbTableDmlProbe = nil;

type
  { Sprint A (3.3): ON CONFLICT DO UPDATE yolunda YETKI/RLS/TRIGGER
    uygulamak icin cagiran (VDbExecutor) tarafindan verilen geri cagri.
    Var olan satir guncellenirken uupBeforeUpdate (yazimdan ONCE) ve
    uupAfterUpdate (yazimdan SONRA) ates edilir; cakisma YOKSA yazimdan
    once uupInsertCheck cagrilir. ANewVals tam tablo kolon sirasindadir ve
    BEFORE UPDATE tetikleyicisi tarafindan degistirilebilir. }
  TUpsertNotifyPhase = (uupBeforeUpdate, uupAfterUpdate, uupInsertCheck);
  TUpsertNotify = procedure(APhase: TUpsertNotifyPhase;
    const AOldVals: TStrArray; var ANewVals: TStrArray) of object;
  { SKILL26 P1: hizli literal INSERT dongusunde iptal denetimi icin
    executor'un TickAbort geri cagrisi. }
  TFastInsertCancelProc = procedure of object;

type
  TIdxDef = record
    Name: string;   // lower-case
    Col: Integer;   // TTableDef.Cols indexi (ILK kolon = Cols[0], geri uyum)
    Cols: array of Integer; // indeks kolonlari (cok kolonlu indeks)
    // F2-23: CREATE UNIQUE INDEX. Sema satirinda indeks adi "!" onekiyle
    // yazilir; eski kayitlarda onek yoksa UNIQUE degildir (geri uyum).
    Uniq: Boolean;
    // F-17: PARTIAL INDEX â€” "CREATE INDEX ix ON t(c) WHERE <kosul>".
    // Bos = normal indeks (tum satirlar). Dolu ise yalnizca kosulu
    // SAGLAYAN satirlar indekslenir. Sema satirinda hex(kosul metni)
    // olarak saklanir (ayirici '|' ile birlestirilir).
    Predicate: string;
    // F-18: EXPRESSION INDEX — "CREATE INDEX ix ON t(LOWER(ad))".
    // Bos = normal (kolon) indeks. Dolu ise indeks anahtari bu ifadenin
    // satir basina hesaplanan degeridir ve TIdxDef.Col gecersizdir (-1).
    // Sema satirinda '|' onekiyle hex(ifade metni) saklanir.
    ExprText: string;
    // F-19: COVERING INDEX — "CREATE INDEX ix ON t(a) INCLUDE (b, c)".
    // INCLUDE edilen kolonlar ANAHTAR DEGILDIR: siralamaya, aralık
    // taramasina ve UNIQUE denetimine girmez; yalnizca indeks girdisinin
    // icinde tasinir (index-only scan icin). Bos = covering degil.
    Incl: array of Integer;
    // R-22 Full: CREATE INDEX CONCURRENTLY. True = indeks HENUZ GECERLI
    // DEGIL: ya arka plan insasi suruyor ya da yarida kaldi (basarisiz
    // CONCURRENTLY insasi, PostgreSQL'deki gibi INVALID birakilir).
    // Okuma yollari (planlayici/unique/bakim) bu indeksi ATALAR; yazmalar
    // bekleyen islem olarak indeksi beslemeye DEVAM EDER (finalize'daki
    // catch-up kaynagi). Semada indeks adina '?' oneki olarak yazilir.
    Invalid: Boolean;
  end;
  TIdxEntry = record
    Key: string;    // kolon degeri (string form)
    Pk: string;
    // F-19: INCLUDE kolonlarinin degerleri (uzunluk-oneki kodlama, VDbIdxJoin
    // ile ayni). Anahtardan BAGIMSIZ: sorgu satiri indeksten okunabilir.
    Cov: string;
  end;
  TIdxEntries = array of TIdxEntry;
  // Bekleyen indeks islemi.
  //   Kind = 0 (VDBIKS_SET) : bu satir icin indeks anahtari artik Key'dir
  //   Kind = 1 (VDBIKS_DEL) : bu satir indeksden TAMAMEN kalkiyor
  //
  // ONCEDEN "IdxDel(eski) + IdxAdd(yeni)" FARKLARI kaydediliyordu; bu
  // bicimde flush, eski degerin dogru bilinmesine bagimli oluyordu ve
  // batch icinde bir satir arka arkaya guncellendiginde eski deger
  // bayat kalinca indeks BIR KAYIPTAN fazla (mukerrer) girdi birakiyordu.
  // Simdi her satir icin SADECE GUNCEL DURUM yaziliyor; islem sirasi ve
  // eski deger onemsiz hale gelir -> her (Pk) icin tam bir girdi garanti.
  TIdxOp = record
    Key: string;
    Pk: string;
    IsDel: Boolean;
    Cov: string;      // F-19: INCLUDE kolon degerleri
  end;
  TIdxOps = array of TIdxOp;

  { SKILL22 §2 (P1-A): rollback icin indeks undo gunlugu.
    ONCEDEN AbortBatch, geri alinan islemin dokundugu indeksleri VERIDEN
    yeniden kuruyordu (BuildOneIndex, O(N) her indeks). 1M satirda tek
    satir UPDATE + ROLLBACK ~40 s suruyordu. Artik her indeks mutasyonu
    once PRE-IMAGE'i ile kaydedilir; rollback bu kayitlari TERSTEN uygular.

    Kind:
      0 = SKIP_ADDED   : skiplist'e (Key,Pk,Cov) eklendi  -> undo = Remove
      1 = SKIP_REMOVED : skiplist'ten (Key,Pk,Cov) silindi -> undo = Insert
      2 = UNIQ_SET     : FIdxUniq[Key] Pk yapildi          -> undo = eski haline
                         (PrevPk bos ise anahtar silinir)
    Kayit sirasi tersine cevrilerek uygulanir; ayni (KeyPos, Key, Pk) icin
    yalniz ILK pre-image tutulur (idempotent). }
  TIdxUndoEntry = record
    Kind: Byte;
    KeyPos: Int64;
    Key: string;
    Pk: string;
    Cov: string;
    PrevPk: string;
    HadPrev: Boolean;
  end;
  TIdxUndoEntries = array of TIdxUndoEntry;

  { H3: indeksin kanonik hizi. Siralanmis dizi yerine skiplist tutulur;
    dizi yalnizca eski (cold) okuma yollari icin tembel malzeme cache'idir. }
  TIdxSkipCmp = class
  public
    Ctype: Byte;
    Ctypes: TByteArray;
    IsMulti: Boolean;
    function FullCompare(const A, B: TVDbSkipEntry): Integer;
    function FullCompareRaw(const AKey, AValue, BKey, BValue: string): Integer;
    function LeadCompare(const AKey, BKey: string): Integer;
    function ExactCompare(const AKey, BKey: string): Integer;
  end;

  { R1: TInterfacedObject tabani REFERANS SAYIMI icindir. FSkipIdx sozlugu
    bir TABAN referans tutar (_AddRef, insa sonrasi); TryGetIdxSource ise
    dondurdugu TIdxSource.Keep alanina bir referans daha ekler. Boylece
    okuyucu kaynagi yinelerken baska bir yol indeksi kaldirsa bile nesne
    son okuyucu birakana kadar yasamaya devam eder (use-after-free yok).
    Sozlukten cikarma .Free degil _Release cagirmalidir. }
  TIdxSkip = class(TInterfacedObject)
  public
    List: TVDbBTree;
    Cmp: TIdxSkipCmp;
    constructor Create(ACtype: Byte; const ACtypes: TByteArray);
    destructor Destroy; override;
    procedure LoadFromEntries(const E: TIdxEntries);
    function Add(const Key, Pk, Cov: string): Boolean;
    function Remove(const Key, Pk: string): Boolean;
    function RemoveEntry(const Key, Pk: string; out E: TVDbSkipEntry): Boolean;
    function RangeByOp(const Op, Val: string; out Entries: TIdxEntries): Integer;
    function CountByOp(const Op, Val: string): Int64;
    function RangeBounds(const LoVal, HiVal: string;
      HasLo, HasHi, LoInc, HiInc: Boolean; out Entries: TIdxEntries): Integer;
    function CollectRangeVisit(const LoVal, HiVal: string;
      HasLo, HasHi, LoInc, HiInc: Boolean; Data: Pointer;
      Visit: TVDbSkipVisitFunc): Integer;
    function CountBounds(const LoVal, HiVal: string;
      HasLo, HasHi, LoInc, HiInc: Boolean): Int64;
    function RangeExact(const Key: string; ExactString: Boolean;
      out Entries: TIdxEntries): Integer;
    function CountExact(const Key: string; ExactString: Boolean): Int64;
    function CompareVal(const A, B: string): Integer;
  end;

  { SKILL12: disk indeksi icin karsilastirici KOPRU.
    Siralama BELLEKTEKI yolla BIT BIT ayni olmak zorundadir; bu yuzden
    kural burada yeniden yazilmaz, TIdxSkipCmp'e devredilir. Aksi halde
    disk agaci ile skiplist farkli sirada olur ve aralik taramalari
    sessizce eksik/fazla satir dondurur. }
  TDixCmpAdapter = class(TVDbDixCmp)
  public
    C: TIdxSkipCmp;
    constructor Create(ACtype: Byte; const ACtypes: TByteArray); reintroduce;
    destructor Destroy; override;
    function CompareEntries(const AKey1, AVal1, AKey2, AVal2: string): Integer; override;
    function CompareKeyBound(const AKey, ABound: string): Integer; override;
  end;

  { SKILL12: disk agacinin yasam tutucusu. Sozluk (FDiskIdx) bir referans
    tutar; okuyan her sorgu TIdxSource.Keep ile bir referans daha alir.
    Boylece DROP INDEX / Close sirasinda hala okuyan bir sorgu varsa agac
    nesnesi erken yok edilmez (use-after-free yok).

    Lock: agac nesnesinin KENDI kilidi YOKTUR; okuma (aralik taramasi) ve
    yazma (bekleyen islemlerin uygulanmasi / commit) ayni agaci ayni anda
    kullanabilir. Bu kilit olmadan bir okur, yazarin yeniden ayirdigi sayfa
    tamponunu okuyabilir (bellek bozulmasi). Kilit SIRA: FIdxCs -> Lock;
    ters yon YOKTUR. }
  TDixHolder = class(TInterfacedObject)
  public
    Tree: TVDbDiskIdx;
    Cmp: TDixCmpAdapter;    // agacin siralama kurali (sahibi bu nesne)
    Lock: TCriticalSection; // agac erisimlerini serilestirir
    Mutated: Boolean;       // bu islemde degisti mi? (commit'te yazilir)
    { SKILL30 §1: yalniz-silme commit'inde disk agaci guncellenmeden
      gecersiz kilindi. Boyle bir tutucu okunamaz/yazilamaz; sozlukten
      dusurulur ve indeks heap'ten yeniden kurulur. Boylece silme
      maliyeti commit kritik yolundan cikar; heap (WAL + fsync) hala
      dayanikli tek kaynaktir ve eski dosya asla yanlis damgayla servis
      edilmez. }
    Stale: Boolean;
    { Dosya acildiginda meta sayfada yazan damga. Commit'ten hemen once
      dosyanin damgasi hala buna esit degilse BASKA bir yazar araya girmis
      demektir; bu agac yazilmaz (yoksa digerinin satirlarini silerdi). }
    BaseStamp: Int64;
    { SKILL31 §2 (S08): commit oncesi okunan tablo kapsam damgasi. Commit
      sonrasi damga yalniz bunun +1'i ise yazma guvenlidir; baska yazar
      araya girdiyse bu agac onun satirlarini icermez ve YAZILMAZ. }
    PendingStamp: Int64;
    { SKILL22 P4: COK SATIRLI commit'te tek tek Insert/Remove yerine TEK
      toplu yeniden insa. Kucuk commit'ler artimsal kalir. Kume commit
      ANINDA (heap commit'i basarili olduktan sonra) uygulanir; boylece
      rollback/cokme durumunda dosyaya hicbir sey yazilmamis olur.
      BulkOld: pk -> COMMITLENMIS anahtar (silinecek girdiyi bulmak icin). }
    BulkOps: TDictionary<string, TIdxOp>;
    BulkOld: TDictionary<string, string>;
    { S29: salt-INSERT buyuk kumede sozluk kopyasi yerine op listesi
      dogrudan tutucuya devredilir. Tum op'lar insert; replikasyon yok. }
    BulkList: TList<TIdxOp>;
    { SKILL31 §2: bu tutucu son referansi birakinca dosyasi guvenle
      silinecek mi? Yalniz dosya kalici heap'e gore kesin gecersizse
      isaretlenir; aktif okuyucu (ref) varsa silme Destroy'a ertelenir.
      Silmeden once yol kimligi + meta damga/imza dogrulanir; baska
      yazarin yeni dosyasi ASLA silinmez. }
    DeleteOnRelease: Boolean;
    DeletePath: string;
    DeleteFileId: QWord;
    HasFileId: Boolean;
    DeleteStamp: Int64;
    DeleteSig: Int64;
    constructor Create(ATree: TVDbDiskIdx; ACmp: TDixCmpAdapter);
    destructor Destroy; override;
    procedure RetireForDelete;
  end;

  { Bir indeksin okuma kaynagi: yeni yol skiplist, yedek yol dizi,
    SKILL12 ile UCUNCU yol KALICI DISK agaci. Oncelik:
      Skip (oturum icinde sicak) -> Disk (diskten, RAM'e yuklemeden)
      -> FMemIdx dizisi -> veriden yeniden insa.

    Keep (R1): Skip'e ya da disk agacinin yasam tutucusuna (TDixHolder)
    ait yasam referansi. Alan yonetilen (managed) oldugu icin kaydin her
    kopyasi AddRef/_Release yapar; kayit kapsamdan ciktiginda referans
    otomatik birakilir. Cagiranlarin ek bir serbest birakma cagrisi
    yapmasina gerek yoktur; boylece TryGetIdxSource sozlesmesi korunur. }
  TIdxSource = record
    Keep: IInterface;
    Skip: TIdxSkip;
    Disk: TVDbDiskIdx;      // SKILL12: disk agaci (nil ise kullanilmaz)
    Holder: TDixHolder;     // SKILL12: Disk'in yasam tutucusu (kilit icin)
    Arr: TIdxEntries;
    Ctype: Byte;
    NParts: Integer;
  end;

  // BIR IKINCI INDEKSIN BELLEK ICI TAMPONU
  //
  // TEMEL FIKIR: sirali diziye ARA DEGER eklemek O(n) kaydirma ister.
  // FPC dinamik dizilerinde SetLength(+1) de her seferinde tum diziyi
  // yeniden ayirir (amortize buyume YOK), yani "sonda ekle" bile O(n)
  // olur. 20000 satirlik indeksli tablo ~6.5 SANIYE suruyordu (O(n^2)).
  //
  // COZUM (tembel siralama):
  //   FMemIdx      : SIRALI ve COMMITLENMIS girisler (okuma icin)
  //   FIdxOps      : henuz uygulanmamis EKLEME/SILME islemleri, ISLEM
  //                  SIRASI KORUNARAK (TList -> amortize O(1))
  // Sirlama + islem uygulamasi TEK seferde, indeksin okunacagi tek noktada
  // (TryGetMemIndex) yapilir. Toplu yukleme O(N log N) olur; sorgu
  // sonucu BIT BIT ayni kalir.
  //
  // ONCEDEN eklemeler ve silmeler AYRI listelerde tutuluyordu; boylece
  // "islem sirasi" kayboluyordu ve ayni (deger, id) cifti icin MUKERRER
  // indeks girisi kalabiliyordu (indeksli ORDER BY/listede satir FAZLA
  // cikiyordu, sessizce). Artik TEK sirali islem listesi var ve Flush
  // "her (Key,Pk) icin SON islem ekleme mi silme mi" diye hesaplayip
  // her cift icin TAM OLARAK BIR giris birakir -> mukerrer imkansiz.
  TStrArray = array of string;
  TStrMatrix = array of TStrArray;
  { v3.71 / SKILL6 03 (F-49): NULL ile sifir uzunluklu metni ayiran
    paralel maske. Nulls[i] = True ise satirin i. kolonu NULL'dur;
    False ve Vals[i] = '' ise deger GERCEK bos metindir. Uzunlugu 0 olan
    maske "bilinmiyor" demektir: o durumda eski davranis (Vals[i] = ''
    -> NULL) gecerlidir; boylece maske tasimayan eski cagri yerleri
    birebir eski davranisi korur. }
  TNulArr = array of Boolean;
  TNullMatrix = array of TNulArr;
  TColArray = array of TColDef;
  // WHERE: OR'lanmis AND gruplari (DNF). OR yoksa tek grup.
  // UPDATE ... SET degeri.
  //   Kind = 0 : Duz deger (E.Lit)
  //   Kind = 1 : <kolon> Op <deger>   (Ã¶rn. n = n + 1)
  //   Kind = 2 : <kolon> Op <kolon>   (Ã¶rn. n = n - b)
  // Op: '+', '-', '*', '/', '%'
  TSetExpr = record
    Kind: Byte;
    ColA: Integer;   // sol taraf tablo kolonu
    ColB: Integer;   // sag taraf kolonu (-1 = degil)
    Op: Char;
    Lit: string;     // sag taraf sabiti
  end;
  TSetExprs = array of TSetExpr;
  // JOIN/WHERE cozumlemede tablo gorunumu (Base = birlesik satir ofseti)
  TTableRef = record
    Name: string;
    Alias: string;
    Cols: TColArray;
    Base: Integer;
  end;

  TTableDef = record
    TableId: Word;
    Name: string;   // lower-case
    Cols: TColArray;
    PkIndex: Integer;
    AutoInc: Int64; // pk int ise son deger
    Idx: array of TIdxDef;
    Fks: array of TFkDef;
    Checks: TWhereGroups; // CHECK kosullari (yapilandirilmis)
    IsView: Boolean;          // F-33: VIEW
    IsMaterializedView: Boolean; // F-34: MATERIALIZED VIEW
    SelectStmt: Pointer;      // F-33/F-34: SELECT ifade agaci (TSqlSelectStmt)
    SelectText: string;       // F-33/F-34: orijinal SELECT metni
  // R-15: Cost-Based Optimizer - istatistikler (analiz sonucu)
  FRowEstimate: Integer;    // tahmini satir sayisi (ANALYZE)
  FLastAnalyze: Int64;      // son ANALYZE zaman damgasi
  // R-13 Full: tablo bolme (partitioning) tanimi.
  // PartType: '' (bolunmemis) | 'HASH' | 'LIST' | 'RANGE'
  // PartCol : bolme anahtari kolon adi (lower-case)
  // PartVals: HASH -> [bolum sayisi]; LIST -> deger listesi (listede
  //           olmayan degerler DEFAULT bolumune duser); RANGE -> [min, max]
  //           (bolumler: 0=min alti, 1=aralik ici, 2=max ustu)
  PartType: string;
  PartCol: string;
  PartVals: array of string;
  { v3.71 / SKILL6 03 (F-49, 2c): bu tabloda en az bir satir GERCEK NULL
    tasiyor. Yalniz bu bayrak acikken okuma yollari NULL maskesini tasir;
    NULL'suz tablolar bugunku hizli yollarda birebir ayni kalir. Semada
    `#N|<tablo>` satiriyla kalicidir. }
  HasNulls: Boolean;
  end;
  PTableDef = ^TTableDef;

  { R-13 Full: partition pruning hedef kumesi. HasFilter=False ise filtre
    yok (butun satirlar taranir); Parts bos ise HICBIR bolum taranmaz
    (kosul hicbir bolume dusmez -> sonuc bos kume; WHERE zaten bos
    dondururdugu icin guvenlidir). }
  TPartTargets = record
    HasFilter: Boolean;
    Parts: TIntArray;
  end;

  { R-18: RBAC. Bir rolun tanimi. Super roller her seyi yapabilir;
    digerleri yalnizca kendilerine GRANT edilmis izinleri kullanir. }
  TRoleDef = record
    Name: string;      // lower-case
    Super: Boolean;    // SUPERUSER
  end;

  { R-18: tek bir izin kaydi. Tablo '*' ise TUM tablolar icin gecerlidir. }
  TGrantDef = record
    Table: string;     // lower-case, '*' = hepsi
    Priv: Byte;        // TPrivKind ordinal
    Role: string;      // lower-case
  end;

  { R-19: ROW LEVEL SECURITY politikasi. Politika ifadesi METIN olarak
    saklanir (sema kaliciligi icin); denetim aninda yeniden ayristirilir.
    Cmd TPrivKind DEGIL: R-19'un kendi enum'u TPolicyCmd'dir (0=ALL,
    1=SELECT, 2=INSERT, 3=UPDATE, 4=DELETE). }
  TPolicyDef = record
    Table: string;
    Name: string;
    Cmd: Byte;             // TPolicyCmd ordinal
    UsingText: string;     // bos = kisit yok
    CheckText: string;
  end;

  TVTableDb = class;   // R-22: ileri bildirim (builder tanimi icin)

  { R-22 Full: CREATE INDEX CONCURRENTLY — arka plan insa is parcacigi.
    Ana thread anlik goruntuden SIRALANMAMIS girdileri hazirlar (ScanRows
    + anahtar hesabi; sema cumle icinde sabittir). Bu thread yalnizca
    KENDI girdi dizisini SIRALAR: SortIdxEntries* yordamlari paylasilan
    hicbir nesne durumuna dokunmaz (yalniz parametre dizisi + saf
    karsilama islevleri) — bu yuzden thread'den cagrilari guvenlidir.
    Motoru hic kilitlemez: tablo insa sirasinda yazmaya ACIK kalir
    (online DDL). Sonuc finalize (PollConcurrentIndexes) ana thread'de
    kurulur. }
  TVdbConcIdxBuilder = class(TThread)
  private
    FOwner: TVTableDb;
    FEntries: TIdxEntries;   // giris: siralanmamis / cikis: sirali
    FCtypes: TByteArray;     // cok parcali karsilastirma tipleri (kopya)
    FSingleCt: Byte;         // tek kolonlu karsilastirma tipi
    FMulti: Boolean;         // True = SortIdxEntriesCols, False = SortIdxEntries
  protected
    procedure Execute; override;
  public
    constructor Create(AOwner: TVTableDb; const E: TIdxEntries;
      const ACtypes: TByteArray; ASingleCt: Byte; AMulti: Boolean);
    { Siralanmis girdiler — yalniz Finished=True sonrasi okunur. }
    property Entries: TIdxEntries read FEntries;
  end;

  { R-22: kayit defteri girdisi — (tablo kimligi, indeks adi, is parcacigi).
    Finalize aninda tanim KONUMU yeniden cozulur (aradaki DropTable /
    DropIndex konumlari kaydirabilir); cozulemezse sonuc SILINIR.
    TableId yeniden yaratilan ayni adli tabloyla karismaz (yeni kimlik). }
  TVdbConcRec = record
    TableId: Word;
    IndexName: string;      // normallestirilmis (VDbNorm)
    Builder: TVdbConcIdxBuilder;
    // R2-B-3: insayi baslatan oturum kimligi (0 = ham API/global).
    OwnerSid: Cardinal;
  end;

  { v3.2: TVTableDb seviyesinde SAVEPOINT sema yedegi. Backend yalnizca
    KV kaplamasini geri alir; CREATE/DROP/ALTER TABLE sonrasi BELLEKTEKI
    sema (FTables/FById/FAutoInc/FNextId) de geri gelmelidir. v2'de bunu
    TVDb'nin WAL tabanli savepoint'i yapar; burada ayni noktaya sema
    kopyasiyla inilir (iki backend de ayni gorunur duruma doner). }
  TVTableSavepoint = record
    Name: string;
    SnapDirty: Boolean;
    SnapNextId: Word;
    SnapTables: TDictionary<string, TTableDef>;
    SnapById: TDictionary<Word, string>;
    SnapAutoInc: TDictionary<Word, Int64>;
  end;

  TPkOrdCache = class
    Valid: Boolean;
    Count: Integer;
    AliveCount: Integer;
    Keys: array of Int64;
    Hashes: array of QWord;
    { SKILL25: aralik silmede sirali diziyi 1 MB kaydirmak yerine girdi
      mezar tasiyla isaretlenir; aralik taramalari Alive=False girdileri
      atlar. Orani yaridan fazla olunca tek seferde sikistirilir. }
    Alive: array of Boolean;
    { SKILL27 P2: son commit'teki toplu konum ipuclari (Keys/Hashes/Alive
      ile hizali). HintPage=0 => bilinmiyor; dizin aramasina duser. }
    HintPage: array of LongWord;
    HintSlot: array of Integer;
    { SKILL27 P3: dizin girdisi ipucu (dirIdx+1; 0 => bilinmiyor). }
    HintDir: array of LongWord;
    { SKILL27 P3: yeni eklenen satir(lar) henuz ipucu almadi; commit
      sonrasi PkOrdFillHints yalniz bu bayrak acikken calisir. }
    NeedHints: Boolean;
    { SKILL29: ipucu eksik olabilecek ILK girdi. Onundeki girdiler cozulmus
      kabul edilir; commit basina tum diziyi taramak (O(n^2)) yerine yalniz
      buradan sonrasi taranir. }
    HintFrom: Integer;
    { SKILL31 §3: bu onbellegin gordugu depo nesli. Yabanci commit nesli
      ilerletirse atlama yapilmaz; kendi commit'imizde PkOrdFillHints tazeler. }
    StoreGen: QWord;
    StoreGenValid: Boolean;
  end;

  TVTableDb = class
  private
    FKv: TVDb;
    { Sprint 2.5 (2026-10-24): SQL katmani motorun SOMUT tipini degil
      IVDbBackend arayuzunu kullanir. FKv hala duruyor (Verify/Backup/
      replication gibi henuz arayuzde olmayan cagrilar icin), fakat
      satir/sema yolu tamamen FKvB uzerinden gecer. }
    FKvB: IVDbBackend;
    { SKILL9 (Fix 2b): motor tam onbellek tazelemesi yaptiginda SQL sema
      onbellegi (FTables) BAYAT kalir: diskteki yeni tablolar katalogdan
      dusmus gorunur ve GuardSchemaLoss DDL'i reddeder. Motor yalnizca bir
      sayac artirir (geri cagrim kilitler altinda; I/O yasak); bu katman
      bir sonraki YAZMA kilidinde katalogu yeniden yukler. }
    FRefreshNotify: IVDbStoreRefreshNotify;
    FStoreRefreshGen: Integer;
    FSchemaLoadedGen: Integer;
    // KR-7: Coklu Okuma Kilidi (TMultiReadExclusiveWriteSynchronizer).
    // SELECT sorgulari LockRead/UnlockRead ile paralel calisir;
    // INSERT/UPDATE/DELETE/DDL Lock/Unlock (yazma kilidi) ile serialize edilir.
    // DIKKAT: MREW non-recursive'tir. Yazma path'i ic ice Lock cagirmamalidir;
    // ExecAll icin disarida lock alinmissa ExecAllLocked (lock'siz ic yardimci)
    // kullanilmalidir.
    FLock: TMultiReadExclusiveWriteSynchronizer;
    FDir: string;
    FTables: TDictionary<string, TTableDef>; // name -> def
    FById: TDictionary<Word, string>;
    FMemIdx: TDictionary<Int64, TIdxEntries>; // IdxKey -> SIRALI girisler (cache)
    FSkipIdx: TDictionary<Int64, TIdxSkip>;   // H3: kanonik skiplist indeksleri
    FRetiredSkips: TList<TIdxSkip>;   // SKILL28 P1: geciktirilmis skip serbest birakma
    // P5: oturum ici bellek indeksi HANGI heap durumuna ait? Deger, indeks
    // kuruldugunda okunan `.gen` kapsam damgasidir. Yabanci bir commit bu
    // damgayi artirir; okuma yolunda karsilastirilir ve bayat girdi atilir.
    // Aksi halde bayat skiplist sessiz eksik satir uretir (bkz. OPEN_ISSUES P5).
    FMemStamp: TDictionary<Int64, Int64>;     // IdxKey -> son gorulen damga
    { SKILL31 §1: kendi commit'imizden hemen onceki kapsam damgalari.
      RefreshMemIdxStamps yalniz gercekten taze kalan kopyalari ilerletir. }
    FCommitStampKeys: TArray<Int64>;
    FCommitStampBefore: TArray<Int64>;
    FIdxOps: TDictionary<Int64, TList<TIdxOp>>;         // sirali bekleyen islemler
    FIdxCtype: TDictionary<Int64, Byte>;                // indeks kolon tipi
    // SKILL12: kalici disk indeksleri. Anahtar IdxKeyPos; deger yasam
    // tutucusu (agac + karsilastirici). RAM: yalniz acik olan indeksler;
    // okuma diskten yapilir, tum indeksler acilista yuklenmez.
    FDiskIdx: TDictionary<Int64, TDixHolder>;
    { SKILL31 §2: bayat/bozuk .dix dosyasi silindikten sonra ilk indeks
      erisiminde yeniden insa tetiklensin. Aksi halde COUNT(*) hizli yolu
      indeks kaynagini "hazir degil" sayip tam taramaya duser ve disk
      indeksi hic yenilenmezdi. FIdxCs altinda erisilir. }
    FDixNeedRebuild: TDictionary<Int64, Boolean>;
    FDiskIdxHits: Int64;      // SKILL12: diskten SERVIS edilen okuma sayisi
    FDiskIdxBuilds: Int64;    // SKILL12: diske YAZILAN indeks sayisi
    { SKILL9 (Fix 9s): heap commit DURABIL olduktan sonra kosan bakim
      adimlarindan (disk indeksi yazimi, ertelenmis indeks insasi, kayit
      noktasi temizligi) biri istisna atarsa ifade FAIL edilmemeli: satirlar
      zaten kalicidir ve cagiran ayni INSERT'i yeniden denerse duplicate PK
      alir. Sorun burada GORUNUR tutulur, yutulmaz. }
    FLastPostCommitErr: string;
    FPkIdx: TDictionary<Word, TIdxEntries>;  // PK lazy index (tableId -> sorted)
    FPkIdxDirty: TDictionary<Word, Boolean>; // PK index kirli mi?
    FPkOrd: TDictionary<Word, TPkOrdCache>;  // H29: artan INT PK ordinal onbellegi
    { SKILL31 §3: FastLiteralInsert calisma tamponlari. Her ifadede
      sifirdan tahsis etmek yerine yeniden kullanilir; ifade sonunda
      geri yazilir, hata/erken cikista guvenle yeniden kurulur. }
    FFlStage: TBytes;
    FFlKeys: array of QWord;
    FFlOffs: array of Integer;
    FFlLens: array of Integer;
    FFlPkVals: array of Int64;
    FFlExistsFlags: array of Boolean;
    FFlDupIdx: array of Integer;
    FFlDupSlots: array of Integer;
    // P-17a (2026-10-16): AutoInc sayaci SICAK yolda ayri sozlukte tutulur.
    // ONCEDEN sayaci ilerleyen her INSERT (acik artan PK dahil) tum TTableDef
    // kaydini (Cols/Idx/Fks/Checks dizileriyle) FTables'a geri yaziyordu:
    // kayit kopyalama + sozluk yazmasi satir basina ~1-2 us. KAYIT ALANI
    // ARTIK DOKUNULMAZ; SaveSchema semaya max(kayit, sozluk) yazar. Sozlukte
    // kayit yoksa alan degeri gecerlidir (view'lar, eski semalar, CREATE).
    // Anahtar TableId; DROP TABLE temizler; transaction snapshot'a dahildir.
    FAutoInc: TDictionary<Word, Int64>;
    FIdxUniq: TDictionary<Int64, TDictionary<string, string>>;
    // UNIQUE kolonlar icin "deger -> sahip pk" haritasi.
    //
    // NEDEN: CheckConstraints UNIQUE denetiminde indeksin SIRALI dizisini
    // kullaniyordu; diziyi okumak once FlushIdxPending'i tetikliyor ve
    // 20.000 satirlik toplu yazmada HER INSERT tam bir yeniden siralama
    // yapiyordu (27 ms/satir, 9 dakika). Bu harita nedensel olarak
    // guncellenir (O(1)) ve denetimi siralamaya BAGLAMAZ.
    // Yalniz UNIQUE kolonlar icin tutulur (bellek sinirli).
    FIdxDirty: TList<Int64>;                         // bekleyen degisikligi olan indeksler
    // B-3: FIdxDirty.IndexOf(k) dogrusal taramasi yerine son eklenen anahtar
    // onbellegi. -1 = gecersiz. Liste elemani SILINDIGINDE/CLEAR'da sifirlanir.
    FLastDirtyIdx: Int64;
    // R2-B-4: FIdxDirty'nin nesil sayaci. Liste HER degistiginde (ekleme,
    // silme, temizleme) artar; onbellek (anahtar, nesil) ciftiyle dogrulanir.
    // Boylece "son anahtar hala listede" varsayimi tek bir sayaca baglanir:
    // ileride bir silme yolu FLastDirtyIdx'i sifirlamayi unutsa bile nesil
    // uyusmaz ve IndexOf yeniden calisir (dogruluk once gelir).
    FIdxDirtyGen: Int64;
    FLastDirtyGen: Int64;
    { SKILL12: islem (batch) icinde kurulan indeksler. PersistDiskIdx acik
      islemde dosya YAZMAZ; anahtar buraya alinir ve COMMIT'ten sonra
      (FKvB.InBatch = False iken) diske yazilir. AbortBatch listeyi bosaltir:
      geri alinan CREATE INDEX dosya birakmaz. }
    FIdxPersistPending: array of Int64;
    { SKILL22 §2 (P1-A): indeks undo gunlugu. FIdxCs altinda erisilir.
      FIdxUndoValid=False iken AbortBatch GUVENLI yola (tam yeniden insa)
      doner; boylece DDL/savepoint/beklenmeyen istisna sonrasi yarim
      geri alma ile sessiz bozulma olusmaz. }
    FIdxUndo: TIdxUndoEntries;
    FIdxUndoCount: Integer;
    FIdxUndoValid: Boolean;
    { B-02: indeks onbellegi kilitleri. KILIT SIRASI:
      FLock -> FIdxBuildCs -> FEngCs -> FIdxCs (yaprak).
      FIdxCs tutulurken FKvB / GetTable / ScanRows / FIdxBuildCs / FLock
      ALINMAZ; yalnizca bellek ici sozluk/dizi islemleri yapilir.
      FIdxBuildCs tembel indeks insasini seri kiler ve FIdxCs'ten ONCE
      alinir; insa suresince tutulur, tarama FIdxCs YOKKEN yapilir.
      R3 DEGISMEZI: FEngCs TUTULURKEN FIdxBuildCs ALINMAZ. Ic ice akis
      alt sorgusu motor kilidi altindayken tembel insa isterse insa
      ATLANIR (EngGateHeldNow) ve cagiran tam taramaya duser. Boylece
      FEngCs -> FIdxBuildCs ters cevrilmesi (ABBA) yapisal olarak
      imkansizdir; FIdxBuildCs -> FEngCs yonu tek yondur. }
    FIdxCs: TCriticalSection;
    FIdxBuildCs: TCriticalSection;
    { P-129: CONCURRENTLY kayit defteri (FConcBuilders) icin kisa kilit.
      Iki paralel SELECT ayni anda PollConcurrentIndexes cagirabildigi
      icin defter uzerinde serilestirme gerekir; aksi halde ayni kayit
      iki thread'de finalize edilip COIFT serbest birakilabilir.
      Kilit sirasinda EN DISTA yer alir (FConcCs -> FIdxCs); baska
      hicbir yol tersten almaz. }
    FConcCs: TCriticalSection;
    // R-22 Full: surmekte olan CONCURRENTLY insalari (kayit defteri).
    // Yalniz ANA thread erisir; is parcaciklari kendi dizileriyle ugrasir.
    FConcBuilders: TList<TVdbConcRec>;
    FSchemaDirty: Boolean;
    { 2026-10-24 (yazma hizi): YALNIZ oto-sayac ilerledi. Sema yapisal olarak
      degismedi; kayit Close'da (veya bir sonraki DDL'de) yazilir. Boylece
      tek satirlik INSERT basina sema kaydi yazilmaz. }
    FAutoIncDirty: Boolean;
    // P-24: Batch yazim sirasinda tablo semasini ve kolon siralamasini onbellekleme
    FBatchTableCached: Boolean;
    FBatchTableDef: TTableDef;
    FOpenTDef: TTableDef; // P-30: batch disi Insert icin anlik sema (pointer hedef)
    // B-4: FOpenTDef tek girdili onbellegi - tablo adi degismedikce ve sema
    // degismedikce GetTable'in tam TTableDef kopyasi yeniden yapilmaz.
    // Gecersiz kilma: ResetBatchTableCache, MarkSchema, LoadSchema.
    FOpenTDefValid: Boolean;
    // R2-E-5: FOpenTDef'in hangi HAM (normalize edilmemis) tablo adi icin
    // gecerli oldugu. Insert'te satir basina VDbNorm(Table) cagirmamak icin
    // ham ad saklanir; ad esitse normalize sonucu da esittir.
    FOpenTDefRawName: string;
    // P-31: auto-inc sayac onbellegi. Her satirda FAutoInc sozlugune yazmak
    // yerine Int64 uzerinde calisir; Commit/Abort'ta tek seferde yazdirilir.
    // P-64: onbellek artik batch DISINDA da kullanilir (non-batch INSERT).
    // Sozlukten dogrudan okuyan her yol (AutoIncPersistOf, SnapshotSchema,
    // Close, DROP TABLE) onbellegi hesaba katmak ZORUNDADIR.
    FBatchAutoIncTid: Word;
    FBatchAutoIncVal: Int64;
    FBatchAutoIncValid: Boolean;
    // H10 (2026-10-18): batch basina BIR KEZ hesaplanan VDbHashKeyPrefix tohumu.
    // FBatchTableCached ile ayni gecerlilikte (ad eslesmesi kontrol edilir).
    FBatchHashPrefix: QWord;
    // P-56: non-batch yolunda VDbHashKeyPrefix tek girdili onbellegi.
    // Ayni tabloya ardisik INSERT'lerde VDbNorm+UTF8Encode+FNV atlaniyor.
    FPrefixCacheName: string;
    FPrefixCacheVal: QWord;
    // B-11: PutRow'un KENDI prefix onbellegi. Insert, "FPrefixCacheName=X
    // ise FBatchHasIdentity/FBatchHasGenerated X icindir" degismeziyle
    // calisir; PutRow ayni alanlari yazarsa bu degismez bozulur (R2-D-1).
    // Bu yuzden PutRow burada ayri alanlar kullanir; Insert'in onbellegine
    // hic dokunmaz.
    FPutPrefixName: string;
    FPutPrefixVal: QWord;
    // P-63: kolon esleme onbellegi — batch VE non-batch INSERT yolunda ortak.
    // Ayni tabloya ardisik INSERT'lerde FindCol + provided[] tahsisi atlanir.
    FBatchColMapValid: Boolean;
    FBatchColMap: TIntArray;
    FBatchColMapNames: TStrArray;  // R2-D-YENI-1: haritanin kuruldugu kolon adlari
    FColMapTable: string;   // P-63: eslemin hangi tablo icin gecerli oldugu
    // P-32: batch tablosunun lazy PK indeksi var mi? IdxAddRow'da FPkIdx
    // ContainsKey aramasini atlamak icin. FBatchTableCached ile ayni gecerlilikte.
    FBatchHasPkIdx: Boolean;
    // P-67: identity/generated tarama onbellegi. ApplyIdentity ve
    // VDbApplyGenerated her satirda Tum Cols dizisini tarar; hic identity
    // veya generated kolonu yoksa (ezici cogunluk) iki dongu tamamen atlanir.
    // FBatchTableCached / FOpenTDef ile ayni gecerlilikte.
    FBatchHasIdentity: Boolean;
    FBatchHasGenerated: Boolean;
    // P-65: IdxAddRow atlama onbellegi — tek girdi (tablo kimligi + Idx sayisi).
    // Non-batch INSERT yolunda IdxAddRow cagrisi HER SATIRDA yapiliyordu
    // (P-32 kosulu `(not inBatch)` yuzunden hep True). Indeks islemi yoksa
    // cagri tamamen atlanir. FPkIdx.AddOrSetValue (IndexScan) onbellegi
    // gecersiz kilar; Idx sayisi degisimi (CREATE/DROP INDEX) de gecerlilik
    // anahtarina dahildir.
    FHasIdxWorkTid: Word;
    FHasIdxWorkNIdx: Integer;
    FHasIdxWork: Boolean;
    // P-65: EncodeRowInto yeniden kullanilan satir tamponu. PutPtr degeri
    // cagri aninda kopyaladigi (batch: ValBuf; non-batch: sayfaya Move)
    // icin tampon guvenle paylasilir. Kapasite hic kucultulmez.
    FEncBuf: TBytes;
    // H26: okuma/guncelleme/silme sicak yolunda tablo+pk hash onbellegi.
    FKeyPrefixName: string;
    FKeyPrefixVal: QWord;
    // P-26: batch'te vals dizi on-tahsisi — SetLength atlanir.
    FBatchVals: TStrArray;
    // G/1 (2026-10-29): toplu eklemede duplicate check atlama. Her satirda
    // FKvB.Exists cagrisi dosya kilidi alip biraktigi icin ~1,8 us/satir.
    // Cagiran benzersiz PK garantisi veriyorsa True yapilir.
    FSkipDupCheck: Boolean;
  // F2-12: aktif FK kaskad zinciri derinligi (koruma sayaci)
  FCascadeDepth: Integer;
    FNextId: Word;
    FSnapActive: Boolean;          // batch basinda sema yedegi alindi mi
    // R2-B-3: sema yedeginin sahibi oturum (0 = ham API/global).
    FSnapOwner: Cardinal;
    FSnapTables: TDictionary<string, TTableDef>; // batch basindaki sema
    FSnapById: TDictionary<Word, string>;
    FSnapNextId: Word;
    FSnapDirty: Boolean;
    FSnapAutoInc: TDictionary<Word, Int64>; // P-17a: sayac sozlugunun batch yedegi
    { v3.2: SAVEPOINT sema yedekleri (en sona eklenir). Backend kendi KV
      gunlugunu tutar; burada yalnizca bellekteki sema katmani yedeklenir. }
    FSavepoints: TList<TVTableSavepoint>;
    // R2-B-3: savepoint yigininin sahibi oturum (0 = ham API/global).
    FSavepointsOwner: Cardinal;
    // F-35: kullanici tanimli fonksiyon/prosedur kataloglari.
    // DIKKAT: sema ile birlikte diske yazilmaz; oturum ici kayit.
    FFunctions: TDictionary<string, TFunctionDef>;
    FProcedures: TDictionary<string, TFunctionDef>;
    // F-36: trigger katalogu. Anahtar = tetikleyici adi; deger = TTriggerDef.
    // Ayni tablo icin birden fazla tetikleyici olabilir.
    FTriggers: TDictionary<string, TTriggerDef>;
    // R-11: DEFERRABLE kisitlar. FDeferred -> FK denetimi COMMIT'e kadar
    // ertelenir; FDeferredRows ertelenen (tablo, satir) ciftlerini tutar.
    FDeferred: Boolean;
    FDeferredRows: TList<string>;
    // R2-B-3: FDeferredRows ile PARALEL oturum kimligi listesi.
    // Iki liste daima ayni uzunlukta tutulur; temizleme yalniz sahibi
    // 0 (ham API) ya da cagiran oturum olan girdileri kaldirir.
    FDeferredRowSids: TList<Cardinal>;
    // F-41: SELECT ... FOR UPDATE satir kilitleri. Anahtar = lower(tablo)#1+pk;
    // deger = kilidi tutan oturum kimligi. Kilitler tx sonunda birakilir.
    FRowLocks: TDictionary<string, Cardinal>;
    FRowLockCs: TCriticalSection;
    // ---- R-18: RBAC katalogu ----
    FRoles: TDictionary<string, TRoleDef>;   // rol adi -> tanim
    FGrants: TList<TGrantDef>;               // izin kayitlari
    FCurrentRole: string;                    // varsayilan/oturumsuz etkin rol ('' = belirtilmedi)
    { v3.58: OTURUM BAZLI ROL. `TVTableDb` tek nesnedir ve tum baglantilar
      (PG wire: her istemci icin ayri TVSql, tek ortak Ftb) onu paylasir.
      ONCEDEN rol tek bir alanda tutuluyordu: bir istemcinin `SET ROLE`
      cagrisi TUM istemcilerin etkin rolunu degistiriyordu (yetki sizmasi).
      Anahtar: VDbGetTxnSession oturum kimligi (0 = oturum yok -> varsayilan). }
    FRoleBySession: TDictionary<Cardinal, string>;
    { F-46 (SKILL6 02): KIMLIGI DOGRULANMIS PRINCIPAL. Kimlik dogrulama
      (SCRAM) yalnizca "kim" sorusunu yanitliyordu; SQL yetkilendirmesi ise
      tamamen ayri bir katmandi ve principal ile hic baglanmiyordu. Sonuc:
      uzaktan kimligi dogrulanmis bir kullanici, hicbir GRANT olmadan motor
      yoneticisi (FCurrentRole = '') olarak TUM islemleri yapabiliyordu.
      Artik OTURUM BASINA principal ve onun eslendigi TABAN ROL tutulur.
      Taban rol, `SET ROLE NONE` ile geri donulen roldur. }
    FUserBySession: TDictionary<Cardinal, string>;   // sid -> principal
    FBaseRoleBySession: TDictionary<Cardinal, string>; // sid -> taban rol
    // ---- R-19: ROW LEVEL SECURITY katalogu ----
    FRlsOn: TDictionary<string, Boolean>;    // tablo -> RLS acik mi
    FPolicies: TList<TPolicyDef>;            // politikalar
    // rol degistiginde yeniden dogrulama gerekebilir; INSERT/UPDATE/DELETE
    // icin ek olarak "hedef tablo" bilgisi gerekir.
    // R-11: VDb'ye verilen geri-cagirim. Metot adresi `procedure of
    // object` tipindedir; duz TProcedure'a dogrudan atanamaz.
    FCommitHook: procedure of object;
    // --- sema korumasi (schema clobber guard) ---
    // Sema TEK kayit olarak (key=0) durur: "son yazan kazanir". Sema
    // bir sekilde bos/eksik yuklenen bir oturum, kendi 1 tablosunu
    // yazarken diger tablolari kalici olarak siler. Bu gercekten oldu
    // (kisi + t tablolari "siparisler" ile ezildi). Yazma ONCESI diskteki
    // sema ile bellekteki tablo listesi karsilastirilir.
    FIntentDrop: TStrArray;    // DROP TABLE / RENAME ile kaldirilanlar
    { SKILL22 §2 (P1-A): indeks undo gunlugu islemleri. }
    procedure IdxUndoClear;
    { CommitBatch/AbortBatch DISINDA kalan commit/abort sinirlari icin:
      FIdxCs'i kendi alir, gunlugu bosaltir. }
    procedure IdxUndoBoundary;
    procedure IdxUndoAdd(AKind: Byte; AKeyPos: Int64; const AKey, APk,
      ACov, APrevPk: string; AHadPrev: Boolean);
    procedure IdxUndoInvalidate;
    { Gunlugu TERSTEN uygular. FIdxCs TUTULU olmalidir. ATouched'a dokunulan
      indeks anahtarlari (k) eklenir; cagiran FMemIdx/FIdxDirty temizligini
      yapar. Geri alma tam yapilamadiysa (skiplist artik yok) False doner ve
      cagiran GUVENLI yola (tam yeniden insa) gecer. }
    function IdxUndoApply(ATouched: TList<Int64>): Boolean;
    procedure ResetBatchTableCache;
    procedure ResetBatchSchemaCaches;
    // R2-F-1: yalnizca semadan turetilen batch onbelleklerini gecersiz kil
    // (auto-inc sayaci ve indeks kirli durumu KORUNUR).
    procedure AddDirty(const k: Int64);
    procedure RemoveDirty(const k: Int64);
    procedure ClearDirty;
    procedure IntentDrop(const Name: string);
    function IntentHas(const Name: string): Boolean;
    procedure GuardSchemaLoss;
    function SchemaPath: string;
    procedure LoadSchema;
    procedure SaveSchema;
    procedure MarkSchema; // batchte isaretle, disiinda hemen yaz
    function AutoIncOf(const T: TTableDef): Int64;
    // P-17a: sicak sayac okuma; sozlukte yoksa sema kaydi alani (view/eski sema).
    procedure BumpAutoInc(const T: TTableDef; NewVal: Int64);
    // P-17a: sema kaydina DOKUNMADAN sayaci yukselt + semayi kirle.
    procedure FlushAutoIncCache;
    // P-31: batch auto-inc onbellegini sozluge yazdir.
    function AutoIncPersistOf(const T: TTableDef): Int64;
    // M10: IDENTITY kolonlarini doldurur; ALWAYS acik degeri reddeder,
    // BY DEFAULT acik degeri kabul edip sayaci ilerletir.
    procedure ApplyIdentity(const T: TTableDef; var Vals: TStrArray);
    // P-17a: SaveSchema'ya yazilacak deger = max(kayit alani, sozluk).
    procedure SnapshotSchema;
    procedure RestoreSchemaSnapshot;
    procedure ClearSchemaSnapshot;
    { v3.2: savepoint sema yedegi yardimcilari. }
    { v3.2: ENCRYPTED kolon destegi. v2'de deger duzeyinde kayit sifrelemesi
      vardir. v3'te kolon degerleri dosya butunu sifrelendigi icin korunur;
      dosya sifresizse sessizce duz metin yazmak yerine ACIK hata verilir. }
    procedure CheckColEncryption;
    function FindSavepoint(const Name: string): Integer;
    procedure PushSchemaSavepoint(const Name: string);
    procedure RestoreSavepointSchema(Index: Integer);
    procedure DropSavepointSnaps(FromIndex: Integer);
    procedure ClearSavepoints;
    { v3.4: DDL ve SAVEPOINT TVTableDb'de GLOBAL sema durumuna dokunur
      (FTables/FSchemaDirty/FSavepoints/FSnap*). Baska bir oturumun acik
      yazma islemi varken bunlar sessizce karisirdi; bu yuzden ACIK hatayla
      reddedilir. Tek yazma islemi varsa sema yedegi TAZELENIR (baska bir
      oturumun commit'i snapshot'i dusurmus olabilir). }
    procedure RequireSoleTxn(const What: string);
    function FindCol(const T: TTableDef; const Col: string): Integer;
    function MaxPkInt(const T: TTableDef): Int64;
    procedure CheckConstraints(const T: TTableDef; var Vals: TStrArray; const ExcludePk: string);
    function RefValueExists(const Rt: TTableDef; ColIdx: Integer; const V: string): Boolean;
    procedure CheckFk(const T: TTableDef; const Vals: TStrArray);
    { v3.71 / SKILL6 03 (F-49, 2c): FK denetimi + NULL maskesi. Maske
      verilirse NULL olan FK kolonu referans aramasina GIRMEZ; maskesiz
      eski yol metin kuralini ('' = NULL) korur. }
    procedure CheckFkEx(const T: TTableDef; const Vals: TStrArray; const Nulls: TNulArr);
    { v3.71 / SKILL6 03 (F-49, 2c): tablo gercek NULL tasiyor olarak
      isaretlenir (hizli yollar bu tabloda kullanilmaz). Sema tembel yazilir. }
    procedure NoteTableNulls(const AName: string);
    // R2-B-3: yalniz sahibi 0 ya da cagiran oturum olan ertelenen
    // satirlari siler; baska oturumun girdileri korunur.
    procedure ClearDeferredOwn;
    // ---------- R-11: DEFERRABLE CONSTRAINTS ----------
    // `SET CONSTRAINTS ALL DEFERRED` sonrasi FK denetimi COMMIT'e kadar
    // ertelenir; boylece cocuk satiri ebeveyninden ONCE eklenebilir.
    // DIKKAT: yalniz REFERANS DOGRULAMASI (FK) ertelenir. PK/UNIQUE/NOT
    // NULL indeks ve satir butunlugu dogrudur; ertelenirlerse indeks
    // tutarsiz birakilir ve geri alinamaz, bu yuzden ANINDA denetlenir.
    procedure CheckDeferredNow;
  public
    // ---- R-18: RBAC ----
    // Roller ve izinler SEMA ile birlikte saklanir (katalog), boylece
    // veritabani dosyasi baska bir baglamda acildiginda yetkiler de
    // tasinir. Super olmayan motor kullanici (FCurrentRole = '') her
    // cumleyi calistirabilir: yetki sistemi ACIKCA devreye girer,
    // varsayilan olarak her sey serbest kalir.
    procedure CreateRole(const AName: string; ASuper: Boolean);
    procedure DropRole(const AName: string);
    function RoleExists(const AName: string): Boolean;
    procedure GrantPriv(const ATable: string; APriv: Byte; const ARole: string);
    procedure RevokePriv(const ATable: string; APriv: Byte; const ARole: string);
    procedure SetCurrentRole(const AName: string);
    { v3.58: etkin rol. Oturumun kendi rolu varsa o, yoksa varsayilan
      (FCurrentRole). 'TVTableDb' tum baglantilarca paylasildigi icin
      yetki kararlari bu fonksiyondan gecmelidir. }
    function EffectiveRole: string;
    property CurrentRole: string read EffectiveRole write FCurrentRole;
    { F-46 (SKILL6 02): kimligi dogrulanmis principal ile SQL rolunu
      baglar. Sunucu (PG wire / SQL server) basarili kimlik dogrulamasindan
      SONRA cagirir. ASqlRole bos ise oturumun rolu yoktur; bu durumda
      yetki kararlari FAIL-CLOSED olur (motor yoneticisi degildir). }
    procedure BindSessionPrincipal(ASessionId: Cardinal;
      const AUser, ASqlRole: string);
    { F-46: oturum kapanirken principal/rol kayitlarini SILER. Aksi halde
      ayni oturum kimligi yeniden kullanildiginda yeni bir baglanti eski
      rolu miras alirdi. `TVSql.Destroy` cagirir. }
    procedure ReleaseSessionState(ASessionId: Cardinal);
    function SessionUser(ASessionId: Cardinal): string;
    function SessionBaseRole(ASessionId: Cardinal): string;
    function RoleCount: Integer;
    function GrantCount: Integer;
    // Ic denetim: rol verilen tablo uzerinde izne sahip mi?
    // Super rol veya rol belirtilmemesi durumunda TRUE doner.
    function RoleCan(const ATable: string; APriv: Byte): Boolean;
    // Dis denetim (executor): yetki yoksa hata firlatir.
    function PrivName(APriv: Byte): string;
    procedure RequirePriv(const ATable: string; APriv: Byte);
    // ---- R-19: ROW LEVEL SECURITY ----
    procedure SetRls(const ATable: string; AOn: Boolean);
    function RlsEnabled(const ATable: string): Boolean;
    procedure CreatePolicy(const ATable, AName: string; ACmd: Byte;
      const AUsing, ACheck: string);
    procedure DropPolicy(const ATable, AName: string);
    function PolicyCount: Integer;
    { Verilen tablo+komut icin gecerli USING kosullarini dondurur.
      Super rol / rol yoksa sonuc bos (RLS uygulanmaz). }
    function RlsUsing(const ATable: string; ACmd: Byte): TStrArray;
    { INSERT/UPDATE icin WITH CHECK kosullari. }
    function RlsCheck(const ATable: string; ACmd: Byte): TStrArray;
    function RlsApplies(const ATable: string): Boolean;
    procedure SetDeferred(AOn: Boolean);
    property Deferred: Boolean read FDeferred;
    function DeferrableFk(const T: TTableDef): Boolean;
    // ---- F-41: satir kilidi (SELECT ... FOR UPDATE) ----
    // ASession = 0 ise kilit alinmaz. Baska oturum ayni satiri tutuyorsa
    // ecLockConflict firlatilir. Ayni oturum kilidi yeniden alabilir.
    procedure LockRow(ASession: Cardinal; const Table, Pk: string);
    procedure UnlockRows(ASession: Cardinal);
    function RowLockOwner(const Table, Pk: string): Cardinal;
    function RowLockOwnerInt(const Table: string; V: Int64): Cardinal;
    procedure CheckRowWritableInt(const Table: string; V: Int64);
    { SKILL25: ayni aralik icin satir kilidi denetimini tek kritik bolgede
      yapar; kilit tablosu bosken anahtar string'i hic uretilmez. }
    procedure CheckRangeWritableInt(const Table: string;
      const Keys: array of Int64; AStart, ACount: Integer);
  private
    procedure DoCheckDeferred;
    { SKILL9 (Fix 9by): commit eden oturumun ertelenen satiri var mi?
      Kanca backend basina tektir; bu yardimci, baska oturumun
      ertelenen satirlarini yanlislikla denetlemeyi onler. }
    function HasDeferredFor(ASid: Cardinal): Boolean;
    procedure CheckRestrict(const T: TTableDef; const ParentVals: TStrArray;
      const Mode, NewVal: string; const RefColFilter: Integer = -1);
    // FK CASCADE/SET NULL icin: satiri dogrudan yazar (kisit denetimi
    // uygulanmaz -- zaten gecerli bir deger).
    procedure PutRow(const T: TTableDef; const Pk: string; const Vals: TStrArray;
      const Nulls: TNulArr = nil);
    // F-41: baska oturumun satir kilidi bu yazmayi engelliyor mu?
    procedure CheckRowWritable(const Table, Pk: string);
    function FastKeyHash(const T: TTableDef; const Pk: string): QWord;
    // ON DELETE/ON UPDATE degistirilebilir mi? (ALTER ile degismez)
    procedure SetFkAction(const Table, Column, RefTable: string;
      const OnEvent, Action: string);
    function IdxKey(TableId: Word; ColIdx: Integer): Int64;
    function IdxKeyPos(const T: TTableDef; IdxPos: Integer): Int64;   // F-17
    function IdxKeyOfRow(const T: TTableDef; IdxPos: Integer;
      const Vals: TStrArray): string;                            // F-18
    function IdxCtypeOfPos(const T: TTableDef; IdxPos: Integer): Byte;  // F-18
    function IdxPosOfKey(const k: Int64): Integer;                    // F-17
    function IdxOpTag(const Pk: string): string;
    procedure DropIdxPend(const k: Int64);
    procedure FreeIdxUniqMaps;
    procedure FreeIdxPend;
    procedure FlushIdxPending(const k: Int64; ACommit: Boolean = False);
    procedure SetIdxSkipFromEntries(const k: Int64; const E: TIdxEntries;
      AStamp: Int64 = -1);
    // P5: oturum ici indeks kopyasini guncel `.gen` damgasina baglar.
    // Yabanci commit damgayi artirinca TryGetIdxSource kopyayi atar.
    procedure NoteMemIdxStamp(const k: Int64);
    procedure DropMemIdxStamp(const k: Int64);
    // P5: kendi commit'imizden sonra TUM damgalari tazele (O(anahtar)).
    procedure CaptureMemIdxStamps;
    procedure RefreshMemIdxStamps;
    // SKILL12: kalici disk indeksi. Yol adi k'ya baglidir; dosya yoksa,
    // damgasi guncel degilse veya imzasi tanimla uyusmuyorsa
    // TryOpenDiskIdx False doner ve cagiran BELLEK yoluna duser.
    function  DiskIdxPath(const k: Int64): string;
    function  DiskIdxSig(const T: TTableDef; IdxPos: Integer): Int64;
    // SKILL12: disk indeksinin damgasi = tablo basina DURABIL commit
    // sayaci. `.gen` yoksa 0 doner; 0 damgasi yalnizca hic commit
    // edilmemis (bos) tablo icin guvenilirdir (bkz. DixStampOk).
    function  IndexStamp(ATableId: Word): Int64;
    function  TryGetDiskIdx(const k: Int64; const T: TTableDef; IdxPos: Integer;
      ACtype: Byte; const ACtypes: TByteArray; var Src: TIdxSource): Boolean;
    procedure PersistDiskIdx(const k: Int64; const T: TTableDef; IdxPos: Integer;
      const E: TIdxEntries; KeyCt: Byte; const Ctypes: TByteArray;
      AStamp: Int64);
    function  AttachDiskIdx(const k: Int64): Boolean;
    procedure PrepareDiskIdxCommit;
    procedure AddPersistPending(const k: Int64);
    procedure PersistPendingDiskIdx;
    procedure ApplyOpsToDisk(const k: Int64; Holder: TDixHolder;
      lastOp: TDictionary<string, TIdxOp>;
      oldKeys: TDictionary<string, string>;
      var ATook: Boolean);
    procedure ApplyDeleteOpsToDisk(Holder: TDixHolder; ops: TList<TIdxOp>);
    { SKILL29: basit tek kolonlu INT indeksler icin PK araligi silmeyi
      bekleyen islem listesi olusturmadan dogrudan disk agacina uygular. }
    procedure RetireIdxSkipLocked(const k: Int64);
    function CanDirectIdxRangeDelete(const T: TTableDef;
      ACount: Integer): Boolean;
    procedure ApplyDirectIdxRangeDelete(const T: TTableDef;
      ALoP, AHiP: Int64);
    procedure SortDixEntries(var A: TVDbDixEntries; ACmp: TDixCmpAdapter);
    procedure RebuildDiskIdxBulk(const k: Int64; Holder: TDixHolder;
      AStamp: Int64);
    procedure DropDiskIdx(const k: Int64);
    { SKILL31 §2: tutucuyu sozlukten cikarir ve birakildiginda eski
      .dix dosyasinin guvenli temizligini planlar. Aktif okur varsa
      dosya okur referansi bitene kadar yasamaya devam eder. }
    function RetireDiskIdx(const k: Int64): Boolean;
    { SKILL28 P1: hedef kolonu iceren ikincil indekslerin oturum ici
      kopyalarini ve bekleyen islemlerini gecersiz kilar. Sonraki okuma
      indeksi heap'ten yeniden kurar; commit'te disk agaci yeniden
      yazilmaz. Geri alma tam yeniden insa yolunu kullanir. }
    procedure InvalidateColIdxCache(TableId: Word; ColIdx: Integer);
    procedure FlushDiskIdxOnCommit;
    { SKILL30 §1: ertelenmis disk indeksi yazimlarini kapanis/yikimda
      durabil hale getirir (veri fsync + meta Durable=1 + meta fsync). }
    procedure FlushDurableDiskIdx;
    { SKILL31 §2: stale/bozuk oldugu icin dusurulen disk indekslerini
      kapanista heap'ten yeniden insa eder. Boylece ne eski dosya kalir ne
      de dosyasiz/stale indeks acilista gereksiz tam yeniden insaya zorlar. }
    procedure RebuildPendingDiskIdx;
    procedure InvalidateDiskIdx;
    procedure FreeDiskIdx;
    procedure PruneDiskIdxFiles;
    procedure FreeIdxSkips;
    procedure FlushRetiredSkips;
    function IdxTDefByKey(const k: Int64; out ColIdx: Integer): TTableDef;
    function IdxNPartsByKey(const k: Int64): Integer;
    function IdxCtypesByKey(const k: Int64): TByteArray;
    procedure SortIdxEntries(var E: TIdxEntries; Ctype: Byte);
    function IdxLowerBound(const E: TIdxEntries; Ctype: Byte; const Key, Pk: string): Integer;
    procedure IdxAdd(TableId: Word; ColIdx: Integer; const Key, Pk: string; Ctype: Byte);
    procedure IdxDel(TableId: Word; ColIdx: Integer; const Key, Pk: string; Ctype: Byte);
    // R-22 Full: CONCURRENTLY insa zinciri — anlik goruntu girdileri,
    // tanim cozumu, insa baslatma ve iptal etme.
    procedure BuildIdxEntries(const T: TTableDef; IdxPos: Integer;
      out E: TIdxEntries; out Ctypes: TByteArray; out KeyCt: Byte);
    function FindIdxDefById(ATableId: Word; const AIndexName: string;
      out t: TTableDef; out IdxPos: Integer): Boolean;
    procedure StartConcBuild(const t: TTableDef; IdxPos: Integer);
    procedure StopConcBuilders(const AIndexName: string = '';
      AOwnOnly: Boolean = False);
    procedure BuildOneIndex(const T: TTableDef; IdxPos: Integer);
    function IdxColsOf(const T: TTableDef; IdxPos: Integer): TIntArray;
    // F2-11: IdxPos konumundaki indeks ColIdx kolonunu iceriyor mu?
    // (cok kolonlu indeksler icin Col listesine de bakar)
    function IdxHasCol(const T: TTableDef; IdxPos, ColIdx: Integer): Boolean;
    function IdxCtypesOf(const T: TTableDef; IdxPos: Integer): TByteArray;
    procedure SortIdxEntriesCols(var E: TIdxEntries; const Ctypes: TByteArray);
    procedure IdxAddRow(const T: TTableDef; const Vals: TStrArray;
      const Pk: string; const OnlyPos: Integer);
    procedure IdxDelRow(const T: TTableDef; const Vals: TStrArray;
      const Pk: string; const OnlyPos: Integer);
    { SKILL27 P3: ayni tablo icin toplu indis silme — FIdxCs bir kez alinir,
      islemler IdxDelRow ile ayni sirada FIdxOps'a eklenir (undo korunur). }
    procedure IdxDelRowsBatch(const T: TTableDef; const Pks: TStrArray;
      const Rows: TStrMatrix);
    procedure IdxDelRowsKeyedBatch(const T: TTableDef; const Pks: TStrArray;
      const IdxKeys: array of TStrArray);
    procedure IdxDelRowLocked(const T: TTableDef; const Vals: TStrArray;
      const Pk: string; const OnlyPos: Integer);
    // P-65: bu tabloda IdxAddRow'yi gereken is var mi? (T.Idx dolu veya
    // lazy PK indeksi kurulmus). Tek girdili onbellek — bakiniz FHasIdxWork*.
    function HasIdxWork(const T: TTableDef): Boolean;
    procedure BuildPkIdx(const T: TTableDef; out E: TIdxEntries);
    { R3: cagiran is parcacigi motor kilidini (FEngCs) tutuyor mu?
      Tembel insa noktalari bu durumda FIdxBuildCs ALMAZ; aksi halde
      FEngCs -> FIdxBuildCs ters cevrilmesi kilitlenme uretir. }
    function EngGateHeldNow: Boolean;
    { Kurucularin ortak alan kurulumu (Sprint 2.7). }
    procedure InitCore;
    { SKILL9 (Fix 2b): motorun tam tazeleme bildirimi - YALNIZCA sayac
      artirir (motor kilitleri altinda cagrilir; I/O ve kilit YASAK). }
    procedure NoteStoreRefreshed;
    // Satirin TUM indekslerine ait anahtarlarini hesaplar (cok kolonlu destek)
    procedure IdxKeysOfRow(const T: TTableDef; const Vals: TStrArray;
      out Keys: TStrArray);
  public
    constructor Create(AKv: TVDb);
    { Sprint 2.7: motoru dogrudan IVDbBackend olarak alan kurucu (v3 sayfa
      motoru). `Kv` bu durumda nil'dir. }
    constructor CreateBackend(const ABackend: IVDbBackend);
    destructor Destroy; override;
    procedure Open(const Dir: string);
    procedure Close;
    { Sprint 3.2: dosya disaridan degistirildi (RESTORE). Bellekteki sema,
      indeksler ve ertelenen kisit listesi atilir; sema diskten yeniden
      yuklenir. Indeksler ilk okumada tembel yeniden kurulur. }
    procedure ReloadSchema;
    { SKILL9 (Fix 2b): motor tam tazeleme yaptiysa ve bu oturumun sema
      degisikligi yoksa FTables'i diskten YENIDEN yukler. YAZMA kilidi
      altinda cagrilmalidir (TVTableDb.Lock bunu yapar). FSchemaDirty ise
      DOKUNMAZ: yarim DDL'in uzerine yazmak yerine GuardSchemaLoss karar
      verir (fail-closed). }
    procedure RefreshSchemaIfStoreRefreshed;
    // ddl/dml
    procedure CreateTable(const Name: string; const Cols: TColArray; PkIndex: Integer;
      const Checks: TWhereGroups; const Fks: array of TFkDef;
      const PartitionType: string = ''; const PartitionCol: string = '';
      const PartitionValues: TStringList = nil);
    procedure DropTable(const Name: string);
    // ALTER TABLE: sema degisikligi, satirlar yeniden kodlanir.
    // Satirlar tek tek okunup yeni semayla yeniden yazilir (append-only
    // motor oldugu icin eski surumler olu olur; AutoCompact temizler).
    // DDL geri alinabilsin diye batch varsa ic ice batch ACILMAZ.
    procedure AlterAddColumn(const Table: string; const Col: TColDef;
      const After: string; const HasDef: Boolean; const DefVal: string);
    procedure AlterDropColumn(const Table, Column: string);
    procedure AlterRenameColumn(const Table, OldName, NewName: string);
    procedure AlterColumnType(const Table, Column, NewType: string);
    procedure AlterSetDefault(const Table, Column: string;
      const HasDef: Boolean; const DefVal: string);
    procedure AlterDropDefault(const Table, Column: string);
    procedure AlterSetNotNull(const Table, Column: string; const On: Boolean);
    procedure AlterRenameTable(const OldName, NewName: string);
    // NOT: index ekleme/kaldirma icin CreateIndex/DropIndex kullanilir
    // (SQL'de zaten CREATE/DROP INDEX olarak var).
    // Semayi degistirip tum satirlari yeniden kodlar. asmap: yeni sema
    // her sutunu icin kaynak kolon indeksi (-1 = yeni). Sonra index/CHK/FK
    // yeniden kurulur.
    procedure RewriteTable(const T: TTableDef; const asmap: TIntArray;
      out AnyNull: Boolean);
    procedure RewriteTableRows(const T: TTableDef; const asmap: TIntArray;
      const Pks: TStrArray; const Rows: TStrMatrix;
      const SrcNulls: TNullMatrix; out AnyNull: Boolean);
    procedure FixCheckCols(var T: TTableDef; const asmap: TIntArray);
    procedure CloneDef(const Src: TTableDef; out Dst: TTableDef);
    function SqlTypeToCtype(const S: string): Byte;
    procedure BeginBatch;
    procedure BeginBatchDml; // sema degistirmeyecek DML icin sema yedegi almaz
    procedure CommitBatch;
    procedure AbortBatch; // FKv abort + index onarimi
    { v3.2: SAVEPOINT / ROLLBACK TO / RELEASE SAVEPOINT (R-02).
      Parti yoksa ortuk islem baslar. Istisnalar: ecDuplicateSavepoint,
      ecSavepointNotFound (v2 TVDb ile ayni kod ve mesaj duzeni). }
    procedure Savepoint(const Name: string);
    procedure RollbackToSavepoint(const Name: string);
    procedure ReleaseSavepoint(const Name: string);
    // KR-7: Kilit API.
    // TVSql uzerinden calisanlar Exec/ExecAll/ExecAll zaten kilit alir.
    // Lock/Unlock = yazma kilidi (INSERT/UPDATE/DELETE/DDL).
    // LockRead/UnlockRead = okuma kilidi (SELECT, paralel calisabilir).
    procedure Lock;
    procedure Unlock;
    procedure LockRead;
    procedure UnlockRead;
    function TableExists(const Name: string): Boolean;
    function GetTable(const Name: string): TTableDef;
    function TableNames: TStrArray;
    // 2026-10-05 CDC: dis dunyadan satir cozumu + id->tablo adi
    // (VDbCdc bu ikisini ister; DecodeRow implementation icindedir)
    function DecodeRowDataPublic(const B: TBytes; out TableId: Word;
      out Pk: string; out Vals: TStrArray): Boolean;
    function GetTableNameById(AId: Word): string;
    // satir: values[] string formda, tip donusumu burada
    // P-55: ATableDef verilirse GetTable cagrisi atlanir (fast path zaten
    // tablo tanimini cekmistir). Nil ise eski davranis.
    procedure Insert(const Table: string; const ColNames, StrVals: array of string;
      ATableDef: PTableDef = nil);
    { v3.71 / SKILL6 03 (F-49, 2c): INSERT + NULL maskesi. Nulls[] VERILEN
      kolonlar sirasindadir (StrVals ile ayni hiza; True = NULL). nil ise
      eski metin kurali ('' = NULL) aynen korunur. }
    procedure InsertEx(const Table: string; const ColNames, StrVals: array of string;
      const Nulls: TNulArr; ATableDef: PTableDef = nil);
    // G/1: toplu eklemede duplicate check atlama. True iken Insert, PK
    // cakisma denetimi yapmaz (FKvB.Exists cagirmaz). Cagiran benzersiz
    // PK garantisi vermelidir. Varsayilan False.
    property SkipDupCheck: Boolean read FSkipDupCheck write FSkipDupCheck;
    { SKILL26 P1: yalniz basit tablolar (INT/STR, kisitsiz, indekssiz,
      tetikleyicisiz, RLS'siz) icin dusuk tahsisli, dogrudan SQL literal
      INSERT hizli yolu. Desteklenmeyen durumda HICBIR durumu degistirmeden
      False doner ve cagiran genel yola dusurur. }
    function FastLiteralInsert(const Table, Sql: string; ValuesPos: Integer;
      const ColNames: array of string; ACancel: TFastInsertCancelProc;
      out RowsDone: Integer): Boolean;
    // COKMULU ekleme (tek atomik batch): Values satirlari = VALUES gruplari.
    procedure BatchInsert(const Table: string; const ColNames: array of string;
      const Rows: array of TStrArray);
    function Delete(const Table: string; const Pk: string): Boolean; overload;
    // P-155: satir degerleri cagiranda HAZIRSA (on-okuma zaten yapildi)
    // ReadRow tekrari atlanir. Vals TAM satir olmali (tum kolonlar).
    function DeleteKnown(const Table: string; const Pk: string;
      const Vals: TStrArray): Boolean;
    { H29: PK ordinal onbellegi (artan INT PK eklemelerinde O(1) guncel).
      FastDeletePkRange yalniz onbellek gecerliyken ve cagiran semantik
      kosullari (tetikleyici/RLS/indeks/FK yok) dogruladiysa kullanilir. }
    procedure PkOrdAdd(TableId: Word; V: Int64; KeyHash: QWord);
    procedure PkOrdInvalidate(TableId: Word);
    procedure PkOrdInvalidateAll;
    procedure PkOrdFillHints;
    function FastDeletePkRange(const Table: string; ALo, AHi: Int64;
      out ADeleted: Integer): Boolean;
    function CanFastPkRangeDelete(const Table: string;
      AllowIndexed: Boolean = False): Boolean;
    { H29b: PK BETWEEN araliginda tek INT kolonu basit SET (x = x op k
      veya x = k) icin indeks/kisit/FK'siz tabloda hizli guncelleme. }
    function FastUpdatePkRange(const Table: string; ALo, AHi: Int64;
      ColIdx: Integer; SetMode: Boolean; Op: Char; Operand: Int64;
      out AUpdated: Integer): Boolean;
    { SKILL28 P1: basit indeksli esitlik/aralik WHERE'li, hedef kolonu
      indekssiz (veya metin) UPDATE icin satir-basi hizli yama. Indeksli
      tabloda hedef kolon indekste degilse ikincil indekslere dokunmaz;
      semantik kosullar cagiran tarafindan dogrulanir. }
    function FastUpdateByIndexRange(const Table: string; PredCol: Integer;
      const PredOp: string; PredVal: Int64; ColIdx: Integer; IsText: Boolean;
      SetMode: Boolean; Op: Char; Operand: Int64; const TextVal: string;
      out AUpdated: Integer): Boolean;
    function DeleteWhere(const Table: string; const Groups: TWhereGroups): Integer;
    function ReadRow(const Table: string; const Pk: string; out Vals: TStrArray): Boolean;
    // SKILL30: tablo tanimi hazirken ikinci GetTable/VDbNorm atlanir.
    function ReadRowT(const T: TTableDef; const Pk: string; out Vals: TStrArray): Boolean;
    // SKILL31 §5: degerleri cozmeden satir varligini/bicimini dogrular.
    function ReadRowPkOnlyT(const T: TTableDef; const Pk: string): Boolean;
    { v3.71 / SKILL6 03 (F-49) asama 2b: ReadRow + NULL maskesi. Nulls[i] =
      True ise Vals[i] NULL'dur. Maske her zaman kolon sayisi kadardir. }
    function ReadRowEx(const Table: string; const Pk: string;
      out Vals: TStrArray; out Nulls: TNulArr): Boolean;
    // H26: tablo tanimi hazirken GetTable/VDbNorm atlanir.
    function ReadRowExT(const T: TTableDef; const Pk: string;
      out Vals: TStrArray; out Nulls: TNulArr): Boolean;
    // DELETE/UPDATE icin WHERE'i tam tarama yapmadan daraltmayi dener:
    // PK nokta aramasi (O(1)) veya indeks dilimi. False -> tam tarama.
    function CandidatePks(const T: TTableDef; const Groups: TWhereGroups;
      out Pks: TStrArray; out Rows: TStrMatrix): Boolean;
    function ScanRows(const Table: string; out Pks: TStrArray; out Rows: TStrMatrix): Integer;
    { v3.71 / SKILL6 03 (F-49): NULL maskesi ile tarama. Rows[i] metin
      kanalidir; Nulls[i][j] = True ise o hucre NULL'dur (Rows[i][j] = ''
      ise "bos metin" degil "NULL" demektir). Ayni satir kumesi, ayni pk
      sirasi. Maske satirlari arasinda daima ayrilir (Rows ile ayni uzunluk).
      Cagiran maske ile yazarsa (EncodeRowEx) bos metin korunur. }
    function ScanRowsEx(const Table: string; out Pks: TStrArray;
      out Rows: TStrMatrix; out Nulls: TNullMatrix): Integer;
    // R-13 Full: bolme filtreli tarama (partition pruning). Hedef kumesi
    // DISINDAKI satirlar hic materialize edilmez; sonuc kumesi degismez
    // (WHERE tum aday satirlarda yeniden dogrulanir - ust kume garantisi).
    function ScanRowsPart(const Table: string; out Pks: TStrArray;
      out Rows: TStrMatrix; const Targets: TPartTargets): Integer;
    { v3.71 / SKILL6 03 (F-49): bolme filtreli tarama + NULL maskesi. }
    function ScanRowsPartEx(const Table: string; out Pks: TStrArray;
      out Rows: TStrMatrix; out Nulls: TNullMatrix;
      const Targets: TPartTargets): Integer;
    { v3.2: AS OF — sayfa imajli WAL'de Sequence commit'i sonundaki tutarli
      goruntuden tabloyu okur. True: satirlar kuruldu; ActualSequence < 0 ise
      WAL penceresi BOS (gecmis yok, cagiran acik hata verir). False: bu
      backend anlik goruntu sunmuyor (v2 — mantiksal WAL yolu kullanilir). }
    function ScanRowsAt(const Table: string; Sequence: Integer;
      out Pks: TStrArray; out Rows: TStrMatrix;
      out ActualSequence: Integer): Boolean;
    { v4: mantiksal degisim gunlugunden tablo goruntusu. Hedef zaman (UTC
      ms) ve/veya kalici surum (gunluk seq) verilir; Actual* gercekte
      ulasilan noktadir. False: backend gunlugu sunmuyor (v2). }
    function ScanRowsAtLog(const Table: string; TimestampMs, Version: Int64;
      out Pks: TStrArray; out Rows: TStrMatrix;
      out ActualTsMs, ActualSeq: Int64): Boolean;
    // R-13 Full: bolme anahtari DEGERININ dusecegi bolum (-1 = hesaplanamadi)
    function PartValueOf(const T: TTableDef; const Val: string): Integer;
    // R-13 Full: satirin bolum numarasi (-1 = bolunmemis/cozulemedi)
    function PartRowOf(const T: TTableDef; const Row: TStrArray): Integer;
    // R-13 Full: toplam bolum sayisi (0 = bolunmemis)
    function PartCountOf(const T: TTableDef): Integer;
    // R-13 Full: bolum etiketi (SHOW PARTITIONS ciktisi icin)
    function PartLabelOf(const T: TTableDef; PartNo: Integer): string;
    function UpdateWhere(const Table: string; const SetCols: array of string;
      const SetExprs: TSetExprs; const Groups: TWhereGroups): Integer;
    // Tek satiri YERINDE gunceller (sil+insert YAPMAZ).
    // UpdateWhere ve SQL katmani (ExecUpdate) bunu paylasir; boylece
    // ON DELETE CASCADE / RESTRICT mantigi tek yerde ve dogru yerde calisir.
    // (F1-4: SQL UPDATE once Delete+Insert yapiyordu; ilgisiz kolon
    //  degisikligi bile cocuk satirlari ON DELETE CASCADE ile siliyordu.)
    // False donerse satir bulunamadi (hicbir sey yazilmadi).
    // PreReadVals: satir onceden okunduysa (ReadRow) eski degerleri verir;
    // icinde IKINCI KEZ ReadRow (KV Get + DecodeRow) yapilmaz. nil ise
    // eskisi gibi satir okunur. UPDATE hizli yolu ve genel yol bunu
    // kullanir: satir zaten eldeyken tekrar diskten cozmek israftir.
    function UpdateRowInPlace(const Table: string; const Pk: string;
      const SrcVals: TStrArray; PreReadVals: TStrArray = nil;
      const NewNulls: TNulArr = nil; const PreReadNulls: TNulArr = nil): Boolean;
    // H26: tablo tanimi hazirken GetTable/VDbNorm atlanir.
    function UpdateRowInPlaceT(const ATable: TTableDef; const Pk: string;
      const SrcVals: TStrArray; PreReadVals: TStrArray = nil;
      const NewNulls: TNulArr = nil; const PreReadNulls: TNulArr = nil): Boolean;
    { v3.71 / SKILL6 03 (F-49, 2c): UpdateRowInPlace + NULL maskesi.
      NewNulls = YENI satirin TAM maskesi (dokunulmayan kolonlarin eski
      bitleri cagiranda korunur). PreReadNulls = on-okunan satirin maskesi;
      degisiklik karsilastirmasi maskeyi de kapsar (NULL -> '' gercek
      degisikliktir). nil maske = eski metin kurali ('' = NULL) aynen. }
    // UPDATE SET ifadesini SATIR BASINA hesaplar.
    function EvalSetExpr(const T: TTableDef; const E: TSetExpr;
      const Old: TStrArray; const ColName: string): string;
    function DataKeyCount: Integer; // sema kaydi haric veri sayisi
    // secondary index (bellek-ici, veriden turetilir; crash-safe)
    procedure CreateIndex(const Table, IndexName, Col: string);
    procedure CreateIndexCols(const Table, IndexName: string; const Cols: TStrArray;
  Unique: Boolean = False; const Predicate: string = '';
  const ExprText: string = ''; const Incl: TStrArray = nil;
  Concurrent: Boolean = False);   // F2-23, F-17, F-18, F-19, R-22 Full
    procedure DropIndex(const IndexName: string);
    // R-22 Full: bitmis CONCURRENTLY insalarini finalize eder (sonraki
    // cumleler cagririr; AForce=True bekleyen insalari da bitirir —
    // ALTER COLUMN TYPE gibi "onceden temiz baslangic" gereken yerlerde).
    procedure PollConcurrentIndexes(AForce: Boolean = False);
    // R-22: surmekte olan CONCURRENTLY insa sayisi (test/gozlem).
    function ConcIdxBuildersActive: Integer;
    function IndexNames(const Table: string): TStrArray;
    function TryGetMemIndex(TableId: Word; ColIdx: Integer; out Entries: TIdxEntries): Boolean;
    function TryGetIdxSource(TableId: Word; ColIdx: Integer; out Src: TIdxSource): Boolean;
    { H18: indeks kaynagi HAZIR mi? Insa tetiklemez. H3'un pahali
      BuildOneIndex cagrisini onlemek icin kullanilir. }
    function IdxSourceReady(TableId: Word; ColIdx: Integer): Boolean;
    function IdxNParts(TableId: Word; ColIdx: Integer): Integer;
    function IdxPosOfName(const Table, IdxName: string): Integer;      // F-19
function IdxEntryCount(TableId: Word; IdxPos: Integer): Integer;      // F-17
    function IdxPosOfCol(TableId: Word; ColIdx: Integer): Integer;   // F-19
    function IdxCoversAll(const Td: TTableDef; IdxPos: Integer): Boolean;  // F-19
    function ReadRowCovered(const Td: TTableDef; IdxPos: Integer;
      const Entry: TIdxEntry; out Vals: TStrArray): Boolean;         // F-19
function IdxColsOfPosTable(TableId: Word; IdxPos: Integer): TIntArray;  // F-17
function IdxColsOfTable(TableId: Word; ColIdx: Integer): TIntArray;
    // Tum bellek indekslerini veriden yeniden kurar (SQL: REINDEX)
    procedure RebuildIndexes;
    // F-33: VIEW
    procedure CreateView(const ViewName: string; const SelectStmt: Pointer;
      const SelectText: string; const IfNotExists: Boolean);
    function ViewExists(const Name: string): Boolean;
    procedure DropView(const ViewName: string; const IfExists: Boolean);
    // F-34: MATERIALIZED VIEW
    procedure CreateMaterializedView(const ViewName: string; const SelectStmt: Pointer;
      const SelectText: string; const IfNotExists: Boolean);
    function MaterializedViewExists(const Name: string): Boolean;
    procedure DropMaterializedView(const ViewName: string; const IfExists: Boolean);
    // F-34: SELECT sonucunu MV tablosuna yazan yardimcilar (executor cagirir)
    procedure AddMaterializedViewColumn(const ViewName, ColName: string);
    procedure InsertMaterializedViewRow(const ViewName: string; const StrVals: TStrArray);
    procedure ClearMaterializedView(const ViewName: string);
    procedure ResetMaterializedView(const ViewName: string);
    function MaterializedViewColCount(const ViewName: string): Integer;
    function GetMaterializedViewSelect(const ViewName: string): Pointer;
    // DIKKAT: SelectStmt POINTER olarak saklanir ve AST Free edilince
    // dangling pointer olur. REFRESH bu yuzden SelectText METNINI kullanir.
    function GetMaterializedViewSelectText(const ViewName: string): string;
    function ScanMaterializedView(const ViewName: string;
      out Pks: TStrArray; out Rows: TStrMatrix): Integer;
    // F-33: view/tablo tanimini hata vermeden al
    function TryGetTableDef(const Name: string; out Td: TTableDef): Boolean;
    procedure RefreshMaterializedView(const ViewName: string; const Concurrently: Boolean);
    // F-35: STORED PROCEDURE
    // DIKKAT: imza asagida F-35 bolumunde TEKRAR bildirilir; eski
    // "const Args: TObject" bildirimi kaldirildi (forward declaration
    // not solved hatasi veriyordu).
    { RETURNING support: UYGULANMIS (stub degil). SQL yolu
      VDbExecutor'daki INSERT/UPSERT/UPDATE/DELETE RETURNING dallarindan
      bu iki metoda iner; ayrintili durum: docs/engineering/SQL_STUB_SURFACE.md. }
    function InsertReturning(const Table: string; const ColNames, Values: TStrArray;
      out OutPk: string; out OutVals: TStrArray;
      const Nulls: TNulArr = nil): Boolean;
    function UpsertRowReturning(const Table: string; const ColNames, Values: TStrArray;
      const OnConflictAction: TOnConflictAction;
      const OnConflictTarget: TStrArray;
      const SetValues: TSetValuePairs;
      out OutPk: string; out OutVals: TStrArray;
      ANotify: TUpsertNotify = nil; const Nulls: TNulArr = nil): Boolean;
    { Sprint 2.9: ON CONFLICT(<hedef>) icin UNIQUE indeks uzerinden catisan
      satirin PK'sini bulur. PK catismasi yolundan AYRI tutulur: PK'siz
      tabloda ON CONFLICT(a) (a UNIQUE) eskiden hicbir sey yapmiyordu. }
    function FindConflictPk(const T: TTableDef; const Vals: TStrArray;
      const Target: TStrArray; out FoundPk: string): Boolean;
    // F-35: User-defined function / procedure support
    function FunctionExists(const FuncName: string): Boolean;
    function ExecuteFunction(const FuncName: string; const Args: TStrArray): string;
    procedure CreateFunction(const FuncName: string;
      const Params: array of TFunctionParameter; const ReturnType: string;
      const Language, Body: string; const IfNotExists: Boolean);
    procedure DropFunction(const FuncName: string; const IfExists: Boolean);
    function ProcedureExists(const ProcName: string): Boolean;
    // F-35: govde AST'si katalogda SAKLANIR (CREATE cumlesi bitince AST
    // Free edilir; govde pointer'i olsaydi dangling pointer olurdu).
    // Sahiplik katalogdadir: Drop* ve Close serbest birakir.
    function GetFunctionDef(const Name: string; out Def: TFunctionDef): Boolean;
    function GetProcedureDef(const Name: string; out Def: TFunctionDef): Boolean;
    procedure SetFunctionBody(const Name: string; ABody: TObject);
    procedure SetProcedureBody(const Name: string; ABody: TObject);
    procedure CreateProcedure(const ProcName: string;
      const Params: array of TFunctionParameter; const Language,
      Body: string; const IfNotExists: Boolean);
    procedure DropProcedure(const ProcName: string; const IfExists: Boolean);
    { ---------- F-36 TRIGGER KATALOGU ----------
      Govde ve WHEN ifadesi AST (TSqlStmtNode/TSqlExprNode) olarak
      saklanir ve katalog TARAFINDAN SAHPLENILIR. Bu yuzden
      CreateTrigger'a verilen govdeyi cagiran AST'den TSqlStmtNode
      pointer'ini nil'lemesi gerekir. }
    procedure CreateTrigger(const TrgName, TableName: string;
      const Events: array of Byte; Timing, ForEach: Byte;
      const IfNotExists: Boolean);
    procedure SetTriggerDef(const TrgName: string; const WhenCond,
      Body: TObject);
    procedure DropTrigger(const TrgName: string; const IfExists: Boolean);
    function TriggerExists(const TrgName: string): Boolean;
    function GetTriggerDef(const TrgName: string; out Def: TTriggerDef): Boolean;
    // Tablo + zamanlama + olay verilen TUM tetikleyiciler (adi sirali).
    // Tetikleyici yoksa bos dizi doner (cagiran Free ETMEZ).
    function TriggersFor(const TableName: string; Timing, Ev: Byte): TStrArray;
    // Tabloyu silmeden ONCE bagli tetikleyicileri de kaldirir; aksi
    // halde yalniz tabloya sahip, tetikleyicisiz (orphan) kayit kalir.
    procedure FreeAllTriggers;
    procedure DropTriggersOfTable(const TableName: string);
    procedure ClearTriggers;
    procedure CallProcedure(const ProcName: string; const Args: TStrArray;
      out Results: TStrArray);
    // F-33: view taniminin SELECT METNI (AST katalogda saklanmaz;
    // CREATE bitince Free edilir -> dangling pointer olur).
    function ViewSelectText(const ViewName: string): string;
    function IsView(const Name: string): Boolean;
    property Kv: TVDb read FKv;
    { SK15-05: veritabani dizini (izleyen ayirici ile). Bakim isleri
      defteri bu dizinde `vdb_jobs.txt` olarak durur; arka plan parcacigi
      YOK, host kendi thread'inden RunDue cagirir. }
    property Dir: string read FDir;
    { Sprint 2.6 (2026-10-24): motor arayuzu. SQL/executor katmani satir
      yolunda bunu kullanir; boylece altinda v2 (satir-kayit dosyasi) ya da
      v3 (4 KB sayfa motoru) olabilir. `Kv` yalnizca henuz arayuzde
      olmayan cekirdek islemleri (Verify/Backup/arsiv/replication/zone-scan
      gibi v2'ye ozgu yollar) icin duruyor. }
    property Backend: IVDbBackend read FKvB;
    { SKILL12: disk indeksi olcum sayaclari (kapi kaniti icin). Hits: disk
      agacindan SERVIS EDILEN okuma sayisi; Builds: diske YAZILAN (yeniden
      insa/toplu yazim) indeks sayisi. Yeniden acilmis bir veritabaninda
      ilk sorgudan sonra Hits > 0 ve Builds = 0 ise indeks GERCEKTEN
      diskten okunuyor demektir (RAM'e yuklenmedi). }
    property DiskIdxHits: Int64 read FDiskIdxHits;
    property DiskIdxBuilds: Int64 read FDiskIdxBuilds;
    { SKILL9 (Fix 9s): son commit'te DURABIL yazimdan SONRA olusan bakim
      sorunu; bos ise sorun yok. Commit yine basarilidir. }
    property PostCommitError: string read FLastPostCommitErr;
  end;

const
  // FK referans aksiyonlari
  VDB_FK_RESTRICT = 'RESTRICT';
  VDB_FK_CASCADE = 'CASCADE';
  VDB_FK_SETNULL = 'SETNULL';
  VDB_FK_SETDEFAULT = 'SETDEFAULT';


  // --- Yardimci fonksiyonlar (AST ve diger birimler icin) ---
{function VDbNorm(const S: string): string;
function VDbFloatToStr(V: Double): string;
function VDbParseInt(const S: string; out V: Int64): Boolean;
function VDbParseFloat(const S: string; out V: Double): Boolean;
function VDbNormValue(Ctype: Byte; const S: string): string; }

function VDbHashKey(const Table, Pk: string): QWord;
function VDbNorm(const S: string): string;
{ KR-8 (2026-10-17): VDbHashKey'in BOLUNEBILIR hali. VDbHashKey
  UTF8Encode(Norm(Table)+#0+Pk) baytlari uzerinde FNV kosar. #0 ayirici
  surrogat cifti sinirini kestigi icin on-ek, Pk baytlarindan bagimsizdir:
    UTF8(Norm(Table)+#0+Pk) == UTF8(Norm(Table)+#0) ++ UTF8(Pk)
  DOLAYISIYLA:
    VDbHashKeyBytes(VDbHashKeyPrefix(T), pkUtf8, n)
      == VDbHashKey(T, Utf8Decode(pkUtf8))   (gecerli UTF-8 icin birebir)
  Amac: aggregate taramasinda pk string'ini (SetString + UTF8Decode) HIC
  kurmadan, satirdaki ham UTF-8 pk baytlari uzerinde ayni hash'i uretmek. }
function VDbHashKeyPrefix(const Table: string): QWord;
function VDbHashKeyBytes(h: QWord; PkUtf8: PByte; PkLen: Integer): QWord;
{ v3.2 "satir varint": INT kolon yuku.
  vlen = 8 -> ESKI bicim: ham little-endian Int64 (okunmaya devam eder).
  vlen = 1..7 -> zigzag LEB128 (kucuk degerler 1-3 bayt).
  Baska vlen gecersizdir; kanonik olmayan (kesik/uzatilmis) varint de
  reddedilir. Boylece eski dosyalar okunur, yeni satirlar eski ikilide
  sessizce YANLIS deger uretmez (o ikili vl<>8 gorup satiri reddeder). }
function VDbIntFromPayload(B: PByte; Len: Integer; out V: Int64): Boolean;
{ H1 (2026-10-18): DecodeRow'un PByte+Len surumu (TBytes ayirmaz).
  Filtered SELECT'in AKISLI taramasinda kaydi TStrArray'e cozmek icin;
  DecodeRow ile BIREBIR ayni deger bicimlerini uretir. }
function VDbDecodeRawRowP(B: PByte; Len: Integer;
  out TableId: Word; out Pk: string; out Vals: TStrArray): Boolean;
{ H1 (2026-10-18): VDbPeekRawRowP'nin verdigi ofset/tip dizilerinden
  TStrArray kurar (yeniden cozmeden). Deger bicimi DecodeRow ile BIREBIR
  aynidir; filtreli SELECT'in ham-yuklem yolunda kullanilir. }
procedure VDbRowFromOffsetsP(B: PByte; ColCount: Integer;
  const FType: array of Byte; const FOff, FLen: array of Integer;
  out Vals: TStrArray);
{ P-90: kolon budama — yalnizca Need[i]=True kolonlari cozer.
  Diger kolonlar '' birakilir. Cagri tarafinda Need dogru boyutta olmali. }
procedure VDbRowFromOffsetsMaskP(B: PByte; ColCount: Integer;
  const FType: array of Byte; const FOff, FLen: array of Integer;
  const Need: array of Boolean; out Vals: TStrArray);
{ H12: tek kolonu cozer (top-N akisli taramada tum satiri string
  matrisine cevirmeden siralama anahtarini almak icin). Deger bicimi
  VDbRowFromOffsetsP ile birebir aynidir. }
function VDbColFromOffsetsP(B: PByte; ColCount, Col: Integer;
  const FType: array of Byte; const FOff, FLen: array of Integer): string;
{ P-163: tek kolonu TIPLI hucreye cozer (INT/FLOAT/BOOL sayisal kalir,
  string'e cevrilmez). Deger bicimi VDbColFromOffsetsP ile aynidir;
  bos/NULL hucre vckNull olur. Metin cozumu ayni kod yolunu kullanir.
  SOZLESME: Cell TAZE (sifirlanmis) olmalidir; eski bir string degeri
  tutuyorsa serbest birakilmaz (satir basina refcount cagrisi tasarrufu). }
procedure VDbColToCellP(B: PByte; ColCount, Col: Integer;
  const FType: array of Byte; const FOff, FLen: array of Integer;
  out Cell: TVdbCell);
{ P-93: tek gecis — peek + decode birlesik. VDbPeekRawRowKeyHashTo +
  VDbRowFromOffsetsP'nin yaptigi isi tek dongude yapar; FType/FOff/FLen
  ara dizileri yazilmaz/okunmaz. Kolonlar dogrudan Vals'e cozulur.
  KeyHash, VDbHashKeyBytes ile uretilir (P-90d ile birebir).
  Basarisizsa Result=False, KeyHash gecersizdir. }
function VDbDecodeStreamRowP(B: PByte; Len, ColCount: Integer;
  HashPrefix: QWord; out TableId: Word; out KeyHash: QWord;
  var Vals: TStrArray): Boolean; inline;
{ P-18a (2026-10-16): VDbPeekRawRow'un PByte+Len surumu. ScanRawIter
  geri-cagrisinda kayit tamponu TBytes DEGIL, chunk icinde bir araliktir;
  yeni TBytes ayirmadan ayni sinir kontrolleriyle onizlenir. Semantigi
  VDbPeekRawRow ile birebir ayni (eski sema/kesik kayit -> False). }
function VDbPeekRawRowP(B: PByte; Len, ColCount: Integer;
  out TableId: Word; out Pk: string;
  var FType: array of Byte; var FOff, FLen: array of Integer): Boolean;
{ P-152: yalnizca pk'yi cozer; tum kolon ofsetleri yurunmez. Top-N
  akisinda kabul edilen her satir icin tam onizleme gereksiz pahaliydi
  (tek yonlu artan veride her satir kabul edilir). Bozuk kayit -> False. }
function VDbRawPkP(B: PByte; Len: Integer; out Pk: string): Boolean;
{ KR-8 (2026-10-17): VDbPeekRawRowP ile AYNI sinir kontrolleri, ama pk
  string'ini KURMAZ; bunun yerine oncelikle VDbHashKeyPrefix(Table) ile
  hesaplanmis HashPrefix tohumunun uzerine satirdaki ham pk baytlarini
  katip KeyHash'i dondurur. Birebir VDbHashKey(Table, Pk) degeri. pk
  yalnizca carpisma denetimi icin gereken hash'tir; metin lazimsa
  VDbPeekRawRowP kullanilmaya devam edilir (bkz. PkBuildPeekCb). }
function VDbPeekRawRowKeyHash(B: PByte; Len, ColCount: Integer;
  out TableId: Word; HashPrefix: QWord; out KeyHash: QWord;
  var FType: array of Byte; var FOff, FLen: array of Integer): Boolean;
{ KR-8c (2026-10-17): VDbPeekRawRowKeyHash'in ERKEN KOLON-DURMALI hali.
  Kolon dizini yalnizca 0..MaxCol icin cozulur; sonraki kolonlar yurunmez.
  Cagri, FOff/FLen'in > MaxCol indekslerini kullanmamayi taahhut eder.
  cc==ColCount sema kontrolu korunur. Aggregate'in OKUMADIGI kuyruk
  kolonlarindaki dahili bozulma bu yoldan yakalanmaz (KR-1B COUNT ile ayni
  kategoride, kullanici onayli gevseme); deger dogrulugu degismez. MaxCol<0
  => hic kolon cozulmez (COUNT(*) tumu). }
function VDbPeekRawRowKeyHashTo(B: PByte; Len, ColCount: Integer;
  out TableId: Word; HashPrefix: QWord; out KeyHash: QWord;
  MaxCol: Integer; var FType: array of Byte;
  var FOff, FLen: array of Integer): Boolean;
{ P-12 (2026-10-16): Ham satir onizlemesi (aggregate stream taramasi).
  DecodeRow'un tam string materializasyonu yerine yalnizca tablo id + PK
  cozulur; alanlar ham OFSET/UZUNLUK/TIP olarak raporlanir (cozulmez).
  Amaç: WHERE/GROUP BY'siz agregalarda 1M satiri string matrisine
  cevirmeden tek passede saymak.
  Semantiği DecodeRow ile birebir ayni; ek olarak alan sayisi ColCount'tan
  farkliysa (eski sema) False doner. Cozulemeyen/kesik kayit da False:
  cagri genel yola duser ve HATA MESAJINI GENEL YOL uretir (davranis
  aynen korunur). FType/FOff/FLen en az ColCount uzunlugunda olmali;
  NULL alan icin FOff[i] = -1. }
function VDbPeekRawRow(const B: TBytes; ColCount: Integer;
  out TableId: Word; out Pk: string;
  var FType: array of Byte; var FOff, FLen: array of Integer): Boolean;
// FK aksiyonu adi -> kanonik bicim. Gecersizse exception.
function VDbFkAction(const S: string): string;
function VDbParseInt(const S: string; out V: Int64): Boolean;
function VDbParseFloat(const S: string; out V: Double): Boolean;
function VDbFloatToStr(V: Double): string;
// Tip dogrula; tarih/saatleri ISO'ya normallestirir (bos = NULL gecer).
// SKILL14: DECIMAL icin APrec/AScale verilirse deger kolonun olcegine
// yuvarlanarak KANONIK metne cevrilir (esit degerler bayt esit olur; bu
// GROUP BY/DISTINCT metin anahtarlari icin sarttir). APrec = 0 ise deger
// yalnizca kendi olceginde kanoniklestirilir.
function VDbNormValue(Ctype: Byte; const S: string;
  APrec: Byte = 0; AScale: Byte = 0): string;
function VDbHex(const S: RawByteString): string;
function VDbUnhex(const S: string): RawByteString;
function VDbLikeMatch(const Txt, Pat: string): Boolean;
function VDbIsNumericCol(Ctype: Byte): Boolean;
function VDbCmpVal(const A, B, Op: string; Ctype: Byte): Boolean;
{ F-49 (2c): EmptyIsValue = True iken bos metin GERCEK bir degerdir (NULL
  degil); cagiran NULL durumunu kendi maskesinden bilir. Varsayilan False
  eski davranistir: eski metin modelinde '' NULL demekti. }
function VDbCmpValEx(const A, B, Op: string; Ctype: Byte;
  EmptyIsValue: Boolean): Boolean;
// P-183: degeri kolon tipine gore kanonik metne indirger (5.00 -> 5,
// 2.50 -> 2.5, true -> True). NULL (bos) ve cozuleyen oldugu gibi kalir.
function VDbCanonVal(const S: string; Ctype: Byte): string;
// Tek bir TWhereCond'u degerlendirir: = <> != < > <= >= LIKE NOTLIKE
// ISNULL ISNOTNULL IN NOTIN BETWEEN NOTBETWEEN
function VDbMatchCond(const V: string; const C: TWhereCond): Boolean;
function VDbMatchGroups(const Vals: TStrArray; const Groups: TWhereGroups): Boolean;
// ---- COK KOLONLU INDEKS YARDIMCILARI ----
// Anahtarlar VDB_IDX_SEP (#1) ile birlestirilir. Anahtar yalnizca bellekte
// tutulur (diskte degil); parcalara ayirmak karsilastirma sirasinda olur.
function IdxSourceRange(const S: TIdxSource; const Op, Val: string;
  out Entries: TIdxEntries): Integer;
function IdxSourceCount(const S: TIdxSource; const Op, Val: string): Int64;
function IdxSourceRangeBounds(const S: TIdxSource; const LoVal, HiVal: string;
  HasLo, HasHi, LoInc, HiInc: Boolean; out Entries: TIdxEntries): Integer;
function IdxSourceCountBounds(const S: TIdxSource; const LoVal, HiVal: string;
  HasLo, HasHi, LoInc, HiInc: Boolean): Int64;
function IdxSourceRangeExact(const S: TIdxSource; const Key: string;
  ExactString: Boolean; out Entries: TIdxEntries): Integer;
function IdxSourceCountExact(const S: TIdxSource; const Key: string;
  ExactString: Boolean): Int64;
function IdxSourceCompareVal(const S: TIdxSource;
  const A, B: string): Integer;
function IdxSourceCountAll(const S: TIdxSource): Int64;
function VDbIdxPartOf(const A: string; Part: Integer): string;
function VDbIdxPartCmp(const A, B: string; Part: Integer; Ctype: Byte): Integer;
function VDbIdxMultiCmp(const A, B: string; const Ctypes: TByteArray): Integer;
function VDbIdxJoin(const Vals: TStrArray; const Cols: TIntArray): string;
function VDbPredOK(const Predicate: string; const Vals: TStrArray;
  const Cols: array of TColDef): Boolean;   // F-17: partial index kosulu
function VDbExprVal(const Expr: string; const Vals: TStrArray;
  const Cols: array of TColDef; out Val: string; out ACtype: Byte): Boolean; // F-18
function VDbIdxCmpMulti(const A, B: string; Ctype: Byte;
  NParts: Integer): Integer;
// CHECK icin UC DEGERLI mantik: kosul FALSE ise ihlal, TRUE veya
// BILINMEZ(NULL) ise gecer. WHERE ile ayni degildir -- WHERE'da
// bilinmez "eslesmez" sayilir, CHECK'te "ihlal" sayilmaz.
function VDbCheckOK(const Vals: TStrArray; const Groups: TWhereGroups): Boolean;
procedure VDbSortStrs(var A: TStrArray);   // karsilastirmali (byte) siralama
// SQL tip adi -> VCT_* (ALTER COLUMN icin; VDbSql.ColTypeOf ile ayni kural)
function VDbTypeFromName(const S: string): Byte;
// SKILL14: 'DECIMAL(p,s)' / 'NUMERIC(p,s)' -> hassasiyet ve olcek.
// Tip DECIMAL/NUMERIC degilse (ya da metin gecersizse) False.
function VDbDecSpecFromName(const S: string; out APrec, AScale: Byte): Boolean;
// M4: 'VECTOR(n)' -> n; 'VECTOR' veya vektor olmayan ad -> 0.
// Gecersiz n (0, 256+, sayi degil) -> 0; cagiran DDL tarafinda hata verir.
function VDbVectorDimFromName(const S: string): Integer;
// M4: deger JSON sayi dizisi mi ve tam Dim elemanli mi?
function VDbVectorDimOK(const S: string; Dim: Integer): Boolean;
// M4: kolonun SQL tip adi (VECTOR(n) bilgisini korur).
function VDbColTypeName(const C: TColDef): string;
// Index siralama: NULL('') en kucuk; sayisal kolonda sayisal karsilastirma.
function VDbIdxCmp(const A, B: string; Ctype: Byte): Integer;
// Op (=,>,>=,<,<=) icin [Lo,Hi) dilimi; dilimlenemezse False (ÃƒÂ¶rn. <>, LIKE).
function VDbIdxRange(const E: TIdxEntries; Ctype: Byte; const Op, Val: string;
  out Lo, Hi: Integer): Boolean;
// COK KOLONLU indekslerde ayni sey, ama yalniz ILK KOLONA gore.
// NParts = 1 ise VDbIdxRange ile birebir ayni sonucu verir.
function VDbIdxRangeL(const E: TIdxEntries; Ctype: Byte; const Op, Val: string;
  NParts: Integer; out Lo, Hi: Integer): Boolean;
function VDbIdxRangeLK(const E: TIdxEntries; Ctype: Byte; const Op, EncodedKey: string;
  NParts: Integer; out Lo, Hi: Integer): Boolean;
function VDbIdxProbe1(const Val: string): string;
// 2026-10-04: Ctype -> SQL tip adi (sema sorgulari icin).
// VDbTypeFromName'in tersidir; semayi SQL'e cevirirken kullanilir.
function VDbTypeName(Ctype: Byte): string;
// 2026-10-04: VDB_FK_* kanonik degeri -> SQL metni (sema sorgulari).
function VDbFkActionToStr(const A: string): string;

{ R-22 Full: TEST KANCASI — CONCURRENTLY insa kapisi. Kapatilinca yeni
  baslayan insalar siralamadan once kapida bekler; test bu pencerede
  yazma yaparak "online" davranisi DETERMINISTIK dogrular. Kapinin
  unutulmasi kilitlenme yaratmaz: StopConcBuilders ve AForce'lu poll
  kapıyı acar. Uretim kodu hic kapatmaz. }
procedure VdbSetConcIdxGate(AClosed: Boolean);
function VdbConcIdxGateClosed: Boolean;

{ H6-sort: TEST/OLCUM KANCASI — paralel indeks siralamasi. Kapatilinca
  eski seri (tek parca) yol calisir; sonuc BIREBIR aynidir. Varsayilan acik. }
procedure VdbSetSortParallel(AEnabled: Boolean);
function VdbSortParallelEnabled: Boolean;

{ F-41: etkin SQL oturumu (thread yerel). TVSqlExecutor her cumle basinda
  ayarlar; TVTableDb yazma yolu baska oturumun satir kilidini denetlemek
  icin okur. 0 = oturum yok (denetim yapilmaz). }
procedure VdbSetWriteSession(AId: Cardinal);
function VdbGetWriteSession: Cardinal;

{ SKILL9 (Fix 9by): ertelenen kisit kancasi TEK bir nesneye baglanamaz.
  Ayni backend uzerinde birden fazla TVTableDb (farkli oturumlar) canli
  olabiliyor. Eski kod her Open'da kancayi son nesneye yaziyor ve nesne
  yikilinca backend SERBEST BELLEGE isaret eden bir method pointer ile
  kaliyordu. Olculen sonuc: COMMIT sirasinda EAccessViolation
  (CheckDeferredNow, satir 8775) ve o commit'in sessiz kaybi. Artik kanca
  backend basina YASAYAN bir tasiyiciya aittir; tasiyici canli TVTableDb
  nesnelerini gezer ve YALNIZ commit eden oturumun ertelenen satirlarini
  denetler. }
function VDbDeferredHookFor(const ABackend: IVDbBackend): TDbCommitHook;
procedure VDbRegisterDeferredTv(ATv: TVTableDb);
procedure VDbUnregisterDeferredTv(ATv: TVTableDb);

{$IFDEF APPLPROF}
  { P-74 arastirma: TVTableDb.Insert satir yolu icin RDTSC alt zamanlari
    (QPC burada fazla pahali — dongu toplami ~800 ns). p67diag -dAPPLPROF
    ile okur; normal surum hicbir sey bilmez. }
  procedure TableProfReset;
  procedure TableProfUs(out TblUs, MapUs, ChkUs, WrUs, EncUs: Double;
    out N: Int64);
  procedure ChkProfUs(out PkUs, CcUs, OkUs, FkUs, HashUs, ExUs, GetUs: Double);
  procedure UpdateProfReset;
  procedure UpdateProfUs(out TblUs, GetUs, GenUs, SetUs, ChkUs, FkUs,
    EncUs, PutUs, IdxUs: Double; out N: Int64);
{$ENDIF}

implementation

uses
  VDbMM, // P-110: ozel bellek yoneticisi (initialization'da kurulur)
  VDbSync, VDbParallel, VDbDecimal;


type
  { SKILL9 (Fix 9by): backend basina yasayan ertelenen-kisit kancasi.
    Nesne backend'den daha uzun yasar; backend onu yalnizca method pointer
    olarak tutar, bu yuzden serbest bellege isaret etmesi mumkun degil. }
  TDeferredHook = class
  private
    { Backend KIMLIGI: arayuz referansi TUTULMAZ (backend'in yikilmasini
      geciktirmemek icin) yalnizca isaretci degeri. }
    FBackendId: PtrUInt;
  public
    procedure Run;
  end;

var
  GHookCs: TCriticalSection;
  GHookObjects: TList;   // TDeferredHook (sahipli)
  GTvLive: TList;        // canli TVTableDb (sahipsiz)

procedure TDeferredHook.Run;
var
  i: Integer;
  Tv: TVTableDb;
  sid: Cardinal;
begin
  sid := VDbGetTxnSession;
  GHookCs.Enter;
  try
    for i := 0 to GTvLive.Count - 1 do
    begin
      Tv := TVTableDb(GTvLive[i]);
      if PtrUInt(Pointer(Tv.FKvB)) <> FBackendId then Continue;
      if Tv.FDeferredRows.Count = 0 then Continue;
      if not Tv.HasDeferredFor(sid) then Continue;
      Tv.CheckDeferredNow;
    end;
  finally
    GHookCs.Leave;
  end;
end;

function VDbDeferredHookFor(const ABackend: IVDbBackend): TDbCommitHook;
var
  i: Integer;
  h: TDeferredHook;
  id: PtrUInt;
begin
  Result := nil;
  if ABackend = nil then Exit;
  id := PtrUInt(Pointer(ABackend));
  GHookCs.Enter;
  try
    for i := 0 to GHookObjects.Count - 1 do
      if TDeferredHook(GHookObjects[i]).FBackendId = id then
      begin
        Result := TDeferredHook(GHookObjects[i]).Run;
        Exit;
      end;
    h := TDeferredHook.Create;
    h.FBackendId := id;
    GHookObjects.Add(h);
    Result := h.Run;
  finally
    GHookCs.Leave;
  end;
end;

procedure VDbRegisterDeferredTv(ATv: TVTableDb);
begin
  if ATv = nil then Exit;
  GHookCs.Enter;
  try
    if GTvLive.IndexOf(ATv) < 0 then
      GTvLive.Add(ATv);
  finally
    GHookCs.Leave;
  end;
end;

procedure VDbUnregisterDeferredTv(ATv: TVTableDb);
var
  ix: Integer;
begin
  if ATv = nil then Exit;
  GHookCs.Enter;
  try
    ix := GTvLive.IndexOf(ATv);
    if ix >= 0 then
      GTvLive.Delete(ix);
  finally
    GHookCs.Leave;
  end;
end;

{$IFDEF APPLPROF}
{ Windows birimi KASITLI cekilmez (SysUtils golgeleme riski). }
procedure QpcCounter(var v: Int64);
  stdcall; external 'kernel32' name 'QueryPerformanceCounter';
function QpcFrequency(var v: Int64): LongBool;
  stdcall; external 'kernel32' name 'QueryPerformanceFrequency';

function TTsc: Int64;
{ RDTSC — dongu sayaci. i386: sonuc EDX:EAX'da, Int64 donus konvansiyonu. }
asm
  rdtsc
end;

var
  TPTbl: Int64 = 0;   // Insert toplami (giris -> cikis)
  TPMap: Int64 = 0;   // kolon esleme + vals doldurma
  TPChk: Int64 = 0;   // PK hazirligi + kisit denetimleri + anahtar hash
  TPWr: Int64 = 0;    // EncodeRowInto + PutPtr
  TPEnc: Int64 = 0;   // EncodeRowInto (ayri; PutPtr = TPWr - TPEnc)
  TPN: Int64 = 0;
  { InsertEx chk blogu alt zamanlari (APPLPROF). }
  TKPk, TKCc, TKOk, TKFk, TKHash, TKEx, TKGet: Int64;
  { UPDATE satir yolu alt zamanlari (APPLPROF). }
  UPTbl, UPGet, UPGen, UPSet, UPChk, UPFk, UPEnc, UPPut, UPIdx, UPN: Int64;
  TPFreqTsc: Double = 0;   // dongu/us (kalibrasyon)

procedure CalibTsc;
var
  c0, c1, t0, t1, f: Int64;
begin
  // 10 ms orneklem: QPC karsisindan dongu frekansi.
  f := 0;
  QpcFrequency(f);
  QpcCounter(t0);
  c0 := TTsc;
  repeat
    QpcCounter(t1);
  until (t1 - t0) >= f div 100;
  c1 := TTsc;
  TPFreqTsc := (c1 - c0) / 10000;   // dongu / us (orneklem 10 ms = 10000 us)
end;

procedure TableProfReset;
begin
  TPTbl := 0;
  TPMap := 0;
  TPChk := 0;
  TPWr := 0;
  TPEnc := 0;
  TPN := 0;
  TKPk := 0; TKCc := 0; TKOk := 0; TKFk := 0; TKHash := 0; TKEx := 0; TKGet := 0;
end;

procedure ChkProfUs(out PkUs, CcUs, OkUs, FkUs, HashUs, ExUs, GetUs: Double);
begin
  if TPFreqTsc = 0 then CalibTsc;
  PkUs := TKPk / TPFreqTsc;
  CcUs := TKCc / TPFreqTsc;
  OkUs := TKOk / TPFreqTsc;
  FkUs := TKFk / TPFreqTsc;
  HashUs := TKHash / TPFreqTsc;
  ExUs := TKEx / TPFreqTsc;
  GetUs := TKGet / TPFreqTsc;
end;

procedure TableProfUs(out TblUs, MapUs, ChkUs, WrUs, EncUs: Double;
  out N: Int64);
begin
  if TPFreqTsc = 0 then
    CalibTsc;
  TblUs := TPTbl / TPFreqTsc;
  MapUs := TPMap / TPFreqTsc;
  ChkUs := (TKPk + TKCc + TKOk + TKFk + TKHash + TKEx + TKGet + TPChk) / TPFreqTsc;
  WrUs := TPWr / TPFreqTsc;
  EncUs := TPEnc / TPFreqTsc;
  N := TPN;
end;

procedure UpdateProfReset;
begin
  UPTbl := 0; UPGet := 0; UPGen := 0; UPSet := 0; UPChk := 0;
  UPFk := 0; UPEnc := 0; UPPut := 0; UPIdx := 0; UPN := 0;
end;

procedure UpdateProfUs(out TblUs, GetUs, GenUs, SetUs, ChkUs, FkUs,
  EncUs, PutUs, IdxUs: Double; out N: Int64);
begin
  if TPFreqTsc = 0 then CalibTsc;
  TblUs := UPTbl / TPFreqTsc;
  GetUs := UPGet / TPFreqTsc;
  GenUs := UPGen / TPFreqTsc;
  SetUs := UPSet / TPFreqTsc;
  ChkUs := UPChk / TPFreqTsc;
  FkUs := UPFk / TPFreqTsc;
  EncUs := UPEnc / TPFreqTsc;
  PutUs := UPPut / TPFreqTsc;
  IdxUs := UPIdx / TPFreqTsc;
  N := UPN;
end;
{$ENDIF}

procedure VdbSetWriteSession(AId: Cardinal);
begin
  // F-42: oturum kimligi artik VDbCore'da tutulur; TVDb hem satir
  // kilitlerini hem batch sahipligini ayni degerden okur.
  VDbSetTxnSession(AId);
end;

function VdbGetWriteSession: Cardinal;
begin
  Result := VDbGetTxnSession;
end;

{ ------------------------- F-41: satir kilidi ------------------------- }

function RowLockKeyOf(const Table, Pk: string): string;
begin
  Result := LowerCase(Table) + #1 + Pk;
end;

procedure TVTableDb.LockRow(ASession: Cardinal; const Table, Pk: string);
var
  k: string;
  owner: Cardinal;
begin
  if ASession = 0 then Exit;
  k := RowLockKeyOf(Table, Pk);
  FRowLockCs.Enter;
  try
    if FRowLocks.TryGetValue(k, owner) and (owner <> ASession) then
      raise EVDbException.CreateFmt(ecLockConflict,
        'satir kilitli: %s/%s (kilidi tutan oturum: %u)', [Table, Pk, owner]);
    FRowLocks.AddOrSetValue(k, ASession);
  finally
    FRowLockCs.Leave;
  end;
end;

procedure TVTableDb.UnlockRows(ASession: Cardinal);
var
  k: string;
  keys: TList<string>;
begin
  if ASession = 0 then Exit;
  keys := TList<string>.Create;
  try
    FRowLockCs.Enter;
    try
      for k in FRowLocks.Keys do
        if FRowLocks[k] = ASession then keys.Add(k);
      for k in keys do FRowLocks.Remove(k);
    finally
      FRowLockCs.Leave;
    end;
  finally
    keys.Free;
  end;
end;

function TVTableDb.RowLockOwner(const Table, Pk: string): Cardinal;
var
  k: string;
begin
  Result := 0;
  FRowLockCs.Enter;
  try
    // H26: kilit tablosu bosken anahtar string'i hic uretilmez.
    if FRowLocks.Count = 0 then Exit;
    k := RowLockKeyOf(Table, Pk);
    if not FRowLocks.TryGetValue(k, Result) then Result := 0;
  finally
    FRowLockCs.Leave;
  end;
end;

procedure TVTableDb.CheckRowWritable(const Table, Pk: string);
var
  sid, owner: Cardinal;
begin
  sid := VdbGetWriteSession;
  if sid = 0 then Exit;
  owner := RowLockOwner(Table, Pk);
  if (owner <> 0) and (owner <> sid) then
    raise EVDbException.CreateFmt(ecLockConflict,
      'satir kilitli, yazma reddedildi: %s/%s (kilidi tutan oturum: %u)',
      [Table, Pk, owner]);
end;

{ SKILL25: INT PK hizli yol. Kilit tablosu bosken IntToStr/kilit anahtari
  string'i hic uretilmez. RowLockOwner ile ayni kural ve ayni anahtar. }
function TVTableDb.RowLockOwnerInt(const Table: string; V: Int64): Cardinal;
var
  k: string;
begin
  Result := 0;
  FRowLockCs.Enter;
  try
    if FRowLocks.Count = 0 then Exit;
    k := RowLockKeyOf(Table, IntToStr(V));
    if not FRowLocks.TryGetValue(k, Result) then Result := 0;
  finally
    FRowLockCs.Leave;
  end;
end;

procedure TVTableDb.CheckRowWritableInt(const Table: string; V: Int64);
var
  sid, owner: Cardinal;
begin
  sid := VdbGetWriteSession;
  if sid = 0 then Exit;
  owner := RowLockOwnerInt(Table, V);
  if (owner <> 0) and (owner <> sid) then
    raise EVDbException.CreateFmt(ecLockConflict,
      'satir kilitli, yazma reddedildi: %s/%s (kilidi tutan oturum: %u)',
      [Table, IntToStr(V), owner]);
end;

procedure TVTableDb.CheckRangeWritableInt(const Table: string;
  const Keys: array of Int64; AStart, ACount: Integer);
var
  sid, owner, i: Cardinal;
  k: string;
begin
  sid := VdbGetWriteSession;
  if sid = 0 then Exit;
  if ACount <= 0 then Exit;
  FRowLockCs.Enter;
  try
    if FRowLocks.Count = 0 then Exit;
    for i := 0 to Cardinal(ACount) - 1 do
    begin
      k := RowLockKeyOf(Table, IntToStr(Keys[AStart + Integer(i)]));
      if FRowLocks.TryGetValue(k, owner) and (owner <> sid) then
        raise EVDbException.CreateFmt(ecLockConflict,
          'satir kilitli, yazma reddedildi: %s/%s (kilidi tutan oturum: %u)',
          [Table, IntToStr(Keys[AStart + Integer(i)]), owner]);
    end;
  finally
    FRowLockCs.Leave;
  end;
end;

{ ==================== R-22 Full: CONCURRENTLY insa altyapisi ==================== }

var
  // R-22: insa kapisi (test kancasi; varsayilan ACIK).
  GVdbConcGateClosed: Boolean = False;
  // H6-sort: paralel siralama (test kancasi; varsayilan ACIK).
  GSortParallelEnabled: Boolean = True;
  // P-98b: float bicimlendirme — her cagirda TFormatSettings kopyasini onler.
  VDbFloatFmt: TFormatSettings;

procedure VdbSetSortParallel(AEnabled: Boolean);
begin
  GSortParallelEnabled := AEnabled;
end;

function VdbSortParallelEnabled: Boolean;
begin
  Result := GSortParallelEnabled;
end;

procedure VdbSetConcIdxGate(AClosed: Boolean);
begin
  GVdbConcGateClosed := AClosed;
end;

function VdbConcIdxGateClosed: Boolean;
begin
  Result := GVdbConcGateClosed;
end;

constructor TVdbConcIdxBuilder.Create(AOwner: TVTableDb;
  const E: TIdxEntries; const ACtypes: TByteArray; ASingleCt: Byte;
  AMulti: Boolean);
begin
  { DIKKAT: FPC'de Create(False) thread'i ANINDA baslatir; tum alanlar
  inherited'ten ONCE atanmalidir (R-17 deseninin aynisi). }
  FOwner := AOwner;
  FEntries := E;                    // dizi referansi devralinir (cagiran kullanmaz)
  FCtypes := ACtypes;
  FSingleCt := ASingleCt;
  FMulti := AMulti;
  FreeOnTerminate := False;         // kayit defteri yonetir
  inherited Create(False);
end;

procedure TVdbConcIdxBuilder.Execute;
begin
  // TEST KANCASI: kapali kapida bekle — insa penceresi. Terminate buradan
  // cikar (StopConcBuilders / DropIndex kilitlenmez).
  while GVdbConcGateClosed and (not Terminated) do
    Sleep(5);
  if Terminated then Exit;
  // SIRALA: yalnizca KENDI dizisine dokunulur. SortIdxEntries*
  // yordamlari TVTableDb'nin paylasilan hicbir ALANINA dokunmaz (saf
  // parametre siralamasi) — bu yuzden baska bir thread'den cagri
  // guvenlidir. Motor bu sirada yazmaya acik kalir.
  if FMulti then
    FOwner.SortIdxEntriesCols(FEntries, FCtypes)
  else
    FOwner.SortIdxEntries(FEntries, FSingleCt);
end;

function VDbS2B(const S: RawByteString): TBytes;
begin
  { Bkz. VDbB2S: gecici sonuc sifirlanmis olmayabilir. }
  Result := nil;
  SetLength(Result, Length(S));
  if Length(S) > 0 then Move(S[1], Result[0], Length(S));
end;

{ P-OOM: SIZINTI DUZELTMESI.
  Onceden bu is `function VDbB2S(...): RawByteString` idi ve sonuc `string`
  degiskenlere ataniyordu. FPC 3.2.4'te RawByteString (CP_NONE) -> string
  atamasi kod sayfasi donusumu yapiyor; olusan blok hicbir zaman serbest
  birakilmiyor (olculdu: cagri basina 1 blok, satir basina 1 blok).
  Cozum: yonetilen tur DONDURME; hedef string'i yerinde doldur.
  Baytlar aynen yazilir (kod sayfasi donusumu YOK) - eski davranis korunur. }
procedure VDbB2SInto(const B: TBytes; Pos, Len: Integer; var S: string);
begin
  SetLength(S, Len);
  if Len > 0 then Move(B[Pos], S[1], Len);
end;

function VDbB2S(const B: TBytes; Pos, Len: Integer): string;
begin
  VDbB2SInto(B, Pos, Len, Result);
end;

function VDbNorm(const S: string): string;
var
  i: Integer;
  c: Char;
begin
  // Hizli yol: kabartma gerekmiyorsa ve zaten kucuk harfliyse AYNI
  // referansi dondur. LowerCase her cagrida yeni string tahsis eder;
  // sema/kolon/tablo aramalari satir basina ~15 kez buradan gecer ve
  // tahsis baskisi INSERT hizini dogrudan etkiler (P-14 olcumu).
  // Esdegerlik: ASCII disina cikan (>=#128) her sey + buyuk harf +
  // kabartma gerektiren kenar bosluklar/tab eski yola duser; davranis
  // bit bit ayni kalir, yalniz gereksiz tahsis kalkar.
  if S <> '' then
  begin
    if (S[1] = ' ') or (S[1] = #9) or
       (S[Length(S)] = ' ') or (S[Length(S)] = #9) then
      Exit(LowerCase(Trim(S)));
    for i := 1 to Length(S) do
    begin
      c := S[i];
      if ((c >= 'A') and (c <= 'Z')) or (c >= #128) then
        Exit(LowerCase(Trim(S)));
    end;
  end;
  Result := S;
end;

function VDbHashKey(const Table, Pk: string): QWord;
var
  h: QWord;
  s: RawByteString;   { UTF8Encode sonucu: baytlar korunmali }
  i: Integer;
begin
  s := UTF8Encode(VDbNorm(Table) + #0 + Pk);
  h := QWord($CBF29CE484222325);
  for i := 1 to Length(s) do
  begin
    h := h xor Byte(s[i]);
    h := h * QWord($100000001B3);
  end;
  if h = 0 then h := 1;
  Result := h;
end;

function VDbIsPureAscii(const S: string): Boolean;
// H10 (2026-10-18): saf-ASCII (tum baytlar < #128) metin icin string'in
// kendi baytlari UTF8Encode(S) ile BIREBIR aynidir (kod sayfasi ne olursa
// olsun ASCII kimliktir). Bu yuzden pk'nin ham baytlari VDbHashKeyBytes'a
// dogrudan verilebilir; sonuc VDbHashKey(Table, Pk) ile esit kalir.
var
  i: Integer;
begin
  for i := 1 to Length(S) do
    if S[i] >= #128 then Exit(False);
  Result := True;
end;

function VDbHashKeyPrefix(const Table: string): QWord;
// VDbHashKey'in tablo+ayirici kisimini katlamis tohum (Pk'siz). Cagri
// sorgu kurulumunda BIR KEZ; ardindan her satirin pk baytlari ustune
// VDbHashKeyBytes ile katlanir. Sabitler VDbHashKey ile birebir aynidir.
var
  pre: RawByteString;
  h: QWord;
  i: Integer;
begin
  pre := UTF8Encode(VDbNorm(Table) + #0);
  h := QWord($CBF29CE484222325);
  for i := 1 to Length(pre) do
  begin
    h := h xor Byte(pre[i]);
    h := h * QWord($100000001B3);
  end;
  Result := h;   // h=0 -> 1 duzeltmesi PK katilmadan once YAPILMAZ
end;

function VDbHashKeyBytes(h: QWord; PkUtf8: PByte; PkLen: Integer): QWord;
// VDbHashKeyPrefix tohumunun uzerine pk'nin UTF-8 baytlarini katlar ve
// sifir kontrolunu uygular. Sonuc VDbHashKey(Table, Utf8Decode(pk)) ile
// gecerli UTF-8 icin BIREBIR esittir (bkz. arayuz notu).
var
  i: Integer;
begin
  for i := 0 to PkLen - 1 do
  begin
    h := h xor PkUtf8[i];
    h := h * QWord($100000001B3);
  end;
  if h = 0 then h := 1;
  Result := h;
end;

function VDbParseInt(const S: string; out V: Int64): Boolean;
{ v3.55 (Sprint F): TASMA DENETIMI. Onceki surum `res * 10 + d` islemini
  denetlemeden yapiyordu; Int64 araligini asan metin SESSIZCE sarmalayip
  YANLIS sayi donduruyordu:
    CAST('9999999999999999999999' AS INTEGER) -> 1864712049423024127
    CAST('999999999999999999999999' AS INTEGER) -> 2003764205206896639
  Artik aralik disi metin GECERSIZ sayilir (False) ve cagiran taraf kendi
  hatasini uretir. -9223372036854775808 (Low(Int64)) gecerli kalir; bu
  yuzden birikim QWord ile ve isaret basina ayri tavanla yapilir. }
var
  i, n, sign, d, ndig: Integer;
  uq, lim: QWord;
begin
  V := 0;
  n := Length(S);
  if n = 0 then Exit(False);
  // Hizli yol: boluksuz tam sayi (en yaygin id durumu)
  i := 1;
  while (i <= n) and (S[i] = ' ') do Inc(i);
  if i > n then Exit(False);
  sign := 1;
  if S[i] = '-' then
  begin
    sign := -1;
    Inc(i);
  end
  else if S[i] = '+' then
    Inc(i);
  if (i > n) or not (S[i] in ['0'..'9']) then Exit(False);
  lim := QWord(High(Int64));
  if sign < 0 then Inc(lim);   // negatif tavan 2^63
  uq := 0;
  ndig := 0;
  while (i <= n) and (S[i] in ['0'..'9']) do
  begin
    d := Ord(S[i]) - Ord('0');
    Inc(ndig);
    { P6 hizli yol: 18 haneye kadar (en fazla 999.999.999.999.999.999) Int64
      tavani asilmaz; her hanede QWord `div 10` bolmesi yapmak gereksizdi.
      Bu bolme, INT anahtarli indeks karsilastirmalarinin (skiplist ekle/sil,
      disk birlestirme, toplu siralama) baskin maliyetiydi. 19. haneden
      itibaren eski denetimli (tasma) yol calisir; davranis aynidir. }
    if ndig <= 18 then
      uq := uq * 10 + QWord(d)
    else
    begin
      if uq > (lim - QWord(d)) div 10 then Exit(False);  // tasma
      uq := uq * 10 + QWord(d);
    end;
    Inc(i);
  end;
  while (i <= n) and (S[i] = ' ') do Inc(i);
  if i <= n then Exit(False);
  if sign < 0 then
  begin
    if uq = QWord(High(Int64)) + 1 then V := Low(Int64)
    else V := -Int64(uq);
  end
  else
    V := Int64(uq);
  Result := True;
end;

function VDbParseFloat(const S: string; out V: Double): Boolean;
begin
  // P-98b: global VDbFloatFmt — her cagirda TFormatSettings kopyasini onler
  Result := TryStrToFloat(Trim(S), V, VDbFloatFmt);
  if not Result then Result := TryStrToFloat(Trim(S), V);
end;

function VDbLikeMatch(const Txt, Pat: string): Boolean;
var
  ti, pi: Integer;
  star, mark: Integer;
begin
  ti := 1; pi := 1; star := 0; mark := 0;
  while ti <= Length(Txt) do
  begin
    if (pi <= Length(Pat)) and ((Pat[pi] = '_') or (Pat[pi] = Txt[ti])) then begin Inc(ti); Inc(pi); end
    else if (pi <= Length(Pat)) and (Pat[pi] = '%') then begin star := pi; mark := ti; Inc(pi); end
    else if star <> 0 then begin pi := star + 1; Inc(mark); ti := mark; end
    else Exit(False);
  end;
  while (pi <= Length(Pat)) and (Pat[pi] = '%') do Inc(pi);
  Result := pi > Length(Pat);
end;

function VDbIsNumericCol(Ctype: Byte): Boolean;
begin
  Result := (Ctype = VCT_INT) or (Ctype = VCT_FLOAT);
end;

// P-183/B-7: BOOL metnini (true/false/1/0, boyutsuz) kanonik Boolean a
// cozeler. VDbCmpVal BOOL dali ve VDbCanonVal kullanir.
function VDbBoolText(const S: string; out V: Boolean): Boolean;
begin
  if SameText(S, 'True') or (S = '1') then
  begin V := True; Exit(True); end;
  if SameText(S, 'False') or (S = '0') then
  begin V := False; Exit(True); end;
  V := False;
  Result := False;
end;


function VDbCmpVal(const A, B, Op: string; Ctype: Byte): Boolean;
begin
  Result := VDbCmpValEx(A, B, Op, Ctype, False);
end;

function VDbCmpValEx(const A, B, Op: string; Ctype: Byte;
  EmptyIsValue: Boolean): Boolean;
// Tip-bilgili karsilastirma. ONEMLI: sayisalla lastirme sadece sayisal
// kolonlarda yapilir. Aksi halde TEXT kolonda '007' = '7' olurdu.
// NULL (bos) degerler: IS NULL disinda hicbir karsilastirmada eslesmez.
var
  af, bf: Double;
  an, bn: Boolean;
  o: string;
  numeric: Boolean;
  ab, bb: Boolean;
  ad, bd: TVdbDec;
  de: string;
  dc: Integer;
begin
  o := UpperCase(Op);
  numeric := VDbIsNumericCol(Ctype);
  // IS NULL / IS NOT NULL -> parser bunu ozel operatora cevirir;
  // NULL'a izin veren tek operatorler bunlar.
  if o = 'ISNULL' then Exit(A = '');
  if o = 'ISNOTNULL' then Exit(A <> '');
  // NULL degeri SQL'de BILINMEZDIR (unknown): hicbir operatorde eslesmez.
  // Bu kontrol LIKE'dan ONCE gelmeli; aksi halde "NULL LIKE '%'" true
  // doner ve NULL satirlar filtreye girer.
  // F-49 (2c): EmptyIsValue iken bu metin kurali UYGULANMAZ; gercek ''
  // degerdir ve '' = '' dogrudur.
  if (not EmptyIsValue) and ((A = '') or (B = '')) then Exit(False);
  if o = 'LIKE' then Exit(VDbLikeMatch(A, B));
  { SKILL14: DECIMAL karsilastirmasi TAM ondaliktir; Double'a cevirmek
    (numeric dali) buyuk degerlerde/0,1 gibi degerlerde yanlis sonuc verir.
    Ayristirma basarisizsa asagidaki metin dalina dusulur. }
  if Ctype = VCT_DECIMAL then
    if VdbDecParse(A, ad, de) and VdbDecParse(B, bd, de) then
    begin
      dc := VdbDecCmp(ad, bd);
      if o = '=' then Exit(dc = 0);
      if (o = '<>') or (o = '!=') then Exit(dc <> 0);
      if o = '>' then Exit(dc > 0);
      if o = '<' then Exit(dc < 0);
      if o = '>=' then Exit(dc >= 0);
      if o = '<=' then Exit(dc <= 0);
    end;
  if numeric then
  begin
    an := VDbParseFloat(A, af);
    bn := VDbParseFloat(B, bf);
    if an and bn then
    begin
      if o = '=' then Exit(af = bf);
      if (o = '<>') or (o = '!=') then Exit(af <> bf);
      if o = '>' then Exit(af > bf);
      if o = '<' then Exit(af < bf);
      if o = '>=' then Exit(af >= bf);
      if o = '<=' then Exit(af <= bf);
    end;
  end;
  // P-183/B-7: BOOL kolonda esitlik TRUE/FALSE/1/0 metinleri arasinda
  // kanonik okunur; depolama bicimi DEGISMEZ (geriye donuk uyumluluk).
  // Siralama (>/<) eski bayt davranisini korur.
  if (Ctype = VCT_BOOL) and ((o = '=') or (o = '<>') or (o = '!=')) then
    if VDbBoolText(A, ab) and VDbBoolText(B, bb) then
    begin
      if o = '=' then Exit(ab = bb);
      Exit(ab <> bb);
    end;
  // metin (veya sayisalla lastirilamayan) karsilastirma: bayt duzeni
  if o = '=' then Exit(A = B);
  if (o = '<>') or (o = '!=') then Exit(A <> B);
  if o = '>' then Exit(A > B);
  if o = '<' then Exit(A < B);
  if o = '>=' then Exit(A >= B);
  if o = '<=' then Exit(A <= B);
  Result := False;
end;

function VDbCanonVal(const S: string; Ctype: Byte): string;
// P-183: degeri kolon tipine gore kanonik metne indirger. Bos (NULL) ve
// cozuleyen degerler oldugu gibi kalir; hata uretmez.
var
  iv: Int64;
  fv: Double;
  bv: Boolean;
  dd: TVdbDec;
  de: string;
begin
  if S = '' then Exit('');
  case Ctype of
    VCT_INT:
      if VDbParseInt(S, iv) then Exit(IntToStr(iv));
    VCT_FLOAT:
      if VDbParseFloat(S, fv) then Exit(VDbFloatToStr(fv));
    VCT_BOOL:
      if VDbBoolText(S, bv) then
        if bv then Exit('True') else Exit('False');
    VCT_DECIMAL:
      begin
        { SKILL14: kanonik ondalik metin. Ayni kolonda degerler zaten
          kolonun olcegine normalize edilir; burada yalnizca yazim
          farklari (isaret, us yazimi) kanoniklestirilir. }
        if VdbDecParse(S, dd, de) then Exit(VdbDecToStr(dd));
      end;
  end;
  Result := S;
end;

function VDbFkAction(const S: string): string;
// "CASCADE" / "SET NULL" / "SET DEFAULT" / "NO ACTION" / "RESTRICT"
// yazimlarini kanonik VDB_FK_* degerine indirger.
var
  u: string;
begin
  u := UpperCase(Trim(S));
  u := StringReplace(u, ' ', '', [rfReplaceAll]);
  if u = 'CASCADE' then Exit(VDB_FK_CASCADE);
  if (u = 'SETNULL') or (u = 'NULL') then Exit(VDB_FK_SETNULL);
  if (u = 'SETDEFAULT') or (u = 'DEFAULT') then Exit(VDB_FK_SETDEFAULT);
  if (u = 'RESTRICT') or (u = 'NOACTION') or (u = '') then Exit(VDB_FK_RESTRICT);
  raise EVDbException.Create(ecSyntaxError, 'bilinmeyen FK aksiyonu: ' + S +
    ' (CASCADE | SET NULL | SET DEFAULT | RESTRICT | NO ACTION)');
end;

procedure VDbSortStrs(var A: TStrArray);
// Basit insertion sort: katalog tablo sayisi kucuk (<1000).
var
  i, j: Integer;
  tp: string;
begin
  for i := 1 to High(A) do
  begin
    tp := A[i];
    j := i - 1;
    while (j >= 0) and (CompareStr(A[j], tp) > 0) do
    begin
      A[j + 1] := A[j];
      Dec(j);
    end;
    A[j + 1] := tp;
  end;
end;

function VDbTypeFromName(const S: string): Byte;
var
  u: string;
  dp, ds: Byte;
begin
  u := UpperCase(Trim(S));
  if (u = 'INTEGER') or (u = 'INT') or (u = 'BIGINT') or (u = 'SMALLINT') then Exit(VCT_INT);
  if (u = 'FLOAT') or (u = 'DOUBLE') or (u = 'REAL') then Exit(VCT_FLOAT);
  // SKILL14: DECIMAL/NUMERIC artik FLOAT'a dusmez. p/s tasimadigi icin
  // yalniz tip kodunu dondurur; hassasiyet gereken yerlerde
  // VDbDecSpecFromName kullanilir. Parametreli yazim ("DECIMAL(12,3)")
  // de taninmali: ALTER COLUMN TYPE bu yardimciya TAM tip metnini verir.
  if VDbDecSpecFromName(u, dp, ds) then Exit(VCT_DECIMAL);
  if (u = 'BOOL') or (u = 'BOOLEAN') then Exit(VCT_BOOL);
  if u = 'DATE' then Exit(VCT_DATE);
  if (u = 'DATETIME') or (u = 'TIMESTAMP') then Exit(VCT_DATETIME);
  if u = 'TIME' then Exit(VCT_TIME);
  if (u = 'BLOB') or (u = 'BINARY') then Exit(VCT_BLOB);
  // M4: VECTOR(n) JSON sayi dizisi olarak TEXT'te saklanir.
  if (u = 'VECTOR') or (Copy(u, 1, 7) = 'VECTOR(') then Exit(VCT_STR);
  Result := VCT_STR; // TEXT / VARCHAR / STRING
end;

function VDbVectorDimFromName(const S: string): Integer;
var
  u, p: string;
  n: Integer;
begin
  Result := 0;
  u := UpperCase(Trim(S));
  if u = 'VECTOR' then Exit(0);
  if (Length(u) > 8) and (Copy(u, 1, 7) = 'VECTOR(') and
     (u[Length(u)] = ')') then
  begin
    p := Trim(Copy(u, 8, Length(u) - 8));
    if TryStrToInt(p, n) and (n >= 1) and (n <= 255) then Exit(n);
  end;
end;

{ SKILL14: "DECIMAL(p,s)" / "NUMERIC(p,s)" metninden hassasiyet ve olcek
  cikarir. Ad tipi DECIMAL/NUMERIC degilse Result False doner ve p/s 0
  kalir. Ayristirma VDbParser ile ayni kurallari uygular (p 1..38,
  0 <= s <= p); gecersiz metin de False doner (cagiran hata verir). }
function VDbDecSpecFromName(const S: string; out APrec, AScale: Byte): Boolean;
var
  u, p: string;
  n, m, c: Integer;
begin
  Result := False;
  APrec := 0;
  AScale := 0;
  u := UpperCase(Trim(S));
  if Copy(u, 1, 7) = 'DECIMAL' then p := Copy(u, 8, Length(u))
  else if Copy(u, 1, 7) = 'NUMERIC' then p := Copy(u, 8, Length(u))
  else Exit;
  p := Trim(p);
  if p = '' then
  begin
    APrec := 18;
    AScale := 0;
    Exit(True);
  end;
  if (p[1] <> '(') or (p[Length(p)] <> ')') then Exit;
  p := Trim(Copy(p, 2, Length(p) - 2));
  c := Pos(',', p);
  if c > 0 then
  begin
    if not TryStrToInt(Trim(Copy(p, 1, c - 1)), n) then Exit;
    if not TryStrToInt(Trim(Copy(p, c + 1, Length(p) - c)), m) then Exit;
  end
  else
  begin
    if not TryStrToInt(p, n) then Exit;
    m := 0;
  end;
  if (n < 1) or (n > VDB_DEC_MAX_PREC) or (m < 0) or (m > n) then Exit;
  APrec := Byte(n);
  AScale := Byte(m);
  Result := True;
end;

function VDbVectorDimOK(const S: string; Dim: Integer): Boolean;
var
  t, num: string;
  i, n: Integer;
  c: Char;
  d: Double;
begin
  Result := False;
  t := Trim(S);
  if (Length(t) < 2) or (t[1] <> '[') or (t[Length(t)] <> ']') then Exit;
  t := Trim(Copy(t, 2, Length(t) - 2));
  if t = '' then Exit(Dim = 0);
  n := 0;
  num := '';
  for i := 1 to Length(t) + 1 do
  begin
    if i <= Length(t) then c := t[i] else c := ',';
    if c = ',' then
    begin
      num := Trim(num);
      if num = '' then Exit(False);
      if not VDbParseFloat(num, d) then Exit(False);
      Inc(n);
      if n > Dim then Exit(False);
      num := '';
    end
    else
      num := num + c;
  end;
  Result := n = Dim;
end;

function VDbColTypeName(const C: TColDef): string;
begin
  if C.VecDim > 0 then
    Result := 'VECTOR(' + IntToStr(C.VecDim) + ')'
  // SKILL14: DECIMAL(p,s) olcek bilgisiyle gosterilir. Prec = 0 ise
  // (eski/tanimsiz sema) yalniz ad yazilir.
  else if (C.Ctype = VCT_DECIMAL) and (C.Prec > 0) then
    Result := 'DECIMAL(' + IntToStr(C.Prec) + ',' + IntToStr(C.Scale) + ')'
  else
    Result := VDbTypeName(C.Ctype);
end;

function VDbMatchCond(const V: string; const C: TWhereCond): Boolean;
// Tek kosul degerlendirici. IN / NOT IN / BETWEEN / NOT BETWEEN /
// NOT LIKE destekler. NULL tarafi bilesik deger: WHERE'de ESLESMEZ.
var
  o: string;
  i: Integer;
  found, anyNull: Boolean;
  hi: string;
begin
  o := UpperCase(C.Op);
  if o = 'ISNULL' then Exit(V = '');
  if o = 'ISNOTNULL' then Exit(V <> '');
  if o = 'NOTLIKE' then
  begin
    if (V = '') or (C.Val = '') then Exit(False);
    Exit(not VDbLikeMatch(V, C.Val));
  end;
  if o = 'IN' then
  begin
    if V = '' then Exit(False);
    anyNull := False;
    for i := 0 to High(C.Vals) do
    begin
      if C.Vals[i] = '' then begin anyNull := True; Continue; end;
      if VDbCmpVal(V, C.Vals[i], '=', C.Ctype) then Exit(True);
    end;
    // NULL tarafi bilesik deger -> WHERE'de eslesmez
    Result := False;
    Exit;
  end;
  if o = 'NOTIN' then
  begin
    if V = '' then Exit(False);
    found := False;
    anyNull := False;
    for i := 0 to High(C.Vals) do
    begin
      if C.Vals[i] = '' then begin anyNull := True; Continue; end;
      if VDbCmpVal(V, C.Vals[i], '=', C.Ctype) then
      begin found := True; Break; end;
    end;
    // eslesme varsa false; NULL tarafi varsa da bilinmez -> false
    Result := (not found) and (not anyNull);
    Exit;
  end;
  if (o = 'BETWEEN') or (o = 'NOTBETWEEN') then
  begin
    // C.Val = alt sinir, C.Vals[0] = ust sinir
    if Length(C.Vals) = 0 then Exit(False);
    hi := C.Vals[0];
    if (V = '') or (C.Val = '') or (hi = '') then Exit(False);
    Result := VDbCmpVal(V, C.Val, '>=', C.Ctype) and
              VDbCmpVal(V, hi, '<=', C.Ctype);
    if o = 'NOTBETWEEN' then Result := not Result;
    Exit;
  end;
  Result := VDbCmpVal(V, C.Val, C.Op, C.Ctype);
end;

function VDbMatchGroups(const Vals: TStrArray; const Groups: TWhereGroups): Boolean;
var
  g, c: Integer;
  ok: Boolean;
begin
  // WHERE yoksa (bos) eslesir
  if Length(Groups) = 0 then Exit(True);
  for g := 0 to High(Groups) do
  begin
    ok := True;
    for c := 0 to High(Groups[g]) do
    begin
      if (Groups[g][c].Col < 0) or (Groups[g][c].Col >= Length(Vals)) then
      begin ok := False; Break; end;
      if not VDbMatchCond(Vals[Groups[g][c].Col], Groups[g][c]) then
      begin ok := False; Break; end;
    end;
    if ok then Exit(True);
  end;
  Result := False;
end;

function VDbCondTri(const V: string; const C: TWhereCond): Integer;
// Tek kosulu uc-degerli degerlendirir: -1 FALSE, 0 BILINMEZ, +1 TRUE.
// IN/NOTIN/BETWEEN/NOTBETWEEN/NOTLIKE dahil.
var
  o: string;
  i: Integer;
  t: Integer;
  anyNull: Boolean;
begin
  o := UpperCase(C.Op);
  if o = 'ISNULL' then Exit(Ord(V = '') * 2 - 1);
  if o = 'ISNOTNULL' then Exit(Ord(V <> '') * 2 - 1);
  if o = 'IN' then
  begin
    if V = '' then Exit(0);
    anyNull := False;
    for i := 0 to High(C.Vals) do
    begin
      if C.Vals[i] = '' then begin anyNull := True; Continue; end;
      if VDbCmpVal(V, C.Vals[i], '=', C.Ctype) then Exit(1);
    end;
    if anyNull then Exit(0);
    Exit(-1);
  end;
  if o = 'NOTIN' then
  begin
    if V = '' then Exit(0);
    anyNull := False;
    for i := 0 to High(C.Vals) do
    begin
      if C.Vals[i] = '' then begin anyNull := True; Continue; end;
      if VDbCmpVal(V, C.Vals[i], '=', C.Ctype) then Exit(-1);
    end;
    if anyNull then Exit(0);
    Exit(1);
  end;
  if (o = 'BETWEEN') or (o = 'NOTBETWEEN') then
  begin
    if Length(C.Vals) = 0 then Exit(0);
    if (V = '') or (C.Val = '') or (C.Vals[0] = '') then Exit(0);
    t := 1;
    if not VDbCmpVal(V, C.Val, '>=', C.Ctype) then Exit(-1)
    else if not VDbCmpVal(V, C.Vals[0], '<=', C.Ctype) then Exit(-1);
    if o = 'NOTBETWEEN' then Exit(-1);
    Exit(1);
  end;
  if o = 'NOTLIKE' then
  begin
    if (V = '') or (C.Val = '') then Exit(0);
    if VDbLikeMatch(V, C.Val) then Exit(-1);
    Exit(1);
  end;
  // skaler operatorler
  if (V = '') or (C.Val = '') then Exit(0);
  if o = 'LIKE' then
  begin
    if VDbLikeMatch(V, C.Val) then Exit(1);
    Exit(-1);
  end;
  if VDbCmpVal(V, C.Val, C.Op, C.Ctype) then Exit(1);
  Exit(-1);
end;

function VDbCmpTri(const A, B, Op: string; Ctype: Byte): Integer;
// Uc degerli karsilastirma: -1 = FALSE, 0 = BILINMEZ (NULL), +1 = TRUE
var
  af, bf: Double;
  o: string;
  numeric: Boolean;
  ad, bd: TVdbDec;
  de: string;
  dc: Integer;
begin
  o := UpperCase(Op);
  numeric := VDbIsNumericCol(Ctype);
  if o = 'ISNULL' then Exit(Ord(A = '') * 2 - 1);
  if o = 'ISNOTNULL' then Exit(Ord(A <> '') * 2 - 1);
  // NULL tarafi: deger BILINMEZ olur. (WHERE farkli davranir: eslesmez.)
  if (A = '') or (B = '') then Exit(0);
  if o = 'LIKE' then Exit(Ord(VDbLikeMatch(A, B)) * 2 - 1);
  { SKILL14: DECIMAL icin tam ondalik uc-degerli karsilastirma. }
  if Ctype = VCT_DECIMAL then
    if VdbDecParse(A, ad, de) and VdbDecParse(B, bd, de) then
    begin
      dc := VdbDecCmp(ad, bd);
      if o = '=' then Exit(Ord(dc = 0) * 2 - 1);
      if (o = '<>') or (o = '!=') then Exit(Ord(dc <> 0) * 2 - 1);
      if o = '>' then Exit(Ord(dc > 0) * 2 - 1);
      if o = '<' then Exit(Ord(dc < 0) * 2 - 1);
      if o = '>=' then Exit(Ord(dc >= 0) * 2 - 1);
      if o = '<=' then Exit(Ord(dc <= 0) * 2 - 1);
    end;
  if numeric and VDbParseFloat(A, af) and VDbParseFloat(B, bf) then
  begin
    if o = '=' then Exit(Ord(af = bf) * 2 - 1);
    if (o = '<>') or (o = '!=') then Exit(Ord(af <> bf) * 2 - 1);
    if o = '>' then Exit(Ord(af > bf) * 2 - 1);
    if o = '<' then Exit(Ord(af < bf) * 2 - 1);
    if o = '>=' then Exit(Ord(af >= bf) * 2 - 1);
    if o = '<=' then Exit(Ord(af <= bf) * 2 - 1);
  end;
  if o = '=' then Exit(Ord(A = B) * 2 - 1);
  if (o = '<>') or (o = '!=') then Exit(Ord(A <> B) * 2 - 1);
  if o = '>' then Exit(Ord(A > B) * 2 - 1);
  if o = '<' then Exit(Ord(A < B) * 2 - 1);
  if o = '>=' then Exit(Ord(A >= B) * 2 - 1);
  if o = '<=' then Exit(Ord(A <= B) * 2 - 1);
  Result := -1;
end;

function VDbCheckOK(const Vals: TStrArray; const Groups: TWhereGroups): Boolean;
// SQL CHECK semantigi: ihlal yalnizca kosul KESIN OLARAK FALSE ise
// olur. NULL iceren kosul BILINMEZ'dir ve ihlal SAYILMAZ. Aksi halde
// "CHECK (p >= 0)" olan opsiyonel kolon, NULL degerle INSERT'i reddederdi.
// Gruplar arasi OR, grup ici AND.
var
  g, c, gt: Integer;
  anyTrue, anyUnknown: Boolean;
begin
  if Length(Groups) = 0 then Exit(True);
  anyTrue := False;
  anyUnknown := False;
  for g := 0 to High(Groups) do
  begin
    gt := 1;                        // AND grubu: basta TRUE
    for c := 0 to High(Groups[g]) do
    begin
      if (Groups[g][c].Col < 0) or (Groups[g][c].Col >= Length(Vals)) then
      begin gt := 0; Continue; end;  // indis hatasi: bilinmez sayilir
      case VDbCondTri(Vals[Groups[g][c].Col], Groups[g][c]) of
        -1: begin gt := -1; Break; end;   // kesin FALSE -> grup dustu
         0: if gt > 0 then gt := 0;        // bilinmez
      end;
    end;
    if gt = 1 then anyTrue := True
    else if gt = 0 then anyUnknown := True;
  end;
  // hicbir grup kesin FALSE degilse gecer
  Result := anyTrue or anyUnknown;
end;

function VDbHex(const S: RawByteString): string;
var
  i: Integer;
const
  HH: array[0..15] of Char = ('0','1','2','3','4','5','6','7','8','9','A','B','C','D','E','F');
begin
  SetLength(Result, Length(S) * 2);
  for i := 1 to Length(S) do
  begin
    Result[(i - 1) * 2 + 1] := HH[(Byte(S[i]) shr 4) and 15];
    Result[(i - 1) * 2 + 2] := HH[Byte(S[i]) and 15];
  end;
end;

function VDbUnhex(const S: string): RawByteString;
var
  i, n: Integer;

  function Hx(c: Char): Integer;
  begin
    if (c >= '0') and (c <= '9') then Exit(Ord(c) - Ord('0'));
    if (c >= 'A') and (c <= 'F') then Exit(Ord(c) - Ord('A') + 10);
    if (c >= 'a') and (c <= 'f') then Exit(Ord(c) - Ord('a') + 10);
    raise EVDbException.Create(ecTypeMismatch, 'hex bozuk');
  end;

begin
  if Odd(Length(S)) then raise EVDbException.Create(ecTypeMismatch, 'hex uzunlugu tek');
  SetLength(Result, Length(S) div 2);
  n := 0;
  i := 1;
  while i < Length(S) do
  begin
    Inc(n);
    Result[n] := AnsiChar((Hx(S[i]) shl 4) or Hx(S[i + 1]));
    Inc(i, 2);
  end;
end;

{ R-19: sema satirindaki metin alanlari '|' ayiracini icerebilir (politika
  ifadesi). Bu yuzden hex'e cevrilir. Bos alan icin tek basina '-' kullanilir
  (bos alan TStringList.DelimitedText ile kaybolur). }
function HexEncFld(const S: string): string;
begin
  if S = '' then Exit('-');
  Result := VDbHex(RawByteString(S));
end;

function HexFld(const S: string): string;
var r: RawByteString;
begin
  if (S = '') or (S = '-') then Exit('');
  r := VDbUnhex(S);
  SetLength(Result, Length(r));
  if Length(r) > 0 then Move(r[1], Result[1], Length(r));
end;

function VDbNormValue(Ctype: Byte; const S: string;
  APrec: Byte = 0; AScale: Byte = 0): string;
var
  v: string;
  iv: Int64;
  fv: Double;
  d: TDateTime;
  fs: TFormatSettings;
  dd, dr: TVdbDec;
  de: string;
begin
  if Ctype = VCT_BLOB then
  begin
    // BLOB = ham bayt: Trim ve 'NULL' literal denetimi YAPILMAZ.
    // Aksi halde JPEG/PNG gibi ikili verinin bas ve son baytlari
    // (<= $20) sessizce silinir.
    Result := S;
    Exit;
  end;
  { P-24: Trim atlama — temiz degerlerde (bosluk yok) kopya yapma.
    FPC Trim her zaman yeni dizi tahsis eder; bosluk yoksa `v := S`
    yeterlidir (reference-counted atama). }
  if (S <> '') and (S[1] > ' ') and (S[Length(S)] > ' ') then
    v := S
  else
    v := Trim(S);
  Result := v;
  if v = '' then Exit; // NULL serbest (NOT NULL ayri denetlenir)
  // SQL NULL literal: her tipe NULL yazar (NOT NULL ayri denetlenir)
  // P-29: SameText cagrisi oncesi uzunluk kontrolu — 'NULL' disi degerlerde
  // karsilastirma fonksiyonu cagrilmaz (SameText zaten uzunluk kontrolu
  // yapar ama fonksiyon cagri overhead'ini atlar).
  if (Length(v) = 4) and SameText(v, 'NULL') then
  begin
    Result := '';
    Exit;
  end;
  case Ctype of
    VCT_INT:
      if not VDbParseInt(v, iv) then
        raise EVDbException.Create(ecTypeMismatch, 'INTEGER degil: ' + v);
    VCT_FLOAT:
      if not VDbParseFloat(v, fv) then
        raise EVDbException.Create(ecTypeMismatch, 'sayi degil: ' + v);
    VCT_BOOL:
      if not (SameText(v, 'true') or SameText(v, 'false') or (v = '1') or (v = '0')) then
        raise EVDbException.Create(ecTypeMismatch, 'BOOLEAN degil: ' + v);
    VCT_DATE, VCT_DATETIME, VCT_TIME:
      begin
        fs := DefaultFormatSettings;
        fs.DateSeparator := '-';
        fs.TimeSeparator := ':';
        fs.ShortDateFormat := 'yyyy-mm-dd';
        fs.LongTimeFormat := 'hh:nn:ss';
        if Ctype = VCT_DATE then
        begin
          if not TryStrToDate(v, d, fs) then
            if not TryStrToDate(v, d) then
              raise EVDbException.Create(ecTypeMismatch, 'tarih degil: ' + v);
          Result := FormatDateTime('yyyy-mm-dd', d);
        end
        else if Ctype = VCT_TIME then
        begin
          if not TryStrToTime(v, d, fs) then
            if not TryStrToTime(v, d) then
              raise EVDbException.Create(ecTypeMismatch, 'saat degil: ' + v);
          Result := FormatDateTime('hh:nn:ss', d);
        end
        else
        begin
          if not TryStrToDateTime(v, d, fs) then
            if not TryStrToDateTime(v, d) then
              raise EVDbException.Create(ecTypeMismatch, 'tarih-saat degil: ' + v);
          Result := FormatDateTime('yyyy-mm-dd hh:nn:ss', d);
        end;
      end;
    VCT_DECIMAL:
      begin
        { SKILL14: tam ondalik. Double'a cevirmeden ayristirilir; p/s
          verilmisse kolonun olcegine yarim-yukari yuvarlanir ve hassasiyet
          tasarsa HATA verilir (sessiz kirpma yok). Kanonik metin, ayni
          degerin her zaman ayni baytlari uretmesini saglar. }
        if not VdbDecParse(v, dd, de) then
          raise EVDbException.Create(ecTypeMismatch, 'DECIMAL degil: ' + v);
        if APrec > 0 then
        begin
          if not VdbDecFit(dd, APrec, AScale, dr, de) then
            raise EVDbException.Create(ecNumericOutOfRange, de);
          Result := VdbDecToStr(dr);
        end
        else
          Result := VdbDecToStr(dd);
      end;
  end;
end;

function VDbFloatToStr(V: Double): string;
begin
  // cikti her locale'de ayni: ondalik nokta
  // P-98b: global VDbFloatFmt — her cagirda TFormatSettings kopyasini onler
  Result := FloatToStr(V, VDbFloatFmt);
end;

function VDbIdxCanonInt(const S: string; out DigitStart, DigitLen: Integer;
  out Neg: Boolean): Boolean; inline;
// Kanonik ondalik tam sayi: isaretsiz/negatif, bosluksuz, arti yok, bas
// sifir yok, <=18 hane (Int64 tavaninin altinda garanti). Integer indeks
// karsilastirmasinin sicak yolu bu bicimde ayristirma yapmadan siralar;
// bu bicime uymayan her sey eski VDbParseInt + CompareStr yoluna duser.
var
  i, n: Integer;
begin
  Result := False;
  DigitStart := 1;
  DigitLen := 0;
  Neg := False;
  n := Length(S);
  if n = 0 then Exit;
  i := 1;
  if S[1] = '-' then
  begin
    Neg := True;
    i := 2;
    if i > n then Exit;
  end;
  if n - i + 1 > 18 then Exit;
  if (S[i] < '1') or (S[i] > '9') then
  begin
    if (S[i] = '0') and (i = n) and (not Neg) then
    begin
      DigitStart := i;
      DigitLen := 1;
      Exit(True);
    end;
    Exit;
  end;
  while i <= n do
  begin
    if (S[i] < '0') or (S[i] > '9') then Exit;
    Inc(i);
  end;
  if Neg then DigitStart := 2 else DigitStart := 1;
  DigitLen := n - DigitStart + 1;
  Result := True;
end;

function VDbIdxCmp(const A, B: string; Ctype: Byte): Integer;
// Indeks anahtarlarini karsilastirir.
//
// ONCEDEN INTEGER kolonlarda Double'a ceviriliyordu. Bu hem YAVAS
// (her karsilastirmada 2x kayan nokta ayristirma; 96.000 girdilik bir
// indeksin siralanmasi saniyeler suruyordu) hem DE HATALIYDI: Double
// 2^53'ten buyuk tam sayilari temsil edemedigi icin buyuk id'ler yanlis
// siralanirdi.
//
// SIMDI: INTEGER/BOOLEAN -> Int64 (birebir dogru ve hizli),
//       FLOAT            -> Double,
//       DECIMAL          -> VDbDecimal ile tam ondalik karsilastirma,
//       digerleri        -> CompareStr.
// NULL (bos string) her zaman en basta.
var
  ia, ib: Int64;
  fa, fb: Double;
  da, db: TVdbDec;
  e: string;
  sa, sb, la, lb, i, d: Integer;
  na, nb: Boolean;
begin
  if A = '' then
  begin
    if B = '' then Exit(0);
    Exit(-1);
  end;
  if B = '' then Exit(1);
  if (Ctype = VCT_INT) or (Ctype = VCT_BOOL) then
  begin
    { Sicak yol: iki anahtar da kanonik tam sayiysa ayristirmadan siralama.
      Ayni <=18 hane siniriyla deger Int64 araliginda kesindir; davranis
      VDbParseInt sonucuyla birebir aynidir. }
    if VDbIdxCanonInt(A, sa, la, na) and
       VDbIdxCanonInt(B, sb, lb, nb) then
    begin
      if na <> nb then
      begin
        if na then Exit(-1) else Exit(1);
      end;
      if la <> lb then
      begin
        if na then
        begin
          if la > lb then Exit(-1) else Exit(1);
        end
        else
        begin
          if la < lb then Exit(-1) else Exit(1);
        end;
      end;
      for i := 0 to la - 1 do
      begin
        d := Ord(A[sa + i]) - Ord(B[sb + i]);
        if d <> 0 then
        begin
          if na then
          begin
            if d > 0 then Exit(-1) else Exit(1);
          end
          else
          begin
            if d < 0 then Exit(-1) else Exit(1);
          end;
        end;
      end;
      Exit(0);
    end;
    if VDbParseInt(A, ia) and VDbParseInt(B, ib) then
    begin
      if ia < ib then Exit(-1);
      if ia > ib then Exit(1);
      Exit(0);
    end;
  end
  else if Ctype = VCT_FLOAT then
  begin
    if VDbParseFloat(A, fa) and VDbParseFloat(B, fb) then
    begin
      if fa < fb then Exit(-1);
      if fa > fb then Exit(1);
      Exit(0);
    end;
  end
  else if Ctype = VCT_DECIMAL then
  begin
    { SKILL14: ondalik degerler METIN olarak saklanir; siralama METIN
      sirasi degil SAYISAL sira olmalidir ("10" > "9"). Double'a cevirmek
      tamligi bozardi, bu yuzden tam ondalik karsilastirma kullanilir.
      Ayristirma basarisizsa (bozuk/elle yazilmis deger) eski davranis
      olan CompareStr'e dusulur. }
    if VdbDecParse(A, da, e) and VdbDecParse(B, db, e) then
      Exit(VdbDecCmp(da, db));
  end;
  Result := CompareStr(A, B);
end;

{ ================= COK KOLONLU INDEKS YARDIMCILARI ================= }

procedure VDbIdxPartBounds(const A: string; Part: Integer;
  out AStart, ALen: Integer);
// VDbIdxPartOf ile BIREBIR ayni kurallari uygular, ancak parca metnini
// KOPYALAMAZ: yalnizca 1-tabanli baslangic ve uzunluk dondurur. Bos /
// eksik / bozuk parca (0, 0) olur. Karsilastirma sicak yolu bunu kullanir;
// boylece her parca icin uzunluk metnini ayristirmak ve Copy tahsis etmek
// gerekmez.
var
  i, p, st, ln, n, d: Integer;
begin
  AStart := 0;
  ALen := 0;
  n := Length(A);
  if n = 0 then Exit;
  if (A[1] >= '0') and (A[1] <= '9') then
  begin
    i := 1; p := 0;
    while i <= n do
    begin
      st := i;
      ln := 0;
      while (i <= n) and (A[i] >= '0') and (A[i] <= '9') do
      begin
        d := Ord(A[i]) - Ord('0');
        if ln > (MaxInt - d) div 10 then Exit;  // StrToIntDef tasmasinin karsiligi
        ln := ln * 10 + d;
        Inc(i);
      end;
      if i = st then Exit;                      // rakam yok -> bozuk
      if (i > n) or (A[i] <> ':') then Exit;
      Inc(i);
      if ln > n - i + 1 then Exit;              // tasma
      if p = Part then
      begin
        AStart := i;
        ALen := ln;
        Exit;
      end;
      Inc(p);
      Inc(i, ln);
    end;
    Exit;
  end;
  // eski #1 bicimi
  p := 0; i := 1; st := 1;
  while i <= n do
  begin
    if A[i] = VDB_IDX_SEP then
    begin
      if p = Part then
      begin
        AStart := st;
        ALen := i - st;
        Exit;
      end;
      Inc(p);
      st := i + 1;
    end;
    Inc(i);
  end;
  if p = Part then
  begin
    AStart := st;
    ALen := n + 1 - st;
  end;
end;

function VDbIdxPartOf(const A: string; Part: Integer): string;
// F2-15: Birlestirilmis anahtar artik "<uzunluk>:<deger><uzunluk>:<deger>..."
// bicimindedir. Once #1 ayirici kullaniliyordu; degerin ICINDE #1 varsa
// (BLOB'ta her olabilir, TEXT'te de olabilir) iki farkli satir ayni
// anahtari uretip birbirinin yerine gecirdi.
//
// Iki bicim de taninir: ilk karakter rakam degilse ESKI #1 bicimi
// varsayilir (indices yalnizca bellekte tutuldugu icin bu yalniz
// savunma ama yine de guvenli).
var
  st, ln: Integer;
begin
  VDbIdxPartBounds(A, Part, st, ln);
  if ln <= 0 then
    Result := ''
  else
    Result := Copy(A, st, ln);
end;

function VDbIdxParseIntSlice(const S: string; AStart, ALen: Integer;
  out V: Int64): Boolean;
// VDbParseInt'in dilim (kopyasiz) karsiligi; ayni bosluk/isaret/tasma
// kurallarini birebir uygular.
var
  i, e, sign, d, ndig: Integer;
  uq, lim: QWord;
begin
  V := 0;
  if ALen <= 0 then Exit(False);
  i := AStart;
  e := AStart + ALen - 1;
  while (i <= e) and (S[i] = ' ') do Inc(i);
  if i > e then Exit(False);
  sign := 1;
  if S[i] = '-' then
  begin
    sign := -1;
    Inc(i);
  end
  else if S[i] = '+' then
    Inc(i);
  if (i > e) or not (S[i] in ['0'..'9']) then Exit(False);
  lim := QWord(High(Int64));
  if sign < 0 then Inc(lim);
  uq := 0;
  ndig := 0;
  while (i <= e) and (S[i] in ['0'..'9']) do
  begin
    d := Ord(S[i]) - Ord('0');
    Inc(ndig);
    if ndig <= 18 then
      uq := uq * 10 + QWord(d)
    else
    begin
      if uq > (lim - QWord(d)) div 10 then Exit(False);
      uq := uq * 10 + QWord(d);
    end;
    Inc(i);
  end;
  while (i <= e) and (S[i] = ' ') do Inc(i);
  if i <= e then Exit(False);
  if sign < 0 then
  begin
    if uq = QWord(High(Int64)) + 1 then V := Low(Int64)
    else V := -Int64(uq);
  end
  else
    V := Int64(uq);
  Result := True;
end;

function VDbIdxCmpSlice(const A: string; AStart, ALen: Integer;
  const B: string; BStart, BLen: Integer; Ctype: Byte): Integer;
// VDbIdxCmp(VDbIdxPartOf(A,..), VDbIdxPartOf(B,..), Ctype) ile ayni sonuc;
// metin ve tamsayi tiplerinde parca kopyasi uretmez.
var
  ia, ib: Int64;
  i, m, d: Integer;
begin
  if ALen <= 0 then
  begin
    if BLen <= 0 then Exit(0);
    Exit(-1);
  end;
  if BLen <= 0 then Exit(1);
  if (Ctype = VCT_INT) or (Ctype = VCT_BOOL) then
  begin
    if VDbIdxParseIntSlice(A, AStart, ALen, ia) and
       VDbIdxParseIntSlice(B, BStart, BLen, ib) then
    begin
      if ia < ib then Exit(-1);
      if ia > ib then Exit(1);
      Exit(0);
    end;
  end
  else if (Ctype = VCT_FLOAT) or (Ctype = VCT_DECIMAL) then
    // Nadir tipler: kopya ile mevcut ayristirmayi kullan (davranis ayni).
    Exit(VDbIdxCmp(Copy(A, AStart, ALen), Copy(B, BStart, BLen), Ctype));
  // CompareStr karsiligi (bayt sirasi; kisa onek daha kucuk).
  m := ALen;
  if BLen < m then m := BLen;
  i := 0;
  while i < m do
  begin
    d := Ord(A[AStart + i]) - Ord(B[BStart + i]);
    if d <> 0 then
    begin
      if d < 0 then Exit(-1);
      Exit(1);
    end;
    Inc(i);
  end;
  if ALen < BLen then Exit(-1);
  if ALen > BLen then Exit(1);
  Result := 0;
end;

{ F-17: PARTIAL INDEX kosul denetleyici.
  Predicate metni VDbParser.ExprToText tarafindan uretilmistir; desteklenen
  dil sinirli ve NOTsaldir:
      (((kolon|tipli-sabit) <op> (kolon|tipli-sabit)) | IS [NOT] NULL | IN (...))
      birlestiriciler: AND / OR
  Baska bir bicim gelirse (parantez, NOT, fonksiyon) **guvenli tarafta**
  FALSE doner: indeks satiri EKLENMEZ. Boylece indeksin icerigi her zaman
  gercek kosulun alt kumesi kalir; bir satir yanlis Sekilde indekslenmis
  olsa bile sorgu sonucu degismez (indeks yalnizca on daraltir, dogrulamayi
  WHERE yine yapar).
  Bos Predicate = normal indeks (tum satirlar). }
{ B-12: Duz predikat adimi (atom) gosterimi.
  Eski kod kosulu HER SATIRDA bastan ayristirip ayni anda degerlendiriyordu.
  Burada ayristirma Vals'ten bagimsizdir (yalnizca Predicate metni ve kolon
  duzenine bakar); bu yuzden plan bir kez kurulup satirlar arasinda yeniden
  kullanilabilir. Degerlendirme kurali eski kodla birebir aynidir:
  tum atomlar AND ile birlestirilir, NULL/UNKNOWN -> FALSE. }
type
  TVDbPredOpKind = (pjoLiteral, pjoNullLit, pjoColumn);
  TVDbPredOperand = record
    Kind: TVDbPredOpKind;
    Value: string;      // literal metin (pjoLiteral)
    ColIdx: Integer;    // kolon konumu (pjoColumn)
  end;
  TVDbPredAtomKind = (pjaIsNull, pjaIn, pjaCmp);
  TVDbPredAtom = record
    Kind: TVDbPredAtomKind;
    Neg: Boolean;                    // pjaIsNull: IS NOT NULL
    Lhs, Rhs: TVDbPredOperand;
    Op: string;                      // pjaCmp operatoru
    Ctype: Byte;                     // eski paylasilan `ctype` degeri
    InList: array of TVDbPredOperand;
  end;
  TVDbPredPlan = record
    Valid: Boolean;                  // ayristirma basarili mi
    Atoms: array of TVDbPredAtom;    // AND ile bagli, sirayla degerlendirilir
  end;

{ B-12: threadvar, sinirli (4 girdilik) onbellek. P-65'teki tek girdilik
  desen burada yetmez: IdxAddRow/IdxDelRow satir basina TUM kismi indeksleri
  gezer, yani A ve B predikatlari satir basina sirayla gelir; tek girdi her
  cagrida isabetsiz olurdu. 4 girdi pratikteki kismi indeks sayisini karsilar.
  Plan kolon KONUMLARINI sakladigi icin metin tek basina anahtar olamaz:
  ayni metin farkli kolon duzenine sahip baska bir tabloda yanlis konumlara
  isaret eder. Bu yuzden kolon adlari ve Ctype'lari da saklanip isabette
  karsilastirilir (pahali is bir kez, dogrulama ucuz). }
const
  VDB_PRED_CACHE_N = 4;
type
  TVDbPredCacheEntry = record
    Ready: Boolean;
    Text: string;
    ColN: Integer;
    ColNames: array of string;
    ColCtypes: array of Byte;
    Plan: TVDbPredPlan;
  end;

threadvar
  GPredPlanCache: array[0..VDB_PRED_CACHE_N - 1] of TVDbPredCacheEntry;
  GPredPlanNext: Integer;

{ Onbellekteki planin kolon duzeni hala gecerli mi? Ad + Ctype + sira.
  Adlar zaten normalize saklanir; VDbNorm gerekmez. }
function VDbPredLayoutOK(const E: TVDbPredCacheEntry;
  const Cols: array of TColDef): Boolean;
var
  i: Integer;
begin
  Result := False;
  if Length(Cols) <> E.ColN then Exit;
  for i := 0 to High(Cols) do
    if (Cols[i].Name <> E.ColNames[i]) or
       (Cols[i].Ctype <> E.ColCtypes[i]) then Exit;
  Result := True;
end;

{ B-12: Predicate metnini atom listesine cevirir. Dil, eski VDbPredOK
  ayristiricisiyla AYNIDIR (ayni WordIs/SkipWs/Operand kurallari, ayni
  guvenli FALSE yollari). Degerlendirme ayri yapildigi icin burada Vals
  kullanilmaz. }
function VDbPredParsePlan(const Predicate: string;
  const Cols: array of TColDef): TVDbPredPlan;
var
  S: string;
  P: Integer;
  curCtype: Byte;
  Atoms: array of TVDbPredAtom;

  function Expr: Boolean; forward;
  function AndExpr: Boolean; forward;
  function Atom: Boolean; forward;

  function LastDot(const A: string): Integer;
  var
    j: Integer;
  begin
    Result := 0;
    for j := 1 to Length(A) do
      if A[j] = '.' then Result := j;
  end;

  function IsNameCh(c: Char): Boolean;
  begin
    Result := ((c >= 'a') and (c <= 'z')) or ((c >= 'A') and (c <= 'Z')) or
              ((c >= '0') and (c <= '9')) or (c = '_') or (c = '.');
  end;

  procedure SkipWs;
  begin
    while (P <= Length(S)) and (S[P] = ' ') do Inc(P);
  end;

  function WordIs(const W: string): Boolean;
  begin
    Result := (P + Length(W) - 1 <= Length(S)) and
              (Copy(S, P, Length(W)) = W) and
              ((P + Length(W) > Length(S)) or
               (S[P + Length(W)] = ' ') or (S[P + Length(W)] = ')'));
  end;

  procedure AddAtom(const A: TVDbPredAtom);
  begin
    SetLength(Atoms, Length(Atoms) + 1);
    Atoms[High(Atoms)] := A;
  end;

  { Tek bir deger okur: 'metin' | sayi | NULL | kolon. }
  function Operand(out Opnd: TVDbPredOperand): Boolean;
  var
    v: string;
    ci, cmp2: Integer;   // FPC 4058: FOR sayaci dis degisken olamaz
  begin
    Opnd.Kind := pjoLiteral;
    Opnd.Value := '';
    Opnd.ColIdx := -1;
    SkipWs;
    if P > Length(S) then Exit(False);
    if S[P] = '''' then                    // 'metin' sabiti
    begin
      Inc(P);
      while P <= Length(S) do
      begin
        if S[P] <> '''' then
        begin
          Opnd.Value := Opnd.Value + S[P];
          Inc(P);
          Continue;
        end;
        // '' kacisi mi, yoksa kapanis mi?
        if (P + 1 <= Length(S)) and (S[P + 1] = '''') then
        begin
          Opnd.Value := Opnd.Value + '''';
          Inc(P, 2);
          Continue;
        end;
        Inc(P);                           // kapanis tirnagi
        Exit(True);
      end;
      Exit(False);                        // tirnak kapanmadi
    end;
    if (S[P] >= '0') and (S[P] <= '9') then     // sayi
    begin
      while (P <= Length(S)) and (((S[P] >= '0') and (S[P] <= '9')) or
            (S[P] = '.')) do
      begin
        Opnd.Value := Opnd.Value + S[P];
        Inc(P);
      end;
      Exit(True);
    end;
    if WordIs('NULL') then
    begin
      Opnd.Kind := pjoNullLit;
      Inc(P, 4);
      Exit(True);
    end;
    // kolon adi  [t.]ad
    v := '';
    while (P <= Length(S)) and IsNameCh(S[P]) do
    begin
      v := v + S[P];
      Inc(P);
    end;
    if v = '' then Exit(False);
    ci := LastDot(v);
    if ci > 0 then v := Copy(v, ci + 1, MaxInt);
    // Kolon adlari normalize saklanir; VDbNorm(v) bir kez yeter.
    v := VDbNorm(v);
    ci := -1;
    for cmp2 := 0 to High(Cols) do
      if Cols[cmp2].Name = v then
      begin
        ci := cmp2;
        Break;
      end;
    if ci < 0 then Exit(False);            // bilinmeyen kolon -> guvenli FALSE
    curCtype := Cols[ci].Ctype;
    Opnd.Kind := pjoColumn;
    Opnd.ColIdx := ci;
    Exit(True);
  end;

  function Atom: Boolean;
  var
    a: TVDbPredAtom;
  begin
    Result := False;
    SkipWs;
    if P > Length(S) then Exit;
    // IS [NOT] NULL
    if WordIs('IS') then
    begin
      Inc(P, 2);
      SkipWs;
      a.Kind := pjaIsNull;
      a.Neg := False;
      if WordIs('NOT') then
      begin
        a.Neg := True;
        Inc(P, 3);
        SkipWs;
      end;
      if not WordIs('NULL') then Exit;
      Inc(P, 4);
      // ORIJINAL DAVRANIS: NULL'dan sonra ayrica bir operand beklenir;
      // yoksa atom ayristirilamaz (guvenli FALSE).
      if not Operand(a.Rhs) then Exit;
      AddAtom(a);
      Exit(True);
    end;
    // NOT IN (...) desteklenmiyor -> guvenli FALSE
    if WordIs('NOT') then Exit;
    // IN (a, b, ...)
    if WordIs('IN') then
    begin
      Inc(P, 2);
      SkipWs;
      if (P > Length(S)) or (S[P] <> '(') then Exit;
      Inc(P);
      a.Kind := pjaIn;
      if not Operand(a.Lhs) then Exit;
      SetLength(a.InList, 0);
      while True do
      begin
        SkipWs;
        if P > Length(S) then Exit;
        if S[P] = ')' then
        begin
          Inc(P);
          Break;
        end;
        SetLength(a.InList, Length(a.InList) + 1);
        if not Operand(a.InList[High(a.InList)]) then Exit;
        SkipWs;
        if (P <= Length(S)) and (S[P] = ',') then
        begin
          Inc(P);
          Continue;
        end;
        if (P <= Length(S)) and (S[P] = ')') then
        begin
          Inc(P);
          Break;
        end;
        Exit;
      end;
      AddAtom(a);
      Exit(True);
    end;
    // ( ... )
    if S[P] = '(' then
    begin
      Inc(P);
      Result := Expr;
      if not Result then Exit;
      SkipWs;
      if (P > Length(S)) or (S[P] <> ')') then Exit(False);
      Inc(P);
      Exit(True);
    end;
    // operand [op operand]
    a.Kind := pjaCmp;
    if not Operand(a.Lhs) then Exit;
    SkipWs;
    if P > Length(S) then Exit;
    a.Op := '';
    if S[P] = '<' then
    begin
      if (P + 1 <= Length(S)) and (S[P+1] = '>') then
      begin a.Op := '<>'; Inc(P, 2); end
      else if (P + 1 <= Length(S)) and (S[P+1] = '=') then
      begin a.Op := '<='; Inc(P, 2); end
      else begin a.Op := '<'; Inc(P); end;
    end
    else if S[P] = '>' then
    begin
      if (P + 1 <= Length(S)) and (S[P+1] = '=') then
      begin a.Op := '>='; Inc(P, 2); end
      else begin a.Op := '>'; Inc(P); end;
    end
    else if S[P] = '=' then begin a.Op := '='; Inc(P); end
    else Exit;                            // LIKE / fonksiyon / vs -> desteklenmiyor
    SkipWs;
    if not Operand(a.Rhs) then Exit;
    // Orijinal kodda karsilastirma, RHS islendikten sonraki `ctype` ile
    // yapiliyordu; burada ayristirma anindaki ayni deger saklanir.
    a.Ctype := curCtype;
    AddAtom(a);
    Result := True;
  end;

  function AndExpr: Boolean;
  begin
    Result := Atom;
    while Result do
    begin
      SkipWs;
      if WordIs('AND') then
      begin
        Inc(P, 3);
        Result := Atom;
        Continue;
      end;
      Break;
    end;
  end;

  { Orijinal Expr'de OR dallari da AND gibi birlesiyordu (ilk AndExpr'in
    degeri sonucu belirler, sonrakiler yalnizca False yapabilir). Bu yuzden
    duz atom listesi + AND degerlendirmesi birebir esdegerdir. }
  function Expr: Boolean;
  begin
    Result := AndExpr;
    while Result do
    begin
      SkipWs;
      if WordIs('OR') then
      begin
        Inc(P, 2);
        Result := AndExpr;
        Continue;
      end;
      Break;
    end;
  end;

begin
  Result.Valid := False;
  Result.Atoms := nil;
  Atoms := nil;
  S := Predicate;
  P := 1;
  // Orijinal `ctype` yalnizca kolon operandinda atanirdi ve ilk atamadan
  // once okunmasi tanimsizdi (yalnizca iki tarafi da literal olan, motorun
  // uretmedigi bir kosulda). Onbellege alinan plan deterministik olsun diye
  // 0 (VCT_INT) ile baslatilir.
  curCtype := 0;
  if not Expr then Exit;
  SkipWs;
  // Tum metin tuketilmis olmali; artik varsa guvenli FALSE
  if P <= Length(S) then Exit;
  Result.Atoms := Atoms;      // referans paylasimi; kopya yok
  Result.Valid := True;
end;

function VDbPredOperandNull(const Opnd: TVDbPredOperand;
  const Vals: TStrArray): Boolean;
begin
  case Opnd.Kind of
    pjoNullLit:
      Result := True;
    pjoColumn:
      if Opnd.ColIdx >= Length(Vals) then
        Result := True                 // eksik deger = NULL
      else
        Result := (Vals[Opnd.ColIdx] = '');
  else
    Result := False;                   // '' sabiti NULL DEGILDIR
  end;
end;

function VDbPredOperandValue(const Opnd: TVDbPredOperand;
  const Vals: TStrArray): string;
begin
  if Opnd.Kind = pjoColumn then
  begin
    if Opnd.ColIdx < Length(Vals) then
      Result := Vals[Opnd.ColIdx]
    else
      Result := '';
  end
  else
    Result := Opnd.Value;
end;

{ B-12: Plani satira uygular. Eski kodla ayni kisa devre ve NULL kurallari:
  herhangi bir atom False ise sonuc False; NULL/UNKNOWN karsilastirma False. }
function VDbPredEval(const Plan: TVDbPredPlan;
  const Vals: TStrArray): Boolean;
var
  i, j: Integer;
  lv: string;
  lnull: Boolean;
begin
  for i := 0 to High(Plan.Atoms) do
  begin
    case Plan.Atoms[i].Kind of
      pjaIsNull:
        begin
          lnull := VDbPredOperandNull(Plan.Atoms[i].Rhs, Vals);
          if Plan.Atoms[i].Neg then Result := not lnull else Result := lnull;
        end;
      pjaIn:
        begin
          // NULL IN (...) -> UNKNOWN -> FALSE
          if VDbPredOperandNull(Plan.Atoms[i].Lhs, Vals) then
            Result := False
          else
          begin
            lv := VDbPredOperandValue(Plan.Atoms[i].Lhs, Vals);
            Result := False;
            for j := 0 to High(Plan.Atoms[i].InList) do
              if (not VDbPredOperandNull(Plan.Atoms[i].InList[j], Vals)) and
                 (VDbPredOperandValue(Plan.Atoms[i].InList[j], Vals) = lv) then
              begin
                Result := True;
                Break;
              end;
          end;
        end;
      else  // pjaCmp
        begin
          if VDbPredOperandNull(Plan.Atoms[i].Lhs, Vals) or
             VDbPredOperandNull(Plan.Atoms[i].Rhs, Vals) then
            Result := False               // SQL NULL: sonuc UNKNOWN
          else
            Result := VDbCmpVal(VDbPredOperandValue(Plan.Atoms[i].Lhs, Vals),
                                VDbPredOperandValue(Plan.Atoms[i].Rhs, Vals),
                                Plan.Atoms[i].Op, Plan.Atoms[i].Ctype);
        end;
    end;
    if not Result then Exit;
  end;
  Result := True;
end;

function VDbPredOK(const Predicate: string; const Vals: TStrArray;
  const Cols: array of TColDef): Boolean;
var
  i, slot: Integer;
begin
  // Bos predicate = normal indeks (tum satirlar indekslenir)
  if Predicate = '' then Exit(True);
  slot := -1;
  for i := 0 to VDB_PRED_CACHE_N - 1 do
    if GPredPlanCache[i].Ready and (GPredPlanCache[i].Text = Predicate) and
       VDbPredLayoutOK(GPredPlanCache[i], Cols) then
    begin
      slot := i;
      Break;
    end;
  if slot < 0 then
  begin
    // Round-robin yer degistirme; GPredPlanNext her zaman [0, N) araliginda.
    slot := GPredPlanNext;
    Inc(GPredPlanNext);
    if GPredPlanNext >= VDB_PRED_CACHE_N then GPredPlanNext := 0;
    // Once hazir bayragini dusur: ayristirma sirasinda bir istisna olursa
    // yarim guncellenmis onbellek kullanilmasin.
    GPredPlanCache[slot].Ready := False;
    GPredPlanCache[slot].Text := Predicate;
    GPredPlanCache[slot].ColN := Length(Cols);
    SetLength(GPredPlanCache[slot].ColNames, Length(Cols));
    SetLength(GPredPlanCache[slot].ColCtypes, Length(Cols));
    for i := 0 to High(Cols) do
    begin
      GPredPlanCache[slot].ColNames[i] := Cols[i].Name;
      GPredPlanCache[slot].ColCtypes[i] := Cols[i].Ctype;
    end;
    GPredPlanCache[slot].Plan := VDbPredParsePlan(Predicate, Cols);
    GPredPlanCache[slot].Ready := True;
  end;
  if not GPredPlanCache[slot].Plan.Valid then Exit(False);
  Result := VDbPredEval(GPredPlanCache[slot].Plan, Vals);
end;

{ F-18: ifade indeks anahtari hesabi.
  Expr metni VDbParser.ExprToText tarafindan uretilir. Desteklenen dil:
    fonksiyon: LOWER/UPPER/TRIM/LENGTH/ABS
    operator : + - * /
    atom     : kolon | sayi | 'metin'
  Donus: basariliysa True ve Val/ACtype doldurulur. BASARISIZSA False
  doner ve cagiran guvenli tarafta gider (indeks o satiri icermez) — boylece
  yanlis tipte siralama yapilip SATIR KACIRILAMAZ.
  Tip kurali: sayisal kolon/islem -> VCT_INT/VCT_FLOAT, aksi halde VCT_STR. }
function VDbExprVal(const Expr: string; const Vals: TStrArray;
  const Cols: array of TColDef; out Val: string; out ACtype: Byte): Boolean;
var
  S: string;
  P: Integer;

  procedure SkipWs;
  begin
    while (P <= Length(S)) and (S[P] = ' ') do Inc(P);
  end;

  function WordIs(const W: string): Boolean;
  begin
    Result := (P + Length(W) - 1 <= Length(S)) and
              (Copy(S, P, Length(W)) = W) and
              ((P + Length(W) > Length(S)) or
               (S[P + Length(W)] = ' ') or (S[P + Length(W)] = ')') or
               (S[P + Length(W)] = '(') or (S[P + Length(W)] = ','));
  end;

  function IsNameCh(c: Char): Boolean;
  begin
    Result := ((c >= 'a') and (c <= 'z')) or ((c >= 'A') and (c <= 'Z')) or
              ((c >= '0') and (c <= '9')) or (c = '_') or (c = '.');
  end;

  function LastDot(const A: string): Integer;
  var
    j: Integer;
  begin
    Result := 0;
    for j := 1 to Length(A) do
      if A[j] = '.' then Result := j;
  end;

  { Deger uretip + tip bildirir; basarisizsa False.
    Desteklenen fonksiyonlar: LOWER / UPPER / TRIM / LENGTH / ABS }
  function Term(out V: string; out Tp: Byte): Boolean;
  var
    fname, arg, r: string;
    aTp, rTp: Byte;
    d: Double;
    k, ci, cmp2: Integer;
    opc: Char;
    f1, f2: Double;

    function Primary(out V2: string; out Tp2: Byte): Boolean;
    var
      cmp3: Integer;   // FPC 4058: FOR sayaci dis degisken olamaz
    begin
      SkipWs;
      if P > Length(S) then Exit(False);
      if S[P] = '(' then
      begin
        Inc(P);
        if not Term(V2, Tp2) then Exit(False);
        SkipWs;
        if (P > Length(S)) or (S[P] <> ')') then Exit(False);
        Inc(P);
        Exit(True);
      end;
      if S[P] = '''' then                      // 'metin'
      begin
        Inc(P);
        while P <= Length(S) do
        begin
          if S[P] <> '''' then
          begin
            V2 := V2 + S[P];
            Inc(P);
            Continue;
          end;
          if (P + 1 <= Length(S)) and (S[P + 1] = '''') then
          begin
            V2 := V2 + '''';
            Inc(P, 2);
            Continue;
          end;
          Inc(P);
          Tp2 := VCT_STR;
          Exit(True);
        end;
        Exit(False);
      end;
      if (S[P] >= '0') and (S[P] <= '9') then
      begin
        while (P <= Length(S)) and (((S[P] >= '0') and (S[P] <= '9')) or
              (S[P] = '.')) do
        begin
          V2 := V2 + S[P];
          Inc(P);
        end;
        if Pos('.', V2) > 0 then Tp2 := VCT_FLOAT else Tp2 := VCT_INT;
        Exit(True);
      end;
      // fonksiyon: AD( arg )
      if WordIs('LOWER') or WordIs('UPPER') or WordIs('TRIM') or
         WordIs('LENGTH') or WordIs('ABS') then
      begin
        fname := '';
        while (P <= Length(S)) and IsNameCh(S[P]) do
        begin
          fname := fname + S[P];
          Inc(P);
        end;
        fname := UpperCase(fname);
        SkipWs;
        if (P > Length(S)) or (S[P] <> '(') then Exit(False);
        Inc(P);
        if not Term(arg, aTp) then Exit(False);
        SkipWs;
        if (P > Length(S)) or (S[P] <> ')') then Exit(False);
        Inc(P);
        // SQL NULL propagasyonu: arg NULL ise sonuc da NULL (bos) olur.
        // aksi halde LENGTH(NULL) = 0 gibi yanlis bir anahtar uretilirdi.
        if (arg = '') and (aTp <> VCT_INT) and (aTp <> VCT_FLOAT) then
        begin
          V2 := '';
          Tp2 := VCT_STR;
          Exit(True);
        end;
        if fname = 'LOWER' then begin V2 := VDbTrLower(arg); Tp2 := VCT_STR; Exit(True); end;
        if fname = 'UPPER' then begin V2 := VDbTrUpper(arg); Tp2 := VCT_STR; Exit(True); end;
        if fname = 'TRIM'  then begin V2 := Trim(arg);     Tp2 := VCT_STR; Exit(True); end;
        if fname = 'LENGTH' then
        begin
          if aTp = VCT_STR then V2 := IntToStr(VDbUtf8Length(arg))
          else if VDbParseFloat(arg, d) then V2 := IntToStr(Round(d))
          else Exit(False);
          Tp2 := VCT_INT;
          Exit(True);
        end;
        if fname = 'ABS' then
        begin
          if aTp = VCT_STR then Exit(False);
          VDbParseFloat(arg, d);
          if d < 0 then d := -d;
          if aTp = VCT_INT then V2 := IntToStr(Round(d)) else V2 := VDbFloatToStr(d);
          Tp2 := aTp;
          Exit(True);
        end;
        Exit(False);   // yukarida tanimli disi fonksiyon
      end;
      // kolon  [t.]ad
      V2 := '';
      while (P <= Length(S)) and IsNameCh(S[P]) do
      begin
        V2 := V2 + S[P];
        Inc(P);
      end;
      if V2 = '' then Exit(False);
      k := LastDot(V2);
      if k > 0 then V2 := Copy(V2, k + 1, MaxInt);
      ci := -1;
      for cmp3 := 0 to High(Cols) do
        if VDbNorm(Cols[cmp3].Name) = VDbNorm(V2) then
        begin
          ci := cmp3;
          Break;
        end;
      if ci < 0 then Exit(False);
      Tp2 := Cols[ci].Ctype;
      if ci >= Length(Vals) then V2 := '' else V2 := Vals[ci];
      Exit(True);
    end;

    function Arith(out V2: string; out Tp2: Byte): Boolean;
    begin
      Result := Primary(V2, Tp2);
      while True do
      begin
        SkipWs;
        if P > Length(S) then Break;
        if (S[P] <> '+') and (S[P] <> '-') and (S[P] <> '*') and
           (S[P] <> '/') then Break;
        opc := S[P];
        Inc(P);
        if not Primary(r, rTp) then Exit(False);
        // metin aritmetigi anlamsiz -> tip belirsiz, guvenli False
        if (Tp2 = VCT_STR) or (rTp = VCT_STR) then Exit(False);
        if (Tp2 = VCT_FLOAT) or (rTp = VCT_FLOAT) then Tp2 := VCT_FLOAT
        else Tp2 := VCT_INT;
        VDbParseFloat(V2, f1);
        VDbParseFloat(r, f2);
        case opc of
          '+': f1 := f1 + f2;
          '-': f1 := f1 - f2;
          '*': f1 := f1 * f2;
          '/': if f2 = 0 then Exit(False) else f1 := f1 / f2;
        end;
        if Tp2 = VCT_INT then V2 := IntToStr(Round(f1))
        else V2 := VDbFloatToStr(f1);
      end;
    end;

  begin
    Result := Arith(V, Tp);
  end;

begin
  Result := False;
  Val := '';
  ACtype := VCT_STR;
  if Expr = '' then Exit;
  S := Expr;
  P := 1;
  if not Term(Val, ACtype) then Exit;
  SkipWs;
  // artik erken varsa ifade bizim dilimizde degildir -> guvenli False
  if P <= Length(S) then Exit;
  Result := True;
end;

procedure VDbApplyGenerated(const T: TTableDef; var Vals: TStrArray);
// M10: GENERATED ALWAYS AS (...) STORED kolonlarini sirayla hesaplar.
// Kolonlar tanim sirasinda islenir; bir generated kolon yalnizca KENDINDEN
// ONCEKI kolonlara bagimli olmalidir (aksi halde bos deger gorur).
var
  i: Integer;
  v: string;
  ct: Byte;
begin
  for i := 0 to High(T.Cols) do
    if T.Cols[i].Generated then
    begin
      if T.Cols[i].GenExpr = '' then
        raise EVDbException.Create(ecSchemaCorrupt,
          'GENERATED ifadesi bos: ' + T.Cols[i].Name);
      if i < Length(Vals) then Vals[i] := '';
      if not VDbExprVal(T.Cols[i].GenExpr, Vals, T.Cols, v, ct) then
        raise EVDbException.CreateFmt(ecInvalidArgument,
          'GENERATED ifadesi degerlendirilemedi (%s): %s',
          [T.Cols[i].Name, T.Cols[i].GenExpr]);
      if i < Length(Vals) then
        Vals[i] := VDbNormValue(T.Cols[i].Ctype, v,
          T.Cols[i].Prec, T.Cols[i].Scale);
    end;
end;

procedure VDbCheckIdentityUnchanged(const T: TTableDef;
  const OldVals, NewVals: TStrArray);
// M10: IDENTITY degeri UPDATE ile degistirilemez.
var
  i: Integer;
begin
  for i := 0 to High(T.Cols) do
    if (T.Cols[i].Identity <> 0) and (i <= High(OldVals)) and
       (i <= High(NewVals)) and (OldVals[i] <> NewVals[i]) then
      raise EVDbException.CreateFmt(ecInvalidArgument,
        'IDENTITY kolonu guncellenemez: %s.%s',
        [T.Name, T.Cols[i].Name]);
end;

function VDbIdxJoin(const Vals: TStrArray; const Cols: TIntArray): string;
// Satir degerlerinden indeks anahtari olusturur.
// F2-15: Birden fazla kolon varsa UZUNLUK-ONEKI kodlama kullanilir
// ("3:abc2:xy"). Boylece deger icindeki #1 (BLOB) belirsizlik yaratmaz.
// TEK kolonlu indeksler ham deger olarak kalir: hem hizli yol hem de
// NParts<=1 karsilastirmasi (VDbIdxCmp) degismemek icin.
var
  i, cnt: Integer;
begin
  cnt := 0;
  for i := 0 to High(Cols) do
    if (Cols[i] >= 0) and (Cols[i] < Length(Vals)) then Inc(cnt);
  Result := '';
  if cnt <= 1 then
  begin
    for i := 0 to High(Cols) do
      if (Cols[i] >= 0) and (Cols[i] < Length(Vals)) then
      begin
        Result := Vals[Cols[i]];
        Break;
      end;
    Exit;
  end;
  for i := 0 to High(Cols) do
  begin
    if (Cols[i] < 0) or (Cols[i] >= Length(Vals)) then Continue;
    Result := Result + IntToStr(Length(Vals[Cols[i]])) + ':' + Vals[Cols[i]];
  end;
end;

function VDbIdxPartCmp(const A, B: string; Part: Integer; Ctype: Byte): Integer;
var
  as_, al, bs, bl: Integer;
begin
  VDbIdxPartBounds(A, Part, as_, al);
  VDbIdxPartBounds(B, Part, bs, bl);
  Result := VDbIdxCmpSlice(A, as_, al, B, bs, bl, Ctype);
end;

function VDbIdxMultiCmp(const A, B: string; const Ctypes: TByteArray): Integer;
// Iki birlestirilmis anahtari parca parca karsilastirir (sozluk sirasi)
var
  p: Integer;
begin
  for p := 0 to High(Ctypes) do
  begin
    Result := VDbIdxPartCmp(A, B, p, Ctypes[p]);
    if Result <> 0 then Exit;
  end;
  Result := 0;
end;

function VDbIdxCmpMulti(const A, B: string; Ctype: Byte; NParts: Integer): Integer;
// NParts = 1 ise dogrudan VDbIdxCmp (hizli yol).
// NParts > 1 ise parca parca karsilastirma (ilk farkli parca belirler).
var
  p: Integer;
  pa, pb: string;
begin
  if NParts <= 1 then Exit(VDbIdxCmp(A, B, Ctype));
  for p := 0 to NParts - 1 do
  begin
    pa := VDbIdxPartOf(A, p);
    pb := VDbIdxPartOf(B, p);
    Result := VDbIdxCmp(pa, pb, Ctype);   // ilk kolonun tipi
    if Result <> 0 then Exit;
  end;
  Result := 0;
end;

function IdxKeyLo(const E: TIdxEntries; Ctype: Byte; const Key: string): Integer;
// Key'e gore alt sinir (pk goz ardi)
var
  lo, hi, m: Integer;
  kInt, mInt: Int64;
begin
  lo := 0; hi := Length(E);
  // P-24: INTEGER ve BOOLEAN icin hedef Key tek sefer parse edilir
  if ((Ctype = VCT_INT) or (Ctype = VCT_BOOL)) and VDbParseInt(Key, kInt) then
  begin
    while lo < hi do
    begin
      m := (lo + hi) div 2;
      if (E[m].Key <> '') and VDbParseInt(E[m].Key, mInt) then
      begin
        if mInt < kInt then lo := m + 1 else hi := m;
      end
      else
      begin
        if VDbIdxCmp(E[m].Key, Key, Ctype) < 0 then lo := m + 1 else hi := m;
      end;
    end;
    Exit(lo);
  end;

  while lo < hi do
  begin
    m := (lo + hi) div 2;
    if VDbIdxCmp(E[m].Key, Key, Ctype) < 0 then
      lo := m + 1
    else
      hi := m;
  end;
  Result := lo;
end;

function IdxKeyHi(const E: TIdxEntries; Ctype: Byte; const Key: string): Integer;
// Key'e gore ust sinir (Key>X olan ilk konum)
var
  lo, hi, m: Integer;
  kInt, mInt: Int64;
begin
  lo := 0; hi := Length(E);
  // P-24: INTEGER ve BOOLEAN icin hedef Key tek sefer parse edilir
  if ((Ctype = VCT_INT) or (Ctype = VCT_BOOL)) and VDbParseInt(Key, kInt) then
  begin
    while lo < hi do
    begin
      m := (lo + hi) div 2;
      if (E[m].Key <> '') and VDbParseInt(E[m].Key, mInt) then
      begin
        if mInt <= kInt then lo := m + 1 else hi := m;
      end
      else
      begin
        if VDbIdxCmp(E[m].Key, Key, Ctype) <= 0 then lo := m + 1 else hi := m;
      end;
    end;
    Exit(lo);
  end;

  while lo < hi do
  begin
    m := (lo + hi) div 2;
    if VDbIdxCmp(E[m].Key, Key, Ctype) <= 0 then
      lo := m + 1
    else
      hi := m;
  end;
  Result := lo;
end;

function VDbIdxRange(const E: TIdxEntries; Ctype: Byte; const Op, Val: string;
  out Lo, Hi: Integer): Boolean;
var
  o: string;
begin
  Result := True;
  o := UpperCase(Op);
  if o = '=' then begin Lo := IdxKeyLo(E, Ctype, Val); Hi := IdxKeyHi(E, Ctype, Val); end
  else if o = '>' then begin Lo := IdxKeyHi(E, Ctype, Val); Hi := Length(E); end
  else if o = '>=' then begin Lo := IdxKeyLo(E, Ctype, Val); Hi := Length(E); end
  else if o = '<' then begin Lo := 0; Hi := IdxKeyLo(E, Ctype, Val); end
  else if o = '<=' then begin Lo := 0; Hi := IdxKeyHi(E, Ctype, Val); end
  else begin Lo := 0; Hi := 0; Result := False; end;
end;

function VDbIdxProbe1(const Val: string): string;
// TEK bir degeri, cok kolonlu indeks anahtarinin KODLANMIS bicimine cevirir
// ("3:abc"). VDbIdxRangeL bunu yapmazsa VDbIdxPartOf ham degeri de kodlu
// sanip ayirir: '10' -> "10" rakam sayilir, "10:" aranir, yoktur -> BOS
// doner. Bos ile karsilastirma '=' dilimini BOS BIRAKIR ve satirlar
// sessizce kaybolur.
begin
  Result := IntToStr(Length(Val)) + ':' + Val;
end;

function VDbTypeName(Ctype: Byte): string;
// 2026-10-04: sema sorgulari (DESCRIBE / SHOW CREATE TABLE).
begin
  case Ctype of
    VCT_INT:    Result := 'INTEGER';
    VCT_FLOAT:  Result := 'FLOAT';
    VCT_STR:    Result := 'TEXT';
    VCT_BOOL:   Result := 'BOOLEAN';
    VCT_BLOB:   Result := 'BLOB';
    // SKILL14: p/s yok, yalniz ad. Sema ciktisinda (p,s) icin
    // VDbColTypeName kullanilir.
    VCT_DECIMAL: Result := 'DECIMAL';
  else
    Result := 'TEXT';
  end;
end;

function VDbFkActionToStr(const A: string): string;
begin
  if A = VDB_FK_CASCADE then Result := 'CASCADE'
  else if A = VDB_FK_SETNULL then Result := 'SET NULL'
  else if A = VDB_FK_SETDEFAULT then Result := 'SET DEFAULT'
  else Result := 'RESTRICT';
end;

function VDbIdxRangeLK(const E: TIdxEntries; Ctype: Byte; const Op, EncodedKey: string;
  NParts: Integer; out Lo, Hi: Integer): Boolean;
// VDbIdxRangeL'nin KODLANMIS anahtar alan varyanti (cagiran zaten
// "len:v1len:v2..." biciminde bir anahtar verir; yeniden kodlanmaz).
// F2-23 UNIQUE denetimi bunu kullanir.
var
  lo2, hi2: Integer;
begin
  Result := True;
  if NParts <= 1 then Exit(VDbIdxRange(E, Ctype, Op, EncodedKey, Lo, Hi));
  if Op = '=' then
  begin
    lo2 := 0; hi2 := Length(E);
    while lo2 < hi2 do
    begin
      if VDbIdxPartCmp(E[(lo2 + hi2) div 2].Key, EncodedKey, 0, Ctype) < 0 then
        lo2 := (lo2 + hi2) div 2 + 1
      else
        hi2 := (lo2 + hi2) div 2;
    end;
    Lo := lo2;
    hi2 := Length(E);
    while lo2 < hi2 do
    begin
      if VDbIdxPartCmp(E[(lo2 + hi2) div 2].Key, EncodedKey, 0, Ctype) <= 0 then
        lo2 := (lo2 + hi2) div 2 + 1
      else
        hi2 := (lo2 + hi2) div 2;
    end;
    Hi := lo2;
  end
  else if Op = '>' then
  begin
    hi2 := Length(E); lo2 := 0;
    while lo2 < hi2 do
    begin
      if VDbIdxPartCmp(E[(lo2 + hi2) div 2].Key, EncodedKey, 0, Ctype) <= 0 then
        lo2 := (lo2 + hi2) div 2 + 1
      else
        hi2 := (lo2 + hi2) div 2;
    end;
    Lo := lo2; Hi := Length(E);
  end
  else if Op = '>=' then
  begin
    hi2 := Length(E); lo2 := 0;
    while lo2 < hi2 do
    begin
      if VDbIdxPartCmp(E[(lo2 + hi2) div 2].Key, EncodedKey, 0, Ctype) < 0 then
        lo2 := (lo2 + hi2) div 2 + 1
      else
        hi2 := (lo2 + hi2) div 2;
    end;
    Lo := lo2; Hi := Length(E);
  end
  else
    // '<', '<=', BETWEEN vb. icin ham degerli VDbIdxRangeL kullanilir.
    raise EVDbException.Create(ecUnsupported,
      'VDbIdxRangeLK: desteklenmeyen operator ' + Op);
end;

function VDbIdxRangeL(const E: TIdxEntries; Ctype: Byte; const Op, Val: string;
  NParts: Integer; out Lo, Hi: Integer): Boolean;
// COK KOLONLU indekslerde aralik YALNIZ ILK KOLONA gore hesaplanir
// (gercek RDBMS'lerin "leading column" kurali).
// NParts = 1 ise VDbIdxRange ile birebir aynidir.
//
// Val HAM bir degerdir (orn. '10'); VDbIdxPartOf kodlu anahtar bekledigi
// icin once VDbIdxProbe1 ile kodlanir. KODLU anahtar vermek icin
// VDbIdxRangeLK kullanilir.
var
  o: string;
  lo2, hi2: Integer;
  probe: string;
begin
  Result := True;
  if NParts <= 1 then Exit(VDbIdxRange(E, Ctype, Op, Val, Lo, Hi));
  o := UpperCase(Op);
  probe := VDbIdxProbe1(Val);   // ham deger -> kodlu 1-parca anahtar

  if o = '=' then
  begin
    // tum bilesik anahtarin basinda "Val" ilk parcasi olan bolum
    lo2 := 0; hi2 := Length(E);
    while lo2 < hi2 do
    begin
      if VDbIdxPartCmp(E[(lo2 + hi2) div 2].Key, probe, 0, Ctype) < 0 then
        lo2 := (lo2 + hi2) div 2 + 1
      else
        hi2 := (lo2 + hi2) div 2;
    end;
    Lo := lo2;
    hi2 := Length(E);
    while lo2 < hi2 do
    begin
      if VDbIdxPartCmp(E[(lo2 + hi2) div 2].Key, probe, 0, Ctype) <= 0 then
        lo2 := (lo2 + hi2) div 2 + 1
      else
        hi2 := (lo2 + hi2) div 2;
    end;
    Hi := lo2;
  end
  else if o = '>' then
  begin
    hi2 := Length(E); lo2 := 0;
    while lo2 < hi2 do
    begin
      if VDbIdxPartCmp(E[(lo2 + hi2) div 2].Key, probe, 0, Ctype) <= 0 then
        lo2 := (lo2 + hi2) div 2 + 1
      else
        hi2 := (lo2 + hi2) div 2;
    end;
    Lo := lo2; Hi := Length(E);
  end
  else if o = '>=' then
  begin
    hi2 := Length(E); lo2 := 0;
    while lo2 < hi2 do
    begin
      if VDbIdxPartCmp(E[(lo2 + hi2) div 2].Key, probe, 0, Ctype) < 0 then
        lo2 := (lo2 + hi2) div 2 + 1
      else
        hi2 := (lo2 + hi2) div 2;
    end;
    Lo := lo2; Hi := Length(E);
  end
  else if o = '<' then
  begin
    hi2 := Length(E); lo2 := 0;
    while lo2 < hi2 do
    begin
      if VDbIdxPartCmp(E[(lo2 + hi2) div 2].Key, probe, 0, Ctype) < 0 then
        lo2 := (lo2 + hi2) div 2 + 1
      else
        hi2 := (lo2 + hi2) div 2;
    end;
    Lo := 0; Hi := lo2;
  end
  else if o = '<=' then
  begin
    hi2 := Length(E); lo2 := 0;
    while lo2 < hi2 do
    begin
      if VDbIdxPartCmp(E[(lo2 + hi2) div 2].Key, probe, 0, Ctype) <= 0 then
        lo2 := (lo2 + hi2) div 2 + 1
      else
        hi2 := (lo2 + hi2) div 2;
    end;
    Lo := 0; Hi := lo2;
  end
  else begin Lo := 0; Hi := 0; Result := False; end;
end;

{ ================= H3: SKIPLIST INDEKS SARMALAYICISI ================= }

function TIdxSkipCmp.FullCompareRaw(const AKey, AValue, BKey, BValue: string): Integer;
begin
  if IsMulti then
    Result := VDbIdxMultiCmp(AKey, BKey, Ctypes)
  else
    Result := VDbIdxCmp(AKey, BKey, Ctype);
  if Result = 0 then
    Result := CompareStr(AValue, BValue);
end;

function TIdxSkipCmp.FullCompare(const A, B: TVDbSkipEntry): Integer;
begin
  Result := FullCompareRaw(A.Key, A.Value, B.Key, B.Value);
end;

function TIdxSkipCmp.LeadCompare(const AKey, BKey: string): Integer;
begin
  if IsMulti then
    Result := VDbIdxPartCmp(AKey, BKey, 0, Ctype)
  else
    Result := VDbIdxCmp(AKey, BKey, Ctype);
end;

function TIdxSkipCmp.ExactCompare(const AKey, BKey: string): Integer;
begin
  if IsMulti then
    Result := VDbIdxMultiCmp(AKey, BKey, Ctypes)
  else
    Result := VDbIdxCmp(AKey, BKey, Ctype);
end;

constructor TIdxSkip.Create(ACtype: Byte; const ACtypes: TByteArray);
begin
  inherited Create;
  Cmp := TIdxSkipCmp.Create;
  Cmp.Ctype := ACtype;
  Cmp.Ctypes := Copy(ACtypes, 0, Length(ACtypes));
  Cmp.IsMulti := Length(ACtypes) > 1;
  List := TVDbBTree.Create(Cmp.FullCompare, 96);
end;

destructor TIdxSkip.Destroy;
begin
  List.Free;
  Cmp.Free;
  inherited Destroy;
end;

procedure TIdxSkip.LoadFromEntries(const E: TIdxEntries);
var
  a: TVDbSkipEntryArray;
  i: Integer;
begin
  SetLength(a, Length(E));
  for i := 0 to High(E) do
  begin
    a[i].Key := E[i].Key;
    a[i].Value := E[i].Pk;
    a[i].Cov := E[i].Cov;
  end;
  List.LoadSorted(a);
end;

function TIdxSkip.Add(const Key, Pk, Cov: string): Boolean;
begin
  Result := List.Insert(Key, Pk, Cov);
end;

function TIdxSkip.Remove(const Key, Pk: string): Boolean;
begin
  Result := List.Delete(Key, Pk);
end;

function TIdxSkip.RemoveEntry(const Key, Pk: string;
  out E: TVDbSkipEntry): Boolean;
begin
  Result := List.DeleteEntry(Key, Pk, E);
end;

function TIdxSkip.CompareVal(const A, B: string): Integer;
begin
  Result := VDbIdxCmp(A, B, Cmp.Ctype);
end;

function TIdxSkip.RangeBounds(const LoVal, HiVal: string;
  HasLo, HasHi, LoInc, HiInc: Boolean; out Entries: TIdxEntries): Integer;
var
  a: TVDbSkipEntryArray;
  loKey, hiKey: string;
  i: Integer;
begin
  if not HasLo then LoInc := True;
  if not HasHi then HiInc := True;
  if Cmp.IsMulti then
  begin
    loKey := VDbIdxProbe1(LoVal);
    hiKey := VDbIdxProbe1(HiVal);
  end
  else
  begin
    loKey := LoVal;
    hiKey := HiVal;
  end;
  Result := List.CollectRange(loKey, hiKey, HasLo, HasHi, LoInc, HiInc,
    Cmp.LeadCompare, a);
  SetLength(Entries, Result);
  for i := 0 to Result - 1 do
  begin
    Entries[i].Key := a[i].Key;
    Entries[i].Pk := a[i].Value;
    Entries[i].Cov := a[i].Cov;
  end;
end;

function TIdxSkip.CollectRangeVisit(const LoVal, HiVal: string;
  HasLo, HasHi, LoInc, HiInc: Boolean; Data: Pointer;
  Visit: TVDbSkipVisitFunc): Integer;
var
  loKey, hiKey: string;
begin
  if not HasLo then LoInc := True;
  if not HasHi then HiInc := True;
  if Cmp.IsMulti then
  begin
    loKey := VDbIdxProbe1(LoVal);
    hiKey := VDbIdxProbe1(HiVal);
  end
  else
  begin
    loKey := LoVal;
    hiKey := HiVal;
  end;
  Result := List.CollectRangeVisit(loKey, hiKey, HasLo, HasHi, LoInc, HiInc,
    Cmp.LeadCompare, Data, Visit);
end;

function TIdxSkip.CountBounds(const LoVal, HiVal: string;
  HasLo, HasHi, LoInc, HiInc: Boolean): Int64;
var
  loKey, hiKey: string;
begin
  if not HasLo then LoInc := True;
  if not HasHi then HiInc := True;
  if Cmp.IsMulti then
  begin
    loKey := VDbIdxProbe1(LoVal);
    hiKey := VDbIdxProbe1(HiVal);
  end
  else
  begin
    loKey := LoVal;
    hiKey := HiVal;
  end;
  Result := List.CountRange(loKey, hiKey, HasLo, HasHi, LoInc, HiInc,
    Cmp.LeadCompare);
end;

function TIdxSkip.RangeByOp(const Op, Val: string;
  out Entries: TIdxEntries): Integer;
var
  o: string;
begin
  o := UpperCase(Op);
  if o = '=' then
    Result := RangeBounds(Val, Val, True, True, True, True, Entries)
  else if o = '>' then
    Result := RangeBounds(Val, '', True, False, False, True, Entries)
  else if o = '>=' then
    Result := RangeBounds(Val, '', True, False, True, True, Entries)
  else if o = '<' then
    Result := RangeBounds('', Val, False, True, True, False, Entries)
  else if o = '<=' then
    Result := RangeBounds('', Val, False, True, True, True, Entries)
  else
  begin
    SetLength(Entries, 0);
    Result := 0;
  end;
end;

function TIdxSkip.CountByOp(const Op, Val: string): Int64;
var
  o: string;
begin
  o := UpperCase(Op);
  if o = '=' then
    Result := CountBounds(Val, Val, True, True, True, True)
  else if o = '>' then
    Result := CountBounds(Val, '', True, False, False, True)
  else if o = '>=' then
    Result := CountBounds(Val, '', True, False, True, True)
  else if o = '<' then
    Result := CountBounds('', Val, False, True, True, False)
  else if o = '<=' then
    Result := CountBounds('', Val, False, True, True, True)
  else
    Result := 0;
end;

function TIdxSkip.RangeExact(const Key: string; ExactString: Boolean;
  out Entries: TIdxEntries): Integer;
var
  a: TVDbSkipEntryArray;
  i, n: Integer;
begin
  n := List.CollectRange(Key, Key, True, True, True, True,
    Cmp.ExactCompare, a);
  SetLength(Entries, n);
  Result := 0;
  for i := 0 to n - 1 do
  begin
    if ExactString and (a[i].Key <> Key) then Continue;
    Entries[Result].Key := a[i].Key;
    Entries[Result].Pk := a[i].Value;
    Entries[Result].Cov := a[i].Cov;
    Inc(Result);
  end;
  SetLength(Entries, Result);
end;

function TIdxSkip.CountExact(const Key: string; ExactString: Boolean): Int64;
var
  a: TVDbSkipEntryArray;
  i: Integer;
begin
  Result := 0;
  if not ExactString then
    Exit(List.CountRange(Key, Key, True, True, True, True, Cmp.ExactCompare));
  List.CollectRange(Key, Key, True, True, True, True, Cmp.ExactCompare, a);
  for i := 0 to High(a) do
    if a[i].Key = Key then Inc(Result);
end;

{ ================= H3: KAYNAK (SKIPLIST / DISK / DIZI) YARDIMCILARI ================= }

// SKILL12: disk agaci icin sinir kodlamasi, TIdxSkip.RangeBounds ile BIT BIT
// ayni olmali. Cok parcali (bilesik) indekste sinir degerleri
// IntToStr(Length)+':'+Val bicimine cevrilir (VDbIdxProbe1) - aksi halde
// onek karsilastirmasi yanlis aralik verir.
procedure IdxDiskBounds(const S: TIdxSource; const LoVal, HiVal: string;
  var HasLo, HasHi, LoInc, HiInc: Boolean; out LoKey, HiKey: string);
begin
  if not HasLo then LoInc := True;
  if not HasHi then HiInc := True;
  if S.NParts > 1 then
  begin
    LoKey := VDbIdxProbe1(LoVal);
    HiKey := VDbIdxProbe1(HiVal);
  end
  else
  begin
    LoKey := LoVal;
    HiKey := HiVal;
  end;
end;

// SKILL12: disk agaci okumalari TUTUCU kilidi altinda yapilir. Ayni agaca
// buharinda bekleyen islem uygulanirken (FlushIdxPending) veya commit
// sirasinda okuma yapilirsa sayfa tamponlari yeniden ayrilabilir; kilit
// olmadan bu bellek bozulmasidir.
procedure IdxDiskEnter(const S: TIdxSource);
begin
  if S.Holder <> nil then
    S.Holder.Lock.Enter;
end;

procedure IdxDiskLeave(const S: TIdxSource);
begin
  if S.Holder <> nil then
    S.Holder.Lock.Leave;
end;

function IdxSourceCountAll(const S: TIdxSource): Int64;
begin
  if S.Skip <> nil then
    Result := S.Skip.List.Count
  else if S.Disk <> nil then
  begin
    IdxDiskEnter(S);
    try
      Result := S.Disk.Count;
    finally
      IdxDiskLeave(S);
    end;
  end
  else
    Result := Length(S.Arr);
end;

function IdxSourceCompareVal(const S: TIdxSource;
  const A, B: string): Integer;
begin
  Result := VDbIdxCmp(A, B, S.Ctype);
end;

function IdxSourceRangeBounds(const S: TIdxSource; const LoVal, HiVal: string;
  HasLo, HasHi, LoInc, HiInc: Boolean; out Entries: TIdxEntries): Integer;
var
  l2, h2, lo, hi: Integer;
  op, lk, hk: string;
  de: TVDbDixEntries;
begin
  if S.Skip <> nil then
    Exit(S.Skip.RangeBounds(LoVal, HiVal, HasLo, HasHi, LoInc, HiInc, Entries));
  if S.Disk <> nil then
  begin
    IdxDiskBounds(S, LoVal, HiVal, HasLo, HasHi, LoInc, HiInc, lk, hk);
    IdxDiskEnter(S);
    try
      Result := S.Disk.CollectRange(lk, hk, HasLo, HasHi, LoInc, HiInc, de);
    finally
      IdxDiskLeave(S);
    end;
    SetLength(Entries, Result);
    for l2 := 0 to Result - 1 do
    begin
      Entries[l2].Key := de[l2].Key;
      Entries[l2].Pk := de[l2].Val;
      Entries[l2].Cov := de[l2].Cov;
    end;
    Exit;
  end;
  SetLength(Entries, 0);
  Result := 0;
  if Length(S.Arr) = 0 then Exit;
  lo := 0;
  hi := Length(S.Arr);
  if HasLo then
  begin
    if LoInc then op := '>=' else op := '>';
    if not VDbIdxRangeL(S.Arr, S.Ctype, op, LoVal, S.NParts, l2, h2) then Exit;
    if l2 > lo then lo := l2;
  end;
  if HasHi then
  begin
    if HiInc then op := '<=' else op := '<';
    if not VDbIdxRangeL(S.Arr, S.Ctype, op, HiVal, S.NParts, l2, h2) then Exit;
    if h2 < hi then hi := h2;
  end;
  if hi <= lo then Exit;
  SetLength(Entries, hi - lo);
  for l2 := lo to hi - 1 do
    Entries[l2 - lo] := S.Arr[l2];
  Result := hi - lo;
end;

function IdxSourceCountBounds(const S: TIdxSource; const LoVal, HiVal: string;
  HasLo, HasHi, LoInc, HiInc: Boolean): Int64;
var
  e: TIdxEntries;
  lk, hk: string;
begin
  if S.Skip <> nil then
    Exit(S.Skip.CountBounds(LoVal, HiVal, HasLo, HasHi, LoInc, HiInc));
  if S.Disk <> nil then
  begin
    IdxDiskBounds(S, LoVal, HiVal, HasLo, HasHi, LoInc, HiInc, lk, hk);
    IdxDiskEnter(S);
    try
      Exit(S.Disk.CountRange(lk, hk, HasLo, HasHi, LoInc, HiInc));
    finally
      IdxDiskLeave(S);
    end;
  end;
  IdxSourceRangeBounds(S, LoVal, HiVal, HasLo, HasHi, LoInc, HiInc, e);
  Result := Length(e);
end;

function IdxSourceRange(const S: TIdxSource; const Op, Val: string;
  out Entries: TIdxEntries): Integer;
var
  o: string;
begin
  o := UpperCase(Op);
  if o = '=' then
    Result := IdxSourceRangeBounds(S, Val, Val, True, True, True, True, Entries)
  else if o = '>' then
    Result := IdxSourceRangeBounds(S, Val, '', True, False, False, True, Entries)
  else if o = '>=' then
    Result := IdxSourceRangeBounds(S, Val, '', True, False, True, True, Entries)
  else if o = '<' then
    Result := IdxSourceRangeBounds(S, '', Val, False, True, True, False, Entries)
  else if o = '<=' then
    Result := IdxSourceRangeBounds(S, '', Val, False, True, True, True, Entries)
  else
  begin
    SetLength(Entries, 0);
    Result := 0;
  end;
end;

function IdxSourceCount(const S: TIdxSource; const Op, Val: string): Int64;
var
  o: string;
begin
  o := UpperCase(Op);
  if o = '=' then
    Result := IdxSourceCountBounds(S, Val, Val, True, True, True, True)
  else if o = '>' then
    Result := IdxSourceCountBounds(S, Val, '', True, False, False, True)
  else if o = '>=' then
    Result := IdxSourceCountBounds(S, Val, '', True, False, True, True)
  else if o = '<' then
    Result := IdxSourceCountBounds(S, '', Val, False, True, True, False)
  else if o = '<=' then
    Result := IdxSourceCountBounds(S, '', Val, False, True, True, True)
  else
    Result := 0;
end;

function IdxSourceRangeExact(const S: TIdxSource; const Key: string;
  ExactString: Boolean; out Entries: TIdxEntries): Integer;
var
  l2, h2, i: Integer;
  de: TVDbDixEntries;
begin
  if S.Skip <> nil then
    Exit(S.Skip.RangeExact(Key, ExactString, Entries));
  if S.Disk <> nil then
  begin
    // SKILL12: disk agacinda tam anahtar esitligi. Seek tam anahtarla
    // yapildigi icin ilk kayit >= Key'tir; durma kosulu LeadCompare'dir,
    // bu yuzden ayni anahtarin farkli pk'larini da kapsar.
    IdxDiskEnter(S);
    try
      h2 := S.Disk.CollectRange(Key, Key, True, True, True, True, de);
    finally
      IdxDiskLeave(S);
    end;
    SetLength(Entries, h2);
    Result := 0;
    for i := 0 to h2 - 1 do
    begin
      if ExactString and (de[i].Key <> Key) then Continue;
      Entries[Result].Key := de[i].Key;
      Entries[Result].Pk := de[i].Val;
      Entries[Result].Cov := de[i].Cov;
      Inc(Result);
    end;
    SetLength(Entries, Result);
    Exit;
  end;
  SetLength(Entries, 0);
  Result := 0;
  if S.NParts > 1 then
  begin
    if not VDbIdxRangeLK(S.Arr, S.Ctype, '=', Key, S.NParts, l2, h2) then Exit;
  end
  else
  begin
    if not VDbIdxRange(S.Arr, S.Ctype, '=', Key, l2, h2) then Exit;
  end;
  SetLength(Entries, h2 - l2);
  for i := l2 to h2 - 1 do
  begin
    if ExactString and (S.Arr[i].Key <> Key) then Continue;
    Entries[Result] := S.Arr[i];
    Inc(Result);
  end;
  SetLength(Entries, Result);
end;

function IdxSourceCountExact(const S: TIdxSource; const Key: string;
  ExactString: Boolean): Int64;
var
  e: TIdxEntries;
  de: TVDbDixEntries;
  i, n: Integer;
begin
  if S.Skip <> nil then
    Exit(S.Skip.CountExact(Key, ExactString));
  if S.Disk <> nil then
  begin
    if not ExactString then
    begin
      IdxDiskEnter(S);
      try
        Exit(S.Disk.CountRange(Key, Key, True, True, True, True));
      finally
        IdxDiskLeave(S);
      end;
    end;
    IdxDiskEnter(S);
    try
      n := S.Disk.CollectRange(Key, Key, True, True, True, True, de);
    finally
      IdxDiskLeave(S);
    end;
    Result := 0;
    for i := 0 to n - 1 do
      if de[i].Key = Key then Inc(Result);
    Exit;
  end;
  IdxSourceRangeExact(S, Key, ExactString, e);
  Result := Length(e);
end;



// ---- row encode/decode ----

procedure WriteU16(var B: TBytes; var P: Integer; V: Word);
begin
  if Length(B) < P + 2 then SetLength(B, P + 64);
  B[P] := Byte(V); B[P + 1] := Byte(V shr 8); Inc(P, 2);
end;

procedure WriteI32(var B: TBytes; var P: Integer; V: LongInt);
begin
  if Length(B) < P + 4 then SetLength(B, P + 64);
  Move(V, B[P], 4); Inc(P, 4);
end;

procedure WriteBytes(var B: TBytes; var P: Integer; const D: TBytes);
begin
  if Length(D) = 0 then Exit;
  if Length(B) < P + Length(D) then SetLength(B, P + Length(D) + 64);
  Move(D[0], B[P], Length(D)); Inc(P, Length(D));
end;

{ ---------------------------------------------------------------- v3.11
  SATIR GOVDESI v2 (varint). Gerekce: eski govdede her kolonun uzunlugu
  sabit 4 bayt ve pk/kolon sayisi 2 bayt yaziliyordu; 5 kolonlu bir satirda
  yalnizca uzunluk alanlari 22 bayt tutuyordu (satir govdesinin ~%30'u).

  Bicim:
    v1: [u16 tableId][u16 pkLen][pk][u16 colCount] + her kolon:
        [u8 ctype][i32 vlen][payload]      (vlen = -1 => NULL)
    v2: [u16 $FFFF][u16 tableId][varint pkLen][pk][varint colCount] + her
        kolon: [u8 ctype][varint lenCode][payload]   (lenCode = 0 => NULL,
        aksi halde lenCode = payload uzunlugu + 1)

  AYIRT EDICI: govdenin ilk iki bayti $FFFF ise v2'dir. $FFFF bir TABLO
  KIMLIGI OLAMAZ (CreateTable `FNextId >= $FFFF`, CreateMaterializedView
  `>= $FFFE` reddeder; sema yuklemede de acik hata), bu yuzden eski bir
  satirin yanlislikla v2 sanilmasi MUMKUN DEGIL.

  v3.13 (dosya surumu 5) - PK TEKRARI KALDIRILDI. PK hem govde basliginda
  hem de (satir ici PK taniminda) kolon degerinde yaziliyordu; olcum
  (tmp64/rowbytes, 3000 satir) pk baytlarinin satirin **%17-32'si**
  oldugunu gosterdi. Yeni bicim pk'yi bir kez yazar:

    [u16 $FFFF][u16 tid][varint pkLen] ...
       pkLen = 0  -> pk satirda YOK; hemen bir varint gelir:
                     v = 0  => pk bos string
                     v >= 1 => pk = (v-1). kolonun degeri
       pkLen > 0  -> pkLen bayt pk (eski davranis, aynen korunur)

  `pkLen = 0` eski dosyalarda GORULMEZ: bos PK reddedilir ("PK bos
  olamaz"), PK'siz tabloda uretilmis anahtar yazilir (olculdu: pkLen=2).
  Bu yuzden bicim ayirt edicidir ve eski dosyalar aynen okunur. Yeni
  satirlar yalnizca pk kolonunun KANONIK metni pk ile birebir ayniysa
  bu yolu kullanir; aksi halde pk satir ici yazilir (kayip riski yok).
  Eski ikili v5 dosyayi surum denetiminde reddeder.

  DOSYA SURUMU (VDB_FILE_VER) 3 -> 4 YUKSELDI. Ayni dosyada eski (v1) ve
  yeni (v2) satirlar bir arada bulunabilir: eski satirlar oldugu gibi
  okunur, guncellenince v2 yazilir. Surum yukseltmesinin tek amaci ESKI
  IKLININ dosyayi acmayi REDDETMESIDIR; eski ikili v2 govdeyi v1 sanip
  sessizce yanlis veri uretirdi. Surum 3 dosyalar acilir ve ilk yazilabilir
  acilista baslik 4'e yukseltilir. Veri kaybi riski yoktur.
  Maliyet: satir basina 2 bayt fazla baslik, buna karsilik her kolonda
  3 bayt ve pk/kolon sayisinda 1'er bayt kazanc. }

const
  VDB_ROW_EXT = Word($FFFF);
  { v3.13: govdede pk yok; pk bir kolonun degerinden uretilir. }
  VDB_ROW_PK_EMPTY = -100;

function VdbVarUGet(B: PByte; Len: Integer; var P: Integer;
  out U: LongWord): Boolean; inline;
{ Isaretsiz LEB128; en fazla 5 bayt (32 bit). }
var
  sh: Integer;
  by: Byte;
begin
  Result := False;
  U := 0;
  sh := 0;
  while (P < Len) and (sh <= 28) do
  begin
    by := B[P]; Inc(P);
    U := U or (LongWord(by and $7F) shl sh);
    if (by and $80) = 0 then Exit(True);
    Inc(sh, 7);
  end;
end;

type
  TVdbRowHdr = record
    Ext: Boolean;
    TableId: Word;
    PkOff, PkLen: Integer;
    PkFromCol: Integer;   // -1 = pk satir ici, >=0 = kolon indeksi,
                          // VDB_ROW_PK_EMPTY = bos pk (v3.13)
    ColOff, ColCount: Integer;
  end;

function VdbRowHdrOf(B: PByte; Len: Integer; out H: TVdbRowHdr): Boolean;
var
  p: Integer;
  w: Word;
  u: LongWord;
begin
  Result := False;
  H.PkFromCol := -1;
  if (B = nil) or (Len < 2) then Exit;
  p := 0;
  w := B[0] or (Word(B[1]) shl 8);
  Inc(p, 2);
  H.Ext := (w = VDB_ROW_EXT);
  if H.Ext then
  begin
    { v3.13: govdeye tablo kimligi YERINE yeni bicim isareti konmadi;
      $FFFE gecerli bir tablo kimligi olabildigi icin (CreateTable
      `>= $FFFF` reddeder) o yol guvenli degildi. Ayirt edici pkLen=0. }
    if p + 2 > Len then Exit;
    H.TableId := B[p] or (Word(B[p + 1]) shl 8);
    Inc(p, 2);
    if not VdbVarUGet(B, Len, p, u) then Exit;
    H.PkLen := Integer(u);
  end
  else
  begin
    H.TableId := w;
    if p + 2 > Len then Exit;   // kisa/bozuk govde: tasma okuma yok
    H.PkLen := B[p] or (Word(B[p + 1]) shl 8);
    Inc(p, 2);
  end;
  if H.PkLen < 0 then Exit;
  if H.Ext and (H.PkLen = 0) then
  begin
    { v3.13: pk satirda yok. v=0 -> bos pk; v>=1 -> (v-1). kolon. }
    if not VdbVarUGet(B, Len, p, u) then Exit;
    if u = 0 then H.PkFromCol := VDB_ROW_PK_EMPTY
    else H.PkFromCol := Integer(u) - 1;
    H.PkOff := p;
    H.PkLen := 0;
  end
  else
  begin
    if p + H.PkLen > Len then Exit;
    H.PkOff := p;
    Inc(p, H.PkLen);
  end;
  if H.Ext then
  begin
    if not VdbVarUGet(B, Len, p, u) then Exit;
    H.ColCount := Integer(u);
  end
  else
  begin
    if p + 2 > Len then Exit;
    H.ColCount := B[p] or (Word(B[p + 1]) shl 8);
    Inc(p, 2);
  end;
  H.ColOff := p;
  Result := True;
end;

function VdbRowColLen(B: PByte; Len: Integer; var P: Integer; Ext: Boolean;
  out Vl: LongInt): Boolean; inline;
{ KOLON UZUNLUGU. cikis: -1 = NULL, aksi halde yuk uzunlugu. }
var
  u: LongWord;
begin
  if Ext then
  begin
    Result := VdbVarUGet(B, Len, P, u);
    if not Result then Exit;
    if u = 0 then Vl := -1
    else Vl := LongInt(u - 1);
  end
  else
  begin
    Result := P + 4 <= Len;
    if Result then begin Move(B[P], Vl, 4); Inc(P, 4); end;
  end;
end;

function VdbIntToDecBuf(V: Int64; var Buf: array of AnsiChar): Integer;
{ v3.13: INT pk'nin kanonik ondalik metnini TAHSISSIZ yazar (KeyHash hizli
  yolu satir basina string ayirmasin). Negatif ve MinInt64 dogru.
  Yer yetersizse 0 doner.
  P-101: iki basamakli lookup tablosu — her iterasyonda 2 basamak, yari
  sayida bolme islemi.
  P-106: i386'ta 64-bit bolme kitaplik cagrisidir (~50-80 ns); 32-bit
  bolme tek DIV komutudur. Deger LongWord'e sigiyorsa 32-bit yol. }
const
  D2: array[0..99] of packed array[0..1] of AnsiChar = (
    '00', '01', '02', '03', '04', '05', '06', '07', '08', '09',
    '10', '11', '12', '13', '14', '15', '16', '17', '18', '19',
    '20', '21', '22', '23', '24', '25', '26', '27', '28', '29',
    '30', '31', '32', '33', '34', '35', '36', '37', '38', '39',
    '40', '41', '42', '43', '44', '45', '46', '47', '48', '49',
    '50', '51', '52', '53', '54', '55', '56', '57', '58', '59',
    '60', '61', '62', '63', '64', '65', '66', '67', '68', '69',
    '70', '71', '72', '73', '74', '75', '76', '77', '78', '79',
    '80', '81', '82', '83', '84', '85', '86', '87', '88', '89',
    '90', '91', '92', '93', '94', '95', '96', '97', '98', '99'
  );
var
  i, n: Integer;
  neg: Boolean;
  u: QWord;
  u32: LongWord;
  r: Integer;
begin
  Result := 0;
  neg := V < 0;
  if neg then u := QWord(-(V + 1)) + 1 else u := QWord(V);
  i := High(Buf);
  n := 0;
  if u <= $FFFFFFFF then
  begin
    { P-106: 32-bit bolme yolu — tek DIV komutu. }
    u32 := LongWord(u);
    while u32 >= 100 do
    begin
      if i < 1 then Exit;
      r := u32 mod 100;
      u32 := u32 div 100;
      Buf[i] := D2[r][1];      // birler
      Buf[i - 1] := D2[r][0];  // onlar
      Dec(i, 2);
      Inc(n, 2);
    end;
    if u32 >= 10 then
    begin
      if i < 1 then Exit;
      Buf[i] := D2[u32][1];
      Buf[i - 1] := D2[u32][0];
      Dec(i, 2);
      Inc(n, 2);
    end
    else
    begin
      if i < 0 then Exit;
      Buf[i] := AnsiChar(Ord('0') + Integer(u32));
      Dec(i);
      Inc(n);
    end;
  end
  else
  begin
    while u >= 100 do
    begin
      if i < 1 then Exit;
      r := u mod 100;
      u := u div 100;
      Buf[i] := D2[r][1];      // birler
      Buf[i - 1] := D2[r][0];  // onlar
      Dec(i, 2);
      Inc(n, 2);
    end;
    if u >= 10 then
    begin
      if i < 1 then Exit;
      Buf[i] := D2[u][1];
      Buf[i - 1] := D2[u][0];
      Dec(i, 2);
      Inc(n, 2);
    end
    else
    begin
      if i < 0 then Exit;
      Buf[i] := AnsiChar(Ord('0') + Integer(u));
      Dec(i);
      Inc(n);
    end;
  end;
  if neg then
  begin
    if i < 0 then Exit;
    Buf[i] := '-';
    Inc(n);
    Dec(i);
  end;
  if n > 0 then Move(Buf[i + 1], Buf[0], n);
  Result := n;
end;

// P-117: hizalama Move'u olmayan varyant — baslangic pozisyonu out parametre.
function VdbIntToDecBufOff(V: Int64; var Buf: array of AnsiChar;
  out Start: Integer): Integer;
const
  D2: array[0..99] of packed array[0..1] of AnsiChar = (
    '00', '01', '02', '03', '04', '05', '06', '07', '08', '09',
    '10', '11', '12', '13', '14', '15', '16', '17', '18', '19',
    '20', '21', '22', '23', '24', '25', '26', '27', '28', '29',
    '30', '31', '32', '33', '34', '35', '36', '37', '38', '39',
    '40', '41', '42', '43', '44', '45', '46', '47', '48', '49',
    '50', '51', '52', '53', '54', '55', '56', '57', '58', '59',
    '60', '61', '62', '63', '64', '65', '66', '67', '68', '69',
    '70', '71', '72', '73', '74', '75', '76', '77', '78', '79',
    '80', '81', '82', '83', '84', '85', '86', '87', '88', '89',
    '90', '91', '92', '93', '94', '95', '96', '97', '98', '99'
  );
var
  i, n: Integer;
  neg: Boolean;
  u: QWord;
  u32: LongWord;
  r: Integer;
begin
  Result := 0;
  Start := 0;
  neg := V < 0;
  if neg then u := QWord(-(V + 1)) + 1 else u := QWord(V);
  i := High(Buf);
  n := 0;
  if u <= $FFFFFFFF then
  begin
    u32 := LongWord(u);
    while u32 >= 100 do
    begin
      if i < 1 then Exit;
      r := u32 mod 100;
      u32 := u32 div 100;
      Buf[i] := D2[r][1];
      Buf[i - 1] := D2[r][0];
      Dec(i, 2);
      Inc(n, 2);
    end;
    if u32 >= 10 then
    begin
      if i < 1 then Exit;
      Buf[i] := D2[u32][1];
      Buf[i - 1] := D2[u32][0];
      Dec(i, 2);
      Inc(n, 2);
    end
    else
    begin
      if i < 0 then Exit;
      Buf[i] := AnsiChar(Ord('0') + Integer(u32));
      Dec(i);
      Inc(n);
    end;
  end
  else
  begin
    while u >= 100 do
    begin
      if i < 1 then Exit;
      r := u mod 100;
      u := u div 100;
      Buf[i] := D2[r][1];
      Buf[i - 1] := D2[r][0];
      Dec(i, 2);
      Inc(n, 2);
    end;
    if u >= 10 then
    begin
      if i < 1 then Exit;
      Buf[i] := D2[u][1];
      Buf[i - 1] := D2[u][0];
      Dec(i, 2);
      Inc(n, 2);
    end
    else
    begin
      if i < 0 then Exit;
      Buf[i] := AnsiChar(Ord('0') + Integer(u));
      Dec(i);
      Inc(n);
    end;
  end;
  if neg then
  begin
    if i < 0 then Exit;
    Buf[i] := '-';
    Inc(n);
    Dec(i);
  end;
  // Hizalama YOK — Start pozisyonu doner, cagrici dogrudan kopyalar.
  Start := i + 1;
  Result := n;
end;

function VdbRowPkOf(B: PByte; Len: Integer; const H: TVdbRowHdr;
  out Pk: string): Boolean;
{ v3.13: satirdan pk metnini uretir. PK govdede satir ici ise oradan;
  degilse ilgili kolonun KANONIK metninden (kodlayici bunu birebir
  dogruladigi icin kayipsiz). Kolon tipi satirin kendi ctype baytindan
  okunur, sema gerekmez. }
var
  p, i, j: Integer;
  vl: LongInt;
  ct: Byte;
  iv: Int64;
  fv: Double;
  rs: RawByteString;
begin
  Result := False;
  Pk := '';
  if H.PkFromCol = VDB_ROW_PK_EMPTY then Exit(True);
  if H.PkFromCol < 0 then
  begin
    if (H.PkLen < 0) or (H.PkOff < 0) or (H.PkOff + H.PkLen > Len) then Exit;
    if H.PkLen = 0 then Exit(True);
    SetString(rs, PAnsiChar(NativeUInt(B) + NativeUInt(H.PkOff)), H.PkLen);
    Pk := UTF8Decode(rs);
    Exit(True);
  end;
  j := H.PkFromCol;
  if (j < 0) or (j >= H.ColCount) then Exit;
  p := H.ColOff;
  for i := 0 to j do
  begin
    if p >= Len then Exit;
    ct := B[p]; Inc(p);
    if not VdbRowColLen(B, Len, p, H.Ext, vl) then Exit;
    if vl = -1 then
    begin
      if i = j then Exit(True);      // pk NULL olamaz: bos kabul
      Continue;                      // NULL: yuk yok
    end;
    if (vl < 0) or (p + vl > Len) then Exit;
    if i < j then
    begin
      Inc(p, vl);
      Continue;
    end;
    case ct of
      VCT_INT:
        begin
          if not VDbIntFromPayload(@B[p], vl, iv) then Exit;
          Pk := IntToStr(iv);
        end;
      VCT_FLOAT:
        begin
          if vl <> 8 then Exit;
          Move(B[p], fv, 8);
          Pk := VDbFloatToStr(fv);
        end;
      VCT_BOOL:
        Pk := BoolToStr(B[p] <> 0, True);
    else
      begin
        SetString(rs, PAnsiChar(NativeUInt(B) + NativeUInt(p)), vl);
        if ct = VCT_BLOB then Pk := string(rs)
        else Pk := UTF8Decode(rs);
      end;
    end;
    Exit(True);
  end;
end;

function VdbRowTableIdAt(B: PByte): Word;
{ Uzunluk BILINMEYEN baglamlar icin (ofset tabanli yardimcilar): isaret
  gorulduyse govde v2'dir ve en az 4 bayt baslik vardir. }
begin
  Result := B[0] or (Word(B[1]) shl 8);
  if Result = VDB_ROW_EXT then
    Result := B[2] or (Word(B[3]) shl 8);
end;

function EncodeRowInto(var b: TBytes; TableId: Word; const Pk: string;
  const T: TTableDef; const Vals: TStrArray;
  const Nulls: TNulArr = nil): Integer;
// P-17b (2026-10-16): WIRE FORMAT BIREBIR ayni (DecodeRow/PeekRawRow/CRC
// yeni durumu bilmiyor); tahsis baskisi azaltildi. ONCE: INT/FLOAT alan
// basina SetLength(sv,8), BOOL'da TBytes.Create, metin alaninda
// UTF8Encode+VDbS2B CIFT kopya -> satir basina ~10-13 dinamik dizi tahsisi.
// Simdi: tek buyuyen tampon; saf-ASCII metin (ezici cogunluk) kaynak
// diziden DOĞRUDAN tasinir — UTF8Encode cikisi bayt bayt ayni olurdu.
//
// P-65: b artik CAGIRANIN tamponudur (FEncBuf gibi yeniden kullanilan
// TBytes). Kapasite buyutulur ama HIC KUCULTULMEZ; donen deger yazilan
// bayt sayisidir (Length(b) kapasitedir). Boylece satir basina 1 alloc +
// 1 shrink gider. Cagiran degeri PutPtr ile (Data, DataLen) olarak yazar.
var
  p: Integer;
  i: Integer;
  sv: TBytes;
  raw, sealed: TBytes;
  iv: Int64;
  fv: Double;
  bv: Byte;
  u: QWord;           // P-33: satir ici PutIntCompact
  tmp: array[0..9] of Byte;
  n, j: Integer;
  hasNulls: Boolean;
  isNull: Boolean;

  { v3.71 / SKILL6 03: bu kolon NULL mu? Maske varsa YALNIZ maske
    belirler (sifir uzunluklu metin gercek deger olur); maske yoksa eski
    kural: bos deger NULL'dir.

    (2c) ISTISNA: tablo daha once gercek NULL tasidiysa (T.HasNulls) metin
    kolonlarinda '' artik GERCEK bos metindir. Gerekce: INSERT..SELECT,
    tetikleyici, MV, FOREIGN KEY CASCADE gibi maskesiz yollarin '' degerini
    NULL'a cevirmesi geri donusu olmayan bir anlam kaybi olurdu. Sayisal
    kolonlarda '' hala NULL'dir (orada bos metin diye bir deger yok). }
  function ColIsNull(AIdx: Integer): Boolean; inline;
  var
    isEmpty: Boolean;
  begin
    if hasNulls then
      Exit(Nulls[AIdx]);
    isEmpty := (AIdx >= Length(Vals)) or (Vals[AIdx] = '');
    if not isEmpty then
      Exit(False);
    if T.HasNulls and (AIdx < Length(T.Cols)) then
      Result := T.Cols[AIdx].Ctype <> VCT_STR
    else
      Result := True;
  end;

  procedure Grow(Need: Integer); inline;
  var n: Integer;
  begin
    if p + Need > Length(b) then
    begin
      n := Length(b);
      if n < 64 then n := 64;
      while p + Need > n do n := n * 2;
      SetLength(b, n);
    end;
  end;

  procedure PutU16(V: Word); inline;
  begin
    Grow(2);
    b[p] := Byte(V); b[p + 1] := Byte(V shr 8); Inc(p, 2);
  end;

  procedure PutI32(V: LongInt); inline;
  begin
    Grow(4);
    Move(V, b[p], 4); Inc(p, 4);
  end;

  procedure PutVarU(V: LongWord); inline;
  begin
    Grow(5);
    while V >= $80 do
    begin
      b[p] := Byte(V and $7F) or $80; Inc(p);
      V := V shr 7;
    end;
    b[p] := Byte(V); Inc(p);
  end;

  procedure PutLenCode(N: Integer); inline;
  { v3.11: 0 = NULL, aksi halde N + 1. }
  begin
    if N < 0 then PutVarU(0) else PutVarU(LongWord(N) + 1);
  end;

  { v3.2: INT kolonu zigzag LEB128. Kucuk degerler (0, 1, 42, 1000000)
    1-3 bayt tutar; eski bicimde her INT 4 (vlen) + 8 = 12 baytti.
    Varint 8 bayt veya daha uzun gerekiyorsa ESKI ham bicime (vlen=8)
    donulur: vlen=8 her zaman "ham little-endian Int64" demektir, boylece
    eski dosyalar hala okunur ve karisiklik olmaz. }
  procedure PutIntCompact(V: Int64); inline;
  var
    u: QWord;
    tmp: array[0..9] of Byte;
    n, j: Integer;
  begin
    { DIKKAT: Pascal'da `shr` MANTIKSAL kaydirir (isaret biti tasinmaz), bu
      yuzden `V shr 63` -1 degil 1 verir. Zigzag bu yuzden dallanarak
      kurulur: V<0 -> 2*|V|-1. Int64'in en kucuk degeri de tasmaz
      (-(V+1) <= 2^63-1). }
    if V < 0 then
      u := (QWord(-(V + 1)) shl 1) or 1
    else
      u := QWord(V) shl 1;
    n := 1;
    while n < 10 do
    begin
      if (u shr (7 * n)) = 0 then Break;
      Inc(n);
    end;
    if n >= 8 then
    begin
      PutLenCode(8); Grow(8); Move(V, b[p], 8); Inc(p, 8);
      Exit;
    end;
    PutLenCode(n);
    Grow(n);
    for j := 0 to n - 1 do
    begin
      tmp[j] := Byte(u and $7F);
      u := u shr 7;
    end;
    for j := 0 to n - 1 do
    begin
      if j < n - 1 then b[p] := tmp[j] or $80 else b[p] := tmp[j];
      Inc(p);
    end;
  end;

  function IsPureAscii(const S: string): Boolean; inline;
  var j: Integer;
  begin
    for j := 1 to Length(S) do
      if S[j] >= #128 then Exit(False);
    Result := True;
  end;

  procedure PutPkU8Len(N: Integer); inline;
  begin
    PutVarU(LongWord(N));
  end;

  procedure PutPkU8(const S: string); inline;
  // varint uzunluk + UTF-8 baytlar (pk).
  var sb: TBytes;
  begin
    if IsPureAscii(S) then
    begin
      PutPkU8Len(Length(S));
      Grow(Length(S));
      if Length(S) > 0 then Move(S[1], b[p], Length(S));
      Inc(p, Length(S));
    end
    else
    begin
      sb := VDbS2B(UTF8Encode(S));
      PutPkU8Len(Length(sb));
      Grow(Length(sb));
      if Length(sb) > 0 then Move(sb[0], b[p], Length(sb));
      Inc(p, Length(sb));
    end;
  end;

  { v3.13: PK alanini yazar. pk, pk kolonunun KANONIK metniyle birebir
    ayniysa govdeye YAZILMAZ; yalnizca kolon indeksi yazilir (1 tabanli,
    0 = bos pk). Aksi halde eski bicimde satir ici yazilir.
    Bu, pk'nin satirda iki kez durmasini onler (satirin %17-32'si). }
  procedure PutPkField(const S: string);
  var
    j, j2: Integer;
    canon: string;
    iv: Int64;
    fv: Double;
    bv: Byte;
  begin
    j := -1;
    if (T.PkIndex >= 0) and (T.PkIndex < Length(T.Cols)) and
       (T.PkIndex < Length(Vals)) and (Vals[T.PkIndex] <> '') then
    begin
      // Kolonun cozucunun uretecegi metin (kanonik) pk ile ayni mi?
      case T.Cols[T.PkIndex].Ctype of
        VCT_INT:
          begin
            { P-25: zaten kanonik IntToStr biciminde mi? (hizli yol)
              IntToStr(VDbParseInt(s)) = s ise parse+format atlaniyor.
              Kanonik bicim: '0' | -?[1-9][0-9]*  (IntToStr uretimi). }
            j2 := 1;
            if Vals[T.PkIndex][1] = '-' then
            begin
              if (Length(Vals[T.PkIndex]) < 2) or (Vals[T.PkIndex][2] = '0') then
                j2 := 0                        // '-', '-0', '-0x' → kanonik degil
              else
                j2 := 2;
            end
            else if Vals[T.PkIndex][1] = '0' then
              j2 := Ord(Length(Vals[T.PkIndex]) = 1); // '0' kanonik; '0x' degil
            if j2 > 0 then
            begin
              while (j2 <= Length(Vals[T.PkIndex])) and
                    (Vals[T.PkIndex][j2] >= '0') and (Vals[T.PkIndex][j2] <= '9') do
                Inc(j2);
              if j2 <= Length(Vals[T.PkIndex]) then
                j2 := 0;                       // rakam disi karakter
            end;
            if j2 > 0 then
              canon := Vals[T.PkIndex]         // zaten kanonik
            else if VDbParseInt(Vals[T.PkIndex], iv) then
              canon := IntToStr(iv)
            else
              canon := #1;                 // eslesmez
          end;
        VCT_FLOAT:
          begin
            if VDbParseFloat(Vals[T.PkIndex], fv) then
              canon := VDbFloatToStr(fv)
            else
              canon := #1;
          end;
        VCT_BOOL:
          begin
            if SameText(Trim(Vals[T.PkIndex]), 'true') or
               (Trim(Vals[T.PkIndex]) = '1') then bv := 1
            else bv := 0;
            canon := BoolToStr(bv <> 0, True);
          end;
      else
        canon := Vals[T.PkIndex];
      end;
      if canon = S then j := T.PkIndex;
    end;
    if j >= 0 then
    begin
      PutVarU(0);                      // pk satirda yok
      PutVarU(LongWord(j) + 1);        // pk = j. kolon
    end
    else if S = '' then
    begin
      PutVarU(0);
      PutVarU(0);                      // bos pk
    end
    else
      PutPkU8(S);
  end;

  procedure PutTextU8(const S: string); inline;
  // lenCode + UTF-8 baytlar (metin kolonu).
  var sb: TBytes;
  begin
    if IsPureAscii(S) then
    begin
      PutLenCode(Length(S));
      Grow(Length(S));
      if Length(S) > 0 then Move(S[1], b[p], Length(S));
      Inc(p, Length(S));
    end
    else
    begin
      sb := VDbS2B(UTF8Encode(S));
      PutLenCode(Length(sb));
      Grow(Length(sb));
      if Length(sb) > 0 then Move(sb[0], b[p], Length(sb));
      Inc(p, Length(sb));
    end;
  end;

var
  initCap: Integer;
begin
  { v3.71 / SKILL6 03: maske YALNIZ tam uzunluktaysa gecerlidir; kismi
    maske sessizce yanlis NULL uretmesin diye yok sayilir. }
  hasNulls := (Length(Nulls) > 0) and (Length(Nulls) >= Length(T.Cols));
  initCap := 16 + Length(Pk) * 2 + Length(T.Cols) * 16;
  if initCap < 64 then initCap := 64;
  // P-65: kapasiteyi koru — yalnizca yetmiyorsa buyut.
  if Length(b) < initCap then SetLength(b, initCap);
  p := 0;
  { v3.11: uzatilmis govde isareti + tablo kimligi. }
  PutU16(VDB_ROW_EXT);
  PutU16(TableId);
  PutPkField(Pk);
  PutVarU(LongWord(Length(T.Cols)));
  for i := 0 to High(T.Cols) do
  begin
    Grow(2);
    b[p] := T.Cols[i].Ctype; Inc(p);
    isNull := ColIsNull(i);
    { M6: sifreli kolon. Yalnizca metin/BLOB kolonlarina izin verilir;
      NULL deger sifrelenmez (sifir uzunluklu metin ARTIK gercek degerdir). }
    if T.Cols[i].Encrypted then
    begin
      if not isNull and (i < Length(Vals)) then
      begin
        if T.Cols[i].Ctype = VCT_BLOB then
          raw := VDbS2B(Vals[i])
        else
          raw := VDbS2B(UTF8Encode(Vals[i]));
        sealed := VDbColumnSeal(T.Cols[i].ColKeyId, TableId, i, raw);
        PutLenCode(Length(sealed));
        Grow(Length(sealed));
        if Length(sealed) > 0 then Move(sealed[0], b[p], Length(sealed));
        Inc(p, Length(sealed));
      end
      else
        PutLenCode(-1);
      Continue;
    end;
    case T.Cols[i].Ctype of
      VCT_INT:
        if not isNull and (i < Length(Vals)) and (Vals[i] <> '') then
        begin
          { P-33: dogrulama burada — VDbNormValue artik INT icin parse etmiyor. }
          if not VDbParseInt(Vals[i], iv) then
            raise EVDbException.Create(ecTypeMismatch, 'INTEGER degil: ' + Vals[i]);
          { P-33: PutIntCompact satir ici (n<8) — nested cagi overhead'i kalkar. }
          if iv < 0 then
            u := (QWord(-(iv + 1)) shl 1) or 1
          else
            u := QWord(iv) shl 1;
          n := 1;
          while n < 10 do
          begin
            if (u shr (7 * n)) = 0 then Break;
            Inc(n);
          end;
          if n >= 8 then
            PutIntCompact(iv)
          else
          begin
            Grow(n + 1);
            b[p] := Byte(n + 1); Inc(p);
            for j := 0 to n - 1 do
            begin
              tmp[j] := Byte(u and $7F);
              u := u shr 7;
            end;
            for j := 0 to n - 1 do
            begin
              if j < n - 1 then b[p] := tmp[j] or $80 else b[p] := tmp[j];
              Inc(p);
            end;
          end;
        end
        else begin b[p] := 0; Inc(p); end;
      VCT_FLOAT:
        if not isNull and (i < Length(Vals)) and (Vals[i] <> '') and
          VDbParseFloat(Vals[i], fv) then
        begin PutLenCode(8); Grow(8); Move(fv, b[p], 8); Inc(p, 8); end
        else PutLenCode(-1);
      VCT_BOOL:
        begin
          // NULL ise vlen = -1. Maske varsa NULL'u YALNIZ maske belirler.
          if isNull or (i >= Length(Vals)) or (Vals[i] = '') then
            PutLenCode(-1)
          else
          begin
            if SameText(Trim(Vals[i]), 'true') or (Trim(Vals[i]) = '1') then bv := 1
            else bv := 0;
            PutLenCode(1);
            Grow(1); b[p] := bv; Inc(p);
          end;
        end;
    else
      if not isNull and (i < Length(Vals)) then
      begin
        if T.Cols[i].Ctype = VCT_BLOB then
        begin
          sv := VDbS2B(Vals[i]);
          PutLenCode(Length(sv));
          Grow(Length(sv));
          if Length(sv) > 0 then Move(sv[0], b[p], Length(sv));
          Inc(p, Length(sv));
        end
        else
        begin
          { P-33: PutTextU8 satir ici (ASCII) — nested cagi overhead'i kalkar. }
          j := 1;
          while (j <= Length(Vals[i])) and (Vals[i][j] < #128) do Inc(j);
          if j > Length(Vals[i]) then
          begin
            n := Length(Vals[i]);
            Grow(n + 5);
            { P-39: n+1 >= 128 ise uzunluk varint'i 2+ bayt olur
              (PutLenCode ayni bicimi yazar). Eski satir ici kod yalnizca
              tek bayt yaziyordu; 127+ baytlik ASCII metinde devam bayti
              kayboluyor, DecodeRow XML baytlarini uzunluk saniyordu. }
            if n + 1 < 128 then
            begin
              b[p] := Byte(n + 1); Inc(p);
            end
            else
              PutLenCode(n);
            if n > 0 then Move(Vals[i][1], b[p], n);
            Inc(p, n);
          end
          else
            PutTextU8(Vals[i]);
        end;
      end
      else begin b[p] := 0; Inc(p); end;
    end;
  end;
  // P-65: shrink YOK — donen deger yazilan bayt sayisi. Cagiran
  // PutPtr(@b[0], n) ile yazar veya istege bagli olarak SetLength(b, n)
  // ile eski TBytes soy sozlesmesine doner (EncodeRow sarmalayicisi).
  Result := p;
end;

function EncodeRow(TableId: Word; const Pk: string; const T: TTableDef; const Vals: TStrArray): TBytes;
// Eski soy sozlesme: tam boyutlu TBytes doner (Length = veri uzunlugu).
// P-65: govde EncodeRowInto'dadir; burasi yalnizca son SetLength shrink'ini
// uygular — eski cagri siteleri (Update/PutRow/batch) ayni kalir.
var
  n: Integer;
begin
  // T125: Result'i temizle. FPC, cagri tarafindaki degiskeni (nb/b) gizli
  // Result: TBytes var-parametresi olarak gecirir. Eger o degisken daha
  // once FKvB.Put ile FPending'te paylasildiysa (refcount=2),
  // EncodeRowInto mevcut tampona yazar ve onceki pending degeri bozulur.
  // Result := nil paylasilan tamponu birakir; her cagri taze dizi alir.
  Result := nil;
  n := EncodeRowInto(Result, TableId, Pk, T, Vals, nil);
  SetLength(Result, n);
end;

function EncodeRowEx(TableId: Word; const Pk: string; const T: TTableDef;
  const Vals: TStrArray; const Nulls: TNulArr): TBytes;
// v3.71 / SKILL6 03 (F-49): NULL maskesini koruyan kodlama. Bos metin
// (Nulls[i] = False, Vals[i] = '') artik gercek deger olarak yazilir.
var
  n: Integer;
begin
  Result := nil;
  n := EncodeRowInto(Result, TableId, Pk, T, Vals, Nulls);
  SetLength(Result, n);
end;

function ReadU16(const B: TBytes; var P: Integer; out V: Word): Boolean;
begin
  Result := P + 2 <= Length(B);
  if Result then begin V := B[P] or (Word(B[P+1]) shl 8); Inc(P, 2); end;
end;

function ReadI32(const B: TBytes; var P: Integer; out V: LongInt): Boolean;
begin
  Result := P + 4 <= Length(B);
  if Result then begin Move(B[P], V, 4); Inc(P, 4); end;
end;

function VDbIntFromPayload(B: PByte; Len: Integer; out V: Int64): Boolean;
var
  j: Integer;
  u: QWord;
  by: Byte;
begin
  Result := False;
  V := 0;
  if B = nil then Exit;
  if Len = 8 then
  begin
    Move(B^, V, 8);
    Exit(True);
  end;
  if (Len < 1) or (Len > 7) then Exit;
  u := 0;
  for j := 0 to Len - 1 do
  begin
    by := (B + j)^;
    if j < Len - 1 then
    begin
      { devam eden grup: uzatma biti ZORUNLU }
      if (by and $80) = 0 then Exit;
    end
    else if (by and $80) <> 0 then
      Exit;                        { son grupta uzatma biti olmaz }
    u := u or (QWord(by and $7F) shl (7 * j));
  end;
  { kanonik bicim: son grup 0 olamaz (yoksa ayni deger daha kisa yazilirdi) }
  if (Len > 1) and ((B + Len - 1)^ = 0) then Exit;
  { zigzag: son bit isaret, kalanlar buyukluk }
  V := Int64(u shr 1) xor -Int64(u and 1);
  Result := True;
end;

// P-92: IntToStr'in gecici string + refcount donusunu atlar. IntToStr
// iceride Str(Value, S) ile gecici S kurup Result := S ile kopyalar;
// burada rakamlar dogrudan hedef string'e yazilir (1 tahsis, 0 refcount).
// P-99b: VdbIntToDecBuf + SetString — bulk copy, byte-by-byte yazim yok.
// P-107: SetString yerine SetLength+Move — strbench taze tahsiste
//   26.4 -> 22.9 ns/hucre (SetString ek yol ayrimi yapiyor).
// P-120: SetLength+Move — P-107'de en hizli yol olarak olculdu.
procedure VdbStrFromBytes(var S: string; P: Pointer; L: Integer); inline;
begin
  if L <= 0 then begin S := ''; Exit; end;
  SetLength(S, L);
  Move(P^, S[1], L);
end;

procedure VdbBytesToStr(var S: string; P: Pointer; L: Integer); inline;
begin
  VdbStrFromBytes(S, P, L);
end;

// P-121: INT scratch buffer — ayni tam sayi degeri art arda gelirse
//   string tahsisi atlaniyor (B metriginde id=k=y=i, 2/3 tasarruf).
threadvar
  LastIntVal: Int64;
  LastIntStr: string;

procedure VdbIntToStrTo(var S: string; v: Int64); inline;
var
  buf: array[0..19] of AnsiChar;
  n, start: Integer;
begin
  if (v = LastIntVal) and (Pointer(LastIntStr) <> nil) then
  begin
    S := LastIntStr;   // refcount++, paylasimli string
    Exit;
  end;
  n := VdbIntToDecBufOff(v, buf, start);
  if n <= 0 then begin S := ''; Exit; end;
  VdbStrFromBytes(S, @buf[start], n);
  LastIntVal := v;
  LastIntStr := S;     // refcount++, paylasimli string
end;

// P-91b: saf-ASCII bayt araligi mi? UTF8Decode atlaniyor (3 tahsis -> 1).
function VdbPureAscii(P: PByte; L: Integer): Boolean; inline;
var
  k: Integer;
begin
  Result := False;
  for k := 0 to L - 1 do
    if P[k] >= $80 then Exit;
  Result := True;
end;

function DecodeRowEx(const B: TBytes; out TableId: Word; out Pk: string;
  out Vals: TStrArray; out Nulls: TNulArr): Boolean;
// Satiri kayitli sira ile cozer. Alanlar eski semaya gore yazilmis
// olabilir; ALTER TABLE sirasinda cagricilar SrcCts ile kesisim
// dondurum yapar.
// P-111: VdbRowPkOf'in ayri santiye taramasi kaldirildi — pk ya satir
// govdesinden (H.PkFromCol < 0) ya da H.PkFromCol kolonundan cikarilir.
// Kolon pk'si icin Pk = Vals[H.PkFromCol] (tum tiplerde bicim birebir).
// v3.71 / SKILL6 03 (F-49): NULL bilgisi artik KAYBOLMAZ — Nulls[i] True
// ise kolon NULL'dir ve Vals[i] = '' olmasi "bos metin" demek DEGILDIR.
var
  H: TVdbRowHdr;
  p: Integer;
  cc, i: Integer;
  ct: Byte;
  vl: LongInt;
  iv: Int64;
  fv: Double;
  rawS: string;
  plain: TBytes;
  pkRs: RawByteString;
begin
  Result := False;
  if Length(B) < 2 then Exit;
  if not VdbRowHdrOf(@B[0], Length(B), H) then Exit;
  TableId := H.TableId;
  // P-111: pk kaynagini ayikla (VdbRowPkOf'in yerine)
  if H.PkFromCol = VDB_ROW_PK_EMPTY then
    Pk := ''
  else if H.PkFromCol < 0 then
  begin
    if (H.PkLen < 0) or (H.PkOff < 0) or (H.PkOff + H.PkLen > Length(B)) then Exit;
    if H.PkLen = 0 then Pk := ''
    else
    begin
      SetString(pkRs, PAnsiChar(@B[H.PkOff]), H.PkLen);
      Pk := UTF8Decode(pkRs);
    end;
  end
  else
    Pk := '';   // kolon pk'si dongude doldurulacak
  cc := H.ColCount;
  SetLength(Vals, cc);
  SetLength(Nulls, cc);
  // F-49 (2c): SetLength yonetilen OLMAYAN elemanlari sifirlamaz; maske
  // baytlari cop kalirsa (or. -O1 derlemesinde) NULL OLMAYAN kolon NULL
  // okunur. Maskeyi acikca temizle.
  if cc > 0 then
    FillChar(Nulls[0], cc * SizeOf(Boolean), 0);
  p := H.ColOff;
  for i := 0 to cc - 1 do
  begin
    if p >= Length(B) then Exit;
    ct := B[p]; Inc(p);
    if not VdbRowColLen(@B[0], Length(B), p, H.Ext, vl) then Exit;
    if vl = -1 then
    begin
      Vals[i] := '';
      Nulls[i] := True;
      if i = H.PkFromCol then Pk := '';
      Continue;
    end;
    if (vl < 0) or (p + vl > Length(B)) then Exit;
    case ct of
      VCT_INT: begin if not VDbIntFromPayload(@B[p], vl, iv) then Exit; VdbIntToStrTo(Vals[i], iv); end;
      VCT_FLOAT: begin if vl <> 8 then Exit; Move(B[p], fv, 8); Vals[i] := VDbFloatToStr(fv); end;
      VCT_BOOL: begin Vals[i] := BoolToStr(B[p] <> 0, True); end;
    else
    begin
      if VDbColumnIsSealed(@B[p], vl) then
      begin
        rawS := '';
        VDbB2SInto(B, p, vl, rawS);
        plain := VDbColumnOpen(TableId, i, VDbS2B(rawS));
        if ct = VCT_BLOB then
          VDbB2SInto(plain, 0, Length(plain), Vals[i])
        else
        begin
          VDbB2SInto(plain, 0, Length(plain), rawS);
          Vals[i] := UTF8Decode(rawS);
        end;
      end
      else if (ct = VCT_BLOB) or VdbPureAscii(@B[p], vl) then
        VDbB2SInto(B, p, vl, Vals[i])   // P-94: tek tahsis + ASCII hizli yol
      else
      begin
        rawS := '';
        VDbB2SInto(B, p, vl, rawS);
        Vals[i] := UTF8Decode(rawS);
      end;
    end;
    end;
    // P-111: kolon pk'si — deger zaten cozuldu, dogrudan al
    if i = H.PkFromCol then Pk := Vals[i];
    Inc(p, vl);
  end;
  Result := True;
end;

function DecodeRow(const B: TBytes; out TableId: Word; out Pk: string;
  out Vals: TStrArray): Boolean;
// v3.71: eski imza — NULL maskesini ATAR (geriye uyum). NULL bilgisi
// gereken yollar DecodeRowEx kullanmalidir.
var
  dummy: TNulArr;
begin
  Result := DecodeRowEx(B, TableId, Pk, Vals, dummy);
end;

function VDbPeekRawRow(const B: TBytes; ColCount: Integer;
  out TableId: Word; out Pk: string;
  var FType: array of Byte; var FOff, FLen: array of Integer): Boolean;
{ P-12: bkz. interface aciklamasi. DecodeRow ile AYNI bayt dizisi ve
  AYNI sinir kontrolleri; tek fark: alan degerleri cozulmez, ofsetleri
  verilir; alan sayisi beklenenden farkli ise (eski sema satiri) False. }
var
  H: TVdbRowHdr;
  p: Integer;
  i: Integer;
  vl: LongInt;
begin
  Result := False;
  if Length(FType) < ColCount then Exit;
  if Length(B) < 2 then Exit;
  if not VdbRowHdrOf(@B[0], Length(B), H) then Exit;
  TableId := H.TableId;
  if not VdbRowPkOf(@B[0], Length(B), H, Pk) then Exit;
  if H.ColCount <> ColCount then Exit;
  p := H.ColOff;
  for i := 0 to ColCount - 1 do
  begin
    if p >= Length(B) then Exit;
    FType[i] := B[p]; Inc(p);
    if not VdbRowColLen(@B[0], Length(B), p, H.Ext, vl) then Exit;
    if vl = -1 then
    begin
      FOff[i] := -1; FLen[i] := 0;   // NULL: DecodeRow gibi ilerlemez
      Continue;
    end;
    if (vl < 0) or (p + vl > Length(B)) then Exit;
    FOff[i] := p; FLen[i] := vl;
    Inc(p, vl);
  end;
  Result := True;
end;

function VDbPeekRawRowP(B: PByte; Len, ColCount: Integer;
  out TableId: Word; out Pk: string;
  var FType: array of Byte; var FOff, FLen: array of Integer): Boolean;
{ P-18a: bkz. interface. VDbPeekRawRow ile AYNI sinir kontrolleri; tek
  fark: kaynak (B, Len) ikilisi chunk icinden gosterilir, kopyalanmaz.
  Not: pk yalnizca KISA bir stringe cevrilir (VDbHashKey denetimi icin
  sart) — 120 baytlik deger govdesi hicbir yere kopyalanmaz. }
var
  H: TVdbRowHdr;
  p: Integer;
  i: Integer;
  vl: LongInt;
  s: AnsiString;
begin
  Result := False;
  if (B = nil) or (Length(FType) < ColCount) then Exit;
  if not VdbRowHdrOf(B, Len, H) then Exit;
  TableId := H.TableId;
  if not VdbRowPkOf(B, Len, H, Pk) then Exit;
  if H.ColCount <> ColCount then Exit;
  p := H.ColOff;
  for i := 0 to ColCount - 1 do
  begin
    if p >= Len then Exit;
    FType[i] := B[p]; Inc(p);
    if not VdbRowColLen(B, Len, p, H.Ext, vl) then Exit;
    if vl = -1 then
    begin
      FOff[i] := -1; FLen[i] := 0;   // NULL: DecodeRow gibi ilerlemez
      Continue;
    end;
    if (vl < 0) or (p + vl > Len) then Exit;
    FOff[i] := p; FLen[i] := vl;
    Inc(p, vl);
  end;
  Result := True;
end;

function VDbRawPkP(B: PByte; Len: Integer; out Pk: string): Boolean;
// P-152: bkz. interface. Yalnizca satir basligi + pk cozulur.
var
  H: TVdbRowHdr;
begin
  Result := False;
  Pk := '';
  if B = nil then Exit;
  if not VdbRowHdrOf(B, Len, H) then Exit;
  Result := VdbRowPkOf(B, Len, H, Pk);
  if not Result then Pk := '';
end;

procedure VDbRowFromOffsetsP(B: PByte; ColCount: Integer;
  const FType: array of Byte; const FOff, FLen: array of Integer;
  out Vals: TStrArray);
// H1: VDbPeekRawRowP ofsetlerinden TStrArray kurar (DecodeRow ile ayni bicim).
var
  i: Integer;
  iv: Int64;
  fv: Double;
  s: string;   { P-OOM: RawByteString DEGIL - bkz. VDbB2SInto aciklamasi }
  tid: Word;
  plain: TBytes;
  p: PByte;
begin
  if B <> nil then tid := VdbRowTableIdAt(B) else tid := 0;
  SetLength(Vals, ColCount);
  for i := 0 to ColCount - 1 do
  begin
    if (FOff[i] < 0) or (FLen[i] = 0) then begin Vals[i] := ''; Continue; end;
    case FType[i] of
      VCT_INT:
        begin
          if VDbIntFromPayload(B + FOff[i], FLen[i], iv) then
            VdbIntToStrTo(Vals[i], iv)   // P-92: dogrudan hedefe
          else
            Vals[i] := '';   { bozuk yuk: sessiz YANLIS sayi uretme }
        end;
      VCT_FLOAT:
        begin Move(B[FOff[i]], fv, 8); Vals[i] := VDbFloatToStr(fv); end;
      VCT_BOOL:
        begin Vals[i] := BoolToStr(B[FOff[i]] <> 0, True); end;
    else
      begin
        p := PByte(NativeUInt(B) + NativeUInt(FOff[i]));
        if VDbColumnIsSealed(p, FLen[i]) then
        begin
          SetString(s, PAnsiChar(p), FLen[i]);
          plain := VDbColumnOpen(tid, i, VDbS2B(s));
          if FType[i] = VCT_BLOB then Vals[i] := VDbB2S(plain, 0, Length(plain))
          else Vals[i] := UTF8Decode(VDbB2S(plain, 0, Length(plain)));
        end
        else if (FType[i] = VCT_BLOB) or VdbPureAscii(p, FLen[i]) then
          SetString(Vals[i], PAnsiChar(p), FLen[i])   // P-94: tek tahsis
        else
        begin
          SetString(s, PAnsiChar(p), FLen[i]);
          Vals[i] := UTF8Decode(s);
        end;
      end;
    end;
  end;
end;

// P-90: kolon budama — yalnizca Need[i]=True kolonlari cozer.
procedure VDbRowFromOffsetsMaskP(B: PByte; ColCount: Integer;
  const FType: array of Byte; const FOff, FLen: array of Integer;
  const Need: array of Boolean; out Vals: TStrArray);
var
  i: Integer;
  iv: Int64;
  fv: Double;
  s: string;   { P-OOM: RawByteString DEGIL - bkz. VDbB2SInto aciklamasi }
  tid: Word;
  plain: TBytes;
  p: PByte;
begin
  if B <> nil then tid := VdbRowTableIdAt(B) else tid := 0;
  SetLength(Vals, ColCount);
  for i := 0 to ColCount - 1 do
  begin
    if (i > High(Need)) or (not Need[i]) then begin Vals[i] := ''; Continue; end;
    if (FOff[i] < 0) or (FLen[i] = 0) then begin Vals[i] := ''; Continue; end;
    case FType[i] of
      VCT_INT:
        begin
          if VDbIntFromPayload(B + FOff[i], FLen[i], iv) then
            VdbIntToStrTo(Vals[i], iv)   // P-92: dogrudan hedefe
          else
            Vals[i] := '';
        end;
      VCT_FLOAT:
        begin Move(B[FOff[i]], fv, 8); Vals[i] := VDbFloatToStr(fv); end;
      VCT_BOOL:
        begin Vals[i] := BoolToStr(B[FOff[i]] <> 0, True); end;
    else
      begin
        p := PByte(NativeUInt(B) + NativeUInt(FOff[i]));
        if VDbColumnIsSealed(p, FLen[i]) then
        begin
          SetString(s, PAnsiChar(p), FLen[i]);
          plain := VDbColumnOpen(tid, i, VDbS2B(s));
          if FType[i] = VCT_BLOB then Vals[i] := VDbB2S(plain, 0, Length(plain))
          else Vals[i] := UTF8Decode(VDbB2S(plain, 0, Length(plain)));
        end
        else if (FType[i] = VCT_BLOB) or VdbPureAscii(p, FLen[i]) then
          SetString(Vals[i], PAnsiChar(p), FLen[i])   // P-94: tek tahsis
        else
        begin
          SetString(s, PAnsiChar(p), FLen[i]);
          Vals[i] := UTF8Decode(s);
        end;
      end;
    end;
  end;
end;

function VDbColFromOffsetsP(B: PByte; ColCount, Col: Integer;
  const FType: array of Byte; const FOff, FLen: array of Integer): string;
var
  iv: Int64;
  fv: Double;
  s: string;   { P-OOM: RawByteString DEGIL - bkz. VDbB2SInto aciklamasi }
  tid: Word;
  plain: TBytes;
  p: PByte;
begin
  Result := '';
  if (B = nil) or (Col < 0) or (Col >= ColCount) or
     (Col > High(FType)) or (Col > High(FOff)) or (Col > High(FLen)) then Exit;
  if (FOff[Col] < 0) or (FLen[Col] = 0) then Exit;
  tid := VdbRowTableIdAt(B);
  case FType[Col] of
    VCT_INT:
      begin
        if VDbIntFromPayload(B + FOff[Col], FLen[Col], iv) then
          VdbIntToStrTo(Result, iv)   // P-92: dogrudan hedefe
        else
          Result := '';
      end;
    VCT_FLOAT:
      begin Move(B[FOff[Col]], fv, 8); Result := VDbFloatToStr(fv); end;
    VCT_BOOL:
      Result := BoolToStr(B[FOff[Col]] <> 0, True);
  else
    begin
      p := PByte(NativeUInt(B) + NativeUInt(FOff[Col]));
      if VDbColumnIsSealed(p, FLen[Col]) then
      begin
        SetString(s, PAnsiChar(p), FLen[Col]);
        plain := VDbColumnOpen(tid, Col, VDbS2B(s));
        if FType[Col] = VCT_BLOB then Result := VDbB2S(plain, 0, Length(plain))
        else Result := UTF8Decode(VDbB2S(plain, 0, Length(plain)));
      end
      else if (FType[Col] = VCT_BLOB) or VdbPureAscii(p, FLen[Col]) then
        SetString(Result, PAnsiChar(p), FLen[Col])   // P-94: tek tahsis
      else
      begin
        SetString(s, PAnsiChar(p), FLen[Col]);
        Result := UTF8Decode(s);
      end;
    end;
  end;
end;

procedure VDbColToCellP(B: PByte; ColCount, Col: Integer;
  const FType: array of Byte; const FOff, FLen: array of Integer;
  out Cell: TVdbCell);
var
  iv: Int64;
  tid: Word;
  s: string;   { P-OOM: RawByteString DEGIL - bkz. VDbB2SInto aciklamasi }
  plain: TBytes;
  p: PByte;
begin
  { P-163: Cell HER ZAMAN taze (sifirlanmis) bir matris gozesidir; bu
    yuzden Cell.S'in eski degerini birakmak gerekmez (satir basina bir
    refcount cagrisi tasarrufu). Metin disi hucrelerde S nil kalir. }
  Cell.Kind := vckNull;
  Cell.I := 0;
  Cell.F := 0;
  if (B = nil) or (Col < 0) or (Col >= ColCount) or
     (Col > High(FType)) or (Col > High(FOff)) or (Col > High(FLen)) then Exit;
  if (FOff[Col] < 0) or (FLen[Col] = 0) then Exit;
  tid := VdbRowTableIdAt(B);
  case FType[Col] of
    VCT_INT:
      begin
        if VDbIntFromPayload(B + FOff[Col], FLen[Col], iv) then
        begin
          Cell.Kind := vckInt; Cell.I := iv;
        end;
      end;
    VCT_FLOAT:
      begin
        Move(B[FOff[Col]], Cell.F, 8); Cell.Kind := vckFloat;
      end;
    VCT_BOOL:
      begin
        if B[FOff[Col]] <> 0 then Cell.I := 1 else Cell.I := 0;
        Cell.Kind := vckBool;
      end;
  else
    begin
      p := PByte(NativeUInt(B) + NativeUInt(FOff[Col]));
      if VDbColumnIsSealed(p, FLen[Col]) then
      begin
        SetString(s, PAnsiChar(p), FLen[Col]);
        plain := VDbColumnOpen(tid, Col, VDbS2B(s));
        if FType[Col] = VCT_BLOB then
        begin
          Cell.Kind := vckBlob;
          Cell.S := VDbB2S(plain, 0, Length(plain));
        end
        else
        begin
          Cell.Kind := vckText;
          Cell.S := UTF8Decode(VDbB2S(plain, 0, Length(plain)));
        end;
      end
      else if (FType[Col] = VCT_BLOB) or VdbPureAscii(p, FLen[Col]) then
      begin
        if FType[Col] = VCT_BLOB then Cell.Kind := vckBlob else Cell.Kind := vckText;
        SetString(Cell.S, PAnsiChar(p), FLen[Col]);
      end
      else
      begin
        SetString(s, PAnsiChar(p), FLen[Col]);
        Cell.Kind := vckText;
        Cell.S := UTF8Decode(s);
      end;
    end;
  end;
end;

function VDbDecodeRawRowP(B: PByte; Len: Integer;
  out TableId: Word; out Pk: string; out Vals: TStrArray): Boolean;
// H1: DecodeRow'un PByte+Len surumu; chunktan TStrArray'e dogrudan cozer.
var
  H: TVdbRowHdr;
  p: Integer;
  cc, i: Integer;
  ct: Byte;
  vl: LongInt;
  iv: Int64;
  fv: Double;
  s: AnsiString;
  plain: TBytes;

  function SliceStr(Off, L: Integer): RawByteString;
  begin
    SetString(Result, PAnsiChar(NativeUInt(B) + NativeUInt(Off)), L);
  end;

begin
  Result := False;
  if B = nil then Exit;
  if not VdbRowHdrOf(B, Len, H) then Exit;
  TableId := H.TableId;
  if not VdbRowPkOf(B, Len, H, Pk) then Exit;
  cc := H.ColCount;
  SetLength(Vals, cc);
  p := H.ColOff;
  for i := 0 to cc - 1 do
  begin
    if p >= Len then Exit;
    ct := B[p]; Inc(p);
    if not VdbRowColLen(B, Len, p, H.Ext, vl) then Exit;
    if vl = -1 then begin Vals[i] := ''; Continue; end;
    if (vl < 0) or (p + vl > Len) then Exit;
    case ct of
      VCT_INT: begin if not VDbIntFromPayload(@B[p], vl, iv) then Exit; VdbIntToStrTo(Vals[i], iv); end;
      VCT_FLOAT: begin if vl <> 8 then Exit; Move(B[p], fv, 8); Vals[i] := VDbFloatToStr(fv); end;
      VCT_BOOL: begin Vals[i] := BoolToStr(B[p] <> 0, True); end;
    else
    begin
      if VDbColumnIsSealed(@B[p], vl) then
      begin
        s := SliceStr(p, vl);
        plain := VDbColumnOpen(TableId, i, VDbS2B(string(s)));
        if ct = VCT_BLOB then Vals[i] := VDbB2S(plain, 0, Length(plain))
        else Vals[i] := UTF8Decode(VDbB2S(plain, 0, Length(plain)));
      end
      else if (ct = VCT_BLOB) or VdbPureAscii(@B[p], vl) then
        SetString(Vals[i], PAnsiChar(@B[p]), vl)   // P-94: tek tahsis
      else
      begin
        s := SliceStr(p, vl);
        Vals[i] := UTF8Decode(s);
      end;
    end;
    end;
    Inc(p, vl);
  end;
  Result := True;
end;

function VDbDecodeRawIntColsP(B: PByte; Len: Integer;
  const Need: array of Boolean; out TableId: Word;
  var ColVals: array of Int64): Boolean;
// SKILL29: yalniz gerekli INT kolonlarini string uretmeden Int64'e cozer.
// Gerekli kolonda NULL/INT disi tip veya satir bicimi uyusmazligi -> False
// (cagiran genel cozucu yoluna duser).
var
  H: TVdbRowHdr;
  p, cc, i: Integer;
  ct: Byte;
  vl: LongInt;
  iv: Int64;
begin
  Result := False;
  if B = nil then Exit;
  if not VdbRowHdrOf(B, Len, H) then Exit;
  TableId := H.TableId;
  cc := H.ColCount;
  if cc <> Length(Need) then Exit;
  p := H.ColOff;
  for i := 0 to cc - 1 do
  begin
    if p >= Len then Exit;
    ct := B[p]; Inc(p);
    if not VdbRowColLen(B, Len, p, H.Ext, vl) then Exit;
    if vl = -1 then
    begin
      if Need[i] then Exit;
      Continue;
    end;
    if (vl < 0) or (p + vl > Len) then Exit;
    if Need[i] then
    begin
      if ct <> VCT_INT then Exit;
      if not VDbIntFromPayload(@B[p], vl, iv) then Exit;
      ColVals[i] := iv;
    end;
    Inc(p, vl);
  end;
  Result := True;
end;

function VDbDecodeRawRowSelP(B: PByte; Len: Integer;
  const Need: array of Boolean; out TableId: Word; out Pk: string;
  out Vals: TStrArray): Boolean;
// SKILL29 P0: VDbDecodeRawRowP'nin secici surumu. Yalniz Need[i]=True
// kolonlari metne cevirir; diger kolonlar sinir/uzunluk dogrulamasi
// yapilarak atlanir (ornek: DELETE'te indekssiz genis TEXT kolonu).
var
  H: TVdbRowHdr;
  p, cc, i: Integer;
  ct: Byte;
  vl: LongInt;
  iv: Int64;
  fv: Double;
  s: AnsiString;
  plain: TBytes;
begin
  Result := False;
  if B = nil then Exit;
  if not VdbRowHdrOf(B, Len, H) then Exit;
  TableId := H.TableId;
  if not VdbRowPkOf(B, Len, H, Pk) then Exit;
  cc := H.ColCount;
  SetLength(Vals, cc);
  p := H.ColOff;
  for i := 0 to cc - 1 do
  begin
    if p >= Len then Exit;
    ct := B[p]; Inc(p);
    if not VdbRowColLen(B, Len, p, H.Ext, vl) then Exit;
    if vl = -1 then
    begin
      Vals[i] := '';
      Continue;
    end;
    if (vl < 0) or (p + vl > Len) then Exit;
    if (i > High(Need)) or not Need[i] then
    begin
      Inc(p, vl);
      Continue;
    end;
    case ct of
      VCT_INT: begin if not VDbIntFromPayload(@B[p], vl, iv) then Exit; VdbIntToStrTo(Vals[i], iv); end;
      VCT_FLOAT: begin if vl <> 8 then Exit; Move(B[p], fv, 8); Vals[i] := VDbFloatToStr(fv); end;
      VCT_BOOL: begin Vals[i] := BoolToStr(B[p] <> 0, True); end;
    else
    begin
      if VDbColumnIsSealed(@B[p], vl) then
      begin
        SetString(s, PAnsiChar(@B[p]), vl);
        plain := VDbColumnOpen(TableId, i, VDbS2B(string(s)));
        if ct = VCT_BLOB then Vals[i] := VDbB2S(plain, 0, Length(plain))
        else Vals[i] := UTF8Decode(VDbB2S(plain, 0, Length(plain)));
      end
      else if (ct = VCT_BLOB) or VdbPureAscii(@B[p], vl) then
        SetString(Vals[i], PAnsiChar(@B[p]), vl)
      else
      begin
        SetString(s, PAnsiChar(@B[p]), vl);
        Vals[i] := UTF8Decode(s);
      end;
    end;
    end;
    Inc(p, vl);
  end;
  Result := True;
end;

function VDbPeekRawRowKeyHashTo(B: PByte; Len, ColCount: Integer;
  out TableId: Word; HashPrefix: QWord; out KeyHash: QWord;
  MaxCol: Integer; var FType: array of Byte;
  var FOff, FLen: array of Integer): Boolean;
{ KR-8 (2026-10-17): VDbPeekRawRowP ile AYNI sinir kontrolleri; tek fark:
  pk string'ini (SetString + UTF8Decode) KURMAZ. pk UTF-8 baytlarinin
  chunk icindeki konumunu hatirlar; butun dogrulamalar gectiginde
  HashPrefix tohumunun uzerine o baytlari katip KeyHash'i uretir. Bu deger
  VDbHashKey(Table, Utf8Decode(pk)) ile gecerli UTF-8 icin birebir aynidir,
  cunku satirdaki pk baytlari = UTF8Encode(Pk). Dogrulama basarisizsa
  (eski sema/kesik) Result=False ve KeyHash gecersizdir (cagri yok sayar).
  KR-8c (ERKEN KOLON-DURMASI): kolon dizini yalnizca 0..MaxCol icin cozulur;
  MaxCol+1..ColCount-1 KOLONLARI YURUNMEZ. Cagri, bu indekslerdeki FOff/FLen
  degerlerini KULLANMAMAYI taahhut eder (aggregate yalniz planlarinin
  referans verdigi kolonlara bakar, hepsi <= MaxCol). cc==ColCount sema
  kontrolu KORUNUR (eski sema yine False -> genel yol). Bu, KR-1B COUNT'un
  kabul ettigi "okunmayan veriyi dogrulama" gevsemesinin ayni kategorisidir:
  aggregate'in OKUMADIGI kuyruk kolonlarindaki dahili bir bozulma bu yoldan
  yakalanmaz. Deger dogrulugu ETKILENMEZ. MaxCol<0 => hic kolon cozulmez
  (COUNT(*) tumu: yalniz baslik + pk + cc kontrolu). }
var
  H: TVdbRowHdr;
  p: Integer;
  k: Integer;
  vl: LongInt;
  pkPtr: PByte;
  pkLen: Integer;
  pkCol: Integer;
  pkBuf: array[0..27] of AnsiChar;   // INT pk metni (v3.13, tahsissiz)
  iv: Int64;
begin
  Result := False;
  KeyHash := 0;
  if (B = nil) or (Length(FType) < ColCount) then Exit;
  if not VdbRowHdrOf(B, Len, H) then Exit;
  TableId := H.TableId;
  pkPtr := nil;
  pkLen := H.PkLen;
  pkCol := -1;
  if H.PkFromCol >= 0 then
  begin
    { v3.13: pk satirda yok; pk kolonunu da coz (MaxCol'u genislet).
      Metin/bayt pk'da yuk baytlari pk'nin UTF-8'i ile AYNI oldugu icin
      string kurmadan gosterilir; INT'te kanonik ondalik metin kucuk
      yigin tamponuna yazilir. Diger tiplerde genel yola dusulur. }
    if H.PkFromCol >= ColCount then Exit;
    pkCol := H.PkFromCol;
    if pkCol > MaxCol then MaxCol := pkCol;
  end
  else
  begin
    if H.PkLen > 0 then pkPtr := B + H.PkOff
    else pkPtr := B;
  end;
  if H.ColCount <> ColCount then Exit;
  if MaxCol > ColCount - 1 then MaxCol := ColCount - 1;
  p := H.ColOff;
  for k := 0 to MaxCol do          // erken dur: MaxCol son cozulen kolon
  begin
    if p >= Len then Exit;
    FType[k] := B[p]; Inc(p);
    if not VdbRowColLen(B, Len, p, H.Ext, vl) then Exit;
    if vl = -1 then
    begin
      FOff[k] := -1; FLen[k] := 0;  // NULL: DecodeRow gibi ilerlemez
      Continue;
    end;
    if (vl < 0) or (p + vl > Len) then Exit;
    FOff[k] := p; FLen[k] := vl;
    Inc(p, vl);
  end;
  if pkCol >= 0 then
  begin
    if (pkCol > MaxCol) or (FOff[pkCol] < 0) then Exit;   // pk NULL olamaz
    case FType[pkCol] of
      VCT_INT:
        begin
          if not VDbIntFromPayload(B + FOff[pkCol], FLen[pkCol], iv) then Exit;
          pkLen := VdbIntToDecBuf(iv, pkBuf);
          if pkLen <= 0 then Exit;
          pkPtr := @pkBuf[0];
        end;
      VCT_FLOAT, VCT_BOOL:
        Exit;                       // genel yol (nadir pk tipi)
    else
      begin
        pkPtr := B + FOff[pkCol];
        pkLen := FLen[pkCol];
      end;
    end;
  end;
  KeyHash := VDbHashKeyBytes(HashPrefix, pkPtr, pkLen);
  Result := True;
end;

function VDbPeekRawRowKeyHash(B: PByte; Len, ColCount: Integer;
  out TableId: Word; HashPrefix: QWord; out KeyHash: QWord;
  var FType: array of Byte; var FOff, FLen: array of Integer): Boolean;
// Tum kolon dizinini cozer (MaxCol = ColCount-1). pk yalnizca carpisma
// denetimi icin gereken hash'tir; metin lazimsa VDbPeekRawRowP kullanilir.
begin
  Result := VDbPeekRawRowKeyHashTo(B, Len, ColCount, TableId, HashPrefix,
    KeyHash, ColCount - 1, FType, FOff, FLen);
end;

// P-115: soğuk kolon yolları (sealed/UTF8/FLOAT/BOOL) — yönetilen yerel
// değişkenler (string/TBytes) bu fonksiyonda; ExtP sıcak yolunda init/final
// ve try/finally overhead'i olmaz.
procedure VdbDecodeColSpecial(TableId: Word; ColIdx: Integer; ct: Byte;
  src: PByte; vl: Integer; var S: string);
var
  tmp: string;
  plain: TBytes;
  fv: Double;
begin
  case ct of
    VCT_FLOAT:
      begin Move(src^, fv, 8); S := VDbFloatToStr(fv); end;
    VCT_BOOL:
      begin S := BoolToStr(src^ <> 0, True); end;
  else
    begin
      // Sealed kontrolü: 'V' ile başlıyorsa ve magic eşleşiyorsa çöz
      if (vl >= 5) and (src^ = Ord('V')) and VDbColumnIsSealed(src, vl) then
      begin
        VdbBytesToStr(tmp, src, vl);
        plain := VDbColumnOpen(TableId, ColIdx, VDbS2B(tmp));
        if ct = VCT_BLOB then S := VDbB2S(plain, 0, Length(plain))
        else S := UTF8Decode(VDbB2S(plain, 0, Length(plain)));
      end
      else if (ct = VCT_BLOB) or VdbPureAscii(src, vl) then
        VdbBytesToStr(S, src, vl)
      else
      begin
        VdbBytesToStr(tmp, src, vl);
        S := UTF8Decode(tmp);
      end;
    end;
  end;
end;

// P-108: Ext satir icin duz decode. Header parse + VarU 1-bayt fast path
// + IntFromPayload 1-3 bayt sik yolu satir icinde. Sealed/UTF8/FLOAT/BOOL
// cold path mevcut yardimcilara duser. Non-Ext satir: False doner,
// cagiran genel yolu kullanir.
function VDbDecodeStreamRowExtP(B: PByte; Len, ColCount: Integer;
  HashPrefix: QWord; out TableId: Word; out KeyHash: QWord;
  var Vals: TStrArray): Boolean;
var
  p, i, vl, pkCol, pkLen, j: Integer;
  ct, by: Byte;
  u: LongWord;
  uu: QWord;
  iv: Int64;
  pkPtr: PByte;
  pkBuf: array[0..27] of AnsiChar;
  src: PByte;
  ok: Boolean;
begin
  Result := False;
  KeyHash := 0;
  if Length(Vals) <> ColCount then SetLength(Vals, ColCount);
  if (B = nil) or (Len < 7) then Exit;   // min Ext baslik: 2+2+1+1+1
  if (B[0] <> $FF) or (B[1] <> $FF) then Exit;  // Ext degil

  p := 2;
  TableId := B[p] or (Word(B[p + 1]) shl 8);
  Inc(p, 2);

  // VarU PkLen — 1-bayt fast path
  if p >= Len then Exit;
  u := B[p];
  if (u and $80) = 0 then Inc(p)
  else if not VdbVarUGet(B, Len, p, u) then Exit;
  pkLen := Integer(u);

  pkCol := -1;
  pkPtr := nil;

  if pkLen = 0 then
  begin
    // VarU pkInfo: 0 = bos pk, else PkFromCol = u-1
    if p >= Len then Exit;
    u := B[p];
    if (u and $80) = 0 then Inc(p)
    else if not VdbVarUGet(B, Len, p, u) then Exit;
    if u = 0 then pkCol := VDB_ROW_PK_EMPTY
    else pkCol := Integer(u) - 1;
    pkLen := 0;
  end
  else
  begin
    if p + pkLen > Len then Exit;
    pkPtr := B + p;
    Inc(p, pkLen);
  end;

  // VarU ColCount
  if p >= Len then Exit;
  u := B[p];
  if (u and $80) = 0 then Inc(p)
  else if not VdbVarUGet(B, Len, p, u) then Exit;
  if Integer(u) <> ColCount then Exit;

  if pkCol >= 0 then
  begin
    if pkCol >= ColCount then Exit;
  end
  else if pkLen = 0 then
    pkPtr := B;

  // Kolon dongusu
  for i := 0 to ColCount - 1 do
  begin
    if p >= Len then Exit;
    ct := B[p]; Inc(p);

    // VarU vl — 1-bayt fast path (0 = NULL, else vl = u-1)
    if p >= Len then Exit;
    u := B[p];
    if (u and $80) = 0 then Inc(p)
    else if not VdbVarUGet(B, Len, p, u) then Exit;
    if u = 0 then vl := -1
    else vl := LongInt(u - 1);

    if vl = -1 then
    begin
      Vals[i] := '';
      if i = pkCol then Exit;   // pk NULL olamaz
      Continue;
    end;
    if (vl < 0) or (p + vl > Len) then Exit;
    src := B + p;

    // PK kolonu: hash icin kaynak goster
    if i = pkCol then
    begin
      case ct of
        VCT_INT:
          begin
            // IntFromPayload satir ici (1-3 bayt sik yol)
            if vl = 8 then Move(src^, iv, 8)
            else if (vl >= 1) and (vl <= 3) then
            begin
              ok := True;
              uu := 0;
              for j := 0 to vl - 1 do
              begin
                by := src[j];
                if j < vl - 1 then begin if (by and $80) = 0 then begin ok := False; Break; end; end
                else if (by and $80) <> 0 then begin ok := False; Break; end;
                uu := uu or (QWord(by and $7F) shl (7 * j));
              end;
              if ok and (vl > 1) and (src[vl - 1] = 0) then ok := False;
              if not ok then Exit;
              iv := Int64(uu shr 1) xor -Int64(uu and 1);
            end
            else if not VDbIntFromPayload(src, vl, iv) then Exit;
            pkLen := VdbIntToDecBuf(iv, pkBuf);
            if pkLen <= 0 then Exit;
            pkPtr := @pkBuf[0];
            VdbBytesToStr(Vals[i], @pkBuf[0], pkLen);
            Inc(p, vl);
            Continue;
          end;
        VCT_FLOAT, VCT_BOOL: Exit;
      else
        begin
          pkPtr := src;
          pkLen := vl;
        end;
      end;
    end;

    // Dogrudan decode — INT + saf ASCII TEXT sıcak yol (satır içi);
    // sealed/UTF8/FLOAT/BOOL soğuk yardımcıya.
    if ct = VCT_INT then
    begin
      // IntFromPayload satir ici (1-3 bayt sik yol)
      if vl = 8 then begin Move(src^, iv, 8); ok := True; end
      else if (vl >= 1) and (vl <= 3) then
      begin
        ok := True;
        uu := 0;
        for j := 0 to vl - 1 do
        begin
          by := src[j];
          if j < vl - 1 then begin if (by and $80) = 0 then begin ok := False; Break; end; end
          else if (by and $80) <> 0 then begin ok := False; Break; end;
          uu := uu or (QWord(by and $7F) shl (7 * j));
        end;
        if ok and (vl > 1) and (src[vl - 1] = 0) then ok := False;
        if ok then iv := Int64(uu shr 1) xor -Int64(uu and 1);
      end
      else
        ok := VDbIntFromPayload(src, vl, iv);
      if ok then VdbIntToStrTo(Vals[i], iv)
      else Vals[i] := '';
    end
    else if (ct <> VCT_FLOAT) and (ct <> VCT_BOOL) and
            ((ct = VCT_BLOB) or
             (((vl < 5) or (src^ <> Ord('V'))) and VdbPureAscii(src, vl))) then
      VdbBytesToStr(Vals[i], src, vl)
    else
      VdbDecodeColSpecial(TableId, i, ct, src, vl, Vals[i]);
    Inc(p, vl);
  end;

  if pkCol >= 0 then
  begin
    if pkPtr = nil then Exit;   // pk cozulmedi
  end;
  KeyHash := VDbHashKeyBytes(HashPrefix, pkPtr, pkLen);
  Result := True;
end;

// P-93: tek gecis — VDbPeekRawRowKeyHashTo + VDbRowFromOffsetsP birlesik.
// FType/FOff/FLen ara dizileri yazilmaz/okunmaz; kolonlar tek dongude
// dogrudan Vals'e cozulur. KeyHash P-90d ile birebir ayni uretilir.
function VDbDecodeStreamRowLegacyP(B: PByte; Len, ColCount: Integer;
  HashPrefix: QWord; out TableId: Word; out KeyHash: QWord;
  var Vals: TStrArray): Boolean;
var
  H: TVdbRowHdr;
  p: Integer;
  i: Integer;
  vl: LongInt;
  ct: Byte;
  iv: Int64;
  fv: Double;
  s: string;
  plain: TBytes;
  pkPtr: PByte;
  pkLen: Integer;
  pkCol: Integer;
  pkBuf: array[0..27] of AnsiChar;
  src: PByte;
begin
  Result := False;
  KeyHash := 0;
  if Length(Vals) <> ColCount then SetLength(Vals, ColCount);
  if B = nil then Exit;
  if not VdbRowHdrOf(B, Len, H) then Exit;
  if H.ColCount <> ColCount then Exit;
  TableId := H.TableId;

  // PK kaynagi
  pkPtr := nil;
  pkLen := H.PkLen;
  pkCol := H.PkFromCol;
  if pkCol >= 0 then
  begin
    if pkCol >= ColCount then Exit;
  end
  else
  begin
    if H.PkLen > 0 then pkPtr := B + H.PkOff
    else pkPtr := B;
  end;

  p := H.ColOff;
  for i := 0 to ColCount - 1 do
  begin
    if p >= Len then Exit;
    ct := B[p]; Inc(p);
    if not VdbRowColLen(B, Len, p, H.Ext, vl) then Exit;
    if vl = -1 then
    begin
      Vals[i] := '';
      if i = pkCol then Exit;   // pk NULL olamaz
      Continue;
    end;
    if (vl < 0) or (p + vl > Len) then Exit;
    src := B + p;

    // PK kolonu: hash icin kaynak goster
    if i = pkCol then
    begin
      case ct of
        VCT_INT:
          begin
            if not VDbIntFromPayload(src, vl, iv) then Exit;
            pkLen := VdbIntToDecBuf(iv, pkBuf);
            if pkLen <= 0 then Exit;
            pkPtr := @pkBuf[0];
            VdbBytesToStr(Vals[i], @pkBuf[0], pkLen); // P-97a + P-107
            Inc(p, vl);
            Continue;
          end;
        VCT_FLOAT, VCT_BOOL: Exit;
      else
        begin
          pkPtr := src;
          pkLen := vl;
        end;
      end;
    end;

    // Dogrudan decode
    case ct of
      VCT_INT:
        begin
          if VDbIntFromPayload(src, vl, iv) then
            VdbIntToStrTo(Vals[i], iv)
          else
            Vals[i] := '';
        end;
      VCT_FLOAT:
        begin Move(src^, fv, 8); Vals[i] := VDbFloatToStr(fv); end;
      VCT_BOOL:
        begin Vals[i] := BoolToStr(src^ <> 0, True); end;
    else
      begin
        if VDbColumnIsSealed(src, vl) then
        begin
          VdbBytesToStr(s, src, vl);   // P-107
          plain := VDbColumnOpen(H.TableId, i, VDbS2B(s));
          if ct = VCT_BLOB then Vals[i] := VDbB2S(plain, 0, Length(plain))
          else Vals[i] := UTF8Decode(VDbB2S(plain, 0, Length(plain)));
        end
        else if (ct = VCT_BLOB) or VdbPureAscii(src, vl) then
          VdbBytesToStr(Vals[i], src, vl)   // P-94 + P-107
        else
        begin
          VdbBytesToStr(s, src, vl);
          Vals[i] := UTF8Decode(s);
        end;
      end;
    end;
    Inc(p, vl);
  end;

  if pkCol >= 0 then
  begin
    if pkPtr = nil then Exit;   // pk cozulmedi
  end;
  KeyHash := VDbHashKeyBytes(HashPrefix, pkPtr, pkLen);
  Result := True;
end;

function VDbDecodeStreamRowP(B: PByte; Len, ColCount: Integer;
  HashPrefix: QWord; out TableId: Word; out KeyHash: QWord;
  var Vals: TStrArray): Boolean;
{ P-114: ince sarmalayici — managed local'lar LegacyP'ye tasindi.
  Ext satir yolunda agir stack frame (string/TBytes init/final) yok. }
begin
  if (B <> nil) and (Len >= 2) and (B[0] = $FF) and (B[1] = $FF) then
    Result := VDbDecodeStreamRowExtP(B, Len, ColCount, HashPrefix,
      TableId, KeyHash, Vals)
  else
    Result := VDbDecodeStreamRowLegacyP(B, Len, ColCount, HashPrefix,
      TableId, KeyHash, Vals);
end;

function VDbRowTagOf(PlainValue: PByte; ValueLen: Integer): Integer;
// R-26 (2026-10-15): KV katmanina verdigimiz TABLO ID cozucusu.
// P-38: PByte + uzunluk — TBytes refcount'u tetiklemez.
begin
  Result := -1;
  if (PlainValue = nil) or (ValueLen < 2) then Exit;
  // sema kaydi ('VSCH1') satir degildir; ilk iki bayti rastgele bir
  // tablo id'sine denk gelebilir -> mutlaka -1 yap.
  // Hizli on eleme: satirlarin neredeyse tamami $FF $FF ile baslar; sema
  // imzasi 'V' ('S') ile basladigindan CompareMem cagrisi atlanir.
  if (PlainValue[0] = Ord('V')) and (PlainValue[1] = Ord('S')) and
     (ValueLen >= Length(VDB_SCHEMA_TAG)) and
     CompareMem(PlainValue, @VDB_SCHEMA_TAG[1], Length(VDB_SCHEMA_TAG)) then
    Exit;
  // ReadU16 ile birebir ayni hesap; v3.11: v2 govdede tablo kimligi 2. sozcukte
  if ((Integer(PlainValue[0]) or (Integer(PlainValue[1]) shl 8)) = Integer(VDB_ROW_EXT)) and
     (ValueLen < 4) then Exit;   // isaret var ama basligin devami yok: satir degil
  Result := Integer(PlainValue[0]) or (Integer(PlainValue[1]) shl 8);
  if Result = Integer(VDB_ROW_EXT) then
    Result := Integer(PlainValue[2]) or (Integer(PlainValue[3]) shl 8);
end;

{ TVTableDb }

constructor TVTableDb.Create(AKv: TVDb);
begin
  inherited Create;
  FKv := AKv;
  FKvB := TVDbBackendV2.Create(FKv);
  // R-26: KV katmanina tablo-id cozucusunu ver. Boylece Recover, zaten
  // CRC icin okudugu her kayittan tablo id'yi bedava cikarir ve tablo
  // taramalari diger tablolarin kayitlarini OKUMAZ.
  FKvB.SetRowTagFunc(@VDbRowTagOf);
  InitCore;
end;

{ Sprint 2.7 (2026-10-24): motoru dogrudan arayuzden alan kurucu. `Kv` nil
  kalir: v3 sayfa motorunda v2'ye ozgu cekirdek islemler (Verify/Backup/
  arsiv/replication) yoktur; onlari kullanan yollar v3'te cagrilmamalidir. }
{ SKILL9 (Fix 2b): motor geri cagrimi. YALNIZCA sayac artirir; bu
  noktada motor kilitleri tutuluyor, I/O veya kilit alma kilitlenme
  yaratirdi. Katalog tazeleme bir sonraki YAZMA kilidinde yapilir. }
procedure TVdbStoreRefreshThunk(User: Pointer);
begin
  if User <> nil then
    TVTableDb(User).NoteStoreRefreshed;
end;

constructor TVTableDb.CreateBackend(const ABackend: IVDbBackend);
begin
  inherited Create;
  if ABackend = nil then
    raise EVDbException.Create(ecInvalidArgument,
      'TVTableDb.CreateBackend: backend nil');
  FKv := nil;
  FKvB := ABackend;
  FKvB.SetRowTagFunc(@VDbRowTagOf);
  InitCore;
  { SKILL9 (Fix 2b): v3 motoru tam tazeleme bildirimini destekliyorsa
    baglan. v2 bu arayuzu uygulamaz; nil kalir (davranis degismez). }
  if Supports(ABackend, IVDbStoreRefreshNotify, FRefreshNotify) then
    FRefreshNotify.SetFullRefreshHandler(@TVdbStoreRefreshThunk, Self);
end;

procedure TVTableDb.NoteStoreRefreshed;
begin
  InterlockedIncrement(FStoreRefreshGen);
end;

procedure TVTableDb.InitCore;
begin
  { SKILL9 (Fix 2b): nesil sayaclari. -1 = "katalog kesin bayat". }
  FStoreRefreshGen := 0;
  FSchemaLoadedGen := 0;
  FLock := TMultiReadExclusiveWriteSynchronizer.Create;
  FTables := TDictionary<string, TTableDef>.Create;
  FById := TDictionary<Word, string>.Create;
  FMemIdx := TDictionary<Int64, TIdxEntries>.Create;
  FSkipIdx := TDictionary<Int64, TIdxSkip>.Create;
  FRetiredSkips := TList<TIdxSkip>.Create;
  FMemStamp := TDictionary<Int64, Int64>.Create;
  FFunctions := TDictionary<string, TFunctionDef>.Create;
  FProcedures := TDictionary<string, TFunctionDef>.Create;
  FTriggers := TDictionary<string, TTriggerDef>.Create;
  FDeferredRows := TList<string>.Create;
  FDeferredRowSids := TList<Cardinal>.Create;   // R2-B-3
  FDeferred := False;
  FRowLocks := TDictionary<string, Cardinal>.Create;   // F-41
  FRowLockCs := TCriticalSection.Create;
  // R-18: rol/izin kataloglari semada tasinir
  FRoles := TDictionary<string, TRoleDef>.Create;
  FGrants := TList<TGrantDef>.Create;
  FCurrentRole := '';
  FRoleBySession := TDictionary<Cardinal, string>.Create;   // v3.58
  // F-46 (SKILL6 02): principal -> SQL rol eslemesi, oturum basina.
  FUserBySession := TDictionary<Cardinal, string>.Create;
  FBaseRoleBySession := TDictionary<Cardinal, string>.Create;
  FRlsOn := TDictionary<string, Boolean>.Create;   // R-19
  FPolicies := TList<TPolicyDef>.Create;
  FIdxOps := TDictionary<Int64, TList<TIdxOp>>.Create;
  FIdxCtype := TDictionary<Int64, Byte>.Create;
  FDiskIdx := TDictionary<Int64, TDixHolder>.Create;   // SKILL12
  FDixNeedRebuild := TDictionary<Int64, Boolean>.Create;   // SKILL31 §2
  FDiskIdxHits := 0;      // SKILL12
  FDiskIdxBuilds := 0;    // SKILL12
  FIdxUniq := TDictionary<Int64, TDictionary<string, string>>.Create;
  FIdxDirty := TList<Int64>.Create;
  FIdxDirtyGen := 0;                        // R2-B-4: nesil sayaci
  FLastDirtyGen := 0;                       // R2-B-4: onbellek nesli
  FIdxCs := TCriticalSection.Create;        // B-02: yaprak kilit
  FIdxBuildCs := TCriticalSection.Create;   // B-02: tembel insa kilidi
  FPkIdx := TDictionary<Word, TIdxEntries>.Create;
  FPkIdxDirty := TDictionary<Word, Boolean>.Create;
  FPkOrd := TDictionary<Word, TPkOrdCache>.Create;
  FAutoInc := TDictionary<Word, Int64>.Create;   // P-17a
  FConcCs := TCriticalSection.Create;           // P-129: conc defter kilidi
  FConcBuilders := TList<TVdbConcRec>.Create;   // R-22 Full
  FSchemaDirty := False;
  FNextId := 1;
  FSnapActive := False;
  FSnapOwner := 0;      // R2-B-3
  FSnapTables := nil;
  FSnapById := nil;
  FSnapAutoInc := nil;   // P-17a
  FSnapNextId := 1;
  FSnapDirty := False;
  FSavepoints := TList<TVTableSavepoint>.Create;   // v3.2
  FSavepointsOwner := 0;   // R2-B-3
  ResetBatchTableCache;
end;

destructor TVTableDb.Destroy;
var
  fdef: TFunctionDef;
  i: Integer;
begin
  { SKILL9 (Fix 9by): kanca tarayicisindan ONCE cikar; bundan sonra bu
    nesne uzerinde denetim cagrilmaz (serbest bellek erisimi olmaz). }
  VDbUnregisterDeferredTv(Self);
  { SKILL9 (Fix 2b): motor kancasini birak (cift kapanisa karsi guvenli). }
  if FRefreshNotify <> nil then
  begin
    FRefreshNotify.SetFullRefreshHandler(nil, nil);
    FRefreshNotify := nil;
  end;
  StopConcBuilders;   // R-22: surmekte olan insalar durdurulur (INVALID kalir)
  // SKILL30 §1: Close cagrilmadan yikilan oturumlarda (test/kapanis yolu)
  // ertelenmis disk indeksi yazimlari burada durabil hale getirilir.
  try
    FlushDurableDiskIdx;
  except
  end;
  try
    RebuildPendingDiskIdx;
  except
  end;
  // Yikimda sahiplik engeli uygulanmaz: kaynaklar her durumda serbest kalmali.
  FSnapOwner := 0;
  ClearSchemaSnapshot;
  FSavepointsOwner := 0;   // R2-B-3: yikimda engel uygulanmaz
  ClearSavepoints;    // v3.2
  FSavepoints.Free;
  FreeAllTriggers;   // F-36: govde AST'leri serbest birakilir
  FDeferredRows.Free;   // R-11
  FDeferredRowSids.Free;   // R2-B-3
  FRowLocks.Free;       // F-41
  FRowLockCs.Free;
  FRoles.Free;          // R-18
  FGrants.Free;
  FRoleBySession.Free;  // v3.58
  FUserBySession.Free;          // F-46
  FBaseRoleBySession.Free;      // F-46
  FRlsOn.Free;          // R-19
  FPolicies.Free;
  FTables.Free;
  FById.Free;
  { B-8: katalogda KALAN fonksiyon/prosedur govdeleri ve varsayilan
    arguman ifadeleri yikimda birakilir (DropFunction/DropProcedure ile
    ayni sahiplik kurali; ONCEDEN yalniz sozluk nesnesi birakiliyordu). }
  for fdef in FFunctions.Values do
  begin
    fdef.Body.Free;
    for i := 0 to High(fdef.Parameters) do
      fdef.Parameters[i].DefaultExpr.Free;
  end;
  for fdef in FProcedures.Values do
  begin
    fdef.Body.Free;
    for i := 0 to High(fdef.Parameters) do
      fdef.Parameters[i].DefaultExpr.Free;
  end;
  FFunctions.Free;
  FProcedures.Free;
  FTriggers.Free;
  FreeIdxSkips;
  if FRetiredSkips <> nil then
  begin
    for i := 0 to FRetiredSkips.Count - 1 do FRetiredSkips[i]._Release;
    FRetiredSkips.Free;
  end;
  FSkipIdx.Free;    // B-2: sozluk nesnesi de serbest birakilir
  FreeDiskIdx;      // SKILL12: acik disk agaclari birakilir (commit ETMEZ)
  FDiskIdx.Free;    // SKILL12: sozluk nesnesi
  FDixNeedRebuild.Free;   // SKILL31 §2
  FMemIdx.Free;
  FMemStamp.Free;
  FreeIdxPend;      // TList'leri serbest birakir
  FIdxOps.Free;
  FIdxCtype.Free;
  FreeIdxUniqMaps;
  FIdxUniq.Free;    // B-2: sozluk nesnesi de serbest birakilir
  FIdxDirty.Free;
  FPkIdx.Free;
  FPkIdxDirty.Free;
  PkOrdInvalidateAll;
  FPkOrd.Free;
  FAutoInc.Free;   // P-17a
  FConcBuilders.Free;   // R-22 Full
  FConcCs.Free;         // P-129
  FIdxCs.Free;          // B-02
  FIdxBuildCs.Free;     // B-02
  FLock.Free;
  { 2026-10-25: MOTOR REFERANSI BIRAKILMALI. v3 backend dosyayi (bayt-araligi
    kilidiyle) acik tutar. Yalnizca `Be := nil` yetmez: TVTableDb de arayuzu
    tutuyordu ve serbest birakmadigi icin dosya kapanmiyor, ayni surecte
    yeniden acma "dosya kullanimda" hatasi veriyordu. v2 adaptorunde de
    ayni sekilde nesne sizintisi olusuyordu. FKv (v2 cekirdegi) SAHIPLI
    DEGILDIR; burada serbest birakilmaz. }
  FKvB := nil;
  inherited;
end;

procedure TVTableDb.Lock;
begin
  { P-60: ExclusiveAccess modunda MREW kilidi atla — tek is parcacigi
    sozlesmesinde kilit gereksiz. }
  if FKvB.ExclusiveAccess then
  begin
    RefreshSchemaIfStoreRefreshed;
    Exit;
  end;
  FLock.BeginWrite;
  try
    { SKILL9 (Fix 2b): YAZMA kilidi alindiktan ve FLock TUTULURKEN sema
      tazelemesi yapilir. Bu noktada baska bir okuyucu/yazar yoktur;
      ReloadSchema sozlukleri guvenle degistirir. Hata halinde kilit
      birakilir (aksi halde oturum kilitli kalirdi). }
    RefreshSchemaIfStoreRefreshed;
  except
    FLock.EndWrite;
    raise;
  end;
end;

procedure TVTableDb.Unlock;
begin
  if FKvB.ExclusiveAccess then Exit;
  FLock.EndWrite;
end;

procedure TVTableDb.LockRead;
begin
  if FKvB.ExclusiveAccess then Exit;
  FLock.BeginRead;
end;

procedure TVTableDb.UnlockRead;
begin
  if FKvB.ExclusiveAccess then Exit;
  FLock.EndRead;
end;

function TVTableDb.SchemaPath: string;
begin
  Result := IncludeTrailingPathDelimiter(FDir) + 'schema.dat';
end;

procedure TVTableDb.LoadSchema;
var
  sl, parts, cp: TStringList;
  i, j, tries: Integer;
  t: TTableDef;
  s: string;
  b: TBytes;
  raw: RawByteString;
  bigFile: Boolean;
  { SKILL9 (Fix 2d): sema tazelemesi hata verirse eski katalogu geri kurmak
    icin gecici kopya (yalniz isaretci kopyasi; tablo tanimlari paylasilir). }
  oldTables: TDictionary<string, TTableDef>;
  oldById: TDictionary<Word, string>;
  { SKILL9 (Fix 2f): RBAC/RLS koleksiyonlari da ParseLines tarafindan
    DOLDURULUR; tazelemede geri kurulabilmeleri icin anlik goruntu. }
  oldRoles: TDictionary<string, TRoleDef>;
  oldRls: TDictionary<string, Boolean>;
  oldGrants: array of TGrantDef;
  oldPol: array of TPolicyDef;
  oldNext: Integer;
  kt: TPair<string, TTableDef>;
  kb: TPair<Word, string>;
  kr: TPair<string, TRoleDef>;
  kl: TPair<string, Boolean>;
  kt2: Integer;
  { SKILL23 soak900f T10: deneme siniri asilinca son GECICI istisna
    (mesgul / bayat / onbellek tazelenmeli) korunur ve AYNEN yukseltilir;
    ecSchemaCorrupt ile maskelenmez. }
  lastExcObj: TObject;
  lastE: Exception;

procedure ParseLines(Lines: TStrings);
     var
       li, lj, ci2, k2, k3, kp, kq: Integer;   // F-17: kp = '#' konumu, F-19: kq
       s2, rest: string;
       q1, q2, fl: Integer;
       ixName: string;          // F2-23: UNIQUE oneki ayiklanir
       ixLine: string;          // F-17: #bolunesi ayiklanmis indeks satiri
       ixPred: string;          // F-17: PARTIAL indeks kosulu
       inclTxt: string;         // F-19: INCLUDE listesi metni
       incs: TStrArray;         // F-19: parcalanmis INCLUDE kolonlari
       gs, cs, fs: TStrArray;
       rd: TRoleDef;          // R-18
       kn: string;              // R-19
    gd: TGrantDef;         // R-18
    pd: TPolicyDef;        // R-19
    tq: TTableDef;         // R-13 Full: #Q bolme tanimi
    gi, ci3, fi: Integer;
    c3: TStrArray;
    f3: TStrArray;

  function Split(const X: string; D: Char): TStrArray;
  var
    r, p: string;
    qq: Integer;
  begin
    SetLength(Result, 0);
    r := X;
    while r <> '' do
    begin
      qq := Pos(D, r);
      if qq > 0 then begin p := Copy(r, 1, qq - 1); r := Copy(r, qq + 1, 99999); end
      else begin p := r; r := ''; end;
      SetLength(Result, Length(Result) + 1);
      Result[High(Result)] := p;
    end;
  end;

  begin
    for li := 0 to Lines.Count - 1 do
    begin
      s := Trim(Lines[li]);
      if s = '' then Continue;
      // F2-13: BOZUK SATIR sessizce ATLANIYORDU. Sema kaydi tek kayit
      // halinde tutuldugu icin atlanan satir tabloyu/KOLONU/FK'yi
      // kaybolma anlamina geliyor; sonraki INSERT'ler "kolon yok" ile
      // kacar ya daha kotusu sessizce yanlis sonuc uretir. Artik hata.
      // R-18: RBAC satirlari '#R' (rol) ve '#G' (izin) onekiyle gelir.
      // Diger '#' satirlari yorumdur ve atlanir.
      if s[1] = '#' then
      begin
        if (Length(s) > 2) and (s[2] = 'R') and (s[1] = '#') then
        begin
          parts.DelimitedText := s;
          if (parts.Count >= 3) and (CompareText(parts[0], '#R') = 0) then
          begin
            rd.Name := VDbNorm(parts[1]);
            rd.Super := (parts[2] = '1');
            FRoles.AddOrSetValue(rd.Name, rd);
          end;
        end
        else if (Length(s) > 2) and (CompareText(Copy(s, 1, 2), '#G') = 0) then
        begin
          parts.DelimitedText := s;
          if parts.Count >= 4 then
          begin
            gd.Table := VDbNorm(parts[1]);
            gd.Priv := Byte(StrToIntDef(parts[2], 0));
            gd.Role := VDbNorm(parts[3]);
            FGrants.Add(gd);
          end;
        end
        // R-19: #L = tablo adi | RLS acik mi (0/1)
        else if (Length(s) > 2) and (CompareText(Copy(s, 1, 2), '#L') = 0) then
        begin
          parts.DelimitedText := s;
          if parts.Count >= 3 then
          begin
            kn := VDbNorm(parts[1]);
            FRlsOn.Add(kn, parts[2] = '1');  // FPC 3.2.2 ICE workaround: AddOrSetValue -> Add (may raise if exists)
          end;
        end
        // R-19: #P = tablo | politika adi | cmd | using(hex) | check(hex)
        else if (Length(s) > 2) and (CompareText(Copy(s, 1, 2), '#P') = 0) then
        begin
          parts.DelimitedText := s;
          if parts.Count >= 5 then
          begin
            pd.Table := VDbNorm(parts[1]);
            pd.Name := VDbNorm(parts[2]);
            pd.Cmd := Byte(StrToIntDef(parts[3], 0));
            pd.UsingText := HexFld(parts[4]);
            pd.CheckText := HexFld(parts[5]);
            FPolicies.Add(pd);
          end;
        end
        // R-13 Full: #Q = tablo | bolme tipi | kolon | hex degerler (virgulle).
        // Tablo satiri (#Q'den once yazilir) zaten islendigi icin burada
        // tanim GUNCELLENIR. Eski semalarda #Q yoktur -> bolunmemis kalir.
        else if (Length(s) > 2) and (CompareText(Copy(s, 1, 2), '#Q') = 0) then
        begin
          parts.DelimitedText := s;
          if parts.Count >= 4 then
          begin
            tq := Default(TTableDef);
            if FTables.TryGetValue(VDbNorm(parts[1]), tq) then
            begin
              tq.PartType := UpperCase(parts[2]);
              tq.PartCol := VDbNorm(parts[3]);
              SetLength(tq.PartVals, 0);
              if parts.Count >= 5 then
              begin
                cp.DelimitedText := parts[4];
                for lj := 0 to cp.Count - 1 do
                  if cp[lj] <> '' then
                  begin
                    SetLength(tq.PartVals, Length(tq.PartVals) + 1);
                    tq.PartVals[High(tq.PartVals)] := HexFld(cp[lj]);
                  end;
              end;
              FTables.AddOrSetValue(VDbNorm(parts[1]), tq);
            end;
          end;
        end
        // R2-D-YENI-2: #M = tablo | hex(SelectText). Tablo satiri bundan
        // ONCE yazilir; burada tanim GUNCELLENIR. Eski semalarda #M yoktur.
        else if (Length(s) > 2) and (CompareText(Copy(s, 1, 2), '#M') = 0) then
        begin
          parts.DelimitedText := s;
          if parts.Count >= 3 then
          begin
            tq := Default(TTableDef);
            if FTables.TryGetValue(VDbNorm(parts[1]), tq) then
            begin
              tq.IsMaterializedView := True;
              tq.SelectText := HexFld(parts[2]);
              tq.SelectStmt := nil;   // AST pointer kalici degil
              FTables.AddOrSetValue(VDbNorm(parts[1]), tq);
            end;
          end;
        end
        // v3.71 / SKILL6 03 (F-49, 2c): #N = tablo (gercek NULL tasiyor).
        // Eski semalarda yoktur -> HasNulls False kalir.
        else if (Length(s) > 2) and (CompareText(Copy(s, 1, 2), '#N') = 0) then
        begin
          parts.DelimitedText := s;
          if parts.Count >= 2 then
          begin
            tq := Default(TTableDef);
            if FTables.TryGetValue(VDbNorm(parts[1]), tq) then
            begin
              tq.HasNulls := True;
              FTables.AddOrSetValue(VDbNorm(parts[1]), tq);
            end;
          end;
        end;
        Continue;
      end;
      parts.DelimitedText := s;
      if parts.Count < 5 then
        raise EVDbException.CreateFmt(ecSchemaCorrupt,
          'VDb: sema kaydi bozuk (satir %d, beklenen >=5 alan, bulunan %d): %s',
          [li + 1, parts.Count, Copy(s, 1, 60)]);
      if not TryStrToInt(parts[0], k2) then
        raise EVDbException.CreateFmt(ecSchemaCorrupt,
          'VDb: sema kaydi tablo kimligi sayi degil (satir %d): %s',
          [li + 1, Copy(parts[0], 1, 30)]);
      // R-17/load fix: yerel kayit TAM sifirlanmali. Aksi halde IsView /
      // IsMaterializedView / SelectStmt / FRowEstimate gibi yonetilmeyen
      // alanlar YIGIN COPU tasir; reopen sonrasi normal tablo yanlislikla
      // "view" sayilir ("view tanimi ayristirilamadi veya bos: <tablo>").
      t := Default(TTableDef);
      t.TableId := Word(StrToIntDef(parts[0], 0));
      // v3.11: $FFFF satir govdesi isaretidir; boyle bir tablo kimligi
      // varsa satirlar yanlis cozulur. Sessiz yanlis sonuc yerine acik hata.
      if t.TableId = VDB_ROW_EXT then
        raise EVDbException.CreateFmt(ecSchemaCorrupt,
          'VDb: sema kaydi gecersiz tablo kimligi (satir %d): %d',
          [li + 1, t.TableId]);
      t.Name := VDbNorm(parts[1]);
      t.PkIndex := StrToIntDef(parts[2], -1);
      t.AutoInc := StrToInt64Def(parts[3], 0);
      cp.DelimitedText := parts[4];
      SetLength(t.Cols, cp.Count);
      for lj := 0 to cp.Count - 1 do
      begin
        // ad:tip[:bayrak[:hexdef]] (bayrak bit0=NOT NULL, bit1=UNIQUE)
        t.Cols[lj].NotNull := False;
        t.Cols[lj].Unique := False;
        t.Cols[lj].HasDef := False;
        t.Cols[lj].Def := '';
        t.Cols[lj].Collate := '';   // R-20
        t.Cols[lj].Generated := False;   // M10
        t.Cols[lj].GenExpr := '';
        t.Cols[lj].Identity := 0;        // M10: IDENTITY
        t.Cols[lj].VecDim := 0;          // M4: VECTOR(n)
        t.Cols[lj].Encrypted := False;   // M6
        t.Cols[lj].ColKeyId := 0;
        if Pos(':', cp[lj]) > 0 then
        begin
          s2 := cp[lj];
          q1 := Pos(':', s2);
          t.Cols[lj].Name := VDbNorm(Copy(s2, 1, q1 - 1));
          rest := Copy(s2, q1 + 1, 999);
          q2 := Pos(':', rest);
          if q2 > 0 then
          begin
            t.Cols[lj].Ctype := Byte(StrToIntDef(Copy(rest, 1, q2 - 1), 2));
            rest := Copy(rest, q2 + 1, 999);
            q2 := Pos(':', rest);
            if q2 > 0 then
            begin
              fl := StrToIntDef(Copy(rest, 1, q2 - 1), 0);
              rest := Copy(rest, q2 + 1, 9999);
              q1 := Pos(':', rest);
              if q1 > 0 then
              begin
                // R-20: ad:tip:bayrak:hexdef:collation
                // hexdef BOS olabilir (varsayilan deger yok, collation var)
                if q1 > 1 then
                begin
                  t.Cols[lj].HasDef := True;
                  t.Cols[lj].Def := string(VDbUnhex(Copy(rest, 1, q1 - 1)));
                end;
                // M10: 5. alan collation, 6. alan hex(GENERATED ifadesi).
                s2 := Copy(rest, q1 + 1, 999);
                q2 := Pos(':', s2);
                if q2 > 0 then
                begin
                  t.Cols[lj].Collate := Copy(s2, 1, q2 - 1);
                  if q2 < Length(s2) then
                    t.Cols[lj].GenExpr := string(VDbUnhex(Copy(s2, q2 + 1, 999)));
                end
                else
                  t.Cols[lj].Collate := s2;
                t.Cols[lj].Generated := t.Cols[lj].GenExpr <> '';
              end
              else
              begin
                // eski bicim: ad:tip:bayrak:hexdef
                t.Cols[lj].HasDef := True;
                t.Cols[lj].Def := string(VDbUnhex(rest));
              end;
            end
            else
              fl := StrToIntDef(rest, 0);
            t.Cols[lj].NotNull := (fl and 1) <> 0;
            t.Cols[lj].Unique := (fl and 2) <> 0;
            // M10: IDENTITY bayraklari (eski semalarda bitler 0 -> normal).
            if (fl and 4) <> 0 then t.Cols[lj].Identity := 1
            else if (fl and 8) <> 0 then t.Cols[lj].Identity := 2
            else t.Cols[lj].Identity := 0;
            // M4: VECTOR(n) boyutu bayrak ust baytlarinda.
            t.Cols[lj].VecDim := (fl shr 8) and $FF;
            // M6: kolon sifreleme bayragi (16. bit).
            t.Cols[lj].Encrypted := (fl and 16) <> 0;
            // SKILL14: DECIMAL(p,s) ust baytlarda (16-23 = p, 24-31 = s).
            // Eski semalarda bu bitler 0'dir ve DECIMAL kolonu da yoktur.
            t.Cols[lj].Prec := (fl shr 16) and $FF;
            t.Cols[lj].Scale := (fl shr 24) and $FF;
          end
          else
            t.Cols[lj].Ctype := Byte(StrToIntDef(rest, 2));
        end
        else begin t.Cols[lj].Name := VDbNorm(cp[lj]); t.Cols[lj].Ctype := VCT_STR; end;
      end;
      // 6. bolum: indexler (yoksa bos, eski kataloglarla uyumlu)
      SetLength(t.Idx, 0);
      if parts.Count >= 6 then
      begin
        cp.DelimitedText := parts[5];
        for lj := 0 to cp.Count - 1 do
          if Pos(':', cp[lj]) > 0 then
          begin
            // "ad:kolon1[:kolon2...][#hex(predicate)][|hex(expr)]" -> indeks
            // F2-23: "!" oneki UNIQUE bayragini tasir (yoksa UNIQUE degil).
            // F-17: sondaki "#hex(...)" PARTIAL indeks kosulunu tasir.
            // F-18: onundaki "|hex(...)" EXPRESSION indeksini tasir.
            SetLength(t.Idx, Length(t.Idx) + 1);
            ixLine := cp[lj];
            ixPred := '';
            // F-17: sondaki "#hex(...)" PARTIAL indeks kosulunu tasir.
            // (F-18 ifade indeksi ':' sonrasinda '@' onekiyle DUZ metin
            //  olarak saklanir; desteklenen ifade dilinde ':', '#' ve '|'
            //  karakterleri geciemedigi icin hex'e gerek yoktur.)
            kp := Pos('#', ixLine);
            if kp > 0 then
            begin
              ixPred := VDbUnhex(Copy(ixLine, kp + 1, MaxInt));
              ixLine := Copy(ixLine, 1, kp - 1);
            end;
            ixName := Copy(ixLine, 1, Pos(':', ixLine) - 1);
            t.Idx[High(t.Idx)].Uniq := (Copy(ixName, 1, 1) = '!');
            if t.Idx[High(t.Idx)].Uniq then
              ixName := Copy(ixName, 2, MaxInt);
            // R-22 Full: '!' sonrasi '?' oneki INVALID bayragini tasir
            // (concurrent insa yarida kalmis / suruyor).
            t.Idx[High(t.Idx)].Invalid := (Copy(ixName, 1, 1) = '?');
            if t.Idx[High(t.Idx)].Invalid then
              ixName := Copy(ixName, 2, MaxInt);
            t.Idx[High(t.Idx)].Name := VDbNorm(ixName);
            t.Idx[High(t.Idx)].Predicate := ixPred;   // F-17
            SetLength(t.Idx[High(t.Idx)].Cols, 0);
            t.Idx[High(t.Idx)].ExprText := '';        // F-18
            t.Idx[High(t.Idx)].Incl := nil;          // F-19
            // F-19: '$' ile INCLUDE listesi. Once '#'(predicate) ayrildi;
            // ifade indeksi ise ':@' ile baslar ve INCLUDE tasimaz.
            kp := Pos('$', ixLine);
            if kp > 0 then
            begin
              inclTxt := Copy(ixLine, kp + 1, MaxInt);
              ixLine := Copy(ixLine, 1, kp - 1);
              if inclTxt <> '' then
              begin
                incs := Split(inclTxt, ';');
                for kq := 0 to High(incs) do
                  if incs[kq] <> '' then
                  begin
                    ci2 := FindCol(t, incs[kq]);
                    if ci2 >= 0 then
                    begin
                      SetLength(t.Idx[High(t.Idx)].Incl,
                        Length(t.Idx[High(t.Idx)].Incl) + 1);
                      t.Idx[High(t.Idx)].Incl[
                        High(t.Idx[High(t.Idx)].Incl)] := ci2;
                    end;
                  end;
              end;
            end;
            k2 := Pos(':', ixLine);
            if (k2 > 0) and (Copy(ixLine, k2 + 1, 1) = '@') then
            begin
              // F-18: ifade indeksi — kolon listesini cozmeye calisma
              t.Idx[High(t.Idx)].ExprText :=
                Copy(ixLine, k2 + 2, MaxInt);
              t.Idx[High(t.Idx)].Col := -1;
            end
            else
            begin
              while k2 > 0 do
              begin
                k3 := Pos(':', ixLine, k2 + 1);
                if k3 > 0 then
                  ci2 := FindCol(t, Copy(ixLine, k2 + 1, k3 - k2 - 1))
                else
                  ci2 := FindCol(t, Copy(ixLine, k2 + 1, 999));
                if ci2 >= 0 then
                begin
                  SetLength(t.Idx[High(t.Idx)].Cols,
                    Length(t.Idx[High(t.Idx)].Cols) + 1);
                  t.Idx[High(t.Idx)].Cols[High(t.Idx[High(t.Idx)].Cols)] := ci2;
                end;
                k2 := k3;
              end;
              if Length(t.Idx[High(t.Idx)].Cols) > 0 then
                t.Idx[High(t.Idx)].Col := t.Idx[High(t.Idx)].Cols[0]
              else
                // taninmayan kolon: bu indeksi at
                SetLength(t.Idx, Length(t.Idx) - 1);
            end;
          end;
      end;
      // 7. bolum: checks (grup;grup / kosul&kosul / col,op,hexval)
      SetLength(t.Checks, 0);
      if parts.Count >= 7 then
      begin
        gs := Split(parts[6], ';');
        for gi := 0 to High(gs) do
        begin
          if gs[gi] = '' then Continue;
          cs := Split(gs[gi], '&');
          SetLength(t.Checks, Length(t.Checks) + 1);
          SetLength(t.Checks[High(t.Checks)], Length(cs));
          for ci3 := 0 to High(cs) do
          begin
            c3 := Split(cs[ci3], ',');
            if Length(c3) <> 3 then
              raise EVDbException.Create(ecSchemaCorrupt, 'katalog checks bozuk');
            t.Checks[High(t.Checks)][ci3].Col := StrToIntDef(c3[0], -1);
            t.Checks[High(t.Checks)][ci3].Op := c3[1];
            t.Checks[High(t.Checks)][ci3].Val := string(VDbUnhex(c3[2]));
            if (t.Checks[High(t.Checks)][ci3].Col < 0) or
               (t.Checks[High(t.Checks)][ci3].Col >= Length(t.Cols)) then
              raise EVDbException.Create(ecSchemaCorrupt, 'katalog checks kolon disi');
            // tip semada saklanmaz; kolon tanimindan turetilir
            t.Checks[High(t.Checks)][ci3].Ctype := t.Cols[t.Checks[High(t.Checks)][ci3].Col].Ctype;
          end;
        end;
      end;
      // 8. bolum: fk (col:reftable:refcol,...)
      SetLength(t.Fks, 0);
      if parts.Count >= 8 then
      begin
        fs := Split(parts[7], ',');
        for fi := 0 to High(fs) do
        begin
          if fs[fi] = '' then Continue;
          f3 := Split(fs[fi], ':');
          // 3 alan (eski), 5 alan (ondelete:onupdate) veya
          // 6 alan (+deferrable, R-11) kabul edilir
          if (Length(f3) <> 3) and (Length(f3) <> 5) and (Length(f3) <> 6) then
            raise EVDbException.Create(ecSchemaCorrupt, 'katalog fk bozuk');
          SetLength(t.Fks, Length(t.Fks) + 1);
          t.Fks[High(t.Fks)].Col := StrToIntDef(f3[0], -1);
          t.Fks[High(t.Fks)].RefTable := VDbNorm(f3[1]);
          t.Fks[High(t.Fks)].RefCol := VDbNorm(f3[2]);
          if Length(f3) >= 5 then
          begin
            t.Fks[High(t.Fks)].OnDelete := VDbFkAction(f3[3]);
            t.Fks[High(t.Fks)].OnUpdate := VDbFkAction(f3[4]);
          end
          else
          begin
            t.Fks[High(t.Fks)].OnDelete := VDB_FK_RESTRICT;
            t.Fks[High(t.Fks)].OnUpdate := VDB_FK_RESTRICT;
          end;
          // R-11: 6. alan yoksa 0 (= NOT DEFERRABLE), eski sema korunur.
          t.Fks[High(t.Fks)].Deferrable := 0;
          if Length(f3) >= 6 then
            t.Fks[High(t.Fks)].Deferrable := Byte(StrToIntDef(f3[5], 0));
          if (t.Fks[High(t.Fks)].Col < 0) or
             (t.Fks[High(t.Fks)].Col >= Length(t.Cols)) then
            raise EVDbException.Create(ecSchemaCorrupt, 'katalog fk kolon disi');
        end;
      end;
      // M6: sifreli kolonlarin anahtar kimligini bagla. Anahtar dosyasi
      // yoksa sessizce duz metne dusmek yerine acikca hata ver.
      for lj := 0 to High(t.Cols) do
        if t.Cols[lj].Encrypted then
        begin
          if lj = t.PkIndex then
            raise EVDbException.Create(ecSchemaCorrupt,
              'PRIMARY KEY sifreli olamaz: ' + t.Name + '.' + t.Cols[lj].Name);
          if not (t.Cols[lj].Ctype in [VCT_STR, VCT_DATE, VCT_DATETIME,
            VCT_TIME, VCT_BLOB]) then
            raise EVDbException.Create(ecSchemaCorrupt,
              'sifreli kolon tipi gecersiz: ' + t.Name + '.' + t.Cols[lj].Name);
          if FKvB.ColumnKeyId = 0 then
            raise EVDbException.Create(ecIOError,
              'VDb: sifreli kolon var ama kolon anahtari yok: ' +
              FKvB.ColumnKeyPath);
          CheckColEncryption;
          t.Cols[lj].ColKeyId := FKvB.ColumnKeyId;
        end;
      FTables.AddOrSetValue(t.Name, t);
      FById.AddOrSetValue(t.TableId, t.Name);
      if t.TableId >= FNextId then FNextId := t.TableId + 1;
    end;
  end;

begin
  lastExcObj := nil;
  sl := TStringList.Create; parts := TStringList.Create; cp := TStringList.Create;
  try
    parts.Delimiter := '|'; parts.StrictDelimiter := True;
    cp.Delimiter := ','; cp.StrictDelimiter := True;
    // 1) katalog .odb icinde mi?
    { SKILL9 (Fix 2c): katalog kaydi okunurken baska bir oturumun tam
      tazelemesi ile yarisabilir; `FKvB.Get` bu durumda istisna degil
      "bulunamadi" doner. Dosya tek sayfadan buyukse katalog kaydinin
      GERCEKTEN var olmasi beklenir: sinirli sayida yeniden denenir. Yeni
      (bos) dosyada bekleme YOKTUR. }
    bigFile := FKvB.GetDataFileSize > 4096;
    tries := 0;
    SetLength(b, 0);
    while True do
    begin
      try
        if FKvB.Get(VDB_SCHEMA_KEY, b) and (Length(b) > Length(VDB_SCHEMA_TAG)) then
          Break;
      except
        on E: Exception do
        begin
          { SKILL9 (Fix 2g): 'mesgul' (paylasimli kilit alinamadi) yaninda
            BAYAT okuma da GECICIDIR: baska oturum checkpoint ettiyse disk
            imajinin LSN'i bu oturumun gorunumunden buyuktur (EVdbPageStale).
            Istisna, pinli bir cerceve yuzunden tazelemenin reddedilmesiyle
            yukselir; bu noktada pin birakilmistir, sonraki denemede
            tazeleme basarir. Baska hata maskelenmez; deneme siniri asilirsa
            hata acikca yukselir. Yeni (bos) dosyada bekleme YOKTUR. }
          if (not bigFile) or (tries >= 60) or
             ((Pos('mesgul', E.Message) = 0) and
              ((Pos('bayat: disk LSN', E.Message) = 0) or
               (Pos('onbellek tazelenmeli', E.Message) = 0))) then
            raise;
          { Son gecici hatayi sakla: deneme siniri asilirsa asagida
            AYNEN yukseltilir (soak900f T10: yutulan 'mesgul' yerine yanlis
            'sema katalogu okunamadi' firlatiliyordu). }
          if lastExcObj <> nil then lastExcObj.Free;
          lastExcObj := TObject(AcquireExceptionObject);
        end;
      end;
      Inc(tries);
      if (not bigFile) or (tries >= 60) then Break;
      Sleep(2);
    end;
    if Length(b) > Length(VDB_SCHEMA_TAG) then
    begin
      SetLength(raw, Length(b));
      Move(b[0], raw[1], Length(b));
      if Copy(raw, 1, Length(VDB_SCHEMA_TAG)) = VDB_SCHEMA_TAG then
      begin
        sl.Text := Copy(raw, Length(VDB_SCHEMA_TAG) + 2, MaxInt);
        { SKILL9 (Fix 2d): mutasyon (Clear + Parse) HATA OLURSA eski sema
          geri kurulur; onbellek yarim katalogla kalmaz. }
        oldTables := TDictionary<string, TTableDef>.Create;
        oldById := TDictionary<Word, string>.Create;
        oldRoles := TDictionary<string, TRoleDef>.Create;
        oldRls := TDictionary<string, Boolean>.Create;
        SetLength(oldGrants, FGrants.Count);
        for kt2 := 0 to High(oldGrants) do oldGrants[kt2] := FGrants[kt2];
        SetLength(oldPol, FPolicies.Count);
        for kt2 := 0 to High(oldPol) do oldPol[kt2] := FPolicies[kt2];
        try
          for kt in FTables do oldTables.AddOrSetValue(kt.Key, kt.Value);
          for kb in FById do oldById.AddOrSetValue(kb.Key, kb.Value);
          for kr in FRoles do oldRoles.AddOrSetValue(kr.Key, kr.Value);
          for kl in FRlsOn do oldRls.AddOrSetValue(kl.Key, kl.Value);
          oldNext := FNextId;
          try
            FTables.Clear; FById.Clear; FNextId := 1;
            { SKILL9 (Fix 2f): RBAC/RLS koleksiyonlari da TEMIZLENMELI.
              ParseLines bunlari eklemeli doldurur; temizlenmezse tazeleme
              ikinci kez ayni anahtari ekler ve FRlsOn.Add
              'EListError: Duplicates not allowed in dictionary' atar
              (sql_authorization AU2/AU5/AU7 FAIL'inin kok nedeni), ayrica
              FPolicies/FGrants cogalir. }
            FRoles.Clear; FGrants.Clear; FRlsOn.Clear; FPolicies.Clear;
            FOpenTDefValid := False;   // B-4: sema yeniden yuklendi
            SetLength(FIntentDrop, 0);
            ParseLines(sl);
          except
            FTables.Clear; FById.Clear;
            for kt in oldTables do FTables.AddOrSetValue(kt.Key, kt.Value);
            for kb in oldById do FById.AddOrSetValue(kb.Key, kb.Value);
            FRoles.Clear; FGrants.Clear; FRlsOn.Clear; FPolicies.Clear;
            for kr in oldRoles do FRoles.AddOrSetValue(kr.Key, kr.Value);
            for kl in oldRls do FRlsOn.AddOrSetValue(kl.Key, kl.Value);
            for kt2 := 0 to High(oldGrants) do FGrants.Add(oldGrants[kt2]);
            for kt2 := 0 to High(oldPol) do FPolicies.Add(oldPol[kt2]);
            FNextId := oldNext;
            raise;
          end;
        finally
          oldTables.Free; oldById.Free; oldRoles.Free; oldRls.Free;
        end;
        Exit;
      end;
    end;
    // 2) eski surum tasiyici: schema.dat varsa ice aktar
    if not FileExists(SchemaPath) then
    begin
      { SKILL9 (Fix 2c): dosya tek sayfadan buyukse katalog kaydinin
        GERCEKTEN var olmasi gerekir (tablo olusturmak katalogu yazar).
        Buraya kadar okunamadiysa sessizce BOS sema ile devam etmek
        "tablo yok" gibi yanlis durumlara yol acar; fail-closed hata
        verilir. Yeni/bos dosyada (bigFile False) sessiz donus korunur. }
      if bigFile then
      begin
        { Deneme siniri son gecici hata ile dolduysa ORIGINAL hatayi
          yukselt; aksi halde gercek katalog yoklugu/bozuklugu. }
        if lastExcObj <> nil then
        begin
          lastE := Exception(lastExcObj);
          lastExcObj := nil;
          raise lastE;
        end;
        raise EVDbException.Create(ecSchemaCorrupt,
          'sema katalogu okunamadi: dosya dolu ama katalog kaydi yok ' +
          '(bozuk katalog veya tazeleme yarisi)');
      end;
      { SKILL9 (Fix 9t): BOS katalog "kesin guncel" SAYILMAZ. Olculen:
        yazici oturum, ana oturumun DDL'i diske inmeden ONCE acildiysa bos
        katalogla aciliyor ve nesil degismedigi icin bir daha HIC
        tazelenmiyordu; 15 s boyunca 408 bin kez 'tablo yok: t'. -1 =
        "katalog kesin bayat" (bkz. Fix 2b): bir sonraki yazma kilidi
        katalogu yeniden yukler. Dolu katalogda bu isaret KULLANILMAZ. }
      FSchemaLoadedGen := -1;
      Exit;
    end;
    sl.LoadFromFile(SchemaPath);
    { SKILL9 (Fix 2d): Clear artik burada (okuma once yapilir). }
    FTables.Clear; FById.Clear; FNextId := 1;
    { SKILL9 (Fix 2f): RBAC/RLS de temizlenir (bkz. yukaridaki tazeleme
      yolu); aksi halde eski sema.dat ice aktariminda anahtarlar cogalir. }
    FRoles.Clear; FGrants.Clear; FRlsOn.Clear; FPolicies.Clear;
    FOpenTDefValid := False;
    SetLength(FIntentDrop, 0);
    ParseLines(sl);
    SaveSchema; // .odb icine yaz
    DeleteFile(SchemaPath); // tek dosya kalsin
  finally
    if lastExcObj <> nil then FreeAndNil(lastExcObj);
    sl.Free; parts.Free; cp.Free;
  end;
end;

procedure TVTableDb.SaveSchema;
var
  sl: TStringList;
  kv: TPair<string, TTableDef>;
  rv: TPair<string, TRoleDef>;   // R-18
  lv: TPair<string, Boolean>;     // R-19
  s, si, sc, sf: string;
  fl: Integer;
  i, j: Integer;
  raw: RawByteString;
  b: TBytes;
  order: TStrArray;      // TableId'e gore sirali tablo adlari
  n: TStrArray;
  nm: string;
  t: TTableDef;
  k, m: Integer;

  function FkAct(const S: string): string;
  // Bos/bozuk degerler RESTRICT olur (geriye uyum).
  begin
    if S = '' then Result := VDB_FK_RESTRICT else Result := S;
  end;

  function Bool01(B: Boolean): string;
  begin
    if B then Result := '1' else Result := '0';
  end;
begin
  // Guvenlik on kontrolu: bildigimiz tablolardan biri kaybolmus olabilir.
  GuardSchemaLoss;
  // SEMA SIRASI SABIT OLMALI. TDictionary uzerinde dogrudan dolasma
  // kararsiz sirada yaziyordu: ayni sema iki farkli .odb uretebiliyordu
  // (diff/otomatik test kararliligi bozulur). TableId sirasi kanonik.
  SetLength(n, FTables.Count);
  k := 0;
  for nm in FTables.Keys do begin n[k] := nm; Inc(k); end;
  SetLength(order, Length(n));
  for k := 0 to High(n) do
    if FTables.TryGetValue(n[k], t) then order[k] := IntToStr(t.TableId) + #1 + n[k]
    else order[k] := '999999' + #1 + n[k];
  VDbSortStrs(order);
  sl := TStringList.Create;
  try
    for k := 0 to High(order) do
    begin
      nm := Copy(order[k], Pos(#1, order[k]) + 1, 999);
      if not FTables.TryGetValue(nm, t) then Continue;
      kv.Key := nm; kv.Value := t;
      s := '';
      for i := 0 to High(kv.Value.Cols) do
      begin
        if i > 0 then s := s + ',';
        fl := 0;
        if kv.Value.Cols[i].NotNull then fl := fl or 1;
        if kv.Value.Cols[i].Unique then fl := fl or 2;
        // M10: IDENTITY modu bayrak bitlerinde (4=ALWAYS, 8=BY DEFAULT).
        if kv.Value.Cols[i].Identity = 1 then fl := fl or 4
        else if kv.Value.Cols[i].Identity = 2 then fl := fl or 8;
        // M4: VECTOR(n) boyutu bayrak ust baytlarinda (sema alan sayisi sabit).
        if kv.Value.Cols[i].VecDim > 0 then
          fl := fl or ((kv.Value.Cols[i].VecDim and $FF) shl 8);
        // M6: kolon sifreleme bayragi.
        if kv.Value.Cols[i].Encrypted then fl := fl or 16;
        // SKILL14: DECIMAL(p,s) hassasiyet/olcek de ust baytlarda saklanir
        // (16-23 = p, 24-31 = s); alan sayisi ve bicim surumu degismez.
        if kv.Value.Cols[i].Ctype = VCT_DECIMAL then
        begin
          fl := fl or ((kv.Value.Cols[i].Prec and $FF) shl 16);
          fl := fl or ((kv.Value.Cols[i].Scale and $FF) shl 24);
        end;
        s := s + kv.Value.Cols[i].Name + ':' + IntToStr(kv.Value.Cols[i].Ctype) +
          ':' + IntToStr(fl);
        { R-20: collation 5. alan (ad:tip:bayrak:hexdef:collation).
          DIKKAT: 4. alan (hexdef) dolu olmasa bile BOS AYIRAC yazilir;
          aksi halde okuma tarafi 5. alani hexdef sanar ve "hex bozuk"
          hatasi verir. Eski 3 alanli bicim geriye uyumlu kalir. }
        if (kv.Value.Cols[i].Collate <> '') or
           (kv.Value.Cols[i].GenExpr <> '') then
        begin
          if kv.Value.Cols[i].HasDef then
            s := s + ':' + VDbHex(kv.Value.Cols[i].Def)
          else
            s := s + '::';
          s := s + kv.Value.Cols[i].Collate;
          // M10: 6. alan hex(GENERATED ifadesi).
          if kv.Value.Cols[i].GenExpr <> '' then
            s := s + ':' + VDbHex(kv.Value.Cols[i].GenExpr);
        end
        else if kv.Value.Cols[i].HasDef then
          s := s + ':' + VDbHex(kv.Value.Cols[i].Def);
      end;
      si := '';
      for i := 0 to High(kv.Value.Idx) do
      begin
        if i > 0 then si := si + ',';
        // "ad:kolon1:kolon2:..."  (tek kolonlu = eski bicimle ayni,
        // geriye uyumlu)
        // F2-23: UNIQUE indeksler "!" onekiyle yazilir.
        // F-17: PARTIAL indeksler "#" onekiyle yazilir; ardindan adi
        // gelmeden ONCE degil, sonra hex(predicate) eklenir:
        //   ix:col#<hex(kosul)>   (yoksa = normal indeks)
        if kv.Value.Idx[i].Uniq then si := si + '!';
        // R-22 Full: INVALID indeksler '?' onekiyle yazilir (concurrent
        // insa yarida kalmis / suruyor). Okuma tarafinda '!' sonrasi
        // ayristirilir.
        if kv.Value.Idx[i].Invalid then si := si + '?';
        si := si + kv.Value.Idx[i].Name;
        if kv.Value.Idx[i].ExprText <> '' then
          // F-18: ifade indeksi — kolon listesi yok, dogrudan ifade yazilir
          si := si + ':@' + kv.Value.Idx[i].ExprText
        else if Length(kv.Value.Idx[i].Cols) = 0 then
          si := si + ':' + kv.Value.Cols[kv.Value.Idx[i].Col].Name
        else
          for j := 0 to High(kv.Value.Idx[i].Cols) do
            si := si + ':' + kv.Value.Cols[kv.Value.Idx[i].Cols[j]].Name;
        // F-19: INCLUDE kolonlari '$' ile, ';' ayiracli liste olarak. '$' secildi
        // cunku ifade indeksi metni '+' ICEREBILIR ((n + 1)); ',' ise sema satirinin
        // KOLON LISTESI ayiracidir, hex predicate ise yalniz 0-9A-F kullanir.
        if Length(kv.Value.Idx[i].Incl) > 0 then
        begin
          si := si + '$';
          for j := 0 to High(kv.Value.Idx[i].Incl) do
          begin
            if j > 0 then si := si + ';';
            if (kv.Value.Idx[i].Incl[j] >= 0) and
               (kv.Value.Idx[i].Incl[j] < Length(kv.Value.Cols)) then
              si := si + kv.Value.Cols[kv.Value.Idx[i].Incl[j]].Name;
          end;
        end;
        // DIKKAT: yazma sirasi OKUMA sirasiyla ayni olmak ZORUNDA —
        // once '#' predicate, sonra '$' INCLUDE ayrilir. Ters sirada
        // '$' listesi hex'in icinde kalir ve "hex uzunlugu tek" olur.
        if kv.Value.Idx[i].Predicate <> '' then
          si := si + '#' + VDbHex(kv.Value.Idx[i].Predicate);
      end;
      sc := '';
      for i := 0 to High(kv.Value.Checks) do
      begin
        if i > 0 then sc := sc + ';';
        for j := 0 to High(kv.Value.Checks[i]) do
        begin
          if j > 0 then sc := sc + '&';
          sc := sc + IntToStr(kv.Value.Checks[i][j].Col) + ',' +
            kv.Value.Checks[i][j].Op + ',' + VDbHex(kv.Value.Checks[i][j].Val);
        end;
      end;
      sf := '';
      for i := 0 to High(kv.Value.Fks) do
      begin
        if i > 0 then sf := sf + ',';
        // col:reftable:refcol:ondelete:onupdate[:deferrable]
        // 3 veya 5 alanli eski yazim geriye uyumlu kalir: LoadSchema
        // eksik alanlari sirayla RESTRICT / 0 doldurur.
        sf := sf + IntToStr(kv.Value.Fks[i].Col) + ':' +
          kv.Value.Fks[i].RefTable + ':' + kv.Value.Fks[i].RefCol + ':' +
          FkAct(kv.Value.Fks[i].OnDelete) + ':' + FkAct(kv.Value.Fks[i].OnUpdate) +
          ':' + IntToStr(kv.Value.Fks[i].Deferrable);
      end;
      // P-17a: semaya yazilan sayac = max(kayit alani, sicak sozluk);
      // kaydin kendisi INSERT sicak yolunda artik guncellenmiyor.
      sl.Add(Format('%d|%s|%d|%d|%s|%s|%s|%s', [kv.Value.TableId, kv.Value.Name, kv.Value.PkIndex, AutoIncPersistOf(kv.Value), s, si, sc, sf]));
      // R-13 Full: bolme tanimi ayri '#Q' satirinda (R-18/R-19 deseni;
      // eski semalar bu satiri icermedigi icin geriye uyumludur).
      // Degerler hex kodlanir (bosluk/ayrac guvenligi).
      if kv.Value.PartType <> '' then
      begin
        s := '';
        for i := 0 to High(kv.Value.PartVals) do
        begin
          if i > 0 then s := s + ',';
          s := s + HexEncFld(kv.Value.PartVals[i]);
        end;
        sl.Add('#Q|' + kv.Value.Name + '|' + kv.Value.PartType + '|' +
          kv.Value.PartCol + '|' + s);
      end;
      // R2-D-YENI-2: materialized view tanimi ayri '#M' satirinda yazilir
      // (R-13 '#Q' ile ayni desen; eski semalarda bu satir yoktur ve MV
      // zaten yoktu -> geriye uyumlu). Yazilmazsa yeniden acilista
      // IsMaterializedView kaybolur, REFRESH 'materialized view yok'
      // hatasi verir. SelectStmt (AST pointer) KALICI DEGILDIR; REFRESH
      // zaten SelectText'i yeniden ayristirir.
      if kv.Value.IsMaterializedView then
        sl.Add('#M|' + kv.Value.Name + '|' + HexEncFld(kv.Value.SelectText));
      // v3.71 / SKILL6 03 (F-49, 2c): gercek NULL tasiyan tablolar ayri
      // '#N' satirinda isaretlenir. Eski semalarda bu satir yoktur: o
      // tablolar "NULL yok" sayilir ve bugunku davranis aynen korunur.
      if kv.Value.HasNulls then
        sl.Add('#N|' + kv.Value.Name);
    end;
    // ---- R-18: ROLES / GRANTS (ayri satirlar, '#R' ve '#G' oneki) ----
    // Tablo satirlari 8 alanli '|' ile ayrilir; RBAC satirlari farkli
    // sayida alan icerir. LoadSchema oneke bakarak ayirt eder; boylece
    // eski sema dosyalari (RBAC satiri icermeyen) aynen okunur.
    if FRoles.Count > 0 then
      for rv in FRoles do
        sl.Add('#R|' + rv.Key + '|' + Bool01(rv.Value.Super));
    for i := 0 to FGrants.Count - 1 do
      sl.Add('#G|' + FGrants[i].Table + '|' + IntToStr(FGrants[i].Priv) +
            '|' + FGrants[i].Role);
    // ---- R-19: RLS ('#L') ve politikalar ('#P') ----
    if FRlsOn.Count > 0 then
      for lv in FRlsOn do
        if lv.Value then
          sl.Add('#L|' + lv.Key + '|1');
    for i := 0 to FPolicies.Count - 1 do
      sl.Add('#P|' + FPolicies[i].Table + '|' + FPolicies[i].Name + '|' +
            IntToStr(FPolicies[i].Cmd) + '|' +
            HexEncFld(FPolicies[i].UsingText) + '|' +
            HexEncFld(FPolicies[i].CheckText));
    // Tasinabilirlik (SKILL2 §26.3): kalici sema metni platformdan BAGIMSIZ
    // olmali. `sl.Text` satir sonu olarak RTL'in LineEnding'ini kullanir
    // (Windows'ta CRLF, Linux'ta LF); bu yuzden AYNI sema iki platformda
    // farkli bayt uretiyordu (olculdu: sema hucresi Linux 42, Windows 44
    // bayt). Simdi sabit #10 yazilir. Okuyucu tarafi (`sl.Text := ...`) hem
    // CRLF hem LF ayirdigi icin CRLF'li eski dosyalar aynen okunur; bicim
    // surumu artmaz.
    raw := VDB_SCHEMA_TAG + #10;
    for i := 0 to sl.Count - 1 do
    begin
      raw := raw + sl[i];
      if i < sl.Count - 1 then
        raw := raw + #10;
    end;
    SetLength(b, Length(raw));
    if Length(raw) > 0 then Move(raw[1], b[0], Length(raw));
    FKvB.Put(VDB_SCHEMA_KEY, b);
    // batch icindeyse tek fsync CommitBatch'te olur, burada Flush yok
    if not FKvB.InBatch then
      FKvB.Flush;
  finally
    sl.Free;
  end;
  FSchemaDirty := False;
  FAutoIncDirty := False;
  // F2-7: "bu tablo kasitli silindi" isaretleri (FIntentDrop) basariyla
  // yazilmis semadan SONRA temizlenir. Once temizlenmiyordu: liste
  // sonsuza dek birikiyor ve ayni adli tablo YENIDEN olusturulduktan
  // sonra yanlislikla kaybolursa GuardSchemaLoss onu "kasitli silinmis"
  // sayip KORUMAYI DEVRE DISI BIRAKIYORDU (sema clobber korumasi sessizce
  // etkisizlesiyordu).
  // Batch icindeyse yazma henuz kalici degil; temizlik CommitBatch'te
  // yapilir. AbortBatch'te ise isaretler KALIR (durus gerceklesmedi).
  if not FKvB.InBatch then
    SetLength(FIntentDrop, 0);
end;

procedure TVTableDb.IntentDrop(const Name: string);
begin
  SetLength(FIntentDrop, Length(FIntentDrop) + 1);
  FIntentDrop[High(FIntentDrop)] := VDbNorm(Name);
end;

function TVTableDb.IntentHas(const Name: string): Boolean;
var
  i: Integer;
begin
  Result := False;
  for i := 0 to High(FIntentDrop) do
    if VDbNorm(FIntentDrop[i]) = VDbNorm(Name) then Exit(True);
end;

procedure TVTableDb.GuardSchemaLoss;
// Sema tek kayit oldugu icin "son yazan kazanir". Sema yanlis yuklenmis
// bir oturum yazma ile diger tum tablolari kalici olarak siler.
//
// Referans BELLEKTEKI liste degil, DISKTEKI semadir: boylece sema hic
// yuklenmemis ya da eksik yuklenmis bir oturum da yakalanir.
var
  b: TBytes;
  raw: RawByteString;
  sl, parts: TStringList;
  i, nDisk, nLost: Integer;
  diskNames, lost: TStrArray;
  s: string;
begin
  SetLength(diskNames, 0);
  nDisk := 0;
  if FKvB.Get(VDB_SCHEMA_KEY, b) and (Length(b) > Length(VDB_SCHEMA_TAG)) then
  begin
    SetLength(raw, Length(b));
    Move(b[0], raw[1], Length(b));
    if Copy(raw, 1, Length(VDB_SCHEMA_TAG)) = VDB_SCHEMA_TAG then
    begin
      sl := TStringList.Create;
      parts := TStringList.Create;
      try
        parts.Delimiter := '|'; parts.StrictDelimiter := True;
        sl.Text := Copy(raw, Length(VDB_SCHEMA_TAG) + 2, MaxInt);
        for i := 0 to sl.Count - 1 do
        begin
          s := Trim(sl[i]);
          if s = '' then Continue;
          // R-18: '#' ile baslayan satirlar yorum/rol/izin satirlari,
          // tablo tanimi DEGILDIR. GuardSchemaLoss bunlari saymamali.
          if (Length(s) > 0) and (s[1] = '#') then Continue;
          parts.DelimitedText := sl[i];
          if parts.Count < 2 then Continue;
          SetLength(diskNames, nDisk + 1);
          diskNames[nDisk] := VDbNorm(parts[1]);
          Inc(nDisk);
        end;
      finally
        sl.Free;
        parts.Free;
      end;
    end;
  end;
  if nDisk = 0 then Exit;          // diskte sema yok: koruma gerekmez
  nLost := 0;
  SetLength(lost, 0);
  for i := 0 to nDisk - 1 do
    if (not FTables.ContainsKey(diskNames[i])) and
       (not IntentHas(diskNames[i])) then
    begin
      SetLength(lost, nLost + 1);
      lost[nLost] := diskNames[i];
      Inc(nLost);
    end;
  if nLost = 0 then Exit;
  s := '';
  for i := 0 to nLost - 1 do
  begin
    if i > 0 then s := s + ', ';
    s := s + lost[i];
  end;
  raise EVDbException.CreateFmt(ecSchemaCorrupt, 
    'sema yazimi reddedildi: diskteki %d tablodan %d tanesi listeden ' +
    'kayboldu (%s). Bunlar DROP TABLE / RENAME TABLE ile kaldirilmamisti. ' +
    'Sema TEK kayit oldugu icin yazmak diger tablolari da kalici olarak ' +
    'silerdi. Sema hasarini geri almak icin .odb.bak dosyasini geri alin.',
    [nDisk, nLost, s]);
end;

procedure TVTableDb.MarkSchema;
begin
  { v3.4: sema tek kayitlik GLOBAL durumdur; coklu yazmada DDL reddedilir. }
  RequireSoleTxn('DDL');
  // R2-F-1 / R2-D-2: batch ici DDL (CREATE/DROP INDEX, ALTER ADD/DROP
  // COLUMN, RENAME, ...) sonrasi FBatchTableDef/FBatchColMap/P-67
  // bayraklari ve non-batch FOpenTDef onbellegi BAYAT kalirdi; sonraki
  // INSERT yanlis kolon haritasi ya da eksik indeks listesi kullanirdi.
  // Semadan turetilen tum onbellekler tek noktada dusurulur.
  ResetBatchSchemaCaches;
  if FKvB.InBatch then
    FSchemaDirty := True
  else
    SaveSchema;
end;

procedure TVTableDb.RequireSoleTxn(const What: string);
begin
  if not FKvB.SoleWriter then
    raise EVDbException.CreateFmt(ecLockConflict,
      '%s: baska bir oturumun acik islemi var; once COMMIT/ROLLBACK ' +
      '(coklu yazmada sema/savepoint degisikligi desteklenmez)', [What]);
  { Baska bir oturumun commit/abort'u sema yedegini dusurmus olabilir.
    Yalniz ACIK ISLEM icinde taze yedek alinir: otomatik (batch'siz) DDL
    geri alinamaz, orada yedek birakmak yalnizca BAYAT bir yedek uretir ve
    sonraki bir ROLLBACK yanlislikla bu semayi geri yuklerdi. }
  if FKvB.InBatch and (not FSnapActive) then SnapshotSchema;
end;

function VDbNextCounter(const Cur: Int64; const What, Tbl: string): Int64;
// D-Y4: AutoInc / MaxPkInt uzerinde `+1` ONCESI tasma denetimi.
// Isaretli Int64 tasmasi sessizce sarmasindansa ACIK hata verilir.
begin
  if Cur >= High(Int64) then
    raise EVDbException.CreateFmt(ecLimit,
      '%s: %s sayaci Int64 sinirina ulasti (%d); yeni deger uretilemez',
      [Tbl, What, Cur]);
  Result := Cur + 1;
end;

function TVTableDb.AutoIncOf(const T: TTableDef): Int64;
// P-17a: sicak sayac okuma. Sozlukte kayit yoksa sema kaydi alanindan
// gelir (CREATE/LOAD sonrasi ilk yazim, view'lar, eski semalar).
// P-31: batch icinde onbellekten oku — sozluk aramasi atlanir.
begin
  if FBatchAutoIncValid and (FBatchAutoIncTid = T.TableId) then
    Result := FBatchAutoIncVal
  else if not FAutoInc.TryGetValue(T.TableId, Result) then
    Result := T.AutoInc;
end;

procedure TVTableDb.BumpAutoInc(const T: TTableDef; NewVal: Int64);
// P-17a: sayaci sema KAYDINA DOKUNMADAN yukselt. Eski yol her adimda
// FTables.AddOrSetValue(t.Name, t) ile TTableDef kayidini bastan yaziyordu;
// SaveSchema semayi zaten ayrica kirli sayiyordu. Sozluk yazmasi O(1) ve
// kopyalanacak dizi yok.
//
// 2026-10-24 (yazma hizi): Sayac yukseltmesi ARTIK kalici yazma TETIKLEMEZ.
// Once MarkSchema cagriliyordu; batch DISINDA her tek satirlik INSERT bu
// yuzden TUM SEMAYI (GuardSchemaLoss + sema metni + KV Put + fsync) yeniden
// yaziyordu (olculen: tek satirlik INSERT 3,70 ms; bunun ~3,0 ms'i sema).
// Sayac degisimi artik yalnizca kirli bayragi kaldirir; sema Close'ta veya
// bir sonraki YAPISAL DDL'de BIR KEZ yazilir. CommitBatch yalnizca yapisal
// degisikligi (FSchemaDirty) yazar; sayac icin her islemde sema yazilmaz.
// Dayaniklilik kaybi yok: sayac okunamazsa acilista ReadRow/MaxPkInt ile
// kendini onarir (bkz. ApplyIdentity ve Insert'teki oto-sayac yolu).
// P-31: batch icinde sozluk yazmasi yerine onbellek uzerinde max al.
begin
  if FBatchAutoIncValid and (FBatchAutoIncTid = T.TableId) then
  begin
    if NewVal > FBatchAutoIncVal then
      FBatchAutoIncVal := NewVal;
  end
  else
  begin
    // P-31: onbellek ilk kullanimda aktiflesir (veya tablo degisince).
    // P-64: artik batch DISINDA da kullanilir — ardisik INSERT'lerde
    // sozluk okuma+yazmasi (TryGetValue + AddOrSetValue) atlanir.
    if FBatchAutoIncValid then
      FAutoInc.AddOrSetValue(FBatchAutoIncTid, FBatchAutoIncVal);
    FBatchAutoIncTid := T.TableId;
    FBatchAutoIncVal := NewVal;
    FBatchAutoIncValid := True;
  end;
  FAutoIncDirty := True;
end;

procedure TVTableDb.FlushAutoIncCache;
// P-31: onbellekteki sayaci sozluge yazdir ve gecersiz kil.
begin
  if FBatchAutoIncValid then
  begin
    FAutoInc.AddOrSetValue(FBatchAutoIncTid, FBatchAutoIncVal);
    FBatchAutoIncValid := False;
  end;
end;

procedure TVTableDb.ApplyIdentity(const T: TTableDef; var Vals: TStrArray);
var
  i: Integer;
  iv: Int64;
  dummy: TStrArray;
begin
  for i := 0 to High(T.Cols) do
    if T.Cols[i].Identity <> 0 then
    begin
      if i > High(Vals) then Continue;
      if Vals[i] <> '' then
      begin
        // ALWAYS: acik deger yasak (PostgreSQL ile ayni netlik).
        if T.Cols[i].Identity = 1 then
          raise EVDbException.CreateFmt(ecInvalidArgument,
            'IDENTITY ALWAYS kolonuna deger verilemez: %s.%s',
            [T.Name, T.Cols[i].Name]);
        if not VDbParseInt(Vals[i], iv) then
          raise EVDbException.CreateFmt(ecInvalidArgument,
            'IDENTITY degeri tamsayi degil: %s.%s',
            [T.Name, T.Cols[i].Name]);
        if iv > AutoIncOf(T) then BumpAutoInc(T, iv);
      end
      else
      begin
        iv := VDbNextCounter(AutoIncOf(T), 'AutoInc', T.Name);
        // Identity PK ise eski dosyadaki yuksek degerlerle cakismayi engelle.
        if (T.PkIndex = i) and
           ReadRow(T.Name, IntToStr(iv), dummy) then
          iv := VDbNextCounter(MaxPkInt(T), 'MaxPkInt', T.Name);
        Vals[i] := IntToStr(iv);
        BumpAutoInc(T, iv);
      end;
    end;
end;

function TVTableDb.AutoIncPersistOf(const T: TTableDef): Int64;
// P-17a: semaya yazilacak sayac = max(kayit alani, sozluk). Kayit alani
// yalnizca yuklenir/okunur; sicak yolda sozluk buyur. View yollari eski
// gibi kayit alanini kullandigi icin max() iki kaynagi da dogru temsil eder.
var
  v: Int64;
begin
  Result := T.AutoInc;
  if FAutoInc.TryGetValue(T.TableId, v) then
    if v > Result then Result := v;
  // P-64: onbellekteki (henuz sozluge yazilmamis) sayac da dahil.
  // Aksi halde SaveSchema bayat (dusuk) sayac yazar ve yeniden acilista
  // IDENTITY PK cakismasi olusur.
  if FBatchAutoIncValid and (FBatchAutoIncTid = T.TableId) then
    if FBatchAutoIncVal > Result then Result := FBatchAutoIncVal;
end;

procedure TVTableDb.SnapshotSchema;
// Batch basinda sema yedegi al. AbortBatch bunu geri yukleyecek,
// boylece ROLLBACK DDL'yi de geri alir.
var
  kvT: TPair<string, TTableDef>;
  kvI: TPair<Word, string>;
  kvA: TPair<Word, Int64>;   // P-17a
begin
  // R2-B-3: baska bir oturumun sema yedegi EZILMEZ. Bu oturumun DDL'i
  // zaten RequireSoleTxn ile engellendigi icin mevcut yedegi korumak
  // yeterlidir.
  if FSnapActive and (FSnapOwner <> 0) and
     (FSnapOwner <> VDbGetTxnSession) then Exit;
  ClearSchemaSnapshot;
  // P-64: onbellekteki sayac sozluge yazilsin ki yedek dogru degeri tasisin.
  // Aksi halde abort, onbellekteki artisi kaybetmis (bayat) bir sayaci
  // geri yukler ve IDENTITY PK cakismasi olusur.
  FlushAutoIncCache;
  FSnapActive := True;
  FSnapOwner := VDbGetTxnSession;   // R2-B-3
  FSnapDirty := FSchemaDirty;
  FSnapNextId := FNextId;
  FSnapTables := TDictionary<string, TTableDef>.Create;
  FSnapById := TDictionary<Word, string>.Create;
  for kvT in FTables do
    FSnapTables.AddOrSetValue(kvT.Key, kvT.Value);
  for kvI in FById do
    FSnapById.AddOrSetValue(kvI.Key, kvI.Value);
  // P-17a: AutoInc sozlugi de sema parcasidir; ROLLBACK'ta geri gelmeli.
  FSnapAutoInc := TDictionary<Word, Int64>.Create;
  for kvA in FAutoInc do
    FSnapAutoInc.AddOrSetValue(kvA.Key, kvA.Value);
end;

procedure TVTableDb.RestoreSchemaSnapshot;
// Yalnizca FSnapActive ise etkili; AbortBatch cagrisinda kullanilir.
var
  kvT: TPair<string, TTableDef>;
  kvI: TPair<Word, string>;
  kvA: TPair<Word, Int64>;   // P-17a
  cur: Int64;
  stale: TArray<Word>;
  i: Integer;
begin
  if not FSnapActive then Exit;
  // R2-B-3: yalniz yedegin sahibi oturum geri yukleyebilir.
  if (FSnapOwner <> 0) and (FSnapOwner <> VDbGetTxnSession) then Exit;
  FTables.Clear;
  FById.Clear;
  for kvT in FSnapTables do
    FTables.AddOrSetValue(kvT.Key, kvT.Value);
  for kvI in FSnapById do
    FById.AddOrSetValue(kvI.Key, kvI.Value);
  { R4 (2026-11-07): AutoInc MONOTON bir sayactir; geri alma sayaci
    DUSUREMEZ. Yedek alindiktan sonra baska bir oturumun ilerlettigi
    deger korunur: her anahtar icin max(mevcut, yedek). Geri alinan
    islemin urettigi degerler yalnizca BOSLUK birakir; AutoInc'te bu
    normaldir. Boylece "baska oturumun artisini ezme" sorunu kalici
    bicim/sema degisikligi (oturum bazli sayac) OLMADAN cozulur.
    ONCE onbellegi sozluge yazdir: aksi halde henuz yazilmamis bir artis
    asagidaki max() tarafindan GORULMEZ ve yine ezilirdi. }
  FlushAutoIncCache;
  if FSnapAutoInc <> nil then
    for kvA in FSnapAutoInc do
      if (not FAutoInc.TryGetValue(kvA.Key, cur)) or (cur < kvA.Value) then
        FAutoInc.AddOrSetValue(kvA.Key, kvA.Value);
  { Geri alinan islemde olusup yine dusen tablolarin TableId'leri geri
    yuklenen semada YOKTUR. Bu anahtarlar kalirsa FNextId geri alindigi
    icin ileride ayni TableId'yi alan YENI bir tabloya yuksek sayac miras
    kalir. Yalniz semada bulunmayan anahtarlari sil; baska oturumun
    ILERLETTIGI (semada hala var olan tabloya ait) sayac korunur. }
  SetLength(stale, 0);
  for kvA in FAutoInc do
    if not FById.ContainsKey(kvA.Key) then
    begin
      SetLength(stale, Length(stale) + 1);
      stale[High(stale)] := kvA.Key;
    end;
  for i := 0 to High(stale) do
    FAutoInc.Remove(stale[i]);
  FBatchAutoIncValid := False;   // P-64: geri yuklenen degerler onbellegi bayatlatir
  FNextId := FSnapNextId;
  FSchemaDirty := FSnapDirty;
  // ROLLBACK: tablo geri geliyor, o yuzden intent listesini temizle
  // (yoksa "kaybolmus tablo" sanilip yazma reddedilirdi).
  SetLength(FIntentDrop, 0);
  ClearSchemaSnapshot;
end;

procedure TVTableDb.ClearSchemaSnapshot;
begin
  // R2-B-3: baska oturumun yedegini temizleme.
  if (FSnapOwner <> 0) and (FSnapOwner <> VDbGetTxnSession) then Exit;
  FSnapActive := False;
  FSnapOwner := 0;
  FreeAndNil(FSnapTables);
  FreeAndNil(FSnapById);
  FreeAndNil(FSnapAutoInc);   // P-17a
end;

procedure TVTableDb.CheckColEncryption;
begin
  { Yalniz v3 sayfa motoru (FKv = nil) icin gecerlidir: v3'te kolon
    degerleri ancak DOSYA sifreliyse korunur. Sifresiz dosyaya "sifreli"
    kolon yazmak kullaniciyi yaniltir; bu yuzden reddedilir.
    v2'de kayit anahtari modeli vardir, kontrol VDbCore'dadir. }
  if (FKv = nil) and (not FKvB.FileEncrypted) then
    raise EVDbException.Create(ecUnsupported,
      'v3: ENCRYPTED kolon icin dosya sifreli olmali ' +
      '(parolali acilis ya da ALTER DATABASE KEY)');
end;

{ --------------------------------------------------- v3.2: SAVEPOINT }

function TVTableDb.FindSavepoint(const Name: string): Integer;
var
  i: Integer;
begin
  Result := -1;
  for i := FSavepoints.Count - 1 downto 0 do
    if SameText(FSavepoints[i].Name, Name) then
      Exit(i);
end;

procedure TVTableDb.ClearSavepoints;
var
  i: Integer;
  sp: TVTableSavepoint;
begin
  if FSavepoints = nil then Exit;
  // R2-B-3: yigin baska bir oturuma aitse DOKUNMA. Bos yigin ya da
  // sahibi 0 (ham API) / cagiran oturum ise temizlenir.
  if (FSavepoints.Count > 0) and (FSavepointsOwner <> 0) and
     (FSavepointsOwner <> VDbGetTxnSession) then Exit;
  for i := 0 to FSavepoints.Count - 1 do
  begin
    sp := FSavepoints[i];
    sp.SnapTables.Free;
    sp.SnapById.Free;
    sp.SnapAutoInc.Free;
  end;
  FSavepoints.Clear;
  FSavepointsOwner := 0;
end;

{ Index'ten itibaren (DAHIL) savepoint sema yedeklerini atar. }
procedure TVTableDb.DropSavepointSnaps(FromIndex: Integer);
var
  i: Integer;
  sp: TVTableSavepoint;
begin
  if FromIndex > FSavepoints.Count - 1 then Exit;
  for i := FSavepoints.Count - 1 downto FromIndex do
  begin
    sp := FSavepoints[i];
    sp.SnapTables.Free;
    sp.SnapById.Free;
    sp.SnapAutoInc.Free;
    FSavepoints.Delete(i);
  end;
  // R2-B-3: yigin bosaldiysa sahiplik de duser.
  if FSavepoints.Count = 0 then FSavepointsOwner := 0;
end;

procedure TVTableDb.PushSchemaSavepoint(const Name: string);
var
  sp: TVTableSavepoint;
  kvT: TPair<string, TTableDef>;
  kvI: TPair<Word, string>;
  kvA: TPair<Word, Int64>;
begin
  sp.Name := Name;
  sp.SnapDirty := FSchemaDirty;
  sp.SnapNextId := FNextId;
  sp.SnapTables := TDictionary<string, TTableDef>.Create;
  for kvT in FTables do
    sp.SnapTables.AddOrSetValue(kvT.Key, kvT.Value);
  sp.SnapById := TDictionary<Word, string>.Create;
  for kvI in FById do
    sp.SnapById.AddOrSetValue(kvI.Key, kvI.Value);
  { P-31: onbellekteki guncel auto-inc degerleri snapshot'a girsin. }
  FlushAutoIncCache;
  sp.SnapAutoInc := TDictionary<Word, Int64>.Create;
  for kvA in FAutoInc do
    sp.SnapAutoInc.AddOrSetValue(kvA.Key, kvA.Value);
  // R2-B-3: ilk savepoint'te sahip atanir; farkli sahipli yigina ekleme
  // (RequireSoleTxn zaten engelliyor; bu ek savunma) acik hata verir.
  if FSavepoints.Count = 0 then
    FSavepointsOwner := VDbGetTxnSession
  else if (FSavepointsOwner <> 0) and
          (FSavepointsOwner <> VDbGetTxnSession) then
    raise EVDbException.Create(ecLockConflict,
      'SAVEPOINT: baska bir oturumun savepoint yigini var');
  FSavepoints.Add(sp);
end;

procedure TVTableDb.RestoreSavepointSchema(Index: Integer);
var
  sp: TVTableSavepoint;
  kvT: TPair<string, TTableDef>;
  kvI: TPair<Word, string>;
  kvA: TPair<Word, Int64>;
begin
  sp := FSavepoints[Index];
  FTables.Clear;
  for kvT in sp.SnapTables do
    FTables.AddOrSetValue(kvT.Key, kvT.Value);
  FById.Clear;
  for kvI in sp.SnapById do
    FById.AddOrSetValue(kvI.Key, kvI.Value);
  FAutoInc.Clear;
  for kvA in sp.SnapAutoInc do
    FAutoInc.AddOrSetValue(kvA.Key, kvA.Value);
  { P-31: geri yuklenen degerler onbellegi bayatlatir. }
  FBatchAutoIncValid := False;
  FNextId := sp.SnapNextId;
  FSchemaDirty := sp.SnapDirty;
  { Geri alinan DDL'in "kasitli silme" isaretleri de gecersizdir. }
  SetLength(FIntentDrop, 0);
  { Hedef savepoint KALIR (SQLite davranisi: ayni noktaya tekrar
    donulebilir ve RELEASE edilebilir); yalniz SONRAKILER atilir. }
  DropSavepointSnaps(Index + 1);
end;

procedure TVTableDb.Savepoint(const Name: string);
begin
  { v3.4: savepoint sema yedegi GLOBAL yiginda; coklu yazmada reddedilir. }
  RequireSoleTxn('SAVEPOINT');
  { v2 TVDb ile ayni kural: ayni isimde savepoint hata. }
  if FindSavepoint(Name) >= 0 then
    raise EVDbException.CreateFmt(ecDuplicateSavepoint,
      'savepoint zaten var: %s', [Name]);
  { SQL standardi: acik islem yoksa SAVEPOINT ortuk islem acar. }
  if not FKvB.InBatch then
    BeginBatch;
  FKvB.Savepoint(Name);
  PushSchemaSavepoint(Name);
end;

procedure TVTableDb.RollbackToSavepoint(const Name: string);
var
  ix: Integer;
  kvT: TPair<string, TTableDef>;
begin
  RequireSoleTxn('ROLLBACK TO SAVEPOINT');
  ix := FindSavepoint(Name);
  if ix < 0 then
    raise EVDbException.CreateFmt(ecSavepointNotFound,
      'savepoint bulunamadi: %s', [Name]);
  { 1) KV kaplamasi: backend gunlugu (v2'de TVDb WAL tabanli geri alir). }
  FKvB.RollbackToSavepoint(Name);
  PkOrdInvalidateAll;
  { 2) Bellekteki sema (DDL geri alinmasi). }
  ResetBatchTableCache;
  RestoreSavepointSchema(ix);
  { 3) Indeksler VERIDEN yeniden kurulur: geri alinan yazmalarin bekleyen
    indeks islemleri ve bellek dizileri artik veriyle uyusmaz. }
  RebuildIndexes;
  { SKILL22 §2 (P1-A): savepoint'e donus, DIS islemde savepoint ONCESI
    yapilmis degisiklikleri veride BIRAKIR. Indeksler o (henuz commit
    edilmemis) veriden kuruldu; undo gunlugu ise o degisiklikleri hala
    "geri alinabilir" sayardi. Ikisi birlikte kullanilirsa dis ROLLBACK
    savepoint oncesi indeks anahtarlarini SILMEZ (olculdu: R12). Bu yuzden
    gunluk GECERSIZ kilinir: dis rollback indeksleri veriden yeniden kurar. }
  IdxUndoInvalidate;
  FIdxCs.Enter;
  try
    for kvT in FTables do
      FPkIdxDirty.AddOrSetValue(kvT.Value.TableId, True);
  finally
    FIdxCs.Leave;
  end;
end;

procedure TVTableDb.ReleaseSavepoint(const Name: string);
var
  ix: Integer;
begin
  RequireSoleTxn('RELEASE SAVEPOINT');
  ix := FindSavepoint(Name);
  if ix < 0 then
    raise EVDbException.CreateFmt(ecSavepointNotFound,
      'savepoint bulunamadi: %s', [Name]);
  { RELEASE veriyi COMMIT ETMEZ; yalniz geri donme noktasini (ve
    sonrakileri) dusurur. Onceki savepoint'lerin gunlugu etkilenmez. }
  FKvB.ReleaseSavepoint(Name);
  DropSavepointSnaps(ix);
end;


procedure TVTableDb.Open(const Dir: string);
begin
  FDir := IncludeTrailingPathDelimiter(Dir);
  LoadSchema;
  { SKILL9 (Fix 2b): simdi yuklenen katalog GUNCEL nesli temsil eder.
    SKILL9 (Fix 9t): ANCAK yuklenen katalog BOSSA bu iddia GECERSIZDIR;
    LoadSchema bu durumda -1 ("kesin bayat") birakir ve o isaret korunur. }
  if FTables.Count > 0 then
    FSchemaLoadedGen := FStoreRefreshGen
  else
    FSchemaLoadedGen := -1;
  // SKILL12: sema yuklendikten SONRA, artik var olmayan indekslerin disk
  // dosyalari silinir. Aksi halde DROP TABLE/DROP INDEX sonrasi dosya
  // kalir; ayni tablo kimligi + ayni kolon/AYNI DAMGA ile yeniden
  // olusturulan bir indeks ESKI dosyayi acip yanlis satir dondurebilirdi.
  PruneDiskIdxFiles;
  { R-11: COMMIT oncesi ertelenmis kisit denetimini VDb'ye bagla.
    Buraya baglanmazsa `SET CONSTRAINTS ALL DEFERRED` sonrasi FK
    ihlaleri hicbir zaman denetlenmez ve bozuk veri kalici olur.
    SKILL9 (Fix 9by): kanca artik backend basina YASAYAN tasiyiciya
    baglanir; bu nesne yikildiginda backend serbest bellege isaret
    etmez (olculen EAccessViolation). }
  FCommitHook := DoCheckDeferred;
  VDbRegisterDeferredTv(Self);
  FKvB.SetBeforeCommit(VDbDeferredHookFor(FKvB));
  // Indeksler BURADA kurulmaz (tembel): ilk okumada TryGetMemIndex
  // veriden kurar. 95.000 satirlik tabloda dosya acilisi 4,5 sn -> ~0 ms.
end;

procedure TVTableDb.PruneDiskIdxFiles;
// Semada KARSILIGI OLMAYAN disk indeks dosyalarini siler. Anahtar
// (TableId shl 32) or alt-kimlik bicimindedir; bu yuzden semadan yeniden
// uretilebilir. Yalnizca kendi urettigimiz 'vdbidx_<k>.dix' adlari ele
// alinir; baska dosyalara dokunulmaz.
var
  sr: TSearchRec;
  live: TDictionary<Int64, Integer>;
  kv: TPair<string, TTableDef>;
  t: TTableDef;
  j, ci: Integer;
  nm, full, reason: string;
  k, ps, psig: Int64;
  i: Integer;
  s: string;
  hasHolder: Boolean;
  function OwnedByOpenHolder(const AKey: Int64): Boolean;
  begin
    Result := False;
    if (FIdxCs = nil) or (FDiskIdx = nil) then Exit;
    FIdxCs.Enter;
    try
      Result := FDiskIdx.ContainsKey(AKey);
    finally
      FIdxCs.Leave;
    end;
  end;
  function TryDeleteFile(const APath: string): Boolean;
  var
    n: Integer;
  begin
    for n := 1 to 3 do
    begin
      DeleteFile(APath);
      if not FileExists(APath) then Break;
    end;
    Result := not FileExists(APath);
  end;
  procedure MarkRebuild(const AKey: Int64);
  begin
    if (FIdxCs = nil) or (FDixNeedRebuild = nil) then Exit;
    FIdxCs.Enter;
    try
      FDixNeedRebuild.AddOrSetValue(AKey, True);
    finally
      FIdxCs.Leave;
    end;
  end;
begin
  if FDir = '' then Exit;
  live := TDictionary<Int64, Integer>.Create;
  try
    for kv in FTables do
    begin
      t := kv.Value;
      for j := 0 to High(t.Idx) do
        live.AddOrSetValue(IdxKeyPos(t, j), j);
    end;
    if FindFirst(FDir + 'vdbidx_*.dix', faAnyFile, sr) = 0 then
    try
      repeat
        if (sr.Attr and faDirectory) <> 0 then Continue;
        nm := sr.Name;
        full := FDir + nm;
        // 'vdbidx_' (7) + rakamlar + '.dix' (4)
        s := Copy(nm, 8, Length(nm) - 11);
        k := 0;
        if (s = '') or not TryStrToInt64(s, k) then Continue;
        if not live.ContainsKey(k) then
        begin
          // Kendi dosyamiz: sahipsiz kalmis; silinmesi guvenli (indeks
          // veriden yeniden insa edilebilir; veri kaybi yok).
          if not OwnedByOpenHolder(k) then
            TryDeleteFile(full);
        end
        else if not OwnedByOpenHolder(k) then
        begin
          { SKILL31 §2: canli anahtarda ama meta gecersiz/damgasi veya
            imzasi semayla uyusmuyorsa dosya servis edilemez; yeniden insa
            oncesi orphan/stale dosyayi temizle. Ilk indeks erisiminde
            yeniden insa tetiklensin diye anahtar isaretlenir. }
          j := live[k];
          t := IdxTDefByKey(k, ci);
          if (t.TableId <> 0) and (j >= 0) and (j <= High(t.Idx)) then
          begin
            if (not VDbDixPeekMeta(full, ps, psig, reason)) or
               (ps <> IndexStamp(Word(k shr 32))) or
               (psig <> DiskIdxSig(t, j)) then
              if TryDeleteFile(full) then
                MarkRebuild(k);
          end;
        end;
      until FindNext(sr) <> 0;
    finally
      FindClose(sr);
    end;
    // Yarim kalmis .dix.tmp kalintilari (cokme/kesinti).
    if FindFirst(FDir + 'vdbidx_*.dix.tmp', faAnyFile, sr) = 0 then
    try
      repeat
        if (sr.Attr and faDirectory) <> 0 then Continue;
        TryDeleteFile(FDir + sr.Name);
      until FindNext(sr) <> 0;
    finally
      FindClose(sr);
    end;
  finally
    live.Free;
  end;
end;

procedure TVTableDb.ReloadSchema;
begin
  { R-22: yarim kalan eszamanli indeks insasi yeni dosyaya ait degildir. }
  StopConcBuilders;
  PkOrdInvalidateAll;
  ResetBatchTableCache;
  ClearSchemaSnapshot;
  ClearDeferredOwn;   // R2-B-3: baska oturumun girdileri korunur
  LoadSchema;
end;

procedure TVTableDb.RefreshSchemaIfStoreRefreshed;
var
  g, before: Integer;
begin
  { SKILL9 (Fix 2b): tam tazeleme sonrasi sema onbellegi bayatlar. Nesil
    esitse hicbir is yapilmaz (yazma yolunda her cumlede cagrilir; maliyet
    tek karsilastirma). FSchemaDirty iken DOKUNMA: yarim DDL'in uzerine
    diskteki semayi yazmak, o DDL'i sessizce kaybederdi. }
  if FRefreshNotify = nil then Exit;
  if FStoreRefreshGen = FSchemaLoadedGen then Exit;
  if FSchemaDirty then Exit;
  { Yenileme SURERKEN yeni bir tam tazeleme SAYACI artirirsa, okunan
    imaj yine bayat olabilir: bu yuzden NESLI ONCEDEN saklariz; sayac
    ilerlediyse bir sonraki yazma kilidi tekrar yeniler. }
  g := FStoreRefreshGen;
  before := FTables.Count;
  ReloadSchema;
  { SKILL9 (Fix 2c): ReloadSchema katalog kaydini okurken baska bir oturumun
    tam tazelemesi ile yarisabilir; `FKvB.Get` bu durumda istisna degil
    "bulunamadi" doner ve katalog BOS kalir (LoadSchema once FTables.Clear
    yapar). Olculen sonuc: ayni TVTableDb'de tek bir `tablo yok: t` hatasi.
    Bos katalog ASLA sessizce kabul edilmez: once bir kez yeniden denenir,
    hala bossa fail-closed hata verilir (yanlis "tablo yok" durumuna
    dusulmez). Nesil ilerlemediyse sonraki yazma kilidi yine dener. }
  if (FTables.Count = 0) and (before > 0) then
  begin
    ReloadSchema;
  end;
  if (FTables.Count = 0) and (before > 0) then
    raise EVDbException.Create(ecSchemaCorrupt,
      'sema onbellegi tazelenemedi: katalog bos okundu (tazeleme yarisi)');
  FSchemaLoadedGen := g;
end;

procedure TVTableDb.ResetBatchTableCache;
begin
  // P-31: onbellek burada yazdirilmaz — AbortBatch'te geri alma
  // FSnapAutoInc ile yapilir. Yalnizca gecersiz kil.
  FBatchAutoIncValid := False;
  FBatchTableCached := False;
  FBatchHasPkIdx := False;
  FBatchHasIdentity := False;   // P-67
  FBatchHasGenerated := False;  // P-67
  FBatchColMapValid := False;
  SetLength(FBatchColMap, 0);
  SetLength(FBatchColMapNames, 0);
  FColMapTable := '';       // P-63
  SetLength(FBatchVals, 0);   // P-26
  FPrefixCacheName := '';     // P-56
  FPrefixCacheVal := 0;
  FOpenTDefValid := False;    // B-4
  FOpenTDefRawName := '';
  FIdxCs.Enter;               // B-02: B-3 onbellegi de korunur
  try
    FLastDirtyIdx := -1;        // B-3
  finally
    FIdxCs.Leave;
  end;
end;

procedure TVTableDb.ResetBatchSchemaCaches;
// R2-F-1: sema degisikliginin TEK noktasindan (MarkSchema) cagrilir.
// ResetBatchTableCache'ten farki: FBatchAutoIncValid'i ve FIdxDirty/
// FLastDirtyIdx durumunu KORUR. Tam sifirlama burada kullanilsaydi
// `BEGIN; INSERT; ALTER; INSERT` dizisinde ikinci INSERT auto-inc
// onbellegini sozlukte bulamaz, ayni IDENTITY degerini yeniden uretirdi.
// Burada yalniz semadan TURETILEN onbellekler dusurulur: tablo tanimi,
// kolon haritasi, P-67 bayraklari, P-56 prefix ve B-4 FOpenTDef.
// (FBatchHashPrefix/FBatchHasPkIdx, FBatchTableCached ile ayni
// gecerlilige baglidir; FHasIdxWork'un anahtari Idx sayisini icerir.)
begin
  FBatchTableCached := False;
  FBatchHasPkIdx := False;
  FBatchHasIdentity := False;
  FBatchHasGenerated := False;
  FBatchColMapValid := False;
  SetLength(FBatchColMap, 0);
  SetLength(FBatchColMapNames, 0);
  FColMapTable := '';
  FPrefixCacheName := '';
  FPrefixCacheVal := 0;
  FOpenTDefValid := False;
  FOpenTDefRawName := '';
end;

procedure TVTableDb.BeginBatch;
begin
  // P-183/B-6: KV batch ONCE acilir. VDbCore.BeginBatch 'batch zaten acik'
  // hatasini bu cagridan SONRA atar; sema yedegi/savepoint temizligi
  // onceden yapilirsa o hata dis islemi bozuk durumda birakirdi (dis
  // ROLLBACK, ic islemin CREATE TABLE'ini geri alamazdi).
  FKvB.BeginBatch;
  try
    // DDL (CREATE/DROP TABLE, INDEX) batch icinde yapilabilsin diye sema
    // yedegi alinir; AbortBatch bunu geri yukler. Aksi halde ROLLBACK
    // sonrasi tablo hem diskte hem bellekte kalirdi.
    SnapshotSchema;
    ClearSavepoints;   // v3.2: yeni islem -> eski savepoint'ler gecersiz
    ResetBatchTableCache;
    SetLength(FCommitStampKeys, 0);
    SetLength(FCommitStampBefore, 0);
    { SKILL22 §2 (P1-A): yeni islem -> indeks undo gunlugu temiz ve gecerli. }
    IdxUndoBoundary;
  except
    FKvB.AbortBatch;
    raise;
  end;
end;

procedure TVTableDb.BeginBatchDml;
begin
  { SKILL30: yalniz DML yapan hizli yollar (or. FastLiteralInsert) kullanir;
    DDL/sema degisikligi bu islemde olusamaz, geri almada sema yedegi
    gerekmez. Genel BeginBatch sema yedegini korumaya devam eder. }
  FKvB.BeginBatch;
  try
    ClearSavepoints;
    ResetBatchTableCache;
    SetLength(FCommitStampKeys, 0);
    SetLength(FCommitStampBefore, 0);
    IdxUndoBoundary;
  except
    FKvB.AbortBatch;
    raise;
  end;
end;

procedure TVTableDb.CommitBatch;
  { SKILL9 (Fix 9s): durabil commit sonrasi bakim adimi hatasi. Istisnayi
    YUTMAYIZ; adim adiyla kaydederiz, commit basarili kalir. }
  procedure NotePost(const AAdim: string; AE: Exception);
  begin
    if FLastPostCommitErr <> '' then
      FLastPostCommitErr := FLastPostCommitErr + '; ' + AAdim + ': ' + AE.Message
    else
      FLastPostCommitErr := AAdim + ': ' + AE.Message;
  end;
{$IFDEF APPLPROF}
var
  cq: array[0..7] of Int64;
  cqf: Int64;

  procedure CMark(AIx: Integer);
  begin
    QpcCounter(cq[AIx]);
  end;

  procedure CDump;
  begin
    cqf := 0;
    QpcFrequency(cqf);
    if cqf > 0 then
      WriteLn(Format('CB_US prep=%.1f heap=%.1f hints=%.1f undo=%.1f flush=%.1f refresh=%.1f persist=%.1f total=%.1f',
        [((cq[1] - cq[0]) * 1000000.0) / cqf,
         ((cq[2] - cq[1]) * 1000000.0) / cqf,
         ((cq[3] - cq[2]) * 1000000.0) / cqf,
         ((cq[4] - cq[3]) * 1000000.0) / cqf,
         ((cq[5] - cq[4]) * 1000000.0) / cqf,
         ((cq[6] - cq[5]) * 1000000.0) / cqf,
         ((cq[7] - cq[6]) * 1000000.0) / cqf,
         ((cq[7] - cq[0]) * 1000000.0) / cqf]));
  end;
{$ENDIF}
begin
{$IFDEF APPLPROF}
  CMark(0);
{$ENDIF}
  FlushAutoIncCache;           // P-31: sayac onbellegini sozluge yazdir
  ResetBatchTableCache;
  if FSchemaDirty then
    SaveSchema; // batch icine yazilir, tek fsync commit'te
  // SKILL12: bekleyen indeks islemleri HEAP COMMIT'INDEN ONCE agaclara
  // uygulanir (dosyaya yazilmaz; damga hala eski). Boylece commit sonrasi
  // tek is kaldi: agaci yeni damgayla yazmak.
    PrepareDiskIdxCommit;
    CaptureMemIdxStamps;
{$IFDEF APPLPROF}
    CMark(1);
{$ENDIF}
    FLastPostCommitErr := '';
  FKvB.CommitBatch;
{$IFDEF APPLPROF}
    CMark(2);
{$ENDIF}
    { SKILL27 P2: commit'lenen PK onbellegi icin toplu konum ipuclari
    doldurulur (sonraki UPDATE'lerde dizin aramasi tekrarini onler).
    Bakim adimidir; hata commit basarisini bozmaz. }
  try
    PkOrdFillHints;
  except
    on E: Exception do NotePost('pk konum ipuclari', E);
  end;
{$IFDEF APPLPROF}
    CMark(3);
{$ENDIF}
  { SKILL22 §2 (P1-A): commit edilen degisiklikler artik geri alinamaz;
    undo gunlugu BOSALTILIR. Bu yapilmazsa sonraki bir ROLLBACK daha once
    commit edilmis indeks degisikliklerini geri alirdi (veri kaybi). }
  FIdxCs.Enter;
  try
    IdxUndoClear;
  finally
    FIdxCs.Leave;
  end;
{$IFDEF APPLPROF}
    CMark(4);
{$ENDIF}
  // SKILL12: disk indeksleri HEAP COMMIT'INDEN SONRA yazilir. Sirayla:
  //   (1) heap WAL commit + fsync  -> yeni LSN = L
  //   (2) disk agaci Commit, damga = L
  // Arada cokme olursa damga != L olur ve acilista indeks veriden
  // yeniden insa edilir; yani indeks asla "eski ama gecerli" gorunmez.
  { SKILL9 (Fix 9s): bu noktadan sonrasi DURABIL commit'in BAKIMIDIR.
    Her adim ayri sarilir: biri patlasa da digerleri kosar ve ifade
    BASARILI doner (aksi halde cagiran yeniden dener -> duplicate PK). }
  try
    FlushDiskIdxOnCommit;
  except
    on E: Exception do NotePost('disk indeksi yazimi', E);
  end;
{$IFDEF APPLPROF}
    CMark(5);
{$ENDIF}
    // P5: commit `.gen`i ilerletti.
    // P5: commit oturum ici kopyalar commit edilen her seyi
  // zaten icerdigi icin yeni damgada gecerlidir; tazelemek commit sonrasi
  // gereksiz O(n) yeniden insayi onler. (Yabanci commit burada tazelenmez.)
  try
    RefreshMemIdxStamps;
  except
    on E: Exception do NotePost('bellek indeksi damgasi', E);
  end;
{$IFDEF APPLPROF}
    CMark(6);
{$ENDIF}
  // SKILL12: islem icinde kurulan indeksler (DDL batch'i) ertelenmisti;
  // simdi diske yazilir. Sira: once heap damgasi ilerledi, sonra agac.
  try
    PersistPendingDiskIdx;
  except
    on E: Exception do NotePost('ertelenmis indeks', E);
  end;
{$IFDEF APPLPROF}
    CMark(7);
{$ENDIF}
  try
    ClearSavepoints;   // v3.2
  except
    on E: Exception do NotePost('kayit noktasi temizligi', E);
  end;
  try
    ClearSchemaSnapshot;
  except
    on E: Exception do NotePost('sema yedegi temizligi', E);
  end;
  // F2-7: Sema kalici olarak yazildi; "kasitli silindi" isaretleri artik
  // gerekli degil. Temizlenmezse GuardSchemaLoss sonraki gercek kayiplari
  // (koruma) sessizce atlar.
  SetLength(FIntentDrop, 0);
{$IFDEF APPLPROF}
  CDump;
{$ENDIF}
end;

procedure TVTableDb.AbortBatch;
// KV tamponu atilir; indeksler undo gunlugunden TERSTEN geri alinir.
// Gunluk gecersizse (DDL/savepoint/bellek siniri) ESKI davranis: indeksler
// veriden yeniden kurulur. Her iki yol da tam ve tutarli sonuc uretir.
var
  kv: TPair<string, TTableDef>;
  opkv: TPair<Int64, TList<TIdxOp>>;
  j, i: Integer;
  done: Boolean;
  hadSchema: Boolean;
  touched: TList<Int64>;
begin
  ResetBatchTableCache;
  PkOrdInvalidateAll;
  // R-22 Full: geri alma tum indeksleri VERIDEN yeniden kurar; surmekte
  // olan CONCURRENTLY insalari da bu noktada iptal edilir (sonuctan
  // vazgec: indeks INVALID kalir). Bekleyen islemler islem isaretli
  // olmadigindan ayirt edilemez; iptal tek GUVENLI secenektir.
  // R2-B-3: yalniz BU oturumun (ve sahibi 0 olan) insalari iptal edilir;
  // baska oturumun CONCURRENTLY insasi korunur.
  StopConcBuilders('', True);
  FKvB.AbortBatch;
  // SKILL12: geri alinan islemde disk agaclarina uygulanmis degisiklikler
  // COMMIT EDILMEDI (dosyaya hic yazilmadi). Bellekteki kopyalar atilir;
  // dosya son commit'lenmis haliyle kalir, yani hala tutarlidir.
  InvalidateDiskIdx;
  ClearSavepoints;   // v3.2
  // R-11: geri alinan islemde ertelenen satirlar da gecerlidir artik;
  // COMMIT'e kadar bekleyen liste TEMIZLENMEZSE sonraki gercek
  // COMMIT'te "satir kayboldu" hatasi verir (rollback edilmis bir
  // satiri denetlemeye calisir).
  // R2-B-3: yalniz kendi (ve sahibi 0) girdilerimiz silinir.
  ClearDeferredOwn;
  { SKILL22 §2 (P1-A): islem icinde DDL yapildiysa indeks kumesi/semasi
    degismistir; undo gunlugu yalniz satir mutasyonlarini kapsar. Bu
    durumda HIZLI YOL kullanilmaz, indeksler veriden yeniden kurulur. }
  hadSchema := FSchemaDirty;
  RestoreSchemaSnapshot;
  { SKILL9 (Fix 2b): yedek, islem basinda alinan katalogdur. Islem icinde
    bir tam tazeleme olduysa yedek DAHA ESKI olabilir; bir sonraki yazma
    kilidi katalogu diskten yeniden yukler. }
  FSchemaLoadedGen := -1;
  { SKILL22 §2 (P1-A): HIZLI YOL. Gunluk gecerliyse her indeks O(n) yeniden
    kurulmaz; yalniz batch'te degisen girdiler geri alinir (O(degisen)).
    1M satirda tek satirlik ROLLBACK ~40 s yerine mikrosaniyeler surer. }
  done := False;
  touched := TList<Int64>.Create;
  FIdxCs.Enter;
  try
    // SKILL12: geri alinan DDL'in ertelenmis indeks yazimi da iptal edilir.
    SetLength(FIdxPersistPending, 0);
    if FIdxUndoValid and (not hadSchema) then
    begin
      { Bekleyen islemler HIC uygulanmadi; indekslere dokunmadan atilir
        (uygulansalardi gunluk zaten onlari kapsardi). }
      for opkv in FIdxOps do
        opkv.Value.Free;
      FIdxOps.Clear;
      done := IdxUndoApply(touched);
      for i := 0 to touched.Count - 1 do
      begin
        FMemIdx.Remove(touched[i]);   // dizi cache'i bayat
        { P5: DAMGA DUSURULMEZ. IdxUndoApply basarili olduysa skiplist
          degisikligi geri almis ve tx ONCESI heap durumuna donmustur; bu
          durum da damganin temsil ettigi durumdur. Damgayi burada dusurmek
          skiplist'i de gecersiz saydiriyordu: sonraki okuma hem dizi hem
          skiplist'i atiyor, FEngCs tutulurken yeniden insa da yapilamadigi
          icin BOS indeks sunuluyordu (index_rollback R1/R2/R4 kirildi:
          "a='a1'" 1 satir yerine 0 satir). Yalniz dizi kopyasi bayattir;
          skiplist bir sonraki okumada ondan yeniden malzeme edilir. }
        RemoveDirty(touched[i]);
      end;
      if done then
        for kv in FTables do
          if FPkIdx.ContainsKey(kv.Value.TableId) then
            FPkIdxDirty.AddOrSetValue(kv.Value.TableId, True);
    end;
    if not done then
      IdxUndoInvalidate;   // guvenli yol: veriden tam yeniden insa
    IdxUndoClear;
    SetLength(FCommitStampKeys, 0);
    SetLength(FCommitStampBefore, 0);
  finally
    FIdxCs.Leave;
    touched.Free;
  end;
  if not done then
    for kv in FTables do
      for j := 0 to High(kv.Value.Idx) do
        if not kv.Value.Idx[j].Invalid then   // R-22: INVALID indeks kurulmaz
          BuildOneIndex(kv.Value, j);
end;

procedure TVTableDb.Close;
begin
  { SKILL9 (Fix 2b): motor geri cagrimini birak; kapanan ornege isaret
    eden bir kanca kalmamali. }
  if FRefreshNotify <> nil then
  begin
    FRefreshNotify.SetFullRefreshHandler(nil, nil);
    FRefreshNotify := nil;
  end;
  FlushAutoIncCache;   // P-64: onbellekteki sayaci sozluge yazdir (yoksa SaveSchema bayat sayac yazar)
  ResetBatchTableCache;
  // sayaclari kalici yap; Close asla patlamaz
  try
    if FSchemaDirty or FAutoIncDirty then
      SaveSchema;
  except
  end;
  // R-22 Full: surmekte olan CONCURRENTLY insalari IPTAL edilir (sonuctan
  // vazgecilir; indeks INVALID kalir — PostgreSQL'deki yarida kalan insa
  // gibi). Insa bellek-icidir: yeniden acilista devam ETMEZ; indeks ya
  // DROP edilir ya da yeniden CREATE edilir.
  StopConcBuilders;
  // SKILL30 §1: ertelenmis disk indeksi yazimlari durabil hale getirilir.
  // Kapanis asla patlamaz; hata yutulur, acilista damga/Durable kontrolu
  // indeksi gecersiz sayip heap'ten yeniden kurar.
  try
    FlushDurableDiskIdx;
  except
  end;
  try
    RebuildPendingDiskIdx;
  except
  end;
  // F-36: tetikleyici govdeleri AST nesnesidir; Close ile serbest
  // birakilmazsa yeniden acilan oturumda ayni AST'ye erisilir.
  ClearTriggers;
  FlushRetiredSkips;
end;

function TVTableDb.FindCol(const T: TTableDef; const Col: string): Integer;
var
  i: Integer;
  n: string;
begin
  n := VDbNorm(Col);
  for i := 0 to High(T.Cols) do
    if T.Cols[i].Name = n then Exit(i);
  Result := -1;
end;

procedure TVTableDb.CheckConstraints(const T: TTableDef; var Vals: TStrArray; const ExcludePk: string);
// Tip dogrula (+tarih normallestir), NOT NULL ve UNIQUE denetle.
// UNIQUE'te ayni satir (ExcludePk) sayilmaz; bos (=NULL) degerler sayilmaz.
//
// ONCE YAVAS YOL: UNIQUE denetimi SIRALI indeks dizisini okuyordu; dizi
// kirliyse once FlushIdxPending calisiyor ve 20.000 satirlik toplu yazmada
// HER INSERT tum diziyi yeniden siraliyordu (27 ms/satir = 9 dakika).
//
// SIMDI: UNIQUE kolonlar icin nedensel tutulan "deger -> sahip pk" haritasi
// (FIdxUniq) kullanilir -> O(1), siralamayi TETIKLEMEZ. Harita yoksa
// eski yola dusulur.
var
  i, k: Integer;
  e: TIdxEntries;
  hasIdx: Boolean;
  lo, hi: Integer;
  ikey: string;              // F2-23: UNIQUE bilesik indeks anahtari
  rkey: string;             // F-18: ifade UNIQUE karsilastirma anahtari
  eCtype: Byte;             // F-18
  icols: TIntArray;          // F2-23: indeks kolonlari (kopyasiz referans)
  nparts: Integer;           // B-5: indeksin kolon sayisi (IdxColsOf yerine)
  firstCol: Integer;         // B-5: indeksin ilk kolonu
  jkey: string;              // B-5: tam tarama karsilastirma anahtari
  partIdx: Integer;          // B-5: bolme kolonunun konumu (cagri basina bir kez)
  pks: TStrArray;
  rows: TStrMatrix;
  ik: Int64;
  um: TDictionary<string, string>;
  sahip: string;
  hasUniq: Boolean;   // B-02
  mapReady: Boolean;  // SKILL32: harita hazir mi, anahtar var mi ayri
begin
  { B-5: bolme kolonu konumu satir basina degil, cagri basina bir kez
    cozulur. ONCEDEN her kolonda `T.PartType <> ''` ve
    `T.Cols[i].Name = T.PartCol` dize karsilastirmasi tekrarlaniyordu. }
  partIdx := -1;
  if T.PartType <> '' then
  begin
    k := 0;
    while (k <= High(T.Cols)) and (T.Cols[k].Name <> T.PartCol) do Inc(k);
    if k <= High(T.Cols) then partIdx := k;
  end;
  for i := 0 to High(T.Cols) do
  begin
    if Vals[i] <> '' then
    begin
      if (T.Cols[i].Ctype = VCT_INT) or (T.Cols[i].Ctype = VCT_STR) then
      begin
        { P-33: INT icin hizli yol — VDbParseInt dogrulamasi atlaniyor.
          Kanonik olmayan degerler EncodeRow'da yakalanir (hata verilir).
          Yalnizca bosluk/NULL denetimi yapilir.
          P-35: TEXT icin de ayni yol — VDbNormValue zaten yalnizca
          Trim + NULL denetimi yapar; temiz degerlerde fonksiyon cagrisi
          ve ara atama tamamen atlanir. }
        if (Length(Vals[i]) = 4) and SameText(Vals[i], 'NULL') then
          Vals[i] := ''
        else if (Vals[i][1] <= ' ') or (Vals[i][Length(Vals[i])] <= ' ') then
          Vals[i] := VDbNormValue(T.Cols[i].Ctype, Vals[i],
            T.Cols[i].Prec, T.Cols[i].Scale);
      end
      else
        Vals[i] := VDbNormValue(T.Cols[i].Ctype, Vals[i],
          T.Cols[i].Prec, T.Cols[i].Scale);
    end;
    // M4: VECTOR(n) boyut/format dogrulamasi (INSERT/UPDATE/Batch/copy).
    if (T.Cols[i].VecDim > 0) and (Vals[i] <> '') and
       (not VDbVectorDimOK(Vals[i], T.Cols[i].VecDim)) then
      raise EVDbException.CreateFmt(ecTypeMismatch,
        'VECTOR(%d) bekleniyor: %s', [T.Cols[i].VecDim, T.Cols[i].Name]);
    if T.Cols[i].NotNull and (Vals[i] = '') then
      raise EVDbException.Create(ecNotNullViolation, 'NOT NULL ihlali: ' + T.Cols[i].Name);
    // R-13 Full: bolme anahtari NULL olamaz (hangi bolume dusecegi
    // hesaplanamazdi). INSERT ve UPDATE yollari CheckConstraints'ten
    // gectigi icin tek noktada denetlenir.
    if (partIdx = i) and (Vals[i] = '') then
      raise EVDbException.Create(ecNotNullViolation,
        'partition anahtari NULL olamaz: ' + T.PartCol);
    if T.Cols[i].Unique and (Vals[i] <> '') then
    begin
      // hizli yol: deger -> sahip pk haritasi
      ik := IdxKey(T.TableId, i);
      // B-02: harita aramasi yaprak kilit altinda
      FIdxCs.Enter;
      try
        mapReady := FIdxUniq.TryGetValue(ik, um);
        if mapReady then
          hasUniq := um.TryGetValue(Vals[i], sahip);
      finally
        FIdxCs.Leave;
      end;
      if mapReady then
      begin
        if hasUniq and (sahip <> ExcludePk) then
          raise EVDbException.Create(ecUniqueViolation, 'UNIQUE ihlali: ' + T.Cols[i].Name);
        Continue;
      end;
      // harita henuz kurulmadiysa kur ve tekrar dene
      // R-22: INVALID indeks (concurrent insa) kurulMAZ -> asagiya tam
      // taramaya dusulur; unique denetimi insa sirasinda da DOGRU surer.
      for k := 0 to High(T.Idx) do
        if (T.Idx[k].Col = i) and not T.Idx[k].Invalid then   // R-22
        begin
          BuildOneIndex(T, k);
          Break;
        end;
      FIdxCs.Enter;   // B-02
      try
        mapReady := FIdxUniq.TryGetValue(ik, um);
        if mapReady then
          hasUniq := um.TryGetValue(Vals[i], sahip);
      finally
        FIdxCs.Leave;
      end;
      if mapReady then
      begin
        if hasUniq and (sahip <> ExcludePk) then
          raise EVDbException.Create(ecUniqueViolation, 'UNIQUE ihlali: ' + T.Cols[i].Name);
        Continue;
      end;
      // indeks tanimli degilse tam tara
      hasIdx := TryGetMemIndex(T.TableId, i, e);
      if hasIdx and VDbIdxRange(e, T.Cols[i].Ctype, '=', Vals[i], lo, hi) then
      begin
        for k := lo to hi - 1 do
          if e[k].Pk <> ExcludePk then
            raise EVDbException.Create(ecUniqueViolation, 'UNIQUE ihlali: ' + T.Cols[i].Name);
      end
      else if not hasIdx then
      begin
        ScanRows(T.Name, pks, rows);
        for k := 0 to High(pks) do
          if (pks[k] <> ExcludePk) and (rows[k][i] = Vals[i]) then
            raise EVDbException.Create(ecUniqueViolation, 'UNIQUE ihlali: ' + T.Cols[i].Name);
      end;
    end;
  end;
  // F2-23: CREATE UNIQUE INDEX kisiti. ONCEDEN bu tanim hicbir yerde
  // zorlanmiyordu: parser UNIQUE kelimesini yutup bayragi motora
  // tasimiyordu, TIdxDef'te de alan yoktu. Sonuc `CREATE UNIQUE INDEX`
  // sessizce HIC BIR SEY yapmiyordu (tek ve cok kolonlu).
  // Burada bilesik indeks anahtarinin TAMAMI ayni olan BASKA bir satir
  // varsa reddedilir. Bos (=NULL) deger sayilmaz.
  for i := 0 to High(T.Idx) do
  begin
    if not T.Idx[i].Uniq then Continue;
    // F-18: EXPRESSION UNIQUE — anahtar ifadeden gelir
    if T.Idx[i].ExprText <> '' then
    begin
      if not VDbExprVal(T.Idx[i].ExprText, Vals, T.Cols, ikey, eCtype) then
        Continue;              // ifade hesaplanamadiysa bu kisit denetlenmez
      if ikey = '' then Continue;   // NULL sayilmaz
      ik := IdxKeyPos(T, i);
      FIdxCs.Enter;   // B-02
      try
        mapReady := FIdxUniq.TryGetValue(ik, um);
        if mapReady then
          hasUniq := um.TryGetValue(ikey, sahip);
      finally
        FIdxCs.Leave;
      end;
      if mapReady then
      begin
        if hasUniq and (sahip <> ExcludePk) then
          raise EVDbException.Create(ecUniqueViolation,
            'UNIQUE ihlali: ' + T.Idx[i].Name);
        Continue;
      end;
      // harita henuz kurulmadiysa kur
      if not T.Idx[i].Invalid then   // R-22: concurrent insa kurulmaz
        BuildOneIndex(T, i);
      FIdxCs.Enter;   // B-02
      try
        mapReady := FIdxUniq.TryGetValue(ik, um);
        if mapReady then
          hasUniq := um.TryGetValue(ikey, sahip);
      finally
        FIdxCs.Leave;
      end;
      if mapReady then
      begin
        if hasUniq and (sahip <> ExcludePk) then
          raise EVDbException.Create(ecUniqueViolation,
            'UNIQUE ihlali: ' + T.Idx[i].Name);
        Continue;
      end;
      ScanRows(T.Name, pks, rows);
      for k := 0 to High(pks) do
        if pks[k] <> ExcludePk then
        begin
          VDbExprVal(T.Idx[i].ExprText, rows[k], T.Cols, rkey, eCtype);
          if (rkey <> '') and (rkey = ikey) then
            raise EVDbException.Create(ecUniqueViolation,
              'UNIQUE ihlali: ' + T.Idx[i].Name);
        end;
      Continue;
    end;
    { B-5: IdxColsOf her satirda TIntArray kopyasi ayiriyordu. Kolon listesi
      zaten T.Idx[i].Cols'ta durur; sabit referans yeterlidir. Tek kolonlu
      indekste (Cols bos) hic ayirma yapmadan dogrudan deger alinir. }
    if Length(T.Idx[i].Cols) > 0 then
    begin
      icols := T.Idx[i].Cols;   // referans paylasimi; kopya YOK
      nparts := Length(icols);
      firstCol := icols[0];
      ikey := VDbIdxJoin(Vals, icols);
    end
    else
    begin
      icols := nil;
      nparts := 1;
      firstCol := T.Idx[i].Col;
      if (firstCol >= 0) and (firstCol < Length(Vals)) then
        ikey := Vals[firstCol]
      else
        ikey := '';
    end;
    if ikey = '' then Continue;
    // SKILL32: bilesik UNIQUE indeksin de deger->pk haritasi tutulur.
    // ONCEDEN yalniz tek kolonlu UNIQUE icin harita kuruluyordu; bilesik
    // UNIQUE her INSERT'te tam tablo taramasi yapiyor ve FIdxUniq
    // guncellenmedigi icin indeks yardimi da kalici olmuyordu.
    ik := IdxKeyPos(T, i);
    FIdxCs.Enter;
    try
      mapReady := FIdxUniq.TryGetValue(ik, um);
      if mapReady then
        hasUniq := um.TryGetValue(ikey, sahip);
    finally
      FIdxCs.Leave;
    end;
    if mapReady then
    begin
      if hasUniq and (sahip <> ExcludePk) then
        raise EVDbException.Create(ecUniqueViolation,
          'UNIQUE ihlali: ' + T.Idx[i].Name);
      Continue;
    end;
    if not T.Idx[i].Invalid then
      BuildOneIndex(T, i);
    FIdxCs.Enter;
    try
      mapReady := FIdxUniq.TryGetValue(ik, um);
      if mapReady then
        hasUniq := um.TryGetValue(ikey, sahip);
    finally
      FIdxCs.Leave;
    end;
    if mapReady then
    begin
      if hasUniq and (sahip <> ExcludePk) then
        raise EVDbException.Create(ecUniqueViolation,
          'UNIQUE ihlali: ' + T.Idx[i].Name);
      Continue;
    end;
    // hizli yol: indeks dizisinden ilk kolonun TUM karsiliklarini al
    // (cok kolonlu indeks girdileri PARCA PARCA sirali oldugu icin ham
    // dize uzerinde ikili arama GECERSIZDIR; once ilk parca blogu
    // alinir, sonra tam anahtar esitligi denetlenir).
    if TryGetMemIndex(T.TableId, T.Idx[i].Col, e) then
    begin
      if nparts <= 1 then
      begin
        lo := 0; hi := 0;
        if VDbIdxRange(e, T.Cols[firstCol].Ctype, '=', ikey, lo, hi) then
          for k := lo to hi - 1 do
            if e[k].Pk <> ExcludePk then
              raise EVDbException.Create(ecUniqueViolation,
                'UNIQUE ihlali: ' + T.Idx[i].Name);
      end
      else
      begin
        // ONEMLI: VDbIdxRangeL'e parca degil TAM kodlanmis anahtar verilir;
        // icerideki VDbIdxPartOf(ikey,0) dogru sekilde ilk parcayi ayirir.
        // Once ilk parca ELDE EDILIP verilseydi, degerin kendi icindeki #1
        // yeniden ayirici sayilir ve karsilastirma bozulurdu.
        lo := 0; hi := 0;
        if VDbIdxRangeLK(e, T.Cols[firstCol].Ctype, '=', ikey, nparts, lo, hi) then
          for k := lo to hi - 1 do
            if (e[k].Pk <> ExcludePk) and (e[k].Key = ikey) then
              raise EVDbException.Create(ecUniqueViolation,
                'UNIQUE ihlali: ' + T.Idx[i].Name);
      end;
    end
    else
    begin
      // indeks bellekte yok: tam tara
      ScanRows(T.Name, pks, rows);
      for k := 0 to High(pks) do
      begin
        if pks[k] = ExcludePk then Continue;
        if icols <> nil then
          jkey := VDbIdxJoin(rows[k], icols)
        else if (firstCol >= 0) and (firstCol < Length(rows[k])) then
          jkey := rows[k][firstCol]
        else
          jkey := '';
        if jkey = ikey then
          raise EVDbException.Create(ecUniqueViolation,
            'UNIQUE ihlali: ' + T.Idx[i].Name);
      end;
    end;
  end;
end;

function TVTableDb.RefValueExists(const Rt: TTableDef; ColIdx: Integer; const V: string): Boolean;
// Referans deger baska tabloda var mi? (PK ise O(1), indexli ise dilim, degilse tara)
var
  src: TIdxSource;
  k: Integer;
  pks: TStrArray;
  rows: TStrMatrix;
begin
  Result := False;
  // F2-22: PkIndex<0 ise PK tanimlanmamis; bu yol kullanilmaz.
  if (Rt.PkIndex >= 0) and (ColIdx = Rt.PkIndex) then
    Exit(ReadRow(Rt.Name, V, pks));
  if TryGetIdxSource(Rt.TableId, ColIdx, src) then
    Exit(IdxSourceCount(src, '=', V) > 0);
  ScanRows(Rt.Name, pks, rows);
  for k := 0 to High(pks) do
    if rows[k][ColIdx] = V then Exit(True);
end;

// ---- R-18: RBAC ----
function TVTableDb.PrivName(APriv: Byte): string;
var
  K: TPrivKind;
begin
  K := TPrivKind(APriv);
  case K of
    pkSelect: Result := 'SELECT';
    pkInsert: Result := 'INSERT';
    pkUpdate: Result := 'UPDATE';
    pkDelete: Result := 'DELETE';
    pkAll:    Result := 'ALL';
  else
    Result := 'BILINMIYOR(' + IntToStr(APriv) + ')';
  end;
end;

procedure TVTableDb.CreateRole(const AName: string; ASuper: Boolean);
var
  r: TRoleDef;
begin
  if Trim(AName) = '' then
    raise EVDbException.Create(ecInvalidName, 'rol adi bos olamaz');
  r.Name := VDbNorm(AName);
  if FRoles.ContainsKey(r.Name) then
    raise EVDbException.Create(ecObjectExists, 'rol var: ' + r.Name);
  r.Super := ASuper;
  FRoles.AddOrSetValue(r.Name, r);
  MarkSchema;
end;

procedure TVTableDb.DropRole(const AName: string);
var
  i: Integer;
  nm: string;
  k: Cardinal;
begin
  nm := VDbNorm(AName);
  if not FRoles.ContainsKey(nm) then
    raise EVDbException.Create(ecNotFound, 'rol yok: ' + nm);
  FRoles.Remove(nm);
  // Role verilmis izinler de düşer (orphan izin bir ise yaramaz).
  i := 0;
  while i < FGrants.Count do
    if FGrants[i].Role = nm then
    begin
      FGrants.Delete(i);   // dizi silinince INDISKAYDIRILIR
    end
    else
      Inc(i);
  if FCurrentRole = nm then FCurrentRole := '';
  { v3.58: oturum bazli roller de dusurulur. Aksi halde rol silindikten
    sonra o oturumda "bilinmeyen rol" kalir; RoleCan artik bunu REDDETTIGI
    icin oturum kilitlenirdi (guvenli ama kullanilamaz). }
  for k in FRoleBySession.Keys do
    if FRoleBySession[k] = nm then
      FRoleBySession.Remove(k);
  MarkSchema;
end;

function TVTableDb.RoleCount: Integer;
begin
  Result := FRoles.Count;
end;

function TVTableDb.GrantCount: Integer;
begin
  Result := FGrants.Count;
end;

function TVTableDb.RoleExists(const AName: string): Boolean;
begin
  Result := FRoles.ContainsKey(VDbNorm(AName));
end;

procedure TVTableDb.GrantPriv(const ATable: string; APriv: Byte;
  const ARole: string);
var
  g: TGrantDef;
  i: Integer;
begin
  if not RoleExists(ARole) then
    raise EVDbException.Create(ecNotFound, 'rol yok: ' + VDbNorm(ARole));
  g.Table := VDbNorm(ATable);
  g.Priv := APriv;
  g.Role := VDbNorm(ARole);
  for i := 0 to FGrants.Count - 1 do
    if (FGrants[i].Table = g.Table) and (FGrants[i].Priv = g.Priv) and
       (FGrants[i].Role = g.Role) then
      Exit;   // ayni izin iki kez verilmez
  FGrants.Add(g);
  MarkSchema;
end;

procedure TVTableDb.RevokePriv(const ATable: string; APriv: Byte;
  const ARole: string);
var
  i: Integer;
  t, r: string;
begin
  t := VDbNorm(ATable);
  r := VDbNorm(ARole);
  i := 0;
  while i < FGrants.Count do
    if (FGrants[i].Table = t) and (FGrants[i].Priv = APriv) and
       (FGrants[i].Role = r) then
      FGrants.Delete(i)
    else
      Inc(i);
  MarkSchema;
end;

function TVTableDb.EffectiveRole: string;
var
  sid: Cardinal;
begin
  { v3.58: oturumun kendi rolu varsa o; yoksa varsayilan (gomulu) rol.
    `TVTableDb` tum baglantilarca PAYLASILIR (PG wire her istemciye ayni Ftb
    uzerinde ayri TVSql verir), bu yuzden rol tek bir alanda tutulamaz. }
  sid := VDbGetTxnSession;
  if (sid <> 0) and FRoleBySession.TryGetValue(sid, Result) then Exit;
  Result := FCurrentRole;
end;

procedure TVTableDb.BindSessionPrincipal(ASessionId: Cardinal;
  const AUser, ASqlRole: string);
begin
  { F-46 (SKILL6 02): kimligi dogrulanmis principal'i oturuma baglar.
    Taban rol bos olabilir; o durumda oturum HICBIR sey yapamaz
    (fail-closed), motor yoneticisi sayilmaz. }
  if ASessionId = 0 then Exit;
  FUserBySession.AddOrSetValue(ASessionId, AUser);
  if ASqlRole = '' then
  begin
    FBaseRoleBySession.Remove(ASessionId);
    FRoleBySession.Remove(ASessionId);
  end
  else
  begin
    FBaseRoleBySession.AddOrSetValue(ASessionId, VDbNorm(ASqlRole));
    FRoleBySession.AddOrSetValue(ASessionId, VDbNorm(ASqlRole));
  end;
end;

procedure TVTableDb.ReleaseSessionState(ASessionId: Cardinal);
begin
  { F-46: oturum kapaninca TUM kimlik/rol durumu silinir. ONCEDEN
    FRoleBySession girdisi birakiliyordu; ayni kimlik yeniden kullanilirsa
    yeni baglanti eski rolu MIRAS ALIRDI. }
  if ASessionId = 0 then Exit;
  FUserBySession.Remove(ASessionId);
  FBaseRoleBySession.Remove(ASessionId);
  FRoleBySession.Remove(ASessionId);
end;

function TVTableDb.SessionUser(ASessionId: Cardinal): string;
begin
  Result := '';
  if ASessionId = 0 then Exit;
  FUserBySession.TryGetValue(ASessionId, Result);
end;

function TVTableDb.SessionBaseRole(ASessionId: Cardinal): string;
begin
  Result := '';
  if ASessionId = 0 then Exit;
  FBaseRoleBySession.TryGetValue(ASessionId, Result);
end;

procedure TVTableDb.SetCurrentRole(const AName: string);
var
  sid: Cardinal;
  base, nm: string;
  rd: TRoleDef;
begin
  { v3.58: OTURUM BAZLI ROL. `TVTableDb` tum baglantilarca paylasilir; rol
    artik oturum kimligiyle saklanir, boylece bir istemcinin `SET ROLE`
    cagrisi digerlerini ETKILEMEZ.
    F-46 (SKILL6 02): iki davranis degisikligi.
    (1) `SET ROLE NONE` artik BOS role degil, oturumun TABAN rolune doner
        (PostgreSQL'de oturum kullanicisinin rolu). ONCEDEN NONE = '' idi ve
        '' "sinirsiz" anlamina geldigi icin `SET ROLE NONE` bir YETKI
        YUKSELTMESI oluyordu.
    (2) Kimligi dogrulanmis bir principal varsa rol degistirme SERBEST
        DEGILDIR: yalnizca taban role veya (taban rol super ise) var olan bir
        role gecilebilir. Uyelik (GRANT role TO role) modeli henuz yok;
        super olmayan principal yalnizca kendi roluyle calisir. }
  sid := VDbGetTxnSession;
  if (sid <> 0) and FUserBySession.ContainsKey(sid) then
  begin
    base := SessionBaseRole(sid);
    if (AName = '') or SameText(AName, 'NONE') then
    begin
      if base = '' then FRoleBySession.Remove(sid)
      else FRoleBySession.AddOrSetValue(sid, base);
      Exit;
    end;
    nm := VDbNorm(AName);
    if not RoleExists(nm) then
      raise EVDbException.Create(ecNotFound, 'rol yok: ' + nm);
    if SameText(nm, base) then
    begin
      FRoleBySession.AddOrSetValue(sid, nm);
      Exit;
    end;
    if (base <> '') and FRoles.TryGetValue(base, rd) and rd.Super then
    begin
      FRoleBySession.AddOrSetValue(sid, nm);
      Exit;
    end;
    raise EVDbException.CreateFmt(ecPermissionDenied,
      'yetkisiz: "%s" kullanicisi "%s" rolu uyeligine sahip degil',
      [SessionUser(sid), nm]);
  end;
  // Gomulu (principal yok) kullanim: eski davranis korunur.
  if (AName = '') or (SameText(AName, 'NONE')) then
  begin
    if sid <> 0 then FRoleBySession.Remove(sid) else FCurrentRole := '';
    Exit;
  end;
  if not RoleExists(AName) then
    raise EVDbException.Create(ecNotFound, 'rol yok: ' + VDbNorm(AName));
  if sid <> 0 then
    FRoleBySession.AddOrSetValue(sid, VDbNorm(AName))
  else
    FCurrentRole := VDbNorm(AName);
end;

function TVTableDb.RoleCan(const ATable: string; APriv: Byte): Boolean;
var
  g: TRoleDef;
  i: Integer;
  t, cur: string;
  sidCan: Cardinal;
begin
  cur := EffectiveRole;
  { F-46 (SKILL6 02): BOS ROL YALNIZCA GOMULU KULLANIMDA SINIRSIZDIR.
    Bir principal bagliysa (kimligi dogrulanmis uzak kullanici) bos rol =
    HICBIR yetki. ONCEDEN burada kosulsuz `Exit(True)` vardi: SCRAM ile
    dogrulanan her istemci, hicbir GRANT olmadan motor yoneticisi oluyordu. }
  if cur = '' then
  begin
    sidCan := VDbGetTxnSession;
    if (sidCan <> 0) and FUserBySession.ContainsKey(sidCan) then Exit(False);
    Exit(True);
  end;
  { v3.58: BILINMEYEN ROL ARTIK REDDEDILIR. ONCEDEN `Exit(True)` idi: semada
    olmayan bir rol adi (yazim hatasi, silinmis rol) TUM yetkileri aciyordu. }
  if not FRoles.TryGetValue(cur, g) then Exit(False);
  if g.Super then Exit(True);
  t := VDbNorm(ATable);
  for i := 0 to FGrants.Count - 1 do
    if (FGrants[i].Role = cur) and
       ((FGrants[i].Table = t) or (FGrants[i].Table = '*')) and
       ((FGrants[i].Priv = APriv) or (FGrants[i].Priv = Byte(pkAll))) then
      Exit(True);
  Result := False;
end;

procedure TVTableDb.RequirePriv(const ATable: string; APriv: Byte);
begin
  if not RoleCan(ATable, APriv) then
    raise EVDbException.CreateFmt(ecPermissionDenied,
      'yetkisiz: rol "%s" tablo "%s" uzerinde %s iznine sahip degil',
      [EffectiveRole, VDbNorm(ATable), PrivName(APriv)]);
end;

{ ---- R-19: ROW LEVEL SECURITY ---- }

procedure TVTableDb.SetRls(const ATable: string; AOn: Boolean);
var t: string;
begin
  t := VDbNorm(ATable);
  if AOn then FRlsOn.AddOrSetValue(t, True)
  else FRlsOn.Remove(t);
  MarkSchema;
end;

function TVTableDb.RlsEnabled(const ATable: string): Boolean;
var v: Boolean;
begin
  if FRlsOn.Count = 0 then Exit(False);   // SKILL30: RLS hic etkin degil
  Result := FRlsOn.TryGetValue(VDbNorm(ATable), v) and v;
end;

procedure TVTableDb.CreatePolicy(const ATable, AName: string; ACmd: Byte;
  const AUsing, ACheck: string);
var
  t, n: string;
  i: Integer;
  p: TPolicyDef;
begin
  t := VDbNorm(ATable);
  n := VDbNorm(AName);
  if (ACmd > 4) then
    raise EVDbException.Create(ecSyntaxError, 'policy komutu gecersiz');
  for i := 0 to FPolicies.Count - 1 do
    if (FPolicies[i].Table = t) and (FPolicies[i].Name = n) then
      raise EVDbException.Create(ecObjectExists,
        'politika zaten var: ' + t + '.' + n);
  p.Table := t;
  p.Name := n;
  p.Cmd := ACmd;
  p.UsingText := AUsing;
  p.CheckText := ACheck;
  FPolicies.Add(p);
  MarkSchema;
end;

procedure TVTableDb.DropPolicy(const ATable, AName: string);
var
  t, n: string;
  i: Integer;
begin
  t := VDbNorm(ATable);
  n := VDbNorm(AName);
  i := 0;
  while i < FPolicies.Count do
    if (FPolicies[i].Table = t) and (FPolicies[i].Name = n) then
      FPolicies.Delete(i)
    else
      Inc(i);
  MarkSchema;
end;

function TVTableDb.PolicyCount: Integer;
begin
  Result := FPolicies.Count;
end;

{ Super rol veya rol belirtilmemisse R-18 mantigiyla ayni sekilde RLS de
  uygulanmaz: yetki sistemi opt-in'dir. }
function TVTableDb.RlsApplies(const ATable: string): Boolean;
var
  r: TRoleDef;
  cur: string;
  sidRls: Cardinal;
begin
  Result := RlsEnabled(ATable);
  if not Result then Exit;
  cur := EffectiveRole;   // v3.58: oturum bazli rol
  { F-46 (SKILL6 02): bos rol YALNIZCA gomulu kullanimda RLS'i atlar.
    Kimligi dogrulanmis bir principal'in rolu yoksa RLS uygulanir
    (fail-closed): onceden burada kosulsuz `Exit(False)` vardi ve uzak
    kullanici politikasiz tam tabloyu gorebiliyordu. }
  if cur = '' then
  begin
    sidRls := VDbGetTxnSession;
    if (sidRls <> 0) and FUserBySession.ContainsKey(sidRls) then Exit;
    Exit(False);
  end;
  if not FRoles.TryGetValue(cur, r) then Exit(False);
  if r.Super then Exit(False);
end;

function TVTableDb.RlsUsing(const ATable: string; ACmd: Byte): TStrArray;
var
  i, k: Integer;
  t: string;
begin
  SetLength(Result, 0);
  if not RlsApplies(ATable) then Exit;
  t := VDbNorm(ATable);
  for i := 0 to FPolicies.Count - 1 do
    if (FPolicies[i].Table = t) and (FPolicies[i].UsingText <> '') and
       (FPolicies[i].Cmd in [0, ACmd]) then
    begin
      k := Length(Result);
      SetLength(Result, k + 1);
      Result[k] := FPolicies[i].UsingText;
    end;
end;

function TVTableDb.RlsCheck(const ATable: string; ACmd: Byte): TStrArray;
var
  i, k: Integer;
  t: string;
  p: TPolicyDef;
begin
  SetLength(Result, 0);
  if not RlsApplies(ATable) then Exit;
  t := VDbNorm(ATable);
  for i := 0 to FPolicies.Count - 1 do
    if (FPolicies[i].Table = t) and
       (FPolicies[i].Cmd in [0, ACmd]) then
    begin
      // WITH CHECK varsa o kullanilir; yoksa USING de gecerlidir
      // (PostgreSQL: INSERT icin USING, UPDATE icin USING varsayilandir).
      p := FPolicies[i];
      if p.CheckText <> '' then
      begin
        k := Length(Result);
        SetLength(Result, k + 1);
        Result[k] := p.CheckText;
      end
      else if (p.UsingText <> '') and (p.Cmd <> 1) then
      begin
        k := Length(Result);
        SetLength(Result, k + 1);
        Result[k] := p.UsingText;
      end;
    end;
end;

procedure TVTableDb.SetDeferred(AOn: Boolean);
{ R-11: DEFERRED -> IMMEDIATE gecisi. IMMEDIATE'a donuldugu anda
  birikmis ertelenen satirlar ANINDA denetlenir (SQL standardi:
  "SET CONSTRAINTS ... IMMEDIATE" bekleyen denetimleri hemce yurutur).
  Ihlal varsa exception firlatilir; cagiran (executor) hatayi kullaniciya
  iletir ve transaction hala acik kalir. }
begin
  FDeferred := AOn;
  if not AOn then
    // IMMEDIATE'a donuldu: ertelenen satirlar ANINDA denetlenir.
    CheckDeferredNow;
end;

function TVTableDb.DeferrableFk(const T: TTableDef): Boolean;
var
  i: Integer;
begin
  for i := 0 to High(T.Fks) do
    if T.Fks[i].Deferrable <> 0 then Exit(True);
  Result := False;
end;

procedure TVTableDb.DoCheckDeferred;
begin
  CheckDeferredNow;
end;

function TVTableDb.HasDeferredFor(ASid: Cardinal): Boolean;
var
  i: Integer;
begin
  Result := False;
  for i := 0 to FDeferredRows.Count - 1 do
    if (i >= FDeferredRowSids.Count) or (FDeferredRowSids[i] = 0) or
       (FDeferredRowSids[i] = ASid) then
      Exit(True);
end;

procedure TVTableDb.CheckDeferredNow;
// COMMIT oncesi cagrilir: ertelenen satirlar NİHAİ haliyle yeniden
// denetlenir. Ihlal varsa exception firlatilir; CommitBatch bunu
// yakalayip dosyayi geri sarar (rollback).
var
  i: Integer;
  t: TTableDef;
  vals: TStrArray;
  entry: string;
  sep: Integer;
  tbl, pk: string;
  saved: Boolean;
  dup: TStringList;
  sid: Cardinal;
begin
  { v3.4: liste GLOBAL. Baska bir oturum acikken bu listeyi denetlemek ve
    temizlemek o oturumun ertelenen satirlarini SESSIZCE kaybettirirdi;
    bunun yerine ACIK hata (veri kaybi yok). }
  if (FDeferredRows.Count > 0) and (not FKvB.SoleWriter) then
    raise EVDbException.Create(ecLockConflict,
      'DEFERRABLE FK: ertelenen satirlar varken baska bir oturumun acik ' +
      'islemi var; once onu COMMIT/ROLLBACK edin');
  if FDeferredRows.Count = 0 then Exit;
  saved := FDeferred;
  FDeferred := False;     // yeniden denetimde tekrar erteleme
  sid := VDbGetTxnSession;   // R2-B-3
  dup := TStringList.Create;
  dup.Sorted := True;
  dup.Duplicates := dupIgnore;
  try
    // Ayni (tablo, pk) birkerez denetlensin: bir satir bir islemde
    // birkac kez yazilabilir, her seferinde denetmek gereksiz.
    for i := 0 to FDeferredRows.Count - 1 do
    begin
      // R2-B-3: yalniz sahibi 0 (ham API) ya da bu oturum olan girdiler.
      if (FDeferredRowSids[i] <> 0) and (FDeferredRowSids[i] <> sid) then
        Continue;
      entry := FDeferredRows[i];
      sep := Pos(#1, entry);
      if sep <= 0 then Continue;
      dup.Add(VDbNorm(Copy(entry, 1, sep - 1)) + #1 +
              Copy(entry, sep + 1, MaxInt));
    end;
    for i := 0 to dup.Count - 1 do
    begin
      entry := dup[i];
      sep := Pos(#1, entry);
      tbl := Copy(entry, 1, sep - 1);
      pk  := Copy(entry, sep + 1, MaxInt);
      if not FTables.TryGetValue(tbl, t) then Continue;
      // Satir COMMIT'e kadar silinmis olabilir. Cocuk satiri silinmisse
      // dogrulanacak BIR SEY kalmaz -> gecersiz sayilir ve atlanir.
      if not ReadRow(t.Name, pk, vals) then Continue;
      CheckFk(t, vals);
    end;
  finally
    FDeferred := saved;
    // Denetim bitti (basari da hata da). Ihlal halinde liste
    // temizlenmezse, COMMIT reddedildikten sonra kullanici ayni
    // hatayi tekrar alir. R2-B-3: yalniz kendi girdilerimiz silinir.
    ClearDeferredOwn;
    dup.Free;
  end;
end;

procedure TVTableDb.CheckFk(const T: TTableDef; const Vals: TStrArray);
begin
  CheckFkEx(T, Vals, nil);
end;

procedure TVTableDb.CheckFkEx(const T: TTableDef; const Vals: TStrArray;
  const Nulls: TNulArr);
var
  i, k: Integer;
  rt: TTableDef;
  rc: Integer;
  pk: string;
  maskOn: Boolean;
begin
  // P-32: FK yoksa hicbir sey yapma (en yaygin durum).
  if Length(T.Fks) = 0 then Exit;
  maskOn := (Nulls <> nil) and (Length(Nulls) > 0);
  // ---- R-11: DEFERRABLE FK ertelemesi ----
  // Yalniz (a) acik bir batch icinde, (b) SET CONSTRAINTS ... DEFERRED
  // etkin ve (c) tabloda DEFERRABLE bir FK varken ertelenir. Batch disinda
  // erteleme anlamsizdir: COMMIT yok, denetim ne zaman yapilacagi bilinmez.
  if FDeferred and FKvB.InBatch and DeferrableFk(T) and (T.PkIndex >= 0) then
  begin
    { v3.4: ertelenen satir listesi GLOBALDIR. Coklu yazmada A'nin COMMIT'i
      B'nin ertelenen satirlarini denetleyip listeyi silerdi (sessiz
      butunluk kaybi). Erteleme yalniz TEK yazma islemi varken kullanilir. }
    if not FKvB.SoleWriter then
      raise EVDbException.Create(ecLockConflict,
        'DEFERRABLE FK: baska bir oturumun acik islemi var; ' +
        'tek yazma isleminde calisin veya SET CONSTRAINTS ... IMMEDIATE kullanin');
    pk := Vals[T.PkIndex];
    FDeferredRows.Add(T.Name + #1 + pk);
    FDeferredRowSids.Add(VDbGetTxnSession);   // R2-B-3: paralel sahiplik
    Exit;
  end;
  for i := 0 to High(T.Fks) do
  begin
    if maskOn then
    begin
      // Gercek NULL FK: referans aranmaz (SQL: NULL FK her zaman gecerlidir).
      if (T.Fks[i].Col < Length(Nulls)) and Nulls[T.Fks[i].Col] then Continue;
    end
    else if Vals[T.Fks[i].Col] = '' then Continue; // NULL serbest
    { B-6: TFkDef.RefTable/RefCol semaya yazilirken VDbNorm'lanir
      (CreateTable/LoadSchema/Rename); T.Name ve Cols[].Name da normalize
      tutulur. Bu yuzden satir basina VDbNorm cagrisi ve FindCol icindeki
      ikinci VDbNorm gereksizdir; karsilastirmalar birebir ayni sonucu verir. }
    // F2-12: kendine referansta hedef tablo T'nin kendisi (zaten var).
    if T.Fks[i].RefTable = T.Name then
      rt := T
    else if not FTables.TryGetValue(T.Fks[i].RefTable, rt) then
      raise EVDbException.Create(ecForeignKeyViolation, 'FK hedef tablo yok: ' + T.Fks[i].RefTable);
    rc := -1;
    for k := 0 to High(rt.Cols) do
      if rt.Cols[k].Name = T.Fks[i].RefCol then
      begin
        rc := k;
        Break;
      end;
    if rc < 0 then
      raise EVDbException.Create(ecForeignKeyViolation, 'FK hedef kolon yok: ' + T.Fks[i].RefCol);
    if not RefValueExists(rt, rc, Vals[T.Fks[i].Col]) then
      raise EVDbException.CreateFmt(ecForeignKeyViolation, 'FOREIGN KEY ihlali: %s.%s=%s kayitli degil',
        [T.Name, T.Cols[T.Fks[i].Col].Name, Vals[T.Fks[i].Col]]);
  end;
end;

procedure TVTableDb.NoteTableNulls(const AName: string);
{ v3.71 / SKILL6 03 (F-49, 2c): yazilan satir gercek NULL tasiyorsa tablo
  isaretlenir. Isaret yalniz hizli yollarin secimi icindir: satirlarin
  kendisi maskesini tasir, veri kaybi riski yoktur. Sema kaydina '#N'
  satiri olarak yazilir; yeniden acilista hizli yollar yine kapanir.
  Concurrent DDL yoksa (SoleWriter) hemen yazilir; aksi halde isaret
  tembel yazim icin kirli birakilir. }
var
  key: string;
  tq: TTableDef;
begin
  key := VDbNorm(AName);
  if not FTables.TryGetValue(key, tq) then Exit;
  if tq.HasNulls then Exit;
  tq.HasNulls := True;
  FTables.AddOrSetValue(key, tq);
  // Onbellek kopyalari da isaretlenir: sonraki maskesiz yazma yollari
  // (tetikleyici/MV/INSERT..SELECT) dogru kurali ('' = gercek bos metin)
  // gormeli, yoksa gercek '' sessizce NULL'a donusurdu.
  if FBatchTableCached and (FBatchTableDef.Name = tq.Name) then
    FBatchTableDef.HasNulls := True;
  if FOpenTDefValid and (FOpenTDef.Name = tq.Name) then
    FOpenTDef.HasNulls := True;
  if FKvB.InBatch then
    FSchemaDirty := True
  else if FKvB.SoleWriter then
    SaveSchema
  else
    FSchemaDirty := True;
end;

procedure TVTableDb.ClearDeferredOwn;
// R2-B-3: ertelenen FK listesinden yalniz sahibi 0 (ham API) ya da
// cagiran oturum olan girdileri kaldirir. Iki liste her zaman paralel
// kalir; baska oturumun girdileri korunur.
var
  i: Integer;
  sid: Cardinal;
begin
  if FDeferredRows = nil then Exit;
  sid := VDbGetTxnSession;
  for i := FDeferredRows.Count - 1 downto 0 do
    if (FDeferredRowSids[i] = 0) or (FDeferredRowSids[i] = sid) then
    begin
      FDeferredRows.Delete(i);
      FDeferredRowSids.Delete(i);
    end;
end;

procedure TVTableDb.PutRow(const T: TTableDef; const Pk: string;
  const Vals: TStrArray; const Nulls: TNulArr = nil);
var
  j: Integer;
  b, oldB: TBytes;
  key: QWord;
  exTid: Word;
  exPk: string;
  exVals: TStrArray;
  hasMask, anyNull: Boolean;

  function ColNull(AIdx: Integer): Boolean; inline;
  begin
    if hasMask then Result := (AIdx < Length(Nulls)) and Nulls[AIdx]
    else Result := (AIdx >= Length(Vals)) or (Vals[AIdx] = '');
  end;
begin
  hasMask := (Nulls <> nil) and (Length(Nulls) > 0);
  anyNull := False;
  CheckRowWritable(T.Name, Pk);
  // R-13 Full: bolme anahtari NULL olamaz (hangi bolume dusecegi
  // hesaplanamazdi). PostgreSQL uyumlu kural; INSERT ve UPDATE yollarinin
  // ikisi de PutRow'dan gectigi icin tek noktada denetlenir.
  if T.PartType <> '' then
  begin
    j := 0;
    while (j < Length(T.Cols)) and (T.Cols[j].Name <> T.PartCol) do Inc(j);
    if (j < Length(T.Cols)) and ColNull(j) then
      raise EVDbException.Create(ecNotNullViolation,
        'partition anahtari NULL olamaz: ' + T.PartCol);
  end;
  { B-11: PutRow'a ozel P-56 prefix onbellegi. Ayni tabloya ardisik
    PUT/UPDATE'larda VDbNorm+UTF8Encode+tablo-kismi FNV tekrarlanmaz.
    Saf-ASCII pk'da Insert ile ayni hizli yol; sonuc VDbHashKey ile birebir.
    R2-D-1: Insert'in FPrefixCacheName alani BURADA KULLANILMAZ. Insert'in
    P-67 bayrak onbellegi "FPrefixCacheName=X ise bayraklar X icindir"
    degismeziyle calisir; PutRow o alani yazarsa degismez bozulur ve sonraki
    INSERT IDENTITY/GENERATED taramasini atlardi. }
  if FPutPrefixName <> T.Name then
  begin
    FPutPrefixName := T.Name;
    FPutPrefixVal := VDbHashKeyPrefix(T.Name);
  end;
  if (Length(Pk) > 0) and VDbIsPureAscii(Pk) then
    key := VDbHashKeyBytes(FPutPrefixVal, PByte(@Pk[1]), Length(Pk))
  else
    key := VDbHashKey(T.Name, Pk);
  if FKvB.Get(key, oldB) then
  begin
    // DIKKAT: kararÄ±n esas belirleyicisi exPk'dir; TID karÅŸÄ±laÅŸtÄ±rmasÄ±
    // F-34 MV'lerinde anlamsÄ±zdÄ±r. Normal tabloda exPk esitse aynÄ± satÄ±r
    // gÃ¼ncellemesidir (upsert) -> hata yok.
    if DecodeRow(oldB, exTid, exPk, exVals) and (exPk <> Pk) then
      raise EVDbException.CreateFmt(ecHashCollision,
        'VDb: hash carpismasi (%s, %s)', [T.Name, Pk]);
  end;
  if hasMask then b := EncodeRowEx(T.TableId, Pk, T, Vals, Nulls)
  else b := EncodeRow(T.TableId, Pk, T, Vals);
  if hasMask then
    for j := 0 to High(Nulls) do
      if Nulls[j] then begin anyNull := True; Break; end;
  // NOT: WriteAheadWAL cagrisi KALDIRILDI. Gerekce: mevcut WAL duzeni
  // replay yapmiyor (ReplayWAL stub) ve her cagri .wal'i bastan aciyor
  // (fmCreate) â€” yani hem ise yaramiyor hem her satirda dosya aciyordu.
  // Gercek dayaniklilik: batch basina tek fsync + BATCHEND + recovery.
  FKvB.Put(key, b);
  if anyNull then NoteTableNulls(T.Name);
  // Indeksleri guncelle (cok kolonlu destekli).
  // B-11: Insert'teki P-65 HasIdxWork kapisi - is yoksa cagri tamamen atlanir.
  if HasIdxWork(T) then
    IdxAddRow(T, Vals, Pk, -1);
end;

procedure TVTableDb.SetFkAction(const Table, Column, RefTable: string;
  const OnEvent, Action: string);
// ON DELETE/ON UPDATE aksiyonunu degistirir (ALTER TABLE yerine).
var
  t: TTableDef;
  ci: Integer;
  i: Integer;
  nt: TTableDef;
begin
  t := GetTable(Table);
  ci := FindCol(t, Column);
  if ci < 0 then raise EVDbException.Create(ecColumnNotFound, 'kolon yok: ' + Column);
  nt := t;
  for i := 0 to High(nt.Fks) do
    if (nt.Fks[i].Col = ci) and
       ((RefTable = '') or (nt.Fks[i].RefTable = VDbNorm(RefTable))) then
    begin
      if SameText(OnEvent, 'DELETE') then
        nt.Fks[i].OnDelete := VDbFkAction(Action)
      else if SameText(OnEvent, 'UPDATE') then
        nt.Fks[i].OnUpdate := VDbFkAction(Action)
      else
        raise EVDbException.Create(ecSyntaxError, 'ON DELETE veya ON UPDATE bekleniyor: ' + OnEvent);
    end;
  FTables.AddOrSetValue(nt.Name, nt);
  MarkSchema;
end;

type
  // FK referans aksiyonu: hangi cocuk tablosunda, hangi FK'da, ne yapilacak
  // ve etkilenen cocuk satirlarinin PK'lari.
  TFkCascade = record
    Child: string;          // cocuk tablo adi
    ChildId: Word;          // cocuk tablo kimligi
    Col: Integer;           // cocuktaki FK kolonu
    Ctype: Byte;            // FK kolonunun tipi
    Action: string;         // VDB_FK_CASCADE / SETNULL / SETDEFAULT
    DefVal: string;         // SET DEFAULT icin kolonun DEFAULT'i
    Pks: TStrArray;         // etkilenen cocuk satirlari
  end;
  TFkCascadeSet = array of TFkCascade;

procedure TVTableDb.CheckRestrict(const T: TTableDef; const ParentVals: TStrArray;
  const Mode, NewVal: string; const RefColFilter: Integer);
// Ebeveyn satiri silinecek/guncellenince cocuklara ne olacak?
//  - RESTRICT (varsayilan): kullaniliyorsa hata
//  - CASCADE              : cocuk satirlari da silinir / yeni degere guncellenir
//  - SET NULL             : cocuk FK kolonu NULL yapilir
//  - SET DEFAULT          : kolonun DEFAULT'i yazilir
// Mode: 'DELETE' (ebeveyn siliniyor) | 'UPDATE' (ebeveyn degeri degisiyor)
//
// IKI ASAMALI. Asama 1: tum cocuk FK'lar denetlenir ve RESTRICT ihlali
// HENUZ HICBIR YAZMA YAPILMADEN bildirilir. Asama 2: kaskadlar uygulanir.
// Tek asamali olsaydi, FTables siralamasina bagli olarak bir cocuk tablosu
// CASCADE ile silinirken sonraki tablo RESTRICT hatasi verip batch geri
// alsa bile o kosudaki yan etkiler birikiyordu.
var
  kv: TPair<string, TTableDef>;
  i, rc, n: Integer;
  e: TIdxEntries;
  lo, hi: Integer;
  pks: TStrArray;
  rows: TStrMatrix;
  act: string;
  newVals: TStrArray;
  newNulls: TNulArr;
  cdef: string;
  hits: TStrArray;
  plan: TFkCascadeSet;
  child: TTableDef;
  c2: TFkCascade;
  ownBatch: Boolean;

  function FindHits(const Child2: TTableDef; const FkIx: Integer): TStrArray;
  // Bu FK icin ParentVals[rc]'e isaret eden cocuk satirlarinin PK'lari.
  var
    ii: Integer;
    src: TIdxSource;
    ee: TIdxEntries;
    l2, h2: Integer;
    pp: TStrArray;
    rr: TStrMatrix;
    res: TStrArray;
  begin
    SetLength(res, 0);
    if TryGetIdxSource(Child2.TableId, Child2.Fks[FkIx].Col, src) then
    begin
      if IdxSourceRange(src, '=', ParentVals[rc], ee) > 0 then
        for ii := 0 to High(ee) do
        begin
          SetLength(res, Length(res) + 1);
          res[High(res)] := ee[ii].Pk;
        end;
    end
    else
    begin
      ScanRows(Child2.Name, pp, rr);
      for ii := 0 to High(pp) do
        if rr[ii][Child2.Fks[FkIx].Col] = ParentVals[rc] then
        begin
          SetLength(res, Length(res) + 1);
          res[High(res)] := pp[ii];
        end;
    end;
    Result := res;
  end;
begin
  // F2-12: Kaskad zinciri Delete -> CheckRestrict -> Delete -> ...
  // seklinde ozguc doner. CASCADE'li bir CYCLE (a -> b -> a) sonsuza
  // kadar doner (yigin tasmasi / sonsuz silme). Derinlik siniri koyulur.
  Inc(FCascadeDepth);
  try
    if FCascadeDepth > VDB_MAX_CASCADE_DEPTH then
      raise EVDbException.CreateFmt(ecLimit,
        'FK kaskad derinligi asildi (>%d). Muhtemelen CASCADE dongusu var; ' +
        'once veriyi elle duzeltin.', [VDB_MAX_CASCADE_DEPTH]);
    // ------------------------- Asama 1: denetim -------------------------
    SetLength(plan, 0);
    for kv in FTables do
    begin
      // F2-12: ONCEDEN `if kv.Key = T.Name then Continue` ile kendine
      // referans veren tablo (node -> node) TUMDEN denetlenmiyordu:
      // RESTRICT calismiyor, CASCADE calismiyor -> silinen ebeveynin
      // cocugu orphan kaliyordu. Artik kendi tablo da denetlenir.
      for n := 0 to High(kv.Value.Fks) do
      begin
      if kv.Value.Fks[n].RefTable <> T.Name then Continue;
      rc := FindCol(T, kv.Value.Fks[n].RefCol);
      if (rc < 0) or (rc >= Length(ParentVals)) or (ParentVals[rc] = '') then Continue;
      // F1-4: UPDATE'te yalniz degisen referans kolonuna ait FK'lari isle.
      // (Eskiden tum FK'lar NewVal ile eziliyordu; ilgisiz kolondaki
      //  degisiklikte bile RESTRICT atiliyordu.)
      if (RefColFilter >= 0) and (rc <> RefColFilter) then Continue;
      if SameText(Mode, 'UPDATE') then act := kv.Value.Fks[n].OnUpdate
      else act := kv.Value.Fks[n].OnDelete;
      if act = '' then act := VDB_FK_RESTRICT;
      if (act <> VDB_FK_CASCADE) and (act <> VDB_FK_SETNULL) and
         (act <> VDB_FK_SETDEFAULT) then act := VDB_FK_RESTRICT;
      hits := FindHits(kv.Value, n);
      if Length(hits) = 0 then Continue;
      if act = VDB_FK_RESTRICT then
        raise EVDbException.CreateFmt(ecForeignKeyViolation, 'FOREIGN KEY ihlali: %s kullaniliyor (%s)',
          [T.Name, kv.Key]);
      c2.Child := kv.Key;
      c2.ChildId := kv.Value.TableId;
      c2.Col := kv.Value.Fks[n].Col;
      c2.Ctype := kv.Value.Cols[c2.Col].Ctype;
      c2.Action := act;
      c2.DefVal := '';
      if act = VDB_FK_SETDEFAULT then
        if kv.Value.Cols[c2.Col].HasDef then
          c2.DefVal := kv.Value.Cols[c2.Col].Def;
      c2.Pks := hits;
      SetLength(plan, Length(plan) + 1);
      plan[High(plan)] := c2;
    end;
  end;
  if Length(plan) = 0 then Exit;   // hicbir sey etkilenmiyor

  // ---------------------- Asama 2: kaskadlari uygula ----------------------
  // Kaskad yazan bir islem varsa kendi batch'ini ac (yoksa ust batch'e
  // yazilir; DeleteWhere's toplu isi zaten kendi batch'inde).
  ownBatch := not FKvB.InBatch;
  if ownBatch then FKvB.BeginBatch;
  try
    for i := 0 to High(plan) do
    begin
      child := GetTable(plan[i].Child);
      if plan[i].Action = VDB_FK_CASCADE then
      begin
        if SameText(Mode, 'UPDATE') then
          // cocugun FK kolonu yeni ebeveyn degerine cekilir
          for n := 0 to High(plan[i].Pks) do
          begin
            if not ReadRowEx(child.Name, plan[i].Pks[n], newVals, newNulls) then Continue;
            newVals[plan[i].Col] := NewVal;
            if plan[i].Col < Length(newNulls) then newNulls[plan[i].Col] := False;
            PutRow(child, plan[i].Pks[n], newVals, newNulls);
          end
        else
          for n := 0 to High(plan[i].Pks) do
            Delete(child.Name, plan[i].Pks[n]);
      end
      else
        // SET NULL / SET DEFAULT
        for n := 0 to High(plan[i].Pks) do
        begin
          if not ReadRowEx(child.Name, plan[i].Pks[n], newVals, newNulls) then Continue;
          newVals[plan[i].Col] := plan[i].DefVal;   // SET NULL -> DefVal = ''
          // F-49 (2c): SET NULL gercek NULL yazar; SET DEFAULT bir degerdir.
          if plan[i].Col < Length(newNulls) then
            newNulls[plan[i].Col] := plan[i].DefVal = '';
          PutRow(child, plan[i].Pks[n], newVals, newNulls);
        end;
    end;
    // R2-D-3: abort kolu zaten TVTableDb.AbortBatch (indeksleri veriden
    // yeniden kurar). Commit de ayni seviyede olmali: F1-9 deseni geregi
    // FlushAutoIncCache + ResetBatchTableCache + FSchemaDirty yazimi.
    // BeginBatch burada FKvB.BeginBatch'tir; TVTableDb.CommitBatch bunun
    // ustune yalniz guvenli ek isler yapar (FSnapActive ise ClearSchema...).
    if ownBatch then CommitBatch;
  except
    if ownBatch then AbortBatch;
    raise;
  end;
  finally
    // F2-12: her cikista (basari/hata) sayaci geri al
    Dec(FCascadeDepth);
  end;
end;

function TVTableDb.MaxPkInt(const T: TTableDef): Int64;
var
  pks: TStrArray;
  rows: TStrMatrix;
  i: Integer;
  v: Int64;
begin
  Result := 0;
  ScanRows(T.Name, pks, rows);
  for i := 0 to High(pks) do
    if VDbParseInt(pks[i], v) and (v > Result) then
      Result := v;
end;

function TVTableDb.IdxKey(TableId: Word; ColIdx: Integer): Int64;
begin
  Result := (Int64(TableId) shl 32) or Int64(LongWord(ColIdx));
end;

function TVTableDb.IdxKeyPos(const T: TTableDef; IdxPos: Integer): Int64;
// Indeksi ADRESLEME anahtari. Normal indekslerde bu = IdxKey(col), yani
// geri uyumlu. Diger turler sentetik bir numara alir ki ayni kolondaki
// normal indeksle (veya baska bir ifade indeksiyle) CARISMASIN:
//   partial : 16384 + IdxPos
//   ifade   : 32768 + IdxPos
var
  syn: Integer;
begin
  syn := 0;
  if T.Idx[IdxPos].Predicate <> '' then syn := 16384 + IdxPos
  else if T.Idx[IdxPos].ExprText <> '' then syn := 32768 + IdxPos;
  if syn <> 0 then
    Result := (Int64(T.TableId) shl 32) or Int64(LongWord(syn))
  else
    Result := IdxKey(T.TableId, T.Idx[IdxPos].Col);
end;

function TVTableDb.IdxKeyOfRow(const T: TTableDef; IdxPos: Integer;
  const Vals: TStrArray): string;
// Indeks anahtari: kolon indeksi mi ifade indeksi mi?
// F-18: ifade indeksi -> ifade satir basina hesaplanir; HESAPLANAMAZSA
// bos string doner ve satir indekslenmez (guvenli taraf).
var
  ev, ct: Byte;
  v: string;
begin
  if T.Idx[IdxPos].ExprText <> '' then
  begin
    if not VDbExprVal(T.Idx[IdxPos].ExprText, Vals, T.Cols, v, ct) then
      Exit('');
    Exit(v);
  end;
  { SKILL28 P1: tek kolonlu indekste IdxColsOf her satirda gecici
    TIntArray kopyasi uretiyordu; dogrudan kolon degerini kullan. }
  if Length(T.Idx[IdxPos].Cols) = 0 then
    Exit(Vals[T.Idx[IdxPos].Col]);
  if Length(T.Idx[IdxPos].Cols) = 1 then
    Exit(Vals[T.Idx[IdxPos].Cols[0]]);
  Result := VDbIdxJoin(Vals, IdxColsOf(T, IdxPos));
end;

function TVTableDb.IdxCtypeOfPos(const T: TTableDef; IdxPos: Integer): Byte;
// Indeks anahtarinin siralama tipi. F-18: ifade indeksi icin tip
// ifadeden cikarilir; cikarilamazsa metin (guvenli: byte sirasi).
var
  probe: string;
  ct: Byte;
  i, ci2: Integer;
begin
  if T.Idx[IdxPos].ExprText = '' then
  begin
    if Length(T.Idx[IdxPos].Cols) > 0 then
      Result := T.Cols[T.Idx[IdxPos].Cols[0]].Ctype
    else
      Result := T.Cols[T.Idx[IdxPos].Col].Ctype;
    Exit;
  end;
  // ifade metnindeki ILK kolonun tipini kullan (basit ve yeterli).
  // Taban yoksa VCT_STR: yalnizca daraltma yapar, sonuc WHERE dogrular.
  ct := VCT_STR;
  i := 1;
  while i <= Length(T.Idx[IdxPos].ExprText) do
  begin
    if ((T.Idx[IdxPos].ExprText[i] >= 'a') and (T.Idx[IdxPos].ExprText[i] <= 'z')) or
        ((T.Idx[IdxPos].ExprText[i] >= 'A') and (T.Idx[IdxPos].ExprText[i] <= 'Z')) or
        (T.Idx[IdxPos].ExprText[i] = '_') then
    begin
      probe := '';
      while (i <= Length(T.Idx[IdxPos].ExprText)) and
            (((T.Idx[IdxPos].ExprText[i] >= 'a') and (T.Idx[IdxPos].ExprText[i] <= 'z')) or
             ((T.Idx[IdxPos].ExprText[i] >= 'A') and (T.Idx[IdxPos].ExprText[i] <= 'Z')) or
             ((T.Idx[IdxPos].ExprText[i] >= '0') and (T.Idx[IdxPos].ExprText[i] <= '9')) or
             (T.Idx[IdxPos].ExprText[i] = '_')) do
      begin
        probe := probe + T.Idx[IdxPos].ExprText[i];
        Inc(i);
      end;
      if SameText(probe, 'LOWER') or SameText(probe, 'UPPER') or
         SameText(probe, 'TRIM') or SameText(probe, 'LENGTH') or
         SameText(probe, 'ABS') then
      begin
        i := Length(T.Idx[IdxPos].ExprText);   // fonksiyon: metin kabul et
        Break;
      end;
      for ci2 := 0 to High(T.Cols) do
        if VDbNorm(T.Cols[ci2].Name) = VDbNorm(probe) then
        begin
          ct := T.Cols[ci2].Ctype;
          Exit(ct);
        end;
    end
    else
      Inc(i);
  end;
  Result := ct;
end;

type
  { H6-sort (2026-10-19): paralel indeks siralamasi. Parcalar bagimsiz
    araliklar uzerinde siralanir (her isci yalniz KENDI araligina yazar),
    sonra tek gecisli k-yonlu birlestirme ile birlestirilir. Karsilastirma
    kurallari eski Hoare yoluyla BIREBIR aynidir; sonuc deterministiktir. }
  TIdxSortMode = (ismGen, ismNum, ismMulti);
  TIdxSortCtx = record
    E: TIdxEntries;
    Keys: array of Int64;
    IsNull: array of Boolean;
    Ctype: Byte;
    Ctypes: TByteArray;
    Mode: TIdxSortMode;
  end;
  PIdxSortCtx = ^TIdxSortCtx;

const
  VDB_SORT_PAR_MIN = 50000;        // altinda paralel kurulum maliyeti anlamsiz
  VDB_SORT_PAR_MAX = 4000000;      // ustunde birlesme icin bellek ikiye katlanmasin

function IdxSortCmpIdx(const S: TIdxSortCtx; i, j: Integer): Integer;
begin
  case S.Mode of
    ismNum:
      begin
        if S.IsNull[i] then
        begin
          if S.IsNull[j] then Result := 0 else Result := -1;
        end
        else if S.IsNull[j] then Result := 1
        else if S.Keys[i] < S.Keys[j] then Result := -1
        else if S.Keys[i] > S.Keys[j] then Result := 1
        else Result := 0;
      end;
    ismMulti: Result := VDbIdxMultiCmp(S.E[i].Key, S.E[j].Key, S.Ctypes);
  else
    Result := VDbIdxCmp(S.E[i].Key, S.E[j].Key, S.Ctype);
  end;
  if Result = 0 then Result := CompareStr(S.E[i].Pk, S.E[j].Pk);
end;

{ Tek araligi (in-place) sirala. VdbParallelFor is parcayi bu yordama verir. }
procedure IdxSortRange(ACtx: Pointer; AChunkIx, ALo, AHi: Integer);
var
  S: PIdxSortCtx;

  procedure QS(L, H: Integer);
  var
    i, j, c: Integer;
    tmp: TIdxEntry;
    tmpK: Int64;
    tmpN: Boolean;
    pivKey, pivPk: string;
    pivK: Int64;
    pivNull: Boolean;
    mid: Integer;
  begin
    i := L; j := H;
    mid := (L + H) div 2;
    pivKey := S^.E[mid].Key;
    pivPk := S^.E[mid].Pk;
    if S^.Mode = ismNum then
    begin
      pivK := S^.Keys[mid];
      pivNull := S^.IsNull[mid];
    end
    else
    begin
      pivK := 0; pivNull := False;
    end;
    repeat
      while True do
      begin
        case S^.Mode of
          ismNum:
            begin
              if S^.IsNull[i] then
              begin
                if pivNull then c := 0 else c := -1;
              end
              else if pivNull then c := 1
              else if S^.Keys[i] < pivK then c := -1
              else if S^.Keys[i] > pivK then c := 1
              else c := 0;
            end;
          ismMulti: c := VDbIdxMultiCmp(S^.E[i].Key, pivKey, S^.Ctypes);
        else
          c := VDbIdxCmp(S^.E[i].Key, pivKey, S^.Ctype);
        end;
        if c = 0 then c := CompareStr(S^.E[i].Pk, pivPk);
        if c < 0 then Inc(i) else Break;
      end;
      while True do
      begin
        case S^.Mode of
          ismNum:
            begin
              if S^.IsNull[j] then
              begin
                if pivNull then c := 0 else c := -1;
              end
              else if pivNull then c := 1
              else if S^.Keys[j] < pivK then c := -1
              else if S^.Keys[j] > pivK then c := 1
              else c := 0;
            end;
          ismMulti: c := VDbIdxMultiCmp(S^.E[j].Key, pivKey, S^.Ctypes);
        else
          c := VDbIdxCmp(S^.E[j].Key, pivKey, S^.Ctype);
        end;
        if c = 0 then c := CompareStr(S^.E[j].Pk, pivPk);
        if c > 0 then Dec(j) else Break;
      end;
      if i <= j then
      begin
        tmp := S^.E[i]; S^.E[i] := S^.E[j]; S^.E[j] := tmp;
        if S^.Mode = ismNum then
        begin
          tmpK := S^.Keys[i]; S^.Keys[i] := S^.Keys[j]; S^.Keys[j] := tmpK;
          tmpN := S^.IsNull[i]; S^.IsNull[i] := S^.IsNull[j]; S^.IsNull[j] := tmpN;
        end;
        Inc(i); Dec(j);
      end;
    until i > j;
    if L < j then QS(L, j);
    if i < H then QS(i, H);
  end;

begin
  S := PIdxSortCtx(ACtx);
  if ALo < AHi then QS(ALo, AHi);
end;

{ Sirali parcalari TEK gecisli k-yonlu (min-heap) birlestirme. Parcalar
  Bounds[0..w] ile tanimlidir ve her biri zaten sirali olmalidir. }
procedure IdxSortMerge(S: PIdxSortCtx; const Bounds: array of Integer);
var
  w, i, hpN, outN, ch: Integer;
  resE: TIdxEntries;
  resK: array of Int64;
  resN: array of Boolean;
  heap, pos, cnt: array of Integer;

  function Less(a, b: Integer): Boolean;
  begin
    Result := IdxSortCmpIdx(S^, pos[a], pos[b]) < 0;
  end;

  procedure SiftDown(idx: Integer);
  var
    a, b, sel, t: Integer;
  begin
    while True do
    begin
      a := idx * 2 + 1;
      if a >= hpN then Break;
      b := a + 1;
      sel := a;
      if (b < hpN) and Less(heap[b], heap[a]) then sel := b;
      if Less(heap[sel], heap[idx]) then
      begin
        t := heap[idx]; heap[idx] := heap[sel]; heap[sel] := t;
        idx := sel;
      end
      else
        Break;
    end;
  end;

begin
  w := Length(Bounds) - 1;
  if w <= 1 then Exit;
  SetLength(resE, Length(S^.E));
  if S^.Mode = ismNum then
  begin
    SetLength(resK, Length(S^.Keys));
    SetLength(resN, Length(S^.IsNull));
  end;
  SetLength(heap, w); SetLength(pos, w); SetLength(cnt, w);
  for i := 0 to w - 1 do
  begin
    pos[i] := Bounds[i];
    cnt[i] := Bounds[i + 1] - Bounds[i];
    heap[i] := i;
  end;
  hpN := w;
  for i := (w div 2) - 1 downto 0 do SiftDown(i);
  outN := 0;
  while hpN > 0 do
  begin
    ch := heap[0];
    resE[outN] := S^.E[pos[ch]];
    if S^.Mode = ismNum then
    begin
      resK[outN] := S^.Keys[pos[ch]];
      resN[outN] := S^.IsNull[pos[ch]];
    end;
    Inc(outN);
    Inc(pos[ch]);
    Dec(cnt[ch]);
    if cnt[ch] <= 0 then
    begin
      heap[0] := heap[hpN - 1];
      Dec(hpN);
    end;
    if hpN > 0 then SiftDown(0);
  end;
  S^.E := resE;
  if S^.Mode = ismNum then
  begin
    S^.Keys := resK;
    S^.IsNull := resN;
  end;
end;

{ Baglamdaki diziyi (gerekirse paralel) siralar; sonuc S^.E'dedir. }
procedure IdxSortExecute(var S: TIdxSortCtx; n: Integer);
var
  usePar: Boolean;
  chunks, sz, extra, lo, i, c2: Integer;
  bounds: array of Integer;
begin
  usePar := GSortParallelEnabled and (n >= VDB_SORT_PAR_MIN) and
    (n <= VDB_SORT_PAR_MAX);
  if usePar and (not ThreadPoolReady) then usePar := InitThreadPool(0);
  if usePar and (ParallelWorkerCount < 2) then usePar := False;
  if usePar then
  begin
    chunks := ParallelWorkerCount * 2;
    if chunks > n then chunks := n;
    if chunks < 2 then
      usePar := False;
  end;
  if usePar then
  begin
    SetLength(bounds, chunks + 1);
    sz := n div chunks;
    extra := n mod chunks;
    lo := 0;
    for i := 0 to chunks - 1 do
    begin
      bounds[i] := lo;
      c2 := sz + Ord(i < extra);
      Inc(lo, c2);
    end;
    bounds[chunks] := n;
    VdbParallelForChunked(0, n - 1, chunks, IdxSortRange, @S);
    IdxSortMerge(@S, bounds);
  end
  else
    IdxSortRange(@S, 0, 0, n - 1);
end;

procedure TVTableDb.SortIdxEntries(var E: TIdxEntries; Ctype: Byte);
{ P-15a: INTEGER anahtarlarda onden-cikarilmis (decorated) anahtarla siralama.
  VDbIdxCmp her karsilastirmada 2x VDbParseInt (metin->Int64) ayistirir;
  300k girdilik PK lazy index insasinda ~5.5M karsilastirma = ~1.5 sn idi.
  Ayni Hoare parcalama korunur; anahtarlar YALNIZ BIR KEZ Int64'a cevrilir
  ve E ile paralel tasinir. Karsilastirma SONUCLARI birebir aynidir:
  NULL (bos anahtar) en onde, esitlikte Pk CompareStr tie-break, Int64
  siralamasi VDbIdxCmp(VCT_INT) ile timsalinde ayni ('010' parse edilip
  esit sayilir, tie Pk'ya duser - eskisi gibi). Parse edilemeyen anahtar
  (INT kolonda beklenmez) ya da bos dizi -> eski yol aynen calisir. }
var
  S: TIdxSortCtx;
  fi, n: Integer;
begin
  n := Length(E);
  if n <= 1 then Exit;
  S.E := E;
  S.Ctype := Ctype;
  SetLength(S.Ctypes, 0);
  S.Mode := ismGen;
  if Ctype = VCT_INT then
  begin
    SetLength(S.Keys, n);
    SetLength(S.IsNull, n);
    S.Mode := ismNum;
    for fi := 0 to n - 1 do
    begin
      if E[fi].Key = '' then
      begin
        S.IsNull[fi] := True;
        S.Keys[fi] := 0;
      end
      else if not VDbParseInt(E[fi].Key, S.Keys[fi]) then
      begin
        S.Mode := ismGen;   // beklenmeyen metin: genel yol (eskisi gibi)
        Break;
      end;
    end;
    if S.Mode <> ismNum then
    begin
      SetLength(S.Keys, 0);
      SetLength(S.IsNull, 0);
    end;
  end;
  IdxSortExecute(S, n);
  E := S.E;
end;

procedure TVTableDb.SortIdxEntriesCols(var E: TIdxEntries;
  const Ctypes: TByteArray);
// COK KOLONLU indeks siralamasi: anahtarlar #1 ile birlestirilmis,
// her parca kendi tipine gore karsilastirilir.
var
  S: TIdxSortCtx;
  n: Integer;
begin
  n := Length(E);
  if n <= 1 then Exit;
  S.E := E;
  S.Ctype := 0;
  S.Ctypes := Ctypes;
  SetLength(S.Keys, 0);
  SetLength(S.IsNull, 0);
  S.Mode := ismMulti;
  IdxSortExecute(S, n);
  E := S.E;
end;

function TVTableDb.IdxLowerBound(const E: TIdxEntries; Ctype: Byte; const Key, Pk: string): Integer;
var
  lo, hi, m, c: Integer;
begin
  lo := 0; hi := Length(E);
  while lo < hi do
  begin
    m := (lo + hi) div 2;
    c := VDbIdxCmp(E[m].Key, Key, Ctype);
    if c = 0 then c := CompareStr(E[m].Pk, Pk);
    if c < 0 then
      lo := m + 1
    else
      hi := m;
  end;
  Result := lo;
end;

function TVTableDb.HasIdxWork(const T: TTableDef): Boolean;
// P-65: IdxAddRow'yi gereken is var mi? Idx doluysa VEYA lazy PK indeksi
// kurulmussa (FPkIdx) True. Tek girdili onbellek: ayni tabloya ardisik
// INSERT'lerde ContainsKey her satirda araniyordu.
// Gecerlilik anahtari (TableId, Length(Idx)) — CREATE/DROP INDEX Idx
// sayisini degistirir; FPkIdx'e yeni giris IndexScan'de eklenir ve orada
// onbellek gecersiz kalinir (FHasIdxWorkTid := 0).
begin
  FIdxCs.Enter;
  try
    if (FHasIdxWorkTid <> T.TableId) or (FHasIdxWorkNIdx <> Length(T.Idx)) then
    begin
      FHasIdxWorkTid := T.TableId;
      FHasIdxWorkNIdx := Length(T.Idx);
      FHasIdxWork := (Length(T.Idx) > 0) or FPkIdx.ContainsKey(T.TableId);
    end;
    Result := FHasIdxWork;
  finally
    FIdxCs.Leave;
  end;
end;

procedure TVTableDb.AddDirty(const k: Int64);
// R2-B-4: FIdxDirty'ye TEK giris noktasi. FLastDirtyIdx yalniz burada
// ilerletilir; liste elemani silen her yol RemoveDirty/ClearDirty'den
// gectigi icin "FLastDirtyIdx daima listede VAR olan bir anahtardir"
// degismezi yapisal olarak korunur (tek girdilik onbellek yaniltilamaz).
// Nesil sayaci bu degismezi ayrica dogrular: onbellek yalniz (anahtar,
// nesil) cifti guncelken kullanilir; herhangi bir liste mutasyonu nesli
// artirir ve IndexOf yeniden calisir.
begin
  { B-02: ayni thread'de ic ice giris serbesttir (IdxAddRow FIdxCs
    tutarken cagirir). "Yaprak" kurali BASKA kilitlerin alinmamasidir;
    kendi kendine yeniden giris degildir. }
  FIdxCs.Enter;
  try
    if (FLastDirtyIdx <> k) or (FLastDirtyGen <> FIdxDirtyGen) then
    begin
      if FIdxDirty.IndexOf(k) < 0 then
      begin
        FIdxDirty.Add(k);
        Inc(FIdxDirtyGen);
      end;
      FLastDirtyIdx := k;
      FLastDirtyGen := FIdxDirtyGen;
    end;
  finally
    FIdxCs.Leave;
  end;
end;

procedure TVTableDb.RemoveDirty(const k: Int64);
var
  i: Integer;
begin
  FIdxCs.Enter;
  try
    i := FIdxDirty.IndexOf(k);
    if i >= 0 then FIdxDirty.Delete(i);
    FLastDirtyIdx := -1;   // B-3: liste degisti
    Inc(FIdxDirtyGen);     // R2-B-4: nesil dogrulamasi
  finally
    FIdxCs.Leave;
  end;
end;

procedure TVTableDb.ClearDirty;
begin
  FIdxCs.Enter;
  try
    FIdxDirty.Clear;
    FLastDirtyIdx := -1;   // B-3: liste bosaldi
    Inc(FIdxDirtyGen);     // R2-B-4: nesil dogrulamasi
  finally
    FIdxCs.Leave;
  end;
end;

procedure TVTableDb.IdxAddRow(const T: TTableDef; const Vals: TStrArray;
  const Pk: string; const OnlyPos: Integer);
// Satirin indeks anahtarlarini gunceller (cok kolonlu destekli).
// OnlyPos >= 0 ise yalniz o indeks guncellenir (UPDATE'te sadece degisen).
var
  j: Integer;
  k: Int64;
  l: TList<TIdxOp>;
  op: TIdxOp;
  m: TDictionary<string, string>;
  key, s: string;
  pkK: Int64;
begin
  FIdxCs.Enter;   // B-02: yaprak kilit; FKvB/GetTable/ScanRows YOK
  try
  // PK lazy index kirli isaretle (T.Idx'te PK yok, burada yakalanir)
  if FPkIdx.ContainsKey(T.TableId) then
  begin
    FPkIdxDirty.AddOrSetValue(T.TableId, True);
    // H25: PK lazy index canli skiplist olarak tutuluyorsa bekleyen islemi
    // O(log N) uygula; her yazmadan sonra tum FPkIdx'i yeniden insa etme.
    if (OnlyPos < 0) and (T.PkIndex >= 0) and
       (T.PkIndex <= High(T.Cols)) then
    begin
      pkK := IdxKey(T.TableId, T.PkIndex);
      if FSkipIdx.ContainsKey(pkK) then
      begin
        if not FIdxOps.TryGetValue(pkK, l) then
        begin
          l := TList<TIdxOp>.Create;
          FIdxOps.AddOrSetValue(pkK, l);
        end;
        op.Key := Pk;
        op.Pk := Pk;
        op.Cov := '';
        op.IsDel := False;
        l.Add(op);
        FIdxCtype.AddOrSetValue(pkK, T.Cols[T.PkIndex].Ctype);
        AddDirty(pkK);
      end;
    end;
  end;
  for j := 0 to High(T.Idx) do
  begin
    if (OnlyPos >= 0) and (j <> OnlyPos) then Continue;
    // F-17: PARTIAL indeks — kosulu SAGLAMAYAN satir indekslenmez
    if not VDbPredOK(T.Idx[j].Predicate, Vals, T.Cols) then Continue;
    key := IdxKeyOfRow(T, j, Vals);   // F-18: ifade indeksi anahtari
    // F-18: ifade hesaplanamadi (desteklenmeyen bicim) -> indekslenmez
    if (T.Idx[j].ExprText <> '') and (key = '') then Continue;
    k := IdxKeyPos(T, j);   // F-17: partial indeks ayri anahtar kullanir
    if not FIdxOps.TryGetValue(k, l) then
    begin
      l := TList<TIdxOp>.Create;
      FIdxOps.AddOrSetValue(k, l);
    end;
    op.Key := key;
    op.Pk := Pk;
    op.Cov := VDbIdxJoin(Vals, T.Idx[j].Incl);   // F-19: INCLUDE degerleri
    op.IsDel := False;
    l.Add(op);
    if T.Idx[j].ExprText <> '' then
      FIdxCtype.AddOrSetValue(k, IdxCtypeOfPos(T, j))   // F-18
    else
      FIdxCtype.AddOrSetValue(k, T.Cols[T.Idx[j].Col].Ctype);
    // UNIQUE kolon haritasi (bkz. CheckConstraints)
    // F3-5: bos (=NULL) anahtar HARITAYA YAZILMAZ. NULL degerler UNIQUE
    // denetiminde muaftir ("deger <> ''" kosulu), dolayisiyla haritadaki
    // bir bos kaydi hicbir sorguda kullanilmaz; yalnizca haritayi
    // buyutur ve sonraki gercek bir degerle ayni anahtara (AddOrSetValue)
    // yazilirsa eski NULL sahibi ezilir. BuildOneIndex zaten bos
    // anahtari atiyordu; bu yolun da ayni davranisi olmali.
    if (key <> '') and FIdxUniq.TryGetValue(k, m) then
    begin
      { SKILL22 §2 (P1-A): onceki sahip undo gunlugune yazilir. }
      if m.TryGetValue(key, s) then
      begin
        if s <> Pk then
          IdxUndoAdd(2, k, key, '', '', s, True);
      end
      else
        IdxUndoAdd(2, k, key, '', '', '', False);
      m.AddOrSetValue(key, Pk);
    end;
    // B-3: son eklenen anahtar onbellegi - ardisik satirlarda ayni indeks
    // anahtari icin O(kirli liste) IndexOf taramasi atlanir. Onbellek
    // FIdxDirty'den eleman silinen/clear edilen TUM noktalarda -1 yapilir
    // (R2-B-4: ekl/sil/clear artik tek yardimcidan gecer).
    AddDirty(k);
  end;
  finally
    FIdxCs.Leave;
  end;
end;

procedure TVTableDb.IdxDelRowLocked(const T: TTableDef; const Vals: TStrArray;
  const Pk: string; const OnlyPos: Integer);
// Satir indeksden TAMAMEN kalkiyor. Cagiran FIdxCs'i tutar.
var
  j: Integer;
  k: Int64;
  l: TList<TIdxOp>;
  op: TIdxOp;
  m: TDictionary<string, string>;
  key, s: string;
  pkK: Int64;
begin
  begin
  // PK lazy index kirli isaretle
  if FPkIdx.ContainsKey(T.TableId) then
  begin
    FPkIdxDirty.AddOrSetValue(T.TableId, True);
    // H25: canli PK skiplist'i varsa silmeyi bekleyen isleme yaz.
    if (OnlyPos < 0) and (T.PkIndex >= 0) and
       (T.PkIndex <= High(T.Cols)) then
    begin
      pkK := IdxKey(T.TableId, T.PkIndex);
      if FSkipIdx.ContainsKey(pkK) then
      begin
        if not FIdxOps.TryGetValue(pkK, l) then
        begin
          l := TList<TIdxOp>.Create;
          FIdxOps.AddOrSetValue(pkK, l);
        end;
        op.Key := Pk;
        op.Pk := Pk;
        op.Cov := '';
        op.IsDel := True;
        l.Add(op);
        FIdxCtype.AddOrSetValue(pkK, T.Cols[T.PkIndex].Ctype);
        AddDirty(pkK);
      end;
    end;
  end;
  for j := 0 to High(T.Idx) do
  begin
    if (OnlyPos >= 0) and (j <> OnlyPos) then Continue;
    // F-17: PARTIAL indeks — satir indeksde yoksa silme islemi de gerekmez
    if not VDbPredOK(T.Idx[j].Predicate, Vals, T.Cols) then Continue;
    key := IdxKeyOfRow(T, j, Vals);   // F-18
    if (T.Idx[j].ExprText <> '') and (key = '') then Continue;
    k := IdxKeyPos(T, j);   // F-17
    if not FIdxOps.TryGetValue(k, l) then
    begin
      l := TList<TIdxOp>.Create;
      FIdxOps.AddOrSetValue(k, l);
    end;
    op.Key := key;
    op.Pk := Pk;
    op.Cov := '';   // F-19: silmede deger tasinmaya gerek yok
    op.IsDel := True;
    l.Add(op);
    if T.Idx[j].ExprText <> '' then
      FIdxCtype.AddOrSetValue(k, IdxCtypeOfPos(T, j))   // F-18
    else
      FIdxCtype.AddOrSetValue(k, T.Cols[T.Idx[j].Col].Ctype);
    // UNIQUE kolon haritasi: deger -> sahip pk
    if FIdxUniq.TryGetValue(k, m) then
      if m.TryGetValue(key, s) and (s = Pk) then
      begin
        { SKILL22 §2 (P1-A): silinen sahiplik geri alinabilsin. }
        IdxUndoAdd(2, k, key, '', '', s, True);
        m.Remove(key);
      end;
    AddDirty(k);
  end;
  end;
end;

procedure TVTableDb.IdxDelRow(const T: TTableDef; const Vals: TStrArray;
  const Pk: string; const OnlyPos: Integer);
begin
  FIdxCs.Enter;   // B-02
  try
    IdxDelRowLocked(T, Vals, Pk, OnlyPos);
  finally
    FIdxCs.Leave;
  end;
end;

procedure TVTableDb.IdxDelRowsKeyedBatch(const T: TTableDef; const Pks: TStrArray;
  const IdxKeys: array of TStrArray);
// SKILL29: basit tek-kolonlu (ifade/kosul/Incl yok) indeksler icin anahtar
// metinleri cagiranda onceden uretilmis toplu silme. Genel IdxDelRowsBatch
// ile ayni sozluk/kirlilik/undo davranisi; satir matrisi cozulmez.
var
  i, j: Integer;
  pkK: Int64;
  l: TList<TIdxOp>;
  op: TIdxOp;
  m: TDictionary<string, string>;
  key, s, pk: string;
  added: Boolean;
begin
  if Length(Pks) = 0 then Exit;
  FIdxCs.Enter;
  try
    if FPkIdx.ContainsKey(T.TableId) then
    begin
      FPkIdxDirty.AddOrSetValue(T.TableId, True);
      if (T.PkIndex >= 0) and (T.PkIndex <= High(T.Cols)) then
      begin
        pkK := IdxKey(T.TableId, T.PkIndex);
        if FSkipIdx.ContainsKey(pkK) then
        begin
          if not FIdxOps.TryGetValue(pkK, l) then
          begin
            l := TList<TIdxOp>.Create;
            FIdxOps.AddOrSetValue(pkK, l);
          end;
          for i := 0 to High(Pks) do
          begin
            op.Key := Pks[i];
            op.Pk := Pks[i];
            op.Cov := '';
            op.IsDel := True;
            l.Add(op);
          end;
          FIdxCtype.AddOrSetValue(pkK, T.Cols[T.PkIndex].Ctype);
          AddDirty(pkK);
        end;
      end;
    end;

    for j := 0 to High(T.Idx) do
    begin
      if j > High(IdxKeys) then Break;
      key := '';
      l := nil;
      added := False;
      m := nil;
      FIdxUniq.TryGetValue(IdxKeyPos(T, j), m);
      for i := 0 to High(Pks) do
      begin
        key := IdxKeys[j][i];
        pk := Pks[i];
        if l = nil then
        begin
          if not FIdxOps.TryGetValue(IdxKeyPos(T, j), l) then
          begin
            l := TList<TIdxOp>.Create;
            FIdxOps.AddOrSetValue(IdxKeyPos(T, j), l);
          end;
          FIdxCtype.AddOrSetValue(IdxKeyPos(T, j),
            T.Cols[T.Idx[j].Col].Ctype);
        end;
        op.Key := key;
        op.Pk := pk;
        op.Cov := '';
        op.IsDel := True;
        l.Add(op);
        if (m <> nil) and m.TryGetValue(key, s) and (s = pk) then
        begin
          IdxUndoAdd(2, IdxKeyPos(T, j), key, '', '', s, True);
          m.Remove(key);
        end;
        added := True;
      end;
      if added then
        AddDirty(IdxKeyPos(T, j));
    end;
  finally
    FIdxCs.Leave;
  end;
end;

procedure TVTableDb.RetireIdxSkipLocked(const k: Int64);
const
  SKIP_RETIRE_MAX = 4;
var
  sk, oldSkip: TIdxSkip;
begin
  if FSkipIdx.TryGetValue(k, sk) then
  begin
    FSkipIdx.Remove(k);
    if FRetiredSkips.Count >= SKIP_RETIRE_MAX then
    begin
      oldSkip := FRetiredSkips[0];
      FRetiredSkips.Delete(0);
      oldSkip._Release;
    end;
    FRetiredSkips.Add(sk);
    sk := nil;
    if (FKvB <> nil) and FKvB.InBatch then
      IdxUndoInvalidate;
  end;
end;

function TVTableDb.CanDirectIdxRangeDelete(const T: TTableDef;
  ACount: Integer): Boolean;
var
  j: Integer;
  k, pkK: Int64;
  dh: TDixHolder;
begin
  Result := False;
  if ACount < 256 then Exit;
  FIdxCs.Enter;
  try
    if Length(FIdxPersistPending) > 0 then Exit;
    for j := 0 to High(T.Idx) do
    begin
      if T.Idx[j].Invalid then Exit;
      k := IdxKeyPos(T, j);
      if FIdxUniq.ContainsKey(k) then Exit;
      if FIdxOps.ContainsKey(k) then Exit;
      if FIdxDirty.IndexOf(k) >= 0 then Exit;
      if FDiskIdx.TryGetValue(k, dh) then
        if (dh.BulkOps <> nil) or (dh.BulkList <> nil) then Exit;
    end;
    if FPkIdx.ContainsKey(T.TableId) and (T.PkIndex >= 0) and
       (T.PkIndex <= High(T.Cols)) then
    begin
      pkK := IdxKey(T.TableId, T.PkIndex);
      if FIdxOps.ContainsKey(pkK) then Exit;
      if FIdxDirty.IndexOf(pkK) >= 0 then Exit;
      if FDiskIdx.TryGetValue(pkK, dh) then
        if (dh.BulkOps <> nil) or (dh.BulkList <> nil) then Exit;
    end;
    Result := True;
  finally
    FIdxCs.Leave;
  end;
end;

procedure TVTableDb.ApplyDirectIdxRangeDelete(const T: TTableDef;
  ALoP, AHiP: Int64);
var
  j: Integer;
  k, pkK: Int64;
  dh: TDixHolder;
  hadPk, hasPkKey, keyIsPk: Boolean;
{$IFDEF APPLPROF}
  q0, q1, qf: Int64;
{$ENDIF}
begin
{$IFDEF APPLPROF}
  qf := 0;
  QpcFrequency(qf);
  QpcCounter(q0);
{$ENDIF}
  hasPkKey := False;
  pkK := 0;
  FIdxCs.Enter;
  try
    hadPk := FPkIdx.ContainsKey(T.TableId);
    for j := 0 to High(T.Idx) do
    begin
      k := IdxKeyPos(T, j);
      RetireIdxSkipLocked(k);
      FMemIdx.Remove(k);
      if (FKvB <> nil) and FKvB.InBatch then IdxUndoInvalidate;
      if FDiskIdx.TryGetValue(k, dh) then
      begin
        keyIsPk := (T.Idx[j].ExprText = '') and
          (T.Idx[j].Predicate = '') and (Length(T.Idx[j].Incl) = 0) and
          (T.PkIndex >= 0) and (T.PkIndex <= High(T.Cols));
        if keyIsPk then
        begin
          if Length(T.Idx[j].Cols) = 0 then
            keyIsPk := T.Idx[j].Col = T.PkIndex
          else if Length(T.Idx[j].Cols) = 1 then
            keyIsPk := T.Idx[j].Cols[0] = T.PkIndex
          else
            keyIsPk := False;
        end;
        dh.Lock.Enter;
        try
          if keyIsPk then
            dh.Tree.DeleteByPkRangeKeyed(ALoP, AHiP)
          else
            dh.Tree.DeleteByPkRange(ALoP, AHiP);
          dh.Mutated := True;
        finally
          dh.Lock.Leave;
        end;
      end;
    end;
    if hadPk and (T.PkIndex >= 0) and (T.PkIndex <= High(T.Cols)) then
    begin
      pkK := IdxKey(T.TableId, T.PkIndex);
      hasPkKey := True;
      RetireIdxSkipLocked(pkK);
      FMemIdx.Remove(pkK);
      if (FKvB <> nil) and FKvB.InBatch then IdxUndoInvalidate;
    end;
  finally
    FIdxCs.Leave;
  end;
  for j := 0 to High(T.Idx) do
    NoteMemIdxStamp(IdxKeyPos(T, j));
  if hasPkKey then
    NoteMemIdxStamp(pkK);
{$IFDEF APPLPROF}
  QpcCounter(q1);
  if qf > 0 then
    WriteLn(Format('IDXDEL_US=%.1f', [((q1 - q0) * 1000000.0) / qf]));
{$ENDIF}
end;

procedure TVTableDb.IdxDelRowsBatch(const T: TTableDef; const Pks: TStrArray;
  const Rows: TStrMatrix);
// SKILL28 P1: toplu silmede indeks basina dongu disina cikarilir; sozluk
// arama, ctype/uniq haritasi ve AddDirty her satir icin tekrarlanmaz.
var
  i, j: Integer;
  k: Int64;
  l: TList<TIdxOp>;
  op: TIdxOp;
  m: TDictionary<string, string>;
  key, s: string;
  pkK: Int64;
  added: Boolean;
  pred: string;
begin
  if Length(Pks) = 0 then Exit;
  FIdxCs.Enter;
  try
    // PK lazy index kirli isaretle (eski IdxDelRowLocked davranisiyla ayni)
    if FPkIdx.ContainsKey(T.TableId) then
    begin
      FPkIdxDirty.AddOrSetValue(T.TableId, True);
      if (T.PkIndex >= 0) and (T.PkIndex <= High(T.Cols)) then
      begin
        pkK := IdxKey(T.TableId, T.PkIndex);
        if FSkipIdx.ContainsKey(pkK) then
        begin
          if not FIdxOps.TryGetValue(pkK, l) then
          begin
            l := TList<TIdxOp>.Create;
            FIdxOps.AddOrSetValue(pkK, l);
          end;
          for i := 0 to High(Pks) do
          begin
            op.Key := Pks[i];
            op.Pk := Pks[i];
            op.Cov := '';
            op.IsDel := True;
            l.Add(op);
          end;
          FIdxCtype.AddOrSetValue(pkK, T.Cols[T.PkIndex].Ctype);
          AddDirty(pkK);
        end;
      end;
    end;

    for j := 0 to High(T.Idx) do
    begin
      pred := T.Idx[j].Predicate;
      k := IdxKeyPos(T, j);
      l := nil;
      added := False;
      m := nil;
      FIdxUniq.TryGetValue(k, m);
      for i := 0 to High(Pks) do
      begin
        if (pred <> '') and (not VDbPredOK(pred, Rows[i], T.Cols)) then Continue;
        key := IdxKeyOfRow(T, j, Rows[i]);
        if (T.Idx[j].ExprText <> '') and (key = '') then Continue;
        if l = nil then
        begin
          if not FIdxOps.TryGetValue(k, l) then
          begin
            l := TList<TIdxOp>.Create;
            FIdxOps.AddOrSetValue(k, l);
          end;
          if T.Idx[j].ExprText <> '' then
            FIdxCtype.AddOrSetValue(k, IdxCtypeOfPos(T, j))
          else
            FIdxCtype.AddOrSetValue(k, T.Cols[T.Idx[j].Col].Ctype);
        end;
        op.Key := key;
        op.Pk := Pks[i];
        op.Cov := '';
        op.IsDel := True;
        l.Add(op);
        if (m <> nil) and m.TryGetValue(key, s) and (s = Pks[i]) then
        begin
          IdxUndoAdd(2, k, key, '', '', s, True);
          m.Remove(key);
        end;
        added := True;
      end;
      if added then
        AddDirty(k);
    end;
  finally
    FIdxCs.Leave;
  end;
end;

procedure TVTableDb.IdxAdd(TableId: Word; ColIdx: Integer; const Key, Pk: string; Ctype: Byte);
// TEK kolonlu indeks icin kisa yol (cok kolonlu indekslerde kullanilmaz)
var
  k: Int64;
  l: TList<TIdxOp>;
  op: TIdxOp;
  m: TDictionary<string, string>;
  s: string;
begin
  FIdxCs.Enter;   // B-02
  try
  k := IdxKey(TableId, ColIdx);
  if not FIdxOps.TryGetValue(k, l) then
  begin
    l := TList<TIdxOp>.Create;
    FIdxOps.AddOrSetValue(k, l);
  end;
  op.Key := Key;
  op.Pk := Pk;
  op.Cov := '';   { SKILL22 §2: record yeniden kullanimi -> eski Cov sizmasin }
  op.IsDel := False;
  l.Add(op);
  FIdxCtype.AddOrSetValue(k, Ctype);
  // F3-5: bos anahtar haritaya yazilmaz (IdxAddRow ile ayni gerekce)
  if (Key <> '') and FIdxUniq.TryGetValue(k, m) then
  begin
    if m.TryGetValue(Key, s) then
    begin
      if s <> Pk then
        IdxUndoAdd(2, k, Key, '', '', s, True);
    end
    else
      IdxUndoAdd(2, k, Key, '', '', '', False);
    m.AddOrSetValue(Key, Pk);
  end;
  AddDirty(k);
  finally
    FIdxCs.Leave;
  end;
end;

procedure TVTableDb.IdxDel(TableId: Word; ColIdx: Integer; const Key, Pk: string; Ctype: Byte);
// TEK kolonlu indeks icin kisa yol
var
  k: Int64;
  l: TList<TIdxOp>;
  op: TIdxOp;
  m: TDictionary<string, string>;
  s: string;
begin
  FIdxCs.Enter;   // B-02
  try
  k := IdxKey(TableId, ColIdx);
  if not FIdxOps.TryGetValue(k, l) then
  begin
    l := TList<TIdxOp>.Create;
    FIdxOps.AddOrSetValue(k, l);
  end;
  op.Key := Key;
  op.Pk := Pk;
  op.IsDel := True;
  l.Add(op);
  FIdxCtype.AddOrSetValue(k, Ctype);
  if FIdxUniq.TryGetValue(k, m) then
    if m.TryGetValue(Key, s) and (s = Pk) then
    begin
      IdxUndoAdd(2, k, Key, '', '', s, True);
      m.Remove(Key);
    end;
  AddDirty(k);
  finally
    FIdxCs.Leave;
  end;
end;

procedure TVTableDb.FreeIdxUniqMaps;
// UNIQUE "deger -> pk" haritalarini serbest birakir.
var
  kv: TPair<Int64, TDictionary<string, string>>;
begin
  FIdxCs.Enter;   // B-02
  try
    if FIdxUniq = nil then Exit;
    for kv in FIdxUniq do kv.Value.Free;
    FIdxUniq.Clear;
  finally
    FIdxCs.Leave;
  end;
end;

procedure TVTableDb.DropIdxPend(const k: Int64);
// Bir indeks anahtarinin bekleyen islemlerini TAMAMEN at.
//
// ONEMLI: indeks yeniden kuruldugunda (BuildOneIndex / DropIndex) bekleyen
// islemler ONA EKLENMEZ. Once ekleniyordu; boylece "DROP INDEX; CREATE
// INDEX" sonrasi turetilmis (dogru) indeksin UZERINE bayat islemler tekrar
// oynaniyor ve indekste olmayan degerler ortaya cikiyordu (indeksli
// ORDER BY tam taramadan fazla satir donuyordu).
var
  l: TList<TIdxOp>;
  um: TDictionary<string, string>;
  sk: TIdxSkip;
begin
  FIdxCs.Enter;   // B-02
  try
  if FIdxOps.TryGetValue(k, l) then
  begin
    l.Free;
    FIdxOps.Remove(k);
  end;
  if FSkipIdx.TryGetValue(k, sk) then
  begin
    sk._Release;   // R1: taban referansi birak
    FSkipIdx.Remove(k);
  end;
  FIdxCtype.Remove(k);
  if FIdxUniq.TryGetValue(k, um) then
  begin
    um.Free;
    FIdxUniq.Remove(k);
  end;
  RemoveDirty(k);        // R2-B-4: tek silme noktasi
  finally
    FIdxCs.Leave;
  end;
end;

procedure TVTableDb.BuildIdxEntries(const T: TTableDef; IdxPos: Integer;
  out E: TIdxEntries; out Ctypes: TByteArray; out KeyCt: Byte);
// R-22 Full: tabloyu tarayip SIRALANMAMIS indeks girdilerini uretir.
// BuildOneIndex'in tarama yarisi buraya cikarildi: ayni kod hem eszamanli
// (senkron) kurulumda hem CONCURRENTLY anlik goruntusunda kullanilir.
// ANA THREAD'de cagrilmalidir (ScanRows motora erisir).
var
  pks: TStrArray;
  rows: TStrMatrix;
  i, ci, n: Integer;
  cols: TIntArray;
  pred, expr, key: string;
begin
  ci := T.Idx[IdxPos].Col;
  pred := T.Idx[IdxPos].Predicate;    // F-17 ('' = normal indeks)
  expr := T.Idx[IdxPos].ExprText;     // F-18 ('' = kolon indeksi)
  // indeks kolonlari (cok kolonlu ise Cols, degilse tek Col)
  // F-18: ifade indeksinde Col = -1'dir; anahtar ifadeden gelir.
  if expr <> '' then
    SetLength(cols, 0)
  else if Length(T.Idx[IdxPos].Cols) > 0 then
    cols := Copy(T.Idx[IdxPos].Cols, 0, Length(T.Idx[IdxPos].Cols))
  else
  begin
    SetLength(cols, 1);
    cols[0] := ci;
  end;
  SetLength(Ctypes, Length(cols));
  for i := 0 to High(cols) do Ctypes[i] := T.Cols[cols[i]].Ctype;
  KeyCt := 0;
  if expr <> '' then KeyCt := IdxCtypeOfPos(T, IdxPos);   // F-18
  ScanRows(T.Name, pks, rows);
  // F-17: PARTIAL indeks — yalniz kosulu saglayan satirlar alinir
  // F-18: ifade indeksi — anahtar ifadeden hesaplanir
  if (pred = '') and (expr = '') then
  begin
    SetLength(E, Length(pks));
    for i := 0 to High(pks) do
    begin
      E[i].Key := VDbIdxJoin(rows[i], cols);
      E[i].Pk := pks[i];
      E[i].Cov := VDbIdxJoin(rows[i], T.Idx[IdxPos].Incl);   // F-19
    end;
  end
  else
  begin
    n := 0;
    SetLength(E, Length(pks));
    for i := 0 to High(pks) do
      if VDbPredOK(pred, rows[i], T.Cols) then
      begin
        key := IdxKeyOfRow(T, IdxPos, rows[i]);
        // F-18: ifade hesaplanamadiysa satir indekslenmez
        if (expr <> '') and (key = '') then Continue;
        Inc(n);
        E[n - 1].Key := key;
        E[n - 1].Pk := pks[i];
        E[n - 1].Cov := VDbIdxJoin(rows[i], T.Idx[IdxPos].Incl);   // F-19
      end;
    if n < Length(E) then SetLength(E, n);
  end;
end;

type
  { P-15b (2026-10-16): BuildPkIdx sifir-kopya kurucu baglami. }
  TPkBuildCtx = record
    TableName: string;
    TableId: Word;
    HashPrefix: QWord;
    ColCnt: Integer;
    FType: TByteArray;      // peek yazi tamponlari — BIR KEZ ayrilir
    FOff, FLen: TIntArray;  // (TryStreamAgg deseniyle ayni)
    Pks: TStrArray;         // toplanan PK metinleri (buyuyen)
    Cap, N: Integer;
    Bail: Boolean;          // True => hizli kurucu birakir, eski yol aynen
  end;

function PkBuildPeekCb(Key: QWord; Buf: PByte; Len: Integer;
  User: Pointer): Boolean;
// ScanRawIter geri cagrisi: kaydi KOPYALAMADAN onizler, PK metnini toplar.
// ESKI SEMA/KESIK (peek False) ve HASH CARPISMASI burada HATA uretmez:
// Bail kurulur, tarama durur ve BuildPkIdx eski yolu (ScanRows) AYNEN
// yeniden calistirir — F2-16 'kayit cozulemedi' / ecHashCollision
// mesajlari ve sema-evrimli tablolarin davranisi BIREBIR korunur.
var
  ctx: ^TPkBuildCtx;
  tid: Word;
  pk: string;
begin
  if Key = VDB_SCHEMA_KEY then Exit(True);   // sema kaydi satir degildir
  ctx := User;
  Result := True;
  if not VDbPeekRawRowP(Buf, Len, ctx.ColCnt, tid, pk,
                        ctx.FType, ctx.FOff, ctx.FLen) then
  begin
    ctx.Bail := True;
    Exit(False);
  end;
  if tid <> ctx.TableId then Exit;           // diger tablo / etiketsiz
  if (Length(pk) > 0) and VDbIsPureAscii(pk) then
  begin
    if VDbHashKeyBytes(ctx.HashPrefix, PByte(@pk[1]), Length(pk)) <> Key then
    begin
      ctx.Bail := True;                      // carpisma: eski yol raise eder
      Exit(False);
    end;
  end
  else if (Length(pk) = 0) and
    (VDbHashKeyBytes(ctx.HashPrefix, nil, 0) = Key) then
  begin
    { bos pk: hash esit }
  end
  else if VDbHashKey(ctx.TableName, pk) <> Key then
  begin
    ctx.Bail := True;
    Exit(False);
  end;
  if ctx.N >= ctx.Cap then
  begin
    if ctx.Cap = 0 then ctx.Cap := 64 else ctx.Cap := ctx.Cap * 2;
    SetLength(ctx.Pks, ctx.Cap);
  end;
  ctx.Pks[ctx.N] := pk;
  Inc(ctx.N);
end;

procedure TVTableDb.PkOrdAdd(TableId: Word; V: Int64; KeyHash: QWord);
var
  c: TPkOrdCache;
  n, oldCount: Integer;
begin
  if not FPkOrd.TryGetValue(TableId, c) then
  begin
    { SKILL27 P2: onbellek yoksa tablo bos oldugu varsayilamaz (yeniden
      acilis, rollback/rebuild sonrasi). Gecersiz birakilir; gecerli bos
      onbellek yalniz DDL CreateTable'da kurulur. }
    c := TPkOrdCache.Create;
    c.Valid := False;
    c.Count := 0;
    c.AliveCount := 0;
    c.NeedHints := False;
    c.HintFrom := 0;
    FPkOrd.AddOrSetValue(TableId, c);
  end;
  if not c.Valid then Exit;
  if (c.Count > 0) and (V <= c.Keys[c.Count - 1]) then
  begin
    c.Valid := False;
    SetLength(c.Keys, 0);
    SetLength(c.Hashes, 0);
    SetLength(c.Alive, 0);
    SetLength(c.HintPage, 0);
    SetLength(c.HintSlot, 0);
    SetLength(c.HintDir, 0);
    c.Count := 0;
    c.AliveCount := 0;
    c.NeedHints := False;
    c.HintFrom := 0;
    Exit;
  end;
  oldCount := c.Count;
  if c.Count >= Length(c.Keys) then
  begin
    if Length(c.Keys) = 0 then n := 64 else n := Length(c.Keys) * 2;
    SetLength(c.Keys, n);
    SetLength(c.Hashes, n);
    SetLength(c.Alive, n);
    SetLength(c.HintPage, n);
    SetLength(c.HintSlot, n);
    SetLength(c.HintDir, n);
  end;
  c.Keys[c.Count] := V;
  c.Hashes[c.Count] := KeyHash;
  c.Alive[c.Count] := True;
  c.HintPage[c.Count] := 0;
  c.HintSlot[c.Count] := -1;
  c.HintDir[c.Count] := 0;
  Inc(c.Count);
  Inc(c.AliveCount);
  if (not c.NeedHints) or (c.HintFrom > oldCount) then
    c.HintFrom := oldCount;
  c.NeedHints := True;
end;

procedure TVTableDb.PkOrdInvalidate(TableId: Word);
var
  c: TPkOrdCache;
begin
  if FPkOrd.TryGetValue(TableId, c) then
  begin
    if not c.Valid then Exit;   // SKILL30: zaten gecersiz/ bos; diziler zaten bos
    c.Valid := False;
    SetLength(c.Keys, 0);
    SetLength(c.Hashes, 0);
    SetLength(c.Alive, 0);
    SetLength(c.HintPage, 0);
    SetLength(c.HintSlot, 0);
    SetLength(c.HintDir, 0);
    c.Count := 0;
    c.AliveCount := 0;
    c.NeedHints := False;
    c.HintFrom := 0;
  end;
end;

procedure TVTableDb.PkOrdInvalidateAll;
var
  c: TPkOrdCache;
begin
  if FPkOrd = nil then Exit;
  for c in FPkOrd.Values do
    c.Free;
  FPkOrd.Clear;
end;

procedure TVTableDb.PkOrdFillHints;
var
  loc: IVdbBatchLoc;
  locD: IVdbBatchLocDir;
  locH: IVdbBatchInsertHints;
  hasDir, hintOk: Boolean;
  c: TPkOrdCache;
  fg: IVdbBatchFlatNew;
  storeG: QWord;
  haveStoreG: Boolean;
  i, j, n, k, hn, base, start, newFrom: Integer;
  keys: array of QWord;
  pages: TLongWordArray;
  slots: TInt32Array;
  dirs: TLongWordArray;
  hKeys: TQWordArray;
  hPages: TLongWordArray;
  hSlots: TInt32Array;
  hDirs: TLongWordArray;
  need: Boolean;
begin
  if (FPkOrd = nil) or (FPkOrd.Count = 0) then Exit;
  hintOk := False;
  if Supports(FKvB, IVdbBatchInsertHints, locH) then
    hintOk := locH.TakeInsertHints(hKeys, hPages, hSlots, hDirs);
  { SKILL31 §3: commit sonrasi guncel depo nesli PkOrd onbellegine yazilir;
    yabanci commit nesli ilerletirse hizli yeni-PK atlamasi kapanir. }
  haveStoreG := False;
  if Supports(FKvB, IVdbBatchFlatNew, fg) then
    haveStoreG := fg.GetStoreGen(storeG);
  hasDir := Supports(FKvB, IVdbBatchLocDir, locD);
  if not hasDir then
  begin
    if not Supports(FKvB, IVdbBatchLoc, loc) then Exit;
  end;
  for c in FPkOrd.Values do
  begin
    if haveStoreG and c.Valid then
    begin
      c.StoreGen := storeG;
      c.StoreGenValid := True;
    end;
    if (not c.Valid) or (c.Count = 0) or (not c.NeedHints) then Continue;
    if Length(c.HintPage) < c.Count then
    begin
      SetLength(c.HintPage, c.Count);
      SetLength(c.HintSlot, c.Count);
    end;
    if Length(c.HintDir) < c.Count then
      SetLength(c.HintDir, c.Count);
    { SKILL29: bu commit'te heap'e eklenen son satirlarin konum ipuclari
      motordan geldiyse GetLocationsDir ikinci aramasini atla. Anahtarlar
      PkOrd kuyrugunun sonuyla birebir ayniysa dogrudan yazilir; tutmazsa
      asagidaki toplu sorgu yedegi kullanilir. }
    if hintOk then
    begin
      hn := Length(hKeys);
      if (hn > 0) and (c.Count >= hn) then
      begin
        base := c.Count - hn;
        for k := 0 to hn - 1 do
          if c.Hashes[base + k] <> hKeys[k] then
          begin
            base := -1;
            Break;
          end;
        if (base >= 0) and (hPages <> nil) and (hSlots <> nil) and (hDirs <> nil) then
        begin
          for k := 0 to hn - 1 do
          begin
            i := base + k;
            if c.Alive[i] then
            begin
              c.HintPage[i] := hPages[k];
              c.HintSlot[i] := hSlots[k];
              c.HintDir[i] := hDirs[k];
            end;
          end;
          hintOk := False;
        end;
      end;
    end;
    start := c.HintFrom;
    if start < 0 then start := 0;
    if start > c.Count then start := c.Count;
    n := 0;
    for i := start to c.Count - 1 do
    begin
      if hasDir then
        need := c.Alive[i] and ((c.HintPage[i] = 0) or (c.HintDir[i] = 0))
      else
        need := c.Alive[i] and (c.HintPage[i] = 0);
      if need then Inc(n);
    end;
    if n = 0 then
    begin
      c.NeedHints := False;
      c.HintFrom := c.Count;
      Continue;
    end;
    SetLength(keys, n);
    j := 0;
    for i := start to c.Count - 1 do
    begin
      if hasDir then
        need := c.Alive[i] and ((c.HintPage[i] = 0) or (c.HintDir[i] = 0))
      else
        need := c.Alive[i] and (c.HintPage[i] = 0);
      if need then
      begin
        keys[j] := c.Hashes[i];
        Inc(j);
      end;
    end;
    newFrom := c.Count;
    if hasDir then
    begin
      locD.GetLocationsDir(keys, pages, slots, dirs);
      j := 0;
      for i := start to c.Count - 1 do
        if c.Alive[i] and ((c.HintPage[i] = 0) or (c.HintDir[i] = 0)) then
        begin
          c.HintPage[i] := pages[j];
          c.HintSlot[i] := slots[j];
          c.HintDir[i] := dirs[j];
          if ((pages[j] = 0) or (dirs[j] = 0)) and (newFrom > i) then
            newFrom := i;
          Inc(j);
        end;
    end
    else
    begin
      loc.GetLocations(keys, pages, slots);
      j := 0;
      for i := start to c.Count - 1 do
        if c.Alive[i] and (c.HintPage[i] = 0) then
        begin
          c.HintPage[i] := pages[j];
          c.HintSlot[i] := slots[j];
          if (pages[j] = 0) and (newFrom > i) then newFrom := i;
          Inc(j);
        end;
    end;
    c.HintFrom := newFrom;
    c.NeedHints := newFrom < c.Count;
  end;
end;


function TVTableDb.FastDeletePkRange(const Table: string; ALo, AHi: Int64;
  out ADeleted: Integer): Boolean;
var
  t: TTableDef;
  c: TPkOrdCache;
  lo, hi, mid, i, n, delCnt, j, m, alive, keepHi, dirOld, dirLen: Integer;
  oldHintFrom, newFrom: Integer;
  pk: string;
  keys: array of QWord;
  vals: array of Int64;
  hintPages: array of LongWord;
  hintSlots: array of Integer;
  hintDirs: array of LongWord;
  hadPkIdx, hinted, hasIdx: Boolean;
  bd: IVdbBatchDml;
  bdh: IVdbBatchDeleteHinted;
  rawBuf, raw: TBytes;
  roffs, rlens, gsHint: array of Integer;
  gpHint: array of LongWord;
  rows: TStrMatrix;
  pks: TStrArray;
  pkStr: string;
  tid: Word;
  selOk, simpleIdx, directIdx: Boolean;
  need: array of Boolean;
  ii, jj, kk, cidx: Integer;
  idxCols: array of Integer;
  colVals: array of Int64;
  idxKeys: array of TStrArray;
  intCache: array[0..1023] of string;
  ivKey: Int64;
  cached: Boolean;
  qf, q0, q1, q2, q3: Int64;
begin
  Result := False;
  ADeleted := 0;
  selOk := False;
  simpleIdx := False;
  directIdx := False;
{$IFDEF APPLPROF}
  QpcCounter(q0);
{$ENDIF}
  if ALo > AHi then Exit(True);
  t := GetTable(Table);
  if (t.PkIndex < 0) or (t.PkIndex > High(t.Cols)) or
     (t.Cols[t.PkIndex].Ctype <> VCT_INT) then Exit;
  if not FPkOrd.TryGetValue(t.TableId, c) then Exit;
  if not c.Valid then Exit;
  hinted := Supports(FKvB, IVdbBatchDeleteHinted, bdh) and
    Supports(FKvB, IVdbBatchDml, bd);
{$IFDEF APPLPROF}
  WriteLn(Format('FD_HINT hinted=%d keys=%d rows=%d', [Ord(hinted), Length(keys), alive]));
{$ENDIF}
  // lower_bound(ALo)
  lo := 0; hi := c.Count;
  while lo < hi do
  begin
    mid := (lo + hi) shr 1;
    if c.Keys[mid] < ALo then lo := mid + 1 else hi := mid;
  end;
  n := lo;
  // upper_bound(AHi)
  hi := c.Count;
  while lo < hi do
  begin
    mid := (lo + hi) shr 1;
    if c.Keys[mid] <= AHi then lo := mid + 1 else hi := mid;
  end;
  if n >= lo then Exit(True);
  // Mezar taslarini atla; yalniz yasayan girdiler silinir.
  alive := 0;
  for j := n to lo - 1 do
    if c.Alive[j] then Inc(alive);
  if alive = 0 then Exit(True);
  SetLength(keys, alive);
  SetLength(vals, alive);
  if hinted then
  begin
    SetLength(hintPages, alive);
    SetLength(hintSlots, alive);
    SetLength(hintDirs, alive);
  end;
  if alive = lo - n then
  begin
    { SKILL27 P3: aralikta mezar tasi yoksa dizileri Move ile kopyala. }
    Move(c.Keys[n], vals[0], alive * SizeOf(Int64));
    Move(c.Hashes[n], keys[0], alive * SizeOf(QWord));
    if hinted then
    begin
      Move(c.HintPage[n], hintPages[0], alive * SizeOf(LongWord));
      Move(c.HintSlot[n], hintSlots[0], alive * SizeOf(Integer));
      if Length(c.HintDir) >= lo then
        Move(c.HintDir[n], hintDirs[0], alive * SizeOf(LongWord))
      else
      begin
        FillChar(hintDirs[0], alive * SizeOf(LongWord), 0);
        if Length(c.HintDir) > n then
          Move(c.HintDir[n], hintDirs[0],
            (Length(c.HintDir) - n) * SizeOf(LongWord));
      end;
    end;
    m := alive;
  end
  else
  begin
    m := 0;
    for j := n to lo - 1 do
      if c.Alive[j] then
      begin
        vals[m] := c.Keys[j];
        keys[m] := c.Hashes[j];
        if hinted then
        begin
          hintPages[m] := c.HintPage[j];
          hintSlots[m] := c.HintSlot[j];
          if Length(c.HintDir) > j then hintDirs[m] := c.HintDir[j]
          else hintDirs[m] := 0;
        end;
        Inc(m);
      end;
  end;
  hasIdx := Length(t.Idx) > 0;
  directIdx := False;
  if hasIdx then
  begin
    { SKILL27 P3: ikincil indeks anahtarlarini hesaplamak icin eski satir
      yukleri silmeden ONCE okunur; basarisizlik hizli yoldan cikar. }
    selOk := True;
    SetLength(need, Length(t.Cols));
    simpleIdx := hinted and Supports(FKvB, IVdbBatchDml, bd);
    SetLength(idxCols, Length(t.Idx));
    for jj := 0 to High(t.Idx) do
    begin
      idxCols[jj] := -1;
      if (t.Idx[jj].ExprText <> '') or (t.Idx[jj].Predicate <> '') or
         (Length(t.Idx[jj].Incl) > 0) then
      begin
        selOk := False;
        simpleIdx := False;
        Break;
      end;
      if Length(t.Idx[jj].Cols) = 0 then
      begin
        ii := t.Idx[jj].Col;
        if (ii >= 0) and (ii < Length(need)) then need[ii] := True
        else selOk := False;
      end
      else
      begin
        if Length(t.Idx[jj].Cols) <> 1 then simpleIdx := False;
        for ii in t.Idx[jj].Cols do
          if (ii >= 0) and (ii < Length(need)) then need[ii] := True
          else selOk := False;
      end;
      if selOk then
      begin
        if Length(t.Idx[jj].Cols) = 0 then idxCols[jj] := t.Idx[jj].Col
        else
        begin
          if Length(t.Idx[jj].Cols) = 1 then
            idxCols[jj] := t.Idx[jj].Cols[0];
        end;
        if (idxCols[jj] < 0) or (idxCols[jj] > High(t.Cols)) or
           (t.Cols[idxCols[jj]].Ctype <> VCT_INT) then simpleIdx := False;
      end;
      if not selOk then Break;
    end;
    { SKILL29: basit tek kolonlu INT indekslerde ve silinen PK kumesi tam
      bir araliksa satirlari cozup islem nesneleri uretmeden dogrudan disk
      agacina PK araligi silmesi uygulanir. Once tum indeksler icin guvenlik
      kosullari kontrol edilir; uymayan varsa eski yol kullanilir. }
    if simpleIdx and selOk and hinted and (m >= 256) and
       (vals[m - 1] >= vals[0]) and
       (QWord(vals[m - 1]) - QWord(vals[0]) + 1 = QWord(m)) then
      directIdx := CanDirectIdxRangeDelete(t, m);
    { SKILL30: ikincil indeks yokken hinted toplu silme yolu satir/anahtar
      cozumunu kullanmaz; BatchGetFlat + tum satirlari cozme bosuna maliyet. }
    if (not directIdx) and not ((not hasIdx) and hinted) then
    begin
      SetLength(rows, m);
      SetLength(pks, m);
      if Supports(FKvB, IVdbBatchDml, bd) then
      begin
        SetLength(roffs, m);
        SetLength(rlens, m);
        SetLength(gpHint, m);
        SetLength(gsHint, m);
        rawBuf := nil;
        bd.BatchGetFlat(keys, rawBuf, roffs, rlens, gpHint, gsHint);
        if simpleIdx and selOk then
        begin
          SetLength(colVals, Length(t.Cols));
          SetLength(idxKeys, Length(t.Idx));
          for kk := 0 to High(t.Idx) do
            SetLength(idxKeys[kk], m);
          for j := 0 to m - 1 do
          begin
            if (rlens[j] <= 0) or (roffs[j] < 0) or
               (roffs[j] + rlens[j] > Length(rawBuf)) then
            begin
{$IFDEF APPLPROF}
              WriteLn(Format('FD_FAIL_LEN j=%d m=%d len=%d off=%d buf=%d',
                [j, m, rlens[j], roffs[j], Length(rawBuf)]));
{$ENDIF}
              Exit(False);
            end;
            if not VDbDecodeRawIntColsP(@rawBuf[roffs[j]], rlens[j], need,
              tid, colVals) then
            begin
{$IFDEF APPLPROF}
              WriteLn(Format('FD_FAIL_DEC j=%d m=%d len=%d', [j, m, rlens[j]]));
{$ENDIF}
              Exit(False);
            end;
            if tid <> t.TableId then Exit(False);
            pks[j] := IntToStr(vals[j]);
            for kk := 0 to High(t.Idx) do
            begin
              ivKey := colVals[idxCols[kk]];
              if ivKey = vals[j] then
                idxKeys[kk][j] := pks[j]
              else
              begin
                cached := (ivKey >= 0) and (ivKey < 1024);
                if cached then
                begin
                  if intCache[Integer(ivKey)] = '' then
                    intCache[Integer(ivKey)] := IntToStr(ivKey);
                  idxKeys[kk][j] := intCache[Integer(ivKey)];
                end
                else
                  idxKeys[kk][j] := IntToStr(ivKey);
              end;
            end;
          end;
        end
        else
          for j := 0 to m - 1 do
          begin
            if (rlens[j] <= 0) or (roffs[j] < 0) or
               (roffs[j] + rlens[j] > Length(rawBuf)) then Exit(False);
            if selOk then
            begin
              if not VDbDecodeRawRowSelP(@rawBuf[roffs[j]], rlens[j], need,
                tid, pkStr, rows[j]) then Exit(False);
            end
            else
              if not VDbDecodeRawRowP(@rawBuf[roffs[j]], rlens[j], tid,
                pkStr, rows[j]) then Exit(False);
            if tid <> t.TableId then Exit(False);
            pks[j] := pkStr;
          end;
      end
      else
        for j := 0 to m - 1 do
        begin
          raw := nil;
          if not FKvB.Get(keys[j], raw) then Exit(False);
          if (Length(raw) > 0) and selOk then
          begin
            if not VDbDecodeRawRowSelP(@raw[0], Length(raw), need, tid,
              pkStr, rows[j]) then Exit(False);
          end
          else if (Length(raw) <= 0) or not VDbDecodeRawRowP(@raw[0],
            Length(raw), tid, pkStr, rows[j]) then Exit(False);
          if tid <> t.TableId then Exit(False);
          pks[j] := pkStr;
        end;
    end;
  end;
{$IFDEF APPLPROF}
  QpcCounter(q1);
{$ENDIF}
  FIdxCs.Enter;
  try
    hadPkIdx := FPkIdx.ContainsKey(t.TableId);
    if hadPkIdx then FPkIdxDirty.AddOrSetValue(t.TableId, True);
  finally
    FIdxCs.Leave;
  end;
  delCnt := 0;
  if hinted then
  begin
    CheckRangeWritableInt(t.Name, vals, 0, m);
    bdh.BatchDeleteExistingKeysHinted(keys, hintPages, hintSlots, hintDirs,
      delCnt);
{$IFDEF APPLPROF}
    QpcCounter(q2);
{$ENDIF}
    if hasIdx then
    begin
      if directIdx then
        ApplyDirectIdxRangeDelete(t, vals[0], vals[m - 1])
      else if simpleIdx and selOk and (Length(idxKeys) = Length(t.Idx)) then
        IdxDelRowsKeyedBatch(t, pks, idxKeys)
      else
        IdxDelRowsBatch(t, pks, rows);
    end
    else if hadPkIdx then
      for j := 0 to m - 1 do
        IdxDelRow(t, nil, IntToStr(vals[j]), -1);
{$IFDEF APPLPROF}
    QpcCounter(q3);
    qf := 0;
    QpcFrequency(qf);
    if qf > 0 then
      WriteLn(Format('FD_US m=%d prep=%.1f heap=%.1f idx=%.1f tail=%.1f', [
        m, ((q1 - q0) * 1000000.0) / qf,
        ((q2 - q1) * 1000000.0) / qf,
        ((q3 - q2) * 1000000.0) / qf,
        ((q3 - q0) * 1000000.0) / qf]));
{$ENDIF}
  end
  else if Supports(FKvB, IVdbBatchDml, bd) then
  begin
    CheckRangeWritableInt(t.Name, vals, 0, m);
    bd.BatchDeleteExistingKeys(keys, delCnt);
    if hasIdx then IdxDelRowsBatch(t, pks, rows)
    else if hadPkIdx then
      for j := 0 to m - 1 do
        IdxDelRow(t, nil, IntToStr(vals[j]), -1);
  end
  else
    for j := 0 to m - 1 do
    begin
      pk := IntToStr(vals[j]);
      CheckRowWritable(t.Name, pk);
      if FKvB.Delete(keys[j]) then Inc(delCnt);
      if hasIdx then IdxDelRow(t, rows[j], pks[j], -1)
      else if hadPkIdx then IdxDelRow(t, nil, pk, -1);
    end;
  // Silinen girdileri mezar tasiyla isaretle; diziyi kaydirmak yok.
    oldHintFrom := c.HintFrom;
    for j := n to lo - 1 do
    if c.Alive[j] then
    begin
      { SKILL27 P3: olu girdinin ipuclari temizlenmez; tum okuyucular
        Alive kontrol eder. }
      c.Alive[j] := False;
      Dec(c.AliveCount);
    end;
    if c.AliveCount = 0 then
  begin
    c.Count := 0;
    SetLength(c.Keys, 0);
    SetLength(c.Hashes, 0);
    SetLength(c.Alive, 0);
    SetLength(c.HintPage, 0);
    SetLength(c.HintSlot, 0);
    SetLength(c.HintDir, 0);
    c.NeedHints := False;
    c.HintFrom := 0;
  end
  else if (c.Count - c.AliveCount) > (c.Count div 2) then
  begin
    // Orani yaridan fazla olu girdi birikince tek seferde sikistir.
    // SKILL27 P3: olu aralik [n, lo) tek parca oldugundan kalan iki
    // dilimi Move ile birlestir (olu aralik disi girdiler korunur).
    keepHi := c.Count - lo;
    m := n + keepHi;
    if Length(c.HintDir) < m then
    begin
      dirOld := Length(c.HintDir);
      SetLength(c.HintDir, m);
      if m > dirOld then
        FillChar(c.HintDir[dirOld], (m - dirOld) * SizeOf(LongWord), 0);
    end;
    if keepHi > 0 then
    begin
      Move(c.Keys[lo], c.Keys[n], keepHi * SizeOf(Int64));
      Move(c.Hashes[lo], c.Hashes[n], keepHi * SizeOf(QWord));
      Move(c.Alive[lo], c.Alive[n], keepHi);
      Move(c.HintPage[lo], c.HintPage[n], keepHi * SizeOf(LongWord));
      Move(c.HintSlot[lo], c.HintSlot[n], keepHi * SizeOf(Integer));
      dirLen := Length(c.HintDir) - lo;
      if dirLen < 0 then dirLen := 0;
      if dirLen > keepHi then dirLen := keepHi;
      if dirLen > 0 then
        Move(c.HintDir[lo], c.HintDir[n], dirLen * SizeOf(LongWord));
      if dirLen < keepHi then
        FillChar(c.HintDir[n + dirLen], (keepHi - dirLen) * SizeOf(LongWord), 0);
    end;
    if (not c.NeedHints) or (oldHintFrom >= c.Count) then
      newFrom := m
    else if oldHintFrom <= n then
      newFrom := oldHintFrom
    else if oldHintFrom < lo then
      newFrom := n
    else
      newFrom := n + (oldHintFrom - lo);
    if newFrom > m then newFrom := m;
    c.HintFrom := newFrom;
    if newFrom >= m then c.NeedHints := False;
    c.Count := m;
    SetLength(c.Keys, m);
    SetLength(c.Hashes, m);
    SetLength(c.Alive, m);
    SetLength(c.HintPage, m);
    SetLength(c.HintSlot, m);
    SetLength(c.HintDir, m);
  end
  else if c.HintFrom >= c.Count then
  begin
    c.HintFrom := c.Count;
    c.NeedHints := False;
  end;
  ADeleted := delCnt;
  Result := True;
end;

function VdbPatchIntRow(OldData: PByte; OldLen: Integer; ColIdx: Integer;
  SetMode: Boolean; Op: Char; Operand: Int64; NewBuf: PByte; NewCap: Integer;
  out NewLen: Integer; out Unchanged: Boolean): Boolean; forward;

threadvar
  { SKILL28 P1: metin sabit SET hizli yolunda yeni deger (ayni is parcacigi,
    motor kilidi altinda; cagri boyunca yasar). }
  GPatchTextValue: string;

function VdbPatchTextConstRow(OldData: PByte; OldLen: Integer; ColIdx: Integer;
  SetMode: Boolean; Op: Char; Operand: Int64; NewBuf: PByte; NewCap: Integer;
  out NewLen: Integer; out Unchanged: Boolean): Boolean;
var
  hdr: TVdbRowHdr;
  p, codeStart, payStart, vl, j, rest, newL: Integer;
  ct: Byte;
  fastOk: Boolean;
begin
  Result := False;
  NewLen := 0;
  Unchanged := False;
  if (OldData = nil) or (OldLen <= 0) or (ColIdx < 0) then Exit;
  codeStart := -1;
  payStart := -1;
  vl := -1;
  ct := 0;
  fastOk := False;
  if (OldLen >= 7) and (OldData[0] = $FF) and (OldData[1] = $FF) and
     (OldData[4] = 0) and (OldData[5] < $80) and (OldData[6] < $80) and
     (Integer(OldData[6]) > ColIdx) then
  begin
    p := 7;
    fastOk := True;
    for j := 0 to ColIdx do
    begin
      if p + 1 >= OldLen then
      begin
        fastOk := False;
        Break;
      end;
      ct := OldData[p];
      codeStart := p;
      Inc(p);
      if (OldData[p] and $80) <> 0 then
      begin
        fastOk := False;
        Break;
      end;
      vl := Integer(OldData[p]) - 1;
      Inc(p);
      if j = ColIdx then
      begin
        payStart := p;
        Break;
      end;
      if vl >= 0 then
      begin
        if p + vl > OldLen then
        begin
          fastOk := False;
          Break;
        end;
        Inc(p, vl);
      end;
    end;
  end;
  if not fastOk then
  begin
    if not VdbRowHdrOf(OldData, OldLen, hdr) then Exit;
    if not hdr.Ext then Exit;
    if (ColIdx >= hdr.ColCount) or (hdr.ColOff < 0) then Exit;
    p := hdr.ColOff;
    for j := 0 to ColIdx do
    begin
      if p >= OldLen then Exit;
      ct := OldData[p];
      codeStart := p;
      Inc(p);
      if not VdbRowColLen(OldData, OldLen, p, hdr.Ext, vl) then Exit;
      if j = ColIdx then
      begin
        payStart := p;
        Break;
      end;
      if vl < 0 then Continue;
      if p + vl > OldLen then Exit;
      Inc(p, vl);
    end;
  end;
  if ct <> VCT_STR then Exit;
  { SKILL28 P0/Q7: hedef kolonun yuku satir sinirinda olmali; kesik/bozuk
    satirda tasan okuma veya negatif rest ile tasan yazma olmasin. }
  if (payStart < 0) or (payStart > OldLen) then Exit;
  if (vl > 0) and (payStart + vl > OldLen) then Exit;
  newL := Length(GPatchTextValue);
  { Tek bayt uzunluk kodu: yeni uzunluk <= 126. Daha uzunu genel yola duser.
    ASCII disi metin UTF-8'e cevrilerek farkli uzunlukta yazilabilir; guvenli
    tarafta genel yola birakilir. }
  if newL > 126 then Exit;
  for j := 1 to newL do
    if GPatchTextValue[j] >= #128 then Exit;
  if (vl = newL) and ((newL = 0) or
     ((payStart + newL <= OldLen) and
      (CompareByte(OldData[payStart], GPatchTextValue[1], newL) = 0))) then
  begin
    Unchanged := True;
    Result := True;
    Exit;
  end;
  if vl > 0 then rest := OldLen - (payStart + vl)
  else rest := OldLen - payStart;
  NewLen := codeStart + 1 + 1 + newL + rest;
  if NewLen > NewCap then Exit;
  if codeStart > 0 then Move(OldData^, NewBuf^, codeStart);
  NewBuf[codeStart] := ct;
  NewBuf[codeStart + 1] := Byte(newL + 1);
  if newL > 0 then Move(GPatchTextValue[1], NewBuf[codeStart + 2], newL);
  if rest > 0 then
  begin
    if vl > 0 then
      Move(PByte(OldData + payStart + vl)^, NewBuf[codeStart + 2 + newL], rest)
    else
      Move(PByte(OldData + payStart)^, NewBuf[codeStart + 2 + newL], rest);
  end;
  Result := True;
end;

{ SKILL28 P1: aralik taramasindan PK/hint dizilerini ara TIdxEntries
  kopyasi olmadan doldurur; Pk metni yalnizca parse edilir, kopyalanmaz. }
type
  TP1PkCollect = record
    Cache: TPkOrdCache;
    Dense: Boolean;
    PkBase: Int64;
    Keys: array of QWord;
    HintPages: array of LongWord;
    HintSlots: array of Integer;
    Count: Integer;
    Failed: Boolean;
  end;
  PP1PkCollect = ^TP1PkCollect;

procedure InitPkCollect(var st: TP1PkCollect; const c: TPkOrdCache; ACap: Integer);
begin
  st.Cache := c;
  st.Dense := (c.Count > 0) and
    (QWord(c.Keys[c.Count - 1] - c.Keys[0]) = QWord(c.Count - 1));
  st.PkBase := c.Keys[0];
  st.Count := 0;
  st.Failed := False;
  SetLength(st.Keys, ACap);
  SetLength(st.HintPages, ACap);
  SetLength(st.HintSlots, ACap);
end;

function P1PkValueVisit(Data: Pointer; const PkV: string): Boolean;
var
  st: PP1PkCollect;
  c: ^TPkOrdCache;
  iv: Int64;
  lo, hi, mid, pos, newCap: Integer;
  s: string;
  k, sl: Integer;
  uq: QWord;
begin
  Result := False;
  st := PP1PkCollect(Data);
  { Yerel kayit kopyasi (yol gostericileri) her ziyarette refcount
    islemi yapiyordu; dogrudan onbellek alanini oku. }
  c := @st^.Cache;
  { Hizli tam-sayi cozumu: indeks degerleri en cok 18 haneli pozitif
    ondalik PK metinleridir; genel cozucu yedek kalir. }
  s := PkV;
  sl := Length(s);
  if (sl > 0) and (sl <= 18) and (s[1] in ['0'..'9']) then
  begin
    uq := 0;
    k := 1;
    while (k <= sl) and (s[k] in ['0'..'9']) do
    begin
      uq := uq * 10 + QWord(Ord(s[k]) - 48);
      Inc(k);
    end;
    if k > sl then
      iv := Int64(uq)
    else if not VDbParseInt(s, iv) then
    begin
      st^.Failed := True;
      Exit;
    end;
  end
  else if not VDbParseInt(s, iv) then
  begin
    st^.Failed := True;
    Exit;
  end;
  if st^.Dense then
  begin
    if (iv < st^.PkBase) or (QWord(iv - st^.PkBase) >= QWord(c^.Count)) then
    begin
      st^.Failed := True;
      Exit;
    end;
    pos := Integer(iv - st^.PkBase);
    if (c^.Keys[pos] <> iv) or (not c^.Alive[pos]) then
    begin
      st^.Failed := True;
      Exit;
    end;
  end
  else
  begin
    lo := 0;
    hi := c^.Count;
    while lo < hi do
    begin
      mid := (lo + hi) shr 1;
      if c^.Keys[mid] < iv then lo := mid + 1 else hi := mid;
    end;
    pos := lo;
    if (pos >= c^.Count) or (c^.Keys[pos] <> iv) or (not c^.Alive[pos]) then
    begin
      st^.Failed := True;
      Exit;
    end;
  end;
  if st^.Count >= Length(st^.Keys) then
  begin
    { Disk kaynaginda aralik uzunlugu onceden bilinmez; dizi büyür. }
    newCap := Length(st^.Keys);
    if newCap < 64 then newCap := 64 else newCap := newCap * 2;
    SetLength(st^.Keys, newCap);
    SetLength(st^.HintPages, newCap);
    SetLength(st^.HintSlots, newCap);
  end;
  st^.Keys[st^.Count] := c^.Hashes[pos];
  if (Length(c^.HintPage) > pos) and (Length(c^.HintSlot) > pos) then
  begin
    st^.HintPages[st^.Count] := c^.HintPage[pos];
    st^.HintSlots[st^.Count] := c^.HintSlot[pos];
  end
  else
  begin
    st^.HintPages[st^.Count] := 0;
    st^.HintSlots[st^.Count] := -1;
  end;
  Inc(st^.Count);
  Result := True;
end;

function P1PkVisit(Data: Pointer; const E: TVDbSkipEntry): Boolean;
begin
  Result := P1PkValueVisit(Data, E.Value);
end;

function P1PkVisitDix(Data: Pointer; const E: TVDbDixEntry): Boolean;
begin
  Result := P1PkValueVisit(Data, E.Val);
end;

function TVTableDb.FastUpdateByIndexRange(const Table: string; PredCol: Integer;
  const PredOp: string; PredVal: Int64; ColIdx: Integer; IsText: Boolean;
  SetMode: Boolean; Op: Char; Operand: Int64; const TextVal: string;
  out AUpdated: Integer): Boolean;
var
  t: TTableDef;
  c: TPkOrdCache;
  src: TIdxSource;
  entries: TIdxEntries;
  keys: array of QWord;
  hintPages: array of LongWord;
  hintSlots: array of Integer;
  i, j, n, lo, hi, mid, pos, updCnt: Integer;
  iv: Int64;
  opS, pv, loVal, hiVal, lk, hk: string;
  hasLo, hasHi, loInc, hiInc: Boolean;
  st: TP1PkCollect;
  ok: Boolean;
  hasPredIdx: Boolean;
  ip: IVdbBatchIntPatch;
  lockBusy: Boolean;
begin
  Result := False;
  AUpdated := 0;
  t := GetTable(Table);
  if not CanFastPkRangeDelete(t.Name, True) then Exit;
  if (ColIdx < 0) or (ColIdx > High(t.Cols)) or (ColIdx = t.PkIndex) then Exit;
  if (PredCol < 0) or (PredCol > High(t.Cols)) then Exit;
  if Length(t.Checks) > 0 then Exit;
  if IsText then
  begin
    if t.Cols[ColIdx].Ctype <> VCT_STR then Exit;
  end
  else
  begin
    if t.Cols[ColIdx].Ctype <> VCT_INT then Exit;
  end;
  for j := 0 to High(t.Cols) do
    if t.Cols[j].Generated or (t.Cols[j].Identity <> 0) or t.Cols[j].Unique then Exit;
  { Ifade/kosul ve UNIQUE indeksleri guvenli tarafta birakilir (genel yol).
    Hedef kolonu iceren normal indeksler hizli yamadan sonra gecersiz
    kilinir; sonraki okuma heap'ten yeniden kurar. }
  if Length(FIdxPersistPending) > 0 then Exit;
  hasPredIdx := False;
  for j := 0 to High(t.Idx) do
  begin
    if (t.Idx[j].ExprText <> '') or (t.Idx[j].Predicate <> '') then Exit;
    if t.Idx[j].Uniq then Exit;
    if (not t.Idx[j].Invalid) and (t.Idx[j].Col = PredCol) and
       (Length(t.Idx[j].Cols) <= 1) then hasPredIdx := True;
  end;
  if not hasPredIdx then Exit;
  if not FPkOrd.TryGetValue(t.TableId, c) then Exit;
  if (not c.Valid) or (c.Count = 0) then Exit;
  if not TryGetIdxSource(t.TableId, PredCol, src) then Exit;
  if (PredOp <> '=') and (PredOp <> '>') and (PredOp <> '>=') and
     (PredOp <> '<') and (PredOp <> '<=') then Exit;
  opS := PredOp;
  pv := IntToStr(PredVal);
  if opS = '=' then
  begin
    loVal := pv; hiVal := pv;
    hasLo := True; hasHi := True; loInc := True; hiInc := True;
  end
  else if opS = '>' then
  begin
    loVal := pv; hiVal := '';
    hasLo := True; hasHi := False; loInc := False; hiInc := True;
  end
  else if opS = '>=' then
  begin
    loVal := pv; hiVal := '';
    hasLo := True; hasHi := False; loInc := True; hiInc := True;
  end
  else if opS = '<' then
  begin
    loVal := ''; hiVal := pv;
    hasLo := False; hasHi := True; loInc := True; hiInc := False;
  end
  else
  begin
    loVal := ''; hiVal := pv;
    hasLo := False; hasHi := True; loInc := True; hiInc := True;
  end;
  if src.Skip <> nil then
  begin
    { SKILL28 P1: skiplist araligini ara TIdxEntries kopyasi olmadan
      gez; yalniz PK'yi parse edip ordinal onbellekte konumu bul. }
    n := src.Skip.CountBounds(loVal, hiVal, hasLo, hasHi, loInc, hiInc);
    if n <= 0 then
    begin
      AUpdated := 0;
      Result := True;
      Exit;
    end;
    InitPkCollect(st, c, n);
    if src.Skip.CollectRangeVisit(loVal, hiVal, hasLo, hasHi, loInc, hiInc,
      @st, @P1PkVisit) <> n then Exit;
    if st.Failed or (st.Count <> n) then Exit;
    keys := st.Keys;
    hintPages := st.HintPages;
    hintSlots := st.HintSlots;
  end
  else if src.Disk <> nil then
  begin
    { SKILL29: disk agaci araligini TIdxEntries dizisine kopyalamadan
      dogrudan gez; her PK ordinal onbellekte O(1)/ikili aramayla cozulur. }
    InitPkCollect(st, c, 0);
    IdxDiskBounds(src, loVal, hiVal, hasLo, hasHi, loInc, hiInc, lk, hk);
    IdxDiskEnter(src);
    try
      n := src.Disk.CollectRangeVisit(lk, hk, hasLo, hasHi, loInc, hiInc,
        @st, @P1PkVisitDix);
    finally
      IdxDiskLeave(src);
    end;
    if n <= 0 then
    begin
      AUpdated := 0;
      Result := True;
      Exit;
    end;
    if st.Failed or (st.Count <> n) then Exit;
    SetLength(st.Keys, n);
    SetLength(st.HintPages, n);
    SetLength(st.HintSlots, n);
    keys := st.Keys;
    hintPages := st.HintPages;
    hintSlots := st.HintSlots;
  end
  else
  begin
    n := IdxSourceRange(src, opS, pv, entries);
    if n <= 0 then
    begin
      AUpdated := 0;
      Result := True;
      Exit;
    end;
    SetLength(keys, n);
    SetLength(hintPages, n);
    SetLength(hintSlots, n);
    for i := 0 to n - 1 do
    begin
      if not VDbParseInt(entries[i].Pk, iv) then Exit;
      lo := 0; hi := c.Count;
      while lo < hi do
      begin
        mid := (lo + hi) shr 1;
        if c.Keys[mid] < iv then lo := mid + 1 else hi := mid;
      end;
      pos := lo;
      if (pos >= c.Count) or (c.Keys[pos] <> iv) or (not c.Alive[pos]) then Exit;
      keys[i] := c.Hashes[pos];
      if (Length(c.HintPage) > pos) and (Length(c.HintSlot) > pos) then
      begin
        hintPages[i] := c.HintPage[pos];
        hintSlots[i] := c.HintSlot[pos];
      end
      else
      begin
        hintPages[i] := 0;
        hintSlots[i] := -1;
      end;
    end;
  end;
  { Satir kilitleri varsa genel yol (kilit kurallari) uygulanir. }
  if VdbGetWriteSession <> 0 then
  begin
    lockBusy := False;
    FRowLockCs.Enter;
    try
      lockBusy := FRowLocks.Count > 0;
    finally
      FRowLockCs.Leave;
    end;
    if lockBusy then Exit;
  end;
  if not Supports(FKvB, IVdbBatchIntPatch, ip) then Exit;
  if IsText then
  begin
    GPatchTextValue := TextVal;
    ok := ip.PatchIntRows(keys, hintPages, hintSlots, @VdbPatchTextConstRow,
      ColIdx, True, 'S', 0, updCnt);
  end
  else
    ok := ip.PatchIntRows(keys, hintPages, hintSlots, @VdbPatchIntRow,
      ColIdx, SetMode, Op, Operand, updCnt);
  if not ok then Exit;
  AUpdated := updCnt;
  if updCnt > 0 then
  begin
    { Hedef kolonu iceren indekslerin oturum ici kopyalari artik heap ile
      tutarsiz; gecersiz kil. Commit'te disk indeksi yeniden insa edilmez. }
    InvalidateColIdxCache(t.TableId, ColIdx);
    if FKvB.InBatch then
      IdxUndoInvalidate;
  end;
  Result := True;
end;

procedure TVTableDb.InvalidateColIdxCache(TableId: Word; ColIdx: Integer);
var
  t: TTableDef;
  nm: string;
  j, i: Integer;
  k: Int64;
  keys: array of Int64;
  hit: Boolean;
  l: TList<TIdxOp>;
  sk: TIdxSkip;
  um: TDictionary<string, string>;
begin
  if not FById.TryGetValue(TableId, nm) then Exit;
  t := GetTable(nm);
  SetLength(keys, 0);
  for j := 0 to High(t.Idx) do
  begin
    if t.Idx[j].Invalid then Continue;
    hit := (t.Idx[j].Col = ColIdx);
    if not hit then
      for i := 0 to High(t.Idx[j].Cols) do
        if t.Idx[j].Cols[i] = ColIdx then
        begin
          hit := True;
          Break;
        end;
    if not hit then
      for i := 0 to High(t.Idx[j].Incl) do
        if t.Idx[j].Incl[i] = ColIdx then
        begin
          hit := True;
          Break;
        end;
    if hit then
    begin
      SetLength(keys, Length(keys) + 1);
      keys[High(keys)] := IdxKeyPos(t, j);
    end;
  end;
  for i := 0 to High(keys) do
  begin
    k := keys[i];
    FIdxCs.Enter;
    try
      if FIdxOps.TryGetValue(k, l) then
      begin
        l.Free;
        FIdxOps.Remove(k);
      end;
      if FSkipIdx.TryGetValue(k, sk) then
      begin
        sk._Release;
        FSkipIdx.Remove(k);
      end;
      FMemIdx.Remove(k);
      FIdxCtype.Remove(k);
      if FIdxUniq.TryGetValue(k, um) then
      begin
        um.Free;
        FIdxUniq.Remove(k);
      end;
      if FMemStamp <> nil then FMemStamp.Remove(k);
      RemoveDirty(k);
    finally
      FIdxCs.Leave;
    end;
    DropDiskIdx(k);
  end;
end;

function VdbPatchIntRow(OldData: PByte; OldLen: Integer; ColIdx: Integer;
  SetMode: Boolean; Op: Char; Operand: Int64; NewBuf: PByte; NewCap: Integer;
  out NewLen: Integer; out Unchanged: Boolean): Boolean;
var
  hdr: TVdbRowHdr;
  p, codeStart, payStart, vl, j, rest, encN, pn: Integer;
  ct: Byte;
  iv, rv: Int64;
  u: QWord;
  tmp: array[0..8] of Byte;
  fastOk: Boolean;
begin
  Result := False;
  NewLen := 0;
  Unchanged := False;
  if (OldData = nil) or (OldLen <= 0) then Exit;
  if ColIdx < 0 then Exit;
  codeStart := -1;
  payStart := -1;
  vl := -1;
  ct := 0;
  fastOk := False;
  { Yaygin v2 satir bicimi hizli tarama: [FF FF][tablo][pkLen=0]
    [pkIdx+1][kolonSayisi] ve tek bayt uzunluk kodu. }
  if (OldLen >= 7) and (OldData[0] = $FF) and (OldData[1] = $FF) and
     (OldData[4] = 0) and (OldData[5] < $80) and (OldData[6] < $80) and
     (Integer(OldData[6]) > ColIdx) then
  begin
    p := 7;
    fastOk := True;
    for j := 0 to ColIdx do
    begin
      if p + 1 >= OldLen then
      begin
        fastOk := False;
        Break;
      end;
      ct := OldData[p];
      codeStart := p;
      Inc(p);
      if (OldData[p] and $80) <> 0 then
      begin
        fastOk := False;
        Break;
      end;
      vl := Integer(OldData[p]) - 1;
      Inc(p);
      if j = ColIdx then
      begin
        payStart := p;
        Break;
      end;
      if vl >= 0 then
      begin
        if p + vl > OldLen then
        begin
          fastOk := False;
          Break;
        end;
        Inc(p, vl);
      end;
    end;
  end;
  if not fastOk then
  begin
    if not VdbRowHdrOf(OldData, OldLen, hdr) then Exit;
    if not hdr.Ext then Exit;
    if (ColIdx >= hdr.ColCount) or (hdr.ColOff < 0) then Exit;
    p := hdr.ColOff;
    for j := 0 to ColIdx do
    begin
      if p >= OldLen then Exit;
      ct := OldData[p];
      codeStart := p;
      Inc(p);
      if not VdbRowColLen(OldData, OldLen, p, hdr.Ext, vl) then Exit;
      if j = ColIdx then
      begin
        payStart := p;
        Break;
      end;
      if vl < 0 then Continue;
      if p + vl > OldLen then Exit;
      Inc(p, vl);
    end;
  end;
  if ct <> VCT_INT then Exit;
  if vl < 0 then
  begin
    if not SetMode then
    begin
      Unchanged := True;
      Result := True;
      Exit;
    end;
    rv := Operand;
  end
  else
  begin
    { SKILL28 P0/Q7: INT yuku en fazla 8 bayt (9=8 bayt ham); 0 veya >8
      bozuk/uyumsuz uzunlukta 32-bit kaydirma tasmasini engelle. }
    if (vl < 1) or (vl > 8) then Exit;
    if payStart + vl > OldLen then Exit;
    if vl = 8 then
      Move(OldData[payStart], iv, 8)
    else if vl = 1 then
    begin
      j := OldData[payStart];
      if (j and $80) <> 0 then Exit;
      u := QWord(j);
      iv := Int64(u shr 1) xor -Int64(u and 1);
    end
    else if vl = 2 then
    begin
      j := OldData[payStart];
      if (j and $80) = 0 then Exit;
      pn := OldData[payStart + 1];
      if (pn and $80) <> 0 then Exit;
      if pn = 0 then Exit;
      u := QWord(j and $7F) or (QWord(pn) shl 7);
      iv := Int64(u shr 1) xor -Int64(u and 1);
    end
    else if vl = 3 then
    begin
      j := OldData[payStart];
      if (j and $80) = 0 then Exit;
      pn := OldData[payStart + 1];
      if (pn and $80) = 0 then Exit;
      p := OldData[payStart + 2];
      if ((p and $80) <> 0) or (p = 0) then Exit;
      u := QWord(j and $7F) or (QWord(pn and $7F) shl 7) or
           (QWord(p) shl 14);
      iv := Int64(u shr 1) xor -Int64(u and 1);
    end
    else
    begin
      u := 0;
      for j := 0 to vl - 1 do
      begin
        if j < vl - 1 then
        begin
          if (OldData[payStart + j] and $80) = 0 then Exit;
          u := u or (QWord(OldData[payStart + j] and $7F) shl (7 * j));
        end
        else
        begin
          if (OldData[payStart + j] and $80) <> 0 then Exit;
          if (vl > 1) and (OldData[payStart + j] = 0) then Exit;
          u := u or (QWord(OldData[payStart + j]) shl (7 * j));
        end;
      end;
      iv := Int64(u shr 1) xor -Int64(u and 1);
    end;
    if SetMode then rv := Operand
    else
      case Op of
        '+': rv := iv + Operand;
        '-': rv := iv - Operand;
        '*': rv := iv * Operand;
        '/':
          begin
            if Operand = 0 then Exit;
            rv := iv div Operand;
          end;
        '%':
          begin
            if Operand = 0 then Exit;
            rv := iv mod Operand;
          end;
      else
        Exit;
      end;
  end;
  if rv < 0 then u := (QWord(-(rv + 1)) shl 1) or 1
  else u := QWord(rv) shl 1;
  if u < $80 then
  begin
    tmp[0] := 2;
    tmp[1] := Byte(u);
    encN := 2;
  end
  else if u < $4000 then
  begin
    tmp[0] := 3;
    tmp[1] := Byte(u and $7F) or $80;
    tmp[2] := Byte(u shr 7);
    encN := 3;
  end
  else if u < $200000 then
  begin
    tmp[0] := 4;
    tmp[1] := Byte(u and $7F) or $80;
    tmp[2] := Byte((u shr 7) and $7F) or $80;
    tmp[3] := Byte(u shr 14);
    encN := 4;
  end
  else if u < $10000000 then
  begin
    tmp[0] := 5;
    tmp[1] := Byte(u and $7F) or $80;
    tmp[2] := Byte((u shr 7) and $7F) or $80;
    tmp[3] := Byte((u shr 14) and $7F) or $80;
    tmp[4] := Byte(u shr 21);
    encN := 5;
  end
  else
  begin
    pn := 5;
    while (pn < 10) and ((u shr (7 * pn)) <> 0) do Inc(pn);
    if pn >= 8 then
    begin
      tmp[0] := 9;
      Move(rv, tmp[1], 8);
      encN := 9;
    end
    else
    begin
      tmp[0] := Byte(pn + 1);
      for j := 0 to pn - 1 do
      begin
        tmp[1 + j] := Byte(u and $7F);
        if j < pn - 1 then tmp[1 + j] := tmp[1 + j] or $80;
        u := u shr 7;
      end;
      encN := pn + 1;
    end;
  end;
  if vl > 0 then rest := OldLen - (payStart + vl)
  else rest := OldLen - payStart;
  NewLen := codeStart + 1 + encN + rest;
  if NewLen > NewCap then Exit;
  if NewLen = OldLen then
  begin
    { Boy ayni: tum satiri bir kez kopyala, yalniz uzunluk kodu+yuku yaz. }
    Move(OldData^, NewBuf^, OldLen);
    Move(tmp[0], NewBuf[codeStart + 1], encN);
    Unchanged := False;
    Result := True;
    Exit;
  end;
  if codeStart > 0 then Move(OldData^, NewBuf^, codeStart);
  NewBuf[codeStart] := ct;
  Move(tmp[0], NewBuf[codeStart + 1], encN);
  if rest > 0 then
  begin
    if vl > 0 then
      Move(PByte(OldData + payStart + vl)^, NewBuf[codeStart + 1 + encN], rest)
    else
      Move(PByte(OldData + payStart)^, NewBuf[codeStart + 1 + encN], rest);
  end;
  Unchanged := False;
  Result := True;
end;

function TVTableDb.FastUpdatePkRange(const Table: string; ALo, AHi: Int64;
  ColIdx: Integer; SetMode: Boolean; Op: Char; Operand: Int64;
  out AUpdated: Integer): Boolean;
var
  t: TTableDef;
  c: TPkOrdCache;
  lo, hi, mid, i, n, updCnt, j, m: Integer;
  iv, rv: Int64;
  key: QWord;
  raw: TBytes;
  rawBuf, newBuf: TBytes;
  keys: array of QWord;
  vals: array of Int64;
  inHintPages: array of LongWord;
  inHintSlots: array of Integer;
  needLockCheck: Boolean;
  roffs, rlens: array of Integer;
  hintPages: array of LongWord;
  hintSlots: array of Integer;
  rb: PByte;
  rawLen, baseOff, p, codeStart, payStart, vl, codeLen, rest, encN, newLen: Integer;
  total, newOff: Integer;
  hdr: TVdbRowHdr;
  ct: Byte;
  by: Byte;
  fastOk: Boolean;
  tmp: array[0..8] of Byte;
  u: QWord;
  pn: Integer;
  batch, inRaw: Boolean;
  bd: IVdbBatchDml;
  ip: IVdbBatchIntPatch;
begin
  Result := False;
  AUpdated := 0;
  if ALo > AHi then Exit(True);
  t := GetTable(Table);
  if not CanFastPkRangeDelete(t.Name) then Exit;
  if (ColIdx < 0) or (ColIdx > High(t.Cols)) then Exit;
  if ColIdx = t.PkIndex then Exit;
  if t.Cols[ColIdx].Ctype <> VCT_INT then Exit;
  if Length(t.Checks) > 0 then Exit;
  for j := 0 to High(t.Cols) do
  begin
    if t.Cols[j].Generated or (t.Cols[j].Identity <> 0) or t.Cols[j].Unique then Exit;
  end;
  if not FPkOrd.TryGetValue(t.TableId, c) then Exit;
  if not c.Valid then Exit;
  lo := 0; hi := c.Count;
  while lo < hi do
  begin
    mid := (lo + hi) shr 1;
    if c.Keys[mid] < ALo then lo := mid + 1 else hi := mid;
  end;
  n := lo;
  hi := c.Count;
  while lo < hi do
  begin
    mid := (lo + hi) shr 1;
    if c.Keys[mid] <= AHi then lo := mid + 1 else hi := mid;
  end;
  if n >= lo then Exit(True);
  m := 0;
  for j := n to lo - 1 do
    if c.Alive[j] then Inc(m);
  if m = 0 then Exit(True);
  batch := Supports(FKvB, IVdbBatchDml, bd);
  inRaw := batch;
  needLockCheck := False;
  if batch and (VdbGetWriteSession <> 0) then
  begin
    FRowLockCs.Enter;
    try
      needLockCheck := FRowLocks.Count > 0;
    finally
      FRowLockCs.Leave;
    end;
  end;
  SetLength(keys, m);
  SetLength(inHintPages, m);
  SetLength(inHintSlots, m);
  if needLockCheck then SetLength(vals, m);
  i := 0;
  for j := n to lo - 1 do
    if c.Alive[j] then
    begin
      if needLockCheck then vals[i] := c.Keys[j];
      keys[i] := c.Hashes[j];
      inHintPages[i] := c.HintPage[j];
      inHintSlots[i] := c.HintSlot[j];
      Inc(i);
    end;
  if batch then
  begin
    if needLockCheck then CheckRangeWritableInt(t.Name, vals, 0, m);
    { SKILL27 P2: tek sayfa gecisinde oku + yamala; sonuc flat yazma
      kumesine baglanir. Flat baslatilamazsa eski yol kullanilir. }
    if Supports(FKvB, IVdbBatchIntPatch, ip) then
    begin
      if ip.PatchIntRows(keys, inHintPages, inHintSlots, @VdbPatchIntRow,
        ColIdx, SetMode, Op, Operand, updCnt) then
      begin
        AUpdated := updCnt;
        Result := True;
        Exit;
      end;
    end;
    SetLength(roffs, m);
    SetLength(rlens, m);
    SetLength(hintPages, m);
    SetLength(hintSlots, m);
    if Length(rawBuf) < m * 64 + 256 then
      SetLength(rawBuf, m * 64 + 256);
    bd.BatchGetFlat(keys, rawBuf, roffs, rlens, hintPages, hintSlots);
  end
  else
  begin
    SetLength(roffs, m);
    SetLength(rlens, m);
  end;
  updCnt := 0;
  total := 0;
  { Cikti anahtarlari ve konumlari, okunan girdilerle AYNI dizilerde
    yerinde sIKISTIRILIR (updCnt <= i); ek putKeys/poffs/plens dizisi yok.
    Yeni satirlar once butun degisiklikler dogrulanip newBuf'a yazilir;
    mutasyon dongu sonunda yapilir (hata halinde kismi guncelleme yok).
    SKILL27 P2: ayni uzunlukta kalan (kodlama boyu degismeyen) satirlar
    rawBuf icinde YERINDE yamalanir; kopyalama yoktur. Uzunluk degisen ilk
    satirda bir kez newBuf'a gecirilir. }
  if (not batch) and (Length(newBuf) < m * 24 + 256) then
    SetLength(newBuf, m * 24 + 256);
  for i := 0 to m - 1 do
  begin
    if batch then
    begin
      if rlens[i] < 0 then Continue;
      rawLen := rlens[i];
      if rawLen < 2 then Exit(False);
      baseOff := roffs[i];
      rb := PByte(@rawBuf[baseOff]);
    end
    else
    begin
      raw := nil;
      if not FKvB.Get(keys[i], raw) then Continue;
      rawLen := Length(raw);
      if rawLen < 2 then Exit(False);
      rb := PByte(@raw[0]);
    end;
    { SKILL27 P2: yaygin satir bicimi icin birlesik hizli yol. Ayni
      dogrulamalari (ext baslik, tablo kimligi, kolon sayisi, kolon
      uzunluklari, kanonik INT kodlamasi) satir ici yapar; yalnizca
      uzunluk kodlamasi degismeyen (pn = vl) ve yerinde yamalanabilen
      satirlari isler. Diger tum satirlar asagidaki genel yola duser. }
    if batch and inRaw and (rawLen >= 9) and
       (rb[0] = $FF) and (rb[1] = $FF) and
       ((Integer(rb[2]) or (Integer(rb[3]) shl 8)) = Integer(t.TableId)) and
       (rb[4] = 0) and (rb[5] < $80) and (rb[6] < $80) and
       (Integer(rb[6]) > ColIdx) then
    begin
      p := 7;
      fastOk := True;
      ct := 0;
      vl := -1;
      payStart := -1;
      j := 0;
      while j <= ColIdx do
      begin
        if p + 1 >= rawLen then
        begin
          fastOk := False;
          Break;
        end;
        ct := rb[p];
        Inc(p);
        if (rb[p] and $80) <> 0 then
        begin
          fastOk := False;
          Break;
        end;
        vl := Integer(rb[p]) - 1;
        Inc(p);
        if j = ColIdx then
        begin
          payStart := p;
          Break;
        end;
        if vl >= 0 then
        begin
          if p + vl > rawLen then
          begin
            fastOk := False;
            Break;
          end;
          Inc(p, vl);
        end;
        Inc(j);
      end;
      if fastOk and (ct = VCT_INT) and (vl >= 1) and (vl <= 8) and
         (payStart + vl <= rawLen) then
      begin
        if vl = 8 then
          Move(PByte(rb + payStart)^, iv, 8)
        else
        begin
          u := 0;
          for j := 0 to vl - 1 do
          begin
            by := rb[payStart + j];
            if j < vl - 1 then
            begin
              if (by and $80) = 0 then
              begin
                fastOk := False;
                Break;
              end;
            end
            else if (by and $80) <> 0 then
            begin
              fastOk := False;
              Break;
            end;
            u := u or (QWord(by and $7F) shl (7 * j));
          end;
          if fastOk and (vl > 1) and (rb[payStart + vl - 1] = 0) then
            fastOk := False;
          if fastOk then
            iv := Int64(u shr 1) xor -Int64(u and 1);
        end;
        if fastOk then
        begin
          if SetMode then
            rv := Operand
          else
          begin
            case Op of
              '+': rv := iv + Operand;
              '-': rv := iv - Operand;
              '*': rv := iv * Operand;
              '/': begin
                     if Operand = 0 then fastOk := False
                     else rv := iv div Operand;
                   end;
              '%': begin
                     if Operand = 0 then fastOk := False
                     else rv := iv mod Operand;
                   end;
            else
              fastOk := False;
            end;
          end;
        end;
        if fastOk then
        begin
          if rv < 0 then
            u := (QWord(-(rv + 1)) shl 1) or 1
          else
            u := QWord(rv) shl 1;
          pn := 1;
          while pn < 8 do
          begin
            if (u shr (7 * pn)) = 0 then Break;
            Inc(pn);
          end;
          if (pn < 8) and (pn = vl) then
          begin
            for j := 0 to pn - 1 do
            begin
              by := Byte(u and $7F);
              if j < pn - 1 then by := by or $80;
              rb[payStart + j] := by;
              u := u shr 7;
            end;
            Inc(total, rawLen);
            if updCnt <> i then
            begin
              keys[updCnt] := keys[i];
              roffs[updCnt] := baseOff;
              rlens[updCnt] := rawLen;
              hintPages[updCnt] := hintPages[i];
              hintSlots[updCnt] := hintSlots[i];
            end;
            Inc(updCnt);
            Continue;
          end;
        end;
      end;
    end;
    if not VdbRowHdrOf(rb, rawLen, hdr) then Exit(False);
    { H29d: yalniz guncel genisletilmis satir bicimi; eski bicim genel yola. }
    if not hdr.Ext then Exit(False);
    if hdr.TableId <> t.TableId then Exit(False);
    if (hdr.ColCount <= ColIdx) or (hdr.ColOff < 0) then Exit(False);
    p := hdr.ColOff;
    codeStart := -1;
    payStart := -1;
    vl := -1;
    ct := 0;
    for j := 0 to ColIdx do
    begin
      if p >= rawLen then Exit(False);
      ct := rb[p];
      codeStart := p;
      Inc(p);
      if not VdbRowColLen(rb, rawLen, p, hdr.Ext, vl) then Exit(False);
      if j = ColIdx then
      begin
        payStart := p;
        Break;
      end;
      if (vl < 0) then Continue;
      if p + vl > rawLen then Exit(False);
      Inc(p, vl);
    end;
    if ct <> VCT_INT then Exit(False);
    if vl = -1 then
    begin
      { NULL + aritmetik: SQL sonucu NULL kalir, satira dokunma. }
      if not SetMode then Continue;
      rv := Operand;
    end
    else
    begin
      if (vl < 0) or (payStart + vl > rawLen) then Exit(False);
      if not VDbIntFromPayload(PByte(rb + payStart), vl, iv) then Exit(False);
      if SetMode then
        rv := Operand
      else
      begin
        case Op of
          '+': rv := iv + Operand;
          '-': rv := iv - Operand;
          '*': rv := iv * Operand;
          '/': begin
                 if Operand = 0 then Exit(False);
                 rv := iv div Operand;
               end;
          '%': begin
                 if Operand = 0 then Exit(False);
                 rv := iv mod Operand;
               end;
        else
          Exit(False);
        end;
      end;
    end;
    { Yeni INT kodlamasi (PutIntCompact ile ayni): lencode tek bayt. }
    if rv < 0 then
      u := (QWord(-(rv + 1)) shl 1) or 1
    else
      u := QWord(rv) shl 1;
    pn := 1;
    while pn < 10 do
    begin
      if (u shr (7 * pn)) = 0 then Break;
      Inc(pn);
    end;
    if pn >= 8 then
    begin
      tmp[0] := 9;
      Move(rv, tmp[1], 8);
      encN := 9;
    end
    else
    begin
      tmp[0] := Byte(pn + 1);
      for j := 0 to pn - 1 do
      begin
        tmp[1 + j] := Byte(u and $7F);
        if j < pn - 1 then tmp[1 + j] := tmp[1 + j] or $80;
        u := u shr 7;
      end;
      encN := pn + 1;
    end;
    codeLen := payStart - codeStart;
    if vl > 0 then
      rest := rawLen - (payStart + vl)
    else
      rest := rawLen - payStart;
    { Hucre bicimi: [ct][uzunluk kodu + yuk]. ct silinmemeli; yeni
      uzunluk kodu ct'den HEMEN SONRA yazilir. }
    newLen := codeStart + 1 + encN + rest;
    if batch and inRaw and (newLen = rawLen) then
    begin
      { Yerinde yama: uzunluk kodu + yeni yuk ayni yere sigar; satirin
        geri kalani (ct ve sonraki kolonlar) zaten yerindedir. }
      Move(tmp[0], rb[codeStart + 1], encN);
      Inc(total, rawLen);
      if updCnt <> i then
      begin
        keys[updCnt] := keys[i];
        roffs[updCnt] := baseOff;
        rlens[updCnt] := rawLen;
        hintPages[updCnt] := hintPages[i];
        hintSlots[updCnt] := hintSlots[i];
      end;
      Inc(updCnt);
      Continue;
    end;
    if batch and inRaw then
    begin
      { Ilk uzunluk degisimi: onceki satirlari newBuf'a tasi, sonra devam et. }
      inRaw := False;
      SetLength(newBuf, total + (m - i + 1) * 64 + 256);
      newOff := 0;
      for j := 0 to updCnt - 1 do
      begin
        rawLen := rlens[j];
        if rawLen > 0 then
          Move(rawBuf[roffs[j]], newBuf[newOff], rawLen);
        roffs[j] := newOff;
        Inc(newOff, rawLen);
      end;
      total := newOff;
    end;
    newOff := total;
    if newOff + newLen > Length(newBuf) then
      SetLength(newBuf, (newOff + newLen) + ((newOff + newLen) shr 3) + 256);
    if codeStart > 0 then Move(rb^, newBuf[newOff], codeStart);
    newBuf[newOff + codeStart] := ct;
    Move(tmp[0], newBuf[newOff + codeStart + 1], encN);
    if rest > 0 then
    begin
      if vl > 0 then
        Move(PByte(rb + payStart + vl)^, newBuf[newOff + codeStart + 1 + encN], rest)
      else
        Move(PByte(rb + payStart)^, newBuf[newOff + codeStart + 1 + encN], rest);
    end;
    Inc(total, newLen);
    keys[updCnt] := keys[i];
    roffs[updCnt] := newOff;
    rlens[updCnt] := newLen;
    if batch then
    begin
      hintPages[updCnt] := hintPages[i];
      hintSlots[updCnt] := hintSlots[i];
    end;
    Inc(updCnt);
  end;
  if batch then
  begin
    if updCnt > 0 then
    begin
      if updCnt < m then
      begin
        SetLength(keys, updCnt);
        SetLength(roffs, updCnt);
        SetLength(rlens, updCnt);
        SetLength(hintPages, updCnt);
        SetLength(hintSlots, updCnt);
      end;
      if inRaw then
        bd.BatchPutFlat(keys, rawBuf, roffs, rlens, hintPages, hintSlots)
      else
        bd.BatchPutFlat(keys, newBuf, roffs, rlens, hintPages, hintSlots);
    end;
  end
  else
    for i := 0 to updCnt - 1 do
      FKvB.PutPtr(keys[i], Pointer(@newBuf[roffs[i]]), rlens[i]);
  AUpdated := updCnt;
  Result := True;
end;

function TVTableDb.CanFastPkRangeDelete(const Table: string;
  AllowIndexed: Boolean): Boolean;
var
  t: TTableDef;
  kv: TPair<string, TTableDef>;
  j: Integer;
begin
  Result := False;
  t := GetTable(Table);
  if (t.PkIndex < 0) or (t.PkIndex > High(t.Cols)) or
     (t.Cols[t.PkIndex].Ctype <> VCT_INT) then Exit;
  if (not AllowIndexed) and (Length(t.Idx) > 0) then Exit;
  if Length(t.Fks) > 0 then Exit;
  for kv in FTables do
    if kv.Value.Name <> t.Name then
      for j := 0 to High(kv.Value.Fks) do
        if VDbNorm(kv.Value.Fks[j].RefTable) = t.Name then Exit;
  Result := True;
end;

procedure TVTableDb.BuildPkIdx(const T: TTableDef; out E: TIdxEntries);
// PK kolonu icin tembel (lazy) sirali index kurar. T.Idx'e KAYIT YAPMAZ;
// yalnizca FPkIdx'de saklanir. Boylece IndexNames/CheckConstraints/schema
// kayitlari etkilenmez (test kirilmaz), ancak BETWEEN/ORDER BY range
// query'leri bu sirali diziyi kullanarak indeks taramasi yapabilir.
// PK hash key oldugu icin point lookup O(1) kalir; bu index yalnizca
// aralik/ siralama sorgulari icin lazimdir.
// P-15b (2026-10-16): Kurucunun ham hali ScanRows ile 1M satiri TAM
// matrise decode edip yalniz PK sütununu aliyor, matrix'i atiyordu
// (~1-3 sn + yuzlerce MB gecici). Artik ScanRawIterAll (P-18a) uzerinden
// peek ile PK'lar toplanir — gorunur satir kumesi ScanAll ile birebir
// (ayni fazlar, ayni snapshot secimi, ayni pending gorunurlugu, ayni
// bucket sirasi). Anomalide (eski sema/kesik/carpisma) hizli kurucu
// BAIL eder ve eski yol AYNEN tekrar calisir — davranis degismez.
var
  ctx: TPkBuildCtx;
  pks: TStrArray;
  dummy: TStrMatrix;
  i: Integer;
begin
  ctx.TableName := T.Name;
  ctx.TableId := T.TableId;
  ctx.HashPrefix := VDbHashKeyPrefix(T.Name);
  ctx.ColCnt := Length(T.Cols);
  SetLength(ctx.FType, ctx.ColCnt);
  SetLength(ctx.FOff, ctx.ColCnt);
  SetLength(ctx.FLen, ctx.ColCnt);
  ctx.Pks := nil;
  ctx.Cap := 0;
  ctx.N := 0;
  ctx.Bail := False;
  if FKvB.ScanRawIterAll(T.TableId, PkBuildPeekCb, @ctx) and (not ctx.Bail) then
  begin
    SetLength(E, ctx.N);
    for i := 0 to ctx.N - 1 do
    begin
      E[i].Key := ctx.Pks[i];
      E[i].Pk := ctx.Pks[i];
      E[i].Cov := '';
    end;
    SortIdxEntries(E, T.Cols[T.PkIndex].Ctype);
    Exit;
  end;
  // ---- BAIL: eski yol, birebir (F2-16 raise / carpisma raise / eski sema) ----
  ScanRows(T.Name, pks, dummy);
  SetLength(E, Length(pks));
  for i := 0 to High(pks) do
  begin
    E[i].Key := pks[i];
    E[i].Pk := pks[i];
    E[i].Cov := '';
  end;
  SortIdxEntries(E, T.Cols[T.PkIndex].Ctype);
end;

function TVTableDb.EngGateHeldNow: Boolean;
begin
  { v2 backend'i her zaman False doner; v3'te yalniz FEngCs'i TUTAN
    is parcacigi True gorur (bkz. TVdbGate.HeldByCurrentThread). }
  Result := Assigned(FKvB) and FKvB.EngineGateHeld;
end;

procedure TVTableDb.BuildOneIndex(const T: TTableDef; IdxPos: Integer);
var
  e: TIdxEntries;
  i, ci: Integer;
  k: Int64;
  um: TDictionary<string, string>;
  ctypes: TByteArray;
  pred, expr: string;
  keyCt: Byte;   // F-18
  stBefore, stAfter: Int64;
begin
  ci := T.Idx[IdxPos].Col;
  pred := T.Idx[IdxPos].Predicate;    // F-17 ('' = normal indeks)
  expr := T.Idx[IdxPos].ExprText;     // F-18 ('' = kolon indeksi)

  k := IdxKeyPos(T, IdxPos);
  // indeks sifirdan kuruluyor -> bekleyen islemler gecersizdir
  DropIdxPend(k);
  // SKILL12: ayni sekilde eski DISK agaci da gecersizdir. Birakilmazsa
  // asagidaki insa dosyayi guncellese bile eski tutucu yasamaya devam eder
  // ve bir sonraki commit onun BAYAT icerigini yeni damgayla yazardi.
  DropDiskIdx(k);
  // SKILL31 §2 (S08): damga taramadan ONCE okunur. Tarama sirasinda baska
  // yazar commit ederse agac onun satirlarini icermez; commit sonrasi
  // okunan damgayla yazmak eksik indeksi kalici hale getirirdi.
  stBefore := IndexStamp(T.TableId);
  // R-22: tarama + girdi uretimi ortak yardimcida (anlik goruntu aynisi
  // CONCURRENTLY insasinda da kullanilir).
  BuildIdxEntries(T, IdxPos, e, ctypes, keyCt);
  if expr <> '' then
  begin
    SetLength(ctypes, 1);
    ctypes[0] := keyCt;
    SortIdxEntriesCols(e, ctypes);
  end
  else if Length(T.Idx[IdxPos].Cols) > 1 then
    SortIdxEntriesCols(e, ctypes)
  else
    SortIdxEntries(e, T.Cols[ci].Ctype);
  // B-02: yaprak kilit altinda uzun is yapilmaz. Skip listesi ve UNIQUE
  // haritasi ONCE (FIdxCs disinda) kurulur; yalniz takas kisa tutulur.
  SetIdxSkipFromEntries(k, e, stBefore);
  // UNIQUE kolonlarda "deger -> sahip pk" haritasini kur
  // F-17: bos (=NULL) anahtar haritaya yazilmaz.
  um := nil;
  if (pred = '') and
     ((expr <> '') and T.Idx[IdxPos].Uniq or
      (expr = '') and (T.Idx[IdxPos].Uniq or
        ((ci >= 0) and T.Cols[ci].Unique))) then
  begin
    um := TDictionary<string, string>.Create;
    for i := 0 to High(e) do
      if e[i].Key <> '' then
        um.AddOrSetValue(e[i].Key, e[i].Pk);
  end;
  // B-02: sonuclar KISA sureligine FIdxCs altinda yazilir.
  FIdxCs.Enter;
  try
  FMemIdx.AddOrSetValue(k, e);
  if expr <> '' then
    FIdxCtype.AddOrSetValue(k, keyCt)     // F-18
  else
    FIdxCtype.AddOrSetValue(k, T.Cols[ci].Ctype);
  if um <> nil then
    FIdxUniq.AddOrSetValue(k, um);
  finally
    FIdxCs.Leave;
  end;
  // SKILL12: kalici disk indeksi. Yalniz islem (batch) ACIK DEGILKEN yazilir:
  // acik islemdeki satirlar henuz onaylanmadi, damga tutmaz ve geri alma
  // sonrasi eski agac "taze" gorunup yanlis satir dondurebilirdi.
  stAfter := IndexStamp(T.TableId);
  if stAfter = stBefore then
    PersistDiskIdx(k, T, IdxPos, e, keyCt, ctypes, stBefore)
  else
  begin
    // SKILL31 §2 (S08): tarama sirasinda yabanci commit araya girdi.
    // Bu taramadan disk dosyasi YAZILMAZ; kapanista/okumada yeniden kurulur.
    FIdxCs.Enter;
    try
      FDixNeedRebuild.AddOrSetValue(k, True);
    finally
      FIdxCs.Leave;
    end;
  end;
end;

function TVTableDb.FindIdxDefById(ATableId: Word; const AIndexName: string;
  out t: TTableDef; out IdxPos: Integer): Boolean;
// R-22 Full: kayit defterindeki (tablo kimligi, indeks adi) ciftini
// GUNCEL semada yeniden cozer. Arada DropTable/DropIndex/REINDEX olmus
// olabilir; cozulemezse False doner ve finalize sonucu ATILIR.
var
  nm: string;
  j: Integer;
begin
  Result := False;
  IdxPos := -1;
  if not FById.TryGetValue(ATableId, nm) then Exit;
  t := GetTable(nm);
  for j := 0 to High(t.Idx) do
    if t.Idx[j].Name = AIndexName then
    begin
      IdxPos := j;
      Result := True;
      Exit;
    end;
end;

procedure TVTableDb.StartConcBuild(const t: TTableDef; IdxPos: Integer);
// R-22 Full: CONCURRENTLY tanimi semaya yazildiktan sonra arka plan
// insasini baslatir. ANA THREAD'de cagrilir: ScanRows motora erisir ve
// sema cumle icinde sabittir. Is parcacigi yalnizca elindeki
// SIRALANMAMIS girdileri siralar; hicbir paylasilan duruma dokunmaz.
var
  e: TIdxEntries;
  ctypes: TByteArray;
  keyCt: Byte;
  multi: Boolean;
  singleCt: Byte;
  rec: TVdbConcRec;
begin
  BuildIdxEntries(t, IdxPos, e, ctypes, keyCt);
  // siralama bicimi (BuildOneIndex ile ayni kural)
  if t.Idx[IdxPos].ExprText <> '' then
  begin
    multi := True;
    SetLength(ctypes, 1);
    ctypes[0] := keyCt;
  end
  else
    multi := Length(t.Idx[IdxPos].Cols) > 1;
  singleCt := 0;
  if t.Idx[IdxPos].Col >= 0 then
    singleCt := t.Cols[t.Idx[IdxPos].Col].Ctype
  else if keyCt <> 0 then
    singleCt := keyCt;   // ifade indeksi (multi=True; kullanilmaz)
  rec.TableId := t.TableId;
  rec.IndexName := t.Idx[IdxPos].Name;
  rec.OwnerSid := VDbGetTxnSession;   // R2-B-3
  rec.Builder := TVdbConcIdxBuilder.Create(Self, e, ctypes, singleCt, multi);
  FConcBuilders.Add(rec);
end;

procedure TVTableDb.StopConcBuilders(const AIndexName: string;
  AOwnOnly: Boolean);
// R-22 Full: surmekte olan insalari durdurur ve SONUCTAN VAZGECER:
// indeks INVALID kalir (PostgreSQL'deki yarida kalan CONCURRENTLY insasi
// gibi; DROP INDEX ile temizlenir ya da yeniden kurulur). AIndexName
// bossa tumu durdurulur. R2-B-3: AOwnOnly=True ise yalniz cagiran
// oturumun insalari; oturum kimligi 0 ise eski davranis (tumu).
// Test kapisinin unutulmus olmasi sorun degildir: kapi burada acilir.
var
  i: Integer;
  rec: TVdbConcRec;
  sid: Cardinal;
begin
  if FConcBuilders = nil then Exit;
  sid := VDbGetTxnSession;
  GVdbConcGateClosed := False;   // test kancasi kapatilir (kilitlenme yok)
  for i := FConcBuilders.Count - 1 downto 0 do
  begin
    rec := FConcBuilders[i];
    if (AIndexName <> '') and (rec.IndexName <> AIndexName) then Continue;
    if AOwnOnly and (sid <> 0) and (rec.OwnerSid <> sid) then Continue;
    rec.Builder.Terminate;
    rec.Builder.WaitFor;
    rec.Builder.Free;
    FConcBuilders.Delete(i);
  end;
end;

procedure TVTableDb.PollConcurrentIndexes(AForce: Boolean);
// R-22 Full: FINALIZE noktasi — ana thread'de her cumlenin basinda
// cagrilir. Bitmis (Finished) insalar bulunur ve sonuc kurulur:
//   1) siralanmis girdiler FMemIdx'e konur (anlik goruntu hali),
//   2) CATCH-UP: insa penceresinde biriken yazmalar FlushIdxPending
//      ile ustune uygulanir (bekleyen islemler satirin GUNCEL durumunu
//      tasir; eksiksiz ve mukerrersiz birlesim garanti),
//   3) UNIQUE haritasi NIHAI girdilerden kurulur,
//   4) Invalid=False yapilip semaya yazilir -> indeks artik okunur.
// Tanim (TableId, ad) cozulemezse sonuc ATILIR (arada DROP edilmis).
// AForce=True: bekleyen insalari da bitirir (AlterColumnType oncesi
// "temiz baslangic"); test kapisini de acar.
var
  i, pos, ci, m: Integer;
  rec: TVdbConcRec;
  t: TTableDef;
  k: Int64;
  e: TIdxEntries;
  um: TDictionary<string, string>;
  sk2: TIdxSkip;
  a: TVDbSkipEntryArray;
  ct: Byte;             // B-02
  needFlush: Boolean;   // B-02
begin
  if (FConcBuilders = nil) or (FConcBuilders.Count = 0) then Exit;
  // P-129: iki paralel SELECT ayni anda buraya girebilir (her ikisi de
  // FLock OKUMA altinda). Defteri ve finalize'i serilestir; aksi halde
  // ayni kayit iki kez Free edilir.
  FConcCs.Enter;
  try
  if AForce then GVdbConcGateClosed := False;   // kilitlenme yok
  i := 0;
  while i < FConcBuilders.Count do
  begin
    rec := FConcBuilders[i];
    if AForce and (not rec.Builder.Finished) then
      rec.Builder.WaitFor;    // guvenli: saf CPU + kapi acik
    if not rec.Builder.Finished then begin Inc(i); Continue; end;
    if FindIdxDefById(rec.TableId, rec.IndexName, t, pos) and
       t.Idx[pos].Invalid then
    begin
      k := IdxKeyPos(t, pos);
      ci := t.Idx[pos].Col;
      // B-02: yaprak kilit altinda uzun is yapilmaz. Onbellek yazimlari
      // KISA FIdxCs bolgelerinde; skip insasi, catch-up flush ve UNIQUE
      // haritasi kilit DISINDA kalir.
      // 1) siralanmis anlik goruntu girdileri
      if t.Idx[pos].ExprText <> '' then
        ct := IdxCtypeOfPos(t, pos)
      else
        ct := t.Cols[ci].Ctype;
      FIdxCs.Enter;
      try
        FMemIdx.AddOrSetValue(k, rec.Builder.Entries);
        FIdxCtype.AddOrSetValue(k, ct);
        needFlush := FIdxDirty.IndexOf(k) >= 0;
      finally
        FIdxCs.Leave;
      end;
      SetIdxSkipFromEntries(k, rec.Builder.Entries);
      // 2) CATCH-UP: insa penceresindeki yazmalar
      if needFlush then
        FlushIdxPending(k);
      // 3) UNIQUE haritasi (BuildOneIndex ile ayni kural)
      if (t.Idx[pos].Predicate = '') and
         ((t.Idx[pos].ExprText <> '') and t.Idx[pos].Uniq or
          (t.Idx[pos].ExprText = '') and (t.Idx[pos].Uniq or
            ((ci >= 0) and t.Cols[ci].Unique))) then
      begin
        SetLength(a, 0);
        FIdxCs.Enter;
        try
          if FSkipIdx.TryGetValue(k, sk2) then
            sk2.List.All(a)          // hizli bellek ici kopya
          else if FMemIdx.TryGetValue(k, e) then
          begin
            SetLength(a, Length(e));
            for m := 0 to High(e) do
            begin
              a[m].Value := e[m].Pk;
              a[m].Key := e[m].Key;
              a[m].Cov := e[m].Cov;
            end;
          end;
        finally
          FIdxCs.Leave;
        end;
        um := TDictionary<string, string>.Create;
        for m := 0 to High(a) do
          if a[m].Key <> '' then
            um.AddOrSetValue(a[m].Key, a[m].Value);
        FIdxCs.Enter;
        try
          FIdxUniq.AddOrSetValue(k, um);
        finally
          FIdxCs.Leave;
        end;
      end;
      // 4) gecerlilik + kalicilik
      t.Idx[pos].Invalid := False;
      FTables.AddOrSetValue(t.Name, t);
      MarkSchema;
    end;
    rec.Builder.Free;
    FConcBuilders.Delete(i);
  end;
  finally
    FConcCs.Leave;
  end;
end;

function TVTableDb.ConcIdxBuildersActive: Integer;
begin
  if FConcBuilders = nil then Result := 0
  else Result := FConcBuilders.Count;
end;

function TVTableDb.IdxNParts(TableId: Word; ColIdx: Integer): Integer;
// Verilen kolona ait indeksin kac kolonu var (1 = tek kolonlu).
var
  nm: string;
  t: TTableDef;
  j: Integer;
begin
  Result := 1;
  if not FById.TryGetValue(TableId, nm) then Exit;
  t := GetTable(nm);
  for j := 0 to High(t.Idx) do
    if t.Idx[j].Col = ColIdx then
    begin
      if Length(t.Idx[j].Cols) > 0 then Result := Length(t.Idx[j].Cols)
      else Result := 1;
      Exit;
    end;
end;

function TVTableDb.IdxHasCol(const T: TTableDef; IdxPos, ColIdx: Integer): Boolean;
// F2-11: indeks tek kolonluysa Col, cok kolonluysa Cols listesiBakilir.
var
  k: Integer;
begin
  if (IdxPos < 0) or (IdxPos > High(T.Idx)) then Exit(False);
  if Length(T.Idx[IdxPos].Cols) > 0 then
  begin
    for k := 0 to High(T.Idx[IdxPos].Cols) do
      if T.Idx[IdxPos].Cols[k] = ColIdx then Exit(True);
    Result := False;
  end
  else
    Result := T.Idx[IdxPos].Col = ColIdx;
end;

function TVTableDb.IdxPosOfCol(TableId: Word; ColIdx: Integer): Integer;
// Kolona ait indeksin KONUMU (kisisel indeksler haric).
var
  nm: string;
  t: TTableDef;
  j: Integer;
begin
  Result := -1;
  if not FById.TryGetValue(TableId, nm) then Exit;
  t := GetTable(nm);
  for j := 0 to High(t.Idx) do
    if (t.Idx[j].Col = ColIdx) and (t.Idx[j].ExprText = '') then
    begin
      Result := j;
      Exit;
    end;
end;

function TVTableDb.ReadRowCovered(const Td: TTableDef; IdxPos: Integer;
  const Entry: TIdxEntry; out Vals: TStrArray): Boolean;
// F-19: INDEX-ONLY SCAN — satir tabloya OKUNMAKDAN indeks girdisinden
// olusturulur. Yalnizca indeks TUM kolonlari kapsiyorsa True doner
// (anahtar kolonlar + INCLUDE kolonlari). Kapsamiyorsa False doner ve
// cagiran normal ReadRow yoluna gecer.
//
// Guvenlik: kapsama denetimi KESIN olmalidir. Eksik bir kolon sessizce
// bos birakilirsa sorgu YANLIS SONUC verir; bu yuzden once tam kapsama
// dogrulanir, sonra degerler yerlestirilir.
var
  j, q, seen: Integer;
  kc: TIntArray;
  ok: Boolean;
begin
  Result := False;
  SetLength(Vals, 0);
  if (IdxPos < 0) or (IdxPos > High(Td.Idx)) then Exit;
  if Length(Td.Cols) = 0 then Exit;
  if Length(Td.Idx[IdxPos].Cols) > 0 then
    kc := Td.Idx[IdxPos].Cols
  else
    kc := [Td.Idx[IdxPos].Col];
  // 1) kapsama denetimi — eksik herhangi bir kolon varsa bu yol kullanilmaz
  // PK kolonu OZELDIR: satir adresi (Entry.Pk) zaten PK degerini icerir,
  // bu yuzden PK kolonu kapsama sayilir (PostgreSQL'deki "index stores the
  // TID + PK" davranisi).
  for q := 0 to High(Td.Cols) do
  begin
    if q = Td.PkIndex then Continue;
    ok := False;
    for j := 0 to High(kc) do
      if (kc[j] >= 0) and (kc[j] = q) then
      begin
        ok := True;
        Break;
      end;
    if not ok then
      for j := 0 to High(Td.Idx[IdxPos].Incl) do
        if Td.Idx[IdxPos].Incl[j] = q then
        begin
          ok := True;
          Break;
        end;
    if not ok then Exit(False);
  end;
  // 2) degerleri yerlestir
  SetLength(Vals, Length(Td.Cols));
  for q := 0 to High(Td.Cols) do Vals[q] := '';
  // PK kolonu satir adresinden gelir
  if (Td.PkIndex >= 0) and (Td.PkIndex < Length(Vals)) then
    Vals[Td.PkIndex] := Entry.Pk;
  if Length(kc) = 1 then
    Vals[kc[0]] := Entry.Key                        // tek parca: ham deger
  else
    for j := 0 to High(kc) do
      if (kc[j] >= 0) and (kc[j] < Length(Vals)) then
        Vals[kc[j]] := VDbIdxPartOf(Entry.Key, j);
  for j := 0 to High(Td.Idx[IdxPos].Incl) do
    if (Td.Idx[IdxPos].Incl[j] >= 0) and
       (Td.Idx[IdxPos].Incl[j] < Length(Vals)) then
      Vals[Td.Idx[IdxPos].Incl[j]] :=
        VDbIdxPartOf(Entry.Cov, j);
  Result := True;
end;

function TVTableDb.IdxCoversAll(const Td: TTableDef; IdxPos: Integer): Boolean;
// Indeks tablonun TUM kolonlarini kapsiyor mu? (index-only tarama icin)
var
  q, j: Integer;
  kc: TIntArray;
  ok: Boolean;
begin
  Result := False;
  if (IdxPos < 0) or (IdxPos > High(Td.Idx)) then Exit;
  if Length(Td.Cols) = 0 then Exit;
  if Length(Td.Idx[IdxPos].Cols) > 0 then
    kc := Td.Idx[IdxPos].Cols
  else
    kc := [Td.Idx[IdxPos].Col];
  for q := 0 to High(Td.Cols) do
  begin
    if q = Td.PkIndex then Continue;   // PK satir adresinde zaten var
    ok := False;
    for j := 0 to High(kc) do
      if (kc[j] >= 0) and (kc[j] = q) then
      begin
        ok := True;
        Break;
      end;
    if not ok then
      for j := 0 to High(Td.Idx[IdxPos].Incl) do
        if Td.Idx[IdxPos].Incl[j] = q then
        begin
          ok := True;
          Break;
        end;
    if not ok then Exit(False);
  end;
  Result := True;
end;

function TVTableDb.IdxPosOfName(const Table, IdxName: string): Integer;
// F-19: indeks ADI -> konum. EXPLAIN plan ciktisinda kullanilir.
var
  t: TTableDef;
  j: Integer;
  nm: string;
begin
  Result := -1;
  nm := VDbNorm(IdxName);
  // UNIQUE indeksler semada '!' onekiyle yazilir; burada o onek atilir.
  if (Length(nm) > 0) and (nm[1] = '!') then
    nm := Copy(nm, 2, MaxInt);
  nm := VDbNorm(nm);
  try
    t := GetTable(Table);
  except
    Exit(-1);
  end;
  for j := 0 to High(t.Idx) do
    if t.Idx[j].Name = nm then
    begin
      Result := j;
      Exit;
    end;
end;

function TVTableDb.IdxEntryCount(TableId: Word; IdxPos: Integer): Integer;
// F-17: indekteki KAYIT SAYISI (SHOW INDEXES "nentries"). Partial indekslerde
// bu sayi tablo satir sayisindan KUCUK olabilir — indeksin icerigini
// dogrulamak icin tek gozlenebilir olcutur.
// DIKKAT: bekleyen yazma islemleri ONCE uygulanir; aksi halde "simdi kaç
// kayit var" sorusu bayat bir durumu raporlar (TryGetMemIndex ile ayni kural).
var
  k: Int64;
  e: TIdxEntries;
  nm: string;
  t: TTableDef;
  sk: TIdxSkip;
  src: TIdxSource;
  hasMem: Boolean;
  needFlush: Boolean;   // B-02
begin
  Result := -1;   // -1 = indeks bellekte degil / yok
  if not FById.TryGetValue(TableId, nm) then Exit;
  t := GetTable(nm);
  if (IdxPos < 0) or (IdxPos > High(t.Idx)) then Exit;
  // R-22: INVALID indeks (concurrent insa suruyor / yarida kaldi)
  // okunmaz, kurulmaz, bekleyen islemleri FLUSH EDILMEZ: -1 doner.
  if t.Idx[IdxPos].Invalid then Exit;
  k := IdxKeyPos(t, IdxPos);
  // B-02 Faz A: kisa onbellek kontrolu (yaprak kilit). Flush FIdxCs
  // DISINDA: FlushIdxPending skip insasinda GetTable cagirabilir.
  FIdxCs.Enter;
  try
    needFlush := FIdxDirty.IndexOf(k) >= 0;
  finally
    FIdxCs.Leave;
  end;
  if needFlush then
    FlushIdxPending(k);
  FIdxCs.Enter;
  try
    if FSkipIdx.TryGetValue(k, sk) then
    begin
      Result := sk.List.Count;
      Exit;
    end;
    hasMem := FMemIdx.ContainsKey(k);
  finally
    FIdxCs.Leave;
  end;
  { SKILL12: gecerli DISK indeksi varsa "kac girdi var" sorusu icin indeksi
    BELLEGE KURMAK gerekmez. Once burada kosulsuz BuildOneIndex cagriliyordu;
    soguk oturumun ilk sorgusunda planlayici (NoStatsIndexSelective) bu
    sayiyi istedigi icin disk indeksi dogrulanmis olmasina ragmen her
    oturumda TAM yeniden insa + diske yazim oluyordu (olculdu: Linux'ta
    D8b kirmizi). }
  if (not hasMem) and TryGetDiskIdx(k, t, IdxPos,
    IdxCtypeOfPos(t, IdxPos), IdxCtypesOf(t, IdxPos), src) then
  begin
    Result := src.Disk.Count;
    Exit;
  end;
  // Indeksler TENBEL kurulur; "kac kayit var" sorusu bunu yine de
  // yanitlayabilmelidir, yoksa SHOW INDEXES ilk acikta -1 gosterirdi.
  // R3: FEngCs tutulurken FIdxBuildCs ALINMAZ (ters cevrilme yok).
  if (not hasMem) and (not EngGateHeldNow) then
  begin
    FIdxBuildCs.Enter;   // B-02: tembel insayi seri kil
    try
      FIdxCs.Enter;
      try
        needFlush := FIdxDirty.IndexOf(k) >= 0;
        hasMem := FMemIdx.ContainsKey(k);
      finally
        FIdxCs.Leave;
      end;
      if needFlush then
        FlushIdxPending(k);
      if not hasMem then
        BuildOneIndex(t, IdxPos);   // FIdxCs YOK: tarama yapar
    finally
      FIdxBuildCs.Leave;
    end;
  end;
  FIdxCs.Enter;
  try
    if not FMemIdx.TryGetValue(k, e) then Exit;
    Result := Length(e);
  finally
    FIdxCs.Leave;
  end;
end;

function TVTableDb.IdxColsOfPosTable(TableId: Word; IdxPos: Integer): TIntArray;
// F-17: indeks KONUMU ile kolon listesi (partial/normal ayirt edilir)
var
  nm: string;
  t: TTableDef;
begin
  SetLength(Result, 0);
  if not FById.TryGetValue(TableId, nm) then Exit;
  t := GetTable(nm);
  if (IdxPos < 0) or (IdxPos > High(t.Idx)) then Exit;
  Result := IdxColsOf(t, IdxPos);
end;

function TVTableDb.IdxColsOfTable(TableId: Word; ColIdx: Integer): TIntArray;
// Verilen kolona ait indeksin kolon listesi
var
  nm: string;
  t: TTableDef;
  j: Integer;
begin
  SetLength(Result, 0);
  if not FById.TryGetValue(TableId, nm) then Exit;
  t := GetTable(nm);
  for j := 0 to High(t.Idx) do
    if t.Idx[j].Col = ColIdx then
    begin
      Result := IdxColsOf(t, j);
      Exit;
    end;
  // PK, T.Idx listesinde ayri bir TIdxDef degildir; yine de tek kolonlu
  // sirali bir indeks gibi kullanilabilir (ORDER BY id LIMIT ...).
  if ColIdx = t.PkIndex then
  begin
    SetLength(Result, 1);
    Result[0] := ColIdx;
  end;
end;

function TVTableDb.IdxColsOf(const T: TTableDef; IdxPos: Integer): TIntArray;
// indeksin kolon listesi (tek kolonlu ise {Col})
begin
  if Length(T.Idx[IdxPos].Cols) > 0 then
    Result := Copy(T.Idx[IdxPos].Cols, 0, Length(T.Idx[IdxPos].Cols))
  else
  begin
    SetLength(Result, 1);
    Result[0] := T.Idx[IdxPos].Col;
  end;
end;

function TVTableDb.IdxCtypesOf(const T: TTableDef; IdxPos: Integer): TByteArray;
// indeks kolonlarinin tipleri (cok kolonlu ise sirayla)
var
  cols: TIntArray;
  i: Integer;
begin
  cols := IdxColsOf(T, IdxPos);
  SetLength(Result, Length(cols));
  for i := 0 to High(cols) do
    Result[i] := T.Cols[cols[i]].Ctype;
end;

procedure TVTableDb.IdxKeysOfRow(const T: TTableDef; const Vals: TStrArray;
  out Keys: TStrArray);
// Satirin her indeks icin anahtarini hesaplar (cok kolonlu destekli).
// Keys[j] = t.Idx[j] icin anahtar.
var
  j: Integer;
begin
  SetLength(Keys, Length(T.Idx));
  for j := 0 to High(T.Idx) do
    Keys[j] := VDbIdxJoin(Vals, IdxColsOf(T, j));
end;

procedure TVTableDb.RebuildIndexes;
var
  kv: TPair<string, TTableDef>;
  j: Integer;
begin
  PkOrdInvalidateAll;
  // R-22: tum indeksler veriden yeniden kurulacagi icin surmekte olan
  // CONCURRENTLY insalari iptal edilir (INVALID kalirlar).
  StopConcBuilders;
  FIdxCs.Enter;   // B-02: kisa temizlik; insa kilit DISINDA
  try
    FMemIdx.Clear;
    if FMemStamp <> nil then FMemStamp.Clear;   // P5
    FreeIdxSkips;
    FreeIdxPend;
  finally
    FIdxCs.Leave;
  end;
  for kv in FTables do
    for j := 0 to High(kv.Value.Idx) do
      if not kv.Value.Idx[j].Invalid then   // R-22: INVALID kurulmaz
        BuildOneIndex(kv.Value, j);
  { SKILL22 §2 (P1-A): indeksler VERIDEN yeniden kuruldu; onceki undo
    kayitlari artik bayat (uygulanirlarsa dogru durumu bozarlar). Gunluk
    bosaltilir ve yeniden gecerli sayilir: sonraki mutasyonlar kaydedilir. }
  IdxUndoBoundary;
end;

procedure TVTableDb.RewriteTable(const T: TTableDef; const asmap: TIntArray;
  out AnyNull: Boolean);
// Tablonun tum satirlarini yeni semaya (T) gore yeniden kodlar.
// asmap[i] = yeni sema sutunu i icin kaynak (eski) kolon indeksi,
//             -1 ise o sutun yeni eklenmis -> NULL.
// Motor append-only: eski key'ler tombstone ile dusurulur, yeniler yazilir.
// DDL oldugu icin FKvB.BeginBatch yalnizca disaridan batch gelmediyse
// cagrilir (ic ice batch hatasi olmaz).
// F-49 (2c): satirlar DecodeRowEx/EncodeRowEx ile tasinir; gercek NULL ile
// gercek '' ayrimi korunur. AnyNull = yeni tabloda en az bir NULL kaldi.
var
  keys: TQWordArray;
  raw: TValArray;
  oldKeys: TQWordArray;
  pks: TStrArray;
  oldRows: TStrMatrix;
  oldNulls: TNullMatrix;
  newRows: TStrMatrix;
  newNulls: TNullMatrix;
  nv: TStrArray;
  nm: TNulArr;
  nb: TBytes;
  tid: Word;
  pk: string;
  i, j, sj: Integer;
  ownBatch: Boolean;
  b: TBytes;
  exTid: Word;
  exPk: string;
  exVals: TStrArray;
begin
  AnyNull := False;
  // 1) Eski satirlari topla (dosyadan, eski semaya gore)
  // ONEMLI: once hepsini cozup KOPYALIYORUZ. Ara adimda (orn. index
  // erisimi) ScanAll tekrar cagrilirsa paylasilan dizi uzerine
    // yazilir ve asagidaki satirlar bozulur -> access violation.
    FKvB.ScanAll(keys, raw, T.TableId);   // R-26: yalnizca bu tablonun satirlari
  // KR-2: on-tahsis (max keys boyutu), sonunda budama.
  SetLength(oldKeys, Length(keys));
  SetLength(pks, Length(keys));
  SetLength(oldRows, Length(keys));
  SetLength(oldNulls, Length(keys));
  j := 0;
  for i := 0 to High(keys) do
  begin
    if keys[i] = VDB_SCHEMA_KEY then Continue;
    if not DecodeRowEx(raw[i], tid, pk, nv, nm) then Continue;
    if tid <> T.TableId then Continue;
    oldKeys[j] := keys[i];
    pks[j] := pk;
    // kopyala: nv yeniden kullanilacak
    oldRows[j] := Copy(nv, 0, Length(nv));
    oldNulls[j] := Copy(nm, 0, Length(nm));
    Inc(j);
  end;
  SetLength(oldKeys, j);
  SetLength(pks, j);
  SetLength(oldRows, j);
  SetLength(oldNulls, j);
  // cozum bittikten sonra paylasilan arabellek artik gerekmez
  SetLength(raw, 0);
  SetLength(keys, 0);

  // 2) Yeni satirlari uret: her satir icin yeni sema dizisini olustur
  SetLength(newRows, Length(pks));
  SetLength(newNulls, Length(pks));
  for i := 0 to High(pks) do
  begin
    SetLength(newRows[i], Length(T.Cols));
    SetLength(newNulls[i], Length(T.Cols));
    for j := 0 to High(T.Cols) do
    begin
      newRows[i][j] := '';
      newNulls[i][j] := True;   // asmap[j] < 0 -> yeni sutun: NULL
      sj := asmap[j];
      if (sj >= 0) and (sj < Length(oldRows[i])) then
      begin
        newRows[i][j] := oldRows[i][sj];
        newNulls[i][j] := (sj < Length(oldNulls[i])) and oldNulls[i][sj];
      end;
    end;
    // M10: ALTER TABLE ADD COLUMN GENERATED icin mevcut satiri hesapla.
    VDbApplyGenerated(T, newRows[i]);
    for j := 0 to High(T.Cols) do
    begin
      if T.Cols[j].Generated or (T.Cols[j].Identity <> 0) then
        newNulls[i][j] := False
      // numerik/metin-disi kolonda '' gecerli deger degil: NULL kalsin
      else if (newRows[i][j] = '') and (T.Cols[j].Ctype <> VCT_STR) then
        newNulls[i][j] := True;
      if newNulls[i][j] then AnyNull := True;
    end;
  end;

  ownBatch := not FKvB.InBatch;
  if ownBatch then FKvB.BeginBatch;
  try
    for i := 0 to High(oldKeys) do
    begin
      // F1-8: silmeden once hash'in gercekten bu satiri gosterdigini dogrula.
      if FKvB.Get(oldKeys[i], b) then
      begin
        if not DecodeRow(b, exTid, exPk, exVals) then
          raise EVDbException.CreateFmt(ecCorrupt,
            'VDb: hash ile isaretlenen satir bozuk (tablo=%s, pk=%s)', [T.Name, pks[i]]);
        if (exTid <> T.TableId) or (exPk <> pks[i]) then
          raise EVDbException.CreateFmt(ecHashCollision, 'VDb: hash carpismasi (tablo=%s, pk=%s)', [T.Name, pks[i]]);
      end;
      FKvB.Delete(oldKeys[i]);
    end;
    for i := 0 to High(pks) do
    begin
      nb := EncodeRowEx(T.TableId, pks[i], T, newRows[i], newNulls[i]);
      FKvB.Put(VDbHashKey(T.Name, pks[i]), nb);
    end;
    if ownBatch then
    begin
      FKvB.CommitBatch;
      { SKILL22 §2 (P1-A): commit siniri -> undo gunlugu bosaltilir. }
      IdxUndoBoundary;
    end;
  except
    if ownBatch then AbortBatch;
    raise;
  end;
end;

{ ------------------------------------------------------------ ALTER TABLE }

function TVTableDb.SqlTypeToCtype(const S: string): Byte;
begin
  Result := VDbTypeFromName(S);
end;

procedure TVTableDb.RewriteTableRows(const T: TTableDef; const asmap: TIntArray;
  const Pks: TStrArray; const Rows: TStrMatrix;
  const SrcNulls: TNullMatrix; out AnyNull: Boolean);
// RewriteTable'in satirlar ONCEDEN hazirlandigi varyant (ALTER COLUMN
// TYPE: satirlar yeni tipe gore normallenmis gelir).
// F-49 (2c): SrcNulls = kaynak satirlarin NULL maskesi (bilinmiyorsa nil ->
// eski metin kurali: '' = NULL). AnyNull = yeni tabloda en az bir NULL kaldi.
var
  newRows: TStrMatrix;
  newNulls: TNullMatrix;
  nb: TBytes;
  i, j, sj: Integer;
  ownBatch: Boolean;
  b: TBytes;
  exTid: Word;
  exPk: string;
  exVals: TStrArray;
  maskOk: Boolean;
begin
  AnyNull := False;
  maskOk := Length(SrcNulls) = Length(Pks);
  if maskOk then
    for i := 0 to High(SrcNulls) do
      if Length(SrcNulls[i]) < Length(Rows[i]) then
      begin maskOk := False; Break; end;
  SetLength(newRows, Length(Pks));
  SetLength(newNulls, Length(Pks));
  for i := 0 to High(Pks) do
  begin
    SetLength(newRows[i], Length(T.Cols));
    SetLength(newNulls[i], Length(T.Cols));
    for j := 0 to High(T.Cols) do
    begin
      newRows[i][j] := '';
      newNulls[i][j] := True;   // asmap[j] < 0 -> yeni sutun: NULL
      sj := asmap[j];
      if (sj >= 0) and (sj < Length(Rows[i])) then
      begin
        newRows[i][j] := Rows[i][sj];
        if maskOk then
          newNulls[i][j] := (sj < Length(SrcNulls[i])) and SrcNulls[i][sj]
        else
          newNulls[i][j] := Rows[i][sj] = '';
      end;
    end;
    // M10: mevcut satirlarda GENERATED degerlerini yeniden hesapla.
    VDbApplyGenerated(T, newRows[i]);
    for j := 0 to High(T.Cols) do
    begin
      if T.Cols[j].Generated or (T.Cols[j].Identity <> 0) then
        newNulls[i][j] := False
      else if (newRows[i][j] = '') and (T.Cols[j].Ctype <> VCT_STR) then
        newNulls[i][j] := True;
      if newNulls[i][j] then AnyNull := True;
    end;
  end;
  ownBatch := not FKvB.InBatch;
  if ownBatch then FKvB.BeginBatch;
  try
    for i := 0 to High(Pks) do
    begin
      // F1-8: silmeden once hash'in gercekten bu satiri gosterdigini dogrula.
      if FKvB.Get(VDbHashKey(T.Name, Pks[i]), b) then
      begin
        if not DecodeRow(b, exTid, exPk, exVals) then
          raise EVDbException.CreateFmt(ecCorrupt,
            'VDb: hash ile isaretlenen satir bozuk (%s, %s)', [T.Name, Pks[i]]);
        if (exTid <> T.TableId) or (exPk <> Pks[i]) then
          raise EVDbException.CreateFmt(ecHashCollision, 'VDb: hash carpismasi (%s, %s)', [T.Name, Pks[i]]);
      end;
      FKvB.Delete(VDbHashKey(T.Name, Pks[i]));
    end;
    for i := 0 to High(Pks) do
    begin
      nb := EncodeRowEx(T.TableId, Pks[i], T, newRows[i], newNulls[i]);
      FKvB.Put(VDbHashKey(T.Name, Pks[i]), nb);
    end;
    if ownBatch then
    begin
      FKvB.CommitBatch;
      { SKILL22 §2 (P1-A): commit siniri -> undo gunlugu bosaltilir. }
      IdxUndoBoundary;
    end;
  except
    if ownBatch then AbortBatch;
    raise;
  end;
end;

procedure TVTableDb.CloneDef(const Src: TTableDef; out Dst: TTableDef);
// DERIN KOPYA. TTableDef icinde yonlendirilmis diziler (Cols/Idx/Fks/
// Checks) var; sadece 'nt := t' yazmak onlari PAYLASIR. Sonra
// nt.Idx[i].Col := ... yazimi t'yi de bozuyor (sema + bellek uyumsuz,
// access violation). Bu yuzden her alan ayri ayri kopyalanir.
var
  i, j: Integer;
begin
  Dst.TableId := Src.TableId;
  Dst.Name := Src.Name;
  Dst.PkIndex := Src.PkIndex;
  Dst.AutoInc := Src.AutoInc;
  // F-49 (2c): NULL bayragi da tasinmali; aksi halde ALTER sonrasi tablo
  // "NULL yok" sanilir ve metin-only hizli yollar gercek '' ile NULL'i
  // karistirabilir.
  Dst.HasNulls := Src.HasNulls;
  // DIKKAT (F-33/F-34): bu dort alan ONCEDEN kopyalanmiyordu. ALTER TABLE
  // her zaman CloneDef uzerinden yeni sema urettigi icin bir tabloya
  // "ALTER TABLE ... DROP COLUMN" uygulaninca IsView bayragi COZULMEMIS
  // bir deger aliyordu; normal tablo "view" saniliyor ve
  // "view uzerine INSERT yapilamaz (guncellenemez view): di" hatasi
  // veriyordu. Eksik alan = sessiz veri bozulmasi.
  Dst.IsView := Src.IsView;
  Dst.IsMaterializedView := Src.IsMaterializedView;
  Dst.SelectStmt := Src.SelectStmt;
  Dst.SelectText := Src.SelectText;
  SetLength(Dst.Cols, Length(Src.Cols));
  for i := 0 to High(Src.Cols) do Dst.Cols[i] := Src.Cols[i];
  SetLength(Dst.Idx, Length(Src.Idx));
  for i := 0 to High(Src.Idx) do Dst.Idx[i] := Src.Idx[i];
  SetLength(Dst.Fks, Length(Src.Fks));
  for i := 0 to High(Src.Fks) do Dst.Fks[i] := Src.Fks[i];
  SetLength(Dst.Checks, Length(Src.Checks));
  for i := 0 to High(Src.Checks) do
  begin
    SetLength(Dst.Checks[i], Length(Src.Checks[i]));
    for j := 0 to High(Src.Checks[i]) do
      Dst.Checks[i][j] := Src.Checks[i][j];
  end;
end;

procedure TVTableDb.FixCheckCols(var T: TTableDef; const asmap: TIntArray);
// CHECK kosullarindaki KOLON INDEKSLERI eski semaya gore yazilmis.
// Sema degisince (ekleme/drop/rename) yeniden eslenir. Silinen kolona
// bagli CHECK kosulu kaldirilir.
var
  i, j, n: Integer;
  keep: array of Boolean;
  g: TWhereGroup;
begin
  SetLength(keep, Length(T.Checks));
  for i := 0 to High(T.Checks) do
  begin
    keep[i] := True;
    for j := 0 to High(T.Checks[i]) do
    begin
      n := asmap[T.Checks[i][j].Col];
      if n < 0 then keep[i] := False
      else T.Checks[i][j].Col := n;
    end;
  end;
  n := 0;
  for i := 0 to High(T.Checks) do
    if keep[i] then Inc(n);
  SetLength(g, 0);
  if n > 0 then
  begin
    SetLength(T.Checks, n);
    n := 0;
    for i := 0 to High(keep) do
      if keep[i] then
      begin
        T.Checks[n] := T.Checks[i];
        Inc(n);
      end;
  end
  else
    SetLength(T.Checks, 0);
end;

procedure TVTableDb.AlterAddColumn(const Table: string; const Col: TColDef;
  const After: string; const HasDef: Boolean; const DefVal: string);
var
  t, nt: TTableDef;
  amap: TIntArray;
  i, j, pos, nOld: Integer;
  ownDdl: Boolean;
  c2: TColDef;
  v: string;
  pks: TStrArray;
  rows: TStrMatrix;
  anyNull: Boolean;
begin
  t := GetTable(Table);
  nOld := Length(t.Cols);
  if FindCol(t, Col.Name) >= 0 then
    raise EVDbException.Create(ecColumnExists, 'kolon var: ' + Col.Name);
  if Trim(Col.Name) = '' then raise EVDbException.Create(ecInvalidName, 'kolon adi bos olamaz');
  if Col.Identity <> 0 then
    raise EVDbException.Create(ecUnsupported,
      'mevcut tabloya IDENTITY kolonu eklenmesi desteklenmiyor: ' + Col.Name);
  c2 := Col;
  c2.Name := VDbNorm(Col.Name);
  if c2.Encrypted then
  begin
    if not (c2.Ctype in [VCT_STR, VCT_DATE, VCT_DATETIME, VCT_TIME,
      VCT_BLOB]) then
      raise EVDbException.Create(ecInvalidArgument,
        'yalnizca metin/BLOB kolonu sifrelenebilir: ' + c2.Name);
    CheckColEncryption;
    c2.ColKeyId := FKvB.EnsureColumnKey;
  end;
  // DEFAULT tip dogrulugu
  v := '';
  if HasDef and (DefVal <> '') then
  begin
    v := VDbNormValue(c2.Ctype, DefVal, c2.Prec, c2.Scale);
    if (c2.VecDim > 0) and (not VDbVectorDimOK(v, c2.VecDim)) then
      raise EVDbException.CreateFmt(ecTypeMismatch,
        'VECTOR(%d) varsayilani gecersiz: %s', [c2.VecDim, Col.Name]);
  end;
  c2.HasDef := HasDef;
  c2.Def := v;

  // F1-7: NOT NULL kontrolu REWRITETABLE'DAN ONCE yapilir.
  // Yeni kolon mevcut satirlarda NULL kalir; NOT NULL + (DEFAULT yok/bos)
  // ile dolu tabloda tum satirlar NULL icin constraint'i ihlal eder.
  if c2.NotNull and (not HasDef or (DefVal = '')) then
  begin
    SetLength(pks, 0); SetLength(rows, 0);
    ScanRows(t.Name, pks, rows);
    if Length(rows) > 0 then
      raise EVDbException.Create(ecNotNullViolation,
        'NOT NULL eklenemez: mevcut satirlar NULL kalir (' +
        t.Name + ', ' + IntToStr(Length(rows)) + ' satir)');
  end;

  CloneDef(t, nt);
  // konum: AFTER kolon varsa hemen sonrasi, yoksa sona ekle
  pos := nOld;
  if After <> '' then
  begin
    pos := FindCol(t, After);
    if pos < 0 then raise EVDbException.Create(ecColumnNotFound, 'kolon yok: ' + After);
    Inc(pos);
  end;
  SetLength(nt.Cols, nOld + 1);
  for i := 0 to pos - 1 do nt.Cols[i] := t.Cols[i];
  nt.Cols[pos] := c2;
  for i := pos to nOld - 1 do nt.Cols[i + 1] := t.Cols[i];
  if nt.PkIndex >= pos then Inc(nt.PkIndex);

  // eski sutunlar ayni sirada kalir
  SetLength(amap, Length(nt.Cols));
  for i := 0 to High(amap) do
    if i < pos then amap[i] := i
    else if i = pos then amap[i] := -1   // yeni sutun: NULL
    else amap[i] := i - 1;

  // index konumlarini kaydir (yeni sutundan sonraki)
  for i := 0 to High(nt.Idx) do
    if nt.Idx[i].Col >= pos then Inc(nt.Idx[i].Col);
  FixCheckCols(nt, amap);

  // F2-9: DDL ATOMIKLIGI. Veri yeniden kodlamasi ile sema yazimi ARTIK
  // AYRI AYRI fsync EDILIYORDU: veri commit -> sema commit arasinda
  // crash olursa tablo yeni duzenli veri + eski sema ile kalir ve
  // okunamaz hale gelir. Artik ikisi TEK batch'te: veri + sema tek
  // fsync ile birlikte kalici olur. Basarisizlikta AbortBatch hem
  // veriyi hem semayi geri alir.
  ownDdl := not FKvB.InBatch;
  if ownDdl then BeginBatch;
  try
    RewriteTable(nt, amap, anyNull);
    if anyNull then nt.HasNulls := True;
    FTables.AddOrSetValue(nt.Name, nt);
    MarkSchema;
    if ownDdl then CommitBatch;
  except
    if ownDdl then
      try AbortBatch; except end;   // B-6: asil hatayi maskeleme
    raise;
  end;
end;

procedure TVTableDb.AlterDropColumn(const Table, Column: string);
var
  t, nt: TTableDef;
  amap: TIntArray;
  i, j, ci, nOld: Integer;
  ownDdl: Boolean;
  kv: TPair<string, TTableDef>;
  nm: string;
  anyNull: Boolean;
begin
  t := GetTable(Table);
  nOld := Length(t.Cols);
  ci := FindCol(t, Column);
  if ci < 0 then raise EVDbException.Create(ecColumnNotFound, 'kolon yok: ' + Column);
  // F2-22: PkIndex<0 ise PK tanimlanmamis; koruma uygulanmaz.
  if (t.PkIndex >= 0) and (ci = t.PkIndex) then
    raise EVDbException.Create(ecUnsupported, 'PK kolonu dusurulemez');
  if nOld <= 1 then
    raise EVDbException.Create(ecUnsupported, 'son kolon dusurulemez');
  // bu kolona FK referansi var mi?
  nm := VDbNorm(Table);
  for kv in FTables do
  begin
    if kv.Key = nm then Continue;
    for j := 0 to High(kv.Value.Fks) do
      if (kv.Value.Fks[j].RefTable = nm) and
         (FindCol(t, kv.Value.Fks[j].RefCol) = ci) then
        raise EVDbException.CreateFmt(ecForeignKeyViolation, 'kolon FK hedefi: %s.%s kullaniliyor',
          [kv.Key, kv.Value.Fks[j].RefCol]);
  end;

  CloneDef(t, nt);
  SetLength(nt.Cols, nOld - 1);
  for i := 0 to ci - 1 do nt.Cols[i] := t.Cols[i];
  for i := ci + 1 to nOld - 1 do nt.Cols[i - 1] := t.Cols[i];
  if nt.PkIndex > ci then Dec(nt.PkIndex);

  SetLength(amap, nOld - 1);
  for i := 0 to High(amap) do
    if i < ci then amap[i] := i else amap[i] := i + 1;

  // Bu kolonu iceren indeks(ler)i kaldir.
  // F2-11: ONCEDEN yalniz `Idx[i].Col = ci` (tek kolonlu indeks) bakiliyordu;
  //  - cok kolonlu indeks bu kolonu iceriyorsa GORULMUYORDU ve o indeks
  //    yanlis Col konumuyla birakiyordu,
  //  - kaldirilan indeksin BEKLEYEN islemleri (FIdxOps), tip bilgisi
  //    (FIdxCtype) ve UNIQUE haritasi (FIdxUniq) TEMIZLENMIYORDU; sonraki
  //    bir ayni konumlu indeks eski bekleyenleri miras aliyordu.
  j := -1;
  for i := 0 to High(nt.Idx) do
    if IdxHasCol(nt, i, ci) then begin j := i; Break; end;
  if j >= 0 then
  begin
    // F2-11: bekleyen indeks islemlerini de at
    FIdxCs.Enter;   // B-02
    try
    for i := 0 to High(nt.Idx) do
      if IdxHasCol(nt, i, ci) then
      begin
        DropIdxPend(IdxKey(t.TableId, nt.Idx[i].Col));
        FMemIdx.Remove(IdxKey(t.TableId, nt.Idx[i].Col));
        DropMemIdxStamp(IdxKey(t.TableId, nt.Idx[i].Col));
        if FSkipIdx.ContainsKey(IdxKey(t.TableId, nt.Idx[i].Col)) then
        begin
          FSkipIdx[IdxKey(t.TableId, nt.Idx[i].Col)]._Release;   // R1
          FSkipIdx.Remove(IdxKey(t.TableId, nt.Idx[i].Col));
        end;
      end;
    finally
      FIdxCs.Leave;
    end;
    { B-1: kolonu iceren TUM indeksler tek geciste kaldirilir. ONCEDEN
      yalnizca ilk bulunan siliniyordu; kalan indeksler ci'ye isaret
      etmeye devam ediyor ve SaveSchema sinir disi okuyordu (sema
      sessizce bozuluyordu). }
    i := 0;
    while i <= High(nt.Idx) do
      if IdxHasCol(nt, i, ci) then
      begin
        for j := i to High(nt.Idx) - 1 do nt.Idx[j] := nt.Idx[j + 1];
        SetLength(nt.Idx, Length(nt.Idx) - 1);
      end
      else
        Inc(i);
    { Kalan indeksler dusurulen kolonu icermez; yalnizca bundan sonraki
      konumlar bir azalir. }
    for i := 0 to High(nt.Idx) do
    begin
      if nt.Idx[i].Col > ci then Dec(nt.Idx[i].Col);
      if Length(nt.Idx[i].Cols) > 0 then
        for j := 0 to High(nt.Idx[i].Cols) do
          if nt.Idx[i].Cols[j] > ci then Dec(nt.Idx[i].Cols[j]);
    end;
  end
  else
    for i := 0 to High(nt.Idx) do
    begin
      if nt.Idx[i].Col > ci then Dec(nt.Idx[i].Col);
      if Length(nt.Idx[i].Cols) > 0 then
        for j := 0 to High(nt.Idx[i].Cols) do
          if nt.Idx[i].Cols[j] > ci then Dec(nt.Idx[i].Cols[j]);
    end;
  // FK'larin KAYNAK kolonu ise: o FK gecersiz olurdu -> hata.
  // (NOT: mesajda nt.Fks kullanilir; t.Fks yazilirsa yanlis tablo adi
  //  bildirilir.)
  for i := 0 to High(nt.Fks) do
    if nt.Fks[i].Col = ci then
      raise EVDbException.CreateFmt(ecForeignKeyViolation,
        'FK kaynak kolonu dusurulemez: %s.%s', [nt.Name, nt.Fks[i].RefTable]);
  FixCheckCols(nt, amap);

  // F2-9: veri + sema tek batch'te (bkz. AlterAddColumn). Bu yol
  // sarmalamadan kalmisti: veri commit -> sema commit arasinda crash
  // olursa tablo yeni duzenli veri + eski sema ile kalirdi.
  ownDdl := not FKvB.InBatch;
  if ownDdl then BeginBatch;
  try
    RewriteTable(nt, amap, anyNull);
    if anyNull then nt.HasNulls := True;
    FTables.AddOrSetValue(nt.Name, nt);
    MarkSchema;
    if ownDdl then CommitBatch;
  except
    if ownDdl then
      try AbortBatch; except end;   // B-6: asil hatayi maskeleme
    raise;
  end;
end;

procedure TVTableDb.AlterRenameColumn(const Table, OldName, NewName: string);
var
  t, nt: TTableDef;
  amap: TIntArray;
  i, ci: Integer;
  ownDdl: Boolean;
  nn: string;
  anyNull: Boolean;
begin
  t := GetTable(Table);
  ci := FindCol(t, OldName);
  if ci < 0 then raise EVDbException.Create(ecColumnNotFound, 'kolon yok: ' + OldName);
  if Trim(NewName) = '' then raise EVDbException.Create(ecInvalidName, 'yeni ad bos olamaz');
  nn := VDbNorm(NewName);
  if nn = VDbNorm(OldName) then Exit; // degisiklik yok
  if FindCol(t, nn) >= 0 then raise EVDbException.Create(ecColumnExists, 'kolon var: ' + NewName);
  CloneDef(t, nt);
  nt.Cols[ci].Name := nn;
  // CHECK/Idx/FK referanslari KOLON ADIYLA bagli, indeks degismiyor
  SetLength(amap, Length(t.Cols));
  for i := 0 to High(amap) do amap[i] := i;
  // isim degisince satirlar da degisir -> yeniden kodla
  // F2-9: veri + sema tek batch'te (bkz. AlterAddColumn).
  ownDdl := not FKvB.InBatch;
  if ownDdl then BeginBatch;
  try
    RewriteTable(nt, amap, anyNull);
    if anyNull then nt.HasNulls := True;
    FTables.AddOrSetValue(nt.Name, nt);
    MarkSchema;
    if ownDdl then CommitBatch;
  except
    if ownDdl then
      try AbortBatch; except end;   // B-6: asil hatayi maskeleme
    raise;
  end;
end;
procedure TVTableDb.AlterColumnType(const Table, Column, NewType: string);
var
  t, nt: TTableDef;
  amap: TIntArray;
  i, ci, nc, ndim: Integer;
  nprec, nscale: Byte;
  ownDdl: Boolean;
  pks: TStrArray;
  rows: TStrMatrix;
  v: string;
  p2: TStrArray;
  rowNulls: TNullMatrix;
  nullOk, anyNull: Boolean;
begin
  t := GetTable(Table);
  ci := FindCol(t, Column);
  if ci < 0 then raise EVDbException.Create(ecColumnNotFound, 'kolon yok: ' + Column);
  // F2-10: PK kolonunun tipi DEGISTIRILEMEZ. Satir anahtari dosyada
  // metin olarak saklanir; tip cevirisi PK'yi donusturebilir (veya
  // ceviremez). Normalde zaten 'UPDATE PK guncellenemez' kurali var,
  // ama ALTER bu kalkani atlayarak PK'i baska bir tipe cevirebiliyordu.
  // F2-22: PkIndex<0 ise PK tanimlanmamis; koruma uygulanmaz.
  if (t.PkIndex >= 0) and (ci = t.PkIndex) then
    raise EVDbException.Create(ecUnsupported,
      'PK kolonunun tipi degistirilemez: ' + t.Name + '.' + t.Cols[ci].Name);
  nc := SqlTypeToCtype(NewType);
  ndim := VDbVectorDimFromName(NewType);
  { SKILL14: DECIMAL(p,s) hedefinde yeni hassasiyet/olcek de uygulanir. }
  nprec := 0;
  nscale := 0;
  if nc = VCT_DECIMAL then
    VDbDecSpecFromName(NewType, nprec, nscale);
  if (nc = t.Cols[ci].Ctype) and (ndim = t.Cols[ci].VecDim) and
     ((nc <> VCT_DECIMAL) or
      ((nprec = t.Cols[ci].Prec) and (nscale = t.Cols[ci].Scale))) then Exit;
  // R-22 Full: kolon tipi degisirken anahtar bicimi de degisebilir.
  // Surmekte olan CONCURRENTLY insalari ONCEDEN finalize et (AForce):
  // boylece tip degisikligi sonrasi kurulan indeksler guncel bicimle
  // insa edilir; yarida kalan (reopened-invalid) indeks ise kurulmaz.
  PollConcurrentIndexes(True);
  // NOT: tip degisince tum satirlar yeni tipe gore yeniden normallenir.
  // Donusturulemeyen deger hata verir (veri kaybi sessiz olmaz).
  SetLength(pks, 0); SetLength(rows, 0);
  ScanRowsEx(t.Name, pks, rows, rowNulls);
  nullOk := Length(rowNulls) = Length(rows);
  if not nullOk then SetLength(rowNulls, 0);
  for i := 0 to High(rows) do
  begin
    v := rows[i][ci];
    if v <> '' then
    begin
      try
        rows[i][ci] := VDbNormValue(nc, v, nprec, nscale);
      except
        on E: Exception do
          raise EVDbException.CreateFmt(ecTypeMismatch, 'tip degistirilemedi (satir %s, deger "%s"): %s',
            [pks[i], v, E.Message]);
      end;
      if (ndim > 0) and (not VDbVectorDimOK(rows[i][ci], ndim)) then
        raise EVDbException.CreateFmt(ecTypeMismatch,
          'tip degistirilemedi: VECTOR(%d) bekleniyor (satir %s)', [ndim, pks[i]]);
    end;
  end;
  CloneDef(t, nt);
  nt.Cols[ci].Ctype := nc;
  nt.Cols[ci].VecDim := ndim;
  { SKILL14: hedef DECIMAL(p,s) ise yeni p/s semaya yazilir; baska tipe
    geciste eski p/s artik anlamsizdir. }
  if nc = VCT_DECIMAL then
  begin
    nt.Cols[ci].Prec := nprec;
    nt.Cols[ci].Scale := nscale;
  end
  else
  begin
    nt.Cols[ci].Prec := 0;
    nt.Cols[ci].Scale := 0;
  end;
  if nt.Cols[ci].HasDef then
  begin
    nt.Cols[ci].Def := VDbNormValue(nc, nt.Cols[ci].Def,
      nt.Cols[ci].Prec, nt.Cols[ci].Scale);
    if (ndim > 0) and (nt.Cols[ci].Def <> '') and
       (not VDbVectorDimOK(nt.Cols[ci].Def, ndim)) then
      raise EVDbException.CreateFmt(ecTypeMismatch,
        'tip degistirilemedi: VECTOR(%d) varsayilani gecersiz', [ndim]);
  end;
  // F2-10: YENI tip altinda SATIRLAR yeniden dogrulanir. Once yalnizca
  // deger normallestiriliyordu; boylece mesela INTEGER -> TEXT sonrasi
  // CHECK (n > 5) veya FK hedefi degisikligi mevcut satirlari ihlal
  // ediyor olabiliyor ve sema yine de yaziliyordu (bozuk tablo).
  for i := 0 to High(rows) do
  begin
    if not VDbCheckOK(rows[i], nt.Checks) then
      raise EVDbException.CreateFmt(ecCheckViolation,
        'tip degistirilemedi: %s.%s CHECK ihlali (satir %s, sutun "%s")',
        [t.Name, t.Cols[ci].Name, pks[i], v]);
  end;
  // FK hedefi olarak kullaniliyorsa yeni tipte de ayni degerler aranir;
  // tip cevirisi degeri degistirdiyse cocuklarin isaretleri bozulur.
  if FindCol(t, Column) = ci then
  begin
    for i := 0 to High(t.Fks) do
      if (t.Fks[i].Col = ci) and (t.Fks[i].RefTable <> '') then
        raise EVDbException.CreateFmt(ecUnsupported,
          'FK kaynak kolonunun tipi degistirilemez: %s.%s (FK tanimi var)',
          [t.Name, t.Cols[ci].Name]);
  end;
  SetLength(amap, Length(t.Cols));
  for i := 0 to High(amap) do amap[i] := i;
  // F2-9: veri + sema tek batch'te (bkz. AlterAddColumn). Indeks
  // yeniden kurulumu da ayni batch icinde (veriden turetilir).
  ownDdl := not FKvB.InBatch;
  if ownDdl then BeginBatch;
  try
    // rows zaten normallestigine gore dogrudan yeniden kodla
    RewriteTableRows(nt, amap, pks, rows, rowNulls, anyNull);
    if anyNull then nt.HasNulls := True;
    FTables.AddOrSetValue(nt.Name, nt);
    MarkSchema;
    // index siralamasi degisebilir -> yeniden kur
    for i := 0 to High(nt.Idx) do
      if (nt.Idx[i].Col = ci) and not nt.Idx[i].Invalid then   // R-22
        BuildOneIndex(nt, i);
    if ownDdl then CommitBatch;
  except
    if ownDdl then
      try AbortBatch; except end;   // B-6: asil hatayi maskeleme
    raise;
  end;
end;

procedure TVTableDb.AlterSetDefault(const Table, Column: string;
  const HasDef: Boolean; const DefVal: string);
var
  t: TTableDef;
  ci: Integer;
begin
  t := GetTable(Table);
  ci := FindCol(t, Column);
  if ci < 0 then raise EVDbException.Create(ecColumnNotFound, 'kolon yok: ' + Column);
  t.Cols[ci].HasDef := HasDef;
  t.Cols[ci].Def := '';
  if HasDef then
  begin
    t.Cols[ci].Def := VDbNormValue(t.Cols[ci].Ctype, DefVal,
      t.Cols[ci].Prec, t.Cols[ci].Scale);
    if (t.Cols[ci].VecDim > 0) and (t.Cols[ci].Def <> '') and
       (not VDbVectorDimOK(t.Cols[ci].Def, t.Cols[ci].VecDim)) then
      raise EVDbException.CreateFmt(ecTypeMismatch,
        'VECTOR(%d) varsayilani gecersiz: %s',
        [t.Cols[ci].VecDim, t.Cols[ci].Name]);
  end;
  FTables.AddOrSetValue(t.Name, t);
  MarkSchema;
end;

procedure TVTableDb.AlterDropDefault(const Table, Column: string);
begin
  AlterSetDefault(Table, Column, False, '');
end;

procedure TVTableDb.AlterSetNotNull(const Table, Column: string; const On: Boolean);
var
  t: TTableDef;
  ci, i: Integer;
  pks: TStrArray;
  rows: TStrMatrix;
begin
  t := GetTable(Table);
  ci := FindCol(t, Column);
  if ci < 0 then raise EVDbException.Create(ecColumnNotFound, 'kolon yok: ' + Column);
  // PK her zaman NOT NULL'dur: NULL PK satiri olusturulamaz cunku
  // anahtar bos kalir. Kaldirmaya calisirsa reddet.
  // F2-22: PkIndex<0 ise PK yok; koruma uygulanmaz.
  if (not On) and (t.PkIndex >= 0) and (ci = t.PkIndex) then
    raise EVDbException.Create(ecNotNullViolation, 'PK kolonu NOT NULL olamaz');
  if On then
  begin
    // mevcut NULL satirlar varsa kurulamaz
    SetLength(pks, 0); SetLength(rows, 0);
    ScanRows(t.Name, pks, rows);
    for i := 0 to High(rows) do
      if rows[i][ci] = '' then
        raise EVDbException.Create(ecNotNullViolation, 'NOT NULL yapilamaz, NULL satirlar var (satir ' + pks[i] + ')');
  end;
  t.Cols[ci].NotNull := On;
  FTables.AddOrSetValue(t.Name, t);
  MarkSchema;
end;

procedure TVTableDb.AlterRenameTable(const OldName, NewName: string);
var
  t, nt: TTableDef;
  keys: TQWordArray;
  raw: TValArray;
  nv: TStrArray;
  nb: TBytes;
  ob: TBytes;
  tid: Word;
  otid: Word;
  opk: string;
  ovals: TStrArray;
  pk: string;
  i, j: Integer;
  ownBatch: Boolean;
  nn, old: string;
  kv: TPair<string, TTableDef>;
  t2: TTableDef;
  newPk: string;
begin
  old := VDbNorm(OldName);
  nn := VDbNorm(NewName);
  t := GetTable(old);
  if nn = old then Exit;
  if TableExists(nn) then raise EVDbException.Create(ecTableExists, 'tablo var: ' + NewName);
  if Trim(NewName) = '' then raise EVDbException.Create(ecInvalidName, 'yeni ad bos olamaz');

    // KEY tablo adi ile hashlendigi icin tum anahtarlar degismeli
    FKvB.ScanAll(keys, raw, t.TableId);   // R-26
  ownBatch := not FKvB.InBatch;
  if ownBatch then FKvB.BeginBatch;
  try
    for i := 0 to High(keys) do
    begin
      if keys[i] = VDB_SCHEMA_KEY then Continue;
      // F1-8: cozulemeyen satiri sessizce ATLAMAK eski adda orphan
      // birakir; bozuk veri olarak bildir.
      if not DecodeRow(raw[i], tid, pk, nv) then
        raise EVDbException.CreateFmt(ecCorrupt,
          'VDb: rename sirasinda bozuk satir (tablo=%s, key=%d)', [old, i]);
      if tid <> t.TableId then Continue;
      FKvB.Delete(keys[i]);
      nb := EncodeRow(tid, pk, t, nv);
      // F1-8: yeni hash baska bir satira aitse Put sessizce onu ezer.
      if FKvB.Get(VDbHashKey(nn, pk), ob) then
        if DecodeRow(ob, otid, opk, ovals) and
           ((otid <> t.TableId) or (opk <> pk)) then
          raise EVDbException.CreateFmt(ecHashCollision,
            'VDb: hash carpismasi (tablo=%s, pk=%s)', [nn, pk]);
      FKvB.Put(VDbHashKey(nn, pk), nb);
    end;
    if ownBatch then
    begin
      FKvB.CommitBatch;
      { SKILL22 §2 (P1-A): commit siniri -> undo gunlugu bosaltilir. }
      IdxUndoBoundary;
    end;
  except
    if ownBatch then AbortBatch;
    raise;
  end;

  // sema: cocuk FK referanslarini guncelle
  CloneDef(t, nt);
  nt.Name := nn;
  for kv in FTables do
  begin
    if kv.Key = old then Continue;
    t2 := kv.Value;
    for j := 0 to High(t2.Fks) do
      if t2.Fks[j].RefTable = old then
      begin
        t2.Fks[j].RefTable := nn;
        FTables.AddOrSetValue(kv.Key, t2);
      end;
  end;
  IntentDrop(old);    // sema korumasi: eski ad kayboldu, kasitli
  FTables.Remove(old);
  FTables.AddOrSetValue(nn, nt);
  FById.Remove(t.TableId);
  FById.Add(t.TableId, nn);
  MarkSchema;
end;

procedure TVTableDb.FreeIdxPend;
// Bekleyen indeks tamponlarini serbest birakir.
var
  i: Integer;
  k: Int64;
  l: TList<TIdxOp>;
begin
  FIdxCs.Enter;   // B-02
  try
  if FIdxDirty = nil then Exit;
  for i := 0 to FIdxDirty.Count - 1 do
  begin
    k := FIdxDirty[i];
    if FIdxOps.TryGetValue(k, l) then
    begin
      l.Free;
      FIdxOps.Remove(k);
    end;
  end;
  FIdxOps.Clear;
  FIdxCtype.Clear;
  FreeIdxUniqMaps;
  ClearDirty;            // R2-B-4: tek temizleme noktasi
  finally
    FIdxCs.Leave;
  end;
end;

// Satir Pk'sini tek dize anahtarina cevirir (tampon ici; diskte tutulmaz).
function TVTableDb.IdxOpTag(const Pk: string): string;
begin
  Result := Pk;
end;

function TVTableDb.IdxTDefByKey(const k: Int64; out ColIdx: Integer): TTableDef;
// Indeks anahtarindan (tablo, ilk kolon) cozdurur
var
  nm: string;
  j: Integer;
begin
  ColIdx := -1;
  Result.TableId := 0;
  Result.Name := '';
  Result.Cols := nil;
  Result.Idx := nil;
  Result.Fks := nil;
  Result.Checks := nil;
  // F2-22: PK yok varsayilani
  Result.PkIndex := -1;
  Result.AutoInc := 0;
  if not FById.TryGetValue(Word(k shr 32), nm) then Exit;
  Result := GetTable(nm);
  ColIdx := Integer(LongWord(k and $FFFFFFFF));
  // F-17: PARTIAL indeksler sentetik no ile adreslenir (0x4000 + IdxPos).
  // ColIdx cikisi "ilk kolon" bekledigi icin indeks konumundan cozulur.
  if ColIdx >= 16384 then
  begin
    j := ColIdx - 16384;
    if (j >= 0) and (j <= High(Result.Idx)) then
      ColIdx := Result.Idx[j].Col
    else
      ColIdx := -1;
  end;
end;

function TVTableDb.IdxPosOfKey(const k: Int64): Integer;
// F-17: anahtardan indeks KONUMUNU cozdurur (partial sentetik adres de).
// -1 = bulunamadi.
var
  nm: string;
  t: TTableDef;
  raw, j: Integer;
begin
  Result := -1;
  if not FById.TryGetValue(Word(k shr 32), nm) then Exit;
  t := GetTable(nm);
  raw := Integer(LongWord(k and $FFFFFFFF));
  // F-17/F-18: sentetik adresler
  //   16384 + pos -> partial indeks
  //   32768 + pos -> ifade indeksi
  if raw >= 32768 then
  begin
    j := raw - 32768;
    if (j >= 0) and (j <= High(t.Idx)) then Result := j;
    Exit;
  end;
  if raw >= 16384 then
  begin
    j := raw - 16384;
    if (j >= 0) and (j <= High(t.Idx)) then Result := j;
    Exit;
  end;
  for j := 0 to High(t.Idx) do
    if t.Idx[j].Col = raw then
    begin
      Result := j;
      Exit;
    end;
end;

function TVTableDb.IdxNPartsByKey(const k: Int64): Integer;
var
  t: TTableDef;
  ci, j: Integer;
begin
  Result := 1;
  j := IdxPosOfKey(k);
  if j < 0 then Exit;
  t := IdxTDefByKey(k, ci);
  if t.Idx[j].ExprText <> '' then Exit(1);   // F-18: ifade indeksi tek parca
  if Length(t.Idx[j].Cols) > 0 then Result := Length(t.Idx[j].Cols);
end;

function TVTableDb.IdxCtypesByKey(const k: Int64): TByteArray;
var
  t: TTableDef;
  ci, j, i: Integer;
  cols: TIntArray;
begin
  j := IdxPosOfKey(k);
  if j < 0 then Exit;
  t := IdxTDefByKey(k, ci);
  if t.Idx[j].ExprText <> '' then
  begin
    // F-18: ifade indeksi TEK parcalidir
    SetLength(Result, 1);
    Result[0] := IdxCtypeOfPos(t, j);
    Exit;
  end;
  cols := IdxColsOf(t, j);
  SetLength(Result, Length(cols));
  for i := 0 to High(cols) do
    Result[i] := t.Cols[cols[i]].Ctype;
end;

// ================== SKILL22 §2 (P1-A): INDEKS UNDO GUNLUGU ===============
//
// SORUN: AbortBatch her indeksi BuildOneIndex ile VERIDEN yeniden kuruyordu.
// 1M satirda tek satirlik UPDATE + ROLLBACK ~40 s suruyordu (SQLite: ~11 us).
//
// COZUM: batch boyunca skiplist ve unique haritasina yapilan HER mutasyon
// tersinir bir kayit olarak gunluge yazilir; ROLLBACK bu kayitlari TERSTEN
// uygular. Tam yeniden insa YALNIZ gunluk gecersizse yapilir (DDL, savepoint,
// bellek siniri, beklenmeyen istisna). Boylece "yarim rollback" olusmaz:
// guvenli yol her zaman tam ve dogru indeks uretir.

procedure TVTableDb.IdxUndoClear;
begin
  FIdxUndoCount := 0;
  SetLength(FIdxUndo, 0);
  FIdxUndoValid := True;
end;

procedure TVTableDb.IdxUndoBoundary;
begin
  FIdxCs.Enter;
  try
    IdxUndoClear;
  finally
    FIdxCs.Leave;
  end;
end;

{ Gunluk guvenilir DEGIL: bundan sonra AbortBatch tam yeniden insa yapar.
  Kayitlar da bosaltilir (bellek geri verilir). }
procedure TVTableDb.IdxUndoInvalidate;
begin
  FIdxUndoCount := 0;
  SetLength(FIdxUndo, 0);
  FIdxUndoValid := False;
end;

procedure TVTableDb.IdxUndoAdd(AKind: Byte; AKeyPos: Int64;
  const AKey, APk, ACov, APrevPk: string; AHadPrev: Boolean);
var
  cap: Integer;
begin
  if not FIdxUndoValid then Exit;
  { KURAL: yalniz ACIK batch icinde yapilan degisiklikler geri alinabilir.
    Commit'ten SONRA tembel uygulanan bekleyen islemler (FlushIdxPending)
    commit edilmis veriye aittir; bunlar gunluge YAZILMAZ, aksi halde
    sonraki bir ROLLBACK commit'li veriyi geri alirdi. }
  if not FKvB.InBatch then Exit;
  if FIdxUndoCount >= VDB_IDX_UNDO_MAX then
  begin
    { Bellek siniri: sessizce yanlis geri alma yerine guvenli yola gec. }
    IdxUndoInvalidate;
    Exit;
  end;
  if FIdxUndoCount >= Length(FIdxUndo) then
  begin
    cap := Length(FIdxUndo);
    if cap = 0 then
      cap := 256
    else
      cap := cap * 2;
    if cap > VDB_IDX_UNDO_MAX then
      cap := VDB_IDX_UNDO_MAX;
    SetLength(FIdxUndo, cap);
  end;
  FIdxUndo[FIdxUndoCount].Kind := AKind;
  FIdxUndo[FIdxUndoCount].KeyPos := AKeyPos;
  FIdxUndo[FIdxUndoCount].Key := AKey;
  FIdxUndo[FIdxUndoCount].Pk := APk;
  FIdxUndo[FIdxUndoCount].Cov := ACov;
  FIdxUndo[FIdxUndoCount].PrevPk := APrevPk;
  FIdxUndo[FIdxUndoCount].HadPrev := AHadPrev;
  Inc(FIdxUndoCount);
end;

function TVTableDb.IdxUndoApply(ATouched: TList<Int64>): Boolean;
var
  i: Integer;
  sk: TIdxSkip;
  m: TDictionary<string, string>;
begin
  Result := True;
  for i := FIdxUndoCount - 1 downto 0 do
  begin
    if (ATouched <> nil) and (ATouched.IndexOf(FIdxUndo[i].KeyPos) < 0) then
      ATouched.Add(FIdxUndo[i].KeyPos);
    case FIdxUndo[i].Kind of
      0: begin   // SKIP_ADDED -> geri al: cikar
        if FSkipIdx.TryGetValue(FIdxUndo[i].KeyPos, sk) then
          sk.Remove(FIdxUndo[i].Key, FIdxUndo[i].Pk)
        else
          Result := False;
      end;
      1: begin   // SKIP_REMOVED -> geri al: eski girdiyi AYNEN koy
        if FSkipIdx.TryGetValue(FIdxUndo[i].KeyPos, sk) then
          sk.Add(FIdxUndo[i].Key, FIdxUndo[i].Pk, FIdxUndo[i].Cov)
        else
          Result := False;
      end;
      2: begin   // UNIQ_SET -> geri al: onceki sahibi geri yaz / girisi sil
        if FIdxUniq.TryGetValue(FIdxUndo[i].KeyPos, m) then
        begin
          if FIdxUndo[i].HadPrev then
            m.AddOrSetValue(FIdxUndo[i].Key, FIdxUndo[i].PrevPk)
          else
            m.Remove(FIdxUndo[i].Key);
        end;
      end;
    end;
    { Bellek: string alanlarini hemen birak (gunluk buyuk olabilir). }
    FIdxUndo[i].Key := '';
    FIdxUndo[i].Pk := '';
    FIdxUndo[i].Cov := '';
    FIdxUndo[i].PrevPk := '';
  end;
  FIdxUndoCount := 0;
  SetLength(FIdxUndo, 0);
end;

procedure TVTableDb.FlushIdxPending(const k: Int64; ACommit: Boolean);
// Bekleyen islemleri TEK seferde uygular: filtrele, ekle, sirala.
//
// KURGU: tampon bir "fark listesi" DEGIL, satir basina GUNCEL DURUM
// listesidir:
//   op.IsDel = False -> satirin indeks anahtari artik op.Key
//   op.IsDel = True  -> satir indeksden tamamen kalkiyor
// Ayni Pk icin birden fazla op olabilir; SON op gecerlidir. Boylece
// (a) islem sirasi ve (b) eski degerin dogru bilinmesi onemsizdir ve her
// satir icin TAM OLARAK BIR girdi garanti edilir -> indeks veriden
// bagimsiz olarak kendini tutarli tutar (mukerrer/eksik girdi imkansiz).
const
  SKIP_DROP_MIN = 256;
  SKIP_RETIRE_MAX = 4;
var
  ops: TList<TIdxOp>;
  e: TIdxEntries;
  oldSkip: TIdxSkip;
  lastOp: TDictionary<string, TIdxOp>;    // pk -> son durum
  oldKeys: TDictionary<string, string>;   // pk -> committed eski anahtar
  sk: TIdxSkip;
  i: Integer;
  oldKey: string;
  op: TIdxOp;
  p: TPair<string, TIdxOp>;
  needSkip: Boolean;
  cur: TList<TIdxOp>;   // B-02: paralel okur yarisini saptar
  dh: TDixHolder;       // SKILL12
  ue: TVDbSkipEntry;    // SKILL22 §2: silinecek girdinin on-goruntusu
  haveUe: Boolean;
  took: Boolean;        // SKILL22 P4: toplu insa kumesi tutucuya gecti mi
  allDel: Boolean;
  allIns: Boolean;
  fastIns: Boolean;
  curStamp, wasStamp: Int64;
  diskFresh: Boolean;
  dhStale: Boolean;
begin
  took := False;  // SO5: FDiskIdx yoksa ApplyOpsToDisk hic cagrilmaz; ilk deger sart
  if FKvB = nil then
    curStamp := 0
  else
    curStamp := IndexStamp(Word(k shr 32));
  diskFresh := False;
  FIdxCs.Enter;   // B-02
  try
  if not FIdxOps.TryGetValue(k, ops) then Exit;
  if ops.Count = 0 then
  begin
    ops.Free;
    FIdxOps.Remove(k);
    Exit;
  end;

  { SKILL31 §1: kopya yabanci commit'ten once kalmis olabilir. Bayat
    skiplist/dizi damgasini kullanip uzerine yazmak eksik indekse yol acar;
    once at, sonra mevcut "indeks yok" yolundan devam et. }
  if (not FMemStamp.TryGetValue(k, wasStamp)) or (wasStamp <> curStamp) then
  begin
    if FSkipIdx.ContainsKey(k) then
      RetireIdxSkipLocked(k);
    FMemIdx.Remove(k);
    FMemStamp.Remove(k);
  end;

  // 1) her satir icin son durumu belirle
  allDel := True;
  allIns := True;
  for i := 0 to ops.Count - 1 do
  begin
    if ops[i].IsDel then
      allIns := False
    else
      allDel := False;
    if (not allDel) and (not allIns) then
      Break;
  end;
  { S29: COMMIT hazirliginda buyuk salt-INSERT kumesi. Sozluk kurmak ve
    bos skiplist'e 1M satir eklemek yerine op listesi dogrudan disk
    tutucusuna devredilir; agac commit'ten sonra tek gecisle kurulur.
    Yalniz disk tutucusu varsa ve toplu alani bossa calisir. Diger tum
    durumlar (UPDATE/DELETE/kucuk kume/okuma aninda flush) eski yolda. }
  diskFresh := False;
  if FDiskIdx.TryGetValue(k, dh) then
  begin
    dh.Lock.Enter;
    try
      dhStale := dh.Stale or (dh.BaseStamp <> curStamp);
      if dhStale then
      begin
        dh.Stale := True;
        dh.Mutated := False;
      end;
    finally
      dh.Lock.Leave;
    end;
    diskFresh := not dhStale;
  end;
  fastIns := ACommit and allIns and (ops.Count >= 4096) and diskFresh and
             (dh.BulkOps = nil) and (dh.BulkList = nil);
  if fastIns then
  begin
    if FSkipIdx.TryGetValue(k, sk) then
    begin
      FSkipIdx.Remove(k);
      if FRetiredSkips.Count >= SKIP_RETIRE_MAX then
      begin
        oldSkip := FRetiredSkips[0];
        FRetiredSkips.Delete(0);
        oldSkip._Release;
      end;
      FRetiredSkips.Add(sk);
      sk := nil;
      if FKvB.InBatch then
        IdxUndoInvalidate;
    end;
    dh.BulkList := ops;
    dh.Mutated := True;
    dh.PendingStamp := curStamp;
    FMemIdx.Remove(k);
    FMemStamp.AddOrSetValue(k, curStamp);
    FIdxOps.Remove(k);
    RemoveDirty(k);
    Exit;
  end;
  if allDel then
  begin
    // SKILL28 P1: yalniz silme kumesinde pk->son durum ve eski anahtar
    // sozlukleri gereksizdir; op.Key zaten commitlenmis eski anahtardir.
    lastOp := nil;
    oldKeys := nil;
  end
  else
  begin
    lastOp := TDictionary<string, TIdxOp>.Create;
    oldKeys := TDictionary<string, string>.Create;
    for i := 0 to ops.Count - 1 do
    begin
      lastOp.AddOrSetValue(ops[i].Pk, ops[i]);
      // Ilk silme isleminin anahtari COMMITLENMIS girdinin anahtaridir.
      // Ayni batch icinde ikinci bir update gelse bile eski anahtar budur.
      if ops[i].IsDel and (not oldKeys.ContainsKey(ops[i].Pk)) then
        oldKeys.Add(ops[i].Pk, ops[i].Key);
    end;
  end;

  // H3: kanonik indeks skiplist ise bekleyen islemleri O(log N) uygula.
  // Siralanmis dizi guncellenmez; FMemIdx yalnizca cold okuma cache'i olarak
  // gecersiz kilinir. (Skip insasi FIdxCs DISINDA yapilir: GetTable cagirir.)
  needSkip := (not FSkipIdx.ContainsKey(k)) and FMemIdx.TryGetValue(k, e);
  finally
    FIdxCs.Leave;
  end;
  if needSkip then
    SetIdxSkipFromEntries(k, e);
  FIdxCs.Enter;   // B-02
  try
  // Arada baska bir okur ayni listeyi uygulayip serbest biraktiysa
  // (kilit birakildigi icin mumkun) yerel yapilarla yetin.
  if not (FIdxOps.TryGetValue(k, cur) and (cur = ops)) then
  begin
    lastOp.Free;
    oldKeys.Free;
    Exit;
  end;
  if FSkipIdx.TryGetValue(k, sk) then
  begin
    if allDel then
    begin
      // SKILL28 P1: buyuk silme kumesinde skip listesi satir satir
      // guncellenmez; bellek-ici hizli yol gecersiz kilinir (ilk okuma
      // disk agacindan ya da veriden tembel kurar). Eski agac hemen
      // serbest birakilmaz, sinirli bir kuyrukta (en fazla SKIP_RETIRE_MAX)
      // bir sonraki indeks okumasinda birakilir; boylece commit suresi
      // buyuk agacin string yikim maliyetinden etkilenmez.
      if ops.Count >= SKIP_DROP_MIN then
      begin
        FSkipIdx.Remove(k);
        if FRetiredSkips.Count >= SKIP_RETIRE_MAX then
        begin
          oldSkip := FRetiredSkips[0];
          FRetiredSkips.Delete(0);
          oldSkip._Release;
        end;
        FRetiredSkips.Add(sk);
        sk := nil;
        if FKvB.InBatch then
          IdxUndoInvalidate;
      end
      else
        for i := 0 to ops.Count - 1 do
        begin
          haveUe := sk.RemoveEntry(ops[i].Key, ops[i].Pk, ue);
          if haveUe then
            IdxUndoAdd(1, k, ue.Key, ue.Value, ue.Cov, '', False);
        end;
    end
    else
    begin
      for p in lastOp do
      begin
        op := p.Value;
        if oldKeys.TryGetValue(op.Pk, oldKey) then
        begin
          { SKILL22 §2 (P1-A): silinecek girdinin TAM kopyasi (Cov dahil)
            silme ile AYNI gecise alinir (FindEntry + Remove iki tam agac
            gecisiydi); gercekten silindiyse undo gunlugune yazilir. Boylece
            ROLLBACK ayni girdiyi aynen geri koyar. }
          haveUe := sk.RemoveEntry(oldKey, op.Pk, ue);
          if haveUe then
            IdxUndoAdd(1, k, ue.Key, ue.Value, ue.Cov, '', False);
        end;
        if not op.IsDel then
          if sk.Add(op.Key, op.Pk, op.Cov) then
            IdxUndoAdd(0, k, op.Key, op.Pk, op.Cov, '', False);
      end;
    end;
    // SKILL12: acik disk agaci varsa AYNI islem kumesi ona da uygulanir.
    // Agac commit'te yazilir (bkz. FlushDiskIdxOnCommit); commit'ten once
    // dosyaya hicbir sey gitmedigi icin yarim kalan islem kalici olmaz.
    if diskFresh and FDiskIdx.TryGetValue(k, dh) then
    begin
      if allDel then
      begin
        { SKILL31 §4: kismi yalniz-silme commit'inde disk agaci guncellenir
          (eski davranis her silmede agaci stale isaretleyip eski .dix
          dosyasini commit icinde siliyordu). Tum girdiler siliniyorsa §2
          yasam dongusu korunur: eski agac stale/retire edilir, son okur
          birakinca dosyasi guvenle temizlenir. }
        if (dh.Tree = nil) or (ops.Count >= dh.Tree.Count) then
        begin
          dh.Lock.Enter;
          try
            dh.Stale := True;
            dh.Mutated := False;
          finally
            dh.Lock.Leave;
          end;
        end
        else
        begin
          ApplyDeleteOpsToDisk(dh, ops);
          dh.PendingStamp := curStamp;
        end;
      end
      else
      begin
        ApplyOpsToDisk(k, dh, lastOp, oldKeys, took);
        dh.PendingStamp := curStamp;
      end;
    end;
    FMemIdx.Remove(k);   // dizi (entries) kopyasi bayat
    { P5: SKIPLIST TAM GUNCEL — bekleyen islemler yukarida bu anahtara
      uygulandi. Yalniz dizi kopyasi atilir; DAMGA KORUNUR. Once burada
      damga da siliniyordu ve okuma yolu damgayi bulamadigi icin her
      okumada O(n) yeniden insa yapiyordu (olculdu: 30k satirda tek satir
      rollback dongusu p50 0 ms -> 94 ms). }
    FMemStamp.AddOrSetValue(k, curStamp);
    if not took then
    begin
      lastOp.Free;
      oldKeys.Free;
    end;
    ops.Free;
    FIdxOps.Remove(k);
    RemoveDirty(k);        // R2-B-4: tek silme noktasi
    Exit;
  end;

  // Indeks henuz kurulmadiysa bekleyenler atilir; ilk okuma BuildOneIndex
  // ile TUM veriden dogru indeksi kurar.
  // SKILL12 ISTISNASI: acik bir disk agaci varsa islemler ATILMAZ, agaca
  // uygulanir. Aksi halde agac "damgasi guncel" gorunurken bu satirlari
  // icermez ve aralik taramasi SESSIZCE eksik satir dondururdu.
  if diskFresh and FDiskIdx.TryGetValue(k, dh) then
  begin
    if allDel then
    begin
      if (dh.Tree = nil) or (ops.Count >= dh.Tree.Count) then
      begin
        dh.Lock.Enter;
        try
          dh.Stale := True;
          dh.Mutated := False;
        finally
          dh.Lock.Leave;
        end;
      end
      else
      begin
        ApplyDeleteOpsToDisk(dh, ops);
        dh.PendingStamp := curStamp;
      end;
    end
    else
    begin
      ApplyOpsToDisk(k, dh, lastOp, oldKeys, took);
      dh.PendingStamp := curStamp;
    end;
  end;
  if not took then
  begin
    lastOp.Free;
    oldKeys.Free;
  end;
  ops.Free;
  FIdxOps.Remove(k);
  RemoveDirty(k);        // R2-B-4: tek silme noktasi
  finally
    FIdxCs.Leave;
  end;
end;

// ===================== SKILL12: KALICI DISK INDEKSI =====================
//
// SORUN: ikincil indeksler bugune kadar YALNIZ bellekte (FMemIdx dizi
// cache'i + FSkipIdx skiplist) yasiyordu. Buyuk veritabaninda acilis ya da
// ilk sorgu indeksin TAMAMINI RAM'e yukluyordu ve surec olunce indeks
// kayboluyordu.
//
// COZUM: indeksin KALICI hali diskte bir B+Agaci dosyasidir
// (VDbDiskIdx.pas, degisken uzunluklu anahtar). Kurallar:
//   1) HEAP DOGRUDUR, INDEKS TURETILMIS VERIDIR. Disk agaci yalnizca
//      heap commit'i BASARILI olduktan sonra yazilir ve damgasi yeni
//      commit sayacina esitlenir.
//   2) Damga uyusmuyorsa (cokme, yarim yazim, eski dosya, baska tanim)
//      dosya KULLANILMAZ; indeks veriden yeniden insa edilir. Bozuk
//      indeksle SESSIZCE yanlis sonuc uretmek imkansizdir.
//   3) Karsilastirma kurali yeniden yazilmaz: TIdxSkipCmp'e devredilir
//      (TDixCmpAdapter). Boylece disk ve bellek sirasi BIT BIT aynidir.
//   4) Hucre sayfaya sigmiyorsa (cok buyuk TEXT anahtar/deger) indeks
//      diskte TUTULMAZ ve bellek yolunda kalir; bu sinir aciktir.

function TVTableDb.DiskIdxPath(const k: Int64): string;
begin
  // FDir zaten sonunda ayirici ile saklanir (bkz. constructor).
  Result := FDir + 'vdbidx_' + IntToStr(k) + '.dix';
end;

function TVTableDb.DiskIdxSig(const T: TTableDef; IdxPos: Integer): Int64;
// Indeks TANIMININ parmak izi. Ayni k'ya (tablo+konum) farkli bir tanim
// gelebilir (DROP + CREATE, ifade/partial degisikligi); bu durumda eski
// dosya KULLANILMAZ. FNV1a64 - bagimlilik yok, kararli.
var
  s: string;
  i: Integer;
  h: QWord;
begin
  s := T.Idx[IdxPos].Name + '|' + IntToStr(T.Idx[IdxPos].Col) + '|';
  // SKILL12: TEK KOLONLU indekste Cols semada BOS kaydedilir, yeniden
  // yuklendiginde [Col] olur. Imza bu yuzden kanonik olmali: etkin kolon
  // listesi (bos ise Col) hash'lenir; aksi halde her acilis "tanim degisti"
  // sanip indeksi yeniden insa ederdi.
  if Length(T.Idx[IdxPos].Cols) > 0 then
  begin
    for i := 0 to High(T.Idx[IdxPos].Cols) do
      s := s + IntToStr(T.Idx[IdxPos].Cols[i]) + ',';
  end
  else
    s := s + IntToStr(T.Idx[IdxPos].Col) + ',';
  if T.Idx[IdxPos].Uniq then s := s + '|U';
  s := s + '|' + T.Idx[IdxPos].Predicate + '|' + T.Idx[IdxPos].ExprText;
  h := QWord(14695981039346656037);
  for i := 1 to Length(s) do
  begin
    h := h xor QWord(Ord(s[i]));
    h := h * QWord(1099511628211);
  end;
  Result := Int64(h);
end;

function TVTableDb.IndexStamp(ATableId: Word): Int64;
// SKILL12: disk indeksi HANGI heap durumuna ait? Tablo basina durabil
// commit sayaci bunu surecler arasi karsilastirilabilir kilar. Genel
// `StoreGenStamp` yalniz bellekte yasar ve `.gen` kapanista silinince
// sifirlanir; o zaman her yeni surec indeksi yeniden insa ederdi.
begin
  Result := FKvB.StoreScopeStamp(ATableId);
end;

function DixStampOk(tree: TVDbDiskIdx; expected: Int64): Boolean;
// Damga esitligi TEK BASINA yetmez: `.gen` yoksa beklenen damga 0'dir ve
// gercekten 0 damgali (hic commit edilmemis) bir agac da olabilir. Bu
// yuzden 0 damgasina yalnizca BOS agac icin guvenilir.
begin
  // SKILL30 §1: Ertelenmis yazimda meta Durable=0 olabilir; boyle bir agac
  // cokme sonrasi guvenilir degildir ve asla DISKTEN servis edilmez
  // (TryOpenExpect FOnDiskDurable kontrolu yapar). Ayni oturumdaki CANLI
  // holder'in agaci ise gunceldir; Flushed=False onu reddetmemeli, yoksa
  // her UPDATE indeksi heap'ten yeniden insa edilir (olculdu: 18-36x).
  Result := (tree.Stamp = expected) and
            ((expected <> 0) or (tree.Count = 0));
end;

constructor TDixCmpAdapter.Create(ACtype: Byte; const ACtypes: TByteArray);
begin
  inherited Create;
  C := TIdxSkipCmp.Create;
  C.Ctype := ACtype;
  C.Ctypes := Copy(ACtypes, 0, Length(ACtypes));
  C.IsMulti := Length(ACtypes) > 1;
end;

destructor TDixCmpAdapter.Destroy;
begin
  C.Free;
  inherited;
end;

function TDixCmpAdapter.CompareEntries(const AKey1, AVal1, AKey2, AVal2: string): Integer;
begin
  { SKILL28 P1: her karsilastirmada iki gecici kayit kurup string
    referans sayaclarini artirip azaltmak (milyonlarca kez) bosa gidiyordu. }
  Result := C.FullCompareRaw(AKey1, AVal1, AKey2, AVal2);
end;

function TDixCmpAdapter.CompareKeyBound(const AKey, ABound: string): Integer;
begin
  Result := C.LeadCompare(AKey, ABound);
end;

constructor TDixHolder.Create(ATree: TVDbDiskIdx; ACmp: TDixCmpAdapter);
begin
  inherited Create;
  Tree := ATree;
  Cmp := ACmp;
  Lock := TCriticalSection.Create;
  Mutated := False;
  Stale := False;
  PendingStamp := 0;
  BulkOps := nil;
  BulkOld := nil;
  BulkList := nil;
  DeleteOnRelease := False;
  DeletePath := '';
  DeleteFileId := 0;
  HasFileId := False;
  DeleteStamp := 0;
  DeleteSig := 0;
  if ATree <> nil then
  begin
    BaseStamp := ATree.Stamp;
    DeletePath := ATree.FileName;
    HasFileId := ATree.FileIdentity(DeleteFileId);
  end
  else
    BaseStamp := 0;
end;

procedure TDixHolder.RetireForDelete;
begin
  Mutated := False;
  if Tree <> nil then
  begin
    Tree.CommitOnClose := False;
    DeletePath := Tree.FileName;
    DeleteStamp := BaseStamp;
    DeleteSig := Tree.Signature;
    DeleteOnRelease := True;
  end;
end;

destructor TDixHolder.Destroy;
var
  curId: QWord;
  ps, psig: Int64;
  reason: string;
{$IFDEF APPLPROF}
  hq0, hq1, hq2, hqf: Int64;
  hdel: Integer;
{$ENDIF}
begin
{$IFDEF APPLPROF}
  hqf := 0;
  QpcFrequency(hqf);
  QpcCounter(hq0);
  hdel := 0;
{$ENDIF}
  BulkOps.Free;
  BulkOld.Free;
  BulkList.Free;
  if Lock <> nil then
  begin
    Lock.Enter;
    try
      Tree.Free;
    finally
      Lock.Leave;
    end;
    Lock.Free;
  end
  else
    Tree.Free;
  Cmp.Free;
{$IFDEF APPLPROF}
  QpcCounter(hq1);
{$ENDIF}
  if DeleteOnRelease and HasFileId and (DeletePath <> '') then
  try
    { SKILL31 §2: stream kapandi (Windows'ta acik handle silmeyi
      engeller). Yol hala AYNI fiziksel dosyaya mi bakiyor? Kimlik
      uyusmuyorsa (unlink+rename) yeni dosyaya dokunma. Meta hala eski
      damga/imzada mi (veya bozuk mu)? Baska yazar guncellediyse silme. }
    if VDbFileIdentity(DeletePath, curId) and (curId = DeleteFileId) then
    begin
      if VDbDixPeekMeta(DeletePath, ps, psig, reason) then
      begin
        if (ps = DeleteStamp) and (psig = DeleteSig) then
        begin
{$IFDEF APPLPROF}
          hdel := Ord(DeleteFile(DeletePath));
{$ELSE}
          DeleteFile(DeletePath);
{$ENDIF}
        end;
      end
      else
{$IFDEF APPLPROF}
        hdel := Ord(DeleteFile(DeletePath));
{$ELSE}
        DeleteFile(DeletePath);
{$ENDIF}
    end;
  except
    { Temizlik hatasi heap/commit sonucunu bozmaz; orphan prune eder. }
  end;
{$IFDEF APPLPROF}
  QpcCounter(hq2);
  if (hqf > 0) and DeleteOnRelease then
    WriteLn(Format('HDR_US free=%.1f del=%.1f ok=%d', [
      ((hq1 - hq0) * 1000000.0) / hqf,
      ((hq2 - hq1) * 1000000.0) / hqf, hdel]));
{$ENDIF}
  inherited;
end;

function TVTableDb.TryGetDiskIdx(const k: Int64; const T: TTableDef;
  IdxPos: Integer; ACtype: Byte; const ACtypes: TByteArray;
  var Src: TIdxSource): Boolean;
// Acik agac varsa onu verir. Yoksa dosyayi acar ve DAMGA + IMZA
// dogrulamasindan gecerse sozluge kaydeder. Herhangi bir uyusmazlikta
// False doner (cagiran bellek yoluna duser, gerekirse yeniden insa eder).
var
  path, reason: string;
  cmp: TDixCmpAdapter;
  tree: TVDbDiskIdx;
  h, h2: TDixHolder;
  sig, stamp: Int64;
  orphan: Boolean;
  stale: Boolean;
  needRetire: Boolean;
  oldStale: TDixHolder;
begin
  Result := False;
  stale := False;
  needRetire := False;
  FIdxCs.Enter;
  try
    if FDiskIdx.TryGetValue(k, h) then
    begin
      { SKILL22 W-4 (olculdu, tests/write_path F8): ONBELLEKTEKI agac
        damga/imza dogrulanmadan donduruluyordu. Baska bir oturum/surec
        arada commit edince bu agac onun satirlarini ICERMEZ; ikincil
        indeksten okunan sorgu sessizce EKSIK satir dondurur (or. iki
        oturumlu senaryoda `WHERE g=501` = 0, oysa heap'te satir var).
        Karsilastirma UCUZDUR: IndexStamp -> `.gen` kapsam alani
        memory-mapped okunur (dosya acilmaz, 1 QWord), dolayisiyla
        surecler arasi commit de ANINDA gorunur.
        Damga tutmuyorsa agac dusurulur ve asagidaki DOSYADAN ACMA yolu
        calisir; o da damgayi dogrular, tutmazsa veriden yeniden insa. }
      stamp := IndexStamp(Word(k shr 32));
      h.Lock.Enter;
      try
        stale := h.Stale;
        if not DixStampOk(h.Tree, stamp) then
        begin
          stale := True;
          { SKILL31 §2: damga uyusmazligi dosyanin kalici heap'e gore
            kesin eski oldugunu gosterir; birakilinca silinebilir. Yalniz
            Stale (commit oncesi isaret) bu yetkiyi vermez. }
          needRetire := True;
        end;
      finally
        h.Lock.Leave;
      end;
      if not stale then
      begin
        // R1 deseni: yasam referansi KILIT ALTINDA alinir; bu arada baska
        // bir parcacik indeksi kaldirsa bile nesne okuma bitene kadar yasar.
        Src.Keep := h;
        Src.Disk := h.Tree;
        Src.Holder := h;
        Src.Ctype := ACtype;
        Inc(FDiskIdxHits);   // SKILL12: diskten servis edildi
        Exit(True);
      end;
    end;
  finally
    FIdxCs.Leave;
  end;
  if stale then
  begin
    if needRetire then
      RetireDiskIdx(k)
    else
      DropDiskIdx(k);   // FIdxCs DISINDA: kendi kilidini alir
  end;

  path := DiskIdxPath(k);
  if not FileExists(path) then Exit;
  cmp := TDixCmpAdapter.Create(ACtype, ACtypes);
  tree := nil;
  sig := DiskIdxSig(T, IdxPos);
  stamp := IndexStamp(Word(k shr 32));
  { SKILL30 §2: imza/damga meta okumasindan hemen sonra kontrol edilir;
    bayat dosya icin tum agaci taramak (MarkReachable + CRC) atlanir. }
  if not TVDbDiskIdx.TryOpenExpect(path, cmp, False, sig, stamp, tree, reason) then
  begin
    // Bozuk/kesik/yabanci/bayat dosya: KULLANILMAZ. Dosyayi burada
    // silmiyoruz; yeniden insa basarili olursa uzerine yazilir.
    cmp.Free;
    Exit;
  end;
  // SKILL22 W-1: durabilite sozlesmesi. Backend `DurableOnFlush=0` iken
  // indeks commit'i fsync etmez (yazim yine yapilir; yalniz disk bariyeri
  // atlanir). Varsayilan True: tam dayaniklilik.
  tree.SyncOnCommit := (FKvB = nil) or FKvB.DurableOnFlush;
  h := TDixHolder.Create(tree, cmp);
  // TInterfacedObject.Create referans sayacini 0 baslatir. Nesneyi YASATAN
  // taban referans burada alinir; sozluge devredilir (sahiplik transferi).
  // Alinmazsa sozlukten cikarma (_Release 0 -> -1) nesneyi ASLA yok etmez:
  // .dix dosya tanitici surec sonuna kadar acik kalir (Windows'ta kilit).
  h._AddRef;
  orphan := True;   // referans sozluge devredilmezse birakilir (sizinti yok)
  oldStale := nil;
  FIdxCs.Enter;
  try
    if FDiskIdx.TryGetValue(k, h2) and (not h2.Stale) then
    begin
      // Arada baska bir parcacik ayni indeksi acmis: onunki kullanilir.
      Src.Keep := h2;
      Src.Disk := h2.Tree;
      Src.Holder := h2;
      Src.Ctype := ACtype;
      Result := True;
    end
    else
    begin
      { Bayat tutucu hala sozlukteyse cikar; referansi kilit disinda
        birakilir (sozlukteki eski referans + okurlarin Keep'i). }
      if FDiskIdx.TryGetValue(k, h2) then
      begin
        FDiskIdx.Remove(k);
        oldStale := h2;
      end;
      FDiskIdx.Add(k, h);          // sozluk 1 referans tutar
      Src.Keep := h;               // okur 1 referans daha alir
      Src.Disk := h.Tree;
      Src.Holder := h;
      Src.Ctype := ACtype;
      Result := True;
      orphan := False;
    end;
  finally
    FIdxCs.Leave;
  end;
  if oldStale <> nil then
    oldStale._Release;
  if orphan then
    h._Release;
  // Soguk acilis da DISKTEN servistir: dosya okundu, RAM'e tamami
  // yuklenmedi. Yalniz onbellekteki tutucu saymak gercek kullanimi gizler.
  if Result then
    Inc(FDiskIdxHits);
end;

procedure TVTableDb.PersistDiskIdx(const k: Int64; const T: TTableDef;
  IdxPos: Integer; const E: TIdxEntries; KeyCt: Byte;
  const Ctypes: TByteArray; AStamp: Int64);
// Sirali girisi disk agacina toplu yazar (BuildSorted) ve dosyayi
// atomik olarak yerine koyar (.tmp + RenameFile).
var
  path, tmp: string;
  cmp: TDixCmpAdapter;
  tree: TVDbDiskIdx;
  de: TVDbDixEntries;
  i: Integer;
begin
  // Acik islemde yigin henuz onaylanmadi: disk agaci YAZILMAZ. Aksi halde
  // geri alma sonrasi damga tutar ve eski agac yanlis satir dondurur.
  // Anahtar ERTELENIR: commit'ten sonra (InBatch = False) yazilir.
  if FKvB.InBatch then
  begin
    FIdxCs.Enter;
    try
      AddPersistPending(k);
    finally
      FIdxCs.Leave;
    end;
    Exit;
  end;
  // Bos indeks de GECERLI bir agactir (tek yaprak + meta). Yazilmazsa
  // yeniden acilista "dosya yok" diye bosuna tam tarama yapilirdi.
  for i := 0 to High(E) do
  begin
    // Hucre sayfaya sigmiyorsa disk indeksi TUTULMAZ (acik sinir).
    if Length(E[i].Key) > DIX_MAX_KEY then
    begin
      FIdxCs.Enter;
      try
        FDixNeedRebuild.Remove(k);
      finally
        FIdxCs.Leave;
      end;
      Exit;
    end;
    if DixCellSize(E[i].Key, E[i].Pk, E[i].Cov) > DIX_MAX_CELL then
    begin
      FIdxCs.Enter;
      try
        FDixNeedRebuild.Remove(k);
      finally
        FIdxCs.Leave;
      end;
      Exit;
    end;
  end;
  SetLength(de, Length(E));
  for i := 0 to High(E) do
  begin
    de[i].Key := E[i].Key;
    de[i].Val := E[i].Pk;
    de[i].Cov := E[i].Cov;
  end;
  path := DiskIdxPath(k);
  tmp := path + '.tmp';
  cmp := TDixCmpAdapter.Create(KeyCt, Ctypes);
  try
    if FileExists(tmp) then DeleteFile(tmp);
    tree := TVDbDiskIdx.CreateNew(tmp, cmp);
    try
      tree.BuildSorted(de, AStamp, DiskIdxSig(T, IdxPos));
    finally
      tree.Free;
    end;
    if IndexStamp(Word(k shr 32)) <> AStamp then
    begin
      // SKILL31 §2 (S08): agac kurulurken kapsam damgasi ilerledi; bu
      // kopya guncel heap durumunu temsil etmez, dosyaya koymayiz.
      if FileExists(tmp) then DeleteFile(tmp);
      FIdxCs.Enter;
      try
        FDixNeedRebuild.AddOrSetValue(k, True);
      finally
        FIdxCs.Leave;
      end;
      Exit;
    end;
    // SKILL31 §2: eski tutucu RETIRE edilir. Aktif okur yoksa Destroy
    // dosyayi (kimlik + meta guard'i ile) temizler; okur varsa Windows'ta
    // rename engellenebilir, Unix'te eski okur eski inode'da yasamaya devam
    // eder ve Destroy yeni dosyayi kimlik farkiyla korur.
    RetireDiskIdx(k);
    if VDbReplaceFile(tmp, path) then
    begin
      FIdxCs.Enter;
      try
        FDixNeedRebuild.Remove(k);
      finally
        FIdxCs.Leave;
      end;
      Inc(FDiskIdxBuilds);   // SKILL12: diske yazildi (olcum)
      // Yeni dosyayi HEMEN sahiplen. Aksi halde sonraki yazmalar yalniz
      // FIdxOps'a duser, commit'te yazilacak bir agac bulunmaz ve dosya
      // bayat damgayla kalir; her acilis indeksi bastan kurardi.
      AttachDiskIdx(k);
    end
    else
      if FileExists(tmp) then DeleteFile(tmp);
  finally
    cmp.Free;
  end;
end;

function TVTableDb.AttachDiskIdx(const k: Int64): Boolean;
// Var olan .dix dosyasini YAZILABILIR acar, imza + damga dogrular ve
// sozluge kaydeder. DiskIdxHits ARTMAZ: bu bir okuma servisi degil, yazma
// yolunun agaci sahiplenmesidir. Basarisizlik sessiz degildir: cagiran
// bellek/insa yoluna duser.
var
  path, reason: string;
  cmp: TDixCmpAdapter;
  tree: TVDbDiskIdx;
  h, h2: TDixHolder;
  j, ci: Integer;
  t: TTableDef;
  ct: Byte;
  cts: TByteArray;
  orphan: Boolean;
begin
  Result := False;
  FIdxCs.Enter;   // B-02
  try
    if FDiskIdx.ContainsKey(k) then Exit(True);
  finally
    FIdxCs.Leave;
  end;
  j := IdxPosOfKey(k);
  if j < 0 then Exit;
  t := IdxTDefByKey(k, ci);
  if (j > High(t.Idx)) or t.Idx[j].Invalid then Exit;
  path := DiskIdxPath(k);
  if not FileExists(path) then Exit;
  ct := IdxCtypeOfPos(t, j);
  cts := IdxCtypesOf(t, j);
  cmp := TDixCmpAdapter.Create(ct, cts);
  tree := nil;
  if not TVDbDiskIdx.TryOpenExpect(path, cmp, False, DiskIdxSig(t, j),
     IndexStamp(Word(k shr 32)), tree, reason) then
  begin
    cmp.Free;
    Exit;
  end;
  // SKILL22 W-1: bkz. TryGetIdxSource aciklamasi.
  tree.SyncOnCommit := (FKvB = nil) or FKvB.DurableOnFlush;
  h := TDixHolder.Create(tree, cmp);
  h._AddRef;   // taban referans (sozluge sahiplik transferi)
  orphan := True;
  FIdxCs.Enter;
  try
    if FDiskIdx.TryGetValue(k, h2) then
      Result := True   // arada baska parcacik sahiplendi
    else
    begin
      FDiskIdx.Add(k, h);
      orphan := False;
      Result := True;
    end;
  finally
    FIdxCs.Leave;
  end;
  if orphan then
    h._Release;   // fazla nesne: kilit DISINDA birakilir
end;

procedure TVTableDb.PrepareDiskIdxCommit;
// COMMIT ONCESI: bekleyen indeks islemlerini (FIdxOps) tuketir. Once agac
// sahiplenilir (dosya hala ayni tabanda ise), sonra islemler uygulanir;
// boylece yazma yapmayan bir oturumda bile indeks dosyasi guncel kalir.
// Dosyaya BURADA yazilmaz: heap commit'i henuz olmadi. Basarisiz
// sahiplenmede islemler yine de tuketilir (satirlar artik heap'te olacak;
// indeks bir sonraki okumada veriden kurulur). Tuketilmezse ayni islemler
// hem yeni kurulan indekse hem eski tampona uygulanip MUKERRER girdi
// uretirdi.
var
  keys: TList<Int64>;
  i: Integer;
begin
  FIdxCs.Enter;
  try
    { SKILL31 §6: kirli disk-indeks anahtari yoksa TList tahsisi ve kilit
      altinda kopyalama tamamen atlanir (autocommit hizli yolun ortak hali). }
    if FIdxDirty.Count = 0 then Exit;
  finally
    FIdxCs.Leave;
  end;
  keys := TList<Int64>.Create;
  try
    FIdxCs.Enter;
    try
      for i := 0 to FIdxDirty.Count - 1 do
        keys.Add(FIdxDirty[i]);
    finally
      FIdxCs.Leave;
    end;
    for i := 0 to keys.Count - 1 do
    begin
      AttachDiskIdx(keys[i]);
      FlushIdxPending(keys[i], True);
    end;
  finally
    keys.Free;
  end;
end;

procedure TVTableDb.AddPersistPending(const k: Int64);
// FIdxCs TUTULURKEN cagrilir (cagiran zaten kilit altindaysa da zararsiz).
var
  i: Integer;
begin
  for i := 0 to High(FIdxPersistPending) do
    if FIdxPersistPending[i] = k then Exit;
  SetLength(FIdxPersistPending, Length(FIdxPersistPending) + 1);
  FIdxPersistPending[High(FIdxPersistPending)] := k;
end;

procedure TVTableDb.PersistPendingDiskIdx;
// COMMIT SONRASI: islem icinde kurulmus (bu yuzden ertelenmis) indeksleri
// diske yazar. Dosya zaten guncelse dokunulmaz. Insa, COMMIT'lenmis heap'ten
// yapilir; yani icerik kesin dogrudur.
var
  keys: array of Int64;
  i, j, ci: Integer;
  t: TTableDef;
begin
  FIdxCs.Enter;   // B-02
  try
    if Length(FIdxPersistPending) = 0 then Exit;
    keys := Copy(FIdxPersistPending, 0, Length(FIdxPersistPending));
    SetLength(FIdxPersistPending, 0);
  finally
    FIdxCs.Leave;
  end;
  for i := 0 to High(keys) do
  begin
    j := IdxPosOfKey(keys[i]);
    if j < 0 then Continue;
    t := IdxTDefByKey(keys[i], ci);
    if (j > High(t.Idx)) or t.Idx[j].Invalid then Continue;
    if AttachDiskIdx(keys[i]) then Continue;
    BuildOneIndex(t, j);
  end;
end;

procedure TVTableDb.ApplyOpsToDisk(const k: Int64; Holder: TDixHolder;
  lastOp: TDictionary<string, TIdxOp>; oldKeys: TDictionary<string, string>;
  var ATook: Boolean);
// Bellekte uygulanan AYNI son-durum kumesini disk agacina uygular.
// Agac commit edilmez; kalici hale gelmesi CommitBatch'te olur.
//
// SKILL22 P4: COK SATIRLI commit'te satir basina Insert/Remove yapmak
// agacin yaprak sayfasini her satirda cozup yeniden kodlamak demek
// (olculen: 9980 satirlik UPDATE'te 2,0-2,8 s). Bu yuzden buyuk kumeler
// ERTELENIR ve commit aninda (heap commit'i basarili olduktan sonra) TEK
// toplu yeniden insa ile uygulanir. Kucuk kumeler artimsal kalir: tek
// satirlik yazimda tam agac taramasi kazanc saglamaz.
// ATook = True ise kumelerin SAHIPLIGI tutucuya gecer; cagiran serbest
// BIRAKMAZ.
const
  BULK_MIN = 512;
var
  p: TPair<string, TIdxOp>;
  q: TPair<string, string>;
  op: TIdxOp;
  oldKey: string;
begin
  ATook := False;
  if Holder.Stale then Exit;
  if (lastOp.Count >= BULK_MIN) or (Holder.BulkOps <> nil) or
     (Holder.BulkList <> nil) then
  begin
    if Holder.BulkOps = nil then
    begin
      Holder.BulkOps := lastOp;
      Holder.BulkOld := oldKeys;
      ATook := True;
    end
    else
    begin
      for p in lastOp do
        Holder.BulkOps.AddOrSetValue(p.Key, p.Value);
      for q in oldKeys do
        if not Holder.BulkOld.ContainsKey(q.Key) then
          Holder.BulkOld.Add(q.Key, q.Value);
    end;
    Holder.Mutated := True;   // kilit altinda: yaris yok
    Exit;
  end;
  for p in lastOp do
  begin
    op := p.Value;
    Holder.Lock.Enter;
    try
      if oldKeys.TryGetValue(op.Pk, oldKey) then
        Holder.Tree.Remove(oldKey, op.Pk);
      if not op.IsDel then
        Holder.Tree.Insert(op.Key, op.Pk, op.Cov);
      Holder.Mutated := True;   // kilit altinda: yaris yok
    finally
      Holder.Lock.Leave;
    end;
  end;
end;

procedure TVTableDb.ApplyDeleteOpsToDisk(Holder: TDixHolder; ops: TList<TIdxOp>);
// SKILL28 P1 / SKILL29 P0: yalnizca SILME islemlerinden olusan kume. Disk
// agacina satir satir Remove yerine SIRALI TEK GECISLE (DeleteBatch)
// uygulanir; B+Tree ayiricilari uzerinden yalnizca silme kumesini kapsayan
// alt agaclar budanir, tum yapraklar taranmaz. Bekleyen toplu guncelleme
// varsa (BulkOps) ayni sozluge birlesir; boylece son-durum semantigi korunur.
var
  D: TVDbDixEntries;
  i: Integer;
  removed: Integer;
  pkV, loP, hiP: Int64;
  spanOk: Boolean;
begin
  if Holder.Stale then Exit;
  if Holder.BulkOps <> nil then
  begin
    for i := 0 to ops.Count - 1 do
    begin
      if not Holder.BulkOld.ContainsKey(ops[i].Pk) then
        Holder.BulkOld.Add(ops[i].Pk, ops[i].Key);
      Holder.BulkOps.AddOrSetValue(ops[i].Pk, ops[i]);
    end;
    Holder.Mutated := True;
    Exit;
  end;
  { SKILL29: tek kolonlu INT indeksinde disk girdilerinin Val alani PK'dir.
    Silme kumesi tam bir tamsayi PK araligiysa (ops.Count == max-min+1),
    D kopyasi + siralama + DeleteBatch yerine yapraklari PK araligina gore
    tek gecisde suz. Kume aralik degilse eski yol aynen calisir. }
  { SKILL30 §1: 500 satirlik aralik silme BULK_MIN (512) altinda kaldigi
    icin her indekste DecodeLeaf/EncodeLeaf (500 hucre) yapiyordu. Tam
    tamsayi PK araligi her boyutta ham hucre suzme yolundan gecer. }
  if (ops.Count > 0) and
     (not Holder.Cmp.C.IsMulti) and (Holder.Cmp.C.Ctype = VCT_INT) then
  begin
    spanOk := True;
    loP := 0; hiP := 0;
    for i := 0 to ops.Count - 1 do
    begin
      if not VDbParseInt(ops[i].Pk, pkV) then
      begin
        spanOk := False;
        Break;
      end;
      if i = 0 then
      begin
        loP := pkV; hiP := pkV;
      end
      else
      begin
        if pkV < loP then loP := pkV;
        if pkV > hiP then hiP := pkV;
      end;
    end;
    if spanOk and (hiP >= loP) and
       (QWord(hiP) - QWord(loP) + 1 = QWord(ops.Count)) then
    begin
      Holder.Lock.Enter;
      try
        removed := Holder.Tree.DeleteByPkRange(loP, hiP);
        Holder.Mutated := True;
      finally
        Holder.Lock.Leave;
      end;
      Exit;
    end;
  end;
  SetLength(D, ops.Count);
  for i := 0 to ops.Count - 1 do
  begin
    D[i].Key := ops[i].Key;
    D[i].Val := ops[i].Pk;
    D[i].Cov := '';
  end;
  SortDixEntries(D, Holder.Cmp);
  Holder.Lock.Enter;
  try
    removed := Holder.Tree.DeleteBatch(D);
    Holder.Mutated := True;
  finally
    Holder.Lock.Leave;
  end;
end;

procedure TVTableDb.SortDixEntries(var A: TVDbDixEntries; ACmp: TDixCmpAdapter);
// SKILL22 P4: yalniz YENI girdiler siralanir (kucuk kume). Yerlesik
// girdiler zaten agac sirasindadir; birlestirme O(N).
// SKILL28 P1: tek kolonlu INT/BOOL indeksinde anahtarlar bir kez Int64'e
// ayristirilir; karsilastirma sirasinda VDbIdxCmp/VDbIdxCanonInt'in her
// seferinde metin taramasi (milyonlarca kez) yapilmasi onlenir. Kural
// VDbIdxCmp ile birebir aynidir: '' NULL en basta, iki taraf da
// ayristirilabiliyorsa sayisal sira, esitlikte Val CompareStr. Herhangi bir
// anahtar ayristirilamazsa eski genel karsilastiriciya dusulur.
type
  TIntKey = record
    V: Int64;
    IsNull: Boolean;
  end;
var
  buf, sw: TVDbDixEntries;
  n, w, lo, mid, hi, i, j, k: Integer;
  ikeys: array of TIntKey;
  idx, ibuf, isw: array of Integer;
  fast: Boolean;
  v: Int64;
  nullCnt, pass, t, r, runEnd: Integer;
  cnt: array[0..65535] of Integer;
  cnt8: array[0..255] of Integer;
  q: QWord;
  diffQ, baseQ: QWord;
  hasBase: Boolean;
  keyPasses, rankPasses: Integer;
  runsOk: Boolean;
  vranks: array of QWord;
  srcAr, dstAr, swAr: array of Integer;
  sVal: string;
  vlen, d, vpos: Integer;
  val64: QWord;
  canon: Boolean;
  diffRank, baseRank, prevRank, curRank: QWord;
  ordered: Boolean;
begin
  n := Length(A);
  if n < 2 then Exit;
  fast := (not ACmp.C.IsMulti) and
    ((ACmp.C.Ctype = VCT_INT) or (ACmp.C.Ctype = VCT_BOOL));
  if fast then
  begin
    SetLength(ikeys, n);
    for i := 0 to n - 1 do
    begin
      if A[i].Key = '' then
      begin
        ikeys[i].V := 0;
        ikeys[i].IsNull := True;
      end
      else if VDbParseInt(A[i].Key, v) then
      begin
        ikeys[i].V := v;
        ikeys[i].IsNull := False;
      end
      else
      begin
        fast := False;
        Break;
      end;
    end;
  end;
  if fast then
  begin
    { Zaten sirali kume (ornek: PK araligindan gelen tekil val indeksi):
      birlestirme siralamasi yapmadan cik. }
    i := 1;
    while i < n do
    begin
      if ikeys[i - 1].IsNull <> ikeys[i].IsNull then
        k := Ord(ikeys[i - 1].IsNull) - Ord(ikeys[i].IsNull)
      else if (not ikeys[i].IsNull) and (ikeys[i - 1].V <> ikeys[i].V) then
      begin
        if ikeys[i - 1].V < ikeys[i].V then k := -1 else k := 1;
      end
      else
        k := CompareStr(A[i - 1].Val, A[i].Val);
      if k > 0 then Break;
      Inc(i);
    end;
    if i >= n then Exit;
    { SKILL29 P0: LSD radix (16-bit x 4) sayisal anahtar; NULL'lar basta.
      Esit anahtar grubunda Val zaten artan degilse genel merge'e dus. }
    SetLength(idx, n);
    SetLength(ibuf, n);
    nullCnt := 0;
    for i := 0 to n - 1 do
      if ikeys[i].IsNull then
      begin
        idx[nullCnt] := i;
        Inc(nullCnt);
      end;
    k := nullCnt;
    for i := 0 to n - 1 do
      if not ikeys[i].IsNull then
      begin
        idx[k] := i;
        Inc(k);
      end;
    if n - nullCnt > 1 then
    begin
      hasBase := False;
      baseQ := 0;
      diffQ := 0;
      for i := 0 to n - 1 do
        if not ikeys[i].IsNull then
        begin
          q := QWord(ikeys[i].V) xor QWord($8000000000000000);
          if not hasBase then
          begin
            baseQ := q;
            hasBase := True;
          end
          else
            diffQ := diffQ or (q xor baseQ);
        end;
      if (diffQ shr 48) <> 0 then
        keyPasses := 4
      else if (diffQ shr 32) <> 0 then
        keyPasses := 3
      else if (diffQ shr 16) <> 0 then
        keyPasses := 2
      else if diffQ <> 0 then
        keyPasses := 1
      else
        keyPasses := 0;
      for pass := 0 to keyPasses - 1 do
      begin
        FillChar(cnt, SizeOf(cnt), 0);
        for t := nullCnt to n - 1 do
        begin
          q := QWord(ikeys[idx[t]].V) xor QWord($8000000000000000);
          Inc(cnt[(q shr (pass * 16)) and $FFFF]);
        end;
        k := nullCnt;
        for r := 0 to 65535 do
        begin
          t := cnt[r];
          cnt[r] := k;
          Inc(k, t);
        end;
        for t := nullCnt to n - 1 do
        begin
          q := QWord(ikeys[idx[t]].V) xor QWord($8000000000000000);
          r := (q shr (pass * 16)) and $FFFF;
          ibuf[cnt[r]] := idx[t];
          Inc(cnt[r]);
        end;
        isw := idx; idx := ibuf; ibuf := isw;
      end;
    end;
    runsOk := True;
    i := 0;
    while i < n do
    begin
      runEnd := i + 1;
      while (runEnd < n) and
            (ikeys[idx[runEnd - 1]].IsNull = ikeys[idx[runEnd]].IsNull) and
            (ikeys[idx[runEnd - 1]].IsNull or
             (ikeys[idx[runEnd - 1]].V = ikeys[idx[runEnd]].V)) do
        Inc(runEnd);
      for k := i + 1 to runEnd - 1 do
        if CompareStr(A[idx[k - 1]].Val, A[idx[k]].Val) > 0 then
        begin
          runsOk := False;
          Break;
        end;
      if not runsOk then Break;
      i := runEnd;
    end;
    if runsOk then
    begin
      SetLength(buf, n);
      for k := 0 to n - 1 do
        buf[k] := A[idx[k]];
      A := buf;
      Exit;
    end;
    { SKILL29: esit anahtar grubunda Val (PK) sirasi CompareStr ile
      lexicografiktir. Val kanonik negatif olmayan ondalik tamsayi ve
      <=15 hane ise lex sirasi 15 nibble'a bosluk-doldurulmus (hane+1:
      0..15, 0 = sonlandirici) 60-bit rank ile birebir aynidir: kisa
      onek kalan nibble'larda 0 alir ve CompareStr'de once gelir. Tum
      Val'ler bu bicimdeyse her esit-anahtar grubu 8-bit LSD rank radix
      ile siralanir; degilse genel merge yolu korunur. }
    canon := True;
    SetLength(vranks, n);
    for i := 0 to n - 1 do
    begin
      sVal := A[i].Val;
      vlen := Length(sVal);
      if (vlen = 0) or (vlen > 15) or ((vlen > 1) and (sVal[1] = '0')) then
      begin
        canon := False;
        Break;
      end;
      val64 := 0;
      for vpos := 1 to vlen do
      begin
        if (sVal[vpos] < '0') or (sVal[vpos] > '9') then
        begin
          canon := False;
          Break;
        end;
        val64 := (val64 shl 4) or QWord(Ord(sVal[vpos]) - 48 + 1);
      end;
      if not canon then Break;
      vranks[i] := val64 shl (4 * (15 - vlen));
    end;
    if canon then
    begin
      i := 0;
      while i < n do
      begin
        runEnd := i + 1;
        while (runEnd < n) and
              (ikeys[idx[runEnd - 1]].IsNull = ikeys[idx[runEnd]].IsNull) and
              (ikeys[idx[runEnd - 1]].IsNull or
               (ikeys[idx[runEnd - 1]].V = ikeys[idx[runEnd]].V)) do
          Inc(runEnd);
        if runEnd - i > 1 then
        begin
          baseRank := vranks[idx[i]];
          diffRank := 0;
          ordered := True;
          prevRank := baseRank;
          for t := i + 1 to runEnd - 1 do
          begin
            curRank := vranks[idx[t]];
            if curRank < prevRank then ordered := False;
            diffRank := diffRank or (curRank xor baseRank);
            prevRank := curRank;
          end;
          if (not ordered) and (diffRank <> 0) then
          begin
            srcAr := idx;
            dstAr := ibuf;
            rankPasses := 0;
            for pass := 0 to 7 do
              if ((diffRank shr (pass * 8)) and $FF) <> 0 then
              begin
                FillChar(cnt8, SizeOf(cnt8), 0);
                for t := i to runEnd - 1 do
                  Inc(cnt8[(vranks[srcAr[t]] shr (pass * 8)) and $FF]);
                k := i;
                for r := 0 to 255 do
                begin
                  d := cnt8[r];
                  cnt8[r] := k;
                  Inc(k, d);
                end;
                for t := i to runEnd - 1 do
                begin
                  r := (vranks[srcAr[t]] shr (pass * 8)) and $FF;
                  dstAr[cnt8[r]] := srcAr[t];
                  Inc(cnt8[r]);
                end;
                swAr := srcAr;
                srcAr := dstAr;
                dstAr := swAr;
                Inc(rankPasses);
              end;
            if Odd(rankPasses) then
              for t := i to runEnd - 1 do
                idx[t] := srcAr[t];
          end;
        end;
        i := runEnd;
      end;
      SetLength(buf, n);
      for k := 0 to n - 1 do
        buf[k] := A[idx[k]];
      A := buf;
      Exit;
    end;
    for i := 0 to n - 1 do idx[i] := i;
    w := 1;
    while w < n do
    begin
      lo := 0;
      while lo < n do
      begin
        mid := lo + w;
        if mid > n then mid := n;
        hi := lo + 2 * w;
        if hi > n then hi := n;
        i := lo;
        j := mid;
        k := lo;
        while (i < mid) and (j < hi) do
        begin
          if ikeys[idx[i]].IsNull <> ikeys[idx[j]].IsNull then
          begin
            if ikeys[idx[i]].IsNull then
              ibuf[k] := idx[i]
            else
              ibuf[k] := idx[j];
            if ikeys[idx[i]].IsNull then Inc(i) else Inc(j);
          end
          else if (not ikeys[idx[i]].IsNull) and
                  (ikeys[idx[i]].V <> ikeys[idx[j]].V) then
          begin
            if ikeys[idx[i]].V < ikeys[idx[j]].V then
              ibuf[k] := idx[i]
            else
              ibuf[k] := idx[j];
            if ikeys[idx[i]].V < ikeys[idx[j]].V then Inc(i) else Inc(j);
          end
          else if CompareStr(A[idx[i]].Val, A[idx[j]].Val) <= 0 then
          begin
            ibuf[k] := idx[i];
            Inc(i);
          end
          else
          begin
            ibuf[k] := idx[j];
            Inc(j);
          end;
          Inc(k);
        end;
        while i < mid do
        begin
          ibuf[k] := idx[i];
          Inc(i);
          Inc(k);
        end;
        while j < hi do
        begin
          ibuf[k] := idx[j];
          Inc(j);
          Inc(k);
        end;
        lo := hi;
      end;
      isw := idx;
      idx := ibuf;
      ibuf := isw;
      w := w * 2;
    end;
    SetLength(buf, n);
    for k := 0 to n - 1 do
      buf[k] := A[idx[k]];
    A := buf;
    Exit;
  end;
  SetLength(buf, n);
  w := 1;
  while w < n do
  begin
    lo := 0;
    while lo < n do
    begin
      mid := lo + w;
      if mid > n then mid := n;
      hi := lo + 2 * w;
      if hi > n then hi := n;
      i := lo;
      j := mid;
      k := lo;
      while (i < mid) and (j < hi) do
      begin
        if ACmp.CompareEntries(A[i].Key, A[i].Val, A[j].Key, A[j].Val) <= 0 then
        begin
          buf[k] := A[i];
          Inc(i);
        end
        else
        begin
          buf[k] := A[j];
          Inc(j);
        end;
        Inc(k);
      end;
      while i < mid do
      begin
        buf[k] := A[i];
        Inc(i);
        Inc(k);
      end;
      while j < hi do
      begin
        buf[k] := A[j];
        Inc(j);
        Inc(k);
      end;
      lo := hi;
    end;
    sw := A;
    A := buf;
    buf := sw;
    w := w * 2;
  end;
end;

procedure TVTableDb.RebuildDiskIdxBulk(const k: Int64; Holder: TDixHolder;
  AStamp: Int64);
// SKILL22 P4: ertelenmis toplu degisiklikleri TEK gecisde uygular.
// (1) agacin yerlesik girdileri okunur (sirali gelir), (2) silinecekler
// atlanir, (3) yeni girdiler siralanip birlestirilir, (4) agac sifirdan
// yazilir. Semantik artimsal yolun AYNISI: ayni son-durum kumesi, ayni
// siralama kurali (Holder.Cmp), ayni damga/imza.
var
  old, ins, de: TVDbDixEntries;
  p: TPair<string, TIdxOp>;
  nOld, nIns, i, ii, n: Integer;
  oldKey: string;
begin
  nOld := Holder.Tree.All(old);
  if nOld < 0 then nOld := 0;
  nIns := 0;
  try
    if Holder.BulkList <> nil then
    begin
      SetLength(ins, Holder.BulkList.Count);
      for i := 0 to Holder.BulkList.Count - 1 do
      begin
        ins[i].Key := Holder.BulkList[i].Key;
        ins[i].Val := Holder.BulkList[i].Pk;
        ins[i].Cov := Holder.BulkList[i].Cov;
      end;
      nIns := Holder.BulkList.Count;
    end
    else
    begin
      SetLength(ins, Holder.BulkOps.Count);
      for p in Holder.BulkOps do
      begin
        if p.Value.IsDel then Continue;
        ins[nIns].Key := p.Value.Key;
        ins[nIns].Val := p.Value.Pk;
        ins[nIns].Cov := p.Value.Cov;
        Inc(nIns);
      end;
    end;
    SetLength(ins, nIns);
    SortDixEntries(ins, Holder.Cmp);
    if nOld = 0 then
    begin
      de := ins;
      ins := nil;
    end
    else
    begin
      SetLength(de, nOld + nIns);
      n := 0;
      ii := 0;
      for i := 0 to nOld - 1 do
      begin
        // Eski girdi, BulkOld'da ayni pk icin kayitli eski anahtarla AYNI ise
        // silinecek; anahtar string'i uretmeye gerek yok (pk tekil).
        if (Holder.BulkOld <> nil) and
           Holder.BulkOld.TryGetValue(old[i].Val, oldKey) and
           (oldKey = old[i].Key) then Continue;
        while (ii < nIns) and
              (Holder.Cmp.CompareEntries(ins[ii].Key, ins[ii].Val,
                old[i].Key, old[i].Val) < 0) do
        begin
          de[n] := ins[ii];
          Inc(n);
          Inc(ii);
        end;
        de[n] := old[i];
        Inc(n);
      end;
      while ii < nIns do
      begin
        de[n] := ins[ii];
        Inc(n);
        Inc(ii);
      end;
      SetLength(de, n);
    end;
    Holder.Tree.BuildSorted(de, AStamp, Holder.Tree.Signature);
  finally
    Holder.BulkOps.Free;
    Holder.BulkOps := nil;
    Holder.BulkOld.Free;
    Holder.BulkOld := nil;
    Holder.BulkList.Free;
    Holder.BulkList := nil;
  end;
end;

procedure TVTableDb.DropDiskIdx(const k: Int64);
var
  h: TDixHolder;
begin
  h := nil;
  FIdxCs.Enter;
  try
    if FDiskIdx.TryGetValue(k, h) then
    begin
      FDiskIdx.Remove(k);
      h.Lock.Enter;
      try
        if h.Tree <> nil then h.Tree.CommitOnClose := False;
        h.Mutated := False;
      finally
        h.Lock.Leave;
      end;
    end
    else
      h := nil;
  finally
    FIdxCs.Leave;
  end;
  // Birakma/yikim FIdxCs DISINDA: okurlar varsa yasar, yoksa agac kapanir.
  if h <> nil then
    h._Release;
end;

function TVTableDb.RetireDiskIdx(const k: Int64): Boolean;
var
  h: TDixHolder;
begin
  Result := False;
  h := nil;
  FIdxCs.Enter;
  try
    if FDiskIdx.TryGetValue(k, h) then
    begin
      FDiskIdx.Remove(k);
      h.Lock.Enter;
      try
        h.RetireForDelete;
      finally
        h.Lock.Leave;
      end;
      FDixNeedRebuild.AddOrSetValue(k, True);
      Result := True;
    end
    else
      h := nil;
  finally
    FIdxCs.Leave;
  end;
  if h <> nil then
    h._Release;
end;

procedure TVTableDb.InvalidateDiskIdx;
// Acik disk agaclarini BIRAKIR (dosyalara dokunmaz). Commit edilmemis
// degisiklikler diske hic yazilmadigi icin dosya son commit'lenmis
// haliyle tutarli kalir; sonraki okuma onu yeniden acar.
var
  lst: TList<TDixHolder>;
  kv: TPair<Int64, TDixHolder>;
  i: Integer;
begin
  lst := TList<TDixHolder>.Create;
  FIdxCs.Enter;
  try
    for kv in FDiskIdx do
    begin
      // SKILL28 P1: geri alinan islemde bellege uygulanmis disk agaci
      // degisiklikleri HIC commit edilmedi. Tutucu birakilirken
      // TVDbDiskIdx.Destroy'in CommitOnClose ile bunlari dosyaya yazmasi
      // veri butunlugu hatasi olurdu (rollback sonrasi kalici eksik satir).
      kv.Value.Tree.CommitOnClose := False;
      kv.Value.Mutated := False;
      lst.Add(kv.Value);
    end;
    FDiskIdx.Clear;
  finally
    FIdxCs.Leave;
  end;
  for i := 0 to lst.Count - 1 do
    lst[i]._Release;   // okurlar varsa nesne yasamaya devam eder
  lst.Free;
end;

procedure TVTableDb.FreeDiskIdx;
begin
  InvalidateDiskIdx;
end;

procedure TVTableDb.FlushDurableDiskIdx;
// SKILL30 §1: Commit'te ertelenen disk indeksi yazimlarini durabil yapar.
// Kapanis/yikimda cagrilir. Mutasyonu commit edilmemis tutuculara DOKUNMAZ
// (onlarin agacinda heap'te onaylanmamis islemler olabilir; yazmak yanlis
// damga uretirdi). Yazma guard'i commit yolundaki ile aynidir: dosya
// baska bir yazar tarafindan degistiyse bu agac birakilir; sonraki okuma
// heap'ten yeniden kurar. Damga olarak IndexStamp degil h.BaseStamp
// kullanilir: boylece arada baska bir commit tablo damgasini ilerlettiyse
// eski icerik yeni damgayla etiketlenmez (DixStampOk uyusmazligi -> rebuild).
var
  lst: TList<Int64>;
  kv: TPair<Int64, TDixHolder>;
  h: TDixHolder;
  i: Integer;
  fstamp, fsig: Int64;
  freason: string;
  drop, peekOk: Boolean;
begin
  if FIdxCs = nil then Exit;
  lst := TList<Int64>.Create;
  try
    FIdxCs.Enter;
    try
      if FDiskIdx <> nil then
        for kv in FDiskIdx do lst.Add(kv.Key);
    finally
      FIdxCs.Leave;
    end;
    for i := 0 to lst.Count - 1 do
    begin
      h := nil;
      drop := False;
      FIdxCs.Enter;
      try
        if not FDiskIdx.TryGetValue(lst[i], h) then
        begin
          h := nil;
          Continue;
        end;
        h.Lock.Enter;
        try
          if not h.Mutated then
          begin
            if h.Stale then
            begin
              drop := True;
              { SKILL31 §2: yalniz kalici heap damgasi ilerlemisse dosya
                kesin eskidir; rollback/commit-oncesi stale dosyayi korur. }
              if h.BaseStamp <> IndexStamp(Word(lst[i] shr 32)) then
                h.RetireForDelete
              else
              begin
                if h.Tree <> nil then h.Tree.CommitOnClose := False;
                h.Mutated := False;
              end;
            end
            else if not h.Tree.Flushed then
            begin
              peekOk := h.Tree.PeekMetaOnStream(fstamp, fsig, freason);
              if (not peekOk) or (fstamp <> h.BaseStamp) or
                 (fsig <> h.Tree.Signature) then
              begin
                drop := True;
                h.Tree.CommitOnClose := False;
                h.Mutated := False;
              end
              else
              begin
                h.Tree.Stamp := h.BaseStamp;
                h.Tree.SyncOnCommit := True;
                try
                  h.Tree.Commit;
                except
                  drop := True;
                  h.Tree.CommitOnClose := False;
                  h.Mutated := False;
                end;
              end;
            end;
          end;
        finally
          h.Lock.Leave;
        end;
        if drop then
        begin
          drop := False;
          FDiskIdx.Remove(lst[i]);
          if h.DeleteOnRelease then
            FDixNeedRebuild.AddOrSetValue(lst[i], True);
        end
        else
          h := nil;   // birakilmayacak
      finally
        FIdxCs.Leave;
      end;
      if h <> nil then
      begin
        h._Release;   // kilit DISINDA
        h := nil;
      end;
    end;
  finally
    lst.Free;
  end;
end;

procedure TVTableDb.RebuildPendingDiskIdx;
// SKILL31 §2: silme commit'i stale isaretleyip dosyayi temizlediginde
// indeksin dogru disk kopyasi kapanista heap'ten kurulur. Gecici hata
// kapanisi bozmaz; sonraki acilis/okuma indeksi zaten heap'ten kurar.
var
  keys: TArray<Int64>;
  k: Int64;
  kv: TPair<string, TTableDef>;
  t: TTableDef;
  i, j: Integer;
begin
  if (FIdxCs = nil) or (FDixNeedRebuild = nil) then Exit;
  SetLength(keys, 0);
  FIdxCs.Enter;
  try
    if FDixNeedRebuild.Count > 0 then
    begin
      SetLength(keys, FDixNeedRebuild.Count);
      i := 0;
      for k in FDixNeedRebuild.Keys do
      begin
        keys[i] := k;
        Inc(i);
      end;
    end;
  finally
    FIdxCs.Leave;
  end;
  for i := 0 to High(keys) do
  begin
    if FTables = nil then Exit;
    for kv in FTables do
    begin
      t := kv.Value;
      for j := 0 to High(t.Idx) do
        if IdxKeyPos(t, j) = keys[i] then
        begin
          if not t.Idx[j].Invalid then
          begin
            try
              BuildOneIndex(t, j);
            except
            end;
          end;
          Break;
        end;
    end;
  end;
end;

procedure TVTableDb.FlushDiskIdxOnCommit;
// Heap commit'i BASARILI olduktan sonra cagrilir. Damga, commit'in
// ARTIRDIGI tablo kapsam sayacidir (tablo basina durabil); boylece
// "damga == heap durumu" iliskisi surecler arasi da korunur.
var
  lst: TList<Int64>;
  kv: TPair<Int64, TDixHolder>;
  h: TDixHolder;
  i: Integer;
  stamp, fstamp, fsig: Int64;
  freason: string;
  drop: Boolean;
  peekOk: Boolean;
begin
  lst := TList<Int64>.Create;
  FIdxCs.Enter;
  try
    for kv in FDiskIdx do
      if kv.Value.Mutated or kv.Value.Stale then lst.Add(kv.Key);
  finally
    FIdxCs.Leave;
  end;
  try
    for i := 0 to lst.Count - 1 do
    begin
      h := nil;
      drop := False;
      FIdxCs.Enter;
      try
        if not FDiskIdx.TryGetValue(lst[i], h) then
        begin
          h := nil;
          Continue;
        end;
        // Damga HER ANAHTAR icin ayri cozulur: kapsam sayaci tablo basina.
        stamp := IndexStamp(Word(lst[i] shr 32));
        h.Lock.Enter;
        try
          if h.Stale then
          begin
            { SKILL31 §2: heap commit BASARILI oldu; stale tutucunun dosyasi
              artik kalici heap'e gore gecersizdir. Son okur birakinca
              (kimlik + meta guard'i ile) guvenli temizlenir. }
            h.RetireForDelete;
            drop := True;
          end
          else
          begin
          // YAZMA GUARD'I: baska bir oturum/surec bu indekse araya yazdiysa
          // bu agac onun satirlarini ICERMEZ. Uzerine yazmak o commit'i
          // silerdi (sessiz eksik satir). Dosya dokunulmadan birakilir;
          // sonraki okuma damga uyusmazligini gorup veriden yeniden kurar.
          peekOk := h.Tree.PeekMetaOnStream(fstamp, fsig, freason);
          if (not peekOk) or
             (fstamp <> h.BaseStamp) or (fsig <> h.Tree.Signature) then
          begin
            h.Mutated := False;
            if h.Tree <> nil then h.Tree.CommitOnClose := False;
            drop := True;
          end
          else if h.Mutated and (stamp <> h.PendingStamp + 1) then
          begin
            { SKILL31 §2 (S08): commit'ten sonra kapsam damgasi yalnizca
              kendi commit'imizle artmadi (baska yazar araya girdi). Agac
              o yazarin satirlarini icermez; guncel damgayla yazmak eksik
              indeksi kalici hale getirirdi. Dosyaya DOKUNMADAN birak. }
            h.Mutated := False;
            if h.Tree <> nil then h.Tree.CommitOnClose := False;
            drop := True;
          end
          else
          begin
            h.Tree.Stamp := stamp;
            { SKILL30 §1: Disk indeksi heap'ten turetilmis bir yapidir.
              Heap commit'i WAL + fsync ile zaten durabildir. Indeksin her
              commit'te ayrica fsync edilmesi 500 satirlik DELETE'te
              maliyetin ana kalemiydi (indeks basina 1 veri + 1 meta fsync).
              Bu yuzden commit'te indeks sayfalari/meta'si yazilir ama
              Durable=0 ile ertelenir; kapanis/yikimda FlushDurableDiskIdx
              veri sayfalarini fsync edip meta'yi Durable=1 yapar. Cokme
              halinde Durable=0 agac DixStampOk'tan gecmez; heap'ten yeniden
              kurulur. Boylece kalicilik kapatilmaz, yalniz turetilmis
              yapinin disk bariyeri ertelenir. }
            h.Tree.SyncOnCommit := False;
            try
              if (h.BulkOps <> nil) or (h.BulkList <> nil) then
                // SKILL22 P4: ertelenmis toplu kume -> tek yeniden insa.
                RebuildDiskIdxBulk(lst[i], h, stamp)
              else
                h.Tree.Commit;
              h.Mutated := False;
              h.BaseStamp := stamp;   // dosya artik bu damgada
              // SKILL31 §1: bellek damgasi burada KORELENMEZ; RefreshMemIdxStamps
              // yalniz commit oncesi taze olan kopyalari ilerletir, bayat
              // olanlari atar.
            except
              // Yazilamadi: dosya eski damgasinda kalir, yani gecersizdir;
              // sonraki okuma indeksi veriden yeniden insa eder. Sessiz
              // yanlis sonuc yok.
              h.Mutated := False;
              if h.Tree <> nil then h.Tree.CommitOnClose := False;
              drop := True;
            end;
          end;
          end;
        finally
          h.Lock.Leave;
        end;
        // BIRAKMA kilit DISINDA yapilir: tutucunun yikicisi ayni kilidi
        // kullanir; kilit tutarken _Release etmek use-after-free riskidir.
        if drop then
        begin
          drop := False;
          FDiskIdx.Remove(lst[i]);
          if h.DeleteOnRelease then
            FDixNeedRebuild.AddOrSetValue(lst[i], True);
        end
        else
          h := nil;
      finally
        FIdxCs.Leave;
      end;
      if h <> nil then
      begin
        h._Release;   // FIdxCs DISINDA
        h := nil;
      end;
    end;
  finally
    lst.Free;
  end;
end;

procedure TVTableDb.FreeIdxSkips;
var
  kv: TPair<Int64, TIdxSkip>;
begin
  FIdxCs.Enter;   // B-02
  try
    if FSkipIdx = nil then Exit;
    for kv in FSkipIdx do kv.Value._Release;   // R1
    FSkipIdx.Clear;
  finally
    FIdxCs.Leave;
  end;
end;

procedure TVTableDb.FlushRetiredSkips;
var
  lst: TList<TIdxSkip>;
  i: Integer;
begin
  if FRetiredSkips = nil then Exit;
  FIdxCs.Enter;
  try
    if FRetiredSkips.Count = 0 then Exit;
    lst := FRetiredSkips;
    FRetiredSkips := TList<TIdxSkip>.Create;
  finally
    FIdxCs.Leave;
  end;
  try
    for i := 0 to lst.Count - 1 do lst[i]._Release;
  finally
    lst.Free;
  end;
end;

procedure TVTableDb.SetIdxSkipFromEntries(const k: Int64; const E: TIdxEntries;
  AStamp: Int64);
var
  sk, old: TIdxSkip;
  ct: Byte;
  cts: TByteArray;
  st: Int64;   // P5: bu kopyanin ait oldugu heap durumu
begin
  // B-02: IdxCtypesByKey -> GetTable cagirir; FIdxCs TUTULMADAN hesaplanir.
  cts := IdxCtypesByKey(k);
  // SKILL31 §2 (S08): girdi taramasi bir heap durumundan uretildiyse
  // damga o taramadan ONCE alinmis olmalidir; sonradan okumak yabanci
  // commit'i icine katar ve eksik kopyayi taze gosterir.
  if AStamp >= 0 then
    st := AStamp
  else if FKvB = nil then
    st := 0
  else
    st := IndexStamp(Word(k shr 32));
  FIdxCs.Enter;
  try
    if Length(cts) = 0 then
    begin
      if not FIdxCtype.TryGetValue(k, ct) then ct := VCT_STR;
      SetLength(cts, 1);
      cts[0] := ct;
    end
    else if not FIdxCtype.TryGetValue(k, ct) then
      ct := cts[0];
  finally
    FIdxCs.Leave;
  end;
  // Skip listesi insasi (siralama) FIdxCs DISINDA yapilir: yaprak kilit
  // altinda uzun is yapilmaz. Sonuc kisa sureligine takas edilir.
  sk := TIdxSkip.Create(ct, cts);
  sk.LoadFromEntries(E);
  sk._AddRef;   // R1: sozlugun taban referansi (cikarmada _Release)
  FIdxCs.Enter;   // B-02
  try
    if FSkipIdx.TryGetValue(k, old) then old._Release;   // R1
    FSkipIdx.AddOrSetValue(k, sk);
    FMemStamp.AddOrSetValue(k, st);   // P5: kopya bu damgaya ait
  finally
    FIdxCs.Leave;
  end;
end;

procedure TVTableDb.NoteMemIdxStamp(const k: Int64);
var
  st: Int64;
begin
  if FMemStamp = nil then Exit;
  if FKvB = nil then
    st := 0
  else
    st := IndexStamp(Word(k shr 32));
  FIdxCs.Enter;
  try
    if FMemStamp <> nil then
      FMemStamp.AddOrSetValue(k, st);
  finally
    FIdxCs.Leave;
  end;
end;

procedure TVTableDb.DropMemIdxStamp(const k: Int64);
begin
  if FMemStamp = nil then Exit;
  FIdxCs.Enter;
  try
    if FMemStamp <> nil then
      FMemStamp.Remove(k);
  finally
    FIdxCs.Leave;
  end;;
end;

{ P5: kendi commit'imiz `.gen` kapsam damgasini artirir. O anda oturum ici
  kopyalar bu oturumun GUNCEL gorunumuyle aynidir (commit edilen her sey
  zaten kopyanin icinde) ve yeni damgada GECERLIDIR. Damgalari topluca
  tazelemek, commit'ten sonra her indeksli okumada O(n) yeniden insayi
  onler. YALNIZCA `.gen`i bizim commit'imiz artirdiginda cagrilir; yabanci
  commit'te damgalar ESKI kalir ve okuma yolu kopyayi atar. }
procedure TVTableDb.CaptureMemIdxStamps;
var
  keys: TArray<Int64>;
  k: Int64;
  i: Integer;
begin
  SetLength(FCommitStampKeys, 0);
  SetLength(FCommitStampBefore, 0);
  if FMemStamp = nil then Exit;
  FIdxCs.Enter;
  try
    SetLength(keys, FMemStamp.Count);
    i := 0;
    for k in FMemStamp.Keys do
    begin
      keys[i] := k;
      Inc(i);
    end;
  finally
    FIdxCs.Leave;
  end;
  SetLength(FCommitStampKeys, Length(keys));
  SetLength(FCommitStampBefore, Length(keys));
  for i := 0 to High(keys) do
  begin
    FCommitStampKeys[i] := keys[i];
    if FKvB = nil then
      FCommitStampBefore[i] := 0
    else
      FCommitStampBefore[i] := IndexStamp(Word(keys[i] shr 32));
  end;
end;

procedure TVTableDb.RefreshMemIdxStamps;
var
  keys: TArray<Int64>;
  befores: TArray<Int64>;
  cur: TArray<Int64>;
  k: Int64;
  i: Integer;
  oldSt, newSt: Int64;
begin
  if FMemStamp = nil then Exit;
  keys := FCommitStampKeys;
  befores := FCommitStampBefore;
  SetLength(FCommitStampKeys, 0);
  SetLength(FCommitStampBefore, 0);
  // Anahtarlar kilit ALTINDA toplanmistir; IndexStamp kilit DISINDA cozulur.
  SetLength(cur, Length(keys));
  for i := 0 to High(keys) do
  begin
    if FKvB = nil then
      cur[i] := 0
    else
      cur[i] := IndexStamp(Word(keys[i] shr 32));
  end;
  FIdxCs.Enter;
  try
    for i := 0 to High(keys) do
    begin
      k := keys[i];
      if not FMemStamp.TryGetValue(k, oldSt) then Continue;
      newSt := cur[i];
      if newSt = oldSt then Continue; // tablo kapsami degismedi
      { SKILL31 §1: yalniz commit oncesi taze olan kopya kendi commit'imizin
        tek kapsam artisiyla ilerletilebilir. Yabanci commit araya girdiyse
        (old <> before) veya artis birden fazlaysa kopya bayattir: at. }
      if (befores[i] = oldSt) and (newSt = oldSt + 1) then
        FMemStamp.AddOrSetValue(k, newSt)
      else
      begin
        if FSkipIdx.ContainsKey(k) then
          RetireIdxSkipLocked(k);
        FMemIdx.Remove(k);
        FMemStamp.Remove(k);
      end;
    end;
  finally
    FIdxCs.Leave;
  end;
end;

function TVTableDb.IdxSourceReady(TableId: Word; ColIdx: Integer): Boolean;
var
  k: Int64;
  has: Boolean;
begin
  k := IdxKey(TableId, ColIdx);
  FIdxCs.Enter;   // B-02
  try
    has := FMemIdx.ContainsKey(k) or FSkipIdx.ContainsKey(k) or
           (FIdxDirty.IndexOf(k) >= 0) or FDiskIdx.ContainsKey(k) or
           ((FDixNeedRebuild <> nil) and FDixNeedRebuild.ContainsKey(k));
  finally
    FIdxCs.Leave;
  end;
  if has then Exit(True);
  // SKILL12: kalici indeks dosyasi varsa kaynak HAZIRDIR (ilk okuma onu
  // diskten servis eder, RAM'e tamamini yuklemez). Dosya sistemi cagrisi
  // kilit DISINDA yapilir; tanim da dogrulanir ki yabanci/eskimis dosya
  // "hazir" sayilmasin.
  Result := FileExists(DiskIdxPath(k)) and (IdxPosOfKey(k) >= 0);
end;

function TVTableDb.TryGetIdxSource(TableId: Word; ColIdx: Integer;
  out Src: TIdxSource): Boolean;
var
  k: Int64;
  nm: string;
  t: TTableDef;
  j: Integer;
  e: TIdxEntries;
  sk: TIdxSkip;
  needFlush, hasSkip, hasMem, hasCt: Boolean;   // B-02
  ctypes: TByteArray;      // SKILL12
  ct: Byte;                // SKILL12
  memStamp, wasStamp: Int64;   // P5
  sk0: TIdxSkip;               // P5
begin
  Result := False;
  Src.Keep := nil;   // R1: managed alan; cagiran serbest birakmaz
  Src.Skip := nil;
  Src.Disk := nil;   // SKILL12
  Src.Holder := nil; // SKILL12
  SetLength(Src.Arr, 0);
  FlushRetiredSkips;
  k := IdxKey(TableId, ColIdx);
  if FById.TryGetValue(TableId, nm) then
  begin
    t := GetTable(nm);
    for j := 0 to High(t.Idx) do
      if (t.Idx[j].Col = ColIdx) and (t.Idx[j].Predicate = '') and
         (t.Idx[j].ExprText = '') and t.Idx[j].Invalid then
        Exit(False);
  end;
  // B-02: asama A - kisa kontrol FIdxCs altinda, bekleyenlerin flush'i
  // (GetTable/FKvB cagirabilir) FIdxCs DISINDA.
  needFlush := False;
  FIdxCs.Enter;
  try
    if FIdxDirty.IndexOf(k) >= 0 then
      needFlush := True;
  finally
    FIdxCs.Leave;
  end;
  if needFlush then
    FlushIdxPending(k);

  // P5: oturum ici indeks YALNIZCA kuruldugu heap durumu icin gecerlidir.
  // Baska bir oturum commit edince `.gen` kapsam damgasi artar; damga
  // karsilastirilmadan FSkipIdx/FMemIdx kullanilirsa indeksli okuma ESKI
  // sonucu (sessiz eksik satir) dondururken heap yeni veriyi gorur.
  // Uyusmazlikta oturum ici kopyalar atilir ve disk yolu (kendi damga
  // guard'i ile) devreye girer.
  if FKvB = nil then
    memStamp := 0
  else
    memStamp := IndexStamp(TableId);
  hasSkip := False;
  hasMem := False;
  FIdxCs.Enter;
  try
    if (not FMemStamp.TryGetValue(k, wasStamp)) or (wasStamp <> memStamp) then
    begin
      if FSkipIdx.TryGetValue(k, sk0) then
        sk0._Release;
      FSkipIdx.Remove(k);
      FMemIdx.Remove(k);
      FMemStamp.Remove(k);
    end
    else
    begin
      hasSkip := FSkipIdx.TryGetValue(k, sk);
      if not hasSkip then
        hasMem := FMemIdx.TryGetValue(k, e);
    end;
  finally
    FIdxCs.Leave;
  end;
  if (not hasSkip) and hasMem then
  begin
    SetIdxSkipFromEntries(k, e);   // FIdxCs disinda (siralama)
    FIdxCs.Enter;
    try
      hasSkip := FSkipIdx.TryGetValue(k, sk);
    finally
      FIdxCs.Leave;
    end;
  end;

  // SKILL12: DISK YOLU. Oturumda sicak skiplist yoksa (tipik olarak
  // yeniden acilmis veritabaninin ILK sorgusunda) indeks diskten servis
  // edilir; boylece tum indeksler RAM'e yuklenmez. Damga/imza uyusmazligi
  // olursa TryGetDiskIdx False doner ve asagidaki insa yolu calisir.
  if (not hasSkip) and (FDiskIdx.ContainsKey(k) or FileExists(DiskIdxPath(k))) then
  begin
    j := IdxPosOfKey(k);
    if j >= 0 then
    begin
      ct := 0;
      SetLength(ctypes, 0);
      if FById.TryGetValue(TableId, nm) then
      begin
        t := GetTable(nm);
        if (j <= High(t.Idx)) and (not t.Idx[j].Invalid) then
        begin
          ct := IdxCtypeOfPos(t, j);
          ctypes := IdxCtypesOf(t, j);
          if TryGetDiskIdx(k, t, j, ct, ctypes, Src) then
          begin
            Src.NParts := IdxNPartsByKey(k);
            Exit(True);
          end;
        end;
      end;
    end;
  end;

  // B-02: asama B - tembel insa seri kilitle (FIdxBuildCs) yapilir.
  // Insa FIdxCs TUTULMADAN calisir; FIdxBuildCs -> FIdxCs sirasi korunur.
  // R3: FEngCs TUTULURKEN insa yapilmaz. Aksi halde FEngCs -> FIdxBuildCs
  // ters cevrilmesi, FIdxBuildCs tutan baska bir parcacigin FEngCs
  // beklemesiyle kilitlenir. Kaynak sunulmaz: cagiran tam taramaya duser.
  if (not hasSkip) and (not EngGateHeldNow) then
  begin
    FIdxBuildCs.Enter;
    try
      FIdxCs.Enter;
      try
        hasSkip := FSkipIdx.TryGetValue(k, sk);
        if (not hasSkip) and FMemIdx.TryGetValue(k, e) then
          hasMem := True;
      finally
        FIdxCs.Leave;
      end;
      if (not hasSkip) and hasMem then
      begin
        SetIdxSkipFromEntries(k, e);
        FIdxCs.Enter;
        try
          hasSkip := FSkipIdx.TryGetValue(k, sk);
        finally
          FIdxCs.Leave;
        end;
      end;
      if (not hasSkip) and FById.TryGetValue(TableId, nm) then
      begin
        t := GetTable(nm);
        for j := 0 to High(t.Idx) do
          if (t.Idx[j].Col = ColIdx) and not t.Idx[j].Invalid then
          begin
            BuildOneIndex(t, j);
            Break;
          end;
      end;
      FIdxCs.Enter;
      try
        hasSkip := FSkipIdx.TryGetValue(k, sk);
      finally
        FIdxCs.Leave;
      end;
    finally
      FIdxBuildCs.Leave;
    end;
  end;

  if hasSkip then
  begin
    // R1: yasam referansi FIdxCs ALTINDA alinir. Onceki aramadan bu yana
    // indeks kaldirilmis/yeniden kurulmus olabilir; bu yuzden sozluk burada
    // yeniden dogrulanir. Src.Keep (managed IInterface) kaydin her
    // kopyasinda AddRef/_Release yapar; son okuyucu birakana kadar nesne
    // yasar. Boylece Src.Skip kilit BIRAKTIKTAN sonra da guvenle yinelenir.
    hasSkip := False;
    FIdxCs.Enter;
    try
      if FSkipIdx.TryGetValue(k, sk) then
      begin
        Src.Keep := sk;   // R1: okuyucunun yasam referansi
        hasSkip := True;
      end;
    finally
      FIdxCs.Leave;
    end;
    if hasSkip then
    begin
      Src.Skip := sk;
      Src.Ctype := sk.Cmp.Ctype;
      Src.NParts := IdxNPartsByKey(k);
      Exit(True);
    end;
  end;
  // PK lazy index / dizi yedegi: eski yolu kullan.
  if TryGetMemIndex(TableId, ColIdx, e) then
  begin
    Src.Arr := e;
    FIdxCs.Enter;
    try
      hasCt := FIdxCtype.TryGetValue(k, Src.Ctype);
    finally
      FIdxCs.Leave;
    end;
    if not hasCt then
    begin
      // PK indeksi T.Idx listesinde degildir; bu yuzden FIdxCtype'ta
      // kaydi yoktur. Varsayilan VCT_STR yanlistir: INTEGER PK'da
      // ikili arama metin karsilastirmasi yapar ve aralik sorgulari
      // (id < 101, BETWEEN ...) yanlis sonuc dondurur.
      if FById.TryGetValue(TableId, nm) then
      begin
        t := GetTable(nm);
        if (ColIdx >= 0) and (ColIdx <= High(t.Cols)) then
          Src.Ctype := t.Cols[ColIdx].Ctype
        else
          Src.Ctype := VCT_STR;
      end
      else
        Src.Ctype := VCT_STR;
    end;
    Src.NParts := IdxNPartsByKey(k);
    Result := True;
  end;
end;

function TVTableDb.TryGetMemIndex(TableId: Word; ColIdx: Integer; out Entries: TIdxEntries): Boolean;
// Indeksin OKUNABILIR tek noktasi. Burada bekleyen islemler uygulanir;
// hicbir sorgu yarim veya bozuk indeks gormez.
//
// Indeksler TENBEL yuklenir: ilk okumada veriden kurulur. ONCEDEN Open'da
// TUM indeksler EAGER kuruluyordu; 95.000 satirlik bir tabloda yalnizca
// dosya acilisi 4,5 saniye suruyordu. Artik yalnizca GERCEKTEN sorgulanan
// indeks kurulur (index kullanmayan tabloda ek yuk yok).
var
  k: Int64;
  nm: string;
  t: TTableDef;
  j: Integer;
  dirty: Boolean;
  needFlush, hasMem, hasSkip: Boolean;   // B-02
  sk: TIdxSkip;
  a: TVDbSkipEntryArray;
  memStamp, wasStamp: Int64;   // P5
  sk0: TIdxSkip;               // P5
begin
  // R-22 Full: bu kolon uzerindeki NORMAL indekslerden biri INVALID ise
  // (concurrent insa suruyor / yarida kaldi) indeks OKUNMAZ ve bekleyen
  // islemler FLUSH EDILMEZ: ops finalize'a dek birikir (catch-up kaynagi).
  // Erken cikis planlayiciyi otomatik seq scan'a dusurur; sorgu sonucu
  // dogru kalir (indekssiz yol zaten her zaman dogrudur).
  if FById.TryGetValue(TableId, nm) then
  begin
    t := GetTable(nm);
    for j := 0 to High(t.Idx) do
      if (t.Idx[j].Col = ColIdx) and (t.Idx[j].Predicate = '') and
         (t.Idx[j].ExprText = '') and t.Idx[j].Invalid then
        Exit(False);
  end;
  k := IdxKey(TableId, ColIdx);
  // B-02: asama A - kisa kontrol FIdxCs altinda; flush (GetTable/FKvB)
  // FIdxCs DISINDA.
  FIdxCs.Enter;
  try
    needFlush := FIdxDirty.IndexOf(k) >= 0;
  finally
    FIdxCs.Leave;
  end;
  if needFlush then
    FlushIdxPending(k);

  // P5: bellek kopyasi yalnizca kuruldugu heap durumu icin gecerlidir
  // (bkz. TryGetIdxSource aciklamasi). Yabanci commit sonrasi bayat kopya
  // atilir; aksi halde indeksli okuma sessiz eksik satir dondururdu.
  if FKvB = nil then
    memStamp := 0
  else
    memStamp := IndexStamp(TableId);
  hasMem := False;
  hasSkip := False;
  FIdxCs.Enter;
  try
    if (not FMemStamp.TryGetValue(k, wasStamp)) or (wasStamp <> memStamp) then
    begin
      if FSkipIdx.TryGetValue(k, sk0) then
        sk0._Release;
      FSkipIdx.Remove(k);
      FMemIdx.Remove(k);
      FMemStamp.Remove(k);
    end
    else
    begin
      hasMem := FMemIdx.TryGetValue(k, Entries);
      if not hasMem then
        hasSkip := FSkipIdx.TryGetValue(k, sk);
    end;
  finally
    FIdxCs.Leave;
  end;
  if (not hasMem) and hasSkip then
  begin
    // H3: dizi yalnizca cold okuma icin skiplist'ten malzeme edilir.
    // Malzeme etme (uzun is) FIdxCs DISINDA yapilir.
    sk.List.All(a);
    SetLength(Entries, Length(a));
    for j := 0 to High(a) do
    begin
      Entries[j].Key := a[j].Key;
      Entries[j].Pk := a[j].Value;
      Entries[j].Cov := a[j].Cov;
    end;
    FIdxCs.Enter;
    try
      FMemIdx.AddOrSetValue(k, Entries);
      FMemStamp.AddOrSetValue(k, memStamp);   // P5: yakalanan damgaya bagla
    finally
      FIdxCs.Leave;
    end;
    hasMem := True;
  end;
  if (not hasMem) and (not EngGateHeldNow) then
  begin
    // B-02: asama B - tembel insa seri kilitle; tarama FIdxCs YOKKEN.
    // R3: FEngCs tutulurken bu blok CALISMAZ (kaynak sunulmaz).
    FIdxBuildCs.Enter;
    try
      FIdxCs.Enter;
      try
        hasMem := FMemIdx.TryGetValue(k, Entries);
        if not hasMem then
          hasSkip := FSkipIdx.TryGetValue(k, sk);
      finally
        FIdxCs.Leave;
      end;
      if (not hasMem) and (not hasSkip) and FById.TryGetValue(TableId, nm) then
      begin
        t := GetTable(nm);
        for j := 0 to High(t.Idx) do
          if (t.Idx[j].Col = ColIdx) and not t.Idx[j].Invalid then   // R-22
          begin
            BuildOneIndex(t, j);
            Break;
          end;
      end;
      FIdxCs.Enter;
      try
        if not hasMem then
          hasMem := FMemIdx.TryGetValue(k, Entries);
      finally
        FIdxCs.Leave;
      end;
    finally
      FIdxBuildCs.Leave;
    end;
  end;
  // B-02: bu arada baska bir okur skip listesi kurup dizi onbellegini
  // gecersiz kilmis olabilir; skiplist'ten malzeme et.
  if (not hasMem) and hasSkip then
  begin
    sk.List.All(a);
    SetLength(Entries, Length(a));
    for j := 0 to High(a) do
    begin
      Entries[j].Key := a[j].Key;
      Entries[j].Pk := a[j].Value;
      Entries[j].Cov := a[j].Cov;
    end;
    FIdxCs.Enter;
    try
      FMemIdx.AddOrSetValue(k, Entries);
      FMemStamp.AddOrSetValue(k, memStamp);   // P5
    finally
      FIdxCs.Leave;
    end;
    hasMem := True;
  end;
  Result := hasMem;
  // PK lazy index: T.Idx'te PK icin normal indeks YOKSA ve bu kolon
  // PK kolonuysa, ayri bir sirali diziden cevapla. Boylece BETWEEN/
  // ORDER BY range query'leri Seq Scan yerine Index Scan yapar.
  // T.Idx'e kayit YAPILMAZ (IndexNames/CheckConstraints etkilenmez).
  if (not Result) and FById.TryGetValue(TableId, nm) then
  begin
    t := GetTable(nm);
    if (t.PkIndex >= 0) and (ColIdx = t.PkIndex) then
    begin
      // B-02: asama A
      FIdxCs.Enter;
      try
        dirty := True;
        FPkIdxDirty.TryGetValue(TableId, dirty);
        hasMem := FPkIdx.TryGetValue(TableId, Entries);
      finally
        FIdxCs.Leave;
      end;
      if (not hasMem) or dirty then
      begin
        // R3: FEngCs tutulurken insa yapilamaz. Bellekteki dizi yok ya
        // da bayatsa kaynak SUNULMAZ; cagiran tam taramaya duser.
        if EngGateHeldNow then Exit(False);
        // B-02: asama B - BuildPkIdx (tarama) FIdxCs YOKKEN.
        FIdxBuildCs.Enter;
        try
          FIdxCs.Enter;
          try
            dirty := True;
            FPkIdxDirty.TryGetValue(TableId, dirty);
            hasMem := FPkIdx.TryGetValue(TableId, Entries);
          finally
            FIdxCs.Leave;
          end;
          if (not hasMem) or dirty then
          begin
            BuildPkIdx(t, Entries);
            FIdxCs.Enter;
            try
              FPkIdx.AddOrSetValue(TableId, Entries);
              FPkIdxDirty.AddOrSetValue(TableId, False);
              FIdxCtype.AddOrSetValue(IdxKey(TableId, ColIdx),
                t.Cols[t.PkIndex].Ctype);
              // P-65: HasIdxWork onbellegi artik bu tabloda IdxAddRow gerektirir.
              FHasIdxWorkTid := 0;
            finally
              FIdxCs.Leave;
            end;
            // H25: PK lazy index'i canli skiplist olarak da kur. Sonraki
            // yazmalar FIdxOps ile O(log N) guncellenir; tam yeniden insa yok.
            SetIdxSkipFromEntries(IdxKey(TableId, ColIdx), Entries);
          end;
        finally
          FIdxBuildCs.Leave;
        end;
      end;
      Result := True;
    end;
  end;
end;

function TVTableDb.IndexNames(const Table: string): TStrArray;
var
  t: TTableDef;
  i: Integer;
begin
  t := GetTable(Table);
  SetLength(Result, Length(t.Idx));
  for i := 0 to High(t.Idx) do
    Result[i] := t.Idx[i].Name;
end;

procedure TVTableDb.CreateIndex(const Table, IndexName, Col: string);
begin
  CreateIndexCols(Table, IndexName, [Col]);
end;

procedure TVTableDb.CreateIndexCols(const Table, IndexName: string;
  const Cols: TStrArray; Unique: Boolean; const Predicate: string = '';
  const ExprText: string = ''; const Incl: TStrArray = nil;
  Concurrent: Boolean = False);   // F-18, F-19, R-22 Full
var
  t: TTableDef;
  ci, j, i: Integer;
  kv: TPair<string, TTableDef>;
  nm: string;
  cis: TIntArray;
  inis: TIntArray;   // F-19
begin
  // R-22 Full: PostgreSQL ile ayni kural — CONCURRENTLY islem (batch)
  // icinde kullanilamaz. Insa, geri alinamayan yan etkiler birakir
  // (arka plan insasaci + INVALID sema kaydi); batch abort'u bu
  // durumlarin ayrilmasini imkansiz kilardi.
  if Concurrent and FKvB.InBatch then
    raise EVDbException.Create(ecInvalidState,
      'CREATE INDEX CONCURRENTLY islem icinde kullanilamaz');
  t := GetTable(Table);
  nm := VDbNorm(IndexName);
  if nm = '' then raise EVDbException.Create(ecInvalidName, 'index adi bos olamaz');
  // F-19: INCLUDE kolonlari cozumlenir (yineleme ve anahtarla cakisma yasak)
  if Length(Incl) > 0 then
  begin
    SetLength(inis, Length(Incl));
    for i := 0 to High(Incl) do
    begin
      inis[i] := FindCol(t, Incl[i]);
      if inis[i] < 0 then
        raise EVDbException.Create(ecColumnNotFound, 'INCLUDE kolonu yok: ' + Incl[i]);
      for j := 0 to i - 1 do
        if inis[j] = inis[i] then
          raise EVDbException.Create(ecColumnExists,
            'INCLUDE kolonu iki kez: ' + Incl[i]);
      for j := 0 to High(Cols) do
        if VDbNorm(t.Cols[inis[i]].Name) = VDbNorm(Cols[j]) then
          raise EVDbException.Create(ecColumnExists,
            'INCLUDE kolonu anahtar kolonla ayni: ' + Incl[i]);
    end;
  end;
  // F-18: ifade indeksi — TColCol yok, ifade metni anahtari belirler
  if ExprText <> '' then
  begin
    for kv in FTables do
      for j := 0 to High(kv.Value.Idx) do
        if kv.Value.Idx[j].Name = nm then
          raise EVDbException.Create(ecIndexExists, 'index var: ' + IndexName);
    SetLength(t.Idx, Length(t.Idx) + 1);
    t.Idx[High(t.Idx)].Name := nm;
    t.Idx[High(t.Idx)].Col := -1;              // F-18: kolon adresi gecersiz
    t.Idx[High(t.Idx)].Cols := nil;
    t.Idx[High(t.Idx)].Uniq := Unique;
    t.Idx[High(t.Idx)].Predicate := Predicate;
    t.Idx[High(t.Idx)].ExprText := ExprText;
    t.Idx[High(t.Idx)].Incl := Copy(inis, 0, Length(inis));   // F-19
    t.Idx[High(t.Idx)].Invalid := Concurrent;  // R-22: insa INVALID baslar
    FTables.AddOrSetValue(t.Name, t);
    MarkSchema;
    // R-22 Full: CONCURRENTLY -> insa ARKA PLANDA baslar (anlik goruntu
    // alinir, is parcacigi siralar); cumle HEMEN doner. Finalize bir
    // sonraki cumlede (PollConcurrentIndexes) yapilir.
    if Concurrent then
      StartConcBuild(t, High(t.Idx))
    else
      BuildOneIndex(t, High(t.Idx));
    Exit;
  end;
  if Length(Cols) = 0 then raise EVDbException.Create(ecColumnNotFound, 'kolon yok');
  // kolonlar cozumlenir ve TEKRARSIZ olmalidir
  SetLength(cis, Length(Cols));
  for i := 0 to High(Cols) do
  begin
    cis[i] := FindCol(t, Cols[i]);
    if cis[i] < 0 then raise EVDbException.Create(ecColumnNotFound, 'kolon yok: ' + Cols[i]);
    for j := 0 to i - 1 do
      if cis[j] = cis[i] then
        raise EVDbException.Create(ecColumnExists, 'ayni kolon iki kez: ' + Cols[i]);
  end;
  for kv in FTables do
    for j := 0 to High(kv.Value.Idx) do
      if kv.Value.Idx[j].Name = nm then
        raise EVDbException.Create(ecIndexExists, 'index var: ' + IndexName);
  // Ayni ILK kolona ikinci indeks kurulamaz (indeks anahtari ilk kolona
  // gore uretilir; ayrica sorgu planlayici da ilk kolonu kullanir).
  // F-17: PARTIAL indeks istisnadir â€” ayni kolonda bir normal indeks varsa
  // birlikte yasayabilirler (farkli satir kumesi).
  for j := 0 to High(t.Idx) do
    if (t.Idx[j].Col = cis[0]) and not (Predicate <> '') then
    begin
      if Copy(t.Idx[j].Name, 1, 17) = 'sqlite_autoindex_' then
      begin
        t.Idx[j].Name := nm;
        FTables.AddOrSetValue(t.Name, t);
        MarkSchema;
        Exit;
      end;
      raise EVDbException.Create(ecIndexExists, 'kolonda index var: ' + Cols[0]);
    end;
  SetLength(t.Idx, Length(t.Idx) + 1);
  t.Idx[High(t.Idx)].Name := nm;
  t.Idx[High(t.Idx)].Col := cis[0];
  t.Idx[High(t.Idx)].Uniq := Unique;   // F2-23
  t.Idx[High(t.Idx)].Predicate := Predicate;   // F-17 (bos = normal indeks)
  t.Idx[High(t.Idx)].ExprText := '';            // F-18 (bu yol kolon indeksidir)
  t.Idx[High(t.Idx)].Incl := Copy(inis, 0, Length(inis));   // F-19
  t.Idx[High(t.Idx)].Invalid := Concurrent;     // R-22: insa INVALID baslar
  if Length(cis) > 1 then
  begin
    SetLength(t.Idx[High(t.Idx)].Cols, Length(cis));
    for i := 0 to High(cis) do
      t.Idx[High(t.Idx)].Cols[i] := cis[i];
  end;
  // F2-23: TEK KOLONLU `CREATE UNIQUE INDEX` icin kolon bayragi da
  // isaretlenir; aksi halde CheckConstraints'in O(1) hizli yolu bu
  // indeksi hic dikkate almaz ve kisit zorlanmaz. (Cok kolonlu indeksler
  // icin yalniz TIdxDef.Uniq yeterlidir.)
  // DIKKAT: BuildOneIndex "deger -> sahip pk" haritasini kurarken bu bayraÄŸÄ±
  // okur; bu yuzden BuildOneIndex ONCESINCE isaretlenmelidir.
  if Unique and (Length(t.Idx[High(t.Idx)].Cols) = 0) then
    t.Cols[cis[0]].Unique := True;
  FTables.AddOrSetValue(t.Name, t);
  MarkSchema;
  // R-22 Full: CONCURRENTLY -> arka plan insasi (bkz. yukaridaki ifade
  // yolu). Cume HEMEN doner; finalize bir sonraki cumlede yapilir.
  if Concurrent then
    StartConcBuild(t, High(t.Idx))
  else
    // BuildOneIndex, ilk kolon UNIQUE ise "deger -> sahip pk" haritasini da kurar
    BuildOneIndex(t, High(t.Idx));
end;

procedure TVTableDb.DropIndex(const IndexName: string);
var
  kv: TPair<string, TTableDef>;
  t: TTableDef;
  j, m: Integer;
  nm: string;
  kk: Int64;
  ip: string;
begin
  nm := VDbNorm(IndexName);
  // R-22 Full: bu indeks icin surmekte olan CONCURRENTLY insasi varsa
  // durdurulur (sonuctan vazgecilir; indeks zaten siliniyor).
  StopConcBuilders(nm);
  for kv in FTables do
    for j := 0 to High(kv.Value.Idx) do
      if kv.Value.Idx[j].Name = nm then
      begin
        t := kv.Value;
        kk := IdxKeyPos(t, j);
        ip := DiskIdxPath(kk);
        // indeks hem bellekten hem de tampondan KALDIRILIR
        DropIdxPend(kk);   // F-17: partial indeks anahtari
        FIdxCs.Enter;   // B-02
        try
          FMemIdx.Remove(kk);
          DropMemIdxStamp(kk);
          if FSkipIdx.ContainsKey(kk) then
          begin
            FSkipIdx[kk]._Release;   // R1
            FSkipIdx.Remove(kk);
          end;
          FIdxCtype.Remove(kk);
          FDixNeedRebuild.Remove(kk);
        finally
          FIdxCs.Leave;
        end;
        // SKILL12: kalici disk indeksi de kapatilir ve dosyasi silinir.
        // Aksi halde ayni adla yeniden olusturulan indeks ESKI dosyayi
        // acabilirdi (imza ayni) - dosya silinerek bu risk kapatilir.
        // SKILL31 §2: aktif tutucu varsa retire edilir (okur bitince
        // dosya silinir); yoksa dosya dogrudan silinir.
        if not RetireDiskIdx(kk) then
          if FileExists(ip) then DeleteFile(ip);
        for m := j to High(t.Idx) - 1 do
          t.Idx[m] := t.Idx[m + 1];
        SetLength(t.Idx, Length(t.Idx) - 1);
        FTables.AddOrSetValue(t.Name, t);
        MarkSchema;
        Exit;
      end;
  raise EVDbException.Create(ecIndexNotFound, 'index yok: ' + IndexName);
end;

procedure TVTableDb.CreateTable(const Name: string; const Cols: TColArray; PkIndex: Integer;
  const Checks: TWhereGroups; const Fks: array of TFkDef;
  const PartitionType: string = ''; const PartitionCol: string = '';
  const PartitionValues: TStringList = nil);
var
  t: TTableDef;
  i, j: Integer;
  rt: TTableDef;
  rc: Integer;
  n: Integer;        // R-13 Full: HASH bolum sayisi
  pc: TPkOrdCache;
begin
  // F2-14: Bos tablo adi KABUL EDIYORDU. `VDbNorm('')` bos string
  // dondugu icin tablo anahtari olarak '' kaydediliyordu; sonraki
  // `VDbHashKey('', pk)` da bozuk/ortak anahtar uretiyor ve tablo
  // listede gorunmez hale geliyordu.
  if Trim(Name) = '' then raise EVDbException.Create(ecInvalidName, 'tablo adi bos olamaz');
  if TableExists(Name) then raise EVDbException.Create(ecTableExists, 'tablo var: ' + Name);
  PkOrdInvalidateAll;
  if Length(Cols) = 0 then raise EVDbException.Create(ecColumnNotFound, 'kolon yok');
  // F2-22: PRIMARY KEY tanimlanmadiysa -1 kalir (PK yok). Once 0'a
  // zorlaniyordu; boylece PK'siz tabloda ilk kolon PK saniliyor ve
  // satir anahtari olarak kullaniliyordu (ortuk UNIQUE).
  if (PkIndex < 0) or (PkIndex >= Length(Cols)) then PkIndex := -1;
  if FNextId >= $FFFF then raise EVDbException.Create(ecLimit, 'tablo limit (65534)');
  t.TableId := FNextId; Inc(FNextId);
  t.Name := VDbNorm(Name);
  // DIKKAT (F-33/F-34): TTableDef bir RECORD ve yerel degisken; FPC
  // managed alanlari (string/dinamik dizi) sifirlamadan birakir. Bu
  // alanlar ATANMADIGI icin yeni olusturulan bir tablo "view"
  // sanilabiliyordu: `INSERT INTO fl ...` -> "view uzerine INSERT
  // yapilamaz (guncellenemez view): fl". Ayni sekil IsMaterializedView
  // ve SelectStmt/SelectText de kirli kaliyordu.
  // NOT: FillChar kullanilmiyor - record'da managed alan var, sifirlama
  // finalizasyonu bozabilir; tek tek atama guvenli.
  t.IsView := False;
  t.IsMaterializedView := False;
  t.SelectStmt := nil;
  t.SelectText := '';
  { SKILL6 03 (F-49): HasNulls da managed olmayan bir alan; yerel record'da
    acikca sifirlanmazsa stack copu kalir ve yeni tablo rastgele "NULL
    tasiyor" sayilir. Bu da TUM akis hizli yollarini kapatir. }
  t.HasNulls := False;
  t.FRowEstimate := 1000;      // R-15: varsayılan tahmin
  t.FLastAnalyze := 0;         // R-15: henüz analiz edilmedi
  SetLength(t.Cols, Length(Cols));
  for i := 0 to High(Cols) do
  begin
    if Trim(Cols[i].Name) = '' then raise EVDbException.Create(ecInvalidName, 'kolon adi bos olamaz');
    t.Cols[i].Name := VDbNorm(Cols[i].Name);
    t.Cols[i].Ctype := Cols[i].Ctype;
    t.Cols[i].NotNull := Cols[i].NotNull;
    t.Cols[i].Unique := Cols[i].Unique;
    t.Cols[i].HasDef := Cols[i].HasDef;
    t.Cols[i].Def := Cols[i].Def;
    t.Cols[i].Collate := Cols[i].Collate;   // R-20
    t.Cols[i].Generated := Cols[i].Generated;   // M10
    t.Cols[i].GenExpr := Cols[i].GenExpr;
    t.Cols[i].Identity := Cols[i].Identity;     // M10: IDENTITY
    t.Cols[i].VecDim := Cols[i].VecDim;         // M4: VECTOR(n)
    t.Cols[i].Encrypted := Cols[i].Encrypted;   // M6
    { SKILL14: DECIMAL(p,s) hassasiyet/olcek kopyalanmali; aksi halde
      tablo tanimi olusturulurken (p,s) kaybolur ve yazma yolunda
      yuvarlama/tasma denetimi devre disi kalir. }
    t.Cols[i].Prec := Cols[i].Prec;
    t.Cols[i].Scale := Cols[i].Scale;
    t.Cols[i].ColKeyId := Cols[i].ColKeyId;
  end;
  // M10: IDENTITY dogrulamalari. Tek kolon, tamsayi tipi, DEFAULT/GENERATED
  // ile ayni anda kullanilamaz; ALWAYS/BY DEFAULT NOT NULL anlamina gelir.
  j := 0;
  n := -1;
  for i := 0 to High(t.Cols) do
    if t.Cols[i].Identity <> 0 then
    begin
      Inc(j);
      n := i;
      if j > 1 then
        raise EVDbException.Create(ecInvalidArgument,
          'tabloda en fazla bir IDENTITY kolonu olabilir: ' + t.Name);
      if t.Cols[i].Ctype <> VCT_INT then
        raise EVDbException.Create(ecInvalidArgument,
          'IDENTITY kolonu tamsayi olmali: ' + t.Cols[i].Name);
      if t.Cols[i].HasDef then
        raise EVDbException.Create(ecInvalidArgument,
          'IDENTITY kolonu DEFAULT ile birlikte kullanilamaz: ' +
          t.Cols[i].Name);
      if t.Cols[i].Generated then
        raise EVDbException.Create(ecInvalidArgument,
          'IDENTITY kolonu GENERATED ifadesiyle birlikte kullanilamaz: ' +
          t.Cols[i].Name);
      t.Cols[i].NotNull := True;
    end;
  // PK tanimlanmamis bir tabloda IDENTITY kolonu satir anahtari olur;
  // boylece sentetik PK sayaci ile identity sayaci ayni anda tuketilmez.
  if (PkIndex < 0) and (n >= 0) then PkIndex := n;
  t.PkIndex := PkIndex;
  // M6: sifreli kolon dogrulamalari. PK sifrelenemez (satir anahtari
  // duz metin PK'dan uretilir); yalnizca metin/BLOB tipleri desteklenir.
  for i := 0 to High(t.Cols) do
    if t.Cols[i].Encrypted then
    begin
      if i = t.PkIndex then
        raise EVDbException.Create(ecInvalidArgument,
          'PRIMARY KEY kolonu sifrelenemez: ' + t.Cols[i].Name);
      if not (t.Cols[i].Ctype in [VCT_STR, VCT_DATE, VCT_DATETIME,
        VCT_TIME, VCT_BLOB]) then
        raise EVDbException.Create(ecInvalidArgument,
          'yalnizca metin/BLOB kolonu sifrelenebilir: ' + t.Cols[i].Name);
      CheckColEncryption;
      t.Cols[i].ColKeyId := FKvB.EnsureColumnKey;
    end;
  t.AutoInc := 0;
SetLength(t.Idx, 0);
   for i := 0 to High(t.Cols) do
     if t.Cols[i].Unique and (i <> t.PkIndex) then
     begin
       SetLength(t.Idx, Length(t.Idx) + 1);
       t.Idx[High(t.Idx)].Name := 'sqlite_autoindex_' + t.Name + '_' + IntToStr(i + 1);
       t.Idx[High(t.Idx)].Col := i;
     end;
  // CHECK: kolon indexleri gecerli mi? Ctype kolon taniminden turetilir.
  for i := 0 to High(Checks) do
    for j := 0 to High(Checks[i]) do
      if (Checks[i][j].Col < 0) or (Checks[i][j].Col >= Length(t.Cols)) then
        raise EVDbException.Create(ecCheckViolation, 'CHECK kolonu gecersiz');
  t.Checks := Copy(Checks, 0, Length(Checks));
  for i := 0 to High(t.Checks) do
    for j := 0 to High(t.Checks[i]) do
      t.Checks[i][j].Ctype := t.Cols[t.Checks[i][j].Col].Ctype;
  // FOREIGN KEY: hedef tablo/kolon var mi?
  // F2-12: KENDINE referans ( dugum(id, parent REFERENCES dugum(id)) )
  // CreateTable aninda tablo henuz FTables'a YAZILMAMIS olurdu; hedef
  // tablo "yok" sanilip reddediliyordu -> self-referans FK hic kurulamazdi.
  // Artik kendi tablo da hedef sayilir.
  SetLength(t.Fks, Length(Fks));
  for i := 0 to High(Fks) do
  begin
    if (Fks[i].Col < 0) or (Fks[i].Col >= Length(t.Cols)) then
      raise EVDbException.Create(ecForeignKeyViolation, 'FK kolonu gecersiz');
    if VDbNorm(Fks[i].RefTable) <> t.Name then
      if not FTables.TryGetValue(VDbNorm(Fks[i].RefTable), rt) then
        raise EVDbException.Create(ecForeignKeyViolation, 'FK hedef tablo yok: ' + Fks[i].RefTable);
    if VDbNorm(Fks[i].RefTable) = t.Name then
      rt := t
    else
      FTables.TryGetValue(VDbNorm(Fks[i].RefTable), rt);
    rc := FindCol(rt, Fks[i].RefCol);
    if rc < 0 then
      raise EVDbException.Create(ecForeignKeyViolation, 'FK hedef kolon yok: ' + Fks[i].RefCol);
    // F2-12: ONCEDEN oz-yinelemeli (kendine referans veren) FK burada
    // reddediliyordu: "oz-yinelemeli FK yok (v1)". Bu, agac/yol gibi
    // kendini referans alan YAPILARI kurmayi tamamen engelliyordu.
    // Artik izin veriliyor; DELETE/DELETE zincirinde derinlik korumasi
    // (FCascadeDepth) donguleri yakalar.
    t.Fks[i].Col := Fks[i].Col;
    t.Fks[i].RefTable := VDbNorm(Fks[i].RefTable);
    t.Fks[i].RefCol := VDbNorm(Fks[i].RefCol);
    t.Fks[i].OnDelete := VDbFkAction(Fks[i].OnDelete);
    t.Fks[i].OnUpdate := VDbFkAction(Fks[i].OnUpdate);
    t.Fks[i].Deferrable := Fks[i].Deferrable;   // R-11
  end;
  // R-13 Full: bolme (partitioning) tanimini kaydet ve dogrula.
  // Onceden parser'in cikardigi degerler CreateTable'a geliyor ama
  // HICBIR YERDE saklanmiyordu (parametreler yok sayiliyordu).
  t.PartType := UpperCase(Trim(PartitionType));
  t.PartCol := '';
  SetLength(t.PartVals, 0);
  if t.PartType <> '' then
  begin
    t.PartCol := VDbNorm(PartitionCol);
    j := 0;
    while (j < Length(t.Cols)) and (T.Cols[j].Name <> t.PartCol) do Inc(j);
    if j >= Length(t.Cols) then
      raise EVDbException.Create(ecColumnNotFound,
        'bolme kolonu tabloda yok: ' + t.PartCol);
    if t.PartType = 'HASH' then
    begin
      // PartVals[0] = bolum sayisi (parser 'PARTITIONS n' okur)
      if (PartitionValues = nil) or (PartitionValues.Count < 1) then
        raise EVDbException.Create(ecSyntaxError,
          'HASH bolme icin PARTITIONS n gerekir');
      n := StrToIntDef(Trim(PartitionValues[0]), 0);
      if (n < 1) or (n > 1024) then
        raise EVDbException.Create(ecSyntaxError,
          'HASH bolum sayisi 1..1024 arasinda olmali');
      SetLength(t.PartVals, 1);
      t.PartVals[0] := IntToStr(n);
    end
    else if t.PartType = 'LIST' then
    begin
      if (PartitionValues = nil) or (PartitionValues.Count < 1) then
        raise EVDbException.Create(ecSyntaxError,
          'LIST bolme icin VALUES IN (...) gerekir');
      SetLength(t.PartVals, PartitionValues.Count);
      for i := 0 to PartitionValues.Count - 1 do
        t.PartVals[i] := PartitionValues[i];
    end
    else if t.PartType = 'RANGE' then
    begin
      if (PartitionValues = nil) or (PartitionValues.Count < 2) then
        raise EVDbException.Create(ecSyntaxError,
          'RANGE bolme icin VALUES BETWEEN a AND b gerekir');
      SetLength(t.PartVals, 2);
      t.PartVals[0] := PartitionValues[0];
      t.PartVals[1] := PartitionValues[1];
    end
    else
      raise EVDbException.Create(ecSyntaxError,
        'bilinmeyen bolme tipi: ' + t.PartType + ' (HASH/LIST/RANGE)');
  end;
  FTables.Add(t.Name, t);
  FById.Add(t.TableId, t.Name);
  { SKILL27 P2: yeni tablo KESIN bos; INT PK ordinal onbellegi gecerli
    bos olarak kurulur (sonraki eklemeler PkOrdAdd ile surdurulur). }
  if (t.PkIndex >= 0) and (t.PkIndex <= High(t.Cols)) and
     (t.Cols[t.PkIndex].Ctype = VCT_INT) then
  begin
    pc := TPkOrdCache.Create;
    pc.Valid := True;
    pc.Count := 0;
    pc.AliveCount := 0;
    FPkOrd.AddOrSetValue(t.TableId, pc);
  end;
  MarkSchema;
end;

procedure TVTableDb.DropTable(const Name: string);
var
  t: TTableDef;
  kv2: TPair<string, TTableDef>;
  keys: TQWordArray;
  k: QWord;
  tid: Word;
  pk: string;
  vals: TStrArray;
  raw: TValArray;
  ck: TStrArray;
  cr: TStrMatrix;
  i: Integer;
  j: Integer;
  ownBatch: Boolean;
  parentVals: TStrArray;
  nRef, ci, nReferencing: Integer;
  cdef: string;
  chT: TTableDef;
  nFksRemoved: Integer;
  newFks: array of TFkDef;
  m: Integer;
  dropped: Boolean;
begin
  if not FTables.TryGetValue(VDbNorm(Name), t) then Exit;
  PkOrdInvalidateAll;
  // F-36: tabloyla birlikte bagli TETIKLEYICILER de kaldirilir. Aksi
  // halde katalogda tetikleyicisiz tabloya sahip (orphan) kayit kalir ve
  // ayni adli tablo yeniden olusturuldugunda eski tetikleyici ona baglanir.
  DropTriggersOfTable(VDbNorm(Name));
  // F2-6: ONCEDEN "cocuk tablonun HIC BIR satiri varsa" engel konuyordu.
  // Bu cok katÄ±ydi: cocukta FK kolonu NULL olan satirlar varsa tablo
  // dusurulemiyordu, hatta hicbir FK tanimi olmayan cocuk tablo bile
  // engel oluyordu. Dogru kural: COCUK SATIRININ BU EBEVEYNI GERCEKTEN
  // GOSTERMESI. Gostermiyorsa veri engeli yoktur.
  // Ancak sarkan FK TANIMI birakilirsa sonraki cocuk INSERT'leri FK
  // denetiminde "tablo yok" ile kacar (F1-6 ile ayni sinif sorun).
  // Bu yuzden engel yoksa ilgili FK tanimlari cocuktan SILINIR.
  parentVals := nil;
  // Ebeveynin RefCol degerleri (cocuk satirlariyla kesisim icin)
  for kv2 in FTables do
  begin
    if kv2.Key = t.Name then Continue;
    for j := 0 to High(kv2.Value.Fks) do
      if kv2.Value.Fks[j].RefTable = t.Name then
      begin
        if parentVals = nil then
        begin
          SetLength(parentVals, 0);
          ScanRows(t.Name, ck, cr);
          for i := 0 to High(cr) do
          begin
            ci := FindCol(t, kv2.Value.Fks[j].RefCol);
            if (ci >= 0) and (ci < Length(cr[i])) and (cr[i][ci] <> '') then
            begin
              SetLength(parentVals, Length(parentVals) + 1);
              parentVals[High(parentVals)] := cr[i][ci];
            end;
          end;
        end;
        nReferencing := 0;
        ScanRows(kv2.Value.Name, ck, cr);
        for i := 0 to High(cr) do
        begin
          // TFkDef.Col bir KOLON INDEKSIdir (ad degil)
          ci := kv2.Value.Fks[j].Col;
          if (ci < 0) or (ci >= Length(cr[i])) then Continue;
          if cr[i][ci] = '' then Continue;      // NULL referans degildir
          for m := 0 to High(parentVals) do
            if SameText(cr[i][ci], parentVals[m]) then
            begin
              Inc(nReferencing);
              Break;
            end;
        end;
        if nReferencing > 0 then
        begin
          cdef := kv2.Key;
          if (kv2.Value.Fks[j].Col >= 0) and
             (kv2.Value.Fks[j].Col < Length(kv2.Value.Cols)) then
            cdef := cdef + '.' + kv2.Value.Cols[kv2.Value.Fks[j].Col].Name;
          raise EVDbException.CreateFmt(ecForeignKeyViolation,
            'tablo dusurulemez: %s icinde %d satir bu tabloyu gosteriyor ' +
            '(once cocuk satirlari silin veya FK kaldirin)',
            [cdef, nReferencing]);
        end;
      end;
  end;
    FKvB.ScanAll(keys, raw, t.TableId);   // R-26: yalnizca bu tablonun satirlari
    ownBatch := not FKvB.InBatch;
  if ownBatch then FKvB.BeginBatch;
  try
    for i := 0 to High(keys) do
    begin
      k := keys[i];
      if k = VDB_SCHEMA_KEY then Continue;
      if not DecodeRow(raw[i], tid, pk, vals) then Continue;
      if tid = t.TableId then FKvB.Delete(k);
    end;
    if ownBatch then
    begin
      FKvB.CommitBatch;
      { SKILL22 §2 (P1-A): commit siniri -> undo gunlugu bosaltilir. }
      IdxUndoBoundary;
    end;
  except
    if ownBatch then FKvB.AbortBatch;
    raise;
  end;
  IntentDrop(Name);   // sema korumasi: bu kaybolma kasitli
  FTables.Remove(VDbNorm(Name));
  FAutoInc.Remove(t.TableId);   // P-17a: dusen tablonun sicak sayaci temizle
  // P-64: onbellek bu tabloya aitse gecersiz kil; sonraki flush yeniden yazmasin.
  if FBatchAutoIncValid and (FBatchAutoIncTid = t.TableId) then
    FBatchAutoIncValid := False;
  FById.Remove(t.TableId);
  FIdxCs.Enter;   // B-02
  try
    for j := 0 to High(t.Idx) do
    begin
      FMemIdx.Remove(IdxKey(t.TableId, t.Idx[j].Col));
      DropMemIdxStamp(IdxKey(t.TableId, t.Idx[j].Col));
      if FSkipIdx.ContainsKey(IdxKey(t.TableId, t.Idx[j].Col)) then
      begin
        FSkipIdx[IdxKey(t.TableId, t.Idx[j].Col)]._Release;   // R1
        FSkipIdx.Remove(IdxKey(t.TableId, t.Idx[j].Col));
      end;
    end;
  finally
    FIdxCs.Leave;
  end;
  // F2-6: Artik var olmayan tabloya isaret eden FK TANIMLARINI cocuk
  // tablolardan kaldir. Aksi halde cocukta sonraki INSERT'ler FK
  // denetiminde "tablo yok" ile kacar ve tablo kalici kullanilamaz
  // hale gelir. Veri engeli zaten yukarida kontrol edildi.
  dropped := False;
  for kv2 in FTables do
  begin
    cdef := kv2.Key;
    if cdef = t.Name then Continue;
    chT := kv2.Value;
    nFksRemoved := 0;
    SetLength(newFks, 0);
    for j := 0 to High(chT.Fks) do
      if chT.Fks[j].RefTable = t.Name then
        Inc(nFksRemoved)
      else
      begin
        SetLength(newFks, Length(newFks) + 1);
        newFks[High(newFks)] := chT.Fks[j];
      end;
    if nFksRemoved > 0 then
    begin
      chT.Fks := newFks;
      FTables.AddOrSetValue(cdef, chT);
      dropped := True;
    end;
  end;
  MarkSchema;
end;

function TVTableDb.TableExists(const Name: string): Boolean;
begin
  Result := FTables.ContainsKey(VDbNorm(Name));
end;

function TVTableDb.GetTable(const Name: string): TTableDef;
begin
  if not FTables.TryGetValue(VDbNorm(Name), Result) then
  begin
    { SKILL9 (Fix 9p): BASKA OTURUMUN DDL'i HENUZ GORULMEMIS OLABILIR.
      Olculen: coklu yazici soak'ta yazici, ana oturumun CREATE TABLE'ini
      gormeden INSERT denedi ve 60 s boyunca 1.6 milyon kez "tablo yok: t"
      aldi. Sema onbellegi yalnizca yazma yolunda tazeleniyordu; tablo
      BULUNAMAYINCA hicbir tazeleme denenmiyordu ve hata kendini
      besliyordu. Burada BIR KEZ tazeleyip yeniden dene. Tazeleme nesil
      degismediyse ya da sema kirliyse hemen cikar (ucuz, DDL'i ezmez). }
    RefreshSchemaIfStoreRefreshed;
    { SKILL9 (Fix 9t): katalog TAMAMEN BOSSA "kesin guncel" degildir; bos
      katalogdan tablo sorusu soruldugunda bir kez diskten yeniden yukle.
      Dolu katalogda bu yol CALISMAZ (gercekten olmayan tablo ucuz hata
      verir, sicak yolda ek I/O yok). Bos katalogda kaybedilecek bir sey
      yoktur; yeniden yukleme de bos donerse hata aynen yukselir. }
    if not FTables.TryGetValue(VDbNorm(Name), Result) then
      if FTables.Count = 0 then
        ReloadSchema;
    if not FTables.TryGetValue(VDbNorm(Name), Result) then
      raise EVDbException.Create(ecTableNotFound, 'tablo yok: ' + Name);
  end;
end;

function TVTableDb.TableNames: TStrArray;
var
  k: string;
  i: Integer;
begin
  SetLength(Result, FTables.Count);
  i := 0;
  for k in FTables.Keys do begin Result[i] := k; Inc(i); end;
end;

function TVTableDb.DecodeRowDataPublic(const B: TBytes; out TableId: Word;
  out Pk: string; out Vals: TStrArray): Boolean;
// CDC icin sarmalayici: DecodeRow implementation icinde oldugu icin
// disari (VDbCdc) dogrudan gorunmez.
begin
  Result := DecodeRow(B, TableId, Pk, Vals);
end;

function TVTableDb.GetTableNameById(AId: Word): string;
// CDC icin id -> tablo adi. Bulunamazsa bos doner (kayit 'unknown' olur).
begin
  Result := '';
  FById.TryGetValue(AId, Result);
end;

procedure TVTableDb.BatchInsert(const Table: string; const ColNames: array of string;
  const Rows: array of TStrArray);
// COKMULU ekleme: "INSERT INTO t(a,b) VALUES (1,'x'),(2,'y'),(3,'z')".
// TUM satirlar TEK ATOMIK batch icinde yazilir: 3. grup CHECK/FK ihlali
// verirse hicbiri yazilmaz (kismi yazim = veri tutarsizligi).
// Icinde zaten batch acikse (BEGIN) o batch'e yazar, bitirmez.
var
  i: Integer;
  ownBatch: Boolean;
begin
  if Length(Rows) = 0 then Exit;
  ownBatch := not FKvB.InBatch;
  // F1-9: own batch acarken TVTableDb.BeginBatch/CommitBatch kullan (sema
  // kirli bayragi flush'lansin; AutoInc kaybolmasin).
  if ownBatch then BeginBatch;
  try
    for i := 0 to High(Rows) do
      Insert(Table, ColNames, Rows[i]);
    if ownBatch then CommitBatch;
  except
    if ownBatch then AbortBatch;
    raise;
  end;
end;

procedure TVTableDb.Insert(const Table: string; const ColNames, StrVals: array of string;
  ATableDef: PTableDef);
begin
  InsertEx(Table, ColNames, StrVals, nil, ATableDef);
end;

procedure TVTableDb.InsertEx(const Table: string; const ColNames, StrVals: array of string;
  const Nulls: TNulArr; ATableDef: PTableDef);
var
  tp: PTableDef;   // P-30: sema kopyasi yerine isaretci (refcount yok)
  vals, exVals, dummyVals: TStrArray;
  mask: TNulArr;
  provided: array of Boolean;
  i, ci: Integer;
  pk, exPk: string;
  iv: Int64;
  key: QWord;
  prefix: QWord;   // H10: batch tohumu
  b: TBytes;
  n: Integer;      // P-65: EncodeRowInto yazim uzunlugu
  exTid: Word;
  inBatch: Boolean;
  mapOk: Boolean;           // R2-D-YENI-1
  hasMask, anyNull: Boolean;
  pkIntOk: Boolean;
  pkIntVal: Int64;
{$IFDEF APPLPROF}
  tp0, tp1, tp2: Int64;
{$ENDIF}
begin
  hasMask := (Nulls <> nil) and (Length(Nulls) > 0);
  anyNull := False;
  inBatch := FKvB.InBatch;
  { P-55: fast path zaten tablo tanimini cekmis — GetTable derin kopyasini
    atla. Batch disi ve ATableDef verilmisse dogrudan kullan. }
  if (ATableDef <> nil) and (not inBatch) then
  begin
    tp := ATableDef;
    { P-56: tek girdili prefix onbellegi — ayni tabloya ardisik INSERT'lerde
      VDbNorm+UTF8Encode+FNV atlaniyor. }
    if FPrefixCacheName <> tp^.Name then
    begin
      FPrefixCacheName := tp^.Name;
      FPrefixCacheVal := VDbHashKeyPrefix(tp^.Name);
      { P-67: identity/generated tarama onbellegi — tablo degisince bir kez. }
      FBatchHasIdentity := False;
      FBatchHasGenerated := False;
      for i := 0 to High(tp^.Cols) do
      begin
        if tp^.Cols[i].Identity <> 0 then FBatchHasIdentity := True;
        if tp^.Cols[i].Generated then FBatchHasGenerated := True;
      end;
    end;
    prefix := FPrefixCacheVal;
  end
  else if inBatch and FBatchTableCached and (FBatchTableDef.Name = Table) then
  begin
    tp := @FBatchTableDef;
    prefix := FBatchHashPrefix;
  end
  else
  begin
    if inBatch then
    begin
      if ATableDef <> nil then
      begin
        FBatchTableDef := ATableDef^;
        prefix := VDbHashKeyPrefix(ATableDef^.Name);
      end
      else
      begin
        FBatchTableDef := GetTable(Table);
        prefix := VDbHashKeyPrefix(FBatchTableDef.Name);
      end;
      tp := @FBatchTableDef;
      FBatchTableCached := True;
      FBatchColMapValid := False;
      FBatchHashPrefix := prefix;
      FPrefixCacheName := tp^.Name;   // P-56: batch disi sonraki INSERT'ler icin
      FPrefixCacheVal := prefix;
      FIdxCs.Enter;   // B-02
      try
        FBatchHasPkIdx := FPkIdx.ContainsKey(FBatchTableDef.TableId);
      finally
        FIdxCs.Leave;
      end;
      // P-67: identity/generated tarama onbellegi — tablo kurulurken bir kez.
      FBatchHasIdentity := False;
      FBatchHasGenerated := False;
      for i := 0 to High(FBatchTableDef.Cols) do
      begin
        if FBatchTableDef.Cols[i].Identity <> 0 then FBatchHasIdentity := True;
        if FBatchTableDef.Cols[i].Generated then FBatchHasGenerated := True;
      end;
    end
    else
    begin
      { B-4: tek girdili sema onbellegi. Ayni tabloya ardisik batch disi
        INSERT'lerde GetTable'in tam TTableDef kayit kopyasi atlanir.
        Gecerlilik: ad eslesmesi + sema nesli (FOpenTDefValid, MarkSchema /
        ResetBatchTableCache / LoadSchema tarafindan sifirlanir). }
      // R2-E-5: satir basina VDbNorm(Table) yerine HAM ad esitligi. Ham ad
      // esitse normalize sonucu da esittir; degilse (yalniz iska) tazelenir.
      if (not FOpenTDefValid) or (FOpenTDefRawName <> Table) then
      begin
        FOpenTDef := GetTable(Table);
        FOpenTDefValid := True;
        FOpenTDefRawName := Table;
        FPrefixCacheName := '';   // tazelenen sema: prefix + P-67 bayraklari yeniden hesaplansin
      end;
      tp := @FOpenTDef;
      { P-56: ayni tabloya ardisik INSERT'lerde prefix onbellegi. }
      if FPrefixCacheName <> FOpenTDef.Name then
      begin
        FPrefixCacheName := FOpenTDef.Name;
        FPrefixCacheVal := VDbHashKeyPrefix(FOpenTDef.Name);
        // P-67: identity/generated tarama onbellegi — tablo degisince bir kez.
        FBatchHasIdentity := False;
        FBatchHasGenerated := False;
        for i := 0 to High(FOpenTDef.Cols) do
        begin
          if FOpenTDef.Cols[i].Identity <> 0 then FBatchHasIdentity := True;
          if FOpenTDef.Cols[i].Generated then FBatchHasGenerated := True;
        end;
      end;
      prefix := FPrefixCacheVal;
    end;
  end;

  if hasMask then
  begin
    { F-49 (2c): verilmemis kolon NULL'dur (varsayilan True). Verilen
      kolonlar maskeden birebir kopyalanir: '' gercek bos metin olabilir. }
    pkIntOk := False;
  pkIntVal := 0;
  SetLength(mask, Length(tp^.Cols));
    for i := 0 to High(mask) do mask[i] := True;
  end;

  // Sutun sayisi ile deger sayisi ESIT olmali. Esit degilse sessizce
  // yutmak veri kaybina yol acar: eksik deger NULL olur, fazla deger
  // atilir. Kullanim hatasi erken bildirilir.
  if Length(ColNames) <> Length(StrVals) then
    raise EVDbException.CreateFmt(ecInvalidArgument, '%s: sutun sayisi (%d) deger sayisiyla (%d) esit degil',
      [Table, Length(ColNames), Length(StrVals)]);

  { P-26: vals dizi on-tahsisi — batch'te ayni tablo icin SetLength atlanir.
    vals := FBatchVals referans paylasir; tum kullanimlar satir sonunda
    biter, cagiranlar referans saklamaz. }
  if Length(FBatchVals) <> Length(tp^.Cols) then
    SetLength(FBatchVals, Length(tp^.Cols));
  vals := FBatchVals;
{$IFDEF APPLPROF}
  tp0 := TTsc;
  tp1 := tp0;
{$ENDIF}

  { R2-D-YENI-1: onbellegin dogrulamasi yalniz uzunluk + tablo adi ile
    yapiliyordu; ayni islemde farkli kolon listeli iki INSERT (esit sayida)
    bayat haritayla sessiz yanlis kolona yazar. Simdi haritanin kuruldugu
    kolon adlari birebir karsilastirilir; uyusmazlikta yeniden kurulur
    (ham ad esitligi FindCol'un VDbNorm eslesmesiyle ayni sonucu verir;
    farkli yazim gereksiz yeniden kurulumdan baska bir sey degildir). }
  mapOk := FBatchColMapValid and (Length(FBatchColMap) = Length(ColNames)) and
     (Length(FBatchColMapNames) = Length(ColNames)) and
     (FColMapTable = tp^.Name);
  if mapOk then
    for i := 0 to High(ColNames) do
      if FBatchColMapNames[i] <> ColNames[i] then
      begin
        mapOk := False;
        Break;
      end;
  if mapOk then
  begin
    { P-34: tüm kolonlar sağlanıyorsa varsayılan doldurma döngüsü atlanıyor.
      İkinci döngü zaten her kolonu StrVals'ten yazar; eski string'lerin
      refcount'u doğrudan düşer, gereksiz ara atamalar (vals[i] := '') olmaz.
      P-63: bu yol artik batch DISINDA da kullanilir — FindCol + provided[]
      tahsisi her INSERT'te atlaniyor. }
    if Length(ColNames) < Length(tp^.Cols) then
      for i := 0 to High(tp^.Cols) do
        if tp^.Cols[i].HasDef then
        begin
          vals[i] := tp^.Cols[i].Def;
          if hasMask then mask[i] := False;   // DEFAULT bir degerdir
        end
        else vals[i] := '';
    for i := 0 to High(ColNames) do
      vals[FBatchColMap[i]] := StrVals[i];
    if hasMask then
      for i := 0 to High(ColNames) do
        mask[FBatchColMap[i]] := (i < Length(Nulls)) and Nulls[i];
  end
  else
  begin
    SetLength(provided, Length(tp^.Cols));
    for i := 0 to High(vals) do begin vals[i] := ''; provided[i] := False; end;
    SetLength(FBatchColMap, Length(ColNames));
    SetLength(FBatchColMapNames, Length(ColNames));   // R2-D-YENI-1
    for i := 0 to High(ColNames) do
    begin
      ci := FindCol(tp^, ColNames[i]);
      if ci < 0 then raise EVDbException.Create(ecColumnNotFound, 'kolon yok: ' + ColNames[i]);
      if provided[ci] then
        raise EVDbException.Create(ecColumnExists, 'kolon iki kez verildi: ' + ColNames[i]);
      vals[ci] := StrVals[i];
      provided[ci] := True;
      if hasMask then
        mask[ci] := (i < Length(Nulls)) and Nulls[i];
      FBatchColMap[i] := ci;
      FBatchColMapNames[i] := ColNames[i];            // R2-D-YENI-1
    end;
    FBatchColMapValid := True;
    FColMapTable := tp^.Name;
    // verilmemis kolonlara DEFAULT
    for i := 0 to High(vals) do
      if not provided[i] and tp^.Cols[i].HasDef then
      begin
        vals[i] := tp^.Cols[i].Def;
        if hasMask then mask[i] := False;
      end;
  end;
{$IFDEF APPLPROF}
  tp2 := TTsc;
  TPMap := TPMap + (tp2 - tp1);
  tp1 := tp2;
{$ENDIF}
  // M10: IDENTITY kolonlarini doldur (GENERATED'den once; generated
  // ifadeler identity degerine bagli olabilir).
  // P-67: tabloda boyle bir kolon yoksa (ezici cogunluk) dongu tamamen atlanir.
  if FBatchHasIdentity then
    ApplyIdentity(tp^, vals);
  // M10: GENERATED kolonlari hesapla (tum INSERT yollari buradan gecer).
  if FBatchHasGenerated then
    VDbApplyGenerated(tp^, vals);
  if hasMask then
    for i := 0 to High(mask) do
      if (tp^.Cols[i].Identity <> 0) or tp^.Cols[i].Generated then
        mask[i] := False;
  // F2-22: PK TANIMLANMAMISSA sentetik satir anahtari uretilir.
  // ONCEDEN PkIndex 0'a zorlandigi icin ilk kolon hem anahtar hem de
  // ortuk UNIQUE idi: `CREATE TABLE t(a,b)` + ayni a ile ikinci satir
  // "duplicate PK" hatasi veriyordu. Artik ilk kolon serbesttir.
  // Sayac olarak AutoInc kullanilir: PK'li tabloda oldugu gibi semada
  // kalici olarak saklanir, yeniden acilista carpisma olusmaz.
  if tp^.PkIndex < 0 then
  begin
    // P-17a: sayac ayri sozlukte; sema kaydi (TTableDef) bastan yazilmaz.
    iv := VDbNextCounter(AutoIncOf(tp^), 'AutoInc', tp^.Name);
    pk := '@' + IntToStr(iv);
    BumpAutoInc(tp^, iv);
  end
  else
  begin
    pk := vals[tp^.PkIndex];
    if tp^.Cols[tp^.PkIndex].Ctype = VCT_INT then
    begin
      if pk = '' then
      begin
        // oto-sayac; eski DB'de sayac geride kalmissa veriyle uzlastir
        iv := VDbNextCounter(AutoIncOf(tp^), 'AutoInc', tp^.Name);
        if ReadRow(tp^.Name, IntToStr(iv), dummyVals) then
          iv := VDbNextCounter(MaxPkInt(tp^), 'MaxPkInt', tp^.Name);
        vals[tp^.PkIndex] := IntToStr(iv);
        pk := vals[tp^.PkIndex];
        BumpAutoInc(tp^, iv);
        pkIntVal := iv;
        pkIntOk := True;
      end
      else if VDbParseInt(pk, iv) then
      begin
        pkIntVal := iv;
        pkIntOk := True;
        if iv > AutoIncOf(tp^) then
          // acik PK verildiyse sayaci ilerlet ki sonraki oto deger cakismasin
          BumpAutoInc(tp^, iv);
      end;
    end;
    if pk = '' then raise EVDbException.Create(ecInvalidName, 'PK bos olamaz');
  end;
{$IFDEF APPLPROF}
  tp2 := TTsc; TKPk := TKPk + (tp2 - tp1); tp1 := tp2;
{$ENDIF}
  CheckConstraints(tp^, vals, '');
{$IFDEF APPLPROF}
  tp2 := TTsc; TKCc := TKCc + (tp2 - tp1); tp1 := tp2;
{$ENDIF}
  // tarih-PK normallesmis olabilir (sentetik anahtarda dokunulmaz)
  if tp^.PkIndex >= 0 then
  begin
    pk := vals[tp^.PkIndex];
    // PK asla NULL degildir: oto-sayac ya da verilen deger gercek degerdir.
    if hasMask then mask[tp^.PkIndex] := False;
  end;
  { H28: CHECK/FK yoksa (yaygin durum) cagri ve kayit parametresi
    hazirligi tamamen atlanir. }
  if (Length(tp^.Checks) > 0) and not VDbCheckOK(vals, tp^.Checks) then
    raise EVDbException.Create(ecCheckViolation, 'CHECK ihlali: ' + tp^.Name);
{$IFDEF APPLPROF}
  tp2 := TTsc; TKOk := TKOk + (tp2 - tp1); tp1 := tp2;
{$ENDIF}
  if Length(tp^.Fks) > 0 then
  begin
    if hasMask then
      CheckFkEx(tp^, vals, mask)
    else
      CheckFk(tp^, vals);
  end;
{$IFDEF APPLPROF}
  tp2 := TTsc; TKFk := TKFk + (tp2 - tp1); tp1 := tp2;
{$ENDIF}
  if hasMask then
    for i := 0 to High(mask) do
      if mask[i] then begin anyNull := True; Break; end;
  // H10 (2026-10-18): batch tohumu bir kez hesaplandigindan pk'nin ham
  // baytlari dogrudan katilir. Saf-ASCII pk'da string baytlari =
  // UTF8Encode(pk) oldugu icin sonuc VDbHashKey ile BIREBIR (hashchk).
  // ASCII disi pk'da (nadir) genel yol korunur.
  if (Length(pk) > 0) and VDbIsPureAscii(pk) then
    key := VDbHashKeyBytes(prefix, PByte(@pk[1]), Length(pk))
  else
    key := VDbHashKey(tp^.Name, pk);
{$IFDEF APPLPROF}
  tp2 := TTsc; TKHash := TKHash + (tp2 - tp1); tp1 := tp2;
{$ENDIF}
  // P-17c: cakisma denetimi icin Get degeri (TBytes) ayirip cok atiyordu.
  // Exists saf aramadir (pending+index+tombstone); yalniz anahtar GERCEKTEN
  // varsa deger okunur ve "duplicate vs hash carpismasi" siniflandirmasi
  // aynen korunur.
  // G/1: SkipDupCheck=True iken atla — toplu eklemede cagiran benzersiz PK
  // garantisi verir; Exists her satirda dosya kilidi aldigindan ~1,8 us tasarruf.
  if not FSkipDupCheck then
  begin
    if FKvB.Exists(key) then
    begin
{$IFDEF APPLPROF}
      tp2 := TTsc; TKEx := TKEx + (tp2 - tp1); tp1 := tp2;
{$ENDIF}
      if FKvB.Get(key, b) then
      begin
{$IFDEF APPLPROF}
        tp2 := TTsc; TKGet := TKGet + (tp2 - tp1); tp1 := tp2;
{$ENDIF}
        if DecodeRow(b, exTid, exPk, exVals) and (exTid = tp^.TableId) and (exPk = pk) then
          raise EVDbException.Create(ecDuplicatePrimaryKey, 'duplicate PK: ' + pk)
        else
          raise EVDbException.CreateFmt(ecHashCollision, 'VDb: hash carpismasi (%s, %s)', [tp^.Name, pk]);
      end;
    end
    else
    begin
{$IFDEF APPLPROF}
      tp2 := TTsc; TKEx := TKEx + (tp2 - tp1); tp1 := tp2;
{$ENDIF}
    end;
  end;
{$IFDEF APPLPROF}
  tp2 := TTsc;
  TPChk := TPChk + (tp2 - tp1);
  tp1 := tp2;
{$ENDIF}
  // P-65: EncodeRowInto + PutPtr — FEncBuf yeniden kullanilir, satir
  // basina TBytes alloc+shrink gider. PutPtr degeri cagri aninda kopyalar.
  n := EncodeRowInto(FEncBuf, tp^.TableId, pk, tp^, vals, mask);
  if anyNull then
    NoteTableNulls(tp^.Name);
{$IFDEF APPLPROF}
  tp2 := TTsc;
  TPEnc := TPEnc + (tp2 - tp1);
  tp1 := tp2;
{$ENDIF}
  FKvB.PutPtr(key, Pointer(FEncBuf), n);
  // P-32/P-65: indeks islemi yoksa IdxAddRow tamamen atlanir.
  // P-65: non-batch'te de tek girdili onbellek — (not inBatch) kosulu
  // yuzunden cagri HER SATIRDA yapiliyordu.
  if HasIdxWork(tp^) then
    IdxAddRow(tp^, vals, pk, -1);
  if (tp^.PkIndex >= 0) and (tp^.Cols[tp^.PkIndex].Ctype = VCT_INT) and pkIntOk then
    PkOrdAdd(tp^.TableId, pkIntVal, key)
  else if tp^.PkIndex >= 0 then
    PkOrdInvalidate(tp^.TableId);
{$IFDEF APPLPROF}
  tp2 := TTsc;
  TPWr := TPWr + (tp2 - tp1);
  TPTbl := TPTbl + (tp2 - tp0);
  Inc(TPN);
{$ENDIF}
end;

function TVTableDb.FastLiteralInsert(const Table, Sql: string;
  ValuesPos: Integer; const ColNames: array of string;
  ACancel: TFastInsertCancelProc; out RowsDone: Integer): Boolean;
var
  T: TTableDef;
  n, p, colCount, pkIdx, i, ri, nv, cap, sp, rowStart, contentLen: Integer;
  keyPrefix, acc, limitU: QWord;
  maxQ: QWord;
  limR: QWord;
  stage: TBytes;
  keys: array of QWord;
  offs, lens: array of Integer;
  pkVals: array of Int64;
  nrows, bi: Integer;
  tokStart, tokEnd, q: Integer;
  iv: Int64;
  neg, closed, pkSet: Boolean;
  c, firstCh, lastCh: Char;
  dc: array[0..3] of Char;
  tmpU: QWord;
  tmpN, tmpJ: Integer;
  pkStr: string;
  b: TBytes;
  exVals: TStrArray;
  exTid: Word;
  exPk: string;
  rg: IVdbReadGate;
  bx: IVdbBatchExists;
  fa: IVdbBatchFlatAppend;
  faNew: IVdbBatchFlatNew;
  haveBatch, haveFlatBatch, batchOk, pkMono, hasDup, skipExists: Boolean;
  appended, ocNeed: Integer;
  aiOld: Int64;
  existsFlags: array of Boolean;
  dupIdx: array of Integer;
  dupSlots: array of Integer;
  dupSize, slot, probe, dupAt, ocN, ocOld: Integer;
  hMix: QWord;
  oc: TPkOrdCache;
  aiVal: Int64;
  qAdd: Int64;
  SqlP: PAnsiChar;
  sb: Byte;
  qp: PAnsiChar;
  dstP: PByte;

  procedure EnsureStage(Need: Integer); inline;
  var
    nc: Integer;
  begin
    if sp + Need > Length(stage) then
    begin
      nc := Length(stage);
      if nc < 256 then nc := 256;
      while sp + Need > nc do nc := nc * 2;
      SetLength(stage, nc);
    end;
  end;

  procedure PutU16S(V: Word); inline;
  begin
    EnsureStage(2);
    stage[sp] := Byte(V);
    stage[sp + 1] := Byte(V shr 8);
    Inc(sp, 2);
  end;

  procedure PutVarUS(V: LongWord); inline;
  begin
    EnsureStage(5);
    while V >= $80 do
    begin
      stage[sp] := Byte(V and $7F) or $80;
      Inc(sp);
      V := V shr 7;
    end;
    stage[sp] := Byte(V);
    Inc(sp);
  end;

  procedure PutLenCodeS(N: Integer); inline;
  begin
    if N < 0 then PutVarUS(0) else PutVarUS(LongWord(N) + 1);
  end;

begin
  RowsDone := 0;
  Result := False;
  if not TryGetTableDef(Table, T) then Exit;
  if T.HasNulls or T.IsView or T.IsMaterializedView then Exit;
  if Length(TriggersFor(Table, Byte(ttBefore), Byte(teInsert))) > 0 then Exit;
  if Length(TriggersFor(Table, Byte(ttAfter), Byte(teInsert))) > 0 then Exit;
  if T.PartType <> '' then Exit;
  if Length(T.Checks) > 0 then Exit;
  if Length(T.Fks) > 0 then Exit;
  if Length(T.Idx) > 0 then Exit;
  colCount := Length(T.Cols);
  if colCount = 0 then Exit;
  pkIdx := T.PkIndex;
  if (pkIdx < 0) or (pkIdx >= colCount) then Exit;
  if T.Cols[pkIdx].Ctype <> VCT_INT then Exit;
  if HasIdxWork(T) then Exit;
  if RlsApplies(Table) then Exit;
  for i := 0 to colCount - 1 do
  begin
    if not (T.Cols[i].Ctype in [VCT_INT, VCT_STR]) then Exit;
    if T.Cols[i].VecDim > 0 then Exit;
    if T.Cols[i].NotNull or T.Cols[i].Unique or T.Cols[i].Encrypted or
       T.Cols[i].Generated then Exit;
    if T.Cols[i].Identity <> 0 then Exit;
  end;
  if Length(ColNames) > 0 then
  begin
    if Length(ColNames) <> colCount then Exit;
    for i := 0 to colCount - 1 do
      if not SameText(ColNames[i], T.Cols[i].Name) then Exit;
  end;

  if FPrefixCacheName <> T.Name then
  begin
    FPrefixCacheVal := VDbHashKeyPrefix(T.Name);
    FPrefixCacheName := T.Name;
  end;
  keyPrefix := FPrefixCacheVal;

  n := Length(Sql);
  SqlP := PAnsiChar(Sql);
  p := ValuesPos;
  sp := 0;
  nrows := 0;
  stage := FFlStage; FFlStage := nil;
  keys := FFlKeys; FFlKeys := nil;
  offs := FFlOffs; FFlOffs := nil;
  lens := FFlLens; FFlLens := nil;
  pkVals := FFlPkVals; FFlPkVals := nil;
  existsFlags := FFlExistsFlags; FFlExistsFlags := nil;
  dupIdx := FFlDupIdx; FFlDupIdx := nil;
  dupSlots := FFlDupSlots; FFlDupSlots := nil;
  cap := Length(keys);
  if (Length(offs) <> cap) or (Length(lens) <> cap) or
     (Length(pkVals) <> cap) then
  begin
    cap := 0;
    SetLength(keys, 0);
    SetLength(offs, 0);
    SetLength(lens, 0);
    SetLength(pkVals, 0);
  end;

  repeat
    while (p <= n) and (SqlP[p - 1] in [' ', #9, #10, #13]) do Inc(p);
    if (p > n) or (SqlP[p - 1] <> '(') then Exit;
    Inc(p);
    if nrows >= cap then
    begin
      { SKILL30: tek satirlik autocommit INSERT'te 64 elemanlik 4 dizi
        tahsis etmemek icin 1'den basla; buyuk partide katlanarak buyur. }
      if cap = 0 then cap := 1 else cap := cap * 2;
      SetLength(keys, cap);
      SetLength(offs, cap);
      SetLength(lens, cap);
      SetLength(pkVals, cap);
    end;
    rowStart := sp;
    { Sabit satir basligi: EXT(2) + TableId(2) + 0 + pkIdx+1 + colCount. }
    EnsureStage(20);
    stage[sp] := Byte(VDB_ROW_EXT);
    stage[sp + 1] := Byte(VDB_ROW_EXT shr 8);
    stage[sp + 2] := Byte(T.TableId);
    stage[sp + 3] := Byte(T.TableId shr 8);
    Inc(sp, 4);
    stage[sp] := 0;
    Inc(sp);
    tmpN := pkIdx + 1;
    while tmpN >= $80 do
    begin
      stage[sp] := Byte(tmpN and $7F) or $80;
      Inc(sp);
      tmpN := tmpN shr 7;
    end;
    stage[sp] := Byte(tmpN);
    Inc(sp);
    tmpN := colCount;
    while tmpN >= $80 do
    begin
      stage[sp] := Byte(tmpN and $7F) or $80;
      Inc(sp);
      tmpN := tmpN shr 7;
    end;
    stage[sp] := Byte(tmpN);
    Inc(sp);
    nv := 0;
    pkSet := False;
    repeat
      while (p <= n) and (SqlP[p - 1] in [' ', #9, #10, #13]) do Inc(p);
      if nv >= colCount then Exit;
      EnsureStage(2);
      stage[sp] := Byte(T.Cols[nv].Ctype);
      Inc(sp);
      if T.Cols[nv].Ctype = VCT_INT then
      begin
        // SKILL29: rakam taramasi + deger + PK hash'i + varint kodlama
        // tek geciste; sabit limit sabitleriyle (div/mod yok).
        tokStart := p;
        sb := Byte(SqlP[p - 1]);
        neg := sb = Ord('-');
        if neg then
        begin
          if not ((p < n) and (Byte(SqlP[p]) >= Ord('1')) and
             (Byte(SqlP[p]) <= Ord('9'))) then Exit;
          Inc(p);
        end
        else
        begin
          if (p > n) or (sb < Ord('0')) or (sb > Ord('9')) then Exit;
          if (sb = Ord('0')) and (p < n) and
             (Byte(SqlP[p]) >= Ord('0')) and (Byte(SqlP[p]) <= Ord('9')) then
            Exit;
        end;
        maxQ := QWord(922337203685477580);
        if neg then limR := 8 else limR := 7;
        acc := 0;
        hMix := keyPrefix;
        if neg and (nv = pkIdx) then
          hMix := (hMix xor QWord(Ord('-'))) * QWord($100000001B3);
        q := p;
        qp := SqlP + p - 1;
        while q <= n do
        begin
          sb := Byte(qp^);
          if (sb < Ord('0')) or (sb > Ord('9')) then Break;
          tmpN := sb - Ord('0');
          if (acc > maxQ) or
             ((acc = maxQ) and (QWord(tmpN) > limR)) then Exit;
          acc := acc * 10 + QWord(tmpN);
          if nv = pkIdx then
            hMix := (hMix xor QWord(sb)) * QWord($100000001B3);
          Inc(q);
          Inc(qp);
        end;
        p := q;
        if p <= n then
        begin
          sb := Byte(SqlP[p - 1]);
          if (sb = Ord('.')) or ((sb >= Ord('A')) and (sb <= Ord('Z'))) or
             ((sb >= Ord('a')) and (sb <= Ord('z'))) or
             ((sb >= Ord('0')) and (sb <= Ord('9'))) or
             (sb = Ord('_')) or (sb = Ord('$')) then Exit;
        end;
        if neg then
        begin
          if acc = (QWord(1) shl 63) then iv := Low(Int64)
          else iv := -Int64(acc);
        end
        else iv := Int64(acc);
        if nv = pkIdx then
        begin
          if hMix = 0 then hMix := 1;
          keys[nrows] := hMix;
          pkVals[nrows] := iv;
          pkSet := True;
        end;
        if iv < 0 then
          tmpU := (QWord(-(iv + 1)) shl 1) or 1
        else
          tmpU := QWord(iv) shl 1;
        if tmpU < (QWord(1) shl 7) then tmpN := 1
        else if tmpU < (QWord(1) shl 14) then tmpN := 2
        else if tmpU < (QWord(1) shl 21) then tmpN := 3
        else if tmpU < (QWord(1) shl 28) then tmpN := 4
        else if tmpU < (QWord(1) shl 35) then tmpN := 5
        else if tmpU < (QWord(1) shl 42) then tmpN := 6
        else if tmpU < (QWord(1) shl 49) then tmpN := 7
        else tmpN := 8;
        if tmpN >= 8 then
        begin
          EnsureStage(10);
          stage[sp] := 9;
          Inc(sp);
          Move(iv, stage[sp], 8);
          Inc(sp, 8);
        end
        else
        begin
          EnsureStage(tmpN + 1);
          dstP := @stage[sp];
          dstP^ := Byte(tmpN + 1);
          Inc(dstP);
          for tmpJ := 0 to tmpN - 2 do
          begin
            dstP^ := Byte(tmpU and $7F) or $80;
            Inc(dstP);
            tmpU := tmpU shr 7;
          end;
          dstP^ := Byte(tmpU and $7F);
          Inc(sp, tmpN + 1);
        end;
      end
      else
      begin
        if (p > n) or (SqlP[p - 1] <> '''') then Exit;
        Inc(p);
        tokStart := p;
        contentLen := 0;
        firstCh := #0;
        lastCh := #0;
        closed := False;
        while p <= n do
        begin
          sb := Byte(SqlP[p - 1]);
          if sb = Ord('''') then
          begin
            if (p < n) and (SqlP[p] = '''') then
            begin
              c := '''';
              if contentLen = 0 then firstCh := c;
              lastCh := c;
              if contentLen < 4 then dc[contentLen] := c;
              Inc(contentLen);
              Inc(p, 2);
              Continue;
            end;
            closed := True;
            Break;
          end;
          if sb >= 128 then Exit;
          c := AnsiChar(sb);
          if contentLen = 0 then firstCh := c;
          lastCh := c;
          if contentLen < 4 then dc[contentLen] := c;
          Inc(contentLen);
          Inc(p);
        end;
        if not closed then Exit;
        tokEnd := p;
        Inc(p);
        if contentLen = 0 then Exit;
        if (firstCh <= ' ') or (lastCh <= ' ') then Exit;
        if contentLen = 4 then
          if (UpCase(dc[0]) = 'N') and (UpCase(dc[1]) = 'U') and
             (UpCase(dc[2]) = 'L') and (UpCase(dc[3]) = 'L') then Exit;
        PutLenCodeS(contentLen);
        EnsureStage(contentLen);
        q := tokStart;
        while q < tokEnd do
        begin
          if SqlP[q - 1] = '''' then
          begin
            stage[sp] := Ord('''');
            Inc(sp);
            Inc(q, 2);
          end
          else
          begin
            stage[sp] := Byte(SqlP[q - 1]);
            Inc(sp);
            Inc(q);
          end;
        end;
      end;
      Inc(nv);
      while (p <= n) and (SqlP[p - 1] in [' ', #9, #10, #13]) do Inc(p);
      if (p <= n) and (SqlP[p - 1] = ',') then
      begin
        Inc(p);
        Continue;
      end;
      Break;
    until False;
    if (p > n) or (SqlP[p - 1] <> ')') then Exit;
    Inc(p);
    if (nv <> colCount) or (not pkSet) then Exit;
    offs[nrows] := rowStart;
    lens[nrows] := sp - rowStart;
    Inc(nrows);
    while (p <= n) and (SqlP[p - 1] in [' ', #9, #10, #13]) do Inc(p);
    if (p <= n) and (SqlP[p - 1] = ',') then
    begin
      Inc(p);
      Continue;
    end;
    Break;
  until False;
  while (p <= n) and (SqlP[p - 1] in [' ', #9, #10, #13]) do Inc(p);
  if p <= n then Exit;
  // SKILL29: kapasite fazlasi (64/128) kirpilir; toplu yollar yalniz
  // nrows satiri gormeli (asagida Keys uzunlugu nrows varsayilir).
  if Length(keys) <> nrows then
  begin
    SetLength(keys, nrows);
    SetLength(offs, nrows);
    SetLength(lens, nrows);
    SetLength(pkVals, nrows);
  end;

  RequirePriv(Table, Ord(pkInsert));

  { SKILL26 P1: ayni cumle icindeki yinelenen PK'lar yerel acik adresli
    tabloyla, motorda var olan anahtarlar ise tek kilitli toplu sorguyla
    (IVdbBatchExists) bulunur. Hata mesajlari/sirasi InsertEx ile ayni. }
  { SKILL30: tek satirlik INSERT'te cumle ici yinelenen PK olamaz; iki
    gecici dizi tahsisi ve hash doldurma tamamen atlanir. }
  hasDup := False;
  pkMono := True;
  if nrows > 1 then
  begin
    { SKILL31 §3: PK'lar kesin artan ise ayni ifade icinde yinelenen
      olamaz; hash tablosu kurulmadan/aranmadan gecilir. Artan degilse
      eski tam denetim aynen calisir (hata mesajlari/sirasi ayni). }
    for ri := 1 to nrows - 1 do
      if pkVals[ri] <= pkVals[ri - 1] then
      begin
        pkMono := False;
        Break;
      end;
    if not pkMono then
    begin
      hasDup := True;
      SetLength(dupIdx, nrows);
      for ri := 0 to nrows - 1 do dupIdx[ri] := -1;
      dupSize := 4;
      while dupSize < nrows * 2 do dupSize := dupSize * 2;
      SetLength(dupSlots, dupSize);
      FillChar(dupSlots[0], dupSize * SizeOf(Integer), $FF);
      for ri := 0 to nrows - 1 do
      begin
        hMix := keys[ri] * QWord($9E3779B97F4A7C15);
        hMix := hMix xor (hMix shr 29);
        slot := Integer(hMix and QWord(dupSize - 1));
        while dupSlots[slot] >= 0 do
        begin
          if keys[dupSlots[slot]] = keys[ri] then
          begin
            dupIdx[ri] := dupSlots[slot];
            Break;
          end;
          slot := (slot + 1) and (dupSize - 1);
        end;
        if dupIdx[ri] < 0 then dupSlots[slot] := ri;
      end;
    end;
  end;

  haveBatch := Supports(FKvB, IVdbBatchExists, bx);
  haveFlatBatch := Supports(FKvB, IVdbBatchFlatAppend, fa);
  { SKILL31 §6: autocommit INSERT'te varlik taramasindan ONCE yazma
    kumesini ac. Boylece rezervasyon ifade boyunca bizde kalir; monoton PK
    hizli yolu (MarkFlatBatchKnownNew) ve PkOrd ipuclari kullanilabilir.
    Her INSERT hala kendi tek islemidir; hata halinde AbortBatch ile geri
    alinir. Acik islemde ek islem/batch acilmaz (bi = 0). }
  bi := 0;
  if not FKvB.InBatch then
  begin
    BeginBatchDml;
    bi := 1;
  end;
  try
    skipExists := False;
    { SKILL31 §3: acik islem yazar rezervasyonunu tutuyorsa, PkOrd onbellegi
      gecerli ve bu ifadenin tum PK'lari onbellegin son (en buyuk) PK'sindan
      buyuk + kendi icinde kesin artan ise hicbir anahtar yazma kumesinde veya
      motorda yoktur. Varlik taramasi ve hash tekrari atlanir; kosullari
      backend da dogrular (IVdbBatchFlatNew). }
    if haveBatch and haveFlatBatch and FKvB.InBatch and pkMono and
       (nrows > 0) and Supports(FKvB, IVdbBatchFlatNew, faNew) then
    begin
      oc := nil;
      if FPkOrd.TryGetValue(T.TableId, oc) and oc.Valid and
         oc.StoreGenValid and
         ((oc.Count = 0) or (pkVals[0] > oc.Keys[oc.Count - 1])) then
      begin
        skipExists := faNew.MarkFlatBatchKnownNew(keys, oc.StoreGen);
      end;
    end;
    if haveBatch and (not skipExists) then
    begin
      SetLength(existsFlags, nrows);
      bx.ExistsMany(keys, existsFlags);
    end;

    rg := nil;
    if Supports(FKvB, IVdbReadGate, rg) then rg.EnterReadGate;
    try
      { SKILL26 P1: PkOrdAdd/BumpAutoInc sozluk aramasi satir basina degil
        ifade basina bir kez; davranis bu iki yordamin birebir kopyasi. }
      if not FPkOrd.TryGetValue(T.TableId, oc) then
      begin
        { SKILL27 P2: bkz. PkOrdAdd; bos onbellek varsayimi yalniz DDL'de. }
        oc := TPkOrdCache.Create;
        oc.Valid := False;
        oc.Count := 0;
        oc.AliveCount := 0;
        FPkOrd.AddOrSetValue(T.TableId, oc);
      end;
      aiVal := AutoIncOf(T);
      for ri := 0 to nrows - 1 do
      begin
        if Assigned(ACancel) then ACancel;
        if hasDup then dupAt := dupIdx[ri] else dupAt := -1;
        if dupAt >= 0 then
        begin
          pkStr := IntToStr(pkVals[ri]);
          if pkVals[dupAt] = pkVals[ri] then
            raise EVDbException.Create(ecDuplicatePrimaryKey,
              'duplicate PK: ' + pkStr)
          else
            raise EVDbException.CreateFmt(ecHashCollision,
              'VDb: hash carpismasi (%s, %s)', [T.Name, pkStr]);
        end;
        if (not skipExists) and
           ((haveBatch and existsFlags[ri]) or
            ((not haveBatch) and FKvB.Exists(keys[ri]))) then
        begin
          if FKvB.Get(keys[ri], b) then
          begin
            pkStr := IntToStr(pkVals[ri]);
            if DecodeRow(b, exTid, exPk, exVals) and
               (exTid = T.TableId) and (exPk = pkStr) then
              raise EVDbException.Create(ecDuplicatePrimaryKey,
                'duplicate PK: ' + pkStr)
            else
              raise EVDbException.CreateFmt(ecHashCollision,
                'VDb: hash carpismasi (%s, %s)', [T.Name, pkStr]);
          end;
        end;
      end;
      batchOk := False;
      if haveFlatBatch and (nrows > 0) then
        batchOk := fa.AppendFlatPutBatch(keys, stage, offs, lens, appended) and
          (appended = nrows);
      if not batchOk then
        for ri := 0 to nrows - 1 do
          FKvB.PutPtr(keys[ri], @stage[offs[ri]], lens[ri]);
      aiOld := aiVal;
      for ri := 0 to nrows - 1 do
        if pkVals[ri] > aiVal then aiVal := pkVals[ri];
      if aiVal > aiOld then
      begin
        if FBatchAutoIncValid and (FBatchAutoIncTid = T.TableId) then
          FBatchAutoIncVal := aiVal
        else
        begin
          if FBatchAutoIncValid then
            FAutoInc.AddOrSetValue(FBatchAutoIncTid, FBatchAutoIncVal);
          FBatchAutoIncTid := T.TableId;
          FBatchAutoIncVal := aiVal;
          FBatchAutoIncValid := True;
        end;
        FAutoIncDirty := True;
      end;
      if oc.Valid and (nrows > 0) then
      begin
        pkMono := True;
        if (oc.Count > 0) and (pkVals[0] <= oc.Keys[oc.Count - 1]) then
          pkMono := False
        else
          for ri := 1 to nrows - 1 do
            if pkVals[ri] <= pkVals[ri - 1] then
            begin
              pkMono := False;
              Break;
            end;
        if pkMono then
        begin
          ocOld := oc.Count;
          ocNeed := oc.Count + nrows;
          if ocNeed > Length(oc.Keys) then
          begin
            if Length(oc.Keys) = 0 then ocN := 64
            else ocN := Length(oc.Keys);
            while ocN < ocNeed do ocN := ocN * 2;
            SetLength(oc.Keys, ocN);
            SetLength(oc.Hashes, ocN);
            SetLength(oc.Alive, ocN);
            SetLength(oc.HintPage, ocN);
            SetLength(oc.HintSlot, ocN);
            SetLength(oc.HintDir, ocN);
          end;
          for ri := 0 to nrows - 1 do
          begin
            oc.Keys[oc.Count] := pkVals[ri];
            oc.Hashes[oc.Count] := keys[ri];
            oc.Alive[oc.Count] := True;
            oc.HintPage[oc.Count] := 0;
            oc.HintSlot[oc.Count] := -1;
            oc.HintDir[oc.Count] := 0;
            Inc(oc.Count);
          end;
          Inc(oc.AliveCount, nrows);
          if (not oc.NeedHints) or (oc.HintFrom > ocOld) then
            oc.HintFrom := ocOld;
          oc.NeedHints := True;
        end
        else
        begin
          for ri := 0 to nrows - 1 do
          begin
            if (oc.Count > 0) and (pkVals[ri] <= oc.Keys[oc.Count - 1]) then
            begin
              oc.Valid := False;
              SetLength(oc.Keys, 0);
              SetLength(oc.Hashes, 0);
              SetLength(oc.Alive, 0);
              SetLength(oc.HintPage, 0);
              SetLength(oc.HintSlot, 0);
              SetLength(oc.HintDir, 0);
              oc.Count := 0;
              oc.AliveCount := 0;
              oc.NeedHints := False;
              oc.HintFrom := 0;
              Break;
            end;
            if oc.Count >= Length(oc.Keys) then
            begin
              if Length(oc.Keys) = 0 then ocN := 64
              else ocN := Length(oc.Keys) * 2;
              SetLength(oc.Keys, ocN);
              SetLength(oc.Hashes, ocN);
              SetLength(oc.Alive, ocN);
              SetLength(oc.HintPage, ocN);
              SetLength(oc.HintSlot, ocN);
              SetLength(oc.HintDir, ocN);
            end;
            ocOld := oc.Count;
            oc.Keys[oc.Count] := pkVals[ri];
            oc.Hashes[oc.Count] := keys[ri];
            oc.Alive[oc.Count] := True;
            oc.HintPage[oc.Count] := 0;
            oc.HintSlot[oc.Count] := -1;
            oc.HintDir[oc.Count] := 0;
            Inc(oc.Count);
            Inc(oc.AliveCount);
            if (not oc.NeedHints) or (oc.HintFrom > ocOld) then
              oc.HintFrom := ocOld;
            oc.NeedHints := True;
          end;
        end;
      end;
    finally
      if rg <> nil then rg.LeaveReadGate;
    end;
    if bi = 1 then CommitBatch;
  except
    if bi = 1 then
      try AbortBatch; except end;
    raise;
  end;
  FFlStage := stage;
  FFlKeys := keys;
  FFlOffs := offs;
  FFlLens := lens;
  FFlPkVals := pkVals;
  FFlExistsFlags := existsFlags;
  FFlDupIdx := dupIdx;
  FFlDupSlots := dupSlots;
  RowsDone := nrows;
  Result := True;
end;

function TVTableDb.DeleteKnown(const Table: string; const Pk: string;
  const Vals: TStrArray): Boolean;
// P-155: cagiran satiri zaten okumus (toplu DELETE on-okumasi); ayni
// degerlerle ikinci kez ReadRow yapmak satir basina ~3 us israfti.
var
  t: TTableDef;
begin
  t := GetTable(Table);
  CheckRowWritable(t.Name, Pk);
  CheckRestrict(t, Vals, 'DELETE', '');
  IdxDelRow(t, Vals, Pk, -1);
  Result := FKvB.Delete(FastKeyHash(t, Pk));
  if Result then PkOrdInvalidate(t.TableId);
end;

function TVTableDb.Delete(const Table: string; const Pk: string): Boolean;
var
  t: TTableDef;
  vals: TStrArray;
  hasFkRef: Boolean;
  kv: TPair<string, TTableDef>;
  n: Integer;
begin
  t := GetTable(Table);
  CheckRowWritable(t.Name, Pk);
  // SKILL31 §5: ikincil indeks yoksa ve bu tabloya referans veren FK yoksa
  // satir degerlerini cozmek (ozellikle TEXT/BLOB) gereksizdir; satir
  // varligi ve PK dogrulamasi korunur, CheckRestrict/IdxDelRow semantigi
  // degismez (Vals yalniz bu iki yolda kullanilir).
  if Length(t.Idx) = 0 then
  begin
    hasFkRef := False;
    for kv in FTables do
      if Length(kv.Value.Fks) > 0 then
        for n := 0 to High(kv.Value.Fks) do
          if kv.Value.Fks[n].RefTable = t.Name then
          begin
            hasFkRef := True;
            Break;
          end;
    if not hasFkRef then
    begin
      if not ReadRowPkOnlyT(t, Pk) then Exit(False);
      IdxDelRow(t, nil, Pk, -1);
      Result := FKvB.Delete(FastKeyHash(t, Pk));
      if Result then PkOrdInvalidate(t.TableId);
      Exit;
    end;
  end;
  if not ReadRowT(t, Pk, vals) then Exit(False);
  CheckRestrict(t, vals, 'DELETE', '');
  IdxDelRow(t, vals, Pk, -1);
  Result := FKvB.Delete(FastKeyHash(t, Pk));
  if Result then PkOrdInvalidate(t.TableId);
end;

function TVTableDb.CandidatePks(const T: TTableDef; const Groups: TWhereGroups;
  out Pks: TStrArray; out Rows: TStrMatrix): Boolean;
// DELETE/UPDATE icin "hangi satirlara dokunulacak" sorusunu TAM TARAMA
// yapmadan cevaplar.
//
// ONCEDEN her DELETE/UPDATE ScanRows ile tum tabloyu bellege cekiyordu.
// 100.000 satirlik tabloda `WHERE id = 5` bile 641 ms tutuyordu; 5000
// nokta UPDATE = ~53 DAKIKA suruyordu. Simdi:
//   1) WHERE tek grup + tek kosul + PK kolonu + '='  -> TEK satir (O(1))
//   2) WHERE tek grup + indeksli kolon + dilimlenebilir
//      kosul (=,>,>=,<,<=,BETWEEN,IN)             -> yalniz o dilim
// Diger her durumda False doner ve cagirici tam tarama yapar.
//
// ONEMLI: donen satirlar UST KUMEDIR; WHERE'in geri kalani her zaman
// VDbMatchGroups ile yeniden elenir -> sonuc degismez.
var
  i, lo, hi, n, m: Integer;
  l2, h2: Integer;
  e: TIdxEntries;
  src: TIdxSource;
  rv: TStrArray;
  w, vmin, vmax: string;
  ct: Byte;
begin
  SetLength(Pks, 0);
  SetLength(Rows, 0);
  Result := False;
  if Length(Groups) <> 1 then Exit;

  // --- 1) PK nokta arama (en sik durum) ---
  if Length(Groups[0]) = 1 then
    if (T.PkIndex >= 0) and (Groups[0][0].Col = T.PkIndex) and
       (Groups[0][0].Op = '=') then
    begin
      if not ReadRow(T.Name, Groups[0][0].Val, rv) then Exit; // eslesme yok
      if not VDbMatchGroups(rv, Groups) then Exit;
      SetLength(Pks, 1);
      SetLength(Rows, 1);
      Pks[0] := Groups[0][0].Val;
      Rows[0] := rv;
      Exit(True);
    end;

  // --- 2) indeks dilimi ---
  for i := 0 to High(Groups[0]) do
  begin
    if (Groups[0][i].Col < 0) or (Groups[0][i].Col >= Length(T.Cols)) then Continue;
    if not TryGetIdxSource(T.TableId, Groups[0][i].Col, src) then Continue;
    w := Groups[0][i].Op;
    if (w = '=') or (w = '>') or (w = '>=') or (w = '<') or (w = '<=') then
    begin
      if IdxSourceRange(src, w, Groups[0][i].Val, e) <= 0 then Continue;
    end
    else if w = 'BETWEEN' then
    begin
      if Length(Groups[0][i].Vals) = 0 then Continue;
      if IdxSourceRangeBounds(src, Groups[0][i].Val, Groups[0][i].Vals[0],
        True, True, True, True, e) <= 0 then Continue;
    end
    else if w = 'IN' then
    begin
      // TUM degerleri kapsayan TEK aralik (UST KUME; sonra elenir).
      vmin := ''; vmax := ''; n := 0;
      for m := 0 to High(Groups[0][i].Vals) do
      begin
        if n = 0 then
        begin vmin := Groups[0][i].Vals[m]; vmax := vmin; end
        else
        begin
          if IdxSourceCompareVal(src, Groups[0][i].Vals[m], vmin) < 0 then
            vmin := Groups[0][i].Vals[m];
          if IdxSourceCompareVal(src, Groups[0][i].Vals[m], vmax) > 0 then
            vmax := Groups[0][i].Vals[m];
        end;
        Inc(n);
      end;
      if n = 0 then Continue;
      if IdxSourceRangeBounds(src, vmin, vmax, True, True, True, True, e) <= 0 then
        Continue;
    end
    else
      Continue;
    // dilimdeki PKlari topla; satirlari SADECE onlar icin oku
    // KR-2: on-tahsis ile O(N^2) SetLength(+1) kopyalamasi engellenir.
    SetLength(Pks, Length(e));
    SetLength(Rows, Length(e));
    n := 0;
    for m := 0 to High(e) do
    begin
      if not ReadRow(T.Name, e[m].Pk, rv) then Continue;
      if not VDbMatchGroups(rv, Groups) then Continue;
      Pks[n] := e[m].Pk;
      Rows[n] := rv;
      Inc(n);
    end;
    SetLength(Pks, n);
    SetLength(Rows, n);
    Exit(True);
  end;
  Result := False;
end;

function TVTableDb.DeleteWhere(const Table: string; const Groups: TWhereGroups): Integer;
var
  t: TTableDef;
  pks: TStrArray;
  rows: TStrMatrix;
  i, j: Integer;
  ownBatch: Boolean;
begin
  Result := 0;
  t := GetTable(Table);
  // SQL katmanindan BEGIN ile gelen bir transaction varsa ic ice batch ACMA.
  // Kendi batch'imizi biz baslatti ise commit de biz yapariz.
  ownBatch := not FKvB.InBatch;
  { P-147: write-set aday/tarama okumasindan ONCE acilir; aksi halde
    okuma kumesi izlenmez ve araya giren yabanci commit sessiz silme
    kaybi uretir. Explicit transaction'da (InBatch) dis write-set'e
    dokunulmaz. }
  if ownBatch then FKvB.BeginBatch;
  try
    if Assigned(VdbTableDmlProbe) then
      VdbTableDmlProbe(VDB_TABLE_DML_PROBE_BEFORE);
    // ONCEDEN: ScanRows -> HER ZAMAN tam tarama (WHERE id=5 bile 641 ms).
    // Simdi: WHERE daraltabiliyorsa yalniz o satirlar okunur.
    if not CandidatePks(t, Groups, pks, rows) then
      ScanRows(t.Name, pks, rows);
    if Assigned(VdbTableDmlProbe) then
      VdbTableDmlProbe(VDB_TABLE_DML_PROBE_AFTER);
    for i := 0 to High(pks) do
    begin
      if not VDbMatchGroups(rows[i], Groups) then Continue;
      CheckRestrict(t, rows[i], 'DELETE', '');
      IdxDelRow(t, rows[i], pks[i], -1);
      FKvB.Delete(FastKeyHash(t, pks[i]));
      Inc(Result);
    end;
    if Result > 0 then PkOrdInvalidate(t.TableId);
    if ownBatch then
    begin
      { Eslesen satir yoksa write-set'i gen artirmadan kapat. }
      if Result > 0 then FKvB.CommitBatch else FKvB.AbortBatch;
      { SKILL22 §2 (P1-A): her iki dalda da islem siniri -> gunluk bosalir. }
      IdxUndoBoundary;
    end;
  except
    { AbortBatch ikinci bir istisna firlatirsa asil hatayi maskelemesin. }
    if ownBatch then
      try AbortBatch; except end;
    raise;
  end;
end;

function TVTableDb.FastKeyHash(const T: TTableDef; const Pk: string): QWord;
// H26: VDbHashKey(t.Name, Pk) ile ayni sonuc; tablo prefix'i onbellekte.
// ASCII pk'da UTF8Encode+string birlesimi yoktur (InsertEx H10 yolu).
begin
  if FKeyPrefixName <> T.Name then
  begin
    FKeyPrefixName := T.Name;
    FKeyPrefixVal := VDbHashKeyPrefix(T.Name);
  end;
  if VDbIsPureAscii(Pk) then
  begin
    if Length(Pk) > 0 then
      Result := VDbHashKeyBytes(FKeyPrefixVal, PByte(@Pk[1]), Length(Pk))
    else
      Result := VDbHashKeyBytes(FKeyPrefixVal, nil, 0);
  end
  else
    Result := VDbHashKey(T.Name, Pk);
end;

function TVTableDb.ReadRowT(const T: TTableDef; const Pk: string;
  out Vals: TStrArray): Boolean;
var
  b: TBytes;
  tid: Word;
  apk: string;
  hk: QWord;
begin
  Result := False;
  hk := FastKeyHash(T, Pk);
  if not FKvB.Get(hk, b) then Exit;
  if not DecodeRow(b, tid, apk, Vals) then Exit;
  if (tid = T.TableId) and (apk = Pk) then
  begin
    Result := True;
    Exit;
  end;
  // Anahtara bir kayit var ama icindeki (tablo, pk) beklenen degil.
  // ONCEDEN burada sadece False donuluyordu; sonuc SATIR GORUNMEZ OLURDU
  // (sessiz veri kaybi). Artik net hata verilir.
  raise EVDbException.CreateFmt(ecHashCollision,
    'HASH CARPISMASI: tablo %s, istenen pk=%s ama kayit %s satiri iceriyor. ' +
    'Veritabani bozulmus; yedekten geri yukleyin.', [T.Name, Pk, apk]);
end;

function TVTableDb.ReadRow(const Table: string; const Pk: string; out Vals: TStrArray): Boolean;
var
  t: TTableDef;
begin
  t := GetTable(Table);
  Result := ReadRowT(t, Pk, Vals);
end;

function TVTableDb.ReadRowPkOnlyT(const T: TTableDef; const Pk: string): Boolean;
// SKILL31 §5: deger cozumu yapmadan satir varligi + PK + govde bicimi.
var
  b: TBytes;
  H: TVdbRowHdr;
  tid: Word;
  apk: string;
  hk: QWord;
  p, i, cc: Integer;
  vl: LongInt;
begin
  Result := False;
  hk := FastKeyHash(T, Pk);
  if not FKvB.Get(hk, b) then Exit;
  if Length(b) < 2 then Exit;
  if not VdbRowHdrOf(@b[0], Length(b), H) then Exit;
  tid := H.TableId;
  if not VdbRowPkOf(@b[0], Length(b), H, apk) then Exit;
  cc := H.ColCount;
  p := H.ColOff;
  for i := 0 to cc - 1 do
  begin
    if p >= Length(b) then Exit;
    Inc(p);   // deger tipi baytini atla (degerler silme tarafindan kullanilmaz)
    if not VdbRowColLen(@b[0], Length(b), p, H.Ext, vl) then Exit;
    if vl = -1 then Continue;
    if (vl < 0) or (p + vl > Length(b)) then Exit;
    Inc(p, vl);
  end;
  if (tid = T.TableId) and (apk = Pk) then
  begin
    Result := True;
    Exit;
  end;
  raise EVDbException.CreateFmt(ecHashCollision,
    'HASH CARPISMASI: tablo %s, istenen pk=%s ama kayit %s satiri iceriyor. ' +
    'Veritabani bozulmus; yedekten geri yukleyin.', [T.Name, Pk, apk]);
end;

{ v3.71 / SKILL6 03 (F-49) asama 2b: ReadRow ile BIREBIR ayni, ancak
  NULL maskesini de dondurur. Nulls[i] = True ise Vals[i] NULL'dur
  (Vals[i] bos metin tutar). Maske uzunlugu her zaman kolon sayisi
  kadardir; bos donmez. }
function TVTableDb.ReadRowExT(const T: TTableDef; const Pk: string;
  out Vals: TStrArray; out Nulls: TNulArr): Boolean;
var
  b: TBytes;
  tid: Word;
  apk: string;
  hk: QWord;
begin
  Result := False;
  SetLength(Nulls, 0);
  hk := FastKeyHash(T, Pk);
  if not FKvB.Get(hk, b) then Exit;
  if not DecodeRowEx(b, tid, apk, Vals, Nulls) then Exit;
  if (tid = T.TableId) and (apk = Pk) then
  begin
    Result := True;
    Exit;
  end;
  raise EVDbException.CreateFmt(ecHashCollision,
    'HASH CARPISMASI: tablo %s, istenen pk=%s ama kayit %s satiri iceriyor. ' +
    'Veritabani bozulmus; yedekten geri yukleyin.', [T.Name, Pk, apk]);
end;

function TVTableDb.ReadRowEx(const Table: string; const Pk: string;
  out Vals: TStrArray; out Nulls: TNulArr): Boolean;
var
  t: TTableDef;
begin
  t := GetTable(Table);
  Result := ReadRowExT(t, Pk, Vals, Nulls);
end;

function TVTableDb.ScanRows(const Table: string; out Pks: TStrArray; out Rows: TStrMatrix): Integer;
begin
  // R-13 Full: filtresiz tarama = bos hedef kumeli tarama.
  Result := ScanRowsPart(Table, Pks, Rows, Default(TPartTargets));
end;

function TVTableDb.ScanRowsEx(const Table: string; out Pks: TStrArray;
  out Rows: TStrMatrix; out Nulls: TNullMatrix): Integer;
begin
  Result := ScanRowsPartEx(Table, Pks, Rows, Nulls, Default(TPartTargets));
end;

function VDbPartHash(const S: string): QWord;
{ R-13 Full: HASH bolme icin deterministik 64-bit FNV-1a. Ayni deger
  (ayni string bicimiyle) her zaman ayni bolume duser. }
var
  i: Integer;
begin
  Result := QWord($CBF29CE484222325);
  for i := 1 to Length(S) do
  begin
    Result := Result xor QWord(Ord(S[i]));
    Result := Result * QWord($100000001B3);
  end;
end;

function TVTableDb.PartValueOf(const T: TTableDef; const Val: string): Integer;
{ R-13 Full: bolme anahtari degerinin bolumu.
  HASH : FNV-1a mod N. LIST: listedeki indeks; listede yoksa DEFAULT
  (son) bolumu. RANGE: min alti=0, aralik ici=1, max ustu=2.
  Sayisal RANGE degerleri Int64 ile; cevrilemezse METIN karsilastirmasi
  (hedef hesabi ayni yolu izledigi icin tutarlidir). -1 = hesaplanamadi.

  GUVENLIK (INT kanoniklestirme): depolama INT degeri dogrular ama
  yeniden yazmaz ('05' boylece '05' olarak yazar). Sayisal WHERE
  esitligi '05' = 5 dogruyken bolum hash'i farkli olurdu -> satir
  YANLIS elenirdi. Bu yuzden INT bolme kolonunda deger once IntToStr
  ile kanoniklestirilir: satir da hedef literal de ayni bicime iner. }
var
  i: Integer;
  ia, ib, iv: Int64;
  n: Integer;
  v: string;
begin
  Result := -1;
  if T.PartType = '' then Exit;
  v := Val;
  for i := 0 to High(T.Cols) do
    if T.Cols[i].Name = T.PartCol then
    begin
      if (T.Cols[i].Ctype = VCT_INT) and VDbParseInt(v, iv) then
        v := IntToStr(iv);
      Break;
    end;
  if T.PartType = 'HASH' then
  begin
    if Length(T.PartVals) = 0 then Exit;
    n := StrToIntDef(T.PartVals[0], 0);
    if n < 1 then Exit;
    Result := Integer(VDbPartHash(v) mod QWord(n));
  end
  else if T.PartType = 'LIST' then
  begin
    for i := 0 to High(T.PartVals) do
      if T.PartVals[i] = v then Exit(i);
    Result := Length(T.PartVals);   // DEFAULT bolumu
  end
  else if T.PartType = 'RANGE' then
  begin
    if Length(T.PartVals) < 2 then Exit;
    if VDbParseInt(T.PartVals[0], ia) and VDbParseInt(T.PartVals[1], ib) and
       VDbParseInt(v, iv) then
    begin
      if iv < ia then Result := 0
      else if iv > ib then Result := 2
      else Result := 1;
    end
    else
    begin
      if v < T.PartVals[0] then Result := 0
      else if v > T.PartVals[1] then Result := 2
      else Result := 1;
    end;
  end;
end;

function TVTableDb.PartRowOf(const T: TTableDef; const Row: TStrArray): Integer;
var
  i: Integer;
begin
  Result := -1;
  if T.PartType = '' then Exit;
  for i := 0 to High(T.Cols) do
    if T.Cols[i].Name = T.PartCol then
    begin
      if i <= High(Row) then Result := PartValueOf(T, Row[i]);
      Exit;
    end;
end;

function TVTableDb.PartCountOf(const T: TTableDef): Integer;
begin
  Result := 0;
  if T.PartType = '' then Exit;
  if T.PartType = 'HASH' then
  begin
    if Length(T.PartVals) > 0 then Result := StrToIntDef(T.PartVals[0], 0);
  end
  else if T.PartType = 'LIST' then
    Result := Length(T.PartVals) + 1   // + DEFAULT bolumu
  else if T.PartType = 'RANGE' then
    Result := 3;
end;

function TVTableDb.PartLabelOf(const T: TTableDef; PartNo: Integer): string;
begin
  Result := '';
  if T.PartType = 'HASH' then
    Result := 'p' + IntToStr(PartNo)
  else if T.PartType = 'LIST' then
  begin
    if PartNo < Length(T.PartVals) then
      Result := 'values: ' + T.PartVals[PartNo]
    else
      Result := 'DEFAULT';
  end
  else if T.PartType = 'RANGE' then
  begin
    if Length(T.PartVals) < 2 then Exit;
    case PartNo of
      0: Result := 'below ' + T.PartVals[0];
      1: Result := 'range ' + T.PartVals[0] + '..' + T.PartVals[1];
    else
      Result := 'above ' + T.PartVals[1];
    end;
  end;
end;

function TVTableDb.ScanRowsPartEx(const Table: string; out Pks: TStrArray;
  out Rows: TStrMatrix; out Nulls: TNullMatrix;
  const Targets: TPartTargets): Integer;
var
  t: TTableDef;
  keys: TQWordArray;
  k: QWord;
  tid: Word;
  pk: string;
  vals: TStrArray;
  nls: TNulArr;
  raw: TValArray;
  i, n: Integer;
  pci: Integer;       // R-13 Full: bolme kolonu indeksi (-1 = filtre yok)
  pno, pj: Integer;
  hit: Boolean;
  hashPrefix: QWord;  // P-111: VDbHashKeyPrefix tohumu (dongu disinda)
  kh: QWord;
begin
  t := GetTable(Table);
  // R-13 Full: bolme kolonunu BIR KEZ coz. Filtre istenmis ama kolon
  // cozulemiyorsa filtre YOK sayilir (guvenli taraf: yanlis eleme olmaz).
  pci := -1;
  if Targets.HasFilter and (t.PartType <> '') then
    for i := 0 to High(t.Cols) do
      if t.Cols[i].Name = t.PartCol then begin pci := i; Break; end;
  FKvB.ScanAll(keys, raw, t.TableId);   // R-26: diger tablolar okunmaz
  if Length(keys) <> Length(raw) then
    raise EVDbException.CreateFmt(ecCorrupt,
      'ScanAll keys/raw uyusmazligi: tablo=%s keys=%d raw=%d',
      [t.Name, Length(keys), Length(raw)]);
  // keys/raw zaten aday satir sayisi kadar ayrildi. Sonuc dizilerini de
  // basta bir kez ayir; her satirda SetLength yapmak O(N^2) kopyalamaya
  // yol aciyordu.
  SetLength(Pks, Length(keys));
  SetLength(Rows, Length(keys));
  SetLength(Nulls, Length(keys));
  n := 0;
  hashPrefix := VDbHashKeyPrefix(t.Name);   // P-111: bir kez
  for i := 0 to High(keys) do
  begin
    k := keys[i];
    if k = VDB_SCHEMA_KEY then Continue;
    // F2-16: COZULEMEYEN SATIR sessizce ATLANIYORDU. Bu tabloya ait
    // olabilecek tek bir bozuk kayit, SELECT/UPDATE/DELETE sonuclarini
    // sessizce eksik donduruyordu ("satir kayip" ama hata yok).
    // Artik net hata: veri bozulmus, yedekten geri yuklenmeli.
    if Length(raw[i]) < 2 then
      raise EVDbException.CreateFmt(ecCorrupt,
        'ScanAll bos kayit: tablo=%s i=%d n=%d len=%d anahtar=%d',
        [t.Name, i, Length(keys), Length(raw[i]), k]);
    if not DecodeRowEx(raw[i], tid, pk, vals, nls) then
      raise EVDbException.CreateFmt(ecCorrupt,
        'VDb: kayit cozulemedi (tablo=%s, anahtar=%d). Veritabani bozulmus; ' +
        'yedekten geri yukleyin.', [t.Name, k]);
    if tid <> t.TableId then Continue;
    // CARPISMA DENETIMI: anahtar, kaydin icindeki (tablo, pk) ciftinden
    // hesaplanmis olmali. Degilse iki farkli satir ayni 64-bit anahtari
    // paylasmis demektir; bu durumda SATIR SESSIZCE BIR DIGERININ
    // YERINE GEZER (veri kaybi, hicbir hata verilmez). Artik net hata verir.
    if (Length(pk) > 0) and VDbIsPureAscii(pk) then
      kh := VDbHashKeyBytes(hashPrefix, PByte(@pk[1]), Length(pk))
    else
      kh := VDbHashKey(t.Name, pk);
    if kh <> k then
      raise EVDbException.CreateFmt(ecHashCollision, 
        'HASH CARPISMASI: tablo %s, pk=%s -> iki satir ayni anahtari paylasiyor. ' +
        'Veritabani bozulmus; yedekten geri yukleyin.', [t.Name, pk]);
    // R-13 Full: PARTITION PRUNING — hedef bolum kumesi DISINDEKI satir
    // hic materialize edilmez (WHERE degerlendirmesine hic ulasmaz).
    // pno = -1 (hesaplanamadi) ise satir ELENMEZ: guvenli taraf.
    if pci >= 0 then
    begin
      pno := -1;
      if pci <= High(vals) then pno := PartValueOf(t, vals[pci]);
      if pno >= 0 then
      begin
        hit := False;
        for pj := 0 to High(Targets.Parts) do
          if Targets.Parts[pj] = pno then begin hit := True; Break; end;
        if not hit then Continue;
      end;
    end;
    Pks[n] := pk; Rows[n] := vals; Nulls[n] := nls; Inc(n);
  end;
  SetLength(Pks, n);
  SetLength(Rows, n);
  SetLength(Nulls, n);
  Result := n;
end;

function TVTableDb.ScanRowsPart(const Table: string; out Pks: TStrArray;
  out Rows: TStrMatrix; const Targets: TPartTargets): Integer;
var
  nls: TNullMatrix;
begin
  Result := ScanRowsPartEx(Table, Pks, Rows, nls, Targets);
end;

function TVTableDb.ScanRowsAt(const Table: string; Sequence: Integer;
  out Pks: TStrArray; out Rows: TStrMatrix;
  out ActualSequence: Integer): Boolean;
var
  t: TTableDef;
  keys: TQWordArray;
  raw: TValArray;
  i, n: Integer;
  tid: Word;
  pk: string;
  vals: TStrArray;
begin
  SetLength(Pks, 0);
  SetLength(Rows, 0);
  ActualSequence := 0;
  Result := False;
  if FKvB = nil then Exit;
  t := GetTable(Table);
  if not FKvB.ScanAllAt(t.TableId, Sequence, keys, raw, ActualSequence) then
    Exit;
  if ActualSequence < 0 then
  begin
    { WAL penceresi bos: gecmis yok. Cagiran (VDbExecutor) acik hata verir. }
    SetLength(Pks, 0);
    SetLength(Rows, 0);
    Exit(True);
  end;
  SetLength(Pks, Length(keys));
  SetLength(Rows, Length(keys));
  n := 0;
  for i := 0 to High(keys) do
  begin
    if keys[i] = VDB_SCHEMA_KEY then Continue;
    { F2-16/BT-3 ile ayni kurallar: cozulemeyen kayit ve hash carpismasi
      SESSIZCE atlanmaz. Gecmis goruntu de ayni denetimlerden gecer. }
    if not DecodeRow(raw[i], tid, pk, vals) then
      raise EVDbException.CreateFmt(ecCorrupt,
        'AS OF: kayit cozulemedi (tablo=%s, anahtar=%d). Anlik goruntu ' +
        'bozuk; yedekten geri yukleyin.', [t.Name, keys[i]]);
    if tid <> t.TableId then Continue;
    if VDbHashKey(t.Name, pk) <> keys[i] then
      raise EVDbException.CreateFmt(ecHashCollision,
        'AS OF: HASH CARPISMASI (tablo %s, pk=%s): anlik goruntu bozuk; ' +
        'yedekten geri yukleyin.', [t.Name, pk]);
    Pks[n] := pk;
    Rows[n] := vals;
    Inc(n);
  end;
  SetLength(Pks, n);
  SetLength(Rows, n);
  Result := True;
end;

function TVTableDb.ScanRowsAtLog(const Table: string;
  TimestampMs, Version: Int64;
  out Pks: TStrArray; out Rows: TStrMatrix;
  out ActualTsMs, ActualSeq: Int64): Boolean;
var
  t: TTableDef;
  keys: TQWordArray;
  raw: TValArray;
  i, n: Integer;
  tid: Word;
  pk: string;
  vals: TStrArray;
begin
  SetLength(Pks, 0);
  SetLength(Rows, 0);
  ActualTsMs := 0;
  ActualSeq := 0;
  Result := False;
  if FKvB = nil then Exit;
  t := GetTable(Table);
  if not FKvB.ScanAllAtLogTime(t.TableId, TimestampMs, Version,
    keys, raw, ActualTsMs, ActualSeq) then
    Exit;
  SetLength(Pks, Length(keys));
  SetLength(Rows, Length(keys));
  n := 0;
  for i := 0 to High(keys) do
  begin
    if keys[i] = VDB_SCHEMA_KEY then Continue;
    if not DecodeRow(raw[i], tid, pk, vals) then
      raise EVDbException.CreateFmt(ecCorrupt,
        'AS OF: kayit cozulemedi (tablo=%s, anahtar=%d). Anlik goruntu ' +
        'bozuk; yedekten geri yukleyin.', [t.Name, keys[i]]);
    if tid <> t.TableId then Continue;
    if VDbHashKey(t.Name, pk) <> keys[i] then
      raise EVDbException.CreateFmt(ecHashCollision,
        'AS OF: HASH CARPISMASI (tablo %s, pk=%s): anlik goruntu bozuk; ' +
        'yedekten geri yukleyin.', [t.Name, pk]);
    Pks[n] := pk;
    Rows[n] := vals;
    Inc(n);
  end;
  SetLength(Pks, n);
  SetLength(Rows, n);
  Result := True;
end;

function TVTableDb.EvalSetExpr(const T: TTableDef; const E: TSetExpr;
  const Old: TStrArray; const ColName: string): string;
// UPDATE ... SET degerini HESAPLAR.
//
//   Sag (E.ColA) kolonu NULL ise sonuc da NULL'dir (bos string).
//   Metin kolonlarda aritmetik reddedilir (sessizce sayiya cevrilmez) --
//   bu, veri bozulmasini onler.
var
  ct: Byte;
  ia, ib, ir: Int64;
  fa, fb, fr: Double;
  rightS: string;
  isInt: Boolean;
begin
  if E.Kind = 0 then Exit(E.Lit);
  isInt := (T.Cols[E.ColA].Ctype = VCT_INT) or (T.Cols[E.ColA].Ctype = VCT_BOOL);
  ct := T.Cols[E.ColA].Ctype;
  if Old[E.ColA] = '' then Exit('');      // NULL + x = NULL
  if not isInt then
    if ct <> VCT_FLOAT then
      raise EVDbException.Create(ecTypeMismatch, 'SET ifadesi sayisal olmayan kolonda: ' + ColName);
  // sag taraf
  if E.ColB >= 0 then
  begin
    rightS := Old[E.ColB];
    if rightS = '' then Exit('');
  end
  else
    rightS := E.Lit;

  if isInt then
  begin
    if not VDbParseInt(Old[E.ColA], ia) then
      raise EVDbException.Create(ecTypeMismatch, 'SET: INTEGER degil: ' + Old[E.ColA]);
    if not VDbParseInt(rightS, ib) then
      raise EVDbException.Create(ecTypeMismatch, 'SET: INTEGER degil: ' + rightS);
    case E.Op of
      '+': ir := ia + ib;
      '-': ir := ia - ib;
      '*': ir := ia * ib;
      '/': begin
              if ib = 0 then raise EVDbException.Create(ecMathError, 'SET: sifira bolme');
              ir := ia div ib;
            end;
      '%': begin
              if ib = 0 then raise EVDbException.Create(ecMathError, 'SET: mod sifir');
              ir := ia mod ib;
            end;
      else raise EVDbException.Create(ecUnsupported, 'SET: bilinmeyen islem: ' + E.Op);
    end;
    Result := IntToStr(ir);
  end
  else
  begin
    if not VDbParseFloat(Old[E.ColA], fa) then
      raise EVDbException.Create(ecTypeMismatch, 'SET: sayi degil: ' + Old[E.ColA]);
    if not VDbParseFloat(rightS, fb) then
      raise EVDbException.Create(ecTypeMismatch, 'SET: sayi degil: ' + rightS);
    case E.Op of
      '+': fr := fa + fb;
      '-': fr := fa - fb;
      '*': fr := fa * fb;
      '/': begin
              if fb = 0 then raise EVDbException.Create(ecMathError, 'SET: sifira bolme');
              fr := fa / fb;
            end;
      '%': raise EVDbException.Create(ecMathError, 'SET: FLOAT kolonda % kullanilamaz');
      else raise EVDbException.Create(ecUnsupported, 'SET: bilinmeyen islem: ' + E.Op);
    end;
    Result := VDbFloatToStr(fr);
  end;
end;

function TVTableDb.UpdateRowInPlace(const Table: string; const Pk: string;
  const SrcVals: TStrArray; PreReadVals: TStrArray;
  const NewNulls: TNulArr; const PreReadNulls: TNulArr): Boolean;
var
  t: TTableDef;
begin
  t := GetTable(Table);
  Result := UpdateRowInPlaceT(t, Pk, SrcVals, PreReadVals, NewNulls, PreReadNulls);
end;

function TVTableDb.UpdateRowInPlaceT(const ATable: TTableDef; const Pk: string;
  const SrcVals: TStrArray; PreReadVals: TStrArray;
  const NewNulls: TNulArr; const PreReadNulls: TNulArr): Boolean;
var
  t: TTableDef;
  i, j, k2, k3: Integer;
  setIdx, idxCols: TIntArray;
  needUpd, isRefCol: Boolean;
  oldVals, newVals: TStrArray;
  oldMask: TNulArr;
  b, oldB: TBytes;
  key: QWord;
  exTid: Word;
  exPk: string;
  exVals: TStrArray;
  kv: TPair<string, TTableDef>;
  n: Integer;
  hasNewMask, hasOldMask, anyNull: Boolean;
{$IFDEF APPLPROF}
  p0, p1, p2, p3, p4, p5, p6, p7, p8: Int64;
{$ENDIF}

  function OldIsNull(AIdx: Integer): Boolean;
  begin
    if hasOldMask then Result := (AIdx < Length(oldMask)) and oldMask[AIdx]
    else Result := oldVals[AIdx] = '';
  end;

  function NewIsNull(AIdx: Integer): Boolean;
  begin
    if hasNewMask then Result := (AIdx < Length(NewNulls)) and NewNulls[AIdx]
    else Result := newVals[AIdx] = '';
  end;

begin
{$IFDEF APPLPROF}
  p0 := TTsc;
{$ENDIF}
  hasNewMask := (NewNulls <> nil) and (Length(NewNulls) > 0);
  hasOldMask := (PreReadNulls <> nil) and (Length(PreReadNulls) > 0);
  t := ATable;
  CheckRowWritable(t.Name, Pk);
{$IFDEF APPLPROF}
  p1 := TTsc; UPGet := UPGet + (p1 - p0);
{$ENDIF}
  if PreReadVals <> nil then
  begin
    oldVals := PreReadVals;       // satir zaten okunmus — KV Get + DecodeRow atlaniyor
    if hasOldMask then oldMask := PreReadNulls;
  end
  else if hasOldMask then
  begin
    if not ReadRowEx(t.Name, Pk, oldVals, oldMask) then Exit(False);
  end
  else if not ReadRow(t.Name, Pk, oldVals) then Exit(False);
  if Length(SrcVals) <> Length(t.Cols) then
    raise EVDbException.Create(ecColumnNotFound,
      'UPDATE: sutun sayisi uymuyor (' + t.Name + ')');

  // CheckConstraints Vals'i YERINDE normalize eder (var parametre), bu
  // yuzden const NewVals'i dogrudan veremeyiz; calisma kopyasi kullanilir.
  newVals := Copy(SrcVals, 0, Length(SrcVals));
  // M10: SET'ten bagimsiz olarak GENERATED kolonlari yeniden hesapla.
  VDbApplyGenerated(t, newVals);
  // M10: IDENTITY degeri UPDATE ile degistirilemez.
  VDbCheckIdentityUnchanged(t, oldVals, newVals);
{$IFDEF APPLPROF}
  p2 := TTsc; UPGen := UPGen + (p2 - p1);
{$ENDIF}

  // Yalnizca GERCEKTEN degisen kolonlar. (Once SET edilen tum kolonlar
  // listeleniyordu; degismeyenleri indeks bakiminda gezmek gereksizdi.)
  // M10: generated kolonlar da burada yakalanir.
  SetLength(setIdx, 0);
  for i := 0 to High(t.Cols) do
    if (oldVals[i] <> newVals[i]) or (OldIsNull(i) <> NewIsNull(i)) then
    begin
      SetLength(setIdx, Length(setIdx) + 1);
      setIdx[High(setIdx)] := i;
    end;
  if Length(setIdx) = 0 then Exit(True);   // hicbir sey degismemis
{$IFDEF APPLPROF}
  p3 := TTsc; UPSet := UPSet + (p3 - p2);
{$ENDIF}

  CheckConstraints(t, newVals, Pk);
  if not VDbCheckOK(newVals, t.Checks) then
    raise EVDbException.Create(ecCheckViolation, 'CHECK ihlali: ' + t.Name);
  // FK kontrolu: YENI deger gecerli olmali (INSERT ile ayni kural)
  if hasNewMask then
    CheckFkEx(t, newVals, NewNulls)
  else
    CheckFk(t, newVals);
{$IFDEF APPLPROF}
  p4 := TTsc; UPChk := UPChk + (p4 - p3);
{$ENDIF}

  // Referans degeri degistiriliyorsa cocuklarin hala bu satiri
  // gostermesi lazim. Tetikleyici, kolonun UNIQUE/PK olmasi degil
  // BIR COCUK FK'NIN RefCol'u OLMASI dir: UNIQUE olmayan bir kolonu
  // da referans alabiliriz. UNIQUE sarti eklenirse ON UPDATE CASCADE
  // hic tetiklenmez.
  // F1-4: yalniz DEGISEN kolon bir cocuk FK'nin RefCol'u ise cagir;
  // RefColFilter ile o kolona ait FK'lar isaretlenir, digerleri atlanir.
  if FTables.Count > 1 then
  for j := 0 to High(setIdx) do
  begin
    isRefCol := False;
    for kv in FTables do
    begin
      if kv.Key = t.Name then Continue;
      for n := 0 to High(kv.Value.Fks) do
        if SameText(kv.Value.Fks[n].RefTable, t.Name) and
           (FindCol(t, kv.Value.Fks[n].RefCol) = setIdx[j]) then
        begin
          isRefCol := True;
          Break;
        end;
      if isRefCol then Break;
    end;
    if isRefCol then
      CheckRestrict(t, oldVals, 'UPDATE', newVals[setIdx[j]], setIdx[j]);
  end;
{$IFDEF APPLPROF}
  p5 := TTsc; UPFk := UPFk + (p5 - p4);
{$ENDIF}

  // H26: EncodeRowInto (yeniden kullanilan FEncBuf) + PutPtr: satir basina
  // gecici TBytes tahsisi ve EncodeRow'un kopyasi kalkar.
  if hasNewMask then
    n := EncodeRowInto(FEncBuf, t.TableId, Pk, t, newVals, NewNulls)
  else
    n := EncodeRowInto(FEncBuf, t.TableId, Pk, t, newVals);
{$IFDEF APPLPROF}
  p6 := TTsc; UPEnc := UPEnc + (p6 - p5);
{$ENDIF}
  anyNull := False;
  if hasNewMask then
    for i := 0 to High(NewNulls) do
      if NewNulls[i] then begin anyNull := True; Break; end;
  if anyNull then
    NoteTableNulls(t.Name);
  key := FastKeyHash(t, Pk);
  { Hash carpisma denetimi zaten ReadRow'da yapildi (orada raise eder).
    Burada ikinci kez Get+DecodeRow yapmak her UPDATE'te satiri bir kez
    daha cozuyordu; gereksiz. }
  FKvB.PutPtr(key, Pointer(FEncBuf), n);
{$IFDEF APPLPROF}
  p7 := TTsc; UPPut := UPPut + (p7 - p6);
{$ENDIF}

  // Indeks bakimi: yalniz degisen kolonlardan birini iceren indeksler.
  // Once IdxDel(eski)+IdxAdd(yeni) idi; batch icinde eski deger bayat
  // okununca indeks mUKERRER girdi birakiyordu.
  for j := 0 to High(t.Idx) do
  begin
    idxCols := IdxColsOf(t, j);
    needUpd := False;
    for k2 := 0 to High(setIdx) do
      for k3 := 0 to High(idxCols) do
        if setIdx[k2] = idxCols[k3] then
        begin
          needUpd := True;
          Break;
        end;
    // F-19: INCLUDE kolonlari indeks girdisinin ICINDE tasindigi icin
    // degismeleri de indeks girdisini yenilemeyi gerektirir — anahtar
    // kolonlarla kesismese bile.
    if not needUpd then
      for k3 := 0 to High(t.Idx[j].Incl) do
        for k2 := 0 to High(setIdx) do
          if setIdx[k2] = t.Idx[j].Incl[k3] then
          begin
            needUpd := True;
            Break;
          end;
    // F-17: PARTIAL indeksin KOSULU, indeks kolonlarindan bagimsiz
    // olarak degisen bir kolona bagli olabilir
    // ("CREATE INDEX ix ON t(v) WHERE aktif = 1"; UPDATE ... SET aktif = 0).
    // Boyle bir durumda indeks satiri girer/cikar, ama setIdx indeks
    // kolonlariyla kesismez — yalniz "degisen kolon" bakisi onu kaçirir.
    // Bu yuzden partial indeksler her UPDATE'te yeniden degerlendirilir.
    if t.Idx[j].Predicate <> '' then needUpd := True;
    if needUpd then
    begin
      // F1-5: UNIQUE haritada bayat girdi kalmasin.
      IdxDelRow(t, oldVals, Pk, j);
      IdxAddRow(t, newVals, Pk, j);
    end;
  end;
  Result := True;
{$IFDEF APPLPROF}
  p8 := TTsc; UPIdx := UPIdx + (p8 - p7); UPTbl := UPTbl + (p8 - p0);
  Inc(UPN);
{$ENDIF}
end;

function TVTableDb.UpdateWhere(const Table: string; const SetCols: array of string; const SetExprs: TSetExprs;
  const Groups: TWhereGroups): Integer;
var
  t: TTableDef;
  pks: TStrArray;
  rows: TStrMatrix;
  i, j: Integer;
  setIdx: TIntArray;
  oldVals, newVals: TStrArray;
  oldMask, newMask: TNulArr;
  nulls: TNullMatrix;
  ownBatch: Boolean;
  maskOk, updOk: Boolean;
begin
  Result := 0;
  t := GetTable(Table);
  // SQL katmanindan BEGIN ile gelen bir transaction varsa ic ice batch ACMA.
  // Kendi batch'imizi biz baslatti ise commit de biz yapariz.
  ownBatch := not FKvB.InBatch;
  { P-147: write-set aday/tarama okumasindan ONCE acilir; aksi halde
    okuma kumesi izlenmez ve araya giren yabanci commit sessiz guncelleme
    kaybi uretir. Explicit transaction'da (InBatch) dis write-set'e
    dokunulmaz. }
  if ownBatch then FKvB.BeginBatch;
  try
    if Assigned(VdbTableDmlProbe) then
      VdbTableDmlProbe(VDB_TABLE_DML_PROBE_BEFORE);
    // ONCEDEN: ScanRows -> HER ZAMAN tam tarama. `WHERE id = 5` yazsan bile
    // tum tablo bellege cekiliyordu (100.000 satirda 641 ms; 5000 UPDATE
    // = ~53 DAKIKA). Simdi: WHERE daraltabiliyorsa yalniz o satirlar okunur
    // (PK nokta arama O(1), indeks dilimi O(dilim)).
    maskOk := False;
    SetLength(nulls, 0);
    if not CandidatePks(t, Groups, pks, rows) then
    begin
      ScanRowsEx(t.Name, pks, rows, nulls);
      maskOk := Length(nulls) = Length(rows);
    end;
    if Assigned(VdbTableDmlProbe) then
      VdbTableDmlProbe(VDB_TABLE_DML_PROBE_AFTER);
    for i := 0 to High(pks) do
    begin
      if not VDbMatchGroups(rows[i], Groups) then Continue;
      SetLength(setIdx, Length(SetCols));
      for j := 0 to High(SetCols) do
      begin
        setIdx[j] := FindCol(t, SetCols[j]);
        if setIdx[j] < 0 then raise EVDbException.Create(ecColumnNotFound, 'kolon yok: ' + SetCols[j]);
        if (t.PkIndex >= 0) and (setIdx[j] = t.PkIndex) then
        raise EVDbException.Create(ecUnsupported, 'PK guncellenemez');
      end;
      oldVals := Copy(rows[i], 0, Length(rows[i]));
      newVals := Copy(rows[i], 0, Length(rows[i]));
      if maskOk and (i < Length(nulls)) then
      begin
        oldMask := Copy(nulls[i], 0, Length(nulls[i]));
        newMask := Copy(nulls[i], 0, Length(nulls[i]));
      end
      else
      begin
        SetLength(oldMask, 0);
        SetLength(newMask, 0);
      end;
      for j := 0 to High(SetCols) do
      begin
        // SET degeri satira gore HESAPLANIR (orn. n = n + 1)
        newVals[setIdx[j]] := EvalSetExpr(t, SetExprs[j], oldVals, SetCols[j]);
        // F-49 (2c): bu API'nin SET ifadeleri metin dondurur; NULL'i ifade
        // edemez, bu yuzden SET edilen kolon her zaman GERCEK degerdir.
        if Length(newMask) > 0 then
          if setIdx[j] < Length(newMask) then newMask[setIdx[j]] := False;
      end;
      // Satir mantigi TEK yerde: UpdateRowInPlace (kisitler + FK +
      // ON UPDATE CASCADE/RESTRICT + indeks/UNIQUE bakimi).
      // PreReadVals: rows[i] satiri zaten okunmus; ikinci ReadRow yok.
      if maskOk and (Length(newMask) > 0) then
      begin
        if i < Length(nulls) then
          updOk := UpdateRowInPlace(t.Name, pks[i], newVals, oldVals, newMask, nulls[i])
        else
          updOk := UpdateRowInPlace(t.Name, pks[i], newVals, oldVals, newMask, nil);
      end
      else
        updOk := UpdateRowInPlace(t.Name, pks[i], newVals, oldVals);
      if updOk then Inc(Result);
    end;
    if ownBatch then
    begin
      { Eslesen satir yoksa write-set'i gen artirmadan kapat. }
      if Result > 0 then FKvB.CommitBatch else FKvB.AbortBatch;
      { SKILL22 §2 (P1-A): her iki dalda da islem siniri -> gunluk bosalir. }
      IdxUndoBoundary;
    end;
  except
    { AbortBatch ikinci bir istisna firlatirsa asil hatayi maskelemesin. }
    if ownBatch then
      try AbortBatch; except end;
    raise;
  end;
end;

function TVTableDb.DataKeyCount: Integer;
var
  dummy: TBytes;
begin
  Result := FKvB.Count;
  if FKvB.Get(VDB_SCHEMA_KEY, dummy) then Dec(Result);
end;





{ F-33: VIEW DML }
procedure TVTableDb.CreateView(const ViewName: string; const SelectStmt: Pointer;
  const SelectText: string; const IfNotExists: Boolean);
var
  v: TTableDef;
begin
  if FTables.ContainsKey(VDbNorm(ViewName)) then
  begin
    if IfNotExists then Exit
    else raise EVDbException.Create(ecTableExists, 'view zaten var: ' + ViewName);
  end;
  v.Name := VDbNorm(ViewName);
  v.TableId := 0;
  v.Cols := [];
  v.PkIndex := -1;
  v.AutoInc := 0;
  v.Idx := [];
  v.Fks := [];
  v.Checks := [];
  v.IsView := True;
  v.SelectStmt := SelectStmt;
  v.SelectText := SelectText;
  FTables.Add(VDbNorm(ViewName), v);
  MarkSchema;
end;

procedure TVTableDb.DropView(const ViewName: string; const IfExists: Boolean);
var
  v: TTableDef;
begin
  if not FTables.TryGetValue(VDbNorm(ViewName), v) then
  begin
    if IfExists then Exit
    else raise EVDbException.Create(ecTableNotFound, 'view yok: ' + ViewName);
  end;
  if not v.IsView then
    raise EVDbException.Create(ecTableNotFound, 'view yok: ' + ViewName);
  // DIKKAT (F-33): IntentDrop OLMAZSA GuardSchemaLoss bu view'u "diskte var
  // ama listede yok" sayar ve TUM sema yazimini reddeder
  // ("diskteki 8 tablodan 2 tanesi listeden kayboldu"). DROP TABLE ve
  // DROP MATERIALIZED VIEW icin de ayni koruma yolu kullaniliyor.
  IntentDrop(VDbNorm(ViewName));
  FTables.Remove(VDbNorm(ViewName));
  MarkSchema;
end;

function TVTableDb.ViewExists(const Name: string): Boolean;
begin
  Result := FTables.ContainsKey(VDbNorm(Name)) and FTables[VDbNorm(Name)].IsView;
end;

{ F-34: MATERIALIZED VIEW }
procedure TVTableDb.CreateMaterializedView(const ViewName: string; const SelectStmt: Pointer;
  const SelectText: string; const IfNotExists: Boolean);
var
  v: TTableDef;
begin
  v := Default(TTableDef); // tum alanlar (ozellikle IsView) tanimli olsun
  if FTables.ContainsKey(VDbNorm(ViewName)) then
  begin
    if IfNotExists then Exit
    else raise EVDbException.Create(ecTableExists, 'materialized view zaten var: ' + ViewName);
  end;
  v.Name := VDbNorm(ViewName);
  // DIKKAT (F-34): TableId 0 OLAMAZ. ScanRows kayitlari tid ile ayirir;
  // 0 verilirse MV'ler birbirinin satirlarini gorur ve hash denetimi
  // "HASH CARPISMASI" ile patlar (iki MV ayni @mv0 anahtarini paylasir).
  // v3.11: $FFFF satir govdesi ISARETIDIR (bkz. EncodeRow) ve tablo
  // kimligi olamaz; Inc'ten SONRA atanacak deger <= $FFFE olmali.
  if FNextId >= $FFFE then
    raise EVDbException.Create(ecLimit, 'tablo limit (65534)');
  Inc(FNextId);
  v.TableId := Word(FNextId);
  v.Cols := [];
  // F-34: MV satirlari dizin (0..N-1) ile adreslenir; PK YOK.
  v.PkIndex := -1;
  v.AutoInc := 0;
  v.Idx := [];
  v.Fks := [];
  v.Checks := [];
  v.IsMaterializedView := True;
  v.SelectStmt := SelectStmt;
  v.SelectText := SelectText;
  FTables.Add(VDbNorm(ViewName), v);
  MarkSchema;
end;

procedure TVTableDb.DropMaterializedView(const ViewName: string; const IfExists: Boolean);
var
  v: TTableDef;
  i: Integer;
  keys: TQWordArray;
  raw: TValArray;
  tid: Word;
  vals: TStrArray;
  pk: string;
begin
  if not FTables.TryGetValue(VDbNorm(ViewName), v) then
  begin
    if IfExists then Exit
    else raise EVDbException.Create(ecTableNotFound, 'materialized view yok: ' + ViewName);
  end;
  if not v.IsMaterializedView then
    raise EVDbException.Create(ecTableNotFound, 'materialized view yok: ' + ViewName);
  // DIKKAT: IntentDrop OLMAZSA GuardSchemaLoss bu view'u diskte var ama
  // listede yok sayip "sema bozuldu" hatasÄ± verir ve TUM sema yazÄ±mÄ±
  // reddeder (DROP TABLE ile aynÄ± koruma yolu).
  IntentDrop(VDbNorm(ViewName));
  // R2-D-YENI-2: sayac yerine tarama (bkz. ClearMaterializedView).
  FKvB.ScanAll(keys, raw, v.TableId);
  for i := 0 to High(keys) do
  begin
    if keys[i] = VDB_SCHEMA_KEY then Continue;
    if DecodeRow(raw[i], tid, pk, vals) and (tid = v.TableId) then
      IdxDelRow(v, vals, pk, -1);
    FKvB.Delete(keys[i]);
  end;
  FTables.Remove(VDbNorm(ViewName));
  FAutoInc.Remove(v.TableId);
  if FBatchAutoIncValid and (FBatchAutoIncTid = v.TableId) then
    FBatchAutoIncValid := False;
  MarkSchema;
end;

function TVTableDb.MaterializedViewExists(const Name: string): Boolean;
begin
  Result := FTables.ContainsKey(VDbNorm(Name)) and FTables[VDbNorm(Name)].IsMaterializedView;
end;

// F-34 yardimcilari: SELECT sonucunu MV tablosuna yazar.
procedure TVTableDb.AddMaterializedViewColumn(const ViewName, ColName: string);
// Sonuc kolonlarini semaya ekler. Ayni ad iki kez eklenmez.
var
  v: TTableDef;
  nm: string;
  k, d: Integer;
begin
  if not FTables.TryGetValue(VDbNorm(ViewName), v) then Exit;
  nm := VDbNorm(ColName);
  for k := 0 to High(v.Cols) do
    if VDbNorm(v.Cols[k].Name) = nm then Exit;
  SetLength(v.Cols, Length(v.Cols) + 1);
  d := High(v.Cols);
  v.Cols[d].Name := nm;
  v.Cols[d].Ctype := VCT_STR;
  v.Cols[d].NotNull := False;
  v.Cols[d].HasDef := False;
  v.Cols[d].Def := '';
  v.Cols[d].Unique := False;
  FTables.AddOrSetValue(VDbNorm(ViewName), v);
  MarkSchema;
end;

function TVTableDb.MaterializedViewColCount(const ViewName: string): Integer;
var
  v: TTableDef;
begin
  if FTables.TryGetValue(VDbNorm(ViewName), v) then
    Result := Length(v.Cols)
  else
    Result := 0;
end;

procedure TVTableDb.InsertMaterializedViewRow(const ViewName: string;
  const StrVals: TStrArray);
// Bir sonuc satirini yazar. Satir indeksi = mevcut satir sayisi; PK yok
// oldugu icin benzersizlik zorunlulugu uygulanmaz.
var
  v: TTableDef;
  pk: string;
  n, d: Integer;
  ai: Int64;
begin
  if not FTables.TryGetValue(VDbNorm(ViewName), v) then Exit;
  // DIKKAT: EncodeRow T.Cols sayisina gore serer. Sema henuz kurulmadiysa
  // (Cols bos) degerler sessizce KAYBOLUR ve sonraki satirlarla hash
  // carpismasi olur. Sema yoksa once kur.
  n := Length(StrVals);
  while Length(v.Cols) < n do
  begin
    SetLength(v.Cols, Length(v.Cols) + 1);
    d := High(v.Cols);
    v.Cols[d].Name := 'c' + IntToStr(d + 1);
    v.Cols[d].Ctype := VCT_STR;
    v.Cols[d].NotNull := False;
    v.Cols[d].HasDef := False;
    v.Cols[d].Def := '';
    v.Cols[d].Unique := False;
  end;
  // R2-D-YENI-2: sayac yalnizca kayit alanindan (v.AutoInc) okunmaz;
  // sozluk ve batch onbellegi de dahil max alinir. Aksi halde ayni oturumda
  // kayit alani bayat kalirsa var olan @mv anahtari EZILIR.
  ai := AutoIncPersistOf(v);
  pk := '@mv' + IntToStr(ai);
  v.AutoInc := ai + 1;
  BumpAutoInc(v, ai + 1);
  // AutoInc ONCE yazilir: PutRow asagida yeni kopyayi alip EncodeRow eder.
  FTables.AddOrSetValue(VDbNorm(ViewName), v);
  PutRow(FTables[VDbNorm(ViewName)], pk, StrVals);
end;

procedure TVTableDb.ClearMaterializedView(const ViewName: string);
// REFRESH/CREATE oncesi: eski satirlari KV'den GERCEKTEN sil.
// DIKKAT: sadece IdxDelRow cagirmak yeterli DEGIL - KV kaydi kalir ve
// "kayit cozulemedi (tablo=..., anahtar=...)" hatasi verir.
//
// R2-D-YENI-2: satirlar v.AutoInc sayacina GORE DEGIL, KV'de TableId ile
// TARANARAK silinir. Sayac oturumlar arasi guvenilir degildir (kalici
// yazilmazsa yeniden acilista 0 olur): o zaman eski satirlar silinmez,
// yeni satirlar @mv0'dan baslayip eskilerin UZERINE yazar ve MV'de eski
// + yeni karisik satirlar kalir (sessiz yanlis sorgu sonucu).
var
  v: TTableDef;
  keys: TQWordArray;
  raw: TValArray;
  i: Integer;
  tid: Word;
  vals: TStrArray;
  pk: string;
begin
  if not FTables.TryGetValue(VDbNorm(ViewName), v) then Exit;
  FKvB.ScanAll(keys, raw, v.TableId);
  for i := 0 to High(keys) do
  begin
    if keys[i] = VDB_SCHEMA_KEY then Continue;
    if not DecodeRow(raw[i], tid, pk, vals) then Continue;
    if tid <> v.TableId then Continue;
    IdxDelRow(v, vals, pk, -1);
    FKvB.Delete(keys[i]);
  end;
  v.AutoInc := 0;
  FAutoInc.Remove(v.TableId);
  if FBatchAutoIncValid and (FBatchAutoIncTid = v.TableId) then
    FBatchAutoIncValid := False;
  FTables.AddOrSetValue(VDbNorm(ViewName), v);
  MarkSchema;
end;

procedure TVTableDb.ResetMaterializedView(const ViewName: string);
// REFRESH: satirlari + kolon semasini TEK AddOrSetValue ile sifirla.
// DIKKAT: ClearMaterializedView + ayri SetLength iki ayri yazma demektir;
// araya GetTable/LoadSchema girerse eski sema geri gelir.
//
// R2-D-YENI-2: ClearMaterializedView ile ayni gerekce - satirlar SAYACTAN
// bagimsiz taranarak silinir. Yalnizca FKvB.Delete cagrilir (bu yol eski
// davranisti); IdxDelRow gerekmez cunku MV'lerin dizini yoktur, ancak
// kalinti kalmasin diye yine de denenir.
var
  v: TTableDef;
  keys: TQWordArray;
  raw: TValArray;
  i: Integer;
  tid: Word;
  vals: TStrArray;
  pk: string;
begin
  if not FTables.TryGetValue(VDbNorm(ViewName), v) then Exit;
  FKvB.ScanAll(keys, raw, v.TableId);
  for i := 0 to High(keys) do
  begin
    if keys[i] = VDB_SCHEMA_KEY then Continue;
    if DecodeRow(raw[i], tid, pk, vals) and (tid = v.TableId) then
      IdxDelRow(v, vals, pk, -1);
    FKvB.Delete(keys[i]);
  end;
  v.AutoInc := 0;
  FAutoInc.Remove(v.TableId);
  if FBatchAutoIncValid and (FBatchAutoIncTid = v.TableId) then
    FBatchAutoIncValid := False;
  SetLength(v.Cols, 0);
  FTables.AddOrSetValue(VDbNorm(ViewName), v);
  MarkSchema;
end;

function TVTableDb.GetMaterializedViewSelect(const ViewName: string): Pointer;
var
  v: TTableDef;
begin
  if FTables.TryGetValue(VDbNorm(ViewName), v) then
    Result := v.SelectStmt
  else
    Result := nil;
end;

function TVTableDb.GetMaterializedViewSelectText(const ViewName: string): string;
var
  v: TTableDef;
begin
  if FTables.TryGetValue(VDbNorm(ViewName), v) then
    Result := v.SelectText
  else
    Result := '';
end;

function TVTableDb.ScanMaterializedView(const ViewName: string;
  out Pks: TStrArray; out Rows: TStrMatrix): Integer;
// MV satirlarini DOGRudan okur (ScanRows yerine). ScanRows tum tabloyu
// tarayip tid ile ayirir; MV'de tarama gereksiz ve yavas.
var
  v: TTableDef;
  i, n: Integer;
  vals: TStrArray;
  pk: string;
begin
  // KR-2: on-tahsis (AutoInc ust sinir), sonunda budama.
  if not FTables.TryGetValue(VDbNorm(ViewName), v) then
  begin SetLength(Pks, 0); SetLength(Rows, 0); Exit(0); end;
  SetLength(Pks, v.AutoInc); SetLength(Rows, v.AutoInc); n := 0;
  for i := 0 to v.AutoInc - 1 do
  begin
    pk := '@mv' + IntToStr(i);
    if not ReadRow(VDbNorm(ViewName), pk, vals) then Continue;
    Pks[n] := pk; Rows[n] := vals; Inc(n);
  end;
  SetLength(Pks, n); SetLength(Rows, n);
  Result := n;
end;

function TVTableDb.TryGetTableDef(const Name: string; out Td: TTableDef): Boolean;
begin
  Result := FTables.TryGetValue(VDbNorm(Name), Td);
end;

procedure TVTableDb.RefreshMaterializedView(const ViewName: string; const Concurrently: Boolean);
var
  v: TTableDef;
begin
  if not FTables.TryGetValue(VDbNorm(ViewName), v) then
    raise EVDbException.Create(ecTableNotFound, 'materialized view yok: ' + ViewName);
  if not v.IsMaterializedView then
    raise EVDbException.Create(ecTableNotFound, 'materialized view yok: ' + ViewName);
  MarkSchema;
end;

// F-35: STORED PROCEDURE (katalog API'si; govde CALISTIRMAZ)
{ Bu metod yalniz katalog sorgusu/API uyumu icindir: prosedur govdesini
  calistirmaz. Govde yurutme SQL yurutucusunde (TVSql.Exec -> CALL) olur;
  buradan sessizce bos sonuc donmek "basarili calisti" yanilsamasi
  uretiyordu (V3 sertlestirme: sessiz yanlis sonuc yasak). }
procedure TVTableDb.CallProcedure(const ProcName: string; const Args: TStrArray;
  out Results: TStrArray);
begin
  SetLength(Results, 0);
  if not ProcedureExists(ProcName) then
    raise EVDbException.Create(ecTableNotFound, 'prosedur yok: ' + ProcName);
  raise EVDbException.Create(ecUnsupported,
    'prosedur govdesi bu API ile calistirilamaz, SQL yolu kullanin (CALL ' +
    ProcName + '(...))');
end;

// RETURNING support
function TVTableDb.InsertReturning(const Table: string; const ColNames, Values: TStrArray;
  out OutPk: string; out OutVals: TStrArray;
  const Nulls: TNulArr): Boolean;
var
  t: TTableDef;
  vals, dummyVals: TStrArray;
  provided: array of Boolean;
  i, ci: Integer;
  pk: string;
  iv: Int64;
  key: QWord;
  b: TBytes;
  exTid: Word;
  exPk: string;
  exVals: TStrArray;
  // F-49 (2c): cnames sirasindaki maske -> tam satir maskesi
  mask: TNulArr;
  hasMask, anyNull: Boolean;
begin
  Result := False;
  OutPk := '';
  OutVals := nil;
  hasMask := (Nulls <> nil) and (Length(Nulls) > 0);
  anyNull := False;
  
  t := GetTable(Table);
  if Length(ColNames) <> Length(Values) then
    raise EVDbException.CreateFmt(ecInvalidArgument, '%s: sutun sayisi (%d) deger sayisiyla (%d) esit degil',
      [Table, Length(ColNames), Length(Values)]);
  
  SetLength(vals, Length(t.Cols));
  SetLength(provided, Length(t.Cols));
  for i := 0 to High(vals) do begin vals[i] := ''; provided[i] := False; end;
  if hasMask then
  begin
    SetLength(mask, Length(t.Cols));
    for i := 0 to High(mask) do mask[i] := True;   // verilmemis = NULL
  end;
  
  for i := 0 to High(ColNames) do
  begin
    ci := FindCol(t, ColNames[i]);
    if ci < 0 then raise EVDbException.Create(ecColumnNotFound, 'kolon yok: ' + ColNames[i]);
    if provided[ci] then
      raise EVDbException.Create(ecColumnExists, 'kolon iki kez verildi: ' + ColNames[i]);
    vals[ci] := Values[i];
    provided[ci] := True;
    if hasMask then mask[ci] := (i < Length(Nulls)) and Nulls[i];
  end;
  
  // verilmemis kolonlara DEFAULT
  for i := 0 to High(vals) do
    if not provided[i] and t.Cols[i].HasDef then
    begin
      vals[i] := t.Cols[i].Def;
      if hasMask then mask[i] := False;   // DEFAULT bir degerdir
    end;
  // M10: IDENTITY + GENERATED kolonlari hesapla.
  ApplyIdentity(t, vals);
  VDbApplyGenerated(t, vals);
  if hasMask then
    for i := 0 to High(mask) do
      if (t.Cols[i].Identity <> 0) or t.Cols[i].Generated then
        mask[i] := False;

  // PK belirleme
  if t.PkIndex < 0 then
  begin
    // P-17a: bkz. Insert — sema kaydi yerine ayri sayac sozlugü.
    iv := VDbNextCounter(AutoIncOf(t), 'AutoInc', t.Name);
    pk := '@' + IntToStr(iv);
    BumpAutoInc(t, iv);
  end
  else
  begin
    if hasMask then mask[t.PkIndex] := False;   // PK NULL olamaz
    pk := vals[t.PkIndex];
    if t.Cols[t.PkIndex].Ctype = VCT_INT then
    begin
      if pk = '' then
      begin
        iv := VDbNextCounter(AutoIncOf(t), 'AutoInc', t.Name);
        if ReadRow(t.Name, IntToStr(iv), dummyVals) then
          iv := VDbNextCounter(MaxPkInt(t), 'MaxPkInt', t.Name);
        vals[t.PkIndex] := IntToStr(iv);
        pk := vals[t.PkIndex];
        BumpAutoInc(t, iv);
      end
      else if VDbParseInt(pk, iv) and (iv > AutoIncOf(t)) then
        BumpAutoInc(t, iv);
    end;
    if pk = '' then raise EVDbException.Create(ecInvalidName, 'PK bos olamaz');
  end;
  
  CheckConstraints(t, vals, '');
  if t.PkIndex >= 0 then pk := vals[t.PkIndex];
  if not VDbCheckOK(vals, t.Checks) then
    raise EVDbException.Create(ecCheckViolation, 'CHECK ihlali: ' + t.Name);
  if hasMask then
  begin
    CheckFkEx(t, vals, mask);
    for i := 0 to High(mask) do
      if mask[i] then begin anyNull := True; Break; end;
  end
  else
    CheckFk(t, vals);
  
  key := VDbHashKey(t.Name, pk);
  if FKvB.Get(key, b) then
  begin
    if DecodeRow(b, exTid, exPk, exVals) and (exTid = t.TableId) and (exPk = pk) then
      raise EVDbException.Create(ecDuplicatePrimaryKey, 'duplicate PK: ' + pk)
    else
      raise EVDbException.CreateFmt(ecHashCollision, 'VDb: hash carpismasi (%s, %s)', [t.Name, pk]);
  end;
  
  if hasMask then b := EncodeRowEx(t.TableId, pk, t, vals, mask)
  else b := EncodeRow(t.TableId, pk, t, vals);
  FKvB.Put(key, b);
  IdxAddRow(t, vals, pk, -1);
  if anyNull then NoteTableNulls(t.Name);
  
  // RETURNING icin donus degerleri
  OutPk := pk;
  OutVals := vals;
  Result := True;
end;

function TVTableDb.FindConflictPk(const T: TTableDef; const Vals: TStrArray;
  const Target: TStrArray; out FoundPk: string): Boolean;
{ ON CONFLICT(<hedef>) hedefi bir UNIQUE indeks/kolon kumesidir. Catisan
  satirin PK'si dondurulur. Indeks varsa aralik aramasi, yoksa tam tarama. }
var
  icols: TIntArray;
  ikey: string;
  i, k, lo, hi: Integer;
  e: TIdxEntries;
  pks: TStrArray;
  rows: TStrMatrix;
  tmp: TStrArray;
begin
  Result := False;
  FoundPk := '';
  if Length(Target) = 0 then Exit;
  SetLength(icols, Length(Target));
  for i := 0 to High(Target) do
  begin
    icols[i] := FindCol(T, Target[i]);
    if icols[i] < 0 then
      raise EVDbException.Create(ecColumnNotFound,
        'ON CONFLICT hedefi kolon yok: ' + Target[i]);
  end;
  ikey := VDbIdxJoin(Vals, icols);
  if ikey = '' then Exit;            // NULL hedef catismaz
  { PK hedefi T.Idx listesinde yoktur (lazy PK indeksi) ve TryGetMemIndex
    False doner; eski kod bu yuzden her ON CONFLICT(<pk>) icin tam tablo
    taramasi yapiyordu (100k satirda 200 upsert ~19 s). PK tek kolonsa
    dogrudan O(1) satir okumasi yeterlidir. }
  if (Length(icols) = 1) and (T.PkIndex >= 0) and
     (icols[0] = T.PkIndex) then
  begin
    if ReadRow(T.Name, Vals[icols[0]], tmp) then
    begin
      if T.PkIndex <= High(tmp) then FoundPk := tmp[T.PkIndex]
      else FoundPk := Vals[icols[0]];
      Result := True;
    end;
    Exit;
  end;
  if (Length(icols) = 1) and TryGetMemIndex(T.TableId, icols[0], e) then
  begin
    lo := 0; hi := 0;
    if VDbIdxRange(e, T.Cols[icols[0]].Ctype, '=', Vals[icols[0]], lo, hi) then
      for k := lo to hi - 1 do
      begin
        FoundPk := e[k].Pk;
        Result := True;
        Exit;
      end;
    Exit;
  end;
  ScanRows(T.Name, pks, rows);
  for k := 0 to High(pks) do
    if VDbIdxJoin(rows[k], icols) = ikey then
    begin
      FoundPk := pks[k];
      Result := True;
      Exit;
    end;
end;

function TVTableDb.UpsertRowReturning(const Table: string; const ColNames, Values: TStrArray;
  const OnConflictAction: TOnConflictAction;
  const OnConflictTarget: TStrArray;
  const SetValues: TSetValuePairs;
  out OutPk: string; out OutVals: TStrArray;
  ANotify: TUpsertNotify; const Nulls: TNulArr): Boolean;
var
  t: TTableDef;
  vals, existingVals, dummyVals: TStrArray;
  mask, exMask, dummyMask: TNulArr;
  provided: array of Boolean;
  i, ci, ciTarget: Integer;
  pk: string;
  iv: Int64;
  key: QWord;
  b: TBytes;
  exTid: Word;
  exPk: string;
  exVals: TStrArray;
  conflict: Boolean;
  doUpdate: Boolean;
  cfPk: string;
  excl: string;
  hasMask, anyNull, exMaskOk: Boolean;
begin
  Result := False;
  OutPk := '';
  OutVals := nil;
  
  t := GetTable(Table);
  if Length(ColNames) <> Length(Values) then
    raise EVDbException.CreateFmt(ecInvalidArgument, '%s: sutun sayisi (%d) deger sayisiyla (%d) esit degil',
      [Table, Length(ColNames), Length(Values)]);
  
  SetLength(vals, Length(t.Cols));
  SetLength(provided, Length(t.Cols));
  for i := 0 to High(vals) do begin vals[i] := ''; provided[i] := False; end;

  // F-49 (2c): maske verilmemis kolonlar NULL'dur; verilen kolonlar
  // maskeyi AYNEN devralir ('' gercek bos metin olabilir).
  hasMask := (Nulls <> nil) and (Length(Nulls) > 0);
  if hasMask then
  begin
    SetLength(mask, Length(t.Cols));
    for i := 0 to High(mask) do mask[i] := True;
  end;
  
  for i := 0 to High(ColNames) do
  begin
    ci := FindCol(t, ColNames[i]);
    if ci < 0 then raise EVDbException.Create(ecColumnNotFound, 'kolon yok: ' + ColNames[i]);
    if provided[ci] then
      raise EVDbException.Create(ecColumnExists, 'kolon iki kez verildi: ' + ColNames[i]);
    vals[ci] := Values[i];
    if hasMask then mask[ci] := (i < Length(Nulls)) and Nulls[i];
    provided[ci] := True;
  end;
  
  // verilmemis kolonlara DEFAULT
  for i := 0 to High(vals) do
    if not provided[i] and t.Cols[i].HasDef then
    begin
      vals[i] := t.Cols[i].Def;
      if hasMask then mask[i] := False;   // DEFAULT gercek degerdir
    end;
  // M10: IDENTITY + GENERATED kolonlari hesapla.
  ApplyIdentity(t, vals);
  VDbApplyGenerated(t, vals);
  if hasMask then
    for i := 0 to High(mask) do
      if (t.Cols[i].Identity <> 0) or t.Cols[i].Generated then
        mask[i] := False;

  // PK belirleme
  if t.PkIndex < 0 then
  begin
    // P-17a: bkz. Insert — sema kaydi yerine ayri sayac sozlugü.
    iv := VDbNextCounter(AutoIncOf(t), 'AutoInc', t.Name);
    pk := '@' + IntToStr(iv);
    BumpAutoInc(t, iv);
  end
  else
  begin
    if hasMask then mask[t.PkIndex] := False;   // PK NULL olamaz
    pk := vals[t.PkIndex];
    if t.Cols[t.PkIndex].Ctype = VCT_INT then
    begin
      if pk = '' then
      begin
        iv := VDbNextCounter(AutoIncOf(t), 'AutoInc', t.Name);
        if ReadRow(t.Name, IntToStr(iv), dummyVals) then
          iv := VDbNextCounter(MaxPkInt(t), 'MaxPkInt', t.Name);
        vals[t.PkIndex] := IntToStr(iv);
        pk := vals[t.PkIndex];
        BumpAutoInc(t, iv);
      end
      else if VDbParseInt(pk, iv) and (iv > AutoIncOf(t)) then
        BumpAutoInc(t, iv);
    end;
    if pk = '' then raise EVDbException.Create(ecInvalidName, 'PK bos olamaz');
  end;
  
  { Sprint 2.9: ON CONFLICT(<hedef>) hedefi bir UNIQUE kolon/indeks olabilir.
    Catisma ONCE cozulur: aksi halde UNIQUE denetimi daha satir yazilmadan
    hata firlatir ve DO UPDATE hic calismazdi. Catisan satirin PK'si
    `ExcludePk` olarak verilir; boylece satirin KENDI degeri ihlal sayilmaz
    (klasik upsert semantigi). }
  excl := '';
  if (Length(OnConflictTarget) > 0) and (OnConflictAction <> ocaNone) then
    if FindConflictPk(t, vals, OnConflictTarget, cfPk) then
    begin
      excl := cfPk;
      pk := cfPk;
      if t.PkIndex >= 0 then vals[t.PkIndex] := pk;
    end;

  CheckConstraints(t, vals, excl);
  if t.PkIndex >= 0 then pk := vals[t.PkIndex];
  if not VDbCheckOK(vals, t.Checks) then
    raise EVDbException.Create(ecCheckViolation, 'CHECK ihlali: ' + t.Name);
  if hasMask then
  begin
    CheckFkEx(t, vals, mask);
    anyNull := False;
    for i := 0 to High(mask) do
      if mask[i] then begin anyNull := True; Break; end;
  end
  else
    CheckFk(t, vals);
  
  key := VDbHashKey(t.Name, pk);
  // P-17c: conflict YOKKEN deger ayirmaya gerek yok; Once saf arama.
  conflict := FKvB.Exists(key) and FKvB.Get(key, b);
  
  if conflict then
  begin
    exMaskOk := False;
    SetLength(exMask, 0);
    if not DecodeRowEx(b, exTid, exPk, existingVals, exMask) then
      raise EVDbException.CreateFmt(ecHashCollision, 'VDb: hash carpismasi (%s, %s)', [t.Name, pk]);
    if (exTid <> t.TableId) or (exPk <> pk) then
      raise EVDbException.CreateFmt(ecHashCollision, 'VDb: hash carpismasi (%s, %s)', [t.Name, pk]);
    exMaskOk := Length(exMask) = Length(t.Cols);
    begin
      // PK conflict bulundu
      case OnConflictAction of
        ocaDoNothing:
        begin
          // DO NOTHING - islem basarili sayilir ama hicbir sey degistirmez
          OutPk := pk;
          OutVals := existingVals;
          Result := True;
          Exit;
        end;
        ocaDoUpdate:
        begin
          doUpdate := True;
        end;
        else
        begin
          // ocaNone - hata firlat
          raise EVDbException.Create(ecDuplicatePrimaryKey, 'duplicate PK: ' + pk);
        end;
      end;
      
      if doUpdate then
      begin
        // R-03: ON CONFLICT DO UPDATE SET
        // DIKKAT: yeni degerler INSERT satiri (vals) uzerinden DEGIL,
        // MEVCUT satir (existingVals) uzerinden kurulur. Aksi halde
        // SET'te belirtilmeyen kolonlar gelen degerlerle ezilirdi.
        SetLength(dummyVals, Length(t.Cols));
        SetLength(dummyMask, Length(t.Cols));
        for i := 0 to High(t.Cols) do
          if i <= High(existingVals) then
          begin
            dummyVals[i] := existingVals[i];
            // F-49 (2c): eski satirin NULL bitleri korunur.
            if exMaskOk then dummyMask[i] := exMask[i] else dummyMask[i] := False;
          end
          else
          begin
            dummyVals[i] := '';
            dummyMask[i] := False;
          end;
        for ci := 0 to High(SetValues) do
        begin
          i := SetValues[ci].ColIdx;
          if (i < 0) or (i > High(dummyVals)) then
            raise EVDbException.Create(ecColumnNotFound,
              'ON CONFLICT DO UPDATE: kolon yok');
          dummyVals[i] := SetValues[ci].Value;
          dummyMask[i] := SetValues[ci].IsNull;
        end;
        // PK degistirilemez
        if t.PkIndex >= 0 then
        begin
          dummyVals[t.PkIndex] := pk;
          dummyMask[t.PkIndex] := False;
        end;
        vals := dummyVals;
        // M10: IDENTITY degeri ON CONFLICT DO UPDATE ile degistirilemez.
        VDbCheckIdentityUnchanged(t, existingVals, vals);

        { Sprint A (3.3): catisma VARSA bu bir UPDATE'tir. Yazimdan ONCE
          UPDATE yetkisi + UPDATE RLS (USING eski satir, WITH CHECK yeni
          satir) + BEFORE UPDATE ROW tetikleyicileri uygulanir. Hata
          durumunda satir HENUZ degismemistir. }
        if Assigned(ANotify) then
        begin
          ANotify(uupBeforeUpdate, existingVals, vals);
          // BEFORE UPDATE tetikleyicisi PK'yi degistiremez.
          if t.PkIndex >= 0 then vals[t.PkIndex] := pk;
        end;

        // Eski satir indekslerinden sil
        IdxDelRow(t, existingVals, pk, -1);

        CheckConstraints(t, vals, pk);
        if not VDbCheckOK(vals, t.Checks) then
          raise EVDbException.Create(ecCheckViolation, 'CHECK ihlali: ' + t.Name);
        CheckFkEx(t, vals, dummyMask);
        anyNull := False;
        for i := 0 to High(dummyMask) do
          if dummyMask[i] then begin anyNull := True; Break; end;

        // Yeni satir yaz
        b := EncodeRowEx(t.TableId, pk, t, vals, dummyMask);
        FKvB.Put(key, b);
        IdxAddRow(t, vals, pk, -1);
        if anyNull then NoteTableNulls(t.Name);

        { Sprint A (3.3): yazim tamamlandi; AFTER UPDATE ROW tetikleyicileri. }
        if Assigned(ANotify) then
          ANotify(uupAfterUpdate, existingVals, vals);

        OutPk := pk;
        OutVals := vals;
        Result := True;
        Exit;
      end;
    end;
  end
  else
  begin
    // Conflict yok - normal insert
    { Sprint A (3.3): catisma YOKSA INSERT WITH CHECK burada uygulanir;
      cagiranin on-kontrolu upsert yolunda kaldirildi (DO UPDATE ile
      karisiyordu). }
    if Assigned(ANotify) then
      ANotify(uupInsertCheck, nil, vals);
    if hasMask then
    begin
      b := EncodeRowEx(t.TableId, pk, t, vals, mask);
      if anyNull then NoteTableNulls(t.Name);
    end
    else
      b := EncodeRow(t.TableId, pk, t, vals);
    FKvB.Put(key, b);
    IdxAddRow(t, vals, pk, -1);
    
    OutPk := pk;
    OutVals := vals;
    Result := True;
  end;
end;

// F-35: User-defined function / procedure catalog (UYGULANMIS)
//
// Bu katman tanimi (parametreler, govde AST'si) TUTAR ve "var/yok"
// bilgisini verir; govde YURUTMEsi VDbExecutor'dadir (RunProcBody,
// CallUserFunction, CallUserProcedure). Bilinmeyen ad sessizce bos sonuc
// DONMEZ: hata verir.
//
// BILINEN SINIR (V3): tanimlar yalniz BELLEKTEDIR; katalog dosyasina
// yazilmaz, yeniden acilista kaybolur. Ayrinti:
// docs/engineering/SQL_STUB_SURFACE.md.
function TVTableDb.FunctionExists(const FuncName: string): Boolean;
begin
  Result := FFunctions.ContainsKey(VDbNorm(FuncName));
end;

function TVTableDb.ProcedureExists(const ProcName: string): Boolean;
begin
  Result := FProcedures.ContainsKey(VDbNorm(ProcName));
end;

procedure TVTableDb.CreateFunction(const FuncName: string;
  const Params: array of TFunctionParameter; const ReturnType: string;
  const Language, Body: string; const IfNotExists: Boolean);
var
  fd: TFunctionDef;
  i: Integer;
begin
  if FunctionExists(FuncName) then
  begin
    if IfNotExists then Exit
    else raise EVDbException.Create(ecTableExists, 'fonksiyon zaten var: ' + FuncName);
  end;
  fd.Name := VDbNorm(FuncName);
  SetLength(fd.Parameters, Length(Params));
  for i := 0 to High(Params) do fd.Parameters[i] := Params[i];
  fd.ReturnType := ReturnType;
  fd.Language := Language;
  fd.Body := nil;
  fd.IsFunction := True;
  FFunctions.AddOrSetValue(fd.Name, fd);
end;

procedure TVTableDb.DropFunction(const FuncName: string; const IfExists: Boolean);
var
  fd: TFunctionDef;
  i: Integer;
begin
  if not FunctionExists(FuncName) then
  begin
    if IfExists then Exit
    else raise EVDbException.Create(ecTableNotFound, 'fonksiyon yok: ' + FuncName);
  end;
  // Govde AST'si katalogun SAHIPLENIMINDEDIR; burada serbest birakilir.
  // Eksik Free = bellek sizintisi.
  if FFunctions.TryGetValue(VDbNorm(FuncName), fd) then
  begin
    fd.Body.Free;
    { B-8: varsayilan arguman ifadeleri de katalogun sahipligindedir. }
    for i := 0 to High(fd.Parameters) do
      fd.Parameters[i].DefaultExpr.Free;
  end;
  FFunctions.Remove(VDbNorm(FuncName));
end;

function TVTableDb.GetFunctionDef(const Name: string; out Def: TFunctionDef): Boolean;
begin
  Result := FFunctions.TryGetValue(VDbNorm(Name), Def);
end;

function TVTableDb.GetProcedureDef(const Name: string; out Def: TFunctionDef): Boolean;
begin
  Result := FProcedures.TryGetValue(VDbNorm(Name), Def);
end;

procedure TVTableDb.SetFunctionBody(const Name: string; ABody: TObject);
var fd: TFunctionDef;
begin
  if not FFunctions.TryGetValue(VDbNorm(Name), fd) then Exit;
  fd.Body.Free;          // eski govdeyi serbest birak
  fd.Body := ABody;      // yeni govdeyi SAHPLEN (sahiplik devri)
  FFunctions.AddOrSetValue(VDbNorm(Name), fd);
end;

procedure TVTableDb.SetProcedureBody(const Name: string; ABody: TObject);
var fd: TFunctionDef;
begin
  if not FProcedures.TryGetValue(VDbNorm(Name), fd) then Exit;
  fd.Body.Free;
  fd.Body := ABody;
  FProcedures.AddOrSetValue(VDbNorm(Name), fd);
end;

procedure TVTableDb.CreateProcedure(const ProcName: string;
  const Params: array of TFunctionParameter; const Language,
  Body: string; const IfNotExists: Boolean);
var
  fd: TFunctionDef;
  i: Integer;
begin
  if ProcedureExists(ProcName) then
  begin
    if IfNotExists then Exit
    else raise EVDbException.Create(ecTableExists, 'prosedur zaten var: ' + ProcName);
  end;
  fd.Name := VDbNorm(ProcName);
  SetLength(fd.Parameters, Length(Params));
  for i := 0 to High(Params) do fd.Parameters[i] := Params[i];
  fd.ReturnType := '';
  fd.Language := Language;
  fd.Body := nil;
  fd.IsFunction := False;
  FProcedures.AddOrSetValue(fd.Name, fd);
end;

procedure TVTableDb.DropProcedure(const ProcName: string; const IfExists: Boolean);
var
  fd: TFunctionDef;
  i: Integer;
begin
  if not ProcedureExists(ProcName) then
  begin
    if IfExists then Exit
    else raise EVDbException.Create(ecTableNotFound, 'prosedur yok: ' + ProcName);
  end;
  if FProcedures.TryGetValue(VDbNorm(ProcName), fd) then
  begin
    fd.Body.Free;
    { B-8: bkz. DropFunction. }
    for i := 0 to High(fd.Parameters) do
      fd.Parameters[i].DefaultExpr.Free;
  end;
  FProcedures.Remove(VDbNorm(ProcName));
end;

{ ================= F-36 TRIGGER KATALOGU ================= }

procedure TVTableDb.FreeAllTriggers;
// Katalogdaki TUM tetikleyicilerin govde/WHEN AST'lerini serbest birakir.
begin
  ClearTriggers;
end;

procedure TVTableDb.DropTriggersOfTable(const TableName: string);
// Verilen tabloya bagli tum tetikleyicileri kaldirir. Bos ad verilirse
// TUM katalog temizlenir.
var
  k: string;
  td: TTriggerDef;
  drop: TStrArray;
  i: Integer;
begin
  if FTriggers = nil then Exit;
  SetLength(drop, 0);
  for k in FTriggers.Keys do
  begin
    if not FTriggers.TryGetValue(k, td) then Continue;
    if (TableName = '') or (td.TableName = VDbNorm(TableName)) then
    begin
      SetLength(drop, Length(drop) + 1);
      drop[High(drop)] := k;
    end;
  end;
  // Katalog YAZILIRKEN anahtarlari silmek guvenli degildir; once adlar
  // toplanir, sonra silinir.
  for i := 0 to High(drop) do
  begin
    if FTriggers.TryGetValue(drop[i], td) then
    begin
      td.Body.Free;
      td.WhenCondition.Free;
    end;
    FTriggers.Remove(drop[i]);
  end;
end;

procedure TVTableDb.ClearTriggers;
var td: TTriggerDef;
begin
  if FTriggers = nil then Exit;
  for td in FTriggers.Values do
  begin
    td.Body.Free;
    td.WhenCondition.Free;
  end;
  FTriggers.Clear;
end;

procedure TVTableDb.CreateTrigger(const TrgName, TableName: string;
  const Events: array of Byte; Timing, ForEach: Byte;
  const IfNotExists: Boolean);
var
  td: TTriggerDef;
  i: Integer;
begin
  if TriggerExists(TrgName) then
  begin
    if IfNotExists then Exit
    else raise EVDbException.Create(ecTableExists,
      'tetikleyici zaten var: ' + TrgName);
  end;
  td.Name := VDbNorm(TrgName);
  td.TableName := VDbNorm(TableName);
  td.Timing := Timing;
  td.ForEach := ForEach;
  SetLength(td.Events, Length(Events));
  for i := 0 to High(Events) do td.Events[i] := Events[i];
  td.WhenCondition := nil;
  td.Body := nil;
  FTriggers.AddOrSetValue(td.Name, td);
end;

procedure TVTableDb.SetTriggerDef(const TrgName: string; const WhenCond,
  Body: TObject);
var td: TTriggerDef;
begin
  if not FTriggers.TryGetValue(VDbNorm(TrgName), td) then Exit;
  // Yeni govde gelmeden_once eskileri serbest birak: ayni adla iki kez
  // CREATE TRIGGER ... OR REPLACE calistirilirsa sizinti olmaz.
  td.Body.Free;
  td.WhenCondition.Free;
  td.WhenCondition := WhenCond;
  td.Body := Body;   // sahiplik kataloga devredildi
  FTriggers.AddOrSetValue(VDbNorm(TrgName), td);
end;

procedure TVTableDb.DropTrigger(const TrgName: string; const IfExists: Boolean);
var td: TTriggerDef;
begin
  if not TriggerExists(TrgName) then
  begin
    if IfExists then Exit
    else raise EVDbException.Create(ecTableNotFound,
      'tetikleyici yok: ' + TrgName);
  end;
  if FTriggers.TryGetValue(VDbNorm(TrgName), td) then
  begin
    td.Body.Free;
    td.WhenCondition.Free;
  end;
  FTriggers.Remove(VDbNorm(TrgName));
end;

function TVTableDb.TriggerExists(const TrgName: string): Boolean;
begin
  Result := (FTriggers <> nil) and FTriggers.ContainsKey(VDbNorm(TrgName));
end;

function TVTableDb.GetTriggerDef(const TrgName: string;
  out Def: TTriggerDef): Boolean;
begin
  Result := (FTriggers <> nil) and FTriggers.TryGetValue(VDbNorm(TrgName), Def);
end;

function TVTableDb.TriggersFor(const TableName: string; Timing,
  Ev: Byte): TStrArray;
{ Ayni tablo + zamanlama + olay icin birden fazla tetikleyici olabilir.
  Sonuc ADI SIRALI dondurulur: tetikleyici calisma sirasi kodun icinde
  yanlislikla dictionary sirasina baglanmasin diye. }
var
  td: TTriggerDef;
  k: string;
  i: Integer;
  found: Boolean;
  normTbl: string;
begin

  if FTriggers = nil then Exit;
  { v4: bos tetikleyici sozlugunde enumerator olusturmayi atla. }
  if FTriggers.Count = 0 then Exit;
  normTbl := VDbNorm(TableName);
  for k in FTriggers.Keys do
  begin
    if not FTriggers.TryGetValue(k, td) then Continue;
    if td.TableName <> normTbl then
      Continue;
    if td.Timing <> Timing then
      Continue;
    found := False;
    for i := 0 to High(td.Events) do
      if td.Events[i] = Ev then found := True;
    if not found then Continue;
    SetLength(Result, Length(Result) + 1);
    Result[High(Result)] := td.Name;
  end;
end;

function TVTableDb.ExecuteFunction(const FuncName: string;
  const Args: TStrArray): string;
begin
  if not FunctionExists(FuncName) then
    raise EVDbException.Create(ecTableNotFound, 'fonksiyon yok: ' + FuncName);
  // Govde yurutme VDbExecutor'dadir; bu katalog API'sinin yurutucuya
  // erisimi yoktur. Anlamsiz deger donmek "sessizce yanlis sonuc"
  // uretirdi, bu yuzden hata verir.
  raise EVDbException.Create(ecUnsupported,
    'fonksiyon govdesi bu API ile calistirilamaz, SQL yolu kullanin (SELECT ' +
    FuncName + '(...))');
end;

function TVTableDb.IsView(const Name: string): Boolean;
var
  td: TTableDef;
begin
  // Tek sorgu: eskiden ContainsKey + indexer = iki hash taramasi ve iki
  // VDbNorm. TryGetValue tek seferde hem varligi hem bayragi getirir.
  Result := FTables.TryGetValue(VDbNorm(Name), td) and td.IsView;
end;

function TVTableDb.ViewSelectText(const ViewName: string): string;
var
  v: TTableDef;
begin
  if FTables.TryGetValue(VDbNorm(ViewName), v) then
    Result := v.SelectText
  else
    Result := '';
end;

{ B-7: threadvar predikat onbellegi surec kapanisinda serbest birakilir.
  Threadvar'lar FPC'de otomatik sonlandirilmaz; bu yuzden 4 girdilik
  onbellekte kalan plan/kolon dizileri siziyordu. Yalnizca cagiran is
  parcaciginin kopyasi temizlenir (kapanista ana is parcacigi). }
procedure VDbPredCacheClear;
var
  i: Integer;
begin
  for i := 0 to VDB_PRED_CACHE_N - 1 do
  begin
    GPredPlanCache[i].Ready := False;
    GPredPlanCache[i].Text := '';
    GPredPlanCache[i].ColNames := nil;
    GPredPlanCache[i].ColCtypes := nil;
    GPredPlanCache[i].Plan.Valid := False;
    GPredPlanCache[i].Plan.Atoms := nil;
  end;
  GPredPlanNext := 0;
end;

initialization
  // P-98b: float bicimlendirme — bir kez kur, sonsuza dek kullan
  VDbFloatFmt := DefaultFormatSettings;
  VDbFloatFmt.DecimalSeparator := '.';
  VDbFloatFmt.ThousandSeparator := #0;
  { SKILL9 (Fix 9by): ertelenen-kisit kanca defteri. }
  GHookCs := TCriticalSection.Create;
  GHookObjects := TList.Create;
  GTvLive := TList.Create;

finalization
    VDbPredCacheClear;
  { Kanca nesneleri backend'lerden bagimsiz yasar; burada birakilir. }
  if GTvLive <> nil then GTvLive.Free;
  if GHookObjects <> nil then
  begin
    while GHookObjects.Count > 0 do
    begin
      TObject(GHookObjects[0]).Free;
      GHookObjects.Delete(0);
    end;
    GHookObjects.Free;
  end;
  if GHookCs <> nil then GHookCs.Free;

end.
