// ============================================================================
// op13_fold.v -- OP-13 LogUp 分数折叠流式核 (BN254 Fr, Montgomery 域)
//
// 契约: fpga/docs/ARCH_OP13_M5.md §1 (M5); 由 rtl/op13_fold/op13_fold_top.v
//       例化; 单元 tb (rtl/op13_fold/tb) 直驱做 II=1 吞吐实测。
//
// 语义 (circuit.rs next_layer 三分支逐行对应; "裸模运算" = 直接对 Montgomery
//       域存储值做模运算, 同 op05/op06 golden 约定):
//
//   mode 0 Generic     : 配对 (n_lo[i]/d_lo[i]) + (n_hi[i]/d_hi[i]):
//                          num'[i] = n_lo·d_hi + n_hi·d_lo   (3 乘 1 加/对)
//                          den'[i] = d_lo·d_hi
//   mode 1 InitialLookup: 分子恒 mont(-1) = p-R (核内常量), C 组分母列先列合并:
//                          D̄_h[i] = β + Σ_{c<C} α^c·D_c_h[i]  (h ∈ {lo,hi})
//                          再走与 Generic 相同的折叠 (n_lo=n_hi=mont(-1))
//   mode 2 InitialTable : 与 mode 1 同核, 分子来自 s_num_lo/s_num_hi 表。
//
// R^t 归一化设计 (详证见 M5 交付报告):
//   * 折叠级: A/B/C = REDC(x·y) 各引入 ×R^{-1} (A=n_lo·d_hi, B=n_hi·d_lo,
//     C=d_lo·d_hi); 契约 §1.3 "每对 3 次 REDC = 净 ×R^{-3}" 的归一化按
//     **逐乘积**实施: A'=REDC(A·R²)=n_lo·d_hi (裸模积), B'/C' 同理 —— 每对
//     恰 3 次 REDC(x·R²), 每次 ×R, 抵消折叠级 R^{-1}。num' = A'+B' (fr_addsub,
//     和 < 2p 一次条件减), den' = C'。输出 = 裸模 golden, 逐位可比。
//   * 列合并级 (Initial): α^c 幂表在 run 头部经 u_pre 预升 mont2 域
//     (α'_c = REDC(α^c·R²) = α^c·R), 合并乘积 REDC(α'_c·D_c) = α^c·D_c
//     裸模积 (不引入 R 因子) -> D̄ 与 golden 裸模值逐位相等 -> 折叠级/归一化
//     结构与 Generic 模式完全共享 (每输出路径恒 2 级 fr_mul_mont)。
//
// 微架构 (II=1 目标, 元素间交错同 op06/op05 多乘结构):
//   * α 预升 u_pre: 1 × fr_mul_mont (b=R²), run 头部 C 拍串行 (II=1), 流式期
//     保持复位 (op05 u_norm 先例, 复位态零仿真/功耗开销)。
//   * 合并级 (Initial): 2C × fr_mul_mont (P_{c,h} = REDC(α'_c·D_{c,h})) +
//     每半区 C 级 fr_addsub 串行链 (P_c 延迟 3c 拍对齐, op06 错位先例);
//     合并延迟 = MUL_LAT + AS_LAT·C。
//   * 折叠级: 3 × fr_mul_mont 并行 (n1·d2 / n2·d1 / d1·d2) + 归一化 3 ×
//     fr_mul_mont (b=R²) + fr_addsub(num' 加法)。全部 II=1。
//   * 气泡安全: 所有延迟线/valid 链逐周期无条件移位 (op06 先例); 输入以
//     s_valid && s_ready 握手采样 (s_ready = prepass 完成, Initial 模式头部
//     α 预升期间拒绝消费, 上层 FIFO/驱动方保持首组数据即可)。
//   * n 流延迟线 (InitialTable): n_lo/n_hi 延迟 MUL_LAT+AS_LAT·C 拍与 D̄ 对齐;
//     InitialLookup 用常量 mont(-1), Generic 直通 (mode 静态 mux)。
//
// 延迟 (自 consume = s_valid && s_ready 拍, 无气泡):
//   Generic      : num' = 2·MUL_LAT + AS_LAT = 51, den' = 2·MUL_LAT = 48
//   Initial (C)  : num' = 2·MUL_LAT + AS_LAT·C + 2·MUL_LAT + AS_LAT = 75+3C,
//                  den' = 72+3C (C=1: 78/75; C=4: 87/84)
// 握手: s_ready 组合输出 (Generic 恒 1; Initial 在 prepass 完成前为 0),
//       之后恒 1 (v1 无反压); m_*_ready 仅接受。
// ============================================================================
`timescale 1ns / 1ps
`include "fr_pkg.vh"

