program s30_storage;
{ SKILL30 §6: storage amplification olcumleri.

  100K satir, 4 ikincil indeksli tablo yuklenir; checkpoint sonrasi .odb ve
  .dix dosyalari ayristirilir: heap doluluk, ortalama kayit boyu, sayfa
  basligi, bos slot, slot dizini, indeks yaprak dolulugu, ulasilmayan COW
  sayfalari, WAL frame amplification, checkpoint sonrasi dosya boyu.
  Ardindan 10K UPDATE + checkpoint ile COW / buyume olculur. }
{$mode delphi}{$H+}
{$IFDEF UNIX}{$DEFINE USE_CTHREADS}{$ENDIF}
uses
  {$IFDEF USE_CTHREADS}cthreads,{$ENDIF}
  SysUtils, Classes, VDbTypes, VDbFactory, VDbBackendApi, VDbBackendV3,
  VDbPageEngine, VDbTable, VDbSql, VDbPageHeap, VDbPageStore, VDbPage;

type
  TParse = record
    HeapPages, FreePages, TrunkPages, OverflowPages: Int64;
    LiveKeys, LiveBytes, SlotDirBytes, EmptySlots, FragBytes, SlotCount: Int64;
    IdxFiles, IdxAllocPages, IdxReachablePages, IdxExtraPages: Int64;
    IdxLeafPages, IdxLeafKeys, IdxLeafCellBytes: Int64;
    IdxInternalPages, IdxHeight: Int64;
  end;

var
  GDir, GDb: string;

function FileBytes(const APath: string): Int64;
var
  f: TFileStream;
begin
  if not FileExists(APath) then Exit(0);
  f := TFileStream.Create(APath, fmOpenRead or fmShareDenyNone);
  try
    Result := f.Size;
  finally
    f.Free;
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
          WipeDir(d + sr.Name)
        else
          DeleteFile(d + sr.Name);
      end;
    until FindNext(sr) <> 0;
    FindClose(sr);
  end;
end;

function GetB(const P: array of Byte; AOff: Integer): Byte; inline;
begin
  Result := P[AOff];
end;

function GetW(const P: array of Byte; AOff: Integer): Word; inline;
begin
  Result := Word(P[AOff]) or (Word(P[AOff + 1]) shl 8);
end;

function GetL(const P: array of Byte; AOff: Integer): LongWord; inline;
begin
  Result := LongWord(P[AOff]) or (LongWord(P[AOff + 1]) shl 8) or
    (LongWord(P[AOff + 2]) shl 16) or (LongWord(P[AOff + 3]) shl 24);
end;

function GetI64(const P: array of Byte; AOff: Integer): Int64;
var
  lo, hi: LongWord;
begin
  lo := GetL(P, AOff);
  hi := GetL(P, AOff + 4);
  Result := Int64(lo) or (Int64(hi) shl 32);
end;

function ReadAt(F: TFileStream; AOff: Int64; var P: array of Byte): Boolean;
begin
  Result := False;
  if AOff < 0 then Exit;
  if AOff + Length(P) > F.Size then Exit;
  F.Position := AOff;
  if F.Read(P[0], Length(P)) <> Length(P) then Exit;
  Result := True;
end;

{ .odb heap sayfalari }
procedure ParseOdb(const APath: string; var R: TParse);
var
  f: TFileStream;
  buf: array[0..4095] of Byte;
  pc, p: LongWord;
  a: Int64;
  typ: Byte;
  sc, i: Integer;
  off, len: Word;
