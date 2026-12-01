# PostgreSQL on a GPU: PG-Strom, pg_bolt and PGPU against plain PostgreSQL

Final report, complete (parts 1 to 8): **the test environment, the method, PG-Strom, pg_bolt, PGPU, the defects found, and the conclusions.** Everything measured in the three phases ran on this one machine, in
this configuration. Section 7 lists the defects found and the matching upstream issues; section 8 gives the conclusions.

## Benchmark time

All runs took place on **2026-12-01** (a first small trial, the "pilot", ran on 2026-11-30). Times are the machine's local clock. Setup work
before each run (image builds, data downloads, the first data loads) is **not** included in the run times.

| Phase | Extension(s) | Start | End | Run time | Notes |
|---|---|---|---|---|---|
| 1 | PG-Strom, read-only analytics | 00:49 | 05:51 | **5 h 01 min** | plus an 18-minute re-run of invalid cells (09:02 to 09:20) |
| 2 | pg_bolt and PG-Strom, concurrent reads and writes | 10:45 | 11:51 | **1 h 06 min** | final clean run; two earlier attempts the same morning (09:52 to 10:45) were superseded |
| 3 | PGPU, vector index build | 14:13 | 15:58 | **1 h 44 min** (elapsed) | about 1 h 36 min of measuring across the final runs; image build and checks before it. A later tuning run (section 6.8) took 40 min (17:28 to 18:08) |
| | **All three phases** | **00:49** | **15:58** | **15 h 09 min elapsed** | about **8 h of measuring** in the final runs; the rest is analysis, fixes and re-runs between phases |

Detailed stage timings are in section 3.6.

---

## What was tested

| Extension | What it claims to do | Phase |
|---|---|---|
| **PG-Strom** | Runs scans, joins and aggregates of ordinary SQL on the GPU, reading the live table | 1 (read-only analytics), 2 (with concurrent writes) |
| **pg_bolt** | Keeps a copy of a table in GPU memory and answers queries from the copy | 2 (concurrent reads and writes) |
| **PGPU** | Computes the k-means cluster centres of a vector index on the GPU (index **build** only) | 3 (vector index build and retrieval quality) |

Every extension is compared with **plain PostgreSQL 16 on the same machine**, in a separate container with the same limits and the same
settings. The only difference between arms is which extension is loaded.

---

## 1. The GPUs: GPU 1 and GPU 0

### 1.1 What the machine has

The machine has **two identical NVIDIA GeForce RTX 5090 cards** (32 GB each, compute capability 12.0, same driver). They are the same
silicon. They are **not** equivalent in this machine, because they sit in different PCIe slots:

| | GPU 0 | GPU 1 |
|---|---|---|
| Card | RTX 5090, 32 GB | RTX 5090, 32 GB (identical) |
| PCIe link | **Gen 5, x16** (16 lanes) | **Gen 4, x4** (4 lanes, in a x16-sized connector) |
| Measured host-to-GPU bandwidth (pinned memory, from inside a container) | **57.8 GB/s** | **6.5 GB/s** |
| Ratio | 1x | **about 9x slower** |
| Other role | free | the card the desktop session (login and display) runs on |
| Used for any reported result | **Yes, all of them** | **No** |

The bandwidth was measured with a small CUDA copy test run inside a container. The link figures come
from `nvidia-smi`. The x4 limit is a property of the motherboard slot, not of the card, the driver or the software.

### 1.2 Why it matters

A GPU computes only on data already in its memory, and here the data always has to cross PCIe first. For a scan-heavy query that transfer is the
work: moving the 50M-row table (5.2 GB) takes about **0.09 s on GPU 0** (57.8 GB/s) and about **0.8 s on GPU 1** (6.5 GB/s). These GPUs also have no
GPUDirect Storage (they are GeForce cards), so a scan always goes disk, page cache, host memory, PCIe, GPU.

**Rule for anyone repeating this:** check a GPU's PCIe link before trusting a GPU benchmark. A narrow slot can distort results by close to an order of
magnitude with nothing in PostgreSQL's logs to show it.

### 1.3 How GPU 1 came to be considered, and why it was dropped

* **Started on GPU 1.** The original script this work grew from targeted GPU 1, and the first trial runs (the "pilot", a small benchmark before the three phases) used it.
* **The numbers gave it away.** Every GPU scan of the 50M-row table (5.2 GB) took about 0.96 s whatever the query computed, which is what a transfer-bound system looks like: 5.2 GB at 6.5 GB/s is about 0.8 s.
* **Measured and switched.** A bandwidth test showed 6.5 GB/s for GPU 1 against 57.8 GB/s for GPU 0. GPU 0 was chosen (a fair test, and GPU 1 stays free for the desktop), and it has been the benchmark GPU in every phase since. The pre-run check now refuses a GPU whose link is narrower than x8.

### 1.4 What this means for the numbers

* **Everything reported in sections 4 to 6 was measured on GPU 0.** The pilot's GPU-versus-CPU numbers (taken on GPU 1) are superseded by Phase 1 and are not used.
* **The slow slot did not cause the PG-Strom failures.** The CUDA errors and GPU-service crashes were reproduced on both GPUs in the pilot.
* **GPU 1 was never benchmarked in full.** The 9x gap is a measured fact about the link; how it would translate to query times is an inference, not a result.
* **Even on GPU 0 the transfer floor shows.** PG-Strom's scans of the 50M-row table never dropped below about 385 to 415 ms: data movement, not computation, sets the lower bound.

---

## 2. The rest of the test environment

### 2.1 Host

| Item | Value |
|---|---|
| Machine | one single-socket Linux workstation, 24 hardware threads, 60 GB RAM, one NVMe disk (about 40 GB of it budgeted for this work, tight throughout) |
| Operating system | Linux, kernel 7.0 |
| GPU driver | 595.91 (CUDA 13.2 capable) |
| Container runtime | Docker 29.10 with the NVIDIA container runtime |
| GPUDirect Storage | not available (GeForce card) |
| Other workloads | the machine also hosts unrelated databases and containers. They were never touched, and no system configuration was changed |

### 2.2 Isolation and parity

| Item | Value |
|---|---|
| Containers | one PostgreSQL container per arm, built from one image per extension, bound to loopback only. Arms never run at the same time |
| Limits | each database container: 16 CPUs, 28 GB memory. The load-generating client runs in its own container with 6 CPUs, so its work does not eat the database's CPU budget. Shared memory 2 GB in Phases 1 and 2, 12 GB in Phase 3 (HNSW index builds need it), the same on both instances within a phase |
| PostgreSQL | 16.15 for the three phases of the main benchmark |
| Shared settings | one common configuration for every instance in every phase (`shared_buffers` 8 GB, `work_mem` 64 MB, `random_page_cost` 1.1, `jit` off, 16 parallel workers, and so on). Phase 3 adds `maintenance_work_mem` 8 GB and 15 parallel maintenance workers on both instances |
| What differs between arms | **only** `shared_preload_libraries` (and, in Phase 3, which index build function is called). The configuration difference between instances is recorded with each phase's results |
| Parallel workers per query | the same session setting on every arm of a phase (Phase 1: 8, chosen by calibration for the CPU; Phase 2: 4, uncalibrated) |
| Which GPU | GPU 0 for every GPU arm (section 1). Never both GPUs at once |

### 2.3 Software under test

| Arm | Version | CUDA | Notes |
|---|---|---|---|
| PG-Strom | master commit `0beff1d` (fixes an upstream misaligned-address crash) plus one small host-build patch | 13.2 | The release PG-Strom 6.1.0 with CUDA 12.9 was used in the pilot only |
| pg_bolt | v0.2.0 (commit `e8c654f`), Rust with pgrx 0.19.4, craton-bolt 0.12.1 | 12.9 | Built from source; Rust "stable" because pgrx needs a recent compiler |
| PGPU | v2.0.0 (commit `78a76fe`), built for PostgreSQL 16 against upstream pgrx 0.16.1 with a one-line fix to its cosine operator name | 13.1 | With VectorChord 1.1.1, pgvector 0.8.7 and NVIDIA cuVS 25.12 |

What had to be changed to build each extension is listed with its defects in section 7.

### 2.4 Data

| Phase | Data | Size |
|---|---|---|
| 1 | synthetic API-log table `api_logs` (deterministic generator, identical fingerprints on both instances), plus two small lookup tables | 50,000,000 rows (5.2 GB) and a 2,000,000-row copy for the small-table runs |
| 2 | the same table shape, with a mutable copy | 2,500,000 rows (10,000,000 attempted; pg_bolt cannot load more than about 3 million rows of this schema) |
| 3 | real embeddings with exact ground truth shipped by the dataset authors | 1,000,000 x 768 (Cohere) and 9,990,000 x 96 (DEEP) |

