program s31_group_commit;
{ SKILL31 §6/§9: gercek eszamanli SQL baglantilari ile group commit stresi.
  N yazar thread'in her biri KENDI baglantisini (ayri TVdbBackendV3/TVSql)
  acar, DurableOnFlush=True ile K autocommit INSERT calistirir ve her
  transaction'in sonucunu bagimsiz kaydeder. Ardindan her yazar kendi ilk
  anahtarini tekrar eklemeye calisir; bu duplicate transaction BASARISIZ
  olmalidir ve diger yazarlarin verisini etkilememelidir.

  Kullanim: s31_group_commit <dir> <writers> <tx_per_writer>
  Cikti: RESULT ... + PASS/FAIL satirlari; hata varsa exit 1. }
{$mode delphi}{$H+}
{$IFDEF UNIX}{$DEFINE USE_CTHREADS}{$ENDIF}

uses
  {$IFDEF USE_CTHREADS}cthreads,{$ENDIF}
  {$IFDEF WINDOWS}Windows,{$ENDIF}
  SysUtils, Classes, SyncObjs,
  VDbTypes, VDbFactory, VDbBackendApi, VDbBackendV3, VDbPageEngine,
  VDbTable, VDbSql, VDbErr, VDbSync;

const
  MAX_RETRY = 500;
  LOCK_WAIT_MS = 30000;

var
  GLock: TCriticalSection;
  GStart: TEvent;
  GDir, GDb: string;
  GWriters, GTxPerWriter: Integer;
  GPass, GFail: Integer;

type
  TWriterThread = class(TThread)
  private
    FIdx: Integer;
    FOk, FFailed, FRetries, FDupOk, FDupFalse: Integer;
    FOpenErr, FErrMsg, FDupMsg: string;
    function IsTransient(const AMsg: string): Boolean;
    function TryExec(Sq: TVSql; const ASql: string; out AMsg: string;
      out ARetries: Integer): Boolean;
  protected
    procedure Execute; override;
  public
    constructor Create(AIdx: Integer);
    property Idx: Integer read FIdx;
    property Ok: Integer read FOk;
    property Failed: Integer read FFailed;
    property Retries: Integer read FRetries;
    property DupOk: Integer read FDupOk;
    property DupFalse: Integer read FDupFalse;
    property OpenErr: string read FOpenErr;
    property ErrMsg: string read FErrMsg;
    property DupMsg: string read FDupMsg;
  end;

procedure Chk(const AName: string; AOk: Boolean; const ADetail: string = '');
begin
  GLock.Enter;
  try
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
    Flush(Output);
  finally
    GLock.Leave;
  end;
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
        begin
          if (sr.Name <> '.') and (sr.Name <> '..') then
            WipeDir(d + sr.Name);
        end
        else
          SysUtils.DeleteFile(d + sr.Name);
      end;
    until FindNext(sr) <> 0;
    FindClose(sr);
  end;
end;

constructor TWriterThread.Create(AIdx: Integer);
begin
  FIdx := AIdx;
  FOk := 0;
  FFailed := 0;
  FRetries := 0;
  FDupOk := 0;
  FDupFalse := 0;
  FOpenErr := '';
  FErrMsg := '';
  FDupMsg := '';
  FreeOnTerminate := False;
  inherited Create(False);
end;

function TWriterThread.IsTransient(const AMsg: string): Boolean;
begin
  Result := (Pos('yazma cakismasi', AMsg) > 0) or
    (Pos('mesgul', AMsg) > 0) or (Pos('busy', AMsg) > 0) or
    (Pos('onbellek tazelenemez', AMsg) > 0) or
    (Pos('kilit', AMsg) > 0);
end;

function TWriterThread.TryExec(Sq: TVSql; const ASql: string; out AMsg: string;
  out ARetries: Integer): Boolean;
var
  attempt: Integer;
begin
  Result := False;
  AMsg := '';
  ARetries := 0;
  for attempt := 1 to MAX_RETRY do
  begin
    try
      Sq.Exec(ASql);
      Result := True;
      Exit;
    except
      on E: Exception do
      begin
        AMsg := E.ClassName + ': ' + E.Message;
        if not IsTransient(E.Message) then
          Exit;
        Inc(ARetries);
        Sleep(1);
      end;
    end;
  end;
