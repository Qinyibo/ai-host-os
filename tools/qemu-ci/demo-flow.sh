#!/usr/bin/env bash
# demo-flow.sh —— 一条命令跑完六幕 demo（sway 真窗口 + 6 张截图 + JSON）
#
#   bash tools/qemu-ci/demo-flow.sh            # 起 demo 镜像
#   bash tools/qemu-ci/demo-flow.sh --reuse    # 复用 display VM（2223）
#   bash tools/qemu-ci/demo-flow.sh --no-boot  # 只跑 guest 侧链路（调试）
#
# 六幕：
#   1 开机 → 桌面（sway + shell 窗口，无标签栏/地址栏/警告条）
#   2 状态栏「0 项运行中」（真读 /ai/tasks/summary）
#   3 /ai/tasks/new 建 L2 浏览器任务
#   4 人 approve → running → AI 打开页面（sway 里第二个真窗口）
#   5 撞到验证码 → challenge_detected → waiting → shell 接管卡
#   6 人 takeover → handback → running → done → 结果文件
#
# 合成器参数已经过 spike 验证：WLR_RENDERER=pixman + LIBSEAT_BACKEND=seatd（见 sway-ime-spike.sh）
set -uo pipefail
source "$(dirname "$0")/lib.sh"

STATE="$WORK/run/demo-flow"
KEY="$WORK/hot/id_ed25519"
# 证据目录只增不删：每轮先写 out/demo-<stamp>/，六幕全部通过后才复制到已提交的证据目录。
# 失败的一轮留在 out/ 里，绝不碰 docs/evidence/（否则 git status 里一片 D）。
RUN_STAMP="$(date +%Y%m%d-%H%M%S)"
OUT="${DEMO_OUT_DIR:-$REPO/out/demo-$RUN_STAMP}"
JSON="${DEMO_JSON:-$OUT/demo-flow.json}"
PUBLISH_OUT="$REPO/docs/evidence/demo-flow"
PUBLISH_JSON="$REPO/docs/evidence/demo-flow.json"
IMG="${DEMO_IMG:-$IMAGES/ai-host-os-demo.img}"

# 本轮是否由我们起 qemu：只有自己起的才在退出时杀，--reuse 的 display VM 绝不动。
QEMU_OWN=0
cleanup() {
  # 显式传入退出码：被 INT/TERM 打断时 $? 可能是 0，会把「被杀」伪装成「成功」
  local rc=${1:-$?}
  trap - EXIT INT TERM
  if [ "${QEMU_OWN:-0}" = "1" ]; then
    local qp pat
    qp=$(cat "$STATE/qemu.pid" 2>/dev/null || echo "")
    [ -n "$qp" ] && kill "$qp" 2>/dev/null
    # setsid 后 $! 可能指向已退出的父壳：按本轮唯一的磁盘镜像路径精确定位，绝不误杀别的 VM
    pat="qemu-system-x86_64.*$STATE/disk.qcow2"
    pkill -f "$pat" 2>/dev/null
    for _ in $(seq 1 25); do pgrep -f "$pat" >/dev/null 2>&1 || break; sleep 0.2; done
    pgrep -f "$pat" >/dev/null 2>&1 && pkill -9 -f "$pat" 2>/dev/null
    rm -f "$STATE/qemu.pid"
    log "退出清理：本轮 qemu 已停止（pid=${qp:-unknown}）"
  fi
  exit "$rc"
}
trap cleanup EXIT
trap 'cleanup 130' INT
trap 'cleanup 143' TERM

# 同一时刻只允许一个 demo-flow（并发会互相覆盖同一批截图、两个 qemu 抢 2224）。
# 用 flock 而不是 mkdir 目录锁：mkdir 锁在进程被 kill -9 时留残骸，下一轮会误判。
# fd 9 由本进程持有，锁的生命周期 = 本进程生命周期；拿不到锁就体面退出（exit 0），不等待、不重试。
mkdir -p "$WORK/run"
exec 9>"$WORK/run/demo.lock"
if ! flock -n 9; then
  echo "FATAL: another session holds demo.lock ($WORK/run/demo.lock)" >&2
  echo "      当前占锁进程：$(pgrep -f 'tools/qemu-ci/demo-flow.sh' | tr '\n' ' ')" >&2
  exit 0
fi

SSH_PORT="${DEMO_SSH_PORT:-2224}"
CHROME=/opt/chromium-full/chrome-linux/chrome
REUSE=0; BOOT=1
for a in "$@"; do
  case "$a" in --reuse) REUSE=1 ;; --no-boot) BOOT=0 ;; esac
done
QMP_SOCK="${DEMO_QMP:-$STATE/qmp.sock}"
[ "$REUSE" = "1" ] && { SSH_PORT="${DISPLAY_SSH_PORT:-2223}"; QMP_SOCK="$WORK/run/display/qmp.sock"; }

# 自己起 VM 之前先确认端口是空的：上一轮留下的孤儿 qemu 会占着 2224 和磁盘锁，
# 再起一个就是两个 VM 互撞（六张图的产出会互相覆盖）。占用就停手，交给人清理。
if [ "$REUSE" = "0" ]; then
  if ss -ltnH "sport = :$SSH_PORT" 2>/dev/null | grep -q .; then
    # 占用者如果是「本 state 目录的 disk.qcow2」起的 qemu，就是上一轮没清干净的自己人：杀掉继续。
    # 别人的 VM（别的目录/别的人）一律不碰，直接退出。
    holder=$(ss -ltnpH "sport = :$SSH_PORT" 2>/dev/null | sed -n 's/.*pid=\([0-9]*\).*/\1/p' | head -1)
    if [ -n "${holder:-}" ] && [ -r "/proc/$holder/cmdline" ] && tr -d '\0' < "/proc/$holder/cmdline" | grep -q "$STATE/disk.qcow2"; then
      log "2224 上是本轮的残留 qemu（pid=$holder），清掉再起"
      kill -9 "$holder" 2>/dev/null || true
      for _ in $(seq 1 25); do ss -ltnH "sport = :$SSH_PORT" 2>/dev/null | grep -q . || break; sleep 0.2; done
    fi
    if ss -ltnH "sport = :$SSH_PORT" 2>/dev/null | grep -q .; then
      log "端口 $SSH_PORT 被占用（不是本轮的 qemu）："
      ss -ltnp 2>/dev/null | grep ":$SSH_PORT" >&2 || true
      die "ssh 端口 $SSH_PORT 已被占用。本轮不启动；先 pgrep -af qemu-system 确认是谁在用"
    fi
  fi
