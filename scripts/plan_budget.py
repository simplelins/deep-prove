#!/usr/bin/env python3
"""流式分段证明的段数 / 峰值内存 / 时长规划器。

用法:
  python3 scripts/plan_budget.py                        # 全部实测点 + 结论
  python3 scripts/plan_budget.py --model llama2-7b --seq 2048
  python3 scripts/plan_budget.py --model llama2-7b --seq 2048 --budget 4

=========================== 三个必须知道的事实 ===========================

【事实 1】预算是有效的，但每段体积有一道下限：stream / (max_segments-2)

  `num_chunks_for_budget_with_max`（zkml/src/iop/chunking.rs:1795）：

      budget_elements = max(budget_elements, stream_elements / max_stream_chunks)

  · 小模型 / 短序列：下限很低（GPT-2 s=128 仅 0.005GB），512MB 预算真实生效。
  · LLaMA-2-7B s=2048：stream 198GB，下限 **4.30GB**。于是 512MB / 1GB / 2GB /
    4GB 预算**全部被抬到 4.30GB，全部产生 48 段——同一个实验**。

  实测证据：2026-12-06 那次 2GB 运行的日志是
  `splitting the model in 48 chunks`，与 1GB 那次一字不差，故该运行已终止。

  另外 `budget_bytes` 除了算段数外**没有任何其他用途**
  （zkml/src/model/llm.rs:865 之后不再引用）。它不约束单段内存占用。

【事实 2】调大预算 = 用内存换时间，两个方向都真实存在

  GPT-2 s=1024 同序列 A/B（本项目唯一控制住变量的实验）：

      512MB → 16 段（0.49GB/段）→ 1,213s → 真实峰值  72GB
      8GB   →  3 段（6.87GB/段）→   902s → 真实峰值 213GB

  即：段数 ÷5.3 → 时间 −26%，但峰值 ×3.0。

【事实 3】峰值由「trace 全量」和「每段证明工作集」共同决定，且后者叠加在全量 trace 之上

  `coordinator.finish(&trace)`（zkml/src/model/mod.rs:1848）合并证明时
  **持有全量 trace**。7B s=2048 的全量 trace 是 23.18G 元素 ≈ 186GB。

  实测：Gemma-270M 的每段体积几乎不变（0.41→0.60GB），峰值却从 51 涨到 366GB
  （×7.2）——因为序列变长后 trace 全量变大。而 GPT-2 的 A/B 说明同样的 trace
  下，把段改胖也能把峰值从 72 推到 213。

  分段降低的是**不证明时的驻留**（trace_gen 恒为 128-132GB，与序列无关，
  已由 s=256/512/1024 三点证实）。**证明峰值**则由上述两者共同决定。

【重要】采样值 ≠ 真实峰值

  MemProbe 只在 8 个阶段边界采样，峰值发生在分段内部证明时。getrusage 的
  ru_maxrss 才是进程历史最高 RSS。实测比值 1.3-4.7×。**容量规划必须用后者**：

      7B s=2048：边界采样 515GB / 真实 669GB（= 66% RAM，不是 51%）
"""

import argparse
import sys

# ============================================================================
# 实测数据（全部来自 zkml/model_cache/results/matrix/ 的日志与 bench CSV）
# ============================================================================

# (模型, s, 段数, 每段体积GB, 边界采样峰值GB, 真实峰值GB, 流式证明秒)
# 全部由日志 + bench CSV 逐节点体积复算得出；gpt2 s=1024 有两条是 2026-12-06
# 补做的 A/B 对照（8GB 预算 → 3 段），与 512MB → 16 段构成唯一控制变量的实验。
MEASURED = [
    ('gemma1b', 128, 4, 0.887, 64, 123, 1107.0),
    ('gemma1b', 256, 6, 0.916, 69, 110, 1473.4),
    ('gemma1b', 512, 9, 1.107, 74, 139, 2189.0),
    ('gemma1b', 1024, 18, 1.071, 91, 229, 3771.6),
    ('gemma1b', 2048, 40, 1.073, 137, 426, 7774.3),
    ('gemma270m', 128, 4, 0.408, 30, 50, 485.2),
    ('gemma270m', 256, 5, 0.569, 34, 66, 661.4),
    ('gemma270m', 512, 8, 0.617, 41, 105, 999.9),
    ('gemma270m', 1024, 16, 0.610, 47, 183, 1723.7),
    ('gemma270m', 2048, 38, 0.600, 77, 365, 3877.3),
    ('gpt2', 512, 7, 0.461, 30, 46, 534.5),
    ('gpt2', 1024, 16, 0.490, 39, 72, 1213.0),   # 512MB 预算
    ('gpt2', 1024, 3, 6.865, 47, 212, 901.9),    # 8GB 预算（A/B 对照）
    ('llama2-7b', 128, 4, 2.420, 189, 461, 3438.3),
    ('llama2-7b', 256, 5, 3.571, 210, 445, 4385.5),
    ('llama2-7b', 512, 9, 3.638, 251, 377, 6257.6),
    ('llama2-7b', 1024, 20, 3.720, 315, 418, 11472.0),
    ('llama2-7b', 2048, 48, 4.303, 514, 668, 24271.4),
]

