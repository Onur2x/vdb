program s31_index_lifecycle;
{ SKILL31 §2 disk indeks yasam dongusu testleri.
  Kapsam:
    A  aktif okur referansi varken stale .dix silinmez; ref bitince silinir
    B  rollback stale dosyayi silmez; veri ve indeks korunur
    C  bozuk .dix asla servis edilmez; yeni dosya yeniden insa edilir
    D  DROP INDEX aktif okur varken dosyayi silmez; ref bitince siler
    E  PersistDiskIdx/Replace aktif okur sonrasi yeni dosyayi silmez (UNIX)
}
{$mode delphi}{$H+}
uses
  {$IFDEF UNIX}cthreads,{$ENDIF}
  SysUtils, Classes, VDbBackendV3, VDbTable, VDbSql;

type
  TEnv = record
    Be: TVdbBackendV3;
    Tb: TVTableDb;
    Sq: TVSql;
  end;

var
  GDir: string;
  GPass, GFail: Integer;

procedure Chk(const AName: string; ACond: Boolean; const ADetail: string = '');
begin
  if ACond then
  begin
    Inc(GPass);
    WriteLn('PASS ', AName);
  end
  else
  begin
    Inc(GFail);
    WriteLn('FAIL ', AName, '  ', ADetail);
  end;
  Flush(Output);
end;

procedure Wipe(const ADir: string);
var
  sr: TSearchRec;
begin
  ForceDirectories(ADir);
  if FindFirst(IncludeTrailingPathDelimiter(ADir) + '*', faAnyFile, sr) = 0 then
  begin
    repeat
      if (sr.Name <> '.') and (sr.Name <> '..') then
        DeleteFile(IncludeTrailingPathDelimiter(ADir) + sr.Name);
    until FindNext(sr) <> 0;
    FindClose(sr);
  end;
end;

function DixCount(const ADir: string): Integer;
var
  sr: TSearchRec;
begin
  Result := 0;
  if FindFirst(IncludeTrailingPathDelimiter(ADir) + 'vdbidx_*.dix', faAnyFile, sr) = 0 then
  begin
    repeat
      if (sr.Name <> '.') and (sr.Name <> '..') then Inc(Result);
    until FindNext(sr) <> 0;
    FindClose(sr);
  end;
end;

function FirstDix(const ADir: string): string;
var
  sr: TSearchRec;
begin
  Result := '';
  if FindFirst(IncludeTrailingPathDelimiter(ADir) + 'vdbidx_*.dix', faAnyFile, sr) = 0 then
  begin
    Result := IncludeTrailingPathDelimiter(ADir) + sr.Name;
    FindClose(sr);
  end;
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

const
  NROWS = 1200;

procedure SetupDb(const ADir: string);
var
  E: TEnv;
  i, k: Integer;
  b: string;
