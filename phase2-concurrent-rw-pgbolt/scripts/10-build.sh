#!/usr/bin/env bash
# Build the pg_bolt image (PostgreSQL 16 + pg_bolt; Rust + CUDA, several minutes) and check the PG-Strom image.
# The PG-Strom arm reuses Phase 1's image and never builds it here.
PHASE_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
source "$PHASE_DIR/../common/lib/lib.sh"; source "$PHASE_DIR/../common/lib/runlib.sh"; source "$PHASE_DIR/scripts/arms.sh"
compose --profile gpu build pgb-gpu
if [[ " $ARMS " == *" strom "* ]]; then
    "${DK[@]}" image inspect "pg-gpu-bench:$STROM_IMAGE_TAG" >/dev/null 2>&1 \
        || die "PG-Strom image pg-gpu-bench:$STROM_IMAGE_TAG not found. Build it with ../phase1-readonly-pgstrom/scripts/10-up.sh build, or run with ARMS=\"cpu gpu\"."
    log "PG-Strom image present: pg-gpu-bench:$STROM_IMAGE_TAG"
fi
