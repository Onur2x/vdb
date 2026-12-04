program datawrite_identity;
{ R-44 KALICI REGRESYON KAPISI - "AcquireDataWrite tam kilitten sonra
  DOSYA KIMLIGINI denetler; degismisse yazmaz, fail-closed hata verir".

  OLCULEN GERCEK KUSUR: TVDbPageStore.AcquireDataWrite tam kilidi aldiktan
  sonra dogrudan RefreshIfStaleForce cagiriyordu; AcquireWrite, AcquireRead ve
  AcquireWriteHold'un aksine EnsureFileIdentity adimini ATLIYORDU. Yol baska
  bir surecte degistirilmisse (VACUUM/Compact/Restore/Rekey ya da dosya
  unlink edilip ayni yola yeni bir dosya konmasi) eski kod bunu gormez:
  tazeleme ESKI inode'u okur, sonra gelen yazimlar ESKI inode'a gider. Cagiran
  "yazdim" sanir; veri artik yolun gosterdigi dosyada degildir = sessiz veri
  kaybi.

  DUZELTME: AcquireDataWrite'ta tam kilit sonrasi once EnsureFileIdentity,
  sonra RefreshIfStaleForce (diger uc yolun sirayla ayni). Kimlik degismisse
  istisna atilir; kilidi geri alip paylasimli kilit varsa ona doner.

  BU KAPI NE YAPAR (yaris yok, deterministik):
    A) SAGLIK: normal bir depoda AcquireDataWrite + AllocPage/Release/Flush
       hala calisir (yeni denetim saglikli oturumu yanlis reddetmemeli).
    B) KIMLIK DEGISIMI (yalniz UNIX): depo acilir, dosya dizin disina tasinir
       (rename acik handle ile calisir), ayni yola 4096 baytlik isaret dosyasi
       konur (yeni inode). AcquireDataWrite ESKI kodda BASARILI olur ve yazim
       tasinmis inode'a gider; YENI kodda 'degistirildi' istisnasi atar.
       Ardindan sizan kilit olmadigi ve depo temiz kapandigi dogrulanir.

  Windows'ta gercek kimlik degisimi mumkun degildir (store handle'lari
  FILE_SHARE_DELETE istemez; bakim yolu da "dosya degistirme" adimini
  reddeder), bu yuzden B senaryosu UNIX'e kosulludur; kirmizi->yesil kanitin
  cekirdegi Linux kosusudur. }

{$mode delphi}{$H+}
uses
  {$IFDEF UNIX}cthreads,{$ENDIF}
  {$IFDEF WINDOWS}Windows,{$ENDIF}
  SysUtils, Classes, VDbPage, VDbPageStore, VDbSync;

const
  BUSY_MS = 500;
  MARKER_BYTES = 4096;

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

function FileBytes(const APath: string): Int64;
var
  S: TFileStream;
begin
  Result := -1;
  if not FileExists(APath) then Exit;
  S := TFileStream.Create(APath, fmOpenRead or fmShareDenyNone);
  try
    Result := S.Size;
  finally
    S.Free;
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

{ Ayni yola yeni bir inode koyar: 4096 bayt 0x5A. }
procedure WriteMarker(const APath: string);
var
  S: TFileStream;
  buf: array[0..MARKER_BYTES - 1] of Byte;
begin
  FillChar(buf, SizeOf(buf), $5A);
  SysUtils.DeleteFile(APath);
  S := TFileStream.Create(APath, fmCreate);
  try
    S.WriteBuffer(buf, SizeOf(buf));
  finally
    S.Free;
  end;
end;

{ ------------------------------------------------------------------
  A) SAGLIK: normal oturumda yazma yolu bozulmadi mi?
  ------------------------------------------------------------------ }
procedure RunHealth;
var
  dir, db: string;
  B: TVDbPageStore;
  pno: LongWord;
  P: PVdbPage;
  ok: Boolean;
  errMsg: string;
begin
  WriteLn('--- A) saglik: normal depoda AcquireDataWrite ---');
  dir := IncludeTrailingPathDelimiter(GDir) + 'health';
  Wipe(dir);
  db := IncludeTrailingPathDelimiter(dir) + 'veritabani.odb';

  B := TVDbPageStore.Create(db);
  try
    B.OpenEx(True, False, BUSY_MS);
    Chk('N0', FileBytes(db) > 0, 'boy=' + IntToStr(FileBytes(db)));

    ok := False;
    try
      B.AcquireDataWrite;
      ok := True;
    except
      on E: Exception do
        errMsg := E.ClassName + ': ' + E.Message;
    end;
    Chk('N1', ok, errMsg);

    ok := B.AllocPage(VDB_PAGE_HEAP, pno, P);
    Chk('N2', ok, 'sayfa=' + IntToStr(pno));
    try
      B.Release(pno, True);
      B.Flush(False);
      ok := True;
    except
      on E: Exception do
      begin
        ok := False;
        errMsg := E.ClassName + ': ' + E.Message;
      end;
    end;
    Chk('N3', ok, errMsg);

    B.ReleaseDataWrite;
    Chk('N4', B.DebugReadDepth = 0);

    B.Close;
    Chk('N5', FileBytes(db) > 0, 'boy=' + IntToStr(FileBytes(db)));
  finally
    B.Free;
  end;
