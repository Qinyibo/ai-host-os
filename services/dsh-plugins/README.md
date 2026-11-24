# dsh-plugins — DeepSeek Harness (Cordis) 插件包

RFC §6：把 `dsh` 装配成单一常驻守护进程 `dsh-daemon`，插件保持**极薄胶水**。

## 状态：Phase 1 末开始（当前只有目录与职责）

| 插件 | 暴露给 Agent 的东西 | 依赖契约 |
| --- | --- | --- |
| `plugin-fuse-os/` | 极简读写工具 + 系统状态上下文（电源模式、剩余内存、活跃空间数） | `/ai/system/*`、`/ai/tasks/*` |
| `plugin-browser/` | `space_open`、`space_exec_steps`、`space_snapshot`、`space_handoff` 四个原子工具 | `/ai/browser/*` |
| `plugin-approval-gate/` | 拦 L2 高危调用，把审批卡片路由到桌面 + IM | `/ai/ui/notify`、`/ai/tasks/<id>/ctl` |
| `plugin-im-bridge/` | IM 消息 → dsh 会话输入；进度/结果 → 手机 | `/ai/system/network` |

## 约束

- 不读 dsh 私有数据结构：所有状态落在 `/ai/*` 与 `/var/lib/ai-host/`
- 镜像锁死经过验证的 dsh 版本号（RFC §6.2）；升级先过 QEMU-CI
- 插件不得直接 FUSE syscall、不得直接 CDP：只走 `/ai/*` 文件契约
- Token / Cookie 不写进仓库，运行时从 `systemd-creds` 解密
