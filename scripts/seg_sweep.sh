#!/bin/bash
# =============================================================================
# 段体积扫掠：寻找「性能最优的段大小」，为自适应逻辑提供参考数据
#
# 核心问题：段越大是否一定越快？如果是，最优段大小是多少？
#
# 控制手段：**max_segments**，不是预算。
#   每段体积 = max(budget, stream/(max_segments-2))
#   预算低于该下限时被完全吞掉（见 report §6.5.1），所以必须调 max_segments。
#
# 安全边界：7B 的峰值随段体积增长（4.3G/段 → 668G），8G/段 会超 1TB 而 OOM。
# 故 7B 只扫 ≤4G；小模型内存充裕，可扫到 8G。
#
# 用法：
#   ./scripts/seg_sweep.sh                 # 全部
#   ./scripts/seg_sweep.sh llama2-7b       # 只看 7B
#   SEGS="1 2 4" ./scripts/seg_sweep.sh
# =============================================================================
set -u

REPO=/home/lww/project/06_zkp/deep-prove
ZKML=$REPO/zkml
BIN=$REPO/target/release/bench-llm
OUT=$ZKML/model_cache/results/sweep
PROMPT=$ZKML/model_cache/long_prompt.txt
WINDOW=${WINDOW:-2}
SEGS=${SEGS:-"1 2 4 8"}
FILTER=${1:-}

mkdir -p "$OUT"

# 模型表: 标签|--model|--hf|序列列表|最大安全段体积GB|说明
# 安全上限依据 report §6.5.3：7B 在 4.3G/段时已达 668G 峰值，8G 会 OOM。
MODELS=(
  "gpt2|gpt2|openai-community/gpt2|512 1024|8|LayerNorm 124M vocab50k"
  "gemma270m|gemma3|google/gemma-3-270m-it|512 1024 2048|8|RMSNorm+SWA 270M vocab262k"
  "gemma1b|gemma3|google/gemma-3-1b-it|512 1024 2048|8|RMSNorm+SWA 1B vocab262k"
  "llama2-7b|llama2|meta-llama/Llama-2-7b-hf|128 256 512 1024|4|RMSNorm 7B vocab32k 内存受限"
)

CSV=$OUT/sweep.csv
if [ ! -f "$CSV" ]; then
  echo "timestamp,model,seq,target_seg_gb,max_segments,segments,stream_gb,eff_seg_gb,status,exit,prove_s,peak_gb,proof_mb,log" > "$CSV"
fi

if [ ! -x "$BIN" ]; then echo "ERROR: $BIN 缺失"; exit 1; fi

