#!/bin/bash
# 启动成功标记：进入 userspace 后把 grubenv 里的 boot_success 置 1、计数清掉。
# 引导器靠它判断"这一槽已经成功跑起来"，从而不再消耗启动次数。
set -uo pipefail

ENV_FILE="${ENV_FILE:-/boot/efi/boot/grub/grubenv}"
slot="$(grep -o 'ai_slot=[AB]' /proc/cmdline 2>/dev/null | head -1 | cut -d= -f2)"
slot="${slot:-unknown}"

if [ ! -f "$ENV_FILE" ]; then
  echo "ai-boot-health: 没有 $ENV_FILE（非 GRUB 布局？）slot=$slot"
  exit 0
fi

if command -v grub-editenv >/dev/null 2>&1; then
  grub-editenv "$ENV_FILE" set boot_success=1 boot_counter=-1
  echo "ai-boot-health: slot=$slot 已标记成功（boot_success=1 boot_counter=-1）"
else
  echo "ai-boot-health: 缺 grub-editenv，跳过"
  exit 0
fi
