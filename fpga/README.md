# deep-prove · 段证明 FPGA Demo 工作区

> **当前状态与后续步骤: `docs/HANDOFF_BOARD_20261125.md`（板级阶段交接，含全部可执行命令）**
> 任务来源: `docs/zkml_bootcamp/HANDOFF_FPGA段证明Demo交接_20261117.md`
> 硬件: Alveo U250 + Vivado/Vitis 2024.1 + RTX 3090（对拍器）
> 路线: M1 环境 → M2 OP-01 Fr 域算术 → M3 OP-05/07 eq-加权 MLE 求值 → M4 接入 prove_task → M5 LogUp 轮引擎
>
> **必读文档**：
> - `docs/进度与调试实录_20261119.md` —— 进度快照 + 四个上板 bug 的完整发现/修复过程（可复现）
> - `docs/段证明业务逻辑与数据流_20261119.md` —— prove_chunk 八步数据流 + FPGA 化分工
> - `docs/ARCH_OP01_M2.md` / `docs/ARCH_OP05_M3.md` —— 接口契约
>
> **历史记录（已解决）**：mul256_pipe 的 64×64 乘法综合后功能错误，已按 17-bit 分块
> 显式分解修复（`rtl/common/mul256_pipe.v` v3，2026-11-19），M2 板级 5op×1000 全过。
> 详见调试实录 §3.4 与 `docs/HANDOFF_BOARD_20261125.md`。

## 目录

```
fpga/
├── rtl/          # Verilog RTL（弃用 HLS，用户决策 2026-11-17）
│   ├── common/           # fr_pkg.vh 常量 / mul256_pipe / fr_mul_mont / fr_addsub
│   └── op01_fr_arith/    # XRT kernel 顶层 + tb
├── vectors/      # golden 测试向量（Python 生成，双实现交叉验证）
├── sim/          # xsim 工作目录 + 运行脚本
├── host/         # XRT host C++
├── env/          # 环境安装/检查脚本
├── build/        # 构建产物（.xo/.xclbin）
└── docs/         # 架构契约文档
```

## 关键约定（新人必读）

1. **BN254 Fr**，Montgomery 表示 R=2^256，4×64 limb LSB-first。常量全部来自
   `rtl/common/fr_pkg.vh`（脚本生成勿手改）。
2. **位序**: 表索引 bit b ↔ 求值点 r[b]（LSB-first）；`fix_low` 相邻对折叠
   （详见规格书 §2.1 与交接文档 §3.3，已有 CPU 探针测试实证）。
3. **测试向量**: `vectors/op01_fr_arith/*.hex`，纯 hex MSB-first（$readmemh 直读），
   mul 期望 = `mont(a·b)`（REDC 语义），全量 CIOS+REDC 双实现交叉验证。
4. **挑战派生留 CPU**（blake3 transcript 串行链），FPGA 只做纯函数计算段。

## 进度看板

