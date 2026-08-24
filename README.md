# GyrOS

**Secure, RAM-only Ubuntu 26.04 LTS live image with automatic memory erasure.**

Residual disk and RAM state after power-off exposes prior activity. GyrOS boots from USB, runs only in volatile memory, and erases freed pages on shutdown (`init_on_free`), with neither persistence nor swap.

Download: **[Latest Release](https://github.com/zungur/GyrOS/releases/latest)**


![GyrOS Desktop](qemu-screenshot.png)


## Key Features

- **RAM-only operation**: the entire system loads into RAM at boot. Remove the USB and keep working.
- **Automatic memory wipe**: the kernel's `init_on_free=1` zeroes memory as it's freed during shutdown. Same proven approach as Tails OS.
- **UEFI Secure Boot**: boots with Microsoft-signed shim and Canonical-signed GRUB. No BIOS changes needed.
- **Hardened kernel**: boot parameters, sysctl tuning, and module blacklists lock down the attack surface.
- **CPU vulnerability mitigations**: Meltdown, Spectre, MDS, and L1TF mitigations enabled by default.
- **AppArmor enforced**: mandatory access control from first boot.
- **Suspend/hibernate blocked**: three independent layers prevent memory state from leaking to disk.
- **Unnecessary services masked**: apt timers, Bluetooth, printing, and related services cannot start.
- **XFCE desktop**: XFCE 4.20 on X11 (xfwm4, xfdesktop, Thunar), LightDM autologin. LibreWolf included.

## Quick Start

```bash
# Build the ISO (requires root on Ubuntu 26.04)
sudo ./build.sh

# Write to USB (unmount first; ~1.6G takes tens of seconds)
udisksctl unmount -b /dev/sdX1
sudo dd if=build/gyros-resolute-amd64.iso of=/dev/sdX bs=4M status=progress conv=fsync
```

### Build Modes

```bash
sudo ./build.sh           # Default: incremental build, zstd compression
sudo ./build.sh --fast    # Debug: cached chroot, lz4 compression
sudo ./build.sh --release # Release: full rebuild, xz max compression
```

### Customization

```bash
MIRROR=http://mirror.example.com/ubuntu sudo ./build.sh # Use a different mirror
IMAGE_NAME=myos sudo ./build.sh                         # Custom image name
```

Edit `config/package-lists/*.list.chroot` to add or remove packages.

## Verify the Live Image

From inside the running GyrOS:

```bash
~/verify-gyros.sh
```

### Test in QEMU

Extract the kernel and initrd, then boot them (GRUB can hang in QEMU):

```bash
xorriso -osirrox on -indev build/gyros-resolute-amd64.iso \
  -extract /casper/vmlinuz /tmp/vmlinuz -extract /casper/initrd /tmp/initrd
qemu-system-x86_64 -enable-kvm -m 4096 -cdrom build/gyros-resolute-amd64.iso \
  -kernel /tmp/vmlinuz -initrd /tmp/initrd \
  -append 'boot=casper username=gyros nopersistent noswap ---'
```

## Documentation

See [INTERNALS.md](INTERNALS.md) for the full technical reference: build pipeline, boot architecture, security layers, file structure, and design rationale.

## Prerequisites

- Ubuntu 26.04 LTS host
- Root access (debootstrap/chroot/mount require it)
- Healthy APT trust (`sudo apt update` should succeed)
- Build dependencies are installed automatically
