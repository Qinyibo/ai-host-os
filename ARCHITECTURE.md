# 架构（ARCHITECTURE）

> 这份文件回答三个问题：**机器里有哪些进程、数据怎么流动、谁有权限做什么**。
> 所有内容都能在代码里对上：进程来自 `os-image/systemd/units/`，路径来自 `schemas/contracts.json`，
> 数字来自 `docs/RUN-REPORT.md`。读不懂实现时优先看这份，而不是看代码猜。

## 一句话

一台 4GB 的机器上，**AI 干活的部分（FUSE 能力层 + 浏览器池 + 索引器）**和**人看的界面（合成器 + 桌面 + 面板）**
是两个进程组，中间只通过「标准文件读写 + 本地 socket 契约」通信；AI 的所有越权动作都卡在
`/ai/tasks/*/approve` 这一道上，而这道闸门只认人手里的 token。

## 组件图（文字版）

```text
                     ┌──────────────────────── 人看到的 ────────────────────────┐
                     │  sway（合成器，pixman 软件渲染）                          │
                     │   ├─ ai-desktop      layer-shell background：壁纸 + 4 图标│
                     │   ├─ Chromium app   420×64 胶囊 ⇄ 900×620 面板（system UI）│
                     │   └─ 应用窗口         pcmanfm / mpv / foot / ArtCraft …   │
                     └───────────────▲───────────────────────┬──────────────────┘
                                     │ sway IPC              │ HTTP(127.0.0.1:随机端口, X-Ai-Token)
                     ┌───────────────┴───────────────────────▼──────────────────┐
                     │ ai-fused（常驻，Rust）                                    │
                     │   /ai/*   只读+受控写的 FUSE 树（硬件、任务、浏览器、审计）│
                     │   /work   任务工作区 FUSE 闸门（配额/深度/TTL）           │
                     │   内嵌 HTTP：给桌面页的 /api/*（tasks/apps/panel/results）│
                     └───────▲───────────────▲────────────────▲─────────────────┘
                             │ 文件/socket    │ 字节唤醒        │ 读后端目录
        ┌────────────────────┴──┐   ┌────────┴─────────┐  ┌───┴──────────────────┐
        │ ai-browserd（常驻）    │   │ ai-workspaced    │  │ ai-remote（socket      │
        │ 共享 Chromium + CDP    │   │ （socket 激活，   │  │ 激活，:8080）          │
        │ 多空间 / 冻结 / 驱逐   │   │  空闲 60s 退出）  │  │ REST /api/v1/* + /mcp  │
        └────────────────────────┘   └──────────────────┘  └──────────────────────┘
                             ▲                                        ▲
                             │ /ai/browser/spaces/<id>/{snapshot,action,ctl}
                     ┌───────┴────────┐                    ┌──────────┴─────────┐
                     │ dsh-daemon     │                    │ 外部客户端          │
                     │ （DeepSeek     │                    │ （Windows/另一台机）│
                     │  Harness，按需）│                    └────────────────────┘
                     └────────────────┘
```

## 进程模型

