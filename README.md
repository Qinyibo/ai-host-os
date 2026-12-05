# 极简 AI 主机 OS（AI-Native Minimal OS）

> **仍是非常早期的实验项目，不是稳定产品。** 功能、API 与交互体验可能随时变化；下面的实测只说明当前这次能跑通，不保证后续接口或体验保持不变。

实验目标是把 4–8GB 内存的旧笔记本 / 千元迷你主机，变成一台 **24 小时在线、能替你干活、你能随时接管** 的 AI 工作站。
它不是又一个 Linux 发行版：桌面上只有 4 个图标和一条 AI 胶囊，AI 在受控的浏览器空间里执行任务，
卡住了就停下等人——人点一下接管、改完再交还给它。

**当前版本 `v0.1.0`（Phase 2，实验阶段）：真桌面 + 六幕闭环 + 系统级中文输入 + 远程 MCP，全部有实测证据。**

| 指标 | 实测 | 出处 |
| --- | --- | --- |
| 开机到服务就绪 | **2.260s**（kernel 1.421s + userspace 839ms） | [`docs/RUN-REPORT.md`](docs/RUN-REPORT.md) |
| 桌面态空闲内存 | **592MB** / 3910MB（无头空载 p50 286MB / p95 295.5MB） | `docs/evidence/apps/free-idle.txt` |
| 一条命令跑完六幕 | **332 秒**，exit code 0 | [`docs/RUN-REPORT.md`](docs/RUN-REPORT.md) |
| 镜像 | 8.0GB 表观 / 3.5GB 实占 | [`docs/RELEASE.md`](docs/RELEASE.md) |

## 四张图

| 真桌面（壁纸 + 4 个真图标 + AI 胶囊） | 人接管（AI 停在需要确认的页面） |
| --- | --- |
| ![真桌面](docs/evidence/demo-flow/01-desktop.png) | ![接管卡](docs/evidence/demo-flow/04-manual-card.png) |

| 一件事跑完（结果文件已落盘、正文可读） | 远程 MCP（Windows 侧独立客户端连上来） |
| --- | --- |
| ![结果页](docs/evidence/demo-flow/06-done.png) | ![远程控制台](docs/evidence/remote/console.png) |

中文输入的样子在 [`docs/evidence/demo-flow/02c-ime-candidates.png`](docs/evidence/demo-flow/02c-ime-candidates.png)（打 `hao` 出 9 个候选），这里不重复放图。

## 核心特性

1. **真桌面，不是网页模拟**：`ai-desktop` 是独立的 layer-shell 背景层（RSS 17.9MB），只画装了应用——
   装了 4 个就画 4 个；应用窗口默认浮动、级联错位，壁纸始终露出来。
   （证据：`docs/evidence/desktop/`、`docs/evidence/demo-flow/01-desktop.png`）
2. **AI 干活 + 人接管是同一个闭环**：六态任务机（待批准 / 执行 / 等你确认 / 你在操作 / 暂停 / 完成），
   接管时拿 `handoff_token`，交还必须带 token + 来源标签——**AI 无法自批，也无法伪造交还**。
   （详见 [`ARCHITECTURE.md`](ARCHITECTURE.md)「权限边界」）
3. **4GB 真能跑**：桌面 + 面板 + 胶囊常驻约 **592MB**，三窗口 612MB，四应用峰值 **685–693MB**（两次采样）；
   浏览器空间同时挂 **2–3 个重站点**，再多就要冻结/回收。（`docs/evidence/apps/`、`docs/MEMORY-BUDGET.md`）
4. **远程就是一台机器**：`/api/v1/*` + MCP Streamable HTTP，**8 个工具**
   （`state`/`exec`/`logs`/`apps_list`/`apps_launch`/`task_new`/`tasks_list`/`screenshot`），
   由 Windows 侧独立 curl 实测通过；无 token 一律 401。（[`docs/specs/REMOTE.md`](docs/specs/REMOTE.md) 第 4 节）
5. **系统级中文输入**：fcitx5 + `--enable-wayland-ime` + 上下文切 `pinyin` 三步打通，
   实测在 Chromium 里打出「你好」；自家搜索框/AI 框另有页面内候选条兜底。
   （`docs/evidence/ime-zh.png`、[`docs/OPEN-QUESTIONS.md`](docs/OPEN-QUESTIONS.md) Q3b）

## 快速开始（三步）

```bash
# ① 前置（一次，要联网）：装依赖 + 构建 demo 镜像
bash tools/qemu-ci/install-deps.sh && bash tools/qemu-ci/build-image.sh --demo

# ② 跑六幕（无人交互，约 5.5 分钟）：起 VM → 六幕 → 语义断言 → 截图 + JSON
bash tools/qemu-ci/demo-flow.sh

# ③ 只想自己看一眼桌面：Windows 下双击仓库根目录的 运行系统.cmd
#    （等价于 bash tools/qemu-ci/run-local.sh --gtk；截图走 guest 内 grim）
```

