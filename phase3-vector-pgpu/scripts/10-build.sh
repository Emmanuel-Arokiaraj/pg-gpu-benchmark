#!/usr/bin/env bash
# Build the Phase 3 image. Several minutes (CUDA 13, Rust, cuVS).
PHASE_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
source "$PHASE_DIR/../common/lib/lib.sh"; source "$PHASE_DIR/../common/lib/runlib.sh"
compose --profile gpu build pgb-gpu
