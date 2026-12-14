program close_path;
{ SKILL22 P3 KALICI REGRESYON KAPISI — kapanis (close) sozlesmesi.

  OLCULEN DURUM (build/s9/p3_probe, 100k satir, tek tx + ikincil indeks):
    close toplam ~72 ms (SQLite ~1,5 ms):
      WAL kurtarma (checkpoint)  ~21-26 ms
      kirli sayfa flush          ~8-9 ms
      WAL govdesini budama      ~5-7 ms
      yan dosya silme (.dix/.wal) ~6 ms
      tablo yikimi (bellek)      ~18-22 ms
    Yani tek bir "hata" yok; maliyet GERCEK isin toplamindan geliyor.
    Bu turda yapilan tek guvenli duzeltme: WAL tarama dongusundeki
    `FStream.Size` cagrisi kare basina bir seek sistem cagrisi uretiyordu
    (1164 kare -> olculen ~3 ms). Boy bir kez okunuyor.

  BU KAPI NEYI DOGRULAR (zamanlama ESIGI YOK; dosya boyu/icerik/sayim):
    K0  fikstur: 20000 satir + ikincil indeks yazildi, WAL GOVDESI var
        (kapanis oncesi .wal > 4096 bayt) -> asagidaki "govde budandi"
        kontrolu anlamli olsun.
    K1  kapanis sonrasi WAL govdesi BUDANDI (.wal yok ya da tam olarak
        bir baslik sayfasi). "Tek dosya" sozlesmesi.
    K2  yeniden acilista satir sayisi korunur (kalicilik).
    K3  indeksli COUNT heap sayimiyla ayni (indeks kapanistan sag cikti).
    K4  PK nokta okumasi dogru.
    K5  ikinci kapat/ac cevrimi: sayim degismez, WAL yine bos.
    K6  yeniden acilista YENI yazim calisir (eski tutamak/kilit kalinti
        birakmadi): +100 satir, kapat, ac -> 20100.
    K7  DELETE + kapat + ac: 15100 satir, indeks g=3 sayimi heap ile ayni.
    K8  kapanis sonrasi calisma dizininde `.tmp` kalinti yok ve `.odb` var.
}
{$mode delphi}{$H+}
uses
  {$IFDEF UNIX}cthreads,{$ENDIF}
  SysUtils, Classes
  {$IFDEF WINDOWS}, Windows{$ENDIF}
  , VDbFactory, VDbBackendApi, VDbBackendV3, VDbTable, VDbSql, VDbErr;

const
  N_ROWS = 20000;
  PAGE_SIZE_EXPECT = 4096;

type
  TEnv = record
    Be: IVdbBackend;
    Tb: TVTableDb;
    Sq: TVSql;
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
  if SysUtils.FindFirst(d2 + '*', faAnyFile, sr) = 0 then
  begin
    repeat
      if (sr.Name <> '.') and (sr.Name <> '..') then
        SysUtils.DeleteFile(d2 + sr.Name);
    until SysUtils.FindNext(sr) <> 0;
    SysUtils.FindClose(sr);
  end;
end;

function FileBytes(const APath: string): Int64;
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

procedure OpenEnv(const ADir: string; ADurable: Boolean; out R: TEnv);
begin
  R.Be := TVdbBackendV3.Create(IncludeTrailingPathDelimiter(ADir) + 't.odb');
  R.Be.DurableOnFlush := ADurable;
  R.Tb := TVTableDb.CreateBackend(R.Be);
  R.Tb.Open(ADir);
  R.Sq := TVSql.Create(R.Tb);
end;

procedure CloseEnv(var E: TEnv);
begin
  FreeAndNil(E.Sq);
  FreeAndNil(E.Tb);
  E.Be := nil;
end;

procedure Run(E: TEnv; const ASql: string);
begin
  E.Sq.Exec(ASql);
end;

function Q(E: TEnv; const ASql: string): string;
var
  r: TSqlResult;
