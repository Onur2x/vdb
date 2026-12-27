program s30_page_crc_cache;
{ SKILL30 §5: PageCrc paylasim guvenligi + disk indeks sayfa onbellek/prefetch
  olcumleri + SKILL30 §10 eszamanli CRC okumasi testi.

  Cikti KEY=VALUE satirlari ve PASS/FAIL satirlari. }
{$mode delphi}{$H+}
{$IFDEF UNIX}{$DEFINE USE_CTHREADS}{$ENDIF}
uses
  {$IFDEF USE_CTHREADS}cthreads,{$ENDIF}
  SysUtils, Classes, VDbDiskIdx;

type
  TStrCmp = class(TVDbDixCmp)
  public
    function CompareEntries(const AKey1, AVal1, AKey2, AVal2: string): Integer; override;
    function CompareKeyBound(const AKey, ABound: string): Integer; override;
  end;

function TStrCmp.CompareEntries(const AKey1, AVal1, AKey2, AVal2: string): Integer;
begin
  Result := CompareStr(AKey1, AKey2);
  if Result = 0 then
    Result := CompareStr(AVal1, AVal2);
end;

function TStrCmp.CompareKeyBound(const AKey, ABound: string): Integer;
begin
  Result := CompareStr(AKey, ABound);
end;

var
  GPage: TDixPageBuf;
  GExpected: LongWord;
  GThreads, GIters: Integer;
  GErrors: Integer;
  GPass, GFail: Integer;

procedure Chk(const AName: string; AOk: Boolean; const ADetail: string);
begin
  if AOk then
  begin
    Inc(GPass);
    WriteLn('PASS ', AName, ' | ', ADetail);
  end
  else
  begin
    Inc(GFail);
    WriteLn('FAIL ', AName, ' | ', ADetail);
  end;
end;

procedure SetCrcField(var P: TDixPageBuf; ACrc: LongWord);
begin
  P[16] := Byte(ACrc and $FF);
  P[17] := Byte((ACrc shr 8) and $FF);
  P[18] := Byte((ACrc shr 16) and $FF);
  P[19] := Byte((ACrc shr 24) and $FF);
end;

function GetCrcField(const P: TDixPageBuf): LongWord;
begin
  Result := LongWord(P[16]) or (LongWord(P[17]) shl 8) or
    (LongWord(P[18]) shl 16) or (LongWord(P[19]) shl 24);
end;

type
  TCrcThread = class(TThread)
  protected
    procedure Execute; override;
  end;

procedure TCrcThread.Execute;
var
  i: Integer;
  got: LongWord;
  local: TDixPageBuf;
  snap: TDixPageBuf;
  localBad: Integer;
begin
  localBad := 0;
  for i := 0 to GIters - 1 do
  begin
    got := TVDbDiskIdx.Crc32Raw(GPage);
    if got <> GExpected then
      InterlockedIncrement(GErrors);
    if GetCrcField(GPage) <> GExpected then
      InterlockedIncrement(GErrors);
    if (i and 63) = 0 then
    begin
      Move(GPage[0], snap[0], DIX_PAGE_SIZE);
      Move(GPage[0], local[0], DIX_PAGE_SIZE);
      if TVDbDiskIdx.Crc32OfPage(local) <> GExpected then
        Inc(localBad);
      if CompareMem(@snap[0], @local[0], DIX_PAGE_SIZE) = False then
        Inc(localBad);
      if GetCrcField(local) <> GExpected then
        Inc(localBad);
    end;
  end;
  if localBad > 0 then
    InterlockedIncrement(GErrors);
end;

procedure Wipe(const ADir: string);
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
          Wipe(d + sr.Name)
        else
          SysUtils.DeleteFile(d + sr.Name);
      end;
    until FindNext(sr) <> 0;
    FindClose(sr);
  end;
end;

var
  dir, fn, reason: string;
  cmp: TStrCmp;
  tree: TVDbDiskIdx;
  entries: TVDbDixEntries;
  i, p, pc, seed, run, j: Integer;
  n: Integer;
  cov: string;
  threads: array of TCrcThread;
  sHits, sMiss, sPR, sPP, sPU, sPW, sPagesRead: Int64;
  tvs: array of TCrcThread;
  t: Int64;
  before: TDixPageBuf;
  beforeCrc: LongWord;
  tStamp, tSig: Int64;
  ok: Boolean;
