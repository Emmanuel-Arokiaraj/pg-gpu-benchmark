#!/usr/bin/env bash
# Parallel-worker calibration. Both instances run the SAME worker counts (0 2 4 8); the common
# value is the one that is best for the CPU (the conservative baseline). The GPU's own best
# value is recorded and, if different, run later as a disclosed extra variant (gpu_pwbest).
# Writes results/calibration/chosen.env (PW=..., GPU_BEST_PW=...).
PHASE_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
source "$PHASE_DIR/../common/lib/lib.sh"; source "$PHASE_DIR/../common/lib/runlib.sh"
source "$PHASE_DIR/scripts/queries.sh"
cal="$RESULTS/calibration"; mkdir -p "$cal"
CAL_QUERIES="q3_errors_full a1_multistat a4_join3"; CAL_CLIENTS="1 16"; CAL_WORKERS="0 2 4 8"
for v in cpu gpu; do
    resolve_variant "$v"; t=$V_TARGET; start_target "$t"; restart_target "$t"
    for w in $CAL_WORKERS; do
        for q in $CAL_QUERIES; do for c in $CAL_CLIENTS; do
            export PGOPTIONS_EXTRA="-c max_parallel_workers_per_gather=$w"
            log "calibrate $v workers=$w $q clients=$c"
            run_pgbench "$t" "calib.$v.pw$w.$q.c$c" "$c" 15 workload=calib table=api_logs "query=$q" kind=calib "variant=$v" "pw=$w" -- -D tbl=api_logs -f "/workloads/read/$q.sql"
        done; done
    done
done
python3 -I - "$RESULTS" <<'PY'
import glob, math, os, re, sys
res = sys.argv[1]; rows = {}
for m in glob.glob(f"{res}/runs/*/calib.*.meta"):
    meta = dict(l.rstrip().split("=", 1) for l in open(m) if "=" in l)
    txt = open(m[:-5] + ".txt").read()
    n = re.search(r"number of transactions actually processed: (\d+)", txt)
    ab = re.search(r"(?i)aborted", txt)
    tps = int(n.group(1)) / float(meta["duration"]) if (n and not ab) else 0.0
    rows[(meta["variant"], int(meta["pw"]), meta["query"], int(meta["clients"]))] = tps
with open(f"{res}/calibration/calibration.csv", "w") as f:
    f.write("variant,workers,query,clients,qps\n")
    for (v, w, q, c), t in sorted(rows.items()):
        f.write(f"{v},{w},{q},{c},{t:.3f}\n")
def gmean(v, w):
    xs = [t for (vv, ww, q, c), t in rows.items() if vv == v and ww == w]
    return 0.0 if (not xs or min(xs) <= 0) else math.exp(sum(math.log(x) for x in xs) / len(xs))
best = {v: max(sorted({w for (vv, w, _, _) in rows if vv == v}), key=lambda w: gmean(v, w)) for v in ("cpu", "gpu")}
for v in ("cpu", "gpu"):
    print(v, {w: round(gmean(v, w), 3) for w in sorted({w for (vv, w, _, _) in rows if vv == v})}, "-> best", best[v])
open(f"{res}/calibration/chosen.env", "w").write(f"PW={best['cpu']}\nGPU_BEST_PW={best['gpu']}\n")
PY
cat "$cal/chosen.env"
