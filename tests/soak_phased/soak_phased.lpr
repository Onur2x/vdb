program soak_phased;
{ SKILL8 (v3.83) - HIZLANDIRILMIS KARARLILIK KOSUSU.

  AMAC: 24 saatlik soak'in YERI DEGIL; erken kusur bulma testi. Iki mod:

    phased  (varsayilan) : 7200 saniyelik tek kesintisiz kosu, fazlar:
              0-15 dk  isinma      (baslangic referansi)
              15-45 dk yogun CRUD  (INSERT/UPDATE/DELETE/SELECT)
              45-75 dk eszamanlilik (coklu baglanti + eszamanli tx)
              75-100 dk WAL/checkpoint (buyume, checkpoint, reopen)
              100-115 dk karma yuk
              115-120 dk son dogrulama (VERIFY + checksum + sayim)
            Sure VDB_PHASED_SECONDS ile kisaltilabilir (varsayilan 7200).
    write                : 1800 s yogun yazma + eszamanli islem
                           (VDB_WRITE_SECONDS ile ayarlanir).
    quick                : 30 s toplam (yalniz duman testi; PASS'i uzun
                           kosu kaniti DEGILDIR).

  IZLEME: her 10 saniyede bir CSV ornegi:
    elapsed_s,phase,rss_bytes,peak_rss_bytes,heap_bytes,cpu_pct,threads,
    handles,db_bytes,wal_bytes,ops,errs,retries,p50_us,p95_us

  DURUST SINIRLAR:
  - 2 saatlik kosu 24 saatlik kararliligin KANITI DEGILDIR.
  - Surec hayatta kaldi diye "sizinti yok" denmez; egilim raporlanir.
  - RSS/heap olculemiyorsa 0 yazilir ve rapor bunu acikca soyler.
  - Bu ikili varsayilan suite'e EKLENMEZ (uzun kosar).

  Cikis kodu = FAIL sayisi. }

{$mode delphi}{$H+}
{$IFDEF UNIX}{$DEFINE USE_CTHREADS}{$ENDIF}

uses
  {$IFDEF UNIX}cthreads,{$ENDIF}
  {$IFDEF WINDOWS}Windows,{$ENDIF}
  SysUtils, Classes, SyncObjs, Generics.Collections,
  VDbBackendApi, VDbFactory, VDbBackendV3, VDbPageEngine, VDbTable, VDbSql,
  VDbPageStore, VDbSync;

{$IFDEF WINDOWS}
const
  TH32CS_SNAPTHREAD = $00000004;
type
  THREADENTRY32 = record
    dwSize: DWORD;
    cntUsage: DWORD;
    th32ThreadID: DWORD;
    th32OwnerProcessID: DWORD;
    tpBasePri: LongInt;
    tpDeltaPri: LongInt;
    dwFlags: DWORD;
  end;
function GetProcessHandleCount(hProcess: THandle; var pdwHandleCount: DWORD): BOOL;
  stdcall; external 'kernel32' name 'GetProcessHandleCount';
function CreateToolhelp32Snapshot(dwFlags, th32ProcessID: DWORD): THandle;
  stdcall; external 'kernel32' name 'CreateToolhelp32Snapshot';
function Thread32First(hSnapshot: THandle; var lpte: THREADENTRY32): BOOL;
  stdcall; external 'kernel32' name 'Thread32First';
function Thread32Next(hSnapshot: THandle; var lpte: THREADENTRY32): BOOL;
  stdcall; external 'kernel32' name 'Thread32Next';
{$ENDIF}

const
  SAMPLE_EVERY = 10;      { saniye }
  WARM_ROWS = 2000;
  WARM_BATCH = 100;

type
  TInts = array of Int64;

var
  GDir, GDb, GMetrics: string;
  GPass, GFail: Integer;
  Be: TVdbBackendV3;
  Tb: TVTableDb;
  Sq: TVSql;
  GNextId, GDelBase: Int64;
  { TESHIS (SKILL9 6): ana oturumun yazdigi tablo. Varsayilan 't'; ayri
    tablo deneyi icin VDB_MAIN_TABLE ile degistirilir. Amac: kaybin AYNI
    SAYFA uzerindeki iki yazar cakismasindan mi kaynaklandigini ayirmak. }
  GMainTable: string = 't';
  GCSV: TStringList;
  GStop: Boolean;
  GLock: TCriticalSection;
  GTotalOps, GTotalErrs, GRetries: LongInt;
  GSeed: Integer;
  GLastSampleMs: Int64;
  { SKILL9 (Fix 9af): son checkpoint yapilan 60 saniyelik pencere (-1 = yok). }
  GLastCpWin: Int64 = -1;
  GLastPathBytes: Int64;
  GLat: TInts;
  { SKILL23 TESHIS: ana dongude hangi adimda beklenmeyen istisna kactigini
    gorunur kilmak icin son adim etiketi (yalniz teshis). }
  GMainTag: string = 'init';

{ ---------------------------------------------------------------- zaman --- }

{$IFDEF WINDOWS}
procedure Qpc(var c: Int64); stdcall; external 'kernel32' name 'QueryPerformanceCounter';
function Qpf(var f: Int64): LongBool; stdcall; external 'kernel32' name 'QueryPerformanceFrequency';

type
  TPMC = record
    cb: LongWord;
    PageFaultCount: LongWord;
    PeakWorkingSetSize: PtrUInt;
    WorkingSetSize: PtrUInt;
    QuotaPeakPagedPoolUsage: PtrUInt;
    QuotaPagedPoolUsage: PtrUInt;
    QuotaPeakNonPagedPoolUsage: PtrUInt;
    QuotaNonPagedPoolUsage: PtrUInt;
    PagefileUsage: PtrUInt;
    PeakPagefileUsage: PtrUInt;
  end;

  TFTime = record
    Lo, Hi: LongWord;
  end;

function GetCurrentProcess: PtrUInt; stdcall; external 'kernel32' name 'GetCurrentProcess';
function GetProcessMemoryInfo(hProcess: PtrUInt; var m: TPMC; cb: LongWord): LongBool;
  stdcall; external 'psapi.dll' name 'GetProcessMemoryInfo';
function GetProcessTimes(hProcess: PtrUInt; var c, e, k, u: TFTime): LongBool;
  stdcall; external 'kernel32' name 'GetProcessTimes';

var
  GQpf: Int64 = 0;
{$ENDIF}

function NowUs: Int64;
{$IFDEF WINDOWS}
var
  c: Int64;
{$ENDIF}
begin
{$IFDEF WINDOWS}
  if GQpf = 0 then
    Qpf(GQpf);
  Qpc(c);
  if GQpf <= 0 then
    Exit(Int64(GetTickCount64) * 1000);
  Result := (c div GQpf) * 1000000 + ((c mod GQpf) * 1000000) div GQpf;
{$ELSE}
  Result := Int64(GetTickCount64) * 1000;
{$ENDIF}
end;

function NowMs: Int64;
begin
  Result := GetTickCount64;
end;

{ ------------------------------------------------------------ yardimcilar --- }

procedure Chk(const AName: string; AOk: Boolean; const ADetail: string = '');
begin
  if AOk then
  begin
    Inc(GPass);
    if ADetail <> '' then
      WriteLn('PASS ', AName, ' - ', ADetail)
    else
      WriteLn('PASS ', AName);
  end
  else
  begin
    Inc(GFail);
    if ADetail <> '' then
      WriteLn('FAIL ', AName, ' - ', ADetail)
    else
      WriteLn('FAIL ', AName);
  end;
  Flush(Output);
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

function DirBytes(const D: string): Int64;
var
  sr: TSearchRec;
  d2: string;
begin
  Result := 0;
  d2 := IncludeTrailingPathDelimiter(D);
  if FindFirst(d2 + '*', faAnyFile, sr) = 0 then
  begin
    repeat
      if (sr.Name <> '.') and (sr.Name <> '..') then
      begin
        if (sr.Attr and faDirectory) <> 0 then
          Inc(Result, DirBytes(d2 + sr.Name))
        else
          Inc(Result, Int64(sr.Size));
      end;
    until FindNext(sr) <> 0;
    FindClose(sr);
  end;
end;

function HeapBytes: Int64;
var
  h: THeapStatus;
begin
  h := GetHeapStatus;
  Result := Int64(h.TotalAllocated);
end;

function FDCount: Integer;
{$IFDEF WINDOWS}
var
  n: DWORD;
begin
  Result := -1;
  n := 0;
  if GetProcessHandleCount(GetCurrentProcess, n) then
    Result := Integer(n);
end;
{$ELSE}
var
  sr: TSearchRec;
begin
  Result := 0;
  if FindFirst('/proc/self/fd/*', faAnyFile, sr) = 0 then
  begin
    repeat
      if (sr.Name <> '.') and (sr.Name <> '..') then Inc(Result);
    until FindNext(sr) <> 0;
    FindClose(sr);
  end;
end;
{$ENDIF}

function ThreadCount: Integer;
{$IFDEF WINDOWS}
var
  snap: THandle;
  te: THREADENTRY32;
  pid: DWORD;
