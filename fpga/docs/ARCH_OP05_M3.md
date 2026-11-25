# FPGA 段证明 Demo · OP-05/06/07 MAC (M3) 架构契约

> 状态: 草案（M2 交付后细化下发）。前置: ARCH_OP01_M2.md 的 mul256_pipe/fr_mul_mont/fr_addsub。
> 依据: 交接文档 §6.1（OP-05/07 合体 = eq-加权 MLE 求值 MAC，查表族 82% 算力的主体）、
> 规格书 OP-05/OP-06/OP-07。

## 0. 定位

M3 交付两个流式 kernel（复用 OP-01 的域算术基础设施）：

| kernel | 语义 | 服务对象 |
| --- | --- | --- |
| `op05_mle_mac` | S = Σ_i eq[i]·Π_j f_j[i]（eq-加权多线性乘积和） | sumcheck 每轮的 claimed-sum 计算、round-0 一致性、batching 核对（linking 形态的核心计算） |
| `op06_fixlow` | z'[i] = z[2i] + r·(z[2i+1] − z[2i])（表折叠） | sumcheck 每轮折叠、HyperKZG Phase 1 |

M4 才把两者接入 prove_task 的轮循环（CPU 出挑战/收消息，FPGA 做 MAC + 折叠）。

## 1. op05_mle_mac 契约

### 1.1 v1（单单项式）

```
输入:  eq 表 (2^n Fr, Montgomery) + k 条 witness MLE 流 (2^n Fr, Montgomery), k ∈ [1..8]
输出:  S = Σ_{i<2^n} eq[i] · Π_{j<k} f_j[i]   (32B, canonical LE 写回 HBM)
参数:  eq_addr, mle_addrs[k], n_vars (n = log2 长度), k, c_addr (输出 32B)
```

- v2（单项式调度表）: 多单项式 (系数 c_m, poly id 列表) 从 config 缓冲读，
  S = Σ_m c_m·Σ_i eq[i]·Π f_j[i] —— 对应 CPU 侧把 Expression 编译成调度表
  （规格书 OP-13.3 的既定方向），M4 需要，接口预留 config buffer 指针。
- 数据通路: k 条 MLE 流逐拍并行 → 乘积链（k−1 个 fr_mul_mont 级联，各 II=1，
  元素间交错 → 总 II=1）→ ×eq（1 个 fr_mul_mont）→ MAC 累加（fr_addsub，
  累加寄存器 II=1）→ 末尾条件减（fr_mul_mont 的条件减逻辑复用或独立实现）。
  注意乘积链是 k 级串行依赖，靠不同元素在各级交错填满流水。
- 吞吐目标: II=1 @ ≥200MHz；2^20 规模单遍 ≤ 6ms（乘法器非瓶颈，HBM 带宽
  (k+1)×32B×2^20 ≈ 130MB @ k=3 ≈ 0.3ms，余量大）。
- 位序/域约定与 OP-01 相同（Montgomery 域进出；eq 表与 MLE 都是 Montgomery 形式）。

### 1.2 CPU 对拍向量（Rust 侧 dump）

- 生成器: zkml 侧 `#[cfg(feature = "fpga-dump")]`（或 tests/ 下独立 test）——
  随机 eq/k 条 MLE（2^16 与 2^20 两档）→ arkworks 计算 Σ eq·Π → dump 为
  二进制 LE 32B/元素 + 期望标量 32B。Python 独立复算期望做第三方校验。
- 必测: k=1（纯 OP-05 点积）、k=2（hadamard）、k=4（linking 形态）、
  n_vars ∈ {4, 16, 20}、eq 表含布尔点（单位冲击）退化。
- 验收: 全量逐位一致 + 吞吐实测（elements/s 与 MB/s）。

## 2. op06_fixlow 契约

