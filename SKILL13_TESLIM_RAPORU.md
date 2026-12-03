# SKILL13 - V3 Mantiksal Replikasyon Veri Guvenligi Sertlestirmesi: Teslim Raporu

Tarih: 2026-12-03
Kapsam: `VDB_V3_PRODUCTION_HARDENING_SKILL13.md`
Durum: TAMAM. Windows ve Linux'ta `repl_v3` 82 PASS; Windows tam kapi paketi 75 kapi PASS (RC=0); 7200 s soak her iki platformda PASS. Linux kapi paketindeki 4 onceden var FAIL ve `repl_security` derleme sinirlamasi §3.3'te kanitlanmistir.

---

## 1. Degisen ve eklenen dosyalar

| Dosya | Durum | Satir degisimi (yaklasik) | Icerik |
|---|---|---|---|
| `VDbChangeLog.pas` | degisti | +850 | Kimlik dogrulamali sifreleme (AES-256-CTR + HMAC-SHA256), segment kayit dizini (R-55) + dizin kilidi (R-56) |
| `VDbReplV3.pas` | degisti | +1160 | Tasima v2, atomik yazma, kilit + olu kilit devralma (R-53), `CollectGroupFiles` O(N) (R-54) |
| `VDbBackendV3.pas` | degisti | +130 | `EnableChangeLog`, `IVdbReplHost`, standby yazma reddi, replikasyon politikasi |
| `tests/run_gates.sh` | degisti | +22 | `repl_v3` kapi entegrasyonu (build + run), OpenSSL ortam duzeltmesi |
| `tests/repl_v3/repl_v3.lpr` | YENI | 1809 | 82 kapi (A-G) |
| `tests/repl_v3/repl_v3_stress.lpr` | YENI | 550 | loops / conc / duration olcum kosucusu |
| `REVIEW_FINDINGS.md` | degisti | +200 | R-53/R-54/R-55/R-56 + bolum 14 (SKILL13), Linux A/B kaniti (14.5) |
| `IMPLEMENTATION_PLAN.md` | degisti | +27 | Asama H |

`IVdbBackend` arayuzune metot EKLENMEDI; replikasyon yetenekleri ozel `IVdbReplHost` arayuzu ile saglanir.

---

## 2. Bulgular ve duzeltmeler

Her bulgu icin: eski kodda nasil uretildigi, teknik neden, kanit, test.

### 2.1 R-53 (P0) - Olu surecten kalan kilit replikasyonu kalici olarak kilitliyordu

- **Yer**: `VDbReplV3.pas` - `ReplLockAcquire` / yeni `ReplHostName:222`, `ReplPidAlive:246`, `ReplTryBreakStaleLock:288`
- **Eski davranis**: kilit yalnizca `CreateDir` ile alinan bir dizindi. PUMP/START calisirken surec cokerse (kill, guc kesintisi, cokme) dizin diskte kaliyordu; sonraki her `ReplLockAcquire` 5000 ms bekleyip `replikasyon kilidi zaman asimi` ile basarisiz oluyordu. Replikasyon elle mudahale olmadan bir daha calismiyordu.
- **Teknik neden**: kilidin sahibi hakkinda bilgi tutulmuyor, sahibin yasayip yasadigi kontrol edilmiyordu.
- **Duzeltme**: kilit dizinine `owner` dosyasi yazilir (`<pid> <ms> <host>`). Zaman asiminda EN FAZLA BIR kez:
  - farkli host -> dokunulmaz,
  - owner okunamaz -> dokunulmaz,
  - pid canli -> dokunulmaz,
  - kendi pid -> dokunulmaz,
  - ayni host + olu pid -> dizin benzersiz `*.stale.<pid>.<ms>` adina **atomik** `RenameFile` ile tasinir, sonra silinir.
  Kilit suresi degismedi; yaris gizleyen Sleep eklenmedi (mevcut sinirli bekleme kullanilir).
- **Kanit (kirmizi -> yesil)**: devralma kod yolu gecici olarak devre disi birakildiginda `FAIL e7_olu_kilit_devralindi`, `SONUC: 81 PASS, 1 FAIL` (`build\s9\rv3_red.out`). Kod acikken `SONUC: 82 PASS, 0 FAIL` (`build\s9\rv3b.out`).
- **Test**: `e7_olu_kilit_devralindi`, `e8_canli_kilit_bozulmadi` (canli kilit asla bozulmaz).

