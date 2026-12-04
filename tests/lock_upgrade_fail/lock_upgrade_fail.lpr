program lock_upgrade_fail;
{ R-40 KALICI REGRESYON KAPISI - "basarisiz kilit yukseltmesi kilidi
  kaybetmez".

  OLCULEN GERCEK KUSUR: TVDbPageStore.AcquireDataWrite once paylasimli
  kilidi birakir, sonra LockExclusive cagirir. LockExclusive mesgulde
  istisna attiginda bu cagri try disindaydi: paylasimli kilit gitmis,
  FReadDepth ise 1 kalmisti. Sonraki ReleaseRead derinligi sifira indirse
  de "FLockedShared" False oldugu icin kilidi birakmaz; defter ile OS
  durumu ayrilir. Daha kotusu, okuyucu sahipligi sanilan oturum artik
  kilitsiz okur.

  BU KAPI NE YAPAR (yaris yok, deterministik):
    1) B deposu dosyayi acar, AcquireRead ile PAYLASIMLI kilidi alir.
       OS kaniti: taze handle TAM kilidi ALAMAZ.
    2) Ayni dosyaya ikinci bir handle (C) PAYLASIMLI kilit alir.
       Paylasimli+paylasimli uyumludur; B'nin TAM kilit istegi bloklanir.
    3) B.AcquireDataWrite kisa BusyTimeoutMs ile cagrilir: istisna
       beklenir (LU4).
    4) Kurtarma sonrasi OS kaniti: taze handle TAM kilidi hala ALAMAZ
       (B paylasimli kilidi geri aldi) -> LU6. Eski agacta alirdi: FAIL.
       Taze handle PAYLASIMLI kilidi alabilmeli -> LU7: sizan bir TAM
       kilit yok, gercekten paylasimli.
    5) Windows'ta ayrica kilit defteri kaniti (LU8).
    6) C birakilir, B.ReleaseRead cagrilir: taze handle TAM kilidi alir
       (LU9) ve defter bosalir (LU10). }
{$mode delphi}{$H+}
uses
  {$IFDEF UNIX}cthreads,{$ENDIF}
  {$IFDEF WINDOWS}Windows,{$ENDIF}
  SysUtils, Classes, VDbPageStore, VDbSync;

const
  BUSY_MS = 200;

var
  GDir, GDb: string;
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

var
  B: TVDbPageStore;
  C: TFileStream;
  raised, sh, bookHeld, ok, okOpen, okRead: Boolean;
  msg, detail: string;
  t0: QWord;

begin
  GPass := 0;
  GFail := 0;
  GDir := IncludeTrailingPathDelimiter(ExtractFilePath(ParamStr(0)) + 'tmp');
  Wipe(GDir);
  GDb := GDir + 'gate.odb';
  B := nil;
  C := nil;
  detail := '';

  try
    B := TVDbPageStore.Create(GDb);
    B.OpenEx(True, False, BUSY_MS);
    okOpen := True;
  except
    on E: Exception do
    begin
      okOpen := False;
      detail := E.ClassName + ': ' + E.Message;
    end;
  end;
  Chk('LU0 depo acildi', okOpen, detail);

  okRead := False;
  if okOpen then
  begin
    try
      B.AcquireRead;
      okRead := True;
    except
      on E: Exception do
        detail := E.ClassName + ': ' + E.Message;
    end;
    Chk('LU1 okuyucu paylasimli kilidi aldi', okRead, detail);
  end;

  if okRead then
  begin
    ok := TryLock(GDb, False, detail);
    Chk('LU2 okuyucu varken taze handle tam kilidi ALAMADI', not ok,
      'alindi=' + BoolToStr(ok, True) + ' ' + detail);
  end;

  { Ikinci handle: ayni dosyada paylasimli kilit. Uyumlu, ama B'nin tam
    kilit istegini bloklar; yarisi kaldirir. }
  if okRead then
  begin
    try
      C := TFileStream.Create(GDb, fmOpenReadWrite or fmShareDenyNone);
      Chk('LU3 ikinci handle paylasimli kilidi aldi', VDbLockStream(C, True),
        '');
    except
      on E: Exception do
        Chk('LU3 ikinci handle paylasimli kilidi aldi', False,
          E.ClassName + ': ' + E.Message);
    end;
  end;

  raised := False;
  msg := '';
  if C <> nil then
  begin
    t0 := GetTickCount64;
    try
      B.AcquireDataWrite;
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
    Chk('LU4 mesgulde yukseltme istisna atti', raised,
      'gecen=' + IntToStr(GetTickCount64 - t0) + ' ms mesaj=[' + msg + ']');

    Chk('LU5 kurtarma sonrasi okuma derinligi korundu',
      B.DebugReadDepth = 1, 'derinlik=' + IntToStr(B.DebugReadDepth));
  end;

  { C'yi birak: artik tek kilit kaynagi B olmali. Eski agacta B kilidi
    kaybettigi icin dosya tamamen serbest kalir; yeni agacta B'nin geri
    aldigi paylasimli kilit tam kilidi bloklar. }
  if C <> nil then
  begin
    VDbUnlockStream(C);
    FreeAndNil(C);
  end;

  if okRead then
  begin
    ok := TryLock(GDb, False, detail);
    Chk('LU6 kurtarma sonrasi taze handle tam kilidi ALAMADI', not ok,
      'alindi=' + BoolToStr(ok, True) + ' ' + detail);

    ok := TryLock(GDb, True, detail);
    Chk('LU7 kurtarma sonrasi taze handle PAYLASIMLI kilidi aldi', ok,
      ' ' + detail);

    {$IFDEF WINDOWS}
    sh := False;
    bookHeld := B.LockBookProbe(sh);
    Chk('LU8 kurtarma sonrasi kilit defteri paylasimli', bookHeld and sh,
      'defter=' + BoolToStr(bookHeld, True) + ' paylasimli=' +
      BoolToStr(sh, True));
    {$ENDIF}
  end;

  if okRead then
  begin
    try
      B.ReleaseRead;
      ok := TryLock(GDb, False, detail);
      Chk('LU9 ReleaseRead sonrasi taze handle tam kilidi aldi', ok,
        ' ' + detail);
      {$IFDEF WINDOWS}
      sh := False;
      bookHeld := B.LockBookProbe(sh);
      Chk('LU10 ReleaseRead sonrasi kilit defteri bos', not bookHeld,
        'defter=' + BoolToStr(bookHeld, True) + ' paylasimli=' +
        BoolToStr(sh, True));
      {$ENDIF}
    except
      on E: Exception do
        Chk('LU9 ReleaseRead sonrasi taze handle tam kilidi aldi', False,
          E.ClassName + ': ' + E.Message);
    end;
  end;

  if B <> nil then
  begin
    okOpen := False;
    detail := '';
    try
      B.Close;
      okOpen := True;
    except
      on E: Exception do
        detail := E.ClassName + ': ' + E.Message;
    end;
    FreeAndNil(B);
    Chk('LU11 depo kapandi', okOpen, detail);
  end;

  WriteLn;
  WriteLn('SONUC: ', GPass, ' PASS, ', GFail, ' FAIL');
  Flush(Output);
  if GFail > 0 then
    Halt(1);
end.
