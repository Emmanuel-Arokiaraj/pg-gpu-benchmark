#!/usr/bin/env bash
# PHASE 3 ADD-ON (manual): can PGPU's recall gap be closed by its own settings, does a two-level index help, and how does
# throughput scale with more clients? Runs on one dataset (default cohere1m). Results go to results/tuning/<dataset>/.
# usage: 35-tuning.sh --start <load|recall|scale|twolevel> [dataset]
#   load      load both instances and check identical data (Gate G1)
#   recall    build CPU VectorChord (C) and four GPU variants (D0 default, D1 single batch, D2 +25 iterations, D3 +2 restarts), sweep recall
#   scale     arms C, D0 and the variant in $BEST_ARGS, full sweep plus 1..64 client processes
#   twolevel  two-level index (lists = [64, rows/256]) on the CPU (C2) and with PGPU ($BEST_ARGS) (D2L)
# $BEST_ARGS is the extra argument text for pgpu, e.g. "batch_size => 1100000, kmeans_iterations => 25".
PHASE_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
source "$PHASE_DIR/../common/lib/lib.sh"; source "$PHASE_DIR/../common/lib/runlib.sh"
[[ "${1:-}" == "--start" ]] || { echo "manual only: $0 --start <load|recall|scale|twolevel> [dataset]"; exit 2; }
step=${2:?}; ds=${3:-cohere1m}
PY="$PHASE_DIR/.venv/bin/python"; export PGPASSWORD="$POSTGRES_PASSWORD"
out="$RESULTS/tuning/$ds"; mkdir -p "$out/query"; exec > >(tee -a "$out/tuning.log") 2>&1
read -r rows dim < <("$PY" -c "import json;m=json.load(open('$PHASE_DIR/data/$ds/meta.json'));print(m['rows'],m['dim'])")
lists=$(awk -v n="$rows" 'BEGIN{l=int(4*sqrt(n)); m=int(n/256); printf "%d", (l<m?l:m)}')
samples=$((lists * 256)); SINGLE=$((samples + 100000))          # a batch size above the sample count = one batch
csv="$out/builds.csv"; [[ -s $csv ]] || echo "label,rep,build_seconds,index_bytes,gpu_util_max,gpu_util_mean,gpu_mem_peak_mib,lists,pgpu_args" > "$csv"

build() {   # build <label> <cpu|gpu> <reps> <sql>   (D variants pass the pgpu call; C variants pass CREATE INDEX)
    local label=$1 t=$2 reps=$3 sql=$4 cname port; cname=$(cname_of "$t"); port=$(port_of "$t")
    start_target "$t"
    for rep in $(seq "$reps"); do
        tpsql "$t" -d bench -q -c "DROP INDEX IF EXISTS idx_vecs" -c "DROP INDEX IF EXISTS vecs_pgpu_ext" -c "DROP TABLE IF EXISTS public.vecs_centroids" -c "CHECKPOINT" >/dev/null 2>&1 || true
        restart_target "$t"; tpsql "$t" -d bench -At -q -c "SELECT count(*) FROM vecs" >/dev/null; sleep 5
        local base; base=$(nvidia-smi -i "$GPU_INDEX" --query-gpu=memory.used --format=csv,noheader,nounits | head -1)
        nvidia-smi -i "$GPU_INDEX" --query-gpu=utilization.gpu,memory.used --format=csv,noheader,nounits -l 1 > "$out/$label.$rep.gpu.csv" 2>/dev/null & local p1=$!
        local s e; s=$(date +%s.%N)
        tpsql "$t" -d bench -q -c "$sql" || { kill $p1 2>/dev/null; die "build $label failed"; }
        e=$(date +%s.%N); kill $p1 2>/dev/null; wait $p1 2>/dev/null
        [[ $t == gpu ]] && tpsql "$t" -d bench -q -c "ALTER INDEX IF EXISTS vecs_pgpu_ext RENAME TO idx_vecs" >/dev/null
        local secs bytes um ua mp
        secs=$(awk -v s="$s" -v e="$e" 'BEGIN{printf "%.1f", e-s}')
        bytes=$(tpsql "$t" -d bench -At -q -c "SELECT pg_relation_size('idx_vecs')")
        read -r um ua mp < <(awk -F, -v b="$base" '{u=$1+0; m=$2+0; if(u>x)x=u; s+=u; c++; if(m-b>p)p=m-b} END{printf "%d %.0f %d", x,(c?s/c:0),p}' "$out/$label.$rep.gpu.csv")
        echo "$label,$rep,$secs,$bytes,$um,$ua,$mp,${LISTS_TXT:-$lists},\"${ARGS_TXT:-}\"" | tee -a "$csv"
    done
}
evaluate() {  # evaluate <label> <armletter> <cpu|gpu> [extra evaluate.py args]
    local label=$1 arm=$2 t=$3; shift 3
    "$PY" "$PHASE_DIR/scripts/evaluate.py" "$ds" "$arm" "$(port_of "$t")" "$out/query" --mode full --label "$label" "$@" | tee "$out/query/arm-$label.log"
}
cpu_c() { echo "CREATE INDEX idx_vecs ON vecs USING vchordrq (embedding vector_cosine_ops) WITH (options = \$\$
[build.internal]
lists = [$1]
spherical_centroids = true
build_threads = 16
\$\$)"; }
gpu_d() { echo "SELECT pgpu.create_vector_index_on_gpu(table_name => 'public.vecs', column_name => 'embedding', lists => ARRAY[$1], distance_operator => 'cos', spherical_centroids => true${2:+, $2})"; }

