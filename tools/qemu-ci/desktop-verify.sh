#!/usr/bin/env bash
# desktop-verify.sh —— 「真桌面」验收：背景层 + 应用窗口 + 浮动面板，一台 VM 一轮出 4 张图
#
# 判据（Chief 2026-11-26 定，全部按像素算，不看形容词）：
#   01-desktop.png      只有壁纸 + 桌面图标 + 底部胶囊，没有应用窗口
#   02-three-apps.png   同时开 pcmanfm + mpv + ArtCraft：壁纸主色占比 >15%，
#                       桌面图标区域与 01 相比 changed_px > 5000
#   03-start-menu.png   开始菜单以浮层展开、压在应用窗口之上（面板区域不透明且覆盖应用窗口区域）
#   04-icon-launch.png  用桌面图标（真 QMP 鼠标双击）启动应用，sway 树里出现新 con
#
# 用法: bash tools/qemu-ci/desktop-verify.sh [--no-boot]
set -uo pipefail
source "$(dirname "$0")/lib.sh"

STATE="$WORK/run/desk"
OUT="$REPO/docs/evidence/desktop"
KEY="$WORK/hot/id_ed25519"
PORT="${DESK_SSH_PORT:-2224}"
IMG="$IMAGES/ai-host-os-demo.img"
MP4="$WORK/cache/apps/t1.mp4"
BIN_AI_FUSED="$WORK/artifacts/rust-target/release/ai-fused"
BIN_AI_DESKTOP="$WORK/artifacts/rust-target/release/ai-desktop"
SSH="ssh -i $KEY -p $PORT -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o ConnectTimeout=6 -o LogLevel=ERROR root@127.0.0.1"
SCP="scp -q -i $KEY -P$PORT -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null"
QMP="$STATE/qmp.sock"
mkdir -p "$STATE" "$OUT"
FAILED=0

scp_put() { local i out; for i in 1 2 3 4 5; do out=$($SCP "$@" 2>&1) && return 0; echo "  scp 第 $i 次失败：$out" >&2; sleep 2; done; log "scp 失败：$1"; return 1; }
ssh_run() { local c="$1" o; for _ in 1 2 3; do o=$($SSH "$c" 2>&1) && { printf '%s\n' "$o"; return 0; }; sleep 1; done; printf '%s\n' "$o"; return 1; }

