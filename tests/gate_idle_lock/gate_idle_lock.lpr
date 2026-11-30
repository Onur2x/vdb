program gate_idle_lock;
{ SKILL9 KALICI REGRESYON KAPISI - "oturum BOSTA iken hicbir kilit yoktur".
  VDbSync.pas:142 kurali boyle yaziyor; bu kapi kuralin CALISMA ZAMANINDA
  tutuldugunu olcer.

  OLCULEN GERCEK KUSUR (Fix 9bc, f9bb kosusu): TVdbGate'in derinlik sayaci
  (FDepth) tum parcaciklarin paylastigi bir alandi, yigin ise parcaciga
  ozeldi. Iki ic ice giris + iki cikistan sonra yiginda bayat kayit kaliyor;
  sonraki giris FCs.Enter ve OnFirstEnter'i atliyor, baska bir parcacigin
  cikisi OnLastLeave'i atliyordu. Sonuc: AcquireRead/ReleaseRead eslesmiyor,
  FReadDepth 1'de kaliyor ve veri dosyasinda PAYLASIMLI byte-range kilit
  oturum bosta iken asili kaliyordu. Windows'ta byte kilitleri ayni surecte
  de cakisir; yazicinin OpenEx -> LockExclusive adimi 30 s x 5 kez alinamaz
  ve yazici 0 satir yazar (olculen aclik: 211 s).

  BU KAPI NE YAPAR:
    1) TEK backend (tek TVdbGate) uzerinde iki parcacik, her biri kendi
       TVTableDb/TVSql oturumuyla islem yazar; ifade icinde ikinci bir ifade
       (SELECT/UPDATE) calisarak ic ice giris uretir.
    2) Parcaciklar bittikten sonra - hicbir is calismiyorken - iki bagimsiz
       kanit aranir:
         a) OS kaniti: taze bir handle ile veri dosyasinda TAM kilit
            alinabiliyor mu (VDbLockProbeText -> 'EX+' beklenir; 'EX-' veya
            'SH-' = birileri kilit tutuyor).
         b) Defter kaniti: depo handle'i icin kilit defteri bos mu
            (LockBookProbe False beklenir).
    3) Ayrica satirlarin hepsi kalici mi (bosa dusen islem yok) ve kapanip
       yeniden acildiktan sonra sayi korunuyor mu.
  Kontrol 3 tur kosar: bayat kayit birikimi tek turda gorunmeyebilir. }
{$mode delphi}{$H+}
uses
  {$IFDEF UNIX}cthreads,{$ENDIF}
  {$IFDEF WINDOWS}Windows,{$ENDIF}
  SysUtils, Classes, VDbFactory, VDbBackendApi, VDbBackendV3, VDbTable,
  VDbSql, VDbSync;

const
  ROUNDS = 3;
  NTHR = 2;
  PER_THR = 60;
  WAIT_MS = 120000;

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

type
  { Tek backend'i paylasan is parcacigi: kendi tablo/sql oturumu var.
    Not: backend ARAYUZ olarak tutulur (Fix 9an dersi: sinif degiskeninde
    tutulan backend asla yikilmaz ve tutamac/kilit sizdirir). }
  TWorker = class(TThread)
  private
    FBe: IVdbBackend;
    FDir: string;
    FSeed: Integer;
    FOk, FErr: Integer;
    FLastErr: string;
  protected
    procedure Execute; override;
  public
    constructor Create(const ABe: IVdbBackend; const ADir: string;
      ASeed: Integer);
    property Ok: Integer read FOk;
    property Err: Integer read FErr;
    property LastErr: string read FLastErr;
  end;

constructor TWorker.Create(const ABe: IVdbBackend; const ADir: string;
  ASeed: Integer);
begin
  inherited Create(True);
  FBe := ABe;
  FDir := ADir;
  FSeed := ASeed;
  FOk := 0;
  FErr := 0;
  FreeOnTerminate := False;
end;

procedure TWorker.Execute;
var
  Tb: TVTableDb;
  Sq: TVSql;
  i, base, id: Integer;
begin
  Tb := nil;
  Sq := nil;
  try
    Tb := TVTableDb.CreateBackend(FBe);
    Tb.Open(FDir);
    Sq := TVSql.Create(Tb);
    base := FSeed * 100000;
    for i := 1 to PER_THR do
    begin
      id := base + i;
      try
        Sq.Exec('BEGIN');
        Sq.Exec('INSERT INTO t (id, v) VALUES (' + IntToStr(id) + ', ''s'')');
        { Ic ice giris: ifade calisirken ikinci ifade. Eski TVdbGate burada
          yiginda bayat kayit birakiyordu. }
        Sq.Exec('SELECT COUNT(*) FROM t WHERE id = ' + IntToStr(id));
        Sq.Exec('UPDATE t SET v = ''u'' WHERE id = ' + IntToStr(id));
        Sq.Exec('COMMIT');
        Inc(FOk);
      except
        on E: Exception do
        begin
          Inc(FErr);
          if FLastErr = '' then
            FLastErr := E.ClassName + ': ' + E.Message;
          try
            Sq.Exec('ROLLBACK');
          except
            on E2: Exception do
              ;
          end;
        end;
      end;
    end;
  finally
    FreeAndNil(Sq);
    FreeAndNil(Tb);
  end;
