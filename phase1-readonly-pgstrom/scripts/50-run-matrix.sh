#!/usr/bin/env bash
# The comparison matrix for one variant. usage: 50-run-matrix.sh <cpu|gpu|gpu_off|gpu_pwbest>
# env: SMALL_CONC="1 8 32" BIG_CONC="1 4 8 16 32" SMALL_REPS=3 BIG_REPS=2 SMALL_DUR=15 BIG_DUR=20
# Partial re-run: ONLY_QUERIES="a2_highcard a3_timebucket" ONLY_TABLES=api_logs SKIP_COLD=1 (see 56-rerun-diskfull.sh)
PHASE_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
source "$PHASE_DIR/../common/lib/lib.sh"; source "$PHASE_DIR/../common/lib/runlib.sh"
source "$PHASE_DIR/scripts/queries.sh"
variant=${1:?usage: $0 <cpu|gpu|gpu_off|gpu_pwbest>}
[[ -f $RESULTS/calibration/chosen.env && -z ${FORCE_PW:-} ]] && { set -a; source "$RESULTS/calibration/chosen.env"; set +a; }
[[ -n ${FORCE_PW:-} ]] && PW=$FORCE_PW
resolve_variant "$variant"; t=$V_TARGET
[[ -n ${ONLY_QUERIES:-} ]] && qlist_override=$ONLY_QUERIES
[[ -n ${ONLY_TABLES:-} ]] && TABLES_ALL=$ONLY_TABLES
SMALL_CONC=${SMALL_CONC:-1 8 32}; BIG_CONC=${BIG_CONC:-1 4 8 16 32}
SMALL_REPS=${SMALL_REPS:-3}; BIG_REPS=${BIG_REPS:-2}; SMALL_DUR=${SMALL_DUR:-15}; BIG_DUR=${BIG_DUR:-20}
case $variant in
    cpu|gpu)    qlist="$QUERIES_MAIN $QUERIES_PROBE" ;;
    gpu_pwbest) qlist="q2_range q3_errors_full a1_multistat a2_highcard a5_compute" ;;
    gpu_off)    qlist="q1_recent $QUERIES_PROBE" ;;       # control: only queries that stay on the CPU
esac
[[ -n ${qlist_override:-} ]] && qlist=$qlist_override
start_target "$t"; mkdir -p "$RESULTS/gates"
log "matrix: variant=$variant workers=$PW ($V_OPTS)"
for tbl in $TABLES_ALL; do
  if [[ $tbl == api_logs_2m ]]; then conc=$SMALL_CONC; reps=$SMALL_REPS; dur=$SMALL_DUR; else conc=$BIG_CONC; reps=$BIG_REPS; dur=$BIG_DUR; fi
  for q in $qlist; do
    c_list=$conc; r=$reps
    [[ $q == n1_percentile || $q == n2_distinct ]] && { c_list="1 8"; r=2; }
    unstable=0; if [[ $variant == gpu* && " $QUERIES_GPU_UNSTABLE " == *" $q "* ]]; then unstable=1; c_list=$GPU_UNSTABLE_CONC; fi
    export PGB_EXTRA=""; [[ $q == q1_recent ]] && export PGB_EXTRA="--sampling-rate=0.05"
    f=/workloads/read/$q.sql
    meta() { echo workload=read "table=$tbl" "query=$q" "variant=$variant"; }
    restart_target "$t"                                  # cold shared_buffers, fresh GPU service
    if [[ ${SKIP_COLD:-0} != 1 ]]; then
        log "$variant $tbl $q: cold run"
        run_pgbench "$t" "$variant.$tbl.$q.c1.cold" 1 "$dur" $(meta) kind=cold -- -D "tbl=$tbl" -f "$f"
    fi
    log "$variant $tbl $q: warm-up"
    run_pgbench "$t" "$variant.$tbl.$q.warmup" 8 10 $(meta) kind=warmup -- -D "tbl=$tbl" -f "$f"
    for c in $c_list; do for ((i = 1; i <= r; i++)); do
        log "$variant $tbl $q: clients=$c rep=$i"
        run_pgbench "$t" "$variant.$tbl.$q.c$c.r$i" "$c" "$dur" $(meta) kind=warm "rep=$i" -- -D "tbl=$tbl" -f "$f"
    done; done
    if (( unstable )); then   # one recorded crash probe at 4 clients (kind=crashprobe is excluded from the speed tables)
        restart_target "$t"; before=$(gpu_fault_count)
        log "$variant $tbl $q: crash probe at 4 clients (expected to fail, see findings/002)"
        run_pgbench "$t" "$variant.$tbl.$q.c4.crashprobe" 4 "$dur" $(meta) kind=crashprobe -- -D "tbl=$tbl" -f "$f"
        echo "$variant $tbl $q c=4 new_gpu_fault_markers=$(( $(gpu_fault_count) - before ))" >> "$RESULTS/gates/crashprobe.txt"
        restart_target "$t"
    fi
  done
done
unset PGB_EXTRA
if [[ $variant == gpu* ]]; then
    n=$(gpu_fault_count); log "GPU fault markers in container log: $n"
fi
log "matrix done for $variant"
