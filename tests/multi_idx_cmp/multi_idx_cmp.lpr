program multi_idx_cmp;
{ SKILL22 P6 KALICI REGRESYON KAPISI — cok kolonlu indeks anahtar
  karsilastirmasinin kopyasiz dilim yolu ve toplu disk indeksi yeniden insasi.

  Zamanlama esigi YOK; yalniz dogruluk:
    A1-A4  VDbIdxPartOf: yeni '<uzunluk>:<deger>' bicimi, eski #1 bicimi,
           bozuk/eksik/tasma anahtarlar -> '' (eski davranisla ayni).
    B1     VDbIdxPartCmp(A,B,P,T) isareti == VDbIdxCmp(PartOf(A,P),
           PartOf(B,P), T) isareti; tum anahtar ciftleri x Part 0..2 x
           VCT_INT/BOOL/STR/FLOAT/DECIMAL (NULL, negatif, bosluk, +, 18/19
           hane, tasma, 007, bozuk anahtar, legacy dahil).
    B2     VDbIdxMultiCmp == parca parca eski karsilastirma (davranis ayni).
    C1-C6  Uctan uca SQL: cok kolonlu indeks (ix_ab(a,b)), 1200 satir toplu
           INSERT, sorgu sonuclari (indeks) beklenen kumeyle ayni, kapat/ac;
           >=512 satirli toplu UPDATE (RebuildDiskIdxBulk -> BuildSorted),
           indeksli sorgular beklenenle ayni, .dix All/Verify/Count; >=512
           satirli toplu DELETE ayni; kapat/ac sonrasi korunur.
}
{$mode delphi}{$H+}
uses
  {$IFDEF UNIX}cthreads,{$ENDIF}
  SysUtils, Classes, VDbTypes, VDbFactory, VDbBackendApi, VDbBackendV3,
  VDbTable, VDbSql, VDbDiskIdx;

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

function Enc(const P0, P1: string): string;
begin
  Result := IntToStr(Length(P0)) + ':' + P0 + IntToStr(Length(P1)) + ':' + P1;
end;

function Sgn(X: Integer): Integer; inline;
begin
  if X < 0 then Result := -1
  else if X > 0 then Result := 1
  else Result := 0;
end;

function FirstDixFile(const ADir: string): string;
var
  sr: TSearchRec;
begin
  Result := '';
  if SysUtils.FindFirst(IncludeTrailingPathDelimiter(ADir) + 'vdbidx_*.dix',
    faAnyFile, sr) = 0 then
  begin
    Result := IncludeTrailingPathDelimiter(ADir) + sr.Name;
    SysUtils.FindClose(sr);
  end;
end;

type
  TDixRealCmp = class(TVDbDixCmp)
  public
    Ctypes: TByteArray;
    function CompareEntries(const AKey1, AVal1, AKey2, AVal2: string): Integer; override;
    function CompareKeyBound(const AKey, ABound: string): Integer; override;
  end;

function TDixRealCmp.CompareEntries(const AKey1, AVal1, AKey2, AVal2: string): Integer;
begin
  Result := VDbIdxMultiCmp(AKey1, AKey2, Ctypes);
  if Result = 0 then Result := CompareStr(AVal1, AVal2);
end;

function TDixRealCmp.CompareKeyBound(const AKey, ABound: string): Integer;
begin
  Result := VDbIdxMultiCmp(AKey, ABound, Ctypes);
end;

procedure CheckDix(const ATag, ADir: string; AExpect: Integer);
var
  cmp: TDixRealCmp;
  tree: TVDbDiskIdx;
  reason, rep: string;
  fn: string;
  entries: TVDbDixEntries;
  n: Integer;
