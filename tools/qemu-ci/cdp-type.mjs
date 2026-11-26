// cdp-type.mjs —— 通过 DevTools 协议在页面里「真打字」：先锁定带目标元素的页面，再逐字符派发键盘事件。
//
// 为什么不用 QMP 灌键：QMP 要经过 sway 的键盘焦点链路，测 UI 时多一层不确定性
// （2026-11-26 实测：window 有焦点、但 activeElement 不是输入框）。
// CDP 的 Input.dispatchKeyEvent 带 text 时，Chromium 会像真按键一样插入文本并触发 input 事件，
// 我们的页面内拼音兜底就是监听 input/keydown 的，所以这条路等价且确定。
//
// 用法: node cdp-type.mjs <port> <focus.js> <text> [needElementId]
//   needElementId（可选）：只在这个 id 元素存在的页面里打字。多窗口/旧页面残留时靠它选对 target，
//   选不到就直接非 0 退出——绝不"随便点一个页面"然后误判。
import { readFileSync } from "node:fs";

const [, , portArg, focusJs, textArg, needId] = process.argv;
const port = Number(portArg || 9333);
if (!focusJs || textArg === undefined) {
  console.error("usage: node cdp-type.mjs <port> <focus.js> <text> [needElementId]");
  process.exit(2);
}
const focusExpr = readFileSync(focusJs, "utf8");

async function withWs(url, fn) {
  const ws = new WebSocket(url);
  let id = 0;
  const pending = new Map();
  const send = (method, params) =>
    new Promise((resolve, reject) => {
      const myId = ++id;
      pending.set(myId, { resolve, reject });
      ws.send(JSON.stringify({ id: myId, method, params: params || {} }));
    });
  await new Promise((resolve, reject) => {
    ws.addEventListener("open", resolve, { once: true });
    ws.addEventListener("error", () => reject(new Error("ws error")), { once: true });
  });
  const onMsg = (ev) => {
    const msg = JSON.parse(ev.data);
    if (msg.id && pending.has(msg.id)) {
      const { resolve, reject } = pending.get(msg.id);
      pending.delete(msg.id);
      msg.error ? reject(new Error(JSON.stringify(msg.error))) : resolve(msg);
    }
  };
  ws.addEventListener("message", onMsg);
  try { return await fn(send); } finally { ws.removeEventListener("message", onMsg); ws.close(); }
}

const targets = await (await fetch(`http://127.0.0.1:${port}/json/list`)).json();
const pages = targets.filter((t) => t.type === "page" && t.webSocketDebuggerUrl);
if (!pages.length) { console.error("no page target on " + port); process.exit(3); }

let chosen = null;
for (const t of pages) {
  if (!needId) { chosen = t; break; }
  try {
    const ok = await withWs(t.webSocketDebuggerUrl, (send) =>
      send("Runtime.evaluate", {
        expression: `!!document.getElementById(${JSON.stringify(needId)})`,
        returnByValue: true,
      }).then((r) => r.result && r.result.result && r.result.result.value));
    if (ok) { chosen = t; break; }
  } catch (e) { /* 这个 target 不通，换下一个 */ }
}
if (!chosen) {
  console.error(`no page target contains #${needId}（共 ${pages.length} 个 page target）`);
  process.exit(4);
}

const result = await withWs(chosen.webSocketDebuggerUrl, async (send) => {
  const focus = await send("Runtime.evaluate", { expression: focusExpr, returnByValue: true, awaitPromise: true });
  if (needId) {
    const ok = await send("Runtime.evaluate", {
      expression: `!!document.getElementById(${JSON.stringify(needId)})`, returnByValue: true,
    });
    if (!(ok.result && ok.result.result && ok.result.result.value)) throw new Error("失焦：目标元素消失");
  }
  const text = textArg.replace(/\\t/g, "\t").replace(/\\n/g, "\n");
  for (const ch of text) {
    const special = ch === "\t" ? { key: "Tab", code: "Tab", windowsVirtualKeyCode: 9 } :
                    ch === "\n" ? { key: "Enter", code: "Enter", windowsVirtualKeyCode: 13, text: "\r" } :
                    { key: ch, text: ch };
    await send("Input.dispatchKeyEvent", Object.assign({ type: "keyDown" }, special));
    await send("Input.dispatchKeyEvent", { type: "keyUp", key: special.key });
    await new Promise((r) => setTimeout(r, 60));
  }
  return focus.result && focus.result.result && focus.result.result.value;
});
console.log(JSON.stringify({ target: chosen.url, focus: result }));
process.exit(0);
