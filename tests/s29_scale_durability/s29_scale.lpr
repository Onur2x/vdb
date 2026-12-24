program s29_scale;
{ SKILL29 §8 - 1M satir olceginde kalicilik ve butunluk kapisi.

  Kapsam (varsayilan satir = 1.000.000, ParamStr(1) ile degistirilebilir):
    S29-1  1M indeksli DELETE + kapanis + yeniden acilis + VerifyEx
    S29-2  1M DELETE + ROLLBACK + butunluk (satirlar geri geldi)
    S29-3  1M INSERT + cokme enjeksiyonu (SimulateCrash) + yeniden acilis
    S29-4  1M INSERT + WAL fsync hatasi (commit basarisiz, hayalet yok)
    S29-5  1M INSERT + checkpoint + yeniden acilis + VerifyEx

  Tablo: t(id INTEGER PRIMARY KEY, grp INTEGER, val INTEGER), ix_t_grp(grp).
  Her senaryo kendi dizininde calisir; temel 1M fikstur bir kez kurulur ve
  senaryo dizinlerine kopyalanir. Cikis kodu = basarisiz kontrol sayisi.
}
{$mode delphi}{$H+}

uses
  {$IFDEF UNIX}cthreads,{$ENDIF}
  SysUtils, Classes, VDbBackendApi, VDbBackendV3, VDbPageEngine,
  VDbTable, VDbSql, VDbErr;

const
  BATCH = 500;

var
  GPass, GFail: Integer;
  GRows: Int64 = 1000000;
  GWork: string;

procedure Chk(const AName: string; ACond: Boolean; const ADetail: string = '');
begin
  if ACond then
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

procedure Info(const S: string);
begin
  WriteLn('BILGI ', S);
  Flush(Output);
end;

procedure WipeDir(const ADir: string);
var
  sr: TSearchRec;
  p: string;
begin
  ForceDirectories(ADir);
  if FindFirst(IncludeTrailingPathDelimiter(ADir) + '*', faAnyFile, sr) = 0 then
  begin
    repeat
      if (sr.Name <> '.') and (sr.Name <> '..') then
      begin
        p := IncludeTrailingPathDelimiter(ADir) + sr.Name;
        if (sr.Attr and faDirectory) <> 0 then
        begin
          WipeDir(p);
          RemoveDir(p);
        end
        else
          DeleteFile(p);
      end;
    until FindNext(sr) <> 0;
    FindClose(sr);
  end;
end;

procedure CopyFileRaw(const ASrc, ADst: string);
var
  fi: TFileStream;
  fo: TFileStream;
  buf: array[0..65535] of Byte;
  n: Integer;
begin
  fi := TFileStream.Create(ASrc, fmOpenRead or fmShareDenyNone);
  try
    fo := TFileStream.Create(ADst, fmCreate);
    try
      repeat
        n := fi.Read(buf, SizeOf(buf));
        if n > 0 then
          fo.WriteBuffer(buf, n);
      until n <= 0;
    finally
      fo.Free;
    end;
  finally
    fi.Free;
  end;
end;

procedure CopyDir(const ASrc, ADst: string);
var
  sr: TSearchRec;
  p: string;
begin
  ForceDirectories(ADst);
  if FindFirst(IncludeTrailingPathDelimiter(ASrc) + '*', faAnyFile, sr) = 0 then
  begin
    repeat
      if (sr.Name <> '.') and (sr.Name <> '..') then
      begin
        p := IncludeTrailingPathDelimiter(ADst) + sr.Name;
        if (sr.Attr and faDirectory) <> 0 then
          CopyDir(IncludeTrailingPathDelimiter(ASrc) + sr.Name, p)
        else
          CopyFileRaw(IncludeTrailingPathDelimiter(ASrc) + sr.Name, p);
      end;
    until FindNext(sr) <> 0;
    FindClose(sr);
  end;
end;

type
  TEnv = record
    BeC: TVdbBackendV3;
    Be: IVdbBackend;
    Tb: TVTableDb;
    Sq: TVSql;
    Dir: string;
  end;

