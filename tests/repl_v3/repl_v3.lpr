program repl_v3;
{ SKILL13 KAPISI - V3 MANTIKSAL REPLIKASYON VERI BUTUNLUGU.

  Gruplar:
    A temel replikasyon (taban + 1000+ grup, anahtar/deger esitligi)
    B sira/bosluk/tekrar/eski devir
    C bozulma/saldiri (kesik, DataLen, tur, fazla bayt, taban yolu)
    D es zamanlilik (2 is parcacigi, 2 OS sureci, START/STOP, PUMP/DROP)
    E cokme/kurtarma (slot konumu geri alinmis gibi)
    F standby yazma yasagi (SQL INSERT/UPDATE/DELETE/DDL/COPY)
    G sifreleme (degisim gunlugu + tasima, canary, yanlis anahtar, bit flip)

  Her kontrol ayri PASS/FAIL verir. SKIP/NOTRUN PASS sayilmaz.
  Beklemeler sinirlidir ve yarisi "cozmek" icin degil, kilit/try vermek
  icindir; basari bekleme suresine bagli degildir. }

{$mode delphi}{$H+}
{$IFDEF UNIX}{$DEFINE USE_CTHREADS}{$ENDIF}

uses
  {$IFDEF UNIX}cthreads, BaseUnix,{$ENDIF}
  {$IFDEF WINDOWS}Windows,{$ENDIF}
  SysUtils, Classes, Process,
  VDbBackendApi, VDbBackendV3, VDbReplV3, VDbChangeLog, VDbCrc32,
  VDbCryptoCore, VDbTable, VDbSql;

const
  SLOT = 's1';
  CANARY = 'CANARY-PLAINTEXT-MUST-NOT-APPEAR-1234567890';

var
  GPass, GFail, GNotRun: Integer;
  GRoot: string;
  GKey: TBytes;
  GSq: TVSql;
  GTb: TVTableDb;

procedure Chk(const AName: string; AOk: Boolean; const ADetail: string);
begin
  if AOk then
  begin
    Inc(GPass);
    WriteLn('PASS ', AName, ' - ', ADetail);
  end
  else
  begin
    Inc(GFail);
    WriteLn('FAIL ', AName, ' - ', ADetail);
  end;
  Flush(Output);
end;

procedure NotRun(const AName, AWhy: string);
begin
  Inc(GNotRun);
  WriteLn('NOTRUN ', AName, ' - ', AWhy);
  Flush(Output);
end;

{ Windows junction/symlink veya Unix symlink: hedefe INMEDEN yalniz
  baglanti kaydini kaldirmak gerekir; aksi halde WipeDir hedef agaci
  siler ya da baglanti hic silinmez (sonraki kosu "dosya var" ile duser). }
function IsLinkAttr(A: Integer): Boolean;
begin
{$IFDEF WINDOWS}
  Result := (A and $400) <> 0;
{$ELSE}
  Result := (A and faSymLink) <> 0;
{$ENDIF}
end;

procedure WipeDir(const ADir: string);
var
  sr: TSearchRec;
  d: string;
begin
  if not DirectoryExists(ADir) then Exit;
  d := IncludeTrailingPathDelimiter(ADir);
  if FindFirst(d + '*', faAnyFile, sr) = 0 then
  begin
    repeat
      if (sr.Name <> '.') and (sr.Name <> '..') then
      begin
        if (sr.Attr and faDirectory) <> 0 then
        begin
          if IsLinkAttr(sr.Attr) then
          begin
            {$IFDEF WINDOWS}
            RemoveDir(d + sr.Name);
            {$ELSE}
            fpUnlink(d + sr.Name);
            {$ENDIF}
          end
          else
            WipeDir(d + sr.Name);
        end
        else
          SysUtils.DeleteFile(d + sr.Name);
      end;
    until FindNext(sr) <> 0;
    FindClose(sr);
  end;
  RemoveDir(ADir);
end;

function BytesOf(const S: string): TBytes;
begin
  SetLength(Result, Length(S));
  if Length(S) > 0 then
    Move(S[1], Result[0], Length(S));
end;

function StrOf(const B: TBytes): string;
begin
  SetLength(Result, Length(B));
  if Length(B) > 0 then
    Move(B[0], Result[1], Length(B));
end;

function ReadWhole(const APath: string): TBytes;
var
  f: TFileStream;
begin
  Result := nil;
  f := TFileStream.Create(APath, fmOpenRead or fmShareDenyNone);
  try
    SetLength(Result, f.Size);
    if f.Size > 0 then
      f.ReadBuffer(Result[0], f.Size);
  finally
    f.Free;
  end;
end;

procedure WriteWhole(const APath: string; const AData: TBytes);
var
  f: TFileStream;
begin
  ForceDirectories(ExtractFileDir(APath));
  f := TFileStream.Create(APath, fmCreate);
  try
    if Length(AData) > 0 then
      f.WriteBuffer(AData[0], Length(AData));
  finally
    f.Free;
  end;
end;

{ Tasinabilir kopyalama: Windows CopyFile yalniz Windows birimidir; WSL fpc
  (Linux) derlemesinde bulunmaz. Icerigi bayt bayt aktarir. }
function CopyWhole(const ASrc, ADst: string): Boolean;
begin
  try
    WriteWhole(ADst, ReadWhole(ASrc));
    Result := FileExists(ADst);
  except
    Result := False;
  end;
end;

function HostNameOf: string;
{$IFDEF WINDOWS}
var
  buf: array[0..MAX_COMPUTERNAME_LENGTH + 1] of Char;
  n: DWORD;
begin
  n := SizeOf(buf);
  Result := '';
  if Windows.GetComputerName(PChar(@buf[0]), n) then
    Result := string(AnsiString(PAnsiChar(@buf[0])));
end;
{$ELSE}
var
  u: utsname;
begin
  Result := '';
  FillChar(u, SizeOf(u), 0);
  if fpUname(u) = 0 then
    Result := string(AnsiString(PAnsiChar(@u.nodename[0])));
end;
{$ENDIF}

{ Kilit dizinini, sahibi APid olan (olu ya da canli) bir surec birakmis
  gibi kur. Bicim: "<pid> <ms> <makine adi>". }
procedure WriteStaleLock(const ALockDir: string; APid: LongWord);
begin
  ForceDirectories(ALockDir);
  WriteWhole(IncludeTrailingPathDelimiter(ALockDir) + 'owner.txt',
    BytesOf(IntToStr(APid) + ' 1 ' + HostNameOf + LineEnding));
end;

{ SK19-09: baslangic kimligi alaniyla (4. alan) kilit kur. Bos kimlik
  Windows'ta normaldir; Linux'ta PID yeniden kullanimi testi icin dolu. }
procedure WriteStaleLockTok(const ALockDir: string; APid: LongWord;
  const AToken: string);
begin
  ForceDirectories(ALockDir);
  WriteWhole(IncludeTrailingPathDelimiter(ALockDir) + 'owner.txt',
    BytesOf(IntToStr(APid) + ' 1 ' + HostNameOf + ' ' + AToken + LineEnding));
end;

procedure PutU32(var B: TBytes; P: Integer; V: LongWord);
begin
  B[P] := Byte(V and $FF);
  B[P + 1] := Byte((V shr 8) and $FF);
  B[P + 2] := Byte((V shr 16) and $FF);
  B[P + 3] := Byte((V shr 24) and $FF);
end;

function GetU32(const B: TBytes; P: Integer): LongWord;
begin
  Result := LongWord(B[P]) or (LongWord(B[P + 1]) shl 8) or
    (LongWord(B[P + 2]) shl 16) or (LongWord(B[P + 3]) shl 24);
end;

procedure PutI64(var B: TBytes; P: Integer; V: Int64);
var
  q: QWord;
  i: Integer;
begin
  q := QWord(V);
  for i := 0 to 7 do
    B[P + i] := Byte((q shr (8 * i)) and $FF);
end;

function GetI64(const B: TBytes; P: Integer): Int64;
var
  q: QWord;
  i: Integer;
begin
  q := 0;
  for i := 0 to 7 do
    q := q or (QWord(B[P + i]) shl (8 * i));
  Result := Int64(q);
end;

{ Durum dosyasini (slot) oku: last_seq / epoch / role. }
function SlotFileOf(ABe: IVdbBackend; const AName: string): string;
begin
  Result := IncludeTrailingPathDelimiter(VdbReplSlotDir(ABe.FilePath)) +
    AName + '.slot';
end;

function SlotValue(const APath, AKey: string): string;
var
  L: TStringList;
begin
  Result := '';
  if not FileExists(APath) then Exit;
  L := TStringList.Create;
  try
    L.LoadFromFile(APath);
    Result := L.Values[AKey];
  finally
    L.Free;
  end;
end;

procedure SlotSet(const APath, AKey, AValue: string);
var
  L: TStringList;
begin
  L := TStringList.Create;
  try
    L.LoadFromFile(APath);
    L.Values[AKey] := AValue;
    L.SaveToFile(APath);
  finally
    L.Free;
  end;
end;

function TransportDir(const APath, AName: string): string;
begin
  Result := IncludeTrailingPathDelimiter(APath) + AName;
end;

function GroupPath(const ADir: string; ASeq: Int64): string;
begin
  Result := IncludeTrailingPathDelimiter(ADir) + 'g-' +
    Format('%.20d', [ASeq]) + '.vrgp';
end;

{ Tasima dosyalarini sirala (adi = seq). }
function ListGroups(const ADir: string): TStringList;
var
  sr: TSearchRec;
begin
  Result := TStringList.Create;
  Result.Sorted := True;
  if not DirectoryExists(ADir) then Exit;
  if FindFirst(IncludeTrailingPathDelimiter(ADir) + 'g-*.vrgp',
    faAnyFile, sr) = 0 then
  begin
    repeat
      if (sr.Attr and faDirectory) = 0 then
        Result.Add(sr.Name);
    until FindNext(sr) <> 0;
    FindClose(sr);
  end;
end;

function SeqOfName(const AName: string): Int64;
begin
  Result := StrToInt64Def(Copy(AName, 3, Length(AName) - 7), -1);
end;

