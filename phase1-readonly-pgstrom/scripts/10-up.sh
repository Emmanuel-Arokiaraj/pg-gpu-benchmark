#!/usr/bin/env bash
# usage: 10-up.sh <build|cpu|gpu>   Build the image, or start one instance (the other is stopped).
PHASE_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
source "$PHASE_DIR/../common/lib/lib.sh"; source "$PHASE_DIR/../common/lib/runlib.sh"
source "$PHASE_DIR/scripts/queries.sh"
case ${1:-} in
    build) compose --profile gpu build pgb-gpu ;;
    cpu|gpu) start_target "$1"; log "$1 instance ready on 127.0.0.1:$(port_of "$1")" ;;
    *) die "usage: $0 <build|cpu|gpu>" ;;
esac
