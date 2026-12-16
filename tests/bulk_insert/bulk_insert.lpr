program bulk_insert;
{ SKILL22 (P2) KALICI REGRESYON KAPISI — toplu yazma (bulk INSERT/UPDATE).

  OLCULEN DURUM (build/s9/w2_probe, 100k satir, tek tx, bench semasi):
    P0  cok satirli INSERT, PK var ............. 85 us/satir  (teshis tabani)
    P6  ayni INSERT, cakisma denetimi kapali ... 3,2 us/satir (eski tani)
    P5  ayni INSERT, PK + ikincil indeks ....... eski: 85 us/satir (8,51 s)
        yeni (P4 bulk disk rebuild): 10,76 us/satir (1,08 s)

  KOK NEDEN 1 (duzeltildi): VDbPageStore.LockLogOn HER `NoteL` cagrisinda
  GetEnvironmentVariable('VDB_LOCKLOG') + Trim yapiyordu (~18 us). NoteL
  sicak yolda, satir basina ~5 cagri -> ~90 us/satir. Yani teshis defteri
  kapaliyken bile bulk_insert maliyetinin TAMAMI ortam degiskeni sorgusuydu.
  Duzeltme: deger surec basina BIR KEZ cozulup onbellege alinir.

  KOK NEDEN 2 (duzeltildi): VDbDiskIdx tampon dizileri her yeni sayfa/islem
  icin `SetLength(..., N+1)` ile buyuyordu = O(N^2) kopya; artik kapasite
  ikiye katlanarak buyur. Ayrica ikincil indekse toplu yazim her girdiyi tek
  tek `Tree.Insert` ile uyguluyordu (~68 us/girdi, her Insert yapragi
  cozup yeniden kodluyordu). P4 (c40fcd6) ile commit'te >= BULK_MIN (512)
  islem toplanip `RebuildDiskIdxBulk` + `BuildSorted` ile tek seferde
  siralanmis agac kurulur; tek satirlik artimli `Insert` yolu korunur.

  BU KAPI NEYI OLCER (zamanlama ESIGI YOK; yalniz dogruluk):
    B0-B2 tek tx'te 20000 satirlik cok satirli INSERT -> sayim/PK/indeks
    B3-B5 diske yazilmis .dix agaci: dosya var, girdi sayisi=20000, All ayni
    F1  toplu INSERT icinde cakisan PK hata verir, tx geri alinir
    F2  acik tx ROLLBACK -> hicbir satir kalmaz
    F3  kapat/ac sonrasi satir, indeks ve .dix girdi sayisi korunur
    F4  toplu DELETE (tek tx) sonrasi indeks = heap, .dix girdi sayisi=15000
    F5  toplu UPDATE (tek tx) sonrasi indeks dogru (anahtar degisimi),
        .dix girdi sayisi degismez (eski anahtar silinir, yenisi eklenir)
    F6  karisik toplu tx (UPDATE+DELETE+INSERT ayni tx) sonrasi heap, SQL
        indeks ve .dix agaci ayni; kapat/ac sonrasi korunur
}
{$mode delphi}{$H+}
uses
  {$IFDEF UNIX}cthreads,{$ENDIF}
  SysUtils, Classes
  {$IFDEF WINDOWS}, Windows{$ENDIF}
  , VDbFactory, VDbBackendApi, VDbBackendV3, VDbTable, VDbSql, VDbErr,
  VDbDiskIdx;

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

{ .dix dosyasini okumak icin karsilastirici; bu kapida yalniz Count/Height/
  PageCount/All kullanilir, karsilastirma cagrilmaz. }
type
  TDixNoCmp = class(TVDbDixCmp)
  public
    function CompareEntries(const AKey1, AVal1, AKey2, AVal2: string): Integer; override;
    function CompareKeyBound(const AKey, ABound: string): Integer; override;
  end;

function TDixNoCmp.CompareEntries(const AKey1, AVal1, AKey2, AVal2: string): Integer;
begin
  Result := 0;
end;

function TDixNoCmp.CompareKeyBound(const AKey, ABound: string): Integer;
begin
  Result := 0;
end;

function FirstDixFile(const ADir: string): string;
var
  sr: TSearchRec;
begin
  Result := '';
  if SysUtils.FindFirst(IncludeTrailingPathDelimiter(ADir) + 'vdbidx_*.dix',
    faAnyFile, sr) = 0 then
  begin
    Result := IncludeTrailingPathDelimiter(ADir) + sr.Name;
    SysUtils.FindClose(sr);
  end;
end;

{ Disk indeks agacini dogrudan dosyadan acar ve yapisal sayilari dogrular. }
procedure CheckDixTree(const ATag, ADir: string; AExpect: Integer);
var
  cmp: TDixNoCmp;
  tree: TVDbDiskIdx;
  reason: string;
  fn: string;
  n: Integer;
  entries: TVDbDixEntries;
