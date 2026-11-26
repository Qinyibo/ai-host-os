# 待用户拍板的问题（AI 按默认方案继续推进）

> 2026-11-26 22:15 与现状对齐：Q1/Q2 已决，Q3 被 Q3b 取代，**Q3b 本轮已闭环**
> （系统级中文输入实测打出「你好」）。剩下的只有 UI 收尾两小项，不再是技术卡点。

## Q1. 合成器路线：先补 GL 还是先做软件合成器？——已决：都不用，用 sway + 自研背景层

- **当初的问题**：QEMU 当前构建没有 OpenGL，wlroots/Smithay 的 EGL 路径都跑不通；纯软件 dumb buffer 已验证可行。
- **最终结论（2026-11-26）**：不补 GL、也不自研合成器。桌面 = sway 1.9（`WLR_RENDERER=pixman` + seatd）+
  自研 `ai-desktop`（wlr-layer-shell `background` 层画壁纸和图标）+ 自研 `ai-compositor`（液态鼠标/看板，独立进程）。
- **依据**：`docs/evidence/sway-01-shell.png`（上屏）、`docs/evidence/desktop/`（真桌面四图）、
  `ai-desktop` 停掉整屏差 1,023,999px。
- **代价**：没有 GL 就没有动画合成；看板/液态鼠标走 SHM 软件渲染，够用。
- **影响**：Phase 3 的合成器工作从「自研合成器」缩为「补协议能力」（见 Q3b，现已补齐）。

## Q2. 桌面 shell 的内存成本：复用浏览器池同一个 Chromium——已决：不复用，独立 app 窗口

- **当初的问题**：4GB 机 + 浏览器池常驻一个 Chromium，桌面 shell 如果另起一个 Chromium，预算会被吃掉一大块。
- **当年实测**（display VM，旧形态「整屏 shell 页面」）：池基线 129MB PSS；只开 shell 156MB（+27MB）；
  shell + 5 空间 233MB。证据：`docs/evidence/q2-shell-memory.json`。
- **最终结论（2026-11-26）**：新形态下 shell 不再是整屏页面，而是**一个独立的 Chromium app 浮动窗口**（420×64 胶囊 / 900×620 面板）。
  独立进程换来的是「面板崩溃不影响业务空间、cookie 域隔离」，代价是常驻一个 Chromium 渲染进程。
- **当前实测**：整机空闲 `used 592MB`（3910MB 总），四应用同开峰值 `used 693MB`；`ai-desktop` RSS 17.9MB。
  仍在 4GB 预算内，但注意**这是空闲+四应用**，未含大量业务空间。

## Q3. 中文 IME：cage（wlroots 0.17）不暴露 IME 协议——历史结论（已被 Q3b 取代）

- **实测**（display VM，cage + Chromium）：cage 的 globals 里只有 `zwp_virtual_keyboard_manager_v1`、
  `zwlr_virtual_pointer_manager_v1`，**没有 `zwp_text_input_manager_v3`，也没有 `zwp_input_method_manager_v2`**；
  X11 路线手动起 `Xwayland :1 -rootless` 失败（`Permission denied to bind to xwayland_shell_v1`）。
- 结论：cage 阶段 IME 无法接入；fcitx5 作为独立包随附（LGPL-2.1，不静态链接、不改），不塞进默认镜像的依赖链。
- **这条已被 Q3b 取代：换成 sway 后协议齐全，且本轮已实测打通。**

## Q3b. 中文 IME：**已解决**（2026-11-26 22:15 封板）

> **状态：已解决。** 系统级中文输入在 Chromium 里实测打出「你好」（`docs/evidence/ime-zh.png`），
> 不是页面内兜底。修复已进代码（`os-image/bin/ai-shell-window.sh`）。

一句话结论：**sway → text-input-v3 → fcitx5 → 上屏 这条系统级链路是通的**，
实测在 Chromium 输入框里打出「你好」。此前所有「卡住」是三个互相独立的原因，其中两个是配置漏项、
一个是取证方法错误——**没有一个是构建裁剪或合成器缺陷**。

### 最终修法（产品化三步，缺一不可）

