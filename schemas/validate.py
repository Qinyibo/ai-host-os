#!/usr/bin/env python3
"""/ai/* 契约校验器。

用法：
  python3 schemas/validate.py --list
  python3 schemas/validate.py --selftest                 # 校验 schemas/samples/ 下所有样例
  python3 schemas/validate.py --path /ai/tasks/summary --file /tmp/x.json
  python3 schemas/validate.py --path /ai/system/power --side write --file /tmp/p.json
  python3 schemas/validate.py --selftest --json          # 机器可读输出

退出码：0 全部通过；1 有失败；2 用法错误。
"""
from __future__ import annotations

import argparse
import json
import re
import sys
from pathlib import Path

SCHEMA_DIR = Path(__file__).resolve().parent
CONTRACTS = SCHEMA_DIR / "contracts.json"
SAMPLES = SCHEMA_DIR / "samples"

try:
    import jsonschema
    from jsonschema import Draft202012Validator
except ImportError:  # pragma: no cover
    print("需要 python3-jsonschema：apt-get install python3-jsonschema", file=sys.stderr)
    raise SystemExit(2)


# ---------------------------------------------------------------- schema 加载
_schema_cache: dict[Path, dict] = {}


def load_json(path: Path):
    if path not in _schema_cache:
        with path.open(encoding="utf-8") as fh:
            _schema_cache[path] = json.load(fh)
    return _schema_cache[path]


def _pointer(doc, pointer: str):
    node = doc
    if pointer in ("", "/"):
        return node
    for part in pointer.lstrip("/").split("/"):
        part = part.replace("~1", "/").replace("~0", "~")
        node = node[part]
    return node


def inline_refs(node, base_file: Path, stack: tuple[str, ...] = ()):
    """把 $ref 内联成自包含 schema（允许跨文件、允许 #/$defs 指针）。"""
    if isinstance(node, dict):
        ref = node.get("$ref")
        if isinstance(ref, str):
            file_part, _, pointer = ref.partition("#")
            target_file = (base_file.parent / file_part).resolve() if file_part else base_file
            key = f"{target_file}#{pointer}"
            if key in stack:
                raise RuntimeError(f"$ref 循环引用: {' -> '.join(stack + (key,))}")
            doc = load_json(target_file)
            sub = _pointer(doc, pointer)
            merged = inline_refs(sub, target_file, stack + (key,))
            # $ref 同层的其它键（如 description）合入
            extra = {k: inline_refs(v, base_file, stack) for k, v in node.items() if k != "$ref"}
            if extra:
                merged = {**merged, **extra}
            return merged
        return {k: inline_refs(v, base_file, stack) for k, v in node.items()}
    if isinstance(node, list):
        return [inline_refs(v, base_file, stack) for v in node]
    return node


def validator_for(rel: str) -> Draft202012Validator:
    path = (SCHEMA_DIR / rel).resolve()
    if not path.exists():
        raise FileNotFoundError(f"schema 不存在: {rel}")
    schema = inline_refs(load_json(path), path)
    Draft202012Validator.check_schema(schema)
    return Draft202012Validator(schema)


# ---------------------------------------------------------------- 文本契约
SNAPSHOT_HEADER = re.compile(
    r'^# snapshot space=(?P<space>sp_[0-9a-z_]{1,29}) url=\S+ '
    r'title="(?P<title>[^"]*)" nodes=(?P<nodes>\d+) tokens=(?P<tokens>\d+) '
    r'truncated=(?P<trunc>true|false)$'
)
SNAPSHOT_NODE = re.compile(r'^(?P<ref>e[1-9][0-9]{0,3}) (?P<role>[a-z]+) "(?P<name>[^"]{0,200})"'
                           r'(?: value="(?P<value>[^"]{0,200})")?$')
LOG_LINE = re.compile(r'^\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}Z (DEBUG|INFO|WARN|ERROR)\s+\S')


