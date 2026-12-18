program bench_10m;
{ SKILL23 §5 (64-bit buyuk veri): 10M odakli test seti.

  AMAC: 64-bit hedefte 10.000.000 satirlik veriyle SKILL23 §5'te istenen
  odakli islemleri olcmek ve DOGRULAMAK: veri olusturma (toplu INSERT),
  ikincil + bilesik indeks olusturma, nokta sorgusu, aralik taramasi,
  COUNT(*), GROUP BY, aggregate JOIN, kucuk UPDATE/DELETE, yedekleme,
  geri yukleme ve yeniden acilis (kurtarma).

  KAPSAM DISI (bilincli): ORDER BY / DISTINCT / tam sonuc akisi gibi 10M
  satiri materyalize eden fazlar bu odakli sete DAHIL DEGILDIR; bunlar
  bench_scale kapisinda 5k/100k/1M (ve Win64 2M/5M) olculur. Bu kapida
  satir sayisi 10M oldugu icin yalniz toplulastiran (satir biriktirmeyen)
  sorgular kosulur; RSS bu yuzden sinirli kalir.

  DURUST SINIRLAR
  - SQLite karsilastirmasi YOKTUR; bu bir dogruluk + olcum setidir,
    hiz karsilastirmasi iddiasi kurmaz.
  - Profil: VDB_BENCH_VDB_DURABLE (varsayilan 0 = fsync checkpoint'e
    ertelenir), VDB_BENCH_WAL_MAX_BYTES (bos = motor varsayilani 64 MB;
    0 = sinirsiz). Gercek degerler .out dosyasina yazilir.
  - 10M satir RAM'e sigmaz; ara matris biriktiren sorgular burada yoktur.
  - Cikti: bench_10m.csv + bench_10m.out. Hata olursa RC=1.
}
{$mode delphi}{$H+}

uses
  SysUtils, Classes,
  VDbTypes, VDbFactory, VDbBackendApi, VDbTable, VDbSql, VDbBackendV3;

const
  BATCH = 100;
  DIM = 100;
  READ_REPS = 100;
  SCAN_REPS = 10;

type
  TPhase = record
    N: Int64;
    Name: string;
    Ops: Int64;
    TotalUs: Int64;
    P50, P95, P99: Int64;
  end;

var
  GPass, GFail: Integer;
  GDir, GWork: string;
  GPhases: array of TPhase;
  GPhaseCount: Integer;
  GLog: TStringList;
  GVDbDurable: Boolean;
  GWalMaxSet: Boolean;
  GWalMaxBytes: Int64;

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

procedure Chk(const AName: string; ACond: Boolean; const ADetail: string = '');
var
  s: string;
begin
  if ACond then
  begin
    Inc(GPass);
    s := 'PASS ' + AName;
  end
  else
  begin
    Inc(GFail);
    s := 'FAIL ' + AName;
  end;
  if ADetail <> '' then
    s := s + ' - ' + ADetail;
  GLog.Add(s);
  WriteLn(s);
  Flush(Output);
end;

procedure Info(const AText: string);
begin
  GLog.Add('BILGI ' + AText);
  WriteLn('BILGI ', AText);
  Flush(Output);
end;

function CheckOf(const APrefix, AKey: string): string;
var
  i: Integer;
  p: string;
begin
  p := APrefix + AKey + '=';
  Result := '';
  for i := 0 to GLog.Count - 1 do
    if Pos(p, GLog[i]) = 1 then
    begin
      Result := Copy(GLog[i], Length(p) + 1, MaxInt);
      Exit;
    end;
end;

procedure AddCheck(const APrefix, AKey, AValue: string);
begin
  GLog.Add(APrefix + AKey + '=' + AValue);
end;

function FileBytes(const APath: string): Int64;
var
  f: file;
begin
  Result := 0;
  if not FileExists(APath) then Exit;
  AssignFile(f, APath);
  Reset(f, 1);
  try
    Result := FileSize(f);
  finally
    CloseFile(f);
  end;
end;

function PathBytes(const APath: string): Int64;
var
  sr: TSearchRec;
  sub: string;
  rc: Integer;
