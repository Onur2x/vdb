program write_path;
{ SKILL22 W-1/W-2/W-3 KALICI REGRESYON KAPISI — yazma yolu.

  OLCULEN ARIZALAR (build/s9/w1_probe, 100k satir, bench semasi):
    W-2  Tek satir autocommit UPDATE ....... 6,4-7,0 ms
         Ayni islem tek islem (tx) icinde ... ~0,34 ms/satir
         Sebep: TVdbBackendV3.CommitBatch `DurableOnFlush` bayragini yok
         sayip HER commit'te WAL'i fsync ediyordu (Flush yolu ise bayraga
         uyuyordu). Olculen fsync sayisi: 1 -> 0 (duzeltmeden sonra).
    W-3  Ayni UPDATE'un commit'inde indeks yazimi 4-6 ms;
         `TB peek=3-8 ms treecommit=0 ms`. Sebep: VDbTable.FlushDiskIdxOnCommit
         her mutasyonlu disk indeksi icin `VDbDixPeekMeta` cagiriyor; o da
         dosyayi HER COMMIT'TE yeniden aciyor (VDbOpenStreamNoFlock) ve iki
         meta sayfasi okuyor. Ayni okuma zaten acik akis uzerinden yapilabilir.

  DUZELTMELER:
    W-2  CommitBatch kosulu `(syncLsn <> 0) and FDurableOnFlush`.
    W-1  TVDbDiskIdx.SyncOnCommit: commit fsync'i durabilite sozlesmesine
         baglandi (WriteMeta + Commit). Varsayilan True = tam dayaniklilik.
    W-3  TVDbDiskIdx.PeekMetaOnStream: meta damga/imza okumasi ACIK akis
         uzerinden. Windows'ta dosya acikken silinemez (FILE_SHARE_DELETE
         yok), bu yuzden tanitici yerinde kalir. UNIX'te acik dosya unlink
         edilebildigi icin eski taze-acan kontrol korunur.

  BU KAPI NEYI OLCER (zamanlama ESIGI YOK; sayaclar deterministik):
    B0/B1  fikstur + diske yazilmis indeks (`.dix`) var
    W1     DurableOnFlush=0 -> tek indeksli UPDATE commit'i fsync YAPMAZ
    W2     DurableOnFlush=1 -> tek indeksli UPDATE commit'i fsync YAPAR
           (ayni kosuda iki mod: sozlesme commit ANINDA okunuyor)
    W3     NORMAL modda 10 autocommit commit: TAZE DOSYA ACAN meta kontrolu 0
    W4     ayni 10 commit: ACIK AKIS uzerinden meta kontrolu >= 10
    F1..F13 gercek SQL ile dogruluk: tek/araliq UPDATE-DELETE, rollback,
           kapat/ac sonrasi kalicilik, indeksli sayim = heap sayimi,
           iki oturumun arka arkaya commit'i (yazma guard'i)
}
{$mode delphi}{$H+}
uses
  {$IFDEF UNIX}cthreads,{$ENDIF}
  SysUtils, Classes
  {$IFDEF WINDOWS}, Windows{$ENDIF}
  , VDbFactory, VDbBackendApi, VDbBackendV3, VDbTable, VDbSql, VDbErr,
  VDbSync, VDbDiskIdx;

const
  N_ROWS = 4000;

type
  { SKILL22 W-2 kaniti: VDbSync'teki gozlem kancasi (uretimde nil) her
    fsync cagrisini bildirir. Boylece "fsync var mi" sorusu zamanlamaya
    bagli olmadan yanitlanir. }
  TFlushRec = class
  public
    Count: Integer;
    procedure OnFlush(S: THandleStream; ASize: Int64);
  end;

var
  GDir, GDb: string;
  GPass, GFail: Integer;

procedure TFlushRec.OnFlush(S: THandleStream; ASize: Int64);
begin
  Inc(Count);
end;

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

function DixCount(const ADir: string): Integer;
var
  sr: TSearchRec;
begin
  Result := 0;
  if SysUtils.FindFirst(IncludeTrailingPathDelimiter(ADir) + 'vdbidx_*.dix',
    faAnyFile, sr) = 0 then
  begin
    repeat
      Inc(Result);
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

procedure OpenEnv(const ADir: string; ADurable: Boolean; out R: TEnv);
begin
  R.Be := TVdbBackendV3.Create(IncludeTrailingPathDelimiter(ADir) + 't.odb');
  R.Be.DurableOnFlush := ADurable;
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