begin
  R.HeapPages := 0;
  R.FreePages := 0;
  R.TrunkPages := 0;
  R.OverflowPages := 0;
  R.LiveKeys := 0;
  R.LiveBytes := 0;
  R.SlotDirBytes := 0;
  R.EmptySlots := 0;
  R.FragBytes := 0;
  R.SlotCount := 0;
  f := TFileStream.Create(APath, fmOpenRead or fmShareDenyNone);
  try
    if not ReadAt(f, 0, buf) then Exit;
    { page 0 basliginda sayfa sayisi: VDB3 baslik sayfasi icin Store.Stats'tan
      alinir; dosya boyundan turet. }
    pc := LongWord(f.Size div 4096);
    for p := 1 to pc - 1 do
    begin
      a := Int64(p) * 4096;
      if not ReadAt(f, a, buf) then Break;
      if Word(buf[0]) or (Word(buf[1]) shl 8) <> VDB_PAGE_MAGIC then Continue;
      typ := buf[2];
      case typ of
        VDB_PAGE_HEAP:
          begin
            Inc(R.HeapPages);
            sc := GetW(buf, 8);
            Inc(R.SlotCount, sc);
            Inc(R.SlotDirBytes, sc * 4);
            Inc(R.FragBytes, GetW(buf, 14));
            for i := 0 to sc - 1 do
            begin
              off := GetW(buf, 24 + i * 4);
              len := GetW(buf, 24 + i * 4 + 2);
              if off = 0 then
                Inc(R.EmptySlots)
              else
              begin
                Inc(R.LiveKeys);
                Inc(R.LiveBytes, len);
              end;
            end;
          end;
        VDB_PAGE_FREE: Inc(R.FreePages);
        VDB_PAGE_FREETRUNK: Inc(R.TrunkPages);
        VDB_PAGE_OVERFLOW: Inc(R.OverflowPages);
      end;
    end;
  finally
    f.Free;
  end;
end;

{ .dix dosyalari: meta + kokten BFS + yaprak doluluk }
procedure ParseDix(const APath: string; var R: TParse);
var
  f: TFileStream;
  buf: array[0..4095] of Byte;
  m0, m1: array[0..4095] of Byte;
  ok0, ok1: Boolean;
  seq0, seq1, root, pc, height: Int64;
  useFirst: Boolean;
  mark: array of Boolean;
  stack: array of LongWord;
  sp, i, j, nk: Integer;
  pno: LongWord;
  typ: Byte;
  off, len: Word;
  child: LongWord;
  fileReach: Int64;
begin
  fileReach := 0;
  f := TFileStream.Create(APath, fmOpenRead or fmShareDenyNone);
  try
    ok0 := ReadAt(f, 0, m0) and (GetB(m0, 4) = 3) and
      (GetL(m0, 32) = LongWord($31584944)) and (GetL(m0, 40) = 4096);
    ok1 := ReadAt(f, 4096, m1) and (GetB(m1, 4) = 3) and
      (GetL(m1, 32) = LongWord($31584944)) and (GetL(m1, 40) = 4096);
    if not (ok0 or ok1) then Exit;
    useFirst := ok0 and (not ok1 or (GetI64(m0, 44) >= GetI64(m1, 44)));
    if useFirst then
    begin
      seq0 := GetI64(m0, 44);
      root := GetL(m0, 52);
      pc := GetL(m0, 56);
      height := GetW(m0, 60);
    end
    else
    begin
      seq0 := GetI64(m1, 44);
      root := GetL(m1, 52);
      pc := GetL(m1, 56);
      height := GetW(m1, 60);
    end;
    if (pc < 2) or (root < 2) or (root >= pc) then Exit;
    Inc(R.IdxFiles);
    Inc(R.IdxAllocPages, pc - 2);
    SetLength(mark, pc);
    for i := 0 to pc - 1 do mark[i] := False;
    SetLength(stack, 1024);
    sp := 1;
    stack[0] := LongWord(root);
    Inc(R.IdxHeight, height);
    while sp > 0 do
    begin
      Dec(sp);
      pno := stack[sp];
      if (pno < 2) or (pno >= pc) or mark[pno] then Continue;
      mark[pno] := True;
      Inc(R.IdxReachablePages);
      Inc(fileReach);
      if not ReadAt(f, Int64(pno) * 4096, buf) then Continue;
      typ := buf[4];
      if typ = 2 then
      begin
        Inc(R.IdxLeafPages);
        nk := GetW(buf, 6);
        Inc(R.IdxLeafKeys, nk);
        for j := 0 to nk - 1 do
        begin
          off := GetW(buf, 32 + j * 4);
          len := GetW(buf, 32 + j * 4 + 2);
          if (off <> 0) and (len <> 0) then
            Inc(R.IdxLeafCellBytes, len);
        end;
      end
      else if typ = 1 then
      begin
        Inc(R.IdxInternalPages);
        nk := GetW(buf, 6);
        for j := 0 to nk - 1 do
        begin
          off := GetW(buf, 32 + j * 4);
          if off = 0 then Continue;
          len := GetW(buf, 32 + j * 4 + 2);
          if len < 8 then Continue;
          child := GetL(buf, off + 4);
          if sp >= Length(stack) then SetLength(stack, sp * 2);
          stack[sp] := child;
          Inc(sp);
        end;
      end;
    end;
    R.IdxExtraPages := R.IdxExtraPages + ((pc - 2) - fileReach);
  finally
    f.Free;
  end;
