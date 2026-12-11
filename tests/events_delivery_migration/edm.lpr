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
  ForceDirectories(ADir);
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

  Writeln;
  Writeln('SONUC: ', GPass, ' PASS, ', GFail, ' FAIL');
  if GFail > 0 then
    Halt(1);
end.