### 2.5 Gates (a result only counts if its gate passed)

| Gate | Checks | Blocking |
|---|---|---|
| G1 | the CPU and GPU instances hold byte-identical data (fingerprints) | yes |
| G2 | the GPU arm really offloaded (a GPU plan node or GPU activity) and its results equal the CPU's | yes |
| G3 | each query is stable under load for a few minutes without GPU errors | yes (Phase 1) |
| G3b | a mixed read/write soak | no (recorded as a finding) |
| 2.0 / 2.1 | Phase 2: pg_bolt correctness and refresh, PG-Strom correctness with writes | 2.0 yes, 2.1 no |
| 3.0 | Phase 3: PGPU builds a usable index on the GPU, verified against exact search | yes |

### 2.6 GPU memory used in each phase

Measured with `nvidia-smi` once a second on GPU 0 (32 GB), for every run. The figure is the **whole card's** used memory, so it includes the CUDA context and any memory pool the extension keeps after a query finishes. An idle card showed 15 MiB. "Peak" is the highest sample in any run of that group; "mean" is the average of the runs' means.

| Phase | Arm | Peak | Mean | What it was |
|---|---|---|---|---|
| 1 | PG-Strom, 50M-row table | **19.3 GB** (59% of the card) | 4.0 GB | highest for the time-bucket aggregate A3 |
| 1 | PG-Strom, 2M-row table | 9.6 GB | 4.2 GB | highest for the high-cardinality group A2 |
| 1 | PG-Strom, queries it did not offload (index lookup, percentile, `count(DISTINCT)`) | 0.64 GB | 0.64 GB | just the GPU service's own context |
| 2 | PG-Strom, 2.5M rows, with writers | 4.9 GB | 3.3 GB | peak at 4 readers |
| 2 | pg_bolt, no refresh | 9.5 GB | 4.4 GB | peak at 16 readers |
| 2 | pg_bolt, refresh every 10 s | 10.0 GB | 5.1 GB | peak at 16 readers |
| 2 | CPU arm | 15 MiB | | the GPU is idle (one run showed 7.4 GB from a process that was not part of this arm; unexplained, excluded) |
| 3 | PGPU index build (k-means), default settings | **0.96 GB** (1M x 768), 0.68 GB (10M x 96) | 0.65 and 0.58 GB | the GPU is busy for seconds |
| 3 | PGPU, tuned (one batch) | **3.7 GB** (1M x 768) | 0.9 to 1.1 GB | the extra is the whole sample held on the card |
| 3 | all CPU arms and every query | 15 MiB | | idle |

**Phase 1, per query on the 50M-row table (peak):** A3 time bucket 19.3 GB, A2 high-cardinality group 12.0 GB, A4 three-way join 6.9 GB, then 4.4 to 5.0 GB for the other offloaded queries (A1, A5, A6, Q2, Q3, Q4). With the best GPU worker count (2) the highest peak was 11.7 GB.

* **Memory use tracks the query's working set, not the table.** The 2.5M-row table in Phase 2 is only 216 MB as Arrow, yet pg_bolt reached 9.5 GB at 16 readers (each concurrent query allocates its own working memory) and PG-Strom 4.9 GB.
* **PG-Strom keeps its memory after a query**, so the mean is far above what one query needs; its pool is governed by `pg_strom.gpu_mempool_*` settings, which we left at their defaults.
* **pg_bolt was capped** at `pg_bolt.max_vram_mb` = 20,480 MB and never reached it.
* **PGPU needs little**: under 1 GB with defaults and 3.7 GB with a single clustering batch at 1M x 768, so a small or shared card is enough.

---

## 3. Method and measurements

### 3.1 Principles used in every phase

