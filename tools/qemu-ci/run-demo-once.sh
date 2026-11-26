#!/usr/bin/env bash
# run-demo-once.sh —— 跑一轮 demo-flow 并把耗时/退出码记下来（只跑一次，不循环）
#   bash tools/qemu-ci/run-demo-once.sh            # 结果在 /tmp/demo-final.out
#   bash tools/qemu-ci/run-demo-once.sh --reuse    # 复用 display VM
set -uo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
OUT=${DEMO_OUT:-/tmp/demo-final.out}
T0=$(date +%s)
echo "start $(date -Is)" > "$OUT"
bash "$HERE/demo-flow.sh" "$@" >> "$OUT" 2>&1
rc=$?
T1=$(date +%s)
{
  echo "end $(date -Is)"
  echo "elapsed_s $((T1 - T0))"
  echo "exit_code $rc"
} | tee -a "$OUT"
exit "$rc"
