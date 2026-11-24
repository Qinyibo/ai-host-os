#!/usr/bin/env python3
"""通过 QMP 给 guest 发键盘输入（用于验证"窗口里能敲命令"）。

用法: qmp-keys.py <qmp.sock> "cat /ai/system/info" [--enter]
"""
import json
import socket
import sys
import time

# QEMU 键名映射（qcode）
MAP = {
    " ": "spc", "-": "minus", "_": "shift-minus", "/": "slash", ".": "dot",
    ",": "comma", ":": "shift-semicolon", ";": "semicolon", "=": "equal",
    "\n": "ret", "\t": "tab", "'": "apostrophe", '"': "shift-apostrophe",
    "(": "shift-9", ")": "shift-0", "*": "shift-8", "|": "shift-backslash",
}


def key_for(ch: str):
    if ch.islower() or ch.isdigit():
        return ch
    if ch.isupper():
        return "shift-" + ch.lower()
    return MAP.get(ch)


def main():
    sock_path, text = sys.argv[1], sys.argv[2]
    s = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
    s.connect(sock_path)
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
    for ch in text:
        key = key_for(ch)
        if not key:
            continue
        send({"execute": "send-key", "arguments": {"keys": [{"type": "qcode", "data": key}]}})
        time.sleep(0.02)
    if "--enter" in sys.argv:
        send({"execute": "send-key", "arguments": {"keys": [{"type": "qcode", "data": "ret"}]}})
    print("sent", len(text), "keys")


if __name__ == "__main__":
    main()
