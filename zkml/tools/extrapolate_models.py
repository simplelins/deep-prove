#!/usr/bin/env python3
"""extrapolate_models.py — 用 F 文档 §5 通用公式 + GPT-2 实测校准的耗时基准,
按 config.json 维度外推各模型随序列长 s 的 trace 数据量与四阶段耗时.

口径 (见 docs/zkml_bootcamp/F_trace存储量核算.md §5):
  T_un(s) ≈ [3·L·Hq·s²] (注意力 s²) + [D·(17·L+6)·s] (线性)   元素 (i64, 8B)
  T_pad(s) = p(Hq)·[3·L·Hq·s²] + p(D)·[D·(17·L+6)·s]  分项 pad 到下一个 2 的幂,
  p(n) = 2^⌈log₂n⌉/n (F §4 系数说明; 该维已是 2 的幂 → p=1.0 不 pad).
  GPT-2 不用通用公式, 直接锚 F §4 实测多项式 390145·s+576·s² (即域化后元素量, 精确).
耗时基准: GPT-2 实测 prove_full 对 T_pad(GB) 做幂律拟合 (秒 = a·GB^b),
反映规模效应(并行/摊销); A/C/D 各段占比套用 GPT-2 实测同一分块比例. 外推量级仅供参考.
"""
import math

BYTES = 8


def pad_factor(n):
    """p(n) = 2^⌈log₂n⌉/n — 该维 pad 到下一个 2 的幂的增量系数 (F §4)。已是 2 的幂 → 1.0。"""
    return 2 ** math.ceil(math.log2(n)) / n


def t_pad(name, m, b2, b1, s):
    """T_pad(s) 元素量: 二次项[Hq,s,s]×p(Hq) + 线性项[·,D]×p(D)。
    GPT-2 锚 F §4 实测多项式(即为域化后), 不用通用公式。"""
    if name == "GPT-2":
        return 390145 * s + 576 * s * s
    return pad_factor(m["Hq"]) * b2 * s * s + pad_factor(m["D"]) * b1 * s

# ---- 维度清单 ----
# 仓库内 config.json 实测维度 (L/D/Hq = num_hidden_layers/hidden_size/num_attention_heads)
REPO = {
    "GPT-2":        {"L": 12, "D": 768,  "Hq": 12, "src": "repo:model_cache/openai-community/gpt2"},
    "Llama-2-7b":   {"L": 32, "D": 4096, "Hq": 32, "src": "repo:model_cache/meta-llama/Llama-2-7b-hf"},
    "Llama-2-13b":  {"L": 40, "D": 5120, "Hq": 40, "src": "repo:model_cache/meta-llama/Llama-2-13b-hf"},
    "Llama-3.2-1B": {"L": 16, "D": 2048, "Hq": 32, "src": "repo:model_cache/LLM-Research/Llama-3.2-1B"},
    "Gemma-3-1B":   {"L": 26, "D": 1152, "Hq": 4,  "src": "repo:model_cache/google/gemma-3-1b-it"},
}
# Qwen2-1.5B: 仓库内无 config.json, 取公开标准结构参数, 明确非仓库来源
EXT = {
    "Qwen2-1.5B":   {"L": 28, "D": 1536, "Hq": 12, "src": "EXTERNAL(公开标准, 仓库无 config)"},
}
MODELS = {}
MODELS.update(REPO)
MODELS.update(EXT)

SRANGE = [128, 512, 1024, 2048, 4096, 8192, 16384, 32768]

# GPT-2 实测: (T_pad GB, prove_full 秒)
GPT2_FIT = [(0.475, 160.9), (2.806, 382.8), (8.028, 805.4)]


def fit_pow(pts):
    """秒 = a·GB^b 对数线性最小二乘"""
    sx = sum(math.log(gb) for gb, _ in pts)
    sy = sum(math.log(sec) for _, sec in pts)
    sxx = sum(math.log(gb) ** 2 for gb, _ in pts)
    sxy = sum(math.log(gb) * math.log(sec) for gb, sec in pts)
    n = len(pts)
    b = (n * sxy - sx * sy) / (n * sxx - sx * sx)
    a = math.exp((sy - b * sx) / n)
    return a, b


A, B = fit_pow(GPT2_FIT)

# GPT-2 实测四段占比 (s=1024): A/MSM 2.1%, C/sumcheck 84.6%, D/KZG 8.8%
SHARE = {"A": 0.021, "C": 0.846, "D": 0.088}


def curve(m):
    L, D, Hq = m["L"], m["D"], m["Hq"]
    return 3 * L * Hq, D * (17 * L + 6)


def secs(gb):
    return A * gb ** B


print("耗时基准(GPT-2 实测拟合): prove_full(秒) ~= a*T_pad_GB^b, a=%.6f b=%.3f" % (A, B))
print("  (回代: 实测 s=128/512/1024 = 160.9/382.8/805.4 s, 拟合 = %.0f/%.0f/%.0f s)"
      % (secs(0.475), secs(2.806), secs(8.028)))
print()

# ---- 表1: 各模型 T_un 系数 ----
print("== 表1 通用公式系数 | T_un(s) = b2*s^2 + b1*s  元素(i64) ==")
print("%-14s %4s %6s %4s | %10s | %11s" % ("model", "L", "D", "Hq", "b2=3L*Hq", "b1=D(17L+6)"))
print("-" * 55)
for name, m in MODELS.items():
    b2, b1 = curve(m)
    print("%-14s %4s %6s %4s | %10s | %11s" % (name, m["L"], m["D"], m["Hq"], format(b2, ","), format(b1, ",")))

# ---- 表2: 各模型随 s 的 T_un / T_pad ----
print()
print("== 表2 trace 数据量 MB (i64, *8B) | 左=T_un(存储) 右=T_pad(域化后,分项 pad) ==")
hdr = "%-14s" % "model" + "".join(" | %-17s" % ("s=%d  T_un/T_pad" % s) for s in SRANGE)
print(hdr)
print("-" * len(hdr))
for name, m in MODELS.items():
    b2, b1 = curve(m)
    cells = []
    for s in SRANGE:
        tun = b2 * s * s + b1 * s
        tpad = int(t_pad(name, m, b2, b1, s))
        cells.append("%7.1f/%7.1f" % (tun * BYTES / 1e6, tpad * BYTES / 1e6))
    print("%-14s" % name + "".join(" | %-17s" % c for c in cells))

# ---- 表3: 各模型端到端 + 四阶段耗时 ----
print()
print("== 表3 四阶段推测耗时 | end2end=a*T_pad^b; A/C/D 占比按 GPT-2 口径 2.1/84.6/8.8% ==")
share_a, share_c, share_d = SHARE["A"], SHARE["C"], SHARE["D"]
for name, m in MODELS.items():
    b2, b1 = curve(m)
    print()
    print("  ### %s  [%s]  L=%s D=%s Hq=%s" % (name, m["src"], m["L"], m["D"], m["Hq"]))
    for s in SRANGE:
        tun = b2 * s * s + b1 * s
        gb = t_pad(name, m, b2, b1, s) * BYTES / 1e9
        pf = secs(gb)
        print("    s=%-4d T_un=%8.1fMB T_pad=%8.2fGB | end2end~=%8.1fs  "
              "(A:MSM~=%6.1fs | C:sumcheck~=%8.1fs | D:KZG~=%6.1fs)"
              % (s, tun * BYTES / 1e6, gb, pf, pf * share_a, pf * share_c, pf * share_d))

print()
print("注: Qwen2-1.5B 维度非仓库 config 来源; 耗时外推仅量级参考, 精度取决于 sumcheck 轮数与并行度.")
