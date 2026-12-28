program s31_range_delete_boundaries;
{ SKILL31 §9: Range DELETE sinir dogrulugu kapisi.
  Negatif/pozitif araliklar, Int64 uclari, tek satirlik autocommit DELETE,
  acik transaction + ROLLBACK, ikincil indeksli/indekssiz tablo, tam aralik
  silme, VerifyEx ve yeniden acilis sonrasi sayim dogrulanir. }
{$mode delphi}{$H+}
uses
  {$IFDEF UNIX}cthreads,{$ENDIF}
  SysUtils, Classes, VDbTypes, VDbBackendApi, VDbPageEngine, VDbBackendV3,
  VDbTable, VDbSql;

var
  GDir: string;
  GPass, GFail: Integer;

procedure Chk(const AName: string; ACond: Boolean; const ADetail: string = '');
begin
  if ACond then
  begin
    Inc(GPass);
    WriteLn('PASS ', AName);
  end
  else
  begin
    Inc(GFail);
    WriteLn('FAIL ', AName, '  ', ADetail);
  end;
  Flush(Output);
end;

procedure Wipe(const ADir: string);
var
  sr: TSearchRec;
begin
  ForceDirectories(ADir);
  if FindFirst(IncludeTrailingPathDelimiter(ADir) + '*', faAnyFile, sr) = 0 then
  begin
    repeat
      if (sr.Name <> '.') and (sr.Name <> '..') then
        DeleteFile(IncludeTrailingPathDelimiter(ADir) + sr.Name);
    until FindNext(sr) <> 0;
    FindClose(sr);
  end;
end;

procedure Run(Sq: TVSql; const ASql: string);
begin
  Sq.Exec(ASql);
end;

function Q(Sq: TVSql; const ASql: string): string;
var
  r: TSqlResult;
begin
  r := Sq.Exec(ASql);
  if (Length(r.Rows) = 0) or (Length(r.Rows[0]) = 0) then Exit('<bos>');
  Result := Trim(r.Rows[0][0]);
end;

function VerifyPath(const ADb: string; out ARep: string): Boolean;
var
  Own: IVdbBackend;
  Be: TVdbBackendV3;
begin
  Result := False;
  ARep := '';
  Own := TVdbBackendV3.CreateReadOnly(ADb);
  try
    Be := Own as TVdbBackendV3;
    Result := Be.Engine.VerifyEx(vmFull, True, ARep);
  except
    on E: Exception do
      ARep := E.ClassName + ': ' + E.Message;
  end;
  Be := nil;
  Own := nil;
end;

procedure Prefill(Sq: TVSql; AHaveExtremes: Boolean);
var
  base, i: Int64;
  rows: string;
begin
  Run(Sq, 'BEGIN');
  base := -2000;
  while base < 2000 do
  begin
    rows := '';
    i := base;
    while i <= base + 99 do
    begin
      if rows <> '' then rows := rows + ',';
      rows := rows + Format('(%d,0,%d,''r-%d'')', [i, i, i]);
      Inc(i);
    end;
    Run(Sq, 'INSERT INTO bench (id, grp, val, txt) VALUES ' + rows);
    Inc(base, 100);
  end;
  if AHaveExtremes then
    Run(Sq, 'INSERT INTO bench (id, grp, val, txt) VALUES ' +
      '(-9223372036854775808,0,-9223372036854775808,''lo''),' +
      '(9223372036854775807,0,9223372036854775807,''hi'')');
  Run(Sq, 'COMMIT');
end;

procedure SetupAndRun(const AName: string; const AIndexes: Boolean;
  AHaveExtremes: Boolean);
var
  dir, db, s: string;
  Be: TVdbBackendV3;
  Tb: TVTableDb;
  Sq: TVSql;
  rep: string;
  expCnt: Integer;
