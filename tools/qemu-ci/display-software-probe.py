#!/usr/bin/env python3
"""display-software-probe.py —— 无 GL 的软件合成路径探针（guest 内跑）

在 /dev/fb0 上直接画：底色 + 底栏 + 一行 5x7 点阵文字「AI HOST OS」。
用途：证明「QEMU 里没有 GL 时，桌面渲染仍能走 DRM dumb buffer/fbdev 纯软件路径」，
为合成器 spike 的 B/C 结论提供可截图的证据（不是成品 UI）。
"""
import mmap
import os
import sys

FB = "/dev/fb0"
FONT = {
    "A": ["01110", "10001", "10001", "11111", "10001", "10001", "10001"],
    "I": ["11111", "00100", "00100", "00100", "00100", "00100", "11111"],
    "H": ["10001", "10001", "10001", "11111", "10001", "10001", "10001"],
    "O": ["01110", "10001", "10001", "10001", "10001", "10001", "01110"],
    "S": ["01111", "10000", "10000", "01110", "00001", "00001", "11110"],
    "T": ["11111", "00100", "00100", "00100", "00100", "00100", "00100"],
    " ": ["00000"] * 7,
}


def main() -> int:
    try:
        w, h = map(int, open("/sys/class/graphics/fb0/virtual_size").read().split(","))
        bpp = int(open("/sys/class/graphics/fb0/bits_per_pixel").read())
    except Exception as e:
        print(f"no fb0: {e}")
        return 1
    print(f"fb {w}x{h} {bpp}bpp")
    bpp_bytes = bpp // 8
    stride = w * bpp_bytes

    def px(r, g, b):
        return bytes([b, g, r, 0]) if bpp_bytes == 4 else bytes([b, g, r])

    paper = px(0xF5, 0xF3, 0xEA)
    bar = px(0xF7, 0xF5, 0xED)
    ink = px(0x28, 0x34, 0x2C)
    accent = px(0x35, 0x57, 0x49)
    line = px(0xD0, 0xCF, 0xC1)

    buf = bytearray(paper * (w * h))
    # 底栏（51px）
    bar_top = h - 51
    for y in range(bar_top, h):
        buf[y * stride:(y + 1) * stride] = bar * w
    buf[(bar_top) * stride:(bar_top + 1) * stride] = line * w
    # 左上角标题条
    for y in range(40, 40 + 90):
        buf[y * stride + 40 * bpp_bytes:(y * stride) + (40 + 420) * bpp_bytes] = accent * 420
    # 点阵文字「AI HOST OS」
    text = "AI HOST OS"
    scale = 8
    x0, y0 = 80, 300
    cx = x0
    for ch in text:
        glyph = FONT.get(ch)
        if not glyph:
            cx += 6 * scale
            continue
        for gy, row in enumerate(glyph):
            for gx, bit in enumerate(row):
                if bit == "1":
                    for dy in range(scale):
                        y = y0 + gy * scale + dy
                        off = y * stride + (cx + gx * scale) * bpp_bytes
                        buf[off:off + scale * bpp_bytes] = ink * scale
        cx += 6 * scale

    fd = os.open(FB, os.O_RDWR)
    try:
        m = mmap.mmap(fd, len(buf))
        m[:] = buf
        m.flush()
    finally:
        os.close(fd)
    print("drawn: paper + bar + accent block + 'AI HOST OS' bitmap text")
    return 0


if __name__ == "__main__":
    sys.exit(main())
