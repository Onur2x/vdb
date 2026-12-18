> **Reviewed HEAD:** `087fe5e6cfe87560949a7db6a4b9e721d08fc40c` (2026-12-18)
> **Güncel tam süit (tur 3, kaynak `87dd77d`; motor kodu sonrasında değişmedi — yalnız bağımsız `bench_10m` testi eklendi, 112 kapı listesi sabit):** 112 kapı → Windows FPC 3.2.4 i386 `111 PASS / 1 SKIP / 0 FAIL` (`build/s9/gates_full30.log`), Windows FPC 3.2.2 i386 `111 PASS / 1 SKIP / 0 FAIL` (`build/s9/gates_win322d.log`), Win64 FPC 3.2.2 `x86_64-win64` `111 PASS / 1 SKIP / 0 FAIL` (`build/s9/gates_win64d.log`), WSL FPC 3.2.2 `linux-x86_64` `108 PASS / 4 SKIP / 0 FAIL` (`build/s9/gates_wsl6.log`); 4341 PASS / 0 FAIL / 11 SKIP alt kontrol; tek SKIP nedeni `pg_client_matrix` (gerçek PostgreSQL istemcisi yok); WSL SKIP'leri `pg_client_matrix`, `interop_external` (pyarrow yok), `fixtures_openssl`, `selftest_openssl` (OpenSSL DLL yolu verilmedi). Makine okunur: `docs/finalization/gate_summary.csv` (112 satır) + `notrun_register.csv` (9 satır).
> **10M odaklı 64-bit test seti (`087fe5e`, `tests/bench_10m/bench_10m.lpr`):** Win64 FPC 3.2.2 `ppcx64` `x86_64-win64`, `B10M_10000000_r4` (C: çalışma dizini, `DurableOnFlush=0`, varsayılan 64 MB WAL): 310 s, **13 PASS / 0 FAIL**, RC=0; 10M toplu INSERT 67,68 s, ikincil indeks 30,00 s, bileşik indeks 32,27 s, nokta p50 58 µs, range p50 47,5 ms (1 uç tarama 8,755 s), COUNT(*) 3,35 s, GROUP BY 4,55 s, aggregate JOIN 25,37 s, UPDATE 1.000 satır 7,95 s, DELETE 100 satır 12,51 s, yedek 515.141.632 bayt/3,09 s, restore 7,60 s, recovery_open 7,82 s; RSS 4.812.259.328, tepe 6.469.918.720. `B10M_10000000_r1` (D: disk doldu, WAL yazma hatası) ve `r2` (RC=127 path) kanıtı korunur; `r3` sıralanmamış yüzdelik nedeniyle `r4` ile değiştirildi (tarihsel). **10M tam 42 fazlı SQLite karşılaştırmalı benchmark NOT-RUN.**
> **Aggregate JOIN 2M tavanı düzeltmesi (`87dd77d`):** `VDbExecutor.pas` `TryJoinAgg`/`EmitMatch` 2M eşleşme tavanı yalnız non-aggregate yolda kalır (aggregate satır materyalize etmez); sayaçlar Int64. Kırmızı `build/s9/lim_red_join` 28 PASS/3 FAIL (`L9a/L9c/L9e` `ecLimit JOIN sonucu cok buyuk`), yeşil `build/s9/lim_green` 31 PASS/0 FAIL (`L9a/L9c=2000100`, `L9b/L9d=ecLimit`, `L9e=0`).
> **Win64 büyük veri (`87dd77d` + `bench_scale` `VDB_BENCH_WAL_MAX_BYTES`):** FPC 3.2.2 `ppcx64` `x86_64-win64`; `B64_2000000_wal1g_r2` (63 s) ve `B64_5000000_wal1g_r2` (170 s), profil B (`DurableOnFlush=0` ↔ SQLite `synchronous=NORMAL`), `VDB_BENCH_WAL_MAX_BYTES=1 GiB` açıkça ayarlı: 42 faz, 11 PASS/0 FAIL, 13/13 doğruluk kontrolü iki motorda eşit, S7 4.999.500, S8 50/0, S8b doğru, S9 toplam=81.400 yanlış=0. 5M: RSS 2.514.391.040, tepe 4.245.078.016. Varsayılan 64 MB WAL tavanı tek büyük UPDATE'te yetmedi (`B64_2000000_r1`/`B64_5000000_r1` 14 fazda `WAL boyu siniri asildi` NOT-RUN kanıtı korunur).
> **32/64-bit denetimi tur 2 (`0b7aed3`):** Önceki kanıt korunur (WAL tampon sert tavanı, `InstallPage` `VDB_MAX_PAGES`, `NextLSN` sarma, `VDbIdxFile` 2 GB, `VDbUndo` Int64, Arrow/Events/Replication/ChangeLog sınırları; WSL Valgrind 11 hedef `build/s9/valgrind4/` 0 hata, 0 definitely lost).
> **SKILL23 turları ek kanıtlar:** 15 dk soak `build/s9/soak900g` (HEAD `3834f5a`) 12 PASS/0 FAIL; 1 saat soak `build/s9/soak3600a` (HEAD `471bc06`) 12 PASS/0 FAIL; WSL Valgrind Memcheck 11 hedef `build/s9/valgrind4/` 0 hata, 0 definitely lost; heaptrc 12 hedef (`build/s9/heaptrc/`); benchmark/SQLite A/B `bench_new`, `bench_extra_out`, `bench_workloads` (HEAD `471bc06`); 6h/24h soak, 10M tam benchmark, gerçek PostgreSQL, ARM/macOS/BSD, 32-bit Linux/big-endian NOT-RUN (`notrun_register.csv`).
> **STALE:** Bu belgenin aşağıdaki eski tarihli/SHA'lı bölümleri tarihsel kayıttır; güncel durum bu blokta ve sona eklenen SKILL23 bölümlerindendir.

