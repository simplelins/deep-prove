// ============================================================================
// tb_op13_fold.v -- OP-13 分数折叠核 kernel testbench (xsim, 双模式)
//
// 契约: fpga/docs/ARCH_OP13_M5.md §1; golden 向量 vectors/gen_vectors_fold.py
//       (裸模运算直接对 Montgomery 域存储值, RTL 结尾归一化后逐位可比)。
//
// plusargs:
//   +cfg=<name>|all   (default all)
//       generic_h4 generic_h8 ilook_c1_h4 ilook_c4_h4 ilook_c4_h8
//       itab_c1_h4 itab_c4_h4 itab_c4_h8
//   +part=axi|dp|both (default both)
//       axi: 完整 kernel 路径 (AXI-Lite 配置 + 行为级 HBM 读写 + done 轮询 +
//            out_num/out_den 两区回读比对; S_DONE 态接受 start 连续 run)
//       dp : 直驱 op13_fold 流式核 (II=1 实测 + 延迟实测 + 对拍)
//   +vecdir=<path>    (default ../vectors/op13_fold)
//   +RAND [+SEED=n +RLAT=n +RGAP=n +ARGAP=n +AWGAP=n +WGAP=n +BGAP=n]
//       AXI 模式随机响应延迟/反压 (确定性种子, 同 tb_op01 模型; 默认关闭)
//
// 注: 纯 Verilog-2001 (无 -sv): 本 tb 的随机响应模型与 tb_op01 相同, 而
//     xelab 在 -sv 模式对该模型报 "Unsupported construct" (43-3209, 2024.1
//     实证), 故与 run_top_sim.sh 一致用非 SV 流程; 判分以 TB_RESULT 行为准
//     (xsim $fatal 后 rc 仍 0 的坑, 这里直接 $display+$finish)。
//
// AXI 内存布局 (word = 32B):
//   word 0        : beta (1 字)
//   word 8..11    : alpha_pow (C 字)
//   word 64+s*256 : 表流 s (s=0..9: num_lo/num_hi/col0_lo..col3_hi, 各 half 字)
//   word 2624     : out_num (half 字)      word 2880: out_den (half 字)
// mode=1 (InitialLookup): num 两区清零且**不得出现读事务** (rd 窗口统计)。
//
// DP 模式期望延迟 (自首组 consume 拍, 无气泡):
//   Generic      : num' = 51, den' = 48
//   Initial (C)  : num' = 75+3C, den' = 72+3C
//   期望 II = 1/1 (两输出流自第 2 拍起间隔恒 1)。
// ============================================================================
`timescale 1ns / 1ps

module tb_op13_fold;

    localparam integer CLK_HI  = 5;       // 100 MHz
    localparam integer STRIDE  = 256;     // 每流内存区 (words, 32B/word)
    localparam integer BASE_W  = 64;      // 表流 0 基字址
    localparam integer BETA_W  = 0;
    localparam integer ALPHA_W = 8;
    localparam integer ONUM_W  = BASE_W + 10*STRIDE;   // 2624
    localparam integer ODEN_W  = BASE_W + 11*STRIDE;   // 2880
    localparam integer MEM_W   = 1<<15;   // 32768 words = 1MB
    localparam integer MAXH    = 8;       // 最大 half
    localparam integer TIMEOUT = 400000;

    // ---------------------------------------------------------------- clock/reset
    reg clk = 1'b0;
    always #(CLK_HI) clk = ~clk;

    // 双复位: AXI 部分只放 top (dut_dp 冻结); DP 部分相反 (tb_op05 模式)
    reg rst_top = 1'b0;
    reg rst_dp  = 1'b0;
    integer cyc = 0;
    always @(posedge clk) cyc <= cyc + 1;

    // ---------------------------------------------------------------- plusargs
    reg [8*32:1]  cfg_s   = "all";
    reg [8*32:1]  part_s  = "both";
    reg [8*1024:1] vecdir = "../vectors/op13_fold";

    integer total_pass = 0;
    integer total_fail = 0;
    integer i, j, k, tw0;
    reg [31:0] chk_r0;

    // ---------------------------------------------------------------- 行为级 HBM
    reg [255:0] mem [0:MEM_W-1];
    reg [31:0]  rd_win_lo = 32'd1;      // 读窗口统计 (lo>hi 时禁用)
    reg [31:0]  rd_win_hi = 32'd0;
    reg [31:0]  rd_win_hits = 32'd0;
    integer     prot_errors = 0;

    // ---------------------------------------------------------------- 向量数组
    reg [255:0] vec_beta;
    reg [255:0] vec_alpha [0:3];
    reg [255:0] vec_n_lo  [0:MAXH-1];
    reg [255:0] vec_n_hi  [0:MAXH-1];
    reg [255:0] vec_d_lo  [0:4*MAXH-1];  // [c][i] -> [c*MAXH + i] (扁平, 兼容 2001)
    reg [255:0] vec_d_hi  [0:4*MAXH-1];
    reg [255:0] vec_exp_num [0:MAXH-1];
    reg [255:0] vec_exp_den [0:MAXH-1];
    reg [255:0] vec_beta_tmp [0:0];

    // ---------------------------------------------------------------- AXI-Lite BFM
    reg  [31:0] axil_awaddr  = 32'd0;
    reg         axil_awvalid = 1'b0;
    wire        axil_awready;
    reg  [31:0] axil_wdata   = 32'd0;
    reg  [3:0]  axil_wstrb   = 4'd0;
    reg         axil_wvalid  = 1'b0;
    wire        axil_wready;
    wire        axil_bvalid;
    wire [1:0]  axil_bresp;
    reg         axil_bready  = 1'b1;     // 常备: 否则 bvalid_q 挂死, 第二笔寄存器写永不提交
    reg  [31:0] axil_araddr  = 32'd0;
    reg         axil_arvalid = 1'b0;
    wire        axil_arready;
    wire [31:0] axil_rdata;
    wire [1:0]  axil_rresp;
    wire        axil_rvalid;
    reg         axil_rready  = 1'b1;

    // m_axi_gmem (DUT master -> tb slave 模型)
    wire [63:0]  m_awaddr;
    wire [31:0]  m_awlen;
    wire [2:0]   m_awsize;
    wire [1:0]   m_awburst, m_awlock;
    wire [3:0]   m_awcache;
    wire [2:0]   m_awprot;
    wire [3:0]   m_awqos;
    wire         m_awvalid, m_awready;
    wire [255:0] m_wdata;
    wire [31:0]  m_wstrb;
    wire         m_wlast, m_wvalid, m_wready;
    wire [1:0]   m_bresp;
    wire         m_bvalid, m_bready;
    wire [63:0]  m_araddr;
    wire [31:0]  m_arlen;
    wire [2:0]   m_arsize;
    wire [1:0]   m_arburst, m_arlock;
    wire [3:0]   m_arcache;
    wire [2:0]   m_arprot;
    wire [3:0]   m_arqos;
    wire         m_arvalid, m_arready;
    wire [255:0] m_rdata;
    wire [1:0]   m_rresp;
    wire         m_rlast, m_rvalid, m_rready;

    // ---------------------------------------------------------------- AXI DUT
    op13_fold_top dut (
        .ap_clk   (clk),
        .ap_rst_n (rst_top),
        .s_axi_control_awaddr  (axil_awaddr),
        .s_axi_control_awvalid (axil_awvalid),
        .s_axi_control_awready (axil_awready),
        .s_axi_control_wdata   (axil_wdata),
        .s_axi_control_wstrb   (axil_wstrb),
        .s_axi_control_wvalid  (axil_wvalid),
        .s_axi_control_wready  (axil_wready),
        .s_axi_control_bresp   (axil_bresp),
        .s_axi_control_bvalid  (axil_bvalid),
        .s_axi_control_bready  (axil_bready),
        .s_axi_control_araddr  (axil_araddr),
        .s_axi_control_arvalid (axil_arvalid),
        .s_axi_control_arready (axil_arready),
        .s_axi_control_rdata   (axil_rdata),
        .s_axi_control_rresp   (axil_rresp),
        .s_axi_control_rvalid  (axil_rvalid),
        .s_axi_control_rready  (axil_rready),
        .m_axi_gmem_AWADDR  (m_awaddr),
        .m_axi_gmem_AWLEN   (m_awlen),
        .m_axi_gmem_AWSIZE  (m_awsize),
        .m_axi_gmem_AWBURST (m_awburst),
        .m_axi_gmem_AWLOCK  (m_awlock),
        .m_axi_gmem_AWCACHE (m_awcache),
        .m_axi_gmem_AWPROT  (m_awprot),
        .m_axi_gmem_AWQOS   (m_awqos),
        .m_axi_gmem_AWVALID (m_awvalid),
        .m_axi_gmem_AWREADY (m_awready),
        .m_axi_gmem_WDATA   (m_wdata),
        .m_axi_gmem_WSTRB   (m_wstrb),
        .m_axi_gmem_WLAST   (m_wlast),
        .m_axi_gmem_WVALID  (m_wvalid),
        .m_axi_gmem_WREADY  (m_wready),
        .m_axi_gmem_BRESP   (m_bresp),
        .m_axi_gmem_BVALID  (m_bvalid),
        .m_axi_gmem_BREADY  (m_bready),
        .m_axi_gmem_ARADDR  (m_araddr),
        .m_axi_gmem_ARLEN   (m_arlen),
        .m_axi_gmem_ARSIZE  (m_arsize),
        .m_axi_gmem_ARBURST (m_arburst),
        .m_axi_gmem_ARLOCK  (m_arlock),
        .m_axi_gmem_ARCACHE (m_arcache),
        .m_axi_gmem_ARPROT  (m_arprot),
        .m_axi_gmem_ARQOS   (m_arqos),
        .m_axi_gmem_ARVALID (m_arvalid),
        .m_axi_gmem_ARREADY (m_arready),
        .m_axi_gmem_RDATA   (m_rdata),
        .m_axi_gmem_RRESP   (m_rresp),
        .m_axi_gmem_RLAST   (m_rlast),
        .m_axi_gmem_RVALID  (m_rvalid),
        .m_axi_gmem_RREADY  (m_rready)
    );

    // ---------------------------------------------------------------- AXI-Lite BFM
    // ⚠ 板上互连送绝对地址 (CU base + 偏移), BFM 同样发绝对地址 (ARCH_OP01_M2 §5.4)
    localparam [31:0] CU_BASE = 32'h0101_0000;

    task axi_lite_write(input [31:0] addr, input [31:0] data);
        reg aw_done, w_done;
        begin
            @(posedge clk);
            axil_awvalid <= 1'b1;
            axil_awaddr  <= CU_BASE + addr;
            axil_wvalid  <= 1'b1;
            axil_wdata   <= data;
            axil_wstrb   <= 4'hF;
            aw_done = 1'b0; w_done = 1'b0;
            while (!(aw_done && w_done)) begin
                @(posedge clk);
                if (axil_awvalid && axil_awready) begin
                    aw_done = 1'b1;
                    axil_awvalid <= 1'b0;
                end
                if (axil_wvalid && axil_wready) begin
                    w_done = 1'b1;
                    axil_wvalid <= 1'b0;
                end
            end
            @(posedge clk);
            while (!axil_bvalid) @(posedge clk);
        end
    endtask

    task axi_lite_read(input [31:0] addr, output [31:0] data);
        begin
            @(posedge clk);
            axil_arvalid <= 1'b1;
            axil_araddr  <= CU_BASE + addr;
            @(posedge clk);
            while (!(axil_arvalid && axil_arready))
                @(posedge clk);
            axil_arvalid <= 1'b0;
            @(posedge clk);
            while (!axil_rvalid) @(posedge clk);
            data = axil_rdata;
        end
    endtask

    // ---------------------------------------------------------------- m_axi 从端模型
    // 读: AR 属性检查 + 窗口统计; AR->首拍固定 4 拍; +RAND 确定性随机延迟/反压
    // 写: AW/W 属性检查 + WSTRB/WLAST 协议检查; WLAST 后 1 拍 B
    reg     rand_mode = 1'b0;
    reg     restart_test = 1'b0;   // +RESTART: 同配置无复位连续两轮 (S_DONE-start 重启路径)
    integer r2_start_cyc = 0;      // 第二 run 起始周期 (窗口 trace 用)
    integer rnd_seed  = 32'h5EED_0013;
    integer RAND_R_LAT  = 20;
    integer RAND_R_GAP  = 4;
    integer RAND_AR_GAP = 8;
    integer RAND_AW_GAP = 40;
    integer RAND_W_GAP  = 20;
    integer RAND_B_GAP  = 20;
    reg [7:0] ar_gap_cur = 8'd0;
    reg [7:0] r_gap_cur  = 8'd0;
    reg [7:0] aw_gap_cur = 8'd0;
    reg [7:0] w_gap_cur  = 8'd0;
    reg [7:0] b_gap_cur  = 8'd0;

    reg [63:0] ar_addr_q;
    reg [7:0]  ar_len_q;
    reg        ar_pend = 1'b0;
    reg [7:0]  r_lat = 8'd0;
    reg        r_active = 1'b0;
    reg [31:0] r_widx = 32'd0;
    reg [8:0]  r_left = 9'd0;

    assign m_arready = ~ar_pend && !r_active
                       && !(rand_mode && (ar_gap_cur != 8'd0));
    assign m_rvalid  = r_active && !(rand_mode && (r_gap_cur != 8'd0));
    assign m_rdata   = mem[r_widx[14:0]];
    assign m_rresp   = 2'b00;
    assign m_rlast   = r_active && (r_left == 9'd1)
                       && !(rand_mode && (r_gap_cur != 8'd0));

    always @(posedge clk) begin
        if (!rst_top) begin
            ar_pend <= 1'b0; r_active <= 1'b0;
            r_lat <= 8'd0; r_left <= 9'd0; r_widx <= 32'd0;
        end else begin
            if (rand_mode) begin
                if (ar_gap_cur != 8'd0) ar_gap_cur <= ar_gap_cur - 8'd1;
                if (r_gap_cur  != 8'd0) r_gap_cur  <= r_gap_cur  - 8'd1;
            end
            if (m_arvalid && m_arready) begin
                if (m_araddr[63:20] != 48'd0) begin
                    $display("[MEM][ERROR] ARADDR 超出 1MB 模型窗口: %h", m_araddr);
                    prot_errors = prot_errors + 1;
                end
                if (m_arlen[31:8] != 24'd0 || m_arsize != 3'd5
                    || m_arburst != 2'b01) begin
                    $display("[MEM][ERROR] AR 属性非法: LEN=%h SIZE=%0d BURST=%b",
                             m_arlen, m_arsize, m_arburst);
                    prot_errors = prot_errors + 1;
                end
                ar_addr_q <= m_araddr;
                ar_len_q  <= m_arlen[7:0];
                ar_pend   <= 1'b1;
                if (rand_mode) r_lat <= 8'd1 + $dist_uniform(rnd_seed, 0, RAND_R_LAT);
                else           r_lat <= 8'd4;      // 固定延迟 4 拍 (原行为)
            end
            if (ar_pend && !r_active) begin
                if (r_lat > 8'd0) r_lat <= r_lat - 8'd1;
                else begin
                    r_active  <= 1'b1;
                    ar_pend   <= 1'b0;
                    r_widx    <= ar_addr_q[19:5];
                    r_left    <= {1'b0, ar_len_q} + 9'd1;
                    r_gap_cur <= rand_mode ? $dist_uniform(rnd_seed, 0, RAND_R_GAP)
                                           : 8'd0;
                end
            end
            if (r_active && m_rvalid && m_rready) begin
                if (r_widx >= rd_win_lo && r_widx <= rd_win_hi)
                    rd_win_hits <= rd_win_hits + 32'd1;
                if (r_left == 9'd1) begin
                    r_active <= 1'b0;
                    if (rand_mode)
                        ar_gap_cur <= $dist_uniform(rnd_seed, 0, RAND_AR_GAP);
                end else begin
                    r_left <= r_left - 9'd1;
                    if (rand_mode)
                        r_gap_cur <= $dist_uniform(rnd_seed, 0, RAND_R_GAP);
                end
                r_widx <= r_widx + 32'd1;
            end
        end
    end

    reg [63:0] aw_addr_q;
    reg [7:0]  aw_len_q;
    reg        aw_pend = 1'b0;
    reg        w_active = 1'b0;
    reg [31:0] w_widx = 32'd0;
    reg [8:0]  w_left = 9'd0;
    reg        b_pend = 1'b0;

    assign m_awready = ~aw_pend && !w_active && !b_pend
                       && !(rand_mode && (aw_gap_cur != 8'd0));
    assign m_wready  = w_active && !(rand_mode && (w_gap_cur != 8'd0));
    assign m_bvalid  = b_pend && !(rand_mode && (b_gap_cur != 8'd0));
    assign m_bresp   = 2'b00;

    always @(posedge clk) begin
        if (!rst_top) begin
            aw_pend <= 1'b0; w_active <= 1'b0; b_pend <= 1'b0;
            w_left <= 9'd0; w_widx <= 32'd0;
        end else begin
            if (rand_mode) begin
                if (aw_gap_cur != 8'd0) aw_gap_cur <= aw_gap_cur - 8'd1;
                if (w_gap_cur  != 8'd0) w_gap_cur  <= w_gap_cur  - 8'd1;
                if (b_gap_cur  != 8'd0) b_gap_cur  <= b_gap_cur  - 8'd1;
            end
            if (m_awvalid && m_awready) begin
                if (m_awaddr[63:20] != 48'd0) begin
                    $display("[MEM][ERROR] AWADDR 超出 1MB 模型窗口: %h", m_awaddr);
                    prot_errors = prot_errors + 1;
                end
                if (m_awlen[31:8] != 24'd0 || m_awsize != 3'd5
                    || m_awburst != 2'b01) begin
                    $display("[MEM][ERROR] AW 属性非法: LEN=%h SIZE=%0d BURST=%b",
                             m_awlen, m_awsize, m_awburst);
                    prot_errors = prot_errors + 1;
                end
                aw_addr_q <= m_awaddr;
                aw_len_q  <= m_awlen[7:0];
                aw_pend   <= 1'b1;
            end
            if (aw_pend) begin
                w_active <= 1'b1;
                aw_pend  <= 1'b0;
                w_widx   <= aw_addr_q[19:5];
                w_left   <= {1'b0, aw_len_q} + 9'd1;
                if (rand_mode)
                    w_gap_cur <= $dist_uniform(rnd_seed, 0, RAND_W_GAP);
            end
            // 消费 W 拍必须以 WVALID && WREADY 握手为准 (随机反压下 WREADY 可能拉低)
            if (w_active && m_wvalid && m_wready) begin
                if (m_wstrb != 32'hFFFF_FFFF) begin
                    $display("[MEM][ERROR] WSTRB 非全 1: %h", m_wstrb);
                    prot_errors = prot_errors + 1;
                end
                if (w_left == 9'd1 && !m_wlast) begin
                    $display("[MEM][ERROR] 末拍缺 WLAST");
                    prot_errors = prot_errors + 1;
                end
                if (w_left != 9'd1 && m_wlast) begin
                    $display("[MEM][ERROR] 非末拍出现 WLAST");
                    prot_errors = prot_errors + 1;
                end
                mem[w_widx[14:0]] <= m_wdata;
                if (w_left == 9'd1) begin
                    w_active <= 1'b0;
                    b_pend   <= 1'b1;
                    if (rand_mode)
                        b_gap_cur <= $dist_uniform(rnd_seed, 0, RAND_B_GAP);
                end else begin
                    w_left <= w_left - 9'd1;
                    if (rand_mode)
                        w_gap_cur <= $dist_uniform(rnd_seed, 0, RAND_W_GAP);
                end
                w_widx <= w_widx + 32'd1;
            end
            if (m_bvalid && m_bready) begin
                b_pend <= 1'b0;
                if (rand_mode)
                    aw_gap_cur <= $dist_uniform(rnd_seed, 0, RAND_AW_GAP);
            end
        end
    end

    // ---------------------------------------------------------------- DP 直驱 DUT
    reg [1:0]    dp_mode = 2'd0;
    reg [2:0]    dp_c    = 3'd1;
    reg          dp_hdr_v = 1'b0;
    reg [255:0]  dp_beta  = 256'd0;
    reg [1023:0] dp_alpha = 1024'd0;
    reg [255:0]  dp_n_lo  = 256'd0;
    reg [255:0]  dp_n_hi  = 256'd0;
    reg [2047:0] dp_dcol  = 2048'd0;
    reg          dp_v     = 1'b0;
    wire         dp_s_ready;
    wire         dp_m_num_valid;
    wire [255:0] dp_m_num_data;
    wire         dp_m_den_valid;
    wire [255:0] dp_m_den_data;

    op13_fold #(
        .MUL_LAT (24),
        .AS_LAT  (3),
        .C_MAX   (4)
    ) dut_dp (
        .clk        (clk),
        .rst_n      (rst_dp),
        .mode       (dp_mode),
        .c_n        (dp_c),
        .hdr_v      (dp_hdr_v),
        .beta_in    (dp_beta),
        .alpha_in   (dp_alpha),
        .s_valid    (dp_v),
        .s_ready    (dp_s_ready),
        .s_num_lo   (dp_n_lo),
        .s_num_hi   (dp_n_hi),
        .s_dcol     (dp_dcol),
        .m_num_valid (dp_m_num_valid),
        .m_num_ready (1'b1),
        .m_num_data  (dp_m_num_data),
        .m_den_valid (dp_m_den_valid),
        .m_den_ready (1'b1),
        .m_den_data  (dp_m_den_data)
    );

    // DP 输出采集: 顺序收集 + II 统计 + 首输出延迟
    reg [255:0] dp_num_arr [0:MAXH-1];
    reg [255:0] dp_den_arr [0:MAXH-1];
    integer     dp_got_n   = 0;
    integer     dp_got_d   = 0;
    integer     dp_last_n  = -1;
    integer     dp_last_d  = -1;
    integer     dp_min_n   = 1 << 30;
    integer     dp_max_n   = 0;
    integer     dp_min_d   = 1 << 30;
    integer     dp_max_d   = 0;
    integer     dp_first_c = -1;
    integer     dp_lat_n   = -1;
    integer     dp_lat_d   = -1;

    always @(posedge clk) begin
        if (rst_dp) begin
            if (dp_m_num_valid) begin
                if (dp_got_n < MAXH)
                    dp_num_arr[dp_got_n] = dp_m_num_data;
                if (dp_first_c >= 0 && dp_lat_n < 0)
                    dp_lat_n = cyc - dp_first_c;
                if (dp_last_n >= 0) begin
                    if (cyc - dp_last_n < dp_min_n) dp_min_n = cyc - dp_last_n;
                    if (cyc - dp_last_n > dp_max_n) dp_max_n = cyc - dp_last_n;
                end
                dp_last_n = cyc;
                dp_got_n  = dp_got_n + 1;
            end
            if (dp_m_den_valid) begin
                if (dp_got_d < MAXH)
                    dp_den_arr[dp_got_d] = dp_m_den_data;
                if (dp_first_c >= 0 && dp_lat_d < 0)
                    dp_lat_d = cyc - dp_first_c;
                if (dp_last_d >= 0) begin
                    if (cyc - dp_last_d < dp_min_d) dp_min_d = cyc - dp_last_d;
                    if (cyc - dp_last_d > dp_max_d) dp_max_d = cyc - dp_last_d;
                end
                dp_last_d = cyc;
                dp_got_d  = dp_got_d + 1;
            end
        end
    end

    // ---------------------------------------------------------------- 向量装载
    reg [255:0] tmp_row [0:MAXH-1];     // 行装载缓冲 ($readmemh 不支持内存切片)

    task load_vec(input integer mode, input integer cc, input integer half,
                  input [8*32:1] tag);
        reg [8*1024:1] fpath;
        begin
            if (mode != 0) begin
                $sformat(fpath, "%0s/beta_%0s.hex", vecdir, tag);
                $readmemh(fpath, vec_beta_tmp);
                vec_beta = vec_beta_tmp[0];
                $sformat(fpath, "%0s/alpha_pow_%0s.hex", vecdir, tag);
                $readmemh(fpath, vec_alpha, 0, cc-1);
            end else begin
                vec_beta = 256'd0;
                for (j = 0; j < 4; j = j + 1) vec_alpha[j] = 256'd0;
            end
            for (j = cc; j < 4; j = j + 1) vec_alpha[j] = 256'd0;
            if (mode != 1) begin
                $sformat(fpath, "%0s/n_lo_%0s.hex", vecdir, tag);
                $readmemh(fpath, vec_n_lo, 0, half-1);
                $sformat(fpath, "%0s/n_hi_%0s.hex", vecdir, tag);
                $readmemh(fpath, vec_n_hi, 0, half-1);
            end else begin
                // InitialLookup: 核用常量 mont(-1), 分子输入不使用 (清零防 X)
                for (j = 0; j < MAXH; j = j + 1) begin
                    vec_n_lo[j] = 256'd0;
                    vec_n_hi[j] = 256'd0;
                end
            end
            for (j = 0; j < cc; j = j + 1) begin
                $sformat(fpath, "%0s/d%0d_lo_%0s.hex", vecdir, j, tag);
                $readmemh(fpath, tmp_row);
                for (k = 0; k < half; k = k + 1) vec_d_lo[j*MAXH + k] = tmp_row[k];
                $sformat(fpath, "%0s/d%0d_hi_%0s.hex", vecdir, j, tag);
                $readmemh(fpath, tmp_row);
                for (k = 0; k < half; k = k + 1) vec_d_hi[j*MAXH + k] = tmp_row[k];
            end
            $sformat(fpath, "%0s/exp_num_%0s.hex", vecdir, tag);
            $readmemh(fpath, vec_exp_num, 0, half-1);
            $sformat(fpath, "%0s/exp_den_%0s.hex", vecdir, tag);
            $readmemh(fpath, vec_exp_den, 0, half-1);
            if ((^vec_d_lo[0]) === 1'bx || (^vec_exp_num[0]) === 1'bx)
                $display("TB_ERROR: vector load failed for tag=%0s (vecdir=%0s)",
                         tag, vecdir);
        end
    endtask

    // ---------------------------------------------------------------- AXI 一轮
    task axi_run(input integer mode, input integer cc, input integer half);
        integer s, kk, poll_tw;
        integer start_c, done_c;
        real    rate;
        reg [31:0] r0;
        reg [255:0] ev, gv;
        integer fails, first_bad;
        reg [31:0] wbase;
        begin : axi_body
            // ---- 1) host 模拟写内存 ----
            mem[BETA_W] = vec_beta;
            for (j = 0; j < cc; j = j + 1)
                mem[ALPHA_W + j] = vec_alpha[j];
            // 10 条表流区清零再装载 (mode 1 的 num 区保持 0 且不得被读)
            for (s = 0; s < 10; s = s + 1)
                for (kk = 0; kk < MAXH; kk = kk + 1)
                    mem[BASE_W + s*STRIDE + kk] = 256'd0;
            if (mode != 1) begin
                for (kk = 0; kk < half; kk = kk + 1) begin
                    mem[BASE_W + 0*STRIDE + kk] = vec_n_lo[kk];
                    mem[BASE_W + 1*STRIDE + kk] = vec_n_hi[kk];
                end
            end
            for (j = 0; j < cc; j = j + 1)
                for (kk = 0; kk < half; kk = kk + 1) begin
                    mem[BASE_W + (2+2*j)*STRIDE + kk] = vec_d_lo[j*MAXH + kk];
                    mem[BASE_W + (3+2*j)*STRIDE + kk] = vec_d_hi[j*MAXH + kk];
                end
            for (kk = 0; kk < half; kk = kk + 1) begin
                mem[ONUM_W + kk] = 256'd0;
                mem[ODEN_W + kk] = 256'd0;
            end

            // mode 1: num 两区读窗口统计 (期望 0 hit)
            if (mode == 1) begin
                rd_win_lo = BASE_W;
                rd_win_hi = BASE_W + STRIDE + half - 1;
            end else begin
                rd_win_lo = 32'd1; rd_win_hi = 32'd0;
            end
            rd_win_hits = 32'd0;

            // ---- 2) AXI-Lite 寄存器配置 ----
            for (s = 0; s < 10; s = s + 1) begin
                wbase = (BASE_W + s*STRIDE) * 32;
                axi_lite_write(32'h10 + s*8, wbase);
                axi_lite_write(32'h14 + s*8, 32'd0);
            end
            axi_lite_write(32'h60, BETA_W*32);
            axi_lite_write(32'h64, 32'd0);
            axi_lite_write(32'h68, ALPHA_W*32);
            axi_lite_write(32'h6C, 32'd0);
            axi_lite_write(32'h70, ONUM_W*32);
            axi_lite_write(32'h74, 32'd0);
            axi_lite_write(32'h78, ODEN_W*32);
            axi_lite_write(32'h7C, 32'd0);
            axi_lite_write(32'h80, half);
            axi_lite_write(32'h84, mode);
            axi_lite_write(32'h88, cc);

            axi_lite_read(32'h80, r0);
            if (r0 !== half) begin
                $display("TB_ERROR: reg 0x80 half readback %0d != %0d", r0, half);
                total_fail = total_fail + 1;
            end
            axi_lite_read(32'h84, r0);
            if (r0 !== mode) begin
                $display("TB_ERROR: reg 0x84 mode readback %0d != %0d", r0, mode);
                total_fail = total_fail + 1;
            end
            axi_lite_read(32'h88, r0);
            if (r0 !== cc) begin
                $display("TB_ERROR: reg 0x88 C readback %0d != %0d", r0, cc);
                total_fail = total_fail + 1;
            end

            // ---- 3) start + 轮询 done (不清 done: 首轮 IDLE, 之后 S_DONE-start) ----
            start_c = cyc;
            axi_lite_write(32'h00, 32'h0000_0001);
            poll_tw = 0;
            r0 = 32'd0;
            while (r0[1] !== 1'b1) begin
                axi_lite_read(32'h00, r0);
                poll_tw = poll_tw + 1;
                if ((cyc - start_c) > TIMEOUT) begin
                    $display("TB_ERROR: AXI run timeout (mode=%0d C=%0d half=%0d)",
                             mode, cc, half);
                    // ---- hang 快照: 引擎/核状态 ----
                    $display("[HANG] state=%0d done_q=%0b run_start_q=%0b",
                             dut.state, dut.done_q, dut.run_start_q);
                    $display("[HANG] rd_state=%0d rd_tag=%0d rd_cnt=%0d rd_rr=%0d",
                             dut.rd_state, dut.rd_tag, dut.rd_cnt, dut.rd_rr);
                    $display("[HANG] st_rem_v = %h %h %h",
                             dut.st_rem_v[11*32 +: 32], dut.st_rem_v[10*32 +: 32],
                             dut.st_rem_v[9*32 +: 32]);
                    $display("[HANG] st_rem_v(lo) = %h %h %h %h %h %h %h %h %h %h",
                             dut.st_rem_v[0*32 +: 32], dut.st_rem_v[1*32 +: 32],
                             dut.st_rem_v[2*32 +: 32], dut.st_rem_v[3*32 +: 32],
                             dut.st_rem_v[4*32 +: 32], dut.st_rem_v[5*32 +: 32],
                             dut.st_rem_v[6*32 +: 32], dut.st_rem_v[7*32 +: 32],
                             dut.st_rem_v[8*32 +: 32], dut.st_rem_v[9*32 +: 32]);
                    $display("[HANG] fifo_wp=%0d %0d %0d %0d %0d %0d %0d %0d %0d %0d",
                             dut.fifo_wp[0], dut.fifo_wp[1], dut.fifo_wp[2], dut.fifo_wp[3],
                             dut.fifo_wp[4], dut.fifo_wp[5], dut.fifo_wp[6], dut.fifo_wp[7],
                             dut.fifo_wp[8], dut.fifo_wp[9]);
                    $display("[HANG] fifo_rp=%0d %0d %0d %0d %0d %0d %0d %0d %0d %0d",
                             dut.fifo_rp[0], dut.fifo_rp[1], dut.fifo_rp[2], dut.fifo_rp[3],
                             dut.fifo_rp[4], dut.fifo_rp[5], dut.fifo_rp[6], dut.fifo_rp[7],
                             dut.fifo_rp[8], dut.fifo_rp[9]);
                    $display("[HANG] wt_state=%0d wt_tag=%0d wt_cnt=%0d n_rem=%0d d_rem=%0d",
                             dut.wt_state, dut.wt_tag, dut.wt_cnt, dut.n_rem, dut.d_rem);
                    $display("[HANG] n_cnt=%0d d_cnt=%0d seen_n=%0d seen_d=%0d",
                             dut.n_cnt, dut.d_cnt, dut.results_seen_n, dut.results_seen_d);
                    $display("[HANG] hdr_done=%0b beta_got=%0b alpha_got=%0d",
                             dut.hdr_done_q, dut.beta_got, dut.alpha_got);
                    $display("[HANG] core: pre_cnt=%0d pre_got=%0d s_ready=%0b dp_pop=%0b dp_pop_r=%0b",
                             dut.u_core.pre_cnt, dut.u_core.pre_got, dut.core_s_ready,
                             dut.dp_pop, dut.dp_pop_r);
                    $display("[HANG] core: consume=%0b fold_v=%0b core_m_num_valid=%0b den_valid=%0b",
                             dut.u_core.consume, dut.u_core.fold_v,
                             dut.core_m_num_valid, dut.core_m_den_valid);
                    $display("[HANG] u_pre: pre_feed=%0b pre_rst_n=%0b t_valid=%0b m_valid_i=%0b mp_valid=%0b x_v=%0b c_v=%0b",
                             dut.u_core.pre_feed, dut.u_core.pre_rst_n,
                             dut.u_core.u_pre.t_valid, dut.u_core.u_pre.m_valid_i,
                             dut.u_core.u_pre.mp_valid, dut.u_core.u_pre.x_v, dut.u_core.u_pre.c_v);
                    $display("[HANG] u_pre mul_t: L1=%0d v_pad[last]=%b v0=%b v_r=%b",
                             dut.u_core.u_pre.L1,
                             dut.u_core.u_pre.u_mul_t.g_coltree.v_pad[dut.u_core.u_pre.u_mul_t.g_coltree.DP-1],
                             dut.u_core.u_pre.u_mul_t.g_coltree.v0,
                             dut.u_core.u_pre.u_mul_t.g_coltree.v_r);
                    total_fail = total_fail + 1;
                    $display("TB_RESULT: KERNEL=op13_fold PART=axi MODE=%0d C=%0d HALF=%0d -> FAIL",
                             mode, cc, half);
                    axi_lite_write(32'h00, 32'h0000_0000);
                    disable axi_body;
                end
            end
            done_c = cyc;
            if (r0[2]) begin
                $display("TB_ERROR: done=1 时 idle 应为 0 (读回 %h)", r0);
                total_fail = total_fail + 1;
            end
            rate = 2*half;
            rate = rate / (done_c - start_c);

            // ---- 4) 读回两输出区比对 ----
            fails = 0; first_bad = -1;
            for (kk = 0; kk < half; kk = kk + 1) begin
                ev = vec_exp_num[kk];
                gv = mem[ONUM_W + kk];
                if (gv !== ev) begin
                    if (fails < 8)
                        $display("FAIL axi num[%0d] exp=%h got=%h xor=%h",
                                 kk, ev, gv, ev ^ gv);
                    if (first_bad < 0) first_bad = kk;
                    fails = fails + 1;
                end
            end
            for (kk = 0; kk < half; kk = kk + 1) begin
                ev = vec_exp_den[kk];
                gv = mem[ODEN_W + kk];
                if (gv !== ev) begin
                    if (fails < 8)
                        $display("FAIL axi den[%0d] exp=%h got=%h xor=%h",
                                 kk, ev, gv, ev ^ gv);
                    if (first_bad < 0) first_bad = kk;
                    fails = fails + 1;
                end
            end

            if (mode == 1 && rd_win_hits != 32'd0) begin
                $display("TB_ERROR: mode=1 不应读 num 区, 实测 %0d beat", rd_win_hits);
                fails = fails + 1;
            end

            if (fails == 0) begin
                $display("TB_FOLD_AXI: MODE=%0d C=%0d half=%0d pairs=%0d cycles=%0d pair_per_cyc=%e (mem-bound) -> PASS",
                         mode, cc, half, half, done_c - start_c, rate);
                total_pass = total_pass + 1;
            end else begin
                $display("TB_FOLD_AXI: MODE=%0d C=%0d half=%0d -> FAIL (首错 idx=%0d)",
                         mode, cc, half, first_bad);
                total_fail = total_fail + fails;
            end
            $display("TB_RESULT: KERNEL=op13_fold PART=axi MODE=%0d C=%0d HALF=%0d -> %0s",
                     mode, cc, half, (fails == 0) ? "PASS" : "FAIL");
        end
    endtask

    // ---------------------------------------------------------------- DP 一轮
    task dp_run(input integer mode, input integer cc, input integer half);
        integer tw;
        integer exp_lat_n, exp_lat_d;
        reg [2047:0] flat;
        integer cmp_fail;
        reg [255:0] e, g;
        begin : dp_body
            dp_mode  = mode;      // 整数 -> 2-bit 截断赋值
            dp_c     = cc;        // 整数 -> 3-bit 截断赋值
            dp_hdr_v = (mode != 0);
            dp_beta  = vec_beta;
            dp_alpha = {vec_alpha[3], vec_alpha[2], vec_alpha[1], vec_alpha[0]};

            dp_got_n  = 0; dp_got_d  = 0;
            dp_last_n = -1; dp_last_d = -1;
            dp_min_n  = 1 << 30; dp_max_n = 0;
            dp_min_d  = 1 << 30; dp_max_d = 0;
            dp_first_c = -1; dp_lat_n = -1; dp_lat_d = -1;

            // 逐组 II=1 驱动 (握手感知: Initial 模式 prepass 期间 s_ready=0,
            // 首组保持直到被消费)。⚠ 数据只在 negedge 改: 握手 break 发生在
            // posedge timestep, 若在该 timestep 内改数据会与 DUT 同沿采样竞争
            // (实测: Initial 模式首组被跳过 + 末组重复消费, 见交付报告)。
            for (i = 0; i < half; i = i + 1) begin
                @(negedge clk);
                dp_n_lo = vec_n_lo[i];
                dp_n_hi = vec_n_hi[i];
                for (j = 0; j < 4; j = j + 1) begin
                    if (j < cc) begin
                        flat[256*(2*j)   +: 256] = vec_d_lo[j*MAXH + i];
                        flat[256*(2*j+1) +: 256] = vec_d_hi[j*MAXH + i];
                    end else begin
                        flat[256*(2*j)   +: 256] = 256'd0;
                        flat[256*(2*j+1) +: 256] = 256'd0;
                    end
                end
                dp_dcol = flat;
                dp_v = 1'b1;
                @(posedge clk);
                while (!(dp_v === 1'b1 && dp_s_ready === 1'b1))
                    @(posedge clk);
                if (dp_first_c < 0) dp_first_c = cyc;
            end
            @(negedge clk);
            dp_v = 1'b0;

            // 排空 + 采集 (带超时)
            tw = 0;
            while ((dp_got_n < half || dp_got_d < half) && (tw < TIMEOUT)) begin
                @(posedge clk);
                tw = tw + 1;
            end
            repeat (4) @(posedge clk);

            if (dp_got_n < half || dp_got_d < half) begin
                $display("TB_ERROR: DP timeout (num %0d/%0d den %0d/%0d)",
                         dp_got_n, half, dp_got_d, half);
                total_fail = total_fail + 1;
                $display("TB_RESULT: KERNEL=op13_fold PART=dp MODE=%0d C=%0d HALF=%0d -> FAIL",
                         mode, cc, half);
                disable dp_body;
            end

            // 比对
            cmp_fail = 0;
            for (i = 0; i < half; i = i + 1) begin
                e = vec_exp_num[i]; g = dp_num_arr[i];
                if (g !== e) begin
                    if (cmp_fail < 8)
                        $display("FAIL dp num[%0d] exp=%h got=%h xor=%h", i, e, g, e ^ g);
                    cmp_fail = cmp_fail + 1;
                end
                e = vec_exp_den[i]; g = dp_den_arr[i];
                if (g !== e) begin
                    if (cmp_fail < 8)
                        $display("FAIL dp den[%0d] exp=%h got=%h xor=%h", i, e, g, e ^ g);
                    cmp_fail = cmp_fail + 1;
                end
            end

            // 期望延迟: Generic num=24+24+3=51 / den=48;
            //           Initial 前置列合并 24+3C 拍 -> num=75+3C / den=72+3C
            exp_lat_n = 2*24 + 3 + (mode != 0 ? 24 + 3*cc : 0);
            exp_lat_d = 2*24 +     (mode != 0 ? 24 + 3*cc : 0);

            if ((cmp_fail == 0) && (dp_min_n == 1) && (dp_max_n == 1)
                && (dp_min_d == 1) && (dp_max_d == 1)
                && (dp_lat_n == exp_lat_n) && (dp_lat_d == exp_lat_d)) begin
                $display("TB_FOLD_DP: MODE=%0d C=%0d half=%0d lat_n=%0d(exp %0d) lat_d=%0d(exp %0d) ii_n=%0d/%0d ii_d=%0d/%0d -> PASS",
                         mode, cc, half, dp_lat_n, exp_lat_n, dp_lat_d, exp_lat_d,
                         dp_min_n, dp_max_n, dp_min_d, dp_max_d);
                total_pass = total_pass + 1;
            end else begin
                if (cmp_fail != 0)
                    $display("FAIL dp cmp_fail=%0d", cmp_fail);
                if (!(dp_min_n == 1 && dp_max_n == 1))
                    $display("FAIL dp num II: min=%0d max=%0d (expect 1/1)", dp_min_n, dp_max_n);
                if (!(dp_min_d == 1 && dp_max_d == 1))
                    $display("FAIL dp den II: min=%0d max=%0d (expect 1/1)", dp_min_d, dp_max_d);
                if (dp_lat_n != exp_lat_n)
                    $display("FAIL dp num lat=%0d (expect %0d)", dp_lat_n, exp_lat_n);
                if (dp_lat_d != exp_lat_d)
                    $display("FAIL dp den lat=%0d (expect %0d)", dp_lat_d, exp_lat_d);
                $display("TB_FOLD_DP: MODE=%0d C=%0d half=%0d lat_n=%0d(exp %0d) lat_d=%0d(exp %0d) ii_n=%0d/%0d ii_d=%0d/%0d -> FAIL",
                         mode, cc, half, dp_lat_n, exp_lat_n, dp_lat_d, exp_lat_d,
                         dp_min_n, dp_max_n, dp_min_d, dp_max_d);
                total_fail = total_fail + cmp_fail + 1;
            end
            $display("TB_RESULT: KERNEL=op13_fold PART=dp MODE=%0d C=%0d HALF=%0d -> %0s",
                     mode, cc, half,
                     ((cmp_fail == 0) && (dp_min_n == 1) && (dp_max_n == 1)
                      && (dp_min_d == 1) && (dp_max_d == 1)
                      && (dp_lat_n == exp_lat_n) && (dp_lat_d == exp_lat_d))
                     ? "PASS" : "FAIL");
        end
    endtask

    // ---- RESTART 窗口 trace: 第二 run 前 600 拍的关键状态 ----
    always @(posedge clk) begin
        if (restart_test && r2_start_cyc != 0 && (cyc - r2_start_cyc) < 600
            && (cyc >= r2_start_cyc)) begin
            if ((cyc - r2_start_cyc) < 80 || dut.u_core.pre_feed || dut.u_core.pre_rst_n)
                $display("[R2TRACE] +%0d cyc: state=%0d ctrl_start=%b run_start_q=%b core_rst=%b hdr_done=%b beta_got=%b alpha_got=%b pre_feed=%b pre_rst_n=%b pre_cnt=%0d pre_got=%0d s_ready=%b",
                         cyc - r2_start_cyc, dut.state, dut.ctrl_start, dut.run_start_q,
                         dut.core_rst_n, dut.hdr_done_q, dut.beta_got, dut.alpha_got,
                         dut.u_core.pre_feed, dut.u_core.pre_rst_n,
                         dut.u_core.pre_cnt, dut.u_core.pre_got, dut.core_s_ready);
        end
    end

    // ---------------------------------------------------------------- 单配置入口
    task run_cfg(input [8*32:1] tag, input integer mode, input integer cc,
                 input integer half);
        begin
            $display("TB_CFG: kernel=op13_fold tag=%0s mode=%0d C=%0d half=%0d vecdir=%0s",
                     tag, mode, cc, half, vecdir);
            load_vec(mode, cc, half, tag);
            if (part_s == "axi" || part_s == "both") begin
                rst_top = 1'b1;
                rst_dp  = 1'b0;
                repeat (4) @(posedge clk);
                axi_run(mode, cc, half);
                if (restart_test) begin
                    // +RESTART: 不复位, S_DONE 态直接第二 run (args 重写 + start)
                    // 板上实证: 第二次 mode!=0 run 挂死 (mp34 seqB/C)
                    repeat (16) @(posedge clk);
                    $display("TB_RESTART: no-reset second run begin (mode=%0d C=%0d half=%0d)", mode, cc, half);
                    r2_start_cyc = cyc;
                    axi_run(mode, cc, half);
                    $display("TB_RESTART: no-reset second run end");
                end
            end
            if (part_s == "dp" || part_s == "both") begin
                rst_top = 1'b0;
                rst_dp  = 1'b1;
                repeat (4) @(posedge clk);
                dp_run(mode, cc, half);
            end
            rst_dp = 1'b0;
        end
    endtask

    // ---------------------------------------------------------------- main
    initial begin : main
        if (!$value$plusargs("cfg=%s",  cfg_s))  cfg_s  = "all";
        if (!$value$plusargs("part=%s", part_s)) part_s = "both";
        if (!$value$plusargs("vecdir=%s", vecdir)) vecdir = "../vectors/op13_fold";

        if ($test$plusargs("RESTART")) restart_test = 1'b1;
        if ($test$plusargs("RAND")) begin
            rand_mode = 1'b1;
            if ($value$plusargs("SEED=%d",  rnd_seed)) ;
            if ($value$plusargs("RLAT=%d",  RAND_R_LAT)) ;
            if ($value$plusargs("RGAP=%d",  RAND_R_GAP)) ;
            if ($value$plusargs("ARGAP=%d", RAND_AR_GAP)) ;
            if ($value$plusargs("AWGAP=%d", RAND_AW_GAP)) ;
            if ($value$plusargs("WGAP=%d",  RAND_W_GAP)) ;
            if ($value$plusargs("BGAP=%d",  RAND_B_GAP)) ;
            $display("[TB] 随机响应模型: seed=%0d RLAT<=%0d RGAP<=%0d ARGAP<=%0d AWGAP<=%0d WGAP<=%0d BGAP<=%0d",
                     rnd_seed, RAND_R_LAT, RAND_R_GAP, RAND_AR_GAP,
                     RAND_AW_GAP, RAND_W_GAP, RAND_B_GAP);
        end

        rst_top = 1'b0;
        rst_dp  = 1'b0;
        repeat (12) @(posedge clk);
        // 复位保持; 由 run_cfg 按部分释放

        if (cfg_s == "all") begin
            run_cfg("generic_h4",  0, 1, 4);
            run_cfg("generic_h8",  0, 1, 8);
            run_cfg("ilook_c1_h4", 1, 1, 4);
            run_cfg("ilook_c4_h4", 1, 4, 4);
            run_cfg("ilook_c4_h8", 1, 4, 8);
            run_cfg("itab_c1_h4",  2, 1, 4);
            run_cfg("itab_c4_h4",  2, 4, 4);
            run_cfg("itab_c4_h8",  2, 4, 8);
        end else if (cfg_s == "generic_h4")  run_cfg("generic_h4",  0, 1, 4);
        else if (cfg_s == "generic_h8")      run_cfg("generic_h8",  0, 1, 8);
        else if (cfg_s == "ilook_c1_h4")     run_cfg("ilook_c1_h4", 1, 1, 4);
        else if (cfg_s == "ilook_c4_h4")     run_cfg("ilook_c4_h4", 1, 4, 4);
        else if (cfg_s == "ilook_c4_h8")     run_cfg("ilook_c4_h8", 1, 4, 8);
        else if (cfg_s == "itab_c1_h4")      run_cfg("itab_c1_h4",  2, 1, 4);
        else if (cfg_s == "itab_c4_h4")      run_cfg("itab_c4_h4",  2, 4, 4);
        else if (cfg_s == "itab_c4_h8")      run_cfg("itab_c4_h8",  2, 4, 8);
        else begin
            $display("TB_ERROR: unknown +cfg=%0s", cfg_s);
            $display("TB_RESULT: KERNEL=op13_fold -> FAIL");
            $finish;
        end

        // 收尾: 清 done -> 回 IDLE (FSM 修复路径的显式验证)
        if (part_s == "axi" || part_s == "both") begin
            rst_top = 1'b1; rst_dp = 1'b0;
            repeat (4) @(posedge clk);
            axi_lite_write(32'h00, 32'h0000_0000);
            axi_lite_read(32'h00, chk_r0);
            if (chk_r0 !== 32'h0000_0004) begin
                $display("TB_ERROR: 清 done 后期望 idle=1, 读回 %h", chk_r0);
                total_fail = total_fail + 1;
            end
        end

        $display("TB_SUMMARY: pass=%0d fail=%0d", total_pass, total_fail);
        if (total_fail == 0 && prot_errors == 0) begin
            $display("TB_RESULT: KERNEL=op13_fold -> PASS");
            $finish;
        end else begin
            if (prot_errors != 0)
                $display("TB_ERROR: 内存模型协议错误 %0d", prot_errors);
            $display("TB_RESULT: KERNEL=op13_fold -> FAIL");
            $finish;
        end
    end

    // 全局看门狗
    initial begin
        tw0 = 0;
        forever begin
            @(posedge clk);
            tw0 = tw0 + 1;
            if (tw0 > 20 * TIMEOUT) begin
                $display("TB_ERROR: global watchdog timeout");
                $display("TB_SUMMARY: pass=%0d fail=%0d", total_pass, total_fail + 1);
                $finish;
            end
        end
    end

endmodule
