#!/usr/bin/env bash
# usage: 21-checksum.sh <cpu|gpu>   Content fingerprint of both tables. Must match across instances.
PHASE_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
source "$PHASE_DIR/../common/lib/lib.sh"; source "$PHASE_DIR/../common/lib/runlib.sh"
source "$PHASE_DIR/scripts/queries.sh"
t=${1:?usage: $0 <cpu|gpu>}
start_target "$t"
tpsql "$t" -d bench -At <<'SQL'
SELECT 'big_fingerprint', md5(concat_ws('|', count(*), sum(id), sum(service_id), sum(endpoint_id), sum(status_code),
       sum(latency_ms), sum(bytes_out), sum(user_id), sum(region_id), sum(length(path)),
       sum(extract(epoch FROM ts)::numeric(20,3)))) FROM api_logs;
SELECT 'small_fingerprint', md5(concat_ws('|', count(*), sum(id), sum(service_id), sum(status_code), sum(latency_ms),
       sum(bytes_out), sum(extract(epoch FROM ts)::numeric(20,3)))) FROM api_logs_2m;
SQL