| 里程碑 | 状态 | 产出 |
| --- | --- | --- |
| 契约: 常量包 fr_pkg.vh + golden 向量（双实现交叉验证） | ✅ 2026-11-17 | `rtl/common/fr_pkg.vh`, `vectors/op01_fr_arith/`, `vectors/op05_mle_mac/`, `vectors/op06_fixlow/` |
| 架构契约文档 OP-01 (M2) + OP-05/06 (M3) | ✅ 2026-11-17 | `docs/ARCH_OP01_M2.md`, `docs/ARCH_OP05_M3.md` |
| M1 host 侧: hello_u250 实测跑通 + check_env + op01_test + INSTALL_NEXT | ✅ 2026-11-17 | `host/`, `env/`（XRT 2.17.319 已装，板卡识别 OK，validate 3/4 过） |
| CPU dump 通道（真实协议向量） | ✅ 2026-11-17 | `ZKML_FPGA_DUMP` env-var + `fpga/vectors/load_dump.py`（自洽校验全过） |
| **M2 单元级**: mul256_pipe/fr_mul_mont/fr_addsub + xsim | ✅ **5op×1000 全过 II=1**（mul LATENCY=24, addsub=3; REDC 不变式 3000/3000; 主干复验通过） | `rtl/common/*.v`, `sim/run_unit_sim.sh` |
| **M2 顶层**: XRT top + XML + 打包 | ✅ **tb 5/5（real+stub）; .xo + .xclbin 构建成功**（KERNEL_FREQ_MHZ=10; 45MB, 46min; 寄存器映射四方一致） | `rtl/op01_fr_arith/`, `build/package_op01.sh`, `build/op01_package/op01_fr_arith.xclbin` |
| **M3**: op05_mle_mac + op06_fixlow | ✅ **6 组 MAC + fixlow 3 轮链全过**（AXI 全路径+直驱; DP II=1 精确 192 拍; 主干回归复验 exit 0） | `rtl/op05_mle_mac/`, `rtl/common/op06_fixlow.v`, `sim/run_m3_sim.sh` |
| M2 上板对拍 | ✅ 2026-11-19（wt_cnt 前身 bug 修复后 5op×1000 全过，ARCH_OP01_M2 §5） | |
| v2 时序优化（列压缩树，消 WNS=-77.5ns） | ⏳ | |
| **M4 桥 v1（hw_emu 验收）** | ✅ 2026-11-20 prove_linking_sumcheck 轮消息下发 op07_round：真实实例 14/14 轮逐位一致 + 混合证明 verify 通过；发现并修复 op07 写引擎 wt_cnt 连跑不复位 bug（`docs/ARCH_M4_BRIDGE.md`） | `host/op_round_host.cpp`, `build/package_round_emu.sh`, `zkml .../proving/fpga_bridge.rs`, `vectors/m4_bridge_e2e/` |
| M4 上板对拍（wt_cnt 修复后重链 hw xclbin） | ✅ 2026-11-25 真实 U250：14/14 轮逐位一致 + 流式证明 verify 通过（`vectors/m4_bridge_board_20261125/`） | `build/op07_link4/op07_round.xclbin` |
| M5 | ✅ 2026-11-25 仿真 18/18 + 板上 op13_test 8 配置 ALL PASS（`vectors/op13_board_20261125/`）+ 真实 LogUp 层向量 6 配置 126/126（`vectors/op13_fold_real/`） | `build/op13_link3/op13_fold.xclbin` |
| **M5-e2e LogUp 全轮混合对拍（P1）** | ✅ 2026-11-25 真实 U250：7 层批次 28/28 轮逐位一致 + 整条流式证明 verify 通过（`vectors/p1_e2e_layers1_7/`） | `build/op07_link4/op07_round.xclbin` |

> **现状定位**：当前桥只覆盖一个 7 层 LogUp 批次（`GKR_ONCE=1`），linking 桥仍关闭
> （`LINKING=0`）——验证通过但 FPGA 尚未覆盖查表族 82% 算力的主体。下一步路线
> （覆盖率闭环 → 吞吐 → 尾延迟 → 工程卫生）见
> [`docs/HANDOFF_BOARD_20261125.md` §10](docs/HANDOFF_BOARD_20261125.md)。

## 已验证的语义事实（调试时先看这里）

- `REDC(mont_a·mont_b) = mont(a·b)`，输出 < 1.45p < 2p，单次条件减足够；
  X = T + m·p 恒有 X[255:0] ≡ 0（m 的构造），可用作内部断言。
- from_mont = REDC(x·1)，to_mont = REDC(x·R2) —— 走同一乘法器，b 操作数换常量。
- 向量生成器 `vectors/op01_fr_arith/gen_vectors.py` 有全量双实现（CIOS 数字级 vs 纯代数
  REDC）交叉验证；历史 bug 教训：divmod 元组 (商,余数) 解包方向、REDC 期望少乘 R、
  交叉验证只覆盖 a=0 边界对（空洞通过）——改向量语义时必须全量重验。
