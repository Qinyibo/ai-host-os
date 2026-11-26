#!/usr/bin/env bash
# ime-x11-e2e.sh —— IME 最后一条路：sway 的 Xwayland + X11 版 Chromium + fcitx5(XIM)
#
# 用法：bash tools/qemu-ci/ime-x11-e2e.sh <ssh端口> <qmp socket>
# 前提：目标 VM 里 sway 已在跑（demo-flow 的桌面会话 / sway-ime-spike 都可以）
#
# 判定：打 nihao 出现候选并上屏中文 = 通；仍出拉丁字母 = 记 Q3b 定案
set -uo pipefail
source "$(dirname "$0")/lib.sh"

KEY="$WORK/hot/id_ed25519"
SSH_PORT="${1:-2224}"
QMP_SOCK="${2:-$WORK/run/demo-flow/qmp.sock}"
OUT="$REPO/docs/evidence"
STATE="$WORK/run/ime-x11"
mkdir -p "$STATE" "$OUT"
SSH="ssh -i $KEY -p $SSH_PORT -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o ConnectTimeout=8 -o LogLevel=ERROR root@127.0.0.1"

shot() {
  python3 "$QCI/qmp-screendump.py" "$QMP_SOCK" "$STATE/shot.ppm" 20 >/dev/null 2>&1
  python3 "$QCI/ppm2png.py" "$STATE/shot.ppm" "$OUT/$1.png" >/dev/null 2>&1
  log "截图 $OUT/$1.png"
}

log "== 1) Xwayland + X11 Chromium 打一个输入框窗口"
$SSH bash -s <<'EOF' 2>&1 | tail -6
set -u
ps -eo args | grep -q '[s]way -c' || { echo "NO_SWAY"; exit 1; }
pgrep -x Xwayland >/dev/null 2>&1 && echo "xwayland=running" || echo "xwayland=missing"
su -s /bin/bash ai-shell -c 'export HOME=/var/lib/ai-shell XDG_RUNTIME_DIR=/run/ai-shell WAYLAND_DISPLAY=wayland-1; setsid /opt/chromium-full/chrome-linux/chrome --ozone-platform=wayland --disable-gpu --app=http://127.0.0.1:$(cat /run/ai-host/ui.port)/ --user-data-dir=/var/lib/ai-shell/ime-base --no-first-run >/tmp/ime-base.log 2>&1 &' || true
sleep 2
su -s /bin/bash ai-shell -c 'export HOME=/var/lib/ai-shell XDG_RUNTIME_DIR=/run/ai-shell DISPLAY=:0 GTK_IM_MODULE=fcitx QT_IM_MODULE=fcitx XMODIFIERS=@im=fcitx GOOGLE_API_KEY=no; setsid /opt/chromium-full/chrome-linux/chrome --ozone-platform=x11 --disable-gpu --app="data:text/html,<body style=background:%23fff><input autofocus style=font-size:40px;width:90%>" --user-data-dir=/var/lib/ai-shell/ime-x11 --no-first-run >/tmp/ime-x11.log 2>&1 &'
sleep 10
echo "x11_chrome=$(pgrep -fc 'ozone-platform=x11' || true)"
pgrep -x fcitx5 >/dev/null && echo "fcitx5=running" || echo "fcitx5=missing"
EOF

shot ime-x11-01-window

log "== 2) 打 nihao（逐键 0.4s）"
for k in n i h a o; do python3 "$QCI/qmp-keys.py" "$QMP_SOCK" "$k" >/dev/null 2>&1; sleep 0.4; done
sleep 2
shot ime-x11-02-candidates

log "== 3) 空格/1 选词"
python3 "$QCI/qmp-keys.py" "$QMP_SOCK" " " >/dev/null 2>&1
sleep 2
shot ime-x11-03-committed

log "产物：$OUT/ime-x11-0{1,2,3}.png"
