# 文档索引（DOCS-INDEX）

> 全仓每份文档一句话说明 + **什么时候该读它**。按「想跑 / 想改 / 想知道为什么」分三类，先挑一类再看。
> 这份索引只描述文档本身；实测数字请以 [`RUN-REPORT.md`](RUN-REPORT.md) 为准。

## 一、想跑（把机器跑起来、看效果）

| 文档 | 一句话 | 什么时候读 |
| --- | --- | --- |
| [`../README.md`](../README.md) | 项目定位、三张图、核心特性、三步快速开始 | **第一次打开仓库就读** |
| [`../DEVELOPMENT.md`](../DEVELOPMENT.md) | 构建环境、`build-image.sh` 与 `hot.sh` 的分工、改一行代码怎么验证、常见失败 | 你要在本机跑或改代码 |
| [`../CONTRIBUTING.md`](../CONTRIBUTING.md) | 贡献流程：契约先行、证据三件套、提交信息格式、硬性禁止 | 准备提 PR / issue 之前 |
| [`RUN-LOCAL.md`](RUN-LOCAL.md) | 亲手跑 demo：`运行系统.cmd` / `run-local.sh` 的几种模式、进去以后能做什么 | 想开个窗口自己点一点 |
| [`../tools/qemu-ci/README.md`](../tools/qemu-ci/README.md) | 自验证闭环脚本清单：谁负责构建、谁负责六幕、谁负责热注入 | 想知道每条命令背后跑的是什么 |
| [`specs/HARDWARE.md`](specs/HARDWARE.md) | 真机硬件要求与刷 U 盘流程（准备稿，真机未验证） | 准备上真机 |
| [`../docs/RELEASE.md`](RELEASE.md) | 发布清单：产物、合规要求、验收项逐条勾 | 要发包 / 交付给别人的前一刻 |

## 二、想改（动代码、加契约、写新组件）

| 文档 | 一句话 | 什么时候读 |
| --- | --- | --- |
| [`../ARCHITECTURE.md`](../ARCHITECTURE.md) | 进程模型、数据流、目录约定、权限边界、踩过的坑 | **动代码前必读**，比看代码快 |
| [`../schemas/README.md`](../schemas/README.md) | `/ai/*` 契约冻结层：路径、方向、审批级别，先锁契约再写实现 | 要加/改任何 `/ai` 路径 |
| [`../schemas/contracts.json`](../schemas/contracts.json) | 契约注册表（机器可读）：30 条路径的 mode / level / schema / 样例 | 查某个路径到底谁能写 |
| [`specs/FILE-MANAGEMENT.md`](specs/FILE-MANAGEMENT.md) | `/work` 与 `/artifacts` 的配额、快照、CAS、水位 | 动文件子系统 |
| [`specs/BROWSER-POLICY.md`](specs/BROWSER-POLICY.md) | 浏览器空间的模式判定、风险清单、限流、指纹隔离 | 动浏览器池 |
| [`specs/MULTI-ACCOUNT.md`](specs/MULTI-ACCOUNT.md) | 多账号/多店铺设计稿 v1：三条硬前提、T1/T2 拓扑、profile 数据模型、容量外推、实验计划（**设计，未实现**） | 要做多店、或动 profile/出口/指纹 |
| [`specs/REMOTE.md`](specs/REMOTE.md) | 远程控制台 v1→v2、REST + MCP 接口、外部客户端验收与踩坑 | 动远程/对外接口 |
| [`specs/DESKTOP-UI.md`](specs/DESKTOP-UI.md) | 桌面规范 v1：布局、可读性硬约束、断言表 | 动界面 / 换皮 |
| [`API-UI.md`](API-UI.md) | 桌面 shell 的本地 HTTP API 参考：端点 / 字段 / 任务 actions / 自动化 DOM 钩子 | 改前端、改 `/api/*` |
| [`FRONTEND-PROMPT.md`](FRONTEND-PROMPT.md) | 给 Gemini 的前端重做提示词（整段复制 + 迭代模板） | 要把前端交给别的 Agent / 自己重画 |
| [`RUN-REPORT.md`](RUN-REPORT.md) | 实测数字与判据实现，改完对照看有没有退化 | 每次改完 / 要复核结论 |

## 三、想知道为什么（决策、偏离、坑）

