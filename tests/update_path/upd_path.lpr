program upd_path;
{ SKILL22 (P4) KALICI REGRESYON KAPISI — cok satirli UPDATE yolu.

  DOSYA ADI NOTU (onemli): kaynak/exe adi `update...` ile BASLAYAMAZ.
  Bu makinede `update_path.exe`, `updatepath.exe`, `update_path_gate.exe`
  gibi adlar calistirilirken "Permission denied" (rc=126) veriyor;
  `upd_path.exe` ve `upath.exe` sorunsuz kosuyor. Bu yuzden kaynak dosya
  `upd_path.lpr`, kapinin exe adi da `upd_path`.

  OLCULEN DURUM (bench_scale 100k, tek cumle `UPDATE bench SET val = val + 1
  WHERE grp = 2` -> ~10k satir): 2.528.487 us = ~253 us/satir. Ayni tabloda
  `DELETE ... WHERE id >= keep` (95k satir) 256.356 us = ~2,7 us/satir.
  Yani UPDATE satir basina DELETE'in ~94 kati maliyetindeydi.

  OLCUMLE BULUNAN KOK NEDEN (build/s9/w1_probe, 100k satir, iz VDB_TRACE_W4):
    - Daraltma (NarrowRows) ve satir dongusu UCUZ: rows=pks=9980, scan=0;
      RowMatches ~1 ms, UpdateRowInPlace toplami ~55 ms.
    - Zamanin TAMAMI `FT.CommitBatch` icinde: 2,8-3,8 s.
    - Commit kirilimi: `PrepareDiskIdxCommit` 2,0-2,8 s, heap commit 30-140 ms.
    - PrepareDiskIdxCommit -> FlushIdxPending -> ApplyOpsToDisk icinde satir
      basina `Tree.Remove` + `Tree.Insert` ~220 us: her op yapragi DecodeLeaf
      ile string'lere cozup SetLeaf ile yeniden kodluyor.

  DUZELTME (SKILL22 P4): BULK_MIN=512 esigini asan kumeler ERTELENIR
  (TDixHolder.BulkOps/BulkOld) ve commit aninda — heap commit'i BASARILI
  olduktan SONRA — TEK toplu yeniden insa ile uygulanir: yerlesik girdiler
  sirali okunur (Tree.All), silinenler atlanir, yeni girdiler siralanip
  O(N) birlestirilir, agac BuildSorted ile sifirdan yazilir. Kucuk kumeler
  artimsal kalir. Rollback'te dosyaya hicbir sey yazilmaz (tutucular atilir).
  Olculen kazanc: 3,44 s -> 0,66 s (5,2x).

  BU KAPI NEYI OLCER (zamanlama ESIGI YOK; yalniz dogruluk):
    U0  6000 satir + uc indeks kuruldu
    U1  TUM satirlari degistiren toplu UPDATE: indeksten yeni anahtar bulunur,
        eski anahtar KALMAZ (bayat girdi yok), PK nokta okumasi dogru
    U2  tek tx icinde IKI toplu UPDATE (kumeler birlestirilir): yalniz son
        deger kalir, arada kalan deger indekste YOK
    U3  toplu UPDATE sonrasi ROLLBACK: ne satir ne indeks degisir
    U4  toplu ifade + BULK_MIN altindaki kucuk ifade ayni tx'te (kuyruk
        birlesme dali): ikisi de dogru sonucu verir
    U5  toplu UPDATE + toplu DELETE ayni tx'te: silinen pk'larin indeks
        girdisi de gider (hayalet girdi yok)
    U6  UNIQUE indekste toplu cakisma hata verir; tx geri alinir, indeks
        tutarli kalir; cakismayan toplu UPDATE basarili olur
    U7  kapat/ac: kalicilik + indeks/heap tutarliligi
    U8  iki oturum: B'nin toplu commit'i baska oturumda dogru okunur
        (toplu yeniden insa ile yazilan disk indeksi + damga guard'i);
        A'nin HEAP gorunumu tazedir
    U9  indeksli sayim = heap'ten sayim: supurme -> cift/kayip girdi yakalanir
}
{$mode delphi}{$H+}
uses
  {$IFDEF UNIX}cthreads,{$ENDIF}
  SysUtils, Classes
  {$IFDEF WINDOWS}, Windows{$ENDIF}
  , VDbFactory, VDbBackendApi, VDbBackendV3, VDbTable, VDbSql, VDbErr;

