#!/usr/bin/env bash
# Measure pinned host->device bandwidth of every GPU. A GPU on a narrow PCIe slot (x4) is
# about 9x slower than one on x16 and dominates any scan-heavy GPU benchmark.
: "${PHASE_DIR:?set PHASE_DIR}"
source "$(dirname "$0")/../lib/lib.sh"
nvidia-smi --query-gpu=index,pcie.link.gen.max,pcie.link.width.current,pcie.link.width.max --format=csv
"${DK[@]}" run --rm -i --runtime=nvidia -e NVIDIA_VISIBLE_DEVICES=all --entrypoint bash "$IMAGE" \
    -c 'cat > /tmp/bw.cu && cd /tmp && nvcc -w -o bw bw.cu && ./bw' < "$COMMON_DIR/tools/h2d_bandwidth.cu"
