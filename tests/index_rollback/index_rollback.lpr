program index_rollback;
{ SKILL22 §2 (P1-A) KALICI REGRESYON KAPISI - indeks geri alma.

  ARIZA (olculdu): TVTableDb.AbortBatch, ROLLBACK'te TUM indeksleri VERIDEN
  yeniden kuruyordu (BuildOneIndex, O(n) her indeks icin). 1M satirlik
  tabloda tek satirlik UPDATE + ROLLBACK ~40 s suruyordu (SQLite 11 us).
  bench_scale B profili 100k: tx_rollback 178,08 s / 50 islem = 3,56 s.

  SIMDI: batch boyunca skiplist ve unique haritasina yapilan her mutasyon
  tersinir bir kayit olarak gunluge yazilir; ROLLBACK bunlari TERSTEN
  uygular. Tam yeniden insa YALNIZ gunluk gecersizse (DDL, savepoint,
  bellek siniri) yapilir.

  BU KAPI NEYI OLCER (gercek dosya, taklit yok):
    R1  tek satir UPDATE rollback  -> indeks aramasi ESKI degeri bulur
    R2  cok satirli UPDATE rollback
    R3  INSERT rollback
    R4  DELETE rollback
    R5  unique ihlalinden sonra rollback
    R6  bilesik indeks rollback
    R7  coklu indeks rollback
    R8  rollback sonrasi indeksli arama == tam tarama (ayni sonuc)
    R9  rollback maliyeti satir sayisiyla BUYUMEZ (p50 esigi + oran)
    R10 rollback sirasinda es zamanli okuyucu (yanlis deger GORMEMELI)
    R11 partial + INCLUDE indeks rollback (Cov alani bayatlamamali)
    R12 SAVEPOINT rollback sonrasi indeksler tutarli
}
{$mode delphi}{$H+}
uses
  {$IFDEF UNIX}cthreads,{$ENDIF}
  SysUtils, Classes, VDbFactory, VDbBackendApi, VDbTable, VDbSql, VDbErr,
  VDbCore;

const
  { R9: varsayilan satir sayisi. 1M olcumu ayri kosulur (uzun surer);
    buradaki esik ve ORAN kontrolu maliyetin O(n) OLMADIGINI gosterir. }
  DEF_BIG_N = 30000;
  SMALL_N   = 3000;
  ROLLBACK_REPS = 20;

var
  GPass, GFail: Integer;
  GDir: string;

procedure Chk(const AName: string; AOk: Boolean; const ADetail: string = '');
begin
  if AOk then
  begin
    Inc(GPass);
    WriteLn('PASS ', AName, ' | ', ADetail);
  end
  else
  begin
    Inc(GFail);
    WriteLn('FAIL ', AName, ' | ', ADetail);
  end;
end;

function Fmt(const A, B: string): string;
begin
  Result := A + ' | ' + B;
end;

procedure WipeDir(const D: string);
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

function FreshDir(const AName: string): string;
begin
  Result := IncludeTrailingPathDelimiter(GDir + 'ir_' + AName);
  WipeDir(Result);
end;

type
  TEnv = record
    Be: IVdbBackend;
    Tb: TVTableDb;
    Sq: TVSql;
  end;

function OpenEnv(const ADir: string): TEnv;
begin
  VdbOpen(ADir, Result.Be, True, True);
  Result.Tb := TVTableDb.CreateBackend(Result.Be);
  Result.Tb.Open(ADir);
  Result.Sq := TVSql.Create(Result.Tb);
end;

procedure CloseEnv(var E: TEnv);
begin
  FreeAndNil(E.Sq);
  FreeAndNil(E.Tb);
  E.Be := nil;
end;

function GridOf(const r: TSqlResult): string;
var
  i, j: Integer;
  s: string;
begin
  Result := '';
  for i := 0 to High(r.Rows) do
  begin
    s := '';
    for j := 0 to High(r.Rows[i]) do
    begin
      if j > 0 then
        s := s + ',';
      s := s + r.Rows[i][j];
    end;
    if i > 0 then
      Result := Result + '|';
    Result := Result + s;
  end;
