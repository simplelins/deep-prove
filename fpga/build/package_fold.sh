#!/usr/bin/env bash
# ============================================================================
# package_fold.sh -- OP-13 RTL kernel 打包脚本 (镜像 package_op01.sh)
#
# 两阶段:
#   [1] Vivado package_xo: rtl + kernel.xml -> op13_fold.xo  (无需 platform)
#   [2] v++ -l:            op13_fold.xo -> op13_fold.xclbin
#                          (需要 U250 platform; 未安装则给出明确提示并跳过)
#
# 用法:
#   ./package_fold.sh                    # 只打 .xo; 若检出 platform 则连 .xclbin 一起构建
#   U250_PLATFORM=xilinx_u250_gen3x16_xdma_4_1_202410_1 ./package_fold.sh
#                                        # 指定 platform 直接构建 .xclbin
#   SKIP_XCLBIN=1 ./package_fold.sh      # 强制跳过 .xclbin 阶段
#   PART=xcu250-figd2104-2-e ./package_fold.sh   # 覆盖打包用 part
#
# 退出码: 0 = 至少 .xo 打包成功; 2 = 环境缺失; 非 0 其它失败
# ============================================================================
set -u

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
FPGA_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
BUILD_DIR="$SCRIPT_DIR/op13_package"

VIVADO_ROOT="${XILINX_VIVADO:-/tools/Xilinx/Vivado/2024.1}"
VITIS_ROOT="${XILINX_VITIS:-/tools/Xilinx/Vitis/2024.1}"
VIVADO="$VIVADO_ROOT/bin/vivado"
VPP="$VITIS_ROOT/bin/v++"
PLATFORMINFO="$VITIS_ROOT/bin/platforminfo"

KERNEL_NAME="op13_fold"
RTL_DIR="$FPGA_ROOT/rtl/$KERNEL_NAME"
KERNEL_XML="$RTL_DIR/$KERNEL_NAME.xml"
XO_OUT="$BUILD_DIR/$KERNEL_NAME.xo"
XCLBIN_OUT="$BUILD_DIR/$KERNEL_NAME.xclbin"

# U250 platform 占位变量: platform 安装后 export U250_PLATFORM=<名字> 即可直接执行
DEFAULT_U250_PLATFORM="xilinx_u250_gen3x16_xdma_4_1_202210_1"
U250_PLATFORM="${U250_PLATFORM:-}"
PART="${PART:-xcu250-figd2104-2-e}"
# 可选: 覆盖 kernel clock (MHz)。默认跟随 platform。
KERNEL_FREQ_MHZ="${KERNEL_FREQ_MHZ:-}"

# ---------------------------------------------------------------------------
# 环境检查
# ---------------------------------------------------------------------------
if [ ! -f "$KERNEL_XML" ]; then
    echo "[ERROR] 缺少 kernel XML: $KERNEL_XML" >&2
    exit 2
fi
if [ ! -x "$VIVADO" ]; then
    echo "[ERROR] 找不到 vivado: $VIVADO" >&2
    echo "        请安装 Vivado 2024.1 或 export XILINX_VIVADO=<Vivado 安装根目录>" >&2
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
echo "[package_fold] FPGA_ROOT   = $FPGA_ROOT"
echo "[package_fold] kernel      = $KERNEL_NAME"
echo "[package_fold] kernel.xml  = $KERNEL_XML"
echo "[package_fold] 输出        = $XO_OUT"
echo "[package_fold] part        = $PART"
echo "============================================================"

# ---------------------------------------------------------------------------
# 阶段 1: package_xo -> .xo (不依赖 platform)
# ---------------------------------------------------------------------------
echo "[package_fold] 阶段 1/2: Vivado package_xo ..."
( cd "$BUILD_DIR" && "$VIVADO" -mode batch -nojournal -nolog \
    -source "$SCRIPT_DIR/make_xo_fold.tcl" \
    -tclargs "$RTL_DIR" "$KERNEL_XML" "$XO_OUT" "$PART" ) \
    > "$BUILD_DIR/package_xo.log" 2>&1
