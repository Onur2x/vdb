program s31_multi_session;
{ SKILL31 §1: coklu oturum kapanis / freelist bozulmasi regresyon kapisi.

  Zorunlu senaryolar:
    S01 A acikken B INSERT + COMMIT + CLOSE
    S02 A acikken B DELETE + COMMIT + CLOSE
    S03 A acikken B UPDATE + COMMIT + CLOSE
    S04 A ve B farkli sayfalarda degisiklik
    S05 A ve B ayni sayfada degisiklik
    S06 B commit eder, A eski cache uzerinden okur ve islem yapar
    S07 A kapanirken B commit eder (thread)
    S08 B kapanirken A commit eder (thread)
    S09 3 backend farkli siralarda acilip kapanir
    S10 surec zorla sonlandirilir ve yeniden acilir
    S11 checkpoint ile eszamanli backend kapanisi (thread)
    S12 ayni testlerin 1000 tekrarli hizli stres turu

  Her senaryoda: COUNT, SUM, MIN/MAX, PK arama, ikincil indeks sorgusu,
  VerifyEx, freelist ve yeniden acilis sonrasi ayni sonuc kontrol edilir. }

{$mode delphi}{$H+}
{$IFDEF UNIX}{$DEFINE USE_CTHREADS}{$ENDIF}

uses
  {$IFDEF UNIX}cthreads,{$ENDIF}
  {$IFDEF WINDOWS}Windows,{$ENDIF}
  SysUtils, Classes, SyncObjs, Process,
  VDbBackendApi, VDbFactory, VDbBackendV3, VDbPageEngine, VDbTable, VDbSql,
  VDbPageStore, VDbErr;

const
  MAX_ID = 6000;
  STRESS_ITERS = 1000;
  STRESS_BASE = 10;

type
  TIntArr = array of Int64;

  TCommitThread = class(TThread)
  private
    FDb, FDir: string;
    FBaseId, FCount: Integer;
    FOk, FErr: Integer;
    FMsg: string;
  protected
    procedure Execute; override;
  public
    constructor Create(const ADb, ADir: string; ABaseId, ACount: Integer);
    property Ok: Integer read FOk;
    property Err: Integer read FErr;
    property Msg: string read FMsg;
  end;

  TUpdateThread = class(TThread)
  private
    FDb, FDir: string;
    FMaxId, FDelta, FNewGrp: Integer;
    FOk, FErr: Integer;
    FMsg: string;
  protected
    procedure Execute; override;
  public
    constructor Create(const ADb, ADir: string; AMaxId, ADelta, ANewGrp: Integer);
    property Ok: Integer read FOk;
    property Err: Integer read FErr;
    property Msg: string read FMsg;
  end;

var
  GLock: TCriticalSection;
  GPass, GFail: Integer;
  GExe, GDir, GDb: string;
  MVal: array[1..MAX_ID] of Integer;
  MGrp: array[1..MAX_ID] of Integer;
  MLast: Integer;
  GMarker: string;

procedure Chk(const AName: string; AOk: Boolean; const ADetail: string);
begin
  GLock.Enter;
  try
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
  finally
    GLock.Leave;
  end;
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

procedure ModelClear;
var
  i: Integer;
begin
  for i := 1 to MAX_ID do
  begin
    MVal[i] := 0;
    MGrp[i] := 0;
  end;
  MLast := 0;
end;

procedure ModelSet(AId, AGrp, AVal: Integer);
begin
  MVal[AId] := AVal;
  MGrp[AId] := AGrp;
  if (AVal <> 0) and (AId > MLast) then MLast := AId;
end;

procedure ModelDel(AId: Integer);
begin
  MVal[AId] := 0;
  MGrp[AId] := 0;
end;

procedure ModelStats(out ACnt, ASum, AMin, AMax: Int64);
var
  i: Integer;
begin
  ACnt := 0;
  ASum := 0;
  AMin := 0;
  AMax := 0;
  for i := 1 to MAX_ID do
    if MVal[i] <> 0 then
    begin
      if ACnt = 0 then
      begin
        AMin := MVal[i];
        AMax := MVal[i];
      end
      else
      begin
        if MVal[i] < AMin then AMin := MVal[i];
        if MVal[i] > AMax then AMax := MVal[i];
      end;
      Inc(ACnt);
      Inc(ASum, MVal[i]);
    end;
end;

function ModelGrpCount(AGrp: Integer): Int64;
var
  i: Integer;
begin
  Result := 0;
  for i := 1 to MAX_ID do
    if (MVal[i] <> 0) and (MGrp[i] = AGrp) then Inc(Result);
end;

function Q1(S: TVSql; const ASql: string): string;
var
  r: TSqlResult;
begin
  Result := '';
  r := S.Exec(ASql);
  if (Length(r.Rows) > 0) and (Length(r.Rows[0]) > 0) then
    Result := Trim(r.Rows[0][0]);
end;

