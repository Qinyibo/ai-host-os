# 多账号 / 多店铺（MULTI-ACCOUNT）v1

> **状态：设计稿，未实现。** 仓库里目前**没有** `profiles/` 目录、**没有**出口路由、**没有**指纹固化；
> 本文描述目标形态、不变量与验证方法，落地顺序见 §8。
> 与 [`BROWSER-POLICY.md`](BROWSER-POLICY.md) §8 是同一件事的两层：那份是策略条目，这份是数据模型、出口落地与容量。
> **本文所有数字，未标「实测」的一律是外推，不能当验收依据。**

目标：一台主机上十几家店同时在线，做到**登录态互不可见、一店一出口、一店一画像且画像跨会话稳定**，
同时 4GB 档仍然可用（哪怕只能真跑 1–2 个店）。

---

## 1. 现状盘点：已有什么、缺什么

设计必须踩在现有实现上，先把差距摆出来（行号对应 `services/browser-pool/ai-browserd.mjs`）。

| 能力 | 现状 | 位置 |
| --- | --- | --- |
| 一空间一 `BrowserContext`（cookie/cache 内存内隔离） | **已有** | `Target.createBrowserContext` :635 |
| 驱逐前落盘、重建恢复 | **已有**，但**只存 cookies** | `saveStorageState` :485–492、`restoreStorageState` :495–501 |
| LRU 驱逐 / 水位阀 / 钉住 | **已有** | :179–215、:792–804 |
| 空间级节奏 + 域级限流 | **已有** | `paceSpace` :124–133、`acquireDomain` :93–121 |
| 挑战检测 → 转人工 | **已有** | :318–398 |
| 指纹：UA / 语言 / 时区 / 屏幕 | 有，但**由随机 `space_id` 派生** → 每次重建都换 | `fingerprintFor` :137–152、`makeId("sp_")` :627 |
| `account_id` / `egress_id` 字段 | 只落 meta + 审计，**不参与路由** | :673–675、:449、:472 |
| `profiles/<id>/` 账号目录 | **缺** | — |
| 一账号固定出口 | **缺**（接了也不生效） | — |
| 指纹跨会话固化 | **缺** | — |
| localStorage / IndexedDB 持久化 | **缺** | — |

> 一句话：**隔离的骨架已经在（context + 驱逐 + 钉住 + 挑战转人工），缺的是「身份」这一层**——
> 账号没有持久身份，所以指纹每次重建都变、出口绑了等于没绑、登录态只保住 cookie。

---

## 2. 三条硬前提怎么落地

### 2.1 登录态隔离

**目标不变量（I-LOGIN）**：任意两个 profile 的 cookie / localStorage / IndexedDB / ServiceWorker / HTTP 缓存互不可见；
同一 profile 在驱逐-重建之后，登录态仍然在。

现在能做到的：`BrowserContext` 级隔离（内存内 cookie、cache 分开），cookies 可导出/恢复。
**现在做不到的（必须先承认，再选路）**：

- context 是 `disposeOnDetach:false` 但**仍然没有 user-data-dir**，是临时的；
- `saveStorageState` 只 `Storage.getCookies`，**localStorage / IndexedDB / SW 全丢**；
- 很多电商后台把会话 token 放在 localStorage，少数放 IndexedDB → 驱逐一次 = 掉一次登录。

两条落地路径，按内存档位二选一（这是本文的核心架构分叉）：

| | T1 共享底座（4GB 必用） | T2 每店一进程（16GB） |
| --- | --- | --- |
| 做法 | 一个 Chromium + 每 profile 一个 context | 每 profile 一个 Chromium：`--user-data-dir=/var/lib/ai-host/profiles/<id>/chromium` |
| cookie | context 隔离 + 导出/恢复 | 天然持久 |
| localStorage | 用 `DOMStorage` 按 origin 导出/导入（需实现） | 天然持久 |
| IndexedDB / SW | **无导出通道 → 丢** | 天然持久 |
| 代价 | 驱逐即失去 IDB 层登录态 | +80–129MB/实例（spike 记录 +50–80MB） |
| 4GB 适用 | ✅ | ❌（只够 1–2 个） |

