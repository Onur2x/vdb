program repl_security;
{ R-01 KAPISI - REPLIKASYON KIMLIK DOGRULAMASI.

  Amac: TCP replikasyon gondericisinden WAL akisi almak icin istemcinin
  KANITLANMIS bir sir sunmasi gerektigini kanitlamak. Bugun protokol
  v1'dir ve tek yetkilendirme "slot adini bilmek"tir.

  Negatif kontrol once: bu dosya, duzeltme YOKKEN KIRMIZI olmalidir.
  Kirmizi olmasi, acigin gercekten var oldugunun kanitidir.

  Kontroller:
    sec1_sir_kanitlanmadan_reddedildi
        Yalniz MAGIC + proto + slot adi gonderilir (sir YOK).
        Yanit NETR_STATUS_OK OLMAMALI.
    sec4_akis_baslamadi
        Reddedilen istemciye HICBIR akis mesaji (segment/heartbeat)
        gelmemeli; baglanti kapanmali.
    sec5_dinleme_loopback
        Varsayilan dinleme yalniz loopback olmali: makinenin loopback
        DISI adresine baglanti reddedilmeli, 127.0.0.1'e kabul edilmeli.

  Sir ile basarili el sikismasi (sec2/sec3) REPL_AUTH tanimliyken
  derlenir; tanimsizken NOT-RUN olarak raporlanir, PASS sayilmaz.

  Sleep ile yaris cozulmez: baglanti kurma denemesi disinda bekleme
  yoktur; sunucunun dinlemeye baslamasi StartTcpSender tarafindan
  zaten beklenir. }

{$mode delphi}{$H+}
{$IFDEF UNIX}{$DEFINE USE_CTHREADS}{$ENDIF}

uses
  {$IFDEF UNIX}cthreads,{$ENDIF}
  SysUtils, Classes,
  {$IFDEF WINDOWS}WinSock,{$ENDIF}
  VDbBackendApi, VDbBackendV3, VDbFactory, VDbTable, VDbSql, VDbCore,
  VDbNet, VDbReplication, VDbCryptoCore;

const
  SEC_SLOT = 'secslot';
  SEC_SECRET = 'bu-bir-test-sirridir-32-bayttan-uzun-olmali';
  NETR_MAGIC: array[0..3] of Byte = ($56, $44, $42, $52);
  NETR_PROTO_V1 = 1;
  NETR_PROTO_V2 = 2;
  NETR_STATUS_OK = 0;
  NETR_MSG_SEGMENT = 1;
  NETR_MSG_HEARTBEAT = 2;
  MSG_WAIT_MS = 2500;   { yalniz "akis basladi mi" siniri; esik degil }

var
  GPass, GFail, GNotRun: Integer;

procedure Chk(const AName: string; AOk: Boolean; const ADetail: string);
begin
  if AOk then
  begin
    Inc(GPass);
    WriteLn('PASS ', AName, ' - ', ADetail);
  end
  else
  begin
    Inc(GFail);
    WriteLn('FAIL ', AName, ' - ', ADetail);
  end;
  Flush(Output);
end;

procedure NotRun(const AName, AWhy: string);
begin
  Inc(GNotRun);
  WriteLn('NOTRUN ', AName, ' - ', AWhy);
  Flush(Output);
end;

procedure WipeDir(const ADir: string);
var
  sr: TSearchRec;
  d: string;
begin
  ForceDirectories(ADir);
  d := IncludeTrailingPathDelimiter(ADir);
  if FindFirst(d + '*', faAnyFile, sr) = 0 then
  begin
    repeat
      if (sr.Name <> '.') and (sr.Name <> '..') then
      begin
        if (sr.Attr and faDirectory) <> 0 then
          WipeDir(d + sr.Name)
        else
          SysUtils.DeleteFile(d + sr.Name);
      end;
    until FindNext(sr) <> 0;
    FindClose(sr);
  end;
end;

{ Sunucu dinlemeye baslamis olabilir; baglanti denemesi kisa araliklarla
  yinelenir. Basari Sleep'e bagli DEGILDIR: dinleme hazirsa ilk denemede
  kurulur. }
function ConnectRetry(APort: Word; ATries: Integer): TVdbSocket;
var
  i: Integer;
