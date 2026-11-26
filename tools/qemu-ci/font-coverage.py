#!/usr/bin/env python3
"""检查 TTF 的 cmap 是否覆盖给定码位（不依赖 fontTools）。"""
import struct, sys

def tables(path):
    d = open(path, 'rb').read()
    num = struct.unpack('>H', d[4:6])[0]
    out = {}
    for i in range(num):
        off = 12 + i * 16
        tag = d[off:off+4].decode('latin1')
        o, l = struct.unpack('>II', d[off+8:off+16])
        out[tag] = (o, l)
    return d, out

def cmap_codepoints(d, cmap_off):
    n = struct.unpack('>H', d[cmap_off+2:cmap_off+4])[0]
    best = None
    for i in range(n):
        pid, eid, off = struct.unpack('>HHI', d[cmap_off+4+i*8: cmap_off+12+i*8])
        fmt = struct.unpack('>H', d[cmap_off+off: cmap_off+off+2])[0]
        if fmt == 4 and (pid, eid) in ((3, 1), (0, 3), (0, 4)):
            best = cmap_off + off
    cps = set()
    if best is None:
        return cps
    segx2 = struct.unpack('>H', d[best+6:best+8])[0]
    seg = segx2 // 2
    ends = struct.unpack('>%dH' % seg, d[best+14: best+14+segx2])
    starts = struct.unpack('>%dH' % seg, d[best+16+segx2: best+16+2*segx2])
    for s, e in zip(starts, ends):
        if e == 0xFFFF and s == 0xFFFF:
            continue
        for cp in range(s, min(e, 0xFFFE) + 1):
            cps.add(cp)
    return cps

path = sys.argv[1]
d, t = tables(path)
cps = cmap_codepoints(d, t['cmap'][0])
print(f"{path}: glyph 映射码位数={len(cps)}")
for ch in sys.argv[2:]:
    cp = ord(ch)
    print(f"  {ch} U+{cp:04X}: {'OK' if cp in cps else 'MISSING'}")