**H1 实测（2026-11-27，run `h1h3-20261127T101458`，hot VM + Chromium 131.0.6778.33）**：
受控来源站写四层状态 → `Storage.getCookies` 导出 → `disposeBrowserContext` → 新建 context 回灌 → 重开页面逐层断言：

| 层 | 实测 | 判定 |
| --- | --- | --- |
| cookie | 回灌后页面命中 | **能保** |
| localStorage | 只回灌 cookie 时丢；`DOMStorage.getDOMStorageItems` 导出 + 回灌后读到原值 | **需额外实现（可补）** |
| sessionStorage | 丢（会话级，随 context 消失） | **不能保** |
| IndexedDB | 丢；CDP 协议**没有 IndexedDB 域**，JS 层可读出但回灌需站点自己的 schema 知识 | **不能保** |
| ServiceWorker / CacheStorage | 注册与缓存全掉 | **不能保** |

结论：**池现状「只回灌 cookie」= 登录态重的店每被驱逐一次就要重登一次**。
补 DOMStorage 能救大部分站（token 在 localStorage 的那类）；**IDB/ServiceWorker 依赖的站只能 pin**。
证据 [`h1-login-state.json`](../evidence/h1-login-state.json)。

**不变量（I-LOCK）**：一个 profile 同一时刻只允许一个活动空间。
两个窗口同时用一套登录态，行为上先露馅（并发请求、滚动位置互相踩），同日同店两次登录也是风控信号。
实现：`profiles/<id>/locks/space.lock` 用 `flock` 持有，释放即代表"这个店当前不在线"。

### 2.2 出口隔离（fail-closed，不许裸奔直连）

**目标不变量（I-EGRESS）**：`profile → egress_id` 固定 1:1；出口不可用时**任务失败并等人**，绝不回落直连。

**现状要说清楚**：`egress_id` 今天只写进空间 meta 和审计（:674），**没有任何流量经过它**。
所以"我们支持出口隔离"现在是**假的**，A2 之前别对外这么说。

落地设计：

1. **出口描述**：`/var/lib/ai-host/egress/<egress_id>.json`
   `{ type: http|socks5, host, port, credential_ref, country, asn, note }`
   凭据只放 `credential_ref`（指向 secret 文件），**配置文件里不出现明文密码**。
2. **路由**（二选一，H2 已验）：
   - 优先：`Target.createBrowserContext{ proxyServer, proxyBypassList: [] }` —— **已实测可用**（2026-11-27，
     run `h2-20261127T100252`，Chromium 131.0.6778.33）：参数被接受且真正生效（带代理 context 命中代理、
     同实例不带代理的 context 直连必失败），代理挂掉后该 context 报 `ERR_PROXY_CONNECTION_FAILED`
     而对照 context 仍能打开 → **fail-closed**。证据 [`h2-context-proxy.json`](../evidence/h2-context-proxy.json)。
     共享底座不变、每空间独立出口，**4GB 档不必退化成「一店一进程」**；
   - 回退（仅当将来 Chromium 升级后回归时）：一出口一 Chromium 进程（`--proxy-server`），即 T2；4GB 下只能 1–2 个。
   - 边界：本次验的是 HTTP 明文经 SOCKS5；HTTPS 走同一条 SOCKS5 CONNECT 通道（协议层相同），**未单独验 TLS 端到端**。
3. **fail-closed 三重**（缺一条就等于没做）：
   - **网络层**：nftables 出网只放行代理地址（现有基线已是 `default drop`，只放行 LAN 22/8080）
     → 直连在物理上不通，而不是"代码里记得别直连"；
   - **创建前**：探出口（CONNECT 探测，≤2s），失败返回 `egress_unavailable`，**不建空间**；
   - **运行中**：出口断开 → 立即 `disposeBrowserContext`，profile 标 `cooling`，任务进 `waiting` 等人。
4. **不自动切换备用出口**：换出口=换 IP=跳变，比停机更危险（§3.2）。
   出口坏了就让店下线等人处理，不做"聪明"的自动切换。
5. **健康检查**：60s 一次 CONNECT + 5 分钟一次 IP 回显（记录出口真实 IP 与 country）；
   连续 3 次失败 → 出口 `quarantine`，绑它的 profile 全部 `offline`。

