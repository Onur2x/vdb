program s31_pkonly_insert;
{ SKILL31 §9: PK-only tablo INSERT dogruluk kapisi.
  Tablo yalnizca (id INTEGER PRIMARY KEY, val INTEGER) icerir; ikincil
  indeks yoktur. Autocommit literal INSERT, coklu VALUES, acik transaction,
  ROLLBACK, duplicate PK atomikligi, silinen PK'nin yeniden eklenmesi,
  negatif/buyuk Int64 anahtarlar, kapat/yeniden ac ve VerifyEx dogrulanir.
  Ayrica indeksli tabloda hizli yolun indeks atlamadigini kontrol eder. }
{$mode delphi}{$H+}
uses
  {$IFDEF UNIX}cthreads,{$ENDIF}
  SysUtils, Classes, VDbTypes, VDbBackendApi, VDbPageEngine, VDbBackendV3,
  VDbTable, VDbSql;

var
  GDir, GDb: string;
  GPass, GFail: Integer;

procedure Chk(const AName: string; AOk: Boolean; const ADetail: string = '');
begin
  if AOk then
  begin
    Inc(GPass);
    WriteLn('PASS ', AName, ' ', ADetail);
  end
  else
  begin
    Inc(GFail);
    WriteLn('FAIL ', AName, ' ', ADetail);
  end;
  Flush(Output);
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

function ExpectErr(Sq: TVSql; const ASql: string; out AErr: string): Boolean;
begin
  AErr := '';
  try
    Sq.Exec(ASql);
    Result := False;
  except
    on E: Exception do
    begin
      AErr := E.ClassName + ': ' + E.Message;
      Result := True;
    end;
  end;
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

var
  Be: TVdbBackendV3;
  Tb: TVTableDb;
  Sq: TVSql;
  i: Integer;
  rep, err, s: string;
  ok: Boolean;
  expCnt, expSum: Int64;
