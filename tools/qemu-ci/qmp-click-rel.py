#!/usr/bin/env python3
"""qmp-click-rel.py —— 用相对指针（PS/2 鼠标，QEMU 的默认输入设备）点到绝对坐标。

为什么不用 input-send-event 的 abs：Q35 上默认输入设备是 PS/2 相对鼠标，abs 事件会被静默丢掉；
显式指定 usb-tablet 的 device 参数会让本机这个 QEMU 版本在 QOM 查找里崩掉
（Property 'qemu-fixed-text-console.device' not found）。所以改用相对移动：
先往左上打满（回到 0,0），再按 1:1 走到目标（sway 里已把 accel_profile 设成 flat、accel=0）。

用法: qmp-click-rel.py <qmp.sock> <x> <y> [clicks=1]
"""
import json, socket, sys, time

sock, x, y = sys.argv[1], int(sys.argv[2]), int(sys.argv[3])
clicks = int(sys.argv[4]) if len(sys.argv) > 4 else 1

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
    """分几步发，避免一次性大跳被指针加速/裁剪丢掉。"""
    sx, sy = dx / steps, dy / steps
    for _ in range(steps):
        send({"execute": "input-send-event",
              "arguments": {"events": [{"type": "rel", "data": {"axis": "x", "value": int(sx)}},
                                       {"type": "rel", "data": {"axis": "y", "value": int(sy)}}]}})
        time.sleep(0.01)


send({"execute": "qmp_capabilities"})
rel(-4000, -4000)      # 打满左上角 = (0,0)
time.sleep(0.35)       # 等合成器把指针送进 surface（太快的话第一次按下会被丢掉）
rel(x, y)              # 1:1 走到目标
time.sleep(0.25)
for _ in range(clicks):
    send({"execute": "input-send-event",
          "arguments": {"events": [{"type": "btn", "data": {"down": True, "button": "left"}}]}})
    time.sleep(0.10)
    send({"execute": "input-send-event",
          "arguments": {"events": [{"type": "btn", "data": {"down": False, "button": "left"}}]}})
    time.sleep(0.22)
print(f"clicked rel -> ({x},{y}) x{clicks}")
