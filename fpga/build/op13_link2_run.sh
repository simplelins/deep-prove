#!/bin/bash
# op13_fold 重链 (stale hdr_v prepass 修复版 RTL, patched platform)
set -u
export XILINX_VIVADO=/tools/Xilinx/Vivado/2024.1
export XILINX_VITIS=/tools/Xilinx/Vitis/2024.1
. /tools/Xilinx/Vivado/2024.1/settings64.sh 2>/dev/null
. /tools/Xilinx/Vitis/2024.1/settings64.sh 2>/dev/null
B=/home/lww/project/06_zkp/deep-prove/fpga/build
OUT=$B/op13_link2
mkdir -p "$OUT"
cd "$OUT"
/tools/Xilinx/Vitis/2024.1/bin/v++ -l -k op13_fold \
  --platform "$B/platform_patched/xilinx_u250_gen3x16_xdma_4_1_202210_1.xpfm" \
  --save-temps \
  -o "$OUT/op13_fold.xclbin" "$B/op13_package/op13_fold.xo"
echo "VPP_EXIT=$?"
