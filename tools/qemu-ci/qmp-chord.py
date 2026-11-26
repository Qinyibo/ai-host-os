#!/usr/bin/env python3
"""qmp-chord.py —— 发一个组合键（例如 Super+Shift+Q 关窗口）。
用法: qmp-chord.py <qmp.sock> q [meta_l] [shift]
"""
import json, socket, sys, time

sock, key = sys.argv[1], sys.argv[2]
mods = sys.argv[3:]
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

send({"execute": "qmp_capabilities"})
keys = [{"type": "qcode", "data": m} for m in mods] + [{"type": "qcode", "data": key}]
send({"execute": "send-key", "arguments": {"keys": keys}})
time.sleep(0.05)
print("sent", "+".join(mods + [key]))
