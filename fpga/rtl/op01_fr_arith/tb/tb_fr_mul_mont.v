// tb_fr_mul_mont.v -- OP-01 unit-level testbench (xsim, golden-vector check)
//
// Contract: fpga/docs/ARCH_OP01_M2.md §3
//
// Runs one op per simulation, selected by plusarg:
//   +op=add|sub|mul|frommont|tomont   (default mul)
//   +n=<count>                        (default 1000, capped at 1000)
//   +vecdir=<path>                    (default ../vectors/op01_fr_arith)
//
// Vector mapping (files are pure hex, 64 chars/line, MSB-first, $readmemh
// straight into reg [255:0]):
//   add      : fr_addsub(is_sub=0), a.hex   + b.hex     -> add_expect.hex
//   sub      : fr_addsub(is_sub=1), a.hex   + b.hex     -> sub_expect.hex
//   mul      : fr_mul_mont,         a.hex   + b.hex     -> mul_expect.hex
//   frommont : fr_mul_mont,         a.hex   + b_one.hex -> frommont_expect.hex
//   tomont   : fr_mul_mont,         tomont_in.hex + b_r2.hex -> tomont_expect.hex
//
// Driving: back-to-back (one beat per clock, no gaps) => II=1 by construction.
// Checking: outputs collected strictly in order (full-rate pipeline never
// reorders), so no latency alignment is needed.  Statistics reported:
//   - measured LATENCY (first handshake -> first m_valid edge distance)
//   - II histogram over consecutive m_valid edges (min/max interval)
//   - s_ready stall count while driving (must be 0 in v1)
//   - DUT-internal REDC invariant errors (X[255:0]==0) via hierarchical
//     reference to dut_mul.dbg_xlow_err_cnt
// Failures print the first 8 samples (index/expected/actual/xor), then a
// TB_RESULT summary line.  All-pass -> $finish; any failure -> $fatal(1).
//
`timescale 1ns / 1ps

module tb_fr_mul_mont;

    localparam integer MAXN    = 1000;
    localparam integer MUL_LAT = 24;   // must match fr_mul_mont default
    localparam integer AS_LAT  = 3;    // must match fr_addsub default
    localparam integer CLK_HI  = 5;    // 100 MHz
    localparam integer TIMEOUT = 200000;

    // ---------------------------------------------------------------- clock/reset
    reg clk = 1'b0;
    always #(CLK_HI) clk = ~clk;

    reg rst_n = 1'b0;

    // ---------------------------------------------------------------- plusargs/op
    string  op_str   = "mul";
    string  vecdir   = "../vectors/op01_fr_arith";
    integer op_code  = 2;      // 0=add 1=sub 2=mul 3=frommont 4=tomont
    integer n_items  = MAXN;

    reg op_addsub = 1'b0;      // 1 -> drive fr_addsub, 0 -> drive fr_mul_mont
    reg op_is_sub = 1'b0;

    // ---------------------------------------------------------------- vectors
    reg [255:0] a_mem   [0:MAXN-1];
    reg [255:0] b_mem   [0:MAXN-1];
    reg [255:0] exp_mem [0:MAXN-1];
    reg [255:0] out_mem [0:MAXN-1];

    // ---------------------------------------------------------------- stimulus
    reg         drv_valid = 1'b0;
    reg [255:0] drv_a = 256'd0;
    reg [255:0] drv_b = 256'd0;

    // ---------------------------------------------------------------- DUTs
    wire         mul_s_ready;
    wire         mul_m_valid;
    wire [255:0] mul_c;
    wire         as_s_ready;
    wire         as_m_valid;
    wire [255:0] as_c;

    fr_mul_mont #(.LATENCY(MUL_LAT)) dut_mul (
        .clk     (clk),
        .rst_n   (rst_n),
        .s_valid (drv_valid && !op_addsub),
        .s_ready (mul_s_ready),
        .a       (drv_a),
        .b       (drv_b),
        .m_valid (mul_m_valid),
        .m_ready (1'b1),
        .c       (mul_c)
    );

    fr_addsub #(.LATENCY(AS_LAT)) dut_as (
        .clk     (clk),
        .rst_n   (rst_n),
        .s_valid (drv_valid &&  op_addsub),
        .s_ready (as_s_ready),
        .is_sub  (op_is_sub),
        .a       (drv_a),
        .b       (drv_b),
        .m_valid (as_m_valid),
        .m_ready (1'b1),
        .c       (as_c)
    );

    wire         mon_valid = op_addsub ? as_m_valid : mul_m_valid;
    wire [255:0] mon_c     = op_addsub ? as_c       : mul_c;
    wire         mon_ready = op_addsub ? as_s_ready : mul_s_ready;

    // ---------------------------------------------------------------- stats
    integer cyc_cnt     = 0;
    integer got         = 0;
    integer first_hs_cyc = -1;
    integer first_v_cyc  = -1;
    integer last_v_cyc   = -1;
    integer cur_ii      = 0;
    integer min_ii      = 1 << 30;
    integer max_ii      = 0;
    integer n_ii1       = 0;
    integer stall_cnt   = 0;
    integer cmp_pass    = 0;
    integer cmp_fail    = 0;
    integer total_fail  = 0;
    integer tw          = 0;
    integer exp_lat     = 0;
    integer xerr        = 0;
    integer i;

    always @(posedge clk)
        cyc_cnt <= cyc_cnt + 1;

    // output monitor: in-order collection + II statistics
    always @(posedge clk) begin
        if (rst_n && mon_valid) begin
            if (got < MAXN)
                out_mem[got] = mon_c;
            if (got == 0)
                first_v_cyc = cyc_cnt;
            if (last_v_cyc >= 0) begin
                cur_ii = cyc_cnt - last_v_cyc;
                if (cur_ii < min_ii) min_ii = cur_ii;
                if (cur_ii > max_ii) max_ii = cur_ii;
                if (cur_ii == 1) n_ii1 = n_ii1 + 1;
            end
            last_v_cyc = cyc_cnt;
            got        = got + 1;
        end
    end

    // ---------------------------------------------------------------- driver / checker
    string  afile;
    string  bfile;
    string  efile;
    integer rep_b;

    initial begin : main
        // ---- plusarg parsing -------------------------------------------------
        if (!$value$plusargs("op=%s",     op_str))  op_str = "mul";
        if (!$value$plusargs("n=%d",      n_items)) n_items = MAXN;
        if (!$value$plusargs("vecdir=%s", vecdir))  vecdir = "../vectors/op01_fr_arith";

        if      (op_str == "add")      op_code = 0;
        else if (op_str == "sub")      op_code = 1;
        else if (op_str == "mul")      op_code = 2;
        else if (op_str == "frommont") op_code = 3;
        else if (op_str == "tomont")   op_code = 4;
        else begin
            $fatal(1, "TB_ERROR: unknown +op=%0s (use add|sub|mul|frommont|tomont)", op_str);
        end

        if (n_items < 1)     n_items = 1;
        if (n_items > MAXN) begin
            $display("TB_WARN: +n=%0d > %0d, clamped", n_items, MAXN);
            n_items = MAXN;
        end

        op_addsub = (op_code == 0) || (op_code == 1);
        op_is_sub = (op_code == 1);
        exp_lat   = op_addsub ? AS_LAT : MUL_LAT;

        // ---- file selection --------------------------------------------------
        case (op_code)
            0: begin afile = "a.hex";         bfile = "b.hex";     efile = "add_expect.hex";      end
            1: begin afile = "a.hex";         bfile = "b.hex";     efile = "sub_expect.hex";      end
            2: begin afile = "a.hex";         bfile = "b.hex";     efile = "mul_expect.hex";      end
            3: begin afile = "a.hex";         bfile = "b_one.hex"; efile = "frommont_expect.hex"; end
            4: begin afile = "tomont_in.hex"; bfile = "b_r2.hex";  efile = "tomont_expect.hex";   end
        endcase

        $display("TB_CFG: op=%0s n=%0d vecdir=%0s dut=%0s lat=%0d",
                 op_str, n_items, vecdir, op_addsub ? "fr_addsub" : "fr_mul_mont", exp_lat);

        $readmemh($sformatf("%0s/%0s", vecdir, afile), a_mem);
        $readmemh($sformatf("%0s/%0s", vecdir, bfile), b_mem);
        $readmemh($sformatf("%0s/%0s", vecdir, efile), exp_mem);

        // load sanity: element 0 must be fully defined (catches missing files)
        if ((^a_mem[0]) === 1'bx || (^b_mem[0]) === 1'bx || (^exp_mem[0]) === 1'bx)
            $fatal(1, "TB_ERROR: vector load failed (X in a/b/expect element 0); check vecdir=%0s", vecdir);

        // frommont/tomont use a single 1-line b file: replicate element 0
        rep_b = (op_code == 3 || op_code == 4);
        if (rep_b)
            for (i = 1; i < n_items; i = i + 1)
                b_mem[i] = b_mem[0];

        // ---- reset -----------------------------------------------------------
        drv_valid = 1'b0;
        drv_a     = 256'd0;
        drv_b     = 256'd0;
        rst_n     = 1'b0;
        repeat (12) @(posedge clk);
        rst_n = 1'b1;
        repeat (4) @(posedge clk);

        // ---- back-to-back drive (one beat per clock => II=1) ------------------
        for (i = 0; i < n_items; i = i + 1) begin
            drv_a     <= a_mem[i];
            drv_b     <= b_mem[i];
            drv_valid <= 1'b1;
            @(posedge clk);
            if (i == 0)
                first_hs_cyc = cyc_cnt;
            if (mon_ready !== 1'b1)
                stall_cnt = stall_cnt + 1;
        end
        drv_valid <= 1'b0;

        // ---- drain with timeout ----------------------------------------------
        tw = 0;
        while ((got < n_items) && (tw < TIMEOUT)) begin
            @(posedge clk);
            tw = tw + 1;
        end
        if (got < n_items) begin
            $display("TB_ERROR: timeout after %0d cycles, collected %0d/%0d outputs", tw, got, n_items);
            cmp_fail = cmp_fail + 1;
        end
        repeat (8) @(posedge clk);

        // ---- compare ----------------------------------------------------------
        for (i = 0; i < n_items; i = i + 1) begin
            if (out_mem[i] === exp_mem[i]) begin
                cmp_pass = cmp_pass + 1;
            end else begin
                cmp_fail = cmp_fail + 1;
                if (cmp_fail <= 8)
                    $display("FAIL[%0d] exp=%h got=%h xor=%h",
                             i, exp_mem[i], out_mem[i], exp_mem[i] ^ out_mem[i]);
            end
        end

        // DUT-internal REDC invariant (X[255:0]==0) error counter
        if (!op_addsub)
            xerr = dut_mul.dbg_xlow_err_cnt;

        if (got != n_items)
            total_fail = total_fail + 1;
        if (xerr != 0) begin
            $display("TB_ERROR: dut_mul.dbg_xlow_err_cnt = %0d (REDC X[255:0]!=0 beats)", xerr);
            total_fail = total_fail + 1;
        end
        total_fail = total_fail + cmp_fail;

        // ---- report -------------------------------------------------------------
        $display("TB_LAT: measured=%0d expected=%0d",
                 (first_hs_cyc >= 0 && first_v_cyc >= 0) ? (first_v_cyc - first_hs_cyc) : -1,
                 exp_lat);
        $display("TB_II: outputs=%0d min_interval=%0d max_interval=%0d ii_eq1_intervals=%0d",
                 got, (got > 1) ? min_ii : 0, (got > 1) ? max_ii : 0, n_ii1);
        $display("TB_STALL: s_ready_low_beats=%0d", stall_cnt);
        $display("TB_XLOW_ERR: %0d", xerr);

        if (total_fail == 0) begin
            $display("TB_RESULT: OP=%0s N=%0d PASS=%0d FAIL=0 -> PASS", op_str, n_items, cmp_pass);
            $finish;
        end else begin
            $display("TB_RESULT: OP=%0s N=%0d PASS=%0d FAIL=%0d -> FAIL",
                     op_str, n_items, cmp_pass, total_fail);
            $fatal(1, "tb_fr_mul_mont FAILED for op=%0s", op_str);
        end
    end

endmodule
