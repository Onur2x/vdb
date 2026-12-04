program prefetch_integrity;
{ R-52 KALICI REGRESYON KAPISI - "on-okuma (prefetch) sayfa imaji
  butunluk denetimini atliyor".

  OLCULEN GERCEK KUSUR: `PrefetchWindow` sayfalari AYRI ve KILITSIZ bir
  handle ile okur (baska surec ayni anda yazabilir -> torn imaj). Okunan
  imaj `TryPrefetched` icinde dogrudan onbellege konuyor; normal yolda
  cagrilan `CheckReadImage` (sihirli sayi + basliktaki PageNo + CRC)
  ATLANIYOR. Sonuc: yanlis sayfaya ait gecerli bir imaj, istenen sayfa
  olarak oturuma girer; `GetPage` bunu "basarili" sayar.

  BU KAPI NE YAPAR (yaris yok, deterministik):
    - Depoda 12 canli heap sayfasi olusturur.
    - Saglam bir sayfanin (A) TAM disk imajini baska iki sayfanin (B, C)
      uzerine kopyalar. Boylece imaj CRC bakimindan GECERLI, ama
      basligindaki PageNo yanlistir.
    - Onbellegi bosaltilmis depoyu yeniden acar, on-okumayi ZORLAR ve
      B/C sayfalarini okur.
    - DUZELTME ONCESI: prefetch yolu denetim yapmadigi icin okuma
      basarili doner (S4/S5 FAIL).
    - DUZELTME SONRASI: `TryPrefetched` imaji reddeder; kilitli normal
      yol ayni imaji okuyup `ecCorrupt` ("yanlis sayfa imaji") verir
      (S4/S5 PASS).

  KONTROLLER:
    S1 depo acildi, sayfa sayisi beklenen aralikta
    S2 on-okuma gercekten calisti (prefetch sayaci arttı)
    S3 saglam kaynak sayfa A okunabiliyor ve basligi A diyor
    S4 GetPage(B) bozuk imaji REDDEDIYOR
    S5 GetRawPage(C) de bozuk imaji REDDEDIYOR (Dogrula=False bile) }

{$mode delphi}{$H+}
uses
  {$IFDEF UNIX}cthreads,{$ENDIF}
  SysUtils, Classes, VDbPage, VDbPageStore, VDbSync;

const
  BUSY_MS = 200;
  PAGES = 12;

var
  GDir, GDb: string;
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
end;

{ GUVENLIK: bos/kok dizin REDDEDILIR; ayrica yalniz kendi veri dizinimizde
  calisir. Yalniz DOSYA siler; alt dizinlere dokunmaz. }
procedure WipeFiles(const D: string);
var
  sr: TSearchRec;
  d2: string;
begin
  d2 := ExcludeTrailingPathDelimiter(D);
  if (Length(d2) < 5) or (d2 = PathDelim) or (ExtractFileName(d2) = '') or
     (Pos('prefetch_integrity', LowerCase(d2)) = 0) then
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

