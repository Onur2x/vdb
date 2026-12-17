program install_page_count;
{ R-48 KALICI REGRESYON KAPISI - "InstallPage sayfa sayisini dosya
  buyumedan once yayinliyor".

  OLCULEN GERCEK KUSUR: `InstallPage` yeni bir sayfa kurarken ONCE
  `FPageCount := PageNo + 1` yapiyor, SONRA `GrowTo` ile dosyayi
  buyutuyordu. GrowTo basarisiz olursa (disk dolu ya da `VDB_MAX_DB_BYTES`
  siniri) mantiksal sayfa sayisi artmis kaliyor, sayfa ne buyutulmus ne
  yazilmis oluyordu. Sonraki `Flush`/`Close` ayni `GrowTo` cagrisini
  yaptigi icin depo KAPATILAMIYOR ve tutarsiz `FPageCount` meta olarak
  diske yazilma riski doguyordu. `ExtendFile` bu sirayi v3.42'de zaten
  duzeltmisti ("sayfa sayisi ancak dosya buyudukten sonra yayinlanir");
  `InstallPage` geride kalmisti.

  BU KAPI NE YAPAR (yaris yok, deterministik; diski DOLDURMAZ):
    - Depoyu acar, mevcut sayfa sayisini kaydeder.
    - `VDB_MAX_DB_BYTES` sinirini kesin asan bir PageNo (268435456) icin
      `InstallPage` cagirir. `RequiredFileSize` 1 TiB + 4096 verir; GrowTo
      sinir kontrolu `ENSUREIOWRITE`/IO ONCESI oldugu icin HIC yazma
      denenmez ve kesin `ecLimit` hatasi atilir.
    - DUZELTME ONCESI: FPageCount 268435457'ye firliyor (A3 FAIL) ve
      `Close` ayni hatayla patliyor (A4 FAIL).
    - DUZELTME SONRASI: hata atilir ama PageCount DEGISMEZ ve depo temiz
      kapanir.

  KONTROLLER:
    A1 depo acildi
    A2 buyume siniri asilinca istisna atti
    A3 istisnadan sonra PageCount DEGISMEDI (kirmizi olcek)
    A4 hata sonrasi depo temiz kapatilabildi
    B1-B3 yanlis pozitif kontrolu: gecerli yeni sayfa normal calisiyor }

{$mode delphi}{$H+}
uses
  {$IFDEF UNIX}cthreads,{$ENDIF}
  SysUtils, Classes, VDbPage, VDbPageStore, VDbSync;

const
  BUSY_MS = 200;
  { 1 TiB'i (VDB_MAX_DB_BYTES) asan ilk sayfa numarasi:
    (268435457 * 4096) = 1 TiB + 4096. }
  HUGE_PAGE = 268435456;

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
  Flush(Output);
end;

{ TESHIS: bu gecici yardimci, cikis neden gorunmedigini bulmak icin. }

{ GUVENLIK: bos/kok dizin REDDEDILIR; ayrica yalniz kendi veri dizinimizde
  calisir. Yalniz DOSYA siler; alt dizinlere dokunmaz. }
procedure WipeFiles(const D: string);
var
  sr: TSearchRec;
  d2: string;
begin
  d2 := ExcludeTrailingPathDelimiter(D);
  if (Length(d2) < 5) or (d2 = PathDelim) or (ExtractFileName(d2) = '') or
     (Pos('install_page_count', LowerCase(d2)) = 0) then
    raise Exception.Create('WipeFiles: tehlikeli dizin reddedildi: "' + D + '"');
  d2 := IncludeTrailingPathDelimiter(d2);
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

{ A: hata sonrasi defter kirlenmemeli. }
procedure RunFailLeak(const ADb, AP: string);
var
  B: TVDbPageStore;
  img: array[0..VDB_PAGE_SIZE - 1] of Byte;
  oldCount: LongWord;
  raised, closed: Boolean;
  msg: string;
