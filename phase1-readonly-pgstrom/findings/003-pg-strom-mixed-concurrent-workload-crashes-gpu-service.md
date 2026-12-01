# Finding 003: a mixed concurrent GPU workload crashes the GPU service

**Stack:** PG-Strom master `0beff1d` (+ host-build patch), CUDA 13.2.1 toolchain and runtime (driver version withheld), RTX 5090, PostgreSQL 16.15.

## Test
`scripts/30-gates.sh mixed`: all GPU-offloaded queries except `q2_range` (q3, q4, a1 to a6) in one pgbench mix, ramping 8, 16, 32, 64
clients on the 2M table, then 8 clients on the 50M table (`SOAK_MIN=30`, so 6 minutes per step).

## Result
Every step aborted within seconds. The first error in each step:
```
c=8   ERROR: gpu_service.c:3951 failed on cuStreamSynchronize: CUDA_ERROR_ASSERT
c=16  ERROR: gpu_service.c:3951 failed on cuStreamSynchronize: CUDA_ERROR_ASSERT
c=32  ERROR: gpu_service.c:5280 failed on cuLaunchKernel(grid_sz=2, block_sz=512): CUDA_ERROR_...
c=64  ERROR: gpu_service.c:3951 failed on cuStreamSynchronize: CUDA_ERROR_ASSERT
big   ERROR: gpu_service.c:3943 failed on cuLaunchKernel: CUDA_ERROR_ASSERT
```
The server log shows device-side assertions in `cuda_gpupreagg.cu:77` (`cmeta->attlen == sizeof(int64_t)`) and `cuda_gpujoin.cu:1070`,
after which PostgreSQL restarts every backend. 24 new fault markers in one run.

## What it is not
Each of those queries run **alone** is clean: 8 clients (all of them except `q2_range`) and 32 clients (all eight) with 0 fault markers.
So the failure needs several different GPU queries from different sessions in flight together. This is a more realistic production shape
than one query type at a time, and it makes the unmodified extension unsafe to run as a shared analytics engine on this stack.

## Handling in this benchmark
The speed matrix runs one query type per cell, which is stable (finding 002 excepted). The mixed result is reported separately.
Not investigated: whether it also happens on a datacenter GPU or an older architecture; whether a different PG-Strom commit avoids it.