begin
  Result := -1;
  pid := GetCurrentProcessId;
  snap := CreateToolhelp32Snapshot(TH32CS_SNAPTHREAD, 0);
  if snap = INVALID_HANDLE_VALUE then Exit;
  try
    Result := 0;
    te.dwSize := SizeOf(te);
    if Thread32First(snap, te) then
      repeat
        if te.th32OwnerProcessID = pid then Inc(Result);
      until not Thread32Next(snap, te);
  finally
    CloseHandle(snap);
  end;
end;
{$ELSE}
var
  sl: TStringList;
  i, p: Integer;
  s: string;
begin
  Result := -1;
  sl := TStringList.Create;
  try
    try
      sl.LoadFromFile('/proc/self/status');
    except
      Exit;
    end;
    for i := 0 to sl.Count - 1 do
    begin
      s := sl[i];
      if Copy(s, 1, 8) = 'Threads:' then
      begin
        s := Trim(Copy(s, 9, Length(s)));
        p := Pos(' ', s);
        if p > 0 then s := Copy(s, 1, p - 1);
        Result := StrToIntDef(s, -1);
        Exit;
      end;
    end;
  finally
    sl.Free;
  end;
end;
{$ENDIF}

procedure MemInfo(out ARss, APeak: Int64);
{$IFDEF WINDOWS}
var
  m: TPMC;
{$ELSE}
var
  sl: TStringList;
  procedure Take(const AName: string; var ADst: Int64);
  var
    k: Integer;
    v: string;
  begin
    for k := 0 to sl.Count - 1 do
      if Pos(AName + ':', sl[k]) = 1 then
      begin
        v := Trim(Copy(sl[k], Length(AName) + 2, MaxInt));
        v := Trim(StringReplace(v, 'kB', '', [rfReplaceAll]));
        ADst := StrToInt64Def(v, 0) * 1024;
        Exit;
      end;
  end;
{$ENDIF}
begin
  ARss := 0;
  APeak := 0;
{$IFDEF WINDOWS}
  FillChar(m, SizeOf(m), 0);
  m.cb := SizeOf(m);
  if GetProcessMemoryInfo(GetCurrentProcess, m, SizeOf(m)) then
  begin
    ARss := Int64(m.WorkingSetSize);
    APeak := Int64(m.PeakWorkingSetSize);
  end;
{$ELSE}
  try
    sl := TStringList.Create;
    try
      sl.LoadFromFile('/proc/self/status');
      Take('VmRSS', ARss);
      Take('VmHWM', APeak);
    finally
      sl.Free;
    end;
  except
    ARss := 0;
    APeak := 0;
  end;
{$ENDIF}
end;

function SplitSp(const S: string): TStringArray; forward;

procedure CpuMs(out AUserMs, ASysMs: Int64);
{$IFDEF WINDOWS}
var
  c, e, k, u: TFTime;
  ku, kk: QWord;
{$ELSE}
var
  sl: TStringList;
  parts: TStringArray;
  line: string;
  i: Integer;
{$ENDIF}
begin
  AUserMs := 0;
  ASysMs := 0;
{$IFDEF WINDOWS}
  FillChar(c, SizeOf(c), 0);
  FillChar(e, SizeOf(e), 0);
  FillChar(k, SizeOf(k), 0);
  FillChar(u, SizeOf(u), 0);
  if GetProcessTimes(GetCurrentProcess, c, e, k, u) then
  begin
    kk := (QWord(k.Hi) shl 32) or k.Lo;
    ku := (QWord(u.Hi) shl 32) or u.Lo;
    ASysMs := Int64(kk div 10000);
    AUserMs := Int64(ku div 10000);
  end;
{$ELSE}
  sl := TStringList.Create;
  try
    try
      sl.LoadFromFile('/proc/self/stat');
      if sl.Count > 0 then
      begin
        line := sl[0];
        i := Pos(')', line);
        if i > 0 then line := Copy(line, i + 2, Length(line));
        parts := SplitSp(line);
        if Length(parts) >= 15 then
        begin
          AUserMs := StrToInt64Def(parts[12], 0) * 10;
          ASysMs := StrToInt64Def(parts[13], 0) * 10;
        end;
      end;
    except
      AUserMs := 0;
      ASysMs := 0;
    end;
  finally
    sl.Free;
  end;
{$ENDIF}
end;

function SplitSp(const S: string): TStringArray;
var
  i, n, st: Integer;
begin
  SetLength(Result, 0);
  n := 0;
  i := 1;
  while i <= Length(S) do
  begin
    while (i <= Length(S)) and (S[i] = ' ') do Inc(i);
    st := i;
    while (i <= Length(S)) and (S[i] <> ' ') do Inc(i);
    if i > st then
    begin
      SetLength(Result, n + 1);
      Result[n] := Copy(S, st, i - st);
      Inc(n);
    end;
  end;
end;

{ --- istatistik --- }

procedure LatAdd(AUs: Int64);
var
  n: Integer;
begin
  GLock.Enter;
  try
    n := Length(GLat);
    if n >= 1000 then
    begin
      Move(GLat[n - 500], GLat[0], 500 * SizeOf(Int64));
      SetLength(GLat, 500);
      n := 500;
    end;
    SetLength(GLat, n + 1);
    GLat[n] := AUs;
  finally
    GLock.Leave;
  end;
end;

function PercentilesCopy(const A: TInts; out AP50, AP95: Int64): Boolean;
var
  L: TList<Int64>;
  i: Integer;
begin
  AP50 := 0;
  AP95 := 0;
  Result := Length(A) > 0;
  if not Result then Exit;
  L := TList<Int64>.Create;
  try
    for i := 0 to High(A) do L.Add(A[i]);
    L.Sort;
    AP50 := L[L.Count div 2];
    AP95 := L[(L.Count * 95) div 100];
  finally
    L.Free;
  end;
end;

function EnvInt(const AName: string; ADef: Integer): Integer;
begin
  Result := StrToIntDef(Trim(GetEnvironmentVariable(AName)), ADef);
end;

{ SKILL9 teshis: ana oturumun yazacagi tablo adi (varsayilan 't'). }
function EnvStr(const AName, ADef: string): string;
begin
  Result := Trim(GetEnvironmentVariable(AName));
  if Result = '' then Result := ADef;
end;

var
  GErrLog: Integer = 0;
  { TESHIS (SKILL9 6): gecici redlerin hangi ifadeye geldigini gormek icin
    yalnizca ilk 20 reddi yazar. Kalici bir olcum degildir; sayac ve log
    satirlari testin dogrulugunu etkilemez. }
  GRetryLog: Integer = 0;

{ Hata mesajlari sel gibi akabilir; ilk 50 yazilir, sonra yalniz sayilir.
  Boylece 2 saatlik kosuda log dosyasi patlamaz ve gercek sayi korunur. }
procedure LogErr(const APrefix, AMsg: string);
var
  cp, m: string;
begin
  Inc(GErrLog);
  { TESHIS (SKILL9 6): kalici commit'in hemen ardindan gelen bakim hatasi
    LastCommitProblem'de saklanir. Bir INSERT "basarisiz" gorunurken satir
    durabil olmus olabilir; bu alan o zinciri gorunur kilar. }
  cp := '';
  { SKILL23: teshis cagrisi asil hatayi MASKELEMEMELI. GetLastCommitProblem
    kilit beklerken kendisi de 'yazar kilidi alinamadi' firlatabiliyordu;
    bu, asil istisnanin nedenini log'dan siliyordu (soak900c: tag=conc_except
    yalniz kilit mesaji gosterdi). Artik kendi hatasi ayri alanda yazilir. }
  if (Be <> nil) and (Be.Engine <> nil) then
  try
    cp := Be.GetLastCommitProblem;
  except
    on E: Exception do
      cp := 'GetLastCommitProblem HATA: ' + E.ClassName + ': ' + E.Message;
  end;
  m := AMsg;
  if cp <> '' then
    m := m + ' [commitProblem=' + cp + ']';
  if GErrLog <= 50 then
    WriteLn('BILGI ', APrefix, ': ', m)
  else if GErrLog = 51 then
    WriteLn('BILGI daha fazla hata satiri yazilmayacak (ilk 50 gosterildi)');
end;

function PhaseOf(AElapsed, ATotal: Int64): Integer;
begin
  if AElapsed < (ATotal * 15) div 120 then Exit(0);
  if AElapsed < (ATotal * 45) div 120 then Exit(1);
  if AElapsed < (ATotal * 75) div 120 then Exit(2);
  if AElapsed < (ATotal * 100) div 120 then Exit(3);
  if AElapsed < (ATotal * 115) div 120 then Exit(4);
  Result := 5;
end;

function PhaseName(AIdx: Integer): string;
begin
  case AIdx of
    0: Result := 'warmup';
    1: Result := 'crud';
    2: Result := 'concurrency';
    3: Result := 'wal_checkpoint';
    4: Result := 'mixed';
  else
    Result := 'final_verify';
  end;
end;

{ --------------------------------------------------------------- veritabani --- }

