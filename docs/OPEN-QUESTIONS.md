# 待用户拍板的问题（AI 按默认方案继续推进）

## Q1. 合成器路线：先补 GL 还是先做软件合成器？

- **问题**：QEMU 当前构建没有 OpenGL，wlroots/Smithay 的 EGL 路径都跑不通；纯软件 dumb buffer 已验证可行。
- **我的默认**：先补宿主 QEMU 的 OpenGL/virgl（成本最低，能立刻验证「页面能上屏」），
  软件合成器作为 Plan B 同步准备接口。
- **影响**：决定 Phase 3 合成器的实现栈与时间；软件路线要多写 Web 内容的 SHM 合成。

## Q2. 桌面 shell 的内存成本：复用浏览器池同一个 Chromium

- **问题**：4GB 机 + 浏览器池常驻一个 Chromium，桌面 shell 如果另起一个 Chromium，
  预算会被吃掉一大块。是否复用池实例（同进程池里再开一个 page）？
- **实测**（display VM，真读 /ai/tasks 的 shell 页面）：
  - 池基线（0 空间）：**129MB PSS**
  - 只开 shell 页面：**156MB（+27MB）**
  - shell + 1 业务空间：**176MB（+20MB）**
  - shell + 5 业务空间：**233MB（总计 +104MB）**；每空间约 **14MB**
- **我的默认**：**复用池内同一个 Chromium**（不另起实例）。只有当出现「shell 与业务空间互相干扰」
  （cookie/存储/崩溃域）时才起独立实例；届时再评估 WebKitGTK 类轻量 webview。
- **影响**：决定 4GB 机型能并行几个空间；按当前数，shell + 5 空间 ≈ 233MB + 其他，
  4GB 预算内可接受，但**中文 IME 与 CJK 字体尚未计入**（镜像缺 CJK 字体，中文显示为方块）。
- **证据**：`docs/evidence/q2-shell-memory.json`
