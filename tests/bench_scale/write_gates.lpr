{ SKILL24 Tur A: VDB yazma kabul kapilari (write_gates.py tarafindan
  workload/tekrar basina ayri surecte cagrilir). Tek bir taze DB acar,
  workload'a gore tabloyu kurar (gerekirse N satiri tek tx ile doldurur),
  yalniz olculen bolumu zamanlar ve KEY=VALUE satirlari basar. Hata
  durumunda sifirdan farkli cikis kodu doner. }
{$mode delphi}{$H+}

uses
  {$IFDEF UNIX}cthreads, BaseUnix,{$ENDIF}
  {$IFDEF MSWINDOWS}Windows,{$ENDIF}
  SysUtils, Classes,
  VDbTypes, VDbFactory, VDbBackendApi, VDbBackendV3, VDbPageEngine,
  VDbPageWal, VDbTable, VDbSql, VDbDiskIdx;

{$IFDEF UNIX}
const
  CLOCK_MONOTONIC = 1;
function clock_gettime(clk_id: LongInt; tp: Pointer): LongInt; cdecl; external 'c';
{$ENDIF}

var
  GDb, GWork: string;
  GN: Int64;
  GDurable: Boolean;
  GExtra, GExtra2: Int64;

function NowUs: Int64;
{$IFDEF MSWINDOWS}
var
  f, t: Int64;
{$ELSE}
var
  ts: record
    sec: Int64;
    nsec: Int64;
  end;
{$ENDIF}
begin
{$IFDEF MSWINDOWS}
  QueryPerformanceFrequency(f);
  QueryPerformanceCounter(t);
  Result := (t * 1000000) div f;
{$ELSE}
  if clock_gettime(CLOCK_MONOTONIC, @ts) <> 0 then Exit(0);
  Result := Int64(ts.sec) * 1000000 + Int64(ts.nsec) div 1000;
{$ENDIF}
end;

function FileBytes(const APath: string): Int64;
var
  sr: TSearchRec;
begin
  Result := 0;
  { DB dosyasi VDB tarafindan acikken Windows'ta Reset paylasim
    hatasi verir; FindFirst acik dosyada da boyutu okur. }
  if FindFirst(APath, faAnyFile, sr) = 0 then
  begin
    Result := sr.Size;
    FindClose(sr);
  end;
end;

procedure WipeDb(const APath: string);
var
  cand: array[0..3] of string;
  i: Integer;
begin
  cand[0] := APath;
  cand[1] := APath + '.log';
  cand[2] := APath + '.bak';
  cand[3] := APath + '.wal';
  for i := 0 to High(cand) do
    if FileExists(cand[i]) then DeleteFile(cand[i]);
end;

function Exec1(Sq: TVSql; const ASql: string): TSqlResult;
begin
  Result := Sq.Exec(ASql);
end;

function Scalar(Sq: TVSql; const ASql: string): string;
var
  r: TSqlResult;
begin
  r := Sq.Exec(ASql);
  if Length(r.Rows) = 0 then Exit('');
  Result := r.Rows[0][0];
end;

{ SKILL26 P0: gercek SUM/MIN/MAX ve deterministik checksum. Checksum, iki
  motorun AYNI veriyi tuttugunu kanitlar: id sirali, 10K'lik PK araligi
  basina satir basina "id|grp|val|txt\n" (pkonly: grp=0, txt bos) uzerinden
  FNV-1a 64-bit. Python tarafi birebir ayni algoritmayi uygular. }
const
  FNV_OFFSET: QWord = QWord($CBF29CE484222325);
  FNV_PRIME: QWord = QWord(1099511628211);

function FnvUpdate(AHash: QWord; const S: string): QWord;
var
  j: Integer;
begin
  Result := AHash;
  for j := 1 to Length(S) do
    Result := (Result xor QWord(Ord(S[j]))) * FNV_PRIME;
end;

function ChecksumTable(Sq: TVSql; const Kind: string; N: Int64): QWord;
var
  h: QWord;
  a, b: Int64;
  i: Integer;
  idv, grpv, valv: Int64;
  r: TSqlResult;
  line: string;