procedure OpenEnv(const ADir: string; ACreate: Boolean; out E: TEnv);
begin
  E.Dir := IncludeTrailingPathDelimiter(ADir);
  E.BeC := TVdbBackendV3.Create(E.Dir + 's29.odb', ACreate, 512, 8000);
  E.BeC.DurableOnFlush := True;
  E.Be := E.BeC;
  E.Tb := TVTableDb.CreateBackend(E.Be);
  E.Tb.Open(E.Dir);
  E.Sq := TVSql.Create(E.Tb);
end;

procedure CloseEnv(var E: TEnv);
begin
  FreeAndNil(E.Sq);
  FreeAndNil(E.Tb);
  E.Be := nil;
  E.BeC := nil;
end;

function QInt(Sq: TVSql; const ASql: string): Int64;
var
  r: TSqlResult;
begin
  Result := -1;
  r := Sq.Exec(ASql);
  if (Length(r.Rows) > 0) and (Length(r.Rows[0]) > 0) then
    Result := StrToInt64Def(Trim(r.Rows[0][0]), -1);
end;

function VerifyPath(const ADir: string; out ARep: string): Boolean;
var
  BeC: TVdbBackendV3;
begin
  ARep := '';
  Result := False;
  BeC := nil;
  try
    try
      BeC := TVdbBackendV3.CreateReadOnly(IncludeTrailingPathDelimiter(ADir) + 's29.odb');
      Result := BeC.Engine.VerifyEx(vmFull, True, ARep);
    except
      on E: Exception do
        ARep := E.ClassName + ': ' + E.Message;
    end;
  finally
    FreeAndNil(BeC);
  end;
end;

function ReopenQ(const ADir, ASql: string): Int64;
var
  E: TEnv;
begin
  Result := -1;
  OpenEnv(ADir, False, E);
  try
    Result := QInt(E.Sq, ASql);
  finally
    CloseEnv(E);
  end;
end;

procedure InsertAll(E: TEnv; ALo, AHi: Int64);
var
  id, stop: Int64;
begin
  id := ALo;
  while id <= AHi do
  begin
    E.Sq.Exec('BEGIN');
    stop := id + BATCH - 1;
    if stop > AHi then stop := AHi;
    while id <= stop do
    begin
      E.Sq.Exec('INSERT INTO t (id, grp, val) VALUES (' + IntToStr(id) +
        ', ' + IntToStr(id mod 10) + ', ' + IntToStr(id) + ')');
      Inc(id);
    end;
    E.Sq.Exec('COMMIT');
    if (id mod 200000) < BATCH then
      Info('insert edildi=' + IntToStr(id - 1));
  end;
end;

procedure BuildBase(const ADir: string);
var
  E: TEnv;
  t0: QWord;
begin
  WipeDir(ADir);
  t0 := GetTickCount64;
  OpenEnv(ADir, True, E);
  try
    E.Sq.Exec('CREATE TABLE t (id INTEGER PRIMARY KEY, grp INTEGER, val INTEGER)');
    InsertAll(E, 1, GRows);
    E.Sq.Exec('CREATE INDEX ix_t_grp ON t (grp)');
    Chk('S29-base satir sayisi', QInt(E.Sq, 'SELECT COUNT(*) FROM t') = GRows,
      'COUNT=' + IntToStr(QInt(E.Sq, 'SELECT COUNT(*) FROM t')));
  finally
    CloseEnv(E);
  end;
  Info('base kuruldu ms=' + IntToStr(GetTickCount64 - t0));
end;

procedure ScenarioDelete(const ABase, ADir: string);
var
  E: TEnv;
  ok: Boolean;
  rep: string;
  t0: QWord;
begin
  WipeDir(ADir);
  CopyDir(ABase, ADir);
  t0 := GetTickCount64;
  OpenEnv(ADir, False, E);
  try
    E.Sq.Exec('BEGIN');
    E.Sq.Exec('DELETE FROM t WHERE id BETWEEN 1 AND ' + IntToStr(GRows));
    E.Sq.Exec('COMMIT');
    Chk('S29-1 indeksli DELETE sonrasi satir=0',
      QInt(E.Sq, 'SELECT COUNT(*) FROM t') = 0,
      'COUNT=' + IntToStr(QInt(E.Sq, 'SELECT COUNT(*) FROM t')));
    Chk('S29-1 indeksli DELETE sonrasi indeks taramasi=0',
      QInt(E.Sq, 'SELECT COUNT(*) FROM t WHERE grp >= 0') = 0,
      'COUNT=' + IntToStr(QInt(E.Sq, 'SELECT COUNT(*) FROM t WHERE grp >= 0')));
  finally
    CloseEnv(E);
  end;
  Chk('S29-1 yeniden acilis satir=0',
    ReopenQ(ADir, 'SELECT COUNT(*) FROM t') = 0,
    'COUNT=' + IntToStr(ReopenQ(ADir, 'SELECT COUNT(*) FROM t')));
  ok := VerifyPath(ADir, rep);
  Chk('S29-1 1M indeksli DELETE + reopen + VerifyEx', ok, rep);
  Info('S29-1 ms=' + IntToStr(GetTickCount64 - t0));
