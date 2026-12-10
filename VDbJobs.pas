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

  KALICILIK (SKILL16):
    Duz metin defter (varsayilan: <db dizini>vdb_jobs.txt). Bicim:
      ilk satir  VDBJOBS 2
      sonra her is icin TAB ile ayrilmis alanlar:
        name, command, interval_sec, enabled(0/1), last_run_unix,
        run_count, fail_count, last_status, last_error, run_id, run_state
    Alan icindeki TAB/CR/LF ve '%' kacislanir. Eski "VDBJOBS 1" (9 alan)
    defterler okunur (kontrollu gecis); yazim her zaman "VDBJOBS 2"dir.

    YAZIM TEK YOL: VDbSync.VDbStoreWriteLines -> benzersiz gecici ad +
    fsync + .bak + atomik replace + dizin fsync. Boylece yarim yazilmis
    defter kalmaz ve onceki surum .bak olarak durur.

    ESLESME KILIDI: <defter>.lock dosyasi uzerinde TVdbStoreLock. Tum
    degistirici islemler kilidi alip defteri diskten TAZE yukler; iki
    host sureci ayni isi ayni anda calistiramaz (bkz. RunDue).

  YARIM IS SOZLESMESI (at-least-once, acikca):
    Bir is calismadan ONCE run_state='running' + run_id diske yazilir.
    Kosucu bitince run_state='ok'|'fail' yazilir. Surec bu arada cokerse
    defterde 'running' kalir; sonraki RunDue bunu "yarim kaldi" olarak
    isaretler (fail_count+1, last_status='fail'). Yani bir is en az bir
    kez calisir; cokme aninda tam bir kez garantisi YOKTUR ve bu bilincli
    bir tercihtir (sessiz kayip yerine gorunur tekrar). }

{$mode delphi}{$H+}

interface

uses
  SysUtils, Classes, VDbSync;

