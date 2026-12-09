unit VDbEvents;

{ SK15-08: KALICI OLAY GUNLUGU (G5 ilk dilimi: publish/subscribe, POLL).

  TASARIM GEREKCESI (olculen):
    G5'in "push" varyanti (PgWire uzerinden istemciye async bildirim)
    VDbPgWire.pas'ta mumkun DEGIL: sokete yalnizca o baglantinin kendi
    parcacigi yazar, baska thread'den yazma icin kilit yoktur. Bu yuzden
    burada PUSH YOKTUR; olaylar diske yazilir ve her abone KENDI
    imlecinden POLL ile okur. Boylece oturum/thread durumu gerekmez ve
    sessiz yaris yerine acik bir "en az bir kez teslim" sozlesmesi olur.

  KALICILIK (duz metin; VDbJobs.pas emsali):
    <db dizini>vdb_events.log
      ilk satir  VDBEVENTS 1
      her olay   seq TAB channel TAB published_unix TAB payload
    <db dizini>vdb_subs.txt
      ilk satir  VDBSUBS 1
      her abone  name TAB channel TAB cursor_seq TAB created_unix TAB
                 delivered TAB last_delivered_unix
    Alan icindeki TAB/CR/LF ve '%' kacislanir. Yazim ".tmp" + eski dosyayi
    ".bak" yapma + rename ile yapilir; yarim yazilmis dosya birakilmaz.

  RETANSIYON (fail-closed):
    Otomatik temizlik YOKTUR. Gunluk VDB_EVENTS_MAX olaya ulasirsa PUBLISH
    HATA VERIR; sessizce en eski olayi dusurup "olay kayboldu" demez.
    Boylece "lost event" muhasebesi gerekmez: teslim edilmeyen olay
    gunlukte DURUR. Sinir, olculmus bir eksiklik olarak belgelenmistir.

  TESLIM SOZLESMESI:
    Abonelik olusturulurken imlec = o anki son seq'dir (gecmis olaylar
    aboneye gitmez). POLL imleci ILERLETIR ve once diske yazar; yazim
    basarisizsa ne satir doner ne de imlec ilerler (yanlis "teslim edildi"
    iddiasi yok; yeniden okuma tekrar teslim eder = en az bir kez). }

{$mode delphi}{$H+}

interface

uses
  SysUtils, Classes, DateUtils;

const
  VDB_EVENTS_FILE = 'vdb_events.log';
  VDB_EVENTS_MAGIC = 'VDBEVENTS 1';
  VDB_SUBS_FILE = 'vdb_subs.txt';
  VDB_SUBS_MAGIC = 'VDBSUBS 1';
  { Retansiyon ust siniri: asilinca PUBLISH reddedilir (sessiz kirpma YOK). }
  VDB_EVENTS_MAX = 100000;
  VDB_EV_MAX_CHANNEL = 128;
  VDB_EV_MAX_PAYLOAD = 4096;
  VDB_EV_MAX_SUBNAME = 64;

