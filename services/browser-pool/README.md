# browser-pool — 共享 Chromium + CDP 多空间调度

RFC §5：**一个** Chromium 主进程 + 多 `BrowserContext`，本地 unix socket 暴露 CDP，不监听公网端口。

## 状态：Phase 2 才开工（未实现）

Phase 1 只锁契约与目录。

## 契约（只许通过 `/ai/*`，不许绕过）

| `/ai/*` | 行为 |
| --- | --- |
| `browser/pool` | 读：活跃/冻结空间数、总内存、配额、同域限流队列 |
| `browser/new_space` | 写：申请空间 → 返回 `space_id` + `lease_id`（TTL 60s 心跳续期） |
| `spaces/<id>/meta` | 读：url / title / mode / owner_task_id |
| `spaces/<id>/snapshot` | 读：紧凑文本快照（500–1500 tokens，`e1`…短 Ref） |
| `spaces/<id>/action` | 写：单轮多步指令（navigate/wait/fill/click/press/scroll/snapshot） |
| `spaces/<id>/result` | 读：最近一次执行结果 |
| `spaces/<id>/ctl` | 写：show / hide / freeze / close |

## 四态生命周期（RFC §5.2）

`Active-Visible` → `Warm-Headless` → `Frozen-Throttled`（`Page.setLifecycleState(frozen)` + `cgroup.freeze=1`）
→ `Evicted`（持久化 URL/Cookie 后销毁渲染进程）。4GB 机目标：2–4 活跃 + 10–15 冻结。

## 红线

- CDP 只走 unix socket，绝不监听 0.0.0.0
- 主 Profile 登录态按域名白名单最小投影（Domain-scoped Clone），不整体暴露
- 同域并发限流：按 eTLD+1 排队 + 随机间隔，防风控
- 所有 click/fill 落 `/ai/audit/events.jsonl`