begin
  Result := 0;
  if FileExists(APath) then Exit(FileBytes(APath));
  if not DirectoryExists(APath) then Exit;
  rc := FindFirst(IncludeTrailingPathDelimiter(APath) + '*', faAnyFile, sr);
  if rc <> 0 then Exit;
  try
    repeat
      if (sr.Name <> '.') and (sr.Name <> '..') then
      begin
        sub := IncludeTrailingPathDelimiter(APath) + sr.Name;
        if (sr.Attr and faDirectory) <> 0 then
          Result := Result + PathBytes(sub)
        else
          Result := Result + sr.Size;
      end;
    until FindNext(sr) <> 0;
  finally
    FindClose(sr);
  end;
end;

procedure WipePath(const APath: string);
var
  sr: TSearchRec;
  sub: string;
begin
  if DirectoryExists(APath) then
  begin
    sub := IncludeTrailingPathDelimiter(APath);
    if FindFirst(sub + '*', faAnyFile, sr) = 0 then
    begin
      repeat
        if (sr.Name <> '.') and (sr.Name <> '..') then
        begin
          if (sr.Attr and faDirectory) <> 0 then
            WipePath(sub + sr.Name)
          else
            SysUtils.DeleteFile(sub + sr.Name);
        end;
      until FindNext(sr) <> 0;
      FindClose(sr);
    end;
    RemoveDir(APath);
  end
  else if FileExists(APath) then
    SysUtils.DeleteFile(APath);
end;

function HeapBytes: Int64;
var
  h: THeapStatus;
begin
  h := GetHeapStatus;
  Result := Int64(h.TotalAllocated);
end;

procedure MemInfo(out ARss, APeak: Int64);
{$IFDEF WINDOWS}
var
  m: TPMC;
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
{$ENDIF}
end;

procedure CpuMs(out AUserMs, ASysMs: Int64);
{$IFDEF WINDOWS}
var
  c, e, k, u: TFTime;
  ku, kk: QWord;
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
{$ENDIF}
end;

function PctOf(const A: array of Int64; P: Integer): Int64;
var
  c: array of Int64;
  i, j, idx: Integer;
  t: Int64;
begin
  if Length(A) = 0 then Exit(0);
  SetLength(c, Length(A));
  for i := 0 to High(A) do
    c[i] := A[i];
  { kucuk diziler (en fazla 100 olcum): basit ekleme siralamasi }
  for i := 1 to High(c) do
  begin
    t := c[i];
    j := i - 1;
    while (j >= 0) and (c[j] > t) do
    begin
      c[j + 1] := c[j];
      Dec(j);
    end;
    c[j + 1] := t;
  end;
  idx := Round((Length(c) - 1) * P / 100.0);
  if idx < 0 then idx := 0;
  if idx > High(c) then idx := High(c);
  Result := c[idx];
end;

procedure AddPhase(AN: Int64; const AName: string; AOps: Integer;
  const Vals: array of Int64);
var
  idx, i: Integer;
  tot: Int64;
begin
  idx := GPhaseCount;
  if idx >= Length(GPhases) then
    SetLength(GPhases, idx + 64);
  tot := 0;
  for i := 0 to High(Vals) do
    Inc(tot, Vals[i]);
  GPhases[idx].N := AN;
  GPhases[idx].Name := AName;
  GPhases[idx].Ops := AOps;
  GPhases[idx].TotalUs := tot;
  { Sirali dagilimdan gercek yuzdelikler (bench_scale.PctOf ile ayni kural). }
  GPhases[idx].P50 := PctOf(Vals, 50);
  GPhases[idx].P95 := PctOf(Vals, 95);
  GPhases[idx].P99 := PctOf(Vals, 99);
  Inc(GPhaseCount);
end;

procedure AddOne(AN: Int64; const AName: string; AOps: Integer; AT0: Int64);
var
  v: array[0..0] of Int64;
begin
  v[0] := NowUs - AT0;
  AddPhase(AN, AName, AOps, v);
end;

