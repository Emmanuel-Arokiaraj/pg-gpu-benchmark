# Method

## Parity: no configuration advantage

CPU and GPU instances are two containers from one image.

| Same on both | Different |
|---|---|
| CPU quota, memory, shm, shared_buffers, work_mem, worker pools, jit, planner costs | `shared_preload_libraries` (extension on or off) |
| Data, indexes, statistics, client load, cache state at the start of each run | The GPU device |
| Session setting `max_parallel_workers_per_gather` (one common value, chosen by calibration) | |

The calibration (`40-calibrate.sh`) sweeps 0/2/4/8 workers on both instances. The common value is the
one best for the CPU (the conservative baseline). The GPU's own best value, if different, is reported
as a labelled extra row, never as the headline.

## Gates (must pass before comparison numbers count)

1. **Data identical** on both instances (content fingerprints).
2. **Offload proven:** each query expected on the GPU shows a GPU plan node AND non-zero GPU
   utilisation under the benchmark's own session settings; CPU and GPU return identical results.
3. **Stable under load:** a soak with zero CUDA errors, GPU-service crashes, crash recoveries and aborted clients.

The pilot run missed gate 2 (its "stable GPU" configuration silently ran two queries on the CPU).
That is why it is now a gate and every summary row carries a `GPU used` column.

## What is measured

Throughput (queries/s), p50/p95/p99 latency, failures and aborts, GPU utilisation and memory, host CPU use.
Speedup = baseline p50 latency / GPU p50 latency. Cold runs follow a container restart (cold shared_buffers,
warm OS cache). Each point is repeated; the median is reported.

## Reading the results

* `GPU used = no` means the GPU instance ran that query on the CPU. Compare it only as a control.
* A GPU win on one query does not generalise; look at the whole table.
* Hardware matters: a GPU in a narrow x4 slot and moved data 9x slower.
