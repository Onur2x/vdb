program events_delivered;
{ SKILL22 §4 (NEW BUG) KALICI REGRESYON KAPISI — ACK `Delivered` sayaci.

  ARIZA: TVdbEventStore.Ack, onaylanan teslimatin olay ADEDINI global Seq
  aralik uzunlugundan hesapliyordu:
      Inc(Delivered, Integer(PendUpTo - PendFrom + 1));
  Global Seq tum kanallar icin arttigi halde abonelik YALNIZ kendi
  kanalindaki olaylari alir. Ornek: orders kanalinda seq 1,3,5 teslim
  edildiginde boy = 3 iken sayac 5-1+1 = 5 artiyordu. Saya c yanlis,
  dolayisiyla teslimat raporlari ve SEMA/ISTATISTIK yuzeyi yanlis.

  BU KAPI NEYI OLCER (gercek depo, gercek dosyalar):
    E1 iki kanal donusumlu: orders 1,3,5 -> Delivered = 3
    E2 uc kanal karisik: orders 1,4,7,10 -> Delivered = 4
    E3 teslimat icinde global Seq BOSLUKLARI -> kanal adedi
    E4 limit ile BOLUNMUS teslimatlar (2+2+1) -> kumulatif adet
    E5 lease dolmasi + yeniden teslim -> sayac CIFT artmaz
    E6 ayni ACK iki kez (yanit kaybi esdegeri) -> idempotent
    E7 yeniden acilis sonrasi sayac dogru ve kaldigi yerden devam eder
    E8 gunlukten dusmus teslimat -> ACK ACIK hata, sayac degismez
    E9 sayac tasma denetimi: MaxInt'e yakin deger ACIK hata verir
}
{$mode delphi}{$H+}
uses
  {$IFDEF UNIX}cthreads,{$ENDIF}
  SysUtils, Classes, VDbEvents;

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

{ Alt dizinleri de silen temizlik (generation dizini kalmasin). }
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
begin
  RmTree(ADir);
  ForceDirectories(ADir);
end;

function NewStore(const ADir: string): TVdbEventStore;
begin
  Result := TVdbEventStore.Create(IncludeTrailingPathDelimiter(ADir) +
    VDB_EVENTS_FILE, IncludeTrailingPathDelimiter(ADir) + VDB_SUBS_FILE, nil);
end;

function Pub(st: TVdbEventStore; const ACh, APay: string; ANow: Int64;
  out ASeq: Int64): Boolean;
var
  e: string;
begin
  Result := st.Publish(ACh, APay, ANow, ASeq, e);
  if not Result then Writeln('     publish hata: ', e);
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
  ANow: Int64; out OK: Boolean; out AErr: string): Boolean;
begin
  Result := st.Ack(ASub, AId, ANow, OK, AErr);
end;

function AckSimple(st: TVdbEventStore; const ASub: string; AId: Int64;
  ANow: Int64; out OK: Boolean): Boolean;
var
  e: string;
begin
  Result := DoAck(st, ASub, AId, ANow, OK, e);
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

function SubOf(st: TVdbEventStore; const AName: string): TVdbSubscription;
var
  si: Integer;
begin
  FillChar(Result, SizeOf(Result), 0);
  si := st.FindSubscription(AName);
  if si >= 0 then Result := st.GetSubscription(si);
end;

function FileSizeOf(const APath: string): Int64;
var
  fs: TFileStream;
begin
  Result := 0;
  if not FileExists(APath) then Exit;
  fs := TFileStream.Create(APath, fmOpenRead or fmShareDenyNone);
  try
    Result := fs.Size;
  finally
    fs.Free;
  end;
end;

{ Guvenli ayrinti: dizi bos/kisa olsa da istisna uretmez. }function SeqAt(const AEvs: TVdbEventArray; AIndex: Integer): Int64;
begin
  if (AIndex >= 0) and (AIndex < Length(AEvs)) then
    Result := AEvs[AIndex].Seq
  else
    Result := -1;
end;

