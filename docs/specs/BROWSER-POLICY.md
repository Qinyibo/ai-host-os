# 浏览器策略（BROWSER-POLICY）

> 落地实现：`services/browser-pool/ai-browserd.mjs`（`decideMode` / 风险清单）、
> `services/browser-pool/pacing.mjs`（行为节奏）。审计：`/var/lib/ai-host/audit/events.jsonl`。

## 1. 模式：事前判定，默认 headed

**判定必须在第一次请求之前完成。** 撞到验证码之后再换有头已经晚了：站点在这之前
就给这个指纹打过标，任何后续操作都带着标签。所以：

| 场景 | 模式 | mode_reason |
|---|---|---|
| 只读、无登录、单步（单页抓取 / 列表页读取 / GET 信息收集） | `headless` | `readonly_batch` |
| 需要登录态（`profile=main-clone` 或带域名白名单） | `headed` | `login_required` |
| 用户勾了「让我看着」 | `headed` | `user_watching` |
| 域名在风险清单里 | `headed` | `risk_list` |
| 其余（默认，含填表/多步/提交/支付） | `headed` | `default_headed` |

契约：`/ai/browser/new_space` 接受 `mode: headless|headed|auto`（默认 `auto`，即按上表），
显式给 `mode` 时 `mode_reason=explicit`。`pool.json` 与每空间 `meta.json` 都带
`mode` + `mode_reason`。

**不做运行中降级**（headed → headless 会破坏会话状态）。任务结束后空间驱逐，
下次按当时的策略重新分配。

## 2. 风险清单

- 文件：`/var/lib/ai-host/browser/risk-domains.txt`（guest 内，人工可编辑）
- 每行一个域名，`#` 后为注释；每次 `challenge_detected` **自动追加**该域名并写审计
  `risk_list.added{domain,reason}`
- 清单里的域名下次一律 `headed`（`mode_reason=risk_list`）

## 3. 撞墙后的处理：转人工，绝不就地升级

- `challenge_detected` → 浏览器任务自己发 `request_handoff` → 任务 `waiting`
- 被标记的空间**不再复用**；若用户要求重试，**丢弃该空间，新开一个 headed 空间**
  （干净指纹 + 干净 session），登录态按域重新投影一次
- 绝不把被标记空间的 cookie/storage 同步回主 profile（单向投影，见 §5）

## 4. 行为节奏（有头也要像人）

- 点击 / 输入 / 滚动之间：**200–1200ms 随机抖动**（`humanPause()`）
- 滚动分步：每步 200–400px，步间抖动（`scrollSteps()`）
- 每页至少一次真实等待（网络静默 / load 完成），不用固定 sleep（`settle()`）
- 同域并发 ≤ 3（浏览器池已有排队与 `space.rejected{reason=domain_limit}`）

## 5. 隔离与出口

- 空间按域隔离；cookie 只做**单向投影**（主 profile → 空间），空间内写入不回灌主 profile
- 出网默认只允许 HTTP(S)；可疑重定向/下载要人批
- 审计：每次导航记 `tab_origin`、是否触发挑战、是否有人接管

## 6. 反检测边界

- 做：`--disable-blink-features=AutomationControlled`（`navigator.webdriver=false`）、
  UA 不带 `HeadlessChrome`、后台 tab 不节流、像真人一样慢
- 不做：canvas/WebGL 指纹伪造、字体/时区注入等激进伪造（伪造成本高，被识破更可疑）

## 7. 安全基线（非协商，出现即 FAIL）

1. **沙箱必须开**：`--no-sandbox` 出现在任何 Chromium 进程参数里即 FAIL
   （非 root 的 `ai-shell` 用户运行，userns 沙箱可用）
2. **默认 headed**：headless 仅用于「只读、无登录、单步」
3. **被标记空间绝不同步回主 profile**（撞墙即弃，不进主 jar）
4. **cookie 单向投影，零泄漏**（主 profile → 空间，空间写入不回流；已有断言）
5. **风险清单命中即 headed**（`risk-domains.txt`，人工可编辑 + 撞墙自动追加）
6. **行为节奏随机化**：点击/输入/滚动间 200–1200ms 抖动
7. **全审计**：每次导航、取码、接管都写 `/var/lib/ai-host/audit/events.jsonl`

## 8. 多账号（十几个店铺同时在线）

> 详细设计（profile 数据模型、出口 fail-closed、T1/T2 拓扑、容量外推、实验计划）见
> [`MULTI-ACCOUNT.md`](MULTI-ACCOUNT.md)。本节只保留策略条目，两份冲突时以设计稿为准。

前提是三条隔离，缺一条就会被平台判定关联账号：

| 隔离 | 实现 | 可验证证据 |
|---|---|---|
| 登录态 | 一店一空间一 `BrowserContext`，cookie/storage 完全独立 | 12 空间交叉断言：A 的 cookie 在 B/C… 里为 0 |
| 出口 | 每空间 `egress_id`（v1 只做接口与审计；实际出口由代理栈提供） | `pool.json` 每空间 `egress_id` 不同 |
| 指纹 | 每空间独立 UA/语言/时区/屏幕尺寸，由 `space_id` 确定性派生 | 空间 `meta.json` 的 `fingerprint` 两两不同 |

**限流单位是空间，不是域名**：同域 12 个账号各按自己的节奏（默认 1 req/2s，
`SPACE_MIN_INTERVAL_MS`）排队；域名级上限只保留给「无账号的公开抓取」。

**pin（钉住）**：店铺空间 `pin=true` 后永不 LRU 驱逐；`evict` 会被拒
（`space.denied{reason=pinned}`），要驱逐必须先 `unpin` 或 `force`。

**内存**：12 个店**不能都常驻渲染**。重站点单 tab 常驻 100–300MB，4GB 机器
注定爆。正确做法是「3–4 个钉住常驻 + 其余驱逐 + 按需重建（3–15s）」；
新消息/新订单靠低频轮询（5–10 分钟一次 headless 轻请求），不靠常驻渲染。

**风险边界**：平台判定关联看 IP、设备、行为、支付、手机号等多因素。
我们只能把「登录态、出口、指纹」三样做扎实，**不能保证 100% 不被关联**。

## 9. 4GB 内存策略（2026-11-26）

- **水位阀**：guest `used > 70%` → 驱逐最久未用的**非钉住**空间（先存 storageState），
  审计 `space.evicted{reason=watermark,used_pct}`
- **OOM 保护**：`ai-fused`/`dsh-daemon` 的 `oom_score_adj` 为负（先不杀）；
  `ai-browserd`/`ai-shell-kiosk` 为正（先杀）。真到 OOM 那一刻，死的是网页而不是 AI 任务
- **屏幕规则**：屏幕上只允许桌面 shell 一个窗口；业务空间通过 CDP 帧流
  （jpeg q60 ≈4fps）画进 shell 的 `<canvas>`，点击按缩放比转发回该空间。
  业务 Chromium 永不映射到显示
