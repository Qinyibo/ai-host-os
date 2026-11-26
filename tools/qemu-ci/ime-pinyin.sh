#!/usr/bin/env bash
# ime-pinyin.sh —— 切到 pinyin（现在 dbus 通了）→ 打字 → 截图
set -uo pipefail
source "$(dirname "$0")/lib.sh"
STATE="$WORK/run/ime"
KEY="$WORK/hot/id_ed25519"
PORT="${IME_SSH_PORT:-2224}"
SSH="ssh -i $KEY -p $PORT -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o ConnectTimeout=8 -o LogLevel=ERROR root@127.0.0.1"
SCP="scp -q -i $KEY -P $PORT -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null"
QMP="$STATE/qmp.sock"

cat > "$STATE/py-remote.sh" <<'EOS'
set -u
AS() { su -s /bin/bash ai-shell -c "$1"; }
R=/run/ai-shell; W=wayland-1; H=/var/lib/ai-shell
ADDR=$(cat /tmp/ime-dbus.addr 2>/dev/null)
ENV="export HOME=$H XDG_RUNTIME_DIR=$R WAYLAND_DISPLAY=$W DBUS_SESSION_BUS_ADDRESS='$ADDR'"
echo "--- 可用输入法 ---"
AS "$ENV; fcitx5-remote -m 2>&1 | head -20"
echo "--- 切 pinyin ---"
AS "$ENV; fcitx5-remote -s pinyin 2>&1; sleep 1; echo -n 'now='; fcitx5-remote -n 2>&1; echo"
EOS
scp_ok=0
for _ in 1 2 3; do $SCP "$STATE/py-remote.sh" root@127.0.0.1:/tmp/py.sh && { scp_ok=1; break; }; sleep 1; done
[ "$scp_ok" = "1" ] || { log "scp 失败"; exit 1; }
log "列输入法 + 切 pinyin"
$SSH 'bash /tmp/py.sh' 2>&1 | sed 's/^/  /'

log "聚焦 Chrome 输入框后打 nihao"
$SSH 'su -s /bin/bash ai-shell -c "export XDG_RUNTIME_DIR=/run/ai-shell WAYLAND_DISPLAY=wayland-1 SWAYSOCK=$(ls /run/ai-shell/sway-ipc.*.sock | head -1); swaymsg [app_id=chrome-__tmp_ime.html-Default] focus" >/dev/null 2>&1' 2>/dev/null
sleep 1
python3 "$QCI/qmp-keys.py" "$QMP" "nihao" >/dev/null 2>&1
sleep 3
python3 "$QCI/qmp-screendump.py" "$QMP" "$STATE/h1.ppm" 20 >/dev/null 2>&1
python3 "$QCI/ppm2png.py" "$STATE/h1.ppm" "$STATE/ime-cand.png" >/dev/null 2>&1
log "截图 $STATE/ime-cand.png"
python3 "$QCI/qmp-key.py" "$QMP" spc >/dev/null 2>&1
sleep 2
python3 "$QCI/qmp-screendump.py" "$QMP" "$STATE/h2.ppm" 20 >/dev/null 2>&1
python3 "$QCI/ppm2png.py" "$STATE/h2.ppm" "$STATE/ime-committed.png" >/dev/null 2>&1
log "截图 $STATE/ime-committed.png"
