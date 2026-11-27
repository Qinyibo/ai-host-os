#!/bin/bash
# launcher-check.sh —— 给 运行系统.cmd 用的启动前自检 + 构建 + 启动
#
# 为什么逻辑放在 bash 里：.cmd 文件里的中文会被 cmd 的代码页解析坏（UTF-8/GBK 都踩过），
# 所以 .cmd 只做纯 ASCII 的分支跳转，所有给人看的提示由这里用 UTF-8 打印
# （.cmd 开头已经 chcp 65001）。这样提示能说清楚，也不会再被编码问题吃掉。
#
# 退出码（.cmd 按这个分支，别改）：
#   0   一切就绪（并已启动 VM / --check 模式直接返回）
#   3   没有 KVM
#   4   没有 demo 镜像（--check 模式；非 check 模式会自动构建）
#   5   镜像构建失败
#   6   启动脚本本身失败
set -uo pipefail

DISTRO="${AIHOST_DISTRO:-ai-host-build}"
KVM="${AIHOST_KVM:-/dev/kvm}"
IMG="${AIHOST_IMG:-/srv/ai-host-os/images/ai-host-os-demo.img}"
REPO="${AIHOST_REPO:-/mnt/d/AI-Host-OS}"
CHECK_ONLY="${AIHOST_CHECK_ONLY:-0}"
shift_args=()
for a in "$@"; do
  case "$a" in
    --check) CHECK_ONLY=1 ;;
    *) shift_args+=("$a") ;;
  esac
done

ok()  { printf '  [OK] %s\n' "$*"; }
bad() { printf '  [X]  %s\n' "$*"; }

echo
echo "  AI Host OS demo —— 4GB 口径、1280x800 的 QEMU 窗口"
echo

# ① KVM
if [ ! -e "$KVM" ]; then
  bad "这台机器上没有 $KVM（WSL 里没开嵌套虚拟化）。"
  echo
  echo "      打开或新建 %USERPROFILE%\\.wslconfig，加入这三行："
  echo "          [wsl2]"
  echo "          nestedVirtualization=true"
  echo "      然后执行：   wsl --shutdown"
  echo "      等 8 秒重新双击本文件；用下面这条确认设备在："
  echo "          wsl -d $DISTRO -- ls -l /dev/kvm"
  exit 3
fi
ok "$KVM 存在（硬件加速可用）"

# ② 镜像
if [ ! -f "$IMG" ]; then
  echo "  [i]  还没有 demo 镜像：$IMG"
  echo "       第一次会自动构建（约 3 分钟，要联网），现在开始……"
  if [ "$CHECK_ONLY" = "1" ]; then
    echo "       --check 模式：不自动构建，直接返回。去掉 --check 再双击就会构建。"
    exit 4
  fi
  echo
  if ! bash "$REPO/tools/qemu-ci/build-image.sh" demo; then
    bad "镜像构建失败。日志在："
    echo "          /srv/ai-host-os/logs/build-image.log（或该目录下最新的一份）"
    echo "       常见原因：没联网 / apt 源不可达 / 磁盘不足 10GB。"
    exit 5
  fi
  [ -f "$IMG" ] || { bad "构建脚本返回成功，但镜像还是不在了：$IMG"; exit 5; }
  echo
  echo "       构建完成，继续启动……"
fi
ok "镜像 $IMG 在（$(du -h "$IMG" 2>/dev/null | cut -f1) 表观）"

if [ "$CHECK_ONLY" = "1" ]; then
  echo
  ok "自检通过（--check 只看环境，不启动 VM）"
  exit 0
fi

# ③ 启动（和双击路径完全一致：run-local.sh）
echo
echo "  正在启动 QEMU（关窗口，或在 guest 里 poweroff 就退出）……"
if ! bash "$REPO/tools/qemu-ci/run-local.sh" --gtk "${shift_args[@]}"; then
  bad "QEMU 启动后返回了错误。"
  echo
  echo "      先看有没有窗口：有时被别的窗口挡住，或开在了副屏。"
  echo "      换一种显示方式（VNC，连 127.0.0.1:5901）："
  echo "          wsl -d $DISTRO -- bash $REPO/tools/qemu-ci/run-local.sh --vnc"
  echo "      日志：      /srv/ai-host-os/logs/run-local-*.log"
  echo "      串口日志：  /srv/ai-host-os/run/local-demo/serial.log"
  exit 6
fi
exit 0
