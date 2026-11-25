# FPGA 段证明 Demo · OP-13 LogUp 轮引擎 (M5) 架构契约

> 状态: 草案（M3/M4 板级验收后细化下发）。前置: op07_round（轮消息）、op06_fixlow（表折叠）、
> op05_mle_mac（claimed-sum MAC）全部复用，本契约只新增**分数折叠核**。
> 依据: 规格书 OP-13（circuit.rs 逐层递推 + 13.2 每轮 sumcheck 表达式）、
> H 的 op07_round 交付报告（R^t 归一化先例）。

## 0. M5 的构成

LogUp GKR 每轮 = ①层折叠（数据通路）+ ②轮消息 sumcheck（op07_round 已覆盖）。
M5 新增的 RTL 只有 ①，②复用 op07_round 的表达式调度机制。

```
LogUp 批量引擎一轮:
  [CPU] transcript 吸收 outputs → 采样 (alpha, lambda, batching) 三元挑战
  [CPU→FPGA] 下发: 当前层状态表（分子/分母列 MLE 组）+ 调度
  [FPGA op13_fold] 层折叠: 对半配对分数加法 → 下一层状态表（写回 HBM）
  [FPGA op07_round] 轮消息: 折叠后的半表 MLE 组 + 表达式调度 → d+1 系数
  [CPU] 吸收轮消息 → 采样挑战 → 下一轮
```

## 1. op13_fold 分数折叠核契约

### 1.1 语义（circuit.rs:88-184 逐行对应）

输入: 当前层状态——Generic 层 (num_low/num_high/den_low/den_high 各长 half)，
或 Initial 层（+C 组分母列 + β + α_col）。
输出: 下一层状态（对半折叠）。

```
Generic → Generic:  num'[i] = n_lo[i]·d_hi[i] + n_hi[i]·d_lo[i]    (3 乘 1 加/对)
                    den'[i] = d_lo[i]·d_hi[i]
InitialLookup 列合并: D̄(p) = β + Σ_c α_col^c · D_c[p]  （与折叠融合为单遍扫描）
```

- 全部 Montgomery 域；乘法用 fr_mul_mont（L=24）×3 并行（n1·d2 / n2·d1 / d1·d2），
  II=1（元素间交错，同 op06 的多乘结构）
- 列合并的 α_col^c 幂 = 常量表（H 的 op07_const.vh 同款机制，CPU 预计算 mont 形式下发）

### 1.2 接口（op01 模式: ap_ctrl_hs + 单 m_axi_gmem 256-bit）

| offset | 内容 |
| --- | --- |
| 0x10 | in_num_lo_addr … 各输入表（Generic 4 表；Initial 模式 2+2C 表） |
| … | β_addr / alpha_pow_addr（Initial 列合并用） |
| 0x?0 | out_num_addr / out_den_addr |
| 0x?8 | half (u32), mode (u32: 0=Generic 1=InitialLookup 2=InitialTable), C (u32) |
| 0x00 | CTRL (S_DONE 态接受 start——§5.2 契约) |

- 吞吐: 3×fr_mul_mont 并行 → 1 对/拍目标（II=1）；half=2^k 递减，总代价 ≈ 2×单层
- Initial 模式: 列合并 D̄ 与配对折叠融合单遍（D̄ 每元素算一次，两半共享）

### 1.3 对拍向量（Python 生成，三方独立）

- vectors/op13_fold/: Generic 模式（随机分子/分母，期望 = 裸模运算分数加法）、
  InitialLookup 1列/C=4 列、InitialTable；R^k 语义: 折叠输出走 3 级 fr_mul_mont →
  每对 3 次 REDC = 净 ×R^{-3}，**结尾统一 3 次 REDC(x·R²) 归一化**（同 op05/op07 先例），
  golden 用裸模运算可直接比对
- 验收: 全配置 xsim 全过 + II 实测 + synth_check 0 MDRV

## 2. M5 端到端单段对拍

- 数据: vectors/op07_round/cpu_dump/ 的 4 组真实 CPU prover 存档（H 已留）+
  fpga_dump 通道 dump 一个完整 LogUp 批量证明（logup_gkr/prover.rs 的
  new_batch_multiple_sizes_prove 全轮序列）
- 流程: CPU 逐轮下发折叠任务（op13_fold）→ 轮消息（op07_round）→ CPU 吸收采样 →
  与纯 CPU 的 LogUpBatchProof 逐字段比对
- 验收: 单实例全轮序列逐位一致；吞吐对照（CPU 轮耗时 vs FPGA 轮耗时，3090 作第三对照）

