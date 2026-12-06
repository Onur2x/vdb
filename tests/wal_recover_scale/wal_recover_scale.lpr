program wal_recover_scale;

{ SK19-12 kabul testi: WAL kurtarmasinda sayfa dedup maliyeti.

  Bulgu: TVdbPageWal.Recover icindeki yerel AddTo, her cerceve icin
  "applied" dizisini bastan sona tariyordu (O(N^2)). Bu kosucu:

    W1  10 bin benzersiz sayfa  -> dogru sira/icerik + dedup isi olcumu
    W2  100 bin benzersiz sayfa -> ayni + bellek/sure olcumu (yazdirma)
    W3  ayni sayfalara cok sayida tekrar yazim -> son imaj kazanir
    W4  rastgele sirali WAL -> bagimsiz referans algoritma ile birebir esitlik
    W5  indeks ayirma hatasi (OOM enjeksiyonu) -> kurtarma uygulamadan durur,
        hata giderilince yeniden kosu tamamlanir

  Dedup isi VdbWalDebugDedupProbes ile olculur: eski dogrusal aramada
  karsilastirma basina, yeni hash indekste yuva yoklamasi basina artar.
  Esik (40*N) amplitud olarak genistir; O(N^2) ile O(N) arasindaki farki
  kesin ayirir, makine hizina bagli degildir.

  Cikis kodu = FAIL sayisi. }

{$mode delphi}{$H+}

uses
  {$IFDEF UNIX}cthreads,{$ENDIF}
  SysUtils, Classes, VDbPage, VDbPageWal;

const
  N_SMALL = 10000;
  N_BIG = 100000;
  PROBE_FACTOR = 40;
  PER_COMMIT = 500;

var
  GPass, GFail: Integer;

procedure Chk(const AName: string; ACond: Boolean; const ADetail: string);
begin
  if ACond then
  begin
    Inc(GPass);
    WriteLn('PASS ', AName);
  end
  else
  begin
    Inc(GFail);
    WriteLn('FAIL ', AName, ' - ', ADetail);
  end;
end;

{ ------------------------------- yardimcilar ------------------------------- }

type
  TCollector = class
  public
    Order: array of LongWord;
    Marker: array of Byte;
    N: Integer;
    procedure Apply(PageNo: LongWord; P: PVdbPage);
  end;

procedure TCollector.Apply(PageNo: LongWord; P: PVdbPage);
begin
  if N >= Length(Order) then
  begin
    SetLength(Order, N + 4096);
    SetLength(Marker, N + 4096);
  end;
  Order[N] := PageNo;
  Marker[N] := P^[VDB_PAGE_HDR];
  Inc(N);
end;

function TestDir: string;
begin
  Result := IncludeTrailingPathDelimiter(ExtractFilePath(ParamStr(0))) + 'tmp';
  if not DirectoryExists(Result) then
    ForceDirectories(Result);
end;

function TestDbId(ASeed: Byte): TBytes;
var
  i: Integer;
begin
  SetLength(Result, 16);
  for i := 0 to 15 do
    Result[i] := Byte((ASeed + i * 7) and $FF);
end;

procedure MakePage(var P: TVDbPageBuf; APageNo: LongWord; AMarker: Byte);
begin
  FillChar(P, SizeOf(P), 0);
  PageInit(PVdbPage(@P[0]), APageNo, VDB_PAGE_HEAP);
  P[VDB_PAGE_HDR] := AMarker;
end;

function NewWal(const APath: string; const AId: TBytes): TVdbPageWal;
begin
  Result := TVdbPageWal.Create(APath);
  Result.SetDatabaseId(AId);
  if FileExists(APath) then
    DeleteFile(APath);
  Result.Open(False);
end;

function MarkerOf(APage: LongWord): Byte;
begin
  Result := Byte(APage mod 251);
end;

{ 1..ACount benzersiz sayfa; sayfa p yalniz bir kez yazilir. }
procedure BuildUniqueWal(const APath: string; const AId: TBytes;
  ACount, APerCommit: Integer);
var
  W: TVdbPageWal;
  p: TVdbPageBuf;
  i, c: Integer;
  lsn: LongWord;
  pageNo: LongWord;
begin
  W := NewWal(APath, AId);
  try
    lsn := 0;
    i := 1;
    while i <= ACount do
    begin
      Inc(lsn);
      c := 0;
      while (i <= ACount) and (c < APerCommit) do
      begin
        pageNo := LongWord(i);
        MakePage(p, pageNo, MarkerOf(pageNo));
        W.AppendFrame(pageNo, PVdbPage(@p[0]), lsn);
        Inc(i);
        Inc(c);
      end;
      W.Commit(False, lsn);
    end;
  finally
    W.Free;
  end;
end;

function RunRecover(const APath: string; const AId: TBytes;
  out C: TCollector; out st: TVdbWalStats): Boolean;
var
  W: TVdbPageWal;
