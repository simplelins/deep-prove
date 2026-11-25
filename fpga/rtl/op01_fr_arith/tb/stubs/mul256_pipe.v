// ============================================================================
// mul256_pipe.v -- 【仿真 STUB】256x256 -> 512 流水乘法器
//
// 注意: 这是顶层 tb 联调用的行为级替身 (tb/stubs/), 接口与 ARCH_OP01_M2.md §2.1
// 完全一致; rtl/common/mul256_pipe.v (rtl-core agent 实现) 就绪后由
// sim/run_top_sim.sh 自动切换到真模块, 本文件仅用于 stub 模式。
// 实现: 行为级 `a*b` + LATENCY 级 valid 流水 (II=1, 支持反压, xsim 精确)。
// ============================================================================
`timescale 1ns / 1ps

module mul256_pipe #(
    parameter integer LATENCY = 16
)(
    input  wire         clk,
    input  wire         rst_n,        // 同步低有效
    input  wire         s_valid,
    output wire         s_ready,
    input  wire [255:0] a,            // 无符号整数
    input  wire [255:0] b,
    output wire         m_valid,
    input  wire         m_ready,
    output wire [511:0] p             // 完整 512-bit 乘积
);

    reg  [LATENCY-1:0] v;
    reg  [511:0]       d [0:LATENCY-1];

    wire m_valid_w = v[LATENCY-1];
    // 出口空闲或被接受时整条流水推进 (标准 valid 流水, 反压时全保持)
    wire adv    = m_ready || !m_valid_w;
    wire accept = s_valid && adv;

    assign s_ready = adv;
    assign m_valid = m_valid_w;
    assign p       = d[LATENCY-1];

    integer i;
    always @(posedge clk) begin
        if (!rst_n) begin
            v <= {LATENCY{1'b0}};
        end else if (adv) begin
            v[0] <= accept;
            if (accept) d[0] <= a * b;
            for (i = 1; i < LATENCY; i = i + 1) begin
                v[i] <= v[i-1];
                d[i] <= d[i-1];
            end
        end
    end

endmodule
