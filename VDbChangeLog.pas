unit VDbChangeLog;

{ VDB v4 - MANTIKSAL DEGISIM GUNLUGU (SQLite tarzi PITR/replikasyon temeli)

  NE: Veritabanindaki her COMMIT'in mantiksal kayitlarini (anahtar + eski
  deger + yeni deger + zaman damgasi) ayri bir gunluk dizinine yazar.
  Sayfa imajli WAL'den FARKI: WAL yalnizca son checkpoint'ten beri olan
  degisiklikleri tutar ve "hangi satir degisti" bilgisini vermez. Bu gunluk
  KALICIDIR, checkpoint'lerle silinmez ve satir duzeyindedir; boylece
    - RECOVER TO TIMESTAMP  (taban imaj + ileri replay),
    - AS OF TIMESTAMP/VERSION (gecmis okuma),
    - replikasyon (segment tasima)
  mumkun olur.

  DOSYA DUZENI:  <db>.log\seg-000001.vlog, seg-000002.vlog, ...
                 <db>.log\base\b-<seq>-<lsn>.odb   (taban imaj)

  KAYIT BICIMI (kucuk endian):
    Segment basligi 512 B: Magic 'VLG1' | Ver u32 | Gen u32 | SegNo u32 |
                           DbGuid u64 | CreatedTsMs i64 | CRC32(0..511)
    Kayit basligi 40 B   : Magic 'VLR1' | RecLen u32 | Seq u64 | TsMs i64 |
                           Kind u8 | Pad u8*3 | TableId u32 | Key u64
    Yuk (Kind'e gore)    :
      1 = PUT : OldLen u32 | NewLen u32 | Old | New
      2 = DEL : OldLen u32 | NewLen u32 | Old | (NewLen=0)
      3 = BASE: Gen u32 | DbLsn u32 | DbBytes u64 | NameLen u32 | Ad (UTF-8)
               (Seq/TsMs = tabanin gunlukteki noktasi)
    Crc32 u32            : baslik + yuk uzerinde

  GRUP (ISLEM) BUTUNLUGU:
    Bir commit'in kayitlari arasina 'VLG0' (END) kaydi konur. Replay yalniz
    END'i gorulmus VE sayisi tutan gruplari uygular; kesik kuyruk atilir.
    Yani yarim islem PITR/replikasyona SIZMAZ.

  TEMEL KURAL: Bu dosya TURETILMIS DEGIL, KALICI bir kayittir. Silinirse
  gecmis kaybolur (veri kaybi degil, PITR yetenegi kaybi). Bu yuzden
  otomatik silinmez/kirpilmaz; yalnizca segment rotasyonu olur.

  ANAHTAR SOZLESMESI: Replay KV duzeyindedir (anahtar + ham deger baytlari),
  yani SQL yeniden kodlamasi YOKTUR; vdbmig ile ayni guvence (bayt bayt).
}

{$mode delphi}{$H+}

interface

uses
  SysUtils, Classes, Generics.Collections, DateUtils, VDbCrc32, VDbSync,
  VDbCryptoTypes, VDbCryptoRandom, VDbCryptoCore
  {$IFDEF WINDOWS}, Windows{$ENDIF}
  {$IFDEF UNIX}, BaseUnix{$ENDIF}
  , SyncObjs;

const
  VDBLOG_DIR_SUFFIX   = '.log';
  VDBLOG_SEG_MAX      = 16 * 1024 * 1024;   // segment rotasyon esigi
  VDBLOG_SEG_HDR      = 512;
  VDBLOG_REC_HDR      = 40;
  VDBLOG_GROUP_MAX    = 128 * 1024 * 1024;  // tek grupta azami bellek
  VDBLOG_MAGIC_SEG    = LongWord($31474C56);  // 'VLG1'
  VDBLOG_MAGIC_REC    = LongWord($31524C56);  // 'VLR1'
  VDBLOG_MAGIC_END    = LongWord($30474C56);  // 'VLG0'
  VDBLOG_MAGIC_BASE   = LongWord($31424C56);  // 'VLB1'
  VDBLOG_VER          = 1;

  { v4 guvenlik: kimlik dogrulamali sifreleme (AES-256-CTR + HMAC-SHA256).
    Segment basliginda bayrak/anahtar kimligi, kayit yukunde nonce+tag. }
  VDBLOG_SEG_FLAG_ENC = LongWord(1);
  VDBLOG_ENC_NONCE    = 16;
  VDBLOG_ENC_TAG      = 32;
  VDBLOG_ENC_OVERHEAD = VDBLOG_ENC_NONCE + VDBLOG_ENC_TAG;

  VDBLOG_KIND_PUT     = 1;
  VDBLOG_KIND_DEL     = 2;
  VDBLOG_KIND_BASE    = 3;

