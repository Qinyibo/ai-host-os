#!/usr/bin/env python3
# H2 spike 用：记账代理（SOCKS5 + HTTP 两种入口，端口 18080）+ 固定内容源（127.0.0.1:18081）。
#
# 设计要点：
#   - 代理不真的连目标主机，而是把任何请求都转到本地固定内容源 —— 这样"能不能拿到 PROXIED-OK"
#     就是"请求有没有经过代理"的判据；目标域名（*.test）本来不可解析，直连必失败。
#   - 每来一个连接就记一行 LOG，供 A 命中 / B 不命中的交叉验证。
import os, socket, sys, threading
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

DIR = os.environ.get("H2_DIR", "/tmp/h2")
LOG_PATH = os.path.join(DIR, "proxy.log")
PID_PATH = os.path.join(DIR, "proxy.pid")
PROXY_PORT = int(os.environ.get("H2_PROXY_PORT", "18080"))
ORIGIN_PORT = int(os.environ.get("H2_ORIGIN_PORT", "18081"))
BODY = (b"<html><head><title>PROXIED-OK</title></head>"
        b"<body>PROXIED-OK</body></html>")

_log = open(LOG_PATH, "a", buffering=1)


def log(*parts):
    _log.write(" ".join(str(p) for p in parts) + "\n")


class Origin(BaseHTTPRequestHandler):
    def do_GET(self):
        self.send_response(200)
        self.send_header("Content-Type", "text/html")
        self.send_header("Content-Length", str(len(BODY)))
        self.end_headers()
        self.wfile.write(BODY)

    def log_message(self, *a):
        pass


def relay(src, dst):
    try:
        while True:
            data = src.recv(65536)
            if not data:
                break
            dst.sendall(data)
    except Exception:
        pass
    finally:
        try:
            dst.shutdown(socket.SHUT_WR)
        except Exception:
            pass


def pipe(a, b):
    threading.Thread(target=relay, args=(b, a), daemon=True).start()
    relay(a, b)
    try:
        a.close()
    except Exception:
        pass
    try:
        b.close()
    except Exception:
        pass


def read_exact(c, n):
    buf = b""
    while len(buf) < n:
        d = c.recv(n - len(buf))
        if not d:
            raise OSError("eof")
        buf += d
    return buf


def handle(c):
    try:
        c.settimeout(15)
        first = c.recv(1)
        if not first:
            c.close()
            return
        if first == b"\x05":
            nm = read_exact(c, 1)[0]
            read_exact(c, nm)                      # methods
            c.sendall(b"\x05\x00")                 # no auth
            ver, cmd, _rsv, atyp = read_exact(c, 4)
            if atyp == 3:
                ln = read_exact(c, 1)[0]
                host = read_exact(c, ln).decode("latin1")
            elif atyp == 1:
                host = socket.inet_ntoa(read_exact(c, 4))
            else:
                host = socket.inet_ntop(socket.AF_INET6, read_exact(c, 16))
            port = int.from_bytes(read_exact(c, 2), "big")
            log("SOCKS5", host, port)
            c.sendall(b"\x05\x00\x00\x01\x00\x00\x00\x00\x00\x00")
            up = socket.create_connection(("127.0.0.1", ORIGIN_PORT), timeout=5)
            pipe(c, up)
            return
        # HTTP proxy 分支
        buf = first
        while b"\r\n\r\n" not in buf:
            d = c.recv(65536)
            if not d:
                break
            buf += d
        line = buf.split(b"\r\n", 1)[0].decode("latin1")
        parts = line.split(" ")
        target = parts[1] if len(parts) > 1 else ""
        if line.startswith("CONNECT"):
            log("HTTP-CONNECT", target)
            c.sendall(b"HTTP/1.1 200 Connection established\r\n\r\n")
            up = socket.create_connection(("127.0.0.1", ORIGIN_PORT), timeout=5)
            pipe(c, up)
        else:
            log("HTTP-GET", target)
            up = socket.create_connection(("127.0.0.1", ORIGIN_PORT), timeout=5)
            up.sendall(b"GET / HTTP/1.1\r\nHost: probe\r\nConnection: close\r\n\r\n")
            pipe(c, up)
    except Exception as e:
        log("ERR", repr(e))
        try:
            c.close()
        except Exception:
            pass


def main():
    os.makedirs(DIR, exist_ok=True)
    open(PID_PATH, "w").write(str(os.getpid()))
    log("PROXY_START", PROXY_PORT)
    print(f"proxy listening 127.0.0.1:{PROXY_PORT}, origin 127.0.0.1:{ORIGIN_PORT}", flush=True)
    threading.Thread(
        target=ThreadingHTTPServer(("127.0.0.1", ORIGIN_PORT), Origin).serve_forever,
        daemon=True,
    ).start()
    s = socket.socket()
    s.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
    s.bind(("127.0.0.1", PROXY_PORT))
    s.listen(128)
    while True:
        conn, _ = s.accept()
        threading.Thread(target=handle, args=(conn,), daemon=True).start()


if __name__ == "__main__":
    main()
