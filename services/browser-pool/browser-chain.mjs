#!/usr/bin/env node
// Phase 2 里程碑验收（跑在 guest 内）：
//   pool → new_space(真实站点) → snapshot → seed_cookie → evict → 重复 evict(幂等)
//   → restore → 验 cookie 未丢 → pool → close → Cookie 域名隔离零泄漏
//   → kill -9 崩溃恢复 → 同 request_id 幂等 → 崩溃后再开空间
// 输出一行 JSON（步骤耗时 / tokens / 各项断言结果）。
import fs from "node:fs";
import { execSync } from "node:child_process";
import { setTimeout as sleep } from "node:timers/promises";

const AI = "/ai/browser";
const REAL_URL = process.env.REAL_URL ?? "https://excalidraw.com";
const CRASH_WAIT_MS = 60000;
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
  // 带 nonce 的 ctl：写完轮询 last_reply，直到拿到属于本次请求的回执（避免读到上一轮旧值）
  const nonce = `n_${Date.now()}_${Math.random().toString(36).slice(2, 8)}`;
  w(`${AI}/spaces/${sid}/ctl`, { ...obj, _nonce: nonce });
  const end = Date.now() + 15000;
  while (Date.now() < end) {
    const r = j(read(`${AI}/last_reply`));
    if (r && r._nonce === nonce) return r;
    await sleep(100);
  }
  return j(read(`${AI}/last_reply`));
}
async function pool() {
  return j(read(`${AI}/pool`));
}

async function main() {
  out.pool = await timed("pool_read_ms", async () => waitFor(() => pool(), 30000));

  // 1) 真实站点 + snapshot
  const sp = await timed("new_space_ms", () => newSpace({ mode: "headless", url: REAL_URL, owner_task_id: "t01" }));
  out.space_id = sp?.space_id;
  if (!out.space_id) { out.error = "new_space failed"; console.log(JSON.stringify(out)); process.exit(1); }

  const snap = await timed("snapshot_ms", async () =>
    waitFor(async () => {
      const r = await ctl(out.space_id, { op: "snapshot" });
      return r?.ok && r.nodes > 0 ? r : null;
    }, 45000, 1000));
  out.snapshot = snap ? { nodes: snap.nodes, tokens: snap.tokens, url: snap.url } : null;
  out.snapshot_file_readable = read(`${AI}/spaces/${out.space_id}/snapshot`).startsWith("# snapshot");

  // 2) 种一个本空间 cookie（驱逐后必须还能回来）
  out.seed_cookie = await ctl(out.space_id, { op: "seed_cookie", name: "persist_ok", value: "1" });

  // 3) evict → 重复 evict（幂等）→ restore
  out.evict = await timed("evict_ms", () => ctl(out.space_id, { op: "evict" }));
  out.meta_after_evict = j(read(`${AI}/spaces/${out.space_id}/meta`));
  out.evict_2 = await ctl(out.space_id, { op: "evict" });
  out.restore = await timed("restore_ms", () => ctl(out.space_id, { op: "restore" }));
  out.meta_after_restore = j(read(`${AI}/spaces/${out.space_id}/meta`));
  const stateOk = out.meta_after_evict?.state === "evicted" &&
                  out.meta_after_restore?.state === "warm-headless" &&
                  out.meta_after_restore?.url === REAL_URL;

  // 4) 驱逐→恢复后 cookie 仍在
  const ck = await ctl(out.space_id, { op: "cookies" });
  const names = (ck?.cookies ?? []).map((c) => c.name);
  out.cookies_after_restore = names;
  out.cookie_persisted = names.includes("persist_ok");

  // 5) 恢复后池里仍有活跃空间
  out.pool_after_reopen = await pool();

  // 6) 关闭本空间
  out.close = await ctl(out.space_id, { op: "close" });

  // 7) Cookie 域名隔离零泄漏
  const seedA = await ctl(out.space_id, { op: "seed_main_cookie", domain: "example.com", name: "main_ok", value: "yes" });
  const seedB = await ctl(out.space_id, { op: "seed_main_cookie", domain: "evil.example.org", name: "leak_bad", value: "no" });
  out.seed = { allowed: seedA?.ok, disallowed: seedB?.ok };
  const clone = await newSpace({
    mode: "headless", url: "https://example.com", owner_task_id: "t01",
    profile: "main-clone", domain_allowlist: ["example.com"],
  });
  out.clone_space_id = clone?.space_id;
  out.clone_reply_cloned = clone?.cloned_cookies;
  const ck2 = await ctl(out.clone_space_id, { op: "cookies" });
  const cloneNames = (ck2?.cookies ?? []).map((c) => c.name);
  out.cookies_in_clone = cloneNames;
  out.zero_leak = cloneNames.includes("main_ok") && !cloneNames.includes("leak_bad");
  if (out.clone_space_id) { w(`${AI}/spaces/${out.clone_space_id}/ctl`, { op: "close" }); await sleep(300); }

  // 8) 崩溃恢复：kill -9 ai-browserd，等 systemd 拉起
  try {
    execSync("systemctl kill -s KILL ai-browserd 2>/dev/null || pkill -9 -f ai-browserd", { stdio: "ignore" });
  } catch { /* ignore */ }
  const recovered = await waitFor(async () => {
    try {
      const st = execSync("systemctl is-active ai-browserd", { encoding: "utf8" }).trim();
      if (st !== "active") return null;
      return (await pool()) ? true : null;
    } catch { return null; }
  }, CRASH_WAIT_MS, 1000);
  out.crash_recovered = recovered === true;

  // 9) 同 request_id 重复投递不重复建空间
  const rid = `idem_${Date.now()}`;
  const a = await newSpace({ mode: "headless", url: "about:blank", owner_task_id: "t02", request_id: rid });
  const b = await newSpace({ mode: "headless", url: "about:blank", owner_task_id: "t02", request_id: rid });
  out.idempotent_same_id = !!(a?.space_id && b?.space_id && a.space_id === b.space_id && b.idempotent === true);
  if (a?.space_id) { w(`${AI}/spaces/${a.space_id}/ctl`, { op: "close" }); await sleep(300); }

  // 10) 崩溃恢复后仍能开空间
  const after = await newSpace({ mode: "headless", url: "about:blank", owner_task_id: "t03" });
  out.new_space_after_crash = { space_id: after?.space_id ?? null };
  if (after?.space_id) { w(`${AI}/spaces/${after.space_id}/ctl`, { op: "close" }); await sleep(300); }

  out.ok = !!(out.space_id && snap && out.snapshot_file_readable && stateOk &&
              out.cookie_persisted && out.crash_recovered && out.idempotent_same_id &&
              out.zero_leak && out.new_space_after_crash.space_id);
  console.log(JSON.stringify(out));
  process.exit(out.ok ? 0 : 1);
}

main().catch((e) => { out.error = e.message; console.log(JSON.stringify(out)); process.exit(1); });
