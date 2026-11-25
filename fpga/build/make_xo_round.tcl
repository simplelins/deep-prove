# ============================================================================
# make_xo_round.tcl -- OP-07 round-mode 轮引擎 RTL kernel 打包 (Vivado batch)
#
# 用法 (由 build/package_round.sh 调用):
#   vivado -mode batch -source make_xo_round.tcl -tclargs \
#          <rtl 源文件目录> <kernel.xml> <输出 .xo> [part]
#
# 流程: 建工程 -> 加入 RTL -> ipx::package_project (IP-XACT) ->
#       标注 aximm/axilite 总线接口 + 时钟/复位关联 -> package_xo
# 完整镜像 make_xo_op01.tcl 的全部上板修复, 包括:
#   §3  axilite 用 interface:aximm_rtl + PROTOCOL=AXI4LITE (signal 变体不被
#       v++ BD 生成器识别)
#   §5b s_axi_control 寄存器元数据 (v++ cf2xd 要求 slave 带 xd:register)
#   §5c baseAddress resolve=user 补丁 (2026-11-18 上板调试实证): 必须在
#       ipx::save_core **之后** (save_core 用内存态重写 component.xml,
#       先补丁会被冲掉)、package_xo 之前。
# ============================================================================
if { $argc < 3 } {
    puts "ERROR: 用法: vivado -mode batch -source make_xo_round.tcl -tclargs <rtl_dir> <kernel_xml> <xo_path> \[part\]"
    exit 1
}
set rtl_dir     [lindex $::argv 0]
set kernel_xml  [lindex $::argv 1]
set xo_path     [lindex $::argv 2]
set part        [expr { $argc >= 4 ? [lindex $::argv 3] : "xcu250-figd2104-2-e" }]
set kernel_name "op07_round"
set work_dir    "./op07_kernel_pack"

puts "INFO: rtl_dir    = $rtl_dir"
puts "INFO: kernel_xml = $kernel_xml"
puts "INFO: xo_path    = $xo_path"
puts "INFO: part       = $part"

# ---------------------------------------------------------------------------
# 1) 建工程并加入 RTL 源 (fr_pkg.vh + op07_const.vh 头文件与 include 路径)
# ---------------------------------------------------------------------------
set common_dir [file normalize [file join [file dirname [file normalize $rtl_dir]] "common"]]
set pkg_vh     [file join $common_dir "fr_pkg.vh"]
if { ! [file exists $pkg_vh] } {
    puts "ERROR: 缺少常量头文件: $pkg_vh"
    exit 1
}

create_project -force kernel_pack $work_dir -part $part
add_files [list $pkg_vh]
set_property file_type {Verilog Header} [get_files fr_pkg.vh]
# op07 评估点幂常数表 (gen_vectors_round.py 生成)
set const_vh [file join $rtl_dir "op07_const.vh"]
if { ! [file exists $const_vh] } {
    puts "ERROR: 缺少 op07_const.vh: $const_vh (先跑 vectors/gen_vectors_round.py)"
    exit 1
}
add_files [list $const_vh]
set_property file_type {Verilog Header} [get_files op07_const.vh]
set_property include_dirs [list $common_dir $rtl_dir] [current_fileset]
# 算子模块 (rtl/common 中被 op07_round 使用的部分) 必须一起打包
foreach common_src {mul256_pipe.v fr_mul_mont.v fr_addsub.v op07_round.v} {
    set f [file join $common_dir $common_src]
    if { ! [file exists $f] } {
        puts "ERROR: 缺少算子模块: $f"
        exit 1
    }
    add_files [list $f]
}
add_files [glob -nocomplain [file join $rtl_dir *.v]]
update_compile_order -fileset sources_1

# ---------------------------------------------------------------------------
# 2) IP-XACT 打包
# ---------------------------------------------------------------------------
ipx::package_project -root_dir $work_dir -vendor xilinx.com -library RTLKernel \
    -taxonomy /KernelIP -import_files -set_current true -force

set core [ipx::current_core]
set_property name                 $kernel_name  $core
set_property display_name         $kernel_name  $core
set_property description          "OP-07 sumcheck round-mode engine: g(u)=Sum_m C_m*Sum_x Prod_j L_j(x,u), u=0..max_degree; ap_ctrl_hs, m_axi 256-bit" $core
set_property vendor_display_name  "Xilinx"      $core
set_property company_url          "http://www.xilinx.com" $core
# U250 (xcu250) 属 virtexuplus 家族; family token 错误会导致 v++ 链接时报
# "VLNV ... not supported for the current part"
set_property supported_families {virtexuplus Production} $core

