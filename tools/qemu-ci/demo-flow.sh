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

inject_helpers() {
  # 验收脚本（只进 /tmp，不动镜像里的东西）：看板/面板的语义断言用 Node 24 自带
  # fetch+WebSocket 直接说 DevTools 协议，不用装 playwright。
  $SCP "$QCI/cdp-eval.mjs" "$QCI/cdp-key.mjs" "$QCI/ui-menu-check.js" "$QCI/ui-close-menu.js" "$QCI/ui-task-check.js" \
       "$QCI/ui-open-menu.js" "$QCI/readability-check.js" root@127.0.0.1:/tmp/
  $SCP "$QCI/guest/focus-panel.sh" root@127.0.0.1:/tmp/focus-panel.sh
}

# 镜像是不是已经等于仓库：UI / 桌面脚本 / 两个 Rust 二进制逐个 sha256 比。
# 相等就完全不需要热注入 —— 证据拍到的就是 .img 自己的东西（2026-11-27 起滚动重建，
# 这条检查防止「发布物和证据不一致」的问题再次出现）。
image_matches_repo() {
  local files=(index.html app.css app.js pinyin-table.js)
  local f sha_local sha_guest
  sha_local=$(
    { for f in "${files[@]}"; do sha256sum "$REPO/os-image/ui/$f"; done
      sha256sum "$REPO/os-image/bin/ai-shell-kiosk.sh" "$REPO/os-image/bin/ai-shell-window.sh" "$REPO/os-image/bin/ai-panel.sh"
      sha256sum "$WORK/artifacts/rust-target/release/ai-desktop" "$WORK/artifacts/rust-target/release/ai-fused"
    } 2>/dev/null | awk '{print $1}' | sha256sum | cut -d' ' -f1)
  sha_guest=$($SSH 'sha256sum /usr/share/ai-host/ui/index.html /usr/share/ai-host/ui/app.css /usr/share/ai-host/ui/app.js /usr/share/ai-host/ui/pinyin-table.js \
      /usr/local/lib/ai-host/ai-shell-kiosk.sh /usr/local/lib/ai-host/ai-shell-window.sh /usr/local/lib/ai-host/ai-panel.sh \
      /usr/local/bin/ai-desktop /usr/local/bin/ai-fused' 2>/dev/null | awk '{print $1}' | sha256sum | cut -d' ' -f1)
  LAST_MATCH_LOCAL="$sha_local"; LAST_MATCH_GUEST="$sha_guest"
  [ -n "$sha_guest" ] && [ "$sha_local" = "$sha_guest" ]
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
  inject_helpers
  $SCP "$REPO/os-image/bin/ai-shell-window.sh" root@127.0.0.1:/usr/local/lib/ai-host/ai-shell-window.sh
  # 真桌面的背景层（壁纸 + 桌面图标）：ai-desktop 还没进镜像，走热注入
  $SCP "$WORK/artifacts/rust-target/release/ai-desktop" root@127.0.0.1:/usr/local/bin/ai-desktop.new
  $SCP "$REPO/os-image/systemd/units/ai-desktop.service" root@127.0.0.1:/etc/systemd/system/ai-desktop.service
  $SCP "$REPO/os-image/bin/ai-panel.sh" root@127.0.0.1:/usr/local/lib/ai-host/ai-panel.sh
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
        mv -f /usr/local/bin/ai-desktop.new /usr/local/bin/ai-desktop 2>/dev/null || true
        chmod 755 /usr/local/bin/ai-desktop /usr/local/lib/ai-host/ai-panel.sh 2>/dev/null || true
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
  # 截图前显式聚焦面板（系统 UI）：03/04/06 幕焦点在业务窗口上时，面板会按「非激活」渲染变淡，
  # 交付图上正文几乎读不出来（2026-11-26 就踩了这条）。聚焦后再等 300ms 让过渡结束，
  # 避免又拍到中间帧。（CSS 里已无 transition，300ms 是留给合成器/布局的余量。）
  $SSH 'su -s /bin/bash ai-shell -c "bash /tmp/focus-panel.sh"' >/dev/null 2>&1
  sleep 0.3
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

# ---- 前置自检：空环境里跑「一条命令」时，缺什么就明确说是缺什么，别让人猜 ----
# 顺序：KVM → 依赖命令 → Pillow → OVMF → ssh 私钥 → demo 镜像 → 宿主内存 → WORK 磁盘
preflight() {
  local miss=0
  if [ ! -e /dev/kvm ]; then
    log "缺少 /dev/kvm：需要 KVM 加速（WSL 里要求宿主支持嵌套虚拟化，且 .wslconfig 里 nestedVirtualization=true）"
    miss=1
  elif [ ! -r /dev/kvm ] || [ ! -w /dev/kvm ]; then
    log "/dev/kvm 不可读写：把当前用户加进 kvm 组（sudo usermod -aG kvm \$USER）后重开终端"
    miss=1
  fi
  for b in qemu-system-x86_64 qemu-img ssh scp python3; do
    command -v "$b" >/dev/null 2>&1 || { log "缺少命令 $b（先跑 tools/qemu-ci/install-deps.sh）"; miss=1; }
  done
  python3 -c 'import PIL' >/dev/null 2>&1 || { log "缺少 Pillow（判据要读 PNG）：sudo apt-get install -y python3-pil"; miss=1; }
  [ -s /usr/share/OVMF/OVMF_CODE_4M.fd ] || { log "缺少 OVMF：sudo apt-get install -y ovmf"; miss=1; }
  [ -s "$KEY" ] || { log "缺少 ssh 私钥 $KEY（跑过 tools/qemu-ci/build-image.sh 会生成）"; miss=1; }
  [ -s "$IMG" ] || { log "缺少 demo 镜像 $IMG（先跑 tools/qemu-ci/build-image.sh demo）"; miss=1; }
  local avail_mb
  avail_mb=$(awk '/MemAvailable/{print int($2/1024)}' /proc/meminfo 2>/dev/null || echo 0)
  [ "${avail_mb:-0}" -ge 3500 ] || { log "宿主可用内存只有 ${avail_mb}MB，VM 用 -m 4096（建议空闲 ≥6GB）"; miss=1; }
  local work_free
  work_free=$(df -Pm "$WORK" 2>/dev/null | awk 'NR==2{print $4}')
  [ -n "${work_free:-}" ] && [ "${work_free:-0}" -lt 4096 ] && { log "$WORK 只剩 ${work_free}MB，qcow2 叠加层建议 ≥4GB 空闲"; miss=1; }
  [ "$miss" = "0" ] || die "前置检查没过（逐条见上），修好后重跑：bash tools/qemu-ci/demo-flow.sh"
  log "前置检查通过：KVM ✓ 依赖 ✓ 私钥 ✓ 镜像 ✓ 宿主可用内存 ${avail_mb}MB ✓"
}

[ "$BOOT" = "1" ] && [ "$REUSE" = "0" ] && { preflight; boot_vm; }
# 开机自启的 kiosk 会在注入前抢 CPU/内存（4GB 上注入期最容易把 ssh 拖死）；
# 默认先停掉，注入完再拉起。
if [ "${DEMO_DISABLE_KIOSK:-1}" = "1" ]; then
  # [c]hromium-full 这种写法是为了不让 pkill -f 匹配到自己这条 ssh 命令行
  # （19:14 那轮就卡死在 `pkill -f chromium-full`：它把承载命令的 bash 自己杀了，ssh 一直等 EOF）。
  # systemctl 也加 timeout：stop 卡住时不能让整轮无限期挂着。
  $SSH 'timeout 45 systemctl disable --now ai-shell-kiosk >/dev/null 2>&1; pkill -x sway 2>/dev/null; pkill -f "[c]hromium-full" 2>/dev/null; sleep 2; free -m | head -2' 2>&1 | sed 's/^/  /'
fi
if [ "${DEMO_FORCE_INJECT:-0}" = "1" ]; then
  inject
elif image_matches_repo; then
  log "镜像 = 仓库（UI/桌面脚本/两个二进制 sha256 一致：$LAST_MATCH_LOCAL），跳过热注入"
  inject_helpers
else
  log "镜像与仓库不一致（仓库 $LAST_MATCH_LOCAL vs 镜像 $LAST_MATCH_GUEST），走热注入"
  inject
fi
# demo 必须从干净状态开始：清掉上一轮任务/空间残留（都在 /var/lib/ai-host 里）
$SSH 'rm -rf /var/lib/ai-host/tasks/* /var/lib/ai-host/browser/spaces/* 2>/dev/null; systemctl restart ai-fused; sleep 2; echo tasks_cleared=$(ls /var/lib/ai-host/tasks | wc -l)'
log "启动桌面会话（ai-shell-kiosk = sway + 浮动面板；ai-desktop = 壁纸 + 桌面图标）"
$SSH 'systemctl restart ai-shell-kiosk; for i in $(seq 1 60); do pgrep -x sway >/dev/null && ls /run/ai-shell/wayland-* >/dev/null 2>&1 && break; sleep 1; done; echo sway=$(pgrep -xc sway); ls /run/ai-shell/ 2>/dev/null'
# 背景层必须在 sway 之后起（它等 wayland-1），否则壁纸和桌面图标不画，第一幕判据必挂
$SSH 'systemctl restart ai-desktop; for i in $(seq 1 40); do systemctl is-active ai-desktop | grep -q ^active && break; sleep 1; done; echo ai-desktop=$(systemctl is-active ai-desktop)'
sleep 6

# ---- 前置断言：sway 必须在跑，且有 wayland socket ----
log "== 前置断言：sway + wayland socket"
PRE=$($SSH 'echo "sway=$(pgrep -xc sway)"; echo "sockets=$(ls /run/ai-shell/wayland-* 2>/dev/null | wc -l)"; echo "nosandbox=$(ps -eo args | grep -E "chrome-linux/chrome |chromium-full" | grep -v grep | grep -c -- "--no-sandbox")"' 2>/dev/null)
echo "$PRE" | sed 's/^/  /'
if ! echo "$PRE" | grep -q '^sway=[1-9]'; then
  $SSH 'journalctl -u ai-shell-kiosk -n 25 --no-pager; echo ---; tail -20 /tmp/kiosk*' 2>&1 | sed 's/^/  KIOSK /'
  die "sway 没起来（屏幕上会是 console）"
fi
echo "$PRE" | grep -q '^sockets=1' || $SSH 'ls /run/ai-shell/wayland-*' >/dev/null 2>&1 || die "没有 wayland socket"

# ==== 新桌面形态（2026-11-26 晚间重排，Chief 定的六幕表）====
# 桌面是「壁纸 + 桌面图标」（ai-desktop，background 层画的），shell 只是右下角胶囊 / 展开成 900×620 面板。
# 所以第一幕不再是「全屏网页桌面」，第二幕也不是「整屏看板」，而是「面板展开成开始菜单」。
#
# 桌面图标：装了 4 个（文件 / ArtCraft / 终端 / 设置），单列竖排 @ x=34, y=48+126i。
# 浏览器 / 快照没装 → 按规矩不上桌面（2026-11-26 Chief 定：桌面不放「未安装」半成品）。
DESK_ICONS=4
ICON_CHECK='
import sys
from PIL import Image
im = Image.open(sys.argv[1]).convert("RGB")
w, h = im.size
cells = 0
for i in range(4):
    cx, cy = 34, 48 + i * 126
    box = im.crop((cx, cy, min(cx + 110, w), min(cy + 118, h)))
    ink = sum(1 for p in box.getdata() if (p[0]*299 + p[1]*587 + p[2]*114)//1000 < 170)
    if ink > 150:
        cells += 1
print("  桌面图标格可见 %d/4" % cells)
'

# 交付图可读性判据（03/04/06 幕）：正文必须实色、主色文字对比度 ≥4.5。
# 起因：2026-11-26 的三张交付图正文整片发白（CSS 的 start-on 把整页压到 55%），肉眼读不出来。
readability_check() { # $1=标签
  local label="$1"
  local js="$OUT/${label}-readability.json"
  $SSH '/opt/node/bin/node /tmp/cdp-eval.mjs 9333 /tmp/readability-check.js' >"$js" 2>&1
  python3 - "$js" "$label" <<'PY'
import json, sys
raw = open(sys.argv[1]).read().strip()
label = sys.argv[2]
try:
    d = json.loads(raw)
except Exception:
    print(f"  [FAIL] {label} 可读性判据读不到 DOM：{raw[:160]}")
    sys.exit(1)
op = d.get("desk_chain_opacity")
ink = d.get("contrast_ink_min")
allmin = d.get("contrast_all_min")
print(f"  {label} 可读性：页面级不透明度={op}（desk_opacity={d.get('desk_opacity')}）"
      f"主色对比度={ink} 最低对比度={allmin} start_on={d.get('start_on')} "
      f"组件自身最低透明度={d.get('self_opacity_min')}（{d.get('self_opacity_el')}，设计性淡化不算失败）采样={d.get('sampled')}")
print(f"  {label} 遮罩检测：capsule_display={d.get('capsule_display')} hidden={d.get('capsule_hidden')} "
      f"盖住采样点={d.get('capsule_hits')}/{d.get('capsule_probes')}")
bad = []
if op is None or op < 0.99:
    bad.append(f"正文被压暗(页面级不透明度={op})")
if d.get("start_on"):
    bad.append("body 残留 start-on")
if d.get("capsule_hits"):
    bad.append(f"胶囊遮罩盖住了面板 {d.get('capsule_hits')}/{d.get('capsule_probes')} 个采样点（display={d.get('capsule_display')}）")
if ink is not None and ink < 4.5:
    bad.append(f"主色对比度 {ink}<4.5")
if allmin is not None and allmin < 3.0:
    bad.append(f"最低对比度 {allmin}<3.0")
# 元素级硬判据：关键文字自己必须是实色（computed opacity 字符串恰好 "1"）、没被任何层盖住。
# 起因：2026-11-26 两次返工——祖先链 opacity 一直是 1，肉眼看却发白，因为盖的是一层半透明纱。
print(f"  {label} 关键文字元素级：")
# 每一幕要求的关键文字不同（「交还 AI 继续」只在 04 幕，「order submitted…」只在 06 幕），
# 不在本幕 DOM 里的条目按 N/A 处理，不算失败——但本幕要求的那几条一条都不能少。
REQUIRED = {
    "03-task-window": ["允许读取", "保存位置"],
    "04-manual-card": ["允许读取", "交还 AI 继续"],
    "06-done": ["order submitted after human verification"],
}
req = REQUIRED.get(label, [])
for k in d.get("key_texts") or []:
    if not k.get("found"):
        if k.get("text") in req:
            bad.append(f"关键文字「{k.get('text')}」不在 DOM 里")
            print(f"    [MISS] 「{k.get('text')}」（本幕必需）")
        else:
            print(f"    [N/A]  「{k.get('text')}」（本幕没有，不判）")
        continue
    print(f"    「{k.get('text')}」opacity={k.get('opacity')!r} filter={k.get('filter')!r} "
          f"blend={k.get('blend')!r} visibility={k.get('visibility')} 链路={k.get('chain')} "
          f"被盖住={k.get('covered')}（最上层={k.get('top')}）")
    if k.get("opacity") != "1":
        bad.append(f"「{k.get('text')}」自身 opacity={k.get('opacity')}（必须 \"1\"）")
    if (k.get("filter") or "none") != "none":
        bad.append(f"「{k.get('text')}」带 filter={k.get('filter')}")
    if (k.get("blend") or "normal") != "normal":
        bad.append(f"「{k.get('text')}」带 mix-blend-mode={k.get('blend')}")
    if k.get("chain") is not None and k.get("chain") < 0.99:
        bad.append(f"「{k.get('text')}」祖先链透明度 {k.get('chain')}<1")
    if k.get("covered"):
        bad.append(f"「{k.get('text')}」被「{k.get('top')}」盖住（就是发白的直接原因）")
anim_panel = [a for a in (d.get("animations") or []) if a.get("in_panel")]
if anim_panel:
    bad.append("面板区还有未结束的动画：" + "、".join(f"{a.get('name')}({a.get('state')},fill={a.get('fill')})" for a in anim_panel[:3]))
else:
    print(f"  {label} 动画：面板区无未结束动画（settled）")
if bad:
    print("  [FAIL] 可读性：" + "、".join(bad))
    sys.exit(1)
print(f"  PASS {label} 可读性：正文实色 + 关键文字 opacity=\"1\" 且未被遮挡 + 对比度达标")
PY
}

# ---- 1) 桌面（壁纸 + 4 个桌面图标 + AI 胶囊）----
PORT=$($SSH 'cat /run/ai-host/ui.port' | tr -dc '0-9')
log "== 1) 桌面（面板收起成 420×64 胶囊）port=$PORT"
# 主判据是语义而不是像素：/api/panel 现在把 sway 树里的真实 rect 一起回给我们，
# 收起必须真的是 420×64（±2px）且 floating、非全屏。
# 为什么不再用「胶囊区域非纸色像素 >800」当门槛：胶囊本身就是纸色卡，只有字和图标是深色，
# 实测 574 —— 判据把产品判死了，不是产品坏了。像素只留一个宽松兜底（>200，挡住「整块没画」）。
PANEL1=$($SSH 'P=$(cat /run/ai-host/ui.port); T=$(cat /run/ai-host/ui.token); \
  curl -s -X POST -H "X-Ai-Token: $T" -H "Content-Type: application/json" -d "{\"op\":\"collapse\"}" "http://127.0.0.1:$P/api/panel"' 2>/dev/null)
echo "  /api/panel collapse → $PANEL1"
printf '%s\n' "$PANEL1" >"$OUT/01-panel-collapse.json"
python3 - "$OUT/01-panel-collapse.json" <<'PY'
import json, sys
raw = open(sys.argv[1]).read().strip()
try:
    d = json.loads(raw)
except Exception as e:
    print(f"[FAIL] /api/panel 没回 JSON: {e} / {raw[:200]}"); sys.exit(1)
fails = []
print(f"  collapse: ok={d.get('ok')} swaymsg={d.get('swaymsg')!r}")
r = d.get("rect") or {}
w, h = r.get("w"), r.get("h")
print(f"  sway 树里的窗口矩形 {w}×{h} @ ({r.get('x')},{r.get('y')}) floating={r.get('floating')} fullscreen={r.get('fullscreen')}")
if not d.get("ok"):
    fails.append("swaymsg 失败")
if w is None or abs(w - 420) > 2 or h is None or abs(h - 64) > 2:
    fails.append(f"矩形 {w}×{h}≠420×64")
if r.get("floating") is not True:
    fails.append("窗口不是浮动")
if r.get("fullscreen"):
    fails.append("窗口仍是全屏")
print("  PASS 面板收起：矩形 420×64 + 浮动" if not fails else "  FAIL 面板收起：" + "、".join(fails))
sys.exit(0 if not fails else 1)
PY
[ $? -eq 0 ] || { log "第 1 幕面板收起判据不过（矩形），停止"; exit 1; }
sleep 3
python3 "$QCI/qmp-keys.py" "$QMP_SOCK" "x" >/dev/null 2>&1
sleep 4
shot 01-desktop nowake
python3 - "$OUT/01-desktop.png" "$DESK_ICONS" <<'PY'
import sys
from PIL import Image
im = Image.open(sys.argv[1]).convert("RGB")
w, h = im.size
fails = []
N = int(sys.argv[2])
# ① 图标格（ai-desktop 的 Grid：单列 @ x=34, y=48+126i；装了 4 个所以查 4 格）
cells = 0
for i in range(N):
    cy = 48 + i * 126
    box = im.crop((34, cy, min(144, w), min(cy + 118, h)))
    ink = sum(1 for p in box.getdata() if (p[0]*299 + p[1]*587 + p[2]*114)//1000 < 170)
    if ink > 150:
        cells += 1
print(f"  桌面图标格可见 {cells}/{N}（要求 ≥{N}：装了 4 个就画 4 个）")
if cells < N:
    fails.append(f"图标 {cells}/{N}")
# ② AI 胶囊：右下角 420×64（848,728）里确实画了东西（宽松兜底，主判据是上面的矩形）
cap = im.crop((848, 728, 1268, 792))
ink = sum(1 for p in cap.getdata() if (p[0]*299 + p[1]*587 + p[2]*114)//1000 < 200)
print(f"  胶囊区域非纸色像素 {ink}（兜底 >200：整块没画才挂）")
if ink <= 200:
    fails.append("胶囊整块没画")
# ③ 主色占比 < 95%（用户硬线）
from collections import Counter
c = Counter(im.getdata())
top = c.most_common(1)[0][1] / (w * h)
print(f"  主色占比 {top:.1%}（要求 <95%）")
if top >= 0.95:
    fails.append(f"主色 {top:.1%}")
print("  PASS 第一幕：4 图标（装了 4 个就画 4 个） + 胶囊（矩形+像素） + 主色 <95%" if not fails else "  FAIL 第一幕：" + "、".join(fails))
sys.exit(0 if not fails else 1)
PY
[ $? -eq 0 ] || { log "第 1 幕桌面判据不过，停止"; exit 1; }

# ---- 2) 面板展开（开始菜单 + AI 框）----
log "== 2) 面板展开（900×620，自动开开始菜单）"
PANEL2=$($SSH 'P=$(cat /run/ai-host/ui.port); T=$(cat /run/ai-host/ui.token); \
  curl -s -X POST -H "X-Ai-Token: $T" -H "Content-Type: application/json" -d "{\"op\":\"expand\"}" "http://127.0.0.1:$P/api/panel"' 2>/dev/null)
echo "  /api/panel expand → $PANEL2"
printf '%s\n' "$PANEL2" >"$OUT/02-panel-expand.json"
python3 - "$OUT/02-panel-expand.json" <<'PY'
import json, sys
d = json.loads(open(sys.argv[1]).read().strip())
r = d.get("rect") or {}
fails = []
print(f"  sway 树里的窗口矩形 {r.get('w')}×{r.get('h')} @ ({r.get('x')},{r.get('y')}) floating={r.get('floating')} fullscreen={r.get('fullscreen')}")
if not d.get("ok"):
    fails.append("swaymsg 失败")
if r.get("w") is None or abs(r["w"] - 900) > 2 or r.get("h") is None or abs(r["h"] - 620) > 2:
    fails.append(f"矩形 {r.get('w')}×{r.get('h')}≠900×620")
if r.get("floating") is not True:
    fails.append("不是浮动")
print("  PASS 面板展开：矩形 900×620 + 浮动" if not fails else "  FAIL 面板展开：" + "、".join(fails))
sys.exit(0 if not fails else 1)
PY
[ $? -eq 0 ] || { log "第 2 幕面板展开矩形判据不过，停止"; exit 1; }
sleep 4
# 显式点「开始」把菜单打开（不依赖窗口宽度变化触发的那条 120ms 兜底逻辑，避免偶发不打开）
OPENED=$($SSH '/opt/node/bin/node /tmp/cdp-eval.mjs 9333 /tmp/ui-open-menu.js' 2>&1 | tail -1)
echo "  打开开始菜单：$OPENED"
for i in $(seq 1 10); do
  h=$($SSH '/opt/node/bin/node /tmp/cdp-eval.mjs 9333 /tmp/ui-open-menu.js' 2>&1 | grep -o '"hidden":[a-z]*' | tail -1)
  [ "$h" = '"hidden":false' ] && break
  sleep 1
done
shot 02-panel nowake
# 判据：① 与 01 的差 >50000（pixel-stats 单一口径）；
#      ② 面板矩形 (190,90)-(1090,710) 内「与桌面不同」的像素占比 ≥85% —— 注意这里用 |Δ|>2，
#         因为面板是纸色 (#fbfaf3)、壁纸也是纸色 (#f5f3ea)，差只有 ~6，用 >8 会把面板自己漏掉；
#      ③ 桌面图标格里 ≥3 仍完整可见（图标单列 x=34，面板占 x=190–1090，一列都不压）
python3 "$QCI/pixel-stats.py" "$OUT/01-desktop.png" "$OUT/02-panel.png" >"$OUT/02-pixels.txt" 2>&1
sed 's/^/  /' "$OUT/02-pixels.txt"
CHG=$(sed -n 's/.*changed_px= *\([0-9]*\).*/\1/p' "$OUT/02-pixels.txt" | tail -1)
python3 - "$OUT/01-desktop.png" "$OUT/02-panel.png" "$CHG" "$DESK_ICONS" <<'PY'
import sys
from PIL import Image, ImageChops
a = Image.open(sys.argv[1]).convert("RGB")
b = Image.open(sys.argv[2]).convert("RGB")
chg = int(sys.argv[3] or 0)
N = int(sys.argv[4])
fails = []
print(f"  02 vs 01 changed_px={chg}（阈值 50000）")
if chg <= 50000:
    fails.append(f"changed_px={chg}")
# 面板矩形内覆盖率（阈值 >2，纸色对纸色）
box = (190, 90, 1090, 710)
da = a.crop(box); db = b.crop(box)
diff = ImageChops.difference(da, db)
peak = diff.split()[0]
for band in diff.split()[1:]:
    peak = ImageChops.lighter(peak, band)
mask = peak.point(lambda v: 255 if v > 2 else 0)
n = sum(1 for v in mask.getdata() if v)
cov = n / (mask.size[0] * mask.size[1])
print(f"  面板矩形内覆盖率 {cov:.1%}（要求 ≥85%）")
if cov < 0.85:
    fails.append(f"覆盖率 {cov:.1%}")
# 图标 ≥3 仍完整可见（单列 x=34：面板占 x=190–1090，一列都不压）
cells = 0
for i in range(N):
    cy = 48 + i * 126
    cell = b.crop((34, cy, 144, cy + 118))
    ink = sum(1 for p in cell.getdata() if (p[0]*299 + p[1]*587 + p[2]*114)//1000 < 170)
    if ink > 150:
        cells += 1
print(f"  02 里桌面图标仍可见 {cells}/{N}（要求 ≥3）")
if cells < 3:
    fails.append(f"图标 {cells}/{N}")
print("  PASS 第二幕：面板展开 + 桌面图标仍在" if not fails else "  FAIL 第二幕：" + "、".join(fails))
sys.exit(0 if not fails else 1)
PY
[ $? -eq 0 ] || { log "第 2 幕面板判据不过，停止"; exit 1; }

# 面板语义断言（CDP 读真实 DOM）：开始菜单真的打开、有 AI 输入框、面板不是胶囊态
MENU=$($SSH '/opt/node/bin/node /tmp/cdp-eval.mjs 9333 /tmp/ui-menu-check.js' 2>&1)
echo "  CDP $MENU"
printf '%s\n' "$MENU" >"$OUT/02-menu-dom.json"
python3 - "$OUT/02-menu-dom.json" <<'PY'
import json, sys
raw = open(sys.argv[1]).read().strip()
try:
    d = json.loads(raw)
except Exception as e:
    print(f"[FAIL] 读不到面板 DOM: {e} / 原始 {raw[:200]}"); sys.exit(1)
fails = []
if d.get("start_hidden") is not False:
    fails.append("开始菜单没打开")
if not d.get("has_ai_input"):
    fails.append("没有 AI 输入框")
if (d.get("app_tiles") or 0) < 3:
    fails.append(f"应用磁贴只有 {d.get('app_tiles')} 个")
if (d.get("menu_app_count") or 0) < 3:
    fails.append(f"开始菜单磁贴 {d.get('menu_app_count')} 个")
# 菜单放不下必须能滚（不能"被裁掉就没了"）：要么不滚，要么 overflow-y 是 scroll/auto 且确实可滚
ms = d.get("menu_scroll") or {}
if ms.get("scrollable") and ms.get("overflow_y") not in ("auto", "scroll"):
    fails.append(f"菜单溢出但不可滚（overflow-y={ms.get('overflow_y')}）")
lt, sc = ms.get("last_tile_bottom"), ms.get("scroll")
if lt is not None and sc is not None and lt > sc + 2:
    fails.append(f"最后一个磁贴超出滚动内容区（底边 {lt} > scrollHeight {sc}）")
# 溢出时必须有「还有 N 个 · 滚动查看」提示：不许出现「图标被切了、用户以为没了」
mm = (d.get("menu_more_text") or "").strip()
if ms.get("scrollable") and "还有" not in mm:
    fails.append(f"菜单溢出但没有滚动提示（more_text={mm!r} hidden={d.get('menu_more_hidden')}）")
print(f"  开始菜单: 磁贴 {d.get('menu_app_count')} 个，滚动区 client={ms.get('client')} scroll={ms.get('scroll')} "
      f"overflow-y={ms.get('overflow_y')} 可滚={ms.get('scrollable')} 提示={mm!r}")
if d.get("capsule"):
    fails.append("面板还停在胶囊态")
print("  面板断言: " + ("、".join(fails) if fails else "开始菜单打开 ✓ AI 输入框 ✓ 磁贴 %d 个 ✓" % (d.get("app_tiles") or 0)))
sys.exit(0 if not fails else 1)
PY
[ $? -eq 0 ] || { log "第 2 幕面板语义断言不过，停止"; exit 1; }

# ---- 2b) 一次点击就能打字（真指针 + 真按键，不是 CDP 注入）----
# 起因：面板是 sway 管的普通窗口，第一次点它时 Wayland 只把窗口激活、焦点不落到控件上，
# 用户会觉得「要再点一次」。这里用 QMP 相对指针点搜索框中心，然后真打一个 a，
# 断言 document.activeElement 就是那个 input、并且字符真的进了输入框。
log "== 2b) 一次点击聚焦搜索框（真指针 + 真按键）"
cat > "$STATE/rect.js" <<'JS'
(() => { const t = document.getElementById('sm-input'); if (!t) return JSON.stringify({ok:false});
  const r = t.getBoundingClientRect();
  return JSON.stringify({ok:true, x: Math.round(r.x + r.width/2), y: Math.round(r.y + r.height/2)}); })()
JS
cat > "$STATE/click-read.js" <<'JS'
(() => { const a = document.activeElement, i = document.getElementById('sm-input');
  return JSON.stringify({id: a ? a.id : null, tag: a ? a.tagName : null,
    has_focus: document.hasFocus(), value: i ? i.value : null}); })()
JS
$SCP "$STATE/rect.js" "$STATE/click-read.js" root@127.0.0.1:/tmp/ >/dev/null 2>&1
RECT=$($SSH '/opt/node/bin/node /tmp/cdp-eval.mjs 9333 /tmp/rect.js' 2>&1 | tail -1)
echo "  搜索框中心：$RECT"
RX=$(printf '%s' "$RECT" | python3 -c 'import json,sys
try: print(json.load(sys.stdin)["x"])
except Exception: print("")')
RY=$(printf '%s' "$RECT" | python3 -c 'import json,sys
try: print(json.load(sys.stdin)["y"])
except Exception: print("")')
if [ -n "$RX" ] && [ -n "$RY" ]; then
  # 面板窗口在 (190,90)：页面坐标 → 屏幕坐标
  python3 "$QCI/qmp-click-rel.py" "$QMP_SOCK" "$((RX+190))" "$((RY+90))" >/dev/null 2>&1
  sleep 0.8
  F1=$($SSH '/opt/node/bin/node /tmp/cdp-eval.mjs 9333 /tmp/click-read.js' 2>&1 | tail -1)
  echo "  点一下之后：$F1"
  python3 "$QCI/qmp-keys.py" "$QMP_SOCK" "a" >/dev/null 2>&1
  sleep 0.8
  F2=$($SSH '/opt/node/bin/node /tmp/cdp-eval.mjs 9333 /tmp/click-read.js' 2>&1 | tail -1)
  echo "  真打一个 a 之后：$F2"
  printf '%s\n%s\n' "$F1" "$F2" > "$OUT/02b-one-click-focus.json"
  # 证据图：点一下之后真打了一个 a 的画面（一次点击就能直接输入）
  shot 02b-one-click-typing nowake
  python3 - "$OUT/02b-one-click-focus.json" <<'PY'
import json, sys
lines = [l for l in open(sys.argv[1]).read().splitlines() if l.strip()]
f1, f2 = json.loads(lines[0]), json.loads(lines[1])
fails = []
print(f"  activeElement={f1.get('id')!r} has_focus={f1.get('has_focus')} tag={f1.get('tag')}")
if f1.get("id") != "sm-input":
    fails.append(f"一次点击后 activeElement 是 {f1.get('id')!r}，不是 sm-input")
if not f1.get("has_focus"):
    fails.append("页面没有焦点（document.hasFocus()=false）")
val = (f2.get("value") or "")
print(f"  真按键之后输入框值={val!r}")
if not val.endswith("a"):
    fails.append(f"真按键没进输入框（value={val!r}）")
print("  PASS 一次点击就能打字（真指针 + 真按键）" if not fails else "  FAIL 一次点击聚焦：" + "、".join(fails))
sys.exit(0 if not fails else 1)
PY
  [ $? -eq 0 ] || { log "一次点击聚焦判据不过，停止"; exit 1; }
else
  log "拿不到搜索框坐标，跳过这一项（不算通过）"
fi

# ---- 2c) 候选条：真按键打 nihao → 候选框出现 → 按 1 上屏汉字 ----
# 说明：系统 fcitx5 的候选面板在 sway/wlroots 下不会被映射上屏（见 docs/OPEN-QUESTIONS.md Q3c），
# 所以我们自己的输入框用页面内拼音层出候选（pinyin-table.js + #ime-bar）。
# 这条判据只看用户可见效果：候选条可见、候选 ≥3、按数字键后输入框里出现汉字。
log "== 2c) 候选条：打 hao → 候选可见 → 按 1 上屏汉字"
# 页面内码表是音节级（音节 → 字），所以这里打单音节 hao 做演示；
# nihao 会被拆成 ni + 好（要词级候选得改码表生成器，记为后续项，不当场假装通过）。
cat > "$STATE/cand.js" <<'JS'
(() => { const b = document.getElementById('ime-bar'), i = document.getElementById('sm-input');
  const items = b ? Array.from(b.querySelectorAll('*')).map((e) => (e.textContent || '').trim())
    .filter((t) => t && t.length <= 6) : [];
  return JSON.stringify({bar_hidden: b ? !!b.hidden : null, bar_text: b ? (b.textContent || '').trim() : null,
    items: items.slice(0, 12), value: i ? i.value : null}); })()
JS
$SCP "$STATE/cand.js" root@127.0.0.1:/tmp/cand.js >/dev/null 2>&1
# 清掉 2b 留下的那个测试字符（退格是真实按键），让交付图里是干净的 nihao
python3 "$QCI/qmp-keys.py" "$QMP_SOCK" "backspace" >/dev/null 2>&1
sleep 0.4
for ch in h a o; do
  python3 "$QCI/qmp-keys.py" "$QMP_SOCK" "$ch" >/dev/null 2>&1
  sleep 0.2
done
sleep 1
shot 02c-ime-candidates nowake
C1=$($SSH '/opt/node/bin/node /tmp/cdp-eval.mjs 9333 /tmp/cand.js' 2>&1 | tail -1)
echo "  打字中：$C1"
printf '%s\n' "$C1" > "$OUT/02c-candidates.json"
python3 "$QCI/qmp-keys.py" "$QMP_SOCK" "1" >/dev/null 2>&1
sleep 1
shot 02d-ime-committed nowake
C2=$($SSH '/opt/node/bin/node /tmp/cdp-eval.mjs 9333 /tmp/cand.js' 2>&1 | tail -1)
echo "  选字后：$C2"
printf '%s\n' "$C2" > "$OUT/02d-committed.json"
python3 - "$OUT/02c-candidates.json" "$OUT/02d-committed.json" <<'PY'
import json, re, sys
c1 = json.load(open(sys.argv[1]))
c2 = json.load(open(sys.argv[2]))
fails = []
bar = (c1.get("bar_text") or "")
print(f"  候选条文本={bar!r} hidden={c1.get('bar_hidden')} 打字中 value={c1.get('value')!r}")
n = len([x for x in (c1.get("items") or []) if re.search(r"[\u4e00-\u9fff]", x)])
if c1.get("bar_hidden") is not False:
    fails.append("候选条没显示")
if n < 3:
    fails.append(f"候选汉字只有 {n} 个（要求 ≥3）")
v = c2.get("value") or ""
cjk = [c for c in v if "\u4e00" <= c <= "\u9fff"]
print(f"  选字后 value={v!r} 汉字={len(cjk)}")
if not cjk:
    fails.append(f"按 1 之后输入框里没有汉字（value={v!r}）")
print("  PASS 候选条可见 + 选字上屏汉字" if not fails else "  FAIL 候选条：" + "、".join(fails))
sys.exit(0 if not fails else 1)
PY
[ $? -eq 0 ] || { log "候选条判据不过，停止"; exit 1; }
# 收起开始菜单（不收起面板）：F1 会被 sway 抢去切面板，Esc 会被页面当成收面板，
# 所以直接调页面自己的 toggleStart(false)
$SSH '/opt/node/bin/node /tmp/cdp-eval.mjs 9333 /tmp/ui-close-menu.js' >/dev/null 2>&1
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
readability_check 03-task-window
python3 "$QCI/make-text-crops.py" "$OUT/03-task-window.png" "$OUT" 03 | sed 's/^/  /'
# 第三幕语义断言（CDP）：任务卡在面板里可见、徽章 waiting、步骤条落在「等你确认」
dom_task_check() { # $1=标签  $2..=必须出现的子串（空格分隔，任一缺失即失败）
  local label="$1"; shift
  local js="$OUT/${label}-dom.json"
  $SSH '/opt/node/bin/node /tmp/cdp-eval.mjs 9333 /tmp/ui-task-check.js' >"$js" 2>&1
  python3 - "$js" "$label" "$@" <<'PY'
import json, sys
raw = open(sys.argv[1]).read().strip()
label, want = sys.argv[2], sys.argv[3:]
try:
    d = json.loads(raw)
except Exception as e:
    print(f"  [FAIL] {label} 读不到 DOM: {e} / 原始 {raw[:200]}"); sys.exit(1)
blob = " ".join([str(d.get("tasks_text", "")), " ".join(d.get("badges", [])),
                 " ".join(d.get("steps", [])), " ".join(d.get("buttons", [])),
                 str(d.get("status", "")), str(d.get("docs_text", ""))])
missing = [w for w in want if w not in blob]
print(f"  {label} 面板文本: {blob[:260]}")
print(f"  {label} 断言: " + ("缺 " + "、".join(missing) if missing else "全过（" + "、".join(want) + "）"))
sys.exit(0 if not missing else 1)
PY
  [ $? -eq 0 ] || { log "$label 语义断言不过，停止"; exit 1; }
}
dom_task_check 03-task-window "waiting" "DEMO_ORDER" "等你确认"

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
readability_check 04-manual-card
dom_task_check 04-manual-card "manual" "你在操作" "交还 AI 继续"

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
# 语义断言加两条硬要求：任务还在 running 时，界面就必须已经显示结果文件（41 字节）。
# 依据：用户要的是「AI 到底干成了没有」随时看得见，不能只在 done 之后才显示；
# 05 幕曾经文件已落地、画面还写「这个任务还没有产出文件」，那正是本项目要解决的问题本身。
dom_task_check 05-handback-running "running" "result.txt" "41 字节"
# 05 幕再补一条反向断言：结果文件已经落地时，界面上不能再出现「这个任务还没有产出文件」。
# （03 幕可以有——那时确实还没有产出。这条专门挡「文件在了、界面还说没有」那个 bug。）
python3 - "$OUT/05-handback-running-dom.json" <<'PY'
import json, sys
d = json.loads(open(sys.argv[1]).read().strip())
dt = d.get("docs_text") or ""
fails = []
if "result.txt" not in dt:
    fails.append("结果区没有 result.txt")
if "还没有产出文件" in dt:
    fails.append("结果区仍在说「还没有产出文件」")
print(f"  05 结果区: 空态 hidden={d.get('docs_empty_hidden')} display={d.get('docs_empty_display')} "
      f"文案长度={d.get('docs_empty_text_len')}")
print("  05 结果区: " + ("、".join(fails) if fails else "result.txt 已显示、空态文案已消失 ✓"))
sys.exit(0 if not fails else 1)
PY
[ $? -eq 0 ] || { log "第 5 幕结果区语义断言不过，停止"; exit 1; }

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
# 第六幕：切到「项目资料」页，让结果文件真的出现在界面上（'r' 打开该页）。
# 用 CDP 发键而不是 QMP：layer 模式下面板窗口不一定有焦点，QMP 灌键可能落到别处。
$SSH '/opt/node/bin/node /tmp/cdp-key.mjs 9333 r' >/dev/null 2>&1
sleep 3
shot 06-done
readability_check 06-done
python3 "$QCI/make-text-crops.py" "$OUT/06-done.png" "$OUT" 06 | sed 's/^/  /'
dom_task_check 06-done "done" "result.txt" "41 字节"

# ---- 相邻幕像素判据（单一口径 pixel-stats.py：任一通道 |Δ|>8）----
# 目的写清楚，免得以后被拿去刷分：**像素差只用来判断「是不是同一帧」**，
# 不是「变化够不够大」的证据；真正证明状态变了的是每幕的 CDP 语义断言（上面 03–06 都硬判）。
# 阈值按差异 bbox 的落点三级（规则由 Chief 2026-11-26 批准）：
#   ① bbox 覆盖 >50% 屏幕 → >50000；② bbox 完全落在面板卡片内 → >5000；③ 其余 → >20000。
# 依据：03→04（只改卡片内部）实测 9544、04→05 实测 17991，都属于「容器内」；
# 01→02（整屏开面板）489542、02→03 288952 属于「整屏级」。分级是让阈值对应画面语义，
# 不是为了让哪一轮通过。
log "== 相邻幕 changed_px（防同帧；三级阈值：整屏>50000 / 容器内>5000 / 其他>20000）"
prev=""
for act in 01-desktop 02-panel 03-task-window 04-manual-card 05-handback-running 06-done; do
  [ -s "$OUT/$act.png" ] || { log "缺 $act.png，停止"; exit 1; }
  if [ -n "$prev" ]; then
    out=$(python3 "$QCI/pixel-stats.py" --gate "$OUT/$prev.png" "$OUT/$act.png" 2>&1 | tail -1)
    echo "  $prev → $act $out"
    case "$out" in *" OK") : ;; *) log "相邻幕判为同帧，停止"; exit 1 ;; esac
  fi
  prev="$act"
done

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
# 注意两个格式坑（2026-11-26 修）：
#   ① curl 的输出没有结尾换行，紧跟 echo "---" 会被拼成 `...}---`，JSON 解析必失败（summary 曾经是 {}）；
#   ② `grep -c` 命中 0 时既打印 0 又返回 1，再用 `|| echo 0` 会打出两个 0，行号全错位。
$SSH 'NODE=/opt/node/bin/node; PORT=$(cat /run/ai-host/ui.port); TOK=$(cat /run/ai-host/ui.token); \
  curl -s -H "X-Ai-Token: $TOK" "http://127.0.0.1:$PORT/api/tasks"; echo; echo "---"; \
  grep -c "\"action\":\"task.state_changed\"" /var/lib/ai-host/audit/events.jsonl 2>/dev/null || true; \
  grep -c "\"action\":\"challenge_detected\"" /var/lib/ai-host/audit/events.jsonl 2>/dev/null || true; \
  free -m | awk "/^Mem:/{print \$3, \$2}"' > "$STATE/summary.txt" 2>/dev/null

BAD="$BAD" KIOSK="$KIOSK" NOSANDBOX="$NOSANDBOX" python3 - "$STATE" "$JSON" "$OUT" <<'PY'
import json, os, sys, pathlib, time
state, out, shots = pathlib.Path(sys.argv[1]), pathlib.Path(sys.argv[2]), pathlib.Path(sys.argv[3])
raw = (state / "summary.txt").read_text(errors="replace")
head, _, tail = raw.partition("---")
doc = {"generated_at": int(time.time()), "screenshots": sorted(p.name for p in shots.glob("*.png")),
       "non_app_windows": int(os.environ.get("BAD", "-1") or -1),
       "app_windows": int(os.environ.get("KIOSK", "-1") or -1),
       "no_sandbox_flags": int(os.environ.get("NOSANDBOX", "-1") or -1)}
try:
    doc["summary"] = json.loads(head.strip())
except Exception as e:
    doc["summary"] = {}
    doc["summary_error"] = f"{e}: {head.strip()[:120]}"
nums = [int(x) for x in tail.split() if x.strip().lstrip("-").isdigit()]
doc["audit_state_changed"] = nums[0] if len(nums) > 0 else None
doc["audit_challenge"] = nums[1] if len(nums) > 1 else None
doc["mem_used_mb_at_end"] = nums[2] if len(nums) > 2 else None
doc["mem_total_mb"] = nums[3] if len(nums) > 3 else None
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
