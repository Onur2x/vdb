program meta_adopt;
{ R-46 KALICI REGRESYON KAPISI - ayni LSN'de meta basligi bir butun olarak
  benimsenmiyordu (hem okuma hem yazma yonunde).

  OLCULEN GERCEK KUSUR:
    - `LoadMeta`:  `if diskLsn >= FLSN then` -> esitlikte diskteki
      `FPageCount` benimsenir; diskte daha KUCUK bir sayfa sayisi varsa
      sayfa sayaci GERI DUSER.
    - `SaveMeta`:  `if diskLsn > FLSN then` (benimse) -> esitlikte bellek
      kazanir; diskte ayni LSN ile daha ILERI bir sayfa sayisi varken
      bellekten daha kucuk deger diske yazilir.
  Sonuc: AllocPage ayni sayfa numarasini ikinci kez tahsis eder ve canli
  satirlari ezer (sessiz veri kaybi).

  DUZELTME (R-46): iki tarafta AYNI kural:
      (diskLsn > FLSN) or ((diskLsn = FLSN) and (diskPages > FPageCount))
  Yani meta bir butun olarak benimsenir ve sayfa sayisi asla geri gitmez.

  BU KAPI IKI YONU DE OLCER:
    FAZ 1 (SaveMeta): depo acilir, sayfalar ayrilir, Flush edilir, kilit
      birakilir (`EndIoWrite`); disk basligi AYNI LSN ile daha BUYUK sayfa
      sayisina yamalanir (CRC yeniden hesaplanir). Flush duzeltme oncesi
      bellekten kucuk sayiyi yazar; duzeltmede diskteki buyuk sayi korunur.
    FAZ 2 (LoadMeta): taze depoda ayni sekilde yamalanir ama bu kez sayfa
      sayisi daha KUCUKtur; `.gen` sayaci ilerletilir ve `AcquireRead`
      tazeleme yolunu tetikler. Duzeltme oncesi `LoadMeta` kucuk degeri
      benimser (sayfa sayaci geri duser); duzeltmede benimsemez.
  Yaris taklit edilmez; iki oturumun arka arkaya meta yazdigi durum
  dogrudan kurulur (ayni LSN, farkli sayfa sayisi). }

{$mode delphi}{$H+}
uses
  {$IFDEF UNIX}cthreads,{$ENDIF}
  SysUtils, Classes, VDbPage, VDbPageStore, VDbCrc32;

const
  BUSY_MS = 200;
  PAGES = 6;

var
  GDir, GDb, GLoadDb: string;
  GPass, GFail: Integer;
  GPages: array[0..PAGES - 1] of LongWord;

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
  Flush(Output);
end;

{ GUVENLIK: bos/kok/yabanci dizin REDDEDILIR; yalniz DOSYA siler. }
procedure WipeFiles(const D: string);
var
  sr: TSearchRec;
  d2: string;
begin
  d2 := IncludeTrailingPathDelimiter(D);
  { DIKKAT: ExtractFileName sonundaki ayirici ile bos doner; bu yuzden
    son ayirici KIRPILARAK denetlenir (prefetch_integrity dersi). }
  if (Length(d2) < 5) or (d2 = PathDelim) or
     (ExtractFileName(ExcludeTrailingPathDelimiter(d2)) = '') or
     (Pos('meta_adopt', LowerCase(d2)) = 0) then
    raise Exception.Create('WipeFiles: tehlikeli dizin reddedildi: "' + D + '"');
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

{ Meta basligini (4096 bayt) oku, sayfa sayisini ANewPages yap, CRC'yi
  yeniden hesapla, AYNI LSN ile geri yaz. Dosya gerekiyorsa (header'in
  iddia ettigi kadar bayt olacak sekilde) sonuna sifir uzatilir; boylece
  baslik ile fiziksel boyut celismez. }
procedure PatchPages(const APath: string; ANewPages: LongWord);
var
  fs: TFileStream;
  buf: array[0..VDB_PAGE_SIZE - 1] of Byte;
  p: PLongWord;
  need: Int64;
