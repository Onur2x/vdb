program wal_db_id;
{ SKILL22 §1 (P1-C) KALICI REGRESYON KAPISI — WAL veritabani kimligi.

  ARIZA (olculdu): 1M satir + DurableOnFlush=0, iki eszamanli yazici acilirken
  biri
    EVdbWal: WAL veritabani kimligi dogrulanamadi (veri dosyasi okunamadi)
  ile dusuyordu (bench_scale S8 FAIL). Veri kaybi yoktu; hata ACIKTI.

  KOK NEDEN: TVdbPageWal.DeriveDbId sabit 20 x 5 ms (~100 ms) bekliyordu ve
  bu bekleme YALNIZ okuma istisnasina uygulaniyordu. Dosya ACILIS hatasi
  (gecici paylasim kilidi) ve gecici KISA dosya hic yeniden denenmiyordu.
  Ayrica bekleme cagiranin BusyTimeout/BusyMs politikasini YOK SAYIYORDU;
  bench_scale S8 acilisi 5000 ms busy ile yapildigi halde kimlik okumasi
  100 ms sonra pes ediyordu.

  BU KAPI NEYI OLCER (hepsi GERCEK dosya uzerinde, taklit yok):
    W1 gecici dis kilidi (400 ms) + 5000 ms butce  -> basarili olmali
    W2 kilit yokken                                -> basarili olmali
    W3 KALICI bozuk DB basligi                     -> ACIK hata, beklemeden
    W4 butce dolar (300 ms butce, 1500 ms kilit)   -> ACIK hata, asmadan
    W5 yanlis WAL DB kimligi                       -> ACIK hata (kabul YOK)
    W6 kilit kalkinca yeniden deneme               -> basarili olmali
}
{$mode delphi}{$H+}
uses
  {$IFDEF UNIX}cthreads,{$ENDIF}
  SysUtils, Classes
  {$IFDEF WINDOWS}, Windows{$ENDIF}
  , VDbPageWal, VDbFactory, VDbBackendApi, VDbBackendV3, VDbTable, VDbSql;

const
  { WAL basligindaki DB kimligi ofseti (VDbPageWal.VDB_WAL_DBID). }
  WAL_DBID_OFF = 64;
  WAL_DBID_LEN = 16;

var
  GDir: string;
  GPass, GFail: Integer;

const
  { Windows'ta paylasimsiz acilis gercek bir kilit hatasi uretir; POSIX'te
    zorunlu paylasim kilidi yoktur, bu yuzden kilit senaryolari atlanir. }
  {$IFDEF WINDOWS}
  LockCapable = True;
  {$ELSE}
  LockCapable = False;
  {$ENDIF}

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

function FileLenOf(const APath: string): Int64;
var
  fs: TFileStream;
begin
  Result := 0;
  if not FileExists(APath) then Exit;
  fs := TFileStream.Create(APath, fmOpenRead or fmShareDenyNone);
  try
    Result := fs.Size;
  finally
    fs.Free;
  end;
end;

procedure CopyFileStrict(const ASrc, ADst: string);
var
  a, b: TFileStream;
begin
  SysUtils.DeleteFile(ADst);
  a := TFileStream.Create(ASrc, fmOpenRead or fmShareDenyNone);
  try
    b := TFileStream.Create(ADst, fmCreate);
    try
      b.CopyFrom(a, 0);
    finally
      b.Free;
    end;
  finally
    a.Free;
  end;
end;

procedure Wipe(const D: string);
var
  sr: TSearchRec;
  d2: string;
begin
  d2 := IncludeTrailingPathDelimiter(D);
  ForceDirectories(d2);
  if SysUtils.FindFirst(d2 + '*', faAnyFile, sr) = 0 then
  begin
    repeat
      if (sr.Name <> '.') and (sr.Name <> '..') then
        SysUtils.DeleteFile(d2 + sr.Name);
    until SysUtils.FindNext(sr) <> 0;
    SysUtils.FindClose(sr);
  end;
end;

{ Dosyayi INDEKS 0'dan itibaren verilen uzunlukta bayt-araligi kilidi ile
  tutar VE paylasimsiz (dwShareMode=0) acar; boylece ikinci acilis
  ERROR_SHARING_VIOLATION alir. Gercek "baska surec yaziyor" durumunun
  esdegeri; ayni niyeti tasiyan en sert bicim. }
type
  TBlocker = class(TThread)
  private
    FPath: string;
    FHoldMs: Integer;
    FHeld: Boolean;
  protected
    procedure Execute; override;
  public
    constructor Create(const APath: string; AHoldMs: Integer);
    property Held: Boolean read FHeld;
  end;

constructor TBlocker.Create(const APath: string; AHoldMs: Integer);
begin
  inherited Create(True);
  FPath := APath;
  FHoldMs := AHoldMs;
  FHeld := False;
  FreeOnTerminate := False;
  Start;
end;

procedure TBlocker.Execute;
var
  h: THandle;
