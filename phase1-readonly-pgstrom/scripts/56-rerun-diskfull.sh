#!/usr/bin/env bash
# Re-run the Phase 1 cells that were invalid because the host disk filled up (CPU runs of a2_highcard and a3_timebucket
# on the 50M table at 16 and 32 clients aborted with "No space left on device").
# Cells re-run, cpu and gpu in the same session with identical settings:
#   a3_timebucket 16 and 32 clients (cpu, gpu)     a2_highcard 16 clients (gpu; the cpu cell was already re-run)
# a2_highcard at 32 clients is NOT re-run: it needs tens of GB of temp space on the CPU (see REPORT.md).
# Superseded runs are MOVED (not deleted) to results/invalid-diskfull/.
# Watchdog: if free disk drops below MIN_FREE_GB it kills the matrix and stops the containers for good.
# usage: 56-rerun-diskfull.sh      env: MIN_FREE_GB=8
PHASE_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
source "$PHASE_DIR/../common/lib/lib.sh"; source "$PHASE_DIR/../common/lib/runlib.sh"
MIN_FREE_GB=${MIN_FREE_GB:-8}
exec > >(tee -a "$RESULTS/run-rerun.log") 2>&1
free_gb() { df --output=avail -BG / | tail -1 | tr -dc 0-9; }
(( $(free_gb) >= 20 )) || die "only $(free_gb) GB free; need at least 20 GB to start"
rm -f "$RESULTS/.rerun-aborted"
supersede() {   # <variant> <query> <clients>
    mkdir -p "$RESULTS/invalid-diskfull/$1"
    for f in "$RESULTS/runs/$1/$1.api_logs.$2.c$3.r"*; do [[ -e $f ]] && mv "$f" "$RESULTS/invalid-diskfull/$1/"; done
}
( while sleep 3; do
    if (( $(free_gb) < MIN_FREE_GB )); then
        echo "[$(date +%H:%M:%S)] WATCHDOG: free disk $(free_gb) GB < $MIN_FREE_GB GB: killing the run and stopping the containers" >> "$RESULTS/run-rerun.log"
        touch "$RESULTS/.rerun-aborted"
        pkill -f '[5]0-run-matrix.sh'; sleep 1
        "${DK[@]}" stop -t 20 pgb-cpu pgb-gpu >/dev/null 2>&1; break
    fi
done ) & wd=$!
run() {   # <variant> <query> <conc>
    [[ -e $RESULTS/.rerun-aborted ]] && return
    ONLY_QUERIES="$2" ONLY_TABLES=api_logs BIG_CONC="$3" SKIP_COLD=1 bash "$PHASE_DIR/scripts/50-run-matrix.sh" "$1"
}
log "=== re-run: a3_timebucket 16/32 clients (cpu, gpu), a2_highcard 16 clients (gpu) ==="
for v in cpu gpu; do for c in 16 32; do supersede $v a3_timebucket $c; done; done
supersede gpu a2_highcard 16
run cpu a3_timebucket "16 32"
run gpu a3_timebucket "16 32"
run gpu a2_highcard "16"
kill "$wd" 2>/dev/null; wait "$wd" 2>/dev/null || true
if [[ -e $RESULTS/.rerun-aborted ]]; then log "ABORTED by disk watchdog"; exit 1; fi
bash "$PHASE_DIR/scripts/60-analyze.sh"
bash "$PHASE_DIR/scripts/99-down.sh"
log "=== re-run finished ==="
