unit VDbPgWire;

{ M1 (2026-10-19): PostgreSQL wire protocol (v3) — MINIMAL sunucu.

  Amac: mevcut PostgreSQL istemcilerinin (psql, bazi suruculer) VDB'ye
  "basit sorgu" (Simple Query, 'Q') ile baglanabilmesi.

  Desteklenen:
    - StartupMessage v3 (SSLRequest -> 'S' + TLS, yapilandirilmissa;
      GSSENCRequest -> 'N')
    - Kimlik dogrulama: kullanici tanimliysa SCRAM-SHA-256, tanimli
      degilse AuthenticationOk (trust). TLS zorunlu kilinabilir.
    - ParameterStatus (server_version, client_encoding, DateStyle,
      integer_datetimes)
    - BackendKeyData, ReadyForQuery
    - 'Q' simple query: RowDescription + DataRow* + CommandComplete;
      ';' ile ayrilmis coklu cumleler her biri icin ayri sonuc uretir
    - Extended query protocol: Parse ('P'), Bind ('B'), Describe ('D'),
      Execute ('E'), Close ('C'), Flush ('H'), Sync ('S').
      Prepared statement ve portal adlari desteklenir; Describe Portal
      sorguyu calistirip sonucu onbellege alir.
    - Sorgu parametreleri: PostgreSQL uyumlu $1, $2 ... (metin veya
      int2/int4/int8/float4/float8/bool binary). ParameterDescription
      ('t') gercek parametre sayisini/OID'lerini bildirir.
      `?` yer tutuculari da SQL API'siyle ayni sekilde desteklenir.
    - ErrorResponse + ReadyForQuery; hata sonrasi Sync'e kadar mesajlar
      yutulur (PostgreSQL semantigi). SQLSTATE ('C') alani
      EVDbException.ErrorCode'dan eslenir (23505, 42P01, 42601, ...).
    - 'X' Terminate
    - COPY ... FROM STDIN / COPY ... TO STDOUT / COPY (SELECT ...) TO STDOUT
      (CSV/TEXT), hem basit sorguda hem extended protocol Execute icinde.
      FROM akisi gecici dosyaya yazilip mevcut COPY motoruna devredilir;
      TO akisi SELECT sonucundan CSV/TEXT satirlari olarak uretilir.
      Extended COPY'de ReadyForQuery yalnizca Sync ile gonderilir;
      Describe Portal akisi baslatmaz, NoData doner.

  TLS: sunucu sertifikasi PEM olarak verilir (`SetTlsFiles`); istemci
  sertifikasi istenmez. OpenSSL dinamik yuklenir. TLS yapilandirilmissa
  SSLRequest'a 'S' donulur; yapilandirilmamissa 'N' donulur.

  DESTEKLENMEYEN (bilincli sinir):
    - GSSENC.
    - Binary sonuc formati yalniz int8/float8/bool/date/timestamp/text icin.
    - NULL ile bos metin ayrimi: motor ikisini de '' olarak tutar;
      DataRow'da her ikisi de uzunluk 0 olarak gonderilir.
    - Numeric/date/time/timestamp gibi karmasik binary parametreler
      reddedilir; bu tipler metin formatinda gonderilmelidir.

  Eszamanlilik: VDbSqlServer ile ayni model — baglanti basina TVSql,
  paylasilan TVTableDb; yazmalar Ftb kilidiyle serilesir.
}

{$mode delphi}{$H+}

interface

uses
  SysUtils, DateUtils, Classes, SyncObjs, Generics.Collections, VDbTypes, VDbCore, VDbTable, VDbSql, VDbAst,
  {$IFDEF UNIX}BaseUnix, {$ENDIF}
  VDbParser, VDbNet, VDbErr, VDbTls, VDbSync, VDbXPrims, VDbCrypt, VDbBackendApi,
  VDbFactory, VDbBase64;

