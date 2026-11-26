#!/usr/bin/env python3
"""make-text-crops.py —— 从整屏截图裁出「正文放大图」，作为"肉眼看得到"的交付证据。

为什么要有它：可读性判据（readability-check.js）证明 DOM 层面正文实色、没被盖住，
但交付图还要让人**一眼能读**。裁两张固定区域的放大图，比让人在 1280×800 里找字更诚实。

面板窗口几何固定 900×620 @ (190,90)（唯一实现见 os-image/bin/ai-panel.sh），
所以裁切框可以写死；面板几何一改，这里要跟着改。

用法:
  make-text-crops.py <整屏.png> <输出目录> 03    # 任务卡明细（允许读取 / 保存位置 / 交还 AI 继续）
  make-text-crops.py <整屏.png> <输出目录> 06    # 项目资料结果正文
"""
import sys

from PIL import Image

PANEL = (190, 90, 900, 620)  # x, y, w, h

# 面板内相对坐标（相对面板左上角），(x0, y0, x1, y1)
BOXES = {
    "03": (10, 15, 890, 410),    # 任务标题 → 等待接管卡 → 交还按钮
    "06": (10, 305, 890, 610),   # 项目资料：文件行 + 结果正文
}


def main() -> int:
    if len(sys.argv) < 4:
        print(__doc__.strip().splitlines()[-3], file=sys.stderr)
        return 2
    full, out_dir, which = sys.argv[1], sys.argv[2], sys.argv[3]
    if which not in BOXES:
        print(f"未知裁切类型 {which}（只支持 03 / 06）", file=sys.stderr)
        return 2
    px, py, pw, ph = PANEL
    rx0, ry0, rx1, ry1 = BOXES[which]
    box = (px + rx0, py + ry0, min(px + rx1, px + pw), min(py + ry1, py + ph))
    name = {"03": "03-scope-text.png", "06": "06-result-text.png"}[which]
    im = Image.open(full).convert("RGB")
    crop = im.crop(box)
    dst = f"{out_dir.rstrip('/')}/{name}"
    crop.save(dst)
    print(f"裁切 {name}：{crop.size[0]}×{crop.size[1]} 来自 {full} 框={box}")
    return 0


if __name__ == "__main__":
    sys.exit(main())
