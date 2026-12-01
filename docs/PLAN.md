# Implementation plan: CPU vs GPU PostgreSQL, three phases

Status: implemented. The first (pilot) run was later removed from the repository; its findings are summarised in the final report.

## 0. Rules that apply to every phase

1. **Parity.** CPU and GPU instances get identical container limits (CPUs, memory, shm), identical `postgresql.conf` apart from the one extension line, identical data, indexes, statistics, cache state and client load. No arm gets more workers or memory. If a tool needs its own tuning knobs, they are listed in the report.
2. **Gates before numbers.** A phase does not produce comparison numbers until three gates pass:
   - results are identical between arms (hash of each query result);
   - GPU use is proven under the benchmark's own session settings (plan node *and* non-zero GPU utilisation);
   - a stability soak shows zero CUDA errors, zero GPU-service crashes, zero aborted clients, zero crash recoveries.
3. **Pinned versions.** Every extension is pinned to a commit or tag. The image digest, driver, CUDA version and config diff are stored with the results.
4. **GPU choice.** The GPU in the widest PCIe slot (set `GPU_INDEX` in `.env`). `00-preflight` refuses a GPU with a link narrower than x8.
5. **Isolation.** Docker containers on 127.0.0.1 only. No other database or container on the machine is touched.
6. **Cleanup only after verification.** Data volumes and images are purged by an explicit `99-down.sh --purge` after you approve a phase's results. Reports are never purged.
7. **Disk budget.** 40 GB per phase. Check free space first (`00-preflight`).

## 1. Phase 1: read-only analytics, PG-Strom vs CPU

**Question:** for read-only analytic SQL on API logs, does PG-Strom beat the same PostgreSQL on the CPU, and when?

