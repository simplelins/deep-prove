#!/bin/bash
# =============================================================================
# 四模型 × 多序列长度 流式证明矩阵测试
#
# 用法:
#   ./run_matrix.sh                 # 全部（按 小模型→大模型、短序列→长序列）
#   ./run_matrix.sh gemma           # 只跑匹配的模型
#   SEQS="128 512" ./run_matrix.sh  # 自定义长度
#
# 设计要点:
#   - prompt 模式（--prompt-file）：跳过 token 生成循环，直接对固定文本单次
#     前向 + 流式证明。这是唯一能在可接受时间内测长序列的方式。
#   - 每轮独立进程 + 独立 log + 独立 CSV，失败不阻塞后续。
#   - 串行执行（避免内存争抢；单轮峰值可达 700GB+）。
#   - 序列超出模型架构上限时记录 SKIP，不产生失败。
#   - 汇总写入 results/matrix/summary.csv，可随时查看进度。
# =============================================================================
set -u

REPO=/home/lww/project/06_zkp/deep-prove
ZKML=$REPO/zkml
BIN=$REPO/target/release/bench-llm
OUT=$ZKML/model_cache/results/matrix
PROMPT=$ZKML/model_cache/long_prompt.txt
BUDGET_MB=${BUDGET_MB:-512}
WINDOW=${WINDOW:-2}
MAX_SEG=${MAX_SEG:-48}
SEQS=${SEQS:-"128 256 512 1024 2048"}
FILTER=${1:-}

mkdir -p "$OUT"

# 模型表: 标签|bench --model|--hf|架构上限(位置嵌入)|说明
# 模型表: 标签|--model|--hf|架构上限|段预算MB|说明
# 顺序：便宜 → 贵，保证有限时间内拿到最多数据点。
#
# 段预算按 M 文档 §6.1 的实测结论选：512MB 只适合 ≤1B 参数模型；
# 7B 模型用 512MB 会产生 100+ 段，每段固定开销（表证明/边界承诺/opening）
# 主导总时长（llama-7b s=512: 125 段 14.15h → 48 段 1.88h，7.5×）。
# 故大模型直接给 4GB 预算，配合 --stream-max-segments 48 双重限制。
MODELS=(
  "gpt2|gpt2|openai-community/gpt2|1024|512|LayerNorm, 124M, vocab 50k"
  "gemma270m|gemma3|google/gemma-3-270m-it|32768|512|RMSNorm+SWA512, 270M, vocab 262k"
  "gemma1b|gemma3|google/gemma-3-1b-it|32768|1024|RMSNorm+SWA512, 1B, vocab 262k"
  "llama2-7b|llama2|meta-llama/Llama-2-7b-hf|4096|4096|RMSNorm, 7B, vocab 32k"
)

CSV=$OUT/summary.csv
if [ ! -f "$CSV" ]; then
  echo "timestamp,model,seq,status,exit,prove_full_s,mem_peak_gb,segments,verify_chunks,proof_mb,disk_reads,ctx_gen_s,log" > "$CSV"
fi

if [ ! -x "$BIN" ]; then echo "ERROR: $BIN 不存在，先 cargo build --release -p zkml --bin bench-llm"; exit 1; fi