# Güvenlik Raporu — VDB V3

**Tarih:** 2026-12-13
**Commit:** `daa990a34168410d379599a9b272ac349e332644` (= origin/main)
**Sürüm:** dosya formatı v5 (`VDB_FILE_MAGIC=$33424456`), API 1.2 (`$00010200`), SHM 1
**Program:** `VDB_V3_FINAL_SKILL.md` §15 — 12 zorunlu belgeden 9. sıradaki rapor

---

## 1. Zorunlu alanlar (§15)

| Alan | Değer |
|---|---|
| Commit | `daa990a34168410d379599a9b272ac349e332644` |
| İşletim sistemi | Windows 11 Home Single Language 10.0.26300 (build 26300) |
| CPU | AMD Ryzen 7 7730U — 8 çekirdek / 16 mantıksal |
| RAM | 15,34 GB |
| Disk | WD PC SN740 NVMe SSD; D: 228,59 GB (197,49 GB boş) |
| FPC | 3.2.4, `i386-win32` (32-bit) |
| Derleme seçenekleri | `-MObjFPC -Scghi -O1 -g -l -vewnhibq` |
| Test komutu | `tests/run_gates.sh` |
| Koşu penceresi | 2026-12-12 22:36:53 → 23:01:32 (24 dk 39 sn) |
| Log dizini | `build/gates_full7/` |

### Sonuç tablosu

| Kapı | PASS | FAIL | SKIP | NOT-RUN | Log |
|---|---:|---:|---:|---:|---|
| `server_harden` | 36 | 0 | 0 | 0 | `build/gates_full7/server_harden.run.log` |
| `auth_throttle` | 16 | 0 | 0 | 0 | `build/gates_full7/auth_throttle.run.log` |
| `net_fuzz` | 39 | 0 | 0 | 0 | `build/gates_full7/net_fuzz.run.log` |
| `network_limits` | 97 | 0 | **4** | 0 | `build/gates_full7/network_limits.run.log` |
| `repl_security` | 18 | 0 | 0 | **0** | `build/gates_full7/repl_security.run.log` |
| `tls_client` | — | — | **tümü** | 0 | `build/gates_full7/tls_client.run.log` |
| `crypto_kat` | 155 | 0 | 2 | 0 | `build/gates_full7/crypto_kat.run.log` |
| `crypto_interop` | 33 | 0 | 0 | 0 | `build/gates_full7/crypto_interop.run.log` |
| `crypto_interop_ext` | 30 | 0 | 0 | 0 | `build/gates_full7/crypto_interop_ext.run.log` |
| `repl_v3` | 268 | 0 | 0 | **0** | `build/gates_full7/repl_v3.run.log` |
| `repl_v3_stress` | PASS | 0 | 0 | 0 | `build/gates_full7/repl_v3_stress.run.log` |

