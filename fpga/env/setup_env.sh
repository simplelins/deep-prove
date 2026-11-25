#!/usr/bin/env bash
# deep-prove FPGA demo 环境加载 (幂等)
# 用法: source fpga/env/setup_env.sh
set -uo pipefail

missing=()

# XRT
if [ -f /opt/xilinx/xrt/setup.sh ]; then
    # shellcheck disable=SC1091
    source /opt/xilinx/xrt/setup.sh
    export PATH="/opt/xilinx/xrt/bin:$PATH"
    echo "[env] XRT: $XILINX_XRT (xbutil: $(command -v xbutil || echo MISSING))"
else
    missing+=("/opt/xilinx/xrt/setup.sh 不存在 (XRT 未装)")
fi

# Vivado 2024.1 (xvlog/xelab/xsim/vivado)
if [ -f /tools/Xilinx/Vivado/2024.1/settings64.sh ]; then
    # shellcheck disable=SC1091
    source /tools/Xilinx/Vivado/2024.1/settings64.sh
    echo "[env] Vivado 2024.1: $(command -v vivado || echo MISSING)"
else
    missing+=("/tools/Xilinx/Vivado/2024.1/settings64.sh 不存在")
fi

# Vitis (v++) — 可选
if [ -f /tools/Xilinx/Vitis/2024.1/settings64.sh ]; then
    # shellcheck disable=SC1091
    source /tools/Xilinx/Vitis/2024.1/settings64.sh
    echo "[env] Vitis 2024.1: $(command -v v++ || echo MISSING)"
else
    missing+=("/tools/Xilinx/Vitis/2024.1/settings64.sh 不存在 (v++ 链接 xclbin 需要)")
fi

# 平台
platform_dir=""
for d in /opt/xilinx/platforms /tools/Xilinx/platforms; do
    [ -d "$d" ] && platform_dir="$d" && break
done
if [ -n "$platform_dir" ]; then
    echo "[env] platforms: $(ls "$platform_dir" 2>/dev/null | tr '\n' ' ')"
else
    missing+=("未找到 platforms 目录 (deployment platform 未装)")
fi

if [ ${#missing[@]} -gt 0 ]; then
    echo "[env] 缺项: ${missing[*]}"
    echo "[env] 修复步骤见 fpga/env/INSTALL_NEXT.md"
fi
