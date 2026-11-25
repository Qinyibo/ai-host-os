# 文件管理子系统规格（AI Host OS）

状态：已定稿，作为实现与验收依据。
定位：**让 AI 无法靠"乱建目录 + 全量复制"把磁盘吃光**；同时把空间效率和写入性能做到老机器可接受。
原则一句话：**让正确的事便宜，让错误的事做不到。**

---

## 0. 硬指标（可测）

| 指标 | 目标 | 测法 |
| --- | --- | --- |
| 单任务可写空间 | ≤ 200 MB、≤ 2000 inode | `/ai/fs/quota` 与 FUSE 报错 |
| `/work` 总池 | ≤ 2 GB（4GB 机型）/ ≤ 8 GB（8GB 机型） | btrfs qgroup |
| 任务结束回收 | ≤ 10 分钟（默认 TTL） | janitor 日志 |
| 重复内容占用 | 同一内容多份 → 磁盘只占 1 份 | CAS 去重率报表 |
| 备份开销 | 快照 O(1)，改动才占空间 | 快照前后 `btrfs filesystem usage` |
| 磁盘阀门 | >80% 只读、>90% 停新任务 | `/ai/system/info.disk.level` |
| 写入延迟 | 4KB 随机写 ≤ 2 ms（宿主 SSD，QEMU 内） | fio 基线 |

---

## 1. 四区模型（唯一权威命名空间）

| 区 | 路径 | 谁可写 | 生命周期 | 说明 |
| --- | --- | --- | --- | --- |
| 接口区 | `/ai/**` | 仅白名单写入口 | 常驻 | 契约化 API（现有 20 条路径 + 本规格新增） |
| 工作区 | `/work/<task_id>/` | **任务自己（唯一自由写区）** | TTL 10 分钟 | 配额、深度、命名全受限 |
| 状态区 | `/var/lib/ai-host/` | 各模块自身 | 常驻 | 浏览器 profile/spaces、dsh 队列、审计 |
| 产物区 | `/artifacts/<sha256>` | 仅 `promote` 动作 | 不可变 | 内容寻址，按引用计数回收 |

禁止：任何进程/agent 在以上四区之外创建目录。根分区除 `/tmp`、`/run`（tmpfs、有上限）外只读。

---

## 2. 写入闸门（由 ai-fused 在 FUSE 层强制，不靠提示词）

1. **路径白名单**：写请求的路径必须匹配 `/work/<uuid>/...` 或 `/ai/**` 的允许写入口，否则 `EPERM` + 审计。
2. **配额**：超 200 MB / 2000 inode → `ENOSPC`，错误信息带当前用量与上限。
3. **深度**：`/work/<task>/` 下最多 3 层（`a/b/c`），超出 `EINVAL`。
4. **命名**：禁止 `.bak`、`.old`、`.orig`、`-copy`、` copy`、`(1)`、`备份`、`最终` 等；命中即 `EINVAL`，并提示改用快照接口。
5. **文件名**：仅允许 `[A-Za-z0-9._-]`，长度 ≤ 100；禁止空格与时间戳式目录名（如 `20261125-*` 目录）。
6. **审计**：每次写记录 `{ts, pid, task_id, path, bytes, sha256(可选)}` 到 `/ai/audit/events.jsonl`。

> 设计要点：拦截发生在 `create/open/mkdir/rename` 阶段，不是事后清理。

---

## 3. 备份 = 系统能力，不是 agent 动作

| 旧习惯 | 本设计 |
| --- | --- |
| `cp -r dir dir.bak` | **被配额与命名过滤双重阻断** |
| 手动 `tar` 全量 | 系统快照 + CAS，按需引用 |
| 多版本目录 `v1/v2/最终` | VCS（git/jj）或快照 id |

**接口**：
- `/ai/fs/snapshot`（WO）：写 `{"task_id": "...", "label": "before-edit"}` → 返回 `{"snapshot_id": "...", "bytes_changed": 0}`。
  - btrfs 后端：对 `/work/<task>` 做 subvolume 快照（O(1)）。
  - ext4 后端（过渡期）：`zstd -1` 打包到 `/var/lib/ai-host/snapshots/`，受同一配额约束。
- 保留策略：**每任务最多 3 个快照、TTL 24 小时**，超出按 LRU 淘汰；快照本身计入任务配额。
- 恢复：写 `/ai/fs/restore` `{"snapshot_id": ...}` → 覆盖回 `/work/<task>`。

**CAS（产物区）**：
- `promote`：把 `/work` 里的文件按 `sha256` 存入 `/artifacts/<前两位>/<sha256>`，返回引用 `ref://<sha256>`。
- 已存在则**只加引用计数**，不占新空间。
- 同一内容多份（不同任务产出相同文件）→ 磁盘只 1 份。
- 引用计数归零 + 超过保留期（默认 7 天）→ 回收。

---

## 4. 生命周期与 GC（ai-workspaced）