end;

function ParseAll(const APath: string; out R: TParse): Int64;
var
  sr: TSearchRec;
  dir: string;
begin
  FillChar(R, SizeOf(R), 0);
  ParseOdb(APath, R);
  dir := ExtractFileDir(APath);
  if FindFirst(IncludeTrailingPathDelimiter(dir) + 'vdbidx_*.dix', faAnyFile, sr) = 0 then
  begin
    repeat
      if (sr.Attr and faDirectory) = 0 then
        ParseDix(IncludeTrailingPathDelimiter(dir) + sr.Name, R);
    until FindNext(sr) <> 0;
    FindClose(sr);
  end;
  Result := 0;
end;

function SumDixBytes(const ADir: string): Int64;
var
  sr: TSearchRec;
begin
  Result := 0;
  if FindFirst(IncludeTrailingPathDelimiter(ADir) + 'vdbidx_*.dix', faAnyFile, sr) = 0 then
  begin
    repeat
      if (sr.Attr and faDirectory) = 0 then
        Inc(Result, FileBytes(IncludeTrailingPathDelimiter(ADir) + sr.Name));
    until FindNext(sr) <> 0;
    FindClose(sr);
  end;
end;

procedure Emit(const P: string; const R: TParse; const ADb: string;
  AWalWritten, AWalFrames, AWalFsync: Int64;
  const AUserBytes: Int64);
var
  dbB, walB, dixB, used: Int64;
  fill, leafFill, avgCell: Double;
begin
  dbB := FileBytes(ADb);
  walB := FileBytes(ADb + '.wal');
  dixB := SumDixBytes(ExtractFileDir(ADb));
  if R.HeapPages > 0 then
    fill := (R.HeapPages * 24 + R.SlotDirBytes + R.LiveBytes) /
      (R.HeapPages * 4092.0) * 100.0
  else
    fill := 0;
  if R.IdxLeafPages > 0 then
    leafFill := (R.IdxLeafPages * 32 + R.IdxLeafKeys * 4 + R.IdxLeafCellBytes) /
      (R.IdxLeafPages * 4096.0) * 100.0
  else
    leafFill := 0;
  if R.LiveKeys > 0 then avgCell := R.LiveBytes / R.LiveKeys else avgCell := 0;
  used := R.HeapPages * 4092 + R.OverflowPages * 4092;
  WriteLn(P + '_HEAP_PAGES=' + IntToStr(R.HeapPages));
  WriteLn(P + '_HEAP_FREE_PAGES=' + IntToStr(R.FreePages));
  WriteLn(P + '_HEAP_TRUNK_PAGES=' + IntToStr(R.TrunkPages));
  WriteLn(P + '_HEAP_OVERFLOW_PAGES=' + IntToStr(R.OverflowPages));
  WriteLn(P + '_HEAP_LIVE_KEYS=' + IntToStr(R.LiveKeys));
  WriteLn(P + '_HEAP_LIVE_BYTES=' + IntToStr(R.LiveBytes));
  WriteLn(P + '_HEAP_AVG_CELL_BYTES=' + Format('%.2f', [avgCell]));
  WriteLn(P + '_HEAP_AVG_VALUE_BYTES=' + Format('%.2f', [(R.LiveBytes - R.LiveKeys * 12) / R.LiveKeys]));
  WriteLn(P + '_HEAP_USER_BYTES=' + IntToStr(AUserBytes));
  WriteLn(P + '_HEAP_PAGE_HEADER_BYTES=' + IntToStr(R.HeapPages * 24));
  WriteLn(P + '_HEAP_SLOT_DIR_BYTES=' + IntToStr(R.SlotDirBytes));
  WriteLn(P + '_HEAP_SLOTS=' + IntToStr(R.SlotCount));
  WriteLn(P + '_HEAP_EMPTY_SLOTS=' + IntToStr(R.EmptySlots));
  WriteLn(P + '_HEAP_FRAG_BYTES=' + IntToStr(R.FragBytes));
  WriteLn(P + '_HEAP_FILL_PCT=' + Format('%.2f', [fill]));
  WriteLn(P + '_IDX_FILES=' + IntToStr(R.IdxFiles));
  WriteLn(P + '_IDX_ALLOC_PAGES=' + IntToStr(R.IdxAllocPages));
  WriteLn(P + '_IDX_REACHABLE_PAGES=' + IntToStr(R.IdxReachablePages));
  WriteLn(P + '_IDX_EXTRA_PAGES=' + IntToStr(R.IdxExtraPages));
  WriteLn(P + '_IDX_LEAF_PAGES=' + IntToStr(R.IdxLeafPages));
  WriteLn(P + '_IDX_LEAF_KEYS=' + IntToStr(R.IdxLeafKeys));
  WriteLn(P + '_IDX_LEAF_CELL_BYTES=' + IntToStr(R.IdxLeafCellBytes));
  WriteLn(P + '_IDX_LEAF_FILL_PCT=' + Format('%.2f', [leafFill]));
  WriteLn(P + '_IDX_INTERNAL_PAGES=' + IntToStr(R.IdxInternalPages));
  WriteLn(P + '_IDX_HEIGHT_SUM=' + IntToStr(R.IdxHeight));
  WriteLn(P + '_DB_BYTES=' + IntToStr(dbB));
  WriteLn(P + '_DIX_BYTES=' + IntToStr(dixB));
  WriteLn(P + '_WAL_FILE_BYTES=' + IntToStr(walB));
  WriteLn(P + '_WAL_WRITTEN_BYTES=' + IntToStr(AWalWritten));
  WriteLn(P + '_WAL_FRAMES=' + IntToStr(AWalFrames));
  WriteLn(P + '_WAL_FSYNCS=' + IntToStr(AWalFsync));
  if R.LiveBytes > 0 then
    WriteLn(P + '_WAL_FRAME_AMP=' +
      Format('%.2f', [(AWalFrames * 4096.0) / R.LiveBytes]))
  else
    WriteLn(P + '_WAL_FRAME_AMP=0');
  if used > 0 then
    WriteLn(P + '_DB_AMP=' + Format('%.2f', [(dbB + dixB) / used]))
  else
    WriteLn(P + '_DB_AMP=0');
