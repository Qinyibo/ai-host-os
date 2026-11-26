#!/usr/bin/env bash
# demo-shots.sh —— 六幕截图（精简版：每一步单独 ssh，截图用 grim+base64 传回）
# 用法: bash demo-shots.sh [--reuse]
set -uo pipefail
source "$(dirname "$0")/lib.sh"

KEY="$WORK/hot/id_ed25519"
PORT="${DEMO_SSH_PORT:-2224}"
STATE="$WORK/run/demo-shots"
OUT="$REPO/docs/evidence/demo-flow"
IMG="${DEMO_IMG:-$IMAGES/ai-host-os-demo.img}"
mkdir -p "$OUT" "$STATE"
SSH="ssh -i $KEY -p $PORT -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o ConnectTimeout=8 -o LogLevel=ERROR root@127.0.0.1"
G() { $SSH "$1" 2>/dev/null; }

shot() { # $1=name
  local png="$OUT/$1.png" b64="/tmp/shot.b64"
  for i in 1 2 3; do
    G 'bash /usr/local/bin/ai-shot.sh >/dev/null 2>&1; base64 -w0 /tmp/shot.png' > "$b64"
    if [ -s "$b64" ]; then
      base64 -d "$b64" > "$png" 2>/dev/null
      if [ -s "$png" ]; then
        n=$(python3 -c "from PIL import Image;im=Image.open('$png').convert('RGB');print(len(im.getcolors(3000000)))" 2>/dev/null || echo 0)
        if [ "${n:-0}" -gt 500 ]; then log "截图 $png (colors=$n)"; return 0; fi
        log "截图 $1 只有 $n 色，重拍"
      fi
    fi
    sleep 2
  done
  log "警告：截图失败 $1"; return 1
}

boot() {
  log "起 demo VM（6GB，截图链路稳定性优先）"
  rm -f "$STATE/disk.qcow2" "$STATE/qmp.sock"
  cp -f /usr/share/OVMF/OVMF_VARS_4M.fd "$STATE/OVMF_VARS.fd"
  qemu-img create -q -f qcow2 -F raw -b "$IMG" "$STATE/disk.qcow2"
  [ -f "$STATE/data.img" ] || truncate -s 8G "$STATE/data.img"
  setsid nohup qemu-system-x86_64 \
    -machine q35,accel=kvm -cpu host -m 6144 -smp 4 \
    -drive if=pflash,format=raw,unit=0,readonly=on,file=/usr/share/OVMF/OVMF_CODE_4M.fd \
    -drive if=pflash,format=raw,unit=1,file="$STATE/OVMF_VARS.fd" \
    -drive file="$STATE/disk.qcow2",if=virtio,format=qcow2 \
    -drive file="$STATE/data.img",if=virtio,format=raw \
    -device virtio-gpu-pci -device virtio-rng-pci \
    -netdev "user,id=n0,hostfwd=tcp:127.0.0.1:${PORT}-:22" -device virtio-net-pci,netdev=n0 \
    -chardev "file,id=ser0,path=$STATE/serial.log" -serial chardev:ser0 \
    -qmp "unix:$STATE/qmp.sock,server=on,wait=off" \
    -display none -no-reboot > "$STATE/qemu.out" 2>&1 &
  echo $! > "$STATE/qemu.pid"
  for _ in $(seq 1 120); do G true && { log "VM 就绪"; return 0; }; sleep 1; done
  die "VM 没起来"
}

[ "${1:-}" = "--reuse" ] || boot

log "== 注入当前构建"
scp -q -i "$KEY" -P "$PORT" -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null \
  "$WORK/artifacts/rust-target/release/ai-fused" root@127.0.0.1:/usr/local/bin/ai-fused.new 2>/dev/null || true
G 'mv -f /usr/local/bin/ai-fused.new /usr/local/bin/ai-fused 2>/dev/null; chmod 755 /usr/local/bin/ai-fused; systemctl restart ai-fused; sleep 2; echo injected'
G 'rm -rf /var/lib/ai-host/tasks/* /var/lib/ai-host/browser/spaces/* 2>/dev/null; systemctl restart ai-browserd; echo cleaned'
G 'systemctl restart ai-shell-kiosk; for i in $(seq 1 30); do pgrep -x sway >/dev/null && break; sleep 1; done; echo sway=$(pgrep -xc sway)'
sleep 6