end;

procedure ScenarioRollback(const ABase, ADir: string);
var
  E: TEnv;
  ok: Boolean;
  rep: string;
  t0: QWord;
begin
  WipeDir(ADir);
  CopyDir(ABase, ADir);
  t0 := GetTickCount64;
  OpenEnv(ADir, False, E);
  try
    E.Sq.Exec('BEGIN');
    E.Sq.Exec('DELETE FROM t WHERE id BETWEEN 1 AND ' + IntToStr(GRows));
    E.Sq.Exec('ROLLBACK');
    Chk('S29-2 ROLLBACK sonrasi satir korunur',
      QInt(E.Sq, 'SELECT COUNT(*) FROM t') = GRows,
      'COUNT=' + IntToStr(QInt(E.Sq, 'SELECT COUNT(*) FROM t')));
    Chk('S29-2 ROLLBACK sonrasi min/max korunur',
      (QInt(E.Sq, 'SELECT MIN(id) FROM t') = 1) and
      (QInt(E.Sq, 'SELECT MAX(id) FROM t') = GRows),
      'min=' + IntToStr(QInt(E.Sq, 'SELECT MIN(id) FROM t')) +
      ' max=' + IntToStr(QInt(E.Sq, 'SELECT MAX(id) FROM t')));
  finally
    CloseEnv(E);
  end;
  Chk('S29-2 yeniden acilis satir korunur',
    ReopenQ(ADir, 'SELECT COUNT(*) FROM t') = GRows,
    'COUNT=' + IntToStr(ReopenQ(ADir, 'SELECT COUNT(*) FROM t')));
  ok := VerifyPath(ADir, rep);
  Chk('S29-2 1M DELETE + ROLLBACK + VerifyEx', ok, rep);
  Info('S29-2 ms=' + IntToStr(GetTickCount64 - t0));
end;

procedure ScenarioInsertCrashCheckpoint(const ADir, ADirFsync: string);
var
  E: TEnv;
  ok: Boolean;
  rep: string;
  t0: QWord;
  raised: Boolean;
  emsg: string;