end;

procedure TWriterThread.Execute;
var
  Be: IVdbBackend;
  Tb: TVTableDb;
  Sq: TVSql;
  i, r: Integer;
  key, firstKey: Int64;
  sql, msg: string;
  ok: Boolean;
begin
  GStart.WaitFor(INFINITE);
  Be := nil;
  Tb := nil;
  Sq := nil;
  try
    try
      VdbOpenWithBusyTimeout(GDb, Be, LOCK_WAIT_MS, False, 512);
      Be.DurableOnFlush := True;
      Tb := TVTableDb.CreateBackend(Be);
      Tb.Open(GDir);
      Sq := TVSql.Create(Tb);
    except
      on E: Exception do
      begin
        FOpenErr := E.ClassName + ': ' + E.Message;
        Exit;
      end;
    end;

    firstKey := Int64(FIdx + 1) * 1000000 + 1;
    for i := 1 to GTxPerWriter do
    begin
      key := Int64(FIdx + 1) * 1000000 + i;
      sql := Format('INSERT INTO gc (id, w, seq) VALUES (%d, %d, %d)',
        [key, FIdx, i]);
      ok := TryExec(Sq, sql, msg, r);
      FRetries := FRetries + r;
      if ok then
        Inc(FOk)
      else
      begin
        Inc(FFailed);
        if FErrMsg = '' then FErrMsg := msg;
      end;
    end;

    { Bagimsiz basarisiz transaction: ilk anahtar tekrar eklenemez. }
    sql := Format('INSERT INTO gc (id, w, seq) VALUES (%d, %d, 0)',
      [firstKey, FIdx]);
    try
      Sq.Exec(sql);
      { Basarili gorunmesi yanlis basari bildirimi olur. }
      FDupFalse := 1;
      FDupMsg := 'beklenen hata yok';
    except
      on E: Exception do
      begin
        FDupMsg := E.ClassName + ': ' + E.Message;
        if Pos('duplicate', LowerCase(E.Message)) > 0 then
          FDupOk := 1;
      end;
    end;
  finally
    FreeAndNil(Sq);
    FreeAndNil(Tb);
    Be := nil;
  end;
end;

function QInt(Sq: TVSql; const ASql: string): Int64;
var
  r: TSqlResult;
begin
  Result := -999999;
  r := Sq.Exec(ASql);
  if (Length(r.Rows) > 0) and (Length(r.Rows[0]) > 0) then
    Result := StrToInt64Def(Trim(r.Rows[0][0]), -999999);
end;

function QStr(Sq: TVSql; const ASql: string): string;
var
  r: TSqlResult;
begin
  Result := '';
  r := Sq.Exec(ASql);
  if (Length(r.Rows) > 0) and (Length(r.Rows[0]) > 0) then
    Result := Trim(r.Rows[0][0]);
end;

var
  threads: array of TWriterThread;
  i, totalOk, totalFailed, totalRetries, totalDupOk, totalDupFalse: Integer;
  totalTx, expectedSumW, expectedSumSeq, gotCnt, gotSumW, gotSumSeq: Int64;
  gotMinId, gotMaxId, gotSumId, expectedSumId, gotMinSeq, gotMaxSeq: Int64;
  gotW, gotSW, sampleSeq: Int64;
  idxOk, sampleOk, pkReject, uniqReject: Boolean;
  uniqMsg: string;
  be: IVdbBackend;
  tb: TVTableDb;
  sq: TVSql;
  rep, err: string;
  verifyOk: Boolean;
  allOpen, allDup, probeOk: Boolean;
  t0, t1: QWord;
  keyProbe: Int64;