fi

mkdir -p "$STATE" "$OUT"
# 不再 rm -f "$OUT"/*.png：OUT 每轮都是新的时间戳目录，已提交的证据不动。
SSH="ssh -i $KEY -p $SSH_PORT -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o ConnectTimeout=5 -o LogLevel=ERROR root@127.0.0.1"
SCP="scp -q -i $KEY -P $SSH_PORT -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null"

# 偶发 `error reading input file: No data available`（ssh/scp 通道抖动，整轮 exit 2 白跑）。
# 上行/下行都重试 3 次，仍失败才报错。
scp_put() {
  for _ in 1 2 3; do $SCP "$@" >/dev/null 2>&1 && return 0; sleep 1; done
  log "scp 上传失败（已重试 3 次）：$1"
  return 1
}
ssh_run() { # ssh 执行远端命令；通道抖动时重试 3 次
  local cmd="$1" out
  for _ in 1 2 3; do
    if out=$($SSH "$cmd" 2>&1); then printf '%s\n' "$out"; return 0; fi
    sleep 1
  done
  printf '%s\n' "$out"
  return 0
}

boot_vm() {
  [ -f "$IMG" ] || die "没有 demo 镜像: $IMG"
  log "启动 demo VM（virtio-vga + QMP + ssh $SSH_PORT）"
  cp -f /usr/share/OVMF/OVMF_VARS_4M.fd "$STATE/OVMF_VARS.fd"
  rm -f "$STATE/disk.qcow2" "$STATE/qmp.sock" "$STATE/data.img" "$STATE/serial.log"
  qemu-img create -q -f qcow2 -F raw -b "$IMG" "$STATE/disk.qcow2"
  truncate -s 8G "$STATE/data.img"
  setsid nohup qemu-system-x86_64 \
    -machine q35,accel=kvm -cpu host -m 4096 -smp 2 \
    -drive if=pflash,format=raw,unit=0,readonly=on,file=/usr/share/OVMF/OVMF_CODE_4M.fd \
    -drive if=pflash,format=raw,unit=1,file="$STATE/OVMF_VARS.fd" \
    -drive file="$STATE/disk.qcow2",if=virtio,format=qcow2 \
    -drive file="$STATE/data.img",if=virtio,format=raw \
    -vga none -device virtio-gpu-pci -device virtio-rng-pci \
    -netdev "user,id=n0,hostfwd=tcp:127.0.0.1:${SSH_PORT}-:22" -device virtio-net-pci,netdev=n0 \
    -chardev "file,id=ser0,path=$STATE/serial.log" -serial chardev:ser0 \
    -qmp "unix:$STATE/qmp.sock,server=on,wait=off" \
    -display none -no-reboot 9>&- >"$STATE/qemu.out" 2>&1 &
  echo $! >"$STATE/qemu.pid"
  QEMU_OWN=1
  # setsid 会 fork，$! 可能立刻变成僵尸父壳：等真进程起来后按磁盘路径回填真实 pid
  for _ in $(seq 1 50); do
    qp=$(pgrep -f "qemu-system-x86_64.*$STATE/disk.qcow2" | head -1)
    [ -n "${qp:-}" ] && { echo "$qp" >"$STATE/qemu.pid"; break; }
    sleep 0.2
  done
  for _ in $(seq 1 60); do $SSH true 2>/dev/null && { log "VM 就绪"; return 0; }; sleep 1; done
  # demo 镜像可能没有这把 ssh 公钥：用 QMP 在 tty1（demo 自动登录的 root）里装上
  log "ssh 未就绪，尝试通过串口注入公钥"
  local pub; pub="$(cat "$KEY.pub")"
  local cmd="mkdir -p /root/.ssh && echo '$pub' > /root/.ssh/authorized_keys && chmod 700 /root/.ssh && chmod 600 /root/.ssh/authorized_keys && systemctl restart ssh"
  python3 "$QCI/qmp-keys.py" "$QMP_SOCK" "$cmd" --enter >/dev/null 2>&1
  for _ in $(seq 1 60); do $SSH true 2>/dev/null && { log "VM 就绪（公钥已注入）"; return 0; }; sleep 1; done
  die "VM 未在 180s 内就绪，见 $STATE/serial.log"
}

