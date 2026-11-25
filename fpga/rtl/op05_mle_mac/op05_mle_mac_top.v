// ============================================================================
// op05_mle_mac_top.v -- OP-05 eq-加权 MLE 求值 MAC XRT RTL kernel 顶层
//
// 接口契约: fpga/docs/ARCH_OP01_M2.md §2.4 风格 (UG1387/UG1393 RTL Kernel Flow)
//           + fpga/docs/ARCH_OP05_M3.md §1 (M3)
// 控制协议: ap_ctrl_hs (AXI4-Lite @ s_axi_control)
// 数据端口: m_axi_gmem, AXI4-Full, 256-bit (32B = 1 个 Fr/beat)
//
// 控制寄存器映射 (AXI4-Lite, 字节偏移):
//   0x00       控制/状态: bit0=start, bit1=done, bit2=idle (写 bit1=0 清 done)
//   0x04/08/0C 中断相关 (预留, 接受写/读 0)
//   0x10/0x14  eq_addr[31:0]/[63:32]     (64-bit 字节地址, 须 32B 对齐)
//   0x18+8*i   mle_addr[i][31:0]         i = 0..7 (8 槽, 用前 k 个)
//   0x1C+8*i   mle_addr[i][63:32]
//              注意: 0x18..0x4F 只有 56B = 7 个 64-bit 槽 (i=0..6),
//              第 8 槽 mle_addr[7] 落在 0x60/0x64 (0x50/0x54/0x58 已被占用)。
//   0x50       n_vars  [31:0]  (表长 = 2^n_vars, 元素 32B)
//   0x54       k       [31:0]  (MLE 流条数, 1..8; 越界按 1 处理)
//   0x58/0x5C  out_addr[31:0]/[63:32] (输出标量 32B, 32B 对齐)
//
// 行为: start 后流式读 eq[0..2^n-1] + k 条 MLE (单 AXI 读通道 burst 轮转;
//       单口带宽限制下元素集速率 ≈ 1/(k+1) beat 节拍, 属内存系统限制;
//       乘法链本身 II=1, 见 op05_mle_mac_dp 与 tb 的 DP 直驱 II 实测),
//       -> 乘积链 (活级 k 个 fr_mul_mont, 非活级等深延迟线旁路)
//       -> 累加器 (行为级 256+1 bit 模加, 条件减逻辑同 fr_addsub core;
//          用 fr_addsub 流水实例会引入 3 拍反馈环破坏 II=1, 故按契约允许
//          的方式自写) -> 输出归一化 (k 次 REDC(x·R²), 每次 ×R, 抵消乘积链
//          k 级 fr_mul_mont 累计的 R^{-k}: golden 向量对存储值做"裸模乘"
//          累加, 见 vectors/gen_vectors_m3.py; 归一化仅在流结束后进行
//          k×24 拍, II 不受影响, 归一化乘法器流式期间保持复位零开销)
//       -> S 写回 out_addr (32B, 1 beat), done=1。
//
// 实现注记 (xsim 敏感性安全):
//   * FIFO 状态用打包状态向量 (连续赋值只对常数索引数组元素敏感),
//     RREADY/pop/轮转选择全部由向量驱动, 不经函数;
//   * FIFO 读数据在时钟块内同步读并寄存一拍 (变索引数组读不进连续赋值
//     敏感表), dp 在 pop 拍采到的是上一拍读出的当前队头, 对齐正确;
//   * st_rem 用打包向量 st_rem_v (轮转选择在 @(*) 内变索引读取)。
// ============================================================================
`timescale 1ns / 1ps

`include "fr_pkg.vh"