产物在 `out/demo-<时间戳>/`（六张图 + `demo-flow.json`）；已发布的一份在 `docs/evidence/demo-flow/`。
环境要求、失败排查见 [`DEVELOPMENT.md`](DEVELOPMENT.md)；改一行 UI 的 30 秒验证也在那里。

## 目录结构

```text
ai-host-os/
├── ARCHITECTURE.md          # 进程模型 / 数据流 / 目录约定 / 权限边界（先读这个）
├── DEVELOPMENT.md           # 怎么改、怎么验证、常见失败
├── CHANGELOG.md             # 按阶段分组的变更与数字
├── RFC-v1.1.md              # 规格书：五层架构 / KPI / 12 周计划 / DoD
├── os-image/                # L0：镜像构建（rootfs 裁剪、systemd units、桌面与会话脚本、UI 静态资源）
├── crates/                  # L2/L3 自研（Rust）：ai-fused / ai-desktop / ai-compositor / ai-powerd
├── services/                # L1/L2 胶水（Node）：browser-pool / workspaced / dsh-plugins
├── schemas/                 # /ai/* 契约（路径 / 读写 / 审批级别 + JSON Schema + 校验器）
├── tools/qemu-ci/           # 自验证闭环：构建镜像 → 起 VM → 六幕断言 → 截图/JSON
├── docs/                    # 规格、证据、报告（索引：docs/DOCS-INDEX.md）
└── out/                     # 每次运行的产物（不入库）
```

## 文档索引

| 我想…… | 读这份 |
| --- | --- |
| **跑起来 / 看效果** | 本 README → [`DEVELOPMENT.md`](DEVELOPMENT.md) → [`docs/RUN-LOCAL.md`](docs/RUN-LOCAL.md) |
| **搞懂它怎么搭的** | [`ARCHITECTURE.md`](ARCHITECTURE.md) → [`RFC-v1.1.md`](RFC-v1.1.md) → [`docs/RFC-DEVIATIONS.md`](docs/RFC-DEVIATIONS.md) |
| **改代码 / 加功能** | [`DEVELOPMENT.md`](DEVELOPMENT.md) → [`schemas/README.md`](schemas/README.md)（契约先改）→ [`CONTRIBUTING.md`](CONTRIBUTING.md)（提 PR 前读） |
| 全部文档一句话说明 | [`docs/DOCS-INDEX.md`](docs/DOCS-INDEX.md) |
| 实测数字与判据 | [`docs/RUN-REPORT.md`](docs/RUN-REPORT.md) |
| 证据怎么追到某次运行 | [`docs/evidence/README.md`](docs/evidence/README.md) |
| 桌面/浏览器/文件/远程规格 | [`docs/specs/`](docs/specs/)（DESKTOP-UI / BROWSER-POLICY / FILE-MANAGEMENT / REMOTE / HARDWARE / IME-Q3b / LIQUID-CURSOR / VIRGL） |
| 还没定的事、踩过的坑 | [`docs/OPEN-QUESTIONS.md`](docs/OPEN-QUESTIONS.md)、[`docs/BLOCKERS.md`](docs/BLOCKERS.md) |

## 已知限制（详情见 [`docs/RELEASE-NOTES-v0.1.0.md`](docs/RELEASE-NOTES-v0.1.0.md)）

- 中文输入**依赖 fcitx5**（三步缺一不可）；Xwayland 里的老程序走 XIM，候选框位置不总跟随。
- 系统候选面板在 sway 下**不上屏**（sway 1.9/wlroots 不映射 `zwp_input_popup_surface_v2`），
  现用方案是页面内候选条（只作用于自家搜索框与 AI 框）。
- 浏览器空间数量受内存限制：**4GB → 2–3 个重站点**，8GB 可到 5–6 个。
- 办公套件不预装（占位绑 ArtCraft Launcher，按需下载）；无 SMS/OTP 通道，验证码先走人接管。
- 只测功能与内存，不做 CPU 压测 / 延迟优化。

## 许可证与第三方

- 本体 **Apache-2.0**（L0 内核与驱动沿用上游 GPLv2），见 [`LICENSE`](LICENSE)。
- 第三方组件逐条台账（包名 / 版本 / license / 出处）见 [`docs/LICENSES.md`](docs/LICENSES.md) 与 `docs/licenses/`。
- 必须显著声明：本系统使用 **OPPO Sans 4.0** 字体（版权归 OPPO，许可证可撤销，未做修改），见 [`docs/THIRD-PARTY.md`](docs/THIRD-PARTY.md)。
  分发镜像时请把 `docs/` 一起给，别只给 `.img`。

## 铁律（对贡献者与 AI Agent 同样生效）

1. 先通 QEMU-CI 闭环，再写业务代码。
2. 先锁契约（`schemas/`），再写实现；任何模块不得偏离契约。
3. 每个交付必须带验收证据：命令、真实数字、日志或截图路径。
4. 只使用免费开源组件，不引入付费 API / 商业组件 / 闭源许可证工具。
5. 不在仓库内写入密钥、Token、Cookie。
6. 像素判据只用于「是不是同一帧」，不用来证明「变化够不够大」；状态变化一律由语义断言证明。
