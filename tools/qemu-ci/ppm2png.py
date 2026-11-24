#!/usr/bin/env python3
"""PPM(P6) → PNG，纯标准库（不装 ImageMagick）。

用法: ppm2png.py <in.ppm> <out.png>
"""
import struct
import sys
import zlib


def read_ppm(path):
    with open(path, "rb") as fh:
        data = fh.read()
    if not data.startswith(b"P6"):
        raise ValueError("不是 P6 PPM")
    fields = []
    i = 2
    while len(fields) < 3:
        while i < len(data) and data[i] in b" \t\r\n":
            i += 1
        if data[i:i + 1] == b"#":
            while data[i:i + 1] not in (b"\n", b""):
                i += 1
            continue
        j = i
        while j < len(data) and data[j] not in b" \t\r\n":
            j += 1
        fields.append(int(data[i:j]))
        i = j
    i += 1  # 单个空白
    width, height, maxval = fields
    if maxval != 255:
        raise ValueError(f"只支持 maxval=255，收到 {maxval}")
    pixels = data[i:i + width * height * 3]
    if len(pixels) != width * height * 3:
        raise ValueError("像素数据长度不符")
    return width, height, pixels


def png_bytes(width, height, rgb):
    stride = width * 3
    raw = bytearray()
    for y in range(height):
        raw.append(0)  # filter type 0
        raw += rgb[y * stride:(y + 1) * stride]

    def chunk(tag, payload):
        return (struct.pack(">I", len(payload)) + tag + payload
                + struct.pack(">I", zlib.crc32(tag + payload) & 0xFFFFFFFF))

    ihdr = struct.pack(">IIBBBBB", width, height, 8, 2, 0, 0, 0)
    return (b"\x89PNG\r\n\x1a\n"
            + chunk(b"IHDR", ihdr)
            + chunk(b"IDAT", zlib.compress(bytes(raw), 9))
            + chunk(b"IEND", b""))


def main():
    if len(sys.argv) != 3:
        print(__doc__, file=sys.stderr)
        return 2
    width, height, rgb = read_ppm(sys.argv[1])
    with open(sys.argv[2], "wb") as fh:
        fh.write(png_bytes(width, height, rgb))
    print(f"{sys.argv[2]} {width}x{height}")
    return 0


if __name__ == "__main__":
    sys.exit(main())
