#!/usr/bin/env python3
"""pixel-stats.py —— 六幕截图的唯一判据实现（宿主侧）

用法: pixel-stats.py <png> [more.png ...]
输出: name sha16 distinct top% top_rgb size changed_vs_prev(px)

判据（用户定死的硬线，别用别的口径）：
  distinct <= 2  或  top > 95%  → 判空白/失败
distinct 一律用「全图唯一 RGB 数」（set(getdata())），不用 getcolors 的容量参数。
"""
import hashlib
import sys
from collections import Counter

from PIL import Image


def stats(path):
    raw = open(path, "rb").read()
    im = Image.open(path).convert("RGB")
    w, h = im.size
    data = list(im.getdata())
    counter = Counter(data)
    top_rgb, top_cnt = counter.most_common(1)[0]
    return {
        "name": path.rsplit("/", 1)[-1],
        "sha16": hashlib.sha256(raw).hexdigest()[:16],
        "distinct": len(counter),
        "top": top_cnt / (w * h),
        "top_rgb": top_rgb,
        "size": f"{w}x{h}",
        "im": im,
    }


def main():
    rows = [stats(p) for p in sys.argv[1:]]
    prev = None
    for r in rows:
        changed = ""
        if prev is not None:
            a, b = prev["im"], r["im"]
            if a.size == b.size:
                from PIL import ImageChops

                diff = ImageChops.difference(a, b)
                bbox = diff.getbbox()
                if bbox:
                    # 变化像素数：把 bbox 内逐像素比较（bbox 通常远小于整屏）
                    n = sum(1 for p in diff.crop(bbox).getdata() if p != (0, 0, 0))
                    changed = f" changed_vs_prev={n} bbox={bbox}"
                else:
                    changed = " changed_vs_prev=0"
        print(
            f"{r['name']:26s} sha16={r['sha16']} distinct={r['distinct']:5d} "
            f"top={r['top']:6.1%} top_rgb={r['top_rgb']} size={r['size']}{changed}"
        )
        prev = r


if __name__ == "__main__":
    main()
