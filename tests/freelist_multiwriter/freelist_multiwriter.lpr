program freelist_multiwriter;
{ SKILL9 6: COKLU YAZICI FREELIST REGRESYON KAPISI.

  Kabul kriteri (SKILL9): iki veya daha fazla oturum ayni veritabaninda uzun
  sure yazarken
    - hicbir sayfa iki kez tahsis edilmemeli,
    - hicbir commit edilmis kayit kaybolmamali (ve silinen kayit geri
      gelmemeli),
    - freelist zinciri, meta sayaci ve sayfa sayaci tutarli kalmali.

  Her turda su kapilar kosulur:
    V1  TAZE salt-okunur oturumda VerifyEx(vmFull) -> yapi + CRC + heap +
        tasma + trunk + anahtar sayisi + freelist zinciri + sayac.
    V2  Yazan oturumun kendi deposunda VerifyFreeList -> zincir/sayac/tekrar.
    V3  Meta FreeCount = zincirdeki girdi sayisi.
    V4  Sayfa sayaci MONOTON (asla geri gitmez). SKILL9'un kok nedeni buydu.
    V5  Beklenen satir sayisi (silinen kayitlar geri gelmiyor).
    V6  Silinen kimliklerin hicbiri dosyada YOK.

  Modlar (ParamStr(1)):
    seq   : iki oturum, tek is parcacigi; A ekler / B siler, capraz
            checkpoint + WAL budama + trunk devri + bayat cerceve senaryosu.
            Varsayilan; her turda TUM kapilar kosulur.
    thr   : iki yazici thread + ana is parcaciginda periyodik checkpoint
            (thread modu). Sonunda TUM kapilar.
    proc  : iki AYRI SUREC yazici (worker) + ana surecte checkpoint ve
            dogrulama (surec modu).
    worker: yalniz proc modunun cocuk sureci icin (dogrudan cagrilmaz).

  Cikis kodu: FAIL sayisi > 0 ise 1, degilse 0. }

{$mode delphi}{$H+}
{$IFDEF UNIX}{$DEFINE USE_CTHREADS}{$ENDIF}

uses
  {$IFDEF UNIX}cthreads,{$ENDIF}
  {$IFDEF WINDOWS}Windows,{$ENDIF}
  SysUtils, Classes, SyncObjs, Process,
  VDbBackendApi, VDbFactory, VDbBackendV3, VDbPageEngine, VDbTable, VDbSql,
  VDbPageStore;

const
  BASE_ROWS = 300;
  INSERT_PER_ROUND = 40;
  DELETE_PER_ROUND = 25;

type
  TIntArray = array of Integer;

var
  GDir, GDb, GExe: string;
  GLock: TCriticalSection;
  GPass, GFail: Integer;
  GLastPages: LongWord;
  GDeleted: TIntArray;

procedure WipeDir(const ADir: string);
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
          WipeDir(d + sr.Name)
        else
          SysUtils.DeleteFile(d + sr.Name);
      end;
    until FindNext(sr) <> 0;
    FindClose(sr);
  end;
end;

procedure Chk(const AName: string; AOk: Boolean; const ADetail: string);
begin
  GLock.Enter;
  try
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
  finally
    GLock.Leave;
  end;
end;

function CountRows(const ADb: string; out AErr: string): Int64;
var
  Own: IVdbBackend;
  Tb: TVTableDb;
  Sq: TVSql;
