program schema_busy_retry;
{ SKILL23 soak900f T10 regresyon kapisi: LoadSchema 60 deneme (2 ms) sonunda
  GECICI 'mesgul' hatasini yutup 'sema katalogu okunamadi' (ecSchemaCorrupt)
  olarak maskeliyordu. Baska OTURUM (ayri surec) tam yazma kilidini >120 ms
  tuttugunda acik (busy=0) oturumun sema okumasi ecSchemaCorrupt yerine
  ORIGINAL gecici hatayi yeniden yukseltmelidir. Kilit birakildiktan sonra
  acilis basarili olmalidir. Windows'ta dosya kilitleri surec bazli oldugu
  icin kilidi tutan ayri bir cocuk surecte kosar. }
{$mode delphi}{$H+}
uses
  {$IFDEF UNIX}cthreads,{$ENDIF}
  SysUtils, Classes, Process, VDbFactory, VDbBackendApi, VDbBackendV3,
  VDbTable, VDbSql, VDbErr, VDbPageStore;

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
  if FindFirst(d2 + '*', faAnyFile, sr) = 0 then
  begin
    repeat
      if (sr.Name <> '.') and (sr.Name <> '..') then
        SysUtils.DeleteFile(d2 + sr.Name);
    until FindNext(sr) <> 0;
    FindClose(sr);
  end;
end;

procedure TouchFlag(const APath: string);
var
  f: TextFile;
begin
  AssignFile(f, APath);
  Rewrite(f);
  CloseFile(f);
end;

function WaitFlag(const APath: string; ATimeoutMs: Integer): Boolean;
var
  t0: QWord;
begin
  t0 := GetTickCount64;
  while not FileExists(APath) do
  begin
    if GetTickCount64 - t0 > QWord(ATimeoutMs) then Exit(False);
    Sleep(5);
  end;
  Result := True;
end;

{ Cocuk surec: tam yazma kilidini alir, bayragi birakir, bitis bayragini
  bekler, sonra kilidi birakir. }
function RunHoldChild(const ADb, ADir: string): Integer;
var
  Be: TVdbBackendV3;
  flagHold, flagDone: string;
begin
  Result := 10;
  flagHold := IncludeTrailingPathDelimiter(ADir) + 'hold.flag';
  flagDone := IncludeTrailingPathDelimiter(ADir) + 'done.flag';
  Be := TVdbBackendV3.Create(ADb);
  try
    try
      Be.Engine.Store.AcquireWrite;
      try
        TouchFlag(flagHold);
        if not WaitFlag(flagDone, 60000) then Exit(12);
      finally
        Be.Engine.Store.ReleaseWrite;
      end;
      Result := 0;
    except
      Result := 13;
    end;
  finally
    Be := nil;
  end;
end;

var
  BeSetup, BeB, BeChild: TVdbBackendV3;
  TbSetup, TbB: TVTableDb;
  SqSetup: TVSql;
  P: TProcess;
  err: string;
  flagHold, flagDone, exe: string;
  rc: Integer;

begin
  if (ParamCount >= 3) and (ParamStr(1) = 'hold') then
  begin
    Halt(RunHoldChild(ParamStr(2), ParamStr(3)));
  end;
  GPass := 0;
  GFail := 0;
  GDir := IncludeTrailingPathDelimiter(GetTempDir) +
    'vdb_schema_busy_' + IntToStr(GetProcessID);
  Wipe(GDir);
  GDb := IncludeTrailingPathDelimiter(GDir) + 'schema_busy.odb';
  flagHold := IncludeTrailingPathDelimiter(GDir) + 'hold.flag';
  flagDone := IncludeTrailingPathDelimiter(GDir) + 'done.flag';

  BeSetup := TVdbBackendV3.Create(GDb);
  TbSetup := TVTableDb.CreateBackend(BeSetup);
  TbSetup.Open(GDir);
  SqSetup := TVSql.Create(TbSetup);
  SqSetup.Exec('CREATE TABLE t (id INTEGER PRIMARY KEY, v TEXT)');
  SqSetup.Exec('INSERT INTO t (id, v) VALUES (1, ''a'')');
  FreeAndNil(SqSetup);
  FreeAndNil(TbSetup);
  BeSetup := nil;

  BeB := TVdbBackendV3.Create(GDb);
  TbB := TVTableDb.CreateBackend(BeB);

  exe := ExpandFileName(ParamStr(0));
  P := TProcess.Create(nil);
  P.Executable := exe;
  P.Parameters.Add('hold');
  P.Parameters.Add(GDb);
  P.Parameters.Add(GDir);
  P.Options := [poNoConsole];
  P.Execute;
  Chk('SB0 cocuk surec tam kilidi aldi', WaitFlag(flagHold, 10000),
    'exe=' + exe);

  err := '';
  if FileExists(flagHold) then
  begin
    try
      TbB.Open(GDir);
    except
      on E: Exception do
        err := E.ClassName + ': ' + E.Message;
    end;
  end;
  { Kirmizi asama: eski kod burada ecSchemaCorrupt 'sema katalogu okunamadi'
    firlatir; dogru davranis ORIGINAL gecici 'mesgul' hatasini korumaktir. }
  Chk('SB1 gecici mesgul hatasi maskelenmedi',
    FileExists(flagHold) and (Pos('mesgul', err) > 0) and
    (Pos('sema katalogu okunamadi', err) = 0), err);

  TouchFlag(flagDone);
  P.WaitOnExit;
  rc := P.ExitStatus;
  P.Free;
  Chk('SB2 cocuk surec temiz kapandi', rc = 0, 'rc=' + IntToStr(rc));

  err := '';
  try
    TbB.Open(GDir);
  except
    on E: Exception do
      err := E.ClassName + ': ' + E.Message;
  end;
  Chk('SB3 kilit birakildiktan sonra acilis basarili', err = '', err);

  FreeAndNil(TbB);
  BeB := nil;
  Wipe(GDir);
  if GFail > 0 then Halt(1);
  Halt(0);
end.
