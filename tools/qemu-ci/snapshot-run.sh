#!/usr/bin/env bash
# 快照跑一轮 demo：从仓库快照执行，避免「bash 读脚本时文件被并发改写」直接报
# "error reading input file: No data available" 把整轮打断。
#   bash tools/qemu-ci/snapshot-run.sh
set -uo pipefail
SRC=/mnt/d/AI-Host-OS
TS=$(date +%Y%m%dT%H%M%S)
SNAP=/srv/ai-host-os/repo-snap
OUT=/srv/ai-host-os/run/snap-$TS
LOG=/srv/ai-host-os/run/snap-$TS.log

rm -rf "$SNAP"; mkdir -p "$SNAP/tools" "$SNAP/os-image" "$OUT"
cp -a "$SRC/tools/qemu-ci" "$SNAP/tools/"
cp -a "$SRC/os-image/ui" "$SRC/os-image/bin" "$SNAP/os-image/"
mkdir -p "$SNAP/os-image/systemd"
cp -a "$SRC/os-image/systemd/units" "$SNAP/os-image/systemd/"

T0=$(date +%s)
{
  echo "start $(date -Is)"
  echo "snapshot $SNAP"
  REPO="$SNAP" WORK=/srv/ai-host-os DEMO_OUT_DIR="$OUT" DEMO_JSON="$OUT/demo-flow.json" \
    bash "$SNAP/tools/qemu-ci/demo-flow.sh"
  rc=$?
  echo "end $(date -Is)"
  echo "elapsed_s $(( $(date +%s) - T0 ))"
  echo "exit_code $rc"
} >"$LOG" 2>&1
rc=$(sed -n 's/^exit_code //p' "$LOG" | tail -1)

echo "== 日志 $LOG =="
grep -E 'PIXELS|diff 上一幕|FAIL|PASS|state=|final ->|elapsed_s|exit_code|result file' "$LOG" | tail -30
echo "== 本轮截图（sha16 + distinct + 主色 + 与上一幕差异像素）=="
python3 - "$OUT" <<'PY'
import sys, pathlib, hashlib
from PIL import Image, ImageChops
d = pathlib.Path(sys.argv[1]); prev = None; seen = {}
for p in sorted(d.glob('*.png')):
    b = p.read_bytes(); h = hashlib.sha256(b).hexdigest()[:16]
    im = Image.open(p).convert('RGB'); cols = im.getcolors(1 << 24) or []
    cols.sort(reverse=True); top = cols[0][0] / (im.width * im.height)
    if prev is None:
        ch = 'first'
    else:
        diff = ImageChops.difference(prev, im); bbox = diff.getbbox()
        ch = '0px bbox=None' if bbox is None else f"{sum(1 for q in diff.getdata() if q != (0,0,0))}px bbox={bbox}"
    dup = ' DUP=' + seen[h] if h in seen else ''
    seen.setdefault(h, p.name)
    print(f"{p.name:26s} sha16={h} distinct={len(cols):5d} top={top:6.1%} changed={ch}{dup}")
    prev = im
PY
echo "OUT=$OUT"
exit "${rc:-1}"