{ Segment dosyasinin govdesini keser; yalniz ilk satir (baslik) kalir.
  Kesik/bozulmus gunluk esdegeri: yukleme basarili, olaylar YOK. }
procedure TruncSegToHeader(const APath: string);
var
  fs: TFileStream;
  b: array[0..0] of Byte;
  pos, hdrEnd: Int64;
begin
  fs := TFileStream.Create(APath, fmOpenReadWrite or fmShareDenyNone);
  try
    pos := 0;
    hdrEnd := 0;
    while pos < fs.Size do
    begin
      fs.Position := pos;
      fs.ReadBuffer(b[0], 1);
      Inc(pos);
      if b[0] = 10 then
      begin
        hdrEnd := pos;
        Break;
      end;
    end;
    if hdrEnd > 0 then fs.Size := hdrEnd;
  finally
    fs.Free;
  end;
end;

function SegCount(const ADir: string): Integer;
var
  sr: TSearchRec;
begin
  Result := 0;
  if FindFirst(IncludeTrailingPathDelimiter(ADir) + VDB_EV_SEG_GLOB,
    faAnyFile, sr) = 0 then
  begin
    repeat
      if (sr.Attr and faDirectory) = 0 then Inc(Result);
    until FindNext(sr) <> 0;
    FindClose(sr);
  end;
end;

{ Son segment haric tum segment govdelerini keser; kesilen dosya sayisini
  dondurur. Son segment = ada gore en buyuk (numaralar sifir dolgulu). }
function TruncAllSegsExceptLast(const ADir: string): Integer;
var
  sr: TSearchRec;
  names: TStringList;
  i: Integer;
  p: string;
begin
  Result := 0;
  names := TStringList.Create;
  try
    names.Sorted := True;
    p := IncludeTrailingPathDelimiter(ADir);
    if FindFirst(p + VDB_EV_SEG_GLOB, faAnyFile, sr) = 0 then
    begin
      repeat
        if (sr.Attr and faDirectory) = 0 then names.Add(sr.Name);
      until FindNext(sr) <> 0;
      FindClose(sr);
    end;
    for i := 0 to names.Count - 2 do
    begin
      TruncSegToHeader(p + names[i]);
      Inc(Result);
    end;
  finally
    names.Free;
  end;
end;

{ Abonelik defterindeki AIndex (0 tabanli) alanini AValue yapar. Yalniz test
  kurgusu: sayac siniri ve saklanan adet bozulmasini gercek dosyadan
  baslatmak icin kullanilir. }
procedure RewriteSubsField(const APath: string; AIndex, AValue: Integer);
var
  src, res, tok: TStringList;
  i, k: Integer;
  line, outln: string;
