# CHANGELOG

按阶段分组，从 149 个提交提炼。每条只写**结果和数字**，过程和踩坑在
[`ARCHITECTURE.md`](ARCHITECTURE.md)「踩过的坑」与 [`docs/OPEN-QUESTIONS.md`](docs/OPEN-QUESTIONS.md)。

版本口径：`v0.1.0 = Phase 2 可运行里程碑`（真桌面 + 六幕闭环 + 系统级中文 + 远程 MCP）。

---

## [未发布] 2026-12-20 — 后端 API 打磨 + 前端提示词

- **任务人工动作闭环（`ai-fused` HTTP 层）**：`POST /api/ctl` 支持 `approve / takeover / handback / pause / resume / complete / stop`
  （`cancel`/`cancelled` 归一到 `stop`）；审批 `req_id` 与 `handoff_token` 全部由服务端从 `state.json` 代填，页面拿不到令牌。
  `POST /api/handback` 保留为旧 UI 兼容入口：`manual → handback`、`waiting → takeover`。
- **`GET /api/tasks` 任务对象补全**：新增 `goal`（修了 UI 读 `prompt` 永远为空的老 bug）、`kind` `level` `created_at`
  `updated_at` `approval`（无 token，`pending|approved|expired`）`handoff`（无 token）`has_handoff` `actions[]`
  （服务端按状态算好的可执行动作）；顶层拆出 `waiting_approval` / `waiting_handoff`。
- **新增端点**：`GET /api/task?id=`（详情：history / log_tail / results 清单）、
  `GET /api/result_file?task_id=&name=`（原始字节，按扩展名白名单给 Content-Type，路径穿越拒绝，≤32MB）、
  `GET /api/system`（info+power+network 合并）。
- **`POST /api/task_new`**：支持可选 `label / kind / level / scopes / ttl_s / result_dir`；
  修了中文提示词直接当 `label` 被 workspaced 拒掉（`^[A-Z0-9_]{1,32}$`）导致「跟 AI 说」建不了任务的问题；
  改临时文件写 FUSE 避免 shell 引号剥离；HTTP 读取按 `Content-Length` 读满（256KB 上限），>8KB 提示词不再截断。
- **HTML 响应安全头**：`index.html` 加 CSP（禁外链，`connect-src 'self' http://127.0.0.1:*`）、`X-Content-Type-Options: nosniff`、`Referrer-Policy: no-referrer`。
- **任务状态机（`workspaced.mjs`）**：`paused → complete`、`manual → complete` 补齐（对齐 DESKTOP-UI §3.2）；
  `ctl approve` 强制 `req_id` 匹配 + `actor=human`（修复 AI 直接写 `{"op":"approve"}` 绕过审批 token 自批的洞）；
  新增 `services/workspaced/task-state.test.mjs`（23 条断言，真起服务走 unix socket，ALL PASS）。
- **Rust 单测**：`crates/ai-fused/src/main.rs` 增加 `#[cfg(test)]` 7 条：任务投影不泄露 token、actions 表、
  expired 审批无 approve、result_mime、result_file 路径穿越拒绝、中文提示词 label 合法。
- **文档**：新增 `docs/API-UI.md`（HTTP API 唯一口径 + 自动化 DOM 钩子）与 `docs/FRONTEND-PROMPT.md`（给 Gemini 的前端重做提示词，
  含「老机性能预算」硬约束：轮询降频/退避、无空闲动画、数据没变不重建 DOM、blob URL 复用与 revoke、定时器个位数）。
