#!/usr/bin/env bash
# GATE 2.0: does pg_bolt build, answer the Phase 2 reader queries correctly, and is a refresh enough to make it current again?
# Blocking: every reader query runs through bolt.query() and equals PostgreSQL; after writes + bolt.sync_table it equals PostgreSQL.
# Recorded as findings (not blocking): whether results are stale after writes without a sync, and whether the transparent
# planner hook produces a pg_bolt plan node. Uses a small table (LIVE_ROWS=300000).
PHASE_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
source "$PHASE_DIR/../common/lib/lib.sh"; source "$PHASE_DIR/../common/lib/runlib.sh"; source "$PHASE_DIR/scripts/arms.sh"; source "$PHASE_DIR/scripts/queries.sh"
mkdir -p "$RESULTS/gate2.0/tmp"; out="$RESULTS/gate2.0/verify.txt"; : > "$out"; tmp="$RESULTS/gate2.0/tmp"
note() { echo "$*" | tee -a "$out"; }
fails=0; bad() { note "FAIL: $*"; fails=$((fails+1)); }
export LIVE_ROWS=300000
commit=$("${DK[@]}" run --rm --entrypoint cat "$IMAGE" /usr/local/share/pg-bolt-commit 2>&1 || true); note "pg_bolt commit: $commit"
note "rustc: $("${DK[@]}" run --rm --entrypoint cat "$IMAGE" /usr/local/share/rustc-version 2>&1 || true)"
bash "$PHASE_DIR/scripts/gen-bolt-readers.sh"
for t in cpu gpu; do bash "$PHASE_DIR/scripts/20-load.sh" "$t" >/dev/null; done

DML() { tpsql "$1" -d bench -q \
    -c "INSERT INTO api_logs_live (ts, service_id, endpoint_id, method_id, status_code, latency_ms, bytes_out, user_id, region_id, path) SELECT now(), 1, 8, 0, 200, 5, 5, 1, 1, '/x' FROM generate_series(1,1000)" \
    -c "DELETE FROM api_logs_live WHERE id <= 1000" -c "UPDATE api_logs_live SET latency_ms = latency_ms + 3 WHERE id BETWEEN 2000 AND 3000"; }
body() { grep -v '^--' "$1" | tr '\n' ' ' | sed 's/;[[:space:]]*$//'; }
# One reader's result as JSON, from PostgreSQL and from pg_bolt (bolt.query)
pg_json()   { echo "SELECT coalesce(jsonb_agg(to_jsonb(t)), '[]') FROM ($(body "$PHASE_DIR/workloads/readers/$1.sql")) t" | tpsql "$2" -d bench -q -At -f -; }
bolt_json() { echo "SELECT coalesce(jsonb_agg(x), '[]') FROM bolt.query(\$q\$$(body "$PHASE_DIR/workloads/readers/$1.sql")\$q\$) x" | tpsql gpu -d bench -q -At -f - 2>&1; }
compare_all() {   # <label>: compare each reader, pg_bolt vs the PostgreSQL result stored in $tmp/pg.<reader>.json
    local ok=1 q r
    for q in $READERS; do
        bolt_json "$q" > "$tmp/bolt.$q.json"
        r=$(python3 -I "$PHASE_DIR/scripts/cmp_json.py" "$tmp/pg.$q.json" "$tmp/bolt.$q.json" 2>&1 | tail -1); note "  $1 $q: $r"
        [[ $r == identical ]] || ok=0
    done
    (( ok == 1 ))
}

# --- 1. quiet table ---
start_target cpu; for q in $READERS; do pg_json "$q" cpu > "$tmp/pg.$q.json"; done
start_target gpu; bolt_load
note "--- quiet table: every reader through bolt.query() vs PostgreSQL ---"
compare_all quiet || bad "a reader query is not answered correctly by pg_bolt"

# --- 2. GPU activity (informational: the table is tiny, the full run records utilisation per run) ---
nvidia-smi -i "$GPU_INDEX" --query-gpu=utilization.gpu --format=csv,noheader,nounits -l 1 > "$tmp/util.csv" 2>/dev/null & up=$!
for i in $(seq 40); do for q in $READERS; do bolt_json "$q" >/dev/null; done; done
kill "$up" 2>/dev/null; note "gpu utilisation max during probe (300k rows): $(sort -n "$tmp/util.csv" | tail -1)%"

# --- 3. transparent planner hook (informational) ---
note "--- transparent planner hook ---"
sql3=$(body "$PHASE_DIR/workloads/readers/q3_errors_full.sql")
plan=$(echo "SET max_parallel_workers_per_gather = $PW; EXPLAIN (COSTS OFF) $sql3" | tpsql gpu -d bench -q -At -f -)
tier=$(echo "SELECT bolt.explain_tier(\$q\$$sql3\$q\$)" | tpsql gpu -d bench -q -At -f - 2>&1 | head -1)
if grep -qi 'bolt' <<< "$plan"; then note "planner hook: plain SQL gets a pg_bolt plan node (tier $tier)"
else note "FINDING: the planner hook does not engage: plain SQL gets no pg_bolt plan node (bolt.explain_tier says: $tier). Phase 2 calls bolt.query() instead"; fi

# --- 4. writes, then no sync: is the snapshot current? ---
note "--- writes without bolt.sync_table ---"
DML gpu
pgn=$(tpsql gpu -d bench -q -At -c "SELECT count(*)||','||sum(bytes_out)||','||sum(latency_ms) FROM api_logs_live")
bon=$(tpsql gpu -d bench -q -At -c "SELECT (x->>'n')||','||(x->>'b')||','||(x->>'l') FROM bolt.query(\$q\$SELECT count(*) AS n, sum(bytes_out) AS b, sum(latency_ms) AS l FROM api_logs_live\$q\$) x")
if [[ $pgn == "$bon" ]]; then note "snapshot is current after writes without a sync (count,sum,sum: postgres=$pgn pg_bolt=$bon)"
else note "FINDING: bolt.query() returns a STALE snapshot after writes until bolt.sync_table runs (count,sum(bytes),sum(latency): postgres=$pgn pg_bolt=$bon)"; fi

# --- 5. refresh ---
s=$(date +%s.%N); tpsql gpu -d bench -q -At -c "SELECT * FROM bolt.sync_table('public.api_logs_live','api_logs_live')" | tee -a "$out"
note "sync_table seconds: $(awk -v s="$s" -v e="$(date +%s.%N)" 'BEGIN{printf "%.2f", e-s}')"
# Compare with PostgreSQL's own answer from the same instance (plain SQL path), right after the refresh
for q in $READERS; do pg_json "$q" gpu > "$tmp/pg.$q.json"; done
note "--- after bolt.sync_table: readers vs PostgreSQL on the same instance ---"
compare_all after_sync || bad "after the writes and bolt.sync_table a reader still differs from PostgreSQL"
echo "SELECT bolt.status()" | tpsql gpu -d bench -q -At -f - | cut -c1-300 | tee -a "$out"
(( fails == 0 )) && { note "GATE 2.0 PASS"; exit 0; } || { note "GATE 2.0 FAILED ($fails)"; exit 1; }