def check_snapshot(text: str) -> list[str]:
    errs: list[str] = []
    lines = [ln for ln in text.splitlines() if ln.strip()]
    if not lines:
        return ["snapshot 为空"]
    if not SNAPSHOT_HEADER.match(lines[0]):
        errs.append(f"首行快照头不合法: {lines[0][:120]}")
    seen: set[str] = set()
    declared = None
    m = SNAPSHOT_HEADER.match(lines[0])
    if m:
        declared = int(m.group("nodes"))
    count = 0
    for i, ln in enumerate(lines[1:], start=2):
        nm = SNAPSHOT_NODE.match(ln)
        if not nm:
            errs.append(f"第 {i} 行节点不合法: {ln[:120]}")
            continue
        ref = nm.group("ref")
        if ref in seen:
            errs.append(f"第 {i} 行 ref 重复: {ref}")
        seen.add(ref)
        count += 1
    if declared is not None and declared != count:
        errs.append(f"头部 nodes={declared} 与实际节点数 {count} 不一致")
    return errs


def check_task_log(text: str) -> list[str]:
    errs = []
    for i, ln in enumerate(text.splitlines(), start=1):
        if not ln.strip():
            continue
        if not LOG_LINE.match(ln):
            errs.append(f"第 {i} 行日志格式不合法: {ln[:120]}")
        elif len(ln.encode()) > 4096:
            errs.append(f"第 {i} 行超过 4KiB")
    return errs


def check_clipboard(text: str) -> list[str]:
    errs = []
    if "\x00" in text:
        errs.append("剪贴板文本不得包含 NUL")
    if len(text.encode()) > 65536:
        errs.append("剪贴板文本超过 64KiB")
    return errs


def check_ambient(text: str) -> list[str]:
    errs = []
    stripped = text.rstrip("\n")
    if "\n" in stripped:
        errs.append("ambient_message 必须是单行")
    if len(stripped) > 64:
        errs.append("ambient_message 超过 64 字符")
    if any(not (32 <= ord(ch) < 127) for ch in stripped):
        errs.append("ambient_message 只允许可打印 ASCII")
    return errs


TEXT_VALIDATORS = {
    "snapshot": check_snapshot,
    "task_log": check_task_log,
    "clipboard": check_clipboard,
    "ambient_message": check_ambient,
}


# ---------------------------------------------------------------- 契约表
def load_contracts() -> list[dict]:
    return load_json(CONTRACTS)["contracts"]


def path_to_regex(path: str) -> re.Pattern:
    out = []
    for part in re.split(r"(\{[a-z_]+\})", path):
        if part.startswith("{") and part.endswith("}"):
            out.append(r"[^/]+")
        else:
            out.append(re.escape(part))
    return re.compile("^" + "".join(out) + "$")


def find_contract(path: str) -> dict | None:
    for c in load_contracts():
        if path_to_regex(c["path"]).match(path):
            return c
    return None


def validate_doc(contract: dict, side: str, raw: str, name: str) -> list[str]:
    spec = contract.get(side)
    if not spec:
        return [f"{contract['path']} 没有 {side} 方向"]
    kind = spec["kind"]
    if kind == "json":
        try:
            doc = json.loads(raw)
        except json.JSONDecodeError as e:
            return [f"{name}: JSON 解析失败: {e}"]
        v = validator_for(spec["schema"])
        return [f"{name}: {'/'.join(str(p) for p in err.path) or '<root>'}: {err.message}"
                for err in sorted(v.iter_errors(doc), key=lambda e: list(e.path))]
    if kind == "text":
        return TEXT_VALIDATORS[spec["contract"]](raw)
    if kind == "jsonl":
        errs = []
        v = validator_for(spec["schema"])
        for i, ln in enumerate(raw.splitlines(), start=1):
            if not ln.strip():
                continue
            try:
                doc = json.loads(ln)
            except json.JSONDecodeError as e:
                errs.append(f"{name}:{i}: JSON 解析失败: {e}")
                continue
            for err in v.iter_errors(doc):
                errs.append(f"{name}:{i}: {err.message}")
        return errs
    return [f"未知 kind: {kind}"]