### 2.2 R-54 (P1) - `CollectGroupFiles` her PUMP'ta tum tasima dizinini tariyordu (O(N^2))

- **Yer**: `VDbReplV3.pas:1181-1217` (`CollectGroupFiles`), cagri `ApplyOnce` icinde; `GroupFileName:677`
- **Eski davranis**: her cagride `FindFirst('g-*.vrgp')` ile dizinin tamami okunup sirali listeye ekleniyordu, sonra `seq > LastSeq` filtreleniyordu. Biriken tasima dizininde PUMP basina maliyet O(N log N), toplam O(N^2).
- **Olcum**: 900 s soak oncesi verim 23 satir/s'den ~3 satir/s'ye dusuyordu.
- **Duzeltme**: dosya adlari kanonik (`g-<seq:020d>.vrgp`) oldugu icin `LastSeq+1 .. LastSeq+BATCH` araligi **dogrudan yoklanir** (O(BATCH) = 256 `FileExists`). Dizin taramasi ve onbellek YOK; `AAfter+1` ile `AAfter+BATCH` arasinda ilk eksik seq'ten sonraki ilk var olan dosya `AGapAt` ile bosluk olarak bildirilir. Bosluk davranisi korunur: kesintisiz onek uygulanir, sonra acik hata; ATLAMA YOK.
- **Onemli (Linux'ta yakalanan hata)**: ilk surum tam tarama sonucunu dizin damgasi (mtime+boyut) ile onbellekliyordu. `/mnt/d` (DrvFs/9p) uzerinde dizin mtime'i dosya ekleme/silmede guncellenmedigi icin onbellek bayatladi ve b7/b8 sahte `sirada bosluk: 22 bekleniyor, ilk mevcut 5` hatasi verdi. Onbellek tamamen kaldirildi; davranis artik platformdan bagimsiz.
- **Test**: `b4_bosluk_reddedildi`, `b5_boslukta_atlama_yok`, `b6_bosluk_sonrasi_uygulanmadi`, `b7_bosluk_onarildi`, `b8_tekrar_yok_sayildi`, `b10_gelecek_seq_bosluk`, `d3_slot_tutarli`, `d12_surec_sonrasi_slot`.

### 2.3 R-55 (P1) - `SeqRange`/`ExtractGroups` her cagride tum gunluk segmentlerini bastan sifre cozuyordu

- **Yer**: `VDbChangeLog.pas` - `TVdbLogSegIdx:1708`, `LogSegIdxEnsure:1765`, `LogSegIdxFirstAfter:1897`, `SeqRange:2028`, `ExtractGroups:2049`
- **Eski davranis**: R-54 duzeltildikten sonra bile verim 10,7 satir/s'de kaliyordu (60 s dilimleri 1274 -> 646 -> 502 -> 426 -> 376). Profil, maliyetin SHIP tarafinda oldugunu gosterdi: `SeqRange` ve `ExtractGroups` her cagride tum segmentleri bastan sona okuyup her kaydin cercevesini/CRC/HMAC'ini dogruluyordu.
- **Duzeltme**: segment basina kayit dizini (`seq -> dosya konumu`) onbellege alinir.
  - Dosya yalnizca **buyudugunde** kuyruk taranir; her yeni kayit ayni cerceve/CRC/HMAC dogrulamasindan gecer (gevsetme yok).
  - Kuculme veya ayni boyutta farkli damga -> onbellek sifirlanir, bastan dogrulanir.
  - `SeqRange` O(segment), `ExtractGroups` ikili arama ile konuma atlar ve konumdaki kaydin seq'ini beklenen ile **karsilastirir**; uyusmazsa guvenli tam taramaya duser.
  - Anahtar her zaman segment basliginda dogrulanir (yanlis anahtar reddi korunur).
- **Kanit**: `duration 180` -> 8996 satir, **50,0 satir/s**; `duration 300` -> 11961 satir, **39,9 satir/s**, dilimler 2306/2234/2740/2545/2136 (egri DUZ). Oncesi 10,7 satir/s ve dusen egri. ~4x iyilesme.
- **Test**: tum 82 kapi (ozellikle `b8_tekrar_yok_sayildi`, `d13_surec_sonrasi_log`, `g11_bitflip_reddedildi`, `g14_yanlis_anahtar_reddedildi`, `g17_sifreli_esitlik`).

### 2.4 R-56 (P1) - Segment kayit dizini surec genelinde kilitsiz paylasiliyordu

- **Yer**: `VDbChangeLog.pas` - `GSegIdx` / `GSegIdxGate:1723-1728`, `SeqRange:2045-2057`, `ExtractGroups:2095-2120`, `initialization`/`finalization:2535-2552`
- **Eski davranis**: R-55 ile gelen kayit dizini `GSegIdx: TList<TVdbLogSegIdx>` surec genelinde TEK liste (anahtar `Path`) ve kilidi yoktu. Ayni surecte es zamanli `SeqRange`/`ExtractGroups` cagrilarinda `TList.Add` ve `Recs` dizisinin `SetLength` ile buyutulmesi yarisabiliyordu (bellek bozulmasi / yanlis konum riski).
- **Duzeltme**: `GSegIdxGate: TCriticalSection` eklendi; `SeqRange`'in dizin okumasi ve `ExtractGroups`'un `LogSegIdxEnsure`/`LogSegIdxFirstAfter` blogu kilit altina alindi; `initialization`/`finalization` ile olusturulup serbest birakilir.
- **Not**: `uses` listesinde `SyncObjs` `Windows`/`BaseUnix`'ten SONRA gelmeli; aksi halde `Windows` biriminin `TCriticalSection` kaydi sinifi golgeliyor.
- **Kanit**: `VDbChangeLog.pas` 2552 satir temiz derlendi; `build\s9\rv3_h.out` -> `SONUC: 82 PASS, 0 FAIL, 0 NOTRUN` (d2 iki thread'li PUMP ve d11 iki surecli PUMP dahil).
- **Test**: `tests/repl_v3/repl_v3.lpr` bolum D (es zamanli PUMP) + A-G geneli.

---

## 3. Test sonuclari

### 3.1 Windows - `tests/repl_v3/repl_v3.lpr`

`SONUC: 82 PASS, 0 FAIL, 0 NOTRUN` (`build\s9\rv3_h.out`, R-56 dahil nihai kaynakla derlenmis son kosu)

| Bolum | Kontrol | Konu |
|---|---|---|
| A | 12 | temel akis: ChangeLog, ship/apply, taban, VERIFY, reopen |
| B | 11 | sira butunlugu ve bosluk reddi |
| C | 9 | bozulma/saldiri: kesik, dev govde, bilinmeyen tur, fazla bayt, baslik CRC, guvensiz taban adi |
| D | 13 | eszamanlilik: iki thread, iki surec, slot tutarliligi, tek etkin rol |
| E | 8 | cokme/kurtarma, idempotentlik, olu kilit devralma |
| F | 10 | standby yazma yasagi (Put/Copy/reopen) |
| G | 19 | sifreleme: canary yok, tasima v2, bit-flip reddi, yanlis anahtar reddi, onarim |

Kontrol adlari ve olculen degerler `build\s9\rv3_h.out` icinde satir satir kayitlidir.

### 3.2 Linux (WSL Ubuntu-22.04, fpc 3.2.2)

`SONUC: 82 PASS, 0 FAIL, 0 NOTRUN` (`build/wv3/run.log`, taze derleme 117623 satir).

Dosya adi kanonik oldugu icin `CollectGroupFiles` davranisi platformdan bagimsizdir. Bu, Linux'ta yakalanmis gercek bir hatanin duzeltilmesidir: ilk kosuda b7/b8 FAIL verdi (`sirada bosluk: 22 bekleniyor, ilk mevcut 5`); kok neden dizin zaman damgasina dayali tarama onbellegiydi - DrvFs/9p dizin mtime'i dosya ekleme/silmede guncellenmiyor. Onbellek ve dizin taramasi tamamen kaldirildi (bkz. R-54), ardindan her iki platformda 82/82 PASS.

### 3.3 Kapilar (`tests/run_gates.sh`)

Windows: `build\s9\gates_r1.log` -> `KOSAN KAPI: 75`, `SONUC: PASS`, `RC=0`; `repl_v3` satiri `82 PASS, 0 FAIL, 0 NOTRUN`.

SKIP (ortamsal, FAIL degil): `pg_client_matrix` (gercek istemci yok), `fixtures_openssl` + `selftest_openssl` (`VDB_CRYPTO_DLL` yok), `tls_client` (bos), `network_limits` icinde 4 SKIP. `sql_differential` `pg=not-run` ama kapi PASS.

Linux: `build\s9\gates_linux.log` -> `KOSAN KAPI: 74`, `SONUC: FAIL`, `RC=1`. `repl_v3` satiri **82 PASS, 0 FAIL, 0 NOTRUN**. Diger 71 kapi PASS.
(R-56 sonrasinda kosu taze derlemeyle tekrarlandi: ayni 74 kapi, ayni 4 onceden var kalem -
`gate_idle_lock` `6 PASS 8 FAIL`, `checkpoint_view_consistency` exit 217,
`failed_delete_consistency` `PASS=52 FAIL=4`, `writer_reservation_liveness` `PASS=57 FAIL=3`.)

Basarisiz 4 kalem **bu calismanin regresyonu DEGILDIR**; HEAD kaynagiyla (`build\s9\base/`, `git show HEAD:`) A/B karsilastirmasi ile kanitlandi:

| Kapi | HEAD (baseline) | Mevcut | Sonuc |
|---|---|---|---|
| `gate_idle_lock` | 5/5 FAIL | 5/5 FAIL | onceden var (IL1/IL2/IL5 flaky, IL3 kalici) |
| `writer_reservation_liveness` | 5 kosuda 2 FAIL | 5 kosuda 2 FAIL | onceden var (kararsiz) |
| `failed_delete_consistency` | `PASS=52 FAIL=4` | `PASS=52 FAIL=4` | onceden var |
| `checkpoint_view_consistency` | (VDbEngine degismedi) | `EInOutError: Error setting stream size` | onceden var |
| `repl_security` | derlenmiyor (`uses WinSock`) | derlenmiyor | onceden var platform sinirlamasi |

Hata imzalari birebir ayni: `FAIL IL1 ... EReadError: Stream read error`, `IL3 bosta OS kilidi yok probe=[]`, `mp_anahtar_kumeleri - A=[11,900] taze=[11]`. Yani Linux'ta `FAIL=0` sarti bu onceden var olan 4 kalem nedeniyle karsilanmiyor; bunlarin hicbiri degisen birimlerden (`VDbReplV3.pas`, `VDbChangeLog.pas`, `VDbBackendV3.pas`) kaynaklanmiyor.

Linux SKIP (ortamsal): `pg_client_matrix`, `interop_external` (pyarrow yok), `fixtures_openssl`, `selftest_openssl`. `network_limits` Linux'ta 110 PASS, 0 SKIP.

### 3.4 Stress

`build\s9\repl_v3_stress.exe` (cwd `D:\veritabani\build`), R-54/R-55 sonrasi.

| Kosu | Sonuc | Olcum |
|---|---|---|
| `loops 1000` | PASS | 16806 ms toplam, 16,81 ms/dongu; ship+apply p95 18 ms, max 38 ms |
| `conc 20` | PASS | 20 thread, tasinan 401, `kilit_mesgul=0`, `last_seq=401 = dosya sayisi` |
| `duration 45` x10 | 10/10 PASS | 55,9 - 59,3 satir/s (2551-2670 satir/tur), egri DUZ |
| `duration 900` | PASS | 50019 satir, **55,6 satir/s**, 60 s dilimleri ~3 200-3 520 satir (egri DUZ) |
| `duration 7200` | PASS | 396857 satir (grup 396858), **55,1 satir/s**; 60 s dilimleri ~3 250-3 400 satir, egri 2 saat boyunca DUZ; `dur_kume_esit` primary=standby=396857, `dur_verify` sayfa=2423 anahtar=396857 lsn=396858 |

10 turun tamami ayni hizda kaldi (ortalama ~57 satir/s); onceki 23,5 satir/s ve
dusen egriye kiyasla hem hiz hem kararlilik artti. `duration 180` (50,0) ve
`duration 300` (39,9) olcumleri onceki oturumda alinmisti; 45 s turlari daha
kisa oldugu icin satir basina sabit maliyet daha az gorunur. `duration 900`
kosusu dilimler boyunca sabit ~55-59 satir/s verdi: verim dususu (onceki
6,3 satir/s) tamamen giderildi (~8,8x).

Linux (yerel ext4, `/tmp/vdbstress`; `/mnt/d` 9p I/O'sundan bagimsiz):

| Kosu | Sonuc | Olcum |
|---|---|---|
| `loops 1000` | PASS | 17944 ms, 17,94 ms/dongu; ship+apply p95 17 ms, max 38 ms |
| `conc 20` | PASS | 20 thread, tasinan 401, `kilit_mesgul=0`, `last_seq=401 = dosya sayisi` |
| `duration 45` | PASS | 2266 satir, 50,3 satir/s |
| `duration 900` | PASS | 50426 satir, **56,0 satir/s**, 60 s dilimleri ~3 360-3 380 satir (egri DUZ) |
| `duration 7200` | PASS | 351846 satir (grup 351847), **48,9 satir/s**; 60 s dilimleri ~2 900 satir, egri 2 saat boyunca DUZ; `dur_kume_esit` primary=standby=351846, `dur_verify` sayfa=2145 anahtar=351846 lsn=351847 |

Not: ayni kosular `/mnt/d` uzerinde de PASS idi ancak I/O'ya bagli olarak cok
yavas (`loops` 299,58 ms/dongu, `duration 45` 3,4 satir/s). Darboğaz kod degil,
DrvFs/9p dosya sistemi; yerel ext4 olcumu Windows ile uyumlu.

---

## 4. Sifreleme testleri (ozet)

- Degisim gunlugu: AES-256-CTR + HMAC-SHA256 (encrypt-then-MAC), amac turevli alt anahtarlar (`VDBLOG-ENC-v1`, `VDBLOG-MAC-v1`), segment basliginda sifreli bayragi + KeyId. Duz metne sessiz donus yok.
- Tasima (`.vrgp`) v2: nonce + sifreli metin + HMAC, KeyId/epoch; HMAC CRC'den ONCE dogrulanir.
- Kanit: `g1_changelog_canary_yok`, `g4_tasima_canary_yok`, `g8_canary_degeri` (canary yalniz DB iceriginde), `g9_standby_log_canary_yok`, `g15_reopen_canary`; yanlis anahtar `g13/g14`; bit-flip `g11` + onarim `g12b`.

---

## 5. Gecikme ve verim

| Olcum | Deger |
|---|---|
| Tek dongu (ship+apply) ortalama | 16,81 ms (p95 18 ms, max 38 ms) - `loops 1000`; R-54/R-55 oncesi 41,25 ms |
| Eszamanli PUMP | 20 thread, 401 tasindi, kilit_mesgul=0, `last_seq = dosya sayisi` |
| `duration 45` (10 tur) | 55,9 - 59,3 satir/s, duz egri |
| `duration 180` (R-55 sonrasi) | 8996 satir, 50,0 satir/s |
| `duration 900` (Windows) | 50019 satir, 55,6 satir/s, duz egri |
| `duration 900` (Linux ext4) | 50426 satir, 56,0 satir/s, duz egri |
| `duration 7200` (Windows) | 396857 satir, 55,1 satir/s, 2 saat boyunca duz egri |
| `duration 7200` (Linux ext4) | 351846 satir, 48,9 satir/s, 2 saat boyunca duz egri |

---

## 6. Bilinen acik konular

- 7200 s soak (SKILL13 §11) HER IKI platformda PASS: Windows 396857 satir / 55,1 satir/s, Linux ext4 351846 satir / 48,9 satir/s; iki kosuda da 60 s dilimleri sabit ve `dur_verify` temiz.
- Linux tam kapi paketinde 4 kapi (gate_idle_lock, checkpoint_view_consistency, failed_delete_consistency, writer_reservation_liveness) ve `repl_security` derlemesi ONCEDEN VAR nedenlerle FAIL/MISSING; HEAD A/B ile kanitlandi (degisen birimlerden kaynaklanmiyor). Ayrinti §3.3.
- R-27 (`VDbParser.pas:5105-5115`) ve R-29...R-52 statik bulgulari bu gorev kapsami disinda, ayri is olarak duruyor.

---

## 7. Commit

- Kod + test + dokuman commit'i: `0215be3` (onceki HEAD `62cf96c`), 9 dosya, +4313 / -275.
- Dahil: `VDbReplV3.pas`, `VDbBackendV3.pas`, `VDbChangeLog.pas`, `tests/run_gates.sh`, `tests/repl_v3/repl_v3.lpr`, `tests/repl_v3/repl_v3_stress.lpr`, `REVIEW_FINDINGS.md`, `IMPLEMENTATION_PLAN.md`, `SKILL13_TESLIM_RAPORU.md`.
- `build/`, `VDB_V3_*.md`, `ONERILER_VE_HIZLANDIRMA2.md`, `VDB_KOD_INCELEME_VE_AI_GELISTIRME_SKILL.md` ve `mtakip - Kopya/` commit edilmedi.
- `IVdbBackend` arayuzu degismedi; V2 `VDbReplication.pas` kapsam disi birakildi.
