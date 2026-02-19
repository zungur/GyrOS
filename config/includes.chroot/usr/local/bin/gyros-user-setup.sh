#!/bin/bash
# GyrOS: Configure live user for power management and sudo access
# This script runs at boot to ensure the live user has proper permissions

# Get first normal user (UID >= 1000, created by casper)
USERNAME=$(getent passwd | awk -F: '$3 >= 1000 && $3 < 60000 {print $1; exit}')

if [ -n "$USERNAME" ]; then
    # Add user to sudo group for administrative access
    usermod -aG sudo "$USERNAME" 2>/dev/null || true
    
    # Add user to groups needed for power management and hardware access
    for group in power plugdev video audio netdev; do
        if getent group "$group" > /dev/null 2>&1; then
            usermod -aG "$group" "$USERNAME" 2>/dev/null || true
        fi
    done
    
    # Ensure user has a valid login shell
    usermod -s /bin/bash "$USERNAME" 2>/dev/null || true
    
    echo "GyrOS: User $USERNAME configured with sudo and power management access"
fi
