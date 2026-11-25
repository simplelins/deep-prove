#!/usr/bin/env bash
# ============================================================================
# run_m4_bridge_e2e.sh -- M4 桥 hw_emu 端到端验证
#
# gemma-270m 小输入触发 prove_linking_sumcheck, 第一个 linking sumcheck 实例
# 的轮消息计算下发 op07_round kernel (hw_emu), CPU 保留 transcript/挑战/折叠。
# verdict 逐位对拍由桥内影子 CPU 基准完成 -> <bridge_dir>/verdict.txt。
#
# 用法: ./run_m4_bridge_e2e.sh [bridge_dir]
# 前置: build/package_round_emu.sh 已产出 op07_emu xclbin + emconfig.json;
#       host/op_round_host 已编译 (make -C host op_round_host);
#       zkml bench-llm 已构建 (cargo build --release -p zkml)。
# ============================================================================
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO="$(cd "$SCRIPT_DIR/../.." && pwd)"
BRIDGE_DIR="${1:-/tmp/m4bridge_e2e}"
RUN_LOG="$BRIDGE_DIR/bench_run.log"

mkdir -p "$BRIDGE_DIR"

echo "============================================================"
echo "[m4-e2e] bridge_dir = $BRIDGE_DIR"
echo "[m4-e2e] xclbin     = $SCRIPT_DIR/op07_emu/op07_round_hw_emu.xclbin"
echo "============================================================"

# hw_emu host 环境由 fpga/host/run_op_round_host.sh 设置 (XILINX_VITIS/
# LD_LIBRARY_PATH 非空等, 见脚本内实证注释); bench 进程本身无需这些。
cd "$REPO/zkml"

ZKML_FPGA_BRIDGE="$BRIDGE_DIR" \
ZKML_FPGA_BRIDGE_LIMIT=1 \
ZKML_FPGA_BRIDGE_TIMEOUT_SECS=7200 \
"$REPO/target/release/bench-llm" \
    --model gemma3 \
    --hf google/gemma-3-270m-it \
    --streaming \
    --prompt "Explain in one short sentence why the sky is blue." \
    --max-context 16 \
    --stream-budget-mb 2 \
    --stream-max-segments 3 \
    --stream-window 1 \
    2>&1 | tee "$RUN_LOG"

echo "============================================================"
echo "[m4-e2e] bench 完成。verdict:"
grep -E "^== instance|^round .* match|verdict" "$BRIDGE_DIR/verdict.txt" || true
echo "============================================================"
