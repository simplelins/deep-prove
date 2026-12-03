#!/usr/bin/env python3
"""extract_prove_timing.py — 从 zkml bench-llm 运行日志中提取 prove 关键耗时。

依据文档 D《prove 算法全流程详解》①~⑧ 分段口径，把日志中两类带注释的日志行还原成
"段级耗时" 与 "算子级耗时"：

  [A] 段级 milestone（日志里形如 "== XXX metrics elapsed=<dur>s/ms ==" 的行）:
      - Witness poly commitments generation   → 段③ witness 批量承诺
      - Witness context metrics               → 段②③ 域化+承诺（上下文整体）
      - Challenge storage metrics             → 段④ 挑战存储
      - Claims generation metrics             → 段④ claims 生成
      - Lookup Table claims generation        → 段⑤ 查表层(LogUp) claims
      - Generate proof metrics                → 段⑥⑦ 合并 sumcheck+RLC+KZG
      - Global metrics                        → 全程 ①~⑧ 总耗时

  [B] 算子级 proving layer（日志里形如 "proving layer \"<operator>\"" 的连续行）:
      每两个相邻层之间的时间差 ≈ 该节点的 sumcheck(段⑤) 耗时。
      按算子类别归并（EinSum/Requant/Softmax/LayerNorm/GeLU/Add/CasualMask/Argmax）

用法:
    python3 extract_prove_timing.py zkml/gpt2_512.log zkml/gpt2_1024.log

输出: 每个日志文件的 段级里程碑表 + 算子级聚合表（计数/耗时/占比/最长单次）。
"""
import re
import sys
from collections import defaultdict, OrderedDict
from datetime import datetime

# ANSI / tracing 控制码，剥掉后行内才是我们要的文本
_CONTROL = re.compile(r'\x1b\[[0-9;]*m')

_MILESTONE = re.compile(
    r'== (?P<name>[A-Za-z0-9 ._]+) metrics elapsed=(?P<num>[0-9.]+)'
    r'(?P<unit>s|ms)'
)
_LAYER = re.compile(r'proving layer "(?P<op>[^"]+)"')
_TIMESTAMP = re.compile(r'(?P<ts>2[0-9]{3}-[0-9]{2}-[0-9]{2}T[0-9:.]+Z)')


def parse_ts(line: str):
    """取行首 tracing 时间戳（纳秒精度）。剥掉 ANSI 后取第一个时间戳字段。"""
    m = _TIMESTAMP.search(_CONTROL.sub('', line))
    if not m:
        return None
    # 保留到原样解析的微秒
    raw = m.group('ts')
    # 解析到纳秒不方便，此处用 us；误差 << 各段耗时，可接受
    try:
        return datetime.strptime(raw[:23], '%Y-%m-%dT%H:%M:%S.%f')
    except ValueError:
        return datetime.strptime(raw[:19], '%Y-%m-%dT%H:%M:%S')


def classify_op(op: str) -> str:
    """把日志里的算子名映射到聚合类别，便于按类看 sumcheck 负载。"""
    if op.startswith('EinSum'):
        return 'EinSum(矩阵乘)'
    if op.startswith('Requant'):
        return 'Requant(重量化)'
    if op.startswith('LayerNorm'):
        return 'LayerNorm'
    if op == 'GeLU':
        return 'GeLU'
    if op.startswith('Add'):
        return 'Add(残差)'
    if op.startswith('Softmax'):
        return 'Softmax'
    if op.startswith('CasualMask'):
        return 'CasualMask'
    if op.startswith('Logits'):
        return 'Logits(输出)'
    return '其他'


def fmt(seconds: float) -> str:
    if seconds >= 1:
        return f'{seconds:.2f}s'
    return f'{seconds * 1000:.1f}ms'


def parse_file(path: str) -> dict:
    milestone = OrderedDict()
    layers = []                      # (ts, class, op)
    with open(path, 'r', errors='replace') as f:
        for line in f:
            t = parse_ts(line)
            ms = _MILESTONE.search(line)
            if ms:
                secs = float(ms.group('num')) if ms.group('unit') == 's' \
                    else float(ms.group('num')) / 1000
                milestone[f"{ms.group('name').strip()} ({ms.group('unit')})"] = secs
                continue
            ly = _LAYER.search(line)
            if ly and t is not None:
                layers.append((t, classify_op(ly.group('op')), ly.group('op')))
    return milestone, layers


def summarize_layers(layers, n_layers: int):
    """按类别聚合层耗时；用相邻时间戳差作为单层 sumcheck 耗时。"""
    if not layers:
        return [], 0.0
    # 每层耗时取 (下一层ts - 本层ts)；最后一层用 milestone 不归并，略过
    per_op = defaultdict(lambda: {'count': 0, 'total': 0.0, 'mx': 0.0})
    total_layer = 0.0
    for i in range(len(layers) - 1):
        dur = (layers[i + 1][0] - layers[i][0]).total_seconds()
        cls = layers[i][1]
        per_op[cls]['count'] += 1
        per_op[cls]['total'] += dur
        per_op[cls]['mx'] = max(per_op[cls]['mx'], dur)
        total_layer += dur
    rows = []
    for cls, s in per_op.items():
        rows.append((cls, s['count'], s['total'], s['mx'],
                     (s['total'] / total_layer * 100 if total_layer else 0)))
    rows.sort(key=lambda r: -r[2])
    return rows, total_layer


def report(path: str, milestone, layers, total_ref):
    print(f"===== {path} =====")
    print("\n[段级里程碑]（对应文档 D ①~⑧）")
    print(f"  {'里程碑':<48}{'耗时':>12}{'占Global%':>10}")
    for name, secs in milestone.items():
        pct = (secs / total_ref * 100) if total_ref else 0
        print(f"  {name:<48}{fmt(secs):>12}{pct:>9.1f}%")
    print(f"  {'Global metrics':<48}{fmt(total_ref):>12}{'100.0%':>10}"
          if total_ref else "")

    rows, total = summarize_layers(layers, len(layers))
    print("\n[节点级 sumcheck(段⑤)，按算子类别聚合]")
    print(f"  共 {len(layers)} 个 proving layer，可配对的 sumcheck 段合计 {fmt(total)}")
    print(f"  {'类别':<20}{'次数':>5}{'总耗时':>12}{'单次最长':>12}{'占比':>8}")
    for cls, cnt, tot, mx, pct in rows:
        print(f"  {cls:<20}{cnt:>5}{fmt(tot):>12}{fmt(mx):>12}{pct:>7.1f}%")
    print()


def main(argv):
    if not argv:
        print(__doc__)
        return 1
    for path in argv:
        milestone, layers = parse_file(path)
        total_ref = milestone.get('Global metrics (s)', 0.0)
        if not total_ref:
            total_ref = max(milestone.values(), default=0.0)
        report(path, milestone, layers, total_ref)
    return 0


if __name__ == '__main__':
    sys.exit(main(sys.argv[1:]))
