# Finding 002: GPU service crashes (and restarts the whole database) on filter+aggregate scans at 4+ concurrent clients

**Stack:** PG-Strom master `0beff1d` (+ host-build patch), PostgreSQL 16.15, RTX 5090 (sm_120) (driver version withheld).
Reproduced with **both** CUDA 12.9.2 and CUDA 13.2.1 toolchains (13.2 matches the driver, so this is not a toolchain mismatch).

## Symptom
GPU kernel assertions in the server log, then the GPU service dies and PostgreSQL restarts every backend:
```
cuda_gpupreagg.cu:77: __writeOutOneTuplePreAgg(...): Assertion `cmeta->attlen == sizeof(int64_t)' failed.
cuda_gpujoin.cu:1070: kern_gpujoin_main(...)  (assertion)
ERROR: gpu_service.c:3951 failed on cuStreamSynchronize: CUDA_ERROR_ASSERT
WARNING: terminating connection because of crash of another server process
```
All connected clients are dropped; recovery takes seconds.

## What triggers it (measured, 12 s runs of one query, PW=4 unless noted)
| Query shape | 2 clients | 4 clients | 8 clients |
|---|---|---|---|
| `q2_range` (7-day window, filters, scalar aggregates) | ok | **crash** | **crash** |
| `findings/repro/x1_scalar_nofilter.sql` (window + `latency_ms > 200`, scalar aggregates) | | | **crash** |
| `findings/repro/x2_grouped.sql` (same with `GROUP BY service_id`) | | | **crash** |
| `findings/repro/x3_scalar_count.sql` (no time window, `latency_ms > 200 AND bytes_out % 7 = 3`) | | | **crash** |
| q3, q4, a1, a2, a3, a4, a5, a6 | | | clean |

* Not caused by Postgres parallel workers: still crashes with `max_parallel_workers_per_gather = 0` and index scans disabled (forcing a GPU scan).
* Not caused by the CUDA toolchain (12.9.2 and 13.2.1 both fail).
* Single-client and 2-client runs are fine.
* The earlier `CUDA_ERROR_MISALIGNED_ADDRESS` failure from the pilot is fixed by commit `0beff1d`; this is a different failure.

## Second affected query
`n2_distinct` (`count(DISTINCT user_id)` per region; PG-Strom offloads part of the plan) killed the backend on the **50M-row table at 8 clients** during the
per-query soak (`results/runs/gpu/g3.big.n2_distinct.txt`), while it was clean on the 2M table at 32 clients. It is handled like `q2_range`.

## Handling in this benchmark
The GPU variants run `q2_range` and `n2_distinct` only at 1 and 2 clients and record one crash probe at 4 clients (`results/gates/crashprobe.txt`).
The stability soak (gate 3) covers the queries that are clean. No upstream issue was checked for this specific assertion beyond #1059 (the earlier misaligned-address bug).
