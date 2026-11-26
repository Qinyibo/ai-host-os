#!/usr/bin/env python3
"""qmp-click-rel.py —— 用 QMP 把指针挪到屏幕绝对坐标再点击。

名字里的 rel 是历史遗留：最早用 PS/2 **相对**事件（rel）模拟移动。用户视角
走查（2026-11-27）发现这条路在现在的 QEMU 上根本不动：

  Q35 + i8042 的 PS/2 鼠标被内核 psmouse 当作 **VMMouse** 探测，QEMU 随即切到
  绝对模式，evdev 上出现两个节点（一个 REL、一个 ABS）。绝对模式下 QEMU 丢掉
  rel 事件，指针停在原位（实测一直是 (100,100)），所有“点击”其实都点在同一个
  点上 —— 这才是“胶囊点不开”“双击只选中”的真因，不是 UI 的问题。

现在改成 **绝对** 事件：`input-send-event` 的 abs 值域 0..32767 映射到整屏
（16384 → 640，32000 → 1250，实测线性）。绝对事件不走指针加速，落点是确定的。

用法: qmp-click-rel.py <qmp.sock> <x> <y> [clicks=1]
      QMP_SCREEN_W / QMP_SCREEN_H 可覆盖屏幕尺寸（默认 1280x800）
      QMP_POINTER=rel 可退回老的相对事件（老 QEMU/没有 abs 设备时）
"""
import json, os, socket, sys, time

sock, x, y = sys.argv[1], int(sys.argv[2]), int(sys.argv[3])
clicks = int(sys.argv[4]) if len(sys.argv) > 4 else 1
W = int(os.environ.get("QMP_SCREEN_W", "1280"))
H = int(os.environ.get("QMP_SCREEN_H", "800"))
MODE = os.environ.get("QMP_POINTER", "abs")

s = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
s.connect(sock); s.settimeout(5)
f = s.makefile("rwb")


def send(cmd):
    f.write(json.dumps(cmd).encode() + b"\n"); f.flush()
    while True:
        line = f.readline()
        if not line:
            return None
        msg = json.loads(line)
        if "return" in msg or "error" in msg:
            return msg


def rel(dx, dy, steps=8):
    """老路径：分几步发相对位移。"""
    sx, sy = dx / steps, dy / steps
    for _ in range(steps):
        send({"execute": "input-send-event",
              "arguments": {"events": [{"type": "rel", "data": {"axis": "x", "value": int(sx)}},
                                       {"type": "rel", "data": {"axis": "y", "value": int(sy)}}]}})
        time.sleep(0.01)


def abs_to(nx, ny):
    """屏幕像素 → QEMU 绝对坐标（0..32767）。"""
    return int(round(nx * 32767 / max(1, W - 1))), int(round(ny * 32767 / max(1, H - 1)))


send({"execute": "qmp_capabilities"})
if MODE == "rel":
    rel(-4000, -4000)      # 打满左上角 = (0,0)
    time.sleep(0.35)
    rel(x, y)
else:
    ax, ay = abs_to(x, y)
    send({"execute": "input-send-event",
          "arguments": {"events": [{"type": "abs", "data": {"axis": "x", "value": ax}},
                                   {"type": "abs", "data": {"axis": "y", "value": ay}}]}})
time.sleep(0.25)   # 等合成器把指针送进 surface（太快的话第一次按下会被丢掉）
for _ in range(clicks):
    send({"execute": "input-send-event",
          "arguments": {"events": [{"type": "btn", "data": {"down": True, "button": "left"}}]}})
    time.sleep(0.10)
    send({"execute": "input-send-event",
          "arguments": {"events": [{"type": "btn", "data": {"down": False, "button": "left"}}]}})
    time.sleep(0.22)
print(f"clicked {MODE} -> ({x},{y}) x{clicks}")
