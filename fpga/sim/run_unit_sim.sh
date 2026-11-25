#!/usr/bin/env bash
# run_unit_sim.sh -- OP-01 unit-level xsim runner (tb_fr_mul_mont)
#
# Usage:
#   ./run_unit_sim.sh                    # run all 5 ops (add sub mul frommont tomont)
#   ./run_unit_sim.sh mul [op2 ...]      # run a subset
#
# Flow: xvlog -sv -> xelab (snapshot tb_unit) -> xsim -R +op=<op> per op.
# Logs: sim/unit_xvlog.log, sim/unit_xelab.log, sim/unit_<op>.log
# Exit: 0 iff every requested op reports "TB_RESULT: ... -> PASS" and the
#       DUT-internal REDC invariant counter stayed 0; non-zero otherwise.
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

if [ "$#" -gt 0 ]; then
    OPS="$*"
else
    OPS="add sub mul frommont tomont"
fi

echo "=== xvlog ==="
xvlog -sv -i "$FPGA_DIR/rtl/common" \
    "$FPGA_DIR/rtl/common/mul256_pipe.v" \
    "$FPGA_DIR/rtl/common/fr_mul_mont.v" \
    "$FPGA_DIR/rtl/common/fr_addsub.v" \
    "$FPGA_DIR/rtl/op01_fr_arith/tb/tb_fr_mul_mont.v" \
    > unit_xvlog.log 2>&1
rc=$?
tail -n 20 unit_xvlog.log
if [ $rc -ne 0 ]; then
    echo "XVLOG FAILED (full log: sim/unit_xvlog.log)"
    exit 1
fi

echo "=== xelab ==="
xelab tb_fr_mul_mont -s tb_unit -debug typical > unit_xelab.log 2>&1
rc=$?
tail -n 8 unit_xelab.log
if [ $rc -ne 0 ]; then
    echo "XELAB FAILED (full log: sim/unit_xelab.log)"
    exit 1
fi

overall=0
for op in $OPS; do
    echo "=== xsim op=$op ==="
    xsim tb_unit -R -testplusarg op=$op -log "unit_${op}.log" > /dev/null 2>&1
    rc=$?
    if grep -q "TB_RESULT: .* -> PASS" "unit_${op}.log" 2>/dev/null; then
        status=PASS
    else
        status=FAIL
        overall=1
    fi
    grep -E "TB_(CFG|LAT|II|STALL|XLOW|RESULT)|FAIL\[" "unit_${op}.log" 2>/dev/null | head -n 20
    echo "op=${op} xsim_rc=${rc} status=${status}"
    echo
done

if [ $overall -eq 0 ]; then
    echo "UNIT SIM: ALL PASS"
else
    echo "UNIT SIM: FAILURES PRESENT (see sim/unit_<op>.log)"
fi
exit $overall