| Step | What | Done when |
|---|---|---|
| 1.1 | Build image from PG-Strom master pinned at `0beff1d` (fixes upstream issue #1059, the misaligned-address crash). Also try a CUDA 13 build | Image starts, GPU 0 detected, kernels compile |
| 1.2 | Reuse the loaded 50M and 2M datasets (data fingerprints already match) | Fingerprints unchanged |
| 1.3 | **Calibration:** parallel workers 0, 2, 4, 8, applied identically to both arms; choose one common value | Table of results kept; common value fixed |
| 1.4 | **Gates:** result equality, offload proof, 30-minute stability soak | All pass |
| 1.5 | **Matrix** (below), warm and cold, 3 repetitions on 2M and 2 on 50M | `summary.csv` complete, 0 failures |
| 1.6 | CPU spot-check to confirm drift is under about 5% | Within tolerance |
| 1.7 | `REPORT.md` for this phase | Written and reviewed by you |

**Matrix.** Each query runs on 2M rows at 1, 8, 32 clients and on 50M rows at 1, 4, 8, 16, 32 clients.

| ID | Query | Purpose |
|---|---|---|
| Q1 | Recent logs of one service (index lookup) | Control: stays on CPU |
| Q2 | 7-day range scan, arithmetic filters, scalar aggregates | GpuScan |
| Q3 | Full-table GROUP BY service with filtered counts | GpuPreAgg |
| Q4 | Join to `endpoints`, group by group | GpuJoin |
| A1 | GROUP BY service, region: count, sum, avg, min, max, stddev, variance, corr | Many aggregates |
| A2 | GROUP BY user_id (about 2M groups) | High-cardinality hash |
| A3 | GROUP BY extract(hour) + service with FILTER counts | Expression grouping |
| A4 | Three-table join with filter and aggregates | Multi-way join |
| A5 | Per-row heavy arithmetic (power, sqrt, mod, CASE) summed per group | Compute-bound |
| A6 | Top 20 endpoints by total bytes | Sort and limit |
| N1, N2 | percentile_cont(0.95); count(DISTINCT user_id) | Negative probes, 1 and 8 clients |

Dropped from the pilot: transactions, events, streams and plain mixed workloads (the GPU is not involved).

**Verified from the PG-Strom source:** count, sum, avg, min, max, stddev, variance, covar/corr/regr, extract, power, sqrt, mod, LIKE. Not found: `date_trunc`, percentiles, count(DISTINCT). Each query's plan is checked before it is locked.

**Deliverables:** `phase1-readonly-pgstrom/REPORT.md`, `results/summary.{csv,md}`, plans, environment stamp.

## 2. Phase 2: concurrent read/write/update/delete, pg_bolt vs CPU

**Question:** when analytic reads run while rows are inserted, updated and deleted, how does a GPU-resident snapshot (pg_bolt) compare with plain PostgreSQL, in speed and in freshness?

pg_bolt (`craton-co/pg-bolt`, Apache-2.0) is 11 days old at v0.2.0 and caches tables as Arrow snapshots in VRAM, queried through its own functions. So this phase measures **staleness and refresh cost as well as speed**.

| Step | What | Done when |
|---|---|---|
| 2.0 | **Verification gate:** read the project's MVCC and cache docs, build v0.2.0 for the RTX 5090, load a small table, compare results with Postgres | Builds and returns correct results, otherwise Phase 2 stops and is reported as not testable |
| 2.1 | Same container limits and config as the CPU arm | Config diff recorded |
| 2.2 | Load the 50M table into VRAM; record load time and VRAM use | Recorded |
| 2.3 | Gates: result equality at a quiet point, offload proof, stability soak | Pass |
| 2.4 | Concurrent workload (below) | Complete, no failures |
| 2.5 | `REPORT.md` | Reviewed |

**Workload.** Readers run the same analytic queries as Phase 1. Writers run at a fixed rate in parallel: inserts of new logs, updates of status columns, deletes of expired rows. The reader and writer counts step up together.

| Measure | How |
|---|---|
| Read throughput and p50/p95/p99 | pgbench logs |
| Write throughput and latency, lock waits, timeouts | pgbench logs, `pg_stat_activity`, `pg_locks` |
| **Staleness** | Rows the snapshot does not yet show, plus age of the oldest missing change |
| **Refresh cost** | Time and VRAM spike of each `sync_table`, and its effect on reads |
| Correctness | After a quiet point, snapshot results equal Postgres results. Invariants on the writer tables |
| Failure and recovery | VRAM exhaustion, container restart, behaviour of the cache afterwards |

**Option:** a third arm with PG-Strom (live data, no snapshot) on the same workload. It reuses the Phase 1 image, costs little, and answers whether a snapshot approach is better than a live one.

## 3. Phase 3: vectors, PGPU vs CPU pgvector

**What PGPU actually is** (from its README): an extension that computes k-means centroids on the GPU (NVIDIA cuVS) and hands them to the **VectorChord** extension for a faster index **build**. It does not accelerate queries. So this phase compares **index build time and the resulting quality**, not GPU query speed. PGPU is AGPL-3.0 and needs CUDA 13.1 and cuVS.

| Arm | Index | Build |
|---|---|---|
| A | pgvector HNSW | CPU |
| B | pgvector IVFFlat | CPU |
| C | VectorChord (vchord) | CPU centroids |
| D | VectorChord (vchord) | **GPU centroids via PGPU** |

C versus D is the like-for-like GPU comparison. A and B are the "normal CPU pgvector" baseline.

| Step | What | Done when |
|---|---|---|
| 3.0 | **Verification gate:** build PGPU with CUDA 13.1 + cuVS for the RTX 5090, build a 10k-vector index, check results | Builds and returns correct neighbours |
| 3.1 | Generate deterministic vectors: 768 dimensions, 1M and 5M rows (5M is about 15 GB, so disk is checked first). Exact ground truth for 1,000 queries | Fingerprint stored |
| 3.2 | Build each index with parity of memory and workers. Record build time, centroid time, index size, peak memory | Recorded |
| 3.3 | Query runs: QPS and p50/p95/p99 at 1, 8, 32 clients, `recall@10` at several probe/ef settings | Curves complete |
| 3.4 | Compare at equal recall (for example 0.95), not at equal parameters | Table written |
| 3.5 | `REPORT.md` | Reviewed |

**Expectation to state up front:** queries run on the CPU in all four arms. The GPU can only win on build time, and only if the centroid step dominates it. Recall must be reported next to every speed number.

## 4. Proposed folder structure

```
pg-gpu-benchmark/
├── README.md                    overview, phase index, how to run
├── LICENSE
├── .gitignore  .env.example
│
├── docs/
│   ├── PLAN.md                  this file
│   ├── METHOD.md                parity rules, gates, how to read results
│   └── DECISIONS.md             why GPU 0, why these pinned versions, known issues
│
├── common/                      shared by all phases
│   ├── lib/                     lib.sh, runlib.sh (docker helpers, pgbench runner, variants)
│   ├── tools/                   preflight.sh, gpu-bandwidth.sh, h2d_bandwidth.cu,
│   │                            env-stamp.sh, analyze.py
│   └── docker/                  conf/common.conf, shared entrypoint.sh
│
├── phase1-readonly-pgstrom/
│   ├── README.md   REPORT.md    (REPORT written at the end of the phase)
│   ├── compose.yml  .env.example
│   ├── docker/                  Dockerfile, conf/role-cpu.conf, conf/role-gpu.conf
│   ├── sql/                     schema, generator, hot table, queries/ (q1..q4, a1..a6, n1..n2)
│   ├── workloads/               pgbench scripts
│   ├── scripts/                 up, load, gates, calibrate, run-matrix, compare, down
│   └── results/                 gitignored: raw/, plans/, summary.csv, summary.md
│
├── phase2-concurrent-rw-pgbolt/ same layout; workloads/ has readers/, writers/
├── phase3-vector-pgpu/          same layout; sql/ has vectors/, indexes/, recall/
```

## 5. Order of work and cost

| Phase | Build and gates | Main run | Disk |
|---|---|---|---|
| 1 | about 1 h | about 3.5 h | reuse about 22 GB of existing data |
| 2 | about 2 h (includes pg_bolt verification) | about 3 h | about 12 GB per arm |
| 3 | about 2 h (includes PGPU and cuVS build) | about 3 h | 1M: about 8 GB, 5M: about 30 GB |

Phase 2 starts only after you approve Phase 1's results, and Phase 3 after Phase 2's. Between phases the previous phase's data volumes are purged only with your approval.
