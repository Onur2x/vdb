program edm;
{ SKILL21 §1: EVENT DELIVERY GUARANTEE (POLL / ACK EVENTS) test kapisi.
  Sozlesme:
    - POLL bir "acik teslimat" (DeliveryId + lease) acar; imlec ILERLEMEZ.
    - Ayni abonelikte lease dolmadan yapilan POLL ayni DeliveryId'yi verir.
    - ACK EVENTS <ad> DELIVERY <id> imleci ilerletir; tekrar ACK idempotenttir.
    - Yanlis kimlik / baska aboneligin kimligi reddedilir.
    - Lease dolunca ayni aralik YENI kimlikle yeniden teslim edilir.
    - Surec olumu esdegeri: yeni depo ornegi acik teslimati diskten kurtarir.
    - Eski 6 alanli abonelik dosyasi okunur (pend alanlari 0).
    - Sifreli depoda ayni akis calisir.
    - SQL yuzeyi: POLL 6 kolon, SHOW SUBSCRIPTIONS 8 kolon, ACK Affected. }
{$mode delphi}{$H+}
uses
  {$IFDEF UNIX}cthreads,{$ENDIF}
  SysUtils, Classes,
  VDbEvents, VDbCore, VDbTable, VDbSql, VDbBackendV3;

var
  GPass, GFail: Integer;

procedure Chk(const AName: string; AOk: Boolean; const ADetail: string = '');
begin
  if AOk then
  begin
    Inc(GPass);
    Writeln('ok   ', AName);
  end
  else
  begin
    Inc(GFail);
    Writeln('FAIL ', AName, '  [', ADetail, ']');
  end;
end;

function Fmt(const A, B: Int64): string;
begin
  Result := IntToStr(A) + ' / ' + IntToStr(B);
end;

{ SKILL21 §2: 32 baytlik test anahtari (sifreli depo). }
function Key32: TBytes;
var
  i: Integer;
begin
  SetLength(Result, 32);
  for i := 0 to 31 do
    Result[i] := Byte(17 + i * 7);
end;

{ SKILL21 §2: alt dizinleri de silen temizlik. PrepDir'in tek seviyeli
  hali `vdb_events.gen` dizinini BIRAKIR; generation testleri icin gerekli. }
procedure RmTree(const ADir: string);
var
  sr: TSearchRec;
  r: Integer;
  p: string;
begin
  if not DirectoryExists(ADir) then Exit;
  p := IncludeTrailingPathDelimiter(ADir);
  r := FindFirst(p + '*', faAnyFile, sr);
  while r = 0 do
  begin
    try
      if (sr.Name <> '.') and (sr.Name <> '..') then
      begin
        if (sr.Attr and faDirectory) <> 0 then
          RmTree(p + sr.Name)
        else
        begin
          FileSetAttr(p + sr.Name, 0);
          SysUtils.DeleteFile(p + sr.Name);
        end;
      end;
    finally
      r := FindNext(sr);
    end;
  end;
  FindClose(sr);
  RemoveDir(ADir);
end;

procedure PrepDir(const ADir: string);
var
  sr: TSearchRec;
  r: Integer;
  p: string;
begin
  if DirectoryExists(ADir) then
  begin
    p := IncludeTrailingPathDelimiter(ADir);
    r := FindFirst(p + '*', faAnyFile, sr);
    while r = 0 do
    begin
      try
        if (sr.Name <> '.') and (sr.Name <> '..') then
        begin
          FileSetAttr(p + sr.Name, faAnyFile and not faReadOnly);
          SysUtils.DeleteFile(p + sr.Name);
        end;
      finally
        r := FindNext(sr);
      end;
    end;
    FindClose(sr);
  end;
  { Generation dizini alt dizindir: dosya dongusu onu silmez. }
  RmTree(IncludeTrailingPathDelimiter(ADir) + VDB_EV_GEN_DIR);
  ForceDirectories(ADir);
end;

function ReadFileRaw(const APath: string): RawByteString;
var
  fs: TFileStream;
begin
  Result := '';
  if not FileExists(APath) then Exit;
  fs := TFileStream.Create(APath, fmOpenRead or fmShareDenyNone);
  try
    SetLength(Result, fs.Size);
    if fs.Size > 0 then fs.ReadBuffer(Result[1], fs.Size);
  finally
    fs.Free;
  end;
end;

procedure WriteFileRaw(const APath, AData: RawByteString);
var
  fs: TFileStream;
