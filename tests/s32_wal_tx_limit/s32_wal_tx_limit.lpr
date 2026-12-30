program s32_wal_tx_limit;
{ SKILL32 §3: buyuk transaction WAL tampon siniri davranisi.
  Tasarim B (belgeli tx boyutu siniri):
  - sinir altindaki islem commit edilir,
  - siniri asan indeksli DELETE/UPDATE tek islem COMMIT'te ecLimit ile
    REDDEDILIR (otomatik parcalama YOK),
  - onceki onayli satirlar ayni oturumda ve reopen sonrasi korunur,
  - reddedilen islem hayalet satir birakmaz,
  - sinir kaldirilinca ayni buyuk islem commit edilir,
  - checkpoint + reopen + bagimsiz COUNT/SUM oracle + VerifyEx.
  Kullanim: s32_wal_tx_limit [dizin] }
{$mode delphi}{$H+}

uses
  {$IFDEF UNIX}cthreads, BaseUnix,{$ENDIF}
  {$IFDEF WINDOWS}Windows,{$ENDIF}
  SysUtils, Classes, Process, VDbMM, VDbBackendApi, VDbBackendV3,
  VDbPageEngine, VDbPageWal, VDbTable, VDbSql, VDbErr;

const
  BASE_ROWS = 120;
  VAL_LEN = 4000;
  BUF_CAP = 50000;
  DEL_CAP = 9000;
  CRASH_BASE = 60;
  CRASH_EXIT = 17;
  OOM_FAULT_MIN = 4096;
  OOM_SWEEPS = 8;
  OOM_ROWS = 5;

var
  GExe: string;

var
  GPass, GFail: Integer;

procedure Chk(const AName: string; ACond: Boolean; const ADetail: string);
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

procedure WipeDir(const D: string);
var
  sr: TSearchRec;
begin
  ForceDirectories(D);
  if FindFirst(IncludeTrailingPathDelimiter(D) + '*', faAnyFile, sr) = 0 then
  begin
    repeat
      if (sr.Name <> '.') and (sr.Name <> '..') then
        SysUtils.DeleteFile(IncludeTrailingPathDelimiter(D) + sr.Name);
    until FindNext(sr) <> 0;
    FindClose(sr);
  end;
end;

function ValOf(AId, AGen: Integer): string;
var
  i: Integer;
begin
  SetLength(Result, VAL_LEN);
  for i := 1 to VAL_LEN do
    Result[i] := Chr(Ord('a') + ((AId + AGen + i) mod 26));
  Result := 'g' + IntToStr(AGen) + ':x' + IntToStr(AId) + ':' + Result;
end;

function QInt(Sq: TVSql; const ASql: string): Int64;
var
  r: TSqlResult;
begin
  Result := -1;
  r := Sq.Exec(ASql);
  if (Length(r.Rows) = 1) and (Length(r.Rows[0]) >= 1) then
    Result := StrToInt64Def(Trim(r.Rows[0][0]), -1);
end;

function TryExecCode(Sq: TVSql; const ASql: string;
  out AMsg: string): string;
begin
  Result := '';
  AMsg := '';
  try
    Sq.Exec(ASql);
  except
    on E: EVDbException do
    begin
      Result := VDbErrorName(E.ErrorCode);
      AMsg := E.Message;
    end;
    on E: Exception do
    begin
      Result := E.ClassName;
      AMsg := E.Message;
    end;
  end;
end;

function VerifyDb(const APath: string; out ARep: string): Boolean;
var
  BeC: TVdbBackendV3;
begin
  ARep := '';
  Result := False;
  BeC := nil;
  try
    try
      BeC := TVdbBackendV3.CreateReadOnly(APath);
      Result := BeC.Engine.VerifyEx(vmFull, True, ARep);
    except
      on E: Exception do
      begin
        ARep := E.ClassName + ': ' + E.Message;
        Result := False;
      end;
    end;
  finally
    BeC.Free;
  end;
end;

function ReopenOracle(const ADir, ADb: string; AExpectCount: Int64;
  AGen: Integer; AExpectPrefix: Int64; out ADetail: string): Boolean;
var
  BeC: TVdbBackendV3;
  Be: IVdbBackend;
  Tb: TVTableDb;
  Sq: TVSql;
  r: TSqlResult;
  i, id: Integer;
  cnt, sm: Int64;
