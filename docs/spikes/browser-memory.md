# Spike：共享 Chromium 的空间内存账（进行中）

状态：**基础设施已跑通，但测量样本无效**（页面全部 `chrome-error://`，guest 不出网）。
下面的数字只证明"链路能测"，**不能用来回答 RFC 的 35–60MB 假设**。

## 一、已经搭好的东西

- **Chromium**：Playwright build `Chromium 131.0.6778.33`（BSD），headless shell 二进制 276MB，
  装在镜像 `/opt/chromium/chrome-linux/headless_shell`；运行库（libnss3 / libatk / libcups / libgbm 等）
  由 provisioned rootfs v6 安装。
- **控制层：裸 CDP**（不走 Playwright 运行时），只用 Node 24 内置 `WebSocket`：
  `Target.createBrowserContext` × 20 → `Target.createTarget` → 每 context 打开同一页面。
- **采集**：`/proc/meminfo` 的 used、所有 `headless_shell` 进程 RSS 之和、cgroup `memory.current`。
- **冻结**：`Page.setWebLifecycleState {state:"frozen"}`（20/20 成功）。
- **驱逐**：`Target.disposeBrowserContext`；**重建**：新建 context 再开同一页面并计时。
- 探针烧在镜像里，CI 启动时自动跑：`out/<run-id>/serial.log` 的「浏览器内存账 spike」段。

## 二、已测到的数字（错误页样本，仅供参考）

run `20261125T051220`：

```json
{"contexts_created":20,"frozen_ok":20,
 "used_after_launch_mb":449,"used_after_load_mb":586,
 "delta_load_mb":137,"per_context_mb":6.9,
 "freeze_saved_mb":-1,"evict_freed_mb":141,
 "wake_ms":3,"rebuild_ms":3005,
 "chrome_rss":{"launch":315,"load":1698,"frozen":1716,"evicted":346}}
```

**为什么无效**：`page_sample[].url == "chrome-error://chromewebdata/"`、`nodes=3`、`resources=0`
—— 页面根本没打开，6.9MB/context 是"错误页"的增量，不是真实 SPA。

**但有两个结论可以先记下来**：

1. **RSS 不能用来做预算**：所有 chrome 进程 RSS 之和 1698MB，而系统 used 只涨了 137MB，
   共享页占大头。必须用 PSS 或 cgroup `memory.current`（这也是我们坚持 cgroup 记账的原因）。
2. **驱逐确实能释放**：销毁 20 个 context 后系统 used 从 587 → 446MB（-141MB），
   重建一个 context 到页面可用约 **3.0s**（当前是错误页，真实 SPA 会更久）。

## 三、卡点：guest 不出外网

- `dns_probe` 空（镜像里没有 `getent`），`net_probe` 输出被 Node 报错吞掉；
- 20 个 context 全部 `chrome-error`，说明 DNS 或 egress 都不通。

**怀疑与已验证的关联**：本轮为省内存把 `systemd-resolved` 关了、`/etc/resolv.conf` 写死
`nameserver 10.0.2.3`。QEMU slirp 的 DNS 理论上是 10.0.2.3，但宿主若走代理，slirp 不会透传。

**下一步二选一（需要拍板）**：

- **A. 修网络**：恢复 resolved / 用 `-netdev user,id=n0` 的 DNS 探测脚本先验证
  `curl`/`wget` 通不通；再跑 spike。代价：可能要把省下的 5MB 还回去。
- **B. 离线样本**：镜像内置一个**离线重型 SPA 快照**（真实站点的静态镜像 + 大量 DOM/定时器），
  用 `file://` 打开。可控、可复现，但与真实站点内存有差距，要在结论里标注。

## 四、判据（沿用 Chief 给的）

| 条件 | 结论 |
| --- | --- |
| 活跃空间增量 ≤60MB | 按 RFC：4GB 机 2–4 活跃 + 10–15 冻结 |
| 90–120MB | **先报，不自行降标准**；两条路：减并发 / 换 Lightpanda 轨 |
| 冻结/驱逐压不下来 | 架构级发现（cgroup freeze 对 Chromium 子进程无效），必须早报 |

## 五、原始数据位置

- `out/<run-id>/serial.log`（「浏览器内存账 spike」段）
- guest 内 `/var/lib/ai-host/browser-spike/result.json`
- harness：`tools/qemu-ci/browser-spike/run.mjs`；镜像构建里的依赖清单见 `tools/qemu-ci/build-image.sh`
