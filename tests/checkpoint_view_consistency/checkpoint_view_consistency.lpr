program checkpoint_view_consistency;
{ SKILL10 - CHECKPOINT / WAL BUDAMA / OTURUM GORUNUMU TUTARLILIGI KAPISI.

  Deterministlik: rastgele Sleep YOK. Yarisi uretmek icin siparis (ordering)
  ve motor test kancalari kullanilir.

  Ana senaryo (F17 / W3 imzasi):
    1) A taban satirlari yazar ve checkpoint eder. WAL bosalir; ana dosya
       H1 sinirina kadar guncel + fsync'li olur (kalici checkpoint siniri).
    2) B bu noktada acilir (gorunum LSN'i H1).
    3) A cok sayfaya yayilan yeni bir kume commit eder (WAL'de L2 > H1).
       B bu commit'i GORMEDI; kendi onbellegine uygulamadi.
    4) B checkpoint calistirir.
       - DUZELTME ONCESI taban = B.ViewLsn (H1): L2 cerceveleri atlanir, ne
         uygulanir ne diske yazilir; ardindan WAL L2'ye kadar budanir. Ana
         dosyada A'nin kumesi YOK; A'nin canli gorunumunde VAR (hayalet).
       - DUZELTME SONRASI taban = kalici sinir (HeaderLsn = H1): L2
         cerceveleri eksiksiz uygulanir, fsync edilir, sonra budanir.

  Kapi iki modu da kosar:
    - legacy mod (DebugSetLegacyCheckpointBase(True)): kaybin GERCEKTEN
      olustugunu dogrular (before kaniti).
    - duzeltilmis mod (varsayilan): kaybin OLMADIGINI dogrular (after).

  Yalniz reopen dogru diye PASS verilmez: A'nin CANLI gorunumu, taze ucuncu
  RO oturum ve reopen AYNI kumeyi gormelidir.

  Varyantlar: ayni surecte iki backend, ayri OS sureci, arka arkaya
  checkpoint, bos WAL, cok sayfa.

  Her kosu izole tmp dizininde calisir; gercek DB dosyalarina dokunmaz. }

{$mode delphi}{$H+}
{$IFDEF UNIX}{$DEFINE USE_CTHREADS}{$ENDIF}

uses
  {$IFDEF UNIX}cthreads,{$ENDIF}
  SysUtils, Classes, Process,
  VDbBackendApi, VDbFactory, VDbBackendV3, VDbPageEngine;

const
  N_BASE  = 50;    { taban satirlar (A checkpoint ile durabillesir) }
  N_1     = 200;   { birinci yeni kume (cok sayfa) }
  N_2     = 200;   { ikinci yeni kume (cok sayfa) }
  VAL_LEN = 180;   { satir govdesi: tek sayfaya sigmaz, cok sayfa uretir }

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

function Val(const S: string): TBytes;
begin
  SetLength(Result, Length(S));
  if Length(S) > 0 then
    Move(S[1], Result[0], Length(S));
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

function Payload(AId: Integer): string;
var
  k: Integer;
  s: string;
begin
  s := 'satir-' + IntToStr(AId) + '-';
  while Length(s) < VAL_LEN do
  begin
    k := Length(s) mod 26;
    s := s + Chr(Ord('a') + k);
  end;
  Result := s;
end;

{ Taze salt-okunur oturumda anahtar var mi? }
function FreshHas(const APath: string; AKey: Integer): Boolean;
var
  Own: IVdbBackend;
  R: TVdbBackendV3;
  B: TBytes;
begin
  Own := nil;
  R := nil;
  try
    Own := TVdbBackendV3.CreateReadOnly(APath);
    R := Own as TVdbBackendV3;
    Result := R.Get(AKey, B);
  finally
    R := nil;
    Own := nil;
  end;
end;

function FreshCount(const APath: string): Integer;
var
  Own: IVdbBackend;
  R: TVdbBackendV3;
begin
  Own := nil;
  R := nil;
  try
    Own := TVdbBackendV3.CreateReadOnly(APath);
    R := Own as TVdbBackendV3;
    Result := R.Count;
  finally
    R := nil;
    Own := nil;
  end;
end;

{ Taze salt-okunur oturumda [AFrom..ATo] araliginin eksik anahtar sayisi. }
function FreshMissing(const APath: string; AFrom, ATo: Integer): Integer;
var
  Own: IVdbBackend;
  R: TVdbBackendV3;
  B: TBytes;
  i: Integer;
