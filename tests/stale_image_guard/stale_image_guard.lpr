program stale_image_guard;
{ SKILL9 (Fix 9n) - BAYAT WAL IMAJI / TEMIZ CERCEVE KAPISI.

  Olculen sessiz kayip (main_4, soak_phased): yazici 97934 satir commit
  etti, taze salt-okunur oturum 97898 satir gordu; 36 satir (tek sayfa)
  ARADAN kayboldu, son satir yerindeydi. Mekanizma: yerlesik TEMIZ
  cerceve diskte DAHA YENI bir imaj tasirken WAL govdesinde (budanmamis,
  header geride) AYNI sayfanin DAHA ESKI imaji duruyordu. Eski kod temiz
  cercevenin uzerine gelen her imaji kabul ediyordu; sayfa diske geri
  yazilinca aradaki commit'lerin satirlari sessizce silindi.

  Kapi (sayfa LSN MONOTON): gecerli iki VDbPage imajindan KUCUK LSN'li
  gelen imaj ATILIR; BUYUK LSN'li gelen imaj kabul edilir. Hem yerlesik
  (temiz) cerceve hem de yerlesik olmayan (StaleOnDisk) yol denenir.

  Kullanicinin gercek DB dosyalarina dokunulmaz; izole tmp dizini. }

{$mode delphi}{$H+}

uses
  SysUtils, Classes,
  VDbPage, VDbPageStore;

const
  MARK_A = 'AAA-yeni-imaj';
  MARK_B = 'BBB-daha-yeni';
  MARK_X = 'XXX-eski-wal';

var
  GPass, GFail: Integer;
  GDir: string;
  GPath: string;

procedure Chk(const AName: string; AOk: Boolean; const ADetail: string);
begin
  if AOk then
  begin
    Inc(GPass);
    WriteLn('PASS ', AName, ' - ', ADetail);
  end
  else
  begin
    Inc(GFail);
    WriteLn('FAIL ', AName, ' - ', ADetail);
  end;
  Flush(Output);
end;

procedure WipeDir(const ADir: string);
var
  sr: TSearchRec;
  d: string;
begin
  ForceDirectories(ADir);
  d := IncludeTrailingPathDelimiter(ADir);
  if FindFirst(d + '*', faAnyFile, sr) = 0 then
  begin
    repeat
      if (sr.Name <> '.') and (sr.Name <> '..') then
      begin
        if (sr.Attr and faDirectory) <> 0 then
          WipeDir(d + sr.Name)
        else
          SysUtils.DeleteFile(d + sr.Name);
      end;
    until FindNext(sr) <> 0;
    FindClose(sr);
  end;
end;

{ Tek hucreli, verilen LSN damgali gecerli bir VDbPage imaji uretir. }
procedure MakeImage(out Img: TVDbPageBuf; APageNo: LongWord;
  const AMark: string; ALsn: LongWord);
var
  P: PVdbPage;
  slot: Integer;
begin
  FillChar(Img, SizeOf(Img), 0);
  P := @Img;
  PageInit(P, APageNo, VDB_PAGE_HEAP);
  PageInsertCell(P, AMark[1], Length(AMark), slot);
  PageHdr(P)^.LSN := ALsn;
  PageSeal(P);
end;