begin
  C := TCollector.Create;
  W := TVdbPageWal.Create(APath);
  try
    W.SetDatabaseId(AId);
    W.Open(False);
    Result := W.Recover(C.Apply, st);
  finally
    W.Free;
  end;
end;

function ProbesNow: Int64;
begin
  Result := VdbWalDebugDedupProbes;
end;

{ -------------------------------- W1 / W2 --------------------------------- }

procedure UniqueCase(const AName: string; ACount: Integer);
var
  path: string;
  id: TBytes;
  C: TCollector;
  st: TVdbWalStats;
  i: Integer;
  ok: Boolean;
  probes: Int64;
  limit: Int64;
  t0: TDateTime;
  ms: Int64;
begin
  path := TestDir + AName + '.wal';
  id := TestDbId(7);
  BuildUniqueWal(path, id, ACount, PER_COMMIT);

  VdbWalDebugDedupProbes := 0;
  t0 := Now;
  ok := RunRecover(path, id, C, st);
  ms := Round((Now - t0) * 24 * 60 * 60 * 1000);
  probes := ProbesNow;
  try
    Chk(AName + '/recover-ok', ok, 'Recover False');
    if not ok then Exit;
    Chk(AName + '/frames', st.Frames = ACount,
      'Frames=' + IntToStr(st.Frames));
    Chk(AName + '/not-torn', not st.TornTail, 'TornTail beklenmiyordu');
    Chk(AName + '/count', C.N = ACount, 'N=' + IntToStr(C.N));
    Chk(AName + '/order', (C.N = ACount) and (C.Order[0] = 1) and
      (C.Order[C.N - 1] = LongWord(ACount)),
      'ilk=' + IntToStr(C.Order[0]) + ' son=' + IntToStr(C.Order[C.N - 1]));
    ok := C.N = ACount;
    if ok then
      for i := 0 to C.N - 1 do
        if (C.Order[i] <> LongWord(i + 1)) or
           (C.Marker[i] <> MarkerOf(LongWord(i + 1))) then
        begin
          ok := False;
          Chk(AName + '/order-content', False,
            Format('i=%d page=%d marker=%d', [i, C.Order[i], C.Marker[i]]));
          Break;
        end;
    if ok then
      Chk(AName + '/order-content', True, '');
    limit := Int64(ACount) * PROBE_FACTOR;
    Chk(AName + '/dedup-probes', probes <= limit,
      Format('probes=%d limit=%d (O(N^2) belirtisi)', [probes, limit]));
    WriteLn(Format('%s: %d sayfa, %d ms, probes=%d, mantiksal bellek=%d KB',
      [AName, ACount, ms, probes,
       Int64(C.N) * (4 + VDB_PAGE_SIZE) div 1024]));
  finally
    C.Free;
  end;
end;

{ ---------------------------------- W3 ------------------------------------ }

procedure RewriteCase;
var
  path: string;
  id: TBytes;
  W: TVdbPageWal;
  p: TVdbPageBuf;
  i, rep: Integer;
  C: TCollector;
  st: TVdbWalStats;
  ok: Boolean;
  pageNo: LongWord;
begin
  path := TestDir + 'rewrite.wal';
  id := TestDbId(11);
  W := NewWal(path, id);
  try
    for rep := 1 to 4000 do
    begin
      for i := 1 to 3 do
      begin
        pageNo := LongWord(i);
        MakePage(p, pageNo, Byte(rep and $FF));
        W.AppendFrame(pageNo, PVdbPage(@p[0]), LongWord(rep));
      end;
      W.Commit(False, LongWord(rep));
    end;
  finally
    W.Free;
  end;

  VdbWalDebugDedupProbes := 0;
  ok := RunRecover(path, id, C, st);
  try
    Chk('w3/recover-ok', ok, 'Recover False');
    if not ok then Exit;
    Chk('w3/count', C.N = 3, 'N=' + IntToStr(C.N));
    Chk('w3/order', (C.N = 3) and (C.Order[0] = 1) and (C.Order[1] = 2) and
      (C.Order[2] = 3), 'sira korunmadi');
    Chk('w3/last-image', (C.N = 3) and (C.Marker[0] = Byte(4000 and $FF)) and
      (C.Marker[1] = Byte(4000 and $FF)) and
      (C.Marker[2] = Byte(4000 and $FF)),
      Format('markers=%d,%d,%d', [C.Marker[0], C.Marker[1], C.Marker[2]]));
    Chk('w3/frames', st.Frames = 3, 'Frames=' + IntToStr(st.Frames));
  finally
    C.Free;
  end;
end;

{ ---------------------------------- W4 ------------------------------------ }

function NextRand(var S: LongWord): LongWord;
begin
  S := S * 1664525 + 1013904223;
  Result := S;
end;

procedure RandomOrderCase;
const
  NPAGES = 2000;
  NCOMMIT = 400;
  PERCMT = 5;