- **老机内存/性能优化**（小内存 + 慢内存/慢 CPU/慢盘，全链路只做低风险、可验证的项）：
  - **Rust 发布构建**（`crates/Cargo.toml`）：`lto="thin" + codegen-units=1 + strip`，`ai-fused`/`ai-desktop` 各 1.3MB；
    不开 `target-cpu` 以上指令集（兼容老 CPU）；不设 `panic=abort`（ai-fused 是 FUSE 守护进程，保留 unwind 以走优雅卸载）。
  - **`ai-fused`**：去掉 `/api/icon`、静态文件响应的 `Box::leak`（原来每个请求泄漏一段堆上的 Content-Type 字符串）；
    HTTP 连接线程显式 512KB 栈（accept 线程 256KB），不再按默认 2MB 虚拟栈映射。
  - **`ai-browserd`**：`measureChromePssMb()` 加 5s 缓存（原来每次 `flush()` 都扫 `/proc` + 每个 Chrome 的 `smaps_rollup`）；
    空闲队列轮询从固定 500ms 改为 `fs.watch(inotify)` 立即唤醒 + 1s 兜底（有新请求立刻扫，空闲唤醒减半）；
    unit 加 `NODE_OPTIONS=--max-old-space-size=160 --max-semi-space-size=2` 与 `MALLOC_ARENA_MAX=2`（给 V8/glibc 封顶）。
  - **`ai-workspaced`**：SQLite `cache_size=-1000`（1MB，默认 2MB）+ `mmap_size=0`；unit 加 `MALLOC_ARENA_MAX=2`。
  - **`sysctl.d/99-ai-host.conf`**：加 `vm.dirty_background_bytes=16MB` / `vm.dirty_bytes=64MB`（默认按 20% 内存≈700MB，
    老机慢盘回写会卡整机；同时少挤占 zram 可用的 page cache）。
- **环境复刻修复**：`install-deps.sh` 补 `grub-common grub-efi-amd64-bin python3-pil`（空 WSL 首跑 `build-image.sh` 实测缺
  `grub-mkimage` 与 Pillow）；`build-image.sh` 的 GitHub release 资产下载改为多镜像前缀顺序回退 + `--http1.1`
  （gh-proxy.com SSL 断、ghproxy.net 慢时仍能拿到 ArtCraft Launcher / ouch）。
- **全量回归（2026-12-20，新 WSL 环境从零复刻）**：重建 `ai-host-os-demo.img`（8.0G 表观 / 3.4G 实占，GRUB EFI 688K）→
  `demo-flow.sh` 六幕 **274 秒 exit 0**（run `demo-20261220-014309`；镜像=仓库 9 项 sha256 一致、跳过热注入）：
  01 桌面图标 4/4；02 磁贴 15 个可滚；02b 一次点击聚焦；02c/02d 拼音候选上屏；03/04/06 可读性（主色对比度 11.87 / 11.04、
  遮罩命中 0/20）；相邻幕 changed_px 三级阈值全过；`/api/ctl` pause/resume/complete + 401 过；app 窗口 3 / 非 app 0 /
  无 `--no-sandbox`；结束时 `free -m used` 642MB / 3910MB。证据已更新到 `docs/evidence/demo-flow/` 与 `docs/evidence/demo-flow.json`。
- **实测水位**：release `ai-fused` / `ai-desktop` 各 1.3MB；release `ai-fused` 空载 VmRSS **3.8MB**（WSL 真起 FUSE + 47 项 HTTP 断言全过）。
- **前端（`os-image/ui/` 三件套，2026-12-20 打磨）**：任务卡改为完全由后端 `actions` 驱动（approve→批准并开始、takeover→我来接管、
  handback→交还 AI 继续、pause/resume/complete/stop，失败在按钮上回显错误）；补 L2 审批卡（`需要你批准` + 允许范围 + 有效期，
  过期不再给批准按钮）；接管卡按 `has_handoff/manual` 区分「等你接管 / 你在操作」；结果区大文件按需走 `/api/result_file`
  预览/下载（文本 `<pre>`、图片 `<img>`、其余下载）；新增「系统」只读页（`/api/system`）；轮询 2.5s、胶囊态不拉结果区；
  `:root` 补齐 `--accent-hover/--shadow`；其余既有回归钩子（`#tasks/#docs/#docs-empty/#sm-input/#ime-bar/#capsule/#ambient`、
  `window.toggleStart`、一次点击聚焦、拼音候选条、`hidden` 强制 `display:none !important`）全部保留。
  重建镜像后六幕复跑：run `demo-20261220-021138`，**281 秒 exit 0**，结束时 `free -m used` 646MB / 3910MB；
  03 幕按钮为 `我来接管/停止`、04 幕 `交还 AI 继续/标记完成/停止`（全部来自后端 `actions`）。