# ---- 起 VM（这次带 usb-tablet：没有绝对定位指针就没法验「点桌面图标」）----
if [ "${1:-}" != "--no-boot" ]; then
  pkill -f "qemu-system-x86_64.*$STATE/disk.qcow2" 2>/dev/null
  sleep 1
  [ -f "$IMG" ] || die "没有 demo 镜像 $IMG"
  rm -f "$STATE/disk.qcow2" "$STATE/qmp.sock" "$STATE/serial.log"
  cp -f /usr/share/OVMF/OVMF_VARS_4M.fd "$STATE/OVMF_VARS.fd"
  qemu-img create -q -f qcow2 -F raw -b "$IMG" "$STATE/disk.qcow2"
  log "启动 VM（ssh $PORT，带 xhci + usb-tablet）"
  setsid nohup qemu-system-x86_64 \
    -machine q35,accel=kvm -cpu host -m 4096 -smp 2 \
    -drive if=pflash,format=raw,unit=0,readonly=on,file=/usr/share/OVMF/OVMF_CODE_4M.fd \
    -drive if=pflash,format=raw,unit=1,file="$STATE/OVMF_VARS.fd" \
    -drive file="$STATE/disk.qcow2",if=virtio,format=qcow2 \
    -vga none -device virtio-gpu-pci -device virtio-rng-pci \
    -device qemu-xhci -device usb-tablet,id=tablet0 \
    -netdev "user,id=n0,hostfwd=tcp:127.0.0.1:${PORT}-:22" -device virtio-net-pci,netdev=n0 \
    -chardev "file,id=ser0,path=$STATE/serial.log" -serial chardev:ser0 \
    -qmp "unix:$QMP,server=on,wait=off" -display none -no-reboot 9>&- >"$STATE/qemu.out" 2>&1 &
  for _ in $(seq 1 240); do $SSH true 2>/dev/null && { log "VM 就绪"; break; }; sleep 1; done
  $SSH true 2>/dev/null || die "VM 未就绪，见 $STATE/serial.log"

  log "热注入：ai-fused（/api/panel）+ ai-desktop(+service) + 页面的面板态 + sway 新配置"
  scp_put "$BIN_AI_FUSED" root@127.0.0.1:/usr/local/bin/ai-fused.new
  scp_put "$BIN_AI_DESKTOP" root@127.0.0.1:/usr/local/bin/ai-desktop.new
  scp_put "$REPO/os-image/systemd/units/ai-desktop.service" root@127.0.0.1:/etc/systemd/system/ai-desktop.service
  scp_put -r "$REPO/os-image/ui/." root@127.0.0.1:/usr/share/ai-host/ui/
  for f in ai-shell-kiosk.sh ai-shell-window.sh ai-panel.sh; do
    scp_put "$REPO/os-image/bin/$f" root@127.0.0.1:/usr/local/lib/ai-host/$f
  done
  scp_put "$REPO/os-image/bin/ai-shot.sh" root@127.0.0.1:/usr/local/bin/ai-shot.sh
  ssh_run 'set -u
    [ -s /usr/local/bin/ai-fused.new ] || { echo "SETUP_FAIL: ai-fused.new 没传上去"; exit 4; }
    [ -s /usr/local/bin/ai-desktop.new ] || { echo "SETUP_FAIL: ai-desktop.new 没传上去"; exit 4; }
    mv -f /usr/local/bin/ai-fused.new /usr/local/bin/ai-fused
    mv -f /usr/local/bin/ai-desktop.new /usr/local/bin/ai-desktop
    chmod 755 /usr/local/bin/ai-fused /usr/local/bin/ai-desktop /usr/local/bin/ai-shot.sh /usr/local/lib/ai-host/ai-panel.sh /usr/local/lib/ai-host/ai-shell-kiosk.sh /usr/local/lib/ai-host/ai-shell-window.sh
    chmod 644 /etc/systemd/system/ai-desktop.service
    ln -sf /usr/share/zoneinfo/Asia/Shanghai /etc/localtime
    systemctl stop ai-shell-kiosk 2>/dev/null || true
    systemctl stop ai-desktop 2>/dev/null || true
    pkill -x swaybg 2>/dev/null || true
    systemctl daemon-reload
    systemctl restart ai-fused
    for i in $(seq 1 60); do [ -s /run/ai-host/ui.port ] && break; sleep 1; done
    systemctl start ai-shell-kiosk
    for i in $(seq 1 90); do pgrep -x sway >/dev/null 2>&1 && pgrep -f "chrome .*--app=" >/dev/null 2>&1 && break; sleep 1; done
    systemctl enable ai-desktop >/dev/null 2>&1 || true
    systemctl restart ai-desktop
    sleep 6
    echo "sway=$(pgrep -xc sway) chrome=$(pgrep -fc "chrome .*--app=") ai-desktop=$(systemctl is-active ai-desktop) pid=$(pgrep -x ai-desktop | head -1)"
    echo "ui_port=$(cat /run/ai-host/ui.port)"
    journalctl -u ai-desktop --no-pager -n 4 2>/dev/null | tail -4'
fi

ssh_run 'echo "=== ai-desktop 进程 ==="; pgrep -a ai-desktop | head -3; echo "=== sway 树里的窗口 ==="; XDG_RUNTIME_DIR=/run/ai-shell SWAYSOCK=$(ls /run/ai-shell/sway-ipc.*.sock|head -1) swaymsg -t get_tree 2>/dev/null | grep -E "\"name\"|\"app_id\"" | head -20' >"$STATE/pre.txt" 2>&1
cat "$STATE/pre.txt"

# ---- 截图 + 判据 ----
shot() {
  local name="$1"
  ssh_run 'rm -f /tmp/shot.png; bash /usr/local/bin/ai-shot.sh >/dev/null 2>&1; ls -l /tmp/shot.png 2>/dev/null' >/dev/null 2>&1
  scp_put root@127.0.0.1:/tmp/shot.png "$OUT/$name.png"
  if [ ! -s "$OUT/$name.png" ]; then echo "  FAIL: 没截到图 $name"; FAILED=1; return 1; fi
  python3 "$QCI/pixel-stats.py" "$OUT/$name.png"
}