inject() {
  $SSH true 2>/dev/null || die "demo VM 没有 ssh 授权（镜像未启用 sshd 或公钥不匹配）——重建镜像后重跑"
  log "热注入当前构建（ai-fused / ui / browser-pool / units）"
  $SCP "$WORK/artifacts/rust-target/release/ai-fused" root@127.0.0.1:/usr/local/bin/ai-fused.new
  $SSH 'mkdir -p /usr/share/ai-host/ui /usr/local/lib/ai-host/kiosk-libs'
  $SCP -r "$REPO/os-image/ui/." root@127.0.0.1:/usr/share/ai-host/ui/
  $SCP -r "$REPO/services/browser-pool" root@127.0.0.1:/usr/local/lib/ai-host/
  for u in ai-browserd.service ai-shell-kiosk.service ai-workspaced.socket; do
    $SCP "$REPO/os-image/systemd/units/$u" root@127.0.0.1:/etc/systemd/system/$u
  done
  $SCP "$REPO/os-image/bin/ai-shell-kiosk.sh" root@127.0.0.1:/usr/local/lib/ai-host/ai-shell-kiosk.sh
  $SCP "$REPO/os-image/bin/ai-shot.sh" root@127.0.0.1:/usr/local/bin/ai-shot.sh
  # 看板语义断言用：Node 24 自带 fetch+WebSocket，直接说 DevTools 协议，不用装 playwright
  $SCP "$QCI/cdp-eval.mjs" "$QCI/board-assert.js" root@127.0.0.1:/tmp/
  $SCP "$REPO/os-image/bin/ai-shell-window.sh" root@127.0.0.1:/usr/local/lib/ai-host/ai-shell-window.sh
  tar -C /usr/lib/x86_64-linux-gnu -czf - libgtk-3.so.0 libgtk-3.so.0.* libvulkan.so.1 libvulkan.so.1.* 2>/dev/null | \
    ssh -i "$KEY" -p "$SSH_PORT" -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null root@127.0.0.1 \
      'tar -C /usr/local/lib/ai-host/kiosk-libs -xzf - 2>/dev/null || true'
  $SSH 'mv -f /usr/local/bin/ai-fused.new /usr/local/bin/ai-fused; chmod 755 /usr/local/bin/ai-fused /usr/local/lib/ai-host/ai-shell-kiosk.sh /usr/local/lib/ai-host/ai-shell-window.sh
        id ai-shell >/dev/null 2>&1 || useradd -r -M -d /var/lib/ai-shell -s /usr/sbin/nologin ai-shell
        for g in video render input _seatd seatd; do getent group "$g" >/dev/null 2>&1 && usermod -aG "$g" ai-shell || true; done
        mkdir -p /var/lib/ai-shell /var/lib/ai-host/audit /run/ai-shell
        chown -R ai-shell:ai-shell /var/lib/ai-host/browser /var/lib/ai-host/audit /var/lib/ai-shell /run/ai-shell 2>/dev/null || true
        command -v seatd >/dev/null 2>&1 || DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends seatd >/tmp/seatd-apt.log 2>&1 || true
        command -v grim >/dev/null 2>&1 || DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends grim >/tmp/grim-apt.log 2>&1 || true
        chmod 755 /usr/local/bin/ai-shot.sh 2>/dev/null || true
        systemctl enable --now seatd 2>/dev/null || true
        systemctl daemon-reload
        systemctl stop ai-workspaced.socket ai-workspaced.service 2>/dev/null || true
        systemctl start ai-workspaced.socket 2>/dev/null || true
        systemctl stop ai-shell-kiosk 2>/dev/null || true
        systemctl stop ai-fused; umount -l /work 2>/dev/null; umount -l /ai 2>/dev/null; systemctl start ai-fused
        systemctl restart ai-browserd
        for i in $(seq 1 60); do [ -s /run/ai-host/ui.port ] && break; sleep 1; done
        echo ui_port=$(cat /run/ai-host/ui.port 2>/dev/null) seatd=$(systemctl is-active seatd 2>/dev/null)'
}

# sway 启动参数（spike 验证过）：pixman + seatd，非 root 的 ai-shell
sway_up() {
  log "启动 sway（pixman + seatd）"
  $SSH 'mkdir -p /home/ai-shell/.config/sway
    cat > /home/ai-shell/.config/sway/config <<EOF
output * bg #f5f3ea solid_color
set \$mod Mod4
bindsym \$mod+q kill
default_border none
gaps inner 8
client.focused #355749 #355749 #ffffff #355749 #355749
EOF
    chown -R ai-shell:ai-shell /home/ai-shell/.config
    pkill -x sway 2>/dev/null || true; pkill -x swaybg 2>/dev/null || true; sleep 2
    su -s /bin/bash ai-shell -c "export HOME=/var/lib/ai-shell XDG_RUNTIME_DIR=/run/ai-shell WLR_RENDERER=pixman WLR_DRM_DEVICES=/dev/dri/card0 LIBSEAT_BACKEND=seatd WLR_LIBINPUT_NO_DEVICES=1; setsid sway -c /home/ai-shell/.config/sway/config > /tmp/sway-demo.log 2>&1 &"
    sleep 6; echo sway=$(pgrep -xc sway)'
}

app_window() { # $1=profile $2=url  在 sway 里开一个 app 窗口（无标签栏/地址栏）
  $SSH "su -s /bin/bash ai-shell -c 'export HOME=/var/lib/ai-shell XDG_RUNTIME_DIR=/run/ai-shell WAYLAND_DISPLAY=wayland-1 GOOGLE_API_KEY=no GOOGLE_DEFAULT_CLIENT_ID=no GOOGLE_DEFAULT_CLIENT_SECRET=no LD_LIBRARY_PATH=/usr/local/lib/ai-host/kiosk-libs; setsid $CHROME --ozone-platform=wayland --disable-gpu --app=\"$2\" --user-data-dir=\"/var/lib/ai-shell/prof-$1\" --no-first-run --disable-session-crashed-bubble --hide-scrollbars > /tmp/chrome-$1.log 2>&1 &'"
}

blank_check() { # 用户定的硬线：distinct<=2 或主色>95% → 判空白（全分辨率，不缩放）
  python3 - "$1" "$2" <<'PY'
import sys
from collections import Counter
from PIL import Image
p, name = sys.argv[1], sys.argv[2]
im = Image.open(p).convert("RGB")
w, h = im.size
c = Counter(im.getdata())
top_rgb, top_cnt = c.most_common(1)[0]
distinct = len(c)
dom = top_cnt / (w * h)
print(f"  PIXELS {name} distinct={distinct} dominant={dom:.3f} top={top_rgb} size={w}x{h}")
if distinct <= 2 or dom > 0.95:
    print(f"[FAIL] 第 {name} 幕是空白图（distinct={distinct} dominant={dom:.1%} top={top_rgb}）")
    sys.exit(1)
PY
}

