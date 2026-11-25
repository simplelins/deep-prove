// ============================================================================
// op07_round_top.v -- OP-07 sumcheck round-mode 轮引擎 XRT RTL kernel 顶层
//
// 接口契约: fpga/docs/ARCH_OP01_M2.md §2.4 风格 (UG1387/UG1393 RTL Kernel Flow)
//           + fpga/docs/ARCH_OP05_M3.md §5 (M4 round-mode)
// 控制协议: ap_ctrl_hs (AXI4-Lite @ s_axi_control)
// 数据端口: m_axi_gmem, AXI4-Full, 256-bit (32B = 1 个 Fr/beat)
//
// 控制寄存器映射 (AXI4-Lite, 字节偏移):
//   0x00        控制/状态: bit0=start, bit1=done, bit2=idle (写 bit1=0 清 done)
//   0x04/08/0C  中断相关 (预留, 接受写/读 0)
//   0x10/0x14   sched_addr[31:0]/[63:32]   调度表地址 (2*M 个 32B word)
//   0x18+8*i    tbl_addr[i][31:0]  i = 0..6;  0x1C+8*i [63:32]  (8 槽)
//   0x50/0x54   tbl_addr[7][31:0]/[63:32]  (第 8 槽, 与 op05 布局同款)
//   0x58        n_vars [31:0]  (表长 = 2^n_vars, 对数 = 2^(n_vars-1))
//   0x5C        k      [31:0]  (表槽条数 1..8)
//   0x60        max_degree [31:0] (D; 轮消息 = D+1 个求值)
//   0x64        num_mono   [31:0] (调度单项式数 M)
//   0x68/0x6C   out_addr[31:0]/[63:32] (D+1 个 32B 输出, 32B 对齐)
//
// 行为: start 后 (1) 从 sched_addr 读 2*M word 入 16-word 小缓冲 (2m=C_m
//       plain, 2m+1={t,pid0..5}); (2) 核按趟遍历单项式, 每趟 (pass_start
//       脉冲) 重置读引擎: 本趟用到的表槽各 2^n word 轮转 burst 填 FIFO
//       (深 16 = 单 burst 上限), 核 entry 相位两拍一对弹出; (3) 核输出
//       D+1 个求值收满 -> burst 写回 out_addr, done=1。
//
// FIFO 对齐语义 (op05 实证方案): 头读寄存 rdX_r <= fifo_q[rp] 每拍无条件
//   执行 (预推进值); 核消费拍 E 弹出 (rp 于拍末推进), 核在 E+1 拍采样
//   s_tab = rdX_r@E+1 = fifo_q[rp@E] = 拍 E 弹出的元素 —— 弹出与采样严格
//   配对 (核内 cap_v/cap_p 流水)。
//
// 分工边界 (K 文档红线): transcript/挑战采样/折叠调度留 CPU; 本 kernel
//   只计算"当前轮"的轮消息 (CPU 已折叠表 + 调度表 -> D+1 个求值)。
//
// 实现注记 (xsim 敏感性安全 / 综合 MDRV 纪律, 沿用 op05 实证方案):
//   * FIFO 状态用打包向量 + 常数索引连续赋值; 变索引数组读全部在时钟块内;
//   * 主 FSM / 读引擎 / 写引擎 / AXI-Lite 各寄存器严格单 always 块驱动;
//   * run_start/pass_start 均为单拍脉冲, 各引擎块只在脉冲拍自初始化。
//
// LUT 足迹减载注记 (2026-11-21, route 35-447 level7 拥塞并行预案):
//   本顶层自身的读 mux 已被综合器自动 RAM 化 —— fifo_q (128x256b, 单写
//   8 头读) 推断为 8 x BRAM36 真双口, out_buf (7x256b) 推断为 LUTRAM,
//   sched_buf 只剩 meta 字节 (其余被裁剪); 顶层 own 逻辑仅 ~2.5K LUT。
//   交付报告定位的纯 LUT mux 大头在本文件例化的 u_core (rtl/common/
//   op07_round.v): pfile 56:1 / ent 48:1 x 256b x 8 lane 的变索引读树
//   —— 已在该文件内 bank 化为 7+12 个 8x256b 分布式 RAM bank (pf/ea/ed)
//   + mpw 64x256b 分布式 ROM, 对外行为 (寄存器映射/时序/延迟契约) 不变,
//   详见该文件 bank 化注记。
// ============================================================================
`timescale 1ns / 1ps

`include "fr_pkg.vh"