begin
  fn := FirstDixFile(ADir);
  Chk(ATag + ' .dix dosyasi', fn <> '');
  if fn = '' then Exit;
  cmp := TDixRealCmp.Create;
  cmp.Ctypes := nil;
  SetLength(cmp.Ctypes, 2);
  cmp.Ctypes[0] := VCT_INT;
  cmp.Ctypes[1] := VCT_INT;
  tree := nil;
  try
    if not TVDbDiskIdx.TryOpen(fn, cmp, True, tree, reason) then
    begin
      Chk(ATag + ' .dix acildi', False, reason);
      Exit;
    end;
    Chk(ATag + ' .dix Count', tree.Count = AExpect,
      'count=' + IntToStr(tree.Count) + ' beklenen=' + IntToStr(AExpect));
    n := tree.All(entries);
    Chk(ATag + ' .dix All', n = AExpect,
      'all=' + IntToStr(n) + ' beklenen=' + IntToStr(AExpect));
    n := 1;
    while (n < Length(entries)) and
          (cmp.CompareEntries(entries[n - 1].Key, entries[n - 1].Val,
                              entries[n].Key, entries[n].Val) < 0) do
      Inc(n);
    Chk(ATag + ' .dix sirali', n >= Length(entries),
      'ilk bozuk konum=' + IntToStr(n) + ' uzunluk=' + IntToStr(Length(entries)));
    Chk(ATag + ' .dix Verify', tree.Verify(rep), rep);
  finally
    tree.Free;
    cmp.Free;
  end;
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
  b, va, vb: string;