begin
  src := TStringList.Create;
  res := TStringList.Create;
  tok := TStringList.Create;
  try
    src.LoadFromFile(APath);
    tok.Delimiter := #9;
    tok.StrictDelimiter := True;
    for i := 0 to src.Count - 1 do
    begin
      line := src[i];
      if (i = 0) or (Pos(#9, line) = 0) then
      begin
        res.Add(line);
        Continue;
      end;
      tok.DelimitedText := line;
      outln := '';
      for k := 0 to tok.Count - 1 do
      begin
        if k > 0 then outln := outln + #9;
        if k = AIndex then outln := outln + IntToStr(AValue)
        else outln := outln + tok[k];
      end;
      res.Add(outln);
    end;
    res.SaveToFile(APath);
  finally
    tok.Free;
    res.Free;
    src.Free;
  end;
end;

{ --- E1: iki kanal donusumlu -------------------------------------------- }
procedure CaseTwoChannels(const ADir: string);
var
  st: TVdbEventStore;
  evs: TVdbEventArray;
  cur, did, lease, seq: Int64;
  ok: Boolean;
  sub: TVdbSubscription;
begin
  PrepDir(ADir);
  st := NewStore(ADir);
  try
    Chk('E1 yukleme', st.Load, st.LastError);
    Chk('E1 abonelik', DoSub(st, 's1', 'orders', 1000));
    { Global Seq: 1 orders, 2 logs, 3 orders, 4 logs, 5 orders }
    Pub(st, 'orders', 'A', 1000, seq);
    Pub(st, 'logs', 'B', 1000, seq);
    Pub(st, 'orders', 'C', 1000, seq);
    Pub(st, 'logs', 'D', 1000, seq);
    Pub(st, 'orders', 'E', 1000, seq);
    Chk('E1 POLL', PollEv(st, 's1', 100, 1010, evs, cur, did, lease));
    Chk('E1 POLL 3 olay (kanal filtresi)', Length(evs) = 3,
      IntToStr(Length(evs)));
    Chk('E1 POLL seq 1,3,5', (Length(evs) = 3) and (SeqAt(evs, 0) = 1) and
      (SeqAt(evs, 1) = 3) and (SeqAt(evs, 2) = 5),
      Fmt(SeqAt(evs, 0), SeqAt(evs, 2)));
    Chk('E1 ACK', AckSimple(st, 's1', did, 1020, ok) and ok);
    sub := SubOf(st, 's1');
    Chk('E1 Delivered GERCEK adet = 3 (seq araligi 5 DEGIL)',
      sub.Delivered = 3, IntToStr(sub.Delivered));
    Chk('E1 imlec kanalin son seq ine ilerledi', sub.Cursor = 5,
      IntToStr(sub.Cursor));
  finally
    st.Free;
  end;
end;

{ --- E2: uc kanal karisik ----------------------------------------------- }
procedure CaseThreeChannels(const ADir: string);
var
  st: TVdbEventStore;
  evs: TVdbEventArray;
  cur, did, lease, seq: Int64;
  ok: Boolean;
  i, nOrders: Integer;
  sub: TVdbSubscription;
const
  chs: array[0..2] of string = ('orders', 'logs', 'metrics');
begin
  PrepDir(ADir);
  st := NewStore(ADir);
  try
    Chk('E2 yukleme', st.Load, st.LastError);
    Chk('E2 abonelik', DoSub(st, 's1', 'orders', 1000));
    { 12 olay: orders seq 1,4,7,10 -> 4 adet }
    nOrders := 0;
    for i := 1 to 12 do
    begin
      Pub(st, chs[i mod 3], 'P' + IntToStr(i), 1000, seq);
      if chs[i mod 3] = 'orders' then Inc(nOrders);
    end;
    Chk('E2 POLL', PollEv(st, 's1', 100, 1010, evs, cur, did, lease));
    Chk('E2 POLL yalniz orders olaylari', Length(evs) = nOrders,
      Fmt(Length(evs), nOrders));
    Chk('E2 ACK', AckSimple(st, 's1', did, 1020, ok) and ok);
    sub := SubOf(st, 's1');
    Chk('E2 Delivered = kanal adedi', sub.Delivered = nOrders,
      Fmt(sub.Delivered, nOrders));
  finally
    st.Free;
  end;
end;

{ --- E3: teslimat icinde global Seq bosluklari --------------------------- }
procedure CaseSeqGaps(const ADir: string);
var
  st: TVdbEventStore;
  evs: TVdbEventArray;
  cur, did, lease, seq: Int64;
  ok: Boolean;
  i: Integer;
  sub: TVdbSubscription;
begin
  PrepDir(ADir);
  st := NewStore(ADir);
  try
    Chk('E3 yukleme', st.Load, st.LastError);
    Chk('E3 abonelik', DoSub(st, 's1', 'orders', 1000));
    Pub(st, 'orders', 'o1', 1000, seq);      { 1 }
    for i := 1 to 10 do Pub(st, 'noise', 'n' + IntToStr(i), 1000, seq);
    Pub(st, 'orders', 'o2', 1000, seq);      { 12 }
    for i := 1 to 10 do Pub(st, 'noise', 'm' + IntToStr(i), 1000, seq);
    Pub(st, 'orders', 'o3', 1000, seq);      { 23 }
    Chk('E3 POLL', PollEv(st, 's1', 100, 1010, evs, cur, did, lease));
    Chk('E3 POLL 3 olay, genis seq araligi (1..23)', (Length(evs) = 3) and
      (SeqAt(evs, 0) = 1) and (SeqAt(evs, 2) = 23),
      Fmt(SeqAt(evs, 0), SeqAt(evs, 2)));
    Chk('E3 ACK', AckSimple(st, 's1', did, 1020, ok) and ok);
    sub := SubOf(st, 's1');
    Chk('E3 Delivered = 3 (aralik uzunlugu 23 DEGIL)', sub.Delivered = 3,
      IntToStr(sub.Delivered));
  finally
    st.Free;
  end;
end;

{ --- E4: limit ile bolunmus teslimatlar --------------------------------- }
procedure CaseSplitDeliveries(const ADir: string);
var
  st: TVdbEventStore;
  evs: TVdbEventArray;
  cur, did, lease, seq: Int64;
  ok: Boolean;
  i: Integer;
  sub: TVdbSubscription;
begin
  PrepDir(ADir);
  st := NewStore(ADir);
  try
    Chk('E4 yukleme', st.Load, st.LastError);
    Chk('E4 abonelik', DoSub(st, 's1', 'orders', 1000));
    { 5 orders + araya baska kanal: toplam 10 olay, orders seq 1,3,5,7,9 }
    for i := 1 to 5 do
    begin
      Pub(st, 'orders', 'o' + IntToStr(i), 1000, seq);
      Pub(st, 'other', 'x' + IntToStr(i), 1000, seq);
    end;
    Chk('E4 POLL 1/3 (limit 2)', PollEv(st, 's1', 2, 1000, evs, cur, did, lease) and (Length(evs) = 2), IntToStr(Length(evs)));
    Chk('E4 ACK 1/3', AckSimple(st, 's1', did, 1001, ok) and ok);
    Chk('E4 Delivered = 2', SubOf(st, 's1').Delivered = 2, IntToStr(SubOf(st, 's1').Delivered));
    Chk('E4 POLL 2/3', PollEv(st, 's1', 2, 1002, evs, cur, did, lease) and (Length(evs) = 2), IntToStr(Length(evs)));
    Chk('E4 ACK 2/3', AckSimple(st, 's1', did, 1003, ok) and ok);
    Chk('E4 Delivered = 4', SubOf(st, 's1').Delivered = 4, IntToStr(SubOf(st, 's1').Delivered));
    Chk('E4 POLL 3/3', PollEv(st, 's1', 2, 1004, evs, cur, did, lease) and (Length(evs) = 1), IntToStr(Length(evs)));
    Chk('E4 ACK 3/3', AckSimple(st, 's1', did, 1005, ok) and ok);
    sub := SubOf(st, 's1');
    Chk('E4 Delivered = 5 (kumulatif)', sub.Delivered = 5, IntToStr(sub.Delivered));
    Chk('E4 imlec son orders seq', sub.Cursor = 9, IntToStr(sub.Cursor));
  finally
    st.Free;
  end;
end;

{ --- E5: lease dolmasi + yeniden teslim --------------------------------- }
procedure CaseLeaseRedelivery(const ADir: string);
var
  st: TVdbEventStore;
  evs: TVdbEventArray;
  cur, did, did2, lease, seq: Int64;
  ok: Boolean;
  sub: TVdbSubscription;
begin
  PrepDir(ADir);
  st := NewStore(ADir);
  try
    Chk('E5 yukleme', st.Load, st.LastError);
    Chk('E5 abonelik', DoSub(st, 's1', 'orders', 1000));
    Pub(st, 'orders', 'a', 1000, seq);
    Pub(st, 'logs', 'b', 1000, seq);
    Pub(st, 'orders', 'c', 1000, seq);
    Chk('E5 POLL', PollEv(st, 's1', 100, 1000, evs, cur, did, lease) and (Length(evs) = 2), IntToStr(Length(evs)));
    Chk('E5 sayac ACK oncesi 0', SubOf(st, 's1').Delivered = 0);
    { Lease dolduktan sonra ayni aralik YENI kimlikle teslim edilir. }
    Chk('E5 lease sonrasi POLL', PollEv(st, 's1', 100,
      lease + 1, evs, cur, did2, lease) and (Length(evs) = 2), IntToStr(Length(evs)));
    Chk('E5 yeni teslimat kimligi', did2 <> did, Fmt(did2, did));
    Chk('E5 eski kimlik reddedilir', not AckSimple(st, 's1', did, lease + 2, ok));
    Chk('E5 yeni ACK', AckSimple(st, 's1', did2, lease + 3, ok) and ok);
    sub := SubOf(st, 's1');
    Chk('E5 sayac CIFT artmadi (2)', sub.Delivered = 2, IntToStr(sub.Delivered));
  finally
    st.Free;
  end;
end;

{ --- E6: ayni ACK iki kez ----------------------------------------------- }
procedure CaseDuplicateAck(const ADir: string);
var
  st: TVdbEventStore;
  evs: TVdbEventArray;
  cur, did, lease, seq: Int64;
  ok: Boolean;
begin
  PrepDir(ADir);
  st := NewStore(ADir);
  try
    Chk('E6 yukleme', st.Load, st.LastError);
    Chk('E6 abonelik', DoSub(st, 's1', 'orders', 1000));
    Pub(st, 'orders', 'a', 1000, seq);
    Pub(st, 'logs', 'b', 1000, seq);
    Pub(st, 'orders', 'c', 1000, seq);
    Chk('E6 POLL', PollEv(st, 's1', 100, 1000, evs, cur, did, lease));
    Chk('E6 ACK 1', AckSimple(st, 's1', did, 1001, ok) and ok);
    Chk('E6 ACK 2 (yanit kaybi esdegeri)', AckSimple(st, 's1', did, 1002, ok) and (not ok));
    Chk('E6 sayac 2 (ciftlenmedi)', SubOf(st, 's1').Delivered = 2,
      IntToStr(SubOf(st, 's1').Delivered));
  finally
    st.Free;
  end;
end;

{ --- E7: yeniden acilis sonrasi sayac ----------------------------------- }
procedure CaseReopen(const ADir: string);
var
  st: TVdbEventStore;
  evs: TVdbEventArray;
  cur, did, lease, seq: Int64;
  ok: Boolean;
begin
  PrepDir(ADir);
  st := NewStore(ADir);
  try
    Chk('E7 ilk oturum yukleme', st.Load, st.LastError);
    Chk('E7 abonelik', DoSub(st, 's1', 'orders', 1000));
    Pub(st, 'orders', 'a', 1000, seq);
    Pub(st, 'logs', 'b', 1000, seq);
    Pub(st, 'orders', 'c', 1000, seq);
    Chk('E7 POLL', PollEv(st, 's1', 100, 1000, evs, cur, did, lease));
    Chk('E7 ACK', AckSimple(st, 's1', did, 1001, ok) and ok);
  finally
    st.Free;
  end;
  st := NewStore(ADir);
  try
    Chk('E7 yeniden acilis', st.Load, st.LastError);
    Chk('E7 sayac diskten dogru (2)', SubOf(st, 's1').Delivered = 2,
      IntToStr(SubOf(st, 's1').Delivered));
    { Kaldigi yerden: yeni olaylar -> sayac 2 + kanal adedi }
    Pub(st, 'logs', 'd', 1002, seq);
    Pub(st, 'orders', 'e', 1002, seq);
    Pub(st, 'logs', 'f', 1002, seq);
    Pub(st, 'orders', 'g', 1002, seq);
    Pub(st, 'orders', 'h', 1002, seq);
    Chk('E7 POLL 2', PollEv(st, 's1', 100, 1010, evs, cur, did, lease) and (Length(evs) = 3), IntToStr(Length(evs)));
    Chk('E7 ACK 2', AckSimple(st, 's1', did, 1011, ok) and ok);
    Chk('E7 Delivered = 5', SubOf(st, 's1').Delivered = 5,
      IntToStr(SubOf(st, 's1').Delivered));
  finally
    st.Free;
  end;
end;

{ --- E8: gunlukten dusmus teslimat -> ACIK hata ------------------------- }
procedure CaseLogLost(const ADir: string);
var
  st: TVdbEventStore;
  evs: TVdbEventArray;
  cur, did, lease, seq, lastSeq: Int64;
  ok: Boolean;
  err: string;
  n: Integer;
begin
  PrepDir(ADir);
  st := NewStore(ADir);
  Chk('E8 yukleme', st.Load, st.LastError);
  { Kucuk segment: birden fazla segment olusur. }
  st.SegMaxBytes := 400;
  Chk('E8 abonelik', DoSub(st, 's1', 'orders', 1000));
  n := 0;
  while n < 4 do
  begin
    Pub(st, 'orders', 'o' + IntToStr(n), 1000, seq);
    Inc(n);
  end;
  { Rotasyon + teslimat araliginin disinda kalan olaylar: son seq
    PendUpTo'dan BUYUK kalir, boylece yukleme dogrulamasi gecer. }
  n := 0;
  while n < 12 do
  begin
    Pub(st, 'noise', 'x' + IntToStr(n), 1000, seq);
    Inc(n);
  end;
  Pub(st, 'orders', 'o9', 1000, seq);
  Pub(st, 'noise', 'tail1', 1000, seq);
  Pub(st, 'noise', 'tail2', 1000, seq);
  Chk('E8 birden fazla segment', SegCount(ADir) > 1, IntToStr(SegCount(ADir)));
  Chk('E8 POLL 5 orders', PollEv(st, 's1', 100, 1000, evs, cur, did, lease) and
    (Length(evs) = 5), IntToStr(Length(evs)));
  st.Free;
  { Son segment HARIC butun segment govdeleri KESILIR: teslim edilen ilk
    olaylar gunlukten duser. Bu depoda gunluk seq SUREKLILIGI dogrulanir;
    kayip SESSIZCE kabul EDILMEZ, yukleme ACIK hata verir (fail-closed). }
  n := TruncAllSegsExceptLast(ADir);
  Chk('E8 onceki segment govdeleri kesildi', n > 0, IntToStr(n));
  st := NewStore(ADir);
  try
    Chk('E8 kayipli gunluk yuklemeyi REDDEDER', not st.Load, st.LastError);
    Chk('E8 hata segment boslugunu soyler',
      Pos('sicil', LowerCase(st.LastError)) > 0, st.LastError);
    Chk('E8 abonelik yuklenmedi (durum yok)',
      st.FindSubscription('s1') < 0);
  finally
    st.Free;
  end;
end;

{ --- E8b: saklanan adet ile gunluk celisirse ACK reddedilir ------------- }
procedure CaseCountMismatch(const ADir: string);
var
  st: TVdbEventStore;
  evs: TVdbEventArray;
  cur, did, lease, seq: Int64;
  ok: Boolean;
  err: string;
  p: string;
  si: Integer;
begin
  PrepDir(ADir);
  st := NewStore(ADir);
  Chk('E8b yukleme', st.Load, st.LastError);
  Chk('E8b abonelik', DoSub(st, 's1', 'orders', 1000));
  Pub(st, 'orders', 'a', 1000, seq);
  Pub(st, 'logs', 'b', 1000, seq);
  Pub(st, 'orders', 'c', 1000, seq);
  Chk('E8b POLL 2', PollEv(st, 's1', 100, 1000, evs, cur, did, lease) and
    (Length(evs) = 2), IntToStr(Length(evs)));
  st.Free;
  { Abonelik defterindeki saklanan adet (13. alan) BOZULUR: gunlukte 2 olay
    var ama defter 99 diyor. ACK tutarsizligi gormeli ve reddetmeli. }
  p := IncludeTrailingPathDelimiter(ADir) + VDB_SUBS_FILE;
  RewriteSubsField(p, 12, 99);
  st := NewStore(ADir);
  try
    Chk('E8b yeniden yukleme', st.Load, st.LastError);
    si := st.FindSubscription('s1');
    Chk('E8b bozuk adet yuklendi', (si >= 0) and
      (st.GetSubscription(si).PendCount = 99),
      IntToStr(st.GetSubscription(si).PendCount));
    Chk('E8b ACK REDDEDILDI', not DoAck(st, 's1', did, 1001, ok, err) and
      (not ok), err);
    Chk('E8b hata tutarsizligi bildirir',
      Pos('tutarsiz', LowerCase(err)) > 0, err);
    Chk('E8b sayac degismedi', st.GetSubscription(si).Delivered = 0,
      IntToStr(st.GetSubscription(si).Delivered));
    Chk('E8b imlec degismedi', st.GetSubscription(si).Cursor = 0,
      IntToStr(st.GetSubscription(si).Cursor));
  finally
    st.Free;
  end;
end;

{ --- E9: sayac tasma denetimi ------------------------------------------- }
procedure CaseOverflow(const ADir: string);
var
  st: TVdbEventStore;
  evs: TVdbEventArray;
  cur, did, lease, seq: Int64;
  ok: Boolean;
  err: string;
  p: string;
  si: Integer;
begin
  PrepDir(ADir);
  st := NewStore(ADir);
  Chk('E9 yukleme', st.Load, st.LastError);
  Chk('E9 abonelik', DoSub(st, 's1', 'orders', 1000));
  Pub(st, 'orders', 'a', 1000, seq);
  Pub(st, 'orders', 'b', 1000, seq);
  Chk('E9 POLL', PollEv(st, 's1', 100, 1000, evs, cur, did, lease));
  { Abonelik defterindeki Delivered alanini MaxInt'e yakin bir degere
    cek: 2 olaylik ACK tasmali. Beklenen: ACIK hata, imlec ilerlemez.
    (Sayac tasmasi sessizce negatife donmemeli.) }
  st.Free;
  p := IncludeTrailingPathDelimiter(ADir) + VDB_SUBS_FILE;
  RewriteSubsField(p, 4, High(Integer) - 1);
  st := NewStore(ADir);
  try
    Chk('E9 yeniden yukleme', st.Load, st.LastError);
    si := st.FindSubscription('s1');
    Chk('E9 sayac yuklendi', (si >= 0) and
      (st.GetSubscription(si).Delivered = High(Integer) - 1),
      IntToStr(st.GetSubscription(si).Delivered));
    Chk('E9 ACK REDDEDILDI (tasma)', not DoAck(st, 's1', did, 1001, ok, err)
      and (not ok), err);
    Chk('E9 tasma hatasi bildirildi', Pos('tasma', LowerCase(err)) > 0, err);
    Chk('E9 sayac bozulmadi', st.GetSubscription(si).Delivered =
      High(Integer) - 1, IntToStr(st.GetSubscription(si).Delivered));
  finally
    st.Free;
  end;
end;

var
  base: string;

begin
  GPass := 0;
  GFail := 0;
  base := IncludeTrailingPathDelimiter(GetTempDir) + 'vdb_evdel_' +
    IntToStr(GetProcessID);
  try
    CaseTwoChannels(base + '_e1');
    CaseThreeChannels(base + '_e2');
    CaseSeqGaps(base + '_e3');
    CaseSplitDeliveries(base + '_e4');
    CaseLeaseRedelivery(base + '_e5');
    CaseDuplicateAck(base + '_e6');
    CaseReopen(base + '_e7');
    CaseLogLost(base + '_e8');
    CaseCountMismatch(base + '_e8b');
    CaseOverflow(base + '_e9');
  except
    on E: Exception do
    begin
      Inc(GFail);
      Writeln('FAIL beklenmeyen istisna: ', E.ClassName, ': ', E.Message);
    end;
  end;
  Writeln;
  Writeln('SONUC: ', GPass, ' PASS, ', GFail, ' FAIL');
  if GFail > 0 then Halt(1);
end.
