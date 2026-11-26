#!/usr/bin/env bash
# ime-layer.sh —— 分层定位：fcitx5 正确连上 wayland-1 + Chromium 是否有 text-input + GTK 对照 + QMP 截图
set -uo pipefail
source "$(dirname "$0")/lib.sh"
STATE="$WORK/run/ime"
KEY="$WORK/hot/id_ed25519"
PORT="${IME_SSH_PORT:-2224}"
SSH="ssh -i $KEY -p $PORT -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o ConnectTimeout=8 -o LogLevel=ERROR root@127.0.0.1"
SCP="scp -q -i $KEY -P $PORT -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null"
QMP="$STATE/qmp.sock"

cat > "$STATE/ime-layer-remote.sh" <<'EOS'
set -u
AS() { su -s /bin/bash ai-shell -c "$1"; }

echo "== 1) fcitx5 重启（不用 dbus-run-session，确保 WAYLAND_DISPLAY 真的传进去）=="
pkill -f fcitx5 2>/dev/null; sleep 2
AS "export HOME=/var/lib/ai-shell XDG_RUNTIME_DIR=/run/ai-shell WAYLAND_DISPLAY=wayland-1; env | grep -c WAYLAND_DISPLAY; setsid fcitx5 -d --verbose '*=5' > /tmp/fcitx5.log 2>&1 &"
sleep 6
echo "fcitx5=$(pgrep -xc fcitx5)"
grep -i -e "wayland display" -e "text-input" -e "text_input" -e "input method" /tmp/fcitx5.log 2>/dev/null | head -12

echo "== 2) Chromium 日志里有没有 text-input 对象 =="
grep -c . /tmp/chrome-ime.log 2>/dev/null
grep -i "text" /tmp/chrome-ime.log 2>/dev/null | grep -v -e "context" -e "texture" | head -15

echo "== 3) GTK 对照：装 gtk-3-examples + fcitx5-frontend-gtk3（网络可能不通，60s 上限）=="
timeout 60 bash -c 'DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends gtk-3-examples fcitx5-frontend-gtk3 grim 2>&1 | tail -3' || echo "apt 超时/失败"
command -v gtk3-demo grim

echo "== 4) GTK 打字对照（gtk3-demo 的文本输入 demo 里打 nihao）=="
command -v gtk3-demo >/dev/null 2>&1 && {
  AS "export HOME=/var/lib/ai-shell XDG_RUNTIME_DIR=/run/ai-shell WAYLAND_DISPLAY=wayland-1 GTK_IM_MODULE=fcitx; setsid gtk3-demo --run=entry > /tmp/gtk-demo.log 2>&1 &"
  sleep 6
  echo "gtk3-demo=$(pgrep -fc gtk3-demo)"
} || echo "无 gtk3-demo，跳过 GTK 对照"
EOS
scp_ok=0
for _ in 1 2 3; do $SCP "$STATE/ime-layer-remote.sh" root@127.0.0.1:/tmp/ime-layer.sh && { scp_ok=1; break; }; sleep 1; done
[ "$scp_ok" = "1" ] || { log "scp 失败"; exit 1; }

log "分层定位"
$SSH 'bash /tmp/ime-layer.sh' 2>&1 | sed 's/^/  /'

log "打 nihao + QMP 截图"
python3 "$QCI/qmp-keys.py" "$QMP" "nihao" >/dev/null 2>&1
sleep 3
python3 "$QCI/qmp-screendump.py" "$QMP" "$STATE/shot.ppm" 20 >/dev/null 2>&1
python3 "$QCI/ppm2png.py" "$STATE/shot.ppm" "$STATE/ime.png" >/dev/null 2>&1
ls -l "$STATE/ime.png" 2>/dev/null && log "截图 $STATE/ime.png"