module op07_round_top (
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
    output wire         m_axi_gmem_BREADY,
    input  wire [1:0]   m_axi_gmem_BRESP,
    input  wire         m_axi_gmem_BVALID,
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
    localparam integer NS     = 8;               // 表槽 (固定 8)
    localparam integer FIFO_D = 16;              // 每槽 FIFO 深 (= burst 上限)
    localparam [7:0]  BEATS_MAX = 8'd16;
    localparam integer AW = 5;                   // log2(32B)
    localparam integer SCHED_W = 16;             // 调度缓冲 word 数 (MAXM=8)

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
    // 主 FSM
    // ------------------------------------------------------------------
    localparam [2:0] S_IDLE = 3'd0, S_SCHD = 3'd1, S_RUN = 3'd2,
                     S_WRITE = 3'd3, S_DONE = 3'd4;
    reg  [2:0]  state;
    reg         done_q;
    reg         top_start_q;     // ctrl_start 单拍脉冲 (读引擎初始化)
    reg         core_start_q;    // 调度装入完成单拍脉冲 (核启动)
    wire        idle_bit = (state == S_IDLE);

    reg [63:0] sched_addr_q;
    reg [63:0] tbl0_q, tbl1_q, tbl2_q, tbl3_q, tbl4_q, tbl5_q, tbl6_q, tbl7_q;
    reg [31:0] nvars_q, k_q, maxdeg_q, mono_q;
    reg [63:0] out_addr_q;

    reg [5:0]  nvars_e;
    reg [2:0]  maxdeg_e;
    reg [3:0]  mono_e;
    reg [31:0] cnt_e;            // 2^n_vars
    reg [4:0]  sched_words;      // 2*M

    reg [255:0] sched_buf [0:SCHED_W-1];
    reg [4:0]   sched_wp;
    reg [31:0]  sched_rem;

    reg [3:0]  cur_pass;
    reg [7:0]  used_mask;        // 本趟用到的表槽位图

    // ------------------------------------------------------------------
    // AXI4-Lite slave (op05 同构)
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

    wire wr_commit    = aw_full && w_full && !bvalid_q;
    // ap_ctrl_hs: 0x00 写 bit0=1 -> start (IDLE 与 DONE 均接受——DONE 态接受 start
    // 是连续 run 的关键: XRT 每次 run 只写一次 start, 若仅 IDLE 接受, 第二次 run
    // 的 start 只触发 done 清除而被丢弃, kernel 永不运行——2026-11-19 板级实证);
    // 写 bit1=0 (bit0=0) -> 清 done 回 IDLE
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
            if (s_axi_control_awvalid && !aw_full) begin
                aw_addr_q <= s_axi_control_awaddr;
                aw_full   <= 1'b1;
            end
            if (s_axi_control_wvalid && !w_full) begin
                w_data_q <= s_axi_control_wdata;
                w_strb_q <= s_axi_control_wstrb;
                w_full   <= 1'b1;
            end
            if (wr_commit) begin
                bvalid_q <= 1'b1;
                aw_full  <= 1'b0;
                w_full   <= 1'b0;
case (aw_addr_q[11:0])  // 板级修复: 互连送绝对地址, 匹配低 12 位
                    12'h000: ;
                    12'h010: sched_addr_q[31:0]  <= masked_merge(sched_addr_q[31:0],  w_data_q, w_strb_q);
                    12'h014: sched_addr_q[63:32] <= masked_merge(sched_addr_q[63:32], w_data_q, w_strb_q);
                    12'h018: tbl0_q[31:0]  <= masked_merge(tbl0_q[31:0],  w_data_q, w_strb_q);
                    12'h01C: tbl0_q[63:32] <= masked_merge(tbl0_q[63:32], w_data_q, w_strb_q);
                    12'h020: tbl1_q[31:0]  <= masked_merge(tbl1_q[31:0],  w_data_q, w_strb_q);
                    12'h024: tbl1_q[63:32] <= masked_merge(tbl1_q[63:32], w_data_q, w_strb_q);
                    12'h028: tbl2_q[31:0]  <= masked_merge(tbl2_q[31:0],  w_data_q, w_strb_q);
                    12'h02C: tbl2_q[63:32] <= masked_merge(tbl2_q[63:32], w_data_q, w_strb_q);
                    12'h030: tbl3_q[31:0]  <= masked_merge(tbl3_q[31:0],  w_data_q, w_strb_q);
                    12'h034: tbl3_q[63:32] <= masked_merge(tbl3_q[63:32], w_data_q, w_strb_q);
                    12'h038: tbl4_q[31:0]  <= masked_merge(tbl4_q[31:0],  w_data_q, w_strb_q);
                    12'h03C: tbl4_q[63:32] <= masked_merge(tbl4_q[63:32], w_data_q, w_strb_q);
                    12'h040: tbl5_q[31:0]  <= masked_merge(tbl5_q[31:0],  w_data_q, w_strb_q);
                    12'h044: tbl5_q[63:32] <= masked_merge(tbl5_q[63:32], w_data_q, w_strb_q);
                    12'h048: tbl6_q[31:0]  <= masked_merge(tbl6_q[31:0],  w_data_q, w_strb_q);
                    12'h04C: tbl6_q[63:32] <= masked_merge(tbl6_q[63:32], w_data_q, w_strb_q);
                    12'h050: tbl7_q[31:0]  <= masked_merge(tbl7_q[31:0],  w_data_q, w_strb_q);
                    12'h054: tbl7_q[63:32] <= masked_merge(tbl7_q[63:32], w_data_q, w_strb_q);
                    12'h058: nvars_q   <= masked_merge(nvars_q,   w_data_q, w_strb_q);
                    12'h05C: k_q       <= masked_merge(k_q,       w_data_q, w_strb_q);
                    12'h060: maxdeg_q  <= masked_merge(maxdeg_q,  w_data_q, w_strb_q);
                    12'h064: mono_q    <= masked_merge(mono_q,    w_data_q, w_strb_q);
                    12'h068: out_addr_q[31:0]  <= masked_merge(out_addr_q[31:0],  w_data_q, w_strb_q);
                    12'h06C: out_addr_q[63:32] <= masked_merge(out_addr_q[63:32], w_data_q, w_strb_q);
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
case (ar_addr_q[11:0])  // 板级修复: 同上
                    12'h000: rdata_q <= {28'd0, idle_bit, done_q, 1'b0};
                    12'h010: rdata_q <= sched_addr_q[31:0];
                    12'h014: rdata_q <= sched_addr_q[63:32];
                    12'h018: rdata_q <= tbl0_q[31:0];
                    12'h01C: rdata_q <= tbl0_q[63:32];
                    12'h020: rdata_q <= tbl1_q[31:0];
                    12'h024: rdata_q <= tbl1_q[63:32];
                    12'h028: rdata_q <= tbl2_q[31:0];
                    12'h02C: rdata_q <= tbl2_q[63:32];
                    12'h030: rdata_q <= tbl3_q[31:0];
                    12'h034: rdata_q <= tbl3_q[63:32];
                    12'h038: rdata_q <= tbl4_q[31:0];
                    12'h03C: rdata_q <= tbl4_q[63:32];
                    12'h040: rdata_q <= tbl5_q[31:0];
                    12'h044: rdata_q <= tbl5_q[63:32];
                    12'h048: rdata_q <= tbl6_q[31:0];
                    12'h04C: rdata_q <= tbl6_q[63:32];
                    12'h050: rdata_q <= tbl7_q[31:0];
                    12'h054: rdata_q <= tbl7_q[63:32];
                    12'h058: rdata_q <= nvars_q;
                    12'h05C: rdata_q <= k_q;
                    12'h060: rdata_q <= maxdeg_q;
                    12'h064: rdata_q <= mono_q;
                    12'h068: rdata_q <= out_addr_q[31:0];
                    12'h06C: rdata_q <= out_addr_q[63:32];
                    default:       rdata_q <= 32'd0;
                endcase
            end else if (rvalid_q && s_axi_control_rready) begin
                rvalid_q <= 1'b0;
            end
        end
    end

    // ------------------------------------------------------------------
    // 每槽 FIFO (深度 16)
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

    wire [7:0] fifo_full_v  = {(fc7 == 5'd16), (fc6 == 5'd16), (fc5 == 5'd16),
                               (fc4 == 5'd16), (fc3 == 5'd16), (fc2 == 5'd16),
                               (fc1 == 5'd16), (fc0 == 5'd16)};
    wire [7:0] fifo_empty_v = {(fc7 == 5'd0), (fc6 == 5'd0), (fc5 == 5'd0),
                               (fc4 == 5'd0), (fc3 == 5'd0), (fc2 == 5'd0),
                               (fc1 == 5'd0), (fc0 == 5'd0)};

    // ------------------------------------------------------------------
    // 读引擎
    // ------------------------------------------------------------------
    localparam [1:0] RD_IDLE = 2'd0, RD_AR = 2'd1, RD_DATA = 2'd2;
    reg [1:0]  rd_state;
    reg        rd_sched;         // 1: 调度表 burst; 0: 表槽 burst
    reg [3:0]  rd_tag;
    reg [63:0] rd_addr;
    reg [7:0]  rd_len;
    reg [7:0]  rd_cnt;
    reg [3:0]  rd_rr;

    reg [63:0]      st_next [0:NS-1];
    reg [NS*32-1:0] st_rem_v;

    reg [3:0]  pick_idx;
    reg        pick_found;
    integer pi_;
    integer idx_;
    always @(*) begin
        pick_found = 1'b0;
        pick_idx   = 4'd0;
        if (rd_sched) begin
            if (sched_rem != 32'd0) begin
                pick_found = 1'b1;
                pick_idx   = 4'd8;       // 虚拟 tag: 调度流
            end
        end else begin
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
    end

    assign m_axi_gmem_ARVALID = (rd_state == RD_AR);
    assign m_axi_gmem_ARADDR  = rd_addr;
    assign m_axi_gmem_ARLEN   = {24'd0, rd_len};
    assign m_axi_gmem_ARSIZE  = AW[2:0];
    assign m_axi_gmem_ARBURST = 2'b01;
    assign m_axi_gmem_ARLOCK  = 2'b00;
    assign m_axi_gmem_ARCACHE = 4'b0011;
    assign m_axi_gmem_ARPROT  = 3'b000;
    assign m_axi_gmem_ARQOS   = 4'd0;
    assign m_axi_gmem_RREADY  = (rd_state == RD_DATA) &&
                                (rd_sched || !fifo_full_v[rd_tag[2:0]]);

    wire rd_ar_fire = m_axi_gmem_ARVALID && m_axi_gmem_ARREADY;
    wire rd_r_fire  = m_axi_gmem_RVALID  && m_axi_gmem_RREADY;
    wire rd_last    = rd_r_fire && (rd_cnt == rd_len) && m_axi_gmem_RLAST;

    // FIFO 头读寄存 (每拍无条件; 预推进值 —— 对齐语义见文件头注记)
    reg [255:0] rd0_r, rd1_r, rd2_r, rd3_r, rd4_r, rd5_r, rd6_r, rd7_r;

    // ------------------------------------------------------------------
    // 核配置总线 (调度缓冲展平; 常数索引)
    // ------------------------------------------------------------------
    wire [2047:0] sched_c_bus  = {sched_buf[14], sched_buf[12], sched_buf[10],
                                  sched_buf[8],  sched_buf[6],  sched_buf[4],
                                  sched_buf[2],  sched_buf[0]};
    wire [511:0]  sched_meta_bus = {sched_buf[15][63:0], sched_buf[13][63:0],
                                    sched_buf[11][63:0], sched_buf[9][63:0],
                                    sched_buf[7][63:0],  sched_buf[5][63:0],
                                    sched_buf[3][63:0],  sched_buf[1][63:0]};

    // ------------------------------------------------------------------
    // 核例化
    // ------------------------------------------------------------------
    wire         core_s_valid;
    wire         core_s_consume;
    wire         core_m_valid;
    wire [255:0] core_m_data;
    wire         core_run_done;
    wire         core_pass_start;
    wire [3:0]   core_pass_idx;
    wire [31:0]  core_run_cycles;
    wire [31:0]  core_pairs;

    op07_round #(
        .MUL_LAT (24),
        .WAVESZ  (8),
        .MAXM    (8)
    ) u_core (
        .clk            (ap_clk),
        .rst_n          (ap_rst_n),
        .run_start      (core_start_q),
        .n_vars         (nvars_e),
        .max_degree     (maxdeg_e),
        .num_mono       (mono_e),
        .sched_c_bus    (sched_c_bus),
        .sched_meta_bus (sched_meta_bus),
        .s_valid        (core_s_valid),
        .s_consume      (core_s_consume),
        .s_tab          ({rd7_r, rd6_r, rd5_r, rd4_r, rd3_r, rd2_r, rd1_r, rd0_r}),
        .m_valid        (core_m_valid),
        .m_ready        (1'b1),
        .m_data         (core_m_data),
        .run_done       (core_run_done),
        .pass_start     (core_pass_start),
        .pass_idx       (core_pass_idx),
        .dbg_run_cycles (core_run_cycles),
        .dbg_pairs      (core_pairs)
    );

    assign core_s_valid = (used_mask[0] ? ~fifo_empty_v[0] : 1'b1)
                        & (used_mask[1] ? ~fifo_empty_v[1] : 1'b1)
                        & (used_mask[2] ? ~fifo_empty_v[2] : 1'b1)
                        & (used_mask[3] ? ~fifo_empty_v[3] : 1'b1)
                        & (used_mask[4] ? ~fifo_empty_v[4] : 1'b1)
                        & (used_mask[5] ? ~fifo_empty_v[5] : 1'b1)
                        & (used_mask[6] ? ~fifo_empty_v[6] : 1'b1)
                        & (used_mask[7] ? ~fifo_empty_v[7] : 1'b1);

    // ------------------------------------------------------------------
    // 输出收集缓冲 (D+1 word)
    // ------------------------------------------------------------------
    reg [255:0] out_buf [0:6];
    reg [2:0]   out_cnt;

    // ------------------------------------------------------------------
    // 写引擎
    // ------------------------------------------------------------------
    localparam [1:0] WT_IDLE = 2'd0, WT_AW = 2'd1, WT_W = 2'd2, WT_B = 2'd3;
    reg [1:0] wt_state;
    reg [2:0] wt_cnt;

    assign m_axi_gmem_AWVALID = (wt_state == WT_AW);
    assign m_axi_gmem_AWADDR  = out_addr_q;
    assign m_axi_gmem_AWLEN   = {29'd0, maxdeg_e};         // beats-1 = D
    assign m_axi_gmem_AWSIZE  = AW[2:0];
    assign m_axi_gmem_AWBURST = 2'b01;
    assign m_axi_gmem_AWLOCK  = 2'b00;
    assign m_axi_gmem_AWCACHE = 4'b0011;
    assign m_axi_gmem_AWPROT  = 3'b000;
    assign m_axi_gmem_AWQOS   = 4'd0;
    assign m_axi_gmem_WDATA   = out_buf[wt_cnt];
    assign m_axi_gmem_WSTRB   = 32'hFFFF_FFFF;
    assign m_axi_gmem_WLAST   = (wt_cnt == maxdeg_e);
    assign m_axi_gmem_WVALID  = (wt_state == WT_W);
    assign m_axi_gmem_BREADY  = (wt_state == WT_B);

    wire wt_aw_fire = m_axi_gmem_AWVALID && m_axi_gmem_AWREADY;
    wire wt_w_fire  = m_axi_gmem_WVALID  && m_axi_gmem_WREADY;
    wire wt_b_fire  = m_axi_gmem_BREADY  && m_axi_gmem_BVALID;

    // ------------------------------------------------------------------
    // 读引擎 + FIFO + 输出收集 (单 always)
    // ------------------------------------------------------------------
    integer fi;
    reg [7:0] um;
    always @(posedge ap_clk) begin
        if (!ap_rst_n) begin
            rd_state <= RD_IDLE; rd_sched <= 1'b0; rd_tag <= 4'd0;
            rd_addr <= 64'd0; rd_len <= 8'd0; rd_cnt <= 8'd0;
            rd_rr   <= 4'd0;
            sched_rem <= 32'd0; sched_wp <= 5'd0;
            rd0_r <= 256'd0; rd1_r <= 256'd0; rd2_r <= 256'd0; rd3_r <= 256'd0;
            rd4_r <= 256'd0; rd5_r <= 256'd0; rd6_r <= 256'd0; rd7_r <= 256'd0;
            cur_pass <= 4'd0; used_mask <= 8'd0;
            out_cnt <= 3'd0;
            for (fi = 0; fi < NS; fi = fi + 1) begin
                fifo_wp[fi] <= 5'd0;
                fifo_rp[fi] <= 5'd0;
            end
            st_rem_v <= {NS*32{1'b0}};
            st_next[0] <= 64'd0; st_next[1] <= 64'd0; st_next[2] <= 64'd0;
            st_next[3] <= 64'd0; st_next[4] <= 64'd0; st_next[5] <= 64'd0;
            st_next[6] <= 64'd0; st_next[7] <= 64'd0;
        end else begin
            // ---------- 头读寄存 (每拍无条件; 预推进值) ----------
            rd0_r <= fifo_q[0*FIFO_D + fifo_rp[0][3:0]];
            rd1_r <= fifo_q[1*FIFO_D + fifo_rp[1][3:0]];
            rd2_r <= fifo_q[2*FIFO_D + fifo_rp[2][3:0]];
            rd3_r <= fifo_q[3*FIFO_D + fifo_rp[3][3:0]];
            rd4_r <= fifo_q[4*FIFO_D + fifo_rp[4][3:0]];
            rd5_r <= fifo_q[5*FIFO_D + fifo_rp[5][3:0]];
            rd6_r <= fifo_q[6*FIFO_D + fifo_rp[6][3:0]];
            rd7_r <= fifo_q[7*FIFO_D + fifo_rp[7][3:0]];

            // ---------- top 启动脉冲: 调度装入阶段初始化 ----------
            if (top_start_q) begin
                rd_state   <= RD_IDLE;
                rd_sched   <= 1'b1;
                rd_tag     <= 4'd0;
                rd_cnt     <= 8'd0;
                rd_rr      <= 4'd0;
                sched_rem  <= sched_words;
                sched_wp   <= 5'd0;
                cur_pass   <= 4'd0;
                used_mask  <= 8'd0;
                out_cnt    <= 3'd0;
                st_next[0] <= tbl0_q; st_next[1] <= tbl1_q;
                st_next[2] <= tbl2_q; st_next[3] <= tbl3_q;
                st_next[4] <= tbl4_q; st_next[5] <= tbl5_q;
                st_next[6] <= tbl6_q; st_next[7] <= tbl7_q;
                st_rem_v   <= {NS*32{1'b0}};
            end

            // ---------- pass_start: 新一趟表流余量/掩码/FIFO 复位 ----------
            // (前一趟所有 burst 已完成且弹出殆尽, 复位安全)
            if (core_pass_start) begin
                um         = used_mask_of(core_pass_idx);
                cur_pass   <= core_pass_idx;
                used_mask  <= um;
                st_next[0] <= tbl0_q; st_next[1] <= tbl1_q;
                st_next[2] <= tbl2_q; st_next[3] <= tbl3_q;
                st_next[4] <= tbl4_q; st_next[5] <= tbl5_q;
                st_next[6] <= tbl6_q; st_next[7] <= tbl7_q;
                st_rem_v[0*32 +: 32] <= um[0] ? cnt_e : 32'd0;
                st_rem_v[1*32 +: 32] <= um[1] ? cnt_e : 32'd0;
                st_rem_v[2*32 +: 32] <= um[2] ? cnt_e : 32'd0;
                st_rem_v[3*32 +: 32] <= um[3] ? cnt_e : 32'd0;
                st_rem_v[4*32 +: 32] <= um[4] ? cnt_e : 32'd0;
                st_rem_v[5*32 +: 32] <= um[5] ? cnt_e : 32'd0;
                st_rem_v[6*32 +: 32] <= um[6] ? cnt_e : 32'd0;
                st_rem_v[7*32 +: 32] <= um[7] ? cnt_e : 32'd0;
                for (fi = 0; fi < NS; fi = fi + 1) begin
                    fifo_wp[fi] <= 5'd0;
                    fifo_rp[fi] <= 5'd0;
                end
                rd_state <= RD_IDLE;
                rd_sched <= 1'b0;
                rd_rr    <= 4'd0;
            end

            // ---------- R 数据: 调度缓冲 / FIFO 写 ----------
            if (rd_r_fire) begin
                if (rd_sched) begin
                    sched_buf[sched_wp[3:0]] <= m_axi_gmem_RDATA;
                    sched_wp <= sched_wp + 5'd1;
                end else begin
                    fifo_q[rd_tag*FIFO_D + fifo_wp[rd_tag][3:0]] <= m_axi_gmem_RDATA;
                    fifo_wp[rd_tag] <= fifo_wp[rd_tag] + 5'd1;
                end
            end

            // ---------- 表流弹出 (核消费拍 E, rp 拍末推进) ----------
            if (core_s_consume) begin
                if (used_mask[0]) fifo_rp[0] <= fifo_rp[0] + 5'd1;
                if (used_mask[1]) fifo_rp[1] <= fifo_rp[1] + 5'd1;
                if (used_mask[2]) fifo_rp[2] <= fifo_rp[2] + 5'd1;
                if (used_mask[3]) fifo_rp[3] <= fifo_rp[3] + 5'd1;
                if (used_mask[4]) fifo_rp[4] <= fifo_rp[4] + 5'd1;
                if (used_mask[5]) fifo_rp[5] <= fifo_rp[5] + 5'd1;
                if (used_mask[6]) fifo_rp[6] <= fifo_rp[6] + 5'd1;
                if (used_mask[7]) fifo_rp[7] <= fifo_rp[7] + 5'd1;
            end

            // ---------- 输出收集 ----------
            if (core_m_valid && (state == S_RUN)) begin
                out_buf[out_cnt] <= core_m_data;
                out_cnt <= out_cnt + 3'd1;
            end

            // ---------- 读引擎 FSM ----------
            case (rd_state)
                RD_IDLE: begin
                    if (pick_found) begin
                        rd_tag   <= pick_idx[3:0];
                        rd_sched <= (pick_idx == 4'd8);
                        if (pick_idx == 4'd8) begin
                            rd_addr <= sched_addr_q
                               + ({59'd0, sched_words[4:0] - sched_rem[4:0]}) * 64'd32;
                            rd_len  <= calc_beats(sched_addr_q
                               + ({59'd0, sched_words[4:0] - sched_rem[4:0]}) * 64'd32,
                               sched_rem) - 8'd1;
                        end else begin
                            rd_addr <= st_next[pick_idx[3:0]];
                            rd_len  <= calc_beats(st_next[pick_idx[3:0]],
                                                  st_rem_v[pick_idx[3:0]*32 +: 32]) - 8'd1;
                        end
                        rd_cnt   <= 8'd0;
                        rd_state <= RD_AR;
                    end
                end
                RD_AR: begin
                    if (rd_ar_fire) begin
                        if (rd_sched) begin
                            sched_rem <= sched_rem - {24'd0, rd_len} - 32'd1;
                        end else begin
                            st_next[rd_tag] <= st_next[rd_tag]
                                               + {56'd0, rd_len, 5'd0} + 64'd32;
                            st_rem_v[rd_tag*32 +: 32] <= st_rem_v[rd_tag*32 +: 32]
                                                         - {24'd0, rd_len} - 32'd1;
                        end
                        rd_state <= RD_DATA;
                    end
                end
                RD_DATA: begin
                    if (rd_r_fire) rd_cnt <= rd_cnt + 8'd1;
                    if (rd_last) begin
                        rd_cnt   <= 8'd0;
                        rd_rr    <= (rd_sched || rd_tag == 4'd7) ? 4'd0 : rd_tag + 4'd1;
                        rd_state <= RD_IDLE;
                    end
                end
                default: rd_state <= RD_IDLE;
            endcase
        end
    end

    // pass_idx -> used-slot 位图 (调度缓冲变索引读, 时钟块内调用)
    function [7:0] used_mask_of;
        input [3:0] pidx;
        reg [7:0]   meta_t;
        reg [2:0]   tt;
        reg [7:0]   um;
        reg [7:0]   pw;
        begin
            meta_t = sched_buf[2*pidx + 1][7:0];
            tt = (meta_t == 8'd0) ? 3'd1 : ((meta_t > 8'd6) ? 3'd6 : meta_t[2:0]);
            um = 8'd0;
            pw = sched_buf[2*pidx + 1][15: 8]; if (tt > 3'd0) um[pw[2:0]] = 1'b1;
            pw = sched_buf[2*pidx + 1][23:16]; if (tt > 3'd1) um[pw[2:0]] = 1'b1;
            pw = sched_buf[2*pidx + 1][31:24]; if (tt > 3'd2) um[pw[2:0]] = 1'b1;
            pw = sched_buf[2*pidx + 1][39:32]; if (tt > 3'd3) um[pw[2:0]] = 1'b1;
            pw = sched_buf[2*pidx + 1][47:40]; if (tt > 3'd4) um[pw[2:0]] = 1'b1;
            pw = sched_buf[2*pidx + 1][55:48]; if (tt > 3'd5) um[pw[2:0]] = 1'b1;
            used_mask_of = um;
        end
    endfunction

    // ------------------------------------------------------------------
    // 写引擎 FSM (单 always)
    // ------------------------------------------------------------------
    always @(posedge ap_clk) begin
        if (!ap_rst_n) begin
            wt_state <= WT_IDLE;
            wt_cnt   <= 3'd0;
        end else begin
            case (wt_state)
                WT_IDLE: begin
                    if (core_run_done) begin
                        wt_state <= WT_AW;
                        wt_cnt   <= 3'd0;   // 每趟 write beat 计数归零 (2026-11-20 修复:
                                            // wt_cnt 仅在 ap_rst_n 复位, 连续 run 时
                                            // 第二趟从上趟遗留偏移起写 + WLAST 错位,
                                            // 板级/emu 连续 run 全错 —— seq tb 复现)
                    end
                end
                WT_AW:   if (wt_aw_fire) wt_state <= WT_W;
                WT_W: begin
                    if (wt_w_fire) begin
                        if (wt_cnt == maxdeg_e)
                            wt_state <= WT_B;
                        else
                            wt_cnt <= wt_cnt + 3'd1;
                    end
                end
                WT_B:    if (wt_b_fire) wt_state <= WT_IDLE;
                default: wt_state <= WT_IDLE;
            endcase
        end
    end

    // ------------------------------------------------------------------
    // 主 FSM (单 always; start/done/state 单点处理)
    // ------------------------------------------------------------------
    always @(posedge ap_clk) begin
        if (!ap_rst_n) begin
            state <= S_IDLE; done_q <= 1'b0;
            top_start_q <= 1'b0; core_start_q <= 1'b0;
        end else begin
            if (top_start_q)  top_start_q  <= 1'b0;
            if (core_start_q) core_start_q <= 1'b0;
            case (state)
                S_IDLE: begin
                    if (ctrl_start) begin
                        nvars_e     <= nvars_q[5:0];
                        maxdeg_e    <= maxdeg_q[2:0];
                        mono_e      <= (mono_q == 32'd0) ? 4'd1
                                     : (mono_q >  32'd8) ? 4'd8 : mono_q[3:0];
                        cnt_e       <= 32'd1 << nvars_q[5:0];
                        sched_words <= (mono_q == 32'd0) ? 5'd2
                                     : (mono_q >  32'd8) ? 5'd16
                                     : {1'b0, mono_q[3:0], 1'b0};
                        top_start_q <= 1'b1;
                        state <= S_SCHD;
                    end
                end
                S_SCHD: begin
                    if ((rd_state == RD_IDLE) && (sched_rem == 32'd0) && rd_sched) begin
                        core_start_q <= 1'b1;
                        state <= S_RUN;
                    end
                end
                S_RUN: begin
                    if (out_cnt == {2'b00, maxdeg_e} + 3'd1) begin
                        state <= S_WRITE;
                    end
                end
                S_WRITE: begin
                    if (wt_b_fire) begin
                        done_q <= 1'b1;
                        state  <= S_DONE;
                    end
                end
                S_DONE: begin
                    // XRT 每次 run 只写一次 start: DONE 态接受 start 直接重启
                    // (连续 run 的关键, 见 ctrl_start 注释); 写 bit1=0 清 done 回 IDLE。
                    // 重启路径与 S_IDLE 相同: nvars_e/maxdeg_e/mono_e/cnt_e/
                    // sched_words 需按 (可能已改写的) ctrl 寄存器重新初始化
                    if (ctrl_start) begin
                        done_q      <= 1'b0;
                        nvars_e     <= nvars_q[5:0];
                        maxdeg_e    <= maxdeg_q[2:0];
                        mono_e      <= (mono_q == 32'd0) ? 4'd1
                                     : (mono_q >  32'd8) ? 4'd8 : mono_q[3:0];
                        cnt_e       <= 32'd1 << nvars_q[5:0];
                        sched_words <= (mono_q == 32'd0) ? 5'd2
                                     : (mono_q >  32'd8) ? 5'd16
                                     : {1'b0, mono_q[3:0], 1'b0};
                        top_start_q <= 1'b1;
                        state       <= S_SCHD;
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
