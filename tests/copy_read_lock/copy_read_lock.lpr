program copy_read_lock;
{ R-50 KALICI REGRESYON KAPISI - "yedek kopyalari capraz-surec kilidi
  olmadan okuyor".

  OLCULEN GERCEK KUSUR: CopyCommittedTo / CopyCommittedIncrementalTo /
  CopyBaseImageTo, `GetRawPage`/`FStream` ile sayfalari dogrudan okuyordu;
  ne `AcquireRead` ne `AcquireWriteHold` cagiriyordu. `BackupTo` once
  `Checkpoint(True)` yapar ama checkpoint sonunda kilitler BIRAKILIR;
  `FEngCs` yalniz surec icidir. Baska surec kopya surerken commit/
  checkpoint yaparsa sayfalar karisik okunur; hedefte meta LSN'i ile
  sayfa LSN'leri celisen yarim commit olusabilir. Sayfa CRC'leri tek tek
  dogru oldugu icin VERIFY bunu yakalamayabilir.

  DUZELTME: her uc kopya fonksiyonu govdesini `AcquireRead` /
  `ReleaseRead` ile sarar (surec ici yazma islemi varsa bu cagri yalniz
  sayac artirir, ek isletim sistemi kilidi almaz).

  BU KAPI NE YAPAR (gercek iki surec, sinirli bekleme):
    C0  depo kurulur (4 heap sayfasi), saglikli taban yedegi alinir.
    C1  BASKA surec tam kilidi tutarken `CopyCommittedTo` REDDEDILIR
        (eski kod: kilitsiz okur, kopya "basarili" olur -> FAIL).
    C2  Kopya SURERKEN (ilk sayfa kancasi) baska surecin tam kilit
        denemesi BASARISIZ olur: paylasimli kilit gercekten tutuluyor.
    C3  Kopya normal kosulda basarili; hedef `VerifyBackupImage` temiz.
    C4  Artimli kopya da C2/C3 ile ayni davranisi gosterir.
    C5  Taban imaj kopyasi da tam kilit tutulurken reddedilir.
    C6  Tum kosulardan sonra okuma derinligi 0 (kilit sizmasi yok) ve
        .tmp kalintisi yok. }

{$mode delphi}{$H+}
uses
  {$IFDEF UNIX}cthreads,{$ENDIF}
  SysUtils, Classes, Process, VDbPage, VDbPageStore, VDbSync;

const
  BUSY_MS = 400;
  HOLD_MS = 1500;
  ALLOC_COUNT = 4;

var
  GDir: string;
  GExe: string;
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
  d2, p: string;
begin
  if (Length(D) < 2) or (D = PathDelim) then
    raise Exception.Create('Wipe: tehlikeli dizin reddedildi: "' + D + '"');
  d2 := IncludeTrailingPathDelimiter(D);
  if not DirectoryExists(d2) then Exit;
  if FindFirst(d2 + '*', faAnyFile, sr) = 0 then
  begin
    repeat
      if (sr.Name = '.') or (sr.Name = '..') then Continue;
      p := d2 + sr.Name;
      if (sr.Attr and faDirectory) <> 0 then
      begin
        Wipe(p);
        RemoveDir(p);
      end
      else
        SysUtils.DeleteFile(p);
    until FindNext(sr) <> 0;
    FindClose(sr);
  end;
end;

function FileBytes(const APath: string): Int64;
var
  fs: TFileStream;
begin
  Result := -1;
  if not FileExists(APath) then Exit;
  fs := TFileStream.Create(APath, fmOpenRead or fmShareDenyNone);
  try
    Result := fs.Size;
  finally
    fs.Free;
  end;
end;

procedure WriteText(const APath, AText: string);
var
  fs: TFileStream;
  s: AnsiString;
  tmp: string;
begin
  { Atomik: once gecici dosya, sonra yeniden adlandir. Boylece ebeveyn
    yarim yazilmis dosyayi gormez (Windows'ta fmCreate tam zamanli
    paylasim kilidi koyar). }
  s := AText;
  tmp := APath + '.tmp';
  fs := TFileStream.Create(tmp, fmCreate or fmShareDenyNone);
  try
    if s <> '' then fs.WriteBuffer(s[1], Length(s));
    VDbFlushStream(fs);
  finally
    fs.Free;
  end;
  if FileExists(APath) then SysUtils.DeleteFile(APath);
  if not RenameFile(tmp, APath) then
    raise Exception.Create('WriteText: yeniden adlandirilamadi: ' + APath);
end;

function ReadText(const APath: string): string;
var
  fs: TFileStream;
  s: AnsiString;
