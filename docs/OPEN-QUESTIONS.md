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

## Q3. 中文 IME：cage（wlroots 0.17）不暴露 IME 协议，暂缓到自研合成器阶段

- **实测**（display VM，cage + Chromium）：
  - `wayland-info` 列出 cage 的 globals：只有 `zwp_virtual_keyboard_manager_v1`、
    `zwlr_virtual_pointer_manager_v1`，**没有 `zwp_text_input_manager_v3`，也没有
    `zwp_input_method_manager_v2`** → Chromium 的 Wayland IME 路径（text-input-v3）无协议可用；
  - 试走 X11 路线：手动起 `Xwayland :1 -rootless` 失败，
    `XWAYLAND: wl_display@1: error 3: Permission denied to bind to xwayland_shell_v1`
    （cage 自己持有 xwayland_shell，不允许外部再起 X server）；
  - fcitx5 本体可安装运行（X11 模式下进程正常），但没有可承载的协议/前端。
- **我的默认**：IME 推迟到自研合成器阶段；届时合成器实现 `zwp_text_input_v3`（客户端侧）
  与 `zwp_input_method_v2`（fcitx5 侧），fcitx5 作为**独立包**随附（LGPL-2.1，不静态链接、不改）。
  现在把 fcitx5 留在「可选安装」清单，不塞进默认镜像（省体积）。
- **影响**：Phase 3 之前中文只能显示、不能输入；DESKTOP-UI 的中文输入验收项依赖合成器。
- **证据**：`docs/spikes/display.md`（C 段）、本文件、`docs/evidence/disp-C-oppo-sans.png`

## Q3b. IME：sway spike（2026-11-26 10:10）

- **上屏 ✅**：`WLR_RENDERER=pixman` + seatd（`LIBSEAT_BACKEND=seatd`）+ sway 1.9 在
  QEMU 里能拿 DRM master，1280×800 正常显示（截图 `docs/evidence/sway-01-shell.png`）。
  **cage 换成 sway 不需要合成器自研**。
- **多窗口 ✅**：两个 Chromium 窗口被 sway 平铺（`sway-02-two-windows.png`），是真窗口。
- **中文输入 ❌（仍卡协议激活）**：fcitx5 + fcitx5-chinese-addons 装好、waylandim/classicui
  都加载、候选面板出现，但按键直接进页面（"nihao" 原文上屏），说明
  Chromium 的 `text-input-v3` 没有向合成器激活（`--enable-wayland-ime` 已给）。
  下一步：查 Chromium 131 在 sway 下的 text-input-v3 支持（可能需要
  `--enable-features=WaylandTextInputV3` 或更新版本），或换 Electron/WebKitGTK 对照。
- 结论：**IME 不再依赖自研合成器**，但还差最后一层激活；spike 记 1.5 小时，未硬啃。
