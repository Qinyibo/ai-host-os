#!/usr/bin/env bash
# ui-shots-hi.sh —— 在已注入的 UI VM 上出四张验收图（VM 由 ui-shots.sh --boot 起）
set -uo pipefail
source "$(dirname "$0")/lib.sh"
STATE="$WORK/run/ui"
OUT="$REPO/docs/evidence/ui"
KEY="$WORK/hot/id_ed25519"
PORT="${UI_SSH_PORT:-2224}"
CHROME=/opt/chromium-full/chrome-linux/chrome
SSH="ssh -i $KEY -p $PORT -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o ConnectTimeout=6 -o LogLevel=ERROR root@127.0.0.1"
SCP="scp -q -i $KEY -P $PORT -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null"
QMP="$STATE/qmp.sock"
mkdir -p "$OUT"
ssh_run() { local c="$1" o; for _ in 1 2 3; do o=$($SSH "$c" 2>&1) && { printf '%s\n' "$o"; return 0; }; sleep 1; done; printf '%s\n' "$o"; return 0; }
scp_put() { for _ in 1 2 3; do $SCP "$@" >/dev/null 2>&1 && return 0; sleep 1; done; log "scp 失败：$1"; return 1; }
shot() {
  local name="$1"
  ssh_run 'su -s /bin/bash ai-shell -c "export XDG_RUNTIME_DIR=/run/ai-shell WAYLAND_DISPLAY=wayland-1 HOME=/var/lib/ai-shell; grim -o Virtual-1 /tmp/ui-shot.png" >/dev/null 2>&1; ls -l /tmp/ui-shot.png >/dev/null 2>&1 && echo shot-ok' >/dev/null
  for _ in 1 2 3; do $SCP root@127.0.0.1:/tmp/ui-shot.png "$OUT/$name.png" >/dev/null 2>&1 && break; sleep 1; done
  python3 "$QCI/pixel-stats.py" "$OUT/$name.png" 2>/dev/null | sed 's/^/  /'
}

cat > "$STATE/setup.sh" <<'EOS'
set -u
AS() { su -s /bin/bash ai-shell -c "$1"; }
mkdir -p /usr/share/applications
cat > /usr/share/applications/chromium.desktop <<'EOF'
[Desktop Entry]
Type=Application
Name=浏览器
Name[en]=Web Browser
Exec=/opt/chromium-full/chrome-linux/chrome --ozone-platform=wayland %U
Icon=chromium
Categories=Network;WebBrowser;
EOF
chmod 644 /usr/share/applications/chromium.desktop
cat > /usr/share/applications/terminal.desktop <<'EOF'
[Desktop Entry]
Type=Application
Name=Terminal
Name[zh_CN]=终端
Exec=foot
Icon=foot
Categories=System;TerminalEmulator;
EOF
chmod 644 /usr/share/applications/terminal.desktop
pkill -f sway 2>/dev/null; pkill -f chromium-full 2>/dev/null; sleep 1
mkdir -p /home/ai-shell/.config/sway /run/ai-shell
printf 'output * bg #f5f3ea solid_color\ndefault_border pixel 2\n' > /home/ai-shell/.config/sway/config
chown -R ai-shell:ai-shell /home/ai-shell/.config /run/ai-shell
AS "export HOME=/var/lib/ai-shell XDG_RUNTIME_DIR=/run/ai-shell WLR_RENDERER=pixman WLR_DRM_DEVICES=/dev/dri/card0 LIBSEAT_BACKEND=seatd WLR_LIBINPUT_NO_DEVICES=1; setsid sway -c /home/ai-shell/.config/sway/config > /tmp/sway-ui.log 2>&1 &"
sleep 8
UI=$(cat /run/ai-host/ui.port)
AS "export HOME=/var/lib/ai-shell XDG_RUNTIME_DIR=/run/ai-shell WAYLAND_DISPLAY=wayland-1 GOOGLE_API_KEY=no GOOGLE_DEFAULT_CLIENT_ID=no GOOGLE_DEFAULT_CLIENT_SECRET=no LD_LIBRARY_PATH=/usr/local/lib/ai-host/kiosk-libs; setsid /opt/chromium-full/chrome-linux/chrome --ozone-platform=wayland --disable-gpu --app=http://127.0.0.1:$UI/ --user-data-dir=/var/lib/ai-shell/prof-ui --no-first-run --disable-session-crashed-bubble --hide-scrollbars --disable-features=Translate,TranslateUI --lang=zh-CN > /tmp/chrome-ui.log 2>&1 &"
sleep 14
echo "sway=$(pgrep -xc sway) chrome=$(pgrep -fc chromium-full) ui=$UI"
AS "export XDG_RUNTIME_DIR=/run/ai-shell WAYLAND_DISPLAY=wayland-1; swaymsg -t get_tree 2>/dev/null | grep -c app_id"
EOS
scp_ok=0
for _ in 1 2 3; do $SCP "$STATE/setup.sh" root@127.0.0.1:/tmp/setup.sh && { scp_ok=1; break; }; sleep 1; done
[ "$scp_ok" = "1" ] || die "scp 失败"
log "重注入 ai-fused + ui（保证跑的是当前构建）"
scp_put "$WORK/artifacts/rust-target/release/ai-fused" root@127.0.0.1:/usr/local/bin/ai-fused.new
scp_put -r "$REPO/os-image/ui/." root@127.0.0.1:/usr/share/ai-host/ui/
ssh_run 'mv -f /usr/local/bin/ai-fused.new /usr/local/bin/ai-fused; chmod 755 /usr/local/bin/ai-fused
  systemctl stop ai-fused; umount -l /work 2>/dev/null; umount -l /ai 2>/dev/null; systemctl start ai-fused
  for i in $(seq 1 40); do [ -s /run/ai-host/ui.port ] && break; sleep 1; done
  echo ui_port=$(cat /run/ai-host/ui.port)' | sed 's/^/  /'

