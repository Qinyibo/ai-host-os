#!/usr/bin/env python3
"""qmp-click.py —— 通过 QMP 真点一下（绝对坐标），用于点开始按钮这类操作。

用法: qmp-click.py <qmp.sock> <x> <y> [屏幕宽 1280] [屏幕高 800]
"""
import json
import socket
import sys
import time


def main():
    sock_path, x, y = sys.argv[1], int(sys.argv[2]), int(sys.argv[3])
    w = int(sys.argv[4]) if len(sys.argv) > 4 else 1280
    h = int(sys.argv[5]) if len(sys.argv) > 5 else 800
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
        send({"execute": "input-send-event", "arguments": {"events": [ev]}})
        time.sleep(0.05)
    print(f"clicked {x},{y} -> abs {ax},{ay}")
    s.close()


if __name__ == "__main__":
    main()