function Exec1(Sq: TVSql; const ASql: string): TSqlResult;
begin
  Result := Sq.Exec(ASql);
end;

function Scalar(Sq: TVSql; const ASql: string): string;
var
  r: TSqlResult;
begin
  r := Sq.Exec(ASql);
  if Length(r.Rows) = 0 then Exit('');
  Result := r.Rows[0][0];
end;

function Scalar64(Sq: TVSql; const ASql: string; ADef: Int64 = -1): Int64;
begin
  Result := StrToInt64Def(Trim(Scalar(Sq, ASql)), ADef);
end;

procedure ApplyDurability(const ABe: IVdbBackend);
begin
  if ABe = nil then Exit;
  ABe.DurableOnFlush := GVDbDurable;
  if GWalMaxSet then
    (ABe as TVdbBackendV3).WalMaxBytes := GWalMaxBytes;
end;

{ M satir (id 0..M-1, grp = id mod 10) icin
  `JOIN dim d ON b.grp = d.id WHERE d.id < 50` eslesme sayisi: dim 0..99
  araligini kapsar, tum grp 0..9 degerleri < 50'dir ve her bench satiri
  tam bir dim satirina eslesir -> her satir tam bir kez sayilir. }
function JoinExpected(M: Int64): Int64;
begin
  Result := M;
end;

procedure WriteOutputs(AN: Int64);
var
  csv: TStringList;
  i: Integer;
  rss, peak, heapB, cpuU, cpuS: Int64;
begin
  csv := TStringList.Create;
  try
    csv.Add('engine,size,phase,ops,total_us,p50_us,p95_us,p99_us');
    for i := 0 to GPhaseCount - 1 do
      csv.Add(Format('vdb,%d,%s,%d,%d,%d,%d,%d',
        [GPhases[i].N, GPhases[i].Name, GPhases[i].Ops,
         GPhases[i].TotalUs, GPhases[i].P50, GPhases[i].P95, GPhases[i].P99]));
    csv.SaveToFile(IncludeTrailingPathDelimiter(GDir) + 'bench_10m.csv');
  finally
    csv.Free;
  end;
  if GVDbDurable then
    GLog.Add('DURABILITY=vdb:DurableOnFlush=1 (her autocommit yaziminda fsync)')
  else
    GLog.Add('DURABILITY=vdb:DurableOnFlush=0 (fsync checkpoint''e ertelenir)');
  if GWalMaxSet then
    GLog.Add(Format('WAL_MAX_BYTES=vdb:%d (VDB_BENCH_WAL_MAX_BYTES)', [GWalMaxBytes]))
  else
    GLog.Add('WAL_MAX_BYTES=vdb:default');
  MemInfo(rss, peak);
  heapB := HeapBytes;
  CpuMs(cpuU, cpuS);
  GLog.Add(Format('PROC_RSS_BYTES=%d', [rss]));
  GLog.Add(Format('PROC_PEAK_RSS_BYTES=%d', [peak]));
  GLog.Add(Format('HEAP_BYTES=%d', [heapB]));
  GLog.Add(Format('CPU_USER_MS=%d', [cpuU]));
  GLog.Add(Format('CPU_SYS_MS=%d', [cpuS]));
  GLog.Add(Format('SIZE=%d', [AN]));
  GLog.SaveToFile(IncludeTrailingPathDelimiter(GDir) + 'bench_10m.out');
end;

procedure RunAll(AN: Int64);
var
  Be: IVdbBackend;
  Tb: TVTableDb;
  Sq: TVSql;
  db, bk, rows: string;
  i, j, k, base: Integer;
  t0: Int64;
  vals: array of Int64;
  r: TSqlResult;
  keep, rangeLo, rangeHi: Int64;
  pointId, pointVal, rangeCnt, rangeSum, gsum, gcnt, jrows: Int64;
  joinExp, expRangeSum, expGroupSum, expJoin, updatedRemain, cnt: Int64;
  bkBytes, rss, peak, heapB, cpuU, cpuS: Int64;
  gRowCnt: Integer;