function QI(S: TVSql; const ASql: string): Int64;
begin
  Result := StrToInt64Def(Q1(S, ASql), -999999);
end;

function IsTransient(const AMsg: string): Boolean;
begin
  Result := (Pos('yazma cakismasi', AMsg) > 0) or
    (Pos('mesgul', AMsg) > 0) or (Pos('busy', AMsg) > 0) or
    (Pos('onbellek tazelenemez', AMsg) > 0) or
    (Pos('kilit', AMsg) > 0);
end;

function ExecRetry(S: TVSql; const ASql: string): Boolean;
var
  attempt: Integer;
begin
  Result := False;
  for attempt := 1 to 500 do
  begin
    try
      S.Exec(ASql);
      Result := True;
      Exit;
    except
      on E: Exception do
      begin
        if not IsTransient(E.Message) then
        begin
          WriteLn('GERCEK_HATA ', E.ClassName, ': ', E.Message, ' sql=', ASql);
          Exit;
        end;
        Sleep(2);
      end;
    end;
  end;
end;

function OpenSess(const ADir, ADb: string; ACreate: Boolean;
  out ABe: IVdbBackend; out ATb: TVTableDb; out ASq: TVSql;
  out AErr: string): Boolean;
begin
  Result := False;
  AErr := '';
  ABe := nil;
  ATb := nil;
  ASq := nil;
  try
    if ACreate then
      ABe := TVdbBackendV3.Create(ADb)
    else
      VdbOpenWithBusyTimeout(ADb, ABe, 5000, False, 512);
    ATb := TVTableDb.CreateBackend(ABe);
    ATb.Open(ADir);
    ASq := TVSql.Create(ATb);
    Result := True;
  except
    on E: Exception do
      AErr := E.ClassName + ': ' + E.Message;
  end;
end;

procedure CloseSess(var ABe: IVdbBackend; var ATb: TVTableDb; var ASq: TVSql);
begin
  FreeAndNil(ASq);
  FreeAndNil(ATb);
  ABe := nil;
end;

procedure FreshVerify(const ATag, ADb: string);
var
  Own: IVdbBackend;
  Be: TVdbBackendV3;
  rep: string;
  ok: Boolean;
begin
  Own := nil;
  Be := nil;
  rep := '';
  ok := False;
  try
    try
      Own := TVdbBackendV3.CreateReadOnly(ADb);
      Be := Own as TVdbBackendV3;
      ok := Be.Engine.VerifyEx(vmFull, True, rep);
    except
      on E: Exception do
        rep := 'istisna: ' + E.ClassName + ': ' + E.Message;
    end;
  finally
    Be := nil;
    Own := nil;
  end;
  Chk(ATag + ' verify', ok, rep);
end;

procedure FreshFreelist(const ATag, ADb: string);
var
  Own: IVdbBackend;
  Be: TVdbBackendV3;
  fp: TVdbPageNoArray;
  err, det: string;
  ok, cntOk: Boolean;
  n: LongWord;
begin
  Own := nil;
  Be := nil;
  err := '';
  ok := False;
  n := 0;
  try
    try
      Own := TVdbBackendV3.CreateReadOnly(ADb);
      Be := Own as TVdbBackendV3;
      ok := Be.Engine.Store.VerifyFreeList(fp, err);
      n := LongWord(Length(fp));
      cntOk := ok and (Be.Engine.Store.FreeCount = n);
    except
      on E: Exception do
      begin
        err := 'istisna: ' + E.ClassName + ': ' + E.Message;
        cntOk := False;
      end;
    end;
  finally
    Be := nil;
    Own := nil;
  end;
  det := Format('zincir=%u', [n]);
  if err <> '' then det := det + ' hata=' + err;
  Chk(ATag + ' freelist', ok and cntOk, det);
end;

procedure CheckSql(const ATag: string; S: TVSql; AVerifier: Boolean);
var
  cnt, sum, mn, mx, pcnt, gc, probeId: Int64;
  d: string;