| 文档 | 一句话 | 什么时候读 |
| --- | --- | --- |
| [`../RFC-v1.1.md`](../RFC-v1.1.md) | 规格书：五层架构 L0–L4、KPI、12 周计划、DoD、风险矩阵 | 想知道「本来打算做成什么样」 |
| [`RFC-DEVIATIONS.md`](RFC-DEVIATIONS.md) | RFC 与实测后的路线偏离清单（D1…D17，每条带理由与代价） | 疑惑「为什么和规格书不一样」 |
| [`OPEN-QUESTIONS.md`](OPEN-QUESTIONS.md) | 待拍板的问题与已闭环结论（Q3b 中文输入、Q3c 候选面板） | 想接手中文输入 / 输入法相关 |
| [`BLOCKERS.md`](BLOCKERS.md) | 阻塞项与需要人拍板的事（B1…） | 想知道现在卡在哪 |
| [`DEFERRED.md`](DEFERRED.md) | 明确延后的东西（为什么砍、什么时候回头看） | 好奇「这个怎么没做」 |
| [`MEMORY-BUDGET.md`](MEMORY-BUDGET.md) | 4GB/8GB 内存账本与运行模式分层 | 关心内存/想加常驻进程 |
| [`specs/IME-Q3b.md`](specs/IME-Q3b.md) | 中文输入法的多轮排查历史（结论已改写为「已解决」） | 想复现排查过程或踩同一个坑 |
| [`specs/LIQUID-CURSOR.md`](specs/LIQUID-CURSOR.md) | 液态指针设计（Phase 3 实现） | 动指针/光标 |
| [`specs/VIRGL.md`](specs/VIRGL.md) | virgl 上屏验证：GL 可用、guest 无 Vulkan ICD | 想开 GPU 加速 |
| [`spikes/browser-memory.md`](spikes/browser-memory.md) | 共享 Chromium 的空间内存账（20 context 实测） | 想调浏览器池容量 |
| [`spikes/display.md`](spikes/display.md) | 显示栈 spike：A/B/C 三条路为什么只有 pixman 通 | 想换渲染后端/合成器 |
| [`ARCH-CANDIDATES.md`](ARCH-CANDIDATES.md) | Phase 2/3 前沿开源方案候选（许可证已核） | 想引入外部组件 |
| [`SELFTEST.md`](SELFTEST.md) | 自闭环认证：从失败日志自己定位并修好的真实记录 | 想看看「AI 能自己修自己」长什么样 |
| [`BUILD-ENV.md`](BUILD-ENV.md) | 构建环境快照（WSL 发行版、Node/dsh/Rust 版本、磁盘） | 环境对不上时 |
| [`PLAN-day1-5.md`](PLAN-day1-5.md) | 最早的 Day1–5 实施计划 | 考古，了解起点 |
| [`evidence/README.md`](evidence/README.md) | 证据索引：每张图/JSON 对应哪次验收、哪轮 run、镜像 sha | 想复核任何一条结论 |
| [`evidence/summary.md`](evidence/summary.md) | 早期证据摘要（Phase 1 阶段） | 考古 |
| [`RELEASE-NOTES-v0.1.0.md`](RELEASE-NOTES-v0.1.0.md) | v0.1.0 发布说明：做了什么、三条命令、已知限制、下一步 | 想看这一版交付了什么 |

## 顶层文件

| 文件 | 一句话 |
| --- | --- |
| [`../CHANGELOG.md`](../CHANGELOG.md) | 按阶段分组的变更与数字（从 149 个提交提炼） |
| [`../LICENSE`](../LICENSE) | Apache-2.0 正文 |
| [`LICENSES.md`](LICENSES.md) | 第三方许可证逐条台账（包名/版本/license/出处/原文路径） |
| [`THIRD-PARTY.md`](THIRD-PARTY.md) | 必须随镜像一起分发的第三方声明（含 OPPO Sans） |

## 读文档的顺序建议

1. 新人：`README` → `ARCHITECTURE` → `DEVELOPMENT` → 跑一次 `demo-flow.sh`。
2. 接手某个子系统：`ARCHITECTURE` 对应章节 → `schemas/contracts.json` 查路径 → 该子系统的 `specs/*.md`。
3. 复核结论：`RUN-REPORT` 找数字 → `evidence/README.md` 找原图/JSON → `out/<run-id>/` 原件。