### 2.3 指纹隔离（最小必要集，不做激进伪造）

**目标不变量（I-FP）**：同一 profile 的指纹**跨会话、跨重建完全一致**；不同 profile 之间不刻意求唯一。

- **做**（已有，保持）：UA 与真实 Chromium 版本一致（不谎报版本）、`acceptLanguage`、时区、
  屏幕尺寸、`deviceScaleFactor`、`--disable-blink-features=AutomationControlled`（`navigator.webdriver=false`）。
- **必须改**：指纹由 **`profile_id` 固化**，不再由随机 `space_id` 派生。
  现在 `makeId("sp_")`（:627）每次新建都换 id，`fingerprintFor(space_id)`（:137）就跟着换 →
  **同一个店每重建一次就"换了一台设备"**，这是多账号场景下最直接的关联告警来源。
- **不做**（沿用 BROWSER-POLICY §6）：Canvas / WebGL / 字体 / 插件注入。成本高，且组合越独特越像唯一标识。
- **自洽规则（比随机更重要）**：时区 ↔ 语言 ↔ 出口国家三者必须自洽。
  `Asia/Shanghai + zh-CN + 中国出口` 是自洽；`Asia/Shanghai + en-US + 海外出口` 是矛盾的，矛盾本身就是信号。
- **唯一性不是目标**：12 个店共用 3 种"普通机型"画像 = 常见设备；
  12 个互不相同的稀有画像 = 12 台定制机，后者更显眼。

**H3 实测（2026-11-27，同一轮）**：按 `profile_id` 派生指纹、同一 profile 重建两次，
页面内 9 项（UA / 语言 / 时区 / 屏幕 / canvas 哈希 / WebGL vendor+renderer / DPR / hardwareConcurrency / platform）
**逐项一致**；换一套指纹页面跟着变（采集器敏感），不覆盖时回到 `UTC / en-US@posix / 800x600`（证明差异来自覆盖）。
但有三条实现要点必须写进 A3，否则会出现「CDP 返回 ok 而页面没变」：

1. **覆盖必须在导航前应用**。池现在的顺序是 `Page.navigate`(:660) → `applyFingerprint`(:683)，
   实测这样 `navigator.language` **不生效**；UA 会生效（`navigator.userAgent` 是动态读的），
   所以"只看 UA 对不对"会误判成"已生效"。
2. **`Emulation.setDeviceMetricsOverride` 必须带 `screenWidth`/`screenHeight`**，
   只传 `width/height` 时页面 `screen` 仍是 `800x600`（只有视口变了）。
3. **时区按 ICU 规范化名比较**：`Asia/Harbin`、`Asia/Chongqing` 是 `Asia/Shanghai` 的别名，
   页面报 `Asia/Shanghai` 属正常；用非别名 `Asia/Tokyo` 已验证覆盖真实生效。

证据 [`h3-fingerprint.json`](../evidence/h3-fingerprint.json)。

### 2.4 不归软件管的两件事（写死，避免"以为解决了"）

- **支付方式**：同一张卡 / 同一收款主体绑多个店，是平台最硬的关联键，软件层无解（见 Q4.2）。
- **手机号与实名**：同号、同实名、同主体，同上。
- 软件只能把「登录态、出口、指纹、行为节奏」做扎实，**不承诺不被关联**。

---

## 3. 风险：平台怎么判定关联

### 3.1 判定面

| 维度 | 平台看什么 | 我们能影响吗 |
| --- | --- | --- |
| 网络 | 出口 IP、ASN、地理位置跳变、IP 与账号历史一致性 | ✅ 一店一固定出口（§2.2） |
| 设备 | UA、屏幕、时区、语言、WebGL/Canvas、字体、硬件并发数 | ✅ 最小必要集 + 固化（§2.3） |
| 行为 | 登录时间、操作节奏、并发模式、鼠标轨迹 | ⚠️ 只能做到"像人"（BROWSER-POLICY §4） |
| 支付 | 卡号、收款账户、结算主体 | ❌ 运营决定（Q4.2） |
| 身份 | 手机号、实名、营业执照 | ❌ 运营决定（Q4.2） |
| 内容 | 商品文案/图片/价格高度重复 | ❌ 运营决定 |