begin
  Result := VDB_SOCK_INVALID;
  for i := 1 to ATries do
  begin
    Result := VdbTcpConnect('127.0.0.1', APort);
    if Result <> VDB_SOCK_INVALID then Exit;
    Sleep(50);
  end;
end;

{ Makinenin loopback DISI ilk IPv4 adresi. Bulunamazsa bos doner.
  netdb uniti bu FPC kurulumunda yok; WinSock kullanilir. }
function FirstNonLoopbackIP: string;
{$IFDEF WINDOWS}
var
  hn: array[0..255] of Char;
  he: PHostEnt;
  pp: PPChar;
  ip: string;
begin
  Result := '';
  if gethostname(@hn[0], SizeOf(hn)) <> 0 then Exit;
  he := gethostbyname(@hn[0]);
  if he = nil then Exit;
  pp := he^.h_addr_list;
  while (pp <> nil) and (pp^ <> nil) do
  begin
    ip := StrPas(inet_ntoa(PInAddr(pp^)^));
    if (ip <> '') and (Copy(ip, 1, 4) <> '127.') and (ip <> '0.0.0.0') then
      Exit(ip);
    Inc(pp);
  end;
end;
{$ELSE}
begin
  { WinSock bu platformda yok; sec5_dinleme_loopback NOT-RUN olarak
    raporlanir (PASS sayilmaz). }
  Result := '';
end;
{$ENDIF}

var
  GDbDir, GArchDir, GDbFile: string;
  GDb: TVDb;
  GTb: TVTableDb;
  GSq: TVSql;
  GPort: Word;
  GStarted: Boolean;

function ExecOk(const ASql: string; out AErr: string): Boolean;
var
  r: TSqlResult;
begin
  AErr := '';
  try
    r := GSq.Exec(ASql);
    Result := True;
  except
    on E: Exception do
    begin
      AErr := E.ClassName + ': ' + E.Message;
      Result := False;
    end;
  end;
end;