---

## [v0.1.0] 2026-11-27 — 交付收尾

- **六幕证据换成镜像原样产物**：`demo-flow.sh` 先比对镜像与仓库 sha256，一致就**跳过热注入**；
  证据拍的就是 `.img` 本身。run `demo-20261127-082243`，**332 秒 / exit 0**，六张 sha16 全部登记。
- **新增 `image-parity.sh`**：离线只读挂载镜像，9 项 sha256 逐文件比对（UI / 桌面脚本 / 两个 Rust 二进制），
  发布前任何 DIFF 都不许交。
- **修掉「双击用不了」的阻塞 bug**：`run-local.sh` 的 `-device virtio-vga` 让 guest 的 DRM 变成 `card1`，
  而 kiosk 单元要求 `card0` → 桌面单元被跳过。改成 `-vga none -device virtio-gpu-pci` 后，
  双击 `运行系统.cmd` 直接进真桌面（四张现场图 `docs/evidence/local-demo/`，distinct 1470/4077/4346/4825）。
- **文档补齐**：`ARCHITECTURE.md`（进程模型/数据流/权限边界）、`DEVELOPMENT.md`、`CHANGELOG.md`、
  `docs/DOCS-INDEX.md`、`docs/evidence/README.md`；README 重写（三张图 + 5 条带数字的特性 + 三步）。
- 搜素框/AI 框关掉 `spellcheck`（成品图不再有红色波浪线）。

## [v0.1.0] 2026-11-27 — 镜像 v14：把热注入的东西全部烘进 `.img`

- **UI / `ai-desktop` / 面板 / 胶囊 / 图标 / 开始菜单 / 拼音层全部进镜像**（`PROVISION_VER` 13→14）：
  开机 4 个真图标、单列、没有「未安装」。
- **`/work` 能用**：真因不是目录不存在，而是 FUSE 没开 `allow_other`（root 挂载、桌面以 `ai-shell` 运行 → EACCES）。
  三处修：`MountOption::AllowOther` + `/etc/fuse.conf` + `tmpfiles.d`，并在空池里放 `说明.txt`。
- **指针按设备名关加速**（`VirtualPS/2 VMware VMMouse` / `QEMU Virtio Tablet`），真机鼠标保持默认手感。
- **QMP 点击改用 `abs` 事件**：Q35 的 PS/2 鼠标被当 VMMouse 后 QEMU 切绝对模式，`rel` 事件被丢弃，
  指针一直停在 `(100,100)`——这才是「胶囊点不开 / 双击要两次」的真因。
- 三点复核（`usability-fixed-verify.sh`）：4 真图标 / `/work` 能进 / 点胶囊出面板 + 候选条；
  镜像 sha256 `92bfc20d…9811`。

## [v0.1.0] 2026-11-27 — 用户视角走查（找自己的毛病）

- 只用 QMP 真鼠标键盘走"轻办公"路径，**首轮只走通 2 步**就卡住：镜像里是旧界面、`/work` 报 not valid。
- 5 条问题写进 `docs/evidence/usability/findings.md`；其中 3 条当轮修掉，2 条留真机阶段（慢双击阈值、pcmanfm 同目录开双窗）。
- 两处**自我更正**：`/work` 不是"目录不存在"（是 FUSE 权限）；"双击要两次"不是产品 bug（是验收工具用两次慢点击凑双击）。

## [v0.1.0] 2026-11-26 — 交付物与发布清单

- **干净状态端到端**：一条命令 268 秒跑完六幕（当时含热注入），exit 0。
- **README 从零走查**：补版本要求表、失败怎么办表；`install-deps.sh` + `build-image.sh` 按原文能跑通。
- **发布清单逐条实跑**：证据 sha16 逐张一致、`schemas/validate.py --selftest` **42 通过 / 0 失败**、
  许可证抽查 mpv/mesa/fcitx5/sway/foot/artcraft 版本全对、OPPO Sans 字体 sha 与台账一致。