type
  TVdbPgServer = class;

  { P-180: SCRAM-SHA-256 dogrulayicisi. Parola sunucuda SAKLANMAZ;
    yalnizca tuz, iterasyon ve turetilmis anahtarlar tutulur. }
  TVdbPgScramUser = record
    Salt: TBytes;
    Iterations: Integer;
    StoredKey: TBytes;
    ServerKey: TBytes;
    { F-46 (SKILL6 02): kimligi dogrulanan kullanici hangi SQL rolune
      baglanir? Bos ise (ve AllowUnmappedUsers kapaliysa) baglanti
      reddedilir; eskiden dogrulanan kullanici sinirsiz motor yoneticisi
      sayiliyordu. }
    SqlRole: string;
  end;

  { R-4: kullanici basina kimlik dogrulama cezasi. Sunucu belleğinde
    tutulur (diske yazilmaz); yeniden baslatma sifirlar. Zaman alanlari
    monotonik saatte (ms) tutulur; duvar saati degil. }
  TVdbPgAuthPenalty = record
    Failures: Integer;
    FirstAt: Int64;
    LockedUntil: Int64;
  end;

  { M1: ham soket veya TLS oturumu uzerinden okuma/yazma. TLS
    baslatilana kadar tum trafik ham soketten gider; SSLRequest
    geldiginde StartTls ile yukseltilir. }
  TVdbPgIo = class
  private
    FSock: TVdbSocket;
    FTls: TVdbTlsSession;
    FTlsErr: string;
    { v3.69 / SKILL6 05: MUTLAK okuma son tarihi (monotonik ms). 0 = eski
      davranis (yalniz SO_RCVTIMEO, her recv icin ayri sure). Cagiran
      taraf her protokol mesajinin BASINDA tazeler; boylece baslik,
      uzunluk ve govde AYNI son tarihe tabi olur ve istemci kucuk
      parcalar gondererek toplam sureyi uzatamaz. }
    FBitisTick: QWord;
    { v3.69: yazma butcesi (ms). Her SendAll cagrisinda yeniden hesaplanir
      (now + butce). Bilerek SAKLANMAZ: uzun bir sonuc kumesi yollarken
      bayat bir son tarih yuzunden yazma basarisiz olmasin. }
    FSendBudgetMs: Integer;
    { SKILL10: TLS'te tek bir OpenSSL cagrisi icin soket zaman asimlari
      gecici olarak kisaltilir; islem bitince sunucu yapilandirmasina
      (FReadMs/FSendMs) geri donulur. }
    FReadMs: Integer;
    FSendMs: Integer;
    { SKILL10: baska bir is parcacigi (Stop) bu IO'yu iptal ettiginde 1
      olur. Windows'ta shutdown() bloklu select()'i uyandirmadigi icin
      okuma/yazma donguleri bu bayragi her dilimde denetler; boylece Stop
      is parcaciginin okuma zaman asimini (30 s) beklemez. }
    FWake: Integer;
    procedure RestoreSockTimeouts;
  public
    constructor Create(ASock: TVdbSocket);
    destructor Destroy; override;
    function StartTls(ACtx: TVdbTlsContext): Boolean;
    function RecvAll(var ABuf; ALen: Integer): Boolean;
    function SendAll(const ABuf; ALen: Integer): Boolean;
    function RecvU8(out AV: Byte): Boolean;
    function SendU8(AV: Byte): Boolean;
    procedure Shutdown;
    { v3.69: okuma son tarihini simdiden itibaren AMs yapar. AMs <= 0
      son tarihi kaldirir (eski davranis). }
    procedure SetDeadlineMs(AMs: Integer);
    { v3.69: bu IO uzerinden yazma butcesi. 0 = eski davranis. }
    procedure SetSendBudgetMs(AMs: Integer);
    property Sock: TVdbSocket read FSock;
    property Tls: TVdbTlsSession read FTls;
    property TlsError: string read FTlsErr;
    property DeadlineTick: QWord read FBitisTick;
  end;

  TVdbPgConn = class(TThread)
  private
    FServer: TVdbPgServer;
    FIO: TVdbPgIo;
    FSql: TVSql;
    { v3.69 / SKILL6 05: bu baglantiya ozgu BackendKeyData. Onceden her
      baglantiya (1, 0) gonderiliyordu: istemci CancelRequest gonderdiginde
      hangi baglantinin iptal edilecegi ayirt EDILEMEZDI. PID once, secret
      sonra yazilir; HandleCancel ikisini birden dogrular. }
    FPid: LongInt;
    FSecret: LongInt;
    function GetSock: TVdbSocket;
    function DoScramAuth(const AStartupUser: string): Boolean;
  protected
    procedure Execute; override;
  public
    constructor Create(AServer: TVdbPgServer; ASock: TVdbSocket);
    destructor Destroy; override;
    procedure Wake;
    { v3.69: baska bir is parcacigindan (CancelRequest isleyen kabul
      parcacigi) cagrilir. Yalnizca atomik bir bayrak kurar; motorun kendi
      TX/statement sinirlarinda guvenli noktalarda iptal edilir. }
    procedure RequestCancel;
    procedure SetBackendKey(APid, ASecret: LongInt);
    property BackendPid: LongInt read FPid;
    property BackendSecret: LongInt read FSecret;
    property Sock: TVdbSocket read GetSock;
  end;

  TVdbPgAccept = class(TThread)
  private
    FServer: TVdbPgServer;
  protected
    procedure Execute; override;
  public
    constructor Create(AServer: TVdbPgServer);
  end;

  { v3.60 / SKILL5 9.1: zaman asimi kurma kancasi. nil ise gercek
    `VdbSockSetTimeouts` cagrilir. Yalniz test icindir: gercek bir sokette
    `setsockopt(SO_RCVTIMEO)` hatasini tetiklemenin tasinabilir bir yolu
    yok; kapinin fail-closed davranisini olcebilmek icin bu kanca gerekir.
    Uretimde nil kalir, davranis degismez. }
  TVdbPgSockTimeoutFunc = function(ASock: TVdbSocket;
    ARecvMs: Integer; ASendMs: Integer): Boolean;

  TVdbPgServer = class
  private
    FDir: string;
    FPort: Word;
    FListen: TVdbSocket;
    { P-182: sunucu artik v3 motorunu kullanir (VdbOpenOrCreate). Onceden
      TVDb (v2) uzerinden aciliyordu; bu, sunucunun yeni dosyalari VODB
      biciminde olusturmasi ve motor metriklerinin gorunmemesi demekti. }
    FBe: IVdbBackend;
    Ftb: TVTableDb;
    FConnsLock: TCriticalSection;
    FConns: TList;
    { v3.60: zaman asimi kurma kancasi (bkz. TVdbPgSockTimeoutFunc). }
    FSockTimeoutFunc: TVdbPgSockTimeoutFunc;
    FAccept: TVdbPgAccept;
    FReady: Boolean;
    FStopping: Boolean;
    FLastErr: string;
    FServed: Integer;
    FMaxConns: Integer;
    FTls: TVdbTlsContext;
    FTlsCert: string;
    FTlsKey: string;
    FAuth: TDictionary<string, TVdbPgScramUser>;
    FAuthLock: TCriticalSection;
    FRequireTls: Boolean;
    { R-4: dinleme arayuzu. v3.61'den itibaren varsayilan '127.0.0.1'
      (yalniz yerel); tum arayuzler icin acikca '0.0.0.0' verilmelidir ve
      bu durumda kimlik dogrulama + zorunlu TLS sarttir (bkz. F-37).
      Start'tan once ayarlanir. }
    FBindHost: string;
    { F-37: uzak (loopback disi) dinlemeyi guvenlik kosullari saglanmadan
      acmaya izin verir. Varsayilan False. Yalniz TLS'i disarida sonlandiran
      bir vekil arkasinda bilincli bir kurulum icindir; asla varsayilan
      olmamalidir. }
    FAllowInsecureRemote: Boolean;
    { F-46 (SKILL6 02): kullanici listesi tanimliyken bile rolu
      eslenmemis kullanicilarin baglanmasina izin verir. Varsayilan False
      (reddet). True yalniz eski davranisi bilincli olarak korumak icindir. }
    FAllowUnmappedUsers: Boolean;
    { R-4: kimlik dogrulama denemesi sinirlama (throttling/lockout).
      Basarisiz denemeler kullanici basina sayilir; esik asilinca kisa
      sureli kilit uygulanir. Ayarlar Start'tan once veya calisirken
      degistirilebilir. }
    FAuthPenalty: TDictionary<string, TVdbPgAuthPenalty>;
    FTotalFailures: Integer;
    FTotalFailStart: Int64;
    FAuthMaxFailures: Integer;
    FAuthFailureWindowSec: Integer;
    FAuthLockoutSec: Integer;
    FAuthGlobalMaxFailures: Integer;
    { v3.56 / Sprint E (7.1 + 7.2 + 7.3): ag kaynak sinirlari. Hepsi
      Start'tan once veya calisirken degistirilebilir; 0 = ilgili sinir
      devre disi. Varsayilanlar ESKI davranisi korur (64 MiB mesaj), yalniz
      zaman asimlari yenidir: onceden HIC yoktu. }
    FReadTimeoutMs: Integer;
    FWriteTimeoutMs: Integer;
    FMaxMessageBytes: Integer;
    FCopyMaxBytes: Int64;
    { v3.64 (SKILL5 9.5 + 10.1): portal ve prepared statement kaynak
      sinirlari. Onceden Stmts/Portals sozlukleri ve TPgPortal.Res
      sinirsizdi: bir istemci Sync gondermeden binlerce portal acip her
      birine tam sonuc kumesi koyabiliyordu (baglanti basina sinirsiz
      bellek). 0 = ilgili sinir devre disi. }
    FMaxPrepared: Integer;
    FMaxStmtSqlBytes: Int64;
    FMaxPortals: Integer;
    FMaxPortalResultBytes: Int64;
    { v3.69 / SKILL6 05: CancelRequest destegi. Her baglantiya BENZERSIZ
      bir backend PID ve tahmin edilemez bir secret verilir; CancelRequest
      (kod 80877102) geldiginde yalnizca ikisi de eslesen baglanti iptal
      edilir. FNextBackendPid atomik artar (1000'den baslar).
      SKILL10: secret artik OS CSPRNG'den gelir (VDbCryptRandom); eski
      xorshift32 kriptografik degildi ve durumu tahmin edilebiliyordu.
      RNG basarisiz olursa NextSecret 0 doner ve baglanti REDDEDILIR. }
    FNextBackendPid: LongInt;
    FCancelHits: Integer;
    { v3.69 / SKILL6 05: sorgu yurutme icin varsayilan statement_timeout
      (ms). 0 = kapali (eski davranis). Baglanti basinda SQL oturumuna
      aktarilir; oturum `SET statement_timeout` ile kendisi icin
      degistirebilir. }
    FQueryTimeoutMs: Integer;
    function NextBackendPid: LongInt;
    function NextSecret: LongInt;
    { v3.69: CancelRequest islemi. Eslesen baglanti varsa iptal eder ve
      True doner. Baska bir baglanti ASLA etkilenmez. }
    function HandleCancel(APid, ASecret: LongInt): Boolean;
    function GetCancelHits: Integer;
    function GetConnCount: Integer;
    function GetAuthRequired: Boolean;
    procedure SetMaxConns(AValue: Integer);
    procedure AddConn(AConn: TVdbPgConn);
    { P-185: bitmis (Finished) baglanti thread'lerini listedan atip
      serbest birakir; kabul dongusu kapasite kontrolu ONCESI cagirir.
      Eskiden olu thread'ler slot sayilmaya devam ediyor, 64 kez
      art arda baglanip ayrilan istemci sunucuyu yeni baglantiya
      kalici olarak kapatuyordu. }
    procedure GcFinished;
    procedure CloseEngine;
    procedure CloseTls;
    function GetTlsActive: Boolean;
  public
    constructor Create(const ADir: string; APort: Word);
    destructor Destroy; override;
    function Start(out AErr: string): Boolean;
    procedure Stop;
    { TLS'i etkinlestirir. Start'tan once cagrilmalidir. Sertifika ve
      anahtar PEM dosyasidir; ikisi de zorunludur. }
    procedure SetTlsFiles(const ACertFile, AKeyFile: string);
    { P-180: SCRAM-SHA-256 kullanicisi ekler. En az bir kullanici varsa
      kimlik dogrulama ZORUNLU olur; hic kullanici yoksa davranis eskisi
      gibi trust'tir. Start'tan once cagrilmalidir. }
    procedure AddUser(const AUser, APassword: string;
      AIterations: Integer = 15000; const ASqlRole: string = '');
    procedure ClearUsers;
    { F-46 (SKILL6 02): kullanici -> SQL rolu eslemesi. ASqlRole bos ise
      kullanici kimligi dogrulanir ama hicbir role baglanmaz; bu durumda
      varsayilan olarak baglanti reddedilir (bkz. AllowUnmappedUsers). }
    function UserRole(const AUser: string): string;
    property AllowUnmappedUsers: Boolean read FAllowUnmappedUsers
      write FAllowUnmappedUsers;
    { R-4: kimlik dogrulama denemesi sinirlama. Basarisiz denemeler
      kullanici basina sayilir; AuthMaxFailures esigi asilinca
      AuthLockoutSeconds boyunca o kullanici reddedilir. Tum kullanicilar
      icin toplam deneme AuthGlobalMaxFailures'i asarsa (parola taramasi)
      herkes gecici olarak kilitlenir. 0 = ilgili sinir devre disi.
      Cezalar yalniz bellekte tutulur. }
    procedure NoteAuthFailure(const AUser: string);
    procedure NoteAuthSuccess(const AUser: string);
    function AuthLocked(const AUser: string): Boolean;
    function AuthFailureCount(const AUser: string): Integer;
    procedure AuthReset;
    { P-182: /metrics ucu icin metin anlik goruntusu. Sunucu hazir degilse
      bos doner. Her cagride kisa omurlu bir TVSql acilir; agirlikli is
      yapmaz (motorda yalniz sayac okunur). }
    function MetricsSnapshot: string;
    property AuthRequired: Boolean read GetAuthRequired;
    { True ise TLS'siz baglanti kimlik dogrulamadan once reddedilir.
      TLS sertifikasi ayarlanmamissa Start basarisiz olur. }
    property RequireTls: Boolean read FRequireTls write FRequireTls;
    { R-4: dinleme arayuzu (noktali IPv4). Varsayilan '127.0.0.1'.
      v3.61 / F-37: uzak bir adres, kimlik dogrulama ve zorunlu TLS
      olmadan reddedilir. }
    property BindHost: string read FBindHost write FBindHost;
    { F-37: uzak dinlemeyi guvenlik kosullari olmadan acmaya izin verir.
      Varsayilan False; acmak bilincli bir risk kabuludur. }
    property AllowInsecureRemote: Boolean read FAllowInsecureRemote
      write FAllowInsecureRemote;
    { F-37: mevcut ayarlarla uzak dinlemenin guvenli olup olmadigini
      bildirir. Bos dize = kabul; degilse Turkce gerekceyi doner.
      Ag acmadan saf karar verir (kapi bunu dogrudan olcer). }
    function ExposureError: string;
    property AuthMaxFailures: Integer read FAuthMaxFailures
      write FAuthMaxFailures;
    property AuthFailureWindowSeconds: Integer read FAuthFailureWindowSec
      write FAuthFailureWindowSec;
    property AuthLockoutSeconds: Integer read FAuthLockoutSec
      write FAuthLockoutSec;
    property AuthGlobalMaxFailures: Integer read FAuthGlobalMaxFailures
      write FAuthGlobalMaxFailures;
    property Ready: Boolean read FReady;
    property Port: Word read FPort;
    property LastError: string read FLastErr;
    property Served: Integer read FServed;
    property Dir: string read FDir;
    property TlsActive: Boolean read GetTlsActive;
    { v3.56: baglanti basina okuma zaman asimi (ms). Bu sure icinde bir
      sonraki mesaj baslamazsa baglanti kontrollu kapatilir; boylece tek
      bayt gonderip bekleyen istemci slot/is parcacigi tutamaz. Varsayilan
      30000; 0 = sinirsiz (eski davranis). }
    property ReadTimeoutMs: Integer read FReadTimeoutMs write FReadTimeoutMs;
    { v3.56: yazma zaman asimi (ms). Istemci yaniti okumadan soketi acik
      tutarsa yazma bloklanmaz. Varsayilan 30000; 0 = sinirsiz. }
    property WriteTimeoutMs: Integer read FWriteTimeoutMs write FWriteTimeoutMs;
    { v3.60: zaman asimi kurma kancasi (yalniz test). nil = gercek cagri. }
    property SockTimeoutFunc: TVdbPgSockTimeoutFunc read FSockTimeoutFunc
      write FSockTimeoutFunc;
    { v3.56: tek bir protokol mesajinin govdesi icin ust sinir. Varsayilan
      64 MiB (eski sabit). Asimda istemciye kontrollu hata gonderilip
      baglanti kapatilir; sunucu calismaya devam eder. }
    property MaxMessageBytes: Integer read FMaxMessageBytes
      write FMaxMessageBytes;
    { v3.56: tek bir COPY ... FROM STDIN isleminin TOPLAM veri siniri
      (bayt). Varsayilan 256 MiB; 0 = sinirsiz. Asimda gecici dosya
      silinir, islem geri alinir ve istemciye hata doner. }
    property CopyMaxBytes: Int64 read FCopyMaxBytes write FCopyMaxBytes;
    { v3.64 (SKILL5 9.5): baglanti basina NAMED prepared statement siniri.
      Varsayilan 512; 0 = sinirsiz. Asimda istemciye kontrollu hata doner,
      baglanti Sync'e kadar mesaj yutar (protokol bozulmaz). }
    property MaxPrepared: Integer read FMaxPrepared write FMaxPrepared;
    { v3.64 (SKILL5 9.5): baglanti basina toplam prepared SQL metni siniri
      (bayt). Varsayilan 4 MiB; 0 = sinirsiz. Boylece cok sayida kucuk
      statement da metin olarak sinirsiz birikemez. }
    property MaxStmtSqlBytes: Int64 read FMaxStmtSqlBytes
      write FMaxStmtSqlBytes;
    { v3.64 (SKILL5 9.5): baglanti basina portal siniri. Varsayilan 256;
      0 = sinirsiz. Sync gondermeden portal acip sonuc tutma saldirisini
      sinirlar; Sync zaten tum portallari dusurur. }
    property MaxPortals: Integer read FMaxPortals write FMaxPortals;
    { v3.64 (SKILL5 9.5 + 10.1): baglanti basina portal SONUC bellegi
      siniri (bayt, hucre metinleri + kayit basina 8 bayt ust tahmini).
      Varsayilan 64 MiB; 0 = sinirsiz. Asimda sonuc DERHAL birakilir ve
      istemciye kontrollu hata doner; surec OOM ile olmez. }
    property MaxPortalResultBytes: Int64 read FMaxPortalResultBytes
      write FMaxPortalResultBytes;
    { v3.69 / SKILL6 05: sorgu yurutme zaman asimi (ms). 0 = kapali.
      Baglanti basinda SQL oturumuna aktarilir; asimda istemciye
      SQLSTATE 57014 (query_canceled) doner ve statement geri alinir. }
    property QueryTimeoutMs: Integer read FQueryTimeoutMs
      write FQueryTimeoutMs;
    { v3.69: basarili CancelRequest sayisi (test/gozlem icin). }
    property CancelHits: Integer read GetCancelHits;
    { Eszamanli TCP baglanti siniri (varsayilan 64). 1..4096 araligina
      kirpilir; Start'tan once veya calisirken degistirilebilir. }
    property MaxConns: Integer read FMaxConns write SetMaxConns;
    { v3.56: kilit altinda okunan canli baglanti sayisi (test/gözlem icin).
      Accept dongusu kapasite kararini da bununla verir; onceden kilit
      alinmadan FConns.Count okunuyordu. }
    property ConnCount: Integer read GetConnCount;
  end;

implementation

const
  { SKILL6 04: portal basina tek seferde cekilen satir sayisi. Bellek
    ust siniri bu pencereyle sinirlidir; istemci yavas ise geri basinc
    soket gonderiminden gelir (bir sonraki parca ancak gonderim bitince
    cekilir). }
  VDB_PORTAL_CHUNK = 256;

type
  TPgPortal = record
    Sql: string;
    Params: TStrArray;
    // F-49 (SKILL6 03): hangi parametreler Bind'de NULL (-1) geldi.
    ParamsNull: TNulArr;
    Done: Boolean;
    { SKILL6 04: Res artik TUM sonuc degil, YALNIZCA su anki tampon
      parcasidir (en fazla VDB_PORTAL_CHUNK satir). Gercek satirlar
      Cur imlecinden parca parca cekilir. }
    Res: TSqlResult;
    BufPos: Integer;             // tamponda gonderilmis satir
    Cur: TVdbRowCursor;          // akis imleci (nil = henuz acilmadi)
    Bytes: Int64;                // imlecte canli tutulan tahmini bayt
    Err: string;
    ResFmts: array of Integer;   // M1: 0=metin, 1=binary
    { v3.64 (SKILL5 10.1): Execute maxRows ile parca parca gonderim icin
      "simdiye kadar gonderilen satir" imleci. Sorgu BIR KEZ calisir; sonraki
      Execute'lar kaldigi yerden devam eder (PostgreSQL semantigi). }
    Sent: Integer;
  end;

  { M1: prepared statement; ParamOids uzunlugu parametre sayisidir. }
  TPgStmt = record
    Sql: string;
    ParamOids: array of LongInt;
  end;

  { M1: COPY ... FROM STDIN / TO STDOUT (yalniz basit sorgu). }
  TPgCopySpec = record
    TableName: string;
    Query: string;        // COPY (SELECT ...) TO STDOUT
    IsQuery: Boolean;
    Cols: TStrArray;
    Options: string;
    FromStdin: Boolean;
    ToStdout: Boolean;
    Format: string;       // csv | text
    Delimiter: string;
    NullStr: string;
    Quote: string;
    Header: Boolean;
  end;

  { v3.56 / Sprint E: bir istek islenirken gecerli ag kaynak sinirlari.
    Sunucudan gecilir; standalone HandleQuery/HandlePgCopyIn'in sunucuya
    erisimi olmadigi icin tek tek parametre yerine kayit kullanilir. }
  TPgLimits = record
    CopyMaxBytes: Int64;   // 0 = sinirsiz
    MaxChunk: Integer;     // 0 = sinirsiz
    { v3.69 / SKILL6 05: COPY parcalari arasinda MUTLAK okuma son tarihini
      tazelemek icin (0 = eski davranis). }
    ReadTimeoutMs: Integer;
  end;

{ ---------------------------------------------------- ag bayt duzeni (BE) }

function NetI16(V: SmallInt): AnsiString;
var
  u: Word;
begin
  u := Word(V);
  Result := AnsiChar(u shr 8) + AnsiChar(u and $FF);
end;

function NetI32(V: LongInt): AnsiString;
var
  u: Cardinal;
begin
  u := Cardinal(V);
  Result := AnsiChar(u shr 24) + AnsiChar((u shr 16) and $FF) +
    AnsiChar((u shr 8) and $FF) + AnsiChar(u and $FF);
end;

function NetI64(V: Int64): AnsiString;
var
  u: QWord;
  i: Integer;
begin
  { R2-A-13: tek tahsis + indeksle yazma (dongude birlesim yok). }
  u := QWord(V);
  SetLength(Result, 8);
  for i := 7 downto 0 do
    Result[8 - i] := AnsiChar((u shr (i * 8)) and $FF);
end;

function NetF64(D: Double): AnsiString;
var
  u: QWord;
  i: Integer;
begin
  Move(D, u, 8);
  SetLength(Result, 8);
  for i := 7 downto 0 do
    Result[8 - i] := AnsiChar((u shr (i * 8)) and $FF);
end;

function PgMsg(const T: AnsiChar; const Body: AnsiString): AnsiString;
begin
  Result := T + NetI32(Length(Body) + 4) + Body;
end;

{ ------------------------------------------------------ baglanti G/C }
constructor TVdbPgIo.Create(ASock: TVdbSocket);
begin
  inherited Create;
  FSock := ASock;
  FTls := nil;
  FTlsErr := '';
  FBitisTick := 0;
  FSendBudgetMs := 0;
  FReadMs := 0;
  FSendMs := 0;
  FWake := 0;
end;

procedure TVdbPgIo.RestoreSockTimeouts;
begin
  if FSock = VDB_SOCK_INVALID then Exit;
  VdbSockSetTimeouts(FSock, FReadMs, FSendMs);
end;

procedure TVdbPgIo.SetDeadlineMs(AMs: Integer);
begin
  if AMs > 0 then FReadMs := AMs else FReadMs := 0;
  if (AMs > 0) and (FSock <> VDB_SOCK_INVALID) then
    FBitisTick := GetTickCount64 + QWord(AMs)
  else
    FBitisTick := 0;
end;

procedure TVdbPgIo.SetSendBudgetMs(AMs: Integer);
begin
  if AMs > 0 then
  begin
    FSendBudgetMs := AMs;
    FSendMs := AMs;
  end
  else
  begin
    FSendBudgetMs := 0;
    FSendMs := 0;
  end;
end;

destructor TVdbPgIo.Destroy;
begin
  if FTls <> nil then
  begin
    FTls.Free;
    FTls := nil;
  end;
  if FSock <> VDB_SOCK_INVALID then
  begin
    VdbSockClose(FSock);
    FSock := VDB_SOCK_INVALID;
  end;
  inherited Destroy;
end;

function TVdbPgIo.StartTls(ACtx: TVdbTlsContext): Boolean;
var
  sess: TVdbTlsSession;
  err: string;
begin
  Result := False;
  FTlsErr := '';
  if (ACtx = nil) or (FTls <> nil) or (FSock = VDB_SOCK_INVALID) then Exit;
  if not VdbSendU8(FSock, Ord('S')) then Exit;
  sess := nil;
  { SKILL10: el sikismasi da MUTLAK son tarihe tabi; eskiden TLS el
    sikismasi sure sinirsizdi (son tarih yalnizca sonraki okumalarda
    denetleniyordu). }
  if not ACtx.Accept(FSock, sess, err, FBitisTick, @FWake) then
  begin
    FTlsErr := err;
    RestoreSockTimeouts;
    Exit;
  end;
  FTls := sess;
  RestoreSockTimeouts;
  Result := True;
end;

function TVdbPgIo.RecvAll(var ABuf; ALen: Integer): Boolean;
var
  got, n: Integer;
  p: PByte;
begin
  Result := False;
  if ALen < 0 then Exit;
  if ALen = 0 then Exit(True);
  p := @ABuf;
  if FTls <> nil then
  begin
    got := 0;
    try
      while got < ALen do
      begin
        { SKILL10: TLS okumasi artik MUTLAK son tarihe uyar. Once yalnizca
          her parca oncesi denetlenirdi ve tek bir SSL_read soketin
          SO_RCVTIMEO'su (ReadTimeoutMs, varsayilan 30 s) kadar
          bloklayabiliyordu; bu yuzden TLS baglantisi toplam sureyi
          uzatabiliyordu. Artik FTls.Read tek cagrida en fazla
          VDB_TLS_SLICE_MS bloklar ve son tarihi asmaz (-2). }
        if FWake <> 0 then Exit;
        if (FBitisTick <> 0) and (GetTickCount64 >= FBitisTick) then Exit;
        n := FTls.Read(p + got, ALen - got, FBitisTick);
        if n = -2 then Exit;          // son tarih asimi
        if n <= 0 then Exit;
        Inc(got, n);
      end;
    finally
      RestoreSockTimeouts;
    end;
    Exit(True);
  end;
  Result := VdbRecvAllDl(FSock, ABuf, ALen, FBitisTick, @FWake);
end;

function TVdbPgIo.SendAll(const ABuf; ALen: Integer): Boolean;
var
  sent, n: Integer;
  p: PByte;
  bitis: QWord;
begin
  Result := False;
  if ALen < 0 then Exit;
  if ALen = 0 then Exit(True);
  p := @ABuf;
  bitis := 0;
  if FSendBudgetMs > 0 then bitis := GetTickCount64 + QWord(FSendBudgetMs);
  if FTls <> nil then
  begin
    sent := 0;
    try
      while sent < ALen do
      begin
        { SKILL10: yazma da mutlak butceye uyar; tek bir SSL_write
          VDB_TLS_SLICE_MS'ten fazla bloklamaz. }
        if FWake <> 0 then Exit;
        if (bitis <> 0) and (GetTickCount64 >= bitis) then Exit;
        n := FTls.Write(p + sent, ALen - sent, bitis);
        if n = -2 then Exit;
        if n <= 0 then Exit;
        Inc(sent, n);
      end;
    finally
      RestoreSockTimeouts;
    end;
    Exit(True);
  end;
  Result := VdbSendAllDl(FSock, ABuf, ALen, bitis, @FWake);
end;

function TVdbPgIo.RecvU8(out AV: Byte): Boolean;
begin
  Result := RecvAll(AV, 1);
end;

function TVdbPgIo.SendU8(AV: Byte): Boolean;
begin
  Result := SendAll(AV, 1);
end;

procedure TVdbPgIo.Shutdown;
begin
  { SKILL10: bayrak ONCE kurulur. Windows'ta bloklu select() shutdown() ile
    uyanmadigi olculdu; donguler bayragi dilim basinda gorup cikar. }
  InterlockedExchange(FWake, 1);
  if FSock <> VDB_SOCK_INVALID then
    VdbSockShutdown(FSock);
end;

function RecvI32(S: TVdbPgIo; out V: LongInt): Boolean;
var
  b: array[0..3] of Byte;
begin
  Result := S.RecvAll(b, 4);
  if Result then
    V := LongInt((Cardinal(b[0]) shl 24) or (Cardinal(b[1]) shl 16) or
      (Cardinal(b[2]) shl 8) or Cardinal(b[3]));
end;

function NetToI32(const S: AnsiString; Ofs: Integer): LongInt;
begin
  Result := LongInt((Cardinal(Ord(S[Ofs])) shl 24) or
    (Cardinal(Ord(S[Ofs + 1])) shl 16) or
    (Cardinal(Ord(S[Ofs + 2])) shl 8) or Cardinal(Ord(S[Ofs + 3])));
end;

function ReadCStr(const Buf: AnsiString; var P: Integer; out AOk: Boolean): string;
// F-43: protokol alanlari NUL ile sonlanmalidir. ONCEDEN sonlandirici
// yoksa sessizce tamponun sonuna kadar okunup gecerli sayiliyordu; bozuk
// bir istemci ayni tampondaki sonraki alanlari yutuyor ve istek yanlis
// yorumlanabiliyordu. AOk = False: NUL bulunamadi (cagiran reddeder).
var
  st: Integer;
begin
  Result := '';
  AOk := False;
  st := P;
  while (P <= Length(Buf)) and (Buf[P] <> #0) do Inc(P);
  if P > Length(Buf) then
  begin
    // Sonlandirici yok: tamponun geri kalanini alan olarak DONDURME.
    P := Length(Buf) + 1;
    Exit;
  end;
  AOk := True;
  if P > st then
    Result := Copy(Buf, st, P - st);
  Inc(P);   // #0'i atla
end;

{ -------------------------------------------------------- mesaj uretimi }

function AuthOkMsg: AnsiString;
begin
  Result := PgMsg('R', NetI32(0));
end;

function ParamMsg(const Nm, Val: string): AnsiString;
begin
  Result := PgMsg('S', Nm + #0 + Val + #0);
end;

function BackendKeyMsg(Pid, Secret: LongInt): AnsiString;
begin
  Result := PgMsg('K', NetI32(Pid) + NetI32(Secret));
end;

function ReadyMsg: AnsiString;
begin
  Result := PgMsg('Z', 'I');
end;

function PgOidOf(Ct: Byte): LongInt;
// M1: motor kolon tipi -> PostgreSQL OID. Tum degerler metin olarak
// gonderilir; OID istemcinin dogru tip cozumlemesi icin bildirilir.
begin
  case Ct of
    VCT_INT:      Result := 20;    // int8
    VCT_FLOAT:    Result := 701;   // float8
    VCT_BOOL:     Result := 16;    // bool
    VCT_DATE:     Result := 1082;  // date
    VCT_DATETIME: Result := 1114;  // timestamp
  else
    Result := 25;                  // text
  end;
end;

function PgFmtAt(const Fmts: array of Integer; Ix: Integer): Integer;
begin
  if Length(Fmts) = 0 then Exit(0);
  if Length(Fmts) = 1 then Exit(Fmts[0]);
  if (Ix >= 0) and (Ix <= High(Fmts)) then Exit(Fmts[Ix]);
  Result := 0;
end;

function RowDescMsgFmt(const Fields: TStrArray; const Types: TByteArray;
  const Fmts: array of Integer): AnsiString;
var
  sb: TStringBuilder;
  i: Integer;
  oid: LongInt;
begin
  { R2-A-13: sutun basina AnsiString birlestirme O(n^2) idi; kapasiteli
    tek tampon kullan. }
  sb := TStringBuilder.Create(64 + Length(Fields) * 20);
  try
    sb.Append(NetI16(Length(Fields)));
    for i := 0 to High(Fields) do
    begin
      if i < Length(Types) then oid := PgOidOf(Types[i]) else oid := 25;
      sb.Append(Fields[i]);
      sb.Append(#0);
      sb.Append(NetI32(0));
      sb.Append(NetI16(0));
      sb.Append(NetI32(oid));
      sb.Append(NetI16(-1));
      sb.Append(NetI32(-1));
      sb.Append(NetI16(PgFmtAt(Fmts, i)));
    end;
    Result := PgMsg('T', sb.ToString);
  finally
    sb.Free;
  end;
end;

function RowDescMsg(const Fields: TStrArray;
  const Types: TByteArray): AnsiString;
begin
  Result := RowDescMsgFmt(Fields, Types, []);
end;

{ M1: tek bir sonuc degerini istenen formatta kodlar. Donus uzunlugu
  DataRow tarafindan yazilir. Bilinmeyen donusumde ham metin kullanilir. }
function PgBinText(const V: string; Oid: LongInt): AnsiString;
var
  i64: Int64;
  dt, ep: TDateTime;
  y, mo, d, hh, mi, ss: Integer;
  days: LongInt;
  us: Int64;
  dval: Double;
  code: Integer;
begin
  case Oid of
    16: begin
      if (V = '1') or SameText(V, 'true') or SameText(V, 't') then
        Result := #1 else Result := #0;
    end;
    20: Result := NetI64(StrToInt64Def(V, 0));
    21: Result := NetI16(SmallInt(StrToInt64Def(V, 0)));
    23: Result := NetI32(LongInt(StrToInt64Def(V, 0)));
    700: begin
      dval := 0;
      Val(V, dval, code);
      Result := NetF64(dval);
    end;
    701: begin
      dval := 0;
      Val(V, dval, code);
      Result := NetF64(dval);
    end;
    1082: begin
      // PostgreSQL date: 2000-01-01'den gun sayisi (int32).
      Result := NetI32(0);
      if Length(V) >= 10 then
      begin
        y := StrToIntDef(Copy(V, 1, 4), 0);
        mo := StrToIntDef(Copy(V, 6, 2), 0);
        d := StrToIntDef(Copy(V, 9, 2), 0);
        if TryEncodeDate(y, mo, d, dt) then
        begin
          ep := EncodeDate(2000, 1, 1);
          days := Trunc(dt - ep);
          Result := NetI32(days);
        end;
      end;
    end;
    1114: begin
      // PostgreSQL timestamp: 2000-01-01'den mikrosaniye (int64).
      Result := NetI64(0);
      if Length(V) >= 19 then
      begin
        y := StrToIntDef(Copy(V, 1, 4), 0);
        mo := StrToIntDef(Copy(V, 6, 2), 0);
        d := StrToIntDef(Copy(V, 9, 2), 0);
        hh := StrToIntDef(Copy(V, 12, 2), 0);
        mi := StrToIntDef(Copy(V, 15, 2), 0);
        ss := StrToIntDef(Copy(V, 18, 2), 0);
        if TryEncodeDate(y, mo, d, dt) and TryEncodeTime(hh, mi, ss, 0, ep) then
        begin
          dt := dt + ep;
          us := Round((dt - EncodeDate(2000, 1, 1)) * 86400.0 * 1000000.0);
          Result := NetI64(us);
        end;
      end;
    end;
  else
    Result := V;
  end;
end;

function DataRowMsgFmt(const Row: TStrArray; const Types: TByteArray;
  const Fmts: array of Integer; const Nulls: TNulArr = nil): AnsiString;
var
  sb: TStringBuilder;
  i: Integer;
  v: AnsiString;
  oid: LongInt;
begin
  { R2-A-13: hucre basina birlestirme yerine kapasiteli tek tampon. }
  sb := TStringBuilder.Create(64 + Length(Row) * 16);
  try
    sb.Append(NetI16(Length(Row)));
    for i := 0 to High(Row) do
    begin
      { F-49 (SKILL6 03): gercek NULL PostgreSQL'de uzunluk -1'dir.
        Maske yoksa eski davranis (bos metin) korunur. }
      if (Nulls <> nil) and (i < Length(Nulls)) and Nulls[i] then
      begin
        sb.Append(NetI32(-1));
        Continue;
      end;
      if PgFmtAt(Fmts, i) = 1 then
      begin
        if i < Length(Types) then oid := PgOidOf(Types[i]) else oid := 25;
        v := PgBinText(Row[i], oid);
      end
      else
        v := Row[i];
      sb.Append(NetI32(Length(v)));
      sb.Append(v);
    end;
    Result := PgMsg('D', sb.ToString);
  finally
    sb.Free;
  end;
end;

function DataRowMsg(const Row: TStrArray; const Nulls: TNulArr = nil): AnsiString;
begin
  Result := DataRowMsgFmt(Row, nil, [], Nulls);
end;

{ F-49 (SKILL6 03): sonuc satirinin NULL maskesi (bilinmiyorsa nil). }
function PgRowNulls(const Res: TSqlResult; Idx: Integer): TNulArr;
begin
  Result := nil;
  if Length(Res.RowNulls) <> Length(Res.Rows) then Exit;
  if (Idx < 0) or (Idx > High(Res.RowNulls)) then Exit;
  Result := Res.RowNulls[Idx];
end;

function ParamDescMsg(const Oids: array of LongInt): AnsiString;
var
  sb: TStringBuilder;
  i: Integer;
begin
  { R2-A-13: parametre basina birlesim yerine tek tampon. }
  sb := TStringBuilder.Create(2 + Length(Oids) * 4);
  try
    sb.Append(NetI16(Length(Oids)));
    for i := 0 to High(Oids) do
      sb.Append(NetI32(Oids[i]));
    Result := PgMsg('t', sb.ToString);
  finally
    sb.Free;
  end;
end;

{ M1: PostgreSQL binary parametre -> VDB metin degeri. }
function PgParamText(const Raw: AnsiString; Fmt: Integer;
  Oid: LongInt): string;
var
  b1, b2, b3, b4: Byte;
  u32: Cardinal;
  u64: QWord;
  i64: Int64;
  f32: Single;
  f64: Double;
  k: Integer;
begin
  if Fmt = 0 then Exit(Raw);          // metin formati
  if Fmt <> 1 then
    raise Exception.CreateFmt('gecersiz parametre formati: %d', [Fmt]);
  if Oid = 0 then Oid := 25;          // tur belirtilmemis -> metin

  case Oid of
    16: begin                         // bool
      if Length(Raw) <> 1 then
        raise Exception.Create('bool parametre uzunlugu 1 olmali');
      if Raw[1] <> #0 then Result := 'True' else Result := 'False';
    end;
    21: begin                         // int2
      if Length(Raw) <> 2 then
        raise Exception.Create('int2 parametre uzunlugu 2 olmali');
      b1 := Ord(Raw[1]); b2 := Ord(Raw[2]);
      Result := IntToStr(SmallInt((Word(b1) shl 8) or b2));
    end;
    23: begin                         // int4
      if Length(Raw) <> 4 then
        raise Exception.Create('int4 parametre uzunlugu 4 olmali');
      b1 := Ord(Raw[1]); b2 := Ord(Raw[2]);
      b3 := Ord(Raw[3]); b4 := Ord(Raw[4]);
      u32 := (Cardinal(b1) shl 24) or (Cardinal(b2) shl 16) or
        (Cardinal(b3) shl 8) or Cardinal(b4);
      Result := IntToStr(LongInt(u32));
    end;
    20: begin                         // int8
      if Length(Raw) <> 8 then
        raise Exception.Create('int8 parametre uzunlugu 8 olmali');
      u64 := 0;
      for k := 1 to 8 do
        u64 := (u64 shl 8) or Ord(Raw[k]);
      Move(u64, i64, SizeOf(i64));
      Result := IntToStr(i64);
    end;
    700: begin                        // float4
      if Length(Raw) <> 4 then
        raise Exception.Create('float4 parametre uzunlugu 4 olmali');
      b1 := Ord(Raw[1]); b2 := Ord(Raw[2]);
      b3 := Ord(Raw[3]); b4 := Ord(Raw[4]);
      u32 := (Cardinal(b1) shl 24) or (Cardinal(b2) shl 16) or
        (Cardinal(b3) shl 8) or Cardinal(b4);
      Move(u32, f32, SizeOf(f32));
      Result := VDbFloatToStr(f32);
    end;
    701: begin                        // float8
      if Length(Raw) <> 8 then
        raise Exception.Create('float8 parametre uzunlugu 8 olmali');
      u64 := 0;
      for k := 1 to 8 do
        u64 := (u64 shl 8) or Ord(Raw[k]);
      Move(u64, f64, SizeOf(f64));
      Result := VDbFloatToStr(f64);
    end;
    18, 19, 25, 1042, 1043:           // char/name/text/varchar
      Result := Raw;
  else
    raise Exception.CreateFmt(
      'binary parametre tipi desteklenmiyor (OID %d); metin formatinda gonderin',
      [Oid]);
  end;
end;

function CommandMsg(const Tag: string): AnsiString;
begin
  Result := PgMsg('C', Tag + #0);
end;

function PgSqlStateOf(ACode: TVDbErrorCode): string;
begin
  // PostgreSQL SQLSTATE eslemesi; bilinmeyenler genel 42000.
  case ACode of
    ecSyntaxError:         Result := '42601';
    ecTableNotFound:       Result := '42P01';
    ecColumnNotFound:      Result := '42703';
    ecTableExists:         Result := '42P07';
    ecColumnExists:        Result := '42701';
    ecIndexNotFound:       Result := '42704';
    ecIndexExists:         Result := '42P07';
    ecInvalidName:         Result := '42602';
    ecDuplicatePrimaryKey,
    ecUniqueViolation:     Result := '23505';
    ecNotNullViolation:    Result := '23502';
    ecCheckViolation:      Result := '23514';
    ecForeignKeyViolation: Result := '23503';
    ecTypeMismatch:        Result := '42804';
    ecMathError:           Result := '22012';
    ecNumericOutOfRange:   Result := '22003';
    ecInvalidArgument:     Result := '42601';
    ecUnsupported:         Result := '0A000';
    ecTransactionState:    Result := '25000';
    ecSerializationFailure: Result := '40001';
    ecDuplicateSavepoint:  Result := '3B001';
    ecSavepointNotFound:   Result := '3B000';
    ecPoolTimeout:         Result := '53300';
    { v3.69 / SKILL6 05: PG istemcileri iptal/zaman asimini 57014
      (query_canceled) olarak bekler. Onceden bu ikisi de genel '42000'e
      dusuyordu; psql/libpq iptal edildigini ayirt edemiyordu. }
    ecCancelled,
    ecQueryTimeout:        Result := '57014';
    ecPoolClosed:          Result := '08003';
    ecJsonError:           Result := '22P02';
    ecPermissionDenied:    Result := '42501';
    ecObjectExists:        Result := '42710';
    ecNotFound:            Result := '42704';
    ecDatabaseNotOpen:     Result := '08003';
    ecDatabaseNotFound:    Result := '3D000';
    ecDatabaseExists:      Result := '42P04';
    ecDatabaseLocked:      Result := '55006';
    ecIOError:             Result := '58030';
    ecCorrupt, ecHashCollision, ecSchemaCorrupt: Result := 'XX001';
    ecInvalidState:        Result := '55000';
    ecLimit:               Result := '54000';
    ecNone, ecGeneral:     Result := '42000';
  else
    Result := '42000';
  end;
end;

function PgSqlStateOfException(E: Exception): string;
begin
  if E is EVDbException then
    Result := PgSqlStateOf(EVDbException(E).ErrorCode)
  else
    Result := '42000';
end;

function ErrorMsg(const Msg: string; const Code: string): AnsiString; overload;
var
  body: AnsiString;
begin
  body := 'S' + 'ERROR' + #0 + 'V' + 'ERROR' + #0 + 'C' + Code +
    #0 + 'M' + Msg + #0 + #0;
  Result := PgMsg('E', body);
end;

function ErrorMsg(const Msg: string): AnsiString; overload;
begin
  Result := ErrorMsg(Msg, '42000');
end;

function ErrorMsgEx(const Msg: string; E: Exception): AnsiString;
begin
  Result := ErrorMsg(Msg, PgSqlStateOfException(E));
end;

function CommandTag(const Sql: string; const Res: TSqlResult): string;
var
  s, w1, w2: string;
  i, n: Integer;
begin
  if Length(Res.Fields) > 0 then
    Exit('SELECT ' + IntToStr(Length(Res.Rows)));
  s := UpperCase(Trim(Sql));
  w1 := '';
  w2 := '';
  n := 0;
  i := 1;
  while (i <= Length(s)) and (n < 2) do
  begin
    while (i <= Length(s)) and (s[i] = ' ') do Inc(i);
    if i > Length(s) then Break;
    if n = 0 then
    begin
      while (i <= Length(s)) and (s[i] <> ' ') do
      begin
        w1 := w1 + s[i];
        Inc(i);
      end;
    end
    else
    begin
      while (i <= Length(s)) and (s[i] <> ' ') do
      begin
        w2 := w2 + s[i];
        Inc(i);
      end;
    end;
    Inc(n);
  end;
  if w1 = 'INSERT' then Exit('INSERT 0 ' + IntToStr(Res.Affected));
  if w1 = 'UPDATE' then Exit('UPDATE ' + IntToStr(Res.Affected));
  if w1 = 'DELETE' then Exit('DELETE ' + IntToStr(Res.Affected));
  if ((w1 = 'CREATE') or (w1 = 'DROP') or (w1 = 'ALTER')) and (w2 <> '') then
    Exit(w1 + ' ' + w2);
  if w1 = '' then Exit('SELECT 0');
  Result := w1;
end;

function SendPg(S: TVdbPgIo; const M: AnsiString): Boolean;
begin
  Result := False;
  if M = '' then Exit(True);
  Result := S.SendAll(M[1], Length(M));
end;

{ ------------------------------------------------ startup + basit sorgu }

{ v3.69 / SKILL6 05: startup paketinin sonucu. srCancel: istemci
  CancelRequest (kod 80877102) gonderdi; yanit YOKTUR, baglanti kapanir. }
type
  TPgStartupResult = (srStartup, srCancel, srFail);

function ReadStartup(S: TVdbPgIo; ATls: TVdbTlsContext;
  out AUser: string; out ACancelPid, ACancelSecret: LongInt): TPgStartupResult;
var
  len, code: LongInt;
  body: AnsiString;
  p: Integer;
  k, v: string;
  ok: Boolean;
begin
  Result := srFail;
  AUser := '';
  ACancelPid := 0;
  ACancelSecret := 0;
  while True do
  begin
    if not RecvI32(S, len) then Exit;
    if (len < 8) or (len > 65536) then Exit;
    SetLength(body, len - 4);
    if (len - 4) > 0 then
      if not S.RecvAll(body[1], len - 4) then Exit;
    code := NetToI32(body, 1);
    if code = 80877102 then
    begin
      { CancelRequest: uzunluk TAM 16 olmalidir (4 len + 4 kod + 4 pid +
        4 secret). Yanit gonderilmez; baglanti hemen kapatilir. Eksik/
        fazla baytli paket gecersiz sayilir (iptal edilmez). }
      if (len <> 16) or (Length(body) <> 12) then Exit;
      ACancelPid := NetToI32(body, 5);
      ACancelSecret := NetToI32(body, 9);
      Exit(srCancel);
    end;
    if code = 80877103 then
    begin
      // SSLRequest: TLS yapilandirilmissa 'S' + el sikismasi, yoksa 'N'.
      if ATls = nil then
      begin
        if not S.SendU8(Ord('N')) then Exit;
      end
      else if not S.StartTls(ATls) then
        Exit;
      Continue;
    end;
    if code = 80877104 then
    begin
      // GSSENCRequest: desteklenmiyor.
      if not S.SendU8(Ord('N')) then Exit;
      Continue;
    end;
    if code <> 196608 then Exit;       // yalnizca 3.0
    p := 5;
    while p <= Length(body) do
    begin
      k := ReadCStr(body, p, ok);
      if not ok then Exit;             // F-43: eksik NUL -> paket bozuk
      if k = '' then Break;
      v := ReadCStr(body, p, ok);
      if not ok then Exit;
      if k = 'user' then AUser := v;
    end;
    Exit(srStartup);
  end;
end;

{ ------------------------------------------- P-180: SCRAM-SHA-256 }

function PgBytes(const S: AnsiString): TBytes;
begin
  SetLength(Result, Length(S));
  if Length(S) > 0 then Move(S[1], Result[0], Length(S));
end;

function PgAnsi(const B: TBytes): AnsiString;
begin
  SetLength(Result, Length(B));
  if Length(B) > 0 then Move(B[0], Result[1], Length(B));
end;

function PgB64Enc(const B: TBytes): AnsiString;
begin
  if Length(B) = 0 then Exit('');
  Result := VDbBase64Encode(B);
end;

function PgB64Dec(const S: AnsiString): TBytes;
begin
  Result := nil;
  if (S = '') or ((Length(S) mod 4) <> 0) then Exit;
  try
    Result := VDbBase64Decode(S);
  except
    on E: EVdbBase64Error do
      Result := nil;
  end;
end;

function PgXorBytes(const A, B: TBytes): TBytes;
var
  i: Integer;
begin
  Result := nil;
  if Length(A) <> Length(B) then Exit;
  SetLength(Result, Length(A));
  for i := 0 to High(A) do
    Result[i] := A[i] xor B[i];
end;

function PgPosFrom(const S: AnsiString; C: AnsiChar; Start: Integer): Integer;
var
  i: Integer;
begin
  for i := Start to Length(S) do
    if S[i] = C then Exit(i);
  Result := 0;
end;

function PgAttr(const Msg: AnsiString; const Key: AnsiChar;
  out Val: AnsiString): Boolean;
var
  p, st: Integer;
begin
  Result := False;
  Val := '';
  p := 1;
  while p <= Length(Msg) do
  begin
    st := p;
    while (p <= Length(Msg)) and (Msg[p] <> ',') do Inc(p);
    if (p - st) >= 2 then
      if (Msg[st] = Key) and (Msg[st + 1] = '=') then
      begin
        Val := Copy(Msg, st + 2, p - st - 2);
        Exit(True);
      end;
    Inc(p);   // virgulu atla
  end;
end;

function PgScramUnescape(const S: AnsiString): AnsiString;
var
  i: Integer;
begin
  Result := '';
  i := 1;
  while i <= Length(S) do
  begin
    if (S[i] = '=') and (i + 2 <= Length(S)) then
    begin
      if Copy(S, i + 1, 2) = '2C' then
      begin
        Result := Result + ',';
        Inc(i, 3);
        Continue;
      end;
      if Copy(S, i + 1, 2) = '3D' then
      begin
        Result := Result + '=';
        Inc(i, 3);
        Continue;
      end;
    end;
    Result := Result + S[i];
    Inc(i);
  end;
end;

function PgNewNonce: AnsiString;
var
  b: TBytes;
begin
  Result := '';
  if not VDbCryptRandom(b, 18) then Exit;
  Result := PgB64Enc(b);
end;

procedure PgSkipWs(const S: string; var P: Integer);
begin
  while (P <= Length(S)) and (S[P] in [' ', #9, #10, #13]) do Inc(P);
end;

function PgWordChar(C: Char): Boolean;
begin
  Result := C in ['A'..'Z', 'a'..'z', '0'..'9', '_', '$'];
end;

function PgMatchWord(const S: string; var P: Integer; const W: string): Boolean;
var
  q, k: Integer;
begin
  Result := False;
  PgSkipWs(S, P);
  if P + Length(W) - 1 > Length(S) then Exit;
  for k := 1 to Length(W) do
    if UpCase(S[P + k - 1]) <> UpCase(W[k]) then Exit;
  q := P + Length(W);
  if (q <= Length(S)) and PgWordChar(S[q]) then Exit;
  P := q;
  Result := True;
end;

function PgReadIdent(const S: string; var P: Integer; out V: string): Boolean;
var
  st: Integer;
begin
  Result := False;
  V := '';
  PgSkipWs(S, P);
  if P > Length(S) then Exit;
  if not (S[P] in ['A'..'Z', 'a'..'z', '_']) then Exit;
  st := P;
  while (P <= Length(S)) and PgWordChar(S[P]) do Inc(P);
  V := Copy(S, st, P - st);
  Result := True;
end;

procedure PgParseCopyOptions(const Opt: string; var Spec: TPgCopySpec);
var
  s, w, v, q: string;
  p, n, st: Integer;

  procedure Skip;
  begin
    while (p <= n) and (s[p] in [' ', #9, #10, #13]) do Inc(p);
  end;

  function ReadWord: string;
  begin
    Skip;
    st := p;
    while (p <= n) and not (s[p] in [' ', #9, #10, #13, ',', ')', '=']) do
      Inc(p);
    Result := Copy(s, st, p - st);
  end;

  function ReadVal: string;
  begin
    Skip;
    Result := '';
    if p > n then Exit;
    if s[p] in ['''', '"'] then
    begin
      q := s[p];
      Inc(p);
      while p <= n do
        if s[p] = q then
        begin
          if (p < n) and (s[p + 1] = q) then
          begin
            Result := Result + q;
            Inc(p, 2);
          end
          else
          begin
            Inc(p);
            Break;
          end;
        end
        else
        begin
          Result := Result + s[p];
          Inc(p);
        end;
    end
    else
    begin
      st := p;
      while (p <= n) and not (s[p] in [',', ')']) do Inc(p);
      Result := Trim(Copy(s, st, p - st));
    end;
  end;

begin
  Spec.Format := 'text';
  Spec.Delimiter := #9;
  Spec.NullStr := '\N';
  Spec.Quote := '"';
  Spec.Header := False;

  s := Trim(Opt);
  if s = '' then Exit;
  if UpperCase(Copy(s, 1, 4)) = 'WITH' then
  begin
    Delete(s, 1, 4);
    s := Trim(s);
  end;
  if (s <> '') and (s[1] = '(') then
  begin
    Delete(s, 1, 1);
    if (s <> '') and (s[Length(s)] = ')') then
      Delete(s, Length(s), 1);
  end;

  p := 1;
  n := Length(s);
  while p <= n do
  begin
    Skip;
    if p > n then Break;
    w := UpperCase(ReadWord);
    if w = '' then Break;
    Skip;
    if (p <= n) and (s[p] = '=') then
    begin
      Inc(p);
      Skip;
    end;
    if w = 'HEADER' then
    begin
      if (p > n) or (s[p] in [',', ')']) then
        Spec.Header := True
      else
      begin
        v := UpperCase(ReadVal);
        Spec.Header := (v = 'TRUE') or (v = 'ON') or (v = '1') or (v = 'YES');
      end;
    end
    else
    begin
      v := ReadVal;
      if w = 'FORMAT' then
      begin
        Spec.Format := LowerCase(v);
        if Spec.Format = 'csv' then
        begin
          Spec.Delimiter := ',';
          Spec.NullStr := '';
        end
        else if Spec.Format = 'text' then
        begin
          Spec.Delimiter := #9;
          Spec.NullStr := '\N';
        end;
      end
      else if w = 'DELIMITER' then
        Spec.Delimiter := v
      else if w = 'NULL' then
        Spec.NullStr := v
      else if w = 'QUOTE' then
        Spec.Quote := v
      else if w = 'ESCAPE' then
        ; // kabul edilir, yok sayilir
    end;
    Skip;
    if (p <= n) and (s[p] = ',') then Inc(p)
    else Break;
  end;
end;

{ P-185: COPY secenek dizisinde tırnak DIŞINDA ';' veya yorum baslatichi
  arayici. Tırnak ici veri degildir: DELIMITER ';' merudur (sqltest T120);
  tırnak disi ';' ise eklenen ifadenin gerisini kesip ikinci cumle tasir.
  Tek-tirnak icinde '' kacisi, cift-tirnak icinde "" kacisi desteklenir. }
function PgOptsHasMetaToken(const S: string): Boolean;
var
  i, n: Integer;
  q: Char;
begin
  i := 1; n := Length(S); q := #0;
  while i <= n do
  begin
    if q <> #0 then
    begin
      if S[i] = q then
      begin
        if (i < n) and (S[i + 1] = q) then Inc(i)
        else q := #0;
      end;
    end
    else if (S[i] = '''') or (S[i] = '"') then
      q := S[i]
    else if S[i] = ';' then
      Exit(True)
    else if (S[i] = '-') and (i < n) and (S[i + 1] = '-') then
      Exit(True)
    else if (S[i] = '/') and (i < n) and (S[i + 1] = '*') then
      Exit(True);
    Inc(i);
  end;
  Result := False;
end;

function TryParsePgCopy(const Sql: string; out Spec: TPgCopySpec;
  out AErr: string): Boolean;
var
  p, n, qStart, depth: Integer;
  tbl: string;
  qch: Char;
  inQuote: Boolean;
begin
  Result := False;
  AErr := '';
  Spec := Default(TPgCopySpec);

  p := 1;
  n := Length(Sql);
  PgSkipWs(Sql, p);
  if not PgMatchWord(Sql, p, 'COPY') then Exit;

  PgSkipWs(Sql, p);
  if (p <= n) and (Sql[p] = '(') then
  begin
    // COPY (SELECT ...) TO STDOUT
    qStart := p;
    depth := 0;
    inQuote := False;
    qch := #0;
    while p <= n do
    begin
      if inQuote then
      begin
        if Sql[p] = '\' then
        begin
          Inc(p, 2);
          Continue;
        end;
        if Sql[p] = qch then
        begin
          if (p < n) and (Sql[p + 1] = qch) then
            Inc(p, 2)
          else
          begin
            inQuote := False;
            Inc(p);
          end;
        end
        else
          Inc(p);
      end
      else
      begin
        case Sql[p] of
          '''', '"':
            begin
              inQuote := True;
              qch := Sql[p];
              Inc(p);
            end;
          '(':
            begin
              Inc(depth);
              Inc(p);
            end;
          ')':
            begin
              Dec(depth);
              Inc(p);
              if depth = 0 then Break;
            end;
        else
          Inc(p);
        end;
      end;
    end;
    if (depth <> 0) or inQuote then
    begin
      AErr := 'COPY: sorgu parantezi kapatilmadi';
      Exit;
    end;
    Spec.Query := Trim(Copy(Sql, qStart + 1, p - qStart - 2));
    if Spec.Query = '' then
    begin
      AErr := 'COPY: sorgu bos';
      Exit;
    end;
    PgSkipWs(Sql, p);
    if not PgMatchWord(Sql, p, 'TO') then Exit;
    PgSkipWs(Sql, p);
    if not PgMatchWord(Sql, p, 'STDOUT') then Exit;
    Spec.IsQuery := True;
    Spec.ToStdout := True;
  end
  else
  begin
    if not PgReadIdent(Sql, p, tbl) then
    begin
      AErr := 'COPY: tablo adi bekleniyordu';
      Exit;
    end;
    Spec.TableName := tbl;

    PgSkipWs(Sql, p);
    if (p <= n) and (Sql[p] = '(') then
    begin
      Inc(p);
      while True do
      begin
        PgSkipWs(Sql, p);
        if not PgReadIdent(Sql, p, tbl) then
        begin
          AErr := 'COPY: kolon adi bekleniyordu';
          Exit;
        end;
        SetLength(Spec.Cols, Length(Spec.Cols) + 1);
        Spec.Cols[High(Spec.Cols)] := tbl;
        PgSkipWs(Sql, p);
        if (p <= n) and (Sql[p] = ',') then Inc(p)
        else if (p <= n) and (Sql[p] = ')') then
        begin
          Inc(p);
          Break;
        end
        else
        begin
          AErr := 'COPY: kolon listesi kapatilmadi';
          Exit;
        end;
      end;
    end;

    PgSkipWs(Sql, p);
    if PgMatchWord(Sql, p, 'FROM') then
    begin
      PgSkipWs(Sql, p);
      if not PgMatchWord(Sql, p, 'STDIN') then Exit;  // dosya COPY motoruna kalsin
      Spec.FromStdin := True;
    end
    else if PgMatchWord(Sql, p, 'TO') then
    begin
      PgSkipWs(Sql, p);
      if not PgMatchWord(Sql, p, 'STDOUT') then Exit;
      Spec.ToStdout := True;
    end
    else
      Exit;
  end;

  PgSkipWs(Sql, p);
  Spec.Options := Trim(Copy(Sql, p, MaxInt));
  if (Spec.Options <> '') and
     (Spec.Options[Length(Spec.Options)] = ';') then
    Spec.Options := Trim(Copy(Spec.Options, 1, Length(Spec.Options) - 1));
  if Spec.Options <> '' then
    if (UpperCase(Copy(Spec.Options, 1, 4)) <> 'WITH') and
       (Spec.Options[1] <> '(') then
    begin
      AErr := 'COPY: secenekler WITH veya ( ile baslamali';
      Exit;
    end;

  { P-185: secenek dizisi nihai COPY ifadesine EKLENEREK motora gonderilir
    (asagida sql := sql + ' ' + Spec.Options). Noktali virgul veya yorum
    baslatichi, eklenen ifadenin gerisini kesip istemci tarafinda ikinci
    bir cumle tasiyabilir; bu yuzden reddedilir. }
  if PgOptsHasMetaToken(Spec.Options) then
  begin
    AErr := 'COPY: seceneklerde tırnak dışında ";" veya yorum işareti olamaz';
    Exit;
  end;

  if Spec.ToStdout then
    PgParseCopyOptions(Spec.Options, Spec);
  Result := True;
end;

function PgCopyResponse(const T: AnsiChar; NCols: Integer): AnsiString;
var
  i: Integer;
begin
  Result := #0 + NetI16(NCols);
  for i := 1 to NCols do
    Result := Result + NetI16(0);
  Result := PgMsg(T, Result);
end;

function PgCsvField(const V, D, Q: string): string;
var
  qq: string;
begin
  qq := Q;
  if qq = '' then qq := '"';
  if (Pos(D, V) > 0) or (Pos(qq, V) > 0) or
     (Pos(#10, V) > 0) or (Pos(#13, V) > 0) then
    Result := qq + StringReplace(V, qq, qq + qq, [rfReplaceAll]) + qq
  else
    Result := V;
end;

function PgTextField(const V: string): string;
begin
  Result := StringReplace(V, '\', '\\', [rfReplaceAll]);
  Result := StringReplace(Result, #9, '\t', [rfReplaceAll]);
  Result := StringReplace(Result, #10, '\n', [rfReplaceAll]);
  Result := StringReplace(Result, #13, '\r', [rfReplaceAll]);
end;

function PgCopyLine(const Fields: TStrArray; const Spec: TPgCopySpec): string;
var
  sb: TStringBuilder;
  i: Integer;
begin
  { R2-A-13: satir icinde alan basina birlestirme yerine tek tampon. }
  sb := TStringBuilder.Create(64 + Length(Fields) * 16);
  try
    for i := 0 to High(Fields) do
    begin
      if i > 0 then sb.Append(Spec.Delimiter);
      if Spec.Format = 'csv' then
        sb.Append(PgCsvField(Fields[i], Spec.Delimiter, Spec.Quote))
      else
        sb.Append(PgTextField(Fields[i]));
    end;
    Result := sb.ToString;
  finally
    sb.Free;
  end;
end;

var
  GPgCopySeq: Integer = 0;

function PgTempCopyPath: string;
var
  seq: Integer;
begin
  { R2-A-12: ad SURECLER ARASI benzersiz olmali (VDbProcessToken) ve surec
    icinde ATOMIK sayacla ayrilmali. Boylece iki baglanti ayni milisaniyede
    ayni adi uretemez; eski FileExists tabanli TOCTOU dongusu gereksiz kalir
    (yarisan ikinci baglanti birincinin dosyasini kirpamaz/silemez). }
  seq := InterlockedIncrement(GPgCopySeq);
  Result := IncludeTrailingPathDelimiter(GetTempDir) + 'vdb_pgcopy_' +
    VDbProcessToken + '_' + IntToStr(GetTickCount64) + '_' +
    IntToStr(seq) + '.tmp';
end;

{ v3.56 / Sprint E (7.3): gecici dosya izinleri. Windows'ta ACL'ler
  devralinir (GetTempDir kullaniciya ozel); Unix'te dosya 0600 olur ki
  ayni makinedeki baska kullanicilar COPY verisini okuyamasin. }
procedure PgRestrictTempFile(const FileName: string);
{$IFDEF UNIX}
begin
  fpChmod(PChar(FileName), &600);
end;
{$ELSE}
begin
end;
{$ENDIF}

function HandlePgCopyIn(S: TVdbPgIo; FSql: TVSql;
  const Spec: TPgCopySpec; AMaxBytes: Int64; AMaxChunk: Integer;
  AReadTimeoutMs: Integer;
  ATerminate: Boolean; out AErr: Boolean): Boolean;
// ATerminate=True: basit sorgu -> hata/basari sonunda ReadyForQuery.
// ATerminate=False: extended protocol -> ReadyForQuery yalnizca Sync'te
// gonderilir; hata varsa AErr=True ile donulur ve cagiran Sync'e kadar
// mesaj yutar.
// AMaxBytes: islem basina TOPLAM veri siniri (0 = sinirsiz). Onceden
// yalniz parca basina 64 MiB kontrol ediliyordu; istemci sinirsiz sayida
// parca gondererek diski doldurabiliyordu.
// AMaxChunk: tek parca siniri (0 = sinirsiz).
var
  td: TTableDef;
  ncols, i, len, plen: Integer;
  total: Int64;
  fs: TFileStream;
  path, sql, cols, msg: string;
  b: Byte;
  buf: TBytes;
  Res: TSqlResult;

  function CopyErr(const Msg: string; E: Exception): Boolean;
  begin
    AErr := True;
    if E <> nil then
      Result := SendPg(S, ErrorMsgEx(Msg, E))
    else
      Result := SendPg(S, ErrorMsg(Msg));
    if ATerminate then
      Result := SendPg(S, ReadyMsg);
  end;

begin
  Result := False;
  AErr := False;
  try
    td := FSql.TableDb.GetTable(Spec.TableName);
  except
    on E: Exception do
      Exit(CopyErr(E.Message, E));
  end;
  if Length(Spec.Cols) > 0 then ncols := Length(Spec.Cols)
  else ncols := Length(td.Cols);
  if ncols <= 0 then
    Exit(CopyErr('COPY: tabloda kolon yok', nil));

  if not SendPg(S, PgCopyResponse('G', ncols)) then Exit;

  path := PgTempCopyPath;
  fs := nil;
  total := 0;
  try
    try
      fs := TFileStream.Create(path, fmCreate);
      PgRestrictTempFile(path);
      while True do
      begin
        { v3.69 / SKILL6 05: her COPY parcasi ("d" mesaji) icin MUTLAK okuma
          son tarihi tazelenir; yavas ama surekli veri gonderen istemci
          islemi sinirsiz uzatamaz. }
        S.SetDeadlineMs(AReadTimeoutMs);
        if not S.RecvU8(b) then Exit;
        if not RecvI32(S, len) then Exit;
        plen := len - 4;
        if (plen < 0) or ((AMaxChunk > 0) and (plen > AMaxChunk)) then
          Exit(CopyErr('COPY: gecersiz veri parcasi', nil));
        SetLength(buf, plen);
        // TBytes 0-tabanlidir: buf[1] kullanmak 1 bayt tasma (heap
        // bozulmasi) ve veriyi bir bayt kaydirarak yazmak demekti.
        if (plen > 0) and not S.RecvAll(buf[0], plen) then Exit;
        case AnsiChar(b) of
          'd':
            begin
              Inc(total, plen);
              if (AMaxBytes > 0) and (total > AMaxBytes) then
                Exit(CopyErr(Format('COPY toplam boyut siniri asildi (max %d bayt)',
                  [AMaxBytes]), nil));
              if plen > 0 then fs.WriteBuffer(buf[0], plen);
            end;
          'c':
            Break;
          'H':
            ; // Flush
          'f':
            begin
              msg := '';
              if plen > 0 then
              begin
                SetLength(msg, plen);
                Move(buf[0], msg[1], plen);
                if (msg <> '') and (msg[Length(msg)] = #0) then
                  Delete(msg, Length(msg), 1);
              end;
              Exit(CopyErr('COPY: ' + msg, nil));
            end;
          else
            Exit(CopyErr('COPY: beklenmeyen istemci mesaji', nil));
        end;
      end;
    finally
      if fs <> nil then fs.Free;
    end;

    sql := 'COPY ' + Spec.TableName;
    if Length(Spec.Cols) > 0 then
    begin
      cols := '';
      for i := 0 to High(Spec.Cols) do
      begin
        if i > 0 then cols := cols + ', ';
        cols := cols + Spec.Cols[i];
      end;
      sql := sql + ' (' + cols + ')';
    end;
    sql := sql + ' FROM ''' +
      StringReplace(path, '''', '''''', [rfReplaceAll]) + '''';
    if Spec.Options <> '' then
      sql := sql + ' ' + Spec.Options;

    Res := Default(TSqlResult);
    try
      Res := FSql.Exec(sql);
      Result := SendPg(S, CommandMsg('COPY ' + IntToStr(Res.Affected)));
      if Result and ATerminate then
        Result := SendPg(S, ReadyMsg);
    except
      on E: Exception do
        Result := CopyErr(E.Message, E);
    end;
  finally
    if FileExists(path) then DeleteFile(path);
  end;
end;

function HandlePgCopyOut(S: TVdbPgIo; FSql: TVSql;
  var Spec: TPgCopySpec; ATerminate: Boolean; out AErr: Boolean): Boolean;
// ATerminate=True: basit sorgu; False: extended protocol (Ready yok).
var
  td: TTableDef;
  names, row: TStrArray;
  i, j, n: Integer;
  sql, line: string;
  Res: TSqlResult;
  Cur: TVdbRowCursor;
  part: TSqlResult;

  function CopyErr(const Msg: string; E: Exception): Boolean;
  begin
    AErr := True;
    if E <> nil then
      Result := SendPg(S, ErrorMsgEx(Msg, E))
    else
      Result := SendPg(S, ErrorMsg(Msg));
    if ATerminate then
      Result := SendPg(S, ReadyMsg);
  end;

begin
  Result := False;
  AErr := False;
  if (Spec.Format <> 'csv') and (Spec.Format <> 'text') then
    Exit(CopyErr('COPY: yalniz FORMAT CSV veya TEXT destekleniyor', nil));
  if Spec.Delimiter = '' then
  begin
    if Spec.Format = 'csv' then Spec.Delimiter := ',' else Spec.Delimiter := #9;
  end;

  Res := Default(TSqlResult);
  part := Default(TSqlResult);
  Cur := nil;
  try
  if Spec.IsQuery then
  begin
    try
      { SKILL6 04: COPY OUT artik satirlari imlecten parca parca uretir;
        tum sonuc bellekte tutulmaz. }
      Cur := FSql.OpenCursor(Spec.Query, nil, nil);
      if Cur = nil then Exit(CopyErr('COPY: sorgu calistirilamadi', nil));
      Cur.NextChunk(256, part);
    except
      on E: Exception do
        Exit(CopyErr(E.Message, E));
    end;
    if Length(Cur.FFields) = 0 then
      Exit(CopyErr('COPY: sorgu kolon dondurmedi', nil));
    names := Cur.FFields;
  end
  else
  begin
    try
      td := FSql.TableDb.GetTable(Spec.TableName);
    except
      on E: Exception do
        Exit(CopyErr(E.Message, E));
    end;
    if Length(Spec.Cols) = 0 then
    begin
      SetLength(names, Length(td.Cols));
      for i := 0 to High(td.Cols) do names[i] := td.Cols[i].Name;
    end
    else
      names := Spec.Cols;
    if Length(names) = 0 then
      Exit(CopyErr('COPY: tabloda kolon yok', nil));

    sql := 'SELECT ';
    for i := 0 to High(names) do
    begin
      if i > 0 then sql := sql + ', ';
      sql := sql + names[i];
    end;
    sql := sql + ' FROM ' + Spec.TableName;

    try
      { SKILL6 04: tablo COPY OUT da imlec uzerinden akar. }
      Cur := FSql.OpenCursor(sql, nil, nil);
      if Cur = nil then Exit(CopyErr('COPY: sorgu calistirilamadi', nil));
      Cur.NextChunk(256, part);
    except
      on E: Exception do
        Exit(CopyErr(E.Message, E));
    end;
  end;

  if not SendPg(S, PgCopyResponse('H', Length(names))) then Exit;
  if Spec.Header then
  begin
    line := PgCopyLine(names, Spec);
    if not SendPg(S, PgMsg('d', line + #10)) then Exit;
  end;
  n := 0;
  i := 0;
  while True do
  begin
    while i <= High(part.Rows) do
    begin
      SetLength(row, Length(names));
      for j := 0 to High(row) do
        if j <= High(part.Rows[i]) then row[j] := part.Rows[i][j]
        else row[j] := '';
      line := PgCopyLine(row, Spec);
      { Geri basinc: SendPg bloklayan soket yazimidir; istemci yavas ise
        bir sonraki parca ancak bu gonderim bitince cekilir. }
      if not SendPg(S, PgMsg('d', line + #10)) then Exit;
      Inc(n);
      Inc(i);
    end;
    if (Cur = nil) or (not Cur.NextChunk(256, part)) then Break;
    i := 0;
  end;
  if not SendPg(S, PgMsg('c', '')) then Exit;
  if not SendPg(S, CommandMsg('COPY ' + IntToStr(n))) then Exit;
  if ATerminate then
    Result := SendPg(S, ReadyMsg)
  else
    Result := True;
  finally
    if Cur <> nil then Cur.Free;
  end;
end;

function HandleQuery(S: TVdbPgIo; FSql: TVSql; const Sql: string;
  const ALim: TPgLimits; out AServed: Boolean): Boolean;
var
  Res: TSqlResult;
  err, errState, cpErr: string;
  i, k: Integer;
  CopySpec: TPgCopySpec;
  stmts: TStrArray;
  dummyErr: Boolean;
begin
  Result := False;
  AServed := True;
  err := '';
  errState := '42000';
  Res := Default(TSqlResult);
  // M1: COPY ... FROM STDIN / TO STDOUT basit sorgu akisi.
  if TryParsePgCopy(Sql, CopySpec, cpErr) then
  begin
    if CopySpec.FromStdin then
      Exit(HandlePgCopyIn(S, FSql, CopySpec, ALim.CopyMaxBytes,
        ALim.MaxChunk, ALim.ReadTimeoutMs, True, dummyErr));
    if CopySpec.ToStdout then
      Exit(HandlePgCopyOut(S, FSql, CopySpec, True, dummyErr));
  end
  else if cpErr <> '' then
  begin
    if not SendPg(S, ErrorMsg(cpErr, '42601')) then Exit;
    Exit(SendPg(S, ReadyMsg));
  end;

  // M1: PostgreSQL basit sorguda ';' ile ayrilmis birden fazla cumle
  // gonderilebilir; her cumle icin ayri sonuc kumesi/CommandComplete.
  // (COPY zaten yukarida ozel islenir; burada yalnizca normal cumleler.)
  stmts := FSql.SplitStatements(Sql);
  if Length(stmts) > 1 then
  begin
    for k := 0 to High(stmts) do
    begin
      if Trim(stmts[k]) = '' then Continue;
      Res := Default(TSqlResult);
      err := '';
      errState := '42000';
      try
        Res := FSql.Exec(stmts[k]);
      except
        on E: Exception do
        begin
          err := E.Message;
          errState := PgSqlStateOfException(E);
        end;
      end;
      if err <> '' then
      begin
        if not SendPg(S, ErrorMsg(err, errState)) then Exit;
        Exit(SendPg(S, ReadyMsg));
      end;
      if Length(Res.Fields) > 0 then
      begin
        if not SendPg(S, RowDescMsg(Res.Fields, Res.FieldTypes)) then Exit;
        for i := 0 to High(Res.Rows) do
          if not SendPg(S, DataRowMsg(Res.Rows[i], PgRowNulls(Res, i))) then Exit;
      end;
      if not SendPg(S, CommandMsg(CommandTag(stmts[k], Res))) then Exit;
    end;
    Exit(SendPg(S, ReadyMsg));
  end;

  try
    Res := FSql.Exec(Sql);
  except
    on E: Exception do
    begin
      err := E.Message;
      errState := PgSqlStateOfException(E);
    end;
  end;
  if err <> '' then
  begin
    if not SendPg(S, ErrorMsg(err, errState)) then Exit;
    Exit(SendPg(S, ReadyMsg));
  end;
  if Length(Res.Fields) > 0 then
  begin
    if not SendPg(S, RowDescMsg(Res.Fields, Res.FieldTypes)) then Exit;
    for i := 0 to High(Res.Rows) do
      if not SendPg(S, DataRowMsg(Res.Rows[i], PgRowNulls(Res, i))) then Exit;
  end;
  if not SendPg(S, CommandMsg(CommandTag(Sql, Res))) then Exit;
  Result := SendPg(S, ReadyMsg);
end;

{ ------------------------------------------------------- baglanti thread }

constructor TVdbPgConn.Create(AServer: TVdbPgServer; ASock: TVdbSocket);
begin
  inherited Create(True);
  FreeOnTerminate := False;
  FServer := AServer;
  FIO := TVdbPgIo.Create(ASock);
  FSql := TVSql.Create(AServer.Ftb);
  FPid := 0;
  FSecret := 0;
  AServer.AddConn(Self);
  Start;
end;

procedure TVdbPgConn.SetBackendKey(APid, ASecret: LongInt);
begin
  FSecret := ASecret;
  FPid := APid;      // yayin noktasi: HandleCancel ikisini de gorur
end;

procedure TVdbPgConn.RequestCancel;
begin
  { FSql.CancelQuery yalnizca atomik bir bayrak kurar (InterlockedExchange);
    baska is parcacigindan cagrilmasi guvenlidir. Iptal, motorun kendi
    guvenli noktalarinda (TickAbort / CheckAbort) devreye girer; yarim
    DML commit EDILMEZ, statement geri alinir. }
  if FSql <> nil then FSql.CancelQuery;
end;

destructor TVdbPgConn.Destroy;
begin
  if FSql <> nil then
  begin
    FSql.Free;
    FSql := nil;
  end;
  if FIO <> nil then
  begin
    FIO.Free;
    FIO := nil;
  end;
  inherited Destroy;
end;

function TVdbPgConn.GetSock: TVdbSocket;
begin
  if FIO <> nil then Result := FIO.Sock else Result := VDB_SOCK_INVALID;
end;

procedure TVdbPgConn.Wake;
begin
  { SKILL10: yalniz soketi kapatmak yetmez. Is parcacigi uzun bir sorgu
    yurutuyorsa soketi okumuyordur; sorgu iptal bayragi da kurulur
    (motor guvenli noktalarinda durur). Ikisi de baska is parcacigindan
    guvenlidir. }
  RequestCancel;
  if FIO <> nil then
    FIO.Shutdown;
end;

function TVdbPgConn.DoScramAuth(const AStartupUser: string): Boolean;
var
  u: TVdbPgScramUser;
  haveUser: Boolean;
  typ: Byte;
  len, ilen, p, i1, i2: Integer;
  payload, mech, first, bare, serverFirst, clientFinal: AnsiString;
  authMsg, cUser, cNonce, sNonce, saltB64, finNonce, proofB64: AnsiString;
  flag: AnsiChar;
  cok: Boolean;
  proof, clientSig, clientKey, stored, serverSig, amsgB: TBytes;

  function FailAuth: Boolean;
  begin
    FServer.NoteAuthFailure(AStartupUser);
    SendPg(FIO, ErrorMsg('kimlik dogrulama basarisiz', '28P01'));
    Result := False;
  end;

  function ReadClientMsg(out ABody: AnsiString): Boolean;
  begin
    Result := False;
    ABody := '';
    if not FIO.RecvU8(typ) then Exit;
    if typ <> Ord('p') then Exit;
    if not RecvI32(FIO, len) then Exit;
    if (len < 4) or (len > 65536) then Exit;
    SetLength(ABody, len - 4);
    if (len - 4) > 0 then
      if not FIO.RecvAll(ABody[1], len - 4) then Exit;
    Result := True;
  end;

begin
  Result := False;
  if FServer.FRequireTls and (FIO.Tls = nil) then
  begin
    SendPg(FIO, ErrorMsg('TLS zorunlu', '28000'));
    Exit;
  end;
  if not FServer.AuthRequired then
  begin
    Result := SendPg(FIO, AuthOkMsg);
    Exit;
  end;

  { R-4: kilitliyken SCRAM yuku hic alinmaz; istemciye acik hata doner.
    Parola dogru olsa bile kilit suresi dolmadan giris yok. }
  if FServer.AuthLocked(AStartupUser) then
  begin
    SendPg(FIO, ErrorMsg('cok fazla basarisiz kimlik dogrulama denemesi; ' +
      'gecici olarak kilitli', '28P01'));
    Exit;
  end;

  // AuthenticationSASL: yalniz SCRAM-SHA-256 onerilir.
  if not SendPg(FIO, PgMsg('R', NetI32(10) + 'SCRAM-SHA-256'#0 + #0)) then Exit;

  // SASLInitialResponse: mekanizma cstring + uzunluk + client-first.
  if not ReadClientMsg(payload) then Exit;
  p := 1;
  mech := ReadCStr(payload, p, cok);
  if not cok then Exit;             // F-43: eksik NUL -> oturum reddedilir
  if mech <> 'SCRAM-SHA-256' then Exit;
  if p + 3 > Length(payload) then Exit;
  ilen := NetToI32(payload, p);
  Inc(p, 4);
  if (ilen < 0) or (p + ilen - 1 > Length(payload)) then Exit;
  first := Copy(payload, p, ilen);

  if Length(first) < 3 then Exit;
  flag := AnsiChar(first[1]);
  { P-185: sunucunun kanal baglama (channel binding) destegi YOK.
    RFC 5802/7677: desteklenmeyen 'y' (critical binding) REDDEDILMELI;
    kabul etmek, baglama isteyen istemciyi sessizce baglamasiza
    dusuren ortadaki-adam senaryosuna acilir. 'p=<tip>' de reddedilir. }
  if flag <> 'n' then Exit;
  i1 := PgPosFrom(first, ',', 1);
  if i1 = 0 then Exit;
  i2 := PgPosFrom(first, ',', i1 + 1);
  if i2 = 0 then Exit;
  bare := Copy(first, i2 + 1, MaxInt);
  if not PgAttr(bare, 'n', cUser) then Exit;
  if not PgAttr(bare, 'r', cNonce) then Exit;
  if cNonce = '' then Exit;
  cUser := PgScramUnescape(cUser);
  if cUser = '' then cUser := AStartupUser;

  FServer.FAuthLock.Enter;
  try
    haveUser := FServer.FAuth.TryGetValue(cUser, u);
  finally
    FServer.FAuthLock.Leave;
  end;
  if not haveUser then Exit(FailAuth);

  sNonce := PgNewNonce;
  if sNonce = '' then Exit;
  saltB64 := PgB64Enc(u.Salt);
  serverFirst := 'r=' + cNonce + sNonce + ',s=' + saltB64 +
    ',i=' + IntToStr(u.Iterations);
  if not SendPg(FIO, PgMsg('R', NetI32(11) + serverFirst)) then Exit;

  // SASLResponse: client-final.
  if not ReadClientMsg(clientFinal) then Exit;
  if not PgAttr(clientFinal, 'r', finNonce) then Exit;
  if finNonce <> cNonce + sNonce then Exit;
  if not PgAttr(clientFinal, 'p', proofB64) then Exit;

  // AuthMessage = client-first-bare , server-first , client-final-without-proof
  i1 := 0;
  for p := 1 to Length(clientFinal) - 2 do
    if (clientFinal[p] = ',') and (clientFinal[p + 1] = 'p') and
      (clientFinal[p + 2] = '=') then
      i1 := p;
  if i1 = 0 then Exit;
  authMsg := bare + ',' + serverFirst + ',' + Copy(clientFinal, 1, i1 - 1);
  amsgB := PgBytes(authMsg);
  proof := PgB64Dec(proofB64);
  if Length(proof) <> 32 then Exit(FailAuth);
  clientSig := VDbCryptHmacSha256(u.StoredKey, amsgB);
  clientKey := PgXorBytes(proof, clientSig);
  if clientKey = nil then Exit(FailAuth);
  stored := VDbCryptSha256(clientKey);
  if not VDbCryptEqual(stored, u.StoredKey) then Exit(FailAuth);

  serverSig := VDbCryptHmacSha256(u.ServerKey, amsgB);
  if not SendPg(FIO, PgMsg('R', NetI32(12) + 'v=' + PgB64Enc(serverSig))) then Exit;
  FServer.NoteAuthSuccess(AStartupUser);
  Result := SendPg(FIO, AuthOkMsg);
end;

procedure TVdbPgConn.Execute;
var
  typ: Byte;
  len: LongInt;
  payload: AnsiString;
  sql, user: string;
  served: Boolean;
  Stmts: TDictionary<string, TPgStmt>;
  Portals: TDictionary<string, TPgPortal>;
  skipUntilSync: Boolean;
  p, np, nf, i2, nParams, nFmt, maxRows: Integer;
  declared, inferred, oid, fmt, plen, nResFmt: Integer;
  nm, q, kind: string;
  role: string;
  pt: TPgPortal;
  st: TPgStmt;
  fmts: array of Integer;
  rfmts: array of Integer;
  params: TStrArray;
  paramsNull: TNulArr;   // F-49 (SKILL6 03): Bind -1 -> gercek NULL
  raw: AnsiString;
  bad: Boolean;
  CopySpec: TPgCopySpec;
  cpErr: string;
  copyOk, copyErr: Boolean;
  cok: Boolean;
  Lim: TPgLimits;
  { v3.69 / SKILL6 05 }
  sr: TPgStartupResult;
  cpid, csec: LongInt;
  { SKILL10: CSPRNG basarisizsa baglanti reddedilir (zayif secret yok). }
  bkSecret: LongInt;
  { v3.64 (SKILL5 9.5 + 10.1) }
  totalBytes: Int64;
  stOld: TPgStmt;
  ptOld: TPgPortal;
  sentThis: Integer;

  function TakeI16: Integer;
  begin
    Result := 0;
    if p + 1 <= Length(payload) then
    begin
      Result := (Ord(payload[p]) shl 8) or Ord(payload[p + 1]);
      Inc(p, 2);
    end;
  end;

  function TakeI32: LongInt;
  begin
    Result := 0;
    if p + 3 <= Length(payload) then
    begin
      Result := LongInt((Cardinal(Ord(payload[p])) shl 24) or
        (Cardinal(Ord(payload[p + 1])) shl 16) or
        (Cardinal(Ord(payload[p + 2])) shl 8) or
        Cardinal(Ord(payload[p + 3])));
      Inc(p, 4);
    end;
  end;

  procedure ExtFail(const Msg: string);
  begin
    skipUntilSync := True;
    SendPg(FIO, ErrorMsg(Msg));
  end;

  function PortalCellBytes(const P: TPgPortal): Int64;
  var
    r, c: Integer;
  begin
    { SKILL6 04: canli bellek tahmini. Akisli imlecte yalniz su anki
      tampon parcasi sayilir; maddeselestirilmis imlecte tum sonuc imlecte
      tutuldugu icin LiveBytes kullanilir. Hucre basina 8 bayt dizi ustu. }
    if P.Cur <> nil then
      Exit(P.Cur.LiveBytes);
    begin
      Result := 0;
      for r := 0 to High(P.Res.Rows) do
        for c := 0 to High(P.Res.Rows[r]) do
          Inc(Result, Int64(Length(P.Res.Rows[r][c])) + 8);
      Inc(Result, Int64(Length(P.Res.Fields)) * 16);
    end;
  end;

  function TotalPortalBytes: Int64;
  var
    pp: TPgPortal;
  begin
    Result := 0;
    for pp in Portals.Values do
      Inc(Result, PortalCellBytes(pp));
  end;

  function TotalStmtSqlBytes: Int64;
  var
    ss: TPgStmt;
  begin
    Result := 0;
    for ss in Stmts.Values do
      Inc(Result, Int64(Length(ss.Sql)));
  end;

  { SKILL6 04: portali acar — sorguyu CALISTIRMAZ, yalniz imlec kurar.
    Satirlar PullPortalChunk ile parca parca cekilir. }
  function ExecutePortal(var P: TPgPortal): Boolean;
  begin
    Result := False;
    P.Err := '';
    P.Res := Default(TSqlResult);
    P.BufPos := 0;
    P.Sent := 0;
    P.Bytes := 0;
    P.Done := False;
    if P.Cur <> nil then FreeAndNil(P.Cur);
    try
      // F-49 (SKILL6 03): NULL parametreler gercek NULL olarak baglanir.
      if Length(P.ParamsNull) > 0 then
        P.Cur := FSql.OpenCursor(P.Sql, P.Params, P.ParamsNull)
      else
        P.Cur := FSql.OpenCursor(P.Sql, P.Params, nil);
      Result := P.Cur <> nil;
    except
      on E: Exception do
      begin
        P.Err := E.Message;
        P.Done := True;
        Result := False;
      end;
    end;
  end;

  { SKILL6 04: bir sonraki tampon parcasini ceker. False = veri bitti.
    Bellek siniri URETIM SIRASINDA uygulanir: parca cekildikten hemen
    sonra canli bayt olculur; asilirsa imlec DERHAL birakilir. }
  function PullPortalChunk(var P: TPgPortal): Boolean;
  var
    chunk: TSqlResult;
    live, total: Int64;
    old: TPgPortal;
  begin
    Result := False;
    P.Res := Default(TSqlResult);
    P.BufPos := 0;
    if P.Done or (P.Cur = nil) then Exit;
    if not P.Cur.NextChunk(VDB_PORTAL_CHUNK, chunk) then
    begin
      P.Done := True;
      { SKILL17: NextChunk bos sonucta Res'i DOLDURMADAN False doner; ama
        imlecte kolon meta verisi vardir. Bu veri tasinmazsa Describe
        Portal bos sonuc icin NoData gonderir (PostgreSQL RowDescription
        gonderir). Alan listesini buradan kopyaliyoruz. }
      P.Res := Default(TSqlResult);
      P.Res.Fields := P.Cur.FFields;
      P.Res.FieldTypes := P.Cur.FFieldTypes;
      { SKILL11 D: akis bitti. Tuketilmis imlecin satir tamponu ve dis
        siralama kaynaklari bosaltilir; imlec nesnesi kalir cunku
        Describe onu gorunce sorguyu YENIDEN calistirmamalidir. Aksi
        halde bitmis portallar sunucunun sonuc bellegi butcesinde
        gereksiz yer tutardi. }
      P.Cur.ReleaseBuffers;
      Exit;
    end;
    P.Res := chunk;
    if FServer.FMaxPortalResultBytes > 0 then
    begin
      live := PortalCellBytes(P);
      total := TotalPortalBytes;
      if Portals.TryGetValue(nm, old) then
        Dec(total, PortalCellBytes(old));
      Inc(total, live);
      if (live > FServer.FMaxPortalResultBytes) or
         (total > FServer.FMaxPortalResultBytes) then
      begin
        P.Res := Default(TSqlResult);
        P.BufPos := 0;
        if P.Cur <> nil then FreeAndNil(P.Cur);
        P.Done := True;
        P.Err := Format('portal sonuc bellegi siniri asildi (%d > %d bayt)',
          [total, FServer.FMaxPortalResultBytes]);
        Exit;
      end;
    end;
    Result := True;
  end;

begin
  Stmts := nil;
  Portals := nil;
  try
    { v3.69 / SKILL6 05: MUTLAK son tarih. Startup fazinin TAMAMI (TLS el
      sikismasi, SCRAM, paket okumalari) tek bir son tarihe tabidir; ayni
      sekilde yazmalar da baglanti basina butceyle sinirlidir. Bunlar
      olmadan zaman asimini yalnizca "her recv icin ayri SO_RCVTIMEO"
      sagliyordu ve istemci kucuk parcalarla toplami sinirsiz uzatiyordu. }
    FIO.SetDeadlineMs(FServer.FReadTimeoutMs);
    FIO.SetSendBudgetMs(FServer.FWriteTimeoutMs);
    sr := ReadStartup(FIO, FServer.FTls, user, cpid, csec);
    if sr = srCancel then
    begin
      { CancelRequest: yanit YOK, baglanti kapanir. Eslesme yoksa (gecersiz
        veya kapanmis baglanti) hicbir sey iptal EDILMEZ. }
      FServer.HandleCancel(cpid, csec);
      Exit;
    end;
    if sr <> srStartup then Exit;
    FSql.QueryTimeoutMs := FServer.FQueryTimeoutMs;
    Stmts := TDictionary<string, TPgStmt>.Create;
    Portals := TDictionary<string, TPgPortal>.Create;
    // P-180: kullanici tanimliysa SCRAM-SHA-256, degilse AuthOk (trust).
    if not DoScramAuth(user) then Exit;
    { F-46 (SKILL6 02): kimligi dogrulanan kullanici bir SQL rolune
      BAGLANIR. Eskiden dogrulama yalnizca "kim" sorusunu yanitliyordu;
      yetki sinirsizdi (uzak kullanici = motor yoneticisi). Rolu
      eslenmemis kullanici, AllowUnmappedUsers acikca acilmadikca
      reddedilir (fail-closed). }
    if FServer.AuthRequired then
    begin
      role := FServer.UserRole(user);
      if (role = '') and (not FServer.AllowUnmappedUsers) then
      begin
        SendPg(FIO, ErrorMsg(
          'kullanici bir SQL rolune eslenmemis (sunucu sahibi AddUser ile rol vermeli)', '28000'));
        Exit;
      end;
      { Rolu eslenmemis kullaniciya acikca izin verildiyse eski davranis
        korunur: kimlik dogrulanir ama SQL tarafinda ayrica kisitlanmaz.
        Bu, bilincli bir yetki feragatidir (varsayilan degil). }
      if role <> '' then
        FSql.BindSessionPrincipal(user, role);
    end;
    if not SendPg(FIO, ParamMsg('server_version', '14.0 (VDB)')) then Exit;
    if not SendPg(FIO, ParamMsg('client_encoding', 'UTF8')) then Exit;
    if not SendPg(FIO, ParamMsg('DateStyle', 'ISO')) then Exit;
    if not SendPg(FIO, ParamMsg('integer_datetimes', 'on')) then Exit;
    { v3.69 / SKILL6 05: BackendKeyData BENZERSIZ. Onceden (1, 0) idi:
      tum istemciler ayni degerleri goruyordu ve CancelRequest ile hangi
      baglantinin iptal edilecegi ayirt edilemiyordu. Secret once, PID en
      son yazilir (yayin noktasi).
      SKILL10: secret OS CSPRNG'den; uretilemezse baglanti reddedilir. }
    bkSecret := FServer.NextSecret;
    if bkSecret = 0 then
    begin
      SendPg(FIO, ErrorMsg('guvenli oturum anahtari uretilemedi', '28000'));
      Exit;
    end;
    SetBackendKey(FServer.NextBackendPid, bkSecret);
    if not SendPg(FIO, BackendKeyMsg(FPid, FSecret)) then Exit;
    if not SendPg(FIO, ReadyMsg) then Exit;

    skipUntilSync := False;
    { v3.56: ag sinirlari baglanti basinda BIR KEZ okunur; boylece tek bir
      istek icinde sinir degisip tutarsiz kalinmaz. }
    Lim.CopyMaxBytes := FServer.FCopyMaxBytes;
    Lim.MaxChunk := FServer.FMaxMessageBytes;
    Lim.ReadTimeoutMs := FServer.FReadTimeoutMs;
    while not Terminated do
    begin
      { v3.69 / SKILL6 05: son tarih HER MESAJIN basinda tazelenir; tip
        bayti, uzunluk ve govde ayni son tarihe tabidir. }
      FIO.SetDeadlineMs(FServer.FReadTimeoutMs);
      if not FIO.RecvU8(typ) then Break;
      if typ = Ord('X') then Break;          // Terminate
      if not RecvI32(FIO, len) then Break;
      if (len < 4) or (len > FServer.FMaxMessageBytes) then
      begin
        { v3.56 / Sprint E: onceden burada SESSIZCE Break ediliyordu; istemci
          ne oldugunu bilmiyordu. Artik kontrollu hata gonderilir. Govde
          okunmaz (zaten sinir asildi), baglanti kapatilir. }
        SendPg(FIO, ErrorMsg(Format('mesaj boyutu siniri asildi (max %d bayt)',
          [FServer.FMaxMessageBytes]), '54000'));
        Break;
      end;
      SetLength(payload, len - 4);
      if (len - 4) > 0 then
        if not FIO.RecvAll(payload[1], len - 4) then Break;

      // Hata sonrasi Sync'e kadar tum mesajlari yut.
      if skipUntilSync and (typ <> Ord('S')) then Continue;

      if typ = Ord('Q') then
      begin
        sql := payload;
        while (sql <> '') and (sql[Length(sql)] = #0) do
          SetLength(sql, Length(sql) - 1);
        Stmts.Remove('');
        Portals.Remove('');
        if not HandleQuery(FIO, FSql, sql, Lim, served) then Break;
        if served then InterlockedIncrement(FServer.FServed);
      end
      else if typ = Ord('P') then            // Parse
      begin
        p := 1;
        nm := ReadCStr(payload, p, cok);
        if not cok then
        begin
          ExtFail('Parse mesaji eksik NUL sonlandirici');
          Continue;
        end;
        q := ReadCStr(payload, p, cok);
        if not cok then
        begin
          ExtFail('Parse mesaji eksik NUL sonlandirici');
          Continue;
        end;
        declared := TakeI16;
        inferred := VDbCountSqlParams(q);
        if inferred < declared then inferred := declared;
        if (declared > 0) and (p + declared * 4 - 1 > Length(payload)) then
        begin
          ExtFail('Parse mesaji eksik parametre OID listesi');
          Continue;
        end;
        st := Default(TPgStmt);
        st.Sql := q;
        SetLength(st.ParamOids, inferred);
        for i2 := 0 to inferred - 1 do st.ParamOids[i2] := 25;  // text
        for i2 := 0 to declared - 1 do
        begin
          oid := TakeI32;
          if oid = 0 then oid := 25;
          st.ParamOids[i2] := oid;
        end;
        { v3.64 (SKILL5 9.5): prepared statement sayisi ve toplam SQL metni
          sinirli. Adli olmayan '' statement her Parse'ta degistirilir, bu
          yuzden "yeni ad" kontrolu ContainsKey ile yapilir. }
        if (FServer.FMaxPrepared > 0) and (not Stmts.ContainsKey(nm)) and
           (Stmts.Count >= FServer.FMaxPrepared) then
        begin
          ExtFail(Format('prepared statement siniri asildi (max %d)',
            [FServer.FMaxPrepared]));
          Continue;
        end;
        if FServer.FMaxStmtSqlBytes > 0 then
        begin
          totalBytes := TotalStmtSqlBytes;
          if Stmts.TryGetValue(nm, stOld) then
            Dec(totalBytes, Int64(Length(stOld.Sql)));
          Inc(totalBytes, Int64(Length(q)));
          if totalBytes > FServer.FMaxStmtSqlBytes then
          begin
            ExtFail(Format('prepared statement SQL metni siniri asildi ' +
              '(%d > %d bayt)', [totalBytes, FServer.FMaxStmtSqlBytes]));
            Continue;
          end;
        end;
        Stmts.AddOrSetValue(nm, st);
        if not SendPg(FIO, PgMsg('1', '')) then Break;
      end
      else if typ = Ord('B') then            // Bind
      begin
        p := 1;
        nm := ReadCStr(payload, p, cok);      // portal
        if not cok then
        begin
          ExtFail('Bind mesaji eksik NUL sonlandirici');
          Continue;
        end;
        q := ReadCStr(payload, p, cok);       // statement
        if not cok then
        begin
          ExtFail('Bind mesaji eksik NUL sonlandirici');
          Continue;
        end;
        if not Stmts.TryGetValue(q, st) then
        begin
          ExtFail('prepared statement yok: ' + q);
          Continue;
        end;
        nFmt := TakeI16;
        if (nFmt < 0) or (p + nFmt * 2 - 1 > Length(payload)) then
        begin
          ExtFail('Bind mesaji eksik parametre formati');
          Continue;
        end;
        SetLength(fmts, nFmt);
        for i2 := 0 to nFmt - 1 do fmts[i2] := TakeI16;
        nParams := TakeI16;
        // `?` yer tutuculari icin: Parse'te OID verilmediyse Bind sayisini
        // esas al (standart istemciler $n kullanir; bu yalnizca uyumluluk).
        if (Length(st.ParamOids) = 0) and (nParams > 0) then
        begin
          SetLength(st.ParamOids, nParams);
          for i2 := 0 to nParams - 1 do st.ParamOids[i2] := 25;
        end;
        if nParams <> Length(st.ParamOids) then
        begin
          ExtFail(Format('parametre sayisi uyusmuyor: beklenen %d, gelen %d',
            [Length(st.ParamOids), nParams]));
          Continue;
        end;
        if (nFmt <> 0) and (nFmt <> 1) and (nFmt <> nParams) then
        begin
          ExtFail('parametre format sayisi gecersiz');
          Continue;
        end;
        SetLength(params, nParams);
        SetLength(paramsNull, nParams);
        for i2 := 0 to nParams - 1 do paramsNull[i2] := False;
        bad := False;
        for i2 := 0 to nParams - 1 do
        begin
          if p + 3 > Length(payload) then
          begin
            bad := True;
            Break;
          end;
          plen := TakeI32;
          if plen = -1 then
          begin
            // F-49 (SKILL6 03): PostgreSQL NULL parametresi. Metin ''olarak
            // baglanirsa NULL tasiyan tabloda gercek bos metne donusurdu;
            // maske ile motorda gercek NULL olur.
            params[i2] := '';
            paramsNull[i2] := True;
            Continue;
          end;
          if (plen < 0) or (p + plen - 1 > Length(payload)) then
          begin
            bad := True;
            Break;
          end;
          raw := Copy(payload, p, plen);
          Inc(p, plen);
          if nFmt = 0 then fmt := 0
          else if nFmt = 1 then fmt := fmts[0]
          else fmt := fmts[i2];
          try
            params[i2] := PgParamText(raw, fmt, st.ParamOids[i2]);
          except
            on E: Exception do
            begin
              bad := True;
              ExtFail(E.Message);
              Break;
            end;
          end;
        end;
        if bad then Continue;
        nResFmt := TakeI16;
        if (nResFmt < 0) or (p + nResFmt * 2 - 1 > Length(payload)) then
        begin
          ExtFail('Bind mesaji eksik sonuc formati');
          Continue;
        end;
        bad := False;
        SetLength(rfmts, 0);
        for i2 := 0 to nResFmt - 1 do
        begin
          if p + 1 > Length(payload) then
          begin
            bad := True;
            Break;
          end;
          SetLength(rfmts, Length(rfmts) + 1);
          rfmts[High(rfmts)] := TakeI16;
          if (rfmts[High(rfmts)] <> 0) and (rfmts[High(rfmts)] <> 1) then
            bad := True;
        end;
        if bad then
        begin
          ExtFail('gecersiz sonuc formati (0/1 beklenir)');
          Continue;
        end;
        pt := Default(TPgPortal);
        pt.Sql := st.Sql;
        pt.Params := params;
        pt.ParamsNull := paramsNull;
        pt.ResFmts := rfmts;
        pt.Done := False;
        pt.Sent := 0;
        { v3.64 (SKILL5 9.5): baglanti basina portal siniri. Sync gondermeden
          portal acip sonuc tutma saldirisi burada kesilir. Ayni adi yeniden
          baglamak yeni kaynak tuketmez. }
        if (FServer.FMaxPortals > 0) and (not Portals.ContainsKey(nm)) and
           (Portals.Count >= FServer.FMaxPortals) then
        begin
          ExtFail(Format('portal siniri asildi (max %d)',
            [FServer.FMaxPortals]));
          Continue;
        end;
        { SKILL6 04: ayni adla yeniden Bind eski imleci serbest birakir. }
        if Portals.TryGetValue(nm, ptOld) then
          if ptOld.Cur <> nil then ptOld.Cur.Free;
        Portals.AddOrSetValue(nm, pt);
        if not SendPg(FIO, PgMsg('2', '')) then Break;
      end
      else if typ = Ord('D') then            // Describe
      begin
        if Length(payload) >= 2 then
        begin
          kind := AnsiChar(payload[1]);
          p := 2;
          nm := ReadCStr(payload, p, cok);
          if not cok then
          begin
            ExtFail('mesaj alaninda eksik NUL sonlandirici');
            Continue;
          end;
          if kind = 'S' then
          begin
            if not Stmts.TryGetValue(nm, st) then
            begin
              ExtFail('prepared statement yok: ' + nm);
              Continue;
            end;
            if not SendPg(FIO, ParamDescMsg(st.ParamOids)) then Break;
            if not SendPg(FIO, PgMsg('n', '')) then Break;          // NoData
          end
          else if Portals.TryGetValue(nm, pt) then
          begin
            // COPY FROM STDIN / TO STDOUT akisi Describe sirasinda
            // BASLATILMAZ; PostgreSQL gibi NoData donulur. Aksi halde
            // Describe, istemciden veri bekleyen bir kopya acardi.
            if TryParsePgCopy(pt.Sql, CopySpec, cpErr) and
               (CopySpec.FromStdin or CopySpec.ToStdout) then
            begin
              if not SendPg(FIO, PgMsg('n', '')) then Break;
            end
            else
            begin
              { SKILL6 04: Describe artik sonucu TAMAMEN calistirmaz;
                imleci acar ve yalnizca ilk tampon parcasini ceker. }
              if pt.Cur = nil then
              begin
                ExecutePortal(pt);
                Portals.AddOrSetValue(nm, pt);
              end;
              if (pt.Err = '') and (Length(pt.Res.Fields) = 0) and (not pt.Done) then
              begin
                PullPortalChunk(pt);
                Portals.AddOrSetValue(nm, pt);
              end;
              if pt.Err <> '' then
                ExtFail(pt.Err)
              else if Length(pt.Res.Fields) > 0 then
              begin
                if not SendPg(FIO, RowDescMsgFmt(pt.Res.Fields, pt.Res.FieldTypes, pt.ResFmts)) then Break;
              end
              else if not SendPg(FIO, PgMsg('n', '')) then Break;
            end;
          end
          else
            ExtFail('portal yok: ' + nm);
        end;
      end
      else if typ = Ord('E') then            // Execute
      begin
        p := 1;
        nm := ReadCStr(payload, p, cok);
        if not cok then
        begin
          ExtFail('Execute mesaji eksik NUL sonlandirici');
          Continue;
        end;
        { v3.64 (SKILL5 10.1): PostgreSQL Execute govdesi portal adindan SONRA
          Int32 maxRows tasir. Onceden bu alan HIC okunmuyordu; sonucun tamami
          her Execute'ta gonderiliyordu. Simdi gercek limit uygulanir
          (0 = sinirsiz, negatif = 0 gibi). }
        maxRows := TakeI32;
        if maxRows < 0 then maxRows := 0;
        if Portals.TryGetValue(nm, pt) then
        begin
          // M1: extended protocol uzerinden COPY. Akis Execute aninda
          // baslar; CopyIn/CopyOut mesajlari burada tuketilir/uretilir.
          // ReadyForQuery gonderilmez; istemci Sync gonderince gonderilir.
          if TryParsePgCopy(pt.Sql, CopySpec, cpErr) and
             (CopySpec.FromStdin or CopySpec.ToStdout) then
          begin
            if pt.Done then
              ExtFail('portal zaten calistirildi: ' + nm)
            else
            begin
              pt.Done := True;
              Portals.AddOrSetValue(nm, pt);
              if CopySpec.FromStdin then
                copyOk := HandlePgCopyIn(FIO, FSql, CopySpec,
                  FServer.FCopyMaxBytes, FServer.FMaxMessageBytes,
                  FServer.FReadTimeoutMs, False, copyErr)
              else
                copyOk := HandlePgCopyOut(FIO, FSql, CopySpec, False, copyErr);
              if copyErr then
                skipUntilSync := True;
              if not copyOk then Break;
              InterlockedIncrement(FServer.FServed);
            end;
          end
          else
          begin
            if pt.Cur = nil then
            begin
              ExecutePortal(pt);
              Portals.AddOrSetValue(nm, pt);
            end;
            if pt.Err <> '' then
              ExtFail(pt.Err)
            else
            begin
              { SKILL6 04: satirlar imlecten PARCA PARCA cekilir; tampon
                tukenince bir sonraki parca istenir. maxRows dolunca imlec
                saklanir ve PortalSuspended ('s') yollanir; sonraki Execute
                kaldigi yerden devam eder (sorgu YENIDEN CALISTIRILMAZ).
                maxRows=0 tum satirlari gonderir (yine parca parca). }
              sentThis := 0;
              while (maxRows = 0) or (sentThis < maxRows) do
              begin
                if pt.BufPos >= Length(pt.Res.Rows) then
                begin
                  if pt.Done then Break;
                  if not PullPortalChunk(pt) then Break;
                end;
                if not SendPg(FIO, DataRowMsgFmt(pt.Res.Rows[pt.BufPos],
                  pt.Res.FieldTypes, pt.ResFmts, PgRowNulls(pt.Res, pt.BufPos))) then Break;
                Inc(pt.BufPos);
                Inc(pt.Sent);
                Inc(sentThis);
              end;
              Portals.AddOrSetValue(nm, pt);
              if pt.Err <> '' then
                ExtFail(pt.Err)
              else if pt.Done and (pt.BufPos >= Length(pt.Res.Rows)) then
              begin
                pt.Res.Affected := pt.Sent;
                if not SendPg(FIO, CommandMsg(CommandTag(pt.Sql, pt.Res))) then Break;
                InterlockedIncrement(FServer.FServed);
              end
              else if not SendPg(FIO, PgMsg('s', '')) then
                Break;
            end;
          end;
        end
        else
          ExtFail('portal yok: ' + nm);
      end
      else if typ = Ord('C') then            // Close
      begin
        if Length(payload) >= 2 then
        begin
          kind := AnsiChar(payload[1]);
          p := 2;
          nm := ReadCStr(payload, p, cok);
          if not cok then
          begin
            ExtFail('mesaj alaninda eksik NUL sonlandirici');
            Continue;
          end;
          if kind = 'S' then Stmts.Remove(nm)
          else
          begin
            { SKILL6 04: portal kapaninca imleci DERHAL birak. }
            if Portals.TryGetValue(nm, pt) then
              if pt.Cur <> nil then pt.Cur.Free;
            Portals.Remove(nm);
          end;
        end;
        if not SendPg(FIO, PgMsg('3', '')) then Break;
      end
      else if typ = Ord('S') then            // Sync
      begin
        skipUntilSync := False;
        { R2-A-11: PostgreSQL semantiginde Sync islemi bitirir; portallar
          ISLEM sonunda dusurulur, Sync'te DEGIL.
          v3.64 (SKILL5 10.1) DUZELTME: burada eskiden `Portals.Clear`
          cagriliyordu. Bu, Execute maxRows ile parca parca okumayi
          IMKANSIZ kiliyordu: gercek istemciler (JDBC/FetchSize, libpq)
          her partiden sonra Sync gonderdigi icin ikinci Execute her zaman
          "portal yok" aliyordu; maxRows yalniz kagit uzerinde kaliyordu.
          Bellek sinirsizligi ARTIK MaxPortals + MaxPortalResultBytes ile
          sinirlanir (asilirsa kontrollu hata), yani Sync'in eski koruma
          amaci baska (daha kesin) bir mekanizmayla saglanir. Portallar
          Close, ayni adla yeniden Bind veya baglanti sonunda biter. }
        if not SendPg(FIO, ReadyMsg) then Break;
      end
      else if typ = Ord('H') then            // Flush: hemen gonderiyoruz, no-op
      begin
      end
      else
      begin
        // Bilinmeyen mesaj turu: protokol bozulmasin diye kapat.
        Break;
      end;
    end;
  finally
    { SKILL6 04: portal imlecleri baglanti sonunda serbest birakilir. }
    if Portals <> nil then
      for pt in Portals.Values do
        if pt.Cur <> nil then pt.Cur.Free;
    Portals.Free;
    Stmts.Free;
    FreeAndNil(FIO);
  end;
end;

{ --------------------------------------------------------- kabul thread }

constructor TVdbPgAccept.Create(AServer: TVdbPgServer);
begin
  inherited Create(True);
  FreeOnTerminate := False;
  FServer := AServer;
  Start;
end;

procedure TVdbPgAccept.Execute;
var
  sock: TVdbSocket;
  tmrOk: Boolean;
  wouldBlock: Boolean;
  tmrFn: TVdbPgSockTimeoutFunc;
begin
  while not FServer.FStopping do
  begin
    { SKILL10: BLOKLAMAYAN kabul. select() ile en fazla 200 ms beklenir;
      Stop bayragi bu pencerede gorulur ve is parcacigi kendi kendine
      cikar. accept yine de non-blocking oldugu icin "select hazir dedi
      ama baglanti dustu" yarisinda bile kilitlenme olmaz. }
    if not VdbWaitSock(FServer.FListen, False, 200) then Continue;
    sock := VdbTcpAcceptNb(FServer.FListen, wouldBlock);
    if sock = VDB_SOCK_INVALID then
    begin
      if wouldBlock then Continue;   // bekleyen baglanti yok
      Break;                          // gercek hata / dinleme kapandi
    end;
    { Kabul edilen soket non-blocking kipini DEVRALMAMALI; acikca
      bloklamaya donulur (Windows'ta devralma davranisi surumlere gore
      degisir). }
    VdbSockSetNonBlocking(sock, False);
    FServer.GcFinished;   // P-185: bitmis baglantilar slot bosaltir
    { v3.56 / Sprint E: zaman asimlari KABUL ANINDA kurulur; boylece
      baslangic (startup) ve TLS el sikismasi da korunur.
      v3.60 / SKILL5 9.1: FAIL-CLOSED. ONCEDEN bu cagrinin donusu
      YUTULUYORDU: kurulum basarisiz olsa da baglanti sunuluyor ve o
      sokette sinirsiz bloklama suruyordu; tek bayt gonderip bekleyen
      istemci slotu/is parcacigini surekli tutabiliyordu (MaxConns kadar
      bos soket sunucuyu kalici kapatir). Zaman asimi kurulamazsa baglanti
      HIC sunulmaz: protokol mesaji gondermeden kapatilir. Iki zaman asimi
      da 0 ise (yapilandirmayla bilerek kapatilmis) kurulum basarili
      sayilir; bu durumda fail-closed devreye girmez. }
    { FPC 3.2.4 / Delphi modu: bir yordam degiskenini `<> nil` ile
      karsilastirmak, AYNI rutinde sonraki cagrisinin imzasini bozuyor
      ("Wrong number of parameters specified for call to <Procedure
      Variable>"). Olculdu (kucuk izolasyon programlari): `Assigned()`
      ayni sorunu YARATMIYOR. Bu yuzden kanca tek cagri noktasina indirildi
      ve nil denetimi Assigned ile yapiliyor. }
    tmrFn := FServer.FSockTimeoutFunc;
    if not Assigned(tmrFn) then
      tmrFn := @VdbSockSetTimeouts;
    tmrOk := tmrFn(sock, FServer.FReadTimeoutMs, FServer.FWriteTimeoutMs);
    if not tmrOk then
    begin
      VdbSockClose(sock);
      Continue;
    end;
    if FServer.ConnCount >= FServer.FMaxConns then
    begin
      VdbSockClose(sock);   // startup oncesi: protokol mesaji gondermeden kapat
      Continue;
    end;
    TVdbPgConn.Create(FServer, sock);
  end;
end;

{ --------------------------------------------------------------- sunucu }

constructor TVdbPgServer.Create(const ADir: string; APort: Word);
begin
  inherited Create;
  FDir := ADir;
  FPort := APort;
  FListen := VDB_SOCK_INVALID;
  FConnsLock := TCriticalSection.Create;
  FConns := TList.Create;
  FSockTimeoutFunc := nil;   // v3.60: varsayilan gercek cagri
  FMaxConns := 64;
  { v3.56: varsayilanlar. Mesaj siniri eski 64 MiB sabitinin aynisi;
    COPY toplami ve zaman asimlari YENI (onceden sinirsizdi). }
  FReadTimeoutMs := 30000;
  FWriteTimeoutMs := 30000;
  FMaxMessageBytes := 64 * 1024 * 1024;
  FCopyMaxBytes := Int64(256) * 1024 * 1024;
  { v3.64 (SKILL5 9.5): portal/prepared statement kaynak sinirlari. }
  FMaxPrepared := 512;
  FMaxStmtSqlBytes := Int64(4) * 1024 * 1024;
  FMaxPortals := 256;
  FMaxPortalResultBytes := Int64(64) * 1024 * 1024;
  FTls := nil;
  FTlsCert := '';
  FTlsKey := '';
  FAuth := TDictionary<string, TVdbPgScramUser>.Create;
  FAuthLock := TCriticalSection.Create;
  FAuthPenalty := TDictionary<string, TVdbPgAuthPenalty>.Create;
  FAuthMaxFailures := 5;
  FAuthFailureWindowSec := 60;
  FAuthLockoutSec := 30;
  FAuthGlobalMaxFailures := 200;
  FTotalFailures := 0;
  FTotalFailStart := 0;
  FRequireTls := False;
  { F-37: guvenli varsayilanlar. Eskiden '0.0.0.0' (tum arayuzler) ve
    trust idi; artik yalniz yerel dinlenir ve uzak dinleme icin kimlik
    dogrulama + zorunlu TLS sarttir. }
  FBindHost := '127.0.0.1';
  FAllowInsecureRemote := False;
  { F-46 (SKILL6 02): rolu eslenmemis kullanici varsayilan olarak
    REDDEDILIR; eskiden dogrulanan her kullanici sinirsiz yetkiye sahipti. }
  FAllowUnmappedUsers := False;
  { v3.69 / SKILL6 05: CancelRequest destegi. PID sayaci 1000'den baslar
    (0 ve 1 anlamsiz/eski sabit).
    SKILL10: secret durumu artik saklanmaz; her secret OS CSPRNG'den
    bagimsiz uretilir (bkz. NextSecret). }
  FNextBackendPid := 1000;
  FCancelHits := 0;
  FQueryTimeoutMs := 0;
end;

function TVdbPgServer.NextBackendPid: LongInt;
begin
  Result := InterlockedIncrement(FNextBackendPid);
end;

function TVdbPgServer.NextSecret: LongInt;
var
  b: TBytes;
  x: Cardinal;
begin
  { SKILL10: OS CSPRNG (VDbCryptRandom: Windows CryptGenRandom,
    Unix /dev/urandom). Eski xorshift32 kriptografik degildi; 32 bit
    durumu gozlemlenen secret'lardan geri cozulebiliyordu.
    Fail-closed: RNG yoksa/hata verirse 0 doner; cagiran baglantiyi
    reddeder. Zayif bir degere DUSULMEZ. }
  Result := 0;
  try
    if not VDbCryptRandom(b, 4) then Exit;
  except
    Exit;
  end;
  if Length(b) < 4 then Exit;
  x := Cardinal(b[0]) or (Cardinal(b[1]) shl 8) or
       (Cardinal(b[2]) shl 16) or (Cardinal(b[3]) shl 24);
  if x = 0 then
  begin
    { x = 0 HandleCancel tarafindan 'secret yok' sayilir; tekrar dene. }
    b := nil;
    try
      if not VDbCryptRandom(b, 4) then Exit;
    except
      Exit;
    end;
    if Length(b) < 4 then Exit;
    x := Cardinal(b[0]) or (Cardinal(b[1]) shl 8) or
         (Cardinal(b[2]) shl 16) or (Cardinal(b[3]) shl 24);
    if x = 0 then Exit;
  end;
  Result := LongInt(x);
end;

function TVdbPgServer.HandleCancel(APid, ASecret: LongInt): Boolean;
var
  i: Integer;
  c: TVdbPgConn;
begin
  Result := False;
  if (APid <= 0) or (ASecret = 0) then Exit;
  FConnsLock.Enter;
  try
    for i := 0 to FConns.Count - 1 do
    begin
      c := TVdbPgConn(FConns[i]);
      if (c <> nil) and (not c.Finished) and
         (c.BackendPid = APid) and (c.BackendSecret = ASecret) then
      begin
        c.RequestCancel;
        InterlockedIncrement(FCancelHits);
        Exit(True);
      end;
    end;
  finally
    FConnsLock.Leave;
  end;
end;

function TVdbPgServer.GetCancelHits: Integer;
begin
  Result := InterlockedExchangeAdd(FCancelHits, 0);
end;

procedure TVdbPgServer.SetMaxConns(AValue: Integer);
begin
  if AValue < 1 then AValue := 1;
  if AValue > 4096 then AValue := 4096;
  FMaxConns := AValue;
end;

function TVdbPgServer.GetConnCount: Integer;
var
  i: Integer;
begin
  { v3.56: BITMIS is parcaciklari SAYILMAZ. Onceden accept dongusu
    FConns.Count'a bakiyordu; thread bitmis olsa da GcFinished calisana
    kadar slot dolu gorunuyordu. Artik sayac gercek (canli) baglanti
    sayisidir; kapasite karari da bunu kullanir. }
  Result := 0;
  FConnsLock.Enter;
  try
    for i := 0 to FConns.Count - 1 do
      if not TVdbPgConn(FConns[i]).Finished then Inc(Result);
  finally
    FConnsLock.Leave;
  end;
end;

destructor TVdbPgServer.Destroy;
begin
  Stop;
  CloseTls;
  FConns.Free;
  FConnsLock.Free;
  FAuth.Free;
  FAuthPenalty.Free;
  FAuthLock.Free;
  inherited;
end;

procedure TVdbPgServer.CloseEngine;
begin
  if Ftb <> nil then begin Ftb.Close; Ftb.Free; Ftb := nil; end;
  FBe := nil;
end;

procedure TVdbPgServer.CloseTls;
begin
  if FTls <> nil then
  begin
    FTls.Free;
    FTls := nil;
  end;
end;

function TVdbPgServer.GetTlsActive: Boolean;
begin
  Result := FTls <> nil;
end;

procedure TVdbPgServer.SetTlsFiles(const ACertFile, AKeyFile: string);
begin
  if FReady then
    raise EVdbTlsError.Create('TLS yalniz sunucu baslamadan ayarlanabilir');
  FTlsCert := ACertFile;
  FTlsKey := AKeyFile;
end;

procedure TVdbPgServer.AddUser(const AUser, APassword: string;
  AIterations: Integer; const ASqlRole: string);
var
  u: TVdbPgScramUser;
  sp, ck: TBytes;
begin
  if FReady then
    raise EVdbCryptError.Create('kullanici yalniz sunucu baslamadan eklenebilir',
      VDB_CRYPTO_ERR);
  if AUser = '' then
    raise EVdbCryptError.Create('kullanici adi bos olamaz', VDB_CRYPTO_ERR);
  { P-185: taban 4096 -> 15000 (RFC 7677 onerdigi pratik taban). }
  if AIterations < 15000 then AIterations := 15000;
  if AIterations > 1000000 then AIterations := 1000000;
  if not VDbCryptNewSalt(u.Salt) then
    raise EVdbCryptError.Create('tuz uretilemedi', VDB_CRYPTO_ERR);
  u.Iterations := AIterations;
  sp := VDbPbkdf2Sha256(VDbCryptStrToBytes(APassword), u.Salt,
    u.Iterations, 32);
  ck := VDbCryptHmacSha256(sp, PgBytes('Client Key'));
  u.StoredKey := VDbCryptSha256(ck);
  u.ServerKey := VDbCryptHmacSha256(sp, PgBytes('Server Key'));
  { F-46 (SKILL6 02): kullanici -> SQL rolu baglantisi. Bos rol, "hicbir
    rol" demektir ve varsayilan olarak baglanti reddedilir. }
  u.SqlRole := ASqlRole;
  if Length(sp) > 0 then FillChar(sp[0], Length(sp), 0);
  if Length(ck) > 0 then FillChar(ck[0], Length(ck), 0);
  FAuthLock.Enter;
  try
    FAuth.AddOrSetValue(AUser, u);
  finally
    FAuthLock.Leave;
  end;
end;

function TVdbPgServer.UserRole(const AUser: string): string;
var
  u: TVdbPgScramUser;
begin
  Result := '';
  FAuthLock.Enter;
  try
    if FAuth.TryGetValue(AUser, u) then Result := u.SqlRole;
  finally
    FAuthLock.Leave;
  end;
end;

procedure TVdbPgServer.ClearUsers;
begin
  FAuthLock.Enter;
  try
    FAuth.Clear;
    { Kullanici listesi sifirlanirsa cezalar da anlamsiz kalir. }
    FAuthPenalty.Clear;
    FTotalFailures := 0;
    FTotalFailStart := 0;
  finally
    FAuthLock.Leave;
  end;
end;

{ R-4: kimlik dogrulama denemesi sinirlama -------------------------------- }

procedure TVdbPgServer.AuthReset;
begin
  FAuthLock.Enter;
  try
    FAuthPenalty.Clear;
    FTotalFailures := 0;
    FTotalFailStart := 0;
  finally
    FAuthLock.Leave;
  end;
end;

{ R-4: ceza penceresi monotonik saatle olculur. Once duvar saati (`Now`)
  kullaniliyordu; WSL/Linux'ta saat geriye adim atinca kilit gereksiz
  yere uzuyor, ileri gidince erken acilip parola taramasina kapi
  aciyordu. `GetTickCount64` monotiktir, iki yonde de kaymaz. }
function AuthNowMs: Int64;
begin
  Result := Int64(GetTickCount64);
end;

{ Pencere suresi asildiysa sayac sifirlanir. Cagiran FAuthLock'i tutar. }
function AuthWindowExpired(AStartMs: Int64; AWindowSec: Integer): Boolean;
begin
  if AStartMs <= 0 then Exit(True);
  if AWindowSec <= 0 then Exit(False);
  Result := (AuthNowMs - AStartMs) > Int64(AWindowSec) * 1000;
end;

procedure TVdbPgServer.NoteAuthFailure(const AUser: string);
var
  pen: TVdbPgAuthPenalty;
  have: Boolean;
begin
  if AUser = '' then Exit;
  FAuthLock.Enter;
  try
    if (FAuthGlobalMaxFailures > 0) and
       AuthWindowExpired(FTotalFailStart, FAuthFailureWindowSec) then
    begin
      FTotalFailures := 0;
      FTotalFailStart := AuthNowMs;
    end;
    if FAuthGlobalMaxFailures > 0 then Inc(FTotalFailures);

    have := FAuthPenalty.TryGetValue(AUser, pen);
    if (not have) or AuthWindowExpired(pen.FirstAt, FAuthFailureWindowSec) then
    begin
      pen.Failures := 0;
      pen.FirstAt := AuthNowMs;
      pen.LockedUntil := 0;
    end;
    Inc(pen.Failures);
    if (FAuthMaxFailures > 0) and (pen.Failures >= FAuthMaxFailures) and
       (FAuthLockoutSec > 0) then
      pen.LockedUntil := AuthNowMs + Int64(FAuthLockoutSec) * 1000;
    FAuthPenalty.AddOrSetValue(AUser, pen);
  finally
    FAuthLock.Leave;
  end;
end;

procedure TVdbPgServer.NoteAuthSuccess(const AUser: string);
begin
  FAuthLock.Enter;
  try
    FAuthPenalty.Remove(AUser);
  finally
    FAuthLock.Leave;
  end;
end;

function TVdbPgServer.AuthLocked(const AUser: string): Boolean;
var
  pen: TVdbPgAuthPenalty;
begin
  Result := False;
  FAuthLock.Enter;
  try
    { Parola taramasi korumasi: pencere icinde toplam esik asildiysa
      kullanici adindan bagimsiz olarak herkes kilitlenir. }
    if (FAuthGlobalMaxFailures > 0) and (FTotalFailures >= FAuthGlobalMaxFailures)
       and (not AuthWindowExpired(FTotalFailStart, FAuthFailureWindowSec)) then
      Exit(True);
    if not FAuthPenalty.TryGetValue(AUser, pen) then Exit;
    if pen.LockedUntil <= 0 then Exit;
    Result := pen.LockedUntil > AuthNowMs;
  finally
    FAuthLock.Leave;
  end;
end;

function TVdbPgServer.AuthFailureCount(const AUser: string): Integer;
var
  pen: TVdbPgAuthPenalty;
begin
  Result := 0;
  FAuthLock.Enter;
  try
    if FAuthPenalty.TryGetValue(AUser, pen) then
    begin
      if AuthWindowExpired(pen.FirstAt, FAuthFailureWindowSec) then Exit(0);
      Result := pen.Failures;
    end;
  finally
    FAuthLock.Leave;
  end;
end;

function TVdbPgServer.MetricsSnapshot: string;
var
  q: TVSql;
begin
  Result := '';
  if (not FReady) or (Ftb = nil) then Exit;
  { P-182: TVSql nesnesi oturum durumu tutmaz (plan onbellegi bostur);
    kisa omurlu acilir, metin alinir ve kapatilir. Sayaclarin bir kismi
    (komut sayisi) VDbMonitor uzerinden GLOBAL okunur. }
  q := TVSql.Create(Ftb);
  try
    Result := q.GetMetricsText;
  finally
    q.Free;
  end;
end;

function TVdbPgServer.ExposureError: string;
begin
  Result := '';
  { R-4 / F-37: loopback disi dinleme varsayilan olarak YOK. Uzak dinleme
    ancak kimlik dogrulama + ZORUNLU TLS ile acilir; AllowInsecureRemote
    bilincli bir kacis kapisidir (or. TLS'i disarida sonlandiran vekil). }
  if VdbHostIsLoopback(FBindHost) then Exit;
  if FAllowInsecureRemote then Exit;
  if not AuthRequired then
  begin
    Result := 'guvensiz uzak dinleme (' + FBindHost +
      '): kimlik dogrulama yok; AddUser ile kullanici ekleyin ve' +
      ' zorunlu TLS icin SetTlsFiles + RequireTls kullanin ya da' +
      ' AllowInsecureRemote=True yapin';
    Exit;
  end;
  if not FRequireTls then
    Result := 'guvensiz uzak dinleme (' + FBindHost +
      '): TLS zorunlu degil; SetTlsFiles + RequireTls=True verin ya da' +
      ' AllowInsecureRemote=True yapin';
end;

function TVdbPgServer.GetAuthRequired: Boolean;
begin
  FAuthLock.Enter;
  try
    Result := FAuth.Count > 0;
  finally
    FAuthLock.Leave;
  end;
end;

function TVdbPgServer.Start(out AErr: string): Boolean;
var
  rh: string;
begin
  Result := False;
  AErr := '';
  if FReady then
  begin
    AErr := 'sunucu zaten aktif';
    Exit;
  end;
  { F-37: uzak dinleme kimlik dogrulama + zorunlu TLS olmadan reddedilir;
    motor/soket acilmadan once karar verilir (fail closed). }
  AErr := ExposureError;
  if AErr <> '' then Exit;
  if FRequireTls and (FTlsCert = '') then
  begin
    AErr := 'TLS zorunlu ama sertifika ayarlanmadi';
    Exit;
  end;
  try
    { P-182: v2 dosyalari da acilebilsin (AllowV2=True); yeni dosyalar v3
      olarak olusturulur. Boylece sunucu eski VODB veritabaniyla da calisir. }
    VdbOpen(FDir, FBe, True, True);
    Ftb := TVTableDb.CreateBackend(FBe);
    Ftb.Open(FDir);
  except
    on E: Exception do
    begin
      AErr := 'motor acilamadi: ' + E.Message;
      CloseEngine;
      Exit;
    end;
  end;
  if (FTlsCert <> '') or (FTlsKey <> '') then
  begin
    if (FTlsCert = '') or (FTlsKey = '') then
    begin
      AErr := 'TLS icin sertifika ve anahtar birlikte verilmeli';
      CloseEngine;
      Exit;
    end;
    try
      FTls := TVdbTlsContext.CreateServer(FTlsCert, FTlsKey);
    except
      on E: Exception do
      begin
        AErr := 'TLS: ' + E.Message;
        CloseTls;
        CloseEngine;
        Exit;
      end;
    end;
  end;
  { R-4 / F-37: dinleme adresi normalizasyonu ve "trust yalniz loopback"
    kurali burada da uygulanir. Bu kural VdbResolveListenHost'ta vardi ama
    PG sunucusu onu HIC cagirmiyordu; ham '0.0.0.0' + trust kombinasyonu
    dogrudan dinlemeye gidiyordu. }
  rh := VdbResolveListenHost(FBindHost,
    (not AuthRequired) and (not FAllowInsecureRemote), AErr);
  if AErr <> '' then
  begin
    CloseTls;
    CloseEngine;
    Exit;
  end;
  FListen := VdbTcpListen(rh, FPort);
  if FListen = VDB_SOCK_INVALID then
  begin
    AErr := 'dinleme kurulamadi (' + rh + ':' +
      IntToStr(FPort) + ')';
    CloseTls;
    CloseEngine;
    Exit;
  end;
  { SKILL10: kabul dongusu non-blocking accept kullanir; dinleme soketi
    bloklamaz. Stop, accept is parcacigini kapatmaya calismadan (Windows'ta
    guvenilmez) yalniz FStopping bayragiyla ve kisa bir bekleme ile
    durdurabilir. Kurulamazsa eski bloklu davranis surer. }
  VdbSockSetNonBlocking(FListen, True);
  FStopping := False;
  FReady := True;
  FLastErr := '';
  FServed := 0;
  FAccept := TVdbPgAccept.Create(Self);
  Result := True;
end;

procedure TVdbPgServer.Stop;
var
  snap: array of TVdbPgConn;
  i, n: Integer;
begin
  if not FReady then Exit;
  FStopping := True;
  { SKILL10: SIRA onemli. Eskiden dinleme soketi once kapatilip sonra
    accept is parcacigi bekleniyordu; Windows'ta bloklu accept her zaman
    uyanmiyor ve baska bir is parcacigi accept'te iken soketi kapatmak
    handle yeniden kullanimi yarisina acikti (NL7 ~30 s). Artik accept
    dongusu non-blocking accept + 200 ms dilimlerle FStopping'i kendisi
    gorur; bu yuzden ONCE beklenir, soket SONRA kapatilir. }
  if FAccept <> nil then
  begin
    FAccept.WaitFor;
    FreeAndNil(FAccept);
  end;
  if FListen <> VDB_SOCK_INVALID then
  begin
    VdbSockShutdown(FListen);
    VdbSockClose(FListen);
    FListen := VDB_SOCK_INVALID;
  end;
  FConnsLock.Enter;
  try
    n := FConns.Count;
    SetLength(snap, n);
    for i := 0 to n - 1 do
      snap[i] := TVdbPgConn(FConns[i]);
  finally
    FConnsLock.Leave;
  end;
  for i := 0 to High(snap) do
    snap[i].Wake;
  for i := 0 to High(snap) do
  begin
    snap[i].WaitFor;
    snap[i].Free;
  end;
  FConnsLock.Enter;
  try
    FConns.Clear;
  finally
    FConnsLock.Leave;
  end;
  CloseTls;
  CloseEngine;
  FReady := False;
end;

procedure TVdbPgServer.AddConn(AConn: TVdbPgConn);
begin
  FConnsLock.Enter;
  try
    FConns.Add(AConn);
  finally
    FConnsLock.Leave;
  end;
end;

procedure TVdbPgServer.GcFinished;
var
  dead: TList;
  i: Integer;
begin
  { Bitmis thread'ler once listedan cikarilir (kisa kilit), sonra DISARIDA
    Free edilir — TVdbPgConn.Destroy FConnsLock'a dokunmaz (dogrulanmistir),
  yine de kilit altinda Free etmemek Stop()'in kalibiyla birebir aynidir. }
  dead := nil;
  FConnsLock.Enter;
  try
    for i := FConns.Count - 1 downto 0 do
      if TVdbPgConn(FConns[i]).Finished then
      begin
        if dead = nil then dead := TList.Create;
        dead.Add(FConns[i]);
        FConns.Delete(i);
      end;
  finally
    FConnsLock.Leave;
  end;
  if dead <> nil then
    try
      for i := 0 to dead.Count - 1 do
        TVdbPgConn(dead[i]).Free;
    finally
      dead.Free;
    end;
end;

end.
