#!/usr/bin/env python3
"""把 guest 串口日志解析成 metrics.json + summary.md，并按 RFC §1.3 的 KPI 做初步对照。

用法: parse-report.py <run-dir>
"""
from __future__ import annotations

import json
import re
import sys
from pathlib import Path

BOOT_RE = re.compile(
    r"Startup finished in\s+(?:([\d.]+)(ms|s|min)\s+\(firmware\)\s*\+\s*)?"
    r"(?:([\d.]+)(ms|s|min)\s+\(loader\)\s*\+\s*)?"
    r"(?:([\d.]+)(ms|s|min)\s+\(kernel\)\s*\+\s*)?"
    r"([\d.]+)(ms|s|min)\s+\(userspace\)\s*=\s*([\d.]+)(ms|s|min)"
)


def to_seconds(value: str, unit: str) -> float:
    v = float(value)
    return {"ms": v / 1000.0, "s": v, "min": v * 60.0}[unit]


def parse_sections(text: str) -> dict[str, list[str]]:
    """把 ===AI_CI_REPORT_BEGIN=== ... END 之间按 '## name' 切段。"""
    m = re.search(r"===AI_CI_REPORT_BEGIN===(.*?)===AI_CI_REPORT_END===", text, re.S)
    if not m:
        return {}
    body = m.group(1)
    sections: dict[str, list[str]] = {}
    current = "_preamble"
    sections[current] = []
    for raw_line in body.splitlines():
        # 串口日志带内核前缀 "[   91.71] collect.sh[314]: "
        line = re.sub(r"^\[\s*[\d.]+\]\s+\S+:\s?", "", raw_line).rstrip()
        if line.startswith("## "):
            current = line[3:].strip()
            sections.setdefault(current, [])
        else:
            sections.setdefault(current, []).append(line)
    return sections


