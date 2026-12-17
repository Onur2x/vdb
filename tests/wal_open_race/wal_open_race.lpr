program wal_open_race;
{ SKILL23 §4/§5 regresyon kapisi: bench_scale 1M S8'de olculen yaris.
  Ana oturum kapaninca (son oturum, WAL bos) `.wal` silinir. Hemen ardindan
  ayni veritabanini ES ZAMANLI acan yazici oturumlar WAL dosyasini kilit
  ALMADAN olusturuyor/kirpiyordu: biri fmCreate ile 0 bayta kirparken digeri
  ReadHeader'da 'WAL dosyasi cok kucuk (0 bayt)' aliyordu.
  Kirmizi: eski kodda (FWal.Open kilit oncesi) bu hata tekrarlanir.
  Yesil: WAL acma/olusturma/kirpma acilis kilidi altinda; 0 hata. }
{$mode delphi}{$H+}
uses
  {$IFDEF UNIX}cthreads,{$ENDIF}
  SysUtils, Classes, VDbFactory, VDbBackendApi, VDbBackendV3,
  VDbTable, VDbSql;

const
  WORKERS = 12;
  ROUNDS = 150;

var
  GDir, GDb: string;
  GStart: Integer;
  GErr: array[0..WORKERS - 1] of string;
  GOk: array[0..WORKERS - 1] of Integer;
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

type
  TOpenThread = class(TThread)
  private
    FIndex: Integer;
  protected
    procedure Execute; override;
  public
    constructor Create(AIndex: Integer);
  end;

constructor TOpenThread.Create(AIndex: Integer);
begin
  inherited Create(True);
  FreeOnTerminate := False;
  FIndex := AIndex;
end;

procedure TOpenThread.Execute;
var
  Be: IVdbBackend;
  Tb: TVTableDb;
  stage: string;
begin
  stage := 'acilis';
  try
    while GStart = 0 do Sleep(0);
    Be := nil;
    try
      VdbOpenWithBusyTimeout(GDb, Be, 5000, False);
      Tb := TVTableDb.CreateBackend(Be);
      try
        stage := 'sema';
        Tb.Open(GDir);
        stage := 'kapanis';
      finally
        Tb.Free;
      end;
      Be := nil;
      GOk[FIndex] := 1;
    except
      on E: Exception do
        GErr[FIndex] := stage + ': ' + E.ClassName + ': ' + E.Message;
    end;
  except
    on E: Exception do
      GErr[FIndex] := 'dis: ' + E.ClassName + ': ' + E.Message;
  end;
end;

procedure WaitWorkers;
var
  i: Integer;
  all: Boolean;
begin
  repeat
    Sleep(1);
    all := True;
    for i := 0 to WORKERS - 1 do
      if GErr[i] = '' then
        all := False;
  until all;
end;

var
  i, r, okAll, walSmall, otherErr: Integer;
  thr: array[0..WORKERS - 1] of TOpenThread;
  Be: TVdbBackendV3;
  Tb: TVTableDb;
  Sq: TVSql;
  firstErr: string;
  allOk: Boolean;

begin
  GPass := 0;
  GFail := 0;
  GDir := IncludeTrailingPathDelimiter(GetTempDir) +
    'vdb_wal_open_race_' + IntToStr(GetProcessID);
  Wipe(GDir);
  GDb := IncludeTrailingPathDelimiter(GDir) + 'race.odb';

  { Hazirla: tablo + 1 satir; kapanista WAL bos -> silinir. }
  Be := TVdbBackendV3.Create(GDb);
  Tb := TVTableDb.CreateBackend(Be);
  Tb.Open(GDir);
  Sq := TVSql.Create(Tb);
  Sq.Exec('CREATE TABLE t (id INTEGER PRIMARY KEY, v INTEGER)');
  Sq.Exec('INSERT INTO t (id, v) VALUES (1, 1)');
  Sq.Free;
  Tb.Free;
  Be := nil;

  Chk('WOR0 hazirlik sonrasi WAL silinmis', not FileExists(GDb + '.wal'),
    'wal=' + BoolToStr(FileExists(GDb + '.wal'), True));

  okAll := 0;
  walSmall := 0;
  otherErr := 0;
  firstErr := '';
  for r := 1 to ROUNDS do
  begin
    for i := 0 to WORKERS - 1 do
    begin
      GErr[i] := '';
      GOk[i] := 0;
      thr[i] := TOpenThread.Create(i);
    end;
    GStart := 0;
    for i := 0 to WORKERS - 1 do thr[i].Start;
    Sleep(1);
    GStart := 1;
    allOk := True;
    for i := 0 to WORKERS - 1 do
    begin
      thr[i].WaitFor;
      if GErr[i] <> '' then
      begin
        allOk := False;
        if Pos('WAL dosyasi cok kucuk', GErr[i]) > 0 then
          Inc(walSmall)
        else
          Inc(otherErr);
        if firstErr = '' then
          firstErr := Format('r=%d w=%d %s', [r, i, GErr[i]]);
      end;
      thr[i].Free;
    end;
    if allOk then Inc(okAll);
  end;

  Chk('WOR1 es zamanli acilis hatalari sifir', (walSmall = 0) and (otherErr = 0),
    Format('tur=%d/%d tamam=%d walCokKucuk=%d diger=%d ilk=%s',
      [ROUNDS, ROUNDS, okAll, walSmall, otherErr, firstErr]));
  Chk('WOR2 tum turlar tamam', okAll = ROUNDS,
    Format('tamam=%d/%d', [okAll, ROUNDS]));

  WriteLn(Format('SONUC: %d PASS, %d FAIL', [GPass, GFail]));
  if GFail = 0 then Halt(0) else Halt(1);
end.
