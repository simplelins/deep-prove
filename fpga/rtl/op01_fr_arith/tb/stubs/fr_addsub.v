// ============================================================================
// fr_addsub.v -- 【仿真 STUB】BN254 Fr 模加/模减
//
// 注意: 这是顶层 tb 联调用的行为级替身 (tb/stubs/), 接口与 ARCH_OP01_M2.md §2.3
// 完全一致; rtl/common/fr_addsub.v 就绪后由 sim/run_top_sim.sh 自动切换。
// 实现: add: (a+b) >= p 则减 p (a,b < p -> 和 < 2p, 一次条件减足够);
//       sub: a-b 借位则 +p; is_sub 随流水寄存, 全流水 II=1。
// ============================================================================
`timescale 1ns / 1ps

`include "fr_pkg.vh"

module fr_addsub #(
    parameter integer LATENCY = 3
)(
    input  wire         clk,
    input  wire         rst_n,
    input  wire         s_valid,
    output wire         s_ready,
    input  wire         is_sub,       // 0=add, 1=sub
    input  wire [255:0] a,            // < p
    input  wire [255:0] b,            // < p
    output wire         m_valid,
    input  wire         m_ready,
    output wire [255:0] c             // (a±b) mod p, < p
);

    // ---- 行为级计算 (入口组合) ----
    wire [255:0] sum   = a + b;
    wire [255:0] add_r = (sum >= `FR_P_256) ? (sum - `FR_P_256) : sum;
    wire [255:0] dif   = a - b;
    wire [255:0] sub_r = (a >= b) ? dif : (dif + `FR_P_256);

    // ---- LATENCY 级 valid 流水, payload 含 is_sub (随流水寄存) ----
    reg  [LATENCY-1:0] v;
    reg  [255:0]       d_add [0:LATENCY-1];
    reg  [255:0]       d_sub [0:LATENCY-1];
    reg                d_flag [0:LATENCY-1];

    wire m_valid_w = v[LATENCY-1];
    wire adv    = m_ready || !m_valid_w;
    wire accept = s_valid && adv;

    assign s_ready = adv;
    assign m_valid = m_valid_w;
    assign c       = d_flag[LATENCY-1] ? d_sub[LATENCY-1] : d_add[LATENCY-1];

    integer i;
    always @(posedge clk) begin
        if (!rst_n) begin
            v <= {LATENCY{1'b0}};
        end else if (adv) begin
            v[0] <= accept;
            if (accept) begin
                d_add[0]  <= add_r;
                d_sub[0]  <= sub_r;
                d_flag[0] <= is_sub;
            end
            for (i = 1; i < LATENCY; i = i + 1) begin
                v[i]      <= v[i-1];
                d_add[i]  <= d_add[i-1];
                d_sub[i]  <= d_sub[i-1];
                d_flag[i] <= d_flag[i-1];
            end
        end
    end

endmodule