**Toplam doğrulanan: 36+16+39+97+18+155+33+30+268 = 692 PASS, 0 FAIL, 6 SKIP.**

---

## 2. EN ÖNEMLİ BULGU: TLS bu makinede DOĞRULANMADI

Bu raporun en önemli dürüst bulgusu budur ve başlıkta saklanmamalıdır:

```
build/gates_full7/tls_client.run.log
  fikstur: D:\veritabani\tests\tls_fixtures\
  ATLANDI: OpenSSL yuklenemedi: libcrypto.3.dylib yuklenemedi: Belirtilen modul bulunamadi.
```

```
build/gates_full7/network_limits.run.log
  SKIP NL15/NL22/NL23 TLS testleri - OpenSSL kutuphanesi yok: libcrypto.3.dylib yuklenemedi
  SKIP NL15 TLS el sikismasi beklerken Stop - OpenSSL yok
  SKIP NL22 TLS mutlak son tarihi - OpenSSL yok
  SKIP NL23 TLS yazma son tarihi - OpenSSL yok
  SONUC: 97 PASS, 0 FAIL, 4 SKIP
```

**Anlamı:**
- TLS istemci kapısı **hiç koşmadı**; `ATLANDI` yazıyor. Bu **PASS değildir**.
- `network_limits` içindeki 4 SKIP'in hepsi TLS'e bağlıdır (el sıkışma sırasında kapatma,
  mutlak son tarih, yazma son tarihi).
- Sebep ortam: bu Windows makinesinde `libcrypto.3.dylib`/OpenSSL kütüphanesi yüklenemiyor
  (dll adı macOS biçiminde raporlanıyor — yükleyici kütüphaneyi bulamadığını böyle yazıyor).
  Yani **TLS'nin çalıştığı kanıtlanmadı**; TLS'nin çalışmadığı da kanıtlanmadı — hiç denenmedi.

**Sonuç:** "TLS destekli" ifadesi bu turda **kanıtlanmış sayılmaz**. `PRODUCTION_READINESS.md`
içinde TLS **blokaj** olarak listelenmiştir. Düzeltme: makinede OpenSSL kütüphanesini kurmak
veya statik bağlamak, sonra `tls_client` + `network_limits` NL15/NL22/NL23 yeniden koşmak.

---

## 3. Ağ yüzeyi sıkılaştırması (`server_harden`, 36 PASS)

Bu kapı, sunucunun **yanlışlıkla ağa açılmasını** engelleyen politika katmanını doğrular:

- **Loopback tanıma:** `localhost`, `LOCALHOST`, `127.0.0.1`, `127.9.8.7`, `::1` doğru sınıflandı;
  `0.0.0.0`, boş dizgi, LAN adresi, bozuk `127`, tek parça `127` **loopback sayılmadı**.
- **Trust modu + tüm arayüz** → **RED** (S3, S4, S13). Trust kimlik doğrulaması olmadan
  uzak bağlantıya izin vermiyor.
- **Auth modu** ile varsayılan `0.0.0.0`, LAN kabulü (S6, S7) — yani güvenlik kararı
  kimlik doğrulama moduna bağlı, açıkça belgelenmiş.
- **TLS zorunluluğu:** auth + tüm arayüz + TLS zorunlu değil → **RED** (S13b);
  auth + zorunlu TLS → **kabul** (S13c); LAN + auth + TLS yok → **RED** (S13d).
- **Kaçış kapısı** (`AllowInsecureRemote`) bilinçli ve kapatılabilir: açıkken politikadan
  geçiyor (S14b), kapatılınca yeniden **RED** (S13f). Yani tehlikeli ayarın **adı var,
  varsayılanı kapalı, kapatılabilir**.
- **Çözülemeyen adrese dinleme açılmıyor** (S9); varsayılan bind loopback (S12).

**Değerlendirme:** Tasarım doğru yönde — güvenli varsayılan (loopback), tehlikeli ayar
bilinçli ve adlandırılmış. Ancak TLS doğrulanmadığı için "auth + TLS ile güvenli uzak
erişim" **kanıtlanmadı**.

