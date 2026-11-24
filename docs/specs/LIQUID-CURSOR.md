# Liquid Pointer（液态智能指针）— 实现设计

> 状态：**设计锁定，Phase 3 实现**。本文是实现设计，交互规格已被取代。
> 适用栈：**Linux / Wayland 合成器（Rust + Smithay）**。Android 那套方案与本项目无关，已作废。

---

## 0. 第一原则：命中层与视觉层彻底分离

这是整个设计的地基，也是"看似吸附 A、实际点到 B"这类问题在架构上不可能的保证。

```
libinput 原始坐标 ──► wl_pointer（原样下发，零平滑、零偏移）──► 客户端命中
        │
        └──► 只读镜像 ──► cursor 绘制 pass（液态效果只画在这里）
```

- **命中/输入路径**：永远用 libinput 原始坐标，经 `wl_pointer` 原样下发。**不做任何插值、偏移、
  吸附、速率限制**。
- **液态效果**：独立的 cursor 绘制 pass，只影响"画成什么样"，不参与任何坐标计算。
- 因此"视觉高亮对象 == 实际触发对象"不是靠测试保证的，而是**架构上无法违反**。

这条同时满足规格的两条硬要求：

| 要求 | 为什么天然满足 |
| --- | --- |
| 视觉不能影响真实控制 | 命中路径里没有液态代码，物理上无法偏移 |
| 动画不能牺牲跟手性 | 指针位置零平滑；只有"轮廓"允许 60–120ms 收敛，且不进输入路径 |

**推论**：所有液态效果都是"事后绘制"，允许晚一帧，绝不允许晚在命中上。

---

## 1. 精确模式：读光标形态，不猜控件

### 数据源优先级

1. **`wp_cursor_shape_v1`（首选）**：客户端明确告诉合成器当前形态
   （`text / ew-resize / ns-resize / nwse-resize / nesw-resize / grab / grabbing / crosshair / move / default`）。
   - **已核实**：Smithay 仓库有 `src/wayland/cursor_shape.rs`（2026-11-24 仍在维护），
     该协议在合成器侧可用；实现时按锁定的 Smithay 版本核对具体 API 名。
2. **降级 1：`wl_cursor` 图像指纹**。客户端用 `wl_cursor` 设置图像时，把图像哈希与内置
   "图像 → 形状"指纹表比对（16×16/32×32 常见主题图标）。
3. **降级 2：可编辑控件启发式**。窗口 class / AT-SPI role（`text` 角色、`slider`）推断。

### 规则

```
shape ∈ {text, ew-resize, ns-resize, nwse-resize, nesw-resize,
         grab, grabbing, crosshair, move}
        → 强制 Precise 态：形变系数 = 0，吸附/包裹/光点全部关闭
```

这条**不依赖控件几何**，零外部数据源，因此 Phase 3a 就能达标。

---

## 2. 控件几何：三档数据源（新 crate `ai-cursord`）

`crates/ai-cursord`（Rust，**独立进程**，跑在 `ai-ui.slice`，不是合成器线程）：

### A 档：CDP 桥（自家浏览器池，收益最直接）

- 浏览器池知道哪个窗口在最上面 → 问 `ai-browserd`（本地 socket）。
- 取几何：`document.elementFromPoint(x, y)` + `getBoundingClientRect()`。
- **只在低速/悬停时查询**：限频 60Hz、单次 ≤2ms，按 `(url, scroll)` 缓存，滚动即失效。

### B 档：AT-SPI2（覆盖面最广，最后做）

- `Component.GetAccessibleAtPoint(x, y)` 直接取该点的可访问对象 + `get_extents(Screen)`。
- GTK3/4 原生可用；Qt 需开启 accessibility；Chromium 需 `--force-renderer-accessibility`。
- 必须实测：解析成功率、p95 延迟、控件树深度；超时（>10ms）直接降 C 档。

### C 档：无几何

- 只做**速度感知形变**，不做吸附/包裹/轮廓高亮。
- 诚实的能力边界：没有几何时的"精准分裂"降级为**静止时收缩为小光点**，
  **不假装能分裂**（分裂需要知道多个控件的位置）。

### 数据通路

```
ai-cursord ──Unix SOCK_SEQPACKET──► 合成器
  帧格式：{ source: A|B|C, bbox: [x,y,w,h], role: u16, ttl_ms: u16 }   ≤ 128 字节
  校验：显式长度前缀；只接受本机 AF_UNIX 连接；超长帧直接丢弃并记审计
```

- 小帧、无阻塞、丢帧不影响指针。
- `ttl_ms` 过期即视为无几何（自动降 C 档），避免用旧坐标画错高亮。

### 顺带的产出：`/ai/ui/cursor_target`

`ai-cursord` 同时把"当前指针悬在什么控件上"镜像成只读 JSON：

