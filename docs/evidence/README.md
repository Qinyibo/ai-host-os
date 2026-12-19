# 证据索引（EVIDENCE）

> `docs/evidence/` 里每个图/JSON 是**哪次验收**的产物、来自哪一轮 run、对应哪个镜像。
> 复核方法：图看内容，JSON 看数字，再用 [`../RUN-REPORT.md`](../RUN-REPORT.md) 的判据解释；
> 原始一次运行的全部产物在 `/srv/ai-host-os/out/<run-id>/`（不入库）。
> 当前镜像：`ai-host-os-demo.img`，sha256 `92bfc20d…9811`（v0.1.0 发布、本目录证据的来源）；
> 2026-11-27 09:32 用同一份仓库内容重建为 `f78ddb9d0acf3e8a…3234`（`image-parity.sh` 逐文件 9 项全 OK，差异只在时间戳）。

## 六幕（`demo-flow/`）

| 文件 | 是什么 | 验收 / run | 备注 |
| --- | --- | --- | --- |
| `demo-flow/01-desktop.png` | 开机第一屏：壁纸 + 4 个真图标 + AI 胶囊 | run `demo-20261220-021138`，281 秒 exit 0（新前端 + 后端 API 打磨 + 老机优化全量回归） | sha16 `57a54ad9f8a7c320`；distinct 1545、主色 6.1% |
| `demo-flow/02-panel.png` | 面板展开 900×620 + 开始菜单 | 同上 | sha16 `9872ccf79dc90a24` |
| `demo-flow/02b-one-click-typing.png` | 点一下搜索框就能打字（`activeElement=sm-input`） | 同上（语义断言原始值在 `out/.../02b-one-click-focus.json`） | sha16 `3124ef0a9c679222`；修法：`pointerdown` 补 `focus()` |
| `demo-flow/02c-ime-candidates.png` | 打 `hao` 出候选条 `1好 2号 …9毫` | 同上（`02c-candidates.json`） | sha16 `ecfd0e38a089aec7`；页面内候选层，不依赖系统 IME |
| `demo-flow/02d-ime-committed.png` | 按 1 上屏「好」 | 同上（`02d-committed.json`） | sha16 `361324bb967c709d` |
| `demo-flow/03-task-window.png` | 任务卡：等你接管 + 允许读取 + 保存位置 + 任务说明（按钮由后端 `actions` 驱动） | 同上 | sha16 `3afda0abedf847e2` |
| `demo-flow/03-scope-text.png` | 03 里「允许读取 / 保存位置」区域 2 倍放大 | 同上 | sha16 `7751f16cc6b32a9f`；用来肉眼验正文可读性 |
| `demo-flow/04-manual-card.png` | 人接管：`manual · 你在操作` +「交还 AI 继续」+ 标记完成/停止 | 同上 | sha16 `ea40f9a16d5caf18` |
| `demo-flow/05-handback-running.png` | 交还后 `running`，结果文件已显示 | 同上 | sha16 `2e1f60b3bceaa990`；`result.txt · 41 字节` |
| `demo-flow/06-done.png` | 完成：结果页正文可读 | 同上 | sha16 `2e134174efae280d` |
| `demo-flow/06-result-text.png` | 06 结果正文区域 2 倍放大 | 同上 | sha16 `4e0254363887302e` |
| `demo-flow.json` | 本轮汇总：窗口数、内存、任务摘要（含新 API 的 `goal/approval/handoff/actions`）、截图清单 | 同上 | `non_app_windows=0 / app_windows=3 / no_sandbox_flags=0`；结束时 `free used 646MB / 3910MB` |

## 一键 demo（`local-demo/`，双击 `运行系统.cmd` 的真路径）

