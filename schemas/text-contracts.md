# /ai/* 文本类契约

不是所有 `/ai/*` 文件都是 JSON。下面四个是纯文本 / JSONL，用同一套校验器（`validate.py`）检查，
规则在这里固定下来，任何实现都不得偏离。

## 1. `browser/spaces/<space_id>/snapshot` —— 紧凑 DOM 快照（RO, L0）

RCF §5.3：只保留语义可见节点，剥掉样式与冗余 div，每个可交互元素给一个 3–5 字符的短 Ref ID，
单页 500–1500 tokens。

```text
# snapshot space=sp_01 url=https://example.com/dashboard title="Dashboard" nodes=42 tokens=980 truncated=false
e1 link "Home"
e2 button "Recent Orders"
e14 input "Month" value="2026-11"
```

规则：

| 项 | 规则 |
| --- | --- |
| 第 1 行 | `# snapshot space=<space_id> url=<URL> title="<标题>" nodes=<int> tokens=<int> truncated=<true\|false>` |
| 后续行 | `<ref> <role> "<accessible name>"` + 可选 ` value="<值>"`，一行一个节点 |
| `ref` | `e` + 数字，1–4 位，页内唯一（`e1`…`e9999`），action 里直接引用 |
| `role` | 小写 ARIA/语义角色：`link button input textarea checkbox select text img heading listitem tab menuitem option` |
| name / value | 双引号包裹，内部 `"` 与换行替换为空格；name ≤ 200 字符，value ≤ 200 字符 |
| 空行 | 允许，忽略 |
| 截断 | 超预算时 `truncated=true`，按可见性优先级裁剪，不裁剪前 20 个节点 |

## 2. `tasks/<task_id>/log` —— 流式追尾日志（RO, L0）

一行一条，支持 `tail -f`。多字节字符不得跨行断裂。

```text
2026-11-24T21:03:11Z INFO  started step 1/5 navigate https://example.com
2026-11-24T21:03:14Z INFO  step 1 ok (1180ms)
2026-11-24T21:03:20Z ERROR step 2 timeout waiting "Recent Orders"
```

| 字段 | 规则 |
| --- | --- |
| 时间戳 | ISO-8601 UTC，`YYYY-MM-DDTHH:MM:SSZ` |
| 级别 | `DEBUG` / `INFO` / `WARN` / `ERROR`（大写，宽度不固定） |
| 消息 | 单行，≤ 4 KiB，控制字符转义 |
| 编码 | UTF-8，无 BOM |

## 3. `system/clipboard` —— 纯文本剪贴板（RW, L1）

UTF-8 文本，≤ 64 KiB，禁止内嵌 NUL。写入即替换全部内容；读取返回当前文本，无内容时为空文件。

## 4. `ui/ambient_message` —— 点阵看板自定义提示（WO, L1）

单行纯文本，≤ 64 字符；只允许可打印 ASCII（点阵字库只有 5x7/8x8，中文会在后续版本支持）。
写入即替换上一行，合成器在下一帧渲染。

## 5. `audit/events.jsonl` —— 审计日志（RO, append-only）

每行一个 JSON 对象，通过 `audit/event.schema.json`。校验器逐行校验，任何一行不合法即失败。
`seq` 单调递增，`prev_hash` 指向前一行的短哈希，用于发现删行。
