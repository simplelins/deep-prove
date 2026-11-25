#!/usr/bin/env bash
# synth_check.sh -- 快速综合检查 (不链接平台, 抓 MDRV/多重驱动/不可综合等早期错误)
#
# 背景: xsim 行为仿真不暴露多驱动类综合错误 (xsim 里多 always 赋值合法),
#       只有综合才报 MDRV-1。v++ -l 全流程 ~20 分钟, 本脚本独立 synth_design
#       只综合 kernel 顶层, ~2-5 分钟。
#
# 用法:
#   ./synth_check.sh rtl/op05_mle_mac/op05_mle_mac_top.v [额外源文件...]
#   多模块目录: ./synth_check.sh rtl/op01_fr_arith/op01_fr_arith_top.v rtl/common/*.v
#   时序检查 (可选): CLK_MHZ=250 ./synth_check.sh build/synth_mul256_top.v
#     -> 在端口 $CLK_PORT (默认 clk) 上 create_clock -period 1000/CLK_MHZ,
#        生成 timing_summary.txt 并打印 SYNTH_CHECK_TIMING 行 (WNS/Fmax)。
#        不设置 CLK_MHZ 时行为与旧版完全一致 (无时序约束)。
#
# 退出码: 0 = 综合通过; 1 = 综合报错 (日志在 build/synth_check/<top>/)
set -u

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
BUILD_DIR="$SCRIPT_DIR/synth_check"
VIVADO_ROOT="${XILINX_VIVADO:-/tools/Xilinx/Vivado/2024.1}"
PART="${PART:-xcu250-figd2104-2-e}"
CLK_MHZ="${CLK_MHZ:-}"
CLK_PORT="${CLK_PORT:-clk}"

if [ $# -lt 1 ]; then
    echo "usage: $0 <top.v> [more sources...]" >&2
    exit 2
fi

TOP_FILE="$1"; shift
TOP_NAME="$(basename "$TOP_FILE" .v)"

# 所有源文件路径统一转绝对路径: 脚本会在 build/synth_check/<top>/ 下执行
# vivado, 相对路径的 glob 在那里匹配不到任何文件 (glob -nocomplain 返回空表
# 导致 read_verilog 报 "File '' does not exist"), INC_DIR 也会退化。
abspath() {
    case "$1" in
        /*) echo "$1" ;;
        *)  echo "$(pwd)/$1" ;;
    esac
}
TOP_FILE="$(abspath "$TOP_FILE")"
INC_DIR="$(dirname "$TOP_FILE")"
EXTRA_FILES=()
for f in "$@"; do EXTRA_FILES+=("$(abspath "$f")"); done
# 也把 rtl/common 加进 include 与源搜索路径
FPGA_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
COMMON_DIR="$FPGA_ROOT/rtl/common"
# rtl/common/op07_round.v 依赖 rtl/op07_round/op07_const.vh 的 `define (生成文件)。
# common 目录被无条件 glob, 故只要该头存在就把其目录加进 include 路径,
# 否则任何 top 的综合都会在 read op07_round.v 时报 undefined macro (8-10157)。
OP07_INC=""
if [ -f "$FPGA_ROOT/rtl/op07_round/op07_const.vh" ]; then
    OP07_INC="$FPGA_ROOT/rtl/op07_round"
fi

if [ ! -x "$VIVADO_ROOT/bin/vivado" ]; then
    echo "[ERROR] vivado not found: $VIVADO_ROOT" >&2
    exit 2
fi

RUN_DIR="$BUILD_DIR/$TOP_NAME"
mkdir -p "$RUN_DIR"

# 额外源为空时不能往 glob 列表塞空元素 (read_verilog 会报 File '' does not exist)
if [ ${#EXTRA_FILES[@]} -gt 0 ]; then
    EXTRA_GLOB="$TOP_FILE ${EXTRA_FILES[*]}"
else
    EXTRA_GLOB="$TOP_FILE"
fi

PERIOD_NS=""
if [ -n "$CLK_MHZ" ]; then
    PERIOD_NS="$(awk "BEGIN{printf \"%.3f\", 1000.0/$CLK_MHZ}")"
fi

INC_DIRS_TCL="[list $COMMON_DIR $INC_DIR]"
if [ -n "$OP07_INC" ]; then
    INC_DIRS_TCL="[list $COMMON_DIR $INC_DIR $OP07_INC]"
fi

cat > "$RUN_DIR/synth_check.tcl" <<EOF
set_part $PART
read_verilog -sv [glob -nocomplain $FPGA_ROOT/rtl/common/*.v $EXTRA_GLOB]
read_verilog -sv [glob -nocomplain $COMMON_DIR/*.v]
read_verilog -sv [glob -nocomplain $INC_DIR/*.v]
# 顶层 \`include "fr_pkg.vh" \` 等头文件解析 (rtl/common、顶层所在目录、op07_round)
synth_design -top $TOP_NAME -part $PART -flatten_hierarchy none \
    -include_dirs $INC_DIRS_TCL
report_utilization -file $RUN_DIR/utilization.txt
if { "$CLK_MHZ" ne "" } {
    create_clock -name clk -period $PERIOD_NS [get_ports $CLK_PORT]
    report_timing_summary -file $RUN_DIR/timing_summary.txt
    set wns [get_property SLACK [get_timing_paths -setup -max_paths 1]]
    puts "SYNTH_CHECK_TIMING: target=${CLK_MHZ}MHz period=${PERIOD_NS}ns WNS=\$wns ns Fmax=[expr {1000.0/($PERIOD_NS - \$wns)}] MHz"
}
EOF

if [ -f "$VIVADO_ROOT/settings64.sh" ]; then
    # shellcheck disable=SC1091
    . "$VIVADO_ROOT/settings64.sh"
fi

echo "[synth_check] top=$TOP_NAME part=$PART -> $RUN_DIR"
( cd "$RUN_DIR" && "$VIVADO_ROOT/bin/vivado" -mode batch -nojournal -nolog \
    -source synth_check.tcl ) > "$RUN_DIR/vivado.log" 2>&1
rc=$?

if [ $rc -ne 0 ]; then
    echo "[synth_check] FAILED (rc=$rc)。关键错误:"
    grep -E "^ERROR" "$RUN_DIR/vivado.log" | head -10 >&2
    grep -E "MDRV" "$RUN_DIR/vivado.log" | head -10 >&2
    exit 1
fi
echo "[synth_check] PASS。利用率报告: $RUN_DIR/utilization.txt"
grep -A6 "Slice LUTs" "$RUN_DIR/utilization.txt" 2>/dev/null | head -8
if [ -n "$CLK_MHZ" ]; then
    grep "SYNTH_CHECK_TIMING" "$RUN_DIR/vivado.log" | tail -1
fi
exit 0