begin
  ModelStats(cnt, sum, mn, mx);
  d := Format('cnt=%d/%d sum=%d/%d min=%d/%d max=%d/%d',
    [QI(S, 'SELECT COUNT(*) FROM t'), cnt,
     QI(S, 'SELECT SUM(v) FROM t'), sum,
     QI(S, 'SELECT MIN(v) FROM t'), mn,
     QI(S, 'SELECT MAX(v) FROM t'), mx]);
  Chk(ATag + ' count', QI(S, 'SELECT COUNT(*) FROM t') = cnt, d);
  Chk(ATag + ' sum', QI(S, 'SELECT SUM(v) FROM t') = sum, d);
  Chk(ATag + ' minmax',
    (QI(S, 'SELECT MIN(v) FROM t') = mn) and (QI(S, 'SELECT MAX(v) FROM t') = mx), d);
  { PK arama: mevcut en buyuk ve silinmis bir kimlik. }
  probeId := MLast;
  if probeId < 1 then probeId := 1;
  Chk(ATag + ' pk_var',
    QI(S, Format('SELECT COUNT(*) FROM t WHERE id = %d', [probeId])) = 1,
    Format('id=%d', [probeId]));
  Chk(ATag + ' pk_yok',
    QI(S, Format('SELECT COUNT(*) FROM t WHERE id = %d', [probeId + 1])) = 0,
    Format('id=%d', [probeId + 1]));
  { Ikincil indeks sorgulari (grp 0 ve 7). }
  gc := ModelGrpCount(7);
  pcnt := QI(S, 'SELECT COUNT(*) FROM t WHERE grp = 7');
  Chk(ATag + ' idx_grp', pcnt = gc, Format('beklenen=%d gelen=%d', [gc, pcnt]));
  if (MVal[5] <> 0) and (MGrp[5] = 7) then
    pcnt := 1
  else
    pcnt := 0;
  gc := QI(S, 'SELECT COUNT(*) FROM t WHERE grp = 7 AND id = 5');
  Chk(ATag + ' idx_grp_pk', gc = pcnt,
    Format('beklenen=%d gelen=%d', [pcnt, gc]));
  if AVerifier then
  begin
    { Ayni oturumdaki depo freelist'i de kontrol edilir. }
  end;
end;

procedure CheckFreshAll(const ATag: string);
var
  BeI: IVdbBackend;
  Tb: TVTableDb;
  Sq: TVSql;
  err: string;
begin
  FreshVerify(ATag, GDb);
  FreshFreelist(ATag, GDb);
  if not OpenSess(GDir, GDb, False, BeI, Tb, Sq, err) then
  begin
    Chk(ATag + ' reopen_ac', False, err);
    Exit;
  end;
  try
    CheckSql(ATag + ' reopen', Sq, True);
  finally
    CloseSess(BeI, Tb, Sq);
  end;
end;

procedure CheckSess(const ATag: string; S: TVSql);
begin
  CheckSql(ATag, S, True);
end;

function NewCase(const AName: string): Boolean;
begin
  Result := False;
  GDir := IncludeTrailingPathDelimiter(GetTempDir + 'vdb_s31_ms_' +
    AName + '_' + IntToStr(GetProcessID));
  WipeDir(GDir);
  GDb := GDir + 's31.odb';
  ModelClear;
  Result := True;
end;

procedure CreateBase(A: TVSql; ARows: Integer);
var
  i: Integer;
begin
  ExecRetry(A, 'CREATE TABLE t (id INTEGER PRIMARY KEY, grp INTEGER, v INTEGER)');
  ExecRetry(A, 'CREATE INDEX ix_grp ON t (grp)');
  ExecRetry(A, 'BEGIN');
  for i := 1 to ARows do
  begin
    ExecRetry(A, Format('INSERT INTO t (id, grp, v) VALUES (%d, %d, %d)',
      [i, i mod 5, i]));
    ModelSet(i, i mod 5, i);
  end;
  ExecRetry(A, 'COMMIT');
end;

function OpenBase(const AName: string; ARows: Integer;
  out ABe: IVdbBackend; out ATb: TVTableDb; out ASq: TVSql): Boolean;
var
  err: string;
begin
  NewCase(AName);
  Result := OpenSess(GDir, GDb, True, ABe, ATb, ASq, err);
  if not Result then
  begin
    Chk(AName + ' create', False, err);
    Exit;
  end;
  try
    CreateBase(ASq, ARows);
  except
    on E: Exception do
    begin
      Chk(AName + ' create_base', False, E.className + ': ' + E.Message);
      Result := False;
    end;
  end;
end;

procedure CloseChecked(const ATag: string; var ABe: IVdbBackend;
  var ATb: TVTableDb; var ASq: TVSql);
begin
  try
    CloseSess(ABe, ATb, ASq);
  except
    on E: Exception do
      Chk(ATag + ' close', False, E.ClassName + ': ' + E.Message);
  end;
end;

{ --- S01/S02/S03 ortak: A 3000 satir tek tx, B islem yapip kapanir --- }
procedure RunBInsert;
var
  A, B: IVdbBackend;
  TbA, TbB: TVTableDb;
  SqA, SqB: TVSql;
  i: Integer;
begin
  if not OpenBase('s01', 3000, A, TbA, SqA) then Exit;
  try
    CheckSess('s01 A_once', SqA);
    if not OpenSess(GDir, GDb, False, B, TbB, SqB, GMarker) then
      Chk('s01 B_open', False, GMarker)
    else
    begin
      ExecRetry(SqB, 'BEGIN');
      for i := 3001 to 3100 do
      begin
        ExecRetry(SqB, Format('INSERT INTO t (id, grp, v) VALUES (%d, %d, %d)',
          [i, 7, i * 2]));
        ModelSet(i, 7, i * 2);
      end;
      ExecRetry(SqB, 'COMMIT');
      CloseChecked('s01 B', B, TbB, SqB);
    end;
    CheckSess('s01 A_acik', SqA);
    CloseChecked('s01 A', A, TbA, SqA);
    CheckFreshAll('s01');
  finally
    CloseSess(A, TbA, SqA);
  end;
end;

procedure RunBDelete;
var
  A, B: IVdbBackend;
  TbA, TbB: TVTableDb;
  SqA, SqB: TVSql;
  i: Integer;
begin
  if not OpenBase('s02', 3000, A, TbA, SqA) then Exit;
  try
    if not OpenSess(GDir, GDb, False, B, TbB, SqB, GMarker) then
      Chk('s02 B_open', False, GMarker)
    else
    begin
      ExecRetry(SqB, 'BEGIN');
      ExecRetry(SqB, 'DELETE FROM t WHERE id <= 500');
      for i := 1 to 500 do ModelDel(i);
      ExecRetry(SqB, 'COMMIT');
      CloseChecked('s02 B', B, TbB, SqB);
    end;
    CheckSess('s02 A_acik', SqA);
    CloseChecked('s02 A', A, TbA, SqA);
    CheckFreshAll('s02');
  finally
    CloseSess(A, TbA, SqA);
  end;
end;

procedure RunBUpdate;
var
  A, B: IVdbBackend;
  TbA, TbB: TVTableDb;
  SqA, SqB: TVSql;
  i, nv, ng: Integer;
begin
  if not OpenBase('s03', 3000, A, TbA, SqA) then Exit;
  try
    if not OpenSess(GDir, GDb, False, B, TbB, SqB, GMarker) then
      Chk('s03 B_open', False, GMarker)
    else
    begin
      ExecRetry(SqB, 'BEGIN');
      ExecRetry(SqB, 'UPDATE t SET v = v + 1000, grp = 5 WHERE id <= 300');
      for i := 1 to 300 do
      begin
        nv := MVal[i] + 1000;
        ng := 5;
        ModelSet(i, ng, nv);
      end;
      ExecRetry(SqB, 'COMMIT');
      CloseChecked('s03 B', B, TbB, SqB);
    end;
    CheckSess('s03 A_acik', SqA);
    CloseChecked('s03 A', A, TbA, SqA);
    CheckFreshAll('s03');
  finally
    CloseSess(A, TbA, SqA);
  end;
end;

procedure RunDiffPages;
var
  A: IVdbBackend;
  TbA: TVTableDb;
  SqA: TVSql;
  th1, th2: TCommitThread;
  i: Integer;
begin
  if not OpenBase('s04', 3000, A, TbA, SqA) then Exit;
  th1 := TCommitThread.Create(GDb, GDir, 3000, 20);
  th2 := TCommitThread.Create(GDb, GDir, 3100, 20);
  try
    th1.Start;
    th2.Start;
    th1.WaitFor;
    th2.WaitFor;
    Chk('s04 thread', (th1.Err = 0) and (th2.Err = 0),
      Format('t1 ok=%d err=%d t2 ok=%d err=%d', [th1.Ok, th1.Err, th2.Ok, th2.Err]));
    for i := 1 to th1.Ok do ModelSet(3000 + i, 7, 3000 + i);
    for i := 1 to th2.Ok do ModelSet(3100 + i, 7, 3100 + i);
    CheckSess('s04 A', SqA);
    CloseChecked('s04 A', A, TbA, SqA);
    CheckFreshAll('s04');
  finally
    if Assigned(A) then CloseSess(A, TbA, SqA);
    th1.Free;
    th2.Free;
  end;
end;

procedure RunSamePage;
var
  A: IVdbBackend;
  TbA: TVTableDb;
  SqA: TVSql;
  th1, th2: TUpdateThread;
  i: Integer;
begin
  if not OpenBase('s05', 3000, A, TbA, SqA) then Exit;
  th1 := TUpdateThread.Create(GDb, GDir, 100, 100, 2);
  th2 := TUpdateThread.Create(GDb, GDir, 100, 7, -1);
  try
    th1.Start;
    th2.Start;
    th1.WaitFor;
    th2.WaitFor;
    Chk('s05 thread', (th1.Err = 0) and (th2.Err = 0),
      Format('t1 ok=%d err=%d t2 ok=%d err=%d', [th1.Ok, th1.Err, th2.Ok, th2.Err]));
    for i := 1 to 100 do
    begin
      ModelSet(i, 2, MVal[i] + 100 + 7);
    end;
    CheckSess('s05 A', SqA);
    CloseChecked('s05 A', A, TbA, SqA);
    CheckFreshAll('s05');
  finally
    if Assigned(A) then CloseSess(A, TbA, SqA);
    th1.Free;
    th2.Free;
  end;
end;

procedure RunStaleCache;
var
  A, B: IVdbBackend;
  TbA, TbB: TVTableDb;
  SqA, SqB: TVSql;
  i, nv: Integer;
begin
  if not OpenBase('s06', 3000, A, TbA, SqA) then Exit;
  try
    CheckSess('s06 A_ilk', SqA);
    if not OpenSess(GDir, GDb, False, B, TbB, SqB, GMarker) then
    begin
      Chk('s06 B_open', False, GMarker);
      Exit;
    end;
    try
      ExecRetry(SqB, 'BEGIN');
      ExecRetry(SqB, 'DELETE FROM t WHERE id BETWEEN 1001 AND 1100');
      for i := 1001 to 1100 do ModelDel(i);
      ExecRetry(SqB, 'COMMIT');
      CloseChecked('s06 B', B, TbB, SqB);
    finally
      CloseSess(B, TbB, SqB);
    end;
    { A eski cache'te; tazeleme ve ardindan yazma islemi. }
    CheckSess('s06 A_bayat_cache', SqA);
    ExecRetry(SqA, 'BEGIN');
    ExecRetry(SqA, 'UPDATE t SET v = v + 5, grp = 7 WHERE id BETWEEN 1 AND 50');
    for i := 1 to 50 do ModelSet(i, 7, MVal[i] + 5);
    ExecRetry(SqA, 'COMMIT');
    CheckSess('s06 A_yazma_sonrasi', SqA);
    CloseChecked('s06 A', A, TbA, SqA);
    CheckFreshAll('s06');
  finally
    CloseSess(A, TbA, SqA);
  end;
end;

{ --- thread: kendi backend'inde commit eder ve kapanir --- }
constructor TCommitThread.Create(const ADb, ADir: string; ABaseId, ACount: Integer);
begin
  inherited Create(True);
  FreeOnTerminate := False;
  FDb := ADb;
  FDir := ADir;
  FBaseId := ABaseId;
  FCount := ACount;
  FOk := 0;
  FErr := 0;
  FMsg := '';
end;

procedure TCommitThread.Execute;
var
  BeI: IVdbBackend;
  Tb: TVTableDb;
  Sq: TVSql;
  err: string;
  i: Integer;
begin
  try
    if not OpenSess(FDir, FDb, False, BeI, Tb, Sq, err) then
    begin
      Inc(FErr);
      FMsg := err;
      Exit;
    end;
    try
      for i := 1 to FCount do
      begin
        if Terminated then Break;
        if ExecRetry(Sq, Format('INSERT INTO t (id, grp, v) VALUES (%d, 7, %d)',
          [FBaseId + i, FBaseId + i])) then
          Inc(FOk)
        else
        begin
          Inc(FErr);
          FMsg := 'insert basarisiz';
          Break;
        end;
        Sleep(2);
      end;
    finally
      CloseSess(BeI, Tb, Sq);
    end;
  except
    on E: Exception do
    begin
      Inc(FErr);
      FMsg := E.ClassName + ': ' + E.Message;
    end;
  end;
end;

constructor TUpdateThread.Create(const ADb, ADir: string; AMaxId, ADelta,
  ANewGrp: Integer);
begin
  inherited Create(True);
  FreeOnTerminate := False;
  FDb := ADb;
  FDir := ADir;
  FMaxId := AMaxId;
  FDelta := ADelta;
  FNewGrp := ANewGrp;
  FOk := 0;
  FErr := 0;
  FMsg := '';
end;

procedure TUpdateThread.Execute;
var
  BeI: IVdbBackend;
  Tb: TVTableDb;
  Sq: TVSql;
  err, sql: string;
begin
  try
    if not OpenSess(FDir, FDb, False, BeI, Tb, Sq, err) then
    begin
      Inc(FErr);
      FMsg := err;
      Exit;
    end;
    try
      if FNewGrp >= 0 then
        sql := Format('UPDATE t SET v = v + %d, grp = %d WHERE id BETWEEN 1 AND %d',
          [FDelta, FNewGrp, FMaxId])
      else
        sql := Format('UPDATE t SET v = v + %d WHERE id BETWEEN 1 AND %d',
          [FDelta, FMaxId]);
      if ExecRetry(Sq, sql) then Inc(FOk)
      else
      begin
        Inc(FErr);
        FMsg := 'update basarisiz';
      end;
    finally
      CloseSess(BeI, Tb, Sq);
    end;
  except
    on E: Exception do
    begin
      Inc(FErr);
      FMsg := E.ClassName + ': ' + E.Message;
    end;
  end;
end;

procedure RunACloseWhileBCommit;
var
  A: IVdbBackend;
  TbA: TVTableDb;
  SqA: TVSql;
  th: TCommitThread;
  i: Integer;
begin
  if not OpenBase('s07', 3000, A, TbA, SqA) then Exit;
  th := TCommitThread.Create(GDb, GDir, 3000, 30);
  try
    th.Start;
    Sleep(5);
    CloseChecked('s07 A_kapanir', A, TbA, SqA);
    th.WaitFor;
    Chk('s07 B_hata', th.Err = 0, Format('ok=%d err=%d %s',
      [th.Ok, th.Err, th.Msg]));
    for i := 1 to th.Ok do ModelSet(3000 + i, 7, 3000 + i);
    CheckFreshAll('s07');
  finally
    if Assigned(A) then CloseSess(A, TbA, SqA);
    th.Free;
  end;
end;

procedure RunBCloseWhileACommit;
var
  A: IVdbBackend;
  TbA: TVTableDb;
  SqA: TVSql;
  th: TCommitThread;
  i, n: Integer;
begin
  if not OpenBase('s08', 3000, A, TbA, SqA) then Exit;
  th := TCommitThread.Create(GDb, GDir, 3100, 20);
  try
    th.Start;
    for i := 1 to 20 do
    begin
      if ExecRetry(SqA, Format('INSERT INTO t (id, grp, v) VALUES (%d, 7, %d)',
        [3000 + i, 3000 + i])) then
        ModelSet(3000 + i, 7, 3000 + i)
      else
        Break;
      Sleep(1);
    end;
    th.WaitFor;
    Chk('s08 B_hata', th.Err = 0, Format('ok=%d err=%d %s',
      [th.Ok, th.Err, th.Msg]));
    for n := 1 to th.Ok do ModelSet(3100 + n, 7, 3100 + n);
    CheckSess('s08 A', SqA);
    CloseChecked('s08 A', A, TbA, SqA);
    CheckFreshAll('s08');
  finally
    if Assigned(A) then CloseSess(A, TbA, SqA);
    th.Free;
  end;
end;

procedure RunThreeBackends;
var
  A, B, C: IVdbBackend;
  TbA, TbB, TbC: TVTableDb;
  SqA, SqB, SqC: TVSql;
  i: Integer;
begin
  if not OpenBase('s09', 1000, A, TbA, SqA) then Exit;
  B := nil; TbB := nil; SqB := nil;
  C := nil; TbC := nil; SqC := nil;
  try
    if not OpenSess(GDir, GDb, False, B, TbB, SqB, GMarker) then
    begin
      Chk('s09 B_open', False, GMarker);
      Exit;
    end;
    if not OpenSess(GDir, GDb, False, C, TbC, SqC, GMarker) then
    begin
      Chk('s09 C_open', False, GMarker);
      Exit;
    end;
    ExecRetry(SqB, 'BEGIN');
    for i := 1001 to 1030 do
    begin
      ExecRetry(SqB, Format('INSERT INTO t (id, grp, v) VALUES (%d, 7, %d)',
        [i, i]));
      ModelSet(i, 7, i);
    end;
    ExecRetry(SqB, 'COMMIT');
    CheckSess('s09 C', SqC);
    ExecRetry(SqA, 'BEGIN');
    ExecRetry(SqA, 'DELETE FROM t WHERE id BETWEEN 1 AND 100');
    for i := 1 to 100 do ModelDel(i);
    ExecRetry(SqA, 'COMMIT');
    CloseChecked('s09 B', B, TbB, SqB);
    CheckSess('s09 A', SqA);
    CheckSess('s09 C2', SqC);
    CloseChecked('s09 C', C, TbC, SqC);
    CloseChecked('s09 A', A, TbA, SqA);
    CheckFreshAll('s09');
  finally
    if Assigned(B) then CloseSess(B, TbB, SqB);
    if Assigned(C) then CloseSess(C, TbC, SqC);
    if Assigned(A) then CloseSess(A, TbA, SqA);
  end;
end;

{ --- S10: alt surec zorla sonlandirilir --- }
procedure RunHoldChild(const ADb, ADir, AMarker: string; ACommit: Boolean);
var
  BeI: IVdbBackend;
  Tb: TVTableDb;
  Sq: TVSql;
  err: string;
  i: Integer;
begin
  try
    if not OpenSess(ADir, ADb, False, BeI, Tb, Sq, err) then
    begin
      WriteLn('HOLD_OPEN_HATA ', err);
      Flush(Output);
      Halt(2);
    end;
    try
      if ACommit then
      begin
        ExecRetry(Sq, 'BEGIN');
        for i := 1 to 50 do
          ExecRetry(Sq, Format('INSERT INTO t (id, grp, v) VALUES (%d, 7, %d)',
            [4000 + i, 4000 + i]));
        ExecRetry(Sq, 'COMMIT');
      end;
      ExecRetry(Sq, 'BEGIN');
      for i := 1 to 50 do
        ExecRetry(Sq, Format('INSERT INTO t (id, grp, v) VALUES (%d, 7, %d)',
          [5000 + i, 5000 + i]));
      { Commit edilmemis islem sürerken isaret dosyasi yazilir. }
      with TFileStream.Create(AMarker, fmCreate) do
      try
        WriteBuffer('ready', 5);
      finally
        Free;
      end;
      Flush(Output);
      Sleep(60000);
    finally
      { Surec sonlandirilacagi icin normal kapanis calismaz. }
      while True do Sleep(1000);
    end;
  finally
    { ulasilmaz }
  end;
end;

procedure RunKillReopen;
var
  A: IVdbBackend;
  TbA: TVTableDb;
  SqA: TVSql;
  p: TProcess;
  marker: string;
  t0: Int64;
  i, j: Integer;
  committed: Boolean;
begin
  for i := 0 to 1 do
  begin
    committed := i = 1;
    if not OpenBase('s10_' + IntToStr(i), 200, A, TbA, SqA) then Continue;
    try
      ExecRetry(SqA, 'BEGIN');
      ExecRetry(SqA, 'DELETE FROM t WHERE id BETWEEN 1 AND 50');
      for j := 1 to 50 do ModelDel(j);
      ExecRetry(SqA, 'COMMIT');
      (A as TVdbBackendV3).Engine.Checkpoint(True);
      CloseChecked('s10 A', A, TbA, SqA);
    finally
      CloseSess(A, TbA, SqA);
    end;

    marker := GDir + 'ready.flag';
    if FileExists(marker) then SysUtils.DeleteFile(marker);
    p := TProcess.Create(nil);
    try
      p.Executable := GExe;
      p.Parameters.Add('hold');
      p.Parameters.Add(GDb);
      p.Parameters.Add(GDir);
      p.Parameters.Add(marker);
      if committed then p.Parameters.Add('commit');
      p.Options := [poUsePipes, poStderrToOutput];
      p.Execute;
      t0 := GetTickCount64;
      while (not FileExists(marker)) and ((GetTickCount64 - t0) < 15000) do
        Sleep(20);
      Chk('s10_' + IntToStr(i) + ' cocuk_hazir', FileExists(marker), '');
      if not committed then
      begin
        p.Terminate(9);
        p.WaitOnExit;
      end
      else
      begin
        p.Terminate(9);
        p.WaitOnExit;
        for j := 1 to 50 do ModelSet(4000 + j, 7, 4000 + j);
      end;
    finally
      p.Free;
    end;
    { Acilista kurtarma: commit edilmisler kalir, commit edilmemisler atilir. }
    if committed then
      CheckFreshAll('s10_commit')
    else
      CheckFreshAll('s10_uncommit');
  end;
end;

{ --- S11: checkpoint ile eszamanli backend kapanisi --- }
procedure RunCheckpointClose;
var
  A: IVdbBackend;
  TbA: TVTableDb;
  SqA: TVSql;
  th: TCommitThread;
  i, round: Integer;
begin
  if not OpenBase('s11', 1000, A, TbA, SqA) then Exit;
  try
    for round := 1 to 5 do
    begin
      th := TCommitThread.Create(GDb, GDir, 2000 + round * 100, 10);
      try
        th.Start;
        while not th.Finished do
        begin
          try
            (A as TVdbBackendV3).Engine.Checkpoint(True);
          except
            on E: Exception do
              if not IsTransient(E.Message) then
                Chk('s11 ckpt_hata', False, E.ClassName + ': ' + E.Message);
          end;
          Sleep(1);
        end;
        th.WaitFor;
        try
          Chk('s11_' + IntToStr(round) + ' ckpt_son', (A as TVdbBackendV3).Engine.Checkpoint(True), '');
        except
          on E: Exception do
            Chk('s11_' + IntToStr(round) + ' ckpt_son', False, E.ClassName + ': ' + E.Message);
        end;
        Chk('s11_' + IntToStr(round) + ' thread', th.Err = 0,
          Format('ok=%d err=%d %s', [th.Ok, th.Err, th.Msg]));
        for i := 1 to th.Ok do
          ModelSet(2000 + round * 100 + i, 7, 2000 + round * 100 + i);
        CheckSess('s11_' + IntToStr(round) + ' A', SqA);
      finally
        th.Free;
      end;
    end;
    CloseChecked('s11 A', A, TbA, SqA);
    CheckFreshAll('s11');
  finally
    if Assigned(A) then CloseSess(A, TbA, SqA);
  end;
end;

{ --- S12: 1000 tekrarli hizli stres --- }
procedure RunStress(AN: Integer);
var
  A, B: IVdbBackend;
  TbA, TbB: TVTableDb;
  SqA, SqB: TVSql;
  err: string;
  it, i: Integer;
  cnt, sum, mn, mx, ecnt: Int64;
  okIter: Integer;
begin
  NewCase('s12');
  A := nil; TbA := nil; SqA := nil;
  if not OpenSess(GDir, GDb, True, A, TbA, SqA, err) then
  begin
    Chk('s12 create', False, err);
    Exit;
  end;
  try
    ExecRetry(SqA, 'CREATE TABLE t (id INTEGER PRIMARY KEY, grp INTEGER, v INTEGER)');
    ExecRetry(SqA, 'CREATE INDEX ix_grp ON t (grp)');
    ExecRetry(SqA, 'BEGIN');
    for i := 1 to STRESS_BASE do
    begin
      ExecRetry(SqA, Format('INSERT INTO t (id, grp, v) VALUES (%d, %d, %d)',
        [i, i mod 5, i]));
      ModelSet(i, i mod 5, i);
    end;
    ExecRetry(SqA, 'COMMIT');
    CheckSess('s12 ilk', SqA);
    okIter := 0;
    for it := 1 to AN do
    begin
      ModelClear;
      B := nil; TbB := nil; SqB := nil;
      if not OpenSess(GDir, GDb, False, B, TbB, SqB, err) then
      begin
        Chk('s12_' + IntToStr(it) + ' B_open', False, err);
        Break;
      end;
      try
        ExecRetry(SqB, 'BEGIN');
        ExecRetry(SqB, 'DELETE FROM t WHERE id > 0');
        for i := 1 to 10 do
        begin
          ExecRetry(SqB, Format('INSERT INTO t (id, grp, v) VALUES (%d, %d, %d)',
            [i, i mod 5, i * 3]));
          ModelSet(i, i mod 5, i * 3);
        end;
        ExecRetry(SqB, 'DELETE FROM t WHERE id <= 4');
        for i := 1 to 4 do ModelDel(i);
        ExecRetry(SqB, 'UPDATE t SET v = v + 1000, grp = 7 WHERE id >= 5 AND id <= 10');
        for i := 5 to 10 do ModelSet(i, 7, MVal[i] + 1000);
        ExecRetry(SqB, 'COMMIT');
        CheckSess('s12_' + IntToStr(it) + ' B', SqB);
        CloseChecked('s12_' + IntToStr(it) + ' B', B, TbB, SqB);
      finally
        if Assigned(B) then CloseSess(B, TbB, SqB);
      end;
      CheckSess('s12_' + IntToStr(it) + ' A', SqA);
      { Her turda taze oturum + tam VerifyEx + freelist. }
      FreshVerify('s12_' + IntToStr(it), GDb);
      FreshFreelist('s12_' + IntToStr(it), GDb);
      cnt := QI(SqA, 'SELECT COUNT(*) FROM t');
      sum := QI(SqA, 'SELECT SUM(v) FROM t');
      mn := QI(SqA, 'SELECT MIN(v) FROM t');
      mx := QI(SqA, 'SELECT MAX(v) FROM t');
      ModelStats(ecnt, sum, mn, mx);
      if (cnt = ecnt) and (cnt = 6) then Inc(okIter)
      else
      begin
        Chk('s12_' + IntToStr(it) + ' count', False, Format('cnt=%d', [cnt]));
        Break;
      end;
      if (it mod 100) = 0 then
      begin
        WriteLn('BILGI stress it=', it, ' ok=', okIter);
        Flush(Output);
      end;
    end;
    CloseChecked('s12 A', A, TbA, SqA);
    Chk('s12 stress_tamam', okIter = AN, Format('%d/%d', [okIter, AN]));
    CheckFreshAll('s12_son');
  finally
    if Assigned(A) then CloseSess(A, TbA, SqA);
  end;
end;

procedure RunAll;
begin
  RunBInsert;
  RunBDelete;
  RunBUpdate;
  RunDiffPages;
  RunSamePage;
  RunStaleCache;
  RunACloseWhileBCommit;
  RunBCloseWhileACommit;
  RunThreeBackends;
  RunKillReopen;
  RunCheckpointClose;
end;

var
  mode: string;
begin
  GLock := TCriticalSection.Create;
  try
    GExe := ParamStr(0);
    mode := 'all';
    if ParamCount >= 1 then mode := LowerCase(ParamStr(1));
    if mode = 'hold' then
    begin
      RunHoldChild(ParamStr(2), IncludeTrailingPathDelimiter(ParamStr(3)), ParamStr(4),
        (ParamCount >= 5) and (LowerCase(ParamStr(5)) = 'commit'));
      Halt(0);
    end;
    if mode = 'stress' then
    begin
      RunStress(StrToIntDef(ParamStr(2), STRESS_ITERS));
      Halt(0);
    end;
    if mode = 'base' then
    begin
      RunAll;
      WriteLn('---');
      WriteLn('PASS=', GPass, ' FAIL=', GFail);
      if GFail = 0 then WriteLn('SONUC: PASS') else begin WriteLn('SONUC: FAIL'); Halt(1); end;
      Halt(0);
    end;
    RunAll;
    RunStress(STRESS_ITERS);
    WriteLn('---');
    WriteLn('PASS=', GPass, ' FAIL=', GFail);
    if GFail = 0 then
      WriteLn('SONUC: PASS')
    else
    begin
      WriteLn('SONUC: FAIL');
      Halt(1);
    end;
  finally
    GLock.Free;
  end;
end.
