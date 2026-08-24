#!/bin/bash
# Apply GyrOS wallpaper to every xfdesktop monitor after the session starts.
# xfdesktop 4.20 stores last-image per output name (monitoreDP-1, monitorHDMI-1, …).

IMG=/usr/share/backgrounds/gyros-wallpaper.png
CHANNEL=xfce4-desktop

if [ ! -f "$IMG" ]; then
    exit 0
fi

apply_existing() {
    props=$(xfconf-query -c "$CHANNEL" -l 2>/dev/null | grep last-image || true)
    if [ -z "$props" ]; then
        return 1
    fi
    echo "$props" | while read -r p; do
        [ -n "$p" ] || continue
        xfconf-query -c "$CHANNEL" -p "$p" -s "$IMG"
        style=${p%/last-image}/image-style
        xfconf-query -c "$CHANNEL" -p "$style" -t int -s 5 --create 2>/dev/null \
            || xfconf-query -c "$CHANNEL" -p "$style" -s 5
        path=${p%/last-image}/image-path
        if xfconf-query -c "$CHANNEL" -p "$path" >/dev/null 2>&1; then
            xfconf-query -c "$CHANNEL" -p "$path" -s "$IMG"
        fi
    done
    return 0
}

seed_monitor() {
    name=$1
    base="/backdrop/screen0/monitor${name}"
    xfconf-query -c "$CHANNEL" -p "${base}/workspace0/last-image" -n -t string -s "$IMG" 2>/dev/null \
        || xfconf-query -c "$CHANNEL" -p "${base}/workspace0/last-image" -t string -s "$IMG" --create
    xfconf-query -c "$CHANNEL" -p "${base}/workspace0/image-style" -t int -s 5 --create 2>/dev/null \
        || xfconf-query -c "$CHANNEL" -p "${base}/workspace0/image-style" -s 5
    xfconf-query -c "$CHANNEL" -p "${base}/last-image" -n -t string -s "$IMG" 2>/dev/null \
        || xfconf-query -c "$CHANNEL" -p "${base}/last-image" -t string -s "$IMG" --create
    xfconf-query -c "$CHANNEL" -p "${base}/image-style" -t int -s 5 --create 2>/dev/null \
        || xfconf-query -c "$CHANNEL" -p "${base}/image-style" -s 5
}

for i in 1 2 3 4 5 6; do
    if apply_existing; then
        exit 0
    fi
    sleep 1
done

if command -v xrandr >/dev/null 2>&1; then
    xrandr --query 2>/dev/null | awk '/ connected/{print $1}' | while read -r out; do
        [ -n "$out" ] || continue
        seed_monitor "$out"
    done
fi

for name in 0 Virtual-1 Virtual1 eDP-1 eDP-2 HDMI-1 HDMI-2 HDMI-A-1 DP-1 DP-2 DisplayPort-0; do
    seed_monitor "$name"
done

apply_existing || true
exit 0