begin
  Wipe(ADir);
  OpenEnv(ADir, E);
  try
    Run(E, 'CREATE TABLE l(id INT PRIMARY KEY, a INT, v TEXT)');
    Run(E, 'BEGIN');
    b := '';
    k := 0;
    for i := 1 to NROWS do
    begin
      if b <> '' then b := b + ',';
      b := b + '(' + IntToStr(i) + ',' + IntToStr(i mod 10) + ',''v' + IntToStr(i) + ''')';
      Inc(k);
      if (k = 500) or (i = NROWS) then
      begin
        Run(E, 'INSERT INTO l VALUES ' + b);
        b := '';
        k := 0;
      end;
    end;
    Run(E, 'COMMIT');
    Run(E, 'CREATE INDEX ix_a ON l(a)');
  finally
    CloseEnv(E);
  end;
end;

function AColOf(E: TEnv): Integer;
var
  td: TTableDef;
  i: Integer;
begin
  Result := -1;
  td := E.Tb.GetTable('l');
  for i := 0 to High(td.Cols) do
    if td.Cols[i].Name = 'a' then Exit(i);
end;

function GetDiskSource(E: TEnv; out Src: TIdxSource): Boolean;
var
  td: TTableDef;
  ci: Integer;
begin
  ci := AColOf(E);
  if ci < 0 then Exit(False);
  td := E.Tb.GetTable('l');
  Src := Default(TIdxSource);
  Result := E.Tb.TryGetIdxSource(td.TableId, ci, Src) and
            (Src.Disk <> nil) and (Src.Holder <> nil) and (Src.Keep <> nil);
end;

procedure ReleaseSource(var Src: TIdxSource);
begin
  Src.Keep := nil;
  Src.Skip := nil;
  Src.Disk := nil;
  Src.Holder := nil;
  Src.Arr := nil;
end;

procedure TestActiveReaderDelete;
var
  d: string;
  E: TEnv;
  src: TIdxSource;
  fn: string;
begin
  d := GDir + 'caseA';
  SetupDb(d);
  fn := FirstDix(d);
  Chk('L1 kurulum .dix', fn <> '');
  OpenEnv(d, E);
  try
    Chk('L2 disk indeksi acildi', GetDiskSource(E, src));
    Run(E, 'DELETE FROM l');
    Chk('L3 aktif okur varken stale dosya duruyor', FileExists(fn));
    ReleaseSource(src);
    Chk('L4 okur bitince stale dosya silindi', not FileExists(fn));
    Chk('L5 heap satirlari silindi', Qi(E, 'SELECT COUNT(*) FROM l') = 0);
  finally
    CloseEnv(E);
  end;
  Chk('L6 kapanis sonrasi tek gecerli dosya', DixCount(d) = 1,
      'dosya=' + IntToStr(DixCount(d)));
  OpenEnv(d, E);
  try
    Chk('L7 reopen dogru sayim', Qi(E, 'SELECT COUNT(*) FROM l') = 0);
  finally
    CloseEnv(E);
  end;
end;

procedure TestRollbackKeepsFile;
var
  d, fn: string;
  E: TEnv;
  b0: Int64;
begin
  d := GDir + 'caseB';
  SetupDb(d);
  fn := FirstDix(d);
  OpenEnv(d, E);
  try
    b0 := E.Tb.DiskIdxBuilds;
    Chk('L8 rollback oncesi indeks', Qi(E, 'SELECT COUNT(*) FROM l WHERE a=7') = 120);
    Run(E, 'BEGIN');
    Run(E, 'DELETE FROM l');
    Run(E, 'ROLLBACK');
    Chk('L9 rollback stale dosyayi silmedi', FileExists(fn));
    Chk('L10 rollback veriyi korudu', Qi(E, 'SELECT COUNT(*) FROM l WHERE a=7') = 120);
    Chk('L11 rollback gereksiz insa tetiklemedi', E.Tb.DiskIdxBuilds = b0,
        'once=' + IntToStr(b0) + ' sonra=' + IntToStr(E.Tb.DiskIdxBuilds));
  finally
    CloseEnv(E);
  end;
  Chk('L12 rollback sonrasi dosya bir', DixCount(d) = 1);
end;

procedure TestCorruptNotServed;
var
  d, fn: string;
  E: TEnv;
  fs: TFileStream;
  buf: array[0..8191] of Byte;  { iki meta sayfasi (2 x 4096) }
  i: Integer;
begin
  d := GDir + 'caseC';
  SetupDb(d);
  fn := FirstDix(d);
  Chk('L13 bozulacak dosya bulundu', fn <> '');
  for i := 0 to High(buf) do buf[i] := $A5;
  fs := TFileStream.Create(fn, fmOpenReadWrite or fmShareExclusive);
  try
    fs.Position := 0;
    fs.WriteBuffer(buf, SizeOf(buf));
  finally
    fs.Free;
  end;
  OpenEnv(d, E);
  try
    Chk('L14 bozuk dosya sonrasi dogru satir',
        Qi(E, 'SELECT COUNT(*) FROM l WHERE a=7') = 120);
    Chk('L16 toplam satir korundu', Qi(E, 'SELECT COUNT(*) FROM l') = NROWS);
    Chk('L30 bozuk dosya servis edilmedi',
        (E.Tb.DiskIdxHits = 0) or (E.Tb.DiskIdxBuilds > 0),
        'hits=' + IntToStr(E.Tb.DiskIdxHits) + ' builds=' +
        IntToStr(E.Tb.DiskIdxBuilds));
  finally
    CloseEnv(E);
  end;
  Chk('L17 bozuk dosya birikmedi', DixCount(d) = 1,
      'dosya=' + IntToStr(DixCount(d)));
  OpenEnv(d, E);
  try
    Chk('L18 yeniden acilista dogru', Qi(E, 'SELECT COUNT(*) FROM l WHERE a=7') = 120);
    Chk('L15 kapanista bozuk dosya gecerli dosyayla degisti',
        E.Tb.DiskIdxBuilds = 0,
        'beklenmeyen rebuild=' + IntToStr(E.Tb.DiskIdxBuilds));
  finally
    CloseEnv(E);
  end;
end;

procedure TestDropIndexActiveReader;
var
  d, fn: string;
  E: TEnv;
  src: TIdxSource;
begin
  d := GDir + 'caseD';
  SetupDb(d);
  fn := FirstDix(d);
  OpenEnv(d, E);
  try
    Chk('L19 drop oncesi disk kaynagi', GetDiskSource(E, src));
    E.Tb.DropIndex('ix_a');
    Chk('L20 DROP INDEX aktif okur dosyayi korudu', FileExists(fn));
    ReleaseSource(src);
    Chk('L21 DROP INDEX ref bitince dosyayi sildi', not FileExists(fn));
    Chk('L22 DROP INDEX sonrasi satirlar duruyor', Qi(E, 'SELECT COUNT(*) FROM l') = NROWS);
  finally
    CloseEnv(E);
  end;
  Chk('L23 DROP INDEX sonrasi sahipsiz dosya yok', DixCount(d) = 0,
      'dosya=' + IntToStr(DixCount(d)));
end;

procedure TestPersistReplaceActiveReader;
var
  d, fn, fn2: string;
  E: TEnv;
  src: TIdxSource;
begin
  d := GDir + 'caseE';
  SetupDb(d);
  fn := FirstDix(d);
  OpenEnv(d, E);
  try
    Chk('L24 replace oncesi disk kaynagi', GetDiskSource(E, src));
    E.Tb.DropIndex('ix_a');
    E.Tb.CreateIndex('l', 'ix_a', 'a');
    fn2 := FirstDix(d);
    {$IFDEF UNIX}
    Chk('L25 UNIX: yeni dosya aktif okura ragmen yazildi',
        (fn2 <> '') and (fn2 = fn));
    {$ENDIF}
    ReleaseSource(src);
    {$IFDEF UNIX}
    Chk('L26 UNIX: eski tutucu yeni dosyayi silmedi', FileExists(fn2));
    {$ENDIF}
    Chk('L27 yeni indeks sorgulari dogru',
        Qi(E, 'SELECT COUNT(*) FROM l WHERE a=7') = 120);
  finally
    CloseEnv(E);
  end;
  Chk('L28 replace sonrasi tek gecerli dosya', DixCount(d) = 1,
      'dosya=' + IntToStr(DixCount(d)));
  OpenEnv(d, E);
  try
    Chk('L29 replace reopen dogru', Qi(E, 'SELECT COUNT(*) FROM l WHERE a=7') = 120);
  finally
    CloseEnv(E);
  end;
end;

procedure TestCleanupFailure;
var
  d, fn: string;
  E: TEnv;
  fs: TFileStream;
  ok: Boolean;
begin
  d := GDir + 'caseF';
  SetupDb(d);
  fn := FirstDix(d);
  OpenEnv(d, E);
  try
    fs := TFileStream.Create(fn, fmOpenRead or fmShareDenyNone);
    try
      ok := True;
      try
        Run(E, 'DELETE FROM l WHERE id <= 10');
      except
        ok := False;
      end;
      Chk('L31 temizlik engelliyken DELETE basarili', ok);
      Chk('L32 temizlik engelliyken heap dogru',
          (Qi(E, 'SELECT COUNT(*) FROM l') = NROWS - 10) and
          (Qi(E, 'SELECT COUNT(*) FROM l WHERE a=7') = 119),
          'toplam=' + IntToStr(Qi(E, 'SELECT COUNT(*) FROM l')) +
          ' a7=' + IntToStr(Qi(E, 'SELECT COUNT(*) FROM l WHERE a=7')));
      {$IFDEF WINDOWS}
      Chk('L33 Windows: acik handle dosyayi korur', FileExists(fn));
      {$ENDIF}
    finally
      fs.Free;
    end;
  finally
    CloseEnv(E);
  end;
  Chk('L34 kapanis sonrasi tek gecerli dosya', DixCount(d) = 1,
      'dosya=' + IntToStr(DixCount(d)));
  OpenEnv(d, E);
  try
    Chk('L35 temizlik sonrasi reopen dogru',
        (Qi(E, 'SELECT COUNT(*) FROM l') = NROWS - 10) and
        (Qi(E, 'SELECT COUNT(*) FROM l WHERE a=7') = 119),
        'toplam=' + IntToStr(Qi(E, 'SELECT COUNT(*) FROM l')) +
        ' a7=' + IntToStr(Qi(E, 'SELECT COUNT(*) FROM l WHERE a=7')));
  finally
    CloseEnv(E);
  end;
end;

begin
  if ParamCount >= 1 then GDir := IncludeTrailingPathDelimiter(ParamStr(1))
  else GDir := IncludeTrailingPathDelimiter('s31_lc_work');
  ForceDirectories(GDir);
  TestActiveReaderDelete;
  TestRollbackKeepsFile;
  TestCorruptNotServed;
  TestDropIndexActiveReader;
  TestPersistReplaceActiveReader;
  TestCleanupFailure;
  WriteLn('SONUC: ', GPass, ' PASS, ', GFail, ' FAIL');
  if GFail <> 0 then Halt(1);
end.
