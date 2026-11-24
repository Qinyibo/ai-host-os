# ai-compositor — 极简 Wayland 合成器

RFC §7：Active 态极简桌面 + 液态鼠标；Ambient 态 1–2 FPS 点阵看板；Deep Idle 态 DPMS 熄屏。

## 状态：Phase 3 才开工（未实现）

Phase 1 只锁接口，不写渲染代码。

## 规划文件（RFC §2.2）

| 文件 | 作用 |
| --- | --- |
| `liquid_cursor.glsl` | 二阶弹簧阻尼 + SDF 拉伸 + Metaball `smin`，颜色订阅 `/ai/ui/cursor_state` |
| `dotmatrix_ui.rs` | 5x7/8x8 点阵字库看板，inotify 监听 `/ai/tasks/summary`，事件驱动重绘 |
| `power_fsm.rs` | Active ⇄ Ambient ⇄ Deep Idle 三段式状态机 + `logind` 合盖接管 |

## 硬约束

- 只读 `/ai/tasks/summary`、`/ai/ui/*`，不反向依赖 L2 内部实现
- Ambient 态 GPU < 2%（1–2 FPS，事件重绘），否则 KPI 不达标
- 合盖不断网：`HandleLidSwitch=ignore` 已在 `os-image/systemd/logind.conf.d/ai-host.conf`
- 中文 IME 与高分屏缩放属深水区，按 RFC 先稳基础窗口再叠视觉

## 选型待定（RFC §10.2）

先 Smithay 最小模板 2 天原型；DRM/IME 坑多则切 wlroots 裁剪。**这条需要用户拍板，暂不自作主张。**