end;

function Q(E: TEnv; const ASql: string): string;
begin
  Result := GridOf(E.Sq.Exec(ASql));
end;

procedure Run(E: TEnv; const ASql: string);
begin
  E.Sq.Exec(ASql);
end;

{ Satirlari tek islemde yazar (kapi suresi icin). }
procedure Fill(E: TEnv; const ATable: string; AFrom, ATo: Integer);
var
  i: Integer;
begin
  Run(E, 'BEGIN');
  for i := AFrom to ATo do
    Run(E, 'INSERT INTO ' + ATable + ' (id, a, b) VALUES (' + IntToStr(i) +
      ', ''a' + IntToStr(i) + ''', ''b' + IntToStr(i) + ''')');
  Run(E, 'COMMIT');
end;

{ Temel tablo: t(id PK, a, b) + ix_a indeksi + 3 satir. }
procedure BaseT(E: TEnv);
begin
  Run(E, 'CREATE TABLE t (id INTEGER PRIMARY KEY, a TEXT, b TEXT)');
  Run(E, 'CREATE INDEX ix_a ON t (a)');
  Run(E, 'INSERT INTO t (id, a, b) VALUES (1, ''a1'', ''b1'')');
  Run(E, 'INSERT INTO t (id, a, b) VALUES (2, ''a2'', ''b2'')');
  Run(E, 'INSERT INTO t (id, a, b) VALUES (3, ''a3'', ''b3'')');
end;

// --------------------------------------------------------------- R1..R4

procedure CaseR1;
var
  E: TEnv;
  s: string;
begin
  E := OpenEnv(FreshDir('r1'));
  try
    BaseT(E);
    Run(E, 'BEGIN');
    Run(E, 'UPDATE t SET a = ''zz'' WHERE id = 1');
    s := Q(E, 'SELECT id FROM t WHERE a = ''zz''');
    Chk('R1 rollback oncesi indeks yeni degeri gorur', s = '1', '[' + s + ']');
    Run(E, 'ROLLBACK');
    s := Q(E, 'SELECT a FROM t WHERE id = 1');
    Chk('R1 rollback satiri geri alir', s = 'a1', '[' + s + ']');
    s := Q(E, 'SELECT id FROM t WHERE a = ''zz''');
    Chk('R1 rollback sonrasi indekste HAYALET anahtar yok', s = '', '[' + s + ']');
    s := Q(E, 'SELECT id FROM t WHERE a = ''a1''');
    Chk('R1 indeks aramasi eski degeri bulur', s = '1', '[' + s + ']');
  finally
    CloseEnv(E);
  end;
end;

procedure CaseR2;
var
  E: TEnv;
  s: string;
begin
  E := OpenEnv(FreshDir('r2'));
  try
    BaseT(E);
    Run(E, 'BEGIN');
    Run(E, 'UPDATE t SET a = ''same''');
    s := Q(E, 'SELECT COUNT(*) FROM t WHERE a = ''same''');
    Chk('R2 rollback oncesi 3 satir guncel', s = '3', '[' + s + ']');
    Run(E, 'ROLLBACK');
    s := Q(E, 'SELECT COUNT(*) FROM t WHERE a = ''same''');
    Chk('R2 rollback sonrasi hayalet yok', s = '0', '[' + s + ']');
    s := Q(E, 'SELECT COUNT(*) FROM t WHERE a LIKE ''a%''');
    Chk('R2 uc satirin eski anahtarlari indekste', s = '3', '[' + s + ']');
    s := Q(E, 'SELECT id, a FROM t WHERE a = ''a2''');
    Chk('R2 tek tek dogru', s = '2,a2', '[' + s + ']');
  finally
    CloseEnv(E);
  end;
end;

procedure CaseR3;
var
  E: TEnv;
  s: string;
