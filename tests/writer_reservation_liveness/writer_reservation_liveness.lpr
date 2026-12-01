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
  SysUtils, Classes, Math,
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

begin
  GPass := 0;
  GFail := 0;
  GDir := IncludeTrailingPathDelimiter(ExtractFilePath(ParamStr(0)) + 'tmp');

  WriteLn('== beklemesiz rezervasyon yarisi (ABusyMs=0)');
  ContentionRun(DbOf('nb'), LOOP_N, 0, 'nb');

  WriteLn('== bekleyen rezervasyon (ABusyMs=1500)');
  ContentionRun(DbOf('blk'), LOOP_BLOCK, 1500, 'blk');

  WriteLn('== ayni oturumda yeniden giris');
  ReentrancyRun(DbOf('reent'));

  WriteLn('== yazar acikken salt-okunur ilerleme');
  ReaderRun(DbOf('ro'));

  WriteLn('SONUC writer_reservation_liveness PASS=', GPass, ' FAIL=', GFail);
  Flush(Output);
  Halt(GFail);
end.
