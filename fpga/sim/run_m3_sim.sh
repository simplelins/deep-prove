#!/usr/bin/env bash
# run_m3_sim.sh -- M3 (OP-05 MLE-MAC / OP-06 fixlow) xsim 一键回归
#
# Usage:
#   ./run_m3_sim.sh                          # 全部: 6 组 MAC (axi+dp) + fixlow n4/n16
#   ./run_m3_sim.sh n4_k1 n16_k4 fixlow_n4   # 子集 (MAC 配置名 / fixlow_n4 / fixlow_n16)
#   JOBS=8 ./run_m3_sim.sh                   # 限制并发 xsim 进程数 (默认 = CPU 核数)
#
# 配置名:
#   MAC:    n4_k1 n4_k2 n4_k4 n16_k1 n16_k2 n16_k4
#           (每个配置拆成 AXI 全路径 + DP 直驱 II 实测 两次 xsim 运行)
#   FIXLOW: fixlow_n4 fixlow_n16 (每个一次 xsim 运行, 3 轮折叠链)
#
# Flow: xvlog -sv -> xelab (tb_m3_mac / tb_m3_fix) -> 并行 xsim -R (每运行独立
#       -wdb 避免波形库冲突; 大配置为仿真耗时大头, 并行后 wall = 最重配置)。
# Logs: sim/m3_xvlog.log, sim/m3_xelab_*.log, sim/m3_mac_<cfg>_{axi,dp}.log,
#       sim/m3_fix_<n>.log
# 判分: xsim 在 $fatal 后进程 rc 仍可能为 0 (M2 已知坑), 故以日志中的
#       "TB_RESULT: ... -> PASS" 行为准; MAC 每配置须 2 行 (axi+dp), fixlow 1 行。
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
        echo "ERROR: Vivado 2024.1 not found at /tools/Xilinx (set XILINX_VIVADO or source settings first)" >&2
        exit 2
    fi
fi

cd "$SIM_DIR"

MAC_ALL="n4_k1 n4_k2 n4_k4 n16_k1 n16_k2 n16_k4"
FIX_ALL="fixlow_n4 fixlow_n16"

if [ "$#" -gt 0 ]; then
    REQUEST="$*"
else
    REQUEST="$MAC_ALL $FIX_ALL"
fi

MAC_CFGS=""
FIX_CFGS=""
for c in $REQUEST; do
    case "$c" in
        n4_k1|n4_k2|n4_k4|n16_k1|n16_k2|n16_k4) MAC_CFGS="$MAC_CFGS $c" ;;
        fixlow_n4|fixlow_n16)                   FIX_CFGS="$FIX_CFGS $c" ;;
        *) echo "ERROR: unknown config '$c' (use: $MAC_ALL $FIX_ALL)" >&2; exit 2 ;;
    esac
done

echo "=== xvlog ==="
xvlog -sv -i "$FPGA_DIR/rtl/common" \
    "$FPGA_DIR/rtl/common/mul256_pipe.v" \
    "$FPGA_DIR/rtl/common/fr_mul_mont.v" \
    "$FPGA_DIR/rtl/common/fr_addsub.v" \
    "$FPGA_DIR/rtl/common/op06_fixlow.v" \
    "$FPGA_DIR/rtl/op05_mle_mac/op05_mle_mac_dp.v" \
    "$FPGA_DIR/rtl/op05_mle_mac/op05_mle_mac_top.v" \
    "$FPGA_DIR/rtl/op05_mle_mac/tb/tb_op05_mle_mac.v" \
    "$FPGA_DIR/rtl/op05_mle_mac/tb/tb_op06_fixlow.v" \
    > m3_xvlog.log 2>&1
rc=$?
tail -n 20 m3_xvlog.log
if [ $rc -ne 0 ]; then
    echo "XVLOG FAILED (full log: sim/m3_xvlog.log)"
    exit 1
fi

if [ -n "$MAC_CFGS" ]; then
    echo "=== xelab tb_op05_mle_mac ==="
    xelab tb_op05_mle_mac -s tb_m3_mac -debug off > m3_xelab_mac.log 2>&1
    rc=$?
    tail -n 8 m3_xelab_mac.log
    if [ $rc -ne 0 ]; then
        echo "XELAB FAILED (full log: sim/m3_xelab_mac.log)"
        exit 1
    fi
