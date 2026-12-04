program close_gen_delete;
{ R-49 KALICI REGRESYON KAPISI - "Close kilidi alamasa da `.gen` dosyasini
  siliyor".

  OLCULEN GERCEK KUSUR: TVDbPageStore.Close, `keepExcl` bayragini
  AcquireWrite/Flush cagrilarindan ONCE hesapliyordu. `AcquireWrite` veya
  `Flush(True)` istisna atsa da outer finally kosulsuz `.gen` siliyordu.
  POSIX'te baska surecin acik `.gen` inode'u unlink edilir; yeni oturumlar
  yeni `.gen` olusturur, nesil sayaci ikiye bolunur ve
  `RefreshIfStaleForce` yabanci commit'leri goremez.

  DUZELTME: `flushOk` bayragi Flush(True)+TrimToLogical basarili olunca
  set edilir; hata yolunda keepExcl False'a cekilir. Silme kosulu
  `keepExcl and flushOk and FLockedExcl` olur.

  BU KAPI NE YAPAR (yaris yok, deterministik):
    G0  depo acilir; `.gen` dosyasi vardir.
    G1  bir sayfa kirli birakilir, OnWriteFault ile TUM yazmalar reddedilir.
    G2  Close istisna atar (flush basarisiz).
    G3  hata sonrasi `.gen` HALA VARDIR (eski kod: silinmisti).
    G4  ayni depo yeniden acilabilir (`.gen` saglam).
    G5  saglikli Close (fault yok) `.gen` dosyasini siler (davranis korunur).
    G6  saglikli Close sonrasi `.odb` veritabani yerindedir. }

{$mode delphi}{$H+}
uses
  {$IFDEF UNIX}cthreads,{$ENDIF}
  SysUtils, Classes, VDbPage, VDbPageStore;

const
  BUSY_MS = 500;

type
  TFault = class
    function Deny(APos: Int64; ALen: Integer): Integer;
  end;

function TFault.Deny(APos: Int64; ALen: Integer): Integer;
begin
  { -1 = yazma hatasi (bkz. TVDbPageStore.WriteBytesChecked). }
  Result := -1;
end;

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
  d2, p: string;
begin
  { GUVENLIK: bos ya da kok dizin asla silinmez. }
  if (Length(D) < 2) or (D = PathDelim) then
    raise Exception.Create('Wipe: guvensiz dizin: "' + D + '"');
  d2 := IncludeTrailingPathDelimiter(D);
  ForceDirectories(d2);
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

var
  GDirDb, GGen: string;

{ Depoyu acar, bir heap sayfasi tahsis edip KIRLI birakir. }
function OpenAndDirty(const ADb: string; ADropGen: Boolean;
  out AStore: TVDbPageStore; out AErr: string): Boolean;
var
  pno: LongWord;
  P: PVdbPage;
begin
  Result := False;
  AStore := TVDbPageStore.Create(ADb);
  try
    AStore.OpenEx(not FileExists(ADb), False, BUSY_MS);
    AStore.DropGenOnClose := ADropGen;
    if not AStore.AllocPage(VDB_PAGE_HEAP, pno, P) then
    begin
      AErr := 'AllocPage basarisiz';
      Exit;
    end;
    AStore.Release(pno, True);
    Result := True;
  except
    on E: Exception do
      AErr := E.ClassName + ': ' + E.Message;
  end;
end;

var
  B: TVDbPageStore;
  fault: TFault;
  ok, raised: Boolean;
  errMsg: string;
begin
  GPass := 0;
  GFail := 0;

  { Calisma dizini: acik arguman yoksa depo KOKUNDE degil, kendi alt
    dizinimizde calis. run_gates bu programi argumansiz cagirir. }
  if ParamStr(1) <> '' then
    GDir := IncludeTrailingPathDelimiter(ParamStr(1))
  else
    GDir := IncludeTrailingPathDelimiter(GetCurrentDir) + 'close_gen_delete_data';
  if (Length(GDir) < 2) or (GDir = PathDelim) then
  begin
    WriteLn('HATA: guvensiz calisma dizini: "' + GDir + '"');
    Halt(2);
  end;
  WriteLn('CALISMA DIZINI: ', GDir);
  Wipe(GDir);

  GDirDb := GDir + 'veritabani.odb';
  GGen := GDirDb + '.gen';

  WriteLn('--- R-49: Close hata yolunda .gen korunur ---');

  { G0-G1: ac, kirli sayfa birak. }
  fault := TFault.Create;
  try
    ok := OpenAndDirty(GDirDb, True, B, errMsg);
    Chk('G0 depo acildi', ok, errMsg);
    if not ok then
    begin
      B.Free;
      Halt(1);
    end;
    Chk('G0b .gen var', FileExists(GGen), 'boy=' + IntToStr(FileBytes(GGen)));

    { G2: tum yazmalar reddedilir; Close flush sirasinda istisna atar. }
    B.OnWriteFault := fault.Deny;
    raised := False;
    errMsg := '';
    try
      B.Close;
    except
      on E: Exception do
      begin
        raised := True;
        errMsg := E.ClassName + ': ' + E.Message;
      end;
    end;
    Chk('G1 Close istisna atti', raised, errMsg);

    { G3: kritik iddia: hata yolunda `.gen` SILINMEZ. }
    Chk('G2 hata sonrasi .gen korundu', FileExists(GGen),
      'boy=' + IntToStr(FileBytes(GGen)));
  finally
    { Once depo, sonra fault: destructor hala Close cagirsa kanca gecerli. }
    B.Free;
    fault.Free;
  end;

  { G4: ayni depo yeniden acilabilir (`.gen` saglam). }
  B := TVDbPageStore.Create(GDirDb);
  try
    ok := False;
    errMsg := '';
    try
      B.OpenEx(False, False, BUSY_MS);
      ok := True;
    except
      on E: Exception do
        errMsg := E.ClassName + ': ' + E.Message;
    end;
    Chk('G3 yeniden acildi', ok, errMsg);
  finally
    B.Free;
  end;

  { G5-G6: saglikli Close hala `.gen` siler; davranis korunur. }
  ok := OpenAndDirty(GDirDb, True, B, errMsg);
  Chk('G4 saglikli depo acildi', ok, errMsg);
  if ok then
  begin
    raised := False;
    errMsg := '';
    try
      B.Close;
    except
      on E: Exception do
      begin
        raised := True;
        errMsg := E.ClassName + ': ' + E.Message;
      end;
    end;
    Chk('G5 saglikli Close istisna atmadi', not raised, errMsg);
    Chk('G6 saglikli Close .gen sildi', not FileExists(GGen));
    Chk('G7 .odb yerinde', FileBytes(GDirDb) > 0,
      'boy=' + IntToStr(FileBytes(GDirDb)));
  end;
  B.Free;

  WriteLn('SONUC: ', GPass, ' PASS, ', GFail, ' FAIL');
  if GFail > 0 then
    Halt(1);
end.
