#!/bin/bash
# Final op07_round v++ -l with fixed platform (preopt.tcl set_param fix)
set -u
export XILINX_VIVADO=/tools/Xilinx/Vivado/2024.1
export XILINX_VITIS=/tools/Xilinx/Vitis/2024.1
. /tools/Xilinx/Vivado/2024.1/settings64.sh 2>/dev/null
. /tools/Xilinx/Vitis/2024.1/settings64.sh 2>/dev/null
B=/home/lww/project/06_zkp/deep-prove/fpga/build
OUT=$B/op07_link3
mkdir -p "$OUT"
cd "$OUT"
/tools/Xilinx/Vitis/2024.1/bin/v++ -l -k op07_round \
  --platform "$B/platform_patched/xilinx_u250_gen3x16_xdma_4_1_202210_1.xpfm" \
  --save-temps \
  -o "$OUT/op07_round.xclbin" "$B/op07_package/op07_round.xo"
echo "VPP_EXIT=$?"