begin
  WipePath(GWork);
  ForceDirectories(GWork);
  db := IncludeTrailingPathDelimiter(GWork) + 'vdb.odb';
  bk := IncludeTrailingPathDelimiter(GWork) + 'backup.odb';

  pointId := AN div 2;
  rangeLo := AN div 5;
  rangeHi := rangeLo + 999;
  keep := AN - 100;
  expRangeSum := 500 * (2 * rangeLo + 999);   // 1000 terimin toplami

  AddCheck(Format('VDB_%d_', [AN]), 'ENGINE', 'vdb');
  AddCheck(Format('VDB_%d_', [AN]), 'N', IntToStr(AN));

  VdbOpen(db, Be, True, False);
  ApplyDurability(Be);
  Tb := TVTableDb.CreateBackend(Be);
  try
    Tb.Open(GWork);
    Sq := TVSql.Create(Tb);
    try
      t0 := NowUs;
      Exec1(Sq, 'CREATE TABLE bench (id INTEGER PRIMARY KEY, grp INTEGER, val INTEGER, txt TEXT)');
      Exec1(Sq, 'CREATE TABLE dim (id INTEGER PRIMARY KEY, name TEXT)');
      rows := '';
      for i := 0 to DIM - 1 do
      begin
        if i > 0 then rows := rows + ',';
        rows := rows + Format('(%d,''d%d'')', [i, i]);
      end;
      Exec1(Sq, 'INSERT INTO dim VALUES ' + rows);
      AddOne(AN, 'schema', 1, t0);

      t0 := NowUs;
      base := 0;
      while base < AN do
      begin
        rows := '';
        for j := 0 to BATCH - 1 do
        begin
          i := base + j;
          if i >= AN then Break;
          if j > 0 then rows := rows + ',';
          rows := rows + Format('(%d,%d,%d,''row-%d'')', [i, i mod 10, i, i]);
        end;
        Exec1(Sq, 'INSERT INTO bench VALUES ' + rows);
        Inc(base, BATCH);
        if (base mod 1000000) = 0 then
        begin
          WriteLn(Format('  ... %d / %d satir yazildi', [base, AN]));
          Flush(Output);
        end;
      end;
      AddOne(AN, 'bulk_insert', AN, t0);
      cnt := Scalar64(Sq, 'SELECT COUNT(*) FROM bench');
      AddCheck(Format('VDB_%d_', [AN]), 'COUNT_INSERT', IntToStr(cnt));
      Chk(Format('B1 %d toplu INSERT', [AN]), cnt = AN,
        Format('gercek=%d beklenen=%d', [cnt, AN]));

      t0 := NowUs;
      Exec1(Sq, 'CREATE INDEX ix_bench_grp ON bench(grp)');
      AddOne(AN, 'index_secondary', 1, t0);

      t0 := NowUs;
      Exec1(Sq, 'CREATE INDEX ix_bench_val_grp ON bench(val, grp)');
      AddOne(AN, 'index_composite', 1, t0);

      SetLength(vals, READ_REPS);
      pointVal := -1;
      for k := 0 to READ_REPS - 1 do
      begin
        t0 := NowUs;
        pointVal := Scalar64(Sq, Format('SELECT val FROM bench WHERE id = %d', [pointId]));
        vals[k] := NowUs - t0;
      end;
      AddPhase(AN, 'point_lookup', READ_REPS, vals);
      AddCheck(Format('VDB_%d_', [AN]), 'POINT', IntToStr(pointVal));
      Chk(Format('B2 %d nokta sorgusu', [AN]), pointVal = pointId,
        Format('val=%d beklenen=%d', [pointVal, pointId]));

      SetLength(vals, SCAN_REPS);
      rangeCnt := 0;
      rangeSum := 0;
      for k := 0 to SCAN_REPS - 1 do
      begin
        t0 := NowUs;
        r := Sq.Exec(Format('SELECT COUNT(*), SUM(val) FROM bench WHERE id BETWEEN %d AND %d',
          [rangeLo, rangeHi]));
        vals[k] := NowUs - t0;
        if Length(r.Rows) > 0 then
        begin
          rangeCnt := StrToInt64Def(r.Rows[0][0], 0);
          rangeSum := StrToInt64Def(r.Rows[0][1], 0);
        end;
      end;
      AddPhase(AN, 'range_scan', SCAN_REPS, vals);
      AddCheck(Format('VDB_%d_', [AN]), 'RANGE_COUNT', IntToStr(rangeCnt));
      AddCheck(Format('VDB_%d_', [AN]), 'RANGE_SUM', IntToStr(rangeSum));
      Chk(Format('B3 %d aralik taramasi', [AN]),
        (rangeCnt = 1000) and (rangeSum = expRangeSum),
        Format('count=%d sum=%d beklenen sum=%d', [rangeCnt, rangeSum, expRangeSum]));

      t0 := NowUs;
      cnt := Scalar64(Sq, 'SELECT COUNT(*) FROM bench');
      AddOne(AN, 'count_all', 1, t0);
      AddCheck(Format('VDB_%d_', [AN]), 'COUNT_ALL', IntToStr(cnt));
      Chk(Format('B4 %d tam COUNT(*)', [AN]), cnt = AN,
        Format('count=%d beklenen=%d', [cnt, AN]));

      t0 := NowUs;
      r := Sq.Exec('SELECT grp, COUNT(*), SUM(val) FROM bench GROUP BY grp ORDER BY grp');
      AddOne(AN, 'group_by', Length(r.Rows), t0);
      gcnt := 0;
      gsum := 0;
      for k := 0 to High(r.Rows) do
      begin
        Inc(gcnt, StrToInt64Def(r.Rows[k][1], 0));
        Inc(gsum, StrToInt64Def(r.Rows[k][2], 0));
      end;
      gRowCnt := Length(r.Rows);
      AddCheck(Format('VDB_%d_', [AN]), 'GROUP_ROWS', IntToStr(gRowCnt));
      AddCheck(Format('VDB_%d_', [AN]), 'GROUP_COUNT_SUM', IntToStr(gcnt));
      AddCheck(Format('VDB_%d_', [AN]), 'GROUP_SUM', IntToStr(gsum));
      Chk(Format('B5 %d GROUP BY', [AN]),
        (gRowCnt = 10) and (gcnt = AN) and (gsum = AN * (AN - 1) div 2),
        Format('rows=%d count_sum=%d sum=%d beklenen=%d', [gRowCnt, gcnt, gsum, AN * (AN - 1) div 2]));

      t0 := NowUs;
      jrows := Scalar64(Sq, 'SELECT COUNT(*) FROM bench b JOIN dim d ON b.grp = d.id WHERE d.id < 50');
      AddOne(AN, 'join', 1, t0);
      expJoin := JoinExpected(AN);
      AddCheck(Format('VDB_%d_', [AN]), 'JOIN_ROWS', IntToStr(jrows));
      Chk(Format('B6 %d aggregate JOIN', [AN]), jrows = expJoin,
        Format('join=%d beklenen=%d', [jrows, expJoin]));

      { Kucuk UPDATE: id < 1000 (tum satirlarin %0.01'i). WAL tavanini
        asmamak icin bilinçli olarak kucuk tutulur. }
      t0 := NowUs;
      Exec1(Sq, 'UPDATE bench SET val = val + 1 WHERE id < 1000');
      AddOne(AN, 'update', 1, t0);
      Chk(Format('B7 %d UPDATE 1000 satir', [AN]),
        (Scalar64(Sq, 'SELECT val FROM bench WHERE id = 500') = 501) and
        (Scalar64(Sq, 'SELECT SUM(val) FROM bench WHERE id < 1000') = 500500),
        Format('id500=%d sum=%d', [Scalar64(Sq, 'SELECT val FROM bench WHERE id = 500'),
          Scalar64(Sq, 'SELECT SUM(val) FROM bench WHERE id < 1000')]));

      { Kucuk DELETE: son 100 satir (id >= N-100). }
      t0 := NowUs;
      Exec1(Sq, Format('DELETE FROM bench WHERE id >= %d', [AN - 100]));
      AddOne(AN, 'delete', 1, t0);
      cnt := Scalar64(Sq, 'SELECT COUNT(*) FROM bench');
      Chk(Format('B8 %d DELETE 100 satir sonrasi satir sayisi', [AN]), cnt = keep,
        Format('count=%d beklenen=%d', [cnt, keep]));

      { Silme sonrasi beklenenler: kalan id 0..M-1, ilk min(1000,M) satirin
        val'i +1 (kalanlar icinde kalan kadari). }
      updatedRemain := keep;
      if updatedRemain > 1000 then updatedRemain := 1000;
      expGroupSum := keep * (keep - 1) div 2 + updatedRemain;
      expJoin := JoinExpected(keep);
      rangeCnt := Scalar64(Sq, Format('SELECT COUNT(*) FROM bench WHERE id BETWEEN %d AND %d',
        [rangeLo, rangeHi]));
      rangeSum := Scalar64(Sq, Format('SELECT SUM(val) FROM bench WHERE id BETWEEN %d AND %d',
        [rangeLo, rangeHi]));
      gsum := Scalar64(Sq, 'SELECT SUM(val) FROM bench');
      jrows := Scalar64(Sq, 'SELECT COUNT(*) FROM bench b JOIN dim d ON b.grp = d.id WHERE d.id < 50');
      Chk(Format('B9 %d update+delete sonrasi aralik/SUM/JOIN tutarli', [AN]),
        (rangeCnt = 1000) and (rangeSum = expRangeSum) and (gsum = expGroupSum) and
        (jrows = expJoin),
        Format('range=%d/%d sum=%d beklenen=%d join=%d beklenen=%d',
          [rangeCnt, rangeSum, gsum, expGroupSum, jrows, expJoin]));

      { Yedek + geri yukleme } 
      WipePath(bk);
      t0 := NowUs;
      Be.BackupTo(bk);
      AddOne(AN, 'backup', 1, t0);
      bkBytes := PathBytes(bk);
      AddCheck(Format('VDB_%d_', [AN]), 'BACKUP_BYTES', IntToStr(bkBytes));
      Chk(Format('B10 %d yedek dosyasi olusturuldu', [AN]), bkBytes > 0,
        Format('bytes=%d', [bkBytes]));

      t0 := NowUs;
      Be.RestoreFrom(bk);
      AddOne(AN, 'restore', 1, t0);
    finally
      Sq.Free;
    end;
  finally
    Tb.Free;
    Be := nil;
  end;

  { Geri yukleme sonrasi yeniden acilis + dogrulama (kurtarma penceresi). }
  t0 := NowUs;
  VdbOpen(db, Be, False, False);
  ApplyDurability(Be);
  Tb := TVTableDb.CreateBackend(Be);
  try
    Tb.Open(GWork);
    Sq := TVSql.Create(Tb);
    try
      cnt := Scalar64(Sq, 'SELECT COUNT(*) FROM bench');
      AddOne(AN, 'recovery_open', 1, t0);
      AddCheck(Format('VDB_%d_', [AN]), 'RECOVER_ROWS', IntToStr(cnt));
      pointVal := Scalar64(Sq, Format('SELECT val FROM bench WHERE id = %d', [pointId]));
      rangeCnt := Scalar64(Sq, Format('SELECT COUNT(*) FROM bench WHERE id BETWEEN %d AND %d',
        [rangeLo, rangeHi]));
      rangeSum := Scalar64(Sq, Format('SELECT SUM(val) FROM bench WHERE id BETWEEN %d AND %d',
        [rangeLo, rangeHi]));
      gsum := Scalar64(Sq, 'SELECT SUM(val) FROM bench');
      jrows := Scalar64(Sq, 'SELECT COUNT(*) FROM bench b JOIN dim d ON b.grp = d.id WHERE d.id < 50');
      Chk(Format('B11 %d yedek+geri yukleme+reopen veriyi korudu', [AN]),
        (cnt = keep) and (pointVal = pointId) and (rangeCnt = 1000) and
        (rangeSum = expRangeSum) and (gsum = expGroupSum) and (jrows = expJoin),
        Format('count=%d/%d point=%d/%d rangeCnt=%d/1000 rangeSum=%d/%d join=%d/%d sum=%d/%d',
          [cnt, keep, pointVal, pointId, rangeCnt, rangeSum, expRangeSum,
           jrows, expJoin, gsum, expGroupSum]));
      Chk(Format('B12 %d yeniden acilis (recovery_open) verisi dogru', [AN]),
        cnt = keep, Format('count=%d beklenen=%d', [cnt, keep]));

      MemInfo(rss, peak);
      heapB := HeapBytes;
      CpuMs(cpuU, cpuS);
      AddCheck(Format('VDB_%d_', [AN]), 'RSS_BYTES', IntToStr(rss));
      AddCheck(Format('VDB_%d_', [AN]), 'PEAK_RSS_BYTES', IntToStr(peak));
      AddCheck(Format('VDB_%d_', [AN]), 'HEAP_BYTES', IntToStr(heapB));
      AddCheck(Format('VDB_%d_', [AN]), 'CPU_USER_MS', IntToStr(cpuU));
      AddCheck(Format('VDB_%d_', [AN]), 'CPU_SYS_MS', IntToStr(cpuS));
      Chk(Format('B13 %d bellek olculdu (RSS>0, tepe>0)', [AN]),
        (rss > 0) and (peak > 0), Format('rss=%d peak=%d heap=%d', [rss, peak, heapB]));
    finally
      Sq.Free;
    end;
  finally
    Tb.Free;
    Be := nil;
  end;

  { Kalici temizlik: 10M veri dizini C: uzerinde buyuk yer kaplar; olcumler
    yukarida alindi. }
  WipePath(GWork);
end;

var
  n: Int64;
  sizeStr: string;
begin
  GPass := 0;
  GFail := 0;
  GPhaseCount := 0;
  GLog := TStringList.Create;
  try
    if ParamCount < 1 then
    begin
      WriteLn('kullanim: bench_10m <is dizini> [N]');
      Halt(2);
    end;
    GDir := ParamStr(1);
    if not DirectoryExists(GDir) then
      ForceDirectories(GDir);
    GWork := IncludeTrailingPathDelimiter(GDir) + 'work';
    sizeStr := GetEnvironmentVariable('VDB_BENCH_SIZES');
    if sizeStr = '' then
      sizeStr := ParamStr(2);
    if sizeStr = '' then
      sizeStr := '10000000';
    n := StrToInt64Def(Trim(sizeStr), 0);
    if n < 10000 then
    begin
      WriteLn('HATA: N >= 10000 olmali (verilen: ', sizeStr, ')');
      Halt(2);
    end;
    GVDbDurable := Trim(GetEnvironmentVariable('VDB_BENCH_VDB_DURABLE')) = '1';
    GWalMaxSet := Trim(GetEnvironmentVariable('VDB_BENCH_WAL_MAX_BYTES')) <> '';
    GWalMaxBytes := 0;
    if GWalMaxSet then
    begin
      GWalMaxBytes := StrToInt64Def(Trim(GetEnvironmentVariable('VDB_BENCH_WAL_MAX_BYTES')), -1);
      if GWalMaxBytes < 0 then
      begin
        WriteLn('HATA: VDB_BENCH_WAL_MAX_BYTES negatif olamaz');
        Halt(2);
      end;
      Info(Format('WAL bayt tavani (VDB_BENCH_WAL_MAX_BYTES)=%d', [GWalMaxBytes]));
    end;
    Info(Format('N=%d is_dizini=%s DurableOnFlush=%d', [n, GDir, Ord(GVDbDurable)]));
    try
      RunAll(n);
    except
      on E: Exception do
      begin
        Chk('X calisma tamamlandi', False, E.ClassName + ': ' + E.Message);
      end;
    end;
    WriteOutputs(n);
    WriteLn(Format('SONUC: %d PASS, %d FAIL', [GPass, GFail]));
    if GFail > 0 then
      Halt(1);
  finally
    GLog.Free;
  end;
end.
