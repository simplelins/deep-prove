# 分支工作总结 · `feat/streaming-trace-prove`

> **本文是该分支的唯一权威总结。** 旧的会话交接文档（`HANDOFF_会话交接_20261111/12/20/30.md`、
> `α调试全程记录_20261111-19.md`）已随本文的建立而删除——它们记录的是过程中的错误假设，
> 保留只会误导。需要查证历史推演时用 `git log`。
>
> 分支起点：`a271c55a`（master）· 当前 HEAD：见 `git log -1`
> 提交数：131 · 改动：219 文件 / +51507 / -1434 行

---

## 0. 一句话

DeepProve（ZK/ML 零知识证明推理框架）的**流式分段证明**：
trace 按内存预算分段生成 → 段证明 → 释放 → 合并为单个 Proof。

**最终目标**：Llama-13B / 32k 序列 / CPU+FPGA / 证明 ≤ 1 分钟。

---

## 1. 本分支完成的三件大事

| # | 工作 | 状态 | 验收证据 |
|---|---|---|---|
| **1** | **D1.1 α 主线：banded attention（SWA）端到端可证** | ✅ **已达成** | `alpha_e2e_v53.log`：662 节点 / 46 chunk 全绿 |
| **2** | **P1 支线：间歇性 verify 失败** | ✅ **已修复** | 4 种模型/规模组合验证，含 LayerNorm + rs=41 |
| **3** | **FPGA 段证明 Demo（M2–M5）+ LogUp GKR 混合桥** | ✅ **M4 hw_emu 验收通过** | `fpga/vectors/m4_bridge_e2e/verdict.txt`：14/14 轮逐位一致 |

外加两件基础工作：

| # | 工作 | 说明 |
|---|---|---|
| 4 | **协议层 S1 修复**（transcript 连续采样退化） | `blake3` XOF 流未推进 → 连续 challenge 相同，RLC 绑定余量归零。**这是安全性修复，不是性能优化** |
| 5 | **性能诊断与优化路线**（N/O 文档 + chunked MSM） | 定位查表族占 82% 算力；chunked-parallel MSM 修复大词表 logits 单线程卡死（s=512 曾卡 50 min） |

---

## 2. D1.1 α 主线（banded attention / SWA）

### 2.1 目标与几何

gemma-270m、seq=1024、`--alpha-swa`、streaming 模式。
SWA 把全注意力改为滑窗 + 角掩码，使 32k 序列的 trace 从 O(s²) 降到 O(s·w)。

```
QK einsum → [Requant] → SW-Gather(Rows: V 重排) ─┐
                    └→ SW-Gather(ScoreWindow) → 角掩码(三角) → softmax(w) → AV einsum → [Requant] → ...
```

关键几何（供对照日志）：SW 节点 `t_len = heads·q_pad·w = 4·1024·512 = 2^21`；
Rows 节点 `t_len = s_pad·w = 524288`，`K' poly = t_len·dk = 134217728`。

### 2.2 修复的 22 个 bug

#### 证明阶段（7 个）

| # | bug | 提交 |
|---|---|---|
| 1 | `GatherRows::output_shape` 缺 mode 分支 → ScoreWindow 按 Rows 公式产错形 | `a5332965` |
| 2 | `AttentionMask::quantize_op` 丢弃 `banded_window` → 量化后角掩码退化 | `a5332965` |
| 3 | MQA rank-2 V 张量支持 | `a5332965` |
| 4 | `GatherRows::pad_node` 空操作 | `a5332965` |
| 5 | `layers/mod.rs` prove 分发缺 `GatherRows` arm | `40d7ffb6` |
| 6 | prove 线程错误被 send 失败掩盖 | `40d7ffb6` |
| 7 | gather witness 非 2 的幂 → padded grid 化 | `40d7ffb6` |

#### 验证阶段（15 个）

