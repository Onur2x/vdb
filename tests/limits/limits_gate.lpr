program limits_gate;
{ v3.37 KALICI REGRESYON KAPISI - SKILL2 §25 / SKILL3 §12 kaynak sinirlari.
  Amac: "sinirsiz" iddiasini kaldirmak. Her kontrol, asimda motorun
  COKMEDIGINI ve veritabaninin BOZULMADIGINI olcer:
    - asiri buyuk SQL cumlesi  -> kontrollu ecLimit
    - asiri buyuk tek deger    -> kontrollu ecLimit
    - asiri buyuk LIMIT        -> kontrollu ecLimit
    - belgelenen sayfa/boy/islem tavanlari makul ve tutarli
  Sinirdan SONRA ayni veritabani normal calismaya devam etmelidir; bu,
  hatanin islemi geri alip dosyayi gecerli biraktiginin kanitidir. }
{$mode delphi}{$H+}
uses
  {$IFDEF UNIX}cthreads,{$ENDIF}
  SysUtils, Classes, VDbFactory, VDbBackendApi, VDbBackendV3, VDbTable,
  VDbSql, VDbErr, VDbTypes, VDbPage, VDbPageStore, VDbExecutor, VDbCrc32,
  VDbIdxFile;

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
end;

procedure Wipe(const D: string);
var
  sr: TSearchRec;
  d2: string;
begin
  d2 := IncludeTrailingPathDelimiter(D);
  ForceDirectories(d2);
  if FindFirst(d2 + '*', faAnyFile, sr) = 0 then
  begin
    repeat
      if (sr.Name <> '.') and (sr.Name <> '..') then
        SysUtils.DeleteFile(d2 + sr.Name);
    until FindNext(sr) <> 0;
    FindClose(sr);
  end;
end;

var
  Be: TVdbBackendV3;
  Tb: TVTableDb;
  Sq: TVSql;

function IntQ(const ASql: string): Int64;
var
  r: TSqlResult;
begin
  Result := -1;
  r := Sq.Exec(ASql);
  if (Length(r.Rows) > 0) and (Length(r.Rows[0]) > 0) then
    Result := StrToInt64Def(Trim(r.Rows[0][0]), -1);
end;

{ Bir cumlenin EVDbException + verilen kod ile reddedildigini olcer. }
function RejectedWith(const ASql: string; ACode: TVDbErrorCode;
  out AMsg: string): Boolean;
var
  r: TSqlResult;
begin
  Result := False;
  AMsg := '';
  try
    r := Sq.Exec(ASql);
    AMsg := 'hata yok (kabul edildi)';
  except
    on E: EVDbException do
    begin
      Result := E.ErrorCode = ACode;
      AMsg := VDbErrorName(E.ErrorCode) + ': ' + E.Message;
    end;
    on E: Exception do
      AMsg := E.ClassName + ': ' + E.Message;
  end;
end;

procedure RunLsnWrapTest(const APath: string);
var
  St: TVDbPageStore;
  raised: Boolean;
  msg: string;
begin
  if FileExists(APath) then SysUtils.DeleteFile(APath);
  St := TVDbPageStore.Create(APath);
  try
    St.OpenEx(True, False, 0);
    St.SetLSN(High(LongWord));
    raised := False;
    msg := '';
    try
      St.NextLSN;
      msg := 'hata yok (sardi: LSN=' + IntToStr(St.LSN) + ')';
    except
      on E: EVDbException do
      begin
        raised := E.ErrorCode = ecLimit;
        msg := VDbErrorName(E.ErrorCode) + ': ' + E.Message;
      end;
      on E: Exception do
        msg := E.ClassName + ': ' + E.Message;
    end;
    Chk('L7 NextLSN $FFFFFFFF sarmadan kontrollu ecLimit ile reddedildi',
      raised, msg);
    Chk('L7 reddedilen NextLSN LSN degerini degistirmedi',
      St.LSN = High(LongWord), IntToStr(St.LSN));
    St.SetLSN(1);
    St.Close;
  finally
    St.Free;
  end;
