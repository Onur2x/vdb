unit VDbPageHeap;

{ VDB v3 - Slotted Heap (Sprint 1 / Gun 3-4)

  Anahtar -> deger eslemesini sayfa tabanli depo uzerinde tutar.
  Anahtar QWord (v2'deki PK/kolon anahtari ile ayni sozlesme).

  Hucre bicimi (sayfa icinde):
    Key      : QWord
    Len      : LongWord   (bit31 = tasma bayragi)
    [veri]                Len bayt          (tasma yoksa)
    [ilkTasmaSayfasi]     LongWord          (tasma varsa)

  Hucre basligi 12 bayt. v2'de satir basina ~62 bayt ek yuk vardi;
  burada 12 bayt + slot 4 bayt = 16 bayt, sayfa basligi amortize.

  Tasma: MAX_INLINE'dan buyuk degerler zincir sayfalarina bolunur.
  Zincir sayfalari VDbPage formatindadir (tip VDB_PAGE_OVERFLOW, tek
  hucre: ilk 4 bayt sonraki sayfa numarasi, gerisi veri). Boylece
  tasma sayfalari da CRC ile korunur ve yapi denetiminden gecer.

  Dizin: key -> (sayfa, slot) BELLEKTE acik adresleme tablosu. Acilista
  tum heap sayfalari taranarak kurulur. Sprint 1.10'da ayni bilgi
  .odb.idx yan dosyasindan hizli yuklenecek; tarama yalniz yedek yol
  olarak kalacak.

  Bilincli sinirlar:
  - Tek yazici; thread guvenligi cagirana ait.
  - Anahtar sirasi YOK (aralik sorgusu v3.1 / B+tree).
  - Sayfa ici silme O(1); bosalan SAYFA freelist'e doner.
}

{$mode delphi}{$H+}

interface

uses
  SysUtils, VDbPage, VDbPageStore, VDbIdxFile;

const
  VDB_CELL_HDR      = 12;
  VDB_OVF_FLAG      = $80000000;
  VDB_LEN_MASK      = $7FFFFFFF;   // tasma bayragi disindaki uzunluk
  VDB_MAX_INLINE    = 1000;   // bundan buyuk degerler tasma zincirine
  VDB_OVF_CHUNK     = 4000;   // zincir sayfasi basina veri bayti
  { R-A-4: bozuk/kendine donen tasma zincirinde sonsuz dongu yerine
    guvenli basarisizlik icin adim ust siniri. }
  VDB_OVF_MAX_STEPS = 1000000;
  { Bosluk ipucu yigininin ust siniri. Asilirsa yigin bosaltilir ve
    bir sonraki yerlesim hatasinda heap yeniden taranir. }
  VDB_HEAP_SPACE_HINT_MAX = 8192;

var
  { Tanilama: True ise heap katmani adim adim iz birakir. }
  VDB_HEAP_TRACE: Boolean = False;

type
  EVdbHeap = class(Exception);

  TVdbHeapStats = record
    Keys: Integer;
    HeapPages: LongWord;
    OverflowPages: LongWord;
    DirCapacity: LongWord;
    DirLoad: Double;
    BytesPerKey: Double;
  end;

  TVdbHeap = class
  public
    type
      TLoc = packed record
        PageNo: LongWord;
        Slot: Word;
      end;
      { P-66: AoS dizi girdisi — Key/Loc/Used tek satirda. Eski SoA uc ayri
        dizi idi (FKey/FLoc/FUsed); her sondalama 2-3 ayri cache line'a
        dokunuyordu. 1M girdide ~30MB uc dizi, tek diziye iner; her provada
        1 cache line yeter. TLoc packed (6 bayt) + QWord (8) + Byte (1) =
        15 bayt, dogal hizalama ile 16 bayt. }
      TDirEntry = record
        Key: QWord;
        Loc: TLoc;
        Used: Byte;   // 0=bos, 1=dolu, 2=tombstone
      end;
      TScanProc = procedure(Key: QWord; const Value: TBytes) of object;
      { v3.1: sifir-kopya tarama. Data yalnizca geri cagirim SURESI boyunca
        gecerlidir (sayfa ici hucreye isaret eder; tasma hucrelerinde gecici
        tampona). Geri cagirim motoru yeniden cagirmamalidir. }
      TScanRawProc = procedure(Key: QWord; Data: PByte; Len: Integer) of object;
      { v3.2: sayfa numarali tarama (bkz. ScanAllRawPaged).
        P7-D: geri cagirim False donerse tarama DERHAL durur (kalan
        sayfalar acilmaz); parcali imlec/LIMIT erken durusunu saglar. }
      TScanRawPageProc = function(Key: QWord; Data: PByte; Len: Integer;
        PageNo: LongWord): Boolean of object;  private
    FStore: TVDbPageStore;
    FDir: array of TDirEntry;   // P-66: AoS — tek dizi, 16 bayt/girdi
    FCap: LongWord;
    FCount: Integer;
    { F-21 (v3.50): DOLU YUVA SAYACI — canli (Used=1) + mezar tasi (Used=2).
      Onceden buyume karari yalnizca FCount'a (canli) bakiyordu. Silme+ekleme
      karisiminda mezar taslari birikir; FCount sabit kaldigi icin dizi
      buyumez ve tum yuvalar dolunca sondalama zinciri bos yuva bulamaz.
      Sonuc: Insert SESSIZCE False donuyordu ("anahtar var" saniliyor),
      arkasindan Update de basarisiz olup 'toplu yazim basarisiz' atiliyordu.
      Olculen: 2000 canli satir, tur basina 100 sil+100 ekle, 184. turda. }
    FUsed: LongWord;
    FWritePage: LongWord;
    FHeapPages: LongWord;
    FOvfPages: LongWord;
    FLastErr: string;
    { v3.30: bosluk ipuclari — uzerinde bosluk bilinen heap sayfalari.
      PlaceCell yeni sayfa ayirmadan once bu sayfalari dener; DELETE /
      boyut degistiren UPDATE sonrasi yeniden eklemede dosya sismez
      (bloatbench: %50 sisme %0'a indi). }
    FSpaceHints: array of LongWord;
    FSpaceHintN: Integer;
    FSpaceScanned: Boolean;
    { P-28: hucre tamponu yeniden kullanimi — BuildCell her cagrida
      SetLength ile heap alloc yapiyordu. Batch'te satir basina 1 alloc
      tasarrufu. }
    FCellBuf: TBytes;
    { v3.1: `.idx` etiket ozeti (tablo satir sayimi). Turetilmis veri. }
    FIdxTags: TVdbIdxTagArray;
    FIdxTagsValid: Boolean;
    { v3.32 (Sprint D): sayfa -> anahtar TERS HARITASI. ReindexPages Faz 1'ini
      O(cap) yerine O(delta) yapar. Her sayfa icin o sayfadaki anahtarlarin
      listesi; DirAdd/DirDel ile bakimli. Yalnizca dizin girdisi olan (HEAP)
      sayfalari izler. }
    FPageKeys: array of array of QWord;
    { P-64: mantiksel sayim — FPageKeys[PageNo] dizi KAPASITESIDIR, gercek
      girdi sayisi FPageKeyCount[PageNo]. Boylece PageMapAdd her eklemede
      SetLength(n+1) yerine geometrik buyur (O(1) amortized). }
    FPageKeyCount: array of Integer;
    { v3.32: sayfa tipi izi. 0=bilinmiyor, 1=HEAP, 2=OVF. FHeapPages/FOvfPages
      guncellemesi icin eski tip bilgisi. Open ve ReindexPages'te doldurulur. }
    FPageType: array of Byte;
    function DirHash(K: QWord): LongWord;
    function DirFind(K: QWord; out Idx: LongWord): Boolean;
    procedure DirGrow;
    procedure DirAdd(K: QWord; const L: TLoc);
    function DirDel(K: QWord): Boolean;
    procedure DirDelAt(Idx: LongWord);
    procedure DirReset;
    procedure PageMapAdd(PageNo: LongWord; K: QWord);
    procedure PageMapRemove(PageNo: LongWord; K: QWord);
    procedure PageMapClear;
    procedure PlaceCell(const Cell; CellLen: Integer;
      out L: TLoc);
    procedure PlaceCellKV(Key: QWord; Data: PByte; DataLen: Integer;
      out L: TLoc);
    function BuildCell(Key: QWord; const Value: TBytes;
      out Cell: TBytes): Boolean;
    procedure WriteOverflow(Data: PByte; DataLen: Integer; out FirstPage: LongWord);
    function ReadOverflow(FirstPage: LongWord; Len: Integer;
      out Value: TBytes): Boolean;
    procedure FreeOverflow(FirstPage: LongWord);
    procedure RestoreOld(Key: QWord; const oldVal: TBytes);
    function ReadCellAt(const L: TLoc; out Key: QWord; out Value: TBytes): Boolean;
    function DeleteAt(const L: TLoc; out FreedPage: Boolean): Boolean;
    procedure AfterDeleteCell(PageNo: LongWord; empty: Boolean;
      var FreedPage: Boolean);
    function InsertRaw(Key: QWord; Data: PByte; DataLen: Integer; out L: TLoc): Boolean;
    procedure SpaceHintAdd(PageNo: LongWord);
    procedure SpaceHintScan(MinFree: Integer);
  public
    constructor Create(AStore: TVDbPageStore);
    { Tum heap sayfalarini tarayip dizini kurar. }
    procedure Open;

    { v3.31 DELTA TAZELEME: yalnizca DEGISEN sayfalar icin dizini gunceller
      (tam tarama yerine). Baska bir surecin commit ettigi sayfa imajlari
      zaten depoya kurulmustur (InstallPage); burada anahtar -> sayfa/slot
      eslemesi tazelenir.

      v3.32 (Sprint D): Faz 1 O(cap) -> O(delta). Ters harita (sayfa->anahtar,
      FPageKeys) sayesinde hash tablosu TARAMAZ; yalnizca degisen sayfalardaki
      girdiler silinir. FHeapPages/FOvfPages sayaclari FPageType ile guncel
      tutulur.

      GUVENLIK: degisen sayfalara ait eski girdiler ONCE silinir; DirAdd
      tekillestirmez (ayni anahtari ikinci kez ekler, FCount'u sismirir).
      Sayfa sayisi daraldiysa artik var olmayan sayfalardaki girdiler de
      temizlenir. Yinelenen anahtar (dosya bozuk) sessizce kabul edilmez. }
    procedure ReindexPages(const Pages: array of LongWord);

    { `.odb.idx` hizli yolu: dosya taze ve saglamsa dizini taramadan kurar.
      Herhangi bir uyumsuzlukta False doner ve Err nedenini yazar; cagiran
      tam tarama yapmalidir. Veri kaybi mumkun degil, yalniz acilis yavaslar. }
    function TryLoadIdx(const FileName: string; out Err: string): Boolean;

    { Dizinin o anki kopyasini `.odb.idx` olarak yazar (checkpoint sonrasi). }
    procedure SaveIdx(const FileName: string); overload;
    { v3.1: etiket (tablo satir sayimi) ozetiyle birlikte yazar. Ozet,
      dizinle AYNI LSN'de yazildigi icin tazeligi ayni dogrulamaya tabidir. }
    procedure SaveIdx(const FileName: string;
      const Tags: TVdbIdxTagArray); overload;

    { Yeni anahtar ekler. Anahtar zaten varsa False.
      P-38: PByte surumu TBytes refcount'u atlatir (toplu yazim yolu). }
    function Insert(Key: QWord; const Value: TBytes): Boolean; overload;
    function Insert(Key: QWord; Data: PByte; DataLen: Integer): Boolean; overload;
    { Var olan anahtari gunceller. Anahtar yoksa False. }
    function Update(Key: QWord; const Value: TBytes): Boolean; overload;
    function Update(Key: QWord; Data: PByte; DataLen: Integer): Boolean; overload;
    { H30: tek dizin sondalamasiyla ekle-veya-guncelle; guncellemede eski
      degeri de dondurur (ApplyBatch'in Insert+TryGet+Update uclu aramasi
      yerine). Inserted=True ise yeni anahtar eklendi, OldValue bos. }
    function PutWithOld(Key: QWord; Data: PByte; DataLen: Integer;
      out Inserted: Boolean; out OldValue: TBytes): Boolean;
    function Delete(Key: QWord): Boolean;
    { Tek dizin aramasi + tek sayfa erisimiyle eski degeri okur ve siler. }
    function DeleteWithOld(Key: QWord; out Value: TBytes): Boolean;
    function TryGet(Key: QWord; out Value: TBytes): Boolean;
    function Contains(Key: QWord): Boolean;

    { Tum kayitlari gezer (sayfa sirasi; anahtar sirasi garantisi YOK). }
    procedure ScanAll(Cb: TScanProc);
    { v3.1: satir basina deger KOPYALAMAZ (tahsis yok). }
    procedure ScanAllRaw(Cb: TScanRawProc);
    { v3.2: sayfa numarasini da veren tarama. `Skip[i] <> 0` olan sayfa HIC
      acilmaz (disk okumasindan once atlanir); `SkipCount` Skip dizisinin
      boyudur, `Skip = nil` ise budama yoktur. Kayitlar sayfa numarasi ARTAN
      sirada gelir. Cb False donerse tarama aninda kesilir. }
    procedure ScanAllRawPaged(Cb: TScanRawPageProc; Skip: PByte;
      SkipCount: Integer);

    procedure Flush(DoSync: Boolean = True);
    function Stats: TVdbHeapStats;

    property Count: Integer read FCount;
    property Store: TVDbPageStore read FStore;
    { v3.1: `.idx`'ten okunan etiket ozeti (bossa/gecersizse boş dizi). }
    property IdxTags: TVdbIdxTagArray read FIdxTags;
    property IdxTagsValid: Boolean read FIdxTagsValid;
    { Son basarisiz okumanin nedeni (tanilama icin). }
    property LastError: string read FLastErr;
  end;

{$IFDEF APPLPROF}
  { P-73 arastirma: heap icin QPC alt zamanlari (PlaceCellKV / DirGrow /
    Insert toplami). p67diag -dAPPLPROF ile okur. Windows birimi KASITLI
    cekilmez (SysUtils.DeleteFile golgeleme riski). }
  procedure HeapProfReset;
  procedure HeapProfUs(out InsUs, PlaceUs, GrowUs: Double; out N: Int64);
{$ENDIF}

implementation

{$IFDEF APPLPROF}
procedure QueryPerformanceCounter(var lpPerformanceCount: Int64);
  stdcall; external 'kernel32' name 'QueryPerformanceCounter';
function QueryPerformanceFrequency(var lpFrequency: Int64): LongBool;
  stdcall; external 'kernel32' name 'QueryPerformanceFrequency';
var
  HPQpf: Int64 = 0;
  HPIns: Int64 = 0;
  HPPlace: Int64 = 0;
  HPGrow: Int64 = 0;
  HPN: Int64 = 0;

function HPQpc: Int64; forward;

function HPQpc: Int64;
var
  c: Int64;
begin
  if HPQpf = 0 then
    QueryPerformanceFrequency(HPQpf);
  QueryPerformanceCounter(c);
  Result := c;
end;

procedure HeapProfReset;
begin
  HPIns := 0;
  HPPlace := 0;
  HPGrow := 0;
  HPN := 0;
end;

procedure HeapProfUs(out InsUs, PlaceUs, GrowUs: Double; out N: Int64);
var
  q: Double;
begin
  if HPQpf = 0 then
    QueryPerformanceFrequency(HPQpf);
  q := 1000000 / HPQpf;
  InsUs := HPIns * q;
  PlaceUs := HPPlace * q;
  GrowUs := HPGrow * q;
  N := HPN;
end;
{$ENDIF}

{ ============================================================ bellek dizini }

function TVdbHeap.DirHash(K: QWord): LongWord;
begin
  { karisim: ust ve alt 32 biti birlestir, sonra fibonacci carpimi }
  Result := LongWord((K xor (K shr 32)) and $FFFFFFFF) * LongWord(2654435761);
  Result := Result and (FCap - 1);
end;

function TVdbHeap.DirFind(K: QWord; out Idx: LongWord): Boolean;
var
  h: LongWord;
  guard: LongWord;
begin
  Result := False;
  Idx := 0;
  if FCap = 0 then Exit;
  h := DirHash(K);
  guard := 0;
  while FDir[h].Used <> 0 do
  begin
    if (FDir[h].Used = 1) and (FDir[h].Key = K) then
    begin
      Idx := h;
      Exit(True);
    end;
    h := (h + 1) and (FCap - 1);
    Inc(guard);
    if guard > FCap then
    begin
      FLastErr := Format('dizin arama dongusu (cap=%d, count=%d)', [FCap, FCount]);
      Exit(False);
    end;
  end;
end;

procedure TVdbHeap.DirGrow;
var
  oldDir: array of TDirEntry;
  oldCap: LongWord;
  i, h: LongWord;
{$IFDEF APPLPROF}
  apt: Int64;
{$ENDIF}
begin
{$IFDEF APPLPROF}
  apt := HPQpc;
{$ENDIF}
  oldDir := FDir;
  oldCap := FCap;
  if FCap = 0 then FCap := 256 else FCap := FCap * 2;
  SetLength(FDir, FCap);
  { DIKKAT: SetLength buyuturken eski baytlari KORUR. Yeni tabloda
    eski dolu isaretleri kalirsa hem yinelenen kayit olur hem de sondalama
    zinciri kapanarak sonsuz donguye girer. Bu yuzden acikca sifirla. }
  FillChar(FDir[0], FCap * SizeOf(TDirEntry), 0);
  FCount := 0;
  { F-21: mezar taslari yeniden orneklemede atilir; dolu yuva = canli. }
  FUsed := 0;
  { P-72: TERS HARITA (FPageKeys) ARTIK DOKUNULMAZ. ONCEDEN her buyumede
    silinip DirAdd uzerinden tum anahtarlarla yeniden kuruluyordu — oysa
    yeniden ornekleme anahtarin SAYFA yerini (Loc) degistirmez; haritanin
    icerdigi bilgi aynidir. 1M anahtarli buyumede ~1,6M gereksiz
    PageMapAdd + dis dizi calkantisi demekti (olculen: FEng.Insert
    0,69 us/satir'in buyuk bolumu). Yerlesim dogrudan yapilir. }
  if oldCap > 0 then
    for i := 0 to oldCap - 1 do
      if oldDir[i].Used = 1 then
      begin
        h := DirHash(oldDir[i].Key);
        while FDir[h].Used <> 0 do
          h := (h + 1) and (FCap - 1);
        FDir[h] := oldDir[i];
        Inc(FCount);
      end;
  { F-21: yeniden orneklemeden SONRA dolu yuva = canli (mezar tasi kalmadi). }
  FUsed := LongWord(FCount);
{$IFDEF APPLPROF}
  HPGrow := HPGrow + (HPQpc - apt);
{$ENDIF}
end;

procedure TVdbHeap.DirAdd(K: QWord; const L: TLoc);
var
  h: LongWord;
  guard: LongWord;
begin
  { F-21: yuk faktoru CANLI + MEZAR TASI uzerinden hesaplanir. Yalnizca
    FCount'a bakmak, silme+ekleme karisiminda diziyi doyuma goturuyordu. }
  if (FCap = 0) or ((FUsed + 1) * 4 > LongWord(FCap) * 3) then
    DirGrow;
  h := DirHash(K);
  guard := 0;
  while FDir[h].Used = 1 do
  begin
    h := (h + 1) and (FCap - 1);
    Inc(guard);
    if guard > FCap then
      raise EVdbHeap.Create(Format(
        'dizin ekleme dongusu (cap=%d, count=%d)', [FCap, FCount]));
  end;
  if FDir[h].Used = 0 then Inc(FUsed);
  FDir[h].Key := K;
  FDir[h].Loc := L;
  FDir[h].Used := 1;
  Inc(FCount);
  PageMapAdd(L.PageNo, K);
end;

function TVdbHeap.DirDel(K: QWord): Boolean;
var
  h: LongWord;
begin
  Result := False;
  if not DirFind(K, h) then Exit;
  DirDelAt(h);
  Result := True;
end;

procedure TVdbHeap.DirDelAt(Idx: LongWord);
begin
  if (Idx >= FCap) or (FDir[Idx].Used <> 1) then Exit;
  { Tombstone: silme sirasinda zinciri koparmamak icin 2 = olu. }
  PageMapRemove(FDir[Idx].Loc.PageNo, FDir[Idx].Key);
  FDir[Idx].Used := 2;
  Dec(FCount);
end;

procedure TVdbHeap.DirReset;
begin
  if FCap > 0 then
    FillChar(FDir[0], FCap * SizeOf(TDirEntry), 0);
  FCount := 0;
  FUsed := 0;
  PageMapClear;
end;

{ ---- ters harita (sayfa -> anahtar) bakimi ---- }

procedure TVdbHeap.PageMapAdd(PageNo: LongWord; K: QWord);
var
  n, cap: Integer;
begin
  if PageNo >= LongWord(Length(FPageKeys)) then
  begin
    SetLength(FPageKeys, PageNo + 64);
    SetLength(FPageKeyCount, PageNo + 64);
  end;
  n := FPageKeyCount[PageNo];
  cap := Length(FPageKeys[PageNo]);
  if n >= cap then
  begin
    { P-64: geometrik buyume — O(1) amortized. ONCEDEN her Insert'te
      SetLength(n+1) ile tam kopyalama yapiliyordu (O(n) per call). }
    if cap < 8 then cap := 8 else cap := cap * 2;
    SetLength(FPageKeys[PageNo], cap);
  end;
  FPageKeys[PageNo][n] := K;
  FPageKeyCount[PageNo] := n + 1;
end;

procedure TVdbHeap.PageMapRemove(PageNo: LongWord; K: QWord);
var
  i, n: Integer;
begin
  if PageNo >= LongWord(Length(FPageKeyCount)) then Exit;
  n := FPageKeyCount[PageNo];
  for i := 0 to n - 1 do
    if FPageKeys[PageNo][i] = K then
    begin
      FPageKeys[PageNo][i] := FPageKeys[PageNo][n - 1];
      FPageKeyCount[PageNo] := n - 1;   // P-64: dizi boyutu DEGISTIRILMEZ
      Exit;
    end;
end;

procedure TVdbHeap.PageMapClear;
begin
  SetLength(FPageKeys, 0);
  SetLength(FPageKeyCount, 0);   // P-64
  SetLength(FPageType, 0);
end;

{ ================================================================== tasma }

procedure TVdbHeap.WriteOverflow(Data: PByte; DataLen: Integer; out FirstPage: LongWord);
var
  total, nChunks, i, ofs, chunk, slot: Integer;
  pageNo, nextNo, curNo: LongWord;
  P: PVdbPage;
  cell: TBytes;
begin
  total := DataLen;
  nChunks := (total + VDB_OVF_CHUNK - 1) div VDB_OVF_CHUNK;
  if nChunks < 1 then nChunks := 1;
  nextNo := 0;
  FirstPage := 0;
  curNo := 0;
  try
    { Sondan basa yaz: her sayfa bir sonrakini bilir, tek pin yeter. }
    for i := nChunks - 1 downto 0 do
    begin
      ofs := i * VDB_OVF_CHUNK;
      chunk := total - ofs;
      if chunk > VDB_OVF_CHUNK then chunk := VDB_OVF_CHUNK;
      if chunk < 0 then chunk := 0;
      curNo := 0;
      if not FStore.AllocPage(VDB_PAGE_OVERFLOW, pageNo, P) then
        raise EVdbHeap.Create('tasma sayfasi ayrilamadi');
      curNo := pageNo;   // ayrildi, henuz zincire baglanmadi
      Inc(FOvfPages);
      if pageNo >= LongWord(Length(FPageType)) then
        SetLength(FPageType, pageNo + 64);
      FPageType[pageNo] := 2;
      SetLength(cell, 4 + chunk);
      Move(nextNo, cell[0], 4);
      if chunk > 0 then
        Move((Data + ofs)^, cell[4], chunk);
      if not PageInsertCell(P, cell[0], Length(cell), slot) then
      begin
        curNo := 0;   // Release/FreePage burada; except tekrar denemesin
        FStore.Release(pageNo, False);
        { SKILL9 (Fix 9aa): FreePage artik Boolean; ertelenen serbest
          birakma sayfa tipini degistirmez (sayfa heap sayfasi kalir). }
        if FStore.FreePage(pageNo) then
          Dec(FOvfPages);
        raise EVdbHeap.Create('tasma sayfasina sigmadi (ic hata)');
      end;
      FStore.Release(pageNo, True);
      nextNo := pageNo;
      curNo := 0;
    end;
    FirstPage := nextNo;
  except
    { R-A-3/R-A-4: yarida kalan zincir sahipsiz kalmasin; o ana kadar
      ayrilan sayfalari serbest birak. }
    try
      if curNo <> 0 then
      begin
        FStore.Release(curNo, False);
        { SKILL9 (Fix 9aa): ertelenen serbest birakma sayfa tipini degistirmez. }
        if FStore.FreePage(curNo) then
        begin
          if FOvfPages > 0 then Dec(FOvfPages);
          if curNo < LongWord(Length(FPageType)) then
            FPageType[curNo] := 0;
        end;
      end;
      if nextNo <> 0 then
        FreeOverflow(nextNo);
    except
      { Geri alma en iyi cabadir; asil istisnayi maskeleme. }
    end;
    raise;
  end;
end;

function TVdbHeap.ReadOverflow(FirstPage: LongWord; Len: Integer;
  out Value: TBytes): Boolean;
var
  pageNo, nextNo: LongWord;
  P: PVdbPage;
  d: PByte;
  dl, got, take, steps, cap: Integer;
  e: string;
begin
  Result := False;
  FLastErr := '';
  SetLength(Value, 0);
  if Len < 0 then
  begin
    { P-184: negatif uzunluk bozulmus hucre demektir; sessiz "bos deger"
      yerine acik hata — cagiran tarayici bozuklugu gorur. }
    FLastErr := Format('tasma uzunlugu gecersiz (%d)', [Len]);
    Exit;
  end;
  if Len = 0 then
  begin
    Result := True;
    Exit;
  end;
  { R2-A-4: Len bozuksa (ornegin ~2 GB) tumunu on-tahsis etmek yerine
    zincirden gercekten okunan kadar buyut; sonunda got = Len dogrulanir
    ve eksikse deger bosaltilir. }
  got := 0;
  pageNo := FirstPage;
  if pageNo = 0 then
  begin
    FLastErr := 'tasma zinciri bos (ilk sayfa 0)';
    Exit;
  end;
  steps := 0;
  while pageNo <> 0 do
  begin
    { R-A-4: dongu/cevrim korumasi - bozuk zincirde sonsuz dongu yerine
      guvenli basarisizlik. }
    Inc(steps);
    if steps > VDB_OVF_MAX_STEPS then
    begin
      FLastErr := Format('tasma zinciri cok uzun (sinir %d, sayfa %d)',
        [VDB_OVF_MAX_STEPS, pageNo]);
      Exit;
    end;
    if not FStore.GetPage(pageNo, P) then
    begin
      FLastErr := Format('tasma sayfasi %d okunamadi', [pageNo]);
      Exit;
    end;
    if not PageCheckStruct(P, e) then
    begin
      FStore.Release(pageNo, False);
      FLastErr := Format('tasma sayfasi %d yapisi bozuk: %s', [pageNo, e]);
      Exit;
    end;
    if PageTypeOf(P) <> VDB_PAGE_OVERFLOW then
    begin
      FStore.Release(pageNo, False);
      FLastErr := Format('sayfa %d tasma sayfasi degil (tip %d)',
        [pageNo, PageTypeOf(P)]);
      Exit;
    end;
    if not PageGetCell(P, 0, d, dl) then
    begin
      FStore.Release(pageNo, False);
      FLastErr := Format('tasma sayfasi %d hucre 0 yok', [pageNo]);
      Exit;
    end;
    if dl < 4 then
    begin
      FStore.Release(pageNo, False);
      FLastErr := Format('tasma sayfasi %d hucre cok kisa (%d)', [pageNo, dl]);
      Exit;
    end;
    Move(d^, nextNo, 4);
    take := dl - 4;
    { R2-A-4: sinir aritmetigi tasmasiz. got her zaman Len'i asmaz;
      once kalan miktarla sinirla, sonra toplama yap. }
    if take > Len - got then take := Len - got;
    if take > 0 then
    begin
      { Kapasiteyi ikiye katlayarak buyut (cok sayfali gercek degerlerde
        O(n^2) yeniden ayirmayi onler); Len'i asla asma. }
      if got + take > Length(Value) then
      begin
        if Length(Value) = 0 then
          SetLength(Value, got + take)
        else
        begin
          cap := Length(Value) * 2;
          if cap < got + take then cap := got + take;
          if cap > Len then cap := Len;
          SetLength(Value, cap);
        end;
      end;
      Move((d + 4)^, Value[got], take);
    end;
    Inc(got, take);
    FStore.Release(pageNo, False);
    pageNo := nextNo;
    { Istenen uzunluk doldu: kalan (varsa) zincir okunmaz. }
    if got >= Len then Break;
  end;
  Result := got = Len;
  if not Result then
  begin
    SetLength(Value, 0);
    FLastErr := Format('tasma eksik: %d/%d bayt', [got, Len]);
  end;
end;

procedure TVdbHeap.FreeOverflow(FirstPage: LongWord);
var
  pageNo, nextNo: LongWord;
  P: PVdbPage;
  d: PByte;
  dl, steps: Integer;
begin
  pageNo := FirstPage;
  steps := 0;
  while pageNo <> 0 do
  begin
    { R-A-4: dongu/cevrim korumasi - sinir asilirsa serbest birakmayi
      durdur (sonsuz dongu/veri bozulmasi yerine guvenli cikis). }
    Inc(steps);
    if steps > VDB_OVF_MAX_STEPS then Exit;
    if not FStore.GetRawPage(pageNo, P) then Exit;
    nextNo := 0;
    if PageGetCell(P, 0, d, dl) and (dl >= 4) then
      Move(d^, nextNo, 4);
    FStore.Release(pageNo, False);
    { SKILL9 (Fix 9aa): yalniz gercekten serbest birakilan sayfa icin sayac
      ve tip guncellenir; ertelenen sayfa heap sayfasi kalir. }
    if FStore.FreePage(pageNo) then
    begin
      if FOvfPages > 0 then Dec(FOvfPages);
      if pageNo < LongWord(Length(FPageType)) then
        FPageType[pageNo] := 0;
    end;
    pageNo := nextNo;
  end;
end;

{ =================================================================== hucre }

function TVdbHeap.BuildCell(Key: QWord; const Value: TBytes;
  out Cell: TBytes): Boolean;
var
  len: LongWord;
  zero: LongWord;
  need: Integer;
begin
  Result := False;
  len := Length(Value);
  zero := 0;
  if len > VDB_MAX_INLINE then
  begin
    { Tasma: hucre yalnizca anahtar + bayrakli uzunluk + ilk sayfa. }
    need := VDB_CELL_HDR + 4;
    if Length(FCellBuf) < need then SetLength(FCellBuf, need);
    Move(Key, FCellBuf[0], 8);
    len := len or VDB_OVF_FLAG;
    Move(len, FCellBuf[8], 4);
    Move(zero, FCellBuf[VDB_CELL_HDR], 4);
    SetLength(FCellBuf, need);
    Cell := FCellBuf;
    Result := True;
    Exit;
  end;
  need := VDB_CELL_HDR + Integer(len);
  if Length(FCellBuf) < need then SetLength(FCellBuf, need);
  Move(Key, FCellBuf[0], 8);
  Move(len, FCellBuf[8], 4);
  if len > 0 then
    Move(Value[0], FCellBuf[VDB_CELL_HDR], len);
  SetLength(FCellBuf, need);
  Cell := FCellBuf;
  Result := True;
end;

procedure TVdbHeap.SpaceHintAdd(PageNo: LongWord);
begin
  if (PageNo = 0) or (PageNo = FWritePage) then Exit;
  { Yiginin tepesindeyse tekrar ekleme: ayni sayfaya arka arkaya silme
    gelir, tek ipucu yeter. }
  if (FSpaceHintN > 0) and (FSpaceHints[FSpaceHintN - 1] = PageNo) then Exit;
  if FSpaceHintN >= Length(FSpaceHints) then
  begin
    if FSpaceHintN >= VDB_HEAP_SPACE_HINT_MAX then
    begin
      { Ipuclari doldu: bosalt, bir sonraki yerlesim hatasinda yeniden
        tara. Dogrulugu etkilemez; yalnizca tarama tekrarlanir. }
      FSpaceHintN := 0;
      FSpaceScanned := False;
      Exit;
    end;
    SetLength(FSpaceHints, FSpaceHintN * 2 + 64);
  end;
  FSpaceHints[FSpaceHintN] := PageNo;
  Inc(FSpaceHintN);
end;

procedure TVdbHeap.SpaceHintScan(MinFree: Integer);
var
  pno: LongWord;
  P: PVdbPage;
  magic: Word;
begin
  { Heap sayfalarindaki bosluklari topla. Yalnizca ilk yerlesim hatasinda
    cagrilir; maliyet O(sayfa sayisi) ve bir kezdir. Freelist trunk
    sayfalari VDbPage degildir — sihirli sayi ile ayirt edilir (Open ile
    ayni kural), GetPage degil GetRawPage kullanilir. }
  for pno := 1 to FStore.PageCount - 1 do
  begin
    if pno = FWritePage then Continue;
    { F-22: serbest birakilmis sayfa ipucu olamaz (bkz. PlaceCellKV P-75). }
    if (pno >= LongWord(Length(FPageType))) or (FPageType[pno] <> 1) then
      Continue;
    if not FStore.GetRawPage(pno, P) then Continue;
    try
      Move(P^[0], magic, SizeOf(magic));
      if magic <> VDB_PAGE_MAGIC then Continue;
      if PageTypeOf(P) <> VDB_PAGE_HEAP then Continue;
      if PageTotalFree(P) >= MinFree then
        SpaceHintAdd(pno);
    finally
      FStore.Release(pno, False);
    end;
  end;
end;

procedure TVdbHeap.PlaceCell(const Cell; CellLen: Integer; out L: TLoc);
var
  pageNo: LongWord;
  P: PVdbPage;
  slot: Integer;
  tries: Integer;
begin
  { Once son yazma sayfasini dene, sonra bosluk ipuclarindaki sayfalari,
    en sonunda yeni sayfa ayir. DELIK ACAN islemlerden (DELETE, boyut
    degistiren UPDATE) sonra acilan slotlar boşa gitmez; dosya sismeden
    kalisir (kabul: sisme <= %5). }
  tries := 0;
  while True do
  begin
    Inc(tries);
    if VDB_HEAP_TRACE then
    begin
      WriteLn(Format('        trace: PlaceCell tur=%d sayfa=%d hucre=%d',
        [tries, FWritePage, CellLen]));
      System.Flush(Output);
    end;
    if tries > 64 then
      raise EVdbHeap.Create(Format(
        'PlaceCell: 64 denemede yazilamadi (hucre=%d bayt, son sayfa=%d)',
        [CellLen, FWritePage]));
    if FWritePage <> 0 then
    begin
      if not FStore.GetPage(FWritePage, P) then
        raise EVdbHeap.Create('yazma sayfasi okunamadi');
      if PageInsertCell(P, Cell, CellLen, slot) then
      begin
        FStore.Release(FWritePage, True);
        L.PageNo := FWritePage;
        L.Slot := slot;
        Exit;
      end;
      FStore.Release(FWritePage, False);
    end;
    { Ipuclarindaki sayfalari dene (silme/buyutme ile acilmis delikler). }
    while FSpaceHintN > 0 do
    begin
      Dec(FSpaceHintN);
      pageNo := FSpaceHints[FSpaceHintN];
      if pageNo = FWritePage then Continue;
      { P-75: bayat ipucu korumasi (bkz. PlaceCellKV). }
      if (pageNo >= LongWord(Length(FPageType))) or
         (FPageType[pageNo] <> 1) then Continue;
      if not FStore.GetPage(pageNo, P) then Continue;
      if PageTypeOf(P) <> VDB_PAGE_HEAP then
      begin
        FStore.Release(pageNo, False);
        Continue;
      end;
      if PageInsertCell(P, Cell, CellLen, slot) then
      begin
        FStore.Release(pageNo, True);
        FWritePage := pageNo;
        L.PageNo := pageNo;
        L.Slot := slot;
        Exit;
      end;
      FStore.Release(pageNo, False);
    end;
    { Ilk yerlesim hatasinda heap'i bir kez tara; bosluklu sayfalari
      ipucuna ekle. Dolu heap'te tarama yalnizca bir kez yapilir. }
    if (not FSpaceScanned) and (FHeapPages > 0) then
    begin
      SpaceHintScan(CellLen + SizeOf(TVDbPageSlot));
      FSpaceScanned := True;
      Continue;
    end;
    if not FStore.AllocPage(VDB_PAGE_HEAP, pageNo, P) then
      raise EVdbHeap.Create('heap sayfasi ayrilamadi');
    Inc(FHeapPages);
    if pageNo >= LongWord(Length(FPageType)) then
      SetLength(FPageType, pageNo + 64);
    FPageType[pageNo] := 1;
    FWritePage := pageNo;
    FStore.Release(pageNo, True);
  end;
end;

procedure TVdbHeap.PlaceCellKV(Key: QWord; Data: PByte; DataLen: Integer;
  out L: TLoc);
{ P-37: anahtar + degeri dogrudan sayfaya yazar (FCellBuf yok).
  P-38: pointer + uzunluk alir — TBytes refcount maliyeti yok. }
var
  pageNo: LongWord;
  P: PVdbPage;
  slot: Integer;
  tries: Integer;
  widx: Integer;   // P-73: yazma sayfasinin cerceve indeksi
{$IFDEF APPLPROF}
  apt: Int64;
{$ENDIF}
begin
{$IFDEF APPLPROF}
  apt := HPQpc;
{$ENDIF}
  tries := 0;
  while True do
  begin
    Inc(tries);
    if tries > 64 then
      raise EVdbHeap.Create(Format(
        'PlaceCellKV: 64 denemede yazilamadi (deger=%d bayt, son sayfa=%d)',
        [DataLen, FWritePage]));
    if FWritePage <> 0 then
    begin
      { P-73: GetPageIdx + ReleaseIdx — Release'in FindFrame aramasi
        atlanir (satir basina bir hash aramasi eksilir). }
      if not FStore.GetPageIdx(FWritePage, P, widx) then
        raise EVdbHeap.Create('yazma sayfasi okunamadi');
      if PageInsertKV(P, Key, Data, DataLen, slot) then
      begin
        FStore.ReleaseIdx(widx, True);
        L.PageNo := FWritePage;
        L.Slot := slot;
        Exit;
      end;
      FStore.ReleaseIdx(widx, False);
    end;
    while FSpaceHintN > 0 do
    begin
      Dec(FSpaceHintN);
      pageNo := FSpaceHints[FSpaceHintN];
      if pageNo = FWritePage then Continue;
      { P-75: ipucu bayat olabilir (sayfa sonradan bosalip freelist'e
        dusmus). FPageType dogrulugu — trunk sayfayi GetPage'le okumak
        dogrulama hatasidir. }
      if (pageNo >= LongWord(Length(FPageType))) or
         (FPageType[pageNo] <> 1) then Continue;
      if not FStore.GetPage(pageNo, P) then Continue;
      if PageTypeOf(P) <> VDB_PAGE_HEAP then
      begin
        FStore.Release(pageNo, False);
        Continue;
      end;
      if PageInsertKV(P, Key, Data, DataLen, slot) then
      begin
        FStore.Release(pageNo, True);
        FWritePage := pageNo;
        L.PageNo := pageNo;
        L.Slot := slot;
        Exit;
      end;
      FStore.Release(pageNo, False);
    end;
    if (not FSpaceScanned) and (FHeapPages > 0) then
    begin
      SpaceHintScan(VDB_CELL_HDR + DataLen + SizeOf(TVDbPageSlot));
      FSpaceScanned := True;
      Continue;
    end;
    if not FStore.AllocPage(VDB_PAGE_HEAP, pageNo, P) then
      raise EVdbHeap.Create('heap sayfasi ayrilamadi');
    Inc(FHeapPages);
    if pageNo >= LongWord(Length(FPageType)) then
      SetLength(FPageType, pageNo + 64);
    FPageType[pageNo] := 1;
    FWritePage := pageNo;
    FStore.Release(pageNo, True);
  end;
{$IFDEF APPLPROF}
  HPPlace := HPPlace + (HPQpc - apt);
{$ENDIF}
end;

function TVdbHeap.ReadCellAt(const L: TLoc; out Key: QWord;
  out Value: TBytes): Boolean;
var
  P: PVdbPage;
  d: PByte;
  dl: Integer;
  len: LongWord;
  first: LongWord;
  ovf: Boolean;
begin
  Result := False;
  SetLength(Value, 0);
  if not FStore.GetPage(L.PageNo, P) then Exit;
  if not PageGetCell(P, L.Slot, d, dl) then
  begin
    FStore.Release(L.PageNo, False);
    Exit;
  end;
  if dl < VDB_CELL_HDR then
  begin
    FStore.Release(L.PageNo, False);
    Exit;
  end;
  Move(d^, Key, 8);
  Move((d + 8)^, len, 4);
  ovf := (len and VDB_OVF_FLAG) <> 0;
  len := len and VDB_LEN_MASK;
  if ovf then
  begin
    if dl < VDB_CELL_HDR + 4 then
    begin
      FStore.Release(L.PageNo, False);
      Exit;
    end;
    Move((d + VDB_CELL_HDR)^, first, 4);
    FStore.Release(L.PageNo, False);
    Result := ReadOverflow(first, len, Value);
    Exit;
  end;
  { R2-A-4: hucre uzunlugu hucre boyunu asamaz. Bozuk sayfada len'in
    ~2 GB on-tahsis ve sayfa disi Move uretmesi yerine guvenli
    basarisizlik (sessiz yanlis veri yok). }
  if len > LongWord(dl - VDB_CELL_HDR) then
  begin
    FStore.Release(L.PageNo, False);
    Exit;
  end;
  SetLength(Value, len);
  if len > 0 then
    Move((d + VDB_CELL_HDR)^, Value[0], len);
  FStore.Release(L.PageNo, False);
  Result := True;
end;

function TVdbHeap.DeleteAt(const L: TLoc; out FreedPage: Boolean): Boolean;
var
  P: PVdbPage;
  d: PByte;
  dl: Integer;
  len: LongWord;
  first: LongWord;
  empty: Boolean;
begin
  Result := False;
  FreedPage := False;
  if not FStore.GetPage(L.PageNo, P) then Exit;
  if not PageGetCell(P, L.Slot, d, dl) then
  begin
    FStore.Release(L.PageNo, False);
    Exit;
  end;
  if dl >= VDB_CELL_HDR + 4 then
  begin
    Move((d + 8)^, len, 4);
    if (len and VDB_OVF_FLAG) <> 0 then
    begin
      Move((d + VDB_CELL_HDR)^, first, 4);
      FStore.Release(L.PageNo, False);
      if first <> 0 then
        FreeOverflow(first);
      if not FStore.GetPage(L.PageNo, P) then Exit;
    end;
  end;
  if not PageDeleteCell(P, L.Slot) then
  begin
    FStore.Release(L.PageNo, False);
    Exit;
  end;
  empty := PageLiveCount(P) = 0;
  FStore.Release(L.PageNo, True);
  AfterDeleteCell(L.PageNo, empty, FreedPage);
  Result := True;
end;

procedure TVdbHeap.AfterDeleteCell(PageNo: LongWord; empty: Boolean;
  var FreedPage: Boolean);
begin
  if empty and (PageNo <> FWritePage) then
  begin
    { SKILL9 (Fix 9aa): "bos" karari bu oturumun onbellek gorunumunden
      verilir; gorunum WAL ucunun gerisindeyse depo serbest birakmayi
      ERTELER (False). O zaman sayfa heap sayfasi olarak kalir: satirlar
      korunur, yalniz yer sizar. Sayaci/tipi YALNIZ gercek serbest
      birakmada guncelle. }
    if not FStore.FreePage(PageNo) then Exit;
    if FHeapPages > 0 then Dec(FHeapPages);
    { P-75: sayfa artik heap degil. ONCEDEN FPageType guncellenmiyordu;
      sayfa freelist'e (trunk'a) dustukten sonra FSpaceHints'teki BAYAT
      ipucu yoluyla GetPage (dogrulamali) okunuyor ve "sihirli sayi bozuk:
      $4656" (trunk imzasi 'VF') hatasi veriyordu (DROP TABLE + buyuk
      batch yeniden uretilebiliyordu: dropbug mod 1). }
    if PageNo < LongWord(Length(FPageType)) then
      FPageType[PageNo] := 0;
    FreedPage := True;
  end
  else if not empty then
    { Delik acildi: sonraki yerlesim bu sayfayi doldursun. }
    SpaceHintAdd(PageNo);
end;

function TVdbHeap.InsertRaw(Key: QWord; Data: PByte; DataLen: Integer;
  out L: TLoc): Boolean;
var
  len, zero: LongWord;
  need: Integer;
  first: LongWord;
begin
  Result := False;
  len := DataLen;
  if len > VDB_MAX_INLINE then
  begin
    { Tasma: hucre yalnizca anahtar + bayrakli uzunluk + ilk sayfa.
      Bu yol nadir; FCellBuf ara tamponu kullanilir. }
    zero := 0;
    need := VDB_CELL_HDR + 4;
    if Length(FCellBuf) < need then SetLength(FCellBuf, need);
    Move(Key, FCellBuf[0], 8);
    len := len or VDB_OVF_FLAG;
    Move(len, FCellBuf[8], 4);
    Move(zero, FCellBuf[VDB_CELL_HDR], 4);
    WriteOverflow(Data, DataLen, first);
    Move(first, FCellBuf[VDB_CELL_HDR], 4);
    PlaceCell(FCellBuf[0], need, L);
  end
  else
  begin
    { P-37: anahtar + degeri dogrudan sayfaya yaz (tek kopya).
      P-38: deger PByte + uzunluk olarak gecirilir (TBytes refcount yok). }
    PlaceCellKV(Key, Data, DataLen, L);
  end;
  Result := True;
end;

{ =================================================================== genel }

constructor TVdbHeap.Create(AStore: TVDbPageStore);
begin
  inherited Create;
  if AStore = nil then
    raise EVdbHeap.Create('heap icin depo gerekli');
  FStore := AStore;
  FCap := 0;
  DirGrow;   // 256
  FCount := 0;
  FWritePage := 0;
  FHeapPages := 0;
  FOvfPages := 0;
  FSpaceHintN := 0;
  FSpaceScanned := False;
end;

procedure TVdbHeap.Open;
var
  pno, lastHeap: LongWord;
  P: PVdbPage;
  i, n: Integer;
  pgType: Byte;
  magic: Word;
  e: string;
  key: QWord;
  len: LongWord;
  d: PByte;
  dl: Integer;
  L: TLoc;
  ovf: Boolean;
  freePages: TVdbPageNoArray;
  isFree: array of Boolean;
begin
  DirReset;
  FWritePage := 0;
  FHeapPages := 0;
  FOvfPages := 0;
  lastHeap := 0;
  SetLength(FPageType, FStore.PageCount);
  { F-22: SERBEST LISTEDEKI SAYFALAR HEAP SAYFASI SAYILMAZ. Serbest
    birakilan sayfanin diskteki imaji hala gecerli bir heap sayfasidir
    (FreePage yalnizca serbest listeye yazar, sayfayi silmez). Eskiden
    acilis taramasi onu yeniden dizine ekliyor, bosluk ipucu/taramasi ile
    icine satir yaziliyor, sonra AllocPage ayni sayfayi PageInit ile
    sifirlayarak o satirlari SESSIZCE siliyordu (F-22 veri kaybi). }
  { F-22: serbest liste OKUNAMIYORSA acilisi DURDURMA. Bozulmayi
    Verify/VerifyFreeList raporlar (page_integrity I11 ve integrity_check
    IC-D1..D3 bu mesaji bekler). Serbest listeyi uygulayamadigimiz icin
    tarama eski davranisa doner; sessiz veri kaybini yine AllocPage'in
    "canli hucre tasiyan sayfa" savunmasi engeller. }
  if not FStore.CollectFreePages(freePages, e) then
    SetLength(freePages, 0);
  SetLength(isFree, FStore.PageCount);
  for i := 0 to High(freePages) do
    if freePages[i] < LongWord(Length(isFree)) then
      isFree[freePages[i]] := True;
  for pno := 1 to FStore.PageCount - 1 do
  begin
    if isFree[pno] then
      Continue;
    if not FStore.GetRawPage(pno, P) then Continue;
    try
      Move(P^[0], magic, SizeOf(magic));
      if magic <> VDB_PAGE_MAGIC then
      begin
        { Freelist trunk sayfasi olabilir; AMA yalnizca gercekten trunk ise
          atlanir. Aksi halde bozuk sayfa sessizce yok sayilirdi. }
        if FStore.IsTrunkPage(P) then
          Continue;
        raise EVdbHeap.Create(Format(
          'sayfa %d taninmiyor (ne VDbPage ne trunk) - acilis taramasi', [pno]));
      end;
      if not PageVerify(P, e) then
        raise EVdbHeap.Create(Format('sayfa %d bozuk (acilis taramasi): %s',
          [pno, e]));
      pgType := PageTypeOf(P);
      if pgType = VDB_PAGE_OVERFLOW then
      begin
        FPageType[pno] := 2;
        Inc(FOvfPages);
        Continue;
      end;
      if pgType <> VDB_PAGE_HEAP then
      begin
        FPageType[pno] := 3;
        Continue;
      end;
      FPageType[pno] := 1;
      Inc(FHeapPages);
      lastHeap := pno;
      n := PageSlotCount(P);
      for i := 0 to n - 1 do
      begin
        if not PageGetCell(P, i, d, dl) then Continue;
        if dl < VDB_CELL_HDR then
          raise EVdbHeap.Create(Format('sayfa %d slot %d: hucre cok kisa', [pno, i]));
        Move(d^, key, 8);
        Move((d + 8)^, len, 4);
        ovf := (len and VDB_OVF_FLAG) <> 0;
        if ovf and (dl < VDB_CELL_HDR + 4) then
          raise EVdbHeap.Create(Format(
            'sayfa %d slot %d: tasma isaretli ama zincir yok', [pno, i]));
        L.PageNo := pno;
        L.Slot := i;
        { Ayni anahtar iki kez: dosya bozuk. }
        if Contains(key) then
          raise EVdbHeap.Create(Format('yinelenen anahtar $%.16x (sayfa %d)',
            [key, pno]));
        DirAdd(key, L);
      end;
    finally
      FStore.Release(pno, False);
    end;
  end;
  FWritePage := lastHeap;
  FSpaceHintN := 0;
  FSpaceScanned := False;
end;

procedure TVdbHeap.ReindexPages(const Pages: array of LongWord);
var
  changed: TVdbPageNoArray;
  i, j, h, n, k: Integer;
  pno, maxHeap, fh: LongWord;
  P: PVdbPage;
  pgType, oldType, newType: Byte;
  magic: Word;
  e: string;
  key: QWord;
  len: LongWord;
  d: PByte;
  dl: Integer;
  L: TLoc;
  ovf: Boolean;

  function IsChanged(PageNo: LongWord): Boolean;
  var
    jj: Integer;
  begin
    for jj := 0 to High(changed) do
      if changed[jj] = PageNo then
        Exit(True);
    Result := False;
  end;

  procedure EnsurePageTypeLen(MinLen: LongWord);
  begin
    if LongWord(Length(FPageType)) < MinLen then
      SetLength(FPageType, MinLen + 64);
  end;

begin
  { Yalnizca gecerli sayfa numaralarini tut (meta ve tasanmis sayfa
    numaralari asagida zaten atlanir, ama kume kucuk olsun). }
  SetLength(changed, Length(Pages));
  n := 0;
  for i := 0 to High(Pages) do
  begin
    if Pages[i] = 0 then Continue;
    changed[n] := Pages[i];
    Inc(n);
  end;
  SetLength(changed, n);

  { Faz 1 — O(delta) ters harita: degisen sayfalardaki girdileri sil.
    FPageKeys[pno] o sayfadaki anahtarlari listeler; hash tablosu TARAMAZ.
    Tombstone (FUsed=2) gerekir; acik adresleme zinciri FUsed=0'da kesilir. }
  for i := 0 to High(changed) do
  begin
    pno := changed[i];
    if pno < LongWord(Length(FPageKeys)) then
    begin
      for j := 0 to FPageKeyCount[pno] - 1 do   // P-64
        if DirFind(FPageKeys[pno][j], fh) then
        begin
          FDir[fh].Used := 2;
          Dec(FCount);
        end;
      FPageKeyCount[pno] := 0;
      SetLength(FPageKeys[pno], 0);
    end;
  end;
  { Sayfa sayisi daraldiysa (normalde olmaz) artik var olmayan sayfalardaki
    girdileri de temizle. }
  for pno := FStore.PageCount to LongWord(Length(FPageKeys)) - 1 do
  begin
    for j := 0 to FPageKeyCount[pno] - 1 do   // P-64
      if DirFind(FPageKeys[pno][j], fh) then
      begin
        FDir[fh].Used := 2;
        Dec(FCount);
      end;
    FPageKeyCount[pno] := 0;
    SetLength(FPageKeys[pno], 0);
  end;

  { Faz 2 — degisen sayfalari tara, yeni girdileri ekle, sayfa tipi
    sayisini guncelle. }
  maxHeap := 0;
  for i := 0 to High(changed) do
  begin
    pno := changed[i];
    if (pno = 0) or (pno >= FStore.PageCount) then Continue;

    { Eski tip bilgisi (FHeapPages/FOvfPages guncellemesi icin). }
    EnsurePageTypeLen(pno + 1);
    oldType := FPageType[pno];

    if not FStore.GetRawPage(pno, P) then Continue;
    try
      Move(P^[0], magic, SizeOf(magic));
      if magic <> VDB_PAGE_MAGIC then
      begin
        if FStore.IsTrunkPage(P) then Continue;
        raise EVdbHeap.Create(Format(
          'sayfa %d taninmiyor (reindex) - delta tazeleme', [pno]));
      end;
      if not PageVerify(P, e) then
        raise EVdbHeap.Create(Format(
          'sayfa %d bozuk (reindex): %s', [pno, e]));
      pgType := PageTypeOf(P);

      { Yeni tip belirle ve sayaclari guncelle. }
      if pgType = VDB_PAGE_HEAP then newType := 1
      else if pgType = VDB_PAGE_OVERFLOW then newType := 2
      else newType := 3;
      if (oldType = 1) and (newType <> 1) then Dec(FHeapPages);
      if (oldType <> 1) and (newType = 1) then Inc(FHeapPages);
      if (oldType = 2) and (newType <> 2) then Dec(FOvfPages);
      if (oldType <> 2) and (newType = 2) then Inc(FOvfPages);
      FPageType[pno] := newType;

      if pgType <> VDB_PAGE_HEAP then Continue;
      if pno > maxHeap then maxHeap := pno;
      k := PageSlotCount(P);
      for h := 0 to k - 1 do
      begin
        if not PageGetCell(P, h, d, dl) then Continue;
        if dl < VDB_CELL_HDR then
          raise EVdbHeap.Create(Format('sayfa %d slot %d: hucre cok kisa',
            [pno, h]));
        Move(d^, key, 8);
        Move((d + 8)^, len, 4);
        ovf := (len and VDB_OVF_FLAG) <> 0;
        if ovf and (dl < VDB_CELL_HDR + 4) then
          raise EVdbHeap.Create(Format(
            'sayfa %d slot %d: tasma isaretli ama zincir yok', [pno, h]));
        L.PageNo := pno;
        L.Slot := h;
        if Contains(key) then
          raise EVdbHeap.Create(Format(
            'yinelenen anahtar $%.16x (sayfa %d, reindex)', [key, pno]));
        DirAdd(key, L);
      end;
    finally
      FStore.Release(pno, False);
    end;
  end;

  { Faz 3 — yazma sayfasi ve turetilmis durum.
    FWritePage degismemisse gecerlidir (o sayfaya dokunulmadi). Degistiyse
    artik HEAP olmayabilir -> yalnizca degisen sayfalar arasindaki en son
    HEAP sayfasi ya da 0 (PlaceCell yeni sayfa ayirir). }
  if IsChanged(FWritePage) or (FWritePage >= FStore.PageCount) then
    FWritePage := maxHeap;
  FSpaceHintN := 0;
  FSpaceScanned := False;
  FIdxTagsValid := False;
end;

function TVdbHeap.TryLoadIdx(const FileName: string; out Err: string): Boolean;
var
  entries: TVdbIdxEntryArray;
  tags: TVdbIdxTagArray;
  hdr: TVdbIdxHeader;
  { DIKKAT: Integer olmali. LongWord iken `for i := 0 to High(entries)`
    ifadesinde High(bos dizi) = -1, isaretsiz tipe cevrilince $FFFFFFFF olur
    ve BOS veritabaninda (idx'te 0 kayit) dongu 4 milyar kez donup erisim
    ihlali verir. Bos v3 dosyasi yeniden ACILAMIYORDU (2026-10-25). }
  i: Integer;
  L: TLoc;
  P: PVdbPage;
  size: Int64;
begin
  Result := False;
  FIdxTagsValid := False;
  SetLength(FIdxTags, 0);
  if not VDbIdxLoadEx(FileName, entries, hdr, tags, Err) then
    Exit;
  size := Int64(FStore.PageCount) * VDB_PAGE_SIZE;
  if hdr.DbLSN <> FStore.LSN then
  begin
    Err := Format('idx bayat (idx LSN=%d, veri LSN=%d)',
      [hdr.DbLSN, FStore.LSN]);
    Exit;
  end;
  if hdr.DbPageCount <> FStore.PageCount then
  begin
    Err := Format('idx sayfa sayisi uyusmuyor (idx=%d, veri=%d)',
      [hdr.DbPageCount, FStore.PageCount]);
    Exit;
  end;
  if hdr.DbSize <> size then
  begin
    Err := Format('idx dosya boyu uyusmuyor (idx=%d, veri=%d)',
      [hdr.DbSize, size]);
    Exit;
  end;
  for i := 0 to High(entries) do
    if (entries[i].PageNo = 0) or (entries[i].PageNo >= FStore.PageCount) then
    begin
      Err := Format('idx kaydi gecersiz sayfa %d', [entries[i].PageNo]);
      Exit;
    end;

  DirReset;
  for i := 0 to High(entries) do
  begin
    L.PageNo := entries[i].PageNo;
    L.Slot := entries[i].Slot;
    DirAdd(entries[i].Key, L);   // FCount'u da artirir
  end;
  { Yazma sayfasi: en son ayrilan sayfa heap ise oradan devam et. }
  FWritePage := 0;
  if FStore.PageCount > 1 then
    if FStore.GetRawPage(FStore.PageCount - 1, P) then
    begin
      if PageTypeOf(P) = VDB_PAGE_HEAP then
        FWritePage := FStore.PageCount - 1;
      FStore.Release(FStore.PageCount - 1, False);
    end;
  FSpaceHintN := 0;
  FSpaceScanned := False;
  Move(hdr.Reserved[0], FHeapPages, 4);
  Move(hdr.Reserved[4], FOvfPages, 4);
  { v3.1: etiket ozeti. Bos ozet yalnizca bos veritabaninda guvenilirdir. }
  FIdxTags := tags;
  FIdxTagsValid := (Length(tags) > 0) or (hdr.Count = 0);
  Result := True;
end;

procedure TVdbHeap.SaveIdx(const FileName: string);
var
  empty: TVdbIdxTagArray;
begin
  SetLength(empty, 0);
  SaveIdx(FileName, empty);
end;

procedure TVdbHeap.SaveIdx(const FileName: string;
  const Tags: TVdbIdxTagArray);
var
  entries: TVdbIdxEntryArray;
  i, n: LongWord;
begin
  n := 0;
  SetLength(entries, FCount);
  for i := 0 to FCap - 1 do
    if FDir[i].Used = 1 then
    begin
      entries[n].Key := FDir[i].Key;
      entries[n].PageNo := FDir[i].Loc.PageNo;
      entries[n].Slot := FDir[i].Loc.Slot;
      entries[n].Pad := 0;
      Inc(n);
    end;
  SetLength(entries, n);
  VDbIdxSaveEx(FileName, entries, Tags, FStore.LSN, FStore.PageCount,
    Int64(FStore.PageCount) * VDB_PAGE_SIZE, FHeapPages, FOvfPages);
end;

function TVdbHeap.Insert(Key: QWord; const Value: TBytes): Boolean;
begin
  if Length(Value) > 0 then
    Result := Insert(Key, @Value[0], Length(Value))
  else
    Result := Insert(Key, nil, 0);
end;

function TVdbHeap.Insert(Key: QWord; Data: PByte; DataLen: Integer): Boolean;
var
  L: TLoc;
  h: LongWord;
  guard: LongWord;
  slot: LongWord;
  found: Boolean;
  saturated: Boolean;
  retry: Integer;
{$IFDEF APPLPROF}
  apt: Int64;
{$ENDIF}
begin
{$IFDEF APPLPROF}
  apt := HPQpc;
{$ENDIF}
  Result := False;
  { P-27: tek geciste varlik denetimi + bos slot bulma.
    ONCEDEN: Contains (DirFind) + DirAdd = 2 hash aramasi.
    SIMDI: tek sondalama — anahtar varsa False, yoksa slot hazir.
    F-21: buyume karari mezar taslari dahil DOLU YUVA sayisina gore verilir.
    Dizi doyarsa (tum yuvalar Used<>0; mezar taslari canli sayaci sismedigi
    icin eskiden buraya geliniyordu) sessizce False donmek YERINE diziyi
    buyutup yeniden denenir: mezar taslari boylece temizlenir. }
  retry := 0;
  repeat
    Inc(retry);
    if (FCap = 0) or ((FUsed + 1) * 4 > LongWord(FCap) * 3) then
      DirGrow;
    h := DirHash(Key);
    guard := 0;
    slot := 0;
    found := False;
    saturated := False;
    while FDir[h].Used <> 0 do
    begin
      if (FDir[h].Used = 1) and (FDir[h].Key = Key) then
      begin
        Exit;                       // anahtar zaten var
      end;
      if (not found) and (FDir[h].Used = 2) then
      begin
        slot := h;                  // tombstone — yeniden kullanilabilir
        found := True;
      end;
      h := (h + 1) and (FCap - 1);
      Inc(guard);
      if guard > FCap then
      begin
        saturated := True;          // bos yuva yok
        Break;
      end;
    end;
    if saturated then Continue;     // bir sonraki turda DirGrow
    if not found then slot := h;    // ilk bos yuva
    if FDir[slot].Used = 0 then Inc(FUsed);
    if not InsertRaw(Key, Data, DataLen, L) then
    begin
      { Yerlesim istisna atarsa (disk dolu) yuva sayaci geri alinir. }
      if FDir[slot].Used = 0 then Dec(FUsed);
      Exit;
    end;
    FDir[slot].Key := Key;
    FDir[slot].Loc := L;
    FDir[slot].Used := 1;
    Inc(FCount);
    PageMapAdd(L.PageNo, Key);
    Result := True;
    Break;
  until retry > 2;
  if not Result then
    raise EVdbHeap.Create(Format(
      'dizin doydu: buyutmeden sonra yuva bulunamadi (cap=%d, count=%d, dolu=%d)',
      [FCap, FCount, FUsed]));
{$IFDEF APPLPROF}
  HPIns := HPIns + (HPQpc - apt);
  Inc(HPN);
{$ENDIF}
end;

function TVdbHeap.Update(Key: QWord; const Value: TBytes): Boolean;
begin
  if Length(Value) > 0 then
    Result := Update(Key, @Value[0], Length(Value))
  else
    Result := Update(Key, nil, 0);
end;

function TVdbHeap.Update(Key: QWord; Data: PByte; DataLen: Integer): Boolean;
var
  idx: LongWord;
  L: TLoc;
  P: PVdbPage;
  d: PByte;
  dl: Integer;
  len: LongWord;
  oldVal: TBytes;
  inPlace, freed: Boolean;
begin
  Result := False;
  if not DirFind(Key, idx) then Exit;
  L := FDir[idx].Loc;

  { Ayni uzunlukta ve tasma yoksa YERINDE yaz: slot ve sayfa degismez,
    yeni hucre ayrilmaz. En sik guncelleme yolu budur. }
  if FStore.GetPage(L.PageNo, P) then
  begin
    inPlace := False;
    if PageGetCell(P, L.Slot, d, dl) and (dl >= VDB_CELL_HDR) then
    begin
      Move((d + 8)^, len, 4);
      { R2-A-4: yerinde yazmadan once hucrenin gercek kapasitesini de
        dogrula; bozuk len sayfa disina yazmaya yol acmaz. }
      if ((len and VDB_OVF_FLAG) = 0) and (Integer(len) = DataLen) and
         (DataLen <= dl - VDB_CELL_HDR) then
      begin
        if DataLen > 0 then
          Move(Data^, (d + VDB_CELL_HDR)^, DataLen);
        inPlace := True;
      end;
    end;
    FStore.Release(L.PageNo, inPlace);
    if inPlace then Exit(True);
  end;

  { Farkli boyut / tasma siniri degisti: eski degeri sakla, sil, ekle.
    Ekleme basarisiz olursa eski deger geri konur (veri kaybi yok). }
  if not ReadCellAt(L, Key, oldVal) then Exit;
  if not DeleteAt(L, freed) then Exit;
  DirDel(Key);
  { P-184: InsertRaw ISTISNA atarsa (disk dolu, depo hatasi) eski deger de
    kayboluyordu — False yolundaki geri yukleme hic denenmiyordu. Ayni
    geri yukleme simdi istisna yolunda da yapilir ve orijinal istisna
    aynen yukseltilir. }
  try
    if not InsertRaw(Key, Data, DataLen, L) then
    begin
      RestoreOld(Key, oldVal);
      Exit(False);
    end;
  except
    RestoreOld(Key, oldVal);
    raise;
  end;
  DirAdd(Key, L);
  Result := True;
end;

{ P-184: Update'in geri yukleme adimi — tek yerden tanimla (False ve
  istisna yollari ayni davranir). Geri yuklemenin kendi hatasi, zaten
  bozulmus sayfanin altindan orijinal hatayi ezmesin diye yutulur. }
function TVdbHeap.PutWithOld(Key: QWord; Data: PByte; DataLen: Integer;
  out Inserted: Boolean; out OldValue: TBytes): Boolean;
var
  L: TLoc;
  h, guard, slot, idxFound: LongWord;
  found, saturated, existsFound: Boolean;
  retry: Integer;
  P: PVdbPage;
  d: PByte;
  dl: Integer;
  len: LongWord;
  inPlace, freed: Boolean;
begin
  Result := False;
  Inserted := False;
  SetLength(OldValue, 0);
  retry := 0;
  repeat
    Inc(retry);
    if (FCap = 0) or ((FUsed + 1) * 4 > LongWord(FCap) * 3) then
      DirGrow;
    h := DirHash(Key);
    guard := 0;
    slot := 0;
    found := False;
    saturated := False;
    existsFound := False;
    idxFound := 0;
    while FDir[h].Used <> 0 do
    begin
      if (FDir[h].Used = 1) and (FDir[h].Key = Key) then
      begin
        idxFound := h;
        existsFound := True;
        Break;
      end;
      if (not found) and (FDir[h].Used = 2) then
      begin
        slot := h;
        found := True;
      end;
      h := (h + 1) and (FCap - 1);
      Inc(guard);
      if guard > FCap then
      begin
        saturated := True;
        Break;
      end;
    end;
    if saturated then Continue;
    if existsFound then
    begin
      { Var olan anahtar: yerinde yaz ya da eskiyi saklayip sil+ekle. }
      L := FDir[idxFound].Loc;
      if FStore.GetPage(L.PageNo, P) then
      begin
        inPlace := False;
        if PageGetCell(P, L.Slot, d, dl) and (dl >= VDB_CELL_HDR) then
        begin
          Move((d + 8)^, len, 4);
          if ((len and VDB_OVF_FLAG) = 0) and (Integer(len) = DataLen) and
             (DataLen <= dl - VDB_CELL_HDR) then
          begin
            if DataLen > 0 then
            begin
              SetLength(OldValue, DataLen);
              Move((d + VDB_CELL_HDR)^, OldValue[0], DataLen);
              Move(Data^, (d + VDB_CELL_HDR)^, DataLen);
            end;
            inPlace := True;
          end;
        end;
        FStore.Release(L.PageNo, inPlace);
        if inPlace then Exit(True);
      end;
      if not ReadCellAt(L, Key, OldValue) then Exit;
      if not DeleteAt(L, freed) then Exit;
      DirDelAt(idxFound);
      try
        if not InsertRaw(Key, Data, DataLen, L) then
        begin
          RestoreOld(Key, OldValue);
          Exit(False);
        end;
      except
        RestoreOld(Key, OldValue);
        raise;
      end;
      DirAdd(Key, L);
      Exit(True);
    end;
    if not found then slot := h;
    if FDir[slot].Used = 0 then Inc(FUsed);
    if not InsertRaw(Key, Data, DataLen, L) then
    begin
      if FDir[slot].Used = 0 then Dec(FUsed);
      Exit;
    end;
    FDir[slot].Key := Key;
    FDir[slot].Loc := L;
    FDir[slot].Used := 1;
    Inc(FCount);
    PageMapAdd(L.PageNo, Key);
    Inserted := True;
    Result := True;
    Break;
  until retry > 2;
  if not Result then
    raise EVdbHeap.Create(Format(
      'dizin doydu: buyutmeden sonra yuva bulunamadi (cap=%d, count=%d, dolu=%d)',
      [FCap, FCount, FUsed]));
end;

procedure TVdbHeap.RestoreOld(Key: QWord; const oldVal: TBytes);
var
  L: TLoc;
begin
  try
    if Length(oldVal) > 0 then
    begin
      if InsertRaw(Key, @oldVal[0], Length(oldVal), L) then
        DirAdd(Key, L);
    end
    else if InsertRaw(Key, nil, 0, L) then
      DirAdd(Key, L);
  except
    { en iyi cub: orijinal hata/sonuc daha degerli }
  end;
end;

function TVdbHeap.Delete(Key: QWord): Boolean;
var
  idx: LongWord;
  L: TLoc;
  freed: Boolean;
begin
  Result := False;
  if not DirFind(Key, idx) then Exit;
  L := FDir[idx].Loc;
  if not DeleteAt(L, freed) then Exit;
  DirDelAt(idx);
  Result := True;
end;

function TVdbHeap.DeleteWithOld(Key: QWord; out Value: TBytes): Boolean;
var
  idx: LongWord;
  L: TLoc;
  P: PVdbPage;
  d: PByte;
  dl: Integer;
  len: LongWord;
  k: QWord;
  empty: Boolean;
  freed: Boolean;
begin
  Result := False;
  SetLength(Value, 0);
  if not DirFind(Key, idx) then Exit;
  L := FDir[idx].Loc;
  if not FStore.GetPage(L.PageNo, P) then Exit;
  if not PageGetCell(P, L.Slot, d, dl) then
  begin
    FStore.Release(L.PageNo, False);
    Exit;
  end;
  if dl < VDB_CELL_HDR then
  begin
    FStore.Release(L.PageNo, False);
    Exit;
  end;
  Move(d^, k, 8);
  if k <> Key then
  begin
    FStore.Release(L.PageNo, False);
    Exit;
  end;
  Move((d + 8)^, len, 4);
  if (len and VDB_OVF_FLAG) <> 0 then
  begin
    { Tasma deger: okuma ve silme ayri sayfa erisimleri gerektirir. }
    FStore.Release(L.PageNo, False);
    if not TryGet(Key, Value) then Exit;
    if not Delete(Key) then
    begin
      SetLength(Value, 0);
      Exit;
    end;
    Exit(True);
  end;
  if len > LongWord(dl - VDB_CELL_HDR) then
  begin
    FStore.Release(L.PageNo, False);
    Exit;
  end;
  SetLength(Value, len);
  if len > 0 then
    Move((d + VDB_CELL_HDR)^, Value[0], len);
  if not PageDeleteCell(P, L.Slot) then
  begin
    FStore.Release(L.PageNo, False);
    SetLength(Value, 0);
    Exit;
  end;
  empty := PageLiveCount(P) = 0;
  FStore.Release(L.PageNo, True);
  DirDelAt(idx);
  AfterDeleteCell(L.PageNo, empty, freed);
  Result := True;
end;

function TVdbHeap.TryGet(Key: QWord; out Value: TBytes): Boolean;
var
  idx: LongWord;
  k: QWord;
  P: PVdbPage;
  d: PByte;
  dl: Integer;
  len: LongWord;
  first: LongWord;
  released: Boolean;
begin
  Result := False;
  SetLength(Value, 0);
  if not DirFind(Key, idx) then Exit;
  if not FStore.GetPage(FDir[idx].Loc.PageNo, P) then Exit;
  released := False;
  if not PageGetCell(P, FDir[idx].Loc.Slot, d, dl) then
  begin
    FStore.Release(FDir[idx].Loc.PageNo, False);
    Exit;
  end;
  if dl < VDB_CELL_HDR then
  begin
    FStore.Release(FDir[idx].Loc.PageNo, False);
    Exit;
  end;
  Move(d^, k, 8);
  if k <> Key then
  begin
    FStore.Release(FDir[idx].Loc.PageNo, False);
    Exit;   { bayat dizin kaydi }
  end;
  Move((d + 8)^, len, 4);
  if (len and VDB_OVF_FLAG) <> 0 then
  begin
    len := len and VDB_LEN_MASK;
    if dl >= VDB_CELL_HDR + 4 then
    begin
      Move((d + VDB_CELL_HDR)^, first, 4);
      FStore.Release(FDir[idx].Loc.PageNo, False);
      released := True;
      Result := ReadOverflow(first, len, Value);
    end;
    if not released then
      FStore.Release(FDir[idx].Loc.PageNo, False);
    Exit;
  end;
  { R2-A-4: ayni hucre-boyu sinir denetimi (bkz. ReadCellAt). }
  if len > LongWord(dl - VDB_CELL_HDR) then
  begin
    FStore.Release(FDir[idx].Loc.PageNo, False);
    Exit;
  end;
  SetLength(Value, len);
  if len > 0 then
    Move((d + VDB_CELL_HDR)^, Value[0], len);
  FStore.Release(FDir[idx].Loc.PageNo, False);
  Result := True;
end;

function TVdbHeap.Contains(Key: QWord): Boolean;
var
  idx: LongWord;
begin
  Result := DirFind(Key, idx);
end;

procedure TVdbHeap.ScanAll(Cb: TScanProc);
var
  pno: LongWord;
  P: PVdbPage;
  i, n, j: Integer;
  magic: Word;
  key: QWord;
  len: LongWord;
  d: PByte;
  dl: Integer;
  ogKey: array of QWord;
  ogOvf: array of LongWord;
  ogLen: array of Integer;
  v: TBytes;
begin
  if not Assigned(Cb) then Exit;
  for pno := 1 to FStore.PageCount - 1 do
  begin
    SetLength(ogKey, 0);
    SetLength(ogOvf, 0);
    SetLength(ogLen, 0);
    if not FStore.GetRawPage(pno, P) then Continue;
    try
      Move(P^[0], magic, SizeOf(magic));
      if magic <> VDB_PAGE_MAGIC then Continue;
      if PageTypeOf(P) <> VDB_PAGE_HEAP then Continue;
      n := PageSlotCount(P);
      for i := 0 to n - 1 do
      begin
        if not PageGetCell(P, i, d, dl) then Continue;
        if dl < VDB_CELL_HDR then Continue;
        Move(d^, key, 8);
        Move((d + 8)^, len, 4);
        if (len and VDB_OVF_FLAG) <> 0 then
        begin
          if dl < VDB_CELL_HDR + 4 then Continue;
          { Tasma okumasi kendi pinlerini alir; sayfayi biraktiktan
            sonra islenecek. }
          j := Length(ogKey);
          SetLength(ogKey, j + 1);
          SetLength(ogOvf, j + 1);
          SetLength(ogLen, j + 1);
          ogKey[j] := key;
          ogLen[j] := Integer(len and VDB_LEN_MASK);
          Move((d + VDB_CELL_HDR)^, ogOvf[j], 4);
          Continue;
        end;
        { R2-A-4: bozuk len sayfa disi okumaya yol acmaz. }
        if len > LongWord(dl - VDB_CELL_HDR) then Continue;
        SetLength(v, len);
        if len > 0 then
          Move((d + VDB_CELL_HDR)^, v[0], len);
        Cb(key, v);
      end;
    finally
      FStore.Release(pno, False);
    end;
    for j := 0 to High(ogKey) do
      if ReadOverflow(ogOvf[j], ogLen[j], v) then
        Cb(ogKey[j], v);
  end;
end;

procedure TVdbHeap.ScanAllRaw(Cb: TScanRawProc);
var
  pno: LongWord;
  P: PVdbPage;
  i, n, j: Integer;
  magic: Word;
  key: QWord;
  len: LongWord;
  d: PByte;
  dl: Integer;
  ogKey: array of QWord;
  ogOvf: array of LongWord;
  ogLen: array of Integer;
  v: TBytes;
begin
  if not Assigned(Cb) then Exit;
  for pno := 1 to FStore.PageCount - 1 do
  begin
    SetLength(ogKey, 0);
    SetLength(ogOvf, 0);
    SetLength(ogLen, 0);
    if not FStore.GetRawPage(pno, P) then Continue;
    try
      Move(P^[0], magic, SizeOf(magic));
      if magic <> VDB_PAGE_MAGIC then Continue;
      if PageTypeOf(P) <> VDB_PAGE_HEAP then Continue;
      n := PageSlotCount(P);
      for i := 0 to n - 1 do
      begin
        if not PageGetCell(P, i, d, dl) then Continue;
        if dl < VDB_CELL_HDR then Continue;
        Move(d^, key, 8);
        Move((d + 8)^, len, 4);
        if (len and VDB_OVF_FLAG) <> 0 then
        begin
          if dl < VDB_CELL_HDR + 4 then Continue;
          j := Length(ogKey);
          SetLength(ogKey, j + 1);
          SetLength(ogOvf, j + 1);
          SetLength(ogLen, j + 1);
          ogKey[j] := key;
          ogLen[j] := Integer(len and VDB_LEN_MASK);
          Move((d + VDB_CELL_HDR)^, ogOvf[j], 4);
          Continue;
        end;
        { Sayfa bu dongu boyunca PINLI: isaretci dogrudan sayfa icindeki
          hucreye bakar, kopya/tahsis YOK. }
        { R2-A-4: isaretci+uzunluk callback'e verilmeden once hucre
          boyu denetlenir; bozuk len sayfa disina tasmaz. }
        if len > LongWord(dl - VDB_CELL_HDR) then Continue;
        Cb(key, d + VDB_CELL_HDR, Integer(len));
      end;
    finally
      FStore.Release(pno, False);
    end;
    for j := 0 to High(ogKey) do
      if ReadOverflow(ogOvf[j], ogLen[j], v) then
      begin
        if Length(v) > 0 then Cb(ogKey[j], @v[0], Length(v))
        else Cb(ogKey[j], nil, 0);
      end;
  end;
end;

procedure TVdbHeap.ScanAllRawPaged(Cb: TScanRawPageProc; Skip: PByte;
  SkipCount: Integer);
var
  first, last, total, pno: LongWord;
  P: PVdbPage;
  i, n, j: Integer;
  magic: Word;
  key: QWord;
  len: LongWord;
  d: PByte;
  dl: Integer;
  ogKey: array of QWord;
  ogOvf: array of LongWord;
  ogLen: array of Integer;
  v: TBytes;
  aborted: Boolean;
begin
  if not Assigned(Cb) then Exit;
  aborted := False;
  total := FStore.PageCount;
  if total = 0 then Exit;
  { P-177: sayfa araligi pencerelere bolunur. Her pencere basinda eksik
    sayfalarin HAM baytlari isci parcaciklarinda on-okunur; ardindan
    GetRawPage bunlari seri olarak tuketir. Erken cikista (istisna/iptal)
    yalniz o pencere bosa gitmis olur. }
  first := 1;
  while first <= total - 1 do
  begin
    last := first + VDB_PF_WINDOW - 1;
    if last > total - 1 then last := total - 1;
    FStore.PrefetchWindow(first, last, Skip, SkipCount);
    try
  for pno := first to last do
  begin
    { Budama: sayfa hic ACILMAZ (WCACHE/disk erisimi yok). }
    if (Skip <> nil) and (pno < LongWord(SkipCount)) and (Skip[pno] <> 0) then
      Continue;
    SetLength(ogKey, 0);
    SetLength(ogOvf, 0);
    SetLength(ogLen, 0);
    if not FStore.GetRawPage(pno, P) then Continue;
    try
      Move(P^[0], magic, SizeOf(magic));
      if magic <> VDB_PAGE_MAGIC then Continue;
      if PageTypeOf(P) <> VDB_PAGE_HEAP then Continue;
      n := PageSlotCount(P);
      for i := 0 to n - 1 do
      begin
        if not PageGetCell(P, i, d, dl) then Continue;
        if dl < VDB_CELL_HDR then Continue;
        Move(d^, key, 8);
        Move((d + 8)^, len, 4);
        if (len and VDB_OVF_FLAG) <> 0 then
        begin
          if dl < VDB_CELL_HDR + 4 then Continue;
          j := Length(ogKey);
          SetLength(ogKey, j + 1);
          SetLength(ogOvf, j + 1);
          SetLength(ogLen, j + 1);
          ogKey[j] := key;
          ogLen[j] := Integer(len and VDB_LEN_MASK);
          Move((d + VDB_CELL_HDR)^, ogOvf[j], 4);
          Continue;
        end;
        { R2-A-4: bkz. ScanAllRaw. }
        if len > LongWord(dl - VDB_CELL_HDR) then Continue;
        if not Cb(key, d + VDB_CELL_HDR, Integer(len), pno) then
        begin
          aborted := True;
          Break;
        end;
      end;
    finally
      FStore.Release(pno, False);
    end;
    if aborted then Break;
    for j := 0 to High(ogKey) do
      if ReadOverflow(ogOvf[j], ogLen[j], v) then
      begin
        if Length(v) > 0 then
        begin
          if not Cb(ogKey[j], @v[0], Length(v), pno) then
          begin
            aborted := True;
            Break;
          end;
        end
        else if not Cb(ogKey[j], nil, 0, pno) then
        begin
          aborted := True;
          Break;
        end;
      end;
    if aborted then Break;
  end;
    finally
      FStore.PrefetchEnd;
    end;
    if aborted then Break;
    first := last + 1;
  end;
end;

procedure TVdbHeap.Flush(DoSync: Boolean);
begin
  FStore.Flush(DoSync);
end;

function TVdbHeap.Stats: TVdbHeapStats;
begin
  Result.Keys := FCount;
  Result.HeapPages := FHeapPages;
  Result.OverflowPages := FOvfPages;
  Result.DirCapacity := FCap;
  if FCap > 0 then
    Result.DirLoad := FCount / FCap
  else
    Result.DirLoad := 0;
  if FCount > 0 then
    Result.BytesPerKey := FStore.Stats.FileBytes / FCount
  else
    Result.BytesPerKey := 0;
end;

end.
