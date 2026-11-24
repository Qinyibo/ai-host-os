#!/bin/bash
# 出网分层探针（CI 前置检查用）：resolv.conf -> 路由 -> DNS -> 直连 IP -> 域名。
# 输出一行 JSON；egress_ok=false 时 CI 应当 fail，不许再产出 chrome-error 样本。
set -uo pipefail

RESOLV="$(tr '\n' ' ' </etc/resolv.conf 2>/dev/null)"
ROUTE="$(ip route 2>/dev/null | tr '\n' ' ')"
ADDR="$(ip -br addr 2>/dev/null | tr '\n' ' ')"

DNS_GETENT="$(getent hosts example.com 2>&1 | head -1)"
if command -v nslookup >/dev/null 2>&1; then
  DNS_NSLOOKUP="$(nslookup example.com 10.0.2.3 2>&1 | tr '\n' ' ' | cut -c1-160)"
else
  DNS_NSLOOKUP="(nslookup 未安装)"
fi

if command -v curl >/dev/null 2>&1; then
  CURL_IP="$(curl -sS -m 6 -o /dev/null -w '%{http_code}' http://1.1.1.1 2>&1 | tail -1)"
  CURL_DOMAIN="$(curl -sS -m 8 -o /dev/null -w '%{http_code}' https://example.com 2>&1 | tail -1)"
else
  # 没有 curl 时用 node 兜底，避免把"工具缺失"误判成"没网"
  CURL_IP="node-only"
  CURL_DOMAIN="$(/opt/node/bin/node -e 'fetch("https://example.com",{signal:AbortSignal.timeout(8000)}).then(r=>console.log(r.status)).catch(e=>console.log("ERR"))' 2>/dev/null | tail -1)"
fi

EGRESS_OK=false
case "$CURL_DOMAIN" in 2*|3*) EGRESS_OK=true ;; esac

# 清洗：JSON 字符串里不能有原始 tab / 换行 / 控制字符
clean() { printf '%s' "$1" | tr '\t\r' '  ' | tr '\n' ' ' | tr -cd '\11\12\15\40-\176'; }

printf '{"resolv":"%s","route":"%s","addr":"%s","dns_getent":"%s","dns_nslookup":"%s","curl_ip":"%s","curl_domain":"%s","egress_ok":%s}\n' \
  "$(clean "$RESOLV")" "$(clean "$ROUTE")" "$(clean "$ADDR")" "$(clean "$DNS_GETENT")" \
  "$(clean "$DNS_NSLOOKUP")" "$(clean "$CURL_IP")" "$(clean "$CURL_DOMAIN")" "$EGRESS_OK"
