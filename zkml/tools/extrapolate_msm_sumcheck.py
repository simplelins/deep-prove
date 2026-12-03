#!/usr/bin/env python3
"""extrapolate_msm_sumcheck.py — 按 D 文档附录 A 的口径, 排布各模型在 给定 (s, chunk) 下,
单次 prove_chunk 需调用的 MSM 次数、sumcheck 实例数, 及每次调用的数据量.

口径 (D 附录 A + 代码):
- A/MSM : batch_commit 每 chunk 调 1 次; 内部 Pippenger 块次数 = ceil(ΣQ_poly / 2^20),
           ΣQ = 域化元素总量 = T_pad. 每块数据 = 2^20 元素 (8 MB i64 / 32 MB Fr).
           chunk 切成 c 份 → 一块 chunk 的 MSM 块 ≈ 全局 T_pad/2^20 ÷ c (近似均摊).
- C/sumcheck: 实例数 = 可证明节点实例 V (查表层节点 d_L+1, einsum 菱形 1~2, embedding 1),
          只由图节点拓扑定、不随 s/c 变; 每 chunk 实例 ≈ V ÷ c (均摊). 每次数据 ≈ 该节点张量 2^n.
- D/合并+打开: 每 chunk 1 次合并 sumcheck + 1 次 KZG 打开 → 共 c 次, 每次数据 ≈ 该 chunk claims 数.

注: GPT-2 的 V/d_L 为仓库实测打点(record_layer_params)值; 其余模型按该架构每层的结构外推并标注.
"""
import math

BYTES = 8
MSM_BLK = 1 << 20          # 2^20 元素/块
GB = 1e9

# 每层/结构的可证明节点实例构成: {label: 每层实例数}。sumcheck 实例 = V(节点)折算。
# GPT-2 实测 (12 层): 98 requant + 12 act + 12 softmax + 12 attention-mask + 24 add + 25 LN + 1 emb
#   Lookup 节点 148 个 (LN25 softmax12 act12 requant98 logits1), 每查表层 = d_L+1 实例。
# einsum-internal (F c1 …) 归并为"每层线性/矩阵"。

# 每模型结构常数 (架构 → 每模型的可证明节点实例 V+lookup 加权)。GPT-2 为实测锚点。
def gpt2_lookup_node_v():
    # 逐 kind 查表层节点数 × (d_L+1)
    rows = [  # (节点数, d_L)
        ("layer-norm",    25, 14),
        ("softmax",       12, 16),
        ("activation",    12, 15),
        ("requant",       98, 15),
        ("logits",         1, 16),
    ]
    return sum(n * (d + 1) for _, n, d in rows)

def gpt2_v():
    # einsum QKV/score/attn_v/fc/proj/out + positional + embedding + add + mask 主 sumcheck(各≈1 实例/节点)
    ein = 73                 # einsum 节点数 (d + score + v + fc x2 + proj + out 等), 每≈1 主 sumcheck
    positional, emb = 1, 1
    add = 24; mask = 12      # add/mask 作为可证明主实例, 各 1 实例近似
    base = ein + positional + emb + add + mask
    return base, gpt2_lookup_node_v()