begin
  r := E.Sq.Exec(ASql);
  if (Length(r.Rows) = 0) or (Length(r.Rows[0]) = 0) then Exit('<bos>');
  Result := Trim(r.Rows[0][0]);
end;

function Qi(E: TEnv; const ASql: string): Integer;
begin
  Result := StrToIntDef(Q(E, ASql), -1);
end;

procedure BuildFixture(const ADir: string; const E: TEnv);
var
  i, k: Integer;
  b: string;
begin
  Run(E, 'CREATE TABLE c (id INTEGER PRIMARY KEY, g INTEGER, v TEXT)');
  Run(E, 'BEGIN');
  k := 0;
  b := '';
  for i := 0 to N_ROWS - 1 do
  begin
    if k = 0 then
      b := 'INSERT INTO c (id, g, v) VALUES '
    else
      b := b + ',';
    b := b + '(' + IntToStr(i) + ',' + IntToStr(i mod 10) + ',''row-' +
      IntToStr(i) + ''')';
    Inc(k);
    if k = 500 then
    begin
      Run(E, b);
      k := 0;
      b := '';
    end;
  end;
  if k > 0 then Run(E, b);
  Run(E, 'COMMIT');
  Run(E, 'CREATE INDEX cg ON c(g)');
end;

function WalBody(const ADir: string): Int64;
begin
  Result := FileBytes(IncludeTrailingPathDelimiter(ADir) + 't.odb.wal');
end;

function HasTmp(const ADir: string): Boolean;
var
  sr: TSearchRec;
begin
  Result := False;
  if SysUtils.FindFirst(IncludeTrailingPathDelimiter(ADir) + '*.tmp',
    faAnyFile, sr) = 0 then
  begin
    Result := True;
    SysUtils.FindClose(sr);
  end;
end;

{ Indeksli COUNT ile heap'ten sayim ayni mi (indeks kapanistan sonra
  bozulmadi mi). Heap tarafi SQL alt sorgu yerine satirlari tek tek
  okuyup Pascal'da sayar: turetilmis tablo bu motorda desteklenmiyor. }
function HeapCountG(E: TEnv; AG: Integer): Integer;
var
  r: TSqlResult;
  i: Integer;
begin
  Result := 0;
  r := E.Sq.Exec('SELECT g FROM c');
  for i := 0 to High(r.Rows) do
  begin
    if Length(r.Rows[i]) = 0 then Continue;
    if StrToIntDef(Trim(r.Rows[i][0]), -999) = AG then Inc(Result);
  end;
end;

function IndexMatchesHeap(E: TEnv; AExpect: Integer): Boolean;
var
  heap: Integer;
begin
  heap := Qi(E, 'SELECT COUNT(*) FROM c');
  Result := (heap = AExpect) and
            (Qi(E, 'SELECT COUNT(*) FROM c WHERE g = 3') = HeapCountG(E, 3));
end;

var
  E: TEnv;
  walBefore, walAfter: Int64;
  i, k: Integer;
  b: string;

begin
  GPass := 0;
  GFail := 0;
  GDir := GetTempDir + 'vdb_closepath_' + IntToStr(GetProcessID);
  GDb := IncludeTrailingPathDelimiter(GDir) + 't.odb';
  Wipe(GDir);

  { --- K0: fikstur + WAL govdesi gercekten var --- }
  OpenEnv(GDir, False, E);
  try
    BuildFixture(GDir, E);
    Chk('K0a satir sayisi', Qi(E, 'SELECT COUNT(*) FROM c') = N_ROWS);
    walBefore := WalBody(GDir);
    Chk('K0b kapanis oncesi WAL govdesi', walBefore > PAGE_SIZE_EXPECT,
      'wal=' + IntToStr(walBefore));
  finally
    CloseEnv(E);
  end;

  { --- K1: kapanis WAL govdesini budadi --- }
  walAfter := WalBody(GDir);
  Chk('K1 kapanis sonrasi WAL bos', walAfter <= PAGE_SIZE_EXPECT,
    'wal=' + IntToStr(walAfter));

  { --- K2/K3/K4: kalicilik, indeks, nokta okuma --- }
  OpenEnv(GDir, False, E);
  try
    Chk('K2 yeniden acilis satir sayisi', Qi(E, 'SELECT COUNT(*) FROM c') = N_ROWS);
    Chk('K3 indeks kapanistan sag cikti', IndexMatchesHeap(E, N_ROWS));
    Chk('K3b indeksli g=7 sayimi', Qi(E, 'SELECT COUNT(*) FROM c WHERE g = 7') = 2000,
      'g7=' + IntToStr(Qi(E, 'SELECT COUNT(*) FROM c WHERE g = 7')));
    Chk('K4 PK nokta okumasi',
      Q(E, 'SELECT v FROM c WHERE id = 12345') = 'row-12345',
      Q(E, 'SELECT v FROM c WHERE id = 12345'));
  finally
    CloseEnv(E);
  end;

  { --- K5: ikinci cevrim --- }
  OpenEnv(GDir, False, E);
  try
    Chk('K5a ikinci acilis satir sayisi', Qi(E, 'SELECT COUNT(*) FROM c') = N_ROWS);
  finally
    CloseEnv(E);
  end;
  Chk('K5b ikinci kapanis WAL bos', WalBody(GDir) <= PAGE_SIZE_EXPECT,
    'wal=' + IntToStr(WalBody(GDir)));

  { --- K6: yeniden acilista yeni yazim --- }
  OpenEnv(GDir, False, E);
  try
    Run(E, 'BEGIN');
    k := 0;
    b := '';
    for i := N_ROWS to N_ROWS + 99 do
    begin
      if k = 0 then
        b := 'INSERT INTO c (id, g, v) VALUES '
      else
        b := b + ',';
      b := b + '(' + IntToStr(i) + ',' + IntToStr(i mod 10) + ',''new-' +
        IntToStr(i) + ''')';
      Inc(k);
    end;
    Run(E, b);
    Run(E, 'COMMIT');
    Chk('K6a yeni yazim sonrasi sayim', Qi(E, 'SELECT COUNT(*) FROM c') = N_ROWS + 100);
  finally
    CloseEnv(E);
  end;
  OpenEnv(GDir, False, E);
  try
    Chk('K6b yeni yazim kalici', Qi(E, 'SELECT COUNT(*) FROM c') = N_ROWS + 100);
  finally
    CloseEnv(E);
  end;

  { --- K7: DELETE + kapat/ac --- }
  OpenEnv(GDir, False, E);
  try
    Run(E, 'DELETE FROM c WHERE id < 5000');
    Chk('K7a DELETE sonrasi sayim', Qi(E, 'SELECT COUNT(*) FROM c') = N_ROWS + 100 - 5000);
  finally
    CloseEnv(E);
  end;
  OpenEnv(GDir, False, E);
  try
    Chk('K7b DELETE kalici', Qi(E, 'SELECT COUNT(*) FROM c') = N_ROWS + 100 - 5000,
      IntToStr(Qi(E, 'SELECT COUNT(*) FROM c')));
    Chk('K7c DELETE sonrasi indeks/heap tutarli',
      IndexMatchesHeap(E, N_ROWS + 100 - 5000));
  finally
    CloseEnv(E);
  end;

  { --- K8: kalinti yok --- }
  Chk('K8a kalinti .tmp yok', not HasTmp(GDir));
  Chk('K8b veri dosyasi var', FileBytes(GDb) > 0,
    'db=' + IntToStr(FileBytes(GDb)));
  Chk('K8c son kapanista WAL bos', WalBody(GDir) <= PAGE_SIZE_EXPECT,
    'wal=' + IntToStr(WalBody(GDir)));

  WriteLn('SONUC: ', GPass, ' PASS, ', GFail, ' FAIL');
  if GFail > 0 then
    Halt(1);
end.
