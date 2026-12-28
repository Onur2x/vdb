unit VDbDiskIdx;
{ Kalici (diskte) ikincil indeks deposu - SKILL12.

  VDbBTreeDisk'ten farki: anahtarlar sabit 8 bayt degil, DEGISKEN uzunlukta
  metindir. Boylece motorun gercek indeks anahtarlari (tek kolon metin, cok
  kolonlu "<len>:<val>..." kodlamasi) ve siralamasi dogrudan bu agacta
  saklanabilir. Siralama motordan enjekte edilir (TVDbDixCmp), boylece
  TIdxSkipCmp ile ayni sonuc uretilir.

  Model (veri kaybi yok):
    - Indeks turetmedir; dogru olan heap'tir. Stamp = heap commit sayaci.
    - Yazma sirasi: once heap commit (WAL + fsync), sonra indeks delta'si
      uygulanir ve meta Stamp = yeni sayac ile yazilir.
    - Arada cokme olursa Stamp uyusmaz; acilista indeks heap taramasindan
      yeniden kurulur. Bayat indeks asla servis edilmez.

  Sayfa duzeni: 4096 bayt. 0/1 meta (cift kopya = commit noktasi), veri 2'den
  baslar. Her sayfada CRC32 vardir ve okurken dogrulanir. Yazma COW'dur:
  hicbir sayfa yerinde guncellenmez, meta en son yazilir. }

{$mode delphi}{$H+}

interface

uses
  SysUtils, Classes, Generics.Collections, VDbCrc32, VDbSync
;

const
  DIX_PAGE_SIZE   = 4096;
  DIX_MAGIC       = $31584944; { 'DIX1' }
  DIX_VER         = 1;
  DIX_HDR_SIZE    = 32;
  DIX_META_PAGES  = 2;
  DIX_FIRST_DATA  = 2;
  DIX_LEAF        = 2;
  DIX_INTERNAL    = 1;
  DIX_META        = 3;
  DIX_CACHE_PAGES = 64;        { salt-okunur sayfa onbellegi: 256 KB }
  DIX_MAX_KEY     = 1000;      { daha buyuk anahtar/deger reddedilir }
  DIX_MAX_CELL    = 3000;      { tek hucre bir sayfaya sigmali }

  { SKILL12 cokme matrisi: DETERMINISTIK enjeksiyon noktalari. Uretimde
    VDbDixCrashStage = DIX_CRASH_NONE iken yalnizca bir tamsayi
    karsilastirmasi yapilir; kanca cagrilmaz. Testler sureci burada GERCEK
    olarak oldurur (Close/Destroy/finalization calismaz).

    Bolunme/birlestirme/kok degisimi BELLEKTE olur ve diske ancak Commit
    icinde iner; bu yuzden gozlenebilir cokme pencereleri sayfa yazimi ve
    meta yazimidir. }
  DIX_CRASH_NONE      = 0;
  DIX_CRASH_PRE_PAGE  = 1;  { sayfa yazimi oncesi: hicbir sey yazilmadi }
  DIX_CRASH_POST_PAGE = 2;  { sayfalar indi, META yazilmadi (eski commit) }
  DIX_CRASH_PRE_META  = 3;  { meta yazimi oncesi (POST_PAGE ile ayni durum) }
  DIX_CRASH_POST_META = 4;  { meta yazildi, fsync YOK }
  DIX_CRASH_MID_PAGES = 5;  { ilk sayfa indi, kalanlar inmedi, fsync YOK }

type
  TVdbDixCrashHook = procedure;

