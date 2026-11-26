#!/usr/bin/env bash
# 现场取证（本轮自建，用完删）：截图数字 + JSON + 当前 run 的输出指向
set -u
cd /mnt/d/AI-Host-OS
echo "== 截图数字（当前 docs/evidence/demo-flow）=="
python3 - <<'PY'
import pathlib, hashlib
from PIL import Image
d = pathlib.Path('/mnt/d/AI-Host-OS/docs/evidence/demo-flow')
files = sorted(d.glob('*.png'))
seen = {}
for p in files:
    b = p.read_bytes()
    h = hashlib.sha256(b).hexdigest()[:16]
    im = Image.open(p).convert('RGB')
    cols = im.getcolors(1 << 24) or []
    cols.sort(reverse=True)
    top = cols[0][0] / (im.width * im.height)
    dup = ' DUP-of=' + seen[h] if h in seen else ''
    seen.setdefault(h, p.name)
    print(f"{p.name:26s} sha16={h} distinct={len(cols):5d} top={top:6.1%}{dup}")
PY
echo "== demo-flow.json =="
cat docs/evidence/demo-flow.json 2>/dev/null | head -40
echo "== 当前 demo-flow 进程输出指向 =="
for p in $(pgrep -f 'tools/qemu-ci/demo-flow.sh'); do
  echo "pid $p -> $(readlink /proc/$p/fd/1 2>/dev/null) | $(readlink /proc/$p/fd/2 2>/dev/null)"
done