end;

{ ------------------------------------------------------------------
  B) KIMLIK DEGISIMI (UNIX): yol baska dosyaya bakarken yazma reddedilir.
  ------------------------------------------------------------------ }
{$IFNDEF WINDOWS}
procedure RunIdentity;
var
  base, dirA, dirB, dbA, dbB: string;
  B: TVDbPageStore;
  pno: LongWord;
  P: PVdbPage;
  sizeBefore, sizeDetached: Int64;
  raised, wrote, lockFree, closed, ok: Boolean;
  errMsg, lockErr: string;
begin
  WriteLn('--- B) kimlik degisimi: tasinmis inode uzerine yazim ---');
  base := IncludeTrailingPathDelimiter(GDir) + 'identity';
  Wipe(base);
  dirA := IncludeTrailingPathDelimiter(base) + 'a';
  dirB := IncludeTrailingPathDelimiter(base) + 'b';
  ForceDirectories(dirA);
  dbA := IncludeTrailingPathDelimiter(dirA) + 'veritabani.odb';
  dbB := IncludeTrailingPathDelimiter(dirB) + 'veritabani.odb';

  B := TVDbPageStore.Create(dbA);
  try
    B.OpenEx(True, False, BUSY_MS);
    Chk('V0', FileBytes(dbA) > 0, 'boy=' + IntToStr(FileBytes(dbA)));

    { Depo acikken dosyayi tasi: handle ESKI inode'u tutmaya devam eder. }
    ok := False;
    try
      ForceDirectories(dirB);
      ok := RenameFile(dbA, dbB);
    except
      on E: Exception do
        errMsg := E.ClassName + ': ' + E.Message;
    end;
    Chk('V1', ok and FileExists(dbB), errMsg);

    { Ayni yola YENI bir inode koy. }
    WriteMarker(dbA);
    sizeBefore := FileBytes(dbB);
    sizeDetached := sizeBefore;
    Chk('V2', FileBytes(dbA) = MARKER_BYTES, 'isaret=' + IntToStr(FileBytes(dbA)));

    { Kilitli yazma penceresi: kimlik denetimi burada olmali. }
    raised := False;
    wrote := False;
    errMsg := '';
    try
      B.AcquireDataWrite;
    except
      on E: Exception do
      begin
        raised := True;
        errMsg := E.ClassName + ': ' + E.Message;
      end;
    end;

    Chk('V3', raised and (Pos('degistirildi', errMsg) > 0), errMsg);

    if raised then
    begin
      { Fail-closed: tam kilit birakilmis olmali, sizan kilit yok. }
      lockFree := TryLock(dbB, False, lockErr);
      Chk('V4', lockFree, lockErr);
    end
    else
    begin
      { ESKI davranis: yazim "basarili" gorunur; kanit, yazimin TASINMIS
        inode'a gitmesidir (yolun gosterdigi dosya degismez). }
      try
        if not B.AllocPage(VDB_PAGE_HEAP, pno, P) then
          raise Exception.Create('AllocPage basarisiz');
        B.Release(pno, True);
        B.Flush(False);
        B.ReleaseDataWrite;
        wrote := True;
      except
        on E: Exception do
          errMsg := E.ClassName + ': ' + E.Message;
      end;
      sizeDetached := FileBytes(dbB);
      Chk('V4', (not wrote) or (sizeDetached > sizeBefore),
        'yazildi=' + BoolToStr(wrote, True) + ' tasinmis_boy=' +
        IntToStr(sizeDetached) + ' once=' + IntToStr(sizeBefore));
    end;

    { Temizlik: kimlik denetimi yapan Close DEGIL, CloseNoFlush. }
    closed := True;
    errMsg := '';
    try
      B.CloseNoFlush;
    except
      on E: Exception do
      begin
        closed := False;
        errMsg := E.ClassName + ': ' + E.Message;
      end;
    end;
    Chk('V5', closed, errMsg);

    { Eski inode'daki kilit de birakilmis olmali. }
    Chk('V6', TryLock(dbB, False, lockErr), lockErr);
  finally
    B.Free;
  end;
end;
{$ENDIF}

begin
  GDir := IncludeTrailingPathDelimiter(ExtractFilePath(ParamStr(0))) + 'tmp';
  ForceDirectories(GDir);
  GPass := 0;
  GFail := 0;

  try
    RunHealth;
    {$IFNDEF WINDOWS}
    RunIdentity;
    {$ENDIF}
  except
    on E: Exception do
    begin
      WriteLn('FAIL BEKLENMEYEN ', E.ClassName, ': ', E.Message);
      Inc(GFail);
    end;
  end;

  WriteLn('SONUC: ', GPass, ' PASS, ', GFail, ' FAIL');
  if GFail > 0 then
    Halt(1);
end.
