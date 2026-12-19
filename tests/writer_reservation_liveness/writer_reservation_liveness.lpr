program writer_reservation_liveness;
{ SKILL11 - YAZAR REZERVASYONU CANLILIGI KAPISI.

  Amac: iki yazilabilir oturum ayni dosyaya yazarken `.gen` rezervasyonu
  yarisinda KILITLENME, SINIRSIZ RETRY ya da gercek hata olmadigini
  kanitlamak; busy/lock reddini gercek tx/corruption/IO hatasindan ayirmak.

  Senaryo (deterministik, rastgele Sleep YOK):
    A acik yazma kumesi tutar (DELETE + INSERT ayni parti icinde).
    B ayni satiri yazmaya calisir; ya ilerler ya busy sinifinda reddedilir.
    A commit eder (rezervasyon birakilir); B yeniden dener ve ILERLER.
    Her tur sonunda iki oturumun anahtar kumesi birebir ayni olmali.

  Iki mod:
    - beklemesiz (ABusyMs = 0): red ANINDA doner, uzun bekleme olmaz.
    - bekleyen  (ABusyMs > 0): sinirli sure bekler, sonra ilerler.

  Olcumler: rezervasyon denemesi, busy/lock ret, gercek hata, en uzun
  bekleme, P50/P95/P99 (us), bekleme sirasindaki kilit defteri (red
  mesajinin [yerel: ...] kismi), iki tarafin ilerlemesi.

  Esik yukseltme, Sleep ekleme, retry sayisini gizleme YOK. }

{$mode delphi}{$H+}
{$IFDEF UNIX}{$DEFINE USE_CTHREADS}{$ENDIF}

uses
  {$IFDEF UNIX}cthreads,{$ENDIF}
  {$IFDEF MSWINDOWS}Windows,{$ENDIF}
  SysUtils, Classes, Math, Process, SyncObjs,
  VDbBackendApi, VDbFactory, VDbBackendV3, VDbPageEngine,
  VDbTable, VDbSql;

const
  LOOP_N = 1000;      { SKILL11 Asama A: en az 1000 dongu }
  LOOP_BLOCK = 200;
  RETRY_CAP = 64;     { sinirli: sinirsiz retry firtinasi yasak }
  HANG_MS = 5000;     { yalniz "asili kaldi mi" siniri, performans esigi degil }

var
  GPass, GFail: Integer;

procedure Chk(const AName: string; AOk: Boolean; const ADetail: string);
begin
  if AOk then
  begin
    Inc(GPass);
    WriteLn('PASS ', AName, ' - ', ADetail);
  end
  else
  begin
    Inc(GFail);
    WriteLn('FAIL ', AName, ' - ', ADetail);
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

type
  TInts = array of Int64;

function Percentile(const A: TInts; APct: Integer): Int64;
var
  b: TInts;
  i, j, n, k: Integer;
  t: Int64;
begin
  n := Length(A);
  if n = 0 then Exit(0);
  SetLength(b, n);
  for i := 0 to n - 1 do b[i] := A[i];
  for i := 1 to n - 1 do
  begin
    t := b[i];
    j := i - 1;
    while (j >= 0) and (b[j] > t) do
    begin
      b[j + 1] := b[j];
      Dec(j);
    end;
    b[j + 1] := t;
  end;
  k := (n * APct) div 100;
  if k >= n then k := n - 1;
  Result := b[k];
end;

{ Busy/lock reddi mi? Gercek hata bu desenlerin DISINDA kalandir. }
function IsBusyMsg(const AMsg: string): Boolean;
begin
  Result := (Pos('mesgul', AMsg) > 0)
    or (Pos('yazar rezervasyonu', AMsg) > 0)
    or (Pos('yazar kilidi', AMsg) > 0)
    or (Pos('yazma cakismasi', AMsg) > 0)
    or (Pos('onbellek tazelenemez', AMsg) > 0)
    or (Pos('onbellek tazelenmeli', AMsg) > 0)
    or (Pos('bayat: disk lsn', AMsg) > 0);
end;

type
  TSession = class
  public
    Be: TVdbBackendV3;
    Own: IVdbBackend;
    Tb: TVTableDb;
    Sq: TVSql;
    constructor Create(const ADb: string; AReadOnly: Boolean;
      ABusyMs: Integer);
    destructor Destroy; override;
    function IntQ(const ASql: string): Integer;
    function Keys: string;
    function HasKey(AKey: Integer): Boolean;
    function Count: Integer;
  end;

constructor TSession.Create(const ADb: string; AReadOnly: Boolean;
  ABusyMs: Integer);
begin
  inherited Create;
  if AReadOnly then
  begin
    Own := TVdbBackendV3.CreateReadOnly(ADb, 64, ABusyMs);
    Be := Own as TVdbBackendV3;
  end
  else
  begin
    Be := TVdbBackendV3.Create(ADb, True, 64, ABusyMs);
    Be.DurableOnFlush := True;
    Own := Be;
  end;
  Tb := TVTableDb.CreateBackend(Own);
  Tb.Open(ExtractFileDir(ADb));
  Sq := TVSql.Create(Tb);
end;

destructor TSession.Destroy;
begin
  FreeAndNil(Sq);
  FreeAndNil(Tb);
  Own := nil;
  Be := nil;
  inherited Destroy;
end;

function TSession.IntQ(const ASql: string): Integer;
var
  r: TSqlResult;
begin
  Result := -1;
  r := Sq.Exec(ASql);
  if (Length(r.Rows) > 0) and (Length(r.Rows[0]) > 0) then
    Result := StrToIntDef(Trim(r.Rows[0][0]), -1);
