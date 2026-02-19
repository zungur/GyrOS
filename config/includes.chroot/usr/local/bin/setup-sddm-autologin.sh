#!/bin/bash
# GyrOS: Configure SDDM autologin for live session
# This script runs at boot before SDDM starts

# Get first normal user (UID >= 1000, created by casper)
USERNAME=$(getent passwd | awk -F: '$3 >= 1000 && $3 < 60000 {print $1; exit}')

if [ -n "$USERNAME" ]; then
    mkdir -p /etc/sddm.conf.d
    cat > /etc/sddm.conf.d/autologin.conf << SDDMCONF
[Autologin]
User=$USERNAME
Session=lxqt
Relogin=false
SDDMCONF
    
    # Also update main sddm.conf
    cat > /etc/sddm.conf << SDDMCONF
[Autologin]
User=$USERNAME
Session=lxqt
Relogin=false

[Theme]
Current=

[Users]
MaximumUid=60000
MinimumUid=1000
SDDMCONF
fi
