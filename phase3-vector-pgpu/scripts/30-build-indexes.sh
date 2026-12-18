#!/usr/bin/env bash
# Build one index arm REPS times, timing every build. usage: 30-build-indexes.sh <dataset> <A|B|C|D> [reps]
#   A pgvector HNSW (CPU)   B pgvector IVFFlat (CPU)   C VectorChord, CPU centroids   D VectorChord, GPU centroids via PGPU
# A, B, C run on the CPU instance, D on the GPU instance; both have identical data and identical settings.
# Per build: wall-clock seconds, index size, peak container memory, GPU utilisation and memory, and a quick recall@10 check
# (k-means is randomised, so the spread between builds is part of the result). The last build stays in place for scripts/40.
PHASE_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
source "$PHASE_DIR/../common/lib/lib.sh"; source "$PHASE_DIR/../common/lib/runlib.sh"
ds=${1:?usage: $0 <dataset> <A|B|C|D> [reps]}; arm=${2:?}; reps=${3:-3}
t=cpu; [[ $arm == D ]] && t=gpu
PY="$PHASE_DIR/.venv/bin/python"; export PGPASSWORD="$POSTGRES_PASSWORD"
read -r rows dim < <("$PY" -c "import json;m=json.load(open('$PHASE_DIR/data/$ds/meta.json'));print(m['rows'],m['dim'])")
out="$RESULTS/index/$ds"; mkdir -p "$out"; csv="$out/builds.csv"
[[ -s $csv ]] || echo "dataset,arm,rep,build_seconds,index_bytes,peak_mem_gib,gpu_util_max,gpu_util_mean,gpu_mem_peak_mib,rows,dim,lists,centroid_seconds" > "$csv"
vlists=$(awk -v n="$rows" 'BEGIN{l=int(4*sqrt(n)); m=int(n/256); printf "%d", (l<m?l:m)}')   # 4*sqrt(rows), capped at rows/256 (PGPU needs lists*256 <= rows)                        # VectorChord / PGPU guidance: 4*sqrt(rows)
ilists=$(awk -v n="$rows" 'BEGIN{ if (n <= 1000000) printf "%d", n/1000; else printf "%d", sqrt(n) }')   # pgvector guidance
lists=$vlists; [[ $arm == A ]] && lists=0; [[ $arm == B ]] && lists=$ilists
cname=$(cname_of "$t"); port=$(port_of "$t")
start_target "$t"
db() { tpsql "$t" -d bench -q "$@"; }
for rep in $(seq "$reps"); do
    db -c "DROP INDEX IF EXISTS idx_vecs" -c "DROP INDEX IF EXISTS vecs_pgpu_ext" -c "DROP TABLE IF EXISTS public.vecs_centroids" -c "CHECKPOINT" >/dev/null 2>&1 || true
    restart_target "$t"
    db -At -c "SELECT count(*) FROM vecs" >/dev/null                                # same warm table cache before every build
    sleep 5
    base_gpu=$(nvidia-smi -i "$GPU_INDEX" --query-gpu=memory.used --format=csv,noheader,nounits 2>/dev/null | head -1 || echo 0)
    nvidia-smi -i "$GPU_INDEX" --query-gpu=utilization.gpu,memory.used --format=csv,noheader,nounits -l 1 > "$out/$arm.$rep.gpu.csv" 2>/dev/null & p1=$!
    ( while true; do "${DK[@]}" stats --no-stream --format '{{.MemUsage}}' "$cname" 2>/dev/null | cut -d/ -f1; sleep 1; done ) > "$out/$arm.$rep.mem.txt" & p2=$!
    s=$(date +%s.%N)
    case $arm in
        A) db -c "CREATE INDEX idx_vecs ON vecs USING hnsw (embedding vector_cosine_ops) WITH (m = 16, ef_construction = 64)" ;;
        B) db -c "CREATE INDEX idx_vecs ON vecs USING ivfflat (embedding vector_cosine_ops) WITH (lists = $lists)" ;;
        C) db -c "CREATE INDEX idx_vecs ON vecs USING vchordrq (embedding vector_cosine_ops) WITH (options = \$\$
[build.internal]
lists = [$lists]
spherical_centroids = true
build_threads = 16
\$\$)" ;;
        D) db -c "SELECT pgpu.create_vector_index_on_gpu(table_name => 'public.vecs', column_name => 'embedding', lists => ARRAY[$lists], distance_operator => 'cos', spherical_centroids => true)" ;;
    esac
    rc=$?; e=$(date +%s.%N)
    kill $p1 $p2 2>/dev/null; wait $p1 $p2 2>/dev/null
    (( rc == 0 )) || die "build of arm $arm (rep $rep) failed"
    [[ $arm == D ]] && db -c "ALTER INDEX IF EXISTS vecs_pgpu_ext RENAME TO idx_vecs"   # PGPU names its index vecs_pgpu_ext (after the timed section)
    secs=$(awk -v s="$s" -v e="$e" 'BEGIN{printf "%.1f", e-s}')
    bytes=$(db -At -c "SELECT pg_relation_size('idx_vecs')")
    peakmem=$(awk '{v=$1; if (v ~ /GiB/) {sub(/GiB/,"",v)} else if (v ~ /MiB/) {sub(/MiB/,"",v); v=v/1024} else if (v ~ /kB|KiB/) {v=0} else {sub(/B/,"",v); v=v/1073741824}; if (v+0>m) m=v+0} END{printf "%.2f", m}' "$out/$arm.$rep.mem.txt")
    read -r umax umean mpeak < <(awk -F, -v b="${base_gpu:-0}" '{u=$1+0; m=$2+0; if(u>x)x=u; s+=u; c++; if(m-b>p)p=m-b} END{printf "%d %.0f %d", x, (c?s/c:0), p}' "$out/$arm.$rep.gpu.csv")
    cs=""
    if [[ $arm == D ]]; then   # GPU centroid step alone, timed AFTER the build so it cannot warm anything for it (index stays in place)
        c0=$(date +%s.%N); db -c "SELECT pgpu.create_vector_index_on_gpu(table_name => 'public.vecs', column_name => 'embedding', lists => ARRAY[$lists], distance_operator => 'cos', spherical_centroids => true, skip_index_build => true)" >/dev/null
        cs=$(awk -v s="$c0" -v e="$(date +%s.%N)" 'BEGIN{printf "%.1f", e-s}')
    fi
    echo "$ds,$arm,$rep,$secs,$bytes,$peakmem,$umax,$umean,$mpeak,$rows,$dim,$lists,$cs" | tee -a "$csv"
    "$PY" "$PHASE_DIR/scripts/evaluate.py" "$ds" "$arm" "$port" "$RESULTS/query/$ds" --mode quick --tag "build$rep" | tee -a "$out/quick.log"
done
