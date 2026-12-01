#!/usr/bin/env bash
# usage: 99-down.sh [--purge --yes]   Stop containers; --purge --yes also deletes this phase's volumes and image.
PHASE_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
source "$PHASE_DIR/../common/lib/lib.sh"; source "$PHASE_DIR/../common/lib/runlib.sh"; source "$PHASE_DIR/scripts/arms.sh"
for t in cpu gpu strom; do stop_target "$t"; done; "${DK[@]}" rm -f pgb-cpu pgb-gpu pgb-strom >/dev/null 2>&1 || true
if [[ ${1:-} == --purge ]]; then [[ ${2:-} == --yes ]] || die "refusing to purge without --yes"
    "${DK[@]}" volume rm pgb2_cpu_data pgb2_gpu_data pgb2_strom_data 2>&1 || true; "${DK[@]}" rmi "$IMAGE" 2>&1 || true   # the shared Phase 1 PG-Strom image is NOT removed here
fi
