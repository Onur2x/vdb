program read_depth_restore;
{ R-51 KALICI REGRESYON KAPISI - "paylasimli kilit geri alinamazsa
  FReadDepth pozitif kaliyordu".

  OLCULEN GERCEK KUSUR: yazma penceresi kapanirken (ReleaseWrite /
  ReleaseDataWrite / EndIoWrite) tam kilit birakildiktan sonra oturum
  paylasimli kilide doner. `FLockedShared := TakeSharedLock` sonucu
  DENETLENMIYORDU: kilit alinamazsa ne OS kilidi ne de defter sahipligi
  vardi, ama FReadDepth pozitif kaliyordu. Sonraki AcquireRead
  `FReadDepth > 0` hizli yolundan yalniz sayaci artirip cikiyor ve oturum
  KILITSIZ okumaya devam ediyordu (POSIX'te torn sayfa, sessiz veri
  bozulmasi).

  DUZELTME (R-51): kilit geri alinamazsa okuma kapsami KAPATILIR
  (FReadDepth := 0) ve acik `veritabani mesgul` hatasi verilir; boylece
  "FReadDepth > 0 ama kilit yok" durumu olusamaz.

  BU KAPI NE YAPAR (yaris yok, deterministik):
    A  AcquireDataWrite yolu: ReleaseDataWrite istisna atar, FReadDepth 0.
    B  AcquireWrite yolu: ReleaseWrite istisna atar, FReadDepth 0.
    C  Kanca birakilinca taze handle TAM kilidi alir (sizan kilit yok) ve
       kapanmis kapsamda ReleaseRead zararsizdir.
    D  Kapsam kapandiktan sonra AcquireRead yeniden GERCEK kilit alir.
    E  Yanlis pozitif yok: kanca yokken ReleaseWrite basarili olur ve
       okuma kapsami (FReadDepth) KORUNUR.
    F  AcquireRead'in reddi: kanca tam kilidi tutarken yeni okuma kapsami
       "mesgul" ile reddedilir (kilitsiz okuma yok).

  Kanca: `OnAfterWriteUnlock` tam kilit birakildigi ANDA cagrilir; kanca
  ayni dosyaya TAZE handle ile TAM kilit alir. Release'in paylasimli kilit
  geri alma denemesi deterministik olarak bloklanir. }

{$mode delphi}{$H+}
uses
  {$IFDEF UNIX}cthreads,{$ENDIF}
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

{ GUVENLIK: bos/kok dizin REDDEDILIR; yalniz dosyalar silinir. }
procedure WipeFiles(const D: string);
var
  sr: TSearchRec;
  d2: string;
begin
  if (Length(D) < 2) or (D = PathDelim) then
    raise Exception.Create('WipeFiles: tehlikeli dizin reddedildi: "' + D + '"');
  d2 := IncludeTrailingPathDelimiter(D);
  ForceDirectories(d2);
  if FindFirst(d2 + '*', faAnyFile, sr) = 0 then
  begin
    repeat
      if (sr.Name <> '.') and (sr.Name <> '..') then
        if (sr.Attr and faDirectory) = 0 then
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

{ ADataWrite=True: AcquireDataWrite/ReleaseDataWrite.
  ADataWrite=False: AcquireWrite/ReleaseWrite. }
procedure RunFailClosed(ADataWrite: Boolean; const ADb, AP: string);
var
  B: TVDbPageStore;
  ok, raised, unlocked: Boolean;
  msg, detail: string;
