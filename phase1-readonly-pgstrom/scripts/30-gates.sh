#!/usr/bin/env bash
# Gates that must pass before any comparison number counts.
# usage: 30-gates.sh [data|offload|soak|mixed|all]      (env: SOAK_MIN=30)
#   data     G1  identical data on both instances (content fingerprints)
#   offload  G2  GPU really runs the expected queries under the benchmark's own session settings,
#                and CPU and GPU return identical results
#   soak     G3  each query alone at high concurrency: zero CUDA errors, GPU-service crashes, aborted clients
#   mixed    G3b mixed concurrent workload soak (non-blocking: a failure is recorded as a finding)
PHASE_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
source "$PHASE_DIR/../common/lib/lib.sh"; source "$PHASE_DIR/../common/lib/runlib.sh"
source "$PHASE_DIR/scripts/queries.sh"
mode=${1:-all}; out="$RESULTS/gates"; mkdir -p "$out/plans"
failures=0
fail() { log "GATE FAIL: $*"; failures=$((failures + 1)); }

gate_data() {
    log "G1 data fingerprints"
    for t in cpu gpu; do bash "$PHASE_DIR/scripts/21-checksum.sh" "$t" > "$out/checksum-$t.txt"; done
    if diff -q "$out/checksum-cpu.txt" "$out/checksum-gpu.txt" >/dev/null; then log "G1 PASS ($(cat "$out/checksum-cpu.txt" | tr '\n' ' '))"
    else fail "G1 fingerprints differ"; diff "$out/checksum-cpu.txt" "$out/checksum-gpu.txt"; fi
}

# one query on one target: writes plan file, prints "<gpu_node yes|no> <md5>"
probe_query() {
    local t=$1 tbl=$2 q=$3 f="$PHASE_DIR/workloads/read/$3.sql" body plan md5
    body=$(grep -v '^\\set\|^--' "$f")
    plan=$( { session_sql; echo "SET statement_timeout='300s'; EXPLAIN (ANALYZE, COSTS OFF)"; echo "$body"; }         | tpsql "$t" -d bench -q -At -v svc=7 -v off=864000 -v tbl="$tbl" -f - 2>&1 ) || true
    printf '%s\n' "$plan" > "$out/plans/$t.$tbl.$q.txt"
    md5=$( { session_sql; echo "SET statement_timeout='300s';"; echo "$body"; }         | tpsql "$t" -d bench -q -At -v svc=7 -v off=864000 -v tbl="$tbl" -f - 2>&1 | md5sum | cut -d' ' -f1 )
    if grep -Eq 'Gpu(Scan|PreAgg|Join|Sort)' <<< "$plan"; then echo "yes $md5"; else echo "no $md5"; fi
}

gate_offload() {
    log "G2 offload proof and result equality (parallel workers = $PW on both)"
    echo "table,query,expected_gpu,cpu_plan_has_gpu_node,gpu_plan_has_gpu_node,gpu_util_max,md5_cpu,md5_gpu,results_match" > "$out/offload.csv"
    declare -A cn cm gn gm
    for t in cpu gpu; do
        start_target "$t"
        for tbl in $TABLES_ALL; do for q in $QUERIES_MAIN $QUERIES_PROBE $QUERIES_FINDINGS; do
            read -r node md5 < <(probe_query "$t" "$tbl" "$q")
            if [[ $t == cpu ]]; then cn[$tbl.$q]=$node; cm[$tbl.$q]=$md5; else gn[$tbl.$q]=$node; gm[$tbl.$q]=$md5; fi
        done; done
    done
    # GPU utilisation under the benchmark's own settings (pgbench, 2 clients, 6 s each)
    start_target gpu; resolve_variant gpu
    for tbl in $TABLES_ALL; do for q in $QUERIES_MAIN $QUERIES_PROBE $QUERIES_FINDINGS; do
        run_pgbench gpu "gate.$tbl.$q" 2 6 workload=gate "table=$tbl" "query=$q" kind=gate variant=gate -- -D "tbl=$tbl" -f "/workloads/read/$q.sql"
        u=$(awk -F, '{if ($1 > m) m = $1} END {print m + 0}' "$RESULTS/runs/gpu/gate.$tbl.$q.gpu.csv")
        k=$tbl.$q; match=no; [[ ${cm[$k]} == "${gm[$k]}" ]] && match=yes
        echo "$tbl,$q,${EXPECT_GPU[$q]},${cn[$k]},${gn[$k]},$u,${cm[$k]},${gm[$k]},$match" >> "$out/offload.csv"
        if [[ $match != yes ]]; then
            if [[ " $QUERIES_FINDINGS " == *" $q "* ]]; then log "  FINDING: $k returns different results on GPU (recorded, not blocking)"; echo "$k" >> "$out/findings.txt"
            else fail "G2 result mismatch CPU vs GPU: $k"; fi
        fi
        [[ ${cn[$k]} == no ]] || fail "G2 CPU instance shows a GPU node: $k"
        if [[ ${EXPECT_GPU[$q]} == yes ]]; then
            if [[ ${gn[$k]} == no || ${u%.*} -le 1 ]]; then
                if [[ $tbl == api_logs ]]; then fail "G2 expected GPU offload but none on big table: $q (node=${gn[$k]} util=$u)"
                else log "  warning: $q not offloaded on small table (node=${gn[$k]} util=$u)"; fi
            fi
        elif [[ ${gn[$k]} == yes ]]; then log "  note: $q unexpectedly offloaded ($tbl)"; fi
    done; done
    column -s, -t "$out/offload.csv" | cut -c1-150
    (( failures == 0 )) && log "G2 PASS"
}

