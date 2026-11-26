#!/usr/bin/env bash
# ime-home.sh —— 真因：ai-shell 的 HOME 是 /var/lib/ai-shell，之前 fcitx5 配置写到了 /home/ai-shell，
#               所以 fcitx5 用默认 keyboard-us，按键原样透传（=打拼音出英文）。写到正确 HOME 再试。
set -uo pipefail
source "$(dirname "$0")/lib.sh"
STATE="$WORK/run/ime"
KEY="$WORK/hot/id_ed25519"
PORT="${IME_SSH_PORT:-2224}"
SSH="ssh -i $KEY -p $PORT -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o ConnectTimeout=8 -o LogLevel=ERROR root@127.0.0.1"
SCP="scp -q -i $KEY -P $PORT -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null"
QMP="$STATE/qmp.sock"

cat > "$STATE/home-remote.sh" <<'EOS'
set -u
AS() { su -s /bin/bash ai-shell -c "$1"; }
R=/run/ai-shell; W=wayland-1; H=/var/lib/ai-shell
mkdir -p $H/.config/fcitx5
cat > $H/.config/fcitx5/profile <<'EOF'
[Groups/0]
Name=Default
Default Layout=us
DefaultIM=pinyin

[Groups/0/Items/0]
Name=keyboard-us
Layout=

[Groups/0/Items/1]
Name=pinyin
Layout=

[GroupOrder]
0=Default
EOF
cat > $H/.config/fcitx5/config <<'EOF'
[Behavior]
ActiveByDefault=True
ShareInputState=No

[Hotkey]
EnumerateWithTriggerKeys=True
EOF
chown -R ai-shell:ai-shell $H/.config
echo "--- 配置落点 ---"
ls -l $H/.config/fcitx5/

ADDR=$(cat /tmp/ime-dbus.addr 2>/dev/null)
pkill -f fcitx5 2>/dev/null; sleep 2
AS "export HOME=$H XDG_RUNTIME_DIR=$R WAYLAND_DISPLAY=$W DBUS_SESSION_BUS_ADDRESS='$ADDR'; setsid fcitx5 -d --verbose '*=4' > /tmp/fcitx5.log 2>&1 &"
sleep 6
echo "fcitx5=$(pgrep -xc fcitx5)"
AS "export HOME=$H XDG_RUNTIME_DIR=$R WAYLAND_DISPLAY=$W DBUS_SESSION_BUS_ADDRESS='$ADDR'; echo -n 'im='; fcitx5-remote -n 2>&1; echo; echo -n 'state='; fcitx5-remote 2>&1; echo"
grep -i -e "DefaultIM" -e "pinyin" -e "input method" /tmp/fcitx5.log 2>/dev/null | head -6
EOS
scp_ok=0
for _ in 1 2 3; do $SCP "$STATE/home-remote.sh" root@127.0.0.1:/tmp/home.sh && { scp_ok=1; break; }; sleep 1; done
[ "$scp_ok" = "1" ] || { log "scp 失败"; exit 1; }

log "配置写到 /var/lib/ai-shell（真正的 HOME）并重启 fcitx5"
$SSH 'bash /tmp/home.sh' 2>&1 | sed 's/^/  /'

log "在已聚焦的输入框里打 nihao"
python3 "$QCI/qmp-keys.py" "$QMP" "nihao" >/dev/null 2>&1
sleep 3
python3 "$QCI/qmp-screendump.py" "$QMP" "$STATE/g1.ppm" 20 >/dev/null 2>&1
python3 "$QCI/ppm2png.py" "$STATE/g1.ppm" "$STATE/ime-cand.png" >/dev/null 2>&1
log "截图 $STATE/ime-cand.png"

log "空格选第一个候选"
python3 "$QCI/qmp-key.py" "$QMP" spc >/dev/null 2>&1
sleep 2
python3 "$QCI/qmp-screendump.py" "$QMP" "$STATE/g2.ppm" 20 >/dev/null 2>&1
python3 "$QCI/ppm2png.py" "$STATE/g2.ppm" "$STATE/ime-committed.png" >/dev/null 2>&1
log "截图 $STATE/ime-committed.png"
$SSH 'grep -i -e "ACTIVATE" -e "COMMIT" -e "pinyin" /tmp/fcitx5.log 2>/dev/null | tail -6' 2>&1 | sed 's/^/  /'