type
  TVdbEvent = record
    Seq: Int64;
    Channel: string;
    Payload: string;
    PublishedUnix: Int64;
  end;
  TVdbEventArray = array of TVdbEvent;

  TVdbSubscription = record
    Name: string;
    Channel: string;
    Cursor: Int64;          // son TESLIM EDILEN seq (0 = hicbiri)
    CreatedUnix: Int64;
    Delivered: Integer;
    LastDeliveredUnix: Int64;
  end;
  TVdbSubscriptionArray = array of TVdbSubscription;

  TVdbEventStore = class
  private
    FEventsPath: string;
    FSubsPath: string;
    FEvents: TVdbEventArray;
    FSubs: TVdbSubscriptionArray;
    FLastErr: string;
    { Bir sonraki olaya verilecek seq. FEvents bos ise 1'dir. }
    FNextSeq: Int64;
    function IndexOfSub(const AName: string): Integer;
    procedure Seed;
  public
    constructor Create(const AEventsPath, ASubsPath: string);
    { Iki dosyayi da okur. Dosya yoksa bos (hata degil). Bozuk satir,
      azalan seq veya gunlugun ilerisinde imlec -> False + LastError. }
    function Load: Boolean;
    function SaveEvents: Boolean;
    function SaveSubs: Boolean;
    function LastError: string;
    function EventCount: Integer;
    function GetEvent(AIndex: Integer): TVdbEvent;
    function SubscriptionCount: Integer;
    function GetSubscription(AIndex: Integer): TVdbSubscription;
    function FindSubscription(const AName: string): Integer;
    { Olayi gunluge ekler ve diske yazar. Gunluk dolu ise REDDEDER.
      Basarisiz yazimda bellek de geri alinir (bellek/disk uyusmazligi yok). }
    function Publish(const AChannel, APayload: string; ANowUnix: Int64;
      out ASeq: Int64; out AErr: string): Boolean;
    { Yeni abonelik; imlec o anki son seq (gecmis teslim edilmez). }
    function Subscribe(const AName, AChannel: string; ANowUnix: Int64;
      out AErr: string): Boolean;
    function Unsubscribe(const AName: string): Boolean;
    { Imlecten sonraki, kanala uyan en fazla ALimit olayi dondurur ve
      imleci ilerletip diske yazar. Yazim basarisizsa AEvents bos doner. }
    function Poll(const AName: string; ALimit: Integer; ANowUnix: Int64;
      out AEvents: TVdbEventArray; out ACursor: Int64;
      out AErr: string): Boolean;
  end;

{ Unix saniye (POLL/SHOW ciktilarinda kullanilir; testler de kullanir). }
function VdbEventNowUnix: Int64;

implementation

function VdbEventNowUnix: Int64;
begin
  Result := DateTimeToUnix(Now, False);
end;

function Esc(const S: string): string;
var
  i: Integer;
  c: Char;
begin
  Result := '';
  for i := 1 to Length(S) do
  begin
    c := S[i];
    case c of
      '%': Result := Result + '%%';
      #9:  Result := Result + '%T';
      #13: Result := Result + '%R';
      #10: Result := Result + '%N';
    else
      Result := Result + c;
    end;
  end;
end;

function Unesc(const S: string): string;
var
  i: Integer;
  c: Char;
begin
  Result := '';
  i := 1;
  while i <= Length(S) do
  begin
    c := S[i];
    if (c = '%') and (i < Length(S)) then
    begin
      case S[i + 1] of
        '%': begin Result := Result + '%'; Inc(i, 2); Continue; end;
        'T': begin Result := Result + #9; Inc(i, 2); Continue; end;
        'R': begin Result := Result + #13; Inc(i, 2); Continue; end;
        'N': begin Result := Result + #10; Inc(i, 2); Continue; end;
      end;
    end;
    Result := Result + c;
    Inc(i);
  end;
end;

function SplitTab(const S: string): TStringList;
var
  i: Integer;
  cur: string;
begin
  Result := TStringList.Create;
  cur := '';
  for i := 1 to Length(S) do
    if S[i] = #9 then
    begin
      Result.Add(cur);
      cur := '';
    end
    else
      cur := cur + S[i];
  Result.Add(cur);
end;

constructor TVdbEventStore.Create(const AEventsPath, ASubsPath: string);
begin
  inherited Create;
  FEventsPath := AEventsPath;
  FSubsPath := ASubsPath;
  Seed;
end;

procedure TVdbEventStore.Seed;
begin
  SetLength(FEvents, 0);
  SetLength(FSubs, 0);
  FLastErr := '';
  FNextSeq := 1;
end;

function TVdbEventStore.LastError: string;
begin
  Result := FLastErr;
end;

function TVdbEventStore.EventCount: Integer;
begin
  Result := Length(FEvents);
end;

function TVdbEventStore.GetEvent(AIndex: Integer): TVdbEvent;
begin
  if (AIndex >= 0) and (AIndex < Length(FEvents)) then
    Result := FEvents[AIndex]
  else
    FillChar(Result, SizeOf(Result), 0);
end;

function TVdbEventStore.SubscriptionCount: Integer;
begin
  Result := Length(FSubs);
end;

function TVdbEventStore.GetSubscription(AIndex: Integer): TVdbSubscription;
begin
  if (AIndex >= 0) and (AIndex < Length(FSubs)) then
    Result := FSubs[AIndex]
  else
    FillChar(Result, SizeOf(Result), 0);
end;

function TVdbEventStore.IndexOfSub(const AName: string): Integer;
var
  i: Integer;
begin
  Result := -1;
  for i := 0 to High(FSubs) do
    if SameText(FSubs[i].Name, AName) then Exit(i);
end;

function TVdbEventStore.FindSubscription(const AName: string): Integer;
begin
  Result := IndexOfSub(AName);
end;

function TVdbEventStore.Load: Boolean;
var
  sl, f: TStringList;
  i: Integer;
  ev: TVdbEvent;
  sb: TVdbSubscription;
begin
  Result := False;
  FLastErr := '';
  Seed;

  { --- 1) olay gunlugu --- }
  if FileExists(FEventsPath) then
  begin
    sl := TStringList.Create;
    try
      try
        sl.LoadFromFile(FEventsPath);
      except
        on E: Exception do
        begin
          FLastErr := 'olay gunlugu okunamadi: ' + E.Message;
          Exit(False);
        end;
      end;
      if (sl.Count = 0) or (Trim(sl[0]) <> VDB_EVENTS_MAGIC) then
      begin
        FLastErr := 'olay gunlugu basligi gecersiz (beklenen "' +
          VDB_EVENTS_MAGIC + '")';
        Exit(False);
      end;
      for i := 1 to sl.Count - 1 do
      begin
        if Trim(sl[i]) = '' then Continue;
        if sl[i][1] = '#' then Continue;
        f := SplitTab(sl[i]);
        try
          if f.Count <> 4 then
          begin
            FLastErr := Format('olay satiri %d: 4 alan bekleniyordu, %d bulundu',
              [i + 1, f.Count]);
            Exit(False);
          end;
          ev.Seq := StrToInt64Def(f[0], -1);
          ev.Channel := Unesc(f[1]);
          ev.PublishedUnix := StrToInt64Def(f[2], 0);
          ev.Payload := Unesc(f[3]);
          if (ev.Seq <= 0) or (ev.Channel = '') then
          begin
            FLastErr := Format('olay satiri %d: seq/kanal gecersiz', [i + 1]);
            Exit(False);
          end;
          if (Length(FEvents) > 0) and (ev.Seq <= FEvents[High(FEvents)].Seq) then
          begin
            FLastErr := Format('olay satiri %d: seq artmiyor (%d)', [i + 1, ev.Seq]);
            Exit(False);
          end;
          SetLength(FEvents, Length(FEvents) + 1);
          FEvents[High(FEvents)] := ev;
        finally
          f.Free;
        end;
      end;
      if Length(FEvents) > 0 then FNextSeq := FEvents[High(FEvents)].Seq + 1
      else FNextSeq := 1;
    finally
      sl.Free;
    end;
  end;

  { --- 2) abonelik defteri --- }
  if FileExists(FSubsPath) then
  begin
    sl := TStringList.Create;
    try
      try
        sl.LoadFromFile(FSubsPath);
      except
        on E: Exception do
        begin
          FLastErr := 'abonelik defteri okunamadi: ' + E.Message;
          Exit(False);
        end;
      end;
      if (sl.Count = 0) or (Trim(sl[0]) <> VDB_SUBS_MAGIC) then
      begin
        FLastErr := 'abonelik defteri basligi gecersiz (beklenen "' +
          VDB_SUBS_MAGIC + '")';
        Exit(False);
      end;
      for i := 1 to sl.Count - 1 do
      begin
        if Trim(sl[i]) = '' then Continue;
        if sl[i][1] = '#' then Continue;
        f := SplitTab(sl[i]);
        try
          if f.Count <> 6 then
          begin
            FLastErr := Format('abone satiri %d: 6 alan bekleniyordu, %d bulundu',
              [i + 1, f.Count]);
            Exit(False);
          end;
          sb.Name := Unesc(f[0]);
          sb.Channel := Unesc(f[1]);
          sb.Cursor := StrToInt64Def(f[2], -1);
          sb.CreatedUnix := StrToInt64Def(f[3], 0);
          sb.Delivered := StrToIntDef(f[4], 0);
          sb.LastDeliveredUnix := StrToInt64Def(f[5], 0);
          if (sb.Name = '') or (sb.Channel = '') or (sb.Cursor < 0) then
          begin
            FLastErr := Format('abone satiri %d: ad/kanal/imlec gecersiz', [i + 1]);
            Exit(False);
          end;
          { Imlec gunlugun ilerisindeyse dosya tutarsizdir: sessizce
            "her sey teslim edildi" demek yerine fail-closed. }
          if sb.Cursor >= FNextSeq then
          begin
            FLastErr := Format(
              'abone satiri %d: imlec (%d) gunlugun ilerisinde (son seq %d)',
              [i + 1, sb.Cursor, FNextSeq - 1]);
            Exit(False);
          end;
          if IndexOfSub(sb.Name) >= 0 then
          begin
            FLastErr := Format('abone satiri %d: "%s" adi tekrarlanmis',
              [i + 1, sb.Name]);
            Exit(False);
          end;
          SetLength(FSubs, Length(FSubs) + 1);
          FSubs[High(FSubs)] := sb;
        finally
          f.Free;
        end;
      end;
    finally
      sl.Free;
    end;
  end;

  Result := True;
