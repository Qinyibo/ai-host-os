#!/usr/bin/env python3
"""qmp-click.py —— 通过 QMP 真点一下（绝对坐标）。

用法: qmp-click.py <qmp.sock> <x> <y> [屏幕宽 1280] [屏幕高 800] [设备名]

设备名（第 6 个参数，可选）：QEMU 的 input-send-event 不指定 device 时会发给「默认输入设备」，
在 Q35 上默认是 PS/2 鼠标（相对坐标），发 abs 事件会被静默忽略 —— 表现就是「点了没反应」。
所以桌面验收里给 usb-tablet 起了 id=tablet0，点击时必须显式指定它。
"""
import json
import socket
import sys
import time


def main():
    sock_path, x, y = sys.argv[1], int(sys.argv[2]), int(sys.argv[3])
    w = int(sys.argv[4]) if len(sys.argv) > 4 else 1280
    h = int(sys.argv[5]) if len(sys.argv) > 5 else 800
    device = sys.argv[6] if len(sys.argv) > 6 else ""
    ax = int(round(x / w * 32767))
    ay = int(round(y / h * 32767))

    s = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
    s.connect(sock_path)
    s.settimeout(5)
    f = s.makefile("rwb")

    def send(cmd):
        f.write(json.dumps(cmd).encode() + b"\n")
        f.flush()
        while True:
            line = f.readline()
            if not line:
                return None
            msg = json.loads(line)
            if "return" in msg or "error" in msg:
                return msg

    send({"execute": "qmp_capabilities"})
    for ev in (
        {"type": "abs", "data": {"axis": "x", "value": ax}},
        {"type": "abs", "data": {"axis": "y", "value": ay}},
        {"type": "btn", "data": {"down": True, "button": "left"}},
        {"type": "btn", "data": {"down": False, "button": "left"}},
    ):
        args = {"events": [ev]}
        if device:
            args["device"] = device
        send({"execute": "input-send-event", "arguments": args})
        time.sleep(0.05)
    print(f"clicked {x},{y} -> abs {ax},{ay} device={device or 'default'}")
    s.close()


if __name__ == "__main__":
    main()