const
  VDB_JOBS_FILE = 'vdb_jobs.txt';
  { Okunan eski bicim (9 alan) ve yazilan yeni bicim (11 alan). }
  VDB_JOBS_MAGIC_V1 = 'VDBJOBS 1';
  VDB_JOBS_MAGIC = 'VDBJOBS 2';
  VDB_JOB_MAX_INTERVAL_SEC = 365 * 86400;
  { Defter kilidi icin bekleme ust siniri. Alinamazsa islem FAIL-CLOSED. }
  VDB_JOBS_LOCK_TIMEOUT_MS = 10000;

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
    LastRunId: string;    // son calistirmanin kimligi
    RunState: string;     // '' | 'running' | 'ok' | 'fail'
  end;
  TVdbJobArray = array of TVdbJob;

  TVdbJobRunInfo = record
    Name: string;
    Command: string;
    Status: string;
    Error: string;
    RunId: string;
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
    { SKILL16: ana defter bozuk oldugu icin .bak'tan yuklendiyse True. Bu
      durumda Save ana dosyanin uzerine yazabilir (onarim); aksi halde
      bozuk defterin sessizce ezilmesi YASAK. }
    FRecoveredFromBak: Boolean;
    function IndexOf(const AName: string): Integer;
    procedure Seed;
    { SKILL16: kilit yardimcilari ve "kilit ALINMISKEN" calisan cekirdekler.
      Genel metotlar VDbStoreLockHeld ile "kilit zaten bende mi" bakar;
      oyleyse cekirdegi kosar (ayni surecte ikinci dosya kilidi cakisir). }
    function LockPath: string;
    function AcquireLock(out AGuard: TVdbStoreLock; out AErr: string): Boolean;
    procedure EndWrite(var AGuard: TVdbStoreLock);
    function LoadCore: Boolean;
    function SaveCore: Boolean;
    function AddCore(const AName, ACommand: string; AIntervalSec: Integer;
      out AErr: string): Boolean;
    function RemoveCore(const AName: string): Boolean;
    function SetEnabledCore(const AName: string; AEnabled: Boolean): Boolean;
  public
    constructor Create(const APath: string);
    { Defteri diskten okur. Dosya yoksa bos defter (hata degil). Bozuk
      satirlar sessizce atlanmaz: Load False doner ve LastError dolar.
      Ana defter okunamaz/bozuksa ".bak" taze sayilir ve oradan kurtarilir
      (kurtarma LastError'a not edilir, True doner).
      SKILL16: kilit ALTINDA okur. }
    function Load: Boolean;
    { Mutasyon blogu: <defter>.lock kilidini alir ve defteri diskten
      TAZE yukler. Basarida AGuard dolu doner; cagiran mutlaka
      AGuard.Release + AGuard.Free yapmalidir. Alinamazsa False + AErr. }
    function BeginWrite(out AGuard: TVdbStoreLock;
      out AErr: string): Boolean;
    { Defteri diske yazar (atomik: tmp + fsync + .bak + replace).
      SKILL16: dogrudan cagrilirsa kilidi KENDISI alir; kilidi cagiran
      tutuyorsa (BeginWrite/RunDue ici) cekirdek kosar.}
    function Save: Boolean;
    function LastError: string;
    function Count: Integer;
    function GetJob(AIndex: Integer): TVdbJob;
    { Ada gore kayit indeksi; yoksa -1. Ada gore arama buyuk/kucuk harf
      duyarsizdir (SQL tanimlayicisi gibi). }
    function Find(const AName: string): Integer;
    { SKILL16: kilit yoksa Add/Remove/SetEnabled kilidi alip TAZE defter
      uzerinde degisikligi uygular ve KENDISI kaydeder. Kilit zaten
      tutuluyorsa yalniz bellek degisir (kalicilik cagiranin Save'ine
      aittir) - boylece BeginWrite+Add+Save kalibi degismeden calisir. }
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
  { SKILL16 (duzeltme): once "num * n" yapiliyordu; Int64 tasmasi negatife
    donup sinir kontrolunu atlatabiliyordu (or. 10^18 saat). Bolme ile
    kontrol: tasma yok, ayni sinir. }
  if num > VDB_JOB_MAX_INTERVAL_SEC div n then Exit;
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
  FRecoveredFromBak := False;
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

function TVdbJobRegistry.LockPath: string;
begin
  Result := FPath + '.lock';
end;

function TVdbJobRegistry.AcquireLock(out AGuard: TVdbStoreLock;
  out AErr: string): Boolean;
begin
  Result := False;
  AErr := '';
  AGuard := TVdbStoreLock.Create;
  if not AGuard.Acquire(LockPath, VDB_JOBS_LOCK_TIMEOUT_MS, AErr) then
  begin
    FreeAndNil(AGuard);
    AErr := 'is defteri kilitlenemedi: ' + AErr;
    Exit;
  end;
  Result := True;
end;

procedure TVdbJobRegistry.EndWrite(var AGuard: TVdbStoreLock);
begin
  if AGuard <> nil then
  begin
    AGuard.Release;
    FreeAndNil(AGuard);
  end;
end;

function TVdbJobRegistry.BeginWrite(out AGuard: TVdbStoreLock;
  out AErr: string): Boolean;
begin
  Result := False;
  AErr := '';
  if not AcquireLock(AGuard, AErr) then Exit;
  { Kilit altinda diskteki SON defter gecerli kaynaktir. }
  if not LoadCore then
  begin
    AErr := 'is defteri okunamadi: ' + FLastErr;
    EndWrite(AGuard);
    Exit;
  end;
  Result := True;
end;

function TVdbJobRegistry.Load: Boolean;
var
  guard: TVdbStoreLock;
  lerr: string;
begin
  { SKILL16 §3: Load de kilitten gecer; kilit zaten tutuluyorsa
    (BeginWrite icinden) yalniz cekirdek kosar. }
  if VDbStoreLockHeld(LockPath) then
    Exit(LoadCore);
  if not AcquireLock(guard, lerr) then
  begin
    FLastErr := lerr;
    Exit(False);
  end;
  try
    Result := LoadCore;
  finally
    EndWrite(guard);
  end;
end;

function TVdbJobRegistry.LoadCore: Boolean;
var
  recovered: Boolean;

  { Tek bir defter dosyasini FJobs'a cozer. Bicim eski (9 alan) veya yeni
    (11 alan) olabilir. }
  function LoadOne(const APath: string; out AWhy: string): Boolean;
  var
    k, nf: Integer;
    jj: TVdbJob;
    ff, f: TStringList;
    head: string;
  begin
    Result := False;
    AWhy := '';
    f := nil;
    SetLength(FJobs, 0);
    ff := TStringList.Create;
    try
      try
        ff.LoadFromFile(APath);
      except
        on E: Exception do
        begin
          AWhy := 'defter okunamadi: ' + E.Message;
          Exit;
        end;
      end;
      if ff.Count = 0 then
      begin
        AWhy := 'defter bos';
        Exit;
      end;
      head := Trim(ff[0]);
      if head = VDB_JOBS_MAGIC then nf := 11
      else if head = VDB_JOBS_MAGIC_V1 then nf := 9
      else
      begin
        AWhy := 'defter basligi gecersiz (beklenen "' + VDB_JOBS_MAGIC +
          '" veya "' + VDB_JOBS_MAGIC_V1 + '")';
        Exit;
      end;
      for k := 1 to ff.Count - 1 do
      begin
        if Trim(ff[k]) = '' then Continue;
        if ff[k][1] = '#' then Continue;
        f := SplitTab(ff[k]);
        try
          if f.Count <> nf then
          begin
            AWhy := Format('defter satiri %d: %d alan bekleniyordu, %d bulundu',
              [k + 1, nf, f.Count]);
            Exit;
          end;
          jj.Name := Unesc(f[0]);
          jj.Command := Unesc(f[1]);
          jj.IntervalSec := StrToIntDef(f[2], -1);
          jj.Enabled := (Trim(f[3]) = '1');
          jj.LastRunUnix := StrToInt64Def(f[4], 0);
          jj.RunCount := StrToIntDef(f[5], 0);
          jj.FailCount := StrToIntDef(f[6], 0);
          jj.LastStatus := Unesc(f[7]);
          jj.LastError := Unesc(f[8]);
          if nf >= 11 then
          begin
            jj.LastRunId := Unesc(f[9]);
            jj.RunState := Unesc(f[10]);
          end
          else
          begin
            jj.LastRunId := '';
            jj.RunState := jj.LastStatus;
          end;
        finally
          FreeAndNil(f);
        end;
        if (jj.Name = '') or (jj.IntervalSec <= 0) then
        begin
          AWhy := Format('defter satiri %d: ad/aralik gecersiz', [k + 1]);
          Exit;
        end;
        SetLength(FJobs, Length(FJobs) + 1);
        FJobs[High(FJobs)] := jj;
      end;
      Result := True;
    finally
      ff.Free;
    end;
  end;

begin
  Result := False;
  FLastErr := '';
  FRecoveredFromBak := False;
  Seed;
  if not FileExists(FPath) then Exit(True);   // defter yok = bos defter
  recovered := False;
  if not LoadOne(FPath, FLastErr) then
  begin
    { Ana defter bozuk: yarim/islevsiz defterle calismak yerine .bak'tan
      kurtar. Kurtarma BASARISIZ olursa hata korunur (fail-closed). }
    if FileExists(FPath + '.bak') then
    begin
      if LoadOne(FPath + '.bak', FLastErr) then
      begin
        recovered := True;
        FRecoveredFromBak := True;
        FLastErr := 'ana defter okunamadi, ".bak" surumunden kurtarildi';
      end;
    end;
    if not recovered then Exit(False);
  end;
  Result := True;
end;

function VdbJobsHeadOk(const APath: string): Boolean;
var
  sl: TStringList;
  h: string;
begin
  Result := False;
  sl := TStringList.Create;
  try
    try
      sl.LoadFromFile(APath);
    except
      Exit;
    end;
    if sl.Count = 0 then Exit;
    h := Trim(sl[0]);
    Result := (h = VDB_JOBS_MAGIC) or (h = VDB_JOBS_MAGIC_V1);
  finally
    sl.Free;
  end;
end;

function TVdbJobRegistry.Save: Boolean;
var
  guard: TVdbStoreLock;
  lerr: string;
begin
  { SKILL16 §3: dogrudan cagrilirsa kilit alir; BeginWrite/RunDue icinden
    cagrildiginda kilit zaten tutuldugu icin cekirdek kosar (ayni surecte
    ikinci dosya kilidi cakisirdi). Tek basina Save bellegi YENIDEN
    yuklemez: cagiran Once BeginWrite ile taze durumu almalidir. }
  if VDbStoreLockHeld(LockPath) then
    Exit(SaveCore);
  if not AcquireLock(guard, lerr) then
  begin
    FLastErr := lerr;
    Exit(False);
  end;
  try
    Result := SaveCore;
  finally
    EndWrite(guard);
  end;
end;

function TVdbJobRegistry.SaveCore: Boolean;
var
  sl: TStringList;
  i: Integer;
  j: TVdbJob;
begin
  Result := False;
  FLastErr := '';
  { Bozuk defterin sessizce ezilmesi YASAK: ana dosya varsa ve basligi
    gecerli degilse yazim REDDEDILIR. Tek istisna: Load .bak'tan kurtardi
    (onarim amacli yazim). }
  if (not FRecoveredFromBak) and FileExists(FPath) and
     (not VdbJobsHeadOk(FPath)) then
  begin
    FLastErr := 'is defteri bozuk: uzerine yazilmadi (' + FPath +
      '); once "vdb_jobs.txt.bak" dosyasindan kurtarim gerekli';
    Exit;
  end;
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
        Esc(j.LastError) + #9 + Esc(j.LastRunId) + #9 +
        Esc(j.RunState));
    end;
    { Tek yazim yolu: benzersiz tmp + fsync + .bak + atomik replace. }
    Result := VDbStoreWriteLines(FPath, sl, FLastErr);
    if Result then FRecoveredFromBak := False;
  finally
    sl.Free;
  end;