---

## 4. Kimlik doğrulama kilidi (`auth_throttle`, 16 PASS)

`build/gates_full7/auth_throttle.run.log` — ceza defteri **bellek içi, diske yazılmaz**
(satır 1). Doğrulananlar:

- T1b: 4 hata sonrası kilit yok (sayaç 4); T1c: **5. hatada kilit**.
- T1d: kilit **yalnız o kullanıcıyı** etkiler; T1e: başarılı giriş kilidi ve sayacı siler.
- T2a: `AuthMaxFailures=0` kilidi kapatır; T2b: `AuthLockoutSeconds=0` kilit üretmez
  (yapılandırmayla devre dışı bırakılabilir — üretimde açık kalmalı).
- T3a/T3b: eşik aşımı → kilit, süre dolunca → açık. T3c/T3d: pencere dolunca sayaç sıfır.
- T4a: toplam eşik aşımı → herkes kilitli (global koruma). T4b: `AuthReset` her şeyi siler.
- T5a: boş kullanıcı adı sayılmaz; T5b: kullanıcı adı **büyük/küçük harf duyarlı**.

**Dürüst sınır:** Ceza defteri bellekte tutulduğu için süreç yeniden başlarsa kilit sayacı
sıfırlanır. Süreç yeniden başlatma ile kilit atlatma senaryosu bu kapıda **test edilmedi**.

---

## 5. Protokol fuzz (`net_fuzz`, 39 PASS)

Her fuzz vakasından sonra **"sunucu hala hizmet veriyor"** kontrolü var — yani tek bir bozuk
mesaj sunucuyu düşürmüyor:

- Başlangıç uzunluğu 70.000 ve 2^31-1 → **reddedildi**, sunucu ayakta (N1a, N1b).
- Kesik başlangıç (100 ilan, 10 bayt), uzunluklar 0 / 4 / 0xFFFFFFFF → reddedildi (N2, N3).
- Bilinmeyen protokol kodu 196609 → reddedildi (N4).
- 512 rastgele bayt; geçerli başlangıç + 30 rastgele mesaj → sunucu ayakta (N5, N6).
- `Q` uzunluğu 64 MB+1 ve 3 → sınırlı, sunucu ayakta (N7, N8).
- Kesik `Q` gövdesi → sunucu ayakta.

Bu, "bozuk girdi sunucuyu çökertmez" özelliğinin kanıtıdır; **bellek tüketimi** ve
**CPU tüketimi** fuzz başına ölçülmedi.

---

## 6. Kaynak sınırları (`network_limits`, 97 PASS / 4 SKIP)

- Varsayılan mesaj sınırı **64 MiB**, okuma zaman aşımı **30 s**, COPY toplam sınırı **256 MiB**.
- Yavaş istemci zaman aşımıyla düşürüldü, yeni istemci girdi; **kurtarma 6 s** (NL1).
- Zaman aşımı sonrası bağlantı sayacı sıfır (NL2) — sızan bağlantı yok.
- Yarım mesaj sonrası soket kapandı (4 s), sınır aşılınca **kontrollü hata** ve sunucu ayakta.
- COPY toplam sınırı aşılınca: hata (5 s), **reddedilen COPY tabloyu değiştirmedi**,
  **geçici dosya kalmadı**, sunucu ayakta.
- 4 SKIP: hepsi **TLS** (bkz. §2).

---

## 7. Replikasyon güvenliği (`repl_security` 18 PASS, 0 NOTRUN)

`build/gates_full7/repl_security.run.log` — R-01 kapısı. En kritik bulgu **saldırı testi**:

```
BILGI sec1: sir YOK, yalniz MAGIC+proto1+slot gonderiliyor (saldiri)
PASS sec1_sir_kanitlanmadan_reddedildi - yanit status=2 (0=OK kabul edildi)
PASS sec4_akis_baslamadi - akis mesaji gelmedi / baglanti kapandi
```

Yani **şifre kanıtlanmadan akış başlatılamıyor**. Diğer doğrulananlar:

