// synth_mul256_top.v -- standalone synthesis top for mul256_pipe v2 timing/
// utilization check (NOT part of any kernel build; consumed only by
// build/synth_check.sh, e.g.:
//   CLK_MHZ=250 ./synth_check.sh build/synth_mul256_top.v ).
//
// Configuration rationale: fr_mul_mont (LATENCY=24) instantiates mul256_pipe
// with LATENCY=8/7/7. LATENCY=7 is the tightest case (zero pad stages, valid
// chain = the 7 compression-core registers), so it is used here. Inputs are
// pre-registered in this wrapper so every DUT-internal path is FF->FF,
// matching the on-chip environment where a/b always come from upstream
// registers (fr_mul_mont chains three instances back to back) rather than
// from device pads. m_ready is tied high (the multiplier never stalls,
// s_ready is a constant-1 output by contract).
`timescale 1ns / 1ps

module synth_mul256_top (
    input  wire         clk,
    input  wire         rst_n,
    input  wire         s_valid,
    input  wire [255:0] a,
    input  wire [255:0] b,
    output wire [511:0] p,
    output wire         m_valid,
    output wire         s_ready
);
    // input registers: emulate the FF->FF on-chip environment
    reg         v_r;
    reg [255:0] a_r;
    reg [255:0] b_r;
    always @(posedge clk) begin
        v_r <= s_valid;
        a_r <= a;
        b_r <= b;
    end

    mul256_pipe #(.LATENCY(7)) u_dut (
        .clk     (clk),
        .rst_n   (rst_n),
        .s_valid (v_r),
        .s_ready (s_ready),
        .a       (a_r),
        .b       (b_r),
        .m_valid (m_valid),
        .m_ready (1'b1),
        .p       (p)
    );

endmodule
