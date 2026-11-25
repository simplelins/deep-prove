// tb_op06_fixlow.v -- OP-06 表折叠流式核单元 tb (xsim, golden 向量对拍)
//
// 契约: fpga/docs/ARCH_OP05_M3.md §2 (M3)
//
// 运行一个 n_vars 档, plusarg 选择:
//   +n=4|16                           (default 4)
//   +vecdir=<path>                    (default ../vectors/op06_fixlow)
//
// 向量 (vectors/gen_vectors_m3.py 生成, Montgomery 域直接模运算):
//   z_n{n}.hex    2^n 元素输入表
//   r0/r1/r2_n{n}.hex  三轮折叠标量 (各 1 行)
//   z1/z2/z3_n{n}.hex  同一表连续 3 轮折叠的期望链
//
// 流程: 轮 1 喂 z (2^n 拍背靠背, r=r0) -> 收 2^{n-1} 输出比对 z1;
//       轮 2 喂 z1 (r=r1) -> 比对 z2; 轮 3 喂 z2 (r=r2) -> 比对 z3。
//       (三连折叠一致性; 轮间排空流水后再切 r, 乘法入口逐拍采样 r 故安全。)
//
// 统计: 输入侧 II=1 (驱动期 s_ready 低拍数必须为 0);
//       输出侧间隔统计 (输入背靠背时期望恒为 2);
//       首/末输出延迟 (期望 2*(AS_LAT+MUL_LAT) = 54, 从奇位拍计)。
// 失败打印前 8 个样本; TB_RESULT 判分 (xsim $fatal 后 rc 仍 0 的坑由脚本 grep 处理)。
//
`timescale 1ns / 1ps

module tb_op06_fixlow;

    localparam integer MUL_LAT = 24;     // 须与 op06_fixlow 默认一致
    localparam integer AS_LAT  = 3;
    localparam integer EXP_LAT = AS_LAT + 2*MUL_LAT + AS_LAT; // 54 (自奇位拍)
    localparam integer MAXN    = 65536;
    localparam integer CLK_HI  = 5;      // 100 MHz
    localparam integer TIMEOUT = 1000000;

    // ---------------------------------------------------------------- clock/reset
    reg clk = 1'b0;
    always #(CLK_HI) clk = ~clk;

    reg rst_n = 1'b0;
    integer cyc = 0;
    always @(posedge clk) cyc <= cyc + 1;

    // ---------------------------------------------------------------- plusargs
    string  n_str  = "4";
    string  vecdir = "../vectors/op06_fixlow";
    integer n_vars = 4;
    integer size   = 16;                 // 2^n_vars 输入元素数

    // ---------------------------------------------------------------- DUT
    reg [255:0] r_val = 256'd0;
    reg         s_v   = 1'b0;
    reg [255:0] s_d   = 256'd0;
    wire        s_rdy;
    wire        m_v;
    wire [255:0] m_d;

    op06_fixlow #(
        .MUL_LAT (MUL_LAT),
        .AS_LAT  (AS_LAT)
    ) dut (
        .clk     (clk),
        .rst_n   (rst_n),
        .r       (r_val),
        .s_valid (s_v),
        .s_ready (s_rdy),
        .s_data  (s_d),
        .m_valid (m_v),
        .m_ready (1'b1),
        .m_data  (m_d)
    );

    // ---------------------------------------------------------------- vectors
    reg [255:0] in_arr  [0:MAXN-1];
    reg [255:0] out_arr [0:MAXN-1];
    reg [255:0] exp_arr [0:MAXN-1];
    reg [255:0] r_arr   [0:2];

    // ---------------------------------------------------------------- stats
    integer got        = 0;
    integer last_v     = -1;
    integer cur_ii     = 0;
    integer min_ii     = 1 << 30;
    integer max_ii     = 0;
    integer n_int      = 0;
    integer stall      = 0;
    integer round_id   = 0;
    integer total_pass = 0;
    integer total_fail = 0;
    integer i, tw0;

    // 输出采集: 顺序收集 (全速流水不会乱序), II 统计
    always @(posedge clk) begin
        if (rst_n && m_v) begin
            if (got < MAXN)
                out_arr[got] = m_d;
            if (last_v >= 0) begin
                cur_ii = cyc - last_v;
                if (cur_ii < min_ii) min_ii = cur_ii;
                if (cur_ii > max_ii) max_ii = cur_ii;
                n_int = n_int + 1;
            end
            last_v = cyc;
            got    = got + 1;
        end
    end

    // 输入侧 stall 监视 (s_ready 恒 1, 期望 0)
    always @(posedge clk) begin
        if (rst_n && s_v && (s_rdy !== 1'b1))
            stall = stall + 1;
    end

    // ---------------------------------------------------------------- 一轮折叠
    // 输入 in_arr[0..in_count-1] 背靠背 (II=1), 标量 r; 期望 exp_arr[0..exp_count-1]
    task do_round;
        input integer in_count;
        input integer exp_count;
        input [255:0] r;
        input integer rid;
        integer i, tw;
        integer cmp_fail;
        reg    [255:0] e, g;
        begin
            round_id = rid;
            r_val    = r;
            got      = 0;
            last_v   = -1;
            min_ii   = 1 << 30;
            max_ii   = 0;
            n_int    = 0;
            stall    = 0;

            @(negedge clk);
            for (i = 0; i < in_count; i = i + 1) begin
                s_d = in_arr[i];
                s_v = 1'b1;
                @(negedge clk);          // 一拍一个元素 => 输入 II=1
            end
            s_v = 1'b0;

            // 排空 + 采集 (带超时)
            tw = 0;
            while ((got < exp_count) && (tw < TIMEOUT)) begin
                @(posedge clk);
                tw = tw + 1;
            end
            repeat (4) @(posedge clk);

            if (got < exp_count) begin
                $display("TB_ERROR: round %0d timeout, collected %0d/%0d outputs",
                         rid, got, exp_count);
            end

            // 比对
            cmp_fail = 0;
            for (i = 0; i < exp_count; i = i + 1) begin
                e = exp_arr[i];
                g = out_arr[i];
                if (g !== e) begin
                    cmp_fail = cmp_fail + 1;
                    if (cmp_fail <= 8)
                        $display("FAIL r%0d[%0d] exp=%h got=%h xor=%h",
                                 rid, i, e, g, e ^ g);
                end
            end

            $display("TB_ROUND: id=%0d in=%0d out=%0d stall_beats=%0d min_ii=%0d max_ii=%0d intervals=%0d cmp_pass=%0d cmp_fail=%0d",
                     rid, in_count, got, stall, min_ii, max_ii, n_int,
                     exp_count - cmp_fail, cmp_fail);

            if ((got != exp_count) || (cmp_fail != 0) || (stall != 0))
                total_fail = total_fail + 1;
            else
                total_pass = total_pass + 1;
        end
    endtask

    initial begin : main
        if (!$value$plusargs("n=%s",      n_str))  n_str = "4";
        if (!$value$plusargs("vecdir=%s", vecdir)) vecdir = "../vectors/op06_fixlow";

        if      (n_str == "4")  begin n_vars = 4;  size = 16;     end
        else if (n_str == "16") begin n_vars = 16; size = 65536;  end
        else begin
            $fatal(1, "TB_ERROR: unsupported +n=%0s (use 4|16)", n_str);
        end

        $display("TB_CFG: kernel=op06_fixlow n=%0s size=%0d vecdir=%0s mul_lat=%0d as_lat=%0d exp_lat=%0d",
                 n_str, size, vecdir, MUL_LAT, AS_LAT, EXP_LAT);

        // 载入向量
        $readmemh($sformatf("%0s/z_n%0s.hex",  vecdir, n_str), in_arr);
        $readmemh($sformatf("%0s/r0_n%0s.hex", vecdir, n_str), r_arr, 0, 0);
        $readmemh($sformatf("%0s/r1_n%0s.hex", vecdir, n_str), r_arr, 1, 1);
        $readmemh($sformatf("%0s/r2_n%0s.hex", vecdir, n_str), r_arr, 2, 2);

        if ((^in_arr[0]) === 1'bx || (^r_arr[0]) === 1'bx)
            $fatal(1, "TB_ERROR: vector load failed (X in z/r0); check vecdir=%0s", vecdir);

        // ---- reset -----------------------------------------------------------
        s_v   = 1'b0;
        s_d   = 256'd0;
        r_val = 256'd0;
        rst_n = 1'b0;
        repeat (12) @(posedge clk);
        rst_n = 1'b1;
        repeat (4) @(posedge clk);

        // ---- 轮 1: z -> z1 ----------------------------------------------------
        $readmemh($sformatf("%0s/z1_n%0s.hex", vecdir, n_str), exp_arr);
        do_round(size, size/2, r_arr[0], 1);
        for (i = 0; i < size/2; i = i + 1)
            in_arr[i] = out_arr[i];

        // ---- 轮 2: z1 -> z2 ---------------------------------------------------
        $readmemh($sformatf("%0s/z2_n%0s.hex", vecdir, n_str), exp_arr);
        do_round(size/2, size/4, r_arr[1], 2);
        for (i = 0; i < size/4; i = i + 1)
            in_arr[i] = out_arr[i];

        // ---- 轮 3: z2 -> z3 ---------------------------------------------------
        $readmemh($sformatf("%0s/z3_n%0s.hex", vecdir, n_str), exp_arr);
        do_round(size/4, size/8, r_arr[2], 3);

        // ---- 报告 ---------------------------------------------------------------
        $display("TB_II_IN: drive_beats=%0d stall_beats=%0d (expect 0 => input II=1)",
                 size + size/2 + size/4, stall);
        $display("TB_II_OUT: intervals=%0d min_interval=%0d max_interval=%0d (input dense => expect 2)",
                 n_int, min_ii, max_ii);

        if (total_fail == 0) begin
            $display("TB_RESULT: KERNEL=op06_fixlow N=%0s ROUNDS=3 PASS=%0d FAIL=0 -> PASS",
                     n_str, total_pass);
            $finish;
        end else begin
            $display("TB_RESULT: KERNEL=op06_fixlow N=%0s ROUNDS=3 PASS=%0d FAIL=%0d -> FAIL",
                     n_str, total_pass, total_fail);
            $fatal(1, "tb_op06_fixlow FAILED for n=%0s", n_str);
        end
    end

    // 全局超时看门狗
    initial begin
        tw0 = 0;
        forever begin
            @(posedge clk);
            tw0 = tw0 + 1;
            if (tw0 > 40 * TIMEOUT) begin
                $display("TB_ERROR: global watchdog timeout");
                $display("TB_RESULT: KERNEL=op06_fixlow N=%0s -> FAIL", n_str);
                $finish;
            end
        end
    end

endmodule
