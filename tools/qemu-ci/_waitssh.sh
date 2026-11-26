#!/usr/bin/env bash
set -uo pipefail
K=/srv/ai-host-os/hot/id_ed25519
for i in $(seq 1 40); do
  if ssh -i "$K" -p 2224 -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o ConnectTimeout=3 root@127.0.0.1 true 2>/dev/null; then
    echo SSH_OK
    exit 0
  fi
  sleep 3
done
echo SSH_FAIL
tail -6 /srv/ai-host-os/run/ui/serial.log