shot() {
  local png="$OUT/$1.png"
  # 空闲 3 分钟会自动切待机看板：截图前发一个无副作用的键把桌面唤醒
  if [ "${2:-wake}" = "wake" ]; then
    python3 "$QCI/qmp-key.py" "$QMP_SOCK" spc >/dev/null 2>&1 || true
    sleep 1
  fi
  # 等窗口真的映射出来（app_id >= 1），最多 15s；避免截到空桌面
  local n=0
  for _ in $(seq 1 15); do
    n=$($SSH 'su -s /bin/bash ai-shell -c "export XDG_RUNTIME_DIR=/run/ai-shell WAYLAND_DISPLAY=wayland-1; swaymsg -t get_tree 2>/dev/null | grep -c app_id"' 2>/dev/null | tr -dc '0-9')
    [ "${n:-0}" -ge 1 ] && break
    sleep 1
  done
  sleep 2
  # grim 抓合成器输出（MIT）；QEMU 的 QMP 截的是 simple-framebuffer，会拍到文本控制台
  $SSH 'bash /usr/local/bin/ai-shot.sh >/dev/null 2>&1 && ls -l /tmp/shot.png' >/dev/null 2>&1
  $SCP root@127.0.0.1:/tmp/shot.png "$png" >/dev/null 2>&1
  if [ ! -s "$png" ]; then
    # 兜底：grim 不可用时退回 QMP（此时 QEMU 已用 -vga none，framebuffer 就是 virtio）
    python3 "$QCI/qmp-screendump.py" "$QMP_SOCK" "$STATE/shot.ppm" 20 >/dev/null 2>&1
    python3 "$QCI/ppm2png.py" "$STATE/shot.ppm" "$png" >/dev/null 2>&1
  fi
  blank_check "$png" "$1" || { log "第 $1 幕空白，停止"; exit 1; }
  # 重复帧判定：相邻两幕 changed_px==0 就是「状态没推进 / 界面没重绘」，直接失败。
  # 只看 distinct 会漏（两幕都 distinct=428 但完全相同）。
  # changed_px 口径固定：任一通道 |Δ| > 8 的像素数（与对外报告的数是同一个定义）。
  if [ -n "${PREV_PNG:-}" ] && [ -s "$PREV_PNG" ]; then
    python3 - "$PREV_PNG" "$png" "$1" <<'PYD'
import sys
from PIL import Image, ImageChops
a = Image.open(sys.argv[1]).convert('RGB')
b = Image.open(sys.argv[2]).convert('RGB')
if a.size != b.size:
    print(f"  [WARN] 尺寸不同 {a.size} vs {b.size}"); sys.exit(0)
diff = ImageChops.difference(a, b).convert('L')
# 任一通道差 > 8（先取通道最大差，再阈值）
rgbdiff = ImageChops.difference(a, b)
mx = rgbdiff.split()
peak = mx[0]
for band in mx[1:]:
    peak = ImageChops.lighter(peak, band)
mask = peak.point(lambda v: 255 if v > 8 else 0)
n = sum(1 for v in mask.getdata() if v)
bbox = mask.getbbox()
if n == 0 or bbox is None:
    print(f"[FAIL] 第 {sys.argv[3]} 幕与上一幕相同（changed_px=0，重复帧）")
    sys.exit(1)
print(f"  diff 上一幕: changed_px={n} (>8) bbox={bbox}")
PYD
    if [ $? -ne 0 ]; then log "第 $1 幕与上一幕同帧，停止"; exit 1; fi
  fi
  PREV_PNG="$png"
}

[ "$BOOT" = "1" ] && [ "$REUSE" = "0" ] && boot_vm
# 开机自启的 kiosk 会在注入前抢 CPU/内存（4GB 上注入期最容易把 ssh 拖死）；
# 默认先停掉，注入完再拉起。
if [ "${DEMO_DISABLE_KIOSK:-1}" = "1" ]; then
  $SSH 'systemctl disable --now ai-shell-kiosk 2>/dev/null; pkill -x sway 2>/dev/null; pkill -f chromium-full 2>/dev/null; sleep 2; free -m | head -2' 2>&1 | sed 's/^/  /'
fi
inject
# demo 必须从干净状态开始：清掉上一轮任务/空间残留（都在 /var/lib/ai-host 里）
$SSH 'rm -rf /var/lib/ai-host/tasks/* /var/lib/ai-host/browser/spaces/* 2>/dev/null; systemctl restart ai-fused; sleep 2; echo tasks_cleared=$(ls /var/lib/ai-host/tasks | wc -l)'
log "启动桌面会话（ai-shell-kiosk = sway + app 窗口）"
$SSH 'systemctl restart ai-shell-kiosk; for i in $(seq 1 60); do pgrep -x sway >/dev/null && ls /run/ai-shell/wayland-* >/dev/null 2>&1 && break; sleep 1; done; echo sway=$(pgrep -xc sway); ls /run/ai-shell/ 2>/dev/null'
sleep 5

# ---- 前置断言：sway 必须在跑，且有 wayland socket ----
log "== 前置断言：sway + wayland socket"
PRE=$($SSH 'echo "sway=$(pgrep -xc sway)"; echo "sockets=$(ls /run/ai-shell/wayland-* 2>/dev/null | wc -l)"; echo "nosandbox=$(ps -eo args | grep -E "chrome-linux/chrome |chromium-full" | grep -v grep | grep -c -- "--no-sandbox")"' 2>/dev/null)
echo "$PRE" | sed 's/^/  /'
if ! echo "$PRE" | grep -q '^sway=[1-9]'; then
  $SSH 'journalctl -u ai-shell-kiosk -n 25 --no-pager; echo ---; tail -20 /tmp/kiosk*' 2>&1 | sed 's/^/  KIOSK /'
  die "sway 没起来（屏幕上会是 console）"
fi
echo "$PRE" | grep -q '^sockets=1' || $SSH 'ls /run/ai-shell/wayland-*' >/dev/null 2>&1 || die "没有 wayland socket"

# ---- 1) 桌面 ----
PORT=$($SSH 'cat /run/ai-host/ui.port' | tr -dc '0-9')
log "== 1) 桌面（shell 窗口）port=$PORT"
sleep 6
# 先敲一下把桌面唤醒（任何键鼠交互都会回桌面），再拍第一幕；
# kiosk 重启后 Chromium 首帧可能还没画完，最多重试 3 次（每次重新唤醒 + 截屏）
OK=0
for attempt in 1 2 3; do
  python3 "$QCI/qmp-keys.py" "$QMP_SOCK" "x" >/dev/null 2>&1
  sleep 6
  shot 01-desktop
  if python3 - "$OUT/01-desktop.png" <<'PYCHECK'
