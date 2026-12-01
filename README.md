# pg-gpu-benchmark

A reproducible experiment: does a GPU make PostgreSQL faster, when, and at what risk? Every
comparison runs the same PostgreSQL on the CPU and with a GPU extension, on the same machine,
with the same resources, data and load.

## Phases

| Phase | Folder | Question | Status |
|---|---|---|---|
| 1 | [phase1-readonly-pgstrom](phase1-readonly-pgstrom/) | Read-only analytics: PG-Strom vs plain CPU PostgreSQL | Implemented, run on demand |
| 2 | [phase2-concurrent-rw-pgbolt](phase2-concurrent-rw-pgbolt/) | Concurrent reads with inserts/updates/deletes: pg_bolt vs CPU | Scaffold only. **Manual trigger** |
| 3 | [phase3-vector-pgpu](phase3-vector-pgpu/) | Vector index build: PGPU (GPU) vs CPU pgvector | Scaffold only. **Manual trigger** |

Phases 2 and 3 never start by themselves: no script chains into them, and each refuses to run
without an explicit `--start` argument.

## Layout

```
README.md  LICENSE
docs/        PLAN.md (the plan), METHOD.md (parity rules, gates, how to read results)
common/      shared by all phases: lib/ (docker + pgbench helpers), tools/ (preflight, bandwidth, analyzer), docker/ (shared config)
phase1-readonly-pgstrom/   compose.yml, docker/, sql/, workloads/, scripts/, results/ (gitignored)
phase2-concurrent-rw-pgbolt/
phase3-vector-pgpu/
```

## Quick start (Phase 1)

```
cd phase1-readonly-pgstrom
cp .env.example .env                  # GPU_INDEX=0 here; use a full-width PCIe slot
scripts/00-preflight.sh               # read-only checks
scripts/10-up.sh build                # build the image (about 10 minutes)
scripts/20-load.sh gpu; scripts/20-load.sh cpu
scripts/55-run-phase1.sh              # gates, calibration, matrix, analysis (several hours)
```

Results land in `phase1-readonly-pgstrom/results/` (raw runs, plans, `summary.md`). Write-up goes in
that folder's `REPORT.md`.

## Safety

* Containers bind to 127.0.0.1 only, on dedicated ports, and never touch other databases.
* `scripts/99-down.sh` stops containers. Volumes and the image are deleted only with `--purge --yes`.
* The sudo/Docker access method is not stored in the repo: set `DOCKER="sudo docker"` (or use the docker group).

## License

MIT for the project's own code. Third-party extensions and tools retain their own licenses
(PG-Strom: PostgreSQL license; pg_bolt: Apache-2.0; PGPU: AGPL-3.0).
