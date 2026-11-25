#!/usr/bin/env bash
# M1 环境自检: 逐项打印 OK/MISSING 与下一步提示 (只读, 不改系统)
# 自动加载环境 (幂等): 未设置 XILINX_XRT 时先 source setup_env.sh
set -uo pipefail

if [ -z "${XILINX_XRT:-}" ] && [ -f /opt/xilinx/xrt/setup.sh ]; then
    # shellcheck disable=SC1091
    source /opt/xilinx/xrt/setup.sh
    export PATH="/opt/xilinx/xrt/bin:$PATH"
fi

ok=0; miss=0
chk() { # chk <描述> <命令...>
    local desc="$1"; shift
    if "$@" >/dev/null 2>&1; then
        echo "  [OK]      $desc"; ok=$((ok+1))
    else
        echo "  [MISSING] $desc"; miss=$((miss+1))
    fi
}

echo "== XRT 用户态 =="
chk "xbutil 可执行"          command -v xbutil
chk "xbmgmt 可执行"          command -v xbmgmt
chk "XILINX_XRT 已设置"      test -n "${XILINX_XRT:-}"

echo "== 内核驱动 =="
chk "xocl 模块已加载"        grep -q "^xocl " /proc/modules
chk "xclmgmt 模块已加载"     grep -q "^xclmgmt " /proc/modules

echo "== 板卡 =="
chk "user PF (01:00.1) 存在" test -d /sys/bus/pci/devices/0000:01:00.1
chk "mgmt PF (01:00.0) 存在" test -d /sys/bus/pci/devices/0000:01:00.0
if command -v xbutil >/dev/null 2>&1 && xbutil examine 2>/dev/null | grep -q "Devices present"; then
    echo "  [INFO]    $(xbutil examine 2>/dev/null | grep -A1 'Devices present' | tail -1 | sed 's/^ *//')"
fi

echo "== Platform / firmware =="
chk "platforms 目录存在"     test -d /opt/xilinx/platforms
chk "U250 platform xpfm"     find /opt/xilinx/platforms -maxdepth 2 -name "*.xpfm" -path "*u250*" 2>/dev/null | grep -q .
chk "firmware 目录 (verify 测试需要)" test -d /opt/xilinx/firmware

echo "== 工具链 =="
chk "Vivado 2024.1 settings" test -f /tools/Xilinx/Vivado/2024.1/settings64.sh
chk "Vitis 2024.1 settings"  test -f /tools/Xilinx/Vitis/2024.1/settings64.sh
chk "xsim (仿真)"            test -x /tools/Xilinx/Vivado/2024.1/bin/xsim
chk "v++ (xclbin 链接)"      test -x /tools/Xilinx/Vitis/2024.1/bin/v++

echo
echo "汇总: $ok OK, $miss MISSING"
if [ "$miss" -gt 0 ]; then
    echo "下一步: 见 fpga/env/INSTALL_NEXT.md (platform firmware 补全 + shell 刷写)"
fi
exit "$miss"
