# Phase 2: concurrent reads and writes: CPU vs pg_bolt vs PG-Strom

**Manual trigger only.** Nothing starts this phase automatically. Run `scripts/run-phase2.sh --start` when you are ready.
Status: **run on 2026-12-01.** Results and findings are in [REPORT.md](REPORT.md).

Question: while analytic queries read a table that other sessions insert into, update and delete from, how does a GPU
snapshot cache (pg_bolt) compare with plain PostgreSQL, in speed AND in freshness?

## What pg_bolt is (and what to check)
`craton-co/pg-bolt` v0.2.0, Apache-2.0, 11 days old when this was written, 2 stars. It copies tables into Arrow snapshots held in
GPU memory and offloads queries with a CustomScan. Per its docs, DML/DDL are tracked by hooks that mark a cached table dirty,
and `bolt.sync_table` refreshes it. **Unknown until Gate 2.0:** whether a read after a write returns current data (by falling
back or reloading) or stale data. Gate 2.0 tests that on a small table.

Build facts found while preparing (verify at Gate 2.0):
* pg-bolt needs the sibling crate `craton-bolt` at `../bolt` with version `0.12.x`. Its README mentions 0.13.0, which does not
  satisfy that requirement, so the Dockerfile uses the 0.12.1 source from crates.io.
* The docs show a PostgreSQL 17 / CUDA 12.6 Docker build; this phase uses PostgreSQL 16 (feature `pg16`).
* The README reports validation on an RTX 2060 only. An RTX 5090 (sm_120) is untested by the authors.

## Steps
| Script | Purpose |
|---|---|
| scripts/10-build.sh | build the image (Rust + CUDA, several minutes) |
| scripts/00-verify-pgbolt.sh | **Gate 2.0**: builds, results equal CPU on a quiet table, offload tier, correctness after writes without a sync |
| scripts/20-load.sh cpu / gpu / strom | deterministic `api_logs_live` (2.5M rows); on the gpu arm also loads it into VRAM (fails loudly if it cannot) |
| scripts/00-verify-strom.sh | **Gate 2.1** (non-blocking): PG-Strom arm results equal CPU after writes, plan has a GPU node |
| scripts/40-run-concurrent.sh cpu / gpu / strom | readers + rate-limited writers at 1/1, 4/2, 8/4, 16/8; with `BOLT_SYNC_EVERY=10` the pg_bolt snapshot is refreshed every 10 s; 1 Hz staleness sampler on the gpu arm; integrity and agreement checks after every run |
| scripts/60-analyze.sh | results/summary.{csv,md} and results/phase2-extra.md (integrity, staleness, refresh cost, faults) |
| scripts/run-phase2.sh --start | all of the above, in order, stopping at a failed gate |
| scripts/99-down.sh [--purge --yes] | stop; optionally delete this phase's volumes and image |

## Measures
Reader throughput and p50/p95/p99, writer throughput and latency, lock waits, staleness (live row count minus the count seen with
pg_bolt enabled), refresh cost, VRAM use, behaviour at the VRAM cap (`pg_bolt.max_vram_mb=20480`), and consistency (no duplicate ids) after each run.

## Parity
Same container limits, same `common.conf`, same data and write rate on both arms. The only difference is `shared_preload_libraries`
(pg_bolt on or off) and the pg_bolt settings in `docker/conf/role-gpu.conf`.

## Arms
| Arm | Container | Result label | What it is |
|---|---|---|---|
| CPU | pgb-cpu | cpu | plain PostgreSQL 16 |
| pg_bolt | pgb-gpu | bolt | GPU snapshot cache. The main subject of this phase |
| PG-Strom | pgb-strom | strom | reads the live heap, no snapshot. Phase 1's image (`pg-gpu-bench:pg16-strom-0beff1d-cuda13.2`, CUDA 13.2), never rebuilt here |

All arms: same container limits, same `common.conf`, same data, same session `max_parallel_workers_per_gather=$PW`, same write rate.
Only `shared_preload_libraries` differs (`docker/conf/role-*.conf`). Arms run one at a time. The pg_bolt image uses CUDA 12.9 and the PG-Strom image CUDA 13.2; this is disclosed in the report.
Skip the PG-Strom arm with `ARMS="cpu gpu"` (in `.env` or the environment).
The PG-Strom arm has its own non-blocking gate (`00-verify-strom.sh`, Gate 2.1): equal results after writes and a GPU node in the plan. If it fails, that arm is skipped and reported.
Phase 1 found that PG-Strom's GPU service can crash under concurrent GPU queries (findings 001-003). Crashes in this arm are recorded as failures, not hidden: see `faults.all.txt` and the integrity file.

## Write integrity (is everything the writers do actually landing?)
After every run, on every arm, `40-run-concurrent.sh` checks the table against PostgreSQL's own counters (`pg_stat_user_tables`):
1. no duplicate ids;
2. original rows left (`id < 1e9`) = `LIVE_ROWS` minus rows deleted;
3. rows added by the writers (`id >= 1e9`) = inserts counted by PostgreSQL;
4. inserts, updates and deletes all happened (> 0).
Result lines (`PASS`/`FAIL` with the numbers) go to `results/concurrent/<arm>/integrity.all.txt`. A crash-recovery resets the counters and shows up as a FAIL, which is intended.
On the GPU arms a second check compares, right after the writers stop, the accelerated result with the same query run with the extension off (`agreement.all.txt`).
For pg_bolt a mismatch means a stale snapshot; the check then times `bolt.sync_table` and confirms the refresh fixes it.

## What pg_bolt can run (v0.2.0, measured here)
* Entry point: `bolt.query(sql)` (the transparent planner hook did not engage; see REPORT.md). The reader scripts for the pg_bolt arm are generated from `workloads/readers/` by `scripts/gen-bolt-readers.sh`, so every arm runs the same SQL.
* Supported: single-table `count/sum/avg/min/max/stddev`, `WHERE`, `CASE`, `%`, single-column `GROUP BY`, `ORDER BY <column>`.
* Not supported: joins, multi-column `GROUP BY`, `round`, `FILTER`, `sqrt/power`, `::numeric`, `now()`, `ORDER BY 1`.
* A table can be loaded only if its Arrow form is under 256 MiB (about 3M rows of this schema), so `LIVE_ROWS=2500000`.
* The snapshot is empty after every restart of the instance; load it again with `bolt_load` (see `scripts/arms.sh`).
