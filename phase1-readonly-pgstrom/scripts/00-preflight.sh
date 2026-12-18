#!/usr/bin/env bash
# Read-only checks. Changes nothing.
PHASE_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
source "$PHASE_DIR/../common/lib/lib.sh"; source "$PHASE_DIR/../common/lib/runlib.sh"
source "$PHASE_DIR/scripts/queries.sh"
PHASE_DIR="$PHASE_DIR" bash "$COMMON_DIR/tools/preflight.sh"
