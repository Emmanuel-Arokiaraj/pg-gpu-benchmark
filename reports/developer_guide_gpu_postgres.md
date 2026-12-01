# Developer guide: PostgreSQL on a GPU server (PG-Strom, pg_bolt, PGPU)

Written for developers and DBAs who have a GPU server and want to know **which extension to use, how to set it up, how to run it safely, and where it breaks.**
Everything here comes from a benchmark of PostgreSQL 16 on one machine with one NVIDIA RTX 5090 (32 GB, PCIe Gen 5 x16). Where a statement is
a measurement it says so; where it is an inference it says that too. Versions tested: PG-Strom master commit `0beff1d`, pg_bolt v0.2.0, PGPU v2.0.0.

---

## 1. Choose the extension first

| Your workload | Use | Expected benefit | Main risk |
|---|---|---|---|
| Few users, big tables (tens of millions of rows), heavy expressions or time-bucket aggregates | **PG-Strom** | 3x to 11x per query at one client; CPU relief (CPU 66% → 6% busy under readers, write p99 41 ms → 2 ms) | Throughput flat under concurrency; **GPU service crashes restart the whole database**; one wrong-results case |
| Small, read-mostly table (up to ~3M rows), simple single-table aggregates, staleness is acceptable | **pg_bolt** | Works, but 0.3 to 0.6x of plain PostgreSQL's throughput in our test | **Stale answers with no warning**; 256 MiB table limit |
| Vector search, indexes rebuilt often or many large indexes | **PGPU** (with VectorChord) | Index build 1.9x to 2.3x faster | Index slightly less accurate at the same search setting; queries not accelerated |
| Many concurrent users, OLTP, or any shared production database | **None. Stay on the CPU** | | |

One-line summary of what each one is:

* **PG-Strom** moves scans, joins and aggregates of ordinary SQL to the GPU. It reads the live table, so it sees every committed write. No SQL change is needed.
* **pg_bolt** copies a table into GPU memory and answers `bolt.query(...)` calls from the copy. The copy is not updated until you refresh it.
* **PGPU** runs only the k-means step of a **VectorChord** vector index build on the GPU. It does nothing for queries.

The GPU is a good fit only for **large, scan-shaped, low-concurrency** queries and for **large regular jobs** like k-means. A multi-core CPU
running plain PostgreSQL is a strong baseline and scales with clients; none of these extensions scales that way.

---

## 2. Prepare the GPU server (applies to all three)

### 2.1 Check the hardware before installing anything

```bash
nvidia-smi                                   # driver version, GPU model, memory
nvidia-smi -q -d PCIE | grep -E "Gen|Width"  # current PCIe generation and link width
nvidia-smi --query-gpu=index,name,pcie.link.gen.current,pcie.link.width.current --format=csv
```

**Check the PCIe link of every GPU, and use the widest one.** Two identical cards in the same machine measured 57.8 GB/s (Gen 5 x16) and 6.5 GB/s
(Gen 4 x4): a 9x difference caused by the motherboard slot, with no sign of it in PostgreSQL's logs. Scan-heavy queries are bound by that transfer. Use the
card that is **not** driving a desktop session, and do not trust a GPU benchmark on a link narrower than x8.

Select the GPU explicitly (a container sees only the card you give it):

```bash
docker run --gpus '"device=0"' ...           # GPU index 0 only
```

To measure real host-to-GPU bandwidth, run any pinned-memory copy test (for example the `bandwidthTest` sample from the CUDA samples) inside the same container.

### 2.2 Software

| Need | Detail |
|---|---|
| NVIDIA driver | recent enough for your CUDA toolkit (tested: 595.91 with CUDA 13.2) |
| Container runtime | Docker with the NVIDIA container toolkit, so that `--gpus` works. A quick check: `docker run --rm --gpus all nvidia/cuda:13.2.1-base-ubuntu24.04 nvidia-smi` |
| CUDA toolkit (build time) | matched to the extension: PG-Strom CUDA 13.2, pg_bolt 12.9, PGPU 13.1 (all tested) |
| PostgreSQL | 16 (tested). PG-Strom, pg_bolt and PGPU are all built per PostgreSQL major version, so install the matching `-server-dev` package |
| Disk | GPU extensions are built from source; images are 10 to 15 GB. Keep temp space for spills: one CPU query needed ~40 GB of temp space |
| GPUDirect Storage | **not available on GeForce cards.** Every scan goes disk → page cache → host RAM → PCIe → GPU. Datacenter cards may behave differently; this was not tested |

