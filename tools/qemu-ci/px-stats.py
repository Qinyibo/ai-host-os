#!/usr/bin/env python3
"""px-stats.py —— 打印截图的 sha256 前 16 位 / distinct colors / 主色占比 / 主色

用法: python3 px-stats.py docs/evidence/demo-flow/*.png
用于 demo 六幕验收：两两 sha 不同、distinct>50、主色占比<90%。
"""
import hashlib
import sys
from collections import Counter

from PIL import Image


def stat(path):
    with open(path, "rb") as f:
        sha = hashlib.sha256(f.read()).hexdigest()[:16]
    im = Image.open(path).convert("RGB")
    px = list(im.getdata())
    cnt = Counter(px)
    total = len(px)
    top_px, top_n = cnt.most_common(1)[0]
    distinct = len(cnt)
    return sha, distinct, top_n / total, top_px, im.size


def main(argv):
    if not argv:
        print("用法: px-stats.py <png> [png...]", file=sys.stderr)
        return 2
    rows = []
    for p in argv:
        try:
            sha, distinct, ratio, top, size = stat(p)
        except Exception as exc:  # noqa: BLE001
            print(f"{p}: ERROR {exc}")
            return 1
        rows.append((p.split("/")[-1], sha, distinct, ratio, top, size))
        print(f"{p}\tsha16={sha}\tdistinct={distinct}\tdominant={ratio:.3f}\ttop={top}\tsize={size[0]}x{size[1]}")
    # 重复帧检查
    seen = {}
    for name, sha, *_ in rows:
        seen.setdefault(sha, []).append(name)
    dups = {k: v for k, v in seen.items() if len(v) > 1}
    if dups:
        print("DUPLICATE:")
        for sha, names in dups.items():
            print(f"  {sha} -> {', '.join(names)}")
    else:
        print("DUPLICATE: none（六张两两不同）")
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
