#!/usr/bin/env bash
# usage: 99-down.sh [--purge --yes]
#   (default)       stop and remove the benchmark containers. Data volumes and results stay.
#   --purge --yes   ALSO delete the two data volumes and the image (cannot be undone).
#                   Only objects named pgb-* / pgb_* / pg-gpu-bench are touched. Results are kept.
PHASE_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
source "$PHASE_DIR/../common/lib/lib.sh"; source "$PHASE_DIR/../common/lib/runlib.sh"
source "$PHASE_DIR/scripts/queries.sh"
for t in cpu gpu; do stop_target "$t"; done
"${DK[@]}" rm -f pgb-cpu pgb-gpu >/dev/null 2>&1 || true
log "containers stopped and removed"
if [[ ${1:-} == --purge ]]; then
    [[ ${2:-} == --yes ]] || die "refusing to purge without --yes"
    "${DK[@]}" volume rm pgb_cpu_data pgb_gpu_data 2>&1 || true
    "${DK[@]}" rmi "$IMAGE" 2>&1 || true
    "${DK[@]}" builder prune -f >/dev/null 2>&1 || true
    log "purged volumes, image and build cache. Results are kept."
fi