for entry in "${MODELS[@]}"; do
  IFS='|' read -r tag bmodel hf maxctx budget note <<< "$entry"
  if [ -n "$FILTER" ] && [[ "$tag" != *"$FILTER"* ]]; then continue; fi

  for seq in $SEQS; do
    # 架构上限：prompt 模式截断到 max_ctx-1，超出则毫无意义
    if [ "$seq" -gt "$maxctx" ]; then
      echo "SKIP $tag s=$seq (架构上限 $maxctx)" | tee -a "$OUT/driver.log"
      echo "$(date -Iseconds),$tag,$seq,SKIP_ARCH_LIMIT,,$(echo ""),$(echo ""),,,,,,$note" >> "$CSV"
      continue
    fi

    TS=$(date +%Y%m%d_%H%M%S)
    LOG=$OUT/${tag}_s${seq}_${TS}.log
    CSVBASE=matrix.${tag}.s${seq}.${TS}
    echo "=== START $tag s=$seq budget=${BUDGET_MB_OVERRIDE:-$budget}MB ($note) $(date -Iseconds) ===" | tee -a "$OUT/driver.log"

    # bench-llm 必须从 zkml/ 运行（model_cache 相对路径）
    # --bench 的相对路径会落到 <所在目录>/runlog/，故统一用 model_cache/results/matrix/runlog
    ( cd "$ZKML" && \
      RUST_LOG=info stdbuf -oL -eL "$BIN" \
        --model "$bmodel" --hf "$hf" --sequence "$seq" \
        --streaming --stream-budget-mb "${BUDGET_MB_OVERRIDE:-$budget}" --stream-window "$WINDOW" \
        --stream-max-segments "$MAX_SEG" \
        --prompt-file model_cache/long_prompt.txt \
        --bench "model_cache/results/matrix/$CSVBASE" \
        > "$LOG" 2>&1 )
    EXIT=$?
    # 提取指标（CSV 落在 <bench 路径所在目录>/runlog/ 下，文件名带模型名后缀）
    read -r STATUS PROVE_S MEM_GB SEGS VCHUNKS PROOF_MB DISK_READS CTX_S < <(python3 - "$LOG" "$EXIT" "$OUT/runlog" "$CSVBASE" <<'PY'
import sys, re, csv, glob, os
log, exit_code, csvdir, base = sys.argv[1], int(sys.argv[2]), sys.argv[3], sys.argv[4]
txt = open(log, errors='ignore').read()
# RUST_LOG 带 ANSI 颜色码，先剥掉
txt = re.sub(r'\x1b\[[0-9;]*m', '', txt)

def first(pat, cast=float):
    m = re.search(pat, txt)
    if not m: return None
    try: return cast(m.group(1))
    except Exception: return None

segs = first(r'splitting the model in (\d+) chunks', int)
vchunks = len(re.findall(r'\[verify\] streaming chunk', txt))

# 计时/体积优先从 CSV 取（logger 更精确）；文件名形如 <base>.<model>_s<seq>.<ts>.csv
prove_s = mem_gb = disk_reads = ctx_s = proof_mb = chunk_prove_s = None
# bench 命名规则: <stem>.<model>_s<seq>.<timestamp>.csv（见 bench_csv_path）
# 其中 <stem> 是我们传入的 base 的主干、<timestamp> 是运行时刻。
# 用 glob 前缀 + 时间戳后缀双重锚定，避免串到别的运行。
files = []
if files == []:
    m = re.match(r'^(.*)\.(\d{8}_\d{6})$', base)
    if m:
        stem, ts = m.group(1), m.group(2)
        files = sorted(glob.glob(os.path.join(csvdir, f'{stem}.*.{ts}.csv')))
    if not files:
        files = sorted(glob.glob(os.path.join(csvdir, base + '*.csv')))
if files:
    rows = list(csv.DictReader(open(files[-1])))
    if rows:
        # 取列最多（最完整）的那一行
        best = max(rows, key=lambda r: sum(1 for v in r.values() if v))
        def num(k, div=1000.0):
            v = best.get(k)
            try: return float(v)/div if v else None
            except Exception: return None
        prove_s      = num('streaming_prove_full')
        chunk_prove_s= num('streaming_chunk_prove')
        ctx_s        = num('context_generation_time')
        disk_reads   = num('store_disk_reads_prove', 1.0)
        ps = best.get('proof_size')
        if ps:
            try: proof_mb = round(int(ps)/1e6, 2)
            except Exception: pass
        # 内存：prove_full_memory_peak 有时记 0（无法可靠测量），退回解析日志
        mp = best.get('prove_full_memory_peak')
        try:
            if mp and int(mp) > 0: mem_gb = round(int(mp)/1024/1024/1024, 1)
        except Exception: pass
if mem_gb is None:
    m = re.search(r'peak.*?([\d.]+)\s*(GB|GiB)', txt, re.I)
    if m: mem_gb = float(m.group(1))

# 失败判定
if exit_code != 0:
    status = 'OOM' if ('Killed' in txt or 'SIGKILL' in txt or exit_code == 137) else 'FAIL'
elif re.search(r'invalid streaming proof|not consistent|panicked|thread .* panicked', txt):
    status = 'FAIL'
elif vchunks > 0:
    status = 'PASS'
else:
    status = 'UNKNOWN'

def f(x):
    if x is None: return ''
    return f'{x:.1f}' if isinstance(x, float) else str(x)
print(status, f(prove_s), f(mem_gb), f(segs), f(vchunks), f(proof_mb), f(disk_reads), f(ctx_s))
PY
)

    echo "$(date -Iseconds),$tag,$seq,$STATUS,$EXIT,$PROVE_S,$MEM_GB,$SEGS,$VCHUNKS,$PROOF_MB,$DISK_READS,$CTX_S,$LOG" >> "$CSV"
    echo "=== DONE  $tag s=$seq -> $STATUS (exit=$EXIT, prove=${PROVE_S}s, mem=${MEM_GB}GB, segs=$SEGS, verify_chunks=$VCHUNKS) ===" | tee -a "$OUT/driver.log"
  done
done

echo "=== MATRIX COMPLETE $(date -Iseconds) ===" | tee -a "$OUT/driver.log"
