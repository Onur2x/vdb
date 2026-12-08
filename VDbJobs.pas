unit VDbJobs;

{ SK15-05: BAKIM ZAMANLAYICISI (jobs) - motor katmani.

  NEDEN ARKA PLAN PARCACIGI YOK (olculen gerekce):
    VDbSql.TVSql.Exec ve VDbExecutor icinde hicbir kilit YOKTUR. Kilitler
    yalnizca alt katmanlarda (VDbTable indeks/conc/satir, sayfa motoru,
    WAL, paralel havuz) bulunur. Arka plan parcacigindan TVSql.Exec
    cagirmak, oturum durumu (FParams/BeginQuery) ve kilit sirasi acisindan
    YARIS uretir. Bu yuzden burada zamanlayici "isbirlikli" (cooperative)
    calisir: kayit defteri kalicidir, isler HOST'un kendi parcacigindan
    RunDue ile tetiklenir. Boylece sessiz yaris yerine acik bir sozlesme
    olur.

  KOMUT SINIRI (fail-closed):
    Bir is yalnizca BAKIM komutu calistirabilir: ANALYZE, VACUUM,
    REINDEX, CHECKPOINT, BACKUP. Cok cumleli girdi (';' iceren) ve diger
    tum komutlar REDDEDILIR. Amac: bir "is" taniminin, veriyi sessizce
    degistiren keyfi SQL'e donusmesini engellemek.

  KALICILIK:
    Duz metin defter (varsayilan: <db dizini>vdb_jobs.txt). Bicim:
      ilk satir  VDBJOBS 1
      sonra her is icin TAB ile ayrilmis alanlar:
        name, command, interval_sec, enabled(0/1), last_run_unix,
        run_count, fail_count, last_status, last_error
    Alan icindeki TAB/CR/LF ve '%' kacislanir. Yazim ".tmp" + eski dosyayi
    ".bak" yapma + rename ile yapilir; yarim yazilmis defter birakilmaz. }

{$mode delphi}{$H+}

interface

uses
  SysUtils, Classes;

const
  VDB_JOBS_FILE = 'vdb_jobs.txt';
  VDB_JOBS_MAGIC = 'VDBJOBS 1';
  VDB_JOB_MAX_INTERVAL_SEC = 365 * 86400;

type
  TVdbJob = record
    Name: string;
    Command: string;
    IntervalSec: Integer;
    Enabled: Boolean;
    LastRunUnix: Int64;
    RunCount: Integer;
    FailCount: Integer;
    LastStatus: string;   // '' | 'ok' | 'fail'
    LastError: string;
  end;
  TVdbJobArray = array of TVdbJob;

  TVdbJobRunInfo = record
    Name: string;
    Command: string;
    Status: string;
    Error: string;
  end;
  TVdbJobRunInfoArray = array of TVdbJobRunInfo;

  { Komutu calistiran dis kabuk. Basarida True doner; basarisizlikta AErr
    doldurulur (bos birakmak hata sayilir, bkz. RunDue). }
  TVdbJobRunFn = function(const ACommand: string; out AErr: string): Boolean;

{ Izınli komut anahtar sozcukleri: 'ANALYZE, VACUUM, REINDEX, CHECKPOINT, BACKUP'. }
function VdbJobAllowedKeywords: string;
{ Komutun ilk anahtar sozcugu (buyuk harf). Bos komutta ''. }
function VdbJobCommandKeyword(const ACommand: string): string;
{ Fail-closed dogrulama: tek cumle + izinli anahtar sozcuk. }
function VdbJobCommandAllowed(const ACommand: string): Boolean;
{ 'ANALYZE t' -> 'ANALYZE'; 'BACKUP TO ''x''' -> 'BACKUP'. }
{ '30 SECOND' | '5 MINUTE' | '2 HOUR' | '90' -> saniye (1..365 gun). }
function VdbJobParseIntervalSec(const AText: string; out ASec: Integer): Boolean;
{ Saniyeyi okunur metne cevirir: 'every 30s', 'every 5m', 'every 2h'. }
function VdbJobFormatInterval(ASec: Integer): string;

