#!/usr/bin/env bash
# ============================================================================
# package_round_emu.sh -- OP-07 round-mode kernel 的 hw_emu xclbin 构建脚本
#
# hw_emu = 在 Vivado xsim 中运行 kernel RTL 的仿真流程, 不需要板卡/xclbin 烧写:
#   [1] emconfigutil: 平台 -> emconfig.json (仿真内存/时钟模型; 运行 host 时
#       必须放在 host 进程的 CWD, XRT shim 由此取平台参数)
#   [2] v++ -l --target hw_emu: op07_round.xo -> op07_round_hw_emu.xclbin
#       (hw_emu 链接只打包 RTL 仿真模型, 不做综合/布局布线, 分钟级)
#   [3] 运行: XCL_EMULATION_MODE=hw_emu ./op_round_host <emu xclbin> <bridge_dir>
#       (XRT 检测到 XCL_EMULATION_MODE=hw_emu 后加载仿真模型并启动 xsim)
#
# 用法:
#   ./package_round_emu.sh                    # 默认 platform_patched 平台
#   PLATFORM_XPFM=<path> ./package_round_emu.sh
#   SKIP_XO=1 ./package_round_emu.sh          # 复用已有 .xo
#
# 依赖: build/op07_package/op07_round.xo (package_round.sh 产物, 含 §5c 补丁);
#       rtl/op07_round/op07_const.vh (gen_vectors_round.py 产物)
# 退出码: 0 = 成功; 2 = 环境缺失; 非 0 其它失败
# ============================================================================
set -u

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
FPGA_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
BUILD_DIR="$SCRIPT_DIR/op07_emu"

VIVADO_ROOT="${XILINX_VIVADO:-/tools/Xilinx/Vivado/2024.1}"
VITIS_ROOT="${XILINX_VITIS:-/tools/Xilinx/Vitis/2024.1}"
VPP="$VITIS_ROOT/bin/v++"
EMCONFIGUTIL="$VITIS_ROOT/bin/emconfigutil"

KERNEL_NAME="op07_round"
XO_IN="${XO_IN:-$SCRIPT_DIR/op07_package/$KERNEL_NAME.xo}"
XCLBIN_OUT="$BUILD_DIR/${KERNEL_NAME}_hw_emu.xclbin"

DEFAULT_PLATFORM_XPFM="$SCRIPT_DIR/platform_patched/xilinx_u250_gen3x16_xdma_4_1_202210_1.xpfm"
PLATFORM_XPFM="${PLATFORM_XPFM:-$DEFAULT_PLATFORM_XPFM}"

# ---------------------------------------------------------------------------
if [ ! -x "$VPP" ]; then
    echo "[ERROR] 找不到 v++: $VPP (Vitis 2024.1)" >&2
    exit 2
fi
if [ ! -x "$EMCONFIGUTIL" ]; then
    echo "[ERROR] 找不到 emconfigutil: $EMCONFIGUTIL" >&2
    exit 2
fi
if [ ! -f "$PLATFORM_XPFM" ]; then
    echo "[ERROR] 平台不存在: $PLATFORM_XPFM" >&2
    exit 2
fi
if [ "${SKIP_XO:-0}" != "1" ]; then
    if [ ! -f "$XO_IN" ]; then
        echo "[ERROR] 缺少 .xo: $XO_IN (先运行 build/package_round.sh 阶段 1)" >&2
        exit 2
    fi
fi
if [ -f "$VITIS_ROOT/settings64.sh" ]; then
    # shellcheck disable=SC1091
    . "$VITIS_ROOT/settings64.sh"
fi

mkdir -p "$BUILD_DIR"

echo "============================================================"
echo "[package_round_emu] kernel      = $KERNEL_NAME (hw_emu target)"
echo "[package_round_emu] .xo         = $XO_IN"
echo "[package_round_emu] platform    = $PLATFORM_XPFM"
echo "[package_round_emu] 输出        = $XCLBIN_OUT"
echo "============================================================"

# ---------------------------------------------------------------------------
# 阶段 1: emconfig.json (hw_emu 运行期平台模型; host 进程 CWD 必须含它)
# ---------------------------------------------------------------------------
if [ ! -f "$BUILD_DIR/emconfig.json" ]; then
    echo "[package_round_emu] 阶段 1/2: emconfigutil ..."
    ( cd "$BUILD_DIR" && "$EMCONFIGUTIL" --platform "$PLATFORM_XPFM" ) \
        > "$BUILD_DIR/emconfigutil.log" 2>&1
    rc=$?
    if [ $rc -ne 0 ] || [ ! -f "$BUILD_DIR/emconfig.json" ]; then
        echo "[ERROR] emconfigutil 失败 (rc=$rc), 日志: $BUILD_DIR/emconfigutil.log" >&2
        tail -40 "$BUILD_DIR/emconfigutil.log" >&2
        exit $rc
    fi
    echo "[package_round_emu] emconfig.json 已生成"
else
    echo "[package_round_emu] emconfig.json 已存在, 跳过"
fi

# ---------------------------------------------------------------------------
# 阶段 2: v++ hw_emu 链接
# ---------------------------------------------------------------------------
echo "[package_round_emu] 阶段 2/2: v++ -l --target hw_emu ..."
( cd "$BUILD_DIR" && "$VPP" -l --target hw_emu -k "$KERNEL_NAME" \
    --platform "$PLATFORM_XPFM" \
    --save-temps \
    -o "$XCLBIN_OUT" "$XO_IN" ) > "$BUILD_DIR/vpp_link_emu.log" 2>&1
rc=$?
if [ $rc -ne 0 ] || [ ! -f "$XCLBIN_OUT" ]; then
    echo "[ERROR] v++ hw_emu 链接失败 (rc=$rc), 日志: $BUILD_DIR/vpp_link_emu.log" >&2
    tail -60 "$BUILD_DIR/vpp_link_emu.log" >&2
    exit $rc
fi

echo "[package_round_emu] 完成: $XCLBIN_OUT ($(du -h "$XCLBIN_OUT" | cut -f1))"
echo "[package_round_emu] emconfig: $BUILD_DIR/emconfig.json"
echo "[package_round_emu] 运行方式:"
echo "    cd <bridge_dir> && XCL_EMULATION_MODE=hw_emu \\"
echo "        <FPGA>/host/op_round_host $XCLBIN_OUT <bridge_dir>"
exit 0
