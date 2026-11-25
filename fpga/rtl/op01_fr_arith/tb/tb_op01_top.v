// ============================================================================
// tb_op01_top.v -- OP-01 XRT kernel 顶层 tb (xsim)
//
// 组成:
//   1) 行为级 AXI4-Lite master BFM (寄存器写读, 逐事务应答)
//   2) 行为级 AXI4 slave 内存模型 (256-bit, 32B/beat, 固定延迟 4 拍, 支持反压,
//      burst LEN/RLAST/WLAST 协议检查, 读地址窗口统计; +RAND 开启确定性随机
//      响应延迟/反压 —— 复现真实 DDR 节拍下读引擎 bug, 见模型内注释)
//   3) 数据流监视器: 逐拍核对 R 捕获 / FIFO 出队配对 / 结果流 (定位坏数据进入点)
//   4) 测试: 装载 vectors/op01_fr_arith golden 向量, n=1000, op_sel=0..4 各跑一轮:
//      host 模拟写内存 -> AXI-Lite 写寄存器 -> start -> 等 done -> 清 done ->
//      读回 c 内存与期望文件比对
//
// 内存布局 (byte 地址, 1MB 窗口, word = 32B):
//   a: 0x0000_0000 (word 0..999)      b: 0x0001_0000 (word 2048..3047)
//   c: 0x0002_0000 + op*0x8000 (word 4096 + op*1024 ..)
//
// 退出: 全过打印 "TB_RESULT: PASS"; 任何失败打印 "TB_RESULT: FAIL"。
// plusargs: +VECTORS=<golden 向量目录> (默认 vectors/op01_fr_arith)
//           +WAVES  (dump VCD)
//           +RAND [+SEED=n +RLAT=n +RGAP=n +ARGAP=n +AWGAP=n +WGAP=n +BGAP=n]
//                 (随机响应延迟/反压, 固定种子确定性可重跑; 默认关闭=原固定节拍)
// ============================================================================
`timescale 1ns / 1ps

module tb_op01_top;

    // ------------------------------------------------------------------
    // 时钟/复位
    // ------------------------------------------------------------------
    reg ap_clk = 1'b0;
    reg ap_rst_n = 1'b0;
    always #5 ap_clk = ~ap_clk;                 // 100 MHz

    // ------------------------------------------------------------------
    // DUT
    // ------------------------------------------------------------------
    // AXI4-Lite
    reg  [31:0] s_axi_control_awaddr;
    reg         s_axi_control_awvalid;
    wire        s_axi_control_awready;
    reg  [31:0] s_axi_control_wdata;
    reg  [3:0]  s_axi_control_wstrb;
    reg         s_axi_control_wvalid;
    wire        s_axi_control_wready;
    wire [1:0]  s_axi_control_bresp;
    wire        s_axi_control_bvalid;
    wire        s_axi_control_bready;
    reg  [31:0] s_axi_control_araddr;
    reg         s_axi_control_arvalid;
    wire        s_axi_control_arready;
    wire [31:0] s_axi_control_rdata;
    wire [1:0]  s_axi_control_rresp;
    wire        s_axi_control_rvalid;
    wire        s_axi_control_rready;
    // AXI4 master -> 内存模型 (slave 侧)
    wire [63:0]  m_axi_gmem_AWADDR;
    wire [31:0]  m_axi_gmem_AWLEN;
    wire [2:0]   m_axi_gmem_AWSIZE;
    wire [1:0]   m_axi_gmem_AWBURST;
    wire [1:0]   m_axi_gmem_AWLOCK;
    wire [3:0]   m_axi_gmem_AWCACHE;
    wire [2:0]   m_axi_gmem_AWPROT;
    wire [3:0]   m_axi_gmem_AWQOS;
    wire         m_axi_gmem_AWVALID;
    wire         m_axi_gmem_AWREADY;
    wire [255:0] m_axi_gmem_WDATA;
    wire [31:0]  m_axi_gmem_WSTRB;
    wire         m_axi_gmem_WLAST;
    wire         m_axi_gmem_WVALID;
    wire         m_axi_gmem_WREADY;
    wire [1:0]   m_axi_gmem_BRESP;
    wire         m_axi_gmem_BVALID;
    wire         m_axi_gmem_BREADY;
    wire [63:0]  m_axi_gmem_ARADDR;
    wire [31:0]  m_axi_gmem_ARLEN;
    wire [2:0]   m_axi_gmem_ARSIZE;
    wire [1:0]   m_axi_gmem_ARBURST;
    wire [1:0]   m_axi_gmem_ARLOCK;
    wire [3:0]   m_axi_gmem_ARCACHE;
    wire [2:0]   m_axi_gmem_ARPROT;
    wire [3:0]   m_axi_gmem_ARQOS;
    wire         m_axi_gmem_ARVALID;
    wire         m_axi_gmem_ARREADY;
    wire [255:0] m_axi_gmem_RDATA;
    wire [1:0]   m_axi_gmem_RRESP;
    wire         m_axi_gmem_RLAST;
    wire         m_axi_gmem_RVALID;
    wire         m_axi_gmem_RREADY;

    op01_fr_arith_top dut (
        .ap_clk               (ap_clk),
        .ap_rst_n             (ap_rst_n),
        .s_axi_control_awaddr (s_axi_control_awaddr),
        .s_axi_control_awvalid(s_axi_control_awvalid),
        .s_axi_control_awready(s_axi_control_awready),
        .s_axi_control_wdata  (s_axi_control_wdata),
        .s_axi_control_wstrb  (s_axi_control_wstrb),
        .s_axi_control_wvalid (s_axi_control_wvalid),
        .s_axi_control_wready (s_axi_control_wready),
        .s_axi_control_bresp  (s_axi_control_bresp),
        .s_axi_control_bvalid (s_axi_control_bvalid),
        .s_axi_control_bready (s_axi_control_bready),
        .s_axi_control_araddr (s_axi_control_araddr),
        .s_axi_control_arvalid(s_axi_control_arvalid),
        .s_axi_control_arready(s_axi_control_arready),
        .s_axi_control_rdata  (s_axi_control_rdata),
        .s_axi_control_rresp  (s_axi_control_rresp),
        .s_axi_control_rvalid (s_axi_control_rvalid),
        .s_axi_control_rready (s_axi_control_rready),
        .m_axi_gmem_AWADDR    (m_axi_gmem_AWADDR),
        .m_axi_gmem_AWLEN     (m_axi_gmem_AWLEN),
        .m_axi_gmem_AWSIZE    (m_axi_gmem_AWSIZE),
        .m_axi_gmem_AWBURST   (m_axi_gmem_AWBURST),
        .m_axi_gmem_AWLOCK    (m_axi_gmem_AWLOCK),
        .m_axi_gmem_AWCACHE   (m_axi_gmem_AWCACHE),
        .m_axi_gmem_AWPROT    (m_axi_gmem_AWPROT),
        .m_axi_gmem_AWQOS     (m_axi_gmem_AWQOS),
        .m_axi_gmem_AWVALID   (m_axi_gmem_AWVALID),
        .m_axi_gmem_AWREADY   (m_axi_gmem_AWREADY),
        .m_axi_gmem_WDATA     (m_axi_gmem_WDATA),
        .m_axi_gmem_WSTRB     (m_axi_gmem_WSTRB),
        .m_axi_gmem_WLAST     (m_axi_gmem_WLAST),
        .m_axi_gmem_WVALID    (m_axi_gmem_WVALID),
        .m_axi_gmem_WREADY    (m_axi_gmem_WREADY),
        .m_axi_gmem_BRESP     (m_axi_gmem_BRESP),
        .m_axi_gmem_BVALID    (m_axi_gmem_BVALID),
        .m_axi_gmem_BREADY    (m_axi_gmem_BREADY),
        .m_axi_gmem_ARADDR    (m_axi_gmem_ARADDR),
        .m_axi_gmem_ARLEN     (m_axi_gmem_ARLEN),
        .m_axi_gmem_ARSIZE    (m_axi_gmem_ARSIZE),
        .m_axi_gmem_ARBURST   (m_axi_gmem_ARBURST),
        .m_axi_gmem_ARLOCK    (m_axi_gmem_ARLOCK),
        .m_axi_gmem_ARCACHE   (m_axi_gmem_ARCACHE),
        .m_axi_gmem_ARPROT    (m_axi_gmem_ARPROT),
        .m_axi_gmem_ARQOS     (m_axi_gmem_ARQOS),
        .m_axi_gmem_ARVALID   (m_axi_gmem_ARVALID),
        .m_axi_gmem_ARREADY   (m_axi_gmem_ARREADY),
        .m_axi_gmem_RDATA     (m_axi_gmem_RDATA),
        .m_axi_gmem_RRESP     (m_axi_gmem_RRESP),
        .m_axi_gmem_RLAST     (m_axi_gmem_RLAST),
        .m_axi_gmem_RVALID    (m_axi_gmem_RVALID),
        .m_axi_gmem_RREADY    (m_axi_gmem_RREADY)
    );

    // ------------------------------------------------------------------
    // AXI4 slave 内存模型: 1MB, word = 32B, 固定延迟 4 拍
    // ------------------------------------------------------------------
    reg [255:0] mem [0:32767];
    reg [31:0]  rd_win_lo = 32'd1;      // 读窗口统计 (lo>hi 时禁用)
    reg [31:0]  rd_win_hi = 32'd0;
    reg [31:0]  rd_win_hits = 32'd0;
    integer     prot_errors = 0;

    // ---- 读通道 AR/R ----
    reg [63:0] ar_addr_q;
    reg [7:0]  ar_len_q;
    reg        ar_pend = 1'b0;
    reg [7:0]  r_lat = 8'd0;
    reg        r_active = 1'b0;
    reg [31:0] r_widx = 32'd0;
    reg [8:0]  r_left = 9'd0;

    // ------------------------------------------------------------------
    // 随机化响应模型 (+RAND, 默认关闭 = 原固定延迟 4 拍行为不变)
    //
    // 2026-11-19 板级实证: 固定节拍内存模型下 1000/1000 全过, 真实 DDR/互连
    // 下 managed n=1000 出错 (first_bad=127) —— 行为级模型的响应节拍太规律,
    // 掩盖了读引擎在 burst 响应延迟/反压下的时序 bug。加确定性随机 (固定种子):
    //   AR->首拍 RVALID 延迟  1..(1+RAND_R_LAT) 拍
    //   burst 内相邻拍 gap    0..RAND_R_GAP     拍 (RVALID 拉低)
    //   burst 间 ARREADY 反压 0..RAND_AR_GAP    拍
    //   AWREADY 反压          0..RAND_AW_GAP    拍 (模拟 DDR 写竞争 -> c 积压)
    //   burst 内 WREADY 反压  0..RAND_W_GAP     拍
    //   BVALID 延迟           0..RAND_B_GAP     拍
    // plusargs: +RAND +SEED=n +RLAT=n +RGAP=n +ARGAP=n +AWGAP=n +WGAP=n +BGAP=n
    // ------------------------------------------------------------------
    reg     rand_mode = 1'b0;
    integer rnd_seed  = 32'h5EED_0001;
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

    assign m_axi_gmem_ARREADY = ~ar_pend && !r_active
                                && !(rand_mode && (ar_gap_cur != 8'd0));
    assign m_axi_gmem_RVALID  = r_active && !(rand_mode && (r_gap_cur != 8'd0));
    assign m_axi_gmem_RDATA   = mem[r_widx[14:0]];
    assign m_axi_gmem_RRESP   = 2'b00;
    assign m_axi_gmem_RLAST   = r_active && (r_left == 9'd1)
                                && !(rand_mode && (r_gap_cur != 8'd0));

    always @(posedge ap_clk) begin
        if (!ap_rst_n) begin
            ar_pend <= 1'b0; r_active <= 1'b0;
            r_lat <= 8'd0; r_left <= 9'd0; r_widx <= 32'd0;
        end else begin
            if (rand_mode) begin
                if (ar_gap_cur != 8'd0) ar_gap_cur <= ar_gap_cur - 8'd1;
                if (r_gap_cur  != 8'd0) r_gap_cur  <= r_gap_cur  - 8'd1;
            end
            if (m_axi_gmem_ARVALID && m_axi_gmem_ARREADY) begin
                if (m_axi_gmem_ARADDR[63:20] != 48'd0) begin
                    $display("[MEM][ERROR] ARADDR 超出 1MB 模型窗口: %h", m_axi_gmem_ARADDR);
                    prot_errors = prot_errors + 1;
                end
                if (m_axi_gmem_ARLEN[31:8] != 24'd0 || m_axi_gmem_ARSIZE != 3'd5
                    || m_axi_gmem_ARBURST != 2'b01) begin
                    $display("[MEM][ERROR] AR 属性非法: LEN=%h SIZE=%0d BURST=%b",
                             m_axi_gmem_ARLEN, m_axi_gmem_ARSIZE, m_axi_gmem_ARBURST);
                    prot_errors = prot_errors + 1;
                end
                ar_addr_q <= m_axi_gmem_ARADDR;
                ar_len_q  <= m_axi_gmem_ARLEN[7:0];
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
            if (r_active && m_axi_gmem_RVALID && m_axi_gmem_RREADY) begin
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

    // ---- 写通道 AW/W/B ----
    reg [63:0] aw_addr_q;
    reg [7:0]  aw_len_q;
    reg        aw_pend = 1'b0;
    reg        w_active = 1'b0;
    reg [31:0] w_widx = 32'd0;
    reg [8:0]  w_left = 9'd0;
    reg        b_pend = 1'b0;

    assign m_axi_gmem_AWREADY = ~aw_pend && !w_active && !b_pend
                                && !(rand_mode && (aw_gap_cur != 8'd0));
    assign m_axi_gmem_WREADY  = w_active && !(rand_mode && (w_gap_cur != 8'd0));
    assign m_axi_gmem_BVALID  = b_pend && !(rand_mode && (b_gap_cur != 8'd0));
    assign m_axi_gmem_BRESP   = 2'b00;

    always @(posedge ap_clk) begin
        if (!ap_rst_n) begin
            aw_pend <= 1'b0; w_active <= 1'b0; b_pend <= 1'b0;
            w_left <= 9'd0; w_widx <= 32'd0;
        end else begin
            if (rand_mode) begin
                if (aw_gap_cur != 8'd0) aw_gap_cur <= aw_gap_cur - 8'd1;
                if (w_gap_cur  != 8'd0) w_gap_cur  <= w_gap_cur  - 8'd1;
                if (b_gap_cur  != 8'd0) b_gap_cur  <= b_gap_cur  - 8'd1;
            end
            if (m_axi_gmem_AWVALID && m_axi_gmem_AWREADY) begin
                if (m_axi_gmem_AWADDR[63:20] != 48'd0) begin
                    $display("[MEM][ERROR] AWADDR 超出 1MB 模型窗口: %h", m_axi_gmem_AWADDR);
                    prot_errors = prot_errors + 1;
                end
                if (m_axi_gmem_AWLEN[31:8] != 24'd0 || m_axi_gmem_AWSIZE != 3'd5
                    || m_axi_gmem_AWBURST != 2'b01) begin
                    $display("[MEM][ERROR] AW 属性非法: LEN=%h SIZE=%0d BURST=%b",
                             m_axi_gmem_AWLEN, m_axi_gmem_AWSIZE, m_axi_gmem_AWBURST);
                    prot_errors = prot_errors + 1;
                end
                aw_addr_q <= m_axi_gmem_AWADDR;
                aw_len_q  <= m_axi_gmem_AWLEN[7:0];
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
            if (w_active && m_axi_gmem_WVALID && m_axi_gmem_WREADY) begin
                if (m_axi_gmem_WSTRB != 32'hFFFF_FFFF) begin
                    $display("[MEM][ERROR] WSTRB 非全 1: %h", m_axi_gmem_WSTRB);
                    prot_errors = prot_errors + 1;
                end
                if (w_left == 9'd1 && !m_axi_gmem_WLAST) begin
                    $display("[MEM][ERROR] 末拍缺 WLAST");
                    prot_errors = prot_errors + 1;
                end
                if (w_left != 9'd1 && m_axi_gmem_WLAST) begin
                    $display("[MEM][ERROR] 非末拍出现 WLAST");
                    prot_errors = prot_errors + 1;
                end
                mem[w_widx[14:0]] <= m_axi_gmem_WDATA;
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
            if (m_axi_gmem_BVALID && m_axi_gmem_BREADY) begin
                b_pend <= 1'b0;
                if (rand_mode)
                    aw_gap_cur <= $dist_uniform(rnd_seed, 0, RAND_AW_GAP);
            end
        end
    end

    // ------------------------------------------------------------------
    // AXI4-Lite master BFM
    // ------------------------------------------------------------------
    assign s_axi_control_bready = 1'b1;
    assign s_axi_control_rready = 1'b1;

    // ⚠ 2026-11-18 上板实证: 真实互连送来绝对地址 (CU 基址 + 偏移), RTL 按
    //    低 12 位译码。BFM 必须同样发绝对地址, 否则仿真永远抓不到译码 bug。
    localparam [31:0] CU_BASE = 32'h0101_0000;

    task axi_lite_write(input [31:0] addr, input [31:0] data);
        reg aw_done, w_done;
        begin
            @(posedge ap_clk);
            s_axi_control_awvalid <= 1'b1;
            s_axi_control_awaddr  <= CU_BASE + addr;
            s_axi_control_wvalid  <= 1'b1;
            s_axi_control_wdata   <= data;
            s_axi_control_wstrb   <= 4'hF;
            aw_done = 1'b0; w_done = 1'b0;
            while (!(aw_done && w_done)) begin
                @(posedge ap_clk);
                if (s_axi_control_awvalid && s_axi_control_awready) begin
                    aw_done = 1'b1;
                    s_axi_control_awvalid <= 1'b0;
                end
                if (s_axi_control_wvalid && s_axi_control_wready) begin
                    w_done = 1'b1;
                    s_axi_control_wvalid <= 1'b0;
                end
            end
            @(posedge ap_clk);
            while (!s_axi_control_bvalid) @(posedge ap_clk);
        end
    endtask

    task axi_lite_read(input [31:0] addr, output [31:0] data);
        begin
            @(posedge ap_clk);
            s_axi_control_arvalid <= 1'b1;
            s_axi_control_araddr  <= CU_BASE + addr;
            @(posedge ap_clk);
            while (!(s_axi_control_arvalid && s_axi_control_arready))
                @(posedge ap_clk);
            s_axi_control_arvalid <= 1'b0;
            @(posedge ap_clk);
            while (!s_axi_control_rvalid) @(posedge ap_clk);
            data = s_axi_control_rdata;
        end
    endtask

    // ------------------------------------------------------------------
    // 测试序列
    // ------------------------------------------------------------------
    localparam integer N_TEST = 1000;
    localparam [31:0] A_BASE = 32'h0000_0000;
    localparam [31:0] B_BASE = 32'h0001_0000;
    localparam [31:0] C_BASE = 32'h0002_0000;

    reg [8*256:1] vdir;
    reg [8*256:1] fpath;
    reg [255:0]   exp_mem [0:N_TEST-1];
    integer       op_fail [0:4];
    integer       op_cycles [0:4];
    integer       g_fail;
    reg [31:0]    rdata;

    task load_file(input [8*64:1] fname, input integer wlo, input integer whi);
        begin
            $sformat(fpath, "%0s/%0s", vdir, fname);
            $readmemh(fpath, exp_mem, wlo, whi);   // 复用 exp_mem 作装载缓冲
        end
    endtask

    task clear_region(input integer wlo, input integer whi);
        integer i;
        begin
            for (i = wlo; i <= whi; i = i + 1) mem[i] = 256'd0;
        end
    endtask

    task copy_into_mem(input integer wlo, input integer whi);
        integer i;
        begin
            for (i = wlo; i <= whi; i = i + 1) mem[i] = exp_mem[i - wlo];
        end
    endtask

    // ------------------------------------------------------------------
    // 数据流监视器 (层级引用 DUT): 逐拍核对三个环节, 定位坏数据进入点
    //   1) R 捕获: push_a/push_b 拍写入 FIFO 的值 == 模型该拍应送的正确流数据
    //   2) FIFO 出队: op_pop 拍 a_rdata/b_rdata == 该配对序号的正确流数据
    //   3) 结果流: res_fire 拍 res_data == golden 结果 (按 results_seen 序)
    // 默认开启, 仅在失配时打印; 计数在 run_one 每轮清零
    // ------------------------------------------------------------------
    reg [255:0] exp_all [0:5*1000-1];   // op*1000 + i -> golden 结果 (5 ops)
    reg         mon_en    = 1'b0;
    integer     mon_op    = 0;
    integer     mon_a_idx = 0;          // 已捕获 a 拍数 (期望下一拍序号)
    integer     mon_b_idx = 0;
    integer     mon_pair  = 0;          // 已出队配对数
    integer     mon_err   = 0;

    task load_exp(input integer opidx, input [8*64:1] fname);
        begin
            $sformat(fpath, "%0s/%0s", vdir, fname);
            $readmemh(fpath, exp_all, opidx*1000, opidx*1000+N_TEST-1);
        end
    endtask

    // NOTE: 层级引用 DUT 内部信号 —— post-synth 网表仿真 (-d POSTSYNTH) 下内部
    // 名字不存在, 编译期剔除; 计数校验一并剔除 (见 run_one)
`ifndef POSTSYNTH
    always @(posedge ap_clk) begin
        if (mon_en) begin
            // 1) R 捕获监视
            if (dut.rd_r_fire) begin
                if (!dut.rd_is_b) begin
                    if (dut.m_axi_gmem_RDATA !== mem[mon_a_idx]) begin
                        $display("[MON][ERROR] t=%0t a-beat #%0d 捕获 exp=%h got=%h",
                                 $time, mon_a_idx, mem[mon_a_idx], dut.m_axi_gmem_RDATA);
                        mon_err = mon_err + 1;
                    end
                    mon_a_idx = mon_a_idx + 1;
                end else begin
                    if (dut.m_axi_gmem_RDATA !== mem[2048+mon_b_idx]) begin
                        $display("[MON][ERROR] t=%0t b-beat #%0d 捕获 exp=%h got=%h",
                                 $time, mon_b_idx, mem[2048+mon_b_idx], dut.m_axi_gmem_RDATA);
                        mon_err = mon_err + 1;
                    end
                    mon_b_idx = mon_b_idx + 1;
                end
            end
            // 2) FIFO 出队配对监视
            if (dut.op_pop_a) begin
                if (dut.a_rdata !== mem[mon_pair]) begin
                    $display("[MON][ERROR] t=%0t pop pair #%0d a exp=%h got=%h",
                             $time, mon_pair, mem[mon_pair], dut.a_rdata);
                    mon_err = mon_err + 1;
                end
                if (dut.need_b && dut.b_rdata !== mem[2048+mon_pair]) begin
                    $display("[MON][ERROR] t=%0t pop pair #%0d b exp=%h got=%h",
                             $time, mon_pair, mem[2048+mon_pair], dut.b_rdata);
                    mon_err = mon_err + 1;
                end
                mon_pair = mon_pair + 1;
            end
            // 3) 结果流监视
            if (dut.res_fire) begin
                if (dut.res_data !== exp_all[mon_op*1000 + dut.results_seen]) begin
                    $display("[MON][ERROR] t=%0t result #%0d exp=%h got=%h",
                             $time, dut.results_seen,
                             exp_all[mon_op*1000 + dut.results_seen], dut.res_data);
                    mon_err = mon_err + 1;
                end
            end
        end
    end
