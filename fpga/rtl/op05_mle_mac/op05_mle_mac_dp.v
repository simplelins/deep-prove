// ============================================================================
// op05_mle_mac_dp.v -- OP-05 eq-加权 MLE 求值 MAC 的乘积流水核 (流式, 无存储访问)
//
// 契约: fpga/docs/ARCH_OP05_M3.md §1.1 (M3), 由 op05_mle_mac_top 例化;
//       单元 tb 直接驱动本模块做 II=1 吞吐实测。
//
// 语义: 每个元素集 (eq[i], f_0[i]..f_{k-1}[i]) 产出
//       t[i] = eq[i] · Π_{j<k} f_j[i]        (Montgomery 域封闭, 输出 < p)
//
// 乘积链 (8 级串行, 全部 II=1, 每级恒定 MUL_LAT 拍延迟):
//   stage 1     : p1 = REDC(eq · f_0)                     —— 恒活 (k >= 1)
//                 k=1 时这就是完整乘积 (eq×f1 直接, 不过链)。
//   stage s(2..8): 活级 (s <= k): p_s = REDC(p_{s-1} · f_{s-1})   (fr_mul_mont)
//                 旁路 (s >  k): p_s = p_{s-1} 延迟 MUL_LAT 拍     (纯延迟线)
//   旁路用与乘法级等深度 (MUL_LAT) 的寄存延迟线 + 静态 mux 实现 (k 在一次
//   运行内不变, mux 为静态选择) -> 两条路径延迟严格相等, 下游对齐与气泡
//   模式无关。活级数恰为 k (契约 "k−1 级级联 + 1 级 ×eq")。
//
// 对齐: f_j 延迟 MUL_LAT*j 拍后进入 stage j+1 (延迟线逐周期无条件移位,
//   乘法级 valid 链同样逐周期移位) -> 任意输入气泡模式下仍逐元素精确对齐。
//   延迟线深度固定 (与 k 无关): f_0 深 0, f_1 深 MUL_LAT, ..., f_7 深 7·MUL_LAT。
//
// 延迟: 从 s_valid 元素集拍到对应 m_valid = 8·MUL_LAT 拍 (默认 192)。
// 握手: s_ready 恒 1 (v1 全速无反压); II=1 (tb 从首元素输出起统计)。
// `k` 为运行时输入 (1..8, 0 按 1 处理); 两次运行间流水须排空 (top 由
//   acc_cnt==2^n 的完成条件保证)。
// ============================================================================
`timescale 1ns / 1ps

module op05_mle_mac_dp #(
    parameter integer MUL_LAT = 24           // 每级 fr_mul_mont 深度
)(
    input  wire          clk,
    input  wire          rst_n,             // 同步低有效
    input  wire [3:0]    k,                 // MLE 流条数, 1..8 (0 按 1 处理)
    // 元素集输入流: eq + f[0..7] 同时到齐 (同拍), II=1
    input  wire          s_valid,
    output wire          s_ready,
    input  wire [255:0]  s_eq,              // Montgomery 域, < p
    input  wire [2047:0] s_f,               // f[j] = s_f[256*j +: 256], < p
    // 元素输出流: t[i] = eq[i]·Π f_j[i], II=1
    output wire          m_valid,
    input  wire          m_ready,           // 接受 (v1 无反压)
    output wire [255:0]  m_data
);

    assign s_ready = 1'b1;

    wire [3:0] k_e = (k == 4'd0) ? 4'd1 : k;

    // ------------------------------------------------------------------
    // f_j 对齐副本: f_j 延迟 MUL_LAT*j 拍 (逐周期无条件移位, 气泡安全)。
    // f_dly_bus[256*j +: 256] = f_j 延迟 MUL_LAT*j 拍。
    // ------------------------------------------------------------------
    wire [2047:0] f_dly_bus;

    genvar gj;
    generate
        for (gj = 0; gj < 8; gj = gj + 1) begin : g_fdly
            if (gj == 0) begin : g_direct
                assign f_dly_bus[255:0] = s_f[255:0];
            end else begin : g_dly
                localparam integer FD = MUL_LAT * gj;
                reg [255:0] dly [0:FD-1];
                integer fi;
                always @(posedge clk) begin
                    dly[0] <= s_f[256*gj +: 256];
                    for (fi = 1; fi < FD; fi = fi + 1)
                        dly[fi] <= dly[fi-1];
                end
                assign f_dly_bus[256*gj +: 256] = dly[FD-1];
            end
        end
    endgenerate

    // ------------------------------------------------------------------
    // 乘积链
    //   pbus[256*(s-1) +: 256] = p_s (stage s 输出), pvbus[s-1] = p_s valid
    //   stage 1 (恒活): p1 = REDC(eq · f_0)
    //   stage 2..8: 活级 fr_mul_mont; 非活级 MUL_LAT 等深延迟线旁路
    // ------------------------------------------------------------------
    wire [2047:0] pbus;
    wire [7:0]    pvbus;

    // ---- stage 1 ----
    wire [255:0] st1_mul;
    wire         st1_mul_v;

    fr_mul_mont #(
        .LATENCY (MUL_LAT)
    ) u_st1 (
        .clk     (clk),
        .rst_n   (rst_n),
        .s_valid (s_valid),
        .s_ready (),
        .a       (s_eq),
        .b       (f_dly_bus[255:0]),
        .m_valid (st1_mul_v),
        .m_ready (1'b1),
        .c       (st1_mul)
    );

    assign pbus[255:0]   = st1_mul;
    assign pvbus[0]      = st1_mul_v;

    // ---- stage 2..8 ----
    // 仿真/功耗注记: 非活级 (s > k) 的 fr_mul_mont 保持复位 —— mul256_pipe
    // 复位态不求值 a*b, 小 k 时显著降低仿真开销与静态功耗; 该级改走等深
    // 延迟线旁路, 行为不变 (k 在一次运行内恒定, 复位状态稳定)。
    genvar gs;
    generate
        for (gs = 2; gs <= 8; gs = gs + 1) begin : g_stage
            // 输入: p_{s-1} = pbus[256*(s-2) +: 256]
            wire [255:0] pin   = pbus[256*(gs-2) +: 256];
            wire         pin_v = pvbus[gs-2];
            // 活级乘法 (非活级保持复位)
            wire [255:0] mul_out;
            wire         mul_v;
            wire         st_rst = rst_n && (k_e >= gs);

            fr_mul_mont #(
                .LATENCY (MUL_LAT)
            ) u_mul (
                .clk     (clk),
                .rst_n   (st_rst),
                .s_valid (pin_v),
                .s_ready (),
                .a       (pin),
                .b       (f_dly_bus[256*(gs-1) +: 256]),
                .m_valid (mul_v),
                .m_ready (1'b1),
                .c       (mul_out)
            );

            // 旁路: p_{s-1} 延迟 MUL_LAT 拍 (与乘法级等深, 静态 mux)
            reg [255:0] bp   [0:MUL_LAT-1];
            reg         bp_v [0:MUL_LAT-1];
            integer     bi;
            always @(posedge clk) begin
                if (!rst_n) begin
                    for (bi = 0; bi < MUL_LAT; bi = bi + 1)
                        bp_v[bi] <= 1'b0;
                end else begin
                    bp_v[0] <= pin_v;
                    bp[0]   <= pin;
                    for (bi = 1; bi < MUL_LAT; bi = bi + 1) begin
                        bp_v[bi] <= bp_v[bi-1];
                        bp[bi]   <= bp[bi-1];
                    end
                end
            end

            assign pbus[256*(gs-1) +: 256] = (k_e >= gs) ? mul_out : bp[MUL_LAT-1];
            assign pvbus[gs-1]             = (k_e >= gs) ? mul_v   : bp_v[MUL_LAT-1];
        end
    endgenerate

    assign m_valid = pvbus[7];
    assign m_data  = pbus[2047:1792];

endmodule