begin
  if ParamCount >= 1 then GDir := ParamStr(1) else GDir := 'pkonly_work';
  GPass := 0;
  GFail := 0;
  try
    Wipe(GDir);
    GDb := IncludeTrailingPathDelimiter(GDir) + 't.odb';
    Be := TVdbBackendV3.Create(GDb);
    Be.DurableOnFlush := True;
    Tb := TVTableDb.CreateBackend(Be);
    Tb.Open(GDir);
    Sq := TVSql.Create(Tb);
    try
      Run(Sq, 'CREATE TABLE pk (id INTEGER PRIMARY KEY, val INTEGER)');

      { Autocommit 1..200 (monoton artan hizli yol). }
      expCnt := 0;
      expSum := 0;
      for i := 1 to 200 do
      begin
        Run(Sq, Format('INSERT INTO pk (id, val) VALUES (%d, %d)', [i, i * 3]));
        Inc(expCnt);
        Inc(expSum, i * 3);
      end;
      Chk('pk.autocommit.count', Q(Sq, 'SELECT COUNT(*) FROM pk') = IntToStr(expCnt),
        Q(Sq, 'SELECT COUNT(*) FROM pk'));
      Chk('pk.autocommit.sum', Q(Sq, 'SELECT SUM(val) FROM pk') = IntToStr(expSum),
        Q(Sq, 'SELECT SUM(val) FROM pk'));

      { Coklu VALUES literal yol. }
      Run(Sq, 'INSERT INTO pk (id, val) VALUES (201, 10), (202, 20), (203, 30)');
      Inc(expCnt, 3);
      Inc(expSum, 60);
      Chk('pk.multi.values', (Q(Sq, 'SELECT COUNT(*) FROM pk') = IntToStr(expCnt)) and
        (Q(Sq, 'SELECT val FROM pk WHERE id = 203') = '30'));

      { Acik transaction + ROLLBACK: hayalet satir kalmamali. }
      Run(Sq, 'BEGIN');
      for i := 300 to 329 do
        Run(Sq, Format('INSERT INTO pk (id, val) VALUES (%d, %d)', [i, i]));
      Run(Sq, 'ROLLBACK');
      Chk('pk.rollback.count', Q(Sq, 'SELECT COUNT(*) FROM pk') = IntToStr(expCnt));
      Chk('pk.rollback.none', Q(Sq, 'SELECT COUNT(*) FROM pk WHERE id BETWEEN 300 AND 329') = '0');

      { Acik transaction + COMMIT. }
      Run(Sq, 'BEGIN');
      for i := 400 to 409 do
      begin
        Run(Sq, Format('INSERT INTO pk (id, val) VALUES (%d, %d)', [i, i * 2]));
        Inc(expCnt);
        Inc(expSum, i * 2);
      end;
      Run(Sq, 'COMMIT');
      Chk('pk.tx.commit', (Q(Sq, 'SELECT COUNT(*) FROM pk') = IntToStr(expCnt)) and
        (Q(Sq, 'SELECT SUM(val) FROM pk WHERE id BETWEEN 400 AND 409') = '8090'));

      { Duplicate PK: autocommit ve coklu satirda atomiklik. }
      ok := ExpectErr(Sq, 'INSERT INTO pk (id, val) VALUES (5, 999)', err);
      Chk('pk.dup.autocommit.error', ok and (Pos('duplicate', LowerCase(err)) > 0), err);
      Chk('pk.dup.autocommit.nochange',
        (Q(Sq, 'SELECT COUNT(*) FROM pk') = IntToStr(expCnt)) and
        (Q(Sq, 'SELECT val FROM pk WHERE id = 5') = '15'));

      ok := ExpectErr(Sq, 'INSERT INTO pk (id, val) VALUES (600, 1), (5, 2)', err);
      Chk('pk.dup.batch.error', ok, err);
      Chk('pk.dup.batch.atomic',
        (Q(Sq, 'SELECT COUNT(*) FROM pk') = IntToStr(expCnt)) and
        (Q(Sq, 'SELECT COUNT(*) FROM pk WHERE id = 600') = '0'));

      ok := ExpectErr(Sq, 'INSERT INTO pk (id, val) VALUES (700, 1), (700, 2)', err);
      Chk('pk.dup.inbatch.error', ok, err);
      Chk('pk.dup.inbatch.atomic',
        (Q(Sq, 'SELECT COUNT(*) FROM pk') = IntToStr(expCnt)) and
        (Q(Sq, 'SELECT COUNT(*) FROM pk WHERE id = 700') = '0'));

      { Silinen PK yeniden eklenebilir; daha kucuk PK fast path'i bozmaz. }
      Run(Sq, 'DELETE FROM pk WHERE id = 150');
      Dec(expCnt);
      Dec(expSum, 450);
      Run(Sq, 'INSERT INTO pk (id, val) VALUES (150, 777)');
      Inc(expCnt);
      Inc(expSum, 777);
      Chk('pk.reinsert.deleted', Q(Sq, 'SELECT val FROM pk WHERE id = 150') = '777');
      ok := ExpectErr(Sq, 'INSERT INTO pk (id, val) VALUES (50, 555)', err);
      Chk('pk.dup.lower.error', ok and (Pos('duplicate', LowerCase(err)) > 0), err);
      Chk('pk.state.before.neg',
        Q(Sq, 'SELECT COUNT(*) FROM pk') = IntToStr(expCnt), Q(Sq, 'SELECT COUNT(*) FROM pk'));

      { Negatif ve buyuk Int64 PK degerleri. }
      Run(Sq, 'INSERT INTO pk (id, val) VALUES (-5, 11)');
      Run(Sq, 'INSERT INTO pk (id, val) VALUES (4000000000, 22)');
      Inc(expCnt, 2);
      Inc(expSum, 33);
      Chk('pk.neg.bigint',
        (Q(Sq, 'SELECT val FROM pk WHERE id = -5') = '11') and
        (Q(Sq, 'SELECT val FROM pk WHERE id = 4000000000') = '22'));

      { Ikincil indeksli tablo (hizli yol devre disi) indeks tutarliligi. }
      Run(Sq, 'CREATE TABLE pki (id INTEGER PRIMARY KEY, val INTEGER)');
      Run(Sq, 'CREATE INDEX ix_pki_val ON pki(val)');
      for i := 1 to 50 do
        Run(Sq, Format('INSERT INTO pki (id, val) VALUES (%d, %d)', [i, i mod 7]));
      Chk('pki.index.count', Q(Sq, 'SELECT COUNT(*) FROM pki WHERE val = 3') = '7',
        Q(Sq, 'SELECT COUNT(*) FROM pki WHERE val = 3'));
    finally
      FreeAndNil(Sq);
      FreeAndNil(Tb);
      Be := nil;
    end;

    Chk('pk.verify', VerifyPath(GDb, rep), rep);

    { Yeniden acilis: veri ve VerifyEx. }
    VerifyPath(GDb, rep);
    Be := TVdbBackendV3.Create(GDb, False, 512, 5000);
    Be.DurableOnFlush := True;
    Tb := TVTableDb.CreateBackend(Be);
    Tb.Open(GDir);
    Sq := TVSql.Create(Tb);
    try
      s := Q(Sq, 'SELECT COUNT(*) FROM pk');
      Chk('pk.reopen.count', s = IntToStr(expCnt), s);
      s := Q(Sq, 'SELECT SUM(val) FROM pk');
      Chk('pk.reopen.sum', s = IntToStr(expSum), s);
      Chk('pk.reopen.neg', Q(Sq, 'SELECT val FROM pk WHERE id = -5') = '11');
      Chk('pk.reopen.big', Q(Sq, 'SELECT val FROM pk WHERE id = 4000000000') = '22');
      Chk('pk.reopen.strside.index', Q(Sq, 'SELECT COUNT(*) FROM pki WHERE val = 3') = '7');
    finally
      FreeAndNil(Sq);
      FreeAndNil(Tb);
      Be := nil;
    end;
  except
    on E: Exception do
    begin
      Inc(GFail);
      WriteLn('FAIL exception ', E.ClassName, ': ', E.Message);
    end;
  end;
  WriteLn(Format('PASS_COUNT=%d FAIL_COUNT=%d', [GPass, GFail]));
  Flush(Output);
  if GFail > 0 then Halt(1);
end.