begin
  {$IFDEF WINDOWS}
  h := CreateFileW(PWideChar(WideString(FPath)), GENERIC_READ or GENERIC_WRITE,
    0, nil, OPEN_EXISTING, FILE_ATTRIBUTE_NORMAL, 0);
  if h = INVALID_HANDLE_VALUE then
  begin
    WriteLn('BILGI kilitleyici dosyayi acamadi: ', SysErrorMessage(GetLastError));
    Exit;
  end;
  FHeld := True;
  Sleep(FHoldMs);
  CloseHandle(h);
  FHeld := False;
  {$ELSE}
  Sleep(FHoldMs);
  {$ENDIF}
end;

{ Gercek bir DB + WAL uretir, sonra ikisini baska bir dizine KOPYALAR.
  Kopyalama oturum ACIKKEN yapilir: temiz kapanis WAL'i buduyor. }
function MakeOne(const AName: string): string;
var
  A: IVdbBackend;
  Tb: TVTableDb;
  Sq: TVSql;
  i: Integer;
  p: string;
begin
  p := IncludeTrailingPathDelimiter(GDir) + AName + '.odb';
  { 1. asama: veritabani dosyasini YARAT (bu sirada .wal basligi kimliksiz
    yazilir; DB dosyasi henuz yok). Temiz kapanis .wal'i siler. }
  A := TVdbBackendV3.Create(p);
  Tb := TVTableDb.CreateBackend(A);
  Tb.Open(GDir);
  Sq := TVSql.Create(Tb);
  try
    Sq.Exec('CREATE TABLE tx (id INTEGER PRIMARY KEY, v TEXT)');
    for i := 1 to 40 do
    begin
      Sq.Exec('BEGIN');
      Sq.Exec('INSERT INTO tx (id, v) VALUES (' + IntToStr(i) + ', ''t'')');
      Sq.Exec('COMMIT');
    end;
  finally
    FreeAndNil(Sq);
    FreeAndNil(Tb);
    A := nil;
  end;

  { 2. asama: VAR OLAN dosyayi ac -> WAL basligi kimligi TASIR. Govde
    birakilir (checkpoint YOK), boylece kimlik dogrulamasi devreye girer. }
  A := nil;
  VdbOpen(p, A, False, False);
  Tb := TVTableDb.CreateBackend(A);
  Tb.Open(GDir);
  Sq := TVSql.Create(Tb);
  try
    for i := 101 to 105 do
    begin
      Sq.Exec('BEGIN');
      Sq.Exec('INSERT INTO tx (id, v) VALUES (' + IntToStr(i) + ', ''u'')');
      Sq.Exec('COMMIT');
    end;
    CopyFileStrict(p, IncludeTrailingPathDelimiter(GDir) + AName + '.fix.odb');
    CopyFileStrict(p + '.wal',
      IncludeTrailingPathDelimiter(GDir) + AName + '.fix.odb.wal');
  finally
    FreeAndNil(Sq);
    FreeAndNil(Tb);
    A := nil;
  end;
  Result := IncludeTrailingPathDelimiter(GDir) + AName + '.fix.odb';
end;

function TryOpenWal(const AWalPath: string; ABusyMs: Integer;
  out AErr: string; out AElapsedMs: Int64): Boolean;
var
  w: TVdbPageWal;
  t0: QWord;
begin
  AErr := '';
  Result := False;
  w := TVdbPageWal.Create(AWalPath);
  try
    w.SetBusyTimeoutMs(ABusyMs);
    t0 := GetTickCount64;
    try
      w.Open(False);
      Result := True;
    except
      on E: Exception do
        AErr := E.ClassName + ': ' + E.Message;
    end;
    AElapsedMs := Int64(GetTickCount64 - t0);
  finally
    w.Free;
  end;
end;

function DotPath(const AStem: string): string;
begin
  Result := IncludeTrailingPathDelimiter(GDir) + AStem;
end;

var
  dbp, bdb: string;
  wpath, err: string;
  el: Int64;
  blk: TBlocker;
  ok: Boolean;
  fs: TFileStream;
  b4: array[0..3] of Byte;
  junk: array[0..15] of Byte;
  i: Integer;
  t0: QWord;

begin
  GPass := 0;
  GFail := 0;
  GDir := GetTempDir + 'vdb_walid_' + IntToStr(GetProcessID);
  Wipe(GDir);
  try
    dbp := MakeOne('a');
    bdb := MakeOne('b');
    wpath := dbp + '.wal';
    Chk('W0 fikstur: DB ve WAL var',
      FileExists(dbp) and FileExists(wpath),
      'db=' + IntToStr(FileLenOf(dbp)) + ' wal=' + IntToStr(FileLenOf(wpath)));

    { --- W1: gecici DIS kilit + yeterli butce ------------------------------ }
    if LockCapable then
    begin
      blk := TBlocker.Create(dbp, 400);
      try
        t0 := GetTickCount64;
        while (not blk.Held) and (GetTickCount64 - t0 < 2000) do Sleep(1);
        ok := TryOpenWal(wpath, 5000, err, el);
        Chk('W1 400 ms gecici kilit + 5000 ms butce -> basarili', ok,
          'sure=' + IntToStr(el) + ' ms hata=[' + err + ']');
        Chk('W1 bekleme gercekten yasandi (>=300 ms)', el >= 300,
          'sure=' + IntToStr(el) + ' ms');
      finally
        blk.WaitFor;
        blk.Free;
      end;
    end
    else
      WriteLn('SKIP W1 platformda zorunlu paylasim kilidi yok (yalniz Windows)');;

    { --- W2: kilit yok ---------------------------------------------------- }
    ok := TryOpenWal(wpath, 5000, err, el);
    Chk('W2 kilit yokken basarili', ok, 'sure=' + IntToStr(el) + ' ms hata=[' +
      err + ']');

    { --- W3: KALICI bozuk DB basligi (magic) ------------------------------ }
    CopyFileStrict(dbp, DotPath('bozuk.odb'));
    CopyFileStrict(wpath, DotPath('bozuk.odb.wal'));
    fs := TFileStream.Create(DotPath('bozuk.odb'), fmOpenReadWrite);
    try
      FillChar(b4, SizeOf(b4), 0);
      fs.Position := 0;
      fs.WriteBuffer(b4, 4);
    finally
      fs.Free;
    end;
    ok := TryOpenWal(DotPath('bozuk.odb.wal'), 5000, err, el);
    Chk('W3 kalici bozuk baslik -> ACIK hata', (not ok) and (err <> ''),
      'sure=' + IntToStr(el) + ' ms hata=[' + err + ']');
    Chk('W3 kalici bozukluk BEKLETILMEDEN reddedildi (<1500 ms)', el < 1500,
      'sure=' + IntToStr(el) + ' ms');
    Chk('W3 hata mesaji kimlik/baslik diyor',
      (Pos('kimlig', LowerCase(err)) > 0) or (Pos('baslik', LowerCase(err)) > 0),
      '[' + err + ']');

    { --- W4: butce dolar (300 ms butce, 1500 ms kilit) -------------------- }
    if LockCapable then
    begin
      blk := TBlocker.Create(dbp, 1500);
      try
        t0 := GetTickCount64;
        while (not blk.Held) and (GetTickCount64 - t0 < 2000) do Sleep(1);
        ok := TryOpenWal(wpath, 300, err, el);
        Chk('W4 butce dolunca ACIK hata (sessiz gecis YOK)',
          (not ok) and (err <> ''), 'sure=' + IntToStr(el) + ' ms hata=[' + err + ']');
        Chk('W4 butce asilmadi (<1200 ms)', el < 1200,
          'sure=' + IntToStr(el) + ' ms');
      finally
        blk.WaitFor;
        blk.Free;
      end;
    end
    else
      WriteLn('SKIP W4 platformda zorunlu paylasim kilidi yok (yalniz Windows)');

    { --- W5: yanlis WAL DB kimligi ---------------------------------------- }
    { A'nin veritabani kopyasinin YARATILIS DAMGASI degistirilir (ayni yolda
      silinip yeniden yaratilan DB'nin esdegeri) ve A'nin WAL'i ile eslestirilir.
      Govde dolu oldugu icin ACIK hata beklenir; eski WAL uygulanmamali. }
    CopyFileStrict(dbp, DotPath('yanlis.odb'));
    fs := TFileStream.Create(DotPath('yanlis.odb'), fmOpenReadWrite);
    try
      fs.Position := 28;   { VDB_WAL_DB_CREATED: meta yaratilis damgasi }
      fs.ReadBuffer(junk, 8);
      junk[0] := Byte(junk[0] + 1);
      fs.Position := 28;
      fs.WriteBuffer(junk, 8);
    finally
      fs.Free;
    end;
    CopyFileStrict(wpath, DotPath('yanlis.odb.wal'));
    ok := TryOpenWal(DotPath('yanlis.odb.wal'), 5000, err, el);
    Chk('W5 yanlis WAL DB kimligi KABUL EDILMEDI', (not ok) and (err <> ''),
      'sure=' + IntToStr(el) + ' ms hata=[' + err + ']');

    { --- W6: kilit kalkinca ayni yol yeniden calisir ---------------------- }
    if LockCapable then
    begin
      blk := TBlocker.Create(dbp, 250);
      try
        t0 := GetTickCount64;
        while (not blk.Held) and (GetTickCount64 - t0 < 2000) do Sleep(1);
        ok := TryOpenWal(wpath, 3000, err, el);
        Chk('W6 kisa kilit altinda basarili', ok, 'sure=' + IntToStr(el) +
          ' ms hata=[' + err + ']');
      finally
        blk.WaitFor;
        blk.Free;
      end;
    end
    else
      WriteLn('SKIP W6 platformda zorunlu paylasim kilidi yok (yalniz Windows)');
    ok := TryOpenWal(wpath, 5000, err, el);
    Chk('W6 kilit kalktinca yeniden basarili', ok, 'hata=[' + err + ']');
  except
    on E: Exception do
    begin
      Inc(GFail);
      WriteLn('FAIL W0 beklenmeyen hata: ', E.ClassName, ': ', E.Message);
    end;
  end;
  WriteLn;
  WriteLn('SONUC: ', GPass, ' PASS, ', GFail, ' FAIL');
  if GFail > 0 then Halt(1);
end.
