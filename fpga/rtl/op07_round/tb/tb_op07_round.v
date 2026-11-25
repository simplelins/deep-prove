// tb_op07_round.v -- OP-07 round-mode 轮引擎 kernel testbench (xsim)
//
// 契约: fpga/docs/ARCH_OP05_M3.md §5 (M4 round-mode)
//
// plusargs:
//   +cfg=<tag>|all   (default all; tag 见 cfg 表)
//   +part=axi|dp|both (default both)
//        axi: 完整 kernel 路径 (AXI-Lite 配置 + 行为级 HBM + done 轮询 + 回读比对)
//        dp : 直驱 op07_round 流式核 (吞吐/II 实测 + 轮消息逐位比对)
//   +vecdir=<path>   (default ../vectors/op07_round)
//
// 向量 (vectors/gen_vectors_round.py 生成; golden = 裸模运算, 三方互检 +
// 真实 CPU prover 对拍):
//   <tag>/f{j}.hex  <tag>/sched.hex  <tag>/sched.txt  <tag>/round_msg.txt
//
// 内存布局 (行为级 HBM, 32B word 寻址):
//   word 0            : 调度表 (2*M words)
//   word (1+j)*STRIDE : 表槽 j (STRIDE=1024 words)
//   word 10*STRIDE    : 输出区 (D+1 words)
//
// DP 模式 s_tab 供给 (与核的捕获流水对齐): 核消费拍 E 弹出、E+1 拍采样,
//   故 tb 在 consume 后一拍 (consume_d) 才推进呈现指针 —— 呈现词在 E 与
//   E+1 两拍保持不变。
//
// 判分: TB_RESULT 行 (脚本 grep); II 统计: 总周期/已消费对。
`timescale 1ns / 1ps
`include "fr_pkg.vh"

