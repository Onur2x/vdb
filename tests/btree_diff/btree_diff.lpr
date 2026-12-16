program btree_diff;
{ SKILL23 §1: B+Tree managed-string sahipligi deterministik rastgele
  differential kapisi.

  Referans: sirali TVDbSkipEntry listesi (Key, Value, Cov tam kopya).
  Her islemden sonra B+Tree ile referans karsilastirilir:
    - Count, CheckInvariants
    - All (tam sira + Key/Value/Cov)
    - Find, LowerBound
    - RankBefore (IncludeEqual False/True)
    - CountRange (HasLo/HasHi, LoInc/HiInc, uc durumlar)
  Kapsam:
    - ayni anahtar / farkli deger
    - ayni anahtar + ayni deger tekrari (farkli Cov olsa bile red)
    - bos Cov, uzun metin (anahtar/deger/Cov), bos anahtar ('')
    - MaxKeys=4, 8, 96 (bolunme, birlestirme, odunc alma, kok cokmesi)
    - basarisiz DeleteEntry'de out E bos
  Sabit seed; hata cikarsa islem numarasi ve seed yazilir. }

{$mode delphi}{$H+}

uses
  SysUtils, VDbSkipList, VDbBTree;

type
  TKeyCmp = class
    function Cmp(const A, B: string): Integer;
  end;

function TKeyCmp.Cmp(const A, B: string): Integer;
begin
  Result := CompareStr(A, B);
end;

var
  GPass, GFail: Integer;
  GSeed: Cardinal;
  GKC: TKeyCmp;

procedure Chk(const AName: string; AOk: Boolean; const ADetail: string);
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

function NextRand: Cardinal;
begin
  { Deterministik 32-bit LCG. }
  GSeed := GSeed * 1103515245 + 12345;
  Result := GSeed;
end;

function EntryCmp(const A, B: TVDbSkipEntry): Integer;
begin
  Result := CompareStr(A.Key, B.Key);
  if Result = 0 then Result := CompareStr(A.Value, B.Value);
end;

function RefFind(const Ref: TVDbSkipEntryArray; const AKey, AValue: string;
  out APos: Integer): Boolean;
var
  lo, hi, mid, c: Integer;
  probe: TVDbSkipEntry;
begin
  probe.Key := AKey;
  probe.Value := AValue;
  probe.Cov := '';
  lo := 0;
  hi := Length(Ref);
  while lo < hi do
  begin
    mid := (lo + hi) div 2;
    c := EntryCmp(Ref[mid], probe);
    if c < 0 then lo := mid + 1
    else hi := mid;
  end;
  APos := lo;
  Result := (lo < Length(Ref)) and (EntryCmp(Ref[lo], probe) = 0);
end;

procedure RefInsert(var Ref: TVDbSkipEntryArray; const E: TVDbSkipEntry);
var
  pos, i: Integer;
begin
  RefFind(Ref, E.Key, E.Value, pos);
  SetLength(Ref, Length(Ref) + 1);
  for i := High(Ref) downto pos + 1 do
    Ref[i] := Ref[i - 1];
  Ref[pos] := E;
end;

procedure RefDeleteAt(var Ref: TVDbSkipEntryArray; APos: Integer);
var
  i: Integer;
begin
  for i := APos to High(Ref) - 1 do
    Ref[i] := Ref[i + 1];
  SetLength(Ref, Length(Ref) - 1);
end;

function PickKey: string;
var
  r: Cardinal;
  i, n: Integer;
begin
  r := NextRand mod 100;
  if r < 3 then
    Result := ''                       { bos anahtar }
  else if r < 8 then
  begin
    { Uzun metin anahtar (200+ karakter). }
    Result := 'uzun_';
    n := 200 + Integer(NextRand mod 40);
    for i := 1 to n do
      Result := Result + Chr(Ord('a') + Integer(NextRand mod 26));
  end
  else if r < 25 then
    Result := 'k' + IntToStr(Integer(NextRand mod 5))  { yogun tekrar }
  else
    Result := 'k' + IntToStr(Integer(NextRand mod 40));
end;

function PickValue: string;
begin
  Result := 'v' + IntToStr(Integer(NextRand mod 4));
end;

function PickCov: string;
var
  r: Cardinal;
  n, i: Integer;
begin
  r := NextRand mod 10;
  if r < 4 then
    Result := ''
  else if r = 9 then
  begin
    Result := 'cov_';
    n := 180 + Integer(NextRand mod 50);
    for i := 1 to n do
      Result := Result + Chr(Ord('A') + Integer(NextRand mod 26));
  end
  else
    Result := 'c' + IntToStr(Integer(NextRand mod 7));
