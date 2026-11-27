## 改了什么 / 为什么

<!-- 一两句；如果是修 bug，写清「现象 → 真因 → 修法」 -->

## 契约影响

- [ ] 没有动 `/ai/*` 契约
- [ ] 改了契约（已在 `schemas/contracts.json` + JSON Schema 同步，`validate.py --selftest` 42 项全过）
- [ ] 不确定（请在下面说明）

## 证据（必填，缺了会被要求补齐）

1. **命令**（别人照抄能跑）：

```bash
# 例：bash tools/qemu-ci/hot.sh
```

2. **真实输出 / 数字**：

```text
# 例：PASS 第一幕：4 图标 + 胶囊；332 秒 exit 0
```

3. **产物路径**：<!-- 截图/JSON，放进 docs/evidence/<组>/ 并在 docs/evidence/README.md 登记 -->

## 自检

- [ ] `python3 schemas/validate.py --selftest` 通过
- [ ] `python3 tools/ci/check-links.py` 0 断链（改了文档时）
- [ ] 跑过 L1（`hot.sh`）或 L2（`demo-flow.sh`），并在上面贴了结果
- [ ] 没有提交任何密钥 / Token / Cookie（证据里的 token 已脱敏）
- [ ] 没有并发跑 demo，没有覆盖 `docs/evidence/` 里已发布的证据
- [ ] `git status --short` 干净

## 界面改动（UI 类必填）

| 改之前 | 改之后 |
| --- | --- |
|  |  |

## 备注

<!-- 已知限制、后续待办、需要拍板的事 -->