begin
  WipeDir(ADir);
  t0 := GetTickCount64;
  OpenEnv(ADir, True, E);
  try
    E.Sq.Exec('CREATE TABLE t (id INTEGER PRIMARY KEY, grp INTEGER, val INTEGER)');
    InsertAll(E, 1, GRows);
    E.Sq.Exec('CREATE INDEX ix_t_grp ON t (grp)');
    E.Sq.Exec('BEGIN');
    E.Sq.Exec('INSERT INTO t (id, grp, val) VALUES (' + IntToStr(GRows + 1) +
      ', 0, 0)');
    { Commit edilmemis satir: cokme sonrasi hayalet olmamali. }
    E.BeC.Engine.SimulateCrash;
  finally
    CloseEnv(E);
  end;
  Chk('S29-3 1M INSERT + cokme enjeksiyonu sonrasi satir korunur',
    ReopenQ(ADir, 'SELECT COUNT(*) FROM t') = GRows,
    'COUNT=' + IntToStr(ReopenQ(ADir, 'SELECT COUNT(*) FROM t')));
  Chk('S29-3 commit edilmemis satir hayalet degil',
    ReopenQ(ADir, 'SELECT COUNT(*) FROM t WHERE id = ' + IntToStr(GRows + 1)) = 0,
    'COUNT=' + IntToStr(ReopenQ(ADir, 'SELECT COUNT(*) FROM t WHERE id = ' +
      IntToStr(GRows + 1))));
  ok := VerifyPath(ADir, rep);
  Chk('S29-3 1M INSERT + crash injection + VerifyEx', ok, rep);

  { Checkpoint + yeniden acilis. }
  OpenEnv(ADir, False, E);
  try
    ok := E.BeC.Engine.Checkpoint(True);
  finally
    CloseEnv(E);
  end;
  Chk('S29-5 1M INSERT sonrasi checkpoint', ok, 'Checkpoint(True)');
  Chk('S29-5 checkpoint sonrasi yeniden acilis satir korunur',
    ReopenQ(ADir, 'SELECT COUNT(*) FROM t') = GRows,
    'COUNT=' + IntToStr(ReopenQ(ADir, 'SELECT COUNT(*) FROM t')));
  ok := VerifyPath(ADir, rep);
  Chk('S29-5 1M INSERT + checkpoint + reopen + VerifyEx', ok, rep);
  Info('S29-3/5 ms=' + IntToStr(GetTickCount64 - t0));

  { S29-4: WAL fsync hatasi: commit basarisiz, hayalet satir yok. }
  WipeDir(ADirFsync);
  OpenEnv(ADirFsync, True, E);
  try
    E.Sq.Exec('CREATE TABLE t (id INTEGER PRIMARY KEY, grp INTEGER, val INTEGER)');
    InsertAll(E, 1, GRows);
    E.Sq.Exec('BEGIN');
    E.Sq.Exec('INSERT INTO t (id, grp, val) VALUES (' + IntToStr(GRows + 1) +
      ', 0, 0)');
    E.BeC.Engine.Wal.DebugSetSyncFault(True);
    raised := False;
    emsg := '';
    try
      E.Sq.Exec('COMMIT');
    except
      on Ex: Exception do
      begin
        raised := True;
        emsg := Ex.ClassName + ': ' + Ex.Message;
      end;
    end;
    E.BeC.Engine.Wal.DebugSetSyncFault(False);
    Chk('S29-4 WAL fsync hatasi commit basarisiz', raised, emsg);
    try
      E.Sq.Exec('ROLLBACK');
    except
      on Ex: Exception do
        Info('S29-4 rollback notu: ' + Ex.ClassName + ': ' + Ex.Message);
    end;
  finally
    CloseEnv(E);
  end;
  Chk('S29-4 fsync hatasi sonrasi 1M satir korunur',
    ReopenQ(ADirFsync, 'SELECT COUNT(*) FROM t') = GRows,
    'COUNT=' + IntToStr(ReopenQ(ADirFsync, 'SELECT COUNT(*) FROM t')));
  Chk('S29-4 fsync hatasi hayalet satir yok',
    ReopenQ(ADirFsync, 'SELECT COUNT(*) FROM t WHERE id = ' +
      IntToStr(GRows + 1)) = 0,
    'COUNT=' + IntToStr(ReopenQ(ADirFsync, 'SELECT COUNT(*) FROM t WHERE id = ' +
      IntToStr(GRows + 1))));
  ok := VerifyPath(ADirFsync, rep);
  Chk('S29-4 1M INSERT + fsync hatasi + VerifyEx', ok, rep);
end;

var
  base, d1, d2, d3: string;
begin
  GPass := 0;
  GFail := 0;
  if (ParamCount >= 1) and (ParamStr(1) <> '') then
    GRows := StrToInt64Def(ParamStr(1), GRows);
  GWork := IncludeTrailingPathDelimiter(ExtractFilePath(ParamStr(0)) + 'work');
  base := GWork + 'base';
  d1 := GWork + 'del';
  d2 := GWork + 'rollback';
  d3 := GWork + 'inscrash';
  ForceDirectories(GWork);
  Info('satir=' + IntToStr(GRows));
  try
    BuildBase(base);
    ScenarioDelete(base, d1);
    ScenarioRollback(base, d2);
    ScenarioInsertCrashCheckpoint(d3, GWork + 'insfsync');
    WipeDir(base);
    WipeDir(d1);
    WipeDir(d2);
    WipeDir(d3);
    WipeDir(GWork + 'insfsync');
  except
    on E: Exception do
    begin
      Inc(GFail);
      WriteLn('FAIL S29 beklenmeyen istisna: ', E.ClassName, ': ', E.Message);
    end;
  end;
  WriteLn('TOPLAM PASS=', GPass, ' FAIL=', GFail);
  Halt(GFail);
end.