const
  N_ROWS = 6000;
  BATCH = 200;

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

{ Tek tx'te cok satirli INSERT. }
procedure BulkInsert(E: TEnv; AFrom, ATo: Integer);
var
  i, k: Integer;
  b: string;
begin
  Run(E, 'BEGIN');
  b := '';
  k := 0;
  for i := AFrom to ATo do
  begin
    if b <> '' then b := b + ',';
    b := b + Format('(%d,%d,%d,''w%d'')', [i, i mod 10, i, i]);
    Inc(k);
    if (k = BATCH) or (i = ATo) then
    begin
      Run(E, 'INSERT INTO u VALUES ' + b);
      b := '';
      k := 0;
    end;
  end;
  Run(E, 'COMMIT');
end;

{ g degerini HEAP'ten sayar: WHERE yok, indeks yolu kullanilmaz. }
function HeapCountG(E: TEnv; AG: Integer): Integer;
var
  r: TSqlResult;
  i: Integer;
begin
  Result := 0;
  r := E.Sq.Exec('SELECT g FROM u');
  for i := 0 to Length(r.Rows) - 1 do
    if Length(r.Rows[i]) > 0 then
      if StrToIntDef(Trim(r.Rows[i][0]), -999) = AG then
        Inc(Result);
end;

{ Indeksli sayim == heap sayimi == beklenen. }
procedure ChkIndexHeap(E: TEnv; const AEtiket: string; AG: Integer;
  AExpectIndex: Integer);
var
  idx, hp: Integer;
begin
  idx := Qi(E, 'SELECT COUNT(*) FROM u WHERE g = ' + IntToStr(AG));
  hp := HeapCountG(E, AG);
  Chk(AEtiket + ' g=' + IntToStr(AG) + ' indeks=heap',
    (idx = hp) and (idx = AExpectIndex),
    'indeks=' + IntToStr(idx) + ' heap=' + IntToStr(hp) +
    ' beklenen=' + IntToStr(AExpectIndex));
end;

{ Indeks siniflarinin toplami heap sayimina esit olmali: eksik/cift girdi
  varsa toplam kayar. g alani 0..9 disinda deger ALMAZ (bkz. kurulum). }
procedure ChkSumG(E: TEnv; const AEtiket: string; AExpectTotal, AExpectPer: Integer);
var
  i, s, per, total: Integer;
begin
  total := Qi(E, 'SELECT COUNT(*) FROM u');
  s := 0;
  per := -1;
  for i := 0 to 9 do
  begin
    s := s + Qi(E, 'SELECT COUNT(*) FROM u WHERE g = ' + IntToStr(i));
    if per < 0 then per := Qi(E, 'SELECT COUNT(*) FROM u WHERE g = ' + IntToStr(i));
  end;
  Chk(AEtiket + ' sinif toplami = heap',
    (s = total) and (total = AExpectTotal) and (per = AExpectPer),
    'toplam_indeks=' + IntToStr(s) + ' heap=' + IntToStr(total) +
    ' sinif=' + IntToStr(per) + ' beklenen=' + IntToStr(AExpectTotal) +
    '/' + IntToStr(AExpectPer));
end;

var
  E, EC: TEnv;
  B: IVdbBackend;
  TbB: TVTableDb;
  SqB: TVSql;
  ok: Boolean;
  i: Integer;
begin
  GPass := 0;
  GFail := 0;
  GDir := IncludeTrailingPathDelimiter(ExtractFilePath(ParamStr(0))) + 'work';
  if ParamStr(1) <> '' then
    GDir := ParamStr(1);
  Wipe(GDir);
  GDb := IncludeTrailingPathDelimiter(GDir) + 't.odb';

  OpenEnv(GDir, E);

  { --- kurulum ------------------------------------------------------- }
  Run(E, 'CREATE TABLE u (id INTEGER PRIMARY KEY, g INTEGER, v INTEGER, w TEXT)');
  Run(E, 'CREATE INDEX ix_u_g ON u(g)');
  Run(E, 'CREATE INDEX ix_u_v ON u(v)');
  Run(E, 'CREATE UNIQUE INDEX ix_u_w ON u(w)');
  BulkInsert(E, 1, N_ROWS);

  Chk('U0a satir sayisi', Qi(E, 'SELECT COUNT(*) FROM u') = N_ROWS,
    'sayim=' + IntToStr(Qi(E, 'SELECT COUNT(*) FROM u')));
  ChkIndexHeap(E, 'U0b', 7, 600);
  ChkSumG(E, 'U0c', N_ROWS, 600);

  { --- U1: TUM satirlarin v anahtari degisir (toplu yol) ------------- }
  { 6000 satir -> 6000 indeks islemi -> BULK_MIN(512) uzerinde. }
  Run(E, 'BEGIN');
  Run(E, 'UPDATE u SET v = v + 100000');
  Run(E, 'COMMIT');
  Chk('U1a satir sayisi korundu', Qi(E, 'SELECT COUNT(*) FROM u') = N_ROWS,
    'sayim=' + IntToStr(Qi(E, 'SELECT COUNT(*) FROM u')));
  Chk('U1b yeni anahtar indekste',
    Qi(E, 'SELECT COUNT(*) FROM u WHERE v = 100007') = 1,
    'v100007=' + Q(E, 'SELECT COUNT(*) FROM u WHERE v = 100007'));
  Chk('U1c eski anahtar indeksten GITTI',
    Qi(E, 'SELECT COUNT(*) FROM u WHERE v = 7') = 0,
    'v7=' + Q(E, 'SELECT COUNT(*) FROM u WHERE v = 7'));
  Chk('U1d PK nokta okumasi',
    Qi(E, 'SELECT v FROM u WHERE id = 7') = 100007,
    'v=' + Q(E, 'SELECT v FROM u WHERE id = 7'));
  ChkIndexHeap(E, 'U1e', 7, 600);
  ChkSumG(E, 'U1f', N_ROWS, 600);

  { --- U2: tek tx'te IKI toplu UPDATE (kume birlestirme) ------------ }
  { Ilk ifadenin anahtari indekste KALMAMALI; yalniz son deger kalmali. }
  Run(E, 'BEGIN');
  Run(E, 'UPDATE u SET v = v + 1000000');
  Run(E, 'UPDATE u SET v = v + 2000000');
  Run(E, 'COMMIT');
  { Zincir: v = i + 100000 (U1) + 1000000 + 2000000 = i + 3100000. }
  Chk('U2a final deger indekste',
    Qi(E, 'SELECT COUNT(*) FROM u WHERE v = 3100007') = 1,
    'v3100007=' + Q(E, 'SELECT COUNT(*) FROM u WHERE v = 3100007'));
  Chk('U2b arada kalan deger YOK',
    Qi(E, 'SELECT COUNT(*) FROM u WHERE v = 1110007') = 0,
    'v1110007=' + Q(E, 'SELECT COUNT(*) FROM u WHERE v = 1110007'));
  Chk('U2c PK final deger', Qi(E, 'SELECT v FROM u WHERE id = 7') = 3100007,
    'v=' + Q(E, 'SELECT v FROM u WHERE id = 7'));

  { --- U3: toplu UPDATE + ROLLBACK ---------------------------------- }
  Run(E, 'BEGIN');
  Run(E, 'UPDATE u SET v = v + 5000000');
  Run(E, 'ROLLBACK');
  Chk('U3a rollback sonrasi yeni deger YOK',
    Qi(E, 'SELECT COUNT(*) FROM u WHERE v = 8100007') = 0,
    'v8100007=' + Q(E, 'SELECT COUNT(*) FROM u WHERE v = 8100007'));
  Chk('U3b rollback sonrasi eski deger duruyor',
    Qi(E, 'SELECT COUNT(*) FROM u WHERE v = 3100007') = 1,
    'v3100007=' + Q(E, 'SELECT COUNT(*) FROM u WHERE v = 3100007'));

  { --- U4: toplu ifade + kucuk ifade ayni tx'te ---------------------- }
  { 1) 6000 satir toplu (kuyruk acilir), 2) 20 satirlik kucuk ifade
    (BULK_MIN altinda; kuyruk birlesme dali). }
  Run(E, 'BEGIN');
  Run(E, 'UPDATE u SET v = v + 10000000');
  Run(E, 'UPDATE u SET v = 555 WHERE id <= 20');
  Run(E, 'COMMIT');
  Chk('U4a kucuk ifadenin degeri 20 satirda',
    Qi(E, 'SELECT COUNT(*) FROM u WHERE v = 555') = 20,
    'v555=' + Q(E, 'SELECT COUNT(*) FROM u WHERE v = 555'));
  Chk('U4b PK id=8 kucuk ifade degeri',
    Qi(E, 'SELECT v FROM u WHERE id = 8') = 555,
    'v=' + Q(E, 'SELECT v FROM u WHERE id = 8'));
  Chk('U4c kucuk ifade disi toplu deger',
    Qi(E, 'SELECT COUNT(*) FROM u WHERE v = 13100021') = 1,
    'v13100021=' + Q(E, 'SELECT COUNT(*) FROM u WHERE v = 13100021'));
  Chk('U4d id=8 toplu degeri KALMADI',
    Qi(E, 'SELECT COUNT(*) FROM u WHERE v = 13100008') = 0,
    'v13100008=' + Q(E, 'SELECT COUNT(*) FROM u WHERE v = 13100008'));
  ChkIndexHeap(E, 'U4e', 7, 600);

  { --- U5: toplu UPDATE + toplu DELETE ayni tx'te -------------------- }
  { Silinen satirlarin GUNCELLENMIS anahtari indekste hayalet kalmamali. }
  Run(E, 'BEGIN');
  Run(E, 'UPDATE u SET v = v + 100000000 WHERE id <= 3000');
  Run(E, 'DELETE FROM u WHERE id <= 3000');
  Run(E, 'COMMIT');
  Chk('U5a satir sayisi 3000', Qi(E, 'SELECT COUNT(*) FROM u') = 3000,
    'sayim=' + IntToStr(Qi(E, 'SELECT COUNT(*) FROM u')));
  Chk('U5b silinen satirlarin HAYALET indeks girdisi yok',
    Qi(E, 'SELECT COUNT(*) FROM u WHERE v >= 113100000') = 0,
    'v>=113100000=' + Q(E, 'SELECT COUNT(*) FROM u WHERE v >= 113100000'));
  Chk('U5c silinen pk nokta okumasi bos',
    Qi(E, 'SELECT COUNT(*) FROM u WHERE id = 8') = 0,
    'id8=' + Q(E, 'SELECT COUNT(*) FROM u WHERE id = 8'));
  Chk('U5d kalan satirin degeri',
    Qi(E, 'SELECT COUNT(*) FROM u WHERE v = 13103007') = 1,
    'v13103007=' + Q(E, 'SELECT COUNT(*) FROM u WHERE v = 13103007'));
  ChkIndexHeap(E, 'U5e', 8, 300);
  ChkSumG(E, 'U5f', 3000, 300);

  { --- U6: UNIQUE indekste toplu cakisma ----------------------------- }
  ok := False;
  try
    Run(E, 'BEGIN');
    Run(E, 'UPDATE u SET w = ''dup'' WHERE id <= 3600');
    Run(E, 'COMMIT');
  except
    on Ex: Exception do
    begin
      ok := True;
      try
        Run(E, 'ROLLBACK');
      except
      end;
    end;
  end;
  Chk('U6a toplu UNIQUE cakismasi hata verdi', ok);
  Chk('U6b rollback sonrasi w degeri korundu',
    Qi(E, 'SELECT COUNT(*) FROM u WHERE w = ''w4000''') = 1,
    'w4000=' + Q(E, 'SELECT COUNT(*) FROM u WHERE w = ''w4000'''));
  Chk('U6c cakisan w degeri YOK',
    Qi(E, 'SELECT COUNT(*) FROM u WHERE w = ''dup''') = 0,
    'dup=' + Q(E, 'SELECT COUNT(*) FROM u WHERE w = ''dup'''));
  Chk('U6d satir sayisi degismedi', Qi(E, 'SELECT COUNT(*) FROM u') = 3000,
    'sayim=' + IntToStr(Qi(E, 'SELECT COUNT(*) FROM u')));
  { Cakismayan toplu UPDATE basarili olmali. }
  Run(E, 'BEGIN');
  Run(E, 'UPDATE u SET v = v + 1');
  Run(E, 'COMMIT');
  Chk('U6e benzersiz toplu UPDATE gecti',
    Qi(E, 'SELECT COUNT(*) FROM u WHERE v = 13103008') = 1,
    'v13103008=' + Q(E, 'SELECT COUNT(*) FROM u WHERE v = 13103008'));
  Chk('U6f v indeksi satir sayisiyla ayni (bayat girdi yok)',
    Qi(E, 'SELECT COUNT(*) FROM u WHERE v >= 13100001') = 3000,
    'v>=13100001=' + Q(E, 'SELECT COUNT(*) FROM u WHERE v >= 13100001'));
  Chk('U6h id=3007 yeni deger',
    Qi(E, 'SELECT v FROM u WHERE id = 3007') = 13103008,
    'v=' + Q(E, 'SELECT v FROM u WHERE id = 3007'));
  ChkIndexHeap(E, 'U6g', 8, 300);

  { --- U7: kapat/ac kalicilik ---------------------------------------- }
  CloseEnv(E);
  OpenEnv(GDir, E);
  Chk('U7a kapat/ac satir', Qi(E, 'SELECT COUNT(*) FROM u') = 3000,
    'sayim=' + IntToStr(Qi(E, 'SELECT COUNT(*) FROM u')));
  Chk('U7b kapat/ac indeks nokta',
    Qi(E, 'SELECT COUNT(*) FROM u WHERE v = 13103008') = 1,
    'v13103008=' + Q(E, 'SELECT COUNT(*) FROM u WHERE v = 13103008'));
  ChkIndexHeap(E, 'U7c', 8, 300);
  ChkSumG(E, 'U7d', 3000, 300);

  { --- U8: iki oturum: B'nin toplu commit'i kalici mi? --------------- }
  { P4'un konusu: toplu yeniden insa ile URETILEN DISK INDEKSI baska bir
    oturum tarafindan dogru okunmali (damga/imza guard'i toplu yolda da
    calisir) ve A'nin HEAP gorunumu de taze olmali.
    NOT: A'nin BELLEK indeksinin bayat kalmasi bu kapinin konusu DEGIL;
    ayri ve P4'ten once de var olan bir bulgu olarak OPEN_ISSUES.md'de
    kayitli (artimsal tek satirlik yolda da aynen tekrarlaniyor). }
  B := nil;
  VdbOpen(GDb, B, False, False);
  TbB := TVTableDb.CreateBackend(B);
  TbB.Open(GDir);
  SqB := TVSql.Create(TbB);
  try
    SqB.Exec('UPDATE u SET g = g + 1000');
    Chk('U8a B toplu commit etti', True);

    { A'nin HEAP gorunumu (PK taramasi, indeks yolu kullanilmaz) taze. }
    Chk('U8b A heap yeni degeri goruyor',
      Qi(E, 'SELECT COUNT(*) FROM u WHERE v = 13103008') = 1,
      'v13103008=' + Q(E, 'SELECT COUNT(*) FROM u WHERE v = 13103008'));
    Chk('U8c A heap guncel g degeri',
      HeapCountG(E, 1008) = 300,
      'heap g1008=' + IntToStr(HeapCountG(E, 1008)));

    { YENI okur oturumu: B'nin toplu yeniden insasiyla yazilan disk
      indeksini okur. Indeks == heap == beklenen olmali. }
    OpenEnv(GDir, EC);
    try
      ChkIndexHeap(EC, 'U8d', 1008, 300);
      Chk('U8e taze oturum eski g degerini gormuyor',
        Qi(EC, 'SELECT COUNT(*) FROM u WHERE g = 8') = 0,
        'g8=' + Q(EC, 'SELECT COUNT(*) FROM u WHERE g = 8'));

      { --- U9: indeks = heap supurme (taze oturum) -------------------- }
      { B sonrasi g = 1000..1009, her sinif 300. Eksik/cift girdi varsa
        sinif sayimi ya da toplam kayar. }
      for i := 1000 to 1009 do
        ChkIndexHeap(EC, 'U9', i, 300);
      ChkIndexHeap(EC, 'U9b', 1300, 0);
      Chk('U9c eski g sinifi bos',
        Qi(EC, 'SELECT COUNT(*) FROM u WHERE g < 1000') = 0,
        'g<1000=' + Q(EC, 'SELECT COUNT(*) FROM u WHERE g < 1000'));
      Chk('U9d sinif toplami = heap',
        (Qi(EC, 'SELECT COUNT(*) FROM u WHERE g >= 1000') = 3000) and
        (Qi(EC, 'SELECT COUNT(*) FROM u') = 3000),
        'g>=1000=' + Q(EC, 'SELECT COUNT(*) FROM u WHERE g >= 1000') +
        ' heap=' + Q(EC, 'SELECT COUNT(*) FROM u'));
    finally
      CloseEnv(EC);
    end;
  finally
    FreeAndNil(SqB);
    FreeAndNil(TbB);
    B := nil;
  end;

  CloseEnv(E);
  WriteLn('SONUC: ', GPass, ' PASS, ', GFail, ' FAIL');
  if GFail > 0 then
    Halt(1);
end.
