// tb_mul256_direct.sv -- mul256_pipe v2 direct correctness check (private)
//
// Compares mul256_pipe against behavioral a*b on corner + random vectors for
// five LATENCY configurations (1/2 = legacy branch, 7 = core minimum,
// 8 = fr_mul_mont L1 case, 16 = default). Checks per DUT:
//   - every output beat equals the full 512-bit behavioral product
//   - measured latency (handshake edge -> first m_valid edge) == LATENCY
//   - II == 1 under back-to-back full-rate driving (min output interval == 1)
// Golden-vector end-to-end coverage of the fr_mul_mont chain remains in
// run_unit_sim.sh; this tb is an extra gate for the datapath itself.
`timescale 1ns / 1ps

module tb_mul256_direct;

    localparam integer CLK_HI  = 5;
    localparam integer NCORNER = 40;
    localparam integer NRAND   = 260;
    localparam integer NVEC    = NCORNER + NRAND;
    localparam integer NDUT    = 5;
    localparam [31:0]  NSENT   = 32'hFFFFFFFF;   // "not set" sentinel

    reg clk = 1'b0;
    always #(CLK_HI) clk = ~clk;

    reg rst_n = 1'b0;

    reg [255:0] va [0:NVEC-1];
    reg [255:0] vb [0:NVEC-1];
    reg [511:0] vp [0:NVEC-1];

    reg         drv_valid = 1'b0;
    reg [255:0] drv_a = 256'd0;
    reg [255:0] drv_b = 256'd0;

    reg [31:0] cyc_cnt = 0;
    always @(posedge clk) cyc_cnt <= cyc_cnt + 1;

    // per-DUT monitor state (tb-level arrays; each generate instance owns
    // exactly one index, so there is no multi-drive)
    reg [31:0] got   [0:NDUT-1];
    reg [31:0] merr  [0:NDUT-1];
    reg [31:0] hs_c  [0:NDUT-1];
    reg [31:0] fv_c  [0:NDUT-1];
    reg [31:0] lastv [0:NDUT-1];
    reg [31:0] minii [0:NDUT-1];

    function integer lat_of(input integer idx);
        begin
            case (idx)
                0: lat_of = 1;
                1: lat_of = 2;
                2: lat_of = 7;
                3: lat_of = 8;
                default: lat_of = 16;
            endcase
        end
    endfunction

    genvar gd;
    generate
        for (gd = 0; gd < NDUT; gd = gd + 1) begin : g_dut
            localparam integer LAT = lat_of(gd);
            wire         m_valid;
            wire [511:0] p;
            mul256_pipe #(.LATENCY(LAT)) u_dut (
                .clk     (clk),
                .rst_n   (rst_n),
                .s_valid (drv_valid),
                .s_ready (),
                .a       (drv_a),
                .b       (drv_b),
                .m_valid (m_valid),
                .m_ready (1'b1),
                .p       (p)
            );

            always @(posedge clk) begin
                if (!rst_n) begin
                    got[gd]   <= 0;
                    merr[gd]  <= 0;
                    hs_c[gd]  <= NSENT;
                    fv_c[gd]  <= NSENT;
                    lastv[gd] <= 0;
                    minii[gd] <= 32'h7FFFFFFF;
                end else begin
                    if (drv_valid && hs_c[gd] == NSENT)
                        hs_c[gd] <= cyc_cnt;
                    if (m_valid) begin
                        if (fv_c[gd] == NSENT)
                            fv_c[gd] <= cyc_cnt;
                        if (lastv[gd] != 0 && (cyc_cnt - lastv[gd]) < minii[gd])
                            minii[gd] <= cyc_cnt - lastv[gd];
                        lastv[gd] <= cyc_cnt;
                        if (p !== vp[got[gd]]) begin
                            merr[gd] <= merr[gd] + 1;
                            if (merr[gd] < 4)
                                $display("FAIL lat=%0d dut=%0d beat=%0d exp=%h act=%h",
                                         LAT, gd, got[gd], vp[got[gd]], p);
                        end
                        got[gd] <= got[gd] + 1;
                    end
                end
            end
        end
    endgenerate

    integer errors = 0;
    integer i, k, tw;

    initial begin : main
        // ---- corner vectors (limb boundaries, carries, all-ones) ----------
        va[0]  = 256'd0;                                    vb[0]  = 256'd0;
        va[1]  = 256'd0;                                    vb[1]  = {256{1'b1}};
        va[2]  = 256'd1;                                    vb[2]  = 256'd1;
        va[3]  = {256{1'b1}};                               vb[3]  = 256'd1;
        va[4]  = {256{1'b1}};                               vb[4]  = 256'd2;
        va[5]  = {256{1'b1}};                               vb[5]  = {256{1'b1}};
        va[6]  = {4{64'h00000000FFFFFFFF}};                 vb[6]  = {256{1'b1}};
        va[7]  = {4{64'hFFFFFFFF00000000}};                 vb[7]  = {4{64'h00000000FFFFFFFF}};
        va[8]  = {4{64'h8000000000000000}};                 vb[8]  = {4{64'hFFFFFFFFFFFFFFFF}};
        va[9]  = {4{64'hFFFFFFFFFFFFFFFF}};                 vb[9]  = {4{64'hFFFFFFFFFFFFFFFF}};
        va[10] = {4{64'h0000000000000001}};                 vb[10] = {4{64'h0000000000000001}};
        va[11] = 256'h8000000000000000000000000000000000000000000000000000000000000000;
        vb[11] = {256{1'b1}};
        va[12] = {64'hA5A5A5A5A5A5A5A5, 64'h5A5A5A5A5A5A5A5A,
                  64'hA5A5A5A5A5A5A5A5, 64'h5A5A5A5A5A5A5A5A};
        vb[12] = {64'h0123456789ABCDEF, 64'hFEDCBA9876543210,
                  64'h0F1E2D3C4B5A6978, 64'hFFFFFFFFFFFFFF01};
        va[13] = {64'd0, 64'd0, 64'd0, 64'hFFFFFFFFFFFFFFFF};
        vb[13] = {64'hFFFFFFFFFFFFFFFF, 64'd0, 64'd0, 64'd0};
        va[14] = {64'd0, 64'd0, 64'hFFFFFFFFFFFFFFFF, 64'd0};
        vb[14] = {64'd0, 64'hFFFFFFFFFFFFFFFF, 64'd0, 64'd0};
        va[15] = {64'd0, 64'hFFFFFFFFFFFFFFFF, 64'd0, 64'd0};
        vb[15] = {64'd0, 64'd0, 64'hFFFFFFFFFFFFFFFF, 64'd0};
        va[16] = {4{64'h7FFFFFFFFFFFFFFF}};                 vb[16] = {4{64'h7FFFFFFFFFFFFFFF}};
        va[17] = {4{64'h5555555555555555}};                 vb[17] = {4{64'hAAAAAAAAAAAAAAAA}};
        va[18] = {4{64'h00000000000000FF}};                 vb[18] = {4{64'hFF00000000000000}};
        va[19] = {4{64'h0101010101010101}};                 vb[19] = {4{64'hFFFFFFFFFFFFFFFF}};
        for (i = 20; i < NCORNER; i = i + 1) begin
            va[i] = {$random, $random, $random, $random,
                     $random, $random, $random, $random};
            vb[i] = {$random, $random, $random, $random,
                     $random, $random, $random, $random};
        end
        for (i = NCORNER; i < NVEC; i = i + 1) begin
            va[i] = {$random, $random, $random, $random,
                     $random, $random, $random, $random};
            vb[i] = {$random, $random, $random, $random,
                     $random, $random, $random, $random};
        end
        for (i = 0; i < NVEC; i = i + 1)
            vp[i] = va[i] * vb[i];

        // ---- reset --------------------------------------------------------
        rst_n     = 1'b0;
        drv_valid = 1'b0;
        repeat (12) @(posedge clk);
        rst_n = 1'b1;
        repeat (4) @(posedge clk);

        // ---- back-to-back full-rate drive ---------------------------------
        for (i = 0; i < NVEC; i = i + 1) begin
            drv_a     <= va[i];
            drv_b     <= vb[i];
            drv_valid <= 1'b1;
            @(posedge clk);
        end
        drv_valid <= 1'b0;

        // ---- drain (timeout guard) ----------------------------------------
        tw = 0;
        while (tw < 4000) begin
            @(posedge clk);
            tw = tw + 1;
            if (got[0] >= NVEC && got[1] >= NVEC && got[2] >= NVEC &&
                got[3] >= NVEC && got[4] >= NVEC)
                tw = 100000;
        end

        // ---- report -------------------------------------------------------
        for (k = 0; k < NDUT; k = k + 1) begin
            $display("DUT lat=%0d: got=%0d merr=%0d measured_lat=%0d minii=%0d",
                     lat_of(k), got[k], merr[k],
                     (fv_c[k] != NSENT && hs_c[k] != NSENT) ? (fv_c[k] - hs_c[k]) : -1,
                     minii[k]);
            if (got[k] != NVEC) begin
                errors = errors + 1;
                $display("  ERROR lat=%0d: collected %0d != %0d", lat_of(k), got[k], NVEC);
            end
            if (merr[k] != 0)
                errors = errors + 1;
            if ((fv_c[k] == NSENT) || (hs_c[k] == NSENT) ||
                (fv_c[k] - hs_c[k]) != lat_of(k)) begin
                errors = errors + 1;
                $display("  ERROR lat=%0d: measured latency %0d != %0d",
                         lat_of(k),
                         (fv_c[k] != NSENT && hs_c[k] != NSENT) ? (fv_c[k] - hs_c[k]) : -1,
                         lat_of(k));
            end
            if (minii[k] != 1) begin
                errors = errors + 1;
                $display("  ERROR lat=%0d: min output interval %0d != 1 (II>1)",
                         lat_of(k), minii[k]);
            end
        end

        if (errors == 0)
            $display("TB_DIRECT_RESULT: ALL PASS (%0d vectors x %0d latency configs)", NVEC, NDUT);
        else
            $display("TB_DIRECT_RESULT: FAIL errors=%0d", errors);
        $finish;
    end

endmodule
