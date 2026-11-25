// tb_op05_mle_mac.v -- OP-05 MLE-MAC kernel testbench (xsim)
//
// 契约: fpga/docs/ARCH_OP05_M3.md §1 (M3)
//
// plusargs:
//   +cfg=n4_k1|n4_k2|n4_k4|n16_k1|n16_k2|n16_k4|all   (default all)
//   +part=axi|dp|both      (default both)
//        axi: 完整 kernel 路径 (AXI-Lite 配置 + 行为级 HBM 读写 + done 轮询 + S 回读比对)
//        dp : 直驱 op05_mle_mac_dp 流式核 (II=1 实测 + 乘积和比对)
//   +vecdir=<path>         (default ../vectors/op05_mle_mac)
//
// 向量 (vectors/gen_vectors_m3.py 生成, Montgomery 域直接模运算):
//   eq_{cfg}.hex / f{j}_{cfg}.hex (j<k) / expect_{cfg}.hex (1 行期望标量)
//
// 内存布局 (行为级 HBM, 32B word 寻址):
//   word 0            : eq 表
//   word (1+j)*STRIDE : f_j 表   (STRIDE=65536 words)
//   word 9*STRIDE     : S 写回区
//
// AXI 模式统计: start 写入 -> 轮询到 done 的周期数与元素速率 (单读通道
//   beat 瓶颈下元素集速率 ≈ 1/(k+1), 属内存系统限制; 乘法链本身 II=1)。
// DP 模式统计: 从首元素输出起统计输出间隔 (期望恒为 1 => II=1),
//   以及首输出延迟 (期望 8*MUL_LAT = 192); 乘积和按 mod p 行为累加比对。
// 失败打印样本; TB_RESULT 判分 (xsim $fatal 后 rc 仍 0 的坑由脚本 grep 处理)。
//
`timescale 1ns / 1ps
`include "fr_pkg.vh"