- Şifre ayarlanmamışsa gönderici **reddedilir** (`replikasyon kimlik dogrulama sirri ayarli degil`).
- **Kısa şifre reddi**: `replikasyon sirri cok kisa: en az 16 karakter gerekir`.
- Yanlış şifre → `status=2`; doğru şifre → `status=0`.
- **Dinleme yalnız loopback**: loopback dışı adres (`172.27.80.1`) reddedildi, `127.0.0.1` kabul.
- Uçtan uca akış: `applied=1`, standby satır=5 (beklenen 5), hata yok.

`repl_v3` 268 PASS / 0 NOTRUN, `repl_v3_stress` PASS — replikasyonun işlevsel kapsamı geniş.
**Ancak replikasyon akışı TLS olmadan kuruluyor** (TLS doğrulanmadığı için TLS'li replikasyon
kanıtlanmadı); ağ üzerinden replikasyon için bu bir açık noktadır.

---

## 8. Kriptografi (`crypto_kat` 155 PASS / 2 SKIP)

`build/gates_full7/crypto_kat.run.log` — `155 passed / 0 failed / 2 skipped`, `RESULT: PASS`.

- **SHA-256:** FIPS 180-4 boş mesaj, `"abc"`, 56 baytlık 2-blok sınırı, 56×0x61
  (len mod 64 = 56), **1.000.000×0x61** (NIST uzun mesaj örneği) — hepsi PASS.
- **HMAC-SHA256:** RFC 4231 vaka 1-4 PASS. **Vaka 5 (kısaltılmış 128-bit etiket) SKIP** —
  desteklenmiyor, sessiz yanlış sonuç değil.
- **AES-256-GCM:** NIST CAVP `gcmEncryptExtIV256.rsp` (CAVS 14.0) vektörleri PASS.
- **2. SKIP:** `Page envelope (VDbPageCrypto) | official KAT vector | n/a` — özel sayfa
  zarfı biçiminin RFC/NIST vektörü yok; ham AES-256-GCM vektörlerine karşı yapısal olarak
  kapatıldığı not edilmiş.

**Dürüst not:** Sayfa zarfı için resmî vektör olmaması bir eksikliktir; "ham AES-GCM doğru"
demek "sayfa zarfı doğru" demek değildir. Bu, kriptografik olarak en zayıf kanıt noktasıdır.

- `crypto_interop` 33 PASS, `crypto_interop_ext` 30 PASS / 0 SKIP — harici araçlarla
  karşılıklı çalışma doğrulandı.
- `crypto_core`, `crypto_base64`, `crypto_selftest` derlendi (BUILD OK); bunların PASS
  sayıları yukarıdaki toplama **dahil edilmedi** (ayrı selftest araçları).

---

## 9. Kapsam dışı / doğrulanmayanlar (dürüst liste)

| Konu | Durum |
|---|---|
| TLS el sıkışması, sertifika doğrulama, TLS'te son tarihler | **DOĞRULANMADI** (OpenSSL yok) |
| TLS'li uzak erişim ve TLS'li replikasyon | **DOĞRULANMADI** |
| Süreç yeniden başlatma ile kilit atlatma | Test edilmedi (ceza defteri bellekte) |
| SQL injection'a karşı parametreli sorgu denetimi | Ayrı kapı yok; `sql_fuzz` yalnız biçim bozukluğu |
| Yetki yükseltme senaryoları (rol takma) | `sql_authorization` 62 PASS kapsıyor, ayrı saldırı testi yok |
| Şifreleme anahtarı yaşam döngüsü (rotasyon, sıfırlama) | Bu raporda ölçülmedi |
| Denetim günlüğü (audit log) | Bu raporda ölçülmedi |
| Bellek güvenliği (ASan/Valgrind) | Yapılmadı (Windows + FPC) |

---

## 10. Makine-okunur özet

```csv
gate,pass,fail,skip,notrun,log
server_harden,36,0,0,0,build/gates_full7/server_harden.run.log
auth_throttle,16,0,0,0,build/gates_full7/auth_throttle.run.log
net_fuzz,39,0,0,0,build/gates_full7/net_fuzz.run.log
network_limits,97,0,4,0,build/gates_full7/network_limits.run.log
repl_security,18,0,0,0,build/gates_full7/repl_security.run.log
tls_client,0,0,1,0,build/gates_full7/tls_client.run.log
crypto_kat,155,0,2,0,build/gates_full7/crypto_kat.run.log
crypto_interop,33,0,0,0,build/gates_full7/crypto_interop.run.log
crypto_interop_ext,30,0,0,0,build/gates_full7/crypto_interop_ext.run.log
repl_v3,268,0,0,0,build/gates_full7/repl_v3.run.log
repl_v3_stress,1,0,0,0,build/gates_full7/repl_v3_stress.run.log
```

