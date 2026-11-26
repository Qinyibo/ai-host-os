// cdp-key.mjs —— 往 kiosk 页面里发一次真实键盘事件（比 QMP 灌键可靠：QMP 要焦点在窗口上）
// 用法: node cdp-key.mjs <cdp_port> <key>
//   例: node cdp-key.mjs 9333 b
const [, , portArg, key] = process.argv;
const port = Number(portArg || 9333);
if (!key) {
  console.error("usage: node cdp-key.mjs <cdp_port> <key>");
  process.exit(2);
}
const code = key.length === 1 ? "Key" + key.toUpperCase() : key;
const vk = key.length === 1 ? key.toUpperCase().charCodeAt(0) : 0;
const targets = await (await fetch(`http://127.0.0.1:${port}/json/list`)).json();
const page = targets.find((t) => t.type === "page" && t.webSocketDebuggerUrl);
if (!page) {
  console.error("no page target");
  process.exit(3);
}
const ws = new WebSocket(page.webSocketDebuggerUrl);
let id = 0;
const send = (method, params) =>
  new Promise((resolve, reject) => {
    const myId = ++id;
    const t = setTimeout(() => reject(new Error("timeout " + method)), 8000);
    const onMsg = (ev) => {
      const m = JSON.parse(ev.data);
      if (m.id !== myId) return;
      clearTimeout(t);
      ws.removeEventListener("message", onMsg);
      resolve(m);
    };
    ws.addEventListener("message", onMsg);
    ws.send(JSON.stringify({ id: myId, method, params }));
  });
await new Promise((res, rej) => {
  ws.addEventListener("open", res);
  ws.addEventListener("error", () => rej(new Error("ws error")));
});
const base = { key, code, windowsVirtualKeyCode: vk, nativeVirtualKeyCode: vk };
await send("Input.dispatchKeyEvent", { type: "rawKeyDown", ...base, text: key });
await send("Input.dispatchKeyEvent", { type: "keyUp", ...base });
const r = await send("Runtime.evaluate", {
  expression: "document.body.className + '|' + (document.getElementById('ambient')||{}).hidden",
  returnByValue: true,
});
console.log("after key:", r.result?.result?.value);
ws.close();