begin
  Result := False;
  ADetail := '';
  BeC := nil;
  Be := nil;
  try
    BeC := TVdbBackendV3.Create(ADb, False, 512, 4000);
    Be := BeC;
    Tb := TVTableDb.CreateBackend(Be);
    try
      Tb.Open(ADir);
      Sq := TVSql.Create(Tb);
      try
        cnt := QInt(Sq, 'SELECT COUNT(*) FROM t');
        sm := QInt(Sq, 'SELECT SUM(id) FROM t');
        r := Sq.Exec('SELECT id, seq, v FROM t ORDER BY id');
        if cnt <> AExpectCount then
        begin
          ADetail := 'count=' + IntToStr(cnt) + ' beklenen=' +
            IntToStr(AExpectCount);
          Exit;
        end;
        if sm <> AExpectPrefix then
        begin
          ADetail := 'sumid=' + IntToStr(sm) + ' beklenen=' +
            IntToStr(AExpectPrefix);
          Exit;
        end;
        for i := 0 to Length(r.Rows) - 1 do
        begin
          id := StrToIntDef(Trim(r.Rows[i][0]), -1);
          if (id < 1) or (id > BASE_ROWS) or
             (StrToIntDef(Trim(r.Rows[i][1]), -1) <> id + 1) or
             (Trim(r.Rows[i][2]) <> ValOf(id, AGen)) then
          begin
            ADetail := 'bozuk satir id=' + IntToStr(id);
            Exit;
          end;
        end;
        if Length(r.Rows) <> AExpectCount then
        begin
          ADetail := 'scan=' + IntToStr(Length(r.Rows));
          Exit;
        end;
        Result := True;
      finally
        FreeAndNil(Sq);
      end;
    finally
      FreeAndNil(Tb);
    end;
  except
    on E: Exception do
      ADetail := E.ClassName + ': ' + E.Message;
  end;
  Be := nil;
  BeC := nil;
end;

procedure InsAll(Sq: TVSql; AGen: Integer; AFrom, ATo: Integer);
var
  i: Integer;