procedure BuildFixture(const ADir: string; const E: TEnv);
var
  i, k: Integer;
  b: string;
begin
  Run(E, 'CREATE TABLE w (id INTEGER PRIMARY KEY, g INTEGER, v TEXT)');
  Run(E, 'BEGIN');
  k := 0;
  b := '';
  for i := 0 to N_ROWS - 1 do
  begin
    if k = 0 then
      b := 'INSERT INTO w (id, g, v) VALUES '
    else
      b := b + ',';
    b := b + '(' + IntToStr(i) + ',' + IntToStr(i mod 10) + ',''row-' +
      IntToStr(i) + ''')';
    Inc(k);
    if k = 500 then
    begin
      Run(E, b);
      k := 0;
      b := '';
    end;
  end;
  if k > 0 then Run(E, b);
  Run(E, 'COMMIT');
  { Ikincil indeks: disk agaci (`.dix`) boylece somutlasir; W-3 yolu
    yalniz MUTASYONLU DISK INDEKSI icin calisir. }
  Run(E, 'CREATE INDEX wg ON w(g)');
end;

{ Tum satirlarin g degerlerini HEAP'ten okur (indeks kullanmadan) ve
  her degerin sayisini dondurur. Indeksli COUNT ile karsilastirmak icin. }
function HeapCounts(E: TEnv; out ACnt: array of Integer): Integer;
var
  r: TSqlResult;
  i, g: Integer;
begin
  for i := 0 to High(ACnt) do ACnt[i] := 0;
  r := E.Sq.Exec('SELECT g FROM w');
  for i := 0 to High(r.Rows) do
  begin
    if Length(r.Rows[i]) = 0 then Continue;
    g := StrToIntDef(Trim(r.Rows[i][0]), -999);
    if (g >= 0) and (g <= High(ACnt)) then
      Inc(ACnt[g]);
  end;
  Result := Length(r.Rows);
end;

var
  E: TEnv;
  B: IVdbBackend;
  TbB: TVTableDb;
  SqB: TVSql;
  rec: TFlushRec;
  sp, op: Int64;
  i, n, tot: Integer;
  cnt, heapcnt: array[0..9] of Integer;
  eq: Boolean;

begin
  GPass := 0;
  GFail := 0;
  GDir := GetTempDir + 'vdb_writepath_' + IntToStr(GetProcessID);
  GDb := IncludeTrailingPathDelimiter(GDir) + 't.odb';
  try
    Wipe(GDir);
    { NORMAL mod (SQLite synchronous=NORMAL karsiligi) ile kur: W-2/W-3
      bu profilde olculdu. }
    OpenEnv(GDir, False, E);
    try
      BuildFixture(GDir, E);
      Chk('B0 fikstur hazir', Qi(E, 'SELECT COUNT(*) FROM w') = N_ROWS,
        'satir=' + Q(E, 'SELECT COUNT(*) FROM w'));
      Chk('B1 diske yazilmis indeks var', DixCount(GDir) >= 1,
        'dix=' + IntToStr(DixCount(GDir)));

      { --- W1: NORMAL modda commit fsync YAPMAZ ------------------------ }
      rec := TFlushRec.Create;
      try
        VdbFlushStreamHook := rec.OnFlush;
        Run(E, 'UPDATE w SET g = g + 1 WHERE id = 1');
        VdbFlushStreamHook := nil;
        Chk('W1 DurableOnFlush=0 tek UPDATE fsync yok', rec.Count = 0,
          'fsync=' + IntToStr(rec.Count));
      finally
        VdbFlushStreamHook := nil;
        rec.Free;
      end;

      { --- W2: tam dayaniklilikta commit fsync YAPAR ------------------ }
      E.Be.DurableOnFlush := True;
      rec := TFlushRec.Create;
      try
        VdbFlushStreamHook := rec.OnFlush;
        Run(E, 'UPDATE w SET g = g + 1 WHERE id = 2');
        VdbFlushStreamHook := nil;
        Chk('W2 DurableOnFlush=1 tek UPDATE fsync var', rec.Count > 0,
          'fsync=' + IntToStr(rec.Count));
      finally
        VdbFlushStreamHook := nil;
        rec.Free;
      end;

      { --- W3/W4: meta kontrolu ACIK AKIS uzerinden ------------------- }
      E.Be.DurableOnFlush := False;
      VDbDixMetaPeekReset;
      for i := 1 to 10 do
        Run(E, 'UPDATE w SET g = g + 1 WHERE id = 3');
      VDbDixMetaPeekCounters(sp, op);
      WriteLn('OLCUM meta kontrolu: akis=', sp, ' taze-acan=', op,
        ' (10 commit)');
      {$IFDEF UNIX}
      { SKILL23: UNIX'te acik dosya unlink edilebildigi icin meta kontrolu
        (SKILL22 W-3) bilincli olarak taze-acan yoluyla yapilir; akis yolu
        yalniz Windows'ta kullanilir. Bu platformda tasarim kontrolu edilir. }
      Chk('W3 (UNIX) meta kontrolu taze-acan tasarim yolunu kullaniyor',
        op >= 10, 'taze-acan=' + IntToStr(op));
      Chk('W4 (UNIX) akis yolu kullanilmiyor (unlink guvenligi)', sp = 0,
        'akis=' + IntToStr(sp));
      {$ELSE}
      Chk('W3 commit basina TAZE DOSYA ACAN meta kontrolu yok', op = 0,
        'taze-acan=' + IntToStr(op));
      Chk('W4 meta kontrolu acik akis uzerinden yapiliyor', sp >= 10,
        'akis=' + IntToStr(sp));
      {$ENDIF}
      Chk('F1 10 ardisik UPDATE dogru',
        Qi(E, 'SELECT g FROM w WHERE id = 3') = 13,
        'g=' + Q(E, 'SELECT g FROM w WHERE id = 3'));
    finally
      CloseEnv(E);
    end;

    { --- F2/F3: kapat/ac sonrasi kalicilik + indeks dogru ------------- }
    OpenEnv(GDir, True, E);
    try
      Chk('F2 kapat/ac sonrasi veri kalici',
        Q(E, 'SELECT v FROM w WHERE id = 3') = 'row-3', 
        Q(E, 'SELECT v FROM w WHERE id = 3'));
      Chk('F3 kapat/ac sonrasi indeks sorgusu dogru',
        Qi(E, 'SELECT COUNT(*) FROM w WHERE g = 13') = 1,
        'g13=' + Q(E, 'SELECT COUNT(*) FROM w WHERE g = 13'));
      { id=1 g: 1->2, id=2 g: 2->3 (W1+W2 yazimlari) }
      Chk('F3b NORMAL mod yazimlari da kalici',
        (Qi(E, 'SELECT g FROM w WHERE id = 1') = 2) and
        (Qi(E, 'SELECT g FROM w WHERE id = 2') = 3),
        'id1=' + Q(E, 'SELECT g FROM w WHERE id = 1') + ' id2=' +
        Q(E, 'SELECT g FROM w WHERE id = 2'));

      { --- F4: tek DELETE (autocommit) ------------------------------- }
      Run(E, 'DELETE FROM w WHERE id = 4');
      Chk('F4 tek DELETE dogru',
        (Qi(E, 'SELECT COUNT(*) FROM w WHERE id = 4') = 0) and
        (Qi(E, 'SELECT COUNT(*) FROM w') = N_ROWS - 1),
        'toplam=' + Q(E, 'SELECT COUNT(*) FROM w'));

      { --- F5: araliq DELETE ----------------------------------------- }
      Run(E, 'DELETE FROM w WHERE g = 7');
      Chk('F5 araliq DELETE dogru',
        (Qi(E, 'SELECT COUNT(*) FROM w') = N_ROWS - 1 - 400) and
        (Qi(E, 'SELECT COUNT(*) FROM w WHERE g = 7') = 0),
        'toplam=' + Q(E, 'SELECT COUNT(*) FROM w'));

      { --- F6/F7: rollback (indeksli UPDATE + DELETE) ---------------- }
      Run(E, 'BEGIN');
      Run(E, 'UPDATE w SET g = 999 WHERE id = 5');
      Run(E, 'DELETE FROM w WHERE id = 6');
      Run(E, 'ROLLBACK');
      Chk('F6 rollback UPDATE+DELETE geri alir',
        (Qi(E, 'SELECT g FROM w WHERE id = 5') = 5) and
        (Qi(E, 'SELECT COUNT(*) FROM w WHERE id = 6') = 1),
        'id5=' + Q(E, 'SELECT g FROM w WHERE id = 5') + ' id6=' +
        Q(E, 'SELECT COUNT(*) FROM w WHERE id = 6'));
      Chk('F7 rollback sonrasi indeks tutarli',
        Qi(E, 'SELECT COUNT(*) FROM w WHERE g = 999') = 0,
        'g999=' + Q(E, 'SELECT COUNT(*) FROM w WHERE g = 999'));
    finally
      CloseEnv(E);
    end;

    { --- F8/F9: iki oturum arka arkaya commit (yazma guard'i) --------- }
    OpenEnv(GDir, True, E);
    try
      B := nil;
      VdbOpen(GDb, B, False, False);
      TbB := TVTableDb.CreateBackend(B);
      TbB.Open(GDir);
      SqB := TVSql.Create(TbB);
      try
        Run(E, 'UPDATE w SET g = 500 WHERE id = 10');
        SqB.Exec('UPDATE w SET g = 501 WHERE id = 11');
        Chk('F8 iki oturum arka arkaya commit etti',
          (Qi(E, 'SELECT g FROM w WHERE id = 10') = 500) and
          (Qi(E, 'SELECT COUNT(*) FROM w WHERE g = 501') = 1),
          'id10=' + Q(E, 'SELECT g FROM w WHERE id = 10'));
      finally
        FreeAndNil(SqB);
        FreeAndNil(TbB);
        B := nil;
      end;
    finally
      CloseEnv(E);
    end;

    { --- F9..F13: taze oturum + indeks/heap tutarliligi -------------- }
    OpenEnv(GDir, True, E);
    try
      Chk('F9 taze oturum iki oturumun yazimini gorur',
        (Qi(E, 'SELECT g FROM w WHERE id = 10') = 500) and
        (Qi(E, 'SELECT g FROM w WHERE id = 11') = 501),
        'id10=' + Q(E, 'SELECT g FROM w WHERE id = 10') + ' id11=' +
        Q(E, 'SELECT g FROM w WHERE id = 11'));

      { --- F11: tek tx icinde ardisik UPDATE ------------------------ }
      { g=7 satirlari F5'te silindi: 200..219 araliginda 207/217 yoktur. }
      n := 0;
      Run(E, 'BEGIN');
      for i := 200 to 219 do
        if (i mod 10) <> 7 then
        begin
          Run(E, 'UPDATE w SET g = g + 100 WHERE id = ' + IntToStr(i));
          Inc(n);
        end;
      Run(E, 'COMMIT');
      Chk('F11 tek tx ardisik UPDATE dogru',
        Qi(E, 'SELECT COUNT(*) FROM w WHERE id BETWEEN 200 AND 219 AND g >= 100') = n,
        'sayi=' + Q(E, 'SELECT COUNT(*) FROM w WHERE id BETWEEN 200 AND 219 AND g >= 100') +
        ' beklenen=' + IntToStr(n));

      { --- F12: tx icinde 5 UPDATE + ROLLBACK ----------------------- }
      Run(E, 'BEGIN');
      for i := 20 to 24 do
        Run(E, 'UPDATE w SET g = 777 WHERE id = ' + IntToStr(i));
      Run(E, 'ROLLBACK');
      Chk('F12 tx icinde 5 UPDATE rollback ile geri alinir',
        (Qi(E, 'SELECT COUNT(*) FROM w WHERE g = 777') = 0) and
        (Qi(E, 'SELECT g FROM w WHERE id = 23') = 3),
        'g777=' + Q(E, 'SELECT COUNT(*) FROM w WHERE g = 777'));

      { --- F10: indeksli sayim = heap sayimi ------------------------ }
      tot := HeapCounts(E, heapcnt);
      eq := True;
      for i := 0 to 9 do
      begin
        cnt[i] := Qi(E, 'SELECT COUNT(*) FROM w WHERE g = ' + IntToStr(i));
        if cnt[i] <> heapcnt[i] then eq := False;
      end;
      Chk('F10 indeksli sayim heap ile ayni', eq,
        'heap0..9=' + IntToStr(heapcnt[0]) + ',' + IntToStr(heapcnt[1]) +
        ',' + IntToStr(heapcnt[2]) + ' indeks0..2=' + IntToStr(cnt[0]) +
        ',' + IntToStr(cnt[1]) + ',' + IntToStr(cnt[2]));
      Chk('F13 toplam satir dogru', Qi(E, 'SELECT COUNT(*) FROM w') = N_ROWS - 401,
        'toplam=' + Q(E, 'SELECT COUNT(*) FROM w') + ' heap=' + IntToStr(tot));
    finally
      CloseEnv(E);
    end;
  finally
    Wipe(GDir);
  end;
  WriteLn('');
  WriteLn('SONUC: ', GPass, ' PASS, ', GFail, ' FAIL');
  if GFail > 0 then Halt(1);
end.