`endif  // !POSTSYNTH

    // 单个 op 的完整一轮
    task run_one(input integer opidx);
        integer i, k, fails, first_bad;
        reg [255:0] ev, gv;
        reg [31:0]  cbase_w;
        reg done_seen, idle_ok;
        begin
            cbase_w = (C_BASE >> 5) + opidx * 1024;

            // ---- 0) 数据流监视器复位 ----
            mon_op    = opidx;
            mon_a_idx = 0;
            mon_b_idx = 0;
            mon_pair  = 0;
            mon_err   = 0;

            // ---- 1) host 模拟写内存 ----
            // a 侧: op4 用 tomont_in (canonical), 其余用 a.hex
            if (opidx == 4) load_file("tomont_in.hex", 0, N_TEST-1);
            else            load_file("a.hex",         0, N_TEST-1);
            copy_into_mem(0, N_TEST-1);
            // b 侧: op0/1/2 装载 b.hex; op3/4 填 0 (kernel 不得读 b)
            if (opidx <= 2) begin
                load_file("b.hex", 0, N_TEST-1);
                copy_into_mem(2048, 2048+N_TEST-1);
            end else begin
                clear_region(2048, 2048+N_TEST-1);
            end
            clear_region(cbase_w, cbase_w+N_TEST-1);

            // 读窗口: op3/4 监控 b 区, 应为 0 次
            if (opidx >= 3) begin rd_win_lo = 2048; rd_win_hi = 3047; end
            else            begin rd_win_lo = 32'd1; rd_win_hi = 32'd0; end
            rd_win_hits = 32'd0;

            // ---- 2) AXI-Lite 写控制寄存器 ----
            axi_lite_write(32'h10, A_BASE);
            axi_lite_write(32'h14, 32'd0);
            axi_lite_write(32'h18, B_BASE);
            axi_lite_write(32'h1C, 32'd0);
            axi_lite_write(32'h20, C_BASE + opidx * 32'h8000);
            axi_lite_write(32'h24, 32'd0);
            axi_lite_write(32'h28, N_TEST);
            axi_lite_write(32'h2C, opidx);

            // 寄存器回读校验
            axi_lite_read(32'h00, rdata);
            if (!$test$plusargs("CONN")) begin
                if (rdata !== 32'h0000_0004) begin
                    $display("[REG][ERROR] 0x00 初始态期望 idle=1, 读回 %h", rdata);
                    op_fail[opidx] = op_fail[opidx] + 1;
                end
            end else begin
                // +CONN 连续 run: 首轮 IDLE(0x4), 后续轮 S_DONE(0x2)
                if (rdata !== 32'h0000_0004 && rdata !== 32'h0000_0002) begin
                    $display("[REG][ERROR] 0x00 初始态期望 idle/done, 读回 %h", rdata);
                    op_fail[opidx] = op_fail[opidx] + 1;
                end
            end
            axi_lite_read(32'h10, rdata);
            if (rdata !== A_BASE)                 op_fail[opidx] = op_fail[opidx] + 1;
            axi_lite_read(32'h18, rdata);
            if (rdata !== B_BASE)                 op_fail[opidx] = op_fail[opidx] + 1;
            axi_lite_read(32'h20, rdata);
            if (rdata !== C_BASE + opidx*32'h8000) op_fail[opidx] = op_fail[opidx] + 1;
            axi_lite_read(32'h28, rdata);
            if (rdata !== N_TEST)                 op_fail[opidx] = op_fail[opidx] + 1;
            axi_lite_read(32'h2C, rdata);
            if (rdata !== opidx)                  op_fail[opidx] = op_fail[opidx] + 1;

            // ---- 3) start ----
            axi_lite_write(32'h00, 32'h0000_0001);
            k = 0; done_seen = 1'b0; idle_ok = 1'b0;
            while (k < 200000 && !done_seen) begin
                axi_lite_read(32'h00, rdata);
                if (rdata[1]) done_seen = 1'b1;
                k = k + 1;
            end
            op_cycles[opidx] = k;
            if (!done_seen) begin
                $display("[OP%0d][ERROR] 等待 done 超时 (200k 次轮询)", opidx);
                op_fail[opidx] = op_fail[opidx] + 1;
            end else if (rdata[2]) begin
                $display("[OP%0d][ERROR] done=1 时 idle 应为 0, 读回 %h", opidx, rdata);
                op_fail[opidx] = op_fail[opidx] + 1;
            end
            // ---- 4) 清 done -> 回 idle ----
            // +CONN: 跳过清 done, 下一轮 start 从 S_DONE 直接启动 (复刻 mp17 板上
            // 连续 managed run 的 v3 S_DONE-start 路径)
            if (!$test$plusargs("CONN")) begin
                axi_lite_write(32'h00, 32'h0000_0000);
                axi_lite_read(32'h00, rdata);
                idle_ok = (rdata === 32'h0000_0004);
                if (!idle_ok) begin
                    $display("[OP%0d][ERROR] 清 done 后期望 idle=1, 读回 %h", opidx, rdata);
                    op_fail[opidx] = op_fail[opidx] + 1;
                end
            end

            // ---- 5) 读回 c 并比对期望 ----
            if (opidx == 0)      load_file("add_expect.hex",      0, N_TEST-1);
            else if (opidx == 1) load_file("sub_expect.hex",      0, N_TEST-1);
            else if (opidx == 2) load_file("mul_expect.hex",      0, N_TEST-1);
            else if (opidx == 3) load_file("frommont_expect.hex", 0, N_TEST-1);
            else                 load_file("tomont_expect.hex",   0, N_TEST-1);

            fails = 0; first_bad = -1;
            for (i = 0; i < N_TEST; i = i + 1) begin
                ev = exp_mem[i];
                gv = mem[cbase_w + i];
                if (gv !== ev) begin
                    if (fails < 8)
                        $display("[OP%0d][MISMATCH] idx=%0d exp=%h got=%h",
                                 opidx, i, ev, gv);
                    if (first_bad < 0) first_bad = i;
                    fails = fails + 1;
                end
            end
            op_fail[opidx] = op_fail[opidx] + fails;

            // op3/4: b 区不得有读事务
            if (opidx >= 3) begin
                if (rd_win_hits != 32'd0) begin
                    $display("[OP%0d][ERROR] op_sel=3/4 应跳过 b 读, 实测 b 区读 beat 数=%0d",
                             opidx, rd_win_hits);
                    op_fail[opidx] = op_fail[opidx] + 1;
                end
            end

            // 数据流监视: 流完整性 (拍数) + 逐拍失配计数
`ifndef POSTSYNTH
            if (mon_a_idx !== N_TEST) begin
                $display("[OP%0d][ERROR] a 流拍数 %0d != %0d (burst 丢/多拍)",
                         opidx, mon_a_idx, N_TEST);
                op_fail[opidx] = op_fail[opidx] + 1;
            end
            if (opidx <= 2 && mon_b_idx !== N_TEST) begin
                $display("[OP%0d][ERROR] b 流拍数 %0d != %0d (burst 丢/多拍)",
                         opidx, mon_b_idx, N_TEST);
                op_fail[opidx] = op_fail[opidx] + 1;
            end
            if (opidx >= 3 && mon_b_idx !== 0) begin
                $display("[OP%0d][ERROR] op3/4 不应有 b 流拍数 %0d", opidx, mon_b_idx);
                op_fail[opidx] = op_fail[opidx] + 1;
            end
            if (mon_pair !== N_TEST) begin
                $display("[OP%0d][ERROR] 出队配对数 %0d != %0d", opidx, mon_pair, N_TEST);
                op_fail[opidx] = op_fail[opidx] + 1;
            end
            if (mon_err != 0) begin
                $display("[OP%0d][ERROR] 数据流监视失配 %0d 处 (见 [MON][ERROR])",
                         opidx, mon_err);
                op_fail[opidx] = op_fail[opidx] + mon_err;
            end