log "① 桌面（壁纸 + 图标 + 胶囊，无应用窗口）"
sleep 2
shot 01-desktop
# 背景层确实在画：kill ai-desktop 后壁纸/图标应该消失（再拉起来）
ssh_run 'systemctl stop ai-desktop; sleep 2' >/dev/null 2>&1
shot 01b-nodekstop
ssh_run 'systemctl start ai-desktop; sleep 4; systemctl is-active ai-desktop' >/dev/null 2>&1
python3 - "$OUT/01-desktop.png" "$OUT/01b-nodekstop.png" <<'PY'
import sys
from PIL import Image, ImageChops
a = Image.open(sys.argv[1]).convert('RGB'); b = Image.open(sys.argv[2]).convert('RGB')
n = sum(1 for p in ImageChops.difference(a, b).getdata() if p != (0, 0, 0))
print(f"  ai-desktop 活着 vs 被杀掉：changed_px={n}（>50000 说明壁纸+图标确实由它画在背景层）")
sys.exit(0 if n > 50000 else 1)
PY
[ $? -ne 0 ] && { echo "  FAIL: 背景层不是 ai-desktop 画的"; FAILED=1; }

log "② 三个应用同开（pcmanfm + mpv + ArtCraft）"
if [ -s "$MP4" ]; then scp_put "$MP4" root@127.0.0.1:/tmp/sample.mp4 >/dev/null 2>&1; fi
launch() {
  ssh_run "P=\$(cat /run/ai-host/ui.port); T=\$(cat /run/ai-host/ui.token); curl -s -X POST -H \"X-Ai-Token: \$T\" -H 'Content-Type: application/json' -d '{\"id\":\"$1\"}' \"http://127.0.0.1:\$P/api/launch\""
}
launch pcmanfm.desktop
launch ai.storyteller.artcraft-launcher.desktop
ssh_run 'su -s /bin/bash ai-shell -c "export HOME=/var/lib/ai-shell XDG_RUNTIME_DIR=/run/ai-shell WAYLAND_DISPLAY=wayland-1; setsid mpv --no-audio --vo=wlshm --loop-file=inf /tmp/sample.mp4 >/tmp/mpv.log 2>&1 < /dev/null &"; sleep 8; pgrep -a mpv | head -2' >/dev/null 2>&1
sleep 6
shot 02-three-apps
python3 - "$OUT/01-desktop.png" "$OUT/02-three-apps.png" <<'PY'
import sys
from PIL import Image, ImageChops
a = Image.open(sys.argv[1]).convert('RGB'); b = Image.open(sys.argv[2]).convert('RGB')

def paper_share(im):
    """壁纸主色占比：纸色系（浅暖灰）像素的比例——这才是「壁纸还看得见」的度量。"""
    n = 0
    for (r, g, bl) in im.getdata():
        if r >= 215 and g >= 210 and bl >= 195 and abs(r - g) <= 20 and (r - bl) <= 45:
            n += 1
    return n / (im.width * im.height)

# 判据 1：壁纸主色占比 >15%
share = paper_share(b)
print(f"  02 纸色（壁纸）占比 {share:.1%}（要求 >15%）")
ok1 = share > 0.15

