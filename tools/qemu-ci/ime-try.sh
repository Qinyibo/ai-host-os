#!/usr/bin/env bash
# ime-try.sh —— 用显式 dbus session 起 fcitx5（否则 fcitx5-remote 无法切 pinyin，落到 keyboard-us）
#              然后聚焦窗口打 nihao，抓候选/上屏 + 截图
set -uo pipefail
source "$(dirname "$0")/lib.sh"
STATE="$WORK/run/ime"
KEY="$WORK/hot/id_ed25519"
PORT="${IME_SSH_PORT:-2224}"
SSH="ssh -i $KEY -p $PORT -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o ConnectTimeout=8 -o LogLevel=ERROR root@127.0.0.1"
SCP="scp -q -i $KEY -P $PORT -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null"
QMP="$STATE/qmp.sock"

cat > "$STATE/ime-try-remote.sh" <<'EOS'
set -u
AS() { su -s /bin/bash ai-shell -c "$1"; }
export RUNTIME=/run/ai-shell
export WD=wayland-1

echo "== 1) 显式 dbus session + fcitx5 =="
pkill -f fcitx5 2>/dev/null; sleep 2
ADDR=$(su -s /bin/bash ai-shell -c "XDG_RUNTIME_DIR=$RUNTIME dbus-daemon --session --fork --print-address=1" 2>/dev/null | head -1)
echo "dbus=$ADDR"
echo "$ADDR" > /tmp/ime-dbus.addr
AS "export HOME=/var/lib/ai-shell XDG_RUNTIME_DIR=$RUNTIME WAYLAND_DISPLAY=$WD DBUS_SESSION_BUS_ADDRESS='$ADDR'; setsid fcitx5 -d --verbose '*=5' > /tmp/fcitx5.log 2>&1 &"
sleep 6
echo "fcitx5=$(pgrep -xc fcitx5)"
AS "export XDG_RUNTIME_DIR=$RUNTIME WAYLAND_DISPLAY=$WD DBUS_SESSION_BUS_ADDRESS='$ADDR'; echo -n 'current_im='; fcitx5-remote -n 2>&1; fcitx5-remote -s pinyin 2>&1; sleep 1; echo -n 'after_set='; fcitx5-remote -n 2>&1; echo -n 'state='; fcitx5-remote 2>&1"

echo "== 2) 聚焦 Chromium 窗口 =="
export SWAYSOCK=$(ls $RUNTIME/sway-ipc.*.sock | head -1)
AS "export XDG_RUNTIME_DIR=$RUNTIME WAYLAND_DISPLAY=$WD SWAYSOCK=$SWAYSOCK; swaymsg '[app_id=\"chrome-__tmp_ime.html-Default\"] focus' 2>&1 | head -2; swaymsg -t get_tree | grep -c '\"focused\": true'"

echo "== 3) 焦点到位，准备打字 =="
AS "export XDG_RUNTIME_DIR=$RUNTIME WAYLAND_DISPLAY=$WD; ls -l /tmp/ime.html"
EOS
scp_ok=0
for _ in 1 2 3; do $SCP "$STATE/ime-try-remote.sh" root@127.0.0.1:/tmp/ime-try.sh && { scp_ok=1; break; }; sleep 1; done
[ "$scp_ok" = "1" ] || { log "scp 失败"; exit 1; }

log "起 dbus + fcitx5，切 pinyin，聚焦 Chromium"
$SSH 'bash /tmp/ime-try.sh' 2>&1 | sed 's/^/  /'

log "打 nihao → 截图（第一阶段：候选）"
python3 "$QCI/qmp-keys.py" "$QMP" "nihao" >/dev/null 2>&1
sleep 3
python3 "$QCI/qmp-screendump.py" "$QMP" "$STATE/s1.ppm" 20 >/dev/null 2>&1
python3 "$QCI/ppm2png.py" "$STATE/s1.ppm" "$STATE/ime-cand.png" >/dev/null 2>&1
log "截图 $STATE/ime-cand.png"

log "选第 1 个候选"
python3 "$QCI/qmp-keys.py" "$QMP" "1" >/dev/null 2>&1
sleep 2
python3 "$QCI/qmp-screendump.py" "$QMP" "$STATE/s2.ppm" 20 >/dev/null 2>&1
python3 "$QCI/ppm2png.py" "$STATE/s2.ppm" "$STATE/ime-committed.png" >/dev/null 2>&1
log "截图 $STATE/ime-committed.png"
