# 延后清单（DEFERRED）

> 用户明确：测试太多、先保节奏。**主线只跑四条**：开机进桌面、六幕 demo（`demo-flow.sh`）、
> 契约 `--selftest/--negative`（仅改契约时）、`oom_score_adj` 断言。下面全部推后，不许现在做。
> 本表 2026-11-26 晚与现状对齐过（Phase 2 结束、进入交付物收尾）。

## 已不再延后（本轮做完，留档）

| 项 | 状态 | 证据 |
| --- | --- | --- |
| 真桌面（壁纸 + 桌面图标，layer-shell 背景层） | ✅ 做完 | `crates/ai-desktop/`、`docs/evidence/desktop/` |
| 应用窗口浮动 + 平铺保留（`Super+t`） | ✅ 做完 | `os-image/bin/ai-shell-kiosk.sh`、`docs/evidence/desktop/02-three-apps.png` |
| AI 胶囊 / 面板（真窗口 420×64 ↔ 900×620） | ✅ 做完 | `os-image/bin/ai-panel.sh`、`out/demo-*/01-panel-collapse.json` |
| 多窗口 / 点阵看板 | ✅ 真桌面替代了「页面内绝对定位」那套 | 看板仍在 `.board-on`（30 分钟待机态），见 `docs/specs/DESKTOP-UI.md` |
| 远程接入（原 Tailscale 方案） | ✅ 换成 `/api/v1/*` + MCP，无需组网 | `os-image/lib/ai-remote.py`、`docs/evidence/remote/` |

## 仍然延后

| 项 | 为什么推后 | 什么时候做 |
| --- | --- | --- |
| 帧流演示（`S` 键把业务空间画面切进面板 canvas） | 本机上帧流拿不到画面（canvas 全黑 distinct=9），代码留着由 `DEMO_FRAME_ACT=1` 打开 | 真机 GPU 或换捕获通道后 |
| 重站点 5×6 tab 内存矩阵 | 4GB 主线只要「2 重站点 + 1 个 dsh 任务」，矩阵是 16GB 机型的事 | demo 收尾之后 |
| 12 空间隔离/出口/指纹验证 | 12 店是 16GB 场景；代码已做（`cross_leaks=0` 验过一次） | 16GB 机型阶段 |
| headless vs headed 四组内存测量 | 有头常驻形态已确定 | 16GB 机型阶段 |
| 模式升级迁移实测 | 规格已改为「事前判定 + 撞墙弃空间」 | 真机联调 |
| 机型分级表 | 需要上面的重站点数字 | 重站点数字出来后 |
| IME（fcitx5 拼音） | 见 `docs/OPEN-QUESTIONS.md` Q3b：协议激活差最后一层 | Phase 3 第一件事 |
| 远程访问 Tailscale | MCP/REST 已覆盖 AI 接入，Tailscale 只在「跨网段」时才需要 | 真机阶段 |
| soak 精细分析（斜率/拆解/journal 原文） | 只留一句话结论 | soak 结束后一次性补 |
| SMS OTP 通道（adb + ai-phoned） | 无手机、adb 未进镜像；demo 走人接管 | 手机到位后 |
| 鼠标绝对定位（QEMU 缺 usb-tablet 时的相对指针） | 只影响 CI 点图标的脚本，真机 libinput 正常 | 真机联调时移除 |
