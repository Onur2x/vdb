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
  SysUtils, VDbBackendApi, VDbPage, VDbPageStore, VDbIdxFile;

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

  { SKILL25: toplu heap islemlerinde gecici (FPage,Slot) girdisi. Kalici
    calisma dizisi olarak yeniden kullanilir; ikinci cagrida tahsis/sifirlama
    ve sayfa hatasi yok. }
  TBatchHeapItem = record
    DirIdx: LongWord;
    FPage: LongWord;
    Slot: Word;
    CallerIdx: Integer;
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
    { SKILL31 §3: dizin icin negatif Bloom filtresi. Anahtar eklenirken
      bitler kapatilir; silme temizlemez (yalniz yanlis pozitif -> normal
      DirFind). Boyut FCap'e gore 16 bit/yuva; dizin buyuyunce yeniden kurulur. }
    FBloom: array of LongWord;
    FBloomWMask: LongWord;
    { SKILL31 §3: True = bazi anahtarlarin Bloom bitleri bilerek atlandi
      (KnownNew toplu ekleme); yanlis negatif uretmemek icin BloomHas bu
      durumda True doner ve normal DirFind'e duser. DirGrow/BloomPrepare
      dizini bastan kurunca temizlenir. }
    FBloomDirty: Boolean;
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
    FBatchItems: array of TBatchHeapItem;
    { SKILL25: toplu aramada anahtarlari dizin kovasina gore siralar;
      FDir uzerindeki rastgele erisimler ardisik hale gelir. }
    FBatchOrder: array of LongWord;
    FBatchTmp: array of LongWord;
    FBatchHash: array of LongWord;
    FBatchStart: array of LongWord;
    FBatchDir: array of LongWord;
    FBatchPage: array of LongWord;
    FBatchSlot: array of Word;
    FBatchFound: array of Boolean;
    { SKILL27 P2: isaret gerekmeyen aramalarda (GetFlat/PutWithOld/Patch)
      tek paketli (sayfa<<16 | slot)+1 hedef dizisi; 4 ayri rastgele
      dizi yazimi yerine 1 yazim. 0 = bulunamadi. }
    FBatchHit: array of QWord;
    { SKILL27 P2: ipucu tutmayan anahtarlarin cagiran indeksleri (koklu
      dizi; cagri basina tahsis yok). }
    FBatchMissIdx: array of Integer;
    FBatchOrderN: Integer;
    { SKILL27 P3: tam ipucu yolu FBatchItems'i dogrudan doldururken
      sayfa/slot sirasini ve yinelenen (sayfa,slot) olup olmadigini
      izler; BatchDeleteWithOldEx ayri tarama/siralama yapmaz. }
    FBatchOrdered: Boolean;
    FBatchHasDup: Boolean;
    { SKILL27 P3: toplu silmede gercekten silinen hucrelerin dizin mezar
      taslari (dirIdx + anahtar) hucre dongusunde toplanir; ayri caller
      dizisi/rastgele Keys erisimi yok. Isaretleme dongusu siralamasiz
      calisir ve FDir erisimlerini 28 oge ileriden prefetch eder. }
    FBatchMarkDir: array of LongWord;
    FBatchMarkKey: array of QWord;
    { SKILL31 §3: BatchPutWithOld kova yolu calisma dizileri; cagri basina
      buyuk dizileri yeniden tahsis etmemek icin heap uzerinde saklanir. }
    FBatchPutA: array of LongWord;
    FBatchPutA2: array of LongWord;
    FBatchPutIdx: array of Integer;
    FBatchPutCnt: array of Integer;
    procedure PrepareBatchOrder(const Keys: array of QWord);
    function BatchDirFind(const Keys: array of QWord;
      ARecordMarks: Boolean = False): Integer;
    function BatchDirFindEx(const Keys: array of QWord;
      ARecordMarks: Boolean; const HintPages: array of LongWord;
      const HintSlots: array of Integer;
      const HintDirs: array of LongWord): Integer;
    procedure BatchDeleteWithOldEx(const Keys: array of QWord;
      var Deleted: array of Boolean; var OldBuf: TBytes;
      var OldUsed: Integer; var OldOffs: array of Integer;
      var OldLens: array of Integer; const HintPages: array of LongWord;
      const HintSlots: array of Integer; const HintDirs: array of LongWord);
    function DirHash(K: QWord): LongWord;
    procedure BloomPrepare;
    procedure BloomClear;
    procedure BloomAdd(K: QWord); inline;
    function BloomHas(K: QWord): Boolean; inline;
    function DirFind(K: QWord; out Idx: LongWord): Boolean;
    procedure DirGrow;
    procedure DirEnsureCapacity(ALiveAdd: Integer);
    procedure DirAdd(K: QWord; const L: TLoc);
    function DirDel(K: QWord): Boolean;
    procedure DirDelAt(Idx: LongWord);
    procedure DirReset;
    procedure PageMapAdd(PageNo: LongWord; K: QWord);
    procedure PageMapAddRange(PageNo: LongWord; const Keys: array of QWord;
      AStart, ACount: Integer);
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
    { SKILL25: page-local toplu islemler. Cagiran ayni anahtari tekrar
      etmemelidir; tekrar varsa guvenli satir-satir yola dusulur.
      Semantik tek satirlik Get/DeleteWithOld/PutWithOld ile birebir ayni:
      silme/guncelleme eski degeri dondurur, sayfa bosalirsa freelist'e
      ayni kurallarla verilir, DirDelAt/PageMapAdd korunur. }
    procedure BatchGetFlat(const Keys: array of QWord; var Buf: TBytes;
      var Offs: array of Integer; var Lens: array of Integer;
      var HintPages: array of LongWord; var HintSlots: array of Integer);
    { SKILL27 P2: BatchGetFlat + satir yamasi tek gecis. Degisen satirlarin
      yeni imajlari Buf'a, ipuclari HintPages/HintSlots'a yazilir; degismeyen
      satirlarda Lens=-1 kalir. PatchFn False donerse Ok=False (motor
      DEGISTIRILMEZ; cagiran yavas yola duser). }
    procedure BatchPatchGetFlat(const Keys: array of QWord;
      const InPages: array of LongWord; const InSlots: array of Integer;
      PatchFn: TVdbRowPatchFunc; ColIdx: Integer; SetMode: Boolean;
      Op: Char; Operand: Int64; var Buf: TBytes;
      var Offs: array of Integer; var Lens: array of Integer;
      var HintPages: array of LongWord; var HintSlots: array of Integer;
      out Changed: Integer; out Ok: Boolean);
    { SKILL27 P2: anahtarlarin (sayfa, slot) konumlarini toplu bulur;
      bulunmayanlar Page=0/Slot=-1 kalir. }
    procedure BatchLocate(const Keys: array of QWord;
      var Pages: array of LongWord; var Slots: array of Integer);
    procedure BatchLocateDir(const Keys: array of QWord;
      var Pages: array of LongWord; var Slots: array of Integer;
      var Dirs: array of LongWord);
    procedure BatchDeleteWithOld(const Keys: array of QWord;
      var Deleted: array of Boolean; var OldBuf: TBytes;
      var OldUsed: Integer; var OldOffs: array of Integer;
      var OldLens: array of Integer);
    procedure BatchDeleteWithOldHinted(const Keys: array of QWord;
      var Deleted: array of Boolean; var OldBuf: TBytes;
      var OldUsed: Integer; var OldOffs: array of Integer;
      var OldLens: array of Integer; const HintPages: array of LongWord;
      const HintSlots: array of Integer; const HintDirs: array of LongWord);
    procedure BatchPutWithOld(const Keys: array of QWord;
      const DataPtrs: array of PByte; const DataLens: array of Integer;
      var Done: array of Boolean; var Inserted: array of Boolean;
      var OldBuf: TBytes; var OldUsed: Integer;
      var OldOffs: array of Integer; var OldLens: array of Integer;
      var HintPages: array of LongWord; var HintSlots: array of Integer;
      var HintDirs: array of LongWord; const KnownNew: Boolean = False);
    function TryGet(Key: QWord; out Value: TBytes): Boolean;
    function Contains(Key: QWord): Boolean;
    { SKILL31 §3: toplu varlik kontrolu; yalniz False bayraklari doldurur
      (FlatSet'te bulunanlar True kalir). Semantik Contains ile ayni. }
    procedure ContainsMissing(const Keys: array of QWord;
      var Flags: array of Boolean; Count: Integer);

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

{ SKILL27 P3: dizin mezar tasi isaretlemesi sirali indeksler uzerinde
  seyrek FDir erisimi yapar; ilerideki girdileri onceden getirmek
  bellek gecikmesini gizler. Talimat hatasi uretmez (destek yoksa NOP). }
procedure PrefetchDirPtr(P: Pointer); inline;
begin
{$IF defined(CPUX86)}
  asm
    mov eax, P
    prefetchnta [eax]
  end;
{$ENDIF}
end;

procedure SortBatchHeapItems(var A: array of TBatchHeapItem; ACount: Integer);
{ SKILL28 P1: eski karsilastirmali QSort 100K ogede ~15 ms tutuyordu ve
  BatchPatchGetFlat + BatchPutWithOld icinde iki kez calisiyordu. Kararli
  radix (16-bit basamaklar, anahtar = (FPage shl 16) or Slot): O(n), ayri
  bir karsilastirma yok; esit (sayfa, slot) icin CallerIdx sirasi korunur.
  Kucuk N'de (ornek 10K tabloda 1000 satir) 65536'lik sayim dizisini 3 kez
  sifirlamak QSort'tan pahali; esik altinda karsilastirmali QSort kalir. }
  procedure QSort(L, R: Integer);
  var
    qi, qj: Integer;
    qp, qt: TBatchHeapItem;
    function Less(const X, Y: TBatchHeapItem): Boolean; inline;
    begin
      if X.FPage <> Y.FPage then Exit(X.FPage < Y.FPage);
      if X.Slot <> Y.Slot then Exit(X.Slot < Y.Slot);
      Result := X.CallerIdx < Y.CallerIdx;
    end;
  begin
    while L < R do
    begin
      qi := L;
      qj := R;
      qp := A[(L + R) shr 1];
      repeat
        while Less(A[qi], qp) do Inc(qi);
        while Less(qp, A[qj]) do Dec(qj);
        if qi <= qj then
        begin
          qt := A[qi];
          A[qi] := A[qj];
          A[qj] := qt;
          Inc(qi);
          Dec(qj);
        end;
      until qi > qj;
      if qj - L < R - qi then
      begin
        if L < qj then QSort(L, qj);
        L := qi;
      end
      else
      begin
        if qi < R then QSort(qi, R);
        R := qj;
      end;
    end;
  end;
var
  tmp: array of TBatchHeapItem;
  cnt: array of Integer;
  i, pass, b, sum, c: Integer;
  key: QWord;
begin
  if ACount > Length(A) then ACount := Length(A);
  if ACount <= 1 then Exit;
  if ACount < 8192 then
  begin
    QSort(0, ACount - 1);
    Exit;
  end;
  SetLength(tmp, ACount);
  SetLength(cnt, 65536);
  for pass := 0 to 2 do
  begin
    for i := 0 to 65535 do cnt[i] := 0;
    for i := 0 to ACount - 1 do
    begin
      key := (QWord(A[i].FPage) shl 16) or QWord(A[i].Slot);
      b := Integer((key shr (pass * 16)) and $FFFF);
      Inc(cnt[b]);
    end;
    sum := 0;
    for i := 0 to 65535 do
    begin
      c := cnt[i];
      cnt[i] := sum;
      Inc(sum, c);
    end;
    if (pass and 1) = 0 then
    begin
      for i := 0 to ACount - 1 do
      begin
        key := (QWord(A[i].FPage) shl 16) or QWord(A[i].Slot);
        b := Integer((key shr (pass * 16)) and $FFFF);
        tmp[cnt[b]] := A[i];
        Inc(cnt[b]);
      end;
    end
    else
    begin
      for i := 0 to ACount - 1 do
      begin
        key := (QWord(tmp[i].FPage) shl 16) or QWord(tmp[i].Slot);
        b := Integer((key shr (pass * 16)) and $FFFF);
        A[cnt[b]] := tmp[i];
        Inc(cnt[b]);
      end;
    end;
  end;
  { pass 2 (cift) sonucu tmp'de: A'ya geri kopyala }
  Move(tmp[0], A[0], ACount * SizeOf(TBatchHeapItem));
end;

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

procedure TVdbHeap.PrepareBatchOrder(const Keys: array of QWord);
const
  RBITS = 9;
  RMASK = (1 shl RBITS) - 1;
var
  n, i, cap, bits, passes, p, shift, d: Integer;
  sum, t, pos, h, idx: LongWord;
  src, dst: PLongWord;
  cnt: array[0..RMASK + 1] of LongWord;
begin
  FBatchOrderN := 0;
  n := Length(Keys);
  cap := Integer(FCap);
  if (n < 128) or (cap < 64) then Exit;
  if Length(FBatchOrder) < n then SetLength(FBatchOrder, n);
  if Length(FBatchTmp) < n then SetLength(FBatchTmp, n);
  if Length(FBatchHash) < n then SetLength(FBatchHash, n);
  { FDir adres sirasina gore (hash'in alt bitleri) 9 bitlik tabanli radix
    siralamasi: O(passes*(n+512)); 18 bitlik kapasite (100K+ satir) icin
    2 gecis yeter; eski tam-cap sayim dizisi her partide yuz binlerce bos
    goz geziyordu. SKILL27 P2: hash bir kez hesaplanir, gecislerde yeniden
    hesaplanmaz. }
  for i := 0 to n - 1 do
    FBatchHash[i] := LongWord((Keys[i] xor (Keys[i] shr 32)) and $FFFFFFFF) *
      LongWord(2654435761);
  bits := 0;
  while (bits < 32) and ((LongWord(1) shl bits) < FCap) do Inc(bits);
  passes := (bits + RBITS - 1) div RBITS;
  if passes < 1 then passes := 1;
  for i := 0 to n - 1 do FBatchOrder[i] := LongWord(i);
  src := @FBatchOrder[0];
  dst := @FBatchTmp[0];
  for p := 0 to passes - 1 do
  begin
    shift := p * RBITS;
    FillChar(cnt[0], SizeOf(cnt), 0);
    for i := 0 to n - 1 do
    begin
      idx := src[i];
      h := FBatchHash[idx];
      d := Integer((h shr shift) and RMASK);
      Inc(cnt[d + 1]);
    end;
    sum := 0;
    for d := 0 to RMASK do
    begin
      t := cnt[d + 1];
      Inc(sum, t);
      cnt[d + 1] := sum;
    end;
    for i := 0 to n - 1 do
    begin
      idx := src[i];
      h := FBatchHash[idx];
      d := Integer((h shr shift) and RMASK);
      pos := cnt[d];
      dst[pos] := idx;
      Inc(cnt[d]);
    end;
    if src = @FBatchOrder[0] then
    begin
      src := @FBatchTmp[0];
      dst := @FBatchOrder[0];
    end
    else
    begin
      src := @FBatchOrder[0];
      dst := @FBatchTmp[0];
    end;
  end;
  if src <> @FBatchOrder[0] then
    for i := 0 to n - 1 do FBatchOrder[i] := src[i];
  FBatchOrderN := n;
end;

function TVdbHeap.BatchDirFind(const Keys: array of QWord;
  ARecordMarks: Boolean): Integer;
begin
  Result := BatchDirFindEx(Keys, ARecordMarks, [], [], []);
end;

function TVdbHeap.BatchDirFindEx(const Keys: array of QWord;
  ARecordMarks: Boolean; const HintPages: array of LongWord;
  const HintSlots: array of Integer;
  const HintDirs: array of LongWord): Integer;
const
  LANES = 32;
var
  n, i, j, cnt, l, activeCount: Integer;
  didx, h, guard, hdi: LongWord;
  hintOK, hintHit: Boolean;
  k, hv: QWord;
  found: Boolean;
  laneCaller: array[0..LANES - 1] of Integer;
  laneH, laneGuard: array[0..LANES - 1] of LongWord;
  laneKey: array[0..LANES - 1] of QWord;
  laneActive, laneFound: array[0..LANES - 1] of Byte;
  laneDidx, lanePage: array[0..LANES - 1] of LongWord;
  laneSlot: array[0..LANES - 1] of Integer;
  laneEntry: array[0..LANES - 1] of TDirEntry;
{$IFDEF APPLPROF}
  pHintHit, pHintMiss, pProbe: Integer;
{$ENDIF}
begin
{$IFDEF APPLPROF}
  pHintHit := 0; pHintMiss := 0; pProbe := 0;
{$ENDIF}
  n := Length(Keys);
  FBatchOrdered := False;
  FBatchHasDup := False;
  hintOK := (n > 0) and (Length(HintDirs) >= n) and
    (Length(HintPages) >= n) and (Length(HintSlots) >= n);
  if Length(FBatchItems) < n then SetLength(FBatchItems, n);
  { SKILL27 P3: TUM anahtarlar icin gecerli ipucu varsa radix siralama ve
    32-seritli kova taramasi atlanir; dizi erisimleri sirali kalir.
    Sayfa/hucre ve mezar tasi dogrulamasi silme sirasinda yapilir. }
  if hintOK then
  begin
    hintHit := True;
    if ARecordMarks then
    begin
      j := 0;
      k := 0;
      FBatchOrdered := True;
      for i := 0 to n - 1 do
      begin
        didx := HintDirs[i];
        if (didx = 0) or (didx - 1 >= FCap) or
           (HintPages[i] = 0) or (HintSlots[i] < 0) then
        begin
          hintHit := False;
          FBatchOrdered := False;
          FBatchHasDup := False;
          Break;
        end;
        if i > 0 then
        begin
          if (HintPages[i] < j) or
             ((HintPages[i] = j) and (HintSlots[i] < k)) then
            FBatchOrdered := False;
          if (HintPages[i] = j) and (HintSlots[i] = k) then
            FBatchHasDup := True;
        end;
        j := Integer(HintPages[i]);
        k := HintSlots[i];
        FBatchItems[i].DirIdx := didx - 1;
        FBatchItems[i].FPage := HintPages[i];
        FBatchItems[i].Slot := HintSlots[i];
        FBatchItems[i].CallerIdx := i;
      end;
      if hintHit then Exit(n);
    end
    else
    begin
      hintHit := True;
      for i := 0 to n - 1 do
        if (HintDirs[i] = 0) or (HintDirs[i] - 1 >= FCap) or
           (HintPages[i] = 0) or (HintSlots[i] < 0) then
        begin
          hintHit := False;
          Break;
        end;
      if hintHit then
      begin
        if Length(FBatchHit) < n then SetLength(FBatchHit, n);
        for i := 0 to n - 1 do
        begin
          FBatchHit[i] := ((QWord(HintPages[i]) shl 16) or
            QWord(HintSlots[i] and $FFFF)) + 1;
          FBatchItems[i].DirIdx := 0;
          FBatchItems[i].FPage := HintPages[i];
          FBatchItems[i].Slot := HintSlots[i];
          FBatchItems[i].CallerIdx := i;
        end;
        Exit(n);
      end;
    end;
  end;
  PrepareBatchOrder(Keys);
  if ARecordMarks then
  begin
    if Length(FBatchDir) < n then
    begin
      SetLength(FBatchDir, n);
      SetLength(FBatchPage, n);
      SetLength(FBatchSlot, n);
      SetLength(FBatchFound, n);
    end;
    if n > 0 then FillChar(FBatchFound[0], n * SizeOf(Boolean), 0);
  end;
  if FBatchOrderN = n then
  begin
    if not ARecordMarks then
    begin
      if Length(FBatchHit) < n then SetLength(FBatchHit, n);
      FillChar(FBatchHit[0], n * SizeOf(QWord), 0);
    end;
    j := 0;
    while j < n do
    begin
      activeCount := 0;
      for l := 0 to LANES - 1 do
      begin
        laneActive[l] := 0;
        laneFound[l] := 0;
        laneDidx[l] := 0;
        lanePage[l] := 0;
        laneSlot[l] := -1;
        if j + l < n then
        begin
          i := Integer(FBatchOrder[j + l]);
          laneCaller[l] := i;
          k := Keys[i];
          laneKey[l] := k;
          hintHit := False;
          { SKILL27 P3: PkOrd ipucu dogruysa FDir rastgele okumasi
            yapilmaz; sayfa/hucre anahtar dogrulamasi silme dongusunde,
            mezar tasi anahtar dogrulamasi isaretleme dongusunde yapilir.
            Tutmayan ipucu silme dongusunde anahtar aramasiyla kurtarilir. }
          if hintOK and (HintDirs[i] <> 0) then
          begin
            hdi := HintDirs[i] - 1;
            if (hdi < FCap) and (HintPages[i] <> 0) and (HintSlots[i] >= 0) then
            begin
              hintHit := True;
              laneFound[l] := 1;
              laneDidx[l] := hdi;
              lanePage[l] := HintPages[i];
              laneSlot[l] := HintSlots[i];
            end;
{$IFDEF APPLPROF}
            if hintHit then Inc(pHintHit) else Inc(pHintMiss);
{$ENDIF}
          end;
          if (not hintHit) and (FCap <> 0) then
          begin
{$IFDEF APPLPROF}
            Inc(pProbe);
{$ENDIF}
            h := FBatchHash[i];
            laneH[l] := h and (FCap - 1);
            laneGuard[l] := 0;
            laneActive[l] := 1;
            Inc(activeCount);
          end;
        end;
      end;
      while activeCount > 0 do
      begin
        for l := 0 to LANES - 1 do
          if laneActive[l] <> 0 then
            laneEntry[l] := FDir[laneH[l]];
        for l := 0 to LANES - 1 do
          if laneActive[l] <> 0 then
          begin
            if laneEntry[l].Used = 0 then
            begin
              laneActive[l] := 0;
              Dec(activeCount);
            end
            else if (laneEntry[l].Used = 1) and
                    (laneEntry[l].Key = laneKey[l]) then
            begin
              laneFound[l] := 1;
              laneDidx[l] := laneH[l];
              lanePage[l] := laneEntry[l].Loc.PageNo;
              laneSlot[l] := laneEntry[l].Loc.Slot;
              laneActive[l] := 0;
              Dec(activeCount);
            end
            else
            begin
              laneH[l] := (laneH[l] + 1) and (FCap - 1);
              Inc(laneGuard[l]);
              if laneGuard[l] > FCap then
              begin
                FLastErr := Format('dizin arama dongusu (cap=%d, count=%d)',
                  [FCap, FCount]);
                laneActive[l] := 0;
                Dec(activeCount);
              end;
            end;
          end;
      end;
      for l := 0 to LANES - 1 do
        if (j + l < n) and (laneFound[l] <> 0) then
        begin
          i := laneCaller[l];
          if ARecordMarks then
          begin
            FBatchFound[i] := True;
            FBatchDir[i] := laneDidx[l];
            FBatchPage[i] := lanePage[l];
            FBatchSlot[i] := laneSlot[l];
          end
          else
            FBatchHit[i] := ((QWord(lanePage[l]) shl 16) or
              QWord(laneSlot[l] and $FFFF)) + 1;
        end;
      Inc(j, LANES);
    end;
    cnt := 0;
    if ARecordMarks then
    begin
      for i := 0 to n - 1 do
        if FBatchFound[i] then
        begin
          FBatchItems[cnt].DirIdx := FBatchDir[i];
          FBatchItems[cnt].FPage := FBatchPage[i];
          FBatchItems[cnt].Slot := FBatchSlot[i];
          FBatchItems[cnt].CallerIdx := i;
          Inc(cnt);
        end;
    end
    else
    begin
      for i := 0 to n - 1 do
      begin
        hv := FBatchHit[i];
        if hv <> 0 then
        begin
          Dec(hv);
          FBatchItems[cnt].DirIdx := 0;
          FBatchItems[cnt].FPage := LongWord(hv shr 16);
          FBatchItems[cnt].Slot := Word(hv and $FFFF);
          FBatchItems[cnt].CallerIdx := i;
          Inc(cnt);
        end;
      end;
    end;
    Exit(cnt);
  end;
  cnt := 0;
  for i := 0 to n - 1 do
  begin
    k := Keys[i];
    found := False;
    didx := 0;
    if hintOK and (HintDirs[i] <> 0) then
    begin
      hdi := HintDirs[i] - 1;
      if (hdi < FCap) and (HintPages[i] <> 0) and (HintSlots[i] >= 0) then
      begin
        didx := hdi;
        found := True;
      end;
    end;
    if (not found) and (FCap <> 0) then
    begin
      h := LongWord((k xor (k shr 32)) and $FFFFFFFF) * LongWord(2654435761);
      h := h and (FCap - 1);
      guard := 0;
      while FDir[h].Used <> 0 do
      begin
        if (FDir[h].Used = 1) and (FDir[h].Key = k) then
        begin
          didx := h;
          found := True;
          Break;
        end;
        h := (h + 1) and (FCap - 1);
        Inc(guard);
        if guard > FCap then
        begin
          FLastErr := Format('dizin arama dongusu (cap=%d, count=%d)', [FCap, FCount]);
          Break;
        end;
      end;
    end;
    if found then
    begin
      FBatchItems[cnt].DirIdx := didx;
      FBatchItems[cnt].FPage := FDir[didx].Loc.PageNo;
      FBatchItems[cnt].Slot := FDir[didx].Loc.Slot;
      FBatchItems[cnt].CallerIdx := i;
      Inc(cnt);
      if ARecordMarks then
      begin
        FBatchFound[i] := True;
        FBatchDir[i] := didx;
        FBatchPage[i] := FDir[didx].Loc.PageNo;
        FBatchSlot[i] := FDir[didx].Loc.Slot;
      end;
    end;
  end;
  Result := cnt;
end;

procedure TVdbHeap.BatchLocate(const Keys: array of QWord;
  var Pages: array of LongWord; var Slots: array of Integer);
var
  n, i, cnt: Integer;
begin
  n := Length(Keys);
  for i := 0 to n - 1 do
  begin
    if i <= High(Pages) then Pages[i] := 0;
    if i <= High(Slots) then Slots[i] := -1;
  end;
  if n = 0 then Exit;
  cnt := BatchDirFind(Keys, True);
  if cnt = 0 then Exit;
  for i := 0 to n - 1 do
    if FBatchFound[i] then
    begin
      if i <= High(Pages) then Pages[i] := FBatchPage[i];
      if i <= High(Slots) then Slots[i] := Integer(FBatchSlot[i]);
    end;
end;

procedure TVdbHeap.BatchLocateDir(const Keys: array of QWord;
  var Pages: array of LongWord; var Slots: array of Integer;
  var Dirs: array of LongWord);
var
  n, i, cnt: Integer;
begin
  n := Length(Keys);
  for i := 0 to n - 1 do
  begin
    if i <= High(Pages) then Pages[i] := 0;
    if i <= High(Slots) then Slots[i] := -1;
    if i <= High(Dirs) then Dirs[i] := 0;
  end;
  if n = 0 then Exit;
  cnt := BatchDirFind(Keys, True);
  if cnt = 0 then Exit;
  for i := 0 to n - 1 do
    if FBatchFound[i] then
    begin
      if i <= High(Pages) then Pages[i] := FBatchPage[i];
      if i <= High(Slots) then Slots[i] := Integer(FBatchSlot[i]);
      if i <= High(Dirs) then Dirs[i] := FBatchDir[i] + 1;
    end;
end;

function TVdbHeap.DirHash(K: QWord): LongWord;
begin
  { karisim: ust ve alt 32 biti birlestir, sonra fibonacci carpimi }
  Result := LongWord((K xor (K shr 32)) and $FFFFFFFF) * LongWord(2654435761);
  Result := Result and (FCap - 1);
end;

procedure TVdbHeap.BloomPrepare;
begin
  FBloomDirty := False;
  if FCap < 1024 then
  begin
    SetLength(FBloom, 0);
    FBloomWMask := 0;
    Exit;
  end;
  { FCap her zaman 2'nin kuvveti; 8 bit/yuva = FCap/4 adet 32-bit kelime.
    16 bit/yuva (16MB @ 8M kapasite) rastgele erisimde belirgin cache
    kacisi yaratiyordu; 8 bit/yuva yanlis-pozitif orani kabul edilebilir
    tutar ve tabloyu yarilar. }
  SetLength(FBloom, FCap shr 2);
  FillChar(FBloom[0], Length(FBloom) * SizeOf(LongWord), 0);
  FBloomWMask := LongWord(Length(FBloom) - 1);
end;

procedure TVdbHeap.BloomClear;
begin
  FBloomDirty := False;
  if Length(FBloom) > 0 then
    FillChar(FBloom[0], Length(FBloom) * SizeOf(LongWord), 0);
end;

procedure TVdbHeap.BloomAdd(K: QWord); inline;
var
  a, b: LongWord;
begin
  if (Length(FBloom) = 0) or (FBloomWMask = 0) then Exit;
  a := LongWord((K xor (K shr 32)) and $FFFFFFFF) * LongWord($9E3779B1);
  b := LongWord(((K shr 17) xor (K shr 49)) and $FFFFFFFF) * LongWord($85EBCA77);
  FBloom[a and FBloomWMask] :=
    FBloom[a and FBloomWMask] or (LongWord(1) shl (a shr 27));
  FBloom[b and FBloomWMask] :=
    FBloom[b and FBloomWMask] or (LongWord(1) shl (b shr 27));
end;

function TVdbHeap.BloomHas(K: QWord): Boolean; inline;
var
  a, b: LongWord;
begin
  if (Length(FBloom) = 0) or (FBloomWMask = 0) or FBloomDirty then Exit(True);
  a := LongWord((K xor (K shr 32)) and $FFFFFFFF) * LongWord($9E3779B1);
  b := LongWord(((K shr 17) xor (K shr 49)) and $FFFFFFFF) * LongWord($85EBCA77);
  if (FBloom[a and FBloomWMask] and (LongWord(1) shl (a shr 27))) = 0 then
    Exit(False);
  Result := (FBloom[b and FBloomWMask] and (LongWord(1) shl (b shr 27))) <> 0;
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
  BloomPrepare;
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
        BloomAdd(oldDir[i].Key);
        Inc(FCount);
      end;
  { F-21: yeniden orneklemeden SONRA dolu yuva = canli (mezar tasi kalmadi). }
  FUsed := LongWord(FCount);
{$IFDEF APPLPROF}
  HPGrow := HPGrow + (HPQpc - apt);
{$ENDIF}
end;

procedure TVdbHeap.DirEnsureCapacity(ALiveAdd: Integer);
var
  oldDir: array of TDirEntry;
  oldCap, newCap, i, h: LongWord;
begin
  if ALiveAdd <= 0 then Exit;
  newCap := FCap;
  if newCap = 0 then newCap := 256;
  { Canli + mezar tasi toplami uzerinden hesapla; buyume olursa mezar
    taslari atilir, FUsed = FCount olur. Doygunluk siniri %75. }
  while (Int64(FUsed) + ALiveAdd) * 4 > Int64(newCap) * 3 do
  begin
    if newCap > LongWord($40000000) then
      raise EVdbHeap.Create(Format('dizin kapasitesi asimi (cap=%d, add=%d)', [newCap, ALiveAdd]));
    newCap := newCap * 2;
  end;
  if newCap <= FCap then Exit;
  oldDir := FDir;
  oldCap := FCap;
  FCap := newCap;
  SetLength(FDir, FCap);
  FillChar(FDir[0], FCap * SizeOf(TDirEntry), 0);
  FCount := 0;
  FUsed := 0;
  BloomPrepare;
  if oldCap > 0 then
    for i := 0 to oldCap - 1 do
      if oldDir[i].Used = 1 then
      begin
        h := DirHash(oldDir[i].Key);
        while FDir[h].Used <> 0 do
          h := (h + 1) and (FCap - 1);
        FDir[h] := oldDir[i];
        BloomAdd(oldDir[i].Key);
        Inc(FCount);
      end;
  FUsed := LongWord(FCount);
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
  BloomAdd(K);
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
  if (FCap >= 1024) and (Length(FBloom) <> LongInt(FCap shr 2)) then
    BloomPrepare
  else
    BloomClear;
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

procedure TVdbHeap.PageMapAddRange(PageNo: LongWord; const Keys: array of QWord;
  AStart, ACount: Integer);
var
  n, cap, need: Integer;
begin
  if ACount <= 0 then Exit;
  if PageNo >= LongWord(Length(FPageKeys)) then
  begin
    SetLength(FPageKeys, PageNo + 64);
    SetLength(FPageKeyCount, PageNo + 64);
  end;
  n := FPageKeyCount[PageNo];
  need := n + ACount;
  cap := Length(FPageKeys[PageNo]);
  if need > cap then
  begin
    if cap < 8 then cap := 8;
    while cap < need do cap := cap * 2;
    SetLength(FPageKeys[PageNo], cap);
  end;
  Move(PQWord(@Keys[AStart])^, FPageKeys[PageNo][n], ACount * SizeOf(QWord));
  FPageKeyCount[PageNo] := need;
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
        try
          if Length(Value) = 0 then
            SetLength(Value, got + take)
          else
          begin
            cap := Length(Value) * 2;
            if cap < got + take then cap := got + take;
            if cap > Len then cap := Len;
            SetLength(Value, cap);
          end;
        except
          FStore.Release(pageNo, False);
          raise;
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
    { SKILL28 P0/Q5: AllocPage P'yi pinli dondurur; SetLength(FPageType)
      OOM'unda pin sizmamali (checkpoint pinli sayfada patliyordu). }
    try
      Inc(FHeapPages);
      if pageNo >= LongWord(Length(FPageType)) then
        SetLength(FPageType, pageNo + 64);
      FPageType[pageNo] := 1;
      FWritePage := pageNo;
    finally
      FStore.Release(pageNo, True);
    end;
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
    try
      Inc(FHeapPages);
      if pageNo >= LongWord(Length(FPageType)) then
        SetLength(FPageType, pageNo + 64);
      FPageType[pageNo] := 1;
      FWritePage := pageNo;
    finally
      FStore.Release(pageNo, True);
    end;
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
  try
    SetLength(Value, len);
  except
    FStore.Release(L.PageNo, False);
    raise;
  end;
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
    BloomAdd(Key);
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
  len, newLenField: LongWord;
  oldVal: TBytes;
  inPlace, freed: Boolean;
begin
  Result := False;
  if not DirFind(Key, idx) then Exit;
  L := FDir[idx].Loc;

  { SKILL25: hucre kapasitesi (slot.Len - baslik) yeterliyse ve tasma yoksa
    YERINDE yaz: ayni boyut, kucultme ve kapasite icindeki buyume slot ve
    sayfa degistirmez, yeni hucre ayrilmaz; slot.Len kapasite olarak kalir. }
  if FStore.GetPage(L.PageNo, P) then
  begin
    inPlace := False;
    if PageGetCell(P, L.Slot, d, dl) and (dl >= VDB_CELL_HDR) then
    begin
      Move((d + 8)^, len, 4);
      { R2-A-4: yerinde yazmadan once hucrenin gercek kapasitesini de
        dogrula; bozuk len sayfa disina yazmaya yol acmaz. }
      if ((len and VDB_OVF_FLAG) = 0) and
         (Integer(len) <= dl - VDB_CELL_HDR) and
         (DataLen <= dl - VDB_CELL_HDR) then
      begin
        if DataLen > 0 then
          Move(Data^, (d + VDB_CELL_HDR)^, DataLen);
        newLenField := LongWord(DataLen);
        Move(newLenField, (d + 8)^, 4);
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
  len, newLenField: LongWord;
  oldLen: Integer;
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
        { SKILL28 P0/Q5: SetLength(OldValue) OOM'unda sayfa pinli kalmamali. }
        try
          if PageGetCell(P, L.Slot, d, dl) and (dl >= VDB_CELL_HDR) then
          begin
            Move((d + 8)^, len, 4);
            if ((len and VDB_OVF_FLAG) = 0) and
               (Integer(len) <= dl - VDB_CELL_HDR) and
               (DataLen <= dl - VDB_CELL_HDR) then
            begin
              oldLen := Integer(len);
              if oldLen > 0 then
              begin
                SetLength(OldValue, oldLen);
                Move((d + VDB_CELL_HDR)^, OldValue[0], oldLen);
              end;
              if DataLen > 0 then
                Move(Data^, (d + VDB_CELL_HDR)^, DataLen);
              newLenField := LongWord(DataLen);
              Move(newLenField, (d + 8)^, 4);
              inPlace := True;
            end;
          end;
        finally
          FStore.Release(L.PageNo, inPlace);
        end;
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
    BloomAdd(Key);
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
  try
    SetLength(Value, len);
  except
    FStore.Release(L.PageNo, False);
    raise;
  end;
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

procedure TVdbHeap.BatchGetFlat(const Keys: array of QWord; var Buf: TBytes;
  var Offs: array of Integer; var Lens: array of Integer;
  var HintPages: array of LongWord; var HintSlots: array of Integer);
var
  n, i, j, m, k, cnt, dl, total, ovfN, ln, ci, fidx: Integer;
  didx: LongWord;
  P: PVdbPage;
  d: PByte;
  ck: QWord;
  len, first, pno: LongWord;
  ovfFirst: array of LongWord;
  ovfLen: array of Integer;
  ovfCaller: array of Integer;
  v: TBytes;
begin
  n := Length(Keys);
  for i := 0 to n - 1 do
  begin
    if i <= High(Offs) then Offs[i] := 0;
    if i <= High(Lens) then Lens[i] := -1;
    if i <= High(HintPages) then HintPages[i] := 0;
    if i <= High(HintSlots) then HintSlots[i] := -1;
  end;
  if n = 0 then Exit;
  cnt := BatchDirFind(Keys);
  if cnt = 0 then Exit;
  if cnt > 1 then
  begin
    m := 1;
    while (m < cnt) and
          ((FBatchItems[m].FPage > FBatchItems[m - 1].FPage) or
           ((FBatchItems[m].FPage = FBatchItems[m - 1].FPage) and
            (FBatchItems[m].Slot >= FBatchItems[m - 1].Slot))) do Inc(m);
    if m < cnt then SortBatchHeapItems(FBatchItems, cnt);
  end;
  total := 0;
  ovfN := 0;
  ovfFirst := nil;
  ovfLen := nil;
  ovfCaller := nil;
  i := 0;
  while i < cnt do
  begin
    pno := FBatchItems[i].FPage;
    k := i;
    while (k < cnt) and (FBatchItems[k].FPage = pno) do Inc(k);
    if FStore.GetPageIdx(pno, P, fidx) then
    begin
      { SKILL28 P0/Q5: Buf/ovf dizilerinin SetLength'i OOM firlatirsa
        sayfa pinli kalmamali (checkpoint sonra pinli sayfada patlar). }
      try
        for m := i to k - 1 do
        begin
          ci := FBatchItems[m].CallerIdx;
          if not PageGetCell(P, FBatchItems[m].Slot, d, dl) then Continue;
          if dl < VDB_CELL_HDR then Continue;
          Move(d^, ck, 8);
          if ck <> Keys[ci] then Continue;
          Move((d + 8)^, len, 4);
          if ci <= High(HintPages) then HintPages[ci] := pno;
          if ci <= High(HintSlots) then HintSlots[ci] := FBatchItems[m].Slot;
          if (len and VDB_OVF_FLAG) <> 0 then
          begin
            if (dl >= VDB_CELL_HDR + 4) and (ci <= High(Offs)) and
               (ci <= High(Lens)) then
            begin
              Move((d + VDB_CELL_HDR)^, first, 4);
              if ovfN >= Length(ovfFirst) then
              begin
                SetLength(ovfFirst, ovfN + 16);
                SetLength(ovfLen, ovfN + 16);
                SetLength(ovfCaller, ovfN + 16);
              end;
              ovfFirst[ovfN] := first;
              ovfLen[ovfN] := Integer(len and VDB_LEN_MASK);
              ovfCaller[ovfN] := ci;
              Inc(ovfN);
            end;
            Continue;
          end;
          if len > LongWord(dl - VDB_CELL_HDR) then Continue;
          ln := Integer(len);
          if total + ln > Length(Buf) then
            SetLength(Buf, (total + ln) + ((total + ln) shr 3) + 256);
          if ci <= High(Offs) then Offs[ci] := total;
          if ci <= High(Lens) then Lens[ci] := ln;
          if ln > 0 then Move((d + VDB_CELL_HDR)^, Buf[total], ln);
          Inc(total, ln);
        end;
      finally
        FStore.ReleaseIdx(fidx, False);
      end;
    end;
    i := k;
  end;
  for i := 0 to ovfN - 1 do
  begin
    ci := ovfCaller[i];
    v := nil;
    if ReadOverflow(ovfFirst[i], ovfLen[i], v) then
    begin
      ln := Length(v);
      if total + ln > Length(Buf) then
        SetLength(Buf, (total + ln) + ((total + ln) shr 3) + 256);
      if ci <= High(Offs) then Offs[ci] := total;
      if ci <= High(Lens) then Lens[ci] := ln;
      if ln > 0 then Move(v[0], Buf[total], ln);
      Inc(total, ln);
    end;
  end;
end;

procedure TVdbHeap.BatchPatchGetFlat(const Keys: array of QWord;
  const InPages: array of LongWord; const InSlots: array of Integer;
  PatchFn: TVdbRowPatchFunc; ColIdx: Integer; SetMode: Boolean; Op: Char;
  Operand: Int64; var Buf: TBytes; var Offs: array of Integer;
  var Lens: array of Integer; var HintPages: array of LongWord;
  var HintSlots: array of Integer; out Changed: Integer; out Ok: Boolean);
var
  n, i, m, k, cnt, dl, total, ovfN, ln, ci, fidx, newLen, need: Integer;
  missN, phase, nHi: Integer;
  fromHint: Boolean;
  P: PVdbPage;
  d, oldPtr: PByte;
  ck: QWord;
  len, first, pno: LongWord;
  ovfFirst: array of LongWord;
  ovfLen: array of Integer;
  ovfCaller: array of Integer;
  missKeys: array of QWord;
  v: TBytes;
  unchanged: Boolean;
begin
  Changed := 0;
  Ok := True;
  n := Length(Keys);
  for i := 0 to n - 1 do
  begin
    if i <= High(Offs) then Offs[i] := 0;
    if i <= High(Lens) then Lens[i] := -1;
    if i <= High(HintPages) then HintPages[i] := 0;
    if i <= High(HintSlots) then HintSlots[i] := -1;
  end;
  if n = 0 then Exit;
  if Length(FBatchItems) < n then SetLength(FBatchItems, n);
  nHi := High(InPages);
  if High(InSlots) < nHi then nHi := High(InSlots);
  if Length(FBatchMissIdx) < n then SetLength(FBatchMissIdx, n);
  missN := 0;
  cnt := 0;
  for i := 0 to n - 1 do
  begin
    if (i <= nHi) and (InPages[i] <> 0) and (InSlots[i] >= 0) then
    begin
      FBatchItems[cnt].DirIdx := 0;
      FBatchItems[cnt].FPage := InPages[i];
      FBatchItems[cnt].Slot := Word(InSlots[i]);
      FBatchItems[cnt].CallerIdx := i;
      Inc(cnt);
    end
    else
    begin
      FBatchMissIdx[missN] := i;
      Inc(missN);
    end;
  end;
  total := 0;
  ovfN := 0;
  ovfFirst := nil;
  ovfLen := nil;
  ovfCaller := nil;
  phase := 0;
  repeat
    if (phase = 1) and (cnt = 0) then
    begin
      if missN > 0 then
      begin
        SetLength(missKeys, missN);
        for i := 0 to missN - 1 do missKeys[i] := Keys[FBatchMissIdx[i]];
        cnt := BatchDirFind(missKeys);
        for i := 0 to cnt - 1 do
          FBatchItems[i].CallerIdx := FBatchMissIdx[FBatchItems[i].CallerIdx];
      end;
    end;
    if cnt > 1 then
    begin
      m := 1;
      while (m < cnt) and
            ((FBatchItems[m].FPage > FBatchItems[m - 1].FPage) or
             ((FBatchItems[m].FPage = FBatchItems[m - 1].FPage) and
              (FBatchItems[m].Slot >= FBatchItems[m - 1].Slot))) do Inc(m);
      if m < cnt then SortBatchHeapItems(FBatchItems, cnt);
    end;
    fromHint := (phase = 0);
    i := 0;
    while i < cnt do
    begin
      pno := FBatchItems[i].FPage;
      k := i;
      while (k < cnt) and (FBatchItems[k].FPage = pno) do Inc(k);
      if FStore.GetPageIdx(pno, P, fidx) then
      begin
        { SKILL28 P0/Q5: Buf/ovf SetLength OOM'unda sayfa pinli kalmamali. }
        try
          for m := i to k - 1 do
          begin
            ci := FBatchItems[m].CallerIdx;
            if (not PageGetCell(P, FBatchItems[m].Slot, d, dl)) or
               (dl < VDB_CELL_HDR) then
            begin
              if fromHint then
              begin
                FBatchMissIdx[missN] := ci;
                Inc(missN);
              end;
              Continue;
            end;
            Move(d^, ck, 8);
            if ck <> Keys[ci] then
            begin
              if fromHint then
              begin
                FBatchMissIdx[missN] := ci;
                Inc(missN);
              end;
              Continue;
            end;
            Move((d + 8)^, len, 4);
            if ci <= High(HintPages) then HintPages[ci] := pno;
            if ci <= High(HintSlots) then HintSlots[ci] := FBatchItems[m].Slot;
            if (len and VDB_OVF_FLAG) <> 0 then
            begin
              if (dl >= VDB_CELL_HDR + 4) and (ci <= High(Offs)) and
                 (ci <= High(Lens)) then
              begin
                Move((d + VDB_CELL_HDR)^, first, 4);
                if ovfN >= Length(ovfFirst) then
                begin
                  SetLength(ovfFirst, ovfN + 16);
                  SetLength(ovfLen, ovfN + 16);
                  SetLength(ovfCaller, ovfN + 16);
                end;
                ovfFirst[ovfN] := first;
                ovfLen[ovfN] := Integer(len and VDB_LEN_MASK);
                ovfCaller[ovfN] := ci;
                Inc(ovfN);
              end;
              Continue;
            end;
            if len > LongWord(dl - VDB_CELL_HDR) then
            begin
              if fromHint then
              begin
                FBatchMissIdx[missN] := ci;
                Inc(missN);
              end;
              Continue;
            end;
            ln := Integer(len);
            need := total + ln + 64;
            if need > Length(Buf) then
            begin
              if Length(Buf) * 2 >= need then
                SetLength(Buf, Length(Buf) * 2)
              else
                SetLength(Buf, need + (need shr 2) + 256);
            end;
            oldPtr := @d[VDB_CELL_HDR];
            if not PatchFn(oldPtr, ln, ColIdx, SetMode, Op, Operand,
              @Buf[total], Length(Buf) - total, newLen, unchanged) then
            begin
              Ok := False;
              Exit;
            end;
            if not unchanged then
            begin
              if ci <= High(Offs) then Offs[ci] := total;
              if ci <= High(Lens) then Lens[ci] := newLen;
              Inc(total, newLen);
              Inc(Changed);
            end;
          end;
        finally
          FStore.ReleaseIdx(fidx, False);
        end;
      end
      else if fromHint then
      begin
        for m := i to k - 1 do
        begin
          FBatchMissIdx[missN] := FBatchItems[m].CallerIdx;
          Inc(missN);
        end;
      end;
      i := k;
    end;
    if phase = 1 then Break;
    phase := 1;
    cnt := 0;
  until False;
  for i := 0 to ovfN - 1 do
  begin
    ci := ovfCaller[i];
    v := nil;
    if ReadOverflow(ovfFirst[i], ovfLen[i], v) then
    begin
      ln := Length(v);
      need := total + ln + 64;
      if need > Length(Buf) then
      begin
        if Length(Buf) * 2 >= need then
          SetLength(Buf, Length(Buf) * 2)
        else
          SetLength(Buf, need + (need shr 2) + 256);
      end;
      if ln > 0 then oldPtr := @v[0] else oldPtr := nil;
      if not PatchFn(oldPtr, ln, ColIdx, SetMode, Op, Operand,
        @Buf[total], Length(Buf) - total, newLen, unchanged) then
      begin
        Ok := False;
        Exit;
      end;
      if not unchanged then
      begin
        if ci <= High(Offs) then Offs[ci] := total;
        if ci <= High(Lens) then Lens[ci] := newLen;
        Inc(total, newLen);
        Inc(Changed);
      end;
    end;
  end;
end;

procedure TVdbHeap.BatchDeleteWithOld(const Keys: array of QWord;
  var Deleted: array of Boolean; var OldBuf: TBytes;
  var OldUsed: Integer; var OldOffs: array of Integer;
  var OldLens: array of Integer);
begin
  BatchDeleteWithOldEx(Keys, Deleted, OldBuf, OldUsed, OldOffs, OldLens,
    [], [], []);
end;

procedure TVdbHeap.BatchDeleteWithOldHinted(const Keys: array of QWord;
  var Deleted: array of Boolean; var OldBuf: TBytes;
  var OldUsed: Integer; var OldOffs: array of Integer;
  var OldLens: array of Integer; const HintPages: array of LongWord;
  const HintSlots: array of Integer; const HintDirs: array of LongWord);
begin
  BatchDeleteWithOldEx(Keys, Deleted, OldBuf, OldUsed, OldOffs, OldLens,
    HintPages, HintSlots, HintDirs);
end;

procedure TVdbHeap.BatchDeleteWithOldEx(const Keys: array of QWord;
  var Deleted: array of Boolean; var OldBuf: TBytes;
  var OldUsed: Integer; var OldOffs: array of Integer;
  var OldLens: array of Integer; const HintPages: array of LongWord;
  const HintSlots: array of Integer; const HintDirs: array of LongWord);
var
  n, i, j, m, k, cnt, dl, ci, ovfN, fidx, off, total: Integer;
  markN, alen, oldOffLocal, maxDel, maxOffs, maxLens, slotCnt: Integer;
  didx: LongWord;
  P: PVdbPage;
  PH: PVdbPageHdr;
  PS: PVdbPageSlot;
  d, slotBase: PByte;
  ck, hk: QWord;
  len, pno: LongWord;
  bi: TBatchHeapItem;
  ovfCaller: array of Integer;
{$IFDEF APPLPROF}
  qInit, qFind, qSort: Int64;
{$ENDIF}
  anyDel, empty, freed, dup, useHint, hasHintDirs: Boolean;
  v: TBytes;
  hKeys: array of QWord;
  hUsed: array of Byte;
  hCap, hMask, di, nk, emptyN: Integer;
  emptyPages: array of LongWord;
  freeRes: array of Boolean;
{$IFDEF APPLPROF}
  t0, t1, t2, t3: Int64;
  nInline, nOvf, nDup: Integer;
  q0, q1, qg, accCell, accLoad, accDir, accAfter, accClear, accFree: Int64;
  accDirKeys, accMark, accMarkSort, accMarkLoop: Int64;
  nMarkFallback: Integer;
{$ENDIF}

  procedure ReserveOld(ALen: Integer);
  begin
    if ALen <= 0 then Exit;
    if OldUsed + ALen > Length(OldBuf) then
    begin
      total := Length(OldBuf) + (Length(OldBuf) shr 2);
      if total < OldUsed + ALen then total := OldUsed + ALen;
      Inc(total, 256);
      SetLength(OldBuf, total);
    end;
  end;

  procedure AppendOld(ACi: Integer; ASrc: PByte; ALen: Integer);
  begin
    if ACi <= High(OldLens) then OldLens[ACi] := ALen else ALen := 0;
    if ACi > High(OldOffs) then Exit;
    off := OldUsed;
    OldOffs[ACi] := off;
    if ALen <= 0 then Exit;
    { SKILL27 P3: P2'deki OOM guvenli desen: boyut kontrolu ve buyutme
      Move'dan once; OldUsed yalniz Move basarili olunca artar. }
    ReserveOld(ALen);
    Move(ASrc^, OldBuf[off], ALen);
    Inc(OldUsed, ALen);
  end;

  procedure AppendDeletedOrRestore(ACi: Integer; const V: TBytes);
  begin
    try
      if Length(V) > 0 then AppendOld(ACi, @V[0], Length(V))
      else AppendOld(ACi, nil, 0);
    except
      try
        if Length(V) > 0 then Insert(Keys[ACi], @V[0], Length(V))
        else Insert(Keys[ACi], nil, 0);
      except
      end;
      raise;
    end;
  end;

  procedure AddRetryCaller(ACaller: Integer);
  begin
    if ovfN >= Length(ovfCaller) then
      SetLength(ovfCaller, ovfN + 16);
    ovfCaller[ovfN] := ACaller;
    Inc(ovfN);
  end;

  procedure HashSetInit(ACount: Integer);
  var
    c: Integer;
  begin
    c := 8;
    while c < ACount * 2 do c := c * 2;
    if c > Length(hKeys) then
    begin
      SetLength(hKeys, c);
      SetLength(hUsed, c);
    end;
    hCap := c;
    hMask := c - 1;
    FillChar(hUsed[0], hCap, 0);
  end;

  procedure HashSetAdd(AKey: QWord);
  var
    h: LongWord;
  begin
    h := LongWord(AKey xor (AKey shr 32));
    h := (h * 2654435761) and LongWord(hMask);
    while hUsed[h] <> 0 do
    begin
      if hKeys[h] = AKey then Exit;
      h := (h + 1) and LongWord(hMask);
    end;
    hKeys[h] := AKey;
    hUsed[h] := 1;
  end;

  function HashSetHas(AKey: QWord): Boolean;
  var
    h: LongWord;
  begin
    h := LongWord(AKey xor (AKey shr 32));
    h := (h * 2654435761) and LongWord(hMask);
    while hUsed[h] <> 0 do
    begin
      if hKeys[h] = AKey then Exit(True);
      h := (h + 1) and LongWord(hMask);
    end;
    Result := False;
  end;

begin
{$IFDEF APPLPROF}
  t0 := HPQpc;
{$ENDIF}
  n := Length(Keys);
  for i := 0 to n - 1 do
  begin
    if i <= High(Deleted) then Deleted[i] := False;
    if i <= High(OldOffs) then OldOffs[i] := 0;
    if i <= High(OldLens) then OldLens[i] := 0;
  end;
  if n = 0 then Exit;
  if Length(FBatchItems) < n then SetLength(FBatchItems, n);
{$IFDEF APPLPROF}
  qInit := HPQpc;
{$ENDIF}
  cnt := BatchDirFindEx(Keys, True, HintPages, HintSlots, HintDirs);
{$IFDEF APPLPROF}
  qFind := HPQpc;
{$ENDIF}
  dup := False;
  if FBatchOrdered then
  begin
    { SKILL27 P3: tam ipucu yolu sayfa/slot sirasini ve yinelenmeyi
      BatchDirFindEx sirasinda izledi; ayri siralama/tarama yok. }
    dup := FBatchHasDup;
  end
  else if cnt > 1 then
  begin
    i := 1;
    while (i < cnt) and
          ((FBatchItems[i].FPage > FBatchItems[i - 1].FPage) or
           ((FBatchItems[i].FPage = FBatchItems[i - 1].FPage) and
            (FBatchItems[i].Slot >= FBatchItems[i - 1].Slot))) do Inc(i);
    if i < cnt then SortBatchHeapItems(FBatchItems, cnt);
    for i := 1 to cnt - 1 do
      if (FBatchItems[i].FPage = FBatchItems[i - 1].FPage) and
         (FBatchItems[i].Slot = FBatchItems[i - 1].Slot) then
      begin
        dup := True;
        Break;
      end;
  end;
{$IFDEF APPLPROF}
  qSort := HPQpc;
{$ENDIF}
  if dup then
  begin
    for i := 0 to n - 1 do
      if DeleteWithOld(Keys[i], v) then
      begin
        AppendDeletedOrRestore(i, v);
        if i <= High(Deleted) then Deleted[i] := True;
      end;
    Exit;
  end;
  if cnt = 0 then Exit;
  if cnt = 1 then
  begin
    ci := FBatchItems[0].CallerIdx;
    if DeleteWithOld(Keys[ci], v) then
    begin
      AppendDeletedOrRestore(ci, v);
      if ci <= High(Deleted) then Deleted[ci] := True;
    end;
    Exit;
  end;
  if Length(FBatchMarkDir) < n then
  begin
    SetLength(FBatchMarkDir, n);
    SetLength(FBatchMarkKey, n);
  end;
  ovfN := 0;
  ovfCaller := nil;
  markN := 0;
  hasHintDirs := Length(HintDirs) >= n;
  maxDel := High(Deleted);
  maxOffs := High(OldOffs);
  maxLens := High(OldLens);
{$IFDEF APPLPROF}
  t1 := HPQpc;
  nInline := 0;
  nOvf := 0;
  nDup := 0;
  accCell := 0; accDir := 0; accAfter := 0; accClear := 0; accFree := 0;
  accLoad := 0; accDirKeys := 0; accMark := 0;
  accMarkSort := 0; accMarkLoop := 0; nMarkFallback := 0;
{$ENDIF}
  emptyN := 0;
  i := 0;
  while i < cnt do
  begin
    pno := FBatchItems[i].FPage;
    k := i;
    while (k < cnt) and (FBatchItems[k].FPage = pno) do Inc(k);
{$IFDEF APPLPROF}
    q0 := HPQpc;
{$ENDIF}
    if FStore.GetPageIdx(pno, P, fidx) then
    begin
{$IFDEF APPLPROF}
      qg := HPQpc; accLoad := accLoad + (qg - q0);
{$ENDIF}
      anyDel := False;
      empty := False;
      { SKILL28 P0/Q5: dongu icindeki SetLength/AddRetryCaller OOM'unda
        sayfa pinli kalmamali; anyDel True ise kismi silme kirli birakilir. }
      try
        PH := PageHdr(P);
        slotBase := PByte(P) + VDB_PAGE_HDR;
        slotCnt := PH^.SlotCount;
        for m := i to k - 1 do
        begin
          { SKILL27 P3: oge kaydini yerel kopyaya al; PS/PH uzerinden yapilan
            yazimlarin FBatchItems ile takma adli olmadigini derleyici
            bilemez, her erisimde bellekten yeniden okunurdu. }
          bi := FBatchItems[m];
          ci := bi.CallerIdx;
          useHint := hasHintDirs and (HintDirs[ci] <> 0);
          if (bi.Slot >= slotCnt) then
          begin
            if useHint then AddRetryCaller(ci);
            Continue;
          end;
          PS := PVdbPageSlot(slotBase +
            Integer(bi.Slot) * SizeOf(TVDbPageSlot));
          if PS^.Off = 0 then
          begin
            if useHint then AddRetryCaller(ci);
            Continue;
          end;
          d := PByte(P) + PS^.Off;
          dl := PS^.Len;
          if dl < VDB_CELL_HDR then
          begin
            if useHint then AddRetryCaller(ci);
            Continue;
          end;
          Move(d^, ck, 8);
          if ck <> Keys[ci] then
          begin
            if useHint then AddRetryCaller(ci);
            Continue;
          end;
          Move((d + 8)^, len, 4);
          if (len and VDB_OVF_FLAG) <> 0 then
          begin
            AddRetryCaller(ci);
            Continue;
          end;
          if len > LongWord(dl - VDB_CELL_HDR) then Continue;
          { SKILL27 P3/OOM: eski veri yeri hucre silinmeden ONCE ayrilir;
            SetLength basarisiz olursa sayfa degismeden istisna yukselir.
            ReserveOld cagrisi iceri alindi (sicak dongude cagri maliyeti). }
          alen := Integer(len);
          if (alen > 0) and (OldUsed + alen > Length(OldBuf)) then
          begin
            total := Length(OldBuf) + (Length(OldBuf) shr 2);
            if total < OldUsed + alen then total := OldUsed + alen;
            Inc(total, 256);
            SetLength(OldBuf, total);
          end;
          { SKILL27 P3: sayfa icindeki tum silmeler tek seferde uygulanir;
            slot kaydirma/FreeSpace guncellemesi dongu sonunda yapilir. }
          Inc(PH^.FragBytes, PS^.Len);
          PS^.Off := 0;
          PS^.Len := 0;
          { SKILL27 P3/OOM: ReserveOld yukarida ayrildi; kopyalama burada
            yapilir. Mezar tasi isi icin dirIdx + dogrulanmis anahtar toplanir;
            boylece isaretleme dongusu Keys/Deleted uzerinde rastgele okuma
            yapmaz. }
          if ci <= maxLens then OldLens[ci] := alen else alen := 0;
          if ci <= maxOffs then
          begin
            oldOffLocal := OldUsed;
            OldOffs[ci] := oldOffLocal;
            if alen > 0 then
            begin
              Move((d + VDB_CELL_HDR)^, OldBuf[oldOffLocal], alen);
              Inc(OldUsed, alen);
            end;
          end;
          FBatchMarkDir[markN] := bi.DirIdx;
          FBatchMarkKey[markN] := ck;
          Inc(markN);
          if ci <= maxDel then Deleted[ci] := True;
          anyDel := True;
{$IFDEF APPLPROF}
          Inc(nInline);
{$ENDIF}
        end;
        if anyDel then
        begin
          while (PH^.SlotCount > 0) and
                (PVdbPageSlot(PByte(P) + VDB_PAGE_HDR +
                  (PH^.SlotCount - 1) * SizeOf(TVDbPageSlot))^.Off = 0) do
            Dec(PH^.SlotCount);
          PH^.FreeSpace := PH^.ContentOff -
            (VDB_PAGE_HDR + PH^.SlotCount * SizeOf(TVDbPageSlot));
          { Son slot silindiyse SlotCount 0'a indi; >0 ise son slot canli
            oldugundan sayfa bos degildir (PageLiveCount taramasi gerekmez). }
          empty := PH^.SlotCount = 0;
        end;
      finally
        FStore.ReleaseIdx(fidx, anyDel);
      end;
{$IFDEF APPLPROF}
      q1 := HPQpc; accCell := accCell + (q1 - qg);
{$ENDIF}
      if anyDel then
      begin
        { Toplu dizin kaldirma + ters harita suzgeci: anahtar basina
          PageMapRemove lineer taramasi yok; sayfa basina tek gecis.
          Sayfa tamamen bosalip serbest birakilacaksa ters harita filtresi
          gereksiz: sayac sifirlanir (PageMapAdd sayaci kullanir). }
{$IFDEF APPLPROF}
        q0 := HPQpc;
{$ENDIF}
        if empty then
        begin
          if pno < LongWord(Length(FPageKeyCount)) then
          begin
            FPageKeyCount[pno] := 0;
            if Length(FPageKeys[pno]) > 0 then SetLength(FPageKeys[pno], 0);
          end;
        end
        else
        begin
          HashSetInit(k - i);
          for m := i to k - 1 do
          begin
            ci := FBatchItems[m].CallerIdx;
            if (ci <= High(Deleted)) and Deleted[ci] then
              HashSetAdd(Keys[ci]);
          end;
          if pno < LongWord(Length(FPageKeyCount)) then
          begin
            nk := FPageKeyCount[pno];
            m := 0;
            for di := 0 to nk - 1 do
            begin
              hk := FPageKeys[pno][di];
              if not HashSetHas(hk) then
              begin
                if m <> di then FPageKeys[pno][m] := hk;
                Inc(m);
              end;
            end;
            FPageKeyCount[pno] := m;
          end;
        end;
{$IFDEF APPLPROF}
        q1 := HPQpc; accDir := accDir + (q1 - q0);
        accDirKeys := accDirKeys + (q1 - q0);
        q0 := HPQpc;
{$ENDIF}
        if empty then
        begin
          { Bos sayfalar sayfa basina FreePage yerine toplu serbest birakilir:
            guvenlik denetimleri ve freelist kurallari ayni kalir, trunk
            sayfalari bir kez pinlenip muhurlenir. }
          if pno <> FWritePage then
          begin
            if emptyN >= Length(emptyPages) then
              SetLength(emptyPages, emptyN * 2 + 8);
            emptyPages[emptyN] := pno;
            Inc(emptyN);
          end;
        end
        else
          AfterDeleteCell(pno, False, freed);
{$IFDEF APPLPROF}
        q1 := HPQpc; accAfter := accAfter + (q1 - q0);
{$ENDIF}
      end;
    end;
    i := k;
  end;
  { Ipucu tutmayan/ovf anahtarlar normal silme ile tamamlanir; mezar tasi
    isaretlemeden ONCE yapilir ki Deleted=True dogru girsi kapsasin. }
  for i := 0 to ovfN - 1 do
  begin
    ci := ovfCaller[i];
    v := nil;
{$IFDEF APPLPROF}
    Inc(nOvf);
{$ENDIF}
    if DeleteWithOld(Keys[ci], v) then
    begin
      AppendDeletedOrRestore(ci, v);
      if ci <= High(Deleted) then Deleted[ci] := True;
    end;
  end;
  { Dizin mezar taslari: BatchDirFind'in kaydettigi kova sirasiyla (artan
    adres) isaretlenir; hucre silme sirasindan bagimsiz. Yalnizca gercekten
    silinen anahtarlarin girdileri (Deleted=True) tombstona cevrilir. }
{$IFDEF APPLPROF}
  q0 := HPQpc;
{$ENDIF}
  { SKILL27 P3: siralama yok (radix siralamasi 10K'da ~113us, 100K'da
    ~740us suruyordu); FDir mezar tasi yazimlari 28 oge ileriden
    prefetch ile gizlenir, siralamanin kazanci olcumde asildi. }
{$IFDEF APPLPROF}
  q1 := HPQpc; accMarkSort := accMarkSort + (q1 - q0);
  q0 := HPQpc;
{$ENDIF}
  for m := 0 to markN - 1 do
  begin
    if m + 28 < markN then
      PrefetchDirPtr(@FDir[FBatchMarkDir[m + 28]]);
    di := FBatchMarkDir[m];
    hk := FBatchMarkKey[m];
    if (di < FCap) and (FDir[di].Used = 1) and
       (FDir[di].Key = hk) then
    begin
      FDir[di].Used := 2;
      Dec(FCount);
    end
    else if DirFind(hk, didx) then
    begin
      { SKILL27 P3: ipucu bayatlamis olabilir (or. baska oturumun
        buyumesi dizin yuvalarini tasidi); gercek girdi aranir. }
      FDir[didx].Used := 2;
      Dec(FCount);
{$IFDEF APPLPROF}
      Inc(nMarkFallback);
{$ENDIF}
    end;
  end;
{$IFDEF APPLPROF}
  q1 := HPQpc; accDir := accDir + (q1 - q0);
  accMark := accMark + (q1 - q0);
  accMarkLoop := accMarkLoop + (q1 - q0);
{$ENDIF}
  if emptyN > 0 then
  begin
{$IFDEF APPLPROF}
    q0 := HPQpc;
{$ENDIF}
    SetLength(freeRes, emptyN);
    FStore.FreeEmptyPages(emptyPages, freeRes);
    for m := 0 to emptyN - 1 do
      if freeRes[m] then
      begin
        if FHeapPages > 0 then Dec(FHeapPages);
        if emptyPages[m] < LongWord(Length(FPageType)) then
          FPageType[emptyPages[m]] := 0;
        freed := True;
      end;
{$IFDEF APPLPROF}
    q1 := HPQpc; accFree := q1 - q0; accAfter := accAfter + (q1 - q0);
{$ENDIF}
  end;
{$IFDEF APPLPROF}
  t2 := HPQpc;
  t3 := HPQpc;
  if HPQpf = 0 then QueryPerformanceFrequency(HPQpf);
  WriteLn('DBGDEL n=', n, ' cnt=', cnt, ' init=', Round((qInit-t0)*1000000/HPQpf),
    ' find=', Round((qFind-qInit)*1000000/HPQpf), ' sort=', Round((qSort-qFind)*1000000/HPQpf),
    ' load=', Round(accLoad*1000000/HPQpf), ' cell=', Round(accCell*1000000/HPQpf),
    ' dir=', Round(accDir*1000000/HPQpf), ' dirkeys=', Round(accDirKeys*1000000/HPQpf),
    ' mark=', Round(accMark*1000000/HPQpf), ' msort=', Round(accMarkSort*1000000/HPQpf),
    ' mloop=', Round(accMarkLoop*1000000/HPQpf), ' mfall=', nMarkFallback,
    ' after=', Round(accAfter*1000000/HPQpf),
    ' clear=', Round(accClear*1000000/HPQpf), ' free=', Round(accFree*1000000/HPQpf),
    ' ovf=', Round((t3-t2)*1000000/HPQpf));
{$ENDIF}
end;

procedure TVdbHeap.BatchPutWithOld(const Keys: array of QWord;
  const DataPtrs: array of PByte; const DataLens: array of Integer;
  var Done: array of Boolean; var Inserted: array of Boolean;
  var OldBuf: TBytes; var OldUsed: Integer;
  var OldOffs: array of Integer; var OldLens: array of Integer;
  var HintPages: array of LongWord; var HintSlots: array of Integer;
  var HintDirs: array of LongWord; const KnownNew: Boolean = False);
var
  n, i, j, m, k, cnt, dl, ci, ln, fidx, off, total: Integer;
  didx: LongWord;
  P: PVdbPage;
  d: PByte;
  ck: QWord;
  len, newLenField, pno: LongWord;
  oldLen: Integer;
  anyCh, dup, hintOK: Boolean;
  v, dummyOld: TBytes;
  ins, dummyIns: Boolean;
  dummyLoc: TLoc;
  h, guard: LongWord;
  bulkP: PVdbPage;
  bulkIdx, slotB, pmStart, pmCount: Integer;
  bulkPage, pmPage: LongWord;
  held, locOk: Boolean;
  bucketActive: Boolean;
  b, shift, rowsWritten, fi: Integer;
  fh: LongWord;
  capMask: LongWord;
  rawHash: LongWord;
  bloomB: LongWord;
  pHintPages: PLongWord;
  pHintSlots: PInteger;
  pBloom: PLongWord;
  keyVal: QWord;
{$IFDEF APPLPROF}
  nInline, nFallback, cNoCell, cOvf, cLenDiff, cCapFail: Integer;
  t1, t2, t3: Int64;
{$ENDIF}

  procedure AppendOld(ACi: Integer; ASrc: PByte; ALen: Integer);
  begin
    if ACi <= High(OldLens) then OldLens[ACi] := ALen else ALen := 0;
    if ACi > High(OldOffs) then Exit;
    off := OldUsed;
    OldOffs[ACi] := off;
    if ALen <= 0 then Exit;
    if OldUsed + ALen > Length(OldBuf) then
    begin
      total := Length(OldBuf) + (Length(OldBuf) shr 3);
      if total < OldUsed + ALen then total := OldUsed + ALen;
      Inc(total, 256);
      SetLength(OldBuf, total);
    end;
    Move(ASrc^, OldBuf[off], ALen);
    Inc(OldUsed, ALen);
  end;

begin
  n := Length(Keys);
  if n > 0 then
  begin
    if Length(Done) > 0 then
    begin
      j := n;
      if j > Length(Done) then j := Length(Done);
      FillChar(Done[0], j * SizeOf(Boolean), 0);
    end;
    if Length(Inserted) > 0 then
    begin
      j := n;
      if j > Length(Inserted) then j := Length(Inserted);
      FillChar(Inserted[0], j * SizeOf(Boolean), 0);
    end;
    if Length(OldOffs) > 0 then
    begin
      j := n;
      if j > Length(OldOffs) then j := Length(OldOffs);
      FillChar(OldOffs[0], j * SizeOf(Integer), 0);
    end;
    if Length(OldLens) > 0 then
    begin
      j := n;
      if j > Length(OldLens) then j := Length(OldLens);
      FillChar(OldLens[0], j * SizeOf(Integer), 0);
    end;
  end;
  if n = 0 then Exit;
  { Onbellekli konum ipuclari (BatchGetFlat'in dogruladigi sayfa/slot):
    hepsi mevcutsa dizin aramasi atlanir; hucre anahtari asagida yine
    dogrulanir, tutmayan/bayat ipucu satir-satir PutWithOld yedegine duser. }
  hintOK := (Length(HintPages) >= n) and (Length(HintSlots) >= n);
  if hintOK then
    for i := 0 to n - 1 do
      if HintPages[i] = 0 then
      begin
        hintOK := False;
        Break;
      end;
  if hintOK then
  begin
    if Length(FBatchItems) < n then SetLength(FBatchItems, n);
    cnt := n;
    for i := 0 to n - 1 do
    begin
      FBatchItems[i].DirIdx := 0;
      FBatchItems[i].FPage := HintPages[i];
      FBatchItems[i].Slot := HintSlots[i];
      FBatchItems[i].CallerIdx := i;
    end;
  end
  else if KnownNew or (FCount = 0) then
    cnt := 0
  else if FCount <= 16 then
  begin
    { SKILL29: az sayida mevcut satir varken BatchDirFind tum anahtarlari
      dev dizinde arar; mevcut canli anahtarlari Keys icinde aramak cok
      daha ucuz. Eslesme varsa gercek cnt/ipucu icin BatchDirFind. }
    anyCh := False;
    for fh := 0 to FCap - 1 do
      if FDir[fh].Used = 1 then
      begin
        fi := 0;
        while fi < n do
        begin
          if Keys[fi] = FDir[fh].Key then
          begin
            anyCh := True;
            Break;
          end;
          Inc(fi);
        end;
        if anyCh then Break;
      end;
    if anyCh then cnt := BatchDirFind(Keys) else cnt := 0;
  end
  else
  begin
    anyCh := False;
    for fi := 0 to n - 1 do
      if BloomHas(Keys[fi]) then
      begin
        anyCh := True;
        Break;
      end;
    if anyCh then cnt := BatchDirFind(Keys) else cnt := 0;
  end;
  if (not hintOK) and (cnt = 0) then
  begin
    { Tum anahtarlar yeni (BatchDirFind canli dizinde bulamadi). Dizini tek
      seferde yeterli kapasiteye buyut, sonra satir basina ekle; PutWithOld
      dongusundeki tekrarlanan DirGrow/arama maliyeti kalkar. }
    DirEnsureCapacity(n);
    { SKILL29: bos dizinde toplu eklemede FDir yazimlari orijinal satir
      sirasinda rastgele 32MB'e dokunur. Once hucreler yazilir, hash ust
      bitlerine gore 4096 kovaya counting-sort ile toplanir, sonra dizin
      kova-kova (yerel bellek bolgesi) doldurulur. }
    bucketActive := (n >= 4096) and (FCap >= 4096) and
      (Length(HintPages) >= n) and (Length(HintSlots) >= n);
    if bucketActive then
    begin
      if Length(FBatchPutA) < n then SetLength(FBatchPutA, n);
      if Length(FBatchPutIdx) < n then SetLength(FBatchPutIdx, n);
      if Length(FBatchPutA2) < n then SetLength(FBatchPutA2, n);
      if Length(FBatchPutCnt) < 32768 then SetLength(FBatchPutCnt, 32768);
      FillChar(FBatchPutCnt[0], 32768 * SizeOf(Integer), 0);
      shift := 0;
      j := FCap;
      while j > 32768 do
      begin
        j := j shr 1;
        Inc(shift);
      end;
    end;
    i := 0;
    rowsWritten := 0;
    held := False;
    bulkP := nil;
    bulkIdx := -1;
    bulkPage := 0;
    pmPage := 0;
    pmStart := 0;
    pmCount := 0;
    capMask := FCap - 1;
    if bucketActive then
    begin
      pHintPages := @HintPages[0];
      pHintSlots := @HintSlots[0];
    end
    else
    begin
      pHintPages := nil;
      pHintSlots := nil;
    end;
    try
      if bucketActive then
      begin
        { SKILL31 §3: 1M satirlik toplu ekleme. Kova yolu secildiginde
          sayfa ipuclari ve kova dizileri garanti boyutlu; dirhash ve saf
          hucre ekleme satir icinde satir icin metot cagrisi yapmaz. }
        while i < n do
        begin
          keyVal := Keys[i];
          rawHash := LongWord((keyVal xor (keyVal shr 32)) and $FFFFFFFF) * LongWord($9E3779B1);
          h := rawHash and capMask;
          locOk := False;
          if DataLens[i] <= VDB_MAX_INLINE then
          begin
            if held then
            begin
              if FWritePage = bulkPage then
              begin
                if PageInsertKVFast(bulkP, keyVal, DataPtrs[i], DataLens[i], slotB) or
                   PageInsertKV(bulkP, keyVal, DataPtrs[i], DataLens[i], slotB) then
                begin
                  dummyLoc.PageNo := bulkPage;
                  dummyLoc.Slot := Word(slotB);
                  locOk := True;
                end
                else
                begin
                  FStore.ReleaseIdx(bulkIdx, True);
                  held := False;
                  bulkP := nil;
                end;
              end
              else
              begin
                FStore.ReleaseIdx(bulkIdx, True);
                held := False;
                bulkP := nil;
              end;
            end;
            if not locOk then
            begin
              InsertRaw(keyVal, DataPtrs[i], DataLens[i], dummyLoc);
              if FWritePage <> 0 then
              begin
                if not FStore.GetPageIdx(FWritePage, bulkP, bulkIdx) then
                  raise EVdbHeap.Create('yazma sayfasi okunamadi');
                bulkPage := FWritePage;
                held := True;
              end;
            end;
          end
          else
          begin
            if held then
            begin
              FStore.ReleaseIdx(bulkIdx, True);
              held := False;
              bulkP := nil;
            end;
            InsertRaw(keyVal, DataPtrs[i], DataLens[i], dummyLoc);
          end;
          if (pmCount > 0) and (dummyLoc.PageNo <> pmPage) then
          begin
            PageMapAddRange(pmPage, Keys, pmStart, pmCount);
            pmCount := 0;
          end;
          if pmCount = 0 then
          begin
            pmPage := dummyLoc.PageNo;
            pmStart := i;
          end;
          Inc(pmCount);
          pHintPages[i] := dummyLoc.PageNo;
          pHintSlots[i] := dummyLoc.Slot;
          FBatchPutA[i] := rawHash;
          Inc(FBatchPutCnt[h shr shift]);
          rowsWritten := i + 1;
          Inc(i);
        end;
      end
      else
        while i < n do
        begin
          keyVal := Keys[i];
          h := LongWord((keyVal xor (keyVal shr 32)) and $FFFFFFFF) * LongWord($9E3779B1);
          h := h and capMask;
          guard := 0;
          while FDir[h].Used = 1 do
          begin
            h := (h + 1) and capMask;
            Inc(guard);
            if guard > FCap then
              raise EVdbHeap.Create(Format(
                'dizin ekleme dongusu (cap=%d, count=%d)', [FCap, FCount]));
          end;
          locOk := False;
          if DataLens[i] <= VDB_MAX_INLINE then
          begin
            if held then
            begin
              if FWritePage = bulkPage then
              begin
                if PageInsertKVFast(bulkP, keyVal, DataPtrs[i], DataLens[i], slotB) or
                   PageInsertKV(bulkP, keyVal, DataPtrs[i], DataLens[i], slotB) then
                begin
                  dummyLoc.PageNo := bulkPage;
                  dummyLoc.Slot := Word(slotB);
                  locOk := True;
                end
                else
                begin
                  FStore.ReleaseIdx(bulkIdx, True);
                  held := False;
                  bulkP := nil;
                end;
              end
              else
              begin
                FStore.ReleaseIdx(bulkIdx, True);
                held := False;
                bulkP := nil;
              end;
            end;
            if not locOk then
            begin
              InsertRaw(keyVal, DataPtrs[i], DataLens[i], dummyLoc);
              if FWritePage <> 0 then
              begin
                if not FStore.GetPageIdx(FWritePage, bulkP, bulkIdx) then
                  raise EVdbHeap.Create('yazma sayfasi okunamadi');
                bulkPage := FWritePage;
                held := True;
              end;
            end;
          end
          else
          begin
            if held then
            begin
              FStore.ReleaseIdx(bulkIdx, True);
              held := False;
              bulkP := nil;
            end;
            InsertRaw(keyVal, DataPtrs[i], DataLens[i], dummyLoc);
          end;
          if (pmCount > 0) and (dummyLoc.PageNo <> pmPage) then
          begin
            PageMapAddRange(pmPage, Keys, pmStart, pmCount);
            pmCount := 0;
          end;
          if pmCount = 0 then
          begin
            pmPage := dummyLoc.PageNo;
            pmStart := i;
          end;
          Inc(pmCount);
          if i <= High(HintPages) then HintPages[i] := dummyLoc.PageNo;
          if i <= High(HintSlots) then HintSlots[i] := dummyLoc.Slot;
          if i <= High(HintDirs) then HintDirs[i] := h + 1;
          if FDir[h].Used = 0 then Inc(FUsed);
          FDir[h].Key := keyVal;
          FDir[h].Loc := dummyLoc;
          FDir[h].Used := 1;
          BloomAdd(keyVal);
          Inc(FCount);
          if i <= High(Done) then Done[i] := True;
          if i <= High(Inserted) then Inserted[i] := True;
          rowsWritten := i + 1;
          Inc(i);
        end;
      if pmCount > 0 then
      begin
        PageMapAddRange(pmPage, Keys, pmStart, pmCount);
        pmCount := 0;
      end;
      if held then
      begin
        FStore.ReleaseIdx(bulkIdx, True);
        held := False;
        bulkP := nil;
      end;
      if bucketActive then
      begin
        { Bilinen-yeni toplu eklemede Bloom guncellemesi atlanir; yanlis
          negatif olmamasi icin filtre bayat (dirty) isaretlenir. }
        if KnownNew and (Length(FBloom) > 0) and (FBloomWMask <> 0) then
          FBloomDirty := True;
        j := 0;
        for b := 0 to 32767 do
        begin
          k := FBatchPutCnt[b];
          FBatchPutCnt[b] := j;
          Inc(j, k);
        end;
        for i := 0 to n - 1 do
        begin
          rawHash := FBatchPutA[i];
          b := (rawHash and capMask) shr shift;
          j := FBatchPutCnt[b];
          FBatchPutIdx[j] := i;
          FBatchPutA2[j] := rawHash;
          Inc(FBatchPutCnt[b]);
        end;
        rowsWritten := n;
        for k := 0 to n - 1 do
        begin
          j := FBatchPutIdx[k];
          rawHash := FBatchPutA2[k];
          h := rawHash and capMask;
          guard := 0;
          while FDir[h].Used = 1 do
          begin
            h := (h + 1) and capMask;
            Inc(guard);
            if guard > FCap then
              raise EVdbHeap.Create(Format(
                'dizin ekleme dongusu (cap=%d, count=%d)', [FCap, FCount]));
          end;
          if FDir[h].Used = 0 then Inc(FUsed);
          keyVal := Keys[j];
          FDir[h].Key := keyVal;
          FDir[h].Loc.PageNo := pHintPages[j];
          FDir[h].Loc.Slot := Word(pHintSlots[j]);
          FDir[h].Used := 1;
          Inc(FCount);
          { Dizin sondalamasi sirali (kova) duzendedir; h sonucu asagida
            girdi sirasinda tek gecisle yazilir (rastgele dizi erisimi
            azaltilir). FBatchPutA artik serbest (ham hash A2'de). }
          FBatchPutA[j] := h + 1;
        end;
        for i := 0 to n - 1 do
        begin
          if i <= High(HintDirs) then HintDirs[i] := FBatchPutA[i];
          if i <= High(Done) then Done[i] := True;
          if i <= High(Inserted) then Inserted[i] := True;
        end;
        if (not KnownNew) and (Length(FBloom) > 0) and (FBloomWMask <> 0) then
        begin
          pBloom := @FBloom[0];
          for k := 0 to n - 1 do
          begin
            j := FBatchPutIdx[k];
            rawHash := FBatchPutA2[k];
            keyVal := Keys[j];
            bloomB := LongWord(((keyVal shr 17) xor (keyVal shr 49)) and $FFFFFFFF) *
              LongWord($85EBCA77);
            pBloom[rawHash and FBloomWMask] :=
              pBloom[rawHash and FBloomWMask] or (LongWord(1) shl (rawHash shr 27));
            pBloom[bloomB and FBloomWMask] :=
              pBloom[bloomB and FBloomWMask] or (LongWord(1) shl (bloomB shr 27));
          end;
        end;
      end;
    except
      if held then
      begin
        try
          FStore.ReleaseIdx(bulkIdx, True);
        except
        end;
        held := False;
        bulkP := nil;
      end;
      { Bekleyen ters harita grubu bosaltilmaz: temizlik Delete cagrilari
        henuz haritaya girmemis bu satirlari bulamaz; bu dogrudur. }
      pmCount := 0;
      if bucketActive then
      begin
        { Kova yolu: FDir yazimi ertelendigi icin hucreleri yazilmis
          satirlarin dizin girdisi ipucundan gecici olarak kurulur; Delete
          hem hucreyi hem (varsa) ters harita girdisini temizler. }
        for j := 0 to rowsWritten - 1 do
        begin
          try
            if not DirFind(Keys[j], didx) then
            begin
              h := DirHash(Keys[j]);
              guard := 0;
              while FDir[h].Used = 1 do
              begin
                h := (h + 1) and (FCap - 1);
                Inc(guard);
                if guard > FCap then Break;
              end;
              if FDir[h].Used <> 1 then
              begin
                if FDir[h].Used = 0 then Inc(FUsed);
                FDir[h].Key := Keys[j];
                FDir[h].Loc.PageNo := HintPages[j];
                FDir[h].Loc.Slot := Word(HintSlots[j]);
                FDir[h].Used := 1;
                BloomAdd(Keys[j]);
                Inc(FCount);
              end;
            end;
            Delete(Keys[j]);
          except
          end;
        end;
        for j := 0 to rowsWritten - 1 do
        begin
          if j <= High(Done) then Done[j] := False;
          if j <= High(Inserted) then Inserted[j] := False;
        end;
      end
      else
      begin
        for j := 0 to i - 1 do
          try
            Delete(Keys[j]);
          except
          end;
        for j := 0 to i - 1 do
        begin
          if j <= High(Done) then Done[j] := False;
          if j <= High(Inserted) then Inserted[j] := False;
        end;
      end;
      raise;
    end;
    Exit;
  end;
  dup := False;
  if cnt > 1 then
  begin
    i := 1;
    while (i < cnt) and
          ((FBatchItems[i].FPage > FBatchItems[i - 1].FPage) or
           ((FBatchItems[i].FPage = FBatchItems[i - 1].FPage) and
            (FBatchItems[i].Slot >= FBatchItems[i - 1].Slot))) do Inc(i);
    if i < cnt then SortBatchHeapItems(FBatchItems, cnt);
    for i := 1 to cnt - 1 do
      if (FBatchItems[i].FPage = FBatchItems[i - 1].FPage) and
         (FBatchItems[i].Slot = FBatchItems[i - 1].Slot) then
      begin
        dup := True;
        Break;
      end;
  end;
  if dup then
  begin
    for i := 0 to n - 1 do
    begin
      v := nil;
      if PutWithOld(Keys[i], DataPtrs[i], DataLens[i], ins, v) then
      begin
        if i <= High(Done) then Done[i] := True;
        if i <= High(Inserted) then Inserted[i] := ins;
        try
          if Length(v) > 0 then AppendOld(i, @v[0], Length(v))
          else AppendOld(i, nil, 0);
        except
          if i <= High(Done) then Done[i] := False;
          if i <= High(Inserted) then Inserted[i] := False;
          try
            if ins then Delete(Keys[i])
            else
            begin
              dummyIns := False;
              dummyOld := nil;
              if Length(v) > 0 then
                PutWithOld(Keys[i], @v[0], Length(v), dummyIns, dummyOld)
              else
                PutWithOld(Keys[i], nil, 0, dummyIns, dummyOld);
            end;
          except
          end;
          raise;
        end;
      end
      else
        Break;
    end;
    Exit;
  end;
{$IFDEF APPLPROF}
  t1 := HPQpc;
  nInline := 0;
  nFallback := 0;
  cNoCell := 0;
  cOvf := 0;
  cLenDiff := 0;
  cCapFail := 0;
{$ENDIF}
  if cnt > 0 then
  begin
    i := 0;
    while i < cnt do
    begin
      pno := FBatchItems[i].FPage;
      k := i;
      while (k < cnt) and (FBatchItems[k].FPage = pno) do Inc(k);
      if FStore.GetPageIdx(pno, P, fidx) then
      begin
        anyCh := False;
        { SKILL28 P0/Q5: OldBuf SetLength OOM'unda sayfa pinli kalmamali;
          anyCh True ise sayfa kirli birakilir. }
        try
          for m := i to k - 1 do
          begin
            ci := FBatchItems[m].CallerIdx;
            ln := DataLens[ci];
            if not (PageGetCell(P, FBatchItems[m].Slot, d, dl) and (dl >= VDB_CELL_HDR)) then
            begin
{$IFDEF APPLPROF}
              Inc(cNoCell);
{$ENDIF}
            end
            else
            begin
              Move(d^, ck, 8);
              if ck <> Keys[ci] then
              begin
{$IFDEF APPLPROF}
                Inc(cNoCell);
{$ENDIF}
              end
              else
              begin
                Move((d + 8)^, len, 4);
{$IFDEF APPLPROF}
                if (len and VDB_OVF_FLAG) <> 0 then Inc(cOvf)
                else if ln > dl - VDB_CELL_HDR then Inc(cCapFail);
{$ENDIF}
                if ((len and VDB_OVF_FLAG) = 0) and (ln >= 0) and
                   (Integer(len) <= dl - VDB_CELL_HDR) and
                   (ln <= dl - VDB_CELL_HDR) then
                begin
                  oldLen := Integer(len);
                  if ci <= High(OldLens) then OldLens[ci] := oldLen;
                  if ci <= High(OldOffs) then
                  begin
                    off := OldUsed;
                    OldOffs[ci] := off;
                    if oldLen > 0 then
                    begin
                      if OldUsed + oldLen > Length(OldBuf) then
                      begin
                        total := Length(OldBuf) + (Length(OldBuf) shr 3);
                        if total < OldUsed + oldLen then total := OldUsed + oldLen;
                        Inc(total, 256);
                        SetLength(OldBuf, total);
                      end;
                      Move((d + VDB_CELL_HDR)^, OldBuf[off], oldLen);
                      Inc(OldUsed, oldLen);
                    end;
                  end
                  else
                    oldLen := 0;
                  if ln > 0 then
                    Move(DataPtrs[ci]^, (d + VDB_CELL_HDR)^, ln);
                  newLenField := LongWord(ln);
                  Move(newLenField, (d + 8)^, 4);
                  if ci <= High(Done) then Done[ci] := True;
                  anyCh := True;
{$IFDEF APPLPROF}
                  Inc(nInline);
{$ENDIF}
                end;
              end;
            end;
          end;
        finally
          FStore.ReleaseIdx(fidx, anyCh);
        end;
      end;
      i := k;
    end;
  end;
{$IFDEF APPLPROF}
  t2 := HPQpc;
{$ENDIF}
  for i := 0 to n - 1 do
  begin
    if (i <= High(Done)) and Done[i] then Continue;
    v := nil;
{$IFDEF APPLPROF}
    Inc(nFallback);
{$ENDIF}
    if PutWithOld(Keys[i], DataPtrs[i], DataLens[i], ins, v) then
    begin
      if i <= High(Done) then Done[i] := True;
      if i <= High(Inserted) then Inserted[i] := ins;
      try
        if Length(v) > 0 then AppendOld(i, @v[0], Length(v))
        else AppendOld(i, nil, 0);
      except
        if i <= High(Done) then Done[i] := False;
        if i <= High(Inserted) then Inserted[i] := False;
        try
          if ins then Delete(Keys[i])
          else
          begin
            dummyIns := False;
            dummyOld := nil;
            if Length(v) > 0 then
              PutWithOld(Keys[i], @v[0], Length(v), dummyIns, dummyOld)
            else
              PutWithOld(Keys[i], nil, 0, dummyIns, dummyOld);
          end;
        except
        end;
        raise;
      end;
    end
    else
      Break;
  end;
{$IFDEF APPLPROF}
  t3 := HPQpc;
{$ENDIF}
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
  try
    SetLength(Value, len);
  except
    FStore.Release(FDir[idx].Loc.PageNo, False);
    raise;
  end;
  if len > 0 then
    Move((d + VDB_CELL_HDR)^, Value[0], len);
  FStore.Release(FDir[idx].Loc.PageNo, False);
  Result := True;
end;

function TVdbHeap.Contains(Key: QWord): Boolean;
var
  idx: LongWord;
begin
  if not BloomHas(Key) then Exit(False);
  Result := DirFind(Key, idx);
end;

procedure TVdbHeap.ContainsMissing(const Keys: array of QWord;
  var Flags: array of Boolean; Count: Integer);
var
  i: Integer;
  idx: LongWord;
begin
  if Count > Length(Keys) then Count := Length(Keys);
  if Count > Length(Flags) then Count := Length(Flags);
  for i := 0 to Count - 1 do
  begin
    if Flags[i] then Continue;
    if not BloomHas(Keys[i]) then Continue;
    if DirFind(Keys[i], idx) then
      Flags[i] := True;
  end;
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
