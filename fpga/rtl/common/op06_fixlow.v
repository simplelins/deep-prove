// ============================================================================
// op06_fixlow.v -- OP-06 表折叠流式核 (BN254 Fr, Montgomery 域)
//
// 契约: fpga/docs/ARCH_OP05_M3.md §2 (M3)
//   z'[i] = z[2i] + r·(z[2i+1] − z[2i])
//   相邻对 (z[2i], z[2i+1]) 是输入流上相邻两拍 (交织序, 不是半区拼接)。
//   所有值 Montgomery 域, 输入 < p; 所有中间值保持 [0, p):
//     d  = (z[2i+1] − z[2i]) mod p   fr_addsub sub 语义 (借位 +p, 无第二次借位)
//     t  = r·d                        fr_mul_mont, 输出恒 < p (含条件减)
//     z' = (z[2i] + t) mod p          fr_addsub add 语义 (和 < 2p, 一次条件减)
//
// 结构 (全流水, 输入侧 II=1; 输出速率 = 每 2 个输入拍 1 拍):
//   pair former : 偶位拍锁存 z[2i] (even_hold); 奇位拍成对。
//                 phase 随"有效拍"翻转而非随周期翻转 -> 输入带气泡也正确配对。
//   stage 1     : fr_addsub(is_sub=1)  d = (z[2i+1] − z[2i]) mod p
//   stage 2     : fr_mul_mont  t0 = REDC(r·d)
//   stage 3     : fr_mul_mont  t  = REDC(t0·R²) = r·d (裸模乘语义, 见下)
//   a 侧延迟线  : pair_lo 延迟 AS_LAT+2·MUL_LAT 拍 (逐周期无条件移位),
//                 与 t 在最终加法器输入处精确对齐 (气泡安全)。
//   stage 4     : fr_addsub(is_sub=0)  z' = (z[2i] + t) mod p
//
// 域语义注记: golden 向量 (vectors/gen_vectors_m3.py) 的折叠是"对存储值做
//   裸模运算": t_gold = d·r (无 R^{-1} 因子)。fr_mul_mont 每级引入 R^{-1},
//   两级级联 (第二级乘常量 R² = FR_R2_256) 恰好抵消: REDC(REDC(d·r)·R²)
//   = d·r·R^{-1}·R = d·r —— 即本核对输入输出实现"裸域"折叠语义, 与向量
//   直接对拍; Montgomery 机制纯内部消化, 接口不受影响。
//
// 延迟: 从奇位拍 (z[2i+1]) 到对应 m_valid = 2·(AS_LAT + MUL_LAT) 拍
//       (默认 2×27 = 54; 从偶位拍算为 55)。
// 握手: s_ready 恒 1 (v1 全速无反压, 与 fr_mul_mont/fr_addsub 一致);
//       m_ready 仅接受不反压。运行流长度须为偶数 (2^n, n>=1), 每轮后 phase
//       自动回到 0, 可连续多轮折叠 (轮间需排空流水, r 在流水排空后切换)。
// ============================================================================
`timescale 1ns / 1ps
`include "fr_pkg.vh"

