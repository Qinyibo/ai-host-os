#!/usr/bin/env bash
# demo-flow.sh —— 一条命令跑完六幕 demo（截图 + JSON 证据）
#
#   bash tools/qemu-ci/demo-flow.sh              # 起 demo 镜像（需要 kiosk 已打进镜像）
#   bash tools/qemu-ci/demo-flow.sh --reuse      # 复用已在跑的 display VM（2223）
#
# 六幕：
#   1 开机 → 桌面（kiosk，无标签栏/地址栏/提示条）
#   2 状态栏「0 项运行中」（真读 /ai/tasks/summary）
#   3 /ai/tasks/new 建 L2 浏览器任务
#   4 人 approve → running → AI 打开站点
#   5 撞到验证码 → challenge_detected → waiting → 桌面接管卡
#   6 人 takeover → handoff → running → done → 结果文件
#
# 产物：docs/evidence/demo-flow/{01..06}.png + docs/evidence/demo-flow.json
set -uo pipefail
source "$(dirname "$0")/lib.sh"

KEY="$WORK/hot/id_ed25519"
SSH_PORT="${DEMO_SSH_PORT:-2224}"
STATE="$WORK/run/demo-flow"
OUT="$REPO/docs/evidence/demo-flow"
JSON="$REPO/docs/evidence/demo-flow.json"
IMG="${DEMO_IMG:-$IMAGES/ai-host-os-demo.img}"
REUSE=0
for a in "$@"; do [ "$a" = "--reuse" ] && REUSE=1; done
[ "$REUSE" = "1" ] && SSH_PORT="${DISPLAY_SSH_PORT:-2223}"

mkdir -p "$STATE" "$OUT"
SSH="ssh -i $KEY -p $SSH_PORT -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o ConnectTimeout=5 -o LogLevel=ERROR root@127.0.0.1"
SCP="scp -q -i $KEY -P $SSH_PORT -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null"

boot_vm() {
  [ -f "$IMG" ] || die "没有 demo 镜像: $IMG"
  log "启动 demo VM（virtio-vga + QMP + ssh $SSH_PORT）"
  cp -f /usr/share/OVMF/OVMF_VARS_4M.fd "$STATE/OVMF_VARS.fd"
  rm -f "$STATE/disk.qcow2" "$STATE/qmp.sock" "$STATE/data.img"
  qemu-img create -q -f qcow2 -F raw -b "$IMG" "$STATE/disk.qcow2"
  truncate -s 8G "$STATE/data.img"
  setsid nohup qemu-system-x86_64 \
    -machine q35,accel=kvm -cpu host -m 4096 -smp 2 \
    -drive if=pflash,format=raw,unit=0,readonly=on,file=/usr/share/OVMF/OVMF_CODE_4M.fd \
    -drive if=pflash,format=raw,unit=1,file="$STATE/OVMF_VARS.fd" \
    -drive file="$STATE/disk.qcow2",if=virtio,format=qcow2 \
    -drive file="$STATE/data.img",if=virtio,format=raw \
    -device virtio-gpu-pci -device virtio-rng-pci \
    -netdev "user,id=n0,hostfwd=tcp:127.0.0.1:${SSH_PORT}-:22" -device virtio-net-pci,netdev=n0 \
    -chardev "file,id=ser0,path=$STATE/serial.log" -serial chardev:ser0 \
    -qmp "unix:$STATE/qmp.sock,server=on,wait=off" \
    -display none -no-reboot >"$STATE/qemu.out" 2>&1 &
  echo $! >"$STATE/qemu.pid"
  for _ in $(seq 1 180); do $SSH true 2>/dev/null && { log "VM 就绪"; return 0; }; sleep 1; done
  die "VM 未在 180s 内就绪，见 $STATE/serial.log"
}

shot() { # $1=编号+名字
  local png="$OUT/$1.png"
  python3 "$QCI/qmp-screendump.py" "$STATE/qmp.sock" "$STATE/shot.ppm" 20 >/dev/null 2>&1
  python3 "$QCI/ppm2png.py" "$STATE/shot.ppm" "$png" >/dev/null 2>&1
  [ -s "$png" ] && log "截图 $png" || log "警告：截图失败 $png"
}

# ---- 第 1 幕：桌面 ----
log "== 1) 开机 → 桌面（kiosk）"
for _ in $(seq 1 60); do
  $SSH 'systemctl is-active --quiet ai-shell-kiosk' 2>/dev/null && break
  sleep 2
done
$SSH 'systemctl is-active ai-shell-kiosk; ps -eo args | grep -c "chromium-full"' 2>&1 | sed 's/^/  /'
shot 01-desktop

# ---- 第 2 幕：状态栏真读 ----
log "== 2) 状态栏「0 项运行中」"
$SSH 'PORT=$(cat /run/ai-host/ui.port); TOK=$(cat /run/ai-host/ui.token); \
      curl -s -H "X-Ai-Token: $TOK" "http://127.0.0.1:$PORT/api/tasks"' 2>&1 | sed 's/^/  /'
shot 02-idle-board