```json
{
  "source": "A",
  "role": "button",
  "bbox": [412, 268, 96, 32],
  "url": "https://example.com/dashboard",
  "confidence": 0.95,
  "ts": 1795540222
}
```

这样 dsh/agent 也能知道用户正悬停在什么控件上（Phase 3b 起生效）。
**契约要先加进 `schemas/contracts.json` 才能实现**（本轮只写文档，不动 schemas）。

---

## 3. 五态状态机

| 状态 | 进入条件 | 视觉 | 命中 |
| --- | --- | --- | --- |
| `Free` | 默认 | 常规指针 | 原生坐标 |
| `Approach` | 距 bbox < 24px 且速度 < 300px/s | 向 bbox 方向轻微延展（不移动指针） | 原生坐标 |
| `Wrap` | 指针进入 bbox | 指针融入控件边框，显示目标 | 原生坐标 |
| `Dense` | 目标 bbox < 24px 或两目标间距 < 8px | 收缩为小光点（无几何时=静止光点） | 原生坐标 |
| `Precise` | 光标形态命中（见 §1）或用户手动静默 | 完全关闭形变与吸附 | 原生坐标 |

**速度降特效**：速度 > 1500px/s → 任何状态都只保留轻微拉伸（防晕、省 GPU）。
所有阈值都是**调参起点**，不是已验证最优值，实现时做成可配置项。

---

## 4. 分阶段（Phase 3a / 3b / 3c）

| 阶段 | 内容 | 依赖 | 是否 DoD 必达 |
| --- | --- | --- | --- |
| **3a** | C 档视觉层 + Precise 回退 + 命中一致性 + 一键全关 | 只靠合成器自己 | **必达** |
| **3b** | A 档 CDP 几何（自家浏览器窗口高亮/吸附） | `ai-browserd` + CDP | 必达（Phase 3 内） |
| **3c** | B 档 AT-SPI 几何（普通 Linux 应用） | 会话总线 + 无障碍实测 | 只要求"有就增强"，不做硬指标 |

**3a 单独就能交付一个可用的液态指针**（只是没有"知道按钮在哪"的能力）——这是刻意的：
先把命中一致性和跟手性做扎实，再叠加几何。

---

## 5. 可测验收（写进 Phase 3 DoD）

| # | 项 | 方法 | 判据 |
| --- | --- | --- | --- |
| 1 | 命中一致性 | 合成器 `--cursor-test` 模式：内置 20×20 按钮网格（间距 12px）+ **uinput 回放**指针轨迹，逐次记录 `(高亮对象, 实际命中对象)` | 连续 **1000 次全一致**；一次不一致 `exit 1` |
| 2 | Precise 回退 | 启动 GTK 文本框 / 滑块 / 图片查看器，切换形态后检查形变参数 | 形变/吸附参数必须为 **0** |
| 3 | 跟手性 | client 侧打时间戳，测 `libinput → wl_pointer` 端到端延迟；开/关液态对比 | **增量 ≤1 帧** |
| 4 | 覆盖率报表 | AT-SPI 在 N 个应用上的解析成功率 + p95 延迟；CDP 同表 | 有数字、有降级次数统计 |
| 5 | 性能 | cursor pass GPU timer query；`ai-cursord` RSS/CPU | pass **≤0.5ms/帧**；RSS **≤8MB**；空闲 CPU **<1%** |

---

## 6. 预算与安全

**性能预算**

- cursor 绘制 pass：**≤0.5ms/帧**（独立 pass，不与窗口合成混在一起）。
- 几何查询：**只在低速/悬停触发**，禁止进输入主路径；单次 ≤2ms（CDP）/ ≤10ms（AT-SPI），超时即降档。
- `ai-cursord` 常驻：RSS ≤8MB，空闲 CPU <1%。

**安全边界**

- `ai-cursord` 用**独立低权限用户**运行（Phase 4 起与 `ai-fused` 一致接入 systemd 沙箱）。
- 读 AT-SPI 需要用户会话总线权限 → 只授予 `accessibility` 读取，不给写。
- 所有几何查询与降级事件写 `/ai/audit/events.jsonl`（`action=cursor.target`，含 source/role/ttl）。
- 协议帧：长度前缀 + 上限 128B；**只接受本机 AF_UNIX 连接**，不接受 TCP，不接受非本机对端。

---

## 7. 能力边界（明确不做 / 不假装）

1. **不做真实液体物理**（metaball 实时求交、粘性流场）；用速度剖面 + SDF 拉伸 + 简单 `smin`。
2. **不做模型驱动的目标预测**（不引入大模型猜用户意图）。
3. **没有几何就不分裂**：C 档只有"静止收缩光点"，不模拟多目标分裂。
4. **不改命中坐标**：任何阶段都不允许为了视觉效果调整指针坐标。
5. **不做 Android 侧**（另一条产品线，与本文无关）。
