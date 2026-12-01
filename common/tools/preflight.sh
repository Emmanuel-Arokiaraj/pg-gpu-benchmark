#!/usr/bin/env bash
# Read-only checks before any phase. usage: PHASE_DIR=<phase folder> preflight.sh
: "${PHASE_DIR:?set PHASE_DIR}"
source "$(dirname "$0")/../lib/lib.sh"
fail=0
ok()  { printf '  ok    %s\n' "$*"; }
bad() { printf '  FAIL  %s\n' "$*"; fail=1; }

echo "Docker access ($DOCKER)"
"${DK[@]}" info >/dev/null 2>&1 && ok "daemon reachable" || bad "cannot talk to docker"
"${DK[@]}" info 2>/dev/null | grep -q 'Runtimes:.*nvidia' && ok "nvidia runtime registered" || bad "nvidia runtime missing"

echo "GPU"
nvidia-smi -L | sed 's/^/        /'
out=$("${DK[@]}" run --rm --runtime=nvidia -e NVIDIA_VISIBLE_DEVICES="$GPU_INDEX" ubuntu:24.04 nvidia-smi -L 2>&1) \
    && ok "container sees: $out" || bad "GPU passthrough failed: $out"
[[ $(grep -c '^GPU ' <<< "$out") == 1 ]] && ok "exactly one GPU visible" || bad "expected exactly one GPU"

echo "PCIe link of benchmark GPU $GPU_INDEX"
w=$(nvidia-smi -i "$GPU_INDEX" --query-gpu=pcie.link.width.current --format=csv,noheader)
wm=$(nvidia-smi -i "$GPU_INDEX" --query-gpu=pcie.link.width.max --format=csv,noheader)
(( w >= 8 )) && ok "link width x$w (max x$wm)" || bad "GPU $GPU_INDEX runs at x$w of x$wm: scans will be PCIe-bound; choose another GPU (gpu-bandwidth.sh)"

echo "Ports"
for p in "$CPU_PORT" "$GPU_PORT"; do
    [[ $p == 5432 || " ${RESERVED_PORTS:-} " == *" $p "* ]] && bad "port $p is reserved (the default PostgreSQL port, or listed in RESERVED_PORTS in .env); choose a dedicated one"
    if ss -ltn | awk '{print $4}' | grep -q ":$p\$"; then
        "${DK[@]}" ps --format '{{.Names}}' | grep -qE "^pgb-" && ok "port $p in use (our container)" || bad "port $p already in use"
    else ok "port $p free"; fi
done

echo "Disk (budget ${DISK_BUDGET_GB} GB)"
avail=$(df --output=avail -BG / | tail -1 | tr -dc 0-9)
echo "        free=${avail} GB"
(( avail > 15 )) && ok "at least 15 GB free" || bad "less than 15 GB free"

echo "RAM"; free -g | awk 'NR==2{print "        total="$2" GB available="$7" GB"}'
(( fail == 0 )) && echo "PREFLIGHT PASSED" || { echo "PREFLIGHT FAILED"; exit 1; }