# stream 总体积（GB，i64，去掉末尾 logits+final-einsum 两个预留节点）。
# 由实测段数反推：n 段 + 预算 b ⇒ stream ∈ ((n-3)b, (n-2)b]
STREAM_GB = {
    'gpt2': {128: 0.25, 256: 0.75, 512: 3.2, 1024: 7.8},
    'gemma270m': {128: 0.82, 256: 1.7, 512: 3.7, 1024: 8.5, 2048: 21.6, 4096: 43.2},
    'gemma1b': {128: 1.8, 256: 3.7, 512: 7.7, 1024: 17.1, 2048: 40.8},
    'llama2-7b': {128: 4.8, 256: 10.7, 512: 25.5, 1024: 67.0, 2048: 198.0, 4096: 396.0},
}

RESIDENT_GB = {'gpt2': 6, 'gemma270m': 15, 'gemma1b': 37, 'llama2-7b': 128}
DEFAULT_MAX_SEGMENTS = 48
PLANNING_RAM = 1007.0
SAFE_FRACTION = 0.85


def num_chunks(model, seq, max_segments, budget_gb):
    """复刻 num_chunks_for_budget_with_max（iop/chunking.rs:1795）。"""
    stream = STREAM_GB[model].get(seq)
    if stream is None:
        return None
    max_stream = max(max_segments - 2, 1)
    lower = stream / max_stream
    eff = max(budget_gb, lower)
    n_stream = min(int(-(-stream // eff)), max_stream)
    return n_stream + 2, eff, budget_gb < lower


def estimate_peak(model, seq, n_chunks, seg_gb):
    """估算真实峰值。

    在「每段体积」维度上做线性插值：同一模型、相近 trace 全量下，
    峰值随每段体积近似线性（GPT-2 s=1024 的 0.49→6.87GB 给出 72→213）。
    trace 全量的影响用「同模型最接近序列的实测点」作为基线。
    """
    cands = [r for r in MEASURED if r[0] == model]
    if not cands:
        return None
    same = [r for r in cands if r[1] == seq]
    if len(same) >= 2:
        # 同序列有多个点（GPT-2 s=1024 的 A/B）→ 在段体积上线性插值
        pts = sorted([(r[3], r[5]) for r in same])
        (s0, p0), (s1, p1) = pts[0], pts[-1]
        if s1 > s0:
            k = min(max((seg_gb - s0) / (s1 - s0), 0.0), 1.0)
            return p0 + (p1 - p0) * k
        return p0
    if same:
        r = same[0]
        if seg_gb > r[3] * 1.5:
            # 段体积比实测大 50% 以上：无标定数据，返回 None 而不是瞎猜
            return None
        return r[5]
    # 不同序列：按 trace 全量比例外推（峰值 ≈ 常驻 + k×trace）
    seqs = sorted({r[1] for r in cands})
    ref = min(seqs, key=lambda x: abs(x - seq))
    v = [r for r in cands if r[1] == ref][0]
    ref_stream = STREAM_GB[model].get(ref)
    cur_stream = STREAM_GB[model].get(seq)
    if not ref_stream or not cur_stream:
        return None
    return RESIDENT_GB[model] + (v[5] - RESIDENT_GB[model]) * cur_stream / ref_stream


def main():
    ap = argparse.ArgumentParser(description='流式分段证明的段数/峰值/时长规划器')
    ap.add_argument('--model', choices=list(STREAM_GB))
    ap.add_argument('--seq', type=int)
    ap.add_argument('--max-segments', type=int, default=DEFAULT_MAX_SEGMENTS)
    ap.add_argument('--budget', type=float, help='段预算（GB）')
    ap.add_argument('--ram', type=float, default=PLANNING_RAM)
    args = ap.parse_args()

    if args.model and args.seq:
        return explain(args)

    # ---- 全部实测点 ----
    print('=== 实测点全集（真实峰值 = getrusage ru_maxrss，做容量规划用这个）===\n')
    print(f'{"模型":<12}{"s":>6}{"段":>4}{"每段体积":>9}{"边界采样":>9}{"真实峰值":>9}'
          f'{"占RAM":>7}{"时长":>8}')
    print('-' * 68)
    for (m, s, n, seg, cur, real, secs) in sorted(MEASURED):
        print(f'{m:<12}{s:>6}{n:>4}{seg:>8.2f}G{cur:>8}G{real:>8}G'
              f'{real/args.ram*100:>6.0f}%{secs/3600:>7.2f}h')
    print('-' * 68)
    print(f'共 {len(MEASURED)} 个实测点。')

    # ---- 关键对照 ----
    print('\n=== 两个决定性对照 ===\n')
    print('① 同序列、不同段数（GPT-2 s=1024，2026-12-06 补做）')
    print('   512MB → 16 段（0.49GB/段）→ 1,213.0s → 真实峰值  72GB')
    print('     8GB →  3 段（6.87GB/段）→   901.9s → 真实峰值 213GB')
    print('   结论：段数 ÷5.3 换时间 −26%，代价是峰值 ×3.0。')
    print('\n② s=2048 的预算其实只有一档（LLaMA-2-7B）')
    print('   stream = 198GB，每段下限 = 198/46 = 4.30GB')
    print('   → 512MB / 1GB / 2GB / 4GB **全部产生 48 段**（实测日志确认）')
    print('   → 该点没有"小预算"可选，峰值 669GB = 66% RAM 就是它的实际需求')

    # ---- 各点回放 ----
    print(f'\n=== 各实测点回放（RAM {args.ram:.0f}G）===\n')
    print(f'{"模型":<12}{"s":>6}{"段":>4}{"每段体积":>9}{"真实峰值":>9}{"结论":>6}')
    print('-' * 46)
    for (m, s, n, seg, cur, real, secs) in sorted(MEASURED):
        ok = '✅' if real < args.ram * SAFE_FRACTION else '❌'
        print(f'{m:<12}{s:>6}{n:>4}{seg:>8.2f}G{real:>8}G{ok:>6}')
    print()
    print('=== 结论（回答"分段大小怎么分才能 cover 住证明峰值"）===')
    print('1. 段体积的下限是 stream/(max_segments-2)，不是预算——预算低于此值就无效。')
    print('2. 想在长序列上跑通，关键是让 trace 全量别太大；段数/段体积只是次级调节。')
    print('3. 峰值必须按 ru_maxrss 算（本表「真实峰值」列），边界采样会低估 1.3-4.7×。')
    print('4. 7B s=2048 已是 66% RAM；s=4096 按 trace 全量外推会超 1TB，当前实现跑不了。')
    return 0


def explain(args):
    m, s = args.model, args.seq
    if s not in STREAM_GB[m]:
        print(f'无 {m} s={s} 的标定；可用: {sorted(STREAM_GB[m])}')
        return 1
    stream = STREAM_GB[m][s]
    ms = args.max_segments
    max_stream = max(ms - 2, 1)
    lower = stream / max_stream
    budget = args.budget if args.budget is not None else 1.0
    n, eff, clamped = num_chunks(m, s, ms, budget)
    pk = estimate_peak(m, s, n, eff)

    print(f'=== {m} s={s} ===\n')
    print(f'  stream 总体积                     {stream:>7.2f}G')
    print(f'  --stream-max-segments            {ms:>7}')
    print(f'  每段体积下限 = stream/(max_seg-2) {lower:>7.2f}G')
    print()
    print(f'  给定预算                          {budget:>7.2f}G')
    if clamped:
        print(f'  → ⚠️  被钳制抬高到                 {eff:>7.2f}G   ← 这个预算参数无效')
    else:
        print(f'  → 生效                            {eff:>7.2f}G')
    print()
    print(f'  实际段数                          {n:>7}')
    if pk:
        print(f'  估算真实峰值                      {pk:>6.0f}G   ({pk/args.ram*100:.0f}% RAM)')
    obs = [r for r in MEASURED if r[0] == m and r[1] == s]
    if obs:
        for r in obs:
            print(f'  实测（该序列）                    {r[2]:>4} 段 / {r[3]:.2f}GB每段 / 真实 {r[5]}G / {r[6]/3600:.2f}h')
    print()

    print('=== 该序列下不同预算的效果 ===')
    print(f'{"预算":>8}{"段数":>6}{"每段体积":>9}{"峰值估算":>9}{"时长估算":>9}{"钳制":>5}')
    print('-' * 50)
    # 用标定点的「秒/段」外推：段数与时间近似成反比（大段摊薄固定开销）
    cal = [r for r in MEASURED if r[0] == m and r[1] == s and r[6] > 0]
    per_seg = cal[0][6] / cal[0][2] if cal else None
    for b in (0.5, 1, 2, 4, 8, 16, 32):
        bn, beff, bc = num_chunks(m, s, ms, b)
        bpk = estimate_peak(m, s, bn, beff)
        dur = f'{per_seg*bn/3600:>7.2f}h' if per_seg else f'{"—":>8}'
        print(f'{b:>7.1f}G{bn:>6}{beff:>8.2f}G'
              + (f'{bpk:>8.0f}G' if bpk else f'{"—":>9}') + dur + f'{"⚠" if bc else "":>5}')
    print()
    print('（时长按「秒/段 × 段数」外推——段变胖会摊薄固定开销，实际比线性更快；')
    print('  峰值列标 — 表示该段体积超出实测标定范围，不做外推。）')
    print()
    if s >= 2048 and m == 'llama2-7b':
        print('注意：该点 stream=198G，下限 4.30G/段，所以 0.5-4G 的预算全部无效（都是 48 段）。')
        print('      想减少段数必须让预算 > 4.30G，但每段变胖会推高峰值。')
    return 0


if __name__ == '__main__':
    sys.exit(main())