begin
  if AHaveExtremes then expCnt := 4002 else expCnt := 4000;
  dir := IncludeTrailingPathDelimiter(GDir) + AName;
  Wipe(dir);
  db := dir + PathDelim + 't.odb';
  Be := TVdbBackendV3.Create(db);
  try
    Be.DurableOnFlush := True;
    Tb := TVTableDb.CreateBackend(Be);
    try
      Tb.Open(dir);
      Sq := TVSql.Create(Tb);
      try
        Run(Sq, 'CREATE TABLE bench (id INTEGER PRIMARY KEY, grp INTEGER, val INTEGER, txt TEXT)');
        if AIndexes then
        begin
          Run(Sq, 'CREATE INDEX ix_grp ON bench(grp)');
          Run(Sq, 'CREATE INDEX ix_val ON bench(val)');
        end;
        Prefill(Sq, AHaveExtremes);
        Chk(AName + '.count.initial', Q(Sq, 'SELECT COUNT(*) FROM bench') =
          IntToStr(expCnt));

        { Acik transaction + ROLLBACK: aralik silme geri alinmali. }
        Run(Sq, 'BEGIN');
        Run(Sq, 'DELETE FROM bench WHERE id BETWEEN -100 AND 99');
        Run(Sq, 'ROLLBACK');
        Chk(AName + '.rollback.count', Q(Sq, 'SELECT COUNT(*) FROM bench') =
          IntToStr(expCnt));
        Chk(AName + '.rollback.boundary',
          Q(Sq, 'SELECT COUNT(*) FROM bench WHERE id = -100') = '1');

        { Tek satir autocommit DELETE + yeniden ekleme. }
        Run(Sq, 'DELETE FROM bench WHERE id = -2000');
        s := Q(Sq, 'SELECT COUNT(*) FROM bench');
        Chk(AName + '.auto.single.delete', s = IntToStr(expCnt - 1), s);
        Chk(AName + '.auto.single.gone',
          Q(Sq, 'SELECT COUNT(*) FROM bench WHERE id = -2000') = '0');
        Run(Sq, 'INSERT INTO bench (id, grp, val, txt) VALUES (-2000,0,-2000,''r-back'')');
        s := Q(Sq, 'SELECT COUNT(*) FROM bench');
        Chk(AName + '.auto.single.reinsert', s = IntToStr(expCnt), s);

        if AHaveExtremes then
        begin
          Run(Sq, 'BEGIN');
          Run(Sq, 'DELETE FROM bench WHERE id BETWEEN -9223372036854775808 AND -1000000000');
          Run(Sq, 'COMMIT');
          Chk(AName + '.extreme.lo.gone', Q(Sq,
            'SELECT COUNT(*) FROM bench WHERE id = -9223372036854775808') = '0');
          Chk(AName + '.extreme.hi.kept', Q(Sq,
            'SELECT COUNT(*) FROM bench WHERE id = 9223372036854775807') = '1');
          Run(Sq, 'BEGIN');
          Run(Sq, 'DELETE FROM bench WHERE id BETWEEN 1000000000 AND 9223372036854775807');
          Run(Sq, 'COMMIT');
          Chk(AName + '.extreme.hi.gone', Q(Sq,
            'SELECT COUNT(*) FROM bench WHERE id = 9223372036854775807') = '0');
        end;
        { Karisik negatif-pozitif aralik: ayni ikincil anahtarli yapraklar. }
        Run(Sq, 'BEGIN');
        Run(Sq, 'DELETE FROM bench WHERE id BETWEEN -1500 AND 1499');
        Run(Sq, 'COMMIT');
        s := Q(Sq, 'SELECT COUNT(*) FROM bench');
        Chk(AName + '.mixed.count', s = '1000', 'actual=' + s);
        Chk(AName + '.mixed.min', Q(Sq, 'SELECT MIN(id) FROM bench') = '-2000');
        Chk(AName + '.mixed.max', Q(Sq, 'SELECT MAX(id) FROM bench') = '1999');
        if AIndexes then
        begin
          s := Q(Sq, 'SELECT COUNT(*) FROM bench WHERE grp = 0');
          Chk(AName + '.mixed.idx.grp.count', s = '1000', 'actual=' + s);
          Chk(AName + '.mixed.idx.val.count', Q(Sq,
            'SELECT COUNT(*) FROM bench WHERE val BETWEEN -2000 AND -1501') = '500');
          Chk(AName + '.mixed.idx.val.count2', Q(Sq,
            'SELECT COUNT(*) FROM bench WHERE val BETWEEN 1500 AND 1999') = '500');
        end;
        { Tamamen negatif ve tamamen pozitif araliklar. }
        Run(Sq, 'BEGIN');
        Run(Sq, 'DELETE FROM bench WHERE id BETWEEN -2000 AND -1901');
        Run(Sq, 'DELETE FROM bench WHERE id BETWEEN 1900 AND 1999');
        Run(Sq, 'COMMIT');
        s := Q(Sq, 'SELECT COUNT(*) FROM bench');
        Chk(AName + '.edges.count', s = '800', 'actual=' + s);
        { Kalan her seyi sil. }
        Run(Sq, 'BEGIN');
        Run(Sq, 'DELETE FROM bench WHERE id BETWEEN -9223372036854775808 AND 9223372036854775807');
        Run(Sq, 'COMMIT');
        s := Q(Sq, 'SELECT COUNT(*) FROM bench');
        Chk(AName + '.all.count', s = '0', 'actual=' + s);
      finally
        Sq.Free;
      end;
    finally
      Tb.Free;
    end;
  finally
    Be := nil;
  end;
  Chk(AName + '.verify', VerifyPath(db, rep), rep);
  { Yeniden acilista da bos ve dogrulanabilir olmali. }
  Be := TVdbBackendV3.Create(db);
  try
    Be.DurableOnFlush := True;
    Tb := TVTableDb.CreateBackend(Be);
    try
      Tb.Open(dir);
      Sq := TVSql.Create(Tb);
      try
        Chk(AName + '.reopen.count', Q(Sq, 'SELECT COUNT(*) FROM bench') = '0');
      finally
        Sq.Free;
      end;
    finally
      Tb.Free;
    end;
  finally
    Be := nil;
  end;
end;

begin
  if ParamCount >= 1 then GDir := ParamStr(1) else GDir := 'range_boundaries_work';
  GPass := 0;
  GFail := 0;
  try
    SetupAndRun('idx', True, True);
    SetupAndRun('noidx', False, False);
  except
    on E: Exception do
    begin
      Inc(GFail);
      WriteLn('FAIL exception ', E.ClassName, ': ', E.Message);
      DumpExceptionBackTrace(Output);
    end;
  end;
  WriteLn('PASS_COUNT=', GPass);
  WriteLn('FAIL_COUNT=', GFail);
  Flush(Output);
  if GFail > 0 then Halt(1);
end.