fi

if [ -n "$FIX_CFGS" ]; then
    echo "=== xelab tb_op06_fixlow ==="
    xelab tb_op06_fixlow -s tb_m3_fix -debug off > m3_xelab_fix.log 2>&1
    rc=$?
    tail -n 8 m3_xelab_fix.log
    if [ $rc -ne 0 ]; then
        echo "XELAB FAILED (full log: sim/m3_xelab_fix.log)"
        exit 1
    fi
fi

# ---------------------------------------------------------------- 并行运行
# 注: xsim -R 每次启动会在 <snapshot 目录> 下再生 xsim_script.tcl 并回读,
# 同一 snapshot 的并发运行会互相覆盖 plusargs (实测: 4 个并行 MAC 运行全部
# 拿到最后一个写入者的 cfg)。因此每个并行任务复制一份独立 snapshot 目录。
JOBS="${JOBS:-$(nproc)}"
running=0
pids=""

launch_snap() {  # launch_snap <src_snapshot> <uniq_suffix> <logfile> <plusargs...>
    local src="$1" uniq="$2" log="$3"; shift 3
    if [ "$running" -ge "$JOBS" ]; then
        wait -n || true
        running=$((running - 1))
    fi
    rm -rf "xsim.dir/${src}_${uniq}"
    cp -r "xsim.dir/${src}" "xsim.dir/${src}_${uniq}"
    ( xsim "${src}_${uniq}" -R -wdb "wdb_${src}_${uniq}.wdb" \
            "$@" -log "$log" > /dev/null 2>&1 ) &
    pids="$pids $!"
    running=$((running + 1))
    echo "launched: $log"
}

echo "=== xsim (parallel, JOBS=$JOBS) ==="
for cfg in $MAC_CFGS; do
    for part in axi dp; do
        launch_snap tb_m3_mac "${cfg}_${part}" "m3_mac_${cfg}_${part}.log" \
            -testplusarg "cfg=$cfg" -testplusarg "part=$part"
    done
done
for cfg in $FIX_CFGS; do
    n="${cfg#fixlow_n}"
    launch_snap tb_m3_fix "n${n}" "m3_fix_${n}.log" \
        -testplusarg "n=$n"
done

fail=0
for p in $pids; do
    wait "$p" || fail=1
done

rm -rf xsim.dir/tb_m3_mac_* xsim.dir/tb_m3_fix_n* wdb_tb_m3_*.wdb

# ---------------------------------------------------------------- 判分
overall=0
for cfg in $MAC_CFGS; do
    npass=0
    for part in axi dp; do
        log="m3_mac_${cfg}_${part}.log"
        if grep -q "TB_RESULT: .* -> PASS" "$log" 2>/dev/null; then
            npass=$((npass + 1))
            grep -E "TB_(MAC_AXI|MAC_DP)" "$log" | head -n 1
        else
            echo "--- $log (FAIL) ---"; grep -E "TB_|FAIL " "$log" 2>/dev/null | head -n 6
        fi
    done
    if [ "$npass" -eq 2 ]; then status=PASS; else status=FAIL; overall=1; fi
    echo "mac cfg=${cfg} status=${status} (${npass}/2 parts)"
done

for cfg in $FIX_CFGS; do
    n="${cfg#fixlow_n}"
    log="m3_fix_${n}.log"
    if grep -q "TB_RESULT: .* -> PASS" "$log" 2>/dev/null; then
        status=PASS
        grep -E "TB_(RESULT)" "$log" | head -n 1
    else
        status=FAIL; overall=1
        echo "--- $log (FAIL) ---"; grep -E "TB_|FAIL r" "$log" 2>/dev/null | head -n 8
    fi
    echo "fixlow n=${n} status=${status}"
done

# 清理波形库 (占盘大)
rm -f wdb_m3_*.wdb

if [ $overall -eq 0 ]; then
    echo "M3 SIM: ALL PASS"
else
    echo "M3 SIM: FAILURES PRESENT (see sim/m3_*.log)"
fi
exit $overall