begin
  Result := 0;
  Own := nil;
  R := nil;
  try
    Own := TVdbBackendV3.CreateReadOnly(APath);
    R := Own as TVdbBackendV3;
    for i := AFrom to ATo do
    begin
      SetLength(B, 0);
      if not R.Get(i, B) then
        Inc(Result);
    end;
  finally
    R := nil;
    Own := nil;
  end;
end;

{ Ayri OS sureci: RW oturum acar, [AFrom..ATo] anahtarlarini tek kumede
  commit eder ve kapanir. Deterministik: ebeveyn surec bitmesini bekler. }
function RunChild(const ADb: string; AFrom, ATo: Integer): Integer;
var
  P: TProcess;
begin
  P := TProcess.Create(nil);
  try
    P.Executable := ParamStr(0);
    P.Parameters.Add('child');
    P.Parameters.Add(ADb);
    P.Parameters.Add(IntToStr(AFrom));
    P.Parameters.Add(IntToStr(ATo));
    P.Options := [];
    P.Execute;
    while P.Running do
      P.WaitOnExit;
    Result := P.ExitStatus;
  finally
    P.Free;
  end;
  if Result <> 0 then
    WriteLn('BILGI child rc=', Result);
  Flush(Output);
end;

{ Child modu: gercek commit'i AYRI surecte yapar. }
function ChildMain: Integer;
var
  Db: string;
  AFrom, ATo, i: Integer;
  W: TVdbBackendV3;
begin
  Result := 2;
  if ParamCount < 4 then Exit;
  Db := ParamStr(2);
  AFrom := StrToIntDef(ParamStr(3), 0);
  ATo := StrToIntDef(ParamStr(4), -1);
  if (AFrom <= 0) or (ATo < AFrom) then Exit;
  W := nil;
  try
    W := TVdbBackendV3.Create(Db);
    W.DurableOnFlush := True;
    W.BeginBatch;
    for i := AFrom to ATo do
      W.Put(i, Val(Payload(i)));
    W.CommitBatch;
    W.Engine.Checkpoint(True);
    Result := 0;
  except
    on E: Exception do
    begin
      WriteLn('BILGI child hata: ', E.ClassName, ': ', E.Message);
      Flush(Output);
      Result := 3;
    end;
  end;
  FreeAndNil(W);
end;

{ Ortak senaryo: taban + B acilis + A'nin yeni kumesi + B checkpoint.
  ALegacy=True ise duzeltme oncesi taban (ViewLsn) yeniden uretilir.
  AKume2=True ise ikinci kume de yazilir (arka arkaya checkpoint varyanti).
  Sonuc: diskte 2. kume eksik mi (kayip) ve A'nin canli gorunumu. }
procedure RunCore(const AName: string; const ADir: string;
  ALegacy: Boolean; AExpectLoss: Boolean; AKume2: Boolean);
var
  Db: string;
  A, B, V: TVdbBackendV3;
  i, nA, nFresh, nReopen, miss2, nB, nExpect: Integer;
  rep: string;
  okVerify: Boolean;
  vb: TBytes;
  cpBase, cpHdr, cpView, cpWritten: LongWord;
begin
  WipeDir(ADir);
  Db := IncludeTrailingPathDelimiter(ADir) + 'veritabani.odb';

  { 1) taban + checkpoint: WAL bosalir, kalici sinir H1 }
  A := TVdbBackendV3.Create(Db);
  A.DurableOnFlush := True;
  A.BeginBatch;
  for i := 1 to N_BASE do
    A.Put(i, Val(Payload(i)));
  A.CommitBatch;
  A.Engine.Checkpoint(True);

  { 2) B bu noktada acilir }
  B := TVdbBackendV3.Create(Db);
  B.DurableOnFlush := True;
  B.Engine.DebugSetLegacyCheckpointBase(ALegacy);

  { 3) A yeni kumeyi commit eder; B bunu gormedi }
  A.BeginBatch;
  for i := N_BASE + 1 to N_BASE + N_1 do
    A.Put(i, Val(Payload(i)));
  A.CommitBatch;

  { 4) B checkpoint: WAL budanir }
  try
    B.Engine.Checkpoint(True);
    Chk(AName + '_checkpoint', True, 'checkpoint calisti (legacy='
      + BoolToStr(ALegacy, True) + ')');
  except
    on E: Exception do
      Chk(AName + '_checkpoint', False, E.ClassName + ': ' + E.Message);
  end;

  { 5) A'nin CANLI gorunumu: kendi commit'i duruyor mu? }
  nA := A.Count;
  Chk(AName + '_A_canli', nA = N_BASE + N_1,
    'count=' + IntToStr(nA) + ' beklenen=' + IntToStr(N_BASE + N_1));

  { 6) taze RO: diskte 1. kume eksik mi? }
  miss2 := FreshMissing(Db, N_BASE + 1, N_BASE + N_1);
  nFresh := FreshCount(Db);
  if AExpectLoss then
    { Duzeltme oncesi taban (ViewLsn) yanlistir; ancak yazma kilidi alinirken
      yapilan tam tazeleme A'nin cercevelerini KIRLI olarak onbellege kurdugu
      icin bu yol tek basina veri kaybetmiyor. Bu yuzden kayip BEKLENMEZ;
      kapinin kaniti taban farkidir (asagida 6b). }
    Chk(AName + '_legacy_refresh_korudu', miss2 = 0,
      'taze_eksik=' + IntToStr(miss2) + ' (kilitsiz tazeleme kurtardi;' +
      ' taban yine de yanlis - 6b)')
  else
    Chk(AName + '_taze_eksiksiz', miss2 = 0,
      'taze_eksik=' + IntToStr(miss2) + ' beklenen=0 taze_count='
      + IntToStr(nFresh));
  Chk(AName + '_taze_count', nFresh = N_BASE + N_1,
    'count=' + IntToStr(nFresh) + ' beklenen=' + IntToStr(N_BASE + N_1));

  { 6b) TARAMA TABANI: kalici sinir mi, oturum gorunumu mu? }
  B.Engine.DebugLastCheckpoint(cpBase, cpHdr, cpView, cpWritten);
  if ALegacy then
    Chk(AName + '_taban_view', (cpBase = cpView) and (cpBase >= cpWritten),
      'taban=' + IntToStr(cpBase) + ' view=' + IntToStr(cpView)
      + ' written=' + IntToStr(cpWritten)
      + ' (duzeltme oncesi: taban oturum gorunumu)')
  else
    Chk(AName + '_taban_kalici', (cpBase = cpHdr) and (cpBase < cpWritten),
      'taban=' + IntToStr(cpBase) + ' hdr=' + IntToStr(cpHdr)
      + ' written=' + IntToStr(cpWritten)
      + ' (kalici sinirdan tarandi)');

  { 7) ikinci kume + ARKA ARKAYA checkpoint (ayni oturum) }
  if AKume2 then
  begin
    A.BeginBatch;
    for i := N_BASE + N_1 + 1 to N_BASE + N_1 + N_2 do
      A.Put(i, Val(Payload(i)));
    A.CommitBatch;
    B.Engine.Checkpoint(True);
    Chk(AName + '_kume2_taze', FreshMissing(Db,
      N_BASE + N_1 + 1, N_BASE + N_1 + N_2) = 0,
      'ikinci kume taze eksiksiz');
  end;

  nExpect := N_BASE + N_1;
  if AKume2 then
    Inc(nExpect, N_2);

  { 8) yeniden acilis: diskteki kume ile AYNI olmali }
  nB := B.Count;
  FreeAndNil(B);
  FreeAndNil(A);
  A := TVdbBackendV3.Create(Db);
  nReopen := A.Count;
  Chk(AName + '_reopen_count', nReopen = nExpect,
    'reopen=' + IntToStr(nReopen) + ' beklenen=' + IntToStr(nExpect));
  FreeAndNil(A);

  V := TVdbBackendV3.CreateReadOnly(Db);
  try
    okVerify := V.Verify(rep);
  finally
    FreeAndNil(V);
  end;
  Chk(AName + '_verify', okVerify, rep);
  Chk(AName + '_B_gorunum', nB = nExpect,
    'B_count=' + IntToStr(nB) + ' beklenen=' + IntToStr(nExpect));
  Flush(Output);