begin
  GPass := 0;
  GFail := 0;

  { ---------- A) eszamanli CRC okumasi ---------- }
  for i := 0 to DIX_PAGE_SIZE - 1 do
    GPage[i] := Byte((i * 37 + 11) and $FF);
  SetCrcField(GPage, 0);
  GExpected := TVDbDiskIdx.Crc32Raw(GPage);
  SetCrcField(GPage, GExpected);
  Chk('crc_baseline', TVDbDiskIdx.Crc32Raw(GPage) = GExpected,
    Format('crc=%d', [GExpected]));

  GThreads := 8;
  GIters := 5000;
  GErrors := 0;
  SetLength(threads, GThreads);
  for i := 0 to GThreads - 1 do
  begin
    threads[i] := TCrcThread.Create(True);
    threads[i].FreeOnTerminate := False;
  end;
  for i := 0 to GThreads - 1 do
    threads[i].Start;
  for i := 0 to GThreads - 1 do
  begin
    threads[i].WaitFor;
    threads[i].Free;
  end;
  WriteLn(Format('CRC_THREADS=%d', [GThreads]));
  WriteLn(Format('CRC_ITERS_PER_THREAD=%d', [GIters]));
  WriteLn(Format('CRC_TOTAL_CALLS=%d', [Int64(GThreads) * GIters]));
  WriteLn(Format('CRC_ERRORS=%d', [GErrors]));
  WriteLn(Format('CRC_CRC_FIELD_AFTER=%d', [GetCrcField(GPage)]));
  Chk('eszamanli_crc_8_thread', GErrors = 0,
    Format('hata=%d', [GErrors]));
  Chk('crc_buffer_degismedi', GetCrcField(GPage) = GExpected,
    Format('beklenen=%d olculen=%d', [GExpected, GetCrcField(GPage)]));

  { ---------- B) prefetch/cache olcumleri ---------- }
  dir := GetTempDir + 'vdb_s30_crc_' + IntToStr(GetProcessID);
  Wipe(dir);
  fn := IncludeTrailingPathDelimiter(dir) + 'idx.dix';
  cmp := TStrCmp.Create;
  tree := nil;
  n := 20000;
  SetLength(entries, n);
  for i := 0 to n - 1 do
  begin
    entries[i].Key := Format('%.8d', [i]);
    entries[i].Val := Format('%.8d', [i * 2]);
    entries[i].Cov := '';
  end;
  tree := TVDbDiskIdx.CreateNew(fn, cmp);
  tree.CommitOnClose := False;
  tree.BuildSorted(entries, 12345, 67890);
  Chk('index_insa', tree.Count = n, Format('count=%d', [tree.Count]));
  pc := tree.PageCount;
  tree.Free;
  entries := nil;

  tree := nil;
  ok := TVDbDiskIdx.TryOpenExpect(fn, cmp, True, 67890, 12345, tree, reason);
  Chk('yeniden_acilis_tryopenexpect', ok and (tree <> nil),
    Format('reason=%s count=%d pages=%d', [reason, tree.Count, pc]));
  if not ok then
  begin
    WriteLn(Format('TOPLAM PASS=%d FAIL=%d', [GPass, GFail]));
    Halt(1);
  end;

  { 1) sirali tam tarama }
  tree.ResetPageCounters;
  for p := 2 to Integer(tree.PageCount) - 1 do
    tree.ProbeReadCached(LongWord(p));
  sHits := tree.CacheHits;
  sMiss := tree.CacheMisses;
  sPR := tree.PrefetchReads;
  sPP := tree.PrefetchPages;
  sPU := tree.PrefetchUsed;
  sPW := tree.PrefetchWasted;
  sPagesRead := tree.PagesRead;
  WriteLn(Format('SEQ_PAGES=%d', [Integer(tree.PageCount) - 2]));
  WriteLn(Format('SEQ_HITS=%d', [sHits]));
  WriteLn(Format('SEQ_MISSES=%d', [sMiss]));
  WriteLn(Format('SEQ_PREFETCH_READS=%d', [sPR]));
  WriteLn(Format('SEQ_PREFETCH_PAGES=%d', [sPP]));
  WriteLn(Format('SEQ_PREFETCH_USED=%d', [sPU]));
  WriteLn(Format('SEQ_PREFETCH_WASTED=%d', [sPW]));
  WriteLn(Format('SEQ_PAGES_READ=%d', [sPagesRead]));
  Chk('sirali_prefetch_kullanildi', (sMiss > 0) and (sPU >= Integer(tree.PageCount) - 2),
    Format('miss=%d used=%d', [sMiss, sPU]));

  { 2) rastgele erisim }
  tree.ProbeDropCache;
  tree.ResetPageCounters;
  seed := 123457;
  for i := 0 to 2999 do
  begin
    seed := (seed * 1103515245 + 12345) and $7FFFFFFF;
    p := 2 + (seed mod (Integer(tree.PageCount) - 2));
    tree.ProbeReadCached(LongWord(p));
  end;
  WriteLn('RND_ACCESSES=3000');
  WriteLn(Format('RND_HITS=%d', [tree.CacheHits]));
  WriteLn(Format('RND_MISSES=%d', [tree.CacheMisses]));
  WriteLn(Format('RND_PREFETCH_READS=%d', [tree.PrefetchReads]));
  WriteLn(Format('RND_PREFETCH_PAGES=%d', [tree.PrefetchPages]));
  WriteLn(Format('RND_PREFETCH_USED=%d', [tree.PrefetchUsed]));
  WriteLn(Format('RND_PREFETCH_WASTED=%d', [tree.PrefetchWasted]));
  WriteLn(Format('RND_PAGES_READ=%d', [tree.PagesRead - sPagesRead]));
  Chk('rastgele_erisim_sayilari', tree.CacheHits + tree.CacheMisses = 3000,
    Format('hit=%d miss=%d', [tree.CacheHits, tree.CacheMisses]));

  { 3) yerel ardisik erisim (run=8) }
  tree.ProbeDropCache;
  tree.ResetPageCounters;
  seed := 777;
  for i := 0 to 299 do
  begin
    seed := (seed * 1103515245 + 12345) and $7FFFFFFF;
    p := 2 + (seed mod (Integer(tree.PageCount) - 12));
    for j := 0 to 7 do
    begin
      if p + j < Integer(tree.PageCount) then
        tree.ProbeReadCached(LongWord(p + j));
    end;
  end;
  WriteLn('LOCAL_ACCESSES=2400');
  WriteLn(Format('LOCAL_HITS=%d', [tree.CacheHits]));
  WriteLn(Format('LOCAL_MISSES=%d', [tree.CacheMisses]));
  WriteLn(Format('LOCAL_PREFETCH_READS=%d', [tree.PrefetchReads]));
  WriteLn(Format('LOCAL_PREFETCH_PAGES=%d', [tree.PrefetchPages]));
  WriteLn(Format('LOCAL_PREFETCH_USED=%d', [tree.PrefetchUsed]));
  WriteLn(Format('LOCAL_PREFETCH_WASTED=%d', [tree.PrefetchWasted]));
  WriteLn(Format('LOCAL_PAGES_READ=%d', [tree.PagesRead - sPagesRead]));

  { 4) invalidation }
  tree.ResetPageCounters;
  tree.ProbeReadCached(tree.RootPage);
  tree.ProbeDropCache;
  Chk('dropcache_invalidation', tree.Invalidations = 1,
    Format('invalidations=%d', [tree.Invalidations]));
  tree.Free;
  tree := nil;

  { 5) commit sonrasi cache gecerliligi }
  ok := TVDbDiskIdx.TryOpenExpect(fn, cmp, False, 67890, 12345, tree, reason);
  Chk('yazilabilir_acilis', ok and (tree <> nil), reason);
  if ok then
  begin
    tree.SyncOnCommit := True;
    tree.ResetPageCounters;
    tree.ProbeReadCached(tree.RootPage);
    tree.Insert('00025000', '00050000', '');
    tree.Commit;
    ok := True;
    try
      tree.ProbeReadCached(tree.RootPage);
    except
      on E: Exception do
      begin
        ok := False;
        WriteLn('COMMIT_CACHE_ERR=', E.Message);
      end;
    end;
    Chk('commit_sonrasi_cache_gecerli', ok and (tree.CacheMisses > 0),
      Format('miss=%d hit=%d inv=%d', [tree.CacheMisses, tree.CacheHits,
        tree.Invalidations]));
    Chk('commit_sonrasi_yeni_kayit', tree.Find('00025000', '00050000', cov) and
      (tree.Count = n + 1), Format('count=%d', [tree.Count]));
    Chk('commit_sonrasi_verify', tree.Verify(reason), reason);
    tStamp := tree.Stamp;
    tSig := tree.Signature;
    WriteLn(Format('NEW_STAMP=%d NEW_SIG=%d', [tStamp, tSig]));
    tree.Free;
    tree := nil;
    ok := TVDbDiskIdx.TryOpenExpect(fn, cmp, True, tSig, tStamp, tree, reason);
    Chk('reopen_yeni_kayit', ok and tree.Find('00025000', '00050000', cov) and
      (tree.Count = n + 1), Format('ok=%d reason=%s', [Ord(ok), reason]));
    if tree <> nil then
      tree.Free;
  end;
  cmp.Free;

  WriteLn(Format('TOPLAM PASS=%d FAIL=%d', [GPass, GFail]));
  if GFail > 0 then
    Halt(1);
end.
