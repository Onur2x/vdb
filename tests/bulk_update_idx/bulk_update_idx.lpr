program bulk_update_idx;
{ SKILL22 P6-devam KALICI REGRESYON KAPISI — B+tree tek gecis silme,
  kanonik tamsayi karsilastirma hizli yolu ve toplu UPDATE indeks yolu.

  Zamanlama esigi YOK; yalniz dogruluk:
    D1  TVDbBTree.DeleteEntry: silinen girdinin TAM kopyasini (Key/Value/Cov)
        dondurur; FindEntry ile ayni sonucu verir; olmayan (Key,Value) False
        doner; agac degismezleri korunur.
    D2  DeleteEntry -> Delete esdegeri: silme sonrasi ayni kayit tekrar
        eklenebilir; kucuk MaxKeys (4/8/96) ile bolunme/birlestirme yollari.
    D3  TVDbBTree.Delete eski sozlesmesi (bool) korunur.
    C1  VDbIdxCmp VCT_INT/BOOL: kanonik tamsayi hizli yolu eski
        VDbParseInt + CompareStr davranisiyla TUM anahtar ciftlerinde ayni
        isareti verir (kanonik, bas sifirli, bosluklu, +, -, 18/19 hane,
        tasma, bos/NULL, bozuk metin dahil).
    U1  1200 satir, indeksli kolon a; toplu UPDATE (autocommit) indeksten
        dogru bulunur, eski anahtar KALMAZ; beklenen sayimlarla karsilastirilir.
    U2  Tek tx icinde toplu UPDATE + ROLLBACK: satir ve indeks ESKI haline
        doner (undo gunlugu silinen Cov'u geri koyar); indeksli sayim = heap.
    U3  Toplu UPDATE + toplu DELETE ayni tx'te; indekste hayalet girdi yok.
    U4  Kucuk (BULK_MIN alti) UPDATE ve DELETE ayni indekste dogru kalir.
    U5  Kapat/ac sonrasi disk indeksi kalici ve tutarli; indeksli sorgular
        beklenenle ayni.
}
{$mode delphi}{$H+}
uses
  {$IFDEF UNIX}cthreads,{$ENDIF}
  SysUtils, Classes, VDbTypes, VDbFactory, VDbBackendApi, VDbBackendV3,
  VDbTable, VDbSql, VDbBTree, VDbSkipList;

const
  N_ROWS = 1200;
  BATCH = 100;

var
  GDir: string;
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

procedure Wipe(const D: string);
var
  sr: TSearchRec;
  d2: string;
begin
  d2 := IncludeTrailingPathDelimiter(D);
  ForceDirectories(d2);
  if SysUtils.FindFirst(d2 + '*', faAnyFile, sr) = 0 then
  begin
    repeat
      if (sr.Name <> '.') and (sr.Name <> '..') then
        SysUtils.DeleteFile(d2 + sr.Name);
    until SysUtils.FindNext(sr) <> 0;
    SysUtils.FindClose(sr);
  end;
end;

function KeyOf(I: Integer): string;
begin
  Result := 'k' + IntToStr(I mod 37);
end;

procedure TestBTree(AMaxKeys: Integer);
var
  T: TVDbBTree;
  E, Ref: TVDbSkipEntry;
  Order: array of Integer;
  i, j, tmp, rem: Integer;
  seed: Cardinal;
  ok: Boolean;
  detail: string;
begin
  T := TVDbBTree.Create(nil, AMaxKeys);
  try
    ok := True;
    detail := '';
    for i := 1 to 900 do
    begin
      if not T.Insert(KeyOf(i), 'p' + IntToStr(i), 'c' + IntToStr(i)) then
      begin
        ok := False;
        detail := 'insert yok i=' + IntToStr(i);
        Break;
      end;
    end;
    Chk('D1 insert maxkeys=' + IntToStr(AMaxKeys), ok, detail);
    Chk('D1 invariant insert maxkeys=' + IntToStr(AMaxKeys),
      T.CheckInvariants = '', T.CheckInvariants);
    Chk('D1 count insert maxkeys=' + IntToStr(AMaxKeys), T.Count = 900,
      'count=' + IntToStr(T.Count));

    // Sabit sozde-rastgele silme sirasi (deterministik LCG)
    SetLength(Order, 900);
    for i := 0 to 899 do Order[i] := i + 1;
    seed := 12345;
    for i := 899 downto 1 do
    begin
      seed := seed * 1103515245 + 12345;
      j := Integer(seed shr 8) mod (i + 1);
      tmp := Order[i];
      Order[i] := Order[j];
      Order[j] := tmp;
    end;

    ok := True;
    detail := '';
    rem := 900;
    for i := 0 to 899 do
    begin
      if not T.FindEntry(KeyOf(Order[i]), 'p' + IntToStr(Order[i]), Ref) then
      begin
        ok := False;
        detail := 'FindEntry yok i=' + IntToStr(Order[i]);
        Break;
      end;
      if not T.DeleteEntry(KeyOf(Order[i]), 'p' + IntToStr(Order[i]), E) then
      begin
        ok := False;
        detail := 'DeleteEntry false i=' + IntToStr(Order[i]);
        Break;
      end;
      if (E.Key <> Ref.Key) or (E.Value <> Ref.Value) or (E.Cov <> Ref.Cov) then
      begin
        ok := False;
        detail := 'DeleteEntry alanlari i=' + IntToStr(Order[i]) +
          ' got=[' + E.Key + '|' + E.Value + '|' + E.Cov + '] ref=[' +
          Ref.Key + '|' + Ref.Value + '|' + Ref.Cov + ']';
        Break;
      end;
      Dec(rem);
      if T.Count <> rem then
      begin
        ok := False;
        detail := 'Count i=' + IntToStr(Order[i]) + ' count=' +
          IntToStr(T.Count) + ' beklenen=' + IntToStr(rem);
        Break;
      end;
      if T.CheckInvariants <> '' then
      begin
        ok := False;
        detail := 'invariant i=' + IntToStr(Order[i]) + ' ' +
          T.CheckInvariants;
        Break;
      end;
    end;
    Chk('D1/D2 DeleteEntry sira maxkeys=' + IntToStr(AMaxKeys), ok, detail);
    Chk('D1 bos agac maxkeys=' + IntToStr(AMaxKeys), T.Count = 0,
      'count=' + IntToStr(T.Count));

    E.Key := 'zzz';
    E.Value := 'zzz';
    E.Cov := 'zzz';
    Chk('D1 olmayan DeleteEntry false maxkeys=' + IntToStr(AMaxKeys),
      (not T.DeleteEntry('yok', 'yok', E)) and (E.Key = '') and
      (E.Cov = '') and (T.Count = 0));

    // Delete eski sozlesmesi + yeniden ekleme
    ok := T.Insert(KeyOf(1), 'p1', 'c1') and T.Insert(KeyOf(2), 'p2', 'c2');
    if ok then ok := T.Delete(KeyOf(1), 'p1');
    if ok then ok := not T.Delete(KeyOf(1), 'p1');
    if ok then
    begin
      ok := T.Find(KeyOf(2), E.Value);
      if ok then ok := (E.Value = 'p2') and (T.Count = 1);
    end;
    Chk('D3 Delete eski sozlesme maxkeys=' + IntToStr(AMaxKeys), ok);
  finally
    T.Free;
  end;
end;

function RefCmp(const A, B: string; Ctype: Byte): Integer;
var
  ia, ib: Int64;
begin
  if A = '' then
  begin
    if B = '' then Exit(0);
    Exit(-1);
  end;
  if B = '' then Exit(1);
  if (Ctype = VCT_INT) or (Ctype = VCT_BOOL) then
  begin
    if VDbParseInt(A, ia) and VDbParseInt(B, ib) then
    begin
      if ia < ib then Exit(-1);
      if ia > ib then Exit(1);
      Exit(0);
    end;
  end;
  Result := CompareStr(A, B);
end;

procedure TestCmp;
const
  Keys: array[0..30] of string = (
    '0', '1', '-1', '2', '9', '10', '11', '99', '100', '-2', '-9', '-10',
    '-100', '007', '00', '0000000000000000001', '+8', ' 7', '7 ', '-0',
    '123456789012345678', '-123456789012345678', '999999999999999999',
    '-999999999999999999', '9223372036854775807', '9223372036854775808',
    '-9223372036854775808', '1.5', 'abc', '12x', #1'x');
var
  i, j, t: Integer;
  got, ref: Integer;
  ok: Boolean;
  detail: string;
  ct: Byte;
begin
  ok := True;
  detail := '';
  for t := 0 to 1 do
  begin
    if t = 0 then ct := VCT_INT else ct := VCT_BOOL;
    for i := 0 to High(Keys) do
      for j := 0 to High(Keys) do
      begin
        got := VDbIdxCmp(Keys[i], Keys[j], ct);
        if got < 0 then got := -1 else if got > 0 then got := 1;
        ref := RefCmp(Keys[i], Keys[j], ct);
        if ref < 0 then ref := -1 else if ref > 0 then ref := 1;
        if got <> ref then
        begin
          ok := False;
          if detail = '' then
            detail := 'ct=' + IntToStr(ct) + ' i=' + IntToStr(i) + ' j=' +
              IntToStr(j) + ' [' + Keys[i] + '] vs [' + Keys[j] + '] got=' +
              IntToStr(got) + ' ref=' + IntToStr(ref);
        end;
      end;
  end;
  Chk('C1 VDbIdxCmp kanonik hizli yol diferansiyel', ok, detail);
end;

type
  TEnv = record
    Be: IVdbBackend;
    Tb: TVTableDb;
    Sq: TVSql;
  end;

procedure OpenEnv(const ADir: string; out R: TEnv);
begin
  R.Be := TVdbBackendV3.Create(IncludeTrailingPathDelimiter(ADir) + 't.odb');
  R.Be.DurableOnFlush := False;
  R.Tb := TVTableDb.CreateBackend(R.Be);
  R.Tb.Open(ADir);
  R.Sq := TVSql.Create(R.Tb);
end;

procedure CloseEnv(var E: TEnv);
begin
  FreeAndNil(E.Sq);
  FreeAndNil(E.Tb);
  E.Be := nil;
end;

procedure Run(E: TEnv; const ASql: string);
begin
  E.Sq.Exec(ASql);
end;

function Q(E: TEnv; const ASql: string): string;
var
  r: TSqlResult;
begin
  r := E.Sq.Exec(ASql);
  if (Length(r.Rows) = 0) or (Length(r.Rows[0]) = 0) then Exit('<bos>');
  Result := Trim(r.Rows[0][0]);
end;

function Qi(E: TEnv; const ASql: string): Integer;
begin
  Result := StrToIntDef(Q(E, ASql), -1);
end;

procedure BulkInsert(E: TEnv);
var
  i, k: Integer;
  b: string;
begin
  Run(E, 'BEGIN');
  b := '';
  k := 0;
  for i := 1 to N_ROWS do
  begin
    if b <> '' then b := b + ',';
    b := b + '(' + IntToStr(i) + ',' + IntToStr(i mod 17) + ',''v' +
      IntToStr(i) + ''')';
    Inc(k);
    if (k = BATCH) or (i = N_ROWS) then
    begin
      Run(E, 'INSERT INTO t VALUES ' + b);
      b := '';
      k := 0;
    end;
  end;
  Run(E, 'COMMIT');
end;

// Beklenen a degeri: mod=17, shift eklenir.
function ExpA(I, Shift: Integer): Integer;
begin
  Result := ((I mod 17) + Shift) mod 17;
end;

function ExpCount(AShift: Integer; ADelBg: Boolean; AVal: Integer): Integer;
var
  i: Integer;
begin
  Result := 0;
  for i := 1 to N_ROWS do
  begin
    if ADelBg and (i > 900) then Continue;
    if ExpA(i, AShift) = AVal then Inc(Result);
  end;
end;

procedure CheckCounts(E: TEnv; const ATag: string; AShift: Integer;
  ADelBg: Boolean);
var
  a, got, exp: Integer;
  ok: Boolean;
  detail: string;
begin
  ok := True;
  detail := '';
  for a := 0 to 16 do
  begin
    got := Qi(E, 'SELECT COUNT(*) FROM t WHERE a = ' + IntToStr(a));
    exp := ExpCount(AShift, ADelBg, a);
    if got <> exp then
    begin
      ok := False;
      if detail = '' then
        detail := 'a=' + IntToStr(a) + ' got=' + IntToStr(got) +
          ' exp=' + IntToStr(exp);
    end;
  end;
  Chk(ATag + ' indeksli sayimlar', ok, detail);
  if ADelBg then exp := 900 else exp := N_ROWS;
  got := Qi(E, 'SELECT COUNT(*) FROM t');
  Chk(ATag + ' toplam satir', got = exp,
    'got=' + IntToStr(got) + ' exp=' + IntToStr(exp));
end;

var
  E: TEnv;
  d: string;
begin
  if ParamCount >= 1 then GDir := ParamStr(1)
  else GDir := 'bulk_update_idx_work';
  d := IncludeTrailingPathDelimiter(GDir) + 'case';
  Wipe(d);

  TestBTree(96);
  TestBTree(8);
  TestBTree(4);
  TestCmp;

  OpenEnv(d, E);
  try
    Run(E, 'CREATE TABLE t(id INT PRIMARY KEY, a INT, v TEXT)');
    BulkInsert(E);
    Run(E, 'CREATE INDEX ix_a ON t(a)');
    CheckCounts(E, 'U1 once', 0, False);

    // Toplu UPDATE (tek ifade, tum satirlar; FSkipIdx uzerinde tek gecis)
    Run(E, 'UPDATE t SET a = (a + 5) % 17 WHERE a IS NOT NULL');
    CheckCounts(E, 'U1 toplu update', 5, False);

    // Toplu UPDATE + ROLLBACK: silinen girdinin Cov'u dahil geri gelmeli
    Run(E, 'BEGIN');
    Run(E, 'UPDATE t SET a = (a + 3) % 17 WHERE a IS NOT NULL');
    CheckCounts(E, 'U2 tx icinde', 8, False);
    Run(E, 'ROLLBACK');
    CheckCounts(E, 'U2 rollback sonrasi', 5, False);

    // Kucuk (BULK_MIN alti) UPDATE ve DELETE
    Run(E, 'UPDATE t SET a = 16 WHERE id = 1');
    Chk('U4 kucuk update eski anahtar kalkti',
      (Qi(E, 'SELECT COUNT(*) FROM t WHERE a = 16') = ExpCount(5, False, 16) + 1) and
      (Qi(E, 'SELECT COUNT(*) FROM t WHERE a = 6') = ExpCount(5, False, 6) - 1));
    Run(E, 'UPDATE t SET a = 6 WHERE id = 1');
    Run(E, 'INSERT INTO t VALUES (1201, 16, ''tmp'')');
    Run(E, 'DELETE FROM t WHERE id = 1201');
    CheckCounts(E, 'U4 kucuk update/delete', 5, False);

    // Toplu DELETE + toplu UPDATE ayni tx'te
    Run(E, 'BEGIN');
    Run(E, 'UPDATE t SET a = (a + 9) % 17 WHERE a IS NOT NULL');
    Run(E, 'DELETE FROM t WHERE id > 900');
    Run(E, 'COMMIT');
    CheckCounts(E, 'U3 toplu update+delete', 14, True);
  finally
    CloseEnv(E);
  end;

  OpenEnv(d, E);
  try
    CheckCounts(E, 'U5 reopen', 14, True);
  finally
    CloseEnv(E);
  end;

  WriteLn('---');
  WriteLn('TOPLAM PASS: ', GPass, ' FAIL: ', GFail);
  if GFail <> 0 then Halt(1);
end.
