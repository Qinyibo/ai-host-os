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

## Q3b. IME：profile 根因已修，卡点收敛到 Chromium 的 text-input-v3（**唯一未闭环项**）

### 已解决（2026-11-26 20:08，第三刀第一层）

**根因确认并修掉**：fcitx5 启动时读 `$HOME/.config/fcitx5/profile`，里面只有 `keyboard-us`，
于是只加载 keyboard addon，`pinyin` 是 `OnDemand` 永远不被请求，退出时再把这份列表写回去。
修法是**写死 profile**（不让它自己生成），路径必须是 fcitx5 真实 HOME —— 实测是 `/var/lib/ai-shell`
（之前写在 `/home/ai-shell` 的那份根本没被读）：

```ini
[Groups/0]
Name=Default
Default Layout=us
DefaultIM=pinyin
[Groups/0/Items/0]
Name=keyboard-us
[Groups/0/Items/1]
Name=pinyin
[GroupOrder]
0=Default
```

写完后 `fcitx5.log` 里出现 `Loaded addon pinyin`、`Loaded addon waylandim`、
`Created classicui for wayland display` —— **pinyin 真的加载了**（之前连这个都没有）。
可复现脚本：`tools/qemu-ci/ime-probe.sh`（+ `ime-setup.sh` / `ime-window.sh` / `ime-test.html`）。

### 仍然卡住（同一轮的实测）

- `fcitx5-remote -n` 返回**空**、`fcitx5-remote` 状态 `0`（= 没有输入上下文），说明没有客户端向 fcitx5 要输入。
- 两个测试窗口（普通 Wayland app / 带 `--enable-wayland-ime`）里用真按键打 `nihao`，
  输入框回读都是**原样英文** `nihao `——键盘事件直接进了页面，没经过输入法。
- **不是合成器的锅**（静态实证）：sway 1.9 的二进制里引用了 `wlr_input_method_manager_v2_create`
  与 `wlr_text_input_manager_v3_create`，`libwlroots.so.12` 里 `zwp_input_method_manager_v2`、
  `zwp_text_input_manager_v3` 两个协议名都在 → sway 确实创建了这两个 global。

### 下一刀（已到时限，不再试 flag）

1. 先确认 Chromium 131（Playwright 构建）是否真的启用 text-input-v3：
   `chrome://version` 的 flags、`--enable-features=WaylandTextInputV3`（131 里开关名可能已变），
   或用 `WAYLAND_DEBUG=1` 抓 Chromium 是否创建 `zwp_text_input_v3` 对象（这是决定性证据）。
2. 若 Chromium 侧确实不支持：换承载方式做对照（Electron / WebKitGTK / 原生 Wayland 客户端如 foot 支持 IME），
   产品侧结论是「浏览器内输入中文」这条要么换 webview，要么走剪贴板桥。
3. 影响面：**终端（foot）里的中文输入不受这个卡点影响**（foot 是原生 Wayland 客户端，
   text-input-v3 走合成器），所以「轻度办公的中文输入」可以先落在终端/文档工具上。

### 历史（2026-11-26 上午，cage 阶段）

- cage 不暴露 `zwp_text_input_manager_v3` / `zwp_input_method_manager_v2`，X11 路线又因为
  `xwayland_shell_v1` 被 cage 独占而失败 → 当时结论「IME 推到自研合成器」。
- **换成 sway 后这两个协议都有了**，所以这条历史结论已作废，卡点上移到了 Chromium 侧。
