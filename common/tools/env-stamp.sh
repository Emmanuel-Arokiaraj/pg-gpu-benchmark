#!/usr/bin/env bash
# Record the environment next to the results. usage: PHASE_DIR=<phase> env-stamp.sh
: "${PHASE_DIR:?set PHASE_DIR}"
source "$(dirname "$0")/../lib/lib.sh"
mkdir -p "$RESULTS"
{
  echo "date: $(date -Is)"; echo "kernel: $(uname -sr)"
  lscpu | grep -E 'Model name|^CPU\(s\)'
  free -h | sed -n 2p | awk '{print "ram_total: "$2}'
  nvidia-smi --query-gpu=index,name,memory.total,driver_version,compute_cap --format=csv
  nvidia-smi --query-gpu=index,pcie.link.gen.max,pcie.link.width.current,pcie.link.width.max --format=csv
  echo "benchmark GPU index: $GPU_INDEX"
  echo "docker: $("${DK[@]}" --version)"
  echo "image: $IMAGE  id=$("${DK[@]}" image inspect --format '{{.Id}}' "$IMAGE" 2>/dev/null)"
  "${DK[@]}" run --rm --entrypoint bash "$IMAGE" -c \
     'echo "pg-strom commit: $(cat /usr/local/share/pg-strom-commit 2>/dev/null)"; postgres --version; nvcc --version | tail -2'
  echo "limits: PG_CPUS=$PG_CPUS PG_MEM=$PG_MEM CLIENT_CPUS=$CLIENT_CPUS ROWS=$ROWS SMALL_ROWS=$SMALL_ROWS PW=$PW"
  echo "--- config diff between instances (role.conf only) ---"
  diff docker/conf/role-cpu.conf docker/conf/role-gpu.conf || true
  echo "--- common.conf (shared by both) ---"; grep -v '^#' "$COMMON_DIR/docker/conf/common.conf" | grep -v '^$'
} | tee "$RESULTS/environment.txt"