{ 12 canli heap sayfasi olusturur; sayfalar freelist'e DONMEZ. }
procedure BuildStore(const ADb: string);
var
  B: TVDbPageStore;
  P: PVdbPage;
  i: Integer;
begin
  if FileExists(ADb) then SysUtils.DeleteFile(ADb);
  B := TVDbPageStore.Create(ADb);
  try
    B.OpenEx(True, False, BUSY_MS);
    for i := 0 to PAGES - 1 do
    begin
      B.AllocPage(VDB_PAGE_HEAP, GPages[i], P);
      PageInit(P, GPages[i], VDB_PAGE_HEAP);
      B.Release(GPages[i], True);  { cerceveyi KIRLI birak: Flush diske yazsin }
      Chk('B' + IntToStr(i) + ' sayfa ayrildi', GPages[i] > 0,
        'pno=' + IntToStr(GPages[i]));
    end;
    B.Flush(False);
    B.Close;
  finally
    B.Free;
  end;
end;

{ SrcPage'in TAM disk imajini DstPage'in uzerine yazar. Imaj CRC bakimindan
  gecerlidir (kopya), ancak basligindaki PageNo yanlistir. }
procedure CopyPage(const ADb: string; ASrcPage, ADstPage: LongWord);
var
  S: TFileStream;
  buf: array[0..VDB_PAGE_SIZE - 1] of Byte;
begin
  S := TFileStream.Create(ADb, fmOpenReadWrite or fmShareDenyNone);
  try
    S.Position := Int64(ASrcPage) * VDB_PAGE_SIZE;
    if S.Read(buf, VDB_PAGE_SIZE) <> VDB_PAGE_SIZE then
      raise Exception.Create('kaynak sayfa okunamadi');
    S.Position := Int64(ADstPage) * VDB_PAGE_SIZE;
    S.WriteBuffer(buf, VDB_PAGE_SIZE);
  finally
    S.Free;
  end;
end;

{ Istisna ATILDIYSA True doner (ad: TryGet -> "raised"). AOk, cagrinin
  normal donus degeri; hata halinde False kalir. }
function TryGet(AB: TVDbPageStore; APageNo: LongWord; ARaw: Boolean;
  out AMsg: string; out AOk: Boolean): Boolean;
var
  P: PVdbPage;
begin
  Result := False;
  AMsg := '';
  AOk := False;
  try
    if ARaw then
      AOk := AB.GetRawPage(APageNo, P)
    else
      AOk := AB.GetPage(APageNo, P);
  except
    on E: Exception do
    begin
      Result := True;
      AMsg := E.ClassName + ': ' + E.Message;
    end;
  end;
end;

var
  A, BPage, CPage: LongWord;
  B: TVDbPageStore;
  P: PVdbPage;
  ok, raised: Boolean;
  msg: string;
begin
  GPass := 0;
  GFail := 0;
  if ParamCount >= 1 then
    GDir := ParamStr(1)
  else
    GDir := IncludeTrailingPathDelimiter(GetCurrentDir) + 'prefetch_integrity_data';
  GDir := IncludeTrailingPathDelimiter(GDir);
  if (Length(GDir) < 7) or (GDir = PathDelim) then
  begin
    WriteLn('GUVENLIK: tehlikeli calisma dizini: "', GDir, '"');
    Halt(2);
  end;
  WriteLn('CALISMA DIZINI: ', GDir);
  WipeFiles(GDir);
  ForceDirectories(GDir);
  GDb := GDir + 'prefetch.odb';

  WriteLn('--- R-52: on-okuma imaji butunluk denetiminden gecmeli ---');
  BuildStore(GDb);

  A := GPages[3];
  BPage := GPages[9];
  CPage := GPages[11];
  WriteLn('A=', A, ' B=', BPage, ' C=', CPage);
  CopyPage(GDb, A, BPage);
  CopyPage(GDb, A, CPage);

  B := TVDbPageStore.Create(GDb);
  try
    B.OpenEx(False, False, BUSY_MS);
    Chk('S1 depo yeniden acildi', B.PageCount > 10,
      'PageCount=' + IntToStr(B.PageCount));

    B.AcquireRead;
    try
      B.PrefetchForce := True;
      B.PrefetchWindow(1, B.PageCount - 1, nil, 0);
      Chk('S2 on-okuma calisti', B.PrefetchedPages > 0,
        'pages=' + IntToStr(B.PrefetchedPages) +
        ' windows=' + IntToStr(B.PrefetchWindows));

      { Saglam kaynak sayfa: on-okuma imaji GECERLI olmali. }
      ok := B.GetPage(A, P);
      Chk('S3 saglam sayfa A okundu', ok and (P <> nil) and
        (PageNoOf(P) = A), 'pno=' + IntToStr(PageNoOf(P)));

      { Yanlis PageNo'lu gecerli imaj: REDDEDILMELI. }
      raised := TryGet(B, BPage, False, msg, ok);
      Chk('S4 GetPage yanlis sayfa imajini reddetti',
        raised and (Pos('yanlis sayfa', LowerCase(msg)) > 0),
        'ok=' + BoolToStr(ok, True) + ' ' + msg);

      { Dogrula=False olsa bile imaj denetimi atlanmamali. }
      raised := TryGet(B, CPage, True, msg, ok);
      Chk('S5 GetRawPage yanlis sayfa imajini reddetti',
        raised and (Pos('yanlis sayfa', LowerCase(msg)) > 0),
        'ok=' + BoolToStr(ok, True) + ' ' + msg);
    finally
      B.ReleaseRead;
    end;
    B.Close;
  finally
    B.Free;
  end;

  WriteLn('SONUC: ', GPass, ' PASS, ', GFail, ' FAIL');
  if GFail > 0 then
    Halt(1);
end.
