#!/usr/bin/env bash
# Full evaluation of the index currently built for one arm: recall/ndcg/mrr/distance-ratio sweep + 1/8/32-client throughput
# at the equal-recall settings. usage: 40-evaluate.sh <dataset> <A|B|C|D>   (queries run on the CPU in every arm)
PHASE_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
source "$PHASE_DIR/../common/lib/lib.sh"; source "$PHASE_DIR/../common/lib/runlib.sh"
ds=${1:?usage: $0 <dataset> <A|B|C|D>}; arm=${2:?}; t=cpu; [[ $arm == D ]] && t=gpu
start_target "$t"; mkdir -p "$RESULTS/query/$ds"
PGPASSWORD="$POSTGRES_PASSWORD" "$PHASE_DIR/.venv/bin/python" "$PHASE_DIR/scripts/evaluate.py" "$ds" "$arm" "$(port_of "$t")" "$RESULTS/query/$ds" --mode full | tee "$RESULTS/query/$ds/arm-$arm.log"
