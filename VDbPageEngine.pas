unit VDbPageEngine;

{ VDB v3 - Sayfa motoru (Sprint 1 / Gun 5)

  Uc katmani birlestirir: TVDbPageStore (4 KB sayfalar, buffer pool),
  TVdbHeap (anahtar -> deger) ve TVdbPageWal (sayfa imajli WAL).

  Yazma protokolu (write-ahead):
    1) Islemler yalnizca BELLEGI degistirir; veritabani dosyasina
       commit'ten once sayfa YAZILMAZ.
    2) Havuz dolup kirli sayfa tahliye edilmesi gerekirse, sayfa diske
       degil WAL tamponuna (bellek) alinir (OnSpill) ve okuma oradan
       karsilanir (OnMiss). Boylece dosyada commit edilmemis sayfa olmaz.
    3) Commit: tampon + kirli sayfalar + meta sayfa imaji WAL'e yazilir,
       commit kaydi eklenir, fsync edilir.
    4) Checkpoint: onaylanmis sayfalar veritabani dosyasina yazilir,
       fsync edilir, WAL budanir. WAL yalnizca DURABIL hale geldikten
       sonra budanir; cokme halinde replay ayni imajlari yeniden yazar.

  Acilis: WAL'de commit edilmis cerceve varsa once replay edilir, sonra
  checkpoint yapilip WAL budanir; ardindan heap dizini taranarak kurulur.
}

{$mode delphi}{$H+}

interface

uses
  SysUtils, SyncObjs, Generics.Collections, VDbErr, VDbPage, VDbPageStore,
  VDbPageHeap, VDbPageWal, VDbIdxFile, VDbSync, VDbBackendApi;

