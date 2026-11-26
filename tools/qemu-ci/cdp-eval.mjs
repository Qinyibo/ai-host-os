// cdp-eval.mjs —— 在 guest 里对 kiosk 页面做一次 Runtime.evaluate（DOM 语义断言用）
//
// 为什么不用 playwright：guest 里只有 kiosk Chromium 一处页面，Node 24 自带 fetch + WebSocket，
// 直接走 DevTools 协议最省事，也不需要往镜像里塞额外的 node_modules。
//
// 用法: node cdp-eval.mjs <cdp_port> <js_file>
//   输出: Runtime.evaluate 的 result.value（JSON 字符串），失败时非 0 退出并打印原因
import { readFileSync } from "node:fs";

const [, , portArg, jsFile] = process.argv;
const port = Number(portArg || 9333);
if (!jsFile) {
  console.error("usage: node cdp-eval.mjs <cdp_port> <js_file>");
  process.exit(2);
}
const expression = readFileSync(jsFile, "utf8");

const targets = await (await fetch(`http://127.0.0.1:${port}/json/list`)).json();
const page = targets.find((t) => t.type === "page" && t.webSocketDebuggerUrl);
if (!page) {
  console.error("no page target on cdp port " + port);
  process.exit(3);
}

const ws = new WebSocket(page.webSocketDebuggerUrl);
const done = new Promise((resolve, reject) => {
  const timer = setTimeout(() => reject(new Error("cdp timeout")), 15000);
  ws.addEventListener("open", () => {
    ws.send(
      JSON.stringify({
        id: 1,
        method: "Runtime.evaluate",
        params: { expression, returnByValue: true, awaitPromise: true },
      })
    );
  });
  ws.addEventListener("message", (ev) => {
    const msg = JSON.parse(ev.data);
    if (msg.id !== 1) return;
    clearTimeout(timer);
    ws.close();
    if (msg.error) return reject(new Error(JSON.stringify(msg.error)));
    if (msg.result?.exceptionDetails) {
      return reject(new Error(JSON.stringify(msg.result.exceptionDetails).slice(0, 400)));
    }
    resolve(msg.result?.result?.value);
  });
  ws.addEventListener("error", (e) => reject(new Error("ws error: " + (e.message || e.type))));
});

try {
  const value = await done;
  console.log(typeof value === "string" ? value : JSON.stringify(value));
} catch (e) {
  console.error(String(e.message || e));
  process.exit(4);
}
