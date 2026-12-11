# VDB — Relational Database Engine

VDB is a relational database engine written in pure Free Pascal. It needs no
external DLL, and all data lives in a single `.odb` file. While a database is
open it keeps two helper files next to it (the WAL and the shared counter);
both are removed on a clean close, so a closed database is again one file —
see [ON_DISK_LAYOUT.md](docs/engineering/ON_DISK_LAYOUT.md). It is designed for
desktop and embedded applications as an alternative to SQLite.

> Turkish version: [readme_tr.md](readme_tr.md)

---

## Highlights

**Engine (v3 page engine, the default):**

- One data file (`.odb`); no server installation required. While open, the WAL
  and a shared counter sit next to it; both are removed on a clean close, and
  the engine recreates them if missing.
- 4 KB pages, slotted heap, per-page CRC32; WAL replay recovers after a
  crash (verified by a kill -9 gate).
- Only dirty pages go to the WAL per commit; startup can use an `.idx` cache
  when one is present (`KeepIdxOnClose`) and falls back to a full scan.
- Page-level AES-256-GCM file encryption; opening without the password is
  refused.
- `VERIFY`, `BACKUP TO`, `VACUUM` (atomic), `ANALYZE`, `SHOW STATS`.
- Rich SQL: JOINs, subqueries, CTEs, window functions, `UPSERT`, `RETURNING`,
  triggers, views, stored procedures.
- JSONB, XML/XPath, Spatial and Range types; HASH/RANGE/LIST partitioning.
- Parallel query execution, cost-based optimizer; H3 skiplist secondary index.
- RBAC, row level security; C/Delphi DLL API with 57 exports (`vdbapi`).

**Not in the v3 engine yet** (each raises an explicit `ecUnsupported` error
instead of returning silently wrong results): the v3 engine behind the TCP
server (`REPLICATION ... TCP`; file-mode log shipping works) and
`ARCHIVE WAL RESET` (the v3 change log is persistent and cannot be turned
off — PITR capability is preserved).