begin
  GDb := ADb;
  if FileExists(ADb) then SysUtils.DeleteFile(ADb);
  B := TVDbPageStore.Create(ADb);
  try
    B.OpenEx(True, False, BUSY_MS);
    { Yazma rezervasyonu (AcquireWriteHold) KULLANILMAZ: v3.22 kisa yolu
      rezervasyon bizdeyken paylasimli kilidi bilerek ALMAZ; o zaman "baska
      surec tam kilidi alamaz" olcumu anlamsizlasirdi. Rezervasyonsuz yolda
      okuma kapsami gercek paylasimli kilidi tutar. }
    B.AcquireRead;
    Chk(AP + '1 okuma kapsami acik', B.DebugReadDepth = 1,
      'rd=' + IntToStr(B.DebugReadDepth));

    if ADataWrite then
      B.AcquireDataWrite
    else
      B.AcquireWrite;

    GHookCalls := 0;
    GHookGot := False;
    B.OnAfterWriteUnlock := GHook.GrabExclusive;
    raised := False;
    msg := '';
    try
      if ADataWrite then
        B.ReleaseDataWrite
      else
        B.ReleaseWrite;
    except
      on E: Exception do
      begin
        raised := True;
        msg := E.ClassName + ': ' + E.Message;
      end;
    end;
    B.OnAfterWriteUnlock := nil;

    Chk(AP + '2 kilit geri alinamadi -> istisna', raised, msg);
    Chk(AP + '3 hata metni MESGUL diyor',
      Pos('mesgul', LowerCase(msg)) > 0, msg);
    Chk(AP + '4 kanca gercekten TAM kilidi aldi', GHookGot,
      'calls=' + IntToStr(GHookCalls));
    { R-51'in cekirdegi: eskiden burada 1 kaliyordu. }
    Chk(AP + '5 okuma kapsami fail-closed KAPANDI', B.DebugReadDepth = 0,
      'rd=' + IntToStr(B.DebugReadDepth));

    { Kanca kilitliyken oturum kilitsiz okumamali: yeni kapsam reddedilir. }
    raised := False;
    msg := '';
    try
      B.AcquireRead;
    except
      on E: Exception do
      begin
        raised := True;
        msg := E.ClassName + ': ' + E.Message;
      end;
    end;
    Chk(AP + '6 kilitsiz donemde yeni okuma kapsami reddedildi',
      raised and (Pos('mesgul', LowerCase(msg)) > 0), msg);
    if not raised then B.ReleaseRead;

    { Kanca birakilinca sizan kilit olmamali. }
    HookRelease;
    ok := TryLock(ADb, False, detail);
    Chk(AP + '7 kanca birakinca taze handle TAM kilidi alir', ok, detail);

    { Kapanmis kapsamda ReleaseRead zararsiz (no-op) olmali. }
    raised := False;
    msg := '';
    try
      B.ReleaseRead;
    except
      on E: Exception do
      begin
        raised := True;
        msg := E.ClassName + ': ' + E.Message;
      end;
    end;
    Chk(AP + '8 kapanmis kapsamda ReleaseRead zararsiz',
      (not raised) and (B.DebugReadDepth = 0),
      'rd=' + IntToStr(B.DebugReadDepth) + ' ' + msg);

    { Fail-closed sonrasi kapsam yeniden acilabilir: GERCEK kilit alinir. }
    B.AcquireRead;
    Chk(AP + '9 kapsam yeniden acilinca derinlik 1', B.DebugReadDepth = 1,
      'rd=' + IntToStr(B.DebugReadDepth));
    unlocked := TryLock(ADb, False, detail);
    Chk(AP + '10 kapsam acikken taze handle TAM kilidi alamaz',
      not unlocked, detail);
    B.ReleaseRead;
    B.Close;
  finally
    B.OnAfterWriteUnlock := nil;
    HookRelease;
    B.Free;
  end;
end;

{ E: yanlis pozitif kontrolu - kanca yokken davranis degismemeli. }
procedure RunNormal(const ADb, AP: string);
var
  B: TVDbPageStore;
  ok: Boolean;
  msg: string;
begin
  GDb := ADb;
  if FileExists(ADb) then SysUtils.DeleteFile(ADb);
  B := TVDbPageStore.Create(ADb);
  try
    B.OpenEx(True, False, BUSY_MS);
    B.AcquireWriteHold;
    B.AcquireRead;
    B.AcquireWrite;
    ok := False;
    msg := '';
    try
      B.ReleaseWrite;
      ok := True;
    except
      on E: Exception do
        msg := E.ClassName + ': ' + E.Message;
    end;
    Chk(AP + '1 kanca yokken ReleaseWrite basarili', ok, msg);
    Chk(AP + '2 okuma kapsami KORUNDU (yanlis pozitif yok)',
      B.DebugReadDepth = 1, 'rd=' + IntToStr(B.DebugReadDepth));
    ok := False;
    msg := '';
    try
      B.ReleaseRead;
      ok := True;
    except
      on E: Exception do
        msg := E.ClassName + ': ' + E.Message;
    end;
    Chk(AP + '3 ReleaseRead sonrasi derinlik 0',
      ok and (B.DebugReadDepth = 0), msg);
    B.ReleaseWriteHold;
    B.Close;
  finally
    B.Free;
  end;
end;

begin
  GPass := 0;
  GFail := 0;
  if ParamCount >= 1 then
    GDir := ParamStr(1)
  else
    GDir := IncludeTrailingPathDelimiter(GetCurrentDir) + 'read_depth_restore_data';
  GDir := IncludeTrailingPathDelimiter(GDir);
  if (Length(GDir) < 7) or (GDir = PathDelim) then
  begin
    WriteLn('GUVENLIK: tehlikeli calisma dizini: "', GDir, '"');
    Halt(2);
  end;
  WriteLn('CALISMA DIZINI: ', GDir);
  WipeFiles(GDir);
  ForceDirectories(GDir);

  GHook := THook.Create;
  try
    WriteLn('--- R-51: paylasimli kilit geri alinamazsa okuma kapsami kapanir ---');
    RunFailClosed(True, GDir + 'release_data_write.odb', 'A');
    RunFailClosed(False, GDir + 'release_write.odb', 'B');
    RunNormal(GDir + 'normal.odb', 'C');
  finally
    GHook.Free;
  end;

  WriteLn('SONUC: ', GPass, ' PASS, ', GFail, ' FAIL');
  if GFail > 0 then
    Halt(1);
end.
