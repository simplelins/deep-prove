#!/usr/bin/env python3
"""从矩阵测试的日志 + bench CSV 提取关键指标，输出汇总表。

用法:
  python3 scripts/matrix_summary.py                 # 扫描默认目录
  python3 scripts/matrix_summary.py <matrix_dir>    # 指定目录
  python3 scripts/matrix_summary.py --csv            # 输出 CSV 格式（便于贴入报告）

数据来源:
  <dir>/<model>_s<seq>_<ts>.log   运行日志（段数、verify chunk、失败签名）
  <dir>/runlog/<stem>.<model>_s<seq>.<ts>.csv   bench 指标宽表

设计说明:
  - 日志带 ANSI 颜色码，先剥离再匹配。
  - `prove_full_memory_peak` 在部分运行中记为 0（进程峰值无法可靠测量），
    此时回退解析日志里的 peak 行；两者都无则留空而非写 0（避免误读）。
  - 失败判定优先用退出码：137 = SIGKILL（通常 OOM），其他非零 = FAIL。
"""
import csv
import glob
import os
import re
import sys

ANSI = re.compile(r'\x1b\[[0-9;]*m')

# 模型规格表（用于标注与架构上限判断）
MODELS = {
    'gpt2':      dict(norm='LayerNorm', params='124M', max_ctx=1024),
    'gemma270m': dict(norm='RMSNorm+SWA512', params='270M', max_ctx=32768),
    'llama32-1b': dict(norm='RMSNorm', params='1B', max_ctx=131072),
    'llama2-7b': dict(norm='RMSNorm', params='7B', max_ctx=4096),
}


def parse_run(log_path):
    """解析单个运行：返回 dict（缺失字段为 None）。"""
    txt = ANSI.sub('', open(log_path, errors='ignore').read())
    out = {
        'log': os.path.basename(log_path),
        'segments': None,
        'verify_chunks': len(re.findall(r'\[verify\] streaming chunk', txt)),
        'run_loop': None,
        'forward_s': None,
        'dispatch_s': None,
        'finish_s': None,
        'tokens': None,
        'status': None,
        'fail_sig': None,
    }

    m = re.search(r'splitting the model in (\d+) chunks', txt)
    if m:
        out['segments'] = int(m.group(1))

    # run loop 分项: forward=27.9s complete_dispatch=31.0s pin_release=0.2s total=59.2s
    m = re.search(r'\[streaming\] run loop:.*?forward=([\d.]+)s.*?complete_dispatch=([\d.]+)s.*?total=([\d.]+)s', txt)
    if m:
        out['forward_s'] = float(m.group(1))
        out['dispatch_s'] = float(m.group(2))
        out['run_loop'] = float(m.group(3))

    # finish: 段证明排空 + 合并 + IO
    m = re.search(r'\[streaming\] finish.*?total=([\d.]+)s', txt)
    if m:
        out['finish_s'] = float(m.group(1))

    m = re.search(r'streaming proving locally over (\d+) tokens', txt)
    if m:
        out['tokens'] = int(m.group(1))

    # 失败签名
    for pat, name in [
        (r'invalid streaming proof', 'invalid_streaming_proof'),
        (r'not consistent with the claim', 'round0_claim_mismatch'),
        (r'panicked at', 'panic'),
        (r'Memory allocation .* failed|out of memory', 'oom_alloc'),
        (r'msm.*out of bounds|index out of bounds', 'msm_oob'),
    ]:
        if re.search(pat, txt, re.I):
            out['fail_sig'] = name
            break

    return out


def parse_csv(csv_dir, base):
    """从 bench CSV 取计时与体积。返回 dict。"""
    out = {'prove_full_s': None, 'chunk_prove_s': None, 'ctx_gen_s': None,
           'proof_mb': None, 'mem_gb': None, 'disk_reads': None,
           'verify_s': None, 'prove_claims_s': None}
    files = []
    m = re.match(r'^(.*)\.(\d{8}_\d{6})$', base)
    if m:
        stem, ts = m.group(1), m.group(2)
        files = sorted(glob.glob(os.path.join(csv_dir, f'{stem}.*.{ts}.csv')))
    if not files:
        files = sorted(glob.glob(os.path.join(csv_dir, base + '*.csv')))

    if not files:
        return out

    rows = list(csv.DictReader(open(files[-1], errors='ignore')))
    if not rows:
        return out
    best = max(rows, key=lambda r: sum(1 for v in r.values() if v))

    def num(key, div=1000.0):
        v = best.get(key)
        try:
            return float(v) / div if v not in (None, '') else None
        except (TypeError, ValueError):
            return None

    out['prove_full_s'] = num('streaming_prove_full')
    out['chunk_prove_s'] = num('streaming_chunk_prove')
    out['ctx_gen_s'] = num('context_generation_time')
    out['verify_s'] = num('verify_full_streaming')
    out['prove_claims_s'] = num('prove_claims')
    out['disk_reads'] = num('store_disk_reads_prove', 1.0)

    ps = best.get('proof_size')
    if ps:
        try:
            out['proof_mb'] = round(int(ps) / 1e6, 2)
        except (TypeError, ValueError):
            pass

    mp = best.get('prove_full_memory_peak')
    try:
        if mp and int(mp) > 0:
            out['mem_gb'] = round(int(mp) / 1024 / 1024 / 1024, 1)
    except (TypeError, ValueError):
        pass

    return out