> `tls_client` satırındaki `skip=1` "kapının tamamı atlandı" anlamındadır; PASS değildir.

---

## SKILL23 §6 / §9 — TLS, Ağ Güvenliği ve Bellek Denetimi Turu (2026-12-17, HEAD `471bc068d3dff42ec4700bb74bd884c05956150b`)

> Yukarıdaki bölümler tarihseldir (gates_full7, 95 kapı). Bu bölüm güncel 112
> kapılı süitin güvenlik kapıları ile yeni çalıştırılan Valgrind/heaptrc
> sonuçlarına aittir.

### 6.1 TLS ve ağ güvenliği kapıları (4 platform)

| Kapı | Win 3.2.4 i386 | Win 3.2.2 i386 | Win64 3.2.2 | WSL 3.2.2 x86_64 |
|---|---|---|---|---|
| `tls_client` | 10 PASS / 0 FAIL | 10/0 | 10/0 | 10/0 |
| `repl_tls` | 12 PASS / 0 FAIL | 12/0 | 12/0 | 12/0 |
| `repl_security` | 18 PASS / 0 FAIL | 18/0 | 18/0 | 18/0 (1 NOTRUN) |
| `repl_v3` | 268 PASS / 0 FAIL | 268/0 | 268/0 | 270/0 |
| `repl_v3_stress` | PASS | PASS | PASS | PASS |
| `network_limits` | 111 PASS / 0 FAIL | 111/0 | 111/0 | 111/0 |
| `pg_portal_stream` | 35 PASS / 0 FAIL | 35/0 | 35/0 | 35/0 |
| `pg_msg_nul` | 10 PASS / 0 FAIL | 10/0 | 10/0 | 10/0 |
| `pg_cancel` | 31 PASS / 0 FAIL | 31/0 | 31/0 | 31/0 |
| `fixtures_openssl` | PASS | PASS | PASS | **SKIP** (VDB_CRYPTO_DLL yok) |
| `selftest_openssl` | PASS | PASS | PASS | **SKIP** (VDB_CRYPTO_DLL yok) |
| `crypto_interop` | 33 PASS / 0 FAIL | 33/0 | 33/0 | 33/0 |
| `crypto_interop_ext` | 30 PASS / 0 FAIL | 30/0 | 30/0 | 30/0 |
| `interop_external` | 36 PASS / 0 FAIL | 36/0 | 36/0 | **SKIP** (pyarrow yok) |
| `interop_format` | 27 PASS / 0 FAIL | 27/0 | 27/0 | 27/0 |
| `pg_client_matrix` | **SKIP** | **SKIP** | **SKIP** | **SKIP** |

- Windows'ta OpenSSL fixture/selftest kapıları gerçek DLL ile (Win64: Git x64
  `libcrypto-3-x64.dll`/`libssl-3-x64.dll`; i386: VMware `libcrypto-3.dll`/
  `libssl-3.dll`) PASS'tir; WSL'de `VDB_CRYPTO_DLL` tanımlanmadığı için bu iki
  kapı SKIP'tir ve PASS sayılmadı.
- TLS kapıları (istemci el sıkışması, sertifika doğrulama reddi, repl TLS) ve
  repl güvenlik matrisi dört platformda da PASS'tir. Bu, **kendi test
  harness'ımıza** karşı doğrulamadır; harici/üretim PKI'sına karşı saha testi
  yapılmadı.
- `pg_client_matrix` dört platformda da SKIP: gerçek PostgreSQL istemcisi
  (`psql`/`libpq`) yok. Wire protokolü telemetrisi 15 OK / 0 FAIL / 1 SKIP
  raporladı; kapı `1 PASS, 0 FAIL, 6 SKIP`. **PASS sayılmadı**; ayrıntı
  `SQL_CORRECTNESS_REPORT.md` §9.1.
