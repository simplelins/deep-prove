#!/usr/bin/env bash
# ============================================================================
# package_m3.sh -- M3 (OP-05 MLE-MAC + OP-06 fixlow) RTL kernel 打包脚本
#
# 两个 kernel 打包进一个 xclbin (op05_op06_m3.xclbin):
#   [1] Vivado package_xo (每个 kernel 一次, 各产出一个 .xo; 无需 platform):
#         rtl/op05_mle_mac/op05_mle_mac.xml -> op05_mle_mac.xo
#         rtl/common/op06_fixlow.xml        -> op06_fixlow.xo
#   [2] v++ -l (多 -k 多 .xo 输入):
#         v++ -l -k op05_mle_mac -k op06_fixlow \
#             --platform <U250> -o op05_op06_m3.xclbin op05_mle_mac.xo op06_fixlow.xo
#
# 用法:
#   ./package_m3.sh                    # 只打 .xo; 若检出 platform 则连 .xclbin 一起构建
#   U250_PLATFORM=xilinx_u250_gen3x16_xdma_4_1_202410_1 ./package_m3.sh
#                                      # 指定 platform 直接构建 .xclbin
#   SKIP_XCLBIN=1 ./package_m3.sh      # 强制跳过 .xclbin 阶段
#   PART=xcu250-figd2104-2-e ./package_m3.sh   # 覆盖打包用 part
#
# 退出码: 0 = 至少 .xo 打包成功; 2 = 环境缺失; 非 0 其它失败
# ============================================================================
set -u

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
FPGA_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
# 产物目录: 独立于 op01_package (op01 正在 100MHz 重建, 不得共用/触碰)
BUILD_DIR="$SCRIPT_DIR/op05_op06_package"

VIVADO_ROOT="${XILINX_VIVADO:-/tools/Xilinx/Vivado/2024.1}"
VITIS_ROOT="${XILINX_VITIS:-/tools/Xilinx/Vitis/2024.1}"
VIVADO="$VIVADO_ROOT/bin/vivado"
VPP="$VITIS_ROOT/bin/v++"
PLATFORMINFO="$VITIS_ROOT/bin/platforminfo"

# kernel -> (名字, rtl 目录, kernel xml)
K05_NAME="op05_mle_mac"
K05_RTL_DIR="$FPGA_ROOT/rtl/$K05_NAME"
K05_XML="$K05_RTL_DIR/$K05_NAME.xml"
K05_XO="$BUILD_DIR/$K05_NAME.xo"

K06_NAME="op06_fixlow"
K06_RTL_DIR="$FPGA_ROOT/rtl/common"
K06_XML="$K06_RTL_DIR/$K06_NAME.xml"
K06_XO="$BUILD_DIR/$K06_NAME.xo"

XCLBIN_OUT="$BUILD_DIR/op05_op06_m3.xclbin"

# U250 platform 占位变量: platform 安装后 export U250_PLATFORM=<名字> 即可直接执行
DEFAULT_U250_PLATFORM="xilinx_u250_gen3x16_xdma_4_1_202210_1"
U250_PLATFORM="${U250_PLATFORM:-}"
PART="${PART:-xcu250-figd2104-2-e}"
# 可选: 覆盖 kernel clock (MHz)。默认跟随 platform。
# 说明: v1 算子内部是行为级乘法, 时序收敛困难时可用 KERNEL_FREQ_MHZ=10 先打通链接。
KERNEL_FREQ_MHZ="${KERNEL_FREQ_MHZ:-}"

# ---------------------------------------------------------------------------
# 环境检查
# ---------------------------------------------------------------------------
for f in "$K05_XML" "$K06_XML"; do
    if [ ! -f "$f" ]; then
        echo "[ERROR] 缺少 kernel XML: $f" >&2
        exit 2
    fi
done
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
echo "[package_m3] FPGA_ROOT   = $FPGA_ROOT"
echo "[package_m3] kernels     = $K05_NAME + $K06_NAME (单一 xclbin)"
echo "[package_m3] 输出        = $XCLBIN_OUT"
echo "[package_m3] part        = $PART"
echo "============================================================"

