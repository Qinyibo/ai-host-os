# Spike：共享 Chromium 的空间内存账（结论）

状态：**已完成**（3 次有效样本 + 一次网络修复）。原始数据在 `out/<run-id>/serial.log` 与
guest 内 `/var/lib/ai-host/browser-spike/result.json`；指标已进 `metrics.json.browser_spike`。

## 一、结论表（真实站点，20 个隔离 BrowserContext）

| 项 | 实测 | 判据/说明 |
| --- | --- | --- |
| 共享底座（Chromium 启动后） | **+9 ~ +37MB**（系统 used 增量） | 单 Chromium 底座很轻 |
| 每空间增量（20 context 同时打开） | **21.7 / 23.6 / 31.9MB**（三次运行） | RFC 写 35–60MB，**实测低于假设**；但样本页面 DOM 偏小（见"注意"） |
| 20 spaces 总占用 | used 359 → **1039MB**（+680MB） | 4GB 机没 OOM |
| CDP 冻结（`Page.setWebLifecycleState frozen`） | **-99 ~ +5MB（没有收益）** | **架构级发现：CDP 冻结不省内存** |
| cgroup `freeze=1` | 未测（需把 Chromium 放进独立 scope） | 下一步补 |
| 驱逐（`disposeBrowserContext`） | **释放 435–709MB**（几乎全部归还） | 有效 |
| 重建（新 context 打开同页到可用） | **3.0s**（三次一致） | 可接受 |
| 峰值 | 1039MB used（4GB 机） | **未 OOM** |

### 注意（样本局限，必须写清）

采样页面是 `https://play.grafana.org/dashboards`：`title=Grafana`、`resources=5`、`nodes=9`。
说明是**公开未登录页面、渲染很浅**，所以 21.7–31.9MB 是**下界**，不能据此宣布"RFC 的 35–60MB 偏高"。
要下最终结论，需要一个登录态的重型 SPA（邮箱/后台类），或至少一个 DOM/资源量更大的公开页面。
**这条需要你拍板后再补一次测量**（不自行降标准，也不自行改写 RFC）。

## 二、已确认（可以直接进架构的两条）

1. **RSS 不能用来做内存预算**：所有 chrome 进程 RSS 之和 866–1698MB，而系统 used 只涨 466–680MB，
   共享页占大头。所有内存断言必须用 **PSS 或 cgroup `memory.current`**。
2. **驱逐确实归还内存**：20 个 context 销毁后 used 回到 359–407MB（-435~-709MB），
   重建一个 context 到可用约 **3.0s**。

## 三、架构级发现（必须早报）

**CDP 的 `Page.setWebLifecycleState("frozen")` 不省内存**（20/20 调用成功，但内存没降，甚至更高）。
这意味着 RFC §5.2 里"冻结空间 ~15–25MB"的假设**目前不成立**，冻结要真正省内存只能靠：
- `cgroup.freeze=1`（内核冻结整个 renderer 进程组，页可被 zram 压缩）——**尚未实测，下一步**；
- 或直接驱逐（实测有效，代价是重建 3s）。

## 四、网络问题的根因（已修）

guest 之前 `chrome-error://`，根因不是 DNS 服务器，而是 **`/etc/resolv.conf` 是个悬空符号链接**：
provisioned rootfs 里它指向 `/run/systemd/resolve/stub-resolv.conf`，构建时 `printf` 写进了 `/run`（tmpfs），
开机就没了 → 运行时 resolv.conf 为空 → DNS 全断。

修法：先 `rm -f` 链接，再落真实文件（`nameserver 10.0.2.3/10.0.2.2`）。
验证（`net-probe.sh` 四层）：`getent hosts` 有结果、`nslookup 10.0.2.3` 有应答、
`curl http://1.1.1.1` → **301**、`curl https://example.com` → **200**，`egress_ok=true`。
这个探针已固定进 CI 前置断言：**出网不通直接 fail，不再静默产出错误页样本**。

## 五、两个实现选择（写进文档，未实现）

### 控制层：裸 CDP（采用）vs Playwright（仅测试对照）

- 采用**裸 CDP**：少一层 Node 运行时依赖、内存更省、生命周期/冻结控制更直接；
  本次 spike 就是裸 CDP（Node 24 内置 WebSocket），已验证 `createBrowserContext` / `disposeBrowserContext` /
  `setWebLifecycleState` / `attachToTarget` 全部可用。
- Playwright 只用于**测试对照**（生成快照、ariaSnapshot 体积评估），不进产品运行时。

### 快照：先评估 AX 树体积，再决定是否自研裁剪

- 先用 `Accessibility.getFullAXTree` 与 Playwright `ariaSnapshot` 对同一页面出体积（tokens/bytes），
  对比 RFC §5.3 的"500–1500 tokens/页"目标；
- 只有 AX 树明显超预算时，才考虑自研裁剪（按 role/可见性/可交互性过滤），**不先手写 DOM 遍历**。
- 状态：待评估（本 spike 未做，属实现阶段前置）。

## 六、对 RFC §1.3 的初步判断（待补测）

- "单空间增量 35–60MB"：**实测 21.7–31.9MB，低于假设**，但样本渲染浅，需登录态重型 SPA 复核；
- "4GB 机 2–4 活跃"：按 32MB/空间算，4 个活跃 ≈ 128MB + 底座，**成立**；
- "10–15 冻结"：**目前不成立**——CDP 冻结不省内存，必须先证明 cgroup freeze 有效；
- 若 cgroup freeze 也无效，则冻结方案要么改成驱逐（重建 3s），要么改 KPI 承诺（需你拍）。