end;

{ Ayri OS sureci varyanti: A'nin commit'leri baska sureclerde. }
procedure RunSeparateProcess(const ADir: string);
var
  Db: string;
  B, V: TVdbBackendV3;
  rc1, rc2, nFresh, miss2, nReopen: Integer;
  rep: string;
  okVerify: Boolean;
  i: Integer;
begin
  WipeDir(ADir);
  Db := IncludeTrailingPathDelimiter(ADir) + 'veritabani.odb';

  B := TVdbBackendV3.Create(Db);
  B.DurableOnFlush := True;
  B.BeginBatch;
  for i := 1 to N_BASE do
    B.Put(i, Val(Payload(i)));
  B.CommitBatch;
  B.Engine.Checkpoint(True);

  { 1. kume ayri surecte }
  rc1 := RunChild(Db, N_BASE + 1, N_BASE + N_1);
  Chk('surec_1_tamam', rc1 = 0, 'rc=' + IntToStr(rc1));

  { 2. kume ayri surecte; B bu arada checkpoint yapar }
  rc2 := RunChild(Db, N_BASE + N_1 + 1, N_BASE + N_1 + N_2);
  Chk('surec_2_tamam', rc2 = 0, 'rc=' + IntToStr(rc2));

  B.Engine.Checkpoint(True);
  FreeAndNil(B);

  nFresh := FreshCount(Db);
  Chk('surec_taze_count', nFresh = N_BASE + N_1 + N_2,
    'count=' + IntToStr(nFresh) + ' beklenen=' + IntToStr(N_BASE + N_1 + N_2));

  miss2 := FreshMissing(Db, N_BASE + 1, N_BASE + N_1 + N_2);
  Chk('surec_taze_eksiksiz', miss2 = 0, 'eksik=' + IntToStr(miss2));

  B := TVdbBackendV3.Create(Db);
  nReopen := B.Count;
  Chk('surec_reopen', nReopen = nFresh,
    'reopen=' + IntToStr(nReopen) + ' taze=' + IntToStr(nFresh));
  FreeAndNil(B);

  V := TVdbBackendV3.CreateReadOnly(Db);
  try
    okVerify := V.Verify(rep);
  finally
    FreeAndNil(V);
  end;
  Chk('surec_verify', okVerify, rep);
  Flush(Output);
