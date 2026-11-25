#!/usr/bin/env bash
# run_fold_sim.sh -- M5 (OP-13 LogUp 分数折叠核) xsim 一键回归
#
# Usage:
#   ./run_fold_sim.sh                              # 全部: 8 配置 x {axi,dp} + 2 组 RAND axi
#   ./run_fold_sim.sh generic_h4 ilook_c4_h8 ...   # 子集 (配置名)
#   PART=axi ./run_fold_sim.sh                     # 只跑 axi 部分
#   PART=dp  ./run_fold_sim.sh                     # 只跑 dp 部分 (II 实测)
#   RAND=0   ./run_fold_sim.sh                     # 关掉附加的 RAND axi 运行
#   JOBS=8   ./run_fold_sim.sh                     # 限制并发 xsim 进程数 (默认 = CPU 核数)
#
# 配置名 (vectors/gen_vectors_fold.py 生成, half=2^k k∈{2,3}, C∈{1,4}):
#   generic_h4 generic_h8 ilook_c1_h4 ilook_c4_h4 ilook_c4_h8
#   itab_c1_h4 itab_c4_h4 itab_c4_h8
# 每个配置拆成 AXI 全路径 (寄存器配置+HBM 读写+两区回读比对; S_DONE 态连续 run)
# 和 DP 直驱 (op13_fold 流式核 II=1/延迟实测) 两次 xsim 运行。
# 另附 RAND=1 的 AXI 随机响应延迟/反压运行 (generic_h8 + ilook_c4_h8,
# 确定性种子; 复现真实 DDR 节拍, 同 tb_op01 模型)。
#
# Flow: xvlog (非 -sv, tb_op01 随机响应模型在 -sv 下 xelab 43-3209 实证不可用,
#       与 run_top_sim.sh 一致) -> xelab tb_op13_fold -> 并行 xsim -R
#       (每运行独立 snapshot 副本 + 独立 wdb, 同 run_m3_sim.sh)。
# 判分: 以日志中 "TB_RESULT: KERNEL=op13_fold ... -> PASS" 行为准
#       (xsim $fatal 后 rc 仍 0 的坑由脚本 grep 处理)。
# Exit: 0 iff 每个请求配置的每个请求 part 全 PASS; 否则非 0。
set -u
set -o pipefail

SIM_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
FPGA_DIR="$(cd "$SIM_DIR/.." && pwd)"

if [ -z "${XILINX_VIVADO:-}" ]; then
    # shellcheck disable=SC1091
    if [ -f /tools/Xilinx/Vivado/2024.1/settings64.sh ]; then
        source /tools/Xilinx/Vivado/2024.1/settings64.sh
    else
        echo "ERROR: Vivado 2024.1 not found at /tools/Xilinx (set XILINX_VIVADO or source settings first)" >&2
        exit 2
    fi
fi

cd "$SIM_DIR"

ALL_CFGS="generic_h4 generic_h8 ilook_c1_h4 ilook_c4_h4 ilook_c4_h8 itab_c1_h4 itab_c4_h4 itab_c4_h8"
RUN_PART="${PART:-both}"
RUN_RAND="${RAND:-1}"

if [ "$#" -gt 0 ]; then
    REQUEST="$*"
else
    REQUEST="$ALL_CFGS"
fi

case "$RUN_PART" in
    axi)  PARTS="axi" ;;
    dp)   PARTS="dp" ;;
    both) PARTS="axi dp" ;;
    *)    echo "ERROR: PART only supports axi|dp|both, got: $RUN_PART" >&2; exit 2 ;;
esac

CFGS=""
for c in $REQUEST; do
    case "$c" in
        generic_h4|generic_h8|ilook_c1_h4|ilook_c4_h4|ilook_c4_h8|itab_c1_h4|itab_c4_h4|itab_c4_h8)
            CFGS="$CFGS $c" ;;
        *) echo "ERROR: unknown config '$c' (use: $ALL_CFGS)" >&2; exit 2 ;;
    esac
done

echo "=== xvlog (no -sv: tb_op01-style rand model incompatible with SV elab) ==="
xvlog -i "$FPGA_DIR/rtl/common" \
    "$FPGA_DIR/rtl/common/mul256_pipe.v" \
    "$FPGA_DIR/rtl/common/fr_mul_mont.v" \
    "$FPGA_DIR/rtl/common/fr_addsub.v" \
    "$FPGA_DIR/rtl/common/op13_fold.v" \
    "$FPGA_DIR/rtl/op13_fold/op13_fold_top.v" \
    "$FPGA_DIR/rtl/op13_fold/tb/tb_op13_fold.v" \
    > fold_xvlog.log 2>&1
rc=$?
tail -n 20 fold_xvlog.log
if [ $rc -ne 0 ]; then
    echo "XVLOG FAILED (full log: sim/fold_xvlog.log)"
    exit 1