end;

function TVdbJobRegistry.Add(const AName, ACommand: string;
  AIntervalSec: Integer; out AErr: string): Boolean;
var
  j: TVdbJob;
  guard: TVdbStoreLock;
  lerr: string;
begin
  { SKILL16 §3: mutasyon kilidin ALTINDA, TAZE defter uzerinden yapilir.
    Kilidi cagiran zaten tutuyorsa (BeginWrite+Add+Save kalibi) yalniz
    bellek degisir; kalicilik cagiranin Save'ine aittir. }
  if VDbStoreLockHeld(LockPath) then
    Exit(AddCore(AName, ACommand, AIntervalSec, AErr));
  if not AcquireLock(guard, lerr) then
  begin
    AErr := lerr;
    Exit(False);
  end;
  try
    if not LoadCore then
    begin
      AErr := 'is defteri okunamadi: ' + FLastErr;
      Exit(False);
    end;
    Result := AddCore(AName, ACommand, AIntervalSec, AErr);
    if Result then
    begin
      if not SaveCore then
      begin
        AErr := 'is defteri yazilamadi: ' + FLastErr;
        Result := False;
      end;
    end;
  finally
    EndWrite(guard);
  end;
end;

function TVdbJobRegistry.AddCore(const AName, ACommand: string;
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
  guard: TVdbStoreLock;
  lerr: string;
begin
  if VDbStoreLockHeld(LockPath) then
    Exit(RemoveCore(AName));
  if not AcquireLock(guard, lerr) then
  begin
    FLastErr := lerr;
    Exit(False);
  end;
  try
    Result := False;
    if not LoadCore then
    begin
      FLastErr := 'is defteri okunamadi: ' + FLastErr;
      Exit;
    end;
    if not RemoveCore(AName) then Exit;
    if not SaveCore then
    begin
      FLastErr := 'is defteri yazilamadi: ' + FLastErr;
      Exit(False);
    end;
    Result := True;
  finally
    EndWrite(guard);
  end;
end;

function TVdbJobRegistry.RemoveCore(const AName: string): Boolean;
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
  guard: TVdbStoreLock;
  lerr: string;
begin
  if VDbStoreLockHeld(LockPath) then
    Exit(SetEnabledCore(AName, AEnabled));
  if not AcquireLock(guard, lerr) then
  begin
    FLastErr := lerr;
    Exit(False);
  end;
  try
    Result := False;
    if not LoadCore then
    begin
      FLastErr := 'is defteri okunamadi: ' + FLastErr;
      Exit;
    end;
    if not SetEnabledCore(AName, AEnabled) then Exit;
    if not SaveCore then
    begin
      FLastErr := 'is defteri yazilamadi: ' + FLastErr;
      Exit(False);
    end;
    Result := True;
  finally
    EndWrite(guard);
  end;
end;

function TVdbJobRegistry.SetEnabledCore(const AName: string;
  AEnabled: Boolean): Boolean;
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
  i, k: Integer;
  ok: Boolean;
  emsg: string;
  ri: TVdbJobRunInfo;
  any: Boolean;
  dueIdx: array of Integer;
  guard: TVdbStoreLock;
  lerr: string;
  runId: string;

  { Kilidi birakir ve hata varsa disariya tasir. }
  procedure Done(AGuard: TVdbStoreLock);
  begin
    if AGuard <> nil then
    begin
      AGuard.Release;
      AGuard.Free;
    end;
  end;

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
  { TUM calistirma tek kilit altinda: iki host sureci ayni isi ayni anda
    calistiramaz. Kilit alinamazsa hicbir is calistirilmaz (fail-closed). }
  guard := nil;
  if not BeginWrite(guard, lerr) then
  begin
    AErr := lerr;
    Exit(-1);
  end;
  try
    any := False;
    { Onceki cokmeden kalan 'running' isaretleri: yarim is gorunur olur. }
    for i := 0 to High(FJobs) do
      if SameText(FJobs[i].RunState, 'running') then
      begin
        Inc(FJobs[i].FailCount);
        FJobs[i].LastStatus := 'fail';
        FJobs[i].LastError := 'yarim kaldi (onceki calisma tamamlanmadi)';
        FJobs[i].RunState := 'fail';
        any := True;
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

    for k := 0 to High(dueIdx) do
    begin
      i := dueIdx[k];
      { Calistirmadan ONCE 'running' yaz: cokme yarim is kaniti birakir. }
      runId := VDbProcessToken + '-' + IntToStr(ANowUnix) + '-' + IntToStr(k);
      FJobs[i].LastRunId := runId;
      FJobs[i].RunState := 'running';
      FJobs[i].LastRunUnix := ANowUnix;
      if not Save then
      begin
        AErr := 'is baslatilamadi, defter yazilamadi: ' + FLastErr;
        Exit(-1);
      end;

      ok := False;
      emsg := '';
      try
        ok := ARunner(FJobs[i].Command, emsg);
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

      Inc(FJobs[i].RunCount);
      if ok then
      begin
        FJobs[i].LastStatus := 'ok';
        FJobs[i].LastError := '';
        FJobs[i].RunState := 'ok';
      end
      else
      begin
        Inc(FJobs[i].FailCount);
        FJobs[i].LastStatus := 'fail';
        FJobs[i].LastError := emsg;
        FJobs[i].RunState := 'fail';
      end;
      any := True;

      ri.Name := FJobs[i].Name;
      ri.Command := FJobs[i].Command;
      if ok then ri.Status := 'ok' else ri.Status := 'fail';
      ri.Error := emsg;
      ri.RunId := runId;
      SetLength(AReport, Length(AReport) + 1);
      AReport[High(AReport)] := ri;
    end;

    { Kurtarma isaretleri de kalici olsun diye due bos olsa bile yaz. }
    if any then
      if not Save then
      begin
        AErr := 'isler calisti ama defter yazilamadi: ' + FLastErr;
        Exit(-1);
      end;
    Result := Length(AReport);
  finally
    Done(guard);
  end;
end;

end.
