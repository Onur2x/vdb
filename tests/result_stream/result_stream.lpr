program result_stream;
{ SKILL22 (P7) KALICI REGRESYON KAPISI — akisli SELECT imleci (result_stream)
  parca parca okurken motorun erken durmasi.

  OLCULEN HATA (P1-D result_stream, 1M satir):
    `TVdbRowCursor.NextChunk(256)` her cagrida 256 satir donduruyordu; ancak
    backend callback'i False dondugunde `TVdbHeap.ScanAllRawPaged` bunu
    yok sayiyor ve TUM dosyayi her parca icin bastan sona tariyordu.
    Sonuc: icerik dogru, ama imlec O(n^2) geziyordu (1M satirda ~351 s).

  KOK NEDEN:
    `TScanRawPageProc` `procedure` idi (Bool sonuc yoktu); backend
    `StreamCbRawPaged` parca dolunca yalniz `FStreamAbort := True` yapiyor,
    heap dongusu sonraki sayfalari okumaya devam ediyordu.

  DUZELTME (P7):
    `TScanRawPageProc = function(...): Boolean`; `StreamCbRawPaged` False
    donunce `ScanAllRawPaged` donguyu aninda kirar (aborted bayragi; hem
    normal hucre hem overflow dongusu hem pencere dongusu). Boylece ilk
    parca yalniz ilk sayfa penceresini (VDB_PF_WINDOW = 64) gorur.

  BU KAPI NEYI OLCER (zamanlama ESIGI YOK):
    S0  kurulum: N satir, buyuk payload -> dosyada cok sayida heap sayfasi
    S1  taze backend'de ilk NextChunk(256) sonrasi sayfa cache MISS sayisi
        dosya sayfa sayisinin kucuk bir kesri olmali. Eski kodda ilk parca
        tum heap sayfalarini okudugu icin miss ~= tum sayfalar olurdu;
        yeni kodda yalniz ilk prefetch penceresi + meta sayfalari okunur.
    S2  imlec tum parcalari eksiksiz/tekrarsiz/bozulmadan dondurur:
        parca boyutlari, id sirasi, payload icerigi, toplam satir.
    S3  son parca sonrasi NextChunk tekrar False (kopya satir yok).
    S4  LIMIT'li akisli imlec de erken durur ve dogru satirlari verir.
}
{$mode delphi}{$H+}
uses
  {$IFDEF UNIX}cthreads,{$ENDIF}
  SysUtils, Classes
  {$IFDEF WINDOWS}, Windows{$ENDIF}
  , VDbFactory, VDbBackendApi, VDbBackendV3, VDbTable, VDbSql, VDbErr;

const
  N_ROWS = 5000;
  BATCH = 100;
  PAYLOAD_LEN = 1000;
  STEP = 256;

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

function PayloadOf(AId: Integer): string;
begin
  Result := StringOfChar(Chr(Ord('A') + (AId mod 26)), PAYLOAD_LEN);
end;

procedure BulkInsert(E: TEnv);
var
  i, k: Integer;
  b, p: string;
begin
  Run(E, 'BEGIN');
  b := '';
  k := 0;
  for i := 1 to N_ROWS do
  begin
    p := PayloadOf(i);
    if b <> '' then b := b + ',';
    b := b + Format('(%d,''%s'')', [i, p]);
    Inc(k);
    if (k = BATCH) or (i = N_ROWS) then
    begin
      Run(E, 'INSERT INTO s VALUES ' + b);
      b := '';
      k := 0;
    end;
  end;
  Run(E, 'COMMIT');
end;

procedure CheckAllChunks(E: TEnv);
var
  cur: TVdbRowCursor;
  part: TSqlResult;
  seen: array of Boolean;
  i, k, id, n, total, chunks, badId, badPayload, badSize: Integer;
  got: Boolean;
begin
  SetLength(seen, N_ROWS + 1);
  for i := 0 to N_ROWS do seen[i] := False;
  total := 0;
  chunks := 0;
  badId := 0;
  badPayload := 0;
  badSize := 0;
  cur := E.Sq.OpenCursor('SELECT id, p FROM s', nil, nil);
  try
    while cur.NextChunk(STEP, part) do
    begin
      n := Length(part.Rows);
      Inc(chunks);
      if (n <= 0) or (n > STEP) then Inc(badSize);
      for k := 0 to n - 1 do
      begin
        if Length(part.Rows[k]) < 2 then
        begin
          Inc(badId);
          Continue;
        end;
        id := StrToIntDef(Trim(part.Rows[k][0]), -1);
        if (id < 1) or (id > N_ROWS) or seen[id] then
          Inc(badId)
        else
          seen[id] := True;
        if id >= 1 then
        begin
          if Trim(part.Rows[k][1]) <> PayloadOf(id) then
            Inc(badPayload);
        end;
        Inc(total);
      end;
    end;
    { Tukendikten sonra tekrar cagri bos donmeli (kopya yok). }
    got := cur.NextChunk(STEP, part);
    Chk('S3 tukenmis imlec tekrar bos', not got,
      'tekrar=' + BoolToStr(got, True) + ' rows=' + IntToStr(Length(part.Rows)));
  finally
    cur.Free;
  end;
  Chk('S2a parca boyutlari gecerli', badSize = 0,
    'hatali_parca=' + IntToStr(badSize));
  Chk('S2b tum id''ler tekil ve aralikta', badId = 0,
    'hatali=' + IntToStr(badId));
  Chk('S2c tum payload''lar dogru', badPayload = 0,
    'hatali=' + IntToStr(badPayload));
  Chk('S2d toplam satir', total = N_ROWS,
    'toplam=' + IntToStr(total));
  Chk('S2e parca sayisi', chunks = ((N_ROWS + STEP - 1) div STEP),
    'parca=' + IntToStr(chunks));
