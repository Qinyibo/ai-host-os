#!/bin/bash
# AI Host OS — 应用主机防火墙规则集。
#
# 设计口径：**防火墙失败绝不阻塞开机**（Chief 明确要求）。
# 所以本脚本永远 exit 0：nft 失败时只写 journal，不进入 failed 状态，
# 也不让 multi-user.target 卡住。失败信号留在 journal（`journalctl -t ai-firewall`），
# 用 `nft list ruleset` 也能立刻看出有没有 policy drop。
set -uo pipefail

NFT=/usr/sbin/nft
RULES=/etc/ai-host/nft/firewall.nft

log() { logger -t ai-firewall "$*" 2>/dev/null || true; }

if [ ! -r "$RULES" ]; then
	log "FATAL: 规则文件不存在: $RULES（防火墙未生效）"
	echo "ai-firewall: missing $RULES" >&2
	exit 0
fi

if out=$("$NFT" -f "$RULES" 2>&1); then
	drops=$("$NFT" list ruleset 2>/dev/null | grep -c 'policy drop' || true)
	log "ruleset applied (policy drop 链数=$drops)"
	exit 0
fi

log "FATAL: nft -f 失败（防火墙未生效）: $(echo "$out" | head -3 | tr '\n' ' ')"
echo "ai-firewall: nft apply failed: $out" >&2
exit 0
