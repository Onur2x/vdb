program stale_idx;
{ SKILL22 (P5) KALICI REGRESYON KAPISI — yabanci commit sonrasi oturum ici
  bellek indeksinin BAYAT kalmasi.

  OLCULEN HATA (P4 sonrasi acik bulgu, P4'ten ONCE de vardi):
    A oturumu indeksi isitir (`SELECT COUNT(*) FROM u WHERE g = 8` -> 600).
    B oturumu TEK SATIRLIK bir UPDATE yapip commit eder
    (`UPDATE u SET g = 1008 WHERE id = 3008`).
    A ayni indeksli sorguyu tekrarlar: indeks 0 satir, heap 300 satir.
    Yani indeksli okuma SESSIZ EKSIK SATIR dondurur; heap dogru.

  KOK NEDEN: okuma yolu once oturum ici skiplist'i (FSkipIdx) / dizi
  onbellegini (FMemIdx) kullaniyordu ve bunlarin HANGI heap durumuna ait
  oldugu tutulmuyordu. Disk agacinin damga guard'i yalniz disk agaci
  okundugunda devreye giriyordu; yabanci commit bellek kopyasini
  gecersiz kilmiyordu.

  DUZELTME (P5): `FMemStamp` (IdxKey -> `.gen` kapsam damgasi). Bellek
  kopyasi kuruldugunda/guncellendiginde damga yazilir; okuma yolunda
  (`TryGetIdxSource`, `TryGetMemIndex`) damga karsilastirilir, uyusmazsa
  oturum ici kopyalar atilir ve disk yolu (kendi damga guard'i ile) ya da
  yeniden insa devreye girer. Kendi commit'imiz damgayi tazeler.

  BU KAPI NEYI OLCER (zamanlama ESIGI YOK; yalniz dogruluk):
    S0  kurulum: 6000 satir, g = id mod 10 -> her sinif 600, ix_g kurulu
    S1  A isindiktan sonra B'nin TEK SATIRLIK commit'i: A'nin indeksli
        sayimi heap ile ayni (eski sinif 599, yeni sinif 1)
    S2  A yeniden isindiktan sonra B'nin TOPLU (>=BULK_MIN) commit'i:
        A'nin indeksli sayimi yine heap ile ayni
    S3  A'nin KENDI commit'i: damga tazelenir, sayim dogru kalir
    S4  kapat/ac: taze oturumda indeks == heap
    S5  sinif toplami = satir sayisi (cift/kayip girdi yok)
}
{$mode delphi}{$H+}
uses
  {$IFDEF UNIX}cthreads,{$ENDIF}
  SysUtils, Classes
  {$IFDEF WINDOWS}, Windows{$ENDIF}
  , VDbFactory, VDbBackendApi, VDbBackendV3, VDbTable, VDbSql, VDbErr;

const
  N_ROWS = 6000;
  BATCH = 200;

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
  Flush(Output);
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

type
  TEnv = record
    Be: IVdbBackend;
    Tb: TVTableDb;
    Sq: TVSql;
  end;

procedure OpenEnv(const ADir: string; out R: TEnv);
begin
  R.Be := TVdbBackendV3.Create(IncludeTrailingPathDelimiter(ADir) + 't.odb');
  R.Be.DurableOnFlush := False;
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

procedure BulkInsert(E: TEnv; AFrom, ATo: Integer);
var
  i, k: Integer;
  b: string;
begin
  Run(E, 'BEGIN');
  b := '';
  k := 0;
  for i := AFrom to ATo do
  begin
    if b <> '' then b := b + ',';
    b := b + Format('(%d,%d,%d)', [i, i mod 10, i]);
    Inc(k);
    if (k = BATCH) or (i = ATo) then
    begin
      Run(E, 'INSERT INTO u VALUES ' + b);
      b := '';
      k := 0;
    end;
  end;
  Run(E, 'COMMIT');
end;

function HeapCountG(E: TEnv; AG: Integer): Integer;
var
  r: TSqlResult;
  i: Integer;
begin
  Result := 0;
  r := E.Sq.Exec('SELECT g FROM u');
  for i := 0 to Length(r.Rows) - 1 do
    if Length(r.Rows[i]) > 0 then
      if StrToIntDef(Trim(r.Rows[i][0]), -999) = AG then
        Inc(Result);
end;

{ Indeksli sayim == heap sayimi (ve beklenen, verilirse). }
procedure ChkIdxVsHeap(E: TEnv; const AEtiket: string; AG, AExpect: Integer);
var
  idx, hp: Integer;
begin
  idx := Qi(E, 'SELECT COUNT(*) FROM u WHERE g = ' + IntToStr(AG));
  hp := HeapCountG(E, AG);
  Chk(AEtiket + ' g=' + IntToStr(AG) + ' indeks=heap',
    (idx = hp) and ((AExpect < 0) or (idx = AExpect)),
    'indeks=' + IntToStr(idx) + ' heap=' + IntToStr(hp) +
    ' beklenen=' + IntToStr(AExpect));
end;

{ HEAP'te gorunen HER g degeri icin indeksli sayim toplanir; toplam satir
  sayisina esit olmali. Sabit bir sinif listesi varsayilmaz: bu kapida
  satirlar bilerek 0..9 disina tasiniyor (g = 107, 203) ve sabit liste
  kullanmak testi yanlis kirardi. }
procedure ChkSum(E: TEnv; const AEtiket: string; AExpectTotal: Integer);
var
  r: TSqlResult;
  gs: TStringList;
  i, s, total, n: Integer;
begin
  total := Qi(E, 'SELECT COUNT(*) FROM u');
  r := E.Sq.Exec('SELECT g FROM u');
  gs := TStringList.Create;
  try
    gs.Sorted := True;
    gs.Duplicates := dupIgnore;
    for i := 0 to Length(r.Rows) - 1 do
      if Length(r.Rows[i]) > 0 then
        gs.Add(Trim(r.Rows[i][0]));
    s := 0;
    n := gs.Count;
    for i := 0 to gs.Count - 1 do
      s := s + Qi(E, 'SELECT COUNT(*) FROM u WHERE g = ' + gs[i]);
  finally
    gs.Free;
  end;
  Chk(AEtiket + ' tum siniflarin indeks toplami = heap',
    (s = total) and (total = AExpectTotal),
    'toplam_indeks=' + IntToStr(s) + ' heap=' + IntToStr(total) +
    ' sinif_sayisi=' + IntToStr(n) + ' beklenen=' + IntToStr(AExpectTotal));
end;

var
  A, B, C: TEnv;
begin
  GDir := IncludeTrailingPathDelimiter(ExtractFilePath(ParamStr(0)) + 'tmp');
  Wipe(GDir);

  WriteLn('== S0 kurulum');
  OpenEnv(GDir, A);
  Run(A, 'CREATE TABLE u (id INTEGER PRIMARY KEY, g INTEGER, v INTEGER)');
  Run(A, 'CREATE INDEX ix_u_g ON u (g)');
  BulkInsert(A, 1, N_ROWS);
  Chk('S0a satir sayisi', Qi(A, 'SELECT COUNT(*) FROM u') = N_ROWS,
    'sayim=' + IntToStr(Qi(A, 'SELECT COUNT(*) FROM u')));
  ChkIdxVsHeap(A, 'S0b', 7, 600);
  ChkSum(A, 'S0c', N_ROWS);

  WriteLn('== S1 yabanci TEK SATIRLIK commit (artimsal yol)');
  OpenEnv(GDir, B);
  ChkIdxVsHeap(A, 'S1a A isinma', 7, 600);
  Run(B, 'UPDATE u SET g = 107 WHERE id = 7');
  { A'nin bellek indeksi artik BAYAT: dogru davranis tazelemek. }
  ChkIdxVsHeap(A, 'S1b eski sinif', 7, 599);
  ChkIdxVsHeap(A, 'S1c yeni sinif', 107, 1);
  Chk('S1d PK nokta okumasi', Qi(A, 'SELECT v FROM u WHERE id = 7') = 7,
    'v=' + Q(A, 'SELECT v FROM u WHERE id = 7'));
  ChkSum(A, 'S1e', N_ROWS);
  CloseEnv(B);

  WriteLn('== S2 yabanci TOPLU commit (BULK_MIN ustu)');
  OpenEnv(GDir, B);
  ChkIdxVsHeap(A, 'S2a A isinma', 3, 600);
  { 3000 satiri baska sinifa tasi: toplu yeniden insa yolu. }
  Run(B, 'UPDATE u SET g = 203 WHERE id <= 3000');
  ChkIdxVsHeap(A, 'S2b eski sinif', 3, -1);
  ChkIdxVsHeap(A, 'S2c yeni sinif', 203, 3000);
  Chk('S2d eski sinif gercekten azaldi',
    Qi(A, 'SELECT COUNT(*) FROM u WHERE g = 3') < 600,
    'g=3=' + Q(A, 'SELECT COUNT(*) FROM u WHERE g = 3'));
  ChkSum(A, 'S2e', N_ROWS);
  CloseEnv(B);

  WriteLn('== S3 A''nin KENDI commit''i (damga tazelenir)');
  ChkIdxVsHeap(A, 'S3a once', 203, 3000);
  Run(A, 'BEGIN');
  Run(A, 'UPDATE u SET v = v + 1 WHERE id <= 1000');
  Run(A, 'COMMIT');
  ChkIdxVsHeap(A, 'S3b sonra', 203, 3000);
  ChkIdxVsHeap(A, 'S3c diger sinif', 7, 300);
  ChkSum(A, 'S3d', N_ROWS);
  CloseEnv(A);

  WriteLn('== S4 kapat/ac (taze oturum)');
  OpenEnv(GDir, C);
  ChkIdxVsHeap(C, 'S4a', 203, 3000);
  ChkIdxVsHeap(C, 'S4b', 107, 0);
  Chk('S4c satir sayisi', Qi(C, 'SELECT COUNT(*) FROM u') = N_ROWS,
    'sayim=' + IntToStr(Qi(C, 'SELECT COUNT(*) FROM u')));
  ChkIdxVsHeap(C, 'S4d siniflar', 7, 300);

  WriteLn('== S5 sinif toplami');
  ChkSum(C, 'S5', N_ROWS);
  CloseEnv(C);

  WriteLn;
  WriteLn('SONUC: ', GPass, ' PASS, ', GFail, ' FAIL');
  if GFail > 0 then
    Halt(1);
end.