type
  EDixError = class(Exception);
  EDixCellTooLarge = class(EDixError);

  TDixPageBuf = array[0..DIX_PAGE_SIZE - 1] of Byte;

  TVDbDixEntry = record
    Key: string;
    Val: string;
    Cov: string;
  end;
  TVDbDixEntries = array of TVDbDixEntry;
  TVDbDixVisitFunc = function(Data: Pointer; const E: TVDbDixEntry): Boolean;

  TDixSep = record
    { Ayirici = sag alt agacin ILK girisinin TAM anahtari (Key + Val).
      Yalniz Key tutmak yetmez: ayni anahtarin farkli pk'lari bir sayfa
      bolunmesinin iki yanina dusebilir ve o zaman "esitse saga git"
      yonlendirmesi soldaki pk'lari atlar (sessiz eksik satir). }
    Key: string;
    Val: string;
    Child: LongWord;
    { SKILL31 §4: cocuk alt agacin PK min/max ust siniri (genis olabilir). }
    MinPk: Int64;
    MaxPk: Int64;
    BoundsValid: Boolean;
  end;
  TDixSepArray = array of TDixSep;

  { Siralama motordan enjekte edilir.
    CompareEntries: tam giris sirasi (anahtar + deger) = TIdxSkipCmp.FullCompare.
    CompareKeyBound: aralik siniri icin anahtar-only karsilastirma =
      TIdxSkipCmp.LeadCompare / ExactCompare. }
  TVDbDixCmp = class
  public
    function CompareEntries(const AKey1, AVal1, AKey2, AVal2: string): Integer; virtual; abstract;
    function CompareKeyBound(const AKey, ABound: string): Integer; virtual; abstract;
  end;

  TDixCursor = record
    PathNo: array[0..63] of LongWord;
    PathIdx: array[0..63] of Integer;
    Depth: Integer;
    Leaf: TVDbDixEntries;
    Pos: Integer;
    Valid: Boolean;
  end;

  TVDbDiskIdx = class
  private
    FFileName: string;
    FStream: THandleStream;
    FReadOnly: Boolean;
    FCmp: TVDbDixCmp;
    FSeq: Int64;
    FRoot: LongWord;
    FPageCount: LongWord;
    FHeight: Integer;
    FNKeys: Int64;
    FStamp: Int64;
    FSig: Int64;
    FPages: array of TDixPageBuf;
    FPageNo: array of LongWord;
    { SKILL22 P2: tampon dizileri ARTIMLI buyur. Onceki surum her yeni
      sayfa/islem icin `SetLength(..., N+1)` yapiyordu; FPC bu durumda
      diziyi yeniden tahsis edip eski TUM ogeleri kopyalar (O(N^2) bellek
      trafigi). 100k girdili bir indekste binlerce sayfa acildigi icin
      commit saniyelerce suruyordu. `FPageBufN` GERCEK oge sayisidir;
      `FPageBufCap` ayrilan kapasitedir. }
    FPageBufN: Integer;
    FPageBufCap: Integer;
    FFreeCap: Integer;
    FPendingCap: Integer;
    FMap: TDictionary<LongWord, Integer>;
    FFree: array of LongWord;
    FFreeCount: Integer;
    FPending: array of LongWord;
    FPendingCount: Integer;
    FCache: TDictionary<LongWord, TDixPageBuf>;
    FCacheQ: array of LongWord;
    FCacheN: Integer;
    FModified: Boolean;
    FTxnOps: Integer;
    FAutoCommit: Integer;
    FCommitOnClose: Boolean;
    { SKILL22 W-1: durabilite sozlesmesi. Backend `DurableOnFlush=0` iken
      true olur; commit fsync YAPMAZ (WAL/heap tarafi da ayni sozlesmeyi
      uygular: fsync checkpoint/kapanisa ertelenir). Yazimlar yine
      yapilir; yalniz disk bariyeri atlanir. Varsayilan True = eski
      davranis (tam dayaniklilik). }
    FSyncOnCommit: Boolean;
    { SKILL30 §1: diskteki meta kopyasinin isaretledigi "veri sayfalari
      fsync edildi" bayragi. False ise agac guvenilir degildir (cokme
      sonrasi heap'ten yeniden kurulur). }
    FOnDiskDurable: Boolean;
    FSyncCount: Int64;
    FPagesWritten: Int64;
    FPagesRead: Int64;
    FPreStart: LongWord;
    FPreCount: Integer;
    FPreBuf: array of Byte;
    FPreValid: Boolean;
    { SKILL30 §5: sayfa onbellek/prefetch olcum sayaclari. }
    FPreUsed: array of Boolean;
    FPrefetchReads: Int64;
    FPrefetchPages: Int64;
    FPrefetchUsed: Int64;
    FPrefetchWasted: Int64;
    FCacheHits: Int64;
    FCacheMisses: Int64;
    FInvalidations: Int64;
  private
    procedure InvalidatePrefetch;
    procedure ResetStorage;
    procedure LoadMeta;
    procedure MarkReachable;
    function NewPage(AKind, ALevel: Byte): LongWord;
    function BufIdx(ANo: LongWord): Integer;
    procedure StoreBuf(ANo: LongWord; const P: TDixPageBuf);
    procedure LoadBuf(ANo: LongWord; out P: TDixPageBuf);
    procedure ReadPageSlow(ANo: LongWord; out P: TDixPageBuf);
    procedure ReadPage(ANo: LongWord; out P: TDixPageBuf);
    procedure ReadPageCached(ANo: LongWord; out P: TDixPageBuf);
    procedure DropCache;
    procedure PushPending(ANo: LongWord);
    procedure PushFree(ANo: LongWord);
    procedure ReleasePage(ANo: LongWord);
    function MutPage(ANo: LongWord; out AKind, ALevel: Byte): LongWord;
    function StoreCOWPage(ANo: LongWord; var AP: TDixPageBuf): LongWord;
    procedure WriteMeta(ADurable: Boolean);
    procedure AfterOp;
    procedure CrashPoint(AStage: Integer);
    procedure EnsureWritable;
    procedure DecodeLeaf(const P: TDixPageBuf; out E: TVDbDixEntries);
    procedure DecodeInt(const P: TDixPageBuf; out S: TDixSepArray; out ALevel: Integer);
    procedure EncodeLeaf(var P: TDixPageBuf; ALevel: Integer; const E: TVDbDixEntries;
      ACount: Integer);
    procedure EncodeLeafRange(var P: TDixPageBuf; ALevel: Integer;
      const E: TVDbDixEntries; AStart, ACount: Integer);
    procedure EncodeInt(var P: TDixPageBuf; ALevel: Integer; const S: TDixSepArray;
      ACount: Integer);
    procedure SetLeaf(ANo: LongWord; ALevel: Integer; const E: TVDbDixEntries);
    procedure SetInt(ANo: LongWord; ALevel: Integer; const S: TDixSepArray);
    function LeafSize(const E: TVDbDixEntries; ACount: Integer): Integer;
    function IntSize(const S: TDixSepArray; ACount: Integer): Integer;
    function CursorFirst(out C: TDixCursor): Boolean;
    function CursorSeekKey(out C: TDixCursor; const ABound: string; AInclusive: Boolean): Boolean;
    function CursorSeekGT(out C: TDixCursor; const AKey, AVal: string): Boolean;
    function CursorNext(var C: TDixCursor): Boolean;
    procedure DescendLeftmost(ANo: LongWord; var C: TDixCursor);
    function ChildIdxKey(const S: TDixSepArray; const AKey, AVal: string): Integer;
    function LeafLowerBoundKey(const E: TVDbDixEntries; const AKey: string): Integer;
    function KeyCmp(const A, B: string): Integer;
    function AppendEntry(var A: TVDbDixEntries; N: Integer; const E: TVDbDixEntry): Integer;
    function DeleteBatchNode(ANo: LongWord; const D: TVDbDixEntries;
      DL, DR: Integer; AIsRoot: Boolean; out AOutNo: LongWord;
      out AEmptied, AMinChanged: Boolean;
      out AMinKey, AMinVal: string): Integer;
    function DeletePkRangeNode(ANo: LongWord; ALo, AHi: Int64;
      AIsRoot, APruneKey: Boolean; const ALoKey, AHiKey: string;
      const AIvLo, AIvHi: array of string; AIvN: Integer;
      out AOutNo: LongWord;
      out AEmptied, AMinChanged: Boolean;
      out AMinKey, AMinVal: string;
      out AChildValid: Boolean; out AChildMinPk, AChildMaxPk: Int64): Integer;
  public
    class function TryOpen(const AFileName: string; ACmp: TVDbDixCmp; AReadOnly: Boolean;
      out ATree: TVDbDiskIdx; out AReason: string): Boolean;
    { SKILL30 §2: beklenen imza/damga meta okumasindan hemen sonra
      dogrulanir; eski dosya icin tum agaci CRC'leyerek taramak (MarkReachable)
      bosuna yapilmaz. }
    class function TryOpenExpect(const AFileName: string; ACmp: TVDbDixCmp;
      AReadOnly: Boolean; AExpectSig, AExpectStamp: Int64;
      out ATree: TVDbDiskIdx; out AReason: string): Boolean;
    class function CreateNew(const AFileName: string; ACmp: TVDbDixCmp): TVDbDiskIdx;
    destructor Destroy; override;
    procedure BuildSorted(const AEntries: TVDbDixEntries; AStamp, ASig: Int64);
    function Insert(const AKey, AVal, ACov: string): Boolean;
    function Remove(const AKey, AVal: string): Boolean;
    function DeleteBatch(const D: TVDbDixEntries): Integer;
    function DeleteByPkRange(ALo, AHi: Int64): Integer;
    { SKILL29: indeks anahtari PK kolonuysa (key = pk) ust dugum
      ayiricilarina gore aralik disi alt agaclari ziyaret etmeden siler. }
    function DeleteByPkRangeKeyed(ALo, AHi: Int64): Integer;
    function CollectRange(const ALo, AHi: string; AHasLo, AHasHi, ALoInc, AHiInc: Boolean;
      out AEntries: TVDbDixEntries): Integer;
    function CollectRangeVisit(const ALo, AHi: string; AHasLo, AHasHi, ALoInc, AHiInc: Boolean;
      Data: Pointer; Visit: TVDbDixVisitFunc): Integer;
    function CountRange(const ALo, AHi: string; AHasLo, AHasHi, ALoInc, AHiInc: Boolean): Int64;
    function All(out AEntries: TVDbDixEntries): Integer;
    function Find(const AKey, AVal: string; out ACov: string): Boolean;
    function Count: Int64;
    function Height: Integer;
    function PageCount: LongWord;
    function RootPage: LongWord;
    function FreePageCount: Integer;
    function Verify(out AReport: string): Boolean;
    procedure Commit;
    { SKILL22 W-3: yazma guard'i icin meta okumasi, ZATEN ACIK akis
      uzerinden. `VDbDixPeekMeta` dosyayi her commit'te yeniden acar
      (olculen: tekil autocommit UPDATE'te 3-8 ms; commit'in tamami 5-7 ms).
      Ayni tanitici uzerinden okumak ayni garantiyi verir: baska bir
      oturum/surec indekse yazdiysa DOSYA ICERIGI degisir ve buradaki
      damga/imza uyusmaz. Cagiran, agacin kilidini tutmalidir. }
    function PeekMetaOnStream(out AStamp, ASig: Int64;
      out AReason: string): Boolean;
    { SKILL31 §2: acik stream'in fiziksel dosya kimligi (silme guvenligi). }
    function FileIdentity(out AId: QWord): Boolean;
    property Stamp: Int64 read FStamp write FStamp;
    property Signature: Int64 read FSig write FSig;
    property FileName: string read FFileName;
    property PagesWritten: Int64 read FPagesWritten;
    { SKILL12: diskten okunan sayfa sayisi. Onbellek 64 sayfa ile sinirli
      oldugundan bu sayac "indeksin tamami yuklendi mi" sorusunu olcer. }
    property PagesRead: Int64 read FPagesRead;
    property SyncCount: Int64 read FSyncCount;
    { SKILL22 W-1: False = commit fsync etmez (DurableOnFlush=0). }
    property SyncOnCommit: Boolean read FSyncOnCommit write FSyncOnCommit;
    { SKILL30 §5: sayfa onbellek/prefetch olcumleri. }
    class function Crc32OfPage(const P: TDixPageBuf): LongWord;
    { §5 testi: paylasilan buffer uzerinde dogrudan CRC (buffer'a yazmaz). }
    class function Crc32Raw(var P: TDixPageBuf): LongWord;
    procedure ProbeReadCached(ANo: LongWord);
    procedure ProbeDropCache;
    property CacheHits: Int64 read FCacheHits;
    property CacheMisses: Int64 read FCacheMisses;
    property PrefetchReads: Int64 read FPrefetchReads;
    property PrefetchPages: Int64 read FPrefetchPages;
    property PrefetchUsed: Int64 read FPrefetchUsed;
    property PrefetchWasted: Int64 read FPrefetchWasted;
    property Invalidations: Int64 read FInvalidations;
    procedure ResetPageCounters;
    { SKILL30 §1: meta'daki Durable bayragi. True ise veri sayfalari
      fsync edilmis ve meta bu durumu isaretlemistir. }
    property Flushed: Boolean read FOnDiskDurable;
    property CommitOnClose: Boolean read FCommitOnClose write FCommitOnClose;
    property AutoCommitEvery: Integer read FAutoCommit write FAutoCommit;
    property ReadOnly: Boolean read FReadOnly;
  end;

function DixCellSize(const AKey, AVal, ACov: string): Integer;

{ UCUZ META OKUMASI: agaci ACMADAN (sayfa haritasi kurmadan) yalniz iki meta
  sayfasini okur ve damga/imza verir. Amac: "dosya hala benim tabanim mi?"
  kontrolu — yazan bir oturum, baska bir oturumun araya yazip yazmadigini
  tam agaci acmadan anlar. Dogrulama kurallari LoadMeta ile AYNIDIR. }
function VDbDixPeekMeta(const AFileName: string; out AStamp, ASig: Int64;
  out AReason: string): Boolean;

{ SKILL22 W-3 TESHIS: meta kontrolunun KAYNAGI. Kalici kapi
  (tests/write_path) "commit basina TAZE DOSYA ACILMIYOR" kosulunu
  zamanlamaya bagli olmadan bununla dogrular. Uretimde yalniz sayac
  artar; davranis degismez. }
procedure VDbDixMetaPeekCounters(out AStreamPeeks, AOpenPeeks: Int64);
procedure VDbDixMetaPeekReset;
{ SKILL30 §1: disk indeks fsync'larini veri sayfasi / meta olarak ayirir. }
procedure VDbDixSyncCounters(out ADataFsyncs, AMetaFsyncs: Int64);
procedure VDbDixSyncReset;

{ SKILL12: cokme enjeksiyonu. Ikisi de varsayilan olarak ETKISIZDIR. }
var
  VDbDixCrashStage: Integer;
  VDbDixCrashHook: TVdbDixCrashHook;

implementation

type
  TDixHdr = packed record
    PageNo: LongWord;
    Kind: Byte;
    Level: Byte;
    NKeys: Word;
    Reserved: LongWord;
    Flags: LongWord;
    Crc: LongWord;
    Tail: array[0..11] of Byte;
  end;
  PDixHdr = ^TDixHdr;

  TDixSlot = packed record
    Off: Word;
    Len: Word;
  end;
  PDixSlot = ^TDixSlot;

  TDixMetaRec = packed record
    Magic: LongWord;
    Ver: LongWord;
    PageSize: LongWord;
    Seq: Int64;
    Root: LongWord;
    PageCount: LongWord;
    Height: Word;
    Pad: Word;
    NKeys: Int64;
    Stamp: Int64;
    Sig: Int64;
    Reserved: array[0..7] of Byte;
  end;
  PDixMetaRec = ^TDixMetaRec;

function Hd(const P: TDixPageBuf): PDixHdr; inline;
begin
  Result := PDixHdr(@P[0]);
end;

function Slt(const P: TDixPageBuf; i: Integer): PDixSlot; inline;
begin
  Result := PDixSlot(@P[DIX_HDR_SIZE + i * 4]);
end;

{$IFDEF APPLPROF}
procedure DixQpc(var v: Int64);
  stdcall; external 'kernel32' name 'QueryPerformanceCounter';
function DixQpcFreq(var v: Int64): LongBool;
  stdcall; external 'kernel32' name 'QueryPerformanceFrequency';
{$ENDIF}

function CP(const P: TDixPageBuf; i: Integer): PByte; inline;
begin
  Result := @P[Slt(P, i)^.Off];
end;

function DixCellSize(const AKey, AVal, ACov: string): Integer;
begin
  Result := 8 + Length(AKey) + Length(AVal) + Length(ACov);
end;

function PageCrc(var P: TDixPageBuf): LongWord;
var
  zero: LongWord;
begin
  { SKILL30: Crc alani (offset 16..19) sifirlanmis kabul edilerek parcali
    hesaplanir. Buffer'a YAZILMAZ: ayni buffer'in baska thread tarafindan
    okunmasi sirasinda gecici alan degisikligi/exception riski yoktur. }
  zero := 0;
  Result := VDbCrc32Init;
  Result := VDbCrc32UpdatePtr(Result, @P[0], 16);
  Result := VDbCrc32UpdatePtr(Result, @zero, 4);
  Result := VDbCrc32UpdatePtr(Result, @P[20], DIX_PAGE_SIZE - 20);
  Result := VDbCrc32Final(Result);
end;

function CrcOk(var P: TDixPageBuf): Boolean;
begin
  Result := Hd(P)^.Crc = PageCrc(P);
end;

class function TVDbDiskIdx.Crc32OfPage(const P: TDixPageBuf): LongWord;
var
  tmp: TDixPageBuf;
begin
  tmp := P;
  Result := PageCrc(tmp);
end;

class function TVDbDiskIdx.Crc32Raw(var P: TDixPageBuf): LongWord;
begin
  Result := PageCrc(P);
end;

procedure TVDbDiskIdx.ProbeReadCached(ANo: LongWord);
var
  P: TDixPageBuf;
begin
  ReadPageCached(ANo, P);
  if not CrcOk(P) then
    raise EDixError.CreateFmt('onbellek sayfa CRC bozuk: %d', [ANo]);
end;

procedure TVDbDiskIdx.ProbeDropCache;
begin
  DropCache;
end;

procedure TVDbDiskIdx.ResetPageCounters;
begin
  FPrefetchReads := 0;
  FPrefetchPages := 0;
  FPrefetchUsed := 0;
  FPrefetchWasted := 0;
  FCacheHits := 0;
  FCacheMisses := 0;
  FInvalidations := 0;
end;

var
  { SKILL22 W-3 TESHIS sayaclari (yalniz kapilar okur). LongInt: FPC'nin
    InterlockedIncrement imzasi `var LongInt` ister. }
  GDixMetaStreamPeeks: LongInt = 0;
  GDixMetaOpenPeeks: LongInt = 0;

procedure VDbDixMetaPeekCounters(out AStreamPeeks, AOpenPeeks: Int64);
begin
  AStreamPeeks := GDixMetaStreamPeeks;
  AOpenPeeks := GDixMetaOpenPeeks;
end;

procedure VDbDixMetaPeekReset;
begin
  InterlockedExchange(GDixMetaStreamPeeks, 0);
  InterlockedExchange(GDixMetaOpenPeeks, 0);
end;

var
  GDixDataFsyncs: LongInt = 0;
  GDixMetaFsyncs: LongInt = 0;

procedure VDbDixSyncCounters(out ADataFsyncs, AMetaFsyncs: Int64);
begin
  ADataFsyncs := GDixDataFsyncs;
  AMetaFsyncs := GDixMetaFsyncs;
end;

procedure VDbDixSyncReset;
begin
  InterlockedExchange(GDixDataFsyncs, 0);
  InterlockedExchange(GDixMetaFsyncs, 0);
end;

function VDbDixPeekMeta(const AFileName: string; out AStamp, ASig: Int64;
  out AReason: string): Boolean;
var
  fs: THandleStream;
  i, best: Integer;
  P: TDixPageBuf;
  M: PDixMetaRec;
  bestSeq: Int64;
begin
  InterlockedIncrement(GDixMetaOpenPeeks);
  Result := False;
  AStamp := 0;
  ASig := 0;
  AReason := '';
  if not FileExists(AFileName) then
  begin
    AReason := 'dosya yok';
    Exit;
  end;
  fs := nil;
  try
    try
      fs := VDbOpenStreamNoFlock(AFileName, True, False);
      if fs.Size < Int64(DIX_META_PAGES) * DIX_PAGE_SIZE then
      begin
        AReason := 'dosya cok kisa';
        Exit;
      end;
      best := -1;
      bestSeq := 0;
      for i := 0 to DIX_META_PAGES - 1 do
      begin
        fs.Position := Int64(i) * DIX_PAGE_SIZE;
        if fs.Read(P, DIX_PAGE_SIZE) <> DIX_PAGE_SIZE then Continue;
        if Hd(P)^.Kind <> DIX_META then Continue;
        if not CrcOk(P) then Continue;
        M := PDixMetaRec(@P[DIX_HDR_SIZE]);
        if (M^.Magic <> DIX_MAGIC) or (M^.Ver <> DIX_VER) or
           (M^.PageSize <> DIX_PAGE_SIZE) then
          Continue;
        if (M^.PageCount < DIX_FIRST_DATA) or (M^.Root >= M^.PageCount) then
          Continue;
        if (M^.Height < 1) or (M^.Height > 64) then
          Continue;
        if (best < 0) or (M^.Seq > bestSeq) then
        begin
          best := i;
          bestSeq := M^.Seq;
          AStamp := M^.Stamp;
          ASig := M^.Sig;
        end;
      end;
      if best < 0 then
      begin
        AReason := 'gecerli meta yok';
        Exit;
      end;
      Result := True;
    except
      on E: Exception do
      begin
        AReason := E.ClassName + ': ' + E.Message;
        Exit;
      end;
    end;
  finally
    fs.Free;
  end;
end;

procedure InitPage(var P: TDixPageBuf; AKind, ALevel: Byte);
begin
  FillChar(P, DIX_PAGE_SIZE, 0);
  Hd(P)^.Kind := AKind;
  Hd(P)^.Level := ALevel;
  Hd(P)^.NKeys := 0;
end;

procedure WriteLeafCell(var P: TDixPageBuf; AOff: Integer;
  const AKey, AVal, ACov: string);
var
  o: Integer;
begin
  PWord(@P[AOff])^ := Length(AKey);
  PWord(@P[AOff + 2])^ := Length(AVal);
  PLongWord(@P[AOff + 4])^ := Length(ACov);
  o := AOff + 8;
  if Length(AKey) > 0 then
  begin
    Move(AKey[1], P[o], Length(AKey));
    Inc(o, Length(AKey));
  end;
  if Length(AVal) > 0 then
  begin
    Move(AVal[1], P[o], Length(AVal));
    Inc(o, Length(AVal));
  end;
  if Length(ACov) > 0 then
    Move(ACov[1], P[o], Length(ACov));
end;

procedure ReadLeafCell(const P: TDixPageBuf; AOff: Integer; out E: TVDbDixEntry);
var
  kl, vl: Word;
  cl: LongWord;
  o: Integer;
begin
  kl := PWord(@P[AOff])^;
  vl := PWord(@P[AOff + 2])^;
  cl := PLongWord(@P[AOff + 4])^;
  o := AOff + 8;
  SetLength(E.Key, kl);
  if kl > 0 then
  begin
    Move(P[o], E.Key[1], kl);
    Inc(o, kl);
  end;
  SetLength(E.Val, vl);
  if vl > 0 then
  begin
    Move(P[o], E.Val[1], vl);
    Inc(o, vl);
  end;
  SetLength(E.Cov, cl);
  if cl > 0 then
    Move(P[o], E.Cov[1], cl);
end;

const
  DIX_PKB_FLAG = $B1;
  DIX_PF_CHILDBOUNDS = $A5;

procedure WriteIntCell(var P: TDixPageBuf; AOff: Integer; const AKey, AVal: string;
  AChild: LongWord; AMinPk, AMaxPk: Int64; AValid: Boolean);
var
  kl, vl: Integer;
begin
  kl := Length(AKey);
  vl := Length(AVal);
  PWord(@P[AOff])^ := kl;
  PWord(@P[AOff + 2])^ := vl;
  PLongWord(@P[AOff + 4])^ := AChild;
  Move(AMinPk, P[AOff + 8], 8);
  Move(AMaxPk, P[AOff + 16], 8);
  if AValid then P[AOff + 24] := DIX_PKB_FLAG else P[AOff + 24] := 0;
  if kl > 0 then
    Move(AKey[1], P[AOff + 25], kl);
  if vl > 0 then
    Move(AVal[1], P[AOff + 25 + kl], vl);
end;

procedure ReadIntCell(const P: TDixPageBuf; AOff: Integer; out AKey, AVal: string;
  out AChild: LongWord; out AMinPk, AMaxPk: Int64; out AValid: Boolean;
  AExtended: Boolean);
var
  kl, vl: Word;
  o: Integer;
begin
  kl := PWord(@P[AOff])^;
  vl := PWord(@P[AOff + 2])^;
  AChild := PLongWord(@P[AOff + 4])^;
  AMinPk := 0;
  AMaxPk := 0;
  AValid := False;
  if AExtended then
  begin
    Move(P[AOff + 8], AMinPk, 8);
    Move(P[AOff + 16], AMaxPk, 8);
    AValid := (P[AOff + 24] = DIX_PKB_FLAG) and (AMinPk <= AMaxPk);
    o := AOff + 25;
  end
  else
    o := AOff + 8;
  SetLength(AKey, kl);
  if kl > 0 then
    Move(P[o], AKey[1], kl);
  SetLength(AVal, vl);
  if vl > 0 then
    Move(P[o + kl], AVal[1], vl);
end;

{ SKILL31 §4: sayfa basina PK min/max sinirlari. Header'in kullanilmayan
  alanlarinda (Reserved+Flags = offset 8..15 min, Tail[0..7] = 20..27 max,
  Tail[8] = gecerlilik bayragi) tutulur; CRC bu baytlari kapsar. Eski
  sayfalarda bayrak 0'dir -> sinir bilinmez, tam tarama yapilir. Sinirlar
  her zaman gercek kumeyi KAPSAYAN ust sinirdir; dar olmasi guvenlidir,
  genis olmasi yalnizca budamayi azaltir. }
procedure SetPagePkBounds(var P: TDixPageBuf; AValid: Boolean;
  AMin, AMax: Int64);
begin
  if not AValid then
  begin
    FillChar(P[8], 4, 0);
    P[28] := 0;
    FillChar(P[20], 8, 0);
    Exit;
  end;
  Move(AMin, P[8], 8);
  Move(AMax, P[20], 8);
  P[28] := DIX_PKB_FLAG;
end;

function GetPagePkBounds(const P: TDixPageBuf; out AMin, AMax: Int64): Boolean;
begin
  Result := False;
  AMin := 0;
  AMax := 0;
  if P[28] <> DIX_PKB_FLAG then Exit;
  Move(P[8], AMin, 8);
  Move(P[20], AMax, 8);
  Result := (AMin <= AMax);
end;

function ParseCanonI64Bytes(P: PByte; L: Integer; out V: Int64): Boolean;
var
  i, start, digits: Integer;
  neg: Boolean;
  q: QWord;
begin
  Result := False;
  V := 0;
  if (L <= 0) or (L > 20) then Exit;
  neg := P[0] = Ord('-');
  if neg then start := 1 else start := 0;
  if start >= L then Exit;
  digits := L - start;
  if digits > 19 then Exit;
  if (digits > 1) and (P[start] = Ord('0')) then Exit;
  if neg and (digits = 1) and (P[start] = Ord('0')) then Exit;
  q := 0;
  for i := start to L - 1 do
  begin
    if (P[i] < Ord('0')) or (P[i] > Ord('9')) then Exit;
    q := q * 10 + (P[i] - Ord('0'));
  end;
  if neg then
  begin
    if q > QWord(High(Int64)) + 1 then Exit;
    if q = QWord(High(Int64)) + 1 then
      V := Low(Int64)
    else
      V := -Int64(q);
  end
  else
  begin
    if q > QWord(High(Int64)) then Exit;
    V := Int64(q);
  end;
  Result := True;
end;

function ParseCanonI64Str(const S: string; out V: Int64): Boolean;
begin
  if Length(S) = 0 then
  begin
    V := 0;
    Exit(False);
  end;
  Result := ParseCanonI64Bytes(@S[1], Length(S), V);
end;

procedure ComputeLeafPkBounds(const P: TDixPageBuf; out AValid: Boolean;
  out AMin, AMax: Int64);
var
  i, n, off, kl, vl: Integer;
  v: Int64;
begin
  AValid := False;
  AMin := 0;
  AMax := 0;
  n := Hd(P)^.NKeys;
  if n <= 0 then Exit;
  for i := 0 to n - 1 do
  begin
    off := Slt(P, i)^.Off;
    kl := PWord(@P[off])^;
    vl := PWord(@P[off + 2])^;
    if not ParseCanonI64Bytes(@P[off + 8 + kl], vl, v) then
    begin
      AValid := False;
      Exit;
    end;
    if (not AValid) or (v < AMin) then AMin := v;
    if (not AValid) or (v > AMax) then AMax := v;
    AValid := True;
  end;
end;

{ ------------------------------- nesne yasami ------------------------------ }

class function TVDbDiskIdx.CreateNew(const AFileName: string;
  ACmp: TVDbDixCmp): TVDbDiskIdx;
begin
  if FileExists(AFileName) then
    { Indeks turetmedir; eski dosyayi silmek kullanici verisini etkilemez. }
    if not DeleteFile(AFileName) then
      raise EDixError.Create('Indeks dosyasi silinemedi: ' + AFileName);
  Result := TVDbDiskIdx.Create;
  Result.FFileName := AFileName;
  Result.FCmp := ACmp;
  Result.FReadOnly := False;
  Result.FCommitOnClose := True;
  Result.FSyncOnCommit := True;
  Result.FAutoCommit := 4096;
  Result.FMap := TDictionary<LongWord, Integer>.Create;
  Result.FCache := TDictionary<LongWord, TDixPageBuf>.Create;
  try
    Result.FStream := VDbOpenStreamNoFlock(AFileName, False, True);
  except
    Result.Free;
    raise;
  end;
  try
    Result.ResetStorage;
  except
    Result.Free;
    raise;
  end;
end;

class function TVDbDiskIdx.TryOpen(const AFileName: string; ACmp: TVDbDixCmp;
  AReadOnly: Boolean; out ATree: TVDbDiskIdx; out AReason: string): Boolean;
var
  T: TVDbDiskIdx;
begin
  Result := False;
  ATree := nil;
  AReason := '';
  if not FileExists(AFileName) then
  begin
    AReason := 'dosya yok';
    Exit;
  end;
  T := TVDbDiskIdx.Create;
  T.FFileName := AFileName;
  T.FCmp := ACmp;
  T.FReadOnly := AReadOnly;
  T.FCommitOnClose := True;
  T.FSyncOnCommit := True;
  T.FAutoCommit := 4096;
  T.FMap := TDictionary<LongWord, Integer>.Create;
  T.FCache := TDictionary<LongWord, TDixPageBuf>.Create;
  try
    T.FStream := VDbOpenStreamNoFlock(AFileName, AReadOnly, False);
    if T.FStream.Size < Int64(DIX_META_PAGES) * DIX_PAGE_SIZE then
      raise EDixError.Create('dosya cok kisa');
    T.LoadMeta;
    T.MarkReachable;
  except
    on E: Exception do
    begin
      AReason := E.ClassName + ': ' + E.Message;
      T.Free;
      Exit;
    end;
  end;
  ATree := T;
  Result := True;
end;

class function TVDbDiskIdx.TryOpenExpect(const AFileName: string;
  ACmp: TVDbDixCmp; AReadOnly: Boolean; AExpectSig, AExpectStamp: Int64;
  out ATree: TVDbDiskIdx; out AReason: string): Boolean;
var
  T: TVDbDiskIdx;
begin
  Result := False;
  ATree := nil;
  AReason := '';
  if not FileExists(AFileName) then
  begin
    AReason := 'dosya yok';
    Exit;
  end;
  T := TVDbDiskIdx.Create;
  T.FFileName := AFileName;
  T.FCmp := ACmp;
  T.FReadOnly := AReadOnly;
  T.FCommitOnClose := True;
  T.FSyncOnCommit := True;
  T.FAutoCommit := 4096;
  T.FMap := TDictionary<LongWord, Integer>.Create;
  T.FCache := TDictionary<LongWord, TDixPageBuf>.Create;
  try
    T.FStream := VDbOpenStreamNoFlock(AFileName, AReadOnly, False);
    if T.FStream.Size < Int64(DIX_META_PAGES) * DIX_PAGE_SIZE then
      raise EDixError.Create('dosya cok kisa');
    T.LoadMeta;
    { DixStampOk esdegeri: damga + durable bayragi; 0 damga yalniz bos agac. }
    if (T.FSig <> AExpectSig) or (not T.FOnDiskDurable) or
       (T.FStamp <> AExpectStamp) or
       ((AExpectStamp = 0) and (T.FNKeys <> 0)) then
    begin
      AReason := 'damga uyusmuyor';
      T.Free;
      Exit;
    end;
    T.MarkReachable;
  except
    on E: Exception do
    begin
      AReason := E.ClassName + ': ' + E.Message;
      T.Free;
      Exit;
    end;
  end;
  ATree := T;
  Result := True;
end;

function TVDbDiskIdx.FileIdentity(out AId: QWord): Boolean;
begin
  Result := VDbStreamIdentity(FStream, AId);
  if not Result then AId := 0;
end;

destructor TVDbDiskIdx.Destroy;
begin
  try
    if (not FReadOnly) and FCommitOnClose and FModified then
    try
      Commit;
    except
      { Kapatmada hata yutulur: indeks turetmedir, acilista Stamp uyusmazligi
        ile yeniden kurulur. Sessiz yanlis sonuc uretilmez. }
    end;
  finally
    FreeAndNil(FMap);
    FreeAndNil(FCache);
    FreeAndNil(FStream);
    inherited;
  end;
end;

procedure TVDbDiskIdx.ResetStorage;
begin
  FSeq := 0;
  FRoot := 0;
  FPageCount := DIX_META_PAGES;
  FHeight := 0;
  FNKeys := 0;
  FStamp := 0;
  FSig := 0;
  FPages := nil;
  FPageNo := nil;
  FPageBufN := 0;
  FPageBufCap := 0;
  FMap.Clear;
  FCache.Clear;
  FCacheQ := nil;
  FCacheN := 0;
  InvalidatePrefetch;
  FFree := nil;
  FFreeCount := 0;
  FFreeCap := 0;
  FPending := nil;
  FPendingCount := 0;
  FPendingCap := 0;
  FModified := False;
  FTxnOps := 0;
  FPagesRead := 0;
  FOnDiskDurable := False;
  if FStream.Size > 0 then
    FStream.Size := 0;
end;

procedure TVDbDiskIdx.LoadMeta;
var
  i, best: Integer;
  P: TDixPageBuf;
  M: PDixMetaRec;
  bestSeq: Int64;
  filePages: Int64;
begin
  best := -1;
  bestSeq := 0;
  for i := 0 to DIX_META_PAGES - 1 do
  begin
    FStream.Position := Int64(i) * DIX_PAGE_SIZE;
    if FStream.Read(P, DIX_PAGE_SIZE) <> DIX_PAGE_SIZE then
      Continue;
    if Hd(P)^.Kind <> DIX_META then
      Continue;
    if not CrcOk(P) then
      Continue;
    M := PDixMetaRec(@P[DIX_HDR_SIZE]);
    if (M^.Magic <> DIX_MAGIC) or (M^.Ver <> DIX_VER) or
       (M^.PageSize <> DIX_PAGE_SIZE) then
      Continue;
    if (M^.PageCount < DIX_FIRST_DATA) or (M^.Root >= M^.PageCount) then
      Continue;
    if (M^.Height < 1) or (M^.Height > 64) then
      Continue;
    if (best < 0) or (M^.Seq > bestSeq) then
    begin
      best := i;
      bestSeq := M^.Seq;
      FSeq := M^.Seq;
      FRoot := M^.Root;
      FPageCount := M^.PageCount;
      FHeight := M^.Height;
      FNKeys := M^.NKeys;
      FStamp := M^.Stamp;
      FSig := M^.Sig;
      FOnDiskDurable := (M^.Reserved[0] = 1);
    end;
  end;
  if best < 0 then
    raise EDixError.Create('meta sayfalarinin ikisi de gecersiz');
  { Commit'ten once ayrilmis golge sayfalar dosyada kalabilir; page count'a
    katarak geri kazaniriz (MarkReachable bunlari serbest listeye atar). }
  filePages := FStream.Size div DIX_PAGE_SIZE;
  if filePages > FPageCount then
    FPageCount := LongWord(filePages);
end;

procedure TVDbDiskIdx.MarkReachable;
var
  mark: array of Byte;
  stack: array of LongWord;
  sp, i, k: Integer;
  P: TDixPageBuf;
  S: TDixSepArray;
  lvl: Integer;
begin
  SetLength(mark, FPageCount);
  for i := 0 to High(mark) do
    mark[i] := 0;
  if (FRoot < DIX_FIRST_DATA) or (FRoot >= FPageCount) then
    raise EDixError.Create('kok sayfa numarasi gecersiz');
  SetLength(stack, 64);
  stack[0] := FRoot;
  sp := 1;
  while sp > 0 do
  begin
    Dec(sp);
    i := stack[sp];
    if (i < DIX_FIRST_DATA) or (i >= FPageCount) then
      raise EDixError.CreateFmt('agac sayfa numarasi gecersiz: %d', [i]);
    if mark[i] <> 0 then
      Continue;
    mark[i] := 1;
    FStream.Position := Int64(i) * DIX_PAGE_SIZE;
    if FStream.Read(P, DIX_PAGE_SIZE) <> DIX_PAGE_SIZE then
      raise EDixError.CreateFmt('agac sayfasi %d dosyada yok', [i]);
    if Hd(P)^.PageNo <> i then
      raise EDixError.CreateFmt('agac sayfasi %d kimlik uyusmuyor', [i]);
    if not CrcOk(P) then
      raise EDixError.CreateFmt('agac sayfasi %d CRC bozuk', [i]);
    if Hd(P)^.Kind = DIX_INTERNAL then
    begin
      DecodeInt(P, S, lvl);
      if Length(S) = 0 then
        raise EDixError.CreateFmt('ic sayfa %d bos', [i]);
      if sp + Length(S) + 8 > Length(stack) then
        SetLength(stack, sp + Length(S) + 16);
      for k := 0 to High(S) do
      begin
        stack[sp] := S[k].Child;
        Inc(sp);
      end;
    end
    else if Hd(P)^.Kind <> DIX_LEAF then
      raise EDixError.CreateFmt('agac sayfasi %d turu gecersiz', [i]);
  end;
  FFree := nil;
  FFreeCount := 0;
  for i := DIX_FIRST_DATA to FPageCount - 1 do
    if mark[i] = 0 then
      PushFree(LongWord(i));
end;

{ ------------------------------- sayfa erisimi ----------------------------- }

function TVDbDiskIdx.BufIdx(ANo: LongWord): Integer;
begin
  if not FMap.TryGetValue(ANo, Result) then
    Result := -1;
end;

function TVDbDiskIdx.NewPage(AKind, ALevel: Byte): LongWord;
var
  P: TDixPageBuf;
begin
  if FFreeCount > 0 then
  begin
    Dec(FFreeCount);
    Result := FFree[FFreeCount];
  end
  else
  begin
    Result := FPageCount;
    Inc(FPageCount);
  end;
  InitPage(P, AKind, ALevel);
  Hd(P)^.PageNo := Result;
  StoreBuf(Result, P);
  FModified := True;
end;

procedure TVDbDiskIdx.StoreBuf(ANo: LongWord; const P: TDixPageBuf);
var
  idx: Integer;
begin
  if FMap.TryGetValue(ANo, idx) then
  begin
    FPages[idx] := P;
    Exit;
  end;
  idx := FPageBufN;
  if idx >= FPageBufCap then
  begin
    if FPageBufCap = 0 then
      FPageBufCap := 64
    else
      FPageBufCap := FPageBufCap * 2;
    SetLength(FPages, FPageBufCap);
    SetLength(FPageNo, FPageBufCap);
  end;
  FPages[idx] := P;
  FPageNo[idx] := ANo;
  FMap.Add(ANo, idx);
  Inc(FPageBufN);
end;

procedure TVDbDiskIdx.LoadBuf(ANo: LongWord; out P: TDixPageBuf);
var
  idx: Integer;
begin
  idx := BufIdx(ANo);
  if idx >= 0 then
    P := FPages[idx]
  else
    ReadPageSlow(ANo, P);
end;

procedure TVDbDiskIdx.InvalidatePrefetch;
var
  i: Integer;
begin
  if FPreValid and (FPreCount > 0) then
  begin
    for i := 0 to High(FPreUsed) do
      if not FPreUsed[i] then
        Inc(FPrefetchWasted);
  end;
  FPreValid := False;
  FPreStart := 0;
  FPreCount := 0;
  FPreUsed := nil;
end;

procedure TVDbDiskIdx.ReadPage(ANo: LongWord; out P: TDixPageBuf);
var
  idx: Integer;
begin
  idx := BufIdx(ANo);
  if idx >= 0 then
  begin
    P := FPages[idx];
    Exit;
  end;
  ReadPageSlow(ANo, P);
end;

procedure TVDbDiskIdx.ReadPageSlow(ANo: LongWord; out P: TDixPageBuf);
var
  maxP, got, avail: Integer;
  fsz: Int64;
begin
  if ANo >= FPageCount then
    raise EDixError.CreateFmt('sayfa numarasi aralik disi: %d', [ANo]);
  fsz := FStream.Size;
  if fsz < Int64(ANo + 1) * DIX_PAGE_SIZE then
    raise EDixError.CreateFmt('dosya kesik, sayfa %d yok', [ANo]);
  if FPreValid and (ANo >= FPreStart) and
     (ANo < FPreStart + LongWord(FPreCount)) then
  begin
    if (ANo - FPreStart) < LongWord(Length(FPreUsed)) then
    begin
      if not FPreUsed[ANo - FPreStart] then
      begin
        FPreUsed[ANo - FPreStart] := True;
        Inc(FPrefetchUsed);
      end;
    end;
    Move(FPreBuf[(ANo - FPreStart) * DIX_PAGE_SIZE], P[0], DIX_PAGE_SIZE);
  end
  else
  begin
    maxP := 64;
    avail := Integer(FPageCount - ANo);
    if avail < maxP then maxP := avail;
    if maxP < 1 then maxP := 1;
    if Int64(ANo + LongWord(maxP)) * DIX_PAGE_SIZE > fsz then
      maxP := Integer(fsz div DIX_PAGE_SIZE - Int64(ANo));
    if maxP < 1 then
      raise EDixError.CreateFmt('dosya kesik, sayfa %d yok', [ANo]);
    InvalidatePrefetch;
    SetLength(FPreBuf, maxP * DIX_PAGE_SIZE);
    FStream.Position := Int64(ANo) * DIX_PAGE_SIZE;
    got := FStream.Read(FPreBuf[0], maxP * DIX_PAGE_SIZE);
    if got < DIX_PAGE_SIZE then
      raise EDixError.CreateFmt('sayfa %d okunamadi', [ANo]);
    FPreStart := ANo;
    FPreCount := got div DIX_PAGE_SIZE;
    FPreValid := True;
    SetLength(FPreUsed, FPreCount);
    if FPreCount > 0 then FPreUsed[0] := True;
    Inc(FPrefetchReads);
    Inc(FPrefetchPages, FPreCount);
    Inc(FPrefetchUsed);
    Move(FPreBuf[0], P[0], DIX_PAGE_SIZE);
  end;
  if Hd(P)^.PageNo <> ANo then
    raise EDixError.CreateFmt('sayfa %d kimlik uyusmuyor', [ANo]);
  if not CrcOk(P) then
    raise EDixError.CreateFmt('sayfa %d CRC bozuk', [ANo]);
  if (Hd(P)^.Kind <> DIX_LEAF) and (Hd(P)^.Kind <> DIX_INTERNAL) then
    raise EDixError.CreateFmt('sayfa %d turu gecersiz', [ANo]);
  Inc(FPagesRead);
end;

procedure TVDbDiskIdx.DropCache;
begin
  FCache.Clear;
  FCacheQ := nil;
  FCacheN := 0;
  InvalidatePrefetch;
  Inc(FInvalidations);
end;

procedure TVDbDiskIdx.ReadPageCached(ANo: LongWord; out P: TDixPageBuf);
var
  idx: Integer;
begin
  if FMap.TryGetValue(ANo, idx) then
  begin
    Inc(FCacheHits);
    P := FPages[idx];
    Exit;
  end;
  if FCache.TryGetValue(ANo, P) then
  begin
    Inc(FCacheHits);
    Exit;
  end;
  Inc(FCacheMisses);
  ReadPage(ANo, P);
  if FCacheN >= DIX_CACHE_PAGES then
  begin
    if Length(FCacheQ) > 0 then
    begin
      FCache.Remove(FCacheQ[0]);
      if Length(FCacheQ) > 1 then
        Move(FCacheQ[1], FCacheQ[0], (Length(FCacheQ) - 1) * SizeOf(LongWord));
      SetLength(FCacheQ, Length(FCacheQ) - 1);
      Dec(FCacheN);
    end;
  end;
  FCache.AddOrSetValue(ANo, P);
  idx := Length(FCacheQ);
  SetLength(FCacheQ, idx + 1);
  FCacheQ[idx] := ANo;
  Inc(FCacheN);
end;

procedure TVDbDiskIdx.PushPending(ANo: LongWord);
begin
  if FPendingCount >= FPendingCap then
  begin
    if FPendingCap = 0 then
      FPendingCap := 64
    else
      FPendingCap := FPendingCap * 2;
    SetLength(FPending, FPendingCap);
  end;
  FPending[FPendingCount] := ANo;
  Inc(FPendingCount);
end;

procedure TVDbDiskIdx.PushFree(ANo: LongWord);
begin
  if FFreeCount >= FFreeCap then
  begin
    if FFreeCap = 0 then
      FFreeCap := 64
    else
      FFreeCap := FFreeCap * 2;
    SetLength(FFree, FFreeCap);
  end;
  FFree[FFreeCount] := ANo;
  Inc(FFreeCount);
end;

procedure TVDbDiskIdx.ReleasePage(ANo: LongWord);
var
  idx: Integer;
begin
  idx := BufIdx(ANo);
  if idx >= 0 then
  begin
    FMap.Remove(ANo);
    FPageNo[idx] := 0;
    PushFree(ANo);
  end
  else
    PushPending(ANo);
end;

function TVDbDiskIdx.MutPage(ANo: LongWord; out AKind, ALevel: Byte): LongWord;
var
  old, P: TDixPageBuf;
begin
  if BufIdx(ANo) >= 0 then
  begin
    ReadPage(ANo, P);
    AKind := Hd(P)^.Kind;
    ALevel := Hd(P)^.Level;
    Exit(ANo);
  end;
  ReadPage(ANo, old);
  AKind := Hd(old)^.Kind;
  ALevel := Hd(old)^.Level;
  Result := NewPage(AKind, ALevel);
  Hd(old)^.PageNo := Result;
  StoreBuf(Result, old);
  PushPending(ANo);
  FModified := True;
end;

function TVDbDiskIdx.StoreCOWPage(ANo: LongWord; var AP: TDixPageBuf): LongWord;
// Cagiran sayfayi zaten okumus ve yeni icerigi AP'ye kodlamistir. MutPage
// gibi eski sayfayi IKINCI kez okuyup CRC dogrulamaz; eski sayfa kirli
// degilse COW ile yeni sayfa acar, kirliyse ayni sayfayi gunceller.
begin
  if BufIdx(ANo) >= 0 then
  begin
    Hd(AP)^.PageNo := ANo;
    StoreBuf(ANo, AP);
    FModified := True;
    Result := ANo;
    Exit;
  end;
  if FFreeCount > 0 then
  begin
    Dec(FFreeCount);
    Result := FFree[FFreeCount];
  end
  else
  begin
    Result := FPageCount;
    Inc(FPageCount);
  end;
  Hd(AP)^.PageNo := Result;
  StoreBuf(Result, AP);
  PushPending(ANo);
  FModified := True;
end;

function TVDbDiskIdx.PeekMetaOnStream(out AStamp, ASig: Int64;
  out AReason: string): Boolean;
var
  i, best: Integer;
  P: TDixPageBuf;
  M: PDixMetaRec;
  bestSeq: Int64;
  oldPos: Int64;
begin
  Result := False;
  AStamp := 0;
  ASig := 0;
  AReason := '';
  {$IFDEF UNIX}
  { SKILL22 W-3: UNIX'te acik dosya UNLINK edilebilir; bu durumda bu
    tanitici SILINMIS eski dosyayi gosterir ve yazim sessizce kaybolur.
    Orada eski (taze acan) kontrol kullanilir: dogru dosya kimligini
    gorur. Windows'ta dosya acikken silinemez (FILE_SHARE_DELETE yok),
    bu yuzden tanitici yerinde kalir. }
  if FFileName <> '' then
    Exit(VDbDixPeekMeta(FFileName, AStamp, ASig, AReason));
  {$ENDIF}
  if FStream = nil then
  begin
    AReason := 'akis yok';
    Exit;
  end;
  InterlockedIncrement(GDixMetaStreamPeeks);
  if FStream.Size < Int64(DIX_META_PAGES) * DIX_PAGE_SIZE then
  begin
    AReason := 'dosya cok kisa';
    Exit;
  end;
  best := -1;
  bestSeq := 0;
  oldPos := FStream.Position;
  try
    try
      for i := 0 to DIX_META_PAGES - 1 do
      begin
        FStream.Position := Int64(i) * DIX_PAGE_SIZE;
        if FStream.Read(P, DIX_PAGE_SIZE) <> DIX_PAGE_SIZE then Continue;
        if Hd(P)^.Kind <> DIX_META then Continue;
        if not CrcOk(P) then Continue;
        M := PDixMetaRec(@P[DIX_HDR_SIZE]);
        if (M^.Magic <> DIX_MAGIC) or (M^.Ver <> DIX_VER) or
           (M^.PageSize <> DIX_PAGE_SIZE) then
          Continue;
        if (M^.PageCount < DIX_FIRST_DATA) or (M^.Root >= M^.PageCount) then
          Continue;
        if (M^.Height < 1) or (M^.Height > 64) then
          Continue;
        if (best < 0) or (M^.Seq > bestSeq) then
        begin
          best := i;
          bestSeq := M^.Seq;
          AStamp := M^.Stamp;
          ASig := M^.Sig;
        end;
      end;
    except
      on E: Exception do
      begin
        AReason := E.ClassName + ': ' + E.Message;
        Exit;
      end;
    end;
  finally
    { Konum geri alinir: okuma yolu bu akisin konumunu korudugunu varsayar. }
    try
      FStream.Position := oldPos;
    except
    end;
  end;
  if best < 0 then
  begin
    AReason := 'gecerli meta yok';
    Exit;
  end;
  Result := True;
end;

procedure TVDbDiskIdx.WriteMeta(ADurable: Boolean);
var
  P: TDixPageBuf;
  M: PDixMetaRec;
  no: LongWord;
begin
  Inc(FSeq);
  no := LongWord(FSeq and 1);
  InitPage(P, DIX_META, 0);
  Hd(P)^.PageNo := no;
  M := PDixMetaRec(@P[DIX_HDR_SIZE]);
  M^.Magic := DIX_MAGIC;
  M^.Ver := DIX_VER;
  M^.PageSize := DIX_PAGE_SIZE;
  M^.Seq := FSeq;
  M^.Root := FRoot;
  M^.PageCount := FPageCount;
  M^.Height := Word(FHeight);
  M^.Pad := 0;
  M^.NKeys := FNKeys;
  M^.Stamp := FStamp;
  M^.Sig := FSig;
  FillChar(M^.Reserved[0], SizeOf(M^.Reserved), 0);
  if ADurable then
    M^.Reserved[0] := 1;
  Hd(P)^.Crc := 0;
  Hd(P)^.Crc := PageCrc(P);
  CrashPoint(DIX_CRASH_PRE_META);
  FStream.Position := Int64(no) * DIX_PAGE_SIZE;
  FStream.WriteBuffer(P, DIX_PAGE_SIZE);
  Inc(FPagesWritten);
  { SKILL30 §1: Meta iki kopyadir (sayfa 0/1) ve Seq artar. ADurable=True
    ise veri sayfalari bu meta yazilmadan ONCE fsync edilmistir; bayrak
    acilista bu agacin guvenilir olup olmadigini belirler. ADurable=False
    (ertelenmis commit) ise eski kopya ya da bu meta'nin kendisi gecersiz
    sayilir; DixStampOk Flushed=False gorup heap'ten yeniden kurar. Meta
    fsync'i Commit'te ADurable=True dalinda yapilir. }
  CrashPoint(DIX_CRASH_POST_META);
end;

procedure DixSortPages(var A: array of LongWord; L, R: Integer);
var
  i, j, gap: Integer;
  t: LongWord;
begin
  gap := (R - L + 1) div 2;
  while gap > 0 do
  begin
    for i := L + gap to R do
    begin
      t := A[i];
      j := i;
      while (j >= L + gap) and (A[j - gap] > t) do
      begin
        A[j] := A[j - gap];
        Dec(j, gap);
      end;
      A[j] := t;
    end;
    gap := gap div 2;
  end;
end;

procedure TVDbDiskIdx.Commit;
var
  i, k, runStart, runLen, cnt, pi: Integer;
  P: TDixPageBuf;
  written, midDone: Boolean;
  nos: array of LongWord;
  buf: array of Byte;
begin
  if FReadOnly then
    Exit;
  InvalidatePrefetch;
  { Cokme matrisi: sayfa yazimi oncesi (hicbir sey yazilmadi). }
  CrashPoint(DIX_CRASH_PRE_PAGE);
  written := False;
  midDone := False;
  SetLength(nos, FPageBufN);
  cnt := 0;
  for i := 0 to FPageBufN - 1 do
    if FPageNo[i] <> 0 then
    begin
      nos[cnt] := FPageNo[i];
      Inc(cnt);
    end;
  if cnt > 0 then
  begin
    SetLength(nos, cnt);
    DixSortPages(nos, 0, cnt - 1);
    SetLength(buf, cnt * DIX_PAGE_SIZE);
    for k := 0 to cnt - 1 do
    begin
      pi := BufIdx(nos[k]);
      P := FPages[pi];
      Hd(P)^.PageNo := nos[k];
      Hd(P)^.Crc := 0;
      Hd(P)^.Crc := PageCrc(P);
      Move(P[0], buf[k * DIX_PAGE_SIZE], DIX_PAGE_SIZE);
    end;
    { Ilk sayfa tek basina yazilir; cokme matrisi eski davranisi korur. }
    FStream.Position := Int64(nos[0]) * DIX_PAGE_SIZE;
    FStream.WriteBuffer(buf[0], DIX_PAGE_SIZE);
    Inc(FPagesWritten);
    written := True;
    CrashPoint(DIX_CRASH_MID_PAGES);
    midDone := True;
    k := 1;
    while k < cnt do
    begin
      runStart := k;
      runLen := 1;
      while (k + runLen < cnt) and (nos[k + runLen] = nos[k + runLen - 1] + 1) do
        Inc(runLen);
      FStream.Position := Int64(nos[runStart]) * DIX_PAGE_SIZE;
      FStream.WriteBuffer(buf[runStart * DIX_PAGE_SIZE], runLen * DIX_PAGE_SIZE);
      Inc(FPagesWritten, runLen);
      Inc(k, runLen);
    end;
  end;
  if written then
    { Sayfalar diske indi, META henuz yazilmadi: eski commit gecerli. }
    CrashPoint(DIX_CRASH_POST_PAGE);
  if FSyncOnCommit then
  begin
    { SKILL30 §1: Tam dayaniklilik (kapanis / kalici flush). Once onceki
      ertelenmis commit'lerin veri sayfalari dahil TUM veri sayfalari
      fsync edilir; sonra meta Durable=1 yazilir ve meta fsync edilir.
      Durable bayragi meta'ya yazilirken veri sayfalari zaten durabildir. }
    if written or (not FOnDiskDurable) or FModified then
    begin
      VDbFlushStream(FStream);
      Inc(FSyncCount);
      InterlockedIncrement(GDixDataFsyncs);
    end;
    WriteMeta(True);
    VDbFlushStream(FStream);
    Inc(FSyncCount);
    InterlockedIncrement(GDixMetaFsyncs);
    FOnDiskDurable := True;
  end
  else
  begin
    { SKILL30 §1: Ertelenmis commit. Veri sayfalari ve meta yazilir; disk
      bariyeri yok, meta Durable=0. Cokme sonrasi agac asla servis edilmez. }
    WriteMeta(False);
    FOnDiskDurable := False;
  end;
  { serbest birakilan sayfalar commit'ten SONRA yeniden kullanilabilir }
  for i := 0 to FPendingCount - 1 do
    PushFree(FPending[i]);
  FPending := nil;
  FPendingCount := 0;
  FPendingCap := 0;
  FMap.Clear;
  FPages := nil;
  FPageNo := nil;
  FPageBufN := 0;
  FPageBufCap := 0;
  DropCache;
  FTxnOps := 0;
  FModified := False;
end;

procedure TVDbDiskIdx.AfterOp;
begin
  Inc(FTxnOps);
  if (FAutoCommit > 0) and (FTxnOps >= FAutoCommit) then
    Commit;
end;

procedure TVDbDiskIdx.CrashPoint(AStage: Integer);
begin
  { Uretimde iki tamsayi karsilastirmasi; kanca atanmadikca hicbir sey olmaz. }
  if (VDbDixCrashStage <> DIX_CRASH_NONE) and (AStage = VDbDixCrashStage) and
     Assigned(VDbDixCrashHook) then
    VDbDixCrashHook();
end;

procedure TVDbDiskIdx.EnsureWritable;
begin
  if FReadOnly then
    raise EDixError.Create('indeks salt-okunur acilmis');
end;

{ ------------------------------- karsilastirma ----------------------------- }

function TVDbDiskIdx.KeyCmp(const A, B: string): Integer;
begin
  { tam anahtar sirasi, deger (pk) katilmadan: yonlendirme icin }
  Result := FCmp.CompareEntries(A, '', B, '');
end;

function TVDbDiskIdx.ChildIdxKey(const S: TDixSepArray; const AKey, AVal: string): Integer;
var
  lo, hi, mid: Integer;
begin
  { Ayirici tam giris tasir; yonlendirme de tam girisle yapilir. Boylece
    ayni anahtarin pk'lari bolunme sinirinda kalsa bile her giris tam olarak
    bir yapraga duser (esitlikte saga gitmek soldaki pk'lari atlamaz). }
  Result := 0;
  if Length(S) < 2 then
    Exit;
  lo := 1;
  hi := High(S);
  while lo <= hi do
  begin
    mid := (lo + hi) shr 1;
    if FCmp.CompareEntries(S[mid].Key, S[mid].Val, AKey, AVal) <= 0 then
    begin
      Result := mid;
      lo := mid + 1;
    end
    else
      hi := mid - 1;
  end;
end;

function TVDbDiskIdx.LeafLowerBoundKey(const E: TVDbDixEntries; const AKey: string): Integer;
var
  lo, hi, mid: Integer;
begin
  lo := 0;
  hi := Length(E);
  while lo < hi do
  begin
    mid := (lo + hi) shr 1;
    if KeyCmp(E[mid].Key, AKey) < 0 then
      lo := mid + 1
    else
      hi := mid;
  end;
  Result := lo;
end;

function TVDbDiskIdx.AppendEntry(var A: TVDbDixEntries; N: Integer;
  const E: TVDbDixEntry): Integer;
begin
  if N >= Length(A) then
  begin
    if Length(A) = 0 then
      SetLength(A, 64)
    else
      SetLength(A, Length(A) * 2);
  end;
  A[N] := E;
  Result := N + 1;
end;

{ ------------------------------- kodlama ---------------------------------- }

procedure TVDbDiskIdx.DecodeLeaf(const P: TDixPageBuf; out E: TVDbDixEntries);
var
  i, n: Integer;
begin
  n := Hd(P)^.NKeys;
  SetLength(E, n);
  for i := 0 to n - 1 do
    ReadLeafCell(P, Slt(P, i)^.Off, E[i]);
end;

procedure TVDbDiskIdx.DecodeInt(const P: TDixPageBuf; out S: TDixSepArray;
  out ALevel: Integer);
var
  i, n: Integer;
  ext: Boolean;
begin
  n := Hd(P)^.NKeys;
  SetLength(S, n);
  ext := Hd(P)^.Tail[11] = DIX_PF_CHILDBOUNDS;
  for i := 0 to n - 1 do
    ReadIntCell(P, Slt(P, i)^.Off, S[i].Key, S[i].Val, S[i].Child,
      S[i].MinPk, S[i].MaxPk, S[i].BoundsValid, ext);
  ALevel := Hd(P)^.Level;
end;

function TVDbDiskIdx.LeafSize(const E: TVDbDixEntries; ACount: Integer): Integer;
var
  i: Integer;
begin
  Result := DIX_HDR_SIZE + ACount * 4;
  for i := 0 to ACount - 1 do
    Inc(Result, DixCellSize(E[i].Key, E[i].Val, E[i].Cov));
end;

function TVDbDiskIdx.IntSize(const S: TDixSepArray; ACount: Integer): Integer;
var
  i: Integer;
begin
  Result := DIX_HDR_SIZE + ACount * 4;
  for i := 0 to ACount - 1 do
    Inc(Result, 25 + Length(S[i].Key) + Length(S[i].Val));
end;

procedure TVDbDiskIdx.EncodeLeaf(var P: TDixPageBuf; ALevel: Integer;
  const E: TVDbDixEntries; ACount: Integer);
var
  i, n, dataEnd, clen: Integer;
begin
  if LeafSize(E, ACount) > DIX_PAGE_SIZE then
    raise EDixError.Create('yaprak sayfa sigmiyor');
  InitPage(P, DIX_LEAF, ALevel);
  n := ACount;
  Hd(P)^.NKeys := Word(n);
  dataEnd := DIX_PAGE_SIZE;
  for i := n - 1 downto 0 do
  begin
    clen := DixCellSize(E[i].Key, E[i].Val, E[i].Cov);
    Dec(dataEnd, clen);
    WriteLeafCell(P, dataEnd, E[i].Key, E[i].Val, E[i].Cov);
    Slt(P, i)^.Off := Word(dataEnd);
    Slt(P, i)^.Len := Word(clen);
  end;
end;

procedure TVDbDiskIdx.EncodeLeafRange(var P: TDixPageBuf; ALevel: Integer;
  const E: TVDbDixEntries; AStart, ACount: Integer);
var
  i, n, dataEnd, clen: Integer;
begin
  InitPage(P, DIX_LEAF, ALevel);
  n := ACount;
  Hd(P)^.NKeys := Word(n);
  dataEnd := DIX_PAGE_SIZE;
  for i := n - 1 downto 0 do
  begin
    clen := DixCellSize(E[AStart + i].Key, E[AStart + i].Val, E[AStart + i].Cov);
    Dec(dataEnd, clen);
    WriteLeafCell(P, dataEnd, E[AStart + i].Key, E[AStart + i].Val, E[AStart + i].Cov);
    Slt(P, i)^.Off := Word(dataEnd);
    Slt(P, i)^.Len := Word(clen);
  end;
end;

procedure TVDbDiskIdx.EncodeInt(var P: TDixPageBuf; ALevel: Integer;
  const S: TDixSepArray; ACount: Integer);
var
  i, n, dataEnd, clen: Integer;
begin
  if IntSize(S, ACount) > DIX_PAGE_SIZE then
    raise EDixError.Create('ic sayfa sigmiyor');
  InitPage(P, DIX_INTERNAL, ALevel);
  Hd(P)^.Tail[11] := DIX_PF_CHILDBOUNDS;
  n := ACount;
  Hd(P)^.NKeys := Word(n);
  dataEnd := DIX_PAGE_SIZE;
  for i := n - 1 downto 0 do
  begin
    clen := 25 + Length(S[i].Key) + Length(S[i].Val);
    Dec(dataEnd, clen);
    WriteIntCell(P, dataEnd, S[i].Key, S[i].Val, S[i].Child,
      S[i].MinPk, S[i].MaxPk, S[i].BoundsValid);
    Slt(P, i)^.Off := Word(dataEnd);
    Slt(P, i)^.Len := Word(clen);
  end;
end;

procedure ApplyInsertPkBounds(var P: TDixPageBuf;
  AOldValid: Boolean; AOldMin, AOldMax: Int64;
  AHasNew, ANewValid: Boolean; ANewPk: Int64);
var
  v: Boolean;
  mn, mx: Int64;
begin
  if not AOldValid then
  begin
    SetPagePkBounds(P, False, 0, 0);
    Exit;
  end;
  v := True;
  mn := AOldMin;
  mx := AOldMax;
  if AHasNew then
    if ANewValid then
    begin
      if ANewPk < mn then mn := ANewPk;
      if ANewPk > mx then mx := ANewPk;
    end
    else
      v := False;
  SetPagePkBounds(P, v, mn, mx);
end;

procedure TVDbDiskIdx.SetLeaf(ANo: LongWord; ALevel: Integer;
  const E: TVDbDixEntries);
var
  P: TDixPageBuf;
  v: Boolean;
  mn, mx: Int64;
begin
  LoadBuf(ANo, P);
  EncodeLeaf(P, ALevel, E, Length(E));
  ComputeLeafPkBounds(P, v, mn, mx);
  SetPagePkBounds(P, v, mn, mx);
  StoreBuf(ANo, P);
end;

procedure TVDbDiskIdx.SetInt(ANo: LongWord; ALevel: Integer;
  const S: TDixSepArray);
var
  P: TDixPageBuf;
begin
  LoadBuf(ANo, P);
  EncodeInt(P, ALevel, S, Length(S));
  StoreBuf(ANo, P);
end;

{ ------------------------------- imlec ------------------------------------ }

procedure TVDbDiskIdx.DescendLeftmost(ANo: LongWord; var C: TDixCursor);
var
  P: TDixPageBuf;
  S: TDixSepArray;
  lvl: Integer;
begin
  while True do
  begin
    ReadPageCached(ANo, P);
    if Hd(P)^.Kind = DIX_LEAF then
    begin
      DecodeLeaf(P, C.Leaf);
      C.Pos := 0;
      C.Valid := Length(C.Leaf) > 0;
      Exit;
    end;
    if C.Depth > 62 then
      raise EDixError.Create('agac derinligi asiri');
    DecodeInt(P, S, lvl);
    if Length(S) = 0 then
    begin
      C.Valid := False;
      Exit;
    end;
    C.PathNo[C.Depth] := ANo;
    C.PathIdx[C.Depth] := 0;
    Inc(C.Depth);
    ANo := S[0].Child;
  end;
end;

function TVDbDiskIdx.CursorFirst(out C: TDixCursor): Boolean;
begin
  C.Depth := 0;
  C.Valid := False;
  C.Leaf := nil;
  C.Pos := 0;
  if FRoot = 0 then
    Exit(False);
  DescendLeftmost(FRoot, C);
  Result := C.Valid;
end;

function TVDbDiskIdx.CursorSeekKey(out C: TDixCursor; const ABound: string;
  AInclusive: Boolean): Boolean;
var
  ANo: LongWord;
  P: TDixPageBuf;
  S: TDixSepArray;
  lvl, idx: Integer;
begin
  C.Depth := 0;
  C.Valid := False;
  C.Leaf := nil;
  C.Pos := 0;
  if FRoot = 0 then
    Exit(False);
  ANo := FRoot;
  while True do
  begin
    ReadPageCached(ANo, P);
    if Hd(P)^.Kind = DIX_LEAF then
      Break;
    if C.Depth > 62 then
      raise EDixError.Create('agac derinligi asiri');
    DecodeInt(P, S, lvl);
    { Sinir yalniz anahtar tasir; pk yerine '' verilir. FullCompare'da
      '' o anahtarin en kucuk pk'sidir, yani arama o anahtarin ILK
      gorundugu yapraga iner. }
    idx := ChildIdxKey(S, ABound, '');
    C.PathNo[C.Depth] := ANo;
    C.PathIdx[C.Depth] := idx;
    Inc(C.Depth);
    ANo := S[idx].Child;
  end;
  DecodeLeaf(P, C.Leaf);
  C.Pos := LeafLowerBoundKey(C.Leaf, ABound);
  { SKILL30 §10 duzeltme: ayni anahtarin tum girisleri bir yaprak sinirini
    asabilir. ChildIdxKey tam giris (anahtar, pk) ile karsilastirdigindan
    ABound/'' ile iniş, aranan anahtarin ILK girisinin bir sonraki yaprakta
    kaldigi durumda bu yapragin sonuna (Pos = Length) duser. Eskiden burada
    C.Valid := False donuluyor ve CursorNext hic cagrilmadigi icin aralik
    sorgusu 0 sonuc veriyordu. Yaprak sonundan sonraki yapraga gecilir;
    dislayici sinirda (AInclusive=False) esit anahtarlar yapraklar arasinda
    da atlanir. }
  C.Valid := True;
  if C.Pos >= Length(C.Leaf) then
  begin
    if not CursorNext(C) then
      C.Valid := False;
  end;
  if not AInclusive then
    while C.Valid and
          (FCmp.CompareKeyBound(C.Leaf[C.Pos].Key, ABound) = 0) do
      if not CursorNext(C) then
        C.Valid := False;
  Result := C.Valid;
end;

function TVDbDiskIdx.CursorNext(var C: TDixCursor): Boolean;
var
  d, idx, lvl: Integer;
  P: TDixPageBuf;
  S: TDixSepArray;
begin
  if not C.Valid then
    Exit(False);
  if C.Pos + 1 < Length(C.Leaf) then
  begin
    Inc(C.Pos);
    Exit(True);
  end;
  d := C.Depth - 1;
  while d >= 0 do
  begin
    idx := C.PathIdx[d] + 1;
    ReadPageCached(C.PathNo[d], P);
    DecodeInt(P, S, lvl);
    if idx < Length(S) then
    begin
      C.PathIdx[d] := idx;
      C.Depth := d + 1;
      DescendLeftmost(S[idx].Child, C);
      Exit(C.Valid);
    end;
    Dec(d);
    C.Depth := d + 1;
  end;
  C.Valid := False;
  Result := False;
end;

function TVDbDiskIdx.CursorSeekGT(out C: TDixCursor; const AKey, AVal: string): Boolean;
begin
  Result := CursorSeekKey(C, AKey, True);
  while Result and (FCmp.CompareKeyBound(C.Leaf[C.Pos].Key, AKey) = 0) and
        (FCmp.CompareEntries(C.Leaf[C.Pos].Key, C.Leaf[C.Pos].Val, AKey, AVal) <= 0) do
    Result := CursorNext(C);
end;

{ ------------------------------- toplu yukleme ---------------------------- }

procedure TVDbDiskIdx.BuildSorted(const AEntries: TVDbDixEntries; AStamp, ASig: Int64);
type
  TChildRef = record
    No: LongWord;
    FirstKey: string;
    FirstVal: string;
    MinPk, MaxPk: Int64;
    ValidPk: Boolean;
  end;
  TChildRefs = array of TChildRef;
var
  cur, nxt: TChildRefs;
  i, n, lvl, j, cnt, pageStart: Integer;
  S: TDixSepArray;
  P: TDixPageBuf;
  firstKey, firstVal: string;
  cellLen, total: Integer;
  midDone: Boolean;
  sCap, sN, curN, curCap, nxtN, nxtCap: Integer;
  bv: Boolean;
  bmn, bmx, pkv: Int64;

  function PutPage(var AP: TDixPageBuf): LongWord;
  begin
    Result := FPageCount;
    Inc(FPageCount);
    Hd(AP)^.PageNo := Result;
    Hd(AP)^.Crc := 0;
    Hd(AP)^.Crc := PageCrc(AP);
    FStream.Position := Int64(Result) * DIX_PAGE_SIZE;
    FStream.WriteBuffer(AP, DIX_PAGE_SIZE);
    Inc(FPagesWritten);
    { SKILL22 P4: toplu yeniden insa da AYNI cokme matrisine tabidir.
      Artimsal yolun `Commit` icindeki MID_PAGES noktasinin esdegeri:
      ilk sayfa indi, kalanlar inmedi, META yazilmadi. }
    if not midDone then
    begin
      midDone := True;
      CrashPoint(DIX_CRASH_MID_PAGES);
    end;
  end;

begin
  EnsureWritable;
  InvalidatePrefetch;
  ResetStorage;
  midDone := False;
  FStamp := AStamp;
  FSig := ASig;
  FNKeys := Length(AEntries);

  { SKILL22 P4: `Commit` icindeki PRE_PAGE ile AYNI nokta — hicbir sayfa
    yazilmadan once. Toplu yol da cokme matrisinde ayni sekilde gorunur. }
  CrashPoint(DIX_CRASH_PRE_PAGE);

  if Length(AEntries) = 0 then
  begin
    InitPage(P, DIX_LEAF, 1);
    FRoot := PutPage(P);
    FHeight := 1;
    { `Commit` ile ayni: sayfalar indi, META henuz yazilmadi. }
    CrashPoint(DIX_CRASH_POST_PAGE);
    if FSyncOnCommit then
    begin
      VDbFlushStream(FStream);
      Inc(FSyncCount);
      InterlockedIncrement(GDixDataFsyncs);
      WriteMeta(True);
      VDbFlushStream(FStream);
      Inc(FSyncCount);
      InterlockedIncrement(GDixMetaFsyncs);
      FOnDiskDurable := True;
    end
    else
    begin
      WriteMeta(False);
      FOnDiskDurable := False;
    end;
    Exit;
  end;

  { 1. seviye: yapraklar }
  cur := nil;
  curN := 0;
  curCap := 0;
  i := 0;
  n := Length(AEntries);
  while i < n do
  begin
    pageStart := i;
    cnt := 0;
    total := DIX_HDR_SIZE;
    while i < n do
    begin
      cellLen := DixCellSize(AEntries[i].Key, AEntries[i].Val, AEntries[i].Cov);
      if cellLen > DIX_MAX_CELL then
        raise EDixCellTooLarge.CreateFmt('indeks hucresi cok buyuk (%d bayt)', [cellLen]);
      if total + 4 + cellLen > DIX_PAGE_SIZE then
      begin
        if cnt = 0 then
          raise EDixCellTooLarge.CreateFmt('indeks hucresi sayfaya sigmiyor (%d bayt)', [cellLen]);
        Break;
      end;
      Inc(cnt);
      Inc(total, 4 + cellLen);
      Inc(i);
    end;
    firstKey := AEntries[pageStart].Key;
    firstVal := AEntries[pageStart].Val;
    EncodeLeafRange(P, 1, AEntries, pageStart, cnt);
    bv := False;
    bmn := 0;
    bmx := 0;
    for j := pageStart to pageStart + cnt - 1 do
      if ParseCanonI64Str(AEntries[j].Val, pkv) then
      begin
        if (not bv) or (pkv < bmn) then bmn := pkv;
        if (not bv) or (pkv > bmx) then bmx := pkv;
        bv := True;
      end
      else
      begin
        bv := False;
        Break;
      end;
    SetPagePkBounds(P, bv, bmn, bmx);
    if curN >= curCap then
    begin
      if curCap = 0 then curCap := 64 else curCap := curCap * 2;
      SetLength(cur, curCap);
    end;
    cur[curN].No := PutPage(P);
    cur[curN].FirstKey := firstKey;
    cur[curN].FirstVal := firstVal;
    cur[curN].MinPk := bmn;
    cur[curN].MaxPk := bmx;
    cur[curN].ValidPk := bv;
    Inc(curN);
  end;

  { ust seviyeler }
  lvl := 1;
  sCap := 0;
  while curN > 1 do
  begin
    Inc(lvl);
    nxt := nil;
    nxtN := 0;
    nxtCap := 0;
    i := 0;
    while i < curN do
    begin
      pageStart := i;
      if sCap = 0 then
      begin
        sCap := 16;
        SetLength(S, sCap);
      end;
      sN := 1;
      S[0].Key := '';
      S[0].Val := '';
      S[0].Child := cur[i].No;
      S[0].MinPk := cur[i].MinPk;
      S[0].MaxPk := cur[i].MaxPk;
      S[0].BoundsValid := cur[i].ValidPk;
      firstKey := cur[i].FirstKey;
      firstVal := cur[i].FirstVal;
      Inc(i);
      total := DIX_HDR_SIZE + 4 + 25;
      while i < curN do
      begin
        cellLen := 25 + Length(cur[i].FirstKey) + Length(cur[i].FirstVal);
        if total + 4 + cellLen > DIX_PAGE_SIZE then
          Break;
        if sN >= sCap then
        begin
          sCap := sCap * 2;
          SetLength(S, sCap);
        end;
        S[sN].Key := cur[i].FirstKey;
        S[sN].Val := cur[i].FirstVal;
        S[sN].Child := cur[i].No;
        S[sN].MinPk := cur[i].MinPk;
        S[sN].MaxPk := cur[i].MaxPk;
        S[sN].BoundsValid := cur[i].ValidPk;
        Inc(total, 4 + cellLen);
        Inc(sN);
        Inc(i);
      end;
      EncodeInt(P, lvl, S, sN);
      bv := True;
      bmn := 0;
      bmx := 0;
      for j := pageStart to i - 1 do
      begin
        if not cur[j].ValidPk then
        begin
          bv := False;
          Break;
        end;
        if (j = pageStart) or (cur[j].MinPk < bmn) then bmn := cur[j].MinPk;
        if (j = pageStart) or (cur[j].MaxPk > bmx) then bmx := cur[j].MaxPk;
      end;
      SetPagePkBounds(P, bv, bmn, bmx);
      if nxtN >= nxtCap then
      begin
        if nxtCap = 0 then nxtCap := 16 else nxtCap := nxtCap * 2;
        SetLength(nxt, nxtCap);
      end;
      nxt[nxtN].No := PutPage(P);
      nxt[nxtN].FirstKey := firstKey;
      nxt[nxtN].FirstVal := firstVal;
      nxt[nxtN].MinPk := bmn;
      nxt[nxtN].MaxPk := bmx;
      nxt[nxtN].ValidPk := bv;
      Inc(nxtN);
    end;
    cur := nxt;
    curN := nxtN;
    curCap := nxtCap;
    nxt := nil;
    nxtN := 0;
    nxtCap := 0;
  end;

  FRoot := cur[0].No;
  FHeight := lvl;
  { SKILL22 P4: `Commit` ile ayni — tum sayfalar indi, META yazilmadi. }
  CrashPoint(DIX_CRASH_POST_PAGE);
  if FSyncOnCommit then
  begin
    VDbFlushStream(FStream);
    Inc(FSyncCount);
    InterlockedIncrement(GDixDataFsyncs);
    WriteMeta(True);
    VDbFlushStream(FStream);
    Inc(FSyncCount);
    InterlockedIncrement(GDixMetaFsyncs);
    FOnDiskDurable := True;
  end
  else
  begin
    { SKILL30 §1: ertelenmis toplu yeniden insa; veri sayfalari yazildi
      ama fsync/meta Durable=0. Kapanista FlushDurableDiskIdx tamamlar. }
    WriteMeta(False);
    FOnDiskDurable := False;
  end;
  DropCache;
end;

{ ------------------------------- yazma ------------------------------------ }

function TVDbDiskIdx.Insert(const AKey, AVal, ACov: string): Boolean;
var
  E: TVDbDixEntries;
  S, SL, SR: TDixSepArray;
  P: TDixPageBuf;
  pathNo: array[0..63] of LongWord;
  pathIdx: array[0..63] of Integer;
  depth, i, n, pos, mid, lvl, k: Integer;
  kindB, lvlB: Byte;
  curNo, newNo, leftNo, rightNo: LongWord;
  splitPending: Boolean;
  minChanged, updated: Boolean;
  carryKey, newMinKey, newMinVal, carryVal: string;
  carryChild: LongWord;
  cmp: Integer;
  P2: TDixPageBuf;
  rootV, oldV, newV, bv, hadSplit: Boolean;
  rootMn, rootMx, oldMn, oldMx, newPk, bmn, bmx: Int64;
begin
  EnsureWritable;
  Result := False;
  if (Length(AKey) > DIX_MAX_KEY) or (Length(AVal) > DIX_MAX_KEY) or
     (DixCellSize(AKey, AVal, ACov) > DIX_MAX_CELL) then
    raise EDixCellTooLarge.Create('indeks anahtari/degeri cok buyuk');

  if FRoot = 0 then
  begin
    SetLength(E, 1);
    E[0].Key := AKey;
    E[0].Val := AVal;
    E[0].Cov := ACov;
    leftNo := NewPage(DIX_LEAF, 1);
    SetLeaf(leftNo, 1, E);
    FRoot := leftNo;
    FHeight := 1;
    FNKeys := 1;
    FModified := True;
    AfterOp;
    Exit(True);
  end;

  LoadBuf(FRoot, P);
  rootV := GetPagePkBounds(P, rootMn, rootMx);
  newV := ParseCanonI64Str(AVal, newPk);

  { kokten yapraga in }
  depth := 0;
  curNo := FRoot;
  while True do
  begin
    LoadBuf(curNo, P);
    if Hd(P)^.Kind = DIX_LEAF then
      Break;
    if depth > 62 then
      raise EDixError.Create('agac derinligi asiri');
    DecodeInt(P, S, lvl);
    i := ChildIdxKey(S, AKey, AVal);
    pathNo[depth] := curNo;
    pathIdx[depth] := i;
    Inc(depth);
    curNo := S[i].Child;
  end;

  DecodeLeaf(P, E);
  n := Length(E);
  pos := 0;
  while pos < n do
  begin
    cmp := FCmp.CompareEntries(E[pos].Key, E[pos].Val, AKey, AVal);
    if cmp >= 0 then
      Break;
    Inc(pos);
  end;

  splitPending := False;
  minChanged := False;
  updated := False;
  carryKey := '';
  carryVal := '';
  carryChild := 0;

  if (pos < n) and (FCmp.CompareEntries(E[pos].Key, E[pos].Val, AKey, AVal) = 0) then
  begin
    { ayni (anahtar, pk): yalniz kapsama guncellenir }
    if E[pos].Cov = ACov then
      Exit(False);
    E[pos].Cov := ACov;
    updated := True;
    leftNo := MutPage(curNo, kindB, lvlB);
    SetLeaf(leftNo, lvlB, E);
    curNo := leftNo;
  end
  else
  begin
    SetLength(E, n + 1);
    k := n;
    while k > pos do
    begin
      E[k] := E[k - 1];
      Dec(k);
    end;
    E[pos].Key := AKey;
    E[pos].Val := AVal;
    E[pos].Cov := ACov;
    Inc(n);
    if pos = 0 then
    begin
      minChanged := True;
      newMinKey := AKey;
      newMinVal := AVal;
    end;
    if LeafSize(E, Length(E)) <= DIX_PAGE_SIZE then
    begin
      leftNo := MutPage(curNo, kindB, lvlB);
      SetLeaf(leftNo, lvlB, E);
      curNo := leftNo;
    end
    else
    begin
      mid := n div 2;
      leftNo := MutPage(curNo, kindB, lvlB);
      SetLeaf(leftNo, lvlB, Copy(E, 0, mid));
      rightNo := NewPage(DIX_LEAF, lvlB);
      SetLeaf(rightNo, lvlB, Copy(E, mid, n - mid));
      carryKey := E[mid].Key;
      carryVal := E[mid].Val;
      carryChild := rightNo;
      splitPending := True;
      curNo := leftNo;
    end;
    Inc(FNKeys);
  end;
  FModified := True;

  { yukari cik: cocuk numaralari ve ayiricilar guncellenir }
  i := depth - 1;
  while i >= 0 do
  begin
    LoadBuf(pathNo[i], P);
    oldV := GetPagePkBounds(P, oldMn, oldMx);
    if oldV then
    begin
      bv := True;
      bmn := oldMn;
      bmx := oldMx;
      if not updated then
        if newV then
        begin
          if newPk < bmn then bmn := newPk;
          if newPk > bmx then bmx := newPk;
        end
        else
          bv := False;
    end
    else
    begin
      bv := False;
      bmn := 0;
      bmx := 0;
    end;
    DecodeInt(P, S, lvl);
    hadSplit := splitPending;
    S[pathIdx[i]].Child := curNo;
    S[pathIdx[i]].MinPk := bmn;
    S[pathIdx[i]].MaxPk := bmx;
    S[pathIdx[i]].BoundsValid := bv;
    if minChanged then
    begin
      { alt agacin en kucuk anahtari degisti: ayiriciyi tazele }
      if pathIdx[i] > 0 then
      begin
        S[pathIdx[i]].Key := newMinKey;
        S[pathIdx[i]].Val := newMinVal;
        minChanged := False;
      end;
    end;
    if splitPending then
    begin
      n := Length(S);
      SetLength(S, n + 1);
      k := n;
      while k > pathIdx[i] + 1 do
      begin
        S[k] := S[k - 1];
        Dec(k);
      end;
      S[pathIdx[i] + 1].Key := carryKey;
      S[pathIdx[i] + 1].Val := carryVal;
      S[pathIdx[i] + 1].Child := carryChild;
      S[pathIdx[i] + 1].MinPk := bmn;
      S[pathIdx[i] + 1].MaxPk := bmx;
      S[pathIdx[i] + 1].BoundsValid := bv;
      splitPending := False;
    end;
    if IntSize(S, Length(S)) <= DIX_PAGE_SIZE then
    begin
      newNo := MutPage(pathNo[i], kindB, lvlB);
      SetInt(newNo, lvlB, S);
      LoadBuf(newNo, P2);
      ApplyInsertPkBounds(P2, oldV, oldMn, oldMx, not updated, newV, newPk);
      StoreBuf(newNo, P2);
      curNo := newNo;
    end
    else
    begin
      n := Length(S);
      mid := n div 2;
      carryKey := S[mid].Key;
      carryVal := S[mid].Val;
      SL := Copy(S, 0, mid);
      SR := Copy(S, mid, n - mid);
      newNo := MutPage(pathNo[i], kindB, lvlB);
      SetInt(newNo, lvlB, SL);
      LoadBuf(newNo, P2);
      ApplyInsertPkBounds(P2, oldV, oldMn, oldMx, not updated, newV, newPk);
      StoreBuf(newNo, P2);
      rightNo := NewPage(DIX_INTERNAL, lvl);
      SetInt(rightNo, lvlB, SR);
      LoadBuf(rightNo, P2);
      ApplyInsertPkBounds(P2, oldV, oldMn, oldMx, not updated, newV, newPk);
      StoreBuf(rightNo, P2);
      carryChild := rightNo;
      curNo := newNo;
      splitPending := True;
    end;
    Dec(i);
  end;

  if splitPending then
  begin
    SetLength(S, 2);
    if rootV then
    begin
      bv := True;
      bmn := rootMn;
      bmx := rootMx;
      if not updated then
        if newV then
        begin
          if newPk < bmn then bmn := newPk;
          if newPk > bmx then bmx := newPk;
        end
        else
          bv := False;
    end
    else
    begin
      bv := False;
      bmn := 0;
      bmx := 0;
    end;
    S[0].Key := '';
    S[0].Val := '';
    S[0].Child := curNo;
    S[0].MinPk := bmn;
    S[0].MaxPk := bmx;
    S[0].BoundsValid := bv;
    S[1].Key := carryKey;
    S[1].Val := carryVal;
    S[1].Child := carryChild;
    S[1].MinPk := bmn;
    S[1].MaxPk := bmx;
    S[1].BoundsValid := bv;
    newNo := NewPage(DIX_INTERNAL, FHeight + 1);
    SetInt(newNo, FHeight + 1, S);
    LoadBuf(newNo, P2);
    ApplyInsertPkBounds(P2, rootV, rootMn, rootMx, not updated, newV, newPk);
    StoreBuf(newNo, P2);
    FRoot := newNo;
    Inc(FHeight);
  end
  else
    FRoot := curNo;

  AfterOp;
  Result := not updated;
end;

function TVDbDiskIdx.Remove(const AKey, AVal: string): Boolean;
var
  E: TVDbDixEntries;
  S: TDixSepArray;
  P: TDixPageBuf;
  pathNo: array[0..63] of LongWord;
  pathIdx: array[0..63] of Integer;
  depth, i, n, pos, lvl, k: Integer;
  kindB, lvlB: Byte;
  curNo, newNo: LongWord;
  unlink: Boolean;
begin
  EnsureWritable;
  Result := False;
  if FRoot = 0 then
    Exit;

  depth := 0;
  curNo := FRoot;
  while True do
  begin
    LoadBuf(curNo, P);
    if Hd(P)^.Kind = DIX_LEAF then
      Break;
    if depth > 62 then
      raise EDixError.Create('agac derinligi asiri');
    DecodeInt(P, S, lvl);
    i := ChildIdxKey(S, AKey, AVal);
    pathNo[depth] := curNo;
    pathIdx[depth] := i;
    Inc(depth);
    curNo := S[i].Child;
  end;

  DecodeLeaf(P, E);
  n := Length(E);
  pos := 0;
  while pos < n do
  begin
    if FCmp.CompareEntries(E[pos].Key, E[pos].Val, AKey, AVal) = 0 then
      Break;
    if FCmp.CompareEntries(E[pos].Key, E[pos].Val, AKey, AVal) > 0 then
    begin
      pos := n;
      Break;
    end;
    Inc(pos);
  end;
  if (pos >= n) or (FCmp.CompareEntries(E[pos].Key, E[pos].Val, AKey, AVal) <> 0) then
    Exit(False);

  k := pos;
  while k < n - 1 do
  begin
    E[k] := E[k + 1];
    Inc(k);
  end;
  SetLength(E, n - 1);
  Dec(n);
  Dec(FNKeys);
  FModified := True;

  unlink := False;
  if n > 0 then
  begin
    newNo := MutPage(curNo, kindB, lvlB);
    SetLeaf(newNo, lvlB, E);
    curNo := newNo;
  end
  else if depth = 0 then
  begin
    { kok yaprak bosaldi: agac bos ama gecerli kalir }
    newNo := MutPage(curNo, kindB, lvlB);
    SetLeaf(newNo, lvlB, E);
    curNo := newNo;
  end
  else
  begin
    ReleasePage(curNo);
    unlink := True;
    curNo := 0;
  end;

  i := depth - 1;
  while i >= 0 do
  begin
    LoadBuf(pathNo[i], P);
    DecodeInt(P, S, lvl);
    if unlink then
    begin
      n := Length(S);
      if (n <= 1) then
      begin
        { ic sayfa islevsiz kaldi }
        ReleasePage(pathNo[i]);
        unlink := True;
        curNo := 0;
        Dec(i);
        Continue;
      end;
      k := pathIdx[i];
      while k < n - 1 do
      begin
        S[k] := S[k + 1];
        Inc(k);
      end;
      SetLength(S, n - 1);
      unlink := False;
    end
    else
    begin
      S[pathIdx[i]].Child := curNo;
      S[pathIdx[i]].BoundsValid := False;
    end;
    newNo := MutPage(pathNo[i], kindB, lvlB);
    SetInt(newNo, lvlB, S);
    curNo := newNo;
    Dec(i);
  end;

  if curNo <> 0 then
    FRoot := curNo;

  { kok daraltma: tek cocuklu ic kok yok edilir }
  while True do
  begin
    LoadBuf(FRoot, P);
    if Hd(P)^.Kind <> DIX_INTERNAL then
      Break;
    DecodeInt(P, S, lvl);
    if Length(S) > 1 then
      Break;
    newNo := FRoot;
    FRoot := S[0].Child;
    ReleasePage(newNo);
    Dec(FHeight);
    if FHeight < 1 then
      FHeight := 1;
  end;

  AfterOp;
  Result := True;
end;

{ ------------------------------- toplu silme ------------------------------ }

function CmpBytesStr(P: PByte; Len: Integer; const S: string): Integer; forward;

function TVDbDiskIdx.DeleteBatchNode(ANo: LongWord; const D: TVDbDixEntries;
  DL, DR: Integer; AIsRoot: Boolean; out AOutNo: LongWord;
  out AEmptied, AMinChanged: Boolean; out AMinKey, AMinVal: string): Integer;
var
  P, NP: TDixPageBuf;
  E: TVDbDixEntries;
  S, newS: TDixSepArray;
  lvl, n, i, j, jEnd, c, pos, removed, childRemoved: Integer;
  bLo, bHi, bMid: Integer;
  lvlB: Byte;
  newNo: LongWord;
  oldFirstKey, oldFirstVal: string;
  childEmptied, childMinChanged: Boolean;
  childMinKey, childMinVal: string;
  changed, firstSet: Boolean;
  firstE, lastE: TVDbDixEntry;
  nk, fj, dLo, dHi: Integer;
  singleKey: Boolean;
  keepOffs, keepLens: array[0..1023] of Word;
  off, clen, voff, vlen: Integer;
  slot: PDixSlot;
begin
  Result := 0;
  AOutNo := ANo;
  AEmptied := False;
  AMinChanged := False;
  AMinKey := '';
  AMinVal := '';
  if (ANo = 0) or (DL >= DR) then Exit;

  LoadBuf(ANo, P);
  if Hd(P)^.Kind = DIX_LEAF then
  begin
    { SKILL29 P0: yaprakin TAMAMI silme kumesindeyse girisleri cozup
      yeniden kodlamadan sayfayi topluca dusur. D tekil (Key,Val)'dir;
      ilk/son hucre D[fj..fj+nk) ile tam ortusuyorsa tum yaprak silinir. }
    nk := Hd(P)^.NKeys;
    if nk = 0 then Exit;
    { SKILL29: ayni indeks anahtarini tasiyan yaprakta Val (PK) araligi
      silme kumesiyle kesisiyor mu? Kesisiyorsa tum hucreleri cozup
      karsilastirmak yerine yalnizca ilk/son hucreye bakilir. }
    ReadLeafCell(P, Slt(P, 0)^.Off, firstE);
    ReadLeafCell(P, Slt(P, nk - 1)^.Off, lastE);
    singleKey := False;
    dLo := DL;
    dHi := DR;
    if FCmp.CompareEntries(firstE.Key, '', lastE.Key, '') = 0 then
    begin
      bLo := DL;
      bHi := DR;
      while bLo < bHi do
      begin
        bMid := (bLo + bHi) shr 1;
        if FCmp.CompareEntries(D[bMid].Key, '', firstE.Key, '') < 0 then
          bLo := bMid + 1
        else
          bHi := bMid;
      end;
      fj := bLo;
      if (fj >= DR) or
         (FCmp.CompareEntries(D[fj].Key, '', firstE.Key, '') <> 0) then
        Exit;
      bLo := fj;
      bHi := DR;
      while bLo < bHi do
      begin
        bMid := (bLo + bHi) shr 1;
        if FCmp.CompareEntries(D[bMid].Key, D[bMid].Val,
             firstE.Key, firstE.Val) < 0 then
          bLo := bMid + 1
        else
          bHi := bMid;
      end;
      if (bLo >= DR) or
         (FCmp.CompareEntries(D[bLo].Key, '', firstE.Key, '') <> 0) or
         (FCmp.CompareEntries(D[bLo].Key, D[bLo].Val,
             lastE.Key, lastE.Val) > 0) then
        Exit;
      dLo := bLo;
      bHi := DR;
      while bLo < bHi do
      begin
        bMid := (bLo + bHi) shr 1;
        if FCmp.CompareEntries(D[bMid].Key, D[bMid].Val,
             lastE.Key, lastE.Val) <= 0 then
          bLo := bMid + 1
        else
          bHi := bMid;
      end;
      dHi := bLo;
      singleKey := True;
    end;
    if (DR - DL) >= nk then
    begin
      bLo := DL;
      bHi := DR;
      while bLo < bHi do
      begin
        bMid := (bLo + bHi) shr 1;
        if FCmp.CompareEntries(D[bMid].Key, D[bMid].Val,
             firstE.Key, firstE.Val) < 0 then
          bLo := bMid + 1
        else
          bHi := bMid;
      end;
      fj := bLo;
      if (fj + nk <= DR) and
         (FCmp.CompareEntries(D[fj].Key, D[fj].Val, firstE.Key, firstE.Val) = 0) then
      begin
        if FCmp.CompareEntries(D[fj + nk - 1].Key, D[fj + nk - 1].Val,
             lastE.Key, lastE.Val) = 0 then
        begin
          Result := nk;
          if AIsRoot then
          begin
            SetLength(E, 0);
            lvlB := Hd(P)^.Level;
            EncodeLeaf(NP, lvlB, E, 0);
            AOutNo := StoreCOWPage(ANo, NP);
          end
          else
          begin
            ReleasePage(ANo);
            AOutNo := 0;
            AEmptied := True;
          end;
          Exit;
        end;
      end;
    end;
    { SKILL30: tek indeks anahtarli yaprakta (dusuk kardinaliteli ikincil
      indeksler) hucreleri cozup yeniden kodlamak yerine Val alanina gore
      ham bayt karsilastirmasiyla suz; korunan hucreler oldugu gibi kalir. }
    if singleKey then
    begin
      pos := 0;
      removed := 0;
      j := dLo;
      for i := 0 to nk - 1 do
      begin
        slot := Slt(P, i);
        off := slot^.Off;
        clen := slot^.Len;
        voff := off + 8 + PWord(@P[off])^;
        vlen := PWord(@P[off + 2])^;
        while (j < dHi) and
              (CmpBytesStr(@P[voff], vlen, D[j].Val) > 0) do
          Inc(j);
        if (j < dHi) and
           (CmpBytesStr(@P[voff], vlen, D[j].Val) = 0) then
        begin
          Inc(j);
          Inc(removed);
        end
        else
        begin
          keepOffs[pos] := Word(off);
          keepLens[pos] := Word(clen);
          Inc(pos);
        end;
      end;
      if removed = 0 then Exit;
      Result := removed;
      lvlB := Hd(P)^.Level;
      if pos = 0 then
      begin
        if AIsRoot then
        begin
          FillChar(NP, DIX_PAGE_SIZE, 0);
          InitPage(NP, DIX_LEAF, lvlB);
          Hd(NP)^.NKeys := 0;
          AOutNo := StoreCOWPage(ANo, NP);
        end
        else
        begin
          ReleasePage(ANo);
          AOutNo := 0;
          AEmptied := True;
        end;
      end
      else
      begin
        FillChar(NP, DIX_PAGE_SIZE, 0);
        InitPage(NP, DIX_LEAF, lvlB);
        Hd(NP)^.NKeys := Word(pos);
        i := DIX_PAGE_SIZE;
        while pos > 0 do
        begin
          Dec(pos);
          clen := keepLens[pos];
          Dec(i, clen);
          Move(P[keepOffs[pos]], NP[i], clen);
          Slt(NP, pos)^.Off := Word(i);
          Slt(NP, pos)^.Len := Word(clen);
        end;
        AOutNo := StoreCOWPage(ANo, NP);
        AMinChanged := False;
        ReadLeafCell(P, keepOffs[0], firstE);
        AMinKey := firstE.Key;
        AMinVal := firstE.Val;
      end;
      Exit;
    end;
    DecodeLeaf(P, E);
    n := Length(E);
    if n = 0 then Exit;
    oldFirstKey := E[0].Key;
    oldFirstVal := E[0].Val;
    j := DL;
    pos := 0;
    removed := 0;
    i := 0;
    while i < n do
    begin
      while (j < DR) and
            (FCmp.CompareEntries(D[j].Key, D[j].Val, E[i].Key, E[i].Val) < 0) do
        Inc(j);
      if (j < DR) and
         (FCmp.CompareEntries(D[j].Key, D[j].Val, E[i].Key, E[i].Val) = 0) then
      begin
        Inc(j);
        Inc(removed);
      end
      else
      begin
        if pos <> i then
          E[pos] := E[i];
        Inc(pos);
      end;
      Inc(i);
    end;
    if removed = 0 then Exit;
    Result := removed;
    if pos = 0 then
    begin
      if AIsRoot then
      begin
        SetLength(E, 0);
        lvlB := Hd(P)^.Level;
        EncodeLeaf(NP, lvlB, E, 0);
        AOutNo := StoreCOWPage(ANo, NP);
      end
      else
      begin
        ReleasePage(ANo);
        AOutNo := 0;
        AEmptied := True;
      end;
    end
    else
    begin
      SetLength(E, pos);
      lvlB := Hd(P)^.Level;
      EncodeLeaf(NP, lvlB, E, pos);
      AOutNo := StoreCOWPage(ANo, NP);
      AMinChanged := False;
      AMinKey := E[0].Key;
      AMinVal := E[0].Val;
    end;
    Exit;
  end;

  DecodeInt(P, S, lvl);
  n := Length(S);
  if n = 0 then Exit;
  SetLength(newS, n);
  pos := 0;
  removed := 0;
  changed := False;
  firstSet := False;
  j := DL;
  for c := 0 to n - 1 do
  begin
    { D sirali: cocuk siniri ChildIdxKey'i her girdide cagirmak yerine
      ayirici uzerinde ikili arama ile bulunur. }
    if c = n - 1 then
      jEnd := DR
    else
    begin
      bLo := j;
      bHi := DR;
      while bLo < bHi do
      begin
        bMid := (bLo + bHi) shr 1;
        if FCmp.CompareEntries(D[bMid].Key, D[bMid].Val,
             S[c + 1].Key, S[c + 1].Val) < 0 then
          bLo := bMid + 1
        else
          bHi := bMid;
      end;
      jEnd := bLo;
    end;
    if j < jEnd then
    begin
      childRemoved := DeleteBatchNode(S[c].Child, D, j, jEnd, False,
        newNo, childEmptied, childMinChanged, childMinKey, childMinVal);
      j := jEnd;
      if childRemoved > 0 then
        changed := True;
      if childEmptied then
      begin
        Inc(removed, childRemoved);
        Continue;
      end;
      Inc(removed, childRemoved);
      if newNo <> 0 then
        newS[pos] := S[c]
      else
        newS[pos] := S[c];
      newS[pos].Child := newNo;
      if childRemoved > 0 then
        newS[pos].BoundsValid := False;
      { SKILL28 P1: ayirici ESKI alt sinir olarak kalir. Silme yalniz
        minimumu BUYUTEBILIR; eski anahtar hala gecerli alt sinirdir.
        Ayiriciyi yeni ilk girise cekmek, anahtar-disi aramada (pk='')
        esitlikte bir onceki yapraga yonlendirip ilk girdiyi kaybettirir. }
    end
    else
    begin
      newS[pos] := S[c];
      childRemoved := 0;
      childMinChanged := False;
      childMinKey := '';
      childMinVal := '';
    end;
    if not firstSet then
    begin
      firstSet := True;
      if pos = 0 then
      begin
        { Yeni ilk cocuk: ayirici (c>0 ise) gercek en kucuk girisi tasir. }
        if c > 0 then
        begin
          AMinKey := newS[pos].Key;
          AMinVal := newS[pos].Val;
        end
        else if (childRemoved > 0) and childMinChanged then
        begin
          AMinKey := childMinKey;
          AMinVal := childMinVal;
        end;
        AMinChanged := False;
      end;
    end;
    if pos = 0 then
    begin
      newS[pos].Key := '';
      newS[pos].Val := '';
    end;
    Inc(pos);
  end;

  if not changed then Exit;
  Result := removed;
  if pos = 0 then
  begin
    if AIsRoot then
    begin
      ReleasePage(ANo);
      newNo := NewPage(DIX_LEAF, 1);
      SetLength(E, 0);
      SetLeaf(newNo, 1, E);
      AOutNo := newNo;
      FHeight := 1;
      AMinChanged := False;
    end
    else
    begin
      ReleasePage(ANo);
      AOutNo := 0;
      AEmptied := True;
    end;
    Exit;
  end;
  SetLength(newS, pos);
  EncodeInt(NP, lvl, newS, pos);
  AOutNo := StoreCOWPage(ANo, NP);
end;

function DixPkInRange(const S: string; ALo, AHi: Int64): Boolean;
var
  i, sl, dStart: Integer;
  neg: Boolean;
  q, lim: QWord;
begin
  Result := False;
  sl := Length(S);
  if sl = 0 then Exit;
  neg := False;
  dStart := 1;
  if S[1] = '-' then
  begin
    neg := True;
    dStart := 2;
    if sl = 1 then Exit;
  end;
  if sl - dStart + 1 > 19 then Exit;
  q := 0;
  for i := dStart to sl do
  begin
    if (S[i] < '0') or (S[i] > '9') then Exit;
    q := q * 10 + QWord(Ord(S[i]) - 48);
  end;
  if neg then
  begin
    lim := QWord(9223372036854775807) + 1;
    if q > lim then Exit;
    if q = lim then
      Result := (ALo <= Low(Int64)) and (Low(Int64) <= AHi)
    else
      Result := (ALo <= -Int64(q)) and (-Int64(q) <= AHi);
  end
  else
  begin
    if q > QWord(High(Int64)) then Exit;
    Result := (ALo <= Int64(q)) and (Int64(q) <= AHi);
  end;
end;

function DixPkBytesInRange(P: PByte; Len: Integer; ALo, AHi: Int64): Boolean;
var
  i, dStart: Integer;
  neg: Boolean;
  q, lim: QWord;
begin
  Result := False;
  if Len <= 0 then Exit;
  neg := False;
  dStart := 0;
  if P[0] = Ord('-') then
  begin
    neg := True;
    dStart := 1;
    if Len = 1 then Exit;
  end;
  if Len - dStart > 19 then Exit;
  q := 0;
  for i := dStart to Len - 1 do
  begin
    if (P[i] < Ord('0')) or (P[i] > Ord('9')) then Exit;
    q := q * 10 + QWord(P[i] - Ord('0'));
  end;
  if neg then
  begin
    lim := QWord(9223372036854775807) + 1;
    if q > lim then Exit;
    if q = lim then
      Result := (ALo <= Low(Int64)) and (Low(Int64) <= AHi)
    else
      Result := (ALo <= -Int64(q)) and (-Int64(q) <= AHi);
  end
  else
  begin
    if q > QWord(High(Int64)) then Exit;
    Result := (ALo <= Int64(q)) and (Int64(q) <= AHi);
  end;
end;

function DixPkCanonInRange(P: PByte; Len, LenLo, LenHi: Integer;
  const ALoStr, AHiStr: string): Boolean; inline;
var
  i: Integer;
  c: Byte;
begin
  Result := False;
  if (Len < LenLo) or (Len > LenHi) then Exit;
  if Len = LenLo then
    for i := 0 to Len - 1 do
    begin
      c := P[i];
      if c < Ord(ALoStr[i + 1]) then Exit;
      if c > Ord(ALoStr[i + 1]) then Break;
    end;
  if Len = LenHi then
    for i := 0 to Len - 1 do
    begin
      c := P[i];
      if c > Ord(AHiStr[i + 1]) then Exit;
      if c < Ord(AHiStr[i + 1]) then Break;
    end;
  Result := True;
end;

function CmpBytesStr(P: PByte; Len: Integer; const S: string): Integer;
var
  i, m: Integer;
  a, b: Byte;
begin
  m := Len;
  if Length(S) < m then m := Length(S);
  for i := 0 to m - 1 do
  begin
    a := P[i];
    b := Ord(S[i + 1]);
    if a < b then Exit(-1);
    if a > b then Exit(1);
  end;
  if Len < Length(S) then Result := -1
  else if Len > Length(S) then Result := 1
  else Result := 0;
end;

procedure BuildPkCanonIntervals(ALo, AHi: Int64;
  out ALoArr, AHiArr: array of string; out AN: Integer);
var
  L: Integer;
  p, loN, hiN: Int64;
begin
  AN := 0;
  if ALo < 0 then ALo := 0;
  if ALo > AHi then Exit;
  p := 1;
  for L := 1 to 19 do
  begin
    loN := p;
    if L = 1 then loN := 0;
    if L = 19 then hiN := High(Int64)
    else hiN := p * 10 - 1;
    if loN < ALo then loN := ALo;
    if hiN > AHi then hiN := AHi;
    if loN <= hiN then
    begin
      ALoArr[AN] := IntToStr(loN);
      AHiArr[AN] := IntToStr(hiN);
      Inc(AN);
    end;
    if L < 19 then p := p * 10;
  end;
end;

function TVDbDiskIdx.DeletePkRangeNode(ANo: LongWord; ALo, AHi: Int64;
  AIsRoot, APruneKey: Boolean; const ALoKey, AHiKey: string;
  const AIvLo, AIvHi: array of string; AIvN: Integer;
  out AOutNo: LongWord;
  out AEmptied, AMinChanged: Boolean; out AMinKey, AMinVal: string;
  out AChildValid: Boolean; out AChildMinPk, AChildMaxPk: Int64): Integer;
var
  P, NP: TDixPageBuf;
  E: TVDbDixEntries;
  S, newS: TDixSepArray;
  lvl, n, i, pos, removed, childRemoved, k, dataEnd, clen: Integer;
  skipChild: Boolean;
  lvlB: Byte;
  newNo: LongWord;
  childEmptied, childMinChanged: Boolean;
  childMinKey, childMinVal: string;
  changed, firstSet: Boolean;
  keepOffs, keepLens: array[0..1023] of Word;
  off, voff: Integer;
  firstE: TVDbDixEntry;
  fastPk: Boolean;
  pkLen, lenLo, lenHi: Integer;
  cellIn: Boolean;
  slot: PDixSlot;
  loFirst, hiFirst: Byte;
  firstOff, lastOff, fkl, lkl, fvLen, lvLen: Integer;
  fv, lv: PByte;
  iv: Integer;
  leafHit: Boolean;
  ChildP: TDixPageBuf;
  bv, cValid: Boolean;
  bmn, bmx, cmin, cmax, cMinPk, cMaxPk: Int64;
begin
  Result := 0;
  AOutNo := ANo;
  AEmptied := False;
  AMinChanged := False;
  AMinKey := '';
  AMinVal := '';
  AChildValid := False;
  AChildMinPk := 0;
  AChildMaxPk := 0;
  if ANo = 0 then Exit;

  LoadBuf(ANo, P);
  AChildValid := GetPagePkBounds(P, AChildMinPk, AChildMaxPk);
  if Hd(P)^.Kind = DIX_LEAF then
  begin
    { SKILL29: yaprak hücrelerini cozup yeniden kodlamak yerine ham hucre
      baytlarini PK araligina gore suz; korunanlar oldugu gibi kopyalanir. }
    n := Hd(P)^.NKeys;
    if n = 0 then Exit;
    pos := 0;
    removed := 0;
    lenLo := Length(ALoKey);
    lenHi := Length(AHiKey);
    fastPk := (ALo >= 0) and (lenLo > 0) and (lenHi > 0) and
      (ALoKey[1] <> '-') and (AHiKey[1] <> '-') and (lenLo <= 19) and
      (lenHi <= 19);
    loFirst := 0;
    hiFirst := 0;
    if fastPk then
    begin
      loFirst := Ord(ALoKey[1]);
      hiFirst := Ord(AHiKey[1]);
      { SKILL29: tum girisler ayni indeks anahtarindaysa Val (PK) alani
        CompareStr ile sirali; yapranin Val araligi hedef kanonik ondalik
        araliklardan biriyle kesisiyorsa tara, aksi halde yapraki atla. }
      if (AIvN > 0) and (n >= 1) then
      begin
        firstOff := Slt(P, 0)^.Off;
        lastOff := Slt(P, n - 1)^.Off;
        fkl := PWord(@P[firstOff])^;
        lkl := PWord(@P[lastOff])^;
        if (fkl = lkl) and
           ((fkl = 0) or (CompareByte(P[firstOff + 8], P[lastOff + 8], fkl) = 0)) then
        begin
          fvLen := PWord(@P[firstOff + 2])^;
          lvLen := PWord(@P[lastOff + 2])^;
          fv := @P[firstOff + 8 + fkl];
          lv := @P[lastOff + 8 + lkl];
          leafHit := False;
          for iv := 0 to AIvN - 1 do
            if (CmpBytesStr(lv, lvLen, AIvLo[iv]) >= 0) and
               (CmpBytesStr(fv, fvLen, AIvHi[iv]) <= 0) then
            begin
              leafHit := True;
              Break;
            end;
          if not leafHit then Exit;
        end;
      end;
    end;
    for i := 0 to n - 1 do
    begin
      slot := Slt(P, i);
      off := slot^.Off;
      clen := slot^.Len;
      voff := off + 8 + PWord(@P[off])^;
      pkLen := PWord(@P[off + 2])^;
      if fastPk and (pkLen > 0) and (pkLen <= 19) and
         (P[voff] >= Ord('1')) and (P[voff] <= Ord('9')) then
      begin
        if ((pkLen = lenLo) and (P[voff] < loFirst)) or
           ((pkLen = lenHi) and (P[voff] > hiFirst)) then
          cellIn := False
        else
          cellIn := DixPkCanonInRange(@P[voff], pkLen, lenLo, lenHi,
            ALoKey, AHiKey);
      end
      else
        cellIn := DixPkBytesInRange(@P[voff], pkLen, ALo, AHi);
      if cellIn then
        Inc(removed)
      else
      begin
        keepOffs[pos] := Word(off);
        keepLens[pos] := Word(clen);
        Inc(pos);
      end;
    end;
    if removed = 0 then Exit;
    Result := removed;
    lvlB := Hd(P)^.Level;
    if pos = 0 then
    begin
      if AIsRoot then
      begin
        FillChar(NP, DIX_PAGE_SIZE, 0);
        InitPage(NP, DIX_LEAF, lvlB);
        Hd(NP)^.NKeys := 0;
        SetPagePkBounds(NP, False, 0, 0);
        AChildValid := False;
        AOutNo := StoreCOWPage(ANo, NP);
      end
      else
      begin
        ReleasePage(ANo);
        AOutNo := 0;
        AEmptied := True;
      end;
    end
    else
    begin
      FillChar(NP, DIX_PAGE_SIZE, 0);
      InitPage(NP, DIX_LEAF, lvlB);
      Hd(NP)^.NKeys := Word(pos);
      dataEnd := DIX_PAGE_SIZE;
      for i := pos - 1 downto 0 do
      begin
        clen := keepLens[i];
        Dec(dataEnd, clen);
        Move(P[keepOffs[i]], NP[dataEnd], clen);
        Slt(NP, i)^.Off := Word(dataEnd);
        Slt(NP, i)^.Len := Word(clen);
      end;
      { SKILL31 §4: eski sayfa PK sinirlari kalan kumeyi de kapsar (silme
        yalniz daraltir); gecerliyse yeniden tum hucreleri cozup sinir
        hesaplamaya gerek yok. Eski/gecersiz sinirda tam tarama yapilir. }
      if AChildValid then
      begin
        bv := True;
        bmn := AChildMinPk;
        bmx := AChildMaxPk;
      end
      else
        ComputeLeafPkBounds(NP, bv, bmn, bmx);
      SetPagePkBounds(NP, bv, bmn, bmx);
      AChildValid := bv;
      AChildMinPk := bmn;
      AChildMaxPk := bmx;
      AOutNo := StoreCOWPage(ANo, NP);
      AMinChanged := False;
      ReadLeafCell(P, keepOffs[0], firstE);
      AMinKey := firstE.Key;
      AMinVal := firstE.Val;
    end;
    Exit;
  end;

  DecodeInt(P, S, lvl);
  n := Length(S);
  if n = 0 then Exit;
  SetLength(newS, n);
  pos := 0;
  removed := 0;
  changed := False;
  firstSet := False;
  for i := 0 to n - 1 do
  begin
    skipChild := False;
    if APruneKey then
    begin
      if (i > 0) and (FCmp.CompareKeyBound(S[i].Key, AHiKey) > 0) then
        skipChild := True
      else if (i < n - 1) and
              (FCmp.CompareKeyBound(S[i + 1].Key, ALoKey) <= 0) then
        skipChild := True;
    end;
    { Birden fazla sutunlu olmayan (APruneKey=False) indekste anahtar
      sirasi PK'yi sinirlamaz; ancak komsu ayiricilarin indeks anahtari
      AYNI ise bu alt agactaki tum satirlarin PK degeri [S[i].Val,
      S[i+1].Val) araligindadir (tie-break CompareStr). Bu aralik hedef
      kanonik PK araliklariyla kesisiyorsa taranir; kesisiyorsa atlanir. }
    if (not skipChild) and (not APruneKey) and (ALo >= 0) and (AIvN > 0) and
       (i > 0) and (i < n - 1) and
       (CompareStr(S[i].Key, S[i + 1].Key) = 0) then
    begin
      skipChild := True;
      for k := 0 to AIvN - 1 do
        if (CompareStr(S[i].Val, AIvHi[k]) <= 0) and
           (CompareStr(S[i + 1].Val, AIvLo[k]) > 0) then
        begin
          skipChild := False;
          Break;
        end;
    end;
    if (not skipChild) and S[i].BoundsValid and
       ((S[i].MaxPk < ALo) or (S[i].MinPk > AHi)) then
      skipChild := True;
    if skipChild then
    begin
      childRemoved := 0;
      newNo := S[i].Child;
      childEmptied := False;
      childMinChanged := False;
      childMinKey := '';
      childMinVal := '';
    end
    else
      childRemoved := DeletePkRangeNode(S[i].Child, ALo, AHi, False,
        APruneKey, ALoKey, AHiKey, AIvLo, AIvHi, AIvN,
        newNo, childEmptied, childMinChanged, childMinKey, childMinVal,
        cValid, cMinPk, cMaxPk);
    if childRemoved > 0 then
      changed := True;
    if childEmptied then
    begin
      Inc(removed, childRemoved);
      Continue;
    end;
    Inc(removed, childRemoved);
    newS[pos] := S[i];
    newS[pos].Child := newNo;
    if not skipChild then
    begin
      newS[pos].BoundsValid := cValid;
      newS[pos].MinPk := cMinPk;
      newS[pos].MaxPk := cMaxPk;
    end;
    if not firstSet then
    begin
      firstSet := True;
      if pos = 0 then
      begin
        if i > 0 then
        begin
          AMinKey := newS[pos].Key;
          AMinVal := newS[pos].Val;
        end
        else if (childRemoved > 0) and childMinChanged then
        begin
          AMinKey := childMinKey;
          AMinVal := childMinVal;
        end;
        AMinChanged := False;
      end;
    end;
    if pos = 0 then
    begin
      newS[pos].Key := '';
      newS[pos].Val := '';
    end;
    Inc(pos);
  end;

  if not changed then Exit;
  Result := removed;
  if pos = 0 then
  begin
    if AIsRoot then
    begin
      ReleasePage(ANo);
      newNo := NewPage(DIX_LEAF, 1);
      SetLength(E, 0);
      SetLeaf(newNo, 1, E);
      AOutNo := newNo;
      FHeight := 1;
      AMinChanged := False;
    end
    else
    begin
      ReleasePage(ANo);
      AOutNo := 0;
      AEmptied := True;
    end;
    Exit;
  end;
  SetLength(newS, pos);
  EncodeInt(NP, lvl, newS, pos);
  bv := True;
  bmn := 0;
  bmx := 0;
  for k := 0 to pos - 1 do
  begin
    if not newS[k].BoundsValid then
    begin
      bv := False;
      Break;
    end;
    if (k = 0) or (newS[k].MinPk < bmn) then bmn := newS[k].MinPk;
    if (k = 0) or (newS[k].MaxPk > bmx) then bmx := newS[k].MaxPk;
  end;
  SetPagePkBounds(NP, bv, bmn, bmx);
  AChildValid := bv;
  AChildMinPk := bmn;
  AChildMaxPk := bmx;
  AOutNo := StoreCOWPage(ANo, NP);
end;

function TVDbDiskIdx.DeleteByPkRange(ALo, AHi: Int64): Integer;
var
  outNo: LongWord;
  emptied, minChanged, childV: Boolean;
  minKey, minVal: string;
  childMn, childMx: Int64;
  removed, lvl, n: Integer;
  P: TDixPageBuf;
  S: TDixSepArray;
  oldRoot: LongWord;
  loKey, hiKey: string;
  ivLo, ivHi: array[0..18] of string;
  ivN: Integer;
{$IFDEF APPLPROF}
  qt0, qt1, qf: Int64;
{$ENDIF}
begin
{$IFDEF APPLPROF}
  qf := 0; DixQpcFreq(qf); DixQpc(qt0);
{$ENDIF}
  EnsureWritable;
  Result := 0;
  if (FRoot = 0) or (ALo > AHi) then Exit;
  loKey := IntToStr(ALo);
  hiKey := IntToStr(AHi);
  BuildPkCanonIntervals(ALo, AHi, ivLo, ivHi, ivN);
  removed := DeletePkRangeNode(FRoot, ALo, AHi, True, False, loKey, hiKey,
    ivLo, ivHi, ivN, outNo, emptied, minChanged, minKey, minVal,
    childV, childMn, childMx);
  if removed = 0 then Exit;
  Result := removed;
  Dec(FNKeys, removed);
  FModified := True;
  if outNo <> 0 then
    FRoot := outNo;
  while FRoot <> 0 do
  begin
    LoadBuf(FRoot, P);
    if Hd(P)^.Kind <> DIX_INTERNAL then
      Break;
    DecodeInt(P, S, lvl);
    n := Length(S);
    if n > 1 then
      Break;
    if n = 0 then
      Break;
    oldRoot := FRoot;
    FRoot := S[0].Child;
    ReleasePage(oldRoot);
    Dec(FHeight);
    if FHeight < 1 then
      FHeight := 1;
  end;
  Inc(FTxnOps, removed);
{$IFDEF APPLPROF}
  DixQpc(qt1);
  if qf > 0 then
    WriteLn(Format('DIXDEL_%s_US=%.1f', ['plain', ((qt1 - qt0) * 1000000.0) / qf]));
{$ENDIF}
end;

function TVDbDiskIdx.DeleteByPkRangeKeyed(ALo, AHi: Int64): Integer;
var
  outNo: LongWord;
  emptied, minChanged, childV: Boolean;
  minKey, minVal, loKey, hiKey: string;
  childMn, childMx: Int64;
  removed, lvl, n: Integer;
  P: TDixPageBuf;
  S: TDixSepArray;
  oldRoot: LongWord;
  ivLo, ivHi: array[0..18] of string;
  ivN: Integer;
{$IFDEF APPLPROF}
  qt0, qt1, qf: Int64;
{$ENDIF}
begin
{$IFDEF APPLPROF}
  qf := 0; DixQpcFreq(qf); DixQpc(qt0);
{$ENDIF}
  EnsureWritable;
  Result := 0;
  if (FRoot = 0) or (ALo > AHi) then Exit;
  loKey := IntToStr(ALo);
  hiKey := IntToStr(AHi);
  BuildPkCanonIntervals(ALo, AHi, ivLo, ivHi, ivN);
  removed := DeletePkRangeNode(FRoot, ALo, AHi, True, True, loKey, hiKey,
    ivLo, ivHi, ivN, outNo, emptied, minChanged, minKey, minVal,
    childV, childMn, childMx);
  if removed = 0 then Exit;
  Result := removed;
  Dec(FNKeys, removed);
  FModified := True;
  if outNo <> 0 then
    FRoot := outNo;
  while FRoot <> 0 do
  begin
    LoadBuf(FRoot, P);
    if Hd(P)^.Kind <> DIX_INTERNAL then
      Break;
    DecodeInt(P, S, lvl);
    n := Length(S);
    if n > 1 then
      Break;
    if n = 0 then
      Break;
    oldRoot := FRoot;
    FRoot := S[0].Child;
    ReleasePage(oldRoot);
    Dec(FHeight);
    if FHeight < 1 then
      FHeight := 1;
  end;
  Inc(FTxnOps, removed);
{$IFDEF APPLPROF}
  DixQpc(qt1);
  if qf > 0 then
    WriteLn(Format('DIXDEL_%s_US=%.1f', ['keyed', ((qt1 - qt0) * 1000000.0) / qf]));
{$ENDIF}
end;

function TVDbDiskIdx.DeleteBatch(const D: TVDbDixEntries): Integer;
var
  outNo: LongWord;
  emptied, minChanged: Boolean;
  minKey, minVal: string;
  removed, lvl, n: Integer;
  P: TDixPageBuf;
  S: TDixSepArray;
  oldRoot: LongWord;
begin
  EnsureWritable;
  Result := 0;
  if (FRoot = 0) or (Length(D) = 0) then Exit;
  removed := DeleteBatchNode(FRoot, D, 0, Length(D), True,
    outNo, emptied, minChanged, minKey, minVal);
  if removed = 0 then Exit;
  Result := removed;
  Dec(FNKeys, removed);
  FModified := True;
  if outNo <> 0 then
    FRoot := outNo;
  { Kok daraltma: tek cocuklu ic kok yok edilir (Remove ile ayni kural). }
  while FRoot <> 0 do
  begin
    LoadBuf(FRoot, P);
    if Hd(P)^.Kind <> DIX_INTERNAL then
      Break;
    DecodeInt(P, S, lvl);
    n := Length(S);
    if n > 1 then
      Break;
    if n = 0 then
      Break;
    oldRoot := FRoot;
    FRoot := S[0].Child;
    ReleasePage(oldRoot);
    Dec(FHeight);
    if FHeight < 1 then
      FHeight := 1;
  end;
  { Toplu silme ONCE heap commit'inden sonra FlushDiskIdxOnCommit icinde
    yazilir. Burada Commit cagrilamaz: eski damga ile diske inen agac
    cokme sonrasinda gecerli gorunur ama silinmis satirlari hala tasir. }
  Inc(FTxnOps, removed);
end;

{ ------------------------------- okuma ------------------------------------ }

function TVDbDiskIdx.CollectRange(const ALo, AHi: string; AHasLo, AHasHi,
  ALoInc, AHiInc: Boolean; out AEntries: TVDbDixEntries): Integer;
var
  Cur: TDixCursor;
  ok: Boolean;
  cnt, c: Integer;
begin
  Result := 0;
  AEntries := nil;
  if AHasLo then
    ok := CursorSeekKey(Cur, ALo, ALoInc)
  else
    ok := CursorFirst(Cur);
  cnt := 0;
  while ok do
  begin
    if AHasHi then
    begin
      c := FCmp.CompareKeyBound(Cur.Leaf[Cur.Pos].Key, AHi);
      if (c > 0) or ((c = 0) and (not AHiInc)) then
        Break;
    end;
    cnt := AppendEntry(AEntries, cnt, Cur.Leaf[Cur.Pos]);
    ok := CursorNext(Cur);
  end;
  SetLength(AEntries, cnt);
  Result := cnt;
end;

function TVDbDiskIdx.CollectRangeVisit(const ALo, AHi: string; AHasLo, AHasHi,
  ALoInc, AHiInc: Boolean; Data: Pointer; Visit: TVDbDixVisitFunc): Integer;
var
  Cur: TDixCursor;
  ok: Boolean;
  c: Integer;
begin
  Result := 0;
  if AHasLo then
    ok := CursorSeekKey(Cur, ALo, ALoInc)
  else
    ok := CursorFirst(Cur);
  while ok do
  begin
    if AHasHi then
    begin
      c := FCmp.CompareKeyBound(Cur.Leaf[Cur.Pos].Key, AHi);
      if (c > 0) or ((c = 0) and (not AHiInc)) then
        Break;
    end;
    if not Visit(Data, Cur.Leaf[Cur.Pos]) then
      Break;
    Inc(Result);
    ok := CursorNext(Cur);
  end;
end;

function TVDbDiskIdx.CountRange(const ALo, AHi: string; AHasLo, AHasHi,
  ALoInc, AHiInc: Boolean): Int64;
var
  Cur: TDixCursor;
  ok: Boolean;
  c: Integer;
begin
  Result := 0;
  if AHasLo then
    ok := CursorSeekKey(Cur, ALo, ALoInc)
  else
    ok := CursorFirst(Cur);
  while ok do
  begin
    if AHasHi then
    begin
      c := FCmp.CompareKeyBound(Cur.Leaf[Cur.Pos].Key, AHi);
      if (c > 0) or ((c = 0) and (not AHiInc)) then
        Break;
    end;
    Inc(Result);
    ok := CursorNext(Cur);
  end;
end;

function IntChildAt(const P: TDixPageBuf; AIndex: Integer): LongWord; inline;
begin
  Result := PLongWord(@P[Slt(P, AIndex)^.Off + 4])^;
end;

function TVDbDiskIdx.All(out AEntries: TVDbDixEntries): Integer;
// Agaci bastan sona gezer; yaprak hucreleri DOGRUDAN sonuca cozulur.
// Eski yol CursorNext'in her yaprak gecisinde ic sayfayi tamamen
// cozmesi (DecodeInt) ve yapraklari ara diziye kopyalamasi nedeniyle
// gereksiz tahsis/kopya yapiyordu. Burada yalniz cocuk isaretcisi
// okunur; sonuc dizisi sayfa sayisindan turetilen ust sinirla onceden
// ayrilir.
const
  MAX_KEYS_PER_PAGE = DIX_PAGE_SIZE div 16;
var
  pathNo: array[0..63] of LongWord;
  pathIdx: array[0..63] of Integer;
  depth, cnt, cap, i, n: Integer;
  ANo: LongWord;
  lim: Int64;
  P: TDixPageBuf;
  idx: Integer;
  haveLeaf: Boolean;
begin
  AEntries := nil;
  Result := 0;
  if FRoot = 0 then Exit;
  { Meta sayaci bozuk olabilir; ust sinir dosyadaki sayfa sayisidir. }
  lim := FPageCount * MAX_KEYS_PER_PAGE;
  if (FNKeys > 0) and (FNKeys <= lim) then
  begin
    cap := FNKeys;
    SetLength(AEntries, cap);
  end
  else
    cap := 0;
  cnt := 0;
  depth := 0;
  ANo := FRoot;
  { En soldaki yapraga in }
  while True do
  begin
    ReadPageCached(ANo, P);
    if Hd(P)^.Kind = DIX_LEAF then
      Break;
    if depth > 62 then
      raise EDixError.Create('agac derinligi asiri');
    if Hd(P)^.NKeys = 0 then
    begin
      SetLength(AEntries, 0);
      Exit;
    end;
    pathNo[depth] := ANo;
    pathIdx[depth] := 0;
    Inc(depth);
    ANo := IntChildAt(P, 0);
  end;
  haveLeaf := True;
  while haveLeaf do
  begin
    n := Hd(P)^.NKeys;
    if cnt + n > cap then
    begin
      if cap = 0 then cap := 256 else cap := cap * 2;
      while cnt + n > cap do cap := cap * 2;
      SetLength(AEntries, cap);
    end;
    for i := 0 to n - 1 do
    begin
      ReadLeafCell(P, Slt(P, i)^.Off, AEntries[cnt]);
      Inc(cnt);
    end;
    { Sonraki yapraga gec: ic sayfada yalniz siradaki cocuk okunur. }
    haveLeaf := False;
    while depth > 0 do
    begin
      idx := pathIdx[depth - 1] + 1;
      ReadPageCached(pathNo[depth - 1], P);
      if idx < Hd(P)^.NKeys then
      begin
        pathIdx[depth - 1] := idx;
        ANo := IntChildAt(P, idx);
        while True do
        begin
          ReadPageCached(ANo, P);
          if Hd(P)^.Kind = DIX_LEAF then
            Break;
          if depth > 62 then
            raise EDixError.Create('agac derinligi asiri');
          if Hd(P)^.NKeys = 0 then
          begin
            SetLength(AEntries, cnt);
            Result := cnt;
            Exit;
          end;
          pathNo[depth] := ANo;
          pathIdx[depth] := 0;
          Inc(depth);
          ANo := IntChildAt(P, 0);
        end;
        haveLeaf := True;
        Break;
      end;
      Dec(depth);
    end;
  end;
  SetLength(AEntries, cnt);
  Result := cnt;
end;

function TVDbDiskIdx.Find(const AKey, AVal: string; out ACov: string): Boolean;
var
  Cur: TDixCursor;
  ok: Boolean;
begin
  Result := False;
  ACov := '';
  ok := CursorSeekKey(Cur, AKey, True);
  while ok and (FCmp.CompareKeyBound(Cur.Leaf[Cur.Pos].Key, AKey) = 0) do
  begin
    if FCmp.CompareEntries(Cur.Leaf[Cur.Pos].Key, Cur.Leaf[Cur.Pos].Val, AKey, AVal) = 0 then
    begin
      ACov := Cur.Leaf[Cur.Pos].Cov;
      Exit(True);
    end;
    ok := CursorNext(Cur);
  end;
end;

function TVDbDiskIdx.Count: Int64;
begin
  Result := FNKeys;
end;

function TVDbDiskIdx.Height: Integer;
begin
  Result := FHeight;
end;

function TVDbDiskIdx.PageCount: LongWord;
begin
  Result := FPageCount;
end;

function TVDbDiskIdx.RootPage: LongWord;
begin
  Result := FRoot;
end;

function TVDbDiskIdx.FreePageCount: Integer;
begin
  Result := FFreeCount;
end;

function TVDbDiskIdx.Verify(out AReport: string): Boolean;
var
  msg: TStringList;

  function NodeOK(ANo: LongWord; ADepth, AExpectLevel: Integer;
    out AFirstKey, AFirstVal, ALastKey, ALastVal: string; out ACount: Int64;
    out ALevel: Integer): Boolean;
  var
    P: TDixPageBuf;
    E: TVDbDixEntries;
    S: TDixSepArray;
    k: Integer;
    fk, lk, fv, lv: string;
    c: Int64;
    l: Integer;
  begin
    Result := False;
    AFirstKey := '';
    AFirstVal := '';
    ALastKey := '';
    ALastVal := '';
    ACount := 0;
    ALevel := 0;
    if ADepth > 63 then
    begin
      msg.Add('derinlik asiri');
      Exit;
    end;
    if (ANo < DIX_FIRST_DATA) or (ANo >= FPageCount) then
    begin
      msg.Add(Format('sayfa %d aralik disi', [ANo]));
      Exit;
    end;
    try
      ReadPage(ANo, P);
    except
      on E: Exception do
      begin
        msg.Add(Format('sayfa %d: %s', [ANo, E.Message]));
        Exit;
      end;
    end;
    ALevel := Hd(P)^.Level;
    if (AExpectLevel > 0) and (ALevel <> AExpectLevel) then
    begin
      msg.Add(Format('sayfa %d seviye %d, beklenen %d', [ANo, ALevel, AExpectLevel]));
      Exit;
    end;
    if Hd(P)^.Kind = DIX_LEAF then
    begin
      DecodeLeaf(P, E);
      if (Length(E) = 0) and (ANo <> FRoot) then
      begin
        msg.Add(Format('yaprak %d bos (kok degil)', [ANo]));
        Exit;
      end;
      for k := 0 to High(E) do
      begin
        if k > 0 then
          if FCmp.CompareEntries(E[k - 1].Key, E[k - 1].Val,
                                 E[k].Key, E[k].Val) >= 0 then
          begin
            msg.Add(Format('yaprak %d icinde sira bozuk (slot %d)', [ANo, k]));
            Exit;
          end;
        Inc(ACount);
      end;
      if Length(E) > 0 then
      begin
        AFirstKey := E[0].Key;
        AFirstVal := E[0].Val;
        ALastKey := E[High(E)].Key;
        ALastVal := E[High(E)].Val;
      end;
      Exit(True);
    end;
    if Hd(P)^.Kind <> DIX_INTERNAL then
    begin
      msg.Add(Format('sayfa %d turu gecersiz', [ANo]));
      Exit;
    end;
    DecodeInt(P, S, l);
    if Length(S) = 0 then
    begin
      msg.Add(Format('ic sayfa %d bos', [ANo]));
      Exit;
    end;
    for k := 0 to High(S) do
    begin
      if not NodeOK(S[k].Child, ADepth + 1, ALevel - 1, fk, fv, lk, lv, c, l) then
        Exit;
      if k = 0 then
      begin
        AFirstKey := fk;
        AFirstVal := fv;
      end
      else
      begin
        if (fk = '') and (lk = '') and (c = 0) then
        begin
          { bos alt agac: kok yaprakta gorulur, burada beklenmez }
          msg.Add(Format('sayfa %d alt agac %d bos', [ANo, k]));
          Exit;
        end;
        { Ayirici = sag alt agacin TAM ilk girisi olmali. Kucuk olursa yalniz
          yonlendirme yavaslar (dogru kalir); BUYUK olursa arama yanlis dala
          gider ve satir sessizce kaybolur - bu yuzden > 0 araniyor. }
        if FCmp.CompareEntries(S[k].Key, S[k].Val, fk, fv) > 0 then
        begin
          msg.Add(Format('sayfa %d ayirici %d gercek minimumdan buyuk', [ANo, k]));
          Exit;
        end;
        if FCmp.CompareEntries(AFirstKey, AFirstVal, fk, fv) > 0 then
        begin
          msg.Add(Format('sayfa %d alt agac sirasi bozuk', [ANo]));
          Exit;
        end;
      end;
      Inc(ACount, c);
      ALastKey := lk;
      ALastVal := lv;
    end;
    Result := True;
  end;

var
  fk, lk, fv, lv: string;
  c: Int64;
  lvl: Integer;
  n: Integer;
  EE: TVDbDixEntries;
begin
  Result := False;
  msg := TStringList.Create;
  try
    if FRoot = 0 then
    begin
      AReport := 'kok yok';
      Exit;
    end;
    if not NodeOK(FRoot, 0, FHeight, fk, fv, lk, lv, c, lvl) then
    begin
      AReport := Trim(msg.Text);
      Exit;
    end;
    n := All(EE);
    if n <> c then
    begin
      AReport := Format('gezinti sayisi %d, dugum toplami %d', [n, c]);
      Exit;
    end;
    if n <> FNKeys then
    begin
      AReport := Format('gezinti sayisi %d, meta sayaci %d', [n, FNKeys]);
      Exit;
    end;
    if msg.Count > 0 then
    begin
      AReport := Trim(msg.Text);
      Exit;
    end;
    AReport := Format('OK: %d anahtar, yukseklik %d, %d sayfa, %d serbest',
      [FNKeys, FHeight, FPageCount, FFreeCount]);
    Result := True;
  finally
    msg.Free;
  end;
end;

end.