| 进程 / 单元 | 是什么 | 常驻？ | 运行身份 | 谁拉起 | 备注 |
| --- | --- | --- | --- | --- | --- |
| `ai-fused` | `/ai/*` 只读+受控写 FUSE 树、`/work` 工作区闸门、桌面页的内嵌 HTTP | **常驻** | root（挂 FUSE）| `ai-fused.service`，`OOMScoreAdjust=-500` | 被 kill 时先 `/work` 后 `/ai` 顺序卸载；启动前清残留死挂载 |
| `ai-browserd` | 共享 Chromium 池：多空间、CDP、冻结/淘汰、Cookie 隔离 | **常驻**（约 70MB 空载） | `ai-shell` | `ai-browserd.service`，`Slice=ai-browser.slice`，`OOMScoreAdjust=500` | 只有 demo/真机镜像开机自启；CI 镜像按需 `systemctl start` |
| `ai-workspaced` | `/work` 元数据索引（SQLite WAL）+ `/ai/files` 查询 + 反扫盘 | **socket 激活**，空闲 60s 退出 | root | `ai-workspaced.socket`（`/run/ai-host/workspaced.sock`） | 空载内存 45MB → 0（`6002f04`） |
| `ai-workspaced-reconcile` | 夜间增量对账（只比 mtime 变化子树，单次 ≤30s） | 定时（每日 03:30） | root，`Nice=19` | `ai-workspaced-reconcile.timer` | `AI_RECONCILE_BUDGET_MS=30000` |
| `ai-desktop` | 真桌面背景层：壁纸 + 桌面图标（wlr-layer-shell background） | **常驻** | root（能读 `ui.token`） | `ai-desktop.service`，`OOMScoreAdjust=-200` | RSS 17.9MB；等 `wayland-1` 就绪才画 |
| `ai-shell-kiosk` | sway + Chromium app 窗口（胶囊/面板） | **常驻**（桌面会话） | `ai-shell`（非 root，保留 Chromium 沙箱） | `ai-shell-kiosk.service` | `ExecCondition` 看 `/etc/ai-host/kiosk.enabled`；`ConditionPathExists=/dev/dri/card0` |
| `ai-remote` | 远程控制台：REST `/api/v1/*` + MCP `/mcp` | **socket 激活**，空闲 90s 退出 | 由 socket 触发 | `ai-remote.socket`（`:8080`） | 没人连时**零进程**；配对码 5 分钟有效、失败 5 次锁定 |
| `dsh-daemon` | DeepSeek Harness 的 supervisor（Scale-to-Zero 单实例） | 按需 | root，`OOMScoreAdjust=-300` | `dsh-daemon.service` | 有任务才 fork `dsh`，闲时退出 |
| `mock-provider` | CI 专用假 LLM（Anthropic Messages 兼容，端口 8788） | 按需 | root | `mock-provider.service` | **故意不开机自启**，避免污染空载内存基线 |
| `ai-data` | 数据盘初始化：btrfs 子卷 `@state` / `@work` / `@artifacts` + qgroup | oneshot | root | `ai-data.service`（`Before=ai-fused.service`） | 没有数据盘时**不阻塞开机**，退化为单盘 rootfs |
| `ai-remote-nft` | nftables 默认 drop（放行 LAN 22/8080） | oneshot | root | `ai-remote-nft.service` | 失败只写 journal，不阻塞开机 |
| `ai-boot-health` | 开机成功后给 GRUB 标记当前 slot 正常 | oneshot | root | `ai-boot-health.service` | A/B 回滚靠它 + `boot_counter` |

**启动顺序（关键依赖链）**：`ai-data`（数据卷）→ `ai-fused`（FUSE + 内嵌 HTTP）→ `ai-shell-kiosk`（sway + 面板）
→ `ai-desktop`（等 `wayland-1`）→ `ai-browserd` / `ai-workspaced` / `ai-remote` 按需。
`ai-shell-kiosk` 起不来时，**tty1 文本控制台仍在**（这是刻意的兜底）。

## 数据流：一件事从提问到结果

```text
① 人提任务        面板「跟 AI 说」→ ai-fused /api/task/new → 写 /ai/tasks/new
                  L1（只读文件类）自动放行；L2（浏览器/写盘/shell）进 waiting 等审批
② 审批            人读 /ai/tasks/<id>/approval 拿 token → 写 /ai/tasks/<id>/approve
                  （approve 必须带 token；AI 自己写一律拒绝）
③ AI 执行         dsh 读 /ai/tasks/<id>/status，用 /ai/browser/spaces/<sid>/{snapshot,action} 操作浏览器
                  产物写 /work/<task_id>/results/*
④ 卡住/需要人    state=waiting（等你确认）或 manual（你在操作）——接管时拿 handoff_token
                  面板出「接管卡」：允许读取 / 保存位置 / 我来接管 / 交还 AI 继续
⑤ 交还           handback 必须同时带 token + tab_origin，AI 无法伪造
⑥ 完成           state=done；结果文件在 /work/<task>/results/ 下，「项目资料」页直接读
```

任务状态机（六态）：`waiting`（待批准）→ `running` → `waiting`（等你确认）/ `manual`（你在操作）/ `paused`
→ `running` → `done`；另有 `cancelled`。`manual` 态下 AI 的任何写入返回 `manual_locked`。

## 目录约定

| 路径 | 是什么 | 谁写 | 说明 |
| --- | --- | --- | --- |
| `/ai/system/*` | 硬件/电源/网络/剪贴板 | 系统 | 只读为主，`power` 是 L2（挂审批） |
| `/ai/tasks/*` | 任务：`new` 写入、`<id>/{status,log,ctl,approve,approval}` | AI 写 `new`/`ctl`，人写 `approve` | `manual` 态下 AI 的写入一律 `manual_locked` |
| `/ai/browser/*` | 浏览器池：`pool`、`new_space`、`spaces/<id>/{meta,snapshot,action,result,ctl}` | AI | 快照 500–1500 tokens，带短 Ref ID |
| `/ai/fs/*` | 配额、快照、恢复 | AI 请求 / 人批准 | `restore` 是 L2 |
| `/ai/files/*` | 索引查询（`index`/`query`/`stats`） | AI 只读 | SQLite 索引，不扫盘 |
| `/ai/audit/events.jsonl` | 只追加审计日志 | 系统 | 每行一个 JSON 事件 |
| `/work/<task_id>/` | 任务工作区（FUSE 闸门） | AI 与人 | 配额 200MB / 2000 inode；深度与命名受限；TTL 回收 |
| `/var/lib/ai-host/` | 状态目录：`work/`（后端）、`index/`（SQLite）、`browser/`、`audit/`、`dsh/` | 系统 | 数据盘存在时是 btrfs `@state`/`@work` |
| `/artifacts/<前两位>/<sha256>` | 内容寻址产物（CAS） | 系统（`promote` 接口） | 引用计数，不可变 |

