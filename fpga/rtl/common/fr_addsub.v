// fr_addsub.v -- BN254 Fr modular add / subtract, full-rate (II=1)
//
// Contract: fpga/docs/ARCH_OP01_M2.md §2.3
//   is_sub = 0: c = (a + b) mod p   -- a,b < p so sum < 2p: one conditional
//                                     subtraction (sum >= p -> sum - p).
//   is_sub = 1: c = (a - b) mod p   -- 257-bit subtract; on borrow wrap by
//                                     adding p (result < p, no second borrow).
//   is_sub travels with the record through the pipeline (registered at entry).
//
// Structure (LATENCY = L >= 2):
//   stage 1     : input register (a, b, is_sub, valid)
//   stage 2..L-1: (L-2) pass-through record stages
//   stage L     : modular add/sub + correction computed from the LAST record
//                 stage (not from the live inputs), registered with m_valid.
//   For L == 1 the record chain collapses and the compute feeds the output
//   register directly from the live inputs.  Total latency is exactly LATENCY
//   cycles from the s_valid/s_ready handshake to m_valid of the same beat.
//   s_ready is tied high (v1 has no backpressure); m_ready is accepted.
//
`timescale 1ns / 1ps
`include "fr_pkg.vh"

module fr_addsub #(
    parameter integer LATENCY = 3
)(
    input  wire         clk,
    input  wire         rst_n,               // synchronous, active low
    input  wire         s_valid,
    output wire         s_ready,
    input  wire         is_sub,              // 0 = add, 1 = sub
    input  wire [255:0] a,                   // < p
    input  wire [255:0] b,                   // < p
    output wire         m_valid,
    input  wire         m_ready,             // accepted (v1: no stall logic)
    output wire [255:0] c                    // (a +/- b) mod p, < p
);

    assign s_ready = 1'b1;

    // shared modular add/sub core: (a +/- b) mod p, operands < p
    function [255:0] fr_addsub_core;
        input [255:0] ai;
        input [255:0] bi;
        input         sub_i;
        reg   [256:0] sum_e;
        reg   [256:0] diff_e;
        reg   [255:0] add_r;
        reg   [255:0] sub_r;
        begin
            sum_e  = {1'b0, ai} + {1'b0, bi};
            if (sum_e >= {1'b0, `FR_P_256})
                add_r = sum_e[255:0] - `FR_P_256;    // sum < 2p: no borrow
            else
                add_r = sum_e[255:0];
            diff_e = {1'b0, ai} - {1'b0, bi};
            if (diff_e[256])
                sub_r = diff_e[255:0] + `FR_P_256;   // borrow: wrap by +p
            else
                sub_r = diff_e[255:0];
            fr_addsub_core = sub_i ? sub_r : add_r;
        end
    endfunction

    generate
        if (LATENCY <= 1) begin : g_lat1
            reg [255:0] c_r;
            reg         v_r;

            always @(posedge clk) begin
                if (!rst_n)
                    v_r <= 1'b0;
                else begin
                    v_r <= s_valid;
                    c_r <= fr_addsub_core(a, b, is_sub);
                end
            end

            assign m_valid = v_r;
            assign c       = c_r;
        end else begin : g_pipe
            localparam integer PD = LATENCY - 1;   // record stages before output reg

            reg [255:0] a_pipe   [0:PD-1];
            reg [255:0] b_pipe   [0:PD-1];
            reg         sub_pipe [0:PD-1];
            reg         v_pipe   [0:PD-1];
            reg [255:0] c_r;
            reg         v_r;
            integer     i;

            always @(posedge clk) begin
                if (!rst_n) begin
                    for (i = 0; i < PD; i = i + 1)
                        v_pipe[i] <= 1'b0;
                    v_r <= 1'b0;
                end else begin
                    v_pipe[0]   <= s_valid;
                    a_pipe[0]   <= a;
                    b_pipe[0]   <= b;
                    sub_pipe[0] <= is_sub;
                    for (i = 1; i < PD; i = i + 1) begin
                        v_pipe[i]   <= v_pipe[i-1];
                        a_pipe[i]   <= a_pipe[i-1];
                        b_pipe[i]   <= b_pipe[i-1];
                        sub_pipe[i] <= sub_pipe[i-1];
                    end
                    // final stage: modular add/sub of the delayed record
                    v_r <= v_pipe[PD-1];
                    c_r <= fr_addsub_core(a_pipe[PD-1], b_pipe[PD-1], sub_pipe[PD-1]);
                end
            end

            assign m_valid = v_r;
            assign c       = c_r;
        end
    endgenerate

endmodule