## 3. 待定项
1. 多实例批量（new_batch_multiple_sizes_prove 的 per-instance α^k 权重）——v2 批处理
2. InitialTable 的 multiplicity 分子列——与 InitialLookup 同核异配置
3. op07_round 的 51% SLR 压力在 HDPR-18 解决后的落位表现

## 附录 A. op07_round 链接 HDPR-18/HDPR-50 修复实录与快速 DRC 迭代法（2026-11-20）

### A.1 现象

- `v++ -l --platform platform_patched/...xpfm op07_round.xo` 在 vpl `impl_1` 的
  **place_design 前置 DRC** 报 `ERROR: [DRC HDPR-50] Programmable Unit missing range:
  ... ip_psr_aresetn_kernel_00_slr1/U0/peripheral_aresetn[0]_BUFG_inst is not ranged by
  Pblock 'pblock_dynamic_SLR1' ... Although site range 'BUFGCE' is included in the Pblock,
  it is removed by SNAPPING_MODE ... The missing site 'BUFGCE_X0Y96' belongs to tile
  'CMT_L_X74Y240'`（日志: build/op07_link/vpp_patched.log）。
- 此前一轮（无 BUFGCE range 的原始平台 XDC）报 `HDPR-18`（同一 cell 的 primitive type
  未被 RP pblock range）。给 4 个 SLR pblock 加 `BUFGCE_X0Y96:BUFGCE_X0Y191` 式 site
  range 后 HDPR-18 消失、换成更深的 HDPR-50。

### A.2 根因（先于 PU 语义）

真正的触发点是 **opt_design 的 HFN BUFG 插入**，而非平台 pblock 缺 range：

- `_vpl_pre_place.tcl` 里 v++ 自己有 `set_param logicopt.enableBUFGinsertHFN 0`，
  但它在 place 钩子里，**晚于 opt_design**；该 param 出厂默认 = 1
  （`get_param logicopt.enableBUFGinsertHFN` = 1）。
- op07_round kernel 规模大（SLR 压力 51%，见 §3 待定项 3），opt_design 阶段对
  ULP 内 `ip_psr_aresetn_kernel_00_slr1/U0/peripheral_aresetn[0]` 这条高扇出复位网
  执行了 `Opt 31-129 Inserted BUFG to drive high-fanout reset|set|enable net`，
  在 **RP 内部** 造出一个未布局的 BUFGCE cell。
- place 前置 DRC 要求“RP 内每个 cell primitive type 必须被 RP pblock range 到”
  （HDPR-18），而对 BUFGCE 这个 type，SLR1 的 pblock 根本给不出合法 range：
  加了 site range 又被 SNAPPING_MODE 剥掉（HDPR-50）。
- 对照: op01_patched 链接成功（build/patched_link/op01_patched.xclbin, 1h3m），
  其 opt_design 的 `Opt 31-129` 出现次数为 **0**（kernel 小，复位网扇出未过阈值），
  place 阶段 phys-synthesis 想插 BUFG 也被 `Place 46-33 skipped due to
  placement/routing conflicts` 拦下——即 op01 的成功路径等价于“opt 不插 BUFG”。

### A.3 PU 结构发现（解释 HDPR-50 为什么修不了 pblock）

在 `create_project -in_memory -part xcu250-figd2104-2L-e; link_design` 打开空器件查得：

1. **xcu250 全部 384 个 BUFGCE site 只存在于一条中央 CMT 列**（tile GRID_X=416，
   BUFGCE_X0Y0:Y383，全部落在 **clock region 列 X4**；CR 列 X0-X3、X5-X7 没有任何
   BUFGCE site）。CR X4Y4 的 BUFGCE_X0Y96 属于 tile `CMT_L_X74Y240`
   （每片 CMT tile 覆盖 24 个 BUFGCE site，如 X0Y96:Y119）。
2. **CMT_L_X74Y240 的 PU 邻域**（tile 列 413-419）：`CFG_M12BUF_IO_L_FT`,
   `INT_IBRK_IO`, `XIPHY_BYTE_L`, `CMT_L`, `INT_INTF_L_CMT`, `INT`, `CLEL_R`——
   与 HDPR-50 报文里 "e.g. CLEL_R, HPIO_L, XIPHY_BYTE_L" 一致（报文列的就是本 tile
   周边的 PU tile 类型，不是泛泛举例）。CLEL_R_X74Y240 承载 SLICE_X117Y240。