type
  TVdbJobRegistry = class
  private
    FPath: string;
    FJobs: TVdbJobArray;
    FLastErr: string;
    function IndexOf(const AName: string): Integer;
    procedure Seed;
  public
    constructor Create(const APath: string);
    { Defteri diskten okur. Dosya yoksa bos defter (hata degil). Bozuk
      satirlar sessizce atlanmaz: Load False doner ve FLoadError dolar. }
    function Load: Boolean;
    { Defteri diske yazar (.tmp + .bak + rename). False -> FLoadError. }
    function Save: Boolean;
    function LastError: string;
    function Count: Integer;
    function GetJob(AIndex: Integer): TVdbJob;
    { Ada gore kayit indeksi; yoksa -1. Ada gore arama buyuk/kucuk harf
      duyarsizdir (SQL tanimlayicisi gibi). }
    function Find(const AName: string): Integer;
    function Add(const AName, ACommand: string; AIntervalSec: Integer;
      out AErr: string): Boolean;
    function Remove(const AName: string): Boolean;
    function SetEnabled(const AName: string; AEnabled: Boolean): Boolean;
    { Su an calismasi gereken (etkin + zamani gelmis) is sayisi. }
    function DueCount(ANowUnix: Int64): Integer;
    { Zamani gelmis isleri calistirir. ARunner = nil ise HICBIR SEY
      calistirilmaz ve LastRun GUNCELLENMEZ (fail-closed; -1 doner).
      Aksi halde her is icin RunCount/FailCount/LastStatus/LastRun
      guncellenir ve defter bir kez kaydedilir. Donus: calistirilan is
      sayisi. }
    function RunDue(ANowUnix: Int64; ARunner: TVdbJobRunFn;
      out AReport: TVdbJobRunInfoArray; out AErr: string): Integer;
  end;

implementation

function VdbJobAllowedKeywords: string;
begin
  Result := 'ANALYZE, VACUUM, REINDEX, CHECKPOINT, BACKUP';
end;

function VdbJobCommandKeyword(const ACommand: string): string;
var
  s: string;
  i: Integer;
