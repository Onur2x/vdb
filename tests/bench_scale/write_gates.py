#!/usr/bin/env python3
# SKILL24 Tur A / SKILL26 P0: VDB yazma kabul kapilari (write_gates).
# Esdeger profiller: A -> VDB DurableOnFlush=1  <-> SQLite WAL+synchronous=FULL
#                    B -> VDB DurableOnFlush=0  <-> SQLite WAL+synchronous=NORMAL
# Her tekrar taze bir DB uzerinde kosar; 1 warm-up + N tekrar (SKILL26: N>=30).
# SKILL26 P0: gercek COUNT/SUM/MIN/MAX + deterministik FNV-1a 64 checksum
# (iki motor ayni veri); dogrulama zaman olcumunun DISINDA; uyusmazlik
# sonucu gecersiz kilar (exit 1). VDB motor sayaclari: WAL yazilan bayt,
# fsync sayi/sure, kirli sayfa, commit/checkpoint ayri sure. SQLite stdlib
# bu ic sayaclari aciklamaz; ilgili alanlar -1 (NA) olarak isaretlenir.
import argparse
import csv
import hashlib
import json
import os
import platform
import shutil
import sqlite3
import subprocess
import sys
import tempfile
import time

BATCH = 100
FNV_OFFSET = 0xCBF29CE484222325
FNV_PRIME = 1099511628211
MASK64 = 0xFFFFFFFFFFFFFFFF
CHECKSUM_CHUNK = 10000

DEFAULT_WORKLOADS = {
    'bulk_insert': [100000, 1000000],
    'autocommit_insert': [10000, 100000],
    'point_delete': [100000],
    'range_delete_500': [100000],
    'range_delete_10k': [100000],
    'range_delete_100k': [100000],
    'update_10k': [100000],
    'update_100k': [100000],
}

EXTRA_WORKLOADS = {
    'bulk_1000': [100000],
    'bulk_pkonly': [100000],
    'bulk_pkonly_chunk1m': [100000, 500000, 1000000, 5000000, 10000000],
    'bulk_idx': [100000],
    'bulk_idx_1000': [100000],
    'point_delete_tx': [100000],
    'update_10k_autocommit': [100000],
    'update_indexed': [100000],
    'update_unindexed': [100000],
    'update_indexed_100k': [100000],
    'update_unindexed_100k': [100000],
    'range_delete_idx_500': [100000],
    'range_delete_idx_10k': [100000],
    'range_delete_idx_100k': [100000],
}

ALL_WORKLOADS = {}
ALL_WORKLOADS.update(DEFAULT_WORKLOADS)
ALL_WORKLOADS.update(EXTRA_WORKLOADS)


def pct(vals, p):
    if not vals:
        return 0
    s = sorted(vals)
    if len(s) == 1:
        return int(s[0])
    idx = int(round((len(s) - 1) * p / 100.0))
    idx = max(0, min(len(s) - 1, idx))
    return int(s[idx])


def schema_kind(workload):
    if workload in ('bulk_pkonly', 'bulk_pkonly_chunk1m'):
        return 'pkonly'
    if workload in ('bulk_idx', 'bulk_idx_1000', 'update_indexed', 'update_unindexed',
                    'update_indexed_100k', 'update_unindexed_100k'):
        return 'idx'
    if workload in ('range_delete_idx_500', 'range_delete_idx_10k', 'range_delete_idx_100k'):
        return 'idxdel'
    return 'std'


def row_sql(kind, i):
    if kind == 'pkonly':
        return '(%d,%d)' % (i, i)
    return "(%d,%d,%d,'row-%d')" % (i, i % 10, i, i)


def insert_head(kind):
    if kind == 'pkonly':
        return 'INSERT INTO bench (id, val) VALUES '
    return 'INSERT INTO bench (id, grp, val, txt) VALUES '


def build_insert_stmts(kind, n, batch):
    stmts = []
    base = 0
    head = insert_head(kind)
    while base < n:
        stop = min(base + batch, n)
        stmts.append(head + ','.join(row_sql(kind, i) for i in range(base, stop)))
        base += batch
    return stmts