log "补 chromium.desktop + 起 sway/kiosk"
$SSH 'bash /tmp/setup.sh' 2>&1 | sed 's/^/  /'

log "/api/apps 前 5 条"
cat > "$STATE/apps.sh" <<'EOS'
set -u
PORT=$(cat /run/ai-host/ui.port); TOK=$(cat /run/ai-host/ui.token)
curl -s -H "X-Ai-Token: $TOK" "http://127.0.0.1:$PORT/api/apps" > /tmp/apps.json
echo "count=$(python3 -c 'import json;print(len(json.load(open("/tmp/apps.json"))["apps"]))' 2>/dev/null)"
cat /tmp/apps.json
EOS
scp_ok=0
for _ in 1 2 3; do $SCP "$STATE/apps.sh" root@127.0.0.1:/tmp/apps.sh && { scp_ok=1; break; }; sleep 1; done
$SSH 'bash /tmp/apps.sh' > "$STATE/apps.out" 2>&1
$SSH 'cat /tmp/apps.json' 2>/dev/null > "$STATE/apps.json"
head -c 700 "$STATE/apps.out"; echo

log "1/4 桌面图标"
shot desktop-icons

log "2/4 打开开始菜单（F1 / Super / 点左下开始 三种入口都绑了）"
python3 "$QCI/qmp-key.py" "$QMP" f1 >/dev/null 2>&1
sleep 2
shot start-menu

log "3/4 搜索框输入 term"
python3 "$QCI/qmp-keys.py" "$QMP" "term" >/dev/null 2>&1
sleep 3
shot start-menu-search

log "4/4 回车启动 → 证明有 foot 窗口"
python3 "$QCI/qmp-key.py" "$QMP" ret >/dev/null 2>&1
sleep 7
ssh_run 'su -s /bin/bash ai-shell -c "export XDG_RUNTIME_DIR=/run/ai-shell WAYLAND_DISPLAY=wayland-1 SWAYSOCK=$(ls /run/ai-shell/sway-ipc.*.sock | head -1); swaymsg -t get_tree 2>/dev/null" | grep -e app_id -e "\"name\"" | head -20' | tee "$STATE/tree.txt" | sed 's/^/  /'
shot app-launched
