#!/usr/bin/env python3
# SKILL24 Tur A: VDB yazma kabul kapilari (write_gates).
# Esdeger profiller: A -> VDB DurableOnFlush=1  <-> SQLite WAL+synchronous=FULL
#                    B -> VDB DurableOnFlush=0  <-> SQLite WAL+synchronous=NORMAL
# Her tekrar taze bir DB uzerinde kosar; 1 warm-up + N tekrar (varsayilan 5).
# Her iki motorda da SQL metni uretimi surecin disinda (olcum oncesi) yapilir;
# olculen kisim parser + storage engine + tx/commit + WAL/fsync'tir.
import argparse
import csv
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
    'bulk_idx': [100000],
    'bulk_idx_1000': [100000],
    'point_delete_tx': [100000],
    'update_10k_autocommit': [100000],
    'update_indexed': [100000],
    'update_unindexed': [100000],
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
    if workload == 'bulk_pkonly':
        return 'pkonly'
    if workload in ('bulk_idx', 'bulk_idx_1000', 'update_indexed', 'update_unindexed'):
        return 'idx'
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
        cur.execute('CREATE INDEX ix_bench_grp ON bench(grp)')
        cur.execute('CREATE INDEX ix_bench_val ON bench(val)')
        cur.execute('CREATE INDEX ix_bench_grp_val ON bench(grp, val)')