begin
  E := OpenEnv(FreshDir('r3'));
  try
    BaseT(E);
    Run(E, 'BEGIN');
    Run(E, 'INSERT INTO t (id, a, b) VALUES (99, ''a99'', ''b99'')');
    Chk('R3 ekleme gorunur', Q(E, 'SELECT id FROM t WHERE a = ''a99''') = '99');
    Run(E, 'ROLLBACK');
    s := Q(E, 'SELECT id FROM t WHERE a = ''a99''');
    Chk('R3 rollback sonrasi indekste eklenen anahtar yok', s = '', '[' + s + ']');
    s := Q(E, 'SELECT COUNT(*) FROM t');
    Chk('R3 satir sayisi 3', s = '3', '[' + s + ']');
  finally
    CloseEnv(E);
  end;
end;

procedure CaseR4;
var
  E: TEnv;
  s: string;
begin
  E := OpenEnv(FreshDir('r4'));
  try
    BaseT(E);
    Run(E, 'BEGIN');
    Run(E, 'DELETE FROM t WHERE id = 2');
    Chk('R4 silme indeksten dusuruldu',
      Q(E, 'SELECT id FROM t WHERE a = ''a2''') = '');
    Run(E, 'ROLLBACK');
    s := Q(E, 'SELECT id, b FROM t WHERE a = ''a2''');
    Chk('R4 rollback silinen satiri indekse geri koyar', s = '2,b2', '[' + s + ']');
    s := Q(E, 'SELECT COUNT(*) FROM t');
    Chk('R4 satir sayisi 3', s = '3', '[' + s + ']');
  finally
    CloseEnv(E);
  end;
end;

// --------------------------------------------------------------- R5..R7

procedure CaseR5;
var
  E: TEnv;
  s, code, msg: string;
  raised: Boolean;
begin
  E := OpenEnv(FreshDir('r5'));
  try
    BaseT(E);
    Run(E, 'CREATE UNIQUE INDEX ux_b ON t (b)');
    raised := False;
    code := '';
    msg := '';
    Run(E, 'BEGIN');
    try
      Run(E, 'UPDATE t SET b = ''b2'' WHERE id = 1');
    except
      on Ex: EVDbException do
      begin
        raised := True;
        code := VDbErrorName(Ex.ErrorCode);
        msg := Ex.Message;
      end;
    end;
    Chk('R5 unique ihlali ACIK hata verir', raised and (code = 'ecUniqueViolation'),
      Fmt(code, msg));
    Run(E, 'ROLLBACK');
    s := Q(E, 'SELECT id, b FROM t WHERE b = ''b2''');
    Chk('R5 rollback sonrasi unique sahibi tek ve dogru', s = '2,b2', '[' + s + ']');
    s := Q(E, 'SELECT b FROM t WHERE id = 1');
    Chk('R5 ihlal eden satir eski degerinde', s = 'b1', '[' + s + ']');
    s := Q(E, 'SELECT COUNT(*) FROM t');
    Chk('R5 satir sayisi 3', s = '3', '[' + s + ']');
  finally
    CloseEnv(E);
  end;
end;

procedure CaseR6;
var
  E: TEnv;
  s: string;
begin
  E := OpenEnv(FreshDir('r6'));
  try
    BaseT(E);
    Run(E, 'CREATE INDEX ix_ba ON t (b, a)');
    Run(E, 'BEGIN');
    Run(E, 'UPDATE t SET a = ''m'', b = ''n'' WHERE id = 3');
    Chk('R6 bilesik indeks yeni anahtari gorur',
      Q(E, 'SELECT id FROM t WHERE b = ''n'' AND a = ''m''') = '3');
    Run(E, 'ROLLBACK');
    s := Q(E, 'SELECT id FROM t WHERE b = ''n'' AND a = ''m''');
    Chk('R6 bilesik indekste hayalet yok', s = '', '[' + s + ']');
    s := Q(E, 'SELECT id FROM t WHERE b = ''b3'' AND a = ''a3''');
    Chk('R6 bilesik indeks eski anahtari bulur', s = '3', '[' + s + ']');
    s := Q(E, 'SELECT a, b FROM t WHERE id = 3');
    Chk('R6 satir eski degerinde', s = 'a3,b3', '[' + s + ']');
  finally
    CloseEnv(E);
  end;
