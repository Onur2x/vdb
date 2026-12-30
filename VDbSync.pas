unit VDbSync;

{$mode delphi}

interface

uses
  Classes;

// R-31: test/kapi kancasi. Uretimde nil. fsync'in HANGI akis icin ve o
// anda hangi boyutta yapildigini bildirir; boylece "ana dosya fsync edildi
// mi, yoksa yalniz undo akisi mi" ayirt edilebilir.
type
  TVdbFlushStreamHook = procedure(S: THandleStream; ASize: Int64) of object;
var
  VdbFlushStreamHook: TVdbFlushStreamHook;
procedure VDbFlushStream(S: THandleStream);
// Dizin girdisini (dosya olusturma/rename/silme) kalici hale getirir.
// F2-1: ONCEDEN hatalar TAMAMEN YUTULUYORDU (Unix'te FpOpen ve
// FpFsync hatalari kontrol edilmiyordu). Artik sonuc dondurur:
//   True  = dizin girdisi kalici (veya Windows: islem gerekmiyor)
//   False = dizin fsync yapilamadi -> rename/silme kalici OLMAYABILIR
// cagiran taraf bunu loglayip karar vermelidir (bkz. VDbCore.ReplaceWith).
// F-47 (SKILL6 06): test/kapi kancasi. Uretimde nil ve ForceFail False.
// Kapi, dosya degistirme sirasinda dizin fsync'inin HANGI dizinler icin
// cagrildigini sayar (Hook) ve basarisizlik yolunu olcmek icin fsync'i
// zorla basarisiz kilar (ForceFail -> False, hic IO yapmaz). Davranis
// kancasiz degismez; hook yalnizca gozlem/olcum icindir.
type
  TVdbFlushDirHook = procedure(const ADir: string) of object;
var
  VdbFlushDirHook: TVdbFlushDirHook;
  VdbFlushDirForceFail: Boolean;
  { SKILL16: test/kapi kancasi. True iken VDbStoreWriteLines gecici dosyayi
    yazip fsync ettikten SONRA, replace ONCESI hata doner. Amac: "replace
    basarisizliginda eski gecerli dosya korunur" sozlesmesini deterministik
    sinamak ve yazim hatasi yollarini (is defteri) test etmek. Uretimde
    False; kancasiz davranis degismez. }
  VdbStoreWriteFailBeforeReplace: Boolean;
function VDbFlushDir(const DirPath: string): Boolean;
// Ayni dosyayi ikinci kez acmayi engeller (cift-yazma bozulmasina karsi).
// Unix'te flock, Windows'ta LockFileEx. Kilit alinamazsa False.
// AShared=True ise PAYLASIMLI kilit alinir: birden cok salt-okunur okuyucu
// ayni anda tutabilir, yazar (tam kilit) hepsinin bitmesini bekler.
// v3.2: cok okuyucu / tek yazici.
// v3.18 DUZELTME — OZ-KILITLENME (olculdu: prochk, 20 703 ms EX? / err=33).
// Windows'ta bir surec KENDI paylasimli kilidini tam kilide YUKSELTEMEZ:
// ayni handle uzerinde LockFileEx(EX) ERROR_LOCK_VIOLATION (33) verir.
// Ayrica motorun dagitik boolean defteri (FLockedShared) ile isletim
// sisteminin gercek kilit durumu ayrisma biliyordu: defter "kilit yok"
// derken OS'te paylasimli kilit duruyor ve yazar 20 s bekliyordu.
// Cozum: kilit defteri BURADA, handle basina tutulur; OS kilit durumu
// her zaman bu defterle BIREBIR ayni kalir:
//   * ayni handle'da SH varken SH istenirse -> OS'e DOKUNULMAZ (idempotent)
//   * ayni handle'da EX varken SH istenirse -> True (EX, SH'yi kapsar)
//   * ayni handle'da SH varken EX istenirse -> once SH bırakılır (yukseltme)
//   * EX varken EX istenirse -> True
// VDbUnlockStream her durumda guvenli: tutulan kilidi bir kez birakir.
function VDbLockStream(S: THandleStream; AShared: Boolean = False): Boolean;
procedure VDbUnlockStream(S: THandleStream);
// Bu handle uzerinde BIZIM tuttugumuz kilit var mi (teshis/kapi icin).
function VDbLockHeld(S: THandleStream; out AShared: Boolean): Boolean;
// SKILL9 (Fix 9ah) TESHIS: surec geneli kilit defterinin dokumu. Windows'ta
// kilitler SUREK ici handle basina tutulur; zaman asiminda "kim tutuyor"
// sorusunu yanitlamak icin her tutulan yuva handle+tip olarak listelenir.
function VDbLockBookText: string;
// SKILL9 (Fix 9ai) TESHIS: dosyada OS duzeyinde GERCEKTEN tutulan kilit ne?
// Defterden bagimsiz, ayri bir handle ile denenir ('EX+'/'EX- SH+'/'EX- SH-').
function VDbLockProbeText(const APath: string): string;
{ SKILL23: surecler arasi acik oturum isareti. POSIX'te acik handle'i olan
  bir dosyayi unlink etmek diger oturumun handle'ini yetim birakir (WAL
  kesme ENOENT, .gen koordinasyon kopmasi). Her acik depo gecici dizinde
  ayni veritabani yolu icin paylasimli flock tutar; kapanis yan dosyalari
  silmeden once baska oturum var mi diye bu isareti yoklar. Windows'ta
  DeleteFile zaten acik handle'a takilir; burada no-op'tur. }
function VDbSessionMarkerAcquire(const ADbPath: string): TFileStream;
function VDbSessionMarkerOthers(const ADbPath: string;
  AOwn: TFileStream = nil): Integer;
// SKILL9 (Fix 9am) TESHIS: ACIK STREAM KAYIT DEFTERI.
// Zaman asimi mesajinda kilit defteri yalniz handle NUMARASINI veriyor; OS
// handle numaralarini geri donusturebildigi icin "kim acti" sorusu
// numaradan cozulemiyor. Burada acilis aninda yol + tur kaydedilir; dokum
// yalnizca HALA ACIK (GetFileType <> FILE_TYPE_UNKNOWN) handle'lari
// listeler, yani kapatma kancasi gerekmez.
procedure VDbNoteOpenStream(H: THandle; const APath, AKind: string);
function VDbOpenStreamsText: string;

{ SKILL9 (Fix 9aw, TESHIS): "en son hangi ic islem nerede bekliyor" izi.
  Kilit hatasi dokumune eklenir. Amac: 201 sn suren aclikta ana is parcacigi
  AwaitDurable icinde mi, icindeki hangi adimda (lider flush / bekleme)
  oldugunu gormek. Uretimde maliyet tek string atamasi; cikti yalniz kilit
  hatasinda basilir. }
procedure VDbSyncProbe(const AText: string);
function VDbSyncProbeText: string;

{ v3.18: DEGISIKLIK SAYACI (<db>.gen) REZERVASYON kilidi.
  NEDEN AYRI: VDbLockStream Windows'ta TUM dosyayi (offset 0, 2^64 bayt)
  kilitler ve LockFileEx TAM kilidi baska surecin OKUMASINI da reddeder.
  Sayac dosyasinin ilk 8 baytini okuyan herhangi bir oturum bu yuzden
  EReadError aliyordu (lockchk bolum 3b bunu yakaladi: acik yazma islemi
  tutan yazar, RO oturumun acilisini "Stream read error" ile dusuruyordu).
  Cozum: rezervasyon kilidi sayac VERISINDEN UZAK bir bayt araligina
  ([VDB_GEN_LOCK_OFF, +1)) alinir; boylece offset 0'daki 8 bayt her zaman
  okunabilir. Windows'ta aralik kilidi gercekten araliktir; Unix'te flock
  aralik desteklemez ama ZATEN danismalidir (advisory) - okumayi
  engellemez, yazarlari yine siraya sokar. Platform bagimsiz sonuc ayni. }
const
  VDB_GEN_LOCK_OFF = $00010000;   // 64 KiB: sayac verisinin cok otesinde
function VDbLockGenReserve(S: THandleStream): Boolean;
procedure VDbUnlockGenReserve(S: THandleStream);

{ v3.18: SUREC KIMLIGI — uretilen/gecici dosya adlarina eklenir. Ayni adi
  iki surec uretirse Windows "dosya kullanimda" hatasi verir (olculdu:
  .log\base\b-<seq>-<lsn>.odb.tmp, 8 paralel yazar). Surec ici sayac
  yetmez: ad SURECLER ARASI benzersiz olmalidir. }
function VDbProcessToken: string;