`endif  // !POSTSYNTH

            if (op_fail[opidx] == 0)
                $display("[OP%0d] %s: PASS (%0d 组, %0d 次轮询内完成)",
                         opidx, op_name(opidx), N_TEST, k);
            else
                $display("[OP%0d] %s: FAIL (%0d 处错误, 首错 idx=%0d)",
                         opidx, op_name(opidx), op_fail[opidx], first_bad);
        end
    endtask

    function [8*16:1] op_name(input integer opidx);
        begin
            case (opidx)
                0: op_name = "add      ";
                1: op_name = "sub      ";
                2: op_name = "mul      ";
                3: op_name = "from_mont";
                4: op_name = "to_mont  ";
                default: op_name = "?????    ";
            endcase
        end
    endfunction

    // ------------------------------------------------------------------
    // 主流程
    // ------------------------------------------------------------------
    integer opidx;
    integer total_fail;
    integer only_op = -1;   // +ONLY=n: 只跑 op=n (网表仿真提速); -1 = 全部 5 op

    initial begin
        if ($test$plusargs("WAVES")) begin
            $dumpfile("tb_op01_top.vcd");
            $dumpvars(0, tb_op01_top);
        end
        if (!$value$plusargs("VECTORS=%s", vdir))
            vdir = "vectors/op01_fr_arith";
        $display("[TB] golden 向量目录: %0s", vdir);

        // 随机化响应模型配置 (+RAND 开启; 参数可覆盖, 默认写侧反压偏强模拟 DDR)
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

        // 预载 5 个 op 的 golden 结果 (数据流监视器逐拍核对用)
        load_exp(0, "add_expect.hex");
        load_exp(1, "sub_expect.hex");
        load_exp(2, "mul_expect.hex");
        load_exp(3, "frommont_expect.hex");
        load_exp(4, "tomont_expect.hex");

        g_fail = 0;
        for (opidx = 0; opidx < 5; opidx = opidx + 1) op_fail[opidx] = 0;

        // 复位
        ap_rst_n = 1'b0;
        s_axi_control_awvalid = 1'b0; s_axi_control_wvalid = 1'b0;
        s_axi_control_arvalid = 1'b0;
        repeat (10) @(posedge ap_clk);
        ap_rst_n = 1'b1;
        repeat (5) @(posedge ap_clk);
        mon_en = 1'b1;

        // 5 个 op 各跑一轮 (+ONLY=n 只跑单个 op, 网表仿真提速用)
        // +CONN: 该 op 连跑两轮且不清 done (复刻 mp17 板上 S_DONE-start 连续 run)
        if ($value$plusargs("ONLY=%d", only_op)) begin
            run_one(only_op);
            if ($test$plusargs("CONN")) run_one(only_op);
        end else begin
            for (opidx = 0; opidx < 5; opidx = opidx + 1) begin
                run_one(opidx);
            end
        end

        total_fail = g_fail;
        for (opidx = 0; opidx < 5; opidx = opidx + 1) total_fail = total_fail + op_fail[opidx];
        if (prot_errors != 0) total_fail = total_fail + prot_errors;

        $display("==================================================");
        for (opidx = 0; opidx < 5; opidx = opidx + 1)
            $display("[TB] op%0d (%s): %s", opidx, op_name(opidx),
                     (op_fail[opidx] == 0) ? "PASS" : "FAIL");
        if (prot_errors != 0)
            $display("[TB] 内存模型协议错误: %0d", prot_errors);
        if (total_fail == 0) begin
            $display("[TB] TB_RESULT: PASS (5/5 op x %0d 组全过, stub/真模块见运行日志)", N_TEST);
        end else begin
            $display("[TB] TB_RESULT: FAIL (总错误 %0d)", total_fail);
        end
        $display("==================================================");
        $finish;
    end

    // 全局看门狗
    initial begin
        #100_000_000;   // 100 ms sim time (10M cycles) —— 固定延迟 <1 ms, 随机延迟约数 ms
        $display("[TB][ERROR] 全局看门狗超时");
        $display("[TB] TB_RESULT: FAIL (watchdog)");
        $finish;
    end

endmodule