| # | 失败点 | 根因 | 提交 |
|---|---|---|---|
| 8 | prove 侧 GKR 自验 round-0 | `prove_gather` 重复 `new` transcript 抹掉 cc/csc absorb | `79d0f1e9` |
| 9 | 上游收 27 维点 | `input_claims` 误用 lookup 点（应 table 点） | `b107098b` |
| 10 | mask virtual poly 变量数混 | mask/lt 按方形构建 vs 矩形输入 | `3d23cb16` |
| 11 | mask row lt 语义错 | `cycle()` 把行模式变成列模式 | `96bbb6b8` |
| 12 | SW 索引闭式 mismatch | build/check/eval 三处 clamp 不一致 | `ecd30877` |
| 13 | PCS `zero_pad "21<22"` | `max_num_vars` 漏算 eq 多项式 | `02993cd3` |
| 14 | transcript append 不兼容 | verifier 缺 `GatherRows` dispatch（2 处） | `324e4172` |
| 15 | panic 裸数字 `1023` | `verify_gather` table_index 用 unpadded 长度 | `0a7b1973` |
| 16 | N396 linking round-0 | **`e_d` 用 one-hot 且后置**（应二进制编码且前置） | `1d4e242c` |
| 17 | N11 角掩码 round-0 | **causal band vs 三角语义错配** | `826ecadc` |
| 18 | N396 二次 | `gathered_mle` clamp 用 padded s | `b0d40dff` |
| 19 | claims-batching（Rows） | `gathered_mle` 行循环漏 padded query 行 | `4c08f646` |
| 20 | claims-batching（SW） | SW 分支同样漏 padded query 行 + clamp | `4a6706b9` |
| **21** | **claims-batching（SW，真根因）** | **`gathered_mle` 用 padded 网格 cell id 索引 unpadded `data`**——s=1023/s_pad=1024 时每行错位 i 个元素，committed poly 2096128/2097152 全错。单测用幂次形状（q=8/s=4）使 bug 隐形 | `d44aafa4` |
| 22 | claims-batching（Rows，潜伏） | 同上：`gather_source_row` 的 `j` 是 padded 行号，`j*dk` 在 heads>1 且 s 非 2 的幂时跨 head 错位；`prove_gather` 的 `k_field` 同病。e2e 里 heads=1 未暴露 | `d44aafa4` |

> #21/#22 是同一族（**padded↔unpadded 索引混用**），#21 是让 α e2e 卡住 5+ 轮的真凶。
> 两者的回归测试都做了**反向验证**（还原 buggy 代码 → 测试必须失败）。

### 2.3 验收

```bash
./scripts/check_alpha_e2e.sh v53
```

| 判据 | 实测 |
|---|---|
| 证明节点数 | 662（目标 662） |
| 错误行 | 0 |
| pcs-claim-mismatch | 0 |
| sw-diff 非零条目 | 0 / 15 |
| frozen-diff 非零条目 | 0 / 30 |
| 验证失败条目 | 0 |
| 已验证 streaming chunk | 46 |

---

## 3. P1 支线（间歇性 verify 失败）

### 3.1 症状

偶发 `0th round's prover message is not consistent with the claim`，
失败率约 1/3 轮次，集中在 RMSNorm 节点（N205/N192/N186/N211）。

### 3.2 根因（一句话）

> `ChunkingInfo::max_bit_size` 是**静态估算**（`intermediate_bit_size + FIXED_POINT_SCALE`
> = 12 + 15 = 27），而 `right_shift` 是**数据依赖**的（`NormalisationCache::max_shift`
> 跨调用单调累积）。当 `right_shift + value_chunk_size >= max_bit_size`
> （rs=17、vcs=10、mbs=27 ⇒ 27-17-10 = 0）时 `number_of_zeroing_chunks == 0`，
> `decompose_input` 把 value chunk 之上的位**静默丢弃**，使超出 `[-512,511]`
> 的值发生 **10-bit 二补数回绕**（512 → -512），而 forward 路径 `clamp` 给出 511
> ⇒ witness 与 claim 分叉。

### 3.3 为什么原代码的两层保护同时失效

| 保护 | 位置 | 为何失效 |
|---|---|---|
| **表层 clamp** | `tabletype.rs:129` `input.clamp(-512, 511)` | **分解在前，查表在后**。`decompose_input` 已产出回绕后的 `-512`，clamp 认为它在范围内完全合法 |
| **zero-check 硬报错** | `decomposer.rs` + `ZeroCheck` 表 | `zeroing_chunks` 被算成 0，zero-check 表**根本没参与** |
| **clamping_expression** | `variant.rs:166` | `zeroing_chunks == 0` 时退化为 `Expression::ZERO`（注释写「无需 clamp」） |