end;

procedure RunIdxGuardTest(const ADir: string);
var
  idxPath: string;
  f: TFileStream;
  h: TVdbIdxHeader;
  tagCount: LongWord;
  entries: TVdbIdxEntryArray;
  hdr2: TVdbIdxHeader;
  tags2: TVdbIdxTagArray;
  err, msg: string;
  loaded: Boolean;
  i: Integer;
begin
  idxPath := IncludeTrailingPathDelimiter(ADir) + 'huge_tags.idx';
  FillChar(h, SizeOf(h), 0);
  h.Magic := VDB_IDX_MAGIC;
  h.Ver := VDB_IDX_VER;
  h.PageSize := 4096;
  h.Count := 0;
  tagCount := $20000000;
  Move(tagCount, h.Reserved[8], 4);
  h.HdrCrc := VDbCrc32Of(h, VDB_IDX_CRC_LEN);
  f := TFileStream.Create(idxPath, fmCreate);
  try
    f.WriteBuffer(h, VDB_IDX_HDR_SIZE);
  finally
    f.Free;
  end;
  loaded := VDbIdxLoadEx(idxPath, entries, hdr2, tags2, err);
  Chk('L8 2 GB ustu etiket bolumu kontrollu ret',
    (not loaded) and (Pos('sinir', err) > 0),
    'loaded=' + BoolToStr(loaded, True) + ' err=' + err);

  { Legacy (VER 1) dev kayit sayisi: LongWord carpimi degil Int64 sinir. }
  idxPath := IncludeTrailingPathDelimiter(ADir) + 'huge_count.idx';
  FillChar(h, SizeOf(h), 0);
  h.Magic := VDB_IDX_MAGIC;
  h.Ver := VDB_IDX_VER_LEGACY;
  h.PageSize := 4096;
  h.Count := $10000000;
  h.HdrCrc := VDbCrc32Of(h, VDB_IDX_CRC_LEN);
  f := TFileStream.Create(idxPath, fmCreate);
  try
    f.WriteBuffer(h, VDB_IDX_HDR_SIZE);
  finally
    f.Free;
  end;
  loaded := VDbIdxLoadEx(idxPath, entries, hdr2, tags2, err);
  Chk('L8 legacy 2 GB ustu kayit bolumu kontrollu ret',
    (not loaded) and (Pos('sinir', err) > 0),
    'loaded=' + BoolToStr(loaded, True) + ' err=' + err);

  { Kucuk gecerli idx gidis-donus: normal yol bozulmadi. }
  idxPath := IncludeTrailingPathDelimiter(ADir) + 'ok.idx';
  SetLength(entries, 2);
  entries[0].Key := QWord(123456789);
  entries[0].PageNo := 7;
  entries[0].Slot := 3;
  entries[0].Pad := 0;
  entries[1].Key := QWord($FFFFFFFF00000001);
  entries[1].PageNo := 4000000;
  entries[1].Slot := 12;
  entries[1].Pad := 0;
  SetLength(tags2, 1);
  tags2[0].Tag := 42;
  tags2[0].Count := 99;
  VDbIdxSaveEx(idxPath, entries, tags2, 5, 9, 4096 * 9);
  loaded := VDbIdxLoadEx(idxPath, entries, hdr2, tags2, err);
  Chk('L8 kucuk idx gidis-donus basarili',
    loaded and (hdr2.Count = 2) and (Length(entries) = 2) and
    (entries[0].PageNo = 7) and (entries[1].PageNo = 4000000) and
    (entries[1].Slot = 12) and (Length(tags2) = 1) and (tags2[0].Count = 99),
    'loaded=' + BoolToStr(loaded, True) + ' err=' + err);
  msg := '';
  for i := 0 to High(entries) do
    if entries[i].PageNo = 0 then msg := 'bozuk';
  Chk('L8 okunan idx icerigi korundu', msg = '', msg);
end;

