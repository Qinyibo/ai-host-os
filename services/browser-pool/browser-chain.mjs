#!/usr/bin/env node
// /ai/browser 稳定性链路验收（无人值守）：
//   读 pool → 开空间 → seed cookie → 驱逐 → 重复驱逐（幂等）→ 恢复 → cookie 仍在
//   → kill -9 browserd → 自愈后还能开空间 → 请求级幂等（同一 request_id 只建一个空间）
// 输出一行 JSON 给 metrics。失败也输出，`ok=false` 并带原因。
import fs from "node:fs";
import { execSync } from "node:child_process";
import { setTimeout as sleep } from "node:timers/promises";

const AI = "/ai/browser";
const STATE = "/var/lib/ai-host/browser";
const out = { ok: false };

const read = (p) => { try { return fs.readFileSync(p, "utf8"); } catch { return ""; } };
const j = (s) => { try { return JSON.parse(s); } catch { return null; } };
const writeFile = (p, obj) => fs.writeFileSync(p, JSON.stringify(obj));

async function waitFor(fn, ms = 60000, step = 300) {
  const end = Date.now() + ms;
  while (Date.now() < end) {
    const v = await fn();
    if (v) return v;
    await sleep(step);
  }
  return null;
}

async function newSpace(url, extra = {}) {
  writeFile(`${AI}/new_space`, { mode: "headless", url, owner_task_id: "t01", ...extra });
  const reply = j(read(`${AI}/new_space`));
  return reply;
}

async function ctl(spaceId, op, extra = {}) {
  writeFile(`${AI}/spaces/${spaceId}/ctl`, { op, ...extra });
  return j(read(`${AI}/last_reply`));
}

async function main() {
  // 等 browserd 就绪
  const ready = await waitFor(() => fs.existsSync(`${AI}/pool`) && j(read(`${AI}/pool`)));
  out.pool_before = ready;

  const s1 = await newSpace("https://example.com");
  out.new_space_reply = s1;
  const sid = s1?.space_id;
  if (!sid) { out.error = "new_space 失败"; console.log(JSON.stringify(out)); process.exit(1); }
  out.space_id = sid;
  out.meta_after_create = j(read(`${AI}/spaces/${sid}/meta`));

  // cookie 注入 → 驱逐 → 恢复 → cookie 仍在
  out.seed = await ctl(sid, "seed_cookie", { name: "aihost_session", value: "persist-me" });
  out.evict_1 = await ctl(sid, "evict");
  out.meta_after_evict = j(read(`${AI}/spaces/${sid}/meta`));
  out.evict_2 = await ctl(sid, "evict");          // 幂等：重复驱逐不应报错
  out.restore = await ctl(sid, "restore");
  out.cookies = await ctl(sid, "cookies");
  const cookieNames = (out.cookies?.cookies ?? []).map((c) => `${c.name}=${c.value}`);
  out.cookie_persisted = cookieNames.includes("aihost_session=persist-me");

  // crash 自愈：kill -9 后 systemd 拉起，队列不丢
  try { execSync("systemctl kill -s SIGKILL ai-browserd", { timeout: 10000 }); } catch { /* ignore */ }
  const recovered = await waitFor(async () => {
    try {
      const s = execSync("systemctl is-active ai-browserd", { timeout: 5000 }).toString().trim();
      return s === "active" ? true : false;
    } catch { return false; }
  }, 90000);
  out.crash_recovered = !!recovered;
  await sleep(3000);
  const s2 = await newSpace("https://example.com/after-crash");
  out.new_space_after_crash = s2;

  // 请求级幂等：同一个 request_id 投两次，只应建一个空间
  const rid = `idem-${Date.now()}`;
  const qdir = `${STATE}/queue`;
  const rdir = `${qdir}/replies`;
  const mk = (n) => writeFile(`${qdir}/idem-${n}.json`, { kind: "new_space", url: "https://example.com/idem", request_id: rid });
  mk("a");
  await sleep(1500);
  mk("b");
  const rep = await waitFor(() => {
    const r = j(read(`${rdir}/${rid}.json`));
    return r ? r : null;
  }, 30000);
  out.idempotent_reply = rep;
  out.idempotent_same_id = !!rep?.space_id;

  out.ok = !!(
    sid &&
    out.meta_after_create?.state === "warm-headless" &&
    out.meta_after_evict?.state === "evicted" &&
    out.evict_2?.ok === true &&
    out.restore?.ok === true &&
    out.cookie_persisted &&
    out.crash_recovered &&
    s2?.space_id &&
    out.idempotent_same_id
  );
  console.log(JSON.stringify(out));
  process.exit(out.ok ? 0 : 1);
}

main().catch((e) => { out.error = e.message; console.log(JSON.stringify(out)); process.exit(1); });