begin
  if FileExists(ADb) then SysUtils.DeleteFile(ADb);
  B := TVDbPageStore.Create(ADb);
  try
    B.OpenEx(True, False, BUSY_MS);
    oldCount := B.PageCount;
    Chk(AP + '1 depo acildi', oldCount >= 1,
      'PageCount=' + IntToStr(oldCount));

    FillChar(img, SizeOf(img), 0);
    PageInit(PVdbPage(@img), HUGE_PAGE, VDB_PAGE_HEAP);

    raised := False;
    msg := '';
    try
      B.InstallPage(HUGE_PAGE, PVdbPage(@img), False);
    except
      on E: Exception do
      begin
        raised := True;
        msg := E.ClassName + ': ' + E.Message;
      end;
    end;
    Chk(AP + '2 buyume siniri asilinca istisna atti', raised, msg);

    { R-48'in cekirdegi: eskiden FPageCount := PageNo + 1 ONCE yapiliyordu. }
    Chk(AP + '3 istisnadan sonra PageCount DEGISMEDI',
      B.PageCount = oldCount,
      'beklenen=' + IntToStr(oldCount) + ' gercek=' + IntToStr(B.PageCount));

    { Kirlenmis FPageCount yuzunden Close/Flush de patlamamali. }
    closed := False;
    msg := '';
    try
      B.Close;
      closed := True;
    except
      on E: Exception do
        msg := E.ClassName + ': ' + E.Message;
    end;
    Chk(AP + '4 hata sonrasi depo temiz kapatilabildi', closed, msg);
  finally
    { Test temizligi: duzeltme oncesi Free yeniden atabilir; SONUC satiri
      basilabilsin diye yalniz burada yutulur. }
    try
      B.Free;
    except
      on E: Exception do ;
    end;
  end;
end;

{ C: SKILL23 §5 32/64 denetimi - VDB_MAX_PAGES tavan kontrolu.
  `InstallPage` yeni sayfa yolunda `ExtendFile`'daki `FPageCount >=
  VDB_MAX_PAGES` sinirini kontrol etmiyordu. AViewOnly yolunda dosya hic
  buyumedigi icin tavan asimi tek adimda gorulur: gelen sayfa numarasi
  VDB_MAX_PAGES olan istek KONTROLLU reddedilmeli, sayfa sayisi degismemeli. }
procedure RunPageLimit(const ADb, AP: string);
var
  B: TVDbPageStore;
  img: array[0..VDB_PAGE_SIZE - 1] of Byte;
  oldCount: LongWord;
  raised, closed: Boolean;
  msg: string;
begin
  if FileExists(ADb) then SysUtils.DeleteFile(ADb);
  B := TVDbPageStore.Create(ADb);
  try
    B.OpenEx(True, False, BUSY_MS);
    oldCount := B.PageCount;
    Chk(AP + '1 depo acildi', oldCount >= 1,
      'PageCount=' + IntToStr(oldCount));

    FillChar(img, SizeOf(img), 0);
    PageInit(PVdbPage(@img), VDB_MAX_PAGES, VDB_PAGE_HEAP);

    raised := False;
    msg := '';
    try
      B.InstallPage(VDB_MAX_PAGES, PVdbPage(@img), True);
    except
      on E: Exception do
      begin
        raised := True;
        msg := E.ClassName + ': ' + E.Message;
      end;
    end;
    Chk(AP + '2 VDB_MAX_PAGES tavan asiminda istisna atti', raised, msg);
    Chk(AP + '3 tavan asimindan sonra PageCount DEGISMEDI',
      B.PageCount = oldCount,
      'beklenen=' + IntToStr(oldCount) + ' gercek=' + IntToStr(B.PageCount));

    closed := False;
    msg := '';
    try
      B.Close;
      closed := True;
    except
      on E: Exception do
        msg := E.ClassName + ': ' + E.Message;
    end;
    Chk(AP + '4 tavan asimi sonrasi depo temiz kapatilabildi', closed, msg);
  finally
    try
      B.Free;
    except
      on E: Exception do ;
    end;
  end;
end;

{ B: yanlis pozitif kontrolu - gecerli yeni sayfa normal calismali. }
procedure RunPositive(const ADb, AP: string);
var
  B: TVDbPageStore;
  P: PVdbPage;
  img: array[0..VDB_PAGE_SIZE - 1] of Byte;
  newNo: LongWord;
  ok: Boolean;
begin
  if FileExists(ADb) then SysUtils.DeleteFile(ADb);
  B := TVDbPageStore.Create(ADb);
  try
    B.OpenEx(True, False, BUSY_MS);
    newNo := B.PageCount;

    FillChar(img, SizeOf(img), 0);
    PageInit(PVdbPage(@img), newNo, VDB_PAGE_HEAP);
    B.InstallPage(newNo, PVdbPage(@img), False);
    Chk(AP + '1 gecerli yeni sayfa kuruldu', True,
      'pno=' + IntToStr(newNo));
    Chk(AP + '2 PageCount bir artti', B.PageCount = newNo + 1,
      'beklenen=' + IntToStr(newNo + 1) +
      ' gercek=' + IntToStr(B.PageCount));

    ok := B.GetPage(newNo, P);
    Chk(AP + '3 yeni sayfa okunabiliyor ve basligi dogru',
      ok and (P <> nil) and (PageNoOf(P) = newNo),
      'pno=' + IntToStr(PageNoOf(P)));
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
    GDir := IncludeTrailingPathDelimiter(GetCurrentDir) + 'install_page_count_data';
  GDir := IncludeTrailingPathDelimiter(GDir);
  if (Length(GDir) < 7) or (GDir = PathDelim) then
  begin
    WriteLn('GUVENLIK: tehlikeli calisma dizini: "', GDir, '"');
    Halt(2);
  end;
  WriteLn('CALISMA DIZINI: ', GDir);
  Flush(Output);
  WipeFiles(GDir);
  ForceDirectories(GDir);

  WriteLn('--- R-48: InstallPage sayfa sayisini buyumedan sonra yayinlamali ---');
  Flush(Output);
  try
    RunFailLeak(GDir + 'install_page_count_fail.odb', 'A');
    RunPositive(GDir + 'install_page_count_ok.odb', 'B');
    RunPageLimit(GDir + 'install_page_count_maxpages.odb', 'C');
  except
    on E: Exception do
    begin
      WriteLn('BEKLENMEYEN TEST HATASI: ', E.ClassName, ': ', E.Message);
      Inc(GFail);
    end;
  end;
  Flush(Output);

  WriteLn('SONUC: ', GPass, ' PASS, ', GFail, ' FAIL');
  if GFail > 0 then
    Halt(1);
end.