begin
  fs := TFileStream.Create(APath, fmCreate);
  try
    if Length(AData) > 0 then fs.WriteBuffer(AData[1], Length(AData));
  finally
    fs.Free;
  end;
end;

{ SKILL21 §2: dizin agacinda metni iceren DOSYA yolunu arar (CANARY). }
function ScanTree(const ADir, ANeedle: string): string;
var
  sr: TSearchRec;
  r: Integer;
  p, f: string;
begin
  Result := '';
  if not DirectoryExists(ADir) then Exit;
  p := IncludeTrailingPathDelimiter(ADir);
  r := FindFirst(p + '*', faAnyFile, sr);
  while r = 0 do
  begin
    try
      if (sr.Name <> '.') and (sr.Name <> '..') then
      begin
        if (sr.Attr and faDirectory) <> 0 then
        begin
          Result := ScanTree(p + sr.Name, ANeedle);
          if Result <> '' then Exit;
        end
        else if FileExists(p + sr.Name) then
        begin
          f := ReadFileRaw(p + sr.Name);
          if Pos(ANeedle, f) > 0 then
          begin
            Result := p + sr.Name;
            Exit;
          end;
        end;
      end;
    finally
      r := FindNext(sr);
    end;
  end;
  FindClose(sr);
end;

{ SKILL21 §2: generation kokunde kac adet g-* dizini var? }
function CountGenDirs(const AGenRoot: string): Integer;
var
  sr: TSearchRec;
  r: Integer;
begin
  Result := 0;
  if not DirectoryExists(AGenRoot) then Exit;
  r := FindFirst(IncludeTrailingPathDelimiter(AGenRoot) + 'g-*',
    faDirectory, sr);
  while r = 0 do
  begin
    try
      if (sr.Name <> '.') and (sr.Name <> '..') and
         ((sr.Attr and faDirectory) <> 0) then
        Inc(Result);
    finally
      r := FindNext(sr);
    end;
  end;
  FindClose(sr);
end;

function NewStore(const ADir: string; const AKey: TBytes = nil): TVdbEventStore;
begin
  Result := TVdbEventStore.Create(IncludeTrailingPathDelimiter(ADir) +
    VDB_EVENTS_FILE, IncludeTrailingPathDelimiter(ADir) + VDB_SUBS_FILE, AKey);
end;

function Pub(st: TVdbEventStore; const ACh, APay: string; ANow: Int64;
  out ASeq: Int64): Boolean;
var
  e: string;
begin
  Result := st.Publish(ACh, APay, ANow, ASeq, e);
end;

function PollEv(st: TVdbEventStore; const ASub: string; ALimit: Integer;
  ANow: Int64; out evs: TVdbEventArray; out cur, did, lease: Int64): Boolean;
var
  e: string;
begin
  Result := st.Poll(ASub, ALimit, ANow, evs, cur, did, lease, e);
  if not Result then Writeln('     poll hata: ', e);
end;

function DoAck(st: TVdbEventStore; const ASub: string; AId: Int64;
  ANow: Int64; out OK: Boolean): Boolean;
var
  e: string;
begin
  Result := st.Ack(ASub, AId, ANow, OK, e);
  if not Result then Writeln('     ack hata: ', e);
end;

function DoSub(st: TVdbEventStore; const AName, ACh: string;
  ANow: Int64): Boolean;
var
  e: string;
begin
  Result := st.Subscribe(AName, ACh, ANow, e);
  if not Result then Writeln('     subscribe hata: ', e);
end;

{ ---------------------------------------------------------------- D1..D4 }
procedure CaseBasic(const ADir: string);
var
  st: TVdbEventStore;
  evs: TVdbEventArray;
  cur, did, lease, did2, cur2, lease2, seq: Int64;
  ok: Boolean;
  sub: TVdbSubscription;
