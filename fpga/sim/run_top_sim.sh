#!/usr/bin/env bash
# ============================================================================
# run_top_sim.sh -- OP-01 顶层 tb 编译+仿真一键脚本 (Vivado xsim)
#
# 用法:
#   ./run_top_sim.sh              # 自动模式: rtl/common 三模块齐全 -> 真模块;
#                                 # 否则 -> tb/stubs 行为级替身 (默认)
#   MODE=stub ./run_top_sim.sh    # 强制 stub 模式
#   MODE=real ./run_top_sim.sh    # 强制真模块模式 (缺文件则报错退出)
#   WAVES=1 ./run_top_sim.sh      # dump VCD 波形 (tb_op01_top.vcd)
#
# 输出: sim/top_sim/ (工作目录), 日志 top_sim_compile.log / top_sim_run.log
# 退出码: 0 = tb 全过; 非 0 = 编译失败或 tb FAIL
# ============================================================================
set -u

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
FPGA_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
WORK="$SCRIPT_DIR/top_sim"

VIVADO_ROOT="${XILINX_VIVADO:-/tools/Xilinx/Vivado/2024.1}"
XVLOG="$VIVADO_ROOT/bin/xvlog"
XELAB="$VIVADO_ROOT/bin/xelab"
XSIM="$VIVADO_ROOT/bin/xsim"

RTL_COMMON="$FPGA_ROOT/rtl/common"
RTL_OP01="$FPGA_ROOT/rtl/op01_fr_arith"
TB_DIR="$RTL_OP01/tb"
STUB_DIR="$TB_DIR/stubs"
VECTORS="$FPGA_ROOT/vectors/op01_fr_arith"

# ---------------------------------------------------------------------------
# 环境检查
# ---------------------------------------------------------------------------
if [ ! -x "$XVLOG" ]; then
    echo "[ERROR] 找不到 xvlog: $XVLOG" >&2
    echo "        请安装 Vivado 2024.1 或 export XILINX_VIVADO=<Vivado 安装根目录>" >&2
    exit 2
fi
# source settings 以带齐运行库 (可重复 source)
if [ -f "$VIVADO_ROOT/settings64.sh" ]; then
    # shellcheck disable=SC1091
    . "$VIVADO_ROOT/settings64.sh"
fi

# ---------------------------------------------------------------------------
# 模式选择: stub (行为级替身) vs real (rtl/common 真模块)
# ---------------------------------------------------------------------------
COMMON_FILES=("$RTL_COMMON/mul256_pipe.v" "$RTL_COMMON/fr_mul_mont.v" "$RTL_COMMON/fr_addsub.v")
have_real=1
for f in "${COMMON_FILES[@]}"; do
    [ -f "$f" ] || { have_real=0; break; }
done

MODE="${MODE:-auto}"
case "$MODE" in
    auto)
        if [ "$have_real" -eq 1 ]; then MODE=real; else MODE=stub; fi
        ;;
    stub) ;;
    real)
        if [ "$have_real" -ne 1 ]; then
            echo "[ERROR] MODE=real 但 rtl/common 缺少以下文件:" >&2
            for f in "${COMMON_FILES[@]}"; do [ -f "$f" ] || echo "        $f" >&2; done
            echo "        等 rtl-core agent 完成后重试, 或 MODE=stub 先跑替身。" >&2
            exit 2
        fi
        ;;
    *)
        echo "[ERROR] MODE 只支持 auto|stub|real, 当前: $MODE" >&2
        exit 2
        ;;
esac

mkdir -p "$WORK"
echo "============================================================"
echo "[run_top_sim] FPGA_ROOT = $FPGA_ROOT"
echo "[run_top_sim] MODE      = $MODE"
[ "$MODE" = "stub" ] && echo "[run_top_sim] 注意: 算子为 tb/stubs 行为级替身 (非 RTL 实现)"
echo "[run_top_sim] WORK      = $WORK"
echo "============================================================"

# ---------------------------------------------------------------------------
# 编译 (xvlog)
# ---------------------------------------------------------------------------
COMPILE_LOG="$WORK/top_sim_compile.log"
SRC_ARGS=(-i "$RTL_COMMON" -i "$STUB_DIR")

if [ "$MODE" = "stub" ]; then
    SRC_FILES=("$STUB_DIR/mul256_pipe.v" "$STUB_DIR/fr_mul_mont.v" "$STUB_DIR/fr_addsub.v")
else
    SRC_FILES=("${COMMON_FILES[@]}")
fi

( cd "$WORK" && "$XVLOG" "${SRC_ARGS[@]}" \
    "$RTL_OP01/op01_fr_arith_top.v" \
    "${SRC_FILES[@]}" \
    "$TB_DIR/tb_op01_top.v" ) > "$COMPILE_LOG" 2>&1
rc=$?
if [ $rc -ne 0 ]; then
    echo "[ERROR] xvlog 编译失败, 日志: $COMPILE_LOG" >&2
    tail -40 "$COMPILE_LOG" >&2
    exit $rc
fi
echo "[run_top_sim] xvlog OK"

# ---------------------------------------------------------------------------
# 精化 (xelab)
# ---------------------------------------------------------------------------
( cd "$WORK" && "$XELAB" tb_op01_top -s top_sim_snap -debug typical ) > "$WORK/top_sim_elab.log" 2>&1
rc=$?
if [ $rc -ne 0 ]; then
    echo "[ERROR] xelab 精化失败, 日志: $WORK/top_sim_elab.log" >&2
    tail -40 "$WORK/top_sim_elab.log" >&2
    exit $rc
fi
echo "[run_top_sim] xelab OK"

# ---------------------------------------------------------------------------
# 仿真 (xsim)
# ---------------------------------------------------------------------------
RUN_LOG="$WORK/top_sim_run.log"
PLUSARGS=(--testplusarg "VECTORS=$VECTORS")
if [ "${WAVES:-0}" = "1" ]; then
    PLUSARGS+=(--testplusarg "WAVES=1")
fi
# 随机响应延迟模型: RAND=1 开启; SEED/RLAT/RGAP/ARGAP/AWGAP/WGAP/BGAP 可覆盖
if [ "${RAND:-0}" = "1" ]; then
    PLUSARGS+=(--testplusarg "RAND=1")
    for P in SEED RLAT RGAP ARGAP AWGAP WGAP BGAP; do
        eval "v=\${$P:-}"
        [ -n "$v" ] && PLUSARGS+=(--testplusarg "$P=$v")
    done
    echo "[run_top_sim] 随机响应模型: RAND=1 SEED=${SEED:-default} (参数见 tb 注释)"
fi

( cd "$WORK" && "$XSIM" top_sim_snap "${PLUSARGS[@]}" -R ) > "$RUN_LOG" 2>&1
rc=$?
grep -E "^\[TB|^\[OP|MISMATCH|ERROR" "$RUN_LOG" | head -60
echo "------------------------------------------------------------"
if [ $rc -ne 0 ]; then
    echo "[ERROR] xsim 异常退出 (rc=$rc), 日志: $RUN_LOG" >&2
    tail -40 "$RUN_LOG" >&2
    exit $rc
fi

if grep -q "TB_RESULT: PASS" "$RUN_LOG"; then
    echo "[run_top_sim] 仿真通过 (TB_RESULT: PASS, MODE=$MODE)"
    exit 0
else
    echo "[run_top_sim] 仿真失败 (TB_RESULT: FAIL), 完整日志: $RUN_LOG" >&2
    exit 1
fi
