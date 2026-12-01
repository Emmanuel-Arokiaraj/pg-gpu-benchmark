# Phase 1 report: read-only analytics, PostgreSQL on CPU vs PostgreSQL with PG-Strom (GPU)

Run date: 2026-12-01. Raw data: `results/` (gitignored). Machine-readable results: `results/summary.csv`, `results/summary.md`.

## 1. Motive

**Question:** for read-only analytic SQL on API request logs, does PG-Strom (GPU offload for PostgreSQL) beat the same PostgreSQL on the CPU, for which query shapes, at what concurrency, and is it safe to run?

Why this phase exists: the pilot compared the two but had unfair or unstable parts. Its "stable GPU" setting turned out to run two queries on the CPU, and its GPU runs crashed under concurrency. Phase 1 repeats the comparison with:

* **Identical configuration on both sides.** No extra memory, no extra workers for either.
* **Gates before numbers.** Results must be identical, GPU use must be proven, and the GPU must survive a stability test before any timing is trusted.
* **Complex aggregates added** (grouping, expressions, joins, compute-heavy, high-cardinality), plus negative probes for things PG-Strom does not offload.
* **No GPU-irrelevant tests.** Transactions, events and streams from the pilot are dropped because the GPU is not involved in them.

Not covered here: concurrent writes (Phase 2) and vectors (Phase 3).

## 2. Benchmark setup

