// ============================================================================
// op07_round.v -- OP-07 sumcheck round-mode 轮引擎数据通路核 (流式)
//
// 契约: fpga/docs/ARCH_OP05_M3.md §5 (M4 round-mode); 由 rtl/op07_round/
//       op07_round_top.v 例化; 单元 tb (rtl/op07_round/tb) 直驱做 II 实测。
//
// 语义 (与 CPU dp-crypto sumcheck prove_round_and_update_state 逐位一致,
// 见 vectors/gen_vectors_round.py: 三方 golden 互检 + 真实 CPU prover 对拍):
//
//   轮消息 = g(u), u = 0..max_degree   —— 求值形式 (非系数形式!)
//   g(u)   = Σ_{m<M} C_m · Σ_{x<2^(n-1)} Π_{j<t_m} L_j(x, u)
//   L_j(x, X) = (1-X)·f_j[2x] + X·f_j[2x+1]
//
//   f_j: 当前轮表 (Montgomery 域存储值; 本核按"对存储值做裸模运算"语义,
//   与 op05 golden 约定一致); C_m: 调度标量 (plain); n = n_vars。
//
// R^t 归一化设计 (详证见交付报告):
//   第 0 个线性因子直接取用 (0 次 REDC), 之后每步 f=1..t-1 对每个系数恰
//   好一次 REDC -> 每个单项式乘积系数统一携带 R^-(t-1); 逐对累加 (纯模加)
//   不改变 R 幂 -> 每趟 (pass) 结束对 (t+1) 维累加器统一做 (t-1) 次
//   REDC(x·R²) (每次精确 ×R) 即回裸模域。归一化放累加之后每趟一次, 而非
//   每对: 累加保 R 幂, 每对做徒增 (t-1)(t+1) 次乘进关键路径。求值与标量
//   乘用 REDC(x, mont(c)) = x·c (裸模积) 完成, 输出与 Python golden
//   (裸模运算) 逐位可比。
//
// 微架构 (静态调度 wave 引擎):
//   * 乘法银行 8 x fr_mul_mont (II=1, LAT=24)。每趟处理一个单项式 (调度
//     表逐项遍历, 表流每趟线性重扫; M 次扫描换数据通路简单性, demo 规模
//     下 HBM 重扫代价可忽略)。
//   * wave = WAVESZ=8 对: entry 相位两拍一对消费表流 (核内部奇偶配对,
//     表流线性流过, 逐波暂停/续流); 步 f=1..t-1: acc ⊗ (a+δX) 增量多项
//     式乘, 每对 2(f+1) 次乘, 8 lane 单拍并行 (f ≤ 3) 或两拍 (f=4,5);
//     步间 24 拍依赖用静态错位 S_{f+1} = S_f + L_f + 24 覆盖, 结果窗整
//     落在本步状态内, 路由无跨态。
//   * 合并 new[i] = a·P[i] + δ·P[i-1] = R(2i-1) + R(2i) (相邻 item 对,
//     同拍行为级模加; f ≥ 4 的跨子拍边界用 1 级 carry 寄存)。终步结果
//     直接累加进 ACC[i]。
//   * endgame: 独立 fr_mul_mont u_eg (扫描期保持复位, op05 u_norm 先例):
//     C̃ = REDC(C,R²) -> 归一化链 (t-1 步, 每步 t+1 系数串行 25 拍) ->
//     幂表求值 E[u] = Σ_i REDC(N[i], mont(u^i)) -> 标量乘 -> OUT[u] 累加。
//
// 吞吐 (实测见 tb): t=1: 2 拍/对 (entry 纯累加); t=2: ~6 拍/对;
//   t=4: ~14 拍/对 (k=4 单口存储下界 2t=8 拍/对, 引擎 1.8x 界)。
// 握手: s_valid/s_consume 每拍至多 1 beat (用到的槽同拍推进); run 末尾
//   m_valid 连续 D+1 拍输出 (plain 域) 后 run_done。
// ============================================================================
`timescale 1ns / 1ps

`include "fr_pkg.vh"
`include "op07_const.vh"

module op07_round #(
    parameter integer MUL_LAT = 24,          // fr_mul_mont 深度 (银行与 u_eg)
    parameter integer WAVESZ  = 8,           // 每波对数
    parameter integer MAXM    = 8            // 调度单项式容量 (端口按 MAXM 布线)
)(
    input  wire          clk,
    input  wire          rst_n,             // 同步低有效
    input  wire          run_start,         // 单拍启动脉冲 (配置/调度已稳定)
    // ---------------- 配置 (运行期静态) ----------------
    input  wire [5:0]    n_vars,            // 表长 = 2^n_vars (对数 = 2^(n-1))
    input  wire [2:0]    max_degree,        // D (1..6, ≥ 各单项式度 t_m)
    input  wire [3:0]    num_mono,          // 调度单项式数 M (1..MAXM, 0 按 1)
    input  wire [2047:0] sched_c_bus,       // C_m (plain), [256*m +: 256]
    input  wire [511:0]  sched_meta_bus,    // {t[7:0], pid0..pid5[7:0]} 每项 64b
    // ---------------- 表流 (8 槽同拍推进, 1 word/槽/beat) ----------------
    input  wire          s_valid,           // 用到的槽均有数据 (top 门控)
    output wire          s_consume,         // 本拍消费 (top 推进全部用到 FIFO)
    input  wire [2047:0] s_tab,             // 槽 j 当前词 = s_tab[256*j +: 256]
    // ---------------- 结果流 (run 末尾 D+1 个 32B, plain 域) ----------------
    output wire          m_valid,
    input  wire          m_ready,           // 接受 (v1 无反压)
    output wire [255:0]  m_data,
    // ---------------- 状态/调试 ----------------
    output wire          run_done,
    output wire          pass_start,        // 每趟开始单拍脉冲 (top 重置读余量)
    output wire [3:0]    pass_idx,
    output wire [31:0]   dbg_run_cycles,    // run_start -> run_done 周期数
    output wire [31:0]   dbg_pairs          // 已消费对数
);

    // ------------------------------------------------------------------
    localparam integer G  = WAVESZ;          // 每波对数
    localparam integer NF = 6;               // 因子上限 (t ≤ 6)
    localparam integer NC = 7;               // 系数上限 (D+1 ≤ 7)
    localparam [6:0]   ML7 = MUL_LAT[6:0];
    localparam [3:0]   G4  = WAVESZ[3:0];      // WAVESZ ≤ 16

    localparam [3:0] ST_IDLE    = 4'd0,
                     ST_PINIT   = 4'd1,
                     ST_ENTRY   = 4'd2,
                     ST_STEP    = 4'd3,
                     ST_EGC     = 4'd4,
                     ST_EGNORM  = 4'd5,
                     ST_EGEVAL  = 4'd6,
                     ST_EGSCALE = 4'd7,
                     ST_PDONE   = 4'd8,
                     ST_OUT     = 4'd9,
                     ST_DONE    = 4'd10;

    localparam [2:0] EK_NONE  = 3'd0,
                     EK_C     = 3'd1,
                     EK_NORM  = 3'd2,
                     EK_EVAL  = 3'd3,
                     EK_SCALE = 3'd4;

    // ------------------------------------------------------------------
    // 裸模加/减 (操作数 < p; 行为级组合 —— fr_addsub 流水实例的 3 拍反馈
    // 环会破坏步间静态错位, op05 累加器同款取舍)
    // ------------------------------------------------------------------
    function [255:0] mod_add;
        input [255:0] a;
        input [255:0] b;
        reg   [256:0] s;
        begin
            s = {1'b0, a} + {1'b0, b};
            mod_add = (s >= {1'b0, `FR_P_256}) ? (s[255:0] - `FR_P_256) : s[255:0];
        end
    endfunction

    function [255:0] mod_sub;
        input [255:0] a;
        input [255:0] b;
        reg   [256:0] d;
        begin
            d = {1'b0, a} - {1'b0, b};
            mod_sub = d[256] ? (d[255:0] + `FR_P_256) : d[255:0];
        end
    endfunction

    // ------------------------------------------------------------------
    // 寄存器 (全部由下方单一 always 块驱动 —— 严格单驱动)
    // ------------------------------------------------------------------
    reg [3:0]  state;
    reg [3:0]  pass_q;
    reg [31:0] npair_rem;
    reg [3:0]  wave_pc;          // 本波对数 Geff
    reg [4:0]  entry_beat;
    reg [2:0]  wf_step;          // 步 f (1..t-1)
    reg [6:0]  wf_tau;
    reg [31:0] run_cyc;
    reg [31:0] pair_cnt;

    // entry 捕获流水: 消费拍 E 的 s_tab 在 E+1 拍采样 (与 top 的 FIFO 头
    // 读寄存器 rdX_r 对齐: rdX_r@E+1 = fifo_q[rp@E] = 拍 E 弹出的元素,
    // op05 对齐语义; 直驱 tb 亦按"消费后一拍换词"供给)。
    reg        cap_v;
    reg        cap_odd;
    reg [2:0]  cap_p;
    // ------------------------------------------------------------------
    // 调度读取 (当前趟 pass_q; meta = {t, pid0..pid5})
    // ------------------------------------------------------------------
    wire [3:0]   m_e      = (num_mono == 4'd0) ? 4'd1 : num_mono;
    wire [255:0] cfg_c    = sched_c_bus[256*pass_q +: 256];
    wire [63:0]  cfg_meta = sched_meta_bus[64*pass_q +: 64];
    wire [2:0]   t_w      = (cfg_meta[7:0] == 8'd0) ? 3'd1
                           : (cfg_meta[7:0] >  8'd6) ? 3'd6
                           : cfg_meta[2:0];           // 单项式度 t (1..6)

    wire [7:0] cfg_pid0 = cfg_meta[15:8];
    wire [7:0] cfg_pid1 = cfg_meta[23:16];
    wire [7:0] cfg_pid2 = cfg_meta[31:24];
    wire [7:0] cfg_pid3 = cfg_meta[39:32];
    wire [7:0] cfg_pid4 = cfg_meta[47:40];
    wire [7:0] cfg_pid5 = cfg_meta[55:48];

    wire [31:0] cnt_pairs = 32'd1 << (n_vars - 6'd1);    // 2^(n-1)

    // 评估 issue 总数 = (t+1)·(D+1) ≤ 49
    wire [6:0] eg_total = ({1'b0, t_w} + 7'd1) * ({1'b0, max_degree} + 7'd1);


    reg [2:0]  eg_step;          // 归一化步 s
    reg [6:0]  eg_tau;
    reg [2:0]  eg_i;             // 系数游标
    reg [2:0]  eg_u;             // 评估点游标
    reg [2:0]  out_beat;
    reg [2:0]  dmax;             // max_degree 锁存
    reg        eg_rst_n;
    reg        run_active;
    reg        pass_start_q;

    // ------------------------------------------------------------------
    // 操作数存储 bank 化 (2026-11-21, 交付报告定位的 pfile/entry 读 LUT mux):
    // 原 48x256b ent 阵列 + 56x256b pfile 阵列被 8 条 lane 以变索引异步读,
    // 每条 lane 一棵 48:1 / 56:1 x 256b 纯 LUT mux 树 (u_core own ~33K LUT
    // 的主体, 且 46.9K FF 全部落在 SLR1/2 核区域)。按读/写口结构重写为
    // 分布式 RAM (每 bank 1 同步写口 + 1 异步读口):
    //   * ent_a/ent_d[f*G+p] -> ea/ed_bank[f][p]: bank = 因子号 f (0..5),
    //     写口每拍仅 1 个 bank 使能 (lo/hi 拍写同一 cap_p, bank=f);
    //     读口全 lane 共享同一异步地址 pair_i, 输出按 wf_step 6:1 选择
    //     (ea_sel_w/ed_sel_w, 各 lane 复用同一棵小 mux)。
    //   * pfile[pair*NC+widx] -> pf_bank[widx][pair]: bank = 系数列 widx。
    //     写口微架构不变量: 同拍各活跃 lane 的 widx 互异 (dir0->0,
    //     crd->4, adj w2/w4/w6 -> 1/2/3 (sub=0) 或 5/6 (sub=1),
    //     last->wf_step+1, 终步写 acc 不写 pfile), 每 bank 每拍 ≤1 写,
    //     由 g_pfpack 组合打包成每 bank 恰一条写语句; 读口 lanes 2k/2k+1
    //     共享 bank k 的同一异步读地址 pair_i。
    // 行为保持: 写先于读不变量逐波成立 (wave 的 entry 相位先写满
    // cap_p 0..wave_pc-1 才进 ST_STEP; 第 f 步结果窗全部落定后才进第
    // f+1 步), 阵列不再复位 (RAM 无复位; 未读先写由 14 配置回归验证)。
    // hi 拍 δ 计算改用影子寄存 lojX_r (lo 拍捕获 s_tab[pidj], 与写入
    // ea_bankj[cap_p] 的数据同拍同源), 免去 ent 阵列在时序块内的第二读口。
    // ------------------------------------------------------------------
    (* ram_style = "distributed" *) reg [255:0] ea_bank0 [0:G-1];
    (* ram_style = "distributed" *) reg [255:0] ea_bank1 [0:G-1];
    (* ram_style = "distributed" *) reg [255:0] ea_bank2 [0:G-1];
    (* ram_style = "distributed" *) reg [255:0] ea_bank3 [0:G-1];
    (* ram_style = "distributed" *) reg [255:0] ea_bank4 [0:G-1];
    (* ram_style = "distributed" *) reg [255:0] ea_bank5 [0:G-1];
    (* ram_style = "distributed" *) reg [255:0] ed_bank0 [0:G-1];
    (* ram_style = "distributed" *) reg [255:0] ed_bank1 [0:G-1];
    (* ram_style = "distributed" *) reg [255:0] ed_bank2 [0:G-1];
    (* ram_style = "distributed" *) reg [255:0] ed_bank3 [0:G-1];
    (* ram_style = "distributed" *) reg [255:0] ed_bank4 [0:G-1];
    (* ram_style = "distributed" *) reg [255:0] ed_bank5 [0:G-1];
    (* ram_style = "distributed" *) reg [255:0] pf_bank0 [0:G-1];
    (* ram_style = "distributed" *) reg [255:0] pf_bank1 [0:G-1];
    (* ram_style = "distributed" *) reg [255:0] pf_bank2 [0:G-1];
    (* ram_style = "distributed" *) reg [255:0] pf_bank3 [0:G-1];
    (* ram_style = "distributed" *) reg [255:0] pf_bank4 [0:G-1];
    (* ram_style = "distributed" *) reg [255:0] pf_bank5 [0:G-1];
    (* ram_style = "distributed" *) reg [255:0] pf_bank6 [0:G-1];
    reg [255:0] acc_r  [0:NC-1];
    reg [255:0] norm_r [0:NC-1];
    reg [255:0] eval_r [0:NC-1];
    reg [255:0] out_r  [0:NC-1];
    reg [255:0] ctil_r;
    reg [255:0] carry_r;

    // hi 拍 δ 影子寄存 (= ea_bankj[cap_p] 在 lo 拍写入的同一数据)
    reg [255:0] loj0_r, loj1_r, loj2_r, loj3_r, loj4_r, loj5_r;

    // endgame 结果描述移位链 (24 拍): {valid, kind[2:0], idx[2:0]}
    reg [6:0] eg_dly [0:MUL_LAT-1];

    // ------------------------------------------------------------------
    // 步几何: c_f = ceil(2(f+1)/8); L_f = Geff·c_f
    // ------------------------------------------------------------------
    wire       c2  = (wf_step >= 3'd4);
    wire [6:0] Lf  = c2 ? {1'b0, wave_pc, 1'b0} : {3'b0, wave_pc};

    // issue 几何: tau ∈ [0, Lf), pair = tau/c_f, sub = tau%c_f
    wire       in_issue = (state == ST_STEP) && (wf_tau < Lf);
    wire [2:0] sub_i    = c2 ? wf_tau[0]    : 3'd0;
    wire [2:0] pair_i   = c2 ? wf_tau[5:1]  : wf_tau[2:0];

    // result 几何: tau ∈ [MUL_LAT, MUL_LAT+Lf) —— 结果窗整落在本步状态内
    wire       in_result = (state == ST_STEP) && (wf_tau >= ML7)
                         && (wf_tau < ML7 + Lf);
    wire [6:0] rv     = wf_tau - ML7;
    wire [2:0] sub_r  = c2 ? rv[0]   : 3'd0;
    wire [2:0] pair_r = c2 ? rv[5:1] : rv[2:0];

    // 波推进: 本波吃掉 wave_pc 对后的余量 (t=1 在 entry 末端判断,
    // t ≥ 2 在终步末端判断; endgame 每趟一次)
    wire [31:0] rem_after  = npair_rem - {28'd0, wave_pc};
    wire        more_waves = (rem_after != 32'd0);
    wire [3:0]  next_pc    = (rem_after < G) ? rem_after[3:0] : G4;

    wire [3:0] two_fp1 = {wf_step + 3'd1, 1'b0};    // 2(f+1) ≤ 12 (4 bit)

    // 终步标志 (终步结果写 acc_r, 非终步写 pfile bank)
    wire       pf_final = (wf_step == t_w - 3'd1);

    // ------------------------------------------------------------------
    // bank 异步读口 (全 lane 共享; 地址 = pair_i)
    // ea/ed_q[j] = ea/ed_bankj[pair_i]; ea/ed_sel_w = lane_a 用的
    // ent_[wf_step*G+pair_i] (wf_step ∈ 0..5, 6:1); pf_q[k] =
    // pf_bankk[pair_i], lane_b 按 bidx=q_i[3:1] 取 (bidx=7 不可达, 占位 0)。
    // ------------------------------------------------------------------
    reg [255:0] ea_q [0:NF-1];
    reg [255:0] ed_q [0:NF-1];
    reg [255:0] pf_q [0:7];
    reg [255:0] ea_sel_w, ed_sel_w;
    // lane_b 按列共享: lanes 2k/2k+1 的 bidx = {sub_i, k} 同值, 4 条共享
    // 2:1 (sub_i 选 sub-bank) 替代每 lane 一棵 8:1 (pf_q[7] 分支仅被
    // 非活跃 lane 组合读, 不影响路由结果)
    reg [255:0] lb_sel0, lb_sel1, lb_sel2, lb_sel3;
    always @(*) begin
        ea_q[0] = ea_bank0[pair_i]; ea_q[1] = ea_bank1[pair_i];
        ea_q[2] = ea_bank2[pair_i]; ea_q[3] = ea_bank3[pair_i];
        ea_q[4] = ea_bank4[pair_i]; ea_q[5] = ea_bank5[pair_i];
        ed_q[0] = ed_bank0[pair_i]; ed_q[1] = ed_bank1[pair_i];
        ed_q[2] = ed_bank2[pair_i]; ed_q[3] = ed_bank3[pair_i];
        ed_q[4] = ed_bank4[pair_i]; ed_q[5] = ed_bank5[pair_i];
        pf_q[0] = pf_bank0[pair_i]; pf_q[1] = pf_bank1[pair_i];
        pf_q[2] = pf_bank2[pair_i]; pf_q[3] = pf_bank3[pair_i];
        pf_q[4] = pf_bank4[pair_i]; pf_q[5] = pf_bank5[pair_i];
        pf_q[6] = pf_bank6[pair_i];
        pf_q[7] = 256'd0;
        ea_sel_w = ea_q[wf_step[2:0]];
        ed_sel_w = ed_q[wf_step[2:0]];
        lb_sel0 = sub_i ? pf_q[4] : pf_q[0];
        lb_sel1 = sub_i ? pf_q[5] : pf_q[1];
        lb_sel2 = sub_i ? pf_q[6] : pf_q[2];
        lb_sel3 = sub_i ? pf_q[7] : pf_q[3];
    end

    // ------------------------------------------------------------------
    // issue 侧组合 (lane 操作数; item q = {sub, lane})
    //   q 偶: A = a_f(pair), B = P[q>>1]  (步 1: B = 因子 0 的 a/δ)
    //   q 奇: A = δ_f(pair), B = P[q>>1]
    // ------------------------------------------------------------------
    wire [255:0] lane_a [0:7];
    wire [255:0] lane_b [0:7];
    wire         lane_v  [0:7];
    wire         lane_mv [0:7];
    wire [255:0] lane_md [0:7];

    // 合并值 (同拍相邻 item 对: new[i] = R(2i-1) + R(2i)) —— 提前声明:
    // per-lane 写描述 (g_lane_comb 的 wval_r) 需要在此前可见
    wire [255:0] adj_val2 = mod_add(lane_md[1], lane_md[2]);
    wire [255:0] adj_val4 = mod_add(lane_md[3], lane_md[4]);
    wire [255:0] adj_val6 = mod_add(lane_md[5], lane_md[6]);
    wire [255:0] crd_val  = mod_add(carry_r, lane_md[0]);

    // result 侧路由分类 (item q = {sub_r, lane})
    //   dir0 : q == 0            -> 直取 (idx 0)
    //   last : q == 2(f+1)-1     -> 直取 (idx f+1)
    //   cwr  : q 奇, lane 7, 非last  -> carry 寄存 (下一子拍合并)
    //   crd  : q 偶, lane 0, q>0     -> carry + 本拍结果 (idx q>>1)
    //   adj  : q 偶, lane ∈ {2,4,6}  -> 邻位 (lane-1) 合并 (idx q>>1)
    //   其余 q 奇 (lane ∈ {1,3,5})   -> 无写 (由偶位拍写)
    reg [2:0]   ridx_r [0:7];
    reg         is_dir0_r [0:7];
    reg         is_last_r [0:7];
    reg         is_cwr_r  [0:7];
    reg         is_crd_r  [0:7];
    reg         is_adj_r  [0:7];
    reg         is_act_r  [0:7];
    reg [255:0] lane_a_r [0:7];
    reg [255:0] lane_b_r [0:7];
    reg         lane_v_r [0:7];
    // per-lane 写描述 (comb; 与原时序块内阻塞临时 wval/widx/wwr 等价,
    // 终步 acc RMW 与 pfile bank 打包共用)
    reg         wwr_r  [0:7];
    reg [2:0]   widx_r [0:7];
    reg [255:0] wval_r [0:7];

    integer w;
    always @(*) begin
        for (w = 0; w < 8; w = w + 1) begin : g_lane_comb
            reg [3:0]  q_i, q_r;
            reg [2:0]  bidx;
            // ---------- issue ----------
            q_i   = {sub_i, w[2:0]};
            lane_v_r[w] = in_issue && ({1'b0, q_i} < {1'b0, two_fp1});
            bidx  = q_i[3:1];
            lane_a_r[w] = q_i[0] ? ed_sel_w : ea_sel_w;
            if (wf_step == 3'd1)
                lane_b_r[w] = bidx[0] ? ed_q[0] : ea_q[0];
            else
                lane_b_r[w] = (w[2:1] == 2'd0) ? lb_sel0
                            : (w[2:1] == 2'd1) ? lb_sel1
                            : (w[2:1] == 2'd2) ? lb_sel2 : lb_sel3;
            // ---------- result ----------
            q_r   = {sub_r, w[2:0]};
            is_act_r[w]  = in_result && ({1'b0, q_r} < {1'b0, two_fp1});
            is_dir0_r[w] = (q_r == 4'd0);
            is_last_r[w] = (q_r == two_fp1 - 4'd1);
            is_cwr_r[w]  = q_r[0] && (w == 7) && !is_last_r[w];
            is_crd_r[w]  = !q_r[0] && (w == 0) && (q_r != 4'd0);
            is_adj_r[w]  = !q_r[0] && (w == 2 || w == 4 || w == 6);
            ridx_r[w]    = q_r[3:1];
            // ---------- per-lane 写描述 (原 seq 阻塞临时的 comb 化) ----------
            // 优先链与原路由一致: dir0 -> last -> (cwr: 仅 carry, 不置 wwr)
            // -> crd -> adj; cwr lane 的 wwr_r 保持 0。
            wwr_r[w]   = 1'b0;
            widx_r[w]  = 3'd0;
            wval_r[w]  = 256'd0;
            if (is_dir0_r[w]) begin
                wval_r[w] = lane_md[w]; widx_r[w] = 3'd0; wwr_r[w] = 1'b1;
            end else if (is_last_r[w]) begin
                wval_r[w] = lane_md[w]; widx_r[w] = wf_step + 3'd1; wwr_r[w] = 1'b1;
            end else if (is_crd_r[w]) begin
                wval_r[w] = crd_val; widx_r[w] = ridx_r[w]; wwr_r[w] = 1'b1;
            end else if (is_adj_r[w]) begin
                wval_r[w] = (w == 2) ? adj_val2
                          : (w == 4) ? adj_val4 : adj_val6;
                widx_r[w] = ridx_r[w]; wwr_r[w] = 1'b1;
            end
        end
    end

    // ------------------------------------------------------------------
    // 写打包 (按系数列 widx 分槽): 同拍各活跃 lane 的 widx_r 互异 (微架构
    // 不变量, 见上方 bank 化注记; 若未来违反, 打包取 lane 号大者 —— 与原
    // NB 写后写覆盖序一致), 每槽每拍 ≤1 写。pf_final 时该槽写 acc_r (终
    // 步), 否则写 pfile bank —— 一个打包同时供两条写路径, 消除 acc 侧的
    // 8 组变索引读 mux (常数索引 RMW)。按 8 项开 (widx=7 不可达, 仅占位)。
    // ------------------------------------------------------------------
    reg [7:0]   pf_we_w;
    reg [255:0] pf_wd_w [0:7];
    integer pk_;
    integer pw_;
    always @(*) begin
        for (pk_ = 0; pk_ < 8; pk_ = pk_ + 1) begin
            pf_we_w[pk_]  = 1'b0;
            pf_wd_w[pk_]  = 256'd0;
        end
        if (in_result) begin
            for (pw_ = 0; pw_ < 8; pw_ = pw_ + 1) begin
                if (lane_mv[pw_] && is_act_r[pw_] && wwr_r[pw_]) begin
                    pf_we_w[widx_r[pw_]] = 1'b1;
                    pf_wd_w[widx_r[pw_]] = wval_r[pw_];
                end
            end
        end
    end

    // pfile bank 写口 (每 bank 恰一条写语句 -> 分布式 RAM 推断;
    // 地址 pair_r, 数据 pf_wd_w[k] —— 非终步时与原 pfile[pair_r*NC+widx]
    // <= wval 逐拍等价)
    always @(posedge clk) begin
        if (pf_we_w[0] && !pf_final) pf_bank0[pair_r] <= pf_wd_w[0];
        if (pf_we_w[1] && !pf_final) pf_bank1[pair_r] <= pf_wd_w[1];
        if (pf_we_w[2] && !pf_final) pf_bank2[pair_r] <= pf_wd_w[2];
        if (pf_we_w[3] && !pf_final) pf_bank3[pair_r] <= pf_wd_w[3];
        if (pf_we_w[4] && !pf_final) pf_bank4[pair_r] <= pf_wd_w[4];
        if (pf_we_w[5] && !pf_final) pf_bank5[pair_r] <= pf_wd_w[5];
        if (pf_we_w[6] && !pf_final) pf_bank6[pair_r] <= pf_wd_w[6];
    end

    assign lane_a[0] = lane_a_r[0]; assign lane_a[1] = lane_a_r[1];
    assign lane_a[2] = lane_a_r[2]; assign lane_a[3] = lane_a_r[3];
    assign lane_a[4] = lane_a_r[4]; assign lane_a[5] = lane_a_r[5];
    assign lane_a[6] = lane_a_r[6]; assign lane_a[7] = lane_a_r[7];
    assign lane_b[0] = lane_b_r[0]; assign lane_b[1] = lane_b_r[1];
    assign lane_b[2] = lane_b_r[2]; assign lane_b[3] = lane_b_r[3];
    assign lane_b[4] = lane_b_r[4]; assign lane_b[5] = lane_b_r[5];
    assign lane_b[6] = lane_b_r[6]; assign lane_b[7] = lane_b_r[7];
    assign lane_v[0] = lane_v_r[0]; assign lane_v[1] = lane_v_r[1];
    assign lane_v[2] = lane_v_r[2]; assign lane_v[3] = lane_v_r[3];
    assign lane_v[4] = lane_v_r[4]; assign lane_v[5] = lane_v_r[5];
    assign lane_v[6] = lane_v_r[6]; assign lane_v[7] = lane_v_r[7];

    genvar gl;
    generate
        for (gl = 0; gl < 8; gl = gl + 1) begin : g_lane
            fr_mul_mont #(
                .LATENCY (MUL_LAT)
            ) u_lane (
                .clk     (clk),
                .rst_n   (rst_n),
                .s_valid (lane_v[gl]),
                .s_ready (),
                .a       (lane_a[gl]),
                .b       (lane_b[gl]),
                .m_valid (lane_mv[gl]),
                .m_ready (1'b1),
                .c       (lane_md[gl])
            );
        end
    endgenerate

    // 合并值 (同拍相邻 item 对: new[i] = R(2i-1) + R(2i)) —— 声明已上移至
    // lane_md 之后 (per-lane 写描述需要在此前可见)

    // ------------------------------------------------------------------
    // endgame 乘法器 (扫描期复位 -> 零仿真/功耗开销)
    // ------------------------------------------------------------------
    reg  [255:0] eg_a_mux, eg_b_mux;
    reg  [255:0] mpw_sel;
    wire         eg_mv;
    wire [255:0] eg_c;

    // mont(u^i) 常量表 (gen_vectors_round.py 生成 op07_const.vh)。
    // bank 化 (2026-11-21): 原嵌套 case 常数 mux 树 -> 64x256b 分布式 ROM
    // (地址 {eg_u, eg_i}; i=7/u=7 槽按原 case default 语义填 UxI6/U6 行,
    // 该地址域不可达, 仅占位保持组合输出全定义)。
    (* rom_style = "distributed" *) reg [255:0] mpw_rom [0:63];
    initial begin
        mpw_rom[6'd0]  = `FR_MPW_U0I0;
        mpw_rom[6'd1]  = `FR_MPW_U0I1;
        mpw_rom[6'd2]  = `FR_MPW_U0I2;
        mpw_rom[6'd3]  = `FR_MPW_U0I3;
        mpw_rom[6'd4]  = `FR_MPW_U0I4;
        mpw_rom[6'd5]  = `FR_MPW_U0I5;
        mpw_rom[6'd6]  = `FR_MPW_U0I6;
        mpw_rom[6'd7]  = `FR_MPW_U0I6;
        mpw_rom[6'd8]  = `FR_MPW_U1I0;
        mpw_rom[6'd9]  = `FR_MPW_U1I1;
        mpw_rom[6'd10] = `FR_MPW_U1I2;
        mpw_rom[6'd11] = `FR_MPW_U1I3;
        mpw_rom[6'd12] = `FR_MPW_U1I4;
        mpw_rom[6'd13] = `FR_MPW_U1I5;
        mpw_rom[6'd14] = `FR_MPW_U1I6;
        mpw_rom[6'd15] = `FR_MPW_U1I6;
        mpw_rom[6'd16] = `FR_MPW_U2I0;
        mpw_rom[6'd17] = `FR_MPW_U2I1;
        mpw_rom[6'd18] = `FR_MPW_U2I2;
        mpw_rom[6'd19] = `FR_MPW_U2I3;
        mpw_rom[6'd20] = `FR_MPW_U2I4;
        mpw_rom[6'd21] = `FR_MPW_U2I5;
        mpw_rom[6'd22] = `FR_MPW_U2I6;
        mpw_rom[6'd23] = `FR_MPW_U2I6;
        mpw_rom[6'd24] = `FR_MPW_U3I0;
        mpw_rom[6'd25] = `FR_MPW_U3I1;
        mpw_rom[6'd26] = `FR_MPW_U3I2;
        mpw_rom[6'd27] = `FR_MPW_U3I3;
        mpw_rom[6'd28] = `FR_MPW_U3I4;
        mpw_rom[6'd29] = `FR_MPW_U3I5;
        mpw_rom[6'd30] = `FR_MPW_U3I6;
        mpw_rom[6'd31] = `FR_MPW_U3I6;
        mpw_rom[6'd32] = `FR_MPW_U4I0;
        mpw_rom[6'd33] = `FR_MPW_U4I1;
        mpw_rom[6'd34] = `FR_MPW_U4I2;
        mpw_rom[6'd35] = `FR_MPW_U4I3;
        mpw_rom[6'd36] = `FR_MPW_U4I4;
        mpw_rom[6'd37] = `FR_MPW_U4I5;
        mpw_rom[6'd38] = `FR_MPW_U4I6;
        mpw_rom[6'd39] = `FR_MPW_U4I6;
        mpw_rom[6'd40] = `FR_MPW_U5I0;
        mpw_rom[6'd41] = `FR_MPW_U5I1;
        mpw_rom[6'd42] = `FR_MPW_U5I2;
        mpw_rom[6'd43] = `FR_MPW_U5I3;
        mpw_rom[6'd44] = `FR_MPW_U5I4;
        mpw_rom[6'd45] = `FR_MPW_U5I5;
        mpw_rom[6'd46] = `FR_MPW_U5I6;
        mpw_rom[6'd47] = `FR_MPW_U5I6;
        mpw_rom[6'd48] = `FR_MPW_U6I0;
        mpw_rom[6'd49] = `FR_MPW_U6I1;
        mpw_rom[6'd50] = `FR_MPW_U6I2;
        mpw_rom[6'd51] = `FR_MPW_U6I3;
        mpw_rom[6'd52] = `FR_MPW_U6I4;
        mpw_rom[6'd53] = `FR_MPW_U6I5;
        mpw_rom[6'd54] = `FR_MPW_U6I6;
        mpw_rom[6'd55] = `FR_MPW_U6I6;
        mpw_rom[6'd56] = `FR_MPW_U6I0;
        mpw_rom[6'd57] = `FR_MPW_U6I1;
        mpw_rom[6'd58] = `FR_MPW_U6I2;
        mpw_rom[6'd59] = `FR_MPW_U6I3;
        mpw_rom[6'd60] = `FR_MPW_U6I4;
        mpw_rom[6'd61] = `FR_MPW_U6I5;
        mpw_rom[6'd62] = `FR_MPW_U6I6;
        mpw_rom[6'd63] = `FR_MPW_U6I6;
    end
    always @(*) mpw_sel = mpw_rom[{eg_u, eg_i}];

    // endgame 操作数 (组合)
    always @(*) begin
        eg_a_mux = 256'd0;
        eg_b_mux = `FR_R2_256;
        case (state)
            ST_EGC: begin
                eg_a_mux = cfg_c;                 // C_m (plain)
                eg_b_mux = `FR_R2_256;            // -> C̃ = C·R (mont(C))
            end
            ST_EGNORM: begin
                eg_a_mux = (eg_step == 3'd0) ? acc_r[eg_i] : norm_r[eg_i];
                eg_b_mux = `FR_R2_256;            // ×R
            end
            ST_EGEVAL: begin
                eg_a_mux = norm_r[eg_i];
                eg_b_mux = mpw_sel;               // REDC(N[i], mont(u^i)) = N·u^i
            end
            ST_EGSCALE: begin
                eg_a_mux = eval_r[eg_u];
                eg_b_mux = ctil_r;                // REDC(E[u], mont(C)) = E·C
            end
            default: begin
                eg_a_mux = 256'd0;
                eg_b_mux = `FR_R2_256;
            end
        endcase
    end

    wire eg_issue = ((state == ST_EGC)     && (eg_tau == 7'd0))
                 || ((state == ST_EGNORM)  && (eg_tau <= {4'b0, t_w}))
                 || ((state == ST_EGEVAL)  && (eg_tau < eg_total))
                 || ((state == ST_EGSCALE) && (eg_tau <= {4'b0, dmax}));

    fr_mul_mont #(
        .LATENCY (MUL_LAT)
    ) u_eg (
        .clk     (clk),
        .rst_n   (eg_rst_n),
        .s_valid (eg_issue),
        .s_ready (),
        .a       (eg_a_mux),
        .b       (eg_b_mux),
        .m_valid (eg_mv),
        .m_ready (1'b1),
        .c       (eg_c)
    );

    // ------------------------------------------------------------------
    // 握手/状态输出
    // ------------------------------------------------------------------
    assign s_consume   = (state == ST_ENTRY) && s_valid
                         && (entry_beat < {1'b0, wave_pc, 1'b0});
    assign pass_idx    = pass_q;
    assign m_valid     = (state == ST_OUT);
    assign m_data      = out_r[out_beat];
    assign run_done    = (state == ST_DONE);
    assign pass_start  = pass_start_q;
    assign dbg_run_cycles = run_cyc;
    assign dbg_pairs      = pair_cnt;

    // ------------------------------------------------------------------
    // 主 FSM (单 always 块: 全部状态/计数/数据寄存 —— 严格单驱动)
    // ------------------------------------------------------------------
    integer fi;
    integer wi;
    // (原路由阻塞临时 wval/widx/wwr 已 comb 化为 wval_r/widx_r/wwr_r)

    always @(posedge clk) begin
        if (!rst_n) begin
            state <= ST_IDLE; pass_q <= 4'd0; npair_rem <= 32'd0;
            wave_pc <= 4'd0; entry_beat <= 5'd0;
            wf_step <= 3'd0; wf_tau <= 7'd0;
            run_cyc <= 32'd0; pair_cnt <= 32'd0;
            eg_step <= 3'd0; eg_tau <= 7'd0; eg_i <= 3'd0; eg_u <= 3'd0;
            out_beat <= 3'd0; dmax <= 3'd0;
            eg_rst_n <= 1'b0; run_active <= 1'b0; pass_start_q <= 1'b0;
            ctil_r <= 256'd0; carry_r <= 256'd0;
            cap_v <= 1'b0; cap_odd <= 1'b0; cap_p <= 3'd0;
            loj0_r <= 256'd0; loj1_r <= 256'd0; loj2_r <= 256'd0;
            loj3_r <= 256'd0; loj4_r <= 256'd0; loj5_r <= 256'd0;
            // ea/ed/pf bank 阵列不复位 (RAM 无复位; 写先于读不变量见
            // bank 化注记, 由回归验证)
            for (fi = 0; fi < NC; fi = fi + 1) begin
                acc_r[fi] <= 256'd0; norm_r[fi] <= 256'd0;
                eval_r[fi] <= 256'd0; out_r[fi] <= 256'd0;
            end
            for (fi = 0; fi < MUL_LAT; fi = fi + 1) eg_dly[fi] <= 7'd0;
        end else begin
            if (run_active)
                run_cyc <= run_cyc + 32'd1;

            // ---- endgame 描述链 (每拍无条件移位) ----
            for (fi = MUL_LAT-1; fi > 0; fi = fi - 1)
                eg_dly[fi] <= eg_dly[fi-1];
            eg_dly[0] <= 7'd0;                       // 默认无效
            if (eg_issue) begin
                eg_dly[0][6]   <= 1'b1;
                if (state == ST_EGC)
                    eg_dly[0][5:3] <= EK_C;
                else if (state == ST_EGNORM) begin
                    eg_dly[0][5:3] <= EK_NORM;
                    eg_dly[0][2:0] <= eg_i;
                end else if (state == ST_EGEVAL) begin
                    eg_dly[0][5:3] <= EK_EVAL;
                    eg_dly[0][2:0] <= eg_u;
                end else begin
                    eg_dly[0][5:3] <= EK_SCALE;
                    eg_dly[0][2:0] <= eg_u;
                end
            end

            pass_start_q <= 1'b0;

            case (state)
                // ------------------------------------------------------
                ST_IDLE: begin
                    if (run_start) begin
                        run_active <= 1'b1;
                        run_cyc    <= 32'd0;
                        pair_cnt   <= 32'd0;
                        pass_q     <= 4'd0;
                        dmax       <= max_degree;
                        out_r[0] <= 256'd0; out_r[1] <= 256'd0;
                        out_r[2] <= 256'd0; out_r[3] <= 256'd0;
                        out_r[4] <= 256'd0; out_r[5] <= 256'd0;
                        out_r[6] <= 256'd0;
                        pass_start_q <= 1'b1;    // 第 0 趟也通知读引擎
                        state <= ST_PINIT;
                    end
                end
                // ------------------------------------------------------
                ST_PINIT: begin
                    acc_r[0] <= 256'd0; acc_r[1] <= 256'd0;
                    acc_r[2] <= 256'd0; acc_r[3] <= 256'd0;
                    acc_r[4] <= 256'd0; acc_r[5] <= 256'd0;
                    acc_r[6] <= 256'd0;
                    npair_rem  <= cnt_pairs;
                    wave_pc    <= (cnt_pairs < G) ? cnt_pairs[3:0] : G4;
                    entry_beat <= 5'd0;
                    state      <= ST_ENTRY;
                end
                // ------------------------------------------------------
                ST_ENTRY: begin
                    // 捕获流水 (pending): 消费拍 E 的 s_tab 在 E+1 拍落寄存
                    if (cap_v) begin
                        cap_v <= 1'b0;
                        if (!cap_odd) begin
                            // lo 拍: 捕获各因子 a_f (bank f 写) + 影子寄存
                            ea_bank0[cap_p] <= s_tab[256*cfg_pid0 +: 256];
                            ea_bank1[cap_p] <= s_tab[256*cfg_pid1 +: 256];
                            ea_bank2[cap_p] <= s_tab[256*cfg_pid2 +: 256];
                            ea_bank3[cap_p] <= s_tab[256*cfg_pid3 +: 256];
                            ea_bank4[cap_p] <= s_tab[256*cfg_pid4 +: 256];
                            ea_bank5[cap_p] <= s_tab[256*cfg_pid5 +: 256];
                            loj0_r <= s_tab[256*cfg_pid0 +: 256];
                            loj1_r <= s_tab[256*cfg_pid1 +: 256];
                            loj2_r <= s_tab[256*cfg_pid2 +: 256];
                            loj3_r <= s_tab[256*cfg_pid3 +: 256];
                            loj4_r <= s_tab[256*cfg_pid4 +: 256];
                            loj5_r <= s_tab[256*cfg_pid5 +: 256];
                        end else begin
                            // hi 拍: δ_f = hi - lo (lo 分量取影子寄存
                            // lojX_r = ea_bankX[cap_p] 在 lo 拍写入的同一
                            // 数据); t=1 单项式直接累加
                            ed_bank0[cap_p] <=
                                mod_sub(s_tab[256*cfg_pid0 +: 256], loj0_r);
                            ed_bank1[cap_p] <=
                                mod_sub(s_tab[256*cfg_pid1 +: 256], loj1_r);
                            ed_bank2[cap_p] <=
                                mod_sub(s_tab[256*cfg_pid2 +: 256], loj2_r);
                            ed_bank3[cap_p] <=
                                mod_sub(s_tab[256*cfg_pid3 +: 256], loj3_r);
                            ed_bank4[cap_p] <=
                                mod_sub(s_tab[256*cfg_pid4 +: 256], loj4_r);
                            ed_bank5[cap_p] <=
                                mod_sub(s_tab[256*cfg_pid5 +: 256], loj5_r);
                            pair_cnt <= pair_cnt + 32'd1;
                            if (t_w == 3'd1) begin
                                acc_r[0] <= mod_add(acc_r[0], loj0_r);
                                acc_r[1] <= mod_add(acc_r[1],
                                    mod_sub(s_tab[256*cfg_pid0 +: 256],
                                            loj0_r));
                            end
                        end
                    end
                    if (s_consume) begin
                        entry_beat <= entry_beat + 5'd1;
                        cap_v   <= 1'b1;
                        cap_odd <= entry_beat[0];
                        cap_p   <= entry_beat[4:1];
                    end
                    if ((entry_beat == {1'b0, wave_pc, 1'b0}) && !cap_v) begin
                        // 全部 beat 消费且捕获流水排空 -> 下波 / 步 / endgame
                        if (t_w == 3'd1) begin
                            npair_rem <= rem_after;
                            if (more_waves) begin
                                wave_pc    <= next_pc;
                                entry_beat <= 5'd0;
                                // state 保持 ST_ENTRY
                            end else begin
                                eg_step <= 3'd0; eg_tau <= 7'd0;
                                eg_i <= 3'd0; eg_u <= 3'd0;
                                eg_rst_n <= 1'b1;
                                state <= ST_EGC;
                            end
                        end else begin
                            wf_step <= 3'd1;
                            wf_tau  <= 7'd0;
                            state   <= ST_STEP;
                        end
                    end
                end
                // ------------------------------------------------------
                ST_STEP: begin
                    if (wf_tau == Lf + ML7 - 7'd1) begin
                        // 本步结果窗闭合
                        if (wf_step == t_w - 3'd1) begin
                            // 终步: 扣减波对数; 还有对 -> 下波, 否则 endgame
                            // (endgame 每趟一次, 在全部波扫完后)
                            npair_rem <= rem_after;
                            if (more_waves) begin
                                wave_pc    <= next_pc;
                                entry_beat <= 5'd0;
                                wf_tau     <= 7'd0;
                                state      <= ST_ENTRY;
                            end else begin
                                eg_step <= 3'd0; eg_tau <= 7'd0;
                                eg_i <= 3'd0; eg_u <= 3'd0;
                                eg_rst_n <= 1'b1;
                                state <= ST_EGC;
                            end
                        end else begin
                            wf_step <= wf_step + 3'd1;
                            wf_tau  <= 7'd0;
                        end
                    end else begin
                        wf_tau <= wf_tau + 7'd1;
                    end
                end
                // ------------------------------------------------------
                ST_EGC: begin
                    // C̃ = REDC(C, R²) (1 issue @tau 0, 结果 @tau 24)
                    if (eg_tau == 7'd25) begin
                        eg_tau  <= 7'd0;
                        eg_i    <= 3'd0;
                        eg_step <= 3'd0;
                        // 每趟 endgame 求值累加器清零 (pass 1 靠复位值恰好为 0)
                        eval_r[0] <= 256'd0; eval_r[1] <= 256'd0;
                        eval_r[2] <= 256'd0; eval_r[3] <= 256'd0;
                        eval_r[4] <= 256'd0; eval_r[5] <= 256'd0;
                        eval_r[6] <= 256'd0;
                        if (t_w == 3'd1) begin
                            // t=1: 无归一化步, acc 已是裸模域 -> 拷贝供求值
                            norm_r[0] <= acc_r[0]; norm_r[1] <= acc_r[1];
                            norm_r[2] <= acc_r[2]; norm_r[3] <= acc_r[3];
                            norm_r[4] <= acc_r[4]; norm_r[5] <= acc_r[5];
                            norm_r[6] <= acc_r[6];
                            state <= ST_EGEVAL;
                        end else begin
                            state <= ST_EGNORM;
                        end
                    end else begin
                        eg_tau <= eg_tau + 7'd1;
                    end
                end
                // ------------------------------------------------------
                ST_EGNORM: begin
                    // 每步 25 拍: tau 0..t 发 t+1 个系数的 REDC(x,R²)
                    // 结果 @tau+24 -> norm_r; 下步读 (写 X 拍, 读 ≥ X+1 拍)
                    if (eg_tau == 7'd25) begin
                        eg_tau <= 7'd0;
                        if (eg_step == t_w - 3'd2) begin
                            eg_i <= 3'd0; eg_u <= 3'd0;
                            state <= ST_EGEVAL;
                        end else begin
                            eg_step <= eg_step + 3'd1;
                            eg_i    <= 3'd0;
                        end
                    end else begin
                        eg_tau <= eg_tau + 7'd1;
                        if (eg_tau <= {4'b0, t_w})
                            eg_i <= eg_i + 3'd1;
                    end
                end
                // ------------------------------------------------------
                ST_EGEVAL: begin
                    // u 内环: (i,u) = tau/(D+1), tau%(D+1); 同 u 结果间隔 D+1 ≥ 3
                    if (eg_tau == eg_total + ML7 + 7'd1) begin
                        eg_tau <= 7'd0;
                        eg_i   <= 3'd0; eg_u <= 3'd0;
                        state  <= ST_EGSCALE;
                    end else begin
                        eg_tau <= eg_tau + 7'd1;
                        if (eg_tau < eg_total) begin
                            if (eg_u == dmax) begin
                                eg_u <= 3'd0;
                                eg_i <= eg_i + 3'd1;
                            end else begin
                                eg_u <= eg_u + 3'd1;
                            end
                        end
                    end
                end
                // ------------------------------------------------------
                ST_EGSCALE: begin
                    // u = 0..D 各 1 issue; 结果 -> OUT[u] 累加
                    if (eg_tau == {4'b0, dmax} + ML7 + 7'd2) begin
                        eg_tau <= 7'd0;
                        state  <= ST_PDONE;
                    end else begin
                        eg_tau <= eg_tau + 7'd1;
                        if (eg_tau <= {4'b0, dmax}) begin
                            if (eg_u == dmax)
                                eg_u <= 3'd0;
                            else
                                eg_u <= eg_u + 3'd1;
                        end
                    end
                end
                // ------------------------------------------------------
                ST_PDONE: begin
                    // 趟边界 (endgame 已完成): 下一趟或输出
                    eg_rst_n <= 1'b0;
                    if (pass_q == m_e - 4'd1) begin
                        out_beat <= 3'd0;
                        state    <= ST_OUT;
                    end else begin
                        pass_q  <= pass_q + 4'd1;
                        pass_start_q <= 1'b1;        // 通知读引擎下一趟
                        state   <= ST_PINIT;
                    end
                end
                // ------------------------------------------------------
                ST_OUT: begin
                    if (out_beat == dmax)
                        state <= ST_DONE;
                    else
                        out_beat <= out_beat + 3'd1;
                end
                // ------------------------------------------------------
                ST_DONE: begin
                    run_active <= 1'b0;
                    state      <= ST_IDLE;
                end
                default: state <= ST_IDLE;
            endcase

            // ==============================================================
            // 乘法银行结果路由 (结果窗整落在本步状态内; lane_mv 24 拍对齐)
            // 终步 -> ACC 累加; 中间步 -> P[pair] (经统一写打包)
            // ==============================================================
            if (in_result) begin
                for (wi = 0; wi < 8; wi = wi + 1) begin : g_route
                    // carry 寄存 (cwr lane, wwr_r=0); pfile/acc 写见
                    // 统一打包 (pf_we_w/pf_wd_w) 的两条写路径
                    if (lane_mv[wi] && is_act_r[wi] && is_cwr_r[wi]) begin
                        carry_r <= lane_md[wi];
                    end
                end
                // 终步 ACC 常数索引 RMW (同拍各槽互异, ≤1 写/槽;
                // 与原 acc_r[widx_r[wi]] <= mod_add(acc_r[widx_r[wi]],
                // wval_r[wi]) 逐拍等价 —— 打包已按 widx 分槽)
                if (pf_final) begin
                    if (pf_we_w[0]) acc_r[0] <= mod_add(acc_r[0], pf_wd_w[0]);
                    if (pf_we_w[1]) acc_r[1] <= mod_add(acc_r[1], pf_wd_w[1]);
                    if (pf_we_w[2]) acc_r[2] <= mod_add(acc_r[2], pf_wd_w[2]);
                    if (pf_we_w[3]) acc_r[3] <= mod_add(acc_r[3], pf_wd_w[3]);
                    if (pf_we_w[4]) acc_r[4] <= mod_add(acc_r[4], pf_wd_w[4]);
                    if (pf_we_w[5]) acc_r[5] <= mod_add(acc_r[5], pf_wd_w[5]);
                    if (pf_we_w[6]) acc_r[6] <= mod_add(acc_r[6], pf_wd_w[6]);
                end
            end

            // ==============================================================
            // endgame 结果路由 (描述链头部, 与 u_eg m_valid 对齐)
            // ==============================================================
            if (eg_mv && eg_dly[MUL_LAT-1][6]) begin
                case (eg_dly[MUL_LAT-1][5:3])
                    EK_C:    ctil_r <= eg_c;
                    EK_NORM: norm_r[eg_dly[MUL_LAT-1][2:0]] <= eg_c;
                    EK_EVAL: eval_r[eg_dly[MUL_LAT-1][2:0]] <=
                                 mod_add(eval_r[eg_dly[MUL_LAT-1][2:0]], eg_c);
                    EK_SCALE: out_r[eg_dly[MUL_LAT-1][2:0]] <=
                                  mod_add(out_r[eg_dly[MUL_LAT-1][2:0]], eg_c);
                    default: ;
                endcase
            end
        end
    end

endmodule
