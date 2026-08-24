#!/bin/bash
# GyrOS: Inject LightDM autologin-user (casper username is unknown at image build)
# Session/greeter stay in /etc/lightdm/lightdm.conf.d/50-gyros.conf

USERNAME=$(getent passwd | awk -F: '$3 >= 1000 && $3 < 60000 {print $1; exit}')

if [ -n "$USERNAME" ]; then
    mkdir -p /etc/lightdm/lightdm.conf.d
    cat > /etc/lightdm/lightdm.conf.d/60-gyros-autologin-user.conf << LIGHTDMCONF
[Seat:*]
autologin-user=$USERNAME
LIGHTDMCONF
fi
