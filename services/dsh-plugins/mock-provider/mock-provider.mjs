#!/usr/bin/env node
// mock-provider — 本地假模型端点（Anthropic Messages 协议），只给 CI 用。
//
// 目的：不引入真 API key，也能把「dsh 任务 → 调用工具 → 读 /ai → 回结果」整条链跑通。
// 行为：
//   1. 收到 messages 里有 tool_result  → 回最终文本（把工具输出回显出来）
//   2. 否则                          → 回 tool_use，去调 bash 读 /ai/system/info
//   3. 支持 stream=true 的 SSE 响应
// 每个请求都落一行 JSON 到 /var/lib/ai-host/mock-provider/requests.jsonl 供断言。

import http from "node:http";
import fs from "node:fs";
import path from "node:path";

const PORT = Number(process.env.MOCK_PORT ?? 8788);
const STATE_DIR = process.env.MOCK_STATE ?? "/var/lib/ai-host/mock-provider";
const LOG = path.join(STATE_DIR, "requests.jsonl");
fs.mkdirSync(STATE_DIR, { recursive: true });

const TOOL_PREFERENCE = ["read", "bash", "fs_read", "read_file", "glob", "grep"];

function pickTool(tools = []) {
  const names = tools.map((t) => t?.name).filter(Boolean);
  // 优先用最"读文件"语义的工具
  for (const want of TOOL_PREFERENCE) {
    const hit = names.find((n) => n === want);
    if (hit) return { name: hit, schema: tools.find((t) => t.name === hit)?.input_schema };
  }
  for (const want of TOOL_PREFERENCE) {
    const hit = names.find((n) => n.toLowerCase().includes(want));
    if (hit) return { name: hit, schema: tools.find((t) => t.name === hit)?.input_schema };
  }
  return names.length ? { name: names[0], schema: tools[0].input_schema } : null;
}

/** 按工具 schema 的 required 列表构造参数：缺一个 required 就会被 dsh 拒绝。 */
function toolInput(tool, task) {
  const schema = tool?.schema ?? {};
  const props = schema.properties ?? {};
  const required = Array.isArray(schema.required) ? schema.required : [];
  const target = /\/ai\/[\w/.-]+/.exec(task ?? "")?.[0] ?? "/ai/system/info";
  const input = {};
  const keys = required.length ? required : Object.keys(props);

  for (const k of keys) {
    const type = props[k]?.type;
    if (/^(command|cmd|script)$/i.test(k)) input[k] = `cat ${target}`;
    else if (/^(description|desc|purpose|reason)$/i.test(k)) input[k] = `read ${target}`;
    else if (/^(path|file_path|filepath|filename|file|target|dir|directory)$/i.test(k)) input[k] = target;
    else if (/^(offset|limit|timeout|timeout_ms|max_bytes)$/i.test(k)) input[k] = undefined;
    else if (type === "string") input[k] = `read ${target}`;
    else if (type === "number" || type === "integer") input[k] = 1;
    else if (type === "boolean") input[k] = true;
    else if (type === "array") input[k] = [];
    else if (type === "object") input[k] = {};
    else input[k] = target;
  }
  // 去掉可选字段（我们只填 required）
  for (const k of Object.keys(input)) if (input[k] === undefined) delete input[k];
  return input;
}

function textOf(content) {
  if (typeof content === "string") return content;
  if (Array.isArray(content)) {
    return content.map((c) => (typeof c === "string" ? c : c?.text ?? c?.content ?? JSON.stringify(c))).join("\n");
  }
  return JSON.stringify(content ?? "");
}