### 3.4 为什么测试从未发现

`decomposer.rs` 的 proptest 生成器下界是 `right_shift + value_chunk_size + 16`，
数学上**保证** `zeroing_chunks >= 1`——`zeroing_chunks == 0` 这条路径
**完全未被测试覆盖**。

### 3.5 修复

**核心修复只有 4 行**（每个文件 2 行）：

```rust
// rmsnorm/verify.rs 与 layernorm/verify.rs 的 chunking_info()
let min_for_zeroing_chunk = self.right_shift() + table.table_bit_size() + 1;
let max_bit_size = min_for_zeroing_chunk.max(self.intermediate_bit_size + FIXED_POINT_SCALE);
ChunkingInfo::new(self.right_shift(), table, max_bit_size, 1)
```

与原静态估算取较大者（避免 rs 很小时反而缩小）。修复后：
- 溢出位进入 zeroing chunk（非零）→ signed-zero-check 触发 `prod_selector = 0`
  → `clamping_expression` 输出 511，与 forward 一致
- 健康样本 zeroing chunk 为 0 → `prod_selector = 1`，行为完全不变

**为什么是 `+1` 而不是 `+16`**：`number_of_zeroing_chunks = ceil((mbs - rs - vcs)/16)`，
只要 `mbs > rs + vcs` 就得 1。`+1` 是最小合法值，避免 `offset` 膨胀
（`offset` 含 `2^(mbs-1)`；实测 mb=43 时膨胀到 65537×2^26，行为相同但无谓）。

**防复发断言**（生产路径，无 feature 门控）：

```rust
pub fn decompose_input(&self, input: Vec<Element>) -> Result<ChunkedInput>
```

统计 `remaining_value != 0` 的位置数并 `ensure!` 为零，错误信息带
丢弃位置数、首个违规位置与值、完整 chunking 布局、修复指引。

### 3.6 影响面

| 层 | 状态 |
|---|---|
| **RMSNorm** | ❌ 确认损坏（N205/N192） |
| **LayerNorm** | ❌ 同构缺陷（`rescaled = input.mul(std_dev); zero_mean = rescaled.sub(mean)` 后同样查 requant 表）。gemma-3 未用故未暴露，**已一并修复** |
| Activation / 独立 Requant | ⚠️ 风险较低：`value_chunks` 是可配置字段（设计上允许 >1），而 RMSNorm/LayerNorm 硬编码 `1` |

### 3.7 验收（4 种组合）

| 模型 | 归一化 | 规模 | 节点/chunk | 结果 |
|---|---|---|---|---|
| gemma-3-270m | RMSNorm | s=1024 | 662 节点 / 46 chunk | ✅ e2e v54 PASS，与 v53 完全一致 |
| gemma-3-270m | RMSNorm | s=512 | 1542 节点（4 轮） | ✅ 194 个 rs=17 节点 0 fail 0 drop（修复前 32-39 个同类节点中 2 个失败） |
| **GPT-2** | **LayerNorm** | s=128 | 294 chunk | ✅ 0 错误 / 0 个 zeroing=0 节点 |
| **Llama-2-7b** | **RMSNorm** | s=128 | 482 节点 × 2 阶段 | ✅ rs 覆盖 **17–41**，32 种配置全部满足新公式 |

> Llama-2 的 `right_shift` 高达 41（gemma-3 只有 16–17），修复前这些节点
> **必然** `zeroing_chunks=0` 且极易溢出。

离线验证：2018 个随机样本 + 边界值，`value_chunk` **0 处变化**，
仅 4 个真正溢出的边界值（`raw` 恰为 512）输出由错误变正确。

---

## 4. FPGA 段证明 Demo（M2–M5）

### 4.1 里程碑状态