def sqlite_setup(cur, kind):
    if kind == 'pkonly':
        cur.execute('CREATE TABLE bench (id INTEGER PRIMARY KEY, val INTEGER)')
    else:
        cur.execute('CREATE TABLE bench (id INTEGER PRIMARY KEY, grp INTEGER, val INTEGER, txt TEXT)')
    if kind == 'idx':
        # VDB indeks anahtari ilk kolona gore uretilir; ayni ilk kolona ikinci
        # indeks kurulamaz. Iki motor icin esdeger sema: grp + val indeksleri.
        cur.execute('CREATE INDEX ix_bench_grp ON bench(grp)')
        cur.execute('CREATE INDEX ix_bench_val ON bench(val)')
    elif kind == 'idxdel':
        cur.execute('CREATE INDEX ix_bench_grp ON bench(grp)')
        cur.execute('CREATE INDEX ix_bench_val ON bench(val)')


def sqlite_prefill(cur, kind, n):
    stmts = build_insert_stmts(kind, n, BATCH)
    cur.execute('BEGIN')
    for s in stmts:
        cur.execute(s)
    cur.execute('COMMIT')


def fnv_line(h, line):
    for b in line.encode('utf-8'):
        h = ((h ^ b) * FNV_PRIME) & MASK64
    return h


def sqlite_checksum(cur, kind, n):
    h = FNV_OFFSET
    a = 0
    if kind == 'pkonly':
        sel = 'SELECT id, val FROM bench WHERE id BETWEEN ? AND ? ORDER BY id'
    else:
        sel = 'SELECT id, grp, val, txt FROM bench WHERE id BETWEEN ? AND ? ORDER BY id'
    while a < n:
        b = min(a + CHECKSUM_CHUNK - 1, n - 1)
        for row in cur.execute(sel, (a, b)):
            if kind == 'pkonly':
                idv, valv = int(row[0]), int(row[1])
                grpv, txtv = 0, ''
            else:
                idv, grpv, valv = int(row[0]), int(row[1]), int(row[2])
                txtv = '' if row[3] is None else str(row[3])
            h = fnv_line(h, '%d|%d|%d|%s\n' % (idv, grpv, valv, txtv))
        a = b + 1
    return h


