#!/usr/bin/env bash
# usage: 20-load.sh <cpu|gpu|strom>   Create database, deterministic data.
# gpu = pg_bolt arm (also loads the tables into VRAM); strom = PG-Strom arm (live heap, nothing to load).
PHASE_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
source "$PHASE_DIR/../common/lib/lib.sh"; source "$PHASE_DIR/../common/lib/runlib.sh"; source "$PHASE_DIR/scripts/arms.sh"
t=${1:?usage: $0 <cpu|gpu|strom>}
start_target "$t"; mkdir -p "$RESULTS/load"
dbq() { tpsql "$t" -d bench "$@"; }
tpsql "$t" -d postgres -c "DROP DATABASE IF EXISTS bench" -c "CREATE DATABASE bench"
ext=$(arm_create_extension "$t"); [[ -n $ext ]] && dbq -c "$ext"
dbq -q -f - < "$PHASE_DIR/sql/10_schema.sql"
dbq -q -v live_rows="$LIVE_ROWS" -f - < "$PHASE_DIR/sql/20_load_live.sql"
if [[ $t == gpu ]]; then
    s=$(date +%s.%N)
    bolt_load || die "bolt.load_table failed (see the server log: pg_bolt could not load the table)"
    bolt_loaded || die "pg_bolt snapshot cache is empty after loading"
    awk -v s="$s" -v e="$(date +%s.%N)" 'BEGIN{printf "bolt load_table seconds=%.2f\n", e-s}' | tee "$RESULTS/load/bolt-load.txt"
    dbq -At -c "SELECT bolt.status()" | tee -a "$RESULTS/load/bolt-load.txt"
fi
dbq -c "CHECKPOINT"
dbq -At -c "SELECT 'rows', count(*), 'fingerprint', md5(concat_ws('|', count(*), sum(id), sum(latency_ms), sum(bytes_out))) FROM api_logs_live" | tee "$RESULTS/load/$t-fingerprint.txt"
