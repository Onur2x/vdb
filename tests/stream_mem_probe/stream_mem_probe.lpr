program stream_mem_probe;
{ tests/stream_mem_probe - §8.1 ("gercek streaming") BELLEK UST SINIRI OLCUMU.

  NEDEN: §17.4'te "streaming icin bellek kullaniminin ust siniri bu turda
  olculmedi" diye acik bir madde kaldi. Mevcut kapilar (region_stream,
  stream_spill, pg_portal_stream) yalniz MOTORUN ic muhasebesini olcuyor
  (Cur.PeakBytes gibi); SUREC duzeyinde RSS hic olculmuyordu. Bu program
  tam olarak o boslugu kapatir: duz SELECT akisinin sonucu
  MADDELESTIRMEDIGINI, surec belleginin satir sayisindan bagimsiz
  kaldigini olcer.

  YONTEM:
    1) Tablo doldurulur (her satirda ~500 baytlik v TEXT).
    2) Tablo INSAATINDAN SONRA taban RSS okunur (insa maliyeti iddiaya
       karismaz).
    3) 'SELECT id, v FROM t' imleci TUKETILIR (biriktirilmez); her 2000
       satirda guncel RSS orneklenir, akis boyunca en yuksek RSS tutulur.
    4) Iki farkli satir sayisinda (6x fark) kosulur. Iddia: veri hacmi 6x
       artarken bellek artisi PLATO yapar ve sonuc kumesinin kendisinden
       (N * 500 bayt) COK daha kucuk kalir.

  Esikler sonuc kumesi boyutuna gore secildi, keyfi degil:
    - 50k satir  ~ 25 MB sonuc kumesi
    - 300k satir ~ 150 MB sonuc kumesi
    Maddellesen bir sonuc en az bu kadar bellek ister; 24 MiB siniri
    maddellesmenin OLMADIGINI kanitlar. Plato icin iki kosunun farki
    8 MiB'in altinda olmali.

  KAPI DEGILDIR: tests/run_gates.sh listesine eklenmez (kapi sayisi sabit;
  bu bir OLCUM KANITIDIR). Tekrarlanabilir komutlar:
    Windows: build/s9/stream_mem_win.sh
    Linux  : build/s9/stream_mem_linux.sh (WSL)

  Cikti: PASS/FAIL satirlari + SONUC: n PASS, m FAIL; FAIL varsa Halt(1). }

{$mode objfpc}{$H+}

uses
  {$IFDEF UNIX}cthreads,{$ENDIF}
  SysUtils, Classes, VDbTypes, VDbFactory, VDbBackendApi, VDbBackendV3,
  VDbTable, VDbSql, VDbErr, VDbExecutor;

{$IFDEF WINDOWS}
type
  TDword = LongWord;
  { PSAPI_WORKING_SET_INFORMATION yerine GetProcessMemoryInfo'nun
    PROCESS_MEMORY_COUNTERS yapisi. Derleme hedefi i386-win32 oldugu icin
    SIZE_T = 32 bit. }
  TProcessMemoryCounters = record
    cb: TDword;
    PageFaultCount: TDword;
    PeakWorkingSetSize: PtrUInt;
    WorkingSetSize: PtrUInt;
    QuotaPeakPagedPoolUsage: PtrUInt;
    QuotaPagedPoolUsage: PtrUInt;
    QuotaPeakNonPagedPoolUsage: PtrUInt;
    QuotaNonPagedPoolUsage: PtrUInt;
    PagefileUsage: PtrUInt;
    PeakPagefileUsage: PtrUInt;
  end;

function GetCurrentProcess: PtrUInt; stdcall; external 'kernel32.dll';
function GetProcessMemoryInfo(hProcess: PtrUInt;
  ppsmemCounters: Pointer; cb: TDword): LongBool; stdcall;
  external 'psapi.dll' name 'GetProcessMemoryInfo';
{$ENDIF}

const
  ROW_TEXT = 500;              // her satirdaki v boyu (bayt)
  LIMIT_DELTA = 24 * 1024 * 1024;   // akis basina kabul edilen ust sinir
  LIMIT_PLATEAU = 8 * 1024 * 1024;  // 6x veri icin ek artis siniri

var
  GPass, GFail: Integer;
  GDir, GDb: string;
  Be: TVdbBackendV3;
  Tb: TVTableDb;
  Sq: TVSql;
  { Olcumler sirayla burada toplanir (plato kontrolu icin). }
  GBulkDelta: array[0..7] of Int64;
  GBulkN: array[0..7] of Int64;
  GBulkCount: Integer;

procedure Chk(const AName: string; AOk: Boolean; const ADetail: string = '');
begin
  if AOk then
  begin
    Inc(GPass);
    WriteLn('PASS ', AName);
  end
  else
  begin
    Inc(GFail);
    WriteLn('FAIL ', AName, ' | ', ADetail);
  end;
end;

procedure Wipe(const ADir: string);
var
  sr: TSearchRec;
  d: string;