3. **SLR1 动态 pblock 只覆盖 CR X0Y4:X3Y7（左半片）**；静态侧所有权：
   - `pblock_level0_blp`（静态 shell BLP）显式 range 了 `BUFGCE_X0Y96:BUFGCE_X0Y119`
     （即 CMT_L_X74Y240 整片，含 MMCM/BUFGCTRL/BUFGCE_DIV），op01 日志证实静态
     freerun/debug BUFGCE 已放在 X0Y96-99、X0Y106、X0Y115/116 等处；
   - `pblock_level1_plp`（静态平台逻辑）的 GRID_RANGES 含 `CLOCKREGION_X4Y5:X5Y7`，
     覆盖 SLR1 剩余 BUFGCE（X0Y120:Y191）；
   - 平台特意从 SLR1 pblock 里 remove 的 `SLICE_X115Y240:SLICE_X116Y479` 就是静态
     `pblock_ii_level1_pipe_SLR1`（SLR 跨接 pipe）的所在列。
4. 结论：**给 pblock_dynamic_SLR1 做 PU 完整 BUFGCE range 是几何不可行的**——任何
   BUFGCE site 都在 CR X4，把 CMT PU 纳入 RP pblock 必然越过 CR X3/X4 边界、与
   pblock_level0_blp / pblock_level1_plp / pblock_ii_level1_pipe_SLR1 三个静态 pblock
   重叠（DFX 静态/动态重叠非法，且静态 BUFGCE 已实际占位）。SLR0/2/3 的 pblock 虽是
   全宽（X0-X7）可容纳 CMT PU，但根因是 opt 插入的那 1 个 BUFGCE cell，与其改 4 个
   pblock 不如掐掉插入源头。故方向 B（PU 补 range）判死，采用“禁插入”修复。

### A.4 修复内容（platform_patched，diff 见 platform_patched/PATCH_NOTES_op07_hdpr50.diff）

1. `tcl_hooks/impl.xdc`: **回退**上一轮加的 4 行 `resize_pblock ... -add {BUFGCE_X0Y*}`，
   恢复与原平台逐字节一致（op01 已验证的约束环境；SLR1 那行本来就会被 snapping 剥掉）。
2. `tcl_hooks/preopt.tcl`（STEPS.OPT_DESIGN.TCL.PRE，先于 opt_design 执行）: 头部加
   `set_param logicopt.enableBUFGinsertHFN 0` + 说明注释。与 v++ 在 pre-place 钩子里的
   同名 param 对齐，把生效点提前到 opt 之前。
3. `zip -r hw/hw.xsa tcl_hooks/impl.xdc tcl_hooks/preopt.tcl` 原位更新 XSA 内两个条目
   （integrity digest 警告与上轮相同，可忽略）。
4. 未动 rtl/、vectors/、原始 /opt/xilinx/platforms。

### A.5 快速 DRC 迭代法（<30 min，避免每次跑 1-2h 全 v++）

vpl 的 `impl_1` 失败时工程与 RM DCP 全部保留（`op07_link/_x/link/vivado/vpl/prj/`），
而 DRC 失败点在 link→opt→place 前置 DRC，全程约 17 min。复现/迭代步骤：

1. **直接改运行副本 hook**：v++ 把平台 hook 解包到
   `_x/link/vivado/vpl/.local/hw_platform/tcl_hooks/`（XDC/Tcl 都是按路径运行时读取，
   改完立即生效，无需重打包）。
2. **重跑 impl_1**：`cd prj/prj.runs/impl_1 && nohup ./runme.sh &`——它执行的
   `level0_wrapper.tcl` 就是 vpl 原流程（link_design -reconfig_partitions → opt_design
   → place_design），无需经 v++。
3. **判定（约 17-18 min）**，盯 runme.log 三个标记（注意 log 是追加式，老会话内容仍在
   文件头，要从新会话 `Start of session` 行之后 grep）：
   - opt 后 `Opt 31-129` 是否还出现（修复点直查）；
   - `Running DRC as a precondition to command place_design` 之后的
     `DRC finished with 0 Errors`（HDPR-18/50 消除）；
   - 随后 `Starting Placer Task`/`Phase 1` 表示 place 已放行。
4. PASS 后即可 kill 掉 place（后续 place/route 数小时无需陪跑），把同样的改动落到
   platform_patched + 重打包 XSA，再跑一次全 v++ 作为终验（终验不可省：route/write
   bitstream 段 DRC 只有全链接能验）。
5. 实测: 用该方法 2026-11-20 当天把 HDPR-50 复现→修复→PASS 的循环压到 1 轮 18 min。

### A.6 终验结果

- 快速复现（op07_link/_x 重放）: opt 无 `Opt 31-129`，place 前置 DRC
  `0 Errors, 432 Warnings`（原失败轮为 `1 Errors` HDPR-50）。
- 全链接终验: `build/op07_link2_run.sh`（输出 `build/op07_link2/op07_round.xclbin`，
  日志 `vpp_fixed.log` / `op07_pu_explore/vpp_fixed_console.log`），结果见
  build/op07_link2/ 与本文后续追加记录。

