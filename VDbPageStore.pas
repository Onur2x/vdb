unit VDbPageStore;

{ VDB v3 - Sayfa Deposu (Sprint 1 / Gun 2-3)

  Gorev: 4 KB sayfalari dosyadan okumak/yazmak, buffer pool ile onbelleklemek,
  sayfa ayirmak/serbest birakmak.

  Dosya yerlesimi:
    sayfa 0        : baslik (VDB3 sihirli sayi, surum, sayfa sayisi, freelist)
    sayfa 1..N     : veri sayfalari

  Baslik sayfasi 0 bir "veri sayfasi" DEGILDIR; kendi CRC'si ve alanlari
  vardir. Veri sayfalari VDbPage.pas formatindadir.

  Buffer pool: CLOCK (ikinci sans). Pin sayisi > 0 olan sayfa tahliye
  edilemez. CRC, sayfa DISKE yazilirken (Flush) hesaplanir; bellekteki
  her yazmada 4 KB CRC odenmez.

  Freelist: LIFO yigin. Trunk sayfalari 4 baytlik sayfa numaralari tutar,
  dolunca yeni trunk basa eklenir (tek bagli liste). Bosalan sayfa sayisi
  meta sayfada ayrica tutulur.

  Bilincli sinirlar:
  - Tek yazici, i$ parcacigi yok (kilit cagirana ait).
  - WAL yok; bu birim dogrudan dosyaya yazar. Sayfa-imajli WAL (Gun 5)
    Flush'in tek yazma noktasi olmasindan yararlanarak araya girecek.
}

{$mode delphi}{$H+}

interface

uses
  SysUtils, Classes, DateUtils, Generics.Collections, VDbCrc32, VDbPage, VDbSync,
  {$IFDEF WINDOWS}Windows,{$ENDIF}
  {$IFDEF UNIX}BaseUnix,{$ENDIF}
  VDbCrypt, VDbPageCrypto, VDbParallel, VDbErr;

const
  VDB_FILE_MAGIC   = $33424456;   // 'VDB3' (little endian)
  VDB_FILE_VER     = 5;
  { v3.11: satir govdesi v1 yazmis olabilecek onceki surum; okunur ve ilk
    yazmada guncel surume yukseltilir. }
  VDB_FILE_VER_V3  = 3;
  { v3.13: pk'nin satir govdesinde ikinci kez yazilmadigi bicim. Bu
    surumden ONCEKI dosyalar pk'yi satir ici tasir; okunur ve ilk yazmada
    5'e yukseltilir. }
  VDB_FILE_VER_V4  = 4;
  VDB_V2_MAGIC     = $56444231;   // v2 'VDB1' — net goc hatasi icin
  VDB_HDR_PAGE     = 0;
  VDB_DEF_POOL     = 512;         // 512 x 4 KB = 2 MB
  VDB_MAX_POOL     = 65536;

  { v3.37 / SKILL2 §25.1, SKILL3 §12: BELGELENMIS ust sinirlar.
    Amac "sinirsiz" iddiasini kaldirmak: asildiginda motor kontrollu
    `ecLimit` hatasi dondurur, yarim sayfa/dosya birakmaz.
    - Sayfa sayisi: LongWord tasmasini onler; uygulanan tavan
      `$00FFFFFF` = 16 777 215 sayfa (~64 GiB, sifreli sayfa 4124 B ile
      ~66 GiB). Eski yorumdaki "2^32 * 4 KB = 16 TiB" bu sabitle CELISIR;
      gercek ulasilabilir veritabani tavani 64 GiB'tir.
    - Veritabani boyu: 1 TiB ust guvenlik tavanidir; mevcut sayfa tavaninin
      altinda kaldigi icin pratikte once sayfa tavanina takilir. Yine de
      dosya boyutu ileride sayfa tavani yukseltilirse erken ve net hata verir.
    - Islem boyu: tek islemde degisen sayfa sayisi icin tavan; butce
      disi dev bir islem WAL'i ve bellegi sinirsiz buyutemez. }
  VDB_MAX_PAGES    = $00FFFFFF;                 // 16 777 215 sayfa (~64 GiB)
  VDB_MAX_DB_BYTES = Int64(1024) * 1024 * 1024 * 1024;   // 1 TiB
  VDB_MAX_TXN_PAGES = 1048576;                  // tek islemde 1M sayfa

  { v3.1: dosya buyutme parcasi. Her yeni sayfada ayri SetSize cagrisi
    ~45-50 us suruyordu (200k satirlik yazimda ~200 ms). Artik dosya
    64 sayfalik (256 KB) parcalarla uzatilir; kapanista mantiksal boya
    kirpilir. Kayipsiz: fazla baytlar sayfa sayacinin otesindedir. }
  VDB_GROW_BYTES   = 262144;

  { P-177: PARALEL SAYFA ON-OKUMA penceresi (sayfa). 64 sayfa = 256 KB.
    Pencere, erken duran sorgularda (LIMIT / iptal) bosa okunan bayt
    miktarinin ust siniridir. Bu sayinin ALTINDAKI taramalar hic
    paralellestirilmez (seri okuma daha ucuz). }
  VDB_PF_WINDOW    = 64;

  { P-177: paralel on-okumanin devreye girdigi en kucuk ortalama ham sayfa
    okuma suresi (us). Onbellek sicakken 4 KB okuma 1-5 us surer; bu durumda
    is parcacigi acmak SAF maliyettir (olculdu: +%20 tarama). Gercek disk
    G/C'si baskin oldugunda (SSD soguk >~50 us, HDD >~1 ms) esik asilir ve
    pencereler paralel okunur. }
  VDB_PF_MIN_READ_US = 25;

  { v3.2: yazar kilidi icin VARSAYILAN bekleme (ms). 0 = bekleme yok:
    kilit alinamazsa hemen "veritabani mesgul" hatasi verilir (v2 ve onceki
    v3 davranisi ile ayni; SQLite'in varsayilan busy handler'i gibi).
    Beklemek isteyen uygulama VdbOpenWithBusyTimeout / Create(..., ABusyMs)
    ile acikca sure verir. }
  VDB_DEF_BUSY_MS  = 0;

  { Sprint 3.4: meta sayfa alanlari (duz metin; sir tutmaz). }
  VDB_META_SALT     = 36;   // 16 bayt
  VDB_META_ITER     = 52;   // LongWord
  VDB_META_KEYCHECK = 56;   // 16 bayt
  VDB_META_FLAGS    = 72;   // LongWord
  VDB_META_FLAG_ENC = 1;
  { C-2: veritabani kimligi (QWord). Olusturulurken uretilir ve `.gen`
    dosyasindaki kopyasiyla karsilastirilir; uyusmazsa durabil LSN
    gecersiz sayilir (bkz. OpenEx). }
  VDB_META_DBID     = 76;   // QWord

  { `.gen` duzeni: 0 = degisiklik sayaci (QWord, 8), 8 = durabil LSN
    (LongWord + 4 bos), 16 = DB kimligi (QWord, 8). }
  VDB_GEN_SIZE      = 24;
  VDB_GEN_ID_OFF    = 16;
  { P1-1: TABLO KAPSAMLI nesil damgalari. `.gen` dosyasinin SONUNA sabit
    sayida QWord yuva eklenir (eski 24 baytlik on ek AYNEN korunur; eski
    dosyalar acilista buyutulur). Yuva = kapsam kimligi and (SLOTS-1).
    Kapsam = tablo kimligi. Amac: BASKA bir tabloya yapilan commit'in bu
    tablonun iyimser islemini iptal etmesini onlemek (yanlis abort).
    Carpisma (iki tablo ayni yuvayi paylasirsa) yalnizca FAZLA temkinli
    davranisa yol acar; veri kaybi riski yoktur. }
  VDB_GEN_SCOPE_OFF   = 24;
  VDB_GEN_SCOPE_SLOTS = 4096;
  VDB_GEN_SCOPE_MASK  = VDB_GEN_SCOPE_SLOTS - 1;
  VDB_GEN_SCOPE_SIZE  = VDB_GEN_SCOPE_OFF + VDB_GEN_SCOPE_SLOTS * 8;

  { Freelist trunk sayfasi (ham 4096 bayt, VDbPage basligi KULLANILMAZ). }
  VDB_TRUNK_MAGIC  = $31544656;   // 'VFT1'
  VDB_TRUNK_HDR    = 16;
  VDB_TRUNK_MAX    = (VDB_PAGE_BODY_END - VDB_TRUNK_HDR) div SizeOf(LongWord);
  { SKILL31: VFT2 trunk basligi 16. baytta LSN tasir; boylece trunk sayfasi
    da VDbPage gibi bayat-yazma korumasina katilir. Eski VFT1 dosyalari
    okunur, yazilirken VFT2'ye yukseltilir. }
  VDB_TRUNK_MAGIC_V2 = $32544656; // 'VFT2'
  VDB_TRUNK_HDR_V2   = 20;
  VDB_TRUNK_LSN_OFF  = 16;
  VDB_TRUNK_MAX_V2   = (VDB_PAGE_BODY_END - VDB_TRUNK_HDR_V2) div SizeOf(LongWord);

type
  EVdbPageStore = class(Exception);

  { C-3: diskteki sayfa bu oturumun gorunumunden (ViewLsn) daha yeni bir
    commit tasiyor. Sayfa onbellege ALINMAZ; cagiran (motor) onbellegi
    tazeleyip okumayi yeniden denemelidir. }
  EVdbPageStale = class(EVdbPageStore);

  { Kirli sayfa onbellege sigmadiginda, DISKE YAZILMADAN ONCE cagrilir.
    v3 motoru bunu WAL'e cerceve eklemek icin kullanir (write-ahead).
    Atanmamis ise sayfa dogrudan diske yazilir (WAL'siz kullanim). }
  TVdbPageSpillProc = procedure(PageNo: LongWord; P: PVdbPage) of object;

  { Onbellekte olmayan sayfa icin alternatif kaynak (WAL tamponu).
    True donerse sayfa imaji P'ye yazilmis olmalidir; diskten okunmaz. }
  TVdbPageMissProc = function(PageNo: LongWord; P: PVdbPage): Boolean of object;

  { SKILL9 (Fix 9aa): SERBEST BIRAKMA GUVENLIK KANCASI. FreePage, sayfanin
    "bos" oldugu bilgisini bu oturumun onbellek gorunumunden alir. Gorunum,
    WAL'in yazilmis ucunun gerisinde kaldiysa (baska oturum commit etmis ve
    bu oturum onu henuz uygulamamissa) sayfa aslinda doludur; serbest
    birakmak o satirlari sessizce siler. True = serbest birakma GUVENLI,
    False = ERTELE (sayfa bos gorunse bile freelist'e girmez; yalniz yer
    sizar, veri kaybolmaz). Motor bu kancayi WAL ucu ile gorunumu
    karsilastirarak doldurur. }
  TVdbFreeSafeFunc = function(PageNo: LongWord): Boolean of object;

  TVdbPageNoArray = array of LongWord;

  { v3.40 / SKILL3 §12.1 (disk dolu): YAZMA HATASI ENJEKSIYONU.
    Yalniz test icindir; uretimde nil kalir. Donus:
      = 0  normal yazma
      > 0  yalniz bu kadar bayt yazilir, sonra kisa yazma hatasi verilir
           (disk doldugunda gerceklesen durum)
      < 0  hic yazmadan sabit disk hatasi verilir
    Amac: disk dolu / kisa yazma yolunun KONTROLLU hata urettigini ve
    dosyayi sessizce bozmadigini olcebilmek. }
  TVdbWriteFaultFunc = function(APos: Int64; ALen: Integer): Integer of object;

  { R-50 test kancasi: kopya fonksiyonlari her sayfa kopyalandiktan sonra
    cagirir. Yalniz testler kullanir; nil = kanca yok. Kopya sirasinda
    capraz-surec kilidin gercekten tutuldugunu olcmek icin. }
  TVdbCopyProbeProc = procedure(APageNo: LongWord) of object;

  TVDbStoreStats = record
    PageCount: LongWord;   // dosyadaki toplam sayfa (0 dahil)
    FreeCount: LongWord;   // freelist'teki sayfa sayisi
    UsedCount: LongWord;   // PageCount - 1 - FreeCount
    PoolPages: Integer;
    PoolUsed: Integer;
    Reads: Int64;
    Writes: Int64;
    Evictions: Int64;
    { P-182: cerceve onbelleginde bulunma/diskten yukleme sayaclari.
      GetPageInternal/GetPageIdx girislerinde artar; tanilama icindir. }
    PageHits: Int64;
    PageMisses: Int64;
    FileBytes: Int64;
    { SKILL2 §20.2 (G2): onbellek sagligi. DirtyPages = su an diskte
      olmayan, yalniz bellekte duran kirli cerceve sayisi. Flush* =
      Flush cagrilarinin sayaci ve suresi (checkpoint maliyeti). }
    DirtyPages: Integer;
    FlushCount: Int64;
    FlushPages: Int64;
    FlushLastMs: Integer;
    FlushTotalMs: Int64;
  end;

  TVDbPageStore = class
  private
    type
      TFrame = record
        PageNo: LongWord;      // 0 = bos cerceve
        Data: TVDbPageBuf;
        Pins: Integer;
        Dirty: Boolean;
        Ref: Boolean;
        { v3.1: cercevenin en son hangi islemde kirletildigi. Commit yalnizca
          BU islemde degisen sayfalari WAL'e yazar (eskiden tum kirli sayfalar
          yaziliyordu => autocommit'te O(kirli sayfa) maliyet). }
        TxnMark: LongWord;
        { SKILL27 P3: cercevenin FTxnDirty listesine bu islemde eklendigini
          belirten islem kimligi (ayni idx tahliye/sonraki yuklemede ikinci
          kez eklenmesin; aksi halde TxnPages ayni sayfayi tekrar dondurur). }
        TxnListMark: LongWord;
        { Guncel surecte PageSeal ile muhurlenmis pending imajdan yuklendi:
          diskten gelmedi, bu yuzden GetPage* miss dogrulamasini atlar. }
        Trusted: Boolean;
      end;
    var
      FPath: string;
      FStream: THandleStream;
      FPoolPages: Integer;
      FFrames: array of TFrame;
      { P-54: islem bazli kirli cerceve listesi. TxnPages yalniz bu listeyi
        gezer (O(kirli)) — tum havuzu taramak (O(havuz=512)) yerine.
        Liste eski/tekrarli girdiler icerebilir; TxnPages dogrulamayla
        suzulur (TxnMark = FTxnId ve Dirty). }
      FTxnDirty: array of Integer;
      FTxnDirtyCount: Integer;
      { SKILL27 P3: TxnPages sonucuna karsilik cerceve veri isaretcileri;
        commit dongusu GetPage/Release hash aramasi ve pin almadan kullanir. }
      FTxnPagePtrs: array of PVdbPage;
      FHashKey: array of LongWord;   // 0 = bos
      FHashVal: array of Integer;
      FHashMask: LongWord;
      FClock: Integer;
      FPageCount: LongWord;
      FFreeTrunk: LongWord;
      FFreeCount: LongWord;
      { Sprint D (5.1/5.2): freelist uyeligi. Zincir taramasi her FreePage
        cagrisinda yapilamayacagi icin uyelik bit kumeleri tutulur:
        FFreeBits serbest LISTE girdilerini, FTrunkBits trunk sayfalarini
        isaretler. Ikisi de yalniz FreeIndexEnsure ile zincirden kurulur
        (tembel) ve zinciri degistiren her yol (FreePage / AllocPage) onlari
        gunceller. }
      FFreeBits: TBits;
      FTrunkBits: TBits;
      FFreeIndexReady: Boolean;
      { SKILL9 (Fix 1): serbest liste "nesli". Indeks yalniz kendi
        gordugu zincire aittir. Dis meta (baska bir surecin commit'i)
        benimsendiginde zincir degisir; FFreeEra artirilir ve eski indeks
        GECERSIZ sayilir. Kendi FreePage/AllocPage duzenlemelerimiz zinciri
        indeksle birlikte guncelledigi icin era'yi ARTIRMAZ. }
      FFreeEra: QWord;
      FFreeIndexEra: QWord;
      FLSN: LongWord;
      { v3.31 DELTA TAZELEME. FLSN meta sayfadaki (yapısal) LSN'dir ve veri-
        yalnız commit'lerde geride kalabilir. FViewLsn ise onbellek + heap
        dizininin tutarlı olduğu GERCEK commit LSN'idir. Tazeleme kararı buna
        bakar: FViewLsn < WAL.HeaderLsn ise degisiklikler yalniz veri
        dosyasindadir (WAL budanmistir) -> tam yeniden yukleme gerekir. }
      FViewLsn: LongWord;
      { v3.38 / SKILL3 §5.3, §12.1: okuma yolunda sayfa butunlugu denetimi.
        Onceden diskten okunan sayfa HIC dogrulanmadan cozucuye gidiyordu;
        tek bir bit kaymasi sessizce yanlis satir uretebiliyor ya da
        cozucuyu cokertiyordu. Sihirli sayi + sayfa numarasi artik HER
        okumada denetlenir (maliyeti iki kelime karsilastirmasi). CRC
        denetimi FVerifyOnRead ile acilir; varsayilan True (dogruluk once),
        kapatilabilir (olcum icin). }
      FVerifyOnRead: Boolean;
      FCreated: Int64;
      { C-2: meta sayfadan okunan DB kimligi (0 = eski dosya, henuz
        uretilmemis). `.gen` kimligi ile eslesmezse durabil LSN sifirlanir. }
      FDbId: QWord;
      FReads: Int64;
      FWrites: Int64;
      FEvictions: Int64;
      { P-182: onbellek isabet/iskalama sayaclari (Stats ile yayinlanir). }
      FPageHits: Int64;
      FPageMisses: Int64;
      { SKILL2 §20.2 (G2): Flush sayaci, yazilan cerceve sayisi ve sure.
        Yalniz gercekten is yapan Flush'lar sayilir (kirli cerceve vardi). }
      FPageFlushes: Int64;
      FPageFlushPages: Int64;
      FPageFlushLastMs: Integer;
      FPageFlushTotalMs: Int64;
      { SKILL9 teshis: StaleOnDisk korumasi yuzunden YAZILMADAN atilan
        kirli cerceve sayisi. Coklu yazici veri kaybi arastirmasinda
        kullanilir: atilan imaj bu oturumun commit edilmis satirlarini
        tasiyorsa WAL budanmasiyla birlikte kalici kayip olusur. }
      FStaleSkips: Int64;
      { SKILL9 (Fix 9v teshis): InstallPage'in gelen imaji attigi iki yol
        ayri sayilir. Yerel islem korumasi (Dirty + TxnMark = FTxnId) normal
        bir durumdur; MONOTON LSN kurali yuzunden atilan imaj ise once
        "icerik monoton" varsayimina dayanir. Bu sayac o varsayimin coklu
        yazarda ne kadar devreye girdigini olcer. }
      FDiscardLocalTxn: Int64;
      FDiscardStaleImage: Int64;
      { SKILL9 (Fix 9w teshis): tazeleme kancasi hata verip neslin geri
        alindigi durum sayisi. }
      FRefreshFailures: Int64;
      FMetaDirty: Boolean;
      { v3.1: meta sayfanin YAPISAL icerigi (sayfa sayisi / freelist) diskte
        bayat mi? Commit yalnizca bu True iken meta cercevesi yazar; yalniz
        LSN degismisse cerceve gereksiz (4 KB). }
      FStructDirty: Boolean;
      { v3.1: islem (commit) kimligi; FFrame.TxnMark ile karsilastirilir. }
      FTxnId: LongWord;
      FLocked: Boolean;
      { v3.16: surecler arasi cok yazarlilik. Acilista HER oturum paylasimli
        kilit alir (cok okuyucu + cok yazar adayi ayni anda acabilir).
        Yazma girisinde paylasimli birakilir, tam kilit alinir; yazma
        cikisinda tersi. FLocked = (FLockedShared or FLockedExcl). }
      FLockedShared: Boolean;
      FLockedExcl: Boolean;
      { SKILL9 (Fix 9aq, TESHIS): kilit alinirken hangi yolun icinde
        oldugumuz ('open:ex', 'write:ex', 'dataw:ex', 'refresh:ex',
        'iowrite:ex', 'rel:sh', ...). Aclik teshisinde, kilidi tutan
        handle'in hangi kod yolunda takildigini gormek icin. }
      FStage: string;
      { SKILL9 (Fix 9at, TESHIS): FStage'in en son ne zaman kuruldugu
        (GetTickCount64 ms). Aclik dokumunde 'yas' alani bunu gosterir:
        yas buyukse store gercekten o asamada TAKILMISTIR, kucukse yalnizca
        oradan gecmis olabilir (bayat etiket). }
      FStageAt: QWord;
      { SKILL9 (Fix 9at, TESHIS): asama gecis sayaci. Aclik dokumunde
        'n' alani: kucukse store o asamada TAKILMIS, buyukse ayni asamaya
        defalarca donuyor (dongu) demektir. Ikisi farkli kok neden. }
      FStageSeq: QWord;
      { SKILL9 (Fix 9bb, TESHIS): kilit defteri (halka kayit). f9ba
        olcumu: ana oturum yazma fazi bittikten sonra BOSTA iken veri
        dosyasinda PAYLASIMLI kilidi tutuyordu (rd=1 os=S); yazicilar bu
        yuzden 211 sn bekledi. Kaynak kural (bkz. VDbSync.pas): oturum
        bosta iken hicbir kilit yoktur. Hangi cagrinin paylasimli kilidi
        birakmadan ciktigini gormek icin son N kilit gecisi tutulur.
        Yalniz VDB_LOCKLOG=1 iken doldurulur; uretimde maliyet sifir. }
      FLedger: array[0..15] of string;
      FLedgerIx: Integer;
      { SKILL9 (Fix 9be, TESHIS): defterin ILK N kaydi (halka donmeden).
        f9bd olcumu: kilit sizintisi surecin ilk ifadelerinde BIR KEZ olusuyor,
        sonra her ifade net-sifir; 16'lik halka dondugu icin kaynak kayboluyordu.
        Bu dizi yalniz VDB_LOCKLOG=1 iken dolar ve hata dokumune GIRMEZ;
        test yalniz ilk sizinti aninda okur. }
      FLedgerHead: array[0..511] of string;
      FLedgerHeadN: Integer;
      { P-184: AcquireDataWrite/ReleaseDataWrite kiralanma derinligi.
        Ic ice kiralama lock'u derinlestirmez; Release YALNIZCA en dis
        kiralama bitince kilidi birakir (eskiden ic Release dis kilidi
        caliyordu). 0 = kilit bu API üzerinden tutulmuyor. }
      FDataWriteDepth: Integer;
      { Ayni surecte ic ice yazma girisleri (oturum basina yazma kumesi +
        otomatik commit). 0 -> 1 gecisinde kilit yukseltilir. }
      FWriteDepth: Integer;
      { v3.18: acik yazma islemi (BeginBatch..CommitBatch) boyunca tutulan
        REZERVASYON derinligi. Rezervasyon `.gen` handle'i uzerinden alinir;
        VERI kilidi (FStream tam kilit) yalniz commit penceresinde alinir.
        Boylece uzun bir islem okuyuculari BLOKLAMAZ, yazarlari bloklar. }
      FHoldDepth: Integer;
      { R-43: rezervasyonu KURAN is parcacigi (0 = yok). Derinlik sayaci
        surec ici tum thread'leri kapsar; sahiplik etiketi, "rezervasyon
        bizde oldugu icin kilit/tazeleme gerekmez" iddiasini YALNIZ o
        thread'e tanir (bkz. AcquireRead). Baska thread'in acik islemi
        varken okuma yolu normal (paylasimli kilit + tazeleme) yoldan gecer. }
      FHoldOwner: TThreadID;
      { Rezervasyon su an `.gen` handle'i uzerinde tutuluyor mu? }
      FReserved: Boolean;
      { H29c: son TryAcquireWriteHold cagrisi nesil degisikligi nedeniyle
        tam tazeleme yapti mi? (BeginBatch'in gereksiz WAL basligi okumasini
        onlemek icin.) }
      FHeldRefreshed: Boolean;
      { v3.18: iyimser yazma islemi acikken okuma yolu tazeleme yapmaz
        (islemin goruntusu sabit kalir). Bkz. RefreshIfStale. Sayac:
        ic ice islemler icin. }
      FDeferCount: Integer;
      { SKILL9 (Fix 9q): Bu OTURUMDA COMMIT EDILMEMIS YAZMA VAR. Bu haldeyken
        baska bir surec commit ederse onbellegi TAM tazelemek YASAK (yerel
        kirli is kaybolur). Okuma yolu eski goruntuyu sunmaya devam eder;
        yazma yolu (commit/checkpoint) ise TEKRARLANABILIR bir hata alir.
        Onceden burada motordan firlatilan ve yakalanmayan bir istisna
        surecu olduruyordu (olculdu: soak ana oturumu, sade bir SELECT). }
      FRefreshBlocked: Boolean;
      { v3.18 dilim 6: ACILIS tam kilidi rezervasyonsuz alir (AcquireWriteOpen).
        Rezervasyon islemleri siralar; acilis yalniz kisa kritik bolum icin
        tam kilide ihtiyac duyar. }
      FSkipReserve: Boolean;
      { v3.63 (SKILL5 7.1): ACILAN FIZIKSEL DOSYANIN KIMLIGI. Oturum
        acikken baska bir surec dosya degistirme (VACUUM/Compact/Restore/
        Rekey) yaparsa Unix'te acik fd ESKI inode'a bagli kalir; bu kimlik
        her kilit alisinda yolun kimligiyle karsilastirilir ve farkliysa
        FAIL-CLOSED hata verilir (sessiz yanlis-dosya yazimi yok).
        FSigFileIdOk = False ise kimlik bilinmiyor (yok sayilir). }
      FSigFileId: QWord;
      FSigFileIdOk: Boolean;
      { H28: Windows dizin degisiklik bildirimi (0 = kurulamadi; o halde
        her kontrolde tam VDbFileIdentity calisir). Yalniz Windows'ta
        kullanilir; dosya adi degismedikce kimlik sorgusu atlanir. }
{$IFDEF WINDOWS}
      FDirNotify: THandle;
{$ENDIF}
      { P-58c: TEK SURECLI ERISIM. True ise AcquireWrite/ReleaseWrite dosya
        kilidi syscall'larini TAMAMEN atlar (LockReserve + LockExclusive +
        UnlockGen + UnlockStream + RefreshIfStaleForce + BumpGen). Tek surec
        erisiminde bunlar gereksizdir: MREW kilidi zaten yazarlari siralar.
        Uygulama tek surec oldugunu BILIYORSA acar. }
      FExclusiveAccess: Boolean;
      { v3.32 TEK DOSYA: Close sirasinda `.gen` silinsin mi (bkz. property). }
      FDropGenOnClose: Boolean;
      FWriteCs: TRTLCriticalSection;
      { R-A-11: FWriteCs yalnizca basariyla baslatildiysa True. Yarim
        kalan kurulumda Destroy tanimsiz DoneCriticalSection cagirmasin. }
      FWriteCsInit: Boolean;
      { v3.16: islem kapsamli paylasimli kilit derinligi (yazan oturum). }
      FReadDepth: Integer;
      { SKILL9 (Fix 9bf, TESHIS): rd 0'dan 1'e cikarken hangi yolun actigini
        saklar. Bosta rd=1 kaldiginda sizintinin KAYNAGINI adlandirir. }
      FReadMark: string;
      { v3.16: meta sayfanin (sayfa 0) son gorulen HAM 4 KB imaji. Tam
        kilit alindiktan sonra diskteki imajla karsilastirilir; farkliysa
        baska bir surec commit etmistir -> onbellek dusurulur + meta
        yeniden yuklenir. Meta sayfa duz metindir (sifreleme yalniz
        kullanici sayfalarinda), bu yuzden ham karsilastirma gecerlidir. }
      FMetaSig: TBytes;
      { v3.16: meta imzasinin temsil ettigi LSN. Commit (LSN artisi) her
        zaman meta sayfaya yazilir; aksi halde yalniz sayfa degistiren bir
        commit'i diger surecler FARK ETMEZ. }
      FSigLSN: LongWord;
      FOnRefreshed: TNotifyEvent;
      { Test/teshis (R-41): tam kilit birakildiktan sonra, paylasimli kilit
        geri alinmadan once cagrilir (bkz. OnAfterWriteUnlock). }
      FOnAfterWriteUnlock: TNotifyEvent;
      { C-3: bayat okuma uzerine tazeleme cagrisi surerken tekrar bayat
        okuma olusursa sonsuz donguye girmemek icin. }
      FStaleRetry: Boolean;
      { v3.16: SURECLER ARASI DEGISIKLIK DAMGASI. Meta sayfaya commit LSN'i
        yazmak taban dosyanin kendi kendine tutarliligini BOZAR (sayfalar
        hala WAL'de olabilir; AS OF/PITR testi bunu yakaladi). Bu yuzden
        degisiklik, ayri ve kucuk bir `<db>.gen` sayac dosyasinda tutulur:
        her yazma islemi sonunda 8 bayt artirilir. Baska bir surec bunu
        gordugunde onbellegini tazeler. }
      FSigGen: QWord;
      FGenStream: THandleStream;
      { SKILL23: surecler arasi acik oturum isareti (POSIX flock). }
      FSessionMarker: TFileStream;
      { v3.25: `.gen` sayaci icin BELLEK ESLEMESI. Okuma yolu eskiden her
        ifade basina `SetFilePointer` + `ReadFile` (olculen ~2,5 us) yapiyordu;
        eslenmis 8 baytlik goruntu bunu tek bellek okumasina indirir.
        Guvenlik gerekcesi: dosya hicbir zaman silinmiyor/kucultulmuyor,
        yalniz yerinde 8 bayt yaziliyor; Windows'ta eslenmis goruntu ile
        `WriteFile` AYNI onbellek bolumunu kullanir, yani tutarlidir.
        Ayrica sayac TUM yazmalarda (BumpGen) ve okumalarda (ReadGen) tam
        ya da paylasimli kilit ALTINDA erisilir; dolayisiyla 32 bitlik iki
        parcali okuma ile yirtik deger okunamaz. Esleme kurulamazsa eski
        (Position + Read) yolu kullanilir; davranis degismez. }
      FGenMap: PByte;
      FGenMapH: THandle;
      { P1-1: kapsam bolgesi acilista olusturulabildiyse True. False ise
        kapsamli damgalar guvenilmez; backend global sayaci kullanir. }
      FGenScopeReady: Boolean;
      { P1-1: eslenmis goruntunun bayt uzunlugu; kapsam bolgesi eslemenin
        disinda kaliyorsa (eski/kucuk dosya) akis yoluna dusulur. }
      FGenMapSize: Int64;
      { v3.16 GUVENLIK AGI: paylasimli kilit altindayken bir yazma ilkeli
        cagrilirsa (Windows'ta paylasimli kilit = yalniz okuma, ayni handle
        bile yazamaz) kilit KENDILIGINDEN tam kilide yukseltilir ve
        ReleaseRead'de geri birakilir. Boylece unutulan bir yazma yolu veri
        kaybina ya da EWriteError'a yol acmaz. }
      FAutoWrite: Boolean;
      FReadOnly: Boolean;
      { v3.2: salt-okunur oturumda WAL'den gelen sayfa imajlari. Dosyaya
        YAZILMAZ; okuma bu katmandan karsilanir (crash sonrasi okuma ve
        yazarsiz ikinci surec icin). }
      FRoPages: TDictionary<LongWord, PVdbPage>;
      FRoCount: Integer;
      FBusyMs: Integer;
      FOnSpill: TVdbPageSpillProc;
      FOnMiss: TVdbPageMissProc;
      { OnMiss'in getirdigi pending imajin islem isareti (engine OnMiss
        doldurur). LoadFrame yalniz guncel isleme ait imaji commit setine
        ekler; onceki commit'lerden gelen imaj zaten WAL'dedir. }
      FOnMissMark: LongWord;
      { SKILL9 (Fix 9aa): serbest birakma guvenlik kancasi (bkz. tip). }
      FOnFreeSafe: TVdbFreeSafeFunc;
      { SKILL9 (Fix 9aa): gorunum WAL ucunun gerisindeyken ertelenen
        serbest birakma sayisi (teshis). }
      FDeferredFree: Int64;
      { v3.40: disk dolu/kisa yazma enjeksiyonu (yalniz test). }
      FOnWriteFault: TVdbWriteFaultFunc;
      { R-50: kopya ilerleme kancasi (yalniz test). }
      FOnCopyProbe: TVdbCopyProbeProc;
      FSpillActive: Boolean;
      { P-177: PARALEL SAYFA ON-OKUMA. Slotlar yalnizca cagiran is
        parcacigi tarafindan ele alinir: PrefetchWindow pencereyi doldurup
        VdbParallelForChunked bitene kadar bekler, tuketim sirasinda baska
        is parcacigi bu alanlara dokunmaz. Kilit gerekmez. Yalniz HAM
        dosya baytlari tutulur; sifre cozme, tazelik denetimi ve cerceve
        yonetimi yine ana is parcaciginda (TryPrefetched) yapilir. }
      FPfPages: array of LongWord;   // 0 = slot tuketildi/bos
      FPfData: array of TBytes;      // ham bayt (zarf ya da sayfa)
      FPfValid: array of Boolean;    // isci okumayi tamamladi mi?
      FPfSize: Integer;              // slot basina bayt
      FPfActive: Boolean;
      FPfPagesRead: Int64;           // olcum: on-okunan sayfa sayisi
      FPfWindows: Int64;             // olcum: doldurulan pencere sayisi
      { Ham okuma gecikmesi EWMA'si (us) ve ornek sayisi. On-okuma karari
        bu olcume dayanir; onbellek sicakken paralel yol HIC acilmaz. }
      FPfReadUs: Int64;
      FPfReadSamples: Int64;
      FPfThresholdUs: Integer;
      { Yalniz testler: olcum esigini yok say, paralel yolu zorla. }
      FPfForce: Boolean;
      { Sprint 3.4: sayfa sifreleme. }
      FEncrypted: Boolean;
      FKey: TBytes;
      FSalt: TBytes;
      FKeyCheck: TBytes;
      FPassword: TBytes;
      FHasPassword: Boolean;
      FIterations: Integer;
      FFreshPage: LongWord;
      { v3.1: dosyanin FIZIKSEL boyu (onceden ayrilmis parca dahil).
        Mantiksal boy = RequiredFileSize(FPageCount); kapanista kirpilir. }
      FPhysSize: Int64;
    function HashOf(PageNo: LongWord): LongWord;
    function FindFrame(PageNo: LongWord): Integer;
    procedure HashPut(PageNo: LongWord; Idx: Integer);
    procedure HashDel(PageNo: LongWord);
    procedure HashReset;
    function LoadFrame(PageNo: LongWord; AImage: PVdbPage = nil): Integer;
    function PickVictim: Integer;
    function GetPageInternal(PageNo: LongWord; DoVerify: Boolean;
      out P: PVdbPage): Boolean;
    function OffsetOf(PageNo: LongWord): Int64;
    function RequiredFileSize(PageCount: LongWord): Int64;
    procedure SetupEncryptionForCreate;
    procedure CheckEncryptionOnOpen(const Meta: TVdbPageBuf);
    procedure ReadPageAt(PageNo: LongWord; P: PVdbPage);
    { P-177: on-okuma tamponundan tuket; tamponda yoksa False (normal yol). }
    function TryPrefetched(PageNo: LongWord; P: PVdbPage): Boolean;
    procedure ReadBytesAt(Pos: Int64; var Buf; Len: Integer; PageNo: LongWord);
    { v3.40 / SKILL3 §12.1 (disk dolu): TEK yazma noktasi. Kisa yazmayi
      (disk doldu) ve enjekte edilen yazma hatasini kontrollu `ecIOError`
      istisnasina cevirir. Cagiran cerceve KIRLI kalir; sessizce temiz
      isaretlenmez. }
    procedure WriteBytesChecked(Pos: Int64; const Buf; Len: Integer);
    procedure WritePageAt(PageNo: LongWord; P: PVdbPage);
    function StaleOnDisk(PageNo: LongWord; P: PVdbPage): Boolean;
    function DiskNewerLiveCells(PageNo: LongWord; P: PVdbPage;
      out DiskLive: Integer): Boolean;
    procedure CheckFreshRead(PageNo: LongWord; P: PVdbPage);
    { v3.38 / SKILL3 §5.3: diskten okunan imajin butunlugu. Sihirli sayi
      ve sayfa numarasi her zaman; CRC `VerifyOnRead` acikken denetlenir.
      Bozuk sayfa kontrollu `ecCorrupt` istisnasi uretir - yanlis satir
      uretmek yerine okuma reddedilir. }
    procedure CheckReadImage(PageNo: LongWord; P: PVdbPage);
    function TryRefreshAfterStale: Boolean;
    procedure ExtendFile(out NewPageNo: LongWord);
    procedure GrowTo(Required: Int64);
    procedure TrimToLogical;
    procedure LoadMeta;
    procedure SaveMeta;
    { v3.16: kilit gecisleri. }
    function TakeSharedLock: Boolean;
    { R-51: paylasimli kilit geri ALINAMADI. Fail-closed: kapanmamis okuma
      kapsami da kapatilir (FReadDepth := 0) ve acik "veritabani mesgul"
      hatasi atilir. Boylece `FReadDepth > 0` ile `FLockedShared = False`
      durumu KALICI olarak olusamaz; sonraki AcquireRead kilidi "ic ice"
      sanip sayaci artirip kilitsiz okumaya devam edemez. }
    procedure FailSharedLockLost(const ATag: string);
    procedure LockExclusive;
    { v3.18: `.gen` uzerindeki YAZAR REZERVASYONU (bekleme politikasi
      LockExclusive ile ayni: FBusyMs boyunca 1 ms'de bir yokla). }
    procedure LockReserve;
    { v3.26: rezervasyon birakma tek yerde (bes cagri noktasi). }
    procedure UnlockGen;
    procedure RefreshIfStale;
    { v3.18: FDeferRefresh bayragini YOK SAYAN tazeleme. Yazma yollari
      bunu kullanir: bayat onbellekle yazmak veri kaybi uretir. }
    procedure RefreshIfStaleForce;
    { v3.63 (SKILL5 7.1): acilan fiziksel dosyanin kimligi hala AYNI mi?
      Baska bir surec VACUUM/Compact/Restore/Rekey ile dosyayi degistirdiyse
      (Unix'te acik fd eski inode'a bagli kalir) fail-closed hata verir. }
    procedure EnsureFileIdentity;
    { H28: Windows dizin bildirimi kur/birak (yalniz Windows'ta etkin). }
    procedure ArmDirNotify;
    procedure DropDirNotify;
    { v3.18 DUZELTME — VERI BUTUNLUGU: tazelemeyi VERI dosyasinin tam kilidi
      altinda yapar, sonra kilidi birakir (islemin goruntusu yine sabit
      degildir; yalniz bu okuma penceresi korunur). Rezervasyon (.gen) kilidi
      BUNUN YERINE GECMEZ: baska bir surec tam kilidi tutup WAL'i kisaltirken
      tazeleme yapmak yirtik goruntu ve kisa okuma hatasi uretiyordu. }
    procedure RefreshUnderExclusive;
    { v3.16: yazma ilkelleri icin guvenlik agi (bkz. FAutoWrite). }
    procedure EnsureIoWrite;
    { v3.16: `<db>.gen` degisiklik sayaci. }
    procedure BumpGen;
    { v3.25: sayaci bellek eslemesinden okumak icin. }
    procedure MapGen;
    procedure UnmapGen;
    { P1-1: `.gen` kapsam bolgesini (yoksa) olustur ve sifirla. }
    procedure EnsureScopeArea;
    { v3.31: surecler arasi GRUP FSYNC. `.gen` eslemesinde offset 8'de
      tutulan durabil LSN (fsync'in KAPSADIGI en buyuk LSN). }
    function ReadDurableLsn: LongWord;
    function TrunkGet(var P: PVdbPage): LongWord;   // count
    procedure TrunkSetCount(P: PVdbPage; N: LongWord);
    function TrunkEntry(P: PVdbPage; I: Integer): LongWord;
    procedure TrunkSetEntry(P: PVdbPage; I: Integer; V: LongWord);
    function TrunkNext(P: PVdbPage): LongWord;
    procedure TrunkSetNext(P: PVdbPage; V: LongWord);
    function TrunkMaxOf(P: PVdbPage): LongWord;
    function TrunkGetLsn(P: PVdbPage): LongWord;
    procedure TrunkSetLsn(P: PVdbPage; V: LongWord);
    procedure TrunkUpgradeToV2(P: PVdbPage);
    procedure TrunkInit(P: PVdbPage; PageNo, NextTrunk: LongWord);
    procedure TrunkSeal(P: PVdbPage);
    function TrunkCheck(P: PVdbPage; out Err: string): Boolean;
    { Sprint D (5.1/5.2): serbest liste uyelik indeksi. FreeIndexEnsure
      zinciri dongu/yineleme korumali tarar ve bit kumelerini kurar; zincir
      bozuksa EVdbPageStore firlatir (sessiz onarim YOK). FreeIndexClear
      indeksi gecersiz kilar (dosya acma/kapama, yeniden baslatma). }
    procedure FreeIndexClear;
    { SKILL9 (Fix 1): dis meta benimsendiginde cagrilir. Indeksi hemen
      serbest birakmaz (ucuz yol korunur) ama nesli artirir; FreeIndexValid
      False olur ve indeks zincirden YENIDEN kurulur. }
    procedure FreeIndexInvalidate;
    { Indeks hem hazir hem de guncel nesle ait mi? }
    function FreeIndexValid: Boolean;
    procedure FreeIndexEnsure;
    procedure FreeIndexEnsureSize;
  public
    constructor Create(const APath: string; APoolPages: Integer = VDB_DEF_POOL);
    destructor Destroy; override;

    { ACreate=False ise dosya yoksa hata verir. ACreate=True ise yoksa
      VDB3 dosyasi olusturur, varsa acar. }
    procedure Open(ACreate: Boolean = False);
    procedure Close;

    { v3.2: cok okuyucu / tek yazici.
      AReadOnly=True: dosya salt-okunur acilir ve PAYLASIMLI kilit alinir
      (birden cok okuyucu ayni anda). Yazma denenirse acik hata verir.
      AReadOnly=False: tam kilit; alinamazsa ABusyMs boyunca denenir. }
    procedure OpenEx(ACreate: Boolean; AReadOnly: Boolean;
      ABusyMs: Integer = VDB_DEF_BUSY_MS);
    property ReadOnly: Boolean read FReadOnly;
    property BusyTimeoutMs: Integer read FBusyMs;
    { SKILL9 (Fix 9q): bu oturumda commit edilmemis yazma varken tam tazeleme
      yapilamaz. Motor bu bayragi FInTxn ile birlikte kurar (bkz. SetInTxn).
      Okuma yolu bayrakliyken tazeleme DENEMEZ; yazma yolu tekrarlanabilir
      hata alir. }
    property RefreshBlocked: Boolean read FRefreshBlocked write FRefreshBlocked;
    { P-58c: tek surecli erisim modu. True iken dosya kilidi syscall'lari
      atlanir (bkz. FExclusiveAccess). Varsayilan False. }
    property ExclusiveAccess: Boolean read FExclusiveAccess write FExclusiveAccess;
    property HoldRefreshed: Boolean read FHeldRefreshed;

    { v3.32 TEK DOSYA: kapanista `.gen` (surecler arasi sayac + kapsam
      bolgesi) silinsin mi? Varsayilan False (eski davranis). True iken
      Close, checkpoint basariliysa ve tam kilit HALA bizdeyken dosyayi
      siler: o anda baska bir surec veritabanini acik tutamaz (paylasimli
      kilit de tam kilitle celisir), dolayisiyla acik bir handle'i olan
      surec varken dosya silinmez. Sonraki acilis `.gen`i yeniden uretir;
      durabil LSN 0'dan baslar, yani "fsync edilmis" iddiasi daha KOTU
      degil, yalnizca fazladan bir fsync yapilir. }
    property DropGenOnClose: Boolean read FDropGenOnClose write FDropGenOnClose;

    { v3.36: ayni surecte AYNI dosyaya acik BASKA depo sayisi (kendisi
      haric). Kapanista yan dosya (.wal/.idx) silme karari bunu kullanir:
      baska oturum varken silmek onun acik tutamagini yetim birakir. }
    function OtherOpenSessions: Integer;

    { Test/teshis: VDbSync kilit defterinde bu depo handle'i icin tutulan
      kilit var mi? Hicbir kilidi degistirmez. B-07 hata yolu sizinti
      kapisi bunu kullanir. }
    function LockBookProbe(out AShared: Boolean): Boolean;
    { SKILL9 (Fix 9bd, TESHIS): okuma derinligi. FReadDepth yalniz bir yerde
      1'e kurulur (AcquireRead) ve bir yerde azalir (ReleaseRead); bosta 0
      olmalidir. f9bc olcumu: ana oturum yazma fazi bittikten sonra BOSTA iken
      rd=1 ve veri dosyasinda PAYLASIMLI kilit kaliyor (211 s aclik). Bu alan
      sizintinin hangi ifade grubundan sonra olustugunu test tarafinda
      yakalamak icin okunur; hicbir kilidi degistirmez. }
    function DebugReadDepth: Integer;
    { SKILL9 (Fix 9bf, TESHIS): bosta kalan okuma derinliginin kaynagi. }
    function ReadMarkText: string;
    { Test/teshis: acik yazma islemi rezervasyon derinligi (FHoldDepth).
      Artirma/azaltma 1:1 olmalidir; kapanista sifirlanir. }
    property LockHoldDepth: Integer read FHoldDepth;

    { v3.16: surecler arasi cok yazarlilik.
      Giris: paylasimli kilit birakilir, tam kilit ABusyMs boyunca denenir,
      alininca meta imgasi karsilastirilir ve gerekirse onbellek tazelenir.
      Cikis: tam kilit birakilir, paylasimli kilide donulur.
      Ic ice cagri desteklidir: derinlik 0 -> 1 gecisinde kilit yukseltilir. }
    procedure AcquireWrite;
    { v3.18 dilim 6: acilis icin tam kilit — rezervasyon ALMAZ. }
    procedure AcquireWriteOpen;
    procedure ReleaseWrite;
    { v3.18: acik islem icin YAZAR REZERVASYONU (veri kilidi DEGIL).
      Uzun islem boyunca tutulur; okuyucular etkilenmez. }
    procedure AcquireWriteHold;
    { v3.18: rezervasyonu BEKLETMEDEN dener. True: rezervasyon artik
      BIZDE (FHoldDepth=1). False: baska bir surec tutuyor, hicbir sey
      alinmadi; ISTISNA FIRLATMAZ. Iyimser yazma islemi bu yolla baslar. }
    function TryAcquireWriteHold: Boolean;
    procedure ReleaseWriteHold;
    { v3.18: iyimser islem boyunca okuma yolunun tazelemesini erteler. }
    procedure BeginDeferRefresh;
    procedure EndDeferRefresh;
    { v3.18: gercek veri kilidi penceresi (commit/uygulama aninda). }
    procedure AcquireDataWrite;
    procedure ReleaseDataWrite;
    procedure AcquireRead;
    procedure ReleaseRead;
    { v3.18 DUZELTME — KILITLENME: iyimser yazar commit aninda rezervasyonu
      beklerken PAYLASIMLI kilidi tutarsa iki yazar birbirini kilitler
      (A rezervasyonu tutar + tam kilidi ister; B paylasimliyi tutar +
      rezervasyonu ister). Bu metot, beklemeden ONCE paylasimli kilidi ve
      okuma derinligini birakir. Dogruluk kaybolmaz: cakisma denetimi tam
      kilit altinda TAZE veriyle yapilir (VerifyNoConflict). }
    procedure ReleaseReadForUpgrade;
    function WriteHeld: Boolean;
    { v3.16: guvenlik agi ile ALINAN tam kilidi birakir. Yalnizca
      `EnsureIoWrite` kilit yukseltmesi yaptiysa etkilidir (aksi halde
      no-op). `TVdbPageEngine`'i dogrudan kullanan oturumlar bunu islem
      sonunda CAGRMAK ZORUNDADIR; aksi halde tam kilit oturum boyu
      tutulur ve diger surecler okuyamaz. }
    procedure EndIoWrite;
    { v3.16: meta imzasi degistiginde (baska surec commit etti) cagrilir.
      Motor WAL gorunumunu tazelemek icin baglar. }
    property OnRefreshed: TNotifyEvent read FOnRefreshed write FOnRefreshed;
    { Test/teshis (R-41): ReleaseWrite/ReleaseDataWrite tam kilidi biraktiktan
      HEMEN sonra, paylasimli kilit geri alinmadan ONCE cagrilir. Yalniz
      "paylasimli kilit geri alinamadi" fail-closed yolunu deterministik
      sinamak icindir; uretimde atanmaz. }
    property OnAfterWriteUnlock: TNotifyEvent
      read FOnAfterWriteUnlock write FOnAfterWriteUnlock;

    { v3.18: bu oturumun EN SON gordugu `<db>.gen` degeri. Yalnizca bellek
      okumasidir (diskte yoklama yapmaz). Baska bir surec commit ettiginde
      deger degisir; sema katmani bunu tazelik damgasi olarak kullanir. }
    function GenStamp: QWord;
    { SKILL9 (Fix 9aq, TESHIS): bu deponun su anda hangi kod yolunda
      oldugunu isaretler; aclik teshisinde tum canli depolarla birlikte
      tek hata satirinda dokulur (bkz. VDbStoreStagesText). }
    procedure Trace(const AStage: string);
    { SKILL9 (Fix 9bb, TESHIS): kilit gecisini halka kayda yazar; yalniz
      VDB_LOCKLOG=1 iken calisir. Amac: bosta kalan paylasimli kilidin
      hangi cagridan sonra birakilmadigini olcmek. }
    procedure NoteL(const AWhat: string);
    { SKILL9 (Fix 9bb, TESHIS): son kilit gecislerini tek satir olarak
      dondurur (bkz. NoteL). Kilit hata dokumune eklenir. }
    function LedgerText: string;
    { SKILL9 (Fix 9be, TESHIS): defterin halka DONMEDEN onceki ilk kayitlari
      (en fazla AMax). Sizintinin kaynagini (acilis mi, ilk ifade mi) bulmak
      icin; hata dokumune eklenmez. }
    function LedgerHeadText(AMax: Integer): string;
    { SKILL9 (Fix 9bm, TESHIS): halka defter 16 kayitla dolup dondugu icin
      nadir olaylari (basarisiz commit'in uygulanmis olup olmadigi) tutmak
      uzere dogrudan stdout'a tek satir yazar. Yalniz VDB_LOCKLOG=1 iken. }
    procedure NoteEv(const AWhat: string);
    { P-146: `.gen` degisiklik sayacinin CANLI degeri. GenStamp'tan farkli
      olarak onbellekli FSigGen'i DEGIL, eslenmis sayfayi okur; bu yuzden
      baska bir backend/surecin commit'i ANINDA gorunur. Backend'ler arasi
      okuma damgasi icin public. }
    function ReadGen: QWord;
    { F-45 (SKILL6 01): ReadGen ile ayni degeri okur, ancak "okunamadi"
      durumunu AYIRT eder (True = guvenilir). SERIALIZABLE commit'inde
      dogrulanamayan nesil konservatif olarak reddedilir. }
    function TryReadGen(out AGen: QWord): Boolean;
    { P1-1: KAPSAMLI nesil oku/yaz. Scope < 0 ise GLOBAL sayac kullanilir
      (eski davranis). Tablo kimligi verildiginde yalniz o tabloya yapilan
      commit'ler sayaci ilerletir; ilgisiz tablo commit'i yanlis abort
      uretmez. Esleme yoksa (Unix) akis uzerinden calisir. }
    function ReadGenScope(Scope: Integer): QWord;
    procedure BumpGenScope(Scope: Integer);
    { P1-1: bir commit'in kapsamlari icin nesil ilerletme. ONCE global
      sayac, SONRA kapsam sayaclari artirilir; okuyucunun "global degismediyse
      kapsam da degismedi" cikarimi bu siraya dayanir. }
    procedure BumpCommitGen(const Scopes: array of Integer);
    { P1-1: kapsam bolgesi gercekten kullanilabilir mi? False ise cagiran
      taraf GLOBAL sayaca dusmelidir (kapsamli damga 0 doner ve cakisma
      denetimi atlanir — bu GUVENSIZ olurdu). }
    function GenScopeReady: Boolean;

    { v3.31 SURECLER ARASI GRUP FSYNC. `.gen` eslemesinde offset 8'de
      paylasilan durabil LSN: bir process'in fsync'i bu LSN'e kadar olan
      TUM WAL kayitlarini kapsar. Baska bir process `AwaitDurable`'da
      kendi LSN'i bu degerden kucuk/eşitse fsync'i ATLAYABILIR.

      Monoton artar (yalnizca daha buyuk deger yazilir). Yalnizca fsync
      BASARILI OLDUKTAN SONRA yazilmalidir; aksi halde fsync atlanir ve
      veri kaybi olur. Yazim atomiktir (InterlockedCompareExchange). }
    function DurableLsn: LongWord;
    procedure SetDurableLsn(Value: LongWord);

    { Salt-okunur oturumda WAL'den gelen imaji bellek katmanina alir.
      Diske YAZMAZ; meta sayfa (0) ise mantiksal alanlari tazeler. }
    procedure InstallReadOnlyPage(PageNo: LongWord; P: PVdbPage);
    { v3.18: RO WAL imajlarini bosaltir (baska surec commit etti). }
    procedure ResetReadOnlyImages;
    function ReadOnlyPageCount: Integer;

    { Test/kurtarma: diske HICBIR SEY yazmadan kapat (surec olumu
      simulasyonu). Bellekteki kirli sayfalar ve WAL tamponu atilir. }
    procedure CloseNoFlush;

    { Sayfayi okur ve pinler. Basarisizsa False (sayfa yok / CRC bozuk). }
    function GetPage(PageNo: LongWord; out P: PVdbPage): Boolean;

    { P-73: cerceve INDEKSIyle GetPage/Release — ardarda ayni sayfaya
      yazan yollar (heap PlaceCellKV) satir basina IKINCI FindFrame
      hash aramasini atlar. }
    function GetPageIdx(PageNo: LongWord; out P: PVdbPage;
      out Idx: Integer): Boolean;
    procedure ReleaseIdx(Idx: Integer; Dirty: Boolean = False);

    { Sayfayi CRC/yapi denetimi YAPMADAN okur ve pinler. Yalnizca sayfa
      tipini kesfetmek icin (freelist trunk sayfalari VDbPage formati
      kullanmaz) ve PageInit oncesi kullanilir. Cagiran, icerigi
      PageCheckStruct/PageVerify ile KENDISI dogrulamalidir. }
    function GetRawPage(PageNo: LongWord; out P: PVdbPage): Boolean;

    { Freelist'ten ya da dosya sonundan sayfa ayirir; pinli ve PageInit
      edilmis olarak doner. }
    function AllocPage(PageType: Byte; out PageNo: LongWord;
      out P: PVdbPage): Boolean;

    { Pini birakir. Dirty=True ise sayfa sonraki Flush'ta yazilir. }
    procedure Release(PageNo: LongWord; Dirty: Boolean = False);

    { Sayfayi freelist'e geri verir. Sayfa pinli OLMAMALIDIR.
      SKILL9 (Fix 9aa): artik Boolean doner. False = bu oturumun gorunumu
      WAL ucunun gerisinde oldugu icin serbest birakma ERTELENDI; sayfa
      freelist'e GIRMEDI (bos gorunen sayfa heap sayfasi olarak kalir).
      Cagiran, False halinde sayfayi heap saymaya devam etmelidir. }
    function FreePage(PageNo: LongWord): Boolean;

    { SKILL25: ayni islemde bosaltilmis heap sayfalarini toplu serbest birakir.
      Her sayfa icin FreePage ile ayni guvenlik denetimleri (pin, deferred,
      double-free, trunk/canli sayfa, bayat disk imaji) yapilir; fark yalnizca
      trunk sayfalarinin sayfa basina degil, toplu halde doldurulup bir kez
      muhurlenmesidir. Results[i] = False: sayfa serbest birakilmadi (ertelendi
      ya da gecersiz); cagiran sayfayi heap saymaya devam etmelidir. }
    procedure FreeEmptyPages(const Pages: array of LongWord;
      out Results: array of Boolean);

    { Kirli sayfalari yazar, meta sayfayi gunceller. DoSync=True ise
      fsync eder (P-DUR sozlesmesi: commit fsync eder). }
    procedure Flush(DoSync: Boolean = True; AForceStaleCheck: Boolean = False);

    { Tum pinleri sifirlar ve onbellegi bosaltir (test/kurtarma icin).
      NOT (SKILL8): yalniz TEMIZ cerceveleri atar. Kirli cerceveleri de atan
      bir DropCacheAll denendi ve sema katmani tazelemeden haberdar olmadigi
      icin DDL'i kirdigi goruldu (tests/bench_report); guvenli bir sema
      tazeleme mimarisi eklenene kadar KULLANILMAZ. Ayrinti:
      docs/finalization/ACCELERATED_STABILITY_REPORT.md. }
    procedure DropCache;

    { SKILL9 (Fix 2): TAM yenileme icin onbellek dusurme.
      DropCache'ten farki: KIRLI ve VDbPage imaji OLMAYAN cerceveleri
      (freelist trunk) de atar. Cunku WAL budanmisken diskteki meta yeni
      zinciri gosterir; bellekte kalan eski trunk imaji yeni uyelik
      indeksiyle CELISIR (cift tahsis / 'trunk sihirli sayisi bozuk').
      Guvenlik: once TUM cercevelerde Pins=0 dogrulanir; etkin isleme
      (TxnMark=FTxnId) ait kirli trunk cercevesi varsa HICBIR SEY
      degistirilmeden hata verilir (fail-closed). Kirli NORMAL sayfalar
      korunur: StaleOnDisk / InstallPage LSN karsilastirmasi onlari
      guvenle uzlastirir ve sema katmani bozulmaz. }
    procedure DropCacheForFullRefresh;

    { P1-3: durabilite (fsync) hatasindan sonra BELLEK GORUNUMUNU atar.
      WAL son durabil noktaya geri kirpildigi icin bellekte kalan kirli
      sayfalar GECERSIZDIR; sonraki Flush/Checkpoint bunlari diske yazarsa
      istemciye BASARISIZ bildirilen commit "hayalet commit" olarak kalici
      olurdu. Kirli cerceveler dahil TUM cerceveler birakilir, meta sayfa
      diskteki (durabil) imajdan yeniden yuklenir. Cagiran yeni gorunumu
      (WAL kurtarma + heap dizini) kurmakla yukumludur. Cagri yazma
      kilidi/engel (FEngCs) altinda ve pinli sayfa yokken yapilmalidir. }
    procedure DiscardView;

    { Su anda onbellekte KIRLI olan sayfa numaralari (tekil). Commit
      sirasinda WAL'e yazilacak cerceveleri belirlemek icin. }
    function DirtyPages: TVdbPageNoArray;

    { v3.1: YALNIZCA bu islemde kirletilmis (yerlesik) sayfalar. Commit bunlari
      WAL'e yazar; onceki islemlerde yazilmis sayfalari tekrar yazmaz. }
    function TxnPages: TVdbPageNoArray;
    { TxnPages'in son cagrisindaki i. kirli sayfanin cerceve imajina
      dogrudan isaretci (commit sirasinda gecerli; yeni TxnPages'e kadar). }
    function TxnPagePtr(AIndex: Integer): PVdbPage;
    { v3.1: sayfanin cercevesindeki islem isareti (yerlesik degilse 0). }
    function TxnMarkOf(PageNo: LongWord): LongWord;
    { v3.1: islemi kapat: sonraki kirletmeler yeni islem kimligi alir. }
    procedure EndTxn;
    property TxnId: LongWord read FTxnId;

    { Checkpoint LSN'ini ayarlar; sonraki SaveMeta bu degeri yazar. }
    procedure SetLSN(Value: LongWord);
    { v3.31: onbellek + heap dizininin tutarli oldugu LSN'i isaretler.
      Yalnizca motor cagirir (commit sonu, kurtarma sonu, acilis sonu).
      LoadMeta BUNA DOKUNMAZ — tazeleme oncesi gorunum LSN'i korunur ki
      "WAL budandi, tam tazeleme gerek" karari verilebilsin. }
    procedure SetViewLsn(Value: LongWord);

    { Meta sayfasinin guncel imajini uretir (WAL'e cerceve olarak
      yazmak icin; diske yazmaz). }
    procedure BuildMetaImage(out Buf: TVdbPageBuf);
    { P-62: meta imaji WAL'e yazildiktan sonra cagrilir. FStructDirty
      yalnizca SaveMeta'da sifirlaniyordu; WAL yolunda kalici olarak
      True kaliyordu -> her commit'te gereksiz 4 KB meta cercevesi. }
    procedure ClearStructDirty;

    { Sprint 3.2: checkpoint sonrasi tutarli, bayt-bayt kopya. Meta sayfa
      imaji yeniden uretilir, tum sayfalar onbellek/diskten okunup hedefe
      yazilir. Hedef once .tmp olarak yazilir, fsync edilir, sonra yerine
      gecer; yarim kalmis yedek olusmaz. Kaynak dosya ACILMADAN kopyalanir
      (paylasim kilidi sorunu yok). }
    procedure CopyCommittedTo(const DestPath: string);
    { P-181: artimli yedek. Taban yedek dosyasindan yalnizca taban LSN'inden
      SONRA degismis sayfalar (sayfa basligi LSN > taban LSN) ve meta sayfa
      yeniden yazilir; sonuc yine TEK ve kendi kendine yeterli .odb'dir,
      RESTORE yolu degismez. Taban ile ayni veritabanina (DbId) ve ayni
      sifreleme anahtarina ait olmalidir. }
    procedure CopyCommittedIncrementalTo(const BasePath, DestPath: string;
      out PagesCopied, PagesTotal: LongWord);
    { P-181: VERIFY BACKUP. Yedek dosyasini depo acmadan denetler: baslik,
      meta CRC, dosya boyutu = sayfa sayisi * 4096 ve her sayfanin yapisi +
      CRC'si (sifreli yedekte once zarf cozulur; anahtar uyusmazsa dogrulama
      reddedilir). }
    function VerifyBackupImage(const Path: string; out Report: string): Boolean;
    { v3.2: son checkpoint tabaninin HAM kopyasi (AS OF anlik goruntusu icin).
      CopyCommittedTo'dan farki: bellek onbellegini/gecerli durumu YAZMAZ,
      WAL'i budamaz; diskteki taban imajini bayt bayt kopyalar. Kopya deponun
      KENDI handle'i uzerinden yapilir (dosya tam aralik kilidiyle kilitli;
      baska handle'dan okuma Windows'ta 0 bayt doner). }
    procedure CopyBaseImageTo(const DestPath: string);

    { Sprint 3.4: sayfa sifreleme. Open cagrilmadan ONCE verilmelidir.
      Key 32 bayt AES-256 anahtaridir; Password verilirse PBKDF2-SHA256
      ile dosyaya ozgu tuzdan turetilir. Sifreli dosya anahtarsiz,
      sifresiz dosya anahtarla ACILMAZ (sessiz yanlis yapilandirma yok). }
    procedure SetEncryptionKey(const AKey: TBytes);
    procedure SetEncryptionPassword(const APassword: string);
    function KeyFingerprint: string;

    { WAL kurtarma: sayfa imajini yazar. Onbellekte varsa tazeler ve
      kirli isaretler; yoksa dogrudan dosyaya yazar. PageNo=0 ise meta
      alanlari da tazelenir.

      AViewOnly=True (v3.31 TAZELEME): DISKE YAZMAZ. Yalnizca onbellege
      kurar ve sayfayi TEMIZ isaretler (Dirty=False). Gerekce: tazeleme
      paylasimli kilit altinda calisir; Windows'ta yazma kilit ihlali
      (EWriteError) uretir. Ayrica imaj zaten WAL'de fsync'li - durabil
      kaynak WAL'dir, dosya degil; diskteki surum yazarin commit'inde
      guncellenir. Checkpoint (Truncate) yalniz yazarin Flush'indan
      sonra budandigi icin veri kaybi olmaz. }
    procedure InstallPage(PageNo: LongWord; P: PVdbPage;
      AViewOnly: Boolean = False);

    { SKILL28 P1: checkpoint (yazma kilidi altinda) kurtarma imaji. Sayfa
      onbellekteyse InstallPage(AViewOnly=True) davranisi; degilse kucuk
      onbellege yukleyip tahliye/pending uretmek yerine dogrudan diske yazar.
      WAL truncate'i yalnizca sonraki Flush(DoSync) basarili olursa yapilir. }
    procedure InstallPageCheckpoint(PageNo: LongWord; P: PVdbPage);

    { Sayfa onbellekte mi? (Yukleme/tahliye tetiklemez.) }
    function IsResident(PageNo: LongWord): Boolean;

    { Sayfa gecerli bir freelist trunk sayfasi mi (sihirli sayi + CRC)?
      Heap taramasi VDbPage formatinda OLMAYAN sayfalari bu sekilde ayirt
      eder; aksi halde bozuk sayfa sessizce atlanirdi. }
    function IsTrunkPage(P: PVdbPage): Boolean;

    { Sprint 3.1: freelist'i bastan sona dogrular ve serbest sayfa
      numaralarini dondurur. Denetimler: trunk zinciri dongusuz, her trunk
      kendi numarasini dogru tasir, sayac gecerli, her girdi aralikta,
      girdiler tekrarsiz ve toplam = meta FreeCount. }
    function VerifyFreeList(out FreePages: TVdbPageNoArray;
      out Err: string): Boolean;

    { Freelist'in bas sayfasi (0 = bos). }
    function GetFreeTrunk: LongWord;

    { F-22: serbest listenin TAMAMINI (trunk sayfalari dahil) dondurur.
      Acilis taramasi bu sayfalari heap sayfasi olarak yeniden dizine
      eklememelidir; aksi halde serbest bir sayfaya satir yazilip sonra
      AllocPage ayni sayfayi PageInit ile sifirlayarak onlari sessizce
      siliyordu (F-22). Zincir/trunk bozuksa False ve Err. }
    function CollectFreePages(out Pages: TVdbPageNoArray;
      out Err: string): Boolean;

    { Kirli sayfa tahliyesinden once cagrilacak kanca (write-ahead WAL). }
    property OnSpill: TVdbPageSpillProc read FOnSpill write FOnSpill;

    { Onbellekte bulunmayan sayfa icin alternatif kaynak (WAL tamponu). }
    property OnMiss: TVdbPageMissProc read FOnMiss write FOnMiss;

    { OnMiss'in kaynagi olan pending imajin TxnMark degeri. }
    property OnMissMark: LongWord read FOnMissMark write FOnMissMark;

    { SKILL9 (Fix 9aa): serbest birakma oncesi guvenlik denetimi. }
    property OnFreeSafe: TVdbFreeSafeFunc read FOnFreeSafe write FOnFreeSafe;

    { v3.40 / SKILL3 §12.1: yazma hatasi enjeksiyonu (yalniz test; nil =
      gercek disk). Bkz. TVdbWriteFaultFunc. }
    property OnWriteFault: TVdbWriteFaultFunc
      read FOnWriteFault write FOnWriteFault;

    { R-50: kopya sirasinda her sayfa sonrasi cagrilir (yalniz test). }
    property OnCopyProbe: TVdbCopyProbeProc
      read FOnCopyProbe write FOnCopyProbe;

    { P-177: PARALEL SAYFA ON-OKUMA. AFirst..ALast araligindaki, cerceve
      onbelleginde OLMAYAN ve Skip ile budanmayan sayfalarin HAM baytlarini
      is parcaciklarinda okur. Cagri, tum okumalar bitene kadar doner;
      ardindan GetRawPage/GetPage bu sayfalari tampondan karsilar.
      Cagiran, tarama boyunca surecler arasi okuma kilidini ve FEngCs'i
      tutmalidir (yazma bu sayfalara es zamanli ulasamaz). Ic ice cagri:
      onceki pencere kapatilir. }
    procedure PrefetchWindow(AFirst, ALast: LongWord;
      Skip: PByte; SkipCount: Integer);
    { On-okuma tamponunu bosalt (kalan slotlar serbest birakilir). }
    procedure PrefetchEnd;
    { P-177 olcum: on-okunan sayfa ve pencere sayisi. }
    property PrefetchedPages: Int64 read FPfPagesRead;
    property PrefetchWindows: Int64 read FPfWindows;
    { P-177: ham sayfa okumasinin EWMA gecikmesi (us) ve esik. }
    property ReadLatencyUs: Int64 read FPfReadUs;
    property PrefetchThresholdUs: Integer
      read FPfThresholdUs write FPfThresholdUs;
    { P-177: yalniz testler icin - esigi yok say. }
    property PrefetchForce: Boolean read FPfForce write FPfForce;

    function Stats: TVDbStoreStats;
    function PageSize: Integer;
    function FilePath: string;
    function NextLSN: LongWord;

    property PageCount: LongWord read FPageCount;
    property FreeCount: LongWord read FFreeCount;
    property LSN: LongWord read FLSN;
    property ViewLsn: LongWord read FViewLsn;
    { SKILL9 teshis: StaleOnDisk nedeniyle yazilmadan atilan kirli cerceve
      sayisi (monoton artan sayac). }
    property StaleSkips: Int64 read FStaleSkips;
    { SKILL9 (Fix 9v): InstallPage'in attigi imajlar, iki ayri neden. }
    property DiscardLocalTxn: Int64 read FDiscardLocalTxn;
    property DiscardStaleImage: Int64 read FDiscardStaleImage;
    { SKILL9 (Fix 9w): tazeleme kancasi hatasi yuzunden neslin geri
      alindigi durum sayisi. }
    property RefreshFailures: Int64 read FRefreshFailures;
    { SKILL9 teshis: bu deponun YEREL kilit durumu tek satirda. Zaman asimina
      dusen oturumun kendi kilidi mi sizmis, yoksa kilidi gercekten baska bir
      oturum/handle mi tutuyor ayirt etmek icin. Karar vermez. }
    function LockStateText: string;
    { v3.38: okunan sayfada CRC de denetlensin mi? Varsayilan True.
      Kapatmak bozuk sayfayi sessizce kabul etmek demektir; yalniz olcum
      icin kullanilmalidir. }
    property VerifyOnRead: Boolean read FVerifyOnRead write FVerifyOnRead;
    { v3.1: meta sayfa diskte bayat mi (sayfa sayisi/freelist degisti)?
      Commit yalnizca True iken meta cercevesi yazar; commit LSN'i WAL commit
      kaydinda tasindigi icin degismemis meta imaji gereksizdi. }
    property MetaDirty: Boolean read FMetaDirty;
    { v3.1: meta sayfanin YAPISAL alanlari (sayfa sayisi, freelist) degisti
      mi? Commit karari bunu kullanir. }
    property MetaStructDirty: Boolean read FStructDirty;

    { Sprint 3.4: dosya sifreli mi, anahtar ve tuz (WAL ayni anahtari ve
      tuzu kullanir). }
    property Encrypted: Boolean read FEncrypted;
    property Key: TBytes read FKey;
    { v3 replikasyon kimligi: meta sayfadaki DbId. Tasima grubu basligi
      bu degerle baglanir (IVdbBackend arayuzu DEGISMEZ). }
    property DbId: QWord read FDbId;
    property Salt: TBytes read FSalt;
    { RESTORE dogrulamasi: 16 baytlik anahtar dogrulayici. }
    property KeyCheck: TBytes read FKeyCheck;
  end;

{ SKILL9 (Fix 9v): SUREC GENELI teshis sayaclari. Ayni surecte birden fazla
  oturum (her biri kendi deposuyla) olabildigi icin depo basina sayaclar
  tek basina yetersiz; kaybin hangi oturumda olustugunu gormek icin toplam
  gerekir. Bu sayaclar hicbir karari etkilemez, yalnizca teshis icindir. }
var
  VdbStatStaleDiskSkips: Int64 = 0;
  VdbStatDiscardLocalTxn: Int64 = 0;
  VdbStatDiscardStaleImage: Int64 = 0;
  { SKILL9 (Fix 9w): tazeleme kancasi hata verip neslin geri alindigi
    durumlar. Sifirdan buyukse "bir kez bayat kalmis olabilir" demektir;
    kayip kosularinda bu sayac ile nesil yarisi iliskisi dogrulanir. }
  VdbStatRefreshFail: Int64 = 0;
  { SKILL9 (Fix 9aa): gorunum WAL ucnun gerisindeyken ERTELENEN serbest
    birakma sayisi. Sifirdan buyukse koruma gercekten devreye girmis
    demektir; kayip kosularinda bu sayac ile kaybin iliskisi dogrulanir. }
  VdbStatDeferredFree: Int64 = 0;
  { SKILL9 (Fix 9ab): serbest birakma cagrisi sayaci ve bunlardan kacinin
    cagri ANINDA gorunumu bayatken geldigi. Kayip kosusunda hangi yolun
    tetiklendigini gormek icin; hicbir karari etkilemez. }
  VdbStatFreeCalls: Int64 = 0;
  VdbStatFreeGenStale: Int64 = 0;
  { SKILL9 (Fix 9ab): DoCommit'in 4. adim guvenlik agi (tampon bos -> yalniz
    meta yazildi) kac kez tetiklendi. Satir islemi uygulanmis ama hicbir
    sayfa kirletilmemisse commit "basarili" doner ve satirlar kaybolur;
    bu sayac o yolun gercekten olustugunu gosterir. }
  VdbStatMetaOnlyCommit: Int64 = 0;

{ R-45 (teshis): `.gen` paylasim defterinin kilidi unit acilirken mi
  kuruldu? Deterministtik kapi bunu program basinda (hicbir depo
  acilmadan) sorar; tembel kurulumda False doner. }
function VdbDebugGenRefReady: Boolean;

implementation

{ ------------------------------------------------------------------ yardimci }

{ P-177: ham okuma gecikmesi icin yuksek cozunurluklu saat (us). Unix'te
  GetTickCount64 ms cozunurlugundedir; bu yalnizca on-okuma esigini
  belirledigi icin kaba olmasi guvenli tarafta (esik asilamaz -> seri). }
var
  GPfQpcFreq: Int64 = 0;

function VdbPfNowUs: Int64;
{$IFDEF WINDOWS}
var
  c: Int64;
{$ENDIF}
begin
  {$IFDEF WINDOWS}
  if GPfQpcFreq = 0 then
    QueryPerformanceFrequency(GPfQpcFreq);
  QueryPerformanceCounter(c);
  Result := c * 1000000 div GPfQpcFreq;
  {$ELSE}
  Result := GetTickCount64 * 1000;
  {$ENDIF}
end;

{ R-43: rezervasyon sahipligi icin gecerli is parcacigi kimligi.
  Windows'ta cekirdek kimligi, Unix'te TThread kimligi (VDbXPrims ile ayni
  desen). Yalniz "bu rezervasyon bu thread'in mi?" sorusunu yanitlar. }
function VdbPageStoreThreadId: TThreadID;
begin
  {$IFDEF WINDOWS}
  Result := GetCurrentThreadId;
  {$ELSE}
  Result := TThread.CurrentThread.ThreadID;
  {$ENDIF}
end;

{ C-2: yeni DB kimligi. Surec ici sayac + rastgele + saat + PID karisimi;
  ayni saniyede olusturulan iki veritabani bile farkli kimlik alir. }
var
  GDbIdSeq: QWord = 0;

{ v3.33 DUZELTME (olculen veri kaybi): `.gen` dosyasi, AYNI SUREC icinde
  ayni veritabanina acik baska bir depo varken SILINMEMELIDIR.

  Neden: Close, `.gen`i "tam kilit hala bizdeyken" siliyordu ve bunu
  surecler arasi kilit mantigina dayandiriyordu (baska bir surec ayni
  dosyayi acik tutuyorsa tam kilidi alamaz). Bu varsayim AYNI SUREC
  icindeki ikinci oturum icin GECERSIZ: POSIX kilitleri surec basina
  tutulur, dolayisiyla ayni surecteki iki oturum birbirini kilitle
  engellemez. Olculen sonuc (bench_report BR14): ana oturum acikken
  ayni dosyaya ikinci bir oturum acilip kapatildi, `.gen` silindi; ana
  oturumun FGenStream'i artik var olmayan (unlink edilmis) dosyaya
  bakiyordu. Yeni oturum `.gen`i 0'dan urettigi icin iki oturum FARKLI
  gen kimligi tasidi; RefreshIfStaleForce'un `g = FSigGen` hizli yolu
  hic ateslenmedi, her yazar kendi bayat tam-sayfa imajini WAL'e yazdi
  ve ikinci oturumun alti onayli satiri sessizce kayboldu.

  Cozum: ayni surecte acik depo sayisini tutan bir sayac. `.gen` yalnizca
  bu sayac 1 iken (yani son oturum kapanirken) silinir. Boylece acik bir
  oturumun sayac/kimlik dosyasi ayaklarinin altindan cekilmez; "temiz
  kapanista tek dosya" sozu son oturum kapandiginda aynen korunur. }
var
  GGenRefCs: TRTLCriticalSection;
  GGenRefInit: Boolean = False;
  GGenRefKeys: array of string;
  GGenRefCnts: array of Integer;

procedure GenRefEnsure;
begin
  { R-45: KILIT ARTIK UNIT ACILIRKEN KURULUR (bkz. initialization).
    Eskiden burada tembel kurulum vardi: `if not GGenRefInit then
    InitCriticalSection`. Iki thread ayni anda ilk kez GenRefAdd cagirirsa
    ikisi de `GGenRefInit = False` gorup InitCriticalSection'i IKI KEZ
    cagirabiliyordu; ikinci init paylasim defterinin ic durumunu sifirlar,
    kritik bolge bozulur ve `.gen` sayaci/anahtarlari yarisli guncellenir
    (sessiz veri kaybi riski). Unit initialization tek thread'de ve
    kullanimdan once calistigi icin yaris tanim geregi yoktur. }
end;

function VdbDebugGenRefReady: Boolean;
begin
  Result := GGenRefInit;
end;

function GenRefCanon(const APath: string): string;
begin
  Result := ExpandFileName(APath);
  {$IFDEF WINDOWS}
  { Windows dosya adlari buyuk/kucuk harf duyarsizdir. }
  Result := LowerCase(Result);
  {$ENDIF}
end;

procedure GenRefAdd(const APath: string);
var
  i: Integer;
  k: string;
begin
  GenRefEnsure;
  k := GenRefCanon(APath);
  EnterCriticalSection(GGenRefCs);
  try
    for i := 0 to High(GGenRefKeys) do
      if GGenRefKeys[i] = k then
      begin
        Inc(GGenRefCnts[i]);
        Exit;
      end;
    i := Length(GGenRefKeys);
    SetLength(GGenRefKeys, i + 1);
    SetLength(GGenRefCnts, i + 1);
    GGenRefKeys[i] := k;
    GGenRefCnts[i] := 1;
  finally
    LeaveCriticalSection(GGenRefCs);
  end;
end;

procedure GenRefDrop(const APath: string);
var
  i: Integer;
  k: string;
begin
  if not GGenRefInit then Exit;
  k := GenRefCanon(APath);
  EnterCriticalSection(GGenRefCs);
  try
    for i := 0 to High(GGenRefKeys) do
      if GGenRefKeys[i] = k then
      begin
        if GGenRefCnts[i] > 0 then Dec(GGenRefCnts[i]);
        Exit;
      end;
  finally
    LeaveCriticalSection(GGenRefCs);
  end;
end;

{ Bu yolda acik BANA AIT OLMAYAN depo sayisi. >0 ise `.gen` silinmez. }
function GenRefOthers(const APath: string): Integer;
var
  i: Integer;
  k: string;
begin
  Result := 0;
  if not GGenRefInit then Exit;
  k := GenRefCanon(APath);
  EnterCriticalSection(GGenRefCs);
  try
    for i := 0 to High(GGenRefKeys) do
      if (GGenRefKeys[i] = k) and (GGenRefCnts[i] > 1) then
        Result := GGenRefCnts[i] - 1;
  finally
    LeaveCriticalSection(GGenRefCs);
  end;
end;

function NewDbStoreId: QWord;
begin
  Inc(GDbIdSeq);
  { Global RNG'ye (RandSeed) YAZILMAZ: kitaplik, uygulamanin rastgele
    dizisini degistirmemeli. Benzersizlik PID + saat + surec ici sayac
    + RandSeed'in o anki degerinden karisimla saglanir; surec ici sayac
    ayni milisaniyedeki iki olusturmayi bile ayirir. }
  Result := QWord(GetTickCount64) * QWord(6364136223846793005)
    xor (QWord(StrToInt64Def(VDbProcessToken, 0)) shl 17)
    xor (GDbIdSeq * QWord(2654435761))
    xor QWord(RandSeed);
  if Result = 0 then Result := 1;
end;

function TVDbPageStore.OffsetOf(PageNo: LongWord): Int64;
begin
  if FEncrypted then
  begin
    if PageNo = 0 then
      Result := 0
    else
      Result := VDB_PAGE_SIZE + Int64(PageNo - 1) * VDB_ENC_ENVELOPE;
  end
  else
    Result := Int64(PageNo) * VDB_PAGE_SIZE;
end;

function TVDbPageStore.RequiredFileSize(PageCount: LongWord): Int64;
begin
  if PageCount < 1 then PageCount := 1;
  if FEncrypted then
    Result := VDB_PAGE_SIZE + Int64(PageCount - 1) * VDB_ENC_ENVELOPE
  else
    Result := Int64(PageCount) * VDB_PAGE_SIZE;
end;

{ ================================================================ hash tablo }

function TVDbPageStore.HashOf(PageNo: LongWord): LongWord; inline;
begin
  Result := (PageNo * LongWord(2654435761)) and FHashMask;
end;

function TVDbPageStore.FindFrame(PageNo: LongWord): Integer;
var
  h: LongWord;
begin
  Result := -1;
  if PageNo = 0 then Exit;
  h := HashOf(PageNo);
  while FHashKey[h] <> 0 do
  begin
    if FHashKey[h] = PageNo then
    begin
      Result := FHashVal[h];
      Exit;
    end;
    h := (h + 1) and FHashMask;
  end;
end;

procedure TVDbPageStore.HashPut(PageNo: LongWord; Idx: Integer);
var
  h: LongWord;
begin
  h := HashOf(PageNo);
  while FHashKey[h] <> 0 do
    if FHashKey[h] = PageNo then
    begin
      FHashVal[h] := Idx;
      Exit;
    end
    else
      h := (h + 1) and FHashMask;
  FHashKey[h] := PageNo;
  FHashVal[h] := Idx;
end;

procedure TVDbPageStore.HashDel(PageNo: LongWord);
var
  h, j: LongWord;
  k, v: LongWord;
  vi: Integer;
begin
  h := HashOf(PageNo);
  while FHashKey[h] <> 0 do
  begin
    if FHashKey[h] = PageNo then
    begin
      FHashKey[h] := 0;
      { Dogrusal sondalama: kumeyi onarmak icin sonraki kayitlari tasi. }
      j := (h + 1) and FHashMask;
      while FHashKey[j] <> 0 do
      begin
        k := FHashKey[j];
        vi := FHashVal[j];
        FHashKey[j] := 0;
        v := k;
        HashPut(v, vi);
        j := (j + 1) and FHashMask;
      end;
      Exit;
    end;
    h := (h + 1) and FHashMask;
  end;
end;

procedure TVDbPageStore.HashReset;
var
  i: Integer;
begin
  for i := 0 to High(FHashKey) do
    FHashKey[i] := 0;
end;

{ ==================================================================== yasam }

{ SKILL9 (Fix 9aq, TESHIS): surec icindeki canli depo orneklerinin
  kayit defteri. Aclik kosusunda "hangi oturum hangi kod yolunda, hangi
  kilitleri tutuyor" sorusunu tek hata satirindan cevaplamak icin. } 
var
  GStgSlots: array[0..63] of TVdbPageStore;
  GStgCs: TRTLCriticalSection;
  GStgCsInit: Boolean = False;

procedure StgAdd(S: TVdbPageStore);
var
  i: Integer;
begin
  if not GStgCsInit then Exit;
  EnterCriticalSection(GStgCs);
  try
    for i := 0 to High(GStgSlots) do
      if GStgSlots[i] = nil then
      begin
        GStgSlots[i] := S;
        Break;
      end;
  finally
    LeaveCriticalSection(GStgCs);
  end;
end;

procedure StgDel(S: TVdbPageStore);
var
  i: Integer;
begin
  if not GStgCsInit then Exit;
  EnterCriticalSection(GStgCs);
  try
    for i := 0 to High(GStgSlots) do
      if GStgSlots[i] = S then GStgSlots[i] := nil;
  finally
    LeaveCriticalSection(GStgCs);
  end;
end;

function VDbStoreStagesText: string;
var
  i: Integer;
  S: TVdbPageStore;
  one: string;
  sh: Boolean;
  ownOk: Boolean;
begin
  Result := '';
  if not GStgCsInit then Exit;
  for i := 0 to High(GStgSlots) do
  begin
    S := GStgSlots[i];
    if S = nil then Continue;
    { SKILL9 (Fix 9at): 'yas' = bu asamaya kac ms once girildi, 'n' = kac
      kez asama degistirdi. Yas buyuk + n kucuk -> store GERCEKTEN o adimda
      takilmis; n buyuk -> ayni asamaya defalarca donuyor (dongu). }
    one := Format('s%d:%s yas=%d n=%d excl=%d auto=%d hold=%d res=%d dw=%d rd=%d wd=%d',
      [i, S.FStage, Int64(GetTickCount64) - Int64(S.FStageAt), Int64(S.FStageSeq),
       Ord(S.FLockedExcl), Ord(S.FAutoWrite), S.FHoldDepth,
       Ord(S.FReserved), S.FDataWriteDepth, S.FReadDepth, S.FWriteDepth]);
    if S.FStream <> nil then
    begin
      one := one + Format(' h=%d', [S.FStream.Handle]);
      { SKILL9 (Fix 9at) BAYRAK/OS KARSILASTIRMASI: defter (book) disinda
        GERCEK isletim sistemi kilidi de sorulur. os=S iken FLockedShared
        False ise bayrak ile OS ayrisiktir; tam bu ayrisiklik bir donem
        (Fix 9aj/9ak) aclik uretiyordu. os: - yok, S paylasimli, X tam. }
      ownOk := VDbLockHeld(S.FStream, sh);
      if not ownOk then
        one := one + ' os=-'
      else if sh then
        one := one + ' os=S'
      else
        one := one + ' os=X';
    end;
    if S.FGenStream <> nil then
      one := one + Format(' g=%d', [S.FGenStream.Handle]);
    { SKILL9 (Fix 9bb): kilit defteri (bkz. NoteL); yalniz VDB_LOCKLOG=1. }
    if S.LedgerText <> '' then
      one := one + ' rlog=' + S.LedgerText;
    if Result = '' then Result := one else Result := Result + ' | ' + one;
  end;
  { Fix 9aw: motorun fsync adimi da dokumde gorunsun (bkz. VDbSyncProbe). }
  Result := Result + ' senk=' + VDbSyncProbeText;
end;

constructor TVDbPageStore.Create(const APath: string;
  APoolPages: Integer);
var
  i, need: Integer;
begin
  inherited Create;
  { R-A-11: kilit yuvasi govdenin basinda kurulur; boylece kurulumun
    geri kalani hata verse bile Destroy guvenli temizlik yapar. }
  FWriteCsInit := False;
  InitCriticalSection(FWriteCs);
  FWriteCsInit := True;
  FPath := APath;
  { v3.38: okuma yolunda CRC denetimi varsayilan ACIK. }
  FVerifyOnRead := True;
  { P-177: on-okuma varsayilanlari - esik asilmadikca paralel yol kapali. }
  FPfThresholdUs := VDB_PF_MIN_READ_US;
  FPfForce := False;
  FPfReadUs := 0;
  FPfReadSamples := 0;
  if APoolPages < 8 then APoolPages := 8;
  if APoolPages > VDB_MAX_POOL then APoolPages := VDB_MAX_POOL;
  FPoolPages := APoolPages;
  SetLength(FFrames, FPoolPages);
  for i := 0 to FPoolPages - 1 do
  begin
    FFrames[i].PageNo := 0;
    FFrames[i].Pins := 0;
    FFrames[i].Dirty := False;
    FFrames[i].Ref := False;
  end;
  need := 64;
  while need < (FPoolPages * 2) do need := need * 2;
  SetLength(FHashKey, need);
  SetLength(FHashVal, need);
  FHashMask := LongWord(need - 1);
  HashReset;
  FClock := 0;
  FLSN := 0;
  FTxnId := 1;
  FTxnDirtyCount := 0;
  FIterations := VDB_ENC_ITER;
  { v3.16: kilit durumu. }
  FWriteDepth := 0;
  FDataWriteDepth := 0;  { P-184 }
  FReadDepth := 0;
  FLedgerIx := 0;
  FLedgerHeadN := 0;
  { B-05: rezervasyon derinligi de nesne olusturulurken sifirdir. }
  FHoldDepth := 0;
  { R-43: sahiplik etiketi de sifir. }
  FHoldOwner := 0;
  FLockedShared := False;
  FLockedExcl := False;
  FStage := 'yeni';
  FStageAt := GetTickCount64;
  FAutoWrite := False;
  FDropGenOnClose := False;
  FSessionMarker := nil;
  { v3.33: bu depo yasarken `.gen`in ayaklarimizin altindan silinmesini
    onlemek icin surec ici kayit. Destroy'da dusurulur. }
  GenRefAdd(FPath);
  StgAdd(Self);
end;

destructor TVDbPageStore.Destroy;
var
  p: PVdbPage;
begin
  try
    Close;
  except
    { yikici hata firlatmaz }
  end;
  DropDirNotify;
  if FRoPages <> nil then
  begin
    for p in FRoPages.Values do
      FreeMem(p);
    FreeAndNil(FRoPages);
  end;
  FRoCount := 0;
  if FWriteCsInit then
    DoneCriticalSection(FWriteCs);
  { v3.33: Close calistiktan SONRA kayittan dusurulur; boylece kendi
    Close'u hala "son oturum" sayilir ve `.gen`i silebilir. }
  FreeAndNil(FSessionMarker);
  GenRefDrop(FPath);
  StgDel(Self);
  inherited Destroy;
end;

procedure TVDbPageStore.Trace(const AStage: string);
begin
  FStage := AStage;
  FStageAt := GetTickCount64;
  Inc(FStageSeq);
end;

{ SKILL9 (Fix 9bb, TESHIS): kilit defteri. Yalniz VDB_LOCKLOG=1 iken
  doldurulur; her gecis tek satir, halka 16 kayit. Amac: bosta kalan
  paylasimli kilidin hangi cagridan sonra birakilmadigini olcmek.

  SKILL22 (P2): ortam degiskeni COZULDUGUNDE BIR KEZ okunur. Onceki surum
  her `NoteL` cagrisinda `GetEnvironmentVariable` + `Trim` yapiyordu; bu iki
  islem Windows'ta ~18 us suruyor ve NoteL sicak yolda (her okuma/yazma
  gecisinde 5 kez) cagriliyor. Olculen: 100k satirlik tek tx bulk INSERT'te
  satir basina ~90 us, yani bulk_insert maliyetinin TAMAMI bu teshis
  defterinin ortam sorgusuydu. Defter kapaliyken maliyet artik tek bir
  tamsayi okumasidir; davranis aynidir (deger surec boyunca sabittir). }
var
  GLockLogCache: Integer = -1; { -1: henuz cozulmedi, 0: kapali, 1: acik }

function LockLogOn: Boolean;
var
  v: string;
begin
  if GLockLogCache >= 0 then
    Exit(GLockLogCache = 1);
  v := Trim(SysUtils.GetEnvironmentVariable('VDB_LOCKLOG'));
  if (v = '1') or SameText(v, 'true') then
    GLockLogCache := 1
  else
    GLockLogCache := 0;
  Result := GLockLogCache = 1;
end;

procedure TVDbPageStore.NoteL(const AWhat: string);
var
  s: string;
begin
  if not LockLogOn then Exit;
  s := Format('%s rd=%d sh=%d ex=%d wd=%d dw=%d hd=%d t%d',
    [AWhat, FReadDepth, Ord(FLockedShared), Ord(FLockedExcl),
     FWriteDepth, FDataWriteDepth, FHoldDepth,
     {$IFDEF WINDOWS}GetCurrentThreadId{$ELSE}0{$ENDIF}]);
  FLedger[FLedgerIx] := s;
  FLedgerIx := (FLedgerIx + 1) mod Length(FLedger);
  if FLedgerHeadN <= High(FLedgerHead) then
  begin
    FLedgerHead[FLedgerHeadN] := s;
    Inc(FLedgerHeadN);
  end;
end;

procedure TVDbPageStore.NoteEv(const AWhat: string);
begin
  if not LockLogOn then Exit;
  WriteLn('BILGI ev ', AWhat, ' t', GetCurrentThreadId);
end;

function TVDbPageStore.LedgerHeadText(AMax: Integer): string;
var
  i, n: Integer;
begin
  Result := '';
  if not LockLogOn then Exit;
  n := FLedgerHeadN;
  if (AMax > 0) and (n > AMax) then n := AMax;
  for i := 0 to n - 1 do
  begin
    if Result <> '' then Result := Result + ' | ';
    Result := Result + FLedgerHead[i];
  end;
end;

function TVDbPageStore.LedgerText: string;
var
  i, ix: Integer;
begin
  Result := '';
  if not LockLogOn then Exit;
  for i := 0 to Length(FLedger) - 1 do
  begin
    ix := (FLedgerIx + i) mod Length(FLedger);
    if FLedger[ix] = '' then Continue;
    if Result <> '' then Result := Result + ' | ';
    Result := Result + FLedger[ix];
  end;
end;

procedure TVDbPageStore.SetEncryptionKey(const AKey: TBytes);
begin
  if Length(AKey) <> VDB_ENC_KEY_LEN then
    raise EVdbPageStore.Create(Format(
      'sifreleme anahtari %d bayt (beklenen %d)', [Length(AKey), VDB_ENC_KEY_LEN]));
  FKey := Copy(AKey, 0, Length(AKey));
  FHasPassword := False;
  FPassword := nil;
end;

procedure TVDbPageStore.SetEncryptionPassword(const APassword: string);
begin
  if APassword = '' then
    raise EVdbPageStore.Create('bos parola');
  FPassword := VDbCryptStrToBytes(APassword);
  FKey := nil;
  FHasPassword := True;
end;

function TVDbPageStore.KeyFingerprint: string;
begin
  if Length(FKey) > 0 then
    Result := VDbPageKeyFingerprint(FKey)
  else
    Result := '';
end;

procedure TVDbPageStore.SetupEncryptionForCreate;
begin
  if FHasPassword then
  begin
    FSalt := VDbPageNewSalt;
    FKey := VDbPageKeyFromPassword(FPassword, FSalt, FIterations);
  end
  else if Length(FKey) > 0 then
    FSalt := VDbPageNewSalt
  else
    FSalt := nil;
  FEncrypted := Length(FKey) > 0;
  if FEncrypted then
    FKeyCheck := VDbPageKeyCheck(FKey)
  else
    FKeyCheck := nil;
end;

procedure TVDbPageStore.CheckEncryptionOnOpen(const Meta: TVdbPageBuf);
var
  flags: LongWord;
  stored, computed: TBytes;
  i: Integer;
begin
  Move(Meta[VDB_META_FLAGS], flags, SizeOf(flags));
  if (flags and VDB_META_FLAG_ENC) <> 0 then
  begin
    SetLength(FSalt, VDB_ENC_SALT_LEN);
    Move(Meta[VDB_META_SALT], FSalt[0], VDB_ENC_SALT_LEN);
    Move(Meta[VDB_META_ITER], FIterations, SizeOf(FIterations));
    if FIterations < 1 then FIterations := VDB_ENC_ITER;
    if FHasPassword then
      FKey := VDbPageKeyFromPassword(FPassword, FSalt, FIterations);
    if Length(FKey) = 0 then
      raise EVdbPageStore.Create(
        'sifreli veritabani: anahtar gerekli (SetEncryptionKey/Password)');
    SetLength(stored, VDB_ENC_CHECK_LEN);
    Move(Meta[VDB_META_KEYCHECK], stored[0], VDB_ENC_CHECK_LEN);
    computed := VDbPageKeyCheck(FKey);
    for i := 0 to VDB_ENC_CHECK_LEN - 1 do
      if stored[i] <> computed[i] then
        raise EVdbPageStore.Create(
          'yanlis anahtar: sifre cozme reddedildi (anahtar dogrulayici tutmadi)');
    FKeyCheck := computed;
    FEncrypted := True;
  end
  else
  begin
    if (Length(FKey) > 0) or FHasPassword then
      raise EVdbPageStore.Create(
        'dosya sifresiz: anahtar verilmemeli (once ALTER/yeni dosya ile sifreleyin)');
    FEncrypted := False;
    FSalt := nil;
    FKeyCheck := nil;
  end;
end;

procedure TVDbPageStore.LoadMeta;
var
  buf: TVDbPageBuf;
  magic, ver: LongWord;
  ps: Word;
  crc: LongWord;
  q: PLongWord;
  fileLen: Int64;
  diskPages, diskTrunk, diskFree, diskLsn: LongWord;
begin
  if FStream.Size < VDB_PAGE_SIZE then
    raise EVdbPageStore.Create('dosya cok kucuk (baslik sayfasi yok)');
  FStream.Position := 0;
  FStream.ReadBuffer(buf, VDB_PAGE_SIZE);
  Move(buf[0], magic, SizeOf(magic));
  if magic = VDB_V2_MAGIC then
    raise EVdbPageStore.Create(
      'v2 formati: bu dosya VDB v3 degil. MIGRATE TO v3 calistirin.');
  if magic <> VDB_FILE_MAGIC then
    raise EVdbPageStore.Create(Format('gecersiz dosya sihirli sayisi: $%.8x', [magic]));
  Move(buf[4], ver, SizeOf(ver));
  if (ver <> VDB_FILE_VER) and (ver <> VDB_FILE_VER_V3) and
     (ver <> VDB_FILE_VER_V4) then
    raise EVdbPageStore.Create(Format('desteklenmeyen surum: %d (beklenen %d)',
      [ver, VDB_FILE_VER]));
  Move(buf[8], ps, SizeOf(ps));
  if ps <> VDB_PAGE_SIZE then
    raise EVdbPageStore.Create(Format('sayfa boyu %d (beklenen %d)',
      [ps, VDB_PAGE_SIZE]));
  q := PLongWord(@buf[VDB_PAGE_BODY_END]);
  crc := q^;
  if VDbCrc32Of(buf, VDB_PAGE_BODY_END) <> crc then
    raise EVdbPageStore.Create('baslik sayfasi CRC tutmadi (bozuk dosya)');
  { SKILL9 (KRITIK): META ARTIK MONOTON BENIMSENIR. Diskteki baslik sayfasi
    YALNIZ Flush/SaveMeta aninda yazilir; WAL ile commit eden bir oturumun
    bellegi ondan ILERIDEDIR (ornek: olculen yeni sayfa 26; baslik hala
    26 sayfa diyordu). Eski kod kosulsuz diskteki degerleri aliyordu: her
    tazelemede FPageCount/FLSN GERIYE dusuyor, AllocPage ayni sayfa
    numarasini ikinci kez tahsis ediyor ve canli satirlari eziyordu
    (olculen: 'freelist tutarsiz: sayfa 26 ... 2 canli hucre').
    Kural: disk meta BELLEKTEN ESKI DEGILSE (diskLsn >= FLSN) benimsenir;
    aksi halde bellek korunur. Sayfa sayaci ve LSN asla geri gitmez. }
  Move(buf[12], diskPages, SizeOf(diskPages));
  Move(buf[16], diskTrunk, SizeOf(diskTrunk));
  Move(buf[20], diskFree, SizeOf(diskFree));
  Move(buf[24], diskLsn, SizeOf(diskLsn));
  if (diskLsn > FLSN) or
     ((diskLsn = FLSN) and (diskPages > FPageCount)) then
  begin
    { R-46: esitlikte SAYFA SAYISI BUYUK OLAN kazanir. Eskiden `>=` idi:
      ayni LSN ile diskte daha KUCUK bir sayfa sayisi yazilmis olsa (baska
      oturumun eski SaveMeta'si ya da kesilmis yazim) FPageCount geri
      duser, AllocPage canli sayfayi yeniden tahsis eder ve satirlari ezerdi. }
    FPageCount := diskPages;
    FFreeTrunk := diskTrunk;
    FFreeCount := diskFree;
    FLSN := diskLsn;
    { Dis zincir benimsendi -> bellektedeki uyelik indeksi gecersiz. }
    FreeIndexInvalidate;
  end
  else
  begin
    { Disk meta BELLEKTEN ESKI: hicbir alan benimsenmez. Sayfa sayaci ile
      freelist'in ayni kaynaktan gelmesi ZORUNLU oldugu icin kismi benimseme
      yapilmaz (yoksa sayfa numaralari ile zincir uyusmaz). }
  end;
  Move(buf[28], FCreated, SizeOf(FCreated));
  Move(buf[VDB_META_DBID], FDbId, SizeOf(FDbId));
  CheckEncryptionOnOpen(buf);
  fileLen := FStream.Size;
  if fileLen < RequiredFileSize(FPageCount) then
    raise EVdbPageStore.Create(Format(
      'dosya kesik: %d bayt, baslikta %d sayfa yaziyor',
      [fileLen, FPageCount]));
  if FPageCount < 1 then
    raise EVdbPageStore.Create('baslikta sayfa sayisi 0');
  { v3.11/v3.13: eski (surum 3 veya 4) baslik, YAZILABILIR oturumda HEMEN
    guncel surume yukseltilir. Aksi halde bu dosyaya yeni govdeli satir
    yazildiktan sonra eski bir ikili dosyayi acip satirlari sessizce yanlis
    cozebilirdi. Salt-okunur oturum yazmadigi icin yukseltme gerekmez. }
  if ((ver = VDB_FILE_VER_V3) or (ver = VDB_FILE_VER_V4)) and not FReadOnly then
    SaveMeta;
  { v3.16: tazeleme imkasi icin son gorulen HAM meta imaji. SaveMeta
    yukarida cagrildiysa imza orada guncellenir; cagrilmadiysa burada. }
  if Length(FMetaSig) <> VDB_PAGE_SIZE then
  begin
    SetLength(FMetaSig, VDB_PAGE_SIZE);
    Move(buf[0], FMetaSig[0], VDB_PAGE_SIZE);
  end
  else
    Move(buf[0], FMetaSig[0], VDB_PAGE_SIZE);
  { SKILL9 (Fix 1): uyelik indeksi yalniz disk zinciri BENIMSENDIGINDE
    gecersizlesir (yukarida). Burada kosulsuz gecersizlestirmek her
    tazelemede zincirin bastan taranmasina yol acardi. }
  FSigLSN := FLSN;
end;

procedure TVDbPageStore.SaveMeta;
var
  buf: TVDbPageBuf;
  crc: LongWord;
  q: PLongWord;
  magic, ver: LongWord;
  ps: Word;
  flags: LongWord;
  hdr: TVDbPageBuf;
  diskLsn, diskPages: LongWord;
begin
  { v3.2: salt-okunur oturum meta sayfayi YAZMAZ. }
  if FReadOnly then Exit;
  { v3.16 guvenlik agi: paylasimli kilit altinda yazilamaz -> tam kilide
    yukselt (acilis gibi zaten tam kilitli durumlarda dokunmaz). }
  EnsureIoWrite;
  { v3.40 / SKILL3 §12: BASKA OTURUMUN DAHA YENI META IMAJI EZILMEZ.
    Bir yazarin gorunumu bayat olabilir (baska bir surec commit edip
    kapanmis, `.wal`i budamistir). Bu durumda kendi dusuk LSN'ini ve sayfa
    sayisini yazmak iki turlu bozulma uretir:
      - LSN geriye giderse diskteki daha yeni sayfalar `gorunum LSN`den
        buyuk kalir ve veritabani yeniden acilista OKUNAMAZ hale gelir,
      - sayfa sayisi geriye giderse onayli sayfalar mantiksal olarak
        kirpilir (veri kaybi).
    Bu yuzden meta yazilirken LSN ve sayfa sayisi MONOTON artirilir; disk
    daha ilerideyse onun degerleri (ve o sayfa sayisina ait freelist basi)
    benimsenir. Meta sayfa her zaman DUZ metindir (magic okunabilir). }
  if FStream.Size >= VDB_PAGE_SIZE then
  begin
    FStream.Position := 0;
    FStream.ReadBuffer(hdr, VDB_PAGE_SIZE);
    if PLongWord(@hdr[0])^ = VDB_FILE_MAGIC then
    begin
      diskLsn := PLongWord(@hdr[24])^;
      diskPages := PLongWord(@hdr[12])^;
      { SKILL9: meta BIR BUTUN olarak benimsenir. Diskin LSN'i ilerideyse
        onun sayfa sayisi ve o sayfa sayisina ait freelist basi birlikte
        alinir; aksi halde sayfa numaralari ile zincir uyusmaz.
        R-46: ESITLIKTE de sayfa sayisi buyuk olan kazanir; aksi halde
        diskte ayni LSN ile daha ileri bir sayfa sayisi varken bellekten
        daha kucuk deger yazilir ve canli sayfalar mantiksal olarak
        kirpilirdi (bkz. LoadMeta'daki ayni kural). }
      if (diskLsn > FLSN) or
         ((diskLsn = FLSN) and (diskPages > FPageCount)) then
      begin
        FLSN := diskLsn;
        FPageCount := diskPages;
        FFreeTrunk := PLongWord(@hdr[16])^;
        FFreeCount := PLongWord(@hdr[20])^;
        FreeIndexInvalidate;
      end;
    end;
  end;
  FillChar(buf, SizeOf(buf), 0);
  magic := VDB_FILE_MAGIC;
  ver := VDB_FILE_VER;
  ps := VDB_PAGE_SIZE;
  Move(magic, buf[0], SizeOf(magic));
  Move(ver, buf[4], SizeOf(ver));
  Move(ps, buf[8], SizeOf(ps));
  Move(FPageCount, buf[12], SizeOf(FPageCount));
  Move(FFreeTrunk, buf[16], SizeOf(FFreeTrunk));
  Move(FFreeCount, buf[20], SizeOf(FFreeCount));
  Move(FLSN, buf[24], SizeOf(FLSN));
  Move(FCreated, buf[28], SizeOf(FCreated));
  Move(FDbId, buf[VDB_META_DBID], SizeOf(FDbId));
  if FEncrypted then
  begin
    if Length(FSalt) = VDB_ENC_SALT_LEN then
      Move(FSalt[0], buf[VDB_META_SALT], VDB_ENC_SALT_LEN);
    Move(FIterations, buf[VDB_META_ITER], SizeOf(FIterations));
    if Length(FKeyCheck) = VDB_ENC_CHECK_LEN then
      Move(FKeyCheck[0], buf[VDB_META_KEYCHECK], VDB_ENC_CHECK_LEN);
    flags := VDB_META_FLAG_ENC;
    Move(flags, buf[VDB_META_FLAGS], SizeOf(flags));
  end;
  crc := VDbCrc32Of(buf, VDB_PAGE_BODY_END);
  q := PLongWord(@buf[VDB_PAGE_BODY_END]);
  q^ := crc;
  FStream.Position := 0;
  WriteBytesChecked(0, buf, VDB_PAGE_SIZE);
  { v3.16: yazdigimiz imaj artik "son gorulen" imajdir. }
  if Length(FMetaSig) <> VDB_PAGE_SIZE then
    SetLength(FMetaSig, VDB_PAGE_SIZE);
  Move(buf[0], FMetaSig[0], VDB_PAGE_SIZE);
  FSigLSN := FLSN;
  FMetaDirty := False;
  FStructDirty := False;
end;

procedure TVDbPageStore.Open(ACreate: Boolean);
begin
  OpenEx(ACreate, False, VDB_DEF_BUSY_MS);
end;

{ ---------------------------------------------------------------- v3.16 }
{ v3.18 — AC KALMAYI ONLEME (adil kuyruk yerine yazar oncelikli yoklama).
  Kesin FIFO surecler arasi bir kuyruk dosyasi gerektirir; onun yerine
  yoklama araliklari ASIMETRIK yapilir: YAZAR 1 ms'de bir dener, OKUYUCU
  ustel artan araliklarla (1,2,4,...50 ms) dener. Paylasimli kilit zaten
  islem basina tutuldugu icin okuyucu kisa araliklarla birakir; yazar bu
  boslukta en gec birkac ms icinde girer. Boylece surekli okuyucu yuku
  altinda yazar acliga dusmez (olculdu: lockchk "yazar acligi" bolumu). }

function TVDbPageStore.TakeSharedLock: Boolean;
var
  t0: QWord;
  bekle: Integer;
begin
  Result := VDbLockStream(FStream, True);
  if Result then Exit;
  t0 := GetTickCount64;
  bekle := 1;
  repeat
    Sleep(bekle);
    Result := VDbLockStream(FStream, True);
    if Result then Exit;
    if bekle < 50 then bekle := bekle * 2;
  until GetTickCount64 - t0 >= QWord(FBusyMs);
end;

{ R-51: bakin bildirim. Kilit geri alinamadi -> oturum artik kilitli
  DEGIL. Okuma kapsami sifirlanir; cagiran yol istisnayi yukari tasir.
  `ReleaseRead` FReadDepth = 0 gorunce 'rr:bos' ile zararsiz cikar, yani
  sifirlama kilit defterini bozmaz. }
procedure TVDbPageStore.FailSharedLockLost(const ATag: string);
begin
  FReadDepth := 0;
  FReadMark := '';
  NoteL(ATag + ':sh-yok');
  raise EVdbPageStore.Create(Format(
    'veritabani mesgul: paylasimli kilit %d ms icinde geri alinamadi ' +
    '(baska bir surec tam kilitli): %s', [FBusyMs, FPath]));
end;

{ Tam (yazma) kilidini alir; alinamazsa FBusyMs sonunda ACIK hata verir.
  Yoklama 1 ms: yazar okuyucudan DAHA SIK dener (bkz. TakeSharedLock). }
procedure TVDbPageStore.LockExclusive;
var
  t0: QWord;
  ownHeld, ownShared: Boolean;
  ownCode: Integer;
begin
  { SKILL9 (Fix 9ak) KENDI KENDINI KILITLEME (olculen 30 s aclik):
    Bayraklar ile kilit defteri/OS durumu ayrisabiliyor. Aclik kosusunda
    probe=EX- SH- (bir handle gercekten TAM kilit tutuyor), defter=h<N>:X,
    oturumun kendi bayraklari ise bos (excl=0) cikti; ayni handle uzerindeki
    kalinti kilit LockFileEx'i reddettiriyor ve oturum kendi kendini
    kilitliyor (yazici 0 satir, 211 s = 5 x 30 s acilis denemesi).
    Bu yuzden tam kilit istenmeden ONCE bu handle'in defterde kayitli kilidi
    birakilir. VDbUnlockStream defterde yuva yoksa OS'e DOKUNMAZ; kayit varsa
    UnlockFileEx cagirir. Nested EX (FLockedExcl=True) buraya gelmez ve
    korunur. }
  if not FLockedExcl then VDbUnlockStream(FStream);
  t0 := GetTickCount64;
  repeat
    if VDbLockStream(FStream, False) then
    begin
      { SKILL9 (Fix 9bh, TESHIS): tam kilidi beklerken gecen sure. Yalniz
        yavas (>= 500 ms) alislar deftere yazilir; hizli yolda maliyet yok. }
      if GetTickCount64 - t0 >= 500 then
        NoteL(Format('lx:yavas ms=%d', [GetTickCount64 - t0]));
      Exit;
    end;
    if GetTickCount64 - t0 >= QWord(FBusyMs) then Break;
    Sleep(1);
  until False;
  NoteL(Format('lx:hata ms=%d st=%s', [GetTickCount64 - t0, FStage]));
  { SKILL9 (Fix 9ak teshis): bu handle'in defterde kayitli kilidi.
    0=yok, 1=paylasimli, 2=tam. probe ile birlikte okunur. }
  ownHeld := VDbLockHeld(FStream, ownShared);
  if not ownHeld then ownCode := 0
  else if ownShared then ownCode := 1
  else ownCode := 2;
  if FBusyMs > 0 then
    raise EVdbPageStore.Create(Format(
      'veritabani mesgul: yazar kilidi %d ms icinde alinamadi ' +
      '(baska bir yazma oturumu acik): %s [yerel: yol=%s excl=%d auto=%d ' +
      'dw=%d hold=%d res=%d rd=%d wd=%d h=%d defter=%s probe=%s own=%d ' +
      'acik=%s durum=%s]',
      [FBusyMs, FPath, FStage, Ord(FLockedExcl), Ord(FAutoWrite),
       FDataWriteDepth, FHoldDepth, Ord(FReserved), FReadDepth, FWriteDepth,
       FStream.Handle, VDbLockBookText, VDbLockProbeText(FPath), ownCode,
       VDbOpenStreamsText, VDbStoreStagesText]))
  else
    raise EVdbPageStore.Create(Format(
      'veritabani mesgul: yazar kilidi alinamadi ' +
      '(baska bir yazma oturumu acik): %s [yerel: yol=%s excl=%d auto=%d ' +
      'dw=%d hold=%d res=%d rd=%d wd=%d h=%d defter=%s probe=%s own=%d ' +
      'acik=%s durum=%s]',
      [FPath, FStage, Ord(FLockedExcl), Ord(FAutoWrite),
       FDataWriteDepth, FHoldDepth, Ord(FReserved), FReadDepth, FWriteDepth,
       FStream.Handle, VDbLockBookText, VDbLockProbeText(FPath), ownCode,
       VDbOpenStreamsText, VDbStoreStagesText]));
end;


procedure TVDbPageStore.LockReserve;
var
  t0: QWord;
begin
  if FGenStream = nil then
    raise EVdbPageStore.Create('kapali veritabani: yazar rezervasyonu alinamaz');
  { Kilitten once birak: yoksa yukaridaki karsilikli kilitlenme olusur. }
  ReleaseReadForUpgrade;
  { SKILL9 (Fix 9bx): rezervasyon ZATEN bu store'daysa yeniden alinmaz.
    Bayt-araligi kilidi ayni SURECTE de cakisir; `AcquireWrite` yolu
    FReserved := True kurup FHoldDepth = 0 biraktiginda (acik islem yok,
    kilit store'a ait) sonraki `AcquireWriteHold`/Checkpoint kendi
    rezervasyonuyla cakisip "yazar rezervasyonu alinamadi" veriyordu.
    Olculen: maint_lock ML2b (sure_ms=0) ve bench_scale 100000 (taze
    dosyada, tek surec) ayni imza. Sahiplik zaten bizde: islem yok. }
  if FReserved then Exit;
  VDbSyncProbe('rezerve:bekliyor');
  t0 := GetTickCount64;
  repeat
    if VDbLockGenReserve(FGenStream) then Exit;
    if GetTickCount64 - t0 >= QWord(FBusyMs) then Break;
    Sleep(1);
  until False;
  if FBusyMs > 0 then
    raise EVdbPageStore.Create(Format(
      'veritabani mesgul: yazar rezervasyonu %d ms icinde alinamadi ' +
      '(baska bir surec yaziyor): %s', [FBusyMs, FPath]))
  else
    raise EVdbPageStore.Create(
      'veritabani mesgul: yazar rezervasyonu alinamadi ' +
      '(baska bir surec yaziyor): ' + FPath);
end;


{ Tam kilit ALTINDA cagrilir: diskteki meta sayfa son gorulen imajdan
  farkliysa baska bir surec commit etmistir -> onbellek dusurulur ve meta
  yeniden yuklenir. Meta sayfa duz metin oldugu icin ham karsilastirma
  yeterlidir (sifreleme yalniz kullanici sayfalarinda). }
procedure TVDbPageStore.RefreshIfStaleForce;
var
  buf: TVdbPageBuf;
  len: Int64;
  g: QWord;
  oldGen: QWord;
begin
  { v3.16: ONCE 8 baytlik degisiklik sayaci okunur. Degismediyse 4 KB meta
    sayfayi okumaya GEREK YOK.
    v3.22: hizli yol YALNIZ sayaci okur. ONCEDEN burada da `FStream.Size`
    (GetFileSizeEx) cagriliyordu ve `ReadGen` icinde bir `FGenStream.Size`
    daha vardi: hizli yol 4 sistem cagrisi oduyordu (olculen 7,37 us/cagri,
    toplu yazmada satir basina 3 cagri = 22 us). Simdi 2 cagri (Seek+Read);
    dosya boyutu yalniz gercekten bayat olan yolda sorulur. }
  g := ReadGen;
  if (FGenStream <> nil) and (g = FSigGen) then Exit;
  len := FStream.Size;
  if len < VDB_PAGE_SIZE then Exit;
  FStream.Position := 0;
  FStream.ReadBuffer(buf, VDB_PAGE_SIZE);
  if (FGenStream = nil) and (Length(FMetaSig) = VDB_PAGE_SIZE) and
     CompareMem(@buf[0], @FMetaSig[0], VDB_PAGE_SIZE) then Exit;
  { SKILL9 (Fix 9q): YEREL COMMIT EDILMEMIS YAZMA VARKEN TAM TAZELEME
    YASAK. Olculen: coklu yazici soak'in ana oturumu, sade bir SELECT
    sirasinda (baska oturum commit etmisken) motorun firlattigi ve
    yakalanmayan istisna ile SURECU olduruyordu. Burada FIZIKSEL durum
    henuz DEGISTIRILMEDEN (LoadMeta/FSigGen ONCESI) tekrarlanabilir bir
    hata verilir: yazma yolu bayat tabanla devam ETMEZ (fail-closed),
    cagiran islemi yeniden dener. Okuma yolu buraya HIC gelmez
    (RefreshIfStale once FRefreshBlocked'a bakar). Nesil tuketilmedigi
    icin, engel kalkinca tazeleme yeniden denenir. }
  if FRefreshBlocked then
    raise EVdbPageStore.Create(
      'onbellek tazelenmeli: acik islem varken baska bir surec commit etti; ' +
      'islem yeniden denenmeli');
  { v3.31 DELTA TAZELEME: DropCache ARTIK BURADA DEGIL.
    Onbellek bosaltilmaz; tazelenecek sayfalar kurtarma (WAL) tarafindan
    InstallPage ile yerinde guncellenir. Karar motorda: ViewLsn < WAL
    HeaderLsn ise (WAL budandi, degisiklik yalniz dosyada) motorda tam
    DropCache yapilir. Burada onbellekten vazgectigimiz tek guvenlik:
    kurtarma kanca'si YOKSA (OnRefreshed atanmamissa) tazeleme yapabilecek
    kimse yoktur -> eski davranisa donup onbellek dusurulur. }
  FPhysSize := len;
  LoadMeta;
  { v3.16: baska bir surec commit etti — WAL gorunumunu de tazele. }
  oldGen := FSigGen;
  FSigGen := ReadGen;
  { SKILL9 (Fix 9w) OLCULEN SESSIZ KAYIP - NESIL ERKEN TUKETILIYORDU:
    ONCEDEN `FSigGen := ReadGen` tazeleme KANCA'sindan (FOnRefreshed) ONCE
    atanip oyle birakiliyordu. Kanca yarida hata verirse (pin, imaj
    kurulumu, WAL uygulama) nesil YINE de ilerlemis kalirdi; sonraki her
    cagri 1591'deki hizli yoldan `g = FSigGen` diyip CIKAR ve bu oturum
    SONSUZA KADAR bayat sayfa onbellegiyle yazar. Bayat sayfa yeni LSN ile
    WAL'e/diske gidince diger oturumun o sayfadaki durabil commit'leri
    sessizce silinir (olculdu: bitisik blok, tek sayfa, atma sayaclari 0).
    Artik nesil YALNIZ tazeleme BASARIYLA bitince tuketilmis kalir; hata
    halinde eski nesle DONULUR ki bir sonraki cagri yeniden tazelesin. }
  try
    if Assigned(FOnRefreshed) then
      FOnRefreshed(Self)
    else
      DropCache;
    { SKILL9 (Fix 9ag) OLCULEN ACLIK - OKUMA YOLUNDA TAM KILIT KALIYORDU:
      tazeleme kancasi (motor StoreRefreshed -> DropCacheForFullRefresh ->
      Flush) yazma yolundan gecer ve `EnsureIoWrite` SURECLER ARASI tam
      kilidi alip `FAutoWrite` isaretini kurar. Bu isaret normalde yalniz
      DoCommit/Checkpoint'in finally'sinde temizlenir; OKUMA yolunda ise
      temizleyen yoktu. Sonuc: sade bir SELECT'ten sonra oturum tam kilidi
      elinde tutuyor, diger oturumlar 30 s busy timeout'unda donuyor ve
      yazici 0 satirla bitiyordu (olculen: 30 kosuda 3, `gecen=211s
      satir=0`, WAL'de commit varken tablo bos). Tazeleme bir okuma
      islemidir: kanca ister basarili ister hatali bitsin, tazeleme
      sirasinda OTOMATIK alinan tam kilit BURADA birakilir. Yazma yolu
      etkilenmez: orada tam kilit `AcquireDataWrite` tarafindan tutulur ve
      `FAutoWrite` kurulmaz, dolayisiyla `EndIoWrite` hicbir sey yapmaz. }
    EndIoWrite;
  except
    FSigGen := oldGen;
    EndIoWrite;
    Inc(FRefreshFailures);
    Inc(VdbStatRefreshFail);
    raise;
  end;
  { Tazeleme SURERKEN baska bir oturum daha commit ettiyse nesli ilerletme:
    bir sonraki cagri yeniden tazelesin (konservatif). }
  if ReadGen <> FSigGen then
    FSigGen := oldGen;
end;

procedure TVDbPageStore.RefreshUnderExclusive;
var
  hadShared: Boolean;
begin
  if FStream = nil then Exit;
  hadShared := FLockedShared;
  if hadShared then
  begin
    VDbUnlockStream(FStream);
    FLockedShared := False;
    FLocked := False;
  end;
  Trace('refresh:ex');
  LockExclusive;
  try
    RefreshIfStaleForce;
  finally
    { SKILL9 (Fix 9aj) BAYRAK/OS AYRISIKLIGI: tazeleme yazma yolundan gecer
      (Flush -> EnsureIoWrite) ve tam kilidi alip FAutoWrite/FLockedExcl
      kurar. Asagidaki kosulsuz VDbUnlockStream kilidi birakiyor ama
      bayraklar True kaliyordu; sonraki AcquireDataWrite "kilit zaten
      bizde" diyip LockExclusive'i ATLIYOR (olculen: probe=EX- SH- ile
      kilitli kalan oturumlar, 211 s'lik aclik kosulari, defterde
      h<diger>:X). Kilidi birakan her yol bayraklari da temizler. }
    FAutoWrite := False;
    VDbUnlockStream(FStream);
    FLockedExcl := False;
    FLocked := False;
    if hadShared then
    begin
      FLockedShared := TakeSharedLock;
      FLocked := FLockedShared;
      { R-51: geri alma basarisizsa okuma kapsami kapatilir. Buradan
        istisna atmak (finally icinde) tazeleme sirasinda olusan asil
        hatayi maskelerdi; kapsam kapali kaldigi icin sonraki AcquireRead
        kilidi YENIDEN almak zorunda kalir ve gerekirse fail-closed hata
        verir. }
      if not FLockedShared then
      begin
        FReadDepth := 0;
        FReadMark := '';
        NoteL('rux:sh-yok');
      end;
    end;
    NoteL('rux:bitti');
  end;
end;

procedure TVDbPageStore.ReleaseReadForUpgrade;
begin
  if FStream = nil then Exit;
  EnterCriticalSection(FWriteCs);
  try
    { Tam kilit zaten bizde ya da rezervasyon bizde: birakilacak sey yok. }
    if FLockedExcl then Exit;
    if FHoldDepth > 0 then Exit;
    if FWriteDepth > 0 then Exit;
    { R-42: OKUMA KAPSAMI (FReadDepth) BURADA SIFIRLANMAZ. Eskiden
      sifirlaniyordu; sonuc: AcquireWrite'in "yukseltme dustu, paylasimli
      kilide don" except dali hic calismiyordu (FReadDepth > 0 kosulu hep
      yanlisti) ve basarisiz yukseltmeden sonra acik okuma kapsami KILITSIZ
      kaliyordu. Kapsam hala aciktir; yalnizca OS paylasimli kilidi birakilir.
      Yukseltme basarisiz olursa cagiran kilidi geri alir; basarili olursa
      kapsam yazma boyunca acik kalir ve ReleaseWrite/ReleaseDataWrite
      paylasimli kilidi geri alir (bkz. R-41). }
    if FLockedShared then
    begin
      VDbUnlockStream(FStream);
      FLockedShared := False;
      FLocked := False;
    end;
  finally
    LeaveCriticalSection(FWriteCs);
  end;
end;

procedure TVDbPageStore.DropDirNotify;
begin
{$IFDEF WINDOWS}
  if FDirNotify <> 0 then
  begin
    Windows.FindCloseChangeNotification(FDirNotify);
    FDirNotify := 0;
  end;
{$ENDIF}
end;

procedure TVDbPageStore.ArmDirNotify;
{$IFDEF WINDOWS}
var
  dirA: string;
  cp: UINT;
  ws: WideString;
  n: Integer;
{$ENDIF}
begin
{$IFDEF WINDOWS}
  DropDirNotify;
  dirA := ExtractFileDir(FPath);
  if dirA = '' then Exit;
  cp := DefaultSystemCodePage;
  if cp = CP_ACP then cp := GetACP;
  n := MultiByteToWideChar(cp, 0, PAnsiChar(dirA), Length(dirA), nil, 0);
  SetLength(ws, n);
  if n > 0 then
    MultiByteToWideChar(cp, 0, PAnsiChar(dirA), Length(dirA),
      PWideChar(ws), n);
  FDirNotify := FindFirstChangeNotificationW(PWideChar(ws), False,
    FILE_NOTIFY_CHANGE_FILE_NAME or FILE_NOTIFY_CHANGE_DIR_NAME);
  if FDirNotify = INVALID_HANDLE_VALUE then FDirNotify := 0;
{$ENDIF}
end;

procedure TVDbPageStore.EnsureFileIdentity;
var
  id: QWord;
begin
  { v3.63 (SKILL5 7.1/7.4): SESSIZ VERI KAYBI KORUMASI.
    Kilit yalniz islem suresince tutulur; oturum BOSTA iken hicbir kilit
    yoktur. Bu boslukta baska bir surec dosya degistirme yaparsa Unix'te
    acik fd ESKI inode'a bagli kalir: yol yeni dosyaya bakar, oturum hala
    eski dosyaya yazar. Kimlik karsilastirmasi bunu yakalar.
    Kimlik bilinmiyorsa (dosya silinmis / stat hatasi) yok sayilir: bu
    durumda zaten eski davranis gecerli, ek bir yanlis-pozitif uretmeyiz. }
  if (FStream = nil) or (not FSigFileIdOk) then Exit;
{$IFDEF WINDOWS}
  { H28 (olculen: yol basina taze CreateFileW+GetFileInformationByHandle
    ~35 us/commit; autokommit INSERT'in ~%46'si): dizin degisiklik
    bildirimi kuruluysa ve dizinde ad degisikligi OLMADIYSA kimlik
    sorgusu atlanir. Rename/unlink/create her zaman bildirim uretir ->
    supheli durumda tam VDbFileIdentity calisir (fail-closed ayni). }
  if FDirNotify <> 0 then
  begin
    if WaitForSingleObject(FDirNotify, 0) = WAIT_TIMEOUT then Exit;
    ArmDirNotify;   // yeniden kur; asagidaki tam denetim dogrular
  end;
{$ENDIF}
  if not VDbFileIdentity(FPath, id) then Exit;
  if id = FSigFileId then
  begin
    ArmDirNotify;
    Exit;
  end;
  raise EVdbPageStore.Create(
    'veritabani dosyasi degistirildi (baska bir surec VACUUM/Compact/' +
    'Restore/Rekey yapti): ' + FPath + ' — bu oturum eski dosyaya bagli; ' +
    'veritabani yeniden acilmalidir');
end;

procedure TVDbPageStore.RefreshIfStale;
begin
  { v3.18: iyimser yazma islemi acikken (bkz. BeginDeferRefresh) okuma
    yolu tazeleme YAPMAZ. Boylece islemin goruntusu islem boyunca sabit
    kalir; anahtar basina before-image "islem basindaki deger" olur ve
    commit'te karsilastirma dogru sonuc verir. Yazma yollari bu bayragi
    YOK SAYAR (RefreshIfStaleForce): bayat onbellekle yazmak v3.17'de
    veri kaybina yol acmisti. }
  if FDeferCount > 0 then Exit;
  { v3.22: yazar rezervasyonu BIZDEYKEN (FHoldDepth > 0) baska bir surec
    commit EDEMEZ ve rezervasyon alinirken nesil karsilastirmasi
    yapilmisti (bkz. AcquireWriteHold/TryAcquireWriteHold): onbellek islem
    boyunca taze. Bu yuzden `.gen` dosyasini anahtar basina 3 kez yoklamak
    (olculen 7,37 us x 3) gereksizdi — seri toplu yazmada tazelik bedava. }
  if FHoldDepth > 0 then Exit;
  { SKILL9 (Fix 9q): yerel commit edilmemis yazma varken okuma yolu
    tazeleme YAPMAZ; oturumun kendi tutarli goruntusu sunulur. Aksi halde
    motor tam tazelemeyi reddedip okumayi olduruyordu (olculen cokme). }
  if FRefreshBlocked then Exit;
  RefreshIfStaleForce;
end;

procedure TVDbPageStore.EnsureIoWrite;
begin
  if FStream = nil then Exit;
  if FReadOnly then Exit;              // salt-okunur zaten yazmaz
  if FWriteDepth > 0 then Exit;        // tam kilit bizde
  if FLockedExcl then Exit;            // acilis gibi ozel durumlar
  { Paylasimli kilidi birak, tam kilidi al. Onbellek TAZE: paylasimli kilit
    tutarken baska bir surec commit edemezdi, tazeleme gerekmez. }
  if FLockedShared then
  begin
    VDbUnlockStream(FStream);
    FLockedShared := False;
    FLocked := False;
  end;
  Trace('iowrite:ex');
  LockExclusive;
  FLockedExcl := True;
  FLocked := True;
  FAutoWrite := True;
  NoteL('eiw:ex');
end;

{ v3.16: guvenlik agi kilidini birak (bkz. FAutoWrite). }
procedure TVDbPageStore.EndIoWrite;
begin
  if FStream = nil then Exit;
  if not FAutoWrite then Exit;
  FAutoWrite := False;
  if FLockedExcl then
  begin
    VDbUnlockStream(FStream);
    FLockedExcl := False;
    FLocked := False;
  end;
  { Islem kapsamli paylasimli kilide geri don. }
  if (FReadDepth > 0) and (FStream <> nil) then
  begin
    { R-51: geri alma sonucu ARTIK denetlenir. Eskiden
      `FLockedShared := TakeSharedLock` sonucu yutuluyordu; kilit
      alinamazsa FReadDepth pozitif kalirken ne OS kilidi ne de defter
      sahipligi vardi. Sonraki AcquireRead "ic ice" sanip sayaci artirip
      cikiyor, oturum kilitsiz okuyordu (POSIX'te torn sayfa). Fail-closed:
      okuma kapsami kapatilir ve acik hata verilir (bkz. FailSharedLockLost). }
    if Assigned(FOnAfterWriteUnlock) then FOnAfterWriteUnlock(Self);
    FLockedShared := TakeSharedLock;
    FLocked := FLockedShared;
    if not FLockedShared then
      FailSharedLockLost('eiw');
  end;
  NoteL('eiw:bitti');
end;

{ v3.16: `<db>.gen` — surecler arasi degisiklik sayaci. }
function TVDbPageStore.GenStamp: QWord;
begin
  { v3.18: BELLEK degeri. Diskteki sayaci okumak islem basina ~2 us
    ek yuk getirirdi; tazelik zaten `RefreshIfStale` (yazma girisi) ile
    senkronlanir. }
  Result := FSigGen;
end;

procedure TVDbPageStore.EnsureScopeArea;
{ P1-1: eski (24 baytlik) `.gen` dosyasini kapsam bolgesi kadar buyutur.
  Buyutulen bolge SIFIR olmalidir; aksi halde cop degerler sahte cakisma
  uretir. Yalnizca bir kez (ilk acilis) calisir. }
const
  CHUNK = 1024;
var
  z: array[0..CHUNK - 1] of Byte;
  off, remaining: Int64;
  n: Integer;
begin
  FGenScopeReady := False;
  if FGenStream = nil then Exit;
  if FGenStream.Size < VDB_GEN_SCOPE_SIZE then
  begin
    { Salt-okunur bir oturumda yazma denemesi istisna atabilir; kapsam
      bolgesi olusmazsa backend GLOBAL sayaca duser (guvenli yon). }
    try
      FGenStream.Size := VDB_GEN_SCOPE_SIZE;
      FillChar(z, SizeOf(z), 0);
      off := VDB_GEN_SCOPE_OFF;
      { Eski dosyada on-ek disinda veri yoktu; tum kapsam bolgesini sifirla. }
      remaining := VDB_GEN_SCOPE_SIZE - off;
      FGenStream.Position := off;
      while remaining > 0 do
      begin
        if remaining >= CHUNK then n := CHUNK else n := Integer(remaining);
        FGenStream.WriteBuffer(z, n);
        Dec(remaining, n);
      end;
      VDbFlushStream(FGenStream);
    except
      Exit;
    end;
  end;
  FGenScopeReady := FGenStream.Size >= VDB_GEN_SCOPE_SIZE;
end;

procedure TVDbPageStore.UnmapGen;
begin
  { P-77: esleme yalnizca Windows'ta kurulur (bkz. MapGen); Unix'te
    FGenMap/FGenMapH zaten nil kalir. Govde korumasizdi — macOS/Linux
    derlemesinde UnmapViewOfFile/CloseHandle bulunamadi. }
  {$IFDEF WINDOWS}
  if FGenMap <> nil then
  begin
    UnmapViewOfFile(FGenMap);
    FGenMap := nil;
  end;
  if FGenMapH <> 0 then
  begin
    CloseHandle(FGenMapH);
    FGenMapH := 0;
  end;
  {$ENDIF}
end;

procedure TVDbPageStore.UnlockGen;
begin
  if FGenStream = nil then Exit;
  VDbUnlockGenReserve(FGenStream);
end;

procedure TVDbPageStore.MapGen;
{$IFDEF WINDOWS}
var
  h: THandle;
  p: Pointer;
  MapSize: LongWord;
{$ENDIF}
begin
  UnmapGen;
  if FGenStream = nil then Exit;
  {$IFDEF WINDOWS}
  FGenMap := nil;
  FGenMapH := 0;
  FGenMapSize := 0;
  { C-2: 24 bayt on-ek. Offset 0 = gen sayaci, 8 = durabil LSN, 16 = DB
    kimligi. P1-1: kapsam bolgesi de eslenir (tek goruntude tek erisim). }
  if FGenStream.Size < VDB_GEN_SIZE then Exit;
  if FGenStream.Size >= VDB_GEN_SCOPE_SIZE then
    MapSize := VDB_GEN_SCOPE_SIZE
  else
    MapSize := VDB_GEN_SIZE;
  h := CreateFileMapping(FGenStream.Handle, nil, PAGE_READWRITE, 0, MapSize, nil);
  if h = 0 then Exit;
  p := MapViewOfFile(h, FILE_MAP_READ or FILE_MAP_WRITE, 0, 0, MapSize);
  if p = nil then
  begin
    CloseHandle(h);
    Exit;
  end;
  FGenMapH := h;
  FGenMap := PByte(p);
  FGenMapSize := MapSize;
  {$ENDIF}
end;

function TVDbPageStore.ReadGen: QWord;
var
  got: Integer;
begin
  Result := 0;
  if FGenStream = nil then Exit;
  { v3.25: eslenmis goruntu varsa okuma TEK bellek erisimidir; sistem
    cagrisi yok. Yirtik okuma riski yok: sayac her zaman kilit altinda
    yazilir/okunur (bkz. alan bildirimi). }
  if FGenMap <> nil then
  begin
    Result := PQWord(FGenMap)^;
    Exit;
  end;
  { v3.22: `FGenStream.Size` denetimi KALDIRILDI (hizli yolda fazladan
    GetFileSizeEx). Kisa okuma zaten 0 dondurup tazelemeyi zorluyor. }
  FGenStream.Position := 0;
  { v3.18: `.gen` yalniz bir IPUCUDUR (asil veri baska yerde). Kisa okuma
    gercek bir yarisin isareti olabilir; istisna atmak yerine 0 don ve
    tazelemeyi ZORLA — 0 hicbir zaman gecerli bir nesil degildir. }
  got := FGenStream.Read(Result, 8);
  if got <> 8 then Result := 0;
end;

{ F-45 (SKILL6 01): ReadGen "okunamadi" durumunu 0 ile ayni gosterir; 0 da
  hicbir zaman gecerli bir nesil degildir. SERIALIZABLE commit icin bu ayrim
  ONEMLIDIR: dogrulanamayan nesil "degismedi" sayilmamali. True = nesil
  guvenilir okundu; False = sayac yok / kisa okuma (cagiran reddetmeli). }
function TVDbPageStore.TryReadGen(out AGen: QWord): Boolean;
var
  got: Integer;
begin
  AGen := 0;
  Result := False;
  if FGenStream = nil then Exit;
  if FGenMap <> nil then
  begin
    AGen := PQWord(FGenMap)^;
    Result := True;
    Exit;
  end;
  FGenStream.Position := 0;
  got := FGenStream.Read(AGen, 8);
  if got <> 8 then
  begin
    AGen := 0;
    Exit;
  end;
  Result := True;
end;

procedure TVDbPageStore.BumpGen;
var
  v: QWord;
begin
  if FGenStream = nil then Exit;
  if FReadOnly then Exit;
  v := ReadGen + 1;
  { v4: eslenmis goruntu varsa dogrudan bellek bolumune yaz — Seek + WriteFile
    (2 syscall, ~2,5 us) yerine tek bellek erisimi. Eski v3.25 yorumu WriteFile
    'niyet acik' diye birakmisti; esleme zaten ayni onbellek bolumunu gosterir
    ve yazan tarafin kendi goruntusu de aninda guncellenir. Dayaniklilik ayni:
    her iki yolda da OS onbellegi uzerinden gider, FlushFileBuffers yok. }
  if FGenMap <> nil then
  begin
    PQWord(FGenMap)^ := v;
    FSigGen := v;
    Exit;
  end;
  FGenStream.Position := 0;
  FGenStream.WriteBuffer(v, 8);
  FSigGen := v;
end;

{ P1-1: kapsamli (tablo bazli) nesil. Scope < 0 => global sayac. }
function TVDbPageStore.ReadGenScope(Scope: Integer): QWord;
var
  off: Int64;
  got: Integer;
begin
  if Scope < 0 then Exit(ReadGen);
  Result := 0;
  if FGenStream = nil then Exit;
  off := VDB_GEN_SCOPE_OFF + Int64(Scope and VDB_GEN_SCOPE_MASK) * 8;
  if (FGenMap <> nil) and (off + 8 <= FGenMapSize) then
  begin
    Result := PQWord(FGenMap + off)^;
    Exit;
  end;
  if FGenStream.Size < off + 8 then Exit;
  FGenStream.Position := off;
  got := FGenStream.Read(Result, 8);
  if got <> 8 then Result := 0;
end;

procedure TVDbPageStore.BumpGenScope(Scope: Integer);
var
  off: Int64;
  v: QWord;
begin
  if Scope < 0 then
  begin
    BumpGen;
    Exit;
  end;
  if FGenStream = nil then Exit;
  if FReadOnly then Exit;
  if not FGenScopeReady then Exit;
  off := VDB_GEN_SCOPE_OFF + Int64(Scope and VDB_GEN_SCOPE_MASK) * 8;
  if FGenStream.Size < off + 8 then Exit;
  v := ReadGenScope(Scope) + 1;
  if (FGenMap <> nil) and (off + 8 <= FGenMapSize) then
  begin
    PQWord(FGenMap + off)^ := v;
    Exit;
  end;
  FGenStream.Position := off;
  FGenStream.WriteBuffer(v, 8);
end;

function TVDbPageStore.GenScopeReady: Boolean;
begin
  Result := FGenScopeReady;
end;

procedure TVDbPageStore.BumpCommitGen(const Scopes: array of Integer);
var
  i: Integer;
begin
  BumpGen;
  for i := 0 to High(Scopes) do
    BumpGenScope(Scopes[i]);
end;

{ v3.31: `.gen` eslemesinde offset 8'de durabil LSN. }
function TVDbPageStore.ReadDurableLsn: LongWord;
begin
  Result := 0;
  if FGenMap = nil then Exit;
  Result := PLongWord(FGenMap + 8)^;
end;

function TVDbPageStore.DurableLsn: LongWord;
begin
  Result := ReadDurableLsn;
end;

procedure TVDbPageStore.SetDurableLsn(Value: LongWord);
var
  p: PLongWord;
  cur: LongWord;
begin
  if (FGenMap = nil) or (Value = 0) then Exit;
  p := PLongWord(FGenMap + 8);
  repeat
    cur := p^;
    if Value <= cur then Exit;
    { Atomik: yalnizca daha buyuk deger yazilir (monoton artis). }
    if LongWord(InterlockedCompareExchange(PLongint(p)^, Value, cur)) = cur then
      Exit;
  until False;
end;

procedure TVDbPageStore.AcquireWrite;
begin
  if FStream = nil then
    raise EVdbPageStore.Create('kapali veritabani: yazma kilidi alinamaz');
  if FReadOnly then
    raise EVdbPageStore.Create('salt-okunur oturumda yazma yapilamaz');
  { SKILL31 §9 (arka plan checkpoint yarisi): FHoldDepth surec ici ortaktir;
    rezervasyon BASKA thread'deyse (or. arka plan checkpoint) bu thread onu
    "kendi rezervasyonu" sanip ayni anda tam kilide girmemelidir. Once
    rezervasyon birakilana kadar bekle. }
  repeat
    EnterCriticalSection(FWriteCs);
    if (FHoldDepth = 0) or (FHoldOwner = VdbPageStoreThreadId) or
       (FWriteDepth > 0) then
      Break;
    LeaveCriticalSection(FWriteCs);
    Sleep(1);
  until False;
  try
    { Ayni surecte ic ice giris: kilit zaten bizde. }
    if FWriteDepth > 0 then
    begin
      Inc(FWriteDepth);
      Exit;
    end;
    { P-58c: tek surecli erisim — dosya kilidi syscall'larini ATLA.
      MREW kilidi zaten yazarlari siralar; LockReserve + LockExclusive +
      RefreshIfStaleForce gereksiz. }
    if FExclusiveAccess then
    begin
      FWriteDepth := 1;
      Exit;
    end;
    { Guvenlik agi tam kilidi zaten almissa (yazma ilkeli icinden cagri)
      sahipligi acik yazmaya devret. }
    if FAutoWrite and FLockedExcl then
    begin
      FAutoWrite := False;
      FWriteDepth := 1;
      Exit;
    end;
    { KILITLENMEYI ONLE: paylasimliyi BIRAK, sonra tam kilidi iste.
      Iki surec de ayni anda yukseltmek isterse ikisi de beklemez. }
    if FLockedShared then
    begin
      VDbUnlockStream(FStream);
      FLockedShared := False;
      FLocked := False;
    end;
    { R-42: Paylasimli kilit yukarida birakildi. Rezervasyon ya da tam kilit
      alinamazsa acik okuma kapsami KILITSIZ kalmasin; iki hata da ayni
      kurtarma yolundan gecer (rezervasyonu geri al, paylasimliya don).
      Eskiden rezervasyon blogu try'in DISINDAYDI: LockReserve hata verirse
      kurtarma hic calismiyordu. }
    try
      { v3.18: YAZAR REZERVASYONU. Uzun acik islem yalniz rezervasyonu tutar
        (bkz. AcquireWriteHold); kisa yazma yolu da AYNI rezervasyonu almak
        ZORUNDA, yoksa acik bir islem varken ikinci yazar paralel girer ve
        sira garantisi kaybolur. Rezervasyon `.gen` handle'inda tutulur.
        FHoldDepth > 0 ise rezervasyon zaten BIZDE. }
      if FHoldDepth = 0 then
      begin
        { v3.18 dilim 6: ACILIS rezervasyon ALMAZ (AcquireWriteOpen). Rezervasyon
          ISLEMLERI siralar; acilis ise yalnizca kisa bir kritik bolum icin tam
          kilide ihtiyac duyar. Once acilis da rezervasyon istiyordu ve acik bir
          islem tutan surec varken ikinci yazar HIC ACILAMIYORDU (olculdu:
          lockchk 3c "yazar rezervasyonu 500 ms icinde alinamadi"). }
        if not FSkipReserve then
        begin
          LockReserve;
          FReserved := True;
        end;
      end;
      { P-84: LockExclusive basarisiz olursa rezervasyon SIZIYORDU (FReserved
        True, .gen uzerinde EX kilit acikta kaliyordu) — sonraki tum yazarlar
        surecin kalaninda bloklaniyordu (prochk/Linux'ta cocuk surecler 20 sn
        sonra 'yazar rezervasyonu alinamadi' ile dustu; strace ile olculdu).
        Windows'ta da ayni sizinti varydi (aralik kilidi sızar), yalnizca
        yarisma pencerelerinde gorunmuyordu. }
      Trace('write:ex');
      LockExclusive;
    except
      if (FHoldDepth = 0) and FReserved then
      begin
        UnlockGen;
        FReserved := False;
      end;
      if FReadDepth > 0 then
      begin
        FLockedShared := TakeSharedLock;
        FLocked := FLockedShared;
      end;
      raise;
    end;
    FLockedExcl := True;
    FLocked := True;
    try
      { v3.63 (SKILL5 7.1): kilit ALINDIKTAN sonra kimlik dogrulanir. Baska
        bir surec bu arada dosyayi degistirdiyse (Unix'te fd ESKI inode'a
        bagli kalir) sessizce yanlis dosyaya YAZMAK yerine fail-closed. }
      EnsureFileIdentity;
      RefreshIfStaleForce;
    except
      VDbUnlockStream(FStream);
      FLockedExcl := False;
      FLocked := False;
      if (FHoldDepth = 0) and FReserved then
      begin
        UnlockGen;
        FReserved := False;
      end;
      if FReadDepth > 0 then
      begin
        FLockedShared := TakeSharedLock;
        FLocked := FLockedShared;
      end;
      raise;
    end;
    FWriteDepth := 1;
    NoteL('aw:ex');
  finally
    LeaveCriticalSection(FWriteCs);
  end;
end;

procedure TVDbPageStore.AcquireWriteOpen;
begin
  { v3.18 dilim 6: ACILIS icin tam kilit — REZERVASYONSIZ. Rezervasyon
    ISLEMLERI siralar; iki yazar surec ayni anda acilabilsin diye acilis
    rezervasyon istemez. Acilisin kritik bolumu (WAL kurtarma, meta yazimi,
    `.gen` artisi) tam kilit altindadir ve commit de ayni tam kilidi alir;
    yani acilis ile commit CAKISMAZ. }
  FSkipReserve := True;
  try
    AcquireWrite;
  finally
    FSkipReserve := False;
  end;
end;

{ v3.16: islem kapsamli PAYLASIMLI kilit. Yazan oturumda kilit artik oturum
  boyu tutulmadigi icin her islem girisi kilit alir ve meta imgasini
  dogrular; boylece baska bir surec commit ettiyse onbellek tazelenir.
  v3.18: AYNI SEY SALT-OKUNUR oturum icin de gecerli. Onceki surumde RO
  oturum paylasimli kilidi OTURUM BOYU tutuyordu; acik bir RO oturum
  yazarlari SINIRSIZ blokluyordu. Artik RO de kilit alir/birakir.
  BEDEL: RO oturumda tekrarlanabilir okuma (sabit goruntu) YOKTUR; her
  ifade guncel durumu gorur. Diske yine hicbir sey yazilmaz. }
procedure TVDbPageStore.AcquireRead;
begin
  if FStream = nil then
    raise EVdbPageStore.Create('kapali veritabani: okuma kilidi alinamaz');
  EnterCriticalSection(FWriteCs);
  try
    if FWriteDepth > 0 then
    begin
      if FReadDepth = 0 then
        FReadMark := 'ar:wd st=' + FStage;
      Inc(FReadDepth);
      NoteL('ar:wd');
      Exit;
    end;
    if FReadDepth > 0 then
    begin
      Inc(FReadDepth);
      NoteL('ar:nest');
      Exit;
    end;
    { v3.22: yazar rezervasyonu BU THREAD'DEYKEN (FHoldDepth > 0 ve sahibi
      bu thread) baska bir surec commit EDEMEZ: rezervasyon, yazarlarin tam
      kilit/checkpoint/truncate yolunun onunde durur. Onbellek de rezervasyon
      aninda tazelenmisti (bkz. AcquireWriteHold). Bu yuzden anahtar basina
      paylasimli kilit (olculen 0,96 us) ve tazelik yoklamasi gereksizdir.
      KILIT ALINMADIGI icin FLockedShared False kalir; ReleaseRead yalniz
      sayaci dusurur.
      R-43: rezervasyon BASKA bir thread'deyse bu kisa yol KULLANILMAZ.
      Derinlik sayaci surec ici ortaktir; baska thread'in actigi islem bu
      thread'in onbellegini "taze" yapmaz ve o thread commit ederken bu
      okuma kilitsiz kalmamalidir (surec ici koruma yok). }
    if (FHoldDepth > 0) and (FHoldOwner = VdbPageStoreThreadId) then
    begin
      if FReadDepth = 0 then
        FReadMark := 'ar:hold st=' + FStage;
      Inc(FReadDepth);
      NoteL('ar:hold');
      Exit;
    end;
    if not FLockedShared then
    begin
      FLockedShared := TakeSharedLock;
      if not FLockedShared then
        raise EVdbPageStore.Create(
          'veritabani mesgul: paylasimli kilit alinamadi (baska bir surec ' +
          'tam kilitli): ' + FPath);
      FLocked := True;
      { v3.63 (SKILL5 7.1): paylasimli kilit alindi; dosya kimligi hala ayni
        mi? Degistiyse bu oturum ESKI inode'u okuyor demektir - fail-closed. }
      EnsureFileIdentity;
      RefreshIfStale;
      { SKILL9 (Fix 9ag devami): tazeleme kancasi yazma yolundan gecebilir ve
        `EnsureIoWrite` paylasimli kilidi BIRAKIP tam kilidi alir. Tazeleme
        donusu tam kilidi biraktiginda (RefreshIfStaleForce sonundaki
        EndIoWrite) oturum KILITSIZ kalirdi; oysa okuma yolu paylasimli
        kilitle korunmalidir. Bu yuzden kilit gercekten elide degilse
        paylasimli kilit YENIDEN alinir; alinamazsa fail-closed hata verilir
        (kilitsiz okuma yok). }
      if (FDataWriteDepth = 0) and (FWriteDepth = 0) and
         (not FLockedExcl) and (not FLockedShared) then
      begin
        FLockedShared := TakeSharedLock;
        if not FLockedShared then
          raise EVdbPageStore.Create(
            'veritabani mesgul: paylasimli kilit alinamadi (baska bir surec ' +
            'tam kilitli): ' + FPath);
        FLocked := True;
      end;
    end;
    FReadDepth := 1;
    FReadMark := 'ar:kilit st=' + FStage;
    NoteL('ar:kilit');
  finally
    LeaveCriticalSection(FWriteCs);
  end;
end;

procedure TVDbPageStore.ReleaseRead;
begin
  if FStream = nil then Exit;
  EnterCriticalSection(FWriteCs);
  try
    if FReadDepth <= 0 then
    begin
      { SKILL9 (Fix 9be, TESHIS): eslesmeyen/FAZLA ReleaseRead daha once
        gorunmezdi (bu erken cikis NoteL'den once). Artik defterde adi var. }
      NoteL('rr:bos');
      Exit;
    end;
    NoteL('rr:giris');
    Dec(FReadDepth);
    if FReadDepth = 0 then FReadMark := '';
    if FReadDepth > 0 then Exit;
    { v3.16 guvenlik agi: yazma sirasinda otomatik yukseltilen tam kilidi
      islem sonunda birak (once tam, sonra paylasimli karari). }
    if FAutoWrite then
    begin
      FAutoWrite := False;
      if FLockedExcl then
      begin
        VDbUnlockStream(FStream);
        FLockedExcl := False;
        FLocked := False;
      end;
    end;
    { Yazma kilidi acikken paylasimli kilit zaten birakilmistir. }
    if FWriteDepth > 0 then Exit;
    if FLockedShared then
    begin
      VDbUnlockStream(FStream);
      FLockedShared := False;
      FLocked := False;
    end;
    NoteL('rr:bitti');
  finally
    LeaveCriticalSection(FWriteCs);
  end;
end;

function TVDbPageStore.WriteHeld: Boolean;
begin
  Result := FWriteDepth > 0;
end;

function TVDbPageStore.LockBookProbe(out AShared: Boolean): Boolean;
begin
  { B-07 test: depo handle'i icin VDbSync defterinde tutulan kilit var mi?
    Yalnizca defter okunur; OS kilidi alinmaz/birakilmaz. }
  AShared := False;
  if FStream = nil then Exit(False);
  Result := VDbLockHeld(FStream, AShared);
end;

function TVDbPageStore.DebugReadDepth: Integer;
begin
  Result := FReadDepth;
end;

function TVDbPageStore.ReadMarkText: string;
begin
  Result := FReadMark;
end;

procedure TVDbPageStore.ReleaseWrite;
begin
  if FStream = nil then Exit;
  EnterCriticalSection(FWriteCs);
  try
    { SKILL9 (Fix 9aj) OLCULEN TAM KILIT SIZINTISI: EnsureIoWrite, yazma
      derinligi 0 iken (SaveMeta/Flush/checkpoint oncesi) tam kilidi alip
      FAutoWrite kurar; FWriteDepth ise 0 kalir. Buradaki eski erken cikis
      (FWriteDepth <= 0) yuzunden tam kilit ve bayraklar HIC temizlenmiyor,
      kilit oturum kapanana kadar tutuluyordu (olculen: probe=EX- SH-,
      diger oturumlar 30 s busy timeout, 211 s'lik aclik kosulari).
      ReleaseRead bu temizligi zaten yapiyordu; simdi simetrik hale geldi. }
    if FAutoWrite then
    begin
      FAutoWrite := False;
      if FLockedExcl then
      begin
        VDbUnlockStream(FStream);
        FLockedExcl := False;
        FLocked := False;
      end;
    end;
    if FWriteDepth <= 0 then Exit;
    Dec(FWriteDepth);
    if FWriteDepth > 0 then Exit;
    { P-58c: tek surecli erisim — dosya kilidi syscall'larini ATLA. }
    if FExclusiveAccess then Exit;
    { v3.16: ISLEM SONU — degisiklik sayacini artir. Baska bir surec bunu
      gorunce onbellegini tazeler. Meta sayfaya DOKUNULMAZ: taban dosyanin
      kendi kendine tutarliligi korunur (sayfalar hala WAL'de olabilir). }
    if (FGenStream <> nil) and FLockedExcl and not FReadOnly then
      BumpGen;
    if FLockedExcl then
    begin
      VDbUnlockStream(FStream);
      FLockedExcl := False;
      FLocked := False;
    end;
    { v3.18: rezervasyonu birak (acik islem tutmuyorsa). }
    if (FHoldDepth = 0) and FReserved then
    begin
      UnlockGen;
      FReserved := False;
    end;
    { Paylasimliya don YALNIZCA okuyucu kilidi hala acikken. Oturum kapsami
      kilit modelinde (FReadDepth = 0) tam kilit tamamen birakilir. }
    if FReadDepth > 0 then
    begin
      { R-41: geri alma SABIT 5000 ms yerine oturumun FBusyMs butcesiyle
        denenir; basarisizlik artik YUTULMAZ. Eskiden kilit alinamazsa
        istisna atilmiyor, FLockedShared/FLocked bayat kaliyor ve oturum
        kilitsiz okumaya devam ediyordu (kilit sessizce kayboluyordu).
        R-51: basarisizlikta okuma kapsami da KAPATILIR (FReadDepth := 0).
        R-41 bunu bilincli olarak yapmiyordu ("kapsam kilit sahipligi
        degil"); ama kilit yokken acik kapsam GUVENLI bir durum degil: sonraki
        AcquireRead nest hizli yolundan gecip kilitsiz okuma yapiyordu.
        Defter "kilit yok" olarak tutarli birakilir. }
      if Assigned(FOnAfterWriteUnlock) then FOnAfterWriteUnlock(Self);
      FLockedShared := TakeSharedLock;
      FLocked := FLockedShared;
      if not FLockedShared then
        FailSharedLockLost('rw');
    end;
    NoteL('rw:bitti');
  finally
    LeaveCriticalSection(FWriteCs);
  end;
end;

{ v3.18: ACIK ISLEM REZERVASYONU.
  Uzun bir yazma islemi (BeginBatch..CommitBatch) VERI kilidini tutmaz:
  yalniz `.gen` handle'i uzerinde yazar rezervasyonu tutar. Sonuc:
  - Okuyucular BLOKLANMAZ (paylasimli kilit yalniz FStream'de, rezervasyon
    orada degil). Onceki surumde BeginBatch tam kilidi aliyordu ve 2 sn'lik
    bir islem bile okuyucuya "veritabani mesgul" veriyordu (olculdu).
  - Diger YAZARLAR yine sirayla girer: hem rezervasyon hem veri kilidi
    ayni `.gen`/`FStream` ikilisi uzerinden alinir.
  Rezervasyon sirasinda baska surec commit EDEMEZ, bu yuzden islem
  basindaki tazeleme islem sonuna kadar gecerlidir (kayip guncelleme
  riski BU dilimde ARTMAZ). }
procedure TVDbPageStore.AcquireWriteHold;
var
  gotHold: Boolean;
begin
  if FStream = nil then
    raise EVdbPageStore.Create('kapali veritabani: yazma kilidi alinamaz');
  if FReadOnly then
    raise EVdbPageStore.Create('salt-okunur oturumda yazma yapilamaz');
  { SKILL31 §9: rezervasyon ayni store'da BASKA thread'de (arka plan
    checkpoint) ise ic ice giris sanip derinligi artirma; birakilana kadar
    bekle. Ayni thread'in ic ice cagrilari eski davranisi korur. }
  repeat
    EnterCriticalSection(FWriteCs);
    if (FHoldDepth = 0) or (FHoldOwner = VdbPageStoreThreadId) then
      Break;
    LeaveCriticalSection(FWriteCs);
    Sleep(1);
  until False;
  try
    if FHoldDepth > 0 then
    begin
      Inc(FHoldDepth);
      Exit;
    end;
    { P-58c: tek surecli erisim — rezervasyon syscall'larini ATLA. }
    if FExclusiveAccess then
    begin
      FHoldDepth := 1;
      { R-43: rezervasyonu kuran thread etiketlenir. }
      FHoldOwner := VdbPageStoreThreadId;
      Exit;
    end;
    if FGenStream = nil then
      raise EVdbPageStore.Create(
        'yazar rezervasyonu kurulamadi: degisiklik sayaci yok: ' + FPath);
    { R-42: LockReserve paylasimli kilidi birakir (bkz. ReleaseReadForUpgrade).
      Rezervasyon ya da tazeleme duserse acik okuma kapsami kilitsiz kalmasin:
      asagidaki except paylasimliya doner, sonra hata yukari tasinir. }
    try
      LockReserve;
      FReserved := True;
      gotHold := False;
      try
        { v3.63 (SKILL5 7.1): rezervasyon alindi; dosya kimligi hala ayni mi? }
        EnsureFileIdentity;
        { v3.21: rezervasyon bizdeyken baska bir yazar commit edemez; nesil
          degismediyse tam kilit turu gereksiz (bkz. TryAcquireWriteHold). }
        if ReadGen <> FSigGen then
          RefreshUnderExclusive;
        { B-05: derinlik YALNIZ rezervasyon basariyla kurulduktan sonra
          artar; artirma ile rezervasyon 1:1 kalir. }
        FHoldDepth := 1;
        { R-43: rezervasyonu KURAN thread sahibi olarak etiketlenir. }
        FHoldOwner := VdbPageStoreThreadId;
        gotHold := True;
      finally
        { Istisna FHoldDepth := 1 oncesine duserse rezervasyon sizmaz. }
        if not gotHold then
        begin
          UnlockGen;
          FReserved := False;
        end;
      end;
    except
      if (FReadDepth > 0) and (not FLockedShared) then
      begin
        FLockedShared := TakeSharedLock;
        FLocked := FLockedShared;
      end;
      raise;
    end;
  finally
    LeaveCriticalSection(FWriteCs);
  end;
end;

procedure TVDbPageStore.ReleaseWriteHold;
begin
  if FStream = nil then Exit;
  EnterCriticalSection(FWriteCs);
  try
    if FHoldDepth <= 0 then Exit;
    Dec(FHoldDepth);
    if FHoldDepth > 0 then Exit;
    { R-43: rezervasyon tamamen birakildi; sahiplik etiketi de temizlenir.
      (FExclusiveAccess yolunda da tek derinlik vardir.) }
    FHoldOwner := 0;
    if FExclusiveAccess then Exit;
    if FReserved then
    begin
      UnlockGen;
      FReserved := False;
    end;
  finally
    LeaveCriticalSection(FWriteCs);
  end;
end;

{ v3.18: PARALEL COK YAZAR — beklemeden rezervasyon denemesi.
  Basarili olursa bugunku (seri) davranis aynen surer: islem boyunca
  rezervasyon BIZDE, anahtar basina before-image GEREKMEZ (sifir ek
  maliyet). Basarisizsa baska bir surec ACIK islem tutuyor demektir:
  cagiran iyimser moda gecer (NeedBefore + BeginDeferRefresh) ve commit
  aninda rezervasyonu bekler. }
function TVDbPageStore.TryAcquireWriteHold: Boolean;
var
  gotHold: Boolean;
begin
  Result := False;
  if FStream = nil then Exit;
  if FReadOnly then Exit;
  EnterCriticalSection(FWriteCs);
  try
    if FHoldDepth > 0 then
    begin
      { SKILL31 §9: BASKA thread'in rezervasyonu ic ice giris degildir;
        bekleyen/arka plan checkpoint ayni anda calismasin. }
      if FHoldOwner <> VdbPageStoreThreadId then Exit(False);
      Inc(FHoldDepth);
      FHeldRefreshed := False;
      Exit(True);
    end;
    { P-58c: tek surecli erisim — rezervasyon basarisiz olamaz. }
    if FExclusiveAccess then
    begin
      FHoldDepth := 1;
      FHeldRefreshed := False;
      { R-43: rezervasyonu kuran thread etiketlenir. }
      FHoldOwner := VdbPageStoreThreadId;
      Exit(True);
    end;
    if FGenStream = nil then Exit;
    if not VDbLockGenReserve(FGenStream) then Exit;
    FReserved := True;
    gotHold := False;
    try
      { v3.21: rezervasyon bizdeyken baska bir yazar COMMIT EDEMEZ (.gen
        neslini yalniz yazar artirir). Nesil degismediyse tam kilit turu
        (LockExclusive + ReadGen + unlock + paylasimliyi geri alma = 4 sistem
        cagrisi) gereksizdir; olculen kazanc ~10 us/commit. }
      FHeldRefreshed := False;
      if ReadGen <> FSigGen then
      begin
        RefreshUnderExclusive;
        FHeldRefreshed := True;
      end;
      { B-05: derinlik YALNIZ rezervasyon kurulduktan sonra artar. }
      FHoldDepth := 1;
      { R-43: rezervasyonu KURAN thread sahibi olarak etiketlenir. }
      FHoldOwner := VdbPageStoreThreadId;
      Result := True;
      gotHold := True;
    finally
      if not gotHold then
      begin
        UnlockGen;
        FReserved := False;
      end;
    end;
  finally
    LeaveCriticalSection(FWriteCs);
  end;
end;

procedure TVDbPageStore.BeginDeferRefresh;
begin
  EnterCriticalSection(FWriteCs);
  try
    inc(FDeferCount);
  finally
    LeaveCriticalSection(FWriteCs);
  end;
end;

procedure TVDbPageStore.EndDeferRefresh;
begin
  EnterCriticalSection(FWriteCs);
  try
    if FDeferCount > 0 then dec(FDeferCount);
  finally
    LeaveCriticalSection(FWriteCs);
  end;
end;

procedure TVDbPageStore.AcquireDataWrite;
begin
  if FStream = nil then
    raise EVdbPageStore.Create('kapali veritabani: yazma kilidi alinamaz');
  if FReadOnly then
    raise EVdbPageStore.Create('salt-okunur oturumda yazma yapilamaz');
  EnterCriticalSection(FWriteCs);
  try
    { P-184: ic ice kiralama — kilit zaten bizde, yalniz derinlik artar. }
    if FDataWriteDepth > 0 then
    begin
      Inc(FDataWriteDepth);
      NoteL('adw:nest');
      Exit;
    end;
    { Kisa yazma yolu zaten tam kilidi tutuyor olabilir. }
    if FLockedExcl then
    begin
      NoteL('adw:ex-vardi');
      Exit;
    end;
    if FLockedShared then
    begin
      VDbUnlockStream(FStream);
      FLockedShared := False;
      FLocked := False;
    end;
    Trace('dataw:ex');
    { R-40: LockExclusive mesgulde istisna atarsa paylasimli kilit yukarida
      birakilmis, FReadDepth ise hala okuyucu sahipligini gosteriyor olurdu;
      sonraki ReleaseRead derinlik>0 sanip kilidi hic birakamaz ve okumalar
      kilitsiz kalirdi. Kurtarma dalinda paylasimli kilidi geri al, boylece
      defter ile OS durumu ayrismasin; istisnayi yukari tasi.
      R-51: geri alma da basarisiz olursa kapsam KAPATILIR; burada yeni
      istisna atilmaz cunku asil nedeni (mesgul/kimlik hatasi) maskelerdi. }
    try
      LockExclusive;
    except
      if FReadDepth > 0 then
      begin
        FLockedShared := TakeSharedLock;
        FLocked := FLockedShared;
        if not FLockedShared then
        begin
          FReadDepth := 0;
          FReadMark := '';
          NoteL('adw:sh-yok');
        end;
      end;
      raise;
    end;
    FLockedExcl := True;
    FLocked := True;
    try
      { R-44: tam kilitten sonra once kimlik denetimi. Yol baska bir surecte
        degistirilmisse (VACUUM/Compact/Restore/Rekey ya da unlink edilmis
        inode) RefreshIfStaleForce eski inode'u tazeler ve yazim sessizce
        kaybolurdu. AcquireWrite/AcquireRead/AcquireWriteHold ile ayni sira:
        once EnsureFileIdentity, sonra RefreshIfStaleForce. }
      EnsureFileIdentity;
      RefreshIfStaleForce;
    except
      VDbUnlockStream(FStream);
      FLockedExcl := False;
      FLocked := False;
      { R-51: kimlik/tazeleme hatasindan sonra paylasimli kilide donus de
        basarisiz olabilir; o durumda kapsam kapatilir (asil hata maskelenmez). }
      if FReadDepth > 0 then
      begin
        FLockedShared := TakeSharedLock;
        FLocked := FLockedShared;
        if not FLockedShared then
        begin
          FReadDepth := 0;
          FReadMark := '';
          NoteL('adw2:sh-yok');
        end;
      end;
      raise;
    end;
    FDataWriteDepth := 1;   { P-184: kilit artik bu API'nin. }
    NoteL('adw:ex');
  finally
    LeaveCriticalSection(FWriteCs);
  end;
end;

procedure TVDbPageStore.ReleaseDataWrite;
begin
  if FStream = nil then Exit;
  EnterCriticalSection(FWriteCs);
  try
    { P-184: kilit bu API'den degilse (kisa yazma yolu tutuyor) DOKUNMA —
      eskiden buradaki kosulsuz unlock dis sahibinin kilidini calardi.
      Ic ice kiralamada yalniz en dis Release kilidi birakir. }
    if FDataWriteDepth = 0 then
    begin
      NoteL('rdw:yok');
      Exit;
    end;
    Dec(FDataWriteDepth);
    if FDataWriteDepth > 0 then Exit;
    { Veri penceresi kapandi: degisiklik sayacini SIMDI artir. Acik islem
      rezervasyonu hala bizde olsa da diger sureclerin okuyuculari taze
      veriyi gormeli. }
    if (FGenStream <> nil) and not FReadOnly then
      BumpGen;
    VDbUnlockStream(FStream);
    FLockedExcl := False;
    FLocked := False;
    if FReadDepth > 0 then
    begin
      { R-41: bkz. ReleaseWrite. Sabit 5000 ms yerine FBusyMs; geri
        alinamazsa kilit defteri "kilit yok" kalir ve fail-closed istisna
        atilir (eskiden hata yutuluyor, kilit sessizce kayboluyordu).
        R-51: basarisizlikta okuma kapsami da kapatilir. }
      if Assigned(FOnAfterWriteUnlock) then FOnAfterWriteUnlock(Self);
      FLockedShared := TakeSharedLock;
      FLocked := FLockedShared;
      if not FLockedShared then
        FailSharedLockLost('rdw');
    end;
    NoteL('rdw:bitti');
  finally
    LeaveCriticalSection(FWriteCs);
  end;
end;

procedure TVDbPageStore.OpenEx(ACreate: Boolean; AReadOnly: Boolean;
  ABusyMs: Integer);
var
  exists: Boolean;
  t0: QWord;
  xT0: QWord;
  needUpgrade: Boolean;
  ver32: LongWord;
  z, storedId: QWord;
begin
  if FStream <> nil then Exit;
  { Sprint D (5.1): uyelik indeksi onceki oturumdan kalmis olabilir. }
  FreeIndexClear;
  exists := FileExists(FPath);
  if not exists and not ACreate then
    raise EVdbPageStore.Create('veritabani dosyasi yok: ' + FPath);
  if AReadOnly and not exists then
    raise EVdbPageStore.Create('salt-okunur acilis: dosya yok: ' + FPath);
  FBusyMs := ABusyMs;
  { SKILL9 (Fix 9ar): acilisin IC asamalari ayri ayri isaretlenir. f9aq/3
    olcumu: bir store `open:ex excl=1` ile 30 sn gorunuyordu; "kilidi aldi
    ama nerede takildi" sorusu yalniz asama ile cevaplanabilir. Uretimde
    maliyet tek string atamasi; teshis ciktisi yalniz kilit hatasinda. }
  Trace('open:file');
  try
    { P-84: VDbOpenStreamNoFlock — Unix'te FPC'nin FileOpen'i paylasim
      modunu acilis aninda flock(SH,NB) olarak uygular; baska surec EX
      tutarken acilis EAGAIN ile dusuyordu (prochk cocuk surecleri).
      Windows'ta davranis ayni (TFileStream + fmShareDenyNone). }
    FStream := VDbOpenStreamNoFlock(FPath, AReadOnly, not exists);
  except
    on E: Exception do
    begin
      { 2026-10-25 (Sprint 3.10): baska bir islem/akis dosyayi tutuyorsa
        ham isletim sistemi hatasi yerine ACIK bir kilit hatasi ver.
        Windows'ta paylasim ihlali (32/33), Unix'te flock cakismasi
        EAGAIN ("Try again") olarak gelir. }
      if VDbIsSharingViolation(E) then
        raise EVdbPageStore.Create(
          'veritabani dosyasi kullanimda (baska islem acik): ' + FPath +
          ' [' + E.ClassName + ': ' + E.Message + ']')
      else
        raise;
    end;
  end;
  try
    { v3.16: SURECLER ARASI COK YAZARLILIK.
      ONCEDEN acilista yazar oturum TAM kilit aliyordu: ayni dosyaya ikinci
      surec hic acamiyordu. Artik HER oturum PAYLASIMLI kilit alir; yazma
      girisinde (AcquireWrite) paylasimli birakilip tam kilit alinir, cikista
      tersi yapilir. Iki surec ayni anda acabilir ve sirayla yazar.
      Yeni dosyayi olusturan oturum, basligi yazarken TAM kilit tutar. }
    { v3.63 (SKILL5 7.1): ACILAN FIZIKSEL DOSYANIN KIMLIGI saklanir; her
      kilit alisinda karsilastirilir (bkz. EnsureFileIdentity). }
    FSigFileIdOk := VDbFileIdentity(FPath, FSigFileId);
    ArmDirNotify;
    FLockedShared := False;
    FLockedExcl := False;
    FLocked := False;
    { v3.16: SURECLER ARASI COK YAZARLILIK — kilit semantigi OLCULEREK
      belirlendi (lckprobe):
        * PAYLASIMLI kilit = YALNIZ OKUMA. Ayni handle uzerinden bile yazma
          EWriteError verir.
        * TAM kilit = yalniz bu handle; BASKA handle'dan okuma da EReadError
          verir.
      Sonuc: kilit ALINMADAN dosyadan okumak guvenli degildir (baska surec
      tam kilitliyken okuma patlar). Bu yuzden YAZAN oturum acilisi HER ZAMAN
      tam kilit altinda yapar (WAL kurtarma, yukseltme, meta yazimi hep
      yazma), isi bitince PAYLASIMLI kilit'e iner. Boylece iki surec ayni
      anda ACIK olabilir; yazma aninda sirayla tam kilide yukselir. }
    if not AReadOnly then
    begin
      Trace('open:ex');
      LockExclusive;
      xT0 := GetTickCount64;
      FLockedExcl := True;
      FLocked := True;
      Trace('open:locked');
    end
    else
    begin
      Trace('open:sh');
      if not TakeSharedLock then
        raise EVdbPageStore.Create(
          'veritabani mesgul: paylasimli kilit alinamadi (baska bir surec ' +
          'tam kilitli): ' + FPath);
      FLockedShared := True;
      FLocked := True;
      Trace('open:locked');
    end;
    try
      FPhysSize := FStream.Size;
      FReadOnly := AReadOnly;
      if exists then
      begin
        LoadMeta;
        { C-2: eski (kimliksiz) dosyada kimlik BIR KEZ uretilip meta
          sayfaya yazilir. Salt-okunur oturum yazmadigi icin kimlik 0
          kalir; `.gen` dogrulamasi boyle bir dosyada durabil LSN'i
          sifirlar (guvenli taraf). }
        if (not AReadOnly) and (FDbId = 0) then
        begin
          FDbId := NewDbStoreId;
          SaveMeta;
          VDbFlushStream(FStream);
        end;
      end
      else
        begin
          SetupEncryptionForCreate;
          FPageCount := 1;
          FFreeTrunk := 0;
          FFreeCount := 0;
          FreeIndexClear;
          FLSN := 1;
          FCreated := DateTimeToUnix(Now, False);
          FDbId := NewDbStoreId;
          FStream.Size := RequiredFileSize(1);
          FPhysSize := FStream.Size;
          SaveMeta;
          VDbFlushStream(FStream);
        end;
      { v3.16: YAZAN oturumda kilit SAKLANMAZ. Oturum boyu paylasimli kilit
        tutmak ikinci yazar surecin onunu tikiyordu (olculdu: prochk B 20 s
        bekleyip acilamadi). Artik kilit ISLEM BASINA alinir: AcquireRead /
        AcquireWrite. v3.18: ayni kural SALT-OKUNUR oturum icin de gecerli;
        acik RO oturum artik yazarlari bloklamaz. }
      { v3.16: degisiklik sayaci (<db>.gen). Paylasima acik; her surec kendi
        handle'i ile okur/yazar; yoksa olusturulur. Kilit BIRAKILMADAN once
        acilir ki acilis artisi ile yaris olmasin. }
      try
        { P-84: kilitlenmesiz acis (bkz. VDbOpenStreamNoFlock) — .gen
          sayac dosyasi da yazarlar arasi paylasilir. }
        Trace('open:gen');
        FGenStream := VDbOpenStreamNoFlock(FPath + '.gen', False, False);
      except
        { SALT-OKUNUR OTURUM DOSYA OLUSTURMAZ: `.gen` yoksa nil kalir
          (motor her yerde nil kontrolu yapiyor). Eskiden burada
          create=True ile dosya yaratiliyordu; tek dosyali bir veritabani
          salt-okunur acildiginda dizinde ikinci dosya birakiyordu. }
        if AReadOnly then
          FGenStream := nil
        else
        try
          FGenStream := VDbOpenStreamNoFlock(FPath + '.gen', False, True);
        except
          FGenStream := nil;
        end;
      end;
      if FGenStream <> nil then
      begin
        if AReadOnly then
        begin
          { SALT-OKUNUR: `.gen` dosyasina YAZILMAZ (kimlik senkronu, bolge
            buyutme, sayac artirma hepsi yazma). Yalniz sayac okunur; boylece
            "salt-okunur inceleme veritabanini degistirmez" kurali korunur. }
          if FGenStream.Size >= 8 then
            FSigGen := ReadGen
          else
            FSigGen := 0;
        end
        else
        begin
        { C-2: `.gen` 24 bayt: 0 gen sayaci, 8 durabil LSN, 16 DB kimligi.
          Kimlik meta sayfadaki FDbId ile eslesmiyorsa dosya BASKA (veya
          yeniden olusturulmus) bir veritabanina aittir: durabil LSN
          GECERSIZDIR, kalici olarak sifirlanir. Eski 16 baytlik dosya
          buyutulur; gen sayaci korunur, LSN sifirlanir (fazladan fsync). }
        if FGenStream.Size >= VDB_GEN_SIZE then
        begin
          FSigGen := ReadGen;
          FGenStream.Position := VDB_GEN_ID_OFF;
          storedId := 0;
          if FGenStream.Read(storedId, SizeOf(storedId)) <> SizeOf(storedId) then
            storedId := 0;
          if (FDbId = 0) or (storedId <> FDbId) then
          begin
            z := 0;
            FGenStream.Position := 8;
            FGenStream.WriteBuffer(z, 8);  { durabil LSN = 0 }
            FGenStream.Position := VDB_GEN_ID_OFF;
            FGenStream.WriteBuffer(FDbId, 8);
            VDbFlushStream(FGenStream);
          end;
        end
        else
        begin
          if FGenStream.Size < 8 then
          begin
            FSigGen := 0;
            FGenStream.Position := 0;
            FGenStream.WriteBuffer(FSigGen, 8);
          end
          else
            FSigGen := ReadGen;
          { v3.x: 8/16 -> 24 bayt. Uzayan bolge sifir olmali; acikca yaz. }
          FGenStream.Size := VDB_GEN_SIZE;
          FGenStream.Position := 8;
          z := 0;
          FGenStream.WriteBuffer(z, 8);  { durabil LSN = 0 }
          FGenStream.Position := VDB_GEN_ID_OFF;
          FGenStream.WriteBuffer(FDbId, 8);
          VDbFlushStream(FGenStream);
        end;
        { P1-1: tablo kapsamli sayac bolgesi (eski dosyada buyutulur). }
        Trace('open:scope');
        EnsureScopeArea;
        { v3.25: sayac eslemesi (yalniz okuma hizlandirmasi). }
        Trace('open:map');
        MapGen;
        { v3.16: her YAZAR oturum acilisi sayaci bir kez ilerletir: acilis
          sirasinda yazilan meta (surum yukseltmesi) boylece diger sureclere
          de bildirilmis olur. Maliyet: oturum basina 8 bayt. }
        if not AReadOnly then
        begin
          Trace('open:bump');
          BumpGen;
        end;
        end;
      end;
      { v3.31: onbellek bos, diskteki meta kadar taze. Kurtarma bunu
        SetViewLsn ile ilerletecek (bkz. TVdbPageEngine.Open). }
      FViewLsn := FLSN;
      { v3.18: acilis bitince kilit BIRAKILIR (hem yazan hem RO). Boylece
        iki surec ayni anda acik olabilir; kilit yalniz islem basina alinir. }
      if FLockedExcl or FLockedShared then
      begin
        { SKILL9 (Fix 9bh, TESHIS): yazma acilisinda tam kilidin ne kadar
          tutuldugu. Uzun sure (ozellikle .gen fsync) diger oturumlarin
          LockExclusive 30 s penceresini yakiyor olabilir. }
        if FLockedExcl then
          NoteL(Format('oex:xms=%d', [GetTickCount64 - xT0]));
        Trace('open:unlock');
        VDbUnlockStream(FStream);
        FLockedExcl := False;
        FLockedShared := False;
        FLocked := False;
      end;
      { SKILL23: baska bir surec/surec ici oturum varken yan dosyalarin
        silinmemesi icin acik oturum isareti. }
      FSessionMarker := VDbSessionMarkerAcquire(FPath);
      Trace('open:done');
    except
      if FLockedShared or FLockedExcl then VDbUnlockStream(FStream);
      FLocked := False;
      FLockedShared := False;
      FLockedExcl := False;
      UnmapGen;
      FreeAndNil(FGenStream);
      FreeAndNil(FStream);
      raise;
    end;
  except
    FreeAndNil(FStream);
    raise;
  end;
end;

function TVdbPageStore.OtherOpenSessions: Integer;
begin
  { SKILL23: POSIX'te surecler arasi oturum isareti ayni surecteki
    oturumlari da kapsar; isaret alinamadiysa surec ici sayaca dus. }
  Result := VDbSessionMarkerOthers(FPath, FSessionMarker);
  if Result = 0 then
    Result := GenRefOthers(FPath);
end;

function HasDiskIdxSidecar(const ADbPath: string): Boolean;
// SKILL12: bu veritabanina ait kalici disk indeksi (`vdbidx_<k>.dix`)
// var mi? Yalniz KENDI adlandirma kalibimiz aranir; baska dosyalara
// dokunulmaz. Amac: `.gen` kapsam damgalarini kapanista silmemek.
var
  sr: TSearchRec;
  dir: string;
begin
  Result := False;
  dir := ExtractFilePath(ADbPath);
  if dir = '' then Exit;
  if SysUtils.FindFirst(dir + 'vdbidx_*.dix', faAnyFile, sr) = 0 then
  try
    repeat
      if (sr.Attr and faDirectory) = 0 then
      begin
        Result := True;
        Break;
      end;
    until SysUtils.FindNext(sr) <> 0;
  finally
    SysUtils.FindClose(sr);
  end;
end;

procedure TVDbPageStore.Close;
var
  keepExcl, flushOk: Boolean;
  genPath: string;
begin
  if FStream = nil then Exit;
  { v3.32 TEK DOSYA: `.gen` kapanista silinecekse tam kilidi `.gen`
    silinene KADAR birakma (bkz. asagidaki finally). }
  keepExcl := FDropGenOnClose and (not FReadOnly);
  { v3.33 DUZELTME (olculen veri kaybi): ayni surecte ayni dosyaya acik
    BASKA bir depo varsa `.gen`i SILME. Aksi halde o oturumun sayac ve
    kimlik dosyasi ayaklarinin altindan cekilir; iki oturum farkli gen
    kimligi tasir, RefreshIfStaleForce hic ateslenmez ve yazarlar
    birbirinin onayli sayfalarini ezer (bkz. GenRefAdd ustundeki not). }
  if keepExcl and (OtherOpenSessions > 0) then
    keepExcl := False;
  { SKILL12: DISK INDEKSI varsa `.gen` KORUNUR. `.gen` kapsam alani
    disk indekslerinin damgasini tasir; silinirse her yeni surec damgayi
    okuyamaz ve TUM indeksleri yeniden insa eder (dogru ama bosa is).
    `.dix` yan dosyasi olan bir veritabani zaten cok dosyali oldugu icin
    tek-dosya sozu burada ek olarak bozulmaz; `.dix` yoksa davranis
    degismez (v3.32 aynen). }
  if keepExcl and HasDiskIdxSidecar(FPath) then
    keepExcl := False;
  { R-49: `.gen` yalnizca flush GERCEKTEN basariliysa silinir. Eski kod
    keepExcl'i AcquireWrite/Flush'tan once hesaplayip hata yolunda da
    siliyordu; POSIX'te baska surecin acik `.gen` inode'u unlink edilir,
    nesil sayaci ikiye bolunur ve RefreshIfStaleForce yabanci commit'leri
    goremez. }
  flushOk := False;
  genPath := FPath + '.gen';
  try
    try
      if not FReadOnly then
      begin
        { v3.16: yazma basligi/sayfalari icin tam kilit gerekir. }
        AcquireWrite;
        try
          Flush(True);
          { v3.1: onceden ayrilmis parcayi kirp: dosya boyu = mantiksal boy. }
          TrimToLogical;
          flushOk := True;
        finally
          FWriteDepth := 0;
          FDataWriteDepth := 0;  { P-184 }
          { R-49: flush/kilic basarisizsa `.gen` SILINMEZ; ayrica tam kilidi
            birakmadan once keepExcl'i dusur (asagidaki kosul da bunu ister). }
          if not flushOk then
            keepExcl := False;
          if not keepExcl then
          begin
            if FLockedExcl then VDbUnlockStream(FStream);
            FLockedExcl := False;
            FLocked := False;
          end;
        end;
      end;
    finally
      { P-84: rezervasyon kapanista birakilmali — Store.Close'un kendi
        AcquireWrite'i .gen EX alir; finally eskiden yalniz .odb kilidini
        birakiyordu. Unix'te sizan EX sonraki oturumun/surecin tum
        yazmalarini sonsuza dek blokluyordu (minimal yeniden uretici:
        wslrepro — 2. oturum 'yazar rezervasyonu alinamadi'). }
      if FReserved then
        UnlockGen;
      FReserved := False;
      UnmapGen;
      FreeAndNil(FGenStream);
      { v3.32 TEK DOSYA: tam kilit HALA bizdeyken `.gen`i sil. Bu sirada
        baska bir surec ayni veritabanini acik tutamaz (her okuyucu/yazar
        paylasimli ya da tam kilit ister ve tam kilit onlarla celisir),
        dolayisiyla acik handle birakip yarim kalan bir `.gen` olusmaz.
        Silinemezse (izin/antivirus) yalnizca eski davranisa donulur:
        dosya kalir, dogruluk bozulmaz. }
      if keepExcl and flushOk and FLockedExcl and (genPath <> '') then
      begin
        try
          if FileExists(genPath) then SysUtils.DeleteFile(genPath);
        except
          { yutulur: `.gen` silinememesi bir dogruluk hatasi degildir }
        end;
      end;
      if FLockedShared then VDbUnlockStream(FStream);
      if FLockedExcl then VDbUnlockStream(FStream);
      FreeAndNil(FStream);
      FreeAndNil(FSessionMarker);
      FLocked := False;
      FLockedShared := False;
      FLockedExcl := False;
      FWriteDepth := 0;
      FDataWriteDepth := 0;  { P-184 }
      { B-05: tutulan rezervasyon derinligi kapanista kalmasin. Aksi
        halde yeniden acilan ayni nesnede FHoldDepth > 0 gorulup
        rezervasyon ALINMADAN yazma yoluna girilir (sayac sizintisi). }
      FHoldDepth := 0;
      FHoldOwner := 0;
      DropDirNotify;
    end;
  finally
    DropCache;
    FreeIndexClear;
  end;
end;

procedure TVDbPageStore.CloseNoFlush;
begin
  if FStream = nil then Exit;
  if FLockedShared then VDbUnlockStream(FStream);
  if FLockedExcl then VDbUnlockStream(FStream);
  { P-84: rezervasyon kapanista BIRAKILMALI (bkz. Close). }
  if FReserved then
    UnlockGen;
  FReserved := False;
  UnmapGen;
  FreeAndNil(FGenStream);
  FreeAndNil(FStream);
  FLocked := False;
  FLockedShared := False;
  FLockedExcl := False;
  FWriteDepth := 0;
  FDataWriteDepth := 0;  { P-184 }
  { B-05: bkz. Close - kapanistan sonra derinlik sifir olmali. }
  FHoldDepth := 0;
  { R-43: sahiplik etiketi de kapanista temizlenir. }
  FHoldOwner := 0;
  DropDirNotify;
  FMetaDirty := False;
  DropCache;
  FreeIndexClear;
end;

{ ==================================================== v3.2 salt-okunur katman }

{ v3.18: RO oturumunun WAL imajlarini (FRoPages) bosaltir. Baska bir
  surec commit ettiginde motor bunu cagirir ve WAL'i yeniden uygular.
  Diske HICBIR sey yazilmaz; yalnizca bellek imajlari birakilir. }
procedure TVDbPageStore.ResetReadOnlyImages;
var
  q: PVdbPage;
begin
  if FRoPages = nil then Exit;
  for q in FRoPages.Values do
    FreeMem(q);
  FRoPages.Clear;
  FRoCount := 0;
end;

procedure TVDbPageStore.InstallReadOnlyPage(PageNo: LongWord; P: PVdbPage);
var
  q: PVdbPage;
  buf: TVDbPageBuf;
  dl: LongWord;
begin
  if not FReadOnly then Exit;
  if FRoPages = nil then
    FRoPages := TDictionary<LongWord, PVdbPage>.Create;
  if FRoPages.TryGetValue(PageNo, q) then
    Move(P^, q^, VDB_PAGE_SIZE)
  else
  begin
    GetMem(q, VDB_PAGE_SIZE);
    Move(P^, q^, VDB_PAGE_SIZE);
    FRoPages.Add(PageNo, q);
    Inc(FRoCount);
  end;
  if PageNo = VDB_HDR_PAGE then
  begin
    { Meta imaji WAL'den geldi: mantiksal alanlari tazele, DISKE YAZMA.
      Boylece WAL'de buyuyen dosya bu oturumda tam gorunur. }
    Move(q^, buf, VDB_PAGE_SIZE);
    Move(buf[12], dl, 4);
    if dl >= 1 then FPageCount := dl;
    Move(buf[16], FFreeTrunk, 4);
    Move(buf[20], FFreeCount, 4);
    Move(buf[24], FLSN, 4);
  end
  else if PageNo >= FPageCount then
    FPageCount := PageNo + 1;
end;

function TVDbPageStore.ReadOnlyPageCount: Integer;
begin
  Result := FRoCount;
end;

{ ============================================================ okuma/yazma }

{ v3.19 — KILIT CAKISMASI (olculdu: pcbench 4 surec, 8 kosuda 2 kez
  "EReadError: Stream read error"; teshis eklendiginde ayrinti netlesti:
  "sayfa 1 okunamadi (konum 4096, dosya boyu 282624, mantiksal sayfa 5)" —
  yani dosya SAGLAM, EOF yok).

  NEDEN: Windows'ta byte-araligi kilidi (LockFileEx) TUM dosyayi kapsiyor.
  Bir surec TAM kilit tutarken baska surecin ReadFile'i ERROR_LOCK_VIOLATION
  (33) ile duser; TFileStream bunu "Stream read error" yapar. Iyimser modda
  islem ARASINDA kilit tutulmuyor (bilincli: okuyucular bloklanmasin), bu
  yuzden bir islemin okuma sayfalari baska surecin TAM kilidi altinda
  kalabiliyor.

  COZUM: okuma kilit ihlaliyle duserse PAYLASIMLI kilidi ALAYIM yeniden
  dene. Kilit tutmuyorken aldigimiz icin karsilikli kilitlenme yok; TAM
  kilit tutan surec commit'ini bitirince okuma surer. Kilit zaten bizdeyse
  yeniden denemek anlamsiz (gercek bozulma) -> hemen acik hata. }
procedure TVDbPageStore.ReadBytesAt(Pos: Int64; var Buf; Len: Integer;
  PageNo: LongWord);
var
  tries: Integer;
  selfShared: Boolean;
  ok: Boolean;
  err: string;
  t0: Int64;
{$IFDEF UNIX}
  n: ssize_t;
  e: cint;
{$ENDIF}
begin
  tries := 0;
  selfShared := False;
  { B-07: gecici paylasimli kilit HER cikista birakilir. Once temizlik
    yalniz basari yolundaydi; hata raise'i bu blogu atliyor ve veri
    akisinda SH kilit sizintisi birakiyordu (sonraki tam kilit yukseltmesi
    kilitlenebilir, kilit defterinde sahte "Shared" kaydi kalirdi). }
  try
    repeat
      ok := True;
      err := '';
      try
        t0 := VdbPfNowUs;   // P-177: ham okuma gecikmesi ornegi
{$IFDEF UNIX}
        { SKILL33 D: POSIX pread konumsal tek syscall; FileSeek+ReadFile
          paylasilan konumu kullanir ve 9p/DrvFs'te iki syscall yapar.
          Kisa/hatali okumada ayni istisna yoluyla yeniden denenir. }
        if Len > 0 then
        begin
          repeat
            n := FpPRead(cint(FStream.Handle), @Buf, Len, Pos);
            if n < 0 then
            begin
              e := fpgeterrno;
              if e = ESysEINTR then Continue;
              raise Exception.CreateFmt('pread hatasi (%d)', [e]);
            end;
            Break;
          until False;
          if n <> Len then
            raise Exception.CreateFmt('eksik okuma: %d/%d bayt', [n, Len]);
        end;
{$ELSE}
        FStream.Position := Pos;
        FStream.ReadBuffer(Buf, Len);
{$ENDIF}
        { EWMA: on-okuma karari bu degere bakar (bkz. PrefetchWindow). }
        FPfReadUs := (FPfReadUs * 7 + (VdbPfNowUs - t0)) div 8;
        Inc(FPfReadSamples);
      except
        on E: Exception do
        begin
          ok := False;
          err := E.Message;
        end;
      end;
      if ok then Break;
      Inc(tries);
      if (tries <= 8) and ((not FLockedExcl) and (not FLockedShared)) then
      begin
        { Kilidi al (yazar bitene kadar bekler), sonra tekrar dene. }
        if TakeSharedLock then
        begin
          selfShared := True;
          Continue;
        end;
        { SKILL9 (Fix 9c) - UZUN TAM KILIT. `TakeSharedLock` FBusyMs boyunca
          bekler; yine de alinamadiysa elde HICBIR kilit yoktur ve disk
          icerigi okunabilir durumdadir: karsi taraf yalnizca UZUN bir tam
          kilit tutuyordur (olculen: cok yazicili soak'ta tam onbellek
          tazeleme sirasinda 44 okuma hatasi). Bu bir bozulma degil, gecici
          bir kilittir; bu yuzden kisa bir ara verip YENI tur deneriz.
          Fail-closed korunur: tur siniri (8) asilirsa hata acikca yukselir.
          Kilit ZATEN bizde ise yukaridaki dal calismaz ve gercek bozulma
          hemen bildirilir. }
        Sleep(20);
        Continue;
      end;
      raise EVdbPageStore.Create(Format(
        'sayfa %d okunamadi (konum %d, dosya boyu %d, mantiksal sayfa %d,' +
        ' kilit paylasimli=%d tam=%d, deneme %d): %s',
        [PageNo, Pos, FStream.Size, FPageCount, Ord(FLockedShared),
         Ord(FLockedExcl), tries, err]));
    until False;
  finally
    if selfShared then
      VDbUnlockStream(FStream);
  end;
end;

{ C-16: yalniz gercek VDbPage imajlarinda LSN alani vardir. Freelist trunk
  sayfalari ham bicimdedir ('VFT1'); 20. bayt onlarin ikinci girdisidir.
  Bu ayrim LSN damgalama, bayat-yazma korumasi ve bayat-okuma denetiminde
  kullanilir. }
function IsVdbPageImage(P: PVdbPage): Boolean; inline;
begin
  Result := (P <> nil) and (PageHdr(P)^.Magic = VDB_PAGE_MAGIC);
end;

function IsTrunkImage(P: PVdbPage): Boolean; inline;
var
  m: LongWord;
begin
  Result := False;
  if P = nil then Exit;
  Move(P^[0], m, SizeOf(m));
  Result := (m = VDB_TRUNK_MAGIC) or (m = VDB_TRUNK_MAGIC_V2);
end;

function IsTrunkV2Image(P: PVdbPage): Boolean; inline;
var
  m: LongWord;
begin
  Result := False;
  if P = nil then Exit;
  Move(P^[0], m, SizeOf(m));
  Result := m = VDB_TRUNK_MAGIC_V2;
end;

function ImageKnownLsn(P: PVdbPage; out Lsn: LongWord): Boolean;
begin
  Lsn := 0;
  if IsVdbPageImage(P) then
  begin
    Lsn := PageHdr(P)^.LSN;
    Result := True;
  end
  else if IsTrunkV2Image(P) then
  begin
    Move(P^[VDB_TRUNK_LSN_OFF], Lsn, SizeOf(Lsn));
    Result := True;
  end
  else
    Result := False;
end;

function TrunkImageValid(P: PVdbPage; PageNo: LongWord): Boolean;
var
  magic, selfNo, crc: LongWord;
  q: PLongWord;
begin
  Result := False;
  if P = nil then Exit;
  Move(P^[0], magic, SizeOf(magic));
  if (magic <> VDB_TRUNK_MAGIC) and (magic <> VDB_TRUNK_MAGIC_V2) then Exit;
  Move(P^[12], selfNo, SizeOf(selfNo));
  if selfNo <> PageNo then Exit;
  q := PLongWord(@P^[VDB_PAGE_BODY_END]);
  crc := q^;
  Result := VDbCrc32Of(P^, VDB_PAGE_BODY_END) = crc;
end;

procedure TVDbPageStore.CheckReadImage(PageNo: LongWord; P: PVdbPage);
var
  err: string;
begin
  { Freelist trunk sayfalari ham bicimlidir ('VFT1'); baslik alanlari
    VDbPage basligi degildir, bu yuzden denetlenmez. }
  if IsTrunkImage(P) then Exit;
  if not IsVdbPageImage(P) then
  begin
    { Tamamen sifir sayfa: dosya yeni uzatildi ve sayfa henuz yazilmadi.
      Bunu bozulma saymak yanlis olur; cagiran PageInit ile dolduracak. }
    if (P^[0] = 0) and (P^[1] = 0) then Exit;
    raise EVDbException.CreateFmt(ecCorrupt,
      'sayfa %d taninmiyor (ne VDbPage ne trunk)', [PageNo]);
  end;
  { Basliktaki sayfa numarasi kendi numarasiyla ayni olmali. Uyusmazsa
    yanlis sayfa okunmus ya da imaj kaymis demektir; ikisi de sessiz veri
    bozulmasi uretir. }
  if PageNoOf(P) <> PageNo then
    raise EVDbException.CreateFmt(ecCorrupt,
      'sayfa %d: yanlis sayfa imaji (baslikta %d)', [PageNo, PageNoOf(P)]);
  if FVerifyOnRead and (not PageVerify(P, err)) then
    raise EVDbException.CreateFmt(ecCorrupt, 'sayfa %d: %s', [PageNo, err]);
end;

procedure TVDbPageStore.CheckFreshRead(PageNo: LongWord; P: PVdbPage);
{ C-3: disk imajinin LSN'i bu oturumun gorunumunden (ViewLsn) BUYUKSE
  sayfa bu surecin gordugu bir commit'e ait degildir; baska bir surecin
  checkpoint'i olabilir. Karisik gorunum (sayfa A eski, sayfa B yeni)
  uretmek yerine acikca reddedilir; motor onbellegi tazeleyip okumayi
  yeniden dener. FViewLsn = 0 gorunum henuz kurulmadi demektir (dogrudan
  Store kullanimi) -> denetim yapilmaz. Trunk ve meta sayfalarda damga
  yoktur. }
var
  lsn: LongWord;
begin
  if FViewLsn = 0 then Exit;
  if PageNo = VDB_HDR_PAGE then Exit;
  if not IsVdbPageImage(P) then Exit;
  lsn := PageHdr(P)^.LSN;
  if lsn > FViewLsn then
    raise EVdbPageStale.Create(Format(
      'sayfa %d bayat: disk LSN %d > gorunum LSN %d ' +
      '(baska surec checkpoint etmis; onbellek tazelenmeli)',
      [PageNo, lsn, FViewLsn]));
end;

function TVDbPageStore.TryRefreshAfterStale: Boolean;
{ C-3: bayat okuma uzerine onbellegi tazeler. Cagri sirasinda PINLI
  cerceve varsa tazeleme (DropCache/InstallPage) pinli isaretcileri
  gecersiz kilabilecegi icin yapilmaz; guvenli reddetme korunur.
  FStaleRetry: tazelemenin kendisi okuma yapip yeniden bayatlik gorurse
  ic ice tazeleme baslatilmaz. }
var
  i: Integer;
begin
  Result := False;
  if FStaleRetry then Exit;
  if not Assigned(FOnRefreshed) then Exit;
  for i := 0 to High(FFrames) do
    if (FFrames[i].PageNo <> 0) and (FFrames[i].Pins > 0) then Exit;
  FStaleRetry := True;
  try
    FOnRefreshed(Self);
    Result := True;
  finally
    FStaleRetry := False;
  end;
end;

procedure TVDbPageStore.ReadPageAt(PageNo: LongWord; P: PVdbPage);
var
  env: TBytes;
  plain: TBytes;
begin
  if PageNo >= FPageCount then
    raise EVdbPageStore.Create(Format('sayfa %d yok (toplam %d)',
      [PageNo, FPageCount]));
  FStream.Position := OffsetOf(PageNo);
  if FEncrypted then
  begin
    { Yeni uzatilan sayfa: dosya sifirla doldurulmustur; sifreli zarf yok.
      PageInit hemen uzerine yazacagi icin okuma atlanir. }
    if PageNo = FFreshPage then
    begin
      FFreshPage := 0;
      FillChar(P^, VDB_PAGE_SIZE, 0);
      Inc(FReads);
      Exit;
    end;
    SetLength(env, VDB_ENC_ENVELOPE);
    ReadBytesAt(OffsetOf(PageNo), env[0], VDB_ENC_ENVELOPE, PageNo);
    if not VDbPageOpen(FKey, FSalt, PageNo, env, plain) then
      raise EVdbPageStore.Create(Format(
        'sayfa %d: sifre cozulemedi (yanlis anahtar ya da bozuk zarf)',
        [PageNo]));
    Move(plain[0], P^, VDB_PAGE_SIZE);
  end
  else
  begin
    ReadBytesAt(OffsetOf(PageNo), P^, VDB_PAGE_SIZE, PageNo);
    { v3.38: okunan imaj dogrulanmadan onbellege alinmaz. }
    CheckReadImage(PageNo, P);
  end;
  Inc(FReads);
  { C-3: bayat sayfa korlemesine onbellege alinmaz. }
  CheckFreshRead(PageNo, P);
end;

procedure TVDbPageStore.WriteBytesChecked(Pos: Int64; const Buf; Len: Integer);
var
  allow: Integer;
begin
  { v3.40 / SKILL3 §12.1: `THandleStream.Write` kisa yazmayi 0'a cevirir;
    bu yuzden disk dolu tek basina sessiz kalabilir. Burada hem enjekte
    edilen hata (yalniz test) hem de kisa yazma ACIKCA hataya cevrilir. }
  if Assigned(FOnWriteFault) then
  begin
    allow := FOnWriteFault(Pos, Len);
    if allow < 0 then
      raise EVDbException.CreateFmt(ecIOError,
        'disk yazma hatasi: konum %d, %d bayt', [Pos, Len]);
    if (allow > 0) and (allow < Len) then
    begin
      { Kisa yazma: gercek disk doldugunda olan budur. Bu kadar bayt
        yazilir, sonra KONTROLLU hata verilir; cagiran cerceve kirli kalir. }
      FStream.WriteBuffer(Buf, allow);
      raise EVDbException.CreateFmt(ecIOError,
        'disk dolu / kisa yazma: konum %d, %d/%d bayt', [Pos, allow, Len]);
    end;
    if allow >= Len then
    begin
      FStream.WriteBuffer(Buf, Len);
      Exit;
    end;
  end;
  FStream.WriteBuffer(Buf, Len);
end;

procedure TVDbPageStore.WritePageAt(PageNo: LongWord; P: PVdbPage);
var
  env: TBytes;
  plain: TBytes;
begin
  if FReadOnly then
    raise EVdbPageStore.Create(Format(
      'salt-okunur veritabani: sayfa %d yazilamaz', [PageNo]));
  { v3.16 guvenlik agi: paylasimli kilit altinda yazma olmaz. }
  EnsureIoWrite;
  FStream.Position := OffsetOf(PageNo);
  if FEncrypted then
  begin
    SetLength(plain, VDB_PAGE_SIZE);
    Move(P^, plain[0], VDB_PAGE_SIZE);
    if not VDbPageSeal(FKey, FSalt, PageNo, plain, env) then
      raise EVdbPageStore.Create(Format('sayfa %d sifrelenemedi', [PageNo]));
    WriteBytesChecked(OffsetOf(PageNo), env[0], VDB_ENC_ENVELOPE);
  end
  else
    WriteBytesChecked(OffsetOf(PageNo), P^, VDB_PAGE_SIZE);
  Inc(FWrites);
end;

function TVDbPageStore.StaleOnDisk(PageNo: LongWord; P: PVdbPage): Boolean;
{ C-16/C-1 bayat yazma korumasi: sayfa konumundaki mevcut imajin LSN
  damgasi yeni imajin damgasindan BUYUKSE bu yazma atlanir. Baska bir
  surec daha yeni bir commit imajini yazmis ve WAL'i budamistir; eski
  imaji uzerine yazmak o commit'i kalici olarak siler.

  SKILL31: VFT2 freelist trunk sayfalari da 16. baytta LSN tasir ve
  korumaya katilir (trunk <-> heap tur degisimi dahil). Eski VFT1
  trunk'larda LSN yoktur; orada koruma uygulanmaz. Meta sayfa haric.
  Diskteki imaj gecersiz/yarim ise (sihirli sayi, kendi numarasi veya CRC
  tutmuyorsa) damgasina guvenilmez; yazmaya izin verilir. Okuma hatasi
  (EOF / bozuk zarf) da yazma yonundedir (diskLsn=0). }
var
  localLsn, diskLsn: LongWord;
  hasLsn: Boolean;
  img: TVdbPageBuf;
  env, plain: TBytes;
begin
  Result := False;
  if PageNo = VDB_HDR_PAGE then Exit;
  if PageNo >= FPageCount then Exit;   { yeni sayfa: diskte imaj yok }
  hasLsn := ImageKnownLsn(P, localLsn);
  if not hasLsn then Exit;
  diskLsn := 0;
  try
    if FEncrypted then
    begin
      { Zarf AEAD ile butunluk dogrular; cozulen duz imaj denetlenir. }
      SetLength(env, VDB_ENC_ENVELOPE);
      ReadBytesAt(OffsetOf(PageNo), env[0], VDB_ENC_ENVELOPE, PageNo);
      if VDbPageOpen(FKey, FSalt, PageNo, env, plain) then
      begin
        Move(plain[0], img, VDB_PAGE_SIZE);
        if IsVdbPageImage(@img) and (PageHdr(@img)^.PageNo = PageNo) then
          diskLsn := PageHdr(@img)^.LSN
        else if TrunkImageValid(@img, PageNo) then
        begin
          if IsTrunkV2Image(@img) then
            Move(img[VDB_TRUNK_LSN_OFF], diskLsn, SizeOf(diskLsn))
          else
            diskLsn := 0;
        end;
      end;
    end
    else
    begin
      ReadBytesAt(OffsetOf(PageNo), img, VDB_PAGE_SIZE, PageNo);
      { CRC de denetlenir: yarim kalmis bir yazmanin baytlarindan buyuk
        bir "LSN" okunup dogru yerel imaj atlatilamaz. }
      if IsVdbPageImage(@img) and (PageHdr(@img)^.PageNo = PageNo) and
         (PageCrcCalc(@img) = PageCrcStored(@img)) then
        diskLsn := PageHdr(@img)^.LSN
      else if TrunkImageValid(@img, PageNo) then
      begin
        if IsTrunkV2Image(@img) then
          Move(img[VDB_TRUNK_LSN_OFF], diskLsn, SizeOf(diskLsn))
        else
          diskLsn := 0;
      end;
    end;
  except
    diskLsn := 0;
  end;
  Result := diskLsn > localLsn;
end;

function TVDbPageStore.DiskNewerLiveCells(PageNo: LongWord; P: PVdbPage;
  out DiskLive: Integer): Boolean;
{ SKILL9 (Fix 9x) - BAYAT CERCEVE ILE YANLIS SERBEST BIRAKMA/TAHSIS.
  FreePage/AllocPage'un canli-hucre korumasi ONBELLEKTEKI imaja bakar.
  Cerceve bayatsa (diskte daha yeni LSN'li imaj varsa) koruma sessizce
  atlanir: dolu sayfa serbest listeye girer, sonra baska tahsis onu
  PageInit ile siler. Olculen: tek sayfa = 24 bitisik onayli satir kaybi,
  tum teshis sayaclari 0. Burada disk imaji dogrudan okunur; disk daha
  yeniyse ve canli hucre tasiyorsa cagiran islemi REDDEDER (fail-closed,
  veri kaybi yerine acik hata). Disk imaji gecersiz/okunamazsa False
  doner: eski davranis korunur (yanlis pozitif uretmemek icin). }
var
  diskLsn: LongWord;
  img: TVdbPageBuf;
  env, plain: TBytes;
begin
  Result := False;
  DiskLive := 0;
  if PageNo = VDB_HDR_PAGE then Exit;
  if PageNo >= FPageCount then Exit;
  if not IsVdbPageImage(P) then Exit;
  diskLsn := 0;
  try
    if FEncrypted then
    begin
      SetLength(env, VDB_ENC_ENVELOPE);
      ReadBytesAt(OffsetOf(PageNo), env[0], VDB_ENC_ENVELOPE, PageNo);
      if not VDbPageOpen(FKey, FSalt, PageNo, env, plain) then Exit;
      Move(plain[0], img, VDB_PAGE_SIZE);
      if IsVdbPageImage(@img) and (PageHdr(@img)^.PageNo = PageNo) then
        diskLsn := PageHdr(@img)^.LSN
      else
        Exit;
    end
    else
    begin
      { Once yalnizca baslik okunur: disk LSN'i yerel LSN'den buyuk degilse
        tam sayfa okumasi ve CRC gereksizdir. Aday daha yeniyse tam sayfa
        okunup CRC denetlenir; yarim yazma/bozuk imaj ayni sekilde reddedilir. }
      ReadBytesAt(OffsetOf(PageNo), img, VDB_PAGE_HDR, PageNo);
      if not (IsVdbPageImage(@img) and (PageHdr(@img)^.PageNo = PageNo)) then
        Exit;
      if PageHdr(@img)^.LSN <= PageHdr(P)^.LSN then Exit;
      ReadBytesAt(OffsetOf(PageNo), img, VDB_PAGE_SIZE, PageNo);
      if IsVdbPageImage(@img) and (PageHdr(@img)^.PageNo = PageNo) then
      begin
        if PageCrcCalc(@img) = PageCrcStored(@img) then
          diskLsn := PageHdr(@img)^.LSN
        else
          Exit;
      end
      else
        Exit;
    end;
  except
    Exit;
  end;
  Result := diskLsn > PageHdr(P)^.LSN;
  if Result and (PageTypeOf(@img) = VDB_PAGE_HEAP) then
    DiskLive := PageLiveCount(@img);
end;

function TVDbPageStore.PickVictim: Integer;
var
  i, passes: Integer;
begin
  { CLOCK: pinli olmayan ilk cerceveyi sec; Ref set ise temizle ve gec. }
  for passes := 0 to 1 do
  begin
    for i := 0 to FPoolPages - 1 do
    begin
      FClock := (FClock + 1) mod FPoolPages;
      if FFrames[FClock].PageNo = 0 then Exit(FClock);
      if FFrames[FClock].Pins > 0 then Continue;
      if FFrames[FClock].Ref then
      begin
        FFrames[FClock].Ref := False;
        Continue;
      end;
      Exit(FClock);
    end;
  end;
  { Tum cerceveler pinli ya da hepsi Ref'li: ikinci turda Ref'lere de bak. }
  for i := 0 to FPoolPages - 1 do
  begin
    FClock := (FClock + 1) mod FPoolPages;
    if (FFrames[FClock].PageNo <> 0) and (FFrames[FClock].Pins = 0) then
      Exit(FClock);
  end;
  raise EVdbPageStore.Create('buffer pool dolu: tahliye edilecek sayfa yok');
end;

function TVDbPageStore.LoadFrame(PageNo: LongWord; AImage: PVdbPage): Integer;
var
  idx: Integer;
  fromPending: Boolean;
  curTxnImage: Boolean;
  roP: PVdbPage;
begin
  idx := PickVictim;
  if FFrames[idx].PageNo <> 0 then
  begin
    if FFrames[idx].Dirty then
    begin
      if Assigned(FOnSpill) then
        { Write-ahead: sayfa WAL tamponuna alinir, DISKE YAZILMAZ.
          Commit edilmemis sayfa veritabani dosyasina hicbir zaman
          girmez; okuma OnMiss ile tampondan karsilanir. }
        FOnSpill(FFrames[idx].PageNo, @FFrames[idx].Data)
      else
      begin
        PageSeal(@FFrames[idx].Data);
        { C-16: bayat imaj baskasinin daha yeni commit imajinin uzerine
          yazilmaz (bkz. StaleOnDisk). }
        if not StaleOnDisk(FFrames[idx].PageNo, @FFrames[idx].Data) then
          WritePageAt(FFrames[idx].PageNo, @FFrames[idx].Data);
      end;
      FFrames[idx].Dirty := False;
    end;
    HashDel(FFrames[idx].PageNo);
    Inc(FEvictions);
  end;
  if AImage <> nil then
  begin
    { C-1 (v3.31 boslugu): imaj WAL'den gelir ama VERI DOSYASINDA
      olmayabilir (commit yalnizca WAL'e yazar). TEMIZ isaretlenirse
      sonraki Checkpoint onu yazmadan WAL'i budar ve onayli imaj
      kaybolur. Yazma modunda KIRLI isaretlenir; Flush, WAL budanmadan
      dosyaya yazar. TxnMark=0: imaj zaten WAL'dedir, commit setine
      katilmaz (TxnPages TxnMark=FTxnId ister). }
    Move(AImage^, FFrames[idx].Data, VDB_PAGE_SIZE);
    FFrames[idx].PageNo := PageNo;
    FFrames[idx].Pins := 0;
    FFrames[idx].Dirty := not FReadOnly;
    FFrames[idx].TxnMark := 0;
    FFrames[idx].Trusted := False;
    FFrames[idx].Ref := True;
    HashPut(PageNo, idx);
    Exit(idx);
  end;
  fromPending := False;
  curTxnImage := False;
  if (FRoPages <> nil) and FRoPages.TryGetValue(PageNo, roP) then
  begin
    { v3.2 salt-okunur: imaj WAL'den geldi, diskte olmayabilir. }
    Move(roP^, FFrames[idx].Data, VDB_PAGE_SIZE);
    fromPending := True;
  end
  else if Assigned(FOnMiss) and FOnMiss(PageNo, @FFrames[idx].Data) then
  begin
    { imaj WAL tamponundan geldi; diskten okumaya gerek yok. Bu imaj
      veri dosyasinda HENUZ yok: cerceve kirli isaretlenmezse checkpoint
      onu atlar ve WAL budanir -> sayfa kaybolur. }
    fromPending := True;
    curTxnImage := (FOnMissMark = FTxnId);
  end
  else
  begin
    try
      { P-177: sirali taramanin on-okuma tamponu varsa disk okumasi
        atlanir. Tampon yoksa/lacaksa normal yol. }
      if not TryPrefetched(PageNo, @FFrames[idx].Data) then
        ReadPageAt(PageNo, @FFrames[idx].Data);
    except
      { C-3: okuma reddedildi (bayat sayfa). Cagiran tazeleyip yeniden
        deneyecek; gozde cerceve yarim bir durumda kalmamali. }
      HashDel(PageNo);
      FFrames[idx].PageNo := 0;
      FFrames[idx].Pins := 0;
      FFrames[idx].Dirty := False;
      FFrames[idx].TxnMark := 0;
      FFrames[idx].TxnListMark := 0;
      FFrames[idx].Trusted := False;
      FFrames[idx].Ref := False;
      raise;
    end;
  end;
  FFrames[idx].PageNo := PageNo;
  FFrames[idx].Pins := 0;
  { Salt-okunurda HICBIR sey kirli degildir; aksi halde Flush yazmaya
    calisirdi. Yazma modunda pending imaji kirli isaretlenir. }
  if FReadOnly then
    FFrames[idx].Dirty := False
  else
    FFrames[idx].Dirty := fromPending;
  { v3.1: pending'den gelen imaj WAL'de olmayabilir (tahliye commit'ten
    ONCE olduysa). Mark'i guncel islem yap ki bir sonraki Commit onu yazsin;
    gereksiz yazim zararsiz, atlanan yazim VERI KAYBI olurdu. }
  { Onceki commit'lerden gelen pending/FRoPages imaji WAL'de zaten vardir;
    TxnMark=0 ile commit setine katilmaz (yalniz checkpoint Flush'i
    dosyaya yazar). Yalniz guncel islemde tahliye edilmis imaj (Mark=FTxnId)
    guncel commit'e girer. Aksi halde tam tarama/okuma tum sayfalari
    kirletip her commit'te WAL'e yeniden yaziyordu. }
  if FReadOnly then FFrames[idx].TxnMark := 0
  else if curTxnImage then
  begin
    FFrames[idx].TxnMark := FTxnId;
    { P-54: guncel islemden gelen pending imaji kirli listeye girer. }
    if FFrames[idx].TxnListMark <> FTxnId then
    begin
      FFrames[idx].TxnListMark := FTxnId;
      if FTxnDirtyCount >= Length(FTxnDirty) then
        SetLength(FTxnDirty, FTxnDirtyCount * 2 + 8);
      FTxnDirty[FTxnDirtyCount] := idx;
      Inc(FTxnDirtyCount);
    end;
  end
  else FFrames[idx].TxnMark := 0;
  { Pending imaj ayni surecte uretilmis surec ici tampondur; diskten gelen
    imajlarin aksine burada PageVerify CRC'si tekrar hesaplanmaz (CRC
    muhurleme WAL AppendFrame / Flush / InstallPage asamasindadir). FRoPages
    WAL imajidir, pending gibi guvenilir. }
  FFrames[idx].Trusted := fromPending;
  FFrames[idx].Ref := True;
  HashPut(PageNo, idx);
  Result := idx;
end;

function TVDbPageStore.GetPageInternal(PageNo: LongWord; DoVerify: Boolean;
  out P: PVdbPage): Boolean;
var
  idx: Integer;
  e: string;
begin
  Result := False;
  P := nil;
  if FStream = nil then
    raise EVdbPageStore.Create('depo acik degil');
  if (PageNo = 0) or (PageNo >= FPageCount) then Exit;
  idx := FindFrame(PageNo);
  if idx >= 0 then
    Inc(FPageHits)
  else
  begin
    Inc(FPageMisses);
    try
      idx := LoadFrame(PageNo);
    except
      on Ex: EVdbPageStale do
      begin
        { C-3: onbellegi tazele ve okumayi BIR kez yeniden dene. Tazeleme
          mumkun degilse (pinli cerceve / geri cagri yok) reddetme korunur. }
        if not TryRefreshAfterStale then
          raise;
        idx := FindFrame(PageNo);
        if idx < 0 then
          idx := LoadFrame(PageNo);
      end;
    end;
    if DoVerify and not FFrames[idx].Trusted and
       not PageVerify(@FFrames[idx].Data, e) then
    begin
      HashDel(PageNo);
      FFrames[idx].PageNo := 0;
      FFrames[idx].Pins := 0;
      FFrames[idx].TxnMark := 0;
      FFrames[idx].TxnListMark := 0;
      raise EVdbPageStore.Create(Format('sayfa %d bozuk: %s', [PageNo, e]));
    end;
  end;
  Inc(FFrames[idx].Pins);
  FFrames[idx].Ref := True;
  P := @FFrames[idx].Data;
  Result := True;
end;

function TVDbPageStore.GetPage(PageNo: LongWord; out P: PVdbPage): Boolean;
begin
  Result := GetPageInternal(PageNo, True, P);
end;

function TVDbPageStore.GetPageIdx(PageNo: LongWord; out P: PVdbPage;
  out Idx: Integer): Boolean;
var
  e: string;
begin
  { GetPageInternal ile ayni akis; cerceve indeksi disari cikarilir.
    (GetPageInternal'e out Idx eklense iki cagirici daha etkilenirdi;
    burada bilincli kopya — sicak yol icin ucuz tutuldu.) }
  Result := False;
  P := nil;
  Idx := -1;
  if FStream = nil then
    raise EVdbPageStore.Create('depo acik degil');
  if (PageNo = 0) or (PageNo >= FPageCount) then Exit;
  Idx := FindFrame(PageNo);
  if Idx >= 0 then
    Inc(FPageHits)
  else
  begin
    Inc(FPageMisses);
    try
      Idx := LoadFrame(PageNo);
    except
      on Ex: EVdbPageStale do
      begin
        { C-3: bkz. GetPageInternal — tazele, BIR kez yeniden dene. }
        if not TryRefreshAfterStale then
          raise;
        Idx := FindFrame(PageNo);
        if Idx < 0 then
          Idx := LoadFrame(PageNo);
      end;
    end;
    if not FFrames[Idx].Trusted and
       not PageVerify(@FFrames[Idx].Data, e) then
    begin
      HashDel(PageNo);
      FFrames[Idx].PageNo := 0;
      FFrames[Idx].Pins := 0;
      FFrames[Idx].TxnMark := 0;
      FFrames[Idx].TxnListMark := 0;
      raise EVdbPageStore.Create(Format('sayfa %d bozuk: %s', [PageNo, e]));
    end;
  end;
  Inc(FFrames[Idx].Pins);
  FFrames[Idx].Ref := True;
  P := @FFrames[Idx].Data;
  Result := True;
end;

procedure TVDbPageStore.ReleaseIdx(Idx: Integer; Dirty: Boolean);
begin
  { Release ile ayni govde; FindFrame atlanir (cagiran indeksi bilir). }
  if (Idx < 0) or (Idx >= FPoolPages) then
    raise EVdbPageStore.Create(Format('ReleaseIdx: gecersiz cerceve %d', [Idx]));
  if FFrames[Idx].Pins <= 0 then
    raise EVdbPageStore.Create(Format('ReleaseIdx: cerceve %d pinli degil', [Idx]));
  { SKILL28 P0/Q5: pin once birakilir; asagidaki SetLength/ecLimit
    istisnasi pin sizmamali (checkpoint pinli sayfada patliyordu). }
  Dec(FFrames[Idx].Pins);
  if Dirty then
  begin
    FFrames[Idx].Dirty := True;
    { C-16: yerel degisiklik damgasi (ust sinir FLSN). Freelist trunk
      sayfasinda 20. bayt ikinci girdidir; damga oraya yazilirsa trunk
      bozulur ve CRC bayat kalir. Trunk damgalanmaz. }
    if not IsTrunkImage(PVdbPage(@FFrames[Idx].Data)) then
      PageHdr(PVdbPage(@FFrames[Idx].Data))^.LSN := FLSN;
    if FFrames[Idx].TxnMark <> FTxnId then
      FFrames[Idx].TxnMark := FTxnId;
    if FFrames[Idx].TxnListMark <> FTxnId then
    begin
      FFrames[Idx].TxnListMark := FTxnId;
      if FTxnDirtyCount >= Length(FTxnDirty) then
        SetLength(FTxnDirty, FTxnDirtyCount * 2 + 8);
      FTxnDirty[FTxnDirtyCount] := Idx;
      Inc(FTxnDirtyCount);
    end;
  end;
end;

function TVDbPageStore.GetRawPage(PageNo: LongWord; out P: PVdbPage): Boolean;
begin
  Result := GetPageInternal(PageNo, False, P);
end;

{ P-177 isci: kendisine ayrilan slot araliginin HAM baytlarini KENDI dosya
  taniticiyla okur. Ana akisin FStream konumu paylasilmaz. Hicbir depo
  alani (cerceve, hash, sayac) burada YAZILMAZ; yalniz FPfData/FPfValid
  slotlari doldurulur ve her slot tek bir isciye aittir. Okuma hatasi
  slotu GECERSIZ birakir; ana akis normal yola duser. }
procedure VdbPrefetchWorker(ACtx: Pointer; AChunkIx, ALo, AHi: Integer);
var
  S: TVDbPageStore;
  fs: THandleStream;
  i: Integer;
begin
  S := TVDbPageStore(ACtx);
  fs := nil;
  try
    try
      fs := VDbOpenStreamNoFlock(S.FPath, True, False, 'pf');
    except
      Exit;   // tum slotlar gecersiz kalir -> seri okuma
    end;
    for i := ALo to AHi do
    begin
      if S.FPfPages[i] = 0 then Continue;
      try
        fs.Position := S.OffsetOf(S.FPfPages[i]);
        fs.ReadBuffer(S.FPfData[i][0], S.FPfSize);
        S.FPfValid[i] := True;
      except
        S.FPfValid[i] := False;
      end;
    end;
  finally
    fs.Free;
  end;
end;

procedure TVDbPageStore.PrefetchEnd;
begin
  FPfActive := False;
  SetLength(FPfPages, 0);
  SetLength(FPfData, 0);
  SetLength(FPfValid, 0);
end;

procedure TVDbPageStore.PrefetchWindow(AFirst, ALast: LongWord;
  Skip: PByte; SkipCount: Integer);
var
  pno: LongWord;
  cnt, i: Integer;
begin
  PrefetchEnd;
  if FStream = nil then Exit;
  { P-177: yalniz G/C'nin gercekten pahali oldugu olculdugunde paralelles.
    Onbellek sicakken (<= esik) is parcacigi acmak saf maliyettir. }
  if not FPfForce then
    if (FPfReadSamples < 8) or (FPfReadUs < FPfThresholdUs) then Exit;
  if AFirst < 1 then AFirst := 1;
  if ALast >= FPageCount then
  begin
    if FPageCount = 0 then Exit;
    ALast := FPageCount - 1;
  end;
  if AFirst > ALast then Exit;
  if FEncrypted then FPfSize := VDB_ENC_ENVELOPE
  else FPfSize := VDB_PAGE_SIZE;
  SetLength(FPfPages, Integer(ALast - AFirst + 1));
  SetLength(FPfData, Length(FPfPages));
  SetLength(FPfValid, Length(FPfPages));
  cnt := 0;
  for pno := AFirst to ALast do
  begin
    { Budanan sayfa hic okunmaz (bkz. TVdbHeap.ScanAllRawPaged). }
    if (Skip <> nil) and (pno < LongWord(SkipCount)) and (Skip[pno] <> 0) then
      Continue;
    { Yeni uzatilan sayfada sifreli zarf yok; ReadPageAt ozel yol uygular. }
    if pno = FFreshPage then Continue;
    { Cerceve onbelleginde olan sayfa diskten OKUNMAYACAK. }
    if FindFrame(pno) >= 0 then Continue;
    FPfPages[cnt] := pno;
    SetLength(FPfData[cnt], FPfSize);
    FPfValid[cnt] := False;
    Inc(cnt);
  end;
  if cnt < 4 then
  begin
    { Kucuk pencere: is parcacigi uyandirma maliyeti getiriden buyuk. }
    SetLength(FPfPages, 0);
    SetLength(FPfData, 0);
    SetLength(FPfValid, 0);
    Exit;
  end;
  SetLength(FPfPages, cnt);
  SetLength(FPfData, cnt);
  SetLength(FPfValid, cnt);
  if not ThreadPoolReady then
    if not InitThreadPool(0) then Exit;
  FPfActive := True;
  Inc(FPfWindows);
  VdbParallelForChunked(0, cnt - 1, ParallelWorkerCount,
    VdbPrefetchWorker, Self);
  for i := 0 to cnt - 1 do
    if FPfValid[i] then Inc(FPfPagesRead);
end;

function TVDbPageStore.TryPrefetched(PageNo: LongWord; P: PVdbPage): Boolean;
var
  i: Integer;
  plain: TBytes;
begin
  Result := False;
  if not FPfActive then Exit;
  for i := 0 to High(FPfPages) do
    if FPfPages[i] = PageNo then
    begin
      FPfPages[i] := 0;   // tek tuketim
      if not FPfValid[i] then Exit;
      if FEncrypted then
      begin
        try
          if not VDbPageOpen(FKey, FSalt, PageNo, FPfData[i], plain) then
            Exit;   // normal yol ayni hatayi ayrintili verir
        except
          Exit;
        end;
        Move(plain[0], P^, VDB_PAGE_SIZE);
      end
      else
        Move(FPfData[i][0], P^, VDB_PAGE_SIZE);
      { R-52: on-okuma iscisi AYRI ve KILITSIZ bir handle ile okur; imaj
        torn olabilir. Normal yoldaki butunluk denetimi burada da yapilir.
        Imaj gecersizse onbellege ALINMAZ; `Result` False doner ve kilitli
        normal yol (`ReadPageAt`) ayni sayfayi okuyup ayrintili `ecCorrupt`
        hatasi verir. Bu kontrol olmadan yanlis sayfaya ait gecerli bir imaj
        istenen sayfa olarak oturuma giriyordu (sessiz veri bozulmasi). }
      try
        CheckReadImage(PageNo, P);
      except
        on E: EVDbException do Exit;
      end;
      Inc(FReads);
      { C-3: bayat sayfa korlemesine onbellege alinmaz. }
      CheckFreshRead(PageNo, P);
      Exit(True);
    end;
end;

procedure TVDbPageStore.Release(PageNo: LongWord; Dirty: Boolean);
var
  idx: Integer;
begin
  idx := FindFrame(PageNo);
  if idx < 0 then
    raise EVdbPageStore.Create(Format('Release: sayfa %d onbellekte degil', [PageNo]));
  if FFrames[idx].Pins <= 0 then
    raise EVdbPageStore.Create(Format('Release: sayfa %d pinli degil', [PageNo]));
  { SKILL28 P0/Q5: pin once birakilir; asagidaki SetLength/ecLimit
    istisnasi pin sizmamali. }
  Dec(FFrames[idx].Pins);
  if Dirty then
  begin
    FFrames[idx].Dirty := True;
    { C-16: yerel degisiklik damgasi (ust sinir FLSN). Trunk sayfasi
      damgalanmaz (20. bayt trunk girdisidir; bkz. ReleaseIdx). }
    if not IsTrunkImage(PVdbPage(@FFrames[idx].Data)) then
      PageHdr(PVdbPage(@FFrames[idx].Data))^.LSN := FLSN;
    { v3.1: bu islemde degisti -> bir sonraki Commit bu cerceveyi WAL'e yazar.
      P-54: cerceve listeye yalnizca geciste eklenir (tekrar kirletmede
      zaten listededir). }
    if FFrames[idx].TxnMark <> FTxnId then
      FFrames[idx].TxnMark := FTxnId;
    if FFrames[idx].TxnListMark <> FTxnId then
    begin
      { v3.37 / SKILL3 §12: tek islemde degisen sayfa sayisi tavani.
        Butce disi dev bir islem WAL'i ve bellegi sinirsiz buyutemez;
        asimda kontrollu `ecLimit`, islem geri alinabilir kalir. }
      if FTxnDirtyCount >= VDB_MAX_TXN_PAGES then
        raise EVDbException.CreateFmt(ecLimit,
          'islem boyu siniri asildi (%d sayfa)', [Int64(VDB_MAX_TXN_PAGES)]);
      FFrames[idx].TxnListMark := FTxnId;
      if FTxnDirtyCount >= Length(FTxnDirty) then
        SetLength(FTxnDirty, FTxnDirtyCount * 2 + 8);
      FTxnDirty[FTxnDirtyCount] := idx;
      Inc(FTxnDirtyCount);
    end;
  end;
end;

procedure TVDbPageStore.ExtendFile(out NewPageNo: LongWord);
begin
  { v3.37 / SKILL3 §12: BELGELENMIS sinirlar. Onceden FPageCount sinirsiz
    artiyordu; LongWord tasmasi sayfa numaralarini sessizce sarmalayabilir
    ve iki farkli sayfa ayni numarayi tasirdi (sessiz veri bozulmasi).
    Simdi kontrollu hata: commit edilmemis islem geri alinir, dosya gecerli
    kalir. }
  if FPageCount >= VDB_MAX_PAGES then
    raise EVDbException.CreateFmt(ecLimit,
      'sayfa siniri asildi (%d >= %d)', [Int64(FPageCount), Int64(VDB_MAX_PAGES)]);
  if RequiredFileSize(FPageCount + 1) > VDB_MAX_DB_BYTES then
    raise EVDbException.CreateFmt(ecLimit,
      'veritabani boyu siniri asildi (%.0f MB > %.0f MB)',
      [RequiredFileSize(FPageCount + 1) / (1024.0 * 1024.0),
       VDB_MAX_DB_BYTES / (1024.0 * 1024.0)]);
  NewPageNo := FPageCount;
  { v3.42: SAYFA SAYISI ANCAK DOSYA BUYUDUKTEN SONRA YAYINLANIR. Onceki
    sira (Inc -> GrowTo) disk dolu hatasinda FPageCount'u bir artiriyor
    ama dosyayi buyutmuyordu; kapanista meta daha buyuk bir sayfa sayisi
    yazar, yeniden acilis ise diski daha kisa bulur. Kontrollu hata
    verilir ve mantiksal boy ARTMAZ. }
  GrowTo(RequiredFileSize(FPageCount + 1));
  Inc(FPageCount);
  FFreshPage := NewPageNo;
  FMetaDirty := True;
  FStructDirty := True;
end;

procedure TVDbPageStore.GrowTo(Required: Int64);
var
  want: Int64;
begin
  if Required <= FPhysSize then Exit;
  { v3.37 / SKILL3 §12: buyume yolunda da belgelenmis tavan. ExtendFile'a
    ek olarak dogrudan GrowTo cagrilari (checkpoint/pending yazimi) ayni
    siniri asmaz. }
  if Required > VDB_MAX_DB_BYTES then
    raise EVDbException.CreateFmt(ecLimit,
      'veritabani boyu siniri asildi (%.0f MB > %.0f MB)',
      [Required / (1024.0 * 1024.0), VDB_MAX_DB_BYTES / (1024.0 * 1024.0)]);
  { v3.2: salt-okunur oturumda dosya BUYUTULMEZ. WAL ile buyuyen sayfalar
    yalnizca bellek katmaninda yasar. }
  if FReadOnly then
  begin
    FPhysSize := Required;
    Exit;
  end;
  EnsureIoWrite;
  { Parca halinde uzat: her sayfa icin ayri SetSize cagrisi yapilmaz. }
  want := Required + VDB_GROW_BYTES;
  { v3.40 / SKILL3 §12.1: dosya buyutme de disk dolu ile karsilasabilir.
    Ham `EWriteError` yerine kontrollu `ecIOError`; dosya mantiksal boyu
    ARTIRILMAZ, yani yarim uzatilmis bir dosya sozlesmesi olusmaz. }
  try
    FStream.Size := want;
  except
    on E: Exception do
      raise EVDbException.CreateFmt(ecIOError,
        'veritabani buyutulemedi (disk dolu?): %s', [E.Message]);
  end;
  FPhysSize := want;
end;

procedure TVDbPageStore.TrimToLogical;
var
  want: Int64;
begin
  if FStream = nil then Exit;
  if FReadOnly then Exit;
  want := RequiredFileSize(FPageCount);
  if FPhysSize <= want then Exit;
  EnsureIoWrite;
  FStream.Size := want;
  FPhysSize := want;
  { SKILL33 Sira 7 (olculen: WSL W=8/T=10000, 44 tx 'eksik okuma: 0/4096
    bayt'; meta 713 sayfa, dosya 712 sayfa). TrimToLogical yalniz
    Store.Close'da yazma rezervasyonu/tam kilit altinda cagrilir ve
    dosyayi kucultur. Nesil sayaci ARTIRILMAZSA diger oturumlar eski
    FPhysSize onbellegiyle (or. 768 sayfa) kalir; RefreshIfStaleForce
    gen esit gorup atlar; ExtendFile -> GrowTo 'Required <= FPhysSize'
    diyerek dosyayi buyutmeden gecer, meta yeni sayfayi duyurur ama
    sayfa diskte yoktur. Kucultme de bir yazar degisikligidir: gen
    artirilir, diger oturumlar tazelenip FPhysSize'i FStream.Size'den
    yeniler. }
  BumpGen;
end;

{ ================================================================= freelist }

procedure TVDbPageStore.TrunkInit(P: PVdbPage; PageNo, NextTrunk: LongWord);
var
  crc: LongWord;
  q: PLongWord;
  magic, zero: LongWord;
begin
  FillChar(P^, VDB_PAGE_SIZE, 0);
  magic := VDB_TRUNK_MAGIC_V2;
  zero := 0;
  Move(magic, P^[0], SizeOf(magic));
  Move(NextTrunk, P^[4], SizeOf(NextTrunk));
  Move(zero, P^[8], SizeOf(zero));
  Move(PageNo, P^[12], SizeOf(PageNo));
  Move(zero, P^[VDB_TRUNK_LSN_OFF], SizeOf(zero));
  crc := VDbCrc32Of(P^, VDB_PAGE_BODY_END);
  q := PLongWord(@P^[VDB_PAGE_BODY_END]);
  q^ := crc;
end;

procedure TVDbPageStore.TrunkSeal(P: PVdbPage);
var
  crc: LongWord;
  q: PLongWord;
begin
  crc := VDbCrc32Of(P^, VDB_PAGE_BODY_END);
  q := PLongWord(@P^[VDB_PAGE_BODY_END]);
  q^ := crc;
end;

function TVDbPageStore.TrunkGet(var P: PVdbPage): LongWord;
var
  v: LongWord;
begin
  Move(P^[8], v, SizeOf(v));
  Result := v;
end;

procedure TVDbPageStore.TrunkSetCount(P: PVdbPage; N: LongWord);
begin
  Move(N, P^[8], SizeOf(N));
end;

function TVDbPageStore.TrunkNext(P: PVdbPage): LongWord;
var
  v: LongWord;
begin
  Move(P^[4], v, SizeOf(v));
  Result := v;
end;

procedure TVDbPageStore.TrunkSetNext(P: PVdbPage; V: LongWord);
begin
  Move(V, P^[4], SizeOf(V));
end;

function TVDbPageStore.TrunkMaxOf(P: PVdbPage): LongWord;
var
  magic: LongWord;
begin
  Move(P^[0], magic, SizeOf(magic));
  if magic = VDB_TRUNK_MAGIC then
    Result := VDB_TRUNK_MAX
  else
    Result := VDB_TRUNK_MAX_V2;
end;

function TVDbPageStore.TrunkGetLsn(P: PVdbPage): LongWord;
var
  magic, v: LongWord;
begin
  Result := 0;
  Move(P^[0], magic, SizeOf(magic));
  if magic <> VDB_TRUNK_MAGIC_V2 then Exit;
  Move(P^[VDB_TRUNK_LSN_OFF], v, SizeOf(v));
  Result := v;
end;

procedure TVDbPageStore.TrunkSetLsn(P: PVdbPage; V: LongWord);
var
  magic: LongWord;
begin
  Move(P^[0], magic, SizeOf(magic));
  if magic <> VDB_TRUNK_MAGIC_V2 then Exit;
  Move(V, P^[VDB_TRUNK_LSN_OFF], SizeOf(V));
end;

procedure TVDbPageStore.TrunkUpgradeToV2(P: PVdbPage);
var
  magic, magic2, cnt, zero: LongWord;
  i: Integer;
begin
  magic2 := VDB_TRUNK_MAGIC_V2;
  zero := 0;
  Move(P^[0], magic, SizeOf(magic));
  if magic <> VDB_TRUNK_MAGIC then Exit;
  cnt := TrunkGet(P);
  for i := Integer(cnt) - 1 downto 0 do
    Move(P^[VDB_TRUNK_HDR + i * SizeOf(LongWord)],
         P^[VDB_TRUNK_HDR_V2 + i * SizeOf(LongWord)], SizeOf(LongWord));
  Move(magic2, P^[0], SizeOf(magic2));
  Move(zero, P^[VDB_TRUNK_LSN_OFF], SizeOf(zero));
end;

function TVDbPageStore.TrunkEntry(P: PVdbPage; I: Integer): LongWord;
var
  v: LongWord;
  hdr: Integer;
begin
  if TrunkMaxOf(P) = VDB_TRUNK_MAX then
    hdr := VDB_TRUNK_HDR
  else
    hdr := VDB_TRUNK_HDR_V2;
  Move(P^[hdr + I * SizeOf(LongWord)], v, SizeOf(v));
  Result := v;
end;

procedure TVDbPageStore.TrunkSetEntry(P: PVdbPage; I: Integer; V: LongWord);
var
  hdr: Integer;
begin
  if TrunkMaxOf(P) = VDB_TRUNK_MAX then
    hdr := VDB_TRUNK_HDR
  else
    hdr := VDB_TRUNK_HDR_V2;
  Move(V, P^[hdr + I * SizeOf(LongWord)], SizeOf(V));
end;

function TVDbPageStore.TrunkCheck(P: PVdbPage; out Err: string): Boolean;
var
  magic, cnt, selfNo, crc: LongWord;
  q: PLongWord;
begin
  Result := False;
  Move(P^[0], magic, SizeOf(magic));
  if (magic <> VDB_TRUNK_MAGIC) and (magic <> VDB_TRUNK_MAGIC_V2) then
  begin
    Err := 'freelist trunk sihirli sayisi bozuk';
    Exit;
  end;
  q := PLongWord(@P^[VDB_PAGE_BODY_END]);
  crc := q^;
  if VDbCrc32Of(P^, VDB_PAGE_BODY_END) <> crc then
  begin
    Err := 'freelist trunk CRC tutmadi';
    Exit;
  end;
  Move(P^[8], cnt, SizeOf(cnt));
  if cnt > TrunkMaxOf(P) then
  begin
    Err := Format('freelist trunk sayaci gecersiz: %d', [cnt]);
    Exit;
  end;
  Move(P^[12], selfNo, SizeOf(selfNo));
  if (selfNo = 0) or (selfNo >= FPageCount) then
  begin
    Err := Format('freelist trunk kendi numarasi gecersiz: %d', [selfNo]);
    Exit;
  end;
  Result := True;
end;

{ Sprint D (5.1/5.2): serbest liste uyelik indeksi --------------------- }

procedure TVDbPageStore.FreeIndexClear;
begin
  FFreeIndexReady := False;
  FreeAndNil(FFreeBits);
  FreeAndNil(FTrunkBits);
end;

procedure TVDbPageStore.FreeIndexInvalidate;
begin
  { Zincir disaridan degisti: mevcut bit kumeleri artik bu zinciri
    anlatmiyor. Bellek ucuz olsun diye hemen bosaltmiyoruz; nesil farki
    indeksi gecersiz kilar ve bir sonraki ihtiyacta yeniden kurulur. }
  Inc(FFreeEra);
end;

function TVDbPageStore.FreeIndexValid: Boolean;
begin
  Result := FFreeIndexReady and (FFreeIndexEra = FFreeEra);
end;

procedure TVDbPageStore.FreeIndexEnsureSize;
begin
  if FFreeBits = nil then FFreeBits := TBits.Create;
  if FTrunkBits = nil then FTrunkBits := TBits.Create;
  if FFreeBits.Size < Integer(FPageCount) then
    FFreeBits.Size := Integer(FPageCount);
  if FTrunkBits.Size < Integer(FPageCount) then
    FTrunkBits.Size := Integer(FPageCount);
end;

procedure TVDbPageStore.FreeIndexEnsure;
var
  trunk, nextTrunk, cnt, entry: LongWord;
  { DIKKAT: dongu sayaci Integer. cnt=0 iken 'Integer(cnt)-1' = -1 olur;
    sayac LongWord olsaydi -1 $FFFFFFFF'e donusur ve dongu sayaci asarak
    sayfa disindaki cop girdileri "serbest" sanardi (soak: SO2/SO12). }
  i: Integer;
  P: PVdbPage;
  seen: TDictionary<LongWord, Boolean>;
  e: string;
  era: QWord;
begin
  if FreeIndexValid then Exit;
  era := FFreeEra;
  FreeIndexEnsureSize;
  FFreeBits.ClearAll;
  FTrunkBits.ClearAll;
  FFreeIndexReady := False;   // kurulum yarim kalirsa yeniden kurulsun
  if FStream = nil then Exit;
  seen := TDictionary<LongWord, Boolean>.Create;
  try
    trunk := FFreeTrunk;
    while trunk <> 0 do
    begin
      if trunk >= FPageCount then
        raise EVdbPageStore.CreateFmt(
          'freelist indeksi: trunk aralik disi: %d (sayfa=%d)',
          [trunk, FPageCount]);
      if seen.ContainsKey(trunk) then
        raise EVdbPageStore.CreateFmt(
          'freelist indeksi: trunk zinciri dongulu: %d', [trunk]);
      seen.Add(trunk, True);
      FTrunkBits[trunk] := True;
      if not GetPageInternal(trunk, False, P) then
        raise EVdbPageStore.CreateFmt(
          'freelist indeksi: trunk okunamadi: %d', [trunk]);
      try
        if not TrunkCheck(P, e) then
          raise EVdbPageStore.CreateFmt(
            'freelist indeksi: trunk %d bozuk: %s', [trunk, e]);
        cnt := TrunkGet(P);
        if cnt > TrunkMaxOf(P) then
          raise EVdbPageStore.CreateFmt(
            'freelist indeksi: trunk %d sayaci gecersiz: %d', [trunk, cnt]);
        for i := 0 to Integer(cnt) - 1 do
        begin
          entry := TrunkEntry(P, i);
          if (entry = 0) or (entry >= FPageCount) then
            raise EVdbPageStore.CreateFmt(
              'freelist indeksi: girdi aralik disi: %d (trunk %d)',
              [entry, trunk]);
          if seen.ContainsKey(entry) then
            raise EVdbPageStore.CreateFmt(
              'freelist indeksi: girdi yineleniyor: %d', [entry]);
          seen.Add(entry, True);
          FFreeBits[entry] := True;
        end;
        nextTrunk := TrunkNext(P);
      finally
        Release(trunk, False);
      end;
      trunk := nextTrunk;
    end;
  finally
    seen.Free;
  end;
  { Kurulum sirasinda dis meta benimsenip zincir degistiyse bu indeks
    karisik bir zinciri anlatir: VALID SAYILMAZ (fail-closed). }
  if FFreeEra <> era then
    raise EVdbPageStore.Create(
      'freelist indeksi: kurulum sirasinda zincir nesli degisti');
  FFreeIndexEra := era;
  FFreeIndexReady := True;
end;

function TVDbPageStore.GetFreeTrunk: LongWord;
begin
  Result := FFreeTrunk;
end;

function TVDbPageStore.CollectFreePages(out Pages: TVdbPageNoArray;
  out Err: string): Boolean;
var
  trunk, cnt, i, entry, nextTrunk: LongWord;
  P: PVdbPage;
  e: string;
  seen: TDictionary<LongWord, Boolean>;
  entryCount: LongWord;
begin
  Result := False;
  Err := '';
  Pages := nil;
  if FStream = nil then
  begin
    Err := 'depo acik degil';
    Exit;
  end;
  { Sprint D (5.2): VerifyFreeList ile AYNI kurallar. Onceden burada dongu
    ve yineleme kontrolu yoktu: bozuk bir trunk zinciri (kendine ya da
    geriye baglanan next) acilisi sonsuz donguye sokuyor ve SetLength
    sinirsiz buyuyordu; yinelenen girdi ise ayni sayfayi iki kez "serbest"
    gosterip iki farkli tahsise acik hale getiriyordu. Trunk'lar Pages'e
    eklenmeye devam eder: heap.Open bu kumeyle trunk sayfalarini taramadan
    atlar. }
  seen := TDictionary<LongWord, Boolean>.Create;
  try
    entryCount := 0;
    trunk := FFreeTrunk;
    while trunk <> 0 do
    begin
      if trunk >= FPageCount then
      begin
        Err := Format('serbest liste trunk aralik disi: %d (sayfa=%d)',
          [trunk, FPageCount]);
        Exit;
      end;
      if seen.ContainsKey(trunk) then
      begin
        Err := Format('serbest liste trunk zinciri dongulu: %d', [trunk]);
        Exit;
      end;
      seen.Add(trunk, True);
      SetLength(Pages, Length(Pages) + 1);
      Pages[High(Pages)] := trunk;
      if not GetPageInternal(trunk, False, P) then
      begin
        Err := Format('serbest liste trunk okunamadi: %d', [trunk]);
        Exit;
      end;
      try
        if not TrunkCheck(P, e) then
        begin
          Err := Format('serbest liste trunk %d bozuk: %s', [trunk, e]);
          Exit;
        end;
        cnt := TrunkGet(P);
        { DIKKAT: cnt LongWord; cnt=0 iken 'cnt-1' tasar. }
        if cnt > 0 then
          for i := 0 to Integer(cnt) - 1 do
          begin
            entry := TrunkEntry(P, i);
            if (entry = 0) or (entry >= FPageCount) then
            begin
              Err := Format('serbest liste girdisi aralik disi: %d (trunk %d)',
                [entry, trunk]);
              Exit;
            end;
            if seen.ContainsKey(entry) then
            begin
              Err := Format('serbest liste girdisi yineleniyor: %d', [entry]);
              Exit;
            end;
            seen.Add(entry, True);
            SetLength(Pages, Length(Pages) + 1);
            Pages[High(Pages)] := entry;
            Inc(entryCount);
          end;
        nextTrunk := TrunkNext(P);
      finally
        Release(trunk, False);
      end;
      trunk := nextTrunk;
    end;
    { Sprint D (5.2): sayac ile zincir karsilastirmasi. Uyusmazlik sessizce
      yutulmaz; cagiran (heap.Open) listeyi kullanmayi birakir ve acilis
      taramasi devreye girer. }
    if entryCount <> FFreeCount then
    begin
      Err := Format('serbest liste sayaci tutmuyor: zincirde %d, meta %d',
        [entryCount, FFreeCount]);
      Exit;
    end;
  finally
    seen.Free;
  end;
  Result := True;
end;

function TVDbPageStore.VerifyFreeList(out FreePages: TVdbPageNoArray;
  out Err: string): Boolean;
var
  trunk, cnt, i, entry, nextTrunk: LongWord;
  P: PVdbPage;
  seen: TDictionary<LongWord, Boolean>;
  e: string;
begin
  Result := False;
  Err := '';
  FreePages := nil;
  if FStream = nil then
  begin
    Err := 'depo acik degil';
    Exit;
  end;
  seen := TDictionary<LongWord, Boolean>.Create;
  try
    trunk := FFreeTrunk;
    while trunk <> 0 do
    begin
      if trunk >= FPageCount then
      begin
        Err := Format('freelist trunk numarasi aralik disi: %d (sayfa=%d)',
          [trunk, FPageCount]);
        Exit;
      end;
      if seen.ContainsKey(trunk) then
      begin
        Err := Format('freelist trunk zinciri dongulu: %d', [trunk]);
        Exit;
      end;
      seen.Add(trunk, True);
      if not GetPageInternal(trunk, False, P) then
      begin
        Err := Format('freelist trunk okunamadi: %d', [trunk]);
        Exit;
      end;
      try
        if not TrunkCheck(P, e) then
        begin
          Err := Format('freelist trunk %d bozuk: %s', [trunk, e]);
          Exit;
        end;
        cnt := TrunkGet(P);
        { DIKKAT: cnt LongWord; cnt=0 iken 'cnt-1' tasar ve bos bir
          trunk'ta VERIFY yanlislikla 'girdi aralik disi' verirdi. }
        if cnt > 0 then
          for i := 0 to Integer(cnt) - 1 do
          begin
          entry := TrunkEntry(P, i);
          if (entry = 0) or (entry >= FPageCount) then
          begin
            Err := Format('freelist girdisi aralik disi: %d (trunk %d)',
              [entry, trunk]);
            Exit;
          end;
          if seen.ContainsKey(entry) then
          begin
            Err := Format('freelist girdisi yineleniyor: %d', [entry]);
            Exit;
          end;
          seen.Add(entry, True);
          SetLength(FreePages, Length(FreePages) + 1);
          FreePages[High(FreePages)] := entry;
        end;
        nextTrunk := TrunkNext(P);
      finally
        Release(trunk, False);
      end;
      trunk := nextTrunk;
    end;
    if LongWord(Length(FreePages)) <> FFreeCount then
    begin
      Err := Format('freelist sayaci tutmuyor: zincirde %d, meta %d',
        [Length(FreePages), FFreeCount]);
      Exit;
    end;
    Result := True;
  finally
    seen.Free;
  end;
end;

function TVDbPageStore.FreePage(PageNo: LongWord): Boolean;
var
  trunk, cnt: LongWord;
  P: PVdbPage;
  e: string;
  diskLive: Integer;
begin
  Result := False;
  if FStream = nil then
    raise EVdbPageStore.Create('depo acik degil');
  Inc(VdbStatFreeCalls);
  if (FGenStream <> nil) and (ReadGen <> FSigGen) then
    Inc(VdbStatFreeGenStale);
  if (PageNo = 0) or (PageNo >= FPageCount) then
    raise EVdbPageStore.Create(Format('FreePage: gecersiz sayfa %d', [PageNo]));
  if FindFrame(PageNo) >= 0 then
    if FFrames[FindFrame(PageNo)].Pins > 0 then
      raise EVdbPageStore.Create(Format('FreePage: sayfa %d hala pinli', [PageNo]));

  { SKILL9 (Fix 9aa) OLCULEN SESSIZ KAYIP: serbest birakma karari bu
    oturumun onbellek gorunumunden verilir ("sayfada canli hucre kalmadi").
    Gorunum WAL'in yazilmis ucunun GERISINDE kaldiysa (baska bir oturum
    commit etmis, bu oturum o cerceveleri henuz uygulamamissa) sayfa
    gercekte DOLUDUR. Sayfayi freelist'e vermek, o oturumun commit edilmis
    satirlarini bir sonraki tahsisin PageInit'i ile sessizce siler.
    Olculdu (main thread CRUD + checkpoint, 20 kosuda 1): yazici 17870
    commit, yeniden acilista 17834; kayip TEK ve BITISIK 36 satir, tum
    teshis sayaclari 0 (sessiz yol).
    Kural: gorunum WAL ucuna YETISMEDIYSE serbest birakma ERTELENIR.
    Sayfa bos bir heap sayfasi olarak kalir (yalniz yer sizar); bir sonraki
    tazeleme/commit'te yeniden degerlendirilir. Veri kaybi yerine yer
    sizintisi tercih edilir. }
  if Assigned(FOnFreeSafe) and (not FOnFreeSafe(PageNo)) then
  begin
    Inc(FDeferredFree);
    Inc(VdbStatDeferredFree);
    Exit(False);
  end;

  { Sprint D (5.1): DOUBLE-FREE korumasi. Onceden ayni sayfa ikinci kez
    serbest birakilinca sessizce ikinci bir girdi olusuyordu; iki farkli
    tahsis ayni sayfayi alip birbirinin verisini eziyordu. Trunk sayfalari
    da normal girdi olarak eklenemez. }
  FreeIndexEnsure;
  if not FreeIndexValid then
    raise EVdbPageStore.Create(
      'FreePage: freelist uyelik indeksi kurulamadi (guvenli islem yok)');
  FreeIndexEnsureSize;
  if FTrunkBits[PageNo] then
    raise EVdbPageStore.CreateFmt(
      'FreePage: sayfa %d zaten freelist trunk sayfasi', [PageNo]);
  if FFreeBits[PageNo] then
    raise EVdbPageStore.CreateFmt(
      'FreePage: sayfa %d zaten serbest listesinde', [PageNo]);

  { Sprint D (5.1): CANLI SAYFA korumasi. Dolu bir heap sayfasi serbest
    listeye giremez; aksi halde satirlari iki tahsise acik hale gelirdi.
    AllocPage'daki F-22 kontrolu ayni kuralin ikinci savunmasidir. }
  if GetPageInternal(PageNo, False, P) then
  begin
    if DiskNewerLiveCells(PageNo, P, diskLive) then
    begin
      Release(PageNo, False);
      raise EVdbPageStore.CreateFmt(
        'FreePage: sayfa %d diskte daha yeni imajda %d canli hucre tasiyor ' +
        '(bayat cerceve ile serbest birakma reddedildi)',
        [PageNo, diskLive]);
    end;
    if IsVdbPageImage(P) and (PageTypeOf(P) = VDB_PAGE_HEAP) and
       (PageLiveCount(P) > 0) then
    begin
      Release(PageNo, False);
      raise EVdbPageStore.CreateFmt(
        'FreePage: sayfa %d hala %d canli hucre tasiyor',
        [PageNo, PageLiveCount(P)]);
    end;
    Release(PageNo, False);
  end;

  trunk := FFreeTrunk;
  if trunk = 0 then
  begin
    { Ilk trunk: serbest birakilan sayfanin KENDISINI trunk yap.
      Eski yol ExtendFile ile dosyayi 1 sayfa buyutuyordu (bloatbench:
      tam silmede bosuna +8 KB). Trunk sayfalari FreeCount'a girmez. }
    if not GetPageInternal(PageNo, False, P) then
      raise EVdbPageStore.Create('FreePage: trunk sayfasi olusturulamadi');
    TrunkInit(P, PageNo, 0);
    Release(PageNo, True);
    FFreeTrunk := PageNo;
    FTrunkBits[PageNo] := True;
    FMetaDirty := True;
    FStructDirty := True;
    Exit(True);
  end;

  { Trunk sayfalari VDbPage formati kullanmaz; dogrulamayi TrunkCheck yapar. }
  if not GetPageInternal(trunk, False, P) then
    raise EVdbPageStore.Create('FreePage: trunk okunamadi');
  if not TrunkCheck(P, e) then
  begin
    Release(trunk, False);
    FFreeIndexReady := False;   // zincir guvenilmez: indeks yeniden kurulacak
    raise EVdbPageStore.Create('freelist bozuk: ' + e);
  end;

  cnt := TrunkGet(P);
  if cnt >= LongWord(VDB_TRUNK_MAX_V2) then
  begin
    { Trunk dolu: serbest birakilan sayfayi YENI trunk yap (dosya buyumesin).
      ExtendFile yerine PageNo kullanilir; trunk FreeCount'a girmez. }
    Release(trunk, False);
    if not GetPageInternal(PageNo, False, P) then
      raise EVdbPageStore.Create('FreePage: yeni trunk olusturulamadi');
    TrunkInit(P, PageNo, trunk);
    Release(PageNo, True);
    FFreeTrunk := PageNo;
    FTrunkBits[PageNo] := True;
    FMetaDirty := True;
    FStructDirty := True;
    Exit(True);
  end;

  if TrunkMaxOf(P) = VDB_TRUNK_MAX then
    TrunkUpgradeToV2(P);
  TrunkSetEntry(P, cnt, PageNo);
  TrunkSetCount(P, cnt + 1);
  TrunkSeal(P);
  Release(trunk, True);
  Inc(FFreeCount);
  FFreeBits[PageNo] := True;
  FMetaDirty := True;
  FStructDirty := True;
  Result := True;
end;

procedure TVDbPageStore.FreeEmptyPages(const Pages: array of LongWord;
  out Results: array of Boolean);
var
  i, n, nValid, k, r, idx: Integer;
  valid: array of LongWord;
  resIdx: array of Integer;
  P, TP: PVdbPage;
  trunk, cnt, pageNo: LongWord;
  e: string;
  trunkOpen, trunkDirty: Boolean;
  diskLive: Integer;
begin
  n := Length(Pages);
  for i := 0 to High(Results) do
    Results[i] := False;
  if n = 0 then Exit;
  if FStream = nil then
    raise EVdbPageStore.Create('depo acik degil');
  SetLength(valid, n);
  SetLength(resIdx, n);
  nValid := 0;
  { Faz 1: hicbir seyi degistirmeden TUM sayfalari dogrula. }
  for i := 0 to n - 1 do
  begin
    pageNo := Pages[i];
    if i > High(Results) then Continue;
    Inc(VdbStatFreeCalls);
    if (FGenStream <> nil) and (ReadGen <> FSigGen) then
      Inc(VdbStatFreeGenStale);
    if (pageNo = 0) or (pageNo >= FPageCount) then
      raise EVdbPageStore.Create(Format('FreePage: gecersiz sayfa %d', [pageNo]));
    idx := FindFrame(pageNo);
    if (idx >= 0) and (FFrames[idx].Pins > 0) then
      raise EVdbPageStore.Create(Format('FreePage: sayfa %d hala pinli', [pageNo]));
    if Assigned(FOnFreeSafe) and (not FOnFreeSafe(pageNo)) then
    begin
      Inc(FDeferredFree);
      Inc(VdbStatDeferredFree);
      Continue;
    end;
    FreeIndexEnsure;
    if not FreeIndexValid then
      raise EVdbPageStore.Create(
        'FreePage: freelist uyelik indeksi kurulamadi (guvenli islem yok)');
    FreeIndexEnsureSize;
    if FTrunkBits[pageNo] then
      raise EVdbPageStore.CreateFmt(
        'FreePage: sayfa %d zaten freelist trunk sayfasi', [pageNo]);
    if FFreeBits[pageNo] then
      raise EVdbPageStore.CreateFmt(
        'FreePage: sayfa %d zaten serbest listesinde', [pageNo]);
    if GetPageInternal(pageNo, False, P) then
    begin
      { Guncel yazici isleminde kirletilmis (Dirty + TxnMark=FTxnId) cerceve
        icin disk imaji bu islemin gorunumunden daha yeni olamaz: yazici
        kilidi bizde, FreeIsSafe ReadGen/ViewLsn denetimini gecti. Diskten
        4 KB okuyup LSN/CRC karsilastirmasi (DiskNewerLiveCells) bu durumda
        gereksizdir; diger tum cercevelerde guvenlik denetimi aynen kalir.
        Onemli: cerceve GetPageInternal icinde pending/WAL tamponundan
        YENIDEN yuklenmis olabilir (havuz kucuk, sayfa bu islemde tahliye
        edilmisti); bu durumda pin oncesi idx=-1'dir ama yeni cerceve
        Dirty=True + TxnMark=FTxnId'dir. Guncel indeksi yeniden oku. }
      idx := FindFrame(pageNo);
      if not ((idx >= 0) and FFrames[idx].Dirty and
              (FFrames[idx].TxnMark = FTxnId)) then
        if DiskNewerLiveCells(pageNo, P, diskLive) then
        begin
          Release(pageNo, False);
          raise EVdbPageStore.CreateFmt(
            'FreePage: sayfa %d diskte daha yeni imajda %d canli hucre tasiyor ' +
            '(bayat cerceve ile serbest birakma reddedildi)',
            [pageNo, diskLive]);
        end;
      if IsVdbPageImage(P) and (PageTypeOf(P) = VDB_PAGE_HEAP) and
         (PageLiveCount(P) > 0) then
      begin
        Release(pageNo, False);
        raise EVdbPageStore.CreateFmt(
          'FreePage: sayfa %d hala %d canli hucre tasiyor',
          [pageNo, PageLiveCount(P)]);
      end;
      Release(pageNo, False);
    end;
    valid[nValid] := pageNo;
    resIdx[nValid] := i;
    Inc(nValid);
  end;
  if nValid = 0 then Exit;
  { Faz 2: trunk zincirini toplu doldur; her trunk bir kez pinlenir/muhurlenir. }
  trunkOpen := False;
  trunkDirty := False;
  P := nil;
  try
    for k := 0 to nValid - 1 do
    begin
      pageNo := valid[k];
      r := resIdx[k];
      if FFreeTrunk = 0 then
      begin
        if not GetPageInternal(pageNo, False, TP) then
          raise EVdbPageStore.Create('FreePage: trunk sayfasi olusturulamadi');
        TrunkInit(TP, pageNo, 0);
        Release(pageNo, True);
        FFreeTrunk := pageNo;
        FTrunkBits[pageNo] := True;
        FMetaDirty := True;
        FStructDirty := True;
        Results[r] := True;
        Continue;
      end;
      if not trunkOpen then
      begin
        trunk := FFreeTrunk;
        if not GetPageInternal(trunk, False, P) then
          raise EVdbPageStore.Create('FreePage: trunk okunamadi');
        if not TrunkCheck(P, e) then
        begin
          Release(trunk, False);
          FFreeIndexReady := False;
          raise EVdbPageStore.Create('freelist bozuk: ' + e);
        end;
        trunkOpen := True;
        trunkDirty := False;
      end;
      cnt := TrunkGet(P);
      if cnt >= LongWord(VDB_TRUNK_MAX_V2) then
      begin
        trunk := FFreeTrunk;
        if trunkDirty then
        begin
          TrunkSeal(P);
          Release(trunk, True);
        end
        else
          Release(trunk, False);
        trunkOpen := False;
        trunkDirty := False;
        if not GetPageInternal(pageNo, False, TP) then
          raise EVdbPageStore.Create('FreePage: yeni trunk olusturulamadi');
        TrunkInit(TP, pageNo, trunk);
        Release(pageNo, True);
        FFreeTrunk := pageNo;
        FTrunkBits[pageNo] := True;
        FMetaDirty := True;
        FStructDirty := True;
        Results[r] := True;
        Continue;
      end;
      if TrunkMaxOf(P) = VDB_TRUNK_MAX then
        TrunkUpgradeToV2(P);
      TrunkSetEntry(P, cnt, pageNo);
      TrunkSetCount(P, cnt + 1);
      trunkDirty := True;
      Inc(FFreeCount);
      FFreeBits[pageNo] := True;
      FMetaDirty := True;
      FStructDirty := True;
      Results[r] := True;
    end;
  finally
    if trunkOpen then
    begin
      trunk := FFreeTrunk;
      if trunkDirty then
      begin
        TrunkSeal(P);
        Release(trunk, True);
      end
      else
        Release(trunk, False);
    end;
  end;
end;

function TVDbPageStore.AllocPage(PageType: Byte; out PageNo: LongWord;
  out P: PVdbPage): Boolean;
var
  trunk, cnt, nextTrunk: LongWord;
  tp: PVdbPage;
  e: string;
  extended: Boolean;
  diskLive: Integer;
  popped: Boolean;
begin
  Result := False;
  P := nil;
  PageNo := 0;
  extended := False;
  if FStream = nil then
    raise EVdbPageStore.Create('depo acik degil');

  { SKILL9 (Fix 1): tahsis ONCESI uyelik indeksi guncel nesle getirilir.
    Dis commit sonrasi FFreeTrunk/FFreeCount benimsenmis ama bit kumeleri
    eski zinciri anlatiyor olabilir; bayat indeksle tahsis YAPILMAZ. }
  FreeIndexEnsure;
  if not FreeIndexValid then
    raise EVdbPageStore.Create(
      'AllocPage: freelist uyelik indeksi kurulamadi (guvenli tahsis yok)');

  while (FFreeTrunk <> 0) do
  begin
    trunk := FFreeTrunk;
    if not GetPageInternal(trunk, False, tp) then
      raise EVdbPageStore.Create('AllocPage: trunk okunamadi');
    if not TrunkCheck(tp, e) then
    begin
      Release(trunk, False);
      FFreeIndexReady := False;
      raise EVdbPageStore.Create('freelist bozuk: ' + e);
    end;
    cnt := TrunkGet(tp);
    if cnt = 0 then
    begin
      { Trunk'in kendisi bos sayfa sayilir; zinciri ilerlet. }
      nextTrunk := TrunkNext(tp);
      Release(trunk, False);
      PageNo := trunk;
      FFreeTrunk := nextTrunk;
      if FreeIndexValid then FTrunkBits[PageNo] := False;
      FMetaDirty := True;
      FStructDirty := True;
      Break;
    end;
    popped := False;
    if TrunkMaxOf(tp) = VDB_TRUNK_MAX then
    begin
      { Eski VFT1 trunk yazilirken VFT2'ye yukseltilir. Dolu VFT1 (1019
        girdi) VFT2'ye sigmaz: once son girdi alinir, kalan 1018 girdi
        yeni basliga tasinir. }
      if cnt = VDB_TRUNK_MAX then
      begin
        PageNo := TrunkEntry(tp, cnt - 1);
        TrunkSetCount(tp, cnt - 1);
        TrunkUpgradeToV2(tp);
        Dec(cnt);
        popped := True;
      end
      else
      begin
        TrunkUpgradeToV2(tp);
        Dec(cnt);
        PageNo := TrunkEntry(tp, cnt);
        popped := True;
      end;
    end;
    if not popped then
    begin
      Dec(cnt);
      PageNo := TrunkEntry(tp, cnt);
    end;
    { Sprint D (5.1): girisi indeksten de dusur; ayni sayfa ikinci kez
      tahsis edilemez. }
    if FreeIndexValid then
    begin
      if not FFreeBits[PageNo] then
      begin
        Release(trunk, False);
        FFreeIndexReady := False;
        raise EVdbPageStore.CreateFmt(
          'freelist tutarsiz: sayfa %d serbest indeksinde yok', [PageNo]);
      end;
      FFreeBits[PageNo] := False;
    end;
    TrunkSetCount(tp, cnt);
    TrunkSeal(tp);
    Release(trunk, True);
    Dec(FFreeCount);
    FMetaDirty := True;
    FStructDirty := True;
    Break;
  end;

  if PageNo = 0 then
  begin
    ExtendFile(PageNo);
    extended := True;
    FMetaDirty := True;
  end;

  { v3.42 / SKILL3 §12.3: AYIRMA ATOMIK OLMALI. Sayfa numarasi FPageCount'a
    eklendikten sonra GetPageInternal yahut ilk kurulum herhangi bir nedenle
    hata verebilir (olculdu: bellek tukenmesi -> EOutOfMemory). Eski kod
    hatayi yukari birakiyor ama sayfayi dosyada HIC baslatilmamis (tamamen
    sifir) birakiyordu; yeniden acilis taramasi bu sayfayi "ne VDbPage ne
    trunk" diye reddediyordu (OM7). Simdi yalnizca BU cagrinin actigi son
    sayfa geri alinir; numara yayinlanmis olmaz, onceki sayfalar etkilenmez.
    Freelist'ten alinan sayfa icin geri alma yok: diskteki imaji zaten
    gecerli bir sayfa/trunk, yani en kotu durumda sayfa sizar (bozulma
    degil). }
  try
    if not GetPageInternal(PageNo, False, P) then
      raise EVdbPageStore.Create(Format('AllocPage: sayfa %d okunamadi', [PageNo]));
    if DiskNewerLiveCells(PageNo, P, diskLive) then
    begin
      FFreeIndexReady := False;
      raise EVdbPageStore.CreateFmt(
        'freelist tutarsiz: sayfa %d diskte daha yeni imajda %d canli hucre ' +
        'tasiyor (bayat indeksle tahsis reddedildi)',
        [PageNo, diskLive]);
    end;
    { F-22 SAVUNMA: serbest listeden alinan bir sayfa BOS olmali. Serbest
      birakilan sayfa tanimi geregi bostur ve yalnizca FreePage bu listeye
      yazar; dolu bir heap sayfasinin listeden gelmesi bir tutarsizliktir.
      Eskiden PageInit onu sessizce sifirlayip satirlari yok ediyordu.
      Artik veri kaybi yerine yuksek sesle dururuz (VERIFY ile teshis). }
    if IsVdbPageImage(P) and (PageTypeOf(P) = VDB_PAGE_HEAP) and
       (PageLiveCount(P) > 0) then
    begin
      raise EVdbPageStore.Create(Format(
        'freelist tutarsiz: sayfa %d serbest listede ama %d canli hucre tasiyor',
        [PageNo, PageLiveCount(P)]));
    end;
    PageInit(P, PageNo, PageType);
  except
    if P <> nil then
      Release(PageNo, False);
    if extended and (FPageCount = PageNo + 1) then
    begin
      FPageCount := PageNo;
      if FFreshPage = PageNo then
        FFreshPage := 0;
      FMetaDirty := True;
      FStructDirty := True;
    end;
    raise;
  end;
  Result := True;
end;

{ ==================================================================== flush }

procedure TVDbPageStore.Flush(DoSync: Boolean; AForceStaleCheck: Boolean = False);
var
  i, written: Integer;
  skipped: Integer;
  locLsn, diskLsn: LongWord;
  t0, ms: QWord;
  staleCheck: Boolean;
begin
  if FStream = nil then Exit;
  t0 := GetTickCount64;
  written := 0;
  skipped := 0;
  { SKILL31 §3: yazar rezervasyonu (FHoldDepth > 0) bizdeyken baska surec
    commit EDEMEZ; rezervasyon alinirken nesil farki varsa onbellek zaten
    tazelenmistir (AcquireWriteHold/TryAcquireWriteHold). Bu nedenle diskte
    bu oturumun cercevesinden daha yeni bir imaj olamaz. StaleOnDisk her
    kirli cerceve icin diskten 4 KB okuyup CRC hesapliyordu (checkpoint'te
    8127 sayfa ~100 ms). Rezervasyon yokken (acilis, tam tazeleme, kapanis)
    koruma aynen calismaya devam eder. }
  { SKILL31 §9 DUZELTME: tam tazeleme (DropCacheForFullRefresh) rezervasyon
    tutarken cagrilir; onbellekteki kirli cerceveler baska oturumun
    checkpoint ile diske indirdigi daha yeni imajlardan ESKI olabilir.
    Bu yuzden tam tazeleme Flush'i StaleOnDisk korumasini zorla acar. }
  staleCheck := (FHoldDepth <= 0) or AForceStaleCheck;
  { v3.31: tazeleme sirasinda yeni sayfa no'su FPageCount'i artirmis olabilir
    ama disk buyutulmemisti (paylasimli kilit). Burada yazma kilidi altinda
    dosya mantiksal boyuna buyutulur; aksi halde WritePageAt EOF'a yazar ve
    TrimToLogical yanlis kirpar. }
  if (not FReadOnly) and (FPageCount > 0) then
    GrowTo(RequiredFileSize(FPageCount));
  for i := 0 to FPoolPages - 1 do
    if (FFrames[i].PageNo <> 0) and FFrames[i].Dirty then
    begin
      PageSeal(@FFrames[i].Data);
      if staleCheck and StaleOnDisk(FFrames[i].PageNo, @FFrames[i].Data) then
      begin
        { SKILL9 (Fix 9bv, TESHIS): bayat diye atilan her kirli cerceveyi
          isimlendir. Olculen ariza: checkpoint sonrasi sema katalogu kaydi
          kayboluyor ve freelist ile sayfa imaji celisiyor (f9bu_9). }
        if not ImageKnownLsn(@FFrames[i].Data, locLsn) then
          locLsn := 0;
        { C-1/C-16: baska surec daha yeni bir imaji yazmis. Eski imaji
          uzerine yazmak o commit'i siler; cerceve diskteki GUNCEL
          surumle tazelenir ve temizlenir (okumalar eski veri
          gostermesin). Tazeleme basarisizsa cerceve kirli kalsin. }
        try
          ReadPageAt(FFrames[i].PageNo, @FFrames[i].Data);
          FFrames[i].Dirty := False;
          Inc(FStaleSkips);
          Inc(VdbStatStaleDiskSkips);
          Inc(skipped);
          if LockLogOn then
          begin
            if not ImageKnownLsn(@FFrames[i].Data, diskLsn) then
              diskLsn := 0;
            NoteEv(Format('fl:bayat p=%d yer=%u disk=%u',
              [Int64(FFrames[i].PageNo), Int64(locLsn), Int64(diskLsn)]));
          end;
        except
          FFrames[i].Dirty := True;
        end;
      end
      else
      begin
        WritePageAt(FFrames[i].PageNo, @FFrames[i].Data);
        FFrames[i].Dirty := False;
        Inc(written);
      end;
    end;
  if FMetaDirty then
    SaveMeta;
  if (skipped > 0) and LockLogOn then
    NoteEv(Format('fl:bitti yaz=%d bayat=%d', [Int64(written), Int64(skipped)]));
  if DoSync then
    VDbFlushStream(FStream);
  { SKILL2 §20.2 (G2): yalniz is yapan flush'i say; bos cagrilar
    (tum cerceveler temiz) sayaci sisirmesin. }
  if written > 0 then
  begin
    Inc(FPageFlushes);
    Inc(FPageFlushPages, written);
    ms := GetTickCount64 - t0;
    FPageFlushLastMs := Integer(ms);
    Inc(FPageFlushTotalMs, Int64(ms));
  end;
end;

procedure TVDbPageStore.DropCache;
var
  i: Integer;
begin
  { C-1/C-3: kirli cerceveler ATILMAZ. Icinde ya islenmemis yerel is
    vardir ya da WAL'den kurulmus, dosyaya HENUZ inmemis bir commit
    imaji. Eski davranis (hepsini dusur) bu imajlari sessizce silerdi:
    onbellek tahliyesi + WAL budama = kalici kayip. Yalniz temiz
    cerceveler dusurulur; kirli olanlar yuvasinda ve hash'te kalir,
    sonraki Flush dosyaya yazar. FTxnDirty listesi de korunur
    (TxnPages dogrulamasi dusen yuvalari zaten eler). }
  for i := 0 to High(FFrames) do
    if (FFrames[i].PageNo <> 0) and FFrames[i].Dirty then
      FFrames[i].Ref := False
    else
    begin
      if (FFrames[i].PageNo <> 0) and (FHashKey <> nil) then
        HashDel(FFrames[i].PageNo);
      FFrames[i].PageNo := 0;
      FFrames[i].Pins := 0;
      FFrames[i].Dirty := False;
      FFrames[i].Ref := False;
      FFrames[i].TxnMark := 0;
      FFrames[i].TxnListMark := 0;
    end;
  FClock := 0;
  { P3: tum cerceveler bosaltildi; kirli liste damgalari da gecersiz. }
  FTxnDirtyCount := 0;
end;

procedure TVDbPageStore.DropCacheForFullRefresh;
var
  i: Integer;
begin
  { SKILL9 (Fix 2): TAM yenileme icin onbellek dusurme (bkz. tanim).
    ONCE hicbir sey degistirmeden guvenlik onkosullari dogrulanir. }
  for i := 0 to High(FFrames) do
    if (FFrames[i].PageNo <> 0) and (FFrames[i].Pins > 0) then
      raise EVdbPageStore.CreateFmt(
        'tam tazeleme: sayfa %d hala pinli (onbellek dusurulemez)',
        [FFrames[i].PageNo]);
  { SKILL9 (Fix 9a): "etkin islem" onkosulu BURADAN KALDIRILDI.
    Olculen ariza: cok yazarli soak'ta tam tazeleme, ACIK SQL ISLEMI
    OLMadigi halde (motorun FInTxn = False) "etkin islemin sayfasi N kirli"
    ile reddediliyordu (ayni sayfa 581/824/938 icin tekrar tekrar; 60 s'de
    6 gercek hata). Neden: depo katmaninda "acik islem" olcutu TxnMark =
    FTxnId'dir ve bu, son EndTxn'den BU YANA kirletilmis her cerceveyi
    kapsar; cerceveler commit disi ic yollarda (pending kurulumu, tazeleme,
    trunk guncellemesi) da kirletilip isaretlenir, yani bu olcut gercek bir
    SQL islemini gostermez.
    Dogru ve YETKILI onkosul MOTORDA vardir: StoreRefreshed, tam yola
    girmeden once `if FInTxn then raise` ile acik islemi reddeder (bkz.
    VDbPageEngine.StoreRefreshed). Bu kosul saglandiginda depodaki kirli
    cerceveler ya (a) WAL'de fsync'li commit imajlaridir ya da (b) ic
    metaveridir; ikisi de yetkili gorunumden (disk + WAL + pending) daha
    yeni degildir. Bu yuzden cercevelerin dusurulmesi guvenlidir.
    Pinli cerceve onkosulu KORUNUR: pinli cerceve hala okunuyordur. }

  { SKILL9 (Fix 9h) - TAM TAZELEMENIN YERI VE TABANI DEGISTI.
    (1) Taban: artik WAL govdesi BASTAN uygulanir (MinLSN = 0), yani
    "disk + tum WAL govdesi" eksiksiz bir kaynaktir; onceden MinLSN =
    HeaderLsn idi ve HeaderLsn altinda kalan, diske inmemis yabanci
    cerceveler sessizce atlaniyordu (olculen: 60 s'de 568-6649 satir,
    HATA = 0, VERIFY temiz).
    (2) Yer: tazeleme artik islem BASINDA yapilir (CommitBatch icinde
    degil); yani bu oturumun yeni yazma kumesi sayfalara HENUZ dokunmamis
    olur. Commit aninda tazelemek, bayat imaji diske yazip daha dusuk
    LSN'li gercek imajin onune gecirebiliyordu. }

  { SKILL9 (Fix 9j DENENDI ve GERI ALINDI) - `Flush(False)` KALDIRILMASI
    denendi; OLCULEN SONUC: "EVdbHeap: sayfa N taninmiyor (acilis
    taramasi)" selleri ve kayip (8/8 kosu FAIL). Gerekce: WAL bir
    checkpoint'te budanmis olabilir; o durumda yalniz bellekte kalan
    (henuz diske inmeyen) sayfa imaji HICBIR kaynakta kalmaz. Bu yuzden
    dusurmeden ONCE diske yazma ZORUNLUDUR.
    Bu noktada tazeleme islem BASINDADIR: kirli cerceveler yalnizca ONCEDEN
    COMMIT EDILMIS imajlardir; yazma StaleOnDisk korumasiyla yapilir (diskte
    daha yeni imaj varsa bu oturumun imaji yazilmaz). }
  if not FReadOnly then
    Flush(False, True);

  for i := 0 to High(FFrames) do
  begin
    if FFrames[i].PageNo = 0 then Continue;
    { KIRLI cerceveler de dusurulur. Deney: bayat kirli bir sayfa, tam
      tazelemeden sonra commit tarafindan YENI LSN ile damgalaninca
      StaleOnDisk korumasi devre disi kaliyor ve baska oturumun onayli
      silmesini eziyordu (dirty_refresh). Tam tazelemede yetkili gorunum
      disk + WAL (HeaderLsn ustu) + pending'tir; kirli cerceve hicbir
      zaman ondan daha yeni degildir. }
    if FHashKey <> nil then
      HashDel(FFrames[i].PageNo);
    FFrames[i].PageNo := 0;
    FFrames[i].Pins := 0;
    FFrames[i].Dirty := False;
    FFrames[i].Ref := False;
    FFrames[i].TxnMark := 0;
    FFrames[i].TxnListMark := 0;
  end;
  FClock := 0;
  { P3: tum cerceveler bosaltildi; kirli liste damgalari da gecersiz. }
  FTxnDirtyCount := 0;
end;

procedure TVdbPageStore.DiscardView;
var
  i: Integer;
begin
  if FStream = nil then Exit;
  { P1-3: KIRLI dahil tum cerceveler atilir. Bu yol yalnizca durabilite
    hatasindan sonra, WAL son durabil noktaya kirpilmisken cagrilir; o
    noktadan sonraki her bellek imaji gecersizdir. Panik yok: cagiran
    hemen birazdan WAL kurtarmasiyla durabil gorunumu yeniden kurar. }
  for i := 0 to High(FFrames) do
  begin
    FFrames[i].PageNo := 0;
    FFrames[i].Pins := 0;
    FFrames[i].Dirty := False;
    FFrames[i].Ref := False;
    FFrames[i].TxnMark := 0;
    FFrames[i].TxnListMark := 0;
  end;
  HashReset;
  FClock := 0;
  FTxnDirtyCount := 0;
  FMetaDirty := False;
  FStructDirty := False;
  FFreshPage := 0;
  { Yapisal alanlar (sayfa sayisi/freelist/LSN) diskteki durabil meta
    sayfadan gelir. SKILL29: FLSN once sifirlanir; LoadMeta monoton kurali
    diskLsn < FLSN oldugunda disk degerlerini (ve LSN'i) benimsemez. Basarisiz
    commit'in LSN'i (or. 203) burada birakilirsa WAL kurtarmasinda tahliye
    edilen imajlara/pending kopyalarina 203 damgasi vurulur, disk sayfalari
    203 olurken meta 202'de kalir ve yeniden acilista EVdbPageStale olusur
    (olculen: WSL S29-4). Durable tabana donus icin LSN de diskten alinir. }
  FLSN := 0;
  LoadMeta;
  FMetaDirty := False;
  FStructDirty := False;
end;

function TVDbPageStore.DirtyPages: TVdbPageNoArray;
var
  i, n: Integer;
begin
  SetLength(Result, 0);
  n := 0;
  for i := 0 to FPoolPages - 1 do
    if (FFrames[i].PageNo <> 0) and FFrames[i].Dirty and
       (FFrames[i].PageNo <> VDB_HDR_PAGE) then
    begin
      SetLength(Result, n + 1);
      Result[n] := FFrames[i].PageNo;
      Inc(n);
    end;
end;

function TVDbPageStore.TxnPages: TVdbPageNoArray;
var
  i, idx, n, cap: Integer;
begin
  SetLength(Result, 0);
  n := 0;
  cap := 0;
  { P-54: tam havuz taramasi (O(512)) yerine kirli cerceve listesi (O(kirli)).
    Liste eski/tekrarli girdiler icerebilir; asagidaki dogrulama suzer. }
  for i := 0 to FTxnDirtyCount - 1 do
  begin
    idx := FTxnDirty[i];
    if (idx >= 0) and (idx < FPoolPages) and
       (FFrames[idx].PageNo <> 0) and FFrames[idx].Dirty and
       (FFrames[idx].TxnMark = FTxnId) and
       (FFrames[idx].PageNo <> VDB_HDR_PAGE) then
    begin
      if n >= cap then
      begin
        if cap = 0 then cap := 8 else cap := cap * 2;
        SetLength(Result, cap);
        SetLength(FTxnPagePtrs, cap);
      end;
      Result[n] := FFrames[idx].PageNo;
      FTxnPagePtrs[n] := @FFrames[idx].Data;
      Inc(n);
    end;
  end;
  SetLength(Result, n);
  SetLength(FTxnPagePtrs, n);
end;

function TVDbPageStore.TxnPagePtr(AIndex: Integer): PVdbPage;
begin
  if (AIndex < 0) or (AIndex >= Length(FTxnPagePtrs)) then
    raise EVdbPageStore.Create(Format('TxnPagePtr: gecersiz indeks %d', [AIndex]));
  Result := FTxnPagePtrs[AIndex];
end;

function TVDbPageStore.TxnMarkOf(PageNo: LongWord): LongWord;
var
  idx: Integer;
begin
  idx := FindFrame(PageNo);
  if idx < 0 then Exit(0);
  Result := FFrames[idx].TxnMark;
end;

procedure TVDbPageStore.EndTxn;
begin
  Inc(FTxnId);
  if FTxnId = 0 then FTxnId := 1;
  { P-54: kirli cerceve listesi bu islem icin bitti. }
  FTxnDirtyCount := 0;
end;

procedure TVDbPageStore.SetLSN(Value: LongWord);
begin
  FLSN := Value;
  FMetaDirty := True;
end;

procedure TVDbPageStore.SetViewLsn(Value: LongWord);
begin
  FViewLsn := Value;
end;

procedure TVDbPageStore.BuildMetaImage(out Buf: TVdbPageBuf);
var
  crc: LongWord;
  q: PLongWord;
  magic, ver: LongWord;
  ps: Word;
  encFlags: LongWord;
begin
  FillChar(Buf, SizeOf(Buf), 0);
  magic := VDB_FILE_MAGIC;
  ver := VDB_FILE_VER;
  ps := VDB_PAGE_SIZE;
  Move(magic, Buf[0], SizeOf(magic));
  Move(ver, Buf[4], SizeOf(ver));
  Move(ps, Buf[8], SizeOf(ps));
  Move(FPageCount, Buf[12], SizeOf(FPageCount));
  Move(FFreeTrunk, Buf[16], SizeOf(FFreeTrunk));
  Move(FFreeCount, Buf[20], SizeOf(FFreeCount));
  Move(FLSN, Buf[24], SizeOf(FLSN));
  Move(FCreated, Buf[28], SizeOf(FCreated));
  Move(FDbId, Buf[VDB_META_DBID], SizeOf(FDbId));
  if FEncrypted then
  begin
    if Length(FSalt) = VDB_ENC_SALT_LEN then
      Move(FSalt[0], Buf[VDB_META_SALT], VDB_ENC_SALT_LEN);
    Move(FIterations, Buf[VDB_META_ITER], SizeOf(FIterations));
    if Length(FKeyCheck) = VDB_ENC_CHECK_LEN then
      Move(FKeyCheck[0], Buf[VDB_META_KEYCHECK], VDB_ENC_CHECK_LEN);
    encFlags := VDB_META_FLAG_ENC;
    Move(encFlags, Buf[VDB_META_FLAGS], SizeOf(encFlags));
  end;
  crc := VDbCrc32Of(Buf, VDB_PAGE_BODY_END);
  q := PLongWord(@Buf[VDB_PAGE_BODY_END]);
  q^ := crc;
end;

procedure TVDbPageStore.ClearStructDirty;
begin
  FStructDirty := False;
end;

procedure TVDbPageStore.CopyCommittedTo(const DestPath: string);
var
  tmp, dir: string;
  fs: TFileStream;
  meta: TVdbPageBuf;
  pno: LongWord;
  P: PVdbPage;
  plain, env: TBytes;
begin
  if FStream = nil then
    raise EVdbPageStore.Create('depolama acik degil (CopyCommittedTo)');
  if DestPath = '' then
    raise EVdbPageStore.Create('CopyCommittedTo: hedef yol bos');
  { R-50: kopya boyunca capraz-surec paylasimli okuma kilidi tutulur.
    Eskiden kopya kilitsiz okuyordu: baska bir surec tam kilit alip
    commit/checkpoint yaptiginda sayfalar karisik okunabiliyor, hedefte
    meta LSN'i ile sayfa LSN'leri celisen yarim commit olusabiliyordu
    (sayfa CRC'leri tek tek dogru oldugu icin VERIFY yakalamayabilir).
    Paylasimli kilit yazarlarin tam kilidini bekletir; okuma-okuma
    es zamanliligi korunur. Yazma islemi icinde cagrilirsa AcquireRead
    sayaci artirir, ek isletim sistemi kilidi almaz. }
  AcquireRead;
  try
    dir := ExtractFileDir(DestPath);
    if dir <> '' then ForceDirectories(dir);
    { v3.18: gecici ad SÜREÇ benzersiz olmali. Iki surec ayni hedefe kopyalarsa
      (olculdu: degisim gunlugu taban imaji) ayni .tmp dosyasina yazip
      "dosya kullanimda" hatasi veriyorlardi. }
    tmp := DestPath + '.' + VDbProcessToken + '.tmp';
    if FileExists(tmp) then SysUtils.DeleteFile(tmp);
    BuildMetaImage(meta);
    fs := TFileStream.Create(tmp, fmCreate or fmShareDenyNone);
    try
      fs.WriteBuffer(meta, SizeOf(meta));
      for pno := 1 to FPageCount - 1 do
      begin
        if not GetRawPage(pno, P) then
          raise EVdbPageStore.Create(Format(
            'kopya: sayfa %d okunamadi', [pno]));
        try
          if FEncrypted then
          begin
            SetLength(plain, VDB_PAGE_SIZE);
            Move(P^, plain[0], VDB_PAGE_SIZE);
            if not VDbPageSeal(FKey, FSalt, pno, plain, env) then
              raise EVdbPageStore.Create(Format(
                'kopya: sayfa %d sifrelenemedi', [pno]));
            fs.WriteBuffer(env[0], VDB_ENC_ENVELOPE);
          end
          else
            fs.WriteBuffer(P^, VDB_PAGE_SIZE);
        finally
          Release(pno, False);
        end;
        if Assigned(FOnCopyProbe) then FOnCopyProbe(pno);
      end;
      VDbFlushStream(fs);
    finally
      fs.Free;
    end;
    try
      if FileExists(DestPath) then
        if not SysUtils.DeleteFile(DestPath) then
          raise EVdbPageStore.Create('kopya: eski hedef silinemedi: ' + DestPath);
      if not RenameFile(tmp, DestPath) then
        raise EVdbPageStore.Create('kopya: hedefe tasinamadi: ' + DestPath);
      if dir <> '' then
        VDbFlushDir(dir);
    except
      if FileExists(tmp) then SysUtils.DeleteFile(tmp);
      raise;
    end;
  finally
    ReleaseRead;
  end;
end;

{ P-181: yedek/imaj dosyasinin meta sayfasini depo acmadan okur. }
type
  TVdbImageMeta = record
    Ver, PageSize, PageCount, Lsn, Flags: LongWord;
    DbId: QWord;
    Enc: Boolean;
    Salt, KeyCheck: TBytes;
    Meta: TVdbPageBuf;
  end;

function VDbReadImageMeta(const Path: string; out M: TVdbImageMeta;
  out Err: string): Boolean;
var
  fs: TFileStream;
  magic, crcStored: LongWord;
begin
  Result := False;
  Err := '';
  M.Salt := nil;
  M.KeyCheck := nil;
  if not FileExists(Path) then
  begin
    Err := 'dosya yok: ' + Path;
    Exit;
  end;
  fs := TFileStream.Create(Path, fmOpenRead or fmShareDenyNone);
  try
    if fs.Size < VDB_PAGE_SIZE then
    begin
      Err := 'dosya bir sayfadan kisa';
      Exit;
    end;
    fs.ReadBuffer(M.Meta, VDB_PAGE_SIZE);
  finally
    fs.Free;
  end;
  Move(M.Meta[0], magic, SizeOf(magic));
  Move(M.Meta[4], M.Ver, SizeOf(M.Ver));
  if (magic <> VDB_FILE_MAGIC) or
     ((M.Ver <> VDB_FILE_VER) and (M.Ver <> VDB_FILE_VER_V3) and
      (M.Ver <> VDB_FILE_VER_V4)) then
  begin
    Err := 'v3 sayfa motoru imaji degil (magic/ver)';
    Exit;
  end;
  Move(M.Meta[8], M.PageSize, SizeOf(M.PageSize));
  Move(M.Meta[12], M.PageCount, SizeOf(M.PageCount));
  Move(M.Meta[24], M.Lsn, SizeOf(M.Lsn));
  Move(M.Meta[VDB_META_FLAGS], M.Flags, SizeOf(M.Flags));
  Move(M.Meta[VDB_META_DBID], M.DbId, SizeOf(M.DbId));
  M.Enc := (M.Flags and VDB_META_FLAG_ENC) <> 0;
  if M.Enc then
  begin
    SetLength(M.Salt, VDB_ENC_SALT_LEN);
    Move(M.Meta[VDB_META_SALT], M.Salt[0], VDB_ENC_SALT_LEN);
    SetLength(M.KeyCheck, VDB_ENC_CHECK_LEN);
    Move(M.Meta[VDB_META_KEYCHECK], M.KeyCheck[0], VDB_ENC_CHECK_LEN);
  end;
  Move(M.Meta[VDB_PAGE_BODY_END], crcStored, SizeOf(crcStored));
  if VDbCrc32Of(M.Meta, VDB_PAGE_BODY_END) <> crcStored then
  begin
    Err := 'meta sayfasi CRC tutmadi';
    Exit;
  end;
  if M.PageSize <> VDB_PAGE_SIZE then
  begin
    Err := Format('sayfa boyu %d (beklenen %d)', [M.PageSize, VDB_PAGE_SIZE]);
    Exit;
  end;
  if M.PageCount = 0 then
  begin
    Err := 'sayfa sayisi 0';
    Exit;
  end;
  Result := True;
end;

function VDbBytesEqual(const A, B: TBytes): Boolean;
var
  i: Integer;
begin
  Result := Length(A) = Length(B);
  if not Result then Exit;
  for i := 0 to High(A) do
    if A[i] <> B[i] then Exit(False);
end;

procedure TVdbPageStore.CopyCommittedIncrementalTo(const BasePath,
  DestPath: string; out PagesCopied, PagesTotal: LongWord);
var
  tmp, dir, err: string;
  fs: TFileStream;
  meta: TVdbPageBuf;
  bm: TVdbImageMeta;
  pno: LongWord;
  P: PVdbPage;
  plain, env: TBytes;
  wantSize: Int64;
  baseStream: TFileStream;
  buf: array[0..65535] of Byte;
  left: Int64;
  n: Integer;
begin
  PagesCopied := 0;
  PagesTotal := 0;
  if FStream = nil then
    raise EVdbPageStore.Create('depolama acik degil (CopyCommittedIncrementalTo)');
  if DestPath = '' then
    raise EVdbPageStore.Create('artimli kopya: hedef yol bos');
  if BasePath = '' then
    raise EVdbPageStore.Create('artimli kopya: taban yedek yolu bos');
  if SameFileName(ExpandFileName(BasePath), ExpandFileName(DestPath)) then
    raise EVdbPageStore.Create('artimli kopya: taban ile hedef ayni dosya');
  if not VDbReadImageMeta(BasePath, bm, err) then
    raise EVdbPageStore.Create('artimli kopya: taban okunamadi: ' + err);
  if bm.DbId <> FDbId then
    raise EVdbPageStore.Create(Format(
      'artimli kopya: taban baska veritabanina ait (DbId $%.16x <> $%.16x)',
      [bm.DbId, FDbId]));
  if bm.Enc <> FEncrypted then
    raise EVdbPageStore.Create(
      'artimli kopya: taban ile guncel dosyanin sifreleme bicimi farkli');
  if FEncrypted then
  begin
    if not VDbBytesEqual(bm.Salt, FSalt) or
       not VDbBytesEqual(bm.KeyCheck, FKeyCheck) then
      raise EVdbPageStore.Create(
        'artimli kopya: taban farkli anahtarla sifrelenmis');
  end;

  { R-50: kopya boyunca capraz-surec paylasimli okuma kilidi (bkz.
    CopyCommittedTo). Artimli kopyada taban imaj okumasi da bu kilidin
    altinda yapilir; canli sayfalar ile meta LSN'i ayni anlik goruntuden
    gelir. }
  AcquireRead;
  try
    dir := ExtractFileDir(DestPath);
    if dir <> '' then ForceDirectories(dir);
    tmp := DestPath + '.' + VDbProcessToken + '.tmp';
    if FileExists(tmp) then SysUtils.DeleteFile(tmp);
    BuildMetaImage(meta);
    { P-184: sifreli dosyalarda sayfa adimi VDB_ENC_ENVELOPE'dir (OffsetOf);
      eskiden boyut ve konum hep VDB_PAGE_SIZE varsayiyordu -> sifreli
      artimli yedek tamamen bozuk imaj uretiyordu. }
    wantSize := RequiredFileSize(FPageCount);
    try
      { Taban imajini bayt bayt tasi; sonra degisen sayfalari uzerine yaz. }
      baseStream := TFileStream.Create(BasePath, fmOpenRead or fmShareDenyNone);
      try
        fs := TFileStream.Create(tmp, fmCreate or fmShareDenyNone);
        try
          left := baseStream.Size;
          while left > 0 do
          begin
            n := SizeOf(buf);
            if Int64(n) > left then n := Integer(left);
            baseStream.ReadBuffer(buf, n);
            fs.WriteBuffer(buf, n);
            Dec(left, n);
          end;
          if fs.Size <> wantSize then
            fs.Size := wantSize;
          fs.Position := 0;
          fs.WriteBuffer(meta, SizeOf(meta));
          for pno := 1 to FPageCount - 1 do
          begin
            if not GetRawPage(pno, P) then
              raise EVdbPageStore.Create(Format(
                'artimli kopya: sayfa %d okunamadi', [pno]));
            try
              { R-47: freelist trunk sayfalari VDbPage basligi tasimaz; 20. bayt
                LSN degil, ilk girdi (serbest sayfa numarasi) / ikinci girdidir.
                LSN karsilastirmasi burada anlamsizdir ve cogu kez 0'dir; eski
                kod degismis trunk imajini kopyalamiyor, hedefte tabanin eski
                heap imaji kaliyordu. Trunk sayfalarini kosulsuz kopyala. }
              if IsTrunkImage(P) or (PageHdr(P)^.LSN > bm.Lsn) then
              begin
                fs.Position := OffsetOf(pno);
                if FEncrypted then
                begin
                  SetLength(plain, VDB_PAGE_SIZE);
                  Move(P^, plain[0], VDB_PAGE_SIZE);
                  if not VDbPageSeal(FKey, FSalt, pno, plain, env) then
                    raise EVdbPageStore.Create(Format(
                      'artimli kopya: sayfa %d sifrelenemedi', [pno]));
                  fs.WriteBuffer(env[0], VDB_ENC_ENVELOPE);
                end
                else
                  fs.WriteBuffer(P^, VDB_PAGE_SIZE);
                Inc(PagesCopied);
              end;
            finally
              Release(pno, False);
            end;
            if Assigned(FOnCopyProbe) then FOnCopyProbe(pno);
          end;
          VDbFlushStream(fs);
        finally
          fs.Free;
        end;
      finally
        baseStream.Free;
      end;
      if FileExists(DestPath) then
        if not SysUtils.DeleteFile(DestPath) then
          raise EVdbPageStore.Create('artimli kopya: eski hedef silinemedi: ' + DestPath);
      if not RenameFile(tmp, DestPath) then
        raise EVdbPageStore.Create('artimli kopya: hedefe tasinamadi: ' + DestPath);
      if dir <> '' then VDbFlushDir(dir);
    except
      if FileExists(tmp) then SysUtils.DeleteFile(tmp);
      raise;
    end;
    PagesTotal := FPageCount;
  finally
    ReleaseRead;
  end;
end;

function TVdbPageStore.VerifyBackupImage(const Path: string;
  out Report: string): Boolean;
var
  fs: TFileStream;
  bm: TVdbImageMeta;
  err: string;
  pno: LongWord;
  buf, plain: TVdbPageBuf;
  env, plainBytes: TBytes;
  fileSize: Int64;
  expSize: Int64;
  magic32, crc, selfNo, cnt: LongWord;
  q: PLongWord;
begin
  Result := False;
  if not VDbReadImageMeta(Path, bm, err) then
  begin
    Report := 'yedek bozuk: ' + err;
    Exit;
  end;
  fs := TFileStream.Create(Path, fmOpenRead or fmShareDenyNone);
  try
    fileSize := fs.Size;
    { P-184: sifreli imajda sayfa adimi VDB_ENC_ENVELOPE (bkz. OffsetOf);
      boyut kontrolu ve okuma konumlari bicime gore hesaplanmali. }
    if bm.Enc then
      expSize := VDB_PAGE_SIZE + Int64(bm.PageCount - 1) * VDB_ENC_ENVELOPE
    else
      expSize := Int64(bm.PageCount) * VDB_PAGE_SIZE;
    if fileSize <> expSize then
    begin
      Report := Format('yedek bozuk: dosya boyu %d, beklenen %d (%d sayfa)',
        [fileSize, expSize, bm.PageCount]);
      Exit;
    end;
    if bm.Enc then
    begin
      if not FEncrypted then
      begin
        Report := 'sifreli yedek: anahtar saglanmadan dogrulanamaz ' +
          '(veritabani sifresiz acilmis)';
        Exit;
      end;
      if not VDbBytesEqual(bm.KeyCheck, FKeyCheck) then
      begin
        Report := 'sifreli yedek: anahtar dogrulayici tutmadi';
        Exit;
      end;
    end;
    SetLength(env, VDB_ENC_ENVELOPE);
    SetLength(plainBytes, VDB_PAGE_SIZE);
    for pno := 1 to bm.PageCount - 1 do
    begin
      if bm.Enc then
        fs.Position := VDB_PAGE_SIZE + Int64(pno - 1) * VDB_ENC_ENVELOPE
      else
        fs.Position := Int64(pno) * VDB_PAGE_SIZE;
      if bm.Enc then
      begin
        fs.ReadBuffer(env[0], VDB_ENC_ENVELOPE);
        if not VDbPageOpen(FKey, FSalt, pno, env, plainBytes) then
        begin
          Report := Format('yedek bozuk: sayfa %d cozulemedi (bozuk zarf/CRC)', [pno]);
          Exit;
        end;
        Move(plainBytes[0], buf[0], VDB_PAGE_SIZE);
      end
      else
        fs.ReadBuffer(buf[0], VDB_PAGE_SIZE);
      if PageHdr(PVdbPage(@buf))^.Magic = VDB_PAGE_MAGIC then
      begin
        if not PageVerify(PVdbPage(@buf), err) then
        begin
          Report := Format('yedek bozuk: sayfa %d: %s', [pno, err]);
          Exit;
        end;
        if PageHdr(PVdbPage(@buf))^.PageNo <> pno then
        begin
          Report := Format('yedek bozuk: sayfa %d basligi sayfa no %d diyor',
            [pno, PageHdr(PVdbPage(@buf))^.PageNo]);
          Exit;
        end;
      end
      else
      begin
        { Serbest liste (freelist) trunk sayfalari VDbPage basligi TASIMAZ;
          kendi bicimiyle (sihirli sayi + CRC + sayac + kendi numarasi)
          dogrulanir. Aksi halde serbest sayfa iceren SAGLAM bir yedek
          "yedek bozuk" diye reddediliyordu (SKILL17). }
        Move(buf[0], magic32, SizeOf(magic32));
        if (magic32 <> VDB_TRUNK_MAGIC) and
           (magic32 <> VDB_TRUNK_MAGIC_V2) then
        begin
          PageVerify(PVdbPage(@buf), err);
          Report := Format('yedek bozuk: sayfa %d: %s', [pno, err]);
          Exit;
        end;
        q := PLongWord(@buf[VDB_PAGE_BODY_END]);
        crc := q^;
        if VDbCrc32Of(buf[0], VDB_PAGE_BODY_END) <> crc then
        begin
          Report := Format('yedek bozuk: sayfa %d: freelist trunk CRC tutmadi',
            [pno]);
          Exit;
        end;
        Move(buf[8], cnt, SizeOf(cnt));
        if magic32 = VDB_TRUNK_MAGIC then
        begin
          if cnt > LongWord(VDB_TRUNK_MAX) then
          begin
            Report := Format('yedek bozuk: sayfa %d: freelist trunk sayaci gecersiz: %d',
              [pno, cnt]);
            Exit;
          end;
        end
        else if cnt > LongWord(VDB_TRUNK_MAX_V2) then
        begin
          Report := Format('yedek bozuk: sayfa %d: freelist trunk sayaci gecersiz: %d',
            [pno, cnt]);
          Exit;
        end;
        Move(buf[12], selfNo, SizeOf(selfNo));
        if selfNo <> pno then
        begin
          Report := Format('yedek bozuk: sayfa %d basligi sayfa no %d diyor',
            [pno, selfNo]);
          Exit;
        end;
      end;
    end;
    Report := Format('yedek saglam: %d sayfa, DbId=$%.16x, LSN=%d',
      [bm.PageCount, bm.DbId, bm.Lsn]);
    Result := True;
  finally
    fs.Free;
  end;
end;

procedure TVdbPageStore.CopyBaseImageTo(const DestPath: string);
var
  tmp, dir: string;
  fs: TFileStream;
  buf: array[0..65535] of Byte;
  left: Int64;
  n: Integer;
begin
  if FStream = nil then
    raise EVdbPageStore.Create('depolama acik degil (CopyBaseImageTo)');
  if DestPath = '' then
    raise EVdbPageStore.Create('CopyBaseImageTo: hedef yol bos');
  { R-50: taban imaj kopyasi da capraz-surec paylasimli okuma kilidi
    altinda yapilir; aksi halde baska surecin commit/checkpoint'i sirasinda
    yarim yazilmis sayfa okunabilir. }
  AcquireRead;
  try
    dir := ExtractFileDir(DestPath);
    if dir <> '' then ForceDirectories(dir);
    { v3.18: gecici ad SÜREÇ benzersiz olmali (bkz. CopyCommittedTo). }
    tmp := DestPath + '.' + VDbProcessToken + '.tmp';
    if FileExists(tmp) then SysUtils.DeleteFile(tmp);
    fs := TFileStream.Create(tmp, fmCreate or fmShareDenyNone);
    try
      FStream.Position := 0;
      left := FPhysSize;
      while left > 0 do
      begin
        n := SizeOf(buf);
        if left < n then n := left;
        FStream.ReadBuffer(buf, n);
        fs.WriteBuffer(buf, n);
        Dec(left, n);
      end;
      VDbFlushStream(fs);
    finally
      fs.Free;
    end;
    try
      if FileExists(DestPath) then
        if not SysUtils.DeleteFile(DestPath) then
          raise EVdbPageStore.Create('taban kopyasi: eski hedef silinemedi: ' + DestPath);
      if not RenameFile(tmp, DestPath) then
        raise EVdbPageStore.Create('taban kopyasi: hedefe tasinamadi: ' + DestPath);
      if dir <> '' then
        VDbFlushDir(dir);
    except
      if FileExists(tmp) then SysUtils.DeleteFile(tmp);
      raise;
    end;
  finally
    ReleaseRead;
  end;
end;

procedure TVDbPageStore.InstallPage(PageNo: LongWord; P: PVdbPage;
  AViewOnly: Boolean);
var
  idx: Integer;
  buf: TVDbPageBuf;
  isNew: Boolean;
  inLsn, curLsn: LongWord;
begin
  if FStream = nil then
    raise EVdbPageStore.Create('depolama acik degil (InstallPage)');
  idx := FindFrame(PageNo);
  if idx >= 0 then
  begin
    { Sayfa onbellekte: imaji tazele ve kirli isaretle; Flush yazacak.
      Boylece tahliye tetiklenmez ve pending listesi commit sirasinda
      degismez. }
    if FFrames[idx].Pins > 0 then
      raise EVdbPageStore.Create(Format(
        'InstallPage: sayfa %d pinli (kurtarma sirasinda beklenmiyordu)', [PageNo]));
    { C-16: bu islemde kirletilmis cerceve hicbir LSN kosuluyla ezilmez:
      islenmemis yerel is her zaman korunur. Kirli ama islemsiz cerceve
      yalniz daha yeni gecerli imajla degistirilebilir; temiz cerceve icin
      de ayni monoton LSN kurali gecerlidir (Fix 9n, asagida).

      v3.32 DUZELTME (olculen veri kaybi): kosul eskiden `TxnMark <> 0`
      idi, yani BITMIS islemlerin isareti de koruma sayiliyordu.
      EndTxn yalniz FTxnId'yi artirir; cerceve uzerindeki eski isaret
      temizlenmez. Sonuc: bir kez yazilmis sayfa, ayni surecteki IKINCI
      oturumun commit'lerini tazelemede HICBIR ZAMAN kabul etmiyordu ve
      kendi bayat imajini WAL'e yazip diger oturumun onayli satirlarini
      sessizce siliyordu (probe2: A'nin 5 commit'i, B'nin 6 commit'i
      kayboldu; istisna da yok). Dogru kosul AKTIF islem kimligidir:
      yalniz su anki islem kirlettiyse korunur, gecmis islemlerin
      imajlari WAL'de durabildir ve tazelenebilir. }
    if FFrames[idx].Dirty and (FFrames[idx].TxnMark = FTxnId) then
    begin
      Inc(FDiscardLocalTxn);
      Inc(VdbStatDiscardLocalTxn);
      Exit;
    end;
    { SKILL9 (Fix 9n) DUZELTME - OLCULEN SESSIZ KAYIP (36 satir, sayfa
      duzeyinde): ayni kural TEMIZ cerceve icin de gecerlidir. Temiz
      cerceve "her imajla degistirilebilir" varsayimi yanlisti: cerceve
      diskten (baska oturumun checkpoint'i) DAHA YENI bir imaj tasiyabilir,
      WAL'de ise o sayfanin ESKI cercevesi kalmis olabilir. Eski imaji
      temiz cerceveye kurmak sayfayi geri sarar; cerceve kirli isaretlenip
      Flush'ta diske yazilir ve aradaki commit'lerin satirlari KALICI
      olarak silinir (olculdu: yazici 97934, taze RO 97898; son satir
      yerinde, kayip ORTA aralikta - tek sayfa). Bu yuzden sayfa LSN'i
      MONOTONDUR: gecerli iki imajdan KUCUK LSN'li GELEN imaj her zaman
      atilir (yerlesik imaj korunur).
      Meta sayfa haric (meta LSN'i FLSN'dir; ayri kurallarla benimsenir). }
    if (PageNo <> VDB_HDR_PAGE) and ImageKnownLsn(P, inLsn) and
       ImageKnownLsn(PVdbPage(@FFrames[idx].Data), curLsn) and
       (inLsn <= curLsn) then
    begin
      Inc(FDiscardStaleImage);
      Inc(VdbStatDiscardStaleImage);
      Exit;
    end;
    Move(P^, FFrames[idx].Data, VDB_PAGE_SIZE);
    if AViewOnly then
    begin
      { C-1 (v3.31 boslugu): WAL imaji dosyada olmayabilir (commit
        yalnizca WAL'e yazar). Temiz cerceve de kirli isaretlenir ki
        Flush onu WAL budanmadan dosyaya yazar. }
      if not FReadOnly then
        FFrames[idx].Dirty := True;
      FFrames[idx].TxnMark := 0;
    end
    else
    begin
      FFrames[idx].Dirty := True;
      { P-54: kirli cerceve listesine ekle (yalniz geciste). }
      if FFrames[idx].TxnMark <> FTxnId then
        FFrames[idx].TxnMark := FTxnId;
      if FFrames[idx].TxnListMark <> FTxnId then
      begin
        FFrames[idx].TxnListMark := FTxnId;
        if FTxnDirtyCount >= Length(FTxnDirty) then
          SetLength(FTxnDirty, FTxnDirtyCount * 2 + 8);
        FTxnDirty[FTxnDirtyCount] := idx;
        Inc(FTxnDirtyCount);
      end;
    end;
    { SKILL9 (Fix 1): meta imaji YERLESIK cerceveye kuruldugunda da
      mantiksal alanlar benimsenmeli; aksi halde FFreeTrunk/FFreeCount
      bellek gorunumunde BAYAT kalir ve uyelik indeksi yanlis zinciri
      anlatir. }
    if (PageNo = VDB_HDR_PAGE) and AViewOnly then
    begin
      Move(FFrames[idx].Data[12], FPageCount, 4);
      Move(FFrames[idx].Data[16], FFreeTrunk, 4);
      Move(FFrames[idx].Data[20], FFreeCount, 4);
      Move(FFrames[idx].Data[24], FLSN, 4);
      FreeIndexInvalidate;
    end;
    Exit;
  end;
  isNew := PageNo >= FPageCount;
  if isNew then
  begin
    { SKILL23 §5 32/64 denetimi: `InstallPage` yeni sayfa yolunda `ExtendFile`
      tavanini (`FPageCount >= VDB_MAX_PAGES`) atliyordu. AViewOnly dalinda
      dosya hic buyumedigi icin tavan asimi tek adimda goruluyor ve
      FPageCount LongWord tavanina dayanip tasabiliyordu. Kontrollu red. }
    if PageNo >= VDB_MAX_PAGES then
      raise EVDbException.CreateFmt(ecLimit,
        'sayfa siniri asildi (%d >= %d)',
        [Int64(PageNo), Int64(VDB_MAX_PAGES)]);
    { R-48: sayfa sayisi ANCAK dosya buyudukten sonra yayinlanir (bkz.
      ExtendFile v3.42). Eskiden FPageCount once artiriliyor, sonra GrowTo
      cagriliyordu; GrowTo basarisiz olursa (disk dolu / boyut siniri)
      mantiksal sayfa sayisi artmis kaliyor, sayfa yazilmamis oluyordu ve
      sonraki Flush/SaveMeta bunu diske yaziyordu. Ayrica kirlenen sayfa
      sayisi yuzunden Close/Flush ayni hatayla patliyordu.
      Tazelemede disk buyutmesi yapilmaz (paylasimli kilit altinda yazma
      EWriteError uretir): AViewOnly yolunda GrowTo atlanir, mantiksal sayfa
      sayisi yine artar; fiziksel buyume bir sonraki Flush'te olur. }
    if not AViewOnly then
      GrowTo(RequiredFileSize(PageNo + 1));
    FPageCount := PageNo + 1;
    FMetaDirty := True;
    FStructDirty := True;
  end;
  if PageNo = VDB_HDR_PAGE then
  begin
    if AViewOnly then
    begin
      { Meta imaji yalnizca onbellege kurulur ve mantiksal alanlar
        tazelenir; diske yazilmaz. }
      Move(P^, buf, VDB_PAGE_SIZE);
      Move(buf[12], FPageCount, 4);
      Move(buf[16], FFreeTrunk, 4);
      Move(buf[20], FFreeCount, 4);
      Move(buf[24], FLSN, 4);
      { SKILL9 (Fix 1): WAL'deki meta imaji yeni zinciri gosteriyor. }
      FreeIndexInvalidate;
      Exit;
    end;
    { Meta sayfa her zaman DUZ metindir (sir tutmaz, sifreleme zarfi yok). }
    FStream.Position := 0;
    WriteBytesChecked(0, P^, VDB_PAGE_SIZE);
    LoadMeta;
    Exit;
  end;
  if AViewOnly then
  begin
    { Tazeleme: yalnizca onbellege kur. Imaj WAL'de fsync'li; diskteki surum
      yazarin commit'inde guncellenir.
      v3.31 DIZELTME (pcbench P=4 acilis taramasi catlamasi): YENI sayfa
      (sayfa no >= sayfa sayisi) dosyada YOKTUR — icerik yalniz WAL'dedir.
      TEMIZ isaretlenirse sonraki Checkpoint onu yazmadan WAL'i budar ve
      sayfa sifir kalir (meta sayfa sayisi arttigi icin acilista "taninmiyor"
      ya da "okunamadi" hatasi). Bu yuzden yalnizca YENI sayfalar KIRLI
      isaretlenir; guncelleme durumunda dosyada zaten bir surum vardir ve
      yazan surec kendi imajini yazar.

      SKILL9 (Fix 9e) DUZELTME - OLCULEN VERI KAYBI: "guncelleme durumunda
      dosyada zaten bir surum vardir" varsayimi YANLISTIR. Diskteki surum
      ESKI bir LSN tasiyabilir; yeni imaj yalniz WAL'dedir ve yazan oturum
      onu henuz diske indirmemis olabilir. Bu oturum imaji TEMIZ kurarsa
      metadaki LSN (bu oturumda FWal.HeaderLsn'e esitlenir) "bu LSN'e kadar
      her sey diskte" iddiasini tasir; oysa sayfa diskte degildir. Sonraki
      tam yenileme cerceveyi dusurur, WAL budanir ve commit KALICI olarak
      kaybolur. Olculdu: iki yazar (ana oturum + yazici thread), yazici
      134998 basarili INSERT bildirdi, taze salt-okunur oturum 134140
      gordu (858 kayip), HATA=0 - yani hata degil SESSIZ kayip.
      Bu yuzden TUM gorunum imajlari KIRLI isaretlenir: bu oturum onlari
      meta LSN ilerlemeden ONCE diske yazar (Flush: once sayfalar, sonra
      meta). Yazma salt-okunur oturumda yapilmaz (orada Flush de yoktur). }
    { SKILL9 (Fix 9k) DUZELTME - OLCULEN "yinelenen anahtar" / kayip:
    tam tazeleme onbellegi BOSALTIR; WAL govdesi bastan uygulanirken her
    cerceve `LoadFrame(PageNo, P)` ile KOSULSUZ kuruluyordu. Ama WAL'de bir
    sayfanin DISKTEKINDEN ESKI bir imaji da bulunabilir (baska oturumun
    checkpoint'i sayfayi yazmis, WAL'de o sayfanin eski cercevesi kalmis;
    ya da kendi Flush'imiz yazmis). Kosulsuz kurulum bu ESKI imaji benimser:
    bolunmus bir sayfada anahtar iki sayfada birden gorunur (Open:
    'yinelenen anahtar ... (sayfa N)') ve o satirlar kaybolur. Olculdu:
    8 kosuda 4 FAIL, 186 satir kayip.
    Bu yuzden AViewOnly kurulumu da yerlesik-cerceve daliyla AYNI kurala
    uyar: diskte daha yeni bir imaj varsa (StaleOnDisk) WAL imaji ATILIR.
    StaleOnDisk gecersiz/yarim disk imajinda, yeni sayfada ve meta/trunk
    sayfalarinda False doner; yani yalnizca gercekten daha yeni ve gecerli
    bir disk imaji bu kurulumu engeller. }
    if StaleOnDisk(PageNo, P) then
      Exit;
    LoadFrame(PageNo, P);
    if not FReadOnly then
    begin
      idx := FindFrame(PageNo);
      if idx >= 0 then
      begin
        FFrames[idx].Dirty := True;
        FFrames[idx].TxnMark := 0;
      end;
    end;
    Exit;
  end;
  { Pending imajlar surec ici tampondur ve AddPending'de muhurlenmez;
    dogrudan diske yazmadan once CRC burada tazelenmelidir.
    SKILL31 §3: yazar rezervasyonu bizdeyken (FHoldDepth > 0) baska surec
    commit edemez; diskte bu imajdan daha yeni bir surum olamaz. StaleOnDisk
    her sayfa icin diskten okuyup CRC hesapliyordu (checkpoint'te binlerce
    sayfa). Rezervasyon yokken kontrol aynen surer. }
  PageSeal(P);
  if (FHoldDepth <= 0) and StaleOnDisk(PageNo, P) then
    Exit;
  WritePageAt(PageNo, P);
end;

procedure TVDbPageStore.InstallPageCheckpoint(PageNo: LongWord; P: PVdbPage);
var
  isNew: Boolean;
begin
  if FStream = nil then
    raise EVdbPageStore.Create('depolama acik degil (InstallPageCheckpoint)');
  if FReadOnly then
  begin
    InstallPage(PageNo, P, True);
    Exit;
  end;
  if FindFrame(PageNo) >= 0 then
  begin
    InstallPage(PageNo, P, True);
    Exit;
  end;
  if PageNo = VDB_HDR_PAGE then
  begin
    { Meta dogrudan yazilmaz: Flush once veri sayfalarini yazip sonra
      SaveMeta cagirir. Aksi halde meta LSN'i veri sayfalarindan once
      ilerler ve arada cokme WAL kurtarmasinda cerceveleri atlatabilir. }
    InstallPage(PageNo, P, True);
    Exit;
  end;
  isNew := PageNo >= FPageCount;
  if isNew then
  begin
    if PageNo >= VDB_MAX_PAGES then
      raise EVDbException.CreateFmt(ecLimit,
        'sayfa siniri asildi (%d >= %d)',
        [Int64(PageNo), Int64(VDB_MAX_PAGES)]);
    GrowTo(RequiredFileSize(PageNo + 1));
    FPageCount := PageNo + 1;
    FMetaDirty := True;
    FStructDirty := True;
  end;
  PageSeal(P);
  { SKILL31 §3: ayni gerekce — checkpoint yazar rezervasyonunu tutarken
    StaleOnDisk gereksiz disk okumasi + CRC'tir. Rezervasyon yoksa korunur. }
  if (FHoldDepth <= 0) and StaleOnDisk(PageNo, P) then
    Exit;
  WritePageAt(PageNo, P);
end;

function TVDbPageStore.IsResident(PageNo: LongWord): Boolean;
begin
  Result := FindFrame(PageNo) >= 0;
end;

function TVDbPageStore.IsTrunkPage(P: PVdbPage): Boolean;
var
  e: string;
begin
  Result := TrunkCheck(P, e);
end;

function TVDbPageStore.Stats: TVDbStoreStats;
var
  i, used, dirty: Integer;
begin
  used := 0;
  dirty := 0;
  for i := 0 to FPoolPages - 1 do
    if FFrames[i].PageNo <> 0 then
    begin
      Inc(used);
      if FFrames[i].Dirty then Inc(dirty);
    end;
  Result.PageCount := FPageCount;
  Result.FreeCount := FFreeCount;
  if FPageCount >= 1 + FFreeCount then
    Result.UsedCount := FPageCount - 1 - FFreeCount
  else
    Result.UsedCount := 0;
  Result.PoolPages := FPoolPages;
  Result.PoolUsed := used;
  Result.Reads := FReads;
  Result.Writes := FWrites;
  Result.Evictions := FEvictions;
  Result.PageHits := FPageHits;
  Result.PageMisses := FPageMisses;
  Result.DirtyPages := dirty;
  Result.FlushCount := FPageFlushes;
  Result.FlushPages := FPageFlushPages;
  Result.FlushLastMs := FPageFlushLastMs;
  Result.FlushTotalMs := FPageFlushTotalMs;
  { v3.1: MANTIKSAL boy (FPageCount x 4096). Dosya onceden ayrilmis parca
    tasiyabilir; o fazlalik veriye dahil degildir ve kapanista kirpilir. }
  if FStream <> nil then Result.FileBytes := RequiredFileSize(FPageCount)
  else Result.FileBytes := 0;
end;

function TVDbPageStore.PageSize: Integer;
begin
  Result := VDB_PAGE_SIZE;
end;

function TVDbPageStore.FilePath: string;
begin
  Result := FPath;
end;

function TVDbPageStore.NextLSN: LongWord;
begin
  { SKILL23 §5 (32/64 denetimi): LSN LongWord'dir; eski kod $FFFFFFFF'ten
    sonra 1'e SARIYORDU ve monoton LSN karsilastirmalari (WAL kurtarma,
    sayfa tazeligi) bozuluyordu. Sessiz sarma yerine kontrollu ecLimit:
    LSN alani buyutulene kadar bu noktadan sonra yeni islem reddedilir. }
  if FLSN = High(LongWord) then
    raise EVDbException.CreateFmt(ecLimit,
      'LSN siniri asildi (%u); yeni islem baslatilamaz', [Int64(FLSN)]);
  Inc(FLSN);
  if FLSN = 0 then FLSN := 1;
  FMetaDirty := True;
  Result := FLSN;
end;

function TVDbPageStore.LockStateText: string;
var
  sh: Boolean;
begin
  { SKILL9 teshis: yalniz okuma; hicbir kilidi degistirmez. VDbLockHeld
    defterdeki (bellek ici) kayda bakar, OS'e sormaz. }
  sh := False;
  if FStream <> nil then
    VDbLockHeld(FStream, sh);
  Result := Format('excl=%d auto=%d dw=%d hold=%d res=%d rd=%d wd=%d ' +
    'defter_sh=%d gen_lock=%d readgen=%u siggen=%u',
    [Ord(FLockedExcl), Ord(FAutoWrite), FDataWriteDepth, FHoldDepth,
     Ord(FReserved), FReadDepth, FWriteDepth, Ord(sh),
     Ord((FGenStream <> nil) and FReserved), ReadGen, FSigGen]);
end;

initialization
  { SKILL9 (Fix 9aq): canli depo kayit defteri (teshis). }
  InitCriticalSection(GStgCs);
  GStgCsInit := True;
  { R-45: `.gen` paylasim defterinin kilidi de burada, tek thread'de
    kurulur; tembel (yarisli) kurulum kaldirildi (bkz. GenRefEnsure). }
  InitCriticalSection(GGenRefCs);
  GGenRefInit := True;

finalization
  GStgCsInit := False;
  DoneCriticalSection(GStgCs);
  GGenRefInit := False;
  DoneCriticalSection(GGenRefCs);

end.