| Principle | How it was applied |
|---|---|
| **Same conditions, same SQL** | Same limits, shared configuration, data and cache state at the start of each run; only `shared_preload_libraries` differs (section 2.2). Queries are written once. Where an extension needs a different entry point (pg_bolt's `bolt.query()`) it wraps the same SQL, and queries it cannot run are dropped for all arms |
| **Matched parallel workers** | One `max_parallel_workers_per_gather` per phase for all arms. Phase 1 calibrated it on the CPU so the baseline gets its best setting; the GPU's own best is shown as a labelled extra row |
| **Gates before numbers** | A phase's numbers count only if its gates passed (section 2.5); a failed gate is reported as a finding |
| **Fresh state and repeats** | Restart before each timed series; a cold run after a restart, warm runs after a warm-up; 2 to 3 repetitions (3 builds per arm for index builds), median reported |
| **Faults are results** | GPU errors, crashes, recoveries and aborted clients are counted and reported next to the speed; a crashed run is never averaged into a normal one. Invalid runs (disk full, harness bug) were set aside, re-run after the fix and disclosed |

### 3.2 Tools and what is recorded

| Item | Detail |
|---|---|
| Load generator | `pgbench` in its own container (6 CPUs), custom SQL scripts, per-transaction log files. Phase 3 uses a Python client (psycopg, threads) |
| Latency and throughput | per-run p50, p95, p99 and queries per second (qps) from the pgbench logs; failures and aborted clients counted |
| GPU | `nvidia-smi` once a second: utilisation and memory. "GPU used" means mean utilisation above 1% during the run |
| Host | `vmstat` once a second |
| Plans | `EXPLAIN` for every query on every arm, to prove where it ran |
| Environment stamp | versions, config diff between instances, limits, GPU link, written at the start of each phase |
| Speedup | CPU p50 latency / GPU p50 latency. qps ratio = GPU qps / CPU qps (above 1 means the GPU wins) |
| Statement timeout | 180 s (Phase 1), 30 s (Phase 2); a timed-out query counts as a failure |

### 3.3 Phase 1: read-only analytics, PG-Strom vs CPU

| Step | Detail |
|---|---|
| Queries (14) | index lookup (Q1, control), range scan (Q2), full-scan group (Q3), joins (Q4, A4), multi-aggregate (A1), high-cardinality group (A2), time bucket (A3), compute-heavy arithmetic (A5), top-N (A6); probes: percentile and distinct (N1, N2, not offloaded) and covariance (C1, correctness) |
| Gates | data fingerprints equal; offload proven (GPU plan node, GPU utilisation, equal result hashes); each query stable alone (2M table at 32 clients, 50M at 8, 20 s, zero faults, blocking); then a 12-minute mixed soak (not blocking) |
| Calibration | workers 0, 2, 4, 8 on both arms. Best for the CPU = 8, applied to both; the GPU's own best (2) is reported as extra variant `gpu_pwbest` |
| Matrix | variants `cpu`, `gpu`, `gpu_pwbest`, `gpu_off` (extension loaded but disabled, to price the loading). Per query: restart, one cold run, 8-client warm-up, warm runs. **2M table:** 1, 8, 32 clients, 3 x 15 s. **50M table:** 1, 4, 8, 16, 32 clients, 2 x 20 s. Statement timeout 180 s |
| Unstable queries | `q2_range` and `n2_distinct` crashed the GPU service at 4 or more clients in earlier tests, so on the GPU they ran at 1 and 2 clients plus one recorded crash probe at 4 |
| Re-runs | a3 and a2 cells aborted with "No space left on device" (temp files) and were re-run after cleanup. The a2 CPU cell at 32 clients needs about 40 GB of temp space and cannot be measured on this machine |

### 3.4 Phase 2: concurrent reads and writes, pg_bolt and PG-Strom vs CPU

| Step | Detail |
|---|---|
| Arms | `cpu`; `strom` (PG-Strom); `bolt` (pg_bolt, no refresh); `bolt_sync` (pg_bolt, `bolt.sync_table` every 10 s). Table reloaded from scratch for each run |
| Table size | **2,500,000 rows** (about 216 MB as Arrow). pg_bolt cannot load a table above 256 MiB as Arrow, so a 10M-row table could not be used for it; a 10M side series ran on CPU and PG-Strom only |
| Writers | one pgbench process at **200 transactions/s**: 5 inserts : 3 updates : 1 delete (the delete removes the 5 oldest rows) |
| Readers | four single-table aggregates with **identical SQL on all arms** (`q3_errors_full`, `a1_multistat`, `a5_compute`, `r4_filtered`). Features outside pg_bolt's SQL subset (joins, multi-column GROUP BY, `round`, `FILTER`, `sqrt/power`, `::numeric`, `now()`, ordinal ORDER BY) are not used |
| Levels | readers / writers: 1/1, 4/2, 8/4, 16/8; 60 s, 2 repetitions, 30 s statement timeout, 4 parallel workers on all arms (not calibrated) |
| Gates | 2.0 (pg_bolt): every reader equals PostgreSQL's result, before and after writes plus a refresh. 2.1 (PG-Strom): results equal before and after writes on a 2M-row table, with a GPU plan node |
| Checks after every run | **Write integrity** from PostgreSQL's own counters (no duplicate ids; original rows left = loaded minus deleted; rows added = inserts minus deleted new rows; a crash recovery resets the counters, so such runs are "unverifiable", not passes). **Agreement**: pg_bolt snapshot vs PostgreSQL (`count`, `sum(bytes_out)`, `sum(latency_ms)`) and the refresh time; PG-Strom extension on vs off. **Staleness**: rows in PostgreSQL vs rows in the snapshot, once a second. **GPU fault markers** in the server log |

### 3.5 Phase 3: vector index build, PGPU (GPU k-means) vs CPU

| Step | Detail |
|---|---|
| Arms | **A** pgvector HNSW (m 16, ef_construction 64), **B** IVFFlat, **C** VectorChord with CPU k-means, **D** VectorChord with GPU k-means through PGPU. Cosine throughout. C and D use identical lists (4 x sqrt(rows), capped at rows / 256: 3,906 at 1M, 12,642 at 10M) and settings; B uses pgvector's own rule |
| Ground truth | exact neighbours shipped with each dataset, re-checked by brute force on 25 queries (overlap 1.0000). Gates: PGPU builds a usable index on 20,000 vectors on the GPU (recall@10 0.984); identical data fingerprints on both instances |
| Builds | before each: drop the index, restart, warm the table. Wall-clock time, index size, peak container memory and GPU use (1 Hz). For D the GPU centroid step is timed separately afterwards. **3 builds per arm at 1M**; at 10M **2 for C and D, 1 for A and B** (a CPU HNSW build takes 7 minutes) |
| Sweep | on the last build: 7 to 8 search settings per arm (`ef_search` or `probes`), warm-up, then 1,000 queries from one client; plus a top-100 pass. At the cheapest setting reaching recall@10 of 0.90 and 0.95: 1, 8, 32 client threads for 20 s |
| Metrics (on returned ids vs exact truth) | recall@1, @10, @100; nDCG@10 (binary relevance, position-discounted); MRR of the true nearest neighbour; distance ratio (1.0 = exact, recomputed from the vectors); per-query recall p5 and share below 0.8; latency p50/p95/p99 and QPS |
| Comparison rule | arms are compared **at equal recall** (cheapest tested setting that reaches the target), never at equal parameters |

### 3.6 Run timings in detail

Local clock, 2026-12-01; wall-clock per stage.

| Phase | Stage | Start | End | Run time |
|---|---|---|---|---|
| 1 | Gates and soaks (data, offload, stability, 12-minute mixed soak) | 00:49 | 01:22 | 33 min |
| 1 | Calibration (workers 0, 2, 4, 8 on both arms) | 01:22 | 01:37 | 14 min |
| 1 | Run matrix (2M and 50M tables) | 01:37 | 05:51 | **4 h 14 min** |
| 1 | Re-run of the invalid (disk-full) cells | 09:02 | 09:20 | 18 min |
| 2 | Set-up and gates 2.0 / 2.1 | 10:45 | about 10:53 | about 8 min |
| 2 | Arms: `cpu` about 9 min, `bolt` 11, `bolt_sync` 12, `strom` 27 (with crash recovery) | about 10:53 | 11:51 | about 58 min |
| 2 | Superseded attempts (10M-row plan; a PG-Strom gate that needed a larger table; pg_bolt could not load 10M rows) | 09:52 | 10:45 | 53 min |
| 3 | Image build and Gate 3.0 (four build attempts) | about 12:55 | about 14:08 | about 1 h 13 min |
| 3 | 1M x 768: arms A, B, C (3 builds each) | 14:13 | 14:43 | 30 min |
| 3 | 1M x 768: arms C and D repeated with final settings | 14:52 | 15:04 | 12 min |
| 3 | 10M x 96: load, build and evaluate A, B, C, D | 15:04 | 15:58 | **54 min** |

For scale: both 1M-row instances load in 25 to 35 s each; both 10M-row instances are prepared, loaded and checked in about 2 minutes; a CPU HNSW build takes 82 s at 1M and about 7.5 min at 10M.

### 3.7 Known limits of the method

* **One machine, one GPU, one GPU model, one version of each extension.** Nothing here says how other hardware or other versions behave.
* **Uncalibrated parallelism in Phase 2** (4 workers on every arm); a better CPU setting could widen the CPU's lead.
* **Phase 2 data is small (2.5M rows)** because of pg_bolt's load limit; the 10M series covers only the CPU and PG-Strom and stopped when PG-Strom crashed.
* **Phase 3 concurrency numbers** come from a Python thread client sharing the machine, so absolute QPS of the fastest arms may be client-limited; their order is reliable.
* **Memory figures** are sampled once a second and include the page cache the work pulls in.
* **Cause of failures** is partly traced (section 8.5): the PG-Strom crash site and pg_bolt's serial worker are identified in the sources, and a probable cause of PGPU's recall gap is a default setting we did not change; none was confirmed by a re-run. This report says which claims are measured and which are inferred.

---

## 4. PG-Strom

### 4.1 What it is

PG-Strom is a PostgreSQL extension that adds GPU **custom plan nodes** (`GpuScan`, `GpuPreAgg`, `GpuJoin`). When the planner thinks a scan,
aggregate or join is worth it, the node's work runs as CUDA kernels in a separate **GPU service process**; the rest of the plan
stays ordinary PostgreSQL. It reads the **live table** (the heap) through the normal page cache, so it sees every committed write like any
other query, and results come back as normal rows. Applications need no change: the same SQL runs with the extension on or off.

Tested here: master commit `0beff1d` plus a small host-build patch, CUDA 13.2, PostgreSQL 16.15. It needs a CUDA toolchain matched to the
driver, and the release available at the start (6.1.0, CUDA 12.9) hit an upstream crash that master fixes. A CUDA error or GPU-service crash aborts the query: PG-Strom's `pg_strom.cpu_fallback` (default `notice`) covers only the "CPU ReCheck" case, where the GPU program hands a row back to the CPU.

### 4.2 PG-Strom against plain PostgreSQL: what each is good and bad at (measured)

| | Plain PostgreSQL (CPU) | PG-Strom (GPU) |
|---|---|---|
| **One client, large scan** | slow: A3 time-bucket on 50M rows 5 s per query (0.20 qps), A5 1.25 s | **fast: 11x on A3, 3x on A5, 1.5 to 1.8x on ordinary grouped aggregates.** Still a floor of 385 to 415 ms per scan query on 50M rows (moving the 10 GB table through page cache and PCIe) |
| **Many clients** | **scales with clients**: join Q4 rises from 1.8 qps (1 client) to 6.9 qps (32); scans 1.65 to 2.4 qps | **flat at about 2.4 to 3.6 qps** at every client count and for every query shape: one GPU service is the bottleneck |
| **Joins** | good, parallel | **worse from 4 clients: 0.5 to 0.65x** (0.33x on the 2M table at 32 clients) |
| **High-cardinality GROUP BY (about 2M groups)** | slow, and at 32 clients needs about 40 GB of temp space (not measurable on this host) | **slower than CPU**: 0.75x at 1 client, 0.86x at 16, every request times out at 32 clients |
| **Index lookups** | fast | unchanged (stays on the CPU; ratio 1.0x). Percentiles and `count(DISTINCT)` also stay on the CPU |
| **Cold start** | A3 5.3 s | A3 0.45 s |
| **Mixed with writers** | readers saturate the CPU (66 to 69%) and **write p99 climbs to 41 ms** | readers move to the GPU, the CPU idles (6 to 10%) and **write p99 falls to about 2 ms** |
| **Table 4x bigger (2.5M to 10M rows)** | 3.4x slower | about 2.1x slower: the GPU's single-client lead grows with size (1.4x at 10M) |
| **Cost of merely loading it** | none | none: with PG-Strom disabled on the GPU instance, results match the CPU within about 0 to 8% |
| **Resources** | CPU and temp disk (spills) | up to 19.3 GB of GPU memory; no GPUDirect on this card, so every scan crosses PCIe |

### 4.3 Phase 1: read-only analytics (50M rows, 8 workers on both arms, medians)

| Query | 1 client: CPU → GPU qps | ratio | 32 clients: CPU → GPU qps | ratio |
|---|---|---|---|---|
| A3 time bucket | 0.20 → 2.20 | **11.0x** | 1.65 → 3.23 | 2.0x |
| A5 compute-heavy | 0.80 → 2.45 | **3.1x** | 1.92 → 3.60 | 1.9x |
| A1 multi-stat | 1.35 → 2.40 | 1.8x | 2.27 → 3.62 | 1.6x |
| Q3 full-scan group | 1.70 → 2.55 | 1.5x | 2.40 → 3.58 | 1.5x |
| Q4 join + group | 1.77 → 2.60 | 1.5x | 6.90 → 3.60 | **0.52x** |
| A4 three-way join | 1.75 → 2.58 | 1.5x | 6.47 → 3.62 | **0.56x** |
| A2 high-cardinality | 0.20 → 0.15 | **0.75x** | CPU not measurable; GPU: every request times out | |
| Q1 index lookup | 7,567 → 7,647 | 1.0x | 81,061 → 78,679 | 1.0x |

Joins are already at 0.58 to 0.63x with 8 clients. On the 2M-row table the single-client wins are larger (A3 20x, A5 4.4x) and the losses worse
(joins 0.33x at 32 clients, A2 0.07 to 0.21x). The GPU's own best worker count (2) gave the same throughput as 8.

### 4.4 Phase 2: with concurrent writes (2.5M rows, 200 writes/s; reader qps, all arms)

| Readers / writers | CPU | PG-Strom | pg_bolt | pg_bolt + refresh every 10 s |
|---|---|---|---|---|
| 1 / 1 | **20.4** | 18.0 | 12.8 | 9.2 |
| 4 / 2 | **48.9** | 22.4 | 14.0 | 12.3 |
| 8 / 4 | **46.2** | 2.7 (GPU service crashed, 18 clients failed) | 14.5 | 14.8 |
| 16 / 8 | **47.2** | 0.5 (crashed, 34 clients failed) | 14.8 | 14.5 |

* **Plain PostgreSQL was fastest at every level**, except that PG-Strom's median latency at 1 reader was better (44.9 vs 54.5 ms) with a much worse tail (p99 359 vs 58 ms).
* **Writers:** write p99 at 8 writers was 41 ms on the CPU arm (readers keep the CPU 66 to 69% busy) against 2.2 ms with PG-Strom and 5.6 ms with pg_bolt, where the CPU stays at 6 to 10%.
* **Integrity:** no write was lost on any arm. The two crashed PG-Strom runs reset PostgreSQL's counters, so their counts could not be confirmed; no duplicate ids were found.
* **10M-row side series (CPU and PG-Strom):** PG-Strom led by 1.4x at one reader (8.4 vs 6.0 qps) and crashed at 4 readers.

### 4.5 Limitations of PG-Strom on this stack

Design and behaviour limits; crashes, wrong results and hangs are defects and are listed in section 7.3.

1. **A throughput ceiling.** One GPU service handles all clients, so total throughput stays at 2.4 to 3.6 qps (Phase 1) or about 20 qps (Phase 2) while the CPU keeps scaling with clients.
2. **Data movement sets the floor.** The same 385 to 415 ms for a plain count and a heavy computation points to the page-cache-and-PCIe path, even at 57.8 GB/s. This is an inference from timings, not a per-stage measurement.
3. **Partial offload, no safety net.** Index lookups, `percentile_cont` and `count(DISTINCT)` stay on the CPU; a 300k-row table was not offloaded at all (2M rows were needed). `pg_strom.cpu_fallback` (default `notice`) covers only "CPU ReCheck" returns, so a CUDA error or service crash still aborts the query.
4. **Worse where the CPU already parallelises well:** joins and high-cardinality grouping.
5. **Operations.** A source build of a specific commit matched to the CUDA toolchain, a 13 GB image, and up to 19.3 GB of GPU memory in use.

---

## 5. pg_bolt

### 5.1 What it is

pg_bolt (v0.2.0, Rust, built on the craton-bolt engine) takes a different approach: **it keeps a copy of a table in GPU memory**
(an Arrow snapshot) and answers queries from the copy. Functions: `bolt.load_table`, `bolt.sync_table` (refresh), `bolt.query`,
`bolt.status`, `bolt.explain_tier`. In principle a query then never touches PostgreSQL's pages, which is fast to read, but the copy must be
refreshed after writes. It also advertises a transparent planner hook so that ordinary SQL could use it; that is what we looked for first.

### 5.2 Side by side: plain PostgreSQL, PG-Strom, pg_bolt

| | PostgreSQL (CPU) | PG-Strom | pg_bolt v0.2.0 |
|---|---|---|---|
| Reads | the live table | the live table | **a snapshot in GPU memory** |
| Sees committed writes | yes | yes | **no, not until `bolt.sync_table`, and nothing warns the reader** |
| How an application uses it | plain SQL | plain SQL (planner chooses) | **explicit `bolt.query($$...$$)` call; result is JSON rows.** The planner hook never engaged |
| SQL coverage | everything | many scans, joins and aggregates | **single-table aggregates only**: no joins, no multi-column GROUP BY, no `round`, `FILTER`, `sqrt`, `power`, `::numeric`, `now()`, ordinal ORDER BY |
| Largest table tested | 50M+ rows | 50M rows | **about 3M rows of this schema (256 MiB Arrow, hard-coded)** |
| After a restart | ready | ready | **empty: tables must be reloaded** |
| Concurrency (2.5M rows) | scales: 47 to 49 qps | collapses from 8 readers (crash) | **flat 13 to 15 qps**, GPU about 9% busy: one queue |
| Failure mode | slow when saturated | **crashes the service, drops all clients** | **no crash seen**; clients wait and are cancelled by the 30 s timeout at 16 readers |
| Write latency while readers run (p99, 8 writers) | 41 ms | 2.2 ms | 5.6 ms (1.9 ms at 4 writers) |
| Build | packages | source build, CUDA toolchain | source build, Rust (recent stable), CUDA 12.9 |

### 5.3 Results (Phase 2; reader throughput for all arms is in the table in 4.4)

pg_bolt reaches 0.3 to 0.6 of the CPU's throughput. Read p99 grows with load (3.6 s at 8 readers, 8.7 s at 16, with 12 to 13 clients cancelled at 16) and with
refreshing (6.8 s at 4 readers). All 16 pg_bolt runs passed the write-integrity check, and the snapshot differed from PostgreSQL in all 16.

**Freshness**
* `bolt.query()` returned old data in 91 to 97% of one-second samples; right after the writers stopped the snapshot was behind in all 16 runs (`sum(bytes_out)` 81,934,790,229 vs 81,720,417,260 in PostgreSQL).
* `bolt.sync_table` makes it equal again but costs about 6.7 s idle and 8 to 12 s under load for 2.5M rows (a full re-read, so it grows with the table).
* A 10 s refresh interval does not keep up: 1 to 3 refreshes per 60 s run, still behind at the end.

### 5.4 Limitations of pg_bolt v0.2.0

The table in 5.2 gives the main ones (stale reads, explicit function entry point, SQL subset, size ceiling, empty cache after restart). In addition:

1. **A refresh is expensive and hurts reads** (p99 from 0.7 s to 6.8 s at 4 readers with refreshing).
2. **The queue is serial.** 13 to 15 qps whatever the reader count, at about 9% GPU use: the GPU is not the limit; the engine's request path is.
3. **Results come back as JSON rows**, so a typed application needs a conversion layer.

Defects are listed in section 7.4.

---

## 6. PGPU: GPU index build for vector search

### 6.1 The result in one view

> **PGPU makes the VectorChord index build about 2x faster (2.3x at 1M vectors, 1.9x at 10M). The index it builds is slightly less
> accurate at the same search setting, so it costs somewhat more per query to reach the same recall. It does nothing for query speed.**
>
> **With two of its own settings changed (section 6.8) the 1M build is 2.8x faster than the CPU build, and the recall gap at the same search setting falls by about half (3.2 to 1.7 points at probes 80).**

| | 1M x 768 (Cohere) | 10M x 96 (DEEP) |
|---|---|---|
| Build time, CPU k-means | 36.3 s | 151.2 s |
| Build time, **GPU k-means (PGPU)** | **15.8 s** | **81.5 s** |
| Speed-up | **2.3x** | **1.9x** |
| Time saved per build | 20.5 s | 69.7 s |
| Recall@10 at the same `probes` (80) | 0.956 → 0.930 | 0.976 → 0.970 |
| Probes needed for recall@10 ≥ 0.95 | 80 → 160 | 80 → 80 |
| Query throughput at that recall (1 client) | 324 → 231 qps (−29%) | 94 → 86 qps (−9%) |

### 6.2 What PGPU is, and what was compared

PGPU is a PostgreSQL extension with one function, `pgpu.create_vector_index_on_gpu(...)`. It reads the vectors, runs **k-means on the GPU**
(NVIDIA cuVS) to find the cluster centres, writes them to a table, and asks **VectorChord** to build its `vchordrq` index around them. Only the
centre-finding moves to the GPU; building the index around the centres, and every query, stay on the CPU.

| Arm | Index | Build |
|---|---|---|
| **A** | pgvector HNSW (m 16, ef_construction 64) | CPU |
| **B** | pgvector IVFFlat | CPU |
| **C** | VectorChord `vchordrq` | CPU k-means (VectorChord's own) |
| **D** | VectorChord `vchordrq` | **GPU k-means through PGPU** |

**C vs D is the like-for-like test** (same index type, lists and settings; only who computes the centres differs). Data: Cohere **1M x 768** and DEEP
**9.99M x 96**, 1,000 queries each against exact ground truth (section 2.4); lists 3,906 and 12,642. Builds: 3 per arm at 1M; 2 for C and D and 1 for A and B at 10M.
The two sets differ in size and dimension, so they are two studies, not one scaling curve. Two adaptations were needed to run PGPU at all (section 7.5).

### 6.3 Index build time

Mean of repeated builds, seconds (shorter is better):

**1M x 768, 3 builds each**

```
D  VectorChord, GPU k-means (PGPU)  ███████▉               15.8 s
B  pgvector IVFFlat                 ██████████████▉        29.9 s
C  VectorChord, CPU k-means         ██████████████████▏    36.3 s
A  pgvector HNSW                    █████████████████████████████████████████▏  82.3 s
```

**10M x 96, 2 builds for C and D, 1 for A and B**

```
D  VectorChord, GPU k-means (PGPU)  ████████████▏          81.5 s
B  pgvector IVFFlat                 ████████████████████▏  133.8 s
C  VectorChord, CPU k-means         ██████████████████████▋ 151.2 s
A  pgvector HNSW                    ██████████████████████████████████████████████████████████████████▉ 445.8 s
```

| Arm | 1M: build s (min to max) | 1M: peak memory | 10M: build s | 10M: peak memory | Index size 1M / 10M |
|---|---|---|---|---|---|
| A HNSW | 82.3 (82.1 to 82.4) | 16.1 GiB | 445.8 | 15.6 GiB | 3.81 / 6.45 GiB |
| B IVFFlat | 29.9 (29.3 to 30.6) | 9.5 GiB | 133.8 | 7.5 GiB | 3.82 / 3.82 GiB |
| C VectorChord, CPU | 36.3 (36.0 to 36.6) | 8.4 GiB | 151.2 (149.1 to 153.3) | 8.6 GiB | 4.07 / 4.99 GiB |
| **D VectorChord, GPU (PGPU)** | **15.8 (15.7 to 15.9)** | 10.4 GiB | **81.5 (81.1 to 82.0)** | 10.6 GiB | 4.07 / 4.99 GiB |

* **D is the fastest build at both sizes**: 1.9x faster than IVFFlat at 1M (1.6x at 10M) and 5.2x faster than HNSW (5.5x). Repeated builds vary by under 1%, and D's index is the same size as C's.
* **Where the time goes.** The GPU k-means step takes **6.4 s of D's 15.8 s at 1M (40%)** and **7.2 to 12.3 s of 81.5 s at 10M (9 to 15%)**. The CPU k-means inside C cannot be timed separately; as an **estimate** (C's total minus D's non-GPU remainder) it is about 27 s at 1M and about 75 s at 10M. The rest, where VectorChord inserts every vector into the index (about 9 s and about 70 s), is unchanged, so the speed-up shrinks from 2.3x to 1.9x as the table grows.
* **GPU use:** peak utilisation 84 to 100% but only 4 to 17% on average, with 0.65 to 0.95 GB of GPU memory. The GPU is busy for seconds; one 32 GB card is far more than this job needs. Host memory is about 2 GiB higher than the CPU build (10.4 vs 8.4 GiB at 1M).

### 6.4 Index quality at the same search setting

The same index parameters, the same queries; only the centres differ. Recall@10 as search effort (`probes`) rises:

| probes | 1M: CPU (C) | 1M: GPU (D) | gap | 10M: CPU (C) | 10M: GPU (D) | gap |
|---|---|---|---|---|---|---|
| 10 | 0.813 | 0.741 | −0.072 | 0.809 | 0.779 | −0.030 |
| 20 | 0.877 | 0.823 | −0.054 | 0.900 | 0.874 | −0.026 |
| 40 | 0.924 | 0.886 | −0.038 | 0.946 | 0.936 | −0.010 |
| 80 | 0.956 | 0.930 | −0.026 | 0.976 | 0.970 | −0.006 |
| 160 | 0.979 | 0.964 | −0.015 | 0.990 | 0.987 | −0.003 |
| 320 | 0.991 | 0.985 | −0.006 | 0.997 | 0.994 | −0.003 |

* **The GPU-built index is behind at every setting, and the gap closes as `probes` grows.** It is largest at low effort (7 points at 1M, 3 at 10M) and under 1 point by `probes` 320.
* **The gap is smaller at 10M.** The reasons were not tested (the 10M set has more lists and fewer dimensions).
* **It is real, not noise**: recall at a fixed setting varies by only 0.002 to 0.010 between builds of the same arm.

### 6.5 What that costs: queries per second at equal recall

Cheapest tested setting that reaches the target (settings come from a grid, so recalls are close, not identical):

| Target | Data | Arm | `probes` | recall@10 | p50 ms | QPS: 1 client | 8 clients | 32 clients |
|---|---|---|---|---|---|---|---|---|
| ≥ 0.90 | 1M | C CPU | 40 | 0.924 | 1.81 | 483 | 2,895 | 3,890 |
| | | **D GPU** | 80 | 0.931 | 2.57 | 345 | 2,125 | 2,593 |
| | 10M | C CPU | 20 | 0.900 | 3.45 | 210 | 1,427 | 1,962 |
| | | **D GPU** | 40 | 0.936 | 5.18 | 118 | 774 | 993 |
| ≥ 0.95 | 1M | C CPU | 80 | 0.956 | 2.68 | 324 | 1,981 | 2,358 |
| | | **D GPU** | 160 | 0.965 | 3.80 | 231 | 1,401 | 1,585 |
| | 10M | C CPU | 80 | 0.976 | 7.44 | 94 | 605 | 772 |
| | | **D GPU** | 80 | 0.970 | 7.62 | 86 | 547 | 693 |

* **At 1M the GPU-built index needs twice the probes for the same recall**, so it serves about 30% fewer queries per second.
* **At 10M and recall 0.95 the cost is small**: the same probes, 0.6 points lower recall, about 9% fewer queries per second.
* **At recall 0.90 on 10M the grid step hides the picture** (C lands exactly on 0.900, D's next step is 0.936); read the 0.95 row and the table in 6.4.

### 6.6 Ranking quality beyond recall@10

At the recall ≥ 0.95 setting of each arm, **C and D are alike on every other metric**: the true nearest neighbour is returned first about equally often
(recall@1 0.983 vs 0.977 at both sizes; MRR 0.983 vs 0.977 at 1M and 0.984 vs 0.978 at 10M), nDCG@10 is 0.970 vs 0.976 (1M) and 0.985 vs 0.981 (10M),
returned neighbours are within 0.3% of the exact distance (ratio 1.0013 to 1.0030), and 2 to 5% of queries still score below 0.8. The GPU-built index is not
worse in a different way; it is a little less accurate per unit of search effort.

### 6.7 Where this puts PGPU among the usual options

Cohere 1M x 768, recall@10 about 0.95, one client:

| Arm | Build | Query: p50 | QPS (1 client) | QPS (32 clients) | Recall@100 |
|---|---|---|---|---|---|
| A HNSW (ef_search 80) | 82 s | 1.4 ms | 744 | 6,239 | 0.77 |
| B IVFFlat (probes 50) | 30 s | 36.6 ms | 27 | 123 | 0.95 |
| C VectorChord, CPU k-means (probes 80) | 36 s | 2.7 ms | 324 | 2,358 | 0.91 |
| **D VectorChord, GPU k-means (probes 160)** | **16 s** | 3.8 ms | 231 | 1,585 | 0.93 |

The same shape holds on DEEP 10M (HNSW 457 qps at 0.97; VectorChord 94 and 86 qps at 0.98 and 0.97; IVFFlat 24 qps). HNSW is by far
the fastest to query, and the slowest to build. PGPU gives the fastest build of any option here, with VectorChord-class query speed.
(HNSW's low recall@100 is a property of its `ef_search`: it can return at most that many candidates.)

### 6.8 Tuning PGPU: settings tried, and what they changed

Section 6.4 showed a recall gap with PGPU's default settings. PGPU's source shows why a default might cause it: it clusters in batches of `batch_size` rows (default 100,000) and, when `lists x sampling_factor` samples do not fit in one batch, merges the batch centres with a second weighted k-means. At 1M rows (3,906 lists x 256 = 1.0M samples) that is about 10 batches, and our logs showed `uses_batching: true`. We tried the settings the function offers. **1M x 768 only**, one fresh load, run on 2026-12-01 from 17:28 to 18:08 (40 minutes). Two builds per variant; k-means is randomised, and the two builds of a variant differed by under 1 second (the CPU two-level build, 4.6 s).

**Variants**

| Label | PGPU call | What it changes |
|---|---|---|
| C | none (CPU k-means, as before) | reference |
| D0 | defaults | batched clustering, 10 iterations |
| D1 | `batch_size => 1,099,936` | one batch (above the 999,936 samples), no merge step |
| D2 | D1 + `kmeans_iterations => 25` | more k-means iterations |
| D3 | D2 + `kmeans_nredo => 2` | two restarts, best kept |

**Build time and recall@10 at the same `probes`** (same session, so the CPU figure is 38.5 s here against 36.3 s in section 6.3):

| Arm | Build s (mean of 2) | probes 10 | 20 | 40 | **80** | 160 | 320 | Gap to C at 80 |
|---|---|---|---|---|---|---|---|---|
| C (CPU k-means) | 38.5 | 0.819 | 0.882 | 0.928 | **0.960** | 0.982 | 0.993 | |
| D0 (defaults) | 17.2 | 0.737 | 0.816 | 0.880 | 0.928 | 0.964 | 0.986 | −3.2 points |
| D1 (single batch) | 13.7 | 0.770 | 0.844 | 0.897 | 0.941 | 0.969 | 0.987 | −1.9 |
| D2 (+25 iterations) | **13.9** | 0.777 | 0.848 | 0.904 | **0.943** | 0.974 | 0.989 | −1.7 |
| D3 (+2 restarts) | 14.2 | 0.783 | 0.848 | 0.903 | 0.943 | 0.974 | 0.991 | −1.7 |

* **The single batch is the setting that matters.** It cut the gap at probes 80 from 3.2 to 1.9 points **and made the build faster** (17.2 to 13.7 s), because the merge step disappears. It needs about 3.6 GB of GPU memory (against 0.94 GB), which a 32 GB card holds easily.
* **More iterations help a little** (0.941 to 0.943 at probes 80). **A second restart adds nothing measurable**, and costs time. D2 is the setting we would recommend.
* **The gap is reduced, not closed.** The remaining 1.7 points did not move with more iterations or restarts, so it probably comes from the k-means variant PGPU hard-codes (cuVS "hierarchical", balanced) and which has no setting. That is a hypothesis; we did not compare algorithms.
* **Effect on the equal-recall comparison:** at recall 0.90 the tuned index now needs the same `probes` as the CPU index (40, recall 0.904 vs 0.928). At recall 0.95 it still needs 160 against 80 (0.974 vs 0.960), because 0.943 at probes 80 is just short of the target.

**Throughput with more clients** (separate client processes, so no Python lock; queries/s, same database container of 16 CPUs):

| Target | Arm | probes | 1 client | 8 | 16 | 32 | 64 |
|---|---|---|---|---|---|---|---|
| ≥ 0.90 | C CPU | 40 | 456 | 2,925 | 3,918 | 3,222 | 2,975 |
| ≥ 0.90 | D0 default | 80 | 332 | 2,085 | 3,036 | 2,334 | 2,101 |
| ≥ 0.90 | **D2 tuned** | **40** | **507** | **3,088** | **4,503** | **3,732** | **3,335** |
| ≥ 0.95 | C CPU | 80 | 305 | 1,935 | 2,763 | 2,109 | 1,889 |
| ≥ 0.95 | D0 default | 160 | 213 | 1,350 | 1,954 | 1,528 | 1,377 |
| ≥ 0.95 | D2 tuned | 160 | 218 | 1,385 | 1,991 | 1,516 | 1,386 |

* **At recall 0.90 the tuned index serves 15% more queries than the CPU index at 16 clients** (4,503 vs 3,918), because its 40-probe setting reached 0.904. This is a grid effect as much as a quality one: the CPU index had 0.928 at the same probes, so the comparison favours D2 at this one point.
* **At recall 0.95 the throughput gap is unchanged** (D2 1,991 vs C 2,763 at 16 clients), since both D variants need 160 probes.
* **More clients did not raise the ceiling.** Throughput peaks at 16 clients, the number of CPUs given to the database container, and falls at 32 and 64 (queueing and context switching). More clients need more database CPUs; the earlier thread client was not what limited the numbers.

**Two-level index** (`lists => [64, 3,906]`; the search setting takes two numbers, which we read as root and leaf probes; recall rose with both):

| Arm | Build s | Setting | recall@10 | QPS 1 client | 8 | 32 |
|---|---|---|---|---|---|---|
| C2 CPU two-level | 34.6 | 8,80 | 0.924 | 345 | 2,125 | 2,237 |
| D2L PGPU two-level (tuned) | **11.8** | 8,80 | 0.916 | 391 | 2,526 | 2,663 |
| C2 CPU two-level | 34.6 | 16,160 | 0.968 | 214 | 1,314 | 1,322 |
| D2L PGPU two-level (tuned) | **11.8** | 16,160 | 0.962 | 241 | 1,521 | 1,603 |

* **PGPU builds a two-level index 2.9x faster** (11.8 vs 34.6 s), and its recall is again 0.6 to 0.8 points lower at the same setting.
* **At 1M rows a two-level index is not faster to query** than the single-level one (CPU: 214 qps at recall 0.968 against 305 qps at 0.960). It is meant for larger tables; it was not tried at 10M.

**Not tried:** a higher `sampling_factor` (the 3,906 lists at 256 samples already use almost every row; a higher value is refused), other `lists` values, the 10M x 96 set, and PGPU's other settings.

### 6.9 What it means

* **It pays off when indexes are rebuilt often** (data refreshed, parameters re-tuned, many indexes) and a somewhat higher `probes` is acceptable: at 10M it saves about 70 s per build for a 9% query-throughput cost at recall 0.95. **Set `batch_size` above `lists x sampling_factor` first** (section 6.8): at 1M rows it made the build faster and halved the recall gap.
* **It does not when an index is built once and queried constantly**: the 20 to 70 s saved is small next to the lasting 9 to 29% query cost. HNSW is better still if build time does not matter.
* **Its share of the build depends on the k-means work**: 40% of the time at 1M x 768 (many dimensions and lists), 10% at 10M x 96 (CPU-side insertion dominates). It does nothing for queries.

### 6.10 Limits of this measurement

* **The recall gap is partly explained, not fully.** PGPU's default batching accounts for roughly half of it (section 6.8). The rest did not respond to more iterations or restarts; the algorithm PGPU hard-codes is a hypothesis, not checked.
* **The tuning was done at 1M x 768 only.** At 10M x 96 the default gap was already small (0.6 points at probes 80) and the tuned build was not run.
* **Parity of the final index step is not fully verified.** For C the build used 16 threads explicitly; PGPU's own index step does not set it. If its default is lower, D's build time is if anything conservative.
* **One GPU model, one cuVS (25.12) and one PGPU version (v2.0.0).** Sections 6.1 to 6.7 use PGPU's defaults (256 samples per list, 10 k-means iterations, batches of 100,000 rows); section 6.8 changes them.
* **"Equal recall" is the nearest tested setting**, so recalls differ by a few thousandths between arms.

---

## 7. Findings and open defects

### 7.1 How to read this section

* **"Ours"** are defects we observed and measured in this benchmark. **"Upstream"** are issues listed in the projects' own GitHub trackers, checked through the public GitHub API on 2026-12-01 (counts change daily).
* A match between the two means *the same symptom or the same area*. It does **not** mean the same root cause unless it says so; no root cause was proven in this work.
* None of our findings has been reported upstream yet by us. Reproduction queries exist for the PG-Strom crashes and the wrong-results case.

### 7.2 Overview

| Extension | Defects found by us | Upstream tracker (2026-12-01) | Worst finding |
|---|---|---|---|
| PG-Strom | 6 | 71 open issues; 9 relate to ours (7.3), 1 checked and not applicable | **wrong results** and **crashes under concurrency** |
| pg_bolt | 6 | no open issues in `pg-bolt` (2 closed pull requests); the engine repo `craton-bolt` has only dependency pull requests open | **stale answers with no warning**; transparent planner hook inert |
| PGPU | 5 | 3 open items, all pull requests (2 dependency bumps, 1 optimisation); no bug issues | **cannot be built as published**; cosine path broken |

### 7.3 PG-Strom

**Defects we found**

| ID | Defect | Severity | Evidence |
|---|---|---|---|
| 001 | **Wrong results**: `corr`, `covar_pop`, `regr_slope` over two different columns differ from PostgreSQL (corr about 0.52 on the GPU vs 0.00 on the CPU) | critical: silent wrong answers | Gate 2 on both tables. Found only because every result is compared with the CPU |
| 002 | **GPU service crash** on filter-plus-aggregate scans at 4 or more clients (`q2_range`), and on `count(DISTINCT)` at 8 clients on 50M rows. Device-side assertion in `cuda_gpupreagg.cu`, then `CUDA_ERROR_ASSERT`; PostgreSQL restarts every backend | high | CUDA 12.9 and 13.2; also with 0 parallel workers; identical config on both arms |
| 003 | **Mixed concurrent workload crashes the service** although each query is clean alone | high | 12-minute soak: 18 fault markers, 5 runs with aborted clients |
| P2-7 | **Crash with concurrent reads and writes** from 8 readers | high | 34 failed clients at 16 readers |
| P2-7b | **Wedged service after a crash**: later queries time out, and a plain query with the extension on never returns until its backend is killed | high | 16-reader runs in Phase 2 |
| P1-perf | **Slower than the CPU for joins from 4 clients (0.5x to 0.65x) and for high-cardinality GROUP BY (0.75x; every request times out at 32 clients)** | medium: a planner or scaling limit | Phase 1 tables (section 4.3) |

No offload for index lookups, percentiles and `count(DISTINCT)`, and no CPU fallback for CUDA errors or crashes (`pg_strom.cpu_fallback` covers only "CPU ReCheck" returns), are design limits recorded in 4.5, not defects.

**What the upstream tracker (`heterodb/pg-strom`) says, and how it lines up with ours**

| Upstream issue | State | What it describes | Relation to our findings |
|---|---|---|---|
| **#1059** | open, label "wait for confirmation" | `CUDA_ERROR_MISALIGNED_ADDRESS` in parallel GpuScan, after which later GpuScan queries hang in an `Extension` wait | The fix we pinned (`0beff1d`, "memcpy() in __Fetch() incorrectly optimized by nvcc") is the **first of three** fixes the maintainer lists for it. The other two are about a **restarted GPU service starting no worker threads** and **backends waiting forever after the service closed the connection**. Our wedged-after-crash symptom (P2-7b) matches the second and third. Commit `0147d57` ("GPU-Service worker threads may not be launched after the service restart") landed on master on 2026-12-01, **after** our pin; the third fix was not on master when checked. **Not retested** |
| **#951** | open since 2025-10-14, 12 comments | PG16, Docker, CUDA 13, RTX 4090: `CUDA_ERROR_ASSERT` and `cuMemPrefetchAsync INVALID_VALUE` in a parallel worker, then recovery mode | **Same symptom as ours** (`cuStreamSynchronize: CUDA_ERROR_ASSERT`, then crash recovery, in a Docker/PG16/CUDA 13 setup on a GeForce card). The maintainer asked for more information and noted that no RTX 4090 is available to reproduce it. Our reproduction queries give a concrete case, on a second GeForce model |
| **#922** | open since 2025-06-04 | `CUDA_ERROR_ASSERT` on window functions over Arrow tables | Same error class in a different feature; we did not use Arrow tables |
| **#1060** | open, by the maintainer | A race in kernel buffer writes (`nitems`/`usage` updated by separate atomics) can corrupt the row index near buffer overflow | A **possible** area for our assertion; **not shown to be related** |
| **#1027** | open | A `GpuScan` that is not `parallel_aware` under `Gather` in worker processes does not initialise its shared state | Concerns parallel workers; our crashes also happen with 0 workers, so probably a different cause |
| **#1054, #1055** | open, Aug 2026 | PG-Strom replaces a selective indexed self-join with `GpuScan + GpuJoin` and runs 23x (and 13 to 14x) slower than the CPU plan | The same **family** as our join slowdown (the planner picks a GPU join where the CPU is better). Ours is a scan-heavy join with no selective index, so not the same case |
| **#931, #944** | open | Build failures against CUDA 13 (6.0) and CUDA 12 (`cufile.h`) | We needed a host-build patch for CUDA 13.2 (vector types). Master commit `f44cc92` ("self defined vector type, instead of nvcc vector type", 2026-12-01) appears to address the same area |
| **#1041** | open | A build with **no GPU visible** (as in `docker build`) can compile for an old architecture, after which GROUP BY queries hang | **Checked and not applicable** at our commit: its Makefile targets `compute_75` (not `compute_60`) when no GPU is visible, and our image was built that way. A build with a GPU visible (native architecture) was **not** tried |

**Not found upstream.** A search of the tracker for `corr`, `covar` and `regr` returned **no** issue, so our wrong-results finding (001) appears to be new. We found no
issue describing the 4-client assertion crash on `q2_range` beyond the similar #951. The tracker also holds 71 open issues in areas we did not exercise
(notably about 10 on GPU-Cache), so **PG-Strom's GPU-Cache feature, Arrow/Parquet tables and GPUDirect were not tested here**.


### 7.4 pg_bolt

**Defects we found (v0.2.0, commit `e8c654f`)**

| ID | Defect | Severity | Evidence |
|---|---|---|---|
| P2-1 | **Transparent planner hook never engages**: plain SQL gets no pg_bolt plan node, `bolt.explain_tier` says "Hybrid" for everything tried. Only the explicit `bolt.query()` runs on the GPU | high for a drop-in claim | Gate 2.0 |
| P2-2 | **Stale reads with no warning**: `bolt.query()` returns the snapshot as of the last load or sync; no error or flag | **critical** for any table with writes | 16 of 16 runs behind PostgreSQL; sum(bytes_out) 81,934,790,229 vs 81,720,417,260 |
| P2-3 | **Hard-coded 256 MiB limit per table load** (`DEFAULT_MAX_CHUNKED_PAYLOAD_BYTES`, a compiled-in constant; the code has an internal setter but only `ipc_ring_slots`, `ipc_slot_bytes` and `max_vram_mb` are exposed as settings); about 3M rows of this schema | high | A 10M-row table (865 MB as Arrow) cannot be loaded; `ipc_ring_slots = 64` did not help. Raising it needs a source patch and rebuild (not tested); the project's roadmap has no entry for lifting it |
| P2-4 | **Narrow SQL subset**: no joins, no multi-column GROUP BY, no `round`, `FILTER`, `sqrt`/`power`, `::numeric`, `now()`, ordinal ORDER BY | medium | The Phase 1 queries could not be used |
| P2-5 | **Cache lost on every restart**: `cached_tables: 0`; queries fail with "unknown table" until reloaded | medium | Observed on every restart |
| P2-6 | **A single serialised queue**: 13 to 15 qps whatever the reader count, GPU about 9% busy; at 16 readers 12 to 13 clients hit the 30 s timeout | high for concurrency | Phase 2 (cause not profiled) |

**Upstream.** `craton-co/pg-bolt` has no open issues and two pull requests, both now closed (`Dev` and `Feat/multicol pre groupby`, opened 2026-11-27). The engine repository
`craton-bolt` has only dependency-update pull requests open. **None of P2-1 to P2-6 is listed upstream.** One thing to retest: a pull request about
multi-column GROUP BY (opened 2026-11-27 in `pg-bolt` and 2026-11-28 in `craton-bolt`, now closed) dates from days before this benchmark, and we did not check whether it is in v0.2.0 or lifts our P2-4 limit. The project's README
and roadmap were not read for documented limitations; this report states only what we measured.

### 7.5 PGPU

**Defects we found (v2.0.0, commit `78a76fe`)**

| ID | Defect | Severity | Workaround used |
|---|---|---|---|
| G-1 | **Cannot be built as published.** Its build manifest depends on a pgrx fork (`EnterpriseDB/pgrx`, branch `develop-v0.16.1-edb`) that asks for credentials; its own build script targets PG 18 on RHEL and leaves the cuVS install as a TODO | high for outside users | Built against upstream pgrx 0.16.1 (no EDB-specific features are used), cuVS from the RAPIDS conda channel, PG 16 |
| G-2 | **`distance_operator => 'cos'` is broken**: PGPU builds the operator class name as `vector_{op}_ops`, giving `vector_cos_ops`, which does not exist (the real name is `vector_cosine_ops`). The GPU k-means finishes and then the index step fails | high | One-line patch in the image (`cos` → `cosine`) |
| G-3 | **Refuses `lists x sampling_factor` greater than the row count** (default factor 256: at most 3,906 lists for 1M rows) | low: documented only as "values below 40 are not recommended" | Lists capped at rows / 256 for both C and D |
| G-4 | **Index name and column are fixed**: the index is always `<table>_pgpu_ext` and always built on a column named `embedding`; `column_name` is not used for the index | low | Renamed after the build |
| G-5 | **The index it produces is a little less accurate** than the CPU-centre index at the same `probes` (up to 7 points at 1M, 3 at 10M), closing as `probes` rises (section 6.4). **Partly caused by its default `batch_size` (100,000 rows), which makes it cluster in batches and merge them**; a single batch cuts the gap at probes 80 from 3.2 to 1.9 points, and with 25 iterations to 1.7 (section 6.8) | medium: a quality cost, not a failure; the default is the wrong one for tables above about 100,000 / 256 lists | Set `batch_size` above `lists x sampling_factor` and `kmeans_iterations` to 25; compare at equal recall. The rest of the gap is unexplained |

**Upstream.** `EnterpriseDB/pgpu` has 3 open items and **no open bug issues**: two dependency bumps and one pull request (`#13`, "Optimized GPU index build: parallel leaf
training, zero-copy sampling, chunked I/O (35% speedup)"). An earlier version of that change (`#11`) was followed by a revert (`#12`) the same day. None of G-1 to G-5 is listed.
It concerns the hierarchical index path, which this benchmark did not use. Licence: **AGPL-3.0**.

---

## 8. Conclusions

### 8.1 The answers

| | What it does | What we measured against plain PostgreSQL 16 on the same machine | Verdict |
|---|---|---|---|
| **PG-Strom** | Runs scans, joins and aggregates on the GPU against the live table | **Faster for single-client scans of big tables** (A3 11x, A5 3x, ordinary aggregates 1.5 to 1.8x on 50M rows). **Slower for joins and high-cardinality grouping from 4 clients (0.5 to 0.65x). Throughput flat at 2.4 to 3.6 qps.** In the mixed read/write test the CPU won and PG-Strom crashed from 8 readers. **Frees the CPU for writers (write p99 41 ms to 2 ms)** | Narrow niche; **not safe for concurrent or shared use at this version** |
| **pg_bolt** | Keeps a copy of the table in GPU memory and answers from it | **0.3 to 0.6 of the CPU's throughput**, flat at 13 to 15 qps; answers **stale after writes** with no warning; refresh costs 7 to 12 s at 2.5M rows; tables above about 3M rows cannot be loaded; planner hook inert | **Not usable as a general accelerator at v0.2.0**; a possible fit for small, read-mostly tables behind a refresh job |
| **PGPU** | Computes a vector index's k-means centres on the GPU | **Index build 2.3x faster at 1M x 768 and 1.9x at 10M x 96 with defaults (2.8x at 1M with tuned settings).** Index slightly less accurate at the same search setting (the gap halves with a single clustering batch); 9% to 29% fewer queries per second at equal recall with defaults. **Does not speed up queries** | **A real but modest win for build time**; worth it only when indexes are rebuilt often |

### 8.2 What the three results have in common

1. **The CPU is a strong baseline.** It scales with clients and parallel workers. A GPU extension has to win on a *large*, *scan-shaped*, *low-concurrency* query, and that window is narrow.
2. **Moving data, not computing, sets the floor.** Even at 57.8 GB/s a scan of the 10 GB table took 385 to 415 ms on the GPU whatever it computed, and the wrong slot would have made it nine times worse (section 1). Without GPUDirect Storage the host is always in the path.
3. **Concurrency is the weak point of every GPU path.** All go through one GPU service or queue: throughput stayed flat (pg_bolt 13 to 15 qps, PG-Strom 2.4 to 3.6 qps) while the GPU sat mostly idle (pg_bolt 9%, PGPU 4 to 17% average).
4. **The clearest benefit was CPU relief, not speed.** With readers on the GPU the CPU sat at 6 to 10% instead of 66 to 69% and write p99 fell by up to 20x.
5. **Where the GPU did a large, regular job, it won clearly:** index k-means (PGPU) and expression-heavy single-client aggregates (PG-Strom A3, A5).
6. **Correctness is not free.** One extension returned wrong results and another returned stale ones silently. Every GPU result here was checked against the CPU; in production that check will not exist unless someone builds it.
7. **The software is moving fast.** Upstream fixes for crashes we saw landed on the day we finished (section 7.3), so version pinning and re-validation are part of the cost of adopting any of these.

### 8.3 Which to use when

| Your workload | Recommendation |
|---|---|
| General OLTP, many concurrent users, or a shared production database | **Stay on the CPU.** None of the three helps, and PG-Strom can take the database down |
| A dedicated analytics database, few users, large tables, expression-heavy aggregates | **PG-Strom is worth a trial**, with results checked against the CPU and concurrency kept low (below 4 clients for filter-aggregate shapes) |
| Data that must be fresh | **Avoid pg_bolt-style snapshots** unless a stale window of seconds is acceptable and a refresh is scheduled |
| Small read-mostly tables (up to about 3M rows), simple single-table aggregates | pg_bolt can serve them, but plain PostgreSQL already answers these in 50 to 300 ms |
| Vector indexes rebuilt often, or many large indexes | **PGPU saves about half the build time**; accept somewhat higher `probes` |
| Vector index built once, queried constantly | **Build on the CPU.** HNSW queries fastest (744 qps vs 324 for VectorChord at recall 0.95 on 1M x 768) and builds slowest |

### 8.4 Before adopting any of them

1. **Measure the GPU's PCIe link and bandwidth**; do not trust a benchmark on a slot narrower than x8.
2. **Confirm the extension really offloads** your queries (plan node, GPU utilisation) and that **results equal the CPU's**.
3. **Test at your real client count, with writers running**; for snapshot designs measure how stale the answer is.
4. **Check table size against the extension's limits** (about 3M rows for pg_bolt v0.2.0; GPU memory for the rest).
5. **Plan for a crash** (PG-Strom's GPU fault restarts the whole database) and **pin and re-test versions**.

### 8.5 What was not tested

* **Hardware:** one GPU model (RTX 5090), one slot, no datacenter GPU, no GPUDirect Storage, no second GPU in use.
* **Versions:** PG-Strom current master (commits after `0beff1d`), a pg_bolt build with newer multi-column GROUP BY, a newer PGPU.
* **Features and workloads:** PG-Strom GPU-Cache, Arrow/Parquet tables and multi-GPU; PostgreSQL 17 and 18; tables much larger than 50M rows; 768-dimension vectors at 10M rows; vector search under concurrent writes; PGPU's multi-level index.
* **Causes, traced in the public source but not confirmed by a re-run:**
  * *PG-Strom crash:* the device-side assertion is `cuda_gpupreagg.cu:77` (`cmeta->attlen == sizeof(int64_t)`), in the code that sizes a `count(*)` output column of the GPU pre-aggregation. It reproduced with 0 parallel workers on two GPUs, so it is not a parallelism or slot effect. Why the column description is wrong under concurrency is unknown; the open upstream issue about a race in kernel buffer writes (#1060) is a candidate. Two PG-Strom settings were left at their defaults and not tried: `pg_strom.max_async_tasks` (GPU worker threads per GPU) and the GPU memory-pool settings.
  * *pg_bolt flat queue:* by design. One persistent worker thread takes requests from the shared-memory ring and runs them one at a time. `pg_bolt.ipc_ring_slots` sets how many requests may wait (queue depth), not how many run at once, so it is not a throughput setting.
  * *PGPU recall gap:* a configuration cause, partly confirmed by a re-run (section 6.8): batching at the default `batch_size` explains about half of it (3.2 to 1.9 points at probes 80); the rest did not move with more iterations or restarts.
  * *Mechanism:* PGPU clusters in batches of `batch_size` rows (default 100,000). With `lists` x `sampling_factor` samples (3,906 x 256 = 1.0M at 1M; 12,642 x 256 = 3.2M at 10M) it runs about 10 and 33 batches, then merges the batch centres with a second, weighted k-means (our logs show `uses_batching: true`). The k-means is cuVS's hierarchical (balanced) variant, with no setting to change it.
* **PostgreSQL versions:** all three project documents target newer versions than 16. PG-Strom v6.1 documents "PostgreSQL v15 or later"; pg_bolt lists PostgreSQL 15 to 18 (its Docker example uses 17); PGPU's default build feature is `pg17` and its own script targets 18. PostgreSQL 16 was chosen here for the matching pgvector and VectorChord packages, so 17 and 18 are untested, not unsupported.
* **Features that exist but were not exercised** (PG-Strom docs, at the tested commit): GPU-Cache (a GPU copy of a table kept current by a row trigger and a redo log, with a `max_num_rows` limit, default 10,485,760, and a "corrupted" state when exceeded), Arrow/Parquet foreign tables (read-only), and multiple GPUs (the GPU service starts worker threads per GPU; GPU-Cache takes a `gpu_device_id`; the Pinned Inner Buffer on several GPUs can thrash). PGPU's two-level index is supported through `lists => ARRAY[n, m]` and was tried at 1M rows (section 6.8). GPU-Cache, Arrow/Parquet and multi-GPU were not tested because the benchmark exposed one GPU and plain tables.