gate_mixed() {
    local minutes=${SOAK_MIN:-30} seg c before after bad files=""
    seg=$(( minutes * 60 / 5 ))
    log "G3 stability soak: $minutes min total, ramp 8/16/32/64 clients on small table + big table at 8"
    start_target gpu; resolve_variant gpu
    before=$(gpu_fault_count)
    for q in $QUERIES_MAIN; do [[ ${EXPECT_GPU[$q]} == yes && " $QUERIES_GPU_UNSTABLE " != *" $q "* ]] && files+=" -f /workloads/read/$q.sql"; done
    for c in 8 16 32 64; do
        log "  soak c=$c (${seg}s)"
        run_pgbench gpu "soak.c$c" "$c" "$seg" workload=soak table=api_logs_2m query=mix kind=soak variant=soak -- -D tbl=api_logs_2m $files
    done
    log "  soak big table c=8 (${seg}s)"
    run_pgbench gpu "soak.big" 8 "$seg" workload=soak table=api_logs query=mix kind=soak variant=soak -- -D tbl=api_logs \
        -f /workloads/read/q3_errors_full.sql -f /workloads/read/a1_multistat.sql -f /workloads/read/a2_highcard.sql -f /workloads/read/a5_compute.sql
    after=$(gpu_fault_count)
    bad=$(grep -lE 'aborted' "$RESULTS"/runs/gpu/soak.*.txt 2>/dev/null | wc -l)
    echo "gpu fault markers before=$before after=$after; runs with aborted clients=$bad" | tee "$out/soak.txt"
    if [[ $after == $before && $bad == 0 ]]; then log "G3b mixed-workload soak PASS"
    else log "FINDING: mixed concurrent GPU workload crashes the GPU service (recorded, not blocking; see findings/003)"; echo "mixed-soak: faults $before->$after, runs with aborted clients=$bad" >> "$out/findings.txt"; fi
}

# G3 (blocking): every GPU-expected query ALONE at high concurrency, which is exactly what the matrix runs.
gate_soak() {
    local q c before after bad=0
    log "G3 per-query stability soak (each query alone; small table at 32 clients, big table at 8 clients; 20 s each)"
    start_target gpu; resolve_variant gpu; before=$(gpu_fault_count)
    for q in $QUERIES_MAIN $QUERIES_PROBE; do
        [[ " $QUERIES_GPU_UNSTABLE " == *" $q "* ]] && continue
        restart_target gpu
        run_pgbench gpu "g3.small.$q" 32 20 workload=g3 table=api_logs_2m "query=$q" kind=soak variant=g3 -- -D tbl=api_logs_2m -f "/workloads/read/$q.sql"
        run_pgbench gpu "g3.big.$q" 8 20 workload=g3 table=api_logs "query=$q" kind=soak variant=g3 -- -D tbl=api_logs -f "/workloads/read/$q.sql"
    done
    after=$(gpu_fault_count)
    bad=$(grep -lE 'aborted' "$RESULTS"/runs/gpu/g3.*.txt 2>/dev/null | wc -l)
    echo "per-query soak: gpu fault markers before=$before after=$after; runs with aborted clients=$bad" | tee "$out/soak.txt"
    [[ $after == $before && $bad == 0 ]] && log "G3 PASS" || fail "G3 per-query soak: faults or aborted clients (see $out/soak.txt)"
}

case $mode in
    data) gate_data ;; offload) gate_offload ;; soak) gate_soak ;; mixed) gate_mixed ;;
    all) gate_data; (( failures == 0 )) && gate_offload; (( failures == 0 )) && gate_soak; gate_mixed ;;
    *) die "usage: $0 [data|offload|soak|mixed|all]" ;;
esac
(( failures == 0 )) && { log "ALL REQUESTED GATES PASSED"; exit 0; } || { log "$failures GATE FAILURE(S)"; exit 1; }
