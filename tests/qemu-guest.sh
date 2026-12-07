#!/usr/bin/env bash
# Run from the Xfce terminal in the stock production image.
set -euo pipefail

base=$1
phase=$2
firmware=$3
mor=$4
iommu=$5
# The host retries the desktop launch until the guest check reports progress.
exec 9>"$XDG_RUNTIME_DIR/gyros-qemu-smoke.lock"
flock -n 9 || exit 0
exec > >(sudo tee /dev/ttyS0) 2>&1
trap 'echo "GYROS QEMU FAIL $phase at line $LINENO"' ERR

test "$(id -un)" = liveuser
pgrep -u "$(id -u)" -x xfce4-session >/dev/null
grep -Ex 'image=gyros-fedora45-x86_64(-hardened)?-[0-9]{8}T[0-9]{6}Z\.iso' /etc/gyros-build
if [[ $firmware == uefi ]]; then
    secure_boot=$(sudo od -An -tu1 -j4 -N1 /sys/firmware/efi/efivars/SecureBoot-*)
    test "$((secure_boot))" -eq 1
else
    test ! -d /sys/firmware/efi
fi
sudo verify-gyros
grep -Eq '^flags[[:space:]]*:.*[[:space:]]pti([[:space:]]|$)' /proc/cpuinfo
echo 'PASS Page-table isolation is active'
read -r cmdline < /proc/cmdline
if [[ $iommu == default ]]; then
    [[ " $cmdline " != *' iommu.strict='* ]]
    while IFS= read -r argument; do
        [[ " $cmdline " != *" $argument "* ]]
    done < /etc/gyros-iommu-args
    echo 'PASS Boot uses Fedora IOMMU defaults'
else
    strict=0
    if [[ $iommu == strict ]]; then
        strict=1
    fi
    [[ " $cmdline " == *" iommu.strict=$strict "* ]]
    compgen -G '/sys/kernel/iommu_groups/*/devices/*' >/dev/null
    iommu_log=$(sudo dmesg)
    grep -F 'Default domain type: Translated' <<< "$iommu_log"
    grep -F "DMA domain TLB invalidation policy: $iommu mode" <<< "$iommu_log"
    printf 'PASS Virtual IOMMU uses %s DMA invalidation\n' "$iommu"
fi
interface=$(LC_ALL=C nmcli -t -f DEVICE,TYPE,STATE device status |
    awk -F: '$2 == "ethernet" && $3 == "connected" {print $1; exit}')
test -n "$interface"
test "$(sudo firewall-cmd --get-zone-of-interface="$interface")" = gyros
echo 'PASS Virtual Ethernet is connected in the GyrOS firewall zone'
if [[ $mor == 1 && $phase == first ]]; then
    grep -Eq '(^| )gyros\.mor=1( |$)' /proc/cmdline
    sudo journalctl -b -u gyros-mor.service --no-pager
    systemctl is-active --quiet gyros-mor.service
    sudo verify-gyros-mor before
    sudo python3 - <<'PYTHON'
import errno
import runpy

mor = runpy.run_path("/usr/libexec/gyros-mor")
try:
    mor["write_variable"](mor["REQUEST"], 0)
except OSError as error:
    # efivarfs can map an EFI error for a locked variable to EINVAL.
    if error.errno not in {errno.EACCES, errno.EINVAL, errno.EPERM, errno.EROFS}:
        raise
    assert mor["read_variable"](mor["REQUEST"]) == 0x11
    assert mor["read_variable"](mor["LOCK"]) == 1
    print("PASS firmware reports MOR armed and the locked variable rejects a clear")
else:
    raise SystemExit("The locked MOR request accepted a clear")
PYTHON
else
    [[ " $cmdline " != *' gyros.mor=1 '* ]]
    test "$(systemctl show -p ActiveState --value gyros-mor.service)" = inactive
    echo 'PASS MOR service is inactive on the vanilla entry'
    if [[ $mor == 1 ]]; then
        # OVMF clears ClearMemory and preserves DisableAutoDetect in the same variable store.
        mor_state=$(sudo verify-gyros-mor after)
        printf '%s\n' "$mor_state"
        grep -Fxq 'MOR request: 0x10, lock: 0x00' <<< "$mor_state"
        echo 'PASS firmware cleared the MOR request bit and reset the lock across boots'
    fi
fi
python3 - <<'PYTHON'
import json
from pathlib import Path

browser = Path("/usr/share/librewolf")
policies = json.loads((browser / "distribution/policies.json").read_text())["policies"]
assert policies["DisableTelemetry"] is True
assert policies["HttpsOnlyMode"] == "enabled"
assert policies["ExtensionSettings"]["uBlock0@raymondhill.net"]["installation_mode"] == "normal_installed"
assert 'defaultPref("privacy.resistFingerprinting", true);' in (browser / "librewolf.cfg").read_text()
print("PASS LibreWolf privacy defaults are installed")
PYTHON
test "$(xdg-mime query default x-scheme-handler/https)" = librewolf.desktop

browser_rendered() {
    local window window_list
    local -a window_ids
    window_list=$(xprop -root _NET_CLIENT_LIST) || return 1
    window_list=${window_list#*#}
    read -ra window_ids <<< "${window_list//,/ }"
    for window in "${window_ids[@]}"; do
        if xprop -id "$window" _NET_WM_NAME 2>/dev/null | grep -Fq 'GyrOS browser smoke test'; then
            return 0
        fi
    done
    return 1
}

if [[ $phase == first ]]; then
    test -b /dev/sda
    test -b /dev/vda1
    test -b /dev/vda2
    if findmnt --source /dev/vda1; then
        echo 'Internal filesystem was mounted'
        exit 1
    fi
    touch "$HOME/.gyros-reboot-marker"
    printf 'GYROS QEMU READY TO UNPLUG\n'
    for ((attempt = 0; attempt < 45; attempt++)); do
        if curl -fsS "$base/unplugged" >/dev/null 2>&1; then
            break
        fi
        sleep 1
    done
    test "$attempt" -lt 45
    test ! -b /dev/sda
    if pgrep -u "$(id -u)" -x mousepad; then
        echo 'Mousepad was already running'
        exit 1
    fi
    mousepad &
    # Keep LibreWolf's HTTPS-Only and local network policies active during the check.
    browser_fixture=$(mktemp --suffix=.html)
    printf '<!doctype html><title>GyrOS browser smoke test</title><p>GyrOS</p>\n' > "$browser_fixture"
    exo-open --launch WebBrowser "file://$browser_fixture"
    for ((attempt = 0; attempt < 60; attempt++)); do
        if pgrep -u "$(id -u)" -x mousepad >/dev/null &&
            pgrep -u "$(id -u)" -x librewolf >/dev/null && browser_rendered; then
            break
        fi
        sleep 1
    done
    test "$attempt" -lt 60
else
    test ! -e "$HOME/.gyros-reboot-marker"
fi

echo "GYROS QEMU PASS $phase"
sudo systemctl poweroff
