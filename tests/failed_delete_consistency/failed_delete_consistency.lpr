program failed_delete_consistency;
{ SKILL11 - BASARISIZ DELETE / OTURUM GORUNUMU TUTARLILIGI KAPISI.

  Amac: DELETE basarisiz oldugunda (ya da commit edilemediginde) satirin
  oturum gorunumunde, taze okuyucuda, yeniden acilista ve VERIFY'de AYNI
  sekilde gorunmesini kanitlamak. Duplicate PK yutulmaz; COUNT ile
  karsilastirma yetmez, ANAHTAR KUMELERI birebir karsilastirilir.

  Not: DELETE/INSERT SQL katmani (TVTableDb) uzerinden yapilir; backend
  anahtari satir id'si DEGILDIR, dogrudan Be.Delete(11) yanlis anahtari
  siler. Hata noktalari yine backend test kancalariyla uretilir:
    - Be.DebugSetApplyFaultAfter(N): toplu yazim N satirdan sonra yarida
      kalir (ApplyBatch UndoApplied + LogAbort).
    - Be.DebugSetFaultAfterApply(True): toplu yazim motora uygulanir,
      motor commit'i (WAL) yazilmadan hata verilir (syncLsn = 0 kurtarma).
    - Gercek cakisma: ikinci oturum ayni satiri degistirir.

  Her senaryo kendi izole tmp dizininde calisir; rastgele Sleep YOK. }

{$mode delphi}{$H+}
{$IFDEF UNIX}{$DEFINE USE_CTHREADS}{$ENDIF}

uses
  {$IFDEF UNIX}cthreads,{$ENDIF}
  SysUtils, Classes,
  VDbBackendApi, VDbFactory, VDbBackendV3, VDbPageEngine,
  VDbTable, VDbSql;

const
  LOOP_N = 1000;   { SKILL11 Asama A: en az 1000 dongu }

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
  TSession = class
  public
    Be: TVdbBackendV3;
    Own: IVdbBackend;
    Tb: TVTableDb;
    Sq: TVSql;
    constructor Create(const ADb: string; AReadOnly: Boolean);
    destructor Destroy; override;
    function IntQ(const ASql: string): Integer;
    function Keys: string;
    function HasKey(AKey: Integer): Boolean;
    function Count: Integer;
    procedure Del(AKey: Integer);
  end;

constructor TSession.Create(const ADb: string; AReadOnly: Boolean);
begin
  inherited Create;
  if AReadOnly then
  begin
    Own := TVdbBackendV3.CreateReadOnly(ADb);
    Be := Own as TVdbBackendV3;
  end
  else
  begin
    Be := TVdbBackendV3.Create(ADb);
    Be.DurableOnFlush := True;
    { Sahiplik: IVdbBackend referansi tutulur; FreeAndNil(Be) serbest
      kalmis isaretciye dokunur (AV). }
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

{ Tablo katmani uzerinden PK ile silme (backend anahtari degil). }
procedure TSession.Del(AKey: Integer);
begin
  Tb.BeginBatch;
  Tb.Delete('t', IntToStr(AKey));
  Tb.CommitBatch;
end;

{ VERIFY FULL: rapor + rapordaki fiziksel anahtar sayisi. }
function VerifyFull(const ADb: string; out ARep: string;
  out APhysical: Integer): Boolean;
var
  BeC: TVdbBackendV3;
  BOwn: IVdbBackend;
  p: Integer;
  s: string;
begin
  Result := False;
  ARep := '';
  APhysical := -1;
  BeC := nil;
  BOwn := nil;
  try
    try
      BOwn := TVdbBackendV3.CreateReadOnly(ADb);
      BeC := BOwn as TVdbBackendV3;
      Result := BeC.Engine.VerifyEx(vmFull, True, ARep);
      p := Pos('anahtar=', ARep);
      if p > 0 then
      begin
        s := Copy(ARep, p + 8, 20);
        p := Pos(' ', s);
        if p > 0 then s := Copy(s, 1, p - 1);
        APhysical := StrToIntDef(s, -1);
      end;
    except
      on E: Exception do
        ARep := 'istisna: ' + E.ClassName + ': ' + E.Message;
    end;
  finally
    BeC := nil;
    BOwn := nil;
  end;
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
begin
  WipeDir(ExtractFileDir(ADb));
  S := TSession.Create(ADb, False);
  try
    S.Sq.Exec('CREATE TABLE t (id INTEGER PRIMARY KEY, v INTEGER, s TEXT)');
    S.Sq.Exec('INSERT INTO t (id,v,s) VALUES (11,11,''s11'')');
  finally
    S.Free;
  end;
