#!/usr/bin/env python3
"""calibrate_prove_model.py — 用 gpt2_128/512/1024 三段实测，核验文档 D 的
"段间数据量 & 段内耗时"评估公式。

核验对象（均来自文档 D 附录 A 及 §0.3）：
  [1] trace 数据量公式  Q(s) = α·s + β·s²   (GPT-2: α=1.29MB, β=2.3KB, i64/8B)
  [2] "耗时 ∝ 数据量" 的隐含假设是否成立
  [3] 各段/各算子类 sumcheck 耗时随 s 的增长形态（线性 / s² 主导 / 次线性）

数据来源：extract_prove_timing.py 对三个日志的还原（s=128/512/1024，GPT-2 124M）。
口径：见 D_prove算法全流程详解.md 附录 F —— Node-level 主循环=段B播种+段C sumcheck 同体，主段时间取
其内 proving layer 差分的 sumcheck 总和；段D=Generate proof；段A=witness commitments。
（段编号采用四段逻辑 A/B/C/D，见文档 I）
"""
import math

# ---- GPT-2 实测每段/每算子类耗时（秒）----
S = {
 128: dict(G=4.05,  summ=122.19, gen67=25.01, glob=160.33,
           softmax=10.56, mask=1.15, einsum=27.12, requant=52.24,
           gelu=12.93, ln=11.28, logits=6.25, add=0.636),
 512: dict(G=15.24, summ=317.04, gen67=40.62, glob=384.13,
           softmax=63.16, mask=11.77, einsum=40.38, requant=113.68,
           gelu=38.94, ln=23.70, logits=23.08, add=2.20),
 1024:dict(G=33.53, summ=662.77, gen67=73.82, glob=786.61,
           softmax=214.50, mask=47.92, einsum=64.29, requant=181.47,
           gelu=67.81, ln=37.35, logits=44.53, add=4.57),
}
order = [128, 512, 1024]

# 段名 → (列为哪些 key 的展示)   段 ④⑤⑥⑦ 已按"四段逻辑"改标 A/B/C/D（见 D_prove算法全流程详解.md 附录 F）
SECTIONS = [
    ("A witness承诺(MSM)", "G"),
    ("C sumcheck总和", "summ"),
    ("D Generate proof", "gen67"),
    ("Global 全程", "glob"),
    ("  └Softmax", "softmax"),
    ("  └CasualMask", "mask"),
    ("  └EinSum(矩阵乘)", "einsum"),
    ("  └Requant(重量化)", "requant"),
    ("  └GeLU", "gelu"),
    ("  └LayerNorm", "ln"),
    ("  └Logits(输出)", "logits"),
    ("  └Add(残差)", "add"),
]


def verdict(ratio):
    """按 128->1024 增长倍数 定性判定增长形态 (s倍率=8, s²倍率=64)。"""
    if ratio >= 15:
        return "s²主导(注意力二次项)"
    if ratio >= 6:
        return "~s 近线性"
    if ratio >= 3:
        return "次线性(定权重分量大)"
    return "近常数(固定开销大)"


