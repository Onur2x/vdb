program read_hold_owner;
{ R-43 KALICI REGRESYON KAPISI - "yazar rezervasyonu BASKA bir thread'deyken
  okuma yolu kilitsiz kisa yolu KULLANMAZ".

  OLCULEN GERCEK KUSUR: TVDbPageStore.FHoldDepth yalniz bir DERINLIK sayaciydi;
  rezervasyonu hangi is parcaciginin kurdugunu bilmiyordu. Ayni surecte iki
  thread birbirinin rezervasyonunu "kendi" sayiyordu. Bunun somut sonucu
  AcquireRead'in kisa yoludur: FHoldDepth > 0 gorunce paylasimli kilidi HIC
  almadan ve tazelik yoklamasi yapmadan donuyordu. Oysa rezervasyon yalniz
  SURECLER ARASI gecerlidir; ayni surecteki baska bir thread (or. commit eden
  yazar) bu okumanin altindan sayfalari degistirebilir. Okuma "kilitsiz" kalir.

  DUZELTME: rezervasyonu kuran thread FHoldOwner alaninda tutulur; kisa yol
  yalniz FHoldOwner = gecerli thread iken kullanilir. Baska thread'in acik
  islemi varken okuma NORMAL yoldan gider: paylasimli kilit + kimlik + tazelik.

  BU KAPI NE YAPAR (yaris yok, deterministik):
    - Ana thread depoyu acar. AYRI bir thread (T) uzun islem rezervasyonunu
      (AcquireWriteHold) alir ve bir olayla bekletilir.
    - T, sahip thread olarak kisa yolu hala kullanabilmeli (AcquireRead
      FReadDepth 1 -> ReleaseRead 0).
    - Ana thread (FARKLI thread kimligi) AcquireRead cagirir. ESKI kodda
      paylasimli kilit ALINMAZ; bu yuzden TAZE bir handle dosyanin TAM kilidini
      alabilir (kirmizi). YENI kodda paylasimli kilit gercekten alinir; taze
      handle TAM kilidi ALAMAZ (yesil).
    - ReleaseRead sonrasi taze handle TAM kilidi alabilmeli (sizan kilit yok).
    - T rezervasyonu birakir; derinlik 0'a doner; depo temiz kapanir. }

{$mode delphi}{$H+}
uses
  {$IFDEF UNIX}cthreads,{$ENDIF}
  {$IFDEF WINDOWS}Windows,{$ENDIF}
  SysUtils, Classes, SyncObjs, VDbPageStore, VDbSync;

const
  BUSY_MS = 500;

type
  { Rezervasyonu AYRI thread'de tutan yardimci. Ana thread'den farkli bir
    thread kimligi garanti edilir; kisa yolun sahibe mi yabanciya mi
    uygulandigi boylece deterministik olarak ayrisir. }
  THoldThread = class(TThread)
  private
    FStore: TVDbPageStore;
  public
    Started: TEvent;
    Release: TEvent;
    Err: string;
    HoldOk: Boolean;
    HoldDepthSeen: Integer;
    OwnerReadDepth: Integer;
    OwnerReadAfter: Integer;
    constructor Create(AStore: TVDbPageStore);
    destructor Destroy; override;
    procedure Execute; override;
  end;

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

constructor THoldThread.Create(AStore: TVDbPageStore);
begin
  inherited Create(True);
  FreeOnTerminate := False;
  FStore := AStore;
  Err := '';
  HoldOk := False;
  HoldDepthSeen := 0;
  OwnerReadDepth := -1;
  OwnerReadAfter := -1;
  Started := TEvent.Create(nil, True, False, '');
  Release := TEvent.Create(nil, True, False, '');
end;

destructor THoldThread.Destroy;
begin
  Started.Free;
  Release.Free;
  inherited Destroy;
end;

procedure THoldThread.Execute;
begin
  try
    FStore.AcquireWriteHold;
    HoldOk := True;
    HoldDepthSeen := FStore.LockHoldDepth;
  except
    on E: Exception do
    begin
      Err := 'AcquireWriteHold: ' + E.ClassName + ': ' + E.Message;
      Started.SetEvent;
      Exit;
    end;
  end;
  try
    { Sahip thread kisa yolu KULLANMALI: kilit almadan FReadDepth oynar. }
    FStore.AcquireRead;
    try
      OwnerReadDepth := FStore.DebugReadDepth;
    finally
      FStore.ReleaseRead;
    end;
    OwnerReadAfter := FStore.DebugReadDepth;
    Started.SetEvent;
    if Release.WaitFor(20000) <> wrSignaled then
      Err := 'Release olayi 20 sn icinde gelmedi';
  except
    on E: Exception do
      Err := 'sahip okuma: ' + E.ClassName + ': ' + E.Message;
  end;
  try
    FStore.ReleaseWriteHold;
  except
    on E: Exception do
      Err := Err + ' | ReleaseWriteHold: ' + E.ClassName + ': ' + E.Message;
  end;
end;

var
  B: TVDbPageStore;
  T: THoldThread;
  lErr: string;
  OpenOk: Boolean;
  sh: Boolean;
  LockBook: Boolean;
begin
  GPass := 0;
  GFail := 0;
  GDir := IncludeTrailingPathDelimiter(ExtractFilePath(ParamStr(0))) + 'tmp_ho';
  Wipe(GDir);
  GDb := GDir + 'ho.odb';

  B := TVDbPageStore.Create(GDb);
  T := nil;
  try
    OpenOk := False;
    lErr := '';
    try
      B.OpenEx(True, False, BUSY_MS);
      OpenOk := True;
    except
      on E: Exception do
        lErr := E.ClassName + ': ' + E.Message;
    end;
    Chk('HO0 depo acildi', OpenOk, lErr);

    if OpenOk then
    begin
      T := THoldThread.Create(B);
      T.Start;
      Chk('HO1 ayri thread rezervasyonu aldi',
        T.Started.WaitFor(20000) = wrSignaled, T.Err);
      Chk('HO2 rezervasyon derinligi 1', B.LockHoldDepth = 1,
        'depth=' + IntToStr(B.LockHoldDepth));
      Chk('HO2b sahip thread kisa yolu kullanabiliyor',
        (T.OwnerReadDepth = 1) and (T.OwnerReadAfter = 0),
        Format('okurken=%d sonra=%d', [T.OwnerReadDepth, T.OwnerReadAfter]));

      { ANA thread: rezervasyonun sahibi DEGIL. Kisa yol kullanilmamali;
        normal yol paylasimli kilidi GERCEKTEN almali. }
      B.AcquireRead;
      try
        Chk('HO3 yabanci thread okuma kapsami', B.DebugReadDepth = 1,
          'rd=' + IntToStr(B.DebugReadDepth));
        { KIRMIZI/YESIL AYRIMI: paylasimli kilit gercekten alinmissa taze
          handle dosyanin TAM kilidini alamaz. }
        Chk('HO4 yabanci okuma paylasimli kilidi aldi (taze TAM kilit alamaz)',
          not TryLock(GDb, False, lErr), lErr);
        {$IFDEF WINDOWS}
        LockBook := B.LockBookProbe(sh);
        Chk('HO4b kilit defteri paylasimli', LockBook and sh,
          Format('defter=%s paylasimli=%s', [BoolToStr(LockBook, True),
          BoolToStr(sh, True)]));
        {$ENDIF}
      finally
        B.ReleaseRead;
      end;
      lErr := '';
      Chk('HO5 okuma kapaninca taze handle TAM kilidi alir',
        TryLock(GDb, False, lErr), lErr);

      T.Release.SetEvent;
      T.WaitFor;
      Chk('HO6 rezervasyon thread hatasiz indi', T.Err = '', T.Err);
      Chk('HO7 rezervasyon birakildi', B.LockHoldDepth = 0,
        'depth=' + IntToStr(B.LockHoldDepth));
    end;

    B.Close;
    lErr := '';
    Chk('HO8 kapanistan sonra taze handle TAM kilidi alir',
      TryLock(GDb, False, lErr), lErr);
  finally
    if T <> nil then
    begin
      T.Release.SetEvent;
      T.WaitFor;
      T.Free;
    end;
    B.Free;
  end;

  WriteLn('SONUC: ', GPass, ' PASS, ', GFail, ' FAIL');
  if GFail > 0 then
    Halt(1);
end.
