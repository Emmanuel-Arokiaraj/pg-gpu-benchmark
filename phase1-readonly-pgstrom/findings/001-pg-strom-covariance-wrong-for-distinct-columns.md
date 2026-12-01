# Finding 001: PG-Strom returns wrong covariance/correlation for two different columns

**Where:** GpuPreAgg, `corr()`, `covar_pop()`, `covar_samp()`, `regr_slope()` with two *different* columns.
**Versions tested:** PG-Strom master `0beff1d` (plus the host-build patch in docker/patches), PostgreSQL 16.15, RTX 5090 (driver version withheld). Other versions were not tested.
**Found:** Phase 1 offload gate (CPU and GPU results differ).

## Reproduce
```sql
-- table api_logs_2m from sql/30_small.sql; latency_ms and bytes_out are independent by construction
SELECT service_id,
       round(corr(latency_ms::float8, bytes_out::float8)::numeric, 4)      AS corr,
       round(covar_pop(latency_ms::float8, bytes_out::float8)::numeric, 1) AS covar_pop
FROM api_logs_2m WHERE service_id IN (0,1,2) GROUP BY service_id ORDER BY 1;
-- CPU (pg_strom not loaded):  corr -0.0040  covar_pop  -30435.1
-- GPU (plan shows GpuPreAgg): corr  0.5269  covar_pop 10183605.9
```
EXPLAIN on the GPU shows `GPU Projection: pgstrom.pcovar(latency_ms::double precision, bytes_out::double precision)`.

## What is and is not affected
* Wrong: `pcovar` over two different columns (corr, covar_*, regr_slope).
* Correct (matches CPU): `corr(x, x)`, `corr(x, 2*x)` (both 1.0), `stddev_samp`, `var_pop`, count, sum, avg, min, max.
* The wrong covariance (about 1.02e7) is close to mean(latency) x mean(bytes) (about 312 x 32768), which suggests the means are not subtracted. That is an inference from the numbers, not a code-level diagnosis.

## Impact and handling
A query that silently returns different numbers is worse than a slow one. The benchmark keeps `corr` out of the speed
matrix (`a1_multistat`) and keeps `c1_covariance` as a correctness probe in the offload gate. Disabling GPU aggregation
for such queries (`SET pg_strom.enable_gpupreagg = off`) avoids it. No upstream issue was found for this (searched 2026-11-30).