module op05_mle_mac_top (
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
    localparam integer NS     = 9;               // 流: 0=eq, 1+j = f_j (j=0..7)
    localparam integer FIFO_D = 16;              // 每流 FIFO 深 (= 单 burst 上限)
    localparam [7:0]  BEATS_MAX = 8'd16;         // 单 burst 最大 beats (32B/beat)
    localparam integer AW = 5;                   // log2(32B) -> AWSIZE/ARSIZE
    localparam [3:0]  NS_M1 = 4'd8;

    // burst beats 计算: min(rem, BEATS_MAX, 4KB 边界内可容纳 beats)
    // 注: 4096 需 13 位 (12'd4096 会截断为 0 -> room 算错 -> burst 跨 4KB 边界)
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
    // 主 FSM (ap_ctrl_hs)
    // ------------------------------------------------------------------
    localparam [1:0] S_IDLE = 2'd0, S_RUN = 2'd1, S_DONE = 2'd2;
    reg  [1:0]  state;
    reg         done_q;
    reg         run_start_q;    // 单周期启动脉冲, 引擎块用它做一次性初始化
    wire        idle_bit = (state == S_IDLE);

    // 参数寄存器
    reg [63:0] eq_addr_q;
    reg [63:0] mle0_q, mle1_q, mle2_q, mle3_q, mle4_q, mle5_q, mle6_q, mle7_q;
    reg [31:0] nvars_q, k_q;
    reg [63:0] out_addr_q;

    wire [3:0] k_eff = ((k_q >= 32'd1) && (k_q <= 32'd8)) ? k_q[3:0] : 4'd1;

    // 运行时参数 (start 锁存)
    reg [63:0]      st_next [0:NS-1];
    reg [NS*32-1:0] st_rem_v;                    // 每 32 bit 一流的剩余元素数
    reg [31:0]      cnt_q;                       // 2^n_vars
    reg [3:0]       k_e;

    // ------------------------------------------------------------------
    // AXI4-Lite slave (写: 2-phase AW/W; 读: 2-phase AR/R)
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
    assign s_axi_control_bresp   = 2'b00;        // OKAY
    assign s_axi_control_bvalid  = bvalid_q;
    assign s_axi_control_arready = ~ar_full;
    assign s_axi_control_rresp   = 2'b00;        // OKAY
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

    wire        wr_commit = aw_full && w_full && !bvalid_q;
    reg  [31:0] wr_word;                          // 合并后的完整写值
    // ap_ctrl_hs: 0x00 写 bit0=1 -> start (IDLE 与 DONE 均接受——DONE 态接受 start
    // 是连续 run 的关键: XRT 每次 run 只写一次 start, 若仅 IDLE 接受, 第二次 run
    // 的 start 只触发 done 清除而被丢弃, kernel 永不运行——2026-11-19 板级实证);
    // 写 bit1=0 (bit0=0) -> 清 done 回 IDLE。
    // start/done/state 由主 FSM 单点处理 (此为纯组合译码), 避免 AXI-Lite
    // 写块与主 FSM 块对同一寄存器双驱动 (xsim 合法但综合报 MDRV)
    wire ctrl_start    = wr_commit && (aw_addr_q[11:0] == 12'h000) &&
                         w_strb_q[0] && w_data_q[0] &&
                         (state == S_IDLE || state == S_DONE);
    wire ctrl_done_clr = wr_commit && (aw_addr_q[11:0] == 12'h000) &&
                         w_strb_q[1] && !w_data_q[1];

    always @(posedge ap_clk) begin
        if (!ap_rst_n) begin
            aw_full <= 1'b0; w_full <= 1'b0; bvalid_q <= 1'b0;
            aw_addr_q <= 32'd0; w_data_q <= 32'd0; w_strb_q <= 4'd0;
            ar_full <= 1'b0; ar_addr_q <= 32'd0;
            rvalid_q <= 1'b0; rdata_q <= 32'd0;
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
            // ---- 提交写事务 ----
            // ⚠ 2026-11-18 上板实证 (同 op01_fr_arith_top): 互连送来的是**绝对地址**
            //    (CU 基址 0x1010000 + 偏移), 译码必须取窗口内低 12 位 (控制窗口
            //    4K, 基址 4K 对齐); 用完整 32 位地址匹配常量会全部落 default →
            //    读恒 0 / 写全丢 (握手仍 OKAY; tb BFM 现发绝对地址, 见 CU_BASE)。
            if (wr_commit) begin
                bvalid_q <= 1'b1;
                aw_full  <= 1'b0;
                w_full   <= 1'b0;
                wr_word  <= masked_merge(32'd0, w_data_q, w_strb_q);
                case (aw_addr_q[11:0])
                    12'h000: ;   // start/done 由主 FSM 处理 (ctrl_start/ctrl_done_clr)
                    12'h010: eq_addr_q[31:0]  <= masked_merge(eq_addr_q[31:0],  w_data_q, w_strb_q);
                    12'h014: eq_addr_q[63:32] <= masked_merge(eq_addr_q[63:32], w_data_q, w_strb_q);
                    12'h018: mle0_q[31:0]  <= masked_merge(mle0_q[31:0],  w_data_q, w_strb_q);
                    12'h01C: mle0_q[63:32] <= masked_merge(mle0_q[63:32], w_data_q, w_strb_q);
                    12'h020: mle1_q[31:0]  <= masked_merge(mle1_q[31:0],  w_data_q, w_strb_q);
                    12'h024: mle1_q[63:32] <= masked_merge(mle1_q[63:32], w_data_q, w_strb_q);
                    12'h028: mle2_q[31:0]  <= masked_merge(mle2_q[31:0],  w_data_q, w_strb_q);
                    12'h02C: mle2_q[63:32] <= masked_merge(mle2_q[63:32], w_data_q, w_strb_q);
                    12'h030: mle3_q[31:0]  <= masked_merge(mle3_q[31:0],  w_data_q, w_strb_q);
                    12'h034: mle3_q[63:32] <= masked_merge(mle3_q[63:32], w_data_q, w_strb_q);
                    12'h038: mle4_q[31:0]  <= masked_merge(mle4_q[31:0],  w_data_q, w_strb_q);
                    12'h03C: mle4_q[63:32] <= masked_merge(mle4_q[63:32], w_data_q, w_strb_q);
                    12'h040: mle5_q[31:0]  <= masked_merge(mle5_q[31:0],  w_data_q, w_strb_q);
                    12'h044: mle5_q[63:32] <= masked_merge(mle5_q[63:32], w_data_q, w_strb_q);
                    12'h048: mle6_q[31:0]  <= masked_merge(mle6_q[31:0],  w_data_q, w_strb_q);
                    12'h04C: mle6_q[63:32] <= masked_merge(mle6_q[63:32], w_data_q, w_strb_q);
                    12'h050: nvars_q       <= masked_merge(nvars_q,       w_data_q, w_strb_q);
                    12'h054: k_q           <= masked_merge(k_q,           w_data_q, w_strb_q);
                    12'h058: out_addr_q[31:0]  <= masked_merge(out_addr_q[31:0],  w_data_q, w_strb_q);
                    12'h05C: out_addr_q[63:32] <= masked_merge(out_addr_q[63:32], w_data_q, w_strb_q);
                    12'h060: mle7_q[31:0]  <= masked_merge(mle7_q[31:0],  w_data_q, w_strb_q);
                    12'h064: mle7_q[63:32] <= masked_merge(mle7_q[63:32], w_data_q, w_strb_q);
                    default: ;    // 0x04/0x08/0x0C 预留: 忽略内容, 正常应答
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
                    12'h010: rdata_q <= eq_addr_q[31:0];
                    12'h014: rdata_q <= eq_addr_q[63:32];
                    12'h018: rdata_q <= mle0_q[31:0];
                    12'h01C: rdata_q <= mle0_q[63:32];
                    12'h020: rdata_q <= mle1_q[31:0];
                    12'h024: rdata_q <= mle1_q[63:32];
                    12'h028: rdata_q <= mle2_q[31:0];
                    12'h02C: rdata_q <= mle2_q[63:32];
                    12'h030: rdata_q <= mle3_q[31:0];
                    12'h034: rdata_q <= mle3_q[63:32];
                    12'h038: rdata_q <= mle4_q[31:0];
                    12'h03C: rdata_q <= mle4_q[63:32];
                    12'h040: rdata_q <= mle5_q[31:0];
                    12'h044: rdata_q <= mle5_q[63:32];
                    12'h048: rdata_q <= mle6_q[31:0];
                    12'h04C: rdata_q <= mle6_q[63:32];
                    12'h050: rdata_q <= nvars_q;
                    12'h054: rdata_q <= k_q;
                    12'h058: rdata_q <= out_addr_q[31:0];
                    12'h05C: rdata_q <= out_addr_q[63:32];
                    12'h060: rdata_q <= mle7_q[31:0];
                    12'h064: rdata_q <= mle7_q[63:32];
                    default:       rdata_q <= 32'd0;
                endcase
            end else if (rvalid_q && s_axi_control_rready) begin
                rvalid_q <= 1'b0;
            end
        end
    end

    // ------------------------------------------------------------------
    // 每流数据 FIFO (深度 FIFO_D; R 通道按 burst 轮转填充)
    // 指针 5-bit, 计数 = (wp - rp) mod 32, 深度 16 时计数语义正确 (0..16)
    // 状态用打包向量 (常数索引数组元素读的连续赋值敏感性是安全的)
    // ------------------------------------------------------------------
    reg [255:0] fifo_q [0:NS*FIFO_D-1];
    reg [4:0]   fifo_wp [0:NS-1];
    reg [4:0]   fifo_rp [0:NS-1];

    wire [4:0] fc0 = fifo_wp[0] - fifo_rp[0];
    wire [4:0] fc1 = fifo_wp[1] - fifo_rp[1];
    wire [4:0] fc2 = fifo_wp[2] - fifo_rp[2];
    wire [4:0] fc3 = fifo_wp[3] - fifo_rp[3];
    wire [4:0] fc4 = fifo_wp[4] - fifo_rp[4];
    wire [4:0] fc5 = fifo_wp[5] - fifo_rp[5];
    wire [4:0] fc6 = fifo_wp[6] - fifo_rp[6];
    wire [4:0] fc7 = fifo_wp[7] - fifo_rp[7];
    wire [4:0] fc8 = fifo_wp[8] - fifo_rp[8];

    wire full0  = (fc0 == 5'd16);
    wire full1  = (fc1 == 5'd16);
    wire full2  = (fc2 == 5'd16);
    wire full3  = (fc3 == 5'd16);
    wire full4  = (fc4 == 5'd16);
    wire full5  = (fc5 == 5'd16);
    wire full6  = (fc6 == 5'd16);
    wire full7  = (fc7 == 5'd16);
    wire full8  = (fc8 == 5'd16);

    wire empty0 = (fc0 == 5'd0);
    wire empty1 = (fc1 == 5'd0);
    wire empty2 = (fc2 == 5'd0);
    wire empty3 = (fc3 == 5'd0);
    wire empty4 = (fc4 == 5'd0);
    wire empty5 = (fc5 == 5'd0);
    wire empty6 = (fc6 == 5'd0);
    wire empty7 = (fc7 == 5'd0);
    wire empty8 = (fc8 == 5'd0);

    wire [8:0] fifo_full_v  = {full8,  full7,  full6,  full5,  full4,
                               full3,  full2,  full1,  full0};
    wire [8:0] fifo_empty_v = {empty8, empty7, empty6, empty5, empty4,
                               empty3, empty2, empty1, empty0};

    // ------------------------------------------------------------------
    // 读引擎 (单 AR/R 通道, 9 流轮转 burst; 只调度 rem>0 且非满的流)
    // ------------------------------------------------------------------
    localparam [1:0] RD_IDLE = 2'd0, RD_AR = 2'd1, RD_DATA = 2'd2;
    reg [1:0]  rd_state;
    reg [3:0]  rd_tag;                // 当前 burst 所属流
    reg [63:0] rd_addr;
    reg [7:0]  rd_len;                // beats-1
    reg [7:0]  rd_cnt;                // 已收 beats
    reg [3:0]  rd_rr;                 // 轮转起点

    // 轮转选择: rem>0 且 FIFO 非满 (满流跳过, 防止 R 卡死导致死锁)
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
    assign m_axi_gmem_ARSIZE  = AW[2:0];
    assign m_axi_gmem_ARBURST = 2'b01;               // INCR
    assign m_axi_gmem_ARLOCK  = 2'b00;
    assign m_axi_gmem_ARCACHE = 4'b0011;
    assign m_axi_gmem_ARPROT  = 3'b000;
    assign m_axi_gmem_ARQOS   = 4'd0;
    // 当前 burst 目标 FIFO 满则反压读数据
    assign m_axi_gmem_RREADY  = (rd_state == RD_DATA) && !fifo_full_v[rd_tag];

    wire rd_ar_fire = m_axi_gmem_ARVALID && m_axi_gmem_ARREADY;
    wire rd_r_fire  = m_axi_gmem_RVALID  && m_axi_gmem_RREADY;
    wire rd_last    = rd_r_fire && (rd_cnt == rd_len) && m_axi_gmem_RLAST;

    // ------------------------------------------------------------------
    // FIFO 同步读 (时钟块内变索引读 + 寄存一拍; dp 在 pop 拍采到的
    // 是上一拍读出的当前队头, 与 rp 推进对齐)
    // ------------------------------------------------------------------
    reg [255:0] rd0_r, rd1_r, rd2_r, rd3_r, rd4_r, rd5_r, rd6_r, rd7_r, rd8_r;

    // ------------------------------------------------------------------
    // 数据通路派发: 所有"用到"的流同时非空才弹出 (元素集对齐)
    // ------------------------------------------------------------------
    wire dp_pop = !fifo_empty_v[0]
                && ((k_e >= 4'd1) ? !fifo_empty_v[1] : 1'b1)
                && ((k_e >= 4'd2) ? !fifo_empty_v[2] : 1'b1)
                && ((k_e >= 4'd3) ? !fifo_empty_v[3] : 1'b1)
                && ((k_e >= 4'd4) ? !fifo_empty_v[4] : 1'b1)
                && ((k_e >= 4'd5) ? !fifo_empty_v[5] : 1'b1)
                && ((k_e >= 4'd6) ? !fifo_empty_v[6] : 1'b1)
                && ((k_e >= 4'd7) ? !fifo_empty_v[7] : 1'b1)
                && ((k_e >= 4'd8) ? !fifo_empty_v[8] : 1'b1);

    // dp_pop 与同步读数据同拍寄存: dp 在 E+1 拍看到的 (valid, data) 对
    // = E 拍的 (pop 条件, fifo_q[rp@E]) — rp 在 E 拍推进, 配对严格一致。
    reg dp_pop_r;

    // ------------------------------------------------------------------
    // 乘积流水核 (见 op05_mle_mac_dp.v)
    // ------------------------------------------------------------------
    wire         dp_m_valid;
    wire [255:0] dp_m_data;

    op05_mle_mac_dp #(
        .MUL_LAT (24)
    ) u_dp (
        .clk     (ap_clk),
        .rst_n   (ap_rst_n),
        .k       (k_e),
        .s_valid (dp_pop_r),
        .s_ready (),
        .s_eq    (rd0_r),
        .s_f     ({rd8_r, rd7_r, rd6_r, rd5_r, rd4_r, rd3_r, rd2_r, rd1_r}),
        .m_valid (dp_m_valid),
        .m_ready (1'b1),
        .m_data  (dp_m_data)
    );

    // ------------------------------------------------------------------
    // MAC 累加器: acc_r 保持 [0, p)。为保 II=1 用行为级 256+1 bit 加法器
    // 自写 (条件减逻辑同 fr_addsub 的 core); 若用 fr_addsub 流水实例,
    // 反馈环延迟 3 拍 -> II=3, 不满足契约。
    // ------------------------------------------------------------------
    reg  [31:0]  acc_cnt;
    reg  [255:0] acc_r;

    wire [256:0] acc_sum = {1'b0, acc_r} + {1'b0, dp_m_data};
    wire [255:0] acc_nxt = (acc_sum >= {1'b0, `FR_P_256})
                                ? (acc_sum[255:0] - `FR_P_256)
                                : acc_sum[255:0];

    always @(posedge ap_clk) begin
        if (!ap_rst_n) begin
            acc_r   <= 256'd0;
            acc_cnt <= 32'd0;
        end else if (run_start_q) begin
            // 单周期启动脉冲: 累加器只在本块初始化 (避免主 FSM 多驱动)
            acc_r   <= 256'd0;
            acc_cnt <= 32'd0;
        end else begin
            if (dp_m_valid) begin
                acc_r   <= acc_nxt;      // dp_m_data < p, acc_r < p -> 和 < 2p
                acc_cnt <= acc_cnt + 32'd1;
            end
        end
    end

    wire acc_done = (acc_cnt == cnt_q);

    // ------------------------------------------------------------------
    // 输出归一化: S_raw = golden·R^{-k} (k 级 fr_mul_mont 链各贡献 R^{-1};
    // golden = Σ eq·Πf 裸模乘, 见 gen_vectors_m3.py)。k 次 REDC(x·R²)
    // (每次恰 ×R) 恢复 golden。仅在流结束后做 k×24 拍; 乘法器在流式期间
    // 保持复位 (mul256_pipe 复位态不求值, 零仿真/功耗开销)。
    // ------------------------------------------------------------------
    reg                  norm_rst_n;
    reg                  norm_v;
    reg [255:0]          norm_a;
    reg [255:0]          norm_res;
    reg [3:0]            norm_iter;
    wire                 norm_m_valid;
    wire [255:0]         norm_c;

    fr_mul_mont #(
        .LATENCY (24)
    ) u_norm (
        .clk     (ap_clk),
        .rst_n   (norm_rst_n),
        .s_valid (norm_v),
        .s_ready (),
        .a       (norm_a),
        .b       (`FR_R2_256),
        .m_valid (norm_m_valid),
        .m_ready (1'b1),
        .c       (norm_c)
    );

    // ------------------------------------------------------------------
    // 写引擎 (S 单 beat 32B: 归一化 -> AW -> W -> B)
    // ------------------------------------------------------------------
    localparam [2:0] WT_IDLE  = 3'd0, WT_NRST = 3'd1, WT_NORM = 3'd2,
                     WT_AW    = 3'd3, WT_W    = 3'd4, WT_B    = 3'd5;
    reg [2:0] wt_state;

    assign m_axi_gmem_AWVALID = (wt_state == WT_AW);
    assign m_axi_gmem_AWADDR  = out_addr_q;
    assign m_axi_gmem_AWLEN   = {24'd0, 8'd0};       // 单 beat
    assign m_axi_gmem_AWSIZE  = AW[2:0];
    assign m_axi_gmem_AWBURST = 2'b01;
    assign m_axi_gmem_AWLOCK  = 2'b00;
    assign m_axi_gmem_AWCACHE = 4'b0011;
    assign m_axi_gmem_AWPROT  = 3'b000;
    assign m_axi_gmem_AWQOS   = 4'd0;
    assign m_axi_gmem_WDATA   = norm_res;            // 归一化后的 S
    assign m_axi_gmem_WSTRB   = 32'hFFFF_FFFF;
    assign m_axi_gmem_WLAST   = 1'b1;
    assign m_axi_gmem_WVALID  = (wt_state == WT_W);
    assign m_axi_gmem_BREADY  = (wt_state == WT_B);

    wire wt_aw_fire = m_axi_gmem_AWVALID && m_axi_gmem_AWREADY;
    wire wt_w_fire  = m_axi_gmem_WVALID  && m_axi_gmem_WREADY;
    wire wt_b_fire  = m_axi_gmem_BVALID  && m_axi_gmem_BREADY;

    always @(posedge ap_clk) begin
        if (!ap_rst_n) begin
            wt_state   <= WT_IDLE;
            norm_rst_n <= 1'b0;
            norm_v     <= 1'b0;
            norm_a     <= 256'd0;
            norm_res   <= 256'd0;
            norm_iter  <= 4'd0;
        end else if (run_start_q) begin
            // 单周期启动脉冲: 写引擎/归一化只在本块初始化 (避免主 FSM 多驱动)
            wt_state   <= WT_IDLE;
            norm_rst_n <= 1'b0;      // 归一化乘法器回到复位 (零开销)
            norm_v     <= 1'b0;
            norm_a     <= 256'd0;
            norm_res   <= 256'd0;
            norm_iter  <= 4'd0;
        end else begin
            norm_v <= 1'b0;                          // 单拍馈入脉冲 (默认清零)
            case (wt_state)
                WT_IDLE: begin
                    if (acc_done && (state == S_RUN)) begin
                        if (!norm_rst_n) begin
                            norm_rst_n <= 1'b1;      // 先放复位 (1 拍)
                        end else begin
                            norm_a    <= acc_r;      // 馈入第 1 次 REDC(x·R²)
                            norm_iter <= 4'd0;
                            norm_v    <= 1'b1;
                            wt_state  <= WT_NORM;
                        end
                    end
                end
                WT_NORM: begin
                    if (norm_m_valid) begin
                        norm_a <= norm_c;
                        if (norm_iter == (k_e - 4'd1)) begin
                            norm_res  <= norm_c;     // 已完成 k 次 ×R
                            wt_state  <= WT_AW;
                        end else begin
                            norm_iter <= norm_iter + 4'd1;
                            norm_v    <= 1'b1;       // 馈入下一次
                        end
                    end
                end
                WT_AW:   if (wt_aw_fire) wt_state <= WT_W;
                WT_W:    if (wt_w_fire)  wt_state <= WT_B;
                WT_B:    if (wt_b_fire)  wt_state <= WT_IDLE;
                default: wt_state <= WT_IDLE;
            endcase
        end
    end

    // ------------------------------------------------------------------
    // 读引擎时序 + FIFO 读写指针 + FIFO 同步读寄存
    // ------------------------------------------------------------------
    integer fi;
    always @(posedge ap_clk) begin
        if (!ap_rst_n) begin
            rd_state <= RD_IDLE; rd_tag <= 4'd0;
            rd_addr <= 64'd0; rd_len <= 8'd0; rd_cnt <= 8'd0;
            rd_rr   <= 4'd0;
            rd0_r <= 256'd0; rd1_r <= 256'd0; rd2_r <= 256'd0; rd3_r <= 256'd0;
            rd4_r <= 256'd0; rd5_r <= 256'd0; rd6_r <= 256'd0; rd7_r <= 256'd0;
            rd8_r <= 256'd0;
            dp_pop_r <= 1'b0;
            for (fi = 0; fi < NS; fi = fi + 1) begin
                fifo_wp[fi] <= 5'd0;
                fifo_rp[fi] <= 5'd0;
            end
        end else if (run_start_q) begin
            // 单周期启动脉冲: 读引擎只在本块初始化 (避免主 FSM 多驱动)。
            // st_next/st_rem_v 运行时由本块 RD_AR 递减, 故其初始化也必须
            // 只在本块做 (主 FSM 里赋值会形成双驱动)。cnt_q/k_e 由主 FSM
            // 在 ctrl_start 拍写入, 此拍已生效 (NBA)。
            rd_state <= RD_IDLE; rd_tag <= 4'd0;
            rd_addr <= 64'd0; rd_len <= 8'd0; rd_cnt <= 8'd0;
            rd_rr   <= 4'd0;
            st_next[0] <= eq_addr_q;
            st_rem_v[0*32 +: 32] <= cnt_q;
            st_next[1] <= mle0_q;
            st_rem_v[1*32 +: 32] <= (k_e >= 4'd1) ? cnt_q : 32'd0;
            st_next[2] <= mle1_q;
            st_rem_v[2*32 +: 32] <= (k_e >= 4'd2) ? cnt_q : 32'd0;
            st_next[3] <= mle2_q;
            st_rem_v[3*32 +: 32] <= (k_e >= 4'd3) ? cnt_q : 32'd0;
            st_next[4] <= mle3_q;
            st_rem_v[4*32 +: 32] <= (k_e >= 4'd4) ? cnt_q : 32'd0;
            st_next[5] <= mle4_q;
            st_rem_v[5*32 +: 32] <= (k_e >= 4'd5) ? cnt_q : 32'd0;
            st_next[6] <= mle5_q;
            st_rem_v[6*32 +: 32] <= (k_e >= 4'd6) ? cnt_q : 32'd0;
            st_next[7] <= mle6_q;
            st_rem_v[7*32 +: 32] <= (k_e >= 4'd7) ? cnt_q : 32'd0;
            st_next[8] <= mle7_q;
            st_rem_v[8*32 +: 32] <= (k_e >= 4'd8) ? cnt_q : 32'd0;
            for (fi = 0; fi < NS; fi = fi + 1) begin
                fifo_wp[fi] <= 5'd0;
                fifo_rp[fi] <= 5'd0;
            end
        end else begin
            // FIFO 同步读 (变索引读在时钟块内, 无敏感性风险)
            rd0_r <= fifo_q[fifo_rp[0][3:0]];
            rd1_r <= fifo_q[1*FIFO_D + fifo_rp[1][3:0]];
            rd2_r <= fifo_q[2*FIFO_D + fifo_rp[2][3:0]];
            rd3_r <= fifo_q[3*FIFO_D + fifo_rp[3][3:0]];
            rd4_r <= fifo_q[4*FIFO_D + fifo_rp[4][3:0]];
            rd5_r <= fifo_q[5*FIFO_D + fifo_rp[5][3:0]];
            rd6_r <= fifo_q[6*FIFO_D + fifo_rp[6][3:0]];
            rd7_r <= fifo_q[7*FIFO_D + fifo_rp[7][3:0]];
            rd8_r <= fifo_q[8*FIFO_D + fifo_rp[8][3:0]];
            dp_pop_r <= dp_pop;

            // FIFO 写 (R beat)
            if (rd_r_fire) begin
                fifo_q[rd_tag*FIFO_D + fifo_wp[rd_tag][3:0]] <= m_axi_gmem_RDATA;
                fifo_wp[rd_tag] <= fifo_wp[rd_tag] + 5'd1;
            end
            // FIFO 读指针 (元素集弹出: 只推进用到的流)
            if (dp_pop) begin
                fifo_rp[0] <= fifo_rp[0] + 5'd1;
                if (k_e >= 4'd1) fifo_rp[1] <= fifo_rp[1] + 5'd1;
                if (k_e >= 4'd2) fifo_rp[2] <= fifo_rp[2] + 5'd1;
                if (k_e >= 4'd3) fifo_rp[3] <= fifo_rp[3] + 5'd1;
                if (k_e >= 4'd4) fifo_rp[4] <= fifo_rp[4] + 5'd1;
                if (k_e >= 4'd5) fifo_rp[5] <= fifo_rp[5] + 5'd1;
                if (k_e >= 4'd6) fifo_rp[6] <= fifo_rp[6] + 5'd1;
                if (k_e >= 4'd7) fifo_rp[7] <= fifo_rp[7] + 5'd1;
                if (k_e >= 4'd8) fifo_rp[8] <= fifo_rp[8] + 5'd1;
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
                        // 预扣该 burst 的剩余量 (防止重复调度)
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
    // 主 FSM 时序 (ap_ctrl_hs)
    // start/done/state 单点在本块处理; 引擎寄存器 (acc/norm/rd/fifo/wt)
    // 初始化由各自 always 块响应 run_start_q 脉冲完成 —— 多 always 驱动同一
    // 寄存器在 xsim 里合法 (值恰好重合) 但综合报多驱动, FSM 位被 GND 覆盖
    // 后整条数据通路会被静态裁剪 (见 build/synth_check 日志 8-6858/8-6859)。
    // ------------------------------------------------------------------
    always @(posedge ap_clk) begin
        if (!ap_rst_n) begin
            state <= S_IDLE; done_q <= 1'b0; run_start_q <= 1'b0;
        end else begin
            if (run_start_q) run_start_q <= 1'b0;   // 脉冲只持续 1 拍
            case (state)
                S_IDLE: begin
                    if (ctrl_start) begin
                        // st_next/st_rem_v 的初始化在读引擎块 (运行时归它递减,
                        // 双块赋值会形成综合 MDRV); 这里只写主 FSM 自有的寄存器
                        run_start_q <= 1'b1;
                        cnt_q   <= 32'd1 << nvars_q[4:0];
                        k_e     <= k_eff;
                        state <= S_RUN;
                    end
                end
                S_RUN: begin
                    // 完成条件: 最后一个元素已累加 (流水已排空) 且写响应收到
                    if (wt_b_fire && (wt_state == WT_B)) begin
                        done_q <= 1'b1;
                        state  <= S_DONE;
                    end
                end
                S_DONE: begin
                    // XRT 每次 run 只写一次 start: DONE 态接受 start 直接重启
                    // (连续 run 的关键, 见 ctrl_start 注释); 写 bit1=0 清 done 回 IDLE。
                    // 重启路径与 S_IDLE 相同: cnt_q/k_e 需按 (可能已改写的)
                    // nvars_q/k_config 重新初始化
                    if (ctrl_start) begin
                        done_q      <= 1'b0;
                        run_start_q <= 1'b1;
                        cnt_q   <= 32'd1 << nvars_q[4:0];
                        k_e     <= k_eff;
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