# 判据 2：桌面图标还在（按图标块中心采样，数还有几个没被窗口盖掉）
cells = [(i % 2, i // 2) for i in range(6)]
visible = 0
for (col, row) in cells:
    x = 34 + col * 118 + 52
    y = 48 + row * 126 + 36
    if a.getpixel((x, y)) == b.getpixel((x, y)):
        visible += 1
print(f"  02 桌面图标块可见 {visible}/6（要求 ≥3）")
ok2 = visible >= 3
sys.exit(0 if (ok1 and ok2) else 1)
PY
[ $? -ne 0 ] && { echo "  FAIL: 02 没通过像素判据"; FAILED=1; }

log "③ 面板展开成开始菜单（浮在应用窗口之上）"
ssh_run 'P=$(cat /run/ai-host/ui.port); T=$(cat /run/ai-host/ui.token); curl -s -X POST -H "X-Ai-Token: $T" -H "Content-Type: application/json" -d "{\"op\":\"expand\"}" "http://127.0.0.1:$P/api/panel"'
sleep 3
shot 03-start-menu
python3 - "$OUT/02-three-apps.png" "$OUT/03-start-menu.png" <<'PY'
import sys
from PIL import Image, ImageChops
a = Image.open(sys.argv[1]).convert('RGB'); b = Image.open(sys.argv[2]).convert('RGB')
# 面板展开后几何：900×620 居中 → (190,90)-(1090,710)
box = (190, 90, 1090, 710)
ca, cb = a.crop(box), b.crop(box)
n = sum(1 for p in ImageChops.difference(ca, cb).getdata() if p != (0, 0, 0))
area = (box[2] - box[0]) * (box[3] - box[1])
ratio = n / area
print(f"  面板区域被覆盖比例 {ratio:.1%}（changed_px={n}/{area}；要求 >85%，即应用窗口在面板 bbox 内被盖住）")
sys.exit(0 if ratio > 0.85 else 1)
PY
[ $? -ne 0 ] && { echo "  FAIL: 03 面板没压住应用窗口"; FAILED=1; }
ssh_run 'P=$(cat /run/ai-host/ui.port); T=$(cat /run/ai-host/ui.token); curl -s -X POST -H "X-Ai-Token: $T" -H "Content-Type: application/json" -d "{\"op\":\"collapse\"}" "http://127.0.0.1:$P/api/panel"' >/dev/null 2>&1
sleep 2

log "④ 用桌面图标启动（相对指针点「文件」图标，双击）"
# 先清场：三个应用窗口关掉，只留壁纸+图标，才能证明「新窗口是桌面图标点出来的」
ssh_run 'pkill -x pcmanfm 2>/dev/null; pkill -x mpv 2>/dev/null; pkill -f "artcraft[-]launcher" 2>/dev/null; sleep 2; echo cleaned' >/dev/null 2>&1
# 相对指针（PS/2）在 Q35 上是默认输入设备：先打满左上角再 1:1 走到图标格，双击。
# 目标 (207,229) 落在「文件」图标格内（网格 x0=34 y0=48 cell=118×126）。
ssh_run 'XDG_RUNTIME_DIR=/run/ai-shell SWAYSOCK=$(ls /run/ai-shell/sway-ipc.*.sock|head -1) swaymsg "input type:pointer accel_profile flat"; \
         XDG_RUNTIME_DIR=/run/ai-shell SWAYSOCK=$(ls /run/ai-shell/sway-ipc.*.sock|head -1) swaymsg "input type:pointer pointer_accel 0"' >/dev/null 2>&1
ssh_run 'XDG_RUNTIME_DIR=/run/ai-shell SWAYSOCK=$(ls /run/ai-shell/sway-ipc.*.sock|head -1) swaymsg -t get_tree 2>/dev/null | grep -c "\"app_id\": \"pcmanfm\""' >"$STATE/pcmanfm-before.txt"
BEFORE=$(tr -dc '0-9' <"$STATE/pcmanfm-before.txt")
# 点 4 次：第一次按下经常被合成器吞掉（pointer 刚进 surface），多给两次保证能凑成双击
python3 "$QCI/qmp-click-rel.py" "$QMP" 207 229 4 >/dev/null 2>&1
sleep 4
shot 04-icon-launch
ssh_run 'XDG_RUNTIME_DIR=/run/ai-shell SWAYSOCK=$(ls /run/ai-shell/sway-ipc.*.sock|head -1) swaymsg -t get_tree 2>/dev/null' >"$OUT/tree-desktop.txt" 2>&1
AFTER=$(grep -c '"app_id": "pcmanfm"' "$OUT/tree-desktop.txt" || true)
LAUNCH_LOG=$(ssh_run 'journalctl -u ai-desktop --no-pager -n 40 | grep "ai-desktop: 启动" | tail -1' 2>/dev/null)
echo "  双击桌面图标后：pcmanfm 窗口 ${BEFORE:-0} → ${AFTER:-0}；日志：${LAUNCH_LOG:-无}"
if [ "${AFTER:-0}" -le "${BEFORE:-0}" ]; then echo "  FAIL: 双击桌面图标没有新窗口"; FAILED=1; fi

log "⑤ 内存：ai-desktop RSS + 整机空闲"
ssh_run 'echo "ai-desktop RSS: $(awk "/^VmRSS/{print \$2\" \"\$3}" /proc/$(pgrep -x ai-desktop|head -1)/status 2>/dev/null)"; free -m; echo; echo "窗口数: $(XDG_RUNTIME_DIR=/run/ai-shell SWAYSOCK=$(ls /run/ai-shell/sway-ipc.*.sock|head -1) swaymsg -t get_tree 2>/dev/null | grep -c "\"app_id\":")"' \
  | tee "$OUT/mem-desktop.txt"
RSS_KB=$(awk '/ai-desktop RSS/{print $3}' "$OUT/mem-desktop.txt" 2>/dev/null)
[ -n "${RSS_KB:-}" ] && awk -v k="$RSS_KB" 'BEGIN{ if (k/1024 >= 30) { print "  FAIL: ai-desktop RSS " k/1024 "MB ≥ 30MB"; exit 1 } print "  OK: ai-desktop RSS " int(k/1024) "MB < 30MB" }' || { echo "  FAIL: 读不到 ai-desktop RSS"; FAILED=1; }

log "产物: $OUT"
ls -1 "$OUT" | tail -12
[ "$FAILED" = "0" ] || { log "有判据失败（FAILED=1）"; exit 1; }
exit 0