- `sql_differential`: 33 PASS, 0 FAIL, `pg=not-run` (canlı PG bacağı NOT-RUN).

---

## SKILL23 §6 — Bellek Güvenliği: WSL Valgrind Memcheck + FPC heaptrc (2026-12-17, HEAD `9b731aab852ae2dac3e314cbe1ff91d4e448e9aa`)

> Yukarıdaki güvenlik bölümleri tarihsel kayıttır. Bu bölüm SKILL23 §6 bellek
> denetimi sonuçlarını verir; araçlar WSL Ubuntu 22.04 (x86_64) üzerinde koştu,
> Windows'ta Valgrind yoktur.

### 6.1 Valgrind Memcheck (11 hedef)

Komut: `wsl -d Ubuntu-22.04 -- bash /mnt/d/veritabani/build/s9/wsl_valgrind2.sh`
(FPC 3.2.2 `linux-x86_64`, `-MObjFPC -Scghi -O1 -g -l -vewnhibq`,
`valgrind --leak-check=full --show-leak-kinds=definite --errors-for-leak-kinds=definite
--error-exitcode=99 --trace-children=yes`). Loglar: `build/s9/valgrind2/<hedef>/valgrind.log`.

| Hedef | Test | İlk koşu (HEAD `471bc06`) | Düzeltme sonrası (HEAD `9b731aa`) |
|---|---|---|---|
| `btree_diff` | B+Tree managed-string differential | rc=0, 0 hata | rc=0, 0 hata, 0 definitely lost |
| `btree_disk` | Disk B+Tree | rc=0, 0 hata | rc=0, 0 hata, 0 definitely lost |
| `disk_index` | Disk indeks entegrasyon (`dji`, 50 PASS) | **rc=99, 2 hata** (1 context: `VDbPageEngine.pas:1162` başlatılmamış değer) | **rc=0, 0 hata, 0 definitely lost** |
| `backup_restore` | Yedek/geri yükleme | rc=0, 0 hata | rc=0, 0 hata, 0 definitely lost |
| `wal_matrix` | WAL çökme matrisi | rc=0, 0 hata | rc=0, 0 hata, 0 definitely lost |
| `page_corrupt` | Sayfa bozulma | rc=0, 0 hata | rc=0, 0 hata, 0 definitely lost |
| `events_delivered` | Olay teslimat/ACK | rc=0, 0 hata | rc=0, 0 hata, 0 definitely lost |
| `repl_security` | Replikasyon güvenlik | rc=0, 0 hata | rc=0, 0 hata, 0 definitely lost |
| `repl_v3` | Mantıksal replikasyon v3 (270 PASS) | rc=0, 0 hata | rc=0, 0 hata, 0 definitely lost |
| `oom` | OOM enjeksiyonu (9 PASS, 0 FAIL) | **rc=99, 1 hata** (`VDbPageEngine.pas:1162`) | **rc=0, 0 hata, 0 definitely lost** |
| `close_path` | Kapanış yolları | rc=0, 0 hata | rc=0, 0 hata, 0 definitely lost |

Not: `repl_v3` koşusu Valgrind altında ilk başta 3 FAIL vermişti (`h5`, `i9`, `i11`
"bağlantı oluşturulamadı"); nedeni testin önceki koşudan kalan `build/repl_v3/...`
çalışma dizinidir. `wsl_valgrind2.sh` her koşuda `$d/build` dizinini temizleyecek
şekilde güncellendi; sonraki koşuda `repl_v3` 270 PASS, 0 FAIL, 0 Valgrind hatası.
Bu Valgrind sayısal sonucu değil, koşu düzeni kalıntısıydı.

### 6.2 Bulunan gerçek hata ve düzeltme (commit `9b731aa`)

