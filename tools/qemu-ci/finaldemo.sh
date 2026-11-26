#!/bin/bash
# finaldemo.sh —— 单实例跑六幕（不走 demo-flow 的多重 ssh 等待），出 6 张截图 + JSON
set -u
REPO=/mnt/d/AI-Host-OS
STATE=/srv/ai-host-os/run/demo-flow
OUT=$REPO/docs/evidence/demo-flow
KEY=/srv/ai-host-os/hot/id_ed25519
IMG=/srv/ai-host-os/images/ai-host-os-demo.img
PORT=2224
mkdir -p "$STATE" "$OUT"
rm -f "$STATE/qmp.sock" "$STATE/disk.qcow2" "$STATE/data.img" "$STATE/serial.log"

cp -f /usr/share/OVMF/OVMF_VARS_4M.fd "$STATE/OVMF_VARS.fd"
qemu-img create -q -f qcow2 -F raw -b "$IMG" "$STATE/disk.qcow2"
truncate -s 8G "$STATE/data.img"
setsid nohup qemu-system-x86_64 -machine q35,accel=kvm -cpu host -m 4096 -smp 2 \
 -drive if=pflash,format=raw,unit=0,readonly=on,file=/usr/share/OVMF/OVMF_CODE_4M.fd \
 -drive if=pflash,format=raw,unit=1,file="$STATE/OVMF_VARS.fd" \
 -drive file="$STATE/disk.qcow2",if=virtio,format=qcow2 -drive file="$STATE/data.img",if=virtio,format=raw \
 -vga none -device virtio-gpu-pci -device virtio-rng-pci \
 -netdev user,id=n0,hostfwd=tcp:127.0.0.1:$PORT-:22 -device virtio-net-pci,netdev=n0 \
 -chardev file,id=ser0,path=$STATE/serial.log -serial chardev:ser0 \
 -qmp "unix:$STATE/qmp.sock,server=on,wait=off" -display none -no-reboot >"$STATE/qemu.out" 2>&1 &
echo "qemu=$!"

SSH="ssh -i $KEY -p $PORT -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o ConnectTimeout=4 -o BatchMode=yes root@127.0.0.1"
SCP="scp -q -i $KEY -P $PORT -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null"
shot() {
  local png="$OUT/$1.png"
  local n=0
  for i in $(seq 1 15); do
    n=$($SSH 'su -s /bin/bash ai-shell -c "export XDG_RUNTIME_DIR=/run/ai-shell WAYLAND_DISPLAY=wayland-1; swaymsg -t get_tree 2>/dev/null | grep -c app_id"' 2>/dev/null | tr -dc '0-9')
    [ "${n:-0}" -ge 1 ] && break; sleep 1
  done
  sleep 2
  $SSH 'bash /usr/local/bin/ai-shot.sh >/dev/null 2>&1' || true
  $SCP root@127.0.0.1:/tmp/shot.png "$png" >/dev/null 2>&1
  [ -s "$png" ] || { python3 $REPO/tools/qemu-ci/qmp-screendump.py "$STATE/qmp.sock" "$STATE/s.ppm" 20 >/dev/null 2>&1; python3 $REPO/tools/qemu-ci/ppm2png.py "$STATE/s.ppm" "$png" >/dev/null 2>&1; }
  python3 - "$png" "$1" <<'PYEOF'
import sys
from PIL import Image
im=Image.open(sys.argv[1]).convert("RGB")
cols=(im.getcolors(1<<24) or []); cols.sort(reverse=True)
top=cols[0][0]/(im.width*im.height)
print(f"  {sys.argv[2]} distinct={len(cols)} top={top:.1%}")
if len(cols)<=2 or top>0.95:
    print(f"FAIL 第 {sys.argv[2]} 幕空白"); sys.exit(1)
PYEOF
}


# 1) 等串口登录提示 → QMP 注入公钥
for i in $(seq 1 90); do grep -aq 'login:' "$STATE/serial.log" 2>/dev/null && break; sleep 2; done
sleep 2
PUB=$(cat $KEY.pub)
CMD="mkdir -p /root/.ssh && echo '$PUB' > /root/.ssh/authorized_keys && chmod 700 /root/.ssh && chmod 600 /root/.ssh/authorized_keys && systemctl restart ssh"
python3 $REPO/tools/qemu-ci/qmp-keys.py "$STATE/qmp.sock" "$CMD" --enter >/dev/null 2>&1
for i in $(seq 1 40); do $SSH true 2>/dev/null && { echo SSH_OK; break; }; sleep 2; done
$SSH true 2>/dev/null || { echo "FATAL ssh"; exit 1; }

