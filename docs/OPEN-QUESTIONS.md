# 待用户拍板的问题（AI 按默认方案继续推进）

> 2026-11-26 晚与现状对齐：Q1/Q2 已经有结论（保留原始问题与当年实测，方便回看依据），
> Q3 → Q3b 是同一件事的延续，**仍是唯一未闭环的技术问题**。

## Q1. 合成器路线：先补 GL 还是先做软件合成器？——已决：都不用，用 sway + 自研背景层

- **当初的问题**：QEMU 当前构建没有 OpenGL，wlroots/Smithay 的 EGL 路径都跑不通；纯软件 dumb buffer 已验证可行。
- **最终结论（2026-11-26）**：不补 GL、也不自研合成器。桌面 = sway 1.9（`WLR_RENDERER=pixman` + seatd）+
  自研 `ai-desktop`（wlr-layer-shell `background` 层画壁纸和图标）+ 自研 `ai-compositor`（液态鼠标/看板，独立进程）。
- **依据**：`docs/evidence/sway-01-shell.png`（上屏）、`docs/evidence/desktop/`（真桌面四图）、
  `ai-desktop` 停掉整屏差 1,023,999px。
- **代价**：没有 GL 就没有动画合成；看板/液态鼠标走 SHM 软件渲染，够用。
- **影响**：Phase 3 的合成器工作从「自研合成器」缩为「补协议能力」（见 Q3b）。

## Q2. 桌面 shell 的内存成本：复用浏览器池同一个 Chromium——已决：不复用，独立 app 窗口

- **当初的问题**：4GB 机 + 浏览器池常驻一个 Chromium，桌面 shell 如果另起一个 Chromium，预算会被吃掉一大块。
- **当年实测**（display VM，旧形态「整屏 shell 页面」）：池基线 129MB PSS；只开 shell 156MB（+27MB）；
  shell + 5 空间 233MB。证据：`docs/evidence/q2-shell-memory.json`。
- **最终结论（2026-11-26）**：新形态下 shell 不再是整屏页面，而是**一个独立的 Chromium app 浮动窗口**（420×64 胶囊 / 900×620 面板）。
  独立进程换来的是「面板崩溃不影响业务空间、cookie 域隔离」，代价是常驻一个 Chromium 渲染进程。
- **当前实测**：整机空闲 `used 592MB`（3910MB 总），四应用同开峰值 `used 693MB`；`ai-desktop` RSS 17.9MB。
  仍在 4GB 预算内，但注意**这是空闲+四应用**，未含大量业务空间。

## Q3. 中文 IME：cage（wlroots 0.17）不暴露 IME 协议——历史结论（已被 Q3b 覆盖）

- **实测**（display VM，cage + Chromium）：cage 的 globals 里只有 `zwp_virtual_keyboard_manager_v1`、
  `zwlr_virtual_pointer_manager_v1`，**没有 `zwp_text_input_manager_v3`，也没有 `zwp_input_method_manager_v2`**；
  X11 路线手动起 `Xwayland :1 -rootless` 失败（`Permission denied to bind to xwayland_shell_v1`）。
- 结论：cage 阶段 IME 无法接入；fcitx5 作为独立包随附（LGPL-2.1，不静态链接、不改），不塞进默认镜像的依赖链。
- **这条已被 Q3b 取代：换成 sway 之后协议齐全了，卡点从「没有协议」变成「激活不生效」。**

## Q3b. IME：sway 下协议齐全，但 Chromium 的 text-input-v3 没激活（**唯一未闭环项**）

- **上屏 ✅**：`WLR_RENDERER=pixman` + seatd + sway 1.9 在 QEMU 里能拿 DRM master，1280×800 正常显示。
- **多窗口 ✅**：两个 Chromium 窗口被 sway 平铺/浮动（真窗口）。
- **中文输入 ❌（仍卡激活）**：fcitx5 + fcitx5-chinese-addons 装好、waylandim/classicui 都加载、候选面板出现，
  但按键直接进页面（"nihao" 原文上屏），说明 Chromium 的 `text-input-v3` 没有向合成器激活
  （`--enable-wayland-ime` 已给）。
- **下一步（按可能性排序）**：
  1. 查 Chromium 131 在 sway 下是否需要 `--enable-features=WaylandTextInputV3`（或该开关已被移除）；
  2. 用 `wev`/`weston-terminal` 对照，区分「Chromium 侧不激活」还是「fcitx5 侧不认领」；
  3. 若 Chromium 侧无解，用 Electron/WebKitGTK 承载中文输入场景做对照实验。
- **影响**：Phase 3 之前中文只能显示、不能输入；`DESKTOP-UI.md` 的中文输入验收项依赖它。
- **证据**：`docs/spikes/display.md`（C 段）、`docs/spikes/IME-Q3b.md`、`docs/evidence/disp-C-oppo-sans.png`。
