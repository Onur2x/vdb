program read_scope_upgrade;
{ R-42 KALICI REGRESYON KAPISI - "yukseltme okuma kapsamini yok etmez".

  OLCULEN GERCEK KUSUR: ReleaseReadForUpgrade, tam kilide yukselmek icin
  paylasimli kilidi birakirken FReadDepth'i da KOSULSUZ sifirliyordu. Iki
  sonucu vardi:
   (1) AcquireWrite'in except dalindaki "if FReadDepth > 0 then" kurtarma
       kodu OLU idi: yukseltme basarisiz olunca acik okuma kapsami KILITSIZ
       kaliyordu (baska bir surec araya yazabilir).
   (2) Yukseltme basarili olsa bile kapsam defterden silindigi icin
       ReleaseWrite/ReleaseDataWrite paylasimli kilidi geri almiyordu;
       hala acik olan okuma kapsami yazmadan sonra da kilitsiz devam
       ediyordu.
  Ayrica rezervasyon (LockReserve) hatalari, paylasimli kilit birakildiktan
  sonra ayni kilitsiz bosluga dusuyordu; kurtarma yolu yalniz LockExclusive
  icin vardi.

  BU KAPI NE YAPAR (yaris yok, deterministik):
   RW: okuma kapsami acikken baska bir handle paylasimli kilidi tutar ->
       AcquireWrite kisa busy ile duser; kapsam (rd=1) ve paylasimli kilit
       korunur; ReleaseRead gercekten birakir.
   RS: okuma kapsami icinde AcquireWrite/ReleaseWrite yapilir; yazma bitince
       paylasimli kilit geri alinir (kapsam hala acik).
   RR: baska bir depo yazar rezervasyonunu tutarken AcquireWrite'un
       LockReserve'u duser; paylasimli kilit geri alinir.
   RH: ayni durumda AcquireWriteHold duser; paylasimli kilit geri alinir.
  OS kaniti: taze handle ile TAM kilit denemesi (TryLock). Paylasimli kilit
  elde tutulurken taze handle TAM kilidi ALAMAZ. }
{$mode delphi}{$H+}
uses
  {$IFDEF UNIX}cthreads,{$ENDIF}
  {$IFDEF WINDOWS}Windows,{$ENDIF}
  SysUtils, Classes, VDbPageStore, VDbSync;

const
  BUSY_MS = 200;

var
  GDir: string;
  GPass, GFail: Integer;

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

