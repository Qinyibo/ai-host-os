#!/usr/bin/env bash
# remote-verify.sh —— 远程控制台 v1 验证：
#   1) 起 VM（hostfwd: ssh 2224, 8088→guest:8080）
#   2) 注入 ai-fused / UI / ai-remote.py / socket+service，启用 socket 激活
#   3) 证明三件事：配对码鉴权、命令回显、空闲时没有常驻进程
set -uo pipefail
source "$(dirname "$0")/lib.sh"

STATE="$WORK/run/remote"
KEY="$WORK/hot/id_ed25519"
SSH_PORT="${REMOTE_SSH_PORT:-2224}"
WEB_PORT="${REMOTE_WEB_PORT:-8088}"
IMG="$IMAGES/ai-host-os-demo.img"
SSH="ssh -i $KEY -p $SSH_PORT -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o ConnectTimeout=6 -o LogLevel=ERROR root@127.0.0.1"
SCP="scp -q -i $KEY -P $SSH_PORT -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null"
QMP="$STATE/qmp.sock"
OUT="$REPO/docs/evidence/remote"
mkdir -p "$STATE" "$OUT"

if [ "${1:-}" = "--stop" ]; then
  pkill -f "qemu-system-x86_64.*$STATE/disk.qcow2" 2>/dev/null
  log "已停止 remote VM"; exit 0
fi

ssh_run() { local c="$1" o; for _ in 1 2 3; do o=$($SSH "$c" 2>&1) && { printf '%s\n' "$o"; return 0; }; sleep 1; done; printf '%s\n' "$o"; return 0; }
scp_put() { for _ in 1 2 3; do $SCP "$@" >/dev/null 2>&1 && return 0; sleep 1; done; log "scp 失败：$1"; return 1; }

pkill -f "qemu-system-x86_64.*$STATE/disk.qcow2" 2>/dev/null
sleep 1
rm -f "$STATE/disk.qcow2" "$STATE/data.img" "$STATE/qmp.sock" "$STATE/serial.log"
cp -f /usr/share/OVMF/OVMF_VARS_4M.fd "$STATE/OVMF_VARS.fd"
qemu-img create -q -f qcow2 -F raw -b "$IMG" "$STATE/disk.qcow2"
truncate -s 8G "$STATE/data.img"
log "启动 VM（ssh $SSH_PORT，网页 127.0.0.1:$WEB_PORT → guest:8080）"
setsid nohup qemu-system-x86_64 \
  -machine q35,accel=kvm -cpu host -m 4096 -smp 2 \
  -drive if=pflash,format=raw,unit=0,readonly=on,file=/usr/share/OVMF/OVMF_CODE_4M.fd \
  -drive if=pflash,format=raw,unit=1,file="$STATE/OVMF_VARS.fd" \
  -drive file="$STATE/disk.qcow2",if=virtio,format=qcow2 \
  -drive file="$STATE/data.img",if=virtio,format=raw \
  -vga none -device virtio-gpu-pci -device virtio-rng-pci \
  -netdev "user,id=n0,hostfwd=tcp:127.0.0.1:${SSH_PORT}-:22,hostfwd=tcp:127.0.0.1:${WEB_PORT}-:8080" \
  -device virtio-net-pci,netdev=n0 \
  -chardev "file,id=ser0,path=$STATE/serial.log" -serial chardev:ser0 \
  -qmp "unix:$QMP,server=on,wait=off" -display none -no-reboot 9>&- >"$STATE/qemu.out" 2>&1 &
for _ in $(seq 1 70); do $SSH true 2>/dev/null && { log "VM 就绪"; break; }; sleep 1; done
$SSH true 2>/dev/null || { log "ssh 未就绪"; tail -5 "$STATE/qemu.out"; exit 1; }

log "注入 ai-fused / UI / ai-remote + socket 单元"
scp_put "$WORK/artifacts/rust-target/release/ai-fused" root@127.0.0.1:/usr/local/bin/ai-fused.new || exit 1
ssh_run 'mkdir -p /usr/share/ai-host/ui /usr/local/lib/ai-host' >/dev/null
scp_put -r "$REPO/os-image/ui/." root@127.0.0.1:/usr/share/ai-host/ui/ || exit 1
scp_put "$REPO/os-image/lib/ai-remote.py" root@127.0.0.1:/usr/local/lib/ai-host/ai-remote.py || exit 1
scp_put "$REPO/os-image/systemd/units/ai-remote.socket" root@127.0.0.1:/etc/systemd/system/ai-remote.socket || exit 1
scp_put "$REPO/os-image/systemd/units/ai-remote.service" root@127.0.0.1:/etc/systemd/system/ai-remote.service || exit 1
scp_put "$REPO/os-image/bin/ai-shot.sh" root@127.0.0.1:/usr/local/bin/ai-shot.sh || exit 1
ssh_run 'mv -f /usr/local/bin/ai-fused.new /usr/local/bin/ai-fused
  chmod 755 /usr/local/bin/ai-fused /usr/local/lib/ai-host/ai-remote.py
  ln -sf /usr/share/zoneinfo/Asia/Shanghai /etc/localtime 2>/dev/null || true
  echo Asia/Shanghai > /etc/timezone
  id ai-shell >/dev/null 2>&1 || useradd -r -M -d /var/lib/ai-shell -s /usr/sbin/nologin ai-shell
  for g in video render input _seatd seatd; do getent group "$g" >/dev/null 2>&1 && usermod -aG "$g" ai-shell || true; done
  mkdir -p /var/lib/ai-shell /run/ai-shell; chown ai-shell:ai-shell /var/lib/ai-shell /run/ai-shell
  command -v grim >/dev/null 2>&1 || DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends grim >/tmp/grim.log 2>&1 || true
  command -v seatd >/dev/null 2>&1 || DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends seatd >/tmp/seatd.log 2>&1 || true
  systemctl enable --now seatd 2>/dev/null || true
  systemctl stop ai-fused; umount -l /work 2>/dev/null; umount -l /ai 2>/dev/null; systemctl start ai-fused
  systemctl daemon-reload; systemctl enable --now ai-remote.socket
  for i in $(seq 1 60); do [ -s /run/ai-host/pair.json ] && break; sleep 1; done
  echo "socket=$(systemctl is-active ai-remote.socket) svc=$(systemctl is-active ai-remote.service)"' | sed 's/^/  /'

