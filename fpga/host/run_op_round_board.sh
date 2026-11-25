#!/usr/bin/env bash
# 板级启动 op_round_host: 屏蔽桥硬编码的 ZKML_FPGA_EMU_MODE
set -u
unset XCL_EMULATION_MODE
export XILINX_VITIS="${XILINX_VITIS:-/tools/Xilinx/Vitis/2024.1}"
export XILINX_VIVADO="${XILINX_VIVADO:-/tools/Xilinx/Vivado/2024.1}"
export XILINX_XRT="${XILINX_XRT:-/opt/xilinx/xrt}"
export LD_LIBRARY_PATH="/opt/xilinx/xrt/lib"
exec /home/lww/project/06_zkp/deep-prove/fpga/host/op_round_host "$@"
