#!/usr/bin/env bash
# Shared pgbench runner and variant handling. Source after lib.sh.
# The client runs in its own container (own CPU quota) so its load does not eat the
# database container's CPU budget.

# run_pgbench <target> <label> <clients> <seconds> <meta k=v ...> -- <pgbench args...>
# Optional env: PGB_EXTRA (extra pgbench flags), PGOPTIONS_EXTRA (session settings).
run_pgbench() {
    local t=$1 label=$2 c=$3 dur=$4; shift 4
    local meta=(); while [[ $1 != -- ]]; do meta+=("$1"); shift; done; shift
    local d="$RESULTS/runs/$t"; mkdir -p "$d"
    local j=$(( c < 4 ? c : 4 )) p1 p2 rc
    printf '%s\n' "target=$t" "label=$label" "clients=$c" "duration=$dur" "${meta[@]}" > "$d/$label.meta"

    nvidia-smi -i "$GPU_INDEX" --query-gpu=utilization.gpu,memory.used --format=csv,noheader,nounits -l 1 \
        > "$d/$label.gpu.csv" 2>/dev/null & p1=$!
    vmstat 1 > "$d/$label.vmstat.txt" 2>/dev/null & p2=$!

    local had_errexit=0; [[ $- == *e* ]] && had_errexit=1   # restore the caller's errexit state afterwards
    set +e
    # shellcheck disable=SC2086
    "${DK[@]}" run --rm --network host --cpus "$CLIENT_CPUS" --user "$(id -u):$(id -g)" \
        -e PGPASSWORD="$POSTGRES_PASSWORD" \
        -e PGOPTIONS="-c statement_timeout=${STMT_TIMEOUT_MS:-180000} ${PGOPTIONS_EXTRA:-}" \
        -v "$PHASE_DIR/workloads:/workloads:ro" -v "$d:/out" --entrypoint pgbench "$IMAGE" \
        -h 127.0.0.1 -p "$(port_of "$t")" -U postgres -n -r --failures-detail \
        -c "$c" -j "$j" -T "$dur" -l --log-prefix "/out/$label.log" ${PGB_EXTRA:-} "$@" bench \
        > "$d/$label.txt" 2>&1
    rc=$?
    (( had_errexit )) && set -e
    kill "$p1" "$p2" 2>/dev/null; wait "$p1" "$p2" 2>/dev/null || true
    echo "rc=$rc" >> "$d/$label.meta"
    return 0
}

# Variants. Every variant uses the SAME session settings (parallel workers = $PW);
# the only differences are which instance runs it and whether the extension is active.
#   cpu         CPU instance
#   gpu         GPU instance, PG-Strom active
#   gpu_off     GPU instance, pg_strom.enabled=off (control: cost of loading the extension)
#   gpu_pwbest  GPU instance, GPU's own best parallel-worker value (disclosed extra row only)
resolve_variant() {
    case $1 in
        cpu)        V_TARGET=cpu; V_OPTS="-c max_parallel_workers_per_gather=$PW" ;;
        gpu)        V_TARGET=gpu; V_OPTS="-c max_parallel_workers_per_gather=$PW" ;;
        gpu_off)    V_TARGET=gpu; V_OPTS="-c max_parallel_workers_per_gather=$PW -c pg_strom.enabled=off" ;;
        gpu_pwbest) V_TARGET=gpu; V_OPTS="-c max_parallel_workers_per_gather=${GPU_BEST_PW:?run calibration first}" ;;
        *) die "variant must be one of: cpu gpu gpu_off gpu_pwbest" ;;
    esac
    export PGOPTIONS_EXTRA="$V_OPTS"
}

# Session settings as SQL, for psql-based checks that must match the benchmark runs.
session_sql() { echo "SET max_parallel_workers_per_gather = $PW;"; }