# ---------------------------------------------------------------------------
# 阶段 1: package_xo -> .xo (每 kernel 一次, 不依赖 platform)
# ---------------------------------------------------------------------------
echo "[package_m3] 阶段 1/2: Vivado package_xo ..."
for entry in "$K05_NAME|$K05_RTL_DIR|$K05_XML|$K05_XO" \
             "$K06_NAME|$K06_RTL_DIR|$K06_XML|$K06_XO"; do
    IFS='|' read -r kname krtl kxml kxo <<< "$entry"
    echo "[package_m3]   -> $kname ($kxml)"
    ( cd "$BUILD_DIR" && "$VIVADO" -mode batch -nojournal -nolog \
        -source "$SCRIPT_DIR/make_xo_m3.tcl" \
        -tclargs "$krtl" "$kxml" "$kxo" "$PART" ) \
        > "$BUILD_DIR/package_xo_$kname.log" 2>&1
    rc=$?
    if [ $rc -ne 0 ] || [ ! -f "$kxo" ]; then
        echo "[ERROR] package_xo 失败 ($kname, rc=$rc), 日志: $BUILD_DIR/package_xo_$kname.log" >&2
        tail -60 "$BUILD_DIR/package_xo_$kname.log" >&2
        exit $rc
    fi
    echo "[package_m3]   完成: $kxo ($(du -h "$kxo" | cut -f1))"
done

# ---------------------------------------------------------------------------
# 阶段 2: v++ -l -> .xclbin (多 kernel; 需要 platform)
# ---------------------------------------------------------------------------
if [ "${SKIP_XCLBIN:-0}" = "1" ]; then
    echo "[package_m3] SKIP_XCLBIN=1, 跳过 xclbin 链接。"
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
[package_m3] 提示: 未检测到 U250 platform "$U250_PLATFORM", 跳过 .xclbin 链接 (阶段 2/2)。
    .xo 已生成:
        $K05_XO
        $K06_XO
    platform 安装后, 以下列方式一键构建 .xclbin:
        export U250_PLATFORM=xilinx_u250_gen3x16_xdma_4_1_202410_1
        $SCRIPT_DIR/package_m3.sh
    若平台名不同, 用: U250_PLATFORM=<platform 名> $SCRIPT_DIR/package_m3.sh
    当前已安装 platform 列表 (platforminfo):
EOF
    if [ -x "$PLATFORMINFO" ]; then
        "$PLATFORMINFO" --list 2>/dev/null | sed 's/^/        /' >&2
    else
        echo "        (platforminfo 不可用: $PLATFORMINFO)" >&2
    fi
    echo "[package_m3] 完成 (.xo only)。" >&2
    exit 0
fi

if [ ! -x "$VPP" ]; then
    echo "[ERROR] 找不到 v++: $VPP (Vitis 2024.1)" >&2
    exit 2
fi

echo "[package_m3] 阶段 2/2: v++ -l (platform=$U250_PLATFORM, kernels: $K05_NAME $K06_NAME) ..."
FREQ_ARGS=()
if [ -n "$KERNEL_FREQ_MHZ" ]; then
    FREQ_ARGS=(--kernel_frequency "$KERNEL_FREQ_MHZ")
    echo "[package_m3] kernel_frequency = ${KERNEL_FREQ_MHZ} MHz (覆盖默认)"
fi
( cd "$BUILD_DIR" && "$VPP" -l \
    --platform "$U250_PLATFORM" \
    "${FREQ_ARGS[@]}" \
    --save-temps \
    -o "$XCLBIN_OUT" "$K05_XO" "$K06_XO" ) > "$BUILD_DIR/vpp_link.log" 2>&1
# 注: v++ -l 的 -k 只能指定一次 (60-1520); 多 kernel 直接省略 -k,
#     v++ 会自动链接输入 .xo 中的全部 kernel
rc=$?
if [ $rc -ne 0 ] || [ ! -f "$XCLBIN_OUT" ]; then
    echo "[ERROR] v++ -l 链接失败 (rc=$rc), 日志: $BUILD_DIR/vpp_link.log" >&2
    tail -60 "$BUILD_DIR/vpp_link.log" >&2
    exit $rc
fi
echo "[package_m3] 阶段 2/2 完成: $XCLBIN_OUT ($(du -h "$XCLBIN_OUT" | cut -f1))"
echo "[package_m3] 全部完成。"
exit 0
