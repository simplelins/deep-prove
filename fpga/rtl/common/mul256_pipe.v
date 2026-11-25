// mul256_pipe.v -- 256x256 -> 512 unsigned pipelined multiplier (v3, explicit DSP chunking)
//
// Contract: fpga/docs/ARCH_OP01_M2.md §2.1 (interface frozen)
//   * II=1 valid/ready streaming, s_ready tied high (no backpressure, same as v1)
//   * m_valid asserted exactly LATENCY cycles after the s_valid/s_ready
//     handshake of the corresponding beat (m_ready assumed high; never stalls)
//   * p = full 512-bit unsigned product a*b
//   * only the valid chain is reset; data registers are don't-care while invalid
//
// WHY v2: v1 computed the whole product with one behavioral `a*b` feeding the
// output register. Vivado maps that to a giant LUT cloud (WNS = -77.5 ns on
// U250) -- the root cause of the missing timing closure. v2 keeps the ports,
// handshake and the LATENCY contract bit-for-bit identical, but rewrites the
// datapath as a 4x4-limb column-compression tree (xsim golden results unchanged).
//
// WHY v3: the v2 stage-1 behavioral 64x64 `a_limb[i]*b_limb[j]` multiplies
// hand Vivado total decomposition freedom, and Vivado uses it aggressively:
// the post-synth netlist splits every 64x64 into 4-deep DSP48E2 cascade
// chains that accumulate across the 17-bit partial-product columns via
// PCIN/PCOUT with PCIN>>17 shifted folding, realigns operands with SRL16E
// delay lines, and captures part of the pp bank inside DSP P registers --
// i.e. the carry/alignment bookkeeping lives in inferred structure the RTL
// can neither see nor constrain. Two consequences drove the v3 rewrite:
//   1. The original "postsynth functional miscompile" repro was eventually
//      traced to a TB artifact, NOT a wrong mapping: glbl holds GSR for
//      ROC_WIDTH = 100000 ps = 100 ns and the netlist's inserted BUFGCE
//      gates the clock during GSR, so any beats driven inside that window
//      are merged/lost and the expected-value queue misaligns (measured
//      beat shift, exp[k] vs got[k-5], deterministic-vector match). With
//      reset held past the GSR window, the v2 netlists (mul256_pipe
//      LATENCY=16 and LATENCY=7, and the full fr_mul_mont L=8/7/7 chain)
//      PASS clean steady-state functional sim, including 1000-vector
//      golden runs. The board symptom therefore remains unexplained by a
//      unit-level functional netlist bug; suspects are the full-kernel
//      synthesis context (resource pressure changes Vivado's DSP mapping
//      decisions) or a path outside this module.
//   2. Because correctness of the v2 mapping rests entirely on inferred
//      cascade/fold structure, it is fragile across synthesis contexts
//      (mapping changes run-to-run / top-to-top). v3 removes ALL inference
//      freedom: each 64-bit limb is split into four chunks (17/17/17/13
//      bits), every chunk product is a standalone signed 27x18 multiply
//      (zero-extended operands so signed == unsigned; exact fit for ONE
//      DSP48E2, no cross-DSP decomposition possible), chunk products of the
//      same 17-bit output column are summed explicitly (<= 4 terms, < 2^36,
//      no DSP cascade needed for correctness), and the 7 column sums are
//      assembled at fixed 17-bit staggers into the same 128-bit pp
//      registers. The v3 netlist contains ZERO PCIN/PCOUT cascades (240
//      pure-multiply DSPs + 16 M-port absorbs), so its arithmetic cannot
//      depend on inferred DSP interconnect. Stages 2-6, the valid chain,
//      the interface and the LATENCY contract are bit-for-bit v2; cost is
//      ~46 MHz of standalone Fmax (268.7 -> 222.7, still >= 2x the 100 MHz
//      board target), spent on the now-explicit fabric assembly adder.
//
// v2 datapath (CORE_STAGES = 7 register stages; for LATENCY >= 7 the measured
// depth is exactly LATENCY via (LATENCY-7) v1-style a/b pad stages in front):
//
//   pad         : (LATENCY-7) a/b record stages (0 when LATENCY == 7)
//   stage 0     : input register a0/b0
//   stage 1     : 16 partial products pp[i][j] = a_limb[i]*b_limb[j], each
//                 64x64 limb multiply written as an explicit 4x17-bit chunk
//                 decomposition (16 signed 27x18 chunk products -> per-column
//                 sums -> 17-bit-stagger assembly, see WHY v3); Vivado maps
//                 one DSP48E2 per chunk product (256 total,
//                 see build/synth_check/<top>/utilization.txt for the count)
//   stage 2     : per-column 3:2 CSA trees. The 512-bit product is 8 columns
//                 of 64 bits; column c collects the low limbs of pp[i][j]
//                 (i+j == c) and the high limbs (i+j+1 == c) -> 1..7 addends,
//                 zero-padded to 8 slots of 67 bits (7*2^64 < 2^67).
//                 Tree 8->6->4->3 rows (5 CSAs, 3 XOR-only levels). All CSA
//                 carries stay inside the column: no cross-column combinational
//                 chain in this stage.
//   stage 3     : per column: last 3:2 CSA + 67-bit CARRY8 add -> W_c < 7*2^64;
//                 L_c = W_c[63:0], H_c = W_c[66:64]. H_c <= 6 is the "small
//                 cross-column carry" (3 bits, well inside the <=6-bit budget),
//                 and it is REGISTERED here.
//   stage 4     : fold the registered carry of column c-1: G_c = L_c + H_{c-1}
//                 (8 independent 65-bit adds -> 64-bit CARRY8 chains; no
//                 combinational path crosses a column boundary) ->
//                 F_c = G_c[63:0], E_c = G_c[64] (0/1 spill bit)
//   stage 5     : low 256-bit CARRY8 CPA: {F3,F2,F1,F0} + E0/E1/E2 placed at
//                 bits 64/128/192 -> lo_r + carry bit c_lo
//   stage 6     : high 256-bit CARRY8 CPA: {F7,F6,F5,F4} + E3..E6 at bits
//                 0/64/128/192 + c_lo -> p. The 257th bit and E7 are
//                 mathematically 0 (a*b < 2^512 for 256-bit operands).
//
// Cross-column carry timing rationale (H_c, 3 bits <= 6, contract budget 6):
//   - stage 2 trees are column-local carry-save (XOR only) -> no chain;
//   - stage 3 emits H_c from one column-local 67-bit CARRY8 chain (~9 CARRY8);
//   - stage 4 consumes H_{c-1} FROM A REGISTER -> one 64-bit CARRY8 chain;
//   - the E_c spill bits re-enter only as sparse addends of the 256-bit CPAs
//     in stages 5/6 -> at most one 256-bit carry chain per clock cycle.
//
// CODING STYLE NOTE: stages 2-4 are written FLAT (8 columns explicitly
// unrolled, constant array indices, one always block per register bank).
// An earlier generate-based version (genvar-indexed unpacked slot arrays +
// wire-initializer chains inside generate blocks) elaborated incorrectly
// under xsim; the flat form is simulator-robust and synthesizes to the
// identical netlist structure.
//
// For LATENCY < 7 (no current consumer: fr_mul_mont LATENCY=24 splits into
// 8/7/7, all other users pass 24 or the 16 default) the module falls back to
// the v1 behavioral datapath so the latency contract still holds exactly;
// timing closure of that legacy range is the caller's responsibility.
//
`timescale 1ns / 1ps

module mul256_pipe #(
    parameter integer LATENCY = 16           // measured pipeline depth in cycles
)(
    input  wire         clk,
    input  wire         rst_n,               // synchronous, active low
    // input side handshake (II=1)
    input  wire         s_valid,
    output wire         s_ready,
    input  wire [255:0] a,                   // unsigned integer, no domain check here
    input  wire [255:0] b,
    // output side handshake (II=1)
    output wire         m_valid,
    input  wire         m_ready,             // accepted (no stall logic, same as v1)
    output wire [511:0] p                    // full 512-bit product
);

    // column-compression core depth (stage 0 .. stage 6 above)
    localparam integer CORE_STAGES = 7;
    // column row width: a column's total value is < 7*2^64 < 2^67
    localparam integer RW = 67;

    // v1 semantics: always accept, never stall (infinitely-elastic pipeline)
    assign s_ready = 1'b1;

    // ------------------------------------------------------------------
    // 3:2 carry-save adder on RW-bit rows. Returns {carry_row, sum_row}
    // (each RW bits); the carry row is shifted left by one position. The top
    // carry bit c[RW-1] is provably 0 (any CSA input subset sums to < 2^RW
    // because the whole column value is < 7*2^64 < 2^RW), so the shift never
    // overflows the RW-bit row and the reduction stays exact.
    // ------------------------------------------------------------------
    function automatic [2*RW-1:0] csa67;
        input [RW-1:0] x;
        input [RW-1:0] y;
        input [RW-1:0] z;
        reg [RW-1:0] s;
        reg [RW-1:0] c;
        integer k;
        begin
            for (k = 0; k < RW; k = k + 1) begin
                s[k] = x[k] ^ y[k] ^ z[k];
                c[k] = (x[k] & y[k]) | (x[k] & z[k]) | (y[k] & z[k]);
            end
            csa67 = {c[RW-2:0], 1'b0, s};
        end
    endfunction

    generate
        // --------------------------------------------------------------
        // v2 column-compression core (LATENCY >= CORE_STAGES)
        // --------------------------------------------------------------
        if (LATENCY >= CORE_STAGES) begin : g_coltree

            localparam integer D  = LATENCY - CORE_STAGES; // a/b pad stages
            localparam integer DP = (D > 0) ? D : 1;       // legal array bound

            // ---------------- valid chain: D pad regs + 7 core regs --------
            reg v_pad [0:DP-1];
            reg v0, v1, v2, v3, v4, v5, v_r;
            integer vi;

            wire v_in;
            if (D > 0) begin : g_vsrc
                assign v_in = v_pad[D-1];
            end else begin : g_vsrc
                assign v_in = s_valid;
            end

            always @(posedge clk) begin
                if (!rst_n) begin
                    for (vi = 0; vi < D; vi = vi + 1)
                        v_pad[vi] <= 1'b0;
                    v0 <= 1'b0; v1 <= 1'b0; v2 <= 1'b0; v3 <= 1'b0;
                    v4 <= 1'b0; v5 <= 1'b0; v_r <= 1'b0;
                end else begin
                    if (D > 0) begin
                        v_pad[0] <= s_valid;
                        for (vi = 1; vi < D; vi = vi + 1)
                            v_pad[vi] <= v_pad[vi-1];
                    end
                    v0 <= v_in;
                    v1 <= v0;
                    v2 <= v1;
                    v3 <= v2;
                    v4 <= v3;
                    v5 <= v4;
                    v_r <= v5;
                end
            end

            assign m_valid = v_r;

            // ---------------- a/b pad record stages (data, no reset) -------
            reg [255:0] a_pad [0:DP-1];
            reg [255:0] b_pad [0:DP-1];
            integer pi;

            always @(posedge clk) begin
                if (D > 0) begin
                    a_pad[0] <= a;
                    b_pad[0] <= b;
                    for (pi = 1; pi < D; pi = pi + 1) begin
                        a_pad[pi] <= a_pad[pi-1];
                        b_pad[pi] <= b_pad[pi-1];
                    end
                end
            end

            wire [255:0] a_in;
            wire [255:0] b_in;
            if (D > 0) begin : g_psrc
                assign a_in = a_pad[D-1];
                assign b_in = b_pad[D-1];
            end else begin : g_psrc
                assign a_in = a;
                assign b_in = b;
            end

            // ---------------- stage 0: input register ----------------------
            reg [255:0] a0, b0;
            always @(posedge clk) begin
                a0 <= a_in;
                b0 <= b_in;
            end

            // ------- stage 1: 16 partial products -- v3 explicit 4x17 chunk -------
            // ------- decomposition (each chunk product = one DSP48E2, all  -------
            // ------- accumulation written out explicitly, see WHY v3)       -------
            wire [63:0] a_l0 = a0[63:0];
            wire [63:0] a_l1 = a0[127:64];
            wire [63:0] a_l2 = a0[191:128];
            wire [63:0] a_l3 = a0[255:192];
            wire [63:0] b_l0 = b0[63:0];
            wire [63:0] b_l1 = b0[127:64];
            wire [63:0] b_l2 = b0[191:128];
            wire [63:0] b_l3 = b0[255:192];

            (* use_dsp = "yes" *) reg [127:0] pp00, pp01, pp02, pp03;
            (* use_dsp = "yes" *) reg [127:0] pp10, pp11, pp12, pp13;
            (* use_dsp = "yes" *) reg [127:0] pp20, pp21, pp22, pp23;
            (* use_dsp = "yes" *) reg [127:0] pp30, pp31, pp32, pp33;

            // ---- 17-bit chunk operands: c0=[16:0] c1=[33:17] c2=[50:34] c3=[63:51] --
            // zero-extended into DSP48E2 signed A(27b)/B(18b) ports, MSB=0, so the
            // signed product equals the unsigned chunk product and every chunk pair
            // fits ONE DSP48E2 with zero decomposition freedom (v3 root-cause fix).
            wire signed [26:0] a_c00 = {10'd0, a_l0[16:0]};
            wire signed [26:0] a_c01 = {10'd0, a_l0[33:17]};
            wire signed [26:0] a_c02 = {10'd0, a_l0[50:34]};
            wire signed [26:0] a_c03 = {14'd0, a_l0[63:51]};
            wire signed [26:0] a_c10 = {10'd0, a_l1[16:0]};
            wire signed [26:0] a_c11 = {10'd0, a_l1[33:17]};
            wire signed [26:0] a_c12 = {10'd0, a_l1[50:34]};
            wire signed [26:0] a_c13 = {14'd0, a_l1[63:51]};
            wire signed [26:0] a_c20 = {10'd0, a_l2[16:0]};
            wire signed [26:0] a_c21 = {10'd0, a_l2[33:17]};
            wire signed [26:0] a_c22 = {10'd0, a_l2[50:34]};
            wire signed [26:0] a_c23 = {14'd0, a_l2[63:51]};
            wire signed [26:0] a_c30 = {10'd0, a_l3[16:0]};
            wire signed [26:0] a_c31 = {10'd0, a_l3[33:17]};
            wire signed [26:0] a_c32 = {10'd0, a_l3[50:34]};
            wire signed [26:0] a_c33 = {14'd0, a_l3[63:51]};
            wire signed [17:0] b_c00 = {1'd0, b_l0[16:0]};
            wire signed [17:0] b_c01 = {1'd0, b_l0[33:17]};
            wire signed [17:0] b_c02 = {1'd0, b_l0[50:34]};
            wire signed [17:0] b_c03 = {5'd0, b_l0[63:51]};
            wire signed [17:0] b_c10 = {1'd0, b_l1[16:0]};
            wire signed [17:0] b_c11 = {1'd0, b_l1[33:17]};
            wire signed [17:0] b_c12 = {1'd0, b_l1[50:34]};
            wire signed [17:0] b_c13 = {5'd0, b_l1[63:51]};
            wire signed [17:0] b_c20 = {1'd0, b_l2[16:0]};
            wire signed [17:0] b_c21 = {1'd0, b_l2[33:17]};
            wire signed [17:0] b_c22 = {1'd0, b_l2[50:34]};
            wire signed [17:0] b_c23 = {5'd0, b_l2[63:51]};
            wire signed [17:0] b_c30 = {1'd0, b_l3[16:0]};
            wire signed [17:0] b_c31 = {1'd0, b_l3[33:17]};
            wire signed [17:0] b_c32 = {1'd0, b_l3[50:34]};
            wire signed [17:0] b_c33 = {5'd0, b_l3[63:51]};

            // ---- chunk products: pIJ_kl = A_I.chunk_k * B_J.chunk_l, value < 2^34 --
            wire signed [44:0] p00_00 = a_c00 * b_c00;
            wire signed [44:0] p00_01 = a_c00 * b_c01;
            wire signed [44:0] p00_02 = a_c00 * b_c02;
            wire signed [44:0] p00_03 = a_c00 * b_c03;
            wire signed [44:0] p00_10 = a_c01 * b_c00;
            wire signed [44:0] p00_11 = a_c01 * b_c01;
            wire signed [44:0] p00_12 = a_c01 * b_c02;
            wire signed [44:0] p00_13 = a_c01 * b_c03;
            wire signed [44:0] p00_20 = a_c02 * b_c00;
            wire signed [44:0] p00_21 = a_c02 * b_c01;
            wire signed [44:0] p00_22 = a_c02 * b_c02;
            wire signed [44:0] p00_23 = a_c02 * b_c03;
            wire signed [44:0] p00_30 = a_c03 * b_c00;
            wire signed [44:0] p00_31 = a_c03 * b_c01;
            wire signed [44:0] p00_32 = a_c03 * b_c02;
            wire signed [44:0] p00_33 = a_c03 * b_c03;
            wire signed [44:0] p01_00 = a_c00 * b_c10;
            wire signed [44:0] p01_01 = a_c00 * b_c11;
            wire signed [44:0] p01_02 = a_c00 * b_c12;
            wire signed [44:0] p01_03 = a_c00 * b_c13;
            wire signed [44:0] p01_10 = a_c01 * b_c10;
            wire signed [44:0] p01_11 = a_c01 * b_c11;
            wire signed [44:0] p01_12 = a_c01 * b_c12;
            wire signed [44:0] p01_13 = a_c01 * b_c13;
            wire signed [44:0] p01_20 = a_c02 * b_c10;
            wire signed [44:0] p01_21 = a_c02 * b_c11;
            wire signed [44:0] p01_22 = a_c02 * b_c12;
            wire signed [44:0] p01_23 = a_c02 * b_c13;
            wire signed [44:0] p01_30 = a_c03 * b_c10;
            wire signed [44:0] p01_31 = a_c03 * b_c11;
            wire signed [44:0] p01_32 = a_c03 * b_c12;
            wire signed [44:0] p01_33 = a_c03 * b_c13;
            wire signed [44:0] p02_00 = a_c00 * b_c20;
            wire signed [44:0] p02_01 = a_c00 * b_c21;
            wire signed [44:0] p02_02 = a_c00 * b_c22;
            wire signed [44:0] p02_03 = a_c00 * b_c23;
            wire signed [44:0] p02_10 = a_c01 * b_c20;
            wire signed [44:0] p02_11 = a_c01 * b_c21;
            wire signed [44:0] p02_12 = a_c01 * b_c22;
            wire signed [44:0] p02_13 = a_c01 * b_c23;
            wire signed [44:0] p02_20 = a_c02 * b_c20;
            wire signed [44:0] p02_21 = a_c02 * b_c21;
            wire signed [44:0] p02_22 = a_c02 * b_c22;
            wire signed [44:0] p02_23 = a_c02 * b_c23;
            wire signed [44:0] p02_30 = a_c03 * b_c20;
            wire signed [44:0] p02_31 = a_c03 * b_c21;
            wire signed [44:0] p02_32 = a_c03 * b_c22;
            wire signed [44:0] p02_33 = a_c03 * b_c23;
            wire signed [44:0] p03_00 = a_c00 * b_c30;
            wire signed [44:0] p03_01 = a_c00 * b_c31;
            wire signed [44:0] p03_02 = a_c00 * b_c32;
            wire signed [44:0] p03_03 = a_c00 * b_c33;
            wire signed [44:0] p03_10 = a_c01 * b_c30;
            wire signed [44:0] p03_11 = a_c01 * b_c31;
            wire signed [44:0] p03_12 = a_c01 * b_c32;
            wire signed [44:0] p03_13 = a_c01 * b_c33;
            wire signed [44:0] p03_20 = a_c02 * b_c30;
            wire signed [44:0] p03_21 = a_c02 * b_c31;
            wire signed [44:0] p03_22 = a_c02 * b_c32;
            wire signed [44:0] p03_23 = a_c02 * b_c33;
            wire signed [44:0] p03_30 = a_c03 * b_c30;
            wire signed [44:0] p03_31 = a_c03 * b_c31;
            wire signed [44:0] p03_32 = a_c03 * b_c32;
            wire signed [44:0] p03_33 = a_c03 * b_c33;
            wire signed [44:0] p10_00 = a_c10 * b_c00;
            wire signed [44:0] p10_01 = a_c10 * b_c01;
            wire signed [44:0] p10_02 = a_c10 * b_c02;
            wire signed [44:0] p10_03 = a_c10 * b_c03;
            wire signed [44:0] p10_10 = a_c11 * b_c00;
            wire signed [44:0] p10_11 = a_c11 * b_c01;
            wire signed [44:0] p10_12 = a_c11 * b_c02;
            wire signed [44:0] p10_13 = a_c11 * b_c03;
            wire signed [44:0] p10_20 = a_c12 * b_c00;
            wire signed [44:0] p10_21 = a_c12 * b_c01;
            wire signed [44:0] p10_22 = a_c12 * b_c02;
            wire signed [44:0] p10_23 = a_c12 * b_c03;
            wire signed [44:0] p10_30 = a_c13 * b_c00;
            wire signed [44:0] p10_31 = a_c13 * b_c01;
            wire signed [44:0] p10_32 = a_c13 * b_c02;
            wire signed [44:0] p10_33 = a_c13 * b_c03;
            wire signed [44:0] p11_00 = a_c10 * b_c10;
            wire signed [44:0] p11_01 = a_c10 * b_c11;
            wire signed [44:0] p11_02 = a_c10 * b_c12;
            wire signed [44:0] p11_03 = a_c10 * b_c13;
            wire signed [44:0] p11_10 = a_c11 * b_c10;
            wire signed [44:0] p11_11 = a_c11 * b_c11;
            wire signed [44:0] p11_12 = a_c11 * b_c12;
            wire signed [44:0] p11_13 = a_c11 * b_c13;
            wire signed [44:0] p11_20 = a_c12 * b_c10;
            wire signed [44:0] p11_21 = a_c12 * b_c11;
            wire signed [44:0] p11_22 = a_c12 * b_c12;
            wire signed [44:0] p11_23 = a_c12 * b_c13;
            wire signed [44:0] p11_30 = a_c13 * b_c10;
            wire signed [44:0] p11_31 = a_c13 * b_c11;
            wire signed [44:0] p11_32 = a_c13 * b_c12;
            wire signed [44:0] p11_33 = a_c13 * b_c13;
            wire signed [44:0] p12_00 = a_c10 * b_c20;
            wire signed [44:0] p12_01 = a_c10 * b_c21;
            wire signed [44:0] p12_02 = a_c10 * b_c22;
            wire signed [44:0] p12_03 = a_c10 * b_c23;
            wire signed [44:0] p12_10 = a_c11 * b_c20;
            wire signed [44:0] p12_11 = a_c11 * b_c21;
            wire signed [44:0] p12_12 = a_c11 * b_c22;
            wire signed [44:0] p12_13 = a_c11 * b_c23;
            wire signed [44:0] p12_20 = a_c12 * b_c20;
            wire signed [44:0] p12_21 = a_c12 * b_c21;
            wire signed [44:0] p12_22 = a_c12 * b_c22;
            wire signed [44:0] p12_23 = a_c12 * b_c23;
            wire signed [44:0] p12_30 = a_c13 * b_c20;
            wire signed [44:0] p12_31 = a_c13 * b_c21;
            wire signed [44:0] p12_32 = a_c13 * b_c22;
            wire signed [44:0] p12_33 = a_c13 * b_c23;
            wire signed [44:0] p13_00 = a_c10 * b_c30;
            wire signed [44:0] p13_01 = a_c10 * b_c31;
            wire signed [44:0] p13_02 = a_c10 * b_c32;
            wire signed [44:0] p13_03 = a_c10 * b_c33;
            wire signed [44:0] p13_10 = a_c11 * b_c30;
            wire signed [44:0] p13_11 = a_c11 * b_c31;
            wire signed [44:0] p13_12 = a_c11 * b_c32;
            wire signed [44:0] p13_13 = a_c11 * b_c33;
            wire signed [44:0] p13_20 = a_c12 * b_c30;
            wire signed [44:0] p13_21 = a_c12 * b_c31;
            wire signed [44:0] p13_22 = a_c12 * b_c32;
            wire signed [44:0] p13_23 = a_c12 * b_c33;
            wire signed [44:0] p13_30 = a_c13 * b_c30;
            wire signed [44:0] p13_31 = a_c13 * b_c31;
            wire signed [44:0] p13_32 = a_c13 * b_c32;
            wire signed [44:0] p13_33 = a_c13 * b_c33;
            wire signed [44:0] p20_00 = a_c20 * b_c00;
            wire signed [44:0] p20_01 = a_c20 * b_c01;
            wire signed [44:0] p20_02 = a_c20 * b_c02;
            wire signed [44:0] p20_03 = a_c20 * b_c03;
            wire signed [44:0] p20_10 = a_c21 * b_c00;
            wire signed [44:0] p20_11 = a_c21 * b_c01;
            wire signed [44:0] p20_12 = a_c21 * b_c02;
            wire signed [44:0] p20_13 = a_c21 * b_c03;
            wire signed [44:0] p20_20 = a_c22 * b_c00;
            wire signed [44:0] p20_21 = a_c22 * b_c01;
            wire signed [44:0] p20_22 = a_c22 * b_c02;
            wire signed [44:0] p20_23 = a_c22 * b_c03;
            wire signed [44:0] p20_30 = a_c23 * b_c00;
            wire signed [44:0] p20_31 = a_c23 * b_c01;
            wire signed [44:0] p20_32 = a_c23 * b_c02;
            wire signed [44:0] p20_33 = a_c23 * b_c03;
            wire signed [44:0] p21_00 = a_c20 * b_c10;
            wire signed [44:0] p21_01 = a_c20 * b_c11;
            wire signed [44:0] p21_02 = a_c20 * b_c12;
            wire signed [44:0] p21_03 = a_c20 * b_c13;
            wire signed [44:0] p21_10 = a_c21 * b_c10;
            wire signed [44:0] p21_11 = a_c21 * b_c11;
            wire signed [44:0] p21_12 = a_c21 * b_c12;
            wire signed [44:0] p21_13 = a_c21 * b_c13;
            wire signed [44:0] p21_20 = a_c22 * b_c10;
            wire signed [44:0] p21_21 = a_c22 * b_c11;
            wire signed [44:0] p21_22 = a_c22 * b_c12;
            wire signed [44:0] p21_23 = a_c22 * b_c13;
            wire signed [44:0] p21_30 = a_c23 * b_c10;
            wire signed [44:0] p21_31 = a_c23 * b_c11;
            wire signed [44:0] p21_32 = a_c23 * b_c12;
            wire signed [44:0] p21_33 = a_c23 * b_c13;
            wire signed [44:0] p22_00 = a_c20 * b_c20;
            wire signed [44:0] p22_01 = a_c20 * b_c21;
            wire signed [44:0] p22_02 = a_c20 * b_c22;
            wire signed [44:0] p22_03 = a_c20 * b_c23;
            wire signed [44:0] p22_10 = a_c21 * b_c20;
            wire signed [44:0] p22_11 = a_c21 * b_c21;
            wire signed [44:0] p22_12 = a_c21 * b_c22;
            wire signed [44:0] p22_13 = a_c21 * b_c23;
            wire signed [44:0] p22_20 = a_c22 * b_c20;
            wire signed [44:0] p22_21 = a_c22 * b_c21;
            wire signed [44:0] p22_22 = a_c22 * b_c22;
            wire signed [44:0] p22_23 = a_c22 * b_c23;
            wire signed [44:0] p22_30 = a_c23 * b_c20;
            wire signed [44:0] p22_31 = a_c23 * b_c21;
            wire signed [44:0] p22_32 = a_c23 * b_c22;
            wire signed [44:0] p22_33 = a_c23 * b_c23;
            wire signed [44:0] p23_00 = a_c20 * b_c30;
            wire signed [44:0] p23_01 = a_c20 * b_c31;
            wire signed [44:0] p23_02 = a_c20 * b_c32;
            wire signed [44:0] p23_03 = a_c20 * b_c33;
            wire signed [44:0] p23_10 = a_c21 * b_c30;
            wire signed [44:0] p23_11 = a_c21 * b_c31;
            wire signed [44:0] p23_12 = a_c21 * b_c32;
            wire signed [44:0] p23_13 = a_c21 * b_c33;
            wire signed [44:0] p23_20 = a_c22 * b_c30;
            wire signed [44:0] p23_21 = a_c22 * b_c31;
            wire signed [44:0] p23_22 = a_c22 * b_c32;
            wire signed [44:0] p23_23 = a_c22 * b_c33;
            wire signed [44:0] p23_30 = a_c23 * b_c30;
            wire signed [44:0] p23_31 = a_c23 * b_c31;
            wire signed [44:0] p23_32 = a_c23 * b_c32;
            wire signed [44:0] p23_33 = a_c23 * b_c33;
            wire signed [44:0] p30_00 = a_c30 * b_c00;
            wire signed [44:0] p30_01 = a_c30 * b_c01;
            wire signed [44:0] p30_02 = a_c30 * b_c02;
            wire signed [44:0] p30_03 = a_c30 * b_c03;
            wire signed [44:0] p30_10 = a_c31 * b_c00;
            wire signed [44:0] p30_11 = a_c31 * b_c01;
            wire signed [44:0] p30_12 = a_c31 * b_c02;
            wire signed [44:0] p30_13 = a_c31 * b_c03;
            wire signed [44:0] p30_20 = a_c32 * b_c00;
            wire signed [44:0] p30_21 = a_c32 * b_c01;
            wire signed [44:0] p30_22 = a_c32 * b_c02;
            wire signed [44:0] p30_23 = a_c32 * b_c03;
            wire signed [44:0] p30_30 = a_c33 * b_c00;
            wire signed [44:0] p30_31 = a_c33 * b_c01;
            wire signed [44:0] p30_32 = a_c33 * b_c02;
            wire signed [44:0] p30_33 = a_c33 * b_c03;
            wire signed [44:0] p31_00 = a_c30 * b_c10;
            wire signed [44:0] p31_01 = a_c30 * b_c11;
            wire signed [44:0] p31_02 = a_c30 * b_c12;
            wire signed [44:0] p31_03 = a_c30 * b_c13;
            wire signed [44:0] p31_10 = a_c31 * b_c10;
            wire signed [44:0] p31_11 = a_c31 * b_c11;
            wire signed [44:0] p31_12 = a_c31 * b_c12;
            wire signed [44:0] p31_13 = a_c31 * b_c13;
            wire signed [44:0] p31_20 = a_c32 * b_c10;
            wire signed [44:0] p31_21 = a_c32 * b_c11;
            wire signed [44:0] p31_22 = a_c32 * b_c12;
            wire signed [44:0] p31_23 = a_c32 * b_c13;
            wire signed [44:0] p31_30 = a_c33 * b_c10;
            wire signed [44:0] p31_31 = a_c33 * b_c11;
            wire signed [44:0] p31_32 = a_c33 * b_c12;
            wire signed [44:0] p31_33 = a_c33 * b_c13;
            wire signed [44:0] p32_00 = a_c30 * b_c20;
            wire signed [44:0] p32_01 = a_c30 * b_c21;
            wire signed [44:0] p32_02 = a_c30 * b_c22;
            wire signed [44:0] p32_03 = a_c30 * b_c23;
            wire signed [44:0] p32_10 = a_c31 * b_c20;
            wire signed [44:0] p32_11 = a_c31 * b_c21;
            wire signed [44:0] p32_12 = a_c31 * b_c22;
            wire signed [44:0] p32_13 = a_c31 * b_c23;
            wire signed [44:0] p32_20 = a_c32 * b_c20;
            wire signed [44:0] p32_21 = a_c32 * b_c21;
            wire signed [44:0] p32_22 = a_c32 * b_c22;
            wire signed [44:0] p32_23 = a_c32 * b_c23;
            wire signed [44:0] p32_30 = a_c33 * b_c20;
            wire signed [44:0] p32_31 = a_c33 * b_c21;
            wire signed [44:0] p32_32 = a_c33 * b_c22;
            wire signed [44:0] p32_33 = a_c33 * b_c23;
            wire signed [44:0] p33_00 = a_c30 * b_c30;
            wire signed [44:0] p33_01 = a_c30 * b_c31;
            wire signed [44:0] p33_02 = a_c30 * b_c32;
            wire signed [44:0] p33_03 = a_c30 * b_c33;
            wire signed [44:0] p33_10 = a_c31 * b_c30;
            wire signed [44:0] p33_11 = a_c31 * b_c31;
            wire signed [44:0] p33_12 = a_c31 * b_c32;
            wire signed [44:0] p33_13 = a_c31 * b_c33;
            wire signed [44:0] p33_20 = a_c32 * b_c30;
            wire signed [44:0] p33_21 = a_c32 * b_c31;
            wire signed [44:0] p33_22 = a_c32 * b_c32;
            wire signed [44:0] p33_23 = a_c32 * b_c33;
            wire signed [44:0] p33_30 = a_c33 * b_c30;
            wire signed [44:0] p33_31 = a_c33 * b_c31;
            wire signed [44:0] p33_32 = a_c33 * b_c32;
            wire signed [44:0] p33_33 = a_c33 * b_c33;

            // ---- per-pair column sums: column c collects chunk products with ----
            // ---- k+l == c (same 17-bit alignment; no cross-column folding) ------
            wire [35:0] s00_0 = {2'd0, p00_00[33:0]};
            wire [35:0] s00_1 = {2'd0, p00_01[33:0]} + {2'd0, p00_10[33:0]};
            wire [35:0] s00_2 = {2'd0, p00_02[33:0]} + {2'd0, p00_11[33:0]} + {2'd0, p00_20[33:0]};
            wire [35:0] s00_3 = {2'd0, p00_03[33:0]} + {2'd0, p00_12[33:0]} + {2'd0, p00_21[33:0]} + {2'd0, p00_30[33:0]};
            wire [35:0] s00_4 = {2'd0, p00_13[33:0]} + {2'd0, p00_22[33:0]} + {2'd0, p00_31[33:0]};
            wire [35:0] s00_5 = {2'd0, p00_23[33:0]} + {2'd0, p00_32[33:0]};
            wire [35:0] s00_6 = {2'd0, p00_33[33:0]};

            wire [35:0] s01_0 = {2'd0, p01_00[33:0]};
            wire [35:0] s01_1 = {2'd0, p01_01[33:0]} + {2'd0, p01_10[33:0]};
            wire [35:0] s01_2 = {2'd0, p01_02[33:0]} + {2'd0, p01_11[33:0]} + {2'd0, p01_20[33:0]};
            wire [35:0] s01_3 = {2'd0, p01_03[33:0]} + {2'd0, p01_12[33:0]} + {2'd0, p01_21[33:0]} + {2'd0, p01_30[33:0]};
            wire [35:0] s01_4 = {2'd0, p01_13[33:0]} + {2'd0, p01_22[33:0]} + {2'd0, p01_31[33:0]};
            wire [35:0] s01_5 = {2'd0, p01_23[33:0]} + {2'd0, p01_32[33:0]};
            wire [35:0] s01_6 = {2'd0, p01_33[33:0]};

            wire [35:0] s02_0 = {2'd0, p02_00[33:0]};
            wire [35:0] s02_1 = {2'd0, p02_01[33:0]} + {2'd0, p02_10[33:0]};
            wire [35:0] s02_2 = {2'd0, p02_02[33:0]} + {2'd0, p02_11[33:0]} + {2'd0, p02_20[33:0]};
            wire [35:0] s02_3 = {2'd0, p02_03[33:0]} + {2'd0, p02_12[33:0]} + {2'd0, p02_21[33:0]} + {2'd0, p02_30[33:0]};
            wire [35:0] s02_4 = {2'd0, p02_13[33:0]} + {2'd0, p02_22[33:0]} + {2'd0, p02_31[33:0]};
            wire [35:0] s02_5 = {2'd0, p02_23[33:0]} + {2'd0, p02_32[33:0]};
            wire [35:0] s02_6 = {2'd0, p02_33[33:0]};

            wire [35:0] s03_0 = {2'd0, p03_00[33:0]};
            wire [35:0] s03_1 = {2'd0, p03_01[33:0]} + {2'd0, p03_10[33:0]};
            wire [35:0] s03_2 = {2'd0, p03_02[33:0]} + {2'd0, p03_11[33:0]} + {2'd0, p03_20[33:0]};
            wire [35:0] s03_3 = {2'd0, p03_03[33:0]} + {2'd0, p03_12[33:0]} + {2'd0, p03_21[33:0]} + {2'd0, p03_30[33:0]};
            wire [35:0] s03_4 = {2'd0, p03_13[33:0]} + {2'd0, p03_22[33:0]} + {2'd0, p03_31[33:0]};
            wire [35:0] s03_5 = {2'd0, p03_23[33:0]} + {2'd0, p03_32[33:0]};
            wire [35:0] s03_6 = {2'd0, p03_33[33:0]};


            wire [35:0] s10_0 = {2'd0, p10_00[33:0]};
            wire [35:0] s10_1 = {2'd0, p10_01[33:0]} + {2'd0, p10_10[33:0]};
            wire [35:0] s10_2 = {2'd0, p10_02[33:0]} + {2'd0, p10_11[33:0]} + {2'd0, p10_20[33:0]};
            wire [35:0] s10_3 = {2'd0, p10_03[33:0]} + {2'd0, p10_12[33:0]} + {2'd0, p10_21[33:0]} + {2'd0, p10_30[33:0]};
            wire [35:0] s10_4 = {2'd0, p10_13[33:0]} + {2'd0, p10_22[33:0]} + {2'd0, p10_31[33:0]};
            wire [35:0] s10_5 = {2'd0, p10_23[33:0]} + {2'd0, p10_32[33:0]};
            wire [35:0] s10_6 = {2'd0, p10_33[33:0]};

            wire [35:0] s11_0 = {2'd0, p11_00[33:0]};
            wire [35:0] s11_1 = {2'd0, p11_01[33:0]} + {2'd0, p11_10[33:0]};
            wire [35:0] s11_2 = {2'd0, p11_02[33:0]} + {2'd0, p11_11[33:0]} + {2'd0, p11_20[33:0]};
            wire [35:0] s11_3 = {2'd0, p11_03[33:0]} + {2'd0, p11_12[33:0]} + {2'd0, p11_21[33:0]} + {2'd0, p11_30[33:0]};
            wire [35:0] s11_4 = {2'd0, p11_13[33:0]} + {2'd0, p11_22[33:0]} + {2'd0, p11_31[33:0]};
            wire [35:0] s11_5 = {2'd0, p11_23[33:0]} + {2'd0, p11_32[33:0]};
            wire [35:0] s11_6 = {2'd0, p11_33[33:0]};

            wire [35:0] s12_0 = {2'd0, p12_00[33:0]};
            wire [35:0] s12_1 = {2'd0, p12_01[33:0]} + {2'd0, p12_10[33:0]};
            wire [35:0] s12_2 = {2'd0, p12_02[33:0]} + {2'd0, p12_11[33:0]} + {2'd0, p12_20[33:0]};
            wire [35:0] s12_3 = {2'd0, p12_03[33:0]} + {2'd0, p12_12[33:0]} + {2'd0, p12_21[33:0]} + {2'd0, p12_30[33:0]};
            wire [35:0] s12_4 = {2'd0, p12_13[33:0]} + {2'd0, p12_22[33:0]} + {2'd0, p12_31[33:0]};
            wire [35:0] s12_5 = {2'd0, p12_23[33:0]} + {2'd0, p12_32[33:0]};
            wire [35:0] s12_6 = {2'd0, p12_33[33:0]};

            wire [35:0] s13_0 = {2'd0, p13_00[33:0]};
            wire [35:0] s13_1 = {2'd0, p13_01[33:0]} + {2'd0, p13_10[33:0]};
            wire [35:0] s13_2 = {2'd0, p13_02[33:0]} + {2'd0, p13_11[33:0]} + {2'd0, p13_20[33:0]};
            wire [35:0] s13_3 = {2'd0, p13_03[33:0]} + {2'd0, p13_12[33:0]} + {2'd0, p13_21[33:0]} + {2'd0, p13_30[33:0]};
            wire [35:0] s13_4 = {2'd0, p13_13[33:0]} + {2'd0, p13_22[33:0]} + {2'd0, p13_31[33:0]};
            wire [35:0] s13_5 = {2'd0, p13_23[33:0]} + {2'd0, p13_32[33:0]};
            wire [35:0] s13_6 = {2'd0, p13_33[33:0]};


            wire [35:0] s20_0 = {2'd0, p20_00[33:0]};
            wire [35:0] s20_1 = {2'd0, p20_01[33:0]} + {2'd0, p20_10[33:0]};
            wire [35:0] s20_2 = {2'd0, p20_02[33:0]} + {2'd0, p20_11[33:0]} + {2'd0, p20_20[33:0]};
            wire [35:0] s20_3 = {2'd0, p20_03[33:0]} + {2'd0, p20_12[33:0]} + {2'd0, p20_21[33:0]} + {2'd0, p20_30[33:0]};
            wire [35:0] s20_4 = {2'd0, p20_13[33:0]} + {2'd0, p20_22[33:0]} + {2'd0, p20_31[33:0]};
            wire [35:0] s20_5 = {2'd0, p20_23[33:0]} + {2'd0, p20_32[33:0]};
            wire [35:0] s20_6 = {2'd0, p20_33[33:0]};

            wire [35:0] s21_0 = {2'd0, p21_00[33:0]};
            wire [35:0] s21_1 = {2'd0, p21_01[33:0]} + {2'd0, p21_10[33:0]};
            wire [35:0] s21_2 = {2'd0, p21_02[33:0]} + {2'd0, p21_11[33:0]} + {2'd0, p21_20[33:0]};
            wire [35:0] s21_3 = {2'd0, p21_03[33:0]} + {2'd0, p21_12[33:0]} + {2'd0, p21_21[33:0]} + {2'd0, p21_30[33:0]};
            wire [35:0] s21_4 = {2'd0, p21_13[33:0]} + {2'd0, p21_22[33:0]} + {2'd0, p21_31[33:0]};
            wire [35:0] s21_5 = {2'd0, p21_23[33:0]} + {2'd0, p21_32[33:0]};
            wire [35:0] s21_6 = {2'd0, p21_33[33:0]};

            wire [35:0] s22_0 = {2'd0, p22_00[33:0]};
            wire [35:0] s22_1 = {2'd0, p22_01[33:0]} + {2'd0, p22_10[33:0]};
            wire [35:0] s22_2 = {2'd0, p22_02[33:0]} + {2'd0, p22_11[33:0]} + {2'd0, p22_20[33:0]};
            wire [35:0] s22_3 = {2'd0, p22_03[33:0]} + {2'd0, p22_12[33:0]} + {2'd0, p22_21[33:0]} + {2'd0, p22_30[33:0]};
            wire [35:0] s22_4 = {2'd0, p22_13[33:0]} + {2'd0, p22_22[33:0]} + {2'd0, p22_31[33:0]};
            wire [35:0] s22_5 = {2'd0, p22_23[33:0]} + {2'd0, p22_32[33:0]};
            wire [35:0] s22_6 = {2'd0, p22_33[33:0]};

            wire [35:0] s23_0 = {2'd0, p23_00[33:0]};
            wire [35:0] s23_1 = {2'd0, p23_01[33:0]} + {2'd0, p23_10[33:0]};
            wire [35:0] s23_2 = {2'd0, p23_02[33:0]} + {2'd0, p23_11[33:0]} + {2'd0, p23_20[33:0]};
            wire [35:0] s23_3 = {2'd0, p23_03[33:0]} + {2'd0, p23_12[33:0]} + {2'd0, p23_21[33:0]} + {2'd0, p23_30[33:0]};
            wire [35:0] s23_4 = {2'd0, p23_13[33:0]} + {2'd0, p23_22[33:0]} + {2'd0, p23_31[33:0]};
            wire [35:0] s23_5 = {2'd0, p23_23[33:0]} + {2'd0, p23_32[33:0]};
            wire [35:0] s23_6 = {2'd0, p23_33[33:0]};


            wire [35:0] s30_0 = {2'd0, p30_00[33:0]};
            wire [35:0] s30_1 = {2'd0, p30_01[33:0]} + {2'd0, p30_10[33:0]};
            wire [35:0] s30_2 = {2'd0, p30_02[33:0]} + {2'd0, p30_11[33:0]} + {2'd0, p30_20[33:0]};
            wire [35:0] s30_3 = {2'd0, p30_03[33:0]} + {2'd0, p30_12[33:0]} + {2'd0, p30_21[33:0]} + {2'd0, p30_30[33:0]};
            wire [35:0] s30_4 = {2'd0, p30_13[33:0]} + {2'd0, p30_22[33:0]} + {2'd0, p30_31[33:0]};
            wire [35:0] s30_5 = {2'd0, p30_23[33:0]} + {2'd0, p30_32[33:0]};
            wire [35:0] s30_6 = {2'd0, p30_33[33:0]};

            wire [35:0] s31_0 = {2'd0, p31_00[33:0]};
            wire [35:0] s31_1 = {2'd0, p31_01[33:0]} + {2'd0, p31_10[33:0]};
            wire [35:0] s31_2 = {2'd0, p31_02[33:0]} + {2'd0, p31_11[33:0]} + {2'd0, p31_20[33:0]};
            wire [35:0] s31_3 = {2'd0, p31_03[33:0]} + {2'd0, p31_12[33:0]} + {2'd0, p31_21[33:0]} + {2'd0, p31_30[33:0]};
            wire [35:0] s31_4 = {2'd0, p31_13[33:0]} + {2'd0, p31_22[33:0]} + {2'd0, p31_31[33:0]};
            wire [35:0] s31_5 = {2'd0, p31_23[33:0]} + {2'd0, p31_32[33:0]};
            wire [35:0] s31_6 = {2'd0, p31_33[33:0]};

            wire [35:0] s32_0 = {2'd0, p32_00[33:0]};
            wire [35:0] s32_1 = {2'd0, p32_01[33:0]} + {2'd0, p32_10[33:0]};
            wire [35:0] s32_2 = {2'd0, p32_02[33:0]} + {2'd0, p32_11[33:0]} + {2'd0, p32_20[33:0]};
            wire [35:0] s32_3 = {2'd0, p32_03[33:0]} + {2'd0, p32_12[33:0]} + {2'd0, p32_21[33:0]} + {2'd0, p32_30[33:0]};
            wire [35:0] s32_4 = {2'd0, p32_13[33:0]} + {2'd0, p32_22[33:0]} + {2'd0, p32_31[33:0]};
            wire [35:0] s32_5 = {2'd0, p32_23[33:0]} + {2'd0, p32_32[33:0]};
            wire [35:0] s32_6 = {2'd0, p32_33[33:0]};

            wire [35:0] s33_0 = {2'd0, p33_00[33:0]};
            wire [35:0] s33_1 = {2'd0, p33_01[33:0]} + {2'd0, p33_10[33:0]};
            wire [35:0] s33_2 = {2'd0, p33_02[33:0]} + {2'd0, p33_11[33:0]} + {2'd0, p33_20[33:0]};
            wire [35:0] s33_3 = {2'd0, p33_03[33:0]} + {2'd0, p33_12[33:0]} + {2'd0, p33_21[33:0]} + {2'd0, p33_30[33:0]};
            wire [35:0] s33_4 = {2'd0, p33_13[33:0]} + {2'd0, p33_22[33:0]} + {2'd0, p33_31[33:0]};
            wire [35:0] s33_5 = {2'd0, p33_23[33:0]} + {2'd0, p33_32[33:0]};
            wire [35:0] s33_6 = {2'd0, p33_33[33:0]};


            // ---- 138-bit assembly: product = sum_c s_c << 17c (<= 2^128) ---------
            wire [137:0] w00 =
                {102'd0, s00_0} +
                {85'd0, s00_1, 17'd0} +
                {68'd0, s00_2, 34'd0} +
                {51'd0, s00_3, 51'd0} +
                {34'd0, s00_4, 68'd0} +
                {17'd0, s00_5, 85'd0} +
                {s00_6, 102'd0};

            wire [137:0] w01 =
                {102'd0, s01_0} +
                {85'd0, s01_1, 17'd0} +
                {68'd0, s01_2, 34'd0} +
                {51'd0, s01_3, 51'd0} +
                {34'd0, s01_4, 68'd0} +
                {17'd0, s01_5, 85'd0} +
                {s01_6, 102'd0};

            wire [137:0] w02 =
                {102'd0, s02_0} +
                {85'd0, s02_1, 17'd0} +
                {68'd0, s02_2, 34'd0} +
                {51'd0, s02_3, 51'd0} +
                {34'd0, s02_4, 68'd0} +
                {17'd0, s02_5, 85'd0} +
                {s02_6, 102'd0};

            wire [137:0] w03 =
                {102'd0, s03_0} +
                {85'd0, s03_1, 17'd0} +
                {68'd0, s03_2, 34'd0} +
                {51'd0, s03_3, 51'd0} +
                {34'd0, s03_4, 68'd0} +
                {17'd0, s03_5, 85'd0} +
                {s03_6, 102'd0};

            wire [137:0] w10 =
                {102'd0, s10_0} +
                {85'd0, s10_1, 17'd0} +
                {68'd0, s10_2, 34'd0} +
                {51'd0, s10_3, 51'd0} +
                {34'd0, s10_4, 68'd0} +
                {17'd0, s10_5, 85'd0} +
                {s10_6, 102'd0};

            wire [137:0] w11 =
                {102'd0, s11_0} +
                {85'd0, s11_1, 17'd0} +
                {68'd0, s11_2, 34'd0} +
                {51'd0, s11_3, 51'd0} +
                {34'd0, s11_4, 68'd0} +
                {17'd0, s11_5, 85'd0} +
                {s11_6, 102'd0};

            wire [137:0] w12 =
                {102'd0, s12_0} +
                {85'd0, s12_1, 17'd0} +
                {68'd0, s12_2, 34'd0} +
                {51'd0, s12_3, 51'd0} +
                {34'd0, s12_4, 68'd0} +
                {17'd0, s12_5, 85'd0} +
                {s12_6, 102'd0};

            wire [137:0] w13 =
                {102'd0, s13_0} +
                {85'd0, s13_1, 17'd0} +
                {68'd0, s13_2, 34'd0} +
                {51'd0, s13_3, 51'd0} +
                {34'd0, s13_4, 68'd0} +
                {17'd0, s13_5, 85'd0} +
                {s13_6, 102'd0};

            wire [137:0] w20 =
                {102'd0, s20_0} +
                {85'd0, s20_1, 17'd0} +
                {68'd0, s20_2, 34'd0} +
                {51'd0, s20_3, 51'd0} +
                {34'd0, s20_4, 68'd0} +
                {17'd0, s20_5, 85'd0} +
                {s20_6, 102'd0};

            wire [137:0] w21 =
                {102'd0, s21_0} +
                {85'd0, s21_1, 17'd0} +
                {68'd0, s21_2, 34'd0} +
                {51'd0, s21_3, 51'd0} +
                {34'd0, s21_4, 68'd0} +
                {17'd0, s21_5, 85'd0} +
                {s21_6, 102'd0};

            wire [137:0] w22 =
                {102'd0, s22_0} +
                {85'd0, s22_1, 17'd0} +
                {68'd0, s22_2, 34'd0} +
                {51'd0, s22_3, 51'd0} +
                {34'd0, s22_4, 68'd0} +
                {17'd0, s22_5, 85'd0} +
                {s22_6, 102'd0};

            wire [137:0] w23 =
                {102'd0, s23_0} +
                {85'd0, s23_1, 17'd0} +
                {68'd0, s23_2, 34'd0} +
                {51'd0, s23_3, 51'd0} +
                {34'd0, s23_4, 68'd0} +
                {17'd0, s23_5, 85'd0} +
                {s23_6, 102'd0};

            wire [137:0] w30 =
                {102'd0, s30_0} +
                {85'd0, s30_1, 17'd0} +
                {68'd0, s30_2, 34'd0} +
                {51'd0, s30_3, 51'd0} +
                {34'd0, s30_4, 68'd0} +
                {17'd0, s30_5, 85'd0} +
                {s30_6, 102'd0};

            wire [137:0] w31 =
                {102'd0, s31_0} +
                {85'd0, s31_1, 17'd0} +
                {68'd0, s31_2, 34'd0} +
                {51'd0, s31_3, 51'd0} +
                {34'd0, s31_4, 68'd0} +
                {17'd0, s31_5, 85'd0} +
                {s31_6, 102'd0};

            wire [137:0] w32 =
                {102'd0, s32_0} +
                {85'd0, s32_1, 17'd0} +
                {68'd0, s32_2, 34'd0} +
                {51'd0, s32_3, 51'd0} +
                {34'd0, s32_4, 68'd0} +
                {17'd0, s32_5, 85'd0} +
                {s32_6, 102'd0};

            wire [137:0] w33 =
                {102'd0, s33_0} +
                {85'd0, s33_1, 17'd0} +
                {68'd0, s33_2, 34'd0} +
                {51'd0, s33_3, 51'd0} +
                {34'd0, s33_4, 68'd0} +
                {17'd0, s33_5, 85'd0} +
                {s33_6, 102'd0};

            // ---- stage 1 register bank -------------------------------------------
            always @(posedge clk) begin
                pp00 <= w00[127:0]; pp01 <= w01[127:0];
                pp02 <= w02[127:0]; pp03 <= w03[127:0];
                pp10 <= w10[127:0]; pp11 <= w11[127:0];
                pp12 <= w12[127:0]; pp13 <= w13[127:0];
                pp20 <= w20[127:0]; pp21 <= w21[127:0];
                pp22 <= w22[127:0]; pp23 <= w23[127:0];
                pp30 <= w30[127:0]; pp31 <= w31[127:0];
                pp32 <= w32[127:0]; pp33 <= w33[127:0];
            end

            // ---------------- stage 2: per-column 3:2 CSA trees ------------
            // column c slots (67-bit, zero-padded): lows with i+j==c, highs
            // with i+j+1==c. Zero slots prune away in synthesis.
            wire [RW-1:0] zero67 = {RW{1'b0}};

            // column 0: pp00.lo
            wire [RW-1:0] c0_s0 = {3'd0, pp00[63:0]};
            // column 1: pp01.lo, pp10.lo, pp00.hi
            wire [RW-1:0] c1_s0 = {3'd0, pp01[63:0]};
            wire [RW-1:0] c1_s1 = {3'd0, pp10[63:0]};
            wire [RW-1:0] c1_s4 = {3'd0, pp00[127:64]};
            // column 2: pp02.lo, pp11.lo, pp20.lo, pp01.hi, pp10.hi
            wire [RW-1:0] c2_s0 = {3'd0, pp02[63:0]};
            wire [RW-1:0] c2_s1 = {3'd0, pp11[63:0]};
            wire [RW-1:0] c2_s2 = {3'd0, pp20[63:0]};
            wire [RW-1:0] c2_s4 = {3'd0, pp01[127:64]};
            wire [RW-1:0] c2_s5 = {3'd0, pp10[127:64]};
            // column 3: pp03.lo, pp12.lo, pp21.lo, pp30.lo, pp02.hi, pp11.hi, pp20.hi
            wire [RW-1:0] c3_s0 = {3'd0, pp03[63:0]};
            wire [RW-1:0] c3_s1 = {3'd0, pp12[63:0]};
            wire [RW-1:0] c3_s2 = {3'd0, pp21[63:0]};
            wire [RW-1:0] c3_s3 = {3'd0, pp30[63:0]};
            wire [RW-1:0] c3_s4 = {3'd0, pp02[127:64]};
            wire [RW-1:0] c3_s5 = {3'd0, pp11[127:64]};
            wire [RW-1:0] c3_s6 = {3'd0, pp20[127:64]};
            // column 4: pp13.lo, pp22.lo, pp31.lo, pp03.hi, pp12.hi, pp21.hi, pp30.hi
            wire [RW-1:0] c4_s0 = {3'd0, pp13[63:0]};
            wire [RW-1:0] c4_s1 = {3'd0, pp22[63:0]};
            wire [RW-1:0] c4_s2 = {3'd0, pp31[63:0]};
            wire [RW-1:0] c4_s4 = {3'd0, pp03[127:64]};
            wire [RW-1:0] c4_s5 = {3'd0, pp12[127:64]};
            wire [RW-1:0] c4_s6 = {3'd0, pp21[127:64]};
            wire [RW-1:0] c4_s7 = {3'd0, pp30[127:64]};
            // column 5: pp23.lo, pp32.lo, pp13.hi, pp22.hi, pp31.hi
            wire [RW-1:0] c5_s0 = {3'd0, pp23[63:0]};
            wire [RW-1:0] c5_s1 = {3'd0, pp32[63:0]};
            wire [RW-1:0] c5_s4 = {3'd0, pp13[127:64]};
            wire [RW-1:0] c5_s5 = {3'd0, pp22[127:64]};
            wire [RW-1:0] c5_s6 = {3'd0, pp31[127:64]};
            // column 6: pp33.lo, pp23.hi, pp32.hi
            wire [RW-1:0] c6_s0 = {3'd0, pp33[63:0]};
            wire [RW-1:0] c6_s4 = {3'd0, pp23[127:64]};
            wire [RW-1:0] c6_s5 = {3'd0, pp32[127:64]};
            // column 7: pp33.hi
            wire [RW-1:0] c7_s4 = {3'd0, pp33[127:64]};

            // tree topology per column: 8 -> 6 -> 4 -> 3 rows (5 CSAs)
            wire [2*RW-1:0] c0_l1a = csa67(c0_s0,   zero67, zero67);
            wire [2*RW-1:0] c0_l1b = csa67(zero67,  zero67, zero67);
            wire [2*RW-1:0] c0_l2a = csa67(c0_l1a[RW-1:0], c0_l1a[2*RW-1:RW], c0_l1b[RW-1:0]);
            wire [2*RW-1:0] c0_l2b = csa67(c0_l1b[2*RW-1:RW], zero67, zero67);
            wire [2*RW-1:0] c0_l3  = csa67(c0_l2a[RW-1:0], c0_l2a[2*RW-1:RW], c0_l2b[RW-1:0]);

            wire [2*RW-1:0] c1_l1a = csa67(c1_s0, c1_s1, c1_s4);
            wire [2*RW-1:0] c1_l1b = csa67(zero67, zero67, zero67);
            wire [2*RW-1:0] c1_l2a = csa67(c1_l1a[RW-1:0], c1_l1a[2*RW-1:RW], c1_l1b[RW-1:0]);
            wire [2*RW-1:0] c1_l2b = csa67(c1_l1b[2*RW-1:RW], zero67, zero67);
            wire [2*RW-1:0] c1_l3  = csa67(c1_l2a[RW-1:0], c1_l2a[2*RW-1:RW], c1_l2b[RW-1:0]);

            wire [2*RW-1:0] c2_l1a = csa67(c2_s0, c2_s1, c2_s2);
            wire [2*RW-1:0] c2_l1b = csa67(c2_s4, c2_s5, zero67);
            wire [2*RW-1:0] c2_l2a = csa67(c2_l1a[RW-1:0], c2_l1a[2*RW-1:RW], c2_l1b[RW-1:0]);
            wire [2*RW-1:0] c2_l2b = csa67(c2_l1b[2*RW-1:RW], zero67, zero67);
            wire [2*RW-1:0] c2_l3  = csa67(c2_l2a[RW-1:0], c2_l2a[2*RW-1:RW], c2_l2b[RW-1:0]);

            wire [2*RW-1:0] c3_l1a = csa67(c3_s0, c3_s1, c3_s2);
            wire [2*RW-1:0] c3_l1b = csa67(c3_s3, c3_s4, c3_s5);
            wire [2*RW-1:0] c3_l2a = csa67(c3_l1a[RW-1:0], c3_l1a[2*RW-1:RW], c3_l1b[RW-1:0]);
            wire [2*RW-1:0] c3_l2b = csa67(c3_l1b[2*RW-1:RW], c3_s6, zero67);
            wire [2*RW-1:0] c3_l3  = csa67(c3_l2a[RW-1:0], c3_l2a[2*RW-1:RW], c3_l2b[RW-1:0]);

            wire [2*RW-1:0] c4_l1a = csa67(c4_s0, c4_s1, c4_s2);
            wire [2*RW-1:0] c4_l1b = csa67(c4_s4, c4_s5, c4_s6);
            wire [2*RW-1:0] c4_l2a = csa67(c4_l1a[RW-1:0], c4_l1a[2*RW-1:RW], c4_l1b[RW-1:0]);
            wire [2*RW-1:0] c4_l2b = csa67(c4_l1b[2*RW-1:RW], c4_s7, zero67);
            wire [2*RW-1:0] c4_l3  = csa67(c4_l2a[RW-1:0], c4_l2a[2*RW-1:RW], c4_l2b[RW-1:0]);

            wire [2*RW-1:0] c5_l1a = csa67(c5_s0, c5_s1, zero67);
            wire [2*RW-1:0] c5_l1b = csa67(c5_s4, c5_s5, c5_s6);
            wire [2*RW-1:0] c5_l2a = csa67(c5_l1a[RW-1:0], c5_l1a[2*RW-1:RW], c5_l1b[RW-1:0]);
            wire [2*RW-1:0] c5_l2b = csa67(c5_l1b[2*RW-1:RW], zero67, zero67);
            wire [2*RW-1:0] c5_l3  = csa67(c5_l2a[RW-1:0], c5_l2a[2*RW-1:RW], c5_l2b[RW-1:0]);

            wire [2*RW-1:0] c6_l1a = csa67(c6_s0, zero67, zero67);
            wire [2*RW-1:0] c6_l1b = csa67(c6_s4, c6_s5, zero67);
            wire [2*RW-1:0] c6_l2a = csa67(c6_l1a[RW-1:0], c6_l1a[2*RW-1:RW], c6_l1b[RW-1:0]);
            wire [2*RW-1:0] c6_l2b = csa67(c6_l1b[2*RW-1:RW], zero67, zero67);
            wire [2*RW-1:0] c6_l3  = csa67(c6_l2a[RW-1:0], c6_l2a[2*RW-1:RW], c6_l2b[RW-1:0]);

            wire [2*RW-1:0] c7_l1a = csa67(zero67, zero67, zero67);
            wire [2*RW-1:0] c7_l1b = csa67(c7_s4, zero67, zero67);
            wire [2*RW-1:0] c7_l2a = csa67(c7_l1a[RW-1:0], c7_l1a[2*RW-1:RW], c7_l1b[RW-1:0]);
            wire [2*RW-1:0] c7_l2b = csa67(c7_l1b[2*RW-1:RW], zero67, zero67);
            wire [2*RW-1:0] c7_l3  = csa67(c7_l2a[RW-1:0], c7_l2a[2*RW-1:RW], c7_l2b[RW-1:0]);

            // stage 2 registers (carry-save rows, column-local; one writer)
            reg [RW-1:0] colA [0:7];
            reg [RW-1:0] colB [0:7];
            reg [RW-1:0] colC [0:7];
            always @(posedge clk) begin
                colA[0] <= c0_l3[RW-1:0]; colB[0] <= c0_l3[2*RW-1:RW]; colC[0] <= c0_l2b[2*RW-1:RW];
                colA[1] <= c1_l3[RW-1:0]; colB[1] <= c1_l3[2*RW-1:RW]; colC[1] <= c1_l2b[2*RW-1:RW];
                colA[2] <= c2_l3[RW-1:0]; colB[2] <= c2_l3[2*RW-1:RW]; colC[2] <= c2_l2b[2*RW-1:RW];
                colA[3] <= c3_l3[RW-1:0]; colB[3] <= c3_l3[2*RW-1:RW]; colC[3] <= c3_l2b[2*RW-1:RW];
                colA[4] <= c4_l3[RW-1:0]; colB[4] <= c4_l3[2*RW-1:RW]; colC[4] <= c4_l2b[2*RW-1:RW];
                colA[5] <= c5_l3[RW-1:0]; colB[5] <= c5_l3[2*RW-1:RW]; colC[5] <= c5_l2b[2*RW-1:RW];
                colA[6] <= c6_l3[RW-1:0]; colB[6] <= c6_l3[2*RW-1:RW]; colC[6] <= c6_l2b[2*RW-1:RW];
                colA[7] <= c7_l3[RW-1:0]; colB[7] <= c7_l3[2*RW-1:RW]; colC[7] <= c7_l2b[2*RW-1:RW];
            end

            // ---------------- stage 3: last CSA + 67-bit CPA ---------------
            wire [2*RW-1:0] t0 = csa67(colA[0], colB[0], colC[0]);
            wire [2*RW-1:0] t1 = csa67(colA[1], colB[1], colC[1]);
            wire [2*RW-1:0] t2 = csa67(colA[2], colB[2], colC[2]);
            wire [2*RW-1:0] t3 = csa67(colA[3], colB[3], colC[3]);
            wire [2*RW-1:0] t4 = csa67(colA[4], colB[4], colC[4]);
            wire [2*RW-1:0] t5 = csa67(colA[5], colB[5], colC[5]);
            wire [2*RW-1:0] t6 = csa67(colA[6], colB[6], colC[6]);
            wire [2*RW-1:0] t7 = csa67(colA[7], colB[7], colC[7]);

            reg [63:0] Lcol [0:7];   // column value low 64 bits
            reg [2:0]  Hcol [0:7];   // carry to next column (<= 6), registered
            always @(posedge clk) begin
                Lcol[0] <= t0[RW-1:0] + t0[2*RW-1:RW]; Hcol[0] <= (t0[RW-1:0] + t0[2*RW-1:RW]) >> 64;
                Lcol[1] <= t1[RW-1:0] + t1[2*RW-1:RW]; Hcol[1] <= (t1[RW-1:0] + t1[2*RW-1:RW]) >> 64;
                Lcol[2] <= t2[RW-1:0] + t2[2*RW-1:RW]; Hcol[2] <= (t2[RW-1:0] + t2[2*RW-1:RW]) >> 64;
                Lcol[3] <= t3[RW-1:0] + t3[2*RW-1:RW]; Hcol[3] <= (t3[RW-1:0] + t3[2*RW-1:RW]) >> 64;
                Lcol[4] <= t4[RW-1:0] + t4[2*RW-1:RW]; Hcol[4] <= (t4[RW-1:0] + t4[2*RW-1:RW]) >> 64;
                Lcol[5] <= t5[RW-1:0] + t5[2*RW-1:RW]; Hcol[5] <= (t5[RW-1:0] + t5[2*RW-1:RW]) >> 64;
                Lcol[6] <= t6[RW-1:0] + t6[2*RW-1:RW]; Hcol[6] <= (t6[RW-1:0] + t6[2*RW-1:RW]) >> 64;
                Lcol[7] <= t7[RW-1:0] + t7[2*RW-1:RW]; Hcol[7] <= (t7[RW-1:0] + t7[2*RW-1:RW]) >> 64;
            end

            // ---------------- stage 4: fold registered H_{c-1} -------------
            wire [64:0] g0 = {1'b0, Lcol[0]};
            wire [64:0] g1 = {1'b0, Lcol[1]} + {62'd0, Hcol[0]};
            wire [64:0] g2 = {1'b0, Lcol[2]} + {62'd0, Hcol[1]};
            wire [64:0] g3 = {1'b0, Lcol[3]} + {62'd0, Hcol[2]};
            wire [64:0] g4 = {1'b0, Lcol[4]} + {62'd0, Hcol[3]};
            wire [64:0] g5 = {1'b0, Lcol[5]} + {62'd0, Hcol[4]};
            wire [64:0] g6 = {1'b0, Lcol[6]} + {62'd0, Hcol[5]};
            wire [64:0] g7 = {1'b0, Lcol[7]} + {62'd0, Hcol[6]};

            reg [63:0] Fcol [0:7];
            reg        Ecol [0:7];
            always @(posedge clk) begin
                Fcol[0] <= g0[63:0]; Ecol[0] <= g0[64];
                Fcol[1] <= g1[63:0]; Ecol[1] <= g1[64];
                Fcol[2] <= g2[63:0]; Ecol[2] <= g2[64];
                Fcol[3] <= g3[63:0]; Ecol[3] <= g3[64];
                Fcol[4] <= g4[63:0]; Ecol[4] <= g4[64];
                Fcol[5] <= g5[63:0]; Ecol[5] <= g5[64];
                Fcol[6] <= g6[63:0]; Ecol[6] <= g6[64];
                Fcol[7] <= g7[63:0]; Ecol[7] <= g7[64];
            end

            // ---------------- stage 5: low 256-bit CPA ---------------------
            // The high-half CPA (stage 6) runs one cycle later and must see
            // the SAME beat's fold values, so stage 5 also takes a registered
            // snapshot of Fcol/Ecol (Fcol_d/Ecol_d) for stage 6.
            wire [255:0] lo_x  = {Fcol[3], Fcol[2], Fcol[1], Fcol[0]};
            wire [255:0] lo_y  = {63'd0, Ecol[2], 63'd0, Ecol[1], 63'd0, Ecol[0], 64'd0};
            wire [256:0] lo_sum = {1'b0, lo_x} + {1'b0, lo_y};

            reg [255:0] lo_r;
            reg         c_lo;
            reg [63:0]  Fcol_d [0:7];
            reg         Ecol_d [0:7];
            always @(posedge clk) begin
                lo_r <= lo_sum[255:0];
                c_lo <= lo_sum[256];
                Fcol_d[0] <= Fcol[0]; Fcol_d[1] <= Fcol[1];
                Fcol_d[2] <= Fcol[2]; Fcol_d[3] <= Fcol[3];
                Fcol_d[4] <= Fcol[4]; Fcol_d[5] <= Fcol[5];
                Fcol_d[6] <= Fcol[6]; Fcol_d[7] <= Fcol[7];
                Ecol_d[0] <= Ecol[0]; Ecol_d[1] <= Ecol[1];
                Ecol_d[2] <= Ecol[2]; Ecol_d[3] <= Ecol[3];
                Ecol_d[4] <= Ecol[4]; Ecol_d[5] <= Ecol[5];
                Ecol_d[6] <= Ecol[6]; Ecol_d[7] <= Ecol[7];
            end

            // ---------------- stage 6: high 256-bit CPA -> p ---------------
            wire [255:0] hi_x  = {Fcol_d[7], Fcol_d[6], Fcol_d[5], Fcol_d[4]};
            wire [255:0] hi_y  = {63'd0, Ecol_d[6], 63'd0, Ecol_d[5], 63'd0, Ecol_d[4], 63'd0, Ecol_d[3]};
            wire [256:0] hi_sum = {1'b0, hi_x} + {1'b0, hi_y} + {256'd0, c_lo};

            reg [511:0] p_r;
            always @(posedge clk)
                p_r <= {hi_sum[255:0], lo_r};

            assign p = p_r;

        end else begin : g_legacy
            // --------------------------------------------------------------
            // legacy behavioral datapath (LATENCY < CORE_STAGES only). Kept
            // so the LATENCY contract holds for legacy parameterizations; no
            // current consumer uses this range. Timing is NOT closed here.
            // --------------------------------------------------------------
            if (LATENCY <= 1) begin : g_lat1
                // single-stage: compute and register on the same cycle boundary
                reg [511:0] p_r;
                reg         v_r;

                always @(posedge clk) begin
                    if (!rst_n)
                        v_r <= 1'b0;
                    else begin
                        v_r <= s_valid;
                        p_r <= a * b;
                    end
                end

                assign m_valid = v_r;
                assign p       = p_r;
            end else begin : g_pipe
                localparam integer PD = LATENCY - 1;   // record stages before product reg

                reg [255:0] a_pipe [0:PD-1];
                reg [255:0] b_pipe [0:PD-1];
                reg         v_pipe [0:PD-1];
                reg [511:0] p_r;
                reg         v_r;
                integer     i;

                always @(posedge clk) begin
                    if (!rst_n) begin
                        for (i = 0; i < PD; i = i + 1)
                            v_pipe[i] <= 1'b0;
                        v_r <= 1'b0;
                    end else begin
                        v_pipe[0] <= s_valid;
                        a_pipe[0] <= a;
                        b_pipe[0] <= b;
                        for (i = 1; i < PD; i = i + 1) begin
                            v_pipe[i] <= v_pipe[i-1];
                            a_pipe[i] <= a_pipe[i-1];
                            b_pipe[i] <= b_pipe[i-1];
                        end
                        // final stage: behavioral multiply into the output register
                        v_r <= v_pipe[PD-1];
                        p_r <= a_pipe[PD-1] * b_pipe[PD-1];
                    end
                end

                assign m_valid = v_r;
                assign p       = p_r;
            end
        end
    endgenerate

endmodule