begin
  if not DirectoryExists(ADir) then Exit;
  d := IncludeTrailingPathDelimiter(ADir);
  if FindFirst(d + '*', faAnyFile, sr) = 0 then
  begin
    try
      repeat
        if (sr.Name = '.') or (sr.Name = '..') then Continue;
        if (sr.Attr and faDirectory) <> 0 then
          Wipe(d + sr.Name)
        else
          DeleteFile(d + sr.Name);
      until FindNext(sr) <> 0;
    finally
      FindClose(sr);
    end;
  end;
  RemoveDir(ADir);
end;

{ Surecin SU ANKI calisma kumesi (RSS). Windows: WorkingSetSize,
  Linux: /proc/self/status -> VmRSS. Basarisizsa -1. }
function CurrentRss(const AWhere: string): Int64;
{$IFDEF WINDOWS}
var
  mc: TProcessMemoryCounters;
begin
  FillChar(mc, SizeOf(mc), 0);
  mc.cb := SizeOf(mc);
  if GetProcessMemoryInfo(GetCurrentProcess(), @mc, SizeOf(mc)) then
    Result := Int64(mc.WorkingSetSize)
  else
  begin
    WriteLn('  (uyari: GetProcessMemoryInfo basarisiz, ', AWhere, ')');
    Result := -1;
  end;
end;
{$ELSE}
var
  sl: TStringList;
  i, p: Integer;
  line: string;
begin
  Result := -1;
  sl := TStringList.Create;
  try
    try
      sl.LoadFromFile('/proc/self/status');
    except
      WriteLn('  (uyari: /proc/self/status okunamadi, ', AWhere, ')');
      Exit;
    end;
    for i := 0 to sl.Count - 1 do
    begin
      line := sl[i];
      if Copy(line, 1, 6) = 'VmRSS:' then
      begin
        line := Trim(Copy(line, 7, MaxInt));
        p := Pos(' ', line);
        if p > 0 then line := Copy(line, 1, p - 1);
        Result := StrToInt64Def(line, -1) * 1024;
        Exit;
      end;
    end;
  finally
    sl.Free;
  end;
end;
{$ENDIF}

{ Tepe (peak) RSS: yalniz BILGI amacli; plato iddiasi ANLIK RSS ile olculur
  (peak monoton oldugu icin tablo insaatini da icerir). }
function PeakRssInfo: Int64;
{$IFDEF WINDOWS}
var
  mc: TProcessMemoryCounters;
begin
  FillChar(mc, SizeOf(mc), 0);
  mc.cb := SizeOf(mc);
  if GetProcessMemoryInfo(GetCurrentProcess(), @mc, SizeOf(mc)) then
    Result := Int64(mc.PeakWorkingSetSize)
  else
    Result := -1;
end;
{$ELSE}
var
  sl: TStringList;
  i, p: Integer;
  line: string;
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
      line := sl[i];
      if Copy(line, 1, 6) = 'VmHWM:' then
      begin
        line := Trim(Copy(line, 7, MaxInt));
        p := Pos(' ', line);
        if p > 0 then line := Copy(line, 1, p - 1);
        Result := StrToInt64Def(line, -1) * 1024;
        Exit;
      end;
    end;
  finally
    sl.Free;
  end;
end;
{$ENDIF}

{ Satirlari toplu yazar; her 1000 satirda tek transaction. }
procedure Bulk(const ATbl: string; AFrom, ATo: Integer);
var
  id, stop: Integer;
  v: string;