end;

procedure ScenarioAbort(const ADb: string);
var
  A, B, F: TSession;
  kA, kB, kF, kR: string;
  phys, nA, nFresh, nRe: Integer;
  rep: string;
  ok: Boolean;
begin
  MakeBase(ADb);
  A := TSession.Create(ADb, False);
  B := TSession.Create(ADb, False);
  try
    A.Tb.BeginBatch;
    A.Tb.Delete('t', '11');
    A.Tb.AbortBatch;

    ok := A.HasKey(11);
    Chk('abort_A_gorunum', ok, 'id=11 gorunur mu=' + BoolToStr(ok, True));
    nA := A.Count;
    nFresh := B.Count;
    Chk('abort_sayim_esit', nA = nFresh,
      'A=' + IntToStr(nA) + ' B=' + IntToStr(nFresh));
    kA := A.Keys;
    kB := B.Keys;
    Chk('abort_anahtar_kumesi', kA = kB, 'A=[' + kA + '] B=[' + kB + ']');

    F := TSession.Create(ADb, True);
    try
      kF := F.Keys;
    finally
      F.Free;
    end;
    Chk('abort_taze_anahtarlar', kA = kF, 'taze=[' + kF + ']');

    ok := VerifyFull(ADb, rep, phys);
    Chk('abort_verify', ok and ((phys = nA) or (phys = nA + 1)),
      'verify=' + BoolToStr(ok, True) + ' fiziksel=' + IntToStr(phys)
      + ' A=' + IntToStr(nA) + ' | ' + rep);

    { satir durdugu icin ayni PK ile INSERT DUPLICATE PK vermeli }
    ok := False;
    try
      A.Sq.Exec('INSERT INTO t (id,v,s) VALUES (11,99,''dup'')');
    except
      on E: Exception do
        ok := Pos('duplicate PK', E.Message) > 0;
    end;
    Chk('abort_dup_pk_beklenen', ok, 'INSERT 11 duplicate PK vermeli');

    A.Del(11);
    nA := A.Count;
    Chk('abort_sonra_silindi', (nA = 0) and (not A.HasKey(11)),
      'A count=' + IntToStr(nA) + ' keys=[' + A.Keys + ']');
  finally
    A.Free;
    B.Free;
  end;
  F := TSession.Create(ADb, True);
  try
    nFresh := F.Count;
  finally
    F.Free;
  end;
  A := TSession.Create(ADb, False);
  try
    nRe := A.Count;
    kR := A.Keys;
  finally
    A.Free;
  end;
  Chk('abort_silme_taze_reopen', (nFresh = 0) and (nRe = 0),
    'taze=' + IntToStr(nFresh) + ' reopen=' + IntToStr(nRe)
    + ' reopen_keys=[' + kR + ']');
end;

procedure ScenarioApplyFault(const ADb: string);
var
  A, B: TSession;
  nA, nFresh: Integer;
  rep: string;
  phys: Integer;
  failed: Boolean;
  ok: Boolean;
begin
  MakeBase(ADb);
  A := TSession.Create(ADb, False);
  B := TSession.Create(ADb, False);
  try
    failed := False;
    A.Sq.Exec('INSERT INTO t (id,v,s) VALUES (12,12,''s12'')');
    A.Tb.BeginBatch;
    A.Tb.Delete('t', '11');
    A.Tb.Delete('t', '12');
    { N=1: ikinci kaydin islenmesi sirasinda hata enjekte edilir; ilk kayit
      uygulanmisken yarim kalir ve UndoApplied ikisini de geri almali. }
    A.Be.DebugSetApplyFaultAfter(1);
    try
      A.Tb.CommitBatch;
    except
      on E: Exception do
        failed := True;
    end;
    A.Be.DebugSetApplyFaultAfter(0);
    Chk('applyfault_hata_uretim', failed, 'commit istisna verdi');

    ok := A.HasKey(11) and A.HasKey(12);
    Chk('applyfault_A_satir_yerinde', ok,
      'A id=11=' + BoolToStr(A.HasKey(11), True)
      + ' id=12=' + BoolToStr(A.HasKey(12), True));
    nA := A.Count;
    nFresh := B.Count;
    Chk('applyfault_sayim_esit', nA = nFresh,
      'A=' + IntToStr(nA) + ' B=' + IntToStr(nFresh));
    Chk('applyfault_anahtar_kumesi', A.Keys = B.Keys,
      'A=[' + A.Keys + '] B=[' + B.Keys + ']');
    ok := VerifyFull(ADb, rep, phys);
    Chk('applyfault_verify', ok and ((phys = nFresh) or (phys = nFresh + 1)),
      'fiziksel=' + IntToStr(phys) + ' taze=' + IntToStr(nFresh)
      + ' | ' + rep);

    A.Tb.BeginBatch;
    A.Tb.Delete('t', '11');
    A.Tb.Delete('t', '12');
    A.Tb.CommitBatch;
    Chk('applyfault_sonra_silindi',
      (A.Count = 0) and (B.Count = 0),
      'A=' + IntToStr(A.Count) + ' B=' + IntToStr(B.Count));
  finally
    A.Free;
    B.Free;
  end;
