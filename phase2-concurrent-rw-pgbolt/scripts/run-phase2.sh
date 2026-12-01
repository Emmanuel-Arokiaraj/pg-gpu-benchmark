#!/usr/bin/env bash
# PHASE 2 ENTRY POINT. Manual only: nothing starts this for you, and it refuses to run without --start.
# usage: run-phase2.sh --start
PHASE_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
source "$PHASE_DIR/../common/lib/lib.sh"; source "$PHASE_DIR/../common/lib/runlib.sh"; source "$PHASE_DIR/scripts/arms.sh"
if [[ "${1:-}" != "--start" ]]; then
    echo "Phase 2 does not run automatically. Read ../README.md, then: $0 --start"; exit 2
fi
mkdir -p "$RESULTS"; exec > >(tee -a "$RESULTS/run-phase2.log") 2>&1
log "=== Phase 2 start ==="
PHASE_DIR="$PHASE_DIR" bash "$COMMON_DIR/tools/preflight.sh" || { log "preflight failed. Stopping."; exit 1; }
bash "$PHASE_DIR/scripts/10-build.sh" || { log "image build failed. Stopping."; exit 1; }
bash "$PHASE_DIR/scripts/00-verify-pgbolt.sh" || { log "Gate 2.0 failed: pg_bolt is not testable as built. Stopping. See results/gate2.0/verify.txt"; exit 1; }
PHASE_DIR="$PHASE_DIR" bash "$COMMON_DIR/tools/env-stamp.sh" >/dev/null
{ echo "--- Phase 2 arms: $ARMS ---"
  echo "pg_bolt vs cpu config:"; diff docker/conf/role-cpu.conf docker/conf/role-gpu.conf || true
  echo "strom vs cpu config:";   diff docker/conf/role-cpu.conf docker/conf/role-strom.conf || true
  echo "strom image: pg-gpu-bench:$STROM_IMAGE_TAG id=$("${DK[@]}" image inspect --format '{{.Id}}' "pg-gpu-bench:$STROM_IMAGE_TAG" 2>/dev/null)"
  "${DK[@]}" run --rm --entrypoint cat "pg-gpu-bench:$STROM_IMAGE_TAG" /usr/local/share/pg-strom-commit 2>/dev/null | sed 's/^/pg-strom commit: /'
} >> "$RESULTS/environment.txt"
# PG-Strom arm: non-blocking gate. If it fails, that arm is skipped and the failure is reported.
run_arms=""
for a in $ARMS; do
    if [[ $a == strom ]] && ! bash "$PHASE_DIR/scripts/00-verify-strom.sh"; then
        log "Gate 2.1 failed: PG-Strom arm skipped (see results/gate2.1/verify.txt)"; continue
    fi
    run_arms+=" $a"
done
for t in $run_arms; do
    bash "$PHASE_DIR/scripts/40-run-concurrent.sh" "$t"
    # pg_bolt twice: snapshot never refreshed (staleness), and refreshed every 10 s (freshness cost)
    [[ $t == gpu ]] && BOLT_SYNC_EVERY=${BOLT_SYNC_EVERY:-10} bash "$PHASE_DIR/scripts/40-run-concurrent.sh" gpu
done
bash "$PHASE_DIR/scripts/60-analyze.sh"
log "Integrity (every run must say PASS):"; cat "$RESULTS"/concurrent/*/integrity.all.txt 2>/dev/null | awk '{print $2}' | sort | uniq -c
log "=== Phase 2 finished. Review results/, then decide about Phase 3 (manual). ==="