type
  EVdbChangeLog = class(Exception);

  { v4: segment/kayit sifreleme baglami. Anahtar yoksa Encrypted=False ve
    bicim ESKI (duz metin) kalir; sifreli veritabani anahtari verilince
    yazici yeni segmenti sifreli acar, okuyucu segment basligindan karar verir. }
  TVdbLogCrypto = record
    Encrypted: Boolean;
    EncKey: TBytes;
    MacKey: TBytes;
    KeyId: QWord;
    NonceSalt: QWord;
    NonceCounter: QWord;
  end;

  TVdbLogEntry = record
    Kind: Byte;              // PUT / DEL / BASE
    Seq: Int64;              // commit (grup) sirasi; monoton
    TsMs: Int64;             // commit zamani (UTC, epoch ms)
    TableId: Integer;
    Key: QWord;
    OldVal: TBytes;
    NewVal: TBytes;
    // BASE icin
    Gen: LongWord;
    DbLsn: LongWord;
    DbBytes: Int64;
    BaseName: string;
    Flags: LongWord;         // bit0=1 -> nesil kopmasi (RESTORE); replay burada DURUR
  end;

  TVdbLogVisit = procedure(const E: TVdbLogEntry) of object;

  TVdbLogBase = record
    Seq: Int64;
    TsMs: Int64;
    Gen: LongWord;
    DbLsn: LongWord;
    DbBytes: Int64;
    Name: string;
    Flags: LongWord;
  end;

  TVdbLogBaseArray = array of TVdbLogBase;

  { v3.7: budama sonucu (olculen, tahmin degil). }
  TVdbLogPruneResult = record
    DroppedSegments: Integer;
    DroppedBaseFiles: Integer;
    BytesFreed: Int64;
  end;

  TVdbLogBaseNameArray = array of string;

  { v4 replikasyon: bir grubun HAM baytlari. Kayitlar yeniden kodlanmaz;
    tasima bayt bayt yapilir (goc ile ayni guvence). }
  TVdbLogRawGroup = record
    Seq: Int64;
    TsMs: Int64;
    Kind: Byte;             // VDBLOG_KIND_BASE = taban isareti; 0 = veri grubu
    Gen: LongWord;
    Flags: LongWord;
    BaseName: string;
    Data: TBytes;           // cerceveler (kayitlar [+ END]); taban icin tek BASE
  end;

  TVdbLogRawGroupArray = array of TVdbLogRawGroup;
  TVdbLogEntryArray = array of TVdbLogEntry;

  { ------------------------------------------------------------- yazici }
  TVdbChangeLog = class
  private
    FDbPath: string;
    FDir: string;
    FSeg: TFileStream;
    FSegNo: LongWord;
    FGroupBytes: Int64;
    FSegMax: Int64;             // rotasyon esigi (test icin degistirilebilir)
    { v3.23: segment uzunlugu izlenir; her yazimda FSeg.Size (GetFileSizeEx)
      cagirmak yerine sayac kullanilir. FBuf grup tamponu yeniden kullanilir. }
    FSegLen: Int64;
    FBuf: TBytes;
    FSeq: Int64;
    FGen: LongWord;
    FGuid: QWord;
    FInGroup: Boolean;
    FEnabled: Boolean;
    FSyncGroups: Boolean;
    FError: string;
    { P-68: kayitlar Add aninda DOGRUDAN FBuf'a yazilir; FGroup listesi ve
      FLocal gecici kaydi kalkti. FPos = tamponda yazim konumu, FCount =
      gruptaki kayit sayisi, FGroupSeq/FGroupTs = BeginGroup'ta donmus
      degerler (kayitlar sonradan yeniden yazilmadigi icin basta bellidir). }
    FPos: Integer;
    FCount: Integer;
    FGroupSeq: Int64;
    FGroupTs: Int64;
    FKey: TBytes;
    FCrypto: TVdbLogCrypto;
    function SegPath(No: LongWord): string;
    procedure WriteSegHeader(S: TFileStream; SegNo: LongWord);
    procedure OpenNewSeg(No: LongWord);
    function ScanTail(out ALastSeq: Int64; out ALastGen: LongWord;
      out ALastSeg: LongWord): Boolean;
    function BuildRec(AMagic: LongWord; AKind: Byte; ASeq, ATsMs: Int64;
      ATableId: Integer; AKey: QWord; const Payload: TBytes): TBytes;
    function TakePayload(Kind: Byte; const AOld, ANew: TBytes): TBytes;
    { P-68: FBuf'i FPos+ANeed bayt alacak kadar buyutur (geometrik). }
    procedure GrowBuf(ANeed: Integer);
    { P-68: tek kayit yazar — tum Add* yollari buradan gecer. Kayit Add
      aninda tampona yazilir; seq/ts FGroupSeq/FGroupTs'ten gelir. }
    procedure AppendChange(AKind: Byte; ATableId: Integer; AKey: QWord;
      AOld: PByte; AOldLen: Integer; ANew: PByte; ANewLen: Integer);
  public
    constructor Create;
    destructor Destroy; override;

    { ADbPath: .odb dosya yolu; gunluk <ADbPath>.log\ altina yazilir.
      ACreate=False ve dizin yoksa gunluk KAPALI kalir (Enabled=False) —
      sessizce baska yere yazmaz. }
    procedure Open(const ADbPath: string; ACreate: Boolean;
      const AKey: TBytes = nil);
    procedure Close;
    property Enabled: Boolean read FEnabled;
    property Dir: string read FDir;
    property LastSeq: Int64 read FSeq;
    property Generation: LongWord read FGen;
    property Guid: QWord read FGuid;
    property LastError: string read FError;
    { v3.19 — GRUP SONU fsync. VARSAYILAN False (hizli).
      True:  her grup END kaydindan sonra fsync — gunlugun diske yazildigi
             AN GARANTI. Bedeli: commit basina ~0,3 ms (olculdu).
      False: grup yalniz isletim sistemine yazilir; fsync SEGMENT
             ROTASYONUNDA (16 MB), Close'da ve acik Flush'ta yapilir.
             Boylece SUREC cokmesinde kayip YOKTUR (OS tamponu yasar);
             yalniz elektrik kesintisi/makine cokmesinde son segmentin
             (en fazla 16 MB) kuyrugu kaybolabilir. VERITABANI VERISI
             bundan ETKILENMEZ: WAL her commit'te fsync edilir; kayip
             yalniz PITR/gunluk kuyrugudur. }
    property SyncGroups: Boolean read FSyncGroups write FSyncGroups;
    property SegMax: Int64 read FSegMax write FSegMax;

    procedure BeginGroup;
    procedure AddPut(ATableId: Integer; AKey: QWord;
      const AOld, ANew: TBytes);
    { P-68: yeni-deger yolu icin ayirma yok — deger DOGRUDAN tampona
      kopyalanir (cagiran TBytes tahsis etmez). Eski deger yoktur. }
    procedure AddPutPtr(ATableId: Integer; AKey: QWord;
      ANew: PByte; ANewLen: Integer);
    { SKILL25: eski ve yeni deger isaretci+uzunluk — TBytes kopyasi yok. }
    procedure AddPutOldPtr(ATableId: Integer; AKey: QWord;
      AOld: PByte; AOldLen: Integer; ANew: PByte; ANewLen: Integer);
    procedure AddDel(ATableId: Integer; AKey: QWord; const AOld: TBytes);
    procedure AddDelPtr(ATableId: Integer; AKey: QWord;
      AOld: PByte; AOldLen: Integer);
    procedure AbortGroup;
    { Grubu diske yazar (SyncGroups=True ise fsync de eder). Basarida
      ASeq/ATsMs dolar.
      Gunluk kapaliysa True doner ve hicbir sey yapmaz. AEngineLsn: commit
      sonrasi motor LSN'i (END kaydinda saklanir; acilista bosluk denetimi). }
    function EndGroup(AEngineLsn: LongWord; out ASeq, ATsMs: Int64): Boolean;
    { Taban isareti. ABaseName: <log>\base\ altindaki dosya adi (cagiran
      kopyalamis olmali). Yeni Gen uretir; yeni Seq doner.
      AFlags bit0=1 = NESIL KOPMASI (RESTORE): replay bu tabanda DURUR. }
    function WriteBase(ADbLsn: LongWord; ADbBytes: Int64; ATsMs: Int64;
      AFlags: LongWord; const ABaseName: string): Int64;
    { REPLIKA: baska bir dugumun veri grubunu AYNEN ekler. Seq alanlari
      YEREL siraya cevrilir, END kaydinin motor LSN'i AEngineLsn yapilir ve
      her cercevenin CRC'si yeniden hesaplanir. Taban (BASE) kaydi KABUL
      EDILMEZ (taban kurulumu RESTORE ile yapilir).
      Basarida yeni yerel seq, hatada 0 + FError. }
    function AppendForeignGroup(const ARaw: TBytes;
      AEngineLsn: LongWord): Int64;
    procedure Flush;
  end;

  { ------------------------------------------------------------- okuyucu }
  TVdbLogReader = class
  private
    FDbPath: string;
    FDir: string;
    FKey: TBytes;
    FSegs: TList<LongWord>;
    function SegPath(No: LongWord): string;
    procedure CollectSegs;
    { v4: segment basligindan sifreleme baglami; anahtar yoksa/yanlissa False. }
    function CryptoForSeg(const AHdr: TBytes; out C: TVdbLogCrypto): Boolean;
    function ReadSegCrypto(S: TFileStream; out C: TVdbLogCrypto;
      out AHdr: TBytes): Boolean;
    { v3.7: bir segmentin ozeti (budama karari icin). }
    function SegSpan(const APath: string; out AMaxSeq, AMaxTs,
      ABytes: Int64; out ANames: TVdbLogBaseNameArray): Boolean;
    { R-62: ortak budama cekirdegi. Iki kural ayni ONEK guvenlik
      denetimlerini paylasir; yalniz sinir secimi farklidir. }
    function PruneCore(CutoffMs, MinSeq: Int64; KeepBases: Integer;
      out AR: TVdbLogPruneResult; out AErr: string): Boolean;
  public
    constructor Create(const ADbPath: string; const AKey: TBytes = nil);
    destructor Destroy; override;
    property Dir: string read FDir;
    function Exists: Boolean;
    function SegmentCount: Integer;
    { Son gecerli grubun sirasi ve o grubun END kaydindaki motor LSN'i.
      Hic grup yoksa False (yalniz taban isaretleri var). }
    function LastState(out ALastSeq: Int64; out ALastEndLsn: LongWord): Boolean;
    { Taban isaretlerini (BASE) sirayla dondurur. }
    function ListBases: TVdbLogBaseArray;
    { Gunlugu bastan sona okur; yalniz TAM gruplari ziyaret eder.
      FromSeq  : bu siradan KUCUK/ESIT gruplar atlanir (taban secimi).
      ToSeq    : bu siradan BUYUK gruplarda durulur (grup uygulanmaz).
      ToTsMs   : bu zamandan SONRAKI gruplarda durulur.
      BASE kayitlari Cb'ye ziyaret edilir; FromSeq'ten sonra gelen ve
      nesil kopmasi isaretli (Flags bit0) BASE kaydi replay'i DURDURUR.
      Donus: True = kesik/bozuk kuyruk ya da nesil kopmasi nedeniyle erken
      durdu (Reason anlatir); False = gunlugun sonuna kadar temiz okundu. }
    function Replay(FromSeq, ToSeq, ToTsMs: Int64; Cb: TVdbLogVisit;
      out AppliedGroups: Int64; out StoppedReason: string): Boolean;

    { v4 replikasyon: mevcut sira araligi (taban + tam gruplar). Yoksa False. }
    function SeqRange(out AMinSeq, AMaxSeq: Int64): Boolean;
    { FromSeq'ten BUYUK ilk AMaxGroups grubu HAM baytlariyla dondurur.
      Yalniz TAM gruplar doner (kesik kuyruk asla). Bellek siniri icin
      parti parti cagrilir; AMore = kesme sinirina takildik (daha olabilir). }
    function ExtractGroups(FromSeq: Int64; AMaxGroups: Integer;
      out AMore: Boolean): TVdbLogRawGroupArray;

    { v3.7: gunlukteki EN ESKI kaydin zamani (gunluk bos/okunamazsa False). }
    function OldestGroupTsMs(out ATsMs: Int64): Boolean;
    { v3.7: BUDAMA. Yalniz TAM segmentlerden olusan ONEK silinir; aktif
      (en yeni) segment ve yeni tabanin kapsadigi aralik korunur.
      CutoffMs : bu zamandan ESKI gruplar budanabilir; <=0 = zaman kurali kapali.
      KeepBases: en az bu kadar taban imaji korunur (>=1; oneri 2).
      Guvenlik: hic taban isareti yoksa HICBIR sey silinmez.
      Donus False: AErr'de neden; kismi silme olmus olabilir (AR dolu). }
    function Prune(CutoffMs: Int64; KeepBases: Integer;
      out AR: TVdbLogPruneResult; out AErr: string): Boolean;
    { R-62: REPLIKASYON ACK'INE BAGLI budama. Yalniz MinSeq'ten KUCUK
      gruplar (ve onlari kapsayan onek segmentleri) silinir. En yeni taban
      yine korunur: keepFrom = max(en yeni taban seq, MinSeq). Boylece
      PITR/taban zinciri bozulmaz ve zaten uygulanmis (ack'lenmis) veri
      budanir. MinSeq <= 0 ise hicbir sey silinmez. }
    function PruneToSeq(MinSeq: Int64; KeepBases: Integer;
      out AR: TVdbLogPruneResult; out AErr: string): Boolean;
  end;

function VdbLogNowMs: Int64;
function VdbLogDirOf(const ADbPath: string): string;

{ v3.7: gunluk budama - politika "N gun VEYA K taban imaji, hangisi daha
  uzun bir gecmis tutuyorsa". KeepDays <= 0 = zaman kurali kapali.
  VdbLogPruneAt: kesim noktasi ACIKCA verilir (test/operasyon icin). }
function VdbLogPruneAt(const ADbPath: string; CutoffMs: Int64;
  KeepBases: Integer; out AR: TVdbLogPruneResult;
  out AErr: string; const AKey: TBytes = nil): Boolean;
function VdbLogPrune(const ADbPath: string; KeepDays, KeepBases: Integer;
  out AR: TVdbLogPruneResult; out AErr: string;
  const AKey: TBytes = nil): Boolean;
{ R-62: ack'e bagli budama. Yalniz AMinSeq'ten KUCUK gruplar silinir;
  en yeni taban ve daha yeni her sey korunur. AMinSeq <= 0 -> False. }
function VdbLogPruneToSeq(const ADbPath: string; AMinSeq: Int64;
  KeepBases: Integer; out AR: TVdbLogPruneResult;
  out AErr: string; const AKey: TBytes = nil): Boolean;{ SQL 'AS OF TIMESTAMP' metnini gunluk zamanina (UTC unix ms) cevirir.
  Kabul: 'YYYY-MM-DD' | 'YYYY-MM-DD HH:MM' | 'YYYY-MM-DD HH:MM:SS[.mmm]'
  Ayirici olarak 'T' de olabilir, sonda 'Z' yok sayilir. }
function VdbLogParseTimestamp(const S: string; out Ms: Int64): Boolean;
{ Gunluk zamanini okunabilir yerel metne cevirir (hata mesajlari icin). }
function VdbLogFormatTimestamp(Ms: Int64): string;
{ v2 sozdiziminden gelen "duvar saati" epoch'unu (NowUnixMS kurali) GERCEK
  UTC epoch'a cevirir. Yalnizca PITR hedefi olarak kullanilir; hedef tarihteki
  yerel UTC farki (yaz saati dahil) uygulanir. }
function VdbLogWallMsToUtcMs(WallMs: Int64): Int64;

{ SK19-03: YALNIZ TEST kancalari. Uretimde False/0 kalir.
  VdbLogDebugFailNonceRandom: sifreli gunluk acilisinda CSPRNG cagrisi
    basarisiz sayilir -> gunluk fail-closed kapanir (duz metin fallback YOK).
  VdbLogDebugNonceCounter: 0 degilse sifreli acilista nonce sayaci bu
    degerle baslar -> sayac tasmasi reddi sinanir. }
var
  VdbLogDebugFailNonceRandom: Boolean;
  VdbLogDebugNonceCounter: QWord;

{ SK19-06: YALNIZ TEST kancasi (uretimde 0). >0 ise migration bu kadar
  segmenti donusturdukten sonra KESINTI taklit eder; ikinci kosu tamamlar
  (yeniden baslatilabilirlik sinanir). }
var
  VdbLogDebugMigrateAbortAfter: Integer;

{ SK19-06: DUZ METIN -> SIFRELI gunluk gecisi (acik, tek yonlu).
  Anahtar verilen bir veritabaninda gunlukte duz metin segment bulunmasi artik
  FAIL-CLOSED hatasidir (eski kayitlar diskte okunabilir kaliyordu). Bu islev
  TUM segmentleri ayni anahtarla sifreli bicime cevirir. Donusum SAF BAYT
  TRANSFORMUDUR: mantiksal kayitlar yeniden kodlanmaz; kayit basligi, seq,
  zaman, tur, tablo ve anahtar AYNEN korunur; yalniz yuk nonce + AES-CTR +
  HMAC ile sarilir. Her segment once .mig'e yazilir, ANAHTARLA bastan sona
  dogrulanir, sonra atomik yer degistirir; kaynak ancak tam dogrulanmis
  donusumden sonra silinir. Kesinti sonrasi yeniden cagrilabilir.
  AConverted: bu cagrida donusturulen segment sayisi (zaten sifreli olanlar
  sayilmaz). Hata: AErr'de neden; o ana kadarki segmentler donusmus olabilir. }
function VdbLogMigrateToEncrypted(const ADbPath: string; const AKey: TBytes;
  out AErr: string; out AConverted: Integer): Boolean;

{ REPLIKASYON: ham grup baytlarini kayitlara cozer (END atilir; taban
  kaydi cozulmez -> False). Basarida True. }
function VdbLogDecodeGroup(const AData: TBytes;
  out AEntries: TVdbLogEntryArray): Boolean;

implementation

function ReadOneRecordRaw(S: TStream; out E: TVdbLogEntry;
  out AIsEnd: Boolean; out EndCount: LongWord; out ARaw: TBytes;
  const C: TVdbLogCrypto): Boolean;
  forward;

function ReadOneRecord(S: TStream; out E: TVdbLogEntry;
  out AIsEnd: Boolean; out EndCount: LongWord;
  const C: TVdbLogCrypto): Boolean; forward;

function VdbLogNowMs: Int64;
var
  dt: TDateTime;
begin
  dt := LocalTimeToUniversal(Now);
  Result := Int64(DateTimeToUnix(dt, False)) * 1000 + MilliSecondOf(dt);
end;

function VdbLogDirOf(const ADbPath: string): string;
begin
  Result := ADbPath + VDBLOG_DIR_SUFFIX;
end;

function VdbLogParseTimestamp(const S: string; out Ms: Int64): Boolean;
var
  t: string;
  y, mo, d, h, mi, se, ms_: Integer;
  dt: TDateTime;
  i: Integer;
begin
  Ms := 0;
  Result := False;
  t := Trim(S);
  if (Length(t) >= 2) and (t[1] = '''') and (t[Length(t)] = '''') then
    t := Copy(t, 2, Length(t) - 2);
  t := StringReplace(t, 'T', ' ', [rfReplaceAll]);
  if (Length(t) > 0) and (t[Length(t)] = 'Z') then
    Delete(t, Length(t), 1);
  t := Trim(t);
  if Length(t) < 10 then Exit;
  if (t[5] <> '-') or (t[8] <> '-') then Exit;
  y := StrToIntDef(Copy(t, 1, 4), -1);
  mo := StrToIntDef(Copy(t, 6, 2), -1);
  d := StrToIntDef(Copy(t, 9, 2), -1);
  h := 0; mi := 0; se := 0; ms_ := 0;
  if Length(t) >= 16 then
  begin
    if t[11] <> ' ' then Exit;
    h := StrToIntDef(Copy(t, 12, 2), -1);
    mi := StrToIntDef(Copy(t, 15, 2), -1);
    if Length(t) >= 19 then
    begin
      if t[14] <> ':' then Exit;
      if t[17] <> ':' then Exit;
      se := StrToIntDef(Copy(t, 18, 2), -1);
      if Length(t) >= 20 then
      begin
        if t[20] <> '.' then Exit;
        i := Length(t) - 20;
        if (i < 1) or (i > 3) then Exit;
        ms_ := StrToIntDef(Copy(t, 21, i), -1);
        while i < 3 do
        begin
          ms_ := ms_ * 10;
          Inc(i);
        end;
      end;
    end
    else if t[14] <> ':' then
      Exit;
  end;
  if (y < 1970) or (y > 9999) or (mo < 1) or (mo > 12) or (d < 1) or (d > 31)
    or (h < 0) or (h > 23) or (mi < 0) or (mi > 59) or
    (se < 0) or (se > 59) or (ms_ < 0) or (ms_ > 999) then
    Exit;
  try
    dt := EncodeDateTime(y, mo, d, h, mi, se, ms_);
  except
    Exit;
  end;
  Ms := Int64(DateTimeToUnix(dt, False)) * 1000 + ms_;
  Result := True;
end;

function VdbLogFormatTimestamp(Ms: Int64): string;
var
  dt: TDateTime;
begin
  if Ms <= 0 then Exit('0');
  dt := UnixToDateTime(Ms div 1000, False);   { UTC -> yerel saat }
  Result := FormatDateTime('yyyy-mm-dd hh:nn:ss', dt) + '.' +
    Format('%.3d', [Ms mod 1000]);
end;

function VdbLogWallMsToUtcMs(WallMs: Int64): Int64;
var
  dt: TDateTime;
begin
  if WallMs <= 0 then Exit(0);
  { Duvar saati degerini alan olarak coz, sonra yerelden UTC'ye cevir. }
  dt := UnixToDateTime(WallMs div 1000, True);
  Result := Int64(DateTimeToUnix(dt, False)) * 1000 + (WallMs mod 1000);
end;

{ ------------------------------------------------------- bayt yardimcilari }

procedure PutU32(var B: TBytes; Pos: Integer; V: LongWord);
begin
  Move(V, B[Pos], 4);
end;procedure PutU64(var B: TBytes; Pos: Integer; V: QWord);
begin
  Move(V, B[Pos], 8);
end;

function ReadU32(const B: TBytes; Pos: Integer): LongWord;
begin
  Move(B[Pos], Result, 4);
end;

function ReadU64(const B: TBytes; Pos: Integer): QWord;
begin
  Move(B[Pos], Result, 8);
end;

function ReadI64(const B: TBytes; Pos: Integer): Int64;
begin
  Move(B[Pos], Result, 8);
end;

function RecPayloadLen(const AOld, ANew: TBytes): Integer;
begin
  Result := 8 + Length(AOld) + Length(ANew);
end;

{ ------------------------------------------------ v4 sifreleme yardimcilari }

function LogStrBytes(const S: string): TBytes;
var
  i: Integer;
begin
  SetLength(Result, Length(S));
  for i := 1 to Length(S) do
    Result[i - 1] := Ord(S[i]);
end;

procedure LogDerive(const AKey: TBytes; out C: TVdbLogCrypto);
var
  master, h: TBytes;
begin
  FillChar(C, SizeOf(C), 0);
  if Length(AKey) = 0 then Exit;
  if Length(AKey) > 64 then
    master := VDbSha256(AKey)
  else
  begin
    SetLength(master, Length(AKey));
    Move(AKey[0], master[0], Length(AKey));
  end;
  C.Encrypted := True;
  C.EncKey := VDbHmacSha256(master, LogStrBytes('VDBLOG-ENC-v1'));
  C.MacKey := VDbHmacSha256(master, LogStrBytes('VDBLOG-MAC-v1'));
  h := VDbSha256(master);
  Move(h[0], C.KeyId, 8);
end;

function LogCryptoForSeg(const AHdr: TBytes; const AKey: TBytes;
  out C: TVdbLogCrypto; AAllowPlain: Boolean = False): Boolean;
var
  flags: LongWord;
  keyId: QWord;
begin
  Result := False;
  FillChar(C, SizeOf(C), 0);
  if Length(AHdr) < VDBLOG_SEG_HDR then Exit;
  flags := ReadU32(AHdr, 32);
  if (flags and not VDBLOG_SEG_FLAG_ENC) <> 0 then Exit;
  if (flags and VDBLOG_SEG_FLAG_ENC) = 0 then
  begin
    { SK19-06: ANAHTAR verilmisse duz metin segment KABUL EDILMEZ. Eskiden
      burada kosulsuz Exit(True) vardi: sifreli veritabaninda kalmis eski duz
      metin segmentler okunmaya devam ediyordu (gecmis diskte acik). Simdi
      varsayilan FAIL-CLOSED; yalniz acik migration yolu (AAllowPlain) plaintext
      okur. Anahtar yoksa (sifresiz DB) davranis aynen korunur. }
    if Length(AKey) = 0 then Exit(True);
    Exit(AAllowPlain);
  end;
  if Length(AKey) = 0 then Exit;
  LogDerive(AKey, C);
  keyId := ReadU64(AHdr, 36);
  if C.KeyId <> keyId then
  begin
    FillChar(C, SizeOf(C), 0);
    Exit;
  end;
  Result := True;
end;

procedure LogNonce(var C: TVdbLogCrypto; out N: TBytes);
var
  ctr: QWord;
begin
  { SK19-03: sayac tasmasi REDDEDILIR. Sarmayi sessizce kabul etmek ayni
    salt altinda nonce'u TEKRARLARDI (CTR'de anahtar akisi yeniden kullanimi
    -> gizlilik kirilir). Fail-closed: sifreli gunluk yazimi durur; duz metin
    fallback YOK. }
  if C.NonceCounter = High(QWord) then
    raise EVdbChangeLog.Create(
      'degisim gunlugu: nonce sayaci tukendi (sifreli yazim durduruldu)');
  SetLength(N, VDBLOG_ENC_NONCE);
  Inc(C.NonceCounter);
  ctr := C.NonceCounter;
  Move(C.NonceSalt, N[0], 8);
  Move(ctr, N[8], 8);
end;

procedure LogXorInPlace(const AKey, ANonce: TBytes; P: PByte; ALen: Integer);
var
  ctx: TVdbAes256Ctr;
begin
  if ALen <= 0 then Exit;
  VDbAes256CtrInit(@AKey[0], @ANonce[0], ctx);
  VDbAes256CtrCrypt(ctx, P, P, ALen);
end;

function LogMac(const C: TVdbLogCrypto; AHdr: PByte;
  const AEnv: TBytes): TBytes;
var
  buf: TBytes;
begin
  SetLength(buf, VDBLOG_REC_HDR + Length(AEnv));
  Move(AHdr^, buf[0], VDBLOG_REC_HDR);
  if Length(AEnv) > 0 then
    Move(AEnv[0], buf[VDBLOG_REC_HDR], Length(AEnv));
  Result := VDbHmacSha256(C.MacKey, buf);
end;

function LogEqual32(const A, B: TBytes): Boolean;
var
  i, d: Integer;
begin
  Result := False;
  if (Length(A) <> 32) or (Length(B) <> 32) then Exit;
  d := 0;
  for i := 0 to 31 do
    d := d or (A[i] xor B[i]);
  Result := d = 0;
end;

{ Sifreli kayit yukunden duz metni cikarir; tag ONCE dogrulanir. }
function LogDecodePayload(const C: TVdbLogCrypto; const ARec: TBytes;
  APayloadLen: Integer; out APlain: TBytes): Boolean;
var
  tag, calc, nonce: TBytes;
  cipherLen: Integer;
begin
  APlain := nil;
  Result := False;
  if APayloadLen < 0 then Exit;
  if not C.Encrypted then
  begin
    APlain := Copy(ARec, VDBLOG_REC_HDR, APayloadLen);
    Exit(True);
  end;
  if APayloadLen < VDBLOG_ENC_OVERHEAD then Exit;
  SetLength(nonce, VDBLOG_ENC_NONCE);
  Move(ARec[VDBLOG_REC_HDR], nonce[0], VDBLOG_ENC_NONCE);
  cipherLen := APayloadLen - VDBLOG_ENC_OVERHEAD;
  SetLength(tag, VDBLOG_ENC_TAG);
  Move(ARec[VDBLOG_REC_HDR + VDBLOG_ENC_NONCE + cipherLen], tag[0],
    VDBLOG_ENC_TAG);
  calc := LogMac(C, @ARec[0], Copy(ARec, VDBLOG_REC_HDR,
    APayloadLen - VDBLOG_ENC_TAG));
  if not LogEqual32(tag, calc) then Exit;
  APlain := Copy(ARec, VDBLOG_REC_HDR + VDBLOG_ENC_NONCE, cipherLen);
  if cipherLen > 0 then
    LogXorInPlace(C.EncKey, nonce, @APlain[0], cipherLen);
  Result := True;
end;

{ ================================================================ yazici }

constructor TVdbChangeLog.Create;
begin
  inherited Create;
  FSeq := 0;
  FGen := 1;
  FGuid := 0;
  FEnabled := False;
  FSegNo := 0;
  FGroupBytes := 0;
  FPos := 0;
  FCount := 0;
  FSegMax := VDBLOG_SEG_MAX;
  FSyncGroups := False;
end;

destructor TVdbChangeLog.Destroy;
begin
  Close;
  inherited Destroy;
end;

function TVdbChangeLog.SegPath(No: LongWord): string;
begin
  Result := IncludeTrailingPathDelimiter(FDir) + 'seg-' +
    Format('%.6d', [No]) + '.vlog';
end;

procedure TVdbChangeLog.WriteSegHeader(S: TFileStream; SegNo: LongWord);
var
  h: TBytes;
  crc: LongWord;
begin
  SetLength(h, VDBLOG_SEG_HDR);
  FillChar(h[0], VDBLOG_SEG_HDR, 0);
  PutU32(h, 0, VDBLOG_MAGIC_SEG);
  PutU32(h, 4, VDBLOG_VER);
  PutU32(h, 8, FGen);
  PutU32(h, 12, SegNo);
  PutU64(h, 16, FGuid);
  PutU64(h, 24, QWord(VdbLogNowMs));
  if FCrypto.Encrypted then
  begin
    PutU32(h, 32, VDBLOG_SEG_FLAG_ENC);
    PutU64(h, 36, FCrypto.KeyId);
  end;
  crc := VDbCrc32OfBytes(h, VDBLOG_SEG_HDR - 4);
  PutU32(h, VDBLOG_SEG_HDR - 4, crc);
  S.WriteBuffer(h[0], VDBLOG_SEG_HDR);
end;

procedure TVdbChangeLog.OpenNewSeg(No: LongWord);
var
  p: string;
begin
  if FSeg <> nil then
  begin
    try
      VDbFlushStream(FSeg);
    except
    end;
    FreeAndNil(FSeg);
  end;
  p := SegPath(No);
  FSeg := TFileStream.Create(p, fmCreate or fmShareDenyNone);
  try
    WriteSegHeader(FSeg, No);
    VDbFlushStream(FSeg);
    VDbFlushDir(FDir);
  except
    FreeAndNil(FSeg);
    raise;
  end;
  FSegNo := No;
  FSegLen := FSeg.Size;
end;

{ Var olan segmentlerin sonunu okur: son grup sirasi, Gen ve segment no.
  Bozuk/kesik kuyruk sessizce atlanir (yalniz TAM gruplar gecerlidir). }
function LogTailState(S: TFileStream; out ASeq: Int64; out ALsn: LongWord;
  out AIsEnd: Boolean): Boolean;
const
  { Kuyruk penceresi: BASE yuku taban dosya adini da tasir; 2 KB fazlasiyla
    yeter (tipik taban adi < 40 bayt). }
  WINMAX = 2048;
var
  b, rec: TBytes;
  avail, win, off, rl: Integer;
  magic: LongWord;
  total: Int64;
begin
  Result := False;
  ASeq := 0;
  ALsn := 0;
  AIsEnd := False;
  total := S.Size;
  if total < VDBLOG_SEG_HDR + VDBLOG_REC_HDR + 8 then Exit;
  avail := Integer(total - VDBLOG_SEG_HDR);
  if avail > WINMAX then win := WINMAX else win := avail;
  S.Position := total - win;
  SetLength(b, win);
  if S.Read(b[0], win) <> win then Exit;
  { Kuyruktaki son kayit END (grup sonu) ya da BASE (checkpoint tabani)
    olabilir; ikisi de sira numarasini ve motor LSN'ini tasir. Aday baslangic
    ancak toplam uzunlugu dosya sonuna TAM oturuyorsa ve CRC tutuyorsa kabul
    edilir; aksi halde False -> cagiran tam tarama yapar (guvenli yol). }
  for off := win - (VDBLOG_REC_HDR + 8) downto 0 do
  begin
    magic := ReadU32(b, off);
    if (magic <> VDBLOG_MAGIC_END) and
       (magic <> VDBLOG_MAGIC_BASE) then Continue;
    rl := Integer(ReadU32(b, off + 4));
    if (rl < 0) or (off + VDBLOG_REC_HDR + rl + 4 <> win) then Continue;
    SetLength(rec, VDBLOG_REC_HDR + rl + 4);
    Move(b[off], rec[0], Length(rec));
    if ReadU32(rec, VDBLOG_REC_HDR + rl) <> VDbCrc32OfBytes(rec,
      VDBLOG_REC_HDR + rl) then Continue;
    ASeq := ReadI64(rec, 8);
    AIsEnd := (magic = VDBLOG_MAGIC_END);
    if AIsEnd then
      ALsn := LongWord(ReadU64(rec, 32))     { END: Key = motor LSN }
    else
      ALsn := ReadU32(rec, VDBLOG_REC_HDR + 4);  { BASE: yukte DbLsn }
    Exit(True);
  end;
end;

function TVdbChangeLog.ScanTail(out ALastSeq: Int64; out ALastGen: LongWord;
  out ALastSeg: LongWord): Boolean;
var
  sr: TSearchRec;
  segs: TList<LongWord>;
  i: Integer;
  p: string;
  S: TFileStream;
  hdr: TBytes;
  rl: Integer;
  kind: Integer;
  seq: Int64;
  tailLsn: LongWord;
  tailEnd: Boolean;

  procedure NoteSeg(const FileName: string);
  var
    v: LongWord;
  begin
    if Copy(FileName, 1, 4) <> 'seg-' then Exit;
    v := LongWord(StrToIntDef(Copy(FileName, 5, 6), 0));
    if v > 0 then segs.Add(v);
  end;

begin
  Result := False;
  ALastSeq := 0;
  ALastGen := 0;
  ALastSeg := 0;
  segs := TList<LongWord>.Create;
  try
    if FindFirst(IncludeTrailingPathDelimiter(FDir) + 'seg-*.vlog',
      faAnyFile, sr) = 0 then
    begin
      repeat
        if (sr.Attr and faDirectory) = 0 then NoteSeg(ExtractFileName(sr.Name));
      until FindNext(sr) <> 0;
      SysUtils.FindClose(sr);
    end;
    if segs.Count = 0 then Exit;
    segs.Sort;
    ALastSeg := segs[segs.Count - 1];
    for i := 0 to segs.Count - 1 do
    begin
      p := SegPath(segs[i]);
      if not FileExists(p) then Continue;
      S := TFileStream.Create(p, fmOpenRead or fmShareDenyNone);
      try
        SetLength(hdr, VDBLOG_SEG_HDR);
        if S.Read(hdr[0], VDBLOG_SEG_HDR) <> VDBLOG_SEG_HDR then Continue;
        if ReadU32(hdr, 0) <> VDBLOG_MAGIC_SEG then Continue;
        ALastGen := ReadU32(hdr, 8);
        FGuid := ReadU64(hdr, 16);
        { v3.5: KAPALI segment ise son sira numarasi O(1) okunur. Eskiden
          TUM gecmis her acilista bastan sona taraniyordu: 57 MB gunluk
          (600k kayit) acilisi 20 s'ye cikariyordu. Aktif segment (henuz
          END yazilmamis) tam taranir; boyutu tek segmentle sinirlidir. }
        if LogTailState(S, seq, tailLsn, tailEnd) then
        begin
          if seq > ALastSeq then ALastSeq := seq;
          Continue;
        end;
        SetLength(hdr, VDBLOG_REC_HDR);
        while S.Position + VDBLOG_REC_HDR <= S.Size do
        begin
          if S.Read(hdr[0], VDBLOG_REC_HDR) <> VDBLOG_REC_HDR then Break;
          kind := hdr[24];
          seq := ReadI64(hdr, 8);
          rl := Integer(ReadU32(hdr, 4));
          if (ReadU32(hdr, 0) = VDBLOG_MAGIC_END) or
             (ReadU32(hdr, 0) = VDBLOG_MAGIC_BASE) then
          begin
            if seq > ALastSeq then ALastSeq := seq;
          end
          else if ReadU32(hdr, 0) <> VDBLOG_MAGIC_REC then
            Break;
          if kind = VDBLOG_KIND_BASE then
            if seq > ALastSeq then ALastSeq := seq;
          if (rl < 0) or (S.Position + rl + 4 > S.Size) then Break;
          S.Position := S.Position + rl + 4;
        end;
      finally
        S.Free;
      end;
    end;
    Result := True;
  finally
    segs.Free;
  end;
end;

function NewLogGuid: QWord;
begin
  Randomize;
  Result := (QWord(Random(MaxInt)) shl 33) xor (QWord(Random(MaxInt)) shl 2)
    xor QWord(GetTickCount64) xor QWord(VdbLogNowMs);
end;

{ SK19-06: gunluk dizinindeki seg-NNNNNN.vlog numaralari (artan). }
function LogSegNos(const ADir: string): TList<LongWord>;
var
  sr: TSearchRec;
  v: LongWord;
begin
  Result := TList<LongWord>.Create;
  if FindFirst(IncludeTrailingPathDelimiter(ADir) + 'seg-*.vlog',
    faAnyFile, sr) = 0 then
  begin
    repeat
      if (sr.Attr and faDirectory) = 0 then
      begin
        if Copy(sr.Name, 1, 4) = 'seg-' then
        begin
          v := LongWord(StrToIntDef(Copy(sr.Name, 5, 6), 0));
          if v > 0 then Result.Add(v);
        end;
      end;
    until FindNext(sr) <> 0;
    SysUtils.FindClose(sr);
  end;
  Result.Sort;
end;

{ Bir segmentin 512 B basligini okur ve Magic + CRC dogrular. }
function LogSegHeader(const APath: string; out AHdr: TBytes;
  out AErr: string): Boolean;
var
  S: TFileStream;
begin
  Result := False;
  AHdr := nil;
  AErr := '';
  if not FileExists(APath) then
  begin
    AErr := 'segment yok: ' + APath;
    Exit;
  end;
  S := TFileStream.Create(APath, fmOpenRead or fmShareDenyNone);
  try
    SetLength(AHdr, VDBLOG_SEG_HDR);
    if S.Read(AHdr[0], VDBLOG_SEG_HDR) <> VDBLOG_SEG_HDR then
    begin
      AErr := 'segment basligi kesik: ' + APath;
      Exit;
    end;
    if ReadU32(AHdr, 0) <> VDBLOG_MAGIC_SEG then
    begin
      AErr := 'segment magic gecersiz: ' + APath;
      Exit;
    end;
    if ReadU32(AHdr, VDBLOG_SEG_HDR - 4) <>
       VDbCrc32OfBytes(AHdr, VDBLOG_SEG_HDR - 4) then
    begin
      AErr := 'segment basligi crc uyusmuyor: ' + APath;
      Exit;
    end;
    Result := True;
  finally
    S.Free;
  end;
end;

{ SK19-06: tum segmentlerin AYNI sifreleme modunda oldugunu dogrular.
  Karisik zincir (bir duz metin + bir sifreli) ve tek basina kalmis duz metin
  segment FAIL-CLOSED reddedilir: anahtar verilmisse duz metin okunamaz; anahtar
  yoksa sifreli segment okunamaz. }
function LogCheckSegChain(const ADir: string; const ACrypto: TVdbLogCrypto;
  out AErr: string): Boolean;
var
  segs: TList<LongWord>;
  i: Integer;
  hdr: TBytes;
  flags: LongWord;
begin
  Result := False;
  AErr := '';
  segs := LogSegNos(ADir);
  try
    for i := 0 to segs.Count - 1 do
    begin
      if not LogSegHeader(IncludeTrailingPathDelimiter(ADir) + 'seg-' +
        Format('%.6d', [segs[i]]) + '.vlog', hdr, AErr) then
        Exit;
      flags := ReadU32(hdr, 32);
      if (flags and not VDBLOG_SEG_FLAG_ENC) <> 0 then
      begin
        AErr := 'segment bilinmeyen bayrak tasiyor';
        Exit;
      end;
      if (flags and VDBLOG_SEG_FLAG_ENC) <> 0 then
      begin
        if not ACrypto.Encrypted then
        begin
          AErr := 'degisim gunlugu sifreli; veritabani anahtari yok';
          Exit;
        end;
        if ReadU64(hdr, 36) <> ACrypto.KeyId then
        begin
          AErr := 'degisim gunlugu anahtar kimligi uyusmuyor';
          Exit;
        end;
      end
      else if ACrypto.Encrypted then
      begin
        AErr := 'degisim gunlugu duz metin segment iceriyor ' +
          '(sifreleme zorunlu; VdbLogMigrateToEncrypted ile donusturun)';
        Exit;
      end;
    end;
    Result := True;
  finally
    segs.Free;
  end;
end;

procedure TVdbChangeLog.Open(const ADbPath: string; ACreate: Boolean;
  const AKey: TBytes);
var
  lastSeq: Int64;
  lastGen, lastSeg: LongWord;
  hdr, tmpKey, saltBytes: TBytes;
  segCrypto: TVdbLogCrypto;
  segFlags: LongWord;
  segKeyId: QWord;
  chainErr: string;
begin
  Close;
  FDbPath := ADbPath;
  FDir := VdbLogDirOf(ADbPath);
  FEnabled := False;
  FError := '';
  SetLength(FKey, Length(AKey));
  if Length(AKey) > 0 then
    Move(AKey[0], FKey[0], Length(AKey));
  LogDerive(FKey, FCrypto);
  if FCrypto.Encrypted then
  begin
    { SK19-03: nonce salt'i CSPRNG'DEN gelir (Windows CryptoAPI /
      /dev/urandom; provider varsa onun CSPRNG'si). ONCEDEN zaman +
      GetTickCount64 + Random(MaxInt) karisimiydi: kriptografik degildi ve
      ayni saat tikinde acilan iki surec AYNI salt'i (ve sayac 0'dan
      basladigi icin AYNI nonce'lari) uretebiliyordu -> CTR gizliligi
      kirilirdi. Kaynak hatasi FAIL-CLOSED: gunluk acilmaz (FError) ve
      duz metin fallback YAPILMAZ. On-disk bicim DEGISMEDI (nonce yine
      16 bayt: salt 8 + sayac 8), bu yuzden surum yukseltmesi gerekmez. }
    if VdbLogDebugFailNonceRandom then
    begin
      FError := 'nonce salt uretilemedi (CSPRNG): test enjeksiyonu';
      Exit;
    end;
    saltBytes := nil;
    try
      VDbCryptoOsRandomBytes(saltBytes, 8);
    except
      on E: Exception do
      begin
        FError := 'nonce salt uretilemedi (CSPRNG): ' + E.Message;
        Exit;
      end;
    end;
    if Length(saltBytes) <> 8 then
    begin
      FError := 'nonce salt uretilemedi (CSPRNG): eksik bayt';
      Exit;
    end;
    FCrypto.NonceSalt := ReadU64(saltBytes, 0);
    FCrypto.NonceCounter := 0;
    { Yalniz test: sayac tasmasi reddini sinamak icin baslangic degeri. }
    if VdbLogDebugNonceCounter <> 0 then
      FCrypto.NonceCounter := VdbLogDebugNonceCounter;
  end;
  if not DirectoryExists(FDir) then
  begin
    if not ACreate then Exit;
    if not ForceDirectories(IncludeTrailingPathDelimiter(FDir) + 'base') then
    begin
      FError := 'gunluk dizini olusturulamadi: ' + FDir;
      Exit;
    end;
    FGuid := NewLogGuid;
    FGen := 1;
    FSeq := 0;
    OpenNewSeg(1);
    FEnabled := True;
    Exit;
  end;
  ForceDirectories(IncludeTrailingPathDelimiter(FDir) + 'base');
  { SK19-06: TUM segment zinciri tek sifreleme modunda olmali. Eskiden yalniz
    son segment denetleniyor, duz metin segment sessizce ATLANIP yeni sifreli
    segment aciliyordu: eski kayitlar diskte duz metin kalip okunabiliyordu.
    Simdi karisik zincir ve duz metin segment FAIL-CLOSED. }
  if not LogCheckSegChain(FDir, FCrypto, chainErr) then
  begin
    FError := chainErr;
    Exit;
  end;
  if not ScanTail(lastSeq, lastGen, lastSeg) then
  begin
    FGuid := NewLogGuid;
    FGen := 1;
    FSeq := 0;
    OpenNewSeg(1);
    FEnabled := True;
    Exit;
  end;
  FSeq := lastSeq;
  if lastGen = 0 then lastGen := 1;
  FGen := lastGen;
  if lastSeg = 0 then lastSeg := 1;
  try
    FSeg := TFileStream.Create(SegPath(lastSeg),
      fmOpenReadWrite or fmShareDenyNone);
    FSeg.Seek(0, soEnd);
    FSegNo := lastSeg;
    FSegLen := FSeg.Size;
  except
    on E: Exception do
    begin
      FError := 'gunluk segmenti acilamadi: ' + E.Message;
      Exit;
    end;
  end;
  { v4: son segmentin sifreleme modu bizimkinden farkliysa (eski duz metin
    gunluk + sifreli acilis ya da tersi) o segmente EKLEME YAPILAMAZ:
    kayit bicimi segment basligiyla belirlenir. Yeni segment acilir.
    Sifreli segmentin anahtar kimligi farkliysa acikca hata verilir. }
  if FSeg.Size >= VDBLOG_SEG_HDR then
  begin
    SetLength(hdr, VDBLOG_SEG_HDR);
    FSeg.Position := 0;
    if FSeg.Read(hdr[0], VDBLOG_SEG_HDR) = VDBLOG_SEG_HDR then
    begin
      segFlags := ReadU32(hdr, 32);
      segKeyId := ReadU64(hdr, 36);
      if (segFlags and VDBLOG_SEG_FLAG_ENC) <> 0 then
      begin
        if not FCrypto.Encrypted then
        begin
          FError := 'degisim gunlugu sifreli; veritabani anahtari yok';
          FSeg.Free;
          FSeg := nil;
          Exit;
        end;
        if segKeyId <> FCrypto.KeyId then
        begin
          FError := 'degisim gunlugu anahtar kimligi uyusmuyor';
          FSeg.Free;
          FSeg := nil;
          Exit;
        end;
      end
      else if FCrypto.Encrypted then
      begin
        { SK19-06: SESSIZ ATLAMA YOK. Son segment duz metinse yeni segment
          acmak eski kayitlari acik birakirdi; migration acikca yapilmali. }
        FError := 'degisim gunlugu duz metin segment iceriyor ' +
          '(sifreleme zorunlu; VdbLogMigrateToEncrypted ile donusturun)';
        FreeAndNil(FSeg);
        Exit;
      end;
    end;
    FSeg.Position := FSeg.Size;
  end;
  FEnabled := True;
end;

procedure TVdbChangeLog.Flush;
begin
  if FSeg <> nil then
    VDbFlushStream(FSeg);
end;

procedure TVdbChangeLog.Close;
begin
  if FInGroup then AbortGroup;
  if FSeg <> nil then
  begin
    try
      VDbFlushStream(FSeg);
    except
    end;
    FreeAndNil(FSeg);
  end;
  FEnabled := False;
end;

function TVdbChangeLog.BuildRec(AMagic: LongWord; AKind: Byte; ASeq, ATsMs: Int64;
  ATableId: Integer; AKey: QWord; const Payload: TBytes): TBytes;
var
  total, plainLen, envLen: Integer;
  crc: LongWord;
  nonce, env, tag: TBytes;
begin
  plainLen := Length(Payload);
  if FCrypto.Encrypted then
  begin
    envLen := VDBLOG_ENC_OVERHEAD + plainLen;
    total := VDBLOG_REC_HDR + envLen + 4;
    SetLength(Result, total);
    FillChar(Result[0], VDBLOG_REC_HDR, 0);
    PutU32(Result, 0, AMagic);
    PutU32(Result, 4, LongWord(envLen));
    Move(ASeq, Result[8], 8);
    Move(ATsMs, Result[16], 8);
    Result[24] := AKind;
    PutU32(Result, 28, LongWord(ATableId));
    PutU64(Result, 32, AKey);
    LogNonce(FCrypto, nonce);
    Move(nonce[0], Result[VDBLOG_REC_HDR], VDBLOG_ENC_NONCE);
    if plainLen > 0 then
      Move(Payload[0], Result[VDBLOG_REC_HDR + VDBLOG_ENC_NONCE], plainLen);
    if plainLen > 0 then
      LogXorInPlace(FCrypto.EncKey, nonce,
        @Result[VDBLOG_REC_HDR + VDBLOG_ENC_NONCE], plainLen);
    env := Copy(Result, VDBLOG_REC_HDR, envLen - VDBLOG_ENC_TAG);
    tag := LogMac(FCrypto, @Result[0], env);
    Move(tag[0], Result[VDBLOG_REC_HDR + envLen - VDBLOG_ENC_TAG],
      VDBLOG_ENC_TAG);
    crc := VDbCrc32OfBytes(Result, total - 4);
    PutU32(Result, total - 4, crc);
    Exit;
  end;
  total := VDBLOG_REC_HDR + plainLen + 4;
  SetLength(Result, total);
  FillChar(Result[0], VDBLOG_REC_HDR, 0);
  PutU32(Result, 0, AMagic);;
  PutU32(Result, 4, LongWord(plainLen));
  Move(ASeq, Result[8], 8);
  Move(ATsMs, Result[16], 8);
  Result[24] := AKind;
  PutU32(Result, 28, LongWord(ATableId));
  PutU64(Result, 32, AKey);
  if plainLen > 0 then
    Move(Payload[0], Result[VDBLOG_REC_HDR], plainLen);
  crc := VDbCrc32OfBytes(Result, total - 4);
  PutU32(Result, total - 4, crc);
end;

function TVdbChangeLog.TakePayload(Kind: Byte; const AOld,
  ANew: TBytes): TBytes;
begin
  SetLength(Result, RecPayloadLen(AOld, ANew));
  PutU32(Result, 0, LongWord(Length(AOld)));
  if Kind = VDBLOG_KIND_PUT then
    PutU32(Result, 4, LongWord(Length(ANew)))
  else
    PutU32(Result, 4, 0);
  if Length(AOld) > 0 then
    Move(AOld[0], Result[8], Length(AOld));
  if (Kind = VDBLOG_KIND_PUT) and (Length(ANew) > 0) then
    Move(ANew[0], Result[8 + Length(AOld)], Length(ANew));
end;

{ v3.10 (2026-10-26): grup kodlamasi YERINDE. ONCEDEN her satir icin
  TakePayload (1 bellek ayirma + 2 kopya) ve BuildRec (1 bellek ayirma +
  kopya) cagriliyor, sonra ucuncu kez grup tamponuna kopyalaniyordu:
  satir basina 2 ayirma + 3 kopya. Bu yardimci kaydi dogrudan grup
  tamponuna yazar; uretilen baytlar BuildRec+TakePayload ile BIREBIR
  aynidir (alan alan ayni sira, ayni CRC).
  P-68: TBytes yerine isaretciler — bos dizi icin @Dizi[0] riski yok. }
function PutChangeRecAt(var Buf: TBytes; Pos: Integer; AMagic: LongWord;
  AKind: Byte; ASeq, ATsMs: Int64; ATableId: Integer; AKey: QWord;
  AOld: PByte; AOldLen: Integer; ANew: PByte; ANewLen: Integer;
  var C: TVdbLogCrypto): Integer;
var
  payloadLen, recLen, envLen, p: Integer;
  nonce, env, tag: TBytes;
begin
  payloadLen := 8 + AOldLen;
  if AKind = VDBLOG_KIND_PUT then Inc(payloadLen, ANewLen);
  if C.Encrypted then
  begin
    envLen := VDBLOG_ENC_OVERHEAD + payloadLen;
    recLen := VDBLOG_REC_HDR + envLen + 4;
    FillChar(Buf[Pos], VDBLOG_REC_HDR, 0);
    PutU32(Buf, Pos, AMagic);
    PutU32(Buf, Pos + 4, LongWord(envLen));
    Move(ASeq, Buf[Pos + 8], 8);
    Move(ATsMs, Buf[Pos + 16], 8);
    Buf[Pos + 24] := AKind;
    PutU32(Buf, Pos + 28, LongWord(ATableId));
    PutU64(Buf, Pos + 32, AKey);
    LogNonce(C, nonce);
    Move(nonce[0], Buf[Pos + VDBLOG_REC_HDR], VDBLOG_ENC_NONCE);
    p := Pos + VDBLOG_REC_HDR + VDBLOG_ENC_NONCE;
    PutU32(Buf, p, LongWord(AOldLen));
    if AKind = VDBLOG_KIND_PUT then
      PutU32(Buf, p + 4, LongWord(ANewLen))
    else
      PutU32(Buf, p + 4, 0);
    Inc(p, 8);
    if AOldLen > 0 then
    begin
      Move(AOld^, Buf[p], AOldLen);
      Inc(p, AOldLen);
    end;
    if (AKind = VDBLOG_KIND_PUT) and (ANewLen > 0) then
    begin
      Move(ANew^, Buf[p], ANewLen);
      Inc(p, ANewLen);
    end;
    LogXorInPlace(C.EncKey, nonce,
      @Buf[Pos + VDBLOG_REC_HDR + VDBLOG_ENC_NONCE], payloadLen);
    env := Copy(Buf, Pos + VDBLOG_REC_HDR, envLen - VDBLOG_ENC_TAG);
    tag := LogMac(C, @Buf[Pos], env);
    Move(tag[0], Buf[Pos + VDBLOG_REC_HDR + envLen - VDBLOG_ENC_TAG],
      VDBLOG_ENC_TAG);
    PutU32(Buf, Pos + recLen - 4, VDbCrc32Of(Buf[Pos], recLen - 4));
    Exit(Pos + recLen);
  end;
  recLen := VDBLOG_REC_HDR + payloadLen + 4;
  FillChar(Buf[Pos], VDBLOG_REC_HDR, 0);
  PutU32(Buf, Pos, AMagic);
  PutU32(Buf, Pos + 4, LongWord(payloadLen));
  Move(ASeq, Buf[Pos + 8], 8);
  Move(ATsMs, Buf[Pos + 16], 8);
  Buf[Pos + 24] := AKind;
  PutU32(Buf, Pos + 28, LongWord(ATableId));
  PutU64(Buf, Pos + 32, AKey);
  p := Pos + VDBLOG_REC_HDR;
  PutU32(Buf, p, LongWord(AOldLen));
  if AKind = VDBLOG_KIND_PUT then
    PutU32(Buf, p + 4, LongWord(ANewLen))
  else
    PutU32(Buf, p + 4, 0);
  Inc(p, 8);
  if AOldLen > 0 then
  begin
    Move(AOld^, Buf[p], AOldLen);
    Inc(p, AOldLen);
  end;
  if (AKind = VDBLOG_KIND_PUT) and (ANewLen > 0) then
  begin
    Move(ANew^, Buf[p], ANewLen);
    Inc(p, ANewLen);
  end;
  PutU32(Buf, Pos + recLen - 4, VDbCrc32Of(Buf[Pos], recLen - 4));
  Result := Pos + recLen;
end;

function BytesPtr(const B: TBytes): PByte;
begin
  if Length(B) > 0 then Result := @B[0] else Result := nil;
end;

procedure TVdbChangeLog.GrowBuf(ANeed: Integer);
var
  cap, ncap: Integer;
begin
  cap := Length(FBuf);
  if FPos + ANeed <= cap then Exit;
  { P-64 tarzi geometrik buyume: 1M satirlik grupta (~70 MB) ~20 buyume
    yerine log2 adim; her buyume tum blogu tasir. }
  ncap := cap * 2;
  if ncap < FPos + ANeed then ncap := FPos + ANeed;
  Inc(ncap, 512);
  SetLength(FBuf, ncap);
end;

procedure TVdbChangeLog.AppendChange(AKind: Byte; ATableId: Integer;
  AKey: QWord; AOld: PByte; AOldLen: Integer; ANew: PByte; ANewLen: Integer);
var
  payloadLen, recLen: Integer;
begin
  if not FInGroup then Exit;
  payloadLen := 8 + AOldLen;
  if AKind = VDBLOG_KIND_PUT then Inc(payloadLen, ANewLen);
  recLen := VDBLOG_REC_HDR + payloadLen + 4;
  if FCrypto.Encrypted then
    Inc(recLen, VDBLOG_ENC_OVERHEAD);
  FGroupBytes := FGroupBytes + recLen;
  if FGroupBytes > VDBLOG_GROUP_MAX then
    raise EVdbChangeLog.Create(Format(
      'degisim gunlugu: tek islem %d bayti asti (sinir %d)',
      [FGroupBytes, VDBLOG_GROUP_MAX]));
  GrowBuf(recLen);
  FPos := PutChangeRecAt(FBuf, FPos, VDBLOG_MAGIC_REC, AKind,
    FGroupSeq, FGroupTs, ATableId, AKey, AOld, AOldLen, ANew, ANewLen,
    FCrypto);
  Inc(FCount);
end;

procedure TVdbChangeLog.BeginGroup;
begin
  if not FEnabled then Exit;
  if FInGroup then AbortGroup;
  FPos := 0;
  FCount := 0;
  FGroupBytes := 0;
  { P-68: seq/ts artik BeginGroup'ta doner — kayitlar Add aninda tam
    yazildigi icin sonradan eklenemez. Deger eski yolla ayni: seq=FSeq+1
    (FSeq yalniz EndGroup'ta ilerler), ts=grup zamani. }
  FGroupSeq := FSeq + 1;
  FGroupTs := VdbLogNowMs;
  FInGroup := True;
end;

procedure TVdbChangeLog.AddPut(ATableId: Integer; AKey: QWord;
  const AOld, ANew: TBytes);
begin
  AppendChange(VDBLOG_KIND_PUT, ATableId, AKey,
    BytesPtr(AOld), Length(AOld), BytesPtr(ANew), Length(ANew));
end;

procedure TVdbChangeLog.AddPutPtr(ATableId: Integer; AKey: QWord;
  ANew: PByte; ANewLen: Integer);
begin
  AppendChange(VDBLOG_KIND_PUT, ATableId, AKey, nil, 0, ANew, ANewLen);
end;

procedure TVdbChangeLog.AddPutOldPtr(ATableId: Integer; AKey: QWord;
  AOld: PByte; AOldLen: Integer; ANew: PByte; ANewLen: Integer);
begin
  AppendChange(VDBLOG_KIND_PUT, ATableId, AKey, AOld, AOldLen, ANew, ANewLen);
end;

procedure TVdbChangeLog.AddDel(ATableId: Integer; AKey: QWord;
  const AOld: TBytes);
begin
  AppendChange(VDBLOG_KIND_DEL, ATableId, AKey,
    BytesPtr(AOld), Length(AOld), nil, 0);
end;

procedure TVdbChangeLog.AddDelPtr(ATableId: Integer; AKey: QWord;
  AOld: PByte; AOldLen: Integer);
begin
  AppendChange(VDBLOG_KIND_DEL, ATableId, AKey, AOld, AOldLen, nil, 0);
end;

procedure TVdbChangeLog.AbortGroup;
begin
  FPos := 0;
  FCount := 0;
  FGroupBytes := 0;
  FInGroup := False;
end;

function TVdbChangeLog.EndGroup(AEngineLsn: LongWord;
  out ASeq, ATsMs: Int64): Boolean;
var
  total, pos, recLen: Integer;
  nonce, env, tag: TBytes;
  seq, ts: Int64;
  posBefore: Int64;
begin
  ASeq := FSeq;
  ATsMs := 0;
  Result := True;
  if not FEnabled then Exit;
  if not FInGroup then Exit;
  if FCount = 0 then
  begin
    FInGroup := False;
    Exit;
  end;
  seq := FGroupSeq;
  ts := FGroupTs;
  { P-68: kayitlar Add aninda zaten FBuf'ta; yalnizca END kaydi eklenir
    ve tampon TEK seferde yazilir. Satir listesi dolasimi, kayit kopyasi
    ve yeniden boyut hesabi yok. }
  { v3.30 SPRINT B/3: END kaydi dogrudan grup tamponuna yazilir. ONCEDEN
    her commit'te (a) SetLength(payload, 4), (b) BuildRec icinde ikinci bir
    SetLength + FillChar + CRC, (c) Move ile ucuncu kopya vardi — satir basina
    2 bellek ayirmasi + 1 kopya. Alanlar BuildRec ile BIREBIR ayni
    (magic/boy/seq/ts/kind/tableId/LSN/payload/CRC, ayni sira). }
  if FCrypto.Encrypted then
  begin
    recLen := VDBLOG_REC_HDR + VDBLOG_ENC_OVERHEAD + 4 + 4;
    GrowBuf(recLen);
    pos := FPos;
    FillChar(FBuf[pos], VDBLOG_REC_HDR, 0);
    PutU32(FBuf, pos, VDBLOG_MAGIC_END);
    PutU32(FBuf, pos + 4, LongWord(VDBLOG_ENC_OVERHEAD + 4));
    Move(seq, FBuf[pos + 8], 8);
    Move(ts, FBuf[pos + 16], 8);
    FBuf[pos + 24] := 0;
    PutU32(FBuf, pos + 28, 0);
    PutU64(FBuf, pos + 32, AEngineLsn);
    LogNonce(FCrypto, nonce);
    Move(nonce[0], FBuf[pos + VDBLOG_REC_HDR], VDBLOG_ENC_NONCE);
    PutU32(FBuf, pos + VDBLOG_REC_HDR + VDBLOG_ENC_NONCE, LongWord(FCount));
    LogXorInPlace(FCrypto.EncKey, nonce,
      @FBuf[pos + VDBLOG_REC_HDR + VDBLOG_ENC_NONCE], 4);
    env := Copy(FBuf, pos + VDBLOG_REC_HDR,
      VDBLOG_ENC_OVERHEAD + 4 - VDBLOG_ENC_TAG);
    tag := LogMac(FCrypto, @FBuf[pos], env);
    Move(tag[0], FBuf[pos + VDBLOG_REC_HDR + VDBLOG_ENC_OVERHEAD + 4 -
      VDBLOG_ENC_TAG], VDBLOG_ENC_TAG);
    PutU32(FBuf, pos + recLen - 4, VDbCrc32Of(FBuf[pos], recLen - 4));
  end
  else
  begin
    recLen := VDBLOG_REC_HDR + 4 + 4;
    GrowBuf(recLen);
    pos := FPos;
    FillChar(FBuf[pos], VDBLOG_REC_HDR, 0);
    PutU32(FBuf, pos, VDBLOG_MAGIC_END);
    PutU32(FBuf, pos + 4, 4);
    Move(seq, FBuf[pos + 8], 8);
    Move(ts, FBuf[pos + 16], 8);
    FBuf[pos + 24] := 0;
    PutU32(FBuf, pos + 28, 0);
    PutU64(FBuf, pos + 32, AEngineLsn);
    PutU32(FBuf, pos + VDBLOG_REC_HDR, LongWord(FCount));
    PutU32(FBuf, pos + recLen - 4, VDbCrc32Of(FBuf[pos], recLen - 4));
  end;
  total := pos + recLen;
  try
    if FSeg = nil then
      OpenNewSeg(FSegNo + 1);
    posBefore := FSegLen;
    FSeg.WriteBuffer(FBuf[0], total);
    Inc(FSegLen, total);
    if FSyncGroups then
      VDbFlushStream(FSeg);
    if FSegLen >= FSegMax then
      OpenNewSeg(FSegNo + 1);
  except
    on E: Exception do
    begin
      FError := 'degisim gunlugu yazilamadi: ' + E.Message;
      { Yarim grup birakma: kuyruk kesilirse sonraki gruplar da okunamaz. }
      try
        if (FSeg <> nil) and (FSegLen > posBefore) then
        begin
          FSeg.Size := posBefore;
          FSegLen := posBefore;
        end;
      except
      end;
      AbortGroup;
      Exit(False);
    end;
  end;
  FSeq := seq;
  ASeq := seq;
  ATsMs := ts;
  FPos := 0;
  FCount := 0;
  FGroupBytes := 0;
  FInGroup := False;
end;

function TVdbChangeLog.WriteBase(ADbLsn: LongWord; ADbBytes: Int64;
  ATsMs: Int64; AFlags: LongWord; const ABaseName: string): Int64;
var
  payload, rec: TBytes;
  seq: Int64;
  nb: Integer;
begin
  Result := FSeq;
  if not FEnabled then Exit;
  if FInGroup then AbortGroup;
  seq := FSeq + 1;
  if ATsMs <= 0 then ATsMs := VdbLogNowMs;
  nb := Length(ABaseName);
  SetLength(payload, 24 + nb);
  Inc(FGen);
  PutU32(payload, 0, FGen);
  PutU32(payload, 4, ADbLsn);
  PutU64(payload, 8, QWord(ADbBytes));
  PutU32(payload, 16, AFlags);
  PutU32(payload, 20, LongWord(nb));
  if nb > 0 then
    Move(ABaseName[1], payload[24], nb);
  rec := BuildRec(VDBLOG_MAGIC_BASE, VDBLOG_KIND_BASE, seq, ATsMs, 0, 0, payload);
  if FSeg = nil then
    OpenNewSeg(FSegNo + 1);
  FSeg.WriteBuffer(rec[0], Length(rec));
  Inc(FSegLen, Length(rec));
  VDbFlushStream(FSeg);
  FSeq := seq;
  Result := seq;
end;

{ REPLIKA: yabanci grubu yerel siraya cevirerek yaz.
  Cerceve duzeni: 40 B baslik | yuk (RecLen) | Crc32
  Baslikta: Magic u32 @0, RecLen u32 @4, Seq i64 @8, TsMs i64 @16.
  END kaydinda Key (u64 @32) = motor LSN. }
function TVdbChangeLog.AppendForeignGroup(const ARaw: TBytes;
  AEngineLsn: LongWord): Int64;
var
  ms: TMemoryStream;
  frame, payload: TBytes;
  pos, fl, rl, n, tid: Integer;
  magic: LongWord;
  newSeq, ts: Int64;
  kind: Byte;
  keyv: QWord;
  crc: LongWord;
  total: Int64;
  posBefore: Int64;
begin
  Result := 0;
  FError := '';
  if not FEnabled then
  begin
    FError := 'degisim gunlugu kapali';
    Exit;
  end;
  if FInGroup then
  begin
    FError := 'acik grup varken replika grubu eklenemez';
    Exit;
  end;
  n := Length(ARaw);
  if n < VDBLOG_REC_HDR + 4 then
  begin
    FError := 'replika grubu cok kisa';
    Exit;
  end;
  if ReadU32(ARaw, 0) = VDBLOG_MAGIC_BASE then
  begin
    FError := 'taban kaydi replika gunlugune eklenemez (RESTORE kullanin)';
    Exit;
  end;
  newSeq := FSeq + 1;
  ms := TMemoryStream.Create;
  try
    pos := 0;
    while pos + VDBLOG_REC_HDR + 4 <= n do
    begin
      magic := ReadU32(ARaw, pos);
      if (magic <> VDBLOG_MAGIC_REC) and (magic <> VDBLOG_MAGIC_END) then
      begin
        FError := Format('replika grubunda gecersiz cerceve (offset %d)', [pos]);
        Exit;
      end;
      rl := Integer(ReadU32(ARaw, pos + 4));
      fl := VDBLOG_REC_HDR + rl + 4;
      if (rl < 0) or (pos + fl > n) then
      begin
        FError := Format('replika grubunda kirik cerceve (offset %d)', [pos]);
        Exit;
      end;
      frame := Copy(ARaw, pos, fl);
      payload := Copy(frame, VDBLOG_REC_HDR, rl);
      ts := ReadI64(frame, 16);
      if magic = VDBLOG_MAGIC_END then
      begin
        kind := 0;
        tid := 0;
        keyv := QWord(AEngineLsn);
      end
      else
      begin
        kind := frame[24];
        tid := Integer(ReadU32(frame, 28));
        keyv := ReadU64(frame, 32);
      end;
      frame := BuildRec(magic, kind, newSeq, ts, tid, keyv, payload);
      ms.WriteBuffer(frame[0], Length(frame));
      pos := pos + fl;
    end;
    if pos <> n then
    begin
      FError := 'replika grubunda artik bayt var';
      Exit;
    end;
    total := ms.Size;
    try
      if FSeg = nil then
        OpenNewSeg(FSegNo + 1);
      posBefore := FSegLen;
      ms.Position := 0;
      FSeg.CopyFrom(ms, total);
      Inc(FSegLen, total);
      VDbFlushStream(FSeg);
      if FSegLen >= FSegMax then
        OpenNewSeg(FSegNo + 1);
    except
      on E: Exception do
      begin
        FError := 'gunluk yazilamadi: ' + E.Message;
        try
          if (FSeg <> nil) and (FSegLen > posBefore) then
          begin
            FSeg.Size := posBefore;
            FSegLen := posBefore;
          end;
        except
        end;
        Exit;
      end;
    end;
  finally
    ms.Free;
  end;
  FSeq := newSeq;
  Result := newSeq;
end;

{ =============================================================== okuyucu }

constructor TVdbLogReader.Create(const ADbPath: string;
  const AKey: TBytes);
begin
  inherited Create;
  FDbPath := ADbPath;
  FDir := VdbLogDirOf(ADbPath);
  SetLength(FKey, Length(AKey));
  if Length(AKey) > 0 then
    Move(AKey[0], FKey[0], Length(AKey));
  FSegs := TList<LongWord>.Create;
  CollectSegs;
end;

destructor TVdbLogReader.Destroy;
begin
  FSegs.Free;
  inherited Destroy;
end;

function TVdbLogReader.SegPath(No: LongWord): string;
begin
  Result := IncludeTrailingPathDelimiter(FDir) + 'seg-' +
    Format('%.6d', [No]) + '.vlog';
end;

procedure TVdbLogReader.CollectSegs;
var
  sr: TSearchRec;
  v: LongWord;
  q: string;
begin
  FSegs.Clear;
  if not DirectoryExists(FDir) then Exit;
  if FindFirst(IncludeTrailingPathDelimiter(FDir) + 'seg-*.vlog',
    faAnyFile, sr) = 0 then
  begin
    repeat
      q := ExtractFileName(sr.Name);
      if Copy(q, 1, 4) = 'seg-' then
      begin
        v := LongWord(StrToIntDef(Copy(q, 5, 6), 0));
        if v > 0 then FSegs.Add(v);
      end;
    until FindNext(sr) <> 0;
    SysUtils.FindClose(sr);
  end;
  FSegs.Sort;
end;

function TVdbLogReader.Exists: Boolean;
begin
  Result := FSegs.Count > 0;
end;

function TVdbLogReader.SegmentCount: Integer;
begin
  Result := FSegs.Count;
end;

function TVdbLogReader.CryptoForSeg(const AHdr: TBytes;
  out C: TVdbLogCrypto): Boolean;
begin
  Result := LogCryptoForSeg(AHdr, FKey, C);
end;

function TVdbLogReader.ReadSegCrypto(S: TFileStream; out C: TVdbLogCrypto;
  out AHdr: TBytes): Boolean;
begin
  Result := False;
  SetLength(AHdr, VDBLOG_SEG_HDR);
  S.Position := 0;
  if S.Read(AHdr[0], VDBLOG_SEG_HDR) <> VDBLOG_SEG_HDR then Exit;
  if ReadU32(AHdr, 0) <> VDBLOG_MAGIC_SEG then Exit;
  Result := CryptoForSeg(AHdr, C);
end;

function TVdbLogReader.LastState(out ALastSeq: Int64;
  out ALastEndLsn: LongWord): Boolean;
var
  i: Integer;
  S: TFileStream;
  hdr: TBytes;
  E: TVdbLogEntry;
  isEnd: Boolean;
  cnt: LongWord;
  tailSeq: Int64;
  tailLsn: LongWord;
  tailEnd: Boolean;
  segC: TVdbLogCrypto;
begin
  Result := False;
  ALastSeq := 0;
  ALastEndLsn := 0;
  CollectSegs;
  for i := 0 to FSegs.Count - 1 do
  begin
    if not FileExists(SegPath(FSegs[i])) then Continue;
    S := TFileStream.Create(SegPath(FSegs[i]), fmOpenRead or fmShareDenyNone);
    try
      SetLength(hdr, VDBLOG_SEG_HDR);
      if S.Read(hdr[0], VDBLOG_SEG_HDR) <> VDBLOG_SEG_HDR then Continue;
      if ReadU32(hdr, 0) <> VDBLOG_MAGIC_SEG then Continue;
      if not CryptoForSeg(hdr, segC) then Continue;
      { v3.5: son kayit O(1) okunur. Eskiden her ACILISTA tum gunluk
        (600k kayit / 57 MB) bastan sona CRC'lenerek okunuyordu: acilis
        20 s'ye cikiyordu. Kuyruk END ise durum odur; BASE ise ya da kuyruk
        bozuksa o segment tam taranir (davranis eskisiyle AYNI). }
      if LogTailState(S, tailSeq, tailLsn, tailEnd) then
      begin
        if tailEnd then
        begin
          ALastSeq := tailSeq;
          ALastEndLsn := tailLsn;
          Result := True;
          Continue;
        end;
      end;
      S.Position := VDBLOG_SEG_HDR;
      while ReadOneRecord(S, E, isEnd, cnt, segC) do
      begin
        if not isEnd then Continue;
        ALastSeq := E.Seq;
        ALastEndLsn := LongWord(E.Key);
        Result := True;
      end;
    finally
      S.Free;
    end;
  end;
end;

{ Segment akisindan TEK bir kaydi okur (baslik + yuk + crc dogrulamasi).
  End=True ise kayit grup sonudur (END); EndCount grup kayit sayisidir.
  Kesik/bozuk kuyrukta False doner. }
function ReadOneRecordRaw(S: TStream; out E: TVdbLogEntry;
  out AIsEnd: Boolean; out EndCount: LongWord; out ARaw: TBytes;
  const C: TVdbLogCrypto): Boolean;
var
  hdr, payload, all, plain, prec: TBytes;
  rl, oldLen, newLen, nb, precLen: Integer;
  crcCalc, crcStored: LongWord;
begin
  Result := False;
  AIsEnd := False;
  EndCount := 0;
  ARaw := nil;
  FillChar(E, SizeOf(E), 0);
  SetLength(hdr, VDBLOG_REC_HDR);
  if S.Position + VDBLOG_REC_HDR > S.Size then Exit;
  if S.Read(hdr[0], VDBLOG_REC_HDR) <> VDBLOG_REC_HDR then Exit;
  rl := Integer(ReadU32(hdr, 4));
  if (rl < 0) or (S.Position + rl + 4 > S.Size) then Exit;
  SetLength(payload, rl);
  if rl > 0 then
    if S.Read(payload[0], rl) <> rl then Exit;
  SetLength(all, VDBLOG_REC_HDR + rl + 4);
  Move(hdr[0], all[0], VDBLOG_REC_HDR);
  if rl > 0 then
    Move(payload[0], all[VDBLOG_REC_HDR], rl);
  if S.Read(all[VDBLOG_REC_HDR + rl], 4) <> 4 then Exit;
  crcCalc := VDbCrc32OfBytes(all, Length(all) - 4);
  crcStored := ReadU32(all, Length(all) - 4);
  if crcCalc <> crcStored then Exit;
  { v4: sifreli kayitta tag ONCE dogrulanir; cozulen DUZ kayit hem ARaw
    (tasima icin) hem de alan ayristirmasi icin kullanilir. }
  if C.Encrypted then
  begin
    if not LogDecodePayload(C, all, rl, plain) then Exit;
    precLen := VDBLOG_REC_HDR + Length(plain) + 4;
    SetLength(prec, precLen);
    Move(all[0], prec[0], VDBLOG_REC_HDR);
    PutU32(prec, 4, LongWord(Length(plain)));
    if Length(plain) > 0 then
      Move(plain[0], prec[VDBLOG_REC_HDR], Length(plain));
    PutU32(prec, precLen - 4, VDbCrc32OfBytes(prec, precLen - 4));
    ARaw := prec;
    payload := plain;
    rl := Length(plain);
  end
  else
    ARaw := all;

  E.Seq := ReadI64(hdr, 8);
  E.TsMs := ReadI64(hdr, 16);
  E.Kind := hdr[24];
  if ReadU32(hdr, 0) = VDBLOG_MAGIC_END then
  begin
    if rl <> 4 then Exit;
    AIsEnd := True;
    EndCount := ReadU32(payload, 0);
    E.Key := ReadU64(hdr, 32);      // END: motor LSN'i
    Exit(True);
  end;
  if ReadU32(hdr, 0) = VDBLOG_MAGIC_BASE then
  begin
    if rl < 24 then Exit;
    E.Kind := VDBLOG_KIND_BASE;
    E.Gen := ReadU32(payload, 0);
    E.DbLsn := ReadU32(payload, 4);
    E.DbBytes := Int64(ReadU64(payload, 8));
    E.Flags := ReadU32(payload, 16);
    nb := Integer(ReadU32(payload, 20));
    E.BaseName := '';
    if (nb > 0) and (24 + nb <= rl) then
    begin
      SetLength(E.BaseName, nb);
      Move(payload[24], E.BaseName[1], nb);
    end;
    Exit(True);
  end;
  if ReadU32(hdr, 0) <> VDBLOG_MAGIC_REC then Exit;
  if rl < 8 then Exit;
  E.TableId := Integer(ReadU32(hdr, 28));
  E.Key := ReadU64(hdr, 32);
  oldLen := Integer(ReadU32(payload, 0));
  newLen := Integer(ReadU32(payload, 4));
  if (oldLen < 0) or (newLen < 0) or (8 + oldLen + newLen > rl) then Exit;
  if oldLen > 0 then
  begin
    SetLength(E.OldVal, oldLen);
    Move(payload[8], E.OldVal[0], oldLen);
  end;
  if (E.Kind = VDBLOG_KIND_PUT) and (newLen > 0) then
  begin
    SetLength(E.NewVal, newLen);
    Move(payload[8 + oldLen], E.NewVal[0], newLen);
  end;
  Result := True;
end;

{ Geriye uyumlu sarmalayici: ham baytlari istemeyen cagirilar. }
function ReadOneRecord(S: TStream; out E: TVdbLogEntry;
  out AIsEnd: Boolean; out EndCount: LongWord;
  const C: TVdbLogCrypto): Boolean;
var
  dummy: TBytes;
begin
  Result := ReadOneRecordRaw(S, E, AIsEnd, EndCount, dummy, C);
end;

{ --- segment kayit dizini (R-55) ------------------------------------------

  SeqRange ve ExtractGroups ONCEDEN her cagrida tum segmentleri bastan sona
  okuyup SIFRE COZUYORDU. PUMP basina iki tam tarama => O(N^2): 900 s soak'ta
  verim 23 satir/s'den ~3 satir/s'ye dusuyordu. Burada segment basina kayit
  konumlari ONBELLEKTE tutulur; dosya yalnizca BUYUDUGUNDE kuyruk taranir.

  Onbellek yalniz hizlandiricidir: her yeni kayit ReadOneRecordRaw ile ayni
  dogrulamadan (cerceve/CRC/HMAC) gecer. ExtractGroups aramayi onbellekten
  yapar ama bulunan konumdaki kaydin seq'ini BEKLENEN degerle karsilastirir;
  uyusmazsa tam taramaya duser (bayat/degistirilmis dosya guvenle ele alinir).

  AIdxRec: bir kaydin dosya konumu + seq'i. IsPoint: grup sonu (END) ya da
  taban (BASE) - yalniz bunlar SeqRange'e sayilir.
}
type
  TVdbLogIdxRec = packed record
    Seq: Int64;
    Pos: Int64;
    IsPoint: Boolean;
  end;

  TVdbLogSegIdx = class
  public
    Path: string;
    KeyId: QWord;
    Encrypted: Boolean;
    ParsedSize: Int64;   // onbellege alinmis onek uzunlugu
    ParsePos: Int64;     // son basarili kayittan sonraki konum
    Stamp: Int64;        // ParsedSize icin dosya damgasi
    Recs: array of TVdbLogIdxRec;
    HasPoint: Boolean;
    FirstSeq, LastSeq: Int64;
    Complete: Boolean;
  end;

var
  GSegIdx: TList<TVdbLogSegIdx> = nil;
  { R-56: segment dizini surec genelinde PAYLASILIR. Replikasyon okumasi
    (SeqRange/ExtractGroups) birden fazla is parcacigindan cagrilabildigi
    icin tum dizin erisimi bu kilit altinda yapilir; aksi halde TList.Add
    ve Recs yeniden boyutlandirmasi yarisir (bellek bozulmasi). }
  GSegIdxGate: TCriticalSection;

function LogSegStamp(const APath: string): Int64;
{$IFDEF WINDOWS}
var
  d: TWin32FileAttributeData;
begin
  Result := -1;
  if GetFileAttributesExW(PWideChar(UTF8Decode(APath)), GetFileExInfoStandard,
    @d) then
    Result := (Int64(d.ftLastWriteTime.dwHighDateTime) shl 32) or
      Int64(d.ftLastWriteTime.dwLowDateTime);
end;
{$ENDIF}
{$IFDEF UNIX}
var
  st: Stat;
begin
  Result := -1;
  if fpStat(PChar(APath), st) = 0 then
    Result := (Int64(st.st_mtime) shl 32) xor Int64(st.st_size);
end;
{$ENDIF}

function LogSegIdxOf(const APath: string): TVdbLogSegIdx;
var
  i: Integer;
begin
  if GSegIdx = nil then GSegIdx := TList<TVdbLogSegIdx>.Create;
  for i := 0 to GSegIdx.Count - 1 do
    if GSegIdx[i].Path = APath then Exit(GSegIdx[i]);
  Result := TVdbLogSegIdx.Create;
  Result.Path := APath;
  Result.ParsePos := 0;
  Result.ParsedSize := 0;
  Result.HasPoint := False;
  Result.Complete := False;
  GSegIdx.Add(Result);
end;

{ Segment dizinini guncel tut. False: baslik/anahtar okunamadi (cagiran
  segmenti atlar; eski tam tarama yolu da ayni sekilde atlardi). }
function LogSegIdxEnsure(const APath: string; const AKey: TBytes;
  out AIdx: TVdbLogSegIdx): Boolean;
var
  S: TFileStream;
  hdr: TBytes;
  E: TVdbLogEntry;
  isEnd: Boolean;
  cnt: LongWord;
  raw: TBytes;
  C: TVdbLogCrypto;
  sz, startPos, goodPos, stamp: Int64;
  n: Integer;
  restart: Boolean;
begin
  AIdx := LogSegIdxOf(APath);
  Result := False;
  restart := False;
  while True do
  begin
  if not FileExists(APath) then Exit;
  stamp := LogSegStamp(APath);
  sz := 0;
  S := nil;
  try
    S := TFileStream.Create(APath, fmOpenRead or fmShareDenyNone);
  except
    Exit;
  end;
  try
    sz := S.Size;
    { Dosya kuculdu ya da ayni boyutta icerik degisti: onbellegi sifirla. }
    if (AIdx.ParsedSize > 0) and
       ((sz < AIdx.ParsedSize) or
        ((sz = AIdx.ParsedSize) and (stamp <> AIdx.Stamp))) then
    begin
      AIdx.Recs := nil;
      AIdx.ParsePos := 0;
      AIdx.ParsedSize := 0;
      AIdx.HasPoint := False;
      AIdx.Complete := False;
    end;
    if (AIdx.ParsedSize > 0) and (sz = AIdx.ParsedSize) and
       (stamp = AIdx.Stamp) then
      Exit(True);
    if AIdx.ParsePos = 0 then
    begin
      SetLength(hdr, VDBLOG_SEG_HDR);
      S.Position := 0;
      if S.Read(hdr[0], VDBLOG_SEG_HDR) <> VDBLOG_SEG_HDR then Exit;
      if ReadU32(hdr, 0) <> VDBLOG_MAGIC_SEG then Exit;
      if not LogCryptoForSeg(hdr, AKey, C) then Exit;
      AIdx.KeyId := C.KeyId;
      AIdx.Encrypted := C.Encrypted;
      AIdx.ParsePos := VDBLOG_SEG_HDR;
      AIdx.ParsedSize := VDBLOG_SEG_HDR;
      AIdx.HasPoint := False;
      AIdx.Recs := nil;
    end
    else
    begin
      { Ayni segment tekrar okunuyorsa anahtar/sifreleme kimligi ayni olmali. }
      SetLength(hdr, VDBLOG_SEG_HDR);
      S.Position := 0;
      if S.Read(hdr[0], VDBLOG_SEG_HDR) <> VDBLOG_SEG_HDR then Exit;
      if ReadU32(hdr, 0) <> VDBLOG_MAGIC_SEG then Exit;
      if not LogCryptoForSeg(hdr, AKey, C) then Exit;
      if (C.KeyId <> AIdx.KeyId) or (C.Encrypted <> AIdx.Encrypted) then
      begin
        AIdx.Recs := nil;
        AIdx.ParsePos := VDBLOG_SEG_HDR;
        AIdx.ParsedSize := VDBLOG_SEG_HDR;
        AIdx.HasPoint := False;
      end;
    end;
    n := Length(AIdx.Recs);
    goodPos := AIdx.ParsePos;
    S.Position := goodPos;
    restart := False;
    while True do
    begin
      startPos := S.Position;
      if not ReadOneRecordRaw(S, E, isEnd, cnt, raw, C) then
      begin
        S.Position := startPos;
        goodPos := startPos;
        Break;
      end;
      { Buyume sirasinda dosya yeniden yazildiysa seq geri gider: sifirla. }
      if AIdx.HasPoint and (startPos >= AIdx.ParsedSize) and
         (E.Seq <= AIdx.LastSeq) then
      begin
        restart := True;
        Break;
      end;
      SetLength(AIdx.Recs, n + 1);
      AIdx.Recs[n].Seq := E.Seq;
      AIdx.Recs[n].Pos := startPos;
      AIdx.Recs[n].IsPoint := isEnd or (E.Kind = VDBLOG_KIND_BASE);
      if AIdx.Recs[n].IsPoint then
      begin
        if not AIdx.HasPoint then AIdx.FirstSeq := E.Seq;
        AIdx.LastSeq := E.Seq;
        AIdx.HasPoint := True;
      end;
      Inc(n);
      goodPos := S.Position;
    end;
    if restart then
    begin
      AIdx.Recs := nil;
      AIdx.ParsePos := 0;
      AIdx.ParsedSize := 0;
      AIdx.HasPoint := False;
      AIdx.Complete := False;
    end
    else
    begin
      AIdx.ParsePos := goodPos;
      AIdx.ParsedSize := goodPos;
      AIdx.Complete := (goodPos >= sz);
      AIdx.Stamp := stamp;
      Result := True;
    end;
  finally
    S.Free;
  end;
  if not restart then Exit;
  restart := False;
  end;
end;

{ FromSeq'ten BUYUK ilk kaydin konumu (ikili arama). True + APos/ASeq. }
function LogSegIdxFirstAfter(AIdx: TVdbLogSegIdx; AFrom: Int64;
  out APos, ASeq: Int64): Boolean;
var
  lo, hi, mid: Integer;
begin
  Result := False;
  APos := 0;
  ASeq := 0;
  lo := 0;
  hi := Length(AIdx.Recs) - 1;
  while lo <= hi do
  begin
    mid := (lo + hi) div 2;
    if AIdx.Recs[mid].Seq <= AFrom then lo := mid + 1
    else hi := mid - 1;
  end;
  if lo >= Length(AIdx.Recs) then Exit;
  APos := AIdx.Recs[lo].Pos;
  ASeq := AIdx.Recs[lo].Seq;
  Result := True;
end;

function VdbLogDecodeGroup(const AData: TBytes;
  out AEntries: TVdbLogEntryArray): Boolean;
var
  ms: TMemoryStream;
  E: TVdbLogEntry;
  isEnd: Boolean;
  cnt: LongWord;
  raw: TBytes;
  n: Integer;
  nk: TVdbLogCrypto;
begin
  AEntries := nil;
  Result := False;
  n := 0;
  FillChar(nk, SizeOf(nk), 0);
  ms := TMemoryStream.Create;
  try
    if Length(AData) > 0 then
      ms.WriteBuffer(AData[0], Length(AData));
    ms.Position := 0;
    while ReadOneRecordRaw(ms, E, isEnd, cnt, raw, nk) do
    begin
      if isEnd then
      begin
        Result := True;
        Break;
      end;
      if E.Kind = VDBLOG_KIND_BASE then Exit;
      SetLength(AEntries, n + 1);
      AEntries[n] := E;
      Inc(n);
    end;
  finally
    ms.Free;
  end;
end;

function TVdbLogReader.ListBases: TVdbLogBaseArray;
var
  i, n, rl, pos, segSize, nb: Integer;
  S: TFileStream;
  buf, rec, plain: TBytes;
  b: TVdbLogBase;
  magic: LongWord;
  segC: TVdbLogCrypto;
begin
  Result := nil;
  n := 0;
  CollectSegs;
  for i := 0 to FSegs.Count - 1 do
  begin
    if not FileExists(SegPath(FSegs[i])) then Continue;
    S := TFileStream.Create(SegPath(FSegs[i]), fmOpenRead or fmShareDenyNone);
    try
      { SKILL23 §5 (32/64 denetimi): 256 MB kontrolu Integer'a cast'ten
        ONCE Int64 uzerinden yapilmali; aksi halde 4 GB+ dosya kucuk pozitif
        degere kirpilip segment gibi okunabilir. }
      if (S.Size < VDBLOG_SEG_HDR) or (S.Size > 256 * 1024 * 1024) then
        Continue;
      segSize := Integer(S.Size);
      { v3.5: segment TEK okumada bellege alinir ve kayitlar bellekte
        atlanir. Eskiden her kayit icin ayri Read/Seek (3 sistem cagrisi)
        yapiliyordu: 600k kayitli 57 MB gunlukte acilis ~6 s. }
      SetLength(buf, segSize);
      S.Position := 0;
      if S.Read(buf[0], segSize) <> segSize then Continue;
      if ReadU32(buf, 0) <> VDBLOG_MAGIC_SEG then Continue;
      if not CryptoForSeg(buf, segC) then Continue;
      pos := VDBLOG_SEG_HDR;
      while pos + VDBLOG_REC_HDR <= segSize do
      begin
        magic := ReadU32(buf, pos);
        if (magic <> VDBLOG_MAGIC_REC) and (magic <> VDBLOG_MAGIC_END) and
           (magic <> VDBLOG_MAGIC_BASE) then
          Break;
        rl := Integer(ReadU32(buf, pos + 4));
        if (rl < 0) or (pos + VDBLOG_REC_HDR + rl + 4 > segSize) then Break;
        if magic = VDBLOG_MAGIC_BASE then
        begin
          { Taban kaydi TAM (CRC dahil) dogrulanir. }
          SetLength(rec, VDBLOG_REC_HDR + rl + 4);
          Move(buf[pos], rec[0], Length(rec));
          if (ReadU32(rec, Length(rec) - 4) = VDbCrc32OfBytes(rec,
            Length(rec) - 4)) and LogDecodePayload(segC, rec, rl, plain) and
            (Length(plain) >= 24) then
          begin
            b.Seq := ReadI64(rec, 8);
            b.TsMs := ReadI64(rec, 16);
            b.Gen := ReadU32(plain, 0);
            b.DbLsn := ReadU32(plain, 4);
            b.DbBytes := Int64(ReadU64(plain, 8));
            b.Flags := ReadU32(plain, 16);
            nb := Integer(ReadU32(plain, 20));
            b.Name := '';
            if (nb > 0) and (24 + nb <= Length(plain)) then
            begin
              SetLength(b.Name, nb);
              Move(plain[24], b.Name[1], nb);
            end;
            SetLength(Result, n + 1);
            Result[n] := b;
            Inc(n);
          end;
        end;
        pos := pos + VDBLOG_REC_HDR + rl + 4;
      end;
    finally
      S.Free;
    end;
  end;
end;

function TVdbLogReader.SeqRange(out AMinSeq, AMaxSeq: Int64): Boolean;
var
  i: Integer;
  Idx: TVdbLogSegIdx;
begin
  AMinSeq := 0;
  AMaxSeq := 0;
  Result := False;
  CollectSegs;
  { R-55: segment dizininden O(segment sayisi). Eskiden tum kayitlar
    bastan sona okunuyordu (PUMP basina O(N)).
    R-56: paylasilan dizin; kilit altinda okunur. }
  GSegIdxGate.Acquire;
  try
  for i := 0 to FSegs.Count - 1 do
  begin
    if not LogSegIdxEnsure(SegPath(FSegs[i]), FKey, Idx) then Continue;
    if not Idx.HasPoint then Continue;
    if (not Result) or (Idx.FirstSeq < AMinSeq) then AMinSeq := Idx.FirstSeq;
    if (not Result) or (Idx.LastSeq > AMaxSeq) then AMaxSeq := Idx.LastSeq;
    Result := True;
  end;
  finally
    GSegIdxGate.Release;
  end;
end;

function TVdbLogReader.ExtractGroups(FromSeq: Int64; AMaxGroups: Integer;
  out AMore: Boolean): TVdbLogRawGroupArray;
var
  i: Integer;
  S: TFileStream;
  hdr, raw: TBytes;
  E: TVdbLogEntry;
  isEnd: Boolean;
  cnt: LongWord;
  ms: TMemoryStream;
  g: TVdbLogRawGroup;
  done, open: Boolean;
  segC: TVdbLogCrypto;
  Idx: TVdbLogSegIdx;
  startPos, expectSeq: Int64;
begin
  Result := nil;
  AMore := False;
  if AMaxGroups <= 0 then AMaxGroups := MaxInt;
  CollectSegs;
  ms := TMemoryStream.Create;
  open := False;
  done := False;
  try
    for i := 0 to FSegs.Count - 1 do
    begin
      if done then Break;
      if not FileExists(SegPath(FSegs[i])) then Continue;
      S := TFileStream.Create(SegPath(FSegs[i]), fmOpenRead or fmShareDenyNone);
      try
        SetLength(hdr, VDBLOG_SEG_HDR);
        S.Position := 0;
        if S.Read(hdr[0], VDBLOG_SEG_HDR) <> VDBLOG_SEG_HDR then Continue;
        if ReadU32(hdr, 0) <> VDBLOG_MAGIC_SEG then Continue;
        if not CryptoForSeg(hdr, segC) then Continue;
        startPos := VDBLOG_SEG_HDR;
        { R-55: segment dizini varsa dogrudan ilk ilgili kayda atla. Once
          bulunan konumdaki kaydin seq'i beklenenle KARSILASTIRILIR; uyusmazsa
          (bayat onbellek / degistirilmis dosya) guvenli tam taramaya dusulur.
          R-56: paylasilan dizin; kilit altinda. }
        GSegIdxGate.Acquire;
        try
          if LogSegIdxEnsure(SegPath(FSegs[i]), FKey, Idx) and Idx.HasPoint then
          begin
            if Idx.LastSeq <= FromSeq then Continue;
            if LogSegIdxFirstAfter(Idx, FromSeq, startPos, expectSeq) then
            begin
              S.Position := startPos;
              if not (ReadOneRecordRaw(S, E, isEnd, cnt, raw, segC) and
                (E.Seq = expectSeq)) then
                startPos := VDBLOG_SEG_HDR;
            end
            else
              Continue;
          end;
        finally
          GSegIdxGate.Release;
        end;
        S.Position := startPos;
        while ReadOneRecordRaw(S, E, isEnd, cnt, raw, segC) do
        begin
          if E.Seq <= FromSeq then Continue;
          if E.Kind = VDBLOG_KIND_BASE then
          begin
            { Taban isareti tek kayittir; yarim veri grubu varsa atilir. }
            ms.Clear;
            open := False;
            g.Kind := VDBLOG_KIND_BASE;
            g.Seq := E.Seq;
            g.TsMs := E.TsMs;
            g.Gen := E.Gen;
            g.Flags := E.Flags;
            g.BaseName := E.BaseName;
            g.Data := raw;
            SetLength(Result, Length(Result) + 1);
            Result[High(Result)] := g;
            if Length(Result) >= AMaxGroups then
            begin
              done := True;
              AMore := True;
              Break;
            end;
            Continue;
          end;
          if not open then
          begin
            ms.Clear;
            open := True;
          end;
          ms.WriteBuffer(raw[0], Length(raw));
          if isEnd then
          begin
            g.Kind := 0;
            g.Seq := E.Seq;
            g.TsMs := E.TsMs;
            g.Gen := 0;
            g.Flags := 0;
            g.BaseName := '';
            SetLength(g.Data, ms.Size);
            if ms.Size > 0 then
            begin
              ms.Position := 0;
              ms.ReadBuffer(g.Data[0], ms.Size);
            end;
            SetLength(Result, Length(Result) + 1);
            Result[High(Result)] := g;
            ms.Clear;
            open := False;
            if Length(Result) >= AMaxGroups then
            begin
              done := True;
              AMore := True;
              Break;
            end;
          end;
        end;
      finally
        S.Free;
      end;
      { Segment sonu: END gormemis yarim grup ASLA tasinmaz. }
      ms.Clear;
      open := False;
    end;
  finally
    ms.Free;
  end;
end;

function TVdbLogReader.Replay(FromSeq, ToSeq, ToTsMs: Int64;
  Cb: TVdbLogVisit; out AppliedGroups: Int64;
  out StoppedReason: string): Boolean;
var
  i: Integer;
  S: TFileStream;
  hdr: TBytes;
  E: TVdbLogEntry;
  isEnd: Boolean;
  cnt: LongWord;
  group: TList<TVdbLogEntry>;
  k: Integer;
  segC: TVdbLogCrypto;
begin
  Result := False;
  AppliedGroups := 0;
  StoppedReason := '';
  CollectSegs;
  if FSegs.Count = 0 then
  begin
    StoppedReason := 'gunluk bos';
    Exit;
  end;
  group := TList<TVdbLogEntry>.Create;
  try
    if FromSeq <= 0 then
    begin
      StoppedReason := 'taban secilmedi (FromSeq=0)';
      Exit(True);
    end;
    for i := 0 to FSegs.Count - 1 do
    begin
      if not FileExists(SegPath(FSegs[i])) then Continue;
      S := TFileStream.Create(SegPath(FSegs[i]), fmOpenRead or fmShareDenyNone);
      try
        SetLength(hdr, VDBLOG_SEG_HDR);
        if S.Read(hdr[0], VDBLOG_SEG_HDR) <> VDBLOG_SEG_HDR then
        begin
          StoppedReason := 'kesik segment basligi';
          Exit(True);
        end;
        if ReadU32(hdr, 0) <> VDBLOG_MAGIC_SEG then
        begin
          StoppedReason := 'bozuk segment basligi';
          Exit(True);
        end;
        if not CryptoForSeg(hdr, segC) then
        begin
          StoppedReason := 'segment sifreleme anahtari uyusmuyor';
          Exit(True);
        end;
        group.Clear;
        while ReadOneRecord(S, E, isEnd, cnt, segC) do
        begin
          if isEnd then
          begin
            if cnt <> LongWord(group.Count) then
            begin
              StoppedReason := 'grup sayisi tutmuyor';
              Exit(True);
            end;
            if (group.Count > 0) and (group[0].Seq > FromSeq) then
            begin
              if (ToSeq > 0) and (group[0].Seq > ToSeq) then
              begin
                StoppedReason := 'seq siniri';
                Exit(False);
              end;
              if (ToTsMs > 0) and (group[0].TsMs > ToTsMs) then
              begin
                StoppedReason := 'zaman siniri';
                Exit(False);
              end;
              if Assigned(Cb) then
                for k := 0 to group.Count - 1 do
                  Cb(group[k]);
              Inc(AppliedGroups);
            end;
            group.Clear;
            Continue;
          end;
          if E.Kind = VDBLOG_KIND_BASE then
          begin
            if group.Count > 0 then
            begin
              StoppedReason := 'grup icinde BASE kaydi';
              Exit(True);
            end;
            if (E.Seq > FromSeq) and ((E.Flags and 1) <> 0) then
            begin
              { Hedef zamani bu kopmadan ONCE ise kurtarma hala gecerli:
                taban + gruplar hedefe kadar tam. }
              if (ToTsMs > 0) and (E.TsMs > ToTsMs) then
              begin
                StoppedReason := 'zaman siniri';
                Exit(False);
              end;
              StoppedReason := 'nesil kopmasi (yeni Gen=' + IntToStr(E.Gen) + ')';
              Exit(True);
            end;
            if Assigned(Cb) then Cb(E);
            Continue;
          end;
          group.Add(E);
        end;
        // segment bitti: grup tamamlanmadiysa kesik kuyruk
        if group.Count > 0 then
        begin
          StoppedReason := 'kesik grup (segment sonu)';
          group.Clear;
          Exit(True);
        end;
        if S.Position < S.Size then
        begin
          StoppedReason := 'kesik kuyruk (' + IntToStr(S.Size - S.Position) +
            ' bayt artik)';
          Exit(True);
        end;
      finally
        S.Free;
      end;
    end;
  finally
    group.Free;
  end;
end;

function TVdbLogReader.OldestGroupTsMs(out ATsMs: Int64): Boolean;
var
  i: Integer;
  S: TFileStream;
  buf: TBytes;
  segSize, pos, rl: Integer;
  magic: LongWord;
  segC: TVdbLogCrypto;
begin
  ATsMs := 0;
  Result := False;
  CollectSegs;
  for i := 0 to FSegs.Count - 1 do
  begin
    if not FileExists(SegPath(FSegs[i])) then Continue;
    S := TFileStream.Create(SegPath(FSegs[i]), fmOpenRead or fmShareDenyNone);
    try
      { SKILL23 §5 (32/64 denetimi): boyut kontrolu Int64 uzerinden. }
      if (S.Size < VDBLOG_SEG_HDR) or (S.Size > 256 * 1024 * 1024) then
        Continue;
      segSize := Integer(S.Size);
      SetLength(buf, segSize);
      S.Position := 0;
      if S.Read(buf[0], segSize) <> segSize then Continue;
      if ReadU32(buf, 0) <> VDBLOG_MAGIC_SEG then Continue;
      if not CryptoForSeg(buf, segC) then Continue;
      pos := VDBLOG_SEG_HDR;
      while pos + VDBLOG_REC_HDR <= segSize do
      begin
        magic := ReadU32(buf, pos);
        if (magic <> VDBLOG_MAGIC_REC) and (magic <> VDBLOG_MAGIC_END) and
           (magic <> VDBLOG_MAGIC_BASE) then Break;
        rl := Integer(ReadU32(buf, pos + 4));
        if (rl < 0) or (pos + VDBLOG_REC_HDR + rl + 4 > segSize) then Break;
        { Ilk gecerli kaydin zamani = gunlugun en eski noktasi. }
        ATsMs := ReadI64(buf, pos + 16);
        Exit(True);
      end;
    finally
      S.Free;
    end;
  end;
end;

function TVdbLogReader.SegSpan(const APath: string;
  out AMaxSeq, AMaxTs, ABytes: Int64;
  out ANames: TVdbLogBaseNameArray): Boolean;
var
  S: TFileStream;
  buf, rec: TBytes;
  segSize, pos, rl, nb, n: Integer;
  magic: LongWord;
  sq, tsm: Int64;
  segC: TVdbLogCrypto;
  plain: TBytes;
begin
  Result := False;
  AMaxSeq := 0;
  AMaxTs := 0;
  ABytes := 0;
  ANames := nil;
  if not FileExists(APath) then Exit;
  S := TFileStream.Create(APath, fmOpenRead or fmShareDenyNone);
  try
    { SKILL23 §5 (32/64 denetimi): boyut kontrolu Int64 uzerinden. }
    if (S.Size < VDBLOG_SEG_HDR) or (S.Size > 256 * 1024 * 1024) then Exit;
    segSize := Integer(S.Size);
    ABytes := segSize;
    SetLength(buf, segSize);
    S.Position := 0;
    if S.Read(buf[0], segSize) <> segSize then Exit;
    if ReadU32(buf, 0) <> VDBLOG_MAGIC_SEG then Exit;
    if not CryptoForSeg(buf, segC) then Exit;
    pos := VDBLOG_SEG_HDR;
    n := 0;
    while pos + VDBLOG_REC_HDR <= segSize do
    begin
      magic := ReadU32(buf, pos);
      if (magic <> VDBLOG_MAGIC_REC) and (magic <> VDBLOG_MAGIC_END) and
         (magic <> VDBLOG_MAGIC_BASE) then Break;
      rl := Integer(ReadU32(buf, pos + 4));
      if (rl < 0) or (pos + VDBLOG_REC_HDR + rl + 4 > segSize) then Break;
      sq := ReadI64(buf, pos + 8);
      tsm := ReadI64(buf, pos + 16);
      if sq > AMaxSeq then AMaxSeq := sq;
      if tsm > AMaxTs then AMaxTs := tsm;
      if magic = VDBLOG_MAGIC_BASE then
      begin
        { Taban adi yalniz CRC'si TUTAN kayittan alinir: bozuk bir kaydin
          adi yuzunden saglam imaj silinmesin. }
        SetLength(rec, VDBLOG_REC_HDR + rl + 4);
        Move(buf[pos], rec[0], Length(rec));
        if (ReadU32(rec, Length(rec) - 4) = VDbCrc32OfBytes(rec,
          Length(rec) - 4)) and LogDecodePayload(segC, rec, rl, plain) and
          (Length(plain) >= 24) then
        begin
          nb := Integer(ReadU32(plain, 20));
          if (nb > 0) and (24 + nb <= Length(plain)) then
          begin
            SetLength(ANames, n + 1);
            SetLength(ANames[n], nb);
            Move(plain[24], ANames[n][1], nb);
            Inc(n);
          end;
        end;
      end;
      pos := pos + VDBLOG_REC_HDR + rl + 4;
    end;
    Result := True;
  finally
    S.Free;
  end;
end;

function TVdbLogReader.PruneCore(CutoffMs, MinSeq: Int64; KeepBases: Integer;
  out AR: TVdbLogPruneResult; out AErr: string): Boolean;
var
  bases: TVdbLogBaseArray;
  i, j: Integer;
  keepFrom, baseFloor, maxSeq, maxTs, size: Int64;
  names, doomed: TVdbLogBaseNameArray;
  p, bp: string;
begin
  AR.DroppedSegments := 0;
  AR.DroppedBaseFiles := 0;
  AR.BytesFreed := 0;
  AErr := '';
  Result := False;
  if KeepBases < 1 then KeepBases := 1;
  CollectSegs;
  if FSegs.Count = 0 then Exit(True);
  bases := ListBases;
  { Taban yoksa "silinen gruplar bir tabanla kapsaniyor" KANITLANAMAZ:
    hicbir sey silinmez (veri kaybi riski sifir). }
  if Length(bases) = 0 then Exit(True);

  { Zorunlu alt sinir: EN YENI tabanin sirasi. Bu siradan itibaren her grup
    (taban + ileri replay) canli durum icin gerekli. }
  keepFrom := bases[0].Seq;
  for i := 1 to High(bases) do
    if bases[i].Seq > keepFrom then keepFrom := bases[i].Seq;
  { R-62: replikasyon ack siniri. Ack'lenmis en buyuk sira budanabilir;
    bu sinirin ALTINDAKI gruplar zaten standby tarafindan uygulanmistir.
    MinSeq <= 0 = ack kurali kapali (eski zaman budamasi). }
  if MinSeq > keepFrom then keepFrom := MinSeq;
  { "En az KeepBases taban imaji" kurali daha ESKI bir sinir koyar: bu,
    zaman kurali ne derse desin o tabanin kapsadigi gecmisi KORUR
    (yani iki kuraldan HANGISI DAHA UZUN tutuyorsa o kazanir). }
  if Length(bases) >= KeepBases then
  begin
    baseFloor := bases[Length(bases) - KeepBases].Seq;
    if baseFloor < keepFrom then keepFrom := baseFloor;
  end;

  doomed := nil;
  { ONEK: yalniz bastan kesintisiz silinir. Aktif (en yeni) segment her
    zaman korunur: yazici ona ekleme yapiyor olabilir. }
  for i := 0 to FSegs.Count - 2 do
  begin
    p := SegPath(FSegs[i]);
    if not FileExists(p) then Continue;
    if not SegSpan(p, maxSeq, maxTs, size, names) then
    begin
      AErr := 'segment okunamadi: ' + ExtractFileName(p);
      Exit;                       { onek kurali: buradan ileriye dokunma }
    end;
    if maxSeq >= keepFrom then Break;
    if (CutoffMs > 0) and (maxTs >= CutoffMs) then Break;
    if not SysUtils.DeleteFile(p) then
    begin
      AErr := 'segment silinemedi: ' + ExtractFileName(p);
      Exit;
    end;
    Inc(AR.DroppedSegments);
    Inc(AR.BytesFreed, size);
    for j := 0 to High(names) do
    begin
      SetLength(doomed, Length(doomed) + 1);
      doomed[High(doomed)] := names[j];
    end;
  end;

  { Silinen segmentlerdeki BASE isaretleri artik okunamaz: imaj dosyalari
    da erisilemez durumdadir, birlikte silinir. }
  for i := 0 to High(doomed) do
  begin
    if doomed[i] = '' then Continue;
    bp := IncludeTrailingPathDelimiter(FDir) + 'base' + PathDelim + doomed[i];
    if not FileExists(bp) then Continue;
    if SysUtils.DeleteFile(bp) then Inc(AR.DroppedBaseFiles)
    else
    begin
      AErr := 'taban imaji silinemedi: ' + doomed[i];
      Exit;
    end;
  end;
  Result := True;
end;

function TVdbLogReader.Prune(CutoffMs: Int64; KeepBases: Integer;
  out AR: TVdbLogPruneResult; out AErr: string): Boolean;
begin
  Result := PruneCore(CutoffMs, 0, KeepBases, AR, AErr);
end;

function TVdbLogReader.PruneToSeq(MinSeq: Int64; KeepBases: Integer;
  out AR: TVdbLogPruneResult; out AErr: string): Boolean;
begin
  if MinSeq <= 0 then
  begin
    AR.DroppedSegments := 0;
    AR.DroppedBaseFiles := 0;
    AR.BytesFreed := 0;
    AErr := 'gecersiz ack siniri';
    Exit(False);
  end;
  Result := PruneCore(0, MinSeq, KeepBases, AR, AErr);
end;

function VdbLogPruneAt(const ADbPath: string; CutoffMs: Int64;
  KeepBases: Integer; out AR: TVdbLogPruneResult;
  out AErr: string; const AKey: TBytes): Boolean;
var
  r: TVdbLogReader;
begin
  r := TVdbLogReader.Create(ADbPath, AKey);
  try
    Result := r.Prune(CutoffMs, KeepBases, AR, AErr);
  finally
    r.Free;
  end;
end;

function VdbLogPrune(const ADbPath: string; KeepDays, KeepBases: Integer;
  out AR: TVdbLogPruneResult; out AErr: string;
  const AKey: TBytes): Boolean;
var
  cut: Int64;
begin
  if KeepDays > 0 then
    cut := VdbLogNowMs - Int64(KeepDays) * Int64(86400000)
  else
    cut := 0;
  Result := VdbLogPruneAt(ADbPath, cut, KeepBases, AR, AErr, AKey);
end;

function VdbLogPruneToSeq(const ADbPath: string; AMinSeq: Int64;
  KeepBases: Integer; out AR: TVdbLogPruneResult;
  out AErr: string; const AKey: TBytes): Boolean;
var
  r: TVdbLogReader;
begin
  r := TVdbLogReader.Create(ADbPath, AKey);
  try
    Result := r.PruneToSeq(AMinSeq, KeepBases, AR, AErr);
  finally
    r.Free;
  end;
end;

{ ================= SK19-06: duz metin -> sifreli gecis ================= }

{ Bir DUZ kaydin (baslik 40 + yuk + crc32) sifreli karsiligini uretir.
  Mantiksal icerik DEGISMEZ: baslik baytlari aynen kopyalanir, yalniz RecLen
  yeni zarfi yansitir; yuk nonce + AES-CTR + HMAC ile sarilir ve CRC yenilenir.
  Uretilen baytlar BuildRec'in sifreli dalıyla ayni bicimdedir. }
function LogEncodeRecPlainToEnc(var C: TVdbLogCrypto;
  const APlain: TBytes): TBytes;
var
  rl, envLen, total: Integer;
  payload, nonce, env, tag: TBytes;
  crc: LongWord;
begin
  rl := Integer(ReadU32(APlain, 4));
  payload := Copy(APlain, VDBLOG_REC_HDR, rl);
  envLen := VDBLOG_ENC_OVERHEAD + rl;
  total := VDBLOG_REC_HDR + envLen + 4;
  SetLength(Result, total);
  Move(APlain[0], Result[0], VDBLOG_REC_HDR);
  PutU32(Result, 4, LongWord(envLen));
  LogNonce(C, nonce);
  Move(nonce[0], Result[VDBLOG_REC_HDR], VDBLOG_ENC_NONCE);
  if rl > 0 then
  begin
    Move(payload[0], Result[VDBLOG_REC_HDR + VDBLOG_ENC_NONCE], rl);
    LogXorInPlace(C.EncKey, nonce,
      @Result[VDBLOG_REC_HDR + VDBLOG_ENC_NONCE], rl);
  end;
  env := Copy(Result, VDBLOG_REC_HDR, envLen - VDBLOG_ENC_TAG);
  tag := LogMac(C, @Result[0], env);
  Move(tag[0], Result[VDBLOG_REC_HDR + envLen - VDBLOG_ENC_TAG],
    VDBLOG_ENC_TAG);
  crc := VDbCrc32OfBytes(Result, total - 4);
  PutU32(Result, total - 4, crc);
end;

{ Duz metin segmentini .mig dosyasina sifreli olarak yazar (kaynak DEGISMEZ). }
function LogConvertSeg(const ASrc, ADst: string; var C: TVdbLogCrypto;
  out ARecCount: Integer; out AErr: string): Boolean;
var
  S, O: TFileStream;
  hdr, all, enc: TBytes;
  rl, magic: Integer;
  crcStored: LongWord;
begin
  Result := False;
  ARecCount := 0;
  AErr := '';
  if not LogSegHeader(ASrc, hdr, AErr) then Exit;
  PutU32(hdr, 32, VDBLOG_SEG_FLAG_ENC);
  PutU64(hdr, 36, C.KeyId);
  PutU32(hdr, VDBLOG_SEG_HDR - 4, VDbCrc32OfBytes(hdr, VDBLOG_SEG_HDR - 4));
  S := TFileStream.Create(ASrc, fmOpenRead or fmShareDenyNone);
  try
    S.Position := VDBLOG_SEG_HDR;
    O := TFileStream.Create(ADst, fmCreate);
    try
      O.WriteBuffer(hdr[0], VDBLOG_SEG_HDR);
      while S.Position + VDBLOG_REC_HDR <= S.Size do
      begin
        SetLength(all, VDBLOG_REC_HDR);
        if S.Read(all[0], VDBLOG_REC_HDR) <> VDBLOG_REC_HDR then
        begin
          AErr := 'kayit basligi kesik: ' + ASrc;
          Exit;
        end;
        rl := Integer(ReadU32(all, 4));
        if (rl < 0) or (S.Position + rl + 4 > S.Size) then
        begin
          AErr := 'kayit uzunlugu gecersiz: ' + ASrc;
          Exit;
        end;
        SetLength(all, VDBLOG_REC_HDR + rl + 4);
        if rl > 0 then
          if S.Read(all[VDBLOG_REC_HDR], rl) <> rl then
          begin
            AErr := 'kayit yuku kesik: ' + ASrc;
            Exit;
          end;
        if S.Read(all[VDBLOG_REC_HDR + rl], 4) <> 4 then
        begin
          AErr := 'kayit crc alani kesik: ' + ASrc;
          Exit;
        end;
        crcStored := ReadU32(all, Length(all) - 4);
        if VDbCrc32OfBytes(all, Length(all) - 4) <> crcStored then
        begin
          AErr := 'kayit crc uyusmuyor (kaynak bozuk): ' + ASrc;
          Exit;
        end;
        magic := Integer(ReadU32(all, 0));
        if (magic <> Integer(VDBLOG_MAGIC_REC)) and
           (magic <> Integer(VDBLOG_MAGIC_END)) and
           (magic <> Integer(VDBLOG_MAGIC_BASE)) then
        begin
          AErr := 'bilinmeyen kayit magic: ' + ASrc;
          Exit;
        end;
        enc := LogEncodeRecPlainToEnc(C, all);
        O.WriteBuffer(enc[0], Length(enc));
        Inc(ARecCount);
      end;
      VDbFlushStream(O);
    finally
      O.Free;
    end;
  finally
    S.Free;
  end;
  VDbFlushDir(ExtractFileDir(ADst));
  Result := True;
end;

{ .mig segmentini ANAHTARLA bastan sona dogrular: baslik ENC + bizim KeyId,
  her kayit CRC + HMAC tag gecerli ve cozulebilir. }
function LogVerifyEncSeg(const APath: string; var C: TVdbLogCrypto;
  out ARecCount: Integer; out AErr: string): Boolean;
var
  S: TFileStream;
  hdr, raw: TBytes;
  E: TVdbLogEntry;
  isEnd: Boolean;
  ec: LongWord;
  n: Integer;
begin
  Result := False;
  ARecCount := 0;
  AErr := '';
  if not LogSegHeader(APath, hdr, AErr) then Exit;
  if (ReadU32(hdr, 32) and VDBLOG_SEG_FLAG_ENC) = 0 then
  begin
    AErr := 'dogrulama: segment sifreli degil (' + APath + ')';
    Exit;
  end;
  if ReadU64(hdr, 36) <> C.KeyId then
  begin
    AErr := 'dogrulama: anahtar kimligi uyusmuyor (' + APath + ')';
    Exit;
  end;
  S := TFileStream.Create(APath, fmOpenRead or fmShareDenyNone);
  try
    S.Position := VDBLOG_SEG_HDR;
    n := 0;
    while S.Position < S.Size do
    begin
      if not ReadOneRecordRaw(S, E, isEnd, ec, raw, C) then
      begin
        AErr := Format('dogrulama: kayit %d cozulemedi (%s)',
          [n + 1, APath]);
        Exit;
      end;
      Inc(n);
    end;
    ARecCount := n;
    Result := True;
  finally
    S.Free;
  end;
end;

function VdbLogMigrateToEncrypted(const ADbPath: string; const AKey: TBytes;
  out AErr: string; out AConverted: Integer): Boolean;
var
  dir: string;
  segs: TList<LongWord>;
  i, nOrig, nNew: Integer;
  C: TVdbLogCrypto;
  saltBytes, hdr: TBytes;
  src, mig, plain, e: string;
  flags: LongWord;
begin
  Result := False;
  AErr := '';
  AConverted := 0;
  if Length(AKey) = 0 then
  begin
    AErr := 'migration icin sifreleme anahtari gerekli';
    Exit;
  end;
  dir := VdbLogDirOf(ADbPath);
  if not DirectoryExists(dir) then
  begin
    Result := True;   { gunluk yok: yapilacak bir sey yok }
    Exit;
  end;
  LogDerive(AKey, C);
  if not C.Encrypted then
  begin
    AErr := 'sifreleme anahtari turetilemedi';
    Exit;
  end;
  { SK19-03 ile ayni kural: nonce salt CSPRNG'den; hata FAIL-CLOSED. }
  saltBytes := nil;
  try
    VDbCryptoOsRandomBytes(saltBytes, 8);
  except
    on E2: Exception do
    begin
      AErr := 'nonce salt uretilemedi (CSPRNG): ' + E2.Message;
      Exit;
    end;
  end;
  if Length(saltBytes) <> 8 then
  begin
    AErr := 'nonce salt uretilemedi (CSPRNG): eksik bayt';
    Exit;
  end;
  C.NonceSalt := ReadU64(saltBytes, 0);
  C.NonceCounter := 0;
  segs := LogSegNos(dir);
  try
    if segs.Count = 0 then
    begin
      Result := True;
      Exit;
    end;
    { 0) Onceki kesintiden kalan dosyalari kurtar. .mig her zaman yeniden
      uretilir; .plain yalniz asil dosya YOKKEN geri alinir (aksi halde
      incelenmek uzere korunur ve migration durur). }
    for i := 0 to segs.Count - 1 do
    begin
      src := IncludeTrailingPathDelimiter(dir) + 'seg-' +
        Format('%.6d', [segs[i]]) + '.vlog';
      plain := src + '.plain';
      mig := src + '.mig';
      if FileExists(plain) and (not FileExists(src)) then
        if not RenameFile(plain, src) then
        begin
          AErr := 'kurtarma: ' + plain + ' geri alinamadi';
          Exit;
        end;
      if FileExists(src) and FileExists(plain) then
      begin
        AErr := 'elle inceleme gerekli: hem ' + src + ' hem ' + plain +
          ' var (once .plain dosyasini dogrulayin)';
        Exit;
      end;
      if FileExists(mig) then SysUtils.DeleteFile(mig);
    end;
    { 1) ON DOGRULAMA: hicbir dosya degistirilmeden once tum zincir tutarli
      olmali; sifreli segmentler bizim anahtarimizla yazilmis olmali. }
    for i := 0 to segs.Count - 1 do
    begin
      src := IncludeTrailingPathDelimiter(dir) + 'seg-' +
        Format('%.6d', [segs[i]]) + '.vlog';
      if not LogSegHeader(src, hdr, e) then
      begin
        AErr := e;
        Exit;
      end;
      flags := ReadU32(hdr, 32);
      if (flags and not VDBLOG_SEG_FLAG_ENC) <> 0 then
      begin
        AErr := 'segment bilinmeyen bayrak tasiyor: ' + src;
        Exit;
      end;
      if (flags and VDBLOG_SEG_FLAG_ENC) <> 0 then
        if ReadU64(hdr, 36) <> C.KeyId then
        begin
          AErr := 'segment farkli anahtarla sifrelenmis: ' + src;
          Exit;
        end;
    end;
    { 2) Donusum: her segment ayri ayri yazilir, dogrulanir, atomik degisir. }
    for i := 0 to segs.Count - 1 do
    begin
      src := IncludeTrailingPathDelimiter(dir) + 'seg-' +
        Format('%.6d', [segs[i]]) + '.vlog';
      if not FileExists(src) then Continue;
      if not LogSegHeader(src, hdr, e) then
      begin
        AErr := e;
        Exit;
      end;
      if (ReadU32(hdr, 32) and VDBLOG_SEG_FLAG_ENC) <> 0 then Continue;
      mig := src + '.mig';
      plain := src + '.plain';
      if not LogConvertSeg(src, mig, C, nOrig, e) then
      begin
        SysUtils.DeleteFile(mig);
        AErr := e;
        Exit;
      end;
      if not LogVerifyEncSeg(mig, C, nNew, e) then
      begin
        SysUtils.DeleteFile(mig);
        AErr := e;
        Exit;
      end;
      if nNew <> nOrig then
      begin
        SysUtils.DeleteFile(mig);
        AErr := Format('dogrulama: kayit sayisi uyusmuyor (%d <> %d): %s',
          [nNew, nOrig, src]);
        Exit;
      end;
      { Atomik degistirme: kaynak .plain'e tasinir, .mig asil ada gecer.
        Kaynak ancak basarili dogrulama + rename SONRASI silinir. }
      if not RenameFile(src, plain) then
      begin
        SysUtils.DeleteFile(mig);
        AErr := 'segment adi degistirilemedi: ' + src;
        Exit;
      end;
      if not RenameFile(mig, src) then
      begin
        RenameFile(plain, src);
        SysUtils.DeleteFile(mig);
        AErr := 'yeni segment yerine konamadi: ' + src;
        Exit;
      end;
      VDbFlushDir(dir);
      SysUtils.DeleteFile(plain);
      Inc(AConverted);
      if (VdbLogDebugMigrateAbortAfter > 0) and
         (AConverted >= VdbLogDebugMigrateAbortAfter) then
      begin
        AErr := 'test: migration kesintiye ugradi';
        Exit;
      end;
    end;
    { 3) Son tarama: hicbir duz metin segment kalmamali. }
    for i := 0 to segs.Count - 1 do
    begin
      src := IncludeTrailingPathDelimiter(dir) + 'seg-' +
        Format('%.6d', [segs[i]]) + '.vlog';
      if not FileExists(src) then Continue;
      if not LogSegHeader(src, hdr, e) then
      begin
        AErr := e;
        Exit;
      end;
      if (ReadU32(hdr, 32) and VDBLOG_SEG_FLAG_ENC) = 0 then
      begin
        AErr := 'son tarama: segment hala duz metin: ' + src;
        Exit;
      end;
    end;
    Result := True;
  finally
    segs.Free;
  end;
end;

initialization
  GSegIdxGate := TCriticalSection.Create;

finalization
  if GSegIdx <> nil then
  begin
    while GSegIdx.Count > 0 do
    begin
      GSegIdx[GSegIdx.Count - 1].Free;
      GSegIdx.Delete(GSegIdx.Count - 1);
    end;
    GSegIdx.Free;
    GSegIdx := nil;
  end;
  FreeAndNil(GSegIdxGate);

end.