| 里程碑 | 内容 | 状态 |
|---|---|---|
| **M2** | OP-01 Fr 域算术单元（`fr_mul_mont` / `fr_addsub` / `mul256_pipe`） | ✅ 交付 |
| **M3** | OP-05 eq-加权 MLE 求值 MAC（查表族 82% 算力的主体） | 草案→实现 |
| **M4** | OP-07 sumcheck 轮引擎 + **Rust↔FPGA 文件握手桥** | ✅ **hw_emu 验收通过** |
| **M5** | OP-13 LogUp GKR 分数折叠核 | 草案 |

### 4.2 M4 验收结论（最有价值的一条）

| 项 | 结果 |
|---|---|
| hw_emu · 真实 linking sumcheck 实例完整轮序列逐位一致 | ✅ instance 0（N618, nvars=14, D=4, 4 表 9 单项式）：**14/14 轮 PASS** |
| 混合模式证明可验证 | ✅ 桥吸收 FPGA 轮消息产出的 streaming proof 通过 `verify_streaming` |
| 纯 CPU 路径回归 | ✅ 无桥 bench 全流程 exit 0（含验证） |
| op07 RTL 14 配置回归 | ✅ ALL PASS |

**架构**：`ZKML_FPGA_BRIDGE=<dir>` 环境变量开启。Rust prover 每轮写
`round_<gseq>/{tables/*.bin, sched_*.bin, task.txt}`，`task.txt` 最后 rename
作为原子开始信号；C++ host 轮询 → 下发 → 写 `result_*.bin` + `done.txt`；
Rust 读回并**与 CPU 影子基准逐位比对** → `verdict.txt`，然后才
`transcript.append(FPGA 消息)`。

**K 文档红线**：transcript 吸收 / 挑战采样 / 折叠**必须留在 CPU**。

### 4.3 RTL 现状

```
fpga/rtl/
├── common/         fr_pkg.vh, fr_mul_mont.v, fr_addsub.v, mul256_pipe.v, op06_fixlow_top.v
├── op01_fr_arith/  op01_fr_arith_top.v + tb
├── op05_mle_mac/   op05_mle_mac_dp.v, op05_mle_mac_top.v + tb
├── op07_round/     op07_round_top.v, op07_const.vh + tb
└── op13_fold/      op13_fold_top.v + tb
```

共 25 个 Verilog 源文件 / 10705 行。

---

## 5. 两件基础工作

### 5.1 S1：transcript 连续采样退化（**安全性修复**）

`blake3 1.8.3` 的 `finalize_xof` 每次都从流位置 0 读。若中间没有吸收，
连续调用 `challenge_scalar()` 会返回**同一个值**——RLC 系数全部相同
（退化为 `c·Σ`，批处理绑定余量受损），对角点恒为 `(c,…,c)`。

**修复**：transcript 维持 pending XOF 流——吸收后首采样从位置 0 读
（单采样站点语义不变），**连续采样推进**（互异），再吸收即重置；
prover/verifier 同实现，重放一致。

**回归**：连续 8 采样互异 + 吸收后首采样稳定；`prove_gpt2` 端到端 332s PASS。

> ⚠️ **历史证明不兼容**：此修复改变了挑战派生，旧证明无法再验证。

### 5.2 性能诊断与 chunked MSM

**实测瓶颈分解**（gemma-270m s=512，8 段，`--measure-layerwise`）：

| 算子 | 耗时 | 占比 |
|---|---|---|
| **requant 查表** | 390s | **43.1%** |
| **rms-norm 查表** | 149s | **16.5%** |
| **logits 范围检查** | 130s | **14.4%** |
| softmax 查表 | 73s | 8.1% |
| einsum（矩阵乘 sumcheck） | 72s | 8.0% |

⇒ **查表族合计 82%**，是 FPGA 下沉的绝对主力（OP-07 + OP-13）。

**单段内部分解**（prove_chunk）：`prove_claims` 789s (69%)、
逐节点证明 ~283s (25%)、witness 承诺 29s (3%)、commitment opening 37s (3%)。

**chunked-parallel MSM**（`vendor/dp-crypto-src` patch）：
把 >2^23 求值的多项式按 rayon 线程切分（MSM 对 scalars 线性，分块求和精确）。
不修的话，大词表模型的 logits 行由单线程 MSM 处理——gemma-270m s=512
曾**卡死约 50 分钟**。

---