| 文件 | 是什么 | 备注 |
| --- | --- | --- |
| `local-demo/01-desktop.png` | 开 QEMU 窗口后进真桌面（壁纸 + 4 图标 + 胶囊） | sha16 `92707ab88c8ed10c`；distinct 1470 |
| `local-demo/02-panel.png` | 点胶囊展开面板 | sha16 `16546bdc6cbb3ed1`；distinct 4077 |
| `local-demo/03-ime-candidates.png` | 面板里打 `hao` 出候选条 | sha16 `cad7f6ba61c08c5b`；distinct 4346 |
| `local-demo/04-work.png` | 文件管理器进 `/work`，看到 `说明.txt` | sha16 `37ff38b4cb1e11f2`；distinct 4825 |

## 用户视角走查（`usability/`）

| 文件 | 是什么 | 备注 |
| --- | --- | --- |
| `usability/01-boot.png` | **首轮（旧镜像）** 开机：6 图标、2 个「未安装」 | sha16 `631b63915a8ff726`，留作对照 |
| `usability/02-files.png` | 首轮：文件管理器里 `/work` 报 not valid | sha16 `6772f9377cea8a09` |
| `usability/01-boot-fixed.png` | 修复后：4 真图标、单列、无「未安装」 | sha16 `d34d7461e76b26cb` |
| `usability/02-work-fixed.png` | 修复后：`/work` 能进、有 `说明.txt` | sha16 `d4b346e1875b4639` |
| `usability/03-panel-fixed.png` | 修复后：点胶囊出面板 + 中文候选条 | sha16 `e4dc943ba8608dfd` |
| `usability/findings.md` | 5 条问题的清单与修复结论（含两次自我更正） | 读它比读图快 |

## 远程 / MCP（`remote/`）

| 文件 | 是什么 | 备注 |
| --- | --- | --- |
| `remote/console.png` | Windows 侧 Chrome 打开的远程控制台（状态块/命令框/输出区/桌面截图） | 远程 v1 验收 |
| `remote/mcp-initialize.json` / `mcp-tools-list.json` | MCP 握手与 8 个工具清单 | 外部客户端实测原文 |
| `remote/mcp-exec.json` / `exec.json` | `exec` 真实输出（`rc=0`）+ 耗时 | |
| `remote/mcp-screenshot-external.png` | 外部客户端抓到的桌面（1280×800） | sha16 `3b09a8d31dafa7bb` |
| `remote/state.json` / `noauth.json` / `openapi.json` | REST 状态、无 token 401、接口清单 | |
| `remote/pair.json` / `tokens.json` / `screen-line.txt` | 配对码、长期 token、屏幕上的接入行 | **token 已脱敏**（`9b3b5dc`） |
| `remote/board.png` | 看板上的 MCP 接入信息（地址 + 二维码） | |

## 应用与系统（`apps/`）

| 文件 | 是什么 |
| --- | --- |
| `apps/apps.json` | `/api/apps` 现场返回（12 条 `.desktop`） |
| `apps/*.png` | pcmanfm / mpv / imv / ArtCraft 四个应用真跑起来的截图 |
| `apps/*-proc.txt` | 每个应用的进程与内存现场 |
| `apps/free-idle.txt` / `apps/free-peak-used.txt` / `apps/ps-peak.txt` | 空闲 592MB；四应用峰值两次采样 693MB（`free-peak-used`）与 685MB（`ps-peak`，含完整 ps 明细） |
| `apps/nft-ruleset.txt` / `nft-behavior.txt` | nftables 规则集与「443 通、25 被拒」实测 |
| `apps/vulkan-*` | lavapipe（llvmpipe LLVM 17.0.6）现场 |
| `apps/boot.txt` | 开机日志 |

## 桌面 / UI（`desktop/`、`ui/`、`ui-ref/`）

| 文件 | 是什么 |
| --- | --- |
| `desktop/01-desktop.png` | 真桌面（壁纸 + 图标） |
| `desktop/02-three-apps.png` | 三窗口同开、壁纸仍占 54.9% |
| `desktop/03-start-menu.png` / `04-icon-launch.png` | 开始菜单展开、图标启动应用 |
| `desktop/mem-desktop.txt` / `tree-desktop.txt` | 三窗口时内存 612MB、sway 窗口树 |
| `ui/01…04` | 早期 UI 验收四连（桌面图标 / 开始菜单 / 搜索 / 启动应用） |
| `ui-ref/` | 原型参考件与三张对照图（不参与断言） |