def run_sqlite(db, workload, n, sync, kind):
    for suf in ('', '-wal', '-shm'):
        p = db + suf
        if os.path.exists(p):
            os.remove(p)
    con = sqlite3.connect(db, isolation_level=None)
    try:
        cur = con.cursor()
        cur.execute('PRAGMA journal_mode=WAL')
        cur.execute('PRAGMA synchronous=' + sync)
        cur.execute('PRAGMA wal_autocheckpoint=1000')
        ops = 0
        tx = 0

        if workload in ('bulk_insert', 'bulk_1000', 'bulk_pkonly',
                         'bulk_pkonly_chunk1m', 'bulk_idx', 'bulk_idx_1000'):
            sqlite_setup(cur, kind)
            batch = 1000 if workload in ('bulk_1000', 'bulk_idx_1000') else 100
            stmts = build_insert_stmts(kind, n, batch)
            t0 = time.perf_counter()
            if workload == 'bulk_pkonly_chunk1m':
                chunk_stmts = 1000000 // batch
                for start in range(0, len(stmts), chunk_stmts):
                    cur.execute('BEGIN')
                    for s in stmts[start:start + chunk_stmts]:
                        cur.execute(s)
                    cur.execute('COMMIT')
                    tx += 1
            else:
                cur.execute('BEGIN')
                for s in stmts:
                    cur.execute(s)
                cur.execute('COMMIT')
                tx = 1
            t1 = time.perf_counter()
            ops = n
        elif workload == 'autocommit_insert':
            sqlite_setup(cur, kind)
            stmts = build_insert_stmts(kind, n, 1)
            t0 = time.perf_counter()
            for s in stmts:
                cur.execute(s)
            t1 = time.perf_counter()
            ops = n
            tx = n
        elif workload in ('point_delete', 'point_delete_tx'):
            sqlite_setup(cur, kind)
            sqlite_prefill(cur, kind, n)
            stmts = ['DELETE FROM bench WHERE id = %d' % (3 + k * 7) for k in range(200)]
            if workload == 'point_delete_tx':
                cur.execute('BEGIN')
            t0 = time.perf_counter()
            for s in stmts:
                cur.execute(s)
            if workload == 'point_delete_tx':
                cur.execute('COMMIT')
            t1 = time.perf_counter()
            ops = 200
            tx = 1 if workload == 'point_delete_tx' else 200
        elif workload in ('range_delete_500', 'range_delete_10k', 'range_delete_100k',
                           'range_delete_idx_500', 'range_delete_idx_10k', 'range_delete_idx_100k'):
            sqlite_setup(cur, kind)
            sqlite_prefill(cur, kind, n)
            lo = n // 3
            if workload in ('range_delete_500', 'range_delete_idx_500'):
                ops = 500
            elif workload in ('range_delete_10k', 'range_delete_idx_10k'):
                ops = 10000
            else:
                ops = 100000
            sql = 'DELETE FROM bench WHERE id BETWEEN %d AND %d' % (lo, lo + ops - 1)
            t0 = time.perf_counter()
            cur.execute('BEGIN')
            cur.execute(sql)
            cur.execute('COMMIT')
            t1 = time.perf_counter()
            tx = 1
        elif workload in ('update_10k', 'update_100k', 'update_10k_autocommit'):
            sqlite_setup(cur, kind)
            sqlite_prefill(cur, kind, n)
            lo = n // 3
            ops = 100000 if workload == 'update_100k' else 10000
            if workload != 'update_10k_autocommit':
                sql = 'UPDATE bench SET val = val + 1 WHERE id BETWEEN %d AND %d' % (lo, lo + ops - 1)
                t0 = time.perf_counter()
                cur.execute('BEGIN')
                cur.execute(sql)
                cur.execute('COMMIT')
                t1 = time.perf_counter()
                tx = 1
            else:
                stmts = ['UPDATE bench SET val = val + 1 WHERE id = %d' % (lo + k) for k in range(10000)]
                t0 = time.perf_counter()
                for s in stmts:
                    cur.execute(s)
                t1 = time.perf_counter()
                tx = 10000
        elif workload in ('update_indexed', 'update_unindexed',
                          'update_indexed_100k', 'update_unindexed_100k'):
            sqlite_setup(cur, 'idx')
            sqlite_prefill(cur, 'idx', n)
            if workload == 'update_indexed':
                sql = 'UPDATE bench SET grp = grp + 1 WHERE grp = 3'
            elif workload == 'update_indexed_100k':
                sql = 'UPDATE bench SET grp = grp + 1 WHERE grp >= 0'
            elif workload == 'update_unindexed':
                sql = "UPDATE bench SET txt = 'upd' WHERE grp = 3"
            else:
                sql = "UPDATE bench SET txt = 'upd' WHERE grp >= 0"
            t0 = time.perf_counter()
            cur.execute('BEGIN')
            cur.execute(sql)
            cur.execute('COMMIT')
            t1 = time.perf_counter()
            ops = n if workload.endswith('_100k') else n // 10
            tx = 1
        else:
            raise RuntimeError('bilinmeyen workload: ' + workload)

        row = cur.execute(
            'SELECT COUNT(*), COALESCE(SUM(val),0), COALESCE(MIN(val),0), '
            'COALESCE(MAX(val),0), COALESCE(MIN(id),0), COALESCE(MAX(id),0) FROM bench').fetchone()
        cnt, sumv, min_val, max_val, min_id, max_id = (int(x) for x in row)
        if kind == 'pkonly':
            sum_grp = 0
        else:
            sum_grp = int(cur.execute('SELECT COALESCE(SUM(grp),0) FROM bench').fetchone()[0])
        checksum = sqlite_checksum(cur, kind, n)
        def probe_val(i):
            r = cur.execute('SELECT val FROM bench WHERE id = ?', (i,)).fetchone()
            return '' if r is None else str(r[0])
        probe = '|'.join([probe_val(n // 2), probe_val(n - 1), probe_val(1)])
        db_bytes = os.path.getsize(db) if os.path.exists(db) else 0
        wal_path = db + '-wal'
        wal_bytes = os.path.getsize(wal_path) if os.path.exists(wal_path) else 0
        elapsed_us = int(round((t1 - t0) * 1e6))
        return {
            'elapsed_us': elapsed_us,
            'ops': ops,
            'tx': tx,
            'count': cnt,
            'sum': sumv,
            'sum_grp': sum_grp,
            'min_val': min_val,
            'max_val': max_val,
            'min_id': min_id,
            'max_id': max_id,
            'checksum': checksum,
            'probe': probe,
            'db_bytes': db_bytes,
            'wal_bytes': wal_bytes,
            'wal_bytes_written': -1,
            'wal_frames_written': -1,
            'fsync_count': -1,
            'fsync_us': -1,
            'dirty_pages': -1,
            'commit_count': -1,
            'commit_us': -1,
            'commit_wal_us': -1,
            'await_us': -1,
            'checkpoint_count': -1,
            'checkpoint_us': -1,
        }
    finally:
        con.close()


def run_vdb(exe, db, workload, n, durable):
    for suf in ('', '.log', '.bak'):
        p = db + suf
        if os.path.exists(p):
            os.remove(p)
    cmd = [exe, db, workload, str(n), '1' if durable else '0']
    proc = subprocess.run(cmd, capture_output=True, text=True)
    if proc.returncode != 0:
        raise RuntimeError('vdb exe hata rc=%d: %s %s' % (proc.returncode, proc.stdout[-500:], proc.stderr[-1000:]))
    out = {}
    for line in proc.stdout.splitlines():
        if '=' in line:
            k, v = line.split('=', 1)
            out[k.strip()] = v.strip()
    return {
        'elapsed_us': int(out['ELAPSED_US']),
        'ops': int(out['OPS']),
        'tx': int(out['TX']),
        'count': int(out['COUNT']),
        'sum': int(out.get('SUM', '0') or 0),
        'sum_grp': int(out.get('SUM_GRP', '0') or 0),
        'min_val': int(out.get('MIN_VAL', '0') or 0),
        'max_val': int(out.get('MAX_VAL', '0') or 0),
        'min_id': int(out.get('MIN_ID', '0') or 0),
        'max_id': int(out.get('MAX_ID', '0') or 0),
        'checksum': int(out.get('CHECKSUM', '0') or 0),
        'probe': out.get('PROBE', ''),
        'db_bytes': int(out['DB_BYTES']),
        'wal_bytes': int(out['WAL_BYTES']),
        'wal_bytes_written': int(out.get('WAL_BYTES_WRITTEN', '-1')),
        'wal_frames_written': int(out.get('WAL_FRAMES_WRITTEN', '-1')),
        'fsync_count': int(out.get('FSYNC_COUNT', '-1')),
        'fsync_us': int(out.get('FSYNC_US', '-1')),
        'dirty_pages': int(out.get('DIRTY_PAGES', '-1')),
        'commit_count': int(out.get('COMMIT_COUNT', '-1')),
        'commit_us': int(out.get('COMMIT_US', '-1')),
        'commit_wal_us': int(out.get('COMMIT_WAL_US', '-1')),
        'await_us': int(out.get('AWAIT_US', '-1')),
        'checkpoint_count': int(out.get('CHECKPOINT_COUNT', '-1')),
        'checkpoint_us': int(out.get('CHECKPOINT_US', '-1')),
    }


def source_sha256(path):
    try:
        with open(path, 'rb') as f:
            return hashlib.sha256(f.read()).hexdigest()
    except Exception:
        return 'unknown'


def system_metadata():
    out = {
        'cpu_model': platform.processor() or 'unknown',
        'cpu_count': os.cpu_count() or 0,
        'os': platform.platform(),
        'machine': platform.machine() or 'unknown',
    }
    try:
        if os.name == 'nt':
            import winreg
            with winreg.OpenKey(winreg.HKEY_LOCAL_MACHINE,
                                r'HARDWARE\DESCRIPTION\System\CentralProcessor\0') as k:
                out['cpu_model'] = str(winreg.QueryValueEx(k, 'ProcessorNameString')[0]).strip()
    except Exception:
        pass
    try:
        du = shutil.disk_usage(os.path.abspath('.'))
        out['disk_total_bytes'] = du.total
        out['disk_free_bytes'] = du.free
    except Exception:
        pass
    return out


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument('--profile', choices=['A', 'B'], default='A')
    ap.add_argument('--vdb-exe', required=True)
    ap.add_argument('--out', required=True)
    ap.add_argument('--workdir', default=None)
    ap.add_argument('--reps', type=int, default=30)
    ap.add_argument('--warmup', type=int, default=1)
    ap.add_argument('--workloads', default=None)
    ap.add_argument('--sizes', default=None, help='tum workload icin virgullu N listesi (override)')
    ap.add_argument('--compiler', default='FPC 3.2.4 i386')
    ap.add_argument('--vdb-platform', default='win32/i386')
    ap.add_argument('--tag', default='')
    ap.add_argument('--order', choices=['alternating', 'fixed'], default='alternating',
                    help='SKILL29 §5: eslestirilmis tekrarlarda motor sirasi dönüsümlü (varsayilan) veya sabit')
    args = ap.parse_args()

    durable = 1 if args.profile == 'A' else 0
    sync = 'FULL' if args.profile == 'A' else 'NORMAL'
    durability = 'vdb_durable=%d;sqlite_wal_sync=%s' % (durable, sync)

    wls = [w.strip() for w in (args.workloads or ','.join(DEFAULT_WORKLOADS)).split(',') if w.strip()]
    overridden_sizes = [int(x) for x in args.sizes.split(',')] if args.sizes else None
    matrix = []
    for w in wls:
        if w not in ALL_WORKLOADS:
            raise SystemExit('bilinmeyen workload: ' + w)
        sizes = overridden_sizes if overridden_sizes else ALL_WORKLOADS[w]
        for n in sizes:
            matrix.append((w, n))

    head = 'unknown'
    git_dirty = 'unknown'
    git_status_lines = []
    try:
        gp = subprocess.run(['git', 'rev-parse', 'HEAD'], capture_output=True, text=True)
        if gp.returncode == 0 and gp.stdout.strip():
            head = gp.stdout.strip()
    except Exception:
        pass
    try:
        gs = subprocess.run(['git', 'status', '--porcelain'], capture_output=True, text=True)
        if gs.returncode == 0:
            git_status_lines = [ln for ln in gs.stdout.splitlines() if ln.strip()]
            git_dirty = 'yes' if git_status_lines else 'no'
    except Exception:
        pass

    os.makedirs(args.out, exist_ok=True)
    workroot = args.workdir or args.out
    os.makedirs(workroot, exist_ok=True)
    py_platform = '%s;python=%s;sqlite=%s;vdb=%s' % (platform.system(), platform.python_version(), sqlite3.sqlite_version, args.vdb_platform)
    vdb_exe = os.path.abspath(args.vdb_exe)
    vdb_exe_sha = source_sha256(vdb_exe)
    meta = system_metadata()
    here = os.path.dirname(os.path.abspath(__file__))
    bench_sha = {
        'write_gates.py': source_sha256(os.path.join(here, 'write_gates.py')),
        'write_gates.lpr': source_sha256(os.path.join(here, 'write_gates.lpr')),
    }

    records = []
    errors = []
    for (workload, n) in matrix:
        kind = schema_kind(workload)
        measured_counts = {'vdb': 0, 'sqlite': 0}
        for rep in range(args.warmup + args.reps):
            # SKILL29 §5: eslestirilmis tekrarlar; motor sirasi her tekrarda
            # dönüsümlü (warmup dahil), boylece sicaklik/sira sistematik
            # olarak tek motora yanli olmaz.
            if args.order == 'alternating' and (rep % 2 == 1):
                order = ('sqlite', 'vdb')
            else:
                order = ('vdb', 'sqlite')
            for engine in order:
                tdir = tempfile.mkdtemp(prefix='wg_', dir=workroot)
                try:
                    dbpath = os.path.join(tdir, 'db.odb' if engine == 'vdb' else 'db.sqlite')
                    if engine == 'vdb':
                        res = run_vdb(vdb_exe, dbpath, workload, n, durable)
                    else:
                        res = run_sqlite(dbpath, workload, n, sync, kind)
                except Exception as e:
                    errors.append('%s %s N=%d rep=%d: %s' % (engine, workload, n, rep, e))
                    print('HATA', errors[-1], file=sys.stderr)
                    res = None
                finally:
                    shutil.rmtree(tdir, ignore_errors=True)
                if res is None:
                    continue
                measured = rep >= args.warmup
                if measured:
                    measured_counts[engine] += 1
                elapsed = res['elapsed_us']
                rps = (res['ops'] / (elapsed / 1e6)) if elapsed > 0 else 0.0
                tps = (res['tx'] / (elapsed / 1e6)) if elapsed > 0 else 0.0
                rec = {
                    'profile': args.profile,
                    'engine': engine,
                    'workload': workload,
                    'size': n,
                    'rep': rep - args.warmup,
                    'measured': 1 if measured else 0,
                    'run_order': 'first' if order[0] == engine else 'second',
                    'elapsed_us': elapsed,
                    'ops': res['ops'],
                    'tx': res['tx'],
                    'rows_per_sec': round(rps, 1),
                    'tx_per_sec': round(tps, 1),
                    'count': res['count'],
                    'sum': res['sum'],
                    'sum_grp': res['sum_grp'],
                    'min_val': res['min_val'],
                    'max_val': res['max_val'],
                    'min_id': res['min_id'],
                    'max_id': res['max_id'],
                    'checksum': res['checksum'],
                    'probe': res.get('probe', ''),
                    'db_bytes': res['db_bytes'],
                    'wal_bytes': res['wal_bytes'],
                    'wal_bytes_written': res['wal_bytes_written'],
                    'wal_frames_written': res['wal_frames_written'],
                    'fsync_count': res['fsync_count'],
                    'fsync_us': res['fsync_us'],
                    'dirty_pages': res['dirty_pages'],
                    'commit_count': res['commit_count'],
                    'commit_us': res['commit_us'],
                    'commit_wal_us': res['commit_wal_us'],
                    'await_us': res['await_us'],
                    'checkpoint_count': res['checkpoint_count'],
                    'checkpoint_us': res['checkpoint_us'],
                    'head': head,
                    'compiler': args.compiler,
                    'platform': py_platform,
                    'durability': durability,
                    'transaction': ('chunks_1m_%d' % res['tx']) if workload == 'bulk_pkonly_chunk1m' else
                                   ('single_tx' if res['tx'] == 1 else ('autocommit_%d' % res['tx'])),
                }
                records.append(rec)
                if measured:
                    print('%-6s %-22s N=%-8d rep=%d us=%-12d rows/s=%-12.1f tx/s=%-10.1f cnt=%d sum=%d chk=%s' %
                          (engine, workload, n, rec['rep'], elapsed, rps, tps, res['count'], res['sum'], res['checksum']))
            # esitlik kontrolu (bu workload/size/engine ciftinin son tekrari)
            pass
        # SKILL26 P0: TUM olcumlu tekrarlarin veri imzasi ayni mi ve iki motor
        # birbirine esit mi? Uyusmazlik performans sonucunu gecersiz kilar.
        DATA_FIELDS = ('count', 'sum', 'sum_grp', 'min_val', 'max_val', 'min_id',
                       'max_id', 'checksum', 'probe')
        v = [r for r in records if r['workload'] == workload and r['size'] == n and r['engine'] == 'vdb' and r['measured']]
        s = [r for r in records if r['workload'] == workload and r['size'] == n and r['engine'] == 'sqlite' and r['measured']]
        if v and s:
            def sig(r):
                return tuple(r[f] for f in DATA_FIELDS)
            base_v = sig(v[0])
            base_s = sig(s[0])
            if base_v != base_s:
                errors.append('VERIFY %s N=%d vdb=%r sqlite=%r' % (workload, n, base_v, base_s))
            for r in v:
                if sig(r) != base_v:
                    errors.append('VERIFY %s N=%d vdb rep=%d data drift %r' % (workload, n, r['rep'], sig(r)))
                    break
            for r in s:
                if sig(r) != base_s:
                    errors.append('VERIFY %s N=%d sqlite rep=%d data drift %r' % (workload, n, r['rep'], sig(r)))
                    break
        # SKILL29 §5: eksik tekrar performans sonucunu gecersiz kilar.
        if measured_counts['vdb'] != args.reps or measured_counts['sqlite'] != args.reps:
            errors.append('INCOMPLETE %s N=%d vdb=%d/%d sqlite=%d/%d' % (
                workload, n, measured_counts['vdb'], args.reps,
                measured_counts['sqlite'], args.reps))

    # CSV
    cols = ['profile', 'engine', 'workload', 'size', 'rep', 'measured', 'run_order', 'elapsed_us', 'ops', 'tx',
            'rows_per_sec', 'tx_per_sec', 'count', 'sum', 'sum_grp', 'min_val', 'max_val',
            'min_id', 'max_id', 'checksum', 'probe', 'db_bytes', 'wal_bytes',
            'wal_bytes_written', 'wal_frames_written', 'fsync_count', 'fsync_us',
            'dirty_pages', 'commit_count', 'commit_us', 'commit_wal_us', 'await_us',
            'checkpoint_count', 'checkpoint_us',
            'head', 'compiler', 'platform', 'durability', 'transaction']
    with open(os.path.join(args.out, 'write_gates.csv'), 'w', newline='', encoding='utf-8') as f:
        w = csv.DictWriter(f, fieldnames=cols)
        w.writeheader()
        for r in records:
            w.writerow(r)
    with open(os.path.join(args.out, 'write_gates.json'), 'w', encoding='utf-8') as f:
        json.dump(records, f, indent=1)

    # ozet
    summary = []
    for (workload, n) in matrix:
        for engine in ('vdb', 'sqlite'):
            vals = [r for r in records if r['workload'] == workload and r['size'] == n
                    and r['engine'] == engine and r['measured'] == 1]
            if not vals:
                continue
            us = [r['elapsed_us'] for r in vals]
            summary.append({
                'profile': args.profile, 'engine': engine, 'workload': workload, 'size': n,
                'reps': len(us),
                'p50_us': pct(us, 50), 'p95_us': pct(us, 95), 'p99_us': pct(us, 99),
                'min_us': min(us), 'max_us': max(us),
                'rows_per_sec_p50': round(vals[0]['ops'] / (pct(us, 50) / 1e6), 1) if pct(us, 50) > 0 else 0,
                'tx_per_sec_p50': round(vals[0]['tx'] / (pct(us, 50) / 1e6), 1) if pct(us, 50) > 0 else 0,
                'count': vals[0]['count'], 'sum': vals[0]['sum'],
                'sum_grp': vals[0]['sum_grp'], 'min_val': vals[0]['min_val'],
                'max_val': vals[0]['max_val'], 'min_id': vals[0]['min_id'],
                'max_id': vals[0]['max_id'], 'checksum': vals[0]['checksum'],
                'probe': vals[0].get('probe', ''),
                'db_bytes': vals[0]['db_bytes'], 'wal_bytes': vals[0]['wal_bytes'],
                'wal_bytes_written_p50': pct([r['wal_bytes_written'] for r in vals], 50),
                'wal_frames_written_p50': pct([r['wal_frames_written'] for r in vals], 50),
                'fsync_count_p50': pct([r['fsync_count'] for r in vals], 50),
                'fsync_us_p50': pct([r['fsync_us'] for r in vals], 50),
                'dirty_pages_p50': pct([r['dirty_pages'] for r in vals], 50),
                'commit_count_p50': pct([r['commit_count'] for r in vals], 50),
                'commit_us_p50': pct([r['commit_us'] for r in vals], 50),
                'commit_wal_us_p50': pct([r['commit_wal_us'] for r in vals], 50),
                'await_us_p50': pct([r['await_us'] for r in vals], 50),
                'checkpoint_count_p50': pct([r['checkpoint_count'] for r in vals], 50),
                'checkpoint_us_p50': pct([r['checkpoint_us'] for r in vals], 50),
                'head': head, 'compiler': args.compiler, 'platform': py_platform,
                'durability': durability, 'transaction': vals[0]['transaction'],
                'ratio_vdb_over_sqlite_p50': '',
                'ratio_vdb_over_sqlite_p95': '',
                'ratio_vdb_over_sqlite_p99': '',
                'gate_3x': '',
            })
    # oranlar (p50/p95/p99; aykiri deger silinmez)
    for row in summary:
        if row['engine'] != 'vdb':
            continue
        base = [x for x in summary if x['engine'] == 'sqlite' and x['workload'] == row['workload']
                and x['size'] == row['size']]
        if base and base[0]['p50_us'] > 0:
            ratio = row['p50_us'] / float(base[0]['p50_us'])
            row['ratio_vdb_over_sqlite_p50'] = round(ratio, 3)
            if base[0]['p95_us'] > 0:
                row['ratio_vdb_over_sqlite_p95'] = round(row['p95_us'] / float(base[0]['p95_us']), 3)
            if base[0]['p99_us'] > 0:
                row['ratio_vdb_over_sqlite_p99'] = round(row['p99_us'] / float(base[0]['p99_us']), 3)
            row['gate_3x'] = 'PASS' if ratio <= 3.0 else 'FAIL'
    if summary:
        with open(os.path.join(args.out, 'write_gates_summary.csv'), 'w', newline='', encoding='utf-8') as f:
            w = csv.DictWriter(f, fieldnames=list(summary[0].keys()))
            w.writeheader()
            for r in summary:
                w.writerow(r)
    with open(os.path.join(args.out, 'write_gates_summary.json'), 'w', encoding='utf-8') as f:
        json.dump(summary, f, indent=1)

    profile_match = 'yes' if ((args.profile == 'A' and durable == 1 and sync == 'FULL') or
                              (args.profile == 'B' and durable == 0 and sync == 'NORMAL')) else 'no'
    out_lines = [
        'TOOL=write_gates.py',
        'PROFILE=' + args.profile,
        'PROFILE_MATCH=' + profile_match,
        'DURABILITY=' + durability,
        'REPS=' + str(args.reps),
        'WARMUP=' + str(args.warmup),
        'REPS_MIN_OK=' + ('yes' if args.reps >= 30 else 'no'),
        'HEAD_SHA=' + head,
        'GIT_DIRTY=' + git_dirty,
        'VDB_EXE_SHA256=' + vdb_exe_sha,
        'META_SCHEMA=2',
        'COMPILER=' + args.compiler,
        'PLATFORM=' + py_platform,
        'ORDER=' + args.order,
        'CPU_MODEL=' + str(meta.get('cpu_model', 'unknown')),
        'CPU_COUNT=' + str(meta.get('cpu_count', 0)),
        'OS=' + str(meta.get('os', 'unknown')),
        'MACHINE=' + str(meta.get('machine', 'unknown')),
        'DISK_TOTAL_BYTES=' + str(meta.get('disk_total_bytes', -1)),
        'DISK_FREE_BYTES=' + str(meta.get('disk_free_bytes', -1)),
        'BENCH_SHA256_PY=' + bench_sha['write_gates.py'],
        'BENCH_SHA256_LPR=' + bench_sha['write_gates.lpr'],
        'VDB_BENCH_WAL_MAX_BYTES=' + os.environ.get('VDB_BENCH_WAL_MAX_BYTES', ''),
        'TAG=' + args.tag,
        'SQLITE_INTERNAL_METRICS=NA(-1): stdlib sqlite3 fsync/dirty/checkpoint counters sunmaz',
        'ERRORS=' + str(len(errors)),
    ]
    if profile_match != 'yes':
        errors.append('PROFILE_MATCH=no')
        out_lines.append('ERROR=PROFILE_MATCH=no')
        out_lines[out_lines.index('ERRORS=' + str(len(errors) - 1))] = 'ERRORS=' + str(len(errors))
    for e in errors:
        out_lines.append('ERROR=' + e)
    with open(os.path.join(args.out, 'write_gates.out'), 'w', encoding='utf-8') as f:
        f.write('\n'.join(out_lines) + '\n')
    with open(os.path.join(args.out, 'write_gates_meta.json'), 'w', encoding='utf-8') as f:
        json.dump({
            'schema_version': 2,
            'head': head,
            'git_dirty': git_dirty,
            'git_status_porcelain': git_status_lines,
            'compiler': args.compiler, 'platform': py_platform,
            'order': args.order, 'profile': args.profile, 'durability': durability,
            'reps': args.reps, 'warmup': args.warmup, 'tag': args.tag,
            'workloads': wls, 'sizes_override': overridden_sizes,
            'bench_sha256': bench_sha, 'vdb_exe': vdb_exe,
            'vdb_exe_sha256': vdb_exe_sha,
            'system': meta,
            'vdb_bench_wal_max_bytes': os.environ.get('VDB_BENCH_WAL_MAX_BYTES', ''),
            'errors': errors,
            'error_count': len(errors),
        }, f, indent=1)

    if errors:
        print('HATALAR:', len(errors), file=sys.stderr)
        sys.exit(1)
    print('TAMAM', args.out, 'kayit=', len(records))


if __name__ == '__main__':
    main()
