#!/usr/bin/env bash
# ime-probe.sh —— 取 Chromium 的 wayland/text-input 日志 + fcitx5 状态 + 直接 grim 截图
set -uo pipefail
source "$(dirname "$0")/lib.sh"
STATE="$WORK/run/ime"
KEY="$WORK/hot/id_ed25519"
PORT="${IME_SSH_PORT:-2224}"
SSH="ssh -i $KEY -p $PORT -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o ConnectTimeout=8 -o LogLevel=ERROR root@127.0.0.1"
SCP="scp -q -i $KEY -P $PORT -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null"

cat > "$STATE/ime-probe-remote.sh" <<'EOS'
set -u
echo "== A) fcitx5 的 wayland 连接 =="
grep -i -e "wayland display" -e "wayland" /tmp/fcitx5.log 2>/dev/null | head -6
echo "== B) Chromium 日志里的 wayland / text_input / ime 关键行 =="
grep -i -e "text_input" -e "text-input" -e "input_method" -e "InputMethod" /tmp/chrome-ime.log 2>/dev/null | head -20
echo "--- ozone/wayland 初始化 ---"
grep -i -e "ozone" -e "wayland" /tmp/chrome-ime.log 2>/dev/null | head -12
echo "== C) 当前焦点窗口 =="
ls /run/ai-shell/ | head
SWAYSOCK=$(ls /run/ai-shell/sway-ipc.*.sock 2>/dev/null | head -1)
echo "SWAYSOCK=$SWAYSOCK"
echo "== D) grim 截图 =="
command -v grim || echo no-grim
ls -l /usr/local/bin/ai-shot.sh 2>/dev/null || echo no-ai-shot
cat /usr/local/bin/ai-shot.sh 2>/dev/null | head -20
su -s /bin/bash ai-shell -c "export XDG_RUNTIME_DIR=/run/ai-shell WAYLAND_DISPLAY=wayland-1 HOME=/var/lib/ai-shell; grim -o \$(swaymsg -t get_outputs 2>/dev/null | sed -n 's/.*\"name\": \"\\([^\"]*\\)\".*/\\1/p' | head -1) /tmp/shot.png 2>&1; ls -l /tmp/shot.png" 2>&1 | tail -3
EOS
scp_ok=0
for _ in 1 2 3; do $SCP "$STATE/ime-probe-remote.sh" root@127.0.0.1:/tmp/ime-probe.sh && { scp_ok=1; break; }; sleep 1; done
[ "$scp_ok" = "1" ] || { log "scp 失败"; exit 1; }
$SSH 'bash /tmp/ime-probe.sh' 2>&1 | sed 's/^/  /'
$SCP root@127.0.0.1:/tmp/shot.png "$STATE/probe.png" 2>/dev/null && log "截图 $STATE/probe.png"
