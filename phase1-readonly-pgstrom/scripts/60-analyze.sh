#!/usr/bin/env bash
# Build results/summary.csv and results/summary.md from the raw runs.
PHASE_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
source "$PHASE_DIR/../common/lib/lib.sh"; source "$PHASE_DIR/../common/lib/runlib.sh"
source "$PHASE_DIR/scripts/queries.sh"
python3 -I "$COMMON_DIR/tools/analyze.py" "$RESULTS"
