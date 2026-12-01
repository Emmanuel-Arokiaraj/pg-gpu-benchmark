# Phase 1: read-only analytics, PG-Strom vs CPU PostgreSQL

Question: for read-only analytic SQL on API request logs, does PG-Strom beat the same PostgreSQL on the CPU, and when?

## Data
`api_logs` (50M rows, about 11 GB with indexes) and `api_logs_2m` (2M rows). Deterministic generator, so every
machine builds identical rows (`sql/`).

## Queries (`workloads/read/`)
| ID | What | Expected on GPU |
|---|---|---|
| q1_recent | recent logs of one service (index lookup) | no (control) |
| q2_range | 7-day range scan, arithmetic filters, scalar aggregates | yes |
| q3_errors_full | full-table GROUP BY service, filtered counts | yes |
| q4_join_group | join to endpoints, group | yes |
| a1_multistat | count, sum, avg, min, max, stddev, variance, corr per (service, region) | yes |
| a2_highcard | GROUP BY user_id (about 2M groups), top 100 | yes |
| a3_timebucket | extract(hour) x service with FILTER counts | yes |
| a4_join3 | three-table join with several aggregates | yes |
| a5_compute | sqrt/power/mod/CASE per row, summed per group | yes |
| a6_topn | top 20 endpoints by bytes | yes |
| n1_percentile, n2_distinct | percentile_cont, count(DISTINCT): no GPU implementation | no (negative probes) |

## Scripts (`scripts/`, run in this order)
| Script | Purpose |
|---|---|
| 00-preflight.sh | read-only checks: Docker, GPU passthrough, PCIe width, ports, disk |
| 10-up.sh build / cpu / gpu | build the image, start one instance |
| 20-load.sh cpu / gpu | create database and deterministic data |
| 30-gates.sh [data/offload/soak/all] | the three gates |
| 40-calibrate.sh | parallel-worker calibration, writes results/calibration/chosen.env |
| 50-run-matrix.sh cpu/gpu/gpu_off/gpu_pwbest | the comparison matrix for one variant |
| 55-run-phase1.sh | everything above, end to end (stops at a failed gate) |
| 60-analyze.sh | results/summary.csv and summary.md |
| 99-down.sh [--purge --yes] | stop; optionally delete volumes and the image |

## Variants
`cpu`, `gpu` (same settings), `gpu_off` (GPU instance with the extension disabled per session: control for the
cost of loading it), `gpu_pwbest` (only if the GPU's best worker count differs from the common one).

## Output
`results/` (gitignored): `environment.txt`, `gates/`, `calibration/`, `runs/`, `summary.csv`, `summary.md`.
Write the conclusions in `REPORT.md` here.