## 权限边界

| 主体 | 能做什么 | 明确不能做什么 |
| --- | --- | --- |
| **AI（dsh / 任务进程）** | 读 `/ai/*`、写自己的任务状态、操作浏览器空间、往 `/work/<自己的 task_id>/` 写 | **不能自批**（`approve` 需要人手 token）、不能读 `handoff_token`、不能跨任务写、不能自己复制/恢复快照 |
| **人（桌面用户）** | 审批、接管、交还、暂停、完成；通过面板看结果 | 不直接改 AI 的中间态（走 UI 动作） |
| **桌面 UI（Chromium，`ai-shell`）** | 读 `/api/*`（带 `X-Ai-Token`）、改面板几何（`ai-panel.sh`） | 拿不到 handoff token；token 不进 URL/历史/referrer |
| **外部客户端（MCP/REST）** | 带长期 token 就能 `exec` / `screenshot` / `logs`；无 token 一律 401 | 没有 token 什么都不能做；token 可撤销 |

**为什么 AI 不能自批**：`/ai/tasks/<id>/approve` 的要求是「人带 token 执行」，token 只出现在
`/ai/tasks/<id>/approval` 这份**给人看**的回执里，`ai-fused` 的 HTTP 层明确不把 handoff token 下发给页面
（`crates/ai-fused/src/main.rs` 里 `handoff token 只在服务端读取 state.json，不暴露给页面`）。
即使 AI 能写 FUSE，它拿不到那道闸门的钥匙。

## 踩过的坑（都写进代码注释了，这里汇总）

| 现象 | 真因 | 修法 |
| --- | --- | --- |
| pcmanfm 输 `/work` 报 `The specified directory '/work' is not valid` | `/work` 一直是 FUSE 挂载点，但没开 `allow_other`；挂载者是 root，桌面以 `ai-shell` 运行 → `EACCES`（**不是目录不存在**） | `MountOption::AllowOther` + `/etc/fuse.conf` 的 `user_allow_other` + `tmpfiles.d` 保证挂载点存在（`04d3105`） |
| 自动化点击「远距离点不中」/胶囊点不开 | Q35 的 PS/2 鼠标被内核当 VMMouse，QEMU 切**绝对模式**后 `rel` 事件被静默丢弃，指针一直停在 `(100,100)` | 改用 `abs` 事件（0..32767 线性映射）；镜像里按设备名关加速，真机鼠标不受影响（`04d3105`） |
| 交付截图正文整片发白、文字几乎读不出来 | `.capsule` 的 `display:flex` 压掉了 `[hidden]`，92% 白纱一直铺在面板上；`.ambient`/`.screen` 是同一类坑 | `.capsule[hidden]{display:none!important}` + 「胶囊遮罩采样 0/20」断言（`2bcba94`） |
| 页面全 401、六幕第一幕停在静态看板 | 首屏 token 占位符被变量名替换污染，页面拿不到真 token | 占位符统一 `__AI_TOKEN_VALUE__`，只在首屏注入 `window.__AI_TOKEN__` 后搬进 sessionStorage（`f02edf8`） |
| 上一轮死了，下一轮拿不到锁 | `flock` 的 fd 被子进程继承，父进程死了锁还在 | 目录锁改成由 demo-flow 自己持有并随进程退出释放（`f02edf8` 起） |
| 双击 `运行系统.cmd` 只看到文字控制台 | `-device virtio-vga` 让 guest 的 DRM 是 `/dev/dri/card1`，而 kiosk 单元条件是 `ConditionPathExists=/dev/dri/card0`，桌面单元被整体跳过 | `run-local.sh` 改成 `-vga none -device virtio-gpu-pci`（和 demo-flow 一致）（`23686a7`） |

## 部署形态

- **镜像**：8.0GB 表观 / 3.5GB 实占，GPT + ESP(`vfat`) + root(`ext4`)，GRUB A/B 双槽 + `boot_counter` 回滚。
- **CI**：QEMU/KVM，`-m 4096`，一条命令 `tools/qemu-ci/demo-flow.sh` 跑完六幕（332 秒，exit 0）。
- **真机**：同一份镜像写 U 盘/UEFI 启动；数据盘（第二块盘）自动建 btrfs 子卷，没有数据盘也能开机（单盘退化）。
