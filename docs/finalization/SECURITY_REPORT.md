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
