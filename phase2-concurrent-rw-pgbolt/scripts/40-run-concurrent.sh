#!/usr/bin/env bash
# Concurrent readers + writers. usage: 40-run-concurrent.sh <cpu|gpu|strom>
#   cpu    plain PostgreSQL                                        result label: cpu
#   strom  PostgreSQL + PG-Strom, reads the live heap              result label: strom
#   gpu    PostgreSQL + pg_bolt, readers call bolt.query()         result label: bolt        (snapshot never refreshed)
#          with BOLT_SYNC_EVERY=10: a refresher calls bolt.sync_table every 10 s   label: bolt_sync
# Levels: readers/writers = 1/1, 4/2, 8/4, 16/8. The writer process is rate-limited (aggregate), so every arm gets the same write load.
# On the pg_bolt arms a 1 Hz sampler records staleness (rows in PostgreSQL minus rows the snapshot returns).
# After every run an integrity check proves the writes landed (see check_integrity below).
# env: LEVELS="1:1 4:2 8:4 16:8" DURATION=60 REPS=2 BOLT_SYNC_EVERY=0
#      WRITE_RATE=200  total writer transactions per second across all writer clients (pgbench -R is aggregate)
PHASE_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
source "$PHASE_DIR/../common/lib/lib.sh"; source "$PHASE_DIR/../common/lib/runlib.sh"; source "$PHASE_DIR/scripts/arms.sh"
t=${1:?usage: $0 <cpu|gpu|strom>}; source "$PHASE_DIR/scripts/queries.sh"
LEVELS=${LEVELS:-1:1 4:2 8:4 16:8}; DURATION=${DURATION:-60}; WRITE_RATE=${WRITE_RATE:-200}; REPS=${REPS:-2}; BOLT_SYNC_EVERY=${BOLT_SYNC_EVERY:-0}
variant=$(arm_label "$t"); [[ $t == gpu && $BOLT_SYNC_EVERY -gt 0 ]] && variant=bolt_sync
resolve_variant "${variant%_sync}"
rdir=readers; [[ $t == gpu ]] && { bash "$PHASE_DIR/scripts/gen-bolt-readers.sh"; rdir=readers_bolt; }
start_target "$t"; out="$RESULTS/concurrent/$variant"; mkdir -p "$out"
reset_data() { bash "$PHASE_DIR/scripts/20-load.sh" "$t" >/dev/null || { log "FATAL: data load failed for $t; stopping this arm"; exit 1; }; }
sql() { tpsql "$t" -d bench -q -At "$@"; }
BOLTQ() { echo "SELECT (x->>'n')::bigint, (x->>'b')::bigint, (x->>'l')::bigint FROM bolt.query(\$q\$SELECT count(*) AS n, sum(bytes_out) AS b, sum(latency_ms) AS l FROM api_logs_live\$q\$) AS x"; }
PGQ="SELECT count(*), sum(bytes_out), sum(latency_ms) FROM api_logs_live"

# Counters of the table since the database was created (fresh per rep because reset_data recreates it).
counters() { sql -c "SELECT pg_stat_force_next_flush()" >/dev/null 2>&1
    sql -c "SELECT n_tup_ins, n_tup_upd, n_tup_del FROM pg_stat_user_tables WHERE relname='api_logs_live'" | tr '|' ' '; }

# Proof that writes were applied correctly (same checks on every arm):
#  1. no duplicate ids   2. original rows (id < 1e9) == LIVE_ROWS - rows deleted
#  3. rows inserted by the writers (id >= 1e9) == inserts counted by PostgreSQL   4. inserts, updates and deletes all happened
# The counts come from the table, the expectations from pg_stat_user_tables, so a lost or doubled write shows up.
# A crash-recovery resets those counters and therefore shows up as a FAIL, which is intended.
check_integrity() {   # <tag> <ins0> <upd0> <del0>
    local tag=$1 ins0=$2 upd0=$3 del0=$4 f="$out/integrity.$1.txt" ins upd del orig new dup verdict=PASS why=""
    read -r ins upd del < <(counters); ins=$((ins - ins0)); upd=$((upd - upd0)); del=$((del - del0))
    read -r orig new dup < <(sql -c "SELECT count(*) FILTER (WHERE id < 1000000000), count(*) FILTER (WHERE id >= 1000000000), count(*) - count(DISTINCT id) FROM api_logs_live" | tr '|' ' ')
    (( dup == 0 )) || { verdict=FAIL; why+=" duplicate_ids=$dup"; }
    (( orig == LIVE_ROWS - del )) || { verdict=FAIL; why+=" original_rows=$orig expected=$((LIVE_ROWS - del))"; }
    (( new == ins )) || { verdict=FAIL; why+=" inserted_rows=$new expected=$ins"; }
    (( ins > 0 && upd > 0 && del > 0 )) || { verdict=FAIL; why+=" writers_did_not_all_run(ins=$ins upd=$upd del=$del)"; }
    echo "$tag $verdict inserted=$ins updated=$upd deleted=$del rows_orig=$orig rows_new=$new dup_ids=$dup$why" | tee "$f" | tee -a "$out/integrity.all.txt"
}

