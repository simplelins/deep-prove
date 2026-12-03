#!/usr/bin/env python3
"""dump_bench_facts.py — 把三份仪器化 bench CSV 的关键实测事实导出为结构化文本,
供重写文档 F 时引用。输出: 每 s 的 per-kind 汇总 + 全局计时 + 逐节点查表层 d_L 分布。
"""
import csv
from collections import defaultdict

FILES = [
    ("bench.gpt2_s128.022925.csv", 128),
    ("bench.gpt2_s512.030344.csv", 512),
    ("bench.gpt2_s1024.032736.csv", 1024),
]
B = 8  # i64

def load(path):
    with open(path) as fh:
        return next(csv.DictReader(fh))

def kind_of(nid):
    return nid.rsplit("_", 1)[1] if "_" in nid else nid

def nodes(row):
    d = defaultdict(lambda: defaultdict(int))
    for k, v in row.items():
        if not k.startswith("layerwise_"):
            continue
        rest = k[len("layerwise_n"):]
        nid, _, field = rest.partition("__")
        d[nid][field] = int(v) if v.isdigit() else 0
    return d

out = []
for path, s in FILES:
    row = load(path)
    nd = nodes(row)
    cnt = defaultdict(int)
    sums = defaultdict(lambda: [0, 0, 0, 0])  # in_unpad, out_unpad, out_pad, table_bits
    tbl = defaultdict(int)
    for nid, f in nd.items():
        k = kind_of(nid)
        cnt[k] += 1
        sums[k][0] += f["in_elems_unpad"]
        sums[k][1] += f["out_elems_unpad"]
        sums[k][2] += f["out_elems_pad"]
        sums[k][3] += f["table_bits"]
        tbl[k] += f["tables"]
    out.append(f"===== s={s} | 节点数={len(nd)} =====  GLOBAL: " +
               f"prove_full={row['prove_full']}ms chunk_prover={row['chunk_prover']}ms "
               f"witness_commitment={row['witness_commitment']}ms prove_claims={row['prove_claims']}ms "
               f"prove_commitment_opening={row['prove_commitment_opening']}ms proof_size={row['proof_size']} "
               f"max_mem={row.get('prove_full_memory_peak','?')}MB")
    out.append("  | kind | n | in_unpad MB | out_unpad MB | out_pad MB | tables | bits |")
    for k in sorted(sums, key=lambda k2: -sums[k2][1]):
        a, b, c, d = sums[k]
        out.append(f"  | {k:<15} | {cnt[k]:3} | {a*B/1e6:9.1f} | {b*B/1e6:9.1f} | {c*B/1e6:9.1f} | {tbl[k]:4} | {d:5} |")
    tot_un = sum(v[1] for v in sums.values())
    tot_pad = sum(v[2] for v in sums.values())
    out.append(f"  Σ out_unpad = {tot_un:,} elems = {tot_un*B/1e6:,.1f} MB | Σ out_pad = {tot_pad:,} elems = {tot_pad*B/1e6:,.1f} MB")
    msm = sum((v[2] + (1 << 20) - 1) >> 20 for v in sums.values())
    out.append(f"  Σ ceil(out_pad/2^20) ≈ {msm} MSM块(上界) | Σ tables={sum(tbl.values())} | Σ bits={sum(v[3] for v in sums.values())}")
    # d_L 分布: 每个查表层节点 table_bits/几表; 单表 bit = bits/该节点表数? 取常见单表 bit
    dL = defaultdict(lambda: [0, 0])  # kind -> [node_count, total_avg_bit]
    for nid, f in nd.items():
        if tbl[kind_of(nid)] > 0:
            k = kind_of(nid)
            t = f["tables"]
            bits = f["table_bits"]
            dL[k][0] += 1
            dL[k][1] += bits
        # 每节点平均单表 bit
    out.append("  d_L(平均单表bit/节点):")
    for nid, f in nd.items():
        k = kind_of(nid)
        if f["tables"] > 0 and f["table_bits"] > 0:
            pass
    # 简化: 打印每个查表层节点的 tables→bits 对, 取众数
    sampled = defaultdict(list)
    for nid, f in nd.items():
        k = kind_of(nid)
        if f["tables"] > 0:
            sampled[k].append((f["tables"], f["table_bits"]))
    for k, lst in sampled.items():
        out.append(f"  d_L_dist[{k}] (over {len(lst)} nodes): {sorted(set(lst))[:12]}")

print("\n".join(out))