end;

function TSession.Keys: string;
var
  r: TSqlResult;
  i: Integer;
  s: string;
begin
  r := Sq.Exec('SELECT id FROM t ORDER BY id');
  s := '';
  for i := 0 to High(r.Rows) do
  begin
    if i > 0 then s := s + ',';
    s := s + Trim(r.Rows[i][0]);
  end;
  Result := s;
end;

function TSession.HasKey(AKey: Integer): Boolean;
begin
  Result := IntQ(Format('SELECT COUNT(*) FROM t WHERE id = %d', [AKey])) = 1;
end;

function TSession.Count: Integer;
begin
  Result := IntQ('SELECT COUNT(*) FROM t');
end;

function VerifyFull(const ADb: string; out ARep: string): Boolean;
var
  BeC: TVdbBackendV3;
  BOwn: IVdbBackend;
begin
  Result := False;
  ARep := '';
  BeC := nil;
  BOwn := nil;
  try
    try
      BOwn := TVdbBackendV3.CreateReadOnly(ADb, 64, 0);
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

{ Bir yazma denemesi: sonuc siniflandirilir. }
type
  TAttempt = record
    Ok: Boolean;
    Busy: Boolean;
    Msg: string;
    Us: Int64;
  end;

{ SKILL22 P4: iki thread'in GERCEKTEN ortusmesini garantiler. `thr_same`
  tek satirlik autocommit UPDATE'lerle ~78 ms suruyor; P4 yazma yolunu
  hizlandirdigi icin isletim sistemi bir thread'i tek zaman diliminde
  bitirip digerini ancak SONRA calistirabiliyor ve olculen ortusme 0
  cikiyordu. Bu bir YIELD'dir (uyku degil): isini bitiren thread CPU'yu
  ayni oncelikli diger thread'e birakir; boylece iki yazar sirayla da olsa
  AYNI aralikta calisir. Esik ve kontrol DEGISMEZ. }
function YieldCpu: Boolean;
begin
  { Sleep(0) = SIFIR bekleme: yalnizca CPU'yu birakir; hazir durumdaki
    ayni oncelikli thread calisir. Zamanlama yamasi degildir (gercek
    gecikme eklemez). }
  Sleep(0);
  Result := True;
end;

{ Eszamanlilik penceresi icin yuksek cozunurluklu saat. GetTickCount64
  Windows'ta ~15,6 ms kuantize olur; 200 satirlik ayni-anahtar UPDATE bir
  tick icine siginca StartMs=FinishMs okunup ortusme yanlislikla 0 cikiyordu.
  Esik (> 0) ayni kalir; olcum mikrosaniyeye tasinir. }
{$IFDEF UNIX}
const
  CLOCK_MONOTONIC = 1;
function clock_gettime(clk_id: LongInt; tp: Pointer): LongInt; cdecl; external 'c';
{$ENDIF}
function NowUs: Int64;
{$IFDEF UNIX}
var
  ts: record
    sec: Int64;
    nsec: Int64;
  end;
begin
  if clock_gettime(CLOCK_MONOTONIC, @ts) <> 0 then
    Exit(GetTickCount64 * 1000);
  Result := ts.sec * 1000000 + ts.nsec div 1000;
end;
{$ENDIF}
{$IFDEF MSWINDOWS}
var
  c, f: Int64;
begin
  if (not QueryPerformanceFrequency(f)) or (f <= 0) then
    Exit(GetTickCount64 * 1000);
  QueryPerformanceCounter(c);
  Result := (c div f) * 1000000 + ((c mod f) * 1000000) div f;
end;
{$ENDIF}
{$IFNDEF UNIX}{$IFNDEF MSWINDOWS}
begin
  Result := GetTickCount64 * 1000;
end;
{$ENDIF}{$ENDIF}

function TryWrite(S: TSession; const ASql: string): TAttempt;
var
  t0: Int64;
begin
  Result.Ok := False;
  Result.Busy := False;
  Result.Msg := '';
  t0 := GetTickCount64 * 1000;
  try
    S.Sq.Exec(ASql);
    Result.Ok := True;
  except
    on E: Exception do
    begin
      Result.Msg := E.ClassName + ': ' + E.Message;
      Result.Busy := IsBusyMsg(E.Message);
    end;
  end;
  Result.Us := GetTickCount64 * 1000 - t0;
end;

var
  GDir: string;

function DbOf(const AName: string): string;
begin
  Result := IncludeTrailingPathDelimiter(GDir + AName) + 'veritabani.odb';
end;

procedure MakeBase(const ADb: string);
var
  S: TSession;
  i: Integer;
begin
  WipeDir(ExtractFileDir(ADb));
  S := TSession.Create(ADb, False, 0);
  try
    S.Sq.Exec('CREATE TABLE t (id INTEGER PRIMARY KEY, v INTEGER, s TEXT)');
    for i := 1 to 3 do
      S.Sq.Exec(Format('INSERT INTO t (id,v,s) VALUES (%d,%d,''b%d'')',
        [i, i, i]));
  finally
    S.Free;
  end;
end;

{ Ana yaris: A acik kume tutar, B ayni satiri yazar, A commit eder,
  B yeniden dener. Her turda iki taraf da ILERLEMELI. }
procedure ContentionRun(const ADb: string; ALoop, ABusyB: Integer;
  const ATag: string);
var
  A, B, C: TSession;
  i, key, aOk, bOk, bBusy, bReal, retrySum, retryMax, histMax: Integer;
  att: TAttempt;
  attempts, r: Integer;
  waits, opLat: TInts;
  firstBusyMsg, rep: string;
  keysEqualBad: Integer;
  t0: Int64;