function PadDir(const ADir: string): string;
begin
  { SQL dizgi sabitinde ters bolu kacis dizisi olarak yorumlanmasin. }
  Result := StringReplace(ADir, '\', '/', [rfReplaceAll]);
end;

procedure SetupDb;
begin
  WipeDir(GDbDir);
  WipeDir(GArchDir);
  GDbFile := IncludeTrailingPathDelimiter(GDbDir) + 'sec.odb';
  GDb := TVDb.Create;
  GDb.Open(GDbDir);
  GTb := TVTableDb.Create(GDb);
  GSq := TVSql.Create(GTb);
end;

procedure TeardownDb;
begin
  if GSq <> nil then FreeAndNil(GSq);
  if GTb <> nil then FreeAndNil(GTb);
  if GDb <> nil then FreeAndNil(GDb);
end;

{ El sikismasi: MAGIC + proto + slot adi. }
function DoHandshake(ASock: TVdbSocket; AProto: Cardinal;
  const ASlot: string): Boolean;
var
  m: array[0..3] of Byte;
  i: Integer;
begin
  Result := False;
  for i := 0 to 3 do
    m[i] := NETR_MAGIC[i];
  if not VdbSendAll(ASock, m, 4) then Exit;
  if not VdbSendU32(ASock, AProto) then Exit;
  if not VdbSendStr(ASock, ASlot) then Exit;
  Result := True;
end;

{ Yanit: 4 bayt magic + u32 proto + u32 status. Sunucu baglantiyi
  kapatirsa False doner (bu da bir RED'dir). }
function ReadStatus(ASock: TVdbSocket; out AStatus: Cardinal;
  out AClosed: Boolean): Boolean;
var
  m: array[0..3] of Byte;
  proto: Cardinal;
  i: Integer;
begin
  Result := False;
  AStatus := $FFFFFFFF;
  AClosed := False;
  if not VdbRecvAll(ASock, m, 4) then
  begin
    AClosed := True;
    Exit;
  end;
  for i := 0 to 3 do
    if m[i] <> NETR_MAGIC[i] then Exit;
  if not VdbRecvU32(ASock, proto) then
  begin
    AClosed := True;
    Exit;
  end;
  if not VdbRecvU32(ASock, AStatus) then
  begin
    AClosed := True;
    Exit;
  end;
  Result := True;
end;

procedure RunSec1;
var
  s: TVdbSocket;
  st: Cardinal;
  closed, got: Boolean;
  b: Byte;
begin
  WriteLn('BILGI sec1: sir YOK, yalniz MAGIC+proto1+slot gonderiliyor (saldiri)');
  s := ConnectRetry(GPort, 60);
  if s = VDB_SOCK_INVALID then
  begin
    Chk('sec1_sir_kanitlanmadan_reddedildi', False,
      'sunucuya baglanilamadi (dinleme yok?)');
    Exit;
  end;
  try
    VdbSockSetTimeouts(s, MSG_WAIT_MS, MSG_WAIT_MS);
    if not DoHandshake(s, NETR_PROTO_V1, SEC_SLOT) then
    begin
      Chk('sec1_sir_kanitlanmadan_reddedildi', False, 'el sikismasi gonderilemedi');
      Exit;
    end;
    if not ReadStatus(s, st, closed) then
    begin
      { Yanit gelmedi / baglanti kapandi: RED. Sir kanitlanmadi. }
      Chk('sec1_sir_kanitlanmadan_reddedildi', closed,
        'yanit yok, baglanti kapandi (RED)');
      { Akis da baslamamis olmali. }
      got := VdbRecvU8(s, b);
      Chk('sec4_akis_baslamadi', not got,
        'reddedilen istemciye akis bayti gelmedi');
      Exit;
    end;
    Chk('sec1_sir_kanitlanmadan_reddedildi', st <> NETR_STATUS_OK,
      Format('yanit status=%d (0=OK kabul edildi)', [st]));
    { Akis basladi mi? Reddedilen istemciye segment/heartbeat gelmemeli. }
    got := VdbRecvU8(s, b);
    if got then
      Chk('sec4_akis_baslamadi', False,
        Format('reddedilen istemciye akis mesaji geldi (tur=%d)', [b]))
    else
      Chk('sec4_akis_baslamadi', True, 'akis mesaji gelmedi / baglanti kapandi');
  finally
    VdbSockClose(s);
  end;
end;

procedure RunSec5;
var
  lan: string;
  s: TVdbSocket;
  loopOk: Boolean;
begin
  lan := FirstNonLoopbackIP;
  s := VdbTcpConnect('127.0.0.1', GPort);
  loopOk := s <> VDB_SOCK_INVALID;
  if loopOk then VdbSockClose(s);
  if lan = '' then
  begin
    NotRun('sec5_dinleme_loopback',
      'loopback disi IPv4 adres bulunamadi; yalniz loopback denendi');
    Chk('sec5_loopback_kabul', loopOk, '127.0.0.1 baglantisi kabul edildi');
    Exit;
  end;
  s := VdbTcpConnect(lan, GPort);
  if s <> VDB_SOCK_INVALID then
  begin
    VdbSockClose(s);
    Chk('sec5_dinleme_loopback', False,
      Format('loopback disi adres (%s) KABUL edildi: dinleme 0.0.0.0', [lan]));
  end
  else
    Chk('sec5_dinleme_loopback', loopOk,
      Format('loopback disi adres (%s) reddedildi, 127.0.0.1 kabul', [lan]));
end;

{$IFDEF REPL_AUTH}
{ Sir ile el sikismasi: MAGIC + proto2 + slot -> sunucu 32 bayt challenge
  -> istemci HMAC-SHA256(secret, challenge||slot) -> sunucu status. }
function DoHandshakeV2(ASock: TVdbSocket; const ASlot, ASecret: string;
  out AStatus: Cardinal; out ADetail: string): Boolean;
var
  m: array[0..3] of Byte;
  i: Integer;
  st: Cardinal;
  closed: Boolean;
  challenge: array[0..31] of Byte;
  data: TBytes;
  mac: TBytes;
begin
  Result := False;
  ADetail := '';
  AStatus := $FFFFFFFF;
  for i := 0 to 3 do
    m[i] := NETR_MAGIC[i];
  if not VdbSendAll(ASock, m, 4) then Exit;
  if not VdbSendU32(ASock, NETR_PROTO_V2) then Exit;
  if not VdbSendStr(ASock, ASlot) then Exit;
  if not VdbRecvAll(ASock, challenge, 32) then
  begin
    ADetail := 'challenge gelmedi (baglanti kapandi)';
    Exit;
  end;
  SetLength(data, 32 + Length(ASlot));
  Move(challenge[0], data[0], 32);
  for i := 1 to Length(ASlot) do
    data[31 + i] := Ord(ASlot[i]);
  mac := VDbHmacSha256(TBytes(ASecret), data);
  if not VdbSendAll(ASock, mac[0], Length(mac)) then Exit;
  if not ReadStatus(ASock, st, closed) then
  begin
    ADetail := 'durum yaniti gelmedi (baglanti kapandi)';
    AStatus := $FFFFFFFF;
    Exit(True);
  end;
  AStatus := st;
  Result := True;
end;

procedure RunSec2Sec3;
var
  s: TVdbSocket;
  st: Cardinal;
  ok: Boolean;
  detail: string;
begin
  { Yanlis sir -> RED. }
  s := ConnectRetry(GPort, 60);
  if s = VDB_SOCK_INVALID then
  begin
    Chk('sec2_yanlis_sir_reddedildi', False, 'baglanti kurulamadi');
    Chk('sec3_dogru_sir_kabul', False, 'baglanti kurulamadi');
    Exit;
  end;
  try
    VdbSockSetTimeouts(s, MSG_WAIT_MS, MSG_WAIT_MS);
    ok := DoHandshakeV2(s, SEC_SLOT, 'yanlis-sir-degeri', st, detail);
    Chk('sec2_yanlis_sir_reddedildi', ok and (st <> NETR_STATUS_OK),
      Format('status=%d detail=%s', [st, detail]));
  finally
    VdbSockClose(s);
  end;
  { Dogru sir -> KABUL. }
  s := ConnectRetry(GPort, 60);
  if s = VDB_SOCK_INVALID then
  begin
    Chk('sec3_dogru_sir_kabul', False, 'baglanti kurulamadi');
    Exit;
  end;
  try
    VdbSockSetTimeouts(s, MSG_WAIT_MS, MSG_WAIT_MS);
    ok := DoHandshakeV2(s, SEC_SLOT, SEC_SECRET, st, detail);
    Chk('sec3_dogru_sir_kabul', ok and (st = NETR_STATUS_OK),
      Format('status=%d detail=%s', [st, detail]));
  finally
    VdbSockClose(s);
  end;
end;
{$ENDIF}

{ sec6: v2 sirli tel protokoluyle GERCEK primary -> standby akisi.
  Amac: kimlik dogrulama eklenirken replikasyonun bozulmadigini
  kanitlamak. Iki kontrol: akis uygulandi + standby'de veri var. }
procedure RunSec6Functional;
var
  pdir, sdir, parch, err, e2: string;
  pdb, sdb: TVDb;
  ptb, stb: TVTableDb;
  psq, ssq: TVSql;
  ok, startedP, startedS: Boolean;
  pt, i, applied, cnt: Integer;
  cntErr: string;
  errS, errP: string;
  r: TSqlResult;
begin
  pdir := IncludeTrailingPathDelimiter(GDbDir) + 'p';
  sdir := IncludeTrailingPathDelimiter(GDbDir) + 's';
  parch := IncludeTrailingPathDelimiter(pdir) + 'arch';
  WipeDir(pdir);
  WipeDir(sdir);

  pdb := nil;
  sdb := nil;
  ptb := nil;
  stb := nil;
  psq := nil;
  ssq := nil;
  startedP := False;
  startedS := False;
  e2 := '';
  try
    pdb := TVDb.Create;
    pdb.Open(pdir);
    pdb.SetArchiveDir(parch);
    { Otomatik WAL varsayilan olarak KAPALIDIR (Open sifirlar). Arsive
      segment dusmesi icin once WAL'in dolmasi gerekir; WAL kapaliyken
      MaybeRotateWal arsivleyecek bir sey bulamaz ve gonderici yalniz
      heartbeat yollar. Bu bir test kurulumu adimidir, esik degildir. }
    pdb.WALEnabled := True;
    ptb := TVTableDb.Create(pdb);
    psq := TVSql.Create(ptb);
    ok := True;
    try
      psq.Exec('CREATE TABLE t2 (id INT PRIMARY KEY, v INT)');
      for i := 1 to 5 do
        psq.Exec(Format('INSERT INTO t2 (id, v) VALUES (%d, %d)', [i, i * 10]));
    except
      on E: Exception do
      begin
        ok := False;
        e2 := E.ClassName + ': ' + E.Message;
      end;
    end;
    Chk('sec6_primary_kurulum', ok, e2);

    sdb := TVDb.Create;
    sdb.Open(sdir);
    stb := TVTableDb.Create(sdb);
    ssq := TVSql.Create(stb);

    { WAL'i arsive tasi: gonderici arsivdeki segmentleri yollar. }
    pdb.MaybeRotateWal(True);

    SetReplicationAuthSecret('funcslot', 'fonksiyonel-test-sirri-32-bayt');
    err := '';
    startedP := StartTcpSender(pdb, Word(47321), 'funcslot', err);
    Chk('sec6_gonderici', startedP, err);
    if not startedP then Exit;

    err := '';
    startedS := StartTcpReceiver(sdb, '127.0.0.1', Word(47321), 'funcslot', err);
    Chk('sec6_alici', startedS, err);
    if not startedS then Exit;

    { Basari Sleep'e bagli degil: uygulanan segment sayisi artana kadar
      beklenir; ust sinir yalniz kilitlenmeyi engeller. }
    applied := 0;
    for pt := 1 to 200 do
    begin
      applied := TcpRecvApplied(sdb);
      if applied >= 1 then Break;
      Sleep(50);
    end;
    Chk('sec6_akis_uygulandi', applied >= 1, Format('applied=%d', [applied]));

    { Alici DB'yi "sahiplenir": akis aktifken SQL oturumu acilamaz
      ('motor aliciya aittir'). Gercek bir standby'da okuma icin once
      STANDBY durdurulur. Hata metinleri durdurmadan ONCE alinir. }
    errS := TcpLastError(sdb);
    errP := TcpLastError(pdb);
    if startedS then
    begin
      StopTcpForDb(sdb);
      startedS := False;
    end;
    if startedP then
    begin
      StopTcpForDb(pdb);
      startedP := False;
    end;

    { Standby oturumu segment UYGULANMADAN once acilmisti; tablo katalogu
      o anda bostu. Uygulanan segmenti gormek icin oturum yeniden
      acilir. Okuma yolu aynidir. }
    if applied >= 1 then
    begin
      FreeAndNil(ssq);
      FreeAndNil(stb);
      stb := TVTableDb.Create(sdb);
      stb.Open(sdir);
      ssq := TVSql.Create(stb);
    end;

    cnt := -1;
    cntErr := '';
    try
      r := ssq.Exec('SELECT COUNT(*) FROM t2');
      if (Length(r.Rows) > 0) and (Length(r.Rows[0]) > 0) then
        cnt := StrToIntDef(Trim(r.Rows[0][0]), -1);
    except
      on E: Exception do
      begin
        cnt := -2;
        cntErr := E.ClassName + ': ' + E.Message;
      end;
    end;
    Chk('sec6_veri_kopyalandi', cnt = 5,
      Format('standby satir=%d (beklenen 5) err=%s', [cnt, cntErr]));

    Chk('sec6_hata_yok',
      (errS = '') and (errP = ''),
      Format('alici=[%s] gonderici=[%s]', [errS, errP]));
  finally
    if startedS then StopTcpForDb(sdb);
    if startedP then StopTcpForDb(pdb);
    if ssq <> nil then FreeAndNil(ssq);
    if stb <> nil then FreeAndNil(stb);
    if sdb <> nil then FreeAndNil(sdb);
    if psq <> nil then FreeAndNil(psq);
    if ptb <> nil then FreeAndNil(ptb);
    if pdb <> nil then FreeAndNil(pdb);
  end;
end;

var
  err, archSql: string;
  portTries, pt: Integer;
  okStart, okSlot, noSecretOk: Boolean;
begin
  GPass := 0;
  GFail := 0;
  GNotRun := 0;
  GStarted := False;

  GDbDir := IncludeTrailingPathDelimiter(GetCurrentDir) + 'build' +
    PathDelim + 'replsec';
  GArchDir := IncludeTrailingPathDelimiter(GDbDir) + 'arch';

  WriteLn('BILGI R-01 kapisi: replikasyon kimlik dogrulamasi');
  SetupDb;
  try
    okStart := ExecOk('CREATE TABLE t (id INT PRIMARY KEY, v INT)', err);
    if not okStart then
    begin
      Chk('kurulum_tablo', False, err);
      Exit;
    end;
    okStart := ExecOk('INSERT INTO t (id, v) VALUES (1, 10)', err);
    okStart := okStart and ExecOk('INSERT INTO t (id, v) VALUES (2, 20)', err);
    Chk('kurulum_satirlar', okStart, err);

    archSql := 'ARCHIVE WAL SET DIR=''' + PadDir(GArchDir) + '''';
    okStart := ExecOk(archSql, err);
    if not okStart then
    begin
      { SQL yolu bu agacta arsiv ayarini desteklemiyorsa dogrudan cekirdek
        uzerinden ayarla; testin amaci arsiv degil, kimlik dogrulama. }
      try
        GDb.SetArchiveDir(GArchDir);
        okStart := GDb.GetArchiveDir <> '';
      except
        on E: Exception do
        begin
          err := E.ClassName + ': ' + E.Message;
          okStart := False;
        end;
      end;
    end;
    Chk('kurulum_arsiv', okStart, err);

    okSlot := ExecOk('CREATE REPLICATION SLOT ''' + SEC_SLOT + '''', err);
    Chk('kurulum_slot', okSlot, err);
    { Sir tanimlanmadan gonderici baslamamali (fail-closed). Sonra
      tanimlanip yeniden denenir; ikisi de kayda gecer. }
    err := '';
    noSecretOk := StartTcpSender(GDb, Word(47310), SEC_SLOT, err);
    Chk('kurulum_sirsiz_gonderici_reddedildi',
      (not noSecretOk) and (Pos('kimlik dogrulama', err) > 0),
      'err[' + IntToStr(Length(err)) + ']=' + err);
    try
      SetReplicationAuthSecret(SEC_SLOT, SEC_SECRET);
      Chk('kurulum_sir', GetReplicationAuthSecret(SEC_SLOT) = SEC_SECRET,
        'sir ayarlandi');
    except
      on E: Exception do
        Chk('kurulum_sir', False, E.ClassName + ': ' + E.Message);
    end;
    { Cok kisa sir reddedilmeli. }
    err := '';
    try
      SetReplicationAuthSecret('kisaslot', 'kisa');
      Chk('kurulum_kisa_sir_reddi', False, 'kisa sir kabul edildi');
    except
      on E: Exception do
        Chk('kurulum_kisa_sir_reddi', Pos('cok kisa', E.Message) > 0,
          E.Message);
    end;
    { Bos port bul. }
    GPort := 0;
    for pt := 47311 to 47319 do
    begin
      if StartTcpSender(GDb, Word(pt), SEC_SLOT, err) then
      begin
        GPort := Word(pt);
        GStarted := True;
        Break;
      end;
    end;
    Chk('kurulum_gonderici', GStarted,
      Format('port=%d err=%s', [GPort, err]));
    if not GStarted then
    begin
      WriteLn('SONUC: ', GPass, ' PASS, ', GFail, ' FAIL, ', GNotRun, ' NOTRUN');
      Exit;
    end;

    RunSec1;
    {$IFDEF REPL_AUTH}
    RunSec2Sec3;
    {$ELSE}
    NotRun('sec2_yanlis_sir_reddedildi', 'sir protokolu henuz yok (REPL_AUTH tanimsiz)');
    NotRun('sec3_dogru_sir_kabul', 'sir protokolu henuz yok (REPL_AUTH tanimsiz)');
    {$ENDIF}
    RunSec5;
    RunSec6Functional;
  finally
    if GStarted then
      StopTcpForDb(GDb);
    TeardownDb;
  end;

  WriteLn('SONUC: ', GPass, ' PASS, ', GFail, ' FAIL, ', GNotRun, ' NOTRUN');
  if GFail > 0 then
    Halt(1);
end.