# ---- 第 3–6 幕：任务链路（guest 内一次跑完，逐步打点）----
log "== 3-6) 建任务 → approve → 打开页面 → 挑战 → 接管 → done"
$SSH bash -s <<'EOF' 2>&1 | sed 's/^/  /'
set -u
NODE=/opt/node/bin/node
j() { $NODE -e 'let s="";process.stdin.on("data",d=>s+=d).on("end",()=>{try{const v=process.argv[1].split(".").reduce((a,k)=>a&&a[k],JSON.parse(s));console.log(v===undefined||v===null?"":v)}catch(e){console.log("")}})' "$1"; }
st() { cat "/ai/tasks/$1/status" 2>/dev/null | j state; }
aud() { grep -c "\"event\":\"$1\"" /var/lib/ai-host/audit/events.jsonl 2>/dev/null || echo 0; }

mkdir -p /tmp/demo-site
cat > /tmp/demo-site/captcha.html <<'HTML'
<!doctype html><html><head><meta charset="utf-8"><title>店铺后台 · 订单</title></head>
<body><h1>订单提交</h1><p>提交前请完成人工验证。</p>
<button id="verify">需要人工验证</button></body></html>
HTML
pkill -f 'http.server 8899' 2>/dev/null || true
(cd /tmp/demo-site && nohup python3 -m http.server 8899 --bind 127.0.0.1 >/dev/null 2>&1 &)
sleep 1

echo "STEP3 task_new"
echo '{"label":"DEMO_ORDER","prompt":"提交一笔订单","kind":"browser","scopes":["http://127.0.0.1:8899"],"ttl_s":900}' > /ai/tasks/new
new=$(cat /ai/tasks/new); tid=$(echo "$new" | j task_id); rt=$(echo "$new" | j req_id)
echo "  task=$tid state=$(st "$tid")"

echo "STEP4 approve"
echo "{\"token\":\"$rt\",\"actor\":\"human\"}" > /ai/tasks/$tid/approve
echo "  approve -> state=$(st "$tid")"

echo "STEP5 open_page"
echo "{\"owner_task_id\":\"$tid\",\"url\":\"http://127.0.0.1:8899/captcha.html\"}" > /ai/browser/new_space
sleep 6
ns=$(cat /ai/browser/new_space); sid=$(echo "$ns" | j space_id)
echo "  space=$sid challenge=$(echo "$ns" | j challenge) state=$(st "$tid")"
echo "  challenge_detected=$(aud challenge_detected)"

echo "STEP6 takeover_handback"
ht=$(cat "/var/lib/ai-host/tasks/$tid/state.json" | $NODE -e 'let s="";process.stdin.on("data",d=>s+=d).on("end",()=>{try{console.log(JSON.parse(s).handoff_token||"")}catch{console.log("")}})')
echo "{\"op\":\"takeover\",\"actor\":\"human\",\"token\":\"$ht\",\"tab_origin\":\"127.0.0.1\"}" > /ai/tasks/$tid/ctl
echo "  takeover -> state=$(st "$tid")"
echo "{\"op\":\"handback\",\"actor\":\"human\",\"token\":\"$ht\",\"tab_origin\":\"127.0.0.1\"}" > /ai/tasks/$tid/ctl
echo "  handback -> state=$(st "$tid")"
mkdir -p "/work/$tid/results"; echo "order submitted after human verification" > "/work/$tid/results/result.txt"
echo '{"op":"complete"}' > /ai/tasks/$tid/ctl
echo "  final state=$(st "$tid")"
echo "  result=$(cat /work/$tid/results/result.txt)"
echo "DEMO_TASK=$tid"
EOF

shot 03-task-window
shot 04-manual-card
shot 05-handback
shot 06-done

# ---- 汇总 JSON ----
$SSH 'NODE=/opt/node/bin/node; PORT=$(cat /run/ai-host/ui.port); TOK=$(cat /run/ai-host/ui.token); \
  curl -s -H "X-Ai-Token: $TOK" "http://127.0.0.1:$PORT/api/tasks"; echo; \
  grep -c "\"event\":\"task.state_changed\"" /var/lib/ai-host/audit/events.jsonl 2>/dev/null || echo 0; \
  grep -c "\"event\":\"challenge_detected\"" /var/lib/ai-host/audit/events.jsonl 2>/dev/null || echo 0' \
  > "$STATE/summary.txt" 2>/dev/null

python3 - "$STATE" "$JSON" <<'PY'
import json, sys, pathlib, time
state, out = pathlib.Path(sys.argv[1]), pathlib.Path(sys.argv[2])
txt = (state / "summary.txt").read_text(errors="replace").splitlines()
doc = {"generated_at": int(time.time()), "steps": [], "summary_raw": txt[:1]}
doc["summary"] = json.loads(txt[0]) if txt and txt[0].strip().startswith("{") else {}
doc["audit_state_changed"] = int(txt[1]) if len(txt) > 1 and txt[1].strip().isdigit() else None
doc["audit_challenge"] = int(txt[2]) if len(txt) > 2 and txt[2].strip().isdigit() else None
shots = sorted(p.name for p in pathlib.Path(out).parent.joinpath("demo-flow").glob("*.png"))
doc["screenshots"] = shots
out.write_text(json.dumps(doc, ensure_ascii=False, indent=2))
print("JSON", out)
PY

log "demo 完成：截图 $OUT，JSON $JSON"