# ---------------------------------------------------------------------------
# 3) s_axi_control (AXI4-Lite slave) 总线接口 (§3 修复: aximm_rtl 抽象)
# ---------------------------------------------------------------------------
ipx::add_bus_interface s_axi_control $core
set axi_ctrl_if [ipx::get_bus_interfaces s_axi_control -of_objects $core]
set_property abstraction_type_vlnv xilinx.com:interface:aximm_rtl:1.0 $axi_ctrl_if
set_property interface_mode slave $axi_ctrl_if
ipx::add_bus_parameter PROTOCOL $axi_ctrl_if
set_property value AXI4LITE \
    [ipx::get_bus_parameters PROTOCOL -of_objects $axi_ctrl_if]
ipx::add_bus_parameter DATA_WIDTH $axi_ctrl_if
set_property value 32 \
    [ipx::get_bus_parameters DATA_WIDTH -of_objects $axi_ctrl_if]
ipx::add_bus_parameter READ_WRITE_MODE $axi_ctrl_if
set_property value READ_WRITE \
    [ipx::get_bus_parameters READ_WRITE_MODE -of_objects $axi_ctrl_if]
foreach {logical physical} {
    AWADDR  s_axi_control_awaddr
    AWVALID s_axi_control_awvalid
    AWREADY s_axi_control_awready
    WDATA   s_axi_control_wdata
    WSTRB   s_axi_control_wstrb
    WVALID  s_axi_control_wvalid
    WREADY  s_axi_control_wready
    BRESP   s_axi_control_bresp
    BVALID  s_axi_control_bvalid
    BREADY  s_axi_control_bready
    ARADDR  s_axi_control_araddr
    ARVALID s_axi_control_arvalid
    ARREADY s_axi_control_arready
    RDATA   s_axi_control_rdata
    RRESP   s_axi_control_rresp
    RVALID  s_axi_control_rvalid
    RREADY  s_axi_control_rready
} {
    ipx::add_port_map $logical $axi_ctrl_if
    set map [ipx::get_port_maps $logical -of_objects $axi_ctrl_if]
    set_property physical_name $physical $map
    set_property logical_name  $logical  $map
}

# ---------------------------------------------------------------------------
# 4) m_axi_gmem (AXI4-Full master, 256-bit) 总线接口
# ---------------------------------------------------------------------------
ipx::add_bus_interface m_axi_gmem $core
set aximm_if [ipx::get_bus_interfaces m_axi_gmem -of_objects $core]
set_property abstraction_type_vlnv xilinx.com:interface:aximm_rtl:1.0 $aximm_if
set_property interface_mode master $aximm_if
ipx::add_bus_parameter PROTOCOL $aximm_if
set_property value AXI4 \
    [ipx::get_bus_parameters PROTOCOL -of_objects $aximm_if]
ipx::add_bus_parameter DATA_WIDTH $aximm_if
set_property value 256 \
    [ipx::get_bus_parameters DATA_WIDTH -of_objects $aximm_if]
ipx::add_bus_parameter ADDR_WIDTH $aximm_if
set_property value 64 \
    [ipx::get_bus_parameters ADDR_WIDTH -of_objects $aximm_if]
ipx::add_bus_parameter READ_WRITE_MODE $aximm_if
set_property value READ_WRITE \
    [ipx::get_bus_parameters READ_WRITE_MODE -of_objects $aximm_if]
