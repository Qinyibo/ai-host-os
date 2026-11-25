#!/usr/bin/env node
// guest 出网诊断：分开测 DNS / TCP / TLS，避免把"DNS 挂了"误判成"没有网"。
// 额外识别"宿主本地代理返回 fake-ip（198.18.0.0/15）"这种污染场景：
// 此时普通 DNS 会给出假地址，但 DoH 仍能拿到真实 IP。
import dns from "node:dns/promises";
import net from "node:net";

const FAKE_IP_RE = /^198\.18\./;
const DOH_URL = process.env.DOH_URL ?? "https://1.1.1.1/dns-query";
const out = {};

try { out.dns_example = (await dns.lookup("example.com")).address; }
catch (e) { out.dns_example = `ERR ${e.code ?? e.message}`; }

out.fake_ip = typeof out.dns_example === "string" && FAKE_IP_RE.test(out.dns_example);

// DoH 对照：绕过 guest 的 53 端口，直接问 HTTPS 上的解析器
try {
  const r = await fetch(`${DOH_URL}?name=example.com&type=A`, {
    headers: { accept: "application/dns-json" },
    signal: AbortSignal.timeout(6000),
  });
  const j = await r.json();
  const ips = (j.Answer ?? []).filter((a) => a.type === 1).map((a) => a.data);
  out.doh_example = ips.find((ip) => !FAKE_IP_RE.test(ip)) ?? null;
} catch (e) {
  out.doh_example = `ERR ${e.cause?.code ?? e.name}`;
}

out.dns_poisoned_by_local_proxy =
  out.fake_ip === true &&
  typeof out.doh_example === "string" &&
  !out.doh_example.startsWith("ERR");

async function tcp(host, port) {
  return new Promise((res) => {
    const s = net.connect({ host, port, timeout: 4000 });
    s.on("connect", () => { s.destroy(); res("ok"); });
    s.on("timeout", () => { s.destroy(); res("timeout"); });
    s.on("error", (e) => res(`ERR ${e.code ?? e.message}`));
  });
}
out.tcp_10_0_2_2_53 = await tcp("10.0.2.2", 53);
out.tcp_1_1_1_1_443 = await tcp("1.1.1.1", 443);
out.tcp_example_443 = await tcp("example.com", 443);

try {
  const r = await fetch("https://example.com", { signal: AbortSignal.timeout(8000) });
  out.http_example = r.status;
} catch (e) { out.http_example = `ERR ${e.cause?.code ?? e.name}`; }

// egress_ok：域名直连成功；DNS 被污染但 DoH 可用时，记为"需 DoH 兜底"
out.egress_ok =
  typeof out.http_example === "number" && out.http_example >= 200 && out.http_example < 400;
out.egress_via_doh_possible = out.dns_poisoned_by_local_proxy === true && out.tcp_1_1_1_1_443 === "ok";
if (out.dns_poisoned_by_local_proxy && !out.egress_ok) {
  out.hint = "guest DNS 被宿主本地代理污染（fake-ip 198.18.x）；已在 ai-browserd 用 DoH+--host-resolver-rules 兜底";
}

console.log(JSON.stringify(out));