{ Tek v1 tasima dosyasi uret (baslik CRC'si dahil). }
procedure CraftV1(const APath: string; ASeq: Int64; AKind, AFlags,
  AGen: LongWord; const AData: TBytes; const ABaseName: string;
  AEpoch: QWord);
var
  h, all: TBytes;
  nb, dl: Integer;
  crc: LongWord;
begin
  dl := Length(AData);
  nb := Length(ABaseName);
  SetLength(h, VDBREPL_HDR);
  FillChar(h[0], VDBREPL_HDR, 0);
  PutU32(h, 0, VDBREPL_MAGIC);
  PutU32(h, 4, VDBREPL_VER);
  PutI64(h, 8, ASeq);
  PutI64(h, 16, 1000);
  PutU32(h, 24, AKind);
  PutU32(h, 28, AFlags);
  PutU32(h, 32, AGen);
  PutU32(h, 36, LongWord(dl));
  if dl > 0 then
    crc := VDbCrc32OfBytes(AData, dl)
  else
    crc := 0;
  PutU32(h, 40, crc);
  PutU32(h, 44, LongWord(nb));
  PutI64(h, 52, Int64(AEpoch));
  crc := VDbCrc32OfBytes(h, 48);
  PutU32(h, 48, crc);
  SetLength(all, VDBREPL_HDR + dl + nb);
  Move(h[0], all[0], VDBREPL_HDR);
  if dl > 0 then Move(AData[0], all[VDBREPL_HDR], dl);
  if nb > 0 then Move(ABaseName[1], all[VDBREPL_HDR + dl], nb);
  WriteWhole(APath, all);
end;

procedure FixHeaderCrc(var AData: TBytes);
var
  crc: LongWord;
begin
  { v3: cekirdek CRC + kimlik blogu CRC'si birlikte onarilir; aksi halde
    testin hedefledigi alan-dogrulama hatasina hic ulasilamazdi. }
  PutU32(AData, 48, VDbCrc32OfBytes(AData, 48));
  PutU32(AData, VDBREPL_ID_CRC, 0);
  crc := VDbCrc32OfBytes(AData, VDBREPL_HDR_ID);
  PutU32(AData, VDBREPL_ID_CRC, crc);
end;

{ Tek v3 (kimlik bagli) tasima dosyasi uret. }
procedure CraftV3(const APath: string; ASeq: Int64; AKind, AFlags,
  AGen: LongWord; const AData: TBytes; const ABaseName: string;
  AEpoch: QWord; ADbId: QWord; const ASlot: string);
var
  h, all: TBytes;
  nb, dl, sl: Integer;
  crc: LongWord;
begin
  dl := Length(AData);
  nb := Length(ABaseName);
  sl := Length(ASlot);
  SetLength(h, VDBREPL_HDR_ID);
  FillChar(h[0], VDBREPL_HDR_ID, 0);
  PutU32(h, 0, VDBREPL_MAGIC);
  PutU32(h, 4, VDBREPL_VER_ID);
  PutI64(h, 8, ASeq);
  PutI64(h, 16, 1000);
  PutU32(h, 24, AKind);
  PutU32(h, 28, AFlags);
  PutU32(h, 32, AGen);
  PutU32(h, 36, LongWord(dl));
  if dl > 0 then
    crc := VDbCrc32OfBytes(AData, dl)
  else
    crc := 0;
  PutU32(h, 40, crc);
  PutU32(h, 44, LongWord(nb));
  PutI64(h, 52, Int64(AEpoch));
  crc := VDbCrc32OfBytes(h, 48);
  PutU32(h, 48, crc);
  PutI64(h, VDBREPL_ID_DBID, Int64(ADbId));
  PutU32(h, VDBREPL_ID_SLOTLEN, LongWord(sl));
  if sl > 0 then Move(ASlot[1], h[VDBREPL_ID_SLOT], sl);
  PutU32(h, VDBREPL_ID_CRC, 0);
  crc := VDbCrc32OfBytes(h, VDBREPL_HDR_ID);
  PutU32(h, VDBREPL_ID_CRC, crc);
  SetLength(all, VDBREPL_HDR_ID + dl + nb);
  Move(h[0], all[0], VDBREPL_HDR_ID);
  if dl > 0 then Move(AData[0], all[VDBREPL_HDR_ID], dl);
  if nb > 0 then Move(ABaseName[1], all[VDBREPL_HDR_ID + dl], nb);
  WriteWhole(APath, all);
end;

function BytesContains(const AHay, ANeedle: TBytes): Boolean;
var
  i, j: Integer;
begin
  Result := False;
  if Length(ANeedle) = 0 then Exit;
  for i := 0 to Length(AHay) - Length(ANeedle) do
  begin
    j := 0;
    while (j < Length(ANeedle)) and (AHay[i + j] = ANeedle[j]) do Inc(j);
    if j = Length(ANeedle) then Exit(True);
  end;
end;

function DirContainsBytes(const ADir: string; const ANeedle: TBytes;
  out AHit: string): Boolean;
var
  sr: TSearchRec;
  d: string;
begin
  Result := False;
  AHit := '';
  if not DirectoryExists(ADir) then Exit;
  d := IncludeTrailingPathDelimiter(ADir);
  if FindFirst(d + '*', faAnyFile, sr) = 0 then
  begin
    repeat
      if (sr.Name = '.') or (sr.Name = '..') then Continue;
      if (sr.Attr and faDirectory) <> 0 then
      begin
        if DirContainsBytes(d + sr.Name, ANeedle, AHit) then
        begin
          Result := True;
          Exit;
        end;
      end
      else if (sr.Size > 0) and BytesContains(ReadWhole(d + sr.Name), ANeedle) then
      begin
        AHit := d + sr.Name;
        Result := True;
        Exit;
      end;
    until FindNext(sr) <> 0;
    FindClose(sr);
  end;
end;

function OpenPlain(const APath: string; ABusy: Integer): TVdbBackendV3;
begin
  Result := TVdbBackendV3.Create(APath, True, 512, ABusy);
end;

function OpenEnc(const APath: string; ABusy: Integer): TVdbBackendV3;
begin
  Result := TVdbBackendV3.CreateWithKey(APath, GKey, True, 512, ABusy);
end;

function OpenRetry(const APath: string; AEnc: Boolean; ABusy: Integer): TVdbBackendV3;
var
  i: Integer;
begin
  Result := nil;
  for i := 1 to 200 do
  begin
    try
      if AEnc then
        Result := OpenEnc(APath, ABusy)
      else
        Result := OpenPlain(APath, ABusy);
      Exit;
    except
      on E: Exception do
      begin
        Result := nil;
        if i = 200 then raise;
        Sleep(50);
      end;
    end;
  end;
end;

{ PUMP dongusu: hata yok ve is yok olana kadar. }
function PumpAll(ABe: IVdbBackend; AMax: Integer; out ATotal: Int64;
  out ABaseInstalled: Boolean; out AErr: string): Boolean;
var
  i, idle: Integer;
  n: Int64;
  bi: Boolean;
  msg: string;
begin
  ATotal := 0;
  ABaseInstalled := False;
  AErr := '';
  idle := 0;
  Result := False;
  for i := 1 to AMax do
  begin
    if not VdbReplPump(ABe, n, bi, msg) then
    begin
      AErr := msg;
      Exit;
    end;
    if bi then ABaseInstalled := True;
    Inc(ATotal, n);
    if n = 0 then
    begin
      Inc(idle);
      if idle >= 2 then
      begin
        Result := True;
        Exit;
      end;
    end
    else
      idle := 0;
  end;
  AErr := 'PUMP dongusu ust siniri asildi (is bitmedi)';
end;

{ --- A: temel replikasyon ------------------------------------------------ }

procedure RunA;
var
  dir, pdb, sdb, ship, msg, err, v: string;
  bp, bs: IVdbBackend;
  ok, baseInst: Boolean;
  i, cnt: Integer;
  total: Int64;
  keysP, keysS: TQWordArray;
  valsP, valsS: TValArray;
  rep: string;
  same: Boolean;
  tmp: TBytes;
begin
  dir := GRoot + 'a';
  WipeDir(dir);
  ForceDirectories(dir);
  pdb := dir + PathDelim + 'p.odb';
  sdb := dir + PathDelim + 's.odb';
  ship := dir + PathDelim + 'ship';
  bp := nil;
  bs := nil;
  try
    bp := OpenPlain(pdb, 0);
    (bp as TVdbBackendV3).EnableChangeLog(True);
    Chk('a0_changelog_acik', bp.ReplSupported, bp.LogStatus);
    { Her Put ayri bir commit: her biri kendi ChangeLog grubunu uretir
      (bir grup = bir commit; seq grup basina 1 artar). }
    for i := 1 to 1200 do
    begin
      bp.Put(1000 + i, BytesOf(Format('v%d', [i])));
      bp.Flush;
    end;
    ok := VdbReplStart(bp, True, SLOT, ship, msg);
    Chk('a1_primary_start', ok, msg);
    if not ok then Exit;
    ok := PumpAll(bp, 30, total, baseInst, err);
    Chk('a2_primary_ship', ok and (total >= 1201),
      Format('shipped=%d err=%s', [total, err]));
    if not ok then Exit;

    bs := OpenPlain(sdb, 0);
    (bs as TVdbBackendV3).EnableChangeLog(True);
    ok := VdbReplStart(bs, False, SLOT, ship, msg);
    Chk('a3_standby_start', ok, msg);
    if not ok then Exit;
    ok := PumpAll(bs, 40, total, baseInst, err);
    Chk('a4_standby_apply', ok, Format('applied=%d err=%s', [total, err]));
    Chk('a5_taban_kuruldu', baseInst, 'taban imaji RESTORE edildi');
    if not ok then Exit;

    bp.ScanAll(keysP, valsP);
    bs.ScanAll(keysS, valsS);
    same := Length(keysP) = Length(keysS);
    if same then
      for i := 0 to High(keysP) do
        if (keysP[i] <> keysS[i]) or (StrOf(valsP[i]) <> StrOf(valsS[i])) then
        begin
          same := False;
          Break;
        end;
    Chk('a6_anahtar_deger_esit', same,
      Format('primary=%d standby=%d', [Length(keysP), Length(keysS)]));
    v := '';
    if bs.Get(1000 + 777, tmp) then
      v := 'ok';
    Chk('a7_ornek_satir', v = 'ok', 'anahtar 1777 standby''de');

    Chk('a8_primary_verify', bp.Verify(rep), rep);
    Chk('a9_standby_verify', bs.Verify(rep), rep);
  finally
    bs := nil;
    bp := nil;
  end;

  { Reopen: kume ve deger ayni kalmali. }
  bp := nil;
  bs := nil;
  try
    bp := OpenPlain(pdb, 0);
    bs := OpenPlain(sdb, 0);
    cnt := bp.Count;
    ok := (cnt = 1200) and (bs.Count = 1200);
    Chk('a10_reopen_sayim', ok,
      Format('primary=%d standby=%d', [bp.Count, bs.Count]));
    keysP := nil; valsP := nil; keysS := nil; valsS := nil;
    bp.ScanAll(keysP, valsP);
    bs.ScanAll(keysS, valsS);
    same := Length(keysP) = Length(keysS);
    if same then
      for i := 0 to High(keysP) do
        if (keysP[i] <> keysS[i]) or (StrOf(valsP[i]) <> StrOf(valsS[i])) then
        begin
          same := False;
          Break;
        end;
    Chk('a11_reopen_esit', same, 'reopen sonrasi kumeler esit');
  finally
    bs := nil;
    bp := nil;
  end;
end;

{ --- B: sira / bosluk / tekrar / devir ----------------------------------- }

procedure RunB;
var
  dir, pdb, sdb, ship, msg, err, slotPath, saved, v: string;
  bp, bs: IVdbBackend;
  ok, baseInst: Boolean;
  i, cnt: Integer;
  total: Int64;
  files: TStringList;
  data: TBytes;
  tmp: TBytes;
  seqGap, lastSeq: Int64;
begin
  dir := GRoot + 'b';
  WipeDir(dir);
  ForceDirectories(dir);
  pdb := dir + PathDelim + 'p.odb';
  sdb := dir + PathDelim + 's.odb';
  ship := dir + PathDelim + 'ship';
  bp := nil;
  bs := nil;
  files := nil;
  try
    bp := OpenPlain(pdb, 0);
    (bp as TVdbBackendV3).EnableChangeLog(True);
    for i := 1 to 20 do
    begin
      bp.Put(2000 + i, BytesOf(Format('b%d', [i])));
      bp.Flush;
    end;
    ok := VdbReplStart(bp, True, SLOT, ship, msg);
    Chk('b1_primary_start', ok, msg);
    if not ok then Exit;
    ok := PumpAll(bp, 20, total, baseInst, err);
    Chk('b2_ship', ok and (total >= 21), Format('%d err=%s', [total, err]));
    if not ok then Exit;

    bs := OpenPlain(sdb, 0);
    (bs as TVdbBackendV3).EnableChangeLog(True);
    ok := VdbReplStart(bs, False, SLOT, ship, msg);
    Chk('b3_standby_start', ok, msg);
    if not ok then Exit;

    files := ListGroups(TransportDir(ship, SLOT));
    { Dosya 0 = taban (seq 1), 1.. = veri. Ortadan bir dosyayi al. }
    if files.Count < 8 then
    begin
      Chk('b4_bosluk_hazirlik', False, Format('tasima dosyasi=%d', [files.Count]));
      Exit;
    end;
    seqGap := SeqOfName(files[4]);
    saved := dir + PathDelim + 'saved.vrgp';
    data := ReadWhole(IncludeTrailingPathDelimiter(TransportDir(ship, SLOT)) + files[4]);
    WriteWhole(saved, data);
    SysUtils.DeleteFile(IncludeTrailingPathDelimiter(TransportDir(ship, SLOT)) + files[4]);

    ok := VdbReplPump(bs, total, baseInst, err);
    Chk('b4_bosluk_reddedildi', (not ok) and (Pos('sirada bosluk', err) > 0),
      Format('ok=%s err=%s', [BoolToStr(ok, True), err]));
    slotPath := SlotFileOf(bs, SLOT);
    lastSeq := StrToInt64Def(SlotValue(slotPath, 'last_seq'), -1);
    Chk('b5_boslukta_atlama_yok', lastSeq = seqGap - 1,
      Format('last_seq=%d beklenen=%d', [lastSeq, seqGap - 1]));
    v := '';
    if bs.Get(2000 + 20, tmp) then v := 'var';
    Chk('b6_bosluk_sonrasi_uygulanmadi', v = '',
      'bosluktan sonraki satir standby''de yok');

    WriteWhole(IncludeTrailingPathDelimiter(TransportDir(ship, SLOT)) + files[4],
      ReadWhole(saved));
    ok := PumpAll(bs, 10, total, baseInst, err);
    Chk('b7_bosluk_onarildi', ok and (bs.Count = 20),
      Format('ok=%s cnt=%d err=%s', [BoolToStr(ok, True), bs.Count, err]));

    ok := VdbReplPump(bs, total, baseInst, err);
    Chk('b8_tekrar_yok_sayildi', ok and (total = 0),
      Format('ok=%s count=%d msg=%s', [BoolToStr(ok, True), total, err]));

    { Eski devir: v3 grupta epoch alani 0'dir; slot devri 1 olmus olmali. }
    slotPath := SlotFileOf(bs, SLOT);
    lastSeq := StrToInt64Def(SlotValue(slotPath, 'last_seq'), -1);
    CraftV3(GroupPath(TransportDir(ship, SLOT), lastSeq + 1), lastSeq + 1,
      0, 0, 0, BytesOf('x'), '', 0, VdbReplDbId(bp), SLOT);
    ok := VdbReplPump(bs, total, baseInst, err);
    Chk('b9_eski_devir_reddedildi', (not ok) and (Pos('eski replikasyon devri', err) > 0),
      Format('ok=%s err=%s', [BoolToStr(ok, True), err]));
    SysUtils.DeleteFile(GroupPath(TransportDir(ship, SLOT), lastSeq + 1));

    { Gelecek seq: LastSeq+2 (LastSeq+1 yok) -> bosluk. }
    CraftV3(GroupPath(TransportDir(ship, SLOT), lastSeq + 2), lastSeq + 2,
      0, 0, 0, BytesOf('x'), '', 1, VdbReplDbId(bp), SLOT);
    ok := VdbReplPump(bs, total, baseInst, err);
    Chk('b10_gelecek_seq_bosluk', (not ok) and (Pos('sirada bosluk', err) > 0),
      Format('ok=%s err=%s', [BoolToStr(ok, True), err]));
    SysUtils.DeleteFile(GroupPath(TransportDir(ship, SLOT), lastSeq + 2));

    { v3 kimlik baglama: yanlis DbId KABUL EDILMEZ. }
    CraftV3(GroupPath(TransportDir(ship, SLOT), lastSeq + 1), lastSeq + 1,
      0, 0, 0, BytesOf('x'), '', 1, VdbReplDbId(bp) + 1, SLOT);
    ok := VdbReplPump(bs, total, baseInst, err);
    Chk('b12_baska_db_reddedildi', (not ok) and
      (Pos('baska veritabanina ait', err) > 0),
      Format('ok=%s err=%s', [BoolToStr(ok, True), err]));
    SysUtils.DeleteFile(GroupPath(TransportDir(ship, SLOT), lastSeq + 1));

    { v3 kimlik baglama: yanlis slot adi KABUL EDILMEZ. }
    CraftV3(GroupPath(TransportDir(ship, SLOT), lastSeq + 1), lastSeq + 1,
      0, 0, 0, BytesOf('x'), '', 1, VdbReplDbId(bp), 'baska-slot');
    ok := VdbReplPump(bs, total, baseInst, err);
    Chk('b13_baska_slot_reddedildi', (not ok) and
      (Pos('baska slota ait', err) > 0),
      Format('ok=%s err=%s', [BoolToStr(ok, True), err]));
    SysUtils.DeleteFile(GroupPath(TransportDir(ship, SLOT), lastSeq + 1));

    { Surum politikasi: kimlik tasimayan v1 dosya ACIK hatayla reddedilir.
      Govde 400 bayt: dosya 384 baytlik v3 basligindan uzun olsun ki
      "cok kisa" degil "eski surum" dalina dusulsun. }
    CraftV1(GroupPath(TransportDir(ship, SLOT), lastSeq + 1), lastSeq + 1,
      0, 0, 0, BytesOf(StringOfChar('x', 400)), '', 1);
    ok := VdbReplPump(bs, total, baseInst, err);
    Chk('b14_v1_surum_reddedildi', (not ok) and
      (Pos('eski surum', err) > 0),
      Format('ok=%s err=%s', [BoolToStr(ok, True), err]));
    SysUtils.DeleteFile(GroupPath(TransportDir(ship, SLOT), lastSeq + 1));

    cnt := bs.Count;
    Chk('b11_son_durum', cnt = 20, Format('standby satir=%d', [cnt]));
  finally
    files.Free;
    bs := nil;
    bp := nil;
  end;
end;

{ --- C: bozulma / saldiri ------------------------------------------------- }

procedure RunC;
var
  dir, pdb, sdb, ship, msg, err, slotPath, tdir: string;
  bp, bs: IVdbBackend;
  ok, baseInst: Boolean;
  total: Int64;
  data, bad: TBytes;
  files: TStringList;
  realFile: string;
  k: Integer;
begin
  dir := GRoot + 'c';
  WipeDir(dir);
  ForceDirectories(dir);
  pdb := dir + PathDelim + 'p.odb';
  sdb := dir + PathDelim + 's.odb';
  ship := dir + PathDelim + 'ship';
  bp := nil;
  bs := nil;
  files := nil;
  try
    bp := OpenPlain(pdb, 0);
    (bp as TVdbBackendV3).EnableChangeLog(True);
    bp.Put(3001, BytesOf('c-deger'));
    bp.Flush;
    ok := VdbReplStart(bp, True, SLOT, ship, msg);
    Chk('c1_hazirlik_primary', ok, msg);
    if not ok then Exit;
    ok := PumpAll(bp, 10, total, baseInst, err);
    if not ok then
    begin
      Chk('c2_hazirlik_ship', False, err);
      Exit;
    end;
    files := ListGroups(TransportDir(ship, SLOT));
    if files.Count < 2 then
    begin
      Chk('c2_hazirlik_ship', False, 'veri grubu yok');
      Exit;
    end;
    realFile := dir + PathDelim + 'real.vrgp';
    data := ReadWhole(IncludeTrailingPathDelimiter(TransportDir(ship, SLOT)) + files[1]);
    WriteWhole(realFile, data);
    { Tasima dizinini bosalt: kontrol dosyalarini kendimiz yazacagiz. }
    for k := files.Count - 1 downto 0 do
      SysUtils.DeleteFile(IncludeTrailingPathDelimiter(TransportDir(ship, SLOT)) + files[k]);
    tdir := TransportDir(ship, SLOT);
    ForceDirectories(tdir);

    bs := OpenPlain(sdb, 0);
    (bs as TVdbBackendV3).EnableChangeLog(True);
    ok := VdbReplStart(bs, False, SLOT, ship, msg);
    Chk('c3_hazirlik_standby', ok, msg);
    if not ok then Exit;
    slotPath := SlotFileOf(bs, SLOT);

    { c5 once: LastSeq=0 gerekir (taban adi yolu). v3 kimlik bagli. }
    CraftV3(GroupPath(tdir, 1), 1, 1, 0, 1, nil, '..\..\evil.odb', 1,
      VdbReplDbId(bp), SLOT);
    ok := VdbReplPump(bs, total, baseInst, err);
    Chk('c5_taban_yolu_reddedildi', (not ok) and
      (Pos('guvensiz taban adi', err) > 0) and
      (not FileExists(dir + PathDelim + 'evil.odb')) and
      (not FileExists(ExtractFileDir(ExtractFileDir(dir)) + PathDelim + 'evil.odb')),
      Format('ok=%s err=%s evil=%s', [BoolToStr(ok, True), err,
        BoolToStr(FileExists(dir + PathDelim + 'evil.odb'), True)]));
    SysUtils.DeleteFile(GroupPath(tdir, 1));

    { c6: kesik dosya }
    bad := Copy(ReadWhole(realFile), 0, 50);
    WriteWhole(GroupPath(tdir, 1), bad);
    ok := VdbReplPump(bs, total, baseInst, err);
    Chk('c6_kesik_reddedildi', (not ok) and (Pos('cok kisa', err) > 0),
      Format('err=%s', [err]));
    SysUtils.DeleteFile(GroupPath(tdir, 1));

    { c7: DataLen=High(LongWord), baslik CRC gecerli }
    bad := Copy(ReadWhole(realFile), 0, Length(ReadWhole(realFile)));
    PutI64(bad, 8, 1);
    PutU32(bad, 36, High(LongWord));
    FixHeaderCrc(bad);
    WriteWhole(GroupPath(tdir, 1), bad);
    ok := VdbReplPump(bs, total, baseInst, err);
    Chk('c7_dev_govde_reddedildi', (not ok) and
      (Pos('gecersiz govde uzunlugu', err) > 0),
      Format('err=%s', [err]));
    SysUtils.DeleteFile(GroupPath(tdir, 1));

    { c8: bilinmeyen tur }
    bad := Copy(ReadWhole(realFile), 0, Length(ReadWhole(realFile)));
    PutI64(bad, 8, 1);
    PutU32(bad, 24, 7);
    FixHeaderCrc(bad);
    WriteWhole(GroupPath(tdir, 1), bad);
    ok := VdbReplPump(bs, total, baseInst, err);
    Chk('c8_bilinmeyen_tur_reddedildi', (not ok) and
      (Pos('bilinmeyen tur', err) > 0),
      Format('err=%s', [err]));
    SysUtils.DeleteFile(GroupPath(tdir, 1));

    { c9: sona fazladan bayt }
    bad := ReadWhole(realFile);
    SetLength(bad, Length(bad) + 1);
    bad[High(bad)] := $AA;
    PutI64(bad, 8, 1);
    FixHeaderCrc(bad);
    WriteWhole(GroupPath(tdir, 1), bad);
    ok := VdbReplPump(bs, total, baseInst, err);
    Chk('c9_fazla_bayt_reddedildi', (not ok) and
      (Pos('boyutu tutmuyor', err) > 0),
      Format('err=%s', [err]));
    SysUtils.DeleteFile(GroupPath(tdir, 1));

    { c10: baslik CRC bozuk }
    bad := Copy(ReadWhole(realFile), 0, Length(ReadWhole(realFile)));
    PutI64(bad, 8, 1);
    bad[48] := bad[48] xor $FF;
    WriteWhole(GroupPath(tdir, 1), bad);
    ok := VdbReplPump(bs, total, baseInst, err);
    Chk('c10_baslik_crc_reddedildi', (not ok) and
      (Pos('baslik crc', err) > 0),
      Format('err=%s', [err]));
    SysUtils.DeleteFile(GroupPath(tdir, 1));

    Chk('c11_standby_etkilenmedi', bs.Count = 0,
      Format('standby satir=%d (0 bekleniyor)', [bs.Count]));
  finally
    files.Free;
    bs := nil;
    bp := nil;
  end;
end;

{ --- D: es zamanlilik ----------------------------------------------------- }

type
  TPumpThread = class(TThread)
  public
    Be: IVdbBackend;
    Ok: Boolean;
    Count: Int64;
    Busy: Integer;
    Msg: string;
    Pumps: Integer;
    procedure Execute; override;
  end;

procedure TPumpThread.Execute;
var
  i: Integer;
  n: Int64;
  bi: Boolean;
  m: string;
begin
  Ok := True;
  Count := 0;
  Busy := 0;
  Msg := '';
  for i := 1 to Pumps do
  begin
    try
      if not VdbReplPump(Be, n, bi, m) then
      begin
        { Kilit bekleme suresi SINIRLIDIR (5000 ms). Yavas dosya
          sisteminde (or. 9p/WSL, yogun yedek birikimi) kardes PUMP
          kilidi bu sure icinde alamaz ve "kilidi zaman asimi" doner.
          Bu bir yaris/corruption degil, kilit sozlesmesinin acik
          sonucudur: veri butunlugu d3'te tam olarak denetlenir.
          Yalnizca BU mesaj mesru sayilir; baska hata testi dusurur. }
        if Pos('kilidi zaman asimi', m) > 0 then
        begin
          Inc(Busy);
          Continue;
        end;
        Ok := False;
        Msg := m;
        Exit;
      end;
      Inc(Count, n);
      if n = 0 then Break;
    except
      on E: Exception do
      begin
        Ok := False;
        Msg := E.ClassName + ': ' + E.Message;
        Exit;
      end;
    end;
  end;
end;

type
  TStartStopThread = class(TThread)
  public
    Be: IVdbBackend;
    DoStart: Boolean;
    Ok: Boolean;
    Msg: string;
    procedure Execute; override;
  end;

procedure TStartStopThread.Execute;
var
  m: string;
  b: Boolean;
begin
  try
    if DoStart then
      b := VdbReplStart(Be, True, 'race', GRoot + 'd' + PathDelim + 'ship', m)
    else
      b := VdbReplStop(Be, m);
    Ok := b;
    Msg := m;
  except
    on E: Exception do
    begin
      Ok := False;
      Msg := E.ClassName + ': ' + E.Message;
    end;
  end;
end;

procedure RunD;
var
  dir, pdb, ship, msg: string;
  bp: IVdbBackend;
  i, cnt: Integer;
  ok, baseInst: Boolean;
  total: Int64;
  err, slotPath: string;
  t1, t2: TPumpThread;
  ts1, ts2: TStartStopThread;
  arr: TVdbReplSlotArray;
  child1, child2: TProcess;
  files: TStringList;
begin
  dir := GRoot + 'd';
  WipeDir(dir);
  ForceDirectories(dir);
  pdb := dir + PathDelim + 'p.odb';
  ship := dir + PathDelim + 'ship';
  bp := nil;

  { d1/d2: iki is parcacigi ayni slotu PUMP eder. }
  try
    bp := OpenPlain(pdb, 0);
    (bp as TVdbBackendV3).EnableChangeLog(True);
    for i := 1 to 600 do
    begin
      bp.Put(4000 + i, BytesOf(Format('d%d', [i])));
      bp.Flush;
    end;
    ok := VdbReplStart(bp, True, SLOT, ship, msg);
    Chk('d1_primary_start', ok, msg);
    if not ok then Exit;
    t1 := TPumpThread.Create(True);
    t2 := TPumpThread.Create(True);
    try
      t1.Be := bp;
      t1.Pumps := 30;
      t2.Be := bp;
      t2.Pumps := 30;
      t1.Start;
      t2.Start;
      t1.WaitFor;
      t2.WaitFor;
      Chk('d2_iki_thread_pump', t1.Ok and t2.Ok,
        Format('t1=%s[%s busy=%d] t2=%s[%s busy=%d]',
          [BoolToStr(t1.Ok, True), t1.Msg, t1.Busy,
           BoolToStr(t2.Ok, True), t2.Msg, t2.Busy]));
    finally
      t1.Free;
      t2.Free;
    end;
    slotPath := SlotFileOf(bp, SLOT);
    cnt := StrToIntDef(SlotValue(slotPath, 'last_seq'), -1);
    { Iki is parcacigi da 30 kez PUMP etti: tum gruplar TAM BIR KEZ
      tasinmali; slot.last_seq tasima dosyalariyla birebir tutmali. }
    files := ListGroups(TransportDir(ship, SLOT));
    try
      ok := (cnt = files.Count) and (cnt >= 601);
      if ok then
        for i := 0 to files.Count - 1 do
          if SeqOfName(files[i]) <> i + 1 then ok := False;
      Chk('d3_slot_tut-arli', ok,
        Format('last_seq=%d dosya=%d (>=601, bosluksuz)', [cnt, files.Count]));
    finally
      files.Free;
    end;
    arr := VdbReplList(bp);
    ok := (Length(arr) = 1) and (arr[0].Role = vrrPrimary);
    Chk('d4_tek_etkin_slot', ok, Format('slot=%d', [Length(arr)]));
    ok := VdbReplStop(bp, msg);
    Chk('d5_stop', ok, msg);
    ok := VdbReplDrop(bp, SLOT, msg);
    Chk('d6_drop', ok, msg);
  finally
    bp := nil;
  end;

  { d7/d8: iki is parcacigi START (farkli slot) - yalniz biri etkin. }
  try
    bp := OpenPlain(pdb, 0);
    (bp as TVdbBackendV3).EnableChangeLog(True);
    ts1 := TStartStopThread.Create(True);
    ts2 := TStartStopThread.Create(True);
    try
      ts1.Be := bp;
      ts1.DoStart := True;
      ts2.Be := bp;
      ts2.DoStart := True;
      ts1.Start;
      ts2.Start;
      ts1.WaitFor;
      ts2.WaitFor;
    finally
      ts1.Free;
      ts2.Free;
    end;
    { Ayni ad 'race' iki kez denenir: ikisi de basarili olabilir (ayni
      slot); onemli olan tek etkin slot ve bozuk dosya olmamasi. }
    arr := VdbReplList(bp);
    cnt := 0;
    for i := 0 to High(arr) do
      if arr[i].Role <> vrrNone then Inc(cnt);
    Chk('d7_start_yaris_tek_rol', cnt = 1, Format('etkin=%d', [cnt]));
    ok := VdbReplStop(bp, msg);
    Chk('d8_yaris_sonrasi_stop', ok, msg);
    ok := VdbReplDrop(bp, 'race', msg);
    Chk('d9_yaris_slot_drop', ok, msg);
  finally
    bp := nil;
  end;

  { d10: iki OS sureci PUMP. Ana surec DB'yi kapatir. }
  WipeDir(dir);
  ForceDirectories(dir);
  try
    bp := OpenPlain(pdb, 0);
    (bp as TVdbBackendV3).EnableChangeLog(True);
    for i := 1 to 400 do
    begin
      bp.Put(5000 + i, BytesOf(Format('e%d', [i])));
      bp.Flush;
    end;
    ok := VdbReplStart(bp, True, SLOT, ship, msg);
    Chk('d10_surec_hazirlik', ok, msg);
  finally
    bp := nil;
  end;
  if not ok then Exit;

  child1 := TProcess.Create(nil);
  child2 := TProcess.Create(nil);
  try
    child1.Executable := ParamStr(0);
    child1.Parameters.Add('child-pump');
    child1.Parameters.Add(pdb);
    child1.Parameters.Add('20');
    child2.Executable := ParamStr(0);
    child2.Parameters.Add('child-pump');
    child2.Parameters.Add(pdb);
    child2.Parameters.Add('20');
    child1.Options := [];
    child2.Options := [];
    child1.Execute;
    child2.Execute;
    while child1.Running or child2.Running do
      Sleep(20);
    Chk('d11_iki_surec_pump',
      (child1.ExitStatus = 0) and (child2.ExitStatus = 0),
      Format('exit1=%d exit2=%d', [child1.ExitStatus, child2.ExitStatus]));
  finally
    child1.Free;
    child2.Free;
  end;

  bp := nil;
  try
    bp := OpenPlain(pdb, 0);
    slotPath := SlotFileOf(bp, SLOT);
    cnt := StrToIntDef(SlotValue(slotPath, 'last_seq'), -1);
    files := ListGroups(TransportDir(ship, SLOT));
    try
      ok := (cnt = files.Count) and (cnt >= 401);
      if ok then
        for i := 0 to files.Count - 1 do
          if SeqOfName(files[i]) <> i + 1 then ok := False;
      Chk('d12_surec_sonrasi_slot', ok,
        Format('last_seq=%d dosya=%d (>=401, bosluksuz)', [cnt, files.Count]));
    finally
      files.Free;
    end;
    (bp as TVdbBackendV3).EnableChangeLog(True);
    Chk('d13_surec_sonrasi_log', bp.ReplSupported, bp.LogStatus);
  finally
    bp := nil;
  end;
end;

{ --- E: cokme / kurtarma -------------------------------------------------- }

procedure RunE;
var
  dir, pdb, sdb, ship, msg, err, slotPath, lockDir: string;
  bp, bs: IVdbBackend;
  ok, baseInst, same: Boolean;
  total: Int64;
  i: Integer;
  keysP, keysS: TQWordArray;
  valsP, valsS: TValArray;
  rep: string;
begin
  dir := GRoot + 'e';
  WipeDir(dir);
  ForceDirectories(dir);
  pdb := dir + PathDelim + 'p.odb';
  sdb := dir + PathDelim + 's.odb';
  ship := dir + PathDelim + 'ship';
  bp := nil;
  bs := nil;
  try
    bp := OpenPlain(pdb, 0);
    (bp as TVdbBackendV3).EnableChangeLog(True);
    for i := 1 to 10 do
      bp.Put(6000 + i, BytesOf(Format('f%d', [i])));
    bp.Flush;
    ok := VdbReplStart(bp, True, SLOT, ship, msg);
    if not ok then
    begin
      Chk('e1_hazirlik', False, msg);
      Exit;
    end;
    ok := PumpAll(bp, 10, total, baseInst, err);
    bp := nil;

    bs := OpenPlain(sdb, 0);
    (bs as TVdbBackendV3).EnableChangeLog(True);
    ok := VdbReplStart(bs, False, SLOT, ship, msg);
    if not ok then
    begin
      Chk('e1_hazirlik', False, msg);
      Exit;
    end;
    ok := PumpAll(bs, 10, total, baseInst, err);
    Chk('e1_tam_uygulama', ok and (bs.Count = 10),
      Format('cnt=%d err=%s', [bs.Count, err]));

    { "Grup uygulandi ama slot kaydedilmedi" benzetimi: konumu geri al. }
    slotPath := SlotFileOf(bs, SLOT);
    SlotSet(slotPath, 'last_seq', '5');
    ok := PumpAll(bs, 10, total, baseInst, err);
    Chk('e2_konum_geri_alindi', ok, Format('err=%s', [err]));
    Chk('e3_idempotent_sayim', bs.Count = 10,
      Format('cnt=%d (10 bekleniyor)', [bs.Count]));

    { "Taban kuruldu ama slot kaydedilmedi": last_seq=0 -> tekrar taban. }
    SlotSet(slotPath, 'last_seq', '0');
    SlotSet(slotPath, 'applied', '0');
    ok := PumpAll(bs, 10, total, baseInst, err);
    Chk('e4_taban_tekrar', ok and (bs.Count = 10),
      Format('cnt=%d err=%s', [bs.Count, err]));

    Chk('e5_verify', bs.Verify(rep), rep);
    bs.ScanAll(keysS, valsS);
    bp := OpenPlain(pdb, 0);
    bp.ScanAll(keysP, valsP);
    same := Length(keysP) = Length(keysS);
    if same then
      for i := 0 to High(keysP) do
        if (keysP[i] <> keysS[i]) or (StrOf(valsP[i]) <> StrOf(valsS[i])) then
        begin
          same := False;
          Break;
        end;
    Chk('e6_reopen_esit', same, 'kurtarma sonrasi kumeler esit');

    { e7: OLU surecden kalan kilit dizini kalici kilit olmamali. Sahip
      dosyasi olu bir pid + bu makinenin adi ile yazilir; PUMP kilidi
      devralmali ve isini yapmali. }
    lockDir := SlotFileOf(bs, SLOT) + '.lock';
    WriteStaleLock(lockDir, 999999);
    ok := PumpAll(bs, 10, total, baseInst, err);
    Chk('e7_olu_kilit_devralindi', ok, Format('err=%s', [err]));

    { e8: CANLI sahip (bu surec) kilidi ASLA bozulmamali; bos bekleme
      yerine acik "kilidi zaman asimi" hatasi verilmeli. }
    WriteStaleLock(lockDir, LongWord(GetProcessID));
    ok := VdbReplPump(bs, total, baseInst, err);
    Chk('e8_canli_kilit_bozulmadi',
      (not ok) and (Pos('kilidi zaman asimi', err) > 0),
      Format('ok=%s err=%s', [BoolToStr(ok, True), err]));
    SysUtils.DeleteFile(IncludeTrailingPathDelimiter(lockDir) + 'owner.txt');
    RemoveDir(lockDir);
  finally
    bs := nil;
    bp := nil;
  end;
end;

{ --- F: standby yazma yasagi --------------------------------------------- }

function SqlFail(const ASql: string; out AMsg: string): Boolean;
var
  r: TSqlResult;
begin
  Result := False;
  AMsg := '';
  try
    r := GSq.Exec(ASql);
    AMsg := 'SQL basarili oldu (yazma kabul edildi)';
  except
    on E: Exception do
    begin
      AMsg := E.ClassName + ': ' + E.Message;
      Result := True;
    end;
  end;
end;

{ SK19-01: ayni backend'e bagli BASKA bir is parcacigi (oturum) apply
  sirasinda yazma iznini DEVRALAMAMALI; ayrica baska bir parcacigin
  ReplSetApply(False) cagrisi apply thread'inin iznini kapatmamali. }
type
  TForeignThread = class(TThread)
  public
    Be: IVdbBackend;
    Mode: Integer;      { 0 = yazma dene, 1 = ReplSetApply(False) cagir }
    Rejected: Boolean;
    Succeeded: Boolean;
    Msg: string;
    procedure Execute; override;
  end;

procedure TForeignThread.Execute;
var
  v: TBytes;
begin
  Rejected := False;
  Succeeded := False;
  Msg := '';
  try
    if Mode = 0 then
    begin
      SetLength(v, 3);
      v[0] := Ord('F'); v[1] := Ord('F'); v[2] := Ord('F');
      Be.Put(7101, v);
      Succeeded := True;
      Msg := 'yazma kabul edildi (standby korumasi asildi)';
    end
    else
    begin
      (Be as IVdbReplHost).ReplSetApply(False);
      Msg := 'ReplSetApply(False) cagrildi';
    end;
  except
    on E: Exception do
    begin
      Rejected := True;
      Msg := E.ClassName + ': ' + E.Message;
    end;
  end;
end;

procedure RunF;
var
  dir, db, msg, m, rep: string;
  be: IVdbBackend;
  host: IVdbReplHost;
  tw: TForeignThread;
  v: TBytes;
  i: Integer;
  ok, rejected: Boolean;
  r: TSqlResult;
begin
  dir := GRoot + 'f';
  WipeDir(dir);
  ForceDirectories(dir);
  db := dir + PathDelim + 'f.odb';
  be := nil;
  GTb := nil;
  GSq := nil;
  try
    be := OpenPlain(db, 0);
    (be as TVdbBackendV3).EnableChangeLog(True);
    GTb := TVTableDb.CreateBackend(be);
    GTb.Open(dir);
    GSq := TVSql.Create(GTb);
    GSq.Exec('CREATE TABLE t (id INT PRIMARY KEY, v INT)');
    GSq.Exec('INSERT INTO t (id, v) VALUES (1, 10)');

    ok := VdbReplStart(be, False, SLOT, dir + PathDelim + 'ship', msg);
    Chk('f1_standby_start', ok, msg);
    if not ok then Exit;

    rejected := True;
    for i := 1 to 5 do
    begin
      case i of
        1: m := 'INSERT INTO t (id, v) VALUES (2, 20)';
        2: m := 'UPDATE t SET v = 99 WHERE id = 1';
        3: m := 'DELETE FROM t WHERE id = 1';
        4: m := 'CREATE TABLE t2 (id INT PRIMARY KEY)';
        5: m := 'DROP TABLE t';
      end;
      if not SqlFail(m, rep) then
      begin
        rejected := False;
        Chk('f2_yazma_' + IntToStr(i) + '_reddedildi', False, rep);
      end
      else
        Chk('f2_yazma_' + IntToStr(i) + '_reddedildi',
          Pos('standby', rep) > 0, rep);
    end;
    { COPY FROM (desteklenmiyorsa yine de basarili OLMAMALI). }
    if not SqlFail('COPY t FROM ''yok.csv''', rep) then
      Chk('f3_copy_reddedildi', False, rep)
    else
      Chk('f3_copy_reddedildi', True, rep);

    r := GSq.Exec('SELECT COUNT(*) FROM t');
    ok := (Length(r.Rows) > 0) and (Trim(r.Rows[0][0]) = '1');
    Chk('f4_okuma_calisiyor', ok,
      Format('satir=%s', [r.Rows[0][0]]));

    { SK19-01: apply izni IS PARCACIGI kapsamli olmali. Bu thread apply
      thread'ini temsil eder; izin aldiginda (a) baska thread yazamamali,
      (b) kendisi yazabilmeli, (c) baska thread izni kapatamamali,
      (d) izin birakilinca kendisi de yazamamali. }
    host := be as IVdbReplHost;
    host.ReplSetApply(True);
    try
      tw := TForeignThread.Create(True);
      tw.Be := be;
      tw.Mode := 0;
      tw.Start;
      tw.WaitFor;
      Chk('f8_apply_sirasinda_yabanci_yazma_reddedildi',
        tw.Rejected and (Pos('standby', tw.Msg) > 0), tw.Msg);
      tw.Free;

      { Apply thread'i kendisi yazabilmeli (izin gercekten ise yarar). }
      SetLength(v, 3);
      v[0] := Ord('A'); v[1] := Ord('P'); v[2] := Ord('P');
      ok := True;
      try
        be.Put(7102, v);
      except
        on E: Exception do
        begin
          ok := False;
          rep := E.ClassName + ': ' + E.Message;
        end;
      end;
      Chk('f9_apply_thread_yazabiliyor', ok, rep);

      { Baska bir thread izni KAPATAMAMALI (sahip korunur). }
      tw := TForeignThread.Create(True);
      tw.Be := be;
      tw.Mode := 1;
      tw.Start;
      tw.WaitFor;
      tw.Free;
      ok := True;
      try
        v[0] := Ord('A'); v[1] := Ord('P'); v[2] := Ord('2');
        be.Put(7103, v);
      except
        on E: Exception do
        begin
          ok := False;
          rep := E.ClassName + ': ' + E.Message;
        end;
      end;
      Chk('f10_yabanci_izin_kapatamaz', ok, rep);
    finally
      host.ReplSetApply(False);
    end;
    { Izin birakildi: apply thread'i de artik yazamamali. }
    ok := False;
    try
      v[0] := Ord('A'); v[1] := Ord('P'); v[2] := Ord('3');
      be.Put(7104, v);
      rep := 'yazma kabul edildi (izin kapanmadi)';
    except
      on E: Exception do
      begin
        ok := Pos('standby', E.Message) > 0;
        rep := E.ClassName + ': ' + E.Message;
      end;
    end;
    Chk('f11_izin_birakilinca_yazma_reddedilir', ok, rep);

    FreeAndNil(GSq);
    FreeAndNil(GTb);
    be := nil;

    { Rol politikasi reopen sonrasi da gecerli olmali. }
    be := OpenPlain(db, 0);
    GTb := TVTableDb.CreateBackend(be);
    GTb.Open(dir);
    GSq := TVSql.Create(GTb);
    if not SqlFail('INSERT INTO t (id, v) VALUES (3, 30)', rep) then
      Chk('f5_reopen_yasak', False, rep)
    else
      Chk('f5_reopen_yasak', Pos('standby', rep) > 0, rep);

    ok := VdbReplStop(be, msg);
    Chk('f6_stop', ok, msg);
    if ok then
    begin
      { RPL-03 / SKILL18 Task3-6: STOP bir STANDBY'yi sessizce YAZILABILIR
        yapmamali (split-brain). Once ayni oturumda reddedilmeli. }
      if SqlFail('INSERT INTO t (id, v) VALUES (3, 30)', rep) then
        Chk('f7_stop_sonrasi_yazma_reddedildi', Pos('standby', rep) > 0, rep)
      else
        Chk('f7_stop_sonrasi_yazma_reddedildi', False,
          'yazma kabul edildi (split-brain riski)');

      { STOP sonrasi rol KALICI olmali: yeniden acilista da salt-okunur. }
      FreeAndNil(GSq);
      FreeAndNil(GTb);
      be := nil;
      be := OpenPlain(db, 0);
      GTb := TVTableDb.CreateBackend(be);
      GTb.Open(dir);
      GSq := TVSql.Create(GTb);
      if SqlFail('INSERT INTO t (id, v) VALUES (3, 30)', rep) then
        Chk('f7b_stop_reopen_yasak', Pos('standby', rep) > 0, rep)
      else
        Chk('f7b_stop_reopen_yasak', False,
          'yeniden acilista yazma kabul edildi (rol kalici degil)');

      { Yazmak icin ACIK terfi gerekir. SK19-11: onaysiz PROMOTE
        REDDEDILIR; epoch tek basina split-brain korumasi degildir. }
      ok := VdbReplPromote(be, msg);
      Chk('f8_fencingsiz_promote_reddedildi',
        (not ok) and (Pos('fencing', msg) > 0), msg);
      ok := VdbReplPromoteFenced(be, 'test: eski birincil p durduruldu', msg);
      Chk('f8_promote', ok, msg);
      if ok then
      begin
        if SqlFail('INSERT INTO t (id, v) VALUES (3, 30)', rep) then
          Chk('f9_promote_sonrasi_yazma', False, rep)
        else
          Chk('f9_promote_sonrasi_yazma', True, 'terfi sonrasi yazma kabul');
      end
      else
        Chk('f9_promote_sonrasi_yazma', False, msg);
    end
    else
      Chk('f7_stop_sonrasi_yazma_reddedildi', False, msg);
  finally
    FreeAndNil(GSq);
    FreeAndNil(GTb);
    be := nil;
  end;
end;

{ --- G: sifreleme --------------------------------------------------------- }

procedure RunG;
var
  dir, pdb, sdb, wdb, ship, msg, err, slotPath, hit: string;
  bp, bs, bw: IVdbBackend;
  ok, baseInst, same: Boolean;
  total: Int64;
  i: Integer;
  keysP, keysS: TQWordArray;
  valsP, valsS: TValArray;
  rep: string;
  files: TStringList;
  fpath: string;
  data: TBytes;
  need: TBytes;
  seg: string;
  cnt: Integer;
  orig: TBytes;
  key2: TBytes;
begin
  dir := GRoot + 'g';
  WipeDir(dir);
  ForceDirectories(dir);
  pdb := dir + PathDelim + 'p.odb';
  sdb := dir + PathDelim + 's.odb';
  wdb := dir + PathDelim + 'w.odb';
  ship := dir + PathDelim + 'ship';
  bp := nil;
  bs := nil;
  bw := nil;
  files := nil;
  need := BytesOf(CANARY);
  try
    bp := OpenEnc(pdb, 0);
    (bp as TVdbBackendV3).EnableChangeLog(True);
    bp.Put(7001, BytesOf(CANARY));
    for i := 2 to 10 do
      bp.Put(7000 + i, BytesOf(Format('g%d', [i])));
    bp.Flush;
    seg := VdbLogDirOf(pdb);
    { Degisim gunlugu segmentlerinde canary duz metin OLMAMALI. }
    ok := DirContainsBytes(seg, need, hit);
    Chk('g1_changelog_canary_yok', not ok, 'hit=' + hit);

    ok := VdbReplStart(bp, True, SLOT, ship, msg);
    Chk('g2_primary_start', ok, msg);
    if not ok then Exit;
    ok := PumpAll(bp, 10, total, baseInst, err);
    Chk('g3_ship', ok, Format('shipped=%d err=%s', [total, err]));
    if not ok then Exit;
    ok := DirContainsBytes(TransportDir(ship, SLOT), need, hit);
    Chk('g4_tasima_canary_yok', not ok, 'hit=' + hit);

    { Tasima dosyalari v3 (kimlik bagli, sifreli) olmali. }
    files.Free;
    files := ListGroups(TransportDir(ship, SLOT));
    ok := files.Count > 0;
    if ok then
    begin
      data := ReadWhole(IncludeTrailingPathDelimiter(TransportDir(ship, SLOT)) + files[0]);
      ok := (Length(data) >= VDBREPL_HDR_ID) and
        (GetU32(data, 4) = VDBREPL_VER_ID) and
        ((GetU32(data, 28) and LongWord(2)) <> 0);
    end;
    Chk('g5_tasima_v3', ok, Format('dosya=%d', [files.Count]));

    bs := OpenEnc(sdb, 0);
    (bs as TVdbBackendV3).EnableChangeLog(True);
    ok := VdbReplStart(bs, False, SLOT, ship, msg);
    Chk('g6_standby_start', ok, msg);
    if not ok then Exit;
    ok := PumpAll(bs, 10, total, baseInst, err);
    Chk('g7_apply', ok and (bs.Count = 10),
      Format('cnt=%d err=%s', [bs.Count, err]));
    if not bs.Get(7001, data) then
      Chk('g8_canary_degeri', False, 'anahtar yok')
    else
      Chk('g8_canary_degeri', StrOf(data) = CANARY, StrOf(data));

    ok := DirContainsBytes(VdbLogDirOf(sdb), need, hit);
    Chk('g9_standby_log_canary_yok', not ok, 'hit=' + hit);

    { Bit flip: yeni bir grup tasi, sifreli metni boz. }
    bp.Put(7011, BytesOf('bitflip-degeri'));
    bp.Flush;
    ok := PumpAll(bp, 10, total, baseInst, err);
    Chk('g10_yeni_grup', ok, err);
    if not ok then Exit;
    files.Free;
    files := ListGroups(TransportDir(ship, SLOT));
    if files.Count = 0 then
    begin
      Chk('g11_bitflip_reddedildi', False, 'dosya yok');
      Exit;
    end;
    fpath := IncludeTrailingPathDelimiter(TransportDir(ship, SLOT)) + files[files.Count - 1];
    data := ReadWhole(fpath);
    if Length(data) < VDBREPL_HDR_ID + 16 + 2 then
    begin
      Chk('g11_bitflip_reddedildi', False, 'dosya kisa');
      Exit;
    end;
    orig := Copy(data, 0, Length(data));
    data[VDBREPL_HDR_ID + 16 + 1] := data[VDBREPL_HDR_ID + 16 + 1] xor $01;
    WriteWhole(fpath, data);
    cnt := bs.Count;
    ok := VdbReplPump(bs, total, baseInst, err);
    Chk('g11_bitflip_reddedildi', (not ok) and
      (Pos('kimlik dogrulama', err) > 0),
      Format('ok=%s err=%s', [BoolToStr(ok, True), err]));
    Chk('g12_bitflip_sonrasi_veri', bs.Count = cnt,
      Format('cnt=%d (once %d)', [bs.Count, cnt]));

    { Bozulan dosya onarilinca kalan grup uygulanmali (veri kaybi yok). }
    WriteWhole(fpath, orig);
    ok := VdbReplPump(bs, total, baseInst, err);
    Chk('g12b_onarim_uygulandi', ok and (bs.Count = 11),
      Format('ok=%s cnt=%d err=%s', [BoolToStr(ok, True), bs.Count, err]));

    { Yanlis anahtar: farkli anahtarli standby ayni tasimayi okuyamaz. }
    SetLength(key2, 32);
    for i := 0 to 31 do
      key2[i] := Byte(($A0 + i) and $FF);
    bw := TVdbBackendV3.CreateWithKey(wdb, key2, True, 512, 0);
    (bw as TVdbBackendV3).EnableChangeLog(True);
    ok := VdbReplStart(bw, False, SLOT, ship, msg);
    Chk('g13_yanlis_anahtar_start', ok, msg);
    if ok then
    begin
      ok := VdbReplPump(bw, total, baseInst, err);
      Chk('g14_yanlis_anahtar_reddedildi', (not ok) and
        ((Pos('kimlik dogrulama', err) > 0) or (Pos('anahtar', err) > 0)),
        Format('err=%s', [err]));
    end
    else
      Chk('g14_yanlis_anahtar_reddedildi', False, msg);

    { Reopen: deger korunmali. }
    bs := nil;
    bs := OpenEnc(sdb, 0);
    ok := bs.Get(7001, data);
    Chk('g15_reopen_canary', ok and (StrOf(data) = CANARY),
      Format('ok=%s', [BoolToStr(ok, True)]));
    same := bs.Verify(rep);
    Chk('g16_standby_verify', same, rep);

    bp.ScanAll(keysP, valsP);
    bs.ScanAll(keysS, valsS);
    same := Length(keysP) = Length(keysS);
    if same then
      for i := 0 to High(keysP) do
        if (keysP[i] <> keysS[i]) or (StrOf(valsP[i]) <> StrOf(valsS[i])) then
        begin
          same := False;
          Break;
        end;
    Chk('g17_sifreli_esitlik', same,
      Format('primary=%d standby=%d', [Length(keysP), Length(keysS)]));
  finally
    files.Free;
    bw := nil;
    bs := nil;
    bp := nil;
  end;
end;

{ --- H: tasima yolu guvenligi (baglanti/reparse) -------------------------- }

function RunCmdW(const AExe: string; const AArgs: array of string): Integer;
var
  pr: TProcess;
  i: Integer;
begin
  pr := TProcess.Create(nil);
  try
    pr.Executable := AExe;
    pr.Options := [poWaitOnExit];
    for i := 0 to High(AArgs) do
      pr.Parameters.Add(AArgs[i]);
    pr.Execute;
    Result := pr.ExitStatus;
  finally
    pr.Free;
  end;
end;

{ Windows'ta junction (mklink /J) yonetici gerektirmez; Unix'te symlink.
  Test, tasima dizinine yazabilen bir saldirganin <slot>/bases'i baska bir
  agaca baglamasini taklit eder. }
function MakeDirLink(const ALink, ATarget: string): Boolean;
begin
  {$IFDEF WINDOWS}
  Result := RunCmdW('cmd.exe', ['/c', 'mklink', '/J', ALink, ATarget]) = 0;
  {$ELSE}
  Result := fpSymLink(PChar(ATarget), PChar(ALink)) = 0;
  {$ENDIF}
end;

procedure RunH;
var
  dir, pdb, sdb, ship, ship2, dis, img, imgPath, msg, err: string;
  bp, bs: IVdbBackend;
  ok, baseInst: Boolean;
  total: Int64;
  i: Integer;
  sr: TSearchRec;
  basesDir: string;
begin
  dir := GRoot + 'h';
  WipeDir(dir);
  ForceDirectories(dir);
  pdb := dir + PathDelim + 'p.odb';
  sdb := dir + PathDelim + 's.odb';
  ship := dir + PathDelim + 'ship';
  ship2 := dir + PathDelim + 'ship2';
  dis := dir + PathDelim + 'sizinti';
  bp := nil;
  bs := nil;
  try
    bp := OpenPlain(pdb, 0);
    (bp as TVdbBackendV3).EnableChangeLog(True);
    for i := 1 to 5 do
    begin
      bp.Put(2000 + i, BytesOf(Format('h%d', [i])));
      bp.Flush;
    end;
    ok := VdbReplStart(bp, True, SLOT, ship, msg);
    Chk('h0_primary_start', ok, msg);
    if not ok then Exit;
    ok := PumpAll(bp, 30, total, baseInst, err);
    Chk('h1_primary_ship', ok and (total >= 1),
      Format('shipped=%d err=%s', [total, err]));
    if not ok then Exit;

    basesDir := IncludeTrailingPathDelimiter(ship) + SLOT + PathDelim + 'bases';
    img := '';
    if DirectoryExists(basesDir) then
      if FindFirst(IncludeTrailingPathDelimiter(basesDir) + '*', faAnyFile, sr) = 0 then
      begin
        repeat
          if (sr.Attr and faDirectory) = 0 then
          begin
            img := sr.Name;
            Break;
          end;
        until FindNext(sr) <> 0;
        FindClose(sr);
      end;
    Chk('h2_taban_imaji_var', img <> '', img);
    if img = '' then Exit;
    imgPath := IncludeTrailingPathDelimiter(basesDir) + img;

    { Saf mantik: kanonik icerme. }
    ok := VdbDebugPathInsideDir(basesDir, imgPath);
    Chk('h3_icerme_kabul', ok, imgPath);
    ok := VdbDebugPathInsideDir(basesDir,
      IncludeTrailingPathDelimiter(ship) + SLOT + PathDelim + '..' + PathDelim + 'x.vdb');
    Chk('h4_icerme_disari_red', not ok, '.. kacisi reddedildi');

    { Disarida bir dizin + imaj kopyasi; <slot>/bases buna baglanacak. }
    ForceDirectories(dis);
    WriteWhole(IncludeTrailingPathDelimiter(dis) + img, ReadWhole(imgPath));
    ForceDirectories(IncludeTrailingPathDelimiter(ship2) + SLOT);
    ok := MakeDirLink(IncludeTrailingPathDelimiter(ship2) + SLOT + PathDelim + 'bases',
      ExcludeTrailingPathDelimiter(dis));
    Chk('h5_baglanti_olusturuldu', ok,
      IncludeTrailingPathDelimiter(ship2) + SLOT + PathDelim + 'bases');
    if not ok then Exit;

    err := '';
    ok := VdbDebugRejectReparse(IncludeTrailingPathDelimiter(ship2) + SLOT +
      PathDelim + 'bases' + PathDelim + img, err);
    Chk('h6_baglanti_reddedildi', (not ok) and (Pos('baglanti', err) > 0), err);
    err := '';
    ok := VdbDebugRejectReparse(imgPath, err);
    Chk('h7_temiz_yol_kabul', ok, err);

    { Uctan uca: baglanti uzerinden taban KURULMAMALI. }
    CraftV3(IncludeTrailingPathDelimiter(ship2) + SLOT + PathDelim +
      'g-00000000000000000001.vrgp', 1, 1, 0, 1, nil, img, 0,
      VdbReplDbId(bp), SLOT);
    bs := OpenPlain(sdb, 0);
    (bs as TVdbBackendV3).EnableChangeLog(True);
    ok := VdbReplStart(bs, False, SLOT, ship2, msg);
    Chk('h8_standby_start', ok, msg);
    if ok then
    begin
      ok := VdbReplPump(bs, total, baseInst, msg);
      Chk('h9_baglantidan_restore_red', (not ok) and (Pos('baglanti', msg) > 0),
        Format('ok=%s msg=%s', [BoolToStr(ok, True), msg]));
    end
    else
      Chk('h9_baglantidan_restore_red', False, msg);
  finally
    bs := nil;
    bp := nil;
  end;
end;

{ --- I: gecikme/saglik tanisi (R-61) ------------------------------------- }

procedure RunI;
var
  dir, pdb, sdb, jdb, ship, ship2, dis, msg: string;
  bp, bs, b2: IVdbBackend;
  h: TVdbReplHealth;
  ok, baseInst: Boolean;
  total: Int64;
  i: Integer;
begin
  dir := GRoot + 'i';
  WipeDir(dir);
  ForceDirectories(dir);
  pdb := dir + PathDelim + 'p.odb';
  sdb := dir + PathDelim + 's.odb';
  jdb := dir + PathDelim + 'j.odb';
  ship := dir + PathDelim + 'ship';
  ship2 := dir + PathDelim + 'ship2';
  dis := dir + PathDelim + 'dis';
  bp := nil;
  bs := nil;
  b2 := nil;
  try
    bp := OpenPlain(pdb, 0);
    ok := VdbReplHealth(bp, h, msg);
    Chk('i0_slot_yok',
      (not ok) and (h.State = vhsNoSlot) and (Pos('slot', msg) > 0), msg);

    (bp as TVdbBackendV3).EnableChangeLog(True);
    for i := 1 to 3 do
    begin
      bp.Put(3000 + i, BytesOf(Format('i%d', [i])));
      bp.Flush;
    end;
    ok := VdbReplStart(bp, True, SLOT, ship, msg);
    Chk('i1_primary_start', ok, msg);
    if not ok then Exit;

    { Henuz tasinmamis kayitlar: kuyruk > 0 olmali. }
    ok := VdbReplHealth(bp, h, msg);
    Chk('i2_birincil_kuyruk',
      ok and (h.Role = vrrPrimary) and h.Running and
      (h.State = vhsBacklog) and (h.GapSeqs >= 1) and
      (h.SourceSeq > h.LocalSeq),
      Format('state=%d kaynak=%d yerel=%d fark=%d', [Ord(h.State),
        h.SourceSeq, h.LocalSeq, h.GapSeqs]));
    if not ok then Exit;

    ok := PumpAll(bp, 30, total, baseInst, msg);
    Chk('i3_birincil_tasindi', ok, msg);
    if not ok then Exit;
    ok := VdbReplHealth(bp, h, msg);
    Chk('i4_birincil_guncel',
      ok and (h.State = vhsCurrent) and (h.GapSeqs = 0) and
      (h.NewestGroupAgeMs >= 0),
      Format('state=%d fark=%d yas=%d', [Ord(h.State), h.GapSeqs,
        h.NewestGroupAgeMs]));

    { Ikincil: ayni tasima dizinini okur. }
    bs := OpenPlain(sdb, 0);
    (bs as TVdbBackendV3).EnableChangeLog(True);
    ok := VdbReplStart(bs, False, SLOT, ship, msg);
    Chk('i5_standby_start', ok, msg);
    if not ok then Exit;
    ok := VdbReplHealth(bs, h, msg);
    Chk('i6_ikincil_geride',
      ok and (h.Role = vrrStandby) and (h.State = vhsBacklog) and
      (h.SourceSeq > h.LocalSeq) and (h.GapSeqs >= 1),
      Format('state=%d kaynak=%d yerel=%d fark=%d', [Ord(h.State),
        h.SourceSeq, h.LocalSeq, h.GapSeqs]));
    if not ok then Exit;

    ok := PumpAll(bs, 30, total, baseInst, msg);
    Chk('i7_ikincil_uygulandi', ok, msg);
    if not ok then Exit;
    ok := VdbReplHealth(bs, h, msg);
    Chk('i8_ikincil_guncel',
      ok and (h.State = vhsCurrent) and (h.GapSeqs = 0) and
      (h.LocalSeq = h.SourceSeq),
      Format('state=%d fark=%d', [Ord(h.State), h.GapSeqs]));

    { Tasima dizini bir junction ise tani REDDEDILMELI (R-59 arka kapi). }
    ForceDirectories(dis);
    ForceDirectories(ship2);
    ok := MakeDirLink(IncludeTrailingPathDelimiter(ship2) + SLOT,
      ExcludeTrailingPathDelimiter(dis));
    Chk('i9_baglanti_olusturuldu', ok, ship2);
    if ok then
    begin
      b2 := OpenPlain(jdb, 0);
      (b2 as TVdbBackendV3).EnableChangeLog(True);
      ok := VdbReplStart(b2, False, SLOT, ship2, msg);
      Chk('i10_baglanti_slot_basladi', ok, msg);
      if ok then
      begin
        msg := '';
        ok := VdbReplHealth(b2, h, msg);
        Chk('i11_baglantida_tani_red',
          (not ok) and (Pos('baglanti', msg) > 0), msg);
      end
      else
        Chk('i11_baglantida_tani_red', False, msg);
    end
    else
      Chk('i11_baglantida_tani_red', False, 'baglanti kurulamadi');
  finally
    b2 := nil;
    bs := nil;
    bp := nil;
  end;
end;

{ --- J: ack'e bagli budama (R-62) --------------------------------------- }

function AckSeqIn(const APath: string): Int64;
var
  L: TStringList;
  i, p: Integer;
begin
  Result := -1;
  if not FileExists(APath) then Exit;
  L := TStringList.Create;
  try
    L.LoadFromFile(APath);
    for i := 0 to L.Count - 1 do
    begin
      p := Pos('=', L[i]);
      if p > 1 then
        if Copy(L[i], 1, p - 1) = 'seq' then
          Result := StrToInt64Def(Copy(L[i], p + 1, Length(L[i]) - p), -1);
    end;
  finally
    L.Free;
  end;
end;

function AckTextIn(const APath: string): string;
var
  L: TStringList;
begin
  Result := '';
  if not FileExists(APath) then Exit;
  L := TStringList.Create;
  try
    L.LoadFromFile(APath);
    Result := L.Text;
  finally
    L.Free;
  end;
end;

{ Her grup dosyasinin seq'i >= AKeep  YA DA en kucuk seq (taban isareti). }
function GroupsRespectAck(const ADir: string; AKeep, AMinSeq: Int64): Boolean;
var
  g: TStringList;
  i: Integer;
  s: Int64;
begin
  Result := False;
  g := ListGroups(ADir);
  try
    if g.Count = 0 then Exit;
    for i := 0 to g.Count - 1 do
    begin
      s := SeqOfName(g[i]);
      if (s < AKeep) and (s <> AMinSeq) then Exit;
    end;
    Result := True;
  finally
    g.Free;
  end;
end;

procedure RunJ;
var
  dir, pdb, sdb, ship, ackPath, ackGood, ackReal, dis, msg, txt, v: string;
  bp, bs: IVdbBackend;
  ok, baseInst: Boolean;
  total, ackSeq, minSeq, beforeCount: Int64;
  i, before: Integer;
  g: TStringList;
  data: TBytes;
  pr: TVdbReplPruneResult;
  lp: string;
  w: TVdbChangeLog;
  r: TVdbLogReader;
  seqDone, tsDone, lastSeq, baseSeq2: Int64;
  lastWritten: Int64;
  lsn: LongWord;
  segBefore, segAfter: Integer;
  lOk: Boolean;
  lpr: TVdbLogPruneResult;
begin
  dir := GRoot + 'j';
  WipeDir(dir);
  ForceDirectories(dir);
  pdb := dir + PathDelim + 'p.odb';
  sdb := dir + PathDelim + 's.odb';
  ship := dir + PathDelim + 'ship';
  ackPath := IncludeTrailingPathDelimiter(ship) + SLOT + PathDelim + 'ack';
  ackGood := ackPath + '.good';
  ackReal := ackPath + '.real';
  dis := dir + PathDelim + 'dis';
  bp := nil;
  bs := nil;
  try
    bp := OpenPlain(pdb, 0);
    (bp as TVdbBackendV3).EnableChangeLog(True);
    for i := 1 to 40 do
    begin
      bp.Put(9000 + i, BytesOf(Format('j%d', [i])));
      bp.Flush;
    end;
    ok := VdbReplStart(bp, True, SLOT, ship, msg);
    Chk('j0a_primary_start', ok, msg);
    if not ok then Exit;
    ok := PumpAll(bp, 30, total, baseInst, msg);
    Chk('j0b_primary_ship', ok and (total >= 1),
      Format('shipped=%d err=%s', [total, msg]));
    if not ok then Exit;

    bs := OpenPlain(sdb, 0);
    (bs as TVdbBackendV3).EnableChangeLog(True);
    ok := VdbReplStart(bs, False, SLOT, ship, msg);
    Chk('j0c_standby_start', ok, msg);
    if not ok then Exit;
    ok := PumpAll(bs, 40, total, baseInst, msg);
    Chk('j0d_standby_apply', ok, msg);
    if not ok then Exit;

    { j0: ikincil KALICI konumunu imzali bildirdi mi? }
    ackSeq := AckSeqIn(ackPath);
    Chk('j0e_ack_yazildi', (ackSeq >= 1) and FileExists(ackPath),
      Format('ack seq=%d', [ackSeq]));
    if ackSeq < 1 then Exit;

    { j1: imzasi bozuk ack budamayi ENGELLEMELI; hicbir grup silinmez. }
    txt := AckTextIn(ackPath);
    WriteWhole(ackGood, BytesOf(txt));
    g := ListGroups(IncludeTrailingPathDelimiter(ship) + SLOT);
    try
      before := g.Count;
    finally
      g.Free;
    end;
    { mac degerini 64 sifirla degistir: imza artik tutmaz. }
    txt := StringReplace(txt, 'mac=' + Copy(txt, Pos('mac=', txt) + 4, 64),
      'mac=' + StringOfChar('0', 64), []);
    WriteWhole(ackPath, BytesOf(txt));
    ok := VdbReplPrune(bp, pr, msg);
    Chk('j1_bozuk_imza_red',
      (not ok) and (Pos('imza', msg) > 0), msg);
    g := ListGroups(IncludeTrailingPathDelimiter(ship) + SLOT);
    try
      beforeCount := g.Count;
    finally
      g.Free;
    end;
    Chk('j1b_grup_sayisi_degismedi', beforeCount = before,
      Format('once=%d sonra=%d', [before, beforeCount]));

    { j2: ack YOKSA budama reddedilir (dosya silinmez, yeniden adlandirilir). }
    WriteWhole(ackPath, BytesOf(AckTextIn(ackGood)));
    RenameFile(ackPath, ackPath + '.bak');
    ok := VdbReplPrune(bp, pr, msg);
    Chk('j2_ack_yok_red', (not ok) and (Pos('ack', msg) > 0), msg);
    RenameFile(ackPath + '.bak', ackPath);

    { j3: gecerli ack ile yalniz ack'in ALTINDAKI ara gruplar silinir. }
    for i := 41 to 55 do
    begin
      bp.Put(9000 + i, BytesOf(Format('j%d', [i])));
      bp.Flush;
    end;
    ok := PumpAll(bp, 30, total, baseInst, msg);
    Chk('j3a_yeniden_tasindi', ok, msg);
    if not ok then Exit;
    ok := PumpAll(bs, 40, total, baseInst, msg);
    Chk('j3b_yeniden_uygulandi', ok, msg);
    if not ok then Exit;

    g := ListGroups(IncludeTrailingPathDelimiter(ship) + SLOT);
    try
      before := g.Count;
      if g.Count > 0 then minSeq := SeqOfName(g[0]) else minSeq := -1;
    finally
      g.Free;
    end;
    ackSeq := AckSeqIn(ackPath);
    Chk('j3c_ack_ilerledi', ackSeq >= 1, Format('ack=%d', [ackSeq]));
    ok := VdbReplPrune(bp, pr, msg);
    Chk('j3d_budama_basarili', ok, msg);
    if not ok then Exit;
    Chk('j3e_grup_silindi', pr.DroppedGroups > 0,
      Format('silinen=%d', [pr.DroppedGroups]));
    Chk('j3f_ack_siniri_korunur', GroupsRespectAck(
      IncludeTrailingPathDelimiter(ship) + SLOT, ackSeq, minSeq),
      Format('ack=%d min=%d', [ackSeq, minSeq]));

    { j4: taban imaji ve en kucuk seq (taban isareti) KORUNUR. }
    Chk('j4a_taban_isareti_korunur',
      FileExists(GroupPath(IncludeTrailingPathDelimiter(ship) + SLOT, minSeq)),
      GroupPath(IncludeTrailingPathDelimiter(ship) + SLOT, minSeq));
    ok := DirectoryExists(IncludeTrailingPathDelimiter(ship) + SLOT +
      PathDelim + 'bases');
    Chk('j4b_taban_dizini_korunur', ok,
      IncludeTrailingPathDelimiter(ship) + SLOT + PathDelim + 'bases');

    { j5: budamadan SONRA replikasyon calismaya devam eder. }
    for i := 56 to 60 do
    begin
      bp.Put(9000 + i, BytesOf(Format('j%d', [i])));
      bp.Flush;
    end;
    ok := PumpAll(bp, 30, total, baseInst, msg);
    Chk('j5a_budama_sonrasi_tasindi', ok, msg);
    if not ok then Exit;
    ok := PumpAll(bs, 40, total, baseInst, msg);
    Chk('j5b_budama_sonrasi_uygulandi', ok, msg);
    if not ok then Exit;
    data := nil;
    ok := bs.Get(9060, data);
    if ok then v := StrOf(data) else v := '';
    Chk('j5c_veri_ayni', ok and (v = 'j60'), v);

    { j6: ikincil budama YAPAMAZ. }
    ok := VdbReplPrune(bs, pr, msg);
    Chk('j6_ikincil_budama_red',
      (not ok) and (Pos('birincil', msg) > 0), msg);

    { j7: ack yolu bir baglanti ise budama reddedilir. }
    WriteWhole(ackPath, BytesOf(AckTextIn(ackGood)));
    ForceDirectories(dis);
    RenameFile(ackPath, ackReal);
    ok := MakeDirLink(ackPath, dis);
    Chk('j7a_baglanti_olusturuldu', ok, ackPath);
    if ok then
    begin
      ok := VdbReplPrune(bp, pr, msg);
      Chk('j7b_baglantida_budama_red',
        (not ok) and (Pos('baglanti', msg) > 0), msg);
    end
    else
      Chk('j7b_baglantida_budama_red', False, 'baglanti kurulamadi');

    { j8: kaynak gunluk seq budamasi. Gercek segment silinmesini gormek
      icin kucuk SegMax ile ZORUNLU rotasyon uretilir; VdbReplPrune ayni
      cekirdegi (VdbLogPruneToSeq) cagirir. }
    lp := dir + PathDelim + 'log.odb';
    w := TVdbChangeLog.Create;
    try
      w.Open(lp, True);
      w.SegMax := 1024;
      baseSeq2 := w.WriteBase(1, 1024, 1, 0, 'taban.vdb');
      Chk('j8a_taban_yazildi', baseSeq2 >= 1,
        Format('base seq=%d', [baseSeq2]));
      { Ilk 10 grup. }
      for i := 1 to 10 do
      begin
        w.BeginGroup;
        w.AddPut(1, i, nil, BytesOf(Format('payload-%030d', [i])));
        w.EndGroup(1, seqDone, tsDone);
      end;
      { IKINCI taban: KeepBases=1 en yeni tabani korur, bu yuzden seq
        budamasinin gercekten silmesi icin daha yeni bir taban SART. }
      baseSeq2 := w.WriteBase(2, 2048, 2, 0, 'taban2.vdb');
      Chk('j8a2_ikinci_taban', baseSeq2 > seqDone,
        Format('base2 seq=%d (son grup %d)', [baseSeq2, seqDone]));
      for i := 11 to 30 do
      begin
        w.BeginGroup;
        w.AddPut(1, i, nil, BytesOf(Format('payload-%030d', [i])));
        w.EndGroup(1, seqDone, tsDone);
      end;
      lastWritten := seqDone;
      w.Close;
    finally
      w.Free;
    end;
    r := TVdbLogReader.Create(lp, nil);
    try
      segBefore := r.SegmentCount;
    finally
      r.Free;
    end;
    Chk('j8b_cok_segment', segBefore >= 2, Format('segment=%d', [segBefore]));
    ok := VdbLogPruneToSeq(lp, 20, 1, lpr, msg, nil);
    Chk('j8c_seq_budandi', ok and (lpr.DroppedSegments > 0),
      Format('ok=%s segment=%d err=%s',
        [BoolToStr(ok, True), lpr.DroppedSegments, msg]));
    r := TVdbLogReader.Create(lp, nil);
    try
      segAfter := r.SegmentCount;
      lOk := r.LastState(lastSeq, lsn);
    finally
      r.Free;
    end;
    Chk('j8d_segment_azaldi', segAfter = segBefore - lpr.DroppedSegments,
      Format('once=%d sonra=%d silinen=%d', [segBefore, segAfter,
        lpr.DroppedSegments]));
    Chk('j8e_yeni_grup_korunur', lOk and (lastSeq = lastWritten),
      Format('son seq=%d beklenen=%d', [lastSeq, lastWritten]));
    ok := VdbLogPruneToSeq(lp, 0, 1, lpr, msg, nil);
    Chk('j8f_sifir_sinir_red', not ok, msg);
  finally
    bs := nil;
    bp := nil;
  end;
end;

{ SK19-02: WAL fsync'i ChangeLog yazimindan ONCE olmali. WAL fsync
  basarisiz oldugunda degisim gunlugunde HAYALET GRUP kalmamalidir. }
procedure RunK;
var
  dir, db, rep: string;
  be: IVdbBackend;
  tb: TVTableDb;
  sq: TVSql;
  res: TSqlResult;
  lrd: TVdbLogReader;
  mn, mxBefore, mxAfter, mxAfter2: Int64;
  n0, n1: Integer;
  ok, logOk: Boolean;

  function ReadMaxSeq(out AMax: Int64; out AOk: Boolean): Boolean;
  begin
    AMax := 0;
    AOk := False;
    lrd := TVdbLogReader.Create(db, nil);
    try
      AOk := lrd.SeqRange(mn, AMax);
    finally
      lrd.Free;
    end;
    Result := AOk;
  end;

begin
  dir := GRoot + 'k';
  WipeDir(dir);
  ForceDirectories(dir);
  db := dir + PathDelim + 'k.odb';
  be := nil;
  tb := nil;
  sq := nil;
  mxBefore := 0;
  mxAfter := 0;
  mxAfter2 := 0;
  try
    be := OpenPlain(db, 0);
    (be as TVdbBackendV3).EnableChangeLog(True);
    tb := TVTableDb.CreateBackend(be);
    tb.Open(dir);
    sq := TVSql.Create(tb);
    sq.Exec('CREATE TABLE k (id INT PRIMARY KEY, v INT)');
    sq.Exec('INSERT INTO k (id, v) VALUES (1, 10)');
    logOk := ReadMaxSeq(mxBefore, ok);
    Chk('k1_gunluk_okunuyor', logOk and (mxBefore >= 1),
      Format('max=%d', [mxBefore]));

    { WAL fsync'i basarisiz olacak sekilde ariza enjekte et. }
    (be as TVdbBackendV3).DebugSetFaultAtWalFsync(True);
    ok := True;
    rep := '';
    try
      sq.Exec('INSERT INTO k (id, v) VALUES (2, 20)');
    except
      on E: Exception do
      begin
        ok := False;
        rep := E.ClassName + ': ' + E.Message;
      end;
    end;
    (be as TVdbBackendV3).DebugSetFaultAtWalFsync(False);
    Chk('k2_wal_fsync_hatasi_commit_basarisiz', not ok, rep);

    { KRITIK: gunlukte bu commit icin GRUP OLMAMALI (hayalet commit). }
    logOk := ReadMaxSeq(mxAfter, ok);
    Chk('k3_gunlukte_hayalet_grup_yok',
      logOk and ok and (mxAfter = mxBefore),
      Format('once=%d sonra=%d', [mxBefore, mxAfter]));

    FreeAndNil(sq);
    FreeAndNil(tb);
    be := nil;

    { Yeniden acilis sonrasi da gunlukte hayalet grup olmamali. }
    be := OpenPlain(db, 0);
    (be as TVdbBackendV3).EnableChangeLog(True);
    tb := TVTableDb.CreateBackend(be);
    tb.Open(dir);
    sq := TVSql.Create(tb);
    logOk := ReadMaxSeq(mxAfter2, ok);
    { Not: kapanis/acilis bir TABAN (base) kaydi ekleyebilir; bu bir veri
      grubu degildir. Bu yuzden burada yalniz gunlugun OKUNABILIR ve en az
      onceki seq'i kapsadigi dogrulanir; hayalet VERI grubu icin asil kanit
      k3'tur (commit hatasindan hemen sonra, kapanis olmadan). }
    Chk('k4_yeniden_acilista_gunluk_tutarli',
      logOk and ok and (mxAfter2 >= mxBefore),
      Format('once=%d sonra=%d', [mxBefore, mxAfter2]));

    { Yerel WAL kurtarma davranisi AYRI konudur: fsync edilmemis commit
      yeniden acilista gorunebilir. Burada olculen sey gunluk sirasidir. }
    res := sq.Exec('SELECT COUNT(*) FROM k');
    n0 := StrToIntDef(Trim(res.Rows[0][0]), -1);

    sq.Exec('INSERT INTO k (id, v) VALUES (3, 30)');
    logOk := ReadMaxSeq(mxAfter, ok);
    Chk('k5_yeni_commit_seq_ilerliyor', logOk and ok and (mxAfter > mxBefore),
      Format('once=%d sonra=%d', [mxBefore, mxAfter]));
    res := sq.Exec('SELECT COUNT(*) FROM k');
    n1 := StrToIntDef(Trim(res.Rows[0][0]), -1);
    Chk('k6_yeni_commit_gorunur', (n0 >= 0) and (n1 = n0 + 1),
      Format('once=%d sonra=%d', [n0, n1]));
  finally
    FreeAndNil(sq);
    FreeAndNil(tb);
    be := nil;
  end;
end;

{ SK19-04: .vrgp BASE grubunda taban imaji ADI da MAC kapsaminda olmali.
  Aksi halde ayni uzunlukta ad ikamesi MAC'i bozmadan yanlis taban imajina
  yonlendirme yapar. Testler ReadGroupFile dogrudan cagrilamadigi icin
  standby baslatma (pump) uzerinden sinanir. }
procedure RunL;
var
  dir, dbP, ship, msg, tdir, baseFile, origName, forgedName: string;
  bp: IVdbBackend;
  files: TStringList;
  orig, t, img: TBytes;
  nb, i: Integer;
  n: Int64;
  bi: Boolean;
  ok: Boolean;

  function NbOf(const D: TBytes): Integer;
  begin
    Result := 0;
    if Length(D) < VDBREPL_HDR_ID then Exit;
    Result := Integer(LongWord(D[44]) or (LongWord(D[45]) shl 8) or
      (LongWord(D[46]) shl 16) or (LongWord(D[47]) shl 24));
  end;

  function TryStandby(const ATag: string; out AMsg: string): Boolean;
  var
    db: string;
    bs: IVdbBackend;
    n: Int64;
    bi: Boolean;
  begin
    db := dir + PathDelim + 'l_' + ATag + '.odb';
    bs := OpenEnc(db, 0);
    try
      (bs as TVdbBackendV3).EnableChangeLog(True);
      Result := VdbReplStart(bs, False, SLOT, ship, AMsg);
      if Result then
      begin
        repeat
          Result := VdbReplPump(bs, n, bi, AMsg);
          if not Result then Break;
        until n = 0;
      end;
    finally
      bs := nil;
    end;
  end;

  procedure PutBase(const ABytes: TBytes);
  begin
    WriteWhole(tdir + baseFile, ABytes);
  end;

begin
  dir := GRoot + 'l';
  WipeDir(dir);
  ForceDirectories(dir);
  dbP := dir + PathDelim + 'lp.odb';
  ship := dir + PathDelim + 'ship';
  files := nil;
  baseFile := '';
  nb := 0;
  try
    bp := OpenEnc(dbP, 0);
    (bp as TVdbBackendV3).EnableChangeLog(True);
    for i := 1 to 3 do
      bp.Put(9000 + i, BytesOf('sk19-04-' + IntToStr(i)));
    ok := VdbReplStart(bp, True, SLOT, ship, msg);
    Chk('l0_primary_basladi', ok, msg);
    repeat
      ok := VdbReplPump(bp, n, bi, msg);
      if not ok then Break;
    until n = 0;
    bp := nil;

    tdir := IncludeTrailingPathDelimiter(TransportDir(ship, SLOT));
    files := ListGroups(tdir);
    for i := 0 to files.Count - 1 do
    begin
      t := ReadWhole(tdir + files[i]);
      if NbOf(t) > 0 then
      begin
        baseFile := files[i];
        orig := t;
        nb := NbOf(t);
        Break;
      end;
    end;
    Chk('l1_base_grubu_taban_adi_tasiyor',
      (baseFile <> '') and (nb > 0),
      Format('dosya=%s nb=%d', [baseFile, nb]));
    if baseFile = '' then Exit;

    SetLength(origName, nb);
    for i := 1 to nb do
      origName[i] := Chr(orig[Length(orig) - nb + i - 1]);

    { Kontrol: bozulmamis tasima ile standby tabani kurar. }
    ok := TryStandby('ok', msg);
    Chk('l2_dogru_taban_kuruluyor', ok, msg);

    { ASIL KANIT: ayni uzunlukta sahte ad + o adla taban imaji kopyasi.
      Duzeltilmis kodda ad MAC kapsaminda -> 'kimlik dogrulama' hatasi.
      Eski (HEAD) kodda ad MAC disinda -> kabul edilir. }
    forgedName := StringOfChar('z', nb);
    t := Copy(orig, 0, Length(orig));
    for i := 1 to nb do
      t[Length(t) - nb + i - 1] := Ord(forgedName[i]);
    PutBase(t);
    img := ReadWhole(tdir + 'bases' + PathDelim + origName);
    WriteWhole(tdir + 'bases' + PathDelim + forgedName, img);
    ok := TryStandby('forge', msg);
    Chk('l3_sahte_taban_adi_reddedildi',
      (not ok) and (Pos('kimlik dogrulama', msg) > 0), msg);
    PutBase(orig);

    { Ad baytlarindan bir bayt kesik -> reddedilmeli. }
    t := Copy(orig, 0, Length(orig) - 1);
    PutBase(t);
    ok := TryStandby('trunc', msg);
    Chk('l4_kesik_taban_adi_reddedildi', not ok, msg);
    PutBase(orig);

    { Sona fazladan bayt -> reddedilmeli. }
    SetLength(t, Length(orig) + 1);
    Move(orig[0], t[0], Length(orig));
    t[Length(orig)] := 0;
    PutBase(t);
    ok := TryStandby('extra', msg);
    Chk('l5_fazla_bayt_reddedildi', not ok, msg);
    PutBase(orig);

    { Eski (v3) surum dosyasi -> 'eski surum' ile reddedilmeli. }
    t := Copy(orig, 0, Length(orig));
    t[4] := VDBREPL_VER_ID_V3;
    FixHeaderCrc(t);
    PutBase(t);
    ok := TryStandby('v3', msg);
    Chk('l6_v3_surumu_reddedildi',
      (not ok) and (Pos('eski surum', msg) > 0), msg);
    PutBase(orig);

    { Duzeltme sonrasi dosya hala gecerli (restore dogrulamasi). }
    ok := TryStandby('ok2', msg);
    Chk('l7_onarim_sonrasi_hala_gecerli', ok, msg);
  finally
    files.Free;
  end;
end;

{ SK19-03: sifreli gunluk nonce'i CSPRNG'den gelmeli (zaman/tick/Random
  degil) ve sayac tasmasi REDDEDILMELI (sarma = nonce tekrari = CTR
  gizliligi kirilmasi). Kaynak hatasi fail-closed: gunluk acilmaz, duz
  metin fallback YOK. }
procedure RunM;
var
  dir, db, db2, rep, hit: string;
  be: TVdbBackendV3;
  rd: TVdbLogReader;
  mn, mx0, mx1, mx2: Int64;
  ok, encErr: Boolean;
  need: TBytes;
begin
  dir := GRoot + 'm';
  WipeDir(dir);
  ForceDirectories(dir);
  db := dir + PathDelim + 'm.odb';
  db2 := dir + PathDelim + 'm2.odb';
  need := BytesOf(CANARY);
  be := nil;
  rd := nil;
  VdbLogDebugFailNonceRandom := False;
  VdbLogDebugNonceCounter := 0;
  try
    { m1 (kontrol): sifreli gunluk normal calisiyor. }
    be := OpenEnc(db, 0);
    try
      be.EnableChangeLog(True);
      be.Put(9101, BytesOf('m-bir'));
      be.Flush;
    finally
      FreeAndNil(be);
    end;
    rd := TVdbLogReader.Create(db, GKey);
    try
      ok := rd.SeqRange(mn, mx0);
    finally
      FreeAndNil(rd);
    end;
    Chk('m1_sifreli_gunluk_yazildi', ok and (mx0 >= 1),
      Format('max=%d', [mx0]));

    { m2/m3 (ASIL KANIT): sayac tukendiginde sifreli yazim REDDEDILMELI.
      Eski kodda Inc sarmasi sessizce 0'a donup ILK nonce'u tekrar
      kullaniyordu (test bu yuzden kirmizi). }
    VdbLogDebugNonceCounter := High(QWord);
    be := OpenEnc(db, 0);
    encErr := False;
    rep := '';
    try
      be.EnableChangeLog(True);
      be.Put(9102, BytesOf('m-tasma'));
      be.Flush;
    except
      on E: Exception do
      begin
        encErr := True;
        rep := E.ClassName + ': ' + E.Message;
      end;
    end;
    VdbLogDebugNonceCounter := 0;
    FreeAndNil(be);
    Chk('m2_sayac_tasmasi_reddedildi',
      encErr and (Pos('nonce sayaci', rep) > 0), rep);

    rd := TVdbLogReader.Create(db, GKey);
    try
      ok := rd.SeqRange(mn, mx1);
    finally
      FreeAndNil(rd);
    end;
    Chk('m3_tasma_sonrasi_gunluk_degismedi', ok and (mx1 = mx0),
      Format('once=%d sonra=%d', [mx0, mx1]));

    { m4 (restart): tasma denemesinden sonra gunluk hala kullanilabilir. }
    be := OpenEnc(db, 0);
    try
      be.EnableChangeLog(True);
      be.Put(9103, BytesOf(CANARY));
      be.Flush;
    finally
      FreeAndNil(be);
    end;
    rd := TVdbLogReader.Create(db, GKey);
    try
      ok := rd.SeqRange(mn, mx2);
    finally
      FreeAndNil(rd);
    end;
    Chk('m4_tasma_sonrasi_normal_yazim', ok and (mx2 > mx1),
      Format('once=%d sonra=%d', [mx1, mx2]));
    ok := DirContainsBytes(VdbLogDirOf(db), need, hit);
    Chk('m5_gunlukte_canary_yok', not ok, 'hit=' + hit);

    { m6/m7: CSPRNG hatasi FAIL-CLOSED olmali; duz metin gunluk YAZILMAMALI. }
    VdbLogDebugFailNonceRandom := True;
    be := OpenEnc(db2, 0);
    encErr := False;
    rep := '';
    try
      be.EnableChangeLog(True);
    except
      on E: Exception do
      begin
        encErr := True;
        rep := E.ClassName + ': ' + E.Message;
      end;
    end;
    VdbLogDebugFailNonceRandom := False;
    FreeAndNil(be);
    Chk('m6_csprng_hatasi_fail_closed',
      encErr and ((Pos('CSPRNG', rep) > 0) or (Pos('nonce', rep) > 0)), rep);
    ok := DirectoryExists(VdbLogDirOf(db2)) and
      DirContainsBytes(VdbLogDirOf(db2), need, hit);
    Chk('m7_csprng_hatasinda_duz_metin_gunluk_yok', not ok, 'hit=' + hit);

    { m8/m9: kaynak geri gelince yeni backend ile yeniden acilir ve sifreli
      yazar (fail-closed kalici bir bozulma degil). }
    be := OpenEnc(db2, 0);
    ok := True;
    rep := '';
    try
      be.EnableChangeLog(True);
      be.Put(9201, BytesOf('m-csprng-sonra'));
      be.Flush;
    except
      on E: Exception do
      begin
        ok := False;
        rep := E.ClassName + ': ' + E.Message;
      end;
    end;
    FreeAndNil(be);
    Chk('m8_csprng_sonrasi_yeniden_acilis', ok, rep);
    ok := DirContainsBytes(VdbLogDirOf(db2), need, hit);
    Chk('m9_yeniden_acilista_canary_yok', not ok, 'hit=' + hit);
  finally
    VdbLogDebugFailNonceRandom := False;
    VdbLogDebugNonceCounter := 0;
  end;
end;

{ SK19-05: tasima (.vrgp) nonce'u CSPRNG'DEN gelmeli ve surec icinde
  TEKRAR ETMEMELI. Tekrar = AES-CTR anahtar akisi yeniden kullanimi ->
  sifreli tasima cozulebilir. Kaynak hatasi FAIL-CLOSED olmali: sabit ya
  da zaman tabanli nonce ile devam edilmez. }
procedure RunN;
var
  dir, pdb, ship, msg, tdir: string;
  bp: IVdbBackend;
  ok: Boolean;
  n: Int64;
  bi: Boolean;
  i, k, before, after: Integer;
  zero, dup: Boolean;
  fixed: TBytes;
  nonces: array of TBytes;

  function EncNoncesOf(const ADir: string): Integer;
  var
    L: TStringList;
    j: Integer;
    d: TBytes;
    fl: LongWord;
  begin
    Result := 0;
    SetLength(nonces, 0);
    if not DirectoryExists(ADir) then Exit;
    L := ListGroups(ADir);
    try
      for j := 0 to L.Count - 1 do
      begin
        d := ReadWhole(IncludeTrailingPathDelimiter(ADir) + L[j]);
        if Length(d) < VDBREPL_HDR_ID + 16 then Continue;
        fl := LongWord(d[28]) or (LongWord(d[29]) shl 8) or
          (LongWord(d[30]) shl 16) or (LongWord(d[31]) shl 24);
        if (fl and 2) = 0 then Continue; { bit1 = sifreli tasima }
        SetLength(nonces, Result + 1);
        SetLength(nonces[Result], 16);
        Move(d[VDBREPL_HDR_ID], nonces[Result][0], 16);
        Inc(Result);
      end;
    finally
      L.Free;
    end;
  end;

begin
  dir := GRoot + 'n';
  WipeDir(dir);
  ForceDirectories(dir);
  pdb := dir + PathDelim + 'n.odb';
  ship := dir + PathDelim + 'ship';
  tdir := TransportDir(ship, SLOT);
  bp := nil;
  nonces := nil;
  VdbReplDebugFixedNonce := nil;
  VdbReplDebugFailNonceRandom := False;
  try
    bp := OpenEnc(pdb, 0);
    (bp as TVdbBackendV3).EnableChangeLog(True);
    bp.Put(9301, BytesOf('n-bir'));
    bp.Flush;
    ok := VdbReplStart(bp, True, SLOT, ship, msg);
    Chk('n1_primary_basladi', ok, msg);
    ok := PumpAll(bp, 10, n, bi, msg);
    Chk('n2_ilk_tasima', ok, msg);

    { Iki AYRI veri grubu uret. }
    for i := 2 to 3 do
    begin
      bp.Put(9300 + i, BytesOf('n-' + IntToStr(i)));
      bp.Flush;
      ok := VdbReplPump(bp, n, bi, msg);
      Chk('n3_grup_' + IntToStr(i), ok and (n > 0), msg);
    end;

    i := EncNoncesOf(tdir);
    Chk('n4_sifreli_gruplar_nonce_tasiyor', i >= 3,
      Format('nonce sayisi=%d', [i]));

    { n5: nonce tamamen sifir olmamali (atlanmis/zayif uretim). }
    zero := i = 0;
    if i > 0 then
    begin
      zero := True;
      for k := 0 to 15 do
        if nonces[0][k] <> 0 then
          zero := False;
    end;
    Chk('n5_nonce_sifir_degil', not zero, 'ilk nonce tamamen sifir');

    { n6: hicbir nonce TEKRAR etmemeli. }
    dup := False;
    for k := 0 to i - 1 do
      for before := k + 1 to i - 1 do
        if CompareMem(@nonces[k][0], @nonces[before][0], 16) then
          dup := True;
    Chk('n6_nonce_tekrari_yok', not dup, Format('nonce sayisi=%d', [i]));

    { n7/n8: CSPRNG hatasi fail-closed; yeni grup YAZILMAZ. }
    before := i;
    VdbReplDebugFailNonceRandom := True;
    bp.Put(9305, BytesOf('n-csprng-hatasi'));
    bp.Flush;
    ok := VdbReplPump(bp, n, bi, msg);
    VdbReplDebugFailNonceRandom := False;
    Chk('n7_csprng_hatasi_fail_closed',
      (not ok) and (Pos('CSPRNG', msg) > 0), msg);
    after := EncNoncesOf(tdir);
    Chk('n8_csprng_hatasinda_grup_yazilmadi', after = before,
      Format('once=%d sonra=%d', [before, after]));

    { n8b: hata sonrasi bekleyen grup normal nonce ile tasinir (fail-closed
      kalici bir tikanma degil). }
    ok := VdbReplPump(bp, n, bi, msg);
    Chk('n8b_hata_sonrasi_bekleyen_tasindi', ok, msg);

    { n9/n10: ayni nonce zorlanirsa ikinci yazim REDDEDILMELI. }
    SetLength(fixed, 16);
    for k := 0 to 15 do
      fixed[k] := Byte($40 + k);
    VdbReplDebugFixedNonce := fixed;
    bp.Put(9306, BytesOf('n-sabit-1'));
    bp.Flush;
    ok := VdbReplPump(bp, n, bi, msg);
    Chk('n9_sabit_nonce_ilk_yazim', ok, msg);
    bp.Put(9307, BytesOf('n-sabit-2'));
    bp.Flush;
    ok := VdbReplPump(bp, n, bi, msg);
    Chk('n10_nonce_tekrari_reddedildi',
      (not ok) and (Pos('nonce tekrari', msg) > 0), msg);
    VdbReplDebugFixedNonce := nil;

    { n11: kanca temizlenince normal yazim devam eder. }
    bp.Put(9308, BytesOf('n-sonra'));
    bp.Flush;
    ok := VdbReplPump(bp, n, bi, msg);
    Chk('n11_tekrar_sonrasi_normal_yazim', ok, msg);
  finally
    VdbReplDebugFixedNonce := nil;
    VdbReplDebugFailNonceRandom := False;
  end;
end;

{ SK19-07: rol politikasi (<db>.repl\mode) okumasi UC DURUMLU olmali;
  dosya VAR ama BOZUK ise backend FAIL-CLOSED olmali (eskiden rol sessizce
  vrrNone'a dusuyor, standby yasagi uygulanmiyordu = fail-open). }
procedure RunO;
var
  dir, db, db2, msg: string;
  be: IVdbBackend;
  ok: Boolean;
  err13: string;
  broken13: Boolean;
  vtmp: TBytes;

  function ModePath(const ADb: string): string;
  begin
    Result := IncludeTrailingPathDelimiter(VdbReplSlotDir(ADb)) + 'mode';
  end;

  procedure PutPolicyFile(const ADb, AText: string);
  var
    fs: TFileStream;
  begin
    ForceDirectories(ExtractFileDir(ModePath(ADb)));
    fs := TFileStream.Create(ModePath(ADb), fmCreate);
    try
      if Length(AText) > 0 then
        fs.WriteBuffer(AText[1], Length(AText));
    finally
      fs.Free;
    end;
  end;

  { Surum 2 politika metni (backend'in yazdigi bicimle ayni). }
  function PolicyText(const ARole, AEpoch: string): string;
  var
    body: string;
    crc: LongWord;
  begin
    body := 'role=' + ARole + #10 + 'epoch=' + AEpoch;
    crc := VDbCrc32Of(body[1], Length(body));
    Result := 'vdb.repl.mode=2' + LineEnding +
      'role=' + ARole + LineEnding +
      'epoch=' + AEpoch + LineEnding +
      'crc=' + Format('%.8x', [crc]) + LineEnding;
  end;

  { Acar, yazmayi dener. ABroken = politika hatasi teshis metni dolu mu. }
  function TryWrite(const ADb: string; out AErr: string;
    out ABroken: Boolean): Boolean;
  var
    b: IVdbBackend;
  begin
    Result := False;
    AErr := '';
    b := OpenPlain(ADb, 0);
    try
      ABroken := (b as TVdbBackendV3).ReplPolicyError <> '';
      try
        b.Put(9001, BytesOf('x'));
        b.Flush;
        Result := True;
      except
        on E: Exception do
        begin
          AErr := E.Message;
          Result := False;
        end;
      end;
    finally
      b := nil;
    end;
  end;

  procedure ExpectBlocked(const ATag, AText, ANeedle: string);
  var
    err: string;
    broken: Boolean;
  begin
    PutPolicyFile(db, AText);
    ok := not TryWrite(db, err, broken);
    Chk('o_' + ATag, ok and (Pos(ANeedle, err) > 0),
      'err=' + err);
  end;

  procedure ExpectAllowed(const ATag, AText: string);
  var
    err: string;
    broken: Boolean;
  begin
    PutPolicyFile(db, AText);
    ok := TryWrite(db, err, broken);
    Chk('o_' + ATag, ok and (not broken), 'err=' + err);
  end;

begin
  dir := GRoot + 'o';
  WipeDir(dir);
  ForceDirectories(dir);
  db := dir + PathDelim + 'p.odb';
  db2 := dir + PathDelim + 'd.odb';

  { o1: politika dosyasi YOK -> eski davranis aynen (yazma serbest).
    NOT: burada politika dosyasi OLUSTURULMAZ; WipeDir temiz tutar. }
  ok := TryWrite(db, err13, broken13);
  Chk('o_1_politika_yok_yazma_serbest', ok and (not broken13), 'err=' + err13);

  { o2: gecerli standby politikasi -> yazma kapali (regresyon kontrolu). }
  ExpectBlocked('2_gecerli_standby_yazma_kapali',
    PolicyText('standby', '1'), 'standby');

  { o3: gecerli "none" (STOP edilmis primary) -> yazma serbest. }
  ExpectAllowed('3_gecerli_none_yazma_serbest', PolicyText('none', '3'));

  { o4: bos dosya. }
  ExpectBlocked('4_bos_dosya_reddedildi', '',
    'politika');

  { o5: kesik dosya (epoch yok). Eski kod role=primary gorup yazmaya
    IZIN veriyordu. }
  ExpectBlocked('5_eksik_epoch_reddedildi',
    'vdb.repl.mode=2' + LineEnding + 'role=primary' + LineEnding,
    'eksik alan: epoch');

  { o6: gecersiz rol. Eski kod StrToRole -> vrrNone -> yazma serbest. }
  ExpectBlocked('6_gecersiz_rol_reddedildi',
    PolicyText('root', '1'), 'gecersiz rol');

  { o7: negatif epoch. }
  ExpectBlocked('7_negatif_epoch_reddedildi',
    PolicyText('primary', '-1'), 'gecersiz epoch');

  { o8: yinelenen role. Eski kod SON degeri (none) alip yazmaya izin
    veriyordu. }
  ExpectBlocked('8_yinelenen_alan_reddedildi',
    'vdb.repl.mode=2' + LineEnding + 'role=standby' + LineEnding +
    'role=none' + LineEnding + 'epoch=1' + LineEnding,
    'yinelenen');

  { o9: bilinmeyen format surumu. }
  ExpectBlocked('9_bilinmeyen_surum_reddedildi',
    'vdb.repl.mode=9' + LineEnding + 'role=primary' + LineEnding +
    'epoch=1' + LineEnding,
    'desteklenmiyor');

  { o10: CRC uyusmuyor (rol standby; eski kod standby'i uyguluyordu ama
    mesaj farkli; yeni kod ACIK bozulma hatasi vermeli). }
  ExpectBlocked('10_crc_uyusmuyor_reddedildi',
    'vdb.repl.mode=2' + LineEnding + 'role=standby' + LineEnding +
    'epoch=1' + LineEnding + 'crc=deadbeef' + LineEnding,
    'butunluk');

  { o11: eski surum 1 dosyasi (butunluk tasimaz) -> acik red. }
  ExpectBlocked('11_eski_surum_reddedildi',
    'vdb.repl.mode=1' + LineEnding + 'role=standby' + LineEnding +
    'epoch=1' + LineEnding,
    'eski surum');

  { o12: bilinmeyen alan. }
  ExpectBlocked('12_bilinmeyen_alan_reddedildi',
    'vdb.repl.mode=2' + LineEnding + 'role=primary' + LineEnding +
    'epoch=1' + LineEnding + 'foo=1' + LineEnding,
    'bilinmeyen alan');

  { o13: mode yolu DIZIN -> dosya yok sayilip fail-open OLMAZ. }
  ForceDirectories(ModePath(db2));
  ok := not TryWrite(db2, err13, broken13);
  Chk('o_13_mode_dizin_reddedildi',
    ok and (Pos('dizin', err13) > 0) and broken13, 'err=' + err13);

  { o14/o15: bozuk politikada OKUMA serbest, YAZMA kapali. }
  PutPolicyFile(db, '');
  be := OpenPlain(db, 0);
  try
    ok := be.Get(9001, vtmp) and (Length(vtmp) > 0);
    Chk('o_14_bozuk_politikada_okuma_serbest', ok, '');
    Chk('o_15_bozuk_politika_teshis_dolu',
      (be as TVdbBackendV3).ReplPolicyError <> '',
      (be as TVdbBackendV3).ReplPolicyError);
  finally
    be := nil;
  end;

  { o16/o17: bozuk politika ACIK bir rol yazimiyla onarilir. }
  PutPolicyFile(db, 'vdb.repl.mode=2' + LineEnding + 'role=standby' +
    LineEnding + 'epoch=1' + LineEnding + 'crc=deadbeef' + LineEnding);
  be := OpenPlain(db, 0);
  try
    ok := False;
    try
      be.Put(9002, BytesOf('x'));
      be.Flush;
    except
      ok := True;
    end;
    Chk('o_16_onarim_oncesi_yazma_kapali', ok,
      (be as TVdbBackendV3).ReplPolicyError);
    (be as TVdbBackendV3).EnableChangeLog(True);
    ok := VdbReplStart(be, True, SLOT, dir + PathDelim + 'ship', msg);
    Chk('o_17_onarim_basladi', ok, msg);
    ok := True;
    try
      be.Put(9003, BytesOf('y'));
      be.Flush;
    except
      on E: Exception do
      begin
        ok := False;
        msg := E.Message;
      end;
    end;
    Chk('o_18_onarim_sonrasi_yazma_serbest',
      ok and ((be as TVdbBackendV3).ReplPolicyError = ''), msg);
  finally
    be := nil;
  end;
end;

{ --- P: SK19-08 replikasyon runtime saglik/gap -------------------------- }

procedure RunP;
var
  dir, pdb, ship, gdb, gship, gsdb, msg, err: string;
  bp, bs, b2: IVdbBackend;
  h: TVdbReplHealth;
  ok, baseInst, commitOk: Boolean;
  total, gapSeq: Int64;
  n: Int64;
  files: TStringList;
  i: Integer;
begin
  dir := GRoot + 'p';
  WipeDir(dir);
  ForceDirectories(dir);
  pdb := dir + PathDelim + 'p.odb';
  ship := dir + PathDelim + 'ship';
  gdb := dir + PathDelim + 'g.odb';
  gsdb := dir + PathDelim + 'gs.odb';
  gship := dir + PathDelim + 'gship';
  bp := nil;
  bs := nil;
  b2 := nil;
  try
    { p0-p2: saglikli birincil 'current' gorunur. }
    bp := OpenPlain(pdb, 0);
    (bp as TVdbBackendV3).EnableChangeLog(True);
    bp.Put(9001, BytesOf('p1'));
    bp.Flush;
    ok := VdbReplStart(bp, True, SLOT, ship, msg);
    Chk('p0_birincil_basladi', ok, msg);
    if not ok then Exit;
    ok := PumpAll(bp, 30, total, baseInst, msg);
    Chk('p1_tasindi', ok, msg);
    if not ok then Exit;
    ok := VdbReplHealth(bp, h, msg);
    Chk('p2_saglikli_birincil',
      ok and h.Supported and h.Healthy and (h.LogProblem = '') and
      (not h.GapDetected) and (not h.NeedsReseed) and
      (h.State = vhsCurrent),
      Format('state=%d healthy=%d log=%s', [Ord(h.State), Ord(h.Healthy),
        h.LogProblem]));
    if not ok then Exit;

    { p3-p5: ChangeLog yazma hatasi -> commit yine tamamlanir (WAL) ama
      gunluk sagligi DUSER; 'current' raporlanamaz. }
    (bp as TVdbBackendV3).DebugSetFaultAtLogFinish(True);
    commitOk := True;
    msg := '';
    try
      bp.Put(9002, BytesOf('p2'));
      bp.Flush;
    except
      on E: Exception do
      begin
        commitOk := False;
        msg := E.Message;
      end;
    end;
    Chk('p3_hata_enjeksiyonu_commit_tamam', commitOk, msg);
    ok := VdbReplHealth(bp, h, msg);
    Chk('p4_saglik_bozuk',
      ok and (not h.Healthy) and (h.LogProblem <> '') and
      (h.State = vhsDegraded) and (h.State <> vhsCurrent),
      Format('state=%d healthy=%d log=%s', [Ord(h.State), Ord(h.Healthy),
        h.LogProblem]));
    Chk('p5_reseed_gerekli', ok and h.NeedsReseed, '');
    if not ok then Exit;

    { p6: PUMP sagliksizken guvenli reddedilir (sessiz devam yok). }
    msg := '';
    ok := VdbReplPump(bp, n, baseInst, msg);
    Chk('p6_pump_sagliksiz_red', (not ok) and (Pos('sagliksiz', msg) > 0),
      msg);

    { p7: yabanci grup ekleme de sagliksizken reddedilir. }
    err := '';
    ok := bp.ReplAppendGroup(BytesOf('x'), err);
    Chk('p7_append_sagliksiz_red', (not ok) and (err <> '') and
      (Pos('gunluk', err) > 0), err);

    { p8: disk yeniden yazilabilir olunca ACIK yeniden acilis kurtarir.
      (Gunluk/motor LSN uyusmazligi yeni NESIL KOPMASI tabani yazar; bu
      sessiz onarim degil, PITR sinirinin acik isaretidir.) }
    (bp as TVdbBackendV3).DebugSetFaultAtLogFinish(False);
    bp := nil;
    bp := OpenPlain(pdb, 0);
    (bp as TVdbBackendV3).EnableChangeLog(True);
    ok := VdbReplHealth(bp, h, msg);
    Chk('p8_yeniden_acilis_saglikli',
      ok and h.Healthy and (h.LogProblem = '') and (h.State <> vhsDegraded),
      Format('state=%d healthy=%d log=%s', [Ord(h.State), Ord(h.Healthy),
        h.LogProblem]));
    bp := nil;

    { p9-p13: tasima zincirinde BOSLUK -> saglik degraded, reseed gerekli,
      PUMP reddeder ve sequence ATLANMAZ. }
    b2 := OpenPlain(gdb, 0);
    (b2 as TVdbBackendV3).EnableChangeLog(True);
    for i := 1 to 5 do
    begin
      b2.Put(9100 + i, BytesOf(Format('g%d', [i])));
      b2.Flush;
    end;
    ok := VdbReplStart(b2, True, SLOT, gship, msg);
    Chk('p9_birincil2_basladi', ok, msg);
    if not ok then Exit;
    ok := PumpAll(b2, 30, total, baseInst, msg);
    Chk('p10_tasindi', ok, msg);
    if not ok then Exit;

    bs := OpenPlain(gsdb, 0);
    (bs as TVdbBackendV3).EnableChangeLog(True);
    ok := VdbReplStart(bs, False, SLOT, gship, msg);
    Chk('p11_ikincil_basladi', ok, msg);
    if not ok then Exit;

    { Orta grup dosyasini sil: zincirde gercek bir bosluk olusur. }
    files := ListGroups(TransportDir(gship, SLOT));
    try
      gapSeq := 0;
      if files.Count >= 3 then
        gapSeq := SeqOfName(files[2]);
      Chk('p12_bosluk_hazir', gapSeq > 1,
        Format('dosya=%d eksik=%d', [files.Count, gapSeq]));
      if gapSeq > 1 then
        SysUtils.DeleteFile(IncludeTrailingPathDelimiter(
          TransportDir(gship, SLOT)) + files[2]);
    finally
      files.Free;
    end;
    if gapSeq <= 1 then Exit;

    ok := VdbReplHealth(bs, h, msg);
    Chk('p13_bosluk_tanisi',
      ok and (not h.Healthy) and h.GapDetected and (h.GapAt = gapSeq) and
      h.NeedsReseed and (h.State = vhsDegraded),
      Format('state=%d healthy=%d gapat=%d beklenen=%d',
        [Ord(h.State), Ord(h.Healthy), h.GapAt, gapSeq]));

    msg := '';
    ok := VdbReplPump(bs, n, baseInst, msg);
    Chk('p14_pump_bosluk_red', (not ok) and (Pos('bosluk', msg) > 0), msg);

    ok := VdbReplHealth(bs, h, msg);
    Chk('p15_sequence_atlanmadi',
      ok and h.GapDetected and (h.LocalSeq < gapSeq) and
      (h.LocalSeq < h.SourceSeq),
      Format('yerel=%d eksik=%d kaynak=%d', [h.LocalSeq, gapSeq,
        h.SourceSeq]));
  finally
    b2 := nil;
    bs := nil;
    bp := nil;
  end;
end;

procedure RunQ;
var
  dir, db, db2, db3, dbx, db5, msg, err: string;
  log: TVdbChangeLog;
  rd: TVdbLogReader;
  ok: Boolean;
  conv, i, nsec: Integer;
  seqMain, seq8, seq9, seq, ts, mx: Int64;
  mn: Int64;
  k2: TBytes;
  sr: TSearchRec;
  hdr: TBytes;
  segs: TStringList;

  function CountMask(const ADir, AMask: string): Integer;
  begin
    Result := 0;
    if FindFirst(IncludeTrailingPathDelimiter(ADir) + AMask,
      faAnyFile, sr) = 0 then
    begin
      try
        repeat
          if (sr.Attr and faDirectory) = 0 then Inc(Result);
        until FindNext(sr) <> 0;
      finally
        SysUtils.FindClose(sr);
      end;
    end;
  end;

  function AllSegsEncrypted(const ADir: string): Boolean;
  var
    d: TBytes;
  begin
    Result := True;
    if FindFirst(IncludeTrailingPathDelimiter(ADir) + 'seg-*.vlog',
      faAnyFile, sr) = 0 then
    begin
      try
        repeat
          if (sr.Attr and faDirectory) <> 0 then Continue;
          d := ReadWhole(IncludeTrailingPathDelimiter(ADir) + sr.Name);
          if (Length(d) < 512) or ((GetU32(d, 32) and 1) = 0) then
            Exit(False);
        until FindNext(sr) <> 0;
      finally
        SysUtils.FindClose(sr);
      end;
    end;
  end;

  { Duz metin gunluk + birkac commit. ACommits giris sayisi; AOutSeq son seq. }
  function MakePlainLog(const ADb: string; ACommits: Integer;
    ASegMax: Int64; out AOutSeq: Int64): Boolean;
  var
    lg: TVdbChangeLog;
    j: Integer;
    s, t: Int64;
  begin
    Result := False;
    AOutSeq := 0;
    lg := TVdbChangeLog.Create;
    try
      lg.SegMax := ASegMax;
      lg.Open(ADb, True, nil);
      if not lg.Enabled then Exit;
      for j := 1 to ACommits do
      begin
        lg.BeginGroup;
        lg.AddPut(1, QWord(9200 + j), nil, BytesOf(Format('q%d', [j])));
        if not lg.EndGroup(0, s, t) then Exit;
        AOutSeq := s;
      end;
      Result := True;
    finally
      lg.Free;
    end;
  end;

  function SegListOf(const ADir: string): TStringList;
  begin
    Result := TStringList.Create;
    if FindFirst(IncludeTrailingPathDelimiter(ADir) + 'seg-*.vlog',
      faAnyFile, sr) = 0 then
    begin
      try
        repeat
          if (sr.Attr and faDirectory) = 0 then Result.Add(sr.Name);
        until FindNext(sr) <> 0;
      finally
        SysUtils.FindClose(sr);
      end;
    end;
    Result.Sort;
  end;

begin
  dir := GRoot + 'q';
  WipeDir(dir);
  ForceDirectories(dir);
  db := dir + PathDelim + 'a.odb';
  db2 := dir + PathDelim + 'b.odb';
  db3 := dir + PathDelim + 'c.odb';
  dbx := dir + PathDelim + 'x.odb';
  db5 := dir + PathDelim + 'r.odb';
  VdbLogDebugMigrateAbortAfter := 0;
  SetLength(k2, 32);
  for i := 0 to 31 do
    k2[i] := Byte((i * 7 + 13) and $FF);

  { q1: sifresiz gunluk + commit'ler. }
  ok := MakePlainLog(db, 3, VDBLOG_SEG_MAX, seqMain);
  Chk('q1_duz_metin_gunluk_yazildi', ok and (seqMain >= 3),
    Format('seq=%d', [seqMain]));

  { q2 (ASIL KANIT): anahtarla acilis duz metin segmenti REDDETMELI. Eski kod
    son segmenti sessizce atlayip yeni sifreli segment aciyordu. }
  log := TVdbChangeLog.Create;
  try
    log.Open(db, True, GKey);
    ok := (not log.Enabled) and (Pos('duz metin', log.LastError) > 0);
    msg := log.LastError;
  finally
    log.Free;
  end;
  Chk('q2_sifreli_acilis_duz_metin_red', ok, msg);

  { q3: acik migration tum segmentleri donusturur. }
  ok := VdbLogMigrateToEncrypted(db, GKey, err, conv);
  Chk('q3_migration_basarili', ok and (conv >= 1),
    Format('conv=%d err=%s', [conv, err]));

  { q4: migration sonrasi sifreli acilis calisir; sira korunmustur. }
  log := TVdbChangeLog.Create;
  try
    log.Open(db, False, GKey);
    ok := log.Enabled and (log.LastSeq = seqMain);
    msg := Format('enabled=%d last=%d beklenen=%d err=%s',
      [Ord(log.Enabled), log.LastSeq, seqMain, log.LastError]);
  finally
    log.Free;
  end;
  Chk('q4_migration_sonrasi_acilis', ok, msg);

  { q5: kalinti taramasi: tum segmentler ENC, .mig/.plain yok. }
  ok := AllSegsEncrypted(VdbLogDirOf(db)) and
    (CountMask(VdbLogDirOf(db), '*.mig') = 0) and
    (CountMask(VdbLogDirOf(db), '*.plain') = 0);
  Chk('q5_duz_metin_kalinti_yok', ok,
    Format('mig=%d plain=%d', [CountMask(VdbLogDirOf(db), '*.mig'),
      CountMask(VdbLogDirOf(db), '*.plain')]));

  { q6: YANLIS anahtarla acilis fail-closed. }
  log := TVdbChangeLog.Create;
  try
    log.Open(db, False, k2);
    ok := (not log.Enabled) and (Pos('anahtar', log.LastError) > 0);
    msg := log.LastError;
  finally
    log.Free;
  end;
  Chk('q6_yanlis_anahtar_red', ok, msg);

  { q7: sifreli gunluge YANLIS anahtarla migration: red + hicbir dosya
    degismez. }
  nsec := SegListOf(VdbLogDirOf(db)).Count;
  ok := VdbLogMigrateToEncrypted(db, k2, err, conv);
  ok := (not ok) and (Pos('farkli anahtarla', err) > 0) and
    (SegListOf(VdbLogDirOf(db)).Count = nsec) and
    (CountMask(VdbLogDirOf(db), '*.mig') = 0) and
    (CountMask(VdbLogDirOf(db), '*.plain') = 0);
  Chk('q7_yanlis_anahtar_migration_red', ok, err);

  { q8: KESINTI + yeniden baslatma. Kucuk SegMax ile cok segment uretilir;
    kanca 1 segment sonrasi durdurur, ikinci kosu tamamlar; veri kaybi yok. }
  ok := MakePlainLog(db2, 6, 700, seq8);
  if not ok then
    Chk('q8a_kesinti_onkoşul', False, 'duz gunluk yazilamadi')
  else
  begin
    ok := (SegListOf(VdbLogDirOf(db2)).Count >= 2);
    Chk('q8a_cok_segment_uretildi', ok,
      Format('seg=%d', [SegListOf(VdbLogDirOf(db2)).Count]));
    VdbLogDebugMigrateAbortAfter := 1;
    ok := VdbLogMigrateToEncrypted(db2, GKey, err, conv);
    VdbLogDebugMigrateAbortAfter := 0;
    Chk('q8b_kesinti_bildirildi',
      (not ok) and (Pos('kesinti', err) > 0), err);
    ok := VdbLogMigrateToEncrypted(db2, GKey, err, conv);
    Chk('q8c_yeniden_kosu_tamamlar', ok, err);
    log := TVdbChangeLog.Create;
    try
      log.Open(db2, False, GKey);
      ok := log.Enabled and (log.LastSeq = seq8);
      msg := Format('last=%d beklenen=%d err=%s',
        [log.LastSeq, seq8, log.LastError]);
    finally
      log.Free;
    end;
    Chk('q8d_kesinti_sonrasi_veri_kaybi_yok', ok, msg);
  end;

  { q9: KARISIK zincir: sifreli gunluge duz metin segment eklenirse acilis
    fail-closed; migration hepsini sifreli yapar. }
  ok := MakePlainLog(db3, 1, VDBLOG_SEG_MAX, seq9);
  ok := ok and VdbLogMigrateToEncrypted(db3, GKey, err, conv);
  ok := ok and MakePlainLog(dbx, 1, VDBLOG_SEG_MAX, seq);
  if ok then
    ok := CopyWhole(IncludeTrailingPathDelimiter(VdbLogDirOf(dbx)) +
      'seg-000001.vlog',
      IncludeTrailingPathDelimiter(VdbLogDirOf(db3)) +
      'seg-000099.vlog');
  if not ok then
    Chk('q9a_karisik_zincir_kuruldu', False, 'hazirlik basarisiz')
  else
  begin
    log := TVdbChangeLog.Create;
    try
      log.Open(db3, False, GKey);
      ok := (not log.Enabled) and (Pos('duz metin', log.LastError) > 0);
      msg := log.LastError;
    finally
      log.Free;
    end;
    Chk('q9b_karisik_zincir_red', ok, msg);
    ok := VdbLogMigrateToEncrypted(db3, GKey, err, conv);
    Chk('q9c_karisik_migration', ok and (conv = 1),
      Format('conv=%d err=%s', [conv, err]));
    ok := AllSegsEncrypted(VdbLogDirOf(db3));
    Chk('q9d_karisik_sonrasi_hepsi_sifreli', ok, '');
  end;

  { q10: zaten sifreli gunlukte migration NO-OP (conv=0) ve acilis calisir. }
  ok := VdbLogMigrateToEncrypted(db2, GKey, err, conv);
  Chk('q10_migration_noop', ok and (conv = 0),
    Format('conv=%d err=%s', [conv, err]));

  { q11: backup/restore benzeri: gunluk segmentleri baska veritabanina
    kopyalanir; anahtarla acilir ve sira aynidir. }
  ForceDirectories(VdbLogDirOf(db5));
  segs := SegListOf(VdbLogDirOf(db));
  try
    ok := segs.Count > 0;
    for i := 0 to segs.Count - 1 do
      ok := ok and CopyWhole(
        IncludeTrailingPathDelimiter(VdbLogDirOf(db)) + segs[i],
        IncludeTrailingPathDelimiter(VdbLogDirOf(db5)) + segs[i]);
  finally
    segs.Free;
  end;
  log := TVdbChangeLog.Create;
  try
    log.Open(db5, False, GKey);
    ok := ok and log.Enabled and (log.LastSeq = seqMain);
    msg := Format('last=%d beklenen=%d err=%s',
      [log.LastSeq, seqMain, log.LastError]);
  finally
    log.Free;
  end;
  Chk('q11_kopyada_acilis_ayni_sira', ok, msg);

  { q12: kopyada okuma/replay dogrulamasi (seq araligi korunmus). }
  rd := TVdbLogReader.Create(db5, GKey);
  try
    ok := rd.SeqRange(mn, mx);
  finally
    rd.Free;
  end;
  Chk('q12_kopyada_seq_range', ok and (mn >= 1) and (mx = seqMain),
    Format('min=%d max=%d beklenen=%d', [mn, mx, seqMain]));
end;

{ --- R: SK19-09 surec canliligi / PID yeniden kullanimi ------------------ }

procedure RunR;
var
  dir, pdb, sdb, ship, msg, err, lockDir, tok, wrongTok: string;
  bp, bs: IVdbBackend;
  ok, baseInst: Boolean;
  total: Int64;

  procedure DropLock(const ADir: string);
  begin
    SysUtils.DeleteFile(IncludeTrailingPathDelimiter(ADir) + 'owner.txt');
    RemoveDir(IncludeTrailingPathDelimiter(ADir) + 'owner.txt');
    RemoveDir(ADir);
  end;

begin
  dir := GRoot + 'r';
  WipeDir(dir);
  ForceDirectories(dir);
  pdb := dir + PathDelim + 'p.odb';
  sdb := dir + PathDelim + 's.odb';
  ship := dir + PathDelim + 'ship';
  bp := nil;
  bs := nil;
  try
    bp := OpenPlain(pdb, 0);
    (bp as TVdbBackendV3).EnableChangeLog(True);
    bp.Put(7001, BytesOf('r-deger'));
    bp.Flush;
    ok := VdbReplStart(bp, True, SLOT, ship, msg);
    if not ok then
    begin
      Chk('r1_hazirlik', False, msg);
      Exit;
    end;
    ok := PumpAll(bp, 5, total, baseInst, err);
    bp := nil;
    if not ok then
    begin
      Chk('r1_hazirlik', False, err);
      Exit;
    end;

    bs := OpenPlain(sdb, 0);
    (bs as TVdbBackendV3).EnableChangeLog(True);
    ok := VdbReplStart(bs, False, SLOT, ship, msg);
    if not ok then
    begin
      Chk('r1_hazirlik', False, msg);
      Exit;
    end;

    { r1: platform destegi. Windows ve UNIX gercek API kullanir. }
    Chk('r1_pid_kontrol_destekli', VdbReplDebugPidTakeoverSupported,
      'platform destegi');

    { r2: bu surec canli. }
    Chk('r2_canli_pid_yasiyor',
      VdbReplDebugPidAlive(LongWord(GetProcessID)), 'kendi pid');

    { r3: var olmayan pid olu. }
    Chk('r3_olu_pid_olu', not VdbReplDebugPidAlive(999999), 'pid 999999');

    { r4: baska kullaniciya/sisteme ait canli pid. Linux'ta pid 1 ya
      EPERM (baska kullanici) ya 0 dondurur; ikisi de CANLI demektir.
      Windows'ta sistem pid'ine OpenProcess erisim reddi verir. }
    {$IFDEF UNIX}
    Chk('r4_baska_kullanici_pid_canli', VdbReplDebugPidAlive(1),
      'pid 1 (EPERM yolu)');
    {$ELSE}
    Chk('r4_sistem_pid_canli', VdbReplDebugPidAlive(4),
      'pid 4 (erisim reddi yolu)');
    {$ENDIF}

    { r5: Linux baslangic kimligi dolu ve kararli; Windows'ta yok (bos)
      ve bu durumda yeniden kullanim kilidi KIRMAZ. }
    tok := VdbReplDebugProcStartToken(LongWord(GetProcessID));
    {$IFDEF UNIX}
    Chk('r5_baslangic_kimligi_var', tok <> '', 'tok=' + tok);
    Chk('r5b_baslangic_kimligi_stabil',
      tok = VdbReplDebugProcStartToken(LongWord(GetProcessID)), 'iki okuma');
    {$ELSE}
    Chk('r5_baslangic_kimligi_yok_guvenli', tok = '',
      'Windows kimlik yok -> eski kilit kirilmaz');
    {$ENDIF}

    lockDir := SlotFileOf(bs, SLOT) + '.lock';

    { r6: canli pid + ESLESEN kimlik -> kilit KORUNUR. }
    WriteStaleLockTok(lockDir, LongWord(GetProcessID), tok);
    ok := VdbReplPump(bs, total, baseInst, err);
    Chk('r6_eslesen_kimlik_kilit_korundu',
      (not ok) and (Pos('kilidi zaman asimi', err) > 0),
      Format('ok=%s err=%s', [BoolToStr(ok, True), err]));
    DropLock(lockDir);

    { r7: PID yeniden kullanimi. Kayitli kimlik simdikinden FARKLI ise
      eski sahip oludur -> Linux'ta kilit devralinir. Kimlik yoksa
      (Windows) belirsizdir -> kilit KIRILMAZ. Linux'ta baska bir CANLI
      surec (pid 1) uzerinden kurulur; kendi pid'imiz erken cikis kuralina
      takilir ve "ayni surec" sayilir. }
    {$IFDEF UNIX}
    wrongTok := VdbReplDebugProcStartToken(1) + 'x';
    Chk('r7a_pid1_kimligi_okunabilir',
      VdbReplDebugProcStartToken(1) <> '', 'pid 1 starttime');
    WriteStaleLockTok(lockDir, 1, wrongTok);
    ok := VdbReplPump(bs, total, baseInst, err);
    Chk('r7_pid_yeniden_kullanimi_devralindi', ok,
      Format('ok=%s err=%s', [BoolToStr(ok, True), err]));
    {$ELSE}
    wrongTok := tok + 'x';
    WriteStaleLockTok(lockDir, LongWord(GetProcessID), wrongTok);
    ok := VdbReplPump(bs, total, baseInst, err);
    Chk('r7_kimlik_yok_guvenli_kaldi',
      (not ok) and (Pos('kilidi zaman asimi', err) > 0),
      Format('ok=%s err=%s', [BoolToStr(ok, True), err]));
    {$ENDIF}
    DropLock(lockDir);

    { r8: bozuk owner metni -> sahip okunamiyor -> kilit KIRILMAZ. }
    ForceDirectories(lockDir);
    WriteWhole(IncludeTrailingPathDelimiter(lockDir) + 'owner.txt',
      BytesOf('bozuk-icerik' + LineEnding));
    ok := VdbReplPump(bs, total, baseInst, err);
    Chk('r8_bozuk_owner_kilit_korundu',
      (not ok) and (Pos('kilidi zaman asimi', err) > 0),
      Format('ok=%s err=%s', [BoolToStr(ok, True), err]));
    DropLock(lockDir);

    { r9: OLU pid + 4 alanli (kimlikli) owner -> devralinir. Eski 3 alanli
      cozucu bu bicimi taniyamiyordu. }
    WriteStaleLockTok(lockDir, 999999, '1');
    ok := VdbReplPump(bs, total, baseInst, err);
    Chk('r9_kimlikli_olu_kilit_devralindi', ok,
      Format('ok=%s err=%s', [BoolToStr(ok, True), err]));
    DropLock(lockDir);

    { r10: owner.txt OKUNAMIYOR (dosya yerine dizin) -> kilit KIRILMAZ. }
    ForceDirectories(lockDir);
    ForceDirectories(IncludeTrailingPathDelimiter(lockDir) + 'owner.txt');
    ok := VdbReplPump(bs, total, baseInst, err);
    Chk('r10_okunamayan_owner_kilit_korundu',
      (not ok) and (Pos('kilidi zaman asimi', err) > 0),
      Format('ok=%s err=%s', [BoolToStr(ok, True), err]));
    DropLock(lockDir);
  finally
    bs := nil;
    bp := nil;
  end;
end;

procedure RunS;
var
  dir, pdb, sdb, ship, msg, err, lockDir: string;
  bp, bs: IVdbBackend;
  ok, baseInst: Boolean;
  total: Int64;

  procedure DropLock(const ADir: string);
  begin
    SysUtils.DeleteFile(IncludeTrailingPathDelimiter(ADir) + 'owner.txt');
    SysUtils.DeleteFile(IncludeTrailingPathDelimiter(ADir) + 'owner.txt.tmp');
    RemoveDir(IncludeTrailingPathDelimiter(ADir) + 'owner.txt');
    RemoveDir(ADir);
  end;

  procedure FaultCase(AFault: Integer; const AName: string);
  var
    e: string;
    good: Boolean;
  begin
    VdbReplDebugFaultLockOwner := AFault;
    try
      good := VdbReplPump(bs, total, baseInst, e);
    finally
      VdbReplDebugFaultLockOwner := 0;
    end;
    Chk(AName + '_acquire_reddedildi',
      (not good) and (Pos('kilit sahip dosyasi yazilamadi', e) > 0),
      Format('ok=%s err=%s', [BoolToStr(good, True), e]));
    { Sahipsiz kilit KALMAMALI: dizin ve gecici dosya temizlenmis olmali. }
    Chk(AName + '_sahipsiz_kilit_yok',
      (not DirectoryExists(lockDir)) and
      (not FileExists(lockDir + PathDelim + 'owner.txt.tmp')),
      'kilit dizini ve .tmp temiz');
    { Temizlikten sonra normal acquire BASARILI olmali: kilit tikali degil. }
    good := VdbReplPump(bs, total, baseInst, e);
    Chk(AName + '_sonra_normal_acquire', good,
      Format('ok=%s err=%s', [BoolToStr(good, True), e]));
    DropLock(lockDir);
  end;

begin
  dir := GRoot + 's';
  WipeDir(dir);
  ForceDirectories(dir);
  pdb := dir + PathDelim + 'p.odb';
  sdb := dir + PathDelim + 's.odb';
  ship := dir + PathDelim + 'ship';
  bp := nil;
  bs := nil;
  VdbReplDebugFaultLockOwner := 0;
  try
    bp := OpenPlain(pdb, 0);
    (bp as TVdbBackendV3).EnableChangeLog(True);
    bp.Put(8001, BytesOf('s-deger'));
    bp.Flush;
    ok := VdbReplStart(bp, True, SLOT, ship, msg);
    if not ok then
    begin
      Chk('s1_hazirlik', False, msg);
      Exit;
    end;
    ok := PumpAll(bp, 5, total, baseInst, err);
    bp := nil;
    if not ok then
    begin
      Chk('s1_hazirlik', False, err);
      Exit;
    end;

    bs := OpenPlain(sdb, 0);
    (bs as TVdbBackendV3).EnableChangeLog(True);
    ok := VdbReplStart(bs, False, SLOT, ship, msg);
    if not ok then
    begin
      Chk('s1_hazirlik', False, msg);
      Exit;
    end;

    lockDir := SlotFileOf(bs, SLOT) + '.lock';

    { s1: normal acquire/release; sahip dosyasi yazilir, is bitince kilit
      dizini KALMAZ. }
    ok := VdbReplPump(bs, total, baseInst, err);
    Chk('s1_normal_acquire', ok,
      Format('ok=%s err=%s', [BoolToStr(ok, True), err]));
    Chk('s1_kilit_birakildi', not DirectoryExists(lockDir), lockDir);
    DropLock(lockDir);

    { s2..s5: sahip dosyasinin her adimi basarisiz olursa acquire REDDEDILIR
      ve kilit geri alinir; sahipsiz kilit KALMAZ. }
    FaultCase(1, 's2_owner_olusturma');
    FaultCase(2, 's3_owner_yazma');
    FaultCase(3, 's4_owner_flush');
    FaultCase(4, 's5_owner_rename');

    { s6: SALDIRI/ANOMALI: sahipsiz (owner.txt'siz) kilit dizini varsa
      otomatik devralinmaz; kilit korunur, sonra elle temizlenebilir. }
    ForceDirectories(lockDir);
    ok := VdbReplPump(bs, total, baseInst, err);
    Chk('s6_sahipsiz_kilit_calinmadi',
      (not ok) and (Pos('kilidi zaman asimi', err) > 0),
      Format('ok=%s err=%s', [BoolToStr(ok, True), err]));
    Chk('s6_kilit_hala_orada', DirectoryExists(lockDir), lockDir);
    DropLock(lockDir);

    { s7: yarim yazilmis owner.tmp tek basina sahiplik saymaz; kilit
      kirilmaz. }
    ForceDirectories(lockDir);
    WriteWhole(lockDir + PathDelim + 'owner.txt.tmp',
      BytesOf('999999 1 makine 1' + LineEnding));
    ok := VdbReplPump(bs, total, baseInst, err);
    Chk('s7_gecici_dosya_sahiplik_degil',
      (not ok) and (Pos('kilidi zaman asimi', err) > 0),
      Format('ok=%s err=%s', [BoolToStr(ok, True), err]));
    DropLock(lockDir);

    { s8: son olarak kilit hala islevsel; normal pump basarili. }
    ok := VdbReplPump(bs, total, baseInst, err);
    Chk('s8_kilit_islevsel', ok,
      Format('ok=%s err=%s', [BoolToStr(ok, True), err]));
  finally
    VdbReplDebugFaultLockOwner := 0;
    bs := nil;
    bp := nil;
  end;
end;

procedure RunT;
var
  dir, adb, bdb, cdb, ship, msg, err, fencePath: string;
  ba, bb, bc: IVdbBackend;
  ea, eb: QWord;
  ok: Boolean;
  total: Int64;
  baseInst: Boolean;
  arr: TVdbReplSlotArray;
begin
  dir := GRoot + 't';
  WipeDir(dir);
  ForceDirectories(dir);
  adb := dir + PathDelim + 'a.odb';
  bdb := dir + PathDelim + 'b.odb';
  cdb := dir + PathDelim + 'c.odb';
  ship := dir + PathDelim + 'ship';
  ba := nil;
  bb := nil;
  bc := nil;
  try
    { A birincil; B ikincil. B, A'nin tabanini uygular. }
    ba := OpenPlain(adb, 0);
    (ba as TVdbBackendV3).EnableChangeLog(True);
    ba.Put(8101, BytesOf('t-a-deger'));
    ba.Flush;
    ok := VdbReplStart(ba, True, SLOT, ship, msg);
    if not ok then
    begin
      Chk('t1_hazirlik', False, msg);
      Exit;
    end;
    ok := PumpAll(ba, 5, total, baseInst, err);
    if not ok then
    begin
      Chk('t1_hazirlik', False, err);
      Exit;
    end;

    bb := OpenPlain(bdb, 0);
    (bb as TVdbBackendV3).EnableChangeLog(True);
    ok := VdbReplStart(bb, False, SLOT, ship, msg);
    if not ok then
    begin
      Chk('t1_hazirlik', False, msg);
      Exit;
    end;
    ok := PumpAll(bb, 8, total, baseInst, err);
    if not ok then
    begin
      Chk('t1_hazirlik', False, err);
      Exit;
    end;

    { t1: kanitsiz PROMOTE REDDEDILIR. Epoch tek basina split-brain
      korumasi degildir; operator onayi olmadan terfi YOK. }
    ok := VdbReplPromote(bb, msg);
    Chk('t1_fencingsiz_promote_reddedildi',
      (not ok) and (Pos('fencing', msg) > 0), msg);

    { t2: bos/beyaz kanit da REDDEDILIR. }
    ok := VdbReplPromoteFenced(bb, '   ', msg);
    Chk('t2_bos_kanit_reddedildi',
      (not ok) and (Pos('fencing', msg) > 0), msg);

    { t3: kanitli PROMOTE kabul; kanit denetim gunlugune yazilir. }
    ok := VdbReplPromoteFenced(bb, 'test: eski birincil A durduruldu (fence-t)', msg);
    Chk('t3_kanitli_promote', ok, msg);

    { t4: terfi sonrasi B yazabilir. }
    ok := True;
    try
      bb.Put(8102, BytesOf('t-b-deger'));
      bb.Flush;
    except
      on E: Exception do
      begin
        ok := False;
        err := E.Message;
      end;
    end;
    Chk('t4_terfi_sonrasi_yazma', ok, err);

    { t5: fencing onayi denetim gunlugunde (kanit, devir) kayitli. }
    fencePath := VdbReplSlotDir(bb.FilePath) + PathDelim + 'fence.log';
    ok := FileExists(fencePath);
    if ok then
    begin
      err := StrOf(ReadWhole(fencePath));
      ok := (Pos('evidence=', err) > 0) and (Pos('fence-t', err) > 0) and
        (Pos('epoch=', err) > 0);
    end;
    Chk('t5_fencing_kaydi', ok, fencePath);

    { t6: DURUST SINIR: eski birincil A hala YAZABILIR. Epoch onu
      durdurmaz; sistem kendi kendini iyilestirdigini IDDIA ETMEZ.
      Gercek split-brain'i onleyen sey disal fencing'dir, bu kod degil. }
    ok := True;
    try
      ba.Put(8103, BytesOf('t-a-hala-yaziyor'));
      ba.Flush;
    except
      on E: Exception do
      begin
        ok := False;
        err := E.Message;
      end;
    end;
    Chk('t6_eski_birincil_yazabiliyor', ok, err);

    { t7: iki birincil ayni anda var; B'nin devri daha yuksek. Bu,
      split-brain'in kod tarafindan KENDILIGINDEN cozulmedigini kanitlar. }
    arr := VdbReplList(ba);
    ok := (Length(arr) = 1) and (arr[0].Role = vrrPrimary);
    if ok then ea := arr[0].Epoch else ea := 0;
    arr := VdbReplList(bb);
    ok := ok and (Length(arr) = 1) and (arr[0].Role = vrrPrimary);
    if ok then eb := arr[0].Epoch else eb := 0;
    Chk('t7_iki_birincil_kabul_edilir', ok and (eb > ea),
      Format('ea=%d eb=%d', [Int64(ea), Int64(eb)]));

    { t8/t9: standby'yi START ile birincile cevirmek REDDEDILIR; yalniz
      kanitli PROMOTE yolu vardir. }
    bc := OpenPlain(cdb, 0);
    (bc as TVdbBackendV3).EnableChangeLog(True);
    ok := VdbReplStart(bc, False, SLOT, ship, msg);
    if not ok then
    begin
      Chk('t8_hazirlik', False, msg);
      Exit;
    end;
    ok := VdbReplStart(bc, True, SLOT, ship, msg);
    Chk('t8_start_ile_terfi_reddedildi',
      (not ok) and (Pos('PROMOTE', msg) > 0), msg);
    arr := VdbReplList(bc);
    ok := (Length(arr) = 1) and (arr[0].Role = vrrStandby);
    Chk('t9_rol_standby_kaldi', ok,
      Format('slot=%d', [Length(arr)]));
  finally
    bc := nil;
    bb := nil;
    ba := nil;
  end;
end;

procedure ChildPump;var
  be: IVdbBackend;
  pumps, i: Integer;
  n: Int64;
  bi: Boolean;
  msg: string;
begin
  pumps := StrToIntDef(ParamStr(3), 5);
  be := OpenRetry(ParamStr(2), False, 10000);
  try
    (be as TVdbBackendV3).EnableChangeLog(True);
    for i := 1 to pumps do
    begin
      if not VdbReplPump(be, n, bi, msg) then
      begin
        WriteLn('CHILD PUMP FAIL: ', msg);
        Halt(2);
      end;
      if n = 0 then Break;
    end;
  finally
    be := nil;
  end;
  Halt(0);
end;

procedure ChildStart;
var
  be: IVdbBackend;
  ok: Boolean;
  msg: string;
  f: TStringList;
  res: string;
begin
  be := OpenRetry(ParamStr(2), False, 10000);
  try
    (be as TVdbBackendV3).EnableChangeLog(True);
    ok := VdbReplStart(be, True, ParamStr(3), ParamStr(4), msg);
    if ok then res := 'OK ' + msg else res := 'FAIL ' + msg;
    f := TStringList.Create;
    try
      f.Text := res;
      f.SaveToFile(ParamStr(5));
    finally
      f.Free;
    end;
    Halt(0);
  finally
    be := nil;
  end;
end;

var
  i: Integer;
begin
  { Cocuk surec modlari: GRoot'u SILMEZ, test kokunu temizlemez. }
  if ParamStr(1) = 'child-pump' then
    ChildPump;
  if ParamStr(1) = 'child-start' then
    ChildStart;

  GPass := 0;
  GFail := 0;
  GNotRun := 0;
  GRoot := IncludeTrailingPathDelimiter(GetCurrentDir) + 'build' +
    PathDelim + 'repl_v3' + PathDelim;
  WipeDir(GRoot);
  ForceDirectories(GRoot);
  SetLength(GKey, 32);
  for i := 0 to 31 do
    GKey[i] := Byte((i * 7 + 11) and $FF);

  WriteLn('BILGI SKILL13 repl_v3 kapisi basliyor');

  WriteLn('BILGI grup A: temel replikasyon');
  RunA;
  WriteLn('BILGI grup B: sira/bosluk/devir');
  RunB;
  WriteLn('BILGI grup C: bozulma/saldiri');
  RunC;
  WriteLn('BILGI grup D: es zamanlilik');
  RunD;
  WriteLn('BILGI grup E: cokme/kurtarma');
  RunE;
  WriteLn('BILGI grup F: standby yazma yasagi');
  RunF;
  WriteLn('BILGI grup G: sifreleme');
  RunG;
  WriteLn('BILGI grup H: tasima yolu guvenligi (baglanti/reparse)');
  RunH;
  WriteLn('BILGI grup I: gecikme/saglik tanisi (R-61)');
  RunI;
  WriteLn('BILGI grup J: ack''e bagli budama (R-62)');
  RunJ;
  WriteLn('BILGI grup K: SK19-02 WAL/ChangeLog durabilite sirasi');
  RunK;
  WriteLn('BILGI grup L: SK19-04 .vrgp taban adi MAC kapsami');
  RunL;
  WriteLn('BILGI grup M: SK19-03 sifreli gunluk nonce CSPRNG + sayac tasmasi');
  RunM;
  WriteLn('BILGI grup N: SK19-05 tasima nonce CSPRNG + tekrar korumasi');
  RunN;
  WriteLn('BILGI grup O: SK19-07 rol politikasi fail-closed');
  RunO;
  WriteLn('BILGI grup P: SK19-08 replikasyon runtime saglik/gap');
  RunP;
  WriteLn('BILGI grup Q: SK19-06 duz metin ChangeLog segment siniri');
  RunQ;
  WriteLn('BILGI grup R: SK19-09 surec canliligi / PID yeniden kullanimi');
  RunR;
  WriteLn('BILGI grup S: SK19-10 kilit sahip dosyasi fail-closed');
  RunS;
  WriteLn('BILGI grup T: SK19-11 dissal fencing siniri');
  RunT;

  WriteLn('SONUC: ', GPass, ' PASS, ', GFail, ' FAIL, ', GNotRun, ' NOTRUN');
  if GFail > 0 then
    Halt(1);
end.