{ L9: SKILL23 §5/64-bit: aggregate JOIN 2M eslesme tavanina takilmamali.
  COUNT(*) eslesme satirlarini materyalize etmez; 100 x 20001 satir
  = 2.000.100 eslesme 2M sinirini asar. Hem akisli/hash join (indekssiz)
  hem TryJoinAgg (indeksli) yolu sinaniyor. Non-agg SELECT ayni siniri
  korumali; WHERE yanlis (ja.v+jb.v=0) oldugu icin satir birikmeden
  eslesme sayaci dolar (hizli red). }
procedure RunJoinAggLimit(const ADir: string);
var
  rows: string;
  i, j, base: Integer;
  n: Int64;
  ok: Boolean;
  msg: string;
  function TryCount(const ASql: string; out AMsg: string): Int64;
  var
    r: TSqlResult;
  begin
    Result := -1;
    AMsg := '';
    try
      r := Sq.Exec(ASql);
      if (Length(r.Rows) > 0) and (Length(r.Rows[0]) > 0) then
        Result := StrToInt64Def(Trim(r.Rows[0][0]), -1);
    except
      on E: EVDbException do
        AMsg := VDbErrorName(E.ErrorCode) + ': ' + E.Message;
      on E: Exception do
        AMsg := E.ClassName + ': ' + E.Message;
    end;
  end;
begin
  Sq.Exec('CREATE TABLE ja (id INTEGER PRIMARY KEY, v INTEGER)');
  Sq.Exec('CREATE TABLE jb (id INTEGER PRIMARY KEY, v INTEGER)');
  rows := '';
  for i := 0 to 99 do
  begin
    if i > 0 then rows := rows + ',';
    rows := rows + Format('(%d,1)', [i + 1]);
  end;
  Sq.Exec('INSERT INTO ja VALUES ' + rows);
  base := 0;
  while base < 20001 do
  begin
    rows := '';
    for j := 0 to 499 do
    begin
      if base + j >= 20001 then Break;
      if j > 0 then rows := rows + ',';
      rows := rows + Format('(%d,1)', [base + j + 1]);
    end;
    Sq.Exec('INSERT INTO jb VALUES ' + rows);
    Inc(base, 500);
  end;
  Chk('L9 hazirlik: 100 x 20001 = 2.000.100 eslesme',
    (IntQ('SELECT COUNT(*) FROM ja') = 100) and
    (IntQ('SELECT COUNT(*) FROM jb') = 20001));

  n := TryCount('SELECT COUNT(*) FROM ja JOIN jb ON ja.v = jb.v', msg);
  Chk('L9a indekssiz akisli/hash JOIN COUNT(*) 2M eslesmeyi asar',
    n = 2000100, 'n=' + IntToStr(n) + ' ' + msg);
  ok := RejectedWith(
    'SELECT ja.id FROM ja JOIN jb ON ja.v = jb.v WHERE ja.v + jb.v = 0',
    ecLimit, msg);
  Chk('L9b indekssiz JOIN non-agg 2M siniri korunur', ok, msg);

  Sq.Exec('CREATE INDEX ix_jb_v ON jb(v)');
  n := TryCount('SELECT COUNT(*) FROM ja JOIN jb ON ja.v = jb.v', msg);
  Chk('L9c indeksli JOIN COUNT(*) 2M eslesmeyi asar',
    n = 2000100, 'n=' + IntToStr(n) + ' ' + msg);
  ok := RejectedWith(
    'SELECT ja.id FROM ja JOIN jb ON ja.v = jb.v WHERE ja.v + jb.v = 0',
    ecLimit, msg);
  Chk('L9d indeksli JOIN non-agg 2M siniri korunur', ok, msg);
  { Aggregate + WHERE yanlis: eslesme var, satir yok -> COUNT=0, sinir yok.
    (Sinir eslesme sayacinda oldugu icin bu da 2M eslesmeyi gecmeli.) }
  n := TryCount('SELECT COUNT(*) FROM ja JOIN jb ON ja.v = jb.v ' +
    'WHERE ja.v + jb.v = 0', msg);
  Chk('L9e JOIN COUNT(*) WHERE yanlis: 2M eslesme sonrasi 0 satir',
    n = 0, 'n=' + IntToStr(n) + ' ' + msg);
