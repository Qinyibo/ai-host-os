#!/usr/bin/env node
// Phase 2 里程碑验收（跑在 guest 内，由 hot.sh 触发）：
//   pool → new_space(真实站点) → snapshot → evict → 重开确认 + Cookie 域名隔离零泄漏
// 输出一行 JSON（步骤耗时 / tokens / 零泄漏结果）。
import fs from "node:fs";
import { setTimeout as sleep } from "node:timers/promises";

const AI = "/ai/browser";
const REAL_URL = process.env.REAL_URL ?? "https://excalidraw.com";
const out = { ok: false, steps: {} };

const read = (p) => { try { return fs.readFileSync(p, "utf8"); } catch { return ""; } };
const j = (s) => { try { return JSON.parse(s); } catch { return null; } };
const w = (p, o) => fs.writeFileSync(p, JSON.stringify(o));

async function timed(name, fn) {
  const t0 = Date.now();
  const v = await fn();
  out.steps[name] = Date.now() - t0;
  return v;
}
async function waitFor(fn, ms = 60000, step = 300) {
  const end = Date.now() + ms;
  while (Date.now() < end) { const v = await fn(); if (v) return v; await sleep(step); }
  return null;
}
async function newSpace(obj) {
  w(`${AI}/new_space`, obj);
  return j(read(`${AI}/new_space`));
}
async function ctl(sid, obj) {
  w(`${AI}/spaces/${sid}/ctl`, obj);
  return j(read(`${AI}/last_reply`));
}

async function main() {
  out.pool = await timed("pool_read_ms", async () =>
    waitFor(() => j(read(`${AI}/pool`)), 30000));

  // 1) 真实站点 → snapshot
  const sp = await timed("new_space_ms", () => newSpace({ mode: "headless", url: REAL_URL, owner_task_id: "t01" }));
  out.space_id = sp?.space_id;
  if (!sp?.space_id) { out.error = "new_space failed"; console.log(JSON.stringify(out)); process.exit(1); }

  const snap = await timed("snapshot_ms", async () =>
    waitFor(async () => {
      const r = await ctl(out.space_id, { op: "snapshot" });
      return r?.ok && r.nodes > 0 ? r : null;
    }, 45000, 1000));
  out.snapshot = snap ? { nodes: snap.nodes, tokens: snap.tokens, url: snap.url } : null;
  out.snapshot_file_readable = read(`${AI}/spaces/${out.space_id}/snapshot`).startsWith("# snapshot");

  // 2) evict → 重开确认
  out.evict = await timed("evict_ms", () => ctl(out.space_id, { op: "evict" }));
  out.meta_after_evict = j(read(`${AI}/spaces/${out.space_id}/meta`));
  out.restore = await timed("restore_ms", () => ctl(out.space_id, { op: "restore" }));
  out.meta_after_restore = j(read(`${AI}/spaces/${out.space_id}/meta`));
  const stateOk = out.meta_after_evict?.state === "evicted" &&
                  out.meta_after_restore?.state === "warm-headless" &&
                  out.meta_after_restore?.url === REAL_URL;

  // 3) Cookie 域名隔离：先写主 Profile cookie（全局，不依赖空间），再开 main-clone 空间
  const seedA = await ctl(out.space_id, { op: "seed_main_cookie", domain: "example.com", name: "main_ok", value: "yes" });
  const seedB = await ctl(out.space_id, { op: "seed_main_cookie", domain: "evil.example.org", name: "leak_bad", value: "no" });
  w(`${AI}/spaces/${out.space_id}/ctl`, { op: "close" });
  out.seed = { allowed: seedA?.ok, disallowed: seedB?.ok };

  const clone = await newSpace({
    mode: "headless", url: "https://example.com", owner_task_id: "t01",
    profile: "main-clone", domain_allowlist: ["example.com"],
  });
  out.clone_space_id = clone?.space_id;
  out.clone_reply_cloned = clone?.cloned_cookies;
  const ck = await ctl(out.clone_space_id, { op: "cookies" });
  const names = (ck?.cookies ?? []).map((c) => c.name);
  out.cookies_in_clone = names;
  out.zero_leak = names.includes("main_ok") && !names.includes("leak_bad");
  if (out.clone_space_id) { w(`${AI}/spaces/${out.clone_space_id}/ctl`, { op: "close" }); await sleep(300); }

  out.ok = !!(out.space_id && snap && out.snapshot_file_readable && stateOk && out.zero_leak);
  console.log(JSON.stringify(out));
  process.exit(out.ok ? 0 : 1);
}

main().catch((e) => { out.error = e.message; console.log(JSON.stringify(out)); process.exit(1); });
