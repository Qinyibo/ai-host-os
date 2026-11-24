#!/usr/bin/env node
// guest 出网诊断：分开测 DNS / TCP / TLS，避免把"DNS 挂了"误判成"没有网"。
import dns from "node:dns/promises";
import net from "node:net";

const out = {};
try { out.dns_example = (await dns.lookup("example.com")).address; }
catch (e) { out.dns_example = `ERR ${e.code ?? e.message}`; }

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

console.log(JSON.stringify(out));