def main():
    print("== 段内耗时 随 s 的实测增长 (128→1024; s倍率=8, s²倍率=64) ==")
    print(f"{'段/算子类':<20}{'s=128':>9}{'s=512':>10}{'s=1024':>10}{'倍数':>8}  判读")
    for name, key in SECTIONS:
        v = [S[o][key] for o in order]
        ratio = v[2] / v[0]
        print(f"{name:<20}{v[0]:>9.2f}{v[1]:>10.2f}{v[2]:>10.2f}{ratio:>7.2f}  {verdict(ratio)}")

    print("\n== [1] trace 数据量公式核验  Q(s)=α·s+β·s²  (GPT-2 α=1.29MB,β=2.3KB,i64) ==")
    alpha, beta = 1.29, 0.0023
    q = {o: alpha * o + beta * o * o for o in order}
    for o in order:
        lin = alpha * o; quad = beta * o * o
        print(f"  s={o:<5} Q={q[o]:>7.1f}MB  (线性项{lin:>7.1f} 二次项{quad:>7.1f} 二次占比{quad/q[o]*100:>3.0f}%)")
    print("  文档表对照: Q(512)=1.236GB≈1.3GB✓,  Q(1024)=3.647GB≈3.7GB✓  → 数据量公式自洽成立")
    print(f"  Q(1024)/Q(128) = {q[1024]/q[128]:.1f}x")

    print("\n== [2] 关键矛盾: 数据量 vs 耗时 ==")
    dq = q[1024] / q[128]
    dt = S[1024]['glob'] / S[128]['glob']
    print(f"  trace数据量 Q:  {dq:.1f}x")
    print(f"  实测 Global耗时: {dt:.1f}x")
    print(f"  →『时间∝数据量』**: 商={dq/dt:.2f}，不成立。见 §结论。")
    print("   (线性项Q_lin: 128->1024 为 %dx;  二次项Q_quad 为 %dx)"
          % (alpha*1024/(alpha*128), beta*1024**2/(beta*128**2)))

    print("\n== [3] 二次拟合 Global=a·s+b·s², 检验 s² 是否主导耗时 ==")
    # 纯解析最小二乘解 [s, s²] 列; b<0 即 s² 不主导
    s1, s2 = order[0], order[2]
    t1, t2 = S[s1]['glob'], S[s2]['glob']
    # 用两端点解出 a、b（b 为 s² 系数，正=超二次，负=亚二次）
    A1, A2 = s1, s2
    B1, B2 = s1 * s1, s2 * s2
    denom = A1 * B2 - A2 * B1
    a = (t1 * B2 - t2 * B1) / denom
    b = (A1 * t2 - A2 * t1) / denom
    print(f"  端点解: a(线性)={a:.3f}, b(s²系数)={b:.6f}  → b{'<' if b < 0 else '>'}0 "
          "说明耗时非 s² 主导(亚二次/下凸)")
    print(f"  @s=1024: 线性项 {a*s2:.1f}s, 二次项 {b*s2*s2:.1f}s(若b<0则该项在拉低)")
    # 幂律 Global ∝ s^p，用两端点（s 129 vs 1024，8x）估 p
    p = math.log(t2 / t1) / math.log(s2 / s1)
    print(f"  幂律端点估 Global ∝ s^{p:.2f}   (s=8x -> 时长 {t2/t1:.1f}x → ^1=8x, ^2=64x)")
    # 中点点检验下凸性
    mid_s = order[1]
    mid_t = S[mid_s]['glob']
    mid_pred = a * mid_s + b * mid_s * mid_s
    print(f"  中点点 s=512 实测 {mid_t:.1f}s vs 二次拟合 {mid_pred:.1f}s"
          + (" (凸上) " if mid_t < mid_pred else " (凸下/凹) "))

    print("\n== 命中文档规律的实证 ==")
    print("  · 段⑤ sumcheck: 128→1024 增长 %.1fx (s-近线, Softmax/Mask 格外 s²)"
          % (S[1024]['summ'] / S[128]['summ']))
    print("  · 段③ MSM: 增长 %.1fx ≈ 线性项Q_lin倍数 %.1fx → ③ 只吃 trace 线性项(lookup witness 是 length-s 张量, 非 score s²)"
          % (S[1024]['G'] / S[128]['G'], alpha * 1024 / (alpha * 128)))
    print("  · Softmax: %.1fx, Mask: %.1fx → 注意力二次项 s² 实证, 长上下文主增长点"
          % (S[1024]['softmax'] / S[128]['softmax'], S[1024]['mask'] / S[128]['mask']))
    print("  · EinSum: %.1fx → 被 s-固定的权重维主导, 远低于 s²"
          % (S[1024]['einsum'] / S[128]['einsum']))

    print("\n== 结论（见 D_prove算法全流程详解.md 附录 F 核对表）==")
    print("  [1] trace数据量公式 ✅ 成立 (α·s+β·s², 与文档表自洽)")
    print("  [2] 『time∝数据量』❌ 不成立: 数据 18.4x vs 耗时 4.9x")
    print("  [3] 耗时增长主因是『节点同构×(可证明张量膨胀)』, 非总字节数:")
    print("       A 吃线性项(s尺寸张量), C 吃混合(attention s² + 权重固定), D 吃 claim/固定SRS(次线性)")


if __name__ == '__main__':
    main()
