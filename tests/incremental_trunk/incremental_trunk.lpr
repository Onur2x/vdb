program incremental_trunk;
{ R-47 KALICI REGRESYON KAPISI - "artimli yedek degismis freelist trunk
  sayfasini kosulsuz kopyalar".

  OLCULEN GERCEK KUSUR: CopyCommittedIncrementalTo her sayfa icin
  `PageHdr(P)^.LSN > bm.Lsn` karsilastirmasi yapiyordu. Freelist trunk
  sayfalari VDbPage basligi TASIMAZ; bicimleri magic(0) + next(4) +
  count(8) + selfNo(12) + girdiler(16...)'dir. `PageHdr(P)^.LSN` orada
  offset 20'dir = ILK GIRDI (serbest sayfa numarasi). Trunk sayaci 0/1 iken
  bu deger genellikle 0'dir; `0 > bm.Lsn` yanlis olur ve trunk sayfasi
  KOPYALANMAZ. Hedefte taban yedekten gelen ESKI heap imaji kalir; meta ise
  FFreeTrunk/FFreeCount'u yeni degerlerle yazar. Geri yuklemede freelist ile
  sayfa imajlari celisir; sonraki AllocPage canli satir tasiyan bir sayfayi
  tahsis edip PageInit ile sifirlayabilir = sessiz veri kaybi.

  DUZELTME: `if IsTrunkImage(P) or (PageHdr(P)^.LSN > bm.Lsn) then` -
  trunk sayfalari LSN karsilastirmasina girmeden kosulsuz kopyalanir.

  BU KAPI NE YAPAR (yaris yok, deterministik):
    K0-K3  depo acilir, birkac heap sayfasi tahsis edilir, taban yedek alinir.
    K4-K5  bir sayfa serbest birakilir; o sayfa trunk olur (GetFreeTrunk).
    K6     artimli yedek alinir.
    K7     taban imajda o sayfa HALA heap imajidir (senaryo gercekten
           degisiklik uretmis; aksi halde test bir sey kanitlamaz).
    K8     hedef imajda o sayfa TRUNK imajidir (eski kod: heap imaji kalir).
    K9     hedef trunk sayfasi kaynaktaki trunk imajiyla bayt bayt ayni. }

{$mode delphi}{$H+}
uses
  {$IFDEF UNIX}cthreads,{$ENDIF}
  SysUtils, Classes, VDbPage, VDbPageStore;

const
  BUSY_MS = 500;
  ALLOC_COUNT = 4;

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

function ReadPageAt(const APath: string; APageNo: LongWord;
  out ABuf: TVdbPageBuf): Boolean;
var
  fs: TFileStream;
begin
  Result := False;
  FillChar(ABuf, SizeOf(ABuf), 0);
  if not FileExists(APath) then Exit;
  fs := TFileStream.Create(APath, fmOpenRead or fmShareDenyNone);
  try
    if fs.Size < Int64(APageNo + 1) * VDB_PAGE_SIZE then Exit;
    fs.Position := Int64(APageNo) * VDB_PAGE_SIZE;
    fs.ReadBuffer(ABuf, VDB_PAGE_SIZE);
    Result := True;
  finally
    fs.Free;
  end;
end;

function MagicOf(const ABuf: TVdbPageBuf): LongWord;
var
  m: LongWord;
begin
  Move(ABuf[0], m, SizeOf(m));
  Result := m;
end;

var
  dir, basePath, incPath: string;
  B: TVDbPageStore;
  pages: array[0..ALLOC_COUNT - 1] of LongWord;
  freePno, copied, total: LongWord;
  P: PVdbPage;
  baseBuf, incBuf, srcBuf: TVdbPageBuf;
  ok: Boolean;
  i: Integer;
  errMsg: string;

begin
  GDir := IncludeTrailingPathDelimiter(ExtractFilePath(ParamStr(0))) + 'tmp';
  Wipe(GDir);
  GPass := 0;
  GFail := 0;

  dir := IncludeTrailingPathDelimiter(GDir) + 'trunk';
  ForceDirectories(dir);
  basePath := IncludeTrailingPathDelimiter(dir) + 'taban.odb';
  incPath := IncludeTrailingPathDelimiter(dir) + 'artimli.odb';

  B := TVDbPageStore.Create(IncludeTrailingPathDelimiter(dir) + 'veritabani.odb');
  try
    B.OpenEx(True, False, BUSY_MS);
    Chk('K0', B.GetFreeTrunk = 0, 'trunk=' + IntToStr(B.GetFreeTrunk));

    ok := True;
    for i := 0 to ALLOC_COUNT - 1 do
    begin
      ok := ok and B.AllocPage(VDB_PAGE_HEAP, pages[i], P);
      if pages[i] <> 0 then
        B.Release(pages[i], False);
    end;
    Chk('K1', ok, 'tahsis=' + IntToStr(ALLOC_COUNT));
    B.Flush(False);
    Chk('K2', True, '');

    B.CopyCommittedTo(basePath);
    Chk('K3', FileExists(basePath), 'boy=' + IntToStr(FileBytes(basePath)));

    { Serbest birak: tek girdi, trunk'in 20. bayti (ilk girdi) 0 kalir. }
    freePno := pages[ALLOC_COUNT - 1];
    ok := B.FreePage(freePno);
    Chk('K4', ok, 'serbest=' + IntToStr(freePno));
    Chk('K5', B.GetFreeTrunk = freePno,
      'trunk=' + IntToStr(B.GetFreeTrunk) + ' beklenen=' + IntToStr(freePno));

    copied := 0;
    total := 0;
    B.CopyCommittedIncrementalTo(basePath, incPath, copied, total);
    Chk('K6', FileExists(incPath),
      Format('kopyalanan=%d toplam=%d', [copied, total]));
  finally
    B.Close;
    B.Free;
  end;

  ok := ReadPageAt(basePath, freePno, baseBuf);
  Chk('K7', ok and (MagicOf(baseBuf) <> VDB_TRUNK_MAGIC),
    'taban_magic=$' + IntToHex(MagicOf(baseBuf), 8));

  ok := ReadPageAt(incPath, freePno, incBuf);
  Chk('K8', ok and ((MagicOf(incBuf) = VDB_TRUNK_MAGIC) or
    (MagicOf(incBuf) = VDB_TRUNK_MAGIC_V2)),
    'hedef_magic=$' + IntToHex(MagicOf(incBuf), 8));

  { Kaynak trunk imajini depodan tekrar oku ve bayt bayt karsilastir. }
  errMsg := '';
  B := TVDbPageStore.Create(IncludeTrailingPathDelimiter(dir) + 'veritabani.odb');
  try
    try
      B.OpenEx(False, True, BUSY_MS);
      if B.GetRawPage(freePno, P) then
      begin
        Move(P^, srcBuf, VDB_PAGE_SIZE);
        B.Release(freePno, False);
      end
      else
        errMsg := 'kaynak sayfa okunamadi';
    except
      on E: Exception do
        errMsg := E.ClassName + ': ' + E.Message;
    end;
  finally
    B.Close;
    B.Free;
  end;
  Chk('K9', (errMsg = '') and (CompareMem(@srcBuf, @incBuf, VDB_PAGE_SIZE)),
    errMsg);

  WriteLn;
  WriteLn('SONUC: ', GPass, ' PASS, ', GFail, ' FAIL');
  if GFail > 0 then
    Halt(1);
end.