end;

{ Referans uzerinden turetilen degerleri B+Tree ile dogrular. }
function VerifyAll(T: TVDbBTree; const Ref: TVDbSkipEntryArray;
  out AErr: string): Boolean;
var
  Arr: TVDbSkipEntryArray;
  n, i, j, k, lb: Integer;
  E: TVDbSkipEntry;
  keys: array[0..8] of string;
  key: string;
  gotVal: string;
  found, allOk: Boolean;
  lo, hi: string;
  hasLo, hasHi, loInc, hiInc: Boolean;
  exp, got: Int64;
  c, cLo, cHi: Integer;
begin
  Result := False;
  AErr := '';
  if T.Count <> Length(Ref) then
  begin
    AErr := 'Count=' + IntToStr(T.Count) + ' ref=' + IntToStr(Length(Ref));
    Exit;
  end;
  AErr := T.CheckInvariants;
  if AErr <> '' then
  begin
    AErr := 'invariant: ' + AErr;
    Exit;
  end;
  n := T.All(Arr);
  if n <> Length(Ref) then
  begin
    AErr := 'All sayisi=' + IntToStr(n) + ' ref=' + IntToStr(Length(Ref));
    Exit;
  end;
  for i := 0 to n - 1 do
    if (Arr[i].Key <> Ref[i].Key) or (Arr[i].Value <> Ref[i].Value) or
       (Arr[i].Cov <> Ref[i].Cov) then
    begin
      AErr := 'All[' + IntToStr(i) + '] got=[' + Arr[i].Key + '|' +
        Arr[i].Value + '|' + Arr[i].Cov + '] ref=[' + Ref[i].Key + '|' +
        Ref[i].Value + '|' + Ref[i].Cov + ']';
      Exit;
    end;

  { Arama anahtarlari: referanstan + sinirlar. }
  keys[0] := '';
  keys[1] := 'k0';
  keys[2] := 'k2';
  keys[3] := 'k39';
  keys[4] := 'k4';
  keys[5] := 'kk';
  keys[6] := 'uzun_';
  keys[7] := 'zzz';
  keys[8] := 'k' + IntToStr(Integer(NextRand mod 40));
  for k := 0 to 8 do
  begin
    key := keys[k];
    { Find: anahtari eslesen ilk girdinin Value'su. }
    allOk := False;
    for j := 0 to High(Ref) do
      if Ref[j].Key = key then
      begin
        gotVal := Ref[j].Value;
        allOk := True;
        Break;
      end;
    found := T.Find(key, gotVal);
    if found <> allOk then
    begin
      AErr := 'Find(' + key + ') sonuc=' + BoolToStr(found, True) +
        ' beklenen=' + BoolToStr(allOk, True);
      Exit;
    end;
    if found and (gotVal <> Ref[j].Value) then
    begin
      AErr := 'Find(' + key + ') value=' + gotVal + ' beklenen=' + Ref[j].Value;
      Exit;
    end;

    { LowerBound: Key >= key ilk girdi. }
    lb := -1;
    for j := 0 to High(Ref) do
      if CompareStr(Ref[j].Key, key) >= 0 then
      begin
        lb := j;
        Break;
      end;
    found := T.LowerBound(key, E);
    if (lb >= 0) <> found then
    begin
      AErr := 'LowerBound(' + key + ') varlik=' + BoolToStr(found, True) +
        ' beklenen=' + BoolToStr(lb >= 0, True);
      Exit;
    end;
    if found and ((E.Key <> Ref[lb].Key) or (E.Value <> Ref[lb].Value) or
      (E.Cov <> Ref[lb].Cov)) then
    begin
      AErr := 'LowerBound(' + key + ') got=[' + E.Key + '|' + E.Value +
        '|' + E.Cov + '] beklenen=[' + Ref[lb].Key + '|' + Ref[lb].Value +
        '|' + Ref[lb].Cov + ']';
      Exit;
    end;

    { RankBefore IncludeEqual False/True. }
    exp := 0;
    for j := 0 to High(Ref) do
      if CompareStr(Ref[j].Key, key) < 0 then Inc(exp);
    got := T.RankBefore(key, GKC.Cmp, False);
    if got <> exp then
    begin
      AErr := 'RankBefore(' + key + ',False)=' + IntToStr(got) +
        ' beklenen=' + IntToStr(exp);
      Exit;
    end;
    exp := 0;
    for j := 0 to High(Ref) do
      if CompareStr(Ref[j].Key, key) <= 0 then Inc(exp);
    got := T.RankBefore(key, GKC.Cmp, True);
    if got <> exp then
    begin
      AErr := 'RankBefore(' + key + ',True)=' + IntToStr(got) +
        ' beklenen=' + IntToStr(exp);
      Exit;
    end;
  end;

  { CountRange: uc + (lo,hi) kombinasyonlari. }
  for k := 0 to 5 do
  begin
    case k of
      0: begin lo := 'k1'; hi := 'k3'; end;
      1: begin lo := 'k2'; hi := 'k2'; end;
      2: begin lo := ''; hi := 'k1'; end;
      3: begin lo := 'k38'; hi := 'k9'; end;   { lo > hi }
      4: begin lo := 'uzun_a'; hi := 'k5'; end;
      else begin lo := 'k0'; hi := 'zzz'; end;
    end;
    hasLo := (k <> 5);
    hasHi := True;
    if k = 0 then begin loInc := True; hiInc := True; end
    else if k = 1 then begin loInc := False; hiInc := True; end
    else if k = 2 then begin loInc := True; hiInc := False; end
    else if k = 3 then begin loInc := True; hiInc := True; end
    else if k = 4 then begin loInc := False; hiInc := False; end
    else begin loInc := True; hiInc := True; end;

    exp := 0;
    for j := 0 to High(Ref) do
    begin
      cLo := CompareStr(Ref[j].Key, lo);
      cHi := CompareStr(Ref[j].Key, hi);
      allOk := True;
      if hasLo then
      begin
        if loInc then allOk := allOk and (cLo >= 0)
        else allOk := allOk and (cLo > 0);
      end;
      if hasHi then
      begin
        if hiInc then allOk := allOk and (cHi <= 0)
        else allOk := allOk and (cHi < 0);
      end;
      if allOk then Inc(exp);
    end;
    got := T.CountRange(lo, hi, hasLo, hasHi, loInc, hiInc, GKC.Cmp);
    if got <> exp then
    begin
      AErr := 'CountRange(' + lo + ',' + hi + ',hl=' +
        BoolToStr(hasLo, True) + ',hh=' + BoolToStr(hasHi, True) +
        ',li=' + BoolToStr(loInc, True) + ',hi=' + BoolToStr(hiInc, True) +
        ')=' + IntToStr(got) + ' beklenen=' + IntToStr(exp);
      Exit;
    end;
  end;
  { HasLo/HasHi False durumlari: tam kume. }
  got := T.CountRange('zzz', '', False, False, True, True, GKC.Cmp);
  if got <> Length(Ref) then
  begin
    AErr := 'CountRange(tam)=' + IntToStr(got) + ' beklenen=' +
      IntToStr(Length(Ref));
    Exit;
  end;
  got := T.CountRange('', 'k0', False, True, True, True, GKC.Cmp);
  exp := 0;
  for j := 0 to High(Ref) do
    if CompareStr(Ref[j].Key, 'k0') <= 0 then Inc(exp);
  if got <> exp then
  begin
    AErr := 'CountRange(hasLo=False,k0)=' + IntToStr(got) + ' beklenen=' +
      IntToStr(exp);
    Exit;
  end;
  Result := True;
end;

procedure RunTree(AMaxKeys, AOPS: Integer);
var
  T: TVDbBTree;
  Ref: TVDbSkipEntryArray;
  E, Probe, RefE: TVDbSkipEntry;
  pos, i, op, kind, seedWas: Integer;
  key, val, cov: string;
  ok, insRes, delRes, exists: Boolean;
  err, detail: string;
  testName: string;
begin
  testName := 'BD maxkeys=' + IntToStr(AMaxKeys);
  GSeed := 20261216 + Cardinal(AMaxKeys);
  seedWas := Integer(GSeed);
  err := '';
  T := TVDbBTree.Create(nil, AMaxKeys);
  try
    ok := True;
    detail := '';
    for op := 1 to AOPS do
    begin
      kind := Integer(NextRand mod 100);
      if kind < 65 then
      begin
        { INSERT }
        key := PickKey;
        val := PickValue;
        cov := PickCov;
        Probe.Key := key; Probe.Value := val; Probe.Cov := cov;
        exists := RefFind(Ref, key, val, pos);
        insRes := T.Insert(key, val, cov);
        if insRes = exists then
        begin
          ok := False;
          detail := 'op=' + IntToStr(op) + ' Insert sonuc=' +
            BoolToStr(insRes, True) + ' beklenen=' + BoolToStr(not exists, True);
          Break;
        end;
        if insRes then
          RefInsert(Ref, Probe);
      end
      else if kind < 85 then
      begin
        { DELETEENTRY: mevcut ya da olmayan. }
        if (Length(Ref) > 0) and (NextRand mod 100 < 70) then
        begin
          pos := Integer(NextRand mod Cardinal(Length(Ref)));
          key := Ref[pos].Key;
          val := Ref[pos].Value;
          RefE := Ref[pos];
        end
        else
        begin
          key := PickKey;
          val := PickValue;
          RefE := Default(TVDbSkipEntry);
        end;
        exists := RefFind(Ref, key, val, pos);
        if exists then RefE := Ref[pos];
        E.Key := 'SENTINEL'; E.Value := 'SENTINEL'; E.Cov := 'SENTINEL';
        delRes := T.DeleteEntry(key, val, E);
        if delRes <> exists then
        begin
          ok := False;
          detail := 'op=' + IntToStr(op) + ' DeleteEntry sonuc=' +
            BoolToStr(delRes, True) + ' beklenen=' + BoolToStr(exists, True);
          Break;
        end;
        if exists then
        begin
          if (E.Key <> RefE.Key) or (E.Value <> RefE.Value) or
             (E.Cov <> RefE.Cov) then
          begin
            ok := False;
            detail := 'op=' + IntToStr(op) + ' DeleteEntry alanlari got=[' +
              E.Key + '|' + E.Value + '|' + E.Cov + '] ref=[' + RefE.Key +
              '|' + RefE.Value + '|' + RefE.Cov + ']';
            Break;
          end;
          RefDeleteAt(Ref, pos);
        end
        else
        begin
          { Basarisiz DeleteEntry'de out E bos olmali. }
          if (E.Key <> '') or (E.Value <> '') or (E.Cov <> '') then
          begin
            ok := False;
            detail := 'op=' + IntToStr(op) + ' basarisiz DeleteEntry out E bos degil: [' +
              E.Key + '|' + E.Value + '|' + E.Cov + ']';
            Break;
          end;
        end;
      end
      else
      begin
        { DELETE (bool sozlesmesi) }
        if (Length(Ref) > 0) and (NextRand mod 100 < 60) then
        begin
          pos := Integer(NextRand mod Cardinal(Length(Ref)));
          key := Ref[pos].Key;
          val := Ref[pos].Value;
        end
        else
        begin
          key := PickKey;
          val := PickValue;
        end;
        exists := RefFind(Ref, key, val, pos);
        delRes := T.Delete(key, val);
        if delRes <> exists then
        begin
          ok := False;
          detail := 'op=' + IntToStr(op) + ' Delete sonuc=' +
            BoolToStr(delRes, True) + ' beklenen=' + BoolToStr(exists, True);
          Break;
        end;
        if exists then RefDeleteAt(Ref, pos);
      end;

      if op mod 2 = 0 then
      begin
        if not VerifyAll(T, Ref, err) then
        begin
          ok := False;
          detail := 'op=' + IntToStr(op) + ' dogrulama: ' + err;
          Break;
        end;
      end;
    end;

    if ok then
      if not VerifyAll(T, Ref, err) then
      begin
        ok := False;
        detail := 'final dogrulama: ' + err;
      end;
    Chk(testName, ok, detail + ' seed=' + IntToStr(seedWas) +
      ' son_ref=' + IntToStr(Length(Ref)) + ' yukseklik=' +
      IntToStr(T.Height) + ' yaprak=' + IntToStr(T.LeafCount));
    if not ok then
      WriteLn('  yeniden uret: MaxKeys=', AMaxKeys, ' ilk_seed=', seedWas,
        ' ilk_islem=', detail);
    { Agac bosalt/birak: son temizlik. }
    T.Clear;
    Chk(testName + ' Clear', (T.Count = 0) and (T.CheckInvariants = ''),
      'count=' + IntToStr(T.Count));
  finally
    T.Free;
  end;
end;

var
  T0: TVDbBTree;
  E0: TVDbSkipEntry;

begin
  GPass := 0;
  GFail := 0;
  GKC := TKeyCmp.Create;
  try
    RunTree(4, 900);
    RunTree(8, 900);
    RunTree(96, 900);

    { Sinir: MaxKeys=4 bos agacta silme/arama. }
    T0 := TVDbBTree.Create(nil, 4);
    try
      E0.Key := 'x'; E0.Value := 'y'; E0.Cov := 'z';
      Chk('BD bos silme', (not T0.Delete('x', 'y')) and
        (not T0.DeleteEntry('x', 'y', E0)) and
        (E0.Key = '') and (E0.Cov = '') and (T0.Count = 0) and
        (T0.CheckInvariants = ''), 'bos agac');
    finally
      T0.Free;
    end;
  finally
    GKC.Free;
  end;

  WriteLn('SONUC: ', GPass, ' PASS, ', GFail, ' FAIL');
  if GFail > 0 then Halt(1);
end.
