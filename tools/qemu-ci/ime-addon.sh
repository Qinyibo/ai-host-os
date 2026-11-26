#!/usr/bin/env bash
# ime-addon.sh —— 确认 pinyin 引擎在不在；缺就装 fcitx5-chinese-addons，再切 pinyin 打字
set -uo pipefail
source "$(dirname "$0")/lib.sh"
STATE="$WORK/run/ime"
KEY="$WORK/hot/id_ed25519"
PORT="${IME_SSH_PORT:-2224}"
SSH="ssh -i $KEY -p $PORT -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o ConnectTimeout=8 -o LogLevel=ERROR root@127.0.0.1"
SCP="scp -q -i $KEY -P $PORT -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null"
QMP="$STATE/qmp.sock"

cat > "$STATE/addon-remote.sh" <<'EOS'
set -u
AS() { su -s /bin/bash ai-shell -c "$1"; }
R=/run/ai-shell; W=wayland-1; H=/var/lib/ai-shell
ADDR=$(cat /tmp/ime-dbus.addr 2>/dev/null)
ENV="export HOME=$H XDG_RUNTIME_DIR=$R WAYLAND_DISPLAY=$W DBUS_SESSION_BUS_ADDRESS='$ADDR'"
echo "--- fcitx5 插件目录里的 pinyin ---"
ls /usr/lib/x86_64-linux-gnu/fcitx5/ 2>/dev/null | grep -i -e pinyin -e chinese || echo "没有 pinyin 插件"
dpkg -l 2>/dev/null | grep -c fcitx5-chinese-addons || true
if ! ls /usr/lib/x86_64-linux-gnu/fcitx5/*pinyin* >/dev/null 2>&1; then
  echo "--- 装 fcitx5-chinese-addons ---"
  timeout 90 env DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends fcitx5-chinese-addons 2>&1 | tail -3
fi
echo "--- 重启 fcitx5 并切 pinyin ---"
pkill -f fcitx5 2>/dev/null; sleep 2
AS "$ENV; setsid fcitx5 -d --verbose '*=4' > /tmp/fcitx5.log 2>&1 &"
sleep 6
AS "$ENV; echo -n 'im='; fcitx5-remote -n 2>&1; echo; fcitx5-remote -s pinyin 2>&1; sleep 1; echo -n 'now='; fcitx5-remote -n 2>&1; echo; echo -n 'state='; fcitx5-remote 2>&1; echo"
grep -i -e "Loaded addon pinyin" -e "Loaded addon key" /tmp/fcitx5.log 2>/dev/null | head -4
EOS
scp_ok=0
for _ in 1 2 3; do $SCP "$STATE/addon-remote.sh" root@127.0.0.1:/tmp/addon.sh && { scp_ok=1; break; }; sleep 1; done
[ "$scp_ok" = "1" ] || { log "scp 失败"; exit 1; }
log "确认/安装 pinyin 引擎并切换"
$SSH 'bash /tmp/addon.sh' 2>&1 | sed 's/^/  /'

log "打 nihao → 截图"
python3 "$QCI/qmp-keys.py" "$QMP" "nihao" >/dev/null 2>&1
sleep 3
python3 "$QCI/qmp-screendump.py" "$QMP" "$STATE/k1.ppm" 20 >/dev/null 2>&1
python3 "$QCI/ppm2png.py" "$STATE/k1.ppm" "$STATE/ime-cand.png" >/dev/null 2>&1
python3 "$QCI/qmp-key.py" "$QMP" spc >/dev/null 2>&1
sleep 2
python3 "$QCI/qmp-screendump.py" "$QMP" "$STATE/k2.ppm" 20 >/dev/null 2>&1
python3 "$QCI/ppm2png.py" "$STATE/k2.ppm" "$STATE/ime-committed.png" >/dev/null 2>&1
log "截图 $STATE/ime-cand.png / ime-committed.png"
