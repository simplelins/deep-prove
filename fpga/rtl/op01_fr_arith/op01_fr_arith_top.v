// ============================================================================
// op01_fr_arith_top.v -- OP-01 Fr 域算术单元 XRT RTL kernel 顶层
//
// 接口契约: fpga/docs/ARCH_OP01_M2.md §2.4 (UG1387/UG1393 RTL Kernel Flow)
// 控制协议: ap_ctrl_hs (AXI4-Lite @ s_axi_control)
// 数据端口: m_axi_gmem, AXI4-Full, 256-bit (32B = 1 个 Fr/beat)
//
// 控制寄存器映射 (AXI4-Lite, 字节偏移):
//   0x00 控制/状态: bit0=start, bit1=done, bit2=idle (写 bit1=0 清 done)
//   0x04/0x08/0x0C 中断相关 (预留, 接受写/读 0)
//   0x10/0x14 a_addr[31:0]/[63:32]   (64-bit 字节地址, 须 32B 对齐)
//   0x18/0x1C b_addr[31:0]/[63:32]
//   0x20/0x24 c_addr[31:0]/[63:32]
//   0x28       n      [31:0]         (元素个数, 每元素 32B)
//   0x2C       op_sel [31:0]         0=add 1=sub 2=mul 3=from_mont 4=to_mont
//
// 行为: start 后读 a[0..n-1] (op 0/1/2 再读 b[0..n-1]; op 3/4 跳过 b 读,
//       b 取常量: 3 -> 256'd1 (REDC(a*1)=a), 4 -> FR_R2_256 (REDC(a*R2)=mont(a))),
//       按 op_sel 路由到 fr_addsub / fr_mul_mont, 结果流写回 c。
//       AXI burst: INCR, 32B/beat, 单 burst <= 16 beats 且按 4KB 边界切分。
//       数据通路 II=1, 所有握手 valid/ready, AXI 侧任意反压安全。
// ============================================================================
`timescale 1ns / 1ps

`include "fr_pkg.vh"