begin
  for i := AFrom to ATo do
    Sq.Exec('INSERT INTO t (id, seq, v) VALUES (' + IntToStr(i) + ', ' +
      IntToStr(i) + ', ''' + ValOf(i, AGen) + ''')');
end;

procedure KillHook;
begin
  {$IFDEF WINDOWS}
  TerminateProcess(GetCurrentProcess, LongWord(CRASH_EXIT));
  {$ENDIF}
  {$IFDEF UNIX}
  fpKill(fpGetPid, SIGKILL);
  {$ENDIF}
  Halt(CRASH_EXIT);
end;

function RunChild(const AArgs: array of string; out AOut: string): Integer;
var
  P: TProcess;
  i: Integer;
  buf: array[0..4095] of AnsiChar;
  n: LongInt;
begin
  AOut := '';
  P := TProcess.Create(nil);
  try
    P.Executable := GExe;
    for i := Low(AArgs) to High(AArgs) do
      P.Parameters.Add(AArgs[i]);
    P.Options := [poUsePipes, poStderrToOutput];
    P.Execute;
    repeat
      n := P.Output.Read(buf, SizeOf(buf));
      if n > 0 then
        AOut := AOut + Copy(buf, 1, n);
    until n <= 0;
    P.WaitOnExit;
    Result := P.ExitStatus;
  finally
    P.Free;
  end;
end;

{ Cocuk: veritabani acikken (ayni surecte) bir satir ekler ve COMMIT'te
  belirtilen asamada sureci oldurur. }
procedure ChildInsertCrash(const ADb: string; AStage: Integer;
  AChildId, AGen: Integer);
var
  BeC: TVdbBackendV3;
  Be: IVdbBackend;
  Tb: TVTableDb;
  Sq: TVSql;
begin
  BeC := TVdbBackendV3.Create(ADb, False, 512, 4000);
  Be := BeC;
  BeC.WalMaxBytes := 0;
  Tb := TVTableDb.CreateBackend(Be);
  Tb.Open(ExtractFileDir(ADb));
  Sq := TVSql.Create(Tb);
  BeC.Engine.CrashAtStage := AStage;
  BeC.Engine.OnCrashPoint := @KillHook;
  Sq.Exec('BEGIN');
  Sq.Exec('INSERT INTO t (id, seq, v) VALUES (' + IntToStr(AChildId) +
    ', ' + IntToStr(AChildId) + ', ''' + ValOf(AChildId, AGen) + ''')');
  Sq.Exec('COMMIT');
  WriteLn('CHILD_SURVIVED');
  Flush(Output);
  Halt(3);
end;

{ Cocuk: normal commit sonrasi checkpoint sirasinda cokme. }
procedure ChildCpCrash(const ADb: string; AStage: Integer;
  AChildId, AGen: Integer);
var
  BeC: TVdbBackendV3;
  Be: IVdbBackend;
  Tb: TVTableDb;
  Sq: TVSql;
begin
  BeC := TVdbBackendV3.Create(ADb, False, 512, 4000);
  Be := BeC;
  BeC.WalMaxBytes := 0;
  Tb := TVTableDb.CreateBackend(Be);
  Tb.Open(ExtractFileDir(ADb));
  Sq := TVSql.Create(Tb);
  Sq.Exec('BEGIN');
  Sq.Exec('INSERT INTO t (id, seq, v) VALUES (' + IntToStr(AChildId) +
    ', ' + IntToStr(AChildId) + ', ''' + ValOf(AChildId, AGen) + ''')');
  Sq.Exec('COMMIT');
  BeC.Engine.CrashAtStage := AStage;
  BeC.Engine.OnCrashPoint := @KillHook;
  BeC.Engine.Checkpoint(True);
  WriteLn('CHILD_SURVIVED');
  Flush(Output);
  Halt(3);
end;

{ Temel veritabani: CRASH_BASE satir + ix_t_seq, checkpoint'li kapali. }
procedure InitCrashDb(const ADir, ADb: string);
var
  BeC: TVdbBackendV3;
  Be: IVdbBackend;
  Tb: TVTableDb;
  Sq: TVSql;
begin
  ForceDirectories(ADir);
  BeC := TVdbBackendV3.Create(ADb, True, 512, 4000);
  Be := BeC;
  Tb := TVTableDb.CreateBackend(Be);
  Tb.Open(ADir);
  Sq := TVSql.Create(Tb);
  try
    Sq.Exec('CREATE TABLE t (id INTEGER PRIMARY KEY, seq INTEGER, v TEXT)');
    Sq.Exec('CREATE INDEX ix_t_seq ON t(seq)');
    Sq.Exec('BEGIN');
    InsAll(Sq, 2, 1, CRASH_BASE);
    Sq.Exec('COMMIT');
    BeC.Engine.Checkpoint(True);
  finally
    FreeAndNil(Sq);
    FreeAndNil(Tb);
    Be := nil;
    BeC := nil;
  end;
end;

{ Cocuk sonrasi oracle: CRASH_BASE temel satir + istege bagli/zorunlu
  AChildId satiri. ARequire: 0=olabilir/olmayabilir, 1=olmali, 2=olmamali. }
function CrashOracle(const ADir, ADb: string; AChildId, AGen: Integer;
  ARequire: Integer; out ADetail: string): Boolean;
var
  BeC: TVdbBackendV3;
  Be: IVdbBackend;
  Tb: TVTableDb;
  Sq: TVSql;
  r: TSqlResult;
  i, id, cnt, hasChild: Integer;
  sm, expSm, expCnt: Int64;
begin
  Result := False;
  ADetail := '';
  BeC := nil;
  Be := nil;
  try
    BeC := TVdbBackendV3.Create(ADb, False, 512, 4000);
    Be := BeC;
    Tb := TVTableDb.CreateBackend(Be);
    try
      Tb.Open(ADir);
      Sq := TVSql.Create(Tb);
      try
        cnt := QInt(Sq, 'SELECT COUNT(*) FROM t');
        sm := QInt(Sq, 'SELECT SUM(id) FROM t');
        r := Sq.Exec('SELECT id, seq, v FROM t ORDER BY id');
        hasChild := 0;
        for i := 0 to Length(r.Rows) - 1 do
        begin
          id := StrToIntDef(Trim(r.Rows[i][0]), -1);
          if (id >= 1) and (id <= CRASH_BASE) then
          begin
            if (StrToIntDef(Trim(r.Rows[i][1]), -1) <> id) or
               (Trim(r.Rows[i][2]) <> ValOf(id, 2)) then
            begin
              ADetail := 'temel satir bozuk id=' + IntToStr(id);
              Exit;
            end;
          end
          else if id = AChildId then
          begin
            hasChild := 1;
            if (StrToIntDef(Trim(r.Rows[i][1]), -1) <> AChildId) or
               (Trim(r.Rows[i][2]) <> ValOf(AChildId, AGen)) then
            begin
              ADetail := 'cocuk satiri yarim/bozuk id=' + IntToStr(id);
              Exit;
            end;
          end
          else
          begin
            ADetail := 'beklenmeyen satir id=' + IntToStr(id);
            Exit;
          end;
        end;
        expCnt := CRASH_BASE + hasChild;
        expSm := Int64(CRASH_BASE) * (CRASH_BASE + 1) div 2;
        if hasChild = 1 then
          Inc(expSm, AChildId);
        if (cnt <> expCnt) or (Length(r.Rows) <> expCnt) or (sm <> expSm) then
        begin
          ADetail := Format('count=%d/%d scan=%d sum=%d/%d',
            [cnt, expCnt, Length(r.Rows), sm, expSm]);
          Exit;
        end;
        if (ARequire = 1) and (hasChild = 0) then
        begin
          ADetail := 'cocuk satiri kayboldu (durabil commit)';
          Exit;
        end;
        if (ARequire = 2) and (hasChild = 1) then
        begin
          ADetail := 'cocuk satiri kalmamaliydi';
          Exit;
        end;
        Result := True;
        ADetail := Format('count=%d sum=%d child=%d', [cnt, sm, hasChild]);
      finally
        FreeAndNil(Sq);
      end;
    finally
      FreeAndNil(Tb);
    end;
  except
    on E: Exception do
      ADetail := E.ClassName + ': ' + E.Message;
  end;
  Be := nil;
  BeC := nil;
end;

function IsCrashRc(ARc: Integer): Boolean;
begin
  Result := (ARc = CRASH_EXIT) or (ARc = -CRASH_EXIT) or (ARc = 137) or
    (ARc = -9) or (ARc = 9);
end;

function ReopenCountSum(const ADir, ADb: string; AExpectCnt,
  AExpectSum: Int64; out ADetail: string): Boolean;
var
  BeC: TVdbBackendV3;
  Be: IVdbBackend;
  Tb: TVTableDb;
  Sq: TVSql;
  cnt, sm: Int64;
begin
  Result := False;
  ADetail := '';
  BeC := nil;
  Be := nil;
  try
    BeC := TVdbBackendV3.Create(ADb, False, 512, 4000);
    Be := BeC;
    Tb := TVTableDb.CreateBackend(Be);
    try
      Tb.Open(ADir);
      Sq := TVSql.Create(Tb);
      try
        cnt := QInt(Sq, 'SELECT COUNT(*) FROM t');
        sm := QInt(Sq, 'SELECT SUM(id) FROM t');
        ADetail := Format('count=%d/%d sum=%d/%d',
          [cnt, AExpectCnt, sm, AExpectSum]);
        Result := (cnt = AExpectCnt) and (sm = AExpectSum);
      finally
        FreeAndNil(Sq);
      end;
    finally
      FreeAndNil(Tb);
    end;
  except
    on E: Exception do
      ADetail := E.ClassName + ': ' + E.Message;
  end;
  Be := nil;
  BeC := nil;
end;

var
  Dir, Db, detail, rep, msg, code, out_, cdir, cdb: string;
  BeC: TVdbBackendV3;
  Be: IVdbBackend;
  Tb: TVTableDb;
  Sq: TVSql;
  n, sm: Int64;
  expSum, expCnt: Int64;
  i, rc, skip, faults: Integer;
  raised: Boolean;

begin
  GPass := 0;
  GFail := 0;
  GExe := ParamStr(0);
  { Cocuk modlari: ayni ikili, gecerli surec olumu ile cokme enjeksiyonu. }
  if ParamCount >= 4 then
  begin
    if ParamStr(1) = 'child_pre' then
    begin
      ChildInsertCrash(ParamStr(2), VDB_CRASH_STAGE_COMMIT_PRE_SYNC,
        StrToInt(ParamStr(3)), StrToInt(ParamStr(4)));
      Exit;
    end
    else if ParamStr(1) = 'child_post' then
    begin
      ChildInsertCrash(ParamStr(2), VDB_CRASH_STAGE_COMMIT_POST_SYNC,
        StrToInt(ParamStr(3)), StrToInt(ParamStr(4)));
      Exit;
    end
    else if ParamStr(1) = 'child_cp' then
    begin
      ChildCpCrash(ParamStr(2), VDB_CRASH_STAGE_CP_BEFORE_FLUSH,
        StrToInt(ParamStr(3)), StrToInt(ParamStr(4)));
      Exit;
    end;
  end;
  if ParamCount >= 1 then
    Dir := IncludeTrailingPathDelimiter(ParamStr(1))
  else
    Dir := IncludeTrailingPathDelimiter(
      ExtractFilePath(ParamStr(0)) + 'tmp/wal_tx_limit');
  WipeDir(Dir);
  Db := IncludeTrailingPathDelimiter(Dir) + 'wal_tx_limit.odb';
  expSum := 0;
  for i := 1 to BASE_ROWS do
    Inc(expSum, i);
  BeC := nil;
  Be := nil;

  { 1) Sinir alti: BASE_ROWS indeksli INSERT tek tx, buyuk tampon ile commit. }
  BeC := TVdbBackendV3.Create(Db, True, 512, 4000);
  Be := BeC;
  Tb := TVTableDb.CreateBackend(Be);
  Tb.Open(Dir);
  Sq := TVSql.Create(Tb);
  try
    BeC.WalMaxBytes := 0;
    Sq.Exec('CREATE TABLE t (id INTEGER PRIMARY KEY, seq INTEGER, v TEXT)');
    Sq.Exec('CREATE INDEX ix_t_seq ON t(seq)');
    VdbWalDebugCommitBufMax := 32 * 1024 * 1024;
    try
      Sq.Exec('BEGIN');
      InsAll(Sq, 0, 1, BASE_ROWS);
      code := TryExecCode(Sq, 'COMMIT', msg);
      Chk('WTL1 sinir alti indeksli INSERT commit edildi', code = '',
        'code=' + code + ' msg=' + msg);
    finally
      VdbWalDebugCommitBufMax := 0;
    end;
    n := QInt(Sq, 'SELECT COUNT(*) FROM t');
    sm := QInt(Sq, 'SELECT SUM(id) FROM t');
    Chk('WTL2 canli oracle', (n = BASE_ROWS) and (sm = expSum),
      'count=' + IntToStr(n) + ' sum=' + IntToStr(sm));

    { 2) Sinir ustu indeksli DELETE tek tx: ecLimit ile reddedilmeli. }
    VdbWalDebugCommitBufMax := DEL_CAP;
    try
      Sq.Exec('BEGIN');
      Sq.Exec('DELETE FROM t WHERE seq BETWEEN 1 AND 60');
      code := TryExecCode(Sq, 'COMMIT', msg);
      WriteLn('BILGI WTL3 DELETE ret: code=', code, ' msg=', msg);
      Chk('WTL3 siniri asan indeksli DELETE ecLimit ile reddedildi',
        code = 'ecLimit', 'code=' + code + ' msg=' + msg);
      try
        Sq.Exec('ROLLBACK');
      except
        on E: Exception do ;
      end;
      n := QInt(Sq, 'SELECT COUNT(*) FROM t');
      sm := QInt(Sq, 'SELECT SUM(id) FROM t');
      Chk('WTL4 reddedilen DELETE hayalet satir birakmadi',
        (n = BASE_ROWS) and (sm = expSum),
        'count=' + IntToStr(n) + ' sum=' + IntToStr(sm));

      { 3) Sinir ustu indeksli UPDATE tek tx: ecLimit ile reddedilmeli. }
      VdbWalDebugCommitBufMax := BUF_CAP;
      Sq.Exec('BEGIN');
      Sq.Exec('UPDATE t SET seq = seq + 1000, v = v || ''x''');
      code := TryExecCode(Sq, 'COMMIT', msg);
      WriteLn('BILGI WTL5 UPDATE ret: code=', code, ' msg=', msg);
      Chk('WTL5 siniri asan indeksli UPDATE ecLimit ile reddedildi',
        code = 'ecLimit', 'code=' + code + ' msg=' + msg);
      try
        Sq.Exec('ROLLBACK');
      except
        on E: Exception do ;
      end;
      n := QInt(Sq, 'SELECT COUNT(*) FROM t');
      sm := QInt(Sq, 'SELECT SUM(id) FROM t');
      Chk('WTL6 reddedilen UPDATE veriyi bozmadi',
        (n = BASE_ROWS) and (sm = expSum),
        'count=' + IntToStr(n) + ' sum=' + IntToStr(sm));
      Chk('WTL6b red sonrasi WAL tamponu temiz',
        BeC.Engine.Wal.BufferedCount = 0,
        'buffered=' + IntToStr(BeC.Engine.Wal.BufferedCount));
    finally
      VdbWalDebugCommitBufMax := 0;
    end;

    { 4) Sinir kaldirilinca ayni DELETE commit edilir. }
    Sq.Exec('BEGIN');
    Sq.Exec('DELETE FROM t WHERE id BETWEEN 1 AND 60');
    code := TryExecCode(Sq, 'COMMIT', msg);
    Chk('WTL7 sinir kaldirilinca DELETE commit edildi', code = '',
      'code=' + code + ' msg=' + msg);
    n := QInt(Sq, 'SELECT COUNT(*) FROM t');
    sm := QInt(Sq, 'SELECT SUM(id) FROM t');
    Chk('WTL8 DELETE sonrasi canli oracle',
      (n = 60) and (sm = expSum - (60 * 61 div 2)),
      'count=' + IntToStr(n) + ' sum=' + IntToStr(sm));

    { 5) Kalan satirlarin degerini guncelle (sinirli UPDATE basarili). }
    BeC.WalMaxBytes := 0;
    VdbWalDebugCommitBufMax := 32 * 1024 * 1024;
    try
      Sq.Exec('BEGIN');
      for i := 61 to BASE_ROWS do
        Sq.Exec('UPDATE t SET seq = seq + 1, v = ''' + ValOf(i, 1) + ''' WHERE id = ' + IntToStr(i));
      code := TryExecCode(Sq, 'COMMIT', msg);
      Chk('WTL9 sinir alti UPDATE commit edildi', code = '',
        'code=' + code + ' msg=' + msg);
    finally
      VdbWalDebugCommitBufMax := 0;
    end;

    { 6) Checkpoint + kapanis. }
    Chk('WTL10 checkpoint basarili', BeC.Engine.Checkpoint(True), '');
  finally
    FreeAndNil(Sq);
    FreeAndNil(Tb);
    Be := nil;
    BeC := nil;
  end;

  { 7) Reopen + bagimsiz oracle + VerifyEx. }
  if ReopenOracle(Dir, Db, 60, 1, expSum - (60 * 61 div 2), detail) then
    Chk('WTL11 reopen oracle (COUNT/SUM/icerik)', True, detail)
  else
    Chk('WTL11 reopen oracle (COUNT/SUM/icerik)', False, detail);
  Chk('WTL12 reopen VerifyEx', VerifyDb(Db, rep), 'rapor=' + rep);

  { 8) Commit oncesi crash (COMMIT_PRE_SYNC): commit kaydi WAL'e yazildi,
       fsync yok. Reopen'da islem ya tamamen var ya tamamen yok olmali;
       yarim/bozuk satir veya VerifyEx hatasi yasak. }
  cdir := IncludeTrailingPathDelimiter(Dir) + 'crash_pre';
  WipeDir(cdir);
  cdb := cdir + 'wal_tx_limit.odb';
  InitCrashDb(cdir, cdb);
  rc := RunChild(['child_pre', cdb, '1000', '3'], out_);
  Chk('WTL13 commit-oncesi cocuk oldu (ACK yok)',
    IsCrashRc(rc) and (Pos('CHILD_SURVIVED', out_) = 0),
    Format('rc=%d cikti=%s', [rc, Trim(out_)]));
  if CrashOracle(cdir, cdb, 1000, 3, 0, detail) then
    Chk('WTL14 commit-oncesi reopen oracle (yok ya da tam)', True, detail)
  else
    Chk('WTL14 commit-oncesi reopen oracle (yok ya da tam)', False, detail);
  Chk('WTL15 commit-oncesi reopen VerifyEx', VerifyDb(cdb, rep), 'rapor=' + rep);

  { 9) Commit sonrasi crash (COMMIT_POST_SYNC): fsync basarili, ACK oncesi
       surec oldu. Satir reopen'da MUTLAKA durabil olmali. }
  cdir := IncludeTrailingPathDelimiter(Dir) + 'crash_post';
  WipeDir(cdir);
  cdb := cdir + 'wal_tx_limit.odb';
  InitCrashDb(cdir, cdb);
  rc := RunChild(['child_post', cdb, '1000', '4'], out_);
  Chk('WTL16 commit-sonrasi cocuk oldu (ACK yok)',
    IsCrashRc(rc) and (Pos('CHILD_SURVIVED', out_) = 0),
    Format('rc=%d cikti=%s', [rc, Trim(out_)]));
  if CrashOracle(cdir, cdb, 1000, 4, 1, detail) then
    Chk('WTL17 commit-sonrasi durabil satir korundu', True, detail)
  else
    Chk('WTL17 commit-sonrasi durabil satir korundu', False, detail);
  Chk('WTL18 commit-sonrasi reopen VerifyEx', VerifyDb(cdb, rep), 'rapor=' + rep);

  { 10) Checkpoint sirasinda crash (CP_BEFORE_FLUSH): commit edilmis satir
        WAL'de durur; reopen satiri korumali ve VerifyEx temiz olmali. }
  cdir := IncludeTrailingPathDelimiter(Dir) + 'crash_cp';
  WipeDir(cdir);
  cdb := cdir + 'wal_tx_limit.odb';
  InitCrashDb(cdir, cdb);
  rc := RunChild(['child_cp', cdb, '1000', '6'], out_);
  Chk('WTL22 checkpoint-oncesi cocuk oldu (ACK yok)',
    IsCrashRc(rc) and (Pos('CHILD_SURVIVED', out_) = 0),
    Format('rc=%d cikti=%s', [rc, Trim(out_)]));
  if CrashOracle(cdir, cdb, 1000, 6, 1, detail) then
    Chk('WTL23 checkpoint crash sonrasi commit korundu', True, detail)
  else
    Chk('WTL23 checkpoint crash sonrasi commit korundu', False, detail);
  Chk('WTL24 checkpoint crash reopen VerifyEx', VerifyDb(cdb, rep), 'rapor=' + rep);

  { 12) Sinir asimi / OOM enjeksiyonu: WAL limiti ile reddedilen islemde
        ve commit sirasinda tahsis hatasi enjekte edildiginde hayalet satir
        olmamali, onceki commit'ler korunmali, reopen temiz olmali. }
  cdir := IncludeTrailingPathDelimiter(Dir) + 'oom';
  WipeDir(cdir);
  cdb := cdir + 'wal_tx_limit.odb';
  InitCrashDb(cdir, cdb);
  BeC := TVdbBackendV3.Create(cdb, False, 512, 4000);
  Be := BeC;
  Tb := TVTableDb.CreateBackend(Be);
  Tb.Open(cdir);
  Sq := TVSql.Create(Tb);
  try
    BeC.Engine.WalMaxBytes := 0;
    expCnt := CRASH_BASE;
    expSum := Int64(CRASH_BASE) * (CRASH_BASE + 1) div 2;
    { 12a) WAL tampon limiti asimi: ecLimit, hayalet yok. }
    VdbWalDebugCommitBufMax := 9000;
    try
      Sq.Exec('BEGIN');
      for i := 1 to 20 do
        Sq.Exec('INSERT INTO t (id, seq, v) VALUES (' + IntToStr(2000 + i) +
          ', ' + IntToStr(2000 + i) + ', ''' + ValOf(2000 + i, 7) + ''')');
      code := TryExecCode(Sq, 'COMMIT', msg);
      WriteLn('BILGI WTL25 limit ret: code=', code, ' msg=', msg);
      Chk('WTL25 limit asimi ecLimit ile reddedildi', code = 'ecLimit',
        'code=' + code + ' msg=' + msg);
      try
        Sq.Exec('ROLLBACK');
      except
        on E: Exception do ;
      end;
      Chk('WTL26 limit asimi hayalet satir birakmadi',
        (QInt(Sq, 'SELECT COUNT(*) FROM t') = expCnt) and
        (QInt(Sq, 'SELECT SUM(id) FROM t') = expSum),
        Format('count=%d sum=%d', [QInt(Sq, 'SELECT COUNT(*) FROM t'),
          QInt(Sq, 'SELECT SUM(id) FROM t')]));
    finally
      VdbWalDebugCommitBufMax := 0;
    end;
    { 12b) OOM enjeksiyonu: COMMIT sirasinda tahsis hatasi. }
    faults := 0;
    for skip := 0 to OOM_SWEEPS - 1 do
    begin
      raised := False;
      msg := '';
      Sq.Exec('BEGIN');
      for i := 1 to OOM_ROWS do
        Sq.Exec('INSERT INTO t (id, seq, v) VALUES (' + IntToStr(3000 + skip * 10 + i) +
          ', ' + IntToStr(3000 + skip * 10 + i) + ', ''' + ValOf(3000 + skip * 10 + i, 8) + ''')');
      MMInjectFault(OOM_FAULT_MIN, skip);
      try
        try
          Sq.Exec('COMMIT');
        except
          on E: Exception do
          begin
            raised := True;
            msg := E.ClassName + ': ' + E.Message;
          end;
        end;
      finally
        MMInjectClear;
      end;
      if MMInjectHits > 0 then
        Inc(faults);
      if raised then
      begin
        WriteLn('BILGI WTL27 OOM skip=', skip, ' -> ', msg);
        try
          Sq.Exec('ROLLBACK');
        except
          on E: Exception do ;
        end;
        if (QInt(Sq, 'SELECT COUNT(*) FROM t') <> expCnt) or
           (QInt(Sq, 'SELECT SUM(id) FROM t') <> expSum) then
        begin
          Chk('WTL28 OOM hayalet satir yok (skip=' + IntToStr(skip) + ')',
            False, Format('count=%d sum=%d', [QInt(Sq, 'SELECT COUNT(*) FROM t'),
              QInt(Sq, 'SELECT SUM(id) FROM t')]));
        end;
      end
      else
      begin
        Inc(expCnt, OOM_ROWS);
        for i := 1 to OOM_ROWS do
          Inc(expSum, 3000 + skip * 10 + i);
        if (QInt(Sq, 'SELECT COUNT(*) FROM t') <> expCnt) or
           (QInt(Sq, 'SELECT SUM(id) FROM t') <> expSum) then
          Chk('WTL28 OOM commit tutarli (skip=' + IntToStr(skip) + ')',
            False, Format('count=%d/%d sum=%d/%d', [QInt(Sq,
              'SELECT COUNT(*) FROM t'), expCnt, QInt(Sq,
              'SELECT SUM(id) FROM t'), expSum]));
      end;
    end;
    Chk('WTL27 OOM enjeksiyonu commit sirasinda yuzeye cikti', faults > 0,
      'enjeksiyon=' + IntToStr(faults) + '/' + IntToStr(OOM_SWEEPS));
    Chk('WTL28 OOM sonrasi canli oracle tutarli',
      (QInt(Sq, 'SELECT COUNT(*) FROM t') = expCnt) and
      (QInt(Sq, 'SELECT SUM(id) FROM t') = expSum),
      Format('count=%d/%d sum=%d/%d', [QInt(Sq, 'SELECT COUNT(*) FROM t'),
        expCnt, QInt(Sq, 'SELECT SUM(id) FROM t'), expSum]));
    Chk('WTL29 OOM sonrasi WAL tamponu temiz',
      (BeC.Engine.Wal.BufferedCount = 0),
      'buffered=' + IntToStr(BeC.Engine.Wal.BufferedCount));
  finally
    FreeAndNil(Sq);
    FreeAndNil(Tb);
    Be := nil;
    BeC := nil;
  end;
  if ReopenCountSum(cdir, cdb, expCnt, expSum, detail) then
    Chk('WTL30 OOM/limit sonrasi reopen oracle', True, detail)
  else
    Chk('WTL30 OOM/limit sonrasi reopen oracle', False, detail);
  Chk('WTL31 OOM/limit sonrasi reopen VerifyEx', VerifyDb(cdb, rep), 'rapor=' + rep);

  WriteLn;
  WriteLn('SONUC: ', GPass, ' PASS, ', GFail, ' FAIL');
  if GFail > 0 then Halt(1);
end.
