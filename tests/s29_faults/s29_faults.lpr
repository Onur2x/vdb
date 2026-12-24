program s29_faults;
{ SKILL29 §8 - ariza enjeksiyonu ve coklu surec yarisi kapisi.

  Kapsam:
    S29-F1  buyuk toplu islemde OOM enjeksiyonu (kontrollu hata, hayalet yok)
    S29-F2  WAL yazim hatasi (sert hata + kisa yazma), onayli veri korunur
    S29-F3  fsync hatasi (commit ve checkpoint), onayli veri korunur
    S29-F4  ayni PK icin coklu surec yarisi: tam bir kazanan, tek satir

  Cocuk surec ayni ikilidir: ParamStr(1)='race'. Cikis kodu = FAIL sayisi.
}
{$mode delphi}{$H+}

uses
  {$IFDEF UNIX}cthreads,{$ENDIF}
  SysUtils, Classes, Process, VDbMM, VDbBackendApi, VDbBackendV3,
  VDbPageEngine, VDbTable, VDbSql, VDbErr;

const
  OOM_ROWS = 1200;
  OOM_VAL_LEN = 6000;
  OOM_SWEEPS = 12;
  RACE_PROCS = 4;

var
  GPass, GFail: Integer;
  GExe: string;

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

function BigVal(AId: Integer): string;
var
  i: Integer;
begin
  SetLength(Result, OOM_VAL_LEN);
  for i := 1 to OOM_VAL_LEN do
    Result[i] := Chr(Ord('a') + ((AId + i) mod 26));
  Result := 'v' + IntToStr(AId) + ':' + Result;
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
  E.BeC := TVdbBackendV3.Create(E.Dir + 's29f.odb', ACreate, 512, 8000);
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
      BeC := TVdbBackendV3.CreateReadOnly(IncludeTrailingPathDelimiter(ADir) + 's29f.odb');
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

type
  TWriteFault = class
  public
    Mode: Integer;
    Hits: Integer;
    function Check(APos: Int64; ALen: Integer): Integer;
  end;

function TWriteFault.Check(APos: Int64; ALen: Integer): Integer;
begin
  Inc(Hits);
  if Mode = 1 then
    Result := -1
  else
    Result := ALen div 2;
end;

procedure FillBig(Sq: TVSql; ALo, AHi: Integer);
var
  i: Integer;
