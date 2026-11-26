#!/usr/bin/env bash
set -uo pipefail
KEY=/srv/ai-host-os/hot/id_ed25519
SSH="ssh -i $KEY -p 2224 -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o ConnectTimeout=6 -o LogLevel=ERROR root@127.0.0.1"
SCP="scp -q -i $KEY -P 2224 -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null"
$SSH 'pkill -f "foot" 2>/dev/null; sleep 2
su -s /bin/bash ai-shell -c "export XDG_RUNTIME_DIR=/run/ai-shell WAYLAND_DISPLAY=wayland-1 HOME=/var/lib/ai-shell; grim -o Virtual-1 /tmp/ui-shot.png" >/dev/null 2>&1
echo shot-ok; ls -l /tmp/ui-shot.png' 2>&1
$SCP root@127.0.0.1:/tmp/ui-shot.png /mnt/d/AI-Host-OS/docs/evidence/ui/desktop-icons.png
python3 /mnt/d/AI-Host-OS/tools/qemu-ci/pixel-stats.py /mnt/d/AI-Host-OS/docs/evidence/ui/desktop-icons.png