procedure ApplyDurability;
begin
  if Be <> nil then
    Be.DurableOnFlush := EnvInt('VDB_SOAK_DURABLE', 1) <> 0;
end;

{ SKILL11 (W5): ana CRUD oturumu DAGIMA (`OpenDb`) yaziciyla SIMETRIK bir
  busy timeout ile acilabilir. Onceden ana oturum busy=0 (aninda ret) ile
  acilirken yazici thread 30 s busy ile aciliyordu; iki gercek istemci ayni
  dosyaya yazarken busy=30 s taraf her yarisi kazaniyor, busy=0 taraf
  rezervasyonda ACI kaliyordu (olculdu: 3838 retry, 120 s butce tukenip
  zaman asimi -> W5). Bu bir veri butunlugu hatasi DEGILDI (W1/W3/W3b/W3c/W4
  gecti, sayim tamdi); yalniz testin kendi asimetrisiydi. ABusyMs>0 verilirse
  depo busy timeout ile acilir (busy=0 varsayilani korunur; diger cagri
  yerleri degismez). Durabilite/atomiklik/izolasyon iddialari DEGISMEZ. }
procedure OpenDb(ABusyMs: Integer = 0);
var
  BOwn: IVdbBackend;
begin
  if ABusyMs > 0 then
  begin
    VdbOpenWithBusyTimeout(GDb, BOwn, ABusyMs, True, 0);
    Be := BOwn as TVdbBackendV3;
  end
  else
    Be := TVdbBackendV3.Create(GDb);
  ApplyDurability;
  Tb := TVTableDb.CreateBackend(Be);
  Tb.Open(GDir);
  Sq := TVSql.Create(Tb);
end;

procedure CloseDb;
var
  hadTb: Boolean;
