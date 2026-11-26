// cdp-type.mjs —— 通过 DevTools 协议在页面里「真打字」：先聚焦目标元素，再逐字符派发键盘事件。
//
// 为什么不用 QMP 灌键：QMP 的按键要经过 sway 的键盘焦点链路，测 UI 时多一层不确定性
// （2026-11-26 实测出现过 window 有焦点但 activeElement 不是输入框的情况）。
// CDP 的 Input.dispatchKeyEvent 带 text 时，Chromium 会像真按键一样插入文本并触发 input 事件，
// 我们的页面内拼音兜底就是监听 input/keydown 的，所以这条路等价且确定。
//
// 用法: node cdp-type.mjs <port> <focus.js> <text>
//   text 里支持 \t 表示 Tab、\n 表示 Enter（方便测「空格/数字键选候选」以外的流程）
import { readFileSync } from "node:fs";

const [, , portArg, focusJs, textArg] = process.argv;
const port = Number(portArg || 9333);
if (!focusJs || textArg === undefined) {
  console.error("usage: node cdp-type.mjs <port> <focus.js> <text>");
  process.exit(2);
}
const focusExpr = readFileSync(focusJs, "utf8");
const targets = await (await fetch(`http://127.0.0.1:${port}/json/list`)).json();
const page = targets.find((t) => t.type === "page" && t.webSocketDebuggerUrl);
if (!page) { console.error("no page target on " + port); process.exit(3); }

const ws = new WebSocket(page.webSocketDebuggerUrl);
let id = 0;
const pending = new Map();
const send = (method, params) =>
  new Promise((resolve, reject) => {
    const myId = ++id;
    pending.set(myId, { resolve, reject });
    ws.send(JSON.stringify({ id: myId, method, params: params || {} }));
  });

const done = new Promise((resolve, reject) => {
  const timer = setTimeout(() => reject(new Error("cdp timeout")), 20000);
  ws.addEventListener("open", async () => {
    try {
      const focus = await send("Runtime.evaluate", { expression: focusExpr, returnByValue: true, awaitPromise: true });
      const text = textArg.replace(/\\t/g, "\t").replace(/\\n/g, "\n");
      for (const ch of text) {
        const special = ch === "\t" ? { key: "Tab", code: "Tab", windowsVirtualKeyCode: 9 } :
                        ch === "\n" ? { key: "Enter", code: "Enter", windowsVirtualKeyCode: 13, text: "\r" } :
                        { key: ch, text: ch };
        await send("Input.dispatchKeyEvent", Object.assign({ type: "keyDown" }, special));
        await send("Input.dispatchKeyEvent", { type: "keyUp", key: special.key });
        await new Promise((r) => setTimeout(r, 60));
      }
      clearTimeout(timer);
      resolve(JSON.stringify({ focus: focus.result && focus.result.result && focus.result.result.value }));
    } catch (e) { clearTimeout(timer); reject(e); }
  });
  ws.addEventListener("message", (ev) => {
    const msg = JSON.parse(ev.data);
    if (msg.id && pending.has(msg.id)) {
      const { resolve, reject } = pending.get(msg.id);
      pending.delete(msg.id);
      msg.error ? reject(new Error(JSON.stringify(msg.error))) : resolve(msg);
    }
  });
  ws.addEventListener("error", () => { clearTimeout(timer); reject(new Error("ws error")); });
});
try {
  console.log(await done);
  process.exit(0);
} catch (e) {
  console.error(String(e && e.message ? e.message : e));
  process.exit(1);
}
