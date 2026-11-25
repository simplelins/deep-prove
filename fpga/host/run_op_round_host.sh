#!/usr/bin/env bash
# op_round_host 启动包装 (hw_emu/板级通用)。
#
# hw_emu 环境要点 (2026-11-20 实证, 本机):
#   1. XILINX_VITIS 必须设置 —— 否则 XRT 报 "[HW-EMU 27] $XILINX_VITIS variable
#      is not SET"; XILINX_VIVADO 同理由仿真脚本引用。
#   2. 不要 source settings64.sh —— 其中 LD_LIBRARY_PATH/PATH 会把 Vitis 自带
#      库树插到 /opt/xilinx/xrt 前面, emu shim 与 2.17.319 XRT 不匹配,
#      load_xclbin 直接 EINVAL (err=-22)。
#   3. LD_LIBRARY_PATH 必须已定义且非空 —— hw_emu 的 simulate.sh 在 set -u 下
#      解引用它 (未定义 → "unbound variable" → 设备进程连接失败); XRT emu shim
#      在空值时 load_xclbin 报 EINVAL (err=-22)。默认给 /opt/xilinx/xrt/lib。
#
# 用法: run_op_round_host.sh <xclbin> <bridge_dir>
set -u
# 仿真模式: ZKML_FPGA_EMU_MODE=hw_emu (或 sw_emu) 时由桥注入并转发;
# 未设置 = 板级运行 (不设 XCL_EMULATION_MODE, 走真实设备)。
if [ -n "${ZKML_FPGA_EMU_MODE:-}" ]; then
    export XCL_EMULATION_MODE="$ZKML_FPGA_EMU_MODE"
fi
export XILINX_VITIS="${XILINX_VITIS:-/tools/Xilinx/Vitis/2024.1}"
export XILINX_VIVADO="${XILINX_VIVADO:-/tools/Xilinx/Vivado/2024.1}"
# 仿真的 microblaze 嵌入式调度器加载 libsched_em_v30.so 需要 XILINX_XRT
export XILINX_XRT="${XILINX_XRT:-/opt/xilinx/xrt}"
export LD_LIBRARY_PATH="${LD_LIBRARY_PATH:-/opt/xilinx/xrt/lib}"
# hw_emu 的 simulate.sh 裸调 xvlog/xelab/xsim —— 需在 PATH (不可 source
# settings64.sh, 其库树版本与 XRT 2.17.319 emu shim 不匹配)
export PATH="$XILINX_VITIS/bin:$XILINX_VIVADO/bin:$PATH"
HOST_BIN="${ZKML_FPGA_BRIDGE_HOST_BIN:-/home/lww/project/06_zkp/deep-prove/fpga/host/op_round_host}"
exec "$HOST_BIN" "$@"