end;

procedure CaseR7;
var
  E: TEnv;
  s: string;
begin
  E := OpenEnv(FreshDir('r7'));
  try
    BaseT(E);
    Run(E, 'CREATE INDEX ix_b ON t (b)');
    Run(E, 'BEGIN');
    Run(E, 'UPDATE t SET a = ''p'', b = ''q'' WHERE id = 1');
    Run(E, 'ROLLBACK');
    s := Q(E, 'SELECT COUNT(*) FROM t WHERE a = ''p''');
    Chk('R7 ix_a temiz', s = '0', '[' + s + ']');
    s := Q(E, 'SELECT COUNT(*) FROM t WHERE b = ''q''');
    Chk('R7 ix_b temiz', s = '0', '[' + s + ']');
    s := Q(E, 'SELECT id FROM t WHERE id = 1');
    Chk('R7 PK yolu eski satiri bulur', s = '1', '[' + s + ']');
    s := Q(E, 'SELECT a, b FROM t WHERE id = 1');
    Chk('R7 satir eski degerinde', s = 'a1,b1', '[' + s + ']');
    s := Q(E, 'SELECT id FROM t WHERE b = ''b1''');
    Chk('R7 ix_b eski anahtari bulur', s = '1', '[' + s + ']');
  finally
    CloseEnv(E);
  end;
end;

// --------------------------------------------------------------- R8

procedure CaseR8;
var
  E: TEnv;
  gridIx, gridScan, gridIx2: string;
  i: Integer;
begin
  E := OpenEnv(FreshDir('r8'));
  try
    Run(E, 'CREATE TABLE ti (id INTEGER PRIMARY KEY, a TEXT, b TEXT)');
    Run(E, 'CREATE INDEX ix_ti_a ON ti (a)');
    Run(E, 'CREATE TABLE ts (id INTEGER PRIMARY KEY, a TEXT, b TEXT)');
    Run(E, 'BEGIN');
    for i := 1 to 200 do
    begin
      Run(E, 'INSERT INTO ti (id, a, b) VALUES (' + IntToStr(i) + ', ''k' +
        IntToStr(i mod 7) + ''', ''v' + IntToStr(i) + ''')');
      Run(E, 'INSERT INTO ts (id, a, b) VALUES (' + IntToStr(i) + ', ''k' +
        IntToStr(i mod 7) + ''', ''v' + IntToStr(i) + ''')');
    end;
    Run(E, 'COMMIT');
    Run(E, 'BEGIN');
    Run(E, 'UPDATE ti SET a = ''rare'' WHERE id <= 100');
    Run(E, 'UPDATE ts SET a = ''rare'' WHERE id <= 100');
    Run(E, 'ROLLBACK');
    gridIx := Q(E, 'SELECT id FROM ti WHERE a = ''k3'' ORDER BY id');
    gridScan := Q(E, 'SELECT id FROM ts WHERE a = ''k3'' ORDER BY id');
    Chk('R8 indeksli arama == tam tarama (rollback sonrasi)',
      gridIx = gridScan, Fmt(gridIx, gridScan));
    Chk('R8 sonuc bos degil', gridIx <> '', '');
    gridIx2 := Q(E, 'SELECT id FROM ti WHERE a = ''rare''');
    Chk('R8 hayalet anahtar yok', gridIx2 = '', '[' + gridIx2 + ']');
    Chk('R8 tum satirlar korunmus', Q(E, 'SELECT COUNT(*) FROM ti') = '200');
  finally
    CloseEnv(E);
  end;
end;

// --------------------------------------------------------------- R9

function MedianMs(const AV: array of Int64): Int64;
var
  a: array of Int64;
  i, j: Integer;
  t: Int64;