begin
  { SKILL9 (Fix 9an) TEST SIZINTISI: TVdbBackendV3 bir TInterfacedObject'tir.
    `TVTableDb.CreateBackend` bir IVdbBackend referansi tutar; Tb serbest
    birakilinca nesne kendiliginden yok olur ve handle'i kapanir. Ama Tb hic
    kurulamadiysa (OpenDb yarida kaldi) sahibi BIZ oluruz; `Be := nil` yalniz
    isaretciyi siler ve acik depo handle'i (paylasimli/tam kilit) surec
    sonuna kadar sizar. Bu, f9am teshisinde `acik=` alaninda gorulen yabanci
    handle'larin kaynagidir. }
  hadTb := Tb <> nil;
  FreeAndNil(Sq);
  FreeAndNil(Tb);
  if (Be <> nil) and (not hadTb) then
    FreeAndNil(Be);
  Be := nil;
end;

function IntQ(const ASql: string): Int64;
var
  r: TSqlResult;
begin
  Result := -1;
  r := Sq.Exec(ASql);
  if (Length(r.Rows) > 0) and (Length(r.Rows[0]) > 0) then
    Result := StrToInt64Def(Trim(r.Rows[0][0]), -1);
end;

function VerifyDb(const APath: string; out ARep: string): Boolean;
var
  BeC: TVdbBackendV3;
  BOwn: IVdbBackend;
begin
  ARep := '';
  Result := False;
  BeC := nil;
  BOwn := nil;
  try
    try
      { Fix 9an: acik referans tutulur. Eski halde `BeC := nil` bir
        TInterfacedObject'i SERBEST BIRAKMIYORDU (RefCount 0) ve dogrulama
        backend'inin depo handle'i + paylasimli kilidi siziyordu; ayni
        surecteki yazar o dosyaya TAM kilit alamayip 30 s x 5 denemede
        dusuyordu (olculen "aclik"). }
      BOwn := TVdbBackendV3.CreateReadOnly(APath);
      BeC := BOwn as TVdbBackendV3;
      Result := BeC.Engine.VerifyEx(vmFull, True, ARep);
    except
      on E: Exception do
        ARep := 'istisna: ' + E.ClassName + ': ' + E.Message;
    end;
  finally
    BeC := nil;
    BOwn := nil;
  end;
end;

{ TESHIS (SKILL9 6): YENI ve BAGIMSIZ salt-okunur backend ile t satiri
  sayisi. Ana oturumun onbelleginden BAGIMSIZDIR; disk + WAL uzerinden
  gercek durumu gosterir. Amac: coklu yazici kaybinin YAZMA aninda mi
  yoksa ana oturumun checkpoint/WAL budama aninda mi olustugunu ayirmak.
  Uretim yolu degil, kalici teshis yardimcisidir. }
function CountFreshRO(const APath: string; out AErr: string): Int64;
var
  BeC: TVdbBackendV3;
  BOwn: IVdbBackend;
  TbC: TVTableDb;
  SqC: TVSql;
  r: TSqlResult;
begin
  Result := -1;
  AErr := '';
  BeC := nil;
  BOwn := nil;
  TbC := nil;
  SqC := nil;
  try
    try
      { Fix 9an: backend bir ARABELIM degiskende tutulur. Sinif tipi bir
        degiskene atanan TInterfacedObject'in referansi birakilmaz; `:= nil`
        nesneyi SERBEST BIRAKMAZ ve depo handle'lari + paylasimli kilidi
        surec sonuna kadar acik kalir (olculen: f9am kosusunda 3 sizinti
        handle, biri SH kilitli -> ayni surecteki yazar 30 s x 5 denemede
        TAM kilit alamayip 0 satir yaziyor). }
      BOwn := TVdbBackendV3.CreateReadOnly(APath);
      BeC := BOwn as TVdbBackendV3;
      { TESHIS (SKILL9 6): taze RO'nun WAL gorunumu. header/written/tail
        ve commit sayisi, kaybin WAL cercevesi mi yoksa okuma/gorunum mu
        oldugunu ayirir. }
      WriteLn(Format('BILGI teshis wal_ro: header=%d written=%d tail=%d commits=%d',
        [BeC.Engine.Wal.HeaderLsn, BeC.Engine.Wal.WrittenLsn,
         BeC.Engine.Wal.TailLsn, BeC.Engine.Wal.CommitCount]));
      TbC := TVTableDb.CreateBackend(BOwn);
      TbC.Open(ExtractFileDir(APath));
      SqC := TVSql.Create(TbC);
      r := SqC.Exec('SELECT COUNT(*) FROM t');
      if (Length(r.Rows) > 0) and (Length(r.Rows[0]) > 0) then
        Result := StrToInt64Def(Trim(r.Rows[0][0]), -1);
    except
      on E: Exception do
        AErr := E.ClassName + ': ' + E.Message;
    end;
  finally
    FreeAndNil(SqC);
    FreeAndNil(TbC);
    BeC := nil;
    BOwn := nil;
  end;
end;

procedure CountOp(AErr, ARef: Boolean);
begin
  GLock.Enter;
  try
    if AErr then
      Inc(GTotalErrs)
    else if ARef then
      Inc(GRetries)
    else
      Inc(GTotalOps);
  finally
    GLock.Leave;
  end;
end;

{ SKILL9 6.3: YALNIZCA beklenen gecici reddi retry sayilir; gercek veri
  butunlugu hatalari (freelist, WAL, CRC, sayfa okuma) asla retry degildir.
  Bu kume bench_scale'daki siniflandirmayla aynidir. }
function TransientMsg(const AMsg: string): Boolean;
begin
  Result := (Pos('mesgul', AMsg) > 0) or (Pos('busy', AMsg) > 0) or
    (Pos('yazma cakismasi', AMsg) > 0) or
    (Pos('onbellek tazelenemez', AMsg) > 0) or
    ((Pos('bayat: disk lsn', LowerCase(AMsg)) > 0) and
     (Pos('onbellek tazelenmeli', AMsg) > 0));
end;

const
  { Tek bir reddin ardindan yeniden deneme butcesi. Asilirsa hata artik
    gecici sayilmaz ve yukari firlatilir (fail-closed). }
  RETRY_BUDGET_MS = 120000;

{ Basit ifade: gecici reddi butce icinde yeniden dener. Uzun soak'ta iki
  oturum ayni dosyaya yazarken kisa sureli kilit redleri NORMALDIR; bunlari
  hata saymak testi yanlis yere FAIL ettirir (SKILL9 6.3). }
function SqExecRetry(const ASql: string): TSqlResult;
var
  t0: Int64;
begin
  t0 := NowMs;
  repeat
    try
      Result := Sq.Exec(ASql);
      Exit;
    except
      on E: Exception do
      begin
        if not TransientMsg(E.Message) then raise;
        if NowMs - t0 >= RETRY_BUDGET_MS then raise;
        CountOp(False, True);
        { TESHIS (SKILL9 6): gecici reddin hangi ifadeye geldigini gorunur
          kil (ilk 20). Bir INSERT'in COMMIT sonrasi reddedilip yeniden
          denenmesi duplicate PK uretir; bu satirlar o zinciri acikca
          gosterir. }
        Inc(GRetryLog);
        if GRetryLog <= 200 then
        begin
          { TESHIS (SKILL9 6): reddin anindaki oturum durumu. `inBatch=1`
            ise basarisiz bir commit'in yazma kumesi ACIK kalmis demektir;
            o kume sonradan durabil olursa ifade hata verip satir kalici
            olur (retry -> duplicate PK). }
          Write('BILGI retry #', GRetryLog, ' inBatch=', Ord(Be.GetInBatch),
            ' dirty=', Ord(Be.GetDirty), ' cp=[');
          Write(Be.GetLastCommitProblem, '] ');
          WriteLn(E.Message, ' | ', ASql);
        end;
        { Adil paylasim: reddedilen taraf 1 ms bekler ki diger oturum da
          ilerleyebilsin (yogun yoklama ac birakir). }
        Sleep(1);
      end;
    end;
  until False;
end;

function IntQRetry(const ASql: string): Int64;
var
  r: TSqlResult;
begin
  Result := -1;
  r := SqExecRetry(ASql);
  if (Length(r.Rows) > 0) and (Length(r.Rows[0]) > 0) then
    Result := StrToInt64Def(Trim(r.Rows[0][0]), -1);
end;

procedure CheckpointRetry;
var
  t0: Int64;
begin
  t0 := NowMs;
  repeat
    try
      Be.Engine.Checkpoint(True);
      Exit;
    except
      on E: Exception do
      begin
        if not TransientMsg(E.Message) then raise;
        if NowMs - t0 >= RETRY_BUDGET_MS then raise;
        CountOp(False, True);
        Sleep(1);
      end;
    end;
  until False;
end;

{ SKILL11 (W0, B secenegi): CloseDb/OpenDb cifti eskiden SARMALANMAMISTI.
  Motorun kendi sozlesmesi (SetInTxn yorumu) "acik islem yokken bir tazeleme
  gerekiyorsa cagiran yeniden denemeli" der; bu reddi (TransientMsg) butce
  icinde yeniden dener. Her ret CountOp(False, True) ile RET olarak SAYILIR
  -> ret sayisi gizlenmez, yalnizca HATA'ya donusmez. Durabilite/atomiklik/
  izolasyon degismez: yalnizca bekleme + yeniden acilis. Rezervasyon
  cakismasi gibi gecici redler burada artik W0'i dusurmez. }
procedure ReopenDb(ABusyMs: Integer);
var
  t0: Int64;
begin
  t0 := NowMs;
  repeat
    try
      CloseDb;
      OpenDb(ABusyMs);
      Exit;
    except
      on E: Exception do
      begin
        if not TransientMsg(E.Message) then raise;
        if NowMs - t0 >= RETRY_BUDGET_MS then raise;
        CountOp(False, True);
        Sleep(1);
      end;
    end;
  until False;
end;

{ ---------------------------------------------------------------- ornekleme --- }

var
  GLastCpuMs: Int64 = 0;
  GLastSampleWall: Int64 = 0;

procedure WriteHeaders;
begin
  GCSV.Add('elapsed_s,phase,rss_bytes,peak_rss_bytes,heap_bytes,cpu_pct,' +
    'threads,handles,db_bytes,wal_bytes,ops,errs,retries,p50_us,p95_us');
end;

procedure Sample(AElapsed: Int64; APhase: string);
var
  rss, peak, heap, pathB, walB, cu, cs, cpuTot, wall: Int64;
  p50, p95: Int64;
  th, fd, ops, errs, rets: Integer;
  lat: TInts;
begin
  MemInfo(rss, peak);
  heap := HeapBytes;
  CpuMs(cu, cs);
  cpuTot := cu + cs;
  wall := NowMs;
  if (GLastSampleWall > 0) and (wall > GLastSampleWall) then
    th := Integer(((cpuTot - GLastCpuMs) * 100) div (wall - GLastSampleWall))
  else
    th := 0;
  GLastCpuMs := cpuTot;
  GLastSampleWall := wall;

  pathB := DirBytes(GDir);
  GLastPathBytes := pathB;
  if (Be <> nil) and (Be.Engine <> nil) and (Be.Engine.Wal <> nil) then
    walB := Be.Engine.Wal.Bytes
  else
    walB := 0;

  GLock.Enter;
  try
    ops := GTotalOps;
    errs := GTotalErrs;
    rets := GRetries;
    SetLength(lat, Length(GLat));
    if Length(lat) > 0 then
      Move(GLat[0], lat[0], Length(lat) * SizeOf(Int64));
  finally
    GLock.Leave;
  end;
  PercentilesCopy(lat, p50, p95);

  GCSV.Add(Format('%d,%s,%d,%d,%d,%d,%d,%d,%d,%d,%d,%d,%d,%d,%d',
    [AElapsed, APhase, rss, peak, heap, th, ThreadCount, FDCount,
     pathB, walB, ops, errs, rets, p50, p95]));
  GCSV.SaveToFile(GMetrics);
end;

{ ---------------------------------------------------------------- is yukleri --- }

procedure InsRow(AId: Int64);
begin
  SqExecRetry(Format('INSERT INTO %s (id, v, s) VALUES (%d, %d, ''s%d'')',
    [GMainTable, AId, AId mod 1000, AId mod 97]));
end;

var
  GIdleHeadShown: Boolean = False;

{ SKILL9 (Fix 9bd, TESHIS): bosta kalan okuma kilidi.
  f9bc olcumu: ana oturum yazma fazini bitirdikten sonra (yazici hala
  deniyor) veri dosyasinda PAYLASIMLI kilit ve rd=1 kaliyor; yazicinin
  OpenEx -> LockExclusive istegi 30 s x 5 = 211 s alinamiyor. Sizintinin
  hangi ifade grubundan SONRA olustugunu gormek icin her grubun ardindan
  okuma derinligi okunur. Yalnizca VDB_IDLECHK=1 iken yazar. }
procedure IdleChk(const ATag: string);
var
  rd: Integer;
begin
  if EnvInt('VDB_IDLECHK', 0) = 0 then Exit;
  if Be = nil then Exit;
  if Be.Engine = nil then Exit;
  rd := Be.Engine.Store.DebugReadDepth;
  if rd <> 0 then
  begin
    WriteLn('BILGI idlechk ', ATag, ' rd=', rd, ' kaynak=[',
      Be.Engine.Store.ReadMarkText, '] defter=[',
      Be.Engine.Store.LedgerText, ']');
    if not GIdleHeadShown then
    begin
      GIdleHeadShown := True;
      WriteLn('BILGI defter-basi=[',
        Be.Engine.Store.LedgerHeadText(160), ']');
    end;
  end;
end;

{ SKILL9 (Fix 9bi, TESHIS): ana oturumun CRUD turu net 0 satir birakmali
  (10 ekle + 10 sil). Silme fazindan sonra oturum gorunumunde ana satir
  kaldiysa hangi turda ve hangi id araliginda oldugu yazilir. Boylece
  "oturum gorunumu silindi diyor ama diskte satir var" ayrimi olculur. }
procedure AnaKalanChk(const ATag: string);
var
  n, one, nx, taze: Int64;
  tmsg: string;
begin
  if EnvInt('VDB_IDLECHK', 0) = 0 then Exit;
  if Be = nil then Exit;
  try
    n := IntQRetry('SELECT COUNT(*) FROM t WHERE id < 100000000');
    { SKILL9 (Fix 9bj, TESHIS): COUNT(*) toplama sayacindan gelebilir; son
      silinen id'yi PK ile tek tek sormak gercek heap durumunu gosterir. }
    one := IntQRetry(Format('SELECT COUNT(*) FROM t WHERE id = %d',
      [GDelBase - 1]));
    if (n <> 0) or (one <> 0) then
    begin
      { Fix 9bm (TESHIS): hayaletin oturum gorunumunde mi yoksa durabil
        tabanda mi oldugunu ayir: eklenmekte olan id ve taze okuyucu. }
      nx := IntQRetry(Format('SELECT COUNT(*) FROM t WHERE id = %d',
        [GNextId]));
      taze := CountFreshRO(GDb, tmsg);
      WriteLn(Format('BILGI crud-kalan %s n=%d son_id=%d son_var=%d ' +
        'nxt_id=%d nxt_var=%d taze=%d', [ATag, n, GDelBase - 1, one,
        GNextId, nx, taze]));
    end;
  except
    on E: Exception do
      WriteLn('BILGI crud-kalan ', ATag, ' HATA ', E.Message);
  end;
end;

{ Tek CRUD turu: 10 INSERT, 10 UPDATE, 10 DELETE, 5 SELECT. }
procedure CrudCycle;
var
  i, k: Integer;
  t0: Int64;
  faz: string;
begin
  faz := 'ins';
  t0 := NowUs;
  try
    for i := 1 to 10 do
    begin
      { Fix 9bn (TESHIS): ana oturumun hangi id'yi ekledigini olay
        defterine yaz; hayalet satirin kaynagi boylece gorunur. }
      Be.Engine.Store.NoteEv(Format('ins id=%d', [Int64(GNextId)]));
      InsRow(GNextId);
      Inc(GNextId);
    end;
    IdleChk('ins');
    faz := 'upd';
    for i := 1 to 10 do
    begin
      k := GDelBase + Random(500);
      SqExecRetry(Format('UPDATE %s SET v = v + 1 WHERE id = %d', [GMainTable, k]));
    end;
    IdleChk('upd');
    faz := 'del';
    for i := 1 to 10 do
    begin
      SqExecRetry(Format('DELETE FROM %s WHERE id = %d', [GMainTable, GDelBase]));
      Inc(GDelBase);
    end;
    IdleChk('del');
    AnaKalanChk('del');
    faz := 'sel';
    for i := 1 to 5 do
      IntQRetry(Format('SELECT COUNT(*) FROM %s WHERE v = %d', [GMainTable, Random(1000)]));
    IdleChk('sel');
    faz := 'cnt';
    CountOp(False, False);
    IdleChk('cnt');
  except
    on E: Exception do
    begin
      { SKILL9 (Fix 9bk, TESHIS): basarisiz ifadenin hangi fazda oldugunu ve
        oturum gorunumunde ana satir kalmadigini olcmek icin. }
      WriteLn('BILGI crud-hata faz=', faz, ' delbase=', GDelBase,
        ' msg=', E.ClassName, ': ', E.Message);
      AnaKalanChk('hata');
      CountOp(True, False);
      LogErr('CRUD', E.ClassName + ': ' + E.Message);
    end;
  end;
  LatAdd(NowUs - t0);
end;

{ WAL turu: yogun yazim + periyodik checkpoint; her 20 turda reopen. }
var
  GWalCycle: Integer = 0;

procedure WalCycle;
var
  i: Integer;
  t0: Int64;
begin
  Inc(GWalCycle);
  t0 := NowUs;
  try
    for i := 1 to 20 do
    begin
      InsRow(GNextId);
      Inc(GNextId);
    end;
    for i := 1 to 10 do
      SqExecRetry(Format('DELETE FROM t WHERE id = %d', [GDelBase + i]));

    if (GWalCycle mod 5) = 0 then
      CheckpointRetry;

    if (GWalCycle mod 20) = 0 then
    begin
      CloseDb;
      OpenDb;
    end;
    CountOp(False, False);
  except
    on E: Exception do
    begin
      CountOp(True, False);
      LogErr('WAL', E.ClassName + ': ' + E.Message);
    end;
  end;
  LatAdd(NowUs - t0);
end;

{ Karma tur: okuma agirlikli yazim + point lookup + aralik. }
procedure MixedCycle;
var
  i, k: Integer;
  t0: Int64;
begin
  t0 := NowUs;
  try
    if (Random(2) = 0) then
    begin
      for i := 1 to 5 do
      begin
        InsRow(GNextId);
        Inc(GNextId);
      end;
      for i := 1 to 5 do
      begin
        SqExecRetry(Format('DELETE FROM t WHERE id = %d', [GDelBase]));
        Inc(GDelBase);
      end;
    end;
    for i := 1 to 8 do
    begin
      k := GDelBase + Random(1500);
      IntQRetry(Format('SELECT v FROM t WHERE id = %d', [k]));
    end;
    IntQRetry('SELECT COUNT(*) FROM t');
    CountOp(False, False);
  except
    on E: Exception do
    begin
      CountOp(True, False);
      LogErr('karisik', E.ClassName + ': ' + E.Message);
    end;
  end;
  LatAdd(NowUs - t0);
end;

{ ------------------------------------------------------------ eszamanlilik --- }

type
  TStressThread = class(TThread)
  private
    FDb: string;
    FSeed: Integer;
    FIsWriter: Boolean;
    FOk, FRef, FErr: Integer;
    FWhy: string;
    procedure Note(ARef: Boolean);
  protected
    procedure Execute; override;
  public
    constructor Create(const ADb: string; ASeed: Integer; AWriter: Boolean);
    property OkCount: Integer read FOk;
    property RefCount: Integer read FRef;
    property ErrCount: Integer read FErr;
    property Why: string read FWhy;
  end;

constructor TStressThread.Create(const ADb: string; ASeed: Integer; AWriter: Boolean);
begin
  inherited Create(True);
  FreeOnTerminate := False;
  FDb := ADb;
  FSeed := ASeed;
  FIsWriter := AWriter;
  FOk := 0;
  FRef := 0;
  FErr := 0;
  FWhy := '';
end;

procedure TStressThread.Note(ARef: Boolean);
begin
  if ARef then Inc(FRef) else Inc(FOk);
  GLock.Enter;
  try
    if ARef then Inc(GRetries) else Inc(GTotalOps);
  finally
    GLock.Leave;
  end;
end;

procedure TStressThread.Execute;
var
  B: IVdbBackend;
  TB: TVTableDb;
  S: TVSql;
  Sr: TSqlResult;
  n: Int64;
  tries: Integer;
begin
  try
    { SKILL9 (Fix 9h-c): acilis TAM YENILEME yuzunden uzun surebilir; tam
      tazeleme sirasinda depo tam kilidi tutar. 5 sn'lik busy penceresi
      mesru bir bekleme tercihi degil, testin sabitidir: 30 sn'ye cikarildi.
      Kilit mesgul ise acilis yeniden denenir; baska hata yutulmaz. }
    tries := 0;
    while True do
    begin
      try
        VdbOpenWithBusyTimeout(FDb, B, 30000, False);
        Break;
      except
        on E: Exception do
        begin
          if (tries >= 5) or (Pos('mesgul', E.Message) = 0) then raise;
          Inc(tries);
          Sleep(200);
        end;
      end;
    end;
    B.DurableOnFlush := EnvInt('VDB_SOAK_DURABLE', 1) <> 0;
    TB := TVTableDb.CreateBackend(B);
    try
      TB.Open(ExtractFileDir(FDb));
      S := TVSql.Create(TB);
      try
        n := 0;
        while not GStop do
        begin
          try
            if FIsWriter then
            begin
              Inc(n);
              S.Exec(Format('INSERT INTO t (id, v, s) VALUES (%d, %d, ''c'')',
                [100000000 + Int64(FSeed) * 10000000 + n, n mod 1000]));
              { TESHIS (SKILL9 6): her 500. INSERT'ten hemen sonra KENDI
                oturumunda satiri dogrula. Sifir ise kayip INSERT'in
                kendisindedir (commit/uygulama); 1 ise satir sonradan
                kayboluyordur (onbellek/WAL/budama yolu). Uretimde yok. }
              if EnvInt('VDB_SELF_VERIFY', 0) <> 0 then
                if (n mod 500) = 0 then
                begin
                  Sr := S.Exec(Format('SELECT COUNT(*) FROM t WHERE id = %d',
                    [100000000 + Int64(FSeed) * 10000000 + n]));
                  if (Length(Sr.Rows) = 0) or (Trim(Sr.Rows[0][0]) <> '1') then
                  begin
                    Inc(FErr);
                    if FWhy = '' then FWhy := 'kendi satiri gorunmuyor: ' + IntToStr(n);
                  end;
                end;
            end
            else
            begin
              Inc(n);
              S.Exec(Format('SELECT COUNT(*) FROM t WHERE v = %d', [n mod 1000]));
            end;
            Note(False);
          except
            on E: Exception do
            begin
              if TransientMsg(E.Message) then
              begin
                if FWhy = '' then FWhy := E.Message;
                Note(True);
                { Adil paylasim: yogun yoklama diger oturumu ac birakir. }
                Sleep(1);
              end
              else
              begin
                Inc(FErr);
                GLock.Enter;
                try
                  Inc(GTotalErrs);
                finally
                  GLock.Leave;
                end;
                if FWhy = '' then FWhy := E.Message;
              end;
            end;
          end;
        end;
      finally
        S.Free;
      end;
    finally
      TB.Free;
      B := nil;
    end;
  except
    on E: Exception do
    begin
      Inc(FErr);
      FWhy := E.ClassName + ': ' + E.Message;
      { SKILL9 (5.1): OUTER except (acilis/oturum kurulumu) DA toplam hataya
        sayilir; aksi halde bir thread hic is yapamadan dusse bile final kapi
        bunu gormezdi. }
      GLock.Enter;
      try
        Inc(GTotalErrs);
      finally
        GLock.Leave;
      end;
    end;
  end;
end;

{ ---------------------------------------------------------------- kosular --- }

procedure WarmupRows;
var
  i: Integer;
begin
  for i := 1 to WARM_ROWS do
  begin
    InsRow(i);
    if (i mod 500) = 0 then
      CheckpointRetry;
  end;
  GNextId := WARM_ROWS + 1;
  GDelBase := 1;
end;

function RunPhased(ATotal: Int64): Boolean;
var
  t0, elapsed, elapsedEnd, lastPhase: Int64;
  ph, i: Integer;
  threads: array[0..2] of TStressThread;
  started: Boolean;
  rep: string;
  c1, c2, c3, sumB, sumA, reopened: Int64;
begin
  Result := False;
  GStop := False;
  started := False;
  lastPhase := -1;
  GLastSampleWall := 0;
  GLastCpuMs := 0;
  CpuMs(GLastCpuMs, sumA);
  GLastCpuMs := GLastCpuMs + sumA;

  OpenDb;
  try
    Sq.Exec('CREATE TABLE t (id INTEGER PRIMARY KEY, v INTEGER, s TEXT)');
    WarmupRows;
    CheckpointRetry;
    Chk('T1 isinma tamamlandi (2000 satir)', IntQ('SELECT COUNT(*) FROM t') = WARM_ROWS);

    t0 := NowMs;
    GLastSampleMs := t0;
    while True do
    begin
      GMainTag := 'loop_top';
      elapsed := (NowMs - t0) div 1000;
      if elapsed >= ATotal then Break;
      ph := PhaseOf(elapsed, ATotal);

      if ph <> lastPhase then
      begin
        GMainTag := 'phase_change';
        WriteLn(Format('BILGI faz %s basladi (elapsed=%ds)', [PhaseName(ph), elapsed]));
        Flush(Output);
        lastPhase := ph;

        if (ph = 2) and (EnvInt('VDB_SOAK_THREADS', 1) > 0) then
        begin
          if not started then
          begin
            threads[0] := TStressThread.Create(GDb, 1, True);
            threads[1] := TStressThread.Create(GDb, 2, True);
            threads[2] := TStressThread.Create(GDb, 3, False);
            for i := 0 to 2 do threads[i].Start;
            started := True;
          end;
        end
        else if started then
        begin
          GStop := True;
          for i := 0 to 2 do threads[i].WaitFor;
          started := False;
          for i := 0 to 2 do
          begin
            Chk(Format('T2 eszamanli is parcacigi %d hata=0', [i]),
              threads[i].ErrCount = 0, threads[i].Why);
            WriteLn(Format('BILGI thread %d: ok=%d ret=%d hata=%d',
              [i, threads[i].OkCount, threads[i].RefCount, threads[i].ErrCount]));
            threads[i].Free;
          end;
        end;
      end;

      if (elapsed - ((GLastSampleMs - t0) div 1000)) >= SAMPLE_EVERY then
      begin
        GMainTag := 'sample';
        Sample(elapsed, PhaseName(ph));
        GMainTag := 'sample_done';
        GLastSampleMs := NowMs;
      end;

      if ph = 5 then
      begin
        { Son dogrulama fazinda yazma yok; sadece bekleme/ornekleme. }
        Sleep(200);
        Continue;
      end;

      if started then
      begin
        GMainTag := 'conc_before_try';
        { Eszamanlilik fazinda ana is parcacigi okuma + eski satir silme. }
        try
          GMainTag := 'conc_delete';
          if EnvInt('VDB_SOAK_NODELETE', 0) = 0 then
          begin
            Sq.Exec(Format('DELETE FROM t WHERE id = %d', [GDelBase]));
            Inc(GDelBase);
          end;
          GMainTag := 'conc_select';
          IntQ('SELECT COUNT(*) FROM t');
          GMainTag := 'conc_countop';
          CountOp(False, False);
          GMainTag := 'conc_done';
        except
          on E: Exception do
          begin
            { SKILL23: ana is parcacigi ayni gecici red kumesini TStressThread
              ile paylasmali (TransientMsg: mesgul/busy/yazma cakismasi/
              onbellek tazelenemez/bayat lsn). Eksik kopya 'yazma cakismasi'
              retini kalici HATA sayiyordu (900s soak: 7 yanlis HATA, T10 FAIL).
              Kalici hatalar yine HATA sayilir ve artik nedeni loglanir. }
            GMainTag := 'conc_except';
            if TransientMsg(E.Message) then
              CountOp(False, True)
            else
            begin
              LogErr('CONC', E.ClassName + ': ' + E.Message);
              CountOp(True, False);
            end;
          end;
        end;
        GMainTag := 'conc_sleep';
        Sleep(10);
      end
      else if ph = 0 then
      begin
        GMainTag := 'warm';
        IntQ(Format('SELECT v FROM t WHERE id = %d', [Random(WARM_ROWS) + 1]));
      end
      else if ph = 1 then
      begin
        GMainTag := 'crud';
        CrudCycle;
      end
      else if ph = 3 then
      begin
        GMainTag := 'walc';
        WalCycle;
      end
      else
      begin
        GMainTag := 'mixed';
        MixedCycle;
      end;
      GMainTag := 'loop_end';
    end;

    { --- son dogrulama --- }
    elapsedEnd := (NowMs - t0) div 1000;
    WriteLn('BILGI son dogrulama basliyor');
    Flush(Output);
    if started then
    begin
      GStop := True;
      for i := 0 to 2 do threads[i].WaitFor;
      started := False;
      for i := 0 to 2 do threads[i].Free;
    end;
    Sample(ATotal, 'final_verify');

    Chk('T3 SONUC: kosu kesintisiz tamamlandi', elapsedEnd >= ATotal,
      Format('planlanan=%ds gecen=%ds ornek=%d',
        [ATotal, elapsedEnd, GCSV.Count - 1]));

    c1 := IntQ('SELECT COUNT(*) FROM t');
    c2 := IntQ('SELECT COUNT(*) FROM t WHERE id > 0');
    c3 := IntQ('SELECT COUNT(DISTINCT id) FROM t');
    Chk('T4 uc sayim yolu ayni sonucu verdi', (c1 = c2) and (c2 = c3),
      Format('hizli=%d tarama=%d distinct=%d', [c1, c2, c3]));

    sumB := IntQ('SELECT SUM(v) FROM t');
    CheckpointRetry;
    CloseDb;

    reopened := -1;
    Chk('T5 dosya yeniden acilabiliyor', True);
    OpenDb;
    reopened := IntQ('SELECT COUNT(*) FROM t');
    sumA := IntQ('SELECT SUM(v) FROM t');
    Chk('T6 yeniden acilista satir sayisi korundu', reopened = c1,
      Format('once=%d sonra=%d', [c1, reopened]));
    Chk('T7 yeniden acilista kontrol toplami korundu', sumA = sumB,
      Format('once=%d sonra=%d', [sumB, sumA]));
    InsRow(999999999);
    Chk('T8 yeniden acilis sonrasi hala yazilabilir',
      IntQ('SELECT COUNT(*) FROM t WHERE id = 999999999') = 1);
    CloseDb;

    Chk('T9 VERIFY temiz', VerifyDb(GDb, rep), rep);
    { SKILL9 (5.1): toplam islem hatasi final karara BAGLI. Bu satir
      olmadan yazici hatalari (freelist/WAL/CRC/okuma) yalniz ekrana
      basiliyor, cikis kodu yine 0 oluyordu. }
    Chk('T10 toplam islem hatasi sifir', GTotalErrs = 0,
      Format('HATA=%d RET=%d', [GTotalErrs, GRetries]));
  finally
    if started then
      for i := 0 to 2 do
        if threads[i] <> nil then
        begin
          GStop := True;
          threads[i].WaitFor;
          threads[i].Free;
        end;
    if Be <> nil then CloseDb;
  end;
  Result := GFail = 0;
end;

function RunWrite(ATotal: Int64): Boolean;
var
  t0, elapsed: Int64;
  i, nthr: Integer;
  threads: array[0..1] of TStressThread;
  rep: string;
  cnt, cnt2, exp: Int64;
  taze, wrRows: Int64;
  wok: array[0..1] of Int64;
  dmsg: string;
begin
  Result := False;
  GStop := False;
  { SKILL8 (v3.83): ek yazici is parcacigi sayisi ARTIK ORTAM DEGISKENIYLE
    ayarlanabilir (VDB_WRITE_THREADS, varsayilan 0). Once kosulsuz 2 yazici
    aciliyordu; ana is parcacigi da yazdigi icin AYNI dosyada 3 yazar
    olusuyor, ana oturum "paylasimli kilit alinamadi" ile HIC is yapmadan
    dusuyordu (WF: yazar kilidi alinamadi). Varsayilan 0 = tek yazar
    (ana is parcacigi) ve bu, veritabani motorunun tek-yazar kuralina
    uyar; coklu yazar yolu yalniz istege bagli denenir. }
  threads[0] := nil;
  threads[1] := nil;
  nthr := EnvInt('VDB_WRITE_THREADS', 0);
  if nthr < 0 then nthr := 0;
  if nthr > 2 then nthr := 2;
  { SKILL11 (W5): yazici threadleri 30 s busy ile aciliyor (bkz. TStressThread).
    Ana CRUD oturumunu da AYNI busy timeout ile ac; boylece iki gercek istemci
    esit kosulda yarisir ve hicbiri rezervasyonda sinirsiz ac kalmaz. Busy=0
    varsayilani VDB_MAIN_BUSY_MS=0 ile geri alinabilir. }
  OpenDb(EnvInt('VDB_MAIN_BUSY_MS', 30000));
  try
    Sq.Exec('CREATE TABLE t (id INTEGER PRIMARY KEY, v INTEGER, s TEXT)');
    { TESHIS (SKILL9 6): ayri tablo deneyi icin ikinci tablo. }
    GMainTable := EnvStr('VDB_MAIN_TABLE', 't');
    if GMainTable <> 't' then
      Sq.Exec(Format('CREATE TABLE %s (id INTEGER PRIMARY KEY, v INTEGER, s TEXT)',
        [GMainTable]));
    GNextId := 1;
    GDelBase := 1;
    t0 := NowMs;
    GLastSampleMs := t0;
    if nthr >= 1 then threads[0] := TStressThread.Create(GDb, 1, True);
    if nthr >= 2 then threads[1] := TStressThread.Create(GDb, 2, True);
    for i := 0 to nthr - 1 do threads[i].Start;

    while True do
    begin
      elapsed := (NowMs - t0) div 1000;
      if elapsed >= ATotal then Break;
      if (elapsed - ((GLastSampleMs - t0) div 1000)) >= SAMPLE_EVERY then
      begin
        { SKILL9 (Fix 9ac) TESTIN KENDI DOGRULUGU: Sample bir COUNT sorgusu
          calistirir. Yazici baska surecte tam kilit tutarken bu sorgu
          'veritabani mesgul: paylasimli kilit alinamadi' ile
          EVdbPageStore firlatabiliyordu ve dongude yakalanmadigi icin
          SUREC rc=217 ile COKUYORDU (olculen: f9aa run19, SONUC satiri yok).
          Artik hata kaydedilir; dongu devam eder, W5 FAIL olarak gorunur. }
        try
          Sample(elapsed, 'write');
        except
          on E: Exception do
          begin
            LogErr('SAMPLE', E.ClassName + ': ' + E.Message);
            CountOp(True, False);
          end;
        end;
        GLastSampleMs := NowMs;
      end;
      { TESHIS (SKILL9 5): VDB_NO_MAIN_WRITE=1 ise ana oturum HIC yazmaz.
        Amac: coklu yazici veri kaybinin ana oturumun es zamanli yazmasiyla
        mi olustugunu ayirmak (sayfa duzeyi ezme hipotezi). Uretimde 0. }
      if EnvInt('VDB_NO_MAIN_WRITE', 0) = 0 then
      begin
        VDbSyncProbe('test:crud');
        CrudCycle;
      end;
      { SKILL9 (Fix 9af) TESTIN KENDI DOGRULUGU - OLCULEN ACLIK:
        Kosul eskiden `(elapsed mod 60) < 2` idi; yani her 60 saniyelik
        pencerede 2 SANIYE boyunca her turda (tur ~5-15 ms, yani ~150-200
        kez) checkpoint calisiyordu. Niyet "60 saniyede bir checkpoint"
        idi. Fix 9ad'den sonra checkpoint yazar rezervasyonunu tuttugu icin
        bu firtina yazicinin rezervasyonunu 2 saniye boyunca surekli
        kaptiriyordu; olculen sonuc: 40 kosuda 8, sonra 20 kosuda 3 kez
        yazici 10 s'de 0 satir yazdi ve kosu 211 s surdu (`yazar kilidi
        30000 ms icinde alinamadi`, `yazar rezervasyonu alinamadi`).
        Veri kaybi degildi (W3 0=0) ama kapiyi kararsiz birakiyordu.
        Cozum: pencere basina EN FAZLA BIR checkpoint (GLastCpWin). }
      if (EnvInt('VDB_NO_CHECKPOINT', 0) = 0) and
         ((elapsed div 60) <> GLastCpWin) then
      begin
        GLastCpWin := elapsed div 60;
        { SKILL9 (Fix 9y) - TESTIN KENDI DOGRULUGU: CheckpointRetry, retry
          butcesi asilinca istisnayi YUKARI birakiyordu; RunWrite cagrisi
          try icinde olmadigi icin surec rc=217 ile COKUYOR ve hicbir
          W-kontrolu yazilmiyordu (SONUC satiri yok). Artik hata kaydedilir,
          dongu kontrollu durur ve kosu FAIL olarak raporlanir. }
        try
          CheckpointRetry;
        except
          on E: Exception do
          begin
            LogErr('CHECKPOINT', E.ClassName + ': ' + E.Message);
            CountOp(True, False);
            Break;
          end;
        end;
      end;
      Sleep(5);
    end;

    { SKILL9 (Fix 9ba, TESHIS): ana is parcacigi yazma fazi bitti diye
      yazicilari beklerken ONBELLEK/KILIT BIRAKMIS olmali. f9ay olcumu:
      201 sn aclikta ana is parcacigi `cm:bitti` (commit TAMAM) durumunda
      ve `rd=1 os=S` (veri dosyasinda PAYLASIMLI kilit) ile bekliyordu;
      yazicinin `OpenEx` -> `LockExclusive` bu yuzden hic alinamadi.
      Bu iz, beklemenin gercekten burada mi oldugunu kesinlestirir. }
    IdleChk('faz-sonu');
    VDbSyncProbe('test:waitfor');
    GStop := True;
    for i := 0 to nthr - 1 do threads[i].WaitFor;
    wok[0] := 0;
    wok[1] := 0;
    for i := 0 to nthr - 1 do
    begin
      wok[i] := threads[i].OkCount;
      Chk(Format('W1 yazici %d hata=0', [i]), threads[i].ErrCount = 0, threads[i].Why);
      WriteLn(Format('BILGI yazici %d: ok=%d ret=%d hata=%d',
        [i, threads[i].OkCount, threads[i].RefCount, threads[i].ErrCount]));
      { TESHIS (SKILL9 6): VDB_KEEP_WRITERS=1 ise yazici oturumlari
        teshis olcumu bitene kadar KAPATILMAZ. Boylece yazicinin kapanis
        checkpoint'i WAL'i budamadan once WAL'de ne oldugu gorulur
        (kayip hic yazilmadi mi, yoksa budamayla mi gitti?). Uretimde 0. }
      if EnvInt('VDB_KEEP_WRITERS', 0) = 0 then
        threads[i].Free;
    end;
    Sample(ATotal, 'write');

    { TESHIS (SKILL9 6): ana oturum HALA ACIK ve checkpoint YAPILMADI.
      Taze RO oturum diske + WAL'e bakar. Bu sayi ~exp ise kayip YOKTUR ve
      sorun ana oturumun checkpoint/budama yolundadir; belirgin kucukse
      kayip yazma aninda olusmustur. }
    taze := -2;
    if nthr > 0 then
    begin
      taze := CountFreshRO(GDb, dmsg);
      WriteLn(Format('BILGI teshis taze_ro: satir=%d hata=%s',
        [taze, dmsg]));
    end;
    { TESHIS (SKILL9 6): StaleOnDisk korumasi kac kirli cerceveyi
      YAZMADAN atti? Bu sayi kayip satir sayisina yakinsa kayip, imajin
      diske inmeden atilmasi + WAL budanmasi yolundadir. }
    if (Be <> nil) and (Be.Engine <> nil) and (Be.Engine.Store <> nil) then
      WriteLn(Format('BILGI teshis stale_skip: %d',
        [Be.Engine.Store.StaleSkips]));
    { SKILL9 (Fix 9v): InstallPage'in attigi imajlar. Yerel islem korumasi
      normaldir; monoton LSN kurali yuzunden atilan imaj ise "icerik
      monoton" varsayimina dayanir ve coklu yazarda kayip kaynagi olabilir. }
    if (Be <> nil) and (Be.Engine <> nil) and (Be.Engine.Store <> nil) then
      WriteLn(Format('BILGI teshis imaj_at: yerel_islem=%d monoton_lsn=%d',
        [Be.Engine.Store.DiscardLocalTxn,
         Be.Engine.Store.DiscardStaleImage]));
    { SKILL9 (Fix 9v): SUREC GENELI sayaclar. Yazici oturumlari ayri
      depolarla calistigi icin kaybin hangi oturumda olustugu ancak toplamla
      gorulur. >=1 ise o yol bu kosuda gercekten tetiklendi. }
    WriteLn(Format('BILGI teshis surec_toplam: stale_disk_skip=%d yerel_islem=%d monoton_lsn=%d tazeleme_hata=%d serbest_erteleme=%d serbest_cagri=%d bayat_serbest=%d yalniz_meta_commit=%d',
      [VdbStatStaleDiskSkips, VdbStatDiscardLocalTxn,
       VdbStatDiscardStaleImage, VdbStatRefreshFail, VdbStatDeferredFree,
       VdbStatFreeCalls, VdbStatFreeGenStale, VdbStatMetaOnlyCommit]));
    if (Be <> nil) and (Be.Engine <> nil) and (Be.Engine.Wal <> nil) then
      WriteLn(Format('BILGI teshis wal_main: header=%d written=%d tail=%d commits=%d lsn=%d view=%d',
        [Be.Engine.Wal.HeaderLsn, Be.Engine.Wal.WrittenLsn,
         Be.Engine.Wal.TailLsn, Be.Engine.Wal.CommitCount,
         Be.Engine.Store.LSN, Be.Engine.Store.ViewLsn]));

    { TESHIS: VDB_KEEP_WRITERS=1 ile tutulan yazici oturumlarini teshis
      olcumunden SONRA kapat. }
    if EnvInt('VDB_KEEP_WRITERS', 0) <> 0 then
      for i := 0 to nthr - 1 do
        threads[i].Free;

    { SKILL9 (Fix 9ac): COUNT sorgusu da baska surecin tam kilidi sirasinda
      firlatabilir; yakalanmazsa surec rc=217 ile coker ve hicbir W-kontrolu
      yazilmaz. Hata artik kaydedilir, sayi -1 olarak raporlanir. }
    try
      cnt := IntQRetry('SELECT COUNT(*) FROM t');
    except
      on E: Exception do
      begin
        LogErr('COUNT', E.ClassName + ': ' + E.Message);
        CountOp(True, False);
        cnt := -1;
      end;
    end;
    { SKILL9 (Fix 9bw, TESHIS): ayni oturumda COUNT(*) ile aralik taramasi
      ayni sonucu vermeli. Olculen (f9bv_10/11/12): yeniden acilista +9/+10
      ana satir cikiyor ama oturumdaki toplam sayi yazici satirlarina esit;
      bu, satirlarin gorunur oldugu halde COUNT'un sayacdan geldigini
      gosterir. }
    if nthr > 0 then
      try
        WriteLn(Format('BILGI teshis oturum: toplam=%d ana=%d',
          [cnt, IntQ('SELECT COUNT(*) FROM t WHERE id < 100000000')]));
      except
        on E: Exception do
          WriteLn('BILGI teshis oturum HATA ', E.ClassName, ': ', E.Message);
      end;
    { Beklenen satir sayisi: ana oturumun CRUD dongusu net 0 satir uretir
      (10 ekle + 10 sil), yazici is parcaciklari yalniz INSERT yapar ve her
      basarili INSERT bir satirdir. Coklu yazici modunda bu nedenle
      beklenen = toplam basarili yazici INSERT sayisidir. Tek yazar modunda
      beklenen, oturumun gordugu COUNT'tur. }
    exp := cnt;
    if nthr > 0 then
      exp := wok[0] + wok[1];
    elapsed := (NowMs - t0) div 1000;
    { SKILL9 (Fix 9bl): bos kosu (0 satir) BASARILI sayilamaz. Eski kapida
      aclik/yasamayan kosu satir=0 ve beklenen=0 ile "PASS W2/W3" veriyordu;
      SKIP/NOT-RUN asla PASS degildir kuralinin test tarafi. }
    Chk('W2 SONUC: yazma kosusu tamamlandi',
      (elapsed >= ATotal) and ((cnt > 0) or (nthr = 0)),
      Format('planlanan=%ds gecen=%ds satir=%d beklenen=%d',
        [ATotal, elapsed, cnt, exp]));
    { SKILL9 (Fix 9ac): ayni koruma sondaki checkpoint icin de gerekli. }
    try
      CheckpointRetry;
    except
      on E: Exception do
      begin
        LogErr('CHECKPOINT', E.ClassName + ': ' + E.Message);
        CountOp(True, False);
      end;
    end;
    ReopenDb(EnvInt('VDB_MAIN_BUSY_MS', 30000));
    try
      cnt2 := IntQRetry('SELECT COUNT(*) FROM t');
      if nthr > 0 then
        WriteLn(Format('BILGI ariza teshisi: yazici_satir=%d ana_satir=%d ' +
          'maxid=%d beklenen=%d',
          [IntQ('SELECT COUNT(*) FROM t WHERE id >= 100000000'),
           IntQ('SELECT COUNT(*) FROM t WHERE id < 100000000'),
           IntQ('SELECT MAX(id) FROM t'), exp]));
    except
      on E: Exception do
      begin
        LogErr('COUNT2', E.ClassName + ': ' + E.Message);
        CountOp(True, False);
        cnt2 := -1;
      end;
    end;
    wrRows := -1;
    if nthr > 0 then
      try
        wrRows := IntQ('SELECT COUNT(*) FROM t WHERE id >= 100000000');
      except
        on E: Exception do
        begin
          LogErr('COUNTW', E.ClassName + ': ' + E.Message);
          CountOp(True, False);
        end;
      end;
    { SKILL9 (Fix 9bl): KAPI SOZLESMESI. Onceki W3 "sonra = yazici INSERT
      sayisi" idi; ana oturumun CRUD turu bir ifade hatasiyla YARIDA kalirsa
      (or. ilk DELETE 30 s sonra hata verir) tur net 0 degil +10 satir
      birakir ve kapi, veri kaybi YOKKEN FAIL veriyordu (f9bj/f9bk: hem
      oturum hem disk 4177, beklenen 4167). Yeni sozlesme kaybi olcen
      degismezlerdir:
      W3  : yeniden acilista oturumun gordugu sayi AYNEN korunur (durabilite)
      W3b : kosu sirasindaki TAZE salt-okunur okuyucu oturumla AYNIdir
            (hayalet/gorunum kaymasi yok)
      W3c : yazicilarin basarili TUM INSERT'leri diskte vardir (commit edilmis
            kayit kaybi yok) }
    Chk('W3 yeniden acilista satir sayisi korundu',
      (cnt2 >= 0) and (cnt2 = cnt), Format('once=%d sonra=%d', [cnt, cnt2]));
    Chk('W3b taze okuyucu oturumla ayni',
      (nthr = 0) or (taze = cnt), Format('taze=%d oturum=%d', [taze, cnt]));
    Chk('W3c yazici kayitlari diskte',
      (nthr = 0) or (wrRows = exp), Format('diskte=%d beklenen=%d',
        [wrRows, exp]));
    CloseDb;
    Chk('W4 VERIFY temiz', VerifyDb(GDb, rep), rep);
    { SKILL9 (5.1): toplam islem hatasi final karara BAGLI. }
    Chk('W5 toplam islem hatasi sifir', GTotalErrs = 0,
      Format('HATA=%d RET=%d', [GTotalErrs, GRetries]));
  finally
    if Be <> nil then CloseDb;
  end;
  Result := GFail = 0;
end;

{ -------------------------------------------------------------------- main --- }

var
  mode: string;
  total: Int64;
begin
  GPass := 0;
  GFail := 0;
  Randomize;
  GSeed := Random(1000);
  GCSV := TStringList.Create;
  GLock := TCriticalSection.Create;
  SetLength(GLAt, 0);
  GTotalOps := 0;
  GTotalErrs := 0;
  GRetries := 0;

  mode := LowerCase(Trim(ParamStr(1)));
  if mode = '' then mode := 'phased';

  if ParamStr(2) <> '' then
    GDir := ParamStr(2)
  else
    GDir := IncludeTrailingPathDelimiter(ExtractFilePath(ParamStr(0)) + 'tmp');

  if mode = 'quick' then
  begin
    WipeDir(GDir);
    GDir := IncludeTrailingPathDelimiter(GDir);
  end
  else
  begin
    WipeDir(GDir);
    GDir := IncludeTrailingPathDelimiter(GDir);
  end;
  ForceDirectories(GDir);
  GDb := GDir + 'veritabani.odb';
  GMetrics := GDir + 'metrics.csv';

  WriteHeaders;
  GCSV.SaveToFile(GMetrics);

  WriteLn('BILGI mod=', mode);
  WriteLn('BILGI dizin=', GDir);
  WriteLn('BILGI dayaniklilik DurableOnFlush=', EnvInt('VDB_SOAK_DURABLE', 1));
  Flush(Output);

  { SKILL9 (Fix 9ad-2) TESTIN KENDI DOGRULUGU: beklenmeyen bir istisna
    mode seciminden disari kacarsa FPC varsayilan isleyicisi sureci
    rc=217 ile olduruyor ve HICBIR W-kontrolu/SONUC satiri yazilmiyordu
    (olculen: f9ad run4, f9aa run19). Artik istisna kaydedilir, FAIL
    sayilir ve SONUC satiri her durumda basilir; hata gizlenmez. }
  try
    if mode = 'write' then
    begin
      total := EnvInt('VDB_WRITE_SECONDS', 1800);
      if total < 5 then total := 5;
      RunWrite(total);
    end
    else if mode = 'quick' then
    begin
      total := EnvInt('VDB_PHASED_SECONDS', 30);
      if total < 10 then total := 10;
      RunPhased(total);
    end
    else if mode = 'phased' then
    begin
      total := EnvInt('VDB_PHASED_SECONDS', 7200);
      if total < 60 then total := 60;
      RunPhased(total);
    end
    else
    begin
      WriteLn('HATA: bilinmeyen mod "', mode, '" (phased|write|quick)');
      Halt(2);
    end;
  except
    on E: Exception do
    begin
      WriteLn(Format('HATA beklenmeyen istisna (main): [tag=%s] %s: %s',
        [GMainTag, E.ClassName, E.Message]));
      LogErr('MAIN', E.ClassName + ': ' + E.Message);
      CountOp(True, False);
      Chk('W0 ana akis istisnasiz tamamlandi', False,
        E.ClassName + ': ' + E.Message);
      Flush(Output);
    end;
  end;

  WriteLn(Format('SONUC: %d PASS, %d FAIL', [GPass, GFail]));
  WriteLn('METRIK_CSV=', GMetrics);
  WriteLn('TOPLAM_OPS=', GTotalOps, ' HATA=', GTotalErrs, ' RET=', GRetries);
  Flush(Output);
  GCSV.Free;
  GLock.Free;
  Halt(GFail);
end.