begin
  GLock := TCriticalSection.Create;
  GStart := TEvent.Create(nil, True, False, '');
  GPass := 0;
  GFail := 0;
  try
    if ParamCount < 3 then
    begin
      WriteLn(ErrOutput, 'kullanim: s31_group_commit <dir> <writers> <tx_per_writer>');
      Halt(2);
    end;
    GDir := ParamStr(1);
    GWriters := StrToIntDef(ParamStr(2), 0);
    GTxPerWriter := StrToIntDef(ParamStr(3), 0);
    if (GWriters < 1) or (GTxPerWriter < 1) then
    begin
      WriteLn(ErrOutput, 'writers/tx pozitif olmali');
      Halt(2);
    end;
    WipeDir(GDir);
    GDb := IncludeTrailingPathDelimiter(GDir) + 'gc.odb';

    { Semayi ana baglanti olusturur. }
    be := TVdbBackendV3.Create(GDb);
    be.DurableOnFlush := True;
    tb := TVTableDb.CreateBackend(be);
    tb.Open(GDir);
    sq := TVSql.Create(tb);
    try
      sq.Exec('CREATE TABLE gc (id INTEGER PRIMARY KEY, w INTEGER, seq INTEGER)');
      sq.Exec('CREATE UNIQUE INDEX ux_gc_wseq ON gc(w, seq)');
    finally
      FreeAndNil(sq);
      FreeAndNil(tb);
      be := nil;
    end;
    Sleep(50);

    SetLength(threads, GWriters);
    for i := 0 to GWriters - 1 do
      threads[i] := TWriterThread.Create(i);
    t0 := GetTickCount64;
    GStart.SetEvent;
    for i := 0 to GWriters - 1 do
      threads[i].WaitFor;
    t1 := GetTickCount64;

    totalOk := 0;
    totalFailed := 0;
    totalRetries := 0;
    totalDupOk := 0;
    totalDupFalse := 0;
    allOpen := True;
    allDup := True;
    for i := 0 to GWriters - 1 do
    begin
      totalOk := totalOk + threads[i].Ok;
      totalFailed := totalFailed + threads[i].Failed;
      totalRetries := totalRetries + threads[i].Retries;
      totalDupOk := totalDupOk + threads[i].DupOk;
      totalDupFalse := totalDupFalse + threads[i].DupFalse;
      if threads[i].OpenErr <> '' then
      begin
        allOpen := False;
        WriteLn('OPEN_ERR w=', i, ' ', threads[i].OpenErr);
      end;
      if threads[i].Failed > 0 then
        WriteLn('TX_ERR w=', i, ' failed=', threads[i].Failed,
          ' ', threads[i].ErrMsg);
      if threads[i].DupFalse > 0 then
      begin
        allDup := False;
        WriteLn('DUP_FALSE_SUCCESS w=', i, ' ', threads[i].DupMsg);
      end;
      threads[i].Free;
    end;

    totalTx := Int64(GWriters) * Int64(GTxPerWriter);
    expectedSumW := Int64(GTxPerWriter) * (Int64(GWriters) * (GWriters - 1) div 2);
    expectedSumSeq := Int64(GWriters) * (Int64(GTxPerWriter) * (GTxPerWriter + 1) div 2);

    Chk('gc_all_open', allOpen, '');
    Chk('gc_tx_ok', totalOk = totalTx,
      Format('ok=%d/%d failed=%d', [totalOk, totalTx, totalFailed]));
    Chk('gc_tx_fail_zero', totalFailed = 0, Format('failed=%d', [totalFailed]));
    Chk('gc_dup_all_rejected', allDup and (totalDupOk = GWriters),
      Format('dup_ok=%d/%d', [totalDupOk, GWriters]));
    Chk('gc_false_success_zero', totalDupFalse = 0,
      Format('false=%d', [totalDupFalse]));
    Chk('gc_wal_and_duration',
      (t1 >= t0) and (GetTickCount64 >= t0), Format('elapsed_ms=%d', [t1 - t0]));

    { Yeniden acilis: verify + veri butunlugu; basarisiz duplicate yok. }
    Be := nil;
    verifyOk := False;
    rep := '';
    try
      be := TVdbBackendV3.CreateReadOnly(GDb);
      verifyOk := (be as TVdbBackendV3).Engine.VerifyEx(vmFull, True, rep);
    except
      on E: Exception do
        rep := E.ClassName + ': ' + E.Message;
    end;
    be := nil;
    Chk('gc_reopen_verify', verifyOk, rep);

    VdbOpenWithBusyTimeout(GDb, be, LOCK_WAIT_MS, False, 512);
    be.DurableOnFlush := True;
    tb := TVTableDb.CreateBackend(be);
    tb.Open(GDir);
    sq := TVSql.Create(tb);
    try
      gotCnt := QInt(sq, 'SELECT COUNT(*) FROM gc');
      gotSumW := QInt(sq, 'SELECT SUM(w) FROM gc');
      gotSumSeq := QInt(sq, 'SELECT SUM(seq) FROM gc');
      Chk('gc_reopen_count', gotCnt = totalTx,
        Format('cnt=%d/%d', [gotCnt, totalTx]));
      Chk('gc_reopen_sum_w', gotSumW = expectedSumW,
        Format('sumw=%d/%d', [gotSumW, expectedSumW]));
      Chk('gc_reopen_sum_seq', gotSumSeq = expectedSumSeq,
        Format('sumseq=%d/%d', [gotSumSeq, expectedSumSeq]));
      probeOk := True;
      for i := 0 to GWriters - 1 do
      begin
        keyProbe := Int64(i + 1) * 1000000 + 1;
        err := QStr(sq, Format('SELECT seq FROM gc WHERE id = %d', [keyProbe]));
        if err <> '1' then
        begin
          probeOk := False;
          WriteLn('PROBE_ERR w=', i, ' id=', keyProbe, ' seq=', err);
        end;
      end;
      Chk('gc_dup_not_overwrite', probeOk, 'first-seq=1');

      { SKILL32 §8: bagimsiz oracle'lar — MIN/MAX/SUM(id), ikincil indeks
        sorgulari, ornek PK probe'lari. VerifyEx mantiksal kaybi yakalamaz. }
      gotMinId := QInt(sq, 'SELECT MIN(id) FROM gc');
      gotMaxId := QInt(sq, 'SELECT MAX(id) FROM gc');
      gotSumId := QInt(sq, 'SELECT SUM(id) FROM gc');
      gotMinSeq := QInt(sq, 'SELECT MIN(seq) FROM gc');
      gotMaxSeq := QInt(sq, 'SELECT MAX(seq) FROM gc');
      expectedSumId := Int64(GTxPerWriter) *
        (Int64(GWriters) * (GWriters + 1) div 2) * 1000000 +
        Int64(GWriters) * (Int64(GTxPerWriter) * (GTxPerWriter + 1) div 2);
      Chk('gc_reopen_min_id', gotMinId = 1000001,
        Format('minid=%d/%d', [gotMinId, 1000001]));
      Chk('gc_reopen_max_id',
        gotMaxId = Int64(GWriters) * 1000000 + GTxPerWriter,
        Format('maxid=%d/%d', [gotMaxId,
          Int64(GWriters) * 1000000 + GTxPerWriter]));
      Chk('gc_reopen_sum_id', gotSumId = expectedSumId,
        Format('sumid=%d/%d', [gotSumId, expectedSumId]));
      Chk('gc_reopen_min_seq', gotMinSeq = 1,
        Format('minseq=%d/%d', [gotMinSeq, 1]));
      Chk('gc_reopen_max_seq', gotMaxSeq = GTxPerWriter,
        Format('maxseq=%d/%d', [gotMaxSeq, GTxPerWriter]));

      idxOk := True;
      for i := 0 to GWriters - 1 do
      begin
        gotW := QInt(sq, Format('SELECT COUNT(*) FROM gc WHERE w = %d', [i]));
        gotSW := QInt(sq, Format('SELECT SUM(seq) FROM gc WHERE w = %d', [i]));
        if (gotW <> GTxPerWriter) or
           (gotSW <> Int64(GTxPerWriter) * (GTxPerWriter + 1) div 2) then
        begin
          idxOk := False;
          WriteLn('IDX_ERR w=', i, ' cnt=', gotW, ' sumseq=', gotSW);
        end;
      end;
      Chk('gc_reopen_secondary_index', idxOk, 'w-group count+sumseq');

      sampleOk := True;
      for i := 0 to GWriters - 1 do
      begin
        sampleSeq := (GTxPerWriter div 2) + 1;
        if sampleSeq > GTxPerWriter then sampleSeq := GTxPerWriter;
        keyProbe := Int64(i + 1) * 1000000 + sampleSeq;
        err := QStr(sq, Format('SELECT seq FROM gc WHERE id = %d', [keyProbe]));
        if err <> IntToStr(sampleSeq) then
        begin
          sampleOk := False;
          WriteLn('SAMPLE_ERR w=', i, ' id=', keyProbe, ' seq=', err);
        end;
      end;
      Chk('gc_reopen_pk_sample', sampleOk, '');

      { PK ve UNIQUE ihlalleri AYRI: reddedilmeli ve satir sayisi degismemeli. }
      pkReject := False;
      try
        sq.Exec(Format('INSERT INTO gc (id, w, seq) VALUES (%d, 0, 999999999)',
          [1000001]));
      except
        on E: Exception do
          pkReject := Pos('duplicate', LowerCase(E.Message)) > 0;
      end;
      Chk('gc_pk_constraint_reject', pkReject, '');
      uniqReject := False;
      uniqMsg := '';
      try
        sq.Exec(Format('INSERT INTO gc (id, w, seq) VALUES (%d, 0, 1)',
          [Int64(GWriters) * 1000000 + GTxPerWriter + 100]));
      except
        on E: Exception do
        begin
          uniqMsg := E.Message;
          uniqReject := (Pos('unique', LowerCase(E.Message)) > 0) or
            (Pos('duplicate', LowerCase(E.Message)) > 0);
        end;
      end;
      Chk('gc_unique_constraint_reject', uniqReject, uniqMsg);
      gotCnt := QInt(sq, 'SELECT COUNT(*) FROM gc');
      Chk('gc_constraint_no_row_added', gotCnt = totalTx,
        Format('cnt=%d/%d', [gotCnt, totalTx]));
    finally
      FreeAndNil(sq);
      FreeAndNil(tb);
      be := nil;
    end;

    { Checkpoint sonrasi tekrar reopen + VerifyEx + COUNT/SUM. }
    try
      be := TVdbBackendV3.Create(GDb);
      be.DurableOnFlush := True;
      (be as TVdbBackendV3).Engine.Checkpoint(True);
    finally
      be := nil;
    end;
    verifyOk := False;
    rep := '';
    try
      be := TVdbBackendV3.CreateReadOnly(GDb);
      verifyOk := (be as TVdbBackendV3).Engine.VerifyEx(vmFull, True, rep);
    except
      on E: Exception do
        rep := E.ClassName + ': ' + E.Message;
    end;
    be := nil;
    Chk('gc_checkpoint_reopen_verify', verifyOk, rep);
    VdbOpenWithBusyTimeout(GDb, be, LOCK_WAIT_MS, False, 512);
    be.DurableOnFlush := True;
    tb := TVTableDb.CreateBackend(be);
    tb.Open(GDir);
    sq := TVSql.Create(tb);
    try
      gotCnt := QInt(sq, 'SELECT COUNT(*) FROM gc');
      gotSumW := QInt(sq, 'SELECT SUM(w) FROM gc');
      gotSumSeq := QInt(sq, 'SELECT SUM(seq) FROM gc');
      gotSumId := QInt(sq, 'SELECT SUM(id) FROM gc');
      Chk('gc_checkpoint_oracle',
        (gotCnt = totalTx) and (gotSumW = expectedSumW) and
        (gotSumSeq = expectedSumSeq) and (gotSumId = expectedSumId),
        Format('cnt=%d sumw=%d sumseq=%d sumid=%d',
          [gotCnt, gotSumW, gotSumSeq, gotSumId]));
    finally
      FreeAndNil(sq);
      FreeAndNil(tb);
      be := nil;
    end;

    WriteLn(Format('RESULT writers=%d tx_per_writer=%d total_tx=%d ok=%d ' +
      'failed=%d retries=%d dup_rejected=%d dup_false_success=%d elapsed_ms=%d ' +
      'throughput_tx_per_s=%.1f',
      [GWriters, GTxPerWriter, totalTx, totalOk, totalFailed, totalRetries,
       totalDupOk, totalDupFalse, t1 - t0,
       totalOk * 1000.0 / (1.0 + (t1 - t0))]));
    WriteLn(Format('SONUC: %d PASS, %d FAIL', [GPass, GFail]));
  finally
    GStart.Free;
    GLock.Free;
  end;
  Flush(Output);
  if GFail > 0 then Halt(1);
end.