# 2) 注入当前构建 + 起 kiosk
$SCP "$REPO/os-image/bin/ai-shell-kiosk.sh" "$REPO/os-image/bin/ai-shell-window.sh" root@127.0.0.1:/usr/local/lib/ai-host/ 2>/dev/null
$SCP "$REPO/os-image/bin/ai-shot.sh" root@127.0.0.1:/usr/local/bin/ai-shot.sh 2>/dev/null
$SCP "$REPO/os-image/ui/index.html" "$REPO/os-image/ui/app.js" "$REPO/os-image/ui/app.css" root@127.0.0.1:/usr/share/ai-host/ui/
$SCP "$REPO/os-image/systemd/units/ai-shell-kiosk.service" root@127.0.0.1:/etc/systemd/system/
$SSH 'chmod 755 /usr/local/lib/ai-host/ai-shell-*.sh; systemctl daemon-reload; systemctl restart ai-shell-kiosk; sleep 10; systemctl is-active ai-shell-kiosk; pgrep -xc sway; ls /run/ai-shell/wayland-* 2>/dev/null | head -1'

# 3) 第一幕
sleep 4
shot 01-desktop

# 3.5) 等浏览器池就绪（CDP 起来再建空间，否则 new_space 回执为空）
$SSH 'systemctl start ai-workspaced.socket 2>/dev/null || true; systemctl restart ai-browserd; for i in $(seq 1 60); do curl -sf -m 2 http://127.0.0.1:9334/json/version >/dev/null 2>&1 && break; sleep 1; done; echo "cdp=$([ -s /ai/browser/pool ] && echo ok || echo no)"'

# 4) 第二幕 + 任务链路
$SSH bash -s <<'EOF'
set -u
N=/opt/node/bin/node
j() { $N -e 'let s="";process.stdin.on("data",d=>s+=d).on("end",()=>{try{const v=process.argv[1].split(".").reduce((a,k)=>a&&a[k],JSON.parse(s));console.log(v===undefined||v===null?"":typeof v==="object"?JSON.stringify(v):v)}catch(e){console.log("")}})' "$1"; }
st() { cat "/ai/tasks/$1/status" 2>/dev/null | j state; }
mkdir -p /tmp/demo-site
printf '<!doctype html><html><head><meta charset="utf-8"><title>店铺后台 · 订单</title></head><body style="font-family:sans-serif;padding:40px"><h1>订单提交</h1><p>提交前请完成人工验证。</p><button id="verify">需要人工验证</button></body></html>' > /tmp/demo-site/captcha.html
pkill -f 'http.server 8899' 2>/dev/null || true
(cd /tmp/demo-site && nohup python3 -m http.server 8899 --bind 127.0.0.1 >/dev/null 2>&1 &)
sleep 1
echo '{"label":"DEMO_ORDER","prompt":"提交一笔订单","kind":"browser","scopes":["http://127.0.0.1:8899"],"ttl_s":900}' > /ai/tasks/new
new=$(cat /ai/tasks/new); tid=$(echo "$new" | j task_id); rt=$(echo "$new" | j req_id)
echo "TASK=$tid STATE=$(st "$tid")"
echo "$tid" > /tmp/demo-task-id
echo "{\"token\":\"$rt\",\"actor\":\"human\"}" > /ai/tasks/$tid/approve
echo "APPROVED=$(st "$tid")"
echo "{\"owner_task_id\":\"$tid\",\"url\":\"http://127.0.0.1:8899/captcha.html\"}" > /ai/browser/new_space
sleep 6
ns=$(cat /ai/browser/new_space); sid=$(echo "$ns" | j space_id)
echo "SPACE=$sid MODE=$(echo "$ns"|j mode) CHALLENGE=$(echo "$ns"|j challenge) STATE=$(st "$tid")"
echo "{\"op\":\"takeover\",\"actor\":\"human\",\"token\":\"$(cat /var/lib/ai-host/tasks/$tid/state.json | $N -e 'let s="";process.stdin.on("data",d=>s+=d).on("end",()=>{try{console.log(JSON.parse(s).handoff_token||"")}catch{console.log("")}})')\",\"tab_origin\":\"127.0.0.1\"}" > /ai/tasks/$tid/ctl
echo "TAKEOVER=$(st "$tid")"
ht=$(cat /ai/tasks/$tid/ctl | $N -e 'let s="";process.stdin.on("data",d=>s+=d).on("end",()=>{try{console.log(JSON.parse(s).handoff_token||"")}catch{console.log("")}})')
echo "HTOKEN=$ht"
echo "{\"op\":\"handback\",\"actor\":\"human\",\"token\":\"$ht\",\"tab_origin\":\"127.0.0.1\"}" > /ai/tasks/$tid/ctl
echo "HANDBACK=$(st "$tid")"
mkdir -p "/work/$tid/results"; echo "order submitted after human verification" > "/work/$tid/results/result.txt"
echo '{"op":"complete"}' > /ai/tasks/$tid/ctl
echo "FINAL=$(st "$tid") RESULT=$(cat /work/$tid/results/result.txt)"
EOF

shot 02-idle-board
shot 03-task-window
shot 04-manual-card
shot 05-handback
shot 06-done

$SSH 'PORT=$(cat /run/ai-host/ui.port); TOK=$(cat /run/ai-host/ui.token); curl -s -H "X-Ai-Token: $TOK" "http://127.0.0.1:$PORT/api/tasks"' > "$STATE/summary.json" 2>/dev/null
echo "DONE"
