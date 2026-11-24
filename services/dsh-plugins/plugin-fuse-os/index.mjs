// @ai-host-os/dsh-plugin-fuse-os
//
// 把 /ai/* 文件契约封成 dsh 的原子工具（RFC §6.1）。极薄胶水：
//   - 只做「读文件 → JSON.parse → 结构化返回」，不实现任何系统能力
//   - 不 import 任何 L2 内部模块，只认路径与 schema
//   - 写入面（tasks/new、action、ctl）在 Phase 1 未开放，调用会得到 EROFS 说明
//
// 契约来源：schemas/contracts.json

import { readFile } from "node:fs/promises";

export const AI_ROOT = process.env.AI_ROOT ?? "/ai";

/** 契约里允许读的路径（只读面） */
export const READABLE = Object.freeze({
  systemInfo: "system/info",
  systemPower: "system/power",
  systemNetwork: "system/network",
  tasksSummary: "tasks/summary",
  browserPool: "browser/pool",
});

export class AiFuseError extends Error {
  constructor(message, code) {
    super(message);
    this.name = "AiFuseError";
    this.code = code;
  }
}

/** 读一个 /ai 文件；JSON 文件返回解析后的对象，文本文件返回 string。 */
export async function readAi(relPath, { json = true } = {}) {
  const full = `${AI_ROOT}/${relPath}`;
  let raw;
  try {
    raw = await readFile(full, "utf8");
  } catch (err) {
    throw new AiFuseError(`读取 ${full} 失败: ${err.code ?? err.message}`, err.code ?? "EIO");
  }
  if (!json) return raw;
  try {
    return JSON.parse(raw);
  } catch (err) {
    throw new AiFuseError(`${full} 不是合法 JSON: ${err.message}`, "EPARSE");
  }
}

/** 写入面：Phase 1 的 /ai 是只读挂载，直接给出明确错误而不是静默失败。 */
export async function writeAi(relPath) {
  throw new AiFuseError(
    `/ai/${relPath} 在 Phase 1 是只读挂载（EROFS）；写入面会随 ai-fused 的 L1/L2 闸门一起开放`,
    "EROFS",
  );
}

/** 给 dsh 注入的系统状态上下文：控制台里一眼能看到机器在干什么。 */
export async function systemContext() {
  const [info, summary] = await Promise.all([
    readAi(READABLE.systemInfo),
    readAi(READABLE.tasksSummary),
  ]);
  const mem = info.memory ?? {};
  const spaces = summary.browser_spaces ?? {};
  return {
    hostname: info.host?.hostname,
    kernel: info.kernel,
    power_mode: summary.power_mode,
    ram: `${mem.used_mb ?? "?"}/${mem.total_mb ?? "?"} MB`,
    active_tasks: summary.active_tasks ?? 0,
    waiting_approval: summary.waiting_approval ?? 0,
    browser_spaces: `${spaces.active ?? 0} active / ${spaces.frozen ?? 0} frozen`,
    updated_at: summary.updated_at,
  };
}

/**
 * dsh 工具描述（给 Cordis 插件注册用）。
 * 每个工具只对应一个契约文件，参数与返回值都能在 schemas/ 里找到出处。
 */
export const tools = [
  {
    name: "ai_system_info",
    description: "读取主机硬件与资源状态（CPU/内存/zram/温度/电池）。对应 /ai/system/info",
    parameters: { type: "object", properties: {}, additionalProperties: false },
    run: () => readAi(READABLE.systemInfo),
  },
  {
    name: "ai_power_state",
    description: "读取当前电源态（active/ambient/deep_idle）与合盖策略。对应 /ai/system/power",
    parameters: { type: "object", properties: {}, additionalProperties: false },
    run: () => readAi(READABLE.systemPower),
  },
  {
    name: "ai_network_state",
    description: "读取网卡 / IPv6 / Tailscale / IM 网关在线状态。对应 /ai/system/network",
    parameters: { type: "object", properties: {}, additionalProperties: false },
    run: () => readAi(READABLE.systemNetwork),
  },
  {
    name: "ai_tasks_summary",
    description: "读取任务聚合摘要（活跃数、待审批数、看板 headline）。对应 /ai/tasks/summary",
    parameters: { type: "object", properties: {}, additionalProperties: false },
    run: () => readAi(READABLE.tasksSummary),
  },
  {
    name: "ai_browser_pool",
    description: "读取浏览器池容量与内存占用。对应 /ai/browser/pool",
    parameters: { type: "object", properties: {}, additionalProperties: false },
    run: () => readAi(READABLE.browserPool),
  },
];

export default { readAi, writeAi, systemContext, tools, READABLE, AI_ROOT };
