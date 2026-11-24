# Phase 2/3 前沿开源方案候选（许可证已核）

> 数据来源：GitHub API 实时核对（2026-11-25），star 数与最近 push 时间为当时值。
> 原则：免费开源、可商用优先；copyleft 只做**独立进程/独立包**随附，绝不静态链接或改源码分发。

## 一、桌面 / 合成器（Rust）

| 项目 | 许可 | 语言 | 活跃度 | 在架构里的位置 | 风险 | 结论 |
| --- | --- | --- | --- | --- | --- | --- |
| [Smithay/smithay](https://github.com/Smithay/smithay) | **MIT** | Rust | 3.4k★，2026-11-24 push | L3 合成器底座（自研 `ai-compositor` 的核心库） | 无许可负担；API 迭代快，需锁版本 | **采用**（Phase 3 首选） |
| [niri-wm/niri](https://github.com/niri-wm/niri) | **GPL-3.0** | Rust | 29.2k★，活跃 | 只做架构参考：看它怎么处理 DRM/KMS、IME、多输出 | GPL 传染，**禁止抄代码** | **仅参考** |
| [swaywm/sway](https://github.com/swaywm/sway) / [cage](https://github.com/cage-kiosk/cage) | MIT / C | C | 成熟 | 对照方案：wlroots 系极简合成器 | 技术栈是 C，与 Rust 主线不同 | 备选对照 |

**决定**：Phase 3 用 Smithay 自研最小合成器；niri 只读源码学坑（尤其 IME 与 KMS 兼容）；
若 Smithay 在 QEMU/真机掉坑超过 2 天，按 RFC 切 wlroots 裁剪。

## 二、多浏览器池

| 项目 | 许可 | 语言 | 活跃度 | 在架构里的位置 | 风险 | 结论 |
| --- | --- | --- | --- | --- | --- | --- |
| [lightpanda-io/browser](https://github.com/lightpanda-io/browser) | **AGPL-3.0** | Zig | 42.5k★，活跃 | 轻量 headless 引擎，跑批量轻任务（内存远低于 Chromium） | AGPL：**对外提供网络服务需开源相应修改**；兼容性未知 | Phase 2 spike 评估（见下） |
| [servo/servo](https://github.com/servo/servo) | **MPL-2.0** | Rust | 38.6k★，活跃 | 可嵌入引擎，文件级 copyleft，商用友好 | 成熟度不足以承载登录态/验证码 | 备选，不进 Phase 2 |
| [microsoft/playwright](https://github.com/microsoft/playwright) | **Apache-2.0** | TS | 101k★ | 控制层（也可直接用裸 CDP，更轻） | 引入较大运行时（Node） | 可选；倾向裸 CDP |
| [citrolabs/ego-lite](https://github.com/citrolabs/ego-lite) | **MIT** | JS | 24.4k★，活跃 | "把已登录浏览器状态共享给 agent、不打扰用户"，正对 RFC §5 Domain-scoped 登录态克隆 | 需验证与 Chromium Context 的隔离边界 | **Phase 2 spike 重点评估** |
| Chromium + CDP | BSD-3 | C++ | 稳定 | 兼容性标杆：SPA、登录态、验证码、文件上传 | 内存重（底座 180–240MB） | **兜底/默认** |

**双轨结论**：

1. **兼容轨**：Chromium + CDP（BSD-3）承载登录态、复杂 SPA、验证码与人工接管——这些是 Phase 2 的验收内容，不能赌新引擎。
2. **省内存轨**：Lightpanda(AGPL) 或 Servo(MPL) 跑"批量、无登录、无复杂交互"的轻任务（抓取、价格扫描）。
3. **登录态共享**：优先评估 ego-lite(MIT)，因为它正好解决"多任务共用登录态但不互相污染"。

## 三、远程访问

| 项目 | 许可 | 语言 | 活跃度 | 位置 | 风险 | 结论 |
| --- | --- | --- | --- | --- | --- | --- |
| [tailscale/tailscale](https://github.com/tailscale/tailscale) | **BSD-3** | Go | 39.5k★ | L1 网络层（P2P 组网） | 无 | 采用（个人免费额度内） |
| [juanfont/headscale](https://github.com/juanfont/headscale) | **BSD-3** | Go | 46k★ | 自建控制面（0 成本替代） | 运维成本 | 可选 |
| [rustdesk/rustdesk](https://github.com/rustdesk/rustdesk) | **AGPL-3.0** | Rust | 131k★ | 画面层远程桌面 | AGPL（同 Lightpanda） | 独立包随附 |
| [SunshineStream/Sunshine](https://github.com/SunshineStream/Sunshine) | **GPL-3.0** | C++ | 43.8k★ | 低延迟串流（配 Moonlight 客户端） | GPL（独立进程随附） | 备选 |

## 四、建议技术栈（写进架构）

```
L3 合成器   Smithay (MIT) 自研 —— niri 只读参考
L2 浏览器   双轨：Chromium+CDP (BSD) 兼容轨  +  Lightpanda(AGPL)/Servo(MPL) 省内存轨
            登录态共享：ego-lite (MIT) 优先评估
L1 远程     网络层 Tailscale / Headscale (BSD-3)
            画面层 RustDesk (AGPL) 或 Sunshine (GPL)，独立进程/独立包随附 + NOTICE 声明
```

## 五、许可证风险与合规（对应 BLOCKERS）

- **MIT / Apache-2.0 / BSD-3 / MPL-2.0**：可自由商用、可闭源分发（MPL 只要求回馈被修改的文件）。
- **AGPL-3.0（Lightpanda、RustDesk）**：若**对外提供网络服务**，必须开源相应修改；
  作为本地二进制随附、不改代码、不静态链接则不触发。
- **GPL-3.0（niri、Sunshine）**：分发二进制需提供对应源码；本项目**不修改、不静态链接**，
  以独立进程/独立包随附，并在 `NOTICE` 写明来源与许可证原文链接。
- 本项目自研部分 Apache-2.0；引入任何 copyleft 组件前必须在这里登记。

## 六、Phase 2 两个 spike（各限 1 天、有界）

### Spike A：Lightpanda(AGPL) vs Chromium headless 内存/兼容基准

| 项 | 内容 |
| --- | --- |
| 目标 | 4GB 环境下，"轻任务"能否用非 Chromium 引擎省内存 |
| 方法 | 同一 3 个站点各跑 10 次：① 登录型 SPA ② 无限滚动列表 ③ 表单提交 |
| 采集 | 进程 RSS/PSS、首屏完成时间、JS 错误数、CDP 兼容性（`Target.createBrowserContext` 是否可用） |
| 判据 | 省 ≥40% 内存且 3 个站点有 ≥2 个可用 → 纳入"省内存轨"；否则只做 research 记录，不进产品 |
| 产出 | 一页数据表 + 明确结论（采用 / 不采用 / 限定场景） |

### Spike B：ego-lite(MIT) 登录态共享可行性

| 项 | 内容 |
| --- | --- |
| 目标 | 验证"从已登录主 Profile 按域名最小投影"能否用它实现（RFC §5.1/§10.1） |
| 方法 | 准备测试账号 → 主 Profile 登录 → 申请 `main-clone` + `domain_allowlist` → 检查子 Context 是否只拿到白名单域名 Cookie |
| 采集 | 隔离性（越权域名 Cookie 是否可见）、登录态可用率、注入耗时、失败回滚 |
| 判据 | 白名单外 0 泄漏 + 登录态可用率 ≥90% → 采用；否则回落到自研 Domain-scoped Clone |
| 产出 | 一页结论 + 与自研方案的成本对比 |

## 七、Phase 3 合成器 spike（按 RFC §10.2）

先做 **Smithay 最小模板**原型（限 2 天），验证：DRM/KMS 在 Intel/AMD 核显与 QEMU 下的表现、
高分屏缩放、**中文 IME**；通过则继续叠液态鼠标与点阵看板；不通过切 wlroots 裁剪。

液态鼠标的完整规格见 [`docs/specs/LIQUID-CURSOR.md`](specs/LIQUID-CURSOR.md)，
它的三档几何来源（CDP / AT-SPI2 / 无）直接决定这个 spike 的验收范围。
