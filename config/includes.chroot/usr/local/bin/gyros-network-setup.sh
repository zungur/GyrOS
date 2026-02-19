#!/bin/bash
# GyrOS: Ensure network interfaces are connected at boot
# NetworkManager.conf already sets managed=true globally
set -euo pipefail

# Wait for NetworkManager to be ready
for i in {1..30}; do
    if systemctl is-active --quiet NetworkManager; then
        break
    fi
    sleep 1
done
sleep 2

# Connect any disconnected ethernet interfaces
INTERFACES=$(ip link show | grep -E "^[0-9]+: (eth|en|ens)" | cut -d: -f2 | tr -d ' ' || echo "")
for iface in $INTERFACES; do
    if nmcli device status 2>/dev/null | grep -q "$iface.*disconnected"; then
        nmcli device connect "$iface" 2>/dev/null || true
    fi
done