{ TEvent adi. Unix'te BOS ad sem_open'u dusurur ("Failed to create OS basic
  event with name """) — Windows'ta anonim olay calisir, Unix'te calismaz.
  Bu yuzden iki platformda da surec-ici benzersiz, dosya adi guvenli bir ad
  uretilir (onek_pid_sayac). Ayni adi ikinci kez kullanmak Windows'ta var
  olan nesneyi acar; sayac bunu onler. }
function VDbEventName(const APrefix: string): string;

// 2026-10-25 (Sprint 3.10): CANLI dosyanin boyunu KILIT ALMADAN ogrenir.
// Neden: Unix'te FPC'nin TFileStream'i paylasim moduna gore flock() uygular;
// motor dosyayi LOCK_EX ile tuttugu icin ayni dosyayi IKINCI kez acmak
// (salt-okunur boy olcumu bile) EAGAIN/"Try again" verir. Windows'ta bu
// sorun gorunmez (paylasimli okuma serbest). Bu yuzden boy olcumu acmaz,
// stat() kullanir. Dosya yoksa -1 doner.
function VDbFileBytes(const Path: string): Int64;

{ P-84: kilitlenMESIZ akis acar (VDbPageStore.FStream/FGenStream icin).
  NEDEN: FPC'nin Unix FileOpen'i paylasim modunu ACILIS ANINDA flock()
  olarak uygular (fmShareDenyNone -> LOCK_SH|LOCK_NB; bkz. rtl/unix
  sysutils.pp DoFileLocking). Baska bir surec LOCK_EX tutarken yapilan
  ikinci acilis EAGAIN ile DUSER — oysa VDB'nin tasariminda acilis HER
  ZAMAN basarilir, kilitleme sonradan TakeSharedLock/LockReserve ile
  yoklamali yapilir (Windows'ta fmShareDenyNone + LockFileEx boyle
  calisir; prochk'un cocuk surecleri Linux'ta acilamiyordu).
  Unix'te fd FpOpen ile alinir ve THandleStream'e sarilir (TFileStream'in
  fd alan kurucusu yok); Windows'ta TFileStream oldugu gibi kullanilir.
  Hata: EFOpenError (OpenEx'in except yolu aynen calisir). }
function VDbOpenStreamNoFlock(const APath: string; AReadOnly: Boolean;
  ACreate: Boolean; const AKind: string = 'store'): THandleStream;

{ v3.63 (SKILL5 7.1): BAKIM kilidi icin PROBE handle.
  NEDEN AYRI: FPC'nin TFileStream'i Windows'ta FILE_SHARE_DELETE istemez;
  bu yuzden acik bir handle, dosyanin RENAME edilmesini engeller. Oysa
  dosya degistirme (VACUUM/Compact/Restore/Rekey) TAM BUNU yapar: canli
  dosya kapatilir, .bak'a tasinir, yenisi yerine konur. Bu yardimci acikca
  FILE_SHARE_DELETE (Windows) isteyerek, probe uzerinde VDbLockStream ile
  TAM kilit tutulurken rename'in yapilabilmesini saglar.
  Unix'te rename acik fd'yi etkilemez; fd yalnizca flock tutmak icindir
  (O_RdWr: kilit icin yazma hakki gerekir).
  Hata: EFOpenError (cagiran ayni except yolunu kullanir). }
function VDbOpenProbeStream(const APath: string): THandleStream;

{ v3.63 (SKILL5 7.1): DOSYA KIMLIGI (fiziksel dosya tanitimi).
  NEDEN: bir oturum veritabanini acik tutarken baska bir surec dosya
  degistirme (VACUUM/Compact/Restore/Rekey) yaparsa, Unix'te acik fd ESKI
  inode'a bagli kalir: yol yeni dosyaya bakar ama oturum hala eski dosyaya
  yazar. Paylasimli kilit bunu yakalamaz cunku kilit yalniz islem suresince
  tutulur (bkz. ReleaseRead); oturum BOSTA iken hicbir kilit yoktur.
  Bu yuzden oturum, actigi dosyanin kimligini saklar ve her kilit
  alisinda yolun kimligiyle karsilastirir: degistiyse FAIL-CLOSED hata
  verir; sessizce yanlis dosyaya yazmaz.
  Unix: st_dev + st_ino. Windows: birim seri no + dosya indeksi (rename
  zaten paylasim modu ile engellenir; yine de kimlik karsilastirmasi
  dogru kalir).
  Donus: False = yol okunamadi (cagiran kimligi "bilinmiyor" sayar). }
function VDbFileIdentity(const APath: string; out AId: QWord): Boolean;

{ SKILL31 §2: ACIK stream taniticisinin dosya kimligi (yol yarisi yok).
  Unix: fstat(fd) - unlink/rename sonrasi bile eski inode kimligini verir.
  Windows: GetFileInformationByHandle(handle) - acik handle'in dosyasi. }
function VDbStreamIdentity(S: THandleStream; out AId: QWord): Boolean;

// 2026-10-04: "dosya baska islemde acik" ayrimini yapar.
// Windows'ta paylasim ihlali ERROR_SHARING_VIOLATION (32) veya
// ERROR_LOCK_VIOLATION (33) kodunu verir; FPC bunu EFOpenError
// icine sarar. Bu ayrim olmadan motor, kilitli dosyada kendi
// hata kodunu (ecDatabaseLocked) uretemiyor ve cagirici anlamsiz bir
// dosya hatasi aliyor.
//
// NOT: parametre TObject olarak alinir; bu birim SysUtils'i
// implementation'da kullandigi icin arayuzde `Exception` gorunmez.
// Dogru tipte (Exception) bir nesne gecmek zorunda oldugu icin bu
// guvenli bir kisitlamadir.
function VDbIsSharingViolation(const E: TObject): Boolean;

{ SKILL16 (G4/G5): KALICI DEFTER dosyalari (olay gunlugu, abonelik defteri,
  is defteri) icin ORTAK kilit + atomik yazim altyapisi.

  IKINCI ALTYAPI KURULMAZ: surecler arasi kilit VDbLockStream (flock /
  LockFileEx), fsync VDbFlushStream/VDbFlushDir, atomik degistirme
  MoveFileExW(REPLACE_EXISTING|WRITE_THROUGH) / rename() uzerinden yapilir.
  SKILL13'un VDbReplV3 icindeki ayni yardimcilari da bu tek uygulamaya
  baglanmistir.

  OLCULEN EKSIK (duzeltmeden once): defterler yukle-degistir-yaz arasinda
  kilit tutmuyordu; iki surec ayni seq'i uretiyor ve biri digerinin
  guncellemesini eziyordu. Ayrica sabit ".tmp" adi kullanildigi icin iki
  yazar ayni gecici dosyaya yazabiliyordu ve fsync yoktu (crash sonrasi
  "basarili" denilen yazim kaybolabiliyordu). }

{ Benzersiz gecici yol: <yol>.<pid>.<sayac>.tmp. Sabit ".tmp" adina es
  zamanli yazma boylece imkansizdir. }
function VDbTempPath(const APath: string): string;

{ Hedef HER ZAMAN ya eski ya yeni TAM dosyadir (kismi icerik gorunmez).
  Windows: MoveFileEx(REPLACE_EXISTING|WRITE_THROUGH); POSIX: rename(). }
function VDbReplaceFile(const ATmp, ADst: string): Boolean;

{ Satirlari kalici + atomik yazar. Sira:
    benzersiz tmp -> tam yazim (boy DOGRULANIR) -> fsync ->
    eski gecerli surum .bak'a kopyalanir (fsync'li, atomik) ->
    atomik replace -> dizin fsync.
  Herhangi bir adim basarisizsa ana dosya ESKI haliyle kalir ve
  False + AErr doner (basarisiz yazim basarili gosterilmez). }
function VDbStoreWriteLines(const APath: string; const ALines: TStrings;
  out AErr: string): Boolean;

{ Ayni defter icin surec ici kritik bolum + surecler arasi TAM kilit.
  Acquire basarisizsa cagiran FAIL-CLOSED davranmalidir (kilit yoksa
  yazmaz). ATimeoutMs=0 ise tek deneme yapilir.

  SKILL16 (duzeltme): surec ici kritik bolum artik YOL BASINADIR. Once tek
  global kritik bolum vardi ve uzun suren bir islem (or. RunDue altinda
  VACUUM) ILGISIZ defterleri de sinirsiz bloke ediyordu. Yol basina ayirma
  ile olay gunlugu ile is defteri birbirini beklemez. }
type
  TVdbStoreLock = class
  private
    FStream: THandleStream;
    FLocked: Boolean;
    FInCs: Boolean;
    FLockPath: string;
    { Yol basina kritik bolum kaydinin adresi (implementation'da
      PVdbPathLock). Interface'de tip yok; sadece tasiyici. }
    FPathSlot: Pointer;
  public
    constructor Create;
    destructor Destroy; override;
    function Acquire(const ALockPath: string; ATimeoutMs: Cardinal;
      out AErr: string): Boolean;
    procedure Release;
  end;

{ SKILL16 (sertlestirme): BU SUREC bu yolda kilit tutuyor mu?
  Ayni surecte ikinci bir handle ile dosya kilidi almak Windows'ta da
  POSIX'te de CAKISIR; bu yuzden defter metotlari "kilidi zaten ben
  tutuyorum" durumunu bu fonksiyonla ayirt eder ve ikinci kilit istemez.
  Sorgu, kilit defteriyle ayni kritik bolumden gecer: baska bir thread
  kilidi tutarken bu cagri bekler (BeginWrite da bekleyecekti). }
function VDbStoreLockHeld(const ALockPath: string): Boolean;

const
  { F3-3: POSIX flock bayraklari. Once dogrudan sayi yaziliyordu
    (2 or 4 ve 8); yanlislari sessizce "kilit alinamadi" gibi gorunuyordu. }
  VDB_LOCK_SH  = 1;   // LOCK_SH  - paylasimli kilit (cok okuyucu)
  VDB_LOCK_EX  = 2;   // LOCK_EX  - tam kilit
  VDB_LOCK_NB  = 4;   // LOCK_NB  - bekleme, hemen sonuc
  VDB_LOCK_UN  = 8;   // LOCK_UN  - kilidi birak

implementation

uses
  SysUtils
  {$IFDEF WINDOWS}, Windows{$ENDIF}
  { FpFsync/FpFlock BaseUnix'te YOK; Unix biriminde bildirilir (FPC 3.2.x).
    BaseUnix FpOpen/FpClose sabitleri icin korunur. }
  {$IFDEF UNIX}, BaseUnix, Unix{$ENDIF};

const
  VDB_LOCK_SLOTS = 64;

{$IFDEF WINDOWS}
{ FPC 3.2.4'un Windows biriminde bildirilmemis; teshis icin dogrudan
  kernel32'den cagrilir (Vista ve sonrasi). }
function GetFinalPathNameByHandleW(hFile: THandle; lpszFilePath: PWideChar;
  cchFilePath: DWORD; dwFlags: DWORD): DWORD; stdcall;
  external 'kernel32.dll' name 'GetFinalPathNameByHandleW';

const
  { FPC 3.2.2'nin Windows biriminde MOVEFILE_WRITE_THROUGH YOK; 3.2.4'te
    var. Degerler Win32 API sozlesmesinde sabittir (winbase.h), bu yuzden
    RTL'in sabitlerine bagimli olmadan burada tanimlanir: kaynak hem 3.2.2
    hem 3.2.4 ile derlenir (3.2.2'de derleme hatasi veriyordu). }
  VDB_MOVEFILE_REPLACE_EXISTING = $00000001;
  VDB_MOVEFILE_WRITE_THROUGH    = $00000008;
{$ENDIF}

type
  TVDbLockSlot = record
    Handle: NativeUInt;
    Shared: Boolean;
    Held: Boolean;
  end;

var
  GLockCs: TRTLCriticalSection;
  GLockInit: Boolean = False;
  GEventSeq: LongInt = 0;
  GLockSlots: array[0..VDB_LOCK_SLOTS - 1] of TVDbLockSlot;

procedure LockBookInit;
begin
  if GLockInit then Exit;
  InitCriticalSection(GLockCs);
  GLockInit := True;
end;

function LockSlotOf(AHandle: NativeUInt; ACreate: Boolean): Integer;
var
  i, bos: Integer;
begin
  Result := -1;
  bos := -1;
  for i := 0 to VDB_LOCK_SLOTS - 1 do
  begin
    if GLockSlots[i].Held and (GLockSlots[i].Handle = AHandle) then
      Exit(i);
    if (not GLockSlots[i].Held) and (bos < 0) then
      bos := i;
  end;
  if ACreate then
  begin
    if bos < 0 then
      raise Exception.Create('VDbSync: kilit defteri dolu (cok fazla acik handle)');
    GLockSlots[bos].Handle := AHandle;
    GLockSlots[bos].Shared := False;
    GLockSlots[bos].Held := False;
    Result := bos;
  end;
end;

function VDbLockHeld(S: THandleStream; out AShared: Boolean): Boolean;
var
  idx: Integer;
begin
  AShared := False;
  Result := False;
  if S = nil then Exit;
  LockBookInit;
  EnterCriticalSection(GLockCs);
  try
    idx := LockSlotOf(S.Handle, False);
    if idx >= 0 then
    begin
      Result := GLockSlots[idx].Held;
      AShared := GLockSlots[idx].Shared;
    end;
  finally
    LeaveCriticalSection(GLockCs);
  end;
end;

function VDbLockBookText: string;
{$IFDEF WINDOWS}
var
  i: Integer;
  parts: string;
{$ENDIF}
begin
  Result := '';
  {$IFDEF WINDOWS}
  parts := '';
  LockBookInit;
  EnterCriticalSection(GLockCs);
  try
    for i := 0 to VDB_LOCK_SLOTS - 1 do
      if GLockSlots[i].Held then
      begin
        if parts <> '' then parts := parts + ' ';
        if GLockSlots[i].Shared then
          parts := parts + Format('h%d:S', [GLockSlots[i].Handle])
        else
          parts := parts + Format('h%d:X', [GLockSlots[i].Handle]);
      end;
  finally
    LeaveCriticalSection(GLockCs);
  end;
  Result := parts;
  {$ENDIF}
end;

{ SKILL9 (Fix 9ai) TESHIS: dosyada GERCEKTEN tutulan kilit var mi? Kilit
  defterine guvenmeden, AYRI bir handle ile dener: once tam (EX), sonra
  paylasimli (SH). Cikti: 'EX+' / 'EX-' / 'SH+' / 'SH-'.
  Yorum: EX- SH+ -> ortada yalniz PAYLASIMLI bir kilit var (kimse yazamiyor
  ama okuyucular girebiliyor); EX- SH- -> tam kilit tutuluyor (bir yazar
  oturumu ya da sizan bir handle). Defter 'Held' dese bile OS gercegi budur;
  ikisinin ayrismasi kilit defterinin bayat yuva/kimlik hatasidir. }
function VDbLockProbeText(const APath: string): string;
{$IFDEF WINDOWS}
var
  S: THandleStream;
  ov: TOverlapped;
  exOk, shOk: Boolean;
{$ENDIF}
{$IFDEF UNIX}
var
  S: THandleStream;
  exOk, shOk: Boolean;
{$ENDIF}
begin
  Result := '';
  {$IFDEF WINDOWS}
  if not FileExists(APath) then Exit('yok');
  S := nil;
  exOk := False;
  shOk := False;
  try
    try
      S := TFileStream.Create(APath, fmOpenReadWrite or fmShareDenyNone);
    except
      Exit('acilamadi');
    end;
    FillChar(ov, SizeOf(ov), 0);
    exOk := Windows.LockFileEx(S.Handle,
      LOCKFILE_EXCLUSIVE_LOCK or LOCKFILE_FAIL_IMMEDIATELY, 0,
      $FFFFFFFF, $FFFFFFFF, @ov);
    if exOk then
      Windows.UnlockFileEx(S.Handle, 0, $FFFFFFFF, $FFFFFFFF, @ov);
    FillChar(ov, SizeOf(ov), 0);
    shOk := Windows.LockFileEx(S.Handle,
      LOCKFILE_FAIL_IMMEDIATELY, 0, $FFFFFFFF, $FFFFFFFF, @ov);
    if shOk then
      Windows.UnlockFileEx(S.Handle, 0, $FFFFFFFF, $FFFFFFFF, @ov);
  finally
    S.Free;
  end;
  if exOk then Result := 'EX+'
  else if shOk then Result := 'EX- SH+'
  else Result := 'EX- SH-';
  {$ENDIF}
  {$IFDEF UNIX}
  { SKILL23: POSIX karsiligi. VDbLockStream UNIX'te FpFlock (flock(2))
    kullanir; ayri bir open file description uzerinden ayni lock namespace
    yoklanir. }
  if not FileExists(APath) then Exit('yok');
  S := nil;
  exOk := False;
  shOk := False;
  try
    try
      S := TFileStream.Create(APath, fmOpenReadWrite or fmShareDenyNone);
    except
      Exit('acilamadi');
    end;
    exOk := FpFlock(S.Handle, VDB_LOCK_EX or VDB_LOCK_NB) = 0;
    if exOk then FpFlock(S.Handle, VDB_LOCK_UN);
    shOk := FpFlock(S.Handle, VDB_LOCK_SH or VDB_LOCK_NB) = 0;
    if shOk then FpFlock(S.Handle, VDB_LOCK_UN);
  finally
    S.Free;
  end;
  if exOk then Result := 'EX+'
  else if shOk then Result := 'EX- SH+'
  else Result := 'EX- SH-';
  {$ENDIF}
end;

{ SKILL23: oturum isareti yardimcilari. }
function VDbSessionMarkerPath(const ADbPath: string): string;
var
  h: QWord;
  s: RawByteString;
  i: Integer;
begin
  h := QWord(14695981039346656037);
  s := RawByteString(ExpandFileName(ADbPath));
  for i := 1 to Length(s) do
  begin
    h := h xor QWord(Ord(s[i]));
    h := h * QWord(1099511628211);
  end;
  Result := IncludeTrailingPathDelimiter(GetTempDir) + 'vdb-sess-' +
    IntToHex(h, 16) + '.lock';
end;

function VDbSessionMarkerAcquire(const ADbPath: string): TFileStream;
{$IFDEF UNIX}
var
  p: string;
{$ENDIF}
begin
  Result := nil;
  {$IFDEF UNIX}
  p := VDbSessionMarkerPath(ADbPath);
  try
    if FileExists(p) then
      Result := TFileStream.Create(p, fmOpenReadWrite or fmShareDenyNone)
    else
      Result := TFileStream.Create(p, fmCreate);
    if FpFlock(Result.Handle, VDB_LOCK_SH or VDB_LOCK_NB) <> 0 then
    begin
      FreeAndNil(Result);
      Exit;
    end;
  except
    FreeAndNil(Result);
  end;
  {$ENDIF}
end;

function VDbSessionMarkerOthers(const ADbPath: string;
  AOwn: TFileStream): Integer;
{$IFDEF UNIX}
var
  p: string;
  S: TFileStream;
  ok, paused: Boolean;
{$ENDIF}
begin
  Result := 0;
  {$IFDEF UNIX}
  p := VDbSessionMarkerPath(ADbPath);
  if not FileExists(p) then Exit;
  { Ayni surec kendi paylasimli kilidi de EX yoklamasini engeller. Kendi
    isaretimizi gecici birak; surecte BASKA acik oturum varsa onun SH kilidi
    EX'i yine engeller (dogru sonuc: baska oturum var). }
  paused := False;
  if AOwn <> nil then
    paused := FpFlock(AOwn.Handle, VDB_LOCK_UN) = 0;
  try
    S := nil;
    try
      try
        S := TFileStream.Create(p, fmOpenReadWrite or fmShareDenyNone);
        ok := FpFlock(S.Handle, VDB_LOCK_EX or VDB_LOCK_NB) = 0;
        if ok then
          FpFlock(S.Handle, VDB_LOCK_UN)
        else
          Result := 1;
      except
        Result := 0;
      end;
    finally
      S.Free;
    end;
  finally
    if paused then
      FpFlock(AOwn.Handle, VDB_LOCK_SH or VDB_LOCK_NB);
  end;
  {$ENDIF}
end;

const
  VDB_OPEN_SLOTS = 128;

type
  TVdbOpenSlot = record
    H: THandle;
    Path: string;
    Kind: string;
    { SKILL9 (Fix 9ap teshis): handle'i ACAN is parcacigi. Aclik kosusunda
      "ayni surecte ikinci bir handle TAM kilit tutuyor" goruluyor; hangi
      is parcaciginin actigi bilinmeden sizinti kaynagi bulunamiyor. }
    Tid: Cardinal;
  end;

type
  { Fix 9ay: iz THREAD BASINA tutulur. Tek global slot, aclik kosusunda
    yazici thread'in "rezerve:bekliyor" iziyle ana thread'in "fsync:..."
    izini birbirinin uzerine yaziyordu; hangi thread'in nerede oldugu
    okunamiyordu. Simdi her thread kendi yuvasina yazar. }
  TVdbSyncSlot = record
    Tid: Cardinal;
    Text: string;
    At: QWord;
  end;

var
  GOpenSlots: array[0..VDB_OPEN_SLOTS - 1] of TVdbOpenSlot;
  GOpenCs: TRTLCriticalSection;
  GOpenInit: Boolean = False;
  GSyncSlots: array[0..7] of TVdbSyncSlot;

procedure OpenBookInit;
begin
  if GOpenInit then Exit;
  InitCriticalSection(GOpenCs);
  GOpenInit := True;
end;

procedure VDbNoteOpenStream(H: THandle; const APath, AKind: string);
var
  i, slot: Integer;
begin
  if H = 0 then Exit;
  OpenBookInit;
  slot := -1;
  EnterCriticalSection(GOpenCs);
  try
    for i := 0 to VDB_OPEN_SLOTS - 1 do
      if (GOpenSlots[i].H <> 0) and (GOpenSlots[i].H = H) then
      begin
        slot := i;
        Break;
      end;
    if slot < 0 then
      for i := 0 to VDB_OPEN_SLOTS - 1 do
        if GOpenSlots[i].H = 0 then
        begin
          slot := i;
          Break;
        end;
    if slot < 0 then
      Exit;
    GOpenSlots[slot].H := H;
    GOpenSlots[slot].Path := APath;
    GOpenSlots[slot].Kind := AKind;
    {$IFDEF WINDOWS}
    GOpenSlots[slot].Tid := Windows.GetCurrentThreadId;
    {$ELSE}
    GOpenSlots[slot].Tid := 0;
    {$ENDIF}
  finally
    LeaveCriticalSection(GOpenCs);
  end;
end;

function VDbHandleRealPath(AHandle: THandle): string;{$IFDEF WINDOWS}
var
  buf: array[0..1023] of WideChar;
  n: DWORD;
  ws: WideString;
  i: Integer;
{$ENDIF}
begin
  { SKILL9 (Fix 9as, TESHIS): kayit defterindeki yol ACILIS anindaki
    yoldur; handle numarasi kapanip yeniden kullanildiginda (baska bir
    stream ayni numarayi aldiginda) defterdeki not BAYAT kalabilir ve
    "ayni dosya iki kez acik" gibi YANLIS bir tablo cizer. Bu yuzden
    canli handle'in GERCEK yolunu da okuruz; ikisi farkliysa not bayattir. }
  Result := '';
  {$IFDEF WINDOWS}
  n := GetFinalPathNameByHandleW(AHandle, @buf[0], 1024, 0);
  if (n = 0) or (n >= 1024) then Exit;
  SetLength(ws, n);
  for i := 0 to Integer(n) - 1 do
    ws[i + 1] := buf[i];
  { "\\?\" onekini at. }
  if Copy(ws, 1, 4) = '\\?\' then ws := Copy(ws, 5, Length(ws));
  Result := UTF8Encode(ws);
  {$ENDIF}
end;

function VDbOpenStreamsText: string;
var
  i: Integer;
  parts: string;
  real: string;
begin
  Result := '';
  OpenBookInit;
  parts := '';
  EnterCriticalSection(GOpenCs);
  try
    for i := 0 to VDB_OPEN_SLOTS - 1 do
      if GOpenSlots[i].H <> 0 then
      begin
        {$IFDEF WINDOWS}
        if GetFileType(GOpenSlots[i].H) = FILE_TYPE_UNKNOWN then
        begin
          GOpenSlots[i].H := 0;
          Continue;
        end;
        {$ENDIF}
        if parts <> '' then parts := parts + ' | ';
        parts := parts + Format('h%d:%s@%s/t%d',
          [GOpenSlots[i].H, GOpenSlots[i].Kind, GOpenSlots[i].Path,
           GOpenSlots[i].Tid]);
        real := VDbHandleRealPath(GOpenSlots[i].H);
        if real <> '' then
          parts := parts + '=>' + real;
      end;
  finally
    LeaveCriticalSection(GOpenCs);
  end;
  Result := parts;
end;

{ Fix 9aw: motorun son bilinen ic adimi. Yalniz teshis icin; motorun
  davranisini degistirmez. Kritik bolge Open defteriyle paylasilir; cagri
  sikligi cok dusuk (yalniz fsync sinirinda). }
procedure VDbSyncProbe(const AText: string);
var
  i, slot: Integer;
  tid: Cardinal;
begin
  OpenBookInit;
  {$IFDEF WINDOWS}
  tid := Windows.GetCurrentThreadId;
  {$ELSE}
  tid := 0;
  {$ENDIF}
  EnterCriticalSection(GOpenCs);
  try
    slot := -1;
    for i := 0 to High(GSyncSlots) do
      if GSyncSlots[i].Tid = tid then
      begin
        slot := i;
        Break;
      end;
    if slot < 0 then
      for i := 0 to High(GSyncSlots) do
        if GSyncSlots[i].Tid = 0 then
        begin
          slot := i;
          Break;
        end;
    if slot < 0 then
    begin
      { Yuva dolu: en eski izi dusur (teshis amacli; kayip kabul edilebilir). }
      slot := 0;
      for i := 1 to High(GSyncSlots) do
        if GSyncSlots[i].At < GSyncSlots[slot].At then
          slot := i;
    end;
    GSyncSlots[slot].Tid := tid;
    GSyncSlots[slot].Text := AText;
    GSyncSlots[slot].At := GetTickCount64;
  finally
    LeaveCriticalSection(GOpenCs);
  end;
end;

function VDbSyncProbeText: string;
var
  i: Integer;
  one: string;
  snap: array[0..7] of TVdbSyncSlot;
  now: QWord;
begin
  Result := '';
  OpenBookInit;
  EnterCriticalSection(GOpenCs);
  try
    for i := 0 to High(GSyncSlots) do
      snap[i] := GSyncSlots[i];
  finally
    LeaveCriticalSection(GOpenCs);
  end;
  now := GetTickCount64;
  for i := 0 to High(snap) do
  begin
    if snap[i].Text = '' then Continue;
    one := Format('t%d:%s yas=%d', [snap[i].Tid, snap[i].Text,
      Int64(now) - Int64(snap[i].At)]);
    if Result = '' then Result := one else Result := Result + ' | ' + one;
  end;
end;

procedure VDbFlushStream(S: THandleStream);
begin
  if S = nil then Exit;
  // R-31: gozlem kancasi (uretimde nil).
  if Assigned(VdbFlushStreamHook) then
    VdbFlushStreamHook(S, S.Size);
  {$IFDEF WINDOWS}
  if not Windows.FlushFileBuffers(S.Handle) then
    RaiseLastOSError;
  {$ELSE}
    {$IFDEF UNIX}
    if FpFsync(S.Handle) <> 0 then
      RaiseLastOSError;
    {$ELSE}
    S.Flush;
    {$ENDIF}
  {$ENDIF}
end;

function VDbFlushDir(const DirPath: string): Boolean;
{$IFDEF UNIX}
var
  fd: cint;
  ok: Boolean;
{$ENDIF}
begin
  // F-47 (SKILL6 06): gozlem/olcum kancasi (uretimde nil).
  if Assigned(VdbFlushDirHook) then
    VdbFlushDirHook(DirPath);
  if VdbFlushDirForceFail then
    Exit(False);
  // Windows: NTFS gunluk sistemi dosya adi/dizin guncellemelerini atomik
  // yonetir; ayrica bir islem gerekmez.
  Result := True;
  if DirPath = '' then Exit;
  {$IFDEF UNIX}
  fd := FpOpen(PChar(DirPath), O_RDONLY);
  if fd < 0 then
  begin
    // F2-1: once bu durum sessizce yutuluyordu. Dizin acilamiyorsa
    // kalicilik garanti EDILEMEZ; False don.
    Exit(False);
  end;
  ok := False;
  try
    ok := FpFsync(fd) = 0;   // F2-1: FpFsync sonucu kontrol ediliyor
  finally
    FpClose(fd);
  end;
  Result := ok;
  {$ENDIF}
end;

function VDbLockStream(S: THandleStream; AShared: Boolean): Boolean;
{$IFDEF WINDOWS}
var
  ov: TOverlapped;
  flags: LongWord;
  idx: Integer;
{$ENDIF}
begin
  Result := False;
  if S = nil then Exit;
  {$IFDEF WINDOWS}
  LockBookInit;
  EnterCriticalSection(GLockCs);
  try
    idx := LockSlotOf(S.Handle, True);
    { 1) Defterde zaten kilit varsa OS'e DOKUNMA (cift kilit sizintisi ve
         kendi kendini bloklama buradan geliyordu). }
    if GLockSlots[idx].Held then
    begin
      if GLockSlots[idx].Shared and (not AShared) then
      begin
        { 2) YUKSELTME: paylasimliyi birak, sonra tam kilidi iste.
            Windows ayni handle'da SH -> EX yukseltmesine IZIN VERMEZ. }
        FillChar(ov, SizeOf(ov), 0);
        Windows.UnlockFileEx(S.Handle, 0, $FFFFFFFF, $FFFFFFFF, @ov);
        GLockSlots[idx].Held := False;
        GLockSlots[idx].Shared := False;
      end
      else
      begin
        { Paylasimli istek: SH veya EX yeterli. Tam istek + EX zaten var. }
        Result := True;
        Exit;
      end;
    end
    ;
    FillChar(ov, SizeOf(ov), 0);
    if AShared then flags := LOCKFILE_FAIL_IMMEDIATELY
    else flags := LOCKFILE_EXCLUSIVE_LOCK or LOCKFILE_FAIL_IMMEDIATELY;
    Result := Windows.LockFileEx(S.Handle, flags, 0,
      $FFFFFFFF, $FFFFFFFF, @ov);
    if Result then
    begin
      GLockSlots[idx].Held := True;
      GLockSlots[idx].Shared := AShared;
    end
    else
    begin
    end;
  finally
    LeaveCriticalSection(GLockCs);
  end;
  {$ELSE}
    {$IFDEF UNIX}
    if AShared then
      Result := FpFlock(S.Handle, VDB_LOCK_SH or VDB_LOCK_NB) = 0
    else
      Result := FpFlock(S.Handle, VDB_LOCK_EX or VDB_LOCK_NB) = 0;
    {$ELSE}
    Result := True;
    {$ENDIF}
  {$ENDIF}
end;

procedure VDbUnlockStream(S: THandleStream);
{$IFDEF WINDOWS}
var
  ov: TOverlapped;
  idx: Integer;
{$ENDIF}
begin
  if S = nil then Exit;
  {$IFDEF WINDOWS}
  LockBookInit;
  EnterCriticalSection(GLockCs);
  try
    { SKILL9 (Fix 9al) DEFTER/OS AYRISIKLIGI - OLCULEN KILIT SIZINTISI:
      Eski hal defterde (handle basina) yuva yoksa ya da bayatsa OS'e HIC
      dokunmuyordu. Olcum (f9ak run 8): oturumun kendi bayraklari bos
      (excl=0 auto=0) ve defterde kendi handle'i icin yuva YOK (own=0), ama
      probe=EX- SH- yani gercek bir TAM kilit hala tutuluyor; yazici 30 s
      bekleyip 0 satirla dusuyor (211 s = 5 x 30 s). Yani defter kaydi
      kayboldugunda (handle geri donusumu / bayat yuva) OS kilidi SUREC
      olumune kadar siziyor ve oturum KENDI KENDINI kilitliyor.
      Cozum: UnlockFileEx KOSULSUZ cagrilir; defter yuvalari varsa ayrica
      temizlenir. Kilit yoksa Windows ERROR_NOT_LOCKED doner (zararsiz).
      Ayni handle ayni stream demektir; baska sahibin kilidi birakilamaz. }
    idx := LockSlotOf(S.Handle, False);
    FillChar(ov, SizeOf(ov), 0);
    Windows.UnlockFileEx(S.Handle, 0, $FFFFFFFF, $FFFFFFFF, @ov);
    if idx >= 0 then
    begin
      GLockSlots[idx].Held := False;
      GLockSlots[idx].Shared := False;
    end;
  finally
    LeaveCriticalSection(GLockCs);
  end;
  {$ELSE}
  {$IFDEF UNIX}
  FpFlock(S.Handle, VDB_LOCK_UN);
  {$ENDIF}
  {$ENDIF}
end;

function VDbProcessToken: string;
begin
  {$IFDEF WINDOWS}
  Result := IntToStr(Windows.GetCurrentProcessId);
  {$ELSE}
    {$IFDEF UNIX}
    Result := IntToStr(FpGetPid);
    {$ELSE}
    Result := '0';
    {$ENDIF}
  {$ENDIF}
end;

function VDbEventName(const APrefix: string): string;
begin
  Result := APrefix + '_' + IntToStr(GetProcessID) + '_' +
    IntToStr(InterLockedIncrement(GEventSeq));
end;

function VDbLockGenReserve(S: THandleStream): Boolean;
{$IFDEF WINDOWS}
var
  ov: TOverlapped;
{$ENDIF}
begin
  Result := False;
  if S = nil then Exit;
  {$IFDEF WINDOWS}
  FillChar(ov, SizeOf(ov), 0);
  ov.Offset := VDB_GEN_LOCK_OFF;
  ov.OffsetHigh := 0;
  { 1 bayt: yalniz offset VDB_GEN_LOCK_OFF. Sayac verisi (offset 0..7)
    KILITLI DEGIL, dolayisiyla tum oturumlar okuyabilir. }
  Result := Windows.LockFileEx(S.Handle,
    LOCKFILE_EXCLUSIVE_LOCK or LOCKFILE_FAIL_IMMEDIATELY, 0, 1, 0, @ov);
  {$ELSE}
    {$IFDEF UNIX}
    { flock aralik desteklemez; butun dosya kilitlenir ama advisory oldugu
      icin okumayi ENGELLEMEZ, yalniz diger yazarlari siraya sokar. }
    Result := FpFlock(S.Handle, VDB_LOCK_EX or VDB_LOCK_NB) = 0;
    {$ELSE}
    Result := True;
    {$ENDIF}
  {$ENDIF}
end;

procedure VDbUnlockGenReserve(S: THandleStream);
{$IFDEF WINDOWS}
var
  ov: TOverlapped;
{$ENDIF}
begin
  if S = nil then Exit;
  {$IFDEF WINDOWS}
  FillChar(ov, SizeOf(ov), 0);
  ov.Offset := VDB_GEN_LOCK_OFF;
  ov.OffsetHigh := 0;
  Windows.UnlockFileEx(S.Handle, 0, 1, 0, @ov);
  {$ELSE}
  {$IFDEF UNIX}
  FpFlock(S.Handle, VDB_LOCK_UN);
  {$ENDIF}
  {$ENDIF}
end;

function VDbFileBytes(const Path: string): Int64;
{$IFDEF UNIX}
var
  st: Stat;
begin
  if FpStat(PChar(Path), st) <> 0 then
    Result := -1
  else
    Result := st.st_size;
end;
{$ELSE}
var
  fs: TFileStream;
begin
  Result := -1;
  if not FileExists(Path) then Exit;
  try
    fs := TFileStream.Create(Path, fmOpenRead or fmShareDenyNone);
    try
      Result := fs.Size;
    finally
      fs.Free;
    end;
  except
    Result := -1;
  end;
end;
{$ENDIF}

{$IFDEF UNIX}
type
  { v3.43 DUZELTME (olculen hata): FPC'nin THandleStream'i handle'i KAPATMAZ.
    Once `FpOpen` ile alinan fd `THandleStream.Create(fd)` ile sarilip
    `Free` ediliyordu; fd acik kaliyor ve UNIX'te her acilis/kapanis bir fd
    siziyordu. Olculdu: FreeAndNil'den sonra /proc/self/fd hala dosyayi
    gosteriyor. Sonuc: (a) uzun omurlu sunucuda fd tukenmesi, (b) dosya
    hala acikken yapilan rename (VACUUM/RESTORE/REKEY) drvfs/9p gibi
    dosya sistemlerinde ERTELENIR — rename basarili doner ama dosya iki
    adin hicbirinde gorunmez, SwapDbFileWith yeni dosyayi acamaz ve VACUUM
    sessizce hicbir sey yapmaz. Bu alt sinif fd'yi kapatir. }
  TVDbFdStream = class(THandleStream)
  public
    destructor Destroy; override;
  end;

destructor TVDbFdStream.Destroy;
begin
  if Handle >= 0 then
    FpClose(Handle);
  inherited Destroy;
end;
{$ENDIF}

function VDbOpenStreamNoFlock(const APath: string; AReadOnly: Boolean;
  ACreate: Boolean; const AKind: string = 'store'): THandleStream;
{$IFDEF UNIX}
var
  fd: Integer;
  flags: Integer;
{$ENDIF}
begin
  {$IFDEF UNIX}
  if AReadOnly then
    flags := O_RdOnly
  else
    flags := O_RdWr;
  if ACreate then
    flags := flags or O_Creat;
  fd := FpOpen(PChar(APath), flags, $1B6);   // 0666 (umask uygulanir)
  if fd < 0 then
    raise EFOpenError.CreateFmt(
      'Unable to open file "%s": %s', [APath, SysErrorMessage(fpGetErrno)]);
  Result := TVDbFdStream.Create(fd);   // v3.43: kapanista fd'yi kapatir
  {$ELSE}
  if AReadOnly then
    Result := TFileStream.Create(APath, fmOpenRead or fmShareDenyNone)
  else if ACreate then
    Result := TFileStream.Create(APath, fmCreate or fmShareDenyNone)
  else
    Result := TFileStream.Create(APath, fmOpenReadWrite or fmShareDenyNone);
  {$ENDIF}
  { SKILL9 (Fix 9am): acik stream kayit defterine yaz (teshis). }
  if Result <> nil then
    VDbNoteOpenStream(Result.Handle, APath, AKind);
end;

function VDbOpenProbeStream(const APath: string): THandleStream;
{$IFDEF WINDOWS}
var
  h: THandle;
  cp: UINT;
  ws: WideString;
  n: Integer;
{$ELSE}
var
  fd: Integer;
{$ENDIF}
begin
  {$IFDEF WINDOWS}
  { AnsiString -> UTF-16 donusumu RTL ile AYNI kurala gore yapilir
    (DefaultSystemCodePage; CP_ACP ise sistem kod sayfasi). Boylece probe
    ayni dosyayi acar; ASCII disi yollarda ad bozulmaz. }
  cp := DefaultSystemCodePage;
  if cp = CP_ACP then cp := GetACP;
  n := MultiByteToWideChar(cp, 0, PAnsiChar(APath), Length(APath), nil, 0);
  SetLength(ws, n);
  if n > 0 then
    MultiByteToWideChar(cp, 0, PAnsiChar(APath), Length(APath),
      PWideChar(ws), n);
  h := CreateFileW(PWideChar(ws), GENERIC_READ or GENERIC_WRITE,
    FILE_SHARE_READ or FILE_SHARE_WRITE or FILE_SHARE_DELETE, nil,
    OPEN_EXISTING, FILE_ATTRIBUTE_NORMAL, 0);
  if h = INVALID_HANDLE_VALUE then
    raise EFOpenError.CreateFmt(
      'Unable to open file "%s": %s', [APath, SysErrorMessage(GetLastError)]);
  Result := THandleStream.Create(h);
  {$ELSE}
  fd := FpOpen(PChar(APath), O_RdWr, 0);
  if fd < 0 then
    raise EFOpenError.CreateFmt(
      'Unable to open file "%s": %s', [APath, SysErrorMessage(fpGetErrno)]);
  Result := TVDbFdStream.Create(fd);
  {$ENDIF}
  { SKILL9 (Fix 9am): probe da kayda gecer (bakim yolu). }
  if Result <> nil then
    VDbNoteOpenStream(Result.Handle, APath, 'probe');
end;

{$IFDEF WINDOWS}
threadvar
  GFileIdCachePath: string;
  GFileIdCacheW: WideString;
  GFileIdCacheCp: UINT;
{$ENDIF}

function VDbFileIdentity(const APath: string; out AId: QWord): Boolean;
{$IFDEF WINDOWS}
var
  h: THandle;
  cp: UINT;
  ws: WideString;
  n: Integer;
  fi: TBYHandleFileInformation;
{$ELSE}
var
  st: stat;
{$ENDIF}
begin
  AId := 0;
  {$IFDEF WINDOWS}
  { Yalniz oznitelik okuma; paylasim modu herkese acik (kimlik sormak
    dosyayi kilitlememeli). H28: yol→UTF-16 donusumu threadvar onbellekte
    (ayni dosya her commit'te yeniden cevrilmez); kimlik yine yol uzerinden
    taze acilir — baska surec dosyayi degistirmisse yakalanir. }
  cp := DefaultSystemCodePage;
  if cp = CP_ACP then cp := GetACP;
  if (GFileIdCachePath <> APath) or (GFileIdCacheCp <> cp) then
  begin
    n := MultiByteToWideChar(cp, 0, PAnsiChar(APath), Length(APath), nil, 0);
    SetLength(GFileIdCacheW, n);
    if n > 0 then
      MultiByteToWideChar(cp, 0, PAnsiChar(APath), Length(APath),
        PWideChar(GFileIdCacheW), n);
    GFileIdCachePath := APath;
    GFileIdCacheCp := cp;
  end;
  ws := GFileIdCacheW;
  h := CreateFileW(PWideChar(ws), $0080 { FILE_READ_ATTRIBUTES },
    FILE_SHARE_READ or FILE_SHARE_WRITE or FILE_SHARE_DELETE, nil,
    OPEN_EXISTING, FILE_ATTRIBUTE_NORMAL, 0);
  if h = INVALID_HANDLE_VALUE then Exit(False);
  try
    Result := GetFileInformationByHandle(h, fi);
    if Result then
      AId := (QWord(fi.dwVolumeSerialNumber) shl 48) xor
             (QWord(fi.nFileIndexHigh) shl 32) xor
             QWord(fi.nFileIndexLow);
  finally
    CloseHandle(h);
  end;
  {$ELSE}
  FillChar(st, SizeOf(st), 0);
  Result := FpStat(PChar(APath), st) = 0;
  if Result then
    AId := (QWord(Cardinal(st.st_dev)) shl 32) xor QWord(Cardinal(st.st_ino));
  {$ENDIF}
end;

function VDbStreamIdentity(S: THandleStream; out AId: QWord): Boolean;
{$IFDEF WINDOWS}
var
  fi: TBYHandleFileInformation;
{$ELSE}
var
  st: stat;
{$ENDIF}
begin
  AId := 0;
  if S = nil then Exit(False);
  {$IFDEF WINDOWS}
  if not GetFileInformationByHandle(S.Handle, fi) then Exit(False);
  AId := (QWord(fi.dwVolumeSerialNumber) shl 48) xor
         (QWord(fi.nFileIndexHigh) shl 32) xor
         QWord(fi.nFileIndexLow);
  Result := True;
  {$ELSE}
  FillChar(st, SizeOf(st), 0);
  Result := FpFStat(S.Handle, st) = 0;
  if Result then
    AId := (QWord(Cardinal(st.st_dev)) shl 32) xor QWord(Cardinal(st.st_ino));
  {$ENDIF}
end;

function VDbIsSharingViolation(const E: TObject): Boolean;
var
  Code: Integer;
begin
  Result := False;
  if E = nil then Exit;
  {$IFDEF WINDOWS}
  // Sadece dosya ACILIS hatalarina bak; ayni kod baska bir yerde de
  // donse bile "kilitli" demek bu yol icin yeterince guvenli.
  Code := GetLastError;
  Result := (Code = 32) or (Code = 33);   // SHARING_VIOLATION / LOCK_VIOLATION
  {$ELSE}
  {$IFDEF UNIX}
  { FPC'nin Unix hata metni glibc'ten FARKLI: EAGAIN icin "Try again",
    EACCES icin "Permission denied" yazar. flock cakismasi EAGAIN
    ("Try again") olarak gelir; "Resource temporarily unavailable"
    metnine guvenmek Linux'ta bu ayrimi kaciriyordu (2026-10-25). }
  if E is Exception then
    Result := Exception(E).Message.Contains('Resource temporarily unavailable') or
              Exception(E).Message.Contains('Resource busy') or
              Exception(E).Message.Contains('Try again') or
              Exception(E).Message.Contains('Device or resource busy');
  {$ENDIF}
  {$ENDIF}
end;

{ ---------------------------------------------------------------- SKILL16 }

var
  GStoreCs: TRTLCriticalSection;
  GStoreCsInit: Boolean = False;
  GStoreTmpSeq: LongInt = 0;

procedure StoreCsInit;
begin
  if GStoreCsInit then Exit;
  InitCriticalSection(GStoreCs);
  GStoreCsInit := True;
end;

{ --- SKILL16 (duzeltme): YOL BASINA surec ici kritik bolum ---------------
  Once kilit isleminin TAMAMI tek global kritik bolum (GStoreCs) altinda
  yapiliyordu. Bunun bedeli: uzun suren bir islem (or. RunDue altinda
  VACUUM) ILGISIZ defterleri de sinirsiz bloke ediyordu ve belgelenen
  10 000 ms timeout yalnizca surecler arasi dosya kilidi icin gecerliydi.
  Artik her defter yolu kendi kritik bolumune sahiptir; GStoreCs yalnizca
  kisa defter (slot) islemleri icin kullanilir.

  KILIT SIRASI: once slot CS, sonra GStoreCs. Ters yonde alinmaz; bu
  yuzden kilitlenme (deadlock) olusmaz. VDbStoreLockHeld yalnizca GStoreCs
  alir. }
const
  VDB_PATH_LOCK_SLOTS = 64;

type
  PVdbPathLock = ^TVdbPathLock;
  TVdbPathLock = record
    Path: string;
    Cs: TRTLCriticalSection;
    Users: Integer;
    Ready: Boolean;
  end;

var
  GPathLocks: array[0..VDB_PATH_LOCK_SLOTS - 1] of TVdbPathLock;
  GPathLocksInit: Boolean = False;

procedure PathLocksInit;
begin
  if GPathLocksInit then Exit;
  FillChar(GPathLocks, SizeOf(GPathLocks), 0);
  GPathLocksInit := True;
end;

{ GStoreCs ALTINDA cagrilir. Ayni yol icin kayit varsa kullanim sayaci
  artar; yoksa bos slot acilir. Slot bulunamazsa nil doner ve cagiran
  FAIL-CLOSED davranir (kilit yoksa yazilmaz). }
function PathLockGet(const APath: string): PVdbPathLock;
var
  i, bos: Integer;
begin
  Result := nil;
  bos := -1;
  for i := 0 to VDB_PATH_LOCK_SLOTS - 1 do
  begin
    if GPathLocks[i].Ready and SameFileName(GPathLocks[i].Path, APath) then
    begin
      Inc(GPathLocks[i].Users);
      Result := @GPathLocks[i];
      Exit;
    end;
    if (not GPathLocks[i].Ready) and (bos < 0) then bos := i;
  end;
  if bos < 0 then Exit;
  GPathLocks[bos].Path := APath;
  InitCriticalSection(GPathLocks[bos].Cs);
  GPathLocks[bos].Users := 1;
  GPathLocks[bos].Ready := True;
  Result := @GPathLocks[bos];
end;

{ GStoreCs ALTINDA cagrilir. Son kullanici cikinca slot birakilir ki 64'ten
  fazla farkli defter yolu sirayla kullanilabilsin. Kayit ayni yolla
  yeniden istenirse kritik bolum yeniden kurulur (maliyet onemsiz). }
procedure PathLockPut(ASlot: PVdbPathLock);
begin
  if ASlot = nil then Exit;
  Dec(ASlot^.Users);
  if ASlot^.Users > 0 then Exit;
  ASlot^.Users := 0;
  ASlot^.Ready := False;
  ASlot^.Path := '';
  DoneCriticalSection(ASlot^.Cs);
end;

{ --- SKILL16: bu surecte tutulan defter kilitleri defteri ---------------
  Erisim HER ZAMAN GStoreCs altinda: Acquire kilidi aldiktan sonra,
  Release birakmadan once yazar; sorgu da ayni bolume girer. Ayri bir
  kritik bolum GEREKMEZ (GStoreCs zaten kilit isleminin tamamini kapsar).
  Kayit yolu TAM kilit dosyasi yoludur (<defter>.lock). }
const
  VDB_HELD_LOCK_SLOTS = 64;

type
  TVDbHeldLockRec = record
    Path: string;
    { SKILL16 (duzeltme): kilit defteri SUREK degil IS PARCACIGI (thread)
      duzeyinde tutulur. Aksi halde A thread'i kilidi tutarken B thread'i
      SaveEvents/Load gibi bir metodu dogrudan cagirdiginda "kilit bizde"
      sanip KILITSIZ yazardi; iki thread'in ayni defteri es zamanli
      bozmasi demek. Owner eslesmezse cagiran normal yoldan kilit ister. }
    Owner: TThreadID;
    Refs: Integer;
  end;

var
  GHeldLocks: array[0..VDB_HELD_LOCK_SLOTS - 1] of TVDbHeldLockRec;

{ FPC: Windows'ta GetCurrentThreadId, Unix'te TThread.CurrentThread.ThreadID
  (VDbPageStore.pas ile ayni desen). }
function VdbSyncThreadId: TThreadID;
begin
  {$IFDEF WINDOWS}
  Result := GetCurrentThreadId;
  {$ELSE}
  Result := TThread.CurrentThread.ThreadID;
  {$ENDIF}
end;

procedure HeldLockAdd(const APath: string; AOwner: TThreadID);
var
  i, bos: Integer;
begin
  bos := -1;
  for i := 0 to VDB_HELD_LOCK_SLOTS - 1 do
  begin
    if (GHeldLocks[i].Refs > 0) and (GHeldLocks[i].Owner = AOwner) and
      SameFileName(GHeldLocks[i].Path, APath) then
    begin
      Inc(GHeldLocks[i].Refs);
      Exit;
    end;
    if (GHeldLocks[i].Refs = 0) and (bos < 0) then bos := i;
  end;
  if bos < 0 then Exit;   // 64 farkli defter kilidi ayni anda: pratikte yok
  GHeldLocks[bos].Path := APath;
  GHeldLocks[bos].Owner := AOwner;
  GHeldLocks[bos].Refs := 1;
end;

procedure HeldLockRemove(const APath: string; AOwner: TThreadID);
var
  i: Integer;
begin
  for i := 0 to VDB_HELD_LOCK_SLOTS - 1 do
    if (GHeldLocks[i].Refs > 0) and (GHeldLocks[i].Owner = AOwner) and
      SameFileName(GHeldLocks[i].Path, APath) then
    begin
      Dec(GHeldLocks[i].Refs);
      if GHeldLocks[i].Refs <= 0 then
      begin
        GHeldLocks[i].Refs := 0;
        GHeldLocks[i].Path := '';
      end;
      Exit;
    end;
end;

function VDbStoreLockHeld(const ALockPath: string): Boolean;
var
  i: Integer;
  me: TThreadID;
begin
  Result := False;
  if ALockPath = '' then Exit;
  me := VdbSyncThreadId;
  StoreCsInit;
  EnterCriticalSection(GStoreCs);
  try
    for i := 0 to VDB_HELD_LOCK_SLOTS - 1 do
      if (GHeldLocks[i].Refs > 0) and (GHeldLocks[i].Owner = me) and
        SameFileName(GHeldLocks[i].Path, ALockPath) then
      begin
        Result := True;
        Exit;
      end;
  finally
    LeaveCriticalSection(GStoreCs);
  end;
end;

function VDbTempPath(const APath: string): string;
begin
  { InterLockedIncrement: ayni surecte iki thread ayni adi almaz; pid eki
    surecler arasinda ayirir. }
  Result := APath + '.' + VDbProcessToken + '.' +
    IntToStr(InterLockedIncrement(GStoreTmpSeq)) + '.tmp';
end;

function VDbReplaceFile(const ATmp, ADst: string): Boolean;
begin
{$IFDEF WINDOWS}
  Result := MoveFileExW(PWideChar(WideString(ATmp)),
    PWideChar(WideString(ADst)),
    VDB_MOVEFILE_REPLACE_EXISTING or VDB_MOVEFILE_WRITE_THROUGH);
{$ELSE}
  Result := fpRename(ATmp, ADst) = 0;
{$ENDIF}
end;

function VDbStoreWriteLines(const APath: string; const ALines: TStrings;
  out AErr: string): Boolean;
var
  tmp, bak, bakTmp, dir: string;
  fs: TFileStream;
  data: AnsiString;
  { SKILL16: Unix RTL'de LineEnding karakter sabiti olabildigi icin
    dogrudan indekslenemez ("Illegal qualifier"); yerel stringe alinir. }
  eol: string;
  i, total, pos: Integer;
  replaced, tmpOk: Boolean;

  function CopyBak(const ASrc, ADstTmp: string): Boolean;
  var
    src, dst: TFileStream;
    buf: array[0..65535] of Byte;
    n: Int64;
    total: Int64;
  begin
    Result := False;
    src := nil;
    dst := nil;
    total := 0;
    { SKILL16 (duzeltme): once serbest birakma try'in SONUNDAYDI; boyut
      uyusmazligi gibi bir "Exit" iki akisi da acik birakiyordu. Windows'ta
      acik tanitici yuzunden yarim .tmp silinemiyor ve her hatali yazimda
      tanitici siziyordu. Artik finally. }
    try
      try
        src := TFileStream.Create(ASrc, fmOpenRead or fmShareDenyNone);
        dst := TFileStream.Create(ADstTmp, fmCreate);
        repeat
          n := src.Read(buf, SizeOf(buf));
          if n <= 0 then Break;
          dst.WriteBuffer(buf, n);
          Inc(total, n);
        until False;
        if dst.Size <> src.Size then
        begin
          AErr := Format('yedek kopyasi eksik: kaynak %d, yazilan %d',
            [src.Size, dst.Size]);
          Exit;
        end;
        VDbFlushStream(dst);
        Result := True;
      except
        on E: Exception do
        begin
          AErr := 'yedek kopyasi yazilamadi: ' + E.Message;
          Result := False;
        end;
      end;
    finally
      FreeAndNil(dst);
      FreeAndNil(src);
    end;
  end;

begin
  Result := False;
  AErr := '';
  { SKILL16: tanimsiz birakilirsa hata yolunda "tmp sil" karari cöp degere
    bagli kalirdi; sonradan basarili yazimda artik dosya silinebiliyordu. }
  tmpOk := False;
  replaced := False;
  if APath = '' then
  begin
    AErr := 'bos dosya yolu';
    Exit;
  end;
  dir := ExtractFileDir(APath);
  { SKILL16 (duzeltme): "data := data + satir" kare maliyetliydi; her
    Publish tum gunlugu yeniden kurdugu icin bu olcumle gorulur bir bedeldi.
    Iki gecis: once toplam uzunluk, sonra tek SetLength + Move. }
  total := 0;
  eol := LineEnding;
  for i := 0 to ALines.Count - 1 do
    Inc(total, Length(ALines[i]) + Length(eol));
  SetLength(data, total);
  pos := 1;
  for i := 0 to ALines.Count - 1 do
  begin
    if Length(ALines[i]) > 0 then
    begin
      Move(ALines[i][1], data[pos], Length(ALines[i]));
      Inc(pos, Length(ALines[i]));
    end;
    Move(eol[1], data[pos], Length(eol));
    Inc(pos, Length(eol));
  end;

  tmp := VDbTempPath(APath);
  fs := nil;
  try
    try
      fs := TFileStream.Create(tmp, fmCreate);
      if Length(data) > 0 then
        fs.WriteBuffer(data[1], Length(data));
      if fs.Size <> Length(data) then
      begin
        AErr := Format('eksik yazim: beklenen %d bayt, yazilan %d',
          [Length(data), fs.Size]);
        Exit;
      end;
      VDbFlushStream(fs);
      tmpOk := True;
    except
      on E: Exception do
        AErr := 'gecici dosya yazilamadi: ' + E.Message;
    end;
  finally
    fs.Free;
    if not tmpOk then SysUtils.DeleteFile(tmp);
  end;
  if not tmpOk then Exit;

  replaced := False;
  { SKILL16: test/kapi kancasi. True iken REPLACE'TEN ONCE hata donulur:
    "replace basarisizligi" yolunu deterministik sinar (eski gecerli dosya
    korunmali). Uretimde False; davranis kancasiz degismez. }
  if VdbStoreWriteFailBeforeReplace then
  begin
    SysUtils.DeleteFile(tmp);
    AErr := 'replace oncesi hata enjeksiyonu (test kancasi)';
    Exit;
  end;
  try
    { Eski GECERLI surum once .bak'a tasinir; ana dosya bu ana kadar
      yerinde kalir. }
    if FileExists(APath) then
    begin
      bak := APath + '.bak';
      bakTmp := VDbTempPath(bak);
      if not CopyBak(APath, bakTmp) then
      begin
        SysUtils.DeleteFile(bakTmp);
        SysUtils.DeleteFile(tmp);
        Exit;
      end;
      if not VDbReplaceFile(bakTmp, bak) then
      begin
        SysUtils.DeleteFile(bakTmp);
        SysUtils.DeleteFile(tmp);
        AErr := 'yedek dosya yerine konulamadi: ' + bak;
        Exit;
      end;
    end;

    if not VDbReplaceFile(tmp, APath) then
    begin
      SysUtils.DeleteFile(tmp);
      AErr := 'yeni surum yerine konulamadi: ' + APath;
      Exit;
    end;
    replaced := True;

    if not VDbFlushDir(dir) then
    begin
      { Dosya yerinde ama dizin girdisi kalici olmayabilir. Bunu BASARI
        diye bildirmeyiz; cagiran fail-closed davranir ve bir sonraki
        islem diskten taze yukledigi icin bellek/disk kendini duzeltir. }
      AErr := 'dizin fsync basarisiz (kalicilik garanti edilemez): ' + dir;
      Exit;
    end;
    Result := True;
  except
    on E: Exception do
    begin
      AErr := 'defter yazimi basarisiz: ' + E.Message;
      if not replaced then SysUtils.DeleteFile(tmp);
      Result := False;
    end;
  end;
end;

constructor TVdbStoreLock.Create;
begin
  inherited Create;
  FStream := nil;
  FLocked := False;
  FInCs := False;
end;

destructor TVdbStoreLock.Destroy;
begin
  Release;
  inherited Destroy;
end;

function TVdbStoreLock.Acquire(const ALockPath: string;
  ATimeoutMs: Cardinal; out AErr: string): Boolean;
var
  waited: Cardinal;
  slot: PVdbPathLock;
begin
  Result := False;
  AErr := '';
  if FLocked then
  begin
    Result := True;
    Exit;
  end;
  if ALockPath = '' then
  begin
    AErr := 'kilit yolu bos';
    Exit;
  end;
  StoreCsInit;
  PathLocksInit;
  { Slot kaydi: GStoreCs yalnizca bu kisa bolum icin tutulur. }
  slot := nil;
  EnterCriticalSection(GStoreCs);
  try
    slot := PathLockGet(ALockPath);
  finally
    LeaveCriticalSection(GStoreCs);
  end;
  if slot = nil then
  begin
    AErr := 'surec ici kilit defteri dolu (64 farkli defter yolu)';
    Exit;
  end;
  FPathSlot := slot;
  { Ayni yol icin surec ici serilestirme kilit DOSYASINDAN once gelir. }
  EnterCriticalSection(slot^.Cs);
  FInCs := True;
  try
    try
      { Sabit losyon dosyasi DEGIL: her defter kendi .lock dosyasini
        kullanir, boylece olay gunlugu ile is defteri birbirini kilitlemez. }
      if FileExists(ALockPath) then
        FStream := VDbOpenStreamNoFlock(ALockPath, False, False, 'storelock')
      else
        FStream := VDbOpenStreamNoFlock(ALockPath, False, True, 'storelock');
    except
      on E: Exception do
      begin
        AErr := 'kilit dosyasi acilamadi: ' + E.Message;
        Release;
        Exit;
      end;
    end;

    waited := 0;
    while not VDbLockStream(FStream) do
    begin
      if waited >= ATimeoutMs then
      begin
        AErr := Format('defter kilidi alinamadi (%d ms beklenildi): %s',
          [ATimeoutMs, ALockPath]);
        Release;
        Exit;
      end;
      Sleep(2);
      Inc(waited, 2);
    end;
    FLocked := True;
    FLockPath := ALockPath;
    EnterCriticalSection(GStoreCs);
    try
      HeldLockAdd(ALockPath, VdbSyncThreadId);
    finally
      LeaveCriticalSection(GStoreCs);
    end;
    Result := True;
  except
    on E: Exception do
    begin
      AErr := 'kilit alinamadi: ' + E.Message;
      Release;
    end;
  end;
end;

procedure TVdbStoreLock.Release;
var
  slot: PVdbPathLock;
begin
  slot := PVdbPathLock(FPathSlot);
  if FStream <> nil then
  begin
    if FLocked then
    begin
      VDbUnlockStream(FStream);
      FLocked := False;
      StoreCsInit;
      EnterCriticalSection(GStoreCs);
      try
        HeldLockRemove(FLockPath, VdbSyncThreadId);
      finally
        LeaveCriticalSection(GStoreCs);
      end;
      FLockPath := '';
    end;
    FreeAndNil(FStream);
  end;
  if FInCs then
  begin
    FInCs := False;
    { Yol basina kritik bolum: yalnizca BU defteri bekleyenler uyanir. }
    if slot <> nil then LeaveCriticalSection(slot^.Cs);
  end;
  if slot <> nil then
  begin
    FPathSlot := nil;
    StoreCsInit;
    PathLocksInit;
    EnterCriticalSection(GStoreCs);
    try
      PathLockPut(slot);
    finally
      LeaveCriticalSection(GStoreCs);
    end;
  end;
end;

initialization
  { SKILL32: kritik bolgeler tek thread'de, kullanimdan ONCE kurulur.
    Eskiden ilk cagri yarisliydi: iki yazici ayni anda `...Init=False`
    gorup ayni TRTLCriticalSection'i iki kez baslatiyor, ikinci init
    kullanimdaki defteri sifirliyor ve rastgele string/heap bozulmasina
    (ScanRowsPartEx icinde AV) yol aciyordu. }
  InitCriticalSection(GLockCs);
  GLockInit := True;
  InitCriticalSection(GOpenCs);
  GOpenInit := True;
  InitCriticalSection(GStoreCs);
  GStoreCsInit := True;
  GPathLocksInit := True;
finalization
  DoneCriticalSection(GLockCs);
  DoneCriticalSection(GOpenCs);
  DoneCriticalSection(GStoreCs);

end.

