#!/usr/bin/env bash
# ime-ab.sh —— A/B：关掉 fcitx5 打 nihao（看字母是否进输入框）→ 再开 fcitx5 打（看是否被吞）
set -uo pipefail
source "$(dirname "$0")/lib.sh"
STATE="$WORK/run/ime"
KEY="$WORK/hot/id_ed25519"
PORT="${IME_SSH_PORT:-2224}"
SSH="ssh -i $KEY -p $PORT -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o ConnectTimeout=8 -o LogLevel=ERROR root@127.0.0.1"
SCP="scp -q -i $KEY -P $PORT -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null"
QMP="$STATE/qmp.sock"

shot() { python3 "$QCI/qmp-screendump.py" "$QMP" "$STATE/$1.ppm" 20 >/dev/null 2>&1; python3 "$QCI/ppm2png.py" "$STATE/$1.ppm" "$STATE/$1.png" >/dev/null 2>&1; log "截图 $STATE/$1.png"; }

log "A) 关掉 fcitx5，打 nihao（期望：字母直接进输入框）"
$SSH 'pkill -f fcitx5 2>/dev/null; sleep 2; echo fcitx5=$(pgrep -xc fcitx5 || echo 0)' 2>&1 | sed 's/^/  /'
python3 "$QCI/qmp-key.py" "$QMP" spc >/dev/null 2>&1
sleep 1
python3 "$QCI/qmp-keys.py" "$QMP" "abc" >/dev/null 2>&1
sleep 2
shot ab-a-no-ime

log "B) 开 fcitx5（dbus session），打 nihao"
cat > "$STATE/ab-remote.sh" <<'EOS'
set -u
AS() { su -s /bin/bash ai-shell -c "$1"; }
R=/run/ai-shell; W=wayland-1
ADDR=$(cat /tmp/ime-dbus.addr 2>/dev/null || echo "")
echo "dbus_addr=${ADDR:-none}"
AS "export HOME=/var/lib/ai-shell XDG_RUNTIME_DIR=$R WAYLAND_DISPLAY=$W DBUS_SESSION_BUS_ADDRESS='$ADDR'; setsid fcitx5 -d > /tmp/fcitx5.log 2>&1 &"
sleep 6
echo "fcitx5=$(pgrep -xc fcitx5)"
EOS
scp_ok=0
for _ in 1 2 3; do $SCP "$STATE/ab-remote.sh" root@127.0.0.1:/tmp/ab.sh && { scp_ok=1; break; }; sleep 1; done
[ "$scp_ok" = "1" ] && $SSH 'bash /tmp/ab.sh' 2>&1 | sed 's/^/  /'
python3 "$QCI/qmp-key.py" "$QMP" spc >/dev/null 2>&1
sleep 1
python3 "$QCI/qmp-keys.py" "$QMP" "nihao" >/dev/null 2>&1
sleep 3
shot ab-b-ime