def main() -> int:
    if len(sys.argv) != 2:
        print(__doc__, file=sys.stderr)
        return 2
    run_dir = Path(sys.argv[1])
    serial = run_dir / "serial.log"
    if not serial.exists():
        print(f"缺少 {serial}", file=sys.stderr)
        return 1
    text = serial.read_text(encoding="utf-8", errors="replace")
    sec = parse_sections(text)

    metrics: dict = {"run_id": run_dir.name}

    meta_path = run_dir / "qemu-meta.json"
    if meta_path.exists():
        metrics.update(json.loads(meta_path.read_text()))

    # ---- boot ----
    boot_raw = " ".join(sec.get("systemd-analyze", [])).strip()
    bm = BOOT_RE.search(" ".join(sec.get("systemd-analyze", [])))
    boot = {"raw": boot_raw}
    if bm:
        for idx, key in enumerate(("firmware", "loader", "kernel")):
            v, u = bm.group(idx * 2 + 1), bm.group(idx * 2 + 2)
            boot[f"{key}_s"] = round(to_seconds(v, u), 3) if v else None
        boot["userspace_s"] = round(to_seconds(bm.group(7), bm.group(8)), 3)
        boot["total_s"] = round(to_seconds(bm.group(9), bm.group(10)), 3)
    metrics["boot"] = boot

    # ---- memory ----
    mem = {}
    for line in sec.get("free -m", []):
        if line.startswith("Mem:"):
            parts = line.split()[2:]  # 去掉 "Mem:" 和 "total"
            # 实际格式: Mem: total used free shared buff/cache available
            nums = line.split()[1:]
            keys = ["total_mb", "used_mb", "free_mb", "shared_mb", "buff_cache_mb", "available_mb"]
            mem.update(dict(zip(keys, (int(x) for x in nums[:6]))))
        elif line.startswith("Swap:"):
            nums = line.split()[1:]
            mem["swap_total_mb"] = int(nums[0])
            mem["swap_used_mb"] = int(nums[1])
    metrics["memory"] = mem

    # ---- journal ----
    for line in sec.get("journald errors (this boot, priority<=err)", []):
        if line.startswith("journal_err_lines="):
            metrics["journal_err_lines"] = int(line.split("=", 1)[1])
    jlines = [ln for ln in sec.get("journald errors (this boot, priority<=err)", [])
              if ln.strip() and not ln.startswith("journal_err_lines=")
              and not re.fullmatch(r"-{5,}", ln.strip())]
    metrics["journal_err_sample"] = jlines[:10]

    # ---- firmware / efi ----
    fw = {}
    for line in sec.get("firmware / efi", []):
        if "=" in line:
            k, v = line.split("=", 1)
            fw[k.strip()] = v.strip()
    metrics["firmware"] = fw

    # ---- failed units ----
    failed = []
    for ln in sec.get("failed units", []):
        s = ln.strip()
        if not s or re.fullmatch(r"-{5,}", s) or s.startswith("0 loaded"):
            continue
        failed.append(s)
    metrics["failed_units"] = failed

    # ---- slices ----
    slices = {}
    for line in sec.get("memory cgroup limits", []):
        mm = re.match(r"^(\S+)\s+max=(\S+)\s+current=(\S+)", line.strip())
        if mm:
            slices[mm.group(1)] = {"max": mm.group(2), "current": mm.group(3)}
    metrics["slices"] = slices

    # ---- uptime ----
    for line in sec.get("boot time (kernel)", []):
        if line.startswith("uptime_sec="):
            metrics["uptime_sec"] = int(line.split("=", 1)[1])
        if line.startswith("btime="):
            metrics["btime"] = line

    # ---- KPI 对照（RFC §1.3，4GB 机）----
    kpi = {}
    boot_total = boot.get("total_s")
    kpi["cold_boot_le_5s"] = {
        "target": "<= 5s (SSD 真机)",
        "actual_s": boot_total,
        "pass": (boot_total is not None and boot_total <= 5.0),
        "note": "QEMU/KVM 实测，非真机 SSD；引导层为 systemd-boot 直启",
    }
    used = mem.get("used_mb")
    kpi["idle_ram_le_280mb"] = {
        "target": "<= 280MB (无头空载)",
        "actual_mb": used,
        "pass": (used is not None and used <= 280),
        "note": "尚未加载 dsh / ai-fused / 浏览器池，仅系统底座空载",
    }
    metrics["kpi"] = kpi

    (run_dir / "metrics.json").write_text(json.dumps(metrics, ensure_ascii=False, indent=2),
                                          encoding="utf-8")

    # ---- summary.md ----
    bb = metrics["boot"]
    def mark(ok):
        return "PASS" if ok else "FAIL"

    lines = [
        f"# QEMU-CI 运行报告 `{run_dir.name}`",
        "",
        f"- 加速器: `{metrics.get('accel', '?')}`  内存: **{metrics.get('mem_mb', '?')} MB**  vCPU: 2",
        f"- 宿主侧启动到探针就绪: **{metrics.get('wall_to_ready_s', '?')} s**",
        f"- 串口日志: `serial.log`  截屏: `screen.png`  原始命令: `qemu.cmd.txt`",
        "",
        "## 开机耗时（systemd-analyze）",
        "",
        "| 阶段 | 秒 |",
        "| --- | --- |",
        f"| firmware (OVMF) | {bb.get('firmware_s') if bb.get('firmware_s') is not None else '-'} |",
        f"| loader (systemd-boot) | {bb.get('loader_s') if bb.get('loader_s') is not None else '-'} |",
        f"| kernel | {bb.get('kernel_s') if bb.get('kernel_s') is not None else '-'} |",
        f"| userspace (systemd) | {bb.get('userspace_s') if bb.get('userspace_s') is not None else '-'} |",
        f"| **合计** | **{bb.get('total_s') if bb.get('total_s') is not None else '-'}** |",
        "",
        "> firmware / loader 两段在 OVMF + systemd-boot 组合下取不到（efivars 里没有 "
        "`LoaderTimeInitUSec`），因此合计只含 kernel + userspace；宿主侧从 QEMU 启动到探针就绪的"
        f"实际耗时见 `qemu-meta.json`（本次 {metrics.get('wall_to_ready_s', '?')}s，含 3s timer 延迟）。",
        "",
        "## 内存",
        "",
        "| 项 | MB |",
        "| --- | --- |",
        f"| 总内存 | {mem.get('total_mb', '-')} |",
        f"| 已用 | {mem.get('used_mb', '-')} |",
        f"| 可用 | {mem.get('available_mb', '-')} |",
        f"| swap（zram） | {mem.get('swap_used_mb', '-')} / {mem.get('swap_total_mb', '-')} |",
        "",
        "## 健康",
        "",
        f"- journald priority<=err 行数: **{metrics.get('journal_err_lines', '?')}**",
        f"- 失败单元: {', '.join(metrics.get('failed_units') or []) or '无'}",
        "",
        "## cgroups v2 资源树",
        "",
        "| slice | MemoryMax | 当前 |",
        "| --- | --- | --- |",
    ]
    for name, info in slices.items():
        lines.append(f"| {name} | {info['max']} | {info['current']} |")

    lines += [
        "",
        "## KPI 对照（RFC §1.3，4GB 老机目标）",
        "",
        "| KPI | 目标 | 实测 | 结论 | 备注 |",
        "| --- | --- | --- | --- | --- |",
        f"| 冷启动到服务就绪 | {kpi['cold_boot_le_5s']['target']} | "
        f"{kpi['cold_boot_le_5s']['actual_s']} s | {mark(kpi['cold_boot_le_5s']['pass'])} | "
        f"{kpi['cold_boot_le_5s']['note']} |",
        f"| 无头空载内存 | {kpi['idle_ram_le_280mb']['target']} | "
        f"{kpi['idle_ram_le_280mb']['actual_mb']} MB | {mark(kpi['idle_ram_le_280mb']['pass'])} | "
        f"{kpi['idle_ram_le_280mb']['note']} |",
        "",
        "## journald 错误样例",
        "",
        "```",
        *(metrics["journal_err_sample"] or ["(无)"]),
        "```",
        "",
    ]
    (run_dir / "summary.md").write_text("\n".join(lines), encoding="utf-8")
    print(json.dumps({"metrics": str(run_dir / "metrics.json"),
                      "summary": str(run_dir / "summary.md"),
                      "boot_total_s": boot.get("total_s"),
                      "used_mb": mem.get("used_mb"),
                      "kpi_pass": all(v["pass"] for v in kpi.values())}, ensure_ascii=False))
    return 0


if __name__ == "__main__":
    sys.exit(main())
