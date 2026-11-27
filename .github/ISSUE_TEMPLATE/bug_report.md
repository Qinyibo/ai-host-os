---
name: Bug 报告
about: 有东西坏了 / 和文档写的不一样
title: "[bug] "
labels: bug
---

## 现象

<!-- 一句话说清：做了什么，看到什么，和期望差在哪 -->

## 复现步骤

1.
2.
3.

## 期望结果

<!-- 你认为应该发生什么；如果文档里写了，贴那一句 -->

## 环境

| 项 | 值 |
| --- | --- |
| 宿主 / WSL 发行版 | （例：Windows 11 + `ai-host-build`，Ubuntu 24.04） |
| 镜像 sha256 | （`sha256sum /srv/ai-host-os/images/ai-host-os-demo.img` 的前 16 位即可） |
| run-id | （`out/demo-<时间戳>/` 的目录名，或 `git rev-parse --short HEAD`） |
| 是否带 KVM | （`ls -l /dev/kvm`） |

## 日志 / 截图

<!--
请贴路径或关键几行，不要只贴一张图：
  - 六幕：/srv/ai-host-os/logs/demo-*.log、out/demo-<run-id>/demo-flow.json 的 fails
  - 桌面：/srv/ai-host-os/run/demo/serial.log、guest 里 journalctl -u ai-shell-kiosk
  - 一键 demo：/srv/ai-host-os/logs/run-local-*.log
-->

## 你已经排除的可能

<!-- 可选：避免重复排查（例：已确认 /dev/kvm 在、2224 没被占） -->
