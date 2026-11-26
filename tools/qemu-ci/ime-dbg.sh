#!/usr/bin/env bash
# ime-dbg.sh —— 有 dbus 的前提下开 debug，看 pinyin addon 到底为什么不加载；能切就打字截图
set -uo pipefail
source "$(dirname "$0")/lib.sh"
STATE="$WORK/run/ime"
KEY="$WORK/hot/id_ed25519"
PORT="${IME_SSH_PORT:-2224}"
SSH="ssh -i $KEY -p $PORT -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o ConnectTimeout=8 -o LogLevel=ERROR root@127.0.0.1"
SCP="scp -q -i $KEY -P $PORT -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null"
QMP="$STATE/qmp.sock"

cat > "$STATE/dbg.sh" <<'EOS'
set -u
AS() { su -s /bin/bash ai-shell -c "$1"; }
R=/run/ai-shell; W=wayland-1; H=/var/lib/ai-shell
ADDR=$(su -s /bin/bash ai-shell -c "XDG_RUNTIME_DIR=$R dbus-daemon --session --fork --print-address=1" 2>/dev/null | head -1)
echo "$ADDR" > /tmp/ime-dbus.addr
echo "dbus=$ADDR"
ENV="export HOME=$H XDG_RUNTIME_DIR=$R WAYLAND_DISPLAY=$W DBUS_SESSION_BUS_ADDRESS='$ADDR'"

pkill -f fcitx5 2>/dev/null; sleep 2
AS "$ENV FCITX_LOG_LEVEL=debug; setsid fcitx5 -d --verbose '*=5' > /tmp/fcitx5.log 2>&1 &"
sleep 7
echo "fcitx5=$(pgrep -xc fcitx5)"
echo "-- addon 名单 --"
grep "Loaded addon" /tmp/fcitx5.log | sed 's/.*Loaded addon //' | tr '\n' ' '; echo
echo "-- 含 pinyin 的 addonmanager 行 --"
grep -i "pinyin" /tmp/fcitx5.log | head -15
echo "-- 任何 loadAddon / create addon 失败 --"
grep -i -E "loadAddon|Failed to create addon|Could not load" /tmp/fcitx5.log | head -10
echo "-- 当前 IM --"
AS "$ENV; echo -n 'im='; fcitx5-remote -n 2>&1; echo"
AS "$ENV; fcitx5-remote -s pinyin 2>&1; sleep 1; echo -n 'after='; fcitx5-remote -n 2>&1; echo"
echo "-- 强制加载：fcitx5-remote -g 之后再切 --"
AS "$ENV; fcitx5-remote -g Default 2>&1; sleep 1; echo -n 'group_im='; fcitx5-remote -n 2>&1; echo"
EOS
scp_ok=0
for _ in 1 2 3; do $SCP "$STATE/dbg.sh" root@127.0.0.1:/tmp/dbg.sh && { scp_ok=1; break; }; sleep 1; done
[ "$scp_ok" = "1" ] || { log "scp 失败"; exit 1; }
log "有 dbus 的 debug 定位"
$SSH 'bash /tmp/dbg.sh' 2>&1 | sed 's/^/  /'