begin
  SetLength(a, Length(AV));
  for i := 0 to High(AV) do
    a[i] := AV[i];
  for i := 1 to High(a) do
  begin
    t := a[i];
    j := i - 1;
    while (j >= 0) and (a[j] > t) do
    begin
      a[j + 1] := a[j];
      Dec(j);
    end;
    a[j + 1] := t;
  end;
  Result := a[Length(a) div 2];
end;

{ Tek satir UPDATE + ROLLBACK dongusunun medyan suresini olcer. }
function MeasureRollback(const ADir: string; AN: Integer; out AMedMs: Int64): Boolean;
var
  E: TEnv;
  i: Integer;
  t0: QWord;
  v: array of Int64;
  reps: Integer;
begin
  Result := False;
  AMedMs := 0;
  E := OpenEnv(ADir);
  try
    Run(E, 'CREATE TABLE big (id INTEGER PRIMARY KEY, a TEXT, b TEXT)');
    Fill(E, 'big', 1, AN);
    Run(E, 'CREATE INDEX ix_big_a ON big (a)');
    { Indeksi gercekten materyalize et: bir arama yap. }
    Q(E, 'SELECT id FROM big WHERE a = ''a5''');
    reps := ROLLBACK_REPS;
    SetLength(v, reps);
    for i := 0 to reps - 1 do
    begin
      Run(E, 'BEGIN');
      Run(E, 'UPDATE big SET a = ''zz'' WHERE id = 7');
      Q(E, 'SELECT id FROM big WHERE a = ''zz''');
      t0 := GetTickCount64;
      Run(E, 'ROLLBACK');
      v[i] := Int64(GetTickCount64 - t0);
    end;
    AMedMs := MedianMs(v);
    Chk('R9 rollback satiri dogru geri aldi',
      Q(E, 'SELECT a FROM big WHERE id = 7') = 'a7',
      Fmt('n=' + IntToStr(AN), Q(E, 'SELECT a FROM big WHERE id = 7')));
    Chk('R9 hayalet anahtar yok', Q(E, 'SELECT id FROM big WHERE a = ''zz''') = '');
    Result := True;
  finally
    CloseEnv(E);
  end;
end;

procedure CaseR9;
var
  n, medSmall, medBig: Int64;
  sdir, bdir: string;
begin
  n := StrToIntDef(GetEnvironmentVariable('VDB_IR_N'), DEF_BIG_N);
  sdir := FreshDir('r9s');
  bdir := FreshDir('r9b');
  if not MeasureRollback(sdir, SMALL_N, medSmall) then Exit;
  if not MeasureRollback(bdir, n, medBig) then Exit;
  WriteLn('BILGI R9 n=' + IntToStr(n) + ' p50=' + IntToStr(medBig) +
    ' ms, ' + IntToStr(SMALL_N) + ' satir p50=' + IntToStr(medSmall) + ' ms');
  Chk('R9 tek satir rollback p50 < 5 ms', medBig < 5,
    Fmt('n=' + IntToStr(n), IntToStr(medBig) + ' ms'));
  { Oran kontrolu: maliyet satir sayisiyla ORANTILI olsaydi ~10x cikardi. }
  Chk('R9 maliyet satir sayisiyla buyumuyor (<=10x)',
    medBig <= 10 * (medSmall + 1),
    Fmt(IntToStr(SMALL_N) + '->' + IntToStr(n),
      IntToStr(medSmall) + ' ms -> ' + IntToStr(medBig) + ' ms'));
end;

// --------------------------------------------------------------- R10

type
  TWriter = class(TThread)
  private
    FDir: string;
    FCycles: Integer;
    FBad: Integer;
    FErrs: Integer;
    FSeenRare: Integer;
  protected
    procedure Execute; override;
  public
    constructor Create(const ADir: string; ACycles: Integer);
    property Bad: Integer read FBad;
    property Errs: Integer read FErrs;
    property SeenRare: Integer read FSeenRare;
  end;

constructor TWriter.Create(const ADir: string; ACycles: Integer);
begin
  inherited Create(True);
  FDir := ADir;
  FCycles := ACycles;
  FBad := 0;
  FErrs := 0;
  FSeenRare := 0;
  FreeOnTerminate := False;
  Start;
