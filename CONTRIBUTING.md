# 参与贡献（CONTRIBUTING）

> 这个仓库有一条硬规矩：**每个改动都要有可复现的证据**。代码能跑不算完，能拿命令和数字复核才算完。
> 先读 [`README.md`](README.md) → [`ARCHITECTURE.md`](ARCHITECTURE.md) → [`DEVELOPMENT.md`](DEVELOPMENT.md)，
> 三份加起来 15 分钟，能省掉后面几个小时的猜。

## 1. 环境

- 只在 WSL 发行版 **`ai-host-build`**（Ubuntu 24.04）里构建与验证。仓库在 `/mnt/d/AI-Host-OS`，
  大产物在 `/srv/ai-host-os/`（镜像、缓存、日志、VM 状态）。
- 依赖一次装齐：`bash tools/qemu-ci/install-deps.sh`（幂等，可重复跑）。
- 需要 `/dev/kvm`；没有 KVM 会退化为软件模拟，六幕慢到不可用。
- **不要**用别的发行版跑构建，也不要 `wsl --unregister/--terminate/--mount`，不要动宿主上其他 WSL 的磁盘文件。

## 2. 工作方式

1. **一个里程碑只做一件**，做完提交；别同时开两条线（尤其是别并发跑 `demo-flow.sh`，两轮会互相覆盖证据）。
2. **契约先行**：任何新增/修改的 `/ai/*` 路径，先改
   [`schemas/contracts.json`](schemas/contracts.json) 与对应 JSON Schema，再写实现。
   `python3 schemas/validate.py --selftest` 必须 42 项全过。
3. **小步提交**：一次提交只做一件独立可构建的事，提交信息写清结果与数字。
4. **不留垃圾**：`out/` 不进库；临时脚本要么删掉，要么进 `tools/`。

## 3. 提交信息

格式：`<类型>(<范围>): <一句话结果>`，中文摘要，正文写清数字与证据路径。

| 类型 | 用在 |
| --- | --- |
| `feat` | 新能力 |
| `fix` | 修 bug（正文写清「现象 / 真因 / 修法」） |
| `docs` | 文档 |
| `test` | 只动测试/验收脚本或证据 |
| `chore` | 构建、依赖、清理 |
| `evidence` | 只更新证据（截图/JSON） |

示例（真实提交）：`fix(image): 把这一轮 UI/桌面/工作区修复烘进 demo 镜像（v14 重建）`。

## 4. 证据要求（最重要）

每个交付在 PR 描述里给出三样：

1. **命令**：别人照抄能跑（含环境变量、端口、是否需要先起 VM）。
2. **真实输出/数字**：不要「应该」「大概」；贴关键几行或 `docs/RUN-REPORT.md` 的对应行。
3. **产物路径**：截图/JSON 放 `docs/evidence/<组>/`，并在 [`docs/evidence/README.md`](docs/evidence/README.md) 登记一行。

判据口径（全仓统一，别自己发明）：

- 状态变化一律用**语义断言**证明（CDP 读真实 DOM、sway 树、`/api` 返回）。
- 像素只用于「是不是同一帧」：空白判 `distinct<=2 或 主色>95%`；相邻幕闸门按 bbox 分三级
  （整屏 >50000 / 容器内 >5000 / 其它 >20000），实现在 `tools/qemu-ci/pixel-stats.py`。
- **禁止**用叠色层、加遮罩、拉阈值把指标刷到达标。

## 5. 提交前自检

```bash
python3 schemas/validate.py --selftest     # 契约 42 项
python3 tools/ci/check-links.py            # 文档相对链接 0 断链
bash tools/qemu-ci/hot.sh                  # L1 冒烟（≤90 秒，改了脚本/服务时跑）
bash tools/qemu-ci/demo-flow.sh            # L2 端到端（约 5.5 分钟，发版/镜像相关改动时跑）
git status --short                         # 树要干净
```

只改 UI 时可以不重建镜像（<几秒一轮），命令见 [`DEVELOPMENT.md`](DEVELOPMENT.md) 第 3 节。

## 6. 硬性禁止

1. **不把密钥、Token、Cookie、配对码写进仓库**（证据里的 token 一律脱敏）。
2. 不引入付费 API / 商业组件 / 闭源许可证工具。
3. 不为了实现而绕过契约（`schemas/` 是冻结层）。
4. 不在超过 5 分钟的长任务里不汇报（对 AI Agent 的要求，见 `ARCHITECTURE.md` 的工作流）。
5. 不为「让图好看」裁剪画面或跳过失败步骤——宁可交「7 步过、第 6 步黑屏」的真实记录。

## 7. 怎么提问题 / 提 PR

- **Bug**：用 `.github/ISSUE_TEMPLATE/bug_report.md`，附 `run-id`、镜像 sha256、命令与日志路径。
- **需求**：用 `.github/ISSUE_TEMPLATE/feature_request.md`，说明「想解决什么」而不是「加什么按钮」。
- **PR**：按 `.github/PULL_REQUEST_TEMPLATE.md` 填；**没填证据的 PR 会被要求补齐**。

## 8. 许可证

贡献即视为同意以本仓库的 **Apache-2.0** 授权你的贡献；
新增第三方代码/资源必须同时更新 [`docs/LICENSES.md`](docs/LICENSES.md) 与 [`docs/THIRD-PARTY.md`](docs/THIRD-PARTY.md)。
