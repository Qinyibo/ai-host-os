#!/usr/bin/env python3
"""pixel-stats.py —— 六幕截图的唯一判据实现（宿主侧）

用法: pixel-stats.py <png> [more.png ...]         # 列统计（distinct/top/changed_vs_prev）
      pixel-stats.py --gate A.png B.png            # 相邻幕「防同帧」闸门，按 bbox 落点分三级阈值
                                                   # 退出码 0=过 1=同帧/尺寸不同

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
    # ---- 模式二：--gate A.png B.png —— 相邻幕「防同帧」闸门（主判据在 CDP 语义断言里）----
    #
    # 像素差在这套验收里只干一件事：**判断是不是同一帧**。它不是「变化够不够大」的证据，
    # 真正证明状态变了的是每幕的语义断言（state 文本 / 关键按钮 / 结果文件字节数 / 页面片段）。
    # 阈值按差异 bbox 的落点分三级，避免「整屏变化」和「只改一张卡片内部」用同一个数：
    #   ① bbox 覆盖 >50% 屏幕          → >50000（整屏级重排：切桌面/开面板）
    #   ② bbox 完全落在一个已知容器内  → >5000 （只改卡片内部：徽章/按钮/结果区；面板 900×620 @190,90）
    #   ③ 其余中间态                   → >20000
    # 规则由 Chief 2026-11-26 批准；改阈值前先想清楚这三级是不是真的对应三种画面语义。
    if len(sys.argv) == 4 and sys.argv[1] == "--gate":
        a = Image.open(sys.argv[2]).convert("RGB")
        b = Image.open(sys.argv[3]).convert("RGB")
        n, bbox = changed_px(a, b)
        if n is None or bbox is None:
            print(f"changed_px={n} bbox={bbox} → 尺寸不同/同帧，判 FAIL")
            return 1
        w, h = a.size
        bw, bh = bbox[2] - bbox[0], bbox[3] - bbox[1]
        area = (bw * bh) / (w * h)
        # 已知容器：面板卡片（展开态 900×620 居中 @190,90）。
        # 看板/结果页将来若改回全屏，落进 ①；胶囊收起态用自身矩形。
        containers = [("panel", (190, 90, 1090, 710)), ("capsule", (848, 728, 1268, 792))]
        inside = next((name for name, (x0, y0, x1, y1) in containers
                       if bbox[0] >= x0 and bbox[1] >= y0 and bbox[2] <= x1 and bbox[3] <= y1), None)
        if area > 0.5:
            thr, tier = 50000, "①整屏级"
        elif inside:
            thr, tier = 5000, f"②容器内({inside})"
        else:
            thr, tier = 20000, "③中间态"
        ok = n > thr
        print(f"changed_px={n} bbox={bbox} area={area:.1%} tier={tier} thr={thr} "
              f"{'OK' if ok else 'FAIL'}")
        return 0 if ok else 1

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
    sys.exit(main())