module op13_fold #(
    parameter integer MUL_LAT = 24,      // fr_mul_mont 流水深度 (折叠/归一化/合并/u_pre)
    parameter integer AS_LAT  = 3,       // fr_addsub 流水深度 (合并链与 num' 加法)
    parameter integer C_MAX   = 4        // 分母列对数上限 (端口/链路按 C_MAX 布线)
)(
    input  wire          clk,
    input  wire          rst_n,         // 同步低有效 (top 每 run 复位一次)
    // ---------------- 运行期配置 (一次 run 内稳定) ----------------
    input  wire [1:0]    mode,          // 0=Generic 1=InitialLookup 2=InitialTable
    input  wire [2:0]    c_n,           // 分母列对数 C (Initial 用, 0 按 1, ≤ C_MAX)
    // ---------------- Initial 列合并标量 (top 自 β/α_pow 表读入寄存) ----------
    input  wire          hdr_v,         // β/α 寄存器有效 (电平, run 期间保持)
    input  wire [255:0]  beta_in,       // β (Montgomery 域存储值, < p)
    input  wire [1023:0] alpha_in,      // mont(α^c), [256*c +: 256], c = 0..C_MAX-1
    // ---------------- 元素组输入流 (同索引 i 的 lo/hi 对齐同拍) ----------------
    input  wire          s_valid,       // 所有活跃流同拍有效 (top 门控)
    output wire          s_ready,       // 组合: Generic 恒 1; Initial = prepass 完成
    input  wire [255:0]  s_num_lo,      // mode 0/2: 分子低半表; mode 1: 忽略
    input  wire [255:0]  s_num_hi,      // mode 0/2: 分子高半表; mode 1: 忽略
    input  wire [2047:0] s_dcol,        // 分母列对: [256*(2c+h) +: 256] = D_{c,h}
                                        //   (h=0 lo, h=1 hi); Generic 仅 c=0 (d_lo/d_hi)
    // ---------------- 输出流 (II=1, 裸模语义) ----------------
    output wire          m_num_valid,
    input  wire          m_num_ready,   // 接受 (v1 无反压)
    output wire [255:0]  m_num_data,    // num'[i] = n_lo·d_hi + n_hi·d_lo
    output wire          m_den_valid,
    input  wire          m_den_ready,   // 接受 (v1 无反压)
    output wire [255:0]  m_den_data     // den'[i] = d_lo·d_hi
);

    localparam [255:0] MONT_M1 = `FR_P_256 - `FR_ONE_M_256;   // mont(-1) = -R mod p

    wire [1:0] mode_e = mode;
    wire [2:0] c_e    = (c_n == 3'd0) ? 3'd1 : c_n;           // 0 按 1
    wire       is_init = (mode_e != 2'd0);

    // ------------------------------------------------------------------
    // α 预升 prepass (Initial only): α'_c = REDC(α^c · R²) = α^c·R (mont2 域)
    // C 拍串行馈入 u_pre (b=R²), 输出按序捕获 alpha2_q[c]; 完成 = 恰 C 拍捕获。
    // ------------------------------------------------------------------
    reg  [2:0]   pre_cnt;                 // 已馈入拍数
    reg  [2:0]   pre_got;                 // 已捕获数
    reg  [255:0] alpha2_q [0:C_MAX-1];

    wire prepass_done = (pre_got == c_e);
    wire pre_feed     = is_init && hdr_v && !prepass_done && (pre_cnt < c_e);
    // u_pre 只在 prepass 窗口释放复位 (流式期复位, mul256_pipe 复位态零开销)
    wire pre_rst_n    = rst_n && is_init && hdr_v && !prepass_done;

    wire         pre_m_valid;
    wire [255:0] pre_c;

    fr_mul_mont #(
        .LATENCY (MUL_LAT)
    ) u_pre (
        .clk     (clk),
        .rst_n   (pre_rst_n),
        .s_valid (pre_feed),
        .s_ready (),
        .a       (alpha_in[256*pre_cnt +: 256]),
        .b       (`FR_R2_256),
        .m_valid (pre_m_valid),
        .m_ready (1'b1),
        .c       (pre_c)
    );

    integer pi;
    always @(posedge clk) begin
        if (!rst_n) begin
            pre_cnt <= 3'd0;
            pre_got <= 3'd0;
            for (pi = 0; pi < C_MAX; pi = pi + 1)
                alpha2_q[pi] <= 256'd0;
        end else begin
            if (pre_feed)
                pre_cnt <= pre_cnt + 3'd1;
            // 捕获窗与 u_pre 复位窗一致 (prepass_done=0): 末拍捕获与复位
            // 声明同沿, NBA 先写 alpha2_q 再复位 u_pre 流水, 无竞态
            if (pre_m_valid && !prepass_done && (pre_got < C_MAX)) begin
                alpha2_q[pre_got] <= pre_c;
                pre_got <= pre_got + 3'd1;
            end
        end
    end

    // ------------------------------------------------------------------
    // 输入握手: Initial 模式 prepass 完成前拒绝消费 (上层保持首组数据)
    // ------------------------------------------------------------------
    assign s_ready = (mode_e == 2'd0) || prepass_done;
    wire consume = s_valid && s_ready;

    // ------------------------------------------------------------------
    // 全局 consume valid 延迟链: vbig[k] = consume 延迟 (k+1) 拍。
    // 最长路径 Initial C=4: 合并 24 + 链 12 + 折叠 24 + 归一化 24 + num 加 3
    // = 87 拍 (num' 输出) -> 深度 VD = 3·MUL_LAT + AS_LAT·(C_MAX+1) = 87,
    // 最大常量索引 = norm_v@C=4 = 83 < 87 (num 加法输出 valid 由 fr_addsub
    // 自带寄存器给出, 不占索引)。
    // 逐周期无条件移位 (气泡安全, op06 先例)。
    // ------------------------------------------------------------------
    localparam integer VD = 3*MUL_LAT + AS_LAT*(C_MAX+1);
    reg [0:VD-1] vbig;
    integer vi;
    always @(posedge clk) begin
        if (!rst_n) begin
            for (vi = 0; vi < VD; vi = vi + 1)
                vbig[vi] <= 1'b0;
        end else begin
            vbig[0] <= consume;
            for (vi = 1; vi < VD; vi = vi + 1)
                vbig[vi] <= vbig[vi-1];
        end
    end
    // vbig[k] = consume 延迟 (k+1); 引用处均以 (延迟-1) 作常量索引

    // ------------------------------------------------------------------
    // 折叠级 valid: Generic = consume 直通; Initial = consume 延迟
    // MUL_LAT + AS_LAT·C 拍 (合并级)。
    // ------------------------------------------------------------------
    reg fold_v_i;
    always @(*) begin
        case (c_e)
            3'd1:    fold_v_i = vbig[MUL_LAT + 1*AS_LAT - 1];
            3'd2:    fold_v_i = vbig[MUL_LAT + 2*AS_LAT - 1];
            3'd3:    fold_v_i = vbig[MUL_LAT + 3*AS_LAT - 1];
            default: fold_v_i = vbig[MUL_LAT + 4*AS_LAT - 1];
        endcase
    end
    wire fold_v = is_init ? fold_v_i : consume;

    // ------------------------------------------------------------------
    // n 流对齐: InitialTable 延迟 MUL_LAT+AS_LAT·C 拍; InitialLookup 用常量
    // mont(-1); Generic 直通。延迟线逐周期无条件移位 (气泡安全)。
    // ------------------------------------------------------------------
    reg [255:0] nlo_dly [0:VD-1];
    reg [255:0] nhi_dly [0:VD-1];
    always @(posedge clk) begin
        nlo_dly[0] <= s_num_lo;
        nhi_dly[0] <= s_num_hi;
        for (vi = 1; vi < VD; vi = vi + 1) begin
            nlo_dly[vi] <= nlo_dly[vi-1];
            nhi_dly[vi] <= nhi_dly[vi-1];
        end
    end

    reg [255:0] nlo_tap, nhi_tap;
    always @(*) begin
        case (c_e)
            3'd1: begin
                nlo_tap = nlo_dly[MUL_LAT + 1*AS_LAT - 1];
                nhi_tap = nhi_dly[MUL_LAT + 1*AS_LAT - 1];
            end
            3'd2: begin
                nlo_tap = nlo_dly[MUL_LAT + 2*AS_LAT - 1];
                nhi_tap = nhi_dly[MUL_LAT + 2*AS_LAT - 1];
            end
            3'd3: begin
                nlo_tap = nlo_dly[MUL_LAT + 3*AS_LAT - 1];
                nhi_tap = nhi_dly[MUL_LAT + 3*AS_LAT - 1];
            end
            default: begin
                nlo_tap = nlo_dly[MUL_LAT + 4*AS_LAT - 1];
                nhi_tap = nhi_dly[MUL_LAT + 4*AS_LAT - 1];
            end
        endcase
    end

    wire [255:0] nlo_f = (mode_e == 2'd1) ? MONT_M1 :
                         (mode_e == 2'd0) ? s_num_lo  : nlo_tap;
    wire [255:0] nhi_f = (mode_e == 2'd1) ? MONT_M1 :
                         (mode_e == 2'd0) ? s_num_hi  : nhi_tap;

    // ------------------------------------------------------------------
    // 列合并级 (Initial): 每半区 C 条乘法 lane + C 级 fr_addsub 串行链。
    //   P_{c,h} = REDC(α'_c · D_{c,h})   (α' mont2 域 -> 裸模积, 无 R 因子)
    //   stage c: acc_c = acc_{c-1} + P_{c,h}   (P_c 延迟 AS_LAT·c 拍对齐)
    //   D̄_h = chain_h[C-1]; 合并输出 valid = consume 延迟 MUL_LAT+AS_LAT·C。
    // Generic 模式: 合并级整级复位 (lane s_valid=0), D̄ 直通 d 流。
    // ------------------------------------------------------------------
    wire        merge_sv   = consume && is_init;
    wire        merge_rstn = rst_n && is_init;
    // P 输出 valid = consume 延迟 MUL_LAT 拍 = vbig[MUL_LAT-1]

    wire [255:0] chain_lo [0:C_MAX-1];
    wire [255:0] chain_hi [0:C_MAX-1];

    genvar gc;
    generate
        for (gc = 0; gc < C_MAX; gc = gc + 1) begin : g_merge
            // ---- 乘法 lane (lo/hi) ----
            wire [255:0] p_lo, p_hi;
            fr_mul_mont #(
                .LATENCY (MUL_LAT)
            ) u_m_lo (
                .clk     (clk),
                .rst_n   (merge_rstn),
                .s_valid (merge_sv),
                .s_ready (),
                .a       (alpha2_q[gc]),
                .b       (s_dcol[256*(2*gc) +: 256]),
                .m_valid (),
                .m_ready (1'b1),
                .c       (p_lo)
            );
            fr_mul_mont #(
                .LATENCY (MUL_LAT)
            ) u_m_hi (
                .clk     (clk),
                .rst_n   (merge_rstn),
                .s_valid (merge_sv),
                .s_ready (),
                .a       (alpha2_q[gc]),
                .b       (s_dcol[256*(2*gc+1) +: 256]),
                .m_valid (),
                .m_ready (1'b1),
                .c       (p_hi)
            );

            // ---- P 延迟线 (AS_LAT·gc 拍, 常量深度, 与链级错位对齐) ----
            // gc=0 时零深 (直通); PD 为生成期常量, 数组范围声明须防 [0:-1]
            localparam integer PD = AS_LAT * gc;
            wire [255:0] p_lo_a, p_hi_a;
            if (PD > 0) begin : g_pd
                reg [255:0] p_lo_d [0:PD-1];
                reg [255:0] p_hi_d [0:PD-1];
                integer di;
                always @(posedge clk) begin
                    p_lo_d[0] <= p_lo;
                    p_hi_d[0] <= p_hi;
                    for (di = 1; di < PD; di = di + 1) begin
                        p_lo_d[di] <= p_lo_d[di-1];
                        p_hi_d[di] <= p_hi_d[di-1];
                    end
                end
                assign p_lo_a = p_lo_d[PD-1];
                assign p_hi_a = p_hi_d[PD-1];
            end else begin : g_p0
                assign p_lo_a = p_lo;
                assign p_hi_a = p_hi;
            end

            // ---- 链级 valid: P 输出 valid 延迟 AS_LAT·gc = vbig[MUL_LAT-1+AS_LAT·gc]
            wire st_sv = vbig[MUL_LAT + AS_LAT*gc - 1] && (gc < c_e);

            // ---- 链级 fr_addsub: acc_c = acc_{c-1} + P_c ----
            fr_addsub #(
                .LATENCY (AS_LAT)
            ) u_add_lo (
                .clk     (clk),
                .rst_n   (merge_rstn),
                .s_valid (st_sv),
                .s_ready (),
                .is_sub  (1'b0),
                .a       ((gc == 0) ? beta_in : chain_lo[gc-1]),
                .b       (p_lo_a),
                .m_valid (),
                .m_ready (1'b1),
                .c       (chain_lo[gc])
            );
            fr_addsub #(
                .LATENCY (AS_LAT)
            ) u_add_hi (
                .clk     (clk),
                .rst_n   (merge_rstn),
                .s_valid (st_sv),
                .s_ready (),
                .is_sub  (1'b0),
                .a       ((gc == 0) ? beta_in : chain_hi[gc-1]),
                .b       (p_hi_a),
                .m_valid (),
                .m_ready (1'b1),
                .c       (chain_hi[gc])
            );
        end
    endgenerate

    // D̄ 选择 (c_e 运行期静态; case 分支为常量索引, 无变索引数组读)
    reg [255:0] dbar_lo, dbar_hi;
    always @(*) begin
        case (c_e)
            3'd1: begin dbar_lo = chain_lo[0]; dbar_hi = chain_hi[0]; end
            3'd2: begin dbar_lo = chain_lo[1]; dbar_hi = chain_hi[1]; end
            3'd3: begin dbar_lo = chain_lo[2]; dbar_hi = chain_hi[2]; end
            default: begin dbar_lo = chain_lo[3]; dbar_hi = chain_hi[3]; end
        endcase
    end

    wire [255:0] dlo_f = is_init ? dbar_lo : s_dcol[255:0];       // Generic: d_lo
    wire [255:0] dhi_f = is_init ? dbar_hi : s_dcol[511:256];     // Generic: d_hi

    // ------------------------------------------------------------------
    // 折叠级: 3 × fr_mul_mont 并行 (n1·d2 / n2·d1 / d1·d2), II=1
    // ------------------------------------------------------------------
    wire [255:0] fa, fb, fc;
    fr_mul_mont #(
        .LATENCY (MUL_LAT)
    ) u_f_a (
        .clk     (clk),
        .rst_n   (rst_n),
        .s_valid (fold_v),
        .s_ready (),
        .a       (nlo_f),
        .b       (dhi_f),
        .m_valid (),
        .m_ready (1'b1),
        .c       (fa)                        // REDC(n_lo·d_hi) = 裸模积·R^{-1}
    );
    fr_mul_mont #(
        .LATENCY (MUL_LAT)
    ) u_f_b (
        .clk     (clk),
        .rst_n   (rst_n),
        .s_valid (fold_v),
        .s_ready (),
        .a       (nhi_f),
        .b       (dlo_f),
        .m_valid (),
        .m_ready (1'b1),
        .c       (fb)                        // REDC(n_hi·d_lo)
    );
    fr_mul_mont #(
        .LATENCY (MUL_LAT)
    ) u_f_c (
        .clk     (clk),
        .rst_n   (rst_n),
        .s_valid (fold_v),
        .s_ready (),
        .a       (dlo_f),
        .b       (dhi_f),
        .m_valid (),
        .m_ready (1'b1),
        .c       (fc)                        // REDC(d_lo·d_hi)
    );

    // 折叠乘积 valid = fold_v 延迟 MUL_LAT 拍
    reg fprod_v;
    always @(*) begin
        case (mode_e)
            2'd0:    fprod_v = vbig[MUL_LAT - 1];
            default: begin
                case (c_e)
                    3'd1:    fprod_v = vbig[MUL_LAT + 1*AS_LAT + MUL_LAT - 1];
                    3'd2:    fprod_v = vbig[MUL_LAT + 2*AS_LAT + MUL_LAT - 1];
                    3'd3:    fprod_v = vbig[MUL_LAT + 3*AS_LAT + MUL_LAT - 1];
                    default: fprod_v = vbig[MUL_LAT + 4*AS_LAT + MUL_LAT - 1];
                endcase
            end
        endcase
    end

    // ------------------------------------------------------------------
    // 归一化级: A' = REDC(A·R²) = n_lo·d_hi (裸模积), B'/C' 同理。
    // 契约 §1.3: 每对 3 次 REDC(x·R²), 每次 ×R, 抵消折叠级 R^{-1}。
    // ------------------------------------------------------------------
    wire [255:0] na, nb, nc;
    fr_mul_mont #(
        .LATENCY (MUL_LAT)
    ) u_n_a (
        .clk     (clk),
        .rst_n   (rst_n),
        .s_valid (fprod_v),
        .s_ready (),
        .a       (fa),
        .b       (`FR_R2_256),
        .m_valid (),
        .m_ready (1'b1),
        .c       (na)
    );
    fr_mul_mont #(
        .LATENCY (MUL_LAT)
    ) u_n_b (
        .clk     (clk),
        .rst_n   (rst_n),
        .s_valid (fprod_v),
        .s_ready (),
        .a       (fb),
        .b       (`FR_R2_256),
        .m_valid (),
        .m_ready (1'b1),
        .c       (nb)
    );
    fr_mul_mont #(
        .LATENCY (MUL_LAT)
    ) u_n_c (
        .clk     (clk),
        .rst_n   (rst_n),
        .s_valid (fprod_v),
        .s_ready (),
        .a       (fc),
        .b       (`FR_R2_256),
        .m_valid (),
        .m_ready (1'b1),
        .c       (nc)
    );

    // 归一化输出 valid = fprod_v 延迟 MUL_LAT 拍 (den' 输出点)
    reg norm_v;
    always @(*) begin
        case (mode_e)
            2'd0:    norm_v = vbig[2*MUL_LAT - 1];
            default: begin
                case (c_e)
                    3'd1:    norm_v = vbig[2*MUL_LAT + 1*AS_LAT - 1 + MUL_LAT];
                    3'd2:    norm_v = vbig[2*MUL_LAT + 2*AS_LAT - 1 + MUL_LAT];
                    3'd3:    norm_v = vbig[2*MUL_LAT + 3*AS_LAT - 1 + MUL_LAT];
                    default: norm_v = vbig[2*MUL_LAT + 4*AS_LAT - 1 + MUL_LAT];
                endcase
            end
        endcase
    end

    // ------------------------------------------------------------------
    // num' = na + nb (fr_addsub: 和 < 2p, 一次条件减; 输出 < p = golden)
    // ------------------------------------------------------------------
    wire [255:0] num_o;
    fr_addsub #(
        .LATENCY (AS_LAT)
    ) u_add_num (
        .clk     (clk),
        .rst_n   (rst_n),
        .s_valid (norm_v),
        .s_ready (),
        .is_sub  (1'b0),
        .a       (na),
        .b       (nb),
        .m_valid (m_num_valid),
        .m_ready (m_num_ready),
        .c       (num_o)
    );

    assign m_den_valid = norm_v;
    assign m_den_data  = nc;
    assign m_num_data  = num_o;

endmodule