begin
  fs := TFileStream.Create(APath, fmOpenReadWrite or fmShareDenyNone);
  try
    fs.Position := 0;
    fs.ReadBuffer(buf, VDB_PAGE_SIZE);
    p := PLongWord(@buf[12]);
    p^ := ANewPages;
    p := PLongWord(@buf[VDB_PAGE_BODY_END]);
    p^ := VDbCrc32Of(buf, VDB_PAGE_BODY_END);
    fs.Position := 0;
    fs.WriteBuffer(buf, VDB_PAGE_SIZE);
    need := Int64(ANewPages) * VDB_PAGE_SIZE;
    if fs.Size < need then
      fs.Size := need;
  finally
    fs.Free;
  end;
end;

function ReadPages(const APath: string): LongWord;
var
  fs: TFileStream;
  buf: array[0..VDB_PAGE_SIZE - 1] of Byte;
begin
  Result := 0;
  fs := TFileStream.Create(APath, fmOpenRead or fmShareDenyNone);
  try
    fs.Position := 0;
    fs.ReadBuffer(buf, VDB_PAGE_SIZE);
    Result := PLongWord(@buf[12])^;
  finally
    fs.Free;
  end;
end;

{ `.gen` sayacini bir artir: baska bir oturumun commit ettigini benzetir.
  `RefreshIfStaleForce` bu sayac ilerlediginde meta basligini yeniden okur. }
procedure BumpGenFile(const APath: string);
var
  fs: TFileStream;
  g: QWord;
begin
  fs := TFileStream.Create(APath, fmOpenReadWrite or fmShareDenyNone);
  try
    g := 0;
    fs.Position := 0;
    fs.Read(g, 8);
    Inc(g);
    fs.Position := 0;
    fs.Write(g, 8);
  finally
    fs.Free;
  end;
end;

var
  B: TVDbPageStore;
  P: PVdbPage;
  P0, expectPages: LongWord;
  i: Integer;
  raised: Boolean;
  msg: string;