| 步 | 做什么 | 位置 | 决定什么 |
| --- | --- | --- | --- |
| 1 | `--ozone-platform=wayland --enable-wayland-ime --enable-features=WaylandTextInputV3` | `os-image/bin/ai-shell-window.sh`（kiosk 真实启动参数） | 客户端**会不会建** text-input-v3 对象 |
| 2 | `profile` 写死到 fcitx5 真实 HOME（`/var/lib/ai-shell/.config/fcitx5/profile`，`DefaultIM=pinyin`，Items 同时列 `keyboard-us`+`pinyin`） | 运行时环境/镜像 | pinyin addon **会不会被加载** |
| 3 | 会话内 `fcitx5-remote -o` + **`fcitx5-remote -s pinyin`** | 启动脚本（kiosk 之前） | 按键**进不进拼音引擎** |

**哪一环是关键：第 3 步。** 前两步都做完仍只能得到裸拼音 `ihao`——因为新输入上下文的当前输入法是
`keyboard-us`，`profile` 的 `DefaultIM=pinyin` 管不到这一点（它只保证 addon 被加载）。


### ① 客户端：缺 `--enable-features=WaylandTextInputV3`（已修）

只加 `--enable-wayland-ime` 不会走 text-input-v3 路径，Chromium 根本不建客户端对象。

- **证据**：`out/ime-im-20261126-220610/09-counters.txt`，Chromium 侧 `get_text_input=1`，
  原文 `-> zwp_text_input_manager_v3#15.get_text_input(..., new id zwp_text_input_v3#35, wl_seat#25)`（`chrome-wd.log:244`）。
- **代码位置**：`os-image/bin/ai-shell-window.sh`（kiosk 真实启动参数）、`tools/qemu-ci/ime-launch.sh`（测试窗口）。

### ② 输入法侧：上下文的当前输入法是 `keyboard-us`，不是 pinyin（本轮定位并修）

写死 `profile`（`DefaultIM=pinyin`）只保证 **pinyin addon 被加载**，不保证新上下文的**当前输入法**就是它：

| 时刻 | `fcitx5-remote -n` | `fcitx5-remote`（state） |
| --- | --- | --- |
| 打字前（还没有输入上下文） | 空 | 0 |
| 聚焦输入框后（上下文已建立） | `keyboard-us` | 1 |
| `fcitx5-remote -s pinyin` 之后 | `pinyin` | 2 |

因当前输入法是英文键盘，按键被透传成拉丁字母（输入框出现 `ihao`），fcitx5 只做直通、不产生候选。

- **修法**：会话起来后 `fcitx5-remote -o`（打开）+ `fcitx5-remote -s pinyin`（把当前上下文切到拼音）；
  单靠 profile **不够**。
- **证据**：`out/ime-im-20261126-220751/02b-switch.txt`（`im_before=keyboard-us` → `im_after=pinyin`）。

### ③ 合成器 → fcitx5：这条链路从来没断（推翻此前的架构级猜测）

fcitx5 侧 `WAYLAND_DEBUG` 原文（`out/ime-im-20261126-221407/fcitx5-wd.log`）：

```text
 82:  -> zwp_input_method_manager_v2@6.get_input_method(wl_seat@14, new id zwp_input_method_v2@17)
137: zwp_input_method_v2@17.activate()
140:  -> zwp_input_method_v2@17.grab_keyboard(new id zwp_input_method_keyboard_grab_v2@20)
141: zwp_input_method_keyboard_grab_v2@20.keymap(1, fd 14, 64756)
```

注册 → `activate()` → 抓键盘 → 拿 keymap，四步全到。所以 **「sway 只暴露协议不转发激活」的结论不成立**，
也不必换 labwc / Wayfire（那条备选路线作废）。

### ④ 取证方法：QMP 第一发按键会被焦点切换吃掉（不是产品缺陷）

前几轮输入框里出现 `ihao` 正是这个原因：第一键 `n` 丢失 → 拼音收到非法音节 `ihao` → 无候选 → 空格提交裸拼音。
探针改成「先打预热键 `q` + 退格清掉」后再正式输入，同样的操作得到 `ni hao` → `你好`。

### 最终判据（一轮实测，三条全中）

| 判据 | 实测值 |
| --- | --- |
| fcitx5 侧 `commit_string` / `set_preedit_string` | 2 / 6 |
| Chromium 侧收到 `preedit_string` / `commit_string` | `("ni hao")` / `("你好")` |
| 输入框 DOM | `'ni hao'`（预编辑）→ 按 `1` → `'你好'`（CJK 2 字）→ 空格 → `'你好 '` |
| 截图 | `docs/evidence/ime-zh.png`（你好）、`docs/evidence/ime-zh-preedit.png`（`ni hao` 组成态） |
| 可复现 | `IME_SSH_PORT=2239 IME_SWITCH=pinyin bash tools/qemu-ci/ime-im-debug.sh`（run-id `ime-im-20261126-221407`） |

