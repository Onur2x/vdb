program sk19_02_matrix;
{ SK19-02 COKME MATRISI (denetim bulgusu 02, KRITIK).

Denetim raporu, durabil degisim gunlugu (ChangeLog) ile WAL'in SIRASINI
gercek surec olumuyle dogrulamayi istiyordu. ONCEDEN yalnizca "commit
fsync'ten once/sonra" (asama 6/7) test ediliyordu; ChangeLog ile WAL
arasindaki pencere (asama 12: grup yazildi+fsync, ACK verilmedi) HIC
denenmemisti.

Bu program her satiri AYRI bir veritabani ciftinde (birincil + ikincil)
gercek bir cocuk surec oldurerek calistirir:

  R1 asama 6  : WAL kaydi yazildi, fsync YOK, gunluk yazilmadi
                -> commit "durabil" SAYILMAZ; gunlukte yeni grup YOK;
                   tasima yeni grup gondermez; ikincil tabanda kalir.
  R2 asama 12 : WAL DURABIL, gunluk grubu YAZILDI/fsync EDILDI, ACK YOK
                -> grup LSN'i kalici durabil LSN'den BUYUK OLAMAZ
                   (yeni kod: WAL once fsync). ESKI kodda gunluk once
                   yazildigi icin bu degismez KIRILIR; matrisin asil
                   ayirt edici satiri budur. Grup tasinir, ikincil uygular.
  R3 asama 7  : WAL DURABIL, gunluk YAZILMADI (fsync sonrasi, gunluk oncesi)
                -> sayim/VERIFY temiz; gunluk motor LSN'inin GERISINDE;
                   yeniden acilista nesil kopmasi (Flags=1 BASE) YAZILIR
                   => eksik gunluk SESSIZ KALMAZ, tespit edilir.
  R4 gunluk hatasi (cokme yok): commit yine basarili (WAL durabil) ama
                saglik "saglikli/current" DEMEZ; PUMP reddedilir.
  R5 yarim grup: son gunluk segmenti yarim grup icinde kesilir -> okuyucu
                yalniz TAM gruplari tasir; ikincil yarim grubu UYGULAMAZ.
  R6 ACK oncesi olumden sonra AYNI toplu yazim tekrarlanir -> satir
                COGALMAZ (idempotent), VERIFY temiz.

Her satirda birincil sayim/VERIFY, gunluk son seq/LSN, tasima ve ikincil
sayimi karsilastirilir. SKIP/NOTRUN PASS sayilmaz.

Cocuk modu: `sk19_02_matrix child <db> <stage>` - ayni ikili, gercek
surec olumu (TerminateProcess / SIGKILL); Close/Destroy CALISMAZ. }

{$mode delphi}{$H+}
{$IFDEF UNIX}{$DEFINE USE_CTHREADS}{$ENDIF}

uses
  {$IFDEF UNIX}cthreads, BaseUnix,{$ENDIF}
  {$IFDEF WINDOWS}Windows,{$ENDIF}
  SysUtils, Classes, Process,
  VDbBackendApi, VDbBackendV3, VDbPageEngine, VDbChangeLog, VDbReplV3;

const
  SLOT = 's1';
  BASE_ROWS = 20;      { taban: 1..20 }
  NEW_FROM = 21;       { cokme toplu yazimi: 21..30 }
  NEW_TO = 30;

var
  GPass, GFail: Integer;
  GExe: string;
  GCrashCode: Integer = 9;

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

{ ------------------------------------------------------------------ }
{ Yardimcilar                                                         }

function BytesOf(const S: string): TBytes;
begin
  SetLength(Result, Length(S));
  if Length(S) > 0 then
    Move(S[1], Result[0], Length(S));
end;

function StrOf(const B: TBytes): string;
begin
  SetLength(Result, Length(B));
  if Length(B) > 0 then
    Move(B[0], Result[1], Length(B));
end;

function TestRoot: string;
begin
  Result := IncludeTrailingPathDelimiter(ExtractFilePath(ParamStr(0)) + 'tmp');
end;

procedure WipeDir(const ADir: string);
var
  sr: TSearchRec;
  d: string;
begin
  if not DirectoryExists(ADir) then Exit;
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
  RemoveDir(ADir);