begin
  Run(E, 'BEGIN');
  b := '';
  k := 0;
  for i := 1 to N_ROWS do
  begin
    if b <> '' then b := b + ',';
    if i mod 17 = 0 then va := 'NULL'
    else va := IntToStr((i mod 23) - 11);
    if i mod 19 = 0 then vb := 'NULL'
    else vb := IntToStr((i * 7) mod 13);
    b := b + '(' + IntToStr(i) + ',' + va + ',' + vb + ',''v' + IntToStr(i) + ''')';
    Inc(k);
    if (k = BATCH) or (i = N_ROWS) then
    begin
      Run(E, 'INSERT INTO m VALUES ' + b);
      b := '';
      k := 0;
    end;
  end;
  Run(E, 'COMMIT');
end;

function ExpectedCount(A, B: string; AAfterUpd, AAfterDel: Boolean): Integer;
var
  i: Integer;
  va, vb: string;
  aVal, bVal: Integer;
begin
  Result := 0;
  for i := 1 to N_ROWS do
  begin
    if AAfterDel and (i >= 600) then Continue;
    if i mod 17 = 0 then
    begin
      if (A = 'NULL') then
      begin
        if i mod 19 = 0 then
        begin
          if B = 'NULL' then Inc(Result);
        end
        else
        begin
          bVal := (i * 7) mod 13;
          if AAfterUpd then bVal := (bVal + 50) mod 13;
          if B = IntToStr(bVal) then Inc(Result);
        end;
      end;
      Continue;
    end;
    aVal := (i mod 23) - 11;
    if AAfterUpd then aVal := (aVal + 20) mod 23 - 11;
    va := IntToStr(aVal);
    if va <> A then Continue;
    if i mod 19 = 0 then
    begin
      if B = 'NULL' then Inc(Result);
    end
    else
    begin
      bVal := (i * 7) mod 13;
      if AAfterUpd then bVal := (bVal + 50) mod 13;
      if B = IntToStr(bVal) then Inc(Result);
    end;
  end;
end;

procedure CheckQueries(E: TEnv; const ATag: string; AAfterUpd, AAfterDel: Boolean);
var
  i, got, exp: Integer;
  va, vb: string;
  aVal, bVal: Integer;
begin
  for i := 1 to 12 do
  begin
    aVal := (i * 3) mod 23 - 11;
    if AAfterUpd then aVal := (aVal + 20) mod 23 - 11;
    bVal := i mod 13;
    if AAfterUpd then bVal := (bVal + 50) mod 13;
    va := IntToStr(aVal);
    vb := IntToStr(bVal);
    got := Qi(E, 'SELECT COUNT(*) FROM m WHERE a = ' + va + ' AND b = ' + vb);
    exp := ExpectedCount(va, vb, AAfterUpd, AAfterDel);
    Chk(ATag + ' sayim a=' + va + ' b=' + vb, got = exp,
      'got=' + IntToStr(got) + ' exp=' + IntToStr(exp));
  end;
  // NULL gruplari
  got := Qi(E, 'SELECT COUNT(*) FROM m WHERE a IS NULL AND b IS NULL');
  exp := ExpectedCount('NULL', 'NULL', AAfterUpd, AAfterDel);
  Chk(ATag + ' NULL/NULL sayim', got = exp,
    'got=' + IntToStr(got) + ' exp=' + IntToStr(exp));
  got := Qi(E, 'SELECT COUNT(*) FROM m WHERE a IS NULL AND b = 5');
  exp := ExpectedCount('NULL', '5', AAfterUpd, AAfterDel);
  Chk(ATag + ' NULL/5 sayim', got = exp,
    'got=' + IntToStr(got) + ' exp=' + IntToStr(exp));
  got := Qi(E, 'SELECT COUNT(*) FROM m WHERE a = 0 AND b IS NULL');
  exp := ExpectedCount('0', 'NULL', AAfterUpd, AAfterDel);
  Chk(ATag + ' 0/NULL sayim', got = exp,
    'got=' + IntToStr(got) + ' exp=' + IntToStr(exp));
  if not AAfterDel then exp := N_ROWS else exp := 599;
  got := Qi(E, 'SELECT COUNT(*) FROM m');
  Chk(ATag + ' toplam satir', got = exp,
    'got=' + IntToStr(got) + ' exp=' + IntToStr(exp));
end;

procedure TestComparator;
const
  NKEYS = 24;
var
  Keys: array[0..NKEYS - 1] of string;
  Ctypes: array[0..4] of Byte = (VCT_INT, VCT_BOOL, VCT_STR, VCT_FLOAT, VCT_DECIMAL);
  i, j, p, t, got, ref: Integer;
  ok: Boolean;
  detail: string;
  Cts: TByteArray;
begin
  Keys[0] := Enc('abc', 'xy');
  Keys[1] := Enc('abc', 'zz');
  Keys[2] := Enc('10', 'b');
  Keys[3] := Enc('9', 'zzz');
  Keys[4] := Enc('', 'b');
  Keys[5] := Enc(' 7', 'b');
  Keys[6] := Enc('+8', 'b');
  Keys[7] := Enc('-5', 'b');
  Keys[8] := Enc('007', 'b');
  Keys[9] := Enc('-0', 'b');
  Keys[10] := Enc('123456789012345678', 'x');
  Keys[11] := Enc('-123456789012345678', 'x');
  Keys[12] := Enc('9223372036854775807', 'x');
  Keys[13] := Enc('9223372036854775808', 'x');
  Keys[14] := Enc('-9223372036854775808', 'x');
  Keys[15] := Enc('1.5', 'x');
  Keys[16] := Enc('1.50', 'x');
  Keys[17] := Enc('a' + #1 + 'b', 'x');   // ilk parca legacy gibi baslamaz -> yeni bicimde bozuk
  Keys[18] := 'a' + #1 + 'b';             // ilk karakter rakam degil -> eski #1 bicimi
  Keys[19] := '10' + #1 + 'x';
  Keys[20] := '2:abc';                    // tasma / eksik
  Keys[21] := '1:ab1:cd';
  Keys[22] := 'x:y';
  Keys[23] := '1:a2:bc';

  Chk('A1 yeni bicim parca0', VDbIdxPartOf(Enc('abc', 'xy'), 0) = 'abc');
  Chk('A2 yeni bicim parca1', VDbIdxPartOf(Enc('abc', 'xy'), 1) = 'xy');
  Chk('A3 eski #1 bicimi', VDbIdxPartOf('a' + #1 + 'bc' + #1 + 'd', 1) = 'bc');
  Chk('A4 bozuk/tasma', (VDbIdxPartOf('5:abc', 0) = '') and
    (VDbIdxPartOf('x:y', 0) = 'x:y') and (VDbIdxPartOf('x:y', 1) = '') and
    (VDbIdxPartOf('999999999999999999999:x', 0) = ''));

  ok := True;
  detail := '';
  for t := 0 to High(Ctypes) do
    for p := 0 to 2 do
      for i := 0 to NKEYS - 1 do
        for j := 0 to NKEYS - 1 do
        begin
          got := Sgn(VDbIdxPartCmp(Keys[i], Keys[j], p, Ctypes[t]));
          ref := Sgn(VDbIdxCmp(VDbIdxPartOf(Keys[i], p),
                               VDbIdxPartOf(Keys[j], p), Ctypes[t]));
          if got <> ref then
          begin
            ok := False;
            if detail = '' then
              detail := 't=' + IntToStr(Ctypes[t]) + ' p=' + IntToStr(p) +
                ' i=' + IntToStr(i) + ' j=' + IntToStr(j) +
                ' got=' + IntToStr(got) + ' ref=' + IntToStr(ref);
          end;
        end;
  Chk('B1 PartCmp == eski PartOf+Cmp (diferansiyel)', ok, detail);

  SetLength(Cts, 2);
  Cts[0] := VCT_INT;
  Cts[1] := VCT_INT;
  ok := True;
  detail := '';
  for i := 0 to NKEYS - 1 do
    for j := 0 to NKEYS - 1 do
    begin
      got := Sgn(VDbIdxMultiCmp(Keys[i], Keys[j], Cts));
      ref := 0;
      for p := 0 to 1 do
      begin
        ref := Sgn(VDbIdxCmp(VDbIdxPartOf(Keys[i], p),
                             VDbIdxPartOf(Keys[j], p), Cts[p]));
        if ref <> 0 then Break;
      end;
      if got <> ref then
      begin
        ok := False;
        if detail = '' then
          detail := 'i=' + IntToStr(i) + ' j=' + IntToStr(j) +
            ' got=' + IntToStr(got) + ' ref=' + IntToStr(ref);
      end;
    end;
  Chk('B2 MultiCmp == eski parca parca (diferansiyel)', ok, detail);
end;

var
  E: TEnv;
  d: string;
begin
  if ParamCount >= 1 then GDir := ParamStr(1) else GDir := 'multi_idx_cmp_work';
  d := IncludeTrailingPathDelimiter(GDir) + 'case';
  Wipe(d);
  TestComparator;

  OpenEnv(d, E);
  try
    Run(E, 'CREATE TABLE m(id INT PRIMARY KEY, a INT, b INT, v TEXT)');
    BulkInsert(E);
    Run(E, 'CREATE INDEX ix_ab ON m(a, b)');
    CheckQueries(E, 'C1 insert', False, False);
  finally
    CloseEnv(E);
  end;
  CheckDix('C2 insert', d, N_ROWS);

  OpenEnv(d, E);
  try
    CheckQueries(E, 'C3 reopen', False, False);
    // >=512 satir: toplu UPDATE (RebuildDiskIdxBulk / BuildSorted)
    Run(E, 'UPDATE m SET a = (a + 20) % 23 - 11 WHERE a IS NOT NULL');
    Run(E, 'UPDATE m SET b = (b + 50) % 13 WHERE b IS NOT NULL');
    CheckQueries(E, 'C4 toplu update', True, False);
  finally
    CloseEnv(E);
  end;
  CheckDix('C5 update disk', d, N_ROWS);

  OpenEnv(d, E);
  try
    CheckQueries(E, 'C6 reopen update', True, False);
    // >=512 satir: toplu DELETE
    Run(E, 'DELETE FROM m WHERE id >= 600');
    CheckQueries(E, 'C7 toplu delete', True, True);
  finally
    CloseEnv(E);
  end;
  CheckDix('C8 delete disk', d, 599);

  OpenEnv(d, E);
  try
    CheckQueries(E, 'C9 reopen delete', True, True);
  finally
    CloseEnv(E);
  end;

  WriteLn('---');
  WriteLn('TOPLAM PASS: ', GPass, ' FAIL: ', GFail);
  if GFail <> 0 then Halt(1);
end.