## 输入法与显示栈

| 文件 | 是什么 |
| --- | --- |
| `ime-zh.png` / `ime-zh-preedit.png` | **系统级**中文：组成态 `ni hao` → 上屏「你好」 |
| `ime-zh-candidates.png` | 页面内候选条（9 个候选） |
| `ime-candidates-not-mapped.png` | Q3c 证据：fcitx5 在画候选、sway 不映射 popup surface |
| `ime-x11-try.png` / `05-sway-ime-attempt.png` / `sway-*.png` | 历史路线尝试（cage / X11 / 早期 sway） |
| `disp-A-*.png` / `disp-B-*.png` / `disp-C-*.png` | 显示栈 A/B/C 三条路（只有 pixman 通） |
| `gl-desktop-virgl.png` | virgl 下的 GL 桌面 |

## 阶段数据（JSON）

| 文件 | 是什么 |
| --- | --- |
| `l2-20261125T145227.json` (+distribution) | L2 冷启 7 次分布：p50=273MB / p95=286.7MB（**btrfs 数据卷之前**，现行口径见 `out/20261125T201213/`） |
| `memory-distribution.json` / `memdist-after-socket.json` | 内存分布（workspaced 改 socket 激活前后） |
| `q2-shell-memory.json` | shell 复用浏览器池 Chromium 的内存账（+27MB shell / +20MB 每空间） |
| `d2-btrfs-snapshot.json` / `d2-retention.json` / `ab-qgroup.json` | btrfs 子卷/快照保留/qgroup A/B |
| `rollback-drill.json` | A/B 回滚演练 |
| `files-b2.json` | `/work` 闸门（深度/命名/配额）正反例 |
| `c-stage.json` | C 阶段（快照/恢复/promote）验收 |
| `metrics.json` / `ai-system-info.json` / `ai-tasks-summary.json` | 基础指标与 `/ai/system/info` 现场 |
| [`h2-context-proxy.json`](h2-context-proxy.json) | **H2**：per-context 出口代理（`Target.createBrowserContext{proxyServer}`）可用且 fail-closed；run `h2-20261127T100252`，Chromium 131.0.6778.33，原始件在 `out/h2-20261127T100252/` |
| [`h1-login-state.json`](h1-login-state.json) | **H1**：登录态四层在「驱逐→重建」后的存活（cookie 能保 / localStorage 可补 / sessionStorage+IDB+SW 丢）；run `h1h3-20261127T101458`，原始件在 `out/h1h3-20261127T101458/h1-raw.json` |
| [`h3-fingerprint.json`](h3-fingerprint.json) | **H3**：指纹按 `profile_id` 派生后页面内 9 项稳定 + 三条实现要点（导航前应用 / screenWidth / 时区别名）；同一 run `h1h3-20261127T101458`，原始件 `out/h1h3-20261127T101458/h3-raw.json` |
| [`a1a3-implementation.json`](a1a3-implementation.json) | **A1+A3 落地**（flag 默认关）：flag 开六项断言（language/screen/timezone/localStorage/导出文件/重建一致）+ flag 关六幕回归（rc=0、non_app=0/app=3/no_sandbox=0）；含本轮抓到的 restore 丢指纹 |
| `schema-check.txt` | 契约自检输出（`validate.py --selftest`） |

## 怎么新增一条证据

1. 跑出结果后，把原图/JSON 放进 `docs/evidence/<组>/`，文件名说明「是什么」，不要用 `1.png`。
2. 在本表加一行：文件 → 是什么 → 哪轮 run / 哪个 commit → 已知的 sha16。
3. 数字写进 [`../RUN-REPORT.md`](../RUN-REPORT.md)，**判据写清楚**（语义断言优先，像素只防同帧）。