| 对象 | 触发 | 动作 |
| --- | --- | --- |
| `/work/<task>` | 任务结束 + TTL(10 min) | 删除（先打一次审计快照摘要） |
| 快照 | TTL 24h 或超过 3 个 | LRU 淘汰 |
| `/artifacts` 条目 | 引用计数 0 且超 7 天 | 物理删除 |
| 磁盘水位 | >80% / >90% | 只读 / 停新任务 + 通知 |

GC 以 `ai-workspaced` 独立进程运行（`ai-core.slice`，RSS ≤ 8MB，空闲 CPU < 1%），只在事件触发时扫描，不做全盘 walk。

---

## 5. 性能设计（空间与速度同时要好）

**文件系统：btrfs**（Phase 3 落地；过渡期 ext4 也能跑，只是没有 O(1) 快照）

挂载参数：
```
noatime,compress=zstd:1,space_cache=v2,ssd,discard=async
```
- `/work`：**不压缩**（短命数据，省 CPU）；配额用 qgroup 每任务一个。
- `/var/lib/ai-host`、`/artifacts`：`compress=zstd:1`（长期数据，省空间）。
- 关闭 `autodefrag`（AI 负载是小文件随机写，autodefrag 反而抢 IO）；每周 idle 时做一次 `balance -dusage=5`。

subvolume 布局：
```
@root       → /           只读（A/B 槽的当前槽）
@var        → /var/lib/ai-host
@work       → /work        池级 qgroup max 2G
@artifacts  → /artifacts   compress=zstd:1
```

容量规划（4GB 机典型 64GB SSD）：
| 分区 | 大小 |
| --- | --- |
| root（A/B 各一份） | 2 × 4 GB |
| /var/lib/ai-host | 8 GB |
| /work（池） | 8 GB |
| /artifacts | 剩余（约 30 GB+） |

**去重的实现顺序**：CAS 命中（同内容）→ btrfs 引用（reflink）→ 硬链接（同 subvol）→ 物理复制（最后手段）。

**内存侧**：不额外加缓存层；页面缓存交给内核，压缩交给 zstd:1 与现有 zram（两者不叠加同一数据：/work 不压缩、zram 只压匿名页）。

---

## 6. 可观测性

`/ai/system/info` 增加：
```json
"disk": {"total_mb":0,"used_mb":0,"avail_mb":0,"level":"ok|warn|readonly|stop",
         "work_used_mb":0,"work_pool_mb":0,"artifacts_mb":0,
         "snapshots":{"count":0,"bytes_mb":0},
         "dedupe_saved_mb":0}
```
新增只读接口：
- `/ai/files/index`（RO，JSONL）：`{path, task_id, bytes, sha256, created_at, expires_at}`
- `/ai/fs/quota`（RO）：当前任务用量与上限
- `/ai/fs/snapshots`（RO）：快照列表

---

## 7. 契约变更清单（进 schemas/）

| 路径 | 操作 | 权限级 |
| --- | --- | --- |
| `/ai/fs/snapshot` | WO | L1 |
| `/ai/fs/restore` | WO | L2（覆盖写，需审批） |
| `/ai/fs/quota` | RO | L0 |
| `/ai/fs/snapshots` | RO | L0 |
| `/ai/artifacts/promote` | WO | L1 |
| `/ai/files/index` | RO | L0 |
| `/work/<task>/**` | 普通文件操作 | L1（受配额与命名约束） |

---

## 8. 失败模式与降级

| 场景 | 行为 |
| --- | --- |
| btrfs 不可用（ext4 兜底） | 快照降级为 zstd 打包，标注 `backend=tar`；配额仍由 FUSE 强制 |
| qgroup 失效 | 退化为 per-task 目录 size 扫描（5 分钟一次），并在指标里标 `quota_backend=fuse` |
| CAS 写入失败（磁盘满） | `promote` 返回 `ENOSPC`，/work 保留原文件不删 |
| janitor 崩溃 | systemd 拉起；残留由下次启动全量对账（比较 `/work` 与任务表） |
| 磁盘 >90% | 拒绝新任务、只允许删除与 promote；通知 IM/桌面 |

---

## 9. 验收（可测）

1. `mkdir -p /work/<t>/a/b/c/d` → 第 4 层必须 `EINVAL`。
2. 写 201 MB → `ENOSPC`；`/ai/fs/quota` 显示 200/200。
3. `touch /work/<t>/x.bak` → `EINVAL` 且错误信息含 "use /ai/fs/snapshot"。
4. `cp -r /work/<t>/dir /work/<t>/dir.bak` → 因命名被拒；改名为合法名则受配额限制。
5. 同一内容 promote 两次 → `/artifacts` 只多 1 个文件、引用计数为 2、`dedupe_saved_mb` 增长。
6. 任务结束 10 分钟后 `/work/<t>` 自动消失。
7. 快照：修改 100 MB 文件后快照，`bytes_changed` ≈ 0（btrfs）；恢复后内容一致。
8. 磁盘水位：把水位阈值临时调到当前占用以下，AI 写入被拒、`disk.level=readonly`。

