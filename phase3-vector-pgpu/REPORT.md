# Phase 3 report: GPU index build (PGPU) vs CPU pgvector, with retrieval metrics

Run date: 2026-12-01. Raw data: `results/` (gitignored). Tables: `results/summary.md`; per-setting curves in `results/query/<dataset>/arm-*.sweep.csv`.
Phase 1 (read-only analytics) is in `../phase1-readonly-pgstrom/REPORT.md`, Phase 2 (concurrent reads and writes) in `../phase2-concurrent-rw-pgbolt/REPORT.md`.

## 1. Motive

**Question.** PGPU moves one step of vector-index creation, the k-means that finds the cluster centres, onto the GPU. Does that make index
building faster, and is the index it produces as good as one built entirely on the CPU?

PGPU does **not** speed up queries. Every query in every arm runs on the CPU. So the GPU can only win on build time, and a faster build
is only worth having if the index is as accurate and as fast to search. Speed numbers are therefore always reported next to recall.

## 2. Benchmark setup

| Item | Value |
|---|---|
| Arms | **A** pgvector HNSW (m=16, ef_construction=64), CPU. **B** pgvector IVFFlat, CPU. **C** VectorChord `vchordrq`, CPU k-means. **D** VectorChord `vchordrq`, GPU k-means through PGPU. C vs D is the like-for-like GPU comparison; A and B are the usual pgvector baselines |
| Software | PostgreSQL 16, pgvector 0.8.7, VectorChord 1.1.1, PGPU v2.0.0 (commit `78a76fe`) built for PG 16, NVIDIA cuVS 25.12 (CUDA 13.1), image built from `docker/Dockerfile` |
| Parity | Two containers with identical limits (16 CPUs, 28 GB, 12 GB shared memory) and identical PostgreSQL settings (`maintenance_work_mem` 8 GB, 15 parallel maintenance workers). Arms A, B and C run on one, arm D on the other. Both hold identical data (fingerprints match, Gate G1) |
| GPU | One NVIDIA RTX 5090 (32 GB), used only by arm D's index build |
| Distance | **Cosine** for every arm and for the ground truth |
| Dataset 1 | **Cohere wikipedia embeddings**, 1,000,000 x 768, 1,000 queries (Hugging Face `YoKONCy/Cohere-1M-wikipedia-768d`, Apache-2.0). The vectors are **not** unit length (norm 12 to 17) although the dataset card says they are, which is why cosine, not inner product, is used |
| Dataset 2 | **DEEP image embeddings**, 9,990,000 x 96, first 1,000 of 10,000 queries (`deep-image-96-angular`, ann-benchmarks) |
| Why two different dimensions | A 10M-row, 768-dimension set is 30 GB for one copy, before the table, the indexes and two instances, so it does not fit this machine's disk. The two datasets differ in size **and** dimension, so they are two separate studies, not a scaling curve |
| Ground truth | The exact nearest neighbours shipped with each dataset. Before use, the top-10 of 25 queries was recomputed by brute force: overlap **1.0000** on both |
| Index size | VectorChord (C and D): `lists` = 4 x sqrt(rows), capped at rows / 256 (3,906 at 1M, 12,642 at 10M). IVFFlat: pgvector's rule, rows / 1000 (1M) or sqrt(rows) (10M). C and D always use identical lists and settings |
| Builds | 3 builds per arm at 1M. At 10M: 2 for C and D, 1 for A and B (a CPU HNSW build takes 7 minutes). The last build of each arm is the one evaluated |

## 3. Method

