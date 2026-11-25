// fr_mul_mont.v -- BN254 Fr Montgomery multiplication (parallel REDC, R = 2^256)
//
// Contract: fpga/docs/ARCH_OP01_M2.md §2.2
//   c = REDC(a*b) = a*b*R^{-1} mod p,  a,b < p (Montgomery-domain elements),
//   output < p (single conditional subtraction is sufficient: REDC output
//   bound is < 1.45p < 2p for a,b < p).
//
// Dataflow (three mul256_pipe instances chained, each with its own output
// register; no backpressure anywhere so the stream never bubbles):
//   1) T  = a * b                (512-bit, mul256_pipe #1)          T < p^2 < 2^508
//   2) m  = T[255:0] * N'        mod 2^256 (mul256_pipe #2, low 256 of product)
//                                  N' = `FR_NP_256 = -p^{-1} mod 2^256
//   3) mp = m * p                (512-bit, mul256_pipe #3)          mp < 2^510
//   4) X  = T_dly + mp           (513-bit ext sum, take [511:0])
//        T_dly is the full T delayed by the depth of stages 2+3 so it realigns
//        with mp. Math: X = T + m*p < 2^511 (fits 512 bits) and
//        X[255:0] == 0 exactly (since N'*p == -1 mod 2^256); both properties
//        are checked on every beat via an on-the-fly $error + error counter.
//   5) u  = X[511:256]           u < 1.45p < 2p
//      c  = (u >= p) ? u - p : u (registered, no borrow possible)
//
// Latency: total = L1 + L2 + L3 + 2 cycles, where stage 4 (X adder register)
// and stage 5 (conditional-subtract register) contribute the +2.  With the
// default LATENCY=24: L1=8, L2=7, L3=7, +2 -> exactly 24 cycles from the
// s_valid/s_ready handshake to m_valid of the same beat.
//
`timescale 1ns / 1ps
`include "fr_pkg.vh"

module fr_mul_mont #(
    parameter integer LATENCY = 24
)(
    input  wire         clk,
    input  wire         rst_n,               // synchronous, active low
    input  wire         s_valid,
    output wire         s_ready,
    input  wire [255:0] a,                   // Montgomery domain, < p
    input  wire [255:0] b,                   // Montgomery domain, < p
    output wire         m_valid,
    input  wire         m_ready,             // accepted (v1: no stall logic)
    output wire [255:0] c                    // = a*b*R^{-1} mod p, < p
);

    // ------------------------------------------------------------------
    // latency budget split over the three multipliers (+2 tail registers).
    // Exact for LATENCY >= 5 (default 24). Smaller values are clamped so
    // every stage stays >= 1 rather than breaking elaboration.
    // ------------------------------------------------------------------
    localparam integer L_RAW = (LATENCY - 2) / 3;
    localparam integer L2    = (L_RAW < 1) ? 1 : L_RAW;             // m = T_lo * N'
    localparam integer L3    = L2;                                  // mp = m * p
    localparam integer L1    = (LATENCY > L2 + L3 + 2) ? (LATENCY - L2 - L3 - 2)
                                                             : 1;    // T = a * b

    // ------------------------------------------------------------------
    // stage 1: T = a * b
    // ------------------------------------------------------------------
    wire         t_valid;
    wire [511:0] t;

    mul256_pipe #(.LATENCY(L1)) u_mul_t (
        .clk     (clk),
        .rst_n   (rst_n),
        .s_valid (s_valid),
        .s_ready (s_ready),
        .a       (a),
        .b       (b),
        .m_valid (t_valid),
        .m_ready (1'b1),
        .p       (t)
    );

    // ------------------------------------------------------------------
    // stage 2: m = T[255:0] * N' mod 2^256 (low half of the 512-bit product)
    // ------------------------------------------------------------------
    wire         m_valid_i;
    wire [511:0] m_prod;
    wire [255:0] m = m_prod[255:0];

    mul256_pipe #(.LATENCY(L2)) u_mul_m (
        .clk     (clk),
        .rst_n   (rst_n),
        .s_valid (t_valid),
        .s_ready (),
        .a       (t[255:0]),
        .b       (`FR_NP_256),
        .m_valid (m_valid_i),
        .m_ready (1'b1),
        .p       (m_prod)
    );

    // ------------------------------------------------------------------
    // stage 3: mp = m * p
    // ------------------------------------------------------------------
    wire         mp_valid;
    wire [511:0] mp;

    mul256_pipe #(.LATENCY(L3)) u_mul_mp (
        .clk     (clk),
        .rst_n   (rst_n),
        .s_valid (m_valid_i),
        .s_ready (),
        .a       (m),
        .b       (`FR_P_256),
        .m_valid (mp_valid),
        .m_ready (1'b1),
        .p       (mp)
    );

    // ------------------------------------------------------------------
    // T realignment: delay full T by L2+L3 stages so it meets mp at the
    // X adder. Runs in lockstep with the multiplier chain (no backpressure).
    // ------------------------------------------------------------------
    localparam integer TD = L2 + L3;

    reg [511:0] t_d [0:TD-1];
    reg         t_v [0:TD-1];
    integer     i;

    always @(posedge clk) begin
        if (!rst_n) begin
            for (i = 0; i < TD; i = i + 1)
                t_v[i] <= 1'b0;
        end else begin
            t_v[0] <= t_valid;
            t_d[0] <= t;
            for (i = 1; i < TD; i = i + 1) begin
                t_v[i] <= t_v[i-1];
                t_d[i] <= t_d[i-1];
            end
        end
    end

    wire [511:0] t_al   = t_d[TD-1];      // aligned T (valid = mp_valid)
    wire         t_al_v = t_v[TD-1];

    // ------------------------------------------------------------------
    // stage 4: X = T + m*p  (X < 2^511 -> 512 bits suffice; 513th bit kept
    // only as an overflow guard) + REDC invariant check (X[255:0] == 0).
    // ------------------------------------------------------------------
    wire [512:0] x_ext = {1'b0, t_al} + {1'b0, mp};

    reg [511:0]  x_r;
    reg          x_v;

    // debug counter for the REDC invariant (tb checks it hierarchically)
    reg [31:0]   dbg_xlow_err_cnt;

    always @(posedge clk) begin
        if (!rst_n) begin
            x_v <= 1'b0;
            dbg_xlow_err_cnt <= 32'd0;
        end else begin
            x_v <= mp_valid;              // t_al_v == mp_valid by construction
            x_r <= x_ext[511:0];
            if (mp_valid && (x_ext[255:0] != 256'd0 || x_ext[512])) begin
                dbg_xlow_err_cnt <= dbg_xlow_err_cnt + 32'd1;
                $error("fr_mul_mont: REDC invariant violated: X[255:0]=%h carry=%b",
                       x_ext[255:0], x_ext[512]);
            end
        end
    end

    // ------------------------------------------------------------------
    // stage 5: conditional subtraction.  u = X[511:256] < 2p, so u - p
    // never borrows and one pass yields c < p.
    // ------------------------------------------------------------------
    wire [255:0] u     = x_r[511:256];
    wire [255:0] u_sub = u - `FR_P_256;
    wire [255:0] c_nxt = (u >= `FR_P_256) ? u_sub : u;

    reg [255:0]  c_r;
    reg          c_v;

    always @(posedge clk) begin
        if (!rst_n)
            c_v <= 1'b0;
        else begin
            c_v <= x_v;
            c_r <= c_nxt;
        end
    end

    assign m_valid = c_v;
    assign c       = c_r;

endmodule
