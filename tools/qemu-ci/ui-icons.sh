#!/usr/bin/env bash
# ui-icons.sh —— 补 pcmanfm（文件管理器）后重拍桌面图标一张
set -uo pipefail
source "$(dirname "$0")/lib.sh"
STATE="$WORK/run/ui"
OUT="$REPO/docs/evidence/ui"
KEY="$WORK/hot/id_ed25519"
PORT="${UI_SSH_PORT:-2224}"
SSH="ssh -i $KEY -p $PORT -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o ConnectTimeout=6 -o LogLevel=ERROR root@127.0.0.1"
SCP="scp -q -i $KEY -P $PORT -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null"
ssh_run() { local c="$1" o; for _ in 1 2 3; do o=$($SSH "$c" 2>&1) && { printf '%s\n' "$o"; return 0; }; sleep 1; done; printf '%s\n' "$o"; return 0; }

log "重注入 ui + 装 pcmanfm"
for _ in 1 2 3; do $SCP -r "$REPO/os-image/ui/." root@127.0.0.1:/usr/share/ai-host/ui/ >/dev/null 2>&1 && break; sleep 1; done
ssh_run 'command -v pcmanfm >/dev/null 2>&1 || timeout 90 env DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends pcmanfm >/tmp/pcmanfm.log 2>&1
  pkill -f chromium-full 2>/dev/null; sleep 2
  UI=$(cat /run/ai-host/ui.port)
  su -s /bin/bash ai-shell -c "export HOME=/var/lib/ai-shell XDG_RUNTIME_DIR=/run/ai-shell WAYLAND_DISPLAY=wayland-1 GOOGLE_API_KEY=no LD_LIBRARY_PATH=/usr/local/lib/ai-host/kiosk-libs; setsid /opt/chromium-full/chrome-linux/chrome --ozone-platform=wayland --disable-gpu --app=http://127.0.0.1:$UI/ --user-data-dir=/var/lib/ai-shell/prof-ui3 --no-first-run --disable-session-crashed-bubble --hide-scrollbars --disable-features=Translate,TranslateUI > /tmp/chrome-ui.log 2>&1 &"
  sleep 14
  echo "chrome=$(pgrep -fc chromium-full) pcmanfm=$(command -v pcmanfm)"' | sed 's/^/  /'

ssh_run 'su -s /bin/bash ai-shell -c "export XDG_RUNTIME_DIR=/run/ai-shell WAYLAND_DISPLAY=wayland-1 HOME=/var/lib/ai-shell; grim -o Virtual-1 /tmp/ui-shot.png" >/dev/null 2>&1; echo shot-ok' >/dev/null
for _ in 1 2 3; do $SCP root@127.0.0.1:/tmp/ui-shot.png "$OUT/desktop-icons.png" >/dev/null 2>&1 && break; sleep 1; done
python3 "$QCI/pixel-stats.py" "$OUT/desktop-icons.png" | sed 's/^/  /'