# GPU arms, right after the writers stop. pg_bolt: how far behind is the snapshot, and what does a refresh cost?
# PG-Strom: result with the extension off vs on (a live-heap engine must always agree).
check_agreement() {   # <tag>
    local tag=$1 f="$out/agreement.$1.txt" pg bo off on
    case $t in
      gpu)
        pg=$(sql -c "$PGQ" | tr '|' ' '); bo=$(sql -c "$(BOLTQ | sed 's/^/ /')" 2>&1 | tr '|' ' ')
        { echo "$tag postgres=[$pg] pg_bolt_snapshot=[$bo] $([[ $pg == "$bo" ]] && echo MATCH || echo SNAPSHOT_BEHIND)"
          s=$(date +%s.%N); sql -c "SELECT * FROM bolt.sync_table('public.api_logs_live','api_logs_live')" >/dev/null 2>&1 || echo "$tag sync_table failed"
          e=$(date +%s.%N); bo=$(sql -c "$(BOLTQ)" 2>&1 | tr '|' ' ')
          echo "$tag after_sync seconds=$(awk -v s="$s" -v e="$e" 'BEGIN{printf "%.2f", e-s}') pg_bolt_snapshot=[$bo] $([[ $pg == "$bo" ]] && echo MATCH || echo STILL_DIFFERENT)"; } | tee "$f" | tee -a "$out/agreement.all.txt" ;;
      strom)
        # statement_timeout: a wedged GPU service otherwise hangs this check forever (it did in the first run)
        off=$(echo "SET statement_timeout = '60s'; SET pg_strom.enabled = off; $PGQ;" | timeout 90 tpsql strom -d bench -q -At -f - 2>&1 | tail -1); on=$(echo "SET statement_timeout = '60s'; SET pg_strom.enabled = on; $PGQ;" | timeout 90 tpsql strom -d bench -q -At -f - 2>&1 | tail -1)
        echo "$tag extension_off=[$off] extension_on=[$on] $([[ $on == "$off" ]] && echo MATCH || echo MISMATCH_or_GPU_service_hung)" | tee "$f" | tee -a "$out/agreement.all.txt" ;;
    esac
}

for lv in $LEVELS; do
  R=${lv%%:*}; W=${lv##*:}
  for ((i = 1; i <= REPS; i++)); do
    tag="r$R.w$W.rep$i"
    log "$t($variant) readers=$R writers=$W rep=$i (fresh data)"; restart_target "$t"; reset_data; start_target "$t"   # restart: a crashed or wedged GPU service from the previous run must not leak into this one
    read -r ins0 upd0 del0 < <(counters)
    f0=$(arm_fault_count "$t")
    sp=""; yp=""
    if [[ $t == gpu ]]; then
        : > "$out/staleness.$tag.csv"; : > "$out/sync.$tag.csv"
        ( while true; do   # epoch, rows in PostgreSQL, rows the snapshot returns
            echo "SELECT (SELECT count(*) FROM api_logs_live), (SELECT (x->>'n')::bigint FROM bolt.query(\$q\$SELECT count(*) AS n FROM api_logs_live\$q\$) AS x);" \
              | tpsql gpu -d bench -q -At -f - 2>/dev/null | tr '|' ',' | sed "s/^/$(date +%s),/" >> "$out/staleness.$tag.csv"; sleep 1; done ) &
        sp=$!
        if (( BOLT_SYNC_EVERY > 0 )); then
            ( while sleep "$BOLT_SYNC_EVERY"; do s=$(date +%s.%N)
                sql -c "SELECT * FROM bolt.sync_table('public.api_logs_live','api_logs_live')" >/dev/null 2>&1; e=$(date +%s.%N)
                echo "$(date +%s),$(awk -v s="$s" -v e="$e" 'BEGIN{printf "%.3f", e-s}')" >> "$out/sync.$tag.csv"; done ) &
            yp=$!
        fi
    fi
    # writers: three scripts, rate-limited; readers: the four analytic queries
    PGB_EXTRA="-R $WRITE_RATE -D live_rows=$LIVE_ROWS" run_pgbench "$t" "$variant.live.writers.$tag" "$W" "$DURATION" workload=concurrent "table=$LIVE_TABLE" query=writers "variant=$variant" kind=warm "rep=$i" -- \
        -f /workloads/writers/ins.sql@5 -f /workloads/writers/upd.sql@3 -f /workloads/writers/del.sql@1 &
    wp=$!
    files=""; for q in $READERS; do files+=" -f /workloads/$rdir/$q.sql"; done
    PGB_EXTRA="" run_pgbench "$t" "$variant.live.readers.$tag" "$R" "$DURATION" workload=concurrent "table=$LIVE_TABLE" query=readers_mix "variant=$variant" kind=warm "rep=$i" -- $files
    wait "$wp" 2>/dev/null || true
    for p in $sp $yp; do kill "$p" 2>/dev/null; wait "$p" 2>/dev/null || true; done
    wait_ready "$t"    # a GPU service crash restarts the server; wait before checking
    check_integrity "$tag" "$ins0" "$upd0" "$del0"
    check_agreement "$tag"
    [[ $t != cpu ]] && echo "$tag new_gpu_fault_markers=$(( $(arm_fault_count "$t") - f0 ))" | tee -a "$out/faults.all.txt"
  done
done
[[ $t != cpu ]] && log "GPU fault markers in $t log: $(arm_fault_count "$t")"
fail=$(grep -c ' FAIL ' "$out/integrity.all.txt" 2>/dev/null || true)
log "$variant integrity: $fail failing run(s) (details in $out/integrity.all.txt)"
