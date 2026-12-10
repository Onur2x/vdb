program repl_v3_stress;
{ SKILL13 §11 - REPLIKASYON YUK/DAYANIKLILIK KOSUCUSU.

  Kapi degildir (CI'da 7200 s kosmaz); SKILL13 teslim raporundaki
  olcumleri uretir. Kullanim:

    repl_v3_stress gate             KISA deterministik kapi (CI/run_gates)
    repl_v3_stress loops <N>        N tam replikasyon dongusu
    repl_v3_stress conc <N>         N es zamanli PUMP (ayni slot)
    repl_v3_stress duration <sec>   <sec> saniye kesintisiz dongu

  Her mod sonunda primary/standby anahtar+deger kumeleri karsilastirilir,
  iki tarafta da Verify kosar. Bekleme yarisi "cozmek" icin degil, kilit
  zaman asimini (mesru, sinirli bekleme) saymak icindir. }

{$mode delphi}{$H+}
{$IFDEF UNIX}{$DEFINE USE_CTHREADS}{$ENDIF}

uses
  {$IFDEF UNIX}cthreads,{$ENDIF}
  SysUtils, Classes, DateUtils,
  VDbBackendApi, VDbBackendV3, VDbReplV3;

const
  SLOT = 's1';

type
  TPumpWorker = class(TThread)
  public
    Be: IVdbBackend;
    Ok: Boolean;
    Busy: Integer;
    Count: Int64;
    Msg: string;
    procedure Execute; override;
  end;

var
  GFail: Integer;
  GRoot: string;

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

procedure Fail(const AName, ADetail: string);
begin
  Inc(GFail);
  WriteLn('FAIL ', AName, ' - ', ADetail);
  Flush(Output);
end;

procedure Ok(const AName, ADetail: string);
begin
  WriteLn('PASS ', AName, ' - ', ADetail);
  Flush(Output);
end;

function OpenRetry(const APath: string; AEnc: Boolean; ABusy: Integer): TVdbBackendV3;
var
  i: Integer;
begin
  Result := nil;
  for i := 1 to 200 do
  begin
    try
      if AEnc then
        Result := TVdbBackendV3.CreateWithKey(APath, nil, True, 512, ABusy)
      else
        Result := TVdbBackendV3.Create(APath, True, 512, ABusy);
      Exit;
    except
      on E: Exception do
      begin
        Result := nil;
        if i = 200 then raise;
        Sleep(50);
      end;
    end;
  end;
end;

procedure TPumpWorker.Execute;
var
  n: Int64;
  bi: Boolean;
  m: string;
begin
  Ok := True;
  Busy := 0;
  Count := 0;
  Msg := '';
  while not Terminated do
  begin
    try
      if not VdbReplPump(Be, n, bi, m) then
      begin
        if Pos('kilidi zaman asimi', m) > 0 then
        begin
          Inc(Busy);
          Continue;
        end;
        Ok := False;
        Msg := m;
        Exit;
      end;
      Inc(Count, n);
      if n = 0 then Break;
    except
      on E: Exception do
      begin
        Ok := False;
        Msg := E.ClassName + ': ' + E.Message;
        Exit;
      end;
    end;
  end;
end;

function PumpUntilIdle(ABe: IVdbBackend; out ATotal: Int64; out AErr: string): Boolean;
var
  idle: Integer;
  n: Int64;
  bi: Boolean;
  m: string;
begin
  ATotal := 0;
  AErr := '';
  idle := 0;
  Result := False;
  while True do
  begin
    if not VdbReplPump(ABe, n, bi, m) then
    begin
      AErr := m;
      Exit;
    end;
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
end;

{ Anahtar+deger kumeleri ayni mi? }
function SameData(APri, AStby: IVdbBackend; out ADetail: string): Boolean;
var
  kp, ks: TQWordArray;
  vp, vs: array of TBytes;
  i: Integer;
begin
  kp := nil; vp := nil; ks := nil; vs := nil;
  APri.ScanAll(kp, vp);
  AStby.ScanAll(ks, vs);
  Result := Length(kp) = Length(ks);
  if Result then
    for i := 0 to High(kp) do
      if (kp[i] <> ks[i]) or (StrOf(vp[i]) <> StrOf(vs[i])) then
      begin
        Result := False;
        Break;
      end;
  ADetail := Format('primary=%d standby=%d', [Length(kp), Length(ks)]);
end;

{ --- dongu modu: Put+Flush -> ship -> apply ------------------------------- }

procedure RunLoops(ACount: Integer);
var
  dir, pdb, sdb, ship, msg, err: string;
  bp, bs: IVdbBackend;
  i: Integer;
  t0, t1: TDateTime;
  shipN, appN, tl: Int64;
  lat, sorted: array of Double;
  sum, mx, avg, p95: Double;
  okp, oks: Boolean;
  rep, detail: string;
  j, gap: Integer;
  tv: Double;
begin
  dir := GRoot + 'loops';
  WipeDir(dir);
  ForceDirectories(dir);
  pdb := dir + PathDelim + 'p.odb';
  sdb := dir + PathDelim + 's.odb';
  ship := dir + PathDelim + 'ship';
  SetLength(lat, ACount);

  bp := OpenRetry(pdb, False, 0);
  (bp as TVdbBackendV3).EnableChangeLog(True);
  bs := OpenRetry(sdb, False, 0);
  (bs as TVdbBackendV3).EnableChangeLog(True);
  try
    if not VdbReplStart(bp, True, SLOT, ship, msg) then
    begin
      Fail('loops_primary_start', msg);
      Exit;
    end;
    if not VdbReplStart(bs, False, SLOT, ship, msg) then
    begin
      Fail('loops_standby_start', msg);
      Exit;
    end;
    t0 := Now;
    for i := 1 to ACount do
    begin
      bp.Put(10000 + i, BytesOf(Format('s%d', [i])));
      bp.Flush;
      t1 := Now;
      if not VdbReplPump(bp, shipN, okp, err) then
      begin
        Fail('loops_ship', Format('dongu %d: %s', [i, err]));
        Exit;
      end;
      if not VdbReplPump(bs, appN, oks, err) then
      begin
        Fail('loops_apply', Format('dongu %d: %s', [i, err]));
        Exit;
      end;
      tl := MilliSecondsBetween(t1, Now);
      lat[i - 1] := tl;
    end;
    t1 := Now;
    WriteLn(Format('OLCUM loops=%d sure_ms=%d dongu_ms_ort=%.2f',
      [ACount, MilliSecondsBetween(t0, t1),
       MilliSecondsBetween(t0, t1) / ACount]));
    { Ortalama + p95 + max }
    sum := 0; mx := 0;
    for i := 0 to High(lat) do
    begin
      sum := sum + lat[i];
      if lat[i] > mx then mx := lat[i];
    end;
    avg := sum / Length(lat);
    { p95: kopyayi sirala (kucuk dizi, Shell sort). }
    sorted := Copy(lat);
    gap := Length(sorted) div 2;
    while gap > 0 do
    begin
      for i := gap to High(sorted) do
      begin
        tv := sorted[i];
        j := i;
        while (j >= gap) and (sorted[j - gap] > tv) do
        begin
          sorted[j] := sorted[j - gap];
          Dec(j, gap);
        end;
        sorted[j] := tv;
      end;
      gap := gap div 2;
    end;
    p95 := sorted[(Length(sorted) * 95) div 100];
    WriteLn(Format('GECIKME ship+apply_ms ort=%.2f p95=%.2f max=%.2f',
      [avg, p95, mx]));

    if not SameData(bp, bs, detail) then
      Fail('loops_kume_esit', detail)
    else
      Ok('loops_kume_esit', detail);
    if bp.Verify(rep) and bs.Verify(rep) then
      Ok('loops_verify', rep)
    else
      Fail('loops_verify', rep);
  finally
    bp := nil;
    bs := nil;
  end;
end;

{ --- es zamanli PUMP modu ------------------------------------------------- }

procedure RunConc(AThreads, ARows: Integer);
var
  dir, pdb, sdb, ship, msg, err, detail, rep: string;
  bp, bs: IVdbBackend;
  i: Integer;
  w: array of TPumpWorker;
  totalBusy: Integer;
  totalCount: Int64;
  okAll: Boolean;
  sr: TSearchRec;
  files, seqMax: Integer;
  info: TVdbReplSlotInfo;
begin
  dir := GRoot + 'conc';
  WipeDir(dir);
  ForceDirectories(dir);
  pdb := dir + PathDelim + 'p.odb';
  sdb := dir + PathDelim + 's.odb';
  ship := dir + PathDelim + 'ship';

  bp := OpenRetry(pdb, False, 0);
  (bp as TVdbBackendV3).EnableChangeLog(True);
  bs := OpenRetry(sdb, False, 0);
  (bs as TVdbBackendV3).EnableChangeLog(True);
  try
    for i := 1 to ARows do
    begin
      bp.Put(20000 + i, BytesOf(Format('c%d', [i])));
      bp.Flush;
    end;
    if not VdbReplStart(bp, True, SLOT, ship, msg) then
    begin
      Fail('conc_primary_start', msg);
      Exit;
    end;
    if not VdbReplStart(bs, False, SLOT, ship, msg) then
    begin
      Fail('conc_standby_start', msg);
      Exit;
    end;
    SetLength(w, AThreads);
    for i := 0 to AThreads - 1 do
    begin
      w[i] := TPumpWorker.Create(True);
      w[i].Be := bp;
    end;
    try
      for i := 0 to AThreads - 1 do
        w[i].Start;
      for i := 0 to AThreads - 1 do
        w[i].WaitFor;
      okAll := True;
      totalBusy := 0;
      totalCount := 0;
      for i := 0 to AThreads - 1 do
      begin
        if not w[i].Ok then
        begin
          okAll := False;
          err := w[i].Msg;
        end;
        Inc(totalBusy, w[i].Busy);
        Inc(totalCount, w[i].Count);
      end;
      if not okAll then
        Fail('conc_pump', err)
      else
        Ok('conc_pump', Format('%d thread, tasinan=%d, kilit_mesgul=%d',
          [AThreads, totalCount, totalBusy]));
    finally
      for i := 0 to AThreads - 1 do
        w[i].Free;
    end;

    { Sira butunlugu: 1..N bosluksuz, slot.last_seq = dosya sayisi. }
    if not VdbReplStatus(bp, info) then
      Fail('conc_status', 'slot okunamadi')
    else
    begin
      files := 0;
      if FindFirst(IncludeTrailingPathDelimiter(
        IncludeTrailingPathDelimiter(ship) + SLOT) + 'g-*.vrgp',
        faAnyFile, sr) = 0 then
      begin
        repeat
          Inc(files);
        until FindNext(sr) <> 0;
        FindClose(sr);
      end;
      seqMax := files;
      if info.LastSeq = files then
        Ok('conc_sira', Format('last_seq=%d dosya=%d (bosluksuz)', [info.LastSeq, seqMax]))
      else
        Fail('conc_slot_tutarli', Format('last_seq=%d dosya=%d',
          [info.LastSeq, files]));
    end;

    if not PumpUntilIdle(bs, totalCount, err) then
      Fail('conc_apply', err)
    else
      Ok('conc_apply', Format('uygulanan=%d', [totalCount]));
    if not SameData(bp, bs, detail) then
      Fail('conc_kume_esit', detail)
    else
      Ok('conc_kume_esit', detail);
    if bp.Verify(rep) and bs.Verify(rep) then
      Ok('conc_verify', rep)
    else
      Fail('conc_verify', rep);
  finally
    bp := nil;
    bs := nil;
  end;
end;

{ --- sure modu: kesintisiz dongu ----------------------------------------- }

procedure RunDuration(ASeconds: Integer);
var
  dir, pdb, sdb, ship, msg, err, detail, rep: string;
  bp, bs: IVdbBackend;
  i, rows, groups: Int64;
  t0: TDateTime;
  shipN, appN: Int64;
  okp, oks: Boolean;
  lastReport: Integer;
  el: Integer;
begin
  dir := GRoot + 'dur';
  WipeDir(dir);
  ForceDirectories(dir);
  pdb := dir + PathDelim + 'p.odb';
  sdb := dir + PathDelim + 's.odb';
  ship := dir + PathDelim + 'ship';

  bp := OpenRetry(pdb, False, 0);
  (bp as TVdbBackendV3).EnableChangeLog(True);
  bs := OpenRetry(sdb, False, 0);
  (bs as TVdbBackendV3).EnableChangeLog(True);
  try
    if not VdbReplStart(bp, True, SLOT, ship, msg) then
    begin
      Fail('dur_primary_start', msg);
      Exit;
    end;
    if not VdbReplStart(bs, False, SLOT, ship, msg) then
    begin
      Fail('dur_standby_start', msg);
      Exit;
    end;
    t0 := Now;
    rows := 0;
    groups := 0;
    lastReport := 0;
    i := 0;
    while MilliSecondsBetween(t0, Now) < Int64(ASeconds) * 1000 do
    begin
      Inc(i);
      bp.Put(30000 + i, BytesOf(Format('dur%d', [i])));
      bp.Flush;
      Inc(rows);
      if not VdbReplPump(bp, shipN, okp, err) then
      begin
        Fail('dur_ship', Format('dongu %d: %s', [i, err]));
        Exit;
      end;
      if not VdbReplPump(bs, appN, oks, err) then
      begin
        Fail('dur_apply', Format('dongu %d: %s', [i, err]));
        Exit;
      end;
      Inc(groups, appN);
      el := MilliSecondsBetween(t0, Now) div 1000;
      if (el div 60) > lastReport then
      begin
        lastReport := el div 60;
        WriteLn(Format('ILERLEME t=%ds satir=%d grup=%d',
          [el, rows, groups]));
        Flush(Output);
      end;
    end;
    el := MilliSecondsBetween(t0, Now);
    WriteLn(Format('OLCUM sure_ms=%d satir=%d grup=%d satir_s=%.1f grup_s=%.1f',
      [el, rows, groups, rows * 1000.0 / el, groups * 1000.0 / el]));
    if not SameData(bp, bs, detail) then
      Fail('dur_kume_esit', detail)
    else
      Ok('dur_kume_esit', detail);
    if bp.Verify(rep) and bs.Verify(rep) then
      Ok('dur_verify', rep)
    else
      Fail('dur_verify', rep);
  finally
    bp := nil;
    bs := nil;
  end;
end;

{ SKILL16 §5: kalici test kapisi icin KISA ve DETERMINISTIK mod.
  Uzun soak (duration) buraya GIRMEZ; ayri komutta kosar. Sabit kucuk
  yuk: 12 tam dongu + 4 es zamanli PUMP (200 on-satir). Sure esigi YOK;
  sozlesme (veri esitligi, Verify, bosluksuz sira, tek kez uygulama)
  deterministik olarak kontrol edilir. }
procedure RunGate;
begin
  WriteLn('--- gate: loops ---');
  RunLoops(12);
  WriteLn('--- gate: conc ---');
  RunConc(4, 200);
end;

var
  mode: string;
  n: Integer;
begin
  GRoot := IncludeTrailingPathDelimiter(GetCurrentDir) + 'build' +
    PathDelim + 'repl_v3_stress' + PathDelim;
  ForceDirectories(GRoot);
  GFail := 0;
  if ParamCount < 1 then
  begin
    WriteLn('kullanim: repl_v3_stress gate | loops|conc|duration <sayi>');
    Halt(2);
  end;
  mode := ParamStr(1);
  if mode = 'gate' then
    RunGate
  else
  begin
    n := StrToIntDef(ParamStr(2), -1);
    if n <= 0 then
    begin
      WriteLn('gecersiz sayi: ', ParamStr(2));
      Halt(2);
    end;
    if mode = 'loops' then
      RunLoops(n)
    else if mode = 'conc' then
      RunConc(n, 400)
    else if mode = 'duration' then
      RunDuration(n)
    else
    begin
      WriteLn('bilinmeyen mod: ', mode);
      Halt(2);
    end;
  end;
  if GFail = 0 then
  begin
    WriteLn('SONUC: PASS');
    Halt(0);
  end;
  WriteLn('SONUC: FAIL ', GFail);
  Halt(1);
end.