var
  path: string;
  id: TBytes;
  W: TVdbPageWal;
  p: TVdbPageBuf;
  C: TCollector;
  st: TVdbWalStats;
  seed: LongWord;
  ci, k, idx: Integer;
  pageNo: LongWord;
  ok: Boolean;
  refOrder: array of LongWord;
  refMarker: array of Byte;
  refN: Integer;
  rp: Integer;
  found: Boolean;
begin
  path := TestDir + 'random.wal';
  id := TestDbId(13);
  seed := 12345;
  SetLength(refOrder, NPAGES);
  SetLength(refMarker, NPAGES);
  refN := 0;

  W := NewWal(path, id);
  try
    for ci := 1 to NCOMMIT do
    begin
      for k := 1 to PERCMT do
      begin
        pageNo := LongWord(1 + (NextRand(seed) mod NPAGES));
        MakePage(p, pageNo, Byte(ci and $FF));
        W.AppendFrame(pageNo, PVdbPage(@p[0]), LongWord(ci));
        { Bagimsiz referans: dogrusal ilk-gorulme sirasi + son imaj. }
        found := False;
        for rp := 0 to refN - 1 do
          if refOrder[rp] = pageNo then
          begin
            refMarker[rp] := Byte(ci and $FF);
            found := True;
            Break;
          end;
        if not found then
        begin
          refOrder[refN] := pageNo;
          refMarker[refN] := Byte(ci and $FF);
          Inc(refN);
        end;
      end;
      W.Commit(False, LongWord(ci));
    end;
  finally
    W.Free;
  end;

  VdbWalDebugDedupProbes := 0;
  ok := RunRecover(path, id, C, st);
  try
    Chk('w4/recover-ok', ok, 'Recover False');
    if not ok then Exit;
    Chk('w4/unique-count', C.N = refN,
      Format('N=%d ref=%d', [C.N, refN]));
    ok := C.N = refN;
    if ok then
      for idx := 0 to refN - 1 do
        if (C.Order[idx] <> refOrder[idx]) or
           (C.Marker[idx] <> refMarker[idx]) then
        begin
          ok := False;
          Chk('w4/equality', False,
            Format('i=%d page=%d/%d marker=%d/%d',
              [idx, C.Order[idx], refOrder[idx],
               C.Marker[idx], refMarker[idx]]));
          Break;
        end;
    if ok then
      Chk('w4/equality', True, '');
  finally
    C.Free;
  end;
end;

{ ---------------------------------- W5 ------------------------------------ }

procedure OomCase;
var
  path: string;
  id: TBytes;
  W: TVdbPageWal;
  C: TCollector;
  st: TVdbWalStats;
  ok: Boolean;
  raised: Boolean;
  i: Integer;
begin
  path := TestDir + 'oom.wal';
  id := TestDbId(17);
  BuildUniqueWal(path, id, 500, 100);

  raised := False;
  C := TCollector.Create;
  W := TVdbPageWal.Create(path);
  try
    W.SetDatabaseId(id);
    W.Open(False);
    VdbWalDebugIndexFault := True;
    try
      W.Recover(C.Apply, st);
    except
      on E: EOutOfMemory do
        raised := True;
    end;
  finally
    VdbWalDebugIndexFault := False;
    W.Free;
  end;
  Chk('w5/oom-raised', raised, 'enjeksiyon hata vermedi');
  { Apply yalniz tarama bittikten sonra cagrilir: hata aninda hicbir sayfa
    uygulanmamis olmalidir (kurtarma atomik kalir). }
  Chk('w5/nothing-applied', C.N = 0,
    'kismi uygulama: N=' + IntToStr(C.N));
  C.Free;

  VdbWalDebugDedupProbes := 0;
  ok := RunRecover(path, id, C, st);
  try
    Chk('w5/retry-ok', ok, 'ikinci kosu basarisiz');
    Chk('w5/retry-count', C.N = 500, 'N=' + IntToStr(C.N));
    ok := C.N = 500;
    if ok then
      for i := 0 to C.N - 1 do
        if C.Order[i] <> LongWord(i + 1) then
        begin
          ok := False;
          Break;
        end;
    Chk('w5/retry-order', ok, 'sira bozuk');
  finally
    C.Free;
  end;
end;

{ --------------------------------- main ----------------------------------- }

begin
  GPass := 0;
  GFail := 0;
  WriteLn('VDB WAL kurtarma olcek/dedup testi (SK19-12)');
  VdbWalDebugIndexFault := False;
  VdbWalDebugDedupProbes := 0;
  try
    UniqueCase('w1_10k', N_SMALL);
    UniqueCase('w2_100k', N_BIG);
    RewriteCase;
    RandomOrderCase;
    OomCase;
  except
    on E: Exception do
    begin
      Inc(GFail);
      WriteLn('FAIL exception: ', E.ClassName, ': ', E.Message);
    end;
  end;

  WriteLn('');
  WriteLn(IntToStr(GPass), ' passed / ', IntToStr(GFail), ' failed');
  if GFail = 0 then
    WriteLn('RESULT: PASS')
  else
    WriteLn('RESULT: FAIL');
  Halt(GFail);
end.
