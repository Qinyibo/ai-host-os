#!/usr/bin/env node
// 插件自检：对着真实的 /ai FUSE 挂载跑一遍所有只读工具。
//
// 用法：
//   AI_ROOT=/srv/ai-host-os/build/ai-mnt node smoke.mjs     # 本地挂载
//   node smoke.mjs                                          # guest 内默认 /ai
//
// 退出码：0 全通；1 有失败。想给 CI 用就把它挂到 boot 后的一次性单元里。

import { readAi, systemContext, tools, writeAi, AI_ROOT } from "./index.mjs";

const REQUIRED = {
  "system/info": ["ts", "host", "cpu", "memory", "kernel"],
  "system/power": ["mode", "since", "lid_policy", "dpms"],
  "system/network": ["ts", "links", "im_gateway", "tailscale"],
  "tasks/summary": ["power_mode", "active_tasks", "waiting_approval", "browser_spaces", "headline", "updated_at"],
  "browser/pool": ["ts", "active_spaces", "evictable_spaces", "ram_mb", "quota"],
};

let failed = 0;

console.log(`AI_ROOT=${AI_ROOT}`);
console.log("== 工具逐个读 ==");
for (const t of tools) {
  try {
    const doc = await t.run();
    const rel = t.name === "ai_system_info" ? "system/info"
      : t.name === "ai_power_state" ? "system/power"
      : t.name === "ai_network_state" ? "system/network"
      : t.name === "ai_tasks_summary" ? "tasks/summary"
      : "browser/pool";
    const missing = REQUIRED[rel].filter((k) => !(k in doc));
    if (missing.length) {
      console.log(`FAIL  ${t.name}: 缺字段 ${missing.join(",")}`);
      failed += 1;
    } else {
      console.log(`PASS  ${t.name} → ${rel} (${Object.keys(doc).length} 个顶层字段)`);
    }
  } catch (err) {
    console.log(`FAIL  ${t.name}: ${err.code ?? ""} ${err.message}`);
    failed += 1;
  }
}

console.log("\n== 系统上下文（注入给 dsh 的那份）==");
try {
  console.log(JSON.stringify(await systemContext(), null, 2));
} catch (err) {
  console.log(`FAIL  systemContext: ${err.message}`);
  failed += 1;
}

console.log("\n== 写入面必须被拒绝 ==");
try {
  await writeAi("tasks/new");
  console.log("FAIL  写入竟然没报错");
  failed += 1;
} catch (err) {
  if (err.code === "EROFS") {
    console.log(`PASS  writeAi 被拒绝（${err.code}）`);
  } else {
    console.log(`FAIL  期望 EROFS，实际 ${err.code}: ${err.message}`);
    failed += 1;
  }
}

console.log(`\n结果: ${failed === 0 ? "全部通过" : `${failed} 项失败`}`);
process.exit(failed === 0 ? 0 : 1);
