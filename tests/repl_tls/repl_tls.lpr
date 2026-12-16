program repl_tls;
{ SKILL23 §3: TCP replikasyonunda TLS kalici kapisi.

  Kanitlanan sozlesme:
    - TLS zorunlu yapilandirmada sertifika/anahtar veya istemci CA'si
      eksikse hem gonderici hem alici fail-closed reddedilir.
    - TLS zorunlu sunucuya TLS'siz (ham TCP) istemci kabul edilmez;
      akis baslamaz.
    - Yanlis CA ile istemci reddedilir; akis uygulanmaz.
    - Sunucu adi uyusmayan istemci reddedilir; akis uygulanmaz.
    - Dogru CA + dogru ad + gercek TLS ile primary -> standby WAL akisi
      uygulanir ve veri kopyalanir.

  Fikstur: tests/tls_fixtures/*.crt. OpenSSL yoksa kapi 77 ile ATLANDI
  der (basarisiz sayilmaz, PASS de sayilmaz). }

{$mode delphi}{$H+}

uses
  {$IFDEF UNIX}cthreads,{$ENDIF}
  SysUtils, Classes, VDbBackendApi, VDbBackendV3, VDbFactory, VDbTable,
  VDbSql, VDbCore, VDbNet, VDbReplication, VDbTls;

const
  RT_SLOT = 'tlsslot';
  RT_SECRET = 'repl-tls-test-sirri-32-bayttan-uzun';

var
  GPass, GFail: Integer;

procedure Chk(const AName: string; AOk: Boolean; const ADetail: string);
begin
  if AOk then
  begin
    Inc(GPass);
    WriteLn('PASS ', AName, ' ', ADetail);
  end
  else
  begin
    Inc(GFail);
    WriteLn('FAIL ', AName, ' ', ADetail);
  end;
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

function FixtureDir: string;
var
  cand: array[0..4] of string;
  i: Integer;
  base: string;
begin
  Result := SysUtils.GetEnvironmentVariable('VDB_TLS_FIXTURES');
  if (Result <> '') and FileExists(IncludeTrailingPathDelimiter(Result) + 'ca.crt') then
  begin
    Result := IncludeTrailingPathDelimiter(Result);
    Exit;
  end;
  base := ExtractFilePath(ExpandFileName(ParamStr(0)));
  cand[0] := base + 'tls_fixtures' + PathDelim;
  cand[1] := base + '..' + PathDelim + 'tls_fixtures' + PathDelim;
  cand[2] := base + '..' + PathDelim + '..' + PathDelim + 'tests' + PathDelim +
    'tls_fixtures' + PathDelim;
  cand[3] := base + '..' + PathDelim + '..' + PathDelim + '..' + PathDelim +
    'tests' + PathDelim + 'tls_fixtures' + PathDelim;
  cand[4] := base + '..' + PathDelim + '..' + PathDelim + '..' + PathDelim +
    '..' + PathDelim + 'tests' + PathDelim + 'tls_fixtures' + PathDelim;
  for i := 0 to 4 do
    if FileExists(ExpandFileName(cand[i] + 'ca.crt')) then
    begin
      Result := ExpandFileName(cand[i]);
      Exit;
    end;
  Result := '';
end;

function ExecOk(ASq: TVSql; const ASql: string; out AErr: string): Boolean;
var
  r: TSqlResult;
begin
  AErr := '';
  try
    r := ASq.Exec(ASql);
    Result := True;
  except
    on E: Exception do
    begin
      AErr := E.ClassName + ': ' + E.Message;
      Result := False;
    end;
  end;
end;

function PickPort: Word;
var
  i: Integer;
  l: TVdbSocket;
begin
  Result := 0;
  for i := 0 to 40 do
  begin
    l := VdbTcpListen('127.0.0.1', Word(47600 + i));
    if l <> VDB_SOCK_INVALID then
    begin
      VdbSockClose(l);
      Result := Word(47600 + i);
      Exit;
    end;
  end;
end;

type
  TReplEnv = record
    Dir, ArchDir: string;
    Db: TVDb;
    Tb: TVTableDb;
    Sq: TVSql;
  end;

procedure OpenReplEnv(var E: TReplEnv; const ADir: string);
begin
  E.Dir := ADir;
  E.ArchDir := IncludeTrailingPathDelimiter(ADir) + 'arch';
  WipeDir(E.Dir);
  E.Db := TVDb.Create;
  E.Db.Open(E.Dir);
  E.Tb := TVTableDb.Create(E.Db);
  E.Sq := TVSql.Create(E.Tb);
end;

procedure CloseReplEnv(var E: TReplEnv);
begin
  if E.Sq <> nil then FreeAndNil(E.Sq);
  if E.Tb <> nil then FreeAndNil(E.Tb);
  if E.Db <> nil then FreeAndNil(E.Db);
end;

{ Ham TCP istemci: TLS'siz v2 el sikismasi baytlarini gonderir.
  Sunucu TLS zorunluyken bu baglanti reddedilmeli; yanit/akis gelmemeli. }
function RawPlaintextRejected(APort: Word; out ADetail: string): Boolean;
var
  s: TVdbSocket;
  m: array[0..3] of Byte;
  b: Byte;
  st: Cardinal;
  gotStatus: Boolean;
begin
  Result := False;
  ADetail := '';
  s := VdbTcpConnect('127.0.0.1', APort);
  if s = VDB_SOCK_INVALID then
  begin
    ADetail := 'TCP baglantisi kurulamadi';
    Exit;
  end;
  try
    VdbSockSetTimeouts(s, 4000, 4000);
    m[0] := $56; m[1] := $44; m[2] := $42; m[3] := $52; // VDBR
    VdbSendAll(s, m, 4);
    VdbSendU32(s, 2);
    VdbSendStr(s, RT_SLOT);
    { Ham veri TLS kaydi degil: sunucu el sikismasini reddedip kapatmali.
      Yanit gelirse bile NETR_STATUS_OK olmamali ve akis bayti gelmemeli. }
    gotStatus := VdbRecvU32(s, st);
    if gotStatus and (st = 0) then
    begin
      ADetail := 'TLSsiz istemci status OK aldi';
      Exit;
    end;
    if VdbRecvU8(s, b) then
    begin
      ADetail := Format('TLSsiz istemciye akis bayti geldi (tur=%d)', [b]);
      Exit;
    end;
    ADetail := 'baglanti reddedildi / kapandi';
    Result := True;
  finally
    VdbSockClose(s);
  end;
end;

{ Alici baslat ve LastError dolana kadar bekle; uygulanan segment 0 kalmali. }
procedure RunNegativeReceiver(const ACa, AHost, AName: string; APort: Word;
  const ADir: string);
var
  env: TReplEnv;
  err, le: string;
  started, ok: Boolean;
  pt, applied: Integer;
begin
  OpenReplEnv(env, ADir);
  try
    SetReplicationTlsClient(ACa, AHost);
    err := '';
    started := StartTcpReceiver(env.Db, '127.0.0.1', APort, RT_SLOT, err);
    if not started then
    begin
      Chk(AName, False, 'alici baslamadi: ' + err);
      Exit;
    end;
    le := '';
    for pt := 1 to 120 do
    begin
      le := TcpLastError(env.Db);
      if le <> '' then Break;
      Sleep(50);
    end;
    applied := TcpRecvApplied(env.Db);
    ok := (le <> '') and (Pos('TLS', le) > 0) and (applied = 0);
    Chk(AName, ok, Format('hata=[%s] applied=%d', [le, applied]));
    StopTcpForDb(env.Db);
  finally
    CloseReplEnv(env);
  end;
end;

var
  fx, err, e2, le, leP, cntErr: string;
  port: Word;
  pdir, sdirBase: string;
  pdb, sdb: TVDb;
  ptb, stb: TVTableDb;
  psq, ssq: TVSql;
  startedP, startedS, ok: Boolean;
  pt, i, applied, cnt: Integer;
  detail: string;
  r: TSqlResult;

begin
  GPass := 0;
  GFail := 0;
  fx := FixtureDir;
  if fx = '' then
  begin
    WriteLn('FAIL fikstur dizini bulunamadi (tests/tls_fixtures)');
    Halt(1);
  end;
  WriteLn('fikstur: ', fx);
  if not VDbTlsAvailable then
  begin
    WriteLn('ATLANDI: OpenSSL yuklenemedi: ', VDbTlsLastError);
    Halt(77);
  end;
  WriteLn('OpenSSL: yuklendi');

  port := PickPort;
  if port = 0 then
  begin
    WriteLn('FAIL bos dinleme portu bulunamadi');
    Halt(1);
  end;

  pdir := IncludeTrailingPathDelimiter(GetCurrentDir) + 'repltls_p';
  WipeDir(pdir);
  pdb := nil; sdb := nil;
  ptb := nil; stb := nil;
  psq := nil; ssq := nil;
  startedP := False; startedS := False;

  try
    { Primary hazirla: WAL + arsiv + veri. }
    pdb := TVDb.Create;
    pdb.Open(pdir);
    pdb.SetArchiveDir(IncludeTrailingPathDelimiter(pdir) + 'arch');
    pdb.WALEnabled := True;
    ptb := TVTableDb.Create(pdb);
    psq := TVSql.Create(ptb);
    ok := ExecOk(psq, 'CREATE TABLE t (id INT PRIMARY KEY, v INT)', err);
    if not ok then
    begin
      Chk('rt_kurulum', False, err);
      Exit;
    end;
    for i := 1 to 5 do
      ok := ok and ExecOk(psq, Format(
        'INSERT INTO t (id, v) VALUES (%d, %d)', [i, i * 10]), err);
    Chk('rt_kurulum', ok, err);
    pdb.MaybeRotateWal(True);

    SetReplicationAuthSecret(RT_SLOT, RT_SECRET);

    { 1. Fail-closed: TLS zorunlu ama yapilandirma eksik. }
    SetReplicationRequireTls(True);
    SetReplicationTlsServer('', '');
    SetReplicationTlsClient('', '');
    err := '';
    ok := StartTcpSender(pdb, port, RT_SLOT, err);
    Chk('rt_fail_closed_sender', (not ok) and (Pos('TLS', err) > 0), err);

    sdirBase := IncludeTrailingPathDelimiter(GetCurrentDir) + 'repltls_s_neg';
    WipeDir(sdirBase);
    sdb := TVDb.Create;
    sdb.Open(sdirBase);
    err := '';
    ok := StartTcpReceiver(sdb, '127.0.0.1', port, RT_SLOT, err);
    Chk('rt_fail_closed_receiver', (not ok) and (Pos('TLS', err) > 0), err);
    FreeAndNil(sdb);

    { 2. Sunucu TLS ile baslat. }
    SetReplicationTlsServer(fx + 'server.crt', fx + 'server.key');
    err := '';
    startedP := StartTcpSender(pdb, port, RT_SLOT, err);
    Chk('rt_gonderici_basladi', startedP, err);
    if not startedP then Exit;

    { 3. Ham TCP (TLS'siz) istemci reddedilir. }
    ok := RawPlaintextRejected(port, detail);
    Chk('rt_tlssiz_istemci_reddedildi', ok, detail);
    { Sunucu tarafi son hatayi kaydetmis olmali (TLS el sikismasi). }
    leP := '';
    for pt := 1 to 60 do
    begin
      leP := TcpLastError(pdb);
      if Pos('TLS', leP) > 0 then Break;
      Sleep(50);
    end;
    Chk('rt_tlssiz_istemci_sunucu_hatasi', Pos('TLS', leP) > 0, leP);

    { 4. Yanlis CA ile alici reddedilir. }
    RunNegativeReceiver(fx + 'wrong_ca.crt', 'localhost',
      'rt_yanlis_ca_reddedildi',
      port, IncludeTrailingPathDelimiter(GetCurrentDir) + 'repltls_s_ca');

    { 5. Sunucu adi uyusmayan alici reddedilir. }
    RunNegativeReceiver(fx + 'ca.crt', 'example.invalid',
      'rt_yanlis_ad_reddedildi',
      port, IncludeTrailingPathDelimiter(GetCurrentDir) + 'repltls_s_host');

    { 6. Pozitif: dogru CA + dogru ad + gercek TLS. }
    sdirBase := IncludeTrailingPathDelimiter(GetCurrentDir) + 'repltls_s_ok';
    WipeDir(sdirBase);
    sdb := TVDb.Create;
    sdb.Open(sdirBase);
    stb := TVTableDb.Create(sdb);
    ssq := TVSql.Create(stb);

    SetReplicationTlsClient(fx + 'ca.crt', 'localhost');
    err := '';
    startedS := StartTcpReceiver(sdb, '127.0.0.1', port, RT_SLOT, err);
    Chk('rt_alici_basladi', startedS, err);
    if not startedS then Exit;

    applied := 0;
    for pt := 1 to 200 do
    begin
      applied := TcpRecvApplied(sdb);
      if applied >= 1 then Break;
      Sleep(50);
    end;
    Chk('rt_tls_akis_uygulandi', applied >= 1, Format('applied=%d', [applied]));

    le := TcpLastError(sdb);
    leP := TcpLastError(pdb);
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

    if applied >= 1 then
    begin
      FreeAndNil(ssq);
      FreeAndNil(stb);
      stb := TVTableDb.Create(sdb);
      stb.Open(sdirBase);
      ssq := TVSql.Create(stb);
    end;

    cnt := -1;
    cntErr := '';
    if ssq <> nil then
      try
        r := ssq.Exec('SELECT COUNT(*) FROM t');
        if (Length(r.Rows) > 0) and (Length(r.Rows[0]) > 0) then
          cnt := StrToIntDef(Trim(r.Rows[0][0]), -1);
      except
        on E: Exception do
        begin
          cnt := -2;
          cntErr := E.ClassName + ': ' + E.Message;
        end;
      end;
    Chk('rt_veri_kopyalandi', cnt = 5,
      Format('standby satir=%d (beklenen 5) err=%s', [cnt, cntErr]));
    { Gonderici LastError'i son hatayi tutar; negatif testlerdeki red
      kayitlari bilerek oradadir. Alici tarafinda hata olmamasi ve akisin
      uygulanmasi basarili TLS oturumunun kanitidir. }
    Chk('rt_alici_hata_yok', le = '', Format('alici=[%s]', [le]));
  finally
    if sdb <> nil then StopTcpForDb(sdb);
    if pdb <> nil then StopTcpForDb(pdb);
    if ssq <> nil then FreeAndNil(ssq);
    if stb <> nil then FreeAndNil(stb);
    if sdb <> nil then FreeAndNil(sdb);
    if psq <> nil then FreeAndNil(psq);
    if ptb <> nil then FreeAndNil(ptb);
    if pdb <> nil then FreeAndNil(pdb);
  end;

  WriteLn('SONUC: ', GPass, ' PASS, ', GFail, ' FAIL');
  if GFail > 0 then Halt(1);
end.