end;

{ Ortak ".tmp -> .bak -> rename" yazimi. Tek bir dosya icin. }
function VdbEventSaveFile(const APath: string; SL: TStringList;
  out AErr: string): Boolean;
var
  tmp, bak: string;
begin
  Result := False;
  AErr := '';
  tmp := APath + '.tmp';
  bak := APath + '.bak';
  try
    SL.SaveToFile(tmp);
  except
    on E: Exception do
    begin
      AErr := 'dosya yazilamadi: ' + E.Message;
      Exit(False);
    end;
  end;
  { Eski dosya silinmez, .bak olarak saklanir (veri kaybi yok). }
  if FileExists(APath) then
  begin
    if FileExists(bak) then SysUtils.DeleteFile(bak);
    if not RenameFile(APath, bak) then
    begin
      AErr := 'eski surum .bak yapilamadi: ' + APath;
      Exit(False);
    end;
  end;
  if not RenameFile(tmp, APath) then
  begin
    AErr := 'yeni surum yazilamadi: ' + APath;
    Exit(False);
  end;
  Result := True;
end;

function TVdbEventStore.SaveEvents: Boolean;
var
  sl: TStringList;
  i: Integer;
begin
  Result := False;
  FLastErr := '';
  sl := TStringList.Create;
  try
    sl.Add(VDB_EVENTS_MAGIC);
    for i := 0 to High(FEvents) do
      sl.Add(IntToStr(FEvents[i].Seq) + #9 + Esc(FEvents[i].Channel) + #9 +
        IntToStr(FEvents[i].PublishedUnix) + #9 + Esc(FEvents[i].Payload));
    Result := VdbEventSaveFile(FEventsPath, sl, FLastErr);
  finally
    sl.Free;
  end;
end;

function TVdbEventStore.SaveSubs: Boolean;
var
  sl: TStringList;
  i: Integer;
begin
  Result := False;
  FLastErr := '';
  sl := TStringList.Create;
  try
    sl.Add(VDB_SUBS_MAGIC);
    for i := 0 to High(FSubs) do
      sl.Add(Esc(FSubs[i].Name) + #9 + Esc(FSubs[i].Channel) + #9 +
        IntToStr(FSubs[i].Cursor) + #9 + IntToStr(FSubs[i].CreatedUnix) + #9 +
        IntToStr(FSubs[i].Delivered) + #9 +
        IntToStr(FSubs[i].LastDeliveredUnix));
    Result := VdbEventSaveFile(FSubsPath, sl, FLastErr);
  finally
    sl.Free;
  end;
end;

function TVdbEventStore.Publish(const AChannel, APayload: string;
  ANowUnix: Int64; out ASeq: Int64; out AErr: string): Boolean;
var
  ch: string;
  ev: TVdbEvent;
  n: Integer;
begin
  Result := False;
  ASeq := 0;
  AErr := '';
  ch := Trim(AChannel);
  if ch = '' then
  begin
    AErr := 'kanal bos olamaz';
    Exit;
  end;
  if Length(ch) > VDB_EV_MAX_CHANNEL then
  begin
    AErr := Format('kanal adi en fazla %d karakter olabilir', [VDB_EV_MAX_CHANNEL]);
    Exit;
  end;
  if Length(APayload) > VDB_EV_MAX_PAYLOAD then
  begin
    AErr := Format('olay yuku en fazla %d karakter olabilir', [VDB_EV_MAX_PAYLOAD]);
    Exit;
  end;
  if Length(FEvents) >= VDB_EVENTS_MAX then
  begin
    { Fail-closed: sessizce eski olayi dusurmek "kayip" demektir. }
    AErr := Format('olay gunlugu dolu (%d olay): en eski olay silinmedi, ' +
      'yeni olay REDDEDILDI', [VDB_EVENTS_MAX]);
    Exit;
  end;

  ev.Seq := FNextSeq;
  ev.Channel := ch;
  ev.Payload := APayload;
  ev.PublishedUnix := ANowUnix;

  n := Length(FEvents);
  SetLength(FEvents, n + 1);
  FEvents[n] := ev;
  Inc(FNextSeq);
  if not SaveEvents then
  begin
    { Bellek/disk uyusmazligi birakma: eklenen olayi geri al. }
    SetLength(FEvents, n);
    Dec(FNextSeq);
    AErr := 'olay gunlugu yazilamadi: ' + FLastErr;
    Exit;
  end;
  ASeq := ev.Seq;
  Result := True;
end;

function TVdbEventStore.Subscribe(const AName, AChannel: string;
  ANowUnix: Int64; out AErr: string): Boolean;
var
  nm, ch: string;
  sb: TVdbSubscription;
begin
  Result := False;
  AErr := '';
  nm := Trim(AName);
  ch := Trim(AChannel);
  if nm = '' then
  begin
    AErr := 'abonelik adi bos olamaz';
    Exit;
  end;
  if Length(nm) > VDB_EV_MAX_SUBNAME then
  begin
    AErr := Format('abonelik adi en fazla %d karakter olabilir', [VDB_EV_MAX_SUBNAME]);
    Exit;
  end;
  if ch = '' then
  begin
    AErr := 'kanal bos olamaz';
    Exit;
  end;
  if Length(ch) > VDB_EV_MAX_CHANNEL then
  begin
    AErr := Format('kanal adi en fazla %d karakter olabilir', [VDB_EV_MAX_CHANNEL]);
    Exit;
  end;
  if IndexOfSub(nm) >= 0 then
  begin
    AErr := Format('"%s" adli abonelik zaten var', [nm]);
    Exit;
  end;

  sb.Name := nm;
  sb.Channel := ch;
  { Gecmis olaylar teslim edilmez: imlec = su anki son seq. }
  sb.Cursor := FNextSeq - 1;
  sb.CreatedUnix := ANowUnix;
  sb.Delivered := 0;
  sb.LastDeliveredUnix := 0;

  SetLength(FSubs, Length(FSubs) + 1);
  FSubs[High(FSubs)] := sb;
  if not SaveSubs then
  begin
    SetLength(FSubs, Length(FSubs) - 1);
    AErr := 'abonelik defteri yazilamadi: ' + FLastErr;
    Exit;
  end;
  Result := True;
end;

function TVdbEventStore.Unsubscribe(const AName: string): Boolean;
var
  i, k: Integer;
begin
  Result := False;
  FLastErr := '';
  i := IndexOfSub(AName);
  if i < 0 then Exit;
  for k := i to High(FSubs) - 1 do
    FSubs[k] := FSubs[k + 1];
  SetLength(FSubs, Length(FSubs) - 1);
  if not SaveSubs then
  begin
    FLastErr := 'abonelik defteri yazilamadi: ' + FLastErr;
    Exit(False);
  end;
  Result := True;
end;

function TVdbEventStore.Poll(const AName: string; ALimit: Integer;
  ANowUnix: Int64; out AEvents: TVdbEventArray; out ACursor: Int64;
  out AErr: string): Boolean;
var
  si, i, cnt, oldDelivered: Integer;
  oldCursor, oldLast: Int64;
  take: TVdbEventArray;
  newCursor: Int64;
begin
  Result := False;
  AErr := '';
  SetLength(AEvents, 0);
  ACursor := 0;
  if ALimit <= 0 then
  begin
    AErr := 'limit pozitif olmali';
    Exit;
  end;
  si := IndexOfSub(AName);
  if si < 0 then
  begin
    AErr := 'abonelik bulunamadi: ' + AName;
    Exit;
  end;

  oldCursor := FSubs[si].Cursor;
  newCursor := oldCursor;
  cnt := 0;
  SetLength(take, 0);
  for i := 0 to High(FEvents) do
  begin
    if cnt >= ALimit then Break;
    if FEvents[i].Seq <= oldCursor then Continue;
    if not SameText(FEvents[i].Channel, FSubs[si].Channel) then Continue;
    SetLength(take, cnt + 1);
    take[cnt] := FEvents[i];
    newCursor := FEvents[i].Seq;
    Inc(cnt);
  end;

  if cnt = 0 then
  begin
    { Teslim edilecek yeni olay yok: imlec/dosya degismez. }
    ACursor := oldCursor;
    Result := True;
    Exit;
  end;

  oldDelivered := FSubs[si].Delivered;
  oldLast := FSubs[si].LastDeliveredUnix;
  FSubs[si].Cursor := newCursor;
  FSubs[si].Delivered := oldDelivered + cnt;
  FSubs[si].LastDeliveredUnix := ANowUnix;
  if not SaveSubs then
  begin
    { Imlec ilerletilemedi: satirlari teslim edilmis saymak YANLIS olurdu. }
    FSubs[si].Cursor := oldCursor;
    FSubs[si].Delivered := oldDelivered;
    FSubs[si].LastDeliveredUnix := oldLast;
    AErr := 'abonelik defteri yazilamadi: ' + FLastErr;
    Exit;
  end;

  AEvents := take;
  ACursor := newCursor;
  Result := True;
end;

end.
