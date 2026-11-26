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


def changed_px(a, b, threshold=8):
    """changed_px：任一通道 |Δ| > threshold 的像素数（全图，不裁 bbox）。

    这是对外报告的唯一口径（用户/Chief 两边必须对得上）；不要换成「任一像素有差」，
    那会把抗锯齿噪声也算进去，数会大一个数量级。
    """
    from PIL import ImageChops

    if a.size != b.size:
        return None, None
    diff = ImageChops.difference(a, b)
    peak = diff.split()[0]
    for band in diff.split()[1:]:
        peak = ImageChops.lighter(peak, band)
    mask = peak.point(lambda v: 255 if v > threshold else 0)
    bbox = mask.getbbox()
    if bbox is None:
        return 0, None
    return sum(1 for v in mask.getdata() if v), bbox


def main():
    rows = [stats(p) for p in sys.argv[1:]]
    prev = None
    for r in rows:
        changed = ""
        if prev is not None:
            n, bbox = changed_px(prev["im"], r["im"])
            if n is not None:
                changed = f" changed_px={n} bbox={bbox}"
        print(
            f"{r['name']:26s} sha16={r['sha16']} distinct={r['distinct']:5d} "
            f"top={r['top']:6.1%} top_rgb={r['top_rgb']} size={r['size']}{changed}"
        )
        prev = r


if __name__ == "__main__":
    main()
