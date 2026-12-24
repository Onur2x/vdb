#!/bin/sh
# run_gates.sh - VDB V3 kalici test kapilarini derler ve kosar.
#
# Kullanim:
#   ./tests/run_gates.sh [IS_DIZINI]
#
# IS_DIZINI verilmezse <repo>/build/gates kullanilir. Betik saf `fpc`
# kullanir (Lazarus IDE gerekmez) ve Linux/macOS ile Windows Git Bash'te
# ayni sekilde calisir.
#
# Ortam degiskenleri (hepsi istege bagli):
#   FPC             fpc yolu (varsayilan: PATH'teki `fpc`)
#   VDB_CRYPTO_DLL  OpenSSL libcrypto tam yolu (openssl kapilari icin)
#   VDB_SSL_DLL     OpenSSL libssl tam yolu (TLS kapisi icin)
#   VDB_TLS_FIXTURES  TLS fixture dizini (varsayilan: tests/tls_fixtures)
#
# Cikis kodu: 0 = tum kosan kapilar gecti, 1 = en az bir kapi basarisiz.

set -u

ROOT=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
WORK=${1:-"$ROOT/build/gates"}
# WORK goreli verilirse mutlak yola cevir. integrity_check kapisi vdbcheck
# yolunu alt surece arguman olarak verir; alt surec kendi calisma dizinine
# gectigi icin goreli yol bulunamaz (EProcess: Executable not found).
case "$WORK" in
  /*|[A-Za-z]:[\\/]*) ;;
  *) WORK="$ROOT/$WORK" ;;
esac
FPC=${FPC:-fpc}
# SKILL23 §5: hedef platform (orn. Win64 ppcx64 / Windows FPC 3.2.2) icin
# ek derleyici bayraklari. Bos birakilirsa davranis degismez.
FPC_FLAGS=${FPC_FLAGS:-}
# SKILL13 §8: kullanicinin OpenSSL DLL'i, betik onu temizlemeden ONCE
# saklanir. Asagida `unset VDB_CRYPTO_DLL` yapiliyor (yerlesik kripto
# kapilari kullanici ortamindan etkilenmesin); OpenSSL asamasi bu saklanan
# degeri geri koyar. Aksi halde `-n "${VDB_CRYPTO_DLL:-}"` HER ZAMAN bos
# olur ve OpenSSL kapilari sessizce SKIP edilirdi.
VDB_USER_CRYPTO_DLL=${VDB_CRYPTO_DLL:-}
VDB_USER_SSL_DLL=${VDB_SSL_DLL:-}

EXE=""
NATIVE_PATH=0
case "$(uname -s 2>/dev/null || echo unknown)" in
  MINGW*|MSYS*|CYGWIN*)
    EXE=".exe"
    # Git Bash/MSYS kabugu POSIX yolu verir (/d/repo); derleyici ise
    # native Windows ikilisidir ve /d/repo'yu surucu-goreli \d\repo sanar
    # ("Path does not exist"). fpc'ye verilen yollari cygpath ile cevir.
    if command -v cygpath >/dev/null 2>&1; then
      NATIVE_PATH=1
    fi
    ;;
esac

# npath: kabuk islemleri icin POSIX, fpc argumanlari icin native yol.
npath() {
  if [ "$NATIVE_PATH" -eq 1 ]; then
    cygpath -w -- "$1"
  else
    printf '%s' "$1"
  fi
}

mkdir -p "$WORK"
FAILED=0
RUN=0

build_gate() {
  name=$1
  src=$2
  extra=${3:-}
  out="$WORK/$name"
  mkdir -p "$out/lib"
  log="$WORK/$name.build.log"
  if "$FPC" -MObjFPC -Scghi -O1 -g -l -vewnhibq $FPC_FLAGS $extra \
      "-Fu$(npath "$ROOT")" "-FU$(npath "$out/lib")" "-FE$(npath "$out")" \
      "$(npath "$src")" >"$log" 2>&1; then
    echo "BUILD OK   $name"
    return 0
  fi
  echo "BUILD FAIL $name"
  tail -n 25 "$log"
  FAILED=1
  return 1
}

# run_gate <etiket> <kapi_dizini> <exe_adi> [argumanlar...]
run_gate() {
  label=$1
  dir=$2
  exe=$3
  shift 3
  if [ ! -f "$dir/$exe$EXE" ]; then
    echo "MISSING    $label ($dir/$exe$EXE)"
    FAILED=1
    return
  fi
  RUN=$((RUN + 1))
  log="$WORK/$label.run.log"
  ( cd "$dir" && "./$exe$EXE" "$@" ) >"$log" 2>&1
  rc=$?
  last=$(tail -n 1 "$log")
  if [ "$rc" -eq 0 ]; then
    echo "PASS       $label | $last"
  elif [ "$rc" -eq 77 ]; then
    echo "SKIP       $label | $last"
    RUN=$((RUN - 1))
  else
    echo "FAIL       $label (exit $rc) | $last"
    tail -n 20 "$log"
    FAILED=1
  fi
}

skip_gate() {
  echo "SKIP       $1 ($2)"
}

# --- derleme ---------------------------------------------------------
# crypto_fixtures fixture'lari exe'nin yaninda arar; bu yuzden o kapi
# kaynak dizinine derlenir, digerleri $WORK altina.
FI=$ROOT/tests/crypto_fixtures
# Eski ikili kalmis olabilir; bayat exe "PASS" yanilsamasi uretir.
rm -f "$FI/gen_fixtures$EXE" "$FI/gen_fixtures"
# Farkli bir derleyici/platform (Win i386 / WSL / Win64) ayni lib dizinine
# unit birakirsa "Illegal COFF Magic" / "Can't open object file" alinir.
# Unit'ler her kosuda bu derleyici icin bastan uretilir.
rm -rf "$FI/lib"
# Temiz checkout'ta lib dizini YOKTUR; fpc -FU hedefini kendisi yaratmaz.
# (CI'da tam bu yuzden "BUILD FAIL crypto_fixtures" alindi.)
mkdir -p "$FI/lib"
if "$FPC" -MObjFPC -Scghi -O1 -g -l -vewnhibq $FPC_FLAGS \
    "-Fu$(npath "$ROOT")" "-FU$(npath "$FI/lib")" "-FE$(npath "$FI")" \
    "$(npath "$FI/gen_fixtures.lpr")" \
    >"$WORK/gen_fixtures.build.log" 2>&1; then
  echo "BUILD OK   crypto_fixtures"
else
  echo "BUILD FAIL crypto_fixtures"
  tail -n 25 "$WORK/gen_fixtures.build.log"
  FAILED=1
fi

build_gate sql_stubs     "$ROOT/tests/sql_stubs/sql_stubs.lpr"
build_gate sql_matrix    "$ROOT/tests/sql_matrix/sql_matrix.lpr"
build_gate sql_fuzz      "$ROOT/tests/sql_fuzz/sql_fuzz.lpr"
build_gate sql_differential "$ROOT/tests/sql_differential/sql_differential.lpr"
build_gate crypto_core   "$ROOT/tests/crypto_core/core_smoke.lpr"
build_gate crypto_base64 "$ROOT/tests/crypto_base64/base64_runner.lpr"
build_gate crypto_selftest "$ROOT/tests/crypto_selftest/selftest_runner.lpr"
build_gate crypto_kat    "$ROOT/tests/crypto_kat/kat_runner.lpr"
build_gate wal_crash     "$ROOT/tests/wal_crash/wal_crash_matrix.lpr"
build_gate kv_wal        "$ROOT/tests/wal_crash/kv_wal_matrix.lpr"
build_gate backup_restore "$ROOT/tests/backup_restore/backup_restore.lpr"
build_gate incremental_trunk "$ROOT/tests/incremental_trunk/incremental_trunk.lpr"
build_gate page_integrity "$ROOT/tests/page_integrity/page_integrity.lpr"
build_gate btree_integrity "$ROOT/tests/btree_integrity/btree_integrity.lpr"
build_gate index_rollback "$ROOT/tests/index_rollback/index_rollback.lpr"
build_gate pk_index_agg   "$ROOT/tests/pk_index_agg/pk_index_agg.lpr"
build_gate subquery_in     "$ROOT/tests/subquery_in/subquery_in.lpr"
build_gate write_path      "$ROOT/tests/write_path/write_path.lpr"
build_gate bulk_insert     "$ROOT/tests/bulk_insert/bulk_insert.lpr"
build_gate multi_idx_cmp   "$ROOT/tests/multi_idx_cmp/multi_idx_cmp.lpr"
# SKILL22 P6-devam: B+tree tek gecis DeleteEntry sozlesmesi + VDbIdxCmp
# kanonik tamsayi hizli yolu + toplu UPDATE/ROLLBACK indeks dogrulugu.
# NOT: bu makinede `bulk_update_idx.exe` adi "Permission denied" verebildigi
# icin cikti adi `bui` olarak sabitlenir.
build_gate bulk_update_idx "$ROOT/tests/bulk_update_idx/bulk_update_idx.lpr" "-obui$EXE"
# SKILL23 §1: B+Tree managed-string deterministik rastgele differential
# (referans sirali liste; MaxKeys 4/8/96; DeleteEntry out E sozlesmesi).
build_gate btree_diff    "$ROOT/tests/btree_diff/btree_diff.lpr"
build_gate close_path      "$ROOT/tests/close_path/close_path.lpr"

# SKILL22 (P4): cok satirli UPDATE yolu. BULK_MIN=512 uzerindeki kumeler
# commit aninda TEK toplu yeniden insa ile uygulanir; kapi indeks/heap
# tutarliligini, rollback'i, UNIQUE cakismasini ve iki oturum kaliciligini
# 55 kontrolle dogrular. NOT: exe adi `update...` ile baslayamaz (Windows'ta
# "Permission denied"), bu yuzden kaynak `upd_path.lpr`.
build_gate update_path      "$ROOT/tests/update_path/upd_path.lpr"

# SKILL22 (P5): yabanci commit sonrasi oturum ici bellek indeksinin bayat
# kalmasi. A oturumu indeksi isitir; B oturumu TEK SATIRLIK ya da TOPLU bir
# UPDATE yapip commit eder. Eski kodda A'nin indeksli okumasi eski sinifi
# DONDURMAYA DEVAM EDIYORDU (indeks 600, heap 599) ve yeni sinifi hic
# gormuyordu (indeks 0, heap 1): sessiz eksik/fazla satir. Kapi AYNI oturumda
# indeks == heap esitligini, sinif toplamini, kendi commit'i sonrasi damga
# tazelenmesini ve taze oturumu dogrular. (P4 oncesi kodda da vardi; P4
# yalniz toplu yolu degistirdigi icin hatayi gormedi.)
build_gate stale_idx      "$ROOT/tests/stale_idx/stale_idx.lpr"

# SKILL22 (P7): akisli SELECT imleci (result_stream) erken durus. Eski kodda
# NextChunk her parca icin tum heap sayfalarini yeniden tariyordu (1M satirda
# ~351 s); duzeltme callback False donunce ScanAllRawPaged dongusunu kirar.
# Kapi ilk parcada erisilen sayfa sayisini (cache hit+miss) dosya sayfa
# sayisina gore sinirlar; eski kodda ~2x dosya sayfasi, yeni kodda <1/3.
build_gate result_stream "$ROOT/tests/result_stream/result_stream.lpr"

# SKILL22 (P1-D/4): akisli JOIN + GROUP BY/aggregate (TryStreamJoin AggMode).
# Eski genel yol 1M birlesik satiri matrise yazip ExecGroupBy'da tekrar WHERE
# degerlendiriyordu; duzeltmede sayaclar satir basina guncellenir. Kapi
# dogruluk odakli (zamanlama esigi yok): INNER/LEFT, WHERE pushdown ve
# pushdown edilemeyen, cok kolonlu GROUP BY, NULL anahtar, HAVING fallback,
# ORDER BY/LIMIT, bos sonuc, GROUP BY'siz aggregate.
build_gate join_stream_agg "$ROOT/tests/join_stream_agg/join_stream_agg.lpr"

build_gate perf_baseline  "$ROOT/tests/perf_baseline/perf_baseline.lpr"
build_gate single_file    "$ROOT/tests/single_file/single_file.lpr"
build_gate region_stream  "$ROOT/tests/region_stream/region_stream.lpr"
build_gate multiproc      "$ROOT/tests/multiproc/multiproc.lpr"
build_gate maint_lock     "$ROOT/tests/maint_lock/maint_lock.lpr"
build_gate pg_portal_stream "$ROOT/tests/pg_portal_stream/pg_portal_stream.lpr"
build_gate serializable_tx "$ROOT/tests/serializable_tx/serializable_tx.lpr"
build_gate pg_msg_nul     "$ROOT/tests/pg_msg_nul/pg_msg_nul.lpr"
build_gate merge_hash     "$ROOT/tests/merge_hash/merge_hash.lpr"
build_gate null_empty      "$ROOT/tests/null_empty/null_empty.lpr"
build_gate crash_points   "$ROOT/tests/crash_points/crash_points.lpr"
build_gate vdbcheck        "$ROOT/vdbcheck.lpr"
build_gate integrity_check "$ROOT/tests/integrity_check/integrity_check.lpr"
build_gate cache_metrics   "$ROOT/tests/cache_metrics/cache_metrics.lpr"
build_gate format_compat   "$ROOT/tests/format_compat/format_compat.lpr"
build_gate portability     "$ROOT/tests/portability/portability.lpr"
build_gate multi_writer    "$ROOT/tests/multi_writer/multi_writer.lpr"
build_gate bench_report    "$ROOT/tests/bench_report/bench_report.lpr"
build_gate sql_features    "$ROOT/tests/sql_features/sql_features.lpr"
build_gate sql_authorization "$ROOT/tests/sql_authorization/sql_authorization.lpr"
build_gate sql_atomicity   "$ROOT/tests/sql_atomicity/sql_atomicity.lpr"
build_gate wal_recovery    "$ROOT/tests/wal_recovery/wal_recovery.lpr"
build_gate wal_db_id       "$ROOT/tests/wal_db_id/wal_db_id.lpr"
build_gate freelist        "$ROOT/tests/freelist/freelist.lpr"

# SKILL9 (Fix 9n): bayat WAL imaji temiz cercevenin uzerine yazilamaz.
# Sayfa LSN'i monotondur: kucuk LSN'li gelen imaj atilir. Kapi hizli
# (milisaniye) ve deterministiktir; olculen 36 satirlik sessiz kaybin
# sayfa duzeyindeki mekanizmasini kilitler.
build_gate stale_image_guard "$ROOT/tests/stale_image_guard/stale_image_guard.lpr"

# R-01 (SKILL12 incelemesi): replikasyon TCP kimlik dogrulamasi. Kapi
# negatif kontrol olarak yazildi: sir kanitlanmadan WAL alinamamali,
# dinleme loopback ile sinirli olmali, dogru sirla akis calismali.
# -dREPL_AUTH, sir protokolunu (v2 challenge/HMAC) kosan kontrolleri
# derlemeye dahil eder; tanimsizken o kontroller NOTRUN olur.
build_gate repl_security "$ROOT/tests/repl_security/repl_security.lpr" "-dREPL_AUTH"

# SKILL10 (F17): checkpoint'in WAL tarama tabani oturum gorunumu (ViewLsn)
# degil, ana dosyaya kalicilastirilmis checkpoint siniridir. Kapi ayni
# surecte iki backend, ayri OS sureci, arka arkaya checkpoint ve bos WAL
# varyantlarini kosar; A'nin CANLI gorunumu + taze RO + reopen ayni kumeyi
# gormelidir. Yalniz reopen dogru diye PASS verilmez.
build_gate checkpoint_view_consistency "$ROOT/tests/checkpoint_view_consistency/checkpoint_view_consistency.lpr"

# SKILL11 (1): basarisiz DELETE sonrasi kismi degisiklik kalmamali; oturum,
# taze RO ve reopen AYNI anahtar kumesini gormeli; ayni PK ile INSERT
# duplicate PK vermemeli. Ariza noktalari test kancalariyla DETERMINISTIK
# uretilir (yarim ApplyBatch ve "uygulandi ama commit edilemedi"). 1000
# dongu; yalniz COUNT degil anahtar kumeleri karsilastirilir.
build_gate failed_delete_consistency "$ROOT/tests/failed_delete_consistency/failed_delete_consistency.lpr"

# SKILL23 soak900f T10: LoadSchema 60 deneme (2 ms) sonunda GECICI 'mesgul'
# hatasini yutup yanlis 'sema katalogu okunamadi' (ecSchemaCorrupt) firlatiyordu.
# Ayri surec tam yazma kilidini >120 ms tutarken acik (busy=0) oturumun
# sema okumasi ORIGINAL mesgul hatasini korumali; kilit birakilinca acilmali.
build_gate schema_busy_retry "$ROOT/tests/schema_busy_retry/schema_busy_retry.lpr"

# SKILL11 (2): yazar rezervasyonu canliligi. Iki yazilabilir oturum ayni
# dosyaya yazarken `.gen` yarisinda kilitlenme/sinirsiz retry olmamali;
# busy/lock reddi gercek tx/corruption/IO hatasindan AYRILIR. Beklemesiz
# (ABusyMs=0) ve bekleyen (1500 ms) iki mod; 1000 + 200 dongu; P50/P95/P99.
build_gate writer_reservation_liveness "$ROOT/tests/writer_reservation_liveness/writer_reservation_liveness.lpr"

# SKILL9 (Fix 9bc): "oturum bosta iken hicbir kilit yoktur" kurali. Kilit
# kapisinin derinlik/yigin uyusmazligi, bosta paylasimli byte-range kilit
# birakip cok yazarli acliga (211 s, 0 satir) yol aciyordu. Kapi tek backend
# uzerinde iki parcacikla ic ice ifadeler kosar ve is bittikten sonra hem OS
# yoklamasiyla hem kilit defteriyle kilit kalmadigini dogrular.
build_gate gate_idle_lock "$ROOT/tests/gate_idle_lock/gate_idle_lock.lpr"

# R-40: AcquireDataWrite kilit yukseltmesi mesgulde dusunce paylasimli
# kilidi geri almali. Kapi, ikinci bir handle'in paylasimli kilidiyle
# yukseltmeyi deterministik olarak bloklar; hata sonrasi taze handle'in
# TAM kilit alamamasini (ve ReleaseRead sonrasi alabilmesini) olcer.
build_gate lock_upgrade_fail "$ROOT/tests/lock_upgrade_fail/lock_upgrade_fail.lpr"

# R-41: ReleaseWrite/ReleaseDataWrite paylasimli kilidi geri alirken sabit
# 5000 ms bekleyip hatayi yutuyordu. Kapi, tam kilidi kapanla alip FBusyMs=200
# ile geri alma denemesini deterministik olarak basarisiz kilar; istisna,
# FBusyMs siniri, defter tutarliligi ve sizan kilit olmamasi olculur.
build_gate lock_release_fail "$ROOT/tests/lock_release_fail/lock_release_fail.lpr"

# R-42: AcquireWrite yukseltme kurtarma dali, ReleaseReadForUpgrade'in
# FReadDepth'u sifirlamasi yuzunden olu koddur. Kapi, basarisiz yukseltme ve
# rezervasyon hatasi sonrasi okuma kapsaminin (rd=1) ve paylasimli kilidin
# korundugunu, basarili yazma sonrasi da paylasimli kilide donuldugunu olcer.
build_gate read_scope_upgrade "$ROOT/tests/read_scope_upgrade/read_scope_upgrade.lpr"
# R-51: paylasimli kilit geri alinamazsa okuma derinligi 0'a cekilip acik
# hata verilmeli; kapsam kilitsiz acik kalmamali.
build_gate read_depth_restore "$ROOT/tests/read_depth_restore/read_depth_restore.lpr"

# R-52: on-okuma iscisi ayri ve kilitsiz handle ile okur; imaj butunluk
# denetiminden gecmeli. Yanlis sayfa imaji onbellege alinmamali.
build_gate prefetch_integrity "$ROOT/tests/prefetch_integrity/prefetch_integrity.lpr"
# R-48: InstallPage sayfa sayisini GrowTo basarili olduktan SONRA yayinlamali;
# aksi halde basarisiz buyume FPageCount'u kirlitip depoyu kapatilamaz birakir.
build_gate install_page_count "$ROOT/tests/install_page_count/install_page_count.lpr"

# R-45: `.gen` paylasim defterinin kilidi tembel (kosulsuz InitCriticalSection)
# kuruluyordu; iki thread ayni anda cagirirsa cift init olabilirdi. Kapi, kilit
# durumunu hicbir depo acilmadan program basinda olcer.
build_gate genref_init "$ROOT/tests/genref_init/genref_init.lpr"
# R-46: ayni LSN'de meta basligi hem okuma (LoadMeta) hem yazma (SaveMeta)
# yonunde sayfa sayisini geri dusurebiliyordu (canli sayfa yeniden tahsisi).
# Kapi iki yonu de deterministik olarak olcer.
build_gate meta_adopt "$ROOT/tests/meta_adopt/meta_adopt.lpr"

# R-43: FHoldDepth sahiplik bilmiyordu; rezervasyonu tutan thread disindaki
# thread'ler de "kilit gerekmez" kisa yolundan gecip paylasimli kilidi
# almiyordu. Kapi, ayri thread rezervasyon tutarken ana thread'in okuma
# yaptigini ve taze bir handle'in TAM kilit alamadigini olcer.
build_gate read_hold_owner "$ROOT/tests/read_hold_owner/read_hold_owner.lpr"

# R-44: AcquireDataWrite tam kilitten sonra dosya kimligini denetlemiyordu;
# yol baska dosyaya bakarken (tasinmis/unlink edilmis inode) yazim sessizce
# eski inode'a gidiyordu. Kapi, Unix'te dosya tasinip ayni yola yeni inode
# konunca AcquireDataWrite'in fail-closed hata verdigini olcer.
build_gate datawrite_identity "$ROOT/tests/datawrite_identity/datawrite_identity.lpr"
# R-49: Close flush hata yolunda `.gen` silinmemeli (POSIX unlink -> nesil bolunmesi).
build_gate close_gen_delete "$ROOT/tests/close_gen_delete/close_gen_delete.lpr"
# R-50: yedek kopyalari (tam/artimli/taban) capraz-surec kilidi tutmadan
# okuyordu; es zamanli commit yarim imaj uretebiliyordu. Kapi, kopya surerken
# baska surecin tam kilidi alamadigini ve tam kilit varken kopyanin
# reddedildigini olcer.
build_gate copy_read_lock   "$ROOT/tests/copy_read_lock/copy_read_lock.lpr"
build_gate limits          "$ROOT/tests/limits/limits_gate.lpr"
build_gate sql_memory      "$ROOT/tests/sql_memory/sql_memory.lpr"
build_gate cache_pressure  "$ROOT/tests/cache_pressure/cache_pressure.lpr"
build_gate page_corrupt    "$ROOT/tests/page_corrupt/page_corrupt.lpr"
build_gate server_failure  "$ROOT/tests/server_failure/server_failure.lpr"
build_gate server_harden "$ROOT/tests/server_harden/server_harden.lpr"
build_gate auth_throttle "$ROOT/tests/server_harden/auth_throttle.lpr"
build_gate disk_full      "$ROOT/tests/disk_full/disk_full.lpr"
build_gate txn_limit      "$ROOT/tests/txn_limit/txn_limit.lpr"
build_gate oom            "$ROOT/tests/oom/oom.lpr"
build_gate btree_scale    "$ROOT/tests/btree_scale/btree_scale.lpr"
build_gate wal_limit      "$ROOT/tests/wal_limit/wal_limit.lpr"
build_gate net_fuzz       "$ROOT/tests/net_fuzz/net_fuzz.lpr"
build_gate network_limits "$ROOT/tests/network_limits/network_limits.lpr"
build_gate pg_cancel      "$ROOT/tests/pg_cancel/pg_cancel.lpr"
build_gate btree_disk     "$ROOT/tests/btree_disk/btree_disk.lpr"
build_gate sql_scale      "$ROOT/tests/sql_scale/sql_scale.lpr"
build_gate sql_index_scale "$ROOT/tests/sql_index_scale/sql_index_scale.lpr"
build_gate soak          "$ROOT/tests/soak/soak.lpr"
build_gate tls_client    "$ROOT/tests/tls_client/tls_client_gate.lpr"
# SKILL23 §3: TCP replikasyonunda TLS kalici kapisi (OpenSSL yoksa 77 SKIP).
build_gate repl_tls      "$ROOT/tests/repl_tls/repl_tls.lpr"
build_gate interop_format "$ROOT/tests/interop_format/interop_format.lpr"
build_gate interop_external "$ROOT/tests/interop_external/interop_external.lpr"
build_gate crypto_interop "$ROOT/tests/crypto_interop/crypto_interop.lpr"
build_gate crypto_interop_ext "$ROOT/tests/crypto_interop_ext/crypto_interop_ext.lpr"
build_gate bench_sqlite  "$ROOT/tests/bench_sqlite/bench_sqlite.lpr"

# SKILL12: kalici disk indeksi kapilari (entegrasyon, cokme matrisi, olcek).
build_gate disk_index_integration "$ROOT/tests/disk_index_integration/dji.lpr"
build_gate disk_index_crash "$ROOT/tests/disk_index_crash/dixcrash.lpr"
build_gate disk_index_scale "$ROOT/tests/disk_index_scale/dixscale.lpr"

# SKILL11: dis siralama (spill) cekirdegi + davranis kapisi.
build_gate spill_core "$ROOT/tests/spill_core/spill_core.lpr"
build_gate stream_spill "$ROOT/tests/stream_spill/stream_spill.lpr"

# SKILL13: V3 mantiksal replikasyon veri guvenligi. ChangeLog kimlik
# dogrulamali sifreleme (AES-256-CTR + HMAC-SHA256), tasima v2 nonce+HMAC,
# epoch fencing, OS surec kilidi, atomik slot/taban degistirme, standby
# yazma yasagi ve cokme/kurtarma. Gruplar A-G; negatif kapilar (bosluk,
# eski devir, bozuk CRC, bit-flip, yanlis anahtar) veri kabul etmemelidir.
build_gate repl_v3 "$ROOT/tests/repl_v3/repl_v3.lpr"

# SKILL16 §5: replikasyon stres programi artik kalici kapida. Kisa
# deterministik `gate` modu (12 dongu + 4 es zamanli PUMP) kosar; uzun
# `duration` soak'i BURADA kosmaz, ayri komutla calistirilir.
build_gate repl_v3_stress "$ROOT/tests/repl_v3/repl_v3_stress.lpr"

# SKILL16 §6 + SK20: olay/job es zamanlilik, cokme kurtarma ve sifreleme paketi.
# 19 senaryo, 122 kontrol: iki thread/surec PUBLISH, iki surec POLL, kill,
# bozuk dosya/.bak, sifreli CANARY, yanlis anahtar, es zamanli Add/RunDue,
# yazim hatasi fail-closed, SQL yuzeyi, sifreli migration, kilit kaydinin
# thread duzeyi (T17), bagimsiz yazimda taze yukleme (T18) ve
# MIGRATE EVENTS uretim yuzeyi (T19).
build_gate events_jobs_concurrency "$ROOT/tests/events_jobs_concurrency/ejc.lpr"

# SKILL21 §1: olay teslimat garantisi. POLL imleci ACK gelene kadar ilerlemez;
# ACK EVENTS idempotenttir, lease dolunca yeniden teslim edilir, surec olumu
# acik teslimati diskten kurtarir. 56 kontrol (D1..D13).
build_gate events_delivery_migration "$ROOT/tests/events_delivery_migration/edm.lpr"
build_gate events_delivered "$ROOT/tests/events_delivered/events_delivered.lpr"

# SKILL14: kesin DECIMAL/NUMERIC. Cekirdek kutuphane kendi kendini dogrular;
# decimal_numeric motorun tam yolunu (tip, aritmetik, karsilastirma, kumeleme,
# kalicilik, Arrow/Parquet gidis-donus) kapsar.
build_gate decimal_core "$ROOT/tests/decimal_core/decimal_core.lpr"
build_gate decimal_numeric "$ROOT/tests/decimal_numeric/decimal_numeric.lpr"

# SKILL17: gercekci olcek kosusu ve SQLite karsilastirmasi. Kapida iki boyut
# (5.000 / 100.000) yazilir, okunur, guncellenir, silinir, yedeklenip geri
# yuklenir; iki motorun 13 kontrol toplami karsilastirilir. Python sqlite3
# (stdlib) yoksa kapi 77 ile SKIP verir ve PASS sayilmaz.
build_gate bench_scale "$ROOT/tests/bench_scale/bench_scale.lpr"
# SKILL29 §8: 1M olcek + ariza enjeksiyonu yeni kapilari.
build_gate s29_scale    "$ROOT/tests/s29_scale_durability/s29_scale.lpr"
build_gate s29_faults   "$ROOT/tests/s29_faults/s29_faults.lpr"

# SKILL17: gercek PostgreSQL istemci matrisi (psql, libpq, psycopg, JDBC,
# Npgsql) + saf Python protokol bacagi. Makinede GERCEK istemci yoksa kapi
# 77 ile SKIP verir (PASS sayilmaz) ve gerekceyi SKIP_REASON.txt'e yazar;
# wire bacagi kosturulur ama uyumluluk kaniti sayilmaz.
build_gate pg_client_matrix "$ROOT/tests/pg_client_matrix/pg_client_matrix.lpr"

# --- kosum -----------------------------------------------------------
unset VDB_CRYPTO_PROVIDER 2>/dev/null || true
unset VDB_CRYPTO_DLL 2>/dev/null || true
unset VDB_SSL_DLL 2>/dev/null || true

run_gate sql_stubs      "$WORK/sql_stubs"      sql_stubs
run_gate sql_matrix     "$WORK/sql_matrix"     sql_matrix
run_gate sql_fuzz       "$WORK/sql_fuzz"       sql_fuzz
run_gate sql_differential "$WORK/sql_differential" sql_differential \
  "$(npath "$ROOT/tests/sql_differential/corpus.txt")"
run_gate crypto_core    "$WORK/crypto_core"    core_smoke
run_gate crypto_base64  "$WORK/crypto_base64"  base64_runner
run_gate fixtures_builtin "$FI"                gen_fixtures verify
run_gate crypto_kat     "$WORK/crypto_kat"     kat_runner "$ROOT/tests/crypto_kat/cavp_aes256gcm.txt"
run_gate wal_crash      "$WORK/wal_crash"      wal_crash_matrix
run_gate kv_wal         "$WORK/kv_wal"         kv_wal_matrix
run_gate backup_restore "$WORK/backup_restore" backup_restore
run_gate incremental_trunk "$WORK/incremental_trunk" incremental_trunk
run_gate page_integrity "$WORK/page_integrity" page_integrity
run_gate btree_integrity "$WORK/btree_integrity" btree_integrity
run_gate index_rollback "$WORK/index_rollback" index_rollback
run_gate pk_index_agg   "$WORK/pk_index_agg"   pk_index_agg
run_gate subquery_in     "$WORK/subquery_in"     subquery_in
run_gate write_path      "$WORK/write_path"      write_path
run_gate bulk_insert     "$WORK/bulk_insert"     bulk_insert
run_gate multi_idx_cmp   "$WORK/multi_idx_cmp"   multi_idx_cmp "$(npath "$WORK/multi_idx_cmp")"
run_gate bulk_update_idx "$WORK/bulk_update_idx" bui "$(npath "$WORK/bulk_update_idx/work")"
run_gate btree_diff    "$WORK/btree_diff"    btree_diff
run_gate close_path      "$WORK/close_path"      close_path
run_gate update_path     "$WORK/update_path"     upd_path
run_gate stale_idx       "$WORK/stale_idx"       stale_idx
run_gate result_stream  "$WORK/result_stream"  result_stream
run_gate join_stream_agg "$WORK/join_stream_agg" join_stream_agg
run_gate perf_baseline  "$WORK/perf_baseline"  perf_baseline
run_gate single_file    "$WORK/single_file"    single_file
run_gate region_stream  "$WORK/region_stream"  region_stream
run_gate multiproc      "$WORK/multiproc"      multiproc
run_gate maint_lock     "$WORK/maint_lock"     maint_lock
run_gate pg_portal_stream "$WORK/pg_portal_stream" pg_portal_stream
run_gate serializable_tx "$WORK/serializable_tx" serializable_tx
run_gate pg_msg_nul     "$WORK/pg_msg_nul"     pg_msg_nul
run_gate merge_hash     "$WORK/merge_hash"     merge_hash
run_gate null_empty      "$WORK/null_empty"     null_empty
run_gate crash_points   "$WORK/crash_points"   crash_points
run_gate integrity_check "$WORK/integrity_check" integrity_check \
  "$(npath "$WORK/vdbcheck/vdbcheck$EXE")"
run_gate cache_metrics  "$WORK/cache_metrics"   cache_metrics
run_gate format_compat  "$WORK/format_compat"   format_compat
run_gate portability    "$WORK/portability"     portability
run_gate multi_writer   "$WORK/multi_writer"    multi_writer
run_gate bench_report   "$WORK/bench_report"    bench_report
run_gate sql_features   "$WORK/sql_features"    sql_features
run_gate sql_authorization "$WORK/sql_authorization" sql_authorization
run_gate sql_atomicity  "$WORK/sql_atomicity"   sql_atomicity
run_gate wal_recovery   "$WORK/wal_recovery"    wal_recovery
run_gate wal_db_id      "$WORK/wal_db_id"       wal_db_id
run_gate freelist       "$WORK/freelist"        freelist
run_gate limits         "$WORK/limits"          limits_gate
run_gate sql_memory     "$WORK/sql_memory"     sql_memory
run_gate cache_pressure "$WORK/cache_pressure"  cache_pressure
run_gate page_corrupt   "$WORK/page_corrupt"    page_corrupt
run_gate server_failure "$WORK/server_failure"  server_failure
run_gate server_harden  "$WORK/server_harden"  server_harden
run_gate auth_throttle  "$WORK/auth_throttle"  auth_throttle
run_gate disk_full      "$WORK/disk_full"      disk_full
run_gate txn_limit      "$WORK/txn_limit"      txn_limit
run_gate oom            "$WORK/oom"            oom
run_gate btree_scale    "$WORK/btree_scale"    btree_scale
run_gate wal_limit      "$WORK/wal_limit"      wal_limit
run_gate net_fuzz       "$WORK/net_fuzz"       net_fuzz
if [ -n "${VDB_USER_CRYPTO_DLL:-}" ] && [ -n "${VDB_USER_SSL_DLL:-}" ]; then
  VDB_CRYPTO_DLL="$VDB_USER_CRYPTO_DLL" VDB_SSL_DLL="$VDB_USER_SSL_DLL" \
    run_gate network_limits "$WORK/network_limits" network_limits
else
  run_gate network_limits "$WORK/network_limits" network_limits
fi
run_gate pg_cancel      "$WORK/pg_cancel"      pg_cancel
run_gate btree_disk     "$WORK/btree_disk"     btree_disk
run_gate sql_scale      "$WORK/sql_scale"      sql_scale
run_gate sql_index_scale "$WORK/sql_index_scale" sql_index_scale
run_gate soak           "$WORK/soak"           soak
run_gate stale_image_guard "$WORK/stale_image_guard" stale_image_guard
run_gate gate_idle_lock  "$WORK/gate_idle_lock"  gate_idle_lock
run_gate lock_upgrade_fail "$WORK/lock_upgrade_fail" lock_upgrade_fail
run_gate lock_release_fail "$WORK/lock_release_fail" lock_release_fail
run_gate read_scope_upgrade "$WORK/read_scope_upgrade" read_scope_upgrade
run_gate read_depth_restore "$WORK/read_depth_restore" read_depth_restore "$WORK/run_read_depth_restore"
run_gate prefetch_integrity "$WORK/prefetch_integrity" prefetch_integrity "$WORK/run_prefetch_integrity"
# Yerel Windows ilkesi "install*" adli calistirilabilir dosyalari engelliyor
# (MSYS: Permission denied). Ikili ayni; kopya guvenli adla kosulur.
cp -f "$WORK/install_page_count/install_page_count$EXE" "$WORK/install_page_count/pc_guard$EXE"
run_gate install_page_count "$WORK/install_page_count" pc_guard "$WORK/run_install_page_count"
run_gate genref_init "$WORK/genref_init" genref_init
run_gate meta_adopt "$WORK/meta_adopt" meta_adopt "$WORK/run_meta_adopt"
run_gate read_hold_owner "$WORK/read_hold_owner" read_hold_owner
run_gate datawrite_identity "$WORK/datawrite_identity" datawrite_identity
run_gate close_gen_delete "$WORK/close_gen_delete" close_gen_delete "$WORK/run_close_gen_delete"
run_gate copy_read_lock "$WORK/copy_read_lock" copy_read_lock "$WORK/run_copy_read_lock"
run_gate checkpoint_view_consistency "$WORK/checkpoint_view_consistency" checkpoint_view_consistency
run_gate repl_security "$WORK/repl_security" repl_security
run_gate failed_delete_consistency "$WORK/failed_delete_consistency" failed_delete_consistency
run_gate schema_busy_retry "$WORK/schema_busy_retry" schema_busy_retry
run_gate writer_reservation_liveness "$WORK/writer_reservation_liveness" writer_reservation_liveness

# SKILL12: disk indeksi. Olcek kapisi CI'da 200k satir ile kosar; elle
# daha buyuk deger verilebilir (10M 32-bit ikilide CREATE INDEX'in bellek
# insasi yuzunden calismaz - bkz. docs/engineering/CI.md).
run_gate disk_index_integration "$WORK/disk_index_integration" dji
run_gate disk_index_crash "$WORK/disk_index_crash" dixcrash
run_gate disk_index_scale "$WORK/disk_index_scale" dixscale 200000

# SKILL11: spill cekirdegi (bicim/kararlilik) ve imlec dis siralama kapisi.
# stream_spill 1M satir ORDER BY icerir (~50 sn); butce diskte, %TEMP%
# degil kendi calisma dizininde tutulur.
run_gate spill_core "$WORK/spill_core" spill_core
run_gate stream_spill "$WORK/stream_spill" stream_spill

# SKILL13: replikasyon guvenlik kapisi (A-G, ~80 kontrol; cocuk surecler).
run_gate repl_v3 "$WORK/repl_v3" repl_v3

# SKILL16 §5: kisa deterministik replikasyon stres kapisi (gate modu).
run_gate repl_v3_stress "$WORK/repl_v3_stress" repl_v3_stress gate

run_gate events_jobs_concurrency "$WORK/events_jobs_concurrency" ejc

# SKILL21 §1: POLL/ACK teslimat garantisi kapisi.
run_gate events_delivery_migration "$WORK/events_delivery_migration" edm
run_gate events_delivered "$WORK/events_delivered" events_delivered

# SKILL14: kesin DECIMAL. decimal_core saf kutuphane testidir (hizli);
# decimal_numeric motorun SQL, kalicilik ve Arrow/Parquet DECIMAL yolunu
# uctan uca surer.
run_gate decimal_core "$WORK/decimal_core" decimal_core
run_gate decimal_numeric "$WORK/decimal_numeric" decimal_numeric

# SKILL17: olcek/benchmark kapisi. Uzun soak (1h/6h/24h) burada KOSMAZ;
# kapi bunu "SOAK ... NOT-RUN" satirlariyla acikca yazar.
run_gate bench_scale "$WORK/bench_scale" bench_scale \
  "$(npath "$WORK/bench_scale")" "5000,100000" \
  "$(npath "$ROOT/tests/bench_scale")"

# SKILL17: gercek istemci matrisi. Ikinci arg betik dizinidir. Gercek
# istemci yoksa cikis 77'dir: SKIP, PASS degildir.
run_gate pg_client_matrix "$WORK/pg_client_matrix" pg_client_matrix \
  "$(npath "$WORK/pg_client_matrix")" \
  "$(npath "$ROOT/tests/pg_client_matrix")"

# SKILL6 08: interop / kripto / bench kapilari.
# Dis arac (pyarrow) gerektiren kapilar arac yoksa 77 ile SKIP verir ve
# ASLA PASS sayilmaz. pyarrow depo disinda bir dizindeyse VDB_PY_LIBS ile
# gosterilebilir; VDB_INTEROP_PY ile yorumlayici secilebilir.
run_gate interop_format "$WORK/interop_format" interop_format \
  "$(npath "$ROOT/tests/interop_format/fixtures")"
run_gate interop_external "$WORK/interop_external" interop_external \
  "$(npath "$WORK/interop_external")" "$(npath "$ROOT/tests/interop_external")"
run_gate crypto_interop "$WORK/crypto_interop" crypto_interop
run_gate crypto_interop_ext "$WORK/crypto_interop_ext" crypto_interop_ext \
  "$(npath "$ROOT/tests/crypto_interop_ext")"
run_gate bench_sqlite   "$WORK/bench_sqlite"   bench_sqlite \
  "$(npath "$WORK/bench_sqlite")" "$(npath "$ROOT/tests/bench_sqlite")"

run_gate selftest_builtin "$WORK/crypto_selftest" selftest_runner builtin

# OpenSSL opt-in kapilari: yalniz kutuphane gercekten varsa kosar.
if [ -n "${VDB_USER_CRYPTO_DLL:-}" ]; then
  VDB_CRYPTO_PROVIDER=openssl VDB_CRYPTO_DLL="$VDB_USER_CRYPTO_DLL" \
    run_gate fixtures_openssl "$FI" gen_fixtures verify
  VDB_CRYPTO_PROVIDER=openssl VDB_CRYPTO_DLL="$VDB_USER_CRYPTO_DLL" \
    run_gate selftest_openssl "$WORK/crypto_selftest" selftest_runner openssl
else
  skip_gate fixtures_openssl "VDB_CRYPTO_DLL yok"
  skip_gate selftest_openssl "VDB_CRYPTO_DLL yok"
fi

if [ -n "${VDB_USER_SSL_DLL:-}" ] || [ -z "$EXE" ]; then
  VDB_TLS_FIXTURES=${VDB_TLS_FIXTURES:-"$ROOT/tests/tls_fixtures"} \
  VDB_SSL_DLL="${VDB_USER_SSL_DLL:-}" \
  VDB_CRYPTO_DLL="${VDB_USER_CRYPTO_DLL:-}" \
    run_gate tls_client "$WORK/tls_client" tls_client_gate
else
  # Windows'ta libssl adi bilinmiyorsa kapi 77 ile atlar; yine de
  # denemesi zararsiz. Bos VDB_SSL_DLL ile kosar.
  run_gate tls_client "$WORK/tls_client" tls_client_gate
fi

if [ -n "${VDB_USER_SSL_DLL:-}" ] || [ -z "$EXE" ]; then
  VDB_TLS_FIXTURES=${VDB_TLS_FIXTURES:-"$ROOT/tests/tls_fixtures"} \
  VDB_SSL_DLL="${VDB_USER_SSL_DLL:-}" \
  VDB_CRYPTO_DLL="${VDB_USER_CRYPTO_DLL:-}" \
    run_gate repl_tls "$WORK/repl_tls" repl_tls
else
  run_gate repl_tls "$WORK/repl_tls" repl_tls
fi

# SKILL29 §8: yeni 1M olcek/dayaniklilik ve ariza/yaris kapilari.
run_gate s29_scale "$WORK/s29_scale" s29_scale
run_gate s29_faults "$WORK/s29_faults" s29_faults

echo "---"
echo "KOSAN KAPI: $RUN"
if [ "$FAILED" -ne 0 ]; then
  echo "SONUC: FAIL"
  exit 1
fi
echo "SONUC: PASS"