const
  { v3.44 / SKILL3 §6.3: WAL icin SERT boy tavani. 8 MB'lik yumusak esik
    (`VDB_V3_CHECKPOINT_BYTES`) yalnizca "checkpoint dene" der; arka plan
    modunda, ertelenen checkpoint'te veya checkpoint hatasinda WAL yine de
    sinirsiz buyuyebiliyordu. Bu tavan bir Commit'in toplam WAL boyunu
    asmasini ENGELLER: asilirsa commit kaydi yazilmadan `ecLimit` verilir ve
    geri alinir; onceki commit'ler durabil kalir. 0 = tavan kapali. }
  VDB_WAL_MAX_BYTES = 64 * 1024 * 1024;   // 64 MB
  { P-156: acilis maliyet ayristirmasi. Open() her asamayi bitirdiginde
    bu kanca cagrilir; nil ise ek maliyet yoktur (yalniz iki QPC okumasi).
    Teshis araclari (tmp64/pp/openprof) asamalari ayirmak icin kullanir. }
  VDB_OPEN_PROBE_STORE   = 0;   // depo dosyasi + baslik + kilit
  VDB_OPEN_PROBE_WAL     = 1;   // WAL dosyasi acilisi
  VDB_OPEN_PROBE_RECOVER = 2;   // WAL kurtarma + checkpoint/flush
  VDB_OPEN_PROBE_HEAP    = 3;   // `.idx` yukleme veya tam tarama
  VDB_OPEN_PROBE_FINISH  = 4;   // son flush/truncate + kilit birakma

  { SKILL2 §19.2: deterministik cokme enjeksiyonu icin checkpoint/commit
    asamalari. Varsayilan 0 = enjeksiyon kapali; uretimde ASLA acilmaz.
    Test, `OnCrashPoint` kancasini gercek surec olumune baglar, boylece
    "tam bu noktada elektrik kesildi" senaryosu birebir denenir. }
  VDB_CRASH_STAGE_NONE            = 0;
  VDB_CRASH_STAGE_CP_BEGIN        = 1;  // checkpoint basi (hicbir sey yazilmadi)
  VDB_CRASH_STAGE_CP_BEFORE_FLUSH = 2;  // pending kuruldu, sayfa yazimi baslamadi
  VDB_CRASH_STAGE_CP_AFTER_FLUSH  = 3;  // sayfalar diske indi, WAL budanmadi
  VDB_CRASH_STAGE_CP_AFTER_TRUNC  = 4;  // WAL budandi, durabil LSN yazilmadi
  VDB_CRASH_STAGE_CP_DONE         = 5;  // checkpoint tamamlandi
  VDB_CRASH_STAGE_COMMIT_PRE_SYNC = 6;  // commit kaydi WAL'de, fsync yok
  VDB_CRASH_STAGE_COMMIT_POST_SYNC= 7;  // commit durabil (fsync basarili)
  { SKILL10 §7: checkpoint protokolunun 11 enjeksiyon noktasini tamamlayan
    ek asamalar (asamalar 1-5 yukarida). }
  VDB_CRASH_STAGE_CP_BEFORE_RESERVE = 8;  // rezervasyon/kilit alinmadan once
  VDB_CRASH_STAGE_CP_AFTER_RESERVE  = 9;  // kilit alindi, pending kurulmadi
  VDB_CRASH_STAGE_CP_AFTER_RECOVER  = 10; // WAL kurtarma bitti, flush yok
  VDB_CRASH_STAGE_CP_BEFORE_TRUNC   = 11; // ana dosya fsync'li, WAL budanmadi
  { SK19-02: WAL commit'i DURABIL ve ChangeLog grubu YAZILDI/FSYNC EDILDI;
    istemciye onay (ACK) HENUZ verilmedi. CommitBatch bu noktadan sonra
    yalnizca denetim/bakim isi yapar. }
  VDB_CRASH_STAGE_COMMIT_AFTER_LOG  = 12;

  { SKILL2 §23.2: butunluk denetleyici modlari.
    quick: baslik + freelist + sayfa kimligi (CRC hesaplanmaz — hizli)
    full : mevcut tam denetim (CRC + heap hucreleri + tasma zincirleri + indeks)
    index: sayfa taramasi (CRC'siz) + heap dizini tutarliligi
    wal  : yalniz WAL kuyrugu incelemesi (sayfalara ve dosyaya dokunmaz) }
  VDB_VERIFY_MODE_QUICK = 0;
  VDB_VERIFY_MODE_FULL  = 1;
  VDB_VERIFY_MODE_INDEX = 2;
  VDB_VERIFY_MODE_WAL   = 3;

type
  EVdbPageEngine = class(Exception);

  TVdbVerifyMode = (vmQuick, vmFull, vmIndex, vmWal);

const
  VDB_VERIFY_MODE_NAME: array[TVdbVerifyMode] of string =
    ('quick', 'full', 'index', 'wal');

type

  { Cokme kancasi: test buraya surec olduren bir yordam baglar. }
  TVdbCrashHook = procedure;

  { v3.1: `.idx` etiket ozeti saglayicisi (backend tablo sayimlarini verir). }
  TVdbTagSummaryEvent = procedure(out Tags: TVdbIdxTagArray) of object;

  TVdbOpenProbe = procedure(Stage: Integer; Us: Int64) of object;

  { SKILL9 (Fix 2b): tam onbellek tazeleme bildirimi. `User` cagiranin
    baglamidir (TVTableDb ornegi); motor yalnizca tipi bilmeden tasir.
    Geri cagrim motor kilitleri altinda calisir: yalnizca bayrak kurulmali,
    I/O veya kilit alma YAPILMAMALIDIR. }
  TVdbFullRefreshEvent = procedure(User: Pointer);

  TVdbPageEngine = class
  private
    type
      TPending = record
        PageNo: LongWord;
        Data: PByte;              // 4 KB imaj: ayri ayri ayrilir
        { v3.1: imajin ait oldugu islem (depo FTxnId'si). Commit yalnizca
          guncel islem isaretli pending imajlarini yazar. }
        Mark: LongWord;
      end;
    var
      FStore: TVDbPageStore;
      FHeap: TVdbHeap;
      FWal: TVdbPageWal;
      { Sprint 3.12: ONCEDEN `array of TPending` idi ve her tahliyede
        `SetLength(+1)` yapiliyordu. 200k x 64 B yazimda (havuz 512) pending
        3488 sayfaya cikti ve olculen maliyet 75 us/tahliye (toplam ~265 ms)
        idi — kopyalama degil, 4 KB'lik kayitli diziyi bire bir buyutmenin
        bedeli. Artik imajlar ayri ayrilir, dizi yalniz isaretci tutar ve
        kapasite ikiye katlanir. }
      FPending: array of TPending;
      FPendingCount: Integer;
      FPendingCap: Integer;
      { Sprint 3.12: pending sayfa aramasi LINEER taramaydi. Toplu yazimda
        havuz dolar ve pending binlerce sayfaya cikinca her tahliye
        O(n) tarama yapiyordu (olculen: 200k x 64B yazim, havuz 512 ->
        3,24 us/anahtar; havuz 8192 -> 1,24 us/anahtar). Artik hash ile
        O(1). Dizi semantigi (swap-remove) korunur. }
      FPendingIdx: TDictionary<LongWord, Integer>;
      { SKILL31 §3: checkpoint sirasinda InstallPending ile diske yazilan
        sayfalar ve imaj LSN'leri. WAL kurtarma ayni sayfayi ikinci kez
        yazmasin diye yalniz bu checkpoint boyunca tutulur (bkz ApplyCheckpoint). }
      FCheckpointPendLsn: TDictionary<LongWord, LongWord>;
      FCheckpointTrack: Boolean;
      FInTxn: Boolean;
      { v3.3: ICERIK damgasi (zone map onbellegi). Yalnizca veri degistiren
        commit'lerde artar; salt-okunur islem commit'i artirmaz. }
      FDataStamp: QWord;
      FWalStats: TVdbWalStats;
      { P-184 (C-10): TornTail artik sessiz degil. Kurtarma taramasi
        kesik/bozuk kuyruk gorurse burada acik uyari birakir; ust katman
        (backend/sunucu) acilista yuzeye cikarir. }
      FWalRecoveryWarn: string;
      FPath: string;
      FIdxUsed: Boolean;
      FIdxErr: string;
      { Sprint 3.4: acilis anahtari (Open'dan once). }
      FKey: TBytes;
      FPassword: string;
      FHasPassword: Boolean;
      { v3.1: `.idx`'e yazilacak etiket ozeti saglayicisi (backend atar). }
      FOnTagSummary: TVdbTagSummaryEvent;
      { v3.2: acilista WAL'den yalnizca ilk N commit uygulanir (0 = hepsi).
        AS OF anlik goruntusu kopya uzerinde acilirken kullanilir. }
      FRecoverLimit: Integer;
      { v3.44 / SKILL3 §6.3: WAL icin sert bayt tavani (0 = kapali).
        `DoCommit` bunu commit kaydi yazilmadan ONCE kontrol eder. }
      FWalMaxBytes: Int64;
      { v3.19 GRUP COMMIT: fsync TEK lider tarafindan yapilir, bekleyenler
        ayni fsync'i paylasir. Boylece N thread'in N fsync'i yerine bir
        fsync olur (olculen: fsync tek basina commit'in ~%60'i).
        FDurableLsn: fsync'in KAPSADIGI en buyuk LSN (WAL'e yazilmis).
        FSyncBusy: su an bir lider fsync yapiyor.
        FSyncEvt: lider bitince bekleyenleri uyandirir (manual-reset).
        FSyncCount: yapilan gercek fsync sayisi (olcum/kapi icin).
        FSyncErr: lider fsync hatasi; bekleyenlere aynen iletilir. }
      FSyncCs: TCriticalSection;
      FSyncEvt: TEvent;
      FSyncBusy: Boolean;
      FDurableLsn: LongWord;
      FSyncCount: Int64;
      FSyncErr: string;
      { Sprint C (4.2): recovery basarisiz olursa motor POISONED olur. Butunluk
        garanti edilemedigi icin okuma da yazma da reddedilir; yalnizca
        kapatip yeniden acmak temizler. }
      FPoisoned: Boolean;
      FPoisonReason: string;
      { Sprint C (4.2): test kancasi - RecoverAfterDurabilityFailure basinda
        istisna firlatir; POISONED yolunu kapida dogrular. }
      FDebugFailRecovery: Boolean;
      { SKILL10: deterministik teshis kancasi - True iken checkpoint tarama
        tabani KALICI sinir (FWal.HeaderLsn) yerine OTURUM GORUNUMU
        (FStore.ViewLsn) kullanilir. Yalniz "duzeltme oncesi" davranisi
        kapida yeniden uretmek icindir; uretimde DAIMA False. }
      FDebugLegacyCpBase: Boolean;
      { SKILL10: son checkpoint'in tarama tabani ve o anki LSN'ler. Kapida
        "taban kalici sinir mi, oturum gorunumu mu" sorusunu deterministik
        olarak olcmek icin; salt teshis. }
      FDebugLastCpBase: LongWord;
      FDebugLastCpHdr: LongWord;
      FDebugLastCpView: LongWord;
      FDebugLastCpWritten: LongWord;
      { SKILL9 (Fix 2b): tam tazeleme bildirimi (bkz TVdbFullRefreshEvent). }
      FOnFullRefresh: TVdbFullRefreshEvent;
      FOnFullRefreshUser: Pointer;
      { P-182: /metrics icin motor sayaclari. }
      FCommitCount: Int64;
      FCheckpointCount: Int64;
      FCheckpointLastMs: Int64;
      FCheckpointTotalMs: Int64;
      { SKILL26 P0 (olcum): commit/checkpoint mikrosaniye toplamlari ve
        commit'lerde WAL'e yazilan toplam cerceve (kirli sayfa) sayisi.
        Yalniz teshis/benchmark; davranisi etkilemez. }
      FCommitTotalUs: Int64;
      FCommitWalUs: Int64;
      FCheckpointTotalUs: Int64;
      FCommitFramesWritten: Int64;
      FAwaitDurableUs: Int64;
      { v3.32 TEK DOSYA: kapanista `.idx` birakilsin mi? Varsayilan HAYIR.
        `.idx` bir ONBELLEKTIR: silinmesi veri kaybi degildir, yalnizca bir
        sonraki acilis tam tarama yapar. Birakilirsa dizinde ikinci dosya
        kalir (tek dosya sozu bozulur). }
      FKeepIdxOnClose: Boolean;
      { v3.32 TEK DOSYA: kapanista BOS `.wal` silinsin mi? Varsayilan EVET.
        Checkpoint sonrasi WAL'de uygulanacak cerceve yoktur (tum veri
        `.odb`'de ve fsync'li); dosya yalnizca baslik sayfasidir. }
      FDropWalOnClose: Boolean;
      { v3.32 TEK DOSYA: kapanista `.gen` silinsin mi? Varsayilan EVET.
        `.gen` VERI DEGILDIR: paylasilan degisiklik sayaci + durabil LSN +
        bayt aralik kilitleri icin kapsam bolgesidir. Kapanista tam
        kilit bizdeyken silinir; sonraki acilis ayni kimlikle yeniden uretir
        ve durabil LSN 0'dan baslar (yalnizca fazladan bir fsync; veri
        bozulmasi yok). Kalirsa dizinde ikinci dosya kalir. }
      FDropGenOnClose: Boolean;
      { SKILL2 §19.2: cokme enjeksiyonu (yalniz test). 0 = kapali. }
      FCrashAtStage: Integer;
      FOnCrashPoint: TVdbCrashHook;
    procedure InitEngine(const ADbPath: string; APoolPages: Integer);
    { Cokme enjeksiyonu: FCrashAtStage = AStage ise kancayi cagirir. }
    procedure CrashPoint(AStage: Integer);
    { v3.19: Commit'in gercek govdesi. ASyncLsn = WAL'e yazilan en son LSN
      (yazilacak kayit yoksa 0). DoSync=False ise fsync yapilmaz. }
    function DoCommit(DoSync: Boolean; out ASyncLsn: LongWord): Boolean;
    procedure AwaitDurableInner(ALsn: LongWord);
    { SKILL9 (Fix 9q): FInTxn TEK NOKTADAN yonetilir. Depoya da ayni bilgi
      aktarilir; depo bu halde tam tazeleme YAPMAZ (okuma: yerel goruntu,
      yazma: tekrarlanabilir hata). Onceden bunu yalniz motor biliyordu ve
      depo yazma yolunda istisna firlatinca surec oluyordu (olculdu). }
    procedure SetInTxn(AValue: Boolean);
    function GetEncrypted: Boolean;
    function GetReadOnly: Boolean;
    procedure OnSpill(PageNo: LongWord; P: PVdbPage);
    function OnMiss(PageNo: LongWord; P: PVdbPage): Boolean;
    { SKILL9 (Fix 9aa): serbest birakma guvenlik denetimi (bkz. govde). }
    function FreeIsSafe(PageNo: LongWord): Boolean;
    procedure SetWalStats(const AStats: TVdbWalStats);
    { v3.32 TEK DOSYA: checkpoint sonrasi yan dosyalari (`.idx`, bos `.wal`)
      temizler. ACheckpointOk=False ise HICBIR dosyaya dokunmaz. }
    procedure DropSideFiles(ACheckpointOk: Boolean);
    procedure ApplyRecovered(PageNo: LongWord; P: PVdbPage);
    procedure ApplyRecoveredView(PageNo: LongWord; P: PVdbPage);
    procedure ApplyCheckpoint(PageNo: LongWord; P: PVdbPage);
    procedure ApplyReadOnly(PageNo: LongWord; P: PVdbPage);
    { v3.16: sayfa deposu "baska surec commit etti" dediginde WAL
      gorunumunu tazele. }
    procedure StoreRefreshed(Sender: TObject);
    procedure RequireWritable;
    function PendingIndex(PageNo: LongWord): Integer;
    procedure AddPending(PageNo: LongWord; P: PVdbPage);
    procedure ClearPending;
    { v3.29: tazelemede tam Checkpoint yerine yalnizca tahliye edilmis
      imajlari onbellege kurar (diske yazma/fsync/WAL budama YOK). }
    procedure InstallPending(AViewOnly: Boolean = False);
    function GetIdxTagsValid: Boolean;
    { v3.3: veri degistiren commit'te damgayi ilerletir. }
    function NextDataStamp: QWord;
  public
    constructor Create(const ADbPath: string; APoolPages: Integer = VDB_DEF_POOL);
    { Sprint 3.4: sifreli dosya. Anahtar 32 bayt AES-256'dir; parola
      verilirse PBKDF2-SHA256 ile dosyaya ozgu tuzdan turetilir. Anahtar
      Open'dan ONCE verilir; sifresiz dosyaya anahtar vermek net hatadir. }
    constructor CreateWithKey(const ADbPath: string; const AKey: TBytes;
      APoolPages: Integer = VDB_DEF_POOL);
    constructor CreateWithPassword(const ADbPath, APassword: string;
      APoolPages: Integer = VDB_DEF_POOL);
    destructor Destroy; override;

    { Var olan dosyayi acar; ACreate=True ise yoksa olusturur.
      v3.2: AReadOnly=True ile SALT-OKUNUR acilir (paylasimli kilit, cok
      okuyucu). WAL imajlari diske yazilmadan bellek katmanindan okunur. }
    procedure Open(ACreate: Boolean = False; AReadOnly: Boolean = False;
      ABusyMs: Integer = VDB_DEF_BUSY_MS);
    property ReadOnly: Boolean read GetReadOnly;
    procedure Close;

    { v3.2: Open'dan ONCE ayarlanir. N > 0 ise acilista WAL'den yalnizca
      ilk N commit uygulanir (AS OF anlik goruntusu). Varsayilan 0 = hepsi. }
    property RecoverLimit: Integer read FRecoverLimit write FRecoverLimit;

    { v3.44 / SKILL3 §6.3: WAL icin SERT bayt tavani (0 = kapali).
      `DoCommit` commit kaydindan ONCE kontrol eder; asilirsa `ecLimit`
      verir ve commit HIC yazilmaz (onceki commit'ler durabil kalir). }
    property WalMaxBytes: Int64 read FWalMaxBytes write FWalMaxBytes;

    { Test: surec olumu simulasyonu. Commit edilmemis degisiklikler ve
      WAL tamponu diske yazilmadan atilir. }
    procedure SimulateCrash;

    { SK19-02 (yalniz test): cagiran modulun enjekte etmesi gereken bir
      noktayi tetikler. CrashAtStage = AStage ise OnCrashPoint cagrilir;
      degilse hicbir sey olmaz. Boylece backend gibi baska unitler de
      deterministik cokme noktasi acabilir. Uretimde CrashAtStage = 0. }
    procedure DebugFireCrashPoint(AStage: Integer);

    { SKILL2 §19.2: DETERMINISTIK cokme noktasi. VDB_CRASH_STAGE_*
      sabitlerinden biri verilir; checkpoint/commit o asamaya gelince
      `OnCrashPoint` cagrilir. Uretimde 0 (kapali) kalmalidir. }
    property CrashAtStage: Integer read FCrashAtStage write FCrashAtStage;
    { Enjeksiyon kancasi. Atanmazsa enjeksiyon acikken acik hata verilir
      (sessizce devam etmek "test edildi" yanilsamasi yaratirdi). }
    property OnCrashPoint: TVdbCrashHook read FOnCrashPoint write FOnCrashPoint;

    { P1-3: durabilite (fsync) hatasindan sonra cagrilir. Commit'in
      uyguladigi sayfalar bellekteydi; WAL basarisiz commit bolumunu geri
      kirpti. Bellek gorunumu atilip diskteki durabil taban + WAL'de kalan
      durabil kayitlardan YENIDEN kurulur; boylece istemciye basarisiz
      bildirilen commit sonraki kapanis/checkpoint ile kalici olmaz
      (hayalet commit yok). Cagri FEngCs altinda ve islem kapaliyken
      yapilmalidir. }
    procedure RecoverAfterDurabilityFailure;
    { Sprint C (4.2): gercek kurtarma govdesi; POISONED sarmalayicisi
      RecoverAfterDurabilityFailure tarafindan cagrilir. }
    procedure RecoverAfterDurabilityFailureCore;

    function Insert(Key: QWord; const Value: TBytes): Boolean; overload;
    function Insert(Key: QWord; Data: PByte; DataLen: Integer): Boolean; overload;
    function Update(Key: QWord; const Value: TBytes): Boolean; overload;
    function Update(Key: QWord; Data: PByte; DataLen: Integer): Boolean; overload;
    { H30: tek aramada ekle-veya-guncelle; eski degeri de dondurur. }
    function PutWithOld(Key: QWord; Data: PByte; DataLen: Integer;
      out Inserted: Boolean; out OldValue: TBytes): Boolean;
    function Delete(Key: QWord): Boolean;
    function DeleteWithOld(Key: QWord; out Value: TBytes): Boolean;
    { SKILL25: page-local toplu uygulama gecisleri. }
    procedure BatchGetFlat(const Keys: array of QWord; var Buf: TBytes;
      var Offs: array of Integer; var Lens: array of Integer;
      var HintPages: array of LongWord; var HintSlots: array of Integer);
    { SKILL27 P2: oku + satir guncelleme callback'i tek sayfa gecisinde. }
    procedure BatchPatchGetFlat(const Keys: array of QWord;
      const InPages: array of LongWord; const InSlots: array of Integer;
      PatchFn: TVdbRowPatchFunc; ColIdx: Integer; SetMode: Boolean;
      Op: Char; Operand: Int64; var Buf: TBytes;
      var Offs: array of Integer; var Lens: array of Integer;
      var HintPages: array of LongWord; var HintSlots: array of Integer;
      out Changed: Integer; out Ok: Boolean);
    procedure BatchLocate(const Keys: array of QWord;
      var Pages: array of LongWord; var Slots: array of Integer);
    procedure BatchLocateDir(const Keys: array of QWord;
      var Pages: array of LongWord; var Slots: array of Integer;
      var Dirs: array of LongWord);
    procedure BatchDeleteWithOld(const Keys: array of QWord;
      var Deleted: array of Boolean; var OldBuf: TBytes;
      var OldUsed: Integer; var OldOffs: array of Integer;
      var OldLens: array of Integer);
    procedure BatchDeleteWithOldHinted(const Keys: array of QWord;
      var Deleted: array of Boolean; var OldBuf: TBytes;
      var OldUsed: Integer; var OldOffs: array of Integer;
      var OldLens: array of Integer; const HintPages: array of LongWord;
      const HintSlots: array of Integer; const HintDirs: array of LongWord);
    procedure BatchPutWithOld(const Keys: array of QWord;
      const DataPtrs: array of PByte; const DataLens: array of Integer;
      var Done: array of Boolean; var Inserted: array of Boolean;
      var OldBuf: TBytes; var OldUsed: Integer;
      var OldOffs: array of Integer; var OldLens: array of Integer;
      var HintPages: array of LongWord; var HintSlots: array of Integer;
      var HintDirs: array of LongWord; const KnownNew: Boolean = False);
    function TryGet(Key: QWord; out Value: TBytes): Boolean;
    function Contains(Key: QWord): Boolean;
    { SKILL31 §3: toplu Contains; False bayraklari doldurur. }
    procedure FillContainsMissing(const Keys: array of QWord;
      var Flags: array of Boolean; Count: Integer);
    procedure ScanAll(Cb: TVdbHeap.TScanProc);
    { v3.1: sifir-kopya tarama (satir basina tahsis yok). }
    procedure ScanAllRaw(Cb: TVdbHeap.TScanRawProc);
    { v3.2: sayfa numarali + sayfa atlayabilen tarama. }
    procedure ScanAllRawPaged(Cb: TVdbHeap.TScanRawPageProc;
      Skip: PByte; SkipCount: Integer);
    function Stats: TVdbHeapStats;

    { Bekleyen degisiklikleri WAL'e yazip fsync eder. Veritabani dosyasina
      YAZMAZ; bunun icin Checkpoint cagrilir. DoSync=False ise fsync
      atlanir (yalniz toplu yazim/test icin). }
    function Commit(DoSync: Boolean = True): Boolean;

    { v3.19 GRUP COMMIT: commit'i WAL'e yazar, fsync ETMEZ; fsync'i
      AwaitDurable yapar. ASyncLsn, durabil olmasi beklenen LSN'dir
      (0 = bekleyecek bir sey yok). Kritik bolumu kisaltmak icin. }
    function CommitNoSync(out ASyncLsn: LongWord): Boolean;

    { v3.19: ASyncLsn'e kadar olan WAL kayitlarinin diskte oldugundan emin
      olur. Cagiran zaten bekleyen varsa onun fsync'ini paylasir; yoksa
      lider olup kendisi fsync eder. Hata varsa yukseltir. }
    procedure AwaitDurable(ALsn: LongWord);

    { Onaylanmis sayfalari veritabani dosyasina yazar, fsync eder ve WAL'i
      budar. Cokme sonrasi acilista otomatik yapilir. }
    function Checkpoint(DoSync: Boolean = True): Boolean;

    { SKILL9 (Fix 9d): YAZMADAN ONCE YABANCI COMMIT'LERI UYGULA.
      Cok yazarli yukte baska bir oturumun fsync'li commit'i (durabil LSN)
      bu oturumun gorunumunden (ViewLsn) ilerideyse, o commit'lerin sayfa
      imajlari onbellege UYGULANIR. Boylece yazma kumesi eski sayfa
      imajlari uzerine kurulmaz; sayfa duzeyi sessiz ezme (olculen: 60 s
      coklu yazici kosusunda 1108 basarili INSERT kaybi) olusmaz.
      WAL budanmissa (ViewLsn < HeaderLsn) veri yalnizca DISKTEDIR:
      artimsal uygulama yetmez, tam tazeleme yapilir ve cagiran islemi
      yeniden dener. Donus: en az bir yabanci commit uygulandiysa True. }
    function RefreshForeign: Boolean;

    function GetCount: Integer;
    property Count: Integer read GetCount;

    property Store: TVDbPageStore read FStore;
    property Heap: TVdbHeap read FHeap;
    property Wal: TVdbPageWal read FWal;
    property InTxn: Boolean read FInTxn;
    { v3.19 GRUP COMMIT: yapilan GERCEK fsync sayisi. Kapi, fsync sayisinin
      commit sayisindan cok kucuk oldugunu bununla kanitlar. }
    property DebugSyncCount: Int64 read FSyncCount;
    { Sprint C: WAL fsync ile ONAYLANMIS son LSN (motor duzeyinde). Store
      tarafindaki `.gen` eslemesi yalniz Windows'ta kurulur; bu ozellik her
      platformda dogru degeri verir ve checkpoint bariyeri bunu dogrular. }
    property DurableLsn: LongWord read FDurableLsn;
    { P-182: /metrics sayaclari. Commit sayisi WAL'e yazilan basarili
      commit'leri sayar; checkpoint sayaci + sureleri Checkpoint basina
      olculur (kapi ve tanilama icin). }
    property CommitCount: Int64 read FCommitCount;
    property CheckpointCount: Int64 read FCheckpointCount;
    property CheckpointLastMs: Int64 read FCheckpointLastMs;
    property CheckpointTotalMs: Int64 read FCheckpointTotalMs;
    { SKILL26 P0: commit/checkpoint ayri sureler + commit'te yazilan cerceve. }
    property CommitTotalUs: Int64 read FCommitTotalUs;
    property CommitWalUs: Int64 read FCommitWalUs;
    property CheckpointTotalUs: Int64 read FCheckpointTotalUs;
    property CommitFramesWritten: Int64 read FCommitFramesWritten;
    property AwaitDurableUs: Int64 read FAwaitDurableUs;
    { v3.3: ICERIK damgasi — sayfa duzeyi zone map onbellegi buna baglidir.
      Ayni damga = ayni satir icerigi. }
    property DataStamp: QWord read FDataStamp;
    { Son acilista kurtarma istatistigi. }
    property RecoveryStats: TVdbWalStats read FWalStats;
    { P-184 (C-10): bos = temiz kurtarma; dolu = WAL kuyrugu kesik/bozuk
      oldugundan bazi onayli commit'ler uygulanmadi. }
    property WalRecoveryWarning: string read FWalRecoveryWarn;
    { Sprint C (4.2): kurtarma basarisiz olduysa motor POISONED'dir; yazma ve
      okuma reddedilir. Neden: PoisonReason. DebugFailRecovery yalnizca
      kapilar icin. }
    property Poisoned: Boolean read FPoisoned;
    property PoisonReason: string read FPoisonReason;
    procedure DebugFailRecovery(AValue: Boolean);
    { SKILL10: kapida "duzeltme oncesi" tarama tabanini yeniden uretir.
      True: checkpoint tabani = oturum ViewLsn (eski, kusurlu davranis).
      False (varsayilan): taban = kalici checkpoint siniri (FWal.HeaderLsn). }
    procedure DebugSetLegacyCheckpointBase(AValue: Boolean);
    { SKILL10: son checkpoint'in gercek tarama tabani ve o an olculen
      LSN'ler. Yalniz teshis/kapi icin; davranisi degistirmez. }
    procedure DebugLastCheckpoint(out ABase, AHdr, AView, AWritten: LongWord);
    { SKILL9 (Fix 2b): tam onbellek tazelemesi TAMAMLANDIKTAN sonra cagrilir
      (motor kilitleri altinda). Yalnizca bayrak kuran bir yordam baglanmali;
      I/O veya kilit alma YASAK. AUser geri cagrima aynen gecilir. }
    procedure SetOnFullRefresh(AEvent: TVdbFullRefreshEvent; AUser: Pointer);
    { POISONED ise ecInvalidState firlatir; degilse hicbir sey yapmaz. }
    procedure EnsureUsable;
    { Acilista `.odb.idx` hizli yolu kullanildi mi? Kullanilmadiysa tam
      tarama yapildi ve FIdxErr nedenini verir (veri kaybi soz konusu degil). }
    property IdxUsed: Boolean read FIdxUsed;
    property IdxErr: string read FIdxErr;
    { v3.1: `.idx`'teki etiket ozeti (boş = guvenilmez; tam tarama gerekir). }
    property IdxTagsValid: Boolean read GetIdxTagsValid;
    function IdxTags: TVdbIdxTagArray;
    { v3.1: SaveIdx sirasinda etiket ozeti (tablo satir sayimi) ister. }
    property OnTagSummary: TVdbTagSummaryEvent
      read FOnTagSummary write FOnTagSummary;
    { Sprint 3.4: dosya sifreli mi ve anahtar parmak izi (8 hex). }
    property Encrypted: Boolean read GetEncrypted;
    function KeyFingerprint: string;
    { Dizinin kalici kopyasini simdi yazar (normalde Close yapar). }
    procedure SaveIdx;
    { v3.32 TEK DOSYA: varsayilan olarak Close temiz bir kapanistan sonra
      `.odb.idx` ve bos `.odb.wal` dosyalarini siler; dizinde yalniz `.odb`
      kalir. KeepIdxOnClose=True `.idx`'i geri birakir (daha hizli acilis,
      ikinci dosya). DropWalOnClose=False WAL'i birakir. }
    property KeepIdxOnClose: Boolean read FKeepIdxOnClose write FKeepIdxOnClose;
    property DropWalOnClose: Boolean read FDropWalOnClose write FDropWalOnClose;
    { DropGenOnClose=True (varsayilan) temiz kapanista `.odb.gen` silinir;
      sonraki acilis yeniden uretir. False birakirsa durabil LSN korunur
      (bir sonraki acilis daha az fsync yapar) ama ikinci dosya kalir. }
    property DropGenOnClose: Boolean read FDropGenOnClose write FDropGenOnClose;

    { Sprint 3.1: VERIFY — dosyanin kendisini bastan sona denetler.
      Dizin (bellek) yeniden kurulmaz; yalniz okunur. Denetimler:
        * her sayfa: yapisal gecerlilik + CRC32 (PageVerify)
        * freelist: trunk zinciri, kendi numarasi, sayac, tekrar eden
          girdi, aralik, serbest sayfa sayisi = meta FreeCount
        * heap: hucre basligi, tasma zinciri (her halka okunur), yinelenen
          anahtar, anahtar sayisi = Count
      Report: tek satir ozet (sayfa/serbest/heap/tasma/anahtar) veya hata. }
    function Verify(out Report: string): Boolean;

    { SKILL2 §23: modlu denetim. `ADryRun=True` iken DB'ye YAZILMAZ
      (checkpoint atlanir); acik commit varsa rapor bunu acikca soyler.
      `vmWal` yalniz WAL kuyrugunu inceler, sayfalara dokunmaz; kesik
      kuyruk (torn tail) UYARI sayilir, bozulma degil. }
    function VerifyEx(AMode: TVdbVerifyMode; ADryRun: Boolean;
      out Report: string): Boolean;
  end;

var
  { P-156: Open() asama kancasi; nil = kapali (varsayilan). }
  VdbOpenProbe: TVdbOpenProbe = nil;

implementation


{$IFDEF WINDOWS}
{ P-156: `Windows` birimini implementation kapsamina almak TEvent gibi
  adlarla cakisiyor; iki cekirdek islevi dogrudan bildiriyoruz. }
function QueryPerformanceCounter(out C: Int64): LongBool; stdcall;
  external 'kernel32' name 'QueryPerformanceCounter';
function QueryPerformanceFrequency(out F: Int64): LongBool; stdcall;
  external 'kernel32' name 'QueryPerformanceFrequency';
{$ENDIF}

var
  { v3.3: her motor ornegine essiz bir damga tabani vermek icin. }
  GEngineSerial: LongInt = 0;

{ P-156: acilis asamalari icin monotonik mikrosaniye. Kanca kapaliyken
  hic cagrilmaz; acikken yalniz iki QPC okumasi eder. }
var
  GOpenQpcFreq: Int64 = 0;

function OpenNowUs: Int64;
var
  C: Int64;
begin
  {$IFDEF WINDOWS}
  if GOpenQpcFreq = 0 then
    QueryPerformanceFrequency(GOpenQpcFreq);
  if GOpenQpcFreq > 0 then
  begin
    QueryPerformanceCounter(C);
    Exit((C * 1000000) div GOpenQpcFreq);
  end;
  {$ENDIF}
  Result := Int64(GetTickCount64) * 1000;
end;

function TVdbPageEngine.GetEncrypted: Boolean;
begin
  Result := (FStore <> nil) and FStore.Encrypted;
end;

function TVdbPageEngine.GetReadOnly: Boolean;
begin
  Result := (FStore <> nil) and FStore.ReadOnly;
end;

function TVdbPageEngine.KeyFingerprint: string;
begin
  if FStore <> nil then Result := FStore.KeyFingerprint
  else Result := '';
end;

procedure TVdbPageEngine.InitEngine(const ADbPath: string; APoolPages: Integer);
begin
  FPath := ADbPath;
  FStore := TVDbPageStore.Create(ADbPath, APoolPages);
  if FHasPassword then
    FStore.SetEncryptionPassword(FPassword)
  else if Length(FKey) > 0 then
    FStore.SetEncryptionKey(FKey);
  { WAL yolu: <db>.wal. Boylece tek dosya adi sozlesmesi korunur. }
  FWal := TVdbPageWal.Create(ADbPath + '.wal');
  SetInTxn(False);
  FRecoverLimit := 0;
  FWalMaxBytes := VDB_WAL_MAX_BYTES;
  FPendingIdx := TDictionary<LongWord, Integer>.Create;
  FCheckpointPendLsn := TDictionary<LongWord, LongWord>.Create;
  FCheckpointTrack := False;
  FPendingCount := 0;
  FPendingCap := 0;
  SetLength(FPending, 0);
  FWalStats.Frames := 0;
  FWalStats.Commits := 0;
  FWalStats.TornTail := False;
  FWalStats.Bytes := 0;
  FWalRecoveryWarn := '';
  FPoisoned := False;
  FPoisonReason := '';
  FDebugFailRecovery := False;
  FDebugLegacyCpBase := False;
  FDebugLastCpBase := 0;
  FDebugLastCpHdr := 0;
  FDebugLastCpView := 0;
  FDebugLastCpWritten := 0;
  FOnFullRefresh := nil;
  FOnFullRefreshUser := nil;
  { v3.3: ICERIK damgasi. Her motor ornegi farkli bir ust 32 bit tabani alir,
    boylece yeni bir motor (or. VACUUM/RESTORE sonrasi) eski bir zone map
    damgasiyla CAKISAMAZ. Alt 32 bit yalnizca VERI DEGISTIREN commit'lerde
    artar; salt-okunur islem commit'i (meta cercevesi yazsa bile) artirmaz. }
  FDataStamp := QWord(InterLockedIncrement(GEngineSerial)) shl 32 or 1;
  { v3.19 GRUP COMMIT durumu. FSyncEvt manual-reset. }
  FSyncCs := TCriticalSection.Create;
  FSyncEvt := TEvent.Create(nil, True, False, VDbEventName('vdb-fsync'));
  FSyncBusy := False;
  FDurableLsn := 0;
  FSyncCount := 0;
  FSyncErr := '';
  { v3.32 TEK DOSYA: varsayilan davranis - temiz kapanistan sonra dizinde
    yalniz `.odb` kalir. `.idx` silinir (bir sonraki acilis tam tarama
    yapar), bos `.wal` silinir. Ikisi de kapatilabilir (bkz. property'ler). }
  FKeepIdxOnClose := False;
  FDropWalOnClose := True;
  FDropGenOnClose := True;
end;

function TVdbPageEngine.NextDataStamp: QWord;
begin
  Inc(FDataStamp);
  { Alt 32 bit tasarsa ust taban yenilenir (pratikte ulasilmaz). }
  if (FDataStamp and $FFFFFFFF) = 0 then
    FDataStamp := QWord(InterLockedIncrement(GEngineSerial)) shl 32 or 1;
  Result := FDataStamp;
end;

constructor TVdbPageEngine.Create(const ADbPath: string; APoolPages: Integer);
begin
  inherited Create;
  FKey := nil;
  FHasPassword := False;
  FPassword := '';
  InitEngine(ADbPath, APoolPages);
end;

constructor TVdbPageEngine.CreateWithKey(const ADbPath: string;
  const AKey: TBytes; APoolPages: Integer);
begin
  inherited Create;
  FKey := Copy(AKey, 0, Length(AKey));
  FHasPassword := False;
  FPassword := '';
  InitEngine(ADbPath, APoolPages);
end;

constructor TVdbPageEngine.CreateWithPassword(const ADbPath, APassword: string;
  APoolPages: Integer);
begin
  inherited Create;
  FKey := nil;
  FHasPassword := True;
  FPassword := APassword;
  InitEngine(ADbPath, APoolPages);
end;

destructor TVdbPageEngine.Destroy;
begin
  try
    Close;
  except
    { yikici hata firlatmaz }
  end;
  FreeAndNil(FHeap);
  FreeAndNil(FWal);
  FreeAndNil(FStore);
  begin
    ClearPending;          // ayri ayrilmis 4 KB imajlari birak
  end;
  FreeAndNil(FPendingIdx);
  FreeAndNil(FCheckpointPendLsn);
  FreeAndNil(FSyncEvt);
  FreeAndNil(FSyncCs);
  inherited Destroy;
end;

procedure TVdbPageEngine.StoreRefreshed(Sender: TObject);
var
  st: TVdbWalStats;
  needFull: Boolean;
begin
  if (FWal = nil) or (FStore = nil) then Exit;
  { SKILL9 (Fix 9bt): `st` yerel bir kayittir ve FPC onu SIFIRLAMAZ. Tam
    tazeleme yolunda `FWal.Recover` yalnizca WAL'de govde varsa calisiyor,
    ama asagida `if st.Commits > 0 then SetViewLsn(st.AppliedLsn)` KOSULSUZ
    okunuyordu. WAL bosken (baska oturum checkpoint ile budadiysa) bu,
    cop bir AppliedLsn'i gorunum LSN'ine yazip oturumu commit'lerin
    OTESINE tasiyor: okuma eksik satir gorur, sema katalogu kaybolur,
    freelist ile sayfa imaji celisir (olculdu: f9bs_2 +10, f9bs_6
    'sema katalogu okunamadi' ve 'freelist tutarsiz: sayfa 1 ... 11 canli
    hucre'). Kayit her yolda sifirdan baslar. }
  FillChar(st, SizeOf(st), 0);
  if FStore.Encrypted then
    FWal.SetEncryptionKey(FStore.Key, FStore.Salt);

  { ---- salt-okunur: imajlar FRoPages katmanina gider, tampon havuzunda
        degildir. Bayat cerceve riski nedeniyle burada HER ZAMAN tam yol. }
  if FStore.ReadOnly then
  begin
    { v3.18: SALT-OKUNUR TAZELEME. RO oturum diske YAZMAZ (lockchk "RO
      oturum diskte hicbir bayt degistirmedi" kapisi). v3.31: DropCache
      buraya tasindi — tazeleme karari artik motorda. }
    FStore.ResetReadOnlyImages;
    FStore.DropCache;
    FWal.Refresh(True);
    if FWal.HasContent then
    begin
      FWal.Recover(ApplyReadOnly, st, FRecoverLimit, 0, False);
      SetWalStats(st);
      if st.Commits > 0 then
        FStore.SetViewLsn(st.AppliedLsn);
    end
    else
      FStore.SetViewLsn(FStore.LSN);
    if FHeap <> nil then
      FHeap.Open;
    NextDataStamp;
    Exit;
  end;

  { v3.28: WAL handle'lari KORUNUR (bkz TVdbPageWal.Refresh). }
  FWal.Refresh(False);

  { v3.31 GUVENLIK KORUMASI.
    Onbellek + heap dizini FStore.ViewLsn'e kadar tutarlidir.
    FWal.HeaderLsn ise veri dosyasinin TAMAMEN guncel oldugu LSN'dir
    (Truncate oncesinde dosya fsync edilmistir; WAL'in o kismi silinmistir).
      * ViewLsn < HeaderLsn  ->  degisiklikler yalniz VERI DOSYASINDADIR,
        WAL'den budanmistir. Onbellekten vazgectigimiz icin yalnizca WAL'e
        bakmak YETMEZ: bayat cerceve = veri bozulmasi. TAM yol (DropCache).
      * ViewLsn >= HeaderLsn  ->  yeni cerceveler WAL'dedir; artimsal yol
        guvenlidir (InstallPage yerinde tazeler).
    v3.29'daki MinLSN = FStore.LSN yanlisti: LoadMeta onu diskteki META
    LSN'ine cekiyor ve veri-yalniz commit'lerde meta GERIDE kalabiliyordu.
    Artik taban ViewLsn'dir.
    FRecoverLimit > 0 (AS OF) kismi kurtarmadir; delta yoluna girmez. }
  { SKILL9 (Fix 9l DENENDI ve GERI ALINDI) - "yalniz gerekliyse tam
    tazeleme" (needFull = FRecoverLimit > 0 veya ViewLsn < HeaderLsn)
    denendi; OLCULEN SONUC: 8 kosuda 5 FAIL, veri kaybi geri dondu
    (main/2: yazici 118959 INSERT, yeniden acilista 118038 -> 921 kayip,
    HATA=0). Yani artimsal yol (MinLSN = ViewLsn) pratikte EKSIKSIZ
    DEGILDIR; Fix 9i invaryanti tek basina yetmiyor (baska oturumun
    checkpoint budamasi HeaderLsn'i bu oturumun gorunumune gore one
    tasiyabiliyor, ViewLsn < HeaderLsn kontrolu bunu her zaman
    yakalamiyor). Tam tazeleme bu yuzden ZORUNLU kalir; maliyeti ve yan
    etkisi (FHeap.Open) performans/ayri ariza olarak izlenir. }
  { SKILL33: tam tazeleme yalniz WAL'in budadigi/onbellek tabaninin
    kapsamadigi durumda zorunludur:
      * AS OF (FRecoverLimit > 0) -> tam;
      * ViewLsn < HeaderLsn -> veri dosyasindaki checkpoint bu oturumun
        gorunumunun otesinde; WAL'de o aralik yok -> tam;
      * ViewLsn = 0 -> gorunum hic kurulmamis -> tam.
    Diger durumda onbellek ViewLsn'e kadar tutarlidir ve WAL govdesi
    ViewLsn'den sonraki tum commit'leri icerir (Truncate yalniz
    CheckpointLSN'e kadar olan kayitlari siler ve bu durumda
    HeaderLsn = CheckpointLSN > ViewLsn olur). Artimsal yol guvenlidir;
    FScanPos yalniz commit sinirina ilerler (VDbPageWal.Recover). }
  needFull := (FRecoverLimit > 0) or (FStore.ViewLsn = 0) or
    (FStore.ViewLsn < FWal.HeaderLsn);

  if needFull then
  begin
    { SKILL9 (Fix 9bu, TESHIS): tam tazeleme/checkpoint LSN zincirini izle.
      Olculen ariza: tam tazeleme sonrasi sema katalogu bos gorunuyor ve
      freelist ile sayfa imaji celisiyor (f9bs_6, f9bt_3). }
    FStore.NoteEv(Format('sr:tam view=%u lsn=%u dur=%u hdr=%u hasContent=%d',
      [Int64(FStore.ViewLsn), Int64(FStore.LSN), Int64(FStore.DurableLsn),
       Int64(FWal.HeaderLsn), Ord(FWal.HasContent)]));
    { SKILL9 (Fix 2): TAM yenilemede onbellekteki TUM cerceveler (kirli
      olanlar dahil) atilir. KIRLI BIR CERCEVEYI KORUMAK TEMEL OLARAK
      GUVENLI DEGILDIR: bu oturumun sonraki commit'i onu YENI LSN ile
      damgalar, Flush'taki StaleOnDisk korumasi devre disi kalir ve baska
      oturumun onayli imaji ezilir (dirty_refresh ile kanitlandi). Yetkili
      gorunum daima disk + WAL(>HeaderLsn) + pending'tir; acik islem yokken
      bellekteki kirli imaj ondan daha yeni olamaz. Karar ve guvenlik
      onkosullari store icindedir (DropCacheForFullRefresh, fail-closed).
      Acik islem varken tam tazeleme YAPILMAZ: once kontrol, sonra
      mutasyon. Eskiden kontrol DropCache'ten SONRA idi; hata halinde
      onbellek zaten kismen dusurulmustu. }
    if FInTxn then
      raise EVdbPageEngine.Create(
        'baska bir surec commit etti; acik islem varken onbellek ' +
        'tazelenemez (islem kilidi tutulmamis)');
    FStore.DropCacheForFullRefresh;
    if FWal.HasContent then
    begin
      { MinLSN = HeaderLsn: o LSN'e kadar zaten veri dosyasinda.
        SKILL23 (soak900d/e T10): TAM tazeleme onbellegi (diske
        yazilmamis WAL cerceveleri dahil) tamamen dusurur; bu yuzden WAL
        govdesi HER ZAMAN bastan taranmalidir. Eski `AIncremental=True`
        onceki taramanin FScanPos'undan basliyor ve diskte olmayan eski
        WAL cercevelerini atliyordu; sema katalogu (anahtar 0) dahil
        sayfalar gorunumden kayboluyor, `sema katalogu okunamadi`
        hatasi uretiliyordu (olculen: soak900d HATA=17, soak900e HATA=21).
        v3.31: yalnizca onbellege kur (paylasimli kilit altinda yazma
        EWriteError uretir); imaj WAL'de fsync'li. }
      FWal.Recover(ApplyRecoveredView, st, FRecoverLimit, 0, False);
      SetWalStats(st);
      if st.Commits > 0 then
        FStore.SetLSN(FWal.WrittenLsn);
      InstallPending(True);
    end;
    { Tam yeniden yukleme bitti. Onbellek dusurulup disk + TUM WAL
      govdesi yeniden uygulandi; uygulanmis durumun LSN'i st.AppliedLsn'dir.
      SKILL9 (Fix 9i): gorunum buraya esitlenir, `FStore.LSN`e DEGIL -
      FLSN meta/baslik LSN'i ile ileri tasinir (commit kaydi okunmamis
      cerceveler dahil) ve gorunumu onlarin otesine tasimak o commit'leri
      SONSUZA KADAR atlatir (olculen 143 satir kayip). }
    if st.Commits > 0 then
      FStore.SetViewLsn(st.AppliedLsn);
    FStore.NoteEv(Format('sr:bitti commits=%d applied=%u view=%u lsn=%u',
      [st.Commits, Int64(st.AppliedLsn), Int64(FStore.ViewLsn),
       Int64(FStore.LSN)]));
    { Meta LSN'i geride kaldiysa (veri-yalniz commit'ler) burada
      duzeltilir; aksi halde NextLSN LSN yeniden kullanimi yapardi. }
    if FStore.LSN < FWal.HeaderLsn then
      FStore.SetLSN(FWal.HeaderLsn);
    { SKILL9 (Fix 9m) - DURABIL LSN TABANI (Fix 2h ile ayni gerekce).
      Baska oturumun checkpoint'i WAL'i budayinca bu oturumun WAL gorunumu
      bosalabilir (HeaderLsn = 2, yani "govde yok") ve tam tazeleme sonrasi
      FLSN kucuk kalir. Diskteki sayfalar ise daha YUKSEK LSN tasir: okuma
      `bayat` verir ve checkpoint WAL'i yanlis (kucuk) LSN'e kirpar.
      Olculen belirti: `wal_main header=2 written=2 tail=4024`, ardindan
      `EVdbHeap: yinelenen anahtar $0 (sayfa 1)`. `.gen` durabil LSN'i
      yalnizca fsync basarili olduktan sonra yazilir ve monotondur; diske
      inmis her sayfanin LSN'i ondan buyuk olamaz. Gorunum de en az bu
      tabana esitlenir (aksi halde okuma bayat sayfa gorur). }
    if FStore.DurableLsn > FStore.LSN then
      FStore.SetLSN(FStore.DurableLsn);
    if FStore.ViewLsn < FStore.LSN then
      FStore.SetViewLsn(FStore.LSN);
    { v3.17: dizin (Anahtar -> sayfa/slot) ESKI kalirsa yazma, baska
      surecin kullandigi sayfalari yeniden tahsis edip satirlari EZER
      (prochk yakaladi). Tam yolda dizin bastan kurulur. }
    if FHeap <> nil then
    begin
      { SKILL11 (W0 duzeltmesi): ACIK ISLEM YOKKEN (FInTxn = False) kalan
        bekleyen imgeler BU oturumun kendi spill ettigi kirli sayfalardir.
        Baska bir oturumun checkpoint'i paylasilan WAL'i budadiginda
        FWal.HasContent = 0 olur; yukaridaki apply blogu yalnizca
        HasContent = 1 iken calistigi icin InstallPending cagrilmaz ve
        FPendingCount > 0 kalir. Eski kosul (`FInTxn or (FPendingCount>0)`)
        bu durumda da fail-closed firlatiyordu; oysa ortada acik islem YOK.
        InstallPending yalnizca ONBELLEGE kurar: diske yazma, fsync ve WAL
        budama YAPMAZ (bkz. InstallPending yorumu). Bu yuzden acik islem
        yokken kurmak durabilite/atomiklik/izolasyonu ZAYIFLATMAZ; aksine
        bekleyen imge zaten OnMiss ile ayni bicimde geri gelecektir.
        Kurulmazsa FPendingCount kalici olarak sifirdan buyuk kalir ve her
        okuma tam tazelemeyi yeniden tetikleyip burada firla(t)irdi
        (olculen: s11c900 W0, 4 ardisik sr:tam/sr:bitti sonrasi istisna). }
      if FInTxn then
        raise EVdbPageEngine.Create(
          'baska bir surec commit etti; acik islem varken onbellek ' +
          'tazelenemez (islem kilidi tutulmamis)');
      if FPendingCount > 0 then
        InstallPending(True);
      FHeap.Open;
    end;
    { Yabanci commit/checkpoint sonrasi tam tazeleme: gorunur veri degismis
      olabilir; sayfa zone-map onbellegi gibi DataStamp'e bagli hizli
      yollar bayat damgayla eski min/max kullanmasin. }
    NextDataStamp;
    { SKILL9 (Fix 2b): ust katmana (SQL sema onbellegi) HABER VER. Tam
      tazeleme onbellekteki TUM cerceveleri attigi icin sema sayfasi da
      yeniden diskten okunur; sema katmani kendi FTables kopyasini
      tazelemezse diskteki yeni tablolar ("lc" gibi) katalogdan dusmus
      gorunur ve GuardSchemaLoss DDL'i hakli olarak reddeder. Geri cagrim
      MOTOR KILITLERI ALTINDA calisir: yalnizca bir BAYRAK kurmali; I/O,
      kilit alma veya istisna YASAK (burada yalnizca atesleriz). }
    if Assigned(FOnFullRefresh) then
      FOnFullRefresh(FOnFullRefreshUser);
    Exit;
  end;

  { ---- artimsal yol ----
    Yalnizca ViewLsn'den SONRAKI cerceveler uygulanir. InstallPage yerlesik
    cerceveyi yerinde tazeler, olmayani kurar; bayat cerceve kalmaz. }
  if FWal.HasContent then
  begin
    { v3.29 — TAZELEMEDE CHECKPOINT KALDIRILDI (olculen: 6,65 -> 1,05 ms).
      NEDEN GUVENLI:
        * Uygulanan cerceveler WAL'de ve WAL commit'te fsync edilmis durumda;
          yani bu sayfalar icin tek durabil kaynak WAL'dir, dosya degil.
        * InstallPage(AViewOnly) yalniz onbellege kurar. Guncel sayfalarda
          dosyadaki surum zaten yazanin commit'imajidir. YENI sayfalar
          (dosyada olmayanlar) kirli isaretlenir; fiziksel buyume + yazma
          bir sonraki Flush'te GrowTo ile yapilir.
        * WAL sinirsiz buyumez: her commit MaybeCheckpoint'i cagirir ve
          8 MB'ta Checkpoint(True) WAL'i budar; budama once FStore.Flush(True)
          ile TUM dosyayi fsync eder. v3.44: sert tavan (`WalMaxBytes`,
          varsayilan 64 MB) ayrica `DoCommit` icinde zorlanir; budama
          ertelense bile tavanı asan bir commit `ecLimit` ile reddedilir.
        * Pending imajlar yalniz onbellege kurulur (InstallPending). }
    FWal.Recover(ApplyRecoveredView, st, FRecoverLimit, FStore.ViewLsn, True);
    SetWalStats(st);
    if st.Commits > 0 then
    begin
      if st.AppliedLsn > FStore.LSN then
        FStore.SetLSN(st.AppliedLsn);
      { SKILL9 (Fix 9i): gorunum yalnizca GERCEKTEN uygulanan commit'lerin
        en buyugune esitlenir (AppliedLsn). WrittenLsn commit kaydi
        okunmamis cerceveleri de kapsayabilir; gorunumu onlarin otesine
        tasimak o commit'leri sonsuza kadar atlatir. }
      FStore.SetViewLsn(st.AppliedLsn);
    end;
    InstallPending(True);
    { v3.17: dizin bayat kalirsa yazma satir EZER. v3.31: tam tarama yerine
      yalnizca DEGISEN sayfalar yeniden indesklenir (O(delta), DB boyundan
      bagimsiz). Yalnizca gercekten uygulanan cerceve varsa gerekir. }
    if (FHeap <> nil) and (st.Frames > 0) then
    begin
      if FInTxn then
        raise EVdbPageEngine.Create(
          'baska bir surec commit etti; acik islem varken onbellek ' +
          'tazelenemez (islem kilidi tutulmamis)');
      if FPendingCount > 0 then
        InstallPending(True);
      FHeap.ReindexPages(FWal.AppliedPages);
    end;
  end;
  { Tam yoldaki taban senkronizasyonu (SKILL9 Fix 9m): checkpoint budamasi
    basligi one tasimis olabilir; gorunum/durabil taban asla geride kalmaz. }
  if FStore.LSN < FWal.HeaderLsn then
    FStore.SetLSN(FWal.HeaderLsn);
  if FStore.DurableLsn > FStore.LSN then
    FStore.SetLSN(FStore.DurableLsn);
  if FStore.ViewLsn < FStore.LSN then
    FStore.SetViewLsn(FStore.LSN);
  NextDataStamp;
  if Assigned(FOnFullRefresh) then
    FOnFullRefresh(FOnFullRefreshUser);
end;

procedure TVdbPageEngine.Open(ACreate: Boolean; AReadOnly: Boolean;
  ABusyMs: Integer);
var
  st: TVdbWalStats;
  tPrev, tNow: Int64;

  procedure Mark(Stage: Integer);
  begin
    if not Assigned(VdbOpenProbe) then Exit;
    tNow := OpenNowUs;
    VdbOpenProbe(Stage, tNow - tPrev);
    tPrev := tNow;
  end;

begin
  if Assigned(VdbOpenProbe) then tPrev := OpenNowUs;
  FStore.Trace('eng:store');
  FStore.OpenEx(ACreate, AReadOnly, ABusyMs);
  Mark(VDB_OPEN_PROBE_STORE);
  { v3.31 (C/6): surecler arasi grup fsync. `.gen`'deki durabil LSN ile
    baslat; boylece acilista fazladan fsync yapilmaz. }
  FDurableLsn := FStore.DurableLsn;
  if FStore.Encrypted then
    FWal.SetEncryptionKey(FStore.Key, FStore.Salt);
  FStore.Trace('eng:wal');
  { SKILL22 §1 (P1-C): WAL kimlik okumasi cagiranin bekleme politikasini
    KULLANIR. Onceden sabit ~100 ms idi; 5000 ms busy ile acilan eszamanli
    yazici yine de kimlik hatasi aliyordu. }
  FWal.SetBusyTimeoutMs(ABusyMs);
  FWal.Open(AReadOnly);
  Mark(VDB_OPEN_PROBE_WAL);
  FStore.OnSpill := OnSpill;
  FStore.OnMiss := OnMiss;
  { SKILL9 (Fix 9aa): serbest birakma guvenlik kancasi. }
  FStore.OnFreeSafe := FreeIsSafe;
  { v3.16: cok surec — baska bir surec commit edince WAL gorunumunu tazele. }
  FStore.OnRefreshed := StoreRefreshed;

  { v3.16: SURECLER ARASI COK YAZARLILIK. Acilis islemleri (WAL kurtarma,
    sayfa yazimi, fsync, WAL budama, yukseltme) YAZAR; Windows'ta paylasimli
    kilit altinda yazma yapilamaz. Bu yuzden yazan oturumda acilis TAM kilit
    altinda yapilir, sonunda paylasimliya inilir. }
  if not AReadOnly then
  begin
    FStore.Trace('eng:acq');
    FStore.AcquireWriteOpen;
  end
  else
  begin
    { v3.18: SALT-OKUNUR acilis da PAYLASIMLI kilit altinda yapilir. Once RO
      oturum kilidi oturum boyu tuttugu icin bu gerekmiyordu gorunuyordu;
      artik kilit ifade basina oldugu icin acilis (WAL imajlari, `.odb.idx`
      yuklemesi, heap dizini) kilitsiz kalirdi ve tam o anda commit eden bir
      yazarla yarisa girip YARIM/ESKI goruntu okuyabilirdi. Acilis bitince
      birakilir; RO oturum diske yine hicbir sey yazmaz. }
    FStore.Trace('eng:acq');
    FStore.AcquireRead;
  end;
  try
    FStore.Trace('eng:recover');
    if FWal.HasContent then
    begin
      if AReadOnly then
      begin
      { v3.2: salt-okunur kurtarma. Cerceveler DISKE YAZILMAZ; depo
        katmaninda bellek imaji olarak tutulur ve okuma oradan karsilanir. }
      FWal.Recover(ApplyReadOnly, st, FRecoverLimit);
      SetWalStats(st);
      { v3.31: gorunum LSN'i kurtarilan son commit. RO oturum diske yazmaz.
        SKILL9 (Fix 9i): AppliedLsn - uygulanmis commit'lerin en buyugu. }
      if st.Commits > 0 then
        FStore.SetViewLsn(st.AppliedLsn);
      FHeap := TVdbHeap.Create(FStore);
      FIdxUsed := False;
      FIdxErr := '';
      if not FHeap.TryLoadIdx(FPath + '.idx', FIdxErr) then
        FHeap.Open
      else
        FIdxUsed := True;
      SetInTxn(False);
      ClearPending;
      { SKILL9 (Fix 2h-b): bu dal `Exit` ile erken cikar; asagidaki ortak
        durabil-LSN tabani calismaz. WAL'de TAMAMLANMIS commit varsa gorunum
        zaten o commit'in LSN'indedir (izolasyon: daha yeni bir commit'in
        sayfalari okunmamali), o yuzden taban UYGULANMAZ. Commit yoksa
        gorunum basliktaki eski LSN'de kalirdi ve baska oturumun checkpoint
        ettigi sayfa bayat gorunurdu; bu durumda taban guvenlidir cunku
        disktaki durum durabil durumun ta kendisidir. }
      if st.Commits = 0 then
      begin
        FDurableLsn := FStore.DurableLsn;
        if (FDurableLsn <> 0) and (FStore.ViewLsn < FDurableLsn) then
          FStore.SetViewLsn(FDurableLsn);
      end;
      Mark(VDB_OPEN_PROBE_RECOVER);
      Mark(VDB_OPEN_PROBE_HEAP);
      Mark(VDB_OPEN_PROBE_FINISH);
      Exit;
    end;
    FWal.Recover(ApplyRecovered, st, FRecoverLimit);
    SetWalStats(st);
    { v3.31 LSN ESITLEME — GIZLI KUSUR (SetLSN hicbir yerde cagirilmiyordu):
      Onbellek dolu bir WAL uzerinde acildiginda meta sayfadaki LSN,
      son commit'in LSN'inde KALIYORDU (veri-yalniz commit'ler meta cercevesi
      yazmaz). Sonra `Truncate(FStore.LSN)` o eski LSN'de kesiyor ve NextLSN
      geride kalan degerden Inc ederek LSN YENIDEN KULLANIMI yaratiyordu.
      Kurtarma sonrasi FLSN, gercek son commit LSN'ine esitlenir. }
    if st.Commits > 0 then
      FStore.SetLSN(FWal.WrittenLsn);
    if st.Frames > 0 then
      FStore.Flush(True);
  end;
  { SKILL9 (Fix 2h) - ACILISTA GORUNUM TABANI. Belirti: cok yazarli
    yukte `VdbOpenWithBusyTimeout` ara sira
    `EVdbPageStale: sayfa N bayat: disk LSN X > gorunum LSN Y` ile
    dusuyordu (olculdu: bench_scale S8, 'acilis: sayfa 56 bayat:
    disk LSN 734 > gorunum LSN 709'). Kok neden: acilis basligi (meta
    sayfa) okundugunda baska bir oturumun checkpoint'i veri sayfalarini
    ZATEN yazmis, basligi henuz ilerletmemis olabiliyor. `.gen` durabil
    LSN'i yalnizca fsync BASARILI olduktan sonra yazilir ve monotondur;
    dolayisiyla diske inmis her sayfanin LSN'i bu degerden buyuk olamaz.
    Gorunum (ve FLSN) en az durabil LSN'e esitlenir. Bu bir GEVSETME
    degildir: durabil LSN'in ustundeki sayfalar hala `CheckFreshRead` ile
    reddedilir. FLSN'i de esitlemek zorunludur; aksi halde yeni commit
    daha kucuk bir LSN uretir ve LSN monotonlugu bozulur.
    ONEMLI (2h-b): bu taban `if FWal.HasContent` blogunun ICINDE
    OLAMAZ. Baska oturumun checkpoint'i WAL'i BUDADIGINDA yeni oturum
    BOS WAL ile acilir; blok atlanirsa gorunum basliktaki eski LSN'de
    kalir ve heap taramasi checkpoint'in yazdigi sayfayi bayat gorur.
    Olculen ariza tam olarak bu durumdu (ayni LSN'ler tekrarlandi:
    disk 734 > gorunum 709). Bu yuzden taban kurtarma blogunun DISINDA,
    hem bos hem dolu WAL icin uygulanir.
    Salt-okunur oturumda FLSN degistirilmez (RO diske yazmaz, meta
    kirletilmez); yalnizca gorunum durabil LSN'e kadar ilerletilir. }
  FDurableLsn := FStore.DurableLsn;
  if AReadOnly then
  begin
    if (FDurableLsn <> 0) and (FStore.ViewLsn < FDurableLsn) then
      FStore.SetViewLsn(FDurableLsn);
  end
  else
  begin
    if (FDurableLsn <> 0) and (FStore.LSN < FDurableLsn) then
      FStore.SetLSN(FDurableLsn);
    if FStore.ViewLsn < FStore.LSN then
      FStore.SetViewLsn(FStore.LSN);
  end;
  Mark(VDB_OPEN_PROBE_RECOVER);

  FStore.Trace('eng:heap');
  FHeap := TVdbHeap.Create(FStore);
  FIdxUsed := False;
  FIdxErr := '';
  { Acilis hizlandirmasi: `.odb.idx` taze ve saglamsa tarama atlanir.
    Herhangi bir uyumsuzlukta tam tarama yapilir; veri kaybi olmaz. }
  if not FHeap.TryLoadIdx(FPath + '.idx', FIdxErr) then
    FHeap.Open
  else
    FIdxUsed := True;
  Mark(VDB_OPEN_PROBE_HEAP);

  { Kurtarma sonrasi temiz bir taban: her sey diskte ve fsync'li. }
  FStore.Trace('eng:flush');
  if FWal.HasContent then
  begin
    FStore.Flush(True);
    FWal.Truncate(FStore.LSN);
  end;
  finally
    FStore.Trace('eng:rel');
    if not AReadOnly then
      FStore.ReleaseWrite
    else
      FStore.ReleaseRead;
  end;
  Mark(VDB_OPEN_PROBE_FINISH);
  SetInTxn(False);
  ClearPending;
end;

procedure TVdbPageEngine.SaveIdx;
var
  tags: TVdbIdxTagArray;
begin
  if FHeap = nil then Exit;
  SetLength(tags, 0);
  if Assigned(FOnTagSummary) then
    FOnTagSummary(tags);
  try
    FHeap.SaveIdx(FPath + '.idx', tags);
  except
    { idx istege bagli: yazilamazsa acilis yalniz yavaslar. }
  end;
end;

function TVdbPageEngine.GetIdxTagsValid: Boolean;
begin
  if FHeap = nil then Result := False
  else Result := FHeap.IdxTagsValid;
end;

function TVdbPageEngine.IdxTags: TVdbIdxTagArray;
begin
  if FHeap = nil then SetLength(Result, 0)
  else Result := FHeap.IdxTags;
end;

procedure TVdbPageEngine.DropSideFiles(ACheckpointOk: Boolean);
var
  idxPath, walPath: string;
  walBytes: Int64;
begin
  { Checkpoint yapilmadiysa (kilit alinamadi / hata) HICBIR yan dosyaya
    dokunma: veri WAL'de olabilir. }
  if not ACheckpointOk then Exit;

  { v3.36 DUZELTME (olculen veri kaybi, BR14/BR17/BR18): ayni surecte AYNI
    dosyaya acik BASKA bir oturum varsa yan dosyalara DOKUNMA. `.wal`i
    silmek o oturumun ACIK tutamagini yetim birakir: sonraki commit'ler
    yeni dosyaya degil silinmis inode'a yazilir, o oturumun checkpoint'i
    kendi gorunumunu tazeleyemez ve iki oturum birbirinin ONAYLI sayfalarini
    ezer (olcum: ikinci oturumun 6/12 satiri yok oldu). `.idx` icin de ayni
    kural: canli oturumun onbellek dosyasi ayaklarinin altindan cekilmez.
    Tek oturum kurali bozulmaz; dosya yalnizca GERCEKTEN son oturumda gider. }
  if FStore.OtherOpenSessions > 0 then Exit;

  { 1) `.idx` — yalnizca acilis onbellegi. Veri degil. }
  idxPath := FPath + '.idx';
  if FKeepIdxOnClose then
    SaveIdx                     { hizli acilis isteyen acikca istedi }
  else
    SysUtils.DeleteFile(idxPath);

  { 2) `.wal` — yalnizca BOS ise silinir. Bosluk olcusu dosya boyutudur:
    checkpoint sonrasi WAL yalnizca baslik sayfasidir; herhangi bir cerceve
    kaldiysa dosya daha buyuktur ve SILINMEZ. }
  if not FDropWalOnClose then Exit;
  walPath := FPath + '.wal';
  if not FileExists(walPath) then Exit;
  try
    walBytes := VDbFileBytes(walPath);
  except
    Exit;
  end;
  if walBytes > VDB_PAGE_SIZE then Exit;
  SysUtils.DeleteFile(walPath);
end;

procedure TVdbPageEngine.Close;
var
  closeOk: Boolean;
begin
  { SKILL23 §6 (Valgrind): salt-okunur kapanista asagidaki `if not ReadOnly`
    dalina girilmedigi icin closeOk baslatilmamis kaliyordu ve satir 1162'de
    okunuyordu (dji/oom Valgrind: Conditional jump depends on uninitialised
    value). Varsayilan False: RO oturumda checkpoint kosmaz, closeOk=True
    yalniz basarili checkpoint dalinda atanir. }
  closeOk := False;
  if FHeap = nil then Exit;
  if FInTxn then
    Commit(True);
  { Kapanista tam checkpoint: veri dosyasi guncel, WAL bos.
    v3.2: salt-okunur oturum checkpoint YAPMAZ (yazma yok).

    v3.18 DUZELTME — VERI KAYBI (olculdu: prochk kosu 20, 40 satir kayboldu).
    ONCEDEN burada kilitsiz ve TAZELEMESIZ checkpoint yapiliyordu. Iki yazar
    surec varsa: A commit edip kapanirken once B commit etmisse, A'nin
    BELLEGI hala bayat (B'nin cerceveleri yalniz WAL'de). A bayat sayfalari
    .odb'ye yazip WAL'i KENDI bayat LSN'inde kesiyordu -> B'nin onaylanmis
    commit'i yok oluyordu. Artik checkpoint TAM kilit altinda ve TAZE
    onbellekle yapilir: AcquireDataWrite once RefreshIfStaleForce calistirir
    (varsa WAL cerceveleri uygulanir, heap dizini yeniden kurulur), sonra
    yazim + budama guvenli olur.
    Kilit ALINAMAZSA checkpoint ATLANIR: veri WAL'de durur, acilista kurtarilir.
    Veri kaybina tercih edilen bilincli secim (bkz. Oncelik 1). }
  if not ReadOnly then
  begin
    closeOk := False;
    try
      { SKILL9 (Fix 9ao) KILIT SIRASI: `.gen` rezervasyonu ONCE, veri kilidi
        SONRA (bkz. AcquireWrite/Commit). Burada once yalniz AcquireDataWrite
        alinip Checkpoint icinde rezervasyon istenirse sira ters olur ve
        rezervasyonu tutan bir yazarla karsilikli kilitlenme olusur. }
      if not FStore.TryAcquireWriteHold then
        FStore.AcquireWriteHold;
      try
        FStore.AcquireDataWrite;
        try
          Checkpoint(True);
          { v3.32 TEK DOSYA: WAL tutamacini KILIT ALTINDA kapat. Windows'ta
            acik tutamak varken DeleteFile basarisiz olur; ayrica kapanis
            ile ayni anda baska bir surec WAL'e yazamasin. FWal.Close
            idempotenttir (asagida tekrar cagrilir). }
          if FWal <> nil then
            FWal.Close;
          DropSideFiles(True);
          closeOk := True;
        finally
          FStore.ReleaseDataWrite;
        end;
      finally
        FStore.ReleaseWriteHold;
      end;
    except
      { Kapanis zinciri kirilmaz. Kilit alinamadiysa checkpoint ATLANIR:
        onaylanmis veri WAL'de kalir ve bir sonraki acilista kurtarilir.
        Veri kaybina tercih edilen bilincli secim (Oncelik 1).
        Bu yolda yan dosyalara DOKUNULMAZ (DropSideFiles cagrilmaz). }
      closeOk := False;
    end;
  end;
  FStore.OnSpill := nil;
  FStore.OnMiss := nil;
  FStore.OnFreeSafe := nil;
  ClearPending;
  FreeAndNil(FHeap);
  { v3.32 TEK DOSYA: `.gen` temizligini store yapar cunku silme, tam
    kilit hala bizdeyken yapilmalidir (store.Close icinde). Checkpoint
    atlandiysa (closeOk=False) `.gen` KORUNUR: sonraki acilis onu okur. }
  FStore.DropGenOnClose := FDropGenOnClose and closeOk;
  FStore.Close;
  if FWal <> nil then
    FWal.Close;
end;

procedure TVdbPageEngine.DebugFireCrashPoint(AStage: Integer);
begin
  CrashPoint(AStage);
end;

procedure TVdbPageEngine.CrashPoint(AStage: Integer);
begin
  if (FCrashAtStage = 0) or (FCrashAtStage <> AStage) then Exit;
  if Assigned(FOnCrashPoint) then
    FOnCrashPoint();
  { Kanca yoksa ya da kanca geri donduyse: enjeksiyon amacina ulasmadi.
    Sessizce devam etmek "cokme testi gecti" yanilsamasi verirdi. }
  raise EVdbPageEngine.CreateFmt(
    'cokme enjeksiyonu: %d. asamada kanca islemi sonlandirmadi', [AStage]);
end;

procedure TVdbPageEngine.SimulateCrash;
begin
  SetInTxn(False);
  if FStore <> nil then
  begin
    FStore.OnSpill := nil;
    FStore.OnMiss := nil;
  end;
  ClearPending;
  FreeAndNil(FHeap);
  if FStore <> nil then
    FStore.CloseNoFlush;
  if FWal <> nil then
    FWal.Close;
end;

procedure TVdbPageEngine.DebugFailRecovery(AValue: Boolean);
begin
  FDebugFailRecovery := AValue;
end;

procedure TVdbPageEngine.DebugSetLegacyCheckpointBase(AValue: Boolean);
begin
  FDebugLegacyCpBase := AValue;
end;

procedure TVdbPageEngine.DebugLastCheckpoint(out ABase, AHdr, AView,
  AWritten: LongWord);
begin
  ABase := FDebugLastCpBase;
  AHdr := FDebugLastCpHdr;
  AView := FDebugLastCpView;
  AWritten := FDebugLastCpWritten;
end;

procedure TVdbPageEngine.SetOnFullRefresh(AEvent: TVdbFullRefreshEvent;
  AUser: Pointer);
begin
  FOnFullRefresh := AEvent;
  FOnFullRefreshUser := AUser;
end;

procedure TVdbPageEngine.EnsureUsable;
begin
  if FPoisoned then
    raise EVDbException.Create(ecInvalidState,
      'motor POISONED (kurtarma basarisiz): ' + FPoisonReason);
end;

procedure TVdbPageEngine.RecoverAfterDurabilityFailure;
var
  st: TVdbWalStats;
begin
  if FStore = nil then Exit;
  if FStore.ReadOnly then Exit;
  { Sprint C (4.2): kurtarma basarisiz olursa motor kullanilamaz duruma
    gecer. Once POISONED isaretlenir; butunluk garanti edilemedigi icin
    sonraki okuma/yazma ecInvalidState ile reddedilir. Hata yutulmaz. }
  try
    { Sprint C (4.2) test kancasi. }
    if FDebugFailRecovery then
      raise EVDbException.Create(ecIOError,
        'kurtarma hatasi (test kancasi)');
    RecoverAfterDurabilityFailureCore;
  except
    on E: Exception do
    begin
      FPoisoned := True;
      FPoisonReason := E.ClassName + ': ' + E.Message;
      raise;
    end;
  end;
end;

procedure TVdbPageEngine.RecoverAfterDurabilityFailureCore;
var
  st: TVdbWalStats;
begin
  { 1) Bellekteki imajlar (basarisiz commit'in sayfalari dahil) gecersiz:
    WAL o bolumu geri kirpti. Diskteki durabil taban yeniden yuklenir. }
  FStore.DiscardView;
  ClearPending;
  SetInTxn(False);
  { 1b) v3.41 / disk_full DF8 (olculen hayalet satir): basarisiz commit'in
    cerceveleri WAL'in BELLEK tamponunda kalir -- Commit, cagiran tekrar
    deneyebilsin diye bilerek korur. Onbellek bosaltildigi icin sonraki
    okumalar OnMiss kancasiyla TAM O tampondan karsilanir; yani durabil
    OLMAYAN satirlar ayni oturumda gorunur (COMMIT hata verse bile
    COUNT(*) artiyordu). Tampon burada temizlenir: gorunum yalniz
    diskteki durabil tabandan kurulur. }
  if FWal <> nil then
    FWal.Rollback;
  { 2) WAL'de KALAN (durabil) kayitlari bastan uygula. Aynen Open yolundaki
    gibi: MinLSN = 0, artimsal degil. Uygulanan imajlar onbellekte KIRLI
    kalir; sonraki checkpoint onlari dosyaya yazar. }
  if FWal.HasContent then
  begin
    FWal.Recover(ApplyRecoveredView, st, 0, 0, False);
    { SKILL29: FWrittenLsn fsync hatasindan sonra bilerek geri cekilmez
      (eszamanli bekleyen AwaitDurable erken cikmasin). Ama burada uygulanan
      gorunumun LSN'i GERCEKTEN uygulanan commit'lerin en buyugudur; WrittenLsn
      yazilmamis/geri kirpilmis bir commit'i gosterirse Store.LSN ve disk
      sayfalari 203 ile damgalanip meta 202'de kalir; yeniden acilista
      EVdbPageStale (disk LSN > gorunum LSN) olusur (olculen: WSL S29-4). }
    if (st.Commits > 0) and (st.AppliedLsn > FStore.LSN) then
      FStore.SetLSN(st.AppliedLsn);
  end;
  FStore.SetViewLsn(FStore.LSN);
  { 3) Heap dizini bellekte eski (hayalet) satirlari tasiyordu; durabil
    gorunumden yeniden kurulur. }
  FreeAndNil(FHeap);
  FHeap := TVdbHeap.Create(FStore);
  FIdxUsed := False;
  FIdxErr := '';
  FHeap.Open;
  { Sprint C (4.2): kurtarma BASARILI olduysa motor yeniden kullanilabilir
    olmalidir. FSyncErr basarisiz fsync'ten kalmisti ve her yeni
    AwaitDurable'i aninda hataya dusuruyordu; durabil LSN onbellegi de
    diskteki durabil tabana cekilir. }
  FSyncCs.Enter;
  try
    FSyncErr := '';
    FDurableLsn := FStore.DurableLsn;
  finally
    FSyncCs.Leave;
  end;
end;

{ ------------------------------------------------------------ WAL kancalari }

function TVdbPageEngine.PendingIndex(PageNo: LongWord): Integer;
begin
  if FPendingIdx.TryGetValue(PageNo, Result) then
    Exit;
  Result := -1;
end;

procedure TVdbPageEngine.AddPending(PageNo: LongWord; P: PVdbPage);
var
  i: Integer;
begin
  i := PendingIndex(PageNo);
  if i >= 0 then
  begin
    Move(P^, FPending[i].Data^, VDB_PAGE_SIZE);
    { SKILL9 (Fix 9z2) - OLCULEN SESSIZ KAYIP: damga KOSULSUZ yaziliyordu.
      Cerceve bir islem icinde damgalanmissa LSN'i NextLSN (FStore.LSN'den
      BUYUK) olabilir; kosulsuz yazim onu FStore.LSN'e DUSURUYORDU. Dusuk
      LSN'li pending imaj sonra monoton kural (Fix 9n) geregi "bayat"
      sayilip atiliyor ya da daha eski icerikle yeni cercevenin uzerine
      yaziliyordu. LSN SAYFA BASINA MONOTONDUR: damga yalnizca YUKARI
      cekilir, asla geri alinmaz. }
    if (PageNo <> VDB_HDR_PAGE) and
       (PageHdr(PVdbPage(FPending[i].Data))^.Magic = VDB_PAGE_MAGIC) and
       (PageHdr(PVdbPage(FPending[i].Data))^.LSN < FStore.LSN) then
    begin
      PageHdr(PVdbPage(FPending[i].Data))^.LSN := FStore.LSN;
      { LSN yukseltildi: eski CRC artik basligi kapsamiyor. Pending normalde
        muhurlenmeden tutulur; ancak WAL kurtarmasindan gelen muhurlu imaj
        burada damga yukseltilince yeniden muhurlenmezse acilis taramasi
        (Heap.Open) gibi acik PageVerify cagiran yollar CRC hatasi verir. }
      PageSeal(PVdbPage(FPending[i].Data));
    end;
    { CRC burada normalde hesaplanmaz: pending imaj yalniz surec ici
      tampondur. OnMiss ile cerceveye dondugunde Trusted isaretlenir
      (dogrulama atlanir); WAL'e yazarken AppendFrame, diske yazarken Flush
      PageSeal ile muhurler. Tahliye yolunda 4 KB CRC (yaklasik 2 us/sayfa)
      bosa gidiyordu. }
    FPending[i].Mark := FStore.TxnMarkOf(PageNo);
    Exit;
  end;
  if FPendingCount >= FPendingCap then
  begin
    if FPendingCap = 0 then FPendingCap := 64 else FPendingCap := FPendingCap * 2;
    SetLength(FPending, FPendingCap);
  end;
  i := FPendingCount;
  FPending[i].PageNo := PageNo;
  { Cerceve henuz tahliye edilmedi: islem isaretini oradan al. }
  FPending[i].Mark := FStore.TxnMarkOf(PageNo);
  GetMem(FPending[i].Data, VDB_PAGE_SIZE);
  Move(P^, FPending[i].Data^, VDB_PAGE_SIZE);
  { C-16 / Fix 9z2: damga CRC'den once; LSN SAYFA BASINA MONOTONDUR, bu
    yuzden yalniz YUKARI cekilir. Cerceve islem icinde NextLSN ile
    damgalanmis olabilir; kosulsuz yazim onu dusurur ve imaj sonradan
    "bayat" sayilip atilirdi (olculen kayip). Trunk/meta imajlarinda LSN
    alani yoktur; damga yalniz gercek VDbPage imajlarina yazilir. }
  if (PageNo <> VDB_HDR_PAGE) and
     (PageHdr(PVdbPage(FPending[i].Data))^.Magic = VDB_PAGE_MAGIC) and
     (PageHdr(PVdbPage(FPending[i].Data))^.LSN < FStore.LSN) then
  begin
    PageHdr(PVdbPage(FPending[i].Data))^.LSN := FStore.LSN;
    { Damga yukseltilince CRC tazelenir; aksi halde WAL kurtarmasindan gelen
      muhurlu imajin CRC'si baslikla uyumsuz kalir (Heap.Open PageVerify). }
    PageSeal(PVdbPage(FPending[i].Data));
  end;
  { Cerceveden tahliye aninda CRC BAYAT olabilir; pending surec ici
    tampondur, muhurleme WAL AppendFrame / Flush asamasinda yapilir. }
  Inc(FPendingCount);
  FPendingIdx.AddOrSetValue(PageNo, i);
end;

procedure TVdbPageEngine.ClearPending;
var
  i: Integer;
begin
  for i := 0 to FPendingCount - 1 do
    if FPending[i].Data <> nil then
    begin
      FreeMem(FPending[i].Data);
      FPending[i].Data := nil;
    end;
  FPendingCount := 0;
  if FPendingIdx <> nil then
    FPendingIdx.Clear;
end;

procedure TVdbPageEngine.OnSpill(PageNo: LongWord; P: PVdbPage);
begin
  { Kirli sayfa diske YAZILMAZ; WAL tamponuna alinir. Depo bu sayfayi
    onbellekten cikarir, sonraki okuma OnMiss ile buradan gelir. }
  AddPending(PageNo, P);
end;

{ SKILL9 (Fix 9aa): SERBEST BIRAKMA GUVENLIK DENETIMI.
  "Sayfada canli hucre kalmadi" karari bu oturumun onbellek gorunumunden
  verilir. Gorunum WAL'in yazilmis ucunun (WrittenLsn) GERISINDE kaldiysa,
  baska bir oturumun commit'i bu onbellege henuz UYGULANMAMISTIR; sayfa
  gercekte dolu olabilir. Bu durumda serbest birakma ERTELENIR: sayfa bos
  bir heap sayfasi olarak kalir, yalniz yer sizar - commit edilmis satirlar
  korunur. Gorunum yetistiginde (sonraki tazeleme/commit) karar yeniden
  verilir; o zaman "bos" bilgisi guvenilirdir.
  Olculen kayip: main thread CRUD + checkpoint, 20 kosuda 1 kez; yazici
  17870 commit, yeniden acilista 17834 - TEK ve BITISIK 36 satir, tum
  teshis sayaclari 0.
  ViewLsn = 0: gorunum henuz kurulmadi (dogrudan depo kullanimi) -> denetim
  yapilmaz. }
function TVdbPageEngine.FreeIsSafe(PageNo: LongWord): Boolean;
var
  g: QWord;
begin
  Result := True;
  if FStore.ReadOnly then Exit;
  { Fix 9ab: asil guvenilir olcut NESIL SAYACIDIR. WrittenLsn yalniz bu
    oturumun gordugu WAL ucunu bilir; baska bir surecin yeni commit'ini
    gormez (olcum: koruma hic tetiklenmedi, serbest_erteleme=0). ReadGen
    ise her commit'te ilerleyen paylasimli sayactir ve tek bellek
    erisimidir. Nesil FSigGen'den ileriyse bu oturumun gorunumu en az bir
    commit geridedir -> serbest birakma ERTELENIR. }
  g := FStore.ReadGen;
  if (g <> 0) and (g <> FStore.GenStamp) then
  begin
    Result := False;
    Exit;
  end;
  if FWal = nil then Exit;
  if FStore.ViewLsn = 0 then Exit;
  if FWal.WrittenLsn > FStore.ViewLsn then
    Result := False;
end;

function TVdbPageEngine.OnMiss(PageNo: LongWord; P: PVdbPage): Boolean;
var
  i: Integer;
begin
  i := PendingIndex(PageNo);
  if i < 0 then Exit(False);
  FStore.OnMissMark := FPending[i].Mark;
  Move(FPending[i].Data^, P^, VDB_PAGE_SIZE);
  { DIKKAT: imaj artik cercevede; pending'deki kopya BAYAT. Kalirsa
    Checkpoint onu daha yeni cerceve imajinin uzerine yazar (veri kaybi).
    Bu yuzden kaydi buradan dusur: pending ile cerceve asla ayni sayfayi
    ayni anda tutmaz. }
  FreeMem(FPending[i].Data);
  FPending[i].Data := nil;
  FPendingIdx.Remove(PageNo);
  Dec(FPendingCount);
  if i <> FPendingCount then
  begin
    FPending[i] := FPending[FPendingCount];
    { Swap-remove: tasinan kaydin indeksi degisti; hash'i duzelt. }
    FPendingIdx.AddOrSetValue(FPending[i].PageNo, i);
  end;
  Result := True;
end;

procedure TVdbPageEngine.ApplyRecovered(PageNo: LongWord; P: PVdbPage);
begin
  FStore.InstallPage(PageNo, P);
end;

{ v3.31 TAZELEME: yalnizca onbellege kurar, DISKE YAZMAZ. Tazeleme
  paylasimli kilit altinda calisir; yazma Windows'ta kilit ihlali
  (EWriteError) uretir. Imaj zaten WAL'de fsync'li. }
procedure TVdbPageEngine.ApplyRecoveredView(PageNo: LongWord; P: PVdbPage);
begin
  FStore.InstallPage(PageNo, P, True);
end;

procedure TVdbPageEngine.ApplyCheckpoint(PageNo: LongWord; P: PVdbPage);
var
  plsn: LongWord;
begin
  { SKILL31 §3: ayni checkpoint'te InstallPending bu sayfayi zaten diske
    yazdi. WAL cercevesinin LSN'i yazilan pending imajin LSN'inden kucuk/esit
    ve sayfa onbellekte degilse diskteki imaj daha yeni/esittir; ikinci kez
    yazmak (33 MB checkpoint'ta ~6700 sayfa) bosa is olur. Daha yeni bir WAL
    cercevesi (plsn < frame LSN), onbellekteki cerceve veya meta sayfasi bu
    atlamayi devre disi birakir; WAL/CRC/fsync/durabilite aynen korunur. }
  if FCheckpointTrack and (PageNo <> VDB_HDR_PAGE) and
     (PageHdr(P)^.Magic = VDB_PAGE_MAGIC) and
     FCheckpointPendLsn.TryGetValue(PageNo, plsn) and
     (PageHdr(P)^.LSN <= plsn) and not FStore.IsResident(PageNo) then
    Exit;
  FStore.InstallPageCheckpoint(PageNo, P);
end;

{ v3.2 salt-okunur: WAL cercevesini DISKE YAZMADAN bellek katmanina alir. }
procedure TVdbPageEngine.ApplyReadOnly(PageNo: LongWord; P: PVdbPage);
begin
  FStore.InstallReadOnlyPage(PageNo, P);
end;

{ ------------------------------------------------------------------- islem }

procedure TVdbPageEngine.RequireWritable;
begin
  { Sprint C (4.2): POISONED motor yazma kabul etmez. }
  EnsureUsable;
  if FStore = nil then
    raise EVdbPageEngine.Create('motor acik degil');
  if FStore.ReadOnly then
    raise EVdbPageEngine.Create(
      'salt-okunur veritabani: yazma yapilamaz (READONLY acilis)');
end;

function TVdbPageEngine.Insert(Key: QWord; const Value: TBytes): Boolean;
begin
  RequireWritable;
  Result := FHeap.Insert(Key, Value);
  if Result then SetInTxn(True);
end;

function TVdbPageEngine.Insert(Key: QWord; Data: PByte; DataLen: Integer): Boolean;
begin
  RequireWritable;
  Result := FHeap.Insert(Key, Data, DataLen);
  if Result then SetInTxn(True);
end;

function TVdbPageEngine.Update(Key: QWord; const Value: TBytes): Boolean;
begin
  RequireWritable;
  Result := FHeap.Update(Key, Value);
  if Result then SetInTxn(True);
end;

function TVdbPageEngine.Update(Key: QWord; Data: PByte; DataLen: Integer): Boolean;
begin
  RequireWritable;
  Result := FHeap.Update(Key, Data, DataLen);
  if Result then SetInTxn(True);
end;

function TVdbPageEngine.PutWithOld(Key: QWord; Data: PByte; DataLen: Integer;
  out Inserted: Boolean; out OldValue: TBytes): Boolean;
begin
  RequireWritable;
  Result := FHeap.PutWithOld(Key, Data, DataLen, Inserted, OldValue);
  if Result then SetInTxn(True);
end;

function TVdbPageEngine.Delete(Key: QWord): Boolean;
begin
  RequireWritable;
  Result := FHeap.Delete(Key);
  if Result then SetInTxn(True);
end;

function TVdbPageEngine.DeleteWithOld(Key: QWord; out Value: TBytes): Boolean;
begin
  RequireWritable;
  Result := FHeap.DeleteWithOld(Key, Value);
  if Result then SetInTxn(True);
end;

procedure TVdbPageEngine.BatchGetFlat(const Keys: array of QWord;
  var Buf: TBytes; var Offs: array of Integer; var Lens: array of Integer;
  var HintPages: array of LongWord; var HintSlots: array of Integer);
begin
  EnsureUsable;
  FHeap.BatchGetFlat(Keys, Buf, Offs, Lens, HintPages, HintSlots);
end;

procedure TVdbPageEngine.BatchPatchGetFlat(const Keys: array of QWord;
  const InPages: array of LongWord; const InSlots: array of Integer;
  PatchFn: TVdbRowPatchFunc; ColIdx: Integer; SetMode: Boolean;
  Op: Char; Operand: Int64; var Buf: TBytes;
  var Offs: array of Integer; var Lens: array of Integer;
  var HintPages: array of LongWord; var HintSlots: array of Integer;
  out Changed: Integer; out Ok: Boolean);
begin
  EnsureUsable;
  FHeap.BatchPatchGetFlat(Keys, InPages, InSlots, PatchFn, ColIdx, SetMode,
    Op, Operand, Buf, Offs, Lens, HintPages, HintSlots, Changed, Ok);
end;

procedure TVdbPageEngine.BatchLocate(const Keys: array of QWord;
  var Pages: array of LongWord; var Slots: array of Integer);
begin
  EnsureUsable;
  FHeap.BatchLocate(Keys, Pages, Slots);
end;

procedure TVdbPageEngine.BatchLocateDir(const Keys: array of QWord;
  var Pages: array of LongWord; var Slots: array of Integer;
  var Dirs: array of LongWord);
begin
  EnsureUsable;
  FHeap.BatchLocateDir(Keys, Pages, Slots, Dirs);
end;

procedure TVdbPageEngine.BatchDeleteWithOld(const Keys: array of QWord;
  var Deleted: array of Boolean; var OldBuf: TBytes;
  var OldUsed: Integer; var OldOffs: array of Integer;
  var OldLens: array of Integer);
var
  i: Integer;
  any: Boolean;
begin
  RequireWritable;
  FHeap.BatchDeleteWithOld(Keys, Deleted, OldBuf, OldUsed, OldOffs, OldLens);
  any := False;
  for i := 0 to High(Deleted) do
    if Deleted[i] then
    begin
      any := True;
      Break;
    end;
  if any then SetInTxn(True);
end;

procedure TVdbPageEngine.BatchDeleteWithOldHinted(const Keys: array of QWord;
  var Deleted: array of Boolean; var OldBuf: TBytes;
  var OldUsed: Integer; var OldOffs: array of Integer;
  var OldLens: array of Integer; const HintPages: array of LongWord;
  const HintSlots: array of Integer; const HintDirs: array of LongWord);
var
  i: Integer;
  any: Boolean;
begin
  RequireWritable;
  FHeap.BatchDeleteWithOldHinted(Keys, Deleted, OldBuf, OldUsed, OldOffs,
    OldLens, HintPages, HintSlots, HintDirs);
  any := False;
  for i := 0 to High(Deleted) do
    if Deleted[i] then
    begin
      any := True;
      Break;
    end;
  if any then SetInTxn(True);
end;

procedure TVdbPageEngine.BatchPutWithOld(const Keys: array of QWord;
  const DataPtrs: array of PByte; const DataLens: array of Integer;
  var Done: array of Boolean; var Inserted: array of Boolean;
  var OldBuf: TBytes; var OldUsed: Integer;
  var OldOffs: array of Integer; var OldLens: array of Integer;
  var HintPages: array of LongWord; var HintSlots: array of Integer;
  var HintDirs: array of LongWord; const KnownNew: Boolean = False);
var
  i: Integer;
  any: Boolean;
begin
  RequireWritable;
  FHeap.BatchPutWithOld(Keys, DataPtrs, DataLens, Done, Inserted, OldBuf,
    OldUsed, OldOffs, OldLens, HintPages, HintSlots, HintDirs, KnownNew);
  any := False;
  for i := 0 to High(Done) do
    if Done[i] then
    begin
      any := True;
      Break;
    end;
  if any then SetInTxn(True);
end;

function TVdbPageEngine.TryGet(Key: QWord; out Value: TBytes): Boolean;
begin
  { Sprint C (4.2): POISONED motorda okuma da reddedilir. }
  EnsureUsable;
  Result := FHeap.TryGet(Key, Value);
end;

function TVdbPageEngine.Contains(Key: QWord): Boolean;
begin
  EnsureUsable;
  Result := FHeap.Contains(Key);
end;

procedure TVdbPageEngine.FillContainsMissing(const Keys: array of QWord;
  var Flags: array of Boolean; Count: Integer);
begin
  EnsureUsable;
  FHeap.ContainsMissing(Keys, Flags, Count);
end;

procedure TVdbPageEngine.ScanAll(Cb: TVdbHeap.TScanProc);
begin
  EnsureUsable;
  FHeap.ScanAll(Cb);
end;

procedure TVdbPageEngine.ScanAllRaw(Cb: TVdbHeap.TScanRawProc);
begin
  EnsureUsable;
  FHeap.ScanAllRaw(Cb);
end;

procedure TVdbPageEngine.ScanAllRawPaged(Cb: TVdbHeap.TScanRawPageProc;
  Skip: PByte; SkipCount: Integer);
begin
  EnsureUsable;
  FHeap.ScanAllRawPaged(Cb, Skip, SkipCount);
end;

function TVdbPageEngine.GetCount: Integer;
begin
  EnsureUsable;
  if FHeap = nil then Result := 0 else Result := FHeap.Count;
end;

function TVdbPageEngine.Stats: TVdbHeapStats;
begin
  EnsureUsable;
  Result := FHeap.Stats;
end;

function TVdbPageEngine.Commit(DoSync: Boolean): Boolean;
var
  syncLsn: LongWord;
begin
  EnsureUsable;
  { v3.19: eski sozlesme korunur — Commit(True) yazar VE bekler. }
  { v3.21: TEK fsync. Onceden DoCommit(True) FWal.Commit(True) uzerinden
    stream'i flush ediyor, ardindan AwaitDurable -> SyncDurable AYNI dosyayi
    ikinci kez flush ediyordu (commit basina iki FlushFileBuffers). }
  Result := DoCommit(False, syncLsn);
  if DoSync and Result then
  begin
    CrashPoint(VDB_CRASH_STAGE_COMMIT_PRE_SYNC);
    AwaitDurable(syncLsn);
    CrashPoint(VDB_CRASH_STAGE_COMMIT_POST_SYNC);
  end;
end;

function TVdbPageEngine.CommitNoSync(out ASyncLsn: LongWord): Boolean;
begin
  EnsureUsable;
  { v3.19: yazar, fsync etmez. Durabilite cagiranin sorumlulugunda. }
  Result := DoCommit(False, ASyncLsn);
  { SKILL2 §19.2: commit kaydi WAL'e yazildi, fsync YOK. Bu noktada olum
    commit kaybina yol acabilir (kabul); tutarsizlik YASAK. }
  if Result then
    CrashPoint(VDB_CRASH_STAGE_COMMIT_PRE_SYNC);
end;

procedure TVdbPageEngine.AwaitDurable(ALsn: LongWord);
var
  a0: Int64;
begin
  a0 := OpenNowUs;
  AwaitDurableInner(ALsn);
  Inc(FAwaitDurableUs, OpenNowUs - a0);
end;

procedure TVdbPageEngine.AwaitDurableInner(ALsn: LongWord);
var
  target: LongWord;
  leader: Boolean;
  err: string;
  shared: LongWord;
begin
  { v3.19 GRUP COMMIT: TEK fsync, cok commit.
    Neden grup: olculen tek fsync bedeli 0,32 ms; commit basina bu bedeli
    odemek paralel yazimi serilestiriyordu (P=4 -> 1,05x). Burada ilk gelen
    lider olur, WAL'e o an yazilmis EN SON LSN'i hedefler ve tek fsync
    yapar; bu arada commit eden diger thread'lerin kayitlari da ayni
    fsync'in kapsamina girer. Bekleyenler yalniz olayi bekler.

    v3.31 SURECLER ARASI GRUP FSYNC (C/6): ayni WAL dosyasini acan baska
    bir process fsync yaptiginda bizim kayitlarimiz da o fsync'in
    kapsamina girer (fsync dosya duzeyinde calisir, byte-araligi degil).
    `.gen` eslemesindeki durabil LSN, son basarili fsync'in hedefidir;
    monoton artar ve yalnizca fsync BASARILI olduktan sonra yazilir. }
  if ALsn = 0 then Exit;
  { R2-C-1: hedef LSN cagiranin gordugu WAL uzayinda olmali. Dosya degisimi
    (VACUUM/compact) sonrasi eski uzaydan gelen hedef bu motorda ASLA
    karsilanamaz; beklemek sonsuz fsync dongusudur. Bu uzayda hedefe kadar
    yazilmis kayit yoksa dayaniklilik hedefi anlamsizdir -> bekleme yok.
    (Checkpoint sonrasi WrittenLsn = CheckpointLSN olur; checkpoint veriyi
    zaten fsync ettigi icin eski hedefin atlanmasi dogrudur.) }
  if ALsn > FWal.WrittenLsn then Exit;
  VDbSyncProbe('await:giris');
  while True do
  begin
    leader := False;
    target := 0;
    FSyncCs.Enter;
    try
      if FDurableLsn >= ALsn then Exit;
      shared := FStore.DurableLsn;
      if shared >= ALsn then
      begin
        if shared > FDurableLsn then
          FDurableLsn := shared;
        Exit;
      end;
      if FSyncErr <> '' then
        raise EVdbPageEngine.Create('WAL fsync hatasi: ' + FSyncErr);
      if not FSyncBusy then
      begin
        FSyncBusy := True;
        target := FWal.WrittenLsn;
        leader := True;
      end;
    finally
      FSyncCs.Leave;
    end;

    if leader then
    begin
      { v3.31: lider secildikten sonra `.gen` yeniden kontrol edilir — o arada
        baska bir process fsync ettiyse bizim fsync'imiz fazladan olur. }
      shared := FStore.DurableLsn;
      if shared >= target then
      begin
        FSyncCs.Enter;
        try
          if shared > FDurableLsn then
            FDurableLsn := shared;
          FSyncBusy := False;
          FSyncEvt.SetEvent;
          FSyncEvt.ResetEvent;
        finally
          FSyncCs.Leave;
        end;
        Exit;
      end;
      err := '';
      VDbSyncProbe('fsync:lider-flush');
      try
        FWal.SyncDurable;
      except
        on E: Exception do
          err := E.Message;
      end;
      VDbSyncProbe('fsync:lider-bitti');
      VDbSyncProbe('fsync:cs-bekliyor');
      FSyncCs.Enter;
      VDbSyncProbe('fsync:cs-alindi');
      try
        { B-18: SetDurableLsn istisna atarsa bile FSyncBusy temizlenmeli ve
          bekleyenler uyandirilmali; aksi halde grup fsync kilitli kalir.
          Istisna asagidaki ic try/finally'den sonra aynen yayilir. }
        try
          if err = '' then
          begin
            Inc(FSyncCount);
            if target > FDurableLsn then
              FDurableLsn := target;
            { v3.31: surecler arasi bildirim — yalnizca basarili fsync'ten SONRA. }
            VDbSyncProbe('fsync:lsn-yaz');
            FStore.SetDurableLsn(target);
            VDbSyncProbe('fsync:lsn-yazildi');
            { SKILL2 §19.2: commit DURABIL. Buradan sonra olum commit'i
              kaybettiremez. }
            CrashPoint(VDB_CRASH_STAGE_COMMIT_POST_SYNC);
          end
          else
            FSyncErr := err;
        finally
          FSyncBusy := False;
          { manual-reset: once uyandir, sonra sifirla. Arada gelen bekleyen
            yine de dongude FDurableLsn'i gorup cikar. }
          FSyncEvt.SetEvent;
          FSyncEvt.ResetEvent;
        end;
      finally
        FSyncCs.Leave;
      end;
      if err <> '' then
        raise EVdbPageEngine.Create('WAL fsync hatasi: ' + err);
    end
    else
    begin
      VDbSyncProbe('fsync:bekleyen');
      FSyncEvt.WaitFor(20);
    end;
  end;
end;

{ P-184 (C-10): kurtarma istatistiklerini sakla. Kesik/bozuk kuyruk
  (TornTail) durumunda acik uyari birak — yoksa bozulma noktasindan
  sonrasi atlanan onayli commit'ler tamamen sessiz kalirdi. }
procedure TVdbPageEngine.SetWalStats(const AStats: TVdbWalStats);
begin
  FWalStats := AStats;
  if AStats.TornTail then
    FWalRecoveryWarn := Format(
      'WAL kuyrugunda kesik/bozuk kayit: %d cerceve / %d commit uygulandi, ' +
      'bozulma noktasindan sonrasi atlandi',
      [AStats.Frames, AStats.Commits])
  else
    FWalRecoveryWarn := '';
end;

procedure TVdbPageEngine.SetInTxn(AValue: Boolean);
begin
  FInTxn := AValue;
  { SKILL9 (Fix 9q): depo ayni bilgiyi kullanir. Depo tarafi yalniz bu
    bayrak ACIKKEN tam tazelemeyi reddeder/erteler. }
  if FStore <> nil then
    FStore.RefreshBlocked := AValue;
end;

function TVdbPageEngine.DoCommit(DoSync: Boolean; out ASyncLsn: LongWord): Boolean;
var
  LSN: LongWord;
  i: Integer;
  dirty: TVdbPageNoArray;
  P: PVdbPage;
  meta: TVdbPageBuf;
  changed: Boolean;
  walNeed: Int64;
  ct0, cw0: Int64;
  frBefore: Int64;
  pn: Integer;
begin
  Result := False;
  ASyncLsn := 0;
  if FStore = nil then
    raise EVdbPageEngine.Create('motor acik degil');

  if not FInTxn then
  begin
    Exit(True);
  end;

  ct0 := OpenNowUs;
  frBefore := FWal.TotalFramesWritten;
  { v3.34/v3.35 DUZELTME (olculen veri kaybi): LSN yalnizca bu oturumun
    onbelleginden alinamaz. Iki oturum ayni dosyaya yazdiginda her biri kendi
    FLSN'ini ilerletiyordu; checkpoint WAL'i kirptiginda iki oturum da AYNI
    LSN'i uretiyordu (olcum: iki oturumun commit'leri de lsn=2801).
    Kurtarma `lsn <= MinLSN` kayitlarini "zaten veri dosyasinda" sayip
    atladigi icin ikinci oturumun onayli commit'leri sessizce yok oluyordu.
    Baslik LSN'i yetmez: basligi yalnizca Truncate yazar, diger oturumun
    ekledikleri orada gorunmez (olcum: B'de walHeader=0). Bu yuzden otorite
    WAL GOVDE KUYRUGUDUR: SyncTail yalniz yeni baytlari tarar ve dosyadaki
    en buyuk gecerli LSN'i verir. Commit zaten tam yazma kilidi altinda
    (AcquireDataWrite), yani bu okuma yarissizdir. }
  FWal.SyncTail;
  if FWal.TailLsn > FStore.LSN then
    FStore.SetLSN(FWal.TailLsn);
  if FWal.WrittenLsn > FStore.LSN then
    FStore.SetLSN(FWal.WrittenLsn);
  LSN := FStore.NextLSN;

  { v3.1: YALNIZCA bu islemde degisen sayfalar yazilir.
    Eski davranis "tum kirli sayfalar" idi; autocommit'te her INSERT bir
    onceki commit'ten beri kirletilmis TUM sayfalari yeniden WAL'e yaziyordu
    (olculen: 64 sayfalik havuzda 63 KB/commit; havuz buyudukce daha da
    kotu). Dogru kume, islem basina kirletme isaretidir (FFrame.TxnMark).

    1) Bu islemde degisen YERLESIK sayfalar (en guncel imaj). }
  dirty := FStore.TxnPages;
  pn := 0;
  for i := 0 to FPendingCount - 1 do
    if FPending[i].Mark = FStore.TxnId then
      Inc(pn);
  FWal.ReserveFrames(Length(dirty) + pn + 2);
  for i := 0 to High(dirty) do
  begin
    { SKILL27 P3: TxnPages tam cerceve imajina isaretci dondurdu; commit
      dongusunde sayfa basina FindFrame/pin/release aramasi yok. }
    P := FStore.TxnPagePtr(i);
    FWal.AppendFrame(dirty[i], P, LSN);
  end;

  pn := 0;
  { 2) Tahliye edilmis (yerlesik olmayan) ve BU islemde degisen sayfalar.
        Daha eski bir islemde yazilmis pending imajlari tekrar yazilmaz;
        sayfa okuma icin geri yuklendiginde OnMiss kaydi dusurur ve cerceve
        guncel islem isaretiyle kirli kalir, yani yukaridaki 1. adim kapsar. }
  for i := 0 to FPendingCount - 1 do
    if FPending[i].Mark = FStore.TxnId then
    begin
      FWal.AppendFrame(FPending[i].PageNo, PVdbPage(FPending[i].Data), LSN);
      Inc(pn);
    end;

  { 3) Meta sayfa imaji. Yalnizca meta YAPISAL olarak degistiyse (sayfa
        sayisi / freelist). LSN commit kaydinda tasinir ve kurtarma FLSN'i
        oradan alir; degismemis meta imajini her commit'te yazmak 4 KB'lik
        bos bir cerceve demekti (autocommit'te WAL hacminin yarisi). }
  changed := (Length(dirty) > 0) or FStore.MetaStructDirty;
  if not changed then
    for i := 0 to FPendingCount - 1 do
      if FPending[i].Mark = FStore.TxnId then
      begin
        changed := True;
        Break;
      end;
  if FStore.MetaStructDirty then
  begin
    FStore.BuildMetaImage(meta);
    FWal.AppendFrame(VDB_HDR_PAGE, @meta, LSN);
    { P-62: meta imaji WAL tamponuna yazildi. FStructDirty yalnizca
      SaveMeta'da sifirlaniyordu; WAL yolunda kalici True kaliyordu ve
      her commit'te gereksiz 4 KB meta cercevesi yaziliyordu (tek INSERT'te
      2. cerceve). Commit basarisizsa cerceve zaten tampondadir; sonraki
      denemede tekrar yazilir. }
    FStore.ClearStructDirty;
  end;

  { 4) GUVENLIK AGI: tampon bossa commit kaydi yazilmaz ve LSN ilerlemezdi.
        Islem sirasinda bir sayfa degistiyse buraya dusmemeli; yine de
        olusursa commit'i gorunur kilmak icin meta imaji yazilir. }
  if FWal.BufferedCount = 0 then
  begin
    Inc(VdbStatMetaOnlyCommit);
    FStore.BuildMetaImage(meta);
    FWal.AppendFrame(VDB_HDR_PAGE, @meta, LSN);
  end;


  { 4b) v3.44 / SKILL3 §6.3: WAL icin SERT boy tavani. Kontrol TEK dogru
        yerde: butun cerceveler tampona konulduktan ve `FWal.Bytes` (tampon
        dahil) gercek boyu verdikten SONRA, ama WAL'e tek bayt yazilmadan
        ONCE. Sinir asilirsa `ecLimit` verilir; commit kaydi HIC yazilmaz,
        yani onceki commit'ler durabil kalir ve geriye yarim commit kalmaz.
        Temizlik backend'in commit sarmalayicisina aittir
        (`RecoverAfterDurabilityFailure`, syncLsn = 0 durumu) — burada ikinci
        kez cagirmak cift kurtarma olurdu. }
  if FWalMaxBytes > 0 then
  begin
    walNeed := FWal.Bytes;
    if walNeed > FWalMaxBytes then
      raise EVDbException.CreateFmt(ecLimit,
        'WAL boyu siniri asildi (%d bayt > %d bayt)', [walNeed, FWalMaxBytes]);
  end;

  { 5) WAL commit + fsync: artik durabil. Veritabani dosyasina bu noktada
        HICBIR SEY yazilmaz (checkpoint'e kadar). }
  cw0 := OpenNowUs;
  if not FWal.Commit(DoSync, LSN) then
    Exit(False);
  Inc(FCommitWalUs, OpenNowUs - cw0);
  { v3.19: WAL'e yazilan en son LSN. DoSync=True ise bu noktada durabildir;
    DoSync=False ise cagiran AwaitDurable ile bekler. }
  ASyncLsn := FWal.WrittenLsn;
  { v3.31: onbellek + heap dizini bu commit'i yansitiyor. Sonraki tazeleme
    karari (ViewLsn < WAL.HeaderLsn) bu deger uzerinden verilir. }
  FStore.SetViewLsn(FWal.WrittenLsn);

  FStore.EndTxn;
  SetInTxn(False);
  { v3.16: motoru DOGRUDAN kullanan oturumlar islem kilidi acmaz; guvenlik
    aginin aldigi tam kilit burada birakilir (backend yolunda FWriteDepth>0
    oldugu icin no-op). }
  FStore.EndIoWrite;
  { v3.3: yalnizca VERI degistiren commit zone map damgasini ilerletir. }
  if changed then NextDataStamp;
  { P-182: yalnizca WAL'e yazilmis basarili commit'ler sayilir. }
  Inc(FCommitCount);
  Inc(FCommitTotalUs, OpenNowUs - ct0);
  Inc(FCommitFramesWritten, FWal.TotalFramesWritten - frBefore);
  Result := True;
end;

procedure TVdbPageEngine.InstallPending(AViewOnly: Boolean);
var
  i, n, oldCount: Integer;
  pages: array of LongWord;
  datas: array of Pointer;
  imgLsn: LongWord;
  trackImg: Boolean;
begin
  { v3.29: Checkpoint'in "pending -> onbellek" adimi. Diske yazma, fsync ve
    WAL budama YAPILMAZ; bu yuzden veri kaybi riski yoktur (bkz
    StoreRefreshed gerekcesi).

    SKILL9 (Fix 9z): onceden yalnizca YERLESIK OLMAYAN imajlar kuruluyordu
    ("cerceve her zaman daha yeni" varsayimi). Bu varsayim yanlisti: icerigi
    daha eski ama LSN'i daha yuksek bir cerceve, daha yeni pending imajin
    sessizce atilmasina yol aciyordu. Artik her pending imaj kurulur;
    monoton LSN kurali (Fix 9n) hangi imajin kalacagina karar verir.

    SKILL23: AViewOnly kurulum (LoadFrame) tahliye tetikleyebilir; tahliye
    edilen kirli cerceve OnSpill -> AddPending ile YENI pending kaydi
    ekler. Eski `for i := 0 to FPendingCount - 1` dongusu baslangictaki
    siniri kullanip sonunda ClearPending cagirdigi icin bu YENI kayitlar
    hic kurulmadan siliniyordu (concurrency soak'ta sema katalogu kaybi).
    Baslangictaki kayitlari once ayirip (slotlarini bosaltip) tek tek
    kurariz; bu sirada eklenen pending kayitlari listede kalir. }
  n := FPendingCount;
  if n <= 0 then Exit;
  oldCount := n;
  SetLength(pages, n);
  SetLength(datas, n);
  for i := 0 to n - 1 do
  begin
    pages[i] := FPending[i].PageNo;
    datas[i] := FPending[i].Data;
    FPending[i].Data := nil;
    if FPendingIdx <> nil then
      FPendingIdx.Remove(pages[i]);
  end;
  { Kalan (n..FPendingCount-1) kayitlar varsa basa al ve hash indekslerini
    guncelle. AddPending bu sirada araya giremez; cagri tek threaddir. }
  if FPendingCount > oldCount then
  begin
    for i := 0 to FPendingCount - oldCount - 1 do
    begin
      FPending[i] := FPending[i + oldCount];
      FPending[i + oldCount].Data := nil;
      if FPendingIdx <> nil then
        FPendingIdx.AddOrSetValue(FPending[i].PageNo, i);
    end;
    FPendingCount := FPendingCount - oldCount;
  end
  else
    FPendingCount := 0;
  for i := 0 to n - 1 do
  begin
    trackImg := (not AViewOnly) and FCheckpointTrack and
      (pages[i] <> VDB_HDR_PAGE) and
      (PageHdr(PVdbPage(datas[i]))^.Magic = VDB_PAGE_MAGIC);
    if trackImg then
      imgLsn := PageHdr(PVdbPage(datas[i]))^.LSN;
    try
      FStore.InstallPage(pages[i], PVdbPage(datas[i]), AViewOnly);
      if trackImg then
        FCheckpointPendLsn.AddOrSetValue(pages[i], imgLsn);
    finally
      FreeMem(datas[i]);
      datas[i] := nil;
    end;
  end;
end;

{ SKILL9 (Fix 9d) - gerekce bildirimde; burada YALNIZ uygulama var.
  Cagri yeri: TVdbBackendV3.CommitBatch, ApplyBatch'ten once. Yazma
  kumesinin satir islemleri (s.Order) HENUZ uygulanmamistir; ApplyBatch
  bunlari taze sayfalar uzerinde uygular. Bu yuzden onbellegi tazelemek
  (hatta tamamen dusurmek) yarim kalmis bir satir islemi birakmaz. }
function TVdbPageEngine.RefreshForeign: Boolean;
var
  st: TVdbWalStats;
  i: Integer;
begin
  Result := False;
  if (FStore = nil) or (FWal = nil) then Exit;
  if FStore.ReadOnly then Exit;
  { AS OF kismi kurtarma modunda gorunum sabittir; tazeleme yapilmaz. }
  if FRecoverLimit <> 0 then Exit;
  FWal.Refresh(False);

  { SKILL9 (Fix 9h-b) - TETIK: VARSAYIM DEGIL, WAL BASLIGI.
    Onceki tetik `FStore.ViewLsn >= FStore.DurableLsn` idi; durabil LSN
    yalnizca fsync BASARILI olduktan sonra ilerler. Yabanci bir commit
    WAL'e yazilmis (commit kaydi append edilmis) ama fsync'i henuz
    tamamlanmamisken bu kosul saglanabiliyordu: tazeleme atlanir, bayat
    imaj daha yuksek LSN ile yazilir, yabanci satirlar yine kaybolur
    (olculdu: 60 s'de 143 satir; ayni kosu tekrarinda 0 - yani yaris
    penceresi). Olcut `FWal.WrittenLsn`dir: `FWal.Refresh(False)` sonrasi
    bu deger WAL basligindaki COMMIT'LI govde ucunu gosterir, yani baska
    oturumun append ettigi her commit burada gorunur (fsync beklenmez).
    `HeaderLsn` KULLANILMAZ: baslik, commit kaydi olmayan cerceve
    bolgesini de kapsadigi icin WrittenLsn'den buyuk kalir ve her ifadede
    gereksiz tam tazeleme (olculdu: yazar kilidi asimi) tetikler. }
  if (FStore.ViewLsn >= FWal.WrittenLsn) and
     (FStore.ViewLsn >= FStore.DurableLsn) then Exit;

  { SKILL9 (Fix 9i) - ARTIMSAL, GUVENLI TABAN. Adim adim olculen yol:
    (a) MinLSN = HeaderLsn: HeaderLsn commit kaydi olmayan bolgeyi de
        kapsadigi icin her ifadede tazeleme tetikliyordu (yazar kilidi
        asimi).
    (b) MinLSN = ViewLsn + tam onbellek dusurme + MinLSN = 0: DOGRU ama
        her yabanci commit'te TUM WAL'i bastan uyguluyordu. WAL 100 bin
        commit'e cikinca tek ifade saniyeler surdu (olculdu: 60 s'lik kosu
        gecen=180s, yazar acilisi 5 sn busy penceresinde zaman asimi).
    Dogru taban TEK bir degerdir: "bu oturumun uyguladigi son commit LSN'i".
    Invaryant: `FStore.ViewLsn` her zaman, ALTINDA HIC BOSLUK OLMADAN
    uygulanmis son commit'in LSN'idir:
      - kendi commit'imizde DoCommit ViewLsn'i kendi LSN'ine cikarir
        (onbellege uygulanmis);
      - kurtarma yollarinda ViewLsn = st.AppliedLsn (GERCEKTEN uygulanan
        commit'lerin en buyugu), WrittenLsn DEGIL: WrittenLsn commit kaydi
        okunmamis cerceveleri de kapsayabilir ve ViewLsn'i onlarin otesine
        tasimak, o commit'leri SONSUZA KADAR atlatir (olculen 143 satir).
    Yazma rezervasyonu islem boyunca bizde oldugu icin tazelemeden sonra
    commit'e kadar YABANCI commit eklenemez; taban bu yuzden commit aninda
    da gecerlidir. Yerlesik KIRLI cerceve sorunu kalmaz: cercevenin LSN
    damgasi <= taban iken yabanci imaj daha yenidir ve `InstallPage`
    tarafindan benimsenir. }
  if FInTxn then
    raise EVdbPageEngine.Create(
      'baska bir surec commit etti; acik islem varken onbellek ' +
      'tazelenemez (islem kilidi tutulmamis)');
  FWal.Recover(ApplyRecoveredView, st, 0, FStore.ViewLsn, True);
  SetWalStats(st);
  if st.Commits > 0 then
  begin
    if st.AppliedLsn > FStore.LSN then
      FStore.SetLSN(st.AppliedLsn);
    FStore.SetViewLsn(st.AppliedLsn);
  end;
  InstallPending(True);
  if st.Frames > 0 then
  begin
    if FStore.LSN < FWal.WrittenLsn then
      FStore.SetLSN(FWal.WrittenLsn);
    if FHeap <> nil then
      FHeap.ReindexPages(FWal.AppliedPages);
  end;
  Result := st.Commits > 0;
  { Yabanci commit gorunume uygulandi: DataStamp'e bagli onbellekler
    (sayfa zone-map min/max, vb.) bayatlamis olabilir. }
  if Result or (st.Frames > 0) then
    NextDataStamp;

  { Kapanis denetimi: hala gorunum durabil LSN'in gerisindeyse tazeleme
    basarisiz demektir; bayat imajla YAZMAK yerine commit reddedilir
    (cagiran islemi yeniden dener). }
  if FStore.ViewLsn < FStore.DurableLsn then
    raise EVdbPageEngine.Create(
      'yazma cakismasi: gorunum durabil LSN gerisinde kaldi; ' +
      'islem yeniden denenmeli');
end;

function TVdbPageEngine.Checkpoint(DoSync: Boolean): Boolean;
var
  i: Integer;
  st: TVdbWalStats;
  t0: LongWord;
  cpBase: LongWord;
  cpUs0: Int64;
begin
  t0 := GetTickCount;
  cpUs0 := OpenNowUs;
  Result := False;
  EnsureUsable;
  if FStore = nil then
    raise EVdbPageEngine.Create('motor acik degil');
  { v3.2: salt-okunur oturumda checkpoint yok; disk zaten yazilamaz. }
  if FStore.ReadOnly then Exit(True);
  { SKILL9 (Fix 9ad) - CHECKPOINT ile yazicilari SERILESTIR. Olculen sessiz
    kayip (tek sayfa, bitisik satir blogu) YALNIZ checkpoint acikken
    olusuyordu: checkpoint, WAL'i tarayip dosyaya indirip budarken baska
    oturumlar commit etmeye devam edebiliyordu (checkpoint yalniz dosya
    kilidi tutuyordu, yazar rezervasyonunu DEGIL). Bu durumda tarama/budama
    goruntusu ile commit sirasi ic ice girebiliyor ve onayli bir commit'in
    cerceveleri dosyaya inmeden budanabiliyordu. Checkpoint artik yazar
    rezervasyonunu da alir: baska bir yazar commit edemez, WAL checkpoint
    boyunca sakindir. Maliyet yalniz checkpoint suresi kadar yazicilari
    bekletmektir (performans oncelik degil; veri kaybi kabul edilemez). }
  CrashPoint(VDB_CRASH_STAGE_CP_BEFORE_RESERVE);
  if not FStore.TryAcquireWriteHold then
    FStore.AcquireWriteHold;
  CrashPoint(VDB_CRASH_STAGE_CP_BEGIN);
  CrashPoint(VDB_CRASH_STAGE_CP_AFTER_RESERVE);
  FStore.Trace('cp:body');
  { v3.59 / SKILL5 8.1: kilit SIZINTISI. Checkpoint sirasinda ilk sayfa
    yazimi `WritePageAt` -> `EnsureIoWrite` uzerinden SURECLER ARASI tam
    (exclusive) dosya kilidini alir ve `FAutoWrite` isaretini kurar. Kilidi
    birakan `EndIoWrite` ONCEDEN yalnizca normal yolun sonunda cagriliyordu:
    AwaitDurable, bariyer dogrulamasi, Flush (disk dolu / IO hatasi) veya
    Wal.Truncate hata verdiginde kilit bu surecte ASILI kaliyordu. Sonuc:
    diger surecler commit edemez (kilit ugruna busy timeout), yani tek bir
    checkpoint hatasi tum yazarlari kilitler. Kilit artik HER durumda
    birakilir; sayfa/WAL durumu degismez, yalnizca kilit sahipligi duser. }
  try
  FCheckpointPendLsn.Clear;
  FCheckpointTrack := True;
  { Tahliye edilmis sayfalar once dosyaya, sonra onbellekteki kirli
    sayfalar yazilir. InstallPage tahliye tetiklemez.

    SKILL9 (Fix 9z) DUZELTME - OLCULEN SESSIZ KAYIP (tek sayfa, bitisik
    satir blogu): burada pending imajlar YALNIZCA yerlesik olmayan sayfalar
    icin kuruluyordu. "Sayfa onbellekteyse cerceve imaji pending kopyasindan
    her zaman daha yeni/esittir" varsayimi yanlisti: cerceve DIZI icerigi
    daha eski olup LSN'i daha yuksek olabiliyor (pending imaj tahliye aninda
    FStore.LSN ile damgalanir; o damga bazen ust sinirdir, icerigin gercek
    revizyonu degil). Bu durumda daha yeni pending imaj sessizce ATILIYOR,
    ayni checkpoint'te WAL budaniyor ve o commit'ler KALICI olarak
    kayboluyordu (tum teshis sayaclari 0 kaliyordu - sessiz yol).
    Dogru kural: pending imaji HER ZAMAN kur; hangi imajin kalacagina
    InstallPage'in monoton LSN kurali (Fix 9n) karar verir. Pinli sayfada
    InstallPage gurultulu hata verir; sessiz veri kaybi yerine hata
    tercih edilir. }
  InstallPending(False);
  { C-1: bu surecin HIC GORMEDIGI baska sureclerin onayli commit imajlari
    da Truncate'ten ONCE dosyaya inmeli. Artimsal WAL taramasi yalnizca
    onbellege kurar (ApplyRecoveredView); kurulan imajlar kirli isaretlenir
    ve asagidaki Flush bunlari dosyaya yazar. Tarama tetikledigi tahliyeler
    (OnSpill -> pending) yeniden kurulur; is bitene kadar donulur.
    AS OF (FRecoverLimit > 0) KISMI kurtarma modudur: Recover limiti HER
    cagrida yeniden uygular; dongu limitin otesine gecerdi. Bu modda dongu
    calistirilmaz (tek seferlik kurtarma yukaridaki pending adiminda kalir;
    HEAD davranisi korunur). }
  { SKILL10 - KALICI CHECKPOINT SINIRI ile OTURUM GORUNUMU AYRIMI.
    Tarama tabani artik oturumun ViewLsn'i DEGIL, WAL basligindaki kalici
    checkpoint siniridir (FWal.HeaderLsn). HeaderLsn, ana veritabani
    dosyasinin bu LSN'e kadar TAMAMEN guncel ve fsync edilmis oldugunu
    garanti eder (Truncate yalniz FStore.Flush(DoSync) sonrasi cagrilir).
    Eski taban ViewLsn idi ve "ViewLsn altinda bosluk yoktur" varsayimina
    dayaniyordu; bu varsayim YALNIZ oturum icin gecerlidir, GLOBAL degildir:
    baska bir oturumun commit'i bu oturumun ViewLsn'ini ileri tasiyabilir
    ama o commit'in sayfa imajlari bu onbellege hic gelmemis olabilir.
    O durumda lsn <= ViewLsn diye atlanan cerceveler ne uygulanir ne diske
    yazilir, sonra Truncate ile KALICI silinirdi (F17/W3).
    Tabani kalici sinirdan baslatmak, aradaki tum onayli commit'leri
    eksiksiz uygular. Maliyet O(son truncate'ten beri WAL govdesi)'dir;
    basarili her checkpoint siniri ileri tasidigi icin O(delta) korunur. }
  cpBase := FWal.HeaderLsn;
  if FDebugLegacyCpBase then
    cpBase := FStore.ViewLsn;
  FDebugLastCpBase := cpBase;
  FDebugLastCpHdr := FWal.HeaderLsn;
  FDebugLastCpView := FStore.ViewLsn;
  FDebugLastCpWritten := FWal.WrittenLsn;
  FStore.NoteEv(Format('cp:basi hdr=%u view=%u lsn=%u written=%u dur=%u',
    [Int64(cpBase), Int64(FStore.ViewLsn), Int64(FStore.LSN),
     Int64(FWal.WrittenLsn), Int64(FStore.DurableLsn)]));
  if FRecoverLimit = 0 then
    repeat
      InstallPending(False);
      st.Commits := 0;
      if FWal.HasContent then
      begin
        FWal.Recover(ApplyCheckpoint, st, 0, cpBase, True);
        if st.Commits > 0 then
        begin
          if st.AppliedLsn > FStore.LSN then
            FStore.SetLSN(st.AppliedLsn);
          FStore.SetViewLsn(st.AppliedLsn);
        end;
      end;
    until (st.Commits = 0) and (FPendingCount = 0);
  CrashPoint(VDB_CRASH_STAGE_CP_AFTER_RECOVER);
  if DoSync then
  begin
    if FWal.WrittenLsn > 0 then
    begin
      AwaitDurable(FWal.WrittenLsn);
      { Bariyer dogrulamasi: WAL'in yazilmis son cercevesi DURABIL olmali.
        Karsilastirma store LSN'i ile YAPILMAZ: WAL bosken (acilis sonrasi,
        geri yuklenmis/yedek kopya) store LSN durabil tabandan buyuk olabilir
        ve bu bir kusur degildir; sayfalar zaten diskte durabildir. }
      VDbSyncProbe('cp:fsynccs-bekliyor');
      FSyncCs.Enter;
      VDbSyncProbe('cp:fsynccs-alindi');
      try
        if FDurableLsn < FWal.WrittenLsn then
          raise EVdbPageEngine.CreateFmt(
            'checkpoint WAL bariyeri tutarsiz (durable=%u < written=%u)',
            [Int64(FDurableLsn), Int64(FWal.WrittenLsn)]);
      finally
        FSyncCs.Leave;
      end;
    end;
    FSyncCs.Enter;
    try
      FSyncErr := '';
      if FStore.DurableLsn > FDurableLsn then
        FDurableLsn := FStore.DurableLsn;
      FStore.SetDurableLsn(FDurableLsn);
    finally
      FSyncCs.Leave;
    end;
  end;
  CrashPoint(VDB_CRASH_STAGE_CP_BEFORE_FLUSH);
  FStore.Flush(DoSync);
  CrashPoint(VDB_CRASH_STAGE_CP_AFTER_FLUSH);
  if DoSync then
  begin
    { SKILL9 (Fix 9m): WAL yalnizca DURABIL tabanin altina budanir. FLSN
      herhangi bir nedenle durabil LSN'in gerisinde kaldiysa (olculen:
      baska oturumun checkpoint'i bu oturumun WAL gorunumunu bosalttiginda)
      daha kucuk bir LSN'e kirpmak BASKA oturumlarin onayli cercevelerini
      kalici siler. Taban yukari cekilir; budama asla geri gitmez. }
    if FStore.DurableLsn > FStore.LSN then
      FStore.SetLSN(FStore.DurableLsn);
    { SKILL10: baska bir oturumun daha ileri checkpoint siniri geri
      cekilmesin. HeaderLsn, ana dosyanin o LSN'e kadar fsync'li oldugu
      kalici sinirdir; budama tabani onun altina inemez. }
    if FWal.HeaderLsn > FStore.LSN then
      FStore.SetLSN(FWal.HeaderLsn);
    CrashPoint(VDB_CRASH_STAGE_CP_BEFORE_TRUNC);
    { WAL artik yalnizca DURABIL checkpoint sinirina kadar budanir. }
    FWal.Truncate(FStore.LSN);
    FStore.NoteEv(Format('cp:trunc lsn=%u view=%u dur=%u written=%u hdr=%u',
      [Int64(FStore.LSN), Int64(FStore.ViewLsn), Int64(FStore.DurableLsn),
       Int64(FWal.WrittenLsn), Int64(FWal.HeaderLsn)]));
    CrashPoint(VDB_CRASH_STAGE_CP_AFTER_TRUNC);
  end;
  { v3.16: guvenlik agi kilidini birak (bkz. Commit). v3.59: artik
    `finally` icinde TEK yerde; hata yolunda da birakilir. }
  { P-182: checkpoint sayaci + sure (ms). Sure, checkpoint'in tamamini
    kapsar; Front/arka plan checkpoint'leri ayni sayaca yazilir. }
  Inc(FCheckpointCount);
  FCheckpointLastMs := Int64(GetTickCount - t0);
  Inc(FCheckpointTotalMs, FCheckpointLastMs);
  Inc(FCheckpointTotalUs, OpenNowUs - cpUs0);
  CrashPoint(VDB_CRASH_STAGE_CP_DONE);
  Result := True;
  finally
    FCheckpointTrack := False;
    FCheckpointPendLsn.Clear;
    FStore.ReleaseWriteHold;
    FStore.EndIoWrite;
  end;
end;

function TVdbPageEngine.Verify(out Report: string): Boolean;
begin
  { Geriye uyum: eski cagiranlar tam denetim + checkpoint davranisini alir. }
  Result := VerifyEx(vmFull, False, Report);
end;

function TVdbPageEngine.VerifyEx(AMode: TVdbVerifyMode; ADryRun: Boolean;
  out Report: string): Boolean;
var
  pno, i, n: LongWord;
  P: PVdbPage;
  e: string;
  magic: Word;
  freePages: TVdbPageNoArray;
  freeSet: TDictionary<LongWord, Boolean>;
  keySet: TDictionary<QWord, Boolean>;
  chainSet: TDictionary<LongWord, Boolean>;
  d: PByte;
  POvf: PVdbPage;
  dl, take: Integer;
  key: QWord;
  len: LongWord;
  ovf: Boolean;
  heapPages, ovfPages, ovfWalk, keys, trunkPages, deadSlots: Integer;
  chain, ovfNo, nextNo, cur: LongWord;
  fi: Integer;
  got: Int64;
  doCrc, doHeap, doIndexCheck, doFreeList: Boolean;
  st: TVdbWalStats;
  tornS: string;
  skippedPending: Boolean;
begin
  Report := '';
  if FStore = nil then
    raise EVdbPageEngine.Create('motor acik degil');
  if FInTxn then
  begin
    Report := 'acik islem varken VERIFY yapilamaz';
    Exit(False);
  end;

  { SKILL2 §23.2: mod -> bayrak. Kod COGALTILMAZ; tek govde calisir. }
  doCrc := AMode = vmFull;
  doHeap := AMode in [vmFull, vmIndex];
  doIndexCheck := AMode in [vmFull, vmIndex];
  doFreeList := AMode <> vmWal;
  skippedPending := False;

  { --- 0) Yalniz WAL incelemesi: sayfalara ve dosyaya DOKUNMAZ. --- }
  if AMode = vmWal then
  begin
    if FWal = nil then
    begin
      Report := 'wal: kapali';
      Exit(False);
    end;
    { WAL dosyasi yok / icerik yok: bu BOZULMA DEGILDIR; temiz kapanis
      sonrasi `.wal` silinir (tek dosya sozlesmesi). }
    if not FWal.HasContent then
    begin
      Report := Format('wal=%s commit=0 cerceve=0 bayt=0 torn=hayir (icerik yok)',
        [FWal.Path]);
      Exit(True);
    end;
    if not FWal.Inspect(st) then
    begin
      Report := 'wal: okunamadi (baslik/CRC gecersiz)';
      Exit(False);
    end;
    if st.TornTail then tornS := 'evet' else tornS := 'hayir';
    Report := Format('wal=%s commit=%d cerceve=%d bayt=%d torn=%s',
      [FWal.Path, st.Commits, st.Frames, st.Bytes, tornS]);
    if st.TornTail then
      { Kesik kuyruk UYARIDIR, bozulma degil: cokme sonrasi normaldir ve
        kurtarma onaylanmis commit'leri korur. Bozulma diye reddetmek
        yanlis olurdu (§23.3 uyari/bozulma ayrimi). }
      Report := Report + ' (UYARI: kesik kuyruk; bozulma degil)';
    Exit(True);
  end;

  { Onaylanmis ama henuz dosyaya gecmemis cerceveler varsa once yaz.
    Boylece dogrulanan sey DISKTEKI gercek durumdur.
    v3.2: salt-okunur oturumda WAL diske YAZILMAZ; dogrulama, WAL imajlari
    bellek katmaninda dururken depo/heap uzerinden yapilir.
    SKILL2 §23.3: DRY-RUN'da DB DEGISTIRILMEZ; checkpoint atlanir ve
    denetlenemeyen acik commit'ler raporda acikca bildirilir. }
  if (not FStore.ReadOnly) and (FWal.HasContent or (FPendingCount > 0)) then
  begin
    if ADryRun then
      skippedPending := True
    else if not Checkpoint(True) then
    begin
      Report := 'checkpoint basarisiz';
      Exit(False);
    end;
  end;

  heapPages := 0;
  ovfPages := 0;
  keys := 0;
  trunkPages := 0;
  deadSlots := 0;
  freeSet := TDictionary<LongWord, Boolean>.Create;
  keySet := TDictionary<QWord, Boolean>.Create;
  chainSet := TDictionary<LongWord, Boolean>.Create;
  try
    { --- 1) freelist zinciri (wal modunda buraya hic gelinmez) --- }
    if doFreeList then
    begin
      if not FStore.VerifyFreeList(freePages, e) then
      begin
        Report := 'freelist: ' + e;
        Exit(False);
      end;
      for fi := 0 to High(freePages) do
        freeSet.Add(freePages[fi], True);
    end;

    { --- 2) tum sayfalar: yapi + CRC --- }
    pno := 1;
    while pno < FStore.PageCount do
    begin
      if freeSet.ContainsKey(pno) then
      begin
        Inc(pno);
        Continue;
      end;
      if not FStore.GetRawPage(pno, P) then
      begin
        Report := Format('sayfa %d okunamadi', [pno]);
        Exit(False);
      end;
      { Birakma sayfasi sabitlenir: dongu degiskeni (pno) ic dallarda
        artirilabildigi icin Release'e pno vermek yanlis cerceveyi
        birakirdi. }
      cur := pno;
      try
        { Freelist trunk sayfalari VDbPage basligi tasimaz (kendi
          VDB_TRUNK_MAGIC/CRC duzeni vardir). Bunlar dogrulanmis zincirde
          zaten gezildi; sayfa taramasinda "taninmiyor" diye REDDEDILMEMELI.
          (P-4 regresyonu: DELETE sonrasi Verify yanlis "bozuk" diyordu.) }
        if FStore.IsTrunkPage(P) then
        begin
          Inc(trunkPages);
          Inc(pno);
          Continue;
        end;
        Move(P^[0], magic, SizeOf(magic));
        if magic <> VDB_PAGE_MAGIC then
        begin
          Report := Format('sayfa %d taninmiyor (ne VDbPage ne trunk)', [pno]);
          Exit(False);
        end;
        if doCrc and (not PageVerify(P, e)) then
        begin
          Report := Format('sayfa %d bozuk: %s', [pno, e]);
          Exit(False);
        end;
        if PageNoOf(P) <> pno then
        begin
          Report := Format('sayfa %d basligindaki numara %d', [pno, PageNoOf(P)]);
          Exit(False);
        end;
        case PageTypeOf(P) of
          VDB_PAGE_HEAP:
            begin
              Inc(heapPages);
              { quick modunda hucre yuruyusu YAPILMAZ: CRC'siz hizli
                denetim yalniz sayfa kimligini ve tipini dogrular. }
              if doHeap then
              begin
              n := PageSlotCount(P);
              for i := 0 to n - 1 do
              begin
                { SKILL33 F: olu slot (Off=0) ile gecersiz canli slot ayrimi.
                  Eskiden PageGetCell False donunce sessizce atlaniyordu;
                  Off=0 disindaki bozuk slot da ayni dala dusup kaybolurdu. }
                if not PageSlotIsLive(P, i) then
                begin
                  Inc(deadSlots);
                  Continue;
                end;
                if not PageGetCell(P, i, d, dl) then
                begin
                  Report := Format('sayfa %d slot %d: canli slot okunamadi',
                    [pno, i]);
                  Exit(False);
                end;
                if dl < VDB_CELL_HDR then
                begin
                  Report := Format('sayfa %d slot %d: hucre cok kisa (%d)',
                    [pno, i, dl]);
                  Exit(False);
                end;
                Move(d^, key, 8);
                Move((d + 8)^, len, 4);
                ovf := (len and VDB_OVF_FLAG) <> 0;
                if ovf and (dl < VDB_CELL_HDR + 4) then
                begin
                  Report := Format('sayfa %d slot %d: tasma isaretli ama zincir yok',
                    [pno, i]);
                  Exit(False);
                end;
                if keySet.ContainsKey(key) then
                begin
                  Report := Format('yinelenen anahtar $%.16x (sayfa %d)', [key, pno]);
                  Exit(False);
                end;
                keySet.Add(key, True);
                Inc(keys);
                if ovf then
                begin
                  { Tasma zincirini sonuna kadar yuru: her halka gecerli
                    olmali ve toplam bayt ilan edilen uzunlugu tutmali. }
                  Move((d + VDB_CELL_HDR)^, chain, 4);
                  got := 0;
                  ovfWalk := 0;
                  ovfNo := chain;
                  while ovfNo <> 0 do
                  begin
                    Inc(ovfWalk);
                    if (ovfNo >= FStore.PageCount) then
                    begin
                      Report := Format(
                        'sayfa %d slot %d: tasma halkasi aralik disi: %d',
                        [pno, i, ovfNo]);
                      Exit(False);
                    end;
                    if ovfWalk > (Integer(len and VDB_LEN_MASK) div VDB_OVF_CHUNK) + 3 then
                    begin
                      Report := Format(
                        'sayfa %d slot %d: tasma zinciri dongulu (%d)',
                        [pno, i, ovfNo]);
                      Exit(False);
                    end;
                    if not FStore.GetRawPage(ovfNo, POvf) then
                    begin
                      Report := Format('tasma sayfasi %d okunamadi', [ovfNo]);
                      Exit(False);
                    end;
                    if chainSet.ContainsKey(ovfNo) then
                    begin
                      Report := Format(
                        'tasma sayfasi %d birden fazla zincirde', [ovfNo]);
                      Exit(False);
                    end;
                    chainSet.Add(ovfNo, True);
                    try
                      if PageTypeOf(POvf) <> VDB_PAGE_OVERFLOW then
                      begin
                        Report := Format('sayfa %d tasma sayfasi degil (tip %d)',
                          [ovfNo, PageTypeOf(POvf)]);
                        Exit(False);
                      end;
                      if not PageGetCell(POvf, 0, d, dl) or (dl < 4) then
                      begin
                        Report := Format('tasma sayfasi %d hucre 0 gecersiz', [ovfNo]);
                        Exit(False);
                      end;
                      Move(d^, nextNo, 4);
                      take := dl - 4;
                      if got + take > Int64(len and VDB_LEN_MASK) then
                        take := Integer(Int64(len and VDB_LEN_MASK) - got);
                      if take > 0 then Inc(got, take);
                    finally
                      FStore.Release(ovfNo, False);
                    end;
                    ovfNo := nextNo;
                  end;
                  if got <> Int64(len and VDB_LEN_MASK) then
                  begin
                    Report := Format('sayfa %d slot %d: tasma eksik %d/%d bayt',
                      [pno, i, got, len and VDB_LEN_MASK]);
                    Exit(False);
                  end;
                end;
              end;
              end;
            end;
          VDB_PAGE_OVERFLOW:
            Inc(ovfPages);
        else
          begin
            Report := Format('sayfa %d: bilinmeyen sayfa tipi %d',
              [pno, PageTypeOf(P)]);
            Exit(False);
          end;
        end;
      finally
        FStore.Release(cur, False);
      end;
      Inc(pno);
    end;

    if doIndexCheck and (keys <> FHeap.Count) then
    begin
      Report := Format('anahtar sayisi tutmuyor: dosyada %d, dizinde %d',
        [keys, FHeap.Count]);
      Exit(False);
    end;

    { Tasma sayfalarinin TAMAMI bir hucre zincirine ait olmali. Sayfa
      taramasi ile zincir yuruyusu karsilastirilir; artik kalan tasma
      sayfasi sessiz cop olurdu. (quick modunda zincir yuruyusu yok.) }
    if doHeap and (ovfPages <> chainSet.Count) then
    begin
      Report := Format(
        'sahipsiz tasma sayfasi: dosyada %d, zincirlerde %d',
        [ovfPages, chainSet.Count]);
      Exit(False);
    end;

    if doHeap then
      Report := Format('sayfa=%d serbest=%d heap=%d tasma=%d trunk=%d anahtar=%d lsn=%d olu=%d',
        [FStore.PageCount, Length(freePages), heapPages, ovfPages, trunkPages, keys,
         FStore.LSN, deadSlots])
    else
      Report := Format('sayfa=%d serbest=%d heap=%d trunk=%d anahtar=denetlenmedi lsn=%d',
        [FStore.PageCount, Length(freePages), heapPages, trunkPages, FStore.LSN]);
    if AMode <> vmFull then
      Report := Report + ' mod=' + VDB_VERIFY_MODE_NAME[AMode];
    if skippedPending then
      Report := Report + ' (dry-run: acik commit denetlenmedi)';
    Result := True;
  finally
    chainSet.Free;
    keySet.Free;
    freeSet.Free;
  end;
end;

end.