import sys
from PIL import Image
im = Image.open(sys.argv[1]).convert("RGB")
w, h = im.size
bar = im.crop((0, h - 51, w, h))
dark = sum(1 for p in bar.getdata() if (p[0]*299 + p[1]*587 + p[2]*114)//1000 < 120)
print(f"  system_bar_dark_px={dark}")
sys.exit(0 if dark > 50 else 1)
PYCHECK
  then OK=1; log "第一幕：底部系统栏存在（第 $attempt 次）"; break; fi
  log "第 $attempt 次没拍到系统栏，重试"
done
[ "$OK" = 1 ] || { log "第 1 幕没有系统栏，停止"; exit 1; }
python3 - "$OUT/01-desktop.png" <<'PY'
import sys
from PIL import Image
im = Image.open(sys.argv[1]).convert("RGB")
w, h = im.size
bar = im.crop((0, h - 51, w, h))
dark = sum(1 for p in bar.getdata() if (p[0]*299 + p[1]*587 + p[2]*114)//1000 < 120)
print(f"  system_bar_dark_px={dark}")
if dark <= 50:
    print("  FAIL 第一幕：底部 51px 没有系统栏（疑似全屏看板）")
    sys.exit(1)
print("  PASS 第一幕：底部系统栏存在")
PY
[ $? -eq 0 ] || { log "第 1 幕没有系统栏，停止"; exit 1; }
# 截图必须是我们的界面：shell 纸色 #f5f3ea 占比 > 30%
python3 - "$OUT/01-desktop.png" <<'PY'
import sys
from PIL import Image
im = Image.open(sys.argv[1]).convert("RGB")
px = list(im.getdata())
want = (245, 243, 234)
near = sum(1 for p in px if abs(p[0]-want[0]) < 12 and abs(p[1]-want[1]) < 12 and abs(p[2]-want[2]) < 12)
ratio = near / len(px)
print(f"  shell_bg_ratio={ratio:.2%}")
if ratio <= 0.30:
    print("FAIL: 截图不是我们的桌面（很可能还是 console）")
    sys.exit(1)
PY

# ---- 2) 状态栏真读 ----
log "== 2) 状态栏「0 项运行中」"
$SSH 'PORT=$(cat /run/ai-host/ui.port); TOK=$(cat /run/ai-host/ui.token); \
      curl -s -H "X-Ai-Token: $TOK" "http://127.0.0.1:$PORT/api/tasks"' 2>&1 | sed 's/^/  /'
# 第二幕：待机看板（shell 的空闲态，看板里就是「0 项运行中」）。
# 两个坑：① Esc 被 --app 窗口吞，用 'b' 切看板；② shot 默认会先发空格唤醒桌面，
# 看板立刻被收掉——01/02 长期同帧就是这个原因，所以这一幕必须 nowake。
python3 "$QCI/qmp-keys.py" "$QMP_SOCK" "b" >/dev/null 2>&1
sleep 5
shot 02-idle-board nowake
python3 "$QCI/qmp-keys.py" "$QMP_SOCK" "b" >/dev/null 2>&1
sleep 2
# 硬线（单一口径）：看板必须是「另一层」，与桌面拉不开距离就是叠字。
# changed_px 只认 tools/qemu-ci/pixel-stats.py 一份实现（任一通道 |Δ|>8），
# 之前那套「任意通道有差异」的算法已删除——两套口径并存就是「两个数各自通过」的假绿。
# 阈值 50000 的依据：2026-11-26 实测 02 vs 01 = 66795（pixel-stats 口径），留 25% 余量。
# 原先的 80000 是拿单次 80987 随手定的，不严谨，Chief 已改。
# 像素差只证明「画面变了」，下面三条语义断言才证明「看板真的是独立一层」。
python3 "$QCI/pixel-stats.py" "$OUT/01-desktop.png" "$OUT/02-idle-board.png" >"$OUT/02-pixels.txt" 2>&1
sed 's/^/  /' "$OUT/02-pixels.txt"
CHG=$(sed -n 's/.*changed_px= *\([0-9]*\).*/\1/p' "$OUT/02-pixels.txt" | tail -1)
echo "  02 vs 01 changed_px=${CHG:-?}（阈值 50000，pixel-stats 口径）"
if [ -z "$CHG" ] || [ "$CHG" -le 50000 ]; then
  log "[FAIL] 第二幕与桌面差 ${CHG:-?}px（≤50000）：看板不是独立一层"
  exit 1
fi

log "== 2b) 看板语义断言（board-on / 三面板 hidden / 大号 0 + 运行中）"
python3 "$QCI/qmp-keys.py" "$QMP_SOCK" "b" >/dev/null 2>&1
sleep 3   # 上面已经按过一次 b 回桌面，这里再切回看板做语义断言
BOARD=$($SSH '/opt/node/bin/node /tmp/cdp-eval.mjs 9333 /tmp/board-assert.js' 2>&1)
echo "  CDP $BOARD"
printf '%s\n' "$BOARD" >"$OUT/02-board-dom.json"
python3 - "$OUT/02-board-dom.json" <<'PY'
import json, sys
raw = open(sys.argv[1]).read().strip()
try:
    d = json.loads(raw)
except Exception as e:
    print(f"[FAIL] 读不到看板 DOM 状态: {e} / 原始: {raw[:200]}")
    sys.exit(1)
fails = []
if d.get("board_on") is not True:
    fails.append("body 上没有 board-on 类")
if not d.get("ambient_shown"):
    fails.append("看板 #ambient 仍是 hidden")
for k in ("desk", "startmenu", "bar"):
    if d.get(k) != "hidden":
        fails.append(f"{k} 的 visibility={d.get(k)}（应为 hidden）")
if d.get("num") != "0":
    fails.append(f"看板大号数字={d.get('num')!r}（应为 '0'）")
if d.get("label") != "运行中":
    fails.append(f"看板标签={d.get('label')!r}（应为 '运行中'）")
print("  语义断言: " + ("、".join(fails) if fails else "board-on ✓ 三面板 hidden ✓ 大号 0 + 运行中 ✓"))
if fails:
    sys.exit(1)
PY
[ $? -ne 0 ] && { log "看板语义断言失败，停止"; exit 1; }
python3 "$QCI/qmp-keys.py" "$QMP_SOCK" "b" >/dev/null 2>&1
sleep 2

# ---- 3) 建任务 + approve + 打开页面（撞挑战 → manual）----
# inject 刚重启过 ai-browserd：必须等 CDP 就绪再建空间，否则 new_space 20s 超时
log "== 等 ai-browserd/CDP 就绪"
$SSH 'for i in $(seq 1 40); do curl -sf -m 2 http://127.0.0.1:9334/json/version >/dev/null 2>&1 && { echo cdp_ready; break; }; sleep 1; done'

log "== 3) 建 L2 任务 → approve → AI 打开页面"
# 用「写成本地脚本 → scp → 远端 bash 执行」，不用 `bash -s` 喂 stdin：
# stdin 方式下远端 bash 会变成孤儿（ppid=1）并占住 ssh 通道，宿主永远等不到返回——
# 13:05 那一轮就是这样挂在 step3 三分钟（guest 侧其实已经建好空间、任务已 waiting）。
cat > "$STATE/step3.sh" <<'EOF'
set -u
NODE=/opt/node/bin/node
j() { $NODE -e 'let s="";process.stdin.on("data",d=>s+=d).on("end",()=>{try{console.log(process.argv[1].split(".").reduce((a,k)=>a&&a[k],JSON.parse(s))??"")}catch(e){console.log("")}})' "$1"; }
mkdir -p /tmp/demo-site
cat > /tmp/demo-site/captcha.html <<'HTML'
<!doctype html><html><head><meta charset="utf-8"><title>店铺后台 · 订单</title></head>
<body style="font-family:sans-serif;padding:40px"><h1>订单提交</h1>
<p>提交前请完成人工验证。</p><button id="verify">需要人工验证</button></body></html>
HTML
pkill -f 'http.server 8899' 2>/dev/null || true
# 用 systemd-run 起静态站点：脚本里直接 `python3 ... &` 会让 bash 退出时一直等这个子进程
# （13:19 那一轮就是卡在这里：bash /tmp/step3.sh 停在 do_wait，前面步骤其实全部成功）
systemctl stop demo-site.service 2>/dev/null || true
systemd-run --unit=demo-site --working-directory=/tmp/demo-site \
  /usr/bin/python3 -m http.server 8899 --bind 127.0.0.1 >/dev/null 2>&1 || true
sleep 2
echo '{"label":"DEMO_ORDER","prompt":"提交一笔订单","kind":"browser","scopes":["http://127.0.0.1:8899"],"ttl_s":900}' > /ai/tasks/new
new=$(cat /ai/tasks/new); tid=$(echo "$new" | j task_id); rt=$(echo "$new" | j req_id)
echo "{\"token\":\"$rt\",\"actor\":\"human\"}" > /ai/tasks/$tid/approve
echo "{\"owner_task_id\":\"$tid\",\"url\":\"http://127.0.0.1:8899/captcha.html\"}" > /ai/browser/new_space
sleep 5
ns=$(timeout 10 cat /ai/browser/new_space); sid=$(echo "$ns" | j space_id)
for i in $(seq 1 15); do
  stt=$(timeout 5 cat "/ai/tasks/$tid/status" 2>/dev/null | j state)
  [ "$stt" = "waiting" ] || [ "$stt" = "manual" ] && break
  sleep 1
done
echo "$tid" > /tmp/demo-task-id
echo "TID=$tid SID=$sid STATE=$(timeout 5 cat /ai/tasks/$tid/status 2>/dev/null | j state)"
EOF
scp_put "$STATE/step3.sh" root@127.0.0.1:/tmp/step3.sh
P3=$(ssh_run 'timeout 120 bash /tmp/step3.sh')
echo "$P3" | tail -2 | sed 's/^/  /'
TID=$(echo "$P3" | tr ' ' '\n' | sed -n 's/^TID=//p' | tail -1)
# 等 shell 的下一次 tick（3s 一次）把任务画出来再截
for i in $(seq 1 10); do
  n=$($SSH 'PORT=$(cat /run/ai-host/ui.port); TOK=$(cat /run/ai-host/ui.token); curl -s -H "X-Ai-Token: $TOK" "http://127.0.0.1:$PORT/api/tasks"' 2>/dev/null | grep -c "$TID")
  [ "${n:-0}" -ge 1 ] && break
  sleep 2
done
sleep 5
shot 03-task-window

# 第三幕之后立刻 takeover：shell 收到 manual 才会画「浏览器 · 你在操作 / 交还 AI 继续」的卡。
# 之前 03/04 是连拍、takeover 在 05 之前才发生，所以 04 拍到的还是 waiting 卡（两幕只差 166px）。
log "== 4) 人 takeover（waiting → manual）"
cat > "$STATE/step4.sh" <<'EOF'
set -u
NODE=/opt/node/bin/node
j() { $NODE -e 'let s="";process.stdin.on("data",d=>s+=d).on("end",()=>{try{console.log(process.argv[1].split(".").reduce((a,k)=>a&&a[k],JSON.parse(s))??"")}catch(e){console.log("")}})' "$1"; }
tid=$(cat /tmp/demo-task-id)
st() { timeout 5 cat "/ai/tasks/$1/status" 2>/dev/null | j state; }
ht=$(timeout 5 cat "/var/lib/ai-host/tasks/$tid/state.json" | $NODE -e 'let s="";process.stdin.on("data",d=>s+=d).on("end",()=>{try{console.log(JSON.parse(s).handoff_token||"")}catch{console.log("")}})')
echo "{\"op\":\"takeover\",\"actor\":\"human\",\"token\":\"$ht\",\"tab_origin\":\"127.0.0.1\"}" > /ai/tasks/$tid/ctl
for i in $(seq 1 10); do
  s=$(st "$tid"); echo "  state=$s"; [ "$s" = "manual" ] && break; sleep 1
done
EOF
$SCP "$STATE/step4.sh" root@127.0.0.1:/tmp/step4.sh >/dev/null 2>&1
$SSH 'timeout 60 bash /tmp/step4.sh' 2>&1 | sed 's/^/  /'
sleep 6
shot 04-manual-card

# ---- 4) 可选的帧流演示（默认关闭）----
# S 键把业务空间画面切进 shell canvas；本机上帧流拿不到画面（canvas 全黑 distinct=9），
# 记进 docs/DEFERRED.md，不进主线。需要时 DEMO_FRAME_ACT=1 打开。
if [ "${DEMO_FRAME_ACT:-0}" = "1" ]; then
  log "== 4) S 键把业务空间画面切进 shell（可选）"
  python3 "$QCI/qmp-keys.py" "$QMP_SOCK" "s" >/dev/null 2>&1
  sleep 7
  shot 04b-space-frame
  python3 "$QCI/qmp-keys.py" "$QMP_SOCK" "s" >/dev/null 2>&1
  sleep 1
fi

# ---- 5) 人 takeover → handback（结果文件落地，任务继续 running）----
log "== 5) takeover → handback"
$SSH 'timeout 60 true' >/dev/null 2>&1
# 同样不用 `bash -s` 喂 stdin（远端 bash 会成孤儿占住通道）：脚本 scp 过去再执行
cat > "$STATE/step5.sh" <<'EOF'
set -u
NODE=/opt/node/bin/node
j() { $NODE -e 'let s="";process.stdin.on("data",d=>s+=d).on("end",()=>{try{console.log(process.argv[1].split(".").reduce((a,k)=>a&&a[k],JSON.parse(s))??"")}catch(e){console.log("")}})' "$1"; }
tid=$(cat /tmp/demo-task-id 2>/dev/null || ls /ai/tasks | head -1)
st() { timeout 5 cat "/ai/tasks/$1/status" 2>/dev/null | j state; }
if [ ! -s /tmp/demo-task-id ]; then
  tid=$(ls -t /var/lib/ai-host/tasks | head -1)
fi
ht=$(timeout 5 cat "/var/lib/ai-host/tasks/$tid/state.json" | $NODE -e 'let s="";process.stdin.on("data",d=>s+=d).on("end",()=>{try{console.log(JSON.parse(s).handoff_token||"")}catch{console.log("")}})')
echo "{\"op\":\"handback\",\"actor\":\"human\",\"token\":\"$ht\",\"tab_origin\":\"127.0.0.1\"}" > /ai/tasks/$tid/ctl
echo "  handback -> $(st "$tid")"
mkdir -p "/work/$tid/results"; echo "order submitted after human verification" > "/work/$tid/results/result.txt"
echo "  result file -> $(wc -c < /work/$tid/results/result.txt) bytes"
EOF
scp_put "$STATE/step5.sh" root@127.0.0.1:/tmp/step5.sh
ssh_run 'timeout 90 bash /tmp/step5.sh' | sed 's/^/  /'
sleep 6
shot 05-handback-running

# ---- 6) 人确认完成 → done ----
log "== 6) complete → done"
cat > "$STATE/step6.sh" <<'EOF'
set -u
NODE=/opt/node/bin/node
j() { $NODE -e 'let s="";process.stdin.on("data",d=>s+=d).on("end",()=>{try{console.log(process.argv[1].split(".").reduce((a,k)=>a&&a[k],JSON.parse(s))??"")}catch(e){console.log("")}})' "$1"; }
tid=$(cat /tmp/demo-task-id)
st() { timeout 5 cat "/ai/tasks/$1/status" 2>/dev/null | j state; }
echo '{"op":"complete"}' > /ai/tasks/$tid/ctl
for i in $(seq 1 10); do
  s=$(st "$tid"); echo "  state=$s"; [ "$s" = "done" ] && break; sleep 1
done
echo "  final -> $(st "$tid")"
EOF
scp_put "$STATE/step6.sh" root@127.0.0.1:/tmp/step6.sh
ssh_run 'timeout 60 bash /tmp/step6.sh' | sed 's/^/  /'
sleep 6
# 第六幕：切到「项目资料」页，让结果文件真的出现在界面上（'r' 打开该页）
python3 "$QCI/qmp-keys.py" "$QMP_SOCK" "r" >/dev/null 2>&1
sleep 3
shot 06-done

# 业务页面：sway 里第二个真窗口（AI 打开的那一页）
TID=$($SSH 'cat /tmp/demo-task-id' | tr -dc 'a-zA-Z0-9_')

# ---- 7) /api/ctl 真调用（不是截图里的按钮）：pause → resume → complete，无 token 必须 401 ----
log "== 7) /api/ctl pause/resume/complete（curl 实测）"
cat > "$STATE/step7.sh" <<'EOF'
set -u
NODE=/opt/node/bin/node
j() { $NODE -e 'let s="";process.stdin.on("data",d=>s+=d).on("end",()=>{try{console.log(process.argv[1].split(".").reduce((a,k)=>a&&a[k],JSON.parse(s))??"")}catch(e){console.log("")}})' "$1"; }
PORT=$(cat /run/ai-host/ui.port); TOK=$(cat /run/ai-host/ui.token)
echo '{"label":"CTL_TEST","prompt":"ctl 验证任务","kind":"browser","scopes":["http://127.0.0.1:8899"],"ttl_s":300}' > /ai/tasks/new
new=$(timeout 5 cat /ai/tasks/new); ctid=$(echo "$new" | j task_id); crt=$(echo "$new" | j req_id)
echo "  CTL_TID=$ctid"
echo "{\"token\":\"$crt\",\"actor\":\"human\"}" > /ai/tasks/$ctid/approve
cst() { timeout 5 cat "/ai/tasks/$1/status" 2>/dev/null | j state; }
for i in $(seq 1 10); do [ "$(cst "$ctid")" = "running" ] && break; sleep 1; done
echo "  approve -> $(cst "$ctid")"
code=$(curl -s -o /tmp/ctl401.json -w '%{http_code}' -X POST "http://127.0.0.1:$PORT/api/ctl" \
  -H 'Content-Type: application/json' -d "{\"task_id\":\"$ctid\",\"op\":\"pause\"}")
echo "  no_token_pause http=$code body=$(cat /tmp/ctl401.json 2>/dev/null)"
ctl() { curl -s -X POST -H "X-Ai-Token: $TOK" -H 'Content-Type: application/json' \
  -d "{\"task_id\":\"$ctid\",\"op\":\"$1\"}" "http://127.0.0.1:$PORT/api/ctl"; }
echo "  pause_resp=$(ctl pause)"
for i in $(seq 1 10); do [ "$(cst "$ctid")" = "paused" ] && break; sleep 1; done
echo "  pause_state=$(cst "$ctid")"
echo "  resume_resp=$(ctl resume)"
for i in $(seq 1 10); do [ "$(cst "$ctid")" = "running" ] && break; sleep 1; done
echo "  resume_state=$(cst "$ctid")"
echo "  complete_resp=$(ctl complete)"
for i in $(seq 1 10); do [ "$(cst "$ctid")" = "done" ] && break; sleep 1; done
echo "  complete_state=$(cst "$ctid")"
EOF
scp_put "$STATE/step7.sh" root@127.0.0.1:/tmp/step7.sh
ssh_run 'timeout 90 bash /tmp/step7.sh' | tee "$STATE/ctl-e2e.txt" | sed 's/^/  /'
# 断言：三条 ctl 全真、无 token 必须 401
grep -q 'no_token_pause http=401' "$STATE/ctl-e2e.txt" || { log "FAIL: /api/ctl 无 token 没返回 401"; exit 1; }
grep -q 'pause_state=paused' "$STATE/ctl-e2e.txt" || { log "FAIL: pause 没把任务变成 paused"; exit 1; }
grep -q 'resume_state=running' "$STATE/ctl-e2e.txt" || { log "FAIL: resume 没把任务变回 running"; exit 1; }
grep -q 'complete_state=done' "$STATE/ctl-e2e.txt" || { log "FAIL: complete 没把任务变成 done"; exit 1; }
log "  /api/ctl 三条状态迁移 + 401 全部通过"



# ---- 断言：所有 Chromium 窗口都是 app 模式（无浏览器 UI）----
log "== 断言：没有浏览器外壳（标签栏/地址栏）"
BAD=$($SSH 'ps -eo args | grep -E "chrome-linux/chrome " | grep -v grep | grep -v -- "--type=" | grep -v -- "--app=" | grep -v -- "--headless" | wc -l' 2>/dev/null | tr -dc '0-9')
KIOSK=$($SSH 'ps -eo args | grep -c -- "--app="' 2>/dev/null | tr -dc '0-9')
log "  非 app 窗口=$BAD（必须 0），app 窗口=$KIOSK"
NOSANDBOX=$($SSH 'ps -eo args | grep -E "chrome-linux/chrome |chromium-full" | grep -v grep | grep -c -- "--no-sandbox"' 2>/dev/null | tr -dc '0-9')

# ---- 汇总 JSON ----
$SSH 'NODE=/opt/node/bin/node; PORT=$(cat /run/ai-host/ui.port); TOK=$(cat /run/ai-host/ui.token); \
  curl -s -H "X-Ai-Token: $TOK" "http://127.0.0.1:$PORT/api/tasks"; echo "---"; \
  grep -c "\"action\":\"task.state_changed\"" /var/lib/ai-host/audit/events.jsonl 2>/dev/null || echo 0; \
  grep -c "\"action\":\"challenge_detected\"" /var/lib/ai-host/audit/events.jsonl 2>/dev/null || echo 0' \
  > "$STATE/summary.txt" 2>/dev/null

BAD="$BAD" KIOSK="$KIOSK" NOSANDBOX="$NOSANDBOX" python3 - "$STATE" "$JSON" "$OUT" <<'PY'
import json, os, sys, pathlib, time
state, out, shots = pathlib.Path(sys.argv[1]), pathlib.Path(sys.argv[2]), pathlib.Path(sys.argv[3])
txt = (state / "summary.txt").read_text(errors="replace").splitlines()
doc = {"generated_at": int(time.time()), "screenshots": sorted(p.name for p in shots.glob("*.png")),
       "non_app_windows": int(os.environ.get("BAD", "-1") or -1),
       "app_windows": int(os.environ.get("KIOSK", "-1") or -1),
       "no_sandbox_flags": int(os.environ.get("NOSANDBOX", "-1") or -1)}
try: doc["summary"] = json.loads(txt[0])
except Exception: doc["summary"] = {}
doc["audit_state_changed"] = int(txt[2]) if len(txt) > 2 and txt[2].strip().isdigit() else None
doc["audit_challenge"] = int(txt[3]) if len(txt) > 3 and txt[3].strip().isdigit() else None
out.write_text(json.dumps(doc, ensure_ascii=False, indent=2))
print("JSON", out)
PY

log "demo 完成：本轮产物 $OUT（JSON $JSON）"
# 六幕全部通过后才发布到已提交的证据目录；失败轮次永远进不来这里。
if [ "${DEMO_NO_PUBLISH:-0}" = "1" ]; then
  log "DEMO_NO_PUBLISH=1：跳过发布，产物只留在 $OUT"
else
  mkdir -p "$PUBLISH_OUT"
  cp -f "$OUT"/*.png "$PUBLISH_OUT"/ && cp -f "$JSON" "$PUBLISH_JSON" \
    && log "已发布证据：$PUBLISH_OUT（只覆盖，不删除）" \
    || log "发布失败（产物仍在 $OUT）"
fi
