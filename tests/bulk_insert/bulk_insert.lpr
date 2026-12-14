program bulk_insert;
{ SKILL22 (P2) KALICI REGRESYON KAPISI — toplu yazma (bulk INSERT/UPDATE).

  OLCULEN DURUM (build/s9/w2_probe, 100k satir, tek tx, bench semasi):
    P0  cok satirli INSERT, PK var ............. 85 us/satir
    P6  ayni INSERT, cakisma denetimi kapali ... 3,2 us/satir
    P5  ayni INSERT, PK + ikincil indeks ....... 160+ us/satir
        (zamanin ~8 s'i COMMIT -> PrepareDiskIdxCommit -> Tree.Insert)

  KOK NEDEN 1 (duzeltildi): VDbPageStore.LockLogOn HER `NoteL` cagrisinda
  GetEnvironmentVariable('VDB_LOCKLOG') + Trim yapiyordu (~18 us). NoteL
  sicak yolda, satir basina ~5 cagri -> ~90 us/satir. Yani teshis defteri
  kapaliyken bile bulk_insert maliyetinin TAMAMI ortam degiskeni sorgusuydu.
  Duzeltme: deger surec basina BIR KEZ cozulup onbellege alinir.

  KOK NEDEN 2 (duzeltildi, latent): VDbDiskIdx tampon dizileri her yeni
  sayfa/islem icin `SetLength(..., N+1)` ile buyuyordu = O(N^2) kopya.
  Artik kapasite ikiye katlanarak buyur (`FPageBufN/FPageBufCap` vb.).
  Bu, toplu indeks yaziminda binlerce sayfa acildiginda onemlidir.

  ACIK KALAN (bu kapinin kapsami DISI, OPEN_ISSUES P2): ikincil indekse
  toplu yazim hala her girdiyi tek tek `Tree.Insert` ile uyguluyor; her
  Insert yapragi string'lere cozup yeniden kodluyor (~68 us/girdi).

  BU KAPI NEYI OLCER (zamanlama ESIGI YOK; yalniz dogruluk):
    B0  tek tx'te 20000 satirlik cok satirli INSERT -> sayim ve PK icerigi
    B1  ikincil indeksli COUNT = heap COUNT
    B2  diske yazilmis indeks dosyasi var
    F1  toplu INSERT icinde cakisan PK hata verir, tx geri alinir
    F2  acik tx ROLLBACK -> hicbir satir kalmaz
    F3  kapat/ac sonrasi satir ve indeks sayimi korunur
    F4  toplu DELETE (tek tx) sonrasi indeks = heap
    F5  toplu UPDATE (tek tx) sonrasi indeks dogru (anahtar degisimi)
}
{$mode delphi}{$H+}
uses
  {$IFDEF UNIX}cthreads,{$ENDIF}
  SysUtils, Classes
  {$IFDEF WINDOWS}, Windows{$ENDIF}
  , VDbFactory, VDbBackendApi, VDbBackendV3, VDbTable, VDbSql, VDbErr;

const
  N_ROWS = 20000;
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

function DixCount(const ADir: string): Integer;
var
  sr: TSearchRec;
begin
  Result := 0;
  if SysUtils.FindFirst(IncludeTrailingPathDelimiter(ADir) + 'vdbidx_*.dix',
    faAnyFile, sr) = 0 then
  begin
    repeat
      Inc(Result);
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

function OpenEnv(const ADir: string): TEnv;
begin
  Result.Be := TVdbBackendV3.Create(IncludeTrailingPathDelimiter(ADir) + 't.odb');
  Result.Be.DurableOnFlush := False;
  Result.Tb := TVTableDb.CreateBackend(Result.Be);
  Result.Tb.Open(ADir);
  Result.Sq := TVSql.Create(Result.Tb);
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

{ Tek tx'te cok satirli INSERT. AFrom/ATo: id araligi (dahil). }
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
    b := b + Format('(%d,%d,''v%d'')', [i, i mod 10, i]);
    Inc(k);
    if (k = BATCH) or (i = ATo) then
    begin
      Run(E, 'INSERT INTO c VALUES ' + b);
      b := '';
      k := 0;
    end;
  end;
  Run(E, 'COMMIT');
end;

var
  E: TEnv;
  ok: Boolean;
begin
  GPass := 0;
  GFail := 0;
  GDir := IncludeTrailingPathDelimiter(ExtractFilePath(ParamStr(0))) + 'work';
  Wipe(GDir);
  if ParamStr(1) <> '' then
    GDir := ParamStr(1);
  if GDir <> IncludeTrailingPathDelimiter(ExtractFilePath(ParamStr(0))) + 'work' then
    Wipe(GDir);

  E := OpenEnv(GDir);

  { --- B: tek tx'te toplu yazma ------------------------------------- }
  Run(E, 'CREATE TABLE c (id INTEGER PRIMARY KEY, g INTEGER, v TEXT)');
  Run(E, 'CREATE INDEX ix_c_g ON c(g)');
  BulkInsert(E, 1, N_ROWS);

  Chk('B0 satir sayisi', Qi(E, 'SELECT COUNT(*) FROM c') = N_ROWS,
    'sayim=' + IntToStr(Qi(E, 'SELECT COUNT(*) FROM c')));
  Chk('B1 indeksli COUNT', Qi(E, 'SELECT COUNT(*) FROM c WHERE g=7') = N_ROWS div 10,
    'g=7 -> ' + IntToStr(Qi(E, 'SELECT COUNT(*) FROM c WHERE g=7')));
  Chk('B2 PK nokta okumasi', Q(E, 'SELECT v FROM c WHERE id=' + IntToStr(N_ROWS)) =
    'v' + IntToStr(N_ROWS));
  Chk('B3 diske yazilmis indeks', DixCount(GDir) >= 1,
    'dix=' + IntToStr(DixCount(GDir)));

  { --- F1: toplu yazma icinde cakisan PK hata vermeli --------------- }
  ok := False;
  try
    Run(E, 'BEGIN');
    Run(E, 'INSERT INTO c VALUES (1,1,''dup'')');
    Run(E, 'INSERT INTO c VALUES (2,2,''dup'')');
    Run(E, 'COMMIT');
  except
    on Ex: Exception do
    begin
      ok := True;
      try
        Run(E, 'ROLLBACK');
      except
      end;
    end;
  end;
  Chk('F1 cakisan PK hata verdi', ok);
  Chk('F1b sayim degismedi', Qi(E, 'SELECT COUNT(*) FROM c') = N_ROWS,
    'sayim=' + IntToStr(Qi(E, 'SELECT COUNT(*) FROM c')));

  { --- F2: ROLLBACK hicbir satir birakmaz --------------------------- }
  Run(E, 'BEGIN');
  Run(E, 'INSERT INTO c VALUES (90001,1,''r''),(90002,2,''r'')');
  Run(E, 'ROLLBACK');
  Chk('F2 rollback', Qi(E, 'SELECT COUNT(*) FROM c') = N_ROWS,
    'sayim=' + IntToStr(Qi(E, 'SELECT COUNT(*) FROM c')));

  { --- F5: toplu UPDATE (anahtar degisimi) -------------------------- }
  Run(E, 'BEGIN');
  Run(E, 'UPDATE c SET g = g + 100 WHERE id <= 5000');
  Run(E, 'COMMIT');
  Chk('F5 toplu UPDATE indeksi',
    Qi(E, 'SELECT COUNT(*) FROM c WHERE g=107') = 500,
    'g=107 -> ' + IntToStr(Qi(E, 'SELECT COUNT(*) FROM c WHERE g=107')));

  { --- F3: kapat/ac kalicilik --------------------------------------- }
  CloseEnv(E);
  E := OpenEnv(GDir);
  Chk('F3 kapat/ac satir', Qi(E, 'SELECT COUNT(*) FROM c') = N_ROWS,
    'sayim=' + IntToStr(Qi(E, 'SELECT COUNT(*) FROM c')));
  Chk('F3b kapat/ac indeks', Qi(E, 'SELECT COUNT(*) FROM c WHERE g=107') = 500,
    'g=107 -> ' + IntToStr(Qi(E, 'SELECT COUNT(*) FROM c WHERE g=107')));

  { --- F4: toplu DELETE (tek tx) ------------------------------------ }
  Run(E, 'BEGIN');
  Run(E, 'DELETE FROM c WHERE id > 15000');
  Run(E, 'COMMIT');
  Chk('F4 toplu DELETE satir', Qi(E, 'SELECT COUNT(*) FROM c') = 15000,
    'sayim=' + IntToStr(Qi(E, 'SELECT COUNT(*) FROM c')));
  { g=3: id<=5000 bloklari F5'te g+100 ile 103 oldu; kalan 15000 satirin
    yalnizca 5001..15000 araligi g=3 tasir -> 1000 satir. }
  Chk('F4b toplu DELETE indeks', Qi(E, 'SELECT COUNT(*) FROM c WHERE g=3') = 1000,
    'g=3 -> ' + IntToStr(Qi(E, 'SELECT COUNT(*) FROM c WHERE g=3')));

  CloseEnv(E);
  WriteLn('SONUC: ', GPass, ' PASS, ', GFail, ' FAIL');
  if GFail > 0 then
    Halt(1);
end.