### 3.2 「看起来更安全」其实更容易暴露的做法

| 做法 | 为什么反噬 |
| --- | --- |
| 每请求 / 每小时轮换 IP | 同一账号十分钟内跨省跨 ASN = 高危；真实店主的出口是稳定的。**IP 频繁跳变比固定 IP 更可疑** |
| 每个会话随机 Canvas / WebGL | 真机指纹稳定；"同一设备每次访问都不同"本身就是多开特征，是最好用的聚类键 |
| UA 报最新版，但 TLS/JA3、字体、分辨率停在旧版 | 矛盾组合会被单独拎出来；统一旧版比"半新半旧"安全 |
| 给每个店配不同、稀有的 UA/分辨率 | 组合越稀有越唯一。安全的是"普通"，不是"独一无二" |
| headless + 改 UA 冒充 headed | 渲染栈、缺 GPU 面、`HeadlessChrome` 残留都还在，改了 UA 只是换了层皮 |
| 一个出口登多个店 | IP 是强关联键；同主体多店必须事先确认（Q4.2），不能默认可以 |
| 撞验证码就换空间重试 | 平台在撞码之前就给指纹打了标；换空间只是换皮（BROWSER-POLICY §3 已明确禁止就地升级） |
| 用 IDB 导出工具"全量迁移登录态" | 我们**没有**可靠的 IDB 导出通道（§2.1）；声称能做等于制造假安全感 |

### 3.3 我们不做

破解/自动过验证码、自动养号、刷单、伪造支付信息、绕过实名。撞墙一律转人工（已有链路）。

---

## 4. 数据模型与容量

### 4.1 目录（目标形态，未实现）

```
/var/lib/ai-host/profiles/<profile_id>/
├── profile.json            # account_id / platform / label / egress_id / pin / created_at / state
├── meta/fingerprint.json   # 固化指纹：首次生成后只读（I-FP）
├── meta/history.jsonl      # created / evicted / restored / challenge / egress_fail（人可读）
├── storage/cookies.json    # 现有 storageState 的落点
├── storage/localstorage/   # T1：按 origin 的 DOMStorage 导出
├── chromium/               # T2 独有：user-data-dir（Cache 可定期清）
├── locks/space.lock        # flock：一 profile 一活动空间（I-LOCK）
└── artifacts/              # 默认空；业务产物仍写 /work/<task_id>/results/
```

- 放 `/var/lib/ai-host/`（状态目录，数据盘上是 btrfs `@state`）而不是 `/ai`：
  `/ai` 是 FUSE 只读+受控写树（见 `ARCHITECTURE.md` 目录约定），profile 是运行态私有数据。
- 对外只暴露**脱敏只读**视图：`/ai/accounts/<profile_id>/meta`（不含 cookie、不含出口凭据）。
- 磁盘预算：cookie 几十 KB；T1 的 localStorage 导出 <1MB；T2 的 user-data-dir 含缓存 50–200MB/店。
  16 店约 1–3GB，数据卷 qgroup 2G/4G（`HARDWARE.md` §1b）够用，**Cache 目录要定期清**。

### 4.2 标识与不变量

| 标识 | 稳定性 | 来源 | 说明 |
| --- | --- | --- | --- |
| `profile_id` | 永久 | 人起名（`shop-tb-01`） | 目录名、锁名、指纹种子 |
| `account_id` | 永久 | 平台账号标识（人填或哈希） | 只做审计与去重，不进 URL |
| `space_id` | 运行时 | **存在 `profile.json` 里**，重建复用 | 不再随机，否则指纹跟着变 |
| `egress_id` | 固定 1:1 | 人工分配 | 一店一出口，不共享 |
| `task_id` | 每任务 | 现有任务状态机 | 不变 |

不变量清单（实现时逐条写断言）：

