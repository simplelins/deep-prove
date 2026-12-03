#!/usr/bin/env python3
"""reconstruct_trace_volume.py — 从三份日志(gpt2_128/512/1024)打印的 proving-layer 形状,
重建一次 prove 的 trace 中间量元素量 ΣQ,并与文档 F 的公式 Q≈α·s+β·s² 交叉核验。

日志能直接给: 每个 proved 节点的形状 (Embeddings/Positional/EinSum/Softmax/Mask/Requant...)。
日志不能直接给: trace 总字节/总元素数 —— 需按形状重建后累加。

口径: trace 记录前向推理每个中间 i64 张量。只统计日志里出现过的 proved 层。
GPT-2 124M: vocab=50257, hidden=768, heads=12, d=64, mlp=3072。
"""
VOCAB = 50257
HIDDEN = 768
HEADS = 12
HEAD_D = HIDDEN // HEADS   # 64
MLP = HIDDEN * 4           # 3072
NBLK = 12

ALPHA_MB = 1.29   # F/calibrate 公式线性系数 MB/s
BETA_MB = 0.0023  # F/calibrate 公式二次系数 MB/s²

# 每 proved 层在 trace 记录的中间张量: (名称, 元素数表达式, 全模型次数) —— 次数取日志 census
def blocks(s, H, M, D):
    b = []  # 每个 12 块循环一次的部分
    b += [("LN1/LN2 [s,768]",            s * H,        2),
          ("QKV Q/K/V [s,768]×3",        3 * s * H,    1),
          ("score Q@K→A [h,s,s](s²)",    D * s * s,    1),   # 注意力二次项
          ("Softmax score [h,s,s](s²)",  D * s * s,    1),
          ("CasualMask [h,s,s](s²)",     D * s * s,    1),
          ("O einsum →[s,768]",          s * H,        1),
          ("WO einsum →[s,768]",         s * H,        1),
          ("Add1 [s,768]",               s * H,        1),
          ("MLP up →[s,3072]",           s * M,        1),
          ("GeLU [s,3072]",              s * M,        1),
          ("MLP down →[s,768]",          s * H,        1),
          ("Add2 [s,768]",               s * H,        1),
          ("Requant [s,768]",            s * H,        1)]
    return b

def model(s):
    H, M, D = HIDDEN, MLP, HEADS
    rows = [
        ("Embeddings 输出 [s,768]",    s * H,      1),
        ("Positional [s,768]",         s * H,      1),
    ]
    # 12 块
    per_blk = blocks(s, HIDDEN, MLP, HEADS)
    for name, per, n in per_blk:
        rows.append((name, per, n * NBLK))
    # Requant 在 blocks 里已每块 1 次, 但日志是 98 次/模型 —— 需按 98 重计
    # 把 blocks 里的 Requant 挪出: 重作
    rows = rows  # patch below
    # 修正: 98 次 Requant, 而非 12
    rows = [r for r in rows if "Requant" not in r[0]]
    rows.append(("Requant [s,768] ×98", s * H, 98))
    rows += [
        ("final LN [s,768]",           s * H,      1),
        ("final_proj 末行 [1,50257]",  VOCAB,      1),   # 只证末 token(logs 末分支)
        ("Logits::Argmax(常数)",       0,                 1),
    ]
    return rows

def MB(elems):
    return elems * 8 / 1e6

def main():
    print("GPT-2 124M trace 中间量重建 (i64, 8B/元素) —— 按三份日志的 proving-layer 形状")
    print(f"常量: vocab={VOCAB} hidden={HIDDEN} heads={HEADS} d={HEAD_D} mlp={MLP} blocks={NBLK}\n")
    for s in (128, 512, 1024):
        rows = model(s)
        total = 0
        for _, per, n in rows:
            total += per * n
        mb = MB(total)
        q_f = ALPHA_MB * s + BETA_MB * s * s
        print(f"─── s={s} ───  重建 ΣQ={total:>14,} 元素  = {mb:>8,.1f} MB (i64)")
        for name, per, n in rows:
            if per:
                print(f"    {name:<30} = {per*n:>13,} 元素  {MB(per*n):>8.1f}MB (×{n})")
        print(f"    重建合计 WB: {mb:,.1f} MB")
        print(f"    文档F公式 Q=1.29s+0.0023s² : {q_f:,.1f} MB   比值(recon/F) = {mb/q_f:.2f}")
        print()

if __name__ == "__main__":
    main()
