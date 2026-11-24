#!/usr/bin/env python3
"""通过 QMP unix socket 让 QEMU 截屏（PPM）。

用法: qmp-screendump.py <qmp.sock> <out.ppm> [timeout_s]
"""
import json
import os
import socket
import sys
import time


def recv_json(sock_file):
    while True:
        line = sock_file.readline()
        if not line:
            raise RuntimeError("QMP 连接被关闭")
        line = line.strip()
        if not line:
            continue
        msg = json.loads(line)
        # 事件消息没有 return，跳过
        if "return" in msg or "error" in msg or "QMP" in msg:
            return msg


def main():
    if len(sys.argv) < 3:
        print(__doc__, file=sys.stderr)
        return 2
    sock_path, out_ppm = sys.argv[1], sys.argv[2]
    timeout = float(sys.argv[3]) if len(sys.argv) > 3 else 30.0

    deadline = time.time() + timeout
    while not os.path.exists(sock_path):
        if time.time() > deadline:
            print(f"QMP socket 未出现: {sock_path}", file=sys.stderr)
            return 1
        time.sleep(0.1)

    s = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
    s.connect(sock_path)
    f = s.makefile("rwb")
    greeting = recv_json(f)  # {"QMP": {...}}
    if "QMP" not in greeting:
        print("未收到 QMP 问候", file=sys.stderr)
        return 1

    f.write(json.dumps({"execute": "qmp_capabilities"}).encode() + b"\n")
    f.flush()
    recv_json(f)

    f.write(json.dumps({
        "execute": "screendump",
        "arguments": {"filename": out_ppm},
    }).encode() + b"\n")
    f.flush()
    resp = recv_json(f)
    if "error" in resp:
        print(f"screendump 失败: {resp['error']}", file=sys.stderr)
        return 1

    # screendump 是异步的，等文件落盘
    for _ in range(100):
        if os.path.exists(out_ppm) and os.path.getsize(out_ppm) > 0:
            print(out_ppm)
            return 0
        time.sleep(0.1)
    print("screendump 文件未生成", file=sys.stderr)
    return 1


if __name__ == "__main__":
    sys.exit(main())
