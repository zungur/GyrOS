# shellcheck shell=bash
# Fedora's livesys and Xfce session scripts create and configure liveuser.
# Keep their LightDM integration and use the existing GyrOS desktop defaults.
printf 'livesys_session="xfce"\n' > /etc/sysconfig/livesys
printf 'gyros\n' > /etc/hostname
# Keep the user's autologin and panel initialization. Omit the absent installer.
sed -i '/^# Show harddisk install/,$d' /usr/libexec/livesys/sessions.d/livesys-xfce
rm -f /etc/xdg/autostart/org.mageia.dnfdragora-updater.desktop
cat >> /var/lib/livesys/livesys-session-extra <<'LIVE_SESSION'
hostnamectl set-hostname gyros
passwd -l root
LIVE_SESSION
systemctl set-default graphical.target
systemctl enable livesys.service livesys-late.service lightdm.service NetworkManager.service firewalld.service
systemctl mask swap.target dev-zram0.swap systemd-zram-setup@.service \
    sleep.target suspend.target hibernate.target hybrid-sleep.target suspend-then-hibernate.target \
    cups.service cups.socket cups.path bluetooth.service systemd-pstore.service
systemctl mask avahi-daemon.service avahi-daemon.socket ModemManager.service debug-shell.service
ln -sfn /dev/null /etc/systemd/zram-generator.conf
sed -i 's/^DefaultZone=.*/DefaultZone=gyros/' /etc/firewalld/firewalld.conf
# The upstream config relaxes execmod for other desktops. Xfce has no such requirement.
setsebool -P selinuxuser_execmod 0
