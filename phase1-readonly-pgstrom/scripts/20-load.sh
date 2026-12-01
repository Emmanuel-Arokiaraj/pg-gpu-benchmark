#!/usr/bin/env bash
# usage: 20-load.sh <cpu|gpu>   Recreate database 'bench' with the deterministic dataset.
PHASE_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
source "$PHASE_DIR/../common/lib/lib.sh"; source "$PHASE_DIR/../common/lib/runlib.sh"
source "$PHASE_DIR/scripts/queries.sh"
t=${1:?usage: $0 <cpu|gpu>}
start_target "$t"; mkdir -p "$RESULTS/load"
dbq() { tpsql "$t" -d bench "$@"; }
log "$t: recreating database 'bench' ($ROWS big rows, $SMALL_ROWS small rows)"
tpsql "$t" -d postgres -c "DROP DATABASE IF EXISTS bench" -c "CREATE DATABASE bench"
[[ $t == gpu ]] && dbq -c "CREATE EXTENSION pg_strom"
s=$(date +%s)
dbq -q -f - < "$PHASE_DIR/sql/10_schema.sql"
log "$t: generating $ROWS rows (single transaction; several minutes)"
dbq -q -v rows="$ROWS" -f - < "$PHASE_DIR/sql/20_load_big.sql"
dbq -q -v small_rows="$SMALL_ROWS" -f - < "$PHASE_DIR/sql/30_small.sql"
dbq -c "CHECKPOINT"; e=$(date +%s)
{
  echo "# $t load: $((e - s)) s"
  dbq -At -c "SELECT 'rows api_logs', count(*) FROM api_logs UNION ALL SELECT 'rows api_logs_2m', count(*) FROM api_logs_2m"
  dbq -c "SELECT relname, pg_size_pretty(pg_total_relation_size(oid)) AS total, pg_size_pretty(pg_relation_size(oid)) AS heap FROM pg_class WHERE relname IN ('api_logs','api_logs_2m') ORDER BY 1"
  dbq -c "SELECT pg_size_pretty(pg_database_size('bench')) AS database_size"
} | tee "$RESULTS/load/$t-load.txt"
