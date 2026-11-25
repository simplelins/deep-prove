#!/usr/bin/env bash
# run_round_sim.sh -- OP-07 round-mode 轮引擎 xsim 一键回归
#
# Usage:
#   ./run_round_sim.sh                        # 全部 14 配置 (axi+dp)
#   ./run_round_sim.sh n4_k1_d2 n8_k4_d6_m4   # 子集
#   JOBS=8 ./run_round_sim.sh                 # 并发 xsim 进程数 (默认 = CPU 核数)
#
# Flow: xvlog -sv (common + op07_round + tb) -> xelab tb_op07_round -> 并行
#       xsim -R (每运行独立 snapshot 目录, 避免 plusargs 互踩; op05 实证坑)。
# Logs: sim/round_xvlog.log, sim/round_xelab.log, sim/round_<cfg>_{axi,dp}.log
# 判分: 以日志中 "TB_RESULT: ... -> PASS" 行为准 (xsim $fatal 后 rc 仍可能 0)。
# Exit: 0 iff 每个请求配置全部 PASS; 否则非 0。
set -u
set -o pipefail

SIM_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
FPGA_DIR="$(cd "$SIM_DIR/.." && pwd)"

if [ -z "${XILINX_VIVADO:-}" ]; then
    # shellcheck disable=SC1091
    if [ -f /tools/Xilinx/Vivado/2024.1/settings64.sh ]; then
        source /tools/Xilinx/Vivado/2024.1/settings64.sh
    else
        echo "ERROR: Vivado 2024.1 not found (set XILINX_VIVADO or source settings first)" >&2
        exit 2
    fi
fi

cd "$SIM_DIR"

ALL_CFGS="n4_k1_d2 n4_k1_d6 n8_k1_d3 n4_k2_d2 n4_k2_d3 n8_k2_d6 n8_k2_d2_m2 n4_k4_d2_m2 n4_k4_d3 n8_k4_d3_m2 n4_k4_d6 n8_k4_d6 n8_k4_d6_m4 n8_k4_d2_m3"

if [ "$#" -gt 0 ]; then
    REQUEST="$*"
else
    REQUEST="$ALL_CFGS"
fi

CFGS=""
for c in $REQUEST; do
    case "$c" in
        n4_k1_d2|n4_k1_d6|n8_k1_d3|n4_k2_d2|n4_k2_d3|n8_k2_d6|n8_k2_d2_m2|\
        n4_k4_d2_m2|n4_k4_d3|n8_k4_d3_m2|n4_k4_d6|n8_k4_d6|n8_k4_d6_m4|n8_k4_d2_m3)
            CFGS="$CFGS $c" ;;
        *) echo "ERROR: unknown config '$c'" >&2; exit 2 ;;
    esac
done

# 向量存在性检查
for c in $CFGS; do
    if [ ! -f "$FPGA_DIR/vectors/op07_round/$c/round_msg.txt" ]; then
        echo "ERROR: 缺向量 $c (先: python3 vectors/gen_vectors_round.py)" >&2
        exit 2
    fi
done

echo "=== xvlog ==="
xvlog -sv -i "$FPGA_DIR/rtl/common" -i "$FPGA_DIR/rtl/op07_round" \
    "$FPGA_DIR/rtl/common/mul256_pipe.v" \
    "$FPGA_DIR/rtl/common/fr_mul_mont.v" \
    "$FPGA_DIR/rtl/common/fr_addsub.v" \
    "$FPGA_DIR/rtl/common/op07_round.v" \
    "$FPGA_DIR/rtl/op07_round/op07_round_top.v" \
    "$FPGA_DIR/rtl/op07_round/tb/tb_op07_round.v" \
    > round_xvlog.log 2>&1
rc=$?
tail -n 25 round_xvlog.log
if [ $rc -ne 0 ]; then
    echo "XVLOG FAILED (full log: sim/round_xvlog.log)"
    exit 1
fi

echo "=== xelab tb_op07_round ==="
xelab tb_op07_round -s tb_round -debug off > round_xelab.log 2>&1
rc=$?
tail -n 12 round_xelab.log
if [ $rc -ne 0 ]; then
    echo "XELAB FAILED (full log: sim/round_xelab.log)"
    exit 1
fi

# ---------------------------------------------------------------- 并行运行
JOBS="${JOBS:-$(nproc)}"
running=0
pids=""

launch_snap() {  # launch_snap <uniq_suffix> <logfile> <plusargs...>
    local uniq="$1" log="$2"; shift 2
    if [ "$running" -ge "$JOBS" ]; then
        wait -n || true
        running=$((running - 1))
    fi
    rm -rf "xsim.dir/tb_round_${uniq}"
    cp -r "xsim.dir/tb_round" "xsim.dir/tb_round_${uniq}"
    ( xsim "tb_round_${uniq}" -R -wdb "wdb_tb_round_${uniq}.wdb" \
            "$@" -log "$log" > /dev/null 2>&1 ) &
    pids="$pids $!"
    running=$((running + 1))
    echo "launched: $log"
}

echo "=== xsim (parallel, JOBS=$JOBS) ==="
for cfg in $CFGS; do
    for part in axi dp; do
        launch_snap "${cfg}_${part}" "round_${cfg}_${part}.log" \
            -testplusarg "cfg=$cfg" -testplusarg "part=$part"
    done
done

fail=0
for p in $pids; do
    wait "$p" || fail=1
done

rm -rf xsim.dir/tb_round_* wdb_tb_round_*.wdb

# ---------------------------------------------------------------- 判分
overall=0
for cfg in $CFGS; do
    npass=0
    for part in axi dp; do
        log="round_${cfg}_${part}.log"
        if grep -q "TB_RESULT: .* -> PASS" "$log" 2>/dev/null; then
            npass=$((npass + 1))
            grep -E "TB_ROUND_(AXI|DP)" "$log" | head -n 1
        else
            echo "--- $log (FAIL) ---"
            grep -E "TB_|FAIL " "$log" 2>/dev/null | head -n 6
        fi
    done
    if [ "$npass" -eq 2 ]; then status=PASS; else status=FAIL; overall=1; fi
    echo "round cfg=${cfg} status=${status} (${npass}/2 parts)"
done

if [ $overall -eq 0 ]; then
    echo "OP07 ROUND SIM: ALL PASS"
else
    echo "OP07 ROUND SIM: FAILURES PRESENT (see sim/round_*.log)"
fi
exit $overall