```
输入:  表 z (2^n Fr, Montgomery) + 标量 r (Montgomery)
输出:  表 z' (2^{n-1}): z'[i] = z[2i] + r·(z[2i+1] − z[2i])
参数:  in_addr, out_addr, r (via AXI-Lite 0x.. 或 config), n_vars
```

- 流式: 读 2 写 1；n−1 连续轮可由 host 串联多次调用（每轮一次 kernel 调用，
  demo 阶段够用；轮内驻留优化属 M5 OP-13 引擎）。
- 位序关键: 相邻对 (z[2i], z[2i+1]) —— 交织寻址（stride 2），不是半区拼接。
- 对拍: 向量由 Rust dump（随机表 + 随机 r，arkworks fix_low）或 Python 生成；
  连续折叠 3 轮与 CPU 状态一致。

## 3. 与 CPU 侧的分工边界（M4 预告）

- transcript/挑战采样（blake3）留 CPU；FPGA 只消费挑战值、产出轮消息/标量
- claim 簿记（HashMap<NodeInput, Claim>）留 CPU
- M4 桥: prove_task 的 linking sumcheck 改为混合模式——每轮 CPU 采样挑战后把
  (eq 表指针, MLE 指针, 挑战) 下发 FPGA，收 MAC 结果拼轮多项式；需要 Rust 侧
  异步桥（channel + XRT host 库 FFI），bridge 插入点 = streaming.rs 的
  pipeline_prover_thread（见规格书 §1.1）

## 4. 待定项（M2 交付后定稿）

1. mul256_pipe 的 DSP 映射效率（决定 k 路并行的资源预算）
2. eq 表的生成位置: CPU 生成下发（v1，简单）vs FPGA 内生成（OP-04 kernel，v2）
3. HBM 端口分配（单 m_axi vs 每流一个 port）

## 5. M4 轮引擎的精确计算模型（round-mode 扩展，M3 kernel 的对偶形态）

CPU 参照: `vendor/dp-crypto-src/dp-crypto/src/sumcheck/prover.rs:302`
（`prove_round_and_update_state`）。sumcheck 第 r 轮的轮消息：

```
g(X) = Σ_单项式 c_m · Σ_{x∈{0,1}^{N-r-1}} Π_j ( (1−X)·f_j[2x] + X·f_j[2x+1] )
```

即对**相邻对索引 x** 求和的单项式线性插值乘积（d+1 个系数）。
FPGA 一次流式扫描全部 2^{N-r-1} 个对，同步产出 d+1 个系数：

- 每对每单项式: 增量多项式乘 acc = acc ⊗ ((1−X)a_j + X·b_j)，
  第 j 步 deg_j 次乘加，总乘加数 ≈ t(t+1)/2（t = 单项式表数，t=4 → 10，t=6 → 21）
- 系数向量 × c_m 累加进 (d+1) 维轮多项式寄存器
- 表读取: 每表每对 2 词（lo/hi），全表线性流过（无随机访问）
- 代价: 每轮一趟扫描；N 轮几何递减 → 总扫描 ≈ 2×单轮
- 与 sumcheck_code_gen! 宏的等价性: 宏用预计算差值的二进制组合减少乘法，
  FPGA 用直接插值乘积——**输出必须是同一多项式**（L2 对拍逐位比）

M4 桥的最小可行形态（demo）:
- CPU 侧: prove_linking_sumcheck 的轮循环中，把"第 r 轮的轮消息计算"替换为
  FPGA round-mode 调用（当前轮的已折叠表指针 + 单项式调度表 → 收 d+1 系数）
- FPGA 侧: op05_mle_mac (claim/point mode) + 本 round-mode + op06_fixlow
- transcript 吸收/挑战采样/折叠调度全留 CPU（K 文档红线）
- Rust 侧桥: streaming.rs 的 pipeline_prover_thread 内 prove_task 分支 +
  XRT host FFI（C++ 共享库或直接 rust xrt 绑定，demo 用 C++ host 进程 + IPC 更简单）