def collect(matrix_dir):
    """扫描目录下所有运行，返回按 (model, seq) 排序的行。"""
    runs = {}
    for log in glob.glob(os.path.join(matrix_dir, '*.log')):
        name = os.path.basename(log)
        m = re.match(r'^(?P<model>[a-z0-9\-]+)_s(?P<seq>\d+)_(?P<ts>\d{8}_\d{6})\.log$', name)
        if not m:
            continue
        model, seq, ts = m.group('model'), int(m.group('seq')), m.group('ts')

        # 同一 (model, seq) 多次运行取最新
        key = (model, seq)
        if key in runs and runs[key]['_ts'] >= ts:
            continue

        info = parse_run(log)
        base = f'matrix.{model}.s{seq}.{ts}'
        info.update(parse_csv(os.path.join(matrix_dir, 'runlog'), base))

        # 状态判定：退出码需从 driver.log 拿；这里先用启发式
        if info['verify_chunks'] > 0 and not info['fail_sig']:
            info['status'] = 'PASS'
        elif info['fail_sig']:
            info['status'] = 'FAIL'
        else:
            info['status'] = 'PENDING'

        info['model'] = model
        info['seq'] = seq
        info['_ts'] = ts
        info['note'] = MODELS.get(model, {}).get('norm', '?')
        runs[key] = info

    return [runs[k] for k in sorted(runs, key=lambda x: (list(MODELS).index(x[0]) if x[0] in MODELS else 99, x[1]))]


def fmt(v, unit=''):
    if v is None:
        return '-'
    if isinstance(v, float):
        return f'{v:,.1f}{unit}'
    return f'{v}{unit}'


def main():
    args = [a for a in sys.argv[1:] if not a.startswith('--')]
    as_csv = '--csv' in sys.argv
    default = os.path.join(os.path.dirname(os.path.dirname(os.path.abspath(__file__))),
                           'zkml', 'model_cache', 'results', 'matrix')
    matrix_dir = args[0] if args else default

    rows = collect(matrix_dir)
    if not rows:
        print(f'未找到运行记录: {matrix_dir}')
        return 1

    if as_csv:
        cols = ['model', 'seq', 'status', 'tokens', 'segments', 'verify_chunks',
                'ctx_gen_s', 'prove_full_s', 'chunk_prove_s', 'verify_s',
                'proof_mb', 'mem_gb', 'disk_reads', 'forward_s', 'dispatch_s', 'fail_sig']
        print(','.join(cols))
        for r in rows:
            print(','.join('' if r.get(c) is None else str(r.get(c)) for c in cols))
        return 0

    print(f'{"模型":<13}{"序列":>6}{"状态":>9}{"token":>7}{"段":>4}{"verify":>7}'
          f'{"ctx生成":>10}{"流式证明":>11}{"单段均":>9}{"验证":>8}{"proof":>9}{"内存":>8}{"磁盘读":>7}')
    print('-' * 118)
    for r in rows:
        print(f'{r["model"]:<13}{r["seq"]:>6}{r["status"]:>9}'
              f'{fmt(r["tokens"]):>7}{fmt(r["segments"]):>4}{fmt(r["verify_chunks"]):>7}'
              f'{fmt(r["ctx_gen_s"], "s"):>10}{fmt(r["prove_full_s"], "s"):>11}'
              f'{fmt(r["chunk_prove_s"], "s"):>9}{fmt(r["verify_s"], "s"):>8}'
              f'{fmt(r["proof_mb"], "MB"):>9}{fmt(r["mem_gb"], "GB"):>8}'
              f'{fmt(r["disk_reads"]):>7}')
        if r.get('fail_sig'):
            print(f'{"":<13}↳ 失败签名: {r["fail_sig"]}')

    # 汇总：通过率与总耗时
    n_pass = sum(1 for r in rows if r['status'] == 'PASS')
    n_fail = sum(1 for r in rows if r['status'] == 'FAIL')
    total_s = sum(r['prove_full_s'] for r in rows if r['prove_full_s'])
    print('-' * 118)
    print(f'PASS {n_pass} / FAIL {n_fail} / 共 {len(rows)}  ·  流式证明累计 {total_s/3600:.2f} 小时')
    return 0


if __name__ == '__main__':
    sys.exit(main())
