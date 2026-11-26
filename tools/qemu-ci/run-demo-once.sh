#!/usr/bin/env bash
# run-demo-once.sh —— 跑一轮 demo-flow，产出放到本轮独占目录（不被别人覆盖），并给逐张数字
#   bash tools/qemu-ci/run-demo-once.sh            # 结果在 /srv/ai-host-os/run/demo-runs/<ts>/
#   bash tools/qemu-ci/run-demo-once.sh --reuse    # 复用 display VM
set -uo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
source "$HERE/lib.sh"

TS=$(date +%Y%m%dT%H%M%S)
RUNROOT=${DEMO_RUNROOT:-/srv/ai-host-os/run/demo-runs}
OUT=${DEMO_OUT_DIR:-$RUNROOT/$TS}
LOG=$RUNROOT/$TS.log
mkdir -p "$OUT" "$RUNROOT"

T0=$(date +%s)
{
  echo "start $(date -Is)"
  echo "out_dir $OUT"
  DEMO_OUT_DIR="$OUT" DEMO_JSON="$OUT/demo-flow.json" bash "$HERE/demo-flow.sh" "$@"
  rc=$?
  T1=$(date +%s)
  echo "end $(date -Is)"
  echo "elapsed_s $((T1 - T0))"
  echo "exit_code $rc"
} > "$LOG" 2>&1
rc=$(sed -n 's/^exit_code //p' "$LOG" | tail -1)

echo "== 本轮日志 $LOG =="
grep -E 'PIXELS|PASS|FAIL|空白|elapsed_s|exit_code' "$LOG" | tail -30

# 逐张：sha256 前 16 + distinct colors + 主色占比（只算本轮目录里的文件）
echo "== 本轮截图 =="
python3 - "$OUT" <<'PY'
import sys, pathlib, hashlib
from PIL import Image
d = pathlib.Path(sys.argv[1])
for p in sorted(d.glob("*.png")):
    b = p.read_bytes()
    im = Image.open(p).convert("RGB")
    cols = im.getcolors(1 << 24) or []
    cols.sort(reverse=True)
    top = cols[0][0] / (im.width * im.height)
    print(f"{p.name:26s} sha16={hashlib.sha256(b).hexdigest()[:16]} distinct={len(cols):5d} top={top:6.1%} bytes={len(b)}")
PY
echo "OUT=$OUT"
exit "${rc:-1}"