end;

function BatchSql(const ABase: Int64): string;
var
  j: Integer;
  i: Int64;
  rows: string;
begin
  rows := '';
  for j := 0 to 99 do
  begin
    i := ABase + j;
    if j > 0 then rows := rows + ',';
    rows := rows + Format('(%d,%d,%d,''row-%d'',%d,%d)',
      [i, i mod 10, i, i, i mod 7, i mod 5]);
  end;
  Result := 'INSERT INTO bench (id, grp, val, txt, c3, c4) VALUES ' + rows;
end;

procedure Exec1(Sq: TVSql; const ASql: string);
var
  r: TSqlResult;
begin
  r := Sq.Exec(ASql);
end;

var
  Be: IVdbBackend;
  Tb: TVTableDb;
  Sq: TVSql;
  Eng: TVdbPageEngine;
  R: TParse;
  base: Int64;
  UserBytes: Int64;
  w0, w1, f0, f1, s0, s1: Int64;
  t0, t1: Int64;
begin
  GDir := ExtractFilePath(ParamStr(0)) + 'tmp';
  WipeDir(GDir);
  GDb := IncludeTrailingPathDelimiter(GDir) + 'st.odb';
  VdbOpen(GDb, Be, True, False);
  Be.DurableOnFlush := True;
  Eng := (Be as TVdbBackendV3).Engine;
  Tb := TVTableDb.CreateBackend(Be);
  Tb.Open(GDir);
  Sq := TVSql.Create(Tb);
  Exec1(Sq, 'CREATE TABLE bench (id INTEGER PRIMARY KEY, grp INTEGER, val INTEGER, txt TEXT, c3 INTEGER, c4 INTEGER)');
  Exec1(Sq, 'CREATE INDEX ix_grp ON bench(grp)');
  Exec1(Sq, 'CREATE INDEX ix_val ON bench(val)');
  Exec1(Sq, 'CREATE INDEX ix_txt ON bench(txt)');
  Exec1(Sq, 'CREATE INDEX ix_c3 ON bench(c3)');

  UserBytes := 0;
  base := 0;
  while base < 100000 do
  begin
    UserBytes := UserBytes + 100 * (Length(Format('row-%d', [base])));
    Inc(base, 100);
  end;

  t0 := GetTickCount64;
  Exec1(Sq, 'BEGIN');
  base := 0;
  while base < 100000 do
  begin
    Exec1(Sq, BatchSql(base));
    Inc(base, 100);
  end;
  Exec1(Sq, 'COMMIT');
  t1 := GetTickCount64;
  WriteLn('LOAD_ELAPSED_MS=' + IntToStr(t1 - t0));
  Eng.Checkpoint(True);
  w0 := Eng.Wal.TotalBytesWritten;
  f0 := Eng.Wal.TotalFramesWritten;
  s0 := Eng.Wal.TotalFsyncCount;
  WriteLn('LOAD_CHECKPOINT_COUNT=' + IntToStr(Eng.CheckpointCount));
  WriteLn('LOAD_CHECKPOINT_US=' + IntToStr(Eng.CheckpointTotalUs));
  Sq.Free;
  Tb.Free;
  Be := nil;

  ParseAll(GDb, R);
  Emit('LOAD', R, GDb, w0, f0, s0, UserBytes);

  { 10K UPDATE + checkpoint: COW ek sayfa ve dosya boyu }
  VdbOpen(GDb, Be, False, False);
  Be.DurableOnFlush := True;
  Eng := (Be as TVdbBackendV3).Engine;
  Tb := TVTableDb.CreateBackend(Be);
  Tb.Open(GDir);
  Sq := TVSql.Create(Tb);
  t0 := GetTickCount64;
  Exec1(Sq, 'BEGIN');
  Exec1(Sq, 'UPDATE bench SET val = val + 1 WHERE id BETWEEN 33333 AND 43332');
  Exec1(Sq, 'COMMIT');
  t1 := GetTickCount64;
  WriteLn('UPD_ELAPSED_MS=' + IntToStr(t1 - t0));
  Eng.Checkpoint(True);
  w1 := Eng.Wal.TotalBytesWritten;
  f1 := Eng.Wal.TotalFramesWritten;
  s1 := Eng.Wal.TotalFsyncCount;
  WriteLn('UPD_CHECKPOINT_COUNT=' + IntToStr(Eng.CheckpointCount));
  WriteLn('UPD_CHECKPOINT_US=' + IntToStr(Eng.CheckpointTotalUs));
  Sq.Free;
  Tb.Free;
  Be := nil;
  ParseAll(GDb, R);
  Emit('UPD', R, GDb, w1, f1, s1, UserBytes);

  { 1000 satir TEXT buyutme: heap bolunmesi + indeks COW/yeniden dagitim }
  VdbOpen(GDb, Be, False, False);
  Be.DurableOnFlush := True;
  Eng := (Be as TVdbBackendV3).Engine;
  Tb := TVTableDb.CreateBackend(Be);
  Tb.Open(GDir);
  Sq := TVSql.Create(Tb);
  t0 := GetTickCount64;
  Exec1(Sq, 'BEGIN');
  Exec1(Sq, 'UPDATE bench SET txt = txt || ''-0123456789abcdef0123456789abcdef'' WHERE id BETWEEN 1000 AND 1999');
  Exec1(Sq, 'COMMIT');
  Exec1(Sq, 'BEGIN');
  Exec1(Sq, 'DELETE FROM bench WHERE id BETWEEN 50000 AND 54999');
  Exec1(Sq, 'COMMIT');
  t1 := GetTickCount64;
  WriteLn('COW_ELAPSED_MS=' + IntToStr(t1 - t0));
  Eng.Checkpoint(True);
  w1 := Eng.Wal.TotalBytesWritten;
  f1 := Eng.Wal.TotalFramesWritten;
  s1 := Eng.Wal.TotalFsyncCount;
  WriteLn('COW_CHECKPOINT_COUNT=' + IntToStr(Eng.CheckpointCount));
  WriteLn('COW_CHECKPOINT_US=' + IntToStr(Eng.CheckpointTotalUs));
  Sq.Free;
  Tb.Free;
  Be := nil;
  ParseAll(GDb, R);
  Emit('COW', R, GDb, w1, f1, s1, UserBytes);
end.
