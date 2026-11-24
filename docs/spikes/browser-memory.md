# Spike：共享 Chromium 的空间内存账（结论 v2）

状态：**完成**（三层样本 × 20 context，PSS 记账）。原始数据在 `out/<run-id>/serial.log` 与
guest 内 `/var/lib/ai-host/browser-spike/result.json`；指标已进 `metrics.json.browser_spike`。

## 一、三层取样结果（run `20261125T060518`）

| 样本 | 类型 | 页面规模 | per-context（PSS） | 20 空间增量 | 驱逐释放 | 重建 | valid |
| --- | --- | --- | --- | --- | --- | --- | --- |
| excalidraw.com | 公开重型（画布/JS） | 324 nodes / 9 resources | **16.7MB** | +409MB | 396MB | 3.03s | ✅ |
| app.diagrams.net | 公开重型（JS） | 35 nodes / 4 resources | **15.6MB** | +735MB | 705MB | 3.02s | ✅ |
| 本地合成压力页 | 上限样本 | **5022 nodes** / 8 imgs | **15.4MB** | +430MB | 415MB | 3.11s | ⚠️ 见下 |

**记账口径**：Chromium 进程 **PSS 之和**（不是 RSS）。同一批测试里 RSS 之和 758–1348MB，
而系统 used 增量只有 409–735MB —— **RSS 会骗人，这条以后所有内存断言的默认口径都是 PSS/cgroup**。

## 二、结论写法（按 Chief 要求）

- **公开站点下界：15.6–16.7MB / 空间**（PSS，20 空间并发加载）。
- **合成压力页上限：15.4MB / 空间**（5022 DOM 节点；但本页 `resources=0`，外链大图未计入，
  所以它目前更接近"DOM 重"而非"资源重"的上限，不能当作真正最坏情况）。
- **RFC §1.3 的 "35–60MB/空间" 假设：在已测样本里没有被打破**（实测明显更低），
  但因为我们还没拿到"资源重 + 登录态"的上限样本，**不写"RFC 偏高"**，只写"低于假设的下界"。

> 有效性规则：公开样本必须 `http(s)` 且 `resources>0`；合成样本按 `nodes>5000` 判定
> （它故意不带外链资源，用 DOM/canvas 造压力）。

## 三、架构决定（已拍板，写进设计）

1. **冻结不承担内存回收**。CDP `Page.setWebLifecycleState(frozen)` 实测 **无收益**（-99 ~ +5MB）；
   `cgroup.freeze` 也不采用 —— Chromium 渲染进程按 **site-instance** 分配，同站点多 context 共用 renderer，
   无法只冻结某个空间的进程；要做到就是"每空间一个 Chromium 实例"（+50–80MB/实例），
   与"单共享底座"冲突，4GB 机扛不住。
2. **内存回收只用驱逐**：实测 -396~-705MB、重建 3.0s。
3. RFC §5.2 的 `Frozen-Throttled 15–25MB` **作废**；内存态从四态改**三态**：
   - `Active-Visible`（前台可见）
   - `Warm-Headless`（后台执行）
   - `Evicted`（驱逐到磁盘，重建 3s）
   `Frozen` 若保留，只表示 **CPU/timer 节流**（降发热/功耗），**不承诺省内存**。
4. "4GB 机 2–4 活跃 + 10–15 冻结" 改写为：**2–4 活跃 + 10–15 个可驱逐空间**（不是冻结）。
5. 未来极端隔离场景（需要单空间独立冻结）才考虑"每空间独立 Chromium 实例"，仅记录为备选，不实现。

## 四、网络问题根因（已修，固定进 CI）

`/etc/resolv.conf` 是悬空符号链接（指向 `/run/systemd/resolve/stub-resolv.conf`），
构建时写入落在 tmpfs，开机为空 → DNS 全断、页面全 `chrome-error`。
修法：先删链接再落真实文件（`nameserver 10.0.2.3/10.0.2.2`）。
`tools/qemu-ci/net-probe.sh` 四层探针固定进 CI 前置断言；`metrics.json.net_probe` 有结构化字段
（`egress_ok / curl_ip / curl_domain / dns_getent / resolv / route`），出网不通直接 fail。

## 五、两个实现选择

- **控制层：裸 CDP（采用）**。本次 spike 全程裸 CDP（Node 内置 WebSocket），
  `createBrowserContext` / `disposeBrowserContext` / `attachToTarget` / `Runtime.evaluate` 足够；
  Playwright 只做测试对照，不进运行时（少一层 Node 依赖）。
- **快照：先量再决定**。下一步用 `Accessibility.getFullAXTree` 与 Playwright `ariaSnapshot`
  对同一页面出体积，与 RFC §5.3 的"500–1500 tokens/页"对比；只有明显超预算才自研裁剪，
  不先手写 DOM 遍历。状态：待做。

## 六、仍未验证（下一步）

1. **资源重型上限样本**：合成页目前 `resources=0`，需要真外链大图/字体/长列表数据，
   才能给"最坏情况 X MB"。
2. 真实登录态 SPA：按决定不做（不找用户要账号），用"公开重型 + 合成压力"两组近似。
3. 峰值 OOM 边界：20 空间在 4GB 下 used 峰值约 1.1GB，未 OOM；更高并发（30/40）未测。