log "== 1) 桌面"
python3 "$QCI/qmp-keys.py" "$STATE/qmp.sock" "x" >/dev/null 2>&1
sleep 4
shot 01-desktop

log "== 2) 状态栏（真读 0 项运行中）"
G 'P=$(cat /run/ai-host/ui.port); T=$(cat /run/ai-host/ui.token); curl -s -H "X-Ai-Token: $T" "http://127.0.0.1:$P/api/tasks"'
# 等时钟跳到下一分钟：保证 02 与 01 不是同一帧
sec=$(date +%S); wait=$((62 - 10#$sec)); [ "$wait" -lt 2 ] && wait=2
sleep "$wait"
sleep 3
shot 02-status-bar

log "== 3) 建 L2 任务 + approve + 打开页面（撞验证）"
G 'mkdir -p /tmp/demo-site; printf "%s" "<!doctype html><html><head><meta charset=utf-8><title>订单</title></head><body><h1>订单提交</h1><p>请完成人工验证</p></body></html>" > /tmp/demo-site/captcha.html; pkill -f "http.server 8899" 2>/dev/null; (cd /tmp/demo-site && setsid nohup python3 -m http.server 8899 --bind 127.0.0.1 >/dev/null 2>&1 &); sleep 1; echo site_ok'
G 'echo "{\"label\":\"DEMO_ORDER\",\"prompt\":\"提交订单\",\"kind\":\"browser\",\"scopes\":[\"http://127.0.0.1:8899\"],\"ttl_s\":900}" > /ai/tasks/new; cat /ai/tasks/new'
TID=$(G 'ls /var/lib/ai-host/tasks | head -1')
echo "  TID=$TID"
RT=$(G "cat /ai/tasks/$TID/status" | python3 -c 'import json,sys;print(json.load(sys.stdin).get("req_id",""))' 2>/dev/null)
G "echo '{\"token\":\"$RT\",\"actor\":\"human\"}' > /ai/tasks/$TID/approve; cat /ai/tasks/$TID/status" | head -3 | sed 's/^/  /'
G "echo '{\"owner_task_id\":\"$TID\",\"url\":\"http://127.0.0.1:8899/captcha.html\"}' > /ai/browser/new_space; sleep 6; cat /ai/browser/new_space" | head -4 | sed 's/^/  /'
for i in $(seq 1 20); do
  st=$(G "cat /ai/tasks/$TID/status" | python3 -c 'import json,sys;print(json.load(sys.stdin).get("state",""))' 2>/dev/null)
  [ "$st" = "waiting" ] || [ "$st" = "manual" ] && break
  sleep 2
done
echo "  state=$st"
sleep 4
shot 03-task-window

# 人 takeover → manual（桌面出现接管卡）
HT=$(G "cat /var/lib/ai-host/tasks/$TID/state.json" | python3 -c 'import json,sys;print(json.load(sys.stdin).get("handoff_token",""))' 2>/dev/null)
G "echo '{\"op\":\"takeover\",\"actor\":\"human\",\"token\":\"$HT\",\"tab_origin\":\"127.0.0.1\"}' > /ai/tasks/$TID/ctl; cat /ai/tasks/$TID/status" | head -3 | sed 's/^/  /'
sleep 5
shot 04-manual-card

log "== 4) handback → running（任务继续）"
G "echo '{\"op\":\"handback\",\"actor\":\"human\",\"token\":\"$HT\",\"tab_origin\":\"127.0.0.1\"}' > /ai/tasks/$TID/ctl; cat /ai/tasks/$TID/status" | head -2 | sed 's/^/  /'
sleep 4
shot 05-handback-running

log "== 5) done"
G "mkdir -p /work/$TID/results; echo done > /work/$TID/results/result.txt; echo '{\"op\":\"complete\"}' > /ai/tasks/$TID/ctl; cat /ai/tasks/$TID/status" | head -3 | sed 's/^/  /'
sleep 5
shot 06-done

log "完成：$OUT"
