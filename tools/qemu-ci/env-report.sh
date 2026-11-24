#!/usr/bin/env bash
# 记录构建环境版本证据（install-deps.sh 之后运行）。
# 输出会被 docs/BUILD-ENV.md 引用，也是汇报里的"版本证据"。
set -uo pipefail

echo "=== host ==="
. /etc/os-release
echo "distro=${PRETTY_NAME}"
echo "kernel=$(uname -r)"
echo "nproc=$(nproc)"
echo "mem_total_mb=$(awk '/MemTotal/{printf "%d", $2/1024}' /proc/meminfo)"
echo "root_free=$(df -h / | awk 'NR==2{print $4}')"
echo "writable_mnt_d=$(test -w /mnt/d/AI-Host-OS && echo yes || echo no)"

echo
echo "=== tool versions ==="
for t in qemu-system-x86_64 qemu-img podman buildah debootstrap python3 git jq make mkfs.ext4 mkfs.vfat sgdisk parted losetup; do
  if command -v "$t" >/dev/null 2>&1; then
    case "$t" in
      podman)         v=$(podman --version 2>/dev/null) ;;
      buildah)        v=$(buildah --version 2>/dev/null) ;;
      debootstrap)    v=$(debootstrap --version 2>/dev/null) ;;
      python3)        v=$(python3 --version 2>&1) ;;
      qemu-img)       v=$(qemu-img --version | head -1) ;;
      losetup)        v=$(losetup --version 2>&1 | head -1) ;;
      *)              v=$("$t" --version 2>&1 | head -1) ;;
    esac
    printf '%-22s %s\n' "$t" "$v"
  else
    printf '%-22s MISSING\n' "$t"
  fi
done

echo
echo "=== python libs ==="
python3 - <<'PY'
import importlib
for m in ("jsonschema", "jinja2"):
    try:
        mod = importlib.import_module(m)
        print(f"{m:12s} {getattr(mod, '__version__', '?')}")
    except Exception as e:  # noqa: BLE001
        print(f"{m:12s} MISSING ({e})")
PY

echo
echo "=== OVMF firmware ==="
if [ -f /usr/share/OVMF/OVMF_CODE_4M.fd ]; then
  ls -l /usr/share/OVMF/OVMF_CODE_4M.fd /usr/share/OVMF/OVMF_VARS_4M.fd 2>/dev/null
else
  find /usr/share -maxdepth 3 -name 'OVMF*_4M.fd' 2>/dev/null | head -5
fi

echo
echo "=== loop / cgroup / podman ==="
echo "free_loop=$(losetup -f 2>&1)"
echo "cgroup_mount_type=$(stat -fc %T /sys/fs/cgroup 2>&1)"
echo "cgroup_controllers=$(cat /sys/fs/cgroup/cgroup.controllers 2>/dev/null || echo 'n/a')"
podman info --format '{{.Store.GraphDriverName}}' 2>&1 | tail -2
echo "podman_cgroup_version=$(podman info --format '{{.Host.CgroupVersion}}' 2>&1 | tail -1)"
