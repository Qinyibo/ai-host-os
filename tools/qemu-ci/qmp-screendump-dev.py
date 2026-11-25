#!/usr/bin/env python3
"""QMP screendump with optional display device (for multi-GPU QEMU).

用法: qmp-screendump-dev.py <qmp.sock> <out.ppm> [device] [timeout_s]
device 省略 = QEMU 默认 console。
"""
import json
import os
import socket
import sys
import time


def recv_json(f):
    while True:
        line = f.readline()
        if not line:
            raise RuntimeError("QMP closed")
        line = line.strip()
        if not line:
            continue
        msg = json.loads(line)
        if "return" in msg or "error" in msg or "QMP" in msg:
            return msg


def main():
    sock_path, out = sys.argv[1], sys.argv[2]
    device = sys.argv[3] if len(sys.argv) > 3 and sys.argv[3] != "-" else None
    timeout = float(sys.argv[4]) if len(sys.argv) > 4 else 30.0
    deadline = time.time() + timeout
    while not os.path.exists(sock_path):
        if time.time() > deadline:
            print("no qmp socket", file=sys.stderr)
            return 1
        time.sleep(0.1)
    s = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
    s.connect(sock_path)
    f = s.makefile("rw")
    recv_json(f)
    f.write(json.dumps({"execute": "qmp_capabilities"}) + "\n"); f.flush(); recv_json(f)
    args = {"filename": out}
    if device:
        args["device"] = device
    f.write(json.dumps({"execute": "screendump", "arguments": args}) + "\n"); f.flush()
    reply = recv_json(f)
    if "error" in reply:
        print("screendump error:", reply["error"], file=sys.stderr)
        return 1
    # 等文件出现
    while time.time() < deadline:
        if os.path.exists(out) and os.path.getsize(out) > 0:
            print(out)
            return 0
        time.sleep(0.1)
    print("screendump file not created", file=sys.stderr)
    return 1


if __name__ == "__main__":
    sys.exit(main())
