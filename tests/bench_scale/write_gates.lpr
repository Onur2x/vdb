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
  VDbTypes, VDbFactory, VDbBackendApi, VDbBackendV3, VDbTable, VDbSql;

var
  GDb, GWork: string;
  GN: Int64;
  GDurable: Boolean;
  GExtra: Int64;

function NowUs: Int64;
{$IFDEF MSWINDOWS}
var
  f, t: Int64;
{$ENDIF}
begin
{$IFDEF MSWINDOWS}
  QueryPerformanceFrequency(f);
  QueryPerformanceCounter(t);
  Result := (t * 1000000) div f;
{$ELSE}
var
  tv: TimeVal;
begin
  fpGetTimeOfDay(@tv, nil);
  Result := Int64(tv.tv_sec) * 1000000 + Int64(tv.tv_usec);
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
  cand: array[0..2] of string;
  i: Integer;
begin
  cand[0] := APath;
  cand[1] := APath + '.log';
  cand[2] := APath + '.bak';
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
    Exec1(Sq, 'CREATE INDEX ix_bench_grp_val ON bench(grp, val)');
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
  cnt, sum, dbBytes, walBytes, txCount, ops: Int64;
  probe: string;
  dbPath, dir: string;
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
  dir := ExtractFileDir(GDb);
  if dir <> '' then ForceDirectories(dir);
  WipeDb(GDb);

  VdbOpen(GDb, Be, True, False);
  Be.DurableOnFlush := GDurable;
  Tb := TVTableDb.CreateBackend(Be);
  Sq := nil;
  txCount := 0;
  ops := 0;
  try
    Tb.Open(dir);
    Sq := TVSql.Create(Tb);

    kind := 'std';
    if (GWork = 'bulk_pkonly') then kind := 'pkonly';
    if (GWork = 'bulk_idx') or (GWork = 'bulk_idx_1000') or
       (GWork = 'update_indexed') or (GWork = 'update_unindexed') then kind := 'idx';

    if (GWork = 'bulk_insert') or (GWork = 'bulk_1000') or
       (GWork = 'bulk_pkonly') or (GWork = 'bulk_idx') or
       (GWork = 'bulk_idx_1000') then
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
        t0 := NowUs;
        Exec1(Sq, 'BEGIN');
        for k := 0 to stmts.Count - 1 do
          Exec1(Sq, stmts[k]);
        Exec1(Sq, 'COMMIT');
        t1 := NowUs;
      finally
        stmts.Free;
      end;
      ops := GN;
      txCount := 1;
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
            (GWork = 'range_delete_100k') then
    begin
      SetupSchema(Sq, kind);
      Prefill(Sq, kind, GN);
      lo := GN div 3;
      if GWork = 'range_delete_500' then ops := 500
      else if GWork = 'range_delete_10k' then ops := 10000
      else ops := 100000;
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
    else if (GWork = 'update_indexed') or (GWork = 'update_unindexed') then
    begin
      SetupSchema(Sq, 'idx');
      Prefill(Sq, 'idx', GN);
      t0 := NowUs;
      Exec1(Sq, 'BEGIN');
      if GWork = 'update_indexed' then
        Exec1(Sq, 'UPDATE bench SET grp = grp + 1 WHERE grp = 3')
      else
        Exec1(Sq, 'UPDATE bench SET txt = ''upd'' WHERE grp = 3');
      Exec1(Sq, 'COMMIT');
      t1 := NowUs;
      ops := GN div 10;
      txCount := 1;
    end
    else
    begin
      WriteLn(ErrOutput, 'bilinmeyen workload: ', GWork);
      Halt(2);
    end;

    cnt := StrToInt64Def(Scalar(Sq, 'SELECT COUNT(*) FROM bench'), 0);
    sum := 0;
    probe := Scalar(Sq, Format('SELECT val FROM bench WHERE id = %d', [GN div 2])) + '|' +
      Scalar(Sq, Format('SELECT val FROM bench WHERE id = %d', [GN - 1])) + '|' +
      Scalar(Sq, 'SELECT val FROM bench WHERE id = 1');
    dbBytes := FileBytes(GDb);
    walBytes := FileBytes(GDb + '.log');
    WriteLn('ELAPSED_US=', t1 - t0);
    WriteLn('OPS=', ops);
    WriteLn('TX=', txCount);
    WriteLn('COUNT=', cnt);
    WriteLn('SUM=', sum);
    WriteLn('PROBE=', probe);
    WriteLn('DB_BYTES=', dbBytes);
    WriteLn('WAL_BYTES=', walBytes);
  finally
    Sq.Free;
    Tb.Free;
    Be := nil;
  end;
end.