{ Yerlesik/bayat imajda ilk hucrenin metni ve sayfa LSN'i. }
procedure ReadMark(AStore: TVdbPageStore; APageNo: LongWord;
  out AMark: string; out ALsn: LongWord);
var
  P: PVdbPage;
  d: PByte;
  n: Integer;
begin
  AMark := '';
  ALsn := 0;
  if not AStore.GetRawPage(APageNo, P) then Exit;
  try
    ALsn := PageHdr(P)^.LSN;
    if PageGetCell(P, 0, d, n) then
    begin
      SetLength(AMark, n);
      if n > 0 then Move(d^, AMark[1], n);
    end;
  finally
    AStore.Release(APageNo, False);
  end;
end;

var
  S: TVdbPageStore;
  pno: LongWord;
  P: PVdbPage;
  slot: Integer;
  img, img2, img3: TVdbPageBuf;
  mark: string;
  lsn: LongWord;

begin
  GPass := 0;
  GFail := 0;
  GDir := IncludeTrailingPathDelimiter(ExtractFilePath(ParamStr(0)) + 'tmp');
  WipeDir(GDir);
  GPath := GDir + 'veritabani.odb';

  { -- 1. Temel: LSN 100 imajli, TEMIZ yerlesik cerceve ----------------- }
  S := TVdbPageStore.Create(GPath);
  try
    S.Open(True);
    if not S.AllocPage(VDB_PAGE_HEAP, pno, P) then
      Chk('sayfa_ayrildi', False, 'AllocPage basarisiz');
    if not PageInsertCell(P, MARK_A[1], Length(MARK_A), slot) then
      Chk('hucre_eklendi', False, 'PageInsertCell basarisiz');
    { NOT: Release(Dirty=True) cerceve LSN'ini depo LSN'i (FLSN) ile
      damgalar; test damgasinin korunmasi icin depo LSN'i ONCE kurulur. }
    S.SetLSN(100);
    { Gorunum LSN'i de kurulur: aksi halde yeniden acilista diskteki
      daha yeni LSN'li imaj "bayat" sayilip EVdbPageStale verir. }
    S.SetViewLsn(100);
    S.Release(pno, True);
    S.Flush(True);
    Chk('temel_sayfa', pno >= 1, 'sayfa=' + IntToStr(pno));
    ReadMark(S, pno, mark, lsn);
    Chk('temel_icerik', (mark = MARK_A) and (lsn = 100),
      'mark=' + mark + ' lsn=' + IntToStr(lsn));

    { -- 2. YERLESIK TEMIZ cerceveye DAHA ESKI WAL imaji (LSN 50) ------- }
    MakeImage(img, pno, MARK_X, 50);
    S.InstallPage(pno, @img, False);
    ReadMark(S, pno, mark, lsn);
    Chk('yerlesik_eski_imaj_atildi', (mark = MARK_A) and (lsn = 100),
      'mark=' + mark + ' lsn=' + IntToStr(lsn) + ' (beklenen ' + MARK_A + '/100)');

    { Ayni eski imaj flush + yeniden acilis sonrasi da geri gelmemeli. }
    S.Flush(True);
    S.Close;
    S.Open(False);
    ReadMark(S, pno, mark, lsn);
    Chk('diskte_eski_imaj_yok', (mark = MARK_A) and (lsn = 100),
      'mark=' + mark + ' lsn=' + IntToStr(lsn));

    { -- 3. YERLESIK TEMIZ cerceveye DAHA YENI imaj (LSN 200) ----------- }
    MakeImage(img2, pno, MARK_B, 200);
    S.InstallPage(pno, @img2, False);
    ReadMark(S, pno, mark, lsn);
    Chk('yerlesik_yeni_imaj_kabul', (mark = MARK_B) and (lsn = 200),
      'mark=' + mark + ' lsn=' + IntToStr(lsn) + ' (beklenen ' + MARK_B + '/200)');
    S.SetLSN(200);
    S.SetViewLsn(200);
    S.Flush(True);

    { -- 4. YERLESIK OLMAYAN yol: eski imaj (LSN 150) diskteki 200'u ezmez }
    MakeImage(img3, pno, MARK_X, 150);
    S.DropCache;
    Chk('cerceve_atildi', not S.IsResident(pno), 'yerlesik=' + BoolToStr(S.IsResident(pno), True));
    S.InstallPage(pno, @img3, False);
    ReadMark(S, pno, mark, lsn);
    Chk('diskteki_yeni_imaj_korundu', (mark = MARK_B) and (lsn = 200),
      'mark=' + mark + ' lsn=' + IntToStr(lsn) + ' (beklenen ' + MARK_B + '/200)');

    S.Flush(True);
    S.Close;
    S.Open(False);
    ReadMark(S, pno, mark, lsn);
    Chk('yeniden_acilis_tutarli', (mark = MARK_B) and (lsn = 200),
      'mark=' + mark + ' lsn=' + IntToStr(lsn));

    S.Close;
  finally
    S := nil;
  end;

  WriteLn('SONUC stale_image_guard PASS=', GPass, ' FAIL=', GFail);
  Flush(Output);
  Halt(GFail);
end.