end;

procedure CheckFirstChunkStopsEarly(E: TEnv);
var
  cur: TVdbRowCursor;
  part: TSqlResult;
  st: TVdbCacheStats;
  fsize, pages, misses, hits, hitsBefore, missesBefore, touched: Int64;
  h: THandle;
  lo, hi: LongWord;
  ok: Boolean;
begin
  fsize := 0;
  h := CreateFile(PChar(IncludeTrailingPathDelimiter(GDir) + 't.odb'),
    GENERIC_READ, FILE_SHARE_READ or FILE_SHARE_WRITE or FILE_SHARE_DELETE,
    nil, OPEN_EXISTING, FILE_ATTRIBUTE_NORMAL, 0);
  if h <> INVALID_HANDLE_VALUE then
  begin
    lo := GetFileSize(h, @hi);
    fsize := Int64(lo) or (Int64(hi) shl 32);
    CloseHandle(h);
  end;
  pages := fsize div 4096;
  st := E.Be.GetCacheStats;
  ok := st.Supported;
  hitsBefore := st.Hits;
  missesBefore := st.Misses;
  cur := E.Sq.OpenCursor('SELECT id, p FROM s', nil, nil);
  try
    ok := cur.NextChunk(STEP, part) and ok;
    Chk('S1a ilk parca 256 satir',
      ok and (Length(part.Rows) = STEP),
      'rows=' + IntToStr(Length(part.Rows)) +
      ' streamed=' + BoolToStr(cur.FStreamed, True));
  finally
    cur.Free;
  end;
  st := E.Be.GetCacheStats;
  misses := st.Misses;
  hits := st.Hits;
  touched := (hits - hitsBefore) + (misses - missesBefore);
  Chk('S1b ilk parca tum sayfalari okumaz (erisilen sayfa sinirli)',
    ok and (pages > 300) and (touched > 0) and (touched < (pages div 3)),
    'erisilen_sayfa=' + IntToStr(touched) + ' hits_delta=' +
    IntToStr(hits - hitsBefore) + ' misses_delta=' +
    IntToStr(misses - missesBefore) + ' dosya_sayfa=' + IntToStr(pages) +
    ' esik=' + IntToStr(pages div 3));
end;

procedure CheckLimitChunks(E: TEnv);
var
  cur: TVdbRowCursor;
  part: TSqlResult;
  total, k, id, bad: Integer;
  got: Boolean;
begin
  total := 0;
  bad := 0;
  cur := E.Sq.OpenCursor('SELECT id FROM s LIMIT 300', nil, nil);
  try
    while cur.NextChunk(64, part) do
    begin
      for k := 0 to Length(part.Rows) - 1 do
      begin
        id := StrToIntDef(Trim(part.Rows[k][0]), -1);
        Inc(total);
        if id <> total then Inc(bad);
      end;
    end;
    got := cur.NextChunk(64, part);
  finally
    cur.Free;
  end;
  Chk('S4a LIMIT 300 satirlari sirayla', (total = 300) and (bad = 0),
    'toplam=' + IntToStr(total) + ' hatali=' + IntToStr(bad));
  Chk('S4b LIMIT sonrasi bos', not got,
    'tekrar=' + BoolToStr(got, True));
end;

var
  E: TEnv;
begin
  GDir := IncludeTrailingPathDelimiter(ExtractFilePath(ParamStr(0)) + 'tmp');
  Wipe(GDir);

  WriteLn('== S0 kurulum');
  OpenEnv(GDir, E);
  Run(E, 'CREATE TABLE s (id INTEGER PRIMARY KEY, p TEXT)');
  BulkInsert(E);
  Chk('S0a satir sayisi',
    StrToIntDef(Trim(E.Sq.Exec('SELECT COUNT(*) FROM s').Rows[0][0]), -1) = N_ROWS,
    'beklenen=' + IntToStr(N_ROWS));

  WriteLn('== S1 ilk parca erken durus');
  CheckFirstChunkStopsEarly(E);

  WriteLn('== S2/S3 tum parcalar');
  CheckAllChunks(E);

  WriteLn('== S4 LIMIT');
  CheckLimitChunks(E);

  CloseEnv(E);

  WriteLn;
  WriteLn('SONUC: ', GPass, ' PASS, ', GFail, ' FAIL');
  if GFail > 0 then
    Halt(1);
end.
