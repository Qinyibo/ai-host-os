# desktop-shell — Active 态极简桌面 UI

RFC §2.2 / §7：轻量 HTML/WebView，进入 Ambient / Deep Idle 时**整体卸载**，不占常驻内存。

## 状态：Phase 3（未实现）

## 边界

- 只消费 `/ai/tasks/summary`、`/ai/ui/*`，不直接调用 L2
- 运行在 `ai-ui.slice`（MemoryMax 512MB）
- 进入 Ambient 必须能被 `ai-powerd` 无条件卸载；重新唤醒 < 400ms
- 不做文件管理器、应用商店、办公套件（RFC §1.2 非目标）