begin
  fn := FirstDixFile(ADir);
  Chk(ATag + ' .dix dosyasi', fn <> '');
  if fn = '' then Exit;
  cmp := TDixNoCmp.Create;
  tree := nil;
  try
    if not TVDbDiskIdx.TryOpen(fn, cmp, True, tree, reason) then
    begin
      Chk(ATag + ' .dix acildi', False, reason);
      Exit;
    end;
    Chk(ATag + ' .dix acildi', True);
    Chk(ATag + ' .dix girdi sayisi', tree.Count = AExpect,
      'count=' + IntToStr(tree.Count) + ' beklenen=' + IntToStr(AExpect));
    Chk(ATag + ' .dix cok seviyeli agac',
      (tree.PageCount > 10) and (tree.Height >= 1),
      'sayfa=' + IntToStr(tree.PageCount) + ' yukseklik=' + IntToStr(tree.Height));
    n := tree.All(entries);
    Chk(ATag + ' .dix All sayisi', n = AExpect,
      'all=' + IntToStr(n) + ' beklenen=' + IntToStr(AExpect));
  finally
    tree.Free;
    cmp.Free;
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

{ Acik tx icinde cok satirli INSERT (g sabit). }
procedure InsertNoTx(E: TEnv; AFrom, ATo, AG: Integer);
var
  i, k: Integer;
  b: string;
begin
  b := '';
  k := 0;
  for i := AFrom to ATo do
  begin
    if b <> '' then b := b + ',';
    b := b + Format('(%d,%d,''n%d'')', [i, AG, i]);
    Inc(k);
    if (k = BATCH) or (i = ATo) then
    begin
      Run(E, 'INSERT INTO c VALUES ' + b);
      b := '';
      k := 0;
    end;
  end;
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

  OpenEnv(GDir, E);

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
  CheckDixTree('B4', GDir, N_ROWS);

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
  CheckDixTree('F5b', GDir, N_ROWS);

  { --- F3: kapat/ac kalicilik --------------------------------------- }
  CloseEnv(E);
  OpenEnv(GDir, E);
  Chk('F3 kapat/ac satir', Qi(E, 'SELECT COUNT(*) FROM c') = N_ROWS,
    'sayim=' + IntToStr(Qi(E, 'SELECT COUNT(*) FROM c')));
  Chk('F3b kapat/ac indeks', Qi(E, 'SELECT COUNT(*) FROM c WHERE g=107') = 500,
    'g=107 -> ' + IntToStr(Qi(E, 'SELECT COUNT(*) FROM c WHERE g=107')));
  CheckDixTree('F3c', GDir, N_ROWS);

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
  CheckDixTree('F4c', GDir, 15000);

  { --- F6: karisik toplu tx (UPDATE + DELETE + INSERT ayni tx) ------- }
  Run(E, 'BEGIN');
  Run(E, 'UPDATE c SET g = g + 7 WHERE id <= 3000');
  Run(E, 'DELETE FROM c WHERE id > 12000');
  InsertNoTx(E, 20001, 21000, 9);
  Run(E, 'COMMIT');
  Chk('F6 karisik tx satir', Qi(E, 'SELECT COUNT(*) FROM c') = 13000,
    'sayim=' + IntToStr(Qi(E, 'SELECT COUNT(*) FROM c')));
  { g=9: id 5009..11999 (700 satir) + yeni 20001..21000 (1000) = 1700.
    id 1..3000 F6'da g+7 -> 107..116, id 3001..5000 F5'te g+100 -> 100..109. }
  Chk('F6b karisik tx indeks g=9', Qi(E, 'SELECT COUNT(*) FROM c WHERE g=9') = 1700,
    'g=9 -> ' + IntToStr(Qi(E, 'SELECT COUNT(*) FROM c WHERE g=9')));
  { g=107: id 1..3000 icinde id mod10=0 olanlar = 300; id 3001..5000
    F6'da guncellenmedi, F5'te g=id mod10+100 -> id mod10=7 olanlar = 200. }
  Chk('F6c karisik tx indeks g=107',
    Qi(E, 'SELECT COUNT(*) FROM c WHERE g=107') = 500,
    'g=107 -> ' + IntToStr(Qi(E, 'SELECT COUNT(*) FROM c WHERE g=107')));
  CheckDixTree('F6d', GDir, 13000);
  CloseEnv(E);
  OpenEnv(GDir, E);
  Chk('F6e kapat/ac satir', Qi(E, 'SELECT COUNT(*) FROM c') = 13000,
    'sayim=' + IntToStr(Qi(E, 'SELECT COUNT(*) FROM c')));
  Chk('F6f kapat/ac indeks', Qi(E, 'SELECT COUNT(*) FROM c WHERE g=9') = 1700,
    'g=9 -> ' + IntToStr(Qi(E, 'SELECT COUNT(*) FROM c WHERE g=9')));
  CheckDixTree('F6g', GDir, 13000);

  CloseEnv(E);
  WriteLn('SONUC: ', GPass, ' PASS, ', GFail, ' FAIL');
  if GFail > 0 then
    Halt(1);
end.
