# ai-powerd — 电源 / DPMS / cgroup 冻结调度

RFC §3.2 / §7.1：三段式睡眠状态机执行器、合盖策略、浏览器空间冻结与 LRU 降级。

## 状态：Phase 1 骨架（未实现业务逻辑）

## 职责边界

| 输入 | 输出 |
| --- | --- |
| `/ai/system/power` 写入（L2 审批通过后） | 切换 `active / ambient / deep_idle` |
| `logind` 合盖事件 | DPMS Off + 卸载 UI 渲染，**保 Wi-Fi / FUSE / dsh / 浏览器池在线** |
| cgroup v2 `ai-browser.slice` 的 `memory.high` 压力 | 按 LRU 冻结/驱逐浏览器空间（与 `ai-browserd` 协作） |

## 不许做的事

- 不直接写 `/ai/*`（那是 `ai-fused` 的职责），只通过事件/信号协作
- 不改宿主机引导、分区、网络
- 不在 Deep Idle 切断网络：IM 心跳与 Tailscale 必须活着