begin
  v := StringOfChar('x', ROW_TEXT);
  id := AFrom;
  while id <= ATo do
  begin
    Sq.Exec('BEGIN');
    stop := id + 999;
    if stop > ATo then stop := ATo;
    while id <= stop do
    begin
      Sq.Exec('INSERT INTO ' + ATbl + ' (id, v) VALUES (' + IntToStr(id) +
        ', ''' + IntToStr(id) + ':' + v + ''')');   // satir kimligi + dolgu
      Inc(id);
    end;
    Sq.Exec('COMMIT');
  end;
end;

type
  TStreamMeasure = record
    Rows: Integer;
    SumLen: Int64;
    BaseRss: Int64;
    MaxRss: Int64;
    PeakRss: Int64;      // bilgi
    Streamed: Boolean;
    DeltaMax: Int64;     // MaxRss - BaseRss
  end;

{ Duz SELECT akisini tuketir; satirlari BIRIKTIRMEZ. }
function StreamScan(const ATbl: string; AExpected: Integer;
  out M: TStreamMeasure): Boolean;
var
  Cur: TVdbRowCursor;
  res: TSqlResult;
  i, n: Integer;
  rss: Int64;
  okShape: Boolean;
begin
  Result := False;
  FillChar(M, SizeOf(M), 0);
  n := 0;
  okShape := True;
  M.Streamed := False;
  M.BaseRss := CurrentRss('akis oncesi');
  M.MaxRss := M.BaseRss;
  Cur := Sq.OpenCursor('SELECT id, v FROM ' + ATbl, nil, nil);
  try
    while Cur.NextChunk(1024, res) do
    begin
      for i := 0 to High(res.Rows) do
      begin
        if Length(res.Rows[i]) <> 2 then
        begin
          okShape := False;
          Break;
        end;
        Inc(M.SumLen, Length(res.Rows[i][1]));
        Inc(n);
        if (n mod 2000) = 0 then
        begin
          rss := CurrentRss('akis sirasinda');
          if rss > M.MaxRss then M.MaxRss := rss;
        end;
        if not okShape then Break;
      end;
      if not okShape then Break;
    end;
    { FStreamed imlecin ILK cekilisinde (akis ureteci icinde) yazilir;
      bu yuzden TUKETIMDEN SONRA okunur. }
    M.Streamed := Cur.FStreamed;
  finally
    Cur.Free;
  end;
  rss := CurrentRss('akis sonrasi');
  if rss > M.MaxRss then M.MaxRss := rss;
  M.PeakRss := PeakRssInfo;
  M.Rows := n;
  if M.BaseRss > 0 then
    M.DeltaMax := M.MaxRss - M.BaseRss
  else
    M.DeltaMax := -1;
  Result := okShape and (n = AExpected);
end;

procedure RunMeasure(const ATbl: string; AN: Integer);
var
  M: TStreamMeasure;
  shapeOk: Boolean;
  detail: string;
begin
  WriteLn('--- ', ATbl, ': ', AN, ' satir (sonuc kumesi ~ ',
    (Int64(AN) * ROW_TEXT) div (1024 * 1024), ' MB) ---');
  shapeOk := StreamScan(ATbl, AN, M);
  detail := 'n=' + IntToStr(M.Rows) + ' beklenen=' + IntToStr(AN) +
    ' base=' + IntToStr(M.BaseRss) + ' max=' + IntToStr(M.MaxRss) +
    ' delta=' + IntToStr(M.DeltaMax) + ' streamed=' +
    BoolToStr(M.Streamed, True);
  WriteLn('  olcum: ', detail);
  WriteLn('  okunan metin toplami: ', M.SumLen, ' bayt, tepe RSS (bilgi): ',
    M.PeakRss);
  Chk(ATbl + ' P1 tam sonuc (akis eksiksiz)', shapeOk, detail);
  Chk(ATbl + ' P2 duz SELECT akisli yolda (maddelestirilmedi)', M.Streamed,
    detail);
  Chk(ATbl + ' P3 akis bellegi sonuc kumesinden COK kucuk (< ' +
    IntToStr(LIMIT_DELTA div (1024 * 1024)) + ' MiB)', 
    (M.DeltaMax >= 0) and (M.DeltaMax < LIMIT_DELTA), detail);
  { Icerik gercekten okundu mu (bos satir donup "bellek kucuk" demesin). }
  Chk(ATbl + ' P4 icerik gercekten okundu (metin toplami > 0)',
    M.SumLen > Int64(AN) * (ROW_TEXT div 2), 'sumlen=' + IntToStr(M.SumLen));
  GBulkDelta[GBulkCount] := M.DeltaMax;
  GBulkN[GBulkCount] := AN;
  Inc(GBulkCount);
end;

var
  d1, d2: Int64;
begin
  GPass := 0;
  GFail := 0;
  GBulkCount := 0;
  GDir := IncludeTrailingPathDelimiter(ExtractFilePath(ParamStr(0)) +
    'stream_mem_probe_work');
  Wipe(GDir);
  ForceDirectories(GDir);
  GDb := GDir + 'data.odb';

  WriteLn('=== tests/stream_mem_probe (§8.1 bellek ust siniri) ===');
  Be := TVdbBackendV3.Create(GDb);
  Tb := TVTableDb.CreateBackend(Be);
  Tb.Open(GDir);
  Sq := TVSql.Create(Tb);
  try
    Sq.Exec('CREATE TABLE t50 (id INTEGER PRIMARY KEY, v TEXT)');
    Sq.Exec('CREATE TABLE t300 (id INTEGER PRIMARY KEY, v TEXT)');
    WriteLn('tablolar dolduruluyor...');
    Bulk('t50', 1, 50000);
    RunMeasure('t50', 50000);
    Bulk('t300', 1, 300000);
    RunMeasure('t300', 300000);
  except
    on E: Exception do
    begin
      Inc(GFail);
      WriteLn('FAIL beklenmeyen istisna: ', E.ClassName, ': ', E.Message);
    end;
  end;

  { Plato: 6x veri icin ek bellek artisi sinirli olmali. }
  d1 := GBulkDelta[0];
  d2 := GBulkDelta[1];
  Chk('P5 plato: 6x satirda bellek artisi ' +
    IntToStr(LIMIT_PLATEAU div (1024 * 1024)) + ' MiB altinda',
    (d1 >= 0) and (d2 >= 0) and ((d2 - d1) < LIMIT_PLATEAU),
    'd50=' + IntToStr(d1) + ' d300=' + IntToStr(d2));

  WriteLn('---');
  WriteLn(Format('SONUC: %d PASS, %d FAIL', [GPass, GFail]));
  Flush(Output);
  if GFail > 0 then Halt(1);
end.
