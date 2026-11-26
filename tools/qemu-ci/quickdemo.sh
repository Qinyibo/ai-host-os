#!/bin/bash
# quickdemo.sh —— 单进程一次跑完（≤5 分钟窗口）：开机 → kiosk → 六幕截图
set -u
REPO=/mnt/d/AI-Host-OS
OUT=$REPO/docs/evidence/demo-flow
STATE=/srv/ai-host-os/run/demo-flow
KEY=/srv/ai-host-os/hot/id_ed25519
PORT=2224
mkdir -p "$OUT" "$STATE"
for p in $(ps -eo pid,args | awk '$2 ~ /qemu-system-x86_64$/ {print $1}'); do kill -9 "$p" 2>/dev/null || true; done
rm -f "$STATE/qmp.sock" "$STATE/disk.qcow2" "$STATE/data.img" "$STATE/serial.log"
cp -f /usr/share/OVMF/OVMF_VARS_4M.fd "$STATE/OVMF_VARS.fd"
qemu-img create -q -f qcow2 -F raw -b /srv/ai-host-os/images/ai-host-os-demo.img "$STATE/disk.qcow2"
truncate -s 8G "$STATE/data.img"
setsid nohup qemu-system-x86_64 -machine q35,accel=kvm -cpu host -m 4096 -smp 2 \
 -drive if=pflash,format=raw,unit=0,readonly=on,file=/usr/share/OVMF/OVMF_CODE_4M.fd \
 -drive if=pflash,format=raw,unit=1,file="$STATE/OVMF_VARS.fd" \
 -drive file="$STATE/disk.qcow2",if=virtio,format=qcow2 -drive file="$STATE/data.img",if=virtio,format=raw \
 -vga none -device virtio-gpu-pci -device virtio-rng-pci \
 -netdev user,id=n0,hostfwd=tcp:127.0.0.1:$PORT-:22 -device virtio-net-pci,netdev=n0 \
 -chardev file,id=ser0,path=$STATE/serial.log -serial chardev:ser0 \
 -qmp unix:"$STATE/qmp.sock",server=on,wait=off -display none -no-reboot >"$STATE/qemu.out" 2>&1 &
SSH="ssh -i $KEY -p $PORT -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o ConnectTimeout=4 -o BatchMode=yes root@127.0.0.1"
SCP="scp -q -i $KEY -P $PORT -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null"

for i in $(seq 1 60); do grep -aq 'login:' "$STATE/serial.log" 2>/dev/null && break; sleep 1; done
PUB=$(cat $KEY.pub)
CMD="mkdir -p /root/.ssh && echo '$PUB' > /root/.ssh/authorized_keys && chmod 700 /root/.ssh && chmod 600 /root/.ssh/authorized_keys && systemctl restart ssh"
python3 $REPO/tools/qemu-ci/qmp-keys.py "$STATE/qmp.sock" "$CMD" --enter >/dev/null 2>&1
for i in $(seq 1 40); do $SSH true 2>/dev/null && break; sleep 1; done
$SSH true 2>/dev/null || { echo "FATAL no ssh"; exit 1; }

$SCP /srv/ai-host-os/artifacts/rust-target/release/ai-fused root@127.0.0.1:/usr/local/bin/ai-fused.new
$SCP $REPO/os-image/bin/ai-shell-kiosk.sh $REPO/os-image/bin/ai-shell-window.sh root@127.0.0.1:/usr/local/lib/ai-host/ 2>/dev/null
$SCP $REPO/os-image/bin/ai-shot.sh root@127.0.0.1:/usr/local/bin/ai-shot.sh 2>/dev/null
$SCP -r $REPO/os-image/ui/. root@127.0.0.1:/usr/share/ai-host/ui/ 2>/dev/null
$SSH 'mv -f /usr/local/bin/ai-fused.new /usr/local/bin/ai-fused; chmod 755 /usr/local/bin/ai-fused; systemctl stop ai-fused; umount -l /work 2>/dev/null; umount -l /ai 2>/dev/null; systemctl start ai-fused; sleep 2; systemctl restart ai-browserd; for i in $(seq 1 40); do curl -sf -m 2 http://127.0.0.1:9334/json/version >/dev/null 2>&1 && break; sleep 1; done; chmod 755 /usr/local/lib/ai-host/ai-shell-*.sh /usr/local/bin/ai-shot.sh; command -v grim >/dev/null || (DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends grim >/tmp/grim.log 2>&1); systemctl restart ai-shell-kiosk; sleep 12; echo kiosk=$(systemctl is-active ai-shell-kiosk) sway=$(pgrep -xc sway)'

shot() {
  $SSH 'bash /usr/local/bin/ai-shot.sh >/dev/null 2>&1' || true
  $SCP root@127.0.0.1:/tmp/shot.png "$OUT/$1.png" >/dev/null 2>&1
  if [ -s "$OUT/$1.png" ]; then
    python3 - "$OUT/$1.png" "$1" <<'PY'
import sys
from PIL import Image
im=Image.open(sys.argv[1]).convert("RGB")
c=(im.getcolors(1<<24) or []); c.sort(reverse=True)
print(f"  {sys.argv[2]} distinct={len(c)} top={c[0][0]/(im.width*im.height):.1%}")
PY
  else
    echo "  $1 MISSING"
  fi
}