rc=$?
if [ $rc -ne 0 ] || [ ! -f "$XO_OUT" ]; then
    echo "[ERROR] package_xo 失败 (rc=$rc), 日志: $BUILD_DIR/package_xo.log" >&2
    tail -60 "$BUILD_DIR/package_xo.log" >&2
    exit $rc
fi
echo "[package_fold] 阶段 1/2 完成: $XO_OUT ($(du -h "$XO_OUT" | cut -f1))"

# ---------------------------------------------------------------------------
# 阶段 2: v++ -l -> .xclbin (需要 platform)
# ---------------------------------------------------------------------------
if [ "${SKIP_XCLBIN:-0}" = "1" ]; then
    echo "[package_fold] SKIP_XCLBIN=1, 跳过 xclbin 链接。"
    exit 0
fi

if [ -z "$U250_PLATFORM" ]; then
    U250_PLATFORM="$DEFAULT_U250_PLATFORM"
fi

# platform 检测: platforminfo --list 能列出即视为已安装
pf_ok=0
if [ -x "$PLATFORMINFO" ]; then
    "$PLATFORMINFO" --list > "$BUILD_DIR/platforminfo_list.json" 2>/dev/null && \
        grep -q "$U250_PLATFORM" "$BUILD_DIR/platforminfo_list.json" && pf_ok=1
fi

if [ "$pf_ok" -ne 1 ]; then
    cat >&2 <<EOF
[package_fold] 提示: 未检测到 U250 platform "$U250_PLATFORM", 跳过 .xclbin 链接 (阶段 2/2)。
    .xo 已生成: $XO_OUT  (可在装好 platform 的机器上直接 v++ 链接)
    platform 安装后, 以下列方式一键构建 .xclbin:
        export U250_PLATFORM=xilinx_u250_gen3x16_xdma_4_1_202410_1
        $SCRIPT_DIR/package_fold.sh
    若平台名不同, 用: U250_PLATFORM=<platform 名> $SCRIPT_DIR/package_fold.sh
    当前已安装 platform 列表 (platforminfo):
EOF
    if [ -x "$PLATFORMINFO" ]; then
        "$PLATFORMINFO" --list 2>/dev/null | sed 's/^/        /' >&2
    else
        echo "        (platforminfo 不可用: $PLATFORMINFO)" >&2
    fi
    echo "[package_fold] 完成 (.xo only)。" >&2
    exit 0
fi

if [ ! -x "$VPP" ]; then
    echo "[ERROR] 找不到 v++: $VPP (Vitis 2024.1)" >&2
    exit 2
fi

echo "[package_fold] 阶段 2/2: v++ -l (platform=$U250_PLATFORM) ..."
FREQ_ARGS=()
if [ -n "$KERNEL_FREQ_MHZ" ]; then
    FREQ_ARGS=(--kernel_frequency "$KERNEL_FREQ_MHZ")
    echo "[package_fold] kernel_frequency = ${KERNEL_FREQ_MHZ} MHz (覆盖默认)"
fi
( cd "$BUILD_DIR" && "$VPP" -l -k "$KERNEL_NAME" \
    --platform "$U250_PLATFORM" \
    "${FREQ_ARGS[@]}" \
    --save-temps \
    -o "$XCLBIN_OUT" "$XO_OUT" ) > "$BUILD_DIR/vpp_link.log" 2>&1
rc=$?
if [ $rc -ne 0 ] || [ ! -f "$XCLBIN_OUT" ]; then
    echo "[ERROR] v++ -l 链接失败 (rc=$rc), 日志: $BUILD_DIR/vpp_link.log" >&2
    tail -60 "$BUILD_DIR/vpp_link.log" >&2
    exit $rc
fi
echo "[package_fold] 阶段 2/2 完成: $XCLBIN_OUT ($(du -h "$XCLBIN_OUT" | cut -f1))"
echo "[package_fold] 全部完成。"
exit 0
