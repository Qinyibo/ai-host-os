# schemas/ — `/ai/*` 契约（冻结层）

RFC §4.1/§4.2/§4.3 的可校验形式。**先锁契约，再写实现**：任何模块只能按这里的路径、方向、
审批级别读写，不得偏离，也不得加"临时字段"。

## 文件

| 文件 | 作用 |
| --- | --- |
| `contracts.json` | 契约注册表：路径 / 模式（ro/rw/wo/append）/ 审批级别 / 对应 schema / 样例 |
| `ai-common.schema.json` | 公共类型（power_mode、task_state、space_id、ref_id…） |
| `system/*.schema.json` | `system/info`、`system/power`(读/写)、`system/network` |
| `tasks/*.schema.json` | `tasks/summary`、`tasks/new`(+回执)、`tasks/<id>/status|ctl` |
| `browser/*.schema.json` | `browser/pool`、`new_space`(+回执)、`spaces/<id>/{meta,action,result,ctl}` |
| `ui/*.schema.json` | `ui/cursor_state`、`ui/notify` |
| `audit/event.schema.json` | `audit/events.jsonl` 单行事件 |
| `text-contracts.md` | 四个文本类契约：snapshot / task log / clipboard / ambient_message |
| `samples/` | 每种契约的正例，**含 RFC §4.2 两个样例原文** |
| `negative_tests.json` | 反例：证明 schema 真的会拒绝错数据 |
| `validate.py` | 校验器（JSON / JSONL / 文本三套规则） |

## 用法

```bash
python3 schemas/validate.py --list        # 看全部契约
python3 schemas/validate.py --selftest    # 正例：全部样例必须通过
python3 schemas/validate.py --negative    # 反例：错数据必须被拒
python3 schemas/validate.py --path /ai/tasks/summary --file /tmp/x.json
python3 schemas/validate.py --path /ai/system/power --side write --file /tmp/p.json
python3 schemas/validate.py --selftest --json   # 给 CI / Agent 解析
```

退出码：`0` 全通过，`1` 有失败，`2` 用法错误。

## 变更规则

1. 改契约 = 改 `contracts.json` + schema + 正例 + 反例，四件一起改，否则 `--selftest` 不通过。
2. 删字段/改语义视为破坏性变更，必须在 `docs/PLAN-day1-5.md` 记录并通知所有层。
3. 路径新增要先在 `contracts.json` 注册，未注册路径的写入视为违规（校验器 `find_contract` 会报错）。
