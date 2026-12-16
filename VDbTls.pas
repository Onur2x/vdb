unit VDbTls;
{ VDbTls - M1: sunucu/istemci TLS'i icin ince OpenSSL sarmalayicisi.

  Neden dinamik yukleme: motorun cekirdek derlemesi OpenSSL'e bagimli
  olmasin. DLL yoksa TLS ozelligi kapali kalir; sunucu TLS istendiginde
  acik bir hata verir. Desteklenen kutuphaneler: OpenSSL 3
  (libssl-3/libcrypto-3), OpenSSL 1.1 (libssl-1_1/libcrypto-1_1) ve
  eski 1.0.2 (ssleay32/libeay32).

  Not: Sertifika/anahtar PEM dosyasidir. Yolun ASCII olmasi onerilir;
  OpenSSL dosya adini yerel kod sayfasiyla acar. }

{$mode delphi}{$H+}

interface

uses
  SysUtils, Classes, SyncObjs, VDbNet;

type
  EVdbTlsError = class(Exception);

  TVdbTlsSession = class;

  TVdbTlsContext = class
  private
    FCtx: Pointer;
    FIsClient: Boolean;
    FHostName: string;
    FVerifyPeer: Boolean;
  public
    { Sunucu: sertifika+anahtar zorunlu. SSLv2/SSLv3 kapatilir. }
    constructor CreateServer(const ACertFile, AKeyFile: string);
    { Istemci: A CaFile ZORUNLUDUR; dogrulama kapatilamaz.
      AHostName verilirse el sikismasi sonrasi sertifika adi da eslesmelidir.
      Guvenli olmayan bir mod yoktur; CA yoksa istisna atilir. }
    constructor CreateClient(const ACaFile, AHostName: string);
    destructor Destroy; override;
    { SKILL10: ASonTick = mutlak son tarih (GetTickCount64 tabani, 0 = eski
      davranis). Verilirse el sikismasi bu tarihi ASAMAZ. }
    function Accept(ASock: TVdbSocket; out ASession: TVdbTlsSession;
      out AErr: string; ASonTick: QWord = 0;
      AWake: Pointer = nil): Boolean;
    function Connect(ASock: TVdbSocket; out ASession: TVdbTlsSession;
      out AErr: string; ASonTick: QWord = 0): Boolean;
    property IsClient: Boolean read FIsClient;
  end;

  TVdbTlsSession = class
  private
    FSSL: Pointer;
    FSock: TVdbSocket;
  public
    constructor Create(ASSL: Pointer; ASock: TVdbSocket = VDB_SOCK_INVALID);
    destructor Destroy; override;
    { Donus: >0 okunan, 0 temiz kapanis, -1 hata, -2 son tarih asimi.
      ASonTick verilirse tek bir SSL_read VDB_TLS_SLICE_MS'ten fazla
      bloklamaz ve toplam sure son tarihi asamaz. }
    function Read(ABuf: Pointer; ALen: Integer; ASonTick: QWord = 0): Integer;
    function Write(ABuf: Pointer; ALen: Integer; ASonTick: QWord = 0): Integer;
    procedure Shutdown;
  end;

function VDbTlsAvailable: Boolean;
function VDbTlsLastError: string;

implementation

uses
  {$IFDEF WINDOWS}Windows, {$ENDIF}{$IFDEF UNIX}BaseUnix, {$ENDIF}dynlibs;