echo "== sway 协议集（IME 判定）=="
$SSH 'command -v wayland-info >/dev/null 2>&1 || DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends wayland-utils >/tmp/wu.log 2>&1; su -s /bin/bash ai-shell -c "export XDG_RUNTIME_DIR=/run/ai-shell WAYLAND_DISPLAY=wayland-1; wayland-info 2>/dev/null | grep -E \"zwp_text_input_manager_v3|zwp_input_method_manager_v2|zwp_virtual_keyboard\""'

shot 01-desktop
$SSH bash -s <<'EOF'
set -u
N=/opt/node/bin/node
j(){ $N -e 'let s="";process.stdin.on("data",d=>s+=d).on("end",()=>{try{const v=process.argv[1].split(".").reduce((a,k)=>a&&a[k],JSON.parse(s));console.log(v===undefined||v===null?"":typeof v==="object"?JSON.stringify(v):v)}catch(e){console.log("")}})' "$1"; }
mkdir -p /tmp/demo-site
printf '<!doctype html><html><head><meta charset="utf-8"><title>店铺后台 · 订单</title></head><body style="font-family:sans-serif;padding:40px"><h1>订单提交</h1><p>提交前请完成人工验证。</p><button>需要人工验证</button></body></html>' > /tmp/demo-site/captcha.html
(cd /tmp/demo-site && nohup python3 -m http.server 8899 --bind 127.0.0.1 >/dev/null 2>&1 &)
sleep 1
echo '{"label":"DEMO_ORDER","prompt":"提交一笔订单","kind":"browser","scopes":["http://127.0.0.1:8899"],"ttl_s":900}' > /ai/tasks/new
new=$(cat /ai/tasks/new); tid=$(echo "$new"|j task_id); rt=$(echo "$new"|j req_id)
echo "$tid" > /tmp/tid; echo "$rt" > /tmp/rt
echo "TASK=$tid"
echo "{\"token\":\"$rt\",\"actor\":\"human\"}" > /ai/tasks/$tid/approve
echo "APPROVED"
EOF
shot 02-idle-board
sleep 3   # 等 shell 的 2s tick 重绘任务列表，否则 03 与 02 是同一帧
shot 03-task-window

$SSH 'su -s /bin/bash ai-shell -c "export HOME=/var/lib/ai-shell XDG_RUNTIME_DIR=/run/ai-shell WAYLAND_DISPLAY=wayland-1 GOOGLE_API_KEY=no LD_LIBRARY_PATH=/usr/local/lib/ai-host/kiosk-libs; setsid /opt/chromium-full/chrome-linux/chrome --ozone-platform=wayland --disable-gpu --app=http://127.0.0.1:8899/captcha.html --user-data-dir=/var/lib/ai-shell/biz1 --no-first-run > /tmp/biz1.log 2>&1 &"' >/dev/null 2>&1
sleep 8
shot 04-browser-window

$SSH bash -s <<'EOF'
set -u
N=/opt/node/bin/node
j(){ $N -e 'let s="";process.stdin.on("data",d=>s+=d).on("end",()=>{try{const v=process.argv[1].split(".").reduce((a,k)=>a&&a[k],JSON.parse(s));console.log(v===undefined||v===null?"":typeof v==="object"?JSON.stringify(v):v)}catch(e){console.log("")}})' "$1"; }
tid=$(cat /tmp/tid)
echo "{\"owner_task_id\":\"$tid\",\"url\":\"http://127.0.0.1:8899/captcha.html\"}" > /ai/browser/new_space
sleep 5
ht=$(cat /var/lib/ai-host/tasks/$tid/state.json | $N -e 'let s="";process.stdin.on("data",d=>s+=d).on("end",()=>{try{console.log(JSON.parse(s).handoff_token||"")}catch{console.log("")}})' )
echo "HTOKEN=$ht"
echo "{\"op\":\"takeover\",\"actor\":\"human\",\"token\":\"$ht\",\"tab_origin\":\"127.0.0.1\"}" > /ai/tasks/$tid/ctl
echo "STATE=$(cat /ai/tasks/$tid/status | j state)"
EOF
shot 05-manual-card

$SSH bash -s <<'EOF'
set -u
N=/opt/node/bin/node
j(){ $N -e 'let s="";process.stdin.on("data",d=>s+=d).on("end",()=>{try{const v=process.argv[1].split(".").reduce((a,k)=>a&&a[k],JSON.parse(s));console.log(v===undefined||v===null?"":typeof v==="object"?JSON.stringify(v):v)}catch(e){console.log("")}})' "$1"; }
tid=$(cat /tmp/tid)
ht=$(cat /ai/tasks/$tid/ctl | $N -e 'let s="";process.stdin.on("data",d=>s+=d).on("end",()=>{try{console.log(JSON.parse(s).handoff_token||"")}catch{console.log("")}})')
[ -n "$ht" ] || ht=$(cat /var/lib/ai-host/tasks/$tid/state.json | $N -e 'let s="";process.stdin.on("data",d=>s+=d).on("end",()=>{try{console.log(JSON.parse(s).handoff_token||"")}catch{console.log("")}})')
echo "{\"op\":\"handback\",\"actor\":\"human\",\"token\":\"$ht\",\"tab_origin\":\"127.0.0.1\"}" > /ai/tasks/$tid/ctl
mkdir -p "/work/$tid/results"; echo "order submitted after human verification" > "/work/$tid/results/result.txt"
echo '{"op":"complete"}' > /ai/tasks/$tid/ctl
echo "FINAL=$(cat /ai/tasks/$tid/status | j state) RESULT=$(cat /work/$tid/results/result.txt)"
EOF
shot 06-done
echo DONE