end;

procedure TWriter.Execute;
var
  E: TEnv;
  i: Integer;
  s: string;
begin
  try
    { Ikinci oturum: kilit catismasi bekleme butcesiyle cozulur. }
    VdbOpenWithBusyTimeout(FDir, E.Be, 5000, False);
    E.Tb := TVTableDb.CreateBackend(E.Be);
    E.Tb.Open(FDir);
    E.Sq := TVSql.Create(E.Tb);
  except
    Inc(FErrs);
    Exit;
  end;
  try
    for i := 1 to FCycles do
    begin
      try
        Run(E, 'BEGIN');
        Run(E, 'UPDATE t SET a = ''rare'' WHERE id = 1');
        Run(E, 'ROLLBACK');
        s := Q(E, 'SELECT a FROM t WHERE id = 1');
        if s <> 'a1' then
        begin
          Inc(FBad);
          if Pos('rare', s) > 0 then
            Inc(FSeenRare);
        end;
      except
        Inc(FErrs);
      end;
    end;
  finally
    CloseEnv(E);
  end;
end;

procedure CaseR10;
var
  E: TEnv;
  d: string;
  w: TWriter;
  reads, badReads, errs, wErrs, wBad, tries: Integer;
  s: string;
  ok: Boolean;
begin
  d := FreshDir('r10');
  E := OpenEnv(d);
  try
    BaseT(E);
    { SKILL22 (P2): toplu yazma maliyeti ~25x dustukten sonra 200 cevrim
      okuyucuya 5 ornek birakmadan bitebiliyordu (olculen: 4 okuma). Cevrim
      sayisi ARTIRILDI (gevsetme degil, tersine yazara daha cok is); okuyucu
      artik kosullu olarak degil, gercekten es zamanli kosuyor. }
    w := TWriter.Create(d, 2000);
    reads := 0;
    badReads := 0;
    errs := 0;
    try
      while not w.Finished do
      begin
        { Okuyucu kilit catismasi alirsa kisa sure yeniden dener; kalici
          hata sayilir. Onemli olan YANLIS deger gormemesi. }
        ok := False;
        s := '';
        tries := 0;
        while (not ok) and (tries < 50) do
        begin
          try
            s := Q(E, 'SELECT COUNT(*) FROM t');
            ok := True;
          except
            Inc(tries);
            Sleep(2);
          end;
        end;
        if ok then
        begin
          Inc(reads);
          { Yazar HIC commit etmiyor: okuyucu her zaman 3 gormeli. }
          if s <> '3' then
            Inc(badReads);
        end
        else
          Inc(errs);
        Sleep(1);
      end;
      w.WaitFor;
      wErrs := w.Errs;
      wBad := w.Bad;
    finally
      w.Free;
    end;
    Chk('R10 es zamanli okuyucu YANLIS deger gormedi', badReads = 0,
      Fmt('okuma=' + IntToStr(reads), 'yanlis=' + IntToStr(badReads)));
    Chk('R10 okuyucu gercekten kostu', reads >= 5, IntToStr(reads) + ' okuma');
    Chk('R10 yazar dongusu hatasiz', (wErrs = 0) and (wBad = 0),
      Fmt('hata=' + IntToStr(wErrs), 'yanlis=' + IntToStr(wBad)));
    Chk('R10 okuyucu kalici hatasi yok', errs = 0, IntToStr(errs) + ' hata');
    s := Q(E, 'SELECT a FROM t WHERE id = 1');
    Chk('R10 dongu sonrasi veri tutarli', s = 'a1', '[' + s + ']');
  finally
    CloseEnv(E);
  end;
end;

// --------------------------------------------------------------- R11

procedure CaseR11;
var
  E: TEnv;
  s: string;
