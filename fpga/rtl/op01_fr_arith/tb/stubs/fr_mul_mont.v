// ============================================================================
// fr_mul_mont.v -- 【仿真 STUB】REDC Montgomery 乘法
//
// 注意: 这是顶层 tb 联调用的行为级替身 (tb/stubs/), 接口与 ARCH_OP01_M2.md §2.2
// 完全一致; rtl/common/fr_mul_mont.v 就绪后由 sim/run_top_sim.sh 自动切换。
// 实现: 行为级并行 REDC (R=2^256):
//   T = a*b ; m = T[255:0]*N' mod 2^256 ; X = T + m*p ; c = (X>>256 < p) ? : -p
// X[255:0] 必为 0 (输入 < p 的 REDC 性质), stub 内含仿真自检。
// ============================================================================
`timescale 1ns / 1ps

`include "fr_pkg.vh"

module fr_mul_mont #(
    parameter integer LATENCY = 24
)(
    input  wire         clk,
    input  wire         rst_n,
    input  wire         s_valid,
    output wire         s_ready,
    input  wire [255:0] a,            // Montgomery 域, < p
    input  wire [255:0] b,            // Montgomery 域, < p
    output wire         m_valid,
    input  wire         m_ready,
    output wire [255:0] c             // = a*b*R^{-1} mod p, < p (已条件减)
);

    // ---- 行为级 REDC 组合计算 ----
    wire [511:0] T   = a * b;
    wire [255:0] Tlo = T[255:0];
    wire [255:0] m   = Tlo * `FR_NP_256;              // mod 2^256 (取低位)
    wire [511:0] X   = T + m * `FR_P_256;             // X < 1.45p*R < 2^512
    wire [255:0] u   = X[511:256];                    // u < 1.45p < 2p
    wire [255:0] c_r = (u >= `FR_P_256) ? (u - `FR_P_256) : u;

    // ---- LATENCY 级 valid 流水 (II=1, 支持反压) ----
    reg  [LATENCY-1:0] v;
    reg  [255:0]       d [0:LATENCY-1];

    wire m_valid_w = v[LATENCY-1];
    wire adv    = m_ready || !m_valid_w;
    wire accept = s_valid && adv;

    assign s_ready = adv;
    assign m_valid = m_valid_w;
    assign c       = d[LATENCY-1];

    integer i;
    always @(posedge clk) begin
        if (!rst_n) begin
            v <= {LATENCY{1'b0}};
        end else begin
            if (accept) begin
                d[0] <= c_r;
                // REDC 自检: 输入 < p 时 X 低 256 位必须为 0
                if (X[255:0] != 256'd0)
                    $display("[fr_mul_mont STUB][WARN] X[255:0]!=0: a=%h b=%h X=%h",
                             a, b, X);
            end
            if (adv) begin
                v[0] <= accept;
                for (i = 1; i < LATENCY; i = i + 1) begin
                    v[i] <= v[i-1];
                    d[i] <= d[i-1];
                end
            end
        end
    end

endmodule