begin
  Sq.Exec('BEGIN');
  for i := ALo to AHi do
    Sq.Exec('INSERT INTO t (id, v) VALUES (' + IntToStr(i) + ', ''' +
      BigVal(i) + ''')');
  Sq.Exec('COMMIT');
end;

procedure TestOOM(const ADir: string);
var
  E: TEnv;
  i, skip, raisedCnt, bad, remaining: Integer;
  raised: Boolean;
  emsg, rep: string;
  ok: Boolean;
begin
  WipeDir(ADir);
  OpenEnv(ADir, True, E);
  raisedCnt := 0;
  bad := 0;
  try
    E.Sq.Exec('CREATE TABLE t (id INTEGER PRIMARY KEY, v TEXT)');
    FillBig(E.Sq, 1, OOM_ROWS);
    for skip := 0 to OOM_SWEEPS - 1 do
    begin
      remaining := QInt(E.Sq, 'SELECT COUNT(*) FROM t');
      if remaining <> OOM_ROWS then
      begin
        Inc(bad);
        Info('OOM baslangic sayim hatali skip=' + IntToStr(skip) +
          ' count=' + IntToStr(remaining));
        Break;
      end;
      E.Sq.Exec('BEGIN');
      E.Sq.Exec('DELETE FROM t WHERE id BETWEEN 1 AND ' + IntToStr(OOM_ROWS));
      MMInjectFault(4096, skip);
      raised := False;
      emsg := '';
      try
        try
          E.Sq.Exec('COMMIT');
        except
          on Ex: Exception do
          begin
            raised := True;
            emsg := Ex.ClassName + ': ' + Ex.Message;
          end;
        end;
      finally
        MMInjectClear;
      end;
      if raised then
      begin
        Inc(raisedCnt);
        Info('OOM skip=' + IntToStr(skip) + ' -> ' + emsg);
        E.Sq.Exec('ROLLBACK');
        if QInt(E.Sq, 'SELECT COUNT(*) FROM t') <> OOM_ROWS then
        begin
          Inc(bad);
          Info('OOM basarisiz commit hayalet birakti skip=' + IntToStr(skip));
        end;
      end
      else
      begin
        if QInt(E.Sq, 'SELECT COUNT(*) FROM t') <> 0 then
        begin
          Inc(bad);
          Info('OOM basarili commit eksik sildi skip=' + IntToStr(skip));
        end;
        FillBig(E.Sq, 1, OOM_ROWS);
      end;
    end;
    Chk('S29-F1 buyuk toplu islemde OOM kontrollu istisna',
      raisedCnt > 0, 'enjeksiyon=' + IntToStr(raisedCnt) + '/' +
      IntToStr(OOM_SWEEPS));
    Chk('S29-F1 OOM yarim degisiklik/hayalet birakmadi', bad = 0,
      'hatali=' + IntToStr(bad));
  finally
    CloseEnv(E);
  end;
  ok := VerifyPath(ADir, rep);
  Chk('S29-F1 OOM sonrasi butunluk', ok, rep);
end;

procedure TestWalWriteFault(const ADir: string);
var
  E: TEnv;
  Fault: TWriteFault;
  raised: Boolean;
  emsg, rep: string;
  ok: Boolean;
  i: Integer;
begin
  WipeDir(ADir);
  OpenEnv(ADir, True, E);
  Fault := TWriteFault.Create;
  try
    E.Sq.Exec('CREATE TABLE t (id INTEGER PRIMARY KEY, v INTEGER)');
    E.Sq.Exec('BEGIN');
    for i := 1 to 50 do
      E.Sq.Exec('INSERT INTO t (id, v) VALUES (' + IntToStr(i) +
        ', ' + IntToStr(i * 10) + ')');
    E.Sq.Exec('COMMIT');

    { Sert hata. }
    Fault.Mode := 1; Fault.Hits := 0;
    E.BeC.Engine.Wal.OnWriteFault := Fault.Check;
    raised := False;
    emsg := '';
    try
      try
        E.Sq.Exec('INSERT INTO t (id, v) VALUES (100, 1000)');
      except
        on Ex: Exception do
        begin
          raised := True;
          emsg := Ex.ClassName + ': ' + Ex.Message;
        end;
      end;
    finally
      E.BeC.Engine.Wal.OnWriteFault := nil;
    end;
    Chk('S29-F2 WAL yazim sert hatasi istisna verdi',
      raised and (Fault.Hits > 0), emsg + ' hits=' + IntToStr(Fault.Hits));
    Chk('S29-F2 sert hata sonrasi satir=50',
      QInt(E.Sq, 'SELECT COUNT(*) FROM t') = 50,
      'COUNT=' + IntToStr(QInt(E.Sq, 'SELECT COUNT(*) FROM t')));

    { Kisa yazma. }
    Fault.Mode := 2; Fault.Hits := 0;
    E.BeC.Engine.Wal.OnWriteFault := Fault.Check;
    raised := False;
    emsg := '';
    try
      try
        E.Sq.Exec('INSERT INTO t (id, v) VALUES (101, 1010)');
      except
        on Ex: Exception do
        begin
          raised := True;
          emsg := Ex.ClassName + ': ' + Ex.Message;
        end;
      end;
    finally
      E.BeC.Engine.Wal.OnWriteFault := nil;
    end;
    Chk('S29-F2 WAL kisa yazma hatasi istisna verdi',
      raised and (Fault.Hits > 0), emsg + ' hits=' + IntToStr(Fault.Hits));
    Chk('S29-F2 kisa yazma sonrasi satir=50',
      QInt(E.Sq, 'SELECT COUNT(*) FROM t') = 50,
      'COUNT=' + IntToStr(QInt(E.Sq, 'SELECT COUNT(*) FROM t')));
  finally
    Fault.Free;
    CloseEnv(E);
  end;
  Chk('S29-F2 yeniden acilis satir=50 ve hayalet yok',
    (ReopenQ(ADir, 'SELECT COUNT(*) FROM t') = 50) and
    (ReopenQ(ADir, 'SELECT COUNT(*) FROM t WHERE id >= 100') = 0),
    'COUNT=' + IntToStr(ReopenQ(ADir, 'SELECT COUNT(*) FROM t')));
  ok := VerifyPath(ADir, rep);
  Chk('S29-F2 WAL yazim hatasi sonrasi butunluk', ok, rep);
end;

procedure TestFsyncFault(const ADir: string);
var
  E: TEnv;
  raised, cpOk: Boolean;
  emsg, rep: string;
  ok: Boolean;
  i: Integer;
begin
  WipeDir(ADir);
  OpenEnv(ADir, True, E);
  try
    E.Sq.Exec('CREATE TABLE t (id INTEGER PRIMARY KEY, v INTEGER)');
    E.Sq.Exec('BEGIN');
    for i := 1 to 20 do
      E.Sq.Exec('INSERT INTO t (id, v) VALUES (' + IntToStr(i) +
        ', ' + IntToStr(i) + ')');
    E.Sq.Exec('COMMIT');

    E.BeC.Engine.Wal.DebugSetSyncFault(True);
    raised := False;
    emsg := '';
    try
      try
        E.Sq.Exec('INSERT INTO t (id, v) VALUES (99, 99)');
      except
        on Ex: Exception do
        begin
          raised := True;
          emsg := Ex.ClassName + ': ' + Ex.Message;
        end;
      end;
    finally
      E.BeC.Engine.Wal.DebugSetSyncFault(False);
    end;
    Chk('S29-F3 commit fsync hatasi istisna verdi', raised, emsg);
    try
      E.Sq.Exec('ROLLBACK');
    except
      on Ex: Exception do
        Info('S29-F3 rollback notu: ' + Ex.ClassName + ': ' + Ex.Message);
    end;
  finally
    CloseEnv(E);
  end;
  Chk('S29-F3 fsync hatasi sonrasi satir=20 ve hayalet yok',
    (ReopenQ(ADir, 'SELECT COUNT(*) FROM t') = 20) and
    (ReopenQ(ADir, 'SELECT COUNT(*) FROM t WHERE id = 99') = 0),
    'COUNT=' + IntToStr(ReopenQ(ADir, 'SELECT COUNT(*) FROM t')));
  ok := VerifyPath(ADir, rep);
  Chk('S29-F3 commit fsync hatasi sonrasi butunluk', ok, rep);

  { Checkpoint fsync hatasi: WAL'de senkronsuz cerceve birakilir. }
  OpenEnv(ADir, False, E);
  try
    E.BeC.DurableOnFlush := False;
    E.Sq.Exec('INSERT INTO t (id, v) VALUES (99, 99)');
    E.BeC.Engine.Wal.DebugSetSyncFault(True);
    raised := False;
    emsg := '';
    try
      try
        cpOk := E.BeC.Engine.Checkpoint(True);
      except
        on Ex: Exception do
        begin
          raised := True;
          cpOk := False;
          emsg := Ex.ClassName + ': ' + Ex.Message;
        end;
      end;
    finally
      E.BeC.Engine.Wal.DebugSetSyncFault(False);
      E.BeC.DurableOnFlush := True;
    end;
    Chk('S29-F3 checkpoint fsync hatasi istisna verdi', raised and not cpOk, emsg);
    { Surec olumu: senkronsuz WAL cercevesi kalici olmamali. }
    E.BeC.Engine.SimulateCrash;
  finally
    CloseEnv(E);
  end;
  Chk('S29-F3 checkpoint hatasi sonrasi satir=20',
    ReopenQ(ADir, 'SELECT COUNT(*) FROM t') = 20,
    'COUNT=' + IntToStr(ReopenQ(ADir, 'SELECT COUNT(*) FROM t')));
  ok := VerifyPath(ADir, rep);
  Chk('S29-F3 checkpoint fsync hatasi sonrasi butunluk', ok, rep);
end;

{ ------------------------------------------------------------------ }
{ Coklu surec ayni PK yarisi                                          }
{ ------------------------------------------------------------------ }

procedure MarkerTouch(const APath: string);
var
  f: TFileStream;
  b: Byte;
begin
  b := 1;
  f := TFileStream.Create(APath, fmCreate);
  try
    f.WriteBuffer(b, 1);
  finally
    f.Free;
  end;
end;

function WaitForFile(const APath: string; AMs: Integer): Boolean;
var
  t0: QWord;
begin
  if FileExists(APath) then Exit(True);
  t0 := GetTickCount64;
  while (GetTickCount64 - t0) < QWord(AMs) do
  begin
    Sleep(10);
    if FileExists(APath) then Exit(True);
  end;
  Result := FileExists(APath);
end;

procedure RunRaceChild;
var
  dbdir, go, ready, cid: string;
  E: TEnv;
  ok: Boolean;
begin
  dbdir := ParamStr(2);
  go := ParamStr(3);
  ready := ParamStr(4);
  cid := ParamStr(5);
  OpenEnv(dbdir, False, E);
  try
    MarkerTouch(ready);
    if not WaitForFile(go, 15000) then
      Halt(12);
    ok := False;
    try
      E.Sq.Exec('INSERT INTO r (id, v) VALUES (7, ' + IntToStr(StrToIntDef(cid, 0)) + ')');
      ok := True;
    except
      on Ex: Exception do
      begin
        WriteLn('CHILD-', cid, ' ', Ex.ClassName, ': ', Ex.Message);
        Flush(Output);
      end;
    end;
    if ok then
      Halt(10)
    else
      Halt(11);
  finally
    CloseEnv(E);
  end;
end;

procedure TestSamePkRace(const ADir: string);
var
  E: TEnv;
  P: array[0..RACE_PROCS - 1] of TProcess;
  ready, go, outS: string;
  i, rc, successCnt, failCnt: Integer;
  ok: Boolean;
  rep: string;
  buf: array[0..4095] of AnsiChar;
  n: LongInt;
begin
  WipeDir(ADir);
  OpenEnv(ADir, True, E);
  try
    E.Sq.Exec('CREATE TABLE r (id INTEGER PRIMARY KEY, v INTEGER)');
  finally
    CloseEnv(E);
  end;
  go := IncludeTrailingPathDelimiter(ADir) + 'go.tmp';
  for i := 0 to RACE_PROCS - 1 do
  begin
    ready := IncludeTrailingPathDelimiter(ADir) + 'ready' + IntToStr(i) + '.tmp';
    DeleteFile(ready);
    P[i] := TProcess.Create(nil);
    P[i].Executable := GExe;
    P[i].Parameters.Add('race');
    P[i].Parameters.Add(IncludeTrailingPathDelimiter(ADir));
    P[i].Parameters.Add(go);
    P[i].Parameters.Add(ready);
    P[i].Parameters.Add(IntToStr(i + 1));
    P[i].Options := [poUsePipes, poStderrToOutput];
    P[i].Execute;
  end;
  ok := True;
  for i := 0 to RACE_PROCS - 1 do
    if not WaitForFile(IncludeTrailingPathDelimiter(ADir) + 'ready' +
      IntToStr(i) + '.tmp', 15000) then
    begin
      ok := False;
      Info('race cocuk hazir olmadi i=' + IntToStr(i));
    end;
  MarkerTouch(go);
  successCnt := 0;
  failCnt := 0;
  for i := 0 to RACE_PROCS - 1 do
  begin
    outS := '';
    repeat
      n := P[i].Output.Read(buf, SizeOf(buf));
      if n > 0 then
        outS := outS + Copy(buf, 1, n);
    until n <= 0;
    P[i].WaitOnExit;
    rc := P[i].ExitStatus;
    P[i].Free;
    if outS <> '' then
      Info('race cocuk ' + IntToStr(i) + ': ' + Trim(outS));
    if rc = 10 then
      Inc(successCnt)
    else if rc = 11 then
      Inc(failCnt)
    else
      Info('race cocuk beklenmeyen rc=' + IntToStr(rc) + ' i=' + IntToStr(i));
  end;
  Chk('S29-F4 tum cocuklar hazir', ok, '');
  Chk('S29-F4 ayni PK yarisinda tam bir kazanan',
    successCnt = 1, 'basarili=' + IntToStr(successCnt) + ' basarisiz=' +
    IntToStr(failCnt) + ' toplam=' + IntToStr(RACE_PROCS));
  Chk('S29-F4 veritabaninda tek satir',
    ReopenQ(ADir, 'SELECT COUNT(*) FROM r WHERE id = 7') = 1,
    'COUNT=' + IntToStr(ReopenQ(ADir, 'SELECT COUNT(*) FROM r WHERE id = 7')));
  ok := VerifyPath(ADir, rep);
  Chk('S29-F4 yaris sonrasi butunluk', ok, rep);
end;

var
  work: string;
begin
  GPass := 0;
  GFail := 0;
  if (ParamCount >= 1) and (ParamStr(1) = 'race') then
  begin
    RunRaceChild;
    Exit;
  end;
  GExe := ExpandFileName(ParamStr(0));
  work := IncludeTrailingPathDelimiter(ExtractFilePath(ParamStr(0)) + 'work');
  ForceDirectories(work);
  try
    TestOOM(work + 'oom');
    TestWalWriteFault(work + 'wal');
    TestFsyncFault(work + 'fsync');
    TestSamePkRace(work + 'race');
  except
    on E: Exception do
    begin
      Inc(GFail);
      WriteLn('FAIL S29-F beklenmeyen istisna: ', E.ClassName, ': ', E.Message);
    end;
  end;
  WipeDir(work + 'oom');
  WipeDir(work + 'wal');
  WipeDir(work + 'fsync');
  WipeDir(work + 'race');
  WriteLn('TOPLAM PASS=', GPass, ' FAIL=', GFail);
  Halt(GFail);
end.
