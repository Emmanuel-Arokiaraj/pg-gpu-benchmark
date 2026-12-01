# Phase 2 report: concurrent reads and writes on a GPU: pg_bolt and PG-Strom vs plain PostgreSQL

Run date: 2026-12-01. Raw data: `results/` (gitignored). Tables: `results/summary.md`, `results/phase2-extra.md`.
Phase 1 (read-only analytics, PG-Strom) is in `../phase1-readonly-pgstrom/REPORT.md`.

## 1. Motive

**Question:** while analytic queries read a table that other sessions insert into, update and delete from, how do the two GPU approaches compare with plain PostgreSQL, in speed, in freshness and in safety?

* **PG-Strom** reads the live table (the heap), so it sees every committed write by design.
* **pg_bolt** keeps a copy of the table in GPU memory (a snapshot) and answers queries from the copy. That is fast to read in principle, but the copy has to be refreshed after writes.

Phase 1 showed that PG-Strom's GPU service can crash under concurrency. Phase 2 asks whether it still does when writes are running, and whether pg_bolt's snapshot design avoids that or has its own cost.

## 2. Benchmark setup

| Item | Value |
|---|---|
| Arms | `cpu`: plain PostgreSQL 16. `strom`: PostgreSQL 16 + PG-Strom (master `0beff1d`, CUDA 13.2, the Phase 1 image). `bolt`: PostgreSQL 16 + pg_bolt v0.2.0 (commit `e8c654f`, CUDA 12.9, built with current stable Rust), snapshot never refreshed. `bolt_sync`: same, refreshed every 10 s with `bolt.sync_table` |
| Parity | Identical container limits (16 CPUs, 28 GB, 2 GB shared memory), identical shared PostgreSQL config, identical data, identical write load, identical parallel workers per query (4). Only `shared_preload_libraries` differs. One extra pg_bolt-only setting is disclosed below (shared-memory ring size) |
| GPU | one NVIDIA RTX 5090 (32 GB) in a PCIe x16 slot. The same GPU for both extensions |
| Data | table `api_logs_live`, **2,500,000 rows** (about 216 MB as Arrow), plus `endpoints` and `services`. Fingerprint `1658c84948978da357e3586961cc9238`, identical on all arms. Reloaded from scratch before every run |
| Why 2.5M rows | pg_bolt v0.2.0 cannot load a table larger than 256 MiB (as Arrow) in one go: a hard-coded `max_chunked_payload_bytes` that is not a setting. The 10M-row table planned first (865 MB) failed to load. All arms use 2.5M rows so the comparison is fair |
| Writers | one pgbench process, rate-limited to **200 transactions/s in total**, mix 5 inserts : 3 updates : 1 delete (delete removes the 5 oldest rows). About 6,600 inserts, 4,000 updates and 6,700 deletes per 60 s run |
| Readers | four single-table aggregates, **identical SQL on every arm**: `q3` group by service with a conditional count, `a1` count/sum/avg/min/max/stddev per service, `a5` arithmetic-heavy sum, `r4` filtered group by region. Chosen from the SQL subset pg_bolt supports (see 4.5) |
| Entry point | `cpu` and `strom` run the SQL as is. `bolt` runs the same text through `SELECT * FROM bolt.query($$...$$)`, pg_bolt's explicit GPU entry point |
| Levels | readers/writers 1/1, 4/2, 8/4, 16/8; 60 s per run, 2 repetitions per level, 30 s statement timeout |

## 3. Method