foreach {logical physical} {
    AWADDR  m_axi_gmem_AWADDR
    AWLEN   m_axi_gmem_AWLEN
    AWSIZE  m_axi_gmem_AWSIZE
    AWBURST m_axi_gmem_AWBURST
    AWLOCK  m_axi_gmem_AWLOCK
    AWCACHE m_axi_gmem_AWCACHE
    AWPROT  m_axi_gmem_AWPROT
    AWQOS   m_axi_gmem_AWQOS
    AWVALID m_axi_gmem_AWVALID
    AWREADY m_axi_gmem_AWREADY
    WDATA   m_axi_gmem_WDATA
    WSTRB   m_axi_gmem_WSTRB
    WLAST   m_axi_gmem_WLAST
    WVALID  m_axi_gmem_WVALID
    WREADY  m_axi_gmem_WREADY
    BRESP   m_axi_gmem_BRESP
    BVALID  m_axi_gmem_BVALID
    BREADY  m_axi_gmem_BREADY
    ARADDR  m_axi_gmem_ARADDR
    ARLEN   m_axi_gmem_ARLEN
    ARSIZE  m_axi_gmem_ARSIZE
    ARBURST m_axi_gmem_ARBURST
    ARLOCK  m_axi_gmem_ARLOCK
    ARCACHE m_axi_gmem_ARCACHE
    ARPROT  m_axi_gmem_ARPROT
    ARQOS   m_axi_gmem_ARQOS
    ARVALID m_axi_gmem_ARVALID
    ARREADY m_axi_gmem_ARREADY
    RDATA   m_axi_gmem_RDATA
    RRESP   m_axi_gmem_RRESP
    RLAST   m_axi_gmem_RLAST
    RVALID  m_axi_gmem_RVALID
    RREADY  m_axi_gmem_RREADY
} {
    ipx::add_port_map $logical $aximm_if
    set map [ipx::get_port_maps $logical -of_objects $aximm_if]
    set_property physical_name $physical $map
    set_property logical_name  $logical  $map
}

# ---------------------------------------------------------------------------
# 5) ap_clk / ap_rst_n 接口与关联
# ---------------------------------------------------------------------------
ipx::add_bus_interface ap_clk $core
set clk_if [ipx::get_bus_interfaces ap_clk -of_objects $core]
set_property abstraction_type_vlnv xilinx.com:signal:clock_rtl:1.0 $clk_if
set_property interface_mode slave $clk_if
ipx::add_port_map CLK $clk_if
set clk_map [ipx::get_port_maps CLK -of_objects $clk_if]
set_property physical_name ap_clk $clk_map
set_property logical_name  CLK    $clk_map
ipx::add_bus_parameter ASSOCIATED_BUSIF $clk_if
set_property value "s_axi_control:m_axi_gmem" \
    [ipx::get_bus_parameters ASSOCIATED_BUSIF -of_objects $clk_if]
ipx::add_bus_parameter ASSOCIATED_RESET $clk_if
set_property value ap_rst_n \
    [ipx::get_bus_parameters ASSOCIATED_RESET -of_objects $clk_if]

ipx::add_bus_interface ap_rst_n $core
set rst_if [ipx::get_bus_interfaces ap_rst_n -of_objects $core]
set_property abstraction_type_vlnv xilinx.com:signal:reset_rtl:1.0 $rst_if
set_property interface_mode slave $rst_if
ipx::add_port_map RST $rst_if
set rst_map [ipx::get_port_maps RST -of_objects $rst_if]
set_property physical_name ap_rst_n $rst_map
set_property logical_name  RST      $rst_map
ipx::add_bus_parameter POLARITY $rst_if
set_property value ACTIVE_LOW \
    [ipx::get_bus_parameters POLARITY -of_objects $rst_if]

# ---------------------------------------------------------------------------
# 5b) s_axi_control 寄存器元数据 (v++ cf2xd 要求 slave 带 xd:register)
#     参考: Vivado rtl_kernel_wizard package_core_tcl.xit / UG1393 RTL kernel 模板
# ---------------------------------------------------------------------------
set mem_map    [ipx::add_memory_map -quiet "s_axi_control" $core]
set addr_block [ipx::add_address_block -quiet "reg0" $mem_map]
set_property range 4096 $addr_block
set_property width 32  $addr_block

# CTRL @0x00: ap_ctrl_hs 位域 (硬件: bit0=start bit1=done bit2=idle)
set reg [ipx::add_register -quiet "CTRL" $addr_block]
set_property description    "Control signals" $reg
set_property address_offset 0x000 $reg
set_property size           32    $reg
set f [ipx::add_field AP_START $reg]
set_property access read-write $f
set_property bit_offset 0 $f
set_property bit_width 1 $f
set_property modified_write_value modify $f
set f [ipx::add_field AP_DONE $reg]
set_property access read-only $f
set_property bit_offset 1 $f
set_property bit_width 1 $f
set_property read_action modify $f
set f [ipx::add_field AP_IDLE $reg]
set_property access read-only $f
set_property bit_offset 2 $f
set_property bit_width 1 $f
set_property read_action modify $f
set f [ipx::add_field AP_READY $reg]
set_property access read-only $f
set_property bit_offset 3 $f
set_property bit_width 1 $f
set_property read_action modify $f