def sqlite_prefill(cur, kind, n):
    stmts = build_insert_stmts(kind, n, BATCH)
    cur.execute('BEGIN')
    for s in stmts:
        cur.execute(s)
    cur.execute('COMMIT')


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

        if workload in ('bulk_insert', 'bulk_1000', 'bulk_pkonly', 'bulk_idx', 'bulk_idx_1000'):
            sqlite_setup(cur, kind)
            batch = 1000 if workload in ('bulk_1000', 'bulk_idx_1000') else 100
            stmts = build_insert_stmts(kind, n, batch)
            t0 = time.perf_counter()
            cur.execute('BEGIN')
            for s in stmts:
                cur.execute(s)
            cur.execute('COMMIT')
            t1 = time.perf_counter()
            ops = n
            tx = 1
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
        elif workload in ('range_delete_500', 'range_delete_10k', 'range_delete_100k'):
            sqlite_setup(cur, kind)
            sqlite_prefill(cur, kind, n)
            lo = n // 3
            if workload == 'range_delete_500':
                ops = 500
            elif workload == 'range_delete_10k':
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
        elif workload in ('update_indexed', 'update_unindexed'):
            sqlite_setup(cur, 'idx')
            sqlite_prefill(cur, 'idx', n)
            if workload == 'update_indexed':
                sql = 'UPDATE bench SET grp = grp + 1 WHERE grp = 3'
            else:
                sql = "UPDATE bench SET txt = 'upd' WHERE grp = 3"
            t0 = time.perf_counter()
            cur.execute('BEGIN')
            cur.execute(sql)
            cur.execute('COMMIT')
            t1 = time.perf_counter()
            ops = n // 10
            tx = 1
        else:
            raise RuntimeError('bilinmeyen workload: ' + workload)

        row = cur.execute('SELECT COUNT(*) FROM bench').fetchone()
        cnt, sumv = int(row[0]), 0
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
            'probe': probe,
            'db_bytes': db_bytes,
            'wal_bytes': wal_bytes,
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
        'probe': out.get('PROBE', ''),
        'db_bytes': int(out['DB_BYTES']),
        'wal_bytes': int(out['WAL_BYTES']),
    }


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument('--profile', choices=['A', 'B'], default='A')
    ap.add_argument('--vdb-exe', required=True)
    ap.add_argument('--out', required=True)
    ap.add_argument('--workdir', default=None)
    ap.add_argument('--reps', type=int, default=5)
    ap.add_argument('--warmup', type=int, default=1)
    ap.add_argument('--workloads', default=None)
    ap.add_argument('--sizes', default=None, help='tum workload icin virgullu N listesi (override)')
    ap.add_argument('--compiler', default='FPC 3.2.4 i386')
    ap.add_argument('--vdb-platform', default='win32/i386')
    ap.add_argument('--tag', default='')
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
    try:
        gp = subprocess.run(['git', 'rev-parse', 'HEAD'], capture_output=True, text=True)
        if gp.returncode == 0 and gp.stdout.strip():
            head = gp.stdout.strip()
    except Exception:
        pass

    os.makedirs(args.out, exist_ok=True)
    workroot = args.workdir or args.out
    os.makedirs(workroot, exist_ok=True)
    py_platform = '%s;python=%s;sqlite=%s;vdb=%s' % (platform.system(), platform.python_version(), sqlite3.sqlite_version, args.vdb_platform)
    vdb_exe = os.path.abspath(args.vdb_exe)

    records = []
    errors = []
    for (workload, n) in matrix:
        kind = schema_kind(workload)
        for engine in ('vdb', 'sqlite'):
            for rep in range(args.warmup + args.reps):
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
                    'elapsed_us': elapsed,
                    'ops': res['ops'],
                    'tx': res['tx'],
                    'rows_per_sec': round(rps, 1),
                    'tx_per_sec': round(tps, 1),
                    'count': res['count'],
                    'sum': res['sum'],
                    'probe': res.get('probe', ''),
                    'db_bytes': res['db_bytes'],
                    'wal_bytes': res['wal_bytes'],
                    'head': head,
                    'compiler': args.compiler,
                    'platform': py_platform,
                    'durability': durability,
                    'transaction': ('single_tx' if res['tx'] == 1 else ('autocommit_%d' % res['tx'])),
                }
                records.append(rec)
                if measured:
                    print('%-6s %-22s N=%-8d rep=%d us=%-12d rows/s=%-12.1f tx/s=%-10.1f cnt=%d sum=%d' %
                          (engine, workload, n, rec['rep'], elapsed, rps, tps, res['count'], res['sum']))
            # esitlik kontrolu (bu workload/size/engine ciftinin son tekrari)
            pass
        # iki motorun son sonucu ayni mi
        v = [r for r in records if r['workload'] == workload and r['size'] == n and r['engine'] == 'vdb' and r['measured']]
        s = [r for r in records if r['workload'] == workload and r['size'] == n and r['engine'] == 'sqlite' and r['measured']]
        if v and s:
            if (v[-1]['count'] != s[-1]['count'] or v[-1]['sum'] != s[-1]['sum']
                    or v[-1].get('probe', '') != s[-1].get('probe', '')):
                errors.append('VERIFY %s N=%d vdb=(%d,%d,%s) sqlite=(%d,%d,%s)' % (
                    workload, n, v[-1]['count'], v[-1]['sum'], v[-1].get('probe', ''),
                    s[-1]['count'], s[-1]['sum'], s[-1].get('probe', '')))

    # CSV
    cols = ['profile', 'engine', 'workload', 'size', 'rep', 'measured', 'elapsed_us', 'ops', 'tx',
            'rows_per_sec', 'tx_per_sec', 'count', 'sum', 'probe', 'db_bytes', 'wal_bytes',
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
                'count': vals[0]['count'], 'sum': vals[0]['sum'], 'probe': vals[0].get('probe', ''),
                'db_bytes': vals[0]['db_bytes'], 'wal_bytes': vals[0]['wal_bytes'],
                'head': head, 'compiler': args.compiler, 'platform': py_platform,
                'durability': durability, 'transaction': vals[0]['transaction'],
                'ratio_vdb_over_sqlite_p50': '',
                'gate_3x': '',
            })
    # oranlar
    for row in summary:
        if row['engine'] != 'vdb':
            continue
        base = [x for x in summary if x['engine'] == 'sqlite' and x['workload'] == row['workload']
                and x['size'] == row['size']]
        if base and base[0]['p50_us'] > 0:
            ratio = row['p50_us'] / float(base[0]['p50_us'])
            row['ratio_vdb_over_sqlite_p50'] = round(ratio, 3)
            row['gate_3x'] = 'PASS' if ratio <= 3.0 else 'FAIL'
    if summary:
        with open(os.path.join(args.out, 'write_gates_summary.csv'), 'w', newline='', encoding='utf-8') as f:
            w = csv.DictWriter(f, fieldnames=list(summary[0].keys()))
            w.writeheader()
            for r in summary:
                w.writerow(r)
    with open(os.path.join(args.out, 'write_gates_summary.json'), 'w', encoding='utf-8') as f:
        json.dump(summary, f, indent=1)

    out_lines = [
        'TOOL=write_gates.py',
        'PROFILE=' + args.profile,
        'PROFILE_MATCH=yes',
        'DURABILITY=' + durability,
        'REPS=' + str(args.reps),
        'WARMUP=' + str(args.warmup),
        'HEAD_SHA=' + head,
        'COMPILER=' + args.compiler,
        'PLATFORM=' + py_platform,
        'TAG=' + args.tag,
        'ERRORS=' + str(len(errors)),
    ]
    for e in errors:
        out_lines.append('ERROR=' + e)
    with open(os.path.join(args.out, 'write_gates.out'), 'w', encoding='utf-8') as f:
        f.write('\n'.join(out_lines) + '\n')

    if errors:
        print('HATALAR:', len(errors), file=sys.stderr)
        sys.exit(1)
    print('TAMAM', args.out, 'kayit=', len(records))


if __name__ == '__main__':
    main()
