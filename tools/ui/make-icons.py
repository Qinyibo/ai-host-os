#!/usr/bin/env python3
"""make-icons.py —— 生成桌面「系统图标」PNG（纸色风格），供 /api/icon 兜底使用。

为什么需要它：镜像里 `system-file-manager`（文件管理器）和 `user-desktop`（桌面偏好设置）
只有 **SVG**（Humanity 主题），而桌面背景层 ai-desktop 用 tiny-skia 解码，只认 PNG，
于是这两个槽位退化成了「文 / 设」字母占位，和 ArtCraft / 终端的真图标一半一半。
这里用 Pillow 画两张 64×64 的 PNG 放进 os-image/ui/icons/，由 /api/icon 兜底返回，
让桌面上四个图标**全部是图**、风格统一（配色就是系统纸色 + 墨色）。

用法: python3 tools/ui/make-icons.py            # 写到 os-image/ui/icons/
"""
import os
from PIL import Image, ImageDraw

INK = (36, 36, 36, 255)
ACCENT = (53, 87, 73, 255)
PAPER = (251, 250, 243, 255)
LINE = (185, 173, 142, 255)
S = 256  # 先画大再缩小，得到抗锯齿边缘


def folder() -> Image.Image:
    im = Image.new("RGBA", (S, S), (0, 0, 0, 0))
    d = ImageDraw.Draw(im)
    # 文件夹后片（带标签的上沿）
    d.rounded_rectangle([28, 58, 118, 96], radius=14, fill=ACCENT)
    # 文件夹前片
    d.rounded_rectangle([28, 78, 228, 198], radius=18, fill=ACCENT, outline=INK, width=7)
    # 前片的纸色高光，避免整块死黑
    d.rounded_rectangle([46, 96, 210, 120], radius=8, fill=PAPER)
    return im.resize((64, 64), Image.LANCZOS)


def gear() -> Image.Image:
    im = Image.new("RGBA", (S, S), (0, 0, 0, 0))
    d = ImageDraw.Draw(im)
    cx = cy = S / 2
    # 8 个齿
    for i in range(8):
        tooth = Image.new("RGBA", (S, S), (0, 0, 0, 0))
        td = ImageDraw.Draw(tooth)
        td.rounded_rectangle([cx - 22, 26, cx + 22, 76], radius=8, fill=ACCENT, outline=INK, width=6)
        im.alpha_composite(tooth.rotate(i * 45, resample=Image.BICUBIC, center=(cx, cy)))
    # 齿圈 + 中心孔
    d.ellipse([cx - 74, cy - 74, cx + 74, cy + 74], fill=ACCENT, outline=INK, width=8)
    d.ellipse([cx - 30, cy - 30, cx + 30, cy + 30], fill=PAPER, outline=INK, width=7)
    return im.resize((64, 64), Image.LANCZOS)


def main() -> None:
    here = os.path.dirname(os.path.abspath(__file__))
    root = os.path.abspath(os.path.join(here, "..", ".."))
    out = os.path.join(root, "os-image", "ui", "icons")
    os.makedirs(out, exist_ok=True)
    for name, im in (("system-file-manager", folder()), ("user-desktop", gear())):
        path = os.path.join(out, name + ".png")
        im.save(path)
        print(f"{path}  {im.size[0]}x{im.size[1]}  {os.path.getsize(path)} bytes")


if __name__ == "__main__":
    main()