`TVdbPageEngine.Close` (`VDbPageEngine.pas:1098`): `closeOk: Boolean` yerel
değişkeni yalnız `if not ReadOnly` dalında atanıyordu. Salt-okunur oturumun
kapanışında satır 1162 (`FStore.DropGenOnClose := FDropGenOnClose and closeOk`)
başlatılmamış değeri okuyordu (Valgrind: "Conditional jump or move depends on
uninitialised value(s)"). Etkisi: RO kapanışta `.gen` silinip silinmeyeceği
rastgeleliğe bağlıydı. Düzeltme: fonksiyon başında `closeOk := False;`. RO
oturum checkpoint yapmadığı için yan dosyalara dokunulmaz (`DropGenOnClose`
False kalır). Düzeltme sonrası 11 Valgrind hedefi de rc=0, 0 hata, 0 definitely
lost.

### 6.3 FPC heaptrc (`-gh`, 12 hedef)

Komut: `wsl -d Ubuntu-22.04 -- bash /mnt/d/veritabani/build/s9/wsl_heaptrc.sh`
(FPC 3.2.2 `linux-x86_64`, ek `-gh`). Loglar: `build/s9/heaptrc/<hedef>/run.log`.

| Hedef | Test sonucu | unfreed blok (bayt) | Değerlendirme |
|---|---|---|---|
| `btree_diff` | PASS | 0 (0) | temiz |
| `btree_disk` | PASS | 0 (0) | temiz |
| `disk_index` | 50 PASS, 0 FAIL | 162 (2.174.778) | test programı oturumları kapatmadan çıkıyor (heap dump; `ReadPageCached`/disk indeks önbelleği) — test sonlandırma düzeni; Valgrind'de `definitely lost: 0` |
| `backup_restore` | PASS | 0 (0) | temiz |
| `wal_crash` | 41 passed, 0 failed | 5 (431) | testin `T12_DBIDMISMATCH` kalıntı dizeleri (test çerçevesi) |
| `page_corrupt` | PASS | 0 (0) | temiz |
| `events_delivered` | 81 PASS, 0 FAIL | 10 (290) | testin `LOADCORE`/`ACK` oturum nesneleri kapanışta serbest değil (test sonda kapatmıyor); Valgrind 0 hata |
| `repl_security` | 18 PASS, 0 FAIL, 1 NOTRUN | 0 (0) | temiz |
| `repl_v3` | 270 PASS, 0 FAIL | 3 (192) / 3 (192) / 18 (1232) (3 çocuk süreç) | `VDBReplPump` çocuk süreç çıkışındaki `Format` tamponları (test çerçevesi; Valgrind 0 hata) |
| `oom` | **7 PASS, 2 FAIL** (OM2/OM4: enjeksiyon=0/8) | 609 (1.219.664) | **yapılandırma çatışması:** `-gh` heaptrc kendi memory manager'ını kurar; `VDbMM.Install` `IsMemoryManagerSet` ise çıkmaz → OOM enjeksiyonu devre dışı kalır. Düz `-gh`'siz koşuda (kapı) `oom` 9 PASS/0 FAIL; Valgrind altında da 9 PASS/0 FAIL. FAIL yutulmadı, neden belgelendi |
| `close_path` | 0 hata | 0 (0) | temiz |
| `stream_mem_probe` | 9 PASS, 0 FAIL | 51062 (20.340.659) | probe testi fazlardan sonra kapanışta serbest bırakılmayan sayfa çerçeveleri (`OnSpill`→`LoadFrame`); Valgrind `definitely lost: 0`, P5 plato testi PASS (6× satırda bellek artışı <8 MiB) |

Özet: heaptrc'de 5 hedef 0 unfreed; kalanların bir kısmı test programlarının son
oturumu kapatmamasından (Valgrind'de eşdeğerleri `definitely lost: 0`), `oom`
hedefi ise heaptrc'nin MM'i ile `VDbMM` enjeksiyonunun uyumsuzluğundan kaynaklanır.
Bunlar üretim bellek güvenliği kusuru olarak değerlendirilmedi; ancak Valgrind
hata çıktısı veren iki gerçek kusur (`closeOk`) düzeltildi.

### 6.4 Dürüst sınırlar

- Valgrind yalnız Linux x86_64'te ve 11 seçilmiş hedefte koştu; Windows i386/Win64
  için Valgrind yoktur; ASan yoktur.
- heaptrc sonuçları test programlarının süreç çıkışına aittir; test bitiminde
  kapatılmayan oturum nesneleri "unfreed" görünebilir (test çerçevesi).
- `oom` hedefi `-gh` altında enjeksiyon yapamamıştır; bu nedenle `oom` memory
  check kapsamı Valgrind ve kapı koşusuyla sınırlıdır.