- **正文实色**：交付截图发白的真因是 `.capsule` 的 `display:flex` 压掉 `[hidden]`（92% 白纱铺在面板上），
  修法 + 「胶囊遮罩采样 0/20」断言；同时把「正文必须实色」写成硬约束。

## [v0.1.0] 2026-11-26 — 远程接入（REST + MCP）

- **远程控制台 v1**：浏览器零安装，socket 激活（没人连时零进程），配对码 5 分钟有效、失败 5 次锁定；
  状态块 / 命令框 / 输出区 / 桌面截图四件齐。
- **v2 加 MCP**：`POST /mcp` Streamable HTTP，**8 个工具**（state/exec/logs/apps_list/apps_launch/task_new/tasks_list/screenshot）。
- **外部客户端验收**：Windows 侧独立 curl 打 `127.0.0.1:8088`，`initialize` / `tools/list` / `exec`（`rc=0`）/
  `logs` / `screenshot`（1280×800）全通；无 token 一律 401。
- 客户端注意事项写进规格：PowerShell 的 `--data-binary '$body'` 会丢引号 → 用 `@req.json`。

## [v0.1.0] 2026-11-26 — 输入法闭环（Q3b / Q3c）

- **Q3b 已解决**：实测在 Chromium 里打出「你好」。根因三步：缺 `--enable-features=WaylandTextInputV3`、
  上下文当前输入法是 `keyboard-us` 需 `fcitx5-remote -s pinyin`、QMP 第一发按键被焦点切换吃掉。
  作废两条旧结论（"Playwright 构建裁剪"、"sway 不转发 IM 激活"）。
- **页面内拼音兜底**：只作用于自家搜索框与「跟 AI 说」，`hao` → 候选条 `1好 2号 …9毫` → 按 1 上屏；
  一次点击就能打字（`pointerdown` 补 `focus()`）。
- **Q3c 定性**：系统候选面板在 sway 下不上屏（fcitx5 确实在画，sway 1.9/wlroots 不映射
  `zwp_input_popup_surface_v2`，原生 Wayland 的 foot 一样看不到）。三条路留拍板。

## [v0.1.0] 2026-11-26 — 真桌面与六幕

- **真桌面**：`ai-desktop` 作为 wlr-layer-shell 背景层画壁纸 + 图标（RSS 17.9MB），应用窗口默认浮动、
  级联错位，三窗口同开壁纸仍占 54.9%。
- **胶囊/面板是真窗口**：收起 420×64、展开 900×620，几何由 `ai-panel.sh` 四步固定顺序经 sway IPC 改。
- **六幕按真桌面重排**：语义断言为主（CDP 读真实 DOM），像素只防同帧（三级阈值 50000/5000/20000）；
  六幕含 `waiting → manual → running → done` 全链路 + `result.txt · 41 字节`。
- 开始菜单不再被面板底边裁掉（内部滚动 + 「还有 N 个 · 滚动查看」）。

## [v0.1.0] 2026-11-26 — 应用栈与镜像

- 一次装齐基础应用：PCManFM / mpv / imv / foot / xarchiver / ArtCraft Launcher（12 条 `.desktop`）。
- **lavapipe**（LLVM 软件 Vulkan）：ArtCraft 的 wgpu 必需，否则 `vkCreateInstance: Found no drivers!`。
- **nftables 默认 drop**：放行 LAN 22/8080 + 出站 established/DNS/80/443；实测 `https443=200`、`tcp25=BLOCKED`。
- 镜像瘦身：裁 `/usr/share/doc`、`apt lists`（111MB）、非 lavapipe 的 Vulkan ICD；预生成 `ld.so.cache`。
- **双击入口**：`运行系统.cmd` → `run-local.sh`（无窗口/`--gtk`/`--vnc` 三种模式）。