# kernel 参数寄存器 (与 kernel.xml / RTL 译码一致)
foreach {arg_name arg_offset arg_bytes arg_aq} {
    sched      0x010 8 1
    tbl0       0x018 8 1
    tbl1       0x020 8 1
    tbl2       0x028 8 1
    tbl3       0x030 8 1
    tbl4       0x038 8 1
    tbl5       0x040 8 1
    tbl6       0x048 8 1
    tbl7       0x050 8 1
    n_vars     0x058 4 0
    k          0x05C 4 0
    max_degree 0x060 4 0
    num_mono   0x064 4 0
    out        0x068 8 1
} {
    set reg [ipx::add_register -quiet $arg_name $addr_block]
    set_property description    "Kernel argument '$arg_name'" $reg
    set_property address_offset $arg_offset $reg
    set_property size [expr {$arg_bytes * 8}] $reg
    if { $arg_aq == 1 } {
        set regparam [ipx::add_register_parameter -quiet {ASSOCIATED_BUSIF} $reg]
        set_property value m_axi_gmem $regparam
    }
}

set_property slave_memory_map_ref "s_axi_control" \
    [ipx::get_bus_interfaces s_axi_control -of_objects $core]
set_property sdx_kernel true $core
set_property sdx_kernel_type rtl $core

# ---------------------------------------------------------------------------
# 6) 完成打包并生成 .xo (kernel.xml 由 package_round.sh 传入, 权威寄存器映射)
# ---------------------------------------------------------------------------
puts "INFO: 寄存器数: [llength [ipx::get_registers * -of_objects $addr_block]]"
puts "INFO: 寄存器列表: [ipx::get_registers * -of_objects $addr_block]"
set_property core_revision 2 $core
ipx::create_xgui_files $core
ipx::check_integrity $core
ipx::save_core $core

# ---------------------------------------------------------------------------
# 5c 补丁代码 (必须在 save_core 之后, 见 make_xo_op01.tcl §5c 注释):
#     ipx::add_address_block 默认生成的 baseAddress 是固化偏移 (bitString,
#     无 resolve 属性), v++ BD 自动地址分配会因 "段孔径与控制主口孔径不相
#     交" 把 reg0 段排除出所有寻址路径 (BD 41-1743), 导致 xclbin 的
#     IP_LAYOUT 里 CU 没有 base_address, 驱动打开 CU context 报
#     "Invalid argument"。修复 = 把 baseAddress 标记为 user 可解析。
#     ⚠ 顺序: 必须在 ipx::save_core **之后** (save_core 用内存态重写
#     component.xml, 先补丁会被冲掉——G 的纠错, 2026-11-18)、package_xo
#     之前 (package_xo 从 ip_directory 读盘上 XML)。
# ---------------------------------------------------------------------------
set comp_xml [file join $work_dir "xilinx_com_${kernel_name}_1_0" "component.xml"]
if { ! [file exists $comp_xml] } {
    # 兼容 ipx 版本差异: component.xml 可能在 work_dir 根下 (2024.1 实测)
    set comp_xml [file join $work_dir "component.xml"]
}
if { ! [file exists $comp_xml] } {
    # 再退化为子目录搜索 (须唯一)
    set cand [glob -nocomplain [file join $work_dir * component.xml]]
    if { [llength $cand] != 1 } {
        puts "ERROR: 无法定位 component.xml (找到 [llength $cand] 个候选)"
        exit 1
    }
    set comp_xml [lindex $cand 0]
}
set fh [open $comp_xml r]; set xdata [read $fh]; close $fh
set old_ba {<spirit:baseAddress spirit:format="bitString" spirit:bitStringLength="1">0x0</spirit:baseAddress>}
set new_ba {<spirit:baseAddress spirit:format="bitString" spirit:resolve="user" spirit:bitStringLength="32">0</spirit:baseAddress>}
if { [string first $old_ba $xdata] < 0 } {
    puts "ERROR: component.xml 中未找到待修补的 baseAddress 模式 (ipx 版本变化?)"
    exit 1
}
set xdata [string map [list $old_ba $new_ba] $xdata]
set fh [open $comp_xml w]; puts -nonewline $fh $xdata; close $fh
puts "INFO: baseAddress 已修补为 resolve=user (修复 CU base_address 缺失)"

package_xo -force \
    -xo_path      $xo_path \
    -kernel_name  $kernel_name \
    -kernel_xml   $kernel_xml \
    -ip_directory $work_dir

puts "INFO: package_xo 完成: $xo_path"
exit 0