end;

var
  bigSql, bigVal, msg: string;
  i: Integer;
  ok: Boolean;

begin
  GPass := 0;
  GFail := 0;
  GDir := GetTempDir + 'vdb_lim_' + IntToStr(GetProcessID);
  Wipe(GDir);
  GDb := IncludeTrailingPathDelimiter(GDir) + 'lim.odb';
  Be := TVdbBackendV3.Create(GDb);
  Tb := TVTableDb.CreateBackend(Be);
  Tb.Open(GDir);
  Sq := TVSql.Create(Tb);
  try
    Sq.Exec('CREATE TABLE t (id INTEGER PRIMARY KEY, v TEXT)');
    for i := 1 to 5 do
      Sq.Exec('INSERT INTO t (id, v) VALUES (' + IntToStr(i) + ', ''s' + IntToStr(i) + ''')');
    Chk('L0 hazirlik: 5 satir', IntQ('SELECT COUNT(*) FROM t') = 5);

    { L1: SQL cumlesi boyu - VDB_MAX_SQL_STMT (4 MB) asimi. }
    SetLength(bigSql, VDB_MAX_SQL_STMT + 1);
    for i := 1 to Length(bigSql) do bigSql[i] := ' ';
    bigSql[1] := 'S'; bigSql[2] := 'E'; bigSql[3] := 'L';
    bigSql[4] := 'E'; bigSql[5] := 'C'; bigSql[6] := 'T';
    bigSql[7] := ' '; bigSql[8] := '1';
    ok := RejectedWith(bigSql, ecLimit, msg);
    Chk('L1 asiri buyuk SQL kontrollu ecLimit ile reddedildi', ok,
      'boy=' + IntToStr(Length(bigSql)) + ' ' + msg);
    Chk('L1 reddedilen cumle veri birakmadi', IntQ('SELECT COUNT(*) FROM t') = 5);
    bigSql := '';

    { L2: sinir icindeki normal cumle hala calisir. }
    Chk('L2 sinir sonrasi normal sorgu calisiyor',
      IntQ('SELECT COUNT(*) FROM t WHERE id <= 3') = 3);

    { L3: cok buyuk INSERT cumlesi. NOT: SQL yolunda VDB_MAX_SQL_STMT (4 MB)
      tek deger sinirindan (16 MB) KUCUK oldugu icin burada once cumle
      siniri atesler; VDB_MAX_VALUE API duzeyinde (Put) ayrica gecerlidir.
      Olculen sey: dev bir INSERT motoru cokertmiyor ve veri birakmiyor. }
    SetLength(bigVal, VDB_MAX_VALUE + 16);
    for i := 1 to Length(bigVal) do bigVal[i] := 'x';
    ok := RejectedWith('INSERT INTO t (id, v) VALUES (99, ''' + bigVal + ''')',
      ecLimit, msg);
    Chk('L3 asiri buyuk INSERT kontrollu ecLimit ile reddedildi', ok,
      'boy=' + IntToStr(Length(bigVal)) + ' ' + msg);
    bigVal := '';
    Chk('L3 reddedilen INSERT satir birakmadi',
      IntQ('SELECT COUNT(*) FROM t') = 5);
    Chk('L3 tablo hala sorgulanabilir',
      IntQ('SELECT COUNT(*) FROM t WHERE id = 99') = 0);

    { L4: LIMIT ust siniri - parser 2M ustunu reddeder. }
    ok := RejectedWith('SELECT * FROM t LIMIT ' +
      IntToStr(VDB_MAX_RESULT_ROWS + 1), ecLimit, msg);
    Chk('L4 asiri buyuk LIMIT kontrollu ecLimit ile reddedildi', ok, msg);
    Chk('L4 sinir icindeki LIMIT calisiyor',
      IntQ('SELECT COUNT(*) FROM t LIMIT 10') = 5);

    { L5: belgelenen tavanlar makul ve tutarli. }
    Chk('L5 sayfa tavani tanimli ve 2^24 uzeri',
      VDB_MAX_PAGES >= $00FFFFFF, IntToStr(VDB_MAX_PAGES));
    Chk('L5 veritabani boyu tavani 1 TiB',
      VDB_MAX_DB_BYTES = Int64(1024) * 1024 * 1024 * 1024,
      IntToStr(VDB_MAX_DB_BYTES));
    Chk('L5 islem sayfa tavani pozitif ve DB tavanindan kucuk',
      (VDB_MAX_TXN_PAGES > 0) and
      (Int64(VDB_MAX_TXN_PAGES) * VDB_PAGE_SIZE <= VDB_MAX_DB_BYTES),
      IntToStr(VDB_MAX_TXN_PAGES));
    Chk('L5 onbellek tavani 65536 sayfa (256 MB)',
      VDB_MAX_POOL * VDB_PAGE_SIZE = 256 * 1024 * 1024,
      IntToStr(VDB_MAX_POOL));
    Chk('L5 tek SQL cumlesi tavani 4 MB',
      VDB_MAX_SQL_STMT = 4 * 1024 * 1024, IntToStr(VDB_MAX_SQL_STMT));
    Chk('L5 tek deger tavani 16 MB',
      VDB_MAX_VALUE = 16 * 1024 * 1024, IntToStr(VDB_MAX_VALUE));
    Chk('L5 sonuc satiri tavani 2M',
      VDB_MAX_RESULT_ROWS = 2000000, IntToStr(VDB_MAX_RESULT_ROWS));
    Chk('L5 sayfa tavani ile DB tavani tutarli (gercek tavan 64 GiB)',
      (Int64(VDB_MAX_PAGES) * VDB_PAGE_SIZE <= VDB_MAX_DB_BYTES) and
      (Int64(VDB_MAX_PAGES) * VDB_PAGE_SIZE = Int64(64) * 1024 * 1024 * 1024 - VDB_PAGE_SIZE),
      'pages=' + IntToStr(VDB_MAX_PAGES) + ' bytes=' +
      IntToStr(Int64(VDB_MAX_PAGES) * VDB_PAGE_SIZE));

    { L7-L8: SKILL23 §5 32/64 denetimi - LSN sarma ve idx 2 GB tavanlari. }
    RunLsnWrapTest(IncludeTrailingPathDelimiter(GDir) + 'lsn_wrap.odb');
    RunIdxGuardTest(GDir);

    { L6: sinirlardan sonra kapanis + yeniden acilis temiz olmali. }
    FreeAndNil(Sq);
    FreeAndNil(Tb);
    Be := nil;
    Chk('L6 sinir denemelerinden sonra yalniz .odb kalir',
      (not FileExists(GDb + '.wal')) and (not FileExists(GDb + '.gen')),
      'wal=' + BoolToStr(FileExists(GDb + '.wal'), True) +
      ' gen=' + BoolToStr(FileExists(GDb + '.gen'), True));

    Be := TVdbBackendV3.Create(GDb);
    Tb := TVTableDb.CreateBackend(Be);
    Tb.Open(GDir);
    Sq := TVSql.Create(Tb);
    Chk('L6 yeniden acilista veri bozulmadi',
      IntQ('SELECT COUNT(*) FROM t') = 5,
      'satir=' + IntToStr(IntQ('SELECT COUNT(*) FROM t')));

    { L9: SKILL23 §5/64-bit aggregate JOIN 2M siniri. L6'dan sonra:
      indexli buyuk tablolar .gen kalintisi L6'nin dosya kumesi kontrolunu
      etkilemesin (L6'nin olctugu yol degismesin). }
    RunJoinAggLimit(GDir);
  finally
    FreeAndNil(Sq);
    FreeAndNil(Tb);
    Be := nil;
  end;
  WriteLn;
  WriteLn('SONUC: ', GPass, ' PASS, ', GFail, ' FAIL');
  if GFail > 0 then Halt(1);
end.