### A.7 route 拥塞（link2 暴露的下一层问题）与 AltSpreadLogic_high 尝试

- link2（含 A.4 修复）: synth/opt/place 全过，place 1h26m，**DFX pblock DRC 全清**；
  但 `route_design` 在 initial routing 失败: `Route 35-3303 Failed to complete Initial
  Routing due to very high congestion` + `Route 35-3 global congestion level 7`，
  热点 128x128 桶 `INT_X0Y447..INT_X127Y703`（左侧 SLR1/SLR2 核区域），局部 254% 超载；
  post-place 估计拥塞四方向全是 128x128（op01 对照只有 8x8/4x4）。这是 op07 51% SLR
  压力首次真正走到 route（此前都死在 DRC），与 A.4 修复无关。
- 平台侧对策（PATCH_NOTES FIX 2）: `tcl_hooks/postopt.tcl`（post-opt/pre-place 钩子，
  与 place 同一 Vivado 进程）重定义 `place_design` 注入
  `-directive AltSpreadLogic_high`（UG949 高拥塞对策；`SSI_SpreadLogic_*` 因 RP cell 被
  pblock 钉死在各自 SLR 内而无效）。代价是时序驱动的布局质量下降，op07 用户时钟
  100 MHz 有余量，可接受。link3 终验 = op07_link3_run.sh（结果追加于 A.8）。
- 若 link3 仍不 routable → 方向 B（footprint 减载）。已备好的 LUT 热点数据
  （op07_link2 placed SLR 报告 + kernel synth DCP `report_utilization -hierarchical`，
  文件 op07_pu_explore/kernel_hier_util.rpt）:
  - kernel 全体 354k LUT（Logic 348k, LUTRAM 仅 148, SRL 6320, DSP 5832, FF 171k,
    BRAM36 32）；8 条 fr_mul_mont lane 各 648 DSP + 22.6k~50.5k LUT（lane 间因
    常数特化有 ~2.2× 差异，最热 g_lane[1]=50.5k / g_lane[7]=48.7k，最冷
    g_lane[6]=22.7k），u_eg 32.5k，u_core 胶合 33.2k LUT + 46.9k FF；
  - **u_core 内 LUTRAM=0**——op07_round.v 的操作数 mux bank（eg_a_mux/eg_b_mux 嵌套
    case，256-bit 宽，rtl/common/op07_round.v:319-430）全部合成纯 LUT 逻辑树；
    mux bank 化为分布式 RAM 收益最大的就是这 8 lane + u_eg 的操作数/表选择树
    （每 lane ~28-50k LUT 中相当比例是 mux/REDC 常数树）；
  - SLR 压力（placed）: SLR2 最热 CLB 70%/LUT 56%/DSP 74%，SLR1 全宽 CLB 49.6%
    （动态区只有半宽，等效压力≈2×），SLR 跨接 SLR1↔SLR2 7323 SLL（31.8%）。

### A.8 link2/link3 route 终局与交接（2026-11-21 凌晨）

- link2（默认 place）与 link3（AltSpreadLogic_high）**同样死于 route initial routing
  pass 4.9**: `Route 35-3303` + `global congestion level 7`（link3 多花 ~50 min 且
  post-place 拥塞估计与默认完全相同，四方向 128x128）→ 拥塞是 footprint 结构性的，
  place directive 救不了；FIX 2 已从 platform_patched 撤下（PATCH_NOTES 有完整证据链），
  platform 仅保留 FIX 1（DRC 修复，实测有效）。
- LUT 热点分布（供方向 B/RTL agent，数据: op07_pu_explore/kernel_hier_util.rpt +
  op07_link2 slr_util_placed.rpt）: 见 A.7 第三条——核心结论: 8×fr_mul_mont lane
  （各 648 DSP + 22.7k~50.5k LUT，常数特化差异 ~2.2×）+ u_eg 32.5k + 胶合 33.2k，
  u_core LUTRAM=0，pfile/ent 56:1、48:1 变索引读 mux 树是纯 LUT 实现。
- 方向 B 已由 RTL 侧落地（rtl/common/op07_round.v bank 化: ea/ed/pf 分布式 RAM bank，
  2026-11-21 04:12 打包 .xo，04:17 又追加统一写打包/lane_b 共享选择——**04:12 的 .xo
  已落后于 04:17 RTL，需重新 package_xo 再链接**）。下一轮链接 = 新 .xo + 本平台
  （FIX 1 必须保留；FIX 2 按需再加）。
- DRC 结论不变: FIX 1 下 place 前置 DRC 0 Errors 已在 link2/link3 两次全流程实测；
  pblock/PU 方向（给 RP pblock 补 BUFGCE range）在 xcu250 上结构性不可行，证据见 A.3。