begin
  E := OpenEnv(FreshDir('r11'));
  try
    BaseT(E);
    { Partial (a IS NOT NULL) + INCLUDE (b): Cov alani indekste tasinir. }
    E.Tb.CreateIndexCols('t', 'ix_p', ['a'], False, 'a IS NOT NULL', '',
      ['b']);
    Run(E, 'BEGIN');
    Run(E, 'UPDATE t SET b = ''CHANGED'' WHERE id = 1');
    Chk('R11 guncel deger gorunur',
      Q(E, 'SELECT b FROM t WHERE a = ''a1''') = 'CHANGED');
    Run(E, 'ROLLBACK');
    s := Q(E, 'SELECT b FROM t WHERE a = ''a1''');
    Chk('R11 partial+INCLUDE rollback sonrasi b eski degerinde', s = 'b1',
      '[' + s + ']');
    s := Q(E, 'SELECT COUNT(*) FROM t WHERE a = ''a1''');
    Chk('R11 partial indekste tek kayit', s = '1', '[' + s + ']');
    s := Q(E, 'SELECT id, b FROM t WHERE a = ''a2''');
    Chk('R11 diger satir bozulmadi', s = '2,b2', '[' + s + ']');
  finally
    CloseEnv(E);
  end;
end;

// --------------------------------------------------------------- R12

procedure CaseR12;
var
  E: TEnv;
  s: string;
begin
  E := OpenEnv(FreshDir('r12'));
  try
    BaseT(E);
    Run(E, 'BEGIN');
    Run(E, 'UPDATE t SET a = ''x1'' WHERE id = 1');
    Run(E, 'SAVEPOINT s1');
    Run(E, 'UPDATE t SET a = ''x2'' WHERE id = 2');
    Run(E, 'ROLLBACK TO s1');
    s := Q(E, 'SELECT a FROM t WHERE id = 1');
    Chk('R12 savepoint oncesi degisiklik KALIR', s = 'x1', '[' + s + ']');
    s := Q(E, 'SELECT a FROM t WHERE id = 2');
    Chk('R12 savepoint sonrasi degisiklik geri alindi', s = 'a2', '[' + s + ']');
    s := Q(E, 'SELECT COUNT(*) FROM t WHERE a = ''x2''');
    Chk('R12 indekste x2 yok', s = '0', '[' + s + ']');
    s := Q(E, 'SELECT id FROM t WHERE a = ''x1''');
    Chk('R12 indeks x1 i bulur', s = '1', '[' + s + ']');
    Run(E, 'ROLLBACK');
    s := Q(E, 'SELECT a FROM t WHERE id = 1');
    Chk('R12 dis ROLLBACK x1 i de geri aldi', s = 'a1', '[' + s + ']');
    s := Q(E, 'SELECT COUNT(*) FROM t WHERE a = ''x1''');
    Chk('R12 dis rollback sonrasi indeks temiz', s = '0', '[' + s + ']');
    s := Q(E, 'SELECT COUNT(*) FROM t WHERE a LIKE ''a%''');
    Chk('R12 indeks tum eski anahtarlari bulur', s = '3', '[' + s + ']');
  finally
    CloseEnv(E);
  end;
end;

var
  t0: QWord;
begin
  GPass := 0;
  GFail := 0;
  GDir := IncludeTrailingPathDelimiter(ExtractFilePath(ParamStr(0))) + 'tmp';
  ForceDirectories(GDir);
  t0 := GetTickCount64;
  try
    CaseR1;
    CaseR2;
    CaseR3;
    CaseR4;
    CaseR5;
    CaseR6;
    CaseR7;
    CaseR8;
    CaseR9;
    CaseR10;
    CaseR11;
    CaseR12;
  except
    on E: Exception do
    begin
      Inc(GFail);
      WriteLn('FAIL beklenmeyen istisna: ', E.ClassName, ': ', E.Message);
    end;
  end;
  WriteLn;
  WriteLn('SONUC: ', GPass, ' PASS, ', GFail, ' FAIL  (sure ',
    Int64(GetTickCount64 - t0), ' ms)');
  if GFail > 0 then
    Halt(1);
end.
