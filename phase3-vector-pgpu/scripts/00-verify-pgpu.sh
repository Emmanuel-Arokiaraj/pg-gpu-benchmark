#!/usr/bin/env bash
# GATE 3.0: does PGPU build, run on the GPU, and produce a correct, usable VectorChord index? Phase 3 stops here if not.
# Loads the first 20,000 Cohere vectors, builds the index with PGPU, and compares its results with exact search (no index).
PHASE_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
source "$PHASE_DIR/../common/lib/lib.sh"; source "$PHASE_DIR/../common/lib/runlib.sh"
mkdir -p "$RESULTS/gate3.0"; out="$RESULTS/gate3.0/verify.txt"; : > "$out"
note() { echo "$*" | tee -a "$out"; }; fails=0; bad() { note "FAIL: $*"; fails=$((fails+1)); }
ds=${GATE_DATASET:-cohere1m}
start_target gpu
for f in pgvector-commit pgpu-commit vchord-info cuvs-info rustc-version; do note "$f: $("${DK[@]}" exec pgb-gpu cat /usr/local/share/$f 2>&1 | tr '\n' ' ')"; done
note "GPU visible in the container: $("${DK[@]}" exec pgb-gpu nvidia-smi --query-gpu=name,driver_version --format=csv,noheader 2>&1 | head -1)"
ROWS_LIMIT=20000 PGPASSWORD="$POSTGRES_PASSWORD" "$PHASE_DIR/.venv/bin/python" "$PHASE_DIR/scripts/loadvec.py" "$ds" "$GPU_PORT" 2>&1 | tail -2 | tee -a "$out"
v() { tpsql gpu -d bench -q "$@"; }
v -c "CREATE EXTENSION IF NOT EXISTS pgpu" 2>&1 | tee -a "$out" || bad "pgpu extension missing"
nvidia-smi -i "$GPU_INDEX" --query-gpu=utilization.gpu,memory.used --format=csv,noheader,nounits -l 1 > "$RESULTS/gate3.0/gpu.csv" 2>/dev/null & up=$!
s=$(date +%s.%N)
v -c "SELECT pgpu.create_vector_index_on_gpu(table_name => 'public.vecs', column_name => 'embedding', lists => ARRAY[200], sampling_factor => 50, distance_operator => 'cos', spherical_centroids => true)" 2>&1 | tee -a "$out" || bad "create_vector_index_on_gpu failed"
note "pgpu index build seconds (20k vectors): $(awk -v s=$s -v e=$(date +%s.%N) 'BEGIN{printf "%.2f", e-s}')"
kill "$up" 2>/dev/null
note "GPU during the build: max utilisation $(cut -d, -f1 "$RESULTS/gate3.0/gpu.csv" | sort -n | tail -1)%, max memory $(cut -d, -f2 "$RESULTS/gate3.0/gpu.csv" | sort -n | tail -1) MiB"
note "tables after the build: $(v -At -c "SELECT string_agg(tablename, ',') FROM pg_tables WHERE schemaname='public'")"
idx=$(v -At -c "SELECT indexdef FROM pg_indexes WHERE tablename='vecs' AND indexname <> 'vecs_pkey'" | head -1); note "index: ${idx:0:200}"
[[ -n $idx ]] || bad "no index was created"
rec=$(tpsql gpu -d bench -q -At -f - <<'SQL' 2>&1 | tail -1
SET max_parallel_workers_per_gather = 0; SET vchordrq.probes = 50;
CREATE TEMP TABLE ex AS SELECT q.id AS qid, n.ids FROM (SELECT id, embedding FROM vecs WHERE id % 200 = 0) q
  CROSS JOIN LATERAL (SELECT array_agg(id) AS ids FROM (SELECT id FROM vecs ORDER BY embedding <=> q.embedding LIMIT 10) s) n;
SET enable_indexscan = off; SET enable_bitmapscan = off;
TRUNCATE ex; INSERT INTO ex SELECT q.id, n.ids FROM (SELECT id, embedding FROM vecs WHERE id % 200 = 0) q
  CROSS JOIN LATERAL (SELECT array_agg(id) AS ids FROM (SELECT id FROM vecs ORDER BY embedding <=> q.embedding LIMIT 10) s) n;
RESET enable_indexscan; RESET enable_bitmapscan;
SET vchordrq.probes = 50;
SELECT round(avg(cardinality(ARRAY(SELECT unnest(ex.ids) INTERSECT SELECT unnest(ap.ids)))::numeric / 10.0), 4)
FROM ex JOIN LATERAL (SELECT array_agg(id) AS ids FROM (SELECT id FROM vecs ORDER BY embedding <=> (SELECT embedding FROM vecs WHERE id = ex.qid) LIMIT 10) s) ap ON true;
SQL
)
note "recall@10 of the PGPU-built index vs exact search (100 queries, probes=50): $rec"
awk -v r="$rec" 'BEGIN{exit !(r+0 >= 0.5)}' || bad "recall far too low: the index is not usable"
(( fails == 0 )) && { note "GATE 3.0 PASS"; exit 0; } || { note "GATE 3.0 FAILED ($fails)"; exit 1; }
