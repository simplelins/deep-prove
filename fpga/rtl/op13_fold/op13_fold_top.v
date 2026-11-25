// ============================================================================
// op13_fold_top.v -- OP-13 LogUp 分数折叠核 XRT RTL kernel 顶层
//
// 接口契约: fpga/docs/ARCH_OP13_M5.md §1.2 (op01 模式: ap_ctrl_hs + 单
//           m_axi_gmem 256-bit, UG1387/UG1393 RTL Kernel Flow)
// 控制协议: ap_ctrl_hs (AXI4-Lite @ s_axi_control)
// 数据端口: m_axi_gmem, AXI4-Full, 256-bit (32B = 1 个 Fr/beat)
//
// 控制寄存器映射 (AXI4-Lite, 字节偏移; 译码取窗口内低 12 位):
//   0x00       控制/状态: bit0=start, bit1=done, bit2=idle (写 bit1=0 清 done)
//   0x04/08/0C 中断相关 (预留, 接受写/读 0)
//   0x10/0x14  num_lo_addr [31:0]/[63:32]   (64-bit 字节地址, 须 32B 对齐)
//   0x18/0x1C  num_hi_addr
//   0x20/0x24  col0_lo_addr   (Generic: den_lo; Initial: D_0 低半列)
//   0x28/0x2C  col0_hi_addr   (Generic: den_hi; Initial: D_0 高半列)
//   0x30/0x34  col1_lo_addr / 0x38 col1_hi_addr   (Initial C>=2)
//   0x40/0x44  col2_lo_addr / 0x48 col2_hi_addr   (Initial C>=3)
//   0x50/0x54  col3_lo_addr / 0x58 col3_hi_addr   (Initial C>=4)
//   0x60/0x64  beta_addr        (1 个 32B 字, mont(β); Initial 模式读)
//   0x68/0x6C  alpha_pow_addr   (C 个 32B 字, mont(α^c), c=0..C-1; Initial 读)
//   0x70/0x74  out_num_addr     (输出分子表, half 个 32B 字)
//   0x78/0x7C  out_den_addr     (输出分母表, half 个 32B 字)
//   0x80       half  [31:0]     (半区长 = 2^k 元素; 输入每表 half, 输出每表 half)
//   0x84       mode  [31:0]     0=Generic 1=InitialLookup 2=InitialTable (>2 按 0)
//   0x88       C     [31:0]     分母列对数 (Initial 模式 1..4; 0 按 1, >4 钳 4;
//                                Generic 模式忽略, 核内按 1)
//
// 行为: start 后 (Initial 模式) 先读 β (1 beat) + α_pow (C beats) 头部标量,
//       再按流轮转 burst 读各输入表 (每流 half beat):
//         mode 0: num_lo/num_hi/col0_lo/col0_hi (4 流)
//         mode 1: col0..col{C-1} lo/hi (2C 流; 分子用核内常量 mont(-1))
//         mode 2: num_lo/num_hi + 2C 列流
//       数据以"同索引 lo/hi 元素组"锁步喂入 op13_fold 核 (II=1 数据通路,
//       单 m_axi 读口下元素组速率 ≈ 1/(流数), 属内存系统限制, 同 op05),
//       结果 (num'[i], den'[i]) 分别写 out_num/out_den 两区, done=1。
//       AXI burst: INCR, 32B/beat, 单 burst <= 16 beats 且按 4KB 边界切分。
//
// 实现注记 (沿袭 op01/op05/op06 板级实证):
//   * 互连送绝对地址 -> 控制译码取 [11:0] (ARCH_OP01_M2.md §5.4);
//   * S_DONE 态接受 start (连续 run 关键, §5.2), 重启路径重新锁存参数;
//   * FSM 单 always 块; 引擎寄存器只由各自 always 块响应 run_start_q 初始化
//     (避免多驱动 -> 综合 MDRV, ARCH_OP01_M2.md §5);
//   * wt_cnt 类计数器全部随 run_start_q 复位;
//   * FIFO 同步读 + 寄存一拍 (变索引数组读不进连续赋值敏感表, op05 模式);
//     写 FIFO 出队同样寄存一拍, WVALID/WREADY 握手弹出;
//   * 结果 FIFO 防溢出用入口限流 (op01 模式): 两结果 FIFO 深度 64,
//     馈入高水位 C_FEED_MAX=10; 核 num' 路径延迟 51(Generic)/87+3C 上限,
//     停止馈入后每 FIFO 最多再落入 51 个结果, 11+51 = 62 < 64。
//   * 核复位仅在 S_RUN 释放 (每 run prepass 计数/延迟线 valid 全新, op06 先例)。
// ============================================================================
`timescale 1ns / 1ps

module op13_fold_top (
    input  wire        ap_clk,
    input  wire        ap_rst_n,
    // ---------------- AXI4-Lite 控制 (s_axi_control) ----------------
    input  wire [31:0]  s_axi_control_awaddr,
    input  wire         s_axi_control_awvalid,
    output wire         s_axi_control_awready,
    input  wire [31:0]   s_axi_control_wdata,
    input  wire [3:0]    s_axi_control_wstrb,
    input  wire          s_axi_control_wvalid,
    output wire          s_axi_control_wready,
    output wire [1:0]    s_axi_control_bresp,
    output wire          s_axi_control_bvalid,
    input  wire          s_axi_control_bready,
    input  wire [31:0]   s_axi_control_araddr,
    input  wire          s_axi_control_arvalid,
    output wire          s_axi_control_arready,
    output wire [31:0]   s_axi_control_rdata,
    output wire [1:0]    s_axi_control_rresp,
    output wire          s_axi_control_rvalid,
    input  wire          s_axi_control_rready,
    // ---------------- AXI4-Full master (m_axi_gmem, 256-bit) ----------------
    output wire [63:0]  m_axi_gmem_AWADDR,
    output wire [31:0]  m_axi_gmem_AWLEN,
    output wire [2:0]   m_axi_gmem_AWSIZE,
    output wire [1:0]   m_axi_gmem_AWBURST,
    output wire [1:0]   m_axi_gmem_AWLOCK,
    output wire [3:0]   m_axi_gmem_AWCACHE,
    output wire [2:0]   m_axi_gmem_AWPROT,
    output wire [3:0]   m_axi_gmem_AWQOS,
    output wire         m_axi_gmem_AWVALID,
    input  wire         m_axi_gmem_AWREADY,
    output wire [255:0] m_axi_gmem_WDATA,
    output wire [31:0]  m_axi_gmem_WSTRB,
    output wire         m_axi_gmem_WLAST,
    output wire         m_axi_gmem_WVALID,
    input  wire         m_axi_gmem_WREADY,
    input  wire [1:0]   m_axi_gmem_BRESP,
    input  wire         m_axi_gmem_BVALID,
    output wire         m_axi_gmem_BREADY,
    output wire [63:0]  m_axi_gmem_ARADDR,
    output wire [31:0]  m_axi_gmem_ARLEN,
    output wire [2:0]   m_axi_gmem_ARSIZE,
    output wire [1:0]   m_axi_gmem_ARBURST,
    output wire [1:0]   m_axi_gmem_ARLOCK,
    output wire [3:0]   m_axi_gmem_ARCACHE,
    output wire [2:0]   m_axi_gmem_ARPROT,
    output wire [3:0]   m_axi_gmem_ARQOS,
    output wire         m_axi_gmem_ARVALID,
    input  wire         m_axi_gmem_ARREADY,
    input  wire [255:0] m_axi_gmem_RDATA,
    input  wire [1:0]   m_axi_gmem_RRESP,
    input  wire         m_axi_gmem_RLAST,
    input  wire         m_axi_gmem_RVALID,
    output wire         m_axi_gmem_RREADY
);

    // ------------------------------------------------------------------
    // 常量与流定义
    // ------------------------------------------------------------------
    localparam integer NS     = 12;              // 0..9 表流 (FIFO), 10=β, 11=α_pow
    localparam integer FIFO_D = 16;              // 每表流 FIFO 深 (= 单 burst 上限)
    localparam [7:0]  BEATS_MAX = 8'd16;
    localparam [2:0]  AXI_SIZE_32B = 3'd5;
    localparam [3:0]  NS_M1 = 4'd11;
    localparam [7:0]  C_BURST_MIN = 8'd16;       // 结果存量到 16 发整 burst

    // burst beats 计算: min(rem, BEATS_MAX, 4KB 边界内可容纳的 32B beats)
    function [7:0] calc_beats;
        input [63:0] addr;
        input [31:0] rem;
        reg [8:0] room;
        reg [8:0] r;
        begin
            room = (13'd4096 - {21'd0, addr[11:0]}) >> 5;
            if (room == 9'd0) room = 9'd1;
            r = (rem > {24'd0, BEATS_MAX}) ? {1'b0, BEATS_MAX} : rem[8:0];
            calc_beats = (r > room) ? room[7:0] : r[7:0];
        end
    endfunction

    // ------------------------------------------------------------------
    // 主 FSM 状态与参数寄存器
    // ------------------------------------------------------------------
    localparam [1:0] S_IDLE = 2'd0, S_RUN = 2'd1, S_DONE = 2'd2;
    reg  [1:0]  state;
    reg         done_q;
    reg         run_start_q;
    wire        idle_bit = (state == S_IDLE);

    reg [63:0] numlo_q, numhi_q;
    reg [63:0] col0lo_q, col0hi_q, col1lo_q, col1hi_q;
    reg [63:0] col2lo_q, col2hi_q, col3lo_q, col3hi_q;
    reg [63:0] beta_a_q, alpha_a_q;
    reg [63:0] outnum_q, outden_q;
    reg [31:0] half_q, mode_q, cc_q;

    // 运行期参数 (ctrl_start 拍锁存, run_start_q 拍起引擎可见)
    reg [31:0] half_e;
    reg [1:0]  mode_e;
    reg [2:0]  c_e;                 // 分母列对数 (mode 0 恒 1; Initial 1..4)

    // ------------------------------------------------------------------
    // AXI4-Lite slave (写: 2-phase AW/W 汇聚; 读: 2-phase AR/R)
    // ------------------------------------------------------------------
    reg         aw_full, w_full;
    reg [31:0]  aw_addr_q, w_data_q;
    reg [3:0]   w_strb_q;
    reg         bvalid_q;
    reg         ar_full;
    reg [31:0]  ar_addr_q;
    reg         rvalid_q;
    reg [31:0]  rdata_q;

    assign s_axi_control_awready = ~aw_full;
    assign s_axi_control_wready  = ~w_full;
    assign s_axi_control_bresp   = 2'b00;
    assign s_axi_control_bvalid  = bvalid_q;
    assign s_axi_control_arready = ~ar_full;
    assign s_axi_control_rresp   = 2'b00;
    assign s_axi_control_rdata   = rdata_q;
    assign s_axi_control_rvalid  = rvalid_q;

    function [31:0] masked_merge;
        input [31:0] old_v;
        input [31:0] new_v;
        input [3:0]  strb;
        begin
            masked_merge = old_v;
            if (strb[0]) masked_merge[7:0]   = new_v[7:0];
            if (strb[1]) masked_merge[15:8]  = new_v[15:8];
            if (strb[2]) masked_merge[23:16] = new_v[23:16];
            if (strb[3]) masked_merge[31:24] = new_v[31:24];
        end
    endfunction

    wire ctrl_write_commit = aw_full && w_full && !bvalid_q;
    // ap_ctrl_hs: 0x00 写 bit0=1 -> start (IDLE 与 DONE 均接受——DONE 态接受
    // start 是连续 run 的关键: XRT 每次 run 只写一次 start, 仅 IDLE 接受时
    // 第二次 run 的 start 只触发 done 清除而被丢弃——2026-11-19 板级实证,
    // ARCH_OP01_M2.md §5.2); 写 bit1=0 (bit0=0) -> 清 done 回 IDLE。
    // ⚠ 译码用窗口内低 12 位 (互连送绝对地址, 全 32 位匹配板上永不命中)。
    wire ctrl_start    = ctrl_write_commit && (aw_addr_q[11:0] == 12'h000) &&
                         w_strb_q[0] && w_data_q[0] &&
                         (state == S_IDLE || state == S_DONE);
    wire ctrl_done_clr = ctrl_write_commit && (aw_addr_q[11:0] == 12'h000) &&
                         w_strb_q[1] && !w_data_q[1];

    always @(posedge ap_clk) begin
        if (!ap_rst_n) begin
            aw_full <= 1'b0; w_full <= 1'b0; bvalid_q <= 1'b0;
            aw_addr_q <= 32'd0; w_data_q <= 32'd0; w_strb_q <= 4'd0;
            ar_full <= 1'b0; ar_addr_q <= 32'd0;
            rvalid_q <= 1'b0; rdata_q <= 32'd0;
            numlo_q <= 64'd0; numhi_q <= 64'd0;
            col0lo_q <= 64'd0; col0hi_q <= 64'd0;
            col1lo_q <= 64'd0; col1hi_q <= 64'd0;
            col2lo_q <= 64'd0; col2hi_q <= 64'd0;
            col3lo_q <= 64'd0; col3hi_q <= 64'd0;
            beta_a_q <= 64'd0; alpha_a_q <= 64'd0;
            outnum_q <= 64'd0; outden_q <= 64'd0;
            half_q <= 32'd0; mode_q <= 32'd0; cc_q <= 32'd0;
        end else begin
            if (s_axi_control_awvalid && !aw_full) begin
                aw_addr_q <= s_axi_control_awaddr;
                aw_full   <= 1'b1;
            end
            if (s_axi_control_wvalid && !w_full) begin
                w_data_q <= s_axi_control_wdata;
                w_strb_q <= s_axi_control_wstrb;
                w_full   <= 1'b1;
            end
            if (ctrl_write_commit) begin
                bvalid_q <= 1'b1;
                aw_full  <= 1'b0;
                w_full   <= 1'b0;
                case (aw_addr_q[11:0])
                    12'h000: ;
                    12'h010: numlo_q[31:0]  <= masked_merge(numlo_q[31:0],  w_data_q, w_strb_q);
                    12'h014: numlo_q[63:32] <= masked_merge(numlo_q[63:32], w_data_q, w_strb_q);
                    12'h018: numhi_q[31:0]  <= masked_merge(numhi_q[31:0],  w_data_q, w_strb_q);
                    12'h01C: numhi_q[63:32] <= masked_merge(numhi_q[63:32], w_data_q, w_strb_q);
                    12'h020: col0lo_q[31:0]  <= masked_merge(col0lo_q[31:0],  w_data_q, w_strb_q);
                    12'h024: col0lo_q[63:32] <= masked_merge(col0lo_q[63:32], w_data_q, w_strb_q);
                    12'h028: col0hi_q[31:0]  <= masked_merge(col0hi_q[31:0],  w_data_q, w_strb_q);
                    12'h02C: col0hi_q[63:32] <= masked_merge(col0hi_q[63:32], w_data_q, w_strb_q);
                    12'h030: col1lo_q[31:0]  <= masked_merge(col1lo_q[31:0],  w_data_q, w_strb_q);
                    12'h034: col1lo_q[63:32] <= masked_merge(col1lo_q[63:32], w_data_q, w_strb_q);
                    12'h038: col1hi_q[31:0]  <= masked_merge(col1hi_q[31:0],  w_data_q, w_strb_q);
                    12'h03C: col1hi_q[63:32] <= masked_merge(col1hi_q[63:32], w_data_q, w_strb_q);
                    12'h040: col2lo_q[31:0]  <= masked_merge(col2lo_q[31:0],  w_data_q, w_strb_q);
                    12'h044: col2lo_q[63:32] <= masked_merge(col2lo_q[63:32], w_data_q, w_strb_q);
                    12'h048: col2hi_q[31:0]  <= masked_merge(col2hi_q[31:0],  w_data_q, w_strb_q);
                    12'h04C: col2hi_q[63:32] <= masked_merge(col2hi_q[63:32], w_data_q, w_strb_q);
                    12'h050: col3lo_q[31:0]  <= masked_merge(col3lo_q[31:0],  w_data_q, w_strb_q);
                    12'h054: col3lo_q[63:32] <= masked_merge(col3lo_q[63:32], w_data_q, w_strb_q);
                    12'h058: col3hi_q[31:0]  <= masked_merge(col3hi_q[31:0],  w_data_q, w_strb_q);
                    12'h05C: col3hi_q[63:32] <= masked_merge(col3hi_q[63:32], w_data_q, w_strb_q);
                    12'h060: beta_a_q[31:0]  <= masked_merge(beta_a_q[31:0],  w_data_q, w_strb_q);
                    12'h064: beta_a_q[63:32] <= masked_merge(beta_a_q[63:32], w_data_q, w_strb_q);
                    12'h068: alpha_a_q[31:0]  <= masked_merge(alpha_a_q[31:0],  w_data_q, w_strb_q);
                    12'h06C: alpha_a_q[63:32] <= masked_merge(alpha_a_q[63:32], w_data_q, w_strb_q);
                    12'h070: outnum_q[31:0]  <= masked_merge(outnum_q[31:0],  w_data_q, w_strb_q);
                    12'h074: outnum_q[63:32] <= masked_merge(outnum_q[63:32], w_data_q, w_strb_q);
                    12'h078: outden_q[31:0]  <= masked_merge(outden_q[31:0],  w_data_q, w_strb_q);
                    12'h07C: outden_q[63:32] <= masked_merge(outden_q[63:32], w_data_q, w_strb_q);
                    12'h080: half_q <= masked_merge(half_q, w_data_q, w_strb_q);
                    12'h084: mode_q <= masked_merge(mode_q, w_data_q, w_strb_q);
                    12'h088: cc_q   <= masked_merge(cc_q,   w_data_q, w_strb_q);
                    default: ;
                endcase
            end else if (bvalid_q && s_axi_control_bready) begin
                bvalid_q <= 1'b0;
            end
            if (s_axi_control_arvalid && !ar_full) begin
                ar_addr_q <= s_axi_control_araddr;
                ar_full   <= 1'b1;
            end
            if (ar_full && !rvalid_q) begin
                rvalid_q <= 1'b1;
                ar_full  <= 1'b0;
                case (ar_addr_q[11:0])
                    12'h000: rdata_q <= {28'd0, idle_bit, done_q, 1'b0};
                    12'h010: rdata_q <= numlo_q[31:0];
                    12'h014: rdata_q <= numlo_q[63:32];
                    12'h018: rdata_q <= numhi_q[31:0];
                    12'h01C: rdata_q <= numhi_q[63:32];
                    12'h020: rdata_q <= col0lo_q[31:0];
                    12'h024: rdata_q <= col0lo_q[63:32];
                    12'h028: rdata_q <= col0hi_q[31:0];
                    12'h02C: rdata_q <= col0hi_q[63:32];
                    12'h030: rdata_q <= col1lo_q[31:0];
                    12'h034: rdata_q <= col1lo_q[63:32];
                    12'h038: rdata_q <= col1hi_q[31:0];
                    12'h03C: rdata_q <= col1hi_q[63:32];
                    12'h040: rdata_q <= col2lo_q[31:0];
                    12'h044: rdata_q <= col2lo_q[63:32];
                    12'h048: rdata_q <= col2hi_q[31:0];
                    12'h04C: rdata_q <= col2hi_q[63:32];
                    12'h050: rdata_q <= col3lo_q[31:0];
                    12'h054: rdata_q <= col3lo_q[63:32];
                    12'h058: rdata_q <= col3hi_q[31:0];
                    12'h05C: rdata_q <= col3hi_q[63:32];
                    12'h060: rdata_q <= beta_a_q[31:0];
                    12'h064: rdata_q <= beta_a_q[63:32];
                    12'h068: rdata_q <= alpha_a_q[31:0];
                    12'h06C: rdata_q <= alpha_a_q[63:32];
                    12'h070: rdata_q <= outnum_q[31:0];
                    12'h074: rdata_q <= outnum_q[63:32];
                    12'h078: rdata_q <= outden_q[31:0];
                    12'h07C: rdata_q <= outden_q[63:32];
                    12'h080: rdata_q <= half_q;
                    12'h084: rdata_q <= mode_q;
                    12'h088: rdata_q <= cc_q;
                    default: rdata_q <= 32'd0;
                endcase
            end else if (rvalid_q && s_axi_control_rready) begin
                rvalid_q <= 1'b0;
            end
        end
    end

    // ------------------------------------------------------------------
    // 每表流 FIFO (深度 16; β/α 头部流走寄存器直捕, 无 FIFO)
    // ------------------------------------------------------------------
    // 10 条表流 FIFO (0..9); β/α 头部流 (10/11) 走寄存器直捕, 无 FIFO
    reg [255:0] fifo_q [0:10*FIFO_D-1];
    reg [4:0]   fifo_wp [0:9];
    reg [4:0]   fifo_rp [0:9];

    wire [4:0] fc0  = fifo_wp[0]  - fifo_rp[0];
    wire [4:0] fc1  = fifo_wp[1]  - fifo_rp[1];
    wire [4:0] fc2  = fifo_wp[2]  - fifo_rp[2];
    wire [4:0] fc3  = fifo_wp[3]  - fifo_rp[3];
    wire [4:0] fc4  = fifo_wp[4]  - fifo_rp[4];
    wire [4:0] fc5  = fifo_wp[5]  - fifo_rp[5];
    wire [4:0] fc6  = fifo_wp[6]  - fifo_rp[6];
    wire [4:0] fc7  = fifo_wp[7]  - fifo_rp[7];
    wire [4:0] fc8  = fifo_wp[8]  - fifo_rp[8];
    wire [4:0] fc9  = fifo_wp[9]  - fifo_rp[9];

    wire full0  = (fc0 == 5'd16);
    wire full1  = (fc1 == 5'd16);
    wire full2  = (fc2 == 5'd16);
    wire full3  = (fc3 == 5'd16);
    wire full4  = (fc4 == 5'd16);
    wire full5  = (fc5 == 5'd16);
    wire full6  = (fc6 == 5'd16);
    wire full7  = (fc7 == 5'd16);
    wire full8  = (fc8 == 5'd16);
    wire full9  = (fc9 == 5'd16);
    wire empty0 = (fc0 == 5'd0);
    wire empty1 = (fc1 == 5'd0);
    wire empty2 = (fc2 == 5'd0);
    wire empty3 = (fc3 == 5'd0);
    wire empty4 = (fc4 == 5'd0);
    wire empty5 = (fc5 == 5'd0);
    wire empty6 = (fc6 == 5'd0);
    wire empty7 = (fc7 == 5'd0);
    wire empty8 = (fc8 == 5'd0);
    wire empty9 = (fc9 == 5'd0);

    // bit 10/11 (β/α 寄存器流) 恒非满/非空判断由 rem 控制
    wire [11:0] fifo_full_v  = {2'b00, full9, full8, full7, full6, full5,
                                full4, full3, full2, full1, full0};
    wire [11:0] fifo_empty_v = {2'b00, empty9, empty8, empty7, empty6, empty5,
                                empty4, empty3, empty2, empty1, empty0};

    // ------------------------------------------------------------------
    // 读引擎 (单 AR/R 通道, 12 流轮转 burst; rd_rr 复位到 10 -> 头部优先)
    // ------------------------------------------------------------------
    localparam [1:0] RD_IDLE = 2'd0, RD_AR = 2'd1, RD_DATA = 2'd2;
    reg [1:0]  rd_state;
    reg [3:0]  rd_tag;
    reg [63:0] rd_addr;
    reg [7:0]  rd_len;
    reg [7:0]  rd_cnt;
    reg [3:0]  rd_rr;

    reg [63:0]      st_next [0:NS-1];
    reg [NS*32-1:0] st_rem_v;

    reg [3:0] pick_idx;
    reg       pick_found;
    integer   pi_;
    integer   idx_;
    always @(*) begin
        pick_found = 1'b0;
        pick_idx   = 4'd0;
        for (pi_ = 0; pi_ < NS; pi_ = pi_ + 1) begin
            idx_ = rd_rr + pi_;
            if (idx_ >= NS) idx_ = idx_ - NS;
            if (!pick_found && (st_rem_v[idx_*32 +: 32] != 32'd0)
                            && !fifo_full_v[idx_]) begin
                pick_found = 1'b1;
                pick_idx   = idx_[3:0];
            end
        end
    end

    assign m_axi_gmem_ARVALID = (rd_state == RD_AR);
    assign m_axi_gmem_ARADDR  = rd_addr;
    assign m_axi_gmem_ARLEN   = {24'd0, rd_len};
    assign m_axi_gmem_ARSIZE  = AXI_SIZE_32B;
    assign m_axi_gmem_ARBURST = 2'b01;
    assign m_axi_gmem_ARLOCK  = 2'b00;
    assign m_axi_gmem_ARCACHE = 4'b0011;
    assign m_axi_gmem_ARPROT  = 3'b000;
    assign m_axi_gmem_ARQOS   = 4'd0;
    assign m_axi_gmem_RREADY  = (rd_state == RD_DATA) && !fifo_full_v[rd_tag];

    wire rd_ar_fire = m_axi_gmem_ARVALID && m_axi_gmem_ARREADY;
    wire rd_r_fire  = m_axi_gmem_RVALID  && m_axi_gmem_RREADY;
    wire rd_last    = rd_r_fire && (rd_cnt == rd_len) && m_axi_gmem_RLAST;

    // ------------------------------------------------------------------
    // 头部标量捕获 (β 1 beat @tag10; α_pow C beats @tag11) 与 hdr_done
    // ------------------------------------------------------------------
    reg [255:0] beta_q;
    reg [1023:0] alpha_q;
    reg         beta_got;
    reg [2:0]   alpha_got;
    reg         hdr_done_q;
    wire hdr_complete = beta_got && ({5'd0, alpha_got} == {2'd0, c_e});

    // ------------------------------------------------------------------
    // 元素组弹出门控: 所有活跃流同拍非空 + 结果 FIFO 有余量 + 核可消费
    // ------------------------------------------------------------------
    wire num_ok  = (mode_e == 2'd1) || (!empty0 && !empty1);
    wire cols_ok = !empty2 && !empty3
                && ((c_e >= 3'd2) ? (!empty4 && !empty5) : 1'b1)
                && ((c_e >= 3'd3) ? (!empty6 && !empty7) : 1'b1)
                && ((c_e >= 3'd4) ? (!empty8 && !empty9) : 1'b1);

    // ------------------------------------------------------------------
    // 结果 FIFO (深度 64 × 2) — 入口限流: C_FEED_MAX=10, 核 num' 路径延迟
    // 51(Generic)/87(Initial C=4 上限) 拍 -> 11 + 51 = 62 < 64
    // ------------------------------------------------------------------
    localparam [6:0] C_FEED_MAX = 7'd10;
    reg [255:0] n_q [0:63];
    reg [255:0] d_q [0:63];
    reg [6:0]   n_wp, n_rp, d_wp, d_rp;
    wire [6:0]  n_cnt = n_wp - n_rp;
    wire [6:0]  d_cnt = d_wp - d_rp;
    wire        n_full = (n_cnt == 7'd64);
    wire        d_full = (d_cnt == 7'd64);
    wire        res_room = (n_cnt <= C_FEED_MAX) && (d_cnt <= C_FEED_MAX);

    // 写 FIFO 队头组合读 (op01 模式: pop 与读同拍, WDATA 恒为当前队头;
    // 寄存一拍版实测会滞后 pop 一拍 -> 首 beat 重复/末 beat 丢失)
    wire [255:0] n_rdata = n_q[n_rp[5:0]];
    wire [255:0] d_rdata = d_q[d_rp[5:0]];
    reg         dp_pop_r;

    // FIFO 同步读寄存 (op05 模式: 变索引数组读在时钟块内; 须在核例化前声明,
    // 否则端口连接处被隐式声明成 1-bit wire)
    reg [255:0] rd0_r, rd1_r, rd2_r, rd3_r, rd4_r, rd5_r, rd6_r, rd7_r, rd8_r, rd9_r;

    // ------------------------------------------------------------------
    // 数据通路核 (MUL_LAT/AS_LAT 默认与单元 tb 一致; 每 run 复位)
    // ------------------------------------------------------------------
    wire        core_s_ready;
    wire        core_m_num_valid;
    wire [255:0] core_m_num_data;
    wire        core_m_den_valid;
    wire [255:0] core_m_den_data;

    wire core_rst_n = ap_rst_n && (state == S_RUN);

    wire dp_pop = num_ok && cols_ok && res_room && core_s_ready;

    op13_fold #(
        .MUL_LAT (24),
        .AS_LAT  (3),
        .C_MAX   (4)
    ) u_core (
        .clk        (ap_clk),
        .rst_n      (core_rst_n),
        .mode       (mode_e),
        .c_n        (c_e),
        .hdr_v      (hdr_done_q),
        .beta_in    (beta_q),
        .alpha_in   (alpha_q),
        .s_valid    (dp_pop_r),
        .s_ready    (core_s_ready),
        .s_num_lo   (rd0_r),
        .s_num_hi   (rd1_r),
        .s_dcol     ({rd9_r, rd8_r, rd7_r, rd6_r, rd5_r, rd4_r, rd3_r, rd2_r}),
        .m_num_valid (core_m_num_valid),
        .m_num_ready (1'b1),
        .m_num_data  (core_m_num_data),
        .m_den_valid (core_m_den_valid),
        .m_den_ready (1'b1),
        .m_den_data  (core_m_den_data)
    );

    wire res_fire_n = core_m_num_valid && !n_full;
    wire res_fire_d = core_m_den_valid && !d_full;
    reg [31:0] results_seen_n;
    reg [31:0] results_seen_d;
    wire n_done = (results_seen_n == half_e);
    wire d_done = (results_seen_d == half_e);

    // ------------------------------------------------------------------
    // 读引擎时序 + FIFO 指针 + 头部捕获 + 同步读寄存
    // ------------------------------------------------------------------
    integer fi;
    always @(posedge ap_clk) begin
        if (!ap_rst_n) begin
            rd_state <= RD_IDLE; rd_tag <= 4'd0;
            rd_addr <= 64'd0; rd_len <= 8'd0; rd_cnt <= 8'd0;
            rd_rr   <= 4'd10;
            beta_q <= 256'd0; alpha_q <= 1024'd0;
            beta_got <= 1'b0; alpha_got <= 3'd0; hdr_done_q <= 1'b0;
            rd0_r <= 256'd0; rd1_r <= 256'd0; rd2_r <= 256'd0; rd3_r <= 256'd0;
            rd4_r <= 256'd0; rd5_r <= 256'd0; rd6_r <= 256'd0; rd7_r <= 256'd0;
            rd8_r <= 256'd0; rd9_r <= 256'd0;
            dp_pop_r <= 1'b0;
            for (fi = 0; fi < 10; fi = fi + 1) begin
                fifo_wp[fi] <= 5'd0;
                fifo_rp[fi] <= 5'd0;
            end
            st_next[0] <= 64'd0; st_next[1] <= 64'd0; st_next[2] <= 64'd0;
            st_next[3] <= 64'd0; st_next[4] <= 64'd0; st_next[5] <= 64'd0;
            st_next[6] <= 64'd0; st_next[7] <= 64'd0; st_next[8] <= 64'd0;
            st_next[9] <= 64'd0; st_next[10] <= 64'd0; st_next[11] <= 64'd0;
            st_rem_v <= {NS*32{1'b0}};
        end else if (run_start_q || ctrl_start) begin
            // 单周期启动脉冲: 读引擎寄存器只在本块初始化 (避免多驱动)。
            // st_next/st_rem_v 运行时由本块 RD_AR 递减, 初始化只能在本块。
            // half_e/mode_e/c_e 由主 FSM 在 ctrl_start 拍写入, 此拍已生效。
            // ⚠ ctrl_start 拍也必须初始化 (2026-11-21 板级+sim 实证): 重启路径
            //   (S_DONE-start / done_clr->S_IDLE->start) 下 run 1 的 hdr_done_q/
            //   beta_got/alpha_got 残留为 1; 若只在 run_start_q 拍清, core 在
            //   S_RUN 首拍 (run_start_q 拍) 已出复位且 hdr_v 仍残留 1 ->
            //   prepass 误馈一拍: pre_cnt=1 而 u_pre 在次拍随 hdr_done 清零被
            //   复位冲掉在途节拍 -> pre_cnt(1) 不< c_e -> 永不再馈 ->
            //   prepass_done 永不置位 -> s_ready=0 -> 第二次 mode!=0 run 永久
            //   S_RUN (板上 CTRL=0x0 卡死, mp34 seqB/C; sim +RESTART 复现)。
            //   mode=0 无 prepass (is_init=0) 故不受影响 (mp29/mp30 实证)。
            //   在 ctrl_start 拍 (S_RUN 进入前一拍) 先清 hdr_done_q/beta_got/
            //   alpha_got, 则 core 出复位首拍 hdr_v=0, 无误馈; run_start_q 拍
            //   的再次初始化幂等 (此时 half_e/mode_e/c_e 已更新, st_rem_v 修正)。
            rd_state <= RD_IDLE; rd_tag <= 4'd0;
            rd_addr <= 64'd0; rd_len <= 8'd0; rd_cnt <= 8'd0;
            rd_rr   <= 4'd10;                       // 头部流 (10/11) 优先调度
            beta_q <= 256'd0; alpha_q <= 1024'd0;
            beta_got <= 1'b0; alpha_got <= 3'd0; hdr_done_q <= 1'b0;
            rd0_r <= 256'd0; rd1_r <= 256'd0; rd2_r <= 256'd0; rd3_r <= 256'd0;
            rd4_r <= 256'd0; rd5_r <= 256'd0; rd6_r <= 256'd0; rd7_r <= 256'd0;
            rd8_r <= 256'd0; rd9_r <= 256'd0;
            dp_pop_r <= 1'b0;
            for (fi = 0; fi < 10; fi = fi + 1) begin
                fifo_wp[fi] <= 5'd0;
                fifo_rp[fi] <= 5'd0;
            end
            st_next[0]  <= numlo_q;
            st_next[1]  <= numhi_q;
            st_next[2]  <= col0lo_q;
            st_next[3]  <= col0hi_q;
            st_next[4]  <= col1lo_q;
            st_next[5]  <= col1hi_q;
            st_next[6]  <= col2lo_q;
            st_next[7]  <= col2hi_q;
            st_next[8]  <= col3lo_q;
            st_next[9]  <= col3hi_q;
            st_next[10] <= beta_a_q;
            st_next[11] <= alpha_a_q;
            st_rem_v[0*32 +: 32]   <= (mode_e != 2'd1) ? half_e : 32'd0;
            st_rem_v[1*32 +: 32]   <= (mode_e != 2'd1) ? half_e : 32'd0;
            st_rem_v[2*32 +: 32]   <= (c_e >= 3'd1) ? half_e : 32'd0;
            st_rem_v[3*32 +: 32]   <= (c_e >= 3'd1) ? half_e : 32'd0;
            st_rem_v[4*32 +: 32]   <= (c_e >= 3'd2) ? half_e : 32'd0;
            st_rem_v[5*32 +: 32]   <= (c_e >= 3'd2) ? half_e : 32'd0;
            st_rem_v[6*32 +: 32]   <= (c_e >= 3'd3) ? half_e : 32'd0;
            st_rem_v[7*32 +: 32]   <= (c_e >= 3'd3) ? half_e : 32'd0;
            st_rem_v[8*32 +: 32]   <= (c_e >= 3'd4) ? half_e : 32'd0;
            st_rem_v[9*32 +: 32]   <= (c_e >= 3'd4) ? half_e : 32'd0;
            st_rem_v[10*32 +: 32]  <= (mode_e != 2'd0) ? 32'd1 : 32'd0;
            st_rem_v[11*32 +: 32]  <= (mode_e != 2'd0) ? {29'd0, c_e} : 32'd0;
        end else begin
            // FIFO 同步读队头 (变索引读在时钟块内, 无敏感性风险)
            rd0_r <= fifo_q[0*FIFO_D + fifo_rp[0][3:0]];
            rd1_r <= fifo_q[1*FIFO_D + fifo_rp[1][3:0]];
            rd2_r <= fifo_q[2*FIFO_D + fifo_rp[2][3:0]];
            rd3_r <= fifo_q[3*FIFO_D + fifo_rp[3][3:0]];
            rd4_r <= fifo_q[4*FIFO_D + fifo_rp[4][3:0]];
            rd5_r <= fifo_q[5*FIFO_D + fifo_rp[5][3:0]];
            rd6_r <= fifo_q[6*FIFO_D + fifo_rp[6][3:0]];
            rd7_r <= fifo_q[7*FIFO_D + fifo_rp[7][3:0]];
            rd8_r <= fifo_q[8*FIFO_D + fifo_rp[8][3:0]];
            rd9_r <= fifo_q[9*FIFO_D + fifo_rp[9][3:0]];
            dp_pop_r <= dp_pop;
            // 头部完成 (电平): β 已捕 + α_pow 已捕满 C 拍
            hdr_done_q <= hdr_done_q || hdr_complete;

            // R beat 分发: 0..9 -> FIFO; 10 -> β; 11 -> α_pow[rd_cnt]
            // (α burst 内第 rd_cnt 拍 = 第 rd_cnt 个幂; rd_cnt 为本拍前置值)
            if (rd_r_fire) begin
                if (rd_tag <= 4'd9) begin
                    fifo_q[rd_tag*FIFO_D + fifo_wp[rd_tag][3:0]] <= m_axi_gmem_RDATA;
                    fifo_wp[rd_tag] <= fifo_wp[rd_tag] + 5'd1;
                end else if (rd_tag == 4'd10) begin
                    beta_q   <= m_axi_gmem_RDATA;
                    beta_got <= 1'b1;
                end else begin
                    alpha_q[{rd_cnt[1:0], 8'd0} +: 256] <= m_axi_gmem_RDATA;
                    alpha_got <= alpha_got + 3'd1;
                end
            end
            // 元素组弹出: 只推进活跃流
            if (dp_pop) begin
                if (mode_e != 2'd1) begin
                    fifo_rp[0] <= fifo_rp[0] + 5'd1;
                    fifo_rp[1] <= fifo_rp[1] + 5'd1;
                end
                fifo_rp[2] <= fifo_rp[2] + 5'd1;
                fifo_rp[3] <= fifo_rp[3] + 5'd1;
                if (c_e >= 3'd2) begin
                    fifo_rp[4] <= fifo_rp[4] + 5'd1;
                    fifo_rp[5] <= fifo_rp[5] + 5'd1;
                end
                if (c_e >= 3'd3) begin
                    fifo_rp[6] <= fifo_rp[6] + 5'd1;
                    fifo_rp[7] <= fifo_rp[7] + 5'd1;
                end
                if (c_e >= 3'd4) begin
                    fifo_rp[8] <= fifo_rp[8] + 5'd1;
                    fifo_rp[9] <= fifo_rp[9] + 5'd1;
                end
            end

            case (rd_state)
                RD_IDLE: begin
                    if (pick_found) begin
                        rd_tag  <= pick_idx;
                        rd_addr <= st_next[pick_idx];
                        rd_len  <= calc_beats(st_next[pick_idx],
                                              st_rem_v[pick_idx*32 +: 32]) - 8'd1;
                        rd_cnt  <= 8'd0;
                        rd_state <= RD_AR;
                    end
                end
                RD_AR: begin
                    if (rd_ar_fire) begin
                        st_next[rd_tag] <= st_next[rd_tag] + {56'd0, rd_len, 5'd0} + 64'd32;
                        st_rem_v[rd_tag*32 +: 32] <= st_rem_v[rd_tag*32 +: 32]
                                                     - {24'd0, rd_len} - 32'd1;
                        rd_state <= RD_DATA;
                    end
                end
                RD_DATA: begin
                    if (rd_r_fire) rd_cnt <= rd_cnt + 8'd1;
                    if (rd_last) begin
                        rd_cnt   <= 8'd0;
                        rd_rr    <= (rd_tag == NS_M1) ? 4'd0 : (rd_tag + 4'd1);
                        rd_state <= RD_IDLE;
                    end
                end
                default: rd_state <= RD_IDLE;
            endcase
        end
    end

    // ------------------------------------------------------------------
    // 写引擎 (双结果 FIFO -> 两输出区 burst; 4KB 边界切分同 op01)
    // ------------------------------------------------------------------
    localparam [1:0] WT_IDLE = 2'd0, WT_AW = 2'd1, WT_W = 2'd2, WT_B = 2'd3;
    reg [1:0]  wt_state;
    reg        wt_tag;               // 0 = num 区, 1 = den 区
    reg        wt_pref;              // 双区就绪时的轮转偏好
    reg [63:0] n_next, d_next;
    reg [31:0] n_rem,  d_rem;
    reg [7:0]  wt_len, wt_cnt;

    wire [31:0] n_stock = ({25'd0, n_cnt} < n_rem) ? {25'd0, n_cnt} : n_rem;
    wire [31:0] d_stock = ({25'd0, d_cnt} < d_rem) ? {25'd0, d_cnt} : d_rem;
    wire        n_go = (n_stock >= {24'd0, C_BURST_MIN}) || (n_done && (n_cnt != 7'd0));
    wire        d_go = (d_stock >= {24'd0, C_BURST_MIN}) || (d_done && (d_cnt != 7'd0));
    wire        pick_n = n_go && (!d_go ||  wt_pref);
    wire        pick_d = d_go && (!n_go || !wt_pref);
    wire        pick_w = pick_n || pick_d;
    wire [63:0] pick_waddr = pick_n ? n_next : d_next;
    wire [31:0] pick_wrem  = pick_n ? n_stock : d_stock;
    wire [7:0]  wt_next_len = calc_beats(pick_waddr, pick_wrem) - 8'd1;

    assign m_axi_gmem_AWVALID = (wt_state == WT_AW);
    assign m_axi_gmem_AWADDR  = (wt_tag == 1'b0) ? n_next : d_next;
    assign m_axi_gmem_AWLEN   = {24'd0, wt_len};
    assign m_axi_gmem_AWSIZE  = AXI_SIZE_32B;
    assign m_axi_gmem_AWBURST = 2'b01;
    assign m_axi_gmem_AWLOCK  = 2'b00;
    assign m_axi_gmem_AWCACHE = 4'b0011;
    assign m_axi_gmem_AWPROT  = 3'b000;
    assign m_axi_gmem_AWQOS   = 4'd0;
    assign m_axi_gmem_WDATA   = (wt_tag == 1'b0) ? n_rdata : d_rdata;
    assign m_axi_gmem_WSTRB   = 32'hFFFF_FFFF;
    assign m_axi_gmem_WLAST   = (wt_state == WT_W) && (wt_cnt == 8'd1);
    assign m_axi_gmem_WVALID  = (wt_state == WT_W);
    assign m_axi_gmem_BREADY  = (wt_state == WT_B);

    wire wt_aw_fire = m_axi_gmem_AWVALID && m_axi_gmem_AWREADY;
    wire wt_w_fire  = m_axi_gmem_WVALID  && m_axi_gmem_WREADY;
    wire wt_b_fire  = m_axi_gmem_BVALID  && m_axi_gmem_BREADY;

    always @(posedge ap_clk) begin
        if (!ap_rst_n) begin
            wt_state <= WT_IDLE; wt_tag <= 1'b0; wt_pref <= 1'b0;
            n_next <= 64'd0; d_next <= 64'd0;
            n_rem <= 32'd0;  d_rem <= 32'd0;
            wt_len <= 8'd0; wt_cnt <= 8'd0;
            n_wp <= 7'd0; n_rp <= 7'd0; d_wp <= 7'd0; d_rp <= 7'd0;
            results_seen_n <= 32'd0; results_seen_d <= 32'd0;
        end else if (run_start_q || ctrl_start) begin
            // 单周期启动脉冲: 写引擎寄存器只在本块初始化 (避免多驱动);
            // wt_cnt/wt_len/wt_tag 等计数器全部随 run 复位 (G/H 教训)。
            // ⚠ ctrl_start 拍同读引擎一并初始化 (stale hdr_v 误馈防护, 见上)。
            //   本拍 half_e 尚为上一 run 值, n_rem/d_rem 短暂偏差由 run_start_q
            //   拍的幂等再初始化修正 (两拍内引擎均在 init 分支, 不发起任何
            //   AXI 事务)。
            wt_state <= WT_IDLE; wt_tag <= 1'b0; wt_pref <= 1'b0;
            n_next <= outnum_q; d_next <= outden_q;
            n_rem <= half_e;    d_rem <= half_e;
            wt_len <= 8'd0; wt_cnt <= 8'd0;
            n_wp <= 7'd0; n_rp <= 7'd0; d_wp <= 7'd0; d_rp <= 7'd0;
            results_seen_n <= 32'd0; results_seen_d <= 32'd0;
        end else begin
            // 结果 FIFO: 入队 (核无停顿, 入口限流保证 !full) + 出队寄存
            if (res_fire_n) begin
                n_q[n_wp[5:0]] <= core_m_num_data;
                n_wp <= n_wp + 7'd1;
                results_seen_n <= results_seen_n + 32'd1;
            end
            if (res_fire_d) begin
                d_q[d_wp[5:0]] <= core_m_den_data;
                d_wp <= d_wp + 7'd1;
                results_seen_d <= results_seen_d + 32'd1;
            end
            if (wt_w_fire) begin
                if (wt_tag == 1'b0) n_rp <= n_rp + 7'd1;
                else                d_rp <= d_rp + 7'd1;
            end

            case (wt_state)
                WT_IDLE: begin
                    if (pick_w) begin
                        // pick_n/pick_d 互斥且恰一为真; tag: 0=num 区, 1=den 区
                        // ⚠ 不可写 wt_tag <= pick_n (仅 den 侧就绪时 pick_n=0 ->
                        //    tag 错标成 num, 弹错 FIFO + rem 下溢, 2026-11-21 实证)
                        wt_tag   <= (pick_n ? 1'b0 : 1'b1);
                        wt_len   <= wt_next_len;
                        wt_state <= WT_AW;
                    end
                end
                WT_AW: begin
                    if (wt_aw_fire) begin
                        if (wt_tag == 1'b0) begin
                            n_next <= n_next + {51'd0, wt_len, 5'd0} + 64'd32;
                            n_rem  <= n_rem  - {24'd0, wt_len} - 32'd1;
                        end else begin
                            d_next <= d_next + {51'd0, wt_len, 5'd0} + 64'd32;
                            d_rem  <= d_rem  - {24'd0, wt_len} - 32'd1;
                        end
                        wt_cnt   <= wt_len + 8'd1;
                        wt_state <= WT_W;
                    end
                end
                WT_W: begin
                    if (wt_w_fire) begin
                        wt_cnt <= wt_cnt - 8'd1;
                        if (wt_cnt == 8'd1) wt_state <= WT_B;
                    end
                end
                WT_B: begin
                    if (wt_b_fire) begin
                        wt_pref  <= ~wt_pref;
                        wt_state <= WT_IDLE;
                    end
                end
                default: wt_state <= WT_IDLE;
            endcase
        end
    end

    // ------------------------------------------------------------------
    // 主 FSM 时序 (ap_ctrl_hs; S_DONE 态接受 start, 见 ctrl_start 注释)
    // ------------------------------------------------------------------
    wire reads_done = (st_rem_v == {NS*32{1'b0}}) && (rd_state == RD_IDLE);
    wire wr_all_done = (n_rem == 32'd0) && (d_rem == 32'd0) && (wt_state == WT_IDLE);
    wire res_done    = n_done && d_done;
    // !run_start_q: 启动脉冲次拍引擎寄存器才落地 (NBA), 此前 completion
    // 会读到上一轮的残留计数值, 必须屏蔽
    wire completion = !run_start_q && reads_done && wr_all_done && res_done;

    always @(posedge ap_clk) begin
        if (!ap_rst_n) begin
            state       <= S_IDLE;
            done_q      <= 1'b0;
            run_start_q <= 1'b0;
        end else begin
            if (run_start_q) run_start_q <= 1'b0;   // 脉冲只持续 1 拍
            case (state)
                S_IDLE: begin
                    if (ctrl_start) begin
                        run_start_q <= 1'b1;
                        half_e <= half_q;
                        mode_e <= (mode_q > 32'd2) ? 2'd0 : mode_q[1:0];
                        c_e    <= (mode_q == 32'd0) ? 3'd1 :
                                  (cc_q == 32'd0)   ? 3'd1 :
                                  (cc_q >  32'd4)   ? 3'd4 : cc_q[2:0];
                        state  <= S_RUN;
                    end
                end
                S_RUN: begin
                    if (completion) begin
                        done_q <= 1'b1;
                        state  <= S_DONE;
                    end
                end
                S_DONE: begin
                    // DONE 态接受 start: 隐式清 done 直接重启 (连续 run 关键)。
                    // 重启路径与 S_IDLE 相同: half_e/mode_e/c_e 按 (可能已改写
                    // 的) 寄存器重新锁存
                    if (ctrl_start) begin
                        done_q      <= 1'b0;
                        run_start_q <= 1'b1;
                        half_e <= half_q;
                        mode_e <= (mode_q > 32'd2) ? 2'd0 : mode_q[1:0];
                        c_e    <= (mode_q == 32'd0) ? 3'd1 :
                                  (cc_q == 32'd0)   ? 3'd1 :
                                  (cc_q >  32'd4)   ? 3'd4 : cc_q[2:0];
                        state  <= S_RUN;
                    end else if (ctrl_done_clr) begin
                        done_q <= 1'b0;
                        state  <= S_IDLE;
                    end
                end
                default: state <= S_IDLE;
            endcase
        end
    end

endmodule