begin
  h := FNV_OFFSET;
  a := 0;
  while a < N do
  begin
    b := a + 9999;
    if b >= N then b := N - 1;
    if Kind = 'pkonly' then
      r := Sq.Exec(Format('SELECT id, val FROM bench WHERE id BETWEEN %d AND %d ORDER BY id', [a, b]))
    else
      r := Sq.Exec(Format('SELECT id, grp, val, txt FROM bench WHERE id BETWEEN %d AND %d ORDER BY id', [a, b]));
    for i := 0 to High(r.Rows) do
    begin
      idv := StrToInt64Def(r.Rows[i][0], 0);
      if Kind = 'pkonly' then
      begin
        grpv := 0;
        valv := StrToInt64Def(r.Rows[i][1], 0);
        line := Format('%d|%d|%d|'#10, [idv, grpv, valv]);
      end
      else
      begin
        grpv := StrToInt64Def(r.Rows[i][1], 0);
        valv := StrToInt64Def(r.Rows[i][2], 0);
        line := Format('%d|%d|%d|%s'#10, [idv, grpv, valv, r.Rows[i][3]]);
      end;
      h := FnvUpdate(h, line);
    end;
    a := b + 1;
  end;
  Result := h;
end;

type
  TMetricSnap = record
    CommitCount, CommitUs, CommitWalUs, CommitFrames: Int64;
    CheckpointCount, CheckpointUs: Int64;
    WalBytesWritten, WalFramesWritten: Int64;
    FsyncCount, FsyncUs, AwaitUs: Int64;
  end;

function TakeSnap(Eng: TVdbPageEngine): TMetricSnap;
begin
  Result.CommitCount := Eng.CommitCount;
  Result.CommitUs := Eng.CommitTotalUs;
  Result.CommitWalUs := Eng.CommitWalUs;
  Result.CommitFrames := Eng.CommitFramesWritten;
  Result.CheckpointCount := Eng.CheckpointCount;
  Result.CheckpointUs := Eng.CheckpointTotalUs;
  Result.WalBytesWritten := Eng.Wal.TotalBytesWritten;
  Result.WalFramesWritten := Eng.Wal.TotalFramesWritten;
  Result.FsyncCount := Eng.Wal.TotalFsyncCount;
  Result.FsyncUs := Eng.Wal.TotalFsyncUs;
  Result.AwaitUs := Eng.AwaitDurableUs;
end;

function BatchSql(const Kind: string; ABase: Int64): string;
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
    if Kind = 'pkonly' then
      rows := rows + Format('(%d,%d)', [i, i])
    else
      rows := rows + Format('(%d,%d,%d,''row-%d'')', [i, i mod 10, i, i]);
  end;
  if Kind = 'pkonly' then
    Result := 'INSERT INTO bench (id, val) VALUES ' + rows
  else
    Result := 'INSERT INTO bench (id, grp, val, txt) VALUES ' + rows;
end;

procedure Prefill(Sq: TVSql; const Kind: string; Count: Int64);
var
  base: Int64;
begin
  Exec1(Sq, 'BEGIN');
  base := 0;
  while base < Count do
  begin
    Exec1(Sq, BatchSql(Kind, base));
    Inc(base, 100);
  end;
  Exec1(Sq, 'COMMIT');
end;

{ SKILL30 §1/§2: 0..4 ikincil indeksli tablo. }
procedure SetupSchemaMulti(Sq: TVSql; ANIdx: Integer);
var
  j: Integer;
begin
  Exec1(Sq, 'CREATE TABLE bench (id INTEGER PRIMARY KEY, grp INTEGER, val INTEGER, txt TEXT, c3 INTEGER, c4 INTEGER)');
  if ANIdx >= 1 then Exec1(Sq, 'CREATE INDEX ix_grp ON bench(grp)');
  if ANIdx >= 2 then Exec1(Sq, 'CREATE INDEX ix_val ON bench(val)');
  if ANIdx >= 3 then Exec1(Sq, 'CREATE INDEX ix_txt ON bench(txt)');
  if ANIdx >= 4 then Exec1(Sq, 'CREATE INDEX ix_c3 ON bench(c3)');
  j := ANIdx;
  if j < 0 then j := 0;
end;

function BatchSqlMulti(ABase: Int64): string;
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

procedure PrefillMulti(Sq: TVSql; Count: Int64);
var
  base: Int64;
begin
  Exec1(Sq, 'BEGIN');
  base := 0;
  while base < Count do
  begin
    Exec1(Sq, BatchSqlMulti(base));
    Inc(base, 100);
  end;
  Exec1(Sq, 'COMMIT');
end;

procedure SetupSchema(Sq: TVSql; const Kind: string);
begin
  if Kind = 'pkonly' then
    Exec1(Sq, 'CREATE TABLE bench (id INTEGER PRIMARY KEY, val INTEGER)')
  else
    Exec1(Sq, 'CREATE TABLE bench (id INTEGER PRIMARY KEY, grp INTEGER, val INTEGER, txt TEXT)');
  if Kind = 'idx' then
  begin
    Exec1(Sq, 'CREATE INDEX ix_bench_grp ON bench(grp)');
    Exec1(Sq, 'CREATE INDEX ix_bench_val ON bench(val)');
  end;
end;

var
  Be: IVdbBackend;
  Tb: TVTableDb;
  Sq: TVSql;
  t0, t1: Int64;
  base, lo, i: Int64;
  j, k: Integer;
  rows, kind: string;
  stmts: TStringList;
  cnt, sum, sumGrp, minVal, maxVal, minId, maxId: Int64;
  dbBytes, walBytes, txCount, ops: Int64;
  walEnv: string;
  walMax: Int64;
  checksum: QWord;
  probe, kindName: string;
  Eng: TVdbPageEngine;
  snap0, snap1: TMetricSnap;
  dbPath, dir: string;
  idxD0, idxM0, idxD1, idxM1: Int64;
  delPi, delLo, delCnt2: Int64;
  st: string;
  j2, nIdx: Integer;
  stop, chunkStmts: Integer;
begin
  if ParamCount < 4 then
  begin
    WriteLn(ErrOutput, 'kullanim: write_gates <db> <workload> <N> <durable 0|1> [extra]');
    Halt(2);
  end;
  GDb := ParamStr(1);
  GWork := LowerCase(ParamStr(2));
  GN := StrToInt64(ParamStr(3));
  GDurable := ParamStr(4) <> '0';
  GExtra := 0;
  if ParamCount >= 5 then GExtra := StrToInt64(ParamStr(5));
  GExtra2 := 0;
  if ParamCount >= 6 then GExtra2 := StrToInt64(ParamStr(6));
  dir := ExtractFileDir(GDb);
  if dir <> '' then ForceDirectories(dir);
  WipeDb(GDb);

  VdbOpen(GDb, Be, True, False);
  Be.DurableOnFlush := GDurable;
  { SKILL33 Sira 3: yalniz olcum amacli WAL boyu tavani ayari. DurableOnFlush
    ve diger kalicilik ayarlarina DOKUNMAZ; bos birakilirsa uretim varsayilani
    (backend VDB_WAL_MAX_BYTES) korunur. }
  walEnv := Trim(GetEnvironmentVariable('VDB_BENCH_WAL_MAX_BYTES'));
  if walEnv <> '' then
  begin
    if not TryStrToInt64(walEnv, walMax) then
    begin
      WriteLn(ErrOutput, 'gecersiz VDB_BENCH_WAL_MAX_BYTES: ', walEnv);
      Halt(2);
    end;
    (Be as TVdbBackendV3).WalMaxBytes := walMax;
  end;
  Eng := (Be as TVdbBackendV3).Engine;
  Tb := TVTableDb.CreateBackend(Be);
  Sq := nil;
  txCount := 0;
  ops := 0;
  try
    Tb.Open(dir);
    Sq := TVSql.Create(Tb);

    kind := 'std';
    if (GWork = 'bulk_pkonly') or (GWork = 'bulk_pkonly_chunk1m') then kind := 'pkonly';
    if (GWork = 'bulk_idx') or (GWork = 'bulk_idx_1000') or
       (GWork = 'update_indexed') or (GWork = 'update_unindexed') or
       (GWork = 'update_indexed_100k') or (GWork = 'update_unindexed_100k') or
       (GWork = 'range_delete_idx_500') or (GWork = 'range_delete_idx_10k') or
       (GWork = 'range_delete_idx_100k') then kind := 'idx';

    if (GWork = 'bulk_insert') or (GWork = 'bulk_1000') or
       (GWork = 'bulk_pkonly') or (GWork = 'bulk_pkonly_chunk1m') or
       (GWork = 'bulk_idx') or (GWork = 'bulk_idx_1000') then
    begin
      SetupSchema(Sq, kind);
      { SQL metni uretimi olcum disinda: iki motorda da parser+storage
        maliyeti olculur, string kurma maliyeti degil. }
      stmts := TStringList.Create;
      try
        if (GWork = 'bulk_1000') or (GWork = 'bulk_idx_1000') then
        begin
          base := 0;
          while base < GN do
          begin
            rows := '';
            for j := 0 to 999 do
            begin
              i := base + j;
              if i >= GN then Break;
              if j > 0 then rows := rows + ',';
              if kind = 'pkonly' then
                rows := rows + Format('(%d,%d)', [i, i])
              else
                rows := rows + Format('(%d,%d,%d,''row-%d'')', [i, i mod 10, i, i]);
            end;
            if kind = 'pkonly' then
              stmts.Add('INSERT INTO bench (id, val) VALUES ' + rows)
            else
              stmts.Add('INSERT INTO bench (id, grp, val, txt) VALUES ' + rows);
            Inc(base, 1000);
          end;
        end
        else
        begin
          base := 0;
          while base < GN do
          begin
            stmts.Add(BatchSql(kind, base));
            Inc(base, 100);
          end;
        end;
        snap0 := TakeSnap(Eng);
        t0 := NowUs;
        if GWork = 'bulk_pkonly_chunk1m' then
        begin
          chunkStmts := 1000000 div 100;
          base := 0;
          while base < stmts.Count do
          begin
            Exec1(Sq, 'BEGIN');
            stop := Integer(base) + chunkStmts - 1;
            if stop >= stmts.Count then stop := stmts.Count - 1;
            for k := Integer(base) to stop do
              Exec1(Sq, stmts[k]);
            Exec1(Sq, 'COMMIT');
            Inc(txCount);
            Inc(base, chunkStmts);
          end;
        end
        else
        begin
          Exec1(Sq, 'BEGIN');
          for k := 0 to stmts.Count - 1 do
            Exec1(Sq, stmts[k]);
          Exec1(Sq, 'COMMIT');
          txCount := 1;
        end;
        t1 := NowUs;
      finally
        stmts.Free;
      end;
      ops := GN;
    end
    else if GWork = 'autocommit_insert' then
    begin
      SetupSchema(Sq, kind);
      stmts := TStringList.Create;
      try
        for k := 0 to Integer(GN) - 1 do
        begin
          i := k;
          if kind = 'pkonly' then
            stmts.Add(Format('INSERT INTO bench (id, val) VALUES (%d,%d)', [i, i]))
          else
            stmts.Add(Format('INSERT INTO bench (id, grp, val, txt) VALUES (%d,%d,%d,''row-%d'')',
              [i, i mod 10, i, i]));
        end;
        snap0 := TakeSnap(Eng);
        t0 := NowUs;
        for k := 0 to stmts.Count - 1 do
          Exec1(Sq, stmts[k]);
        t1 := NowUs;
      finally
        stmts.Free;
      end;
      ops := GN;
      txCount := GN;
    end
    else if (GWork = 'point_delete') or (GWork = 'point_delete_tx') then
    begin
      SetupSchema(Sq, kind);
      Prefill(Sq, kind, GN);
      stmts := TStringList.Create;
      try
        for k := 0 to 199 do
          stmts.Add(Format('DELETE FROM bench WHERE id = %d', [3 + k * 7]));
        if GWork = 'point_delete_tx' then Exec1(Sq, 'BEGIN');
        snap0 := TakeSnap(Eng);
        t0 := NowUs;
        for k := 0 to stmts.Count - 1 do
          Exec1(Sq, stmts[k]);
        if GWork = 'point_delete_tx' then Exec1(Sq, 'COMMIT');
        t1 := NowUs;
      finally
        stmts.Free;
      end;
      ops := 200;
      if GWork = 'point_delete_tx' then txCount := 1 else txCount := 200;
    end
    else if (GWork = 'range_delete_500') or (GWork = 'range_delete_10k') or
            (GWork = 'range_delete_100k') or
            (GWork = 'range_delete_idx_500') or
            (GWork = 'range_delete_idx_10k') or
            (GWork = 'range_delete_idx_100k') then
    begin
      SetupSchema(Sq, kind);
      Prefill(Sq, kind, GN);
      lo := GN div 3;
      if (GWork = 'range_delete_500') or
         (GWork = 'range_delete_idx_500') then ops := 500
      else if (GWork = 'range_delete_10k') or
              (GWork = 'range_delete_idx_10k') then ops := 10000
      else ops := 100000;
      snap0 := TakeSnap(Eng);
      t0 := NowUs;
      Exec1(Sq, 'BEGIN');
      Exec1(Sq, Format('DELETE FROM bench WHERE id BETWEEN %d AND %d',
        [lo, lo + ops - 1]));
      Exec1(Sq, 'COMMIT');
      t1 := NowUs;
      txCount := 1;
    end
    else if (GWork = 'update_10k') or (GWork = 'update_100k') or
            (GWork = 'update_10k_autocommit') then
    begin
      SetupSchema(Sq, kind);
      Prefill(Sq, kind, GN);
      lo := GN div 3;
      if GWork = 'update_100k' then ops := 100000 else ops := 10000;
      snap0 := TakeSnap(Eng);
      t0 := NowUs;
      if GWork <> 'update_10k_autocommit' then
      begin
        Exec1(Sq, 'BEGIN');
        Exec1(Sq, Format('UPDATE bench SET val = val + 1 WHERE id BETWEEN %d AND %d',
          [lo, lo + ops - 1]));
        Exec1(Sq, 'COMMIT');
        txCount := 1;
      end
      else
      begin
        stmts := TStringList.Create;
        try
          for k := 0 to 9999 do
            stmts.Add(Format('UPDATE bench SET val = val + 1 WHERE id = %d', [lo + k]));
          snap0 := TakeSnap(Eng);
          t0 := NowUs;
          for k := 0 to stmts.Count - 1 do
            Exec1(Sq, stmts[k]);
          t1 := NowUs;
        finally
          stmts.Free;
        end;
        txCount := 10000;
      end;
      if GWork <> 'update_10k_autocommit' then t1 := NowUs;
    end
    else if (GWork = 'update_indexed') or (GWork = 'update_unindexed') or
            (GWork = 'update_indexed_100k') or (GWork = 'update_unindexed_100k') then
    begin
      SetupSchema(Sq, 'idx');
      Prefill(Sq, 'idx', GN);
      snap0 := TakeSnap(Eng);
      t0 := NowUs;
      Exec1(Sq, 'BEGIN');
      if GWork = 'update_indexed' then
        Exec1(Sq, 'UPDATE bench SET grp = grp + 1 WHERE grp = 3')
      else if GWork = 'update_indexed_100k' then
        Exec1(Sq, 'UPDATE bench SET grp = grp + 1 WHERE grp >= 0')
      else if GWork = 'update_unindexed' then
        Exec1(Sq, 'UPDATE bench SET txt = ''upd'' WHERE grp = 3')
      else
        Exec1(Sq, 'UPDATE bench SET txt = ''upd'' WHERE grp >= 0');
      Exec1(Sq, 'COMMIT');
      t1 := NowUs;
      if (GWork = 'update_indexed_100k') or (GWork = 'update_unindexed_100k') then
        ops := GN
      else
        ops := GN div 10;
      txCount := 1;
    end
    else if (GWork = 'delete_idx') then
    begin
      nIdx := Integer(GExtra);
      delCnt2 := GExtra2;
      SetupSchemaMulti(Sq, nIdx);
      PrefillMulti(Sq, GN);
      delLo := GN div 3;
      VDbDixSyncReset;
      snap0 := TakeSnap(Eng);
      VDbDixSyncCounters(idxD0, idxM0);
      t0 := NowUs;
      Exec1(Sq, 'BEGIN');
      Exec1(Sq, Format('DELETE FROM bench WHERE id BETWEEN %d AND %d',
        [delLo, delLo + delCnt2 - 1]));
      Exec1(Sq, 'COMMIT');
      t1 := NowUs;
      VDbDixSyncCounters(idxD1, idxM1);
      ops := delCnt2;
      txCount := 1;
    end
    else if (GWork = 'point_tx_multi') or (GWork = 'point_auto_multi') then
    begin
      nIdx := Integer(GExtra);
      delCnt2 := GExtra2;
      SetupSchemaMulti(Sq, nIdx);
      PrefillMulti(Sq, GN);
      stmts := TStringList.Create;
      try
        for k := 0 to Integer(delCnt2) - 1 do
          stmts.Add(Format('DELETE FROM bench WHERE id = %d', [3 + k * 7]));
        VDbDixSyncReset;
        snap0 := TakeSnap(Eng);
        VDbDixSyncCounters(idxD0, idxM0);
        t0 := NowUs;
        if GWork = 'point_tx_multi' then Exec1(Sq, 'BEGIN');
        for k := 0 to stmts.Count - 1 do
          Exec1(Sq, stmts[k]);
        if GWork = 'point_tx_multi' then Exec1(Sq, 'COMMIT');
        t1 := NowUs;
        VDbDixSyncCounters(idxD1, idxM1);
      finally
        stmts.Free;
      end;
      ops := delCnt2;
      if GWork = 'point_tx_multi' then txCount := 1 else txCount := delCnt2;
    end
    else
    begin
      WriteLn(ErrOutput, 'bilinmeyen workload: ', GWork);
      Halt(2);
    end;

    snap1 := TakeSnap(Eng);
    { SKILL26 P0: veri dogrulamasi tamamen zaman olcumunun DISINDADIR. }
    cnt := StrToInt64Def(Scalar(Sq, 'SELECT COUNT(*) FROM bench'), 0);
    sum := StrToInt64Def(Scalar(Sq, 'SELECT SUM(val) FROM bench'), 0);
    minVal := StrToInt64Def(Scalar(Sq, 'SELECT MIN(val) FROM bench'), 0);
    maxVal := StrToInt64Def(Scalar(Sq, 'SELECT MAX(val) FROM bench'), 0);
    minId := StrToInt64Def(Scalar(Sq, 'SELECT MIN(id) FROM bench'), 0);
    maxId := StrToInt64Def(Scalar(Sq, 'SELECT MAX(id) FROM bench'), 0);
    if kind = 'pkonly' then
      sumGrp := 0
    else
      sumGrp := StrToInt64Def(Scalar(Sq, 'SELECT SUM(grp) FROM bench'), 0);
    checksum := ChecksumTable(Sq, kind, GN);
    probe := Scalar(Sq, Format('SELECT val FROM bench WHERE id = %d', [GN div 2])) + '|' +
      Scalar(Sq, Format('SELECT val FROM bench WHERE id = %d', [GN - 1])) + '|' +
      Scalar(Sq, 'SELECT val FROM bench WHERE id = 1');
    dbBytes := FileBytes(GDb);
    walBytes := FileBytes(GDb + '.wal');
    WriteLn('ELAPSED_US=', t1 - t0);
    WriteLn('OPS=', ops);
    WriteLn('TX=', txCount);
    WriteLn('COUNT=', cnt);
    WriteLn('SUM=', sum);
    WriteLn('SUM_GRP=', sumGrp);
    WriteLn('MIN_VAL=', minVal);
    WriteLn('MAX_VAL=', maxVal);
    WriteLn('MIN_ID=', minId);
    WriteLn('MAX_ID=', maxId);
    WriteLn('CHECKSUM=', checksum);
    WriteLn('PROBE=', probe);
    WriteLn('DB_BYTES=', dbBytes);
    WriteLn('WAL_BYTES=', walBytes);
    WriteLn('WAL_BYTES_WRITTEN=', snap1.WalBytesWritten - snap0.WalBytesWritten);
    WriteLn('WAL_FRAMES_WRITTEN=', snap1.WalFramesWritten - snap0.WalFramesWritten);
    WriteLn('FSYNC_COUNT=', snap1.FsyncCount - snap0.FsyncCount);
    WriteLn('FSYNC_US=', snap1.FsyncUs - snap0.FsyncUs);
    WriteLn('DIRTY_PAGES=', snap1.CommitFrames - snap0.CommitFrames);
    WriteLn('COMMIT_COUNT=', snap1.CommitCount - snap0.CommitCount);
    WriteLn('COMMIT_US=', snap1.CommitUs - snap0.CommitUs);
    WriteLn('COMMIT_WAL_US=', snap1.CommitWalUs - snap0.CommitWalUs);
    WriteLn('AWAIT_US=', snap1.AwaitUs - snap0.AwaitUs);
    WriteLn('CHECKPOINT_COUNT=', snap1.CheckpointCount - snap0.CheckpointCount);
    WriteLn('CHECKPOINT_US=', snap1.CheckpointUs - snap0.CheckpointUs);
    if (GWork = 'delete_idx') or (GWork = 'point_tx_multi') or
       (GWork = 'point_auto_multi') then
    begin
      WriteLn('IDX_FSYNC_DATA=', idxD1 - idxD0);
      WriteLn('IDX_FSYNC_META=', idxM1 - idxM0);
    end;
  finally
    Sq.Free;
    Tb.Free;
    Be := nil;
  end;
end.