fi

echo "=== xelab tb_op13_fold ==="
xelab tb_op13_fold -s tb_fold -debug off > fold_xelab.log 2>&1
rc=$?
tail -n 8 fold_xelab.log
if [ $rc -ne 0 ]; then
    echo "XELAB FAILED (full log: sim/fold_xelab.log)"
    exit 1
fi

# ---------------------------------------------------------------- 并行运行
# 注: xsim -R 每次启动会在 snapshot 目录下再生 xsim_script.tcl 并回读,
# 同一 snapshot 的并发运行会互相覆盖 plusargs (run_m3_sim.sh 实证)。
# 因此每个并行任务复制一份独立 snapshot 目录。
JOBS="${JOBS:-$(nproc)}"
VECDIR="$FPGA_DIR/vectors/op13_fold"
running=0
pids=""

launch_snap() {  # launch_snap <uniq_suffix> <logfile> <plusargs...>
    local uniq="$1" log="$2"; shift 2
    if [ "$running" -ge "$JOBS" ]; then
        wait -n || true
        running=$((running - 1))
    fi
    rm -rf "xsim.dir/tb_fold_$uniq"
    cp -r "xsim.dir/tb_fold" "xsim.dir/tb_fold_$uniq"
    ( xsim "tb_fold_$uniq" -R -wdb "wdb_tb_fold_$uniq.wdb" \
            "$@" -log "$log" > /dev/null 2>&1 ) &
    pids="$pids $!"
    running=$((running + 1))
    echo "launched: $log"
}

for cfg in $CFGS; do
    for part in $PARTS; do
        launch_snap "${cfg}_${part}" "fold_${cfg}_${part}.log" \
            -testplusarg "cfg=$cfg" -testplusarg "part=$part" \
            -testplusarg "vecdir=$VECDIR"
    done
done

if [ "$RUN_RAND" = "1" ] && { [ "$RUN_PART" = "axi" ] || [ "$RUN_PART" = "both" ]; }; then
    launch_snap "rand_g8" "fold_rand_generic_h8.log" \
        -testplusarg "cfg=generic_h8" -testplusarg "part=axi" \
        -testplusarg "vecdir=$VECDIR" \
        -testplusarg "RAND=1" -testplusarg "SEED=20261121"
    launch_snap "rand_i48" "fold_rand_ilook_c4_h8.log" \
        -testplusarg "cfg=ilook_c4_h8" -testplusarg "part=axi" \
        -testplusarg "vecdir=$VECDIR" \
        -testplusarg "RAND=1" -testplusarg "SEED=20261121"
fi

fail=0
for p in $pids; do
    wait "$p" || fail=1
done

# ---------------------------------------------------------------- 判分
overall=$fail
pass_cnt=0
total_cnt=0
for cfg in $CFGS; do
    for part in $PARTS; do
        total_cnt=$((total_cnt + 1))
        log="fold_${cfg}_${part}.log"
        if grep -q "TB_RESULT: KERNEL=op13_fold PART=$part MODE=.* -> PASS" "$log" 2>/dev/null; then
            grep -E "TB_FOLD_(AXI|DP)" "$log" | head -n 1
            pass_cnt=$((pass_cnt + 1))
        else
            overall=1
            echo "--- $log (FAIL) ---"
            grep -E "TB_ERROR|FAIL |TB_FOLD_" "$log" 2>/dev/null | head -n 6
        fi
    done
done

if [ "$RUN_RAND" = "1" ] && { [ "$RUN_PART" = "axi" ] || [ "$RUN_PART" = "both" ]; }; then
    for cfg in generic_h8 ilook_c4_h8; do
        total_cnt=$((total_cnt + 1))
        log="fold_rand_${cfg}.log"
        if grep -q "TB_RESULT: KERNEL=op13_fold PART=axi MODE=.* -> PASS" "$log" 2>/dev/null; then
            grep -E "TB_FOLD_AXI" "$log" | head -n 1 | sed 's/^/RAND /'
            pass_cnt=$((pass_cnt + 1))
        else
            overall=1
            echo "--- $log (FAIL) ---"
            grep -E "TB_ERROR|FAIL |TB_FOLD_" "$log" 2>/dev/null | head -n 6
        fi
    done
fi

# 清理波形库 (占盘大)
rm -rf xsim.dir/tb_fold_* wdb_tb_fold_*.wdb

if [ $overall -eq 0 ]; then
    echo "M5 FOLD SIM: ALL PASS ($pass_cnt/$total_cnt runs)"
else
    echo "M5 FOLD SIM: FAILURES PRESENT ($pass_cnt/$total_cnt runs pass, see sim/fold_*.log)"
fi
exit $overall