module tb_op05_mle_mac;

    localparam integer CLK_HI   = 5;      // 100 MHz
    localparam integer STRIDE   = 65536;  // 每流内存区 (words, 32B/word)
    localparam integer OUT_W    = 9*STRIDE;
    localparam integer MEM_W    = 1<<20;  // 行为级 HBM words
    localparam integer MUL_LAT  = 24;     // 须与 kernel 内一致
    localparam integer DP_LAT   = 8*MUL_LAT;
    localparam integer MAXE     = 65536;
    localparam integer TIMEOUT  = 8000000;

    // ---------------------------------------------------------------- clock/reset
    reg clk = 1'b0;
    always #(CLK_HI) clk = ~clk;

    // 双复位: AXI 部分只放 top (dut_dp 保持复位 -> 其 24 个行为乘法器不参与
    // 求值); DP 部分相反。仿真里 mul256_pipe 的 a*b 每拍无条件求值 (~0.8ms/次),
    // 冻结未测 DUT 是主要的提速手段。
    reg rst_top = 1'b0;
    reg rst_dp  = 1'b0;
    integer cyc = 0;
    always @(posedge clk) cyc <= cyc + 1;

    // ---------------------------------------------------------------- plusargs
    string  cfg_str  = "all";
    string  part_str = "both";
    string  vecdir   = "../vectors/op05_mle_mac";

    integer total_pass = 0;
    integer total_fail = 0;
    integer i, j, tw0;

    // ---------------------------------------------------------------- 行为级 HBM
    reg [255:0] mem [0:MEM_W-1];
    reg [255:0] exp_s [0:0];

    // ---------------------------------------------------------------- DUT 连线
    // AXI-Lite (tb 为主)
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

    // m_axi_gmem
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

    op05_mle_mac_top dut (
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
    // 全部在 negedge 驱动/撤销 (posedge 采样), 无同沿竞争:
    //   wr: negedge N 置 valid -> (N, N+1) 间的 posedge 完成传输 -> negedge N+1 撤销
    //       -> commit (下一拍) -> 等 B 响应。
    //   rd: negedge N 置 AR valid -> posedge 传输 -> negedge N+1 撤销 -> 等 R。
    // CU_BASE: 板上互连送绝对地址 (CU base + 寄存器偏移, 实测 0x0101_0000);
    //          BFM 同样发绝对地址, 与顶层 [11:0] 译码匹配 (同 tb_op01_top 模式;
    //          早期 BFM 发相对地址, 掩盖了顶层全 32 位匹配在板上全落 default
    //          的 bug —— 读恒 0/写丢/握手 OKAY)。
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
    // 读通道: AR 立即接受, 1 拍后 R 连续给数 (1 beat/周期, RLAST 对齐);
    //         rready 低时保持 (AXI 合法反压)。
    // 写通道: AW/W 立即接受, WLAST 后 1 拍 B 响应。
    reg        r_v      = 1'b0;
    reg [63:0] r_addr_q = 64'd0;
    reg [7:0]  r_len_q  = 8'd0;
    reg [7:0]  r_cnt_q  = 8'd0;
    reg        w_bv     = 1'b0;
    reg [63:0] w_addr_q = 64'd0;

    // 从端输出 (DUT 为 master)
    assign m_awready = 1'b1;
    assign m_wready  = 1'b1;
    assign m_bvalid  = w_bv;
    assign m_bresp   = 2'b00;
    assign m_arready = 1'b1;
    assign m_rvalid  = r_v;
    assign m_rdata   = mem[r_addr_q[24:5]];
    assign m_rresp   = 2'b00;
    assign m_rlast   = r_v && (r_cnt_q == r_len_q);

    // 握手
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
                r_v      <= 1'b1;                 // 下一拍开始给数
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
    reg [3:0]    dp_k = 4'd1;
    reg          dp_v = 1'b0;
    reg [255:0]  dp_eq = 256'd0;
    reg [2047:0] dp_f  = 2048'd0;
    wire         dp_m_valid;
    wire [255:0] dp_m_data;

    op05_mle_mac_dp #(
        .MUL_LAT (MUL_LAT)
    ) dut_dp (
        .clk     (clk),
        .rst_n   (rst_dp),
        .k       (dp_k),
        .s_valid (dp_v),
        .s_ready (),
        .s_eq    (dp_eq),
        .s_f     (dp_f),
        .m_valid (dp_m_valid),
        .m_ready (1'b1),
        .m_data  (dp_m_data)
    );

    function [255:0] mod_add;
        input [255:0] a;
        input [255:0] b;
        reg [256:0] s;
        begin
            s = {1'b0, a} + {1'b0, b};
            mod_add = (s >= {1'b0, `FR_P_256}) ? (s[255:0] - `FR_P_256) : s[255:0];
        end
    endfunction

    // tb 局部归一化乘法器: dp 直驱部分的行为累加和 = golden·R^{-k} (k 级
    // fr_mul_mont 各贡献 R^{-1}); k 次 REDC(x·R²) (每次 ×R) 恢复 golden。
    // 流式期间保持复位 (mul256_pipe 复位态不求值, 零仿真开销)。
    reg          nm_rst = 1'b0;
    reg          nm_v   = 1'b0;
    reg [255:0]  nm_a   = 256'd0;
    wire         nm_m_valid;
    wire [255:0] nm_c;

    fr_mul_mont #(
        .LATENCY (MUL_LAT)
    ) u_tb_norm (
        .clk     (clk),
        .rst_n   (nm_rst),
        .s_valid (nm_v),
        .s_ready (),
        .a       (nm_a),
        .b       (`FR_R2_256),
        .m_valid (nm_m_valid),
        .m_ready (1'b1),
        .c       (nm_c)
    );

    // dp 输出监视: 顺序收集 + 行为累加 + II 统计 (从首元素输出起)
    integer     dp_got   = 0;
    integer     dp_last  = -1;
    integer     dp_cur   = 0;
    integer     dp_min   = 1 << 30;
    integer     dp_max   = 0;
    integer     dp_lat   = -1;
    integer     dp_first = -1;
    reg [255:0] dp_acc   = 256'd0;

    always @(posedge clk) begin
        if (rst_dp && dp_m_valid) begin
            if (dp_got < MAXE)
                dp_acc <= mod_add(dp_acc, dp_m_data);
            if (dp_got == 0)
                dp_lat = cyc - dp_first;
            if (dp_last >= 0) begin
                dp_cur = cyc - dp_last;
                if (dp_cur < dp_min) dp_min = dp_cur;
                if (dp_cur > dp_max) dp_max = dp_cur;
            end
            dp_last = cyc;
            dp_got  = dp_got + 1;
        end
    end

    // ---------------------------------------------------------------- 配置任务
    task load_vec;
        input integer nv;
        input integer kk;
        input string  cfg;
        integer cnt;
        begin
            cnt = 1 << nv;
            $readmemh($sformatf("%0s/eq_%0s.hex", vecdir, cfg), mem, 0, cnt-1);
            for (j = 0; j < kk; j = j + 1)
                $readmemh($sformatf("%0s/f%0d_%0s.hex", vecdir, j, cfg),
                          mem, (1+j)*STRIDE, (1+j)*STRIDE + cnt - 1);
            $readmemh($sformatf("%0s/expect_%0s.hex", vecdir, cfg), exp_s);
            if ((^mem[0]) === 1'bx || (^exp_s[0]) === 1'bx)
                $fatal(1, "TB_ERROR: vector load failed for %0s (check vecdir=%0s)", cfg, vecdir);
        end
    endtask

    // ---------------- AXI 模式: 寄存器配置 + 内存 + start/done + S 比对 -----------
    task axi_run;
        input integer nv;
        input integer kk;
        input string  cfg;
        integer cnt, start_c, done_c, poll_tw;
        real    rate;
        reg [31:0] r0;
        reg [255:0] s_got;
        begin
            cnt = 1 << nv;

            // 清 done / 确保 IDLE
            axil_wr(32'h0000_0000, 32'h0000_0000);

            // 寄存器配置
            axil_wr(32'h0000_0010, 32'h0000_0000);            // eq  @ word 0
            axil_wr(32'h0000_0014, 32'h0000_0000);
            for (j = 0; j < kk; j = j + 1) begin              // f_j @ word (1+j)*STRIDE
                axil_wr(32'h0000_0018 + 8*j, 32'((1+j)*STRIDE*32));
                axil_wr(32'h0000_001C + 8*j, 32'h0000_0000);
            end
            axil_wr(32'h0000_0050, nv);                       // n_vars
            axil_wr(32'h0000_0054, kk);                       // k
            axil_wr(32'h0000_0058, OUT_W*32);                 // out @ word 9*STRIDE
            axil_wr(32'h0000_005C, 32'h0000_0000);

            // 寄存器回读 sanity
            axil_rd(32'h0000_0050, r0);
            if (r0 != nv) begin
                $display("TB_ERROR: cfg=%0s reg 0x50 readback %0d != %0d", cfg, r0, nv);
                total_fail = total_fail + 1;
                return;
            end
            axil_rd(32'h0000_0054, r0);
            if (r0 != kk) begin
                $display("TB_ERROR: cfg=%0s reg 0x54 readback %0d != %0d", cfg, r0, kk);
                total_fail = total_fail + 1;
                return;
            end

            // start + 轮询 done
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
            rate   = cnt;
            rate   = rate / (done_c - start_c);

            // 读回 S
            s_got = mem[OUT_W];
            if (s_got === exp_s[0]) begin
                $display("TB_MAC_AXI: cfg=%0s elems=%0d cycles=%0d elem_per_cyc=%e (mem-bound II=%0d) -> PASS",
                         cfg, cnt, done_c - start_c, rate, kk+1);
                total_pass = total_pass + 1;
            end else begin
                $display("TB_MAC_AXI: cfg=%0s elems=%0d cycles=%0d -> FAIL", cfg, cnt, done_c - start_c);
                $display("FAIL axi cfg=%0s exp=%h got=%h xor=%h",
                         cfg, exp_s[0], s_got, exp_s[0] ^ s_got);
                total_fail = total_fail + 1;
            end
            $display("TB_RESULT: KERNEL=op05_mle_mac PART=axi CFG=%0s -> %0s",
                     cfg, (s_got === exp_s[0]) ? "PASS" : "FAIL");

            // 清 done, 备下次运行
            axil_wr(32'h0000_0000, 32'h0000_0000);
        end
    endtask

    // ---------------- DP 模式: 直驱流式核, II=1 实测 + 乘积和比对 ----------------
    task dp_run;
        input integer nv;
        input integer kk;
        input string  cfg;
        integer cnt, tw, tw2, it;
        reg [2047:0] flat;
        reg [255:0] dp_sum;
        begin
            cnt = 1 << nv;
            dp_k = kk[3:0];

            dp_got   = 0;
            dp_last  = -1;
            dp_min   = 1 << 30;
            dp_max   = 0;
            dp_lat   = -1;
            dp_acc   = 256'd0;
            nm_rst   = 1'b0;                 // 归一化乘法器保持复位

            @(negedge clk);
            dp_first = cyc;
            for (i = 0; i < cnt; i = i + 1) begin
                dp_eq = mem[i];
                for (j = 0; j < 8; j = j + 1) begin
                    if (j < kk) flat[256*j +: 256] = mem[(1+j)*STRIDE + i];
                    else        flat[256*j +: 256] = 256'd0;
                end
                dp_f = flat;
                dp_v = 1'b1;
                @(negedge clk);              // 一拍一个元素集 => 输入 II=1
            end
            dp_v = 1'b0;

            tw = 0;
            while ((dp_got < cnt) && (tw < TIMEOUT)) begin
                @(posedge clk);
                tw = tw + 1;
            end
            repeat (4) @(posedge clk);

            if (dp_got < cnt) begin
                $display("TB_ERROR: cfg=%0s DP timeout, got %0d/%0d outputs", cfg, dp_got, cnt);
                total_fail = total_fail + 1;
                $display("TB_RESULT: KERNEL=op05_mle_mac PART=dp CFG=%0s -> FAIL", cfg);
                return;
            end

            // 归一化: 行为累加和 = golden·R^{-k}; k 次 REDC(x·R²) (每次 ×R)
            dp_sum = dp_acc;
            nm_rst = 1'b1;
            @(negedge clk);
            for (it = 0; it < kk; it = it + 1) begin
                nm_a = dp_sum;
                nm_v = 1'b1;
                @(negedge clk);
                nm_v = 1'b0;
                tw2 = 0;
                while ((nm_m_valid !== 1'b1) && (tw2 < 200)) begin
                    @(posedge clk);
                    tw2 = tw2 + 1;
                end
                dp_sum = nm_c;
                @(negedge clk);
            end
            nm_rst = 1'b0;

            if ((dp_sum === exp_s[0]) && (dp_min == 1) && (dp_max == 1)) begin
                $display("TB_MAC_DP: cfg=%0s elems=%0d lat=%0d(exp %0d) min_ii=%0d max_ii=%0d -> PASS",
                         cfg, dp_got, dp_lat, DP_LAT, dp_min, dp_max);
                total_pass = total_pass + 1;
            end else begin
                if (dp_sum !== exp_s[0])
                    $display("FAIL dp cfg=%0s exp=%h got=%h xor=%h",
                             cfg, exp_s[0], dp_sum, exp_s[0] ^ dp_sum);
                if (!(dp_min == 1 && dp_max == 1))
                    $display("FAIL dp cfg=%0s II: min=%0d max=%0d (expect 1/1)", cfg, dp_min, dp_max);
                $display("TB_MAC_DP: cfg=%0s elems=%0d lat=%0d(exp %0d) min_ii=%0d max_ii=%0d -> FAIL",
                         cfg, dp_got, dp_lat, DP_LAT, dp_min, dp_max);
                total_fail = total_fail + 1;
            end
            $display("TB_RESULT: KERNEL=op05_mle_mac PART=dp CFG=%0s -> %0s",
                     cfg, ((dp_sum === exp_s[0]) && (dp_min == 1) && (dp_max == 1)) ? "PASS" : "FAIL");
        end
    endtask

    // ---------------- 单配置入口 ----------------
    task run_one;
        input string cfg;
        integer nv, kk;
        begin
            case (cfg)
                "n4_k1":  begin nv = 4;  kk = 1; end
                "n4_k2":  begin nv = 4;  kk = 2; end
                "n4_k4":  begin nv = 4;  kk = 4; end
                "n16_k1": begin nv = 16; kk = 1; end
                "n16_k2": begin nv = 16; kk = 2; end
                "n16_k4": begin nv = 16; kk = 4; end
                default: begin
                    $display("TB_ERROR: unknown +cfg=%0s", cfg);
                    total_fail = total_fail + 1;
                    return;
                end
            endcase
            $display("TB_CFG: kernel=op05_mle_mac cfg=%0s n_vars=%0d k=%0d elems=%0d vecdir=%0s mul_lat=%0d",
                     cfg, nv, kk, 1 << nv, vecdir, MUL_LAT);
            load_vec(nv, kk, cfg);
            if (part_str == "axi" || part_str == "both") begin
                rst_top = 1'b1;          // 放 top; dut_dp 保持复位
                rst_dp  = 1'b0;
                repeat (4) @(posedge clk);
                axi_run(nv, kk, cfg);
            end
            if (part_str == "dp" || part_str == "both") begin
                rst_top = 1'b0;          // 冻结 top (含其 dp 的乘法器)
                rst_dp  = 1'b1;          // 放 dp 直驱实例
                repeat (4) @(posedge clk);
                dp_run(nv, kk, cfg);
            end
            rst_dp = 1'b0;
        end
    endtask

    // ---------------------------------------------------------------- main
    initial begin : main
        if (!$value$plusargs("cfg=%s",  cfg_str))  cfg_str  = "all";
        if (!$value$plusargs("part=%s", part_str)) part_str = "both";
        if (!$value$plusargs("vecdir=%s", vecdir)) vecdir = "../vectors/op05_mle_mac";

        rst_top = 1'b0;
        rst_dp  = 1'b0;
        repeat (12) @(posedge clk);
        // 复位保持; 由 run_one 按部分释放

        if (cfg_str == "all") begin
            run_one("n4_k1");
            run_one("n4_k2");
            run_one("n4_k4");
            run_one("n16_k1");
            run_one("n16_k2");
            run_one("n16_k4");
        end else begin
            run_one(cfg_str);
        end

        $display("TB_SUMMARY: pass=%0d fail=%0d", total_pass, total_fail);
        if (total_fail == 0) begin
            $finish;
        end else begin
            $fatal(1, "tb_op05_mle_mac FAILED (pass=%0d fail=%0d)", total_pass, total_fail);
        end
    end

    // 全局看门狗
    initial begin
        tw0 = 0;
        forever begin
            @(posedge clk);
            tw0 = tw0 + 1;
            if (tw0 > 10 * TIMEOUT) begin
                $display("TB_ERROR: global watchdog timeout");
                $display("TB_SUMMARY: pass=%0d fail=%0d", total_pass, total_fail + 1);
                $finish;
            end
        end
    end

endmodule
