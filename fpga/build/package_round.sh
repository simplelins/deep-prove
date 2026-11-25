#!/usr/bin/env bash
# ============================================================================
# package_round.sh -- OP-07 round-mode 轮引擎 RTL kernel 打包脚本
# (镜像 package_op01.sh 两阶段流程)
#
#   [1] Vivado package_xo: rtl + kernel.xml -> op07_round.xo  (无需 platform)
#   [2] v++ -l:            op07_round.xo -> op07_round.xclbin
#                          (需要 U250 platform; 未安装则给出提示并跳过)
#
# 用法:
#   ./package_round.sh
#   U250_PLATFORM=xilinx_u250_gen3x16_xdma_4_1_202410_1 ./package_round.sh
#   SKIP_XCLBIN=1 ./package_round.sh
#
# 前置: vectors/gen_vectors_round.py 已生成 rtl/op07_round/op07_const.vh。
# 退出码: 0 = 至少 .xo 打包成功; 2 = 环境缺失; 非 0 其它失败
# ============================================================================
set -u

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
FPGA_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
BUILD_DIR="$SCRIPT_DIR/op07_package"

VIVADO_ROOT="${XILINX_VIVADO:-/tools/Xilinx/Vivado/2024.1}"
VITIS_ROOT="${XILINX_VITIS:-/tools/Xilinx/Vitis/2024.1}"
VIVADO="$VIVADO_ROOT/bin/vivado"
VPP="$VITIS_ROOT/bin/v++"
PLATFORMINFO="$VITIS_ROOT/bin/platforminfo"

KERNEL_NAME="op07_round"
RTL_DIR="$FPGA_ROOT/rtl/$KERNEL_NAME"
KERNEL_XML="$RTL_DIR/$KERNEL_NAME.xml"
XO_OUT="$BUILD_DIR/$KERNEL_NAME.xo"
XCLBIN_OUT="$BUILD_DIR/$KERNEL_NAME.xclbin"

DEFAULT_U250_PLATFORM="xilinx_u250_gen3x16_xdma_4_1_202210_1"
U250_PLATFORM="${U250_PLATFORM:-}"
PART="${PART:-xcu250-figd2104-2-e}"

# ---------------------------------------------------------------------------
if [ ! -f "$KERNEL_XML" ]; then
    echo "[ERROR] 缺少 kernel XML: $KERNEL_XML" >&2
    exit 2
fi
if [ ! -f "$RTL_DIR/op07_const.vh" ]; then
    echo "[ERROR] 缺少 $RTL_DIR/op07_const.vh (先运行 python3 vectors/gen_vectors_round.py)" >&2
    exit 2
fi
if [ ! -x "$VIVADO" ]; then
    echo "[ERROR] 找不到 vivado: $VIVADO" >&2
    exit 2
fi
if [ -f "$VIVADO_ROOT/settings64.sh" ]; then
    # shellcheck disable=SC1091
    . "$VIVADO_ROOT/settings64.sh"
fi
if [ -f "$VITIS_ROOT/settings64.sh" ]; then
    # shellcheck disable=SC1091
    . "$VITIS_ROOT/settings64.sh"
fi

mkdir -p "$BUILD_DIR"

echo "============================================================"
echo "[package_round] FPGA_ROOT   = $FPGA_ROOT"
echo "[package_round] kernel      = $KERNEL_NAME"
echo "[package_round] kernel.xml  = $KERNEL_XML"
echo "[package_round] 输出        = $XO_OUT"
echo "[package_round] part        = $PART"
echo "============================================================"

echo "[package_round] 阶段 1/2: Vivado package_xo ..."
( cd "$BUILD_DIR" && "$VIVADO" -mode batch -nojournal -nolog \
    -source "$SCRIPT_DIR/make_xo_round.tcl" \
    -tclargs "$RTL_DIR" "$KERNEL_XML" "$XO_OUT" "$PART" ) \
    > "$BUILD_DIR/package_xo.log" 2>&1
rc=$?
if [ $rc -ne 0 ] || [ ! -f "$XO_OUT" ]; then
    echo "[ERROR] package_xo 失败 (rc=$rc), 日志: $BUILD_DIR/package_xo.log" >&2
    tail -60 "$BUILD_DIR/package_xo.log" >&2
    exit $rc
fi
echo "[package_round] 阶段 1/2 完成: $XO_OUT ($(du -h "$XO_OUT" | cut -f1))"
echo "[package_round] baseAddress 补丁检查 (§5c):"
CMP_XML="$BUILD_DIR/op07_kernel_pack/component.xml"
if [ ! -f "$CMP_XML" ]; then
    CMP_XML=$(find "$BUILD_DIR/op07_kernel_pack" -name component.xml 2>/dev/null | head -1)
fi
if [ -n "$CMP_XML" ] && grep -q 'spirit:resolve="user"' "$CMP_XML"; then
    echo "  §5c baseAddress resolve=user 已确认: $CMP_XML"
else
    echo "  [WARN] 未确认 §5c 补丁 (检查 package_xo.log)"
fi

# ---------------------------------------------------------------------------
if [ "${SKIP_XCLBIN:-0}" = "1" ]; then
    echo "[package_round] SKIP_XCLBIN=1, 跳过 xclbin 链接。"
    exit 0
fi

if [ -z "$U250_PLATFORM" ]; then
    U250_PLATFORM="$DEFAULT_U250_PLATFORM"
fi

pf_ok=0
if [ -x "$PLATFORMINFO" ]; then
    "$PLATFORMINFO" --list > "$BUILD_DIR/platforminfo_list.json" 2>/dev/null && \
        grep -q "$U250_PLATFORM" "$BUILD_DIR/platforminfo_list.json" && pf_ok=1
fi

if [ "$pf_ok" -ne 1 ]; then
    cat >&2 <<EOF
[package_round] 提示: 未检测到 U250 platform "$U250_PLATFORM", 跳过 .xclbin 链接 (阶段 2/2)。
    .xo 已生成: $XO_OUT  (可在装好 platform 的机器上直接 v++ 链接)
    platform 安装后: export U250_PLATFORM=<platform 名> && $SCRIPT_DIR/package_round.sh
EOF
    exit 0
fi

if [ ! -x "$VPP" ]; then
    echo "[ERROR] 找不到 v++: $VPP (Vitis 2024.1)" >&2
    exit 2
fi

echo "[package_round] 阶段 2/2: v++ -l (platform=$U250_PLATFORM) ..."
( cd "$BUILD_DIR" && "$VPP" -l -k "$KERNEL_NAME" \
    --platform "$U250_PLATFORM" \
    --save-temps \
    -o "$XCLBIN_OUT" "$XO_OUT" ) > "$BUILD_DIR/vpp_link.log" 2>&1
rc=$?
if [ $rc -ne 0 ] || [ ! -f "$XCLBIN_OUT" ]; then
    echo "[ERROR] v++ -l 链接失败 (rc=$rc), 日志: $BUILD_DIR/vpp_link.log" >&2
    tail -60 "$BUILD_DIR/vpp_link.log" >&2
    exit $rc
fi
echo "[package_round] 阶段 2/2 完成: $XCLBIN_OUT ($(du -h "$XCLBIN_OUT" | cut -f1))"
echo "[package_round] 全部完成。"
exit 0