{ 0=AcquireWrite, 1=AcquireWriteHold, 2=AcquireDataWrite.
  Istisna atarsa True doner ve metni AErr'e yazar. }
function DidRaise(AStore: TVDbPageStore; AMode: Integer;
  out AErr: string): Boolean;
begin
  Result := False;
  AErr := '';
  try
    case AMode of
      0: AStore.AcquireWrite;
      1: AStore.AcquireWriteHold;
    else
      AStore.AcquireDataWrite;
    end;
  except
    on E: Exception do
    begin
      Result := True;
      AErr := E.ClassName + ': ' + E.Message;
    end;
  end;
end;

var
  Db, detail, err: string;
  S, H: TVDbPageStore;
  C: TFileStream;
  ok, okOpen, okRead, locked, raised, sh, bookHeld: Boolean;
  s2: string;

begin
  GPass := 0;
  GFail := 0;
  GDir := IncludeTrailingPathDelimiter(ExtractFilePath(ParamStr(0)) + 'tmp');
  Wipe(GDir);
  detail := '';
  S := nil;
  H := nil;
  C := nil;

  { ---- RW: basarisiz yukseltme okuma kapsamini korur ---- }
  Db := GDir + 'rw.odb';
  okOpen := False;
  try
    S := TVDbPageStore.Create(Db);
    S.OpenEx(True, False, BUSY_MS);
    okOpen := True;
  except
    on E: Exception do
      detail := E.ClassName + ': ' + E.Message;
  end;
  Chk('RW0 depo acildi', okOpen, detail);

  okRead := False;
  if okOpen then
  begin
    try
      S.AcquireRead;
      okRead := True;
    except
      on E: Exception do
        detail := E.ClassName + ': ' + E.Message;
    end;
    Chk('RW1 okuma kapsami acildi', okRead and (S.DebugReadDepth = 1),
      'rd=' + IntToStr(S.DebugReadDepth));
  end;

  locked := False;
  if okRead then
  begin
    try
      C := TFileStream.Create(Db, fmOpenReadWrite or fmShareDenyNone);
      locked := VDbLockStream(C, True);
    except
      on E: Exception do
        detail := E.ClassName + ': ' + E.Message;
    end;
    Chk('RW2 ikinci handle paylasimli kilidi aldi', locked, detail);
  end;

  if C <> nil then
  begin
    raised := DidRaise(S, 0, err);
    Chk('RW3 mesgulde yukseltme istisna atti', raised, 'mesaj=[' + err + ']');
    Chk('RW4 basarisiz yukseltme okuma derinligini korudu',
      S.DebugReadDepth = 1, 'rd=' + IntToStr(S.DebugReadDepth));

    VDbUnlockStream(C);
    FreeAndNil(C);

    ok := TryLock(Db, False, detail);
    Chk('RW5 kurtarma sonrasi taze handle tam kilidi ALAMADI', not ok,
      'alindi=' + BoolToStr(ok, True) + ' ' + detail);
    {$IFDEF WINDOWS}
    sh := False;
    bookHeld := S.LockBookProbe(sh);
    Chk('RW6 kurtarma sonrasi kilit defteri paylasimli', bookHeld and sh,
      'defter=' + BoolToStr(bookHeld, True) + ' paylasimli=' +
      BoolToStr(sh, True));
    {$ENDIF}
  end;

  if okRead then
  begin
    S.ReleaseRead;
    ok := TryLock(Db, False, detail);
    Chk('RW7 ReleaseRead sonrasi taze handle tam kilidi aldi', ok,
      ' ' + detail);
    Chk('RW8 ReleaseRead sonrasi derinlik 0', S.DebugReadDepth = 0,
      'rd=' + IntToStr(S.DebugReadDepth));
  end;

  if S <> nil then
  begin
    okOpen := False;
    detail := '';
    try
      S.Close;
      okOpen := True;
    except
      on E: Exception do
        detail := E.ClassName + ': ' + E.Message;
    end;
    FreeAndNil(S);
    Chk('RW9 depo kapandi', okOpen, detail);
  end;

  { ---- RS: basarili yukseltmeden sonra paylasimli kilide donus ---- }
  Db := GDir + 'rs.odb';
  detail := '';
  okOpen := False;
  try
    S := TVDbPageStore.Create(Db);
    S.OpenEx(True, False, BUSY_MS);
    okOpen := True;
  except
    on E: Exception do
      detail := E.ClassName + ': ' + E.Message;
  end;
  Chk('RS0 depo acildi', okOpen, detail);

  okRead := False;
  if okOpen then
  begin
    try
      S.AcquireRead;
      okRead := True;
    except
      on E: Exception do
        detail := E.ClassName + ': ' + E.Message;
    end;
    Chk('RS1 okuma kapsami acildi', okRead and (S.DebugReadDepth = 1),
      'rd=' + IntToStr(S.DebugReadDepth));
    ok := TryLock(Db, False, detail);
    Chk('RS2 kapsam acikken taze handle tam kilidi ALAMADI', not ok,
      'alindi=' + BoolToStr(ok, True) + ' ' + detail);
  end;

  if okRead then
  begin
    raised := DidRaise(S, 0, err);
    Chk('RS3 kapsam icinde yazma kilidi alindi', not raised, err);
    ok := TryLock(Db, False, detail);
    Chk('RS4 yazma acikken taze handle tam kilidi ALAMADI', not ok,
      'alindi=' + BoolToStr(ok, True) + ' ' + detail);

    S.ReleaseWrite;
    ok := TryLock(Db, False, detail);
    Chk('RS5 yazmadan sonra kapsam paylasimli kilide dondu', not ok,
      'alindi=' + BoolToStr(ok, True) + ' ' + detail);
    Chk('RS6 yazmadan sonra okuma derinligi korundu', S.DebugReadDepth = 1,
      'rd=' + IntToStr(S.DebugReadDepth));
    {$IFDEF WINDOWS}
    sh := False;
    bookHeld := S.LockBookProbe(sh);
    Chk('RS7 yazmadan sonra kilit defteri paylasimli', bookHeld and sh,
      'defter=' + BoolToStr(bookHeld, True) + ' paylasimli=' +
      BoolToStr(sh, True));
    {$ENDIF}

    S.ReleaseRead;
    ok := TryLock(Db, False, detail);
    Chk('RS8 ReleaseRead sonrasi taze handle tam kilidi aldi', ok,
      ' ' + detail);
  end;

  if S <> nil then
  begin
    okOpen := False;
    detail := '';
    try
      S.Close;
      okOpen := True;
    except
      on E: Exception do
        detail := E.ClassName + ': ' + E.Message;
    end;
    FreeAndNil(S);
    Chk('RS9 depo kapandi', okOpen, detail);
  end;

  { ---- RR: rezervasyon mesgulken AcquireWrite kurtarmasi ---- }
  Db := GDir + 'rr.odb';
  detail := '';
  okOpen := False;
  try
    S := TVDbPageStore.Create(Db);
    S.OpenEx(True, False, BUSY_MS);
    H := TVDbPageStore.Create(Db);
    H.OpenEx(False, False, BUSY_MS);
    okOpen := True;
  except
    on E: Exception do
      detail := E.ClassName + ': ' + E.Message;
  end;
  Chk('RR0 iki depo acildi', okOpen, detail);

  ok := False;
  if okOpen then
  begin
    raised := DidRaise(H, 1, err);
    ok := not raised;
    Chk('RR1 ikinci depo yazar rezervasyonunu aldi', ok, err);
  end;

  okRead := False;
  if ok then
  begin
    try
      S.AcquireRead;
      okRead := True;
    except
      on E: Exception do
        detail := E.ClassName + ': ' + E.Message;
    end;
    Chk('RR2 okuma kapsami acildi', okRead and (S.DebugReadDepth = 1),
      'rd=' + IntToStr(S.DebugReadDepth));
  end;

  if okRead then
  begin
    raised := DidRaise(S, 0, err);
    Chk('RR3 rezervasyon mesgulken yukseltme istisna atti', raised,
      'mesaj=[' + err + ']');
    Chk('RR4 rezervasyon hatasi okuma derinligini korudu',
      S.DebugReadDepth = 1, 'rd=' + IntToStr(S.DebugReadDepth));
    ok := TryLock(Db, False, detail);
    Chk('RR5 rezervasyon hatasindan sonra paylasimli kilit geri alindi',
      not ok, 'alindi=' + BoolToStr(ok, True) + ' ' + detail);
    {$IFDEF WINDOWS}
    sh := False;
    bookHeld := S.LockBookProbe(sh);
    Chk('RR6 rezervasyon hatasindan sonra defter paylasimli',
      bookHeld and sh, 'defter=' + BoolToStr(bookHeld, True) + ' paylasimli=' +
      BoolToStr(sh, True));
    {$ENDIF}

    S.ReleaseRead;
    ok := TryLock(Db, False, detail);
    Chk('RR7 ReleaseRead sonrasi taze handle tam kilidi aldi', ok,
      ' ' + detail);
  end;

  if H <> nil then
  begin
    H.ReleaseWriteHold;
    H.Close;
    FreeAndNil(H);
  end;
  if S <> nil then
  begin
    s2 := '';
    try
      S.Close;
      s2 := 'ok';
    except
      on E: Exception do
        s2 := E.ClassName + ': ' + E.Message;
    end;
    FreeAndNil(S);
    Chk('RR8 depo kapandi', s2 = 'ok', s2);
  end;

  { ---- RH: rezervasyon mesgulken AcquireWriteHold kurtarmasi ---- }
  Db := GDir + 'rh.odb';
  detail := '';
  okOpen := False;
  try
    S := TVDbPageStore.Create(Db);
    S.OpenEx(True, False, BUSY_MS);
    H := TVDbPageStore.Create(Db);
    H.OpenEx(False, False, BUSY_MS);
    okOpen := True;
  except
    on E: Exception do
      detail := E.ClassName + ': ' + E.Message;
  end;
  Chk('RH0 iki depo acildi', okOpen, detail);

  ok := False;
  if okOpen then
  begin
    raised := DidRaise(H, 1, err);
    ok := not raised;
    Chk('RH1 ikinci depo yazar rezervasyonunu aldi', ok, err);
  end;

  okRead := False;
  if ok then
  begin
    try
      S.AcquireRead;
      okRead := True;
    except
      on E: Exception do
        detail := E.ClassName + ': ' + E.Message;
    end;
    Chk('RH2 okuma kapsami acildi', okRead and (S.DebugReadDepth = 1),
      'rd=' + IntToStr(S.DebugReadDepth));
  end;

  if okRead then
  begin
    raised := DidRaise(S, 1, err);
    Chk('RH3 rezervasyon mesgulken islem kilidi istisna atti', raised,
      'mesaj=[' + err + ']');
    Chk('RH4 rezervasyon hatasi okuma derinligini korudu',
      S.DebugReadDepth = 1, 'rd=' + IntToStr(S.DebugReadDepth));
    ok := TryLock(Db, False, detail);
    Chk('RH5 rezervasyon hatasindan sonra paylasimli kilit geri alindi',
      not ok, 'alindi=' + BoolToStr(ok, True) + ' ' + detail);
    {$IFDEF WINDOWS}
    sh := False;
    bookHeld := S.LockBookProbe(sh);
    Chk('RH6 rezervasyon hatasindan sonra defter paylasimli',
      bookHeld and sh, 'defter=' + BoolToStr(bookHeld, True) + ' paylasimli=' +
      BoolToStr(sh, True));
    {$ENDIF}

    S.ReleaseRead;
    ok := TryLock(Db, False, detail);
    Chk('RH7 ReleaseRead sonrasi taze handle tam kilidi aldi', ok,
      ' ' + detail);
  end;

  if H <> nil then
  begin
    H.ReleaseWriteHold;
    H.Close;
    FreeAndNil(H);
  end;
  if S <> nil then
  begin
    s2 := '';
    try
      S.Close;
      s2 := 'ok';
    except
      on E: Exception do
        s2 := E.ClassName + ': ' + E.Message;
    end;
    FreeAndNil(S);
    Chk('RH8 depo kapandi', s2 = 'ok', s2);
  end;

  WriteLn;
  WriteLn('SONUC: ', GPass, ' PASS, ', GFail, ' FAIL');
  Flush(Output);
  if GFail > 0 then
    Halt(1);
end.