begin
  GPass := 0;
  GFail := 0;
  if ParamCount >= 1 then
    GDir := ParamStr(1)
  else
    GDir := IncludeTrailingPathDelimiter(GetCurrentDir) + 'meta_adopt_data';
  GDir := IncludeTrailingPathDelimiter(GDir);
  if (Length(GDir) < 7) or (GDir = PathDelim) or
     (Pos('meta_adopt', LowerCase(GDir)) = 0) then
  begin
    WriteLn('GUVENLIK: tehlikeli calisma dizini: "', GDir, '"');
    Halt(2);
  end;
  WriteLn('CALISMA DIZINI: ', GDir);
  WipeFiles(GDir);
  ForceDirectories(GDir);
  GDb := GDir + 'meta_adopt_save.odb';
  GLoadDb := GDir + 'meta_adopt_load.odb';

  WriteLn('--- R-46 faz 1: SaveMeta esit LSN' + 'de buyuk sayfa sayisini korur ---');
  B := nil;
  try
    if FileExists(GDb) then SysUtils.DeleteFile(GDb);
    B := TVDbPageStore.Create(GDb);
    B.OpenEx(True, False, BUSY_MS);
    Chk('R461 depo acildi', B.PageCount >= 1,
      'pages=' + IntToStr(B.PageCount));
    for i := 0 to PAGES - 1 do
    begin
      B.AllocPage(VDB_PAGE_HEAP, GPages[i], P);
      PageInit(P, GPages[i], VDB_PAGE_HEAP);
      B.Release(GPages[i], True);
    end;
    B.Flush(False);
    { Disk LSN'i bellek FLSN'i ile ESITLENDI. Meta'yi yeniden KIRLI yap
      ama LSN'i degistirme: bir sayfa ayir, sonra serbest birak (freelist
      guncellemesi meta'yi kirletir). Boylece SaveMeta esit LSN dalini
      olcer. }
    B.AllocPage(VDB_PAGE_HEAP, P0, P);
    B.Release(P0, False);
    P0 := B.PageCount;
    Chk('R462 sayfalar ayrildi ve flush edildi', P0 >= PAGES,
      'pages=' + IntToStr(P0));

    { Depo ACIK ve bellek sayfa sayisi P0; tam kilit birakilir ki disk
      basligi baska handle ile yamalanabilsin. Meta HALA KIRLI: Flush
      cagrilmadi. Yamalama sonrasi bellek P0, disk P0+3 olacak. }
    B.EndIoWrite;
    { Diskteki baslik: AYNI LSN, daha BUYUK sayfa sayisi (baska oturumun
      ilerlemis meta yazimi benzetimi). }
    expectPages := P0 + 3;
    PatchPages(GDb, expectPages);
    Chk('R463 disk basligi ayni LSN ile BUYUK sayfa sayisina yamalandi',
      ReadPages(GDb) = expectPages,
      'diskte=' + IntToStr(ReadPages(GDb)));

    raised := False;
    msg := '';
    try
      B.Flush(False);
    except
      on E: Exception do
      begin
        raised := True;
        msg := E.ClassName + ': ' + E.Message;
      end;
    end;
    Chk('R464 flush basarili', not raised, msg);
    { SaveMeta -> EnsureIoWrite tam kilidi birakmaz; disk basligini
      okuyabilmek icin kilit simdi birakilir. }
    B.EndIoWrite;
    Chk('R465 diskteki BUYUK sayfa sayisi korundu (veri kaybi yok)',
      ReadPages(GDb) = expectPages,
      'beklenen=' + IntToStr(expectPages) + ' diskte=' +
      IntToStr(ReadPages(GDb)));
    Chk('R466 bellek sayfa sayaci geri gitmedi', B.PageCount >= expectPages,
      'pages=' + IntToStr(B.PageCount));
    B.Close;

    { Yeniden acilis: baslik ile dosya tutarli olmali. }
    raised := False;
    msg := '';
    try
      B.OpenEx(False, False, BUSY_MS);
    except
      on E: Exception do
      begin
        raised := True;
        msg := E.ClassName + ': ' + E.Message;
      end;
    end;
    Chk('R467 yeniden acilis basarili (baslik tutarli)', not raised, msg);
    if not raised then
    begin
      Chk('R468 acilista sayfa sayisi korundu', B.PageCount = expectPages,
        'pages=' + IntToStr(B.PageCount));
      B.Close;
    end;
  finally
    try
      B.Free;
    except
    end;
  end;

  WriteLn('--- R-46 faz 2: LoadMeta esit LSN' + 'de kucuk sayfa sayisini benimsemez ---');
  B := nil;
  try
    if FileExists(GLoadDb) then SysUtils.DeleteFile(GLoadDb);
    B := TVDbPageStore.Create(GLoadDb);
    B.OpenEx(True, False, BUSY_MS);
    Chk('R469 taze depo acildi', B.PageCount >= 1,
      'pages=' + IntToStr(B.PageCount));
    for i := 0 to PAGES - 1 do
    begin
      B.AllocPage(VDB_PAGE_HEAP, GPages[i], P);
      PageInit(P, GPages[i], VDB_PAGE_HEAP);
      B.Release(GPages[i], True);
    end;
    B.Flush(False);
    P0 := B.PageCount;
    Chk('R470 sayfalar ayrildi ve flush edildi', P0 >= PAGES,
      'pages=' + IntToStr(P0));

    { Depo ACIK ve bellekteki FLSN diskteki ile AYNI; yalniz tam kilit
      birakilir ki dosya baska handle ile yamalanabilsin. }
    B.EndIoWrite;
    { Diskteki baslik: AYNI LSN, daha KUCUK sayfa sayisi (baska oturumun
      geri kalmis/bozuk meta yazimi benzetimi). }
    PatchPages(GLoadDb, P0 - 2);
    Chk('R471 disk basligi ayni LSN ile KUCUK sayfa sayisina yamalandi',
      ReadPages(GLoadDb) = P0 - 2,
      'diskte=' + IntToStr(ReadPages(GLoadDb)));

    { Baska bir oturumun commit ettigini benzet: `.gen` ilerletilir. }
    BumpGenFile(GLoadDb + '.gen');
    raised := False;
    msg := '';
    try
      B.AcquireRead;
      B.ReleaseRead;
    except
      on E: Exception do
      begin
        raised := True;
        msg := E.ClassName + ': ' + E.Message;
      end;
    end;
    Chk('R472 tazeleme sonrasi sayfa sayaci GERI GITMEDI (LoadMeta)',
      (not raised) and (B.PageCount = P0),
      'beklenen=' + IntToStr(P0) + ' pages=' + IntToStr(B.PageCount) +
      ' ' + msg);
    B.Close;
  finally
    try
      B.Free;
    except
    end;
  end;

  WriteLn('SONUC: ', GPass, ' PASS, ', GFail, ' FAIL');
  if GFail > 0 then
    Halt(1);
end.
