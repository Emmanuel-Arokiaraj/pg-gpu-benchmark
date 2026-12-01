#!/usr/bin/env bash
PHASE_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
source "$PHASE_DIR/../common/lib/lib.sh"; source "$PHASE_DIR/../common/lib/runlib.sh"; source "$PHASE_DIR/scripts/arms.sh"
python3 -I "$COMMON_DIR/tools/analyze.py" "$RESULTS"
python3 -I "$PHASE_DIR/scripts/summarize.py" "$RESULTS"
