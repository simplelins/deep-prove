#!/usr/bin/env python3
"""verify_trace_from_bench.py — 从三份仪器化 bench CSV (即 record_layer_params 打点)
重建"每算子→ in/out 元素 / num_vars / 查表 bits" 逐节点表, 并与文档 F §5.2/§7 交叉核验。

CSV 每行 = 一次 prove (model+mcast_context 一个 s)。`layerwise_n{node}_{kind}__{field}`
列 = 该节点计算参数。字段:
- in_elems_unpad  / out_elems_unpad : trace 未填充 i64 元素数 (文档 F 口径)
- out_elems_pad / num_vars         : fieldize→MLE 尺寸 / log2
- tables / table_bits              : 查表层数 / Σ bit(每 bit=LogUp 折叠轮 d_L)

用法: python3 verify_trace_from_bench.py bench.gpt2_s128.*.csv bench.gpt2_s512.*.csv bench.gpt2_s1024.*.csv
(未给参时自动扫 cwd 里 bench.gpt2_s*.csv)
"""
import csv, glob, sys
from collections import defaultdict

BYTES = 8  # Element = i64

def nodes_from_csv(path):
    """返回 {node_id: {kind, in_unpad, out_unpad, out_pad, num_vars, tables, table_bits}}"""
    nodes = {}
    with open(path) as fh:
        row = next(csv.DictReader(fh))
    lw = {k: v for k, v in row.items() if k.startswith("layerwise_")}
    for k, v in lw.items():
        rest = k[len("layerwise_n"):]          # "3_layer-norm__out_elems_unpad"
        nid, _, field = rest.partition("__")   # nid="3_layer-norm", field=...
        base = nid.rsplit("_", 1)[0]           # 去 kind
        d = nodes.setdefault(nid, {"kind": nid.split("_", 1)[1],
                                   "in_unpad": 0, "out_unpad": 0, "out_pad": 0,
                                   "num_vars": 0, "tables": 0, "table_bits": 0})
        d[{"in_elems_unpad": "in_unpad", "out_elems_unpad": "out_unpad",
           "out_elems_pad": "out_pad"}.get(field, field)] = int(v) if v.isdigit() else 0
    # num_vars 已存; 其余字段首字母
    return nodes

def analyze(path):
    nodes = nodes_from_csv(path)
    s = None
    with open(path) as fh:
        r = csv.DictReader(fh); row = next(r)
        s = int(row.get("max_context", 0))
    tot_unpad = sum(d["out_unpad"] for d in nodes.values())
    tot_pad = sum(d["out_pad"] for d in nodes.values())
    # 每节点 MSM 块数 = ceil(pad / 2^20)  (prover 批量承诺 chunk 大小 2^20)
    msm_blocks = sum((d["out_pad"] + (1 << 20) - 1) >> 20 for d in nodes.values())
    # 查表层实例: 每表 d_L=table_bits bits → LogUp 实例 = tables 个节点表; §7 口径"查表层=d_L轮+1链接"需在脚本外套 kind
    n_lookup_tables = sum(d["tables"] for d in nodes.values())
    n_lookup_bits = sum(d["table_bits"] for d in nodes.values())
    print(f"\n===== s={s} ({path.split('/')[-1]}) =====")
    print(f"  节点数: {len(nodes)}")
    print(f"  Σ out_elems_unpad = {tot_unpad:>12,} 元素 = {tot_unpad*BYTES/1e6:>9,.1f} MB (i64)  [F §5.2 trace 口径]")
    print(f"  Σ out_elems_pad   = {tot_pad:>12,} 元素 = {tot_pad*BYTES/1e6:>9,.1f} MB (i64) [field 后 MLE size]")
    q_f = 1.29*s + 0.0023*s*s          # F §4: α=1.29MB/β=2.3KB
    print(f"  F 公式 1.29s+0.0023s² = {q_f:>9,.1f} MB    比值(unpad/F) = {tot_unpad*BYTES/1e6/q_f:.3f}")
    f_msm = {128: 24, 512: 155, 1024: 453}.get(s, "?")
    print(f"  MSM 块数(Σ ceil(pad/2^20)) = {msm_blocks:,}   [F §7.1: GPT-2 s={s} → {f_msm}]")
    print(f"  查表层 tables 总数 = {n_lookup_tables} (每查表层节点≥1),  Σ table_bits = {n_lookup_bits}   [F §7.2 d_L 用]")
    # 按 kind 汇总
    by_kind = defaultdict(lambda: [0,0,0,0])
    for d in nodes.values():
        by_kind[d["kind"]][0] += d["in_unpad"]
        by_kind[d["kind"]][1] += d["out_unpad"]
        by_kind[d["kind"]][2] += d["tables"]
        by_kind[d["kind"]][3] += d["table_bits"]
    print("  按算子汇总 (in_unpad MB | out_unpad MB | tables | bits):")
    for k in sorted(by_kind, key=lambda k: -by_kind[k][1]):
        a,b,c,d = by_kind[k]
        print(f"    {k:<16} {a*BYTES/1e6:8,.1f} | {b*BYTES/1e6:8,.1f} | {c:4} | {d:5}")

def main():
    args = sys.argv[1:] if len(sys.argv) > 1 else sorted(glob.glob("bench.gpt2_s*.csv"))
    if not args:
        sys.exit("no bench csv found; pass files or run in zkml/ dir")
    for p in args:
        analyze(p)

if __name__ == "__main__":
    main()
