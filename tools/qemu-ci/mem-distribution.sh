#!/usr/bin/env bash
# 冷启动内存分布：连跑 N 次（默认 5），每次都是全新冷启动，取 idle used 的 p50/p95/min/max。
#
# 门槛（D17，2026-11-25 决议）: p50 <= 295MB, p95 <= 305MB；
# btrfs 数据卷把冷启空载 p50 从 275 顶到 286（+11MB），RFC 原文典型值 280 守不住，按 D17 上调
# 用法: bash mem-distribution.sh [次数] [out-dir]
set -uo pipefail
source "$(dirname "$0")/lib.sh"

N="${1:-7}"
OUT="${2:-$OUT_DIR/memdist-$(new_run_id)}"
mkdir -p "$OUT"

# 冷启分布只要空载：让 collect.sh 走 MEMDIST=1 最小模式（跳过全部探针套件）
export MEMDIST=1
export BOOT_TIMEOUT_KVM="${BOOT_TIMEOUT_KVM:-600}"

VALUES=()
for i in $(seq 1 "$N"); do
  d="$OUT/boot-$i"
  mkdir -p "$d"
  log "第 $i/$N 次冷启动"
  if ! bash "$QCI/run-qemu.sh" "$d" 4096 >"$d/run.log" 2>&1; then
    log "第 $i 次启动失败，见 $d/run.log"
    continue
  fi
  python3 "$QCI/parse-report.py" "$d" >/dev/null 2>&1 || true
  v=$(python3 -c "
import json,sys
try:
    m=json.load(open(sys.argv[1]))
    print(m.get('memory',{}).get('used_mb',''))
except Exception:
    print('')
" "$d/metrics.json" 2>/dev/null)
  if [ -n "$v" ]; then VALUES+=("$v"); log "  used=${v}MB"; else log "  第 $i 次没有解析到 used"; fi
done

if [ "${#VALUES[@]}" -eq 0 ]; then die "一次都没采到，见 $OUT"; fi

STATS=$(printf '%s\n' "${VALUES[@]}" | python3 -c '
import sys, statistics as st, json
vals = sorted(int(x) for x in sys.stdin.read().split())
def pct(p):
    if len(vals) == 1: return vals[0]
    k = (len(vals) - 1) * p
    lo, hi = int(k), min(int(k) + 1, len(vals) - 1)
    return vals[lo] + (vals[hi] - vals[lo]) * (k - lo)
print(json.dumps({
    "n": len(vals),
    "values": vals,
    "min": min(vals),
    "max": max(vals),
    "p50": round(pct(0.50), 1),
    "p95": round(pct(0.95), 1),
    "mean": round(st.mean(vals), 1),
}, ensure_ascii=False))
')

echo "$STATS" >"$OUT/distribution.json"
echo "分布: $STATS"

P50=$(echo "$STATS" | python3 -c 'import json,sys;print(json.load(sys.stdin)["p50"])')
P95=$(echo "$STATS" | python3 -c 'import json,sys;print(json.load(sys.stdin)["p95"])')
# 门槛：RFC 的 280MB 是"典型值(p50)"口径；p95 允许轻微越线（内核 ~110MB 不可回收）
P50_MAX="${P50_MAX:-295}"
P95_MAX="${P95_MAX:-305}"
FAIL=0
python3 -c "import sys; sys.exit(0 if $P50 <= $P50_MAX else 1)" \
  || { echo "FAIL p50=$P50 > $P50_MAX"; FAIL=1; }
python3 -c "import sys; sys.exit(0 if $P95 <= $P95_MAX else 1)" \
  || { echo "FAIL p95=$P95 > $P95_MAX"; FAIL=1; }
echo "gate: p50<=$P50_MAX p95<=$P95_MAX"
[ "$FAIL" = "0" ] && echo "MEM_DISTRIBUTION=PASS" || echo "MEM_DISTRIBUTION=FAIL"
exit "$FAIL"