begin
  Result := -1;
  AErr := '';
  Own := nil;
  Tb := nil;
  Sq := nil;
  try
    try
      { Fix 9an: backend ARABELIM degiskende tutulur. Sinif tipi degiskene
        atanan TInterfacedObject `:= nil` ile serbest BIRAKILMAZ; acik kalan
        handle paylasimli kilidi tutar ve ayni surecte istenen tam kilidi
        engeller (olculen: soak_phased'de 211 sn ac). }
      Own := TVdbBackendV3.CreateReadOnly(ADb);
      Tb := TVTableDb.CreateBackend(Own);
      Tb.Open(ExtractFileDir(ADb));
      Sq := TVSql.Create(Tb);
      Result := StrToInt64Def(Trim(Sq.Exec('SELECT COUNT(*) FROM t').Rows[0][0]), -1);
    except
      on E: Exception do
        AErr := E.ClassName + ': ' + E.Message;
    end;
  finally
    FreeAndNil(Sq);
    FreeAndNil(Tb);
    Own := nil;
  end;
end;

function RowExists(const ADb: string; AId: Int64; out AErr: string): Boolean;
var
  Own: IVdbBackend;
  Tb: TVTableDb;
  Sq: TVSql;
begin
  Result := False;
  AErr := '';
  Own := nil;
  Tb := nil;
  Sq := nil;
  try
    try
      { Fix 9an: bkz. CountRows; ara belim olmadan handle sizar. }
      Own := TVdbBackendV3.CreateReadOnly(ADb);
      Tb := TVTableDb.CreateBackend(Own);
      Tb.Open(ExtractFileDir(ADb));
      Sq := TVSql.Create(Tb);
      Result := StrToInt64Def(Trim(
        Sq.Exec(Format('SELECT COUNT(*) FROM t WHERE id = %d', [AId])).Rows[0][0]), 0) > 0;
    except
      on E: Exception do
        AErr := E.ClassName + ': ' + E.Message;
    end;
  finally
    FreeAndNil(Sq);
    FreeAndNil(Tb);
    Own := nil;
  end;
end;

{ V1: TAZE salt-okunur oturumda tam yapisal dogrulama. }
procedure CheckFullVerify(const ATag, ADb: string);
var
  Own: IVdbBackend;
  Be: TVdbBackendV3;
  rep: string;
  ok: Boolean;
begin
  Own := nil;
  Be := nil;
  ok := False;
  rep := '';
  try
    try
      { Fix 9an: bkz. CountRows. }
      Own := TVdbBackendV3.CreateReadOnly(ADb);
      Be := Own as TVdbBackendV3;
      ok := Be.Engine.VerifyEx(vmFull, True, rep);
    except
      on E: Exception do
        rep := 'istisna: ' + E.ClassName + ': ' + E.Message;
    end;
  finally
    Be := nil;
    Own := nil;
  end;
  Chk(ATag + ' V1_verify', ok, rep);
end;

{ V2/V3/V4: yazan oturumun deposunda zincir, sayac ve monotonluk. }
procedure CheckStore(const ATag: string; AStore: TVdbPageStore);
var
  fp: TVdbPageNoArray;
  err: string;
  ok, cntOk, monoOk: Boolean;
  n, pc: LongWord;
  det: string;
begin
  err := '';
  ok := AStore.VerifyFreeList(fp, err);
  n := LongWord(Length(fp));
  cntOk := ok and (AStore.FreeCount = n);
  pc := AStore.PageCount;
  monoOk := pc >= GLastPages;
  if pc > GLastPages then GLastPages := pc;
  det := Format('zincir=%u meta=%u sayfa=%u', [n, AStore.FreeCount, pc]);
  if err <> '' then det := det + ' hata=' + err;
  Chk(ATag + ' V2_freelist', ok, det);
  Chk(ATag + ' V3_free_sayaci', cntOk, Format('zincir=%u meta=%u',
    [n, AStore.FreeCount]));
  Chk(ATag + ' V4_sayfa_monoton', monoOk, Format('simdi=%u onceki=%u',
    [pc, GLastPages]));
end;

{ V5: beklenen satir sayisi. }
procedure CheckCount(const ATag, ADb: string; AExpected: Int64);
var
  e: string;
  cnt: Int64;
begin
  cnt := CountRows(ADb, e);
  if e <> '' then
  begin
    Chk(ATag + ' V5_satir_sayisi', False, 'okuma hatasi: ' + e);
    Exit;
  end;
  Chk(ATag + ' V5_satir_sayisi', cnt = AExpected,
    Format('sayi=%d beklenen=%d', [cnt, AExpected]));
end;

{ V6: silinen kimlikler geri gelmemis olmali. }
procedure CheckDeletedGone(const ATag, ADb: string);
var
  i: Integer;
  e: string;
  bad: Integer;
begin
  bad := 0;
  for i := 0 to High(GDeleted) do
  begin
    if RowExists(ADb, GDeleted[i], e) then
    begin
      Inc(bad);
      WriteLn('  GERI_GELEN id=', GDeleted[i]);
    end;
    if e <> '' then
      WriteLn('  OKUMA_HATASI id=', GDeleted[i], ' ', e);
  end;
  Chk(ATag + ' V6_silinen_kayit', bad = 0, Format('kontrol=%d geri_gelen=%d',
    [Length(GDeleted), bad]));
end;

{ ------------------------------------------------------------------ seq }

procedure RunSeq;
var
  A, B: TVdbBackendV3;
  Ta, Tb: TVTableDb;
  Sa, Sb: TVSql;
  R, k, id, delId, delOk: Integer;
  expected: Int64;
  ipos: Integer;
begin
  ipos := 0;
  GLastPages := 0;
  expected := BASE_ROWS;
  A := TVdbBackendV3.Create(GDb);
  Ta := TVTableDb.CreateBackend(A);
  Ta.Open(GDir);
  Sa := TVSql.Create(Ta);
  try
    Sa.Exec('CREATE TABLE t (id INTEGER PRIMARY KEY, v INTEGER, s TEXT)');
    Ta.BeginBatch;
    try
      for k := 1 to BASE_ROWS do
        Sa.Exec(Format('INSERT INTO t (id, v, s) VALUES (%d, %d, ''b'')',
          [k, k mod 97]));
      Ta.CommitBatch;
    except
      Ta.AbortBatch;
      raise;
    end;
    A.Engine.Checkpoint(True);
    CheckStore('seq r0', A.Engine.Store);

    { IKINCI OTURUM: ayni dosya, ayri onbellek. }
    { Somut sinif gerekli (B.Engine): VdbOpenWithBusyTimeout IVdbBackend
      dondurur; ayni dosyayi ayni parametrelerle acan somut kurucu. }
    B := TVdbBackendV3.Create(GDb, False, 512, 5000);
    Tb := TVTableDb.CreateBackend(B);
    Tb.Open(GDir);
    Sb := TVSql.Create(Tb);
    try
      for R := 1 to 10 do
      begin
        { A: yeni satirlar (tahsis). }
        Ta.BeginBatch;
        try
          for k := 1 to INSERT_PER_ROUND do
          begin
            id := 1000000 + R * 1000 + k;
            Sa.Exec(Format('INSERT INTO t (id, v, s) VALUES (%d, %d, ''a'')',
              [id, R]));
          end;
          Ta.CommitBatch;
        except
          Ta.AbortBatch;
          raise;
        end;
        Inc(expected, INSERT_PER_ROUND);

        { B: A'nin onceki tur satirlarini ve taban satirlarini siler
          (serbest birakma). }
        Tb.BeginBatch;
        delOk := 0;
        try
          for k := 1 to DELETE_PER_ROUND do
          begin
            if R > 1 then
              delId := 1000000 + (R - 1) * 1000 + k
            else
              delId := 1 + k;
            if Sb.Exec(Format('DELETE FROM t WHERE id = %d', [delId])).Affected > 0 then
            begin
              Inc(delOk);
              SetLength(GDeleted, Length(GDeleted) + 1);
              GDeleted[High(GDeleted)] := delId;
            end;
          end;
          Tb.CommitBatch;
        except
          Tb.AbortBatch;
          raise;
        end;
        Dec(expected, delOk);

        { Capraz checkpoint / WAL budama deseni. }
        if (R mod 2) = 0 then
          B.Engine.Checkpoint(True);
        if (R mod 3) = 0 then
          A.Engine.Checkpoint(True);

        { Trunk devri: genis bir kume serbest birakilir, sonra yeniden
          doldurulur (trunk sayfalari olusur ve devreder). }
        if (R = 4) or (R = 8) then
        begin
          Tb.BeginBatch;
          delOk := 0;
          try
            for k := 1 to 120 do
            begin
              delId := 200 + k;
              if Sb.Exec(Format('DELETE FROM t WHERE id = %d', [delId])).Affected > 0 then
              begin
                Inc(delOk);
                SetLength(GDeleted, Length(GDeleted) + 1);
                GDeleted[High(GDeleted)] := delId;
              end;
            end;
            Tb.CommitBatch;
          except
            Tb.AbortBatch;
            raise;
          end;
          Dec(expected, delOk);
          { Ayni tur hemen yeniden tahsis: trunk'tan sayfa cekilir. }
          Ta.BeginBatch;
          try
            for k := 1 to 100 do
            begin
              id := 2000000 + R * 1000 + k;
              Sa.Exec(Format('INSERT INTO t (id, v, s) VALUES (%d, %d, ''r'')',
                [id, R]));
            end;
            Ta.CommitBatch;
          except
            Ta.AbortBatch;
            raise;
          end;
          Inc(expected, 100);
        end;

        { BAYAT CERCEVE SENARYOSU (R=6, R=10): B silip checkpoint ettikten
          sonra A HEMEN yazar. A'nin onbellegi bayatsa B'nin silmesini ezer
          (silinen kayit geri gelir) ya da sayfa sayaci geri gider. }
        if (R = 6) or (R = 10) then
        begin
          Ta.BeginBatch;
          try
            for k := 1 to 20 do
            begin
              id := 3000000 + R * 1000 + k;
              Sa.Exec(Format('INSERT INTO t (id, v, s) VALUES (%d, %d, ''s'')',
                [id, R]));
            end;
            Ta.CommitBatch;
          except
            Ta.AbortBatch;
            raise;
          end;
          Inc(expected, 20);
          B.Engine.Checkpoint(True);
        end;

        CheckStore('seq r' + IntToStr(R), A.Engine.Store);
        CheckFullVerify('seq r' + IntToStr(R), GDb);
        CheckCount('seq r' + IntToStr(R), GDb, expected);
      end;

      { Kapanis: TUM kapilar + silinen kimliklerin tam kontrolu. }
      A.Engine.Checkpoint(True);
      CheckFullVerify('seq final', GDb);
      CheckCount('seq final', GDb, expected);
      CheckDeletedGone('seq final', GDb);
      WriteLn('BILGI seq beklenen_satir=', expected, ' silinen_kontrol=',
        Length(GDeleted));
    finally
      FreeAndNil(Sb);
      FreeAndNil(Tb);
      B := nil;
    end;
  finally
    FreeAndNil(Sa);
    FreeAndNil(Ta);
    A := nil;
  end;
end;

{ ------------------------------------------------------------------ thr }

{ Iyimser yazma cakismasi / gecici kilit: islem GERI ALINDI, veri
  kaybolmadi. Istemcinin ayni deyimi yeniden denemesi dogru davranistir
  (SQLITE_BUSY gibi). Bu bir hata degil, TEKRAR'dir; yalnizca sinir asilirsa
  kapida hata sayilir. Freelist/WAL/CRC/okuma hatalari ASLA bu kumeye
  girmez: burada yalnizca bilinen gecici imzalar eslesir. }
function IsTransient(const AMsg: string): Boolean;
begin
  Result := (Pos('yazma cakismasi', AMsg) > 0) or
    (Pos('mesgul', AMsg) > 0) or (Pos('busy', AMsg) > 0) or
    (Pos('onbellek tazelenemez', AMsg) > 0);
end;

{ Deyimi gecici hatalarda yeniden dener. Basarida True ve etkilenen satir
  sayisi; kalici hatada False (mesaj yazilir). }
function ExecRetry(S: TVSql; const ASql: string; out AAff: Integer;
  out ARetries: Integer): Boolean;
var
  attempt: Integer;
begin
  Result := False;
  AAff := 0;
  ARetries := 0;
  for attempt := 1 to 400 do
  begin
    try
      AAff := S.Exec(ASql).Affected;
      Result := True;
      Exit;
    except
      on E: Exception do
      begin
        if not IsTransient(E.Message) then
        begin
          GLock.Enter;
          try
            WriteLn('GERCEK_HATA ', E.ClassName, ': ', E.Message,
              ' tekrar=', ARetries, ' sql=', ASql);
          finally
            GLock.Leave;
          end;
          Exit;
        end;
        Inc(ARetries);
        GLock.Enter;
        try
          WriteLn('GECICI_HATA ', E.ClassName, ': ', E.Message, ' sql=', ASql);
        finally
          GLock.Leave;
        end;
        Sleep(1);
      end;
    end;
  end;
  GLock.Enter;
  try
    WriteLn('RETRY_TUKENDI ', ASql);
  finally
    GLock.Leave;
  end;
end;

type
  TWriterThread = class(TThread)
  private
    FDb: string;
    FSeed: Integer;
    FIns, FDel, FErr, FRet: Integer;
  protected
    procedure Execute; override;
  public
    constructor Create(const ADb: string; ASeed: Integer);
    property Ins: Integer read FIns;
    property Del: Integer read FDel;
    property Err: Integer read FErr;
    property Ret: Integer read FRet;
  end;

constructor TWriterThread.Create(const ADb: string; ASeed: Integer);
begin
  inherited Create(True);
  FreeOnTerminate := False;
  FDb := ADb;
  FSeed := ASeed;
  FIns := 0;
  FDel := 0;
  FErr := 0;
  FRet := 0;
end;

procedure TWriterThread.Execute;
var
  B: IVdbBackend;
  Tb: TVTableDb;
  S: TVSql;
  n: Int64;
  id, delId: Int64;
  delAff: Integer;
  ret: Integer;
begin
  B := nil;
  Tb := nil;
  S := nil;
  try
    try
      VdbOpenWithBusyTimeout(FDb, B, 5000, False, 512);
      Tb := TVTableDb.CreateBackend(B);
      Tb.Open(ExtractFileDir(FDb));
      S := TVSql.Create(Tb);
      n := 0;
      while not Terminated do
      begin
        Inc(n);
        id := 10000000 + Int64(FSeed) * 100000000 + n;
        if not ExecRetry(S, Format('INSERT INTO t (id, v, s) VALUES (%d, %d, ''t'')',
          [id, FSeed]), delAff, ret) then
        begin
          Inc(FErr);
          Break;
        end;
        Inc(FRet, ret);
        Inc(FIns);
        { Kendi eski satirini sil (serbest birakma yolu). }
        delId := id - 50;
        if delId > 10000000 + Int64(FSeed) * 100000000 then
        begin
          if not ExecRetry(S, Format('DELETE FROM t WHERE id = %d', [delId]),
            delAff, ret) then
          begin
            Inc(FErr);
            Break;
          end;
          Inc(FRet, ret);
          if delAff > 0 then
            Inc(FDel);
        end;
      end;
    except
      on E: Exception do
      begin
        Inc(FErr);
        GLock.Enter;
        try
          WriteLn('THR_HATA ', E.ClassName, ': ', E.Message);
        finally
          GLock.Leave;
        end;
      end;
    end;
  finally
    FreeAndNil(S);
    FreeAndNil(Tb);
    B := nil;
  end;
end;

procedure RunThr(ASeconds: Integer);
var
  T0: Int64;
  B: TVdbBackendV3;
  Tb: TVTableDb;
  S: TVSql;
  k: Integer;
  th1, th2: TWriterThread;
  expected: Int64;
  cps: Integer;
begin
  GLastPages := 0;
  B := TVdbBackendV3.Create(GDb);
  Tb := TVTableDb.CreateBackend(B);
  Tb.Open(GDir);
  S := TVSql.Create(Tb);
  try
    S.Exec('CREATE TABLE t (id INTEGER PRIMARY KEY, v INTEGER, s TEXT)');
    Tb.BeginBatch;
    try
      for k := 1 to BASE_ROWS do
        S.Exec(Format('INSERT INTO t (id, v, s) VALUES (%d, %d, ''b'')',
          [k, k mod 97]));
      Tb.CommitBatch;
    except
      Tb.AbortBatch;
      raise;
    end;
    B.Engine.Checkpoint(True);

    th1 := TWriterThread.Create(GDb, 1);
    th2 := TWriterThread.Create(GDb, 2);
    th1.Start;
    th2.Start;
    cps := 0;
    T0 := GetTickCount64;
    try
      while (GetTickCount64 - T0) < Int64(ASeconds) * 1000 do
      begin
        Sleep(250);
        try
          B.Engine.Checkpoint(True);
          Inc(cps);
        except
          on E: Exception do
            WriteLn('THR_CP_HATA ', E.Message);
        end;
      end;
    finally
      th1.Terminate;
      th2.Terminate;
      th1.WaitFor;
      th2.WaitFor;
    end;
    WriteLn('BILGI thr t1 ins=', th1.Ins, ' del=', th1.Del, ' hata=', th1.Err,
      ' tekrar=', th1.Ret,
      ' t2 ins=', th2.Ins, ' del=', th2.Del, ' hata=', th2.Err,
      ' tekrar=', th2.Ret,
      ' checkpoint=', cps);
    expected := BASE_ROWS + Int64(th1.Ins - th1.Del) + Int64(th2.Ins - th2.Del);

    B.Engine.Checkpoint(True);
    CheckStore('thr', B.Engine.Store);
    CheckFullVerify('thr', GDb);
    CheckCount('thr', GDb, expected);
    Chk('thr thread_hatasi', (th1.Err = 0) and (th2.Err = 0),
      Format('t1=%d t2=%d', [th1.Err, th2.Err]));
    FreeAndNil(th1);
    FreeAndNil(th2);
  finally
    FreeAndNil(S);
    FreeAndNil(Tb);
    B := nil;
  end;
end;

{ ----------------------------------------------------------------- proc }

function StartChild(const AArgs: array of string): TProcess;
var
  i: Integer;
begin
  Result := TProcess.Create(nil);
  Result.Executable := GExe;
  for i := Low(AArgs) to High(AArgs) do
    Result.Parameters.Add(AArgs[i]);
  Result.Options := [poUsePipes, poStderrToOutput];
  Result.Execute;
end;

function ReadPipe(P: TProcess): string;
var
  buf: array[0..4095] of AnsiChar;
  n: LongInt;
begin
  Result := '';
  repeat
    n := P.Output.Read(buf, SizeOf(buf));
    if n > 0 then
      Result := Result + Copy(buf, 1, n);
  until n <= 0;
end;

function ParseNum(const AText, AKey: string): Integer;
var
  p, q: Integer;
  s: string;
begin
  Result := 0;
  p := Pos(AKey + '=', AText);
  if p = 0 then Exit;
  s := Copy(AText, p + Length(AKey) + 1, MaxInt);
  q := Pos(' ', s);
  if q > 0 then s := Copy(s, 1, q - 1);
  Result := StrToIntDef(Trim(s), 0);
end;

procedure RunWorker(const ADb, ADir: string; ASeed, AMs: Integer);
var
  B: IVdbBackend;
  Tb: TVTableDb;
  S: TVSql;
  n, id, delId: Int64;
  delAff: Integer;
  ret, retTotal: Integer;
  ins, del, err: Integer;
  t0: Int64;
begin
  ins := 0;
  del := 0;
  err := 0;
  retTotal := 0;
  B := nil;
  Tb := nil;
  S := nil;
  try
    VdbOpenWithBusyTimeout(ADb, B, 5000, False, 512);
    Tb := TVTableDb.CreateBackend(B);
    Tb.Open(ADir);
    S := TVSql.Create(Tb);
    n := 0;
    t0 := GetTickCount64;
    while (GetTickCount64 - t0) < Int64(AMs) do
    begin
      Inc(n);
      id := 10000000 + Int64(ASeed) * 100000000 + n;
      if not ExecRetry(S, Format('INSERT INTO t (id, v, s) VALUES (%d, %d, ''p'')',
        [id, ASeed]), delAff, ret) then
      begin
        Inc(err);
        Break;
      end;
      Inc(retTotal, ret);
      Inc(ins);
      delId := id - 40;
      if delId > 10000000 + Int64(ASeed) * 100000000 then
      begin
        if not ExecRetry(S, Format('DELETE FROM t WHERE id = %d', [delId]),
          delAff, ret) then
        begin
          Inc(err);
          Break;
        end;
        Inc(retTotal, ret);
        if delAff > 0 then
          Inc(del);
      end;
    end;
    WriteLn('WK seed=', ASeed, ' ins=', ins, ' del=', del, ' hata=', err,
      ' tekrar=', retTotal);
  finally
    FreeAndNil(S);
    FreeAndNil(Tb);
    B := nil;
  end;
end;

procedure RunProc(ASeconds: Integer);
var
  B: TVdbBackendV3;
  Tb: TVTableDb;
  S: TVSql;
  k: Integer;
  p1, p2: TProcess;
  o1, o2: string;
  expected: Int64;
  t0: Int64;
  e1, e2: Integer;
begin
  GLastPages := 0;
  B := TVdbBackendV3.Create(GDb);
  Tb := TVTableDb.CreateBackend(B);
  Tb.Open(GDir);
  S := TVSql.Create(Tb);
  try
    S.Exec('CREATE TABLE t (id INTEGER PRIMARY KEY, v INTEGER, s TEXT)');
    Tb.BeginBatch;
    try
      for k := 1 to BASE_ROWS do
        S.Exec(Format('INSERT INTO t (id, v, s) VALUES (%d, %d, ''b'')',
          [k, k mod 97]));
      Tb.CommitBatch;
    except
      Tb.AbortBatch;
      raise;
    end;
    B.Engine.Checkpoint(True);

    p1 := StartChild(['worker', GDb, GDir, '1', IntToStr(ASeconds * 1000)]);
    p2 := StartChild(['worker', GDb, GDir, '2', IntToStr(ASeconds * 1000)]);
    t0 := GetTickCount64;
    try
      while (GetTickCount64 - t0) < Int64(ASeconds) * 1000 - 200 do
      begin
        Sleep(300);
        try
          B.Engine.Checkpoint(True);
        except
          on E: Exception do
            WriteLn('PROC_CP_HATA ', E.Message);
        end;
      end;
    finally
      o1 := ReadPipe(p1);
      o2 := ReadPipe(p2);
      p1.WaitOnExit;
      p2.WaitOnExit;
      e1 := p1.ExitStatus;
      e2 := p2.ExitStatus;
      p1.Free;
      p2.Free;
    end;
    WriteLn('BILGI proc cikis1=', e1, ' cikis2=', e2);
    WriteLn(o1);
    WriteLn(o2);
    expected := BASE_ROWS + Int64(ParseNum(o1, 'ins') - ParseNum(o1, 'del'))
      + Int64(ParseNum(o2, 'ins') - ParseNum(o2, 'del'));

    B.Engine.Checkpoint(True);
    CheckStore('proc', B.Engine.Store);
    CheckFullVerify('proc', GDb);
    CheckCount('proc', GDb, expected);
    Chk('proc cocuk_cikis', (e1 = 0) and (e2 = 0),
      Format('cikis1=%d cikis2=%d', [e1, e2]));
    Chk('proc cocuk_hatasi',
      (ParseNum(o1, 'hata') = 0) and (ParseNum(o2, 'hata') = 0),
      Format('hata1=%d hata2=%d', [ParseNum(o1, 'hata'), ParseNum(o2, 'hata')]));
  finally
    FreeAndNil(S);
    FreeAndNil(Tb);
    B := nil;
  end;
end;

var
  mode: string;
begin
  GLock := TCriticalSection.Create;
  try
    GExe := ParamStr(0);
    mode := 'seq';
    if ParamCount >= 1 then mode := LowerCase(ParamStr(1));

    if mode = 'worker' then
    begin
      GDb := ParamStr(2);
      GDir := IncludeTrailingPathDelimiter(ParamStr(3));
      RunWorker(GDb, GDir, StrToIntDef(ParamStr(4), 1),
        StrToIntDef(ParamStr(5), 2000));
      Halt(0);
    end;

    if ParamCount >= 2 then
      GDir := IncludeTrailingPathDelimiter(ParamStr(2))
    else
      GDir := IncludeTrailingPathDelimiter('build/mw_tmp');
    WipeDir(GDir);
    SetLength(GDeleted, 0);
    GDb := GDir + 'veritabani.odb';

    WriteLn('BILGI mod=', mode, ' db=', GDb);
    if mode = 'thr' then
      RunThr(8)
    else if mode = 'proc' then
      RunProc(6)
    else
      RunSeq;

    WriteLn('SONUC freelist_multiwriter mod=', mode,
      ' PASS=', GPass, ' FAIL=', GFail);
    Flush(Output);
    if GFail > 0 then
      Halt(1)
    else
      Halt(0);
  finally
    GLock.Free;
  end;
end.
