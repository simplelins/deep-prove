// ============================================================================
// op06_fixlow_top.v -- OP-06 表折叠核 (op06_fixlow) XRT RTL kernel 顶层
//
// 接口契约: fpga/docs/ARCH_OP05_M3.md §2 (M3), 顶层模式照抄 op01_fr_arith_top
//           (UG1387/UG1393 RTL Kernel Flow)
// 控制协议: ap_ctrl_hs (AXI4-Lite @ s_axi_control)
// 数据端口: m_axi_gmem, AXI4-Full, 256-bit (32B = 1 个 Fr/beat)
//
// 控制寄存器映射 (AXI4-Lite, 字节偏移):
//   0x00       控制/状态: bit0=start, bit1=done, bit2=idle (写 bit1=0 清 done)
//   0x04/08/0C 中断相关 (预留, 接受写/读 0)
//   0x10/0x14  in_addr [31:0]/[63:32]  (64-bit 字节地址, 须 32B 对齐)
//   0x18/0x1C  out_addr[31:0]/[63:32]  (64-bit 字节地址, 须 32B 对齐)
//   0x20/0x24  r_addr [31:0]/[63:32]   (32B 缓冲, 存 256-bit 标量 r)
//   0x28       n_vars  [31:0]          (表长 = 2^n_vars 元素, 输出 2^(n_vars-1))
//
// 行为: start 后先从 r_addr 读 1 拍 (32B) 标量 r, 再从 in_addr 线性读
//       2^n_vars 个元素 (交织序相邻对 z[2i], z[2i+1]) 流过 op06_fixlow 核
//       (Montgomery 域折叠: z'[i] = z[2i] + r·(z[2i+1] − z[2i])),
//       写 2^(n_vars-1) 个结果到 out_addr, done=1。
//       AXI burst: INCR, 32B/beat, 单 burst <= 16 beats 且按 4KB 边界切分。
//       数据通路 II=1 (核 s_ready 恒 1), 所有握手 valid/ready, AXI 侧任意
//       反压安全。
//
// 实现注记:
//   * 结果 FIFO 防溢出用 op01 的入口限流模式: feed 高水位 C_FEED_MAX=36,
//     核从"奇位输入拍"到对应输出的延迟 = 2·(AS_LAT+MUL_LAT) = 54 拍 ->
//     停止馈入后最多再有 27 个结果落入 (54 拍内 27 对), 36+27 = 63 < 64。
//   * FIFO 读数据按时钟块内同步读 + 寄存一拍 (op05 模式, 变索引数组读不进
//     连续赋值敏感表), core 在馈入次拍采到 (s_valid, s_data) 严格配对。
//   * 核复位在 S_IDLE 期间保持 (每轮 start 后 phase 确定为 0, 乘法器复位态
//     零开销); S_RUN 期间释放。
// ============================================================================
`timescale 1ns / 1ps

module op06_fixlow_top (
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
    localparam [7:0]  BEATS_MAX = 8'd16;             // 单 burst 最大 beats (32B/beat)
    localparam [2:0]  AXI_SIZE_32B = 3'd5;           // 32 bytes = 2^5

    // burst beats 计算: min(rem, BEATS_MAX, 4KB 边界内可容纳的 32B beats)
    // 注: 地址须 32B 对齐 (契约); room 做 >=1 钳位, 防异常地址导致 0-beat 死循环
    // 4096 需 13 位 (12'd4096 会截断为 0 -> room 算错 -> burst 跨 4KB 边界)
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

    reg [63:0] in_addr_q, out_addr_q, r_addr_q;
    reg [31:0] nvars_q;
    reg [31:0] cnt_q;          // 2^n_vars (输入元素数)
    reg [31:0] out_cnt_q;      // 2^(n_vars-1) (输出元素数)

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
    // 写 bit1=0 (bit0=0) -> 清 done 回 IDLE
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
            in_addr_q <= 64'd0; out_addr_q <= 64'd0; r_addr_q <= 64'd0;
            nvars_q <= 32'd0;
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
            // ⚠ 2026-11-18 上板实证 (同 op01_fr_arith_top): 互连送来的是**绝对地址**
            //    (CU 基址 0x1010000 + 偏移), 译码必须取窗口内低 12 位 (控制窗口
            //    4K, 基址 4K 对齐); 用完整 32 位地址匹配常量会全部落 default →
            //    读恒 0 / 写全丢 (握手仍 OKAY)。
            if (ctrl_write_commit) begin
                bvalid_q <= 1'b1;
                aw_full  <= 1'b0;
                w_full   <= 1'b0;
                case (aw_addr_q[11:0])
                    12'h000: ;   // start/done 在主 FSM 处理
                    12'h010: in_addr_q[31:0]  <= masked_merge(in_addr_q[31:0],  w_data_q, w_strb_q);
                    12'h014: in_addr_q[63:32] <= masked_merge(in_addr_q[63:32], w_data_q, w_strb_q);
                    12'h018: out_addr_q[31:0]  <= masked_merge(out_addr_q[31:0],  w_data_q, w_strb_q);
                    12'h01C: out_addr_q[63:32] <= masked_merge(out_addr_q[63:32], w_data_q, w_strb_q);
                    12'h020: r_addr_q[31:0]  <= masked_merge(r_addr_q[31:0],  w_data_q, w_strb_q);
                    12'h024: r_addr_q[63:32] <= masked_merge(r_addr_q[63:32], w_data_q, w_strb_q);
                    12'h028: nvars_q         <= masked_merge(nvars_q,  w_data_q, w_strb_q);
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
                    12'h010: rdata_q <= in_addr_q[31:0];
                    12'h014: rdata_q <= in_addr_q[63:32];
                    12'h018: rdata_q <= out_addr_q[31:0];
                    12'h01C: rdata_q <= out_addr_q[63:32];
                    12'h020: rdata_q <= r_addr_q[31:0];
                    12'h024: rdata_q <= r_addr_q[63:32];
                    12'h028: rdata_q <= nvars_q;
                    default:       rdata_q <= 32'd0;
                endcase
            end else if (rvalid_q && s_axi_control_rready) begin
                rvalid_q <= 1'b0;
            end
        end
    end

    // ------------------------------------------------------------------
    // in 输入流 FIFO (深度 16 = BEATS_MAX, 防读通道死锁)
    // ------------------------------------------------------------------
    reg [255:0] in_q [0:15];
    reg [4:0]   in_wp, in_rp;
    wire [4:0]  in_cnt  = in_wp - in_rp;
    wire        in_full  = (in_cnt == 5'd16);
    wire        in_empty = (in_cnt == 5'd0);

    // ------------------------------------------------------------------
    // 结果 FIFO (深度 64) — 同 op01: 真核为无停顿流水, 靠入口限流保证不溢出
    // ------------------------------------------------------------------
    localparam [6:0] C_FEED_MAX  = 7'd36;   // 馈入高水位 (36 + 27 = 63 < 64)
    localparam [6:0] C_BURST_MIN = 7'd37;   // >=37 时发起写 burst (16 beats)
    reg [255:0] c_q [0:63];
    reg [6:0]   c_wp, c_rp;
    wire [6:0]  c_cnt  = c_wp - c_rp;
    wire        c_full  = (c_cnt == 7'd64);
    wire        c_empty = (c_cnt == 7'd0);
    wire [255:0] c_rdata = c_q[c_rp[5:0]];
    wire        op_in_room = (c_cnt <= C_FEED_MAX);

    // ------------------------------------------------------------------
    // r 标量寄存器 (r_addr 32B, 先读后流)
    // ------------------------------------------------------------------
    reg [255:0] r_q;

    // ------------------------------------------------------------------
    // 数据通路: op06_fixlow 核 (MUL_LAT/AS_LAT 默认值与单元 tb 一致)
    // ------------------------------------------------------------------
    wire        core_m_valid;
    wire [255:0] core_m_data;

    // 核复位: 仅 S_RUN 期间释放 (start 后 phase 确定为 0; 乘法器复位态零开销)
    wire core_rst_n = ap_rst_n && (state == S_RUN);

    // ------------------------------------------------------------------
    // 读引擎 (单 AR/R 通道: 先 r 标量 1 拍, 后 in 表流 burst)
    // ------------------------------------------------------------------
    localparam [1:0] RD_IDLE = 2'd0, RD_AR = 2'd1, RD_DATA = 2'd2;
    reg [1:0]  rd_state;
    reg        rd_is_r;              // 当前 burst: 1 = r 标量, 0 = in 表流
    reg [63:0] rd_addr;
    reg [7:0]  rd_len;               // beats-1
    reg [7:0]  rd_cnt;               // 已收 beats
    reg [63:0] r_next, in_next;
    reg [31:0] r_rem,  in_rem;

    wire       r_need    = (r_rem != 32'd0);
    wire       in_need   = (in_rem != 32'd0);
    wire       rd_idle   = (rd_state == RD_IDLE);
    wire       rd_pick_r = r_need;
    wire [63:0] rd_pick_addr = rd_pick_r ? r_next : in_next;
    wire [31:0] rd_pick_rem  = rd_pick_r ? r_rem  : in_rem;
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
    // r 标量单拍直存寄存器无反压; in FIFO 满则反压读数据 (RREADY 无组合环)
    assign m_axi_gmem_RREADY  = (rd_state == RD_DATA) &&
                                (rd_is_r || !in_full);

    wire rd_ar_fire = m_axi_gmem_ARVALID && m_axi_gmem_ARREADY;
    wire rd_r_fire  = m_axi_gmem_RVALID  && m_axi_gmem_RREADY;
    wire push_in    = rd_r_fire && !rd_is_r;
    wire rd_last    = rd_r_fire && (rd_cnt == rd_len) && m_axi_gmem_RLAST;

    // ------------------------------------------------------------------
    // core 馈入 (op05 模式: FIFO 同步读寄存一拍, (valid, data) 次拍严格配对)
    // ------------------------------------------------------------------
    reg [255:0] in_rd_r;    // 队头数据寄存
    reg         feed_r;     // 馈入脉冲寄存 (core s_valid)
    wire        feed_now = !in_empty && op_in_room;

    op06_fixlow #(
        .MUL_LAT (24),
        .AS_LAT  (3)
    ) u_core (
        .clk     (ap_clk),
        .rst_n   (core_rst_n),
        .r       (r_q),
        .s_valid (feed_r),
        .s_ready (),
        .s_data  (in_rd_r),
        .m_valid (core_m_valid),
        .m_ready (1'b1),
        .m_data  (core_m_data)
    );

    // 结果入队 (core 无停顿, 入口限流保证 !c_full)
    wire res_fire = core_m_valid && !c_full;
    reg [31:0] results_seen;
    wire res_done = (results_seen == out_cnt_q);

    // ------------------------------------------------------------------
    // 读引擎时序 + FIFO 指针 + 同步读寄存
    // ------------------------------------------------------------------
    always @(posedge ap_clk) begin
        if (!ap_rst_n) begin
            rd_state <= RD_IDLE; rd_is_r <= 1'b0;
            rd_addr <= 64'd0; rd_len <= 8'd0; rd_cnt <= 8'd0;
            r_next <= 64'd0; in_next <= 64'd0;
            r_rem  <= 32'd0; in_rem  <= 32'd0;
            r_q    <= 256'd0;
            in_wp <= 5'd0; in_rp <= 5'd0;
            in_rd_r <= 256'd0;
            feed_r  <= 1'b0;
        end else if (run_start_q) begin
            // 单周期启动脉冲: 引擎寄存器只在本块初始化 (避免多驱动)
            r_next    <= r_addr_q;
            in_next   <= in_addr_q;
            r_rem     <= 32'd1;                  // r 标量 1 拍 (32B)
            in_rem    <= cnt_q;                  // 2^n_vars 拍
            rd_is_r   <= 1'b0;
            rd_state  <= RD_IDLE;
            rd_cnt    <= 8'd0;
            r_q       <= 256'd0;
            in_wp <= 5'd0; in_rp <= 5'd0;
            in_rd_r <= 256'd0;
            feed_r  <= 1'b0;
        end else begin
            // FIFO 同步读队头 (变索引读在时钟块内, 无敏感性风险)
            in_rd_r <= in_q[in_rp[3:0]];
            feed_r  <= feed_now;

            // FIFO 写 (in 流 R beat) / r 标量捕获
            if (rd_r_fire && rd_is_r) r_q <= m_axi_gmem_RDATA;
            if (push_in) begin
                in_q[in_wp[3:0]] <= m_axi_gmem_RDATA;
                in_wp <= in_wp + 5'd1;
            end
            // FIFO 读指针 (core 馈入拍弹出)
            if (feed_now) in_rp <= in_rp + 5'd1;

            case (rd_state)
                RD_IDLE: begin
                    if (r_need || in_need) begin
                        rd_is_r  <= rd_pick_r;
                        rd_addr  <= rd_pick_addr;
                        rd_len   <= rd_pick_len;
                        rd_cnt   <= 8'd0;
                        rd_state <= RD_AR;
                    end
                end
                RD_AR: begin
                    if (rd_ar_fire) begin
                        // 预扣该 burst 的剩余量 (防止重复调度)
                        if (rd_is_r) begin
                            r_next <= r_next + {51'd0, rd_len, 5'd0} + 64'd32;
                            r_rem  <= r_rem  - {24'd0, rd_len} - 32'd1;
                        end else begin
                            in_next <= in_next + {51'd0, rd_len, 5'd0} + 64'd32;
                            in_rem  <= in_rem  - {24'd0, rd_len} - 32'd1;
                        end
                        rd_state <= RD_DATA;
                    end
                end
                RD_DATA: begin
                    if (rd_r_fire) rd_cnt <= rd_cnt + 8'd1;
                    if (rd_last) begin
                        rd_cnt   <= 8'd0;
                        rd_state <= RD_IDLE;
                    end
                end
                default: rd_state <= RD_IDLE;
            endcase
        end
    end

    // ------------------------------------------------------------------
    // 写引擎 (结果 FIFO -> AXI4 burst; 4KB 边界切分同 op01)
    // ------------------------------------------------------------------
    localparam [1:0] WT_IDLE = 2'd0, WT_AW = 2'd1, WT_W = 2'd2, WT_B = 2'd3;
    reg [1:0]  wt_state;
    reg [63:0] c_next;
    reg [31:0] c_rem;
    reg [7:0]  wt_len, wt_cnt;
    // burst 尺寸同时受 c FIFO 存量约束 (实时入队), 以及 c_rem 预算与 4KB 边界
    wire [31:0] wr_stock = ({26'd0, c_cnt} < c_rem) ? {26'd0, c_cnt} : c_rem;
    wire [7:0]  wt_next_len = calc_beats(c_next, wr_stock) - 8'd1;
    // 存量到阈值发 16-beat burst; 结果流结束后冲刷残余 (含尾部)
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
            c_next       <= out_addr_q;
            c_rem        <= out_cnt_q;
            wt_state     <= WT_IDLE;
            wt_cnt       <= 8'd0;
            wt_len       <= 8'd0;
            results_seen <= 32'd0;
            c_wp <= 7'd0; c_rp <= 7'd0;
        end else begin
            // c FIFO: 结果入队 + 写引擎出队
            if (res_fire) begin
                c_q[c_wp[5:0]] <= core_m_data;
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
    wire reads_done = (r_rem == 32'd0) && (in_rem == 32'd0) && rd_idle;
    wire completion = !run_start_q && reads_done && wr_all_done && res_done;

    always @(posedge ap_clk) begin
        if (!ap_rst_n) begin
            state       <= S_IDLE;
            done_q      <= 1'b0;
            run_start_q <= 1'b0;
            cnt_q       <= 32'd0;
            out_cnt_q   <= 32'd0;
        end else begin
            if (run_start_q) run_start_q <= 1'b0;   // 脉冲只持续 1 拍
            case (state)
                S_IDLE: begin
                    // 引擎寄存器初始化由各自 always 块响应 run_start_q 完成
                    if (ctrl_start) begin
                        run_start_q <= 1'b1;
                        cnt_q       <= 32'd1 << nvars_q[4:0];
                        out_cnt_q   <= (32'd1 << nvars_q[4:0]) >> 1;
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
                    // XRT 每次 run 只写一次 start: DONE 态接受 start 直接重启
                    // (连续 run 的关键, 见 ctrl_start 注释); 写 bit1=0 清 done 回 IDLE。
                    // 重启路径与 S_IDLE 相同: cnt_q/out_cnt_q 需按 (可能已改写的)
                    // nvars_q 重新初始化
                    if (ctrl_start) begin
                        done_q      <= 1'b0;
                        run_start_q <= 1'b1;
                        cnt_q       <= 32'd1 << nvars_q[4:0];
                        out_cnt_q   <= (32'd1 << nvars_q[4:0]) >> 1;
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