const
  SSL_FILETYPE_PEM = 1;
  SSL_VERIFY_NONE = 0;
  SSL_VERIFY_PEER = 1;
  SSL_OP_NO_SSLv2 = $01000000;
  SSL_OP_NO_SSLv3 = $02000000;
  X509_V_OK = 0;
  SSL_ERROR_WANT_READ = 2;
  SSL_ERROR_WANT_WRITE = 3;
  SSL_ERROR_ZERO_RETURN = 6;
  SSL_ERROR_SYSCALL = 5;

  { SKILL10: bir OpenSSL cagrisinin tek seferde bloklayabilecegi ust sinir.
    Son tarih bundan kucukse kalan sure kullanilir; boylece TLS el sikismasi,
    SSL_read ve SSL_write MUTLAK son tarihe uyar (eskiden tek bir cagri
    soketin SO_RCVTIMEO'su kadar, yani ReadTimeoutMs=30000 ms, bloklayabiliyordu). }
  VDB_TLS_SLICE_MS = 500;

type
  TfnOpenSslInit = function(AOpts: QWord; ASettings: Pointer): Integer; cdecl;
  TfnMethod = function: Pointer; cdecl;
  TfnCtxNew = function(AMethod: Pointer): Pointer; cdecl;
  TfnCtxFree = procedure(ACtx: Pointer); cdecl;
  TfnCtxUseFile = function(ACtx: Pointer; const AFile: PAnsiChar;
    AType: Integer): Integer; cdecl;
  TfnCtxCheckKey = function(ACtx: Pointer): Integer; cdecl;
  TfnCtxSetVerify = procedure(ACtx: Pointer; AMode: Integer;
    ACallback: Pointer); cdecl;
  TfnCtxLoadVerify = function(ACtx: Pointer; const ACaFile,
    ACaPath: PAnsiChar): Integer; cdecl;
  TfnCtxSetOptions = function(ACtx: Pointer; AOptions: LongWord): LongWord; cdecl;
  TfnSslGetVerifyResult = function(ASsl: Pointer): Integer; cdecl;
  TfnSslGetPeerCert = function(ASsl: Pointer): Pointer; cdecl;
  TfnX509CheckHost = function(ACert: Pointer; const AName: PAnsiChar;
    ANameLen: NativeUInt; AFlags: LongWord; APeerName: Pointer): Integer; cdecl;
  TfnX509Free = procedure(ACert: Pointer); cdecl;
  TfnSslNew = function(ACtx: Pointer): Pointer; cdecl;
  TfnSslFree = procedure(ASsl: Pointer); cdecl;
  TfnBioNewSocket = function(AFd, ACloseFlag: Integer): Pointer; cdecl;
  TfnSslSetBio = procedure(ASsl, ARbio, AWbio: Pointer); cdecl;
  TfnSslAccept = function(ASsl: Pointer): Integer; cdecl;
  TfnSslConnect = function(ASsl: Pointer): Integer; cdecl;
  TfnSslRead = function(ASsl: Pointer; ABuf: Pointer; ALen: Integer): Integer; cdecl;
  TfnSslWrite = function(ASsl: Pointer; ABuf: Pointer; ALen: Integer): Integer; cdecl;
  TfnSslShutdown = function(ASsl: Pointer): Integer; cdecl;
  TfnSslGetError = function(ASsl: Pointer; ARet: Integer): Integer; cdecl;
  { ERR_get_error/ERR_error_string_n: unsigned long ABI'si. Windows'ta
    (win32/win64) 32 bit; Linux x86_64'te 64 bit — bu yuzden NativeUInt.
    (Eskiden QWord'du: win32'de donus 8 bayt sanilip parametreler kayiyor,
     hata yolunda erisim ihlali uretiyordu.) }
  TfnErrGetError = function: NativeUInt; cdecl;
  TfnErrString = procedure(AErr: NativeUInt; ABuf: PAnsiChar;
    ALen: NativeUInt); cdecl;
  TfnVoid = procedure; cdecl;
  TfnInt = function: Integer; cdecl;

var
  GLock: SyncObjs.TCriticalSection;
  GInitDone: Boolean;
  GInitOk: Boolean;
  GInitErr: string;
  GOpenSslInit: TfnOpenSslInit;
  GServerMethod, GClientMethod: TfnMethod;
  GCtxNew: TfnCtxNew;
  GCtxFree: TfnCtxFree;
  GCtxUseCert, GCtxUseKey: TfnCtxUseFile;
  GCtxCheckKey: TfnCtxCheckKey;
  GCtxSetVerify: TfnCtxSetVerify;
  GCtxLoadVerify: TfnCtxLoadVerify;
  GCtxSetOptions: TfnCtxSetOptions;
  GSslGetVerifyResult: TfnSslGetVerifyResult;
  GSslGetPeerCert: TfnSslGetPeerCert;
  GX509CheckHost: TfnX509CheckHost;
  GX509Free: TfnX509Free;
  GSslNew: TfnSslNew;
  GSslFree: TfnSslFree;
  GBioNewSocket: TfnBioNewSocket;
  GSslSetBio: TfnSslSetBio;
  GSslAccept: TfnSslAccept;
  GSslConnect: TfnSslConnect;
  GSslRead: TfnSslRead;
  GSslWrite: TfnSslWrite;
  GSslShutdown: TfnSslShutdown;
  GSslGetError: TfnSslGetError;
  GErrGetError: TfnErrGetError;
  GErrString: TfnErrString;

function LastOpenSslError: string;
var
  e: NativeUInt;
  buf: array[0..255] of AnsiChar;
begin
  Result := '';
  if not Assigned(GErrGetError) then Exit;
  e := GErrGetError();
  if (e = 0) or (not Assigned(GErrString)) then Exit;
  FillChar(buf, SizeOf(buf), 0);
  GErrString(e, @buf[0], SizeOf(buf) - 1);
  Result := string(AnsiString(PAnsiChar(@buf[0])));
end;

function LoadPair(const ASslName, ACryptoName: string;
  out AErr: string): Boolean;
var
  hs, hc: TLibHandle;

  function Sym(AHandle: TLibHandle; const AName: string): Pointer;
  begin
    Result := GetProcAddress(AHandle, PAnsiChar(AnsiString(AName)));
  end;

var
  p: Pointer;
begin
  Result := False;
  AErr := '';
  hc := LoadLibrary(ACryptoName);
  if hc = NilHandle then
  begin
    AErr := ACryptoName + ' yuklenemedi: ' + GetLoadErrorStr;
    Exit;
  end;
  hs := LoadLibrary(ASslName);
  if hs = NilHandle then
  begin
    AErr := ASslName + ' yuklenemedi: ' + GetLoadErrorStr;
    UnloadLibrary(hc);
    Exit;
  end;

  GCtxNew := TfnCtxNew(Sym(hs, 'SSL_CTX_new'));
  GCtxFree := TfnCtxFree(Sym(hs, 'SSL_CTX_free'));
  GCtxUseCert := TfnCtxUseFile(Sym(hs, 'SSL_CTX_use_certificate_file'));
  GCtxUseKey := TfnCtxUseFile(Sym(hs, 'SSL_CTX_use_PrivateKey_file'));
  GCtxCheckKey := TfnCtxCheckKey(Sym(hs, 'SSL_CTX_check_private_key'));
  GCtxSetVerify := TfnCtxSetVerify(Sym(hs, 'SSL_CTX_set_verify'));
  GCtxLoadVerify := TfnCtxLoadVerify(Sym(hs, 'SSL_CTX_load_verify_locations'));
  GCtxSetOptions := TfnCtxSetOptions(Sym(hs, 'SSL_CTX_set_options'));
  GSslGetVerifyResult := TfnSslGetVerifyResult(Sym(hs, 'SSL_get_verify_result'));
  GSslGetPeerCert := TfnSslGetPeerCert(Sym(hs, 'SSL_get_peer_certificate'));
  if not Assigned(GSslGetPeerCert) then
    GSslGetPeerCert := TfnSslGetPeerCert(Sym(hs, 'SSL_get1_peer_certificate'));
  GX509CheckHost := TfnX509CheckHost(Sym(hc, 'X509_check_host'));
  GX509Free := TfnX509Free(Sym(hc, 'X509_free'));
  GSslNew := TfnSslNew(Sym(hs, 'SSL_new'));
  GSslFree := TfnSslFree(Sym(hs, 'SSL_free'));
  GSslSetBio := TfnSslSetBio(Sym(hs, 'SSL_set_bio'));
  GSslAccept := TfnSslAccept(Sym(hs, 'SSL_accept'));
  GSslConnect := TfnSslConnect(Sym(hs, 'SSL_connect'));
  GSslRead := TfnSslRead(Sym(hs, 'SSL_read'));
  GSslWrite := TfnSslWrite(Sym(hs, 'SSL_write'));
  GSslShutdown := TfnSslShutdown(Sym(hs, 'SSL_shutdown'));
  GSslGetError := TfnSslGetError(Sym(hs, 'SSL_get_error'));
  GBioNewSocket := TfnBioNewSocket(Sym(hc, 'BIO_new_socket'));
  GErrGetError := TfnErrGetError(Sym(hc, 'ERR_get_error'));
  GErrString := TfnErrString(Sym(hc, 'ERR_error_string_n'));

  p := Sym(hs, 'TLS_server_method');
  if p = nil then p := Sym(hs, 'SSLv23_server_method');
  GServerMethod := TfnMethod(p);
  p := Sym(hs, 'TLS_client_method');
  if p = nil then p := Sym(hs, 'SSLv23_client_method');
  GClientMethod := TfnMethod(p);

  p := Sym(hs, 'OPENSSL_init_ssl');
  GOpenSslInit := TfnOpenSslInit(p);

  if (not Assigned(GCtxNew)) or (not Assigned(GCtxFree)) or
     (not Assigned(GCtxUseCert)) or (not Assigned(GCtxUseKey)) or
     (not Assigned(GCtxCheckKey)) or (not Assigned(GCtxSetVerify)) or
     (not Assigned(GSslNew)) or (not Assigned(GSslFree)) or
     (not Assigned(GSslSetBio)) or (not Assigned(GSslAccept)) or
     (not Assigned(GSslConnect)) or (not Assigned(GSslRead)) or
     (not Assigned(GSslWrite)) or (not Assigned(GSslShutdown)) or
     (not Assigned(GSslGetError)) or (not Assigned(GBioNewSocket)) or
     (not Assigned(GErrGetError)) or (not Assigned(GErrString)) or
     (not Assigned(GServerMethod)) or (not Assigned(GClientMethod)) then
  begin
    AErr := ASslName + ': gerekli OpenSSL sembolleri eksik';
    UnloadLibrary(hs);
    UnloadLibrary(hc);
    Exit;
  end;

  if Assigned(GOpenSslInit) then
    GOpenSslInit(0, nil)
  else
  begin
    p := Sym(hs, 'SSL_library_init');
    if p <> nil then TfnInt(p)();
    p := Sym(hs, 'SSL_load_error_strings');
    if p <> nil then TfnVoid(p)();
  end;

  Result := True;
end;

function InitLibs: Boolean;
var
  err, envSsl, envCrypto: string;
begin
  if GInitDone then Exit(GInitOk);
  GLock.Enter;
  try
    if GInitDone then Exit(GInitOk);
    GInitDone := True;
    GInitOk := False;
    envSsl := SysUtils.GetEnvironmentVariable('VDB_SSL_DLL');
    envCrypto := SysUtils.GetEnvironmentVariable('VDB_CRYPTO_DLL');
    if (envSsl <> '') and (envCrypto <> '') then
      if LoadPair(envSsl, envCrypto, err) then
      begin
        GInitOk := True;
        Exit(True);
      end;
    if LoadPair('libssl-3.dll', 'libcrypto-3.dll', err) then
    begin
      GInitOk := True;
      Exit(True);
    end;
    if LoadPair('libssl-1_1.dll', 'libcrypto-1_1.dll', err) then
    begin
      GInitOk := True;
      Exit(True);
    end;
    if LoadPair('ssleay32.dll', 'libeay32.dll', err) then
    begin
      GInitOk := True;
      Exit(True);
    end;
    { SKILL23: platforma uygun adaylar. Eskiden Windows'ta da .so/.dylib
      adlari deneniyor ve son hata macOS adini gosteriyordu. }
    {$IFDEF UNIX}
    if LoadPair('libssl.so.3', 'libcrypto.so.3', err) then
    begin
      GInitOk := True;
      Exit(True);
    end;
    if LoadPair('libssl.so.1.1', 'libcrypto.so.1.1', err) then
    begin
      GInitOk := True;
      Exit(True);
    end;
    if LoadPair('libssl.so', 'libcrypto.so', err) then
    begin
      GInitOk := True;
      Exit(True);
    end;
    {$IFDEF DARWIN}
    if LoadPair('libssl.3.dylib', 'libcrypto.3.dylib', err) then
    begin
      GInitOk := True;
      Exit(True);
    end;
    {$ENDIF}
    {$ENDIF}
    GInitErr := err;
    Result := False;
  finally
    GLock.Leave;
  end;
end;

function VDbTlsAvailable: Boolean;
begin
  Result := InitLibs;
end;

function VDbTlsLastError: string;
begin
  if InitLibs then Result := '' else Result := GInitErr;
end;

{ ---------------------------------------------------------------- baglam }

constructor TVdbTlsContext.CreateServer(const ACertFile, AKeyFile: string);
var
  method: Pointer;
  cert, key: AnsiString;

  procedure FailCtx(const AMsg: string);
  begin
    if FCtx <> nil then
    begin
      GCtxFree(FCtx);
      FCtx := nil;
    end;
    raise EVdbTlsError.Create(AMsg);
  end;

begin
  inherited Create;
  FCtx := nil;
  FIsClient := False;
  if not InitLibs then
    FailCtx('OpenSSL yuklenemedi: ' + GInitErr);
  method := GServerMethod();
  if method = nil then
    FailCtx('OpenSSL sunucu metodu yok');
  FCtx := GCtxNew(method);
  if FCtx = nil then
    FailCtx('SSL_CTX_new basarisiz: ' + LastOpenSslError);
  { Guvenli varsayilan: SSLv2/SSLv3 hicbir zaman acilmaz (downgrade yok). }
  if Assigned(GCtxSetOptions) then
    GCtxSetOptions(FCtx, SSL_OP_NO_SSLv2 or SSL_OP_NO_SSLv3);
  cert := AnsiString(ACertFile);
  key := AnsiString(AKeyFile);
  if GCtxUseCert(FCtx, PAnsiChar(cert), SSL_FILETYPE_PEM) <> 1 then
    FailCtx('sertifika yuklenemedi (' + ACertFile + '): ' + LastOpenSslError);
  if GCtxUseKey(FCtx, PAnsiChar(key), SSL_FILETYPE_PEM) <> 1 then
    FailCtx('ozel anahtar yuklenemedi (' + AKeyFile + '): ' + LastOpenSslError);
  if GCtxCheckKey(FCtx) <> 1 then
    FailCtx('sertifika/anahtar uyusmuyor: ' + LastOpenSslError);
end;

constructor TVdbTlsContext.CreateClient(const ACaFile, AHostName: string);
var
  method: Pointer;
  ca: AnsiString;

  procedure FailCtx(const AMsg: string);
  begin
    if FCtx <> nil then
    begin
      GCtxFree(FCtx);
      FCtx := nil;
    end;
    raise EVdbTlsError.Create(AMsg);
  end;

begin
  inherited Create;
  FCtx := nil;
  FIsClient := True;
  FHostName := AHostName;
  FVerifyPeer := True;
  if Trim(ACaFile) = '' then
    FailCtx('TLS istemci: CA dosyasi zorunlu (dogrulamasiz baglanti yok)');
  if not InitLibs then
    FailCtx('OpenSSL yuklenemedi: ' + GInitErr);
  { Dogrulama kapatilamaz: gerekli semboller yoksa baglanti kurulmaz. }
  if (not Assigned(GCtxLoadVerify)) or (not Assigned(GSslGetVerifyResult)) then
    FailCtx('OpenSSL: sertifika dogrulama sembolleri yok (' + ACaFile + ')');
  if (AHostName <> '') and
     ((not Assigned(GSslGetPeerCert)) or (not Assigned(GX509CheckHost)) or
      (not Assigned(GX509Free))) then
    FailCtx('OpenSSL: sunucu adi dogrulama sembolleri yok');
  method := GClientMethod();
  if method = nil then
    FailCtx('OpenSSL istemci metodu yok');
  FCtx := GCtxNew(method);
  if FCtx = nil then
    FailCtx('SSL_CTX_new basarisiz: ' + LastOpenSslError);
  if Assigned(GCtxSetOptions) then
    GCtxSetOptions(FCtx, SSL_OP_NO_SSLv2 or SSL_OP_NO_SSLv3);
  ca := AnsiString(ACaFile);
  if GCtxLoadVerify(FCtx, PAnsiChar(ca), nil) <> 1 then
    FailCtx('CA dosyasi yuklenemedi (' + ACaFile + '): ' + LastOpenSslError);
  GCtxSetVerify(FCtx, SSL_VERIFY_PEER, nil);
end;

destructor TVdbTlsContext.Destroy;
begin
  if (FCtx <> nil) and Assigned(GCtxFree) then
    GCtxFree(FCtx);
  FCtx := nil;
  inherited Destroy;
end;

{ SKILL10: tek bir OpenSSL cagrisi icin soket zaman asimini, kalan toplam
  sureyle sinirla. Boylece TLS el sikismasi/SSL_read/SSL_write mutlak son
  tarihi asamaz. ASonTick = 0 ise eski davranis (dokunulmaz). }
procedure TlsSliceTimeouts(ASock: TVdbSocket; ASonTick: QWord;
  AForceSlice: Boolean = False);
var
  kalan: Int64;
  dilim: Integer;
begin
  if ASock = VDB_SOCK_INVALID then Exit;
  if ASonTick = 0 then
  begin
    { SKILL23: iptal bayragi izlenecekse son tarih olmasa da kisa dilim. }
    if AForceSlice then
      VdbSockSetTimeouts(ASock, VDB_TLS_SLICE_MS, VDB_TLS_SLICE_MS);
    Exit;
  end;
  kalan := Int64(ASonTick) - Int64(GetTickCount64);
  if kalan <= 0 then Exit;
  if kalan > VDB_TLS_SLICE_MS then dilim := VDB_TLS_SLICE_MS
  else dilim := Integer(kalan);
  VdbSockSetTimeouts(ASock, dilim, dilim);
end;

function TVdbTlsContext.Accept(ASock: TVdbSocket;
  out ASession: TVdbTlsSession; out AErr: string; ASonTick: QWord;
  AWake: Pointer): Boolean;
var
  ssl, bio: Pointer;
  r, e: Integer;

  function FailCtx(const AMsg: string): Boolean;
  begin
    if ssl <> nil then GSslFree(ssl);
    ssl := nil;
    AErr := AMsg;
    Result := False;
  end;

begin
  Result := False;
  ASession := nil;
  AErr := '';
  if FCtx = nil then Exit(FailCtx('TLS baglami yok'));
  ssl := GSslNew(FCtx);
  if ssl = nil then Exit(FailCtx('SSL_new basarisiz: ' + LastOpenSslError));
  bio := GBioNewSocket(Integer(ASock), 0);
  if bio = nil then Exit(FailCtx('BIO_new_socket basarisiz: ' + LastOpenSslError));
  GSslSetBio(ssl, bio, bio);
  while True do
  begin
    { SKILL23: sunucu kapanişi (Stop/Wake) el sikismasi boyunca da gorulur;
      eskiden SSL_accept 30 s son tarihe kadar yeniden deneniyordu (NL15
      gercek OpenSSL ile 29828 ms olculdu). }
    if (AWake <> nil) and (PInteger(AWake)^ <> 0) then
      Exit(FailCtx('TLS el sikismasi iptal edildi'));
    { SKILL10: el sikismasi mutlak son tarihe uyar; tek bir SSL_accept
      kisaltilmis soket zaman asimindan fazla bloklayamaz. }
    if (ASonTick <> 0) and (GetTickCount64 >= ASonTick) then
      Exit(FailCtx('TLS el sikismasi zaman asimi'));
    TlsSliceTimeouts(ASock, ASonTick, AWake <> nil);
    r := GSslAccept(ssl);
    if r = 1 then Break;
    e := GSslGetError(ssl, r);
    if (e <> SSL_ERROR_WANT_READ) and (e <> SSL_ERROR_WANT_WRITE) then
    begin
      { Kisaltilmis zaman asimi SSL_ERROR_SYSCALL olarak donebilir; son
        tarih gelmediyse (veya iptal izleniyorsa) tekrar denenir. }
      if (e = SSL_ERROR_SYSCALL) and
         (((ASonTick <> 0) and (GetTickCount64 < ASonTick)) or
          ((ASonTick = 0) and (AWake <> nil))) then Continue;
      Exit(FailCtx('TLS el sikismasi basarisiz (SSL hata ' + IntToStr(e) + '): ' +
        LastOpenSslError));
    end;
  end;
  ASession := TVdbTlsSession.Create(ssl, ASock);
  Result := True;
end;

function TVdbTlsContext.Connect(ASock: TVdbSocket;
  out ASession: TVdbTlsSession; out AErr: string; ASonTick: QWord): Boolean;
var
  ssl, bio, cert: Pointer;
  r, e, vr: Integer;
  h: AnsiString;
  hostOk: Boolean;

  function FailCtx(const AMsg: string): Boolean;
  begin
    if ssl <> nil then GSslFree(ssl);
    ssl := nil;
    AErr := AMsg;
    Result := False;
  end;

begin
  Result := False;
  ASession := nil;
  AErr := '';
  if FCtx = nil then Exit(FailCtx('TLS baglami yok'));
  ssl := GSslNew(FCtx);
  if ssl = nil then Exit(FailCtx('SSL_new basarisiz: ' + LastOpenSslError));
  bio := GBioNewSocket(Integer(ASock), 0);
  if bio = nil then Exit(FailCtx('BIO_new_socket basarisiz: ' + LastOpenSslError));
  GSslSetBio(ssl, bio, bio);
  while True do
  begin
    { SKILL10: istemci el sikismasi da mutlak son tarihe uyar. }
    if (ASonTick <> 0) and (GetTickCount64 >= ASonTick) then
      Exit(FailCtx('TLS istemci el sikismasi zaman asimi'));
    TlsSliceTimeouts(ASock, ASonTick);
    r := GSslConnect(ssl);
    if r = 1 then Break;
    e := GSslGetError(ssl, r);
    if (e <> SSL_ERROR_WANT_READ) and (e <> SSL_ERROR_WANT_WRITE) then
    begin
      if (e = SSL_ERROR_SYSCALL) and (ASonTick <> 0) and
         (GetTickCount64 < ASonTick) then Continue;
      Exit(FailCtx('TLS istemci el sikismasi basarisiz (SSL hata ' +
        IntToStr(e) + '): ' + LastOpenSslError));
    end;
  end;
  { El sikismasi bitti: sertifika zinciri ve (verildiyse) sunucu adi dogrulanir.
    Basarisizlikta oturum acilmaz; dogrulamasiz devam yolu yoktur. }
  if FVerifyPeer then
  begin
    vr := GSslGetVerifyResult(ssl);
    if vr <> X509_V_OK then
      Exit(FailCtx('TLS sertifika dogrulamasi basarisiz (X509 hata ' +
        IntToStr(vr) + ')'));
    if FHostName <> '' then
    begin
      cert := GSslGetPeerCert(ssl);
      if cert = nil then
        Exit(FailCtx('TLS: sunucu sertifikasi alinamadi'));
      h := AnsiString(FHostName);
      hostOk := GX509CheckHost(cert, PAnsiChar(h), Length(h), 0, nil) = 1;
      GX509Free(cert);
      if not hostOk then
        Exit(FailCtx('TLS sunucu adi uyusmuyor: ' + FHostName));
    end;
  end;
  ASession := TVdbTlsSession.Create(ssl, ASock);
  Result := True;
end;

{ ---------------------------------------------------------------- oturum }

constructor TVdbTlsSession.Create(ASSL: Pointer; ASock: TVdbSocket);
begin
  inherited Create;
  FSSL := ASSL;
  FSock := ASock;
end;

destructor TVdbTlsSession.Destroy;
begin
  if FSSL <> nil then
  begin
    if Assigned(GSslShutdown) then GSslShutdown(FSSL);
    GSslFree(FSSL);
  end;
  FSSL := nil;
  inherited Destroy;
end;

function TVdbTlsSession.Read(ABuf: Pointer; ALen: Integer; ASonTick: QWord): Integer;
var
  r, e: Integer;
begin
  if (FSSL = nil) or (ALen <= 0) then Exit(0);
  while True do
  begin
    { SKILL10: MUTLAK son tarih. Eski kod yalnizca WANT_READ/WANT_WRITE
      dongusunde bekliyordu ve tek bir SSL_read soketin tam zaman asimi
      (varsayilan 30 s) kadar bloklayabiliyordu. }
    if (ASonTick <> 0) and (GetTickCount64 >= ASonTick) then Exit(-2);
    TlsSliceTimeouts(FSock, ASonTick);
    r := GSslRead(FSSL, ABuf, ALen);
    if r > 0 then Exit(r);
    e := GSslGetError(FSSL, r);
    if (e = SSL_ERROR_WANT_READ) or (e = SSL_ERROR_WANT_WRITE) then
      Continue;
    if (e = SSL_ERROR_SYSCALL) and (ASonTick <> 0) and
       (GetTickCount64 < ASonTick) then
      Continue;   // kisaltilmis zaman asimi: son tarih gelmedi, tekrar dene
    if e = SSL_ERROR_ZERO_RETURN then Exit(0);
    Exit(-1);
  end;
end;

function TVdbTlsSession.Write(ABuf: Pointer; ALen: Integer; ASonTick: QWord): Integer;
var
  r, e: Integer;
begin
  if (FSSL = nil) or (ALen <= 0) then Exit(0);
  while True do
  begin
    if (ASonTick <> 0) and (GetTickCount64 >= ASonTick) then Exit(-2);
    TlsSliceTimeouts(FSock, ASonTick);
    r := GSslWrite(FSSL, ABuf, ALen);
    if r > 0 then Exit(r);
    e := GSslGetError(FSSL, r);
    if (e = SSL_ERROR_WANT_READ) or (e = SSL_ERROR_WANT_WRITE) then
      Continue;
    if (e = SSL_ERROR_SYSCALL) and (ASonTick <> 0) and
       (GetTickCount64 < ASonTick) then
      Continue;
    Exit(-1);
  end;
end;

procedure TVdbTlsSession.Shutdown;
begin
  if FSSL <> nil then GSslShutdown(FSSL);
end;

initialization
  GLock := SyncObjs.TCriticalSection.Create;
  { Karsi taraf el sikismasi sirasinda baglantiyi keserse OpenSSL'in
    yazma yolu SIGPIPE uretir ve sureci oldurur (Windows'ta yok). TLS
    kullanilan bir sunucu/istemcide bu bir hata yolu degil, normal
    senaryodur; sinyali surec duzeyinde yok sayiyoruz. }
  {$IFDEF UNIX}
  fpSignal(SIGPIPE, TsignalHandler(SIG_IGN));
  {$ENDIF}

finalization
  GLock.Free;

end.
