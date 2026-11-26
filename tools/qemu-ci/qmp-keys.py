#!/usr/bin/env python3
"""通过 QMP 给 guest 发键盘输入（真实按键，含 shift 组合）。

QEMU 的 send-key 需要把 shift 和基础键分成两个 qcode 一起按，不能写 "shift-x"。
用法: qmp-keys.py <qmp.sock> "cat /ai/system/info" [--enter]
"""
import json
import socket
import sys
import time

BASE = {
    " ": "spc", "-": "minus", "=": "equal", "/": "slash", ".": "dot", ",": "comma",
    ";": "semicolon", "'": "apostrophe", "[": "bracket_left", "]": "bracket_right",
    "\\": "backslash", "`": "grave_accent",
}
SHIFTED = {
    "_": "minus", ":": "semicolon", '"': "apostrophe", "(": "9", ")": "0", "*": "8",
    "|": "backslash", "$": "4", "!": "1", "{": "bracket_left", "}": "bracket_right",
    "<": "comma", ">": "dot", "?": "slash", "&": "7", "+": "equal", "@": "2",
    "#": "3", "%": "5", "^": "6", "~": "grave_accent",
}
# 具名键：整串匹配时只发一次（Esc 用来切 shell 的待机看板）
NAMED = {"esc": "esc", "escape": "esc", "tab": "tab", "enter": "ret", "space": "spc",
         "backspace": "backspace", "bsp": "backspace", "shift": "shift", "ctrl": "ctrl"}


def codes_for(ch: str):
    """返回要同时按下的 qcode 列表。"""
    if ch.islower() or ch.isdigit():
        return [ch]
    if ch.isupper():
        return ["shift", ch.lower()]
    if ch in SHIFTED:
        return ["shift", SHIFTED[ch]]
    if ch in BASE:
        return [BASE[ch]]
    return None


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
    if text in NAMED:
        send({"execute": "send-key",
              "arguments": {"keys": [{"type": "qcode", "data": NAMED[text]}]}})
        print("sent", text)
        return
    for ch in text:
        codes = codes_for(ch)
        if not codes:
            continue
        send({"execute": "send-key",
              "arguments": {"keys": [{"type": "qcode", "data": c} for c in codes]}})
        time.sleep(0.05)
    if "--enter" in sys.argv:
        send({"execute": "send-key", "arguments": {"keys": [{"type": "qcode", "data": "ret"}]}})
    print("sent", len(text), "keys")


if __name__ == "__main__":
    main()