for entry in "${MODELS[@]}"; do
  IFS='|' read -r tag bmodel hf seqs maxseg note <<< "$entry"
  if [ -n "$FILTER" ] && [[ "$tag" != *"$FILTER"* ]]; then continue; fi

  for seq in $seqs; do
    # stream 体积标定（用于算 max_segments 与记录）
    stream=$(python3 -c "
S={('gpt2',512):3.2,('gpt2',1024):7.8,('gemma270m',512):3.7,('gemma270m',1024):8.5,
   ('gemma270m',2048):21.6,('gemma1b',512):7.7,('gemma1b',1024):17.1,('gemma1b',2048):40.8,
   ('llama2-7b',128):4.8,('llama2-7b',256):10.7,('llama2-7b',512):25.5,('llama2-7b',1024):67.0}
print(S.get(('$tag',$seq),0))")

    if [ "$(echo "$stream == 0" | bc)" = "1" ]; then
      echo "SKIP $tag s=$seq（无 stream 标定）" | tee -a "$OUT/driver.log"
      continue
    fi

    for tgt in $SEGS; do
      # 跳过超出安全上限的段体积
      if [ "$(echo "$tgt > $maxseg" | bc)" = "1" ]; then
        echo "SKIP $tag s=$seq seg=${tgt}G（超安全上限 ${maxseg}G，会 OOM）" | tee -a "$OUT/driver.log"
        echo "$(date -Iseconds),$tag,$seq,$tgt,,,,,SKIP_UNSAFE,,,," | tee -a "$CSV" >/dev/null
        continue
      fi
      # max_segments 使 每段体积 ≈ tgt：需要 stream/(ms-2) <= tgt
      ms=$(python3 -c "
import math
s=$stream; t=$tgt
print(max(3, math.ceil(s/t)+2))")
      eff=$(python3 -c "print(f'{$stream/($ms-2):.2f}')")

      TS=$(date +%Y%m%d_%H%M%S)
      LOG=$OUT/${tag}_s${seq}_seg${tgt}G_${TS}.log
      CSVBASE=sweep.${tag}.s${seq}.seg${tgt}G.${TS}
      echo "=== START $tag s=$seq seg=${tgt}G (max_seg=$ms, eff=${eff}G) $(date -Iseconds) ===" | tee -a "$OUT/driver.log"

      ( cd "$ZKML" && \
        RUST_LOG=info stdbuf -oL -eL "$BIN" \
          --model "$bmodel" --hf "$hf" --sequence "$seq" \
          --streaming --stream-budget-mb 1 --stream-window "$WINDOW" \
          --stream-max-segments "$ms" \
          --prompt-file model_cache/long_prompt.txt \
          --bench "model_cache/results/sweep/$CSVBASE" \
          > "$LOG" 2>&1 )
      EXIT=$?

      IFS='|' read -r STATUS PROVE_S PEAK_GB SEGS_N PROOF_MB < <(python3 - "$LOG" "$EXIT" "$CSV" <<'PY'
import sys,re,csv,glob,os
log,code,csv_path=sys.argv[1],int(sys.argv[2]),sys.argv[3]
t=re.sub(r'\x1b\[[0-9;]*m','',open(log,errors='ignore').read())
def f(p):
    m=re.search(p,t); return m.group(1) if m else ''
segs=f(r'splitting the model in (\d+) chunks')
peak=f(r'进程累计峰值: \S+ \(([\d.]+)')
# 计时从 bench CSV 取（日志里只有 span 名）
prove=''
files=[]
base=os.path.basename(log)[:-4]            # 去掉 .log
m=re.match(r'^(.*)_(\d{8}_\d{6})$',base)
if m:
    ts=m.group(2)
    d=os.path.join(os.path.dirname(log),'runlog')
    # CSV 名形如 sweep.<tag>.s<seq>.seg<G>.<bench-model>_s<seq>.<bench_ts>.csv
    # bench 自己会再取一次时间戳（可能比外层晚 1-2 秒），所以按
    # 「tag + seq + seg 前缀」匹配后取最新写入的一个。
    parts = base.split('_')                # [tag, s<seq>, seg<G>, <ts>]
    if len(parts) >= 3:
        pre = f'sweep.{parts[0]}.{parts[1]}.{parts[2]}.'
        cands = sorted(glob.glob(os.path.join(d, pre + '*.csv')),
                       key=os.path.getmtime)
        files = cands[-1:]
    if files:
        rows=list(csv.DictReader(open(files[-1],errors='ignore')))
        if rows:
            best=max(rows,key=lambda r:sum(1 for v in r.values() if v))
            v=best.get('streaming_prove_full')
            if v:
                try: prove=str(int(float(v)/1000))
                except Exception: pass
if code!=0: st='OOM' if code==137 else 'FAIL'
elif re.search(r'invalid|panicked',t): st='FAIL'
elif re.search(r'\[verify\] streaming chunk',t): st='PASS'
else: st='UNKNOWN'
print('|'.join([st, prove or '', str(round(float(peak)/1024)) if peak else '', segs or '', '']))
PY
)
      echo "$(date -Iseconds),$tag,$seq,$tgt,$ms,$SEGS_N,$stream,$eff,$STATUS,$EXIT,$PROVE_S,$PEAK_GB,$PROOF_MB,$LOG" >> "$CSV"
      echo "=== DONE  $tag s=$seq seg=${tgt}G -> $STATUS (segs=$SEGS_N peak=${PEAK_GB}G) ===" | tee -a "$OUT/driver.log"
    done
  done
done

echo "=== SWEEP COMPLETE $(date -Iseconds) ===" | tee -a "$OUT/driver.log"