**Implemented but not covered by the current gates:** `AS OF`/PITR, file-mode
replication, zone maps/pruning and `ALTER DATABASE KEY`. They work on v3, but
the old per-feature gates (`pitrchk`, `replchk`, `prochk`) were removed
together with the old `tests/gates` tree and nothing in
[Test status](#test-status) re-tests them. Treat that list as "needs a gate
before relying on it". `SAVEPOINT` / partial rollback used to be on this list;
`sql_features` now covers them, along with `ON CONFLICT`, `VACUUM`, `REINDEX`,
`ANALYZE`, CTEs, window functions and `ALTER TABLE ... RENAME`.
The v2 engine (MVCC) stays in the tree as a **read-only/migration** path.

Writing a new application? See [UYGULAMA_GELISTIRME.md](UYGULAMA_GELISTIRME.md)
(Turkish).

---

## Architecture

```
SQL text → VDbParser → VDbAst → VDbExecutor → VDbTable → IVDbBackend → .odb
                                                            ├─ VDbBackendV3 → VDbPageEngine (v3, default)
                                                            └─ VDbBackendV2 → VDbCore (v2, read-only/migration)
```

| Unit | Role |
|---|---|
| `VDbFactory.pas` | **Application entry point**: `VdbOpen` / `VdbOpenOrCreate` / `VdbOpenWithPassword` |
| `VDbBackendApi.pas` | `IVdbBackend` contract (the SQL layer never sees the concrete engine) |
| `VDbPageEngine.pas` | v3 page engine (4 KB pages, WAL, recovery, `.idx` cache) |
| `VDbPageStore.pas` | Page store, file growth, byte-range locking |
| `VDbBackendV3.pas` | v3 implementation of `IVdbBackend` |
| `VDbBackendV2.pas` | v2 adapter for `IVdbBackend` (migration/legacy) |
| `VDbCore.pas` | v2 append-only key/value engine — **legacy, read-only** |
| `VDbTable.pas` | Schema, indexes, FKs, constraints, partitioning |
| `VDbAst.pas` | Type-safe AST model |
| `VDbParser.pas` | Tokenizer + recursive-descent parser |
| `VDbExecutor.pas` | Filtering, JOINs, grouping, sorting, window functions |
| `VDbSql.pas` | Public facade: `TVSql.Exec` |
| `VDbMigrate.pas` | v2 → v3 copy + byte-for-byte verification |
| `VDbWal.pas` | v2 write-ahead log (legacy) |
| `VDbSkipList.pas` | H3 skiplist index (rank/span) |
| `VDbCrypt.pas` | AES-256, GCM, key management |
| `VDbCryptoCore.pas` / `VDbKdf.pas` | Pure-Pascal crypto core and KDFs (no external DLL) |
| `VDbNet.pas` | VDBS TCP protocol |
| `VDbSqlServer.pas` | TCP SQL server |
| `VDbClientNet.pas` | TCP SQL client |
| `VDbJson.pas` | JSON import/export |
| `VDbDataSet.pas` | Lazarus/Delphi `TDataSet` bridge |

### On disk

All data lives in `<name>.odb`. While the database is open it also has
`<name>.odb.wal` (crash recovery) and `<name>.odb.gen` (shared change counter
and byte-range locks); a clean close checkpoints the WAL and removes both, so
a closed database is a single file again. Opening `.odb` alone works, and the
engine recreates the helpers. Copying only `.odb` while the database is open
or crashed loses WAL commits — use `BACKUP TO` for a live portable copy.

Change logging (`.odb.log/`, used for PITR and replication) is off by default
and only appears when `ChangeLogEnabled` is set; `KeepIdxOnClose` optionally
keeps an `.idx` open-speed cache. Measured sizes, reasoning and the gate that
verifies all of this:
[ON_DISK_LAYOUT.md](docs/engineering/ON_DISK_LAYOUT.md).

Keeping the WAL in its own file *while the engine is running* is a deliberate
crash-safety choice, not an unfinished feature: folding it into `.odb` would
put a half-written page and its log record in the same file. The `.odb` format
is unchanged (version 5); a v5 file is never converted. Older v3/v4 files open
and are upgraded to v5 on a writable open, exactly as before.

---

## Quick start

### Build

```bash
# Windows (Lazarus 4.6+, FPC 3.2.4) - C API library
lazbuild -B vdbapi.lpi
# other projects: vdbcli.lpi, vdbmig.lpi, vdbserver.lpi

# Linux/macOS
./build_lib.sh
```

### First query (Pascal)

New code does not depend on the concrete engine type; the entry point is
`VDbFactory`. `VdbOpenOrCreate` creates the file as **v3** when it is missing
and opens it otherwise. An existing **v2** file is refused by default
(migration: `vdbmig`, see [GOC_V2_V3.md](GOC_V2_V3.md)).

```pascal
uses VDbBackendApi, VDbFactory, VDbTable, VDbSql;

var
  Be: IVdbBackend;
  Tb: TVTableDb;
  DB: TVSql;
  R: TSqlResult;
begin
  VdbOpenOrCreate('veritabani.odb', Be);   // out parameter (see note)
  Tb := TVTableDb.CreateBackend(Be);
  DB := TVSql.Create(Tb);
  try
    Tb.Open('.');
    DB.Exec('CREATE TABLE product (id INTEGER PRIMARY KEY, name TEXT, price FLOAT)', R);
    DB.Exec('INSERT INTO product (name, price) VALUES (''Laptop'', 15000)', R);
    DB.Exec('SELECT name, price FROM product WHERE price > 1000', R);
    // R.Cols, R.Rows, R.Data
  finally
    DB.Free;
    Tb.Free;
    Be := nil;                             // closes the engine (releases the file lock)
  end;
end;
```

> **Why an `out` parameter?** In FPC 3.2.4 a function **returning** an
> `IVdbBackend` leaves an extra reference on the result, so `Be := nil` does
> not close the engine and the same process cannot reopen the file ("file in
> use"). The `out` parameter form releases the reference exactly. Details are
> in the `VDbFactory.pas` header.

Encrypted file: `VdbOpenWithPassword(Path, Password, Be)`. Opening without the
password, or with a wrong one, is refused.

API details and SQL usage: [usage.md](usage.md)

---

## Test status

Last verified state (2026-11-17, Linux x86_64 and Windows i386, `tests/run_gates.sh`):

| Gate | Result |
|---|---|
| `sql_stubs` | 25 PASS / 0 FAIL |
| `sql_matrix` | 61 / 0 |
| `sql_fuzz` | 5 / 0 |
| `sql_differential` | 33 / 0 (live PostgreSQL comparison not run: `pg=not-run`) |
| `crypto_core` / `crypto_base64` / `crypto_kat` / `selftest_builtin` | PASS |
| `fixtures_builtin` | PASS |
| `wal_crash` / `kv_wal` | PASS |
| `backup_restore` | 25 / 0 |
| `page_integrity` | 14 / 0 |
| `btree_integrity` | 152 / 0 |
| `perf_baseline` | 16 / 0 |
| `single_file` | 35 / 0 |
| `region_stream` | 13 / 0 |
| `multiproc` | 17 / 0 (two real processes: concurrent writer, stale-cache refresh, SIGKILL) |
| `crash_points` | 24 / 0 (deterministic crash injection at 7 checkpoint/commit stages) |
| `integrity_check` | 32 / 0 (`vdbcheck` 4 modes, read-only proof, corruption categories) |
| `cache_metrics` | 21 / 0 (hit ratio, dirty pages, flush counters actually move; MetricsText + SHOW STATS) |
| `format_compat` | 28 / 0 (v3/v4 upgrade, v6 refused, torn migration refused, file untouched) |
| `portability` | 29 / 0 (own-platform round trip, byte-for-byte copy, second independent write differs only in volatile metadata, schema written with LF) |
| `multi_writer` | 12 / 0 (two sessions on one file: WAL LSN strictly increasing, side files survive a second close, own rows kept, 12/12 durable, backup+restore 18/18) |
| `bench_report` | 35 / 0 (18 categories, P50/P95/P99/max, CSV+meta, memory and WAL size, correctness checks per category) |
| `sql_features` | 32 / 0 (SAVEPOINT / ROLLBACK TO / RELEASE, ON CONFLICT DO NOTHING\|DO UPDATE, VACUUM, REINDEX, ANALYZE, CTE, window functions, ALTER TABLE RENAME) |
| `limits` | 18 / 0 (oversized SQL / INSERT / LIMIT rejected with `ecLimit`, data intact afterwards, documented ceilings) |
| `cache_pressure` | 8 / 0 (8-page pool over a ~100-page table: full scan and one-transaction update stay correct, pool never exceeds its size, real evictions, data durable after reopen) |
| `page_corrupt` | 8 / 0 (every data page body byte-flip, bad magic and a wrong page image on the normal read path all raise a controlled `ecCorrupt`; a good copy of the file still scans perfectly) |
| `server_failure` | 16 / 0 (connection cap refuses with `kapasite dolu`, garbage bytes and a bogus 96 MiB length prefix do not kill the server, `Stop` with a live connection returns, the file reopens intact) |
| `server_harden` | 24 / 0 |
| `btree_disk` | 78 / 0 (separate on-disk B+Tree page format: standalone `VDbBTreeDisk.pas`, **not wired into** the v5 engine file format, WAL or recovery, so the v5 format and recovery behaviour are unchanged. 4096-byte pages, 32-byte header (`PageNo`/`Kind`/`Level`/`NKeys`/`Flags` plus a per-page CRC), slotted cells packed backwards from the page end, leaf cell 16 bytes (`Key:QWord + Val:QWord`), internal cell 12 bytes (`Key:QWord + Child:LongWord`) with cell 0 unused-key and leftmost-child, routing rule "largest `i` with `Key_i <= K`". **Shadow paging**: no page is updated in place, changed pages are copied to new page numbers up the root path, and the meta page is written last as the **commit point**; two A/B meta pages, the valid one with the highest `Seq` wins. BD1-BD18 cover insert/find/update with an ordered `Walk`, reopen with a clean `Verify` without shrinking the file (57,344 -> 57,344 B), deleting half then reopening, descending 2000 and shuffled 3000/6000, a 6000-probe `NextAfter` lower-bound scan identical to the sorted list, split-heavy 6000 keys (height 2, 36 leaves), churn fill measured honestly (`yaprak=36 hucre=6000 doluluk=96000/147456`, ~65%), page reclamation (75 -> 75 pages, no counter bloat), **torn meta** (corrupting the newest meta still opens the previous 300-key tree with the newer 300 invisible), the **crash point** (`OnBeforeMeta` copies the file just before the meta write; the copy reads all of the previous 200 keys = no data loss), CRC-only corruption (`Verify` fails while reads still find 500/500), structural corruption (`Verify` fails and the read path raises a controlled `EBtdError`, never an access violation) and a truncated file (`EBtdError` instead of silently building a new tree). The gate found and this commit fixed three real defects: Windows `fmCreate` reopening **truncating** the file, a double free in the constructor exception path, and `Verify` leaking exceptions on a corrupt page. Identical output on Windows and Linux) |
| `sql_scale` | 34 / 0 (SQL executor scale measurement, two tiers: 100,000 rows `t(id INTEGER PRIMARY KEY, b INTEGER, v TEXT)` and 1,000,000 rows `m(id INTEGER PRIMARY KEY, v TEXT)`. Covers bulk load + `COUNT`, point reads, `WHERE` + projection, `ORDER BY`/`LIMIT`, `OFFSET`, `COUNT`/`SUM`/`AVG`/`MIN`/`MAX`, `GROUP BY` + `HAVING`, `JOIN` against a 100-row dimension table, 1000-row `UPDATE` and `DELETE`, a 300-op mixed insert/update/delete run, a 5000-row transaction committed and another rolled back (no ghost rows), reopen + full `VERIFY`, and 1M reads with and without `LIMIT`. Measured: 100k insert 656 ms (Windows i386) / 1213 ms (Linux x86_64) with a 3,997,696 B file; 1M insert 6547 / 11849 ms, file 37,543,936 B, heap delta 43,084 / 43,704 KB; 1M LIMIT-less `SELECT *` 516 / 900 ms returning all 1M rows (first, middle and last value checked one by one), 1M `ORDER BY id LIMIT 100` 859 / 1212 ms. Correctness is measured separately from speed: `SUM(id)` = 5,000,050,000, `MIN`/`MAX` = 1/100000, `AVG(id)` = `50000.5`, `GROUP BY b` 10 groups x 10,000, `HAVING COUNT(*) > 20000` -> 0 and `>= 10000` -> 10, `JOIN` 100 matches, `OFFSET 99997 LIMIT 3` -> 99998..100000. **Honest measurement limit**: `yigin_delta_kb` is the `TotalAllocated` delta, not RSS, and block reuse affects it; SS20 proves the instrument is not blind by allocating 8 MB (7812 KB measured, 95% of expected). The result-set cap `VDB_MAX_RESULT_ROWS` = 2,000,000 (v3.37) is measured **below** the cap; materialising above it would need ~GB in a 32-bit gate and is covered by `tests/limits` L4 instead, so this is not a "2M-row gate". The root cause of the LIMIT-less memory number was not investigated and there is no streaming. The gate found no new engine defect; the only fix was its own instrument (a dead `TotalCommitted` metric removed). See `docs/engineering/SQL_SCALE.md`) |
| `sql_index_scale` | 45 / 0 (SQL index scale on 100,000 and 1,000,000 row tables: primary-key point reads and their plan (`Index Scan using t_pkey`), the no-index plan (`Seq Scan`), secondary-index equality and range after `CREATE INDEX` (`Index Only Scan using ix_t_w`), duplicate key rejection (`ecUniqueViolation`) with no ghost row, duplicate `UPDATE` rejection, `UPDATE`/`DELETE` visible through the index, a 300-op mixed insert/update/delete run, `REINDEX`, `VACUUM`, correctness after `VACUUM` and after reopen, full `VERIFY`, `SHOW INDEXES FROM t`, a bare `SHOW INDEXES` raising `ecSyntaxError`, and a corrupted `.odb.idx` side file still returning correct rows from a scan with no data loss. Measured (Windows/Linux): 100k insert 688/1028 ms; 100k `CREATE INDEX` 172/237 ms; 1M insert 6625/11083 ms; 1M `CREATE INDEX ix_m_v` 1016/1700 ms; 1M indexed point read 0/1 ms; first indexed query after reopen (index rebuild) 1203/1586 ms; 24/49 bytes per row of index memory; `.odb.idx` 1,083,868 B at 100k and 10,985,254 B at 1M on both platforms. **Honest limits**: `yigin_delta_kb` is the `TotalAllocated` delta, not RSS, and the 100k index build measured **-104 KB** on Windows (allocator block reuse), so only the 1M per-row figure is reported. Secondary indexes still live in the in-memory `FMemIdx`/`TVDbBTree`, `.odb.idx` is only a rebuildable cache and never a data source, and `VDbBTreeDisk.pas` is **not wired** into the v5 engine file format, so this gate does not measure a disk index: "VDB uses a disk index" is false today. The default `.idx` deletion behaviour is unchanged; the gate opts in via `KeepIdxOnClose`. The 10M tier did not run. See `docs/engineering/DISK_BTREE_DESIGN.md`) |
| `soak` | 20 / 0 (embedded-engine soak over an open `TVDbBackendV3`: a 2,000-row table with per-turn churn (100 inserts + the 100 oldest deletes + one update, so live rows stay 2,000), 25 s by default (`VDB_SOAK_SECONDS`, 5..86400), a forced `Checkpoint(True)` every `VDB_SOAK_CP` turns and a close/reopen every `VDB_SOAK_REOPEN` turns. Sampled every turn: heap (`TotalAllocated` delta, **not** RSS), file descriptors/handles, threads, WAL bytes, directory bytes, latency p50/p95. SO1-SO17 lock warm-up and final live counts, zero workload errors, at least 5 samples, heap first-vs-last window mean growth <= 8192 KB, FD/handle mean growth <= 4, thread mean growth <= 2, file growth <= 8 MB at a fixed workload, p95 <= 20000 ms, the WAL cap, a full `VERIFY` after close, the count after reopen, the last inserted row readable, and completion; **SO15a-d** is the F-21 regression (200 live rows, 40 turns x 20 inserts/deletes, no errors, readable after reopen) and **SO16/SO17** is the F-22 regression (`COUNT(*)` == `COUNT(*) WHERE id > 0` == `COUNT(DISTINCT id)` after every checkpoint and every reopen). **Honest limits**: this is an **embedded-engine** soak, not the network-server soak; the gate runs 25 s and a real 1 h / 6 h / 24 h soak was **not run**, so no long-run leak claim is made; the heap figure is not RSS. The gate found and this commit fixed two real engine defects: **F-21** (a saturated heap directory made `Insert` return `False` silently) and **F-22** (after a reopen a page still on the free list was re-indexed as a heap page, then handed out by `AllocPage` and `PageInit` zeroed its live cells, silently losing committed rows). Both now have explicit regression checks in this gate) |
| `auth_throttle` | 16 / 0 (per-user and global failed-login penalty: threshold, lockout, window, `AuthReset`, case sensitivity, empty user ignored; the window and lockout are now measured on a **monotonic** `GetTickCount64` clock (v3.49, F20) so a wall-clock step neither extends a lockout nor opens the throttle early) |
| `disk_full` | 16 / 0 (short write / hard write fault on page, meta and **WAL** writes all raise a controlled `ecIOError`; the frame stays dirty, `ROLLBACK` and later commits work, a failed commit leaves **no ghost rows** in the same session (`COUNT(*)` equals the durable state), checkpoint succeeds once the fault clears, reopen + `VERIFY` clean) |
| `txn_limit` | 18 / 0 (300 short transactions and 75 rollbacks counted exactly; nested `BEGIN`, bare `COMMIT` and bare `ROLLBACK` are documented no-ops; one writer reservation per file gives a controlled `mesgul` under a short busy timeout and completes after release; reopen 578 rows + clean `VERIFY`) |
| `oom` | 9 / 0 (an allocation failure surfaces as a controlled `EOutOfMemory` on both the read and the write path; page allocation is atomic, so a failed growth never publishes a page number, a failed commit leaves no ghost rows, checkpoint succeeds and a reopen returns 200 rows with a clean `VERIFY`) |
| `btree_scale` | 15 / 0 (1,000,000 keys in one in-memory B+Tree: height 4, 14,965 leaves, 66/96 average leaf fill, invariants clean, `All()` ascending, 8,000 random finds, `CountRange`/`RankBefore` analytic, per-operation cost grows only 3.75x on Windows / 4.55x on Linux for 10x data; deleting half and re-inserting keeps leaves at 1.00x; on disk 6,000 rows -> delete 90% -> `VACUUM` reclaims 1.45 MB of 1.60 MB **on both platforms** (1,601,536 -> 151,552 bytes), count stays exact, re-insert does not balloon the file, reopen + `VERIFY` clean. The gate caught two real engine defects fixed in v3.43: a file descriptor leaked on every UNIX open, and a failed file swap that still reported success — which is why Linux used to report a `VACUUM` gain while reclaiming nothing) |
| `wal_limit` | 19 / 0 (hard WAL ceiling `WalMaxBytes`, default 64 MiB: 100 autocommit inserts stay far under the cap and the relief checkpoint runs (`checkpoint 0 -> 11`); a 250-row **single** transaction at `VAL_LEN=6000` is refused at commit with `ecLimit` and the message names the cap (`WAL boyu siniri asildi (2090928 bayt > 300000 bayt)`); the refused transaction leaves no ghost rows, `COUNT(*)` stays 100, a small write immediately afterwards succeeds (no refusal livelock), the WAL comes back under the cap, every previously committed row still reads correctly, the same transaction commits with `WalMaxBytes := 0`, writes resume after an explicit checkpoint, and a reopen returns 355 rows plus a clean `VERIFY`. Identical output on Windows and Linux) |
| `net_fuzz` | 39 / 0 (network fuzz against the real PostgreSQL wire server on loopback in trust mode, `MaxConns=256` so capacity is never the failure mode: 15 attack families plus a seeded deterministic loop, every one followed by a check that a **valid** client still completes startup and runs `SELECT 1` — startup lengths `70000` and `2^31-1`, a truncated startup, lengths `0`/`4`/`0xFFFFFFFF`, an unknown protocol code, 512 random bytes, 30 random message types after a valid startup, `Q` with length `64MB+1`, `Q` with length `3`, a declared-but-truncated `Q` body, NUL-less/control-byte/empty queries, 20 consecutive `SSLRequest`s answered `N` and then a real query on the same socket, 40 short junk connections, a 120-iteration seeded mutation loop with an alive check every 20 iterations, malformed extended protocol (`P`/`B`/`E`/`D`, each followed by `Sync` and then a real query), and 4 threads x 8 concurrent fuzz iterations. Identical output on Windows and Linux) |
| `tls_client` | 6 / 0 (Linux; skipped on Windows without OpenSSL DLL) |

That is **43 gates** on Linux (plus two OpenSSL opt-in gates skipped when
`VDB_CRYPTO_DLL` is unset) and **42 gates** on Windows (`tls_client` skipped).
The live PostgreSQL comparison is **not** one of those gates: it is a separate
CI job `sql_differential_postgres` (`.github/workflows/ci.yml` +
`tests/sql_differential/run_pg.sh`) that never runs in the default gate matrix,
exits **77 (SKIP)** when `psql` or the connection is unavailable, and has not been
run in this environment (`pg=not-run` remains the default-gate truth).
Gate documents: [docs/engineering/](docs/engineering/).

```bash
# Linux / macOS / Git Bash: build and run every gate
tests/run_gates.sh /tmp/vdbgates
```

`tests/run_gates.sh` runs and builds every gate itself.
`tests/gates/*` and `tests/sql/sqltest` were removed with the old tree;
the SQL behaviour gate is now `sql_stubs` + `sql_matrix`.

---

## Performance

Full methodology, measurements and the SQLite comparison:
[speedtest.md](speedtest.md)

Highlights (1,000,000 rows):

| Operation | Time |
|---|---|
| `COUNT(*)` | 800 ms |
| `SELECT *` | 1,579 ms |
| `SUM(id)` | 2,265 ms |
| PK point lookup | 0 ms |
| `ScanAll` | 437 ms |
| 1M INSERT (single transaction) | 55.84 s (~17,907/s) |

Single-row (autocommit) writes, 20,000 rows, default `SyncWrite=True`:

| Operation | Before | After |
|---|---:|---:|
| `INSERT` | 3.70 ms/row | **0.430 ms/row (2,324/s)** |
| `UPDATE` (PK) | 6.94 ms/row | **0.387 ms/row (2,585/s)** |
| `DELETE` (PK) | 6.87 ms/row | **0.374 ms/row (2,673/s)** |

Details and root causes: [speedtest.md](speedtest.md#5-single-row-writes-autocommit--2026-10-24).
Because single-row writes now append, dead regions accumulate; the engine can
reclaim them with optional **automatic compaction** (`AutoCompactEnabled`,
**off by default**; `AutoCompactRatio=0.35`, `AutoCompactMinBytes=4 MB`;
when enabled, attempted at commit time only if the threshold is crossed).

H3 skiplist (100,000 rows): 100 × (`UPDATE` + indexed `COUNT(*)`) takes
**0.39–0.42 ms per cycle**, down from 24.99 ms — about **60–64x** faster.

### v3.0/v3.1 page engine (200,000 rows, same harness, median)

`benchcmp --backend=v2|v3`, 200k rows × 3 columns, same machine, back to back:

| Metric | v2 | **v3.0** | **v3.1** |
|---|---:|---:|---:|
| Data file (`.odb`) | 19.3 MB (96.4 B/row) | **15.5 MB (77.6 B/row)** | **15.5 MB (77.6 B/row)** |
| `+.odb.idx` (derived open cache) | — | +3.5 MB | +3.5 MB |
| **Total on disk** | **19.3 MB** | **19.0 MB** | **19.0 MB** |
| Open | 984 ms | **32 ms** | **27.8 ms** |
| PK point lookup | 6.25 µs | 6.25 µs | **5.13 µs** |
| Bulk INSERT | 4.46 µs/row | 6.64 µs/row | **5.79 µs/row** |
| Autocommit INSERT | 0.431 ms/row | 0.557 ms/row | **0.449 ms/row** |
| `COUNT(*)` | 31 ms | 62 ms | **0.1 ms** |

v3.0 opens the database **~31x** faster and shrinks the data file by **19.5 %**;
together with the `.odb.idx` it writes next to it (deletable, derived cache) the
total on disk shrinks by only **1.2 %**. The `.idx` is **always written** (v3.1
removed the v3.0 "skip above 50 MB" threshold: it is a derived, deletable cache,
so the size limit bought nothing while forcing a full scan on large databases
at open). PK and parse costs match v2.

v3.1 closed v3.0's three regressions: `COUNT(*)` **62 → 0.1 ms** (live per-table
counter), autocommit **0.557 → 0.449 ms** (only the pages changed by the
transaction go to the WAL; measured 63,373 → 8,252 B per commit), bulk INSERT
**6.64 → 5.79 µs** (256 KB file-growth chunks; page-engine writes 1.88 →
1.32 µs). What is left on autocommit is the durability floor: a single fsync
measures **0.330 ms**. File size did not change. Measurements and root causes:
[speedtest.md](speedtest.md#9-v30-page-engine--v2-and-v3-on-the-same-scale-2026-10-25).

### SQLite comparison (200,000 rows, median of 3, 2026-11-07)

`tests/bench/sqlitecmp.lpr` runs VDB v3 and SQLite 3.54.0 in the same process,
same data, same SQL, same disk. SQLite uses `journal_mode=DELETE` and
`synchronous=FULL`; VDB uses its defaults.

| Workload | VDB | SQLite | VDB/SQLite |
|---|---:|---:|---:|
| PK point / range SELECT | 22.2 / 30.5 us | 49.5 / 52.3 us | **0.45x / 0.58x (faster)** |
| `COUNT(*)` | 0.05 ms | 6.23 ms | **0.002x (faster)** |
| Autocommit PK UPDATE / DELETE | 0.52 / 0.43 ms | 1.81 / 1.80 ms | **0.29x / 0.24x (faster)** |
| Bulk INSERT | 10.78 us/row | 0.83 us/row | 13.0x slower |
| `SUM/AVG` / `GROUP BY` / `ORDER BY ... LIMIT` | 59.5 / 118.9 / 461.7 ms | 13.9 / 51.8 / 56.1 ms | 4.3x / 2.3x / 8.2x slower |
| File size (200k rows) | 17.7 MB | 10.3 MB | 1.72x larger |

VDB is ahead in 5 of 13 timed stages and behind in 8. Full method, per-stage
spread and root-cause discussion:
[speedtest.md section 10](speedtest.md#10-sqlite-comparison-after-p-144p-148-2026-11-07).

---

## Project layout

```
VDb*.pas            Engine units
tests/              Persistent gates (tests/run_gates.sh)
vdbapi.*            DLL / C API project
vdbcli.*            CLI
vdbserver.*         TCP server
vdbmig.*            v2 -> v3 migration tool
examples/           Sample projects
yonetim/            GUI admin
docs/               Architecture, engineering, security and migration notes
```

---

## Requirements

- Lazarus 4.6+ / Free Pascal 3.2.4 (recommended); sources also compile with
  FPC 3.2.2 (the Windows unit there lacks `MOVEFILE_WRITE_THROUGH`, which
  `VDbSync.pas` defines locally)
- No third-party crypto dependency: AES-256, SHA-256, HMAC, PBKDF2 and
  Argon2id are implemented in pure Object Pascal inside the repository
  (`VDbCryptoCore.pas`, `VDbKdf.pas`). No external DLL is required.
- Windows: `lazbuild`; Linux/macOS: `fpc` + `lazbuild`

---

## Security

- [SECURITY.md](SECURITY.md) — how to report a vulnerability (GitHub
  Security Advisories) and which risks are already accepted.
- [docs/security/THREAT_MODEL.md](docs/security/THREAT_MODEL.md) — trust
  boundaries, STRIDE table, and a risk register (`R-01`…) with the code
  evidence for each item. Open items include RAM DoS in the VDBS protocol,
  no TLS or login throttling in VDBS, and no query cost limits.
- [docs/security/SBOM.md](docs/security/SBOM.md) +
  [docs/security/vdb.cdx.json](docs/security/vdb.cdx.json) — component
  inventory (CycloneDX). No third-party package graph: the only optional
  surfaces are OpenSSL (opt-in crypto provider / TLS) and user-supplied
  plugins.
- [docs/engineering/RC_REVIEW.md](docs/engineering/RC_REVIEW.md) — release
  candidate assessment: what the gates prove, what skill §16 items are
  only partly done, and which risks would block a VDBS deployment.
- [CHANGELOG.md](CHANGELOG.md) — what changed in the v3 hardening series.

This project does not claim to be "production ready" or security-audited.
The builtin crypto paths are pure Pascal: they have not been independently
reviewed and are not as hardened against cache-timing side channels as
OpenSSL (accepted risk R-07, `docs/architecture/CRYPTO_ADR.md` EK-B).

---

## License

Open source. See the `LICENSE` file for details.
Third-party notices: [NOTICE](NOTICE).