log "起 sway + kiosk（让屏幕上能看到地址和配对码）"
ssh_run 'pkill -f sway 2>/dev/null; pkill -f chromium-full 2>/dev/null; sleep 1
  mkdir -p /home/ai-shell/.config/sway
  printf "output * bg #f5f3ea solid_color\ndefault_border pixel 2\n" > /home/ai-shell/.config/sway/config
  chown -R ai-shell:ai-shell /home/ai-shell/.config
  su -s /bin/bash ai-shell -c "export HOME=/var/lib/ai-shell XDG_RUNTIME_DIR=/run/ai-shell WLR_RENDERER=pixman WLR_DRM_DEVICES=/dev/dri/card0 LIBSEAT_BACKEND=seatd WLR_LIBINPUT_NO_DEVICES=1; setsid sway -c /home/ai-shell/.config/sway/config > /tmp/sway-remote.log 2>&1 &"
  sleep 8
  UI=$(cat /run/ai-host/ui.port)
  su -s /bin/bash ai-shell -c "export HOME=/var/lib/ai-shell XDG_RUNTIME_DIR=/run/ai-shell WAYLAND_DISPLAY=wayland-1 GOOGLE_API_KEY=no GOOGLE_DEFAULT_CLIENT_ID=no GOOGLE_DEFAULT_CLIENT_SECRET=no LD_LIBRARY_PATH=/usr/local/lib/ai-host/kiosk-libs; setsid /opt/chromium-full/chrome-linux/chrome --ozone-platform=wayland --disable-gpu --app=http://127.0.0.1:$UI/ --user-data-dir=/var/lib/ai-shell/prof-remote --no-first-run --disable-session-crashed-bubble --hide-scrollbars --disable-features=Translate,TranslateUI --lang=zh-CN > /tmp/chrome-remote.log 2>&1 &"
  sleep 12
  echo "sway=$(pgrep -xc sway) chrome=$(pgrep -fc chromium-full)"' | sed 's/^/  /'

echo
log "① 配对码（guest 内 /api/pair）"
CODE=$(ssh_run 'TOK=$(cat /run/ai-host/ui.token); PORT=$(cat /run/ai-host/ui.port); curl -s -H "X-Ai-Token: $TOK" "http://127.0.0.1:$PORT/api/pair"' | tr -d '\n')
echo "  $CODE"
CODE6=$(printf '%s' "$CODE" | sed -n 's/.*"code":"\([0-9]*\)".*/\1/p')
echo "  code=$CODE6"

log "② 无配对码必须 401；正确码能读状态；命令有原始回显"
ssh_run "curl -s -o /dev/null -w 'no_code_http=%{http_code}\n' 'http://127.0.0.1:8080/api/status'" | sed 's/^/  /'
ssh_run "curl -s 'http://127.0.0.1:8080/api/status?code=$CODE6'" | head -c 300 | sed 's/^/  /'; echo
ssh_run "curl -s -X POST -H 'Content-Type: application/json' -d '{\"cmd\":\"uptime\"}' 'http://127.0.0.1:8080/api/cmd?code=$CODE6'" | head -c 400 | sed 's/^/  /'; echo

log "③ 宿主机（Windows 侧可达的端口 127.0.0.1:$WEB_PORT）"
curl -s "http://127.0.0.1:$WEB_PORT/api/status?code=$CODE6" | head -c 300 | sed 's/^/  /'; echo
curl -s -X POST -H 'Content-Type: application/json' -d '{"cmd":"free -m | head -3"}' "http://127.0.0.1:$WEB_PORT/api/cmd?code=$CODE6" | head -c 500 | sed 's/^/  /'; echo

log "④ 空闲时零常驻进程（socket 激活）"
sleep 100
ssh_run 'echo "service=$(systemctl is-active ai-remote.service) socket=$(systemctl is-active ai-remote.socket)"; ps -eo pid,args | grep -c "[a]i-remote.py"' | sed 's/^/  /'

log "⑤ 屏幕上的地址与配对码（截图）"
ssh_run 'su -s /bin/bash ai-shell -c "export XDG_RUNTIME_DIR=/run/ai-shell WAYLAND_DISPLAY=wayland-1 HOME=/var/lib/ai-shell; grim -o Virtual-1 /tmp/board.png" >/dev/null 2>&1'
scp_put root@127.0.0.1:/tmp/board.png "$OUT/board.png" && python3 "$QCI/pixel-stats.py" "$OUT/board.png" | sed 's/^/  /'
log "产物：$OUT/board.png；code=$CODE6；网页 http://127.0.0.1:$WEB_PORT"
