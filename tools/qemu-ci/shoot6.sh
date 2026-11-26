#!/bin/bash
# shoot6.sh —— 对已在跑的 demo VM（2224）补拍六幕（grim），不再重启 VM
set -u
REPO=/mnt/d/AI-Host-OS
OUT=$REPO/docs/evidence/demo-flow
STATE=/srv/ai-host-os/run/demo-flow
KEY=/srv/ai-host-os/hot/id_ed25519
PORT=2224
SSH="ssh -i $KEY -p $PORT -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o ConnectTimeout=5 root@127.0.0.1"
SCP="scp -q -i $KEY -P $PORT -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null"
mkdir -p "$OUT"

shot() {
  $SSH 'bash /usr/local/bin/ai-shot.sh >/dev/null 2>&1' || true
  $SCP root@127.0.0.1:/tmp/shot.png "$OUT/$1.png" >/dev/null 2>&1
  python3 - "$OUT/$1.png" "$1" <<'PY'
import sys
from PIL import Image
im=Image.open(sys.argv[1]).convert("RGB")
c=(im.getcolors(1<<24) or []); c.sort(reverse=True)
top=c[0][0]/(im.width*im.height)
print(f"  {sys.argv[2]} distinct={len(c)} top={top:.1%} size={im.size}")
PY
}

echo "== 1) 桌面（环境板）=="
shot 01-desktop

echo "== 2) 任务列表（Esc）=="
python3 $REPO/tools/qemu-ci/qmp-keys.py "$STATE/qmp.sock" "" --enter >/dev/null 2>&1
sleep 1
ssh -i $KEY -p $PORT -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null root@127.0.0.1 'true'
# Esc 用 QMP 发 escape：qmp-keys 只打字符，这里用 monitor 的 send-key
python3 - <<'PY'
import json,socket,time
s=socket.socket(socket.AF_UNIX,socket.SOCK_STREAM); s.connect("/srv/ai-host-os/run/demo-flow/qmp.sock")
time.sleep(0.2); s.recv(65536)
def cmd(c):
    s.send((json.dumps(c)+"\n").encode()); time.sleep(0.1); s.recv(65536)
cmd({"execute":"qmp_capabilities"})
cmd({"execute":"send-key","arguments":{"keys":[{"type":"qcode","data":"esc"}]}})
s.close()
PY
sleep 2
shot 02-idle-board

echo "== 3) 建任务 + 打开业务页面 =="
$SSH bash -s <<'EOF'
set -u
N=/opt/node/bin/node
j() { $N -e 'let s="";process.stdin.on("data",d=>s+=d).on("end",()=>{try{const v=process.argv[1].split(".").reduce((a,k)=>a&&a[k],JSON.parse(s));console.log(v===undefined||v===null?"":typeof v==="object"?JSON.stringify(v):v)}catch(e){console.log("")}})' "$1"; }
mkdir -p /tmp/demo-site
printf '<!doctype html><html><head><meta charset="utf-8"><title>店铺后台 · 订单</title></head><body style="font-family:sans-serif;padding:40px"><h1>订单提交</h1><p>提交前请完成人工验证。</p><button id="verify">需要人工验证</button></body></html>' > /tmp/demo-site/captcha.html
pkill -f 'http.server 8899' 2>/dev/null || true
(cd /tmp/demo-site && nohup python3 -m http.server 8899 --bind 127.0.0.1 >/dev/null 2>&1 &)
sleep 1
echo '{"label":"DEMO_ORDER","prompt":"提交一笔订单","kind":"browser","scopes":["http://127.0.0.1:8899"],"ttl_s":900}' > /ai/tasks/new
new=$(cat /ai/tasks/new); tid=$(echo "$new" | j task_id); rt=$(echo "$new" | j req_id)
echo "$tid" > /tmp/demo-task-id; echo "$rt" > /tmp/demo-task-token
echo "TASK=$tid"
echo "{\"token\":\"$rt\",\"actor\":\"human\"}" > /ai/tasks/$tid/approve
echo "APPROVED"
EOF
sleep 2
shot 03-task-window

echo "== 4) 业务窗口（sway 第二个真窗口）=="
$SSH 'su -s /bin/bash ai-shell -c "export HOME=/var/lib/ai-shell XDG_RUNTIME_DIR=/run/ai-shell WAYLAND_DISPLAY=wayland-1 GOOGLE_API_KEY=no LD_LIBRARY_PATH=/usr/local/lib/ai-host/kiosk-libs; setsid /opt/chromium-full/chrome-linux/chrome --ozone-platform=wayland --disable-gpu --app=http://127.0.0.1:8899/captcha.html --user-data-dir=/var/lib/ai-shell/biz1 --no-first-run > /tmp/biz1.log 2>&1 &"' >/dev/null 2>&1
sleep 8
shot 04-browser-window

echo "== 5) 接管卡 =="
$SSH bash -s <<'EOF'
set -u
N=/opt/node/bin/node
j() { $N -e 'let s="";process.stdin.on("data",d=>s+=d).on("end",()=>{try{const v=process.argv[1].split(".").reduce((a,k)=>a&&a[k],JSON.parse(s));console.log(v===undefined||v===null?"":typeof v==="object"?JSON.stringify(v):v)}catch(e){console.log("")}})' "$1"; }
tid=$(cat /tmp/demo-task-id)
echo "{\"owner_task_id\":\"$tid\",\"url\":\"http://127.0.0.1:8899/captcha.html\"}" > /ai/browser/new_space
sleep 6
ht=$(cat /var/lib/ai-host/tasks/$tid/state.json | $N -e 'let s="";process.stdin.on("data",d=>s+=d).on("end",()=>{try{console.log(JSON.parse(s).handoff_token||"")}catch{console.log("")}})')
echo "HTOKEN=$ht"
echo "{\"op\":\"takeover\",\"actor\":\"human\",\"token\":\"$ht\",\"tab_origin\":\"127.0.0.1\"}" > /ai/tasks/$tid/ctl
sleep 1
echo "STATE=$(cat /ai/tasks/$tid/status | j state)"
EOF
sleep 3
shot 05-manual-card

echo "== 6) 交还并完成 =="
$SSH bash -s <<'EOF'
set -u
N=/opt/node/bin/node
tid=$(cat /tmp/demo-task-id)
ht=$(cat /ai/tasks/$tid/ctl | $N -e 'let s="";process.stdin.on("data",d=>s+=d).on("end",()=>{try{console.log(JSON.parse(s).handoff_token||"")}catch{console.log("")}})')
[ -n "$ht" ] || ht=$(cat /var/lib/ai-host/tasks/$tid/state.json | $N -e 'let s="";process.stdin.on("data",d=>s+=d).on("end",()=>{try{console.log(JSON.parse(s).handoff_token||"")}catch{console.log("")}})')
echo "{\"op\":\"handback\",\"actor\":\"human\",\"token\":\"$ht\",\"tab_origin\":\"127.0.0.1\"}" > /ai/tasks/$tid/ctl
mkdir -p "/work/$tid/results"; echo "order submitted after human verification" > "/work/$tid/results/result.txt"
echo '{"op":"complete"}' > /ai/tasks/$tid/ctl
echo "FINAL=$(cat /ai/tasks/$tid/status | $N -e 'let s="";process.stdin.on("data",d=>s+=d).on("end",()=>{try{console.log(JSON.parse(s).state||"")}catch{console.log("")}})')"
echo "RESULT=$(cat /work/$tid/results/result.txt)"
EOF
sleep 3
shot 06-done
echo DONE