begin
  PrepDir(ADir);
  st := NewStore(ADir);
  try
    Pub(st, 'orders', 'p1', 1000, seq);
    Pub(st, 'orders', 'p2', 1000, seq);
    Chk('D1 abonelik kurulur', DoSub(st, 's1', 'orders', 1000),
      st.LastError);
    { Subscribe'dan sonra yayinlanan olaylar }
    Pub(st, 'orders', 'a', 1001, seq);
    Pub(st, 'orders', 'b', 1002, seq);

    Chk('D1 POLL basarili', PollEv(st, 's1', 100, 1010, evs, cur, did, lease));
    Chk('D1 POLL 2 olay', (Length(evs) = 2), IntToStr(Length(evs)));
    Chk('D1 POLL teslimat kimligi verir', did > 0, IntToStr(did));
    Chk('D1 POLL lease acik', lease = 1010 + VDB_EV_DELIVERY_LEASE_SEC,
      Fmt(lease, 1010 + VDB_EV_DELIVERY_LEASE_SEC));
    sub := st.GetSubscription(0);
    Chk('D1 ACK yok: imlec ILERLEMEDI', sub.Cursor = 2, IntToStr(sub.Cursor));
    Chk('D1 ACK yok: delivered 0', sub.Delivered = 0, IntToStr(sub.Delivered));
    Chk('D1 acik teslimat diskte', sub.PendId = did, Fmt(sub.PendId, did));
    Chk('D1 teslimat araligi', (sub.PendFrom = 3) and (sub.PendUpTo = 4),
      Fmt(sub.PendFrom, sub.PendUpTo));

    { D2: retry ayni kimlik, diske yazim yok (DSeq degismez) }
    Chk('D2 retry POLL basarili',
      PollEv(st, 's1', 100, 1020, evs, cur2, did2, lease2));
    Chk('D2 retry ayni DeliveryId', did2 = did, Fmt(did2, did));
    Chk('D2 retry ayni olaylar', (Length(evs) = 2) and (evs[0].Payload = 'a'),
      IntToStr(Length(evs)));
    Chk('D2 retry DSeq artmadi', st.GetSubscription(0).DSeq = 1,
      IntToStr(st.GetSubscription(0).DSeq));

    { D3: ACK imleci ilerletir; sonraki POLL bos }
    Chk('D3 ACK basarili', DoAck(st, 's1', did, 1030, ok));
    Chk('D3 ACK uygulandi', ok);
    sub := st.GetSubscription(0);
    Chk('D3 ACK sonrasi imlec', sub.Cursor = 4, IntToStr(sub.Cursor));
    Chk('D3 ACK sonrasi delivered 2', sub.Delivered = 2,
      IntToStr(sub.Delivered));
    Chk('D3 ACK sonrasi acik teslimat kapandi',
      (sub.PendId = 0) and (sub.PendExpires = 0), Fmt(sub.PendId, sub.PendExpires));
    Chk('D3 ACK sonrasi POLL bos',
      PollEv(st, 's1', 100, 1031, evs, cur2, did2, lease2) and
      (Length(evs) = 0) and (did2 = 0), IntToStr(Length(evs)));

    { D4: ayni ACK idempotent }
    Chk('D4 tekrar ACK hatasiz', DoAck(st, 's1', did, 1032, ok));
    Chk('D4 tekrar ACK uygulanmadi (idempotent)', not ok);
    Chk('D4 tekrar ACK imleci bozmadi', st.GetSubscription(0).Cursor = 4,
      IntToStr(st.GetSubscription(0).Cursor));
  finally
    st.Free;
  end;
end;

{ ---------------------------------------------------------------- D5..D6 }
procedure CaseReject(const ADir: string);
var
  st: TVdbEventStore;
  evs: TVdbEventArray;
  cur, did, lease, seq, id1: Int64;
  ok: Boolean;
begin
  PrepDir(ADir);
  st := NewStore(ADir);
  try
    DoSub(st, 's1', 'orders', 1000);
    DoSub(st, 's2', 'other', 1000);
    Pub(st, 'orders', 'x', 1001, seq);
    Chk('D5 POLL s1', PollEv(st, 's1', 100, 1010, evs, cur, id1, lease));
    Chk('D5 rastgele kimlik reddedilir', not DoAck(st, 's1', id1 + 100, 1011, ok));
    Chk('D5 red sonrasi acik teslimat korunur',
      st.GetSubscription(0).PendId = id1,
      Fmt(st.GetSubscription(0).PendId, id1));
    Chk('D5 sifir kimlik reddedilir', not DoAck(st, 's1', 0, 1012, ok));
    { s2'nin acik teslimati yok: s1'in kimligi orada da reddedilir }
    Chk('D6 baska abonelikte ayni kimlik reddedilir',
      not DoAck(st, 's2', id1, 1013, ok));
    Chk('D6 s1 hala onaylanabilir', DoAck(st, 's1', id1, 1014, ok) and ok);
  finally
    st.Free;
  end;
end;

{ ---------------------------------------------------------------- D7 lease }
procedure CaseLease(const ADir: string);
var
  st: TVdbEventStore;
  evs: TVdbEventArray;
  cur, did, lease, did2, lease2, seq: Int64;
begin
  PrepDir(ADir);
  st := NewStore(ADir);
  try
    DoSub(st, 's1', 'orders', 1000);
    Pub(st, 'orders', 'x', 1001, seq);
    Chk('D7 ilk teslimat', PollEv(st, 's1', 100, 2000, evs, cur, did, lease));
    Chk('D7 lease sinirinda ayni kimlik',
      PollEv(st, 's1', 100, lease, evs, cur, did2, lease2) and (did2 = did),
      Fmt(did2, did));
    Chk('D7 lease dolunca yeni kimlik',
      PollEv(st, 's1', 100, lease + 1, evs, cur, did2, lease2) and
      (did2 = did + 1), Fmt(did2, did));
    Chk('D7 yeni lease ileride', lease2 > lease, Fmt(lease2, lease));
    Chk('D7 aralik ayni', st.GetSubscription(0).PendUpTo = 1,
      IntToStr(st.GetSubscription(0).PendUpTo));
  finally
    st.Free;
  end;
end;

{ ------------------------------------------------- D8..D10 surec olumu / iki ornek }
procedure CaseRestart(const ADir: string);
var
  a, b: TVdbEventStore;
  evs: TVdbEventArray;
  cur, did, lease, did2, lease2, seq, ida: Int64;
  ok: Boolean;
begin
  PrepDir(ADir);
  a := NewStore(ADir);
  try
    DoSub(a, 's1', 'orders', 1000);
    Pub(a, 'orders', 'x', 1001, seq);
    Chk('D8 ilk ornek POLL', PollEv(a, 's1', 100, 2000, evs, cur, did, lease));
    ida := did;
  finally
    a.Free;
  end;

  { Surec olumu esdegeri: bellek sifirlandi, dosya kaldi. }
  b := NewStore(ADir);
  try
    Chk('D8 yeni ornek acik teslimati kurtarir',
      PollEv(b, 's1', 100, 2010, evs, cur, did2, lease2) and (did2 = ida) and
      (Length(evs) = 1), Fmt(did2, ida));
    Chk('D8 yeni ornek imleci ilerletmedi',
      b.GetSubscription(0).Cursor = 0, IntToStr(b.GetSubscription(0).Cursor));
  finally
    b.Free;
  end;

  { D9: iki ornek ayni abonelikte POLL -> ayni kimlik }
  PrepDir(ADir);
  a := NewStore(ADir);
  b := NewStore(ADir);
  try
    DoSub(a, 's1', 'orders', 1000);
    Pub(a, 'orders', 'x', 1001, seq);
    Chk('D9 a POLL', PollEv(a, 's1', 100, 3000, evs, cur, did, lease));
    Chk('D9 b ayni kimligi gorur',
      PollEv(b, 's1', 100, 3001, evs, cur, did2, lease2) and (did2 = did),
      Fmt(did2, did));
    Chk('D9 cift teslimat yok (2 olay degil)', Length(evs) = 1,
      IntToStr(Length(evs)));
    { D10: sirayla ACK -> biri uygular, digeri idempotent }
    Chk('D10 b ACK uygular', DoAck(b, 's1', did, 3002, ok) and ok);
    Chk('D10 a ACK idempotent', DoAck(a, 's1', did, 3003, ok) and not ok);
    Chk('D10 imlec tek ilerledi', b.GetSubscription(0).Cursor = 1,
      IntToStr(b.GetSubscription(0).Cursor));
  finally
    b.Free;
    a.Free;
  end;
end;

{ ------------------------------------------------------------- D11 sifreli }
procedure CaseEncrypted(const ADir: string);
var
  key: TBytes;
  st: TVdbEventStore;
  evs: TVdbEventArray;
  cur, did, lease, seq: Int64;
  ok: Boolean;
  i: Integer;
begin
  PrepDir(ADir);
  SetLength(key, 32);
  for i := 0 to 31 do key[i] := Byte(17 + i * 7);
  st := NewStore(ADir, key);
  try
    DoSub(st, 's1', 'orders', 1000);
    Pub(st, 'orders', 'secret', 1001, seq);
    Chk('D11 sifreli POLL', PollEv(st, 's1', 100, 2000, evs, cur, did, lease) and
      (did > 0) and (evs[0].Payload = 'secret'), IntToStr(Length(evs)));
    Chk('D11 sifreli imlec ACK oncesi sabit',
      st.GetSubscription(0).Cursor = 0, IntToStr(st.GetSubscription(0).Cursor));
    Chk('D11 sifreli ACK', DoAck(st, 's1', did, 2001, ok) and ok);
    Chk('D11 sifreli ACK sonrasi imlec',
      st.GetSubscription(0).Cursor = 1, IntToStr(st.GetSubscription(0).Cursor));
  finally
    st.Free;
  end;
end;

{ ------------------------------------------- D12 eski 6 alanli dosya uyumu }
procedure CaseLegacySubs(const ADir: string);
var
  st: TVdbEventStore;
  sl: TStringList;
  seq: Int64;
  sub: TVdbSubscription;
begin
  PrepDir(ADir);
  st := NewStore(ADir);
  try
    Pub(st, 'orders', 'x', 1000, seq);
    st.Free;
    st := nil;
    { Eski surumun yazdigi bicim: 6 alan. }
    sl := TStringList.Create;
    try
      sl.Add(VDB_SUBS_MAGIC);
      sl.Add('s1' + #9 + 'orders' + #9 + '1' + #9 + '1000' + #9 + '0' + #9 + '0');
      sl.SaveToFile(IncludeTrailingPathDelimiter(ADir) + VDB_SUBS_FILE);
    finally
      sl.Free;
    end;
    st := NewStore(ADir);
    Chk('D12 eski abonelik dosyasi yuklenir', st.Load);
    if st.SubscriptionCount = 1 then
    begin
      sub := st.GetSubscription(0);
      Chk('D12 eski imlec korunur', sub.Cursor = 1, IntToStr(sub.Cursor));
      Chk('D12 eski satirda acik teslimat yok',
        (sub.PendId = 0) and (sub.DSeq = 0), Fmt(sub.PendId, sub.DSeq));
    end
    else
      Chk('D12 eski abonelik dosyasi yuklenir (abone var)', False,
        IntToStr(st.SubscriptionCount));
  finally
    st.Free;
  end;
end;

{ --------------------------------------------------------- D13 SQL yuzeyi }
procedure CaseSql(const ADir: string);
var
  be: TVdbBackendV3;
  tb: TVTableDb;
  sq: TVSql;
  r: TSqlResult;
  did: string;
begin
  PrepDir(ADir);
  be := TVdbBackendV3.Create(IncludeTrailingPathDelimiter(ADir) + 'ev.odb');
  tb := nil;
  sq := nil;
  try
    tb := TVTableDb.CreateBackend(be);
    tb.Open(ADir);
    sq := TVSql.Create(tb);
    sq.Exec('SUBSCRIBE s1 TO orders');
    sq.Exec('PUBLISH orders, ''x''');
    r := sq.Exec('POLL EVENTS FROM s1');
    Chk('D13 SQL POLL 6 kolon', Length(r.Fields) = 6,
      IntToStr(Length(r.Fields)));
    Chk('D13 SQL POLL teslimat kimligi',
      (Length(r.Rows) = 1) and (StrToInt64Def(Trim(r.Rows[0][4]), 0) > 0),
      IntToStr(Length(r.Rows)));
    if Length(r.Rows) = 1 then
      did := Trim(r.Rows[0][4])
    else
      did := '1';
    Chk('D13 SQL ACK Affected=1',
      sq.Exec('ACK EVENTS s1 DELIVERY ' + did).Affected = 1, did);
    Chk('D13 SQL ACK sonrasi POLL bos',
      Length(sq.Exec('POLL EVENTS FROM s1').Rows) = 0);
    Chk('D13 SQL tekrar ACK Affected=0',
      sq.Exec('ACK EVENTS s1 DELIVERY ' + did).Affected = 0, did);
    r := sq.Exec('SHOW SUBSCRIPTIONS');
    Chk('D13 SQL SHOW 8 kolon', Length(r.Fields) = 8,
      IntToStr(Length(r.Fields)));
    Chk('D13 SQL SHOW imlec ACK sonrasi 1',
      (Length(r.Rows) = 1) and (Trim(r.Rows[0][2]) = '1'),
      IntToStr(Length(r.Rows)));
  finally
    if sq <> nil then sq.Free;
    if tb <> nil then tb.Free;
    be := nil;
  end;
end;

{ ------------------------------------------------- D14..D22 §2 migration }
procedure CaseMigrateBasic(const ADir: string);
var
  st: TVdbEventStore;
  seq: Int64;
  err: string;
  genRoot, g1: string;
begin
  PrepDir(ADir);
  st := NewStore(ADir);
  try
    Chk('D14 hazirlik olay 1', Pub(st, 'orders', 'p1', 1000, seq));
    Chk('D14 hazirlik olay 2', Pub(st, 'orders', 'p2', 1001, seq));
    Chk('D14 hazirlik abonelik', DoSub(st, 's1', 'orders', 1002));
    Chk('D14 migration oncesi 2 olay', st.EventCount = 2,
      IntToStr(st.EventCount));
  finally
    st.Free;
  end;

  st := NewStore(ADir, Key32);
  try
    Chk('D14 MIGRATE basarili', st.MigratePlaintext(err), err);
    Chk('D14 migration sonrasi 2 olay', st.EventCount = 2,
      IntToStr(st.EventCount));
    Chk('D14 migration sonrasi 1 abonelik', st.SubscriptionCount = 1,
      IntToStr(st.SubscriptionCount));
  finally
    st.Free;
  end;

  genRoot := IncludeTrailingPathDelimiter(ADir) + VDB_EV_GEN_DIR;
  g1 := IncludeTrailingPathDelimiter(genRoot) + 'g-000001' + PathDelim;
  Chk('D14 ACTIVE dosyasi var',
    FileExists(IncludeTrailingPathDelimiter(genRoot) + VDB_EV_GEN_ACTIVE));
  Chk('D14 generation dizini var: g-000001', DirectoryExists(g1), g1);
  Chk('D14 manifest var', FileExists(g1 + VDB_EV_GEN_MANIFEST));
  Chk('D14 generation olay dosyasi var',
    FileExists(g1 + VDB_EV_GEN_EVENTS));
  Chk('D14 generation abonelik dosyasi var',
    FileExists(g1 + VDB_EV_GEN_SUBS));
  Chk('D14 eski duz metin olay dosyasi SILINDI',
    not FileExists(IncludeTrailingPathDelimiter(ADir) + VDB_EVENTS_FILE));
  Chk('D14 eski duz metin abonelik dosyasi SILINDI',
    not FileExists(IncludeTrailingPathDelimiter(ADir) + VDB_SUBS_FILE));
  Chk('D14 generation sayisi 1', CountGenDirs(genRoot) = 1,
    IntToStr(CountGenDirs(genRoot)));

  st := NewStore(ADir, Key32);
  try
    Chk('D14 yeniden acilis okunur', st.Load, st.LastError);
    Chk('D14 yeniden acilis 2 olay', st.EventCount = 2,
      IntToStr(st.EventCount));
    Chk('D14 yeniden acilis 1 abonelik', st.SubscriptionCount = 1,
      IntToStr(st.SubscriptionCount));
  finally
    st.Free;
  end;
end;

procedure CaseMigrateIdem(const ADir: string);
var
  st: TVdbEventStore;
  seq: Int64;
  err: string;
  genRoot: string;
begin
  PrepDir(ADir);
  st := NewStore(ADir);
  try
    Chk('D15 hazirlik olay', Pub(st, 'orders', 'p1', 1000, seq));
  finally
    st.Free;
  end;

  st := NewStore(ADir, Key32);
  try
    Chk('D15 ilk MIGRATE', st.MigratePlaintext(err), err);
  finally
    st.Free;
  end;

  st := NewStore(ADir, Key32);
  try
    Chk('D15 ikinci MIGRATE idempotent basarili', st.MigratePlaintext(err), err);
    Chk('D15 ikinci MIGRATE 1 olay', st.EventCount = 1,
      IntToStr(st.EventCount));
  finally
    st.Free;
  end;

  genRoot := IncludeTrailingPathDelimiter(ADir) + VDB_EV_GEN_DIR;
  Chk('D15 ikinci MIGRATE yeni dizin acmadi', CountGenDirs(genRoot) = 1,
    IntToStr(CountGenDirs(genRoot)));
end;

procedure CaseMigrateHalf(const ADir: string);
var
  st: TVdbEventStore;
  seq: Int64;
  err: string;
  g1: string;
begin
  PrepDir(ADir);
  st := NewStore(ADir);
  try
    Chk('D16 hazirlik olay 1', Pub(st, 'orders', 'p1', 1000, seq));
    Chk('D16 hazirlik olay 2', Pub(st, 'orders', 'p2', 1001, seq));
  finally
    st.Free;
  end;

  { Yarim migration esdegeri: generation dosyasi yazilmis, ACTIVE YOK. }
  g1 := IncludeTrailingPathDelimiter(IncludeTrailingPathDelimiter(ADir) +
    VDB_EV_GEN_DIR) + 'g-000001' + PathDelim;
  ForceDirectories(g1);
  WriteFileRaw(g1 + VDB_EV_GEN_EVENTS, 'VDBEVTENC 1'#10 + 'junk'#10);

  st := NewStore(ADir);
  try
    Chk('D16 yarim generation yok sayilir, duz metin okunur', st.Load,
      st.LastError);
    Chk('D16 duz metin 2 olay', st.EventCount = 2, IntToStr(st.EventCount));
  finally
    st.Free;
  end;

  st := NewStore(ADir, Key32);
  try
    Chk('D16 yarim generation sonrasi MIGRATE basarili',
      st.MigratePlaintext(err), err);
    Chk('D16 MIGRATE sonrasi 2 olay', st.EventCount = 2,
      IntToStr(st.EventCount));
  finally
    st.Free;
  end;
  Chk('D16 MIGRATE ACTIVE olusturdu', FileExists(
    IncludeTrailingPathDelimiter(IncludeTrailingPathDelimiter(ADir) +
      VDB_EV_GEN_DIR) + VDB_EV_GEN_ACTIVE));
end;

procedure CaseMigrateMissing(const ADir: string);
var
  st: TVdbEventStore;
begin
  PrepDir(ADir);
  ForceDirectories(IncludeTrailingPathDelimiter(ADir) + VDB_EV_GEN_DIR);
  WriteFileRaw(IncludeTrailingPathDelimiter(IncludeTrailingPathDelimiter(ADir)
    + VDB_EV_GEN_DIR) + VDB_EV_GEN_ACTIVE,
    'VDBEVACT 1'#10 + 'generation=7'#10);

  st := NewStore(ADir);
  try
    Chk('D17 ACTIVE var generation dosyalari yok -> fail-closed',
      not st.Load, 'yukleme basarili olmamaliydi');
    Chk('D17 hata mesaji aktif generation',
      Pos('aktif generation', st.LastError) > 0, st.LastError);
  finally
    st.Free;
  end;
end;

procedure CaseMigrateBadActive(const ADir: string);
var
  st: TVdbEventStore;
begin
  PrepDir(ADir);
  ForceDirectories(IncludeTrailingPathDelimiter(ADir) + VDB_EV_GEN_DIR);
  WriteFileRaw(IncludeTrailingPathDelimiter(IncludeTrailingPathDelimiter(ADir)
    + VDB_EV_GEN_DIR) + VDB_EV_GEN_ACTIVE,
    'VDBEVX 1'#10 + 'generation=1'#10);

  st := NewStore(ADir);
  try
    Chk('D18 ACTIVE basligi bozuk -> fail-closed', not st.Load,
      'yukleme basarili olmamaliydi');
    Chk('D18 hata mesaji aktif generation',
      Pos('aktif generation', st.LastError) > 0, st.LastError);
  finally
    st.Free;
  end;
end;

procedure CaseMigrateCanary(const ADir: string);
var
  st: TVdbEventStore;
  seq: Int64;
  err: string;
  needle: string;
begin
  PrepDir(ADir);
  needle := 'CANARY-SKILL21-OZEL';
  st := NewStore(ADir);
  try
    Chk('D19 hazirlik CANARY olayi', Pub(st, 'orders', needle, 1000, seq));
    Chk('D19 hazirlik duz metinde CANARY var', Pos(needle,
      ReadFileRaw(IncludeTrailingPathDelimiter(ADir) + VDB_EVENTS_FILE)) > 0);
  finally
    st.Free;
  end;
  st := NewStore(ADir, Key32);
  try
    Chk('D19 MIGRATE basarili', st.MigratePlaintext(err), err);
  finally
    st.Free;
  end;
  Chk('D19 CANARY ana dosya/.bak/.tmp/generation hicbirinde acik DEGIL',
    ScanTree(ADir, needle) = '', ScanTree(ADir, needle));
end;

procedure CaseMigrateWrongKey(const ADir: string);
var
  st: TVdbEventStore;
  seq: Int64;
  err: string;
  badKey: TBytes;
  i: Integer;
begin
  PrepDir(ADir);
  st := NewStore(ADir);
  try
    Chk('D20 hazirlik olay', Pub(st, 'orders', 'p1', 1000, seq));
  finally
    st.Free;
  end;

  st := NewStore(ADir, Key32);
  try
    Chk('D20 MIGRATE basarili', st.MigratePlaintext(err), err);
  finally
    st.Free;
  end;

  SetLength(badKey, 32);
  for i := 0 to 31 do
    badKey[i] := Byte(200 - i * 3);
  st := NewStore(ADir, badKey);
  try
    Chk('D20 yanlis anahtar fail-closed', not st.Load,
      'yukleme basarili olmamaliydi');
  finally
    st.Free;
  end;
end;

procedure CaseMigrateMac(const ADir: string);
var
  st: TVdbEventStore;
  seq: Int64;
  err: string;
  p: string;
  raw: RawByteString;
  b: Byte;
  i, cnt, pos: Integer;
begin
  PrepDir(ADir);
  st := NewStore(ADir);
  try
    Chk('D21 hazirlik olay', Pub(st, 'orders', 'p1', 1000, seq));
  finally
    st.Free;
  end;

  st := NewStore(ADir, Key32);
  try
    Chk('D21 MIGRATE basarili', st.MigratePlaintext(err), err);
  finally
    st.Free;
  end;

  { Etiket (tag) satirindaki base64 karakterini boz: baslik saglam kalir,
    MAC dogrulamasi yakalar; `.bak` kurtarmasi devreye GIRMEZ (kurtarma
    yalniz taninmayan baslik icin). }
  p := IncludeTrailingPathDelimiter(IncludeTrailingPathDelimiter(ADir) +
    VDB_EV_GEN_DIR) + 'g-000001' + PathDelim + VDB_EV_GEN_EVENTS;
  raw := ReadFileRaw(p);
  Chk('D21 generation dosyasi okunabildi', Length(raw) > 0,
    IntToStr(Length(raw)));
  if Length(raw) > 0 then
  begin
    i := 1;
    cnt := 0;
    while (i <= Length(raw)) and (cnt < 3) do
    begin
      if raw[i] = #10 then Inc(cnt);
      Inc(i);
    end;
    pos := i + 4;   { 'tag ' sonrasindaki ilk base64 karakteri }
    if (pos >= 1) and (pos <= Length(raw)) and (raw[pos] <> #10) and
       (raw[pos] <> #13) then
    begin
      b := Ord(raw[pos]);
      raw[pos] := Chr(b xor 1);
      WriteFileRaw(p, raw);
    end;
  end;

  st := NewStore(ADir, Key32);
  try
    Chk('D21 MAC bozulmasi fail-closed', not st.Load,
      'yukleme basarili olmamaliydi');
  finally
    st.Free;
  end;
end;

procedure CaseMigratePublish(const ADir: string);
var
  st: TVdbEventStore;
  seq: Int64;
  err: string;
begin
  PrepDir(ADir);
  st := NewStore(ADir);
  try
    Chk('D22 hazirlik olay 1', Pub(st, 'orders', 'p1', 1000, seq));
    Chk('D22 hazirlik olay 2', Pub(st, 'orders', 'p2', 1001, seq));
  finally
    st.Free;
  end;

  st := NewStore(ADir, Key32);
  try
    Chk('D22 MIGRATE basarili', st.MigratePlaintext(err), err);
    Chk('D22 migration sonrasi PUBLISH basarili',
      Pub(st, 'orders', 'p3', 1002, seq));
    Chk('D22 ayni surecte 3 olay', st.EventCount = 3,
      IntToStr(st.EventCount));
  finally
    st.Free;
  end;

  st := NewStore(ADir, Key32);
  try
    Chk('D22 yeniden acilis okunur', st.Load, st.LastError);
    Chk('D22 yeniden acilis 3 olay', st.EventCount = 3,
      IntToStr(st.EventCount));
  finally
    st.Free;
  end;
end;

var
  base: string;
begin
  GPass := 0;
  GFail := 0;
  base := IncludeTrailingPathDelimiter(GetTempDir) + 'vdb_edm_' +
    IntToStr(GetProcessID);

  Writeln('=== SKILL21 §1: POLL/ACK teslimat garantisi ===');
  CaseBasic(base + '_d1');
  CaseReject(base + '_d5');
  CaseLease(base + '_d7');
  CaseRestart(base + '_d8');
  CaseEncrypted(base + '_d11');
  CaseLegacySubs(base + '_d12');
  CaseSql(base + '_d13');

  Writeln('=== SKILL21 §2: MIGRATE crash-safe generation ===');
  CaseMigrateBasic(base + '_d14');
  CaseMigrateIdem(base + '_d15');
  CaseMigrateHalf(base + '_d16');
  CaseMigrateMissing(base + '_d17');
  CaseMigrateBadActive(base + '_d18');
  CaseMigrateCanary(base + '_d19');
  CaseMigrateWrongKey(base + '_d20');
  CaseMigrateMac(base + '_d21');
  CaseMigratePublish(base + '_d22');

  Writeln;
  Writeln('SONUC: ', GPass, ' PASS, ', GFail, ' FAIL');
  if GFail > 0 then
    Halt(1);
end.