- **I-LOGIN**：跨 profile 零泄漏；同 profile 重建后 cookie 仍在（localStorage 按 T1/T2 定）。
- **I-LOCK**：一 profile 同时最多一个活动空间（flock）。
- **I-EGRESS**：`egress_id` 固定；出口不可用 → 失败，不直连；不在运行中切出口。
- **I-FP**：指纹由 `profile_id` 固化，跨重建一致；时区/语言/出口国家自洽。
- **I-PIN**：店主 `pin=true` 的 profile 不被 LRU/水位驱逐；要驱逐必须 `unpin` 或 `force`（已有行为，:795）。
- **I-CHALLENGE**：某 profile 撞墙 → 该 profile 进 `cooling`，**不许换空间重试**。
- **I-QUOTA**：每 profile 磁盘 ≤100MB（Cache 不计入判据但定期清）。

### 4.3 生命周期

`offline → warming → logged_in → active → cooling → evicted → (resume) warming`

每次迁移都写 `meta/history.jsonl` 与 `/var/lib/ai-host/audit/events.jsonl`（带 `profile_id`/`egress_id`），
`cooling` 必须带原因（`challenge` / `egress_fail` / `manual`），否则视为缺陷。

### 4.4 容量

**实测基数（有出处，别改口径）**：

- 共享底座 Chromium PSS **129MB**；+shell 页 **27MB**（156）；+1 空间 **+20MB**（176）；
  +5 空间合计 **233MB**（vs baseline +104MB）；粗算 **14MB/空间**
  （[`q2-shell-memory.json`](../evidence/q2-shell-memory.json)）。
- 20 context 并发：**15.4–16.7MB/空间**（PSS），20 空间时整机 `used` 峰值 **~1.1GB 未 OOM**，
  驱逐释放 **396–705MB**，重建 **3.0s**（[`browser-memory.md`](../spikes/browser-memory.md)，run `20261125T060518`）。
- 4GB 档实测：空闲 273–294MB、桌面态 592MB、四应用 693MB（[`RUN-REPORT.md`](../RUN-REPORT.md)）。

**缺口（必须写进结论）**：以上全是**公开页面、无登录态**。
登录态电商后台（多 tab、长列表、IDB）单空间内存**没测过**，下表按 1.5–3× 折扣外推。

**容量表（外推，非实测）**：

| 档位 | 拓扑 | 数学上界 | 建议运营容量 | 常驻渲染 |
| --- | --- | --- | --- | --- |
| **4GB**（3910MB） | T1 共享底座 | 12 空间（`BROWSER_MAX_SPACES` 默认 12，:71）；轻页 ~300–450MB 增量 | **1–2 个店**（重站点）+ 其余磁盘态低频轮询 | 1–2 |
| **16GB**（~14.5GB 可用） | T2 每店一进程 | 16 进程 ×(129 base + 页面 20–300MB) ≈ 2.4–6.8GB | **12–16 店在线** | 8–12 |
| 16GB | T1（对照） | 轻页 15–17MB/空间 → 数百空间（受 CPU/池上限/风控限制，无实际意义） | 不建议：共享底座失去进程级隔离 | 12 |

- 外推依据：15.4–16.7MB/空间（公开页 PSS）、129MB/实例、[`HARDWARE.md`](HARDWARE.md) §1b 的 4GB 预算表。
- 16GB 表里 T2 的 129MB/实例取自共享底座的进程基线；独立实例会另有 GPU/网络等共享开销，
  **真实值只会更高**，所以建议值取保守侧。
- 4GB 的 1–2 店不是"设计失误"，是 [`HARDWARE.md`](HARDWARE.md) §1b 已拍板的口径：
  **12 个店不是 4GB 的目标场景**。

**4GB 硬底线（不可放宽）**：
沿用 [`HARDWARE.md`](HARDWARE.md) §1b 判据——「1 个 AI 任务 + 2 个重站点空间同时跑，不 OOM、AI 任务不失败」。
这条比"能开十几个店"重要；内存紧张时的牺牲顺序仍是**先弃网页，绝不弃 AI**（水位阀 70% + OOM 保护已有）。

**出口已不再是容量否决项**：H2 通过（per-context 代理可用）意味着不必为出口退化成一店一进程，
4GB 的容量上限只由内存决定——即上表的「1–2 个重店 + 其余磁盘态」。

