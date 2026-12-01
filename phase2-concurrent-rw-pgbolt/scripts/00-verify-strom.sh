#!/usr/bin/env bash
# GATE 2.1 (PG-Strom arm): results equal CPU on a quiet table AFTER writes (PG-Strom reads the live heap,
# so there is no snapshot to go stale), and the plan really contains a GPU node.
# Non-blocking for Phase 2: if it fails, the PG-Strom arm is skipped and the failure is reported.
PHASE_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
source "$PHASE_DIR/../common/lib/lib.sh"; source "$PHASE_DIR/../common/lib/runlib.sh"; source "$PHASE_DIR/scripts/arms.sh"
mkdir -p "$RESULTS/gate2.1"; out="$RESULTS/gate2.1/verify.txt"; : > "$out"
note() { echo "$*" | tee -a "$out"; }
fails=0; bad() { note "FAIL: $*"; fails=$((fails+1)); }
export LIVE_ROWS=2000000   # PG-Strom only offloads tables of this size or larger (300k rows stays on the CPU plan)
for t in cpu strom; do bash "$PHASE_DIR/scripts/20-load.sh" "$t" >/dev/null || bad "load $t"; done
Q="SELECT service_id, count(*) AS n, sum(bytes_out) AS b, round(avg(latency_ms),2) AS a FROM api_logs_live GROUP BY service_id ORDER BY 1"
res() { echo "SET max_parallel_workers_per_gather = $PW; $Q;" | tpsql "$1" -d bench -q -At -f - | md5sum | cut -d' ' -f1; }
plan() { echo "SET max_parallel_workers_per_gather = $PW; EXPLAIN (COSTS OFF) $Q;" | tpsql strom -d bench -q -At -f -; }
DML() { tpsql "$1" -d bench -q \
    -c "INSERT INTO api_logs_live (ts, service_id, endpoint_id, method_id, status_code, latency_ms, bytes_out, user_id, region_id, path) SELECT now(), 1, 8, 0, 200, 5, 5, 1, 1, '/x' FROM generate_series(1,1000)" \
    -c "DELETE FROM api_logs_live WHERE id <= 1000" -c "UPDATE api_logs_live SET latency_ms = latency_ms + 3 WHERE id BETWEEN 2000 AND 3000"; }
# Each instance runs alone, so every step for an arm happens while that arm is up.
start_target cpu; c0=$(res cpu)
start_target strom; g0=$(res strom)
note "quiet-point equality: cpu=$c0 strom=$g0"; [[ $c0 == "$g0" ]] || bad "results differ on a quiet table"
p=$(plan); echo "$p" >> "$out"; grep -qE 'Gpu(Scan|PreAgg|Join)' <<< "$p" && note "plan has a GPU node" || bad "no GPU node in the plan (not offloaded)"
DML strom; g1=$(res strom)
start_target cpu; DML cpu; c1=$(res cpu)
note "after DML equality: cpu=$c1 strom=$g1"; [[ $c1 == "$g1" ]] || bad "result differs after DML (live heap should always match)"
start_target strom; note "GPU fault markers in strom log: $(arm_fault_count strom)"
(( fails == 0 )) && { note "GATE 2.1 PASS"; exit 0; } || { note "GATE 2.1 FAILED ($fails): PG-Strom arm will be skipped"; exit 1; }