## [v0.1.0] 2026-11-25 — 浏览器池与文件子系统

- **浏览器池**：共享 Chromium + CDP 多空间，`/ai/browser/{pool,new_space,spaces/<id>}`；
  真实站点 snapshot、evict/重开、**Cookie 域名隔离零泄漏**；空间级限流 + 指纹隔离 + 挑战检测。
- **内存账**：20 个 context 三层样本实测（`docs/spikes/browser-memory.md`），4GB 定 2–3 个重站点。
- **`/work` 闸门**：深度/名字/配额（200MB、2000 inode）/TTL；正反例进 `files-b2.json`。
- **`/ai/files` 三件套**：SQLite WAL 索引 + 查询 DSL + 反扫盘检测；`ai-workspaced` 改 socket 激活
  （空载 45MB → 0），夜间增量对账。
- **btrfs 数据卷**：`@state` / `@work` / `@artifacts` 子卷，root 保持 ext4；快照 O(1) + reflink 回滚，
  沿保留 5 个/24h TTL；没有数据盘时**不阻塞开机**。

## [v0.1.0] 2026-11-25 — 任务状态机与接管

- **六态任务机**：`waiting / running / paused / manual / done / cancelled`，`/ai/tasks/new` 创建，
  `<id>/{status,log,ctl}` 读写；`manual` 态 AI 写入一律 `manual_locked`。
- **L1 自动放行 / L2 人工审批**：`approve` 必须由人带 token 执行，AI 自批一律拒绝；
  `handoff_token` 只在服务端读取，不下发页面。
- **接管链路端到端**：`takeover → manual → handback(token + tab_origin) → running`，接手后结果文件按 running 就可见。

## [v0.1.0] 2026-11-24/25 — 底座（L0 + QEMU-CI）

- **QEMU-CI 闭环**：一条命令构建镜像 → 起 4GB VM → 断言 → 截图/JSON；**开机 2.070s（首版）、空载 269MB**。
- **冷启 KPI（底座阶段，run `20261125T145227`）**：`Startup finished in 1.294s (kernel) + 820ms (userspace) = 2.114s`；无头空载 **273MB**
  （7 次分布 p50=273 / p95=286.7）。**btrfs 数据卷之后现行口径为 2.260s / p50 286.0 / p95 295.5**（run `20261125T201213`，见 [D17](docs/RFC-DEVIATIONS.md)）。
- **cgroups v2 三棵 slice**（core / ui / browser）+ zram（zstd）+ journald 上限，为 4GB 机型定量。
- **A/B 回滚**：GRUB `boot_counter` + `ai-boot-health` 标记成功；回滚演练通过（`rollback-drill.json`）。
- **镜像缓存**：内容哈希缓存 + `hot.sh` 热注入（**11 秒/轮**），改脚本不重打镜像。
- **契约先行**：`schemas/` 30 条 `/ai` 路径 + JSON Schema + 正反例，`validate.py --selftest` 42 项。

---

## 数字出处

| 数字 | 出处 |
| --- | --- |
| 2.260s 冷启 / p50 286.0 / p95 295.5 空载（run `20261125T201213`；底座阶段旧值 2.114s / 273MB 见 run `20261125T145227`） | `docs/RUN-REPORT.md`、`out/20261125T201213/{metrics,distribution}.json` |
| 592MB 桌面态空闲 / 612MB 三窗口 / 685MB 四应用 | `docs/evidence/apps/free-idle.txt`、`docs/evidence/desktop/mem-desktop.txt`、`docs/evidence/apps/ps-peak.txt` |
| 332 秒六幕 / exit 0 | `docs/RUN-REPORT.md`（run `demo-20261127-082243`） |
| 8 个 MCP 工具 | `docs/specs/REMOTE.md` 第 4 节 + `docs/evidence/remote/mcp-tools-list.json` |
| 11 秒/轮热注入 | 提交 `67e6c57`（`hot.sh` 实测） |
| 42 项契约自检 | `python3 schemas/validate.py --selftest` |