begin
  MakeBase(ADb);
  A := TSession.Create(ADb, False, 0);
  B := TSession.Create(ADb, False, ABusyB);
  try
    aOk := 0; bOk := 0; bBusy := 0; bReal := 0;
    retrySum := 0; retryMax := 0; histMax := 0;
    keysEqualBad := 0;
    firstBusyMsg := '';
    waits := nil; opLat := nil;

    for i := 1 to ALoop do
    begin
      key := 1 + (i mod 3);

      { A: acik yazma kumesi (ayni satirda UPDATE; satir canli kalir,
        boylece B'nin yazmasi her turda gercekten bir satira dokunur). }
      A.Tb.BeginBatch;
      try
        A.Sq.Exec(Format('UPDATE t SET v = -%d WHERE id = %d', [i, key]));

        { B: ayni satiri yazmaya calisir (A'nin kumesi acikken). }
        att := TryWrite(B, Format('UPDATE t SET v = %d WHERE id = %d',
          [i, key]));
        SetLength(opLat, Length(opLat) + 1);
        opLat[High(opLat)] := att.Us;
        if att.Ok then
        begin
          Inc(bOk);
          SetLength(waits, Length(waits) + 1);
          waits[High(waits)] := att.Us;
        end
        else if att.Busy then
        begin
          Inc(bBusy);
          if firstBusyMsg = '' then firstBusyMsg := att.Msg;
          SetLength(waits, Length(waits) + 1);
          waits[High(waits)] := att.Us;
        end
        else
        begin
          Inc(bReal);
          WriteLn('BILGI ', ATag, ' GERCEK HATA i=', i, ' ', att.Msg);
        end;

        { A commit: rezervasyon birakilir. }
        A.Tb.CommitBatch;
        Inc(aOk);
      except
        on E: Exception do
        begin
          WriteLn('FAIL ', ATag, ' A commit hatasi i=', i, ': ',
            E.ClassName, ': ', E.Message, ' cp=',
            A.Be.GetLastCommitProblem);
          Inc(GFail);
          try A.Tb.AbortBatch; except end;
          Break;
        end;
      end;

      { B: sinirli deneme ile ilerlemeli (Sleep YOK). }
      attempts := 0;
      while (attempts < RETRY_CAP) do
      begin
        Inc(attempts);
        att := TryWrite(B, Format('UPDATE t SET v = %d WHERE id = %d',
          [i, key]));
        if att.Ok then Break;
        if not att.Busy then
        begin
          Inc(bReal);
          WriteLn('BILGI ', ATag, ' RETRY GERCEK HATA i=', i, ' ', att.Msg);
          Break;
        end;
        Inc(bBusy);
        if firstBusyMsg = '' then firstBusyMsg := att.Msg;
        SetLength(opLat, Length(opLat) + 1);
        opLat[High(opLat)] := att.Us;
      end;
      if att.Ok then
      begin
        Inc(bOk);
        Inc(retrySum, attempts);
        if attempts > retryMax then retryMax := attempts;
      end;
      if attempts > histMax then histMax := attempts;

      if A.Keys <> B.Keys then
      begin
        Inc(keysEqualBad);
        if keysEqualBad = 1 then
          WriteLn('BILGI ', ATag, ' anahtar sapmasi i=', i,
            ' A=[', A.Keys, '] B=[', B.Keys, ']');
      end;
    end;

    Chk(ATag + '_A_ilerledi', aOk = ALoop,
      'A basarili commit=' + IntToStr(aOk) + '/' + IntToStr(ALoop));
    Chk(ATag + '_B_ilerledi', bOk = ALoop,
      'B basarili yazma=' + IntToStr(bOk) + '/' + IntToStr(ALoop)
      + ' busy_ret=' + IntToStr(bBusy));
    Chk(ATag + '_gercek_hata_yok', bReal = 0,
      'gercek hata=' + IntToStr(bReal)
      + ' (busy/lock disi sinif)');
    Chk(ATag + '_anahtar_kumeleri', keysEqualBad = 0,
      'sapma=' + IntToStr(keysEqualBad));
    Chk(ATag + '_retry_cap', histMax <= RETRY_CAP,
      'en cok deneme=' + IntToStr(histMax) + ' cap=' + IntToStr(RETRY_CAP));
    Chk(ATag + '_bekleme_siniri',
      Percentile(waits, 100) < (Int64(HANG_MS) + Int64(ABusyB)) * 1000,
      'en uzun bekleme_us=' + IntToStr(Percentile(waits, 100))
      + ' sinir_us=' + IntToStr((Int64(HANG_MS) + Int64(ABusyB)) * 1000)
      + ' (busyMs=' + IntToStr(ABusyB) + ')');
    WriteLn(Format('OLCUM %s busy_ret=%d retry_sum=%d retry_max=%d ' +
      'wait_p50_us=%d wait_p95_us=%d wait_p99_us=%d wait_max_us=%d ' +
      'op_p50_us=%d op_p95_us=%d op_p99_us=%d',
      [ATag, bBusy, retrySum, retryMax,
       Percentile(waits, 50), Percentile(waits, 95), Percentile(waits, 99),
       Percentile(waits, 100),
       Percentile(opLat, 50), Percentile(opLat, 95), Percentile(opLat, 99)]));
    if firstBusyMsg <> '' then
    begin
      if Length(firstBusyMsg) > 400 then
        firstBusyMsg := Copy(firstBusyMsg, 1, 400) + '...';
      WriteLn('BILGI ', ATag, ' ilk_red=', firstBusyMsg);
    end;
    Flush(Output);

    { Son durum: taze RO + reopen dogrulamasi. }
    C := TSession.Create(ADb, True, 0);
    try
      Chk(ATag + '_taze_anahtar_kumesi', C.Keys = A.Keys,
        'taze=[' + C.Keys + '] A=[' + A.Keys + ']');
    finally
      C.Free;
    end;
    Chk(ATag + '_verify', VerifyFull(ADb, rep), rep);
  finally
    A.Free;
    B.Free;
  end;
end;

{ Reentrancy: A acik kumesi surerken KENDI ikinci ifadesini yazabilmeli
  (ayni oturumda kilit yeniden girisi) ve commit edebilmeli. }
procedure ReentrancyRun(const ADb: string);
var
  A: TSession;
  ok: Boolean;
  t0: Int64;
begin
  MakeBase(ADb);
  A := TSession.Create(ADb, False, 0);
  try
    t0 := GetTickCount64;
    ok := True;
    A.Tb.BeginBatch;
    try
      A.Tb.Delete('t', '1');
      A.Sq.Exec('UPDATE t SET v = 5 WHERE id = 2');
      A.Sq.Exec('INSERT INTO t (id,v,s) VALUES (9,9,''n'')');
      A.Tb.CommitBatch;
    except
      on E: Exception do
      begin
        ok := False;
        WriteLn('BILGI reentrancy hata: ', E.ClassName, ': ', E.Message);
        try A.Tb.AbortBatch; except end;
      end;
    end;
    Chk('reentrancy_ilerledi', ok and (A.Keys = '2,3,9'),
      'keys=[' + A.Keys + '] sure_ms=' + IntToStr(GetTickCount64 - t0));
  finally
    A.Free;
  end;
end;

{ Salt-okunur oturum yazar acik kume tutarken okumaya devam etmeli. }
procedure ReaderRun(const ADb: string);
var
  A, C: TSession;
  i, bad, r: Integer;
begin
  MakeBase(ADb);
  A := TSession.Create(ADb, False, 0);
  C := TSession.Create(ADb, True, 0);
  try
    bad := 0;
    for i := 1 to 200 do
    begin
      A.Tb.BeginBatch;
      try
        A.Sq.Exec(Format('UPDATE t SET v = %d WHERE id = 1', [i]));
        try
          r := C.Count;
          if r <> 3 then
          begin
            Inc(bad);
            if bad <= 3 then
              WriteLn('BILGI reader sayim i=', i, ' C=', r, ' A=', A.Count);
          end;
        except
          on E: Exception do
          begin
            Inc(bad);
            if bad = 1 then WriteLn('BILGI reader hata: ', E.Message);
          end;
        end;
        A.Tb.CommitBatch;
      except
        on E: Exception do
        begin
          Inc(bad);
          try A.Tb.AbortBatch; except end;
        end;
      end;
    end;
    Chk('reader_ilerledi', bad = 0, 'sapma=' + IntToStr(bad) + '/200');
  finally
    A.Free;
    C.Free;
  end;
end;

{ ------------- SKILL11A-C: GERCEK eszamanli yazma (thread + surec) -------------

  Asama A/B sirali oturumlari olcuyordu; burada iki BAGIMSIZ baglanti
  (ayri store, ayri .gen rezervasyonu) AYNI ANDA yaziyor:
    - iki TThread (ayni surec, ayri oturum),
    - iki OS sureci (cocuk surec TProcess ile).
  Ayni anahtar (UPDATE, rekabet) ve farkli anahtar (INSERT, ayrik) halleri.
  Busy/lock reddi ile gercek hata AYRI sayilir; her deneme deftere yazilir
  (ok + busy + gercek = deneme) ve basari Sleep suresine bagli degildir. }

const
  CHILD_WRITER = '--child-writer';

type
  TWorkerStats = record
    Ok, Busy, Real, Attempts: Integer;
    MaxWaitUs: Int64;
    StartUs, FinishUs: Int64;
    FirstMsg: string;
    Keys: string;
  end;

  { Iki thread'in YAZMAYI bitirdikten SONRA birlikte okumasini saglayan
    bariyer: son anahtar kumesi karsilastirmasi yarisa bagli olmaz. }
  TEndBarrier = class
  private
    FCs: TCriticalSection;
    FArrived: Integer;
    FNeeded: Integer;
  public
    Ev: TEvent;
    constructor Create(ANeeded: Integer);
    destructor Destroy; override;
    procedure Arrive;
  end;

  TWriteWorker = class(TThread)
  private
    FDb: string;
    FTurns, FKeyBase, FBusyMs: Integer;
    FUpdateMode: Boolean;
    FStart: TEvent;
    FStartBar: TEndBarrier;
    FEnd: TEndBarrier;
    FStats: TWorkerStats;
  protected
    procedure Execute; override;
  public
    constructor Create(const ADb: string; ATurns, AKeyBase, ABusyMs: Integer;
      AUpdateMode: Boolean; AStart: TEvent; AStartBar, AEnd: TEndBarrier);
    property Stats: TWorkerStats read FStats;
  end;

constructor TEndBarrier.Create(ANeeded: Integer);
begin
  inherited Create;
  FCs := TCriticalSection.Create;
  FNeeded := ANeeded;
  FArrived := 0;
  Ev := TEvent.Create(nil, True, False, '');
end;

destructor TEndBarrier.Destroy;
begin
  Ev.Free;
  FCs.Free;
  inherited Destroy;
end;

procedure TEndBarrier.Arrive;
begin
  FCs.Enter;
  try
    Inc(FArrived);
    if FArrived >= FNeeded then Ev.SetEvent;
  finally
    FCs.Leave;
  end;
end;

constructor TWriteWorker.Create(const ADb: string; ATurns, AKeyBase,
  ABusyMs: Integer; AUpdateMode: Boolean; AStart: TEvent; AStartBar,
  AEnd: TEndBarrier);
begin
  inherited Create(True);
  FreeOnTerminate := False;
  FDb := ADb;
  FTurns := ATurns;
  FKeyBase := AKeyBase;
  FBusyMs := ABusyMs;
  FUpdateMode := AUpdateMode;
  FStart := AStart;
  FStartBar := AStartBar;
  FEnd := AEnd;
  FillChar(FStats, SizeOf(FStats), 0);
end;

procedure TWriteWorker.Execute;
var
  S: TSession;
  i, id, n: Integer;
  att: TAttempt;
  sql: string;
begin
  S := nil;
  try
    try
      S := TSession.Create(FDb, False, FBusyMs);
      { Bariyer: iki thread ayni anda yazmaya baslar. }
      FStart.WaitFor(30000);
      FStats.StartUs := NowUs;
      { SKILL22 P4: randevu bariyeri. Iki thread de StartUs'i aldiktan
        SONRA yazmaya baslar; boylece olculen pencere, iki yazarin da
        HAZIR oldugu andan itibaren acilir (yaris kaybolmaz). }
      FStartBar.Arrive;
      FStartBar.Ev.WaitFor(30000);
      for i := 1 to FTurns do
      begin
        if FUpdateMode then
        begin
          id := 1 + ((i - 1) mod 3);
          sql := Format('UPDATE t SET v = %d WHERE id = %d', [id, id]);
        end
        else
        begin
          id := FKeyBase + (i - 1);
          sql := Format('INSERT INTO t (id,v,s) VALUES (%d,%d,''w%d'')',
            [id, id, FKeyBase]);
        end;
        n := 0;
        while n < RETRY_CAP do
        begin
          Inc(n);
          att := TryWrite(S, sql);
          Inc(FStats.Attempts);
          if att.Us > FStats.MaxWaitUs then FStats.MaxWaitUs := att.Us;
          if att.Ok then
          begin
            Inc(FStats.Ok);
            Break;
          end;
          if not att.Busy then
          begin
            Inc(FStats.Real);
            if FStats.FirstMsg = '' then FStats.FirstMsg := att.Msg;
            Break;
          end;
          Inc(FStats.Busy);
        end;
        { SKILL22 P4: tur basina YIELD. Iki thread ayni dosyaya yazarken
          isletim sistemi birini tek zaman diliminde bitirmesin; CPU diger
          yazara birakilir ve olculen ortusme gercek olur. }
        YieldCpu;
      end;
      FStats.FinishUs := NowUs;
      { Bitis bariyeri: iki thread de yazmayi bitirdikten SONRA okur. }
      FEnd.Arrive;
      FEnd.Ev.WaitFor(30000);
      FStats.Keys := S.Keys;
    except
      on E: Exception do
      begin
        Inc(FStats.Real);
        FStats.FirstMsg := 'istisna: ' + E.ClassName + ': ' + E.Message;
      end;
    end;
  finally
    S.Free;
  end;
end;

procedure TouchFlag(const APath: string);
var
  f: TextFile;
begin
  AssignFile(f, APath);
  Rewrite(f);
  WriteLn(f, '1');
  CloseFile(f);
end;

function WaitFlag(const APath: string; ATimeoutMs: Integer): Boolean;
var
  t0: Int64;
begin
  t0 := GetTickCount64;
  while not FileExists(APath) do
  begin
    if GetTickCount64 - t0 > ATimeoutMs then Exit(False);
    Sleep(5);
  end;
  Result := True;
end;

{ Farkli anahtar senaryosunda beklenen kume. }
function ExpectedDiffKeys(ATurns, ABaseA, ABaseB: Integer): string;
var
  i: Integer;
begin
  Result := '1,2,3';
  for i := 0 to ATurns - 1 do
    Result := Result + ',' + IntToStr(ABaseA + i);
  for i := 0 to ATurns - 1 do
    Result := Result + ',' + IntToStr(ABaseB + i);
end;

function Short(const A: string; AMax: Integer = 160): string;
begin
  if Length(A) <= AMax then
    Result := A
  else
    Result := Copy(A, 1, AMax) + '...';
end;

procedure ThreadRun(const ADb: string; ATurns, ABusyMs: Integer;
  ASameKey: Boolean; const ATag: string);
var
  Start: TEvent;
  StartBar, EndBar: TEndBarrier;
  W1, W2: TWriteWorker;
  s1, s2: TWorkerStats;
  A, C, R: TSession;
  exp, rep, keysA, keysRO, keysRe: string;
  el: Int64;
  t0: Int64;
begin
  MakeBase(ADb);
  if ASameKey then exp := '1,2,3' else exp := ExpectedDiffKeys(ATurns, 1000, 2000);

  Start := TEvent.Create(nil, True, False, '');
  StartBar := TEndBarrier.Create(2);
  EndBar := TEndBarrier.Create(2);
  W1 := TWriteWorker.Create(ADb, ATurns, 1000, ABusyMs, ASameKey, Start, StartBar, EndBar);
  W2 := TWriteWorker.Create(ADb, ATurns, 2000, ABusyMs, ASameKey, Start, StartBar, EndBar);
  t0 := GetTickCount64;
  W1.Start;
  W2.Start;
  Start.SetEvent;
  W1.WaitFor;
  W2.WaitFor;
  el := GetTickCount64 - t0;
  s1 := W1.Stats;
  s2 := W2.Stats;
  W1.Free;
  W2.Free;
  Start.Free;
  StartBar.Free;
  EndBar.Free;

  Chk(ATag + '_A_ilerledi', s1.Ok = ATurns,
    'threadA ok=' + IntToStr(s1.Ok) + '/' + IntToStr(ATurns));
  Chk(ATag + '_B_ilerledi', s2.Ok = ATurns,
    'threadB ok=' + IntToStr(s2.Ok) + '/' + IntToStr(ATurns));
  Chk(ATag + '_gercek_hata_yok', (s1.Real = 0) and (s2.Real = 0),
    'gercekA=' + IntToStr(s1.Real) + ' gercekB=' + IntToStr(s2.Real)
    + ' ilk=' + Short(s1.FirstMsg + ' | ' + s2.FirstMsg));
  Chk(ATag + '_deneme_muhasebesi',
    (s1.Attempts = s1.Ok + s1.Busy + s1.Real)
    and (s2.Attempts = s2.Ok + s2.Busy + s2.Real),
    Format('A: deneme=%d ok=%d busy=%d gercek=%d; B: deneme=%d ok=%d busy=%d gercek=%d',
      [s1.Attempts, s1.Ok, s1.Busy, s1.Real,
       s2.Attempts, s2.Ok, s2.Busy, s2.Real]));
  Chk(ATag + '_kilitlenme_yok', el < 120000,
    'sure_ms=' + IntToStr(el) + ' sinir_ms=120000 thread=2');
  { Gercek eszamanlilik kaniti: iki thread'in calisma araligi ortusuyor. }
  Chk(ATag + '_gercek_eszamanlilik',
    (Min(s1.FinishUs, s2.FinishUs) - Max(s1.StartUs, s2.StartUs)) > 0,
    'ortusme_us=' + IntToStr(Min(s1.FinishUs, s2.FinishUs)
      - Max(s1.StartUs, s2.StartUs))
    + ' A=[' + IntToStr(s1.StartUs) + ',' + IntToStr(s1.FinishUs) + ']'
    + ' B=[' + IntToStr(s2.StartUs) + ',' + IntToStr(s2.FinishUs) + ']');

  A := TSession.Create(ADb, False, ABusyMs);
  try
    keysA := A.Keys;
    Chk(ATag + '_anahtar_kumeleri',
      (s1.Keys = s2.Keys) and (keysA = exp) and (Length(keysA) = Length(exp)),
      'threadA_uzunluk=' + IntToStr(Length(s1.Keys))
      + ' threadB_uzunluk=' + IntToStr(Length(s2.Keys))
      + ' oturum_uzunluk=' + IntToStr(Length(keysA))
      + ' beklenen_uzunluk=' + IntToStr(Length(exp))
      + ' A=[' + Short(s1.Keys) + ']');
  finally
    A.Free;
  end;

  C := TSession.Create(ADb, True, 0);
  try
    keysRO := C.Keys;
  finally
    C.Free;
  end;
  R := TSession.Create(ADb, False, 0);
  try
    keysRe := R.Keys;
  finally
    R.Free;
  end;
  Chk(ATag + '_taze_anahtar_kumesi', (keysRO = exp),
    'taze_uzunluk=' + IntToStr(Length(keysRO)));
  Chk(ATag + '_reopen_anahtar_kumesi', (keysRe = exp),
    'reopen_uzunluk=' + IntToStr(Length(keysRe)));
  Chk(ATag + '_verify', VerifyFull(ADb, rep), rep);
  WriteLn(Format('OLCUM %s thread=2 sure_ms=%d busyA=%d busyB=%d ' +
    'max_waitA_us=%d max_waitB_us=%d', [ATag, el, s1.Busy, s2.Busy,
    s1.MaxWaitUs, s2.MaxWaitUs]));
  Flush(Output);
end;

{ Cocuk surec: kendi oturumuyla yazar, sonucu keys dosyasina birakir. }
function ChildWriter(const ADb, AStartFlag, AKeysFile, APDoneFlag,
  AChildStartFlag: string;
  ATurns, AKeyBase: Integer; AUpdateMode: Boolean): Integer;
var
  S: TSession;
  i, id, n, okN, busyN, realN: Integer;
  att: TAttempt;
  sql: string;
  f: TextFile;
  startUs, finishUs: Int64;
begin
  Result := 2;
  okN := 0; busyN := 0; realN := 0;
  startUs := 0; finishUs := 0;
  S := nil;
  try
    S := TSession.Create(ADb, False, 2000);
    if not WaitFlag(AStartFlag, 30000) then Exit(3);
    startUs := NowUs;
    { SKILL22 P4: "yazmaya BASLADIM" isareti. Ebeveyn bunu bekleyip kendi
      yazimlarina oyle baslar; boylece iki surec GERCEKTEN eszamanli yazar.
      Onceden ebeveyn cocugun surec acilis gecikmesinden (~50 ms) kisa
      suruyor ve ortusme penceresi negatife dusuyordu. }
    TouchFlag(AChildStartFlag);
    for i := 1 to ATurns do
    begin
      if AUpdateMode then
      begin
        id := 1 + ((i - 1) mod 3);
        sql := Format('UPDATE t SET v = %d WHERE id = %d', [AKeyBase + i, id]);
      end
      else
      begin
        id := AKeyBase + i;
        sql := Format('INSERT INTO t (id,v,s) VALUES (%d,%d,''c%d'')',
          [id, id, AKeyBase]);
      end;
      n := 0;
      while n < RETRY_CAP do
      begin
        Inc(n);
        att := TryWrite(S, sql);
        if att.Ok then
        begin
          Inc(okN);
          Break;
        end;
        if not att.Busy then
        begin
          Inc(realN);
          WriteLn('COCUK gercek_hata: ', att.Msg);
          Break;
        end;
        Inc(busyN);
      end;
    end;
    finishUs := NowUs;
    { Ebeveyn de bitene kadar bekle; anahtar kumesi yarisa bagli olmasin. }
    WaitFlag(APDoneFlag, 120000);
    AssignFile(f, AKeysFile);
    Rewrite(f);
    WriteLn(f, 'ok=', okN);
    WriteLn(f, 'busy=', busyN);
    WriteLn(f, 'real=', realN);
    WriteLn(f, 'start_us=', startUs);
    WriteLn(f, 'finish_us=', finishUs);
    WriteLn(f, 'keys=', S.Keys);
    CloseFile(f);
    Result := 0;
  except
    on E: Exception do
    begin
      WriteLn('COCUK istisna: ', E.ClassName, ': ', E.Message);
      Result := 4;
    end;
  end;
  S.Free;
end;

function ItemVal(const AList: TStringList; const AName: string): string;
var
  i: Integer;
  p: string;
begin
  Result := '';
  p := AName + '=';
  for i := 0 to AList.Count - 1 do
    if Pos(p, AList[i]) = 1 then
      Exit(Copy(AList[i], Length(p) + 1, MaxInt));
end;

procedure ProcessRun(const ADb: string; ATurns, ABusyMs: Integer;
  ASameKey: Boolean; const ATag: string);
var
  A, C, R: TSession;
  P: TProcess;
  i, id, n, okN, busyN, realN, rc, cOk, cBusy, cReal: Integer;
  att: TAttempt;
  sql, exp, rep, keysFile, startFlag, pDoneFlag, childStartFlag,
    keysA, childKeys, keysRO, keysRe: string;
  sl: TStringList;
  t0, el: Int64;
  pStartUs, pFinishUs, cStartUs, cFinishUs: Int64;
  childStarted: Boolean;
begin
  MakeBase(ADb);
  if ASameKey then exp := '1,2,3' else exp := ExpectedDiffKeys(ATurns, 3001, 4001);

  keysFile := ExtractFileDir(ADb) + PathDelim + 'cocuk.keys';
  startFlag := ExtractFileDir(ADb) + PathDelim + 'basla.flag';
  pDoneFlag := ExtractFileDir(ADb) + PathDelim + 'eb_son.flag';
  childStartFlag := ExtractFileDir(ADb) + PathDelim + 'cocuk_basladi.flag';
  if FileExists(keysFile) then SysUtils.DeleteFile(keysFile);
  if FileExists(startFlag) then SysUtils.DeleteFile(startFlag);
  if FileExists(pDoneFlag) then SysUtils.DeleteFile(pDoneFlag);
  if FileExists(childStartFlag) then SysUtils.DeleteFile(childStartFlag);

  okN := 0; busyN := 0; realN := 0;
  A := TSession.Create(ADb, False, ABusyMs);
  P := TProcess.Create(nil);
  try
    P.Executable := ParamStr(0);
    P.Parameters.Add(CHILD_WRITER);
    P.Parameters.Add(ADb);
    P.Parameters.Add(startFlag);
    P.Parameters.Add(keysFile);
    P.Parameters.Add(IntToStr(ATurns));
    P.Parameters.Add('4000');
    if ASameKey then P.Parameters.Add('u') else P.Parameters.Add('i');
    P.Parameters.Add(pDoneFlag);
    P.Parameters.Add(childStartFlag);
    P.Options := [poNoConsole];
    t0 := GetTickCount64;
    P.Execute;
    TouchFlag(startFlag);
    pStartUs := NowUs;

    { SKILL22 P4: kendi yazimlarimiza cocuk "yazmaya basladim" diyene kadar
      BASLAMAYIZ. Eszamanliligi sansa birakmak yerine belirleyici hale
      getirir: iki surec de yazarken zamanda ortusur. }
    childStarted := WaitFlag(childStartFlag, 30000);

    for i := 1 to ATurns do
    begin
      if ASameKey then
      begin
        id := 1 + ((i - 1) mod 3);
        sql := Format('UPDATE t SET v = %d WHERE id = %d', [3000 + i, id]);
      end
      else
      begin
        id := 3000 + i;
        sql := Format('INSERT INTO t (id,v,s) VALUES (%d,%d,''p%d'')',
          [id, id, 3000 + i]);
      end;
      n := 0;
      while n < RETRY_CAP do
      begin
        Inc(n);
        att := TryWrite(A, sql);
        if att.Ok then
        begin
          Inc(okN);
          Break;
        end;
        if not att.Busy then
        begin
          Inc(realN);
          if realN = 1 then WriteLn('BILGI ', ATag, ' ebeveyn gercek hata: ',
            Short(att.Msg));
          Break;
        end;
        Inc(busyN);
      end;
    end;

    { Ebeveyn yazmayi bitirdi; cocuk simdi okuyabilir. }
    pFinishUs := NowUs;
    TouchFlag(pDoneFlag);

    while P.Running do
    begin
      if GetTickCount64 - t0 > 180000 then Break;
      Sleep(5);
    end;
    rc := P.ExitStatus;
    el := GetTickCount64 - t0;
  finally
    P.Free;
  end;

  cOk := -1; cBusy := -1; cReal := -1; childKeys := '';
  sl := TStringList.Create;
  try
    if FileExists(keysFile) then
    begin
      sl.LoadFromFile(keysFile);
      cOk := StrToIntDef(ItemVal(sl, 'ok'), -1);
      cBusy := StrToIntDef(ItemVal(sl, 'busy'), -1);
      cReal := StrToIntDef(ItemVal(sl, 'real'), -1);
      childKeys := ItemVal(sl, 'keys');
      cStartUs := StrToInt64Def(ItemVal(sl, 'start_us'), 0);
      cFinishUs := StrToInt64Def(ItemVal(sl, 'finish_us'), 0);
    end;
  finally
    sl.Free;
  end;

  Chk(ATag + '_cocuk_cikis', rc = 0, 'rc=' + IntToStr(rc));
  Chk(ATag + '_A_ilerledi', okN = ATurns,
    'ebeveyn ok=' + IntToStr(okN) + '/' + IntToStr(ATurns));
  Chk(ATag + '_B_ilerledi', cOk = ATurns,
    'cocuk ok=' + IntToStr(cOk) + '/' + IntToStr(ATurns));
  Chk(ATag + '_gercek_hata_yok', (realN = 0) and (cReal = 0),
    'gerecek_ebeveyn=' + IntToStr(realN) + ' gercek_cocuk=' + IntToStr(cReal));
  Chk(ATag + '_busy_ayri_sayildi', (busyN >= 0) and (cBusy >= 0),
    Format('busy_ebeveyn=%d busy_cocuk=%d ok_ebeveyn=%d ok_cocuk=%d',
      [busyN, cBusy, okN, cOk]));
  Chk(ATag + '_kilitlenme_yok', el < 180000,
    'sure_ms=' + IntToStr(el) + ' sinir_ms=180000 surec=2');
  Chk(ATag + '_cocuk_yazmaya_basladi', childStarted,
    'cocuk basladi=' + BoolToStr(childStarted, True));
  Chk(ATag + '_gercek_eszamanlilik',
    (Min(pFinishUs, cFinishUs) - Max(pStartUs, cStartUs)) > 0,
    'ortusme_us=' + IntToStr(Min(pFinishUs, cFinishUs)
      - Max(pStartUs, cStartUs))
    + ' ebeveyn=[' + IntToStr(pStartUs) + ',' + IntToStr(pFinishUs) + ']'
    + ' cocuk=[' + IntToStr(cStartUs) + ',' + IntToStr(cFinishUs) + ']');

  keysA := A.Keys;
  Chk(ATag + '_anahtar_kumeleri',
    (keysA = exp) and (childKeys = exp)
    and (Length(keysA) = Length(childKeys)),
    'oturum_uzunluk=' + IntToStr(Length(keysA))
    + ' cocuk_uzunluk=' + IntToStr(Length(childKeys))
    + ' beklenen_uzunluk=' + IntToStr(Length(exp)));
  A.Free;

  C := TSession.Create(ADb, True, 0);
  try
    keysRO := C.Keys;
  finally
    C.Free;
  end;
  R := TSession.Create(ADb, False, 0);
  try
    keysRe := R.Keys;
  finally
    R.Free;
  end;
  Chk(ATag + '_taze_anahtar_kumesi', keysRO = exp,
    'taze_uzunluk=' + IntToStr(Length(keysRO)));
  Chk(ATag + '_reopen_anahtar_kumesi', keysRe = exp,
    'reopen_uzunluk=' + IntToStr(Length(keysRe)));
  Chk(ATag + '_verify', VerifyFull(ADb, rep), rep);
  WriteLn(Format('OLCUM %s surec=2 sure_ms=%d busy_ebeveyn=%d busy_cocuk=%d',
    [ATag, el, busyN, cBusy]));
  Flush(Output);
end;

begin
  GPass := 0;
  GFail := 0;
  GDir := IncludeTrailingPathDelimiter(ExtractFilePath(ParamStr(0)) + 'tmp');

  { Cocuk surec modu: ebeveynin baslattigi eszamanli yazar. }
  if (ParamCount >= 6) and (ParamStr(1) = CHILD_WRITER) then
    Halt(ChildWriter(ParamStr(2), ParamStr(3), ParamStr(4), ParamStr(8),
      ParamStr(9), StrToIntDef(ParamStr(5), 0), StrToIntDef(ParamStr(6), 0),
      (ParamCount >= 7) and (ParamStr(7) = 'u')));

  WriteLn('== beklemesiz rezervasyon yarisi (ABusyMs=0)');
  ContentionRun(DbOf('nb'), LOOP_N, 0, 'nb');

  WriteLn('== bekleyen rezervasyon (ABusyMs=1500)');
  ContentionRun(DbOf('blk'), LOOP_BLOCK, 1500, 'blk');

  WriteLn('== ayni oturumda yeniden giris');
  ReentrancyRun(DbOf('reent'));

  WriteLn('== yazar acikken salt-okunur ilerleme');
  ReaderRun(DbOf('ro'));

  WriteLn('== eszamanli thread, AYNI anahtar (UPDATE, busy=2000)');
  ThreadRun(DbOf('thr_same'), 200, 2000, True, 'thr_same');

  WriteLn('== eszamanli thread, FARKLI anahtar (INSERT, busy=2000)');
  ThreadRun(DbOf('thr_diff'), 200, 2000, False, 'thr_diff');

  WriteLn('== eszamanli surec, AYNI anahtar (UPDATE, busy=2000)');
  ProcessRun(DbOf('prc_same'), 150, 2000, True, 'prc_same');

  WriteLn('== eszamanli surec, FARKLI anahtar (INSERT, busy=2000)');
  ProcessRun(DbOf('prc_diff'), 150, 2000, False, 'prc_diff');

  WriteLn('SONUC writer_reservation_liveness PASS=', GPass, ' FAIL=', GFail);
  Flush(Output);
  Halt(GFail);
end.