---

## 10. 与 RFC 的关系

- RFC §4 只定义了 `/ai` 树，本规格**新增** `/work`、`/artifacts`、`/ai/fs/*`、`/ai/files/index`。
- RFC §3.1 的 ext4 布局改为 btrfs subvolume 布局（Phase 3）。
- RFC §3.2 的 cgroup 内存预算不变；磁盘预算由本文档负责。
- 相关偏离已登记在 `docs/RFC-DEVIATIONS.md`（D14）。

---

## 11. 分阶段

| 阶段 | 内容 | 预估 |
| --- | --- | --- |
| A | 契约 + schema + 文档（本文件 + schemas） | 0.5 天 |
| B | `/work`：配额、深度、命名、TTL GC（ext4 即可） | 2 天 |
| C | `/ai/fs/snapshot`（ext4 tar 兜底）+ `/artifacts` CAS + `promote` + `/ai/files/index` | 2 天 |
| D | btrfs 底座 + qgroup + 快照后端（Phase 3，与真机一起） | 1–2 天 |

---

## 12. 索引与反扫盘（补充要求：禁止 AI 全盘遍历）

### 12.1 原则
**"找文件"只能走索引查询，不允许遍历目录树。** 扫盘（ind /、du -sh /、grep -r /）视同违规操作：代价是磁盘读放大 + atime 写放大，对老机器的 SSD 是实打实的损耗。

### 12.2 索引本体
- 单文件 SQLite（WAL 模式）：/var/lib/ai-host/index/files.db，放在 @var（zstd 压缩）
- 表结构：
  `
  files(path PRIMARY KEY, inode, size, mtime, ctime, kind, mime,
        sha256, task_id, tags, refcount)
  fts(path, snippet)          -- FTS5，可选，默认关闭
  tasks(task_id PRIMARY KEY, owner, state, started_at, ended_at)
  `
- 索引来源是**写事件**，不是扫描：i-fused 在 create/write/rename/unlink 时同步更新（批量 200ms 或 512 条提交一次，避免每次都 fsync）。
- 对账（兜底）：每天凌晨低优先级增量对账——只比对目录 mtime/ctime 变化的子树，ionice -c3 -n7、单次 ≤ 30 秒、可分片续跑；**永不整盘 walk**。

### 12.3 查询接口（替代 find/ls -R）
| 路径 | 操作 | 说明 |
| --- | --- | --- |
| /ai/files/query | WO | 结构化查询 DSL，返回 JSON 结果集 |
| /ai/files/index | RO | 最近 N 条索引（JSONL，默认 200） |
| /ai/files/stats | RO | 总量/按任务/去重节省/索引新鲜度 |

查询 DSL 示例（写进 /ai/files/query 后读回执）：
`json
{"path_prefix":"/work/sp_1/","name_glob":"*.log","min_size":1048576,
 "kind":"file","tag":"report","limit":50,"order":"mtime:desc"}
`
硬性约束：limit ≤ 200、默认 path_prefix 必须给（禁止空前缀全库扫）、结果超过 200 必须分页（cursor）。

全文检索（可选，Phase C 后）：只索引 ≤ 256 KB 的纯文本，默认关闭；开启时按任务开关、限制单任务索引量；不索引 /artifacts 的二进制。

### 12.4 反扫盘机制（三层）
1. **能力层**：dsh 插件只暴露 s_search(query)，不暴露 ind/du；工具描述里写明"不要遍历目录"。
2. **限流层**：i-browser.slice/dsh-daemon 用 cgroup v2 io.max（读带宽上限，如 200 MB/s 且 weight=50）；/ai/files/* 查询走内存索引，不碰盘。
3. **检测层**：i-workspaced 每 5 秒采样各 cgroup 的 io.stat，若某进程 10 秒内读 >500 MB 或 inode 访问 >5 万次，判定"扫盘"，打审计 + 临时把该 cgroup io.max 降到 50 MB/s 并通知。

### 12.5 磨损控制
- 挂载 
oatime（**强制**，扫描绝不产生写）；ext4 过渡期用 elatime 也不够，直接 
oatime
- 索引写入批量提交（200ms/512 条），避免小 fsync
- 对账只在夜间、限速、可中断
- zram 只压匿名页，不参与索引路径

### 12.6 验收
1. 10 万文件元数据查询 p95 ≤ 50 ms（/ai/files/query）
2. 索引与真实文件差异 ≤ 0.1%（随机抽 1000 条比对）
3. 触发扫盘检测（模拟 ind / -type f）→ 10 秒内出现审计记录 + io.max 生效
4. 24 小时内无全盘 walk（审计里 walk_events=0，对账事件除外）
5. 
oatime 生效：mount | grep noatime 有输出
