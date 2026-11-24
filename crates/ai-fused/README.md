# ai-fused — `/ai/*` FUSE 能力层

RFC §4 的"神经中枢"：把硬件、任务、浏览器池、视觉状态抽象成标准文件。
**AI 只需要 `read`/`write` 就能控制整机**，不绑定任何 Agent 框架。

## 状态：Phase 1 骨架（未实现）

本目录目前只有结构与契约，**不写业务实现**（铁律：QEMU-CI 闭环先通）。

## 必须遵守

- 契约注册表：[`schemas/contracts.json`](../../schemas/contracts.json)，逐路径的读写方向与审批级别
- JSON 文件：对应 `schemas/**/*.schema.json`
- 文本文件：`schemas/text-contracts.md`
- 三级闸门：L0 只读放行、L1 记审计后放行、L2 挂起生成 `req_id` 等审批（RFC §4.3）

## 规划中的实现要点

| 文件 | 行为 |
| --- | --- |
| `system/info` | 读 `/proc`、`/sys/class/thermal`、`/sys/class/power_supply`，500ms 级缓存 |
| `tasks/summary` | 聚合内存态 + inotify 推送（合成器直读） |
| `tasks/new` | 写入 → 校验 → 分配 `task_id` → 交给 dsh-daemon |
| `browser/*` | 转发到 `ai-browserd` 的本地 unix socket，不直接碰 Chromium |
| `ui/*` | 写事件给 `ai-compositor` |
| `audit/events.jsonl` | append-only，逐行 JSON + `prev_hash` 链 |

## 验收

```bash
cargo build -p ai-fused && cargo test -p ai-fused
# QEMU 内：
cat /ai/system/info | python3 schemas/validate.py --path /ai/system/info --file /dev/stdin
```