function decide(body) {
  const messages = body.messages ?? [];
  const tools = body.tools ?? [];
  const task = textOf(messages.find((m) => m.role === "user")?.content ?? "");

  // 已经拿到工具结果 → 收尾
  const toolResult = messages.find((m) =>
    Array.isArray(m.content) && m.content.some((c) => c?.type === "tool_result"));
  if (toolResult) {
    const outputs = toolResult.content
      .filter((c) => c?.type === "tool_result")
      .map((c) => textOf(c.content))
      .join("\n");
    const mem = /"total_mb"\s*:\s*(\d+)/.exec(outputs)?.[1] ?? "unknown";
    return {
      kind: "final",
      text: `已读取 ${"/ai/system/info"}: total_mb=${mem}\n工具输出片段：${outputs.slice(0, 400)}`,
    };
  }

  const tool = pickTool(tools);
  if (!tool) return { kind: "final", text: "mock: 没有可用工具，直接返回。" };
  return { kind: "tool_use", tool, input: toolInput(tool, task) };
}

function anthropicMessage(decision, model) {
  const base = {
    id: `msg_mock_${Date.now()}`,
    type: "message",
    role: "assistant",
    model: model ?? "mock",
    usage: { input_tokens: 10, output_tokens: 10 },
  };
  if (decision.kind === "tool_use") {
    return {
      ...base,
      content: [{
        type: "tool_use",
        id: `toolu_mock_${Date.now()}`,
        name: decision.tool.name,
        input: decision.input,
      }],
      stop_reason: "tool_use",
      stop_sequence: null,
    };
  }
  return {
    ...base,
    content: [{ type: "text", text: decision.text }],
    stop_reason: "end_turn",
    stop_sequence: null,
  };
}

function sse(res, msg) {
  res.writeHead(200, {
    "content-type": "text/event-stream",
    "cache-control": "no-cache",
    connection: "keep-alive",
  });
  const send = (event, data) => {
    res.write(`event: ${event}\ndata: ${JSON.stringify(data)}\n\n`);
  };
  send("message_start", {
    type: "message_start",
    message: { id: msg.id, type: "message", role: "assistant", model: msg.model,
      content: [], stop_reason: null, usage: { input_tokens: 10, output_tokens: 0 } },
  });
  const block = msg.content[0];
  if (block.type === "tool_use") {
    send("content_block_start", { type: "content_block_start", index: 0,
      content_block: { type: "tool_use", id: block.id, name: block.name, input: {} } });
    send("content_block_delta", { type: "content_block_delta", index: 0,
      delta: { type: "input_json_delta", partial_json: JSON.stringify(block.input) } });
  } else {
    send("content_block_start", { type: "content_block_start", index: 0,
      content_block: { type: "text", text: "" } });
    send("content_block_delta", { type: "content_block_delta", index: 0,
      delta: { type: "text_delta", text: block.text } });
  }
  send("content_block_stop", { type: "content_block_stop", index: 0 });
  send("message_delta", { type: "message_delta",
    delta: { stop_reason: msg.stop_reason, stop_sequence: null },
    usage: { output_tokens: 10 } });
  send("message_stop", { type: "message_stop" });
  res.end();
}

const server = http.createServer((req, res) => {
  let raw = "";
  req.on("data", (c) => { raw += c; });
  req.on("end", () => {
    let body = {};
    try { body = JSON.parse(raw || "{}"); } catch { /* 忽略 */ }
    const decision = decide(body);
    const msg = anthropicMessage(decision, body.model);
    fs.appendFileSync(LOG, JSON.stringify({
      ts: new Date().toISOString(),
      url: req.url,
      model: body.model,
      stream: !!body.stream,
      tools: (body.tools ?? []).map((t) => t?.name),
      decision: decision.kind,
      tool: decision.kind === "tool_use" ? decision.tool.name : null,
      input: decision.kind === "tool_use" ? decision.input : null,
    }) + "\n");

    if (!/messages/.test(req.url ?? "")) {
      res.writeHead(404).end("not found");
      return;
    }
    if (body.stream) { sse(res, msg); return; }
    const payload = JSON.stringify(msg);
    res.writeHead(200, { "content-type": "application/json", "content-length": Buffer.byteLength(payload) });
    res.end(payload);
  });
});

server.listen(PORT, "127.0.0.1", () => {
  console.log(`mock-provider listening on 127.0.0.1:${PORT}, log=${LOG}`);
});