| Item | Value |
|---|---|
| Instances | Two PostgreSQL 16.15 instances from one Docker image, run one at a time. `cpu`: no extension. `gpu`: `shared_preload_libraries='pg_strom'`. This single line is the only config difference |
| PG-Strom | master commit `0beff1d` (fixes upstream issue #1059) plus one host-build patch (`docker/patches/`), built with CUDA 13.2, Apache Arrow 23.0.1 |
| GPU | one NVIDIA RTX 5090 (32 GB) in a PCIe x16 slot, 57.8 GB/s host-to-device measured. A second GPU in an x4 slot was rejected as 9x slower for data transfer. No GPUDirect Storage (GeForce card), so every scan goes through the page cache and PCIe |
| Limits per instance | 16 CPUs, 28 GB memory, 2 GB shared memory. Client (pgbench) runs in its own container with 6 CPUs |
| Shared config | `common/docker/conf/common.conf`: `shared_buffers=8GB`, `work_mem=64MB`, `jit=off`, 16 parallel workers max. Same on both |
| Parallel workers per query | 8 on both instances (chosen by calibration, see 3.3) |
| Data | `api_logs`: 50,000,000 rows (10 GB table + 5.2 GB indexes). `api_logs_2m`: 2,000,000 rows. Plus `endpoints` (512 rows) and `services` (64 rows). Deterministic generator: hash-based, skewed service load, heavy-tailed latency, about 2% 5xx |
| Data identity | 50M fingerprint `28bfe6b1fcc0f69ebe3157c43972fe16`, 2M fingerprint `f0463b8539459bd5a448f7720ffa80cf`, identical on both instances and identical to the pilot |
| Isolation | containers bound to loopback only, no other database or container touched |

### Queries

| ID | Shape | Expected |
|---|---|---|
| Q1 | one service, one hour, index lookup, `LIMIT 100` | stays on CPU (control) |
| Q2 | 7-day window, arithmetic filters, scalar aggregates | GPU scan |
| Q3 | full scan, `GROUP BY service`, filtered count | GPU scan + aggregate |
| Q4 | join to `endpoints`, group by endpoint group | GPU join |
| A1 | group by service and region: count, sum, avg, min, max, stddev, variance | many aggregates |
| A2 | group by `user_id` (about 2M groups), top 100 | high-cardinality aggregate |
| A3 | group by hour-of-day and service, filtered counts | expression grouping |
| A4 | three-table join with filters and aggregates | multi-way join |
| A5 | heavy per-row arithmetic (sqrt, power, mod, CASE) summed per group | compute-bound |
| A6 | top 20 endpoints by bytes | sort + limit |
| N1, N2 | `percentile_cont(0.95)`; `count(DISTINCT user_id)` | not offloaded (negative probes) |
| C1 | `corr`, `covar_pop`, `regr_slope` | correctness probe (a finding, not a timing) |

## 3. Method

1. **Gate 1, data identity.** Row counts and fingerprints must match on both instances.
2. **Gate 2, offload proof.** For every query, under the benchmark's own session settings: the CPU plan has no GPU node, the GPU plan has one where expected, GPU utilisation is above zero during the run, and the result hash is the same on both instances.
3. **Calibration.** Parallel workers 0, 2, 4, 8 on both instances, three queries at 1 and 16 clients. The best CPU value was applied to both sides so the CPU gets its best setting and the GPU gets no disadvantage. The GPU's own best (2 workers) is reported separately as a disclosed extra row.
4. **Gate 3, stability.** Each query alone: 2M table at 32 clients, 50M table at 8 clients, 20 s each, zero GPU faults and zero aborted clients required (blocking). Then a mixed-workload soak, 12 minutes (non-blocking: failure is reported as a finding).
5. **Matrix.** For each variant, table and query: restart the instance, one cold run, 8-client warm-up, then warm runs. 2M table: 1, 8, 32 clients, 3 repetitions of 15 s. 50M table: 1, 4, 8, 16, 32 clients, 2 repetitions of 20 s. Statement timeout 180 s. Medians across repetitions are reported.
6. **Variants:** `cpu`; `gpu` (identical settings); `gpu_pwbest` (GPU with 2 workers); `gpu_off` (GPU instance with PG-Strom disabled, measuring the cost of merely loading the extension).
7. **Unstable queries.** `q2_range` and `n2_distinct` crashed the GPU service at 4 or more clients in earlier tests, so on the GPU they run only at 1 and 2 clients, plus one recorded crash probe at 4 clients.
8. **Definitions.** Speedup = CPU p50 latency / GPU p50 latency. qps ratio = GPU queries per second / CPU queries per second. "GPU used" = average GPU utilisation above 1% during the run.

## 4. Results

### 4.1 Gates

| Gate | Result |
|---|---|
| G1 data identity | PASS, fingerprints identical to the pilot |
| G2 offload and equality | PASS for 12 of 13 queries (GPU node present where expected, results identical). **`c1_covariance` returned different results on CPU and GPU (finding 001)**. `n2_distinct` also gets a GPU node although it was expected to stay on the CPU |
| G3 per-query stability | PASS, zero fault markers and zero aborted clients with each query alone |
| G3b mixed soak | **FAIL** (non-blocking): GPU service crashed, 18 new fault markers, 5 runs with aborted clients (finding 003) |
| Calibration | CPU best at 8 workers, so 8 on both sides. GPU's own best: 2 workers |

### 4.2 CPU vs GPU, 50M rows (warm, median, identical settings)

qps = queries per second. Ratio above 1 means the GPU is faster.

| Query | 1 client CPU → GPU | ratio | 8 clients CPU → GPU | ratio | 32 clients CPU → GPU | ratio |
|---|---|---|---|---|---|---|
| A3 time bucket | 0.20 → 2.20 | **11.0x** | 0.68 → 2.45 | 3.6x | 1.65 → 3.23 | 2.0x |
| A5 compute-heavy | 0.80 → 2.45 | **3.1x** | 1.20 → 2.83 | 2.4x | 1.92 → 3.60 | 1.9x |
| A1 multi-stat | 1.35 → 2.40 | 1.8x | 2.02 → 2.77 | 1.4x | 2.27 → 3.62 | 1.6x |
| A6 top-N | 1.65 → 2.58 | 1.6x | 2.33 → 2.88 | 1.2x | 2.40 → 3.62 | 1.5x |
| Q3 full scan group | 1.70 → 2.55 | 1.5x | 2.40 → 2.80 | 1.2x | 2.40 → 3.58 | 1.5x |
| Q4 join + group | 1.77 → 2.60 | 1.5x | 4.85 → 2.83 | **0.58x** | 6.90 → 3.60 | **0.52x** |
| A4 3-way join | 1.75 → 2.58 | 1.5x | 4.55 → 2.85 | **0.63x** | 6.47 → 3.62 | **0.56x** |
| A2 high-cardinality | 0.20 → 0.15 | **0.75x** | 0.55 → 0.40 | 0.73x | CPU not measurable on this host; GPU: all 66 requests hit the 180 s timeout | |
| Q2 range scan | 3.73 → 2.62 | 0.70x | GPU run only at 1 client (unstable) | | | |
| Q1 index lookup | 7,567 → 7,647 | 1.0x | 42,232 → 41,079 | 1.0x | 81,061 → 78,679 | 1.0x |
| N1 percentile, N2 distinct | 1.0x (stay on CPU) | | | | | |

### 4.3 CPU vs GPU, 2M rows (1 / 8 / 32 clients)

| Query | 1 client | 8 clients | 32 clients |
|---|---|---|---|
| A3 time bucket | **20.2x** | 3.6x | 3.2x |
| A5 compute-heavy | 4.4x | 2.2x | 2.2x |
| A6, Q3 | 2.6x | 1.2x, 1.1x | 1.1x |
| A1 | 2.6x | 1.2x | 1.1x |
| Q4, A4 joins | 1.3x | 0.46x, 0.45x | **0.33x, 0.34x** |
| A2 high-cardinality | **0.17x** | **0.07x** | 0.21x |
| Q2 | 0.66x (1 client) | | |

### 4.4 Other observations

* **Latency floor on the GPU.** At 1 client every scan query on 50M rows takes 385 to 415 ms on the GPU whether it is a simple count or a heavy computation, and GPU throughput stays at about 2.4 to 3.6 qps at every concurrency level. This suggests the limit is moving the 10 GB table through the page cache and PCIe, and a single GPU service, not the arithmetic. It is an inference, not measured per stage.
* **CPU scales, GPU does not.** CPU throughput rises with clients on the join queries (Q4 1.8 to 6.9 qps), so the GPU's advantage disappears or reverses past 4 clients for joins. For scan aggregates the GPU keeps a smaller edge at 32 clients, with better tail latency (A1 p99 at 32 clients: 24.7 s CPU vs 15.3 s GPU).
* **Cold start.** First run after restart: A3 5.3 s on CPU vs 0.45 s on GPU, so the GPU benefit is not just a warm-cache effect.
* **GPU worker count does not matter.** Running the GPU with its own best (2 workers) gave the same throughput as 8 workers (for example A1 at 32 clients: 3.60 vs 3.62 qps).
* **Extension overhead.** With PG-Strom disabled on the GPU instance, results match the CPU within about 0 to 8% (`gpu_off` rows; one cold run was 12% faster, which is noise). Loading the extension has no measurable cost.
* **VRAM use.** Up to 19.3 GB across runs.
* **Consistency with the pilot.** The pilot found 2.2x to 2.8x for a single-client full-table aggregate. Phase 1 gives 1.5x to 1.8x for the comparable queries under fair settings, and larger gains for the expression and compute queries.

### 4.5 Findings (problems with the software itself)

| ID | Finding | Evidence |
|---|---|---|
| 001 | **Wrong results.** PG-Strom's `corr`/`covar`/`regr` give different values than PostgreSQL for two different columns (corr about 0.52 on the GPU vs about 0.00 on the CPU). Those functions were removed from A1 and tested in C1 | `findings/001-*.md`, Gate 2 `c1_covariance` mismatch on both tables |
| 002 | **GPU service crashes** on filter-plus-aggregate scans (`q2_range`) at 4 or more clients, and on `count(DISTINCT)` at 8 clients on 50M rows. All clients are dropped while PostgreSQL restarts | `findings/002-*.md`, `results/gates/crashprobe.txt` |
| 003 | **Mixed concurrent GPU workload crashes the GPU service** even though each query is clean alone | `findings/003-*.md`, mixed soak |

Crash behaviour in the main matrix: the GPU runs recorded 92 fault markers over the whole run. Runs with aborted clients on the GPU: 2M `q2_range` at 1 client (2), `q3_errors_full` and `q4_join_group` at 8 clients (9 each), `a6_topn` at 32 clients (33), and 2M `a5_compute` in the 2-worker variant (9). The 50M `a2_highcard` aborts at 32 clients are statement timeouts, not crashes.

### 4.6 Data-validity caveats

* **Disk filled up during the first CPU run.** On the 50M table the CPU runs of `a2_highcard` and `a3_timebucket` at 16 and 32 clients aborted with "No space left on device" (query temp files). These cells were re-run afterwards on a host with about 47 GB free (`scripts/56-rerun-diskfull.sh`, with a disk watchdog; the superseded runs are kept in `results/invalid-diskfull/`):
  * `a3_timebucket` at 16 and 32 clients, CPU and GPU: **valid now**. 16 clients: CPU 0.95 qps (p50 39 s) vs GPU 2.67 qps (p50 6.7 s), 2.8x. 32 clients: CPU 1.65 qps (p50 110 s) vs GPU 3.23 qps (p50 13.3 s), 2.0x.
  * `a2_highcard` at 16 clients: CPU 0.93 qps vs GPU 0.80 qps, **0.86x**. The "3.6x GPU win" in the first run was an artefact of the invalid CPU number. The GPU is slightly slower here, not faster.
  * `a2_highcard` at 32 clients on the CPU is **not measurable on this host**. A first attempt consumed about 40 GB of temp space within minutes and was stopped. On the CPU the high-cardinality group-by needs tens of GB of spill space at 32 clients, which is itself a sizing finding. The GPU result at 32 clients (all requests time out after 180 s) stands.
  * `a3_timebucket` on the CPU at 32 clients also spilled heavily (free disk dipped to about 11 GB during the re-run), so give CPU instances generous temp space for such workloads.
* **Environment stamp.** `results/environment.txt` records `PW=4`, the default before calibration; the runs themselves used 8 on both sides, as stated in `results/calibration/chosen.env`.
* **Sampling.** Q1 latency percentiles come from a 5% sample of transactions.
* **Repetitions.** Two repetitions on the 50M table limit confidence in small differences (within about 10%).

## 5. Summary

1. **Where the GPU wins:** single-client scans and aggregates on 50M rows, especially expression grouping (A3, up to 11x at 1 client, still 2.0x at 32 clients), compute-heavy arithmetic (A5, about 3x) and ordinary grouped aggregates (A1, A6, Q3, about 1.5 to 1.8x). On the smaller 2M table single-client wins are larger (up to 20x for A3).
2. **Where it does not help:** index lookups (Q1, no change), percentiles and distinct counts (not offloaded), and anything that PostgreSQL already parallelises well across many clients.
3. **Where it is worse:** joins (Q4, A4) from 4 clients upward (about half the CPU throughput), the high-cardinality group-by (A2, 0.07x to 0.86x and a timeout at 32 clients), and the Q2 range scan.
4. **Concurrency:** GPU throughput is flat at about 2.4 to 3.6 qps regardless of client count and query. The CPU scales with clients, so the GPU advantage shrinks or turns negative as concurrency rises.
5. **Reliability is the main concern.** PG-Strom returned a wrong result for covariance functions (001), and its GPU service crashed under concurrency (002, 003), dropping every client and restarting the database. The crashes come from device-side assertions in PG-Strom's own CUDA code and reproduce with CUDA 12.9 and 13.2, with 0 parallel workers, and with identical config on both sides. The cause is probably in PG-Strom or its support for this GPU and driver combination, but that is not proven: no other PG-Strom version or GPU was tried.
6. **Recommendation:** treat PG-Strom as suitable only for a dedicated, low-concurrency analytics database where scans of large tables dominate and the occasional crash and restart is acceptable, after checking its results against PostgreSQL. It is not a safe general accelerator for a shared, concurrent workload on this stack. Keep join-heavy and many-client reporting on the CPU.

### Next steps

* Optionally measure `a2_highcard` at 32 clients on the CPU on a host with 60 GB or more of free temp space.
* Report findings 001 to 003 upstream with `findings/repro/`, and retry on a released PG-Strom version.
* Review these results, then start Phase 2 (concurrent read and write) manually.
