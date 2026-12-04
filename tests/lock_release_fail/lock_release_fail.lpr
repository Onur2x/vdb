program lock_release_fail;
{ R-41 KALICI REGRESYON KAPISI - "yazma penceresi kapaninca paylasimli
  kilit geri alinamazsa hata YUTULMAZ ve bekleme FBusyMs ile sinirlidir".

  OLCULEN GERCEK KUSUR: TVDbPageStore.ReleaseWrite / ReleaseDataWrite tam
  kilidi biraktiktan sonra, okuma kapsami hala acikken (FReadDepth > 0)
  paylasimli kilidi geri alir. Eski kod SABIT 5000 ms bekliyordu
  (FBusyMs'i yok sayiyordu) ve `VDbLockStream` False dondugunde HICBIR SEY
  yapmiyordu: istisna yok, FLockedShared/FLocked bayat. Sonuc: oturum
  kilitsiz okumaya devam ediyor, defter "kilit var" saniyor (kilit
  sessizce kayboluyor).

  BU KAPI NE YAPAR (yaris yok, deterministik):
    - Depo acilir, uzun islem rezervasyonu (AcquireWriteHold) ve okuma
      kapsami (AcquireRead) kurulur; ardindan yazma penceresi alinir
      (AcquireDataWrite veya AcquireWrite). Taze handle TAM kilidi ALAMAZ
      (gercekten EX tutuluyor).
    - `OnAfterWriteUnlock` test kancasi, tam kilit birakildigi anda ayni
      dosyaya TAZE handle ile TAM kilit alir. Boylece Release'in paylasimli
      kilidi geri alma denemesi deterministik olarak bloklanir (yaris yok).
    - Release cagrisi: FBusyMs=200 ms sonunda ISTISNA beklenir; gecen sure
      < 3000 ms olmali (eski kod 5000 ms bekliyordu); defter "kilit yok"
      kalmali; okuma kapsami (FReadDepth) korunmali.
    - Kanca kilidi birakir, taze handle TAM kilidi alabilmeli (sizan kilit
      yok); ReleaseRead / ReleaseWriteHold temiz kapanir. }

{$mode delphi}{$H+}
uses
  {$IFDEF UNIX}cthreads,{$ENDIF}
  {$IFDEF WINDOWS}Windows,{$ENDIF}
  SysUtils, Classes, VDbPageStore, VDbSync;

const
  BUSY_MS = 200;

type
  THook = class
    procedure GrabExclusive(Sender: TObject);
  end;

var
  GDir, GDb: string;
  GPass, GFail: Integer;
  { Test kancasinin tuttugu taze handle ve sonucu. }
  GHookStream: TFileStream = nil;
  GHookGot: Boolean = False;
  GHookCalls: Integer = 0;
  GHook: THook = nil;

procedure Chk(const AName: string; AOk: Boolean; const ADetail: string = '');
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
end;

procedure Wipe(const D: string);
var
  sr: TSearchRec;
  d2: string;
begin
  d2 := IncludeTrailingPathDelimiter(D);
  ForceDirectories(d2);
  if FindFirst(d2 + '*', faAnyFile, sr) = 0 then
  begin
    repeat
      if (sr.Name <> '.') and (sr.Name <> '..') then
        SysUtils.DeleteFile(d2 + sr.Name);
    until FindNext(sr) <> 0;
    FindClose(sr);
  end;
end;

{ Taze handle ile kilidi almayi dener; handle'i her zaman kapatir. }
function TryLock(const APath: string; AShared: Boolean;
  out AErr: string): Boolean;
var
  S: TFileStream;
begin
  Result := False;
  AErr := '';
  S := nil;
  try
    S := TFileStream.Create(APath, fmOpenReadWrite or fmShareDenyNone);
    Result := VDbLockStream(S, AShared);
  except
    on E: Exception do
      AErr := E.ClassName + ': ' + E.Message;
  end;
  if S <> nil then
  begin
    VDbUnlockStream(S);
    FreeAndNil(S);
  end;
end;

{ Release tam kilidi biraktigi ANDA cagrilir: ayni dosyaya taze handle ile
  TAM kilit alir. Release'in paylasimli kilit geri alma denemesi artik
  bloklanir; yaris penceresi yoktur. TNotifyEvent bir NESNE metodudur,
  bu yuzden kanca kucuk bir yardimci sinifta tutulur (bkz. THook). }
procedure THook.GrabExclusive(Sender: TObject);
begin
  Inc(GHookCalls);
  GHookGot := False;
  try
    GHookStream := TFileStream.Create(GDb, fmOpenReadWrite or fmShareDenyNone);
    GHookGot := VDbLockStream(GHookStream, False);
  except
    on E: Exception do
      GHookGot := False;
  end;
end;

procedure HookRelease;
begin
  if GHookStream <> nil then
  begin
    VDbUnlockStream(GHookStream);
    FreeAndNil(GHookStream);
  end;
end;

{ ADataWrite=True: AcquireDataWrite/ReleaseDataWrite yolu.
  ADataWrite=False: AcquireWrite/ReleaseWrite yolu. }
procedure RunScenario(ADataWrite: Boolean; const P: string);
var
  B: TVDbPageStore;
  ok, raised, sh, bookHeld: Boolean;
  msg, detail: string;
  t0: QWord;
  elapsed: QWord;
begin
  B := nil;
  detail := '';
  ok := False;
  try
    B := TVDbPageStore.Create(GDb);
    B.OpenEx(True, False, BUSY_MS);
    ok := True;
  except
    on E: Exception do
      detail := E.ClassName + ': ' + E.Message;
  end;
  Chk(P + '0 depo acildi', ok, detail);
  if not ok then Exit;

  { Uzun islem rezervasyonu + okuma kapsami. }
  ok := False;
  detail := '';
  try
    B.AcquireWriteHold;
    ok := True;
  except
    on E: Exception do
      detail := E.ClassName + ': ' + E.Message;
  end;
  Chk(P + '1 yazar rezervasyonu alindi', ok and (B.LockHoldDepth = 1),
    'hold=' + IntToStr(B.LockHoldDepth) + ' ' + detail);

  ok := False;
  detail := '';
  if B.LockHoldDepth = 1 then
  begin
    try
      B.AcquireRead;
      ok := True;
    except
      on E: Exception do
        detail := E.ClassName + ': ' + E.Message;
    end;
  end;
  Chk(P + '2 okuma kapsami acildi', ok and (B.DebugReadDepth = 1),
    'rd=' + IntToStr(B.DebugReadDepth) + ' ' + detail);

  { Yazma penceresi: taze handle TAM kilidi alamamali (gercekten EX var). }
  ok := False;
  detail := '';
  if B.DebugReadDepth = 1 then
  begin
    try
      if ADataWrite then
        B.AcquireDataWrite
      else
        B.AcquireWrite;
      ok := True;
    except
      on E: Exception do
        detail := E.ClassName + ': ' + E.Message;
    end;
  end;
  Chk(P + '3 yazma penceresi acildi', ok, detail);

  if ok then
  begin
    ok := TryLock(GDb, False, detail);
    Chk(P + '3b yazma penceresi varken taze handle tam kilidi ALAMADI',
      not ok, 'alindi=' + BoolToStr(ok, True) + ' ' + detail);
  end;

  { Kancayi kur ve Release'i cagir: paylasimli geri alma bloklanir. }
  raised := False;
  msg := '';
  elapsed := 0;
  if B.DebugReadDepth = 1 then
  begin
    GHookGot := False;
    GHookCalls := 0;
    B.OnAfterWriteUnlock := GHook.GrabExclusive;
    t0 := GetTickCount64;
    try
      if ADataWrite then
        B.ReleaseDataWrite
      else
        B.ReleaseWrite;
    except
      on E: EVdbPageStore do
      begin
        raised := True;
        msg := E.Message;
      end;
      on E: Exception do
      begin
        raised := True;
        msg := E.ClassName + ': ' + E.Message;
      end;
    end;
    elapsed := GetTickCount64 - t0;
    B.OnAfterWriteUnlock := nil;
    Chk(P + '4 kilit geri alinamayinca istisna atti', raised,
      'gecen=' + IntToStr(elapsed) + ' ms mesaj=[' + msg + ']');
    Chk(P + '5 bekleme FBusyMs ile sinirli (< 3000 ms; eski kod 5000)',
      elapsed < 3000, 'gecen=' + IntToStr(elapsed) + ' ms');
    Chk(P + '6 kanca gercekten tam kilidi aldi (blokaj kuruldu)',
      (GHookCalls = 1) and GHookGot,
      'cagri=' + IntToStr(GHookCalls) + ' alindi=' + BoolToStr(GHookGot, True));
    Chk(P + '7 mesaj "geri alinamadi" diyor',
      Pos('geri alinamadi', msg) > 0, 'mesaj=[' + msg + ']');
  end;

  if not raised then
  begin
    { Eski davranis: Release hata yutmus olabilir; bayraklari yine de
      raporla ki kirmizi kosumda ayrisma gorunsun. }
    Chk(P + '4 kilit geri alinamayinca istisna atti', False,
      'istisna YOK (eski davranis: hata yutuldu)');
  end;

  { R-51: fail-closed sonrasi okuma kapsami KAPATILIR (eskiden 1 kaliyordu,
    oturum kilitsiz okumaya devam ediyordu). Bu beklenti R-51 ile
    SIKILASTIRILDI; gevsetilmedi. }
  Chk(P + '8 okuma kapsami fail-closed kapatildi (R-51)', B.DebugReadDepth = 0,
    'rd=' + IntToStr(B.DebugReadDepth));

  sh := False;
  bookHeld := B.LockBookProbe(sh);
  Chk(P + '9 defter kilit iddia etmiyor', not bookHeld,
    'defter=' + BoolToStr(bookHeld, True) + ' paylasimli=' +
    BoolToStr(sh, True));

  { Kancanin tuttugu kilidi birak; simdi taze handle TAM kilidi alabilmeli. }
  HookRelease;
  ok := TryLock(GDb, False, detail);
  Chk(P + '10 sizan kilit yok: taze handle tam kilidi aldi', ok,
    ' ' + detail);

  ok := False;
  detail := '';
  try
    B.ReleaseRead;
    ok := B.DebugReadDepth = 0;
  except
    on E: Exception do
      detail := E.ClassName + ': ' + E.Message;
  end;
  Chk(P + '11 ReleaseRead sonrasi okuma derinligi 0', ok,
    'rd=' + IntToStr(B.DebugReadDepth) + ' ' + detail);

  ok := False;
  detail := '';
  try
    B.ReleaseWriteHold;
    ok := B.LockHoldDepth = 0;
  except
    on E: Exception do
      detail := E.ClassName + ': ' + E.Message;
  end;
  Chk(P + '12 ReleaseWriteHold sonrasi rezervasyon 0', ok,
    'hold=' + IntToStr(B.LockHoldDepth) + ' ' + detail);

  ok := False;
  detail := '';
  try
    B.Close;
    ok := True;
  except
    on E: Exception do
      detail := E.ClassName + ': ' + E.Message;
  end;
  FreeAndNil(B);
  Chk(P + '13 depo kapandi', ok, detail);
end;

begin
  GPass := 0;
  GFail := 0;
  GDir := IncludeTrailingPathDelimiter(ExtractFilePath(ParamStr(0)) + 'tmp');
  Wipe(GDir);
  GDb := GDir + 'gate.odb';
  GHook := THook.Create;

  RunScenario(True, 'LD');
  RunScenario(False, 'LW');

  HookRelease;
  FreeAndNil(GHook);

  WriteLn;
  WriteLn('SONUC: ', GPass, ' PASS, ', GFail, ' FAIL');
  Flush(Output);
  if GFail > 0 then
    Halt(1);
end.