## 6. 必须遵守的约定（违反会静默错位）

### 6.1 位序（已用探针测试实证，`zkml/src/lib.rs` 留档）

- `DensePolynomial` **变量 0 ↔ 索引 LSB**；`dp_crypto::poly::eq::evals(r)` 的 `r[0] ↔ 索引 bit 0`
- 多维张量 `flat = 行主序`（最高维在前）→ **变量 `[0..log2(末维))` = 末维位**
- 推论：
  - `e_d` 扩展必须用 **d 的二进制编码**且**前置**（占低位端）
  - `split_point` 从尾部按维切（`[h_seg, q_seg, k_seg]`）——正确，别改
  - 阈值比较闭式用**前缀和**（`eval_lt_index_mle`），禁止
    `to_bit_sequence_le`（LSB-first）混 `eval_zeroifier_mle`

### 6.2 unpadded vs padded（α 最重要的教训）

- 非 pow2 轴（SW 的 `q=1023/pad=1024`、`s=1023/pad=1024`）的 **padded 行有非零计算值**
- 任何"截断到 unpadded"的求和/多项式构建都会丢项
- **clamp 上界必须统一用 unpadded**，而**网格 stride 用 padded**
- **行循环必须覆盖到 pad 维度**（padded query 行也要 gather，因为 GKR lookup 会查它们）
- ⚠️ **padded 网格下标不能直接索引 unpadded 张量。**
  `Tensor::data()` 是 unpadded row-major，必须先分解成 `(h, i, j)` 再重算偏移。
  只有当所有轴都是 2 的幂时两者才碰巧相等——**这正是 bug 潜伏 5+ 轮的原因**
- ⚠️ **单测形状必须非 2 的幂 + 多 head**（`q=6/s=5/heads=3`），并做**反向验证**

### 6.3 GKR 子协议

- 独立 transcript（同 dst `b"gather_gkr"` / `b"gather_gkr_sw"`）+ 常量挑战（cc/csc）重放
- prove / self-verify / external-verify **三方**挑战推导必须逐操作一致

### 6.4 P1 类问题的通用教训

> **静态上界 × 数据依赖参数 = 静默失效。**
> 凡是「用静态估算推导动态边界」的地方，都要保证退化分支（这里是 chunk 数 = 0）
> 本身是安全的。此处退化分支不仅有逻辑错误，还把两层保护同时关掉了。
> 根治办法是让退化分支不可能出现（断言），而不是在外层补检查。

---

## 7. 诊断方法论（可复用）

1. **per-node catch_unwind** 定位节点（sumcheck panic 本身不带上下文）
2. **三方对照**：claim.eval vs GKR 数据侧 MLE 求值 vs committed poly 求值 → 判侧别
3. **逐元素 diff**（stride-dk 采样对齐语义）→ 判区域模式
4. **Python 穷举位序组合**仲裁（不信任任何被测代码）
5. **先验证探针自身，再做猎捕**——α 哈希链曾有键空间 bug（`node×16+port` 撞键）
   产生假阳性；诊断采样"前 8 条"曾把真根因藏了 5 轮
6. **推理本跨轮非确定**：同 prompt、同二进制、同模型跑三轮会得到**不同的中间张量**
   （`NormalisationCache::max_shift` 跨轮累积）。任何「A 轮 vs B 轮」的对比结论
   都不可靠，必须先固定轮次、在轮内做 A/B
7. **不要用「环境 A 通过 / 环境 B 失败」下因果结论**，除非确认两边的**数据**也一致

---

## 8. 环境与可执行指令

### 8.1 机器

128 核 CPU / 1TB RAM / 无 GPU / 网络受限（github 可能超时，cargo 走清华镜像）

### 8.2 构建

```bash
# 标准构建（仓库根执行）
cargo build --release -p zkml --bin bench-llm

# 带诊断 feature
cargo build --release -p zkml --features "alpha-debug-shapes p1-debug" --target-dir target-p1c
```

### 8.3 α e2e 验收

```bash
./scripts/check_alpha_e2e.sh v53          # 或 v54
# 期望：✅ PASS —— α e2e 全绿（D1.1 M1 达成）
```

### 8.4 测试