end;

procedure ScenarioAfterApplyFault(const ADb: string);
var
  A, B, F: TSession;
  nA, nFresh, phys: Integer;
  rep: string;
  failed: Boolean;
  ok: Boolean;
  poisoned: Boolean;
begin
  MakeBase(ADb);
  A := TSession.Create(ADb, False);
  B := TSession.Create(ADb, False);
  try
    failed := False;
    A.Tb.BeginBatch;
    A.Tb.Delete('t', '11');
    A.Be.DebugSetFaultAfterApply(True);
    try
      A.Tb.CommitBatch;
    except
      on E: Exception do
        failed := True;
    end;
    A.Be.DebugSetFaultAfterApply(False);
    Chk('afterapply_hata_uretim', failed, 'commit istisna verdi');

    poisoned := A.Be.Engine.Poisoned;
    WriteLn('BILGI afterapply poisoned=', BoolToStr(poisoned, True),
      ' problem=', A.Be.GetLastCommitProblem,
      ' wal_hdr=', A.Be.Engine.Wal.HeaderLsn,
      ' wal_written=', A.Be.Engine.Wal.WrittenLsn,
      ' wal_commits=', A.Be.Engine.Wal.CommitCount,
      ' store_lsn=', A.Be.Engine.Store.LSN,
      ' view=', A.Be.Engine.Store.ViewLsn,
      ' dur=', A.Be.Engine.Store.DurableLsn,
      ' eng_count=', A.Be.Engine.GetCount);
    Flush(Output);

    if poisoned then
      Chk('afterapply_fail_closed', True, 'motor POISONED - fail-closed')
    else
    begin
      ok := A.HasKey(11);
      Chk('afterapply_A_satir_yerinde', ok,
        'A id=11=' + BoolToStr(ok, True));
      nA := A.Count;
      nFresh := B.Count;
      Chk('afterapply_sayim_esit', nA = nFresh,
        'A=' + IntToStr(nA) + ' B=' + IntToStr(nFresh));
      Chk('afterapply_anahtar_kumesi', A.Keys = B.Keys,
        'A=[' + A.Keys + '] B=[' + B.Keys + ']');
      ok := VerifyFull(ADb, rep, phys);
      { VERIFY 'anahtar=' sayisi tablo katalog kaydini da sayar; bu yuzden
        satir sayisi ya phys ya da phys-1 olabilir. Asil olcut anahtar
        kumelerinin birebir esitligi ve verify'in temiz olmasidir. }
      Chk('afterapply_verify', ok and ((phys = nFresh) or (phys = nFresh + 1)),
        'fiziksel=' + IntToStr(phys) + ' taze=' + IntToStr(nFresh)
        + ' | ' + rep);

      { sonraki BASARILI commit eski (basarisiz) degisikligi TASIMAMALI }
      A.Sq.Exec('INSERT INTO t (id,v,s) VALUES (21,21,''s21'')');
      F := TSession.Create(ADb, True);
      try
        Chk('afterapply_sonraki_commit_tasimaz', F.Keys = '11,21',
          'taze=[' + F.Keys + '] beklenen=[11,21]');
      finally
        F.Free;
      end;
    end;
  finally
    A.Free;
    B.Free;
  end;
end;

{ SKILL11 bolum 6: yazar rezervasyonu / beklemesiz acilis yarisi.
  A acik yazma kumesi tutarken B yazmaya calisir. Beklenen: iki taraf da
  ILERLER (B bekler ya da A bittikten sonra basarir); kalici kilitlenme,
  sinirsiz retry ya da "gercek hata" sinifinda dusme YOK. }
procedure ScenarioReservation(const ADb: string);
var
  A, B: TSession;
  t0: LongWord;
  elapsed, attempts: Integer;
  bOk: Boolean;
  bErr: string;
begin
  MakeBase(ADb);
  A := TSession.Create(ADb, False);
  B := TSession.Create(ADb, False);
  try
    A.Tb.BeginBatch;
    A.Tb.Delete('t', '11');

    { B ayni dosyaya yazmaya calisir: A'nin acik kumesi surerken. }
    bOk := False;
    bErr := '';
    t0 := GetTickCount;
    try
      B.Sq.Exec('UPDATE t SET v = 77 WHERE id = 11');
      bOk := True;
    except
      on E: Exception do
        bErr := E.ClassName + ': ' + E.Message;
    end;
    elapsed := Integer(GetTickCount - t0);
    WriteLn('BILGI rezervasyon: A acik kume surerken B yazdi mi=',
      BoolToStr(bOk, True), ' sure_ms=', elapsed, ' hata=', bErr);
    Flush(Output);

    { A commit eder: rezervasyon birakilir. }
    A.Tb.CommitBatch;

    { B ilerleyebilmeli: sinirli deneme, gercek hata siniflandirilir. }
    attempts := 0;
    bOk := False;
    while (attempts < 200) and (not bOk) do
    begin
      Inc(attempts);
      try
        B.Sq.Exec('UPDATE t SET v = 78 WHERE id = 11');
        bOk := True;
      except
        on E: Exception do
        begin
          bErr := E.Message;
          { Busy/lock disi bir hata gercek hatadir: hemen birak. }
          if Pos('mesgul', bErr) = 0 then Break;
          Sleep(1);
        end;
      end;
    end;
    Chk('rezervasyon_B_ilerledi', bOk,
      'deneme=' + IntToStr(attempts) + ' hata=' + bErr);

    { Son durum: iki oturum da ayni anahtar kumesini gormeli. }
    Chk('rezervasyon_anahtar_kumesi', A.Keys = B.Keys,
      'A=[' + A.Keys + '] B=[' + B.Keys + ']');
    Chk('rezervasyon_gercek_hata_yok',
      (bErr = '') or (Pos('mesgul', bErr) > 0)
      or (Pos('yazar rezervasyonu', bErr) > 0)
      or (Pos('yazar kilidi', bErr) > 0),
      'son hata=' + bErr);
  finally
    A.Free;
    B.Free;
  end;
end;

{ Cakisma: A'nin DELETE'i ile B'nin ayni satiri degistirmesi ardisik
  commit edilir; A'nin commit'i cakisirsa satir KORUNMALI, sessiz
  uygulanmamali. (Ayri oturumlar arasi, rezervasyon yarisi olmadan.) }
procedure ScenarioConflict(const ADb: string);
var
  A, B: TSession;
  nA, nFresh: Integer;
  failed: Boolean;
  ok: Boolean;
begin
  MakeBase(ADb);
  A := TSession.Create(ADb, False);
  B := TSession.Create(ADb, False);
  try
    { B once degistirir (A'nin snapshot'i eskir). }
    B.Sq.Exec('UPDATE t SET v = 77 WHERE id = 11');

    { A eski snapshot ile silmeye calisir. }
    A.Tb.BeginBatch;
    A.Tb.Delete('t', '11');
    failed := False;
    try
      A.Tb.CommitBatch;
    except
      on E: Exception do
        failed := True;
    end;
    WriteLn('BILGI conflict hata=', BoolToStr(failed, True),
      ' problem=', A.Be.GetLastCommitProblem);
    Flush(Output);

    { DURUSTLUK: cakisma yoksa silme basarili olmustur ve satir HER YERDE
      yok olmalidir; cakistiysa satir HER YERDE durmalidir. Ikisi karisamaz. }
    nA := A.Count;
    nFresh := B.Count;
    ok := (A.Keys = B.Keys) and ((nA = 0) or (nA = 1));
    Chk('conflict_tutarli_sonuc', ok,
      'hata=' + BoolToStr(failed, True) + ' A=' + IntToStr(nA)
      + ' B=' + IntToStr(nFresh) + ' A_keys=[' + A.Keys + ']');
    Chk('conflict_sayim_esit', nA = nFresh,
      'A=' + IntToStr(nA) + ' B=' + IntToStr(nFresh));
  finally
    A.Free;
    B.Free;
  end;
end;

procedure LoopScenarios(const ADb: string);
var
  A, B: TSession;
  i, violView, violFresh, violVerify, insOk, delOk: Integer;
  ok: Boolean;
  rep: string;
  phys: Integer;
begin
  MakeBase(ADb);
  A := TSession.Create(ADb, False);
  B := TSession.Create(ADb, False);
  violView := 0;
  violFresh := 0;
  violVerify := 0;
  insOk := 0;
  delOk := 0;
  try
    A.Del(11);
    Chk('dongu_baslangic_bos', A.Count = 0, 'count=' + IntToStr(A.Count));

    for i := 1 to LOOP_N do
    begin
      { 1) iki satiri ayni PK'lar ile ekle (tek satirlik kumede N=1
        enjeksiyonu ATESLENMEZ; bu yuzden her tur iki satir kullanir) }
      A.Sq.Exec('INSERT INTO t (id,v,s) VALUES (11,11,''s11'')');
      A.Sq.Exec('INSERT INTO t (id,v,s) VALUES (12,12,''s12'')');
      if A.HasKey(11) and A.HasKey(12) then Inc(insOk);

      { 2) iki silme + yarim uygulama hatasi }
      A.Tb.BeginBatch;
      A.Tb.Delete('t', '11');
      A.Tb.Delete('t', '12');
      A.Be.DebugSetApplyFaultAfter(1);
      try
        A.Tb.CommitBatch;
      except
        on E: Exception do ;
      end;
      A.Be.DebugSetApplyFaultAfter(0);

      { 3) hemen dogrula: iki satir da geri gelmis olmali, B ile ayni }
      if not (A.HasKey(11) and A.HasKey(12)) then Inc(violView);
      if A.Keys <> B.Keys then Inc(violFresh);

      { 4) gercekten sil }
      A.Tb.BeginBatch;
      A.Tb.Delete('t', '11');
      A.Tb.Delete('t', '12');
      A.Tb.CommitBatch;
      if (not A.HasKey(11)) and (not A.HasKey(12)) then Inc(delOk);

      if (i mod 100) = 0 then
      begin
        ok := VerifyFull(ADb, rep, phys);
        if not ok or ((phys <> A.Count) and (phys <> A.Count + 1)) then
        begin
          Inc(violVerify);
          WriteLn('BILGI dongu verify sapma i=', i, ' fiziksel=', phys,
            ' A=', A.Count, ' | ', rep);
        end;
      end;
    end;
    Chk('dongu_1000_gorunum', violView = 0,
      'oturum gorunum sapmasi=' + IntToStr(violView) + ' / '
      + IntToStr(LOOP_N));
    Chk('dongu_1000_taze', violFresh = 0,
      'taze/oturum anahtar sapmasi=' + IntToStr(violFresh));
    Chk('dongu_1000_verify', violVerify = 0,
      'verify sapmasi=' + IntToStr(violVerify));
    Chk('dongu_1000_insert', insOk = LOOP_N,
      'basarili INSERT=' + IntToStr(insOk));
    Chk('dongu_1000_delete', delOk = LOOP_N,
      'basarili DELETE=' + IntToStr(delOk) + ' (hayalet yok)');
  finally
    A.Free;
    B.Free;
  end;
end;

begin
  GPass := 0;
  GFail := 0;
  GDir := IncludeTrailingPathDelimiter(ExtractFilePath(ParamStr(0)) + 'tmp');

  WriteLn('== abort / rollback');
  ScenarioAbort(DbOf('abort'));

  WriteLn('== yarim uygulama (ApplyBatch hatasi)');
  ScenarioApplyFault(DbOf('applyfault'));

  WriteLn('== uygulandi ama commit edilemedi');
  ScenarioAfterApplyFault(DbOf('afterapply'));

  WriteLn('== gercek cakisma');
  ScenarioConflict(DbOf('conflict'));

  WriteLn('== yazar rezervasyonu canlilik');
  ScenarioReservation(DbOf('reserve'));

  WriteLn('== 1000 dongu deterministik');
  LoopScenarios(DbOf('dongu'));

  WriteLn('SONUC failed_delete_consistency PASS=', GPass, ' FAIL=', GFail);
  Flush(Output);
  Halt(GFail);
end.