module op06_fixlow #(
    parameter integer MUL_LAT = 24,      // 每个 fr_mul_mont 流水深度
    parameter integer AS_LAT  = 3        // fr_addsub 流水深度 (sub 与最终 add)
)(
    input  wire         clk,
    input  wire         rst_n,           // 同步低有效
    // 折叠标量 (< p; 运行期间稳定, 在乘法入口逐拍采样)
    input  wire [255:0] r,
    // 输入流 z (< p)
    input  wire         s_valid,
    output wire         s_ready,         // 恒 1, 输入侧 II=1
    input  wire [255:0] s_data,
    // 输出流 z' (每 2 个输入拍产出 1 拍, 共 2^{n-1} 拍)
    output wire         m_valid,
    input  wire         m_ready,         // 接受 (v1 无反压)
    output wire [255:0] m_data
);

    assign s_ready = 1'b1;

    // ------------------------------------------------------------------
    // pair former: 偶位拍锁存 z[2i], 奇位拍成对 (气泡安全)
    // ------------------------------------------------------------------
    reg         phase;                   // 0: 期待偶位; 1: 期待奇位
    reg [255:0] even_hold;               // 最近一个偶位拍数据 z[2i]
    wire        beat      = s_valid;
    wire        even_beat = beat && !phase;
    wire        odd_beat  = beat &&  phase;

    always @(posedge clk) begin
        if (!rst_n)
            phase <= 1'b0;
        else if (beat)
            phase <= ~phase;
    end

    always @(posedge clk) begin
        if (even_beat)
            even_hold <= s_data;
    end

    // 奇位拍成对: hi = z[2i+1] (当前拍), lo = z[2i] (保持寄存)
    wire         pair_v  = odd_beat;
    wire [255:0] pair_hi = s_data;
    wire [255:0] pair_lo = even_hold;

    // ------------------------------------------------------------------
    // stage 1: d = (z[2i+1] - z[2i]) mod p   (fr_addsub sub: 借位 +p)
    // ------------------------------------------------------------------
    wire         d_v;
    wire [255:0] d;

    fr_addsub #(
        .LATENCY (AS_LAT)
    ) u_sub (
        .clk     (clk),
        .rst_n   (rst_n),
        .s_valid (pair_v),
        .s_ready (),
        .is_sub  (1'b1),
        .a       (pair_hi),
        .b       (pair_lo),
        .m_valid (d_v),
        .m_ready (1'b1),
        .c       (d)
    );

    // ------------------------------------------------------------------
    // stage 2: t0 = REDC(d * r)   (输出恒 < p)
    // ------------------------------------------------------------------
    wire         t0_v;
    wire [255:0] t0;

    fr_mul_mont #(
        .LATENCY (MUL_LAT)
    ) u_mul (
        .clk     (clk),
        .rst_n   (rst_n),
        .s_valid (d_v),
        .s_ready (),
        .a       (d),
        .b       (r),
        .m_valid (t0_v),
        .m_ready (1'b1),
        .c       (t0)
    );

    // ------------------------------------------------------------------
    // stage 3: t = REDC(t0 * R²) = d·r  (裸模乘语义, 抵消 REDC 的 R^{-1};
    //          第二级乘常量 FR_R2_256, 输出恒 < p)
    // ------------------------------------------------------------------
    wire         t_v;
    wire [255:0] t;

    fr_mul_mont #(
        .LATENCY (MUL_LAT)
    ) u_mul_r2 (
        .clk     (clk),
        .rst_n   (rst_n),
        .s_valid (t0_v),
        .s_ready (),
        .a       (t0),
        .b       (`FR_R2_256),
        .m_valid (t_v),
        .m_ready (1'b1),
        .c       (t)
    );

    // ------------------------------------------------------------------
    // a 侧延迟线: pair_lo 延迟 AD = AS_LAT + 2·MUL_LAT 拍, 精确对齐 t。
    // t_v = pair_v 延迟 AS_LAT(sub) + 2·MUL_LAT(两级 mul) = AD, 与
    // lo_v[AD-1] 同源同深, 二者天然一致。
    // ------------------------------------------------------------------
    localparam integer AD = AS_LAT + 2*MUL_LAT;

    reg [255:0] lo_d [0:AD-1];
    reg         lo_v [0:AD-1];
    integer     i;

    always @(posedge clk) begin
        if (!rst_n) begin
            for (i = 0; i < AD; i = i + 1)
                lo_v[i] <= 1'b0;
        end else begin
            lo_v[0] <= pair_v;
            lo_d[0] <= pair_lo;
            for (i = 1; i < AD; i = i + 1) begin
                lo_v[i] <= lo_v[i-1];
                lo_d[i] <= lo_d[i-1];
            end
        end
    end

    // ------------------------------------------------------------------
    // stage 3: z' = (z[2i] + t) mod p   (fr_addsub add: 和 < 2p, 一次条件减)
    // ------------------------------------------------------------------
    wire         z_v;
    wire [255:0] z_o;

    fr_addsub #(
        .LATENCY (AS_LAT)
    ) u_add (
        .clk     (clk),
        .rst_n   (rst_n),
        .s_valid (lo_v[AD-1]),
        .s_ready (),
        .is_sub  (1'b0),
        .a       (lo_d[AD-1]),
        .b       (t),
        .m_valid (z_v),
        .m_ready (1'b1),
        .c       (z_o)
    );

    assign m_valid = z_v;
    assign m_data  = z_o;

endmodule