### 2.2a How much GPU memory to plan for

Measured on a 32 GB card (whole-card `nvidia-smi` memory, which includes the extension's pool and CUDA context; idle is 15 MiB):

| Extension and workload | Peak | Note |
|---|---|---|
| PG-Strom, 50M rows (5.2 GB table) | up to **19.3 GB** | time-bucket aggregate; most other queries 4.4 to 7 GB; a 2M-group GROUP BY 12 GB |
| PG-Strom, queries it does not offload | 0.64 GB | the service context only |
| PG-Strom, 2.5M rows with 16 readers and writers | 4.9 GB | memory is kept after a query (pool) |
| pg_bolt, 2.5M rows (216 MB as Arrow) | up to 10 GB at 16 readers | far more than the table: each concurrent query allocates working memory; capped by `pg_bolt.max_vram_mb` |
| PGPU index build | 0.96 GB (1M x 768), 0.68 GB (10M x 96); 3.7 GB with `batch_size` above the sample count | a small card is enough |

Size the card for the biggest single query of PG-Strom and for the concurrent readers of pg_bolt, not for the table.

### 2.3 Run in a container, one per role

A practical pattern, and the one used for the benchmark: one image, two containers, with only `shared_preload_libraries` differing, so you can compare CPU and GPU on identical data.

```bash
# CPU reference instance and GPU instance from the same image; the GPU one gets the card and a bigger /dev/shm
docker run -d --name pg_cpu --cpus 16 --memory 28g --shm-size 2g -p 127.0.0.1:55432:5432 myimage:latest
docker run -d --name pg_gpu --cpus 16 --memory 28g --shm-size 2g --gpus '"device=0"' -p 127.0.0.1:55433:5432 myimage:latest
```

Bind to loopback, and never run an experimental GPU extension next to a production database on the same host unless you have limited its blast radius (a PG-Strom GPU fault restarts every backend in that PostgreSQL instance).

### 2.4 PostgreSQL settings that were identical on every instance

These are the values used for both CPU and GPU arms (16 CPUs, 28 GB RAM container). Scale to your own server:

```conf
shared_buffers = 8GB
work_mem = 64MB
random_page_cost = 1.1          # NVMe
jit = off
max_parallel_workers_per_gather = 8     # per phase; see each section for the value used
max_worker_processes / max_parallel_workers = 16 or more
```

Rule: **give the CPU its best setting too.** Calibrate `max_parallel_workers_per_gather` on the CPU first (we tested 0, 2, 4, 8 and 8 won), and then compare.
For PG-Strom the best value was 2, and the throughput was the same as with 8.

### 2.5 Always verify before trusting an answer

Three checks that found the real problems in this work:

1. **Same data**: compare a fingerprint (count, a checksum such as `md5(string_agg(...))` over every N-th row) on the CPU and GPU instances.
2. **It really ran on the GPU**: `EXPLAIN` shows a GPU plan node, or `nvidia-smi` shows utilisation during the query.
3. **Same results**: run each query with the extension on and off and compare the result hashes.

---

## 3. PG-Strom

### 3.1 What it supports best

* Large tables (tested up to 50M rows, 5.2 GB; offload did not happen at all on a 300k-row table, 2M rows was enough).
* **Expression-heavy aggregates and time bucketing at one client**: 11x on a time-bucket aggregate, 3.1x on compute-heavy arithmetic, 1.5 to 1.8x on ordinary grouped aggregates (measured).
* **Mixed read/write systems where the CPU is the bottleneck**: readers move to the GPU, the CPU idles, and write latency drops.
* Queries that scan the live table with no application change.

It does **not** offload index lookups, `percentile_cont` or `count(DISTINCT)`; these stay on the CPU.

### 3.2 Install (source build, pinned commit)

Release 6.1.0 with CUDA 12.9 hit an upstream crash (`CUDA_ERROR_MISALIGNED_ADDRESS`) that master fixes, so we used a pinned master commit.

```bash
# OS packages (Ubuntu 24.04, PostgreSQL 16, CUDA devel image)
apt-get install -y build-essential clang-18 llvm-18 git curl ruby \
    libelf-dev libnuma-dev libssl-dev liblz4-dev libzstd-dev zlib1g-dev libcurl4-openssl-dev \
    postgresql-16 postgresql-server-dev-16

# Arrow / Parquet headers (only needed because master builds arrow_fdw): pin the exact version
apt-get install -y libarrow-dev=23.0.1-1 libparquet-dev=23.0.1-1     # from the Apache Arrow apt repository

# Build and install
git clone https://github.com/heterodb/pg-strom.git
git -C pg-strom checkout 0beff1d49d468f320d2e35852117143e788f42dd     # pin; re-test before moving
make -C pg-strom/src -j8 PG_CONFIG=/usr/lib/postgresql/16/bin/pg_config
make -C pg-strom/src PG_CONFIG=/usr/lib/postgresql/16/bin/pg_config install
```

Notes from our build:

* CUDA 13.2 needed a **small host-build patch** (vector types). Upstream commit `f44cc92` ("self defined vector type, instead of nvcc vector type") appears to address that area.
* If you build inside `docker build` there is no GPU visible; at our commit the Makefile then targets `compute_75`. Building with a GPU visible (native architecture) was not tried.
* Pin the exact commit and the exact Arrow version; both moved during the benchmark.

### 3.3 Enable

```conf
# postgresql.conf   (requires a restart)
shared_preload_libraries = 'pg_strom'
```

```sql
CREATE EXTENSION pg_strom;
```

Check it loaded and sees the GPU:

```sql
SHOW shared_preload_libraries;
SELECT * FROM pgstrom.device_info LIMIT 5;     -- view name may differ by version; \dv pgstrom.*
```

Then check that a candidate query **actually offloads**:

```sql
EXPLAIN (ANALYZE, COSTS OFF)
SELECT date_trunc('hour', ts), count(*), sum(bytes_out)
FROM api_logs GROUP BY 1;
-- look for: Custom Scan (GpuPreAgg) / (GpuScan) / (GpuJoin)
```

Turn it off per session to compare (same SQL, same data):

```sql
SET pg_strom.enabled = off;
```

### 3.4 Use it well

* **Match parallel workers.** Set `max_parallel_workers_per_gather` the same for GPU and CPU comparisons. PG-Strom did not need more than 2.
* **Keep concurrency low.** With one GPU service, throughput stayed at 2.4 to 3.6 queries/s from 1 to 32 clients, while plain PostgreSQL scaled. For a filter-plus-aggregate shape stay below 4 concurrent clients; `count(DISTINCT)` crashed at 8.
* **Do not expect a win for joins or high-cardinality GROUP BY.** From 4 clients, joins ran at 0.5 to 0.65x of the CPU, a 2M-group GROUP BY at 0.75x (every request timed out at 32 clients). Test those two shapes yourself.
* **Give it a large table** (millions of rows) and expect a floor of roughly 385 to 415 ms for a scan of a 10 GB table even on a Gen 5 x16 link, because data movement, not computation, dominates.
* **Settings left at default and never tuned:** `pg_strom.max_async_tasks` (GPU worker threads per GPU; the manual shows 16, the parameter reference lists 12) and the `pg_strom.gpu_mempool_*` memory-pool settings. The manual says changing `max_async_tasks` takes effect immediately (`SET pg_strom.max_async_tasks = 24`). Whether it affects the flat throughput or the crashes was not tested.
* **Where the crash happens.** The failures we captured are a device-side assertion at `cuda_gpupreagg.cu:77` (`cmeta->attlen == sizeof(int64_t)`) in the code that writes a `count(*)` output column of the GPU pre-aggregation; it also happens with 0 parallel workers. The reason is unknown; it is not a setting we found.
* **Plan for faults.** `pg_strom.cpu_fallback` (default `notice`) only re-runs a query on the CPU for the "CPU ReCheck" case, so a CUDA error or service crash still aborts the query. A fault in the GPU service restarts every PostgreSQL backend. Wrap use in retry logic, run it on a dedicated analytics instance, and monitor for `CUDA_ERROR` in the server log:

```bash
grep -E "CUDA_ERROR|GPU service|terminated by signal" /path/to/postgresql.log
```

* **Compare results with the CPU on every new query shape.** We found **wrong results** for `corr`, `covar_pop` and `regr_slope` over two different columns (about 0.52 on the GPU against 0.00 on the CPU). Keep such aggregates on the CPU (`SET pg_strom.enabled = off` for that query) until fixed.
* **Resources:** up to 19.3 GB of GPU memory was used on a 50M-row table; size the card accordingly.

### 3.5 Known limitations and open issues (PG-Strom)

| Area | What we saw | Upstream tracker status (checked 2026-12-01) |
|---|---|---|
| Wrong results | `corr/covar_pop/regr_slope` over two different columns differ from PostgreSQL | no issue found |
| Crashes under concurrency | device-side assertion in the GPU pre-aggregation kernel (`CUDA_ERROR_ASSERT`) at 4+ clients on filter-aggregate scans, on `count(DISTINCT)` at 8 clients, and with concurrent writes from 8 readers; also with 0 parallel workers | #951 same symptom, open; #1060 (a race in kernel buffer writes) possibly related |
| Misaligned address / hang after crash | `CUDA_ERROR_MISALIGNED_ADDRESS` in parallel GpuScan; a restarted service can hang later queries | #1059 open: the fix we pinned is the first of three the maintainer lists |
| Wedged service after a crash | later queries time out; a plain query never returned until its backend was killed | related to #1059 |
| Join performance | joins 0.5 to 0.65x of CPU from 4 clients | #1054, #1055 open (the planner picks GPU joins where CPU is better) |
| Throughput ceiling | one GPU service: 2.4 to 3.6 qps regardless of clients | design limit |
| No safety net for GPU faults | `pg_strom.cpu_fallback` (default `notice`) covers only "CPU ReCheck" returns, not CUDA errors or crashes | design limit |
| Build | CUDA 13 build failures; a no-GPU build can target an old architecture | #931, #944 open; #1041 checked and not applicable at our commit |
| Not tested | GPU-Cache (about 10 open issues), Arrow/Parquet tables, GPUDirect, multi-GPU | |

The tracker listed 71 open issues. Re-check it before you adopt a version.

---

## 4. pg_bolt

### 4.1 What it supports best

Small (up to about 3M rows of the schema we used, 256 MiB as Arrow), **read-mostly** tables queried with **single-table aggregates**, where the
application can call a function and tolerate answers that are as old as the last refresh. It is not a drop-in accelerator: ordinary SQL did not use it.

### 4.2 Install (source build)

```bash
# Rust toolchain: use "stable"; cargo-pgrx 0.19.4 needs a recent rustc
curl -sSf https://sh.rustup.rs | sh -s -- -y --profile minimal --default-toolchain stable

# pg_bolt v0.2.0 expects the craton-bolt crate (0.12.x) in ../bolt
mkdir bolt && curl -fsSL "https://crates.io/api/v1/crates/craton-bolt/0.12.1/download" | tar xz --strip-components=1 -C bolt
git clone --branch v0.2.0 --depth 1 https://github.com/craton-co/pg-bolt.git pg_bolt

cargo install cargo-pgrx --version 0.19.4 --locked
cargo pgrx init --pg16 /usr/lib/postgresql/16/bin/pg_config
cd pg_bolt && cargo pgrx install --release --pg-config /usr/lib/postgresql/16/bin/pg_config \
      --no-default-features --features "pg16 cuda"
```

### 4.3 Configure

```conf
shared_preload_libraries = 'pg_bolt'
pg_bolt.enabled = on
pg_bolt.enable_custom_scan = on
pg_bolt.min_offload_rows = 50000
pg_bolt.max_vram_mb = 20480        # keep well below the card size so eviction, not out-of-memory, applies
pg_bolt.use_bgworker = on
```

```sql
CREATE EXTENSION pg_bolt;
SELECT bolt.load_table('public.api_logs'::regclass);   -- load the table into GPU memory (argument form may vary by version; see \df bolt.*)
SELECT * FROM bolt.status();
```

### 4.4 Use it

Queries must go through the function; plain SQL gets no pg_bolt plan node (`bolt.explain_tier` reported "Hybrid" for everything we tried):

```sql
SELECT * FROM bolt.query($q$
  SELECT count(*) AS n, sum(bytes_out) AS b FROM api_logs WHERE status >= 500
$q$);
```

Rules that follow from the tests:

1. **Reload after every restart.** The GPU cache is empty after a restart; queries fail with "unknown table" until reloaded.
2. **Refresh to see writes**: `bolt.sync_table`. A refresh is a full re-read: about 6.7 s idle and 8 to 12 s under load for 2.5M rows, and it raised read p99 from 0.7 s to 6.8 s. Refreshing every 10 s did not keep up under 200 writes/s.
3. **Never use it where staleness matters**. In 16 of 16 runs the snapshot was behind PostgreSQL, and reads returned old data in 91 to 97% of samples, with no error or flag.
4. **Stay inside its SQL subset**: single-table aggregates only. Not supported: joins, multi-column GROUP BY, `round`, `FILTER`, `sqrt`/`power`, `::numeric`, `now()`, ordinal ORDER BY.
5. **Expect JSON rows**, so typed applications need a conversion layer.
6. **Do not size for concurrency**: throughput stays at 13 to 15 qps whatever the number of readers (one serial queue), and at 16 readers 12 to 13 clients hit a 30 s timeout. No crash was seen.

### 4.5 Known limitations and open issues (pg_bolt)

The flat 13 to 15 qps is by design: one persistent worker thread takes requests from the shared-memory ring and runs them one at a time. `pg_bolt.ipc_ring_slots` sets how many requests may wait, not how many run at once, so no setting we found raises throughput.

| Limitation | Detail |
|---|---|
| Transparent planner hook never engaged | only the explicit `bolt.query()` runs on the GPU |
| Stale reads without warning | until `bolt.sync_table` |
| Hard 256 MiB limit per table load | A compiled-in constant (`DEFAULT_MAX_CHUNKED_PAYLOAD_BYTES` = 256 MiB in v0.2.0), not a PostgreSQL setting: the code has an internal setter, but only `ipc_ring_slots`, `ipc_slot_bytes` and `max_vram_mb` are exposed. A 10M-row table (865 MB as Arrow) cannot be loaded, and raising `pg_bolt.ipc_ring_slots` did not help. The only way to raise it is to patch the constant and rebuild (not tested), and the project's roadmap has no entry for lifting it |
| Narrow SQL subset | list in 4.4 |
| Cache lost on every restart | reload required |
| Serial request queue | 13 to 15 qps flat, GPU about 9% busy |
| Upstream | no open issues in the project's tracker at the time of testing; none of the above is listed. A pull request about multi-column GROUP BY (now closed) dates from days before the test; we did not check whether v0.2.0 contains it or lifts the SQL-subset limit |

---

## 5. PGPU (GPU vector index build)

### 5.1 What it supports best

**Building VectorChord (`vchordrq`) indexes faster.** PGPU runs the k-means that finds the cluster centres on the GPU (NVIDIA cuVS) and then asks VectorChord to
build the index around those centres. Everything else, including every query, stays on the CPU.

| | 1M x 768 | 10M x 96 |
|---|---|---|
| Build, CPU k-means | 36.3 s | 151.2 s |
| Build, **GPU k-means (PGPU)** | **15.8 s** (13.9 s tuned) | **81.5 s** |
| Speed-up | 2.3x | 1.9x |
| Recall@10 at the same `probes` (80) | 0.956 → 0.930 | 0.976 → 0.970 |
| `probes` needed for recall@10 ≥ 0.95 | 80 → 160 | 80 → 80 |
| Query throughput at that recall | −29% | −9% |

Use it when indexes are rebuilt often (data refresh, parameter tuning, many indexes) and you can accept a higher `probes`. If you build once and query constantly,
the build time saved (20 to 70 s) is small compared to the lasting query cost; pgvector HNSW queries about 2x faster than VectorChord on the same data (744 vs 324 qps at recall 0.95 on 1M x 768) but is the slowest to build (82 s and 446 s).

### 5.2 Install (source build; read this first)

PGPU v2.0.0 **could not be built as published**:

* its build manifest depends on a pgrx **fork that requires credentials** (a private GitHub branch). We built against **upstream pgrx 0.16.1**; no vendor-specific features are used;
* its own build script targets PostgreSQL 18 on RHEL and leaves the cuVS install as a TODO. We used PostgreSQL 16 and cuVS from the RAPIDS conda channel;
* the **cosine path is broken**: `distance_operator => 'cos'` makes PGPU ask for an operator class named `vector_cos_ops`, which does not exist (the real name is `vector_cosine_ops`). We patched one line (`cos` → `cosine`).

Outline of the working image (Ubuntu 24.04, CUDA 13.1 devel):

```bash
# 1. PostgreSQL 16, pgvector and VectorChord
apt-get install -y postgresql-16 postgresql-server-dev-16 postgresql-16-pgvector      # pgvector 0.8.7 was used
dpkg -i postgresql-16-vchord_1.1.1-1_amd64.deb                                          # VectorChord 1.1.1 from its releases page

# 2. cuVS (libcuvs 25.12) from conda-forge / RAPIDS into /opt/cuvs
micromamba create -y -p /opt/cuvs -c rapidsai -c conda-forge libcuvs=25.12 cuda-version=13.1

# 3. Rust and pgrx 0.16.1
curl -sSf https://sh.rustup.rs | sh -s -- -y
cargo install cargo-pgrx --version 0.16.1 --locked
cargo pgrx init --pg16 /usr/lib/postgresql/16/bin/pg_config

# 4. PGPU v2.0.0: edit Cargo.toml so the pgrx git dependencies become "=0.16.1", drop the vendor-specific features,
#    delete Cargo.lock, replace 'cos' with 'cosine' in vectorchord-indexing/src/vectorchord_index.rs, then:
export CMAKE_PREFIX_PATH=/opt/cuvs CUDAARCHS=120 \
       BINDGEN_EXTRA_CLANG_ARGS="-I/usr/local/cuda/include" \
       RUSTFLAGS="-L native=/opt/cuvs/lib -L native=/usr/local/cuda/lib64" \
       LIBRARY_PATH=/opt/cuvs/lib:/usr/local/cuda/lib64
cargo pgrx install --release --pg-config /usr/lib/postgresql/16/bin/pg_config
```

`CUDAARCHS=120` is for an RTX 5090 (compute capability 12.0); set it for your card. The licence is **AGPL-3.0**; check it fits your distribution model.

### 5.3 Configure and use

```conf
shared_preload_libraries = 'vchord'          # VectorChord; PGPU itself is not preloaded
maintenance_work_mem = 8GB                   # index builds
max_parallel_maintenance_workers = 15
# container shared memory: 12 GB (pgvector HNSW needed 8.6 GB at 10M rows; the default 64 MB fails)
```

```sql
CREATE EXTENSION vector;
CREATE EXTENSION vchord CASCADE;
CREATE EXTENSION pgpu;

CREATE TABLE vecs (id bigint PRIMARY KEY, embedding vector(768) NOT NULL);
-- ... load data (binary COPY is fastest) ...

-- GPU k-means + VectorChord index in one call:
SELECT pgpu.create_vector_index_on_gpu(
    table_name          => 'public.vecs',
    column_name         => 'embedding',
    lists               => ARRAY[3906],        -- see "choosing lists" below
    distance_operator   => 'cos',              -- 'cosine' in the patched build; matches vector_cosine_ops
    spherical_centroids => true);              -- recommended for cosine

-- the index is always named <table>_pgpu_ext and sits on a column named "embedding" in v2.0.0; rename if you need another name
ALTER INDEX vecs_pgpu_ext RENAME TO idx_vecs;

-- query: probes is mandatory for vchordrq (no default)
SET vchordrq.probes = 80;
SELECT id FROM vecs ORDER BY embedding <=> '[...]'::vector LIMIT 10;
```

Cosine on the right operator class (`vector_cosine_ops`) is what the benchmark used; our distance column was `<=>`.

**Choosing `lists`.** `lists` x `sampling_factor` must not exceed the number of rows (default factor 256), so `lists ≤ rows / 256`. We used `4 x sqrt(rows)` capped at `rows/256`:
3,906 lists at 1M rows and 12,642 at 10M. On a small test set, lower `sampling_factor` (we used 50 for 20,000 rows).

**Choosing `probes`.** Recall at `probes`, GPU-built index (Cohere 1M x 768 / DEEP 10M x 96):

| probes | 10 | 20 | 40 | 80 | 160 | 320 |
|---|---|---|---|---|---|---|
| recall@10, 1M | 0.741 | 0.823 | 0.886 | 0.930 | 0.964 | 0.985 |
| recall@10, 10M | 0.779 | 0.874 | 0.936 | 0.970 | 0.987 | 0.994 |

Set `probes` from your recall target, not from a default. Measure recall against exact brute-force results on a few hundred held-out queries (`ORDER BY embedding <=> q` with the index disabled, `SET enable_indexscan = off`).

**Quality tuning (measured on 1M x 768).** PGPU clusters in batches of `batch_size` rows (default 100,000). When `lists x sampling_factor` is larger than that (3,906 x 256 = 1.0M samples at 1M rows; 3.2M at 10M) it clusters about 10 to 33 batches separately and merges their centres with a second weighted k-means (logs show `uses_batching: true`). Setting `batch_size` above the sample count gives one batch. It needs about 3.6 GB of GPU memory at 1M x 768, and it also made the build faster.

| Variant (1M x 768) | Build | recall@10 at probes 80 | Gap to CPU k-means (0.960) |
|---|---|---|---|
| CPU k-means (VectorChord) | 38.5 s | 0.960 | |
| PGPU defaults | 17.2 s | 0.928 | −3.2 points |
| + `batch_size => 1099936` | 13.7 s | 0.941 | −1.9 |
| + `kmeans_iterations => 25` (**recommended**) | 13.9 s | 0.943 | −1.7 |
| + `kmeans_nredo => 2` | 14.2 s | 0.943 | −1.7 (no further gain) |

```sql
SELECT pgpu.create_vector_index_on_gpu(
    table_name => 'public.vecs', column_name => 'embedding', lists => ARRAY[3906],
    distance_operator => 'cos', spherical_centroids => true,
    batch_size => 1100000,        -- above lists x sampling_factor: one batch, no second-stage merge
    kmeans_iterations => 25);
```

Effect on queries: at recall 0.90 the tuned index needs the same `probes` as the CPU index (40), so it served 4,503 queries/s against 3,918 at 16 clients; at recall 0.95 it still needs 160 probes against 80, so throughput stays about 28% lower (1,991 vs 2,763). The rest of the gap did not respond to more iterations or restarts (probably the k-means variant PGPU hard-codes; not checked). Repeat this on your own data: only 1M x 768 was tested, and the default gap was already small at 10M x 96.

**Two-level index** (`lists => ARRAY[64, 3906]`, search setting `'root,leaf'` such as `'16,160'`): PGPU builds it 2.9x faster (11.8 vs 34.6 s on the CPU) at 0.6 to 0.8 points lower recall, and at 1M rows it is **not faster to query** than the single-level index (214 qps at recall 0.968 against 305 qps at 0.960). It is meant for larger tables; not tried at 10M.

**More clients.** Throughput peaked at 16 client processes, the number of CPUs given to the database (4,503 qps at recall 0.90, 1,991 at 0.95) and fell at 32 and 64 clients. Plan for database CPUs, not for client count.

**Verify a GPU build** with a small run first (a 20,000-vector table should return recall@10 around 0.98 at `probes` 80), and check `nvidia-smi` during the k-means step. In our runs
the GPU was busy for only seconds (average 4 to 17% over the whole build, 0.65 to 0.95 GB of GPU memory), so a small or shared card is enough.

### 5.4 Known limitations and open issues (PGPU)

| ID | Limitation | Workaround |
|---|---|---|
| G-1 | Cannot be built as published (private pgrx fork, PG 18 / RHEL build script, cuVS install a TODO) | upstream pgrx 0.16.1, PG 16, cuVS from RAPIDS conda |
| G-2 | `distance_operator => 'cos'` asks for the non-existent `vector_cos_ops` | one-line patch, `cos` → `cosine` |
| G-3 | Refuses `lists x sampling_factor` greater than row count | cap lists at rows / 256, or lower `sampling_factor` |
| G-4 | Index name fixed (`<table>_pgpu_ext`) and column fixed (`embedding`) | rename after the build |
| G-5 | **The index is a little less accurate** than one built with VectorChord's CPU centres at the same `probes` (up to 7 points at 1M, 3 at 10M; the gap closes as `probes` rises). Partly caused by the default `batch_size`; tuned settings halve the gap (5.3, "Quality tuning"); the rest is unexplained | compare at equal recall; raise `probes` |
| - | Queries are not accelerated; index step parallelism (`build_threads`) unverified | |
| - | Upstream tracker at 2026-12-01: three open items, all pull requests (2 dependency bumps, 1 optimisation of the hierarchical index path, which we did not use); none of G-1 to G-5 listed | |
| - | Licence AGPL-3.0 | |

---

## 6. Operating checklist

Before you adopt any of them:

1. **Measure the GPU link and bandwidth**, and use the widest slot. Do not benchmark on a link narrower than x8.
2. **Pin versions** (extension commit, CUDA, PostgreSQL major, Arrow, pgrx) and re-run your checks when you move them. Upstream fixes for crashes we saw landed on the day we finished testing.
3. **Prove offload**: GPU plan node in `EXPLAIN`, and GPU utilisation in `nvidia-smi`, for each real query.
4. **Compare results with the CPU** for every new query shape and aggregate type; one extension returned wrong results, another stale ones, silently.
5. **Test at your real client count with writers running.** GPU paths are flat under concurrency while the CPU scales.
6. **Check table size against limits**: about 3M rows for pg_bolt v0.2.0; GPU memory (up to 19.3 GB seen) for PG-Strom; shared memory for index builds.
7. **Plan for a crash**: a PG-Strom GPU fault restarts the whole instance. Use a dedicated instance or replica for GPU analytics; keep PgBouncer or application retries ready.
8. **Keep the GPU instance away from production data stores** unless you accept that blast radius.

Monitoring commands:

```bash
nvidia-smi dmon -s um -d 1                      # utilisation and memory once a second
nvidia-smi --query-gpu=utilization.gpu,memory.used --format=csv -l 1
docker stats pg_gpu                              # container CPU and memory
grep -E "CUDA_ERROR|terminated by signal|recovery" postgresql.log
```

## 7. What this guide does not cover

* Other GPU models, datacenter cards, GPUDirect Storage, several GPUs at once.
* PostgreSQL 17 and 18, tables much larger than 50M rows, 768-dimension vectors at 10M rows, vector search under concurrent writes. The extensions document support for these versions (PG-Strom 15 or later, pg_bolt 15 to 18, PGPU builds for 14 to 18); we used 16 for package compatibility.
* PG-Strom GPU-Cache, Arrow/Parquet tables and multi-GPU. All are documented features, simply outside this test.
* Root causes are traced in the public source but not confirmed by re-runs; the probable ones are in 3.4, 4.5 and 5.3.

Commands marked with a version note (`\df bolt.*`, view names) were not all run verbatim; check the exact signatures on your build.