begin
  Result := '';
  if not FileExists(APath) then Exit;
  fs := TFileStream.Create(APath, fmOpenRead or fmShareDenyNone);
  try
    SetLength(s, fs.Size);
    if fs.Size > 0 then fs.ReadBuffer(s[1], fs.Size);
    Result := s;
  finally
    fs.Free;
  end;
end;

{ Siniirli bekleme: dosya olusana kadar en fazla AMaxMs. }
function WaitForFile(const APath: string; AMaxMs: Integer): Boolean;
var
  t0: QWord;
begin
  t0 := GetTickCount64;
  while GetTickCount64 - t0 < QWord(AMaxMs) do
  begin
    if FileExists(APath) then Exit(True);
    Sleep(10);
  end;
  Result := FileExists(APath);
end;

{ ------------------------------------------------------------------
  COCUK MODLARI (ayni program, ParamStr(1) ile secilir)
  ------------------------------------------------------------------ }

{ AExclusive'i ABusyMs boyunca dener. Basarirsa True. }
function TryExclusive(const APath: string; ABusyMs: Integer): Boolean;
var
  S: TFileStream;
  t0: QWord;
begin
  Result := False;
  S := TFileStream.Create(APath, fmOpenReadWrite or fmShareDenyNone);
  try
    t0 := GetTickCount64;
    repeat
      if VDbLockStream(S, False) then
      begin
        Result := True;
        VDbUnlockStream(S);
        Exit;
      end;
      Sleep(10);
    until GetTickCount64 - t0 >= QWord(ABusyMs);
  finally
    S.Free;
  end;
end;

{ hold <db> <ms> <readyfile>: tam kilidi tutar, hazir isaretini yazar. }
procedure ChildHold(const ADb, AMsStr, AReady: string);
var
  S: TFileStream;
  t0: QWord;
  held: Boolean;
  ms: Integer;
begin
  ms := StrToIntDef(AMsStr, 1000);
  S := TFileStream.Create(ADb, fmOpenReadWrite or fmShareDenyNone);
  try
    held := False;
    t0 := GetTickCount64;
    repeat
      if VDbLockStream(S, False) then
      begin
        held := True;
        Break;
      end;
      Sleep(10);
    until GetTickCount64 - t0 >= 5000;
    if not held then
    begin
      WriteText(AReady, '0');
      WriteLn('CHILD hold KILIT ALINAMADI');
      Halt(3);
    end;
    WriteText(AReady, '1');
    Sleep(ms);
    VDbUnlockStream(S);
    WriteLn('CHILD hold TAMAM');
    Halt(0);
  finally
    S.Free;
  end;
end;

{ tryexcl <db> <ms>: tam kilidi dener. 10 = ALINDI, 11 = MESGUL. }
procedure ChildTryExcl(const ADb, AMsStr: string);
var
  ms: Integer;
begin
  ms := StrToIntDef(AMsStr, BUSY_MS);
  if TryExclusive(ADb, ms) then
  begin
    WriteLn('CHILD tryexcl ALINDI');
    Halt(10);
  end;
  WriteLn('CHILD tryexcl MESGUL');
  Halt(11);
end;

{ ------------------------------------------------------------------
  EBEVEYN YARDIMCILARI
  ------------------------------------------------------------------ }

type
  TChild = record
    P: TProcess;
    Mode: string;
  end;

function StartChild(const AArgs: array of string; const AMode: string): TChild;
var
  i: Integer;
begin
  Result.Mode := AMode;
  Result.P := TProcess.Create(nil);
  Result.P.Executable := GExe;
  for i := Low(AArgs) to High(AArgs) do
    Result.P.Parameters.Add(AArgs[i]);
  Result.P.Options := [poUsePipes, poStderrToOutput];
  Result.P.Execute;
end;

function WaitChild(var C: TChild; out AOut: string): Integer;
var
  buf: array[0..4095] of AnsiChar;
  n: LongInt;
  acc: string;
begin
  acc := '';
  repeat
    n := C.P.Output.Read(buf, SizeOf(buf));
    if n > 0 then acc := acc + Copy(buf, 1, n);
  until n <= 0;
  C.P.WaitOnExit;
  Result := C.P.ExitStatus;
  AOut := acc;
  C.P.Free;
  C.P := nil;
end;

{ Kopya kancasi: ILK sayfada baska surecin tam kilit denemesini olcer. }
type
  TProbe = class
  public
    DbPath: string;
    Fired: Boolean;
    ChildGot: Integer;   { 10 = aldi (KILIT YOK), 11 = mesgul (kilit var) }
    ChildOut: string;
    procedure OnPage(APageNo: LongWord);
  end;

procedure TProbe.OnPage(APageNo: LongWord);
var
  c: TChild;
  rc: Integer;
  o: string;
begin
  if Fired then Exit;
  Fired := True;
  { Kopya surerken baska surec tam kilidi denemeli: paylasimli kilit
    tutuluyorsa BASARISIZ olmali. }
  c := StartChild(['tryexcl', DbPath, IntToStr(300)], 'tryexcl');
  rc := WaitChild(c, o);
  ChildGot := rc;
  ChildOut := o;
end;

function CopyRaises(AB: TVDbPageStore; const ADest: string; out AErr: string): Boolean;
begin
  Result := False;
  AErr := '';
  try
    AB.CopyCommittedTo(ADest);
  except
    on E: Exception do
    begin
      Result := True;
      AErr := E.ClassName + ': ' + E.Message;
    end;
  end;
end;

function CopyIncrementalRaises(AB: TVDbPageStore; const ABase, ADest: string;
  out AErr: string): Boolean;
var
  c, t: LongWord;
begin
  Result := False;
  AErr := '';
  try
    AB.CopyCommittedIncrementalTo(ABase, ADest, c, t);
  except
    on E: Exception do
    begin
      Result := True;
      AErr := E.ClassName + ': ' + E.Message;
    end;
  end;
end;

function CopyBaseRaises(AB: TVDbPageStore; const ADest: string;
  out AErr: string): Boolean;
begin
  Result := False;
  AErr := '';
  try
    AB.CopyBaseImageTo(ADest);
  except
    on E: Exception do
    begin
      Result := True;
      AErr := E.ClassName + ': ' + E.Message;
    end;
  end;
end;

var
  B: TVDbPageStore;
  db, base, dest1, dest2, dest3, tmpNote: string;
  pno: LongWord;
  P: PVdbPage;
  i: Integer;
  probe: TProbe;
  c: TChild;
  ready, outText, errMsg: string;
  rc: Integer;
  ok, raised: Boolean;

procedure SetupStore;
begin
  B := TVDbPageStore.Create(db);
  B.OpenEx(True, False, BUSY_MS);
  for i := 1 to ALLOC_COUNT do
  begin
    ok := B.AllocPage(VDB_PAGE_HEAP, pno, P);
    Chk('C0a sayfa tahsis ' + IntToStr(i), ok, 'sayfa=' + IntToStr(pno));
    if ok then B.Release(pno, True);
  end;
  B.Flush(True);
  { Flush(True) tam kilidi birakir (FAutoWrite yolu); simetrik temizlik
    icin ReleaseWrite cagrilir. Bu yapilmazsa depo hala TAM KILIT tutar ve
    asagidaki "baska surec kilit tutarken" kosullari anlamsiz olur. }
  B.ReleaseWrite;
  if FileExists(ready) then SysUtils.DeleteFile(ready);
  Chk('C0b depo acildi', FileBytes(db) > 0, 'boy=' + IntToStr(FileBytes(db)));
end;

begin
  GPass := 0;
  GFail := 0;
  if (ParamCount >= 1) and (ParamStr(1) = 'hold') then
  begin
    ChildHold(ParamStr(2), ParamStr(3), ParamStr(4));
  end;
  if (ParamCount >= 1) and (ParamStr(1) = 'tryexcl') then
  begin
    ChildTryExcl(ParamStr(2), ParamStr(3));
  end;

  GExe := ParamStr(0);
  if ParamCount >= 1 then
    GDir := ParamStr(1)
  else
    GDir := IncludeTrailingPathDelimiter(GetCurrentDir) + 'copy_read_lock_data';
  GDir := IncludeTrailingPathDelimiter(GDir);
  if (Length(GDir) < 7) or (GDir = PathDelim) then
  begin
    WriteLn('GUVENLIK: tehlikeli calisma dizini: "', GDir, '"');
    Halt(2);
  end;
  WriteLn('CALISMA DIZINI: ', GDir);
  Wipe(GDir);
  ForceDirectories(GDir);

  db := GDir + 'veritabani.odb';
  base := GDir + 'taban.odb';
  dest1 := GDir + 'tam1.odb';
  dest2 := GDir + 'artimli.odb';
  dest3 := GDir + 'taban_kopya.odb';

  WriteLn('--- R-50: yedek kopyalari capraz-surec kilidi tutuyor ---');

  B := nil;
  probe := TProbe.Create;
  ready := GDir + 'child_ready.txt';
  try
    SetupStore;
    probe.DbPath := db;

    { C0d: depo bosta — baska surec tam kilidi ALABILMELI. Bu kontrol
      "kilit varken reddedilir" iddialarinin on kosuludur. }
    c := StartChild(['tryexcl', db, IntToStr(600)], 'tryexcl');
    rc := WaitChild(c, outText);
    Chk('C0d depo bosta: cocuk tam kilidi aldi', rc = 10,
      'rc=' + IntToStr(rc) + ' ' + outText);

    { C0c: saglikli taban yedegi (artimli kopya icin). }
    raised := CopyRaises(B, base, errMsg);
    Chk('C0c taban yedegi alindi', (not raised) and (FileBytes(base) > 0),
      'boy=' + IntToStr(FileBytes(base)) + ' ' + errMsg);

    { C1: baska surec TAM kilit tutarken tam kopya reddedilmeli. }
    if FileExists(ready) then SysUtils.DeleteFile(ready);
    c := StartChild(['hold', db, IntToStr(HOLD_MS), ready], 'hold');
    ok := WaitForFile(ready, 5000);
    Chk('C1a cocuk tam kilidi aldi', ok and (ReadText(ready) = '1'),
      'ready="' + ReadText(ready) + '"');
    raised := CopyRaises(B, dest1, errMsg);
    Chk('C1b tam kilit varken kopya reddedildi', raised, errMsg);
    Chk('C1c hata mesaji MESGUL diyor', Pos('mesgul', LowerCase(errMsg)) > 0,
      errMsg);
    rc := WaitChild(c, outText);
    Chk('C1d cocuk normal cikti', rc = 0, 'rc=' + IntToStr(rc) + ' ' + outText);
    Chk('C1e reddedilen kopya hedef birakmadi', not FileExists(dest1));

    { C2/C3: kopya SURERKEN tam kilit denemesi basarisiz; kopya basarili. }
    probe.Fired := False;
    probe.ChildGot := -1;
    B.OnCopyProbe := probe.OnPage;
    raised := CopyRaises(B, dest1, errMsg);
    B.OnCopyProbe := nil;
    Chk('C2a kopya basarili', (not raised) and (FileBytes(dest1) > 0), errMsg);
    Chk('C2b kanca tetiklendi', probe.Fired, '');
    Chk('C2c kopya surerken tam kilit ALINAMADI', probe.ChildGot = 11,
      'rc=' + IntToStr(probe.ChildGot) + ' ' + probe.ChildOut);
    ok := False;
    ok := B.VerifyBackupImage(dest1, tmpNote);
    Chk('C3 hedef imaj dogrulandi', ok, tmpNote);
    Chk('C3b okuma derinligi sifir', B.DebugReadDepth = 0,
      'depth=' + IntToStr(B.DebugReadDepth));

    { C4: artimli kopya ayni kilidi tutmali. }
    probe.Fired := False;
    probe.ChildGot := -1;
    B.OnCopyProbe := probe.OnPage;
    raised := CopyIncrementalRaises(B, base, dest2, errMsg);
    B.OnCopyProbe := nil;
    Chk('C4a artimli kopya basarili', (not raised) and (FileBytes(dest2) > 0),
      errMsg);
    Chk('C4b kanca tetiklendi', probe.Fired, '');
    Chk('C4c artimli kopya surerken tam kilit ALINAMADI', probe.ChildGot = 11,
      'rc=' + IntToStr(probe.ChildGot) + ' ' + probe.ChildOut);
    ok := B.VerifyBackupImage(dest2, tmpNote);
    Chk('C4d artimli hedef imaj dogrulandi', ok, tmpNote);

    { C5: taban imaj kopyasi tam kilit tutulurken reddedilmeli. }
    if FileExists(ready) then SysUtils.DeleteFile(ready);
    c := StartChild(['hold', db, IntToStr(HOLD_MS), ready], 'hold');
    ok := WaitForFile(ready, 5000);
    Chk('C5a cocuk tam kilidi aldi', ok and (ReadText(ready) = '1'),
      'ready="' + ReadText(ready) + '"');
    raised := CopyBaseRaises(B, dest3, errMsg);
    Chk('C5b tam kilit varken taban kopyasi reddedildi',
      raised and (Pos('mesgul', LowerCase(errMsg)) > 0), errMsg);
    rc := WaitChild(c, outText);
    Chk('C5c cocuk normal cikti', rc = 0, 'rc=' + IntToStr(rc) + ' ' + outText);

    { C6: sizinti/kalinti yok. }
    Chk('C6a okuma derinligi sifir', B.DebugReadDepth = 0,
      'depth=' + IntToStr(B.DebugReadDepth));
    Chk('C6b .tmp kalintisi yok',
      (not FileExists(dest1 + '.tmp')) and (not FileExists(dest2 + '.tmp')) and
      (not FileExists(dest3 + '.tmp')), '');
  finally
    B.Free;
    probe.Free;
  end;

  WriteLn('SONUC: ', GPass, ' PASS, ', GFail, ' FAIL');
  if GFail > 0 then
    Halt(1);
end.
