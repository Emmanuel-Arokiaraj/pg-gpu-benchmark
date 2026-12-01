# Phase 2 arms. Source after lib.sh and runlib.sh.
#   cpu    plain PostgreSQL 16
#   gpu    PostgreSQL 16 + pg_bolt (GPU snapshot cache)          result label: bolt
#   strom  PostgreSQL 16 + PG-Strom (reads the live heap)         result label: strom, uses the Phase 1 image
# Kept here (not in common/lib) so the shared helpers that Phase 1 uses are untouched.
STROM_PORT=${STROM_PORT:-55434}
STROM_IMAGE_TAG=${STROM_IMAGE_TAG:-pg16-strom-0beff1d-cuda13.2}
ARMS=${ARMS:-"cpu gpu strom"}
export STROM_PORT STROM_IMAGE_TAG

port_of() { case $1 in cpu) echo "$CPU_PORT";; gpu) echo "$GPU_PORT";; strom) echo "$STROM_PORT";; *) die "target must be cpu|gpu|strom";; esac; }
arm_label() { case $1 in gpu) echo bolt;; *) echo "$1";; esac; }

# One instance at a time: stop the others first.
start_target() {
    local t=$1 o
    for o in cpu gpu strom; do [[ $o == "$t" ]] || stop_target "$o"; done
    compose --profile "$t" up -d "pgb-$t" >/dev/null 2>&1
    wait_ready "$t"
}

# Same session settings on every arm (PW parallel workers); only the extension differs.
resolve_variant() {
    case $1 in
        cpu|bolt|strom) ;;
        *) die "variant must be cpu|bolt|strom" ;;
    esac
    case $1 in bolt) V_TARGET=gpu;; *) V_TARGET=$1;; esac
    V_OPTS="-c max_parallel_workers_per_gather=$PW"
    export PGOPTIONS_EXTRA="$V_OPTS"
}

# Server-side GPU failure markers for one arm (default gpu).
arm_fault_count() {
    "${DK[@]}" logs "$(cname_of "${1:-gpu}")" 2>&1 | grep -cE 'terminated by signal|CUDA_ERROR|not properly shut down|ERROR:  gpu_service|panicked' || true
}

# The extension-specific CREATE EXTENSION for a freshly created database.
arm_create_extension() {
    case $1 in gpu) echo "CREATE EXTENSION pg_bolt";; strom) echo "CREATE EXTENSION pg_strom";; esac
}

# pg_bolt keeps its snapshot in VRAM of the server process: it is EMPTY after every restart of the instance
# (bolt.status() shows cached_tables=0), so reload after any start_target gpu that restarted it.
bolt_load() {
    tpsql gpu -d bench -q -At \
        -c "SELECT count(*) FROM bolt.load_table('public.api_logs_live', 'api_logs_live')" \
        -c "SELECT count(*) FROM bolt.load_table('public.endpoints', 'endpoints')" \
        -c "SELECT count(*) FROM bolt.load_table('public.services', 'services')" >/dev/null
}

# True when all three tables are in the snapshot cache.
bolt_loaded() { [[ $(tpsql gpu -d bench -q -At -c "SELECT bolt.status()->>'cached_tables'" 2>/dev/null) -ge 3 ]]; }
