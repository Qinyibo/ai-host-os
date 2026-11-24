#!/usr/bin/env bash
# 测国内 Ubuntu 镜像真实下载速率（每个源 12 秒窗口）。
set -uo pipefail
PATH_REL="pool/main/l/linux/linux-modules-6.8.0-31-generic_6.8.0-31.31_amd64.deb"
for base in \
  https://mirrors.tuna.tsinghua.edu.cn/ubuntu \
  https://mirrors.aliyun.com/ubuntu \
  https://mirrors.ustc.edu.cn/ubuntu \
  https://mirrors.huaweicloud.com/ubuntu \
  https://mirrors.bfsu.edu.cn/ubuntu ; do
  url="$base/$PATH_REL"
  out=$(timeout 14 curl -sS -L -o /tmp/speedtest.deb \
        -w '%{http_code} %{speed_download} %{size_download}' \
        --max-time 12 "$url" 2>&1 | tail -1)
  printf '%-45s %s\n' "$base" "$out"
  rm -f /tmp/speedtest.deb
done