case $step in
load)
    for t in cpu gpu; do bash "$PHASE_DIR/scripts/20-load.sh" "$ds" "$t" || die "load on $t failed"; done
    a=$(sed -n 's/.*fingerprint[^=]*=//p' "$RESULTS/load/$ds/cpu.txt"); b=$(sed -n 's/.*fingerprint[^=]*=//p' "$RESULTS/load/$ds/gpu.txt")
    [[ -n $a && $a == "$b" ]] || die "G1: the two instances differ"; log "G1 ok" ;;
recall)
    ARGS_TXT="";                  build C  cpu 2 "$(cpu_c "$lists")";                 evaluate C  C cpu --no-conc
    ARGS_TXT="defaults";          build D0 gpu 2 "$(gpu_d "$lists")";                 evaluate D0 D gpu --no-conc
    ARGS_TXT="batch_size=$SINGLE"; build D1 gpu 2 "$(gpu_d "$lists" "batch_size => $SINGLE")"; evaluate D1 D gpu --no-conc
    ARGS_TXT="batch_size=$SINGLE kmeans_iterations=25"; build D2 gpu 2 "$(gpu_d "$lists" "batch_size => $SINGLE, kmeans_iterations => 25")"; evaluate D2 D gpu --no-conc
    ARGS_TXT="batch_size=$SINGLE kmeans_iterations=25 kmeans_nredo=2"; build D3 gpu 2 "$(gpu_d "$lists" "batch_size => $SINGLE, kmeans_iterations => 25, kmeans_nredo => 2")"; evaluate D3 D gpu --no-conc ;;
scale)
    : "${BEST_ARGS:?set BEST_ARGS}"
    ARGS_TXT="";           build C  cpu 1 "$(cpu_c "$lists")";                   evaluate Cs  C cpu --procs --clients 1,8,16,32,64
    ARGS_TXT="defaults";   build D0 gpu 1 "$(gpu_d "$lists")";                   evaluate D0s D gpu --procs --clients 1,8,16,32,64
    ARGS_TXT="$BEST_ARGS"; build Db gpu 1 "$(gpu_d "$lists" "$BEST_ARGS")";      evaluate Dbs D gpu --procs --clients 1,8,16,32,64 ;;
twolevel)
    : "${BEST_ARGS:?set BEST_ARGS}"
    root=64; sweep="4,20|4,40|8,40|8,80|16,80|16,160|32,160|32,320|64,320"; LISTS_TXT="$root+$lists"
    ARGS_TXT="";           build C2  cpu 2 "$(cpu_c "$root, $lists")";                         evaluate C2  C cpu --sweep "$sweep" --procs --clients 1,8,32
    ARGS_TXT="$BEST_ARGS"; build D2L gpu 2 "$(gpu_d "$root, $lists" "$BEST_ARGS")";            evaluate D2L D gpu --sweep "$sweep" --procs --clients 1,8,32 ;;
*) die "unknown step $step" ;;
esac
log "step $step done"