class Model:
    """架构模型。GPT-2 用 F §4 实测多项式作 MSM 锚(实测打点 61/337/958 块)，其余模型
    用 F §5 通用公式分项 pad 的 T_pad(二次项×p(Hq)、线性项×p(D)) 的全局下界 ceil(T_pad/2^20)
    并标注：逐节点 ceil 更高。
    """
    def __init__(self, name, L, D, Hq, arch):
        self.name, self.L, self.D, self.Hq = name, L, D, Hq
        self.arch = arch
        self.b2 = 3 * L * Hq          # s² 系数 (F §5)
        self.b1 = D * (17 * L + 6)    # 线性系数 (F §5)
        self.pHq = 2 ** math.ceil(math.log2(Hq)) / Hq   # 二次项 pad 系数 p(Hq)
        self.pD  = 2 ** math.ceil(math.log2(D))  / D    # 线性项 pad 系数 p(D)
        # GPT-2: 域化后多项式来自 F §4 实测闭合拟合 (精确成立), 非 §5 简化
        self.gpt2_pad = lambda s: 390145 * s + 576 * s * s
        # GPT-2 逐节点 ceil / 全局 ceil 的校正比: 由三点实测 (59.4M→61, 350.7M→337, 1003.5M→958)
        # 在 s 两端差异消失, 用 log-T_pad 线性插值 m ≈ 1.007 - 0.004·log2(T_pad/2^20)
    def t_un(self, s):  return self.b2 * s * s + self.b1 * s
    def t_pad(self, s):
        if self.arch == "gpt2":
            return self.gpt2_pad(s)
        # 分项 pad: 二次项[Hq,s,s]×p(Hq), 线性项[·,D]×p(D) (F §5 系数说明)
        return int(self.pHq * self.b2 * s * s + self.pD * self.b1 * s)
    def msm_blocks(self, s):
        """全局 Pippenger 块次数 ≈ ceil(T_pad/2^20)[GPT-2] / ceil(§5 分项pad T_pad/2^20)[其余]。
        真值 = 逐节点 Σceil(pad_elems/2^20) ≥ 全局值, 差异 s→大 趋 0
        (GPT-2 实测: s=128 高 7%, 1024 起已无差异)。"""
        T = self.t_pad(s)
        return T // MSM_BLK + bool(T % MSM_BLK)
    def sumcheck_v(self):
        # 每模型可证明节点实例 V (与 s/c 无关); GPT-2 实测, 其余结构外推
        if self.arch == "gpt2":
            ein_part, lookup_part = gpt2_v()
            return ein_part + lookup_part, f"实测(259 节点/466 表)"
        # 其它: 每层 = N_lookup*d_L+1(查表) + N_matrix(线性主 sumcheck). RMS/SiLU 型无 requant.
        layers = self.L
        per_layer_lookup, per_layer_matrix = {
            "llama":   (0, 9),   # RMSNorm(1)+SiLU(1)+rotary(0)+多头线性(7)≈9 主/层; 无 requant
            "qwen":    (0, 9),
            "gemma":   (0, 7),   # RMSNorm(1)+GeLU(1)+rotary(0)+分组线性(5)≈7; sliding→s2 已由 F 吸收
            "gptlike": (2, 9),
        }.get(self.arch, (2, 9))
        nl = per_layer_lookup * (30 + 1) / 30 * layers  # 近似: 每查表层≈31 实例(30轮+链接),按层摊
        return int(layers * per_layer_matrix) + int(nl), \
               f"外推(每层矩阵≈{per_layer_matrix}, 查表≈{per_layer_lookup}, d_L≈30 示意)"

MODELS = [
    Model("GPT-2",       12,  768, 12, "gpt2"),
    Model("Llama-2-7b",  32, 4096, 32, "llama"),
    Model("Llama-2-13b", 40, 5120, 40, "llama"),
    Model("Llama-3.2-1B",16, 2048, 32, "llama"),
    Model("Gemma-3-1B",  26, 1152,  4, "gemma"),
    Model("Qwen2-1.5B",  28, 1536, 12, "qwen"),
]

CS = [1, 3, 8]           # chunk 数
S = [128, 512, 1024, 4096, 8192, 16384, 32768]   # 与 F §7.4 六档对齐 (128/512 校准 + 4k-32k)

def div_ceil(a, b):  return (a + b - 1) // b

# ---- 每模型: V ----
print("== 可证明节点实例 V (s/c 无关) ==")
for m in MODELS:
    v, tag = m.sumcheck_v()
    print(f"  {m.name:<12} V(sumcheck 实例)≈{v:>6}   [{tag}]")

print()
print("== 全局 MSM 块次数 = Σ(域化元素)/2^20; batch_commit 每 chunk 调 1 次, 共 c 次; 每块数据恒定 2^20 元素 = 8MB i64/32MB Fr ==")
print("== (GPT-2 锚 F §4 实测多项式; 其余 = F §5 分项pad 通用公式, 逐节点 ceil 更高) ==")
hdr = f"{'model':<12}" + "".join(f" | s={s}".ljust(16) for s in S)
print(hdr); print("-" * len(hdr))
for m in MODELS:
    cells = [f"{m.msm_blocks(s):>8,}" for s in S]
    print(f"{m.name:<12}" + "".join(f" | {c:>14}" for c in cells))

print()
print("== 每 chunk(c=1/3/8) 均摊: MSM 块数(上/中行) + sumcheck 实例数(下行), 覆盖所有 s ==")
for m in MODELS:
    v, tag = m.sumcheck_v()
    for s in S:
        blk = m.msm_blocks(s)
        row_m = [div_ceil(blk, c) for c in CS]
        row_v = [div_ceil(v, c) for c in CS]
        print(f"  {m.name:<12} s={s:<5} MSM块/chunk(c1/3/8): {row_m}   sumcheck实例/chunk: {row_v}")
    print()

print()
print("== 每次调用的数据量 ==")
print("  A/MSM 每块: 2^20 元素 = 8 MB i64 / 32 MB Fr (g1_power 预置见 F §6.1)")
print("  C/sumcheck 每实例: 该节点张量 2^n (score 的 s² 主导; 查表层 d_L~30 轮轮多项式每条 2^n)")
print("  D/合并+KZG: 每 chunk 1 次, 数据 ≈ 该 chunk 全部 claim 数, 受 chunk 内节点数定, 随 V/c")
