# 阻塞项与待拍板

## B1. dsh-daemon：已装进镜像并能启动，缺模型凭证（选 A 已执行）

**已完成**（选 A，官方包）：

```text
@deepseek-ai/dsh@0.2.2-rc.5   （engines: node >=24.9.0，bin: lib/bin.js）
node v24.22.3                  （nodejs.org 官方 linux-x64）
镜像内路径：/opt/node、/opt/dsh，软链 /usr/local/bin/dsh
单元：os-image/systemd/units/dsh-daemon.service（Slice=ai-core.slice）
桥接脚本：services/dsh-plugins/dsh-daemon/run.sh（队列 /var/lib/ai-host/dsh/queue → results）
```

guest 内实测（`out/<run-id>/serial.log` 的「dsh 探针」段）：

```text
node=v24.22.3
dsh_version=0.2.2-rc.5
dsh_dump_config_lines=396          <- headless profile 完整组合成功
dsh_daemon_active=inactive         <- 无凭证时按设计 SKIP，不空转
dsh_run_err_tail=dsh: MISSING_CREDENTIAL: llm-deepseek: no API key for provider
  route "deepseek-official"; store DEEPSEEK_API_KEY through the credentials service
  (the web Models page writes it), or export DEEPSEEK_API_KEY in the launching environment
dsh_process_peak_rss_mb=328        <- 启动到缺凭证退出之间的峰值
```

也就是说：**dsh 本体在 guest 里跑起来了，走到了模型层**；差的是凭证。

**需要你定**：

- 是否给这台 CI 用的 `DEEPSEEK_API_KEY`（我可以用 `request_secret` 收，绝不落仓库；
  也可以只在本地 QEMU 里用一次，不进 CI 默认流程）？
- 若走非官方 provider（OpenAI 兼容）需要额外 provider 插件，当前 profile 只配了
  `deepseek-official` + `deepseek-flash`，要改 profile 得先确认是否允许偏离。

**旁证**：`deepseek-harness`（无 @scope）那个 npm 包确认是占名包（0.0.1，自述 reserved），
不要用；源码仓库 `git clone` 在本机网络下 `early EOF` 失败（不影响 npm 路线）。

## B2. 280MB 红线与 dsh 常驻互相矛盾

- 当前空载 `free -m used` = **273MB**（用户态 PSS 只有 19MB，内核侧约 111MB）。
- dsh 进程峰值 RSS = **328MB**。
- 结论：**dsh 常驻后总 used 会到 400–600MB，280MB 红线守不住。**

详细账本与三个选项见 [`MEMORY-BUDGET.md`](MEMORY-BUDGET.md)。需要拍板：
4GB 机型红线改 500MB / dsh 改成按需拉起 / Phase 2 先给 dsh 瘦身。

## B3. bootc spike（不阻塞主线）

- `quay.io/fedora/fedora-bootc:41` 已拉取成功（quay 可达但慢，多次断点续传）。
- `bootc 1.8.0`，`bootc install to-disk` 已可调用，spike 脚本在
  `tools/qemu-ci/bootc-spike.sh`，产物在 `/srv/ai-host-os/bootc-spike/`（不进 git）。
- 正在跑：8G loop 盘安装 → QEMU/OVMF 起机。结果与耗时单独汇报。

## B4. 已知技术债

1. `ai-fused` 单进程 PSS 在该 guest 内核上读 0（`smaps_rollup` 行为），用 RSS+cgroup 交叉验证。
2. firmware/loader 启动耗时在 OVMF 下不可得，KPI 只统计 kernel+userspace（已确认口径）。
3. dsh 1.3GB node_modules 让镜像涨到 2.1G 实占；后续可做 headless 专用瘦身。
