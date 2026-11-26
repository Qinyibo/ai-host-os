#!/usr/bin/env bash
# ime-final.sh —— 带 autofocus 的输入页 + 正确的 dbus session，一次把 pinyin 打出来
set -uo pipefail
source "$(dirname "$0")/lib.sh"
STATE="$WORK/run/ime"
KEY="$WORK/hot/id_ed25519"
PORT="${IME_SSH_PORT:-2224}"
SSH="ssh -i $KEY -p $PORT -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o ConnectTimeout=8 -o LogLevel=ERROR root@127.0.0.1"
SCP="scp -q -i $KEY -P $PORT -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null"
QMP="$STATE/qmp.sock"

cat > "$STATE/final-remote.sh" <<'EOS'
set -u
AS() { su -s /bin/bash ai-shell -c "$1"; }
R=/run/ai-shell; W=wayland-1

cat > /tmp/ime.html <<'HTML'
<!doctype html><meta charset="utf-8"><title>IME</title>
<body style="font:24px sans-serif;padding:40px">
<h2>输入法测试</h2>
<input id="i" autofocus style="font-size:24px;padding:8px;width:520px" placeholder="这里打字">
<script>window.addEventListener('load',()=>document.getElementById('i').focus())</script>
</body>
HTML
chmod 644 /tmp/ime.html

ADDR=$(cat /tmp/ime-dbus.addr 2>/dev/null || su -s /bin/bash ai-shell -c "XDG_RUNTIME_DIR=$R dbus-daemon --session --fork --print-address=1" 2>/dev/null | head -1)
echo "$ADDR" > /tmp/ime-dbus.addr
echo "dbus=$ADDR"

pkill -f fcitx5 2>/dev/null; sleep 1
AS "export HOME=/var/lib/ai-shell XDG_RUNTIME_DIR=$R WAYLAND_DISPLAY=$W DBUS_SESSION_BUS_ADDRESS='$ADDR'; setsid fcitx5 -d --verbose '*=4' > /tmp/fcitx5.log 2>&1 &"
sleep 6
AS "export XDG_RUNTIME_DIR=$R WAYLAND_DISPLAY=$W DBUS_SESSION_BUS_ADDRESS='$ADDR'; echo -n 'im='; fcitx5-remote -n 2>&1; fcitx5-remote -s pinyin 2>&1; sleep 1; echo -n ' im_after='; fcitx5-remote -n 2>&1; echo -n ' state='; fcitx5-remote 2>&1"

pkill -f chromium-full 2>/dev/null; sleep 2
AS "export HOME=/var/lib/ai-shell XDG_RUNTIME_DIR=$R WAYLAND_DISPLAY=$W LD_LIBRARY_PATH=/usr/local/lib/ai-host/kiosk-libs GTK_IM_MODULE=fcitx QT_IM_MODULE=fcitx XMODIFIERS=@im=fcitx INPUT_METHOD=fcitx DBUS_SESSION_BUS_ADDRESS='$ADDR'; setsid /opt/chromium-full/chrome-linux/chrome --ozone-platform=wayland --enable-wayland-ime --enable-features=WaylandTextInputV3 --disable-gpu --app=file:///tmp/ime.html --user-data-dir=/var/lib/ai-shell/prof-ime --no-first-run --disable-session-crashed-bubble --enable-logging=stderr --v=1 > /tmp/chrome-ime.log 2>&1 &"
sleep 12
echo "chrome=$(pgrep -fc chromium-full)"
SWAYSOCK=$(ls $R/sway-ipc.*.sock | head -1)
AS "export XDG_RUNTIME_DIR=$R WAYLAND_DISPLAY=$W SWAYSOCK=$SWAYSOCK; swaymsg '[app_id=\"chrome-__tmp_ime.html-Default\"] focus' >/dev/null 2>&1; swaymsg -t get_tree | grep -e 'app_id' -e 'focused\": true' | tail -6"
echo "== chromium 里 text-input 相关（这次带 GTK_IM_MODULE）=="
grep -i -e "text.input" -e "InputMethod" /tmp/chrome-ime.log 2>/dev/null | head -8
echo "== fcitx5 是否收到 activate/commit =="
grep -e "ACTIVATE" -e "COMMIT" -e "commit" -e "keyEvent" /tmp/fcitx5.log 2>/dev/null | tail -8
EOS
scp_ok=0
for _ in 1 2 3; do $SCP "$STATE/final-remote.sh" root@127.0.0.1:/tmp/final.sh && { scp_ok=1; break; }; sleep 1; done
[ "$scp_ok" = "1" ] || { log "scp 失败"; exit 1; }

log "重建输入页（autofocus）+ chrome + fcitx5(pinyin)"
$SSH 'bash /tmp/final.sh' 2>&1 | sed 's/^/  /'

log "打 nihao → 截图"
python3 "$QCI/qmp-keys.py" "$QMP" "nihao" >/dev/null 2>&1
sleep 3
python3 "$QCI/qmp-screendump.py" "$QMP" "$STATE/f1.ppm" 20 >/dev/null 2>&1
python3 "$QCI/ppm2png.py" "$STATE/f1.ppm" "$STATE/ime-cand.png" >/dev/null 2>&1
log "截图 $STATE/ime-cand.png"

log "空格上屏第一个候选 → 截图"
python3 "$QCI/qmp-key.py" "$QMP" spc >/dev/null 2>&1
sleep 2
python3 "$QCI/qmp-screendump.py" "$QMP" "$STATE/f2.ppm" 20 >/dev/null 2>&1
python3 "$QCI/ppm2png.py" "$STATE/f2.ppm" "$STATE/ime-committed.png" >/dev/null 2>&1
log "截图 $STATE/ime-committed.png"
$SSH 'grep -i -e "TEXTCHANGECAUSE" -e "ACTIVATE" /tmp/fcitx5.log 2>/dev/null | tail -4' 2>&1 | sed 's/^/  /'
