#!/usr/bin/env bash
# ui-final.sh —— 最后一次：装 foot → 单实例 chrome → F1 开菜单 → 输 term → 回车 → foot 窗口
set -uo pipefail
source "$(dirname "$0")/lib.sh"
STATE="$WORK/run/ui"
OUT="$REPO/docs/evidence/ui"
KEY="$WORK/hot/id_ed25519"
PORT="${UI_SSH_PORT:-2224}"
SSH="ssh -i $KEY -p $PORT -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o ConnectTimeout=6 -o LogLevel=ERROR root@127.0.0.1"
SCP="scp -q -i $KEY -P $PORT -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null"
QMP="$STATE/qmp.sock"
mkdir -p "$OUT"
ssh_run() { local c="$1" o; for _ in 1 2 3; do o=$($SSH "$c" 2>&1) && { printf '%s\n' "$o"; return 0; }; sleep 1; done; printf '%s\n' "$o"; return 0; }
shot() {
  ssh_run 'su -s /bin/bash ai-shell -c "export XDG_RUNTIME_DIR=/run/ai-shell WAYLAND_DISPLAY=wayland-1 HOME=/var/lib/ai-shell; grim -o Virtual-1 /tmp/ui-shot.png" >/dev/null 2>&1; echo ok' >/dev/null
  for _ in 1 2 3; do $SCP root@127.0.0.1:/tmp/ui-shot.png "$OUT/$1.png" >/dev/null 2>&1 && break; sleep 1; done
  python3 "$QCI/pixel-stats.py" "$OUT/$1.png" 2>/dev/null | sed 's/^/  /'
}

cat > "$STATE/final-remote.sh" <<'EOS'
set -u
AS() { su -s /bin/bash ai-shell -c "$1"; }
command -v foot >/dev/null 2>&1 || timeout 90 env DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends foot >/tmp/foot.log 2>&1
echo "foot=$(command -v foot)"
pkill -f chromium-full 2>/dev/null; pkill -f foot 2>/dev/null; sleep 2
UI=$(cat /run/ai-host/ui.port)
AS "export HOME=/var/lib/ai-shell XDG_RUNTIME_DIR=/run/ai-shell WAYLAND_DISPLAY=wayland-1 GOOGLE_API_KEY=no LD_LIBRARY_PATH=/usr/local/lib/ai-host/kiosk-libs; setsid /opt/chromium-full/chrome-linux/chrome --ozone-platform=wayland --disable-gpu --app=http://127.0.0.1:$UI/ --user-data-dir=/var/lib/ai-shell/prof-ui2 --no-first-run --disable-session-crashed-bubble --hide-scrollbars --disable-features=Translate,TranslateUI > /tmp/chrome-ui.log 2>&1 &"
sleep 14
echo "chrome=$(pgrep -fc chromium-full) ui=$UI"
EOS
scp_ok=0
for _ in 1 2 3; do $SCP "$STATE/final-remote.sh" root@127.0.0.1:/tmp/final.sh && { scp_ok=1; break; }; sleep 1; done
[ "$scp_ok" = "1" ] || die "scp 失败"
log "装 foot + 单实例 chrome"
$SSH 'bash /tmp/final.sh' 2>&1 | sed 's/^/  /'

log "1/4 桌面图标"
shot desktop-icons

log "2/4 F1 打开开始菜单"
python3 "$QCI/qmp-key.py" "$QMP" f1 >/dev/null 2>&1
sleep 2
shot start-menu

log "3/4 搜索 term"
python3 "$QCI/qmp-keys.py" "$QMP" "term" >/dev/null 2>&1
sleep 3
shot start-menu-search

log "4/4 回车 → 启动终端"
python3 "$QCI/qmp-key.py" "$QMP" ret >/dev/null 2>&1
sleep 6
ssh_run 'su -s /bin/bash ai-shell -c "export XDG_RUNTIME_DIR=/run/ai-shell WAYLAND_DISPLAY=wayland-1 SWAYSOCK=$(ls /run/ai-shell/sway-ipc.*.sock | head -1); swaymsg -t get_tree 2>/dev/null" | grep -e app_id -e "\"name\"" | head -18' | sed 's/^/  /'
shot app-launched