1. **Gate 2.0 (pg_bolt, blocking).** Builds and loads on the RTX 5090; every reader query through `bolt.query()` equals PostgreSQL's result; after writes and a refresh it equals PostgreSQL again. Result: **PASS**.
2. **Gate 2.1 (PG-Strom, non-blocking).** Results equal CPU on a 2M-row table before and after writes, and the plan contains a GPU node. Result: **PASS** (at 300k rows it fails to offload, PostgreSQL's cost model keeps small tables on the CPU).
3. **Run.** For each arm and level: restart the instance, reload the data, start writers (200 tx/s) and readers together, run 60 s, twice.
4. **Write integrity after every run, on every arm.** From PostgreSQL's own insert/update/delete counters: no duplicate ids; original rows left = rows loaded minus rows deleted; rows added by writers = inserts counted; inserts, updates and deletes all happened.
5. **Extension agreement after every run.** pg_bolt: the snapshot's `count`, `sum(bytes_out)`, `sum(latency_ms)` against PostgreSQL's, then refresh time and re-check. PG-Strom: extension on vs off.
6. **Staleness sampler (pg_bolt).** Once a second: rows in PostgreSQL vs rows the snapshot returns.
7. **GPU faults.** New CUDA/assertion/crash markers in the server log per run.

## 4. Results

### 4.1 Reader throughput and latency (mix of the 4 queries)

qps = queries per second. p50/p99 in ms. "fail+abort" = clients that failed or aborted.

| Readers / writers | Arm | qps | p50 | p99 | fail+abort | GPU util avg |
|---|---|---|---|---|---|---|
| 1 / 1 | cpu | **20.4** | 54.5 | 58 | 0 | n/a |
| | strom | 18.0 | **44.9** | 359 | 0 | 34% |
| | bolt | 12.8 | 96.8 | 147 | 0 | 8% |
| | bolt_sync | 9.2 | 72.1 | 453 | 0 | 23% |
| 4 / 2 | cpu | **48.9** | **91.2** | 117 | 0 | n/a |
| | strom | 22.4 | 164.5 | 348 | 0 | 43% |
| | bolt | 14.0 | 257.2 | 684 | 0 | 9% |
| | bolt_sync | 12.3 | 218.6 | **6,825** | 0 | 7% |
| 8 / 4 | cpu | **46.2** | **124.8** | 577 | 0 | n/a |
| | strom | 2.7 | 167.6 | 271 | **18** | 67% |
| | bolt | 14.5 | 334.2 | 3,588 | 0 | 9% |
| | bolt_sync | 14.8 | 307.0 | 4,092 | 0 | 10% |
| 16 / 8 | cpu | **47.2** | **278.0** | 727 | 0 | n/a |
| | strom | 0.5 | 362.6 | 397 | **34** | 59% |
| | bolt | 14.8 | 327.5 | 8,671 | **12** | 9% |
| | bolt_sync | 14.5 | 337.1 | 8,672 | **13** | 9% |

**Plain PostgreSQL was the fastest arm at every level except 1 reader, where PG-Strom's median latency was slightly better (44.9 vs 54.5 ms) with a much worse tail (p99 359 vs 58 ms).** pg_bolt throughput is flat at about 13 to 15 qps whatever the number of readers, which is 0.3 to 0.6 of the CPU.

### 4.2 Writers

The writers held the 200 tx/s target on every arm and level, except PG-Strom at 4 writers (18 tx/s, 10 clients aborted, the GPU service crashed).

Write p99 latency (ms) while the readers run:

| Writers | cpu | strom | bolt | bolt_sync |
|---|---|---|---|---|
| 1 | 8.7 | 6.9 | 6.1 | 3.8 |
| 2 | 20.6 | 6.3 | 9.4 | 1.9 |
| 4 | 37.9 | crashed | 1.9 | 2.1 |
| 8 | 41.0 | 2.2 | 5.6 | 1.8 |

On the CPU arm the readers keep the machine busy (about 66 to 69% CPU) and writers wait for CPU time. With the readers on the GPU the CPU stays almost idle (6 to 10%) and write tail latency drops by up to 20x. This is the one clear benefit of a GPU in a mixed workload here: it frees the CPU for the writers.

### 4.3 pg_bolt freshness

* **The snapshot is stale after writes.** `bolt.query()` returned the old data in 91 to 97% of the one-second samples where enough samples were collected. Right after the writers stopped, the snapshot differed from PostgreSQL in all 16 runs, for example `sum(bytes_out)` 81,934,790,229 in the snapshot vs 81,720,417,260 in PostgreSQL. Nothing warns the reader: no error, no flag.
* **A refresh fixes it, and costs seconds.** `bolt.sync_table` made the snapshot equal PostgreSQL's in all 16 runs. It took about 6.7 s when idle and 8 to 12 s under load, for 2.5M rows (0.65 s for 300k rows in Gate 2.0). That is a full re-read of the table, so it grows with table size.
* **A 10-second refresh interval does not keep up.** At that cost only 1 to 3 refreshes completed per 60-second run. The snapshot still lagged at the end of every run.
* **Refreshing hurts reads.** `bolt_sync` p99 at 4 readers was 6.8 s, against 0.68 s for `bolt` without refresh.
* Row-count staleness is a weak measure here because inserts and deletes run at the same rate and cancel in the count (mean rows behind: -127 to +226). The sums in the post-run check are the reliable evidence. At 16 readers the sampler got only 3 samples per run because the GPU queue was saturated.

### 4.4 Integrity and faults

| Arm | Integrity runs passed | Faults |
|---|---|---|
| cpu | 8 of 8 | none |
| bolt | 8 of 8 | none |
| bolt_sync | 8 of 8 | none |
| strom | 6 of 8 | 4 of 8 runs had new GPU fault markers (17 in total), 26 over the whole arm |

* **No lost or doubled writes on any arm** (no duplicate ids, original and inserted row counts consistent) in every run where the counters survived.
* **The two PG-Strom failures** (8 readers / 4 writers, both repetitions) are crashes: the GPU service died, PostgreSQL restarted every backend, and the statistics counters used by the check were reset. The check could not confirm the write counts. No duplicate ids were found. Treat those two runs as "integrity not verifiable", not "data lost".
* **PG-Strom hangs after a crash.** At 16 readers the GPU service was left wedged: reads timed out after 30 s (27 timeouts), and a plain query with the extension on never returned until the backend was terminated by hand (the check after both 16-reader runs).
* pg_bolt never faulted, but at 16 readers 12 to 13 reader clients were cancelled after waiting more than the 30 s statement timeout in its queue.

### 4.5 Findings about pg_bolt v0.2.0 and PG-Strom

| ID | Finding |
|---|---|
| P2-1 | **pg_bolt's transparent planner hook never engaged.** Plain SQL gets no pg_bolt plan node, and `bolt.explain_tier` says "Hybrid" for every query tried, including a two-integer-column test table. Only the explicit `bolt.query()` function uses the GPU. It is not a drop-in extension: applications must call a function and receive JSON rows |
| P2-2 | **Stale reads without warning.** `bolt.query()` returns the snapshot as of the last load or sync. Writes do not change it |
| P2-3 | **256 MiB limit per table load.** A hard-coded limit allows about 3M rows of this schema. Tables larger than that cannot be loaded at all in v0.2.0 |
| P2-4 | **Limited SQL.** Not supported: multi-column `GROUP BY`, joins (qualified columns fail: "unknown table qualifier"), `round()`, `FILTER`, `sqrt`/`power`, `::numeric`, `now()`, ordinal `ORDER BY 1`. The Phase 1 queries could not be used as they were; the reader set was reduced to single-table aggregates |
| P2-5 | **The cache is lost on every restart.** After a restart `bolt.status()` shows `cached_tables: 0` and queries fail with "unknown table" until the tables are loaded again |
| P2-6 | **pg_bolt serves readers through one queue.** Throughput is flat at 13 to 15 qps and GPU utilisation about 9% whatever the number of readers, so the GPU is not the limit |
| P2-7 | **PG-Strom crashes with concurrent reads and writes** at 8 or more readers (same GPU-kernel assertion in `cuda_gpupreagg.cu` as in Phase 1, findings 002 and 003) and then leaves the service wedged |

### 4.6 Supplementary run: 10M rows, CPU vs PG-Strom (partial)

The first plan used 10M rows. pg_bolt could not load that table (P2-3), so the run was stopped and the table size reduced for all arms. The CPU arm finished at 10M and PG-Strom ran the first levels:

| Readers / writers | cpu qps | PG-Strom qps | note |
|---|---|---|---|
| 1 / 1 | 6.0 (p50 185 ms) | 8.4 (p50 106 ms) | PG-Strom 1.4x |
| 4 / 2 | 13.2 | 0.7 | GPU service crashed, 5 clients aborted |

This is consistent with the main run: a modest gain with one reader and a crash from 4 readers upward.

### 4.7 Caveats

* Two repetitions per level, so small differences (under about 10%) are not significant.
* GPU utilisation is sampled for the whole device, once a second. The CPU arm showed some GPU activity at 8 readers (17%, 7.4 GB in use) from something other than the benchmark; ignore GPU numbers for the CPU arm.
* pg_bolt used one setting the others do not: `pg_bolt.ipc_ring_slots = 64` (shared memory, not GPU memory), changed during troubleshooting. It did not fix the 256 MiB load limit, so the table size had to be reduced.
* The pg_bolt image was built with CUDA 12.9 and the PG-Strom image with CUDA 13.2.
* The 30 s statement timeout cancels slow clients; it applies to all arms equally.

## 5. Summary

1. **Plain PostgreSQL won on throughput and latency at 4 or more readers.** About 47 to 49 qps against 13 to 15 for pg_bolt and 0.5 to 22 for PG-Strom. At 2.5M rows an analytic aggregate takes only 50 to 300 ms on the CPU, so there is little for a GPU to speed up, and moving the data costs more than it saves.
2. **pg_bolt is fast to start but stale.** It never crashed, but its answers are out of date after writes without any warning. A refresh costs 7 to 12 s for 2.5M rows and a 10 s refresh interval does not keep up. With refreshes, read tail latency gets worse (p99 up to 6.8 s).
3. **pg_bolt v0.2.0 is not production-ready for this use.** The transparent hook is inert, queries must be rewritten into a small SQL subset and wrapped in a function call, the cache is empty after each restart, and tables over about 3M rows cannot be loaded.
4. **PG-Strom stays correct but unsafe.** Its answers always matched PostgreSQL's (it reads the live table), writes were never lost, but with 8 or more concurrent readers the GPU service crashed, dropped every client, and left later queries hanging.
5. **The GPU's real benefit in this test is for the writers.** Moving the readers off the CPU cut write p99 latency by up to 20x (41 ms to 2 ms at 8 writers), because the CPU was no longer saturated.
6. **Recommendation.** For a database with continuous writes, keep analytic reads on the CPU. If the CPU is saturated by reporting, a GPU approach would need (a) tolerance for stale data and a refresh job, for pg_bolt, or (b) acceptance of crashes and restarts, for PG-Strom. Neither is suitable for a shared production database at this version. Re-test when pg_bolt supports joins, larger tables and a working planner hook, and when PG-Strom's concurrency crash is fixed upstream.

### Next steps

* Report P2-1 to P2-4 to the pg_bolt project and P2-7 to PG-Strom with the repro scripts.
* If pg_bolt matters, re-test with a build that raises `max_chunked_payload_bytes` to load a 10M-row table.
* Phase 3 (vectors, PGPU) starts only when you trigger it.
