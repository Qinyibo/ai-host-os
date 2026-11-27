#!/usr/bin/env python3
"""check-links.py —— 全仓 Markdown 相对链接自检（0 断链才算过）。

用法:
    python3 tools/ci/check-links.py            # 扫全仓，报告断链，退出码 1 表示有断链
    python3 tools/ci/check-links.py --quiet    # 只打印汇总

检查范围：
  - `[文字](目标)` 与 `![图](路径)` 两种语法（含行内，不解析代码块里的示例）
  - 相对路径按「所在 md 文件所在目录」解析；`#锚点` 只校验文件存在
  - 跳过 http(s)、mailto、纯锚点
不检查：远程链接是否可访问（离线环境不可靠），以及锚点是否真的存在。
"""
import os
import re
import sys

ROOT = os.path.dirname(os.path.dirname(os.path.dirname(os.path.abspath(__file__))))
SKIP_DIRS = {".git", "out", "node_modules", "__pycache__", ".pytest_cache"}
LINK_RE = re.compile(r"!?\[[^\]]*\]\(([^)\s]+)(?:\s+\"[^\"]*\")?\)")
FENCE_RE = re.compile(r"^(```|~~~)")


def iter_md():
    for dirpath, dirnames, filenames in os.walk(ROOT):
        dirnames[:] = [d for d in dirnames if d not in SKIP_DIRS]
        for fn in filenames:
            if fn.endswith(".md"):
                yield os.path.join(dirpath, fn)


def strip_code_fences(text):
    """把围栏代码块里的内容换成空行，避免示例里的假链接被误报。"""
    out, in_fence = [], False
    for line in text.splitlines():
        if FENCE_RE.match(line.strip()):
            in_fence = not in_fence
            out.append("")
            continue
        out.append("" if in_fence else line)
    return "\n".join(out)


def main():
    quiet = "--quiet" in sys.argv
    total_links = 0
    broken = []
    for md in iter_md():
        rel_md = os.path.relpath(md, ROOT)
        with open(md, encoding="utf-8", errors="replace") as fh:
            text = strip_code_fences(fh.read())
        for lineno, line in enumerate(text.splitlines(), 1):
            for target in LINK_RE.findall(line):
                t = target.strip()
                if not t or t.startswith(("#", "http://", "https://", "mailto:", "ftp://")):
                    continue
                total_links += 1
                path_part = t.split("#", 1)[0]
                if not path_part:          # 纯锚点
                    continue
                candidate = os.path.normpath(os.path.join(os.path.dirname(md), path_part))
                if not os.path.exists(candidate):
                    broken.append((rel_md, lineno, t))

    if not quiet:
        for rel_md, lineno, target in broken:
            print(f"  断链 {rel_md}:{lineno} -> {target}")
    print(f"检查了 {total_links} 条相对链接（{len(broken)} 条断链）")
    if broken:
        return 1
    print("PASS 0 断链")
    return 0


if __name__ == "__main__":
    sys.exit(main())
