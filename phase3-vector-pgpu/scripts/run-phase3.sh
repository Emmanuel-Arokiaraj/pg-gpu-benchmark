#!/usr/bin/env bash
# PHASE 3 ENTRY POINT. Manual only: nothing starts this for you, and it refuses to run without --start.
# usage: run-phase3.sh --start [dataset ...]      default datasets: cohere1m deep10m (in this order)
# ARMS="C D" limits the arms (used to repeat arms after a harness fix). After each dataset the two instances' data volumes are removed (results stay in results/), so the next, larger dataset
# starts with a clean disk.
PHASE_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
source "$PHASE_DIR/../common/lib/lib.sh"; source "$PHASE_DIR/../common/lib/runlib.sh"
if [[ "${1:-}" != "--start" ]]; then echo "Phase 3 does not run automatically. Read README.md, then: $0 --start [dataset ...]"; exit 2; fi
shift; datasets=("$@"); (( ${#datasets[@]} )) || datasets=(cohere1m deep10m)
mkdir -p "$RESULTS"; exec > >(tee -a "$RESULTS/run-phase3.log") 2>&1
log "=== Phase 3 start: ${datasets[*]} ==="
PHASE_DIR="$PHASE_DIR" bash "$COMMON_DIR/tools/preflight.sh" || die "preflight failed"
[[ -x $PHASE_DIR/.venv/bin/python ]] || { python3 -m venv "$PHASE_DIR/.venv" && "$PHASE_DIR/.venv/bin/pip" install -q -r "$PHASE_DIR/requirements.txt"; }
if ! "${DK[@]}" image inspect "$IMAGE" >/dev/null 2>&1; then bash "$PHASE_DIR/scripts/10-build.sh" || die "image build failed"; fi
if [[ ! -s $RESULTS/gate3.0/verify.txt ]] || ! grep -q 'GATE 3.0 PASS' "$RESULTS/gate3.0/verify.txt"; then
    bash "$PHASE_DIR/scripts/00-verify-pgpu.sh" || { log "Gate 3.0 failed: PGPU is not testable as built. Stopping. See results/gate3.0/verify.txt"; exit 1; }
fi
PHASE_DIR="$PHASE_DIR" bash "$COMMON_DIR/tools/env-stamp.sh" >/dev/null
for ds in "${datasets[@]}"; do
    log "--- dataset $ds ---"
    "$PHASE_DIR/.venv/bin/python" "$PHASE_DIR/scripts/prepare_data.py" "$ds" || die "dataset $ds failed validation"
    reps=3; [[ $ds == deep10m ]] && reps=2
    for t in cpu gpu; do bash "$PHASE_DIR/scripts/20-load.sh" "$ds" "$t" || die "load $ds on $t failed"; done
    a=$(sed -n 's/.*fingerprint[^=]*=//p' "$RESULTS/load/$ds/cpu.txt"); b=$(sed -n 's/.*fingerprint[^=]*=//p' "$RESULTS/load/$ds/gpu.txt")
    [[ -n $a && $a == "$b" ]] || die "G1: the two instances do not hold identical data ($a vs $b)"
    log "G1 ok: identical data on both instances"
    for arm in ${ARMS:-A B C D}; do
        r=$reps; [[ $ds == deep10m && ( $arm == A || $arm == B ) ]] && r=1       # CPU graph/k-means builds at 10M take long; one build
        bash "$PHASE_DIR/scripts/30-build-indexes.sh" "$ds" "$arm" "$r" || { log "arm $arm build failed; continuing with the next arm"; continue; }
        bash "$PHASE_DIR/scripts/40-evaluate.sh" "$ds" "$arm" || log "arm $arm evaluation failed"
    done
    "$PHASE_DIR/.venv/bin/python" "$PHASE_DIR/scripts/summarize.py" "$RESULTS" || true
    log "dataset $ds finished; removing its data volumes"
    for t in cpu gpu; do stop_target "$t"; done; "${DK[@]}" rm -f pgb-cpu pgb-gpu >/dev/null 2>&1 || true
    "${DK[@]}" volume rm pgb3_cpu_data pgb3_gpu_data >/dev/null 2>&1 || true
done
log "=== Phase 3 finished. Compare arms at equal recall (see results/summary.md). ==="