1. **Gate 3.0.** PGPU builds an index on 20,000 vectors on the GPU, and the index's results are compared with exact search. Result: **PASS**, recall@10 0.984. This gate ran twice because the first image failed it (section 6, findings 1 to 3).
2. **Load and Gate G1.** Both instances load the same vectors by binary COPY; a fingerprint (row count, sum of norms, md5 of every 1000th vector) must be identical. It was, on both datasets.
3. **Build.** Per arm: drop the index, restart the instance, warm the table with one scan, then time `CREATE INDEX` (or PGPU's `create_vector_index_on_gpu`) wall-clock. Recorded per build: index size, peak container memory (1 Hz sampling), GPU utilisation and memory (1 Hz). For arm D the GPU centroid step is timed separately afterwards, so it cannot warm anything for the timed build.
4. **Quick check after every build.** Recall@10 at one fixed setting. K-means is randomised, so builds differ; this shows by how much.
5. **Sweep.** On the last build: 7 or 8 search settings per arm (`ef_search` 10 to 640 for HNSW; `probes` 1 to 200 for IVFFlat and 1 to 320 for VectorChord). One warm-up pass, then 1,000 queries, one client, sequential. Each setting also runs a separate top-100 pass.
6. **Concurrency.** At the cheapest setting that reaches recall@10 of 0.90 and of 0.95: 1, 8 and 32 client threads for 20 s each.
7. **Equal-recall comparison.** Arms are compared at equal recall (cheapest tested setting that reaches the target), never at equal parameters.

### Metrics (all against exact ground truth, on the returned ids)

| Metric | Meaning |
|---|---|
| recall@1 | the true nearest neighbour is the first result |
| recall@10 / @100 | share of the true top-10 / top-100 that was returned |
| nDCG@10 | position-weighted: true neighbours near the top score more (binary relevance: id is in the true top-10) |
| MRR | 1 / rank of the true nearest neighbour inside the returned 10 (0 if missing) |
| distance ratio | returned vs exact distances, recomputed from the vectors (1.0 is perfect) |
| recall@10 p5, share of queries below 0.8 | the spread; a good mean can hide bad queries |
| latency, QPS | p50/p95/p99 and queries per second, 1 client; 8 and 32 clients at the equal-recall points |

## 4. Results

### 4.1 Index build

**Cohere 1M x 768 (3 builds each)**

| Arm | Build s (mean, min to max) | Index size | Peak memory | GPU use during build |
|---|---|---|---|---|
| A HNSW (CPU) | 82.3 (82.1 to 82.4) | 3.81 GiB | 16.1 GiB | none |
| B IVFFlat (CPU) | 29.9 (29.3 to 30.6) | 3.82 GiB | 9.5 GiB | none |
| C VectorChord, CPU k-means | 36.3 (36.0 to 36.6) | 4.07 GiB | 8.4 GiB | none |
| D VectorChord, GPU k-means (PGPU) | **15.8 (15.7 to 15.9)** | 4.07 GiB | 10.4 GiB | peak 100% utilisation, 0.95 GB |

GPU centroid step alone: **6.4 s** of D's 15.8 s. D is **2.3x faster** than C.

**DEEP 10M x 96 (C and D: 2 builds; A and B: 1 build)**

| Arm | Build s | Index size | Peak memory | GPU use during build |
|---|---|---|---|---|
| A HNSW (CPU) | 445.8 | 6.45 GiB | 15.6 GiB | none |
| B IVFFlat (CPU) | 133.8 | 3.82 GiB | 7.5 GiB | none |
| C VectorChord, CPU k-means | 151.2 (149.1 to 153.3) | 4.99 GiB | 8.6 GiB | none |
| D VectorChord, GPU k-means (PGPU) | **81.5 (81.1 to 82.0)** | 4.99 GiB | 10.6 GiB | peak 84% utilisation, 0.67 GB |

GPU centroid step alone: **7.2 to 12.3 s** of D's 81.5 s. D is **1.9x faster** than C. The saving is about 70 s, but the GPU part of the
build is only about 10% of D's time; the rest (about 70 s) is VectorChord's own CPU index build, which the GPU does not touch. That is
why the speed-up shrinks from 2.3x to 1.9x as the index-building share grows with the table.

### 4.2 Recall at the same search setting (VectorChord, C vs D)

Recall@10 as the search effort `probes` rises, same index parameters, only the centroids differ:

| probes | 1M: C | 1M: D | 10M: C | 10M: D |
|---|---|---|---|---|
| 10 | 0.813 | 0.741 | 0.809 | 0.779 |
| 20 | 0.877 | 0.823 | 0.900 | 0.874 |
| 40 | 0.924 | 0.886 | 0.946 | 0.936 |
| 80 | 0.956 | 0.930 | 0.976 | 0.970 |
| 160 | 0.979 | 0.964 | 0.990 | 0.987 |
| 320 | 0.991 | 0.985 | 0.997 | 0.994 |

**The GPU-centroid index is less accurate at every search setting**, and the gap closes as more clusters are probed. It is larger at 1M
(4 to 7 points at probes 10 to 40) than at 10M (1 to 3 points). Build to build, recall at a fixed setting moves by 0.002 to 0.010, so
the gap is real, not noise.

### 4.3 Equal recall: what each arm costs to reach recall@10 of 0.95

Cheapest tested setting that reaches the target. Latency and QPS: one client unless stated.

**Cohere 1M x 768**

| Arm | Setting | recall@1 | recall@10 | recall@100 | nDCG@10 | MRR | dist. ratio | queries below 0.8 | p50 ms | p95 ms | QPS 1 client | QPS 8 | QPS 32 |
|---|---|---|---|---|---|---|---|---|---|---|---|---|---|
| A HNSW | ef_search 80 | 0.946 | 0.952 | 0.774 | 0.965 | 0.946 | 1.0053 | 5.8% | 1.36 | 1.76 | 744 | 4,828 | 6,239 |
| B IVFFlat | probes 50 | 0.994 | 0.974 | 0.952 | 0.983 | 0.994 | 1.0017 | 2.1% | 36.6 | 49.8 | 27 | 156 | 123 |
| C VectorChord, CPU k-means | probes 80 | 0.983 | 0.956 | 0.914 | 0.970 | 0.983 | 1.0030 | 4.6% | 2.68 | 6.08 | 324 | 1,981 | 2,358 |
| D VectorChord, GPU k-means | probes 160 | 0.977 | 0.964 | 0.934 | 0.976 | 0.977 | 1.0026 | 3.1% | 3.80 | 8.00 | 231 | 1,401 | 1,585 |

**DEEP 10M x 96**

| Arm | Setting | recall@1 | recall@10 | recall@100 | nDCG@10 | MRR | dist. ratio | queries below 0.8 | p50 ms | p95 ms | QPS 1 client | QPS 8 | QPS 32 |
|---|---|---|---|---|---|---|---|---|---|---|---|---|---|
| A HNSW | ef_search 160 | 0.977 | 0.968 | 0.919 | 0.979 | 0.977 | 1.0016 | 3.0% | 2.29 | 2.84 | 457 | 3,225 | 5,196 |
| B IVFFlat | probes 50 | 0.991 | 0.983 | 0.973 | 0.989 | 0.991 | 1.0008 | 1.4% | 38.2 | 66.9 | 24 | 167 | 210 |
| C VectorChord, CPU k-means | probes 80 | 0.983 | 0.976 | 0.961 | 0.985 | 0.984 | 1.0013 | 2.2% | 7.44 | 30.4 | 94 | 605 | 772 |
| D VectorChord, GPU k-means | probes 80 | 0.977 | 0.970 | 0.950 | 0.981 | 0.978 | 1.0018 | 2.9% | 7.62 | 35.6 | 86 | 547 | 693 |

At the 0.90 target the picture is the same (full table in `results/summary.md`): at 1M, C needs `probes` 40 (483 QPS) and D needs 80
(345 QPS); at 10M, C reaches 0.900 at `probes` 20 and D needs 40.

**Reading the equal-recall rows.** Settings come from a fixed grid, so recalls are close but not identical (for example 1M: C 0.956 vs D
0.964 at the next grid step). The cost of the GPU-built index is therefore: **at 1M, twice the probes and about 30% fewer queries per
second for the same recall; at 10M, the same probes and about 9% fewer queries per second**, with recall 0.6 points lower.

### 4.4 Ranking quality beyond recall@10

* **nDCG@10, MRR and recall@1** track recall@10 and give the same ordering of arms at every setting; no arm returns good neighbours in a bad order.
* **Distance ratio** is within 0.5% of exact for every arm at recall 0.95 (1.0016 to 1.0053): when an approximate neighbour is wrong it is almost as close as the true one.
* **Recall@100 for HNSW is low at small `ef_search`** (0.774 at 80) by construction: HNSW can return at most `ef_search` candidates, so a top-100 request needs `ef_search` of 160 or more (0.929 at 160). It is not an index defect.
* **Weak queries.** At the 0.95 point, 2 to 6% of queries still score below 0.8; IVFFlat and HNSW at higher effort have the fewest.

## 5. Summary

| Question | Answer |
|---|---|
| Does the GPU make the index build faster? | **Yes.** VectorChord builds 2.3x faster at 1M x 768 (36 s to 16 s) and 1.9x faster at 10M x 96 (151 s to 82 s). The GPU itself is busy only 6 to 12 s of that; the rest is CPU work PGPU does not touch |
| Is the GPU-built index as good? | **Slightly worse.** At the same `probes`, recall@10 is lower (up to 7 points at 1M, 1 to 3 at 10M); the gap closes as `probes` rises. Reaching 0.95 costs 2x the probes at 1M and the same probes (0.6 points lower recall) at 10M |
| Does the GPU speed up queries? | **No, by design.** Queries run on the CPU in every arm |
| Was the GPU build a win overall? | For build time yes (about 2x); for the finished index, no: the same recall costs more per query at 1M. It pays off if an index is rebuilt often and a slightly higher `probes` is acceptable; it does not if the index is built once and queried constantly |
| Fastest arm to query at equal recall | **HNSW**: 744 QPS (1M) and 457 QPS (10M) at recall 0.95, p50 1.4 ms and 2.3 ms |
| Fastest to build | **GPU VectorChord (D)** at both sizes: 16 s at 1M (IVFFlat 30 s, CPU VectorChord 36 s, HNSW 82 s) and 82 s at 10M (CPU VectorChord 151 s, IVFFlat 134 s, HNSW 446 s) |
| Weakest | **IVFFlat** for queries (24 to 27 QPS at recall 0.95) |

## 6. Findings about PGPU itself

1. **PGPU v2.0.0 cannot be built by outside users as published.** Its `Cargo.toml` depends on a pgrx fork (`github.com/EnterpriseDB/pgrx`, branch `develop-v0.16.1-edb`) that requires credentials. It uses none of that fork's extra features, so this image builds it against upstream pgrx 0.16.1. Cargo.lock is dropped because it pins the fork.
2. **`distance_operator => 'cos'` is broken.** PGPU builds the operator-class name as `vector_{operator}_ops`, giving `vector_cos_ops`, which does not exist (the real name is `vector_cosine_ops`). The GPU k-means finishes and the index step then fails. This image patches that one line (`cos` to `cosine`). Nothing else in PGPU was changed.
3. **PGPU refuses a run where `lists x sampling_factor` exceeds the row count** (default factor 256: 1M rows allow at most 3,906 lists). At 1M the lists for C and D were capped at 3,906 to match; at 10M it does not bind.
4. **Its index is always named `<table>_pgpu_ext` and always uses the column named `embedding`** (the `column_name` argument is not used for the index). The harness renames the index after the timed section.
5. **Build needs:** CUDA 13.1 toolchain, cuVS 25.12 from the RAPIDS conda channel, Rust (stable), cargo-pgrx 0.16.1 and CMake 3.30 or newer. The finished image is 19.4 GB.
6. **Licence:** AGPL-3.0.

## 7. Caveats

* **Cause of the quality gap not established.** The GPU path and VectorChord's CPU path both default to 256 samples per cluster and 10 k-means iterations as far as documented, but I did not verify that the two k-means implementations use the same initialisation, sampling or iteration count. The result is measured; the reason is not.
* **Index-build parity.** For C the harness sets VectorChord's `build_threads` to 16. PGPU's own `CREATE INDEX` does not set it, so D's index phase uses VectorChord's default. If that default is lower, D's index phase is handicapped, so D's measured speed-up is if anything conservative. Not verified.
* **Single builds at 10M for A and B**; two for C and D. The 1M figures have three builds each and their spread is small (below 1% in build time; 0.002 to 0.010 in recall).
* **Concurrency numbers use a Python thread-based client on the same machine** sharing CPU with the database. The ordering of arms is reliable; the absolute QPS of the fastest arms at 8 and 32 clients may be limited by the client (HNSW at 32 clients).
* **Two separate datasets**, different dimensions; do not read 1M vs 10M as a size trend.
* **"Equal recall" is the nearest grid point**, so recalls differ by a few thousandths between arms.
* **Memory** is container memory sampled once a second, so short peaks can be missed; it includes the page cache the build pulls in.
* **Only one GPU and one GPU model**; no other cuVS or PGPU version was tried.

## 8. Reproducing

`scripts/run-phase3.sh --start [dataset ...]` (manual only). It checks disk, builds the image if missing, runs Gate 3.0, validates each
dataset, loads both instances, checks the fingerprints, builds and evaluates the four arms, writes `results/summary.md`, and removes the
dataset's data volumes when it finishes. Datasets are downloaded to `data/` first (see `README.md`). `ARMS="C D"` repeats chosen arms.

Fixes made to the harness during this run, none affecting the reported numbers: the HNSW build needed more shared memory than the first
container setting (raised to 12 GB on both instances); the VectorChord check query ran before `probes` was set; the `pgpu` extension
was not created by the loader; arm C was rebuilt after the 1M `lists` cap was introduced so that C and D use identical settings.
