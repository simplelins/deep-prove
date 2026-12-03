#!/usr/bin/env bash
# α e2e 结果一键判定（D1.1 M1 验收）
#
# 用法：
#   ./check_alpha_e2e.sh v40
#   ./check_alpha_e2e.sh /path/to/alpha_e2e_vNN.log
#
# 判据（全部满足才算 PASS）：
#   1. 证明节点数 == 662
#   2. 无 "not consistent" / "invalid streaming" / "panicked"
#   3. pcs-claim-mismatch == 0
#   4. 所有 sw-diff total mismatched == 0
#   5. 所有 frozen-diff mismatched == 0
#   6. 出现 V*_DONE_OK（验证阶段完成标志）

set -uo pipefail

arg="${1:-}"
if [[ -z "$arg" ]]; then
    echo "用法: $0 v40 | /path/to/log" >&2
    exit 2
fi

if [[ -f "$arg" ]]; then
    LOG="$arg"
else
    LOG="/home/lww/project/06_zkp/deep-prove/zkml/model_cache/results/alpha_e2e_${arg}.log"
fi

if [[ ! -f "$LOG" ]]; then
    echo "❌ 日志不存在: $LOG" >&2
    exit 2
fi

pass=1
note() { printf '%-42s %s\n' "$1" "$2"; }

nodes=$(grep -c "node-prove" "$LOG" || true)
errors=$(grep -ciE "not consistent|invalid streaming|panicked" "$LOG" || true)
pcs=$(grep -c "pcs-claim-mismatch" "$LOG" || true)

# sw-diff：必须全部是 "0 / N"
sw_bad=$(grep "sw-diff\] total" "$LOG" | grep -vc "= 0 /" || true)
sw_cnt=$(grep -c "sw-diff\] total" "$LOG" || true)

# frozen-diff：不能有 mismatched=<非0>
frozen_bad=$(grep -E "frozen-diff\] node" "$LOG" | grep -v "mismatched=0" | wc -l | tr -d ' ' || true)
frozen_cnt=$(grep -cE "frozen-diff\] node" "$LOG" || true)

# 成功判据：验证阶段无失败（原用 V*_DONE_OK 标记，但该标记在正常
# PASS 路径中并不输出——以"不出现 invalid streaming proof"为准）
verify_fail=$(grep -cE "invalid streaming proof|chunk idx .* failed" "$LOG" || true)
verify_chunks=$(grep -c "verify\] streaming chunk" "$LOG" || true)

echo "═══ α e2e 判定: $LOG ═══"
note "证明节点数 (目标 662)" "$nodes"
[[ "$nodes" -eq 662 ]] || pass=0

note "错误行 (not consistent/…)" "$errors"
[[ "$errors" -eq 0 ]] || pass=0

note "pcs-claim-mismatch (目标 0)" "$pcs"
[[ "$pcs" -eq 0 ]] || pass=0

note "sw-diff 非零条目 / 总数" "$sw_bad / $sw_cnt"
[[ "$sw_bad" -eq 0 ]] || pass=0

note "frozen-diff 非零条目 / 总数" "$frozen_bad / $frozen_cnt"
[[ "$frozen_bad" -eq 0 ]] || pass=0

note "验证失败条目 (目标 0)" "$verify_fail"
[[ "$verify_fail" -eq 0 ]] || pass=0

note "已验证 streaming chunk 数" "$verify_chunks"
[[ "$verify_chunks" -ge 1 ]] || pass=0

echo
if [[ "$pass" -eq 1 ]]; then
    echo "✅ PASS —— α e2e 全绿（D1.1 M1 达成）"
    exit 0
else
    echo "❌ FAIL —— 见上表；失败签名："
    grep -E "invalid streaming proof|chunk idx .* failed|not consistent" "$LOG" | tail -3 | cut -c1-200
    exit 1
fi