```bash
# 深层递归需大栈
RUST_MIN_STACK=67108864 cargo test --release -p zkml --lib <filter>

# P1 回归（含溢出拒绝断言）
cargo test --release -p zkml -- lookup::operation::decomposer
```

> ⚠️ 全量 lib 测试**不要并行全跑**：285 个测试里有多个重量级证明测试，
> 并行会耗尽内存（实测 RSS 30 GB），表现为大量 FAILED 但零 panic 或长时间无进展。
>
> ⚠️ 已知非代码失败：`test_gather_logup_replay_e2e_kfield` 依赖
> `/tmp/kfield_dump.csv` 外部 fixture，无该文件时必失败（基线即如此）。
> 8 个 model 加载类测试因 `zkml/model_cache` 里的 LFS 占位文件而失败，同样非代码问题。

### 8.5 bench-llm 运行约束

- **必须从 `zkml/` 目录运行**（`model_cache` 相对路径）
- FPGA 桥：`ZKML_FPGA_BRIDGE=<dir>` 开启，未设则纯 CPU 零影响

---

## 9. 代码地图（按重要性）

| 路径 | 作用 |
|---|---|
| `zkml/src/iop/{prover,verifier,streaming}.rs` | 流式证明主循环、chunk 边界 |
| `zkml/src/lookup/operation/` | 查表协议核心：`decomposer.rs`（分块）、`generic_{prove,verify}.rs`、`table.rs` |
| `zkml/src/layers/transformer/gather_rows/prove.rs` | α 最大改动（+2648 行）：SW/Rows gather 的 GKR |
| `zkml/src/layers/transformer/{attention_mask,banded_qk}/` | 角掩码、banded QK |
| `zkml/src/poly_commit/` | PCS：claims batching、RLC、KZG |
| `vendor/dp-crypto-src/` | dp-crypto fork（S1 transcript 修复 + chunked MSM），经 `[patch]` 生效 |
| `fpga/src/lookup/operation/inputs/proving/{fpga_bridge,fpga_dump}.rs` | FPGA 桥（+1451 行） |
| `fpga/rtl/`、`fpga/host/` | Verilog 与 C++ host |

---

## 10. 当前状态与后续

### 10.1 已完成

- ✅ D1.1 M1：banded attention 端到端可证（v53/v54 全绿）
- ✅ P1：根因锁定 + 修复 + 4 种模型验收 + 防复发断言
- ✅ FPGA M2/M4 交付并 hw_emu 验收；M3/M5 RTL 就绪
- ✅ S1 安全性修复（transcript 连续采样退化）
- ✅ 性能瓶颈量化（查表族 82%）与 chunked MSM

### 10.2 后续建议（按优先级）

1. **LayerNorm 上生产验证**：修复目前只经 GPT-2 s=128 验证，未进生产模型
2. **FPGA M5 收尾**：OP-13 LogUp GKR 折叠核从草案转实现
3. **长序列推进**：`run_4k_test.sh` 覆盖 4k/8k/16k，向 32k 目标推进
4. **残余风险**：Activation/独立 Requant 走可配 `value_chunks` 路径，
   风险低于硬编码 `1` 的 RMSNorm/LayerNorm，但未做针对性压测

### 10.3 清理记录（本轮）

- 删除 6 个过期构建目录（`target-p1/-p1b/-alpha` 及其 `zkml/` 副本，-19G）
- 清理 `/tmp` 调试产物（3.2G → 23M）
- 删除历史 e2e 日志 53 个、P1 猎捕日志、43 个 bench csv、`docs/book/` 构建产物
- 修正 `.gitignore`：移除 `*.py` 全局忽略（曾导致 `zkml/tools/` 7 个分析脚本
  从未入库，而 D/F 文档明确引用它们）
- 会话交接文档中的错误假设链（LogUp GKR 非确定、sumcheck 列数不符、padding 缺失、
  列错位、单列污染、"P1 是竞态"）**全部随旧文档删除**；其中仍然有效的观察数据
  与方法论教训已提炼进本文第 6、7 章
- 删除 3 个 P1 调试脚本（`hunt_p1_race.sh`、`hunt_p1_s512.sh`、`p1_offline/recompute.py`）