### 还欠的两小项（都不是链路问题）

1. **候选面板没上屏**：fcitx5 已创建 `zwp_input_popup_surface_v2`（`fcitx5-wd.log:153`），但 grim 截图里看不到
   候选词列表。打中文不受影响，但「看不到候选」体验上必须修 → 归 UI 收尾。
2. **我们面板自己的输入框焦点 bug**：最小页面证明焦点链路正常，问题在 `renderStartApps` 重建节点把焦点弄丢。
   修法：菜单只渲染一次（后续只改 `textContent`）+ 重渲染前后保存/恢复 `activeElement.id`。

### 历史（已作废的推断，留档备查）

- 「Chromium 131 Playwright 构建被裁剪、不建 text-input 对象」——被 `get_text_input=1` 推翻。
- 「sway 1.9 暴露协议但不转发 IM 激活」——被 `activate()` / `grab_keyboard` 原文推翻。
- cage 阶段「合成器没有 IME 协议」——换 sway 后协议齐全，历史结论作废。

## Q3c. 候选面板：fcitx5 在画，sway 不映射（2026-11-27 00:10 定性）

Q3b 解决的是「拼音能不能上屏」；这一条是「上屏前能不能挑词」。
**中文能打出来了（Q3b 已闭环），但候选词列表在任何 Wayland 客户端里都看不到。**

### 证据一：fcitx5 确实在画候选

`WAYLAND_DEBUG=1` 抓 fcitx5 自己的 Wayland 会话。foot（原生 Wayland 客户端）里打完 `nihao`：

```text
 -> zwp_input_method_v2@17.get_input_popup_surface(new id zwp_input_popup_surface_v2@25, wl_surface@12)
 -> wl_surface@12.attach(wl_buffer@26, 0, 0)
 -> wl_surface@12.damage(0, 0, 315, 31)
 -> wl_surface@12.attach(wl_buffer@23, 0, 0)
 -> wl_surface@12.damage(0, 0, 285, 31)
 -> wl_surface@12.damage(0, 0, 370, 31)
```

damage 宽度 285/311/315/370 随候选词长度变化 → **画的就是候选条**（31px 高）。
同一轮 Chromium 里只有 `damage(0, 0, 27, 31)`，像只有输入法状态小图标。

### 证据二：合成器输出里没有它

grim 抓的是**合成器输出**（不是客户端自绘）。foot 那张 `03-foot-preedit.png` 是深色终端，
若真有一条 315×31 的纸色候选条会非常显眼——实际画面里只有带下划线的预编辑 `ni hao`，没有候选条。
Chromium 那张（`05-preedit.png`，即 `docs/evidence/ime-zh-preedit.png`）同样只有预编辑。

### 结论

**sway 1.9 / wlroots 没有把 `zwp_input_popup_surface_v2` 映射上屏**，与客户端无关
（原生 Wayland 的 foot 和 Chromium 一样看不到）。这不是 fcitx5 配置问题——fcitx5 5.1.7 的
waylandim 没有「关闭 popup surface」的选项（`libwaylandim.so` 里只有协议符号）。
试过写 `~/.config/fcitx5/conf/waylandim.conf` 的 `EnableInputPopupSurface=False`：**无效**（协议照样创建）。

### 三条可选路径（等拍板，今晚不动）

1. **换合成器**：labwc / Wayfire 会映射 input popup surface——大改，已有迁移评估（`docs/ARCH-CANDIDATES.md`）；
2. **页面内候选**：我们自己的两个输入框已有 JS 拼音兜底和候选条（`#ime-bar`、`pinyin-table.js`），
   但系统 IME 抓着键盘时页面收不到 `keydown`，**必须二选一**（例如面板窗口内关闭系统 IME、只留页面内候选）；
3. **接受现状**：能打中文、不能选词（对「轻度办公」是够用的下限）。

证据：`out/foot-ime-20261127-000035/`（`fcitx5-wd.log` + `03-foot-preedit.png`）、
`out/ime-im-20261126-235624/`（Chromium 侧同现象）。复现：`bash tools/qemu-ci/foot-ime-probe.sh`。