module tb_op07_round;

    localparam integer CLK_HI   = 5;      // 100 MHz
    localparam integer STRIDE   = 1024;   // 每表内存区 (words)
    localparam integer OUT_W    = 10*STRIDE;
    localparam integer MEM_W    = 1<<20;
    localparam integer MUL_LAT  = 24;
    localparam integer TIMEOUT  = 4000000;

    // ---------------------------------------------------------------- clock/reset
    reg clk = 1'b0;
    always #(CLK_HI) clk = ~clk;

    reg rst_top = 1'b0;
    reg rst_dp  = 1'b0;
    integer cyc = 0;
    always @(posedge clk) cyc <= cyc + 1;

    // ---------------------------------------------------------------- plusargs
    string  cfg_str  = "all";
    string  part_str = "both";
    string  vecdir   = "../vectors/op07_round";

    integer total_pass = 0;
    integer total_fail = 0;
    integer i, j, tw0;

    // ---------------------------------------------------------------- 行为级 HBM
    reg [255:0] mem [0:MEM_W-1];
    reg [255:0] exp_msg [0:6];
    reg [255:0] sw [0:15];          // 调度表 (dp 直驱用)

    // ---------------------------------------------------------------- DUT 连线 (AXI)
    reg         axil_awvalid = 1'b0;
    reg [31:0]  axil_awaddr  = 32'd0;
    reg         axil_wvalid  = 1'b0;
    reg [31:0]  axil_wdata   = 32'd0;
    reg [3:0]   axil_wstrb   = 4'd0;
    reg         axil_bready  = 1'b0;
    reg         axil_arvalid = 1'b0;
    reg [31:0]  axil_araddr  = 32'd0;
    reg         axil_rready  = 1'b1;
    wire        axil_awready, axil_wready, axil_bvalid;
    wire [1:0]  axil_bresp;
    wire        axil_arready, axil_rvalid;
    wire [31:0] axil_rdata;
    wire [1:0]  axil_rresp;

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

    op07_round_top dut (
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
    // 板级实证修复 (2026-11-18): 互连送绝对地址 (CU 基址 0x0101_0000 + 偏移),
    // BFM 必须发绝对地址 —— 否则仿真永远抓不到 kernel 低 12 位译码类 bug。
    localparam [31:0] CU_BASE = 32'h0101_0000;
    task axil_wr;
        input [31:0] a;
        input [31:0] d;
        begin
            @(negedge clk);
            axil_awvalid = 1'b1;  axil_awaddr = CU_BASE + a;
            axil_wvalid  = 1'b1;  axil_wdata  = d;  axil_wstrb = 4'hF;
            @(negedge clk);
            axil_awvalid = 1'b0;
            axil_wvalid  = 1'b0;
            axil_wstrb   = 4'h0;
            axil_bready  = 1'b1;
            forever begin
                @(posedge clk);
                if (axil_bvalid === 1'b1)
                    break;
            end
            @(negedge clk);
            axil_bready = 1'b0;
        end
    endtask

    task axil_rd;
        input  [31:0] a;
        output [31:0] d;
        begin
            @(negedge clk);
            axil_arvalid = 1'b1;  axil_araddr = CU_BASE + a;
            @(negedge clk);
            axil_arvalid = 1'b0;
            forever begin
                @(posedge clk);
                if (axil_rvalid === 1'b1) begin
                    d = axil_rdata;
                    break;
                end
            end
        end
    endtask

    // ---------------------------------------------------------------- m_axi 从端模型
    reg        r_v      = 1'b0;
    reg [63:0] r_addr_q = 64'd0;
    reg [7:0]  r_len_q  = 8'd0;
    reg [7:0]  r_cnt_q  = 8'd0;
    reg        w_bv     = 1'b0;
    reg [63:0] w_addr_q = 64'd0;

    assign m_awready = 1'b1;
    assign m_wready  = 1'b1;
    assign m_bvalid  = w_bv;
    assign m_bresp   = 2'b00;
    assign m_arready = 1'b1;
    assign m_rvalid  = r_v;
    assign m_rdata   = mem[r_addr_q[24:5]];
    assign m_rresp   = 2'b00;
    assign m_rlast   = r_v && (r_cnt_q == r_len_q);

    wire ar_fire = m_arvalid && m_arready;
    wire r_fire  = m_rvalid  && m_rready;

    always @(posedge clk) begin
        if (!rst_top) begin
            r_v <= 1'b0;
        end else begin
            if (ar_fire) begin
                r_addr_q <= m_araddr;
                r_len_q  <= m_arlen[7:0];
                r_cnt_q  <= 8'd0;
                r_v      <= 1'b1;
            end else if (r_fire) begin
                if (m_rlast) begin
                    r_v <= 1'b0;
                end else begin
                    r_cnt_q  <= r_cnt_q + 8'd1;
                    r_addr_q <= r_addr_q + 64'd32;
                end
            end
        end
    end

    always @(posedge clk) begin
        if (!rst_top) begin
            w_bv <= 1'b0;
        end else begin
            if (m_awvalid && m_awready)
                w_addr_q <= m_awaddr;
            if (m_wvalid && m_wready) begin
                mem[w_addr_q[24:5]] <= m_wdata;
                w_addr_q <= w_addr_q + 64'd32;
                if (m_wlast)
                    w_bv <= 1'b1;
            end
            if (w_bv && m_bready)
                w_bv <= 1'b0;
        end
    end

    // ---------------------------------------------------------------- dp 直驱 DUT
    reg [5:0]    dp_nvars  = 6'd4;
    reg [2:0]    dp_maxdeg = 3'd2;
    reg [3:0]    dp_mono   = 4'd1;
    reg [2047:0] dp_sched_c;
    reg [511:0]  dp_sched_meta;
    reg          dp_start = 1'b0;
    reg [2047:0] dp_tab;
    wire         dp_consume;
    wire         dp_m_valid;
    wire [255:0] dp_m_data;
    wire         dp_done;
    wire         dp_pass_start;
    wire [3:0]   dp_pass_idx;
    wire [31:0]  dp_cycles;
    wire [31:0]  dp_pairs;

    op07_round #(
        .MUL_LAT (MUL_LAT),
        .WAVESZ  (8),
        .MAXM    (8)
    ) dut_dp (
        .clk            (clk),
        .rst_n          (rst_dp),
        .run_start      (dp_start),
        .n_vars         (dp_nvars),
        .max_degree     (dp_maxdeg),
        .num_mono       (dp_mono),
        .sched_c_bus    (dp_sched_c),
        .sched_meta_bus (dp_sched_meta),
        .s_valid        (1'b1),          // tb 恒供给 (指针守卫)
        .s_consume      (dp_consume),
        .s_tab          (dp_tab),
        .m_valid        (dp_m_valid),
        .m_ready        (1'b1),
        .m_data         (dp_m_data),
        .run_done       (dp_done),
        .pass_start     (dp_pass_start),
        .pass_idx       (dp_pass_idx),
        .dbg_run_cycles (dp_cycles),
        .dbg_pairs      (dp_pairs)
    );

    // tb 供给指针: 每槽一个; consume 后一拍推进 (见文件头对齐注记)
    integer tb_ptr [0:7];
    reg     consume_d = 1'b0;
    reg [8:0] dp_size;              // 2^nvars (≤ 256)
    reg [255:0] tab_word [0:7];

    always @(posedge clk) begin
        if (!rst_dp) begin
            consume_d <= 1'b0;
        end else begin
            consume_d <= dp_consume;
            if (consume_d) begin
                for (j = 0; j < 8; j = j + 1)
                    if (tb_ptr[j] < dp_size)
                        tb_ptr[j] = tb_ptr[j] + 1;
            end
            if (dp_pass_start) begin
                for (j = 0; j < 8; j = j + 1)
                    tb_ptr[j] = 0;
            end
            for (j = 0; j < 8; j = j + 1)
                tab_word[j] = (tb_ptr[j] < dp_size) ?
                              mem[(1+j)*STRIDE + tb_ptr[j]] : 256'd0;
        end
    end

    always @(*) begin
        dp_tab = {tab_word[7], tab_word[6], tab_word[5], tab_word[4],
                  tab_word[3], tab_word[2], tab_word[1], tab_word[0]};
    end

    // dp 输出监视 (run_done 为单拍脉冲, 锁存)
    integer dp_got  = 0;
    integer dp_fail = 0;
    reg done_seen = 1'b0;
    reg [255:0] dp_out [0:6];

    always @(posedge clk) begin
        if (rst_dp) begin
            if (dp_done)
                done_seen = 1'b1;
            if (dp_m_valid) begin
                dp_out[dp_got] <= dp_m_data;
                dp_got = dp_got + 1;
            end
        end
    end

    // ---------------------------------------------------------------- 配置任务
    task load_vec;
        input integer nv;
        input integer kk;
        input integer dd;
        input integer mm;
        input string  cfg;
        integer cnt, nw;
        begin
            cnt = 1 << nv;
            nw = 2*mm;
            for (j = 0; j < 16; j = j + 1)
                sw[j] = 256'd0;
            $readmemh($sformatf("%0s/%0s/sched.hex", vecdir, cfg), sw, 0, nw-1);
            for (j = 0; j < 8; j = j + 1)
                $readmemh($sformatf("%0s/%0s/f%0d.hex", vecdir, cfg, j),
                          mem, (1+j)*STRIDE, (1+j)*STRIDE + cnt - 1);
            $readmemh($sformatf("%0s/%0s/round_msg.txt", vecdir, cfg),
                      exp_msg, 0, dd);
            // AXI 侧调度表放入 word 0..
            for (j = 0; j < nw; j = j + 1)
                mem[j] = sw[j];
            if ((^mem[0]) === 1'bx || (^exp_msg[0]) === 1'bx || (^sw[0]) === 1'bx)
                $fatal(1, "TB_ERROR: vector load failed for %0s (vecdir=%0s)", cfg, vecdir);
        end
    endtask

    // ---------------- AXI 模式 ----------------
    task axi_run;
        input integer nv;
        input integer kk;
        input integer dd;
        input integer mm;
        input string  cfg;
        integer cnt, start_c, done_c, poll_tw, got;
        real rate;
        reg [31:0] r0;
        reg [255:0] v_got;
        integer errs;
        begin
            cnt = 1 << nv;

            axil_wr(32'h0000_0000, 32'h0000_0000);

            axil_wr(32'h0000_0010, 32'h0000_0000);            // sched @ word 0
            axil_wr(32'h0000_0014, 32'h0000_0000);
            for (j = 0; j < 8; j = j + 1) begin               // tbl_j @ (1+j)*STRIDE
                axil_wr(32'h0000_0018 + 8*j, 32'((1+j)*STRIDE*32));
                axil_wr(32'h0000_001C + 8*j, 32'h0000_0000);
            end
            axil_wr(32'h0000_0058, nv);
            axil_wr(32'h0000_005C, kk);
            axil_wr(32'h0000_0060, dd);
            axil_wr(32'h0000_0064, mm);
            axil_wr(32'h0000_0068, OUT_W*32);
            axil_wr(32'h0000_006C, 32'h0000_0000);

            axil_rd(32'h0000_0058, r0);
            if (r0 != nv) begin
                $display("TB_ERROR: cfg=%0s reg 0x58 readback %0d != %0d", cfg, r0, nv);
                total_fail = total_fail + 1;
                return;
            end

            start_c = cyc;
            axil_wr(32'h0000_0000, 32'h0000_0001);
            poll_tw = 0;
            forever begin
                axil_rd(32'h0000_0000, r0);
                if (r0[1] === 1'b1)
                    break;
                if ((cyc - start_c) > TIMEOUT) begin
                    $display("TB_ERROR: cfg=%0s AXI run timeout (> %0d cycles)", cfg, TIMEOUT);
                    total_fail = total_fail + 1;
                    return;
                end
            end
            done_c = cyc;
            rate = (cnt >> 1) * mm;
            rate = rate / (done_c - start_c);

            errs = 0;
            for (got = 0; got <= dd; got = got + 1) begin
                v_got = mem[OUT_W + got];
                if (v_got !== exp_msg[got]) begin
                    if (errs < 3)
                        $display("FAIL axi cfg=%0s u=%0d exp=%h got=%h xor=%h",
                                 cfg, got, exp_msg[got], v_got, exp_msg[got] ^ v_got);
                    errs = errs + 1;
                end
            end
            if (errs == 0) begin
                $display("TB_ROUND_AXI: cfg=%0s pairs=%0d passes=%0d cycles=%0d pairs_per_cyc=%e -> PASS",
                         cfg, cnt >> 1, mm, done_c - start_c, rate);
                total_pass = total_pass + 1;
            end else begin
                $display("TB_ROUND_AXI: cfg=%0s cycles=%0d -> FAIL (%0d/%0d words mismatch)",
                         cfg, done_c - start_c, errs, dd+1);
                total_fail = total_fail + 1;
            end
            $display("TB_RESULT: KERNEL=op07_round PART=axi CFG=%0s -> %0s",
                     cfg, (errs == 0) ? "PASS" : "FAIL");

            axil_wr(32'h0000_0000, 32'h0000_0000);
        end
    endtask

    // ---------------- DP 模式 ----------------
    task dp_run;
        input integer nv;
        input integer kk;
        input integer dd;
        input integer mm;
        input string  cfg;
        integer cnt, start_c, done_c, tw, u;
        integer npairs;
        reg [2047:0] flat_c;
        reg [511:0] flat_m;
        begin
            cnt    = 1 << nv;
            npairs = cnt >> 1;

            dp_nvars  = nv[5:0];
            dp_maxdeg = dd[2:0];
            dp_mono   = mm[3:0];
            dp_size   = cnt[9:0];
            flat_c = 2048'd0; flat_m = 512'd0;
            for (u = 0; u < 8; u = u + 1) begin
                flat_c[256*u +: 256] = sw[2*u];
                flat_m[64*u  +: 64]  = sw[2*u+1][63:0];
            end
            dp_sched_c    = flat_c;
            dp_sched_meta = flat_m;

            dp_got  = 0;
            dp_fail = 0;
            for (u = 0; u < 7; u = u + 1)
                dp_out[u] = 256'd0;
            for (j = 0; j < 8; j = j + 1)
                tb_ptr[j] = 0;

            @(negedge clk);
            dp_start = 1'b1;
            @(negedge clk);
            dp_start = 1'b0;
            start_c = cyc;

            tw = 0;
            done_seen = 1'b0;
            while (!done_seen && (tw < TIMEOUT)) begin
                @(posedge clk);
                tw = tw + 1;
            end
            done_c = cyc;
            repeat (4) @(posedge clk);

            if (!done_seen) begin
                $display("TB_ERROR: cfg=%0s DP timeout (got %0d outputs)", cfg, dp_got);
                total_fail = total_fail + 1;
                $display("TB_RESULT: KERNEL=op07_round PART=dp CFG=%0s -> FAIL", cfg);
                return;
            end

            for (u = 0; u <= dd; u = u + 1) begin
                if (dp_out[u] !== exp_msg[u]) begin
                    if (dp_fail < 3)
                        $display("FAIL dp cfg=%0s u=%0d exp=%h got=%h xor=%h",
                                 cfg, u, exp_msg[u], dp_out[u], exp_msg[u] ^ dp_out[u]);
                    dp_fail = dp_fail + 1;
                end
            end

            if ((dp_fail == 0) && (dp_got == dd+1) && (dp_pairs == npairs*mm)) begin
                $display("TB_ROUND_DP: cfg=%0s pairs=%0d passes=%0d cycles=%0d cyc_per_pair=%0d -> PASS",
                         cfg, dp_pairs, mm, dp_cycles, dp_cycles / (npairs*mm));
                total_pass = total_pass + 1;
            end else begin
                if (dp_fail != 0)
                    $display("FAIL dp cfg=%0s %0d/%0d words mismatch", cfg, dp_fail, dd+1);
                if (dp_got != dd+1)
                    $display("FAIL dp cfg=%0s output beats %0d != %0d", cfg, dp_got, dd+1);
                if (dp_pairs != npairs*mm)
                    $display("FAIL dp cfg=%0s consumed pairs %0d != %0d", cfg, dp_pairs, npairs*mm);
                $display("TB_ROUND_DP: cfg=%0s cycles=%0d -> FAIL", cfg, dp_cycles);
                total_fail = total_fail + 1;
            end
            $display("TB_RESULT: KERNEL=op07_round PART=dp CFG=%0s -> %0s",
                     cfg, (dp_fail == 0 && dp_got == dd+1) ? "PASS" : "FAIL");
        end
    endtask

    // ---------------- 单配置入口 ----------------
    task run_one;
        input string cfg;
        integer nv, kk, dd, mm;
        begin
            case (cfg)
                "n4_k1_d2":      begin nv=4; kk=1; dd=2; mm=1; end
                "n4_k1_d6":      begin nv=4; kk=1; dd=6; mm=1; end
                "n8_k1_d3":      begin nv=8; kk=1; dd=3; mm=1; end
                "n4_k2_d2":      begin nv=4; kk=2; dd=2; mm=1; end
                "n4_k2_d3":      begin nv=4; kk=2; dd=3; mm=1; end
                "n8_k2_d6":      begin nv=8; kk=2; dd=6; mm=1; end
                "n8_k2_d2_m2":   begin nv=8; kk=2; dd=2; mm=2; end
                "n4_k4_d2_m2":   begin nv=4; kk=4; dd=2; mm=2; end
                "n4_k4_d3":      begin nv=4; kk=4; dd=3; mm=1; end
                "n8_k4_d3_m2":   begin nv=8; kk=4; dd=3; mm=2; end
                "n4_k4_d6":      begin nv=4; kk=4; dd=6; mm=1; end
                "n8_k4_d6":      begin nv=8; kk=4; dd=6; mm=1; end
                "n8_k4_d6_m4":   begin nv=8; kk=4; dd=6; mm=4; end
                "n8_k4_d2_m3":   begin nv=8; kk=4; dd=2; mm=3; end
                default: begin
                    $display("TB_ERROR: unknown +cfg=%0s", cfg);
                    total_fail = total_fail + 1;
                    return;
                end
            endcase
            $display("TB_CFG: kernel=op07_round cfg=%0s n_vars=%0d k=%0d D=%0d M=%0d vecdir=%0s",
                     cfg, nv, kk, dd, mm, vecdir);
            load_vec(nv, kk, dd, mm, cfg);
            if (part_str == "axi" || part_str == "both") begin
                rst_top = 1'b1;
                rst_dp  = 1'b0;
                repeat (4) @(posedge clk);
                axi_run(nv, kk, dd, mm, cfg);
            end
            if (part_str == "dp" || part_str == "both") begin
                rst_top = 1'b0;
                rst_dp  = 1'b1;
                repeat (4) @(posedge clk);
                dp_run(nv, kk, dd, mm, cfg);
            end
            rst_dp = 1'b0;
        end
    endtask

    // ---------------------------------------------------------------- main
    initial begin : main
        if (!$value$plusargs("cfg=%s",  cfg_str))  cfg_str  = "all";
        if (!$value$plusargs("part=%s", part_str)) part_str = "both";
        if (!$value$plusargs("vecdir=%s", vecdir)) vecdir = "../vectors/op07_round";

        rst_top = 1'b0;
        rst_dp  = 1'b0;
        repeat (12) @(posedge clk);

        if (cfg_str == "all") begin
            run_one("n4_k1_d2");
            run_one("n4_k1_d6");
            run_one("n8_k1_d3");
            run_one("n4_k2_d2");
            run_one("n4_k2_d3");
            run_one("n8_k2_d6");
            run_one("n8_k2_d2_m2");
            run_one("n4_k4_d2_m2");
            run_one("n4_k4_d3");
            run_one("n8_k4_d3_m2");
            run_one("n4_k4_d6");
            run_one("n8_k4_d6");
            run_one("n8_k4_d6_m4");
            run_one("n8_k4_d2_m3");
        end else begin
            run_one(cfg_str);
        end

        $display("TB_SUMMARY: pass=%0d fail=%0d", total_pass, total_fail);
        if (total_fail == 0) begin
            $finish;
        end else begin
            $fatal(1, "tb_op07_round FAILED (pass=%0d fail=%0d)", total_pass, total_fail);
        end
    end

    // 全局看门狗
    initial begin
        tw0 = 0;
        forever begin
            @(posedge clk);
            tw0 = tw0 + 1;
            if (tw0 > 8 * TIMEOUT) begin
                $display("TB_ERROR: global watchdog timeout");
                $display("TB_SUMMARY: pass=%0d fail=%0d", total_pass, total_fail + 1);
                $finish;
            end
        end
    end

endmodule