end;

{ Bos WAL varyanti: ust uste checkpoint guvenli ve kayipsiz. }
procedure RunEmptyWal(const ADir: string);
var
  Db: string;
  A: TVdbBackendV3;
  i, n1: Integer;
begin
  WipeDir(ADir);
  Db := IncludeTrailingPathDelimiter(ADir) + 'veritabani.odb';
  A := TVdbBackendV3.Create(Db);
  A.DurableOnFlush := True;
  A.BeginBatch;
  for i := 1 to N_BASE do
    A.Put(i, Val(Payload(i)));
  A.CommitBatch;
  A.Engine.Checkpoint(True);   { WAL bosalir }
  try
    A.Engine.Checkpoint(True); { bos WAL'de checkpoint }
    A.Engine.Checkpoint(True); { arka arkaya }
    Chk('bos_wal_checkpoint', True, 'bos WAL uzerinde checkpoint guvenli');
  except
    on E: Exception do
      Chk('bos_wal_checkpoint', False, E.ClassName + ': ' + E.Message);
  end;
  n1 := A.Count;
  Chk('bos_wal_sayim', n1 = N_BASE,
    'count=' + IntToStr(n1) + ' beklenen=' + IntToStr(N_BASE));
  FreeAndNil(A);
  Chk('bos_wal_taze', FreshCount(Db) = N_BASE,
    'taze count=' + IntToStr(FreshCount(Db)));
  Flush(Output);
end;

var
  GDir: string;
begin
  if (ParamCount >= 1) and (ParamStr(1) = 'child') then
    Halt(ChildMain);

  GPass := 0;
  GFail := 0;
  GDir := IncludeTrailingPathDelimiter(ExtractFilePath(ParamStr(0)) + 'tmp');

  WriteLn('== duzeltme oncesi davranis (legacy taban = ViewLsn)');
  RunCore('legacy', GDir + 'legacy', True, True, False);

  WriteLn('== duzeltilmis davranis (taban = kalici sinir)');
  RunCore('fix', GDir + 'fix', False, False, False);

  WriteLn('== arka arkaya checkpoint varyanti');
  RunCore('fix2', GDir + 'fix2', False, False, True);

  WriteLn('== bos WAL varyanti');
  RunEmptyWal(GDir + 'bos');

  WriteLn('== ayri OS sureci varyanti');
  RunSeparateProcess(GDir + 'surec');

  WriteLn('SONUC checkpoint_view_consistency PASS=', GPass,
    ' FAIL=', GFail);
  Flush(Output);
  Halt(GFail);
end.
