# Phase 3: vector index build, PGPU (GPU) vs CPU pgvector, with retrieval metrics

**Manual trigger only.** Nothing starts this phase automatically. Run `scripts/run-phase3.sh --start` when you are ready.

## What PGPU does
PGPU computes k-means centroids on the GPU (NVIDIA cuVS) and passes them to **VectorChord**, which builds its index around them.
**It does not speed up queries.** So this phase compares **index build time** and the **quality of the resulting index**. Queries run on
the CPU in every arm. PGPU is **AGPL-3.0**.

## Arms
| Arm | Index | Build |
|---|---|---|
| A | pgvector HNSW (m=16, ef_construction=64) | CPU |
| B | pgvector IVFFlat | CPU |
| C | VectorChord (vchordrq), lists = 4*sqrt(rows) | CPU k-means |
| D | VectorChord (vchordrq), same lists | **GPU k-means via PGPU** |

C vs D is the like-for-like GPU comparison. A and B are the "normal CPU pgvector" baselines. All use **cosine** distance.

## Data (real embeddings, shipped exact ground truth)
| Dataset | Rows x dim | Queries | Source |
|---|---|---|---|
| cohere1m | 1,000,000 x 768 | 1,000 | Hugging Face `YoKONCy/Cohere-1M-wikipedia-768d` (Apache-2.0); vectors are NOT unit length (norm 12 to 17), ground truth is cosine |
| deep10m | 9,990,000 x 96 | first 1,000 of 10,000 | ann-benchmarks `deep-image-96-angular` |

A 10M-row, 768-dimension set (30 GB for one copy, before the table, indexes and two instances) does not fit this machine's disk, so the
10M run uses the 96-dimension set. The two datasets therefore differ in dimension as well as size; read them as two separate studies.
`scripts/prepare_data.py` converts each to one raw layout and re-checks the shipped ground truth against exact brute force (must match).
Datasets are downloaded into `data/` (gitignored).

## Metrics (all against exact ground truth, per search setting)
recall@1, recall@10, recall@100, nDCG@10, MRR of the true nearest neighbour, distance ratio (returned vs exact distances), per-query
recall spread (p5, share below 0.8); single-client latency p50/p95/p99 and QPS; 8 and 32 clients at the equal-recall settings;
build time (mean, min, max over repeated builds), index size, peak container memory, GPU utilisation and memory during the build.
Compare arms **at equal recall** (0.90 and 0.95), never at equal parameters.

## Steps
| Script | Purpose |
|---|---|
| scripts/10-build.sh | build the image (CUDA 13.1, cuVS 25.12, VectorChord 1.1.1, PGPU v2.0.0 for PG 16) |
| scripts/00-verify-pgpu.sh | **Gate 3.0**: PGPU builds a usable index on 20,000 vectors, on the GPU |
| scripts/prepare_data.py | dataset layout + ground-truth check |
| scripts/20-load.sh `<ds>` cpu/gpu | binary COPY load; the two fingerprints must match (Gate G1) |
| scripts/30-build-indexes.sh `<ds>` A/B/C/D [reps] | timed builds + quick recall per build |
| scripts/40-evaluate.sh `<ds>` A/B/C/D | full metric sweep and concurrency |
| scripts/35-tuning.sh --start `<load\|recall\|scale\|twolevel>` [ds] | add-on: PGPU settings (`batch_size`, `kmeans_iterations`, `kmeans_nredo`), more client processes, two-level index; results in `results/tuning/` |
| scripts/summarize.py | tables in `results/summary.md` |
| scripts/run-phase3.sh --start [ds ...] | everything, stopping at a failed gate; removes a dataset's volumes when it is done |
| scripts/99-down.sh [--purge --yes] | stop; optionally delete volumes and image |

Python tooling (numpy, h5py, psycopg) lives in `.venv/` (created from `requirements.txt`).

## Build notes (deviations from upstream, also stated in the report)
PGPU v2.0.0 depends on a pgrx fork that is not publicly readable; the image builds it against upstream pgrx 0.16.1 for PostgreSQL 16.
cuVS comes from the RAPIDS conda packages. See the header of `docker/Dockerfile`.
