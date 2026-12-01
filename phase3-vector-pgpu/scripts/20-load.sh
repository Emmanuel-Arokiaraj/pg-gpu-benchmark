#!/usr/bin/env bash
# Load a prepared dataset into one instance (binary COPY) and print its fingerprint. usage: 20-load.sh <dataset> <cpu|gpu>
# Run it for BOTH instances: the two fingerprints must be identical (Gate G1).
PHASE_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
source "$PHASE_DIR/../common/lib/lib.sh"; source "$PHASE_DIR/../common/lib/runlib.sh"
ds=${1:?usage: $0 <dataset> <cpu|gpu>}; t=${2:?}
[[ -s $PHASE_DIR/data/$ds/meta.json ]] || die "run scripts/prepare_data.py $ds first"
start_target "$t"; mkdir -p "$RESULTS/load/$ds"
PGPASSWORD="$POSTGRES_PASSWORD" "$PHASE_DIR/.venv/bin/python" "$PHASE_DIR/scripts/loadvec.py" "$ds" "$(port_of "$t")" | tee "$RESULTS/load/$ds/$t.txt"