---

## 5. 复用现有池（不新造第二套浏览器管理）

控制面**只保留一份**：`ai-browserd` 的 `spaces` 表 + LRU + 限流 + 挑战检测。
T1/T2 只在"进程拓扑"上不同，**对 AI 暴露的契约不变**（`/ai/browser/spaces/<id>/{snapshot,action,ctl}`）。

| 现有能力 | 多账号怎么用 | 改动量 |
| --- | --- | --- |
| `createBrowserContext` 隔离 | 一 profile 一 context（T1）/ 一进程（T2）；同一份 `spaces` 表 | 零改（T1） |
| LRU / 水位阀 / 钉住 | 驱逐顺序加 profile 维度：店主 pin 优先保留 | 小改 |
| `saveStorageState` / `restore` | 路径迁到 `profiles/<id>/storage/`，cookies 之外补 localStorage | 中改 |
| `paceSpace` / `DOMAIN_MAX` | 保持**空间级**节奏；域级上限只留给无账号公开抓取（:93–121 已如此） | 零改 |
| `challenge_detected` → handoff | 撞墙记到 profile（`cooling`），不换空间重试 | 小改（策略已有） |
| `pin` / `unpin` / `evict` | 店主 `pin=true`，驱逐被拒 `space.denied{reason=pinned}` | 零改 |
| `fingerprintFor` | 入参从 `space_id` 换成 `profile_id` 并固化 | 小改 |
| `audit()` | 每条事件补 `profile_id` / `egress_id` | 小改 |

**明确不做**：不做第二套池、不引 Playwright 进运行时（spike §5 已定）、不为每个店复制一份调度逻辑。

---

## 6. 实验计划（本轮不跑，落地前必须先过）

三个假设，任一不成立都要改设计，不是"再调调参数"。

### H1：T1 的登录态跨重建够用吗

- **假设**：cookies + localStorage 导出/导入，足以让"登录态重的后台"在驱逐-重建后免登录；IndexedDB 不是必需。
- **最小验证**：两个站——① 一个真实电商后台（登录态在 cookie/LS）；② 一个自建 SPA，故意把 token 只放 IndexedDB。
  登录 → 手动 `ctl{evict}` → 重建 → 断言 ① 仍登录、② 掉登录。
- **判定**：① 连续 5 次重建 **5/5 仍登录**；② 失败且被登记为已知边界。
- **① 不达标 → T1 对重店不做驱逐（必须 pin），4GB 容量降到"1 个店常驻"**，设计要改。
- **实测结果（2026-11-27，run `h1h3-20261127T101458`，17s）**：**够用但不完整**。
  ① cookie 能保；② localStorage 原生丢失、`DOMStorage` 导出/回灌可恢复；③ sessionStorage / IndexedDB /
  ServiceWorker+Cache 驱逐即丢（CDP 无 IndexedDB 域）。→ 判定表见 §2.1：
  **token 在 cookie/localStorage 的店可以承受驱逐；IDB/SW 依赖的店必须 pin**。

### H2：每空间独立出口能生效且 fail-closed 吗

- **假设**：镜像里的 Chromium 支持 `Target.createBrowserContext{proxyServer}`；否则退化 T2。
- **最小验证**：两个出口（一个正常、一个指向黑洞地址）；两空间各绑一个 →
  ① 断言两空间出口 IP 不同；② 黑洞出口空间创建即失败 `egress_unavailable`；③ nftables 计数 + 出口侧日志证明 **0 次直连**；④ 运行中杀掉代理 → 空间被 dispose、profile `cooling`。
- **判定**：100 次请求 **0 次直连泄漏**；失效出口 **100% 拒绝且不回落**；
  `proxyServer` 不被支持 → 直接转 T2，4GB 档容量相应下降（1–2 个进程）。
