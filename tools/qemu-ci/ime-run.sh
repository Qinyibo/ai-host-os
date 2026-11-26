#!/usr/bin/env bash
# ime-run.sh —— ime VM 内：起 fcitx5 → 带 --enable-wayland-ime 的 Chromium 打开输入页 → 打 nihao → 抓日志/截图
set -uo pipefail
source "$(dirname "$0")/lib.sh"
STATE="$WORK/run/ime"
KEY="$WORK/hot/id_ed25519"
PORT="${IME_SSH_PORT:-2224}"
SSH="ssh -i $KEY -p $PORT -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o ConnectTimeout=8 -o LogLevel=ERROR root@127.0.0.1"
SCP="scp -q -i $KEY -P $PORT -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null"
QMP="$STATE/qmp.sock"

cat > "$STATE/ime-step.sh" <<'EOS'
set -u
AS() { su -s /bin/bash ai-shell -c "$1"; }
export_env='export HOME=/var/lib/ai-shell XDG_RUNTIME_DIR=/run/ai-shell WAYLAND_DISPLAY=wayland-1 GTK_IM_MODULE=fcitx QT_IM_MODULE=fcitx XMODIFIERS=@im=fcitx INPUT_METHOD=fcitx'

cat > /tmp/ime.html <<'HTML'
<!doctype html><meta charset="utf-8"><title>IME</title>
<body style="font:24px sans-serif;padding:40px">
<h2>输入法测试</h2>
<input id="i" style="font-size:24px;padding:8px;width:520px" placeholder="这里打字">
</body>
HTML
chmod 644 /tmp/ime.html

echo "== 起 fcitx5 =="
pkill -f fcitx5 2>/dev/null; sleep 1
AS "$export_env; setsid dbus-run-session -- fcitx5 -d --replace > /tmp/fcitx5.log 2>&1 &"
sleep 5
echo "fcitx5=$(pgrep -xc fcitx5)"
AS "export XDG_RUNTIME_DIR=/run/ai-shell WAYLAND_DISPLAY=wayland-1; fcitx5-remote -s pinyin 2>&1; echo state=\$(fcitx5-remote 2>&1)"
tail -3 /tmp/fcitx5.log 2>/dev/null

echo "== 起 Chromium =="
pkill -f chromium-full 2>/dev/null; sleep 1
AS "$export_env LD_LIBRARY_PATH=/usr/local/lib/ai-host/kiosk-libs; setsid /opt/chromium-full/chrome-linux/chrome --ozone-platform=wayland --enable-wayland-ime --enable-features=WaylandTextInputV3 --disable-gpu --app=file:///tmp/ime.html --user-data-dir=/var/lib/ai-shell/prof-ime --no-first-run --disable-session-crashed-bubble --enable-logging=stderr --v=1 > /tmp/chrome-ime.log 2>&1 &"
sleep 12
echo "chrome=$(pgrep -fc chromium-full)"
AS "export XDG_RUNTIME_DIR=/run/ai-shell WAYLAND_DISPLAY=wayland-1; swaymsg -t get_tree | grep -c app_id"
echo "== 日志（text-input / ime）=="
grep -i -e "text.input" -e "wayland.*ime" -e "zim" /tmp/chrome-ime.log 2>/dev/null | head -20
echo "log_lines=$(wc -l < /tmp/chrome-ime.log 2>/dev/null)"
EOS
scp_ok=0
for _ in 1 2 3; do $SCP "$STATE/ime-step.sh" root@127.0.0.1:/tmp/ime-step.sh && { scp_ok=1; break; }; sleep 1; done
[ "$scp_ok" = "1" ] || { log "scp 失败"; exit 1; }

log "1-2) 起 fcitx5 + Chromium（wayland-ime + WaylandTextInputV3）"
$SSH 'bash /tmp/ime-step.sh' 2>&1 | sed 's/^/  /'

log "3) 打 nihao → 截图"
python3 "$QCI/qmp-keys.py" "$QMP" "nihao" >/dev/null 2>&1
sleep 3
$SSH 'su -s /bin/bash ai-shell -c "export XDG_RUNTIME_DIR=/run/ai-shell WAYLAND_DISPLAY=wayland-1; bash /usr/local/bin/ai-shot.sh >/dev/null 2>&1"; ls -l /tmp/shot.png 2>/dev/null' 2>&1
