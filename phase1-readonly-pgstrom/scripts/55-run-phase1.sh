#!/usr/bin/env bash
# Phase 1 end to end: preflight, gates, calibration, matrix (cpu, gpu, controls), analysis.
# Stops at the first failed gate. Does NOT start Phase 2 or Phase 3 (those are manual).
# usage: 55-run-phase1.sh      env: SOAK_MIN=30  SKIP_GATES=1 (not recommended)
PHASE_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
source "$PHASE_DIR/../common/lib/lib.sh"; source "$PHASE_DIR/../common/lib/runlib.sh"
source "$PHASE_DIR/scripts/queries.sh"
mkdir -p "$RESULTS"; exec > >(tee -a "$RESULTS/run-phase1.log") 2>&1
log "=== Phase 1 start ==="
bash "$PHASE_DIR/scripts/00-preflight.sh"
PHASE_DIR="$PHASE_DIR" bash "$COMMON_DIR/tools/env-stamp.sh" >/dev/null
if [[ ${SKIP_GATES:-0} != 1 ]]; then bash "$PHASE_DIR/scripts/30-gates.sh" all || { log "stopping: a gate failed"; exit 1; }; fi
bash "$PHASE_DIR/scripts/40-calibrate.sh"
bash "$PHASE_DIR/scripts/50-run-matrix.sh" cpu
bash "$PHASE_DIR/scripts/50-run-matrix.sh" gpu
bash "$PHASE_DIR/scripts/50-run-matrix.sh" gpu_off
source "$RESULTS/calibration/chosen.env"
if [[ "$GPU_BEST_PW" != "$PW" ]]; then bash "$PHASE_DIR/scripts/50-run-matrix.sh" gpu_pwbest; fi
bash "$PHASE_DIR/scripts/60-analyze.sh"
bash "$PHASE_DIR/scripts/99-down.sh"
log "=== Phase 1 finished. Review results/summary.md, then trigger Phase 2 manually if you want it. ==="