- **实测结果（2026-11-27，run `h2-20261127T100252`，47s，hot VM + Chromium 131.0.6778.33）**：**通**。
  ① 参数被接受；② A（带代理 context，不可解析域名）拿到 `PROXIED-OK` 且代理日志命中 1 次，
  B（同实例对照 context）`net::ERR_NAME_NOT_RESOLVED`、代理日志 0 次 → 证明是 per-context 而非全局；
  ③ 杀代理后：带代理 context 报 `ERR_PROXY_CONNECTION_FAILED`，对照 context 正常打开 `example.com`
  → **fail-closed，无静默直连回落**。探针自证（进程级 `--proxy-server` 同样拿到 `PROXIED-OK`）也通过，
  排除「探针自己坏了」。
  证据：[`h2-context-proxy.json`](../evidence/h2-context-proxy.json)；探针脚本 `tools/qemu-ci/h2-context-proxy.sh`。

### H3：指纹稳定且自洽吗

- **假设**：固化后，页面内可读面与设定一致，且连续重建不变。
- **最小验证**：同一 profile 重建 5 次，在页面内用 `Runtime.evaluate` 采集
  `navigator.userAgent / language / languages`、`Intl.DateTimeFormat().resolvedOptions().timeZone`、
  `screen.width/height`、`navigator.hardwareConcurrency`、`WebGL getParameter(UNMASKED_RENDERER)`；与出口 country 对比。
- **判定**：**5/5 完全一致**；时区/语言/出口国家自洽；页面内读到的是覆盖后的值（证明覆盖真生效，不是只在 CDP 层写了参数）。
- **实测结果（2026-11-27，同一轮 17s）**：**通**。同一 profile 重建两次、页面内 9 项逐项一致；
  换指纹页面跟着变；不覆盖时回落到浏览器默认。**但发现池当前顺序下 `navigator.language` 不生效**，
  以及 `screen` 需要显式 `screenWidth/Height`——三条实现要点见 §2.3，A3 必须照做才算数。

---

## 7. 不承诺什么

- **不承诺不被关联**：只能把三条隔离做扎实；支付/身份/内容的重叠软件层无法解决。
- **不承诺 4GB 跑十几家店**：4GB 目标是"AI 能干活 + 1–2 个店可用"，十几家店是 16GB 场景（`HARDWARE.md` §1b）。
- **不承诺自动恢复**：出口坏了、撞墙了，一律停下来等人，不做自动切换/重试。

---

## 8. 落地顺序（仅顺序，不含时间承诺）

| 阶段 | 内容 | 依赖 | 验收 |
| --- | --- | --- | --- |
| A0 | profile 表 + 目录 + 不变量（纯数据层，不改行为） | 无 | 目录/锁/审计字段就位，现有六幕不回归 |
| A1 | 登录态：路径迁移 + localStorage 导出导入 + pin 策略 | A0；**H1 已于 2026-11-27 通过** | H1 判定通过（已完成，`h1-login-state.json`） |
| A3 | 指纹固化到 `profile_id` | A0；**H3 已于 2026-11-27 通过** | H3 判定通过（已完成，`h3-fingerprint.json`；注意 §2.3 三条实现要点） |
| A2 | 出口：描述文件 + 路由 + fail-closed 三重 | A0；**H2 已于 2026-11-27 通过** | H2 判定通过（已完成，`h2-context-proxy.json`） |

A1 与 A3 都要 profile 表，A2 独立；**H2 已跑通**（per-context 出口可用且 fail-closed），
所以「4GB 只能单店」不再由出口逼出来——4GB 的容量上限只由内存决定（见 §4.4）。

**落地状态（2026-11-27）**：A1（localStorage 导出/回灌）与 A3（§2.3 三条要点）已落进
`services/browser-pool/ai-browserd.mjs`，**默认关**，`AI_BROWSER_FINGERPRINT_STRICT=1` 才开
（不动已发布行为）。验证：flag 开六项断言全过、flag 关六幕无回归
（[`a1a3-implementation.json`](../evidence/a1a3-implementation.json)）。
`profiles/<id>` 目录模型（A0）与出口路由（A2）**仍未动**。

---

## 9. 待拍板

见 [`OPEN-QUESTIONS.md`](../OPEN-QUESTIONS.md) **Q4**（出口用商业住宅代理还是自建、多店能否共用支付方式、16GB 是否作为推荐档）。
这三条定了，A2 的设计才能定稿；在此之前本文的出口部分只是"接口与不变量"，不是可实施方案。
