#!/usr/bin/env bash
# 自动验收 run-local 的窗口路径：起 VM → 等 QMP → 发键盘命令 → 截屏 → 优雅关机。
# 与 ci.sh 完全分开，只用于人工可复现的"能看见、能敲"证明。
set -uo pipefail
source "$(dirname "$0")/lib.sh"

STATE="$WORK/run/local-demo"
OUT="${1:-$REPO/docs/evidence}"
mkdir -p "$OUT"
rm -f "$STATE/qmp.sock" "$STATE/serial.log"
: >"$STATE/serial.log"

log "启动 run-local（GTK/WSLg）"
nohup bash "$QCI/run-local.sh" >"$STATE/run-local.out" 2>&1 &
QPID=$!

for _ in $(seq 1 120); do
  [ -S "$STATE/qmp.sock" ] && break
  sleep 0.5
done
[ -S "$STATE/qmp.sock" ] || { tail -20 "$STATE/run-local.out"; die "QMP socket 未出现"; }

# 等 guest 到登录提示符
for _ in $(seq 1 120); do
  grep -aq 'root@ai-host-ci' "$STATE/serial.log" 2>/dev/null && break
  grep -aq 'login:' "$STATE/serial.log" 2>/dev/null && break
  sleep 0.5
done
sleep 3

QMP_SNAP() { # $1=输出文件
  python3 - "$STATE/qmp.sock" "$1" <<'PY'
import json, socket, sys, time
sock, out = sys.argv[1], sys.argv[2]
s = socket.socket(socket.AF_UNIX); s.connect(sock); f = s.makefile('rwb')
def rd():
    while True:
        line = f.readline()
        if not line: return None
        m = json.loads(line)
        if 'return' in m or 'error' in m: return m
f.write(json.dumps({'execute': 'qmp_capabilities'}).encode() + b'\n'); f.flush(); rd()
f.write(json.dumps({'execute': 'screendump', 'arguments': {'filename': out}}).encode() + b'\n'); f.flush()
r = rd()
time.sleep(0.8)
print(r)
PY
}

log "截图 1：登录/提示符"
QMP_SNAP "$STATE/screen1.ppm"
python3 "$QCI/ppm2png.py" "$STATE/screen1.ppm" "$OUT/demo-01-login.png" >/dev/null
cp "$OUT/demo-01-login.png" "$OUT/demo-01-login.png" 2>/dev/null || true

log "发键盘：cat /ai/system/info"
python3 "$QCI/qmp-keys.py" "$STATE/qmp.sock" "cat /ai/system/info" --enter
sleep 3
log "截图 2：命令输出"
QMP_SNAP "$STATE/screen2.ppm"
python3 "$QCI/ppm2png.py" "$STATE/screen2.ppm" "$OUT/demo-02-command.png" >/dev/null

log "发键盘：poweroff"
python3 "$QCI/qmp-keys.py" "$STATE/qmp.sock" "poweroff" --enter
sleep 5
kill "$QPID" 2>/dev/null
pkill -f "qemu-system-x86_64.*local-demo" 2>/dev/null

ls -l "$OUT"/demo-0*.png
echo "下面是串口里 last 的几行，用于确认命令真的执行了："
grep -a 'total_mb\|kernel\|hostname' "$STATE/serial.log" | tail -5 || true