module op01_fr_arith_top (
    input  wire        ap_clk,
    input  wire        ap_rst_n,
    // ---------------- AXI4-Lite 控制 (s_axi_control) ----------------
    input  wire [31:0]  s_axi_control_awaddr,
    input  wire         s_axi_control_awvalid,
    output wire         s_axi_control_awready,
    input  wire [31:0]  s_axi_control_wdata,
    input  wire [3:0]   s_axi_control_wstrb,
    input  wire         s_axi_control_wvalid,
    output wire         s_axi_control_wready,
    output wire [1:0]   s_axi_control_bresp,
    output wire         s_axi_control_bvalid,
    input  wire         s_axi_control_bready,
    input  wire [31:0]  s_axi_control_araddr,
    input  wire         s_axi_control_arvalid,
    output wire         s_axi_control_arready,
    output wire [31:0]  s_axi_control_rdata,
    output wire [1:0]   s_axi_control_rresp,
    output wire         s_axi_control_rvalid,
    input  wire         s_axi_control_rready,
    // ---------------- AXI4-Full master (m_axi_gmem, 256-bit) ----------------
    // write address channel
    output wire [63:0]  m_axi_gmem_AWADDR,
    output wire [31:0]  m_axi_gmem_AWLEN,      // AXI4: LEN[7:0] 有效 (beats-1)
    output wire [2:0]   m_axi_gmem_AWSIZE,     // 32B/beat = 3'd5
    output wire [1:0]   m_axi_gmem_AWBURST,    // INCR = 2'b01
    output wire [1:0]   m_axi_gmem_AWLOCK,
    output wire [3:0]   m_axi_gmem_AWCACHE,
    output wire [2:0]   m_axi_gmem_AWPROT,
    output wire [3:0]   m_axi_gmem_AWQOS,
    output wire         m_axi_gmem_AWVALID,
    input  wire         m_axi_gmem_AWREADY,
    // write data channel
    output wire [255:0] m_axi_gmem_WDATA,
    output wire [31:0]  m_axi_gmem_WSTRB,
    output wire         m_axi_gmem_WLAST,
    output wire         m_axi_gmem_WVALID,
    input  wire         m_axi_gmem_WREADY,
    // write response channel
    input  wire [1:0]   m_axi_gmem_BRESP,
    input  wire         m_axi_gmem_BVALID,
    output wire         m_axi_gmem_BREADY,
    // read address channel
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
    // read data channel
    input  wire [255:0] m_axi_gmem_RDATA,
    input  wire [1:0]   m_axi_gmem_RRESP,
    input  wire         m_axi_gmem_RLAST,
    input  wire         m_axi_gmem_RVALID,
    output wire         m_axi_gmem_RREADY
);

    // ------------------------------------------------------------------
    // 常量
    // ------------------------------------------------------------------
    localparam [2:0]  OP_ADD  = 3'd0,
                      OP_SUB  = 3'd1,
                      OP_MUL  = 3'd2,
                      OP_FROM = 3'd3,
                      OP_TO   = 3'd4;
    localparam [255:0] B_CONST_FROM = 256'd1;        // from_mont: REDC(a*1)
    localparam [255:0] B_CONST_TO   = `FR_R2_256;    // to_mont:   REDC(a*R2)

    localparam [7:0]  BEATS_MAX = 8'd16;             // 单 burst 最大 beats (32B/beat)
    localparam [2:0]  AXI_SIZE_32B = 3'd5;           // 32 bytes = 2^5

    // burst beats 计算: min(rem, BEATS_MAX, 4KB 边界内可容纳的 32B beats)
    // 注: 地址须 32B 对齐 (契约); room 做 >=1 钳位, 防异常地址导致 0-beat 死循环
    function [7:0] calc_beats;
        input [63:0] addr;
        input [31:0] rem;
        reg [8:0] room;   // 到 4KB 边界的 32B beats 数
        reg [8:0] r;
        begin
            room = (13'd4096 - {21'd0, addr[11:0]}) >> 5;   // 4096/32 = 128
            if (room == 9'd0) room = 9'd1;
            r = (rem > {24'd0, BEATS_MAX}) ? {1'b0, BEATS_MAX} : rem[8:0];
            calc_beats = (r > room) ? room[7:0] : r[7:0];
        end
    endfunction

    // ------------------------------------------------------------------
    // 主 FSM 状态与参数寄存器 (先声明, 供 AXI-Lite 写逻辑使用)
    // ------------------------------------------------------------------
    localparam [1:0] S_IDLE = 2'd0, S_RUN = 2'd1, S_DONE = 2'd2;
    reg  [1:0]  state;
    reg         done_q;
    reg         run_start_q;    // 单周期启动脉冲, 引擎块用它做一次性初始化
    wire        idle_bit = (state == S_IDLE);

    reg [63:0] a_addr_q, b_addr_q, c_addr_q;
    reg [31:0] n_q, op_q;
    wire       need_b    = (op_q[2:0] <= OP_MUL);      // op 0/1/2 需读 b
    wire [255:0] b_const = (op_q[2:0] == OP_FROM) ? B_CONST_FROM : B_CONST_TO;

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
    assign s_axi_control_bresp   = 2'b00;            // OKAY
    assign s_axi_control_bvalid  = bvalid_q;
    assign s_axi_control_arready = ~ar_full;
    assign s_axi_control_rresp   = 2'b00;            // OKAY
    assign s_axi_control_rdata   = rdata_q;
    assign s_axi_control_rvalid  = rvalid_q;

    // 字节使能合并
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

    // 提交脉冲 (恰为 1 拍): AW/W 齐且上一笔 B 已应答
    wire ctrl_write_commit = aw_full && w_full && !bvalid_q;
    // ap_ctrl_hs: 0x00 写 bit0=1 -> start (IDLE 与 DONE 均接受——DONE 态接受 start
    // 是连续 run 的关键: XRT 每次 run 只写一次 start, 若仅 IDLE 接受, 第二次 run
    // 的 start 只触发 done 清除而被丢弃, kernel 永不运行——2026-11-19 板级实证);
    // 写 bit1=0 (bit0=0) -> 清 done 回 IDLE。
    // ⚠ 译码用窗口内低 12 位 (同寄存器 case; 完整地址匹配在板上永不命中)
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
            a_addr_q <= 64'd0; b_addr_q <= 64'd0; c_addr_q <= 64'd0;
            n_q <= 32'd0; op_q <= 32'd0;
        end else begin
            // ---- AW/W 接收 ----
            if (s_axi_control_awvalid && !aw_full) begin
                aw_addr_q <= s_axi_control_awaddr;
                aw_full   <= 1'b1;
            end
            if (s_axi_control_wvalid && !w_full) begin
                w_data_q <= s_axi_control_wdata;
                w_strb_q <= s_axi_control_wstrb;
                w_full   <= 1'b1;
            end
            // ---- 提交写事务 (寄存器译码) ----
            // ⚠ 2026-11-18 上板实证: 互连送来的是**绝对地址** (CU 基址 0x1010000 +
            //    偏移), 译码必须取窗口内低 12 位 (控制窗口 4K, 基址 4K 对齐),
            //    用完整 32 位地址匹配常量会全部落 default → 读恒 0 / 写全丢
            //    (握手仍 OKAY, xsim 行为级 BFM 发相对地址故仿真抓不到)。
            if (ctrl_write_commit) begin
                bvalid_q <= 1'b1;
                aw_full  <= 1'b0;
                w_full   <= 1'b0;
                case (aw_addr_q[11:0])
                    12'h000: ;   // start/done 在主 FSM 处理
                    12'h010: a_addr_q[31:0]  <= masked_merge(a_addr_q[31:0],  w_data_q, w_strb_q);
                    12'h014: a_addr_q[63:32] <= masked_merge(a_addr_q[63:32], w_data_q, w_strb_q);
                    12'h018: b_addr_q[31:0]  <= masked_merge(b_addr_q[31:0],  w_data_q, w_strb_q);
                    12'h01C: b_addr_q[63:32] <= masked_merge(b_addr_q[63:32], w_data_q, w_strb_q);
                    12'h020: c_addr_q[31:0]  <= masked_merge(c_addr_q[31:0],  w_data_q, w_strb_q);
                    12'h024: c_addr_q[63:32] <= masked_merge(c_addr_q[63:32], w_data_q, w_strb_q);
                    12'h028: n_q             <= masked_merge(n_q,    w_data_q, w_strb_q);
                    12'h02C: op_q            <= masked_merge(op_q,   w_data_q, w_strb_q);
                    default: ;         // 0x04/0x08/0x0C 预留: 应答 OKAY, 内容忽略
                endcase
            end else if (bvalid_q && s_axi_control_bready) begin
                bvalid_q <= 1'b0;
            end
            // ---- AR/R ----
            if (s_axi_control_arvalid && !ar_full) begin
                ar_addr_q <= s_axi_control_araddr;
                ar_full   <= 1'b1;
            end
            if (ar_full && !rvalid_q) begin
                rvalid_q <= 1'b1;
                ar_full  <= 1'b0;
                case (ar_addr_q[11:0])
                    12'h000: rdata_q <= {28'd0, idle_bit, done_q, 1'b0};
                    12'h010: rdata_q <= a_addr_q[31:0];
                    12'h014: rdata_q <= a_addr_q[63:32];
                    12'h018: rdata_q <= b_addr_q[31:0];
                    12'h01C: rdata_q <= b_addr_q[63:32];
                    12'h020: rdata_q <= c_addr_q[31:0];
                    12'h024: rdata_q <= c_addr_q[63:32];
                    12'h028: rdata_q <= n_q;
                    12'h02C: rdata_q <= op_q;
                    default:       rdata_q <= 32'd0;
                endcase
            end else if (rvalid_q && s_axi_control_rready) begin
                rvalid_q <= 1'b0;
            end
        end
    end

    // ------------------------------------------------------------------
    // a/b 读数据 FIFO (深度 16 = BEATS_MAX, 防读通道死锁)
    // ------------------------------------------------------------------
    reg [255:0] a_q [0:15];
    reg [255:0] b_q [0:15];
    reg [4:0]   a_wp, a_rp, b_wp, b_rp;
    wire [4:0]  a_cnt = a_wp - a_rp;
    wire [4:0]  b_cnt = b_wp - b_rp;
    wire        a_full  = (a_cnt == 5'd16);
    wire        b_full  = (b_cnt == 5'd16);
    wire        a_empty = (a_cnt == 5'd0);
    wire        b_empty = (b_cnt == 5'd0);
    wire [255:0] a_rdata = a_q[a_rp[3:0]];
    wire [255:0] b_rdata = b_q[b_rp[3:0]];

    // ------------------------------------------------------------------
    // c 结果 FIFO (深度 64)
    // 真模块 (rtl/common) 为无停顿流水 (s_ready 恒 1, m_ready 不反压),
    // 故靠入口限流保证不溢出: c_cnt <= C_FEED_MAX 才允许馈入算子;
    // 馈入停止后最多再有 OP_LAT_MAX(=24) 拍结果落入, 余量 2 拍。
    // ------------------------------------------------------------------
    localparam [6:0] C_FEED_MAX  = 7'd36;   // 馈入高水位 (36 + 24 = 60 < 64)
    localparam [6:0] C_BURST_MIN = 7'd37;   // >=37 时发起写 burst (16 beats)
    reg [255:0] c_q [0:63];
    reg [6:0]   c_wp, c_rp;
    wire [6:0]  c_cnt  = c_wp - c_rp;
    wire        c_full  = (c_cnt == 7'd64);
    wire        c_empty = (c_cnt == 7'd0);
    wire [255:0] c_rdata = c_q[c_rp[5:0]];
    wire        op_in_room = (c_cnt <= C_FEED_MAX);

    // ------------------------------------------------------------------
    // 数据通路: 3 个算子实例 (add / sub / mul_mont), op_sel 静态路由
    // ------------------------------------------------------------------
    wire op_add_sel = (op_q[2:0] == OP_ADD);
    wire op_sub_sel = (op_q[2:0] == OP_SUB);
    wire op_mul_sel = (op_q[2:0] >= OP_MUL);

    wire op_a_avail   = !a_empty;
    wire op_b_avail   = need_b ? !b_empty : 1'b1;
    wire op_in_avail  = op_a_avail && op_b_avail;
    wire [255:0] mul_b = need_b ? b_rdata : b_const;

    wire        add_s_valid = op_add_sel && op_in_avail && op_in_room;
    wire        sub_s_valid = op_sub_sel && op_in_avail && op_in_room;
    wire        mul_s_valid = op_mul_sel && op_in_avail && op_in_room;
    wire        add_s_ready, sub_s_ready, mul_s_ready;
    wire        add_m_valid, sub_m_valid, mul_m_valid;
    wire [255:0] add_c, sub_c, mul_c;
    wire        add_m_ready = op_add_sel && !c_full;
    wire        sub_m_ready = op_sub_sel && !c_full;
    wire        mul_m_ready = op_mul_sel && !c_full;

    fr_addsub #(.LATENCY(3)) u_add (
        .clk     (ap_clk),
        .rst_n   (ap_rst_n),
        .s_valid (add_s_valid),
        .s_ready (add_s_ready),
        .is_sub  (1'b0),
        .a       (a_rdata),
        .b       (b_rdata),
        .m_valid (add_m_valid),
        .m_ready (add_m_ready),
        .c       (add_c)
    );

    fr_addsub #(.LATENCY(3)) u_sub (
        .clk     (ap_clk),
        .rst_n   (ap_rst_n),
        .s_valid (sub_s_valid),
        .s_ready (sub_s_ready),
        .is_sub  (1'b1),
        .a       (a_rdata),
        .b       (b_rdata),
        .m_valid (sub_m_valid),
        .m_ready (sub_m_ready),
        .c       (sub_c)
    );

    fr_mul_mont #(.LATENCY(24)) u_mul (
        .clk     (ap_clk),
        .rst_n   (ap_rst_n),
        .s_valid (mul_s_valid),
        .s_ready (mul_s_ready),
        .a       (a_rdata),
        .b       (mul_b),
        .m_valid (mul_m_valid),
        .m_ready (mul_m_ready),
        .c       (mul_c)
    );

    // 结果汇聚 (op_sel 互斥, 三选一) -> c FIFO
    wire         res_valid = (op_add_sel && add_m_valid) ||
                             (op_sub_sel && sub_m_valid) ||
                             (op_mul_sel && mul_m_valid);
    wire [255:0] res_data  = op_add_sel ? add_c :
                             op_sub_sel ? sub_c : mul_c;
    wire         res_fire  = res_valid && !c_full;

    // FIFO pop (算子接受输入时弹出; 由读引擎时序块执行)
    wire op_pop_a = (add_s_valid && add_s_ready) ||
                    (sub_s_valid && sub_s_ready) ||
                    (mul_s_valid && mul_s_ready);
    wire op_pop_b = op_pop_a && need_b;

    reg [31:0] results_seen;
    wire       res_done = (results_seen == n_q);

    // ------------------------------------------------------------------
    // 读引擎 (单 AR/R 通道, a/b burst 交替; op 3/4 只读 a)
    // ------------------------------------------------------------------
    localparam [1:0] RD_IDLE = 2'd0, RD_AR = 2'd1, RD_DATA = 2'd2;
    reg [1:0]  rd_state;
    reg        rd_pref_b;             // a/b burst 交替开关
    reg        rd_is_b;               // 当前 burst 属于哪一路
    reg [63:0] rd_addr;
    reg [7:0]  rd_len;                // beats-1
    reg [7:0]  rd_cnt;                // 已收 beats
    reg [63:0] a_next, b_next;
    reg [31:0] a_rem,  b_rem;

    wire       a_need    = (a_rem != 32'd0);
    wire       b_need    = (b_rem != 32'd0);
    wire       rd_idle   = (rd_state == RD_IDLE);
    wire       rd_pick_b = b_need && (!a_need || rd_pref_b);
    wire [63:0] rd_pick_addr = rd_pick_b ? b_next : a_next;
    wire [31:0] rd_pick_rem  = rd_pick_b ? b_rem  : a_rem;
    wire [7:0]  rd_pick_len  = calc_beats(rd_pick_addr, rd_pick_rem) - 8'd1;

    assign m_axi_gmem_ARVALID = (rd_state == RD_AR);
    assign m_axi_gmem_ARADDR  = rd_addr;
    assign m_axi_gmem_ARLEN   = {24'd0, rd_len};
    assign m_axi_gmem_ARSIZE  = AXI_SIZE_32B;
    assign m_axi_gmem_ARBURST = 2'b01;                // INCR
    assign m_axi_gmem_ARLOCK  = 2'b00;
    assign m_axi_gmem_ARCACHE = 4'b0011;
    assign m_axi_gmem_ARPROT  = 3'b000;
    assign m_axi_gmem_ARQOS   = 4'd0;
    // FIFO 满则反压读数据 (RREADY 与 RVALID 无组合环)
    assign m_axi_gmem_RREADY  = (rd_state == RD_DATA) &&
                                !(rd_is_b ? b_full : a_full);

    wire rd_ar_fire = m_axi_gmem_ARVALID && m_axi_gmem_ARREADY;
    wire rd_r_fire  = m_axi_gmem_RVALID  && m_axi_gmem_RREADY;
    wire push_a     = rd_r_fire && !rd_is_b;
    wire push_b     = rd_r_fire &&  rd_is_b;
    wire rd_last    = rd_r_fire && (rd_cnt == rd_len) && m_axi_gmem_RLAST;

    always @(posedge ap_clk) begin
        if (!ap_rst_n) begin
            rd_state <= RD_IDLE; rd_pref_b <= 1'b0; rd_is_b <= 1'b0;
            rd_addr <= 64'd0; rd_len <= 8'd0; rd_cnt <= 8'd0;
            a_next <= 64'd0; b_next <= 64'd0;
            a_rem  <= 32'd0; b_rem  <= 32'd0;
            a_wp <= 5'd0; a_rp <= 5'd0; b_wp <= 5'd0; b_rp <= 5'd0;
        end else if (run_start_q) begin
            // 单周期启动脉冲: 引擎寄存器只在本块初始化 (避免多驱动)
            a_next    <= a_addr_q;
            b_next    <= b_addr_q;
            a_rem     <= n_q;
            b_rem     <= need_b ? n_q : 32'd0;
            rd_pref_b <= 1'b0;
            rd_state  <= RD_IDLE;
            rd_cnt    <= 8'd0;
            a_wp <= 5'd0; a_rp <= 5'd0; b_wp <= 5'd0; b_rp <= 5'd0;
        end else begin
            // FIFO 写/读指针 (读数据入队 + 算子出队)
            if (push_a) begin a_q[a_wp[3:0]] <= m_axi_gmem_RDATA; a_wp <= a_wp + 5'd1; end
            if (push_b) begin b_q[b_wp[3:0]] <= m_axi_gmem_RDATA; b_wp <= b_wp + 5'd1; end
            if (op_pop_a) a_rp <= a_rp + 5'd1;
            if (op_pop_b) b_rp <= b_rp + 5'd1;

            case (rd_state)
                RD_IDLE: begin
                    if (a_need || b_need) begin
                        rd_is_b  <= rd_pick_b;
                        rd_addr  <= rd_pick_addr;
                        rd_len   <= rd_pick_len;
                        rd_cnt   <= 8'd0;
                        rd_state <= RD_AR;
                    end
                end
                RD_AR: begin
                    if (rd_ar_fire) begin
                        // 预扣该 burst 的剩余量 (防止重复调度)
                        if (rd_is_b) begin
                            b_next <= b_next + {51'd0, rd_len, 5'd0} + 64'd32;
                            b_rem  <= b_rem  - {24'd0, rd_len} - 32'd1;
                        end else begin
                            a_next <= a_next + {51'd0, rd_len, 5'd0} + 64'd32;
                            a_rem  <= a_rem  - {24'd0, rd_len} - 32'd1;
                        end
                        rd_state <= RD_DATA;
                    end
                end
                RD_DATA: begin
                    if (rd_r_fire) rd_cnt <= rd_cnt + 8'd1;
                    if (rd_last) begin
                        rd_cnt    <= 8'd0;
                        rd_pref_b <= !rd_pref_b;
                        rd_state  <= RD_IDLE;
                    end
                end
                default: rd_state <= RD_IDLE;
            endcase
        end
    end

    // ------------------------------------------------------------------
    // 写引擎 (c FIFO -> AXI4 burst)
    // ------------------------------------------------------------------
    localparam [1:0] WT_IDLE = 2'd0, WT_AW = 2'd1, WT_W = 2'd2, WT_B = 2'd3;
    reg [1:0]  wt_state;
    reg [63:0] c_next;
    reg [31:0] c_rem;
    reg [7:0]  wt_len, wt_cnt;
    // burst 尺寸同时受 c FIFO 存量约束 (实时入队), 以及 c_rem 预算与 4KB 边界
    wire [31:0] wr_stock = ({26'd0, c_cnt} < c_rem) ? {26'd0, c_cnt} : c_rem;
    wire [7:0]  wt_next_len = calc_beats(c_next, wr_stock) - 8'd1;
    // 存量到阈值发 16-beat burst; 结果流结束后冲刷残余 (含 n 较小的尾部)
    wire       wr_burst_go = (c_cnt >= C_BURST_MIN) || (res_done && !c_empty);
    wire       wr_all_done = (c_rem == 32'd0) && (wt_state == WT_IDLE);

    assign m_axi_gmem_AWVALID = (wt_state == WT_AW);
    assign m_axi_gmem_AWADDR  = c_next;
    assign m_axi_gmem_AWLEN   = {24'd0, wt_len};
    assign m_axi_gmem_AWSIZE  = AXI_SIZE_32B;
    assign m_axi_gmem_AWBURST = 2'b01;
    assign m_axi_gmem_AWLOCK  = 2'b00;
    assign m_axi_gmem_AWCACHE = 4'b0011;
    assign m_axi_gmem_AWPROT  = 3'b000;
    assign m_axi_gmem_AWQOS   = 4'd0;
    assign m_axi_gmem_WDATA   = c_rdata;
    assign m_axi_gmem_WSTRB   = 32'hFFFF_FFFF;
    assign m_axi_gmem_WLAST   = (wt_state == WT_W) && (wt_cnt == 8'd1);
    assign m_axi_gmem_WVALID  = (wt_state == WT_W);
    assign m_axi_gmem_BREADY  = (wt_state == WT_B);

    wire wt_aw_fire = m_axi_gmem_AWVALID && m_axi_gmem_AWREADY;
    wire wt_w_fire  = m_axi_gmem_WVALID  && m_axi_gmem_WREADY;
    wire wt_b_fire  = m_axi_gmem_BVALID  && m_axi_gmem_BREADY;

    always @(posedge ap_clk) begin
        if (!ap_rst_n) begin
            wt_state <= WT_IDLE; c_next <= 64'd0; c_rem <= 32'd0;
            wt_len <= 8'd0; wt_cnt <= 8'd0;
            c_wp <= 7'd0; c_rp <= 7'd0;
            results_seen <= 32'd0;
        end else if (run_start_q) begin
            // 单周期启动脉冲: 写引擎寄存器只在本块初始化 (避免多驱动)
            c_next       <= c_addr_q;
            c_rem        <= n_q;
            wt_state     <= WT_IDLE;
            wt_cnt       <= 8'd0;
            wt_len       <= 8'd0;
            results_seen <= 32'd0;
            c_wp <= 7'd0; c_rp <= 7'd0;
        end else begin
            // c FIFO: 结果入队 + 写引擎出队
            if (res_fire) begin
                c_q[c_wp[5:0]] <= res_data;
                c_wp <= c_wp + 7'd1;
                results_seen <= results_seen + 32'd1;
            end
            if (wt_w_fire) c_rp <= c_rp + 7'd1;

            case (wt_state)
                WT_IDLE: begin
                    if (wr_burst_go) begin
                        wt_len   <= wt_next_len;
                        wt_state <= WT_AW;
                    end
                end
                WT_AW: begin
                    if (wt_aw_fire) begin
                        c_next   <= c_next + {51'd0, wt_len, 5'd0} + 64'd32;
                        c_rem    <= c_rem - {24'd0, wt_len} - 32'd1;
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
                    if (wt_b_fire) wt_state <= WT_IDLE;
                end
                default: wt_state <= WT_IDLE;
            endcase
        end
    end

    // ------------------------------------------------------------------
    // 主 FSM 时序 (ap_ctrl_hs)
    // ------------------------------------------------------------------
    // !run_start_q: 启动脉冲次拍引擎寄存器才落地 (NBA), 此前 completion
    // 会读到上一轮的残留计数值, 必须屏蔽
    wire reads_done = (a_rem == 32'd0) && (b_rem == 32'd0) && rd_idle;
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
                    // 引擎寄存器初始化由各自 always 块响应 run_start_q 完成
                    if (ctrl_start) begin
                        run_start_q <= 1'b1;
                        state       <= S_RUN;
                    end
                end
                S_RUN: begin
                    if (completion) begin
                        done_q <= 1'b1;
                        state  <= S_DONE;
                    end
                end
                S_DONE: begin
                    // DONE 态接受 start: 隐式清 done 直接重启 (连续 run 关键路径)
                    // XRT 写 0x00 (bit1=0) 清 done -> 回 IDLE
                    if (ctrl_start) begin
                        done_q      <= 1'b0;
                        run_start_q <= 1'b1;
                        state       <= S_RUN;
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
