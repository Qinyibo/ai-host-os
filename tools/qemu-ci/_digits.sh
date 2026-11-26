#!/usr/bin/env bash
# 本轮数字（本轮自建，用完删）：sha16 + distinct + 主色占比 + 右上角时钟裁图
set -u
D=${1:-}
[ -n "$D" ] || { echo "usage: $0 <run dir>"; exit 2; }
python3 - "$D" <<'PY'
import sys, pathlib, hashlib
from PIL import Image
d = pathlib.Path(sys.argv[1])
seen = {}
for p in sorted(d.glob('*.png')):
    b = p.read_bytes()
    h = hashlib.sha256(b).hexdigest()[:16]
    im = Image.open(p).convert('RGB')
    cols = im.getcolors(1 << 24) or []
    cols.sort(reverse=True)
    top = cols[0][0] / (im.width * im.height)
    dup = ' DUP=' + seen[h] if h in seen else ''
    seen.setdefault(h, p.name)
    print(f"{p.name:26s} sha16={h} distinct={len(cols):5d} top={top:6.1%} size={im.size[0]}x{im.size[1]}{dup}")
    # 右上角时钟区域留证（shell 时钟在右上角）
    w, h2 = im.size
    im.crop((w - 260, 0, w, 70)).save(d / (p.stem + "-clockcrop.png"))
print("clockcrop 已裁：右上角 260x70")
PY