begin
  s := Trim(ACommand);
  i := 1;
  while (i <= Length(s)) and not (s[i] in [' ', #9, #13, #10]) do Inc(i);
  Result := UpperCase(Copy(s, 1, i - 1));
end;

function VdbJobCommandAllowed(const ACommand: string): Boolean;
var
  kw, low, s: string;
begin
  Result := False;
  s := Trim(ACommand);
  if s = '' then Exit;
  { Cok cumleli girdi KESIN reddedilir: '"is" tanimi keyfi SQL'e donusmesin. }
  if Pos(';', s) > 0 then Exit;
  kw := VdbJobCommandKeyword(s);
  low := LowerCase(kw);
  Result := (low = 'analyze') or (low = 'vacuum') or (low = 'reindex') or
    (low = 'checkpoint') or (low = 'backup');
end;

function VdbJobParseIntervalSec(const AText: string; out ASec: Integer): Boolean;
var
  s, unit_: string;
  i, n: Integer;
  num: Int64;
begin
  Result := False;
  ASec := 0;
  s := UpperCase(Trim(AText));
  if s = '' then Exit;
  i := 1;
  while (i <= Length(s)) and (s[i] >= '0') and (s[i] <= '9') do Inc(i);
  if i = 1 then Exit;                      // bastaki sayi yok
  num := StrToInt64Def(Copy(s, 1, i - 1), -1);
  if num <= 0 then Exit;
  unit_ := Trim(Copy(s, i, Length(s)));
  if (unit_ = '') or (unit_ = 'SECOND') or (unit_ = 'SECONDS') or
     (unit_ = 'SEC') or (unit_ = 'S') then
    n := 1
  else if (unit_ = 'MINUTE') or (unit_ = 'MINUTES') or (unit_ = 'MIN') or
          (unit_ = 'M') then
    n := 60
  else if (unit_ = 'HOUR') or (unit_ = 'HOURS') or (unit_ = 'H') then
    n := 3600
  else
    Exit;
  if num * n > VDB_JOB_MAX_INTERVAL_SEC then Exit;
  ASec := Integer(num * n);
  Result := True;
end;

function VdbJobFormatInterval(ASec: Integer): string;
begin
  if (ASec >= 3600) and (ASec mod 3600 = 0) then
    Result := 'every ' + IntToStr(ASec div 3600) + 'h'
  else if (ASec >= 60) and (ASec mod 60 = 0) then
    Result := 'every ' + IntToStr(ASec div 60) + 'm'
  else
    Result := 'every ' + IntToStr(ASec) + 's';
end;

{ ------------------------- kalicilik yardimcilari ------------------------- }

function Esc(const S: string): string;
begin
  Result := StringReplace(S, '%', '%%', [rfReplaceAll]);
  Result := StringReplace(Result, #9, '%T', [rfReplaceAll]);
  Result := StringReplace(Result, #13, '%R', [rfReplaceAll]);
  Result := StringReplace(Result, #10, '%N', [rfReplaceAll]);
end;

function Unesc(const S: string): string;
var
  i: Integer;
  c: Char;
begin
  Result := '';
  i := 1;
  while i <= Length(S) do
  begin
    c := S[i];
    if (c = '%') and (i < Length(S)) then
    begin
      case S[i + 1] of
        '%': begin Result := Result + '%'; Inc(i, 2); Continue; end;
        'T': begin Result := Result + #9; Inc(i, 2); Continue; end;
        'R': begin Result := Result + #13; Inc(i, 2); Continue; end;
        'N': begin Result := Result + #10; Inc(i, 2); Continue; end;
      end;
    end;
    Result := Result + c;
    Inc(i);
  end;
end;

function SplitTab(const S: string): TStringList;
var
  i: Integer;
  cur: string;
begin
  Result := TStringList.Create;
  cur := '';
  for i := 1 to Length(S) do
    if S[i] = #9 then
    begin
      Result.Add(cur);
      cur := '';
    end
    else
      cur := cur + S[i];
  Result.Add(cur);
end;

{ ------------------------------ registry --------------------------------- }

constructor TVdbJobRegistry.Create(const APath: string);
begin
  inherited Create;
  FPath := APath;
  Seed;
end;

procedure TVdbJobRegistry.Seed;
begin
  SetLength(FJobs, 0);
  FLastErr := '';
end;

function TVdbJobRegistry.LastError: string;
begin
  Result := FLastErr;
end;

function TVdbJobRegistry.Count: Integer;
begin
  Result := Length(FJobs);
end;

function TVdbJobRegistry.GetJob(AIndex: Integer): TVdbJob;
begin
  if (AIndex >= 0) and (AIndex < Length(FJobs)) then
    Result := FJobs[AIndex]
  else
    FillChar(Result, SizeOf(Result), 0);
end;

function TVdbJobRegistry.IndexOf(const AName: string): Integer;
var
  i: Integer;
begin
  Result := -1;
  for i := 0 to High(FJobs) do
    if SameText(FJobs[i].Name, AName) then Exit(i);
end;

function TVdbJobRegistry.Find(const AName: string): Integer;
begin
  Result := IndexOf(AName);
end;

function TVdbJobRegistry.Load: Boolean;
var
  sl, f: TStringList;
  i: Integer;
  j: TVdbJob;
begin
  Result := False;
  FLastErr := '';
  Seed;
  if not FileExists(FPath) then Exit(True);   // defter yok = bos defter
  sl := TStringList.Create;
  f := nil;
  try
    try
      sl.LoadFromFile(FPath);
    except
      on E: Exception do
      begin
        FLastErr := 'defter okunamadi: ' + E.Message;
        Exit(False);
      end;
    end;
    if (sl.Count = 0) or (Trim(sl[0]) <> VDB_JOBS_MAGIC) then
    begin
      FLastErr := 'defter basligi gecersiz (beklenen "' + VDB_JOBS_MAGIC + '")';
      Exit(False);
    end;
    for i := 1 to sl.Count - 1 do
    begin
      if Trim(sl[i]) = '' then Continue;
      if sl[i][1] = '#' then Continue;
      f := SplitTab(sl[i]);
      if f.Count <> 9 then
      begin
        FLastErr := Format('defter satiri %d: 9 alan bekleniyordu, %d bulundu',
          [i + 1, f.Count]);
        Exit(False);
      end;
      j.Name := Unesc(f[0]);
      j.Command := Unesc(f[1]);
      j.IntervalSec := StrToIntDef(f[2], -1);
      j.Enabled := (Trim(f[3]) = '1');
      j.LastRunUnix := StrToInt64Def(f[4], 0);
      j.RunCount := StrToIntDef(f[5], 0);
      j.FailCount := StrToIntDef(f[6], 0);
      j.LastStatus := Unesc(f[7]);
      j.LastError := Unesc(f[8]);
      if (j.Name = '') or (j.IntervalSec <= 0) then
      begin
        FLastErr := Format('defter satiri %d: ad/aralik gecersiz', [i + 1]);
        Exit(False);
      end;
      SetLength(FJobs, Length(FJobs) + 1);
      FJobs[High(FJobs)] := j;
    end;
    Result := True;
  finally
    if f <> nil then f.Free;
    sl.Free;
  end;
end;

function TVdbJobRegistry.Save: Boolean;
var
  sl: TStringList;
  i: Integer;
  j: TVdbJob;
  tmp, bak: string;
begin
  Result := False;
  FLastErr := '';
  sl := TStringList.Create;
  try
    sl.Add(VDB_JOBS_MAGIC);
    for i := 0 to High(FJobs) do
    begin
      j := FJobs[i];
      sl.Add(Esc(j.Name) + #9 + Esc(j.Command) + #9 +
        IntToStr(j.IntervalSec) + #9 + IntToStr(Ord(j.Enabled)) + #9 +
        IntToStr(j.LastRunUnix) + #9 + IntToStr(j.RunCount) + #9 +
        IntToStr(j.FailCount) + #9 + Esc(j.LastStatus) + #9 +
        Esc(j.LastError));
    end;
    tmp := FPath + '.tmp';
    bak := FPath + '.bak';
    try
      sl.SaveToFile(tmp);
    except
      on E: Exception do
      begin
        FLastErr := 'defter yazilamadi: ' + E.Message;
        Exit(False);
      end;
    end;
    { Eski defter silinmez, .bak olarak saklanir (veri kaybi yok). }
    if FileExists(FPath) then
    begin
      if FileExists(bak) then SysUtils.DeleteFile(bak);
      if not RenameFile(FPath, bak) then
      begin
        FLastErr := 'defter eski surumu .bak yapilamadi: ' + FPath;
        Exit(False);
      end;
    end;
    if not RenameFile(tmp, FPath) then
    begin
      FLastErr := 'defter yeni surumu yazilamadi: ' + FPath;
      Exit(False);
    end;
    Result := True;
  finally
    sl.Free;
  end;
end;

function TVdbJobRegistry.Add(const AName, ACommand: string;
  AIntervalSec: Integer; out AErr: string): Boolean;
var
  j: TVdbJob;
begin
  Result := False;
  AErr := '';
  if Trim(AName) = '' then
  begin
    AErr := 'is adi bos olamaz';
    Exit;
  end;
  if IndexOf(AName) >= 0 then
  begin
    AErr := Format('"%s" adli is zaten var', [AName]);
    Exit;
  end;
  if not VdbJobCommandAllowed(ACommand) then
  begin
    AErr := Format('is komutu izinli degil: yalnizca %s (tek cumle)',
      [VdbJobAllowedKeywords]);
    Exit;
  end;
  if (AIntervalSec <= 0) or (AIntervalSec > VDB_JOB_MAX_INTERVAL_SEC) then
  begin
    AErr := Format('aralik 1..%d saniye olmali', [VDB_JOB_MAX_INTERVAL_SEC]);
    Exit;
  end;
  FillChar(j, SizeOf(j), 0);
  j.Name := Trim(AName);
  j.Command := Trim(ACommand);
  j.IntervalSec := AIntervalSec;
  j.Enabled := True;
  j.LastStatus := '';
  SetLength(FJobs, Length(FJobs) + 1);
  FJobs[High(FJobs)] := j;
  Result := True;
end;

function TVdbJobRegistry.Remove(const AName: string): Boolean;
var
  i, k: Integer;
begin
  Result := False;
  i := IndexOf(AName);
  if i < 0 then Exit;
  for k := i to High(FJobs) - 1 do
    FJobs[k] := FJobs[k + 1];
  SetLength(FJobs, Length(FJobs) - 1);
  Result := True;
end;

function TVdbJobRegistry.SetEnabled(const AName: string; AEnabled: Boolean): Boolean;
var
  i: Integer;
begin
  Result := False;
  i := IndexOf(AName);
  if i < 0 then Exit;
  FJobs[i].Enabled := AEnabled;
  Result := True;
end;

function VdbJobIsDue(const AJob: TVdbJob; ANowUnix: Int64): Boolean;
begin
  Result := False;
  if not AJob.Enabled then Exit;
  if AJob.IntervalSec <= 0 then Exit;
  { Hic calismamis is ilk firsatta calisir. }
  if AJob.LastRunUnix <= 0 then Exit(True);
  Result := (ANowUnix - AJob.LastRunUnix) >= AJob.IntervalSec;
end;

function TVdbJobRegistry.DueCount(ANowUnix: Int64): Integer;
var
  i: Integer;
begin
  Result := 0;
  for i := 0 to High(FJobs) do
    if VdbJobIsDue(FJobs[i], ANowUnix) then Inc(Result);
end;

function TVdbJobRegistry.RunDue(ANowUnix: Int64; ARunner: TVdbJobRunFn;
  out AReport: TVdbJobRunInfoArray; out AErr: string): Integer;
var
  i: Integer;
  ok: Boolean;
  emsg: string;
  ri: TVdbJobRunInfo;
  any: Boolean;
  dueIdx: array of Integer;
begin
  Result := 0;
  AErr := '';
  SetLength(AReport, 0);
  if not Assigned(ARunner) then
  begin
    { Fail-closed: kosucu yoksa is "calismis gibi" gosterilmez. }
    AErr := 'is kosucusu tanimli degil (RunDue icin bir runner gerekli)';
    Exit(-1);
  end;
  { Due kumesi ONCE sabitlenir: kosucu defteri degistirse bile her is en
    fazla bir kez calisir. }
  SetLength(dueIdx, 0);
  for i := 0 to High(FJobs) do
    if VdbJobIsDue(FJobs[i], ANowUnix) then
    begin
      SetLength(dueIdx, Length(dueIdx) + 1);
      dueIdx[High(dueIdx)] := i;
    end;

  any := False;
  for i := 0 to High(dueIdx) do
  begin
    ok := False;
    emsg := '';
    try
      ok := ARunner(FJobs[dueIdx[i]].Command, emsg);
    except
      on E: Exception do
      begin
        ok := False;
        emsg := E.ClassName + ': ' + E.Message;
      end;
    end;
    { Basarida hata metni birakmak celiski: hata sayilir. }
    if ok and (Trim(emsg) <> '') then ok := False;
    if not ok and (Trim(emsg) = '') then
      emsg := 'kosucu basarisiz dondu (ayrinti vermedi)';

    Inc(FJobs[dueIdx[i]].RunCount);
    if ok then
    begin
      FJobs[dueIdx[i]].LastStatus := 'ok';
      FJobs[dueIdx[i]].LastError := '';
    end
    else
    begin
      Inc(FJobs[dueIdx[i]].FailCount);
      FJobs[dueIdx[i]].LastStatus := 'fail';
      FJobs[dueIdx[i]].LastError := emsg;
    end;
    { Deneme yapildi: sonraki zamanlama buna gore hesaplanir. }
    FJobs[dueIdx[i]].LastRunUnix := ANowUnix;
    any := True;

    ri.Name := FJobs[dueIdx[i]].Name;
    ri.Command := FJobs[dueIdx[i]].Command;
    if ok then ri.Status := 'ok' else ri.Status := 'fail';
    ri.Error := emsg;
    SetLength(AReport, Length(AReport) + 1);
    AReport[High(AReport)] := ri;
  end;

  if any then
    if not Save then
    begin
      AErr := 'isler calisti ama defter yazilamadi: ' + FLastErr;
      Exit(-1);
    end;
  Result := Length(AReport);
end;

end.