# ---------------------------------------------------------------- CLI
def cmd_list(contracts: list[dict]) -> int:
    print(f"{'mode':6} {'level':5} path")
    for c in contracts:
        sides = "+".join(k for k in ("read", "write", "reply", "append") if k in c)
        print(f"{c['mode']:6} {c['level']:5} {c['path']:45} [{sides}]")
    return 0


def cmd_selftest(as_json: bool) -> int:
    contracts = load_contracts()
    results = []
    ok = fail = 0
    for c in contracts:
        for side in ("read", "write", "reply", "append"):
            spec = c.get(side)
            if not spec:
                continue
            for sample in spec.get("samples", []):
                p = SAMPLES / sample
                if not p.exists():
                    results.append({"contract": c["path"], "side": side, "sample": sample,
                                    "ok": False, "errors": ["样例文件缺失"]})
                    fail += 1
                    continue
                raw = p.read_text(encoding="utf-8")
                errs = validate_doc(c, side, raw, sample)
                results.append({"contract": c["path"], "side": side, "sample": sample,
                                "ok": not errs, "errors": errs})
                if errs:
                    fail += 1
                else:
                    ok += 1
    if as_json:
        print(json.dumps({"ok": fail == 0, "passed": ok, "failed": fail, "results": results},
                         ensure_ascii=False, indent=2))
    else:
        for r in results:
            mark = "PASS" if r["ok"] else "FAIL"
            print(f"[{mark}] {r['contract']} ({r['side']}) ← {r['sample']}")
            for e in r["errors"]:
                print(f"        {e}")
        print(f"\n合计: {ok} 通过, {fail} 失败")
    return 0 if fail == 0 else 1


def cmd_negative(as_json: bool) -> int:
    """反例测试：证明 schema 真的在拒绝，而不是摆设。"""
    cases = load_json(SCHEMA_DIR / "negative_tests.json")
    results = []
    ok = fail = 0
    for case in cases:
        contract = find_contract(case["path"])
        if not contract:
            results.append({"name": case["name"], "ok": False, "errors": ["路径未注册"]})
            fail += 1
            continue
        errs = validate_doc(contract, case["side"], json.dumps(case["doc"], ensure_ascii=False),
                            case["name"])
        hit = any(case["expect"] in e for e in errs)
        good = bool(errs) and hit
        results.append({"name": case["name"], "ok": good,
                        "errors": [] if good else (errs or ["该文档竟然通过了校验"])})
        ok += good
        fail += (not good)
    if as_json:
        print(json.dumps({"ok": fail == 0, "passed": ok, "failed": fail, "results": results},
                         ensure_ascii=False, indent=2))
    else:
        for r in results:
            print(f"[{'PASS' if r['ok'] else 'FAIL'}] 拒绝: {r['name']}")
            for e in r["errors"]:
                print(f"        {e}")
        print(f"\n反例合计: {ok} 被正确拒绝, {fail} 未拒绝")
    return 0 if fail == 0 else 1


def main(argv: list[str]) -> int:
    ap = argparse.ArgumentParser(description="/ai/* 契约校验器")
    ap.add_argument("--list", action="store_true")
    ap.add_argument("--selftest", action="store_true")
    ap.add_argument("--negative", action="store_true")
    ap.add_argument("--path")
    ap.add_argument("--side", default="read", choices=["read", "write", "reply", "append"])
    ap.add_argument("--file")
    ap.add_argument("--json", action="store_true")
    a = ap.parse_args(argv)

    if a.list:
        return cmd_list(load_contracts())
    if a.selftest:
        return cmd_selftest(a.json)
    if a.negative:
        return cmd_negative(a.json)
    if a.path and a.file:
        c = find_contract(a.path)
        if not c:
            print(f"未注册的路径: {a.path}", file=sys.stderr)
            return 2
        raw = Path(a.file).read_text(encoding="utf-8")
        errs = validate_doc(c, a.side, raw, a.file)
        if a.json:
            print(json.dumps({"ok": not errs, "errors": errs}, ensure_ascii=False, indent=2))
        else:
            print(f"{a.path} ({a.side}): {'PASS' if not errs else 'FAIL'}")
            for e in errs:
                print(f"  {e}")
        return 0 if not errs else 1
    ap.print_help()
    return 2


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