end;

function CountAll(A: IVdbBackend): Integer;
var
  Tb: TVTableDb;
  Sq: TVSql;
  r: TSqlResult;
begin
  Result := -1;
  Tb := TVTableDb.CreateBackend(A);
  try
    Tb.Open(GDir);
    Sq := TVSql.Create(Tb);
    try
      r := Sq.Exec('SELECT COUNT(*) FROM t');
      if (Length(r.Rows) > 0) and (Length(r.Rows[0]) > 0) then
        Result := StrToIntDef(Trim(r.Rows[0][0]), -1);
    finally
      Sq.Free;
    end;
  finally
    Tb.Free;
  end;
end;

var
  AC: TVdbBackendV3;
  A: IVdbBackend;
  Tb0: TVTableDb;
  Sq0: TVSql;
  workers: array[0..NTHR - 1] of TWorker;
  i, round, okSum, errSum, expectRows, rows: Integer;
  t0: QWord;
  probeTxt: string;
  sh, lockHeld: Boolean;
  allDone: Boolean;
  detail: string;

begin
  GPass := 0;
  GFail := 0;
  GDir := IncludeTrailingPathDelimiter(ExtractFilePath(ParamStr(0)) + 'tmp');
  Wipe(GDir);
  GDb := GDir + 'gate.odb';

  AC := TVdbBackendV3.Create(GDb);
  A := AC;

  { Hazirlik: tabloyu kur. }
  Tb0 := TVTableDb.CreateBackend(A);
  Tb0.Open(GDir);
  Sq0 := TVSql.Create(Tb0);
  try
    Sq0.Exec('CREATE TABLE t (id INTEGER PRIMARY KEY, v TEXT)');
    Chk('IL0 hazirlik tablosu kuruldu', True, '');
  except
    on E: Exception do
      Chk('IL0 hazirlik tablosu kuruldu', False, E.ClassName + ': ' + E.Message);
  end;
  FreeAndNil(Sq0);
  FreeAndNil(Tb0);

  expectRows := 0;
  okSum := 0;
  errSum := 0;
  detail := '';

  for round := 1 to ROUNDS do
  begin
    for i := 0 to NTHR - 1 do
    begin
      workers[i] := TWorker.Create(A, GDir, round * 10 + i);
      workers[i].Start;
    end;

    { Sinirli bekleme: kilit hatasi testin kendisini kilitlemesin. }
    t0 := GetTickCount64;
    allDone := False;
    while (not allDone) and (GetTickCount64 - t0 < WAIT_MS) do
    begin
      allDone := True;
      for i := 0 to NTHR - 1 do
        if not workers[i].Finished then
          allDone := False;
      if not allDone then
        Sleep(10);
    end;

    if not allDone then
    begin
      WriteLn('FAIL IL1 tur ', round, ' is parcaciklari ', WAIT_MS,
        ' ms icinde bitmedi (kilitlenme)');
      Flush(Output);
      Halt(1);
    end;

    for i := 0 to NTHR - 1 do
    begin
      Inc(okSum, workers[i].Ok);
      Inc(errSum, workers[i].Err);
      if (detail = '') and (workers[i].Err > 0) then
        detail := workers[i].LastErr;
      workers[i].Free;
      workers[i] := nil;
    end;
    expectRows := expectRows + NTHR * PER_THR;

    Chk('IL1 tur ' + IntToStr(round) + ' tum islemler commit etti',
      errSum = 0, 'ok=' + IntToStr(okSum) + ' hata=' + IntToStr(errSum) +
      ' ' + detail);

    rows := CountAll(A);
    Chk('IL2 tur ' + IntToStr(round) + ' satir sayisi dogru',
      rows = expectRows,
      'satir=' + IntToStr(rows) + ' beklenen=' + IntToStr(expectRows));

    { a) OS kaniti: taze handle ile TAM kilit alinabiliyor mu? }
    probeTxt := VDbLockProbeText(GDb);
    Chk('IL3 tur ' + IntToStr(round) + ' bosta OS kilidi yok',
      Pos('EX+', probeTxt) = 1, 'probe=[' + probeTxt + ']');

    { b) Defter kaniti: depo handle'inin kilit defteri bos mu? }
    lockHeld := AC.Engine.Store.LockBookProbe(sh);
    Chk('IL4 tur ' + IntToStr(round) + ' bosta kilit defteri bos',
      not lockHeld, 'defter=' + BoolToStr(lockHeld, True) +
      ' paylasimli=' + BoolToStr(sh, True));
  end;

  { Kapanis ve yeniden acilis: satirlar kalici mi? }
  FreeAndNil(Sq0);
  Sq0 := nil;
  A := nil;
  AC := nil;

  AC := TVdbBackendV3.Create(GDb);
  A := AC;
  rows := CountAll(A);
  Chk('IL5 yeniden acilista satir sayisi korundu', rows = expectRows,
    'satir=' + IntToStr(rows) + ' beklenen=' + IntToStr(expectRows));

  A := nil;
  AC := nil;

  WriteLn;
  WriteLn('SONUC: ', GPass, ' PASS, ', GFail, ' FAIL');
  Flush(Output);
  if GFail > 0 then
    Halt(1);
end.