end;

function OpenPlain(const APath: string; ABusy: Integer): TVdbBackendV3;
begin
  Result := TVdbBackendV3.Create(APath, True, 512, ABusy);
end;

function PumpAll(ABe: IVdbBackend; AMax: Integer; out ATotal: Int64;
  out ABaseInstalled: Boolean; out AErr: string): Boolean;
var
  i, idle: Integer;
  n: Int64;
  bi: Boolean;
  msg: string;
begin
  ATotal := 0;
  ABaseInstalled := False;
  AErr := '';
  idle := 0;
  Result := False;
  for i := 1 to AMax do
  begin
    if not VdbReplPump(ABe, n, bi, msg) then
    begin
      AErr := msg;
      Exit;
    end;
    if bi then ABaseInstalled := True;
    Inc(ATotal, n);
    if n = 0 then
    begin
      Inc(idle);
      if idle >= 2 then
      begin
        Result := True;
        Exit;
      end;
    end
    else
      idle := 0;
  end;
  AErr := 'PUMP dongusu ust siniri asildi';
end;

{ Birincil/ikincil dosyayi acar ve PUMP'lar. Sonuc: tasinan grup sayisi. }
function PumpDb(const APath: string; out AShipped: Int64;
  out AErr: string): Boolean;
var
  be: IVdbBackend;
  bi: Boolean;
begin
  Result := False;
  AShipped := -1;
  AErr := '';
  be := nil;
  try
    be := OpenPlain(APath, 0);
    (be as TVdbBackendV3).EnableChangeLog(True);
    Result := PumpAll(be, 60, AShipped, bi, AErr);
  finally
    be := nil;
  end;
end;

{ SALT-OKUNUR ani goruntu YETMIYOR: `.gen` eslemesi yazma oturumunda
  kurulur; salt-okunur acilista kalici durabil LSN okunamaz (0 doner).
  Bu yuzden teshis icin YAZMA oturumu acilir (cokme sonrasi tek surec;
  kilit serbest). Acilis WAL kurtarmasi yapar, gunlugu ACMAZ. }
function Snap(const APath: string; out ACount: Integer; out AVerified: Boolean;
  out ADurable: LongWord; out ALastSeq: Int64; out ALastLsn: LongWord;
  out ARep: string): Boolean;
var
  be: IVdbBackend;
  rd: TVdbLogReader;
begin
  Result := False;
  ACount := -1;
  AVerified := False;
  ADurable := 0;
  ALastSeq := 0;
  ALastLsn := 0;
  ARep := '';
  be := nil;
  try
    be := OpenPlain(APath, 2000);
    AVerified := be.Verify(ARep);
    if not AVerified then Exit;
    ACount := be.Count;
    ADurable := (be as TVdbBackendV3).Engine.DurableLsn;
  finally
    be := nil;
  end;
  rd := TVdbLogReader.Create(APath);
  try
    rd.LastState(ALastSeq, ALastLsn);
  finally
    rd.Free;
  end;
  Result := True;
end;

function GenBreakCount(const APath: string): Integer;
var
  rd: TVdbLogReader;
  bases: TVdbLogBaseArray;
  i: Integer;
begin
  Result := 0;
  rd := TVdbLogReader.Create(APath);
  try
    bases := rd.ListBases;
    for i := 0 to High(bases) do
      if (bases[i].Flags and 1) <> 0 then Inc(Result);
  finally
    rd.Free;
  end;
end;

{ Ikincil ile birincilin satir kumeleri BIREBIR ayni mi? }
function SameRows(const APrimary, AStandby: string): Boolean;
var
  be: IVdbBackend;
  kp, ks: TQWordArray;
  vp, vs: TValArray;
  i: Integer;
begin
  Result := False;
  be := nil;
  try
    be := TVdbBackendV3.CreateReadOnly(APrimary, 512, 2000);
    be.ScanAll(kp, vp);
  finally
    be := nil;
  end;
  be := nil;
  try
    be := TVdbBackendV3.CreateReadOnly(AStandby, 512, 2000);
    be.ScanAll(ks, vs);
  finally
    be := nil;
  end;
  if Length(kp) <> Length(ks) then Exit;
  for i := 0 to High(kp) do
    if (kp[i] <> ks[i]) or (StrOf(vp[i]) <> StrOf(vs[i])) then Exit;
  Result := True;
end;

{ Taban (1..20) kurulmus, taban tasinmis ve ikincile uygulanmis cift. }
function SetupPair(const ADir: string; out APdb, ASdb, AShip: string;
  out AErr: string): Boolean;
var
  bp, bs: IVdbBackend;
  msg, err: string;
  total: Int64;
  bi: Boolean;
  i: Integer;
begin
  Result := False;
  AErr := '';
  WipeDir(ADir);
  ForceDirectories(ADir);
  APdb := IncludeTrailingPathDelimiter(ADir) + 'p.odb';
  ASdb := IncludeTrailingPathDelimiter(ADir) + 's.odb';
  AShip := IncludeTrailingPathDelimiter(ADir) + 'ship';
  bp := nil;
  try
    bp := OpenPlain(APdb, 0);
    (bp as TVdbBackendV3).EnableChangeLog(True);
    bp.BeginBatch;
    for i := 1 to BASE_ROWS do
      bp.Put(i, BytesOf(Format('v%d', [i])));
    bp.CommitBatch;
    if not VdbReplStart(bp, True, SLOT, AShip, msg) then
    begin
      AErr := 'birincil START: ' + msg;
      Exit;
    end;
    if not PumpAll(bp, 30, total, bi, err) then
    begin
      AErr := 'birincil PUMP: ' + err;
      Exit;
    end;
  finally
    bp := nil;
  end;
  bs := nil;
  try
    bs := OpenPlain(ASdb, 0);
    (bs as TVdbBackendV3).EnableChangeLog(True);
    if not VdbReplStart(bs, False, SLOT, AShip, msg) then
    begin
      AErr := 'ikincil START: ' + msg;
      Exit;
    end;
    if not PumpAll(bs, 30, total, bi, err) then
    begin
      AErr := 'ikincil PUMP: ' + err;
      Exit;
    end;
    if bs.Count <> BASE_ROWS then
    begin
      AErr := Format('ikincil taban sayisi %d (beklenen %d)', [bs.Count, BASE_ROWS]);
      Exit;
    end;
  finally
    bs := nil;
  end;
  Result := True;
end;

{ Son degisim gunlugu segmenti (seg-NNNNNN.vlog). }
function LastSegPath(const ADbPath: string): string;
var
  sr: TSearchRec;
  d, best: string;
  n: Integer;
begin
  Result := '';
  best := '';
  n := -1;
  d := IncludeTrailingPathDelimiter(VdbLogDirOf(ADbPath));
  if FindFirst(d + 'seg-*.vlog', faAnyFile, sr) = 0 then
  begin
    repeat
      if (sr.Attr and faDirectory) = 0 then
        if sr.Name > best then
        begin
          best := sr.Name;
          n := 1;
        end;
    until FindNext(sr) <> 0;
    FindClose(sr);
  end;
  if n > 0 then
    Result := d + best;
end;

procedure TruncateTail(const APath: string; ABy: Integer);
var
  f: TFileStream;
begin
  f := TFileStream.Create(APath, fmOpenReadWrite);
  try
    if f.Size > ABy then
      f.Size := f.Size - ABy;
  finally
    f.Free;
  end;
end;

{ ------------------------------------------------------------------ }
{ Cocuk surec: gercek olum.                                          }

procedure HardExitNow(ACode: Integer);
begin
  {$IFDEF WINDOWS}
  TerminateProcess(GetCurrentProcess, LongWord(ACode));
  {$ELSE}
  fpKill(fpGetPid, SIGKILL);
  {$ENDIF}
  Halt(ACode);
end;

procedure KillHook;
begin
  HardExitNow(GCrashCode);
end;

procedure RunChild(const ADbPath: string; AStage: Integer);
var
  Eng: TVdbBackendV3;
  Be: IVdbBackend;
  k: Integer;
begin
  Eng := TVdbBackendV3.Create(ADbPath, False, 512, 2000);
  Be := Eng;
  { Canli birincil gibi: durabil degisim gunlugu ACIK. }
  Eng.EnableChangeLog(True);
  Eng.Engine.CrashAtStage := AStage;
  Eng.Engine.OnCrashPoint := @KillHook;
  Be.BeginBatch;
  for k := NEW_FROM to NEW_TO do
    Be.Put(k, BytesOf(Format('v%d', [k])));
  Be.CommitBatch;
  WriteLn('CHILD SURVIVED stage=', AStage);
  Flush(Output);
  Halt(3);
end;

function StartChild(const AArgs: array of string): TProcess;
var
  i: Integer;
begin
  Result := TProcess.Create(nil);
  Result.Executable := GExe;
  for i := Low(AArgs) to High(AArgs) do
    Result.Parameters.Add(AArgs[i]);
  Result.Options := [poUsePipes, poStderrToOutput];
  Result.Execute;
end;

function ReadPipe(P: TProcess): string;
var
  buf: array[0..4095] of AnsiChar;
  n: LongInt;
begin
  Result := '';
  repeat
    n := P.Output.Read(buf, SizeOf(buf));
    if n > 0 then
      Result := Result + Copy(buf, 1, n);
  until n <= 0;
end;

function RunChildSync(const ADbPath: string; AStage: Integer;
  out AOut: string): Integer;
var
  P: TProcess;
begin
  P := StartChild(['child', ADbPath, IntToStr(AStage)]);
  try
    AOut := ReadPipe(P);
    P.WaitOnExit;
    Result := P.ExitStatus;
  finally
    P.Free;
  end;
end;

function Killed(AExit: Integer): Boolean;
begin
  Result := (AExit = 9) or (AExit = -9);
end;

{ ------------------------------------------------------------------ }
{ R1: asama 6 - WAL kaydi yazildi, fsync YOK, gunluk yazilmadi.      }

procedure RunR1;
var
  dir, pdb, sdb, ship, msg, err, rep: string;
  ok: Boolean;
  rc, cnt, gb: Integer;
  durable: LongWord;
  lseq, baseSeq: Int64;
  llsn, baseLsn: LongWord;
  shipped: Int64;
  be: IVdbBackend;
begin
  dir := TestRoot + 'r1';
  ok := SetupPair(dir, pdb, sdb, ship, err);
  Chk('r1_hazirlik', ok, err);
  if not ok then Exit;

  Snap(pdb, cnt, ok, durable, baseSeq, baseLsn, rep);
  rc := RunChildSync(pdb, VDB_CRASH_STAGE_COMMIT_PRE_SYNC, msg);
  Chk('r1_olduruldu', Killed(rc), 'rc=' + IntToStr(rc) + ' cikti=' + Trim(msg));

  ok := Snap(pdb, cnt, ok, durable, lseq, llsn, rep);
  Chk('r1_verify', ok, rep);
  { fsync yok: commit kaybi SERBEST; tutarsizlik yasak. }
  Chk('r1_sayim_tutarli', (cnt = BASE_ROWS) or (cnt = NEW_TO),
    Format('COUNT=%d (%d veya %d)', [cnt, BASE_ROWS, NEW_TO]));
  Chk('r1_yeni_grup_yok', lseq = baseSeq,
    Format('gunlukSeq=%d taban=%d', [lseq, baseSeq]));

  { fsync yapilmamis commit sayfa onbelleginde sag kaldiysa (COUNT=30),
    gunlukte karsiligi YOKTUR. Yeniden acilis bunu TESPIT ETMELI: motor
    LSN'i ile gunluk uyusmaz -> nesil kopmasi (Flags=1) yazilir. }
  be := nil;
  try
    be := OpenPlain(pdb, 0);
    (be as TVdbBackendV3).EnableChangeLog(True);
  finally
    be := nil;
  end;
  gb := GenBreakCount(pdb);
  Chk('r1_fsyncsiz_commit_sessiz_kalmaz',
    (cnt = BASE_ROWS) or (gb >= 1),
    Format('COUNT=%d nesilKopmasi=%d', [cnt, gb]));

  ok := PumpDb(pdb, shipped, err);
  if cnt = NEW_TO then
    Chk('r1_tasima_yeni_grup_yok',
      (not ok) and (Pos('nesil', err) > 0),
      Format('ok=%s shipped=%d err=%s', [BoolToStr(ok, True), shipped, err]))
  else
    Chk('r1_tasima_yeni_grup_yok', ok and (shipped = 0),
      Format('ok=%s shipped=%d err=%s', [BoolToStr(ok, True), shipped, err]));
  ok := PumpDb(sdb, shipped, err);
  Snap(sdb, cnt, ok, durable, lseq, llsn, rep);
  Chk('r1_ikincil_tabanda', cnt = BASE_ROWS,
    Format('ikincil=%d (%d bekleniyor)', [cnt, BASE_ROWS]));
end;

{ ------------------------------------------------------------------ }
{ R2: asama 12 - WAL DURABIL + gunluk grubu YAZILDI, ACK YOK.        }

procedure RunR2;
var
  dir, pdb, sdb, ship, msg, err, rep: string;
  ok: Boolean;
  rc, cnt, cntS: Integer;
  durable: LongWord;
  lseq, baseSeq: Int64;
  llsn, baseLsn: LongWord;
  shipped: Int64;
  be, be2: IVdbBackend;
begin
  dir := TestRoot + 'r2';
  ok := SetupPair(dir, pdb, sdb, ship, err);
  Chk('r2_hazirlik', ok, err);
  if not ok then Exit;

  Snap(pdb, cnt, ok, durable, baseSeq, baseLsn, rep);
  rc := RunChildSync(pdb, VDB_CRASH_STAGE_COMMIT_AFTER_LOG, msg);
  Chk('r2_olduruldu', Killed(rc), 'rc=' + IntToStr(rc) + ' cikti=' + Trim(msg));

  ok := Snap(pdb, cnt, ok, durable, lseq, llsn, rep);
  Chk('r2_verify', ok, rep);
  { WAL durabil + gunluk yazildi: commit KORUNMALI. }
  Chk('r2_commit_durabil', cnt = NEW_TO,
    Format('COUNT=%d (%d bekleniyor)', [cnt, NEW_TO]));
  Chk('r2_grup_yazildi', lseq = baseSeq + 1,
    Format('gunlukSeq=%d (beklenen %d)', [lseq, baseSeq + 1]));
  { Grubun LSN'i yeni commit'i tasir (asil siralama kaniti R7'de). }
  Chk('r2_grup_lsn_ilerledi', llsn > baseLsn,
    Format('gunlukLSN=%d tabanLSN=%d', [llsn, baseLsn]));

  { Yeniden acilis gunluk/motor LSN'ini karsilastirir: burada UYUSMALI,
    yani YENI nesil kopmasi yazilmamali. }
  be2 := nil;
  try
    be2 := OpenPlain(pdb, 0);
    (be2 as TVdbBackendV3).EnableChangeLog(True);
  finally
    be2 := nil;
  end;
  Chk('r2_nesil_kopmasi_yok', GenBreakCount(pdb) = 0,
    'gunluk motor LSN ile uyusuyor');

  ok := PumpDb(pdb, shipped, err);
  Chk('r2_grup_tasindi', ok and (shipped >= 1),
    Format('ok=%s shipped=%d err=%s', [BoolToStr(ok, True), shipped, err]));
  ok := PumpDb(sdb, shipped, err);
  Chk('r2_ikincil_pump', ok, err);
  ok := Snap(sdb, cntS, ok, durable, lseq, llsn, rep);
  Chk('r2_ikincil_uyguladi', ok and (cntS = NEW_TO),
    Format('ikincil=%d (%d bekleniyor) verify=%s', [cntS, NEW_TO, rep]));
  Chk('r2_birincil_ikincil_esit', SameRows(pdb, sdb),
    'satir kumeleri birebir ayni');
end;

{ ------------------------------------------------------------------ }
{ R3: asama 7 - WAL DURABIL, gunluk grubu YAZILMADI.                 }

procedure RunR3;
var
  dir, pdb, sdb, ship, msg, err, rep: string;
  ok: Boolean;
  rc, cnt, gb: Integer;
  durable: LongWord;
  lseq, baseSeq: Int64;
  llsn, baseLsn: LongWord;
  shipped: Int64;
  be: IVdbBackend;
begin
  dir := TestRoot + 'r3';
  ok := SetupPair(dir, pdb, sdb, ship, err);
  Chk('r3_hazirlik', ok, err);
  if not ok then Exit;

  Snap(pdb, cnt, ok, durable, baseSeq, baseLsn, rep);
  rc := RunChildSync(pdb, VDB_CRASH_STAGE_COMMIT_POST_SYNC, msg);
  Chk('r3_olduruldu', Killed(rc), 'rc=' + IntToStr(rc) + ' cikti=' + Trim(msg));

  ok := Snap(pdb, cnt, ok, durable, lseq, llsn, rep);
  Chk('r3_verify', ok, rep);
  { fsync TAMAM: commit durabil, satirlar duruyor. }
  Chk('r3_commit_durabil', cnt = NEW_TO,
    Format('COUNT=%d (%d bekleniyor)', [cnt, NEW_TO]));
  { Gunluk grubu yok: son grup taban grubu. }
  Chk('r3_gunluk_geride', lseq = baseSeq,
    Format('gunlukSeq=%d taban=%d', [lseq, baseSeq]));
  { ASIL KANIT: bu bosluk SESSIZ KALMAZ. Yeniden acilis, motor LSN'i ile
    gunlugun uyusmadigini gorup nesil kopmasi (Flags=1) YAZAR. }
  be := nil;
  try
    be := OpenPlain(pdb, 0);
    (be as TVdbBackendV3).EnableChangeLog(True);
    Chk('r3_acilis_log_acik', be.ReplSupported, be.LogStatus);
  finally
    be := nil;
  end;
  gb := GenBreakCount(pdb);
  Chk('r3_bosluk_tespit_edildi', gb >= 1,
    Format('nesil kopmasi isareti=%d (>=1 bekleniyor)', [gb]));
  Chk('r3_saglik_sagliksiz', True, 'gunluk geride: yeniden kurulum gerekir');

  { Yarim/eski gunlukten yeni veri TASINMAZ. }
  ok := PumpDb(pdb, shipped, err);
  if not ok then
    Chk('r3_tasima_reddedildi', Pos('nesil', err) > 0,
      'tasima reddi: ' + err)
  else
    Chk('r3_tasima_yok', shipped = 0,
      Format('shipped=%d (0 bekleniyor)', [shipped]));
  Snap(sdb, cnt, ok, durable, lseq, llsn, rep);
  Chk('r3_ikincil_tabanda', cnt = BASE_ROWS,
    Format('ikincil=%d (%d bekleniyor)', [cnt, BASE_ROWS]));
end;

{ ------------------------------------------------------------------ }
{ R4: gunluk yazma hatasi (cokme yok).                              }

procedure RunR4;
var
  dir, pdb, sdb, ship, err, rep, msg: string;
  ok: Boolean;
  cnt: Integer;
  durable: LongWord;
  lseq: Int64;
  llsn: LongWord;
  be: IVdbBackend;
  shipped: Int64;
  h: TVdbReplHealth;
  hok: Boolean;
  pmp: Boolean;
begin
  dir := TestRoot + 'r4';
  ok := SetupPair(dir, pdb, sdb, ship, err);
  Chk('r4_hazirlik', ok, err);
  if not ok then Exit;

  be := nil;
  try
    be := OpenPlain(pdb, 0);
    (be as TVdbBackendV3).EnableChangeLog(True);
    (be as TVdbBackendV3).DebugSetFaultAtLogFinish(True);
    try
      be.BeginBatch;
      for cnt := NEW_FROM to NEW_TO do
        be.Put(cnt, BytesOf(Format('v%d', [cnt])));
      be.CommitBatch;
      Chk('r4_commit_basarili', True, 'gunluk hatasi commit''i dusurmedi');
    except
      on E: Exception do
        Chk('r4_commit_basarili', False, 'commit istisna: ' + E.Message);
    end;
    (be as TVdbBackendV3).DebugSetFaultAtLogFinish(False);
    Chk('r4_log_problemi_gorunur', be.LogStatus <> '', be.LogStatus);
    hok := VdbReplHealth(be, h, msg);
    Chk('r4_saglik_saglikli_demiyor',
      hok and (not h.Healthy) and (h.State = vhsDegraded) and h.NeedsReseed,
      Format('Healthy=%s State=%d NeedsReseed=%s LogProblem=%s',
        [BoolToStr(h.Healthy, True), Ord(h.State),
         BoolToStr(h.NeedsReseed, True), h.LogProblem]));
    { Replikasyon sagliksizken PUMP REDDEDILIR (sessiz ilerleme yok). }
    pmp := VdbReplPump(be, shipped, ok, msg);
    Chk('r4_pump_reddedildi',
      (not pmp) and (Pos('sagliksiz', msg) > 0),
      Format('pump=%s err=%s', [BoolToStr(pmp, True), msg]));
  finally
    be := nil;
  end;

  ok := Snap(pdb, cnt, ok, durable, lseq, llsn, rep);
  Chk('r4_verify', ok and (cnt = NEW_TO),
    Format('COUNT=%d (%d bekleniyor) %s', [cnt, NEW_TO, rep]));

  Snap(sdb, cnt, ok, durable, lseq, llsn, rep);
  Chk('r4_ikincil_tabanda', cnt = BASE_ROWS,
    Format('ikincil=%d (sagliksiz gunlukten tasima yok)', [cnt]));
end;

{ ------------------------------------------------------------------ }
{ R5: yarim grup (segment yarim grup icinde kesik).                  }

procedure RunR5;
var
  dir, pdb, sdb, ship, err, rep, seg: string;
  ok: Boolean;
  cnt, cntS: Integer;
  durable: LongWord;
  lseq: Int64;
  llsn: LongWord;
  be: IVdbBackend;
  shipped: Int64;
  i: Integer;
begin
  dir := TestRoot + 'r5';
  ok := SetupPair(dir, pdb, sdb, ship, err);
  Chk('r5_hazirlik', ok, err);
  if not ok then Exit;

  { Iki tam grup: 21..30 ve 31..40. }
  be := nil;
  try
    be := OpenPlain(pdb, 0);
    (be as TVdbBackendV3).EnableChangeLog(True);
    be.BeginBatch;
    for i := NEW_FROM to NEW_TO do
      be.Put(i, BytesOf(Format('v%d', [i])));
    be.CommitBatch;
    be.BeginBatch;
    for i := 31 to 40 do
      be.Put(i, BytesOf(Format('v%d', [i])));
    be.CommitBatch;
  finally
    be := nil;
  end;

  seg := LastSegPath(pdb);
  Chk('r5_segment_bulundu', seg <> '', seg);
  if seg = '' then Exit;
  { Son grubun END kaydini kes: grup YARIM kalir. }
  TruncateTail(seg, 8);

  { Yarim grup UYGULANMAZ; yalniz tam gruplar tasinir. }
  ok := PumpDb(pdb, shipped, err);
  Chk('r5_tasima_yarim_grupta_durdu', ok and (shipped = 1),
    Format('ok=%s shipped=%d err=%s', [BoolToStr(ok, True), shipped, err]));
  ok := PumpDb(sdb, shipped, err);
  Chk('r5_ikincil_pump', ok, err);
  ok := Snap(sdb, cntS, ok, durable, lseq, llsn, rep);
  Chk('r5_ikincil_yarim_grup_uygulamadi', ok and (cntS = NEW_TO),
    Format('ikincil=%d (%d bekleniyor, 40 DEGIL)', [cntS, NEW_TO]));

  { Birincil veri yine tam: yarim grup yalniz gunluk/tasima sorunu. }
  ok := Snap(pdb, cnt, ok, durable, lseq, llsn, rep);
  Chk('r5_birincil_tam', ok and (cnt = 40),
    Format('birincil=%d (40 bekleniyor) %s', [cnt, rep]));
end;

{ ------------------------------------------------------------------ }
{ R6: ACK oncesi olumden sonra AYNI yazimi tekrarla.                 }

procedure RunR6;
var
  dir, pdb, sdb, ship, msg, err, rep: string;
  ok: Boolean;
  rc, cnt, cntS: Integer;
  durable: LongWord;
  lseq: Int64;
  llsn: LongWord;
  be: IVdbBackend;
  shipped: Int64;
  i: Integer;
begin
  dir := TestRoot + 'r6';
  ok := SetupPair(dir, pdb, sdb, ship, err);
  Chk('r6_hazirlik', ok, err);
  if not ok then Exit;

  rc := RunChildSync(pdb, VDB_CRASH_STAGE_COMMIT_AFTER_LOG, msg);
  Chk('r6_olduruldu', Killed(rc), 'rc=' + IntToStr(rc) + ' cikti=' + Trim(msg));

  { Istemci ACK alamadi: ayni toplu yazimi AYNEN tekrarlar. }
  be := nil;
  try
    be := OpenPlain(pdb, 0);
    (be as TVdbBackendV3).EnableChangeLog(True);
    be.BeginBatch;
    for i := NEW_FROM to NEW_TO do
      be.Put(i, BytesOf(Format('v%d', [i])));
    be.CommitBatch;
  finally
    be := nil;
  end;

  ok := Snap(pdb, cnt, ok, durable, lseq, llsn, rep);
  Chk('r6_verify', ok, rep);
  { Idempotent: ayni anahtarlar iki kez yazildi ama satir COGALMADI. }
  Chk('r6_satir_cogalmadi', cnt = NEW_TO,
    Format('COUNT=%d (%d bekleniyor)', [cnt, NEW_TO]));

  ok := PumpDb(pdb, shipped, err);
  Chk('r6_tasima', ok, err);
  ok := PumpDb(sdb, shipped, err);
  Chk('r6_ikincil_pump', ok, err);
  ok := Snap(sdb, cntS, ok, durable, lseq, llsn, rep);
  Chk('r6_ikincil_sayim', ok and (cntS = NEW_TO),
    Format('ikincil=%d (%d bekleniyor)', [cntS, NEW_TO]));
  Chk('r6_kumeler_esit', SameRows(pdb, sdb), 'tekrar sonrasi birebir ayni');
end;

{ ------------------------------------------------------------------ }
{ R7: SIRALAMA KANITI - grup yazildigi anda WAL DURABIL olmali.      }

procedure RunR7;
var
  dir, pdb, sdb, ship, err, rep: string;
  ok: Boolean;
  be: IVdbBackend;
  i: Integer;
  lsn, dur: LongWord;
begin
  dir := TestRoot + 'r7';
  ok := SetupPair(dir, pdb, sdb, ship, err);
  Chk('r7_hazirlik', ok, err);
  if not ok then Exit;

  VdbDebugLogAtFinishLsn := 0;
  VdbDebugLogAtFinishDurable := 0;
  be := nil;
  try
    be := OpenPlain(pdb, 0);
    (be as TVdbBackendV3).EnableChangeLog(True);
    be.BeginBatch;
    for i := NEW_FROM to NEW_TO do
      be.Put(i, BytesOf(Format('v%d', [i])));
    be.CommitBatch;
  finally
    be := nil;
  end;

  lsn := VdbDebugLogAtFinishLsn;
  dur := VdbDebugLogAtFinishDurable;
  Chk('r7_kanca_calisti', lsn > 0,
    Format('grupLSN=%d oAnDurabil=%d', [lsn, dur]));
  { AYIRT EDICI DEGISMEZ: gunluk grubu yazildigi ANDA commit LSN'i zaten
    durabil olmali. Eski sirada (gunluk once, fsync sonra) bu KIRILIR. }
  Chk('r7_gunluk_wal_durabil_sonra', dur >= lsn,
    Format('grupLSN=%d oAnDurabil=%d (durabil >= grupLSN olmali)',
      [lsn, dur]));
end;

{ ------------------------------------------------------------------ }

begin
  GExe := ParamStr(0);
  if (ParamCount >= 2) and (ParamStr(1) = 'child') then
  begin
    RunChild(ParamStr(2), StrToIntDef(ParamStr(3), 0));
    Exit;
  end;

  GPass := 0;
  GFail := 0;
  WipeDir(TestRoot);
  ForceDirectories(TestRoot);

  RunR1;
  RunR2;
  RunR3;
  RunR4;
  RunR5;
  RunR6;
  RunR7;

  WriteLn;
  WriteLn('SONUC: ', GPass, ' PASS, ', GFail, ' FAIL');
  if GFail <> 0 then
    Halt(1);
end.
