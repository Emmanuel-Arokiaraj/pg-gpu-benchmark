#!/usr/bin/env bash
# Shared helpers for every phase. Source this file; do not execute it.
# The calling script sets PHASE_DIR (its phase folder) first:
#   PHASE_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
#   source "$PHASE_DIR/../common/lib/lib.sh"
: "${PHASE_DIR:?PHASE_DIR must be set before sourcing lib.sh}"
COMMON_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
REPO_ROOT=$(cd "$COMMON_DIR/.." && pwd)
cd "$PHASE_DIR"

# .env supplies defaults only; variables already set by the caller win.
if [[ -f .env ]]; then
    while IFS='=' read -r k v; do
        [[ $k =~ ^[A-Z_][A-Z0-9_]*$ ]] || continue
        [[ -v $k ]] || export "$k=$v"
    done < <(grep -v '^[[:space:]]*#' .env)
fi
: "${GPU_INDEX:=0}" "${CPU_PORT:=55432}" "${GPU_PORT:=55433}" "${POSTGRES_PASSWORD:?set POSTGRES_PASSWORD in .env}"
: "${IMAGE_TAG:=dev}" "${ROWS:=50000000}" "${SMALL_ROWS:=2000000}"
: "${PG_CPUS:=16}" "${PG_MEM:=28g}" "${CLIENT_CPUS:=6}" "${DISK_BUDGET_GB:=40}"
: "${PW:=4}"        # max_parallel_workers_per_gather, applied identically to every variant
export GPU_INDEX CPU_PORT GPU_PORT POSTGRES_PASSWORD IMAGE_TAG PG_CPUS PG_MEM PGSTROM_REF CUDA_IMAGE
IMAGE="pg-gpu-bench:${IMAGE_TAG}"
RESULTS="$PHASE_DIR/results"

# Docker access: $DOCKER overrides; else plain docker if permitted, else sudo.
if [[ -z ${DOCKER:-} ]]; then
    if docker info >/dev/null 2>&1; then DOCKER=docker; else DOCKER="sudo docker"; fi
fi
read -ra DK <<< "$DOCKER"

log() { printf '[%s] %s\n' "$(date +%H:%M:%S)" "$*"; }
die() { printf 'ERROR: %s\n' "$*" >&2; exit 1; }

port_of()  { case $1 in cpu) echo "$CPU_PORT";; gpu) echo "$GPU_PORT";; *) die "target must be cpu|gpu";; esac; }
cname_of() { echo "pgb-$1"; }

# psql against a target, inside its container. usage: tpsql <cpu|gpu> [psql args...] (stdin forwarded)
tpsql() {
    local t=$1; shift
    "${DK[@]}" exec -i -e PGPASSWORD="$POSTGRES_PASSWORD" "$(cname_of "$t")" \
        psql -X -h 127.0.0.1 -U postgres -v ON_ERROR_STOP=1 "$@"
}

wait_ready() {
    local t=$1 i
    for ((i = 0; i < 180; i++)); do
        "${DK[@]}" exec "$(cname_of "$t")" pg_isready -q -U postgres 2>/dev/null && return 0
        sleep 2
    done
    die "$t did not become ready"
}

compose() { "${DK[@]}" compose "$@"; }

# A long grace period lets PostgreSQL finish its shutdown checkpoint (8 GB of buffers);
# a 10 s default SIGKILLs it and forces crash recovery on the next start.
STOP_GRACE=120
stop_target()    { "${DK[@]}" stop -t "$STOP_GRACE" "$(cname_of "$1")" >/dev/null 2>&1 || true; }
restart_target() { "${DK[@]}" restart -t "$STOP_GRACE" "$(cname_of "$1")" >/dev/null; wait_ready "$1"; }

# Start one target; the other is stopped first (instances never run at the same time).
start_target() {
    local t=$1 other; [[ $t == cpu ]] && other=gpu || other=cpu
    stop_target "$other"
    compose --profile "$t" up -d "pgb-$t" >/dev/null 2>&1
    wait_ready "$t"
}

# Count server-side GPU failure markers in a container log (used by stability gates).
gpu_fault_count() {
    "${DK[@]}" logs "$(cname_of gpu)" 2>&1 | grep -cE 'terminated by signal|CUDA_ERROR|not properly shut down|ERROR:  gpu_service' || true
}
