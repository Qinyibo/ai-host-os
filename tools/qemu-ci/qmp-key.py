#!/usr/bin/env python3
"""通过 QMP 按单个物理键（qcode），如 esc / ret / spc / tab。

qmp-keys.py 只能"打字"（输入文本），按不了功能键；桌面视图切换需要真 Esc。
用法: qmp-key.py <qmp.sock> esc
"""
import json
import socket
import sys
import time


def main():
    sock_path, key = sys.argv[1], sys.argv[2]
    s = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
    s.connect(sock_path)
    s.settimeout(5)

    def recv_json():
        buf = b""
        while b"\n" not in buf:
            chunk = s.recv(4096)
            if not chunk:
                break
            buf += chunk
        return json.loads(buf.split(b"\n", 1)[0])

    recv_json()  # greeting
    s.sendall(b'{"execute":"qmp_capabilities"}\n')
    recv_json()
    s.sendall((json.dumps({"execute": "send-key", "arguments": {
        "keys": [{"type": "qcode", "data": key}], "hold-time": 100}}) + "\n").encode())
    recv_json()
    time.sleep(0.1)
    s.close()


if __name__ == "__main__":
    main()
