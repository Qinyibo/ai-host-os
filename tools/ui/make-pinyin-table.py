#!/usr/bin/env python3
"""make-pinyin-table.py —— 生成页面内拼音兜底用的紧凑码表（只有「音节 → 常用字」）

为什么需要：Q3b 实测 Chromium 131（Playwright 构建）即使带 --enable-wayland-ime、
输入框真的聚焦，也不会调用 `zwp_text_input_manager_v3.get_text_input`（WAYLAND_DEBUG 里 0 次），
所以系统输入法在这两个输入框里用不了。这一层是我们自己的页面内兜底，只作用于
「搜索框」和「跟 AI 说」两个框，不碰第三方应用、不依赖系统 IME。

数据来源（都可商用）：
  - 汉字拼音：pypinyin（MIT，https://github.com/mozillazg/python-pinyin ，Debian 包 python3-pypinyin）
  - 常用字范围：GB2312（6763 字）——只收 GB2312 里的字，避免生僻字挤掉常用字
  - 候选排序：Jieba 词频（Apache-2.0，https://github.com/fxsjy/jieba 的 dict.txt）。
    没有 jieba 时退化为 GB2312 码位顺序（并在表头标注），不自己编频率数据。

产物：os-image/ui/pinyin-table.js —— `window.AI_PINYIN_TABLE = {音节: "候选字串(≤9)"}`
体积目标 < 20KB（410 个音节 × 9 字），首屏不加载，第一次在框里打字时才注入。
"""
import json
import os
import sys

MAX_CAND = 9


def load_freq() -> dict:
    """Jieba 词频：{char: freq}。取不到就返回空 dict。"""
    for path in ("/usr/share/jieba/dict.txt", "/usr/share/jieba/dict.txt.big",
                 "/usr/lib/python3/dist-packages/jieba/dict.txt"):
        if not os.path.exists(path):
            continue
        freq = {}
        with open(path, encoding="utf-8", errors="ignore") as f:
            for line in f:
                parts = line.split()
                if len(parts) >= 2 and len(parts[0]) == 1:
                    try:
                        freq[parts[0]] = int(parts[1])
                    except ValueError:
                        continue
        if freq:
            print(f"# 词频来源：{path}（{len(freq)} 个单字）", file=sys.stderr)
            return freq
    print("# 没有 jieba 词频，候选按 GB2312 码位顺序", file=sys.stderr)
    return {}


def gb2312_chars() -> list:
    out = []
    for hi in range(0xB0, 0xF8):
        for lo in range(0xA1, 0xFF):
            try:
                ch = bytes([hi, lo]).decode("gb2312")
            except UnicodeDecodeError:
                continue
            out.append(ch)
    return out


def main() -> None:
    from pypinyin import lazy_pinyin

    freq = load_freq()
    table: dict = {}
    for ch in gb2312_chars():
        if not ("\u4e00" <= ch <= "\u9fff"):
            continue
        syl = lazy_pinyin(ch)[0]
        if not syl.isascii() or not syl.isalpha():
            continue
        table.setdefault(syl, []).append(ch)

    for syl, chars in table.items():
        if freq:
            chars.sort(key=lambda c: (-freq.get(c, 0), c))
        table[syl] = "".join(chars[:MAX_CAND])

    here = os.path.dirname(os.path.abspath(__file__))
    root = os.path.abspath(os.path.join(here, "..", ".."))
    out = os.path.join(root, "os-image", "ui", "pinyin-table.js")
    header = (
        "// pinyin-table.js —— 页面内拼音兜底的码表（音节 → 最多 9 个常用字）\n"
        "// 生成：python3 tools/ui/make-pinyin-table.py（不要手改）\n"
        "// 数据出处：拼音 pypinyin(MIT, https://github.com/mozillazg/python-pinyin)；\n"
        "//           字集 GB2312；候选排序 Jieba 词频(Apache-2.0, https://github.com/fxsjy/jieba)。\n"
        "// 边界：只供我们自己的搜索框/AI 框做兜底，不替代系统输入法，也不注入第三方应用。\n"
    )
    body = "window.AI_PINYIN_TABLE = " + json.dumps(table, ensure_ascii=False, sort_keys=True) + ";\n"
    with open(out, "w", encoding="utf-8") as f:
        f.write(header + body)
    print(f"{out}  {len(table)} 个音节  {os.path.getsize(out)} bytes", file=sys.stderr)


if __name__ == "__main__":
    main()
