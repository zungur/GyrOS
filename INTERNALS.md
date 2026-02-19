# GyrOS Internals

Technical reference for GyrOS. Covers the build pipeline, boot process, security architecture, and design decisions.

## System Overview

```
┌─────────────────────────────────────────────────────────────┐
│                    BUILD HOST (Ubuntu)                       │
│  build.sh ─── debootstrap ─── mksquashfs ─── xorriso       │
│      │              │              │              │          │
│      ▼              ▼              ▼              ▼          │
│  [validate]    [chroot/]     [squashfs]     [ISO image]     │
│  [deps]        [packages]    [filesystem]   [GRUB boot]     │
│                [overlay]                                     │
└─────────────────────────────────────────────────────────────┘
                         │
                         ▼
┌─────────────────────────────────────────────────────────────┐
│                   LIVE SYSTEM (RAM)                          │
│  GRUB → kernel+initrd → casper → toram → squashfs in RAM   │
│                                                              │
│  ┌──────────────┐  ┌────────────────────┐                   │
│  │ Hardened     │  │ LXQt Desktop       │                   │
│  │ Kernel/Net   │  │ SDDM → Openbox     │                   │
│  │ (sysctl/boot)│  │ LibreWolf, QTerm    │                   │
│  └──────────────┘  └────────────────────┘                   │
│                                                              │
│  Shutdown → init_on_free=1 wipes RAM                        │
└─────────────────────────────────────────────────────────────┘
```

## Build Pipeline

The build is a single script (`build.sh`) that runs 5 phases. Caching makes incremental builds fast; release mode ignores all caches for a clean build.

### Phase Flow

```
Phase 1: Bootstrap          Phase 2: Configure           Phase 3: ISO Structure
┌─────────────────┐        ┌──────────────────────┐     ┌───────────────────┐
│ debootstrap     │───────▶│ mount_chroot()       │────▶│ copy vmlinuz      │
│ --variant=minbase│       │ apt install packages  │     │ copy initrd       │
│ --cache-dir     │        │ rsync overlay files   │     │ mksquashfs        │
│ OR              │        │ enable/mask services  │     │ filesystem.manifest│
│ restore cached  │        │ harden permissions    │     │ filesystem.size   │
│ base-chroot.tar │        │ cleanup chroot        │     └─────────┬─────────┘
└─────────────────┘        │ unmount_chroot()      │               ▼
                           └──────────────────────┘     Phase 4: GRUB
                                                        ┌───────────────────┐
                                                        │ grub.cfg          │
                                                        │ BIOS: i386-pc     │
                                                        │ EFI: Secure Boot  │
                                                        │ efiboot.img (FAT) │
                                                        └─────────┬─────────┘
                                                                  │
                                                                  ▼
                                                        Phase 5: ISO
                                                        ┌───────────────────┐
                                                        │ xorriso mkisofs   │
                                                        │ BIOS El Torito    │
                                                        │ EFI GPT partition │
                                                        │ Rock Ridge (-r)   │
                                                        │ SHA256 checksum   │
                                                        └───────────────────┘
```

### Cache Strategy

```
Package lists changed? ──(hash compare)──▶ Rebuild chroot from scratch
                                           Save new base-chroot.tar + hash

GRUB packages changed? ──(version hash)──▶ Rebuild GRUB boot images
                                           Save to .cache/grub/

RELEASE mode? ─────────────────────────────▶ Ignore ALL caches, full rebuild

APT packages ────(bind mount)──────────────▶ Persistent across builds
                                             .cache/apt/archives/
                                             .cache/apt/lists/
```

### Chroot Mount Points

During Phase 2, the build mounts several host filesystems into the chroot:

```
Host                          Chroot Mount
/dev                    ───▶  chroot/dev         (bind)
/dev/pts                ───▶  chroot/dev/pts     (bind)
proc                    ───▶  chroot/proc        (proc)
sysfs                   ───▶  chroot/sys         (sysfs)
tmpfs                   ───▶  chroot/run         (tmpfs)
.cache/apt/archives     ───▶  chroot/var/cache/apt/archives  (bind, persistent)
.cache/apt/lists        ───▶  chroot/var/lib/apt/lists       (bind, persistent)
```

Unmount order is reverse of mount order. The cleanup trap uses `umount -lf` for error recovery.

### Build Modes

| Mode | Flag | Compression | Caching | Use case |
|------|------|-------------|---------|----------|
| Default | (none) | zstd | Incremental | Day-to-day development |
| Fast | `--fast` | lz4 | Cached chroot | Quick iteration / debugging |
| Release | `--release` | xz (max) | None (full rebuild) | Distribution |

### Environment Variables

| Variable | Default | Purpose |
|----------|---------|---------|
| `FAST=1` | 0 | Fast debug build mode |
| `RELEASE=1` | 0 | Full release build |
| `SKIP_DEPS=1` | 0 | Skip dependency check |
| `SQUASHFS_COMP` | auto | Override compression (lz4/gzip/xz/zstd) |
| `PARALLEL` | nproc | mksquashfs processor count |
| `IMAGE_NAME` | gyros | ISO name prefix, hostname, casper username |
| `MIRROR` | archive.ubuntu.com | Ubuntu mirror URL |
| `ARCH` | host arch | Target architecture |
| `RELEASE` | host release | Target Ubuntu codename |
| `GRUB_PASSWORD` | (empty) | GRUB PBKDF2 password hash |
| `GRUB_PASSWORD_FILE` | (empty) | File containing GRUB password hash |

## Boot Architecture

### BIOS Boot

```
BIOS → bios_eltorito.img → grub-embed.cfg (search /.disk/info)
     → configfile /boot/grub/grub.cfg → menu
```

### UEFI Boot (Secure Boot)

```
UEFI firmware finds GPT partition 2 (EFI System Partition)
  │
  ▼
shimx64.efi (EFI/boot/bootx64.efi, Microsoft-signed)
  │ verifies Canonical certificate
  ▼
grubx64.efi (EFI/boot/grubx64.efi, Canonical-signed)
  │ embedded prefix /EFI/ubuntu fails (UUID mismatch on live media)
  │ falls back to $cmdpath/grub.cfg (EFI/boot/grub.cfg in ESP)
  ▼
EFI/boot/grub.cfg (bootstrap): search --file /.disk/info → set prefix
  │ configfile $prefix/grub.cfg (chains to main config on ISO9660 partition)
  ▼
/boot/grub/grub.cfg (main menu): loads kernel with hardened boot params
  ▼
vmlinuz (Canonical-signed, verified by shim_lock)
```

### After GRUB (both paths)

```
Kernel + initrd (casper scripts)
  │
  ▼
casper: mount squashfs → copy to RAM (toram) → overlay tmpfs
  │
  ▼
systemd init
  ├── NetworkManager.service → network connectivity
  ├── gyros-network-setup.service → ensure ethernet connected
  ├── gyros-user-setup.service → configure live user groups
  ├── sddm-autologin-setup.service → write SDDM autologin config
  ├── sddm.service → display manager
  └── LXQt session (openbox WM)
```

### Boot Parameters

| Parameter | Purpose | Security Impact |
|-----------|---------|-----------------|
| `boot=casper` | Ubuntu live boot system | Required for live boot |
| `toram` | Copy squashfs to RAM | Enables USB removal after boot |
| `nopersistent` | No persistent overlay | Prevents data leaks across boots |
| `noswap` | Disable swap detection | Prevents RAM contents written to disk |
| `init_on_free=1` | Zero memory on free | **Primary memory wipe mechanism** |
| `init_on_alloc=1` | Zero memory on alloc | Prevents info leaks between processes |
| `slab_nomerge=1` | Separate SLAB caches | Prevents cross-cache attacks |
| `randomize_kstack_offset=on` | Randomize kernel stack per syscall | Defeats kernel stack overflow exploits |
| `debugfs=off` | Disable debugfs mount | Prevents kernel internal exposure |
| `lockdown=integrity` | Kernel lockdown | Blocks unsigned modules, /dev/mem writes, kexec |
| `pti=on` | Page table isolation | Meltdown mitigation |
| `spectre_v2=on` | Spectre v2 mitigation | Branch prediction attacks |
| `tsx=off` | Disable Intel TSX | Prevents TSX-based speculative attacks |
| `mds=full,nosmt` | MDS mitigation, disable SMT | Microarchitectural data sampling |
| `vsyscall=none` | Disable vsyscall page | Prevents ROP gadget use |
| `efi=disable_early_pci_dma` | Block early PCI DMA | Closes pre-IOMMU DMA attack window |
| `mce=0` | Panic on MCE | Halt on hardware errors |
| `apparmor=1 security=apparmor` | Enable AppArmor LSM | Mandatory access control |

## Memory Wipe

GyrOS uses the same approach as Tails OS for memory erasure, relying on the Linux kernel's built-in memory poisoning:

1. **`init_on_free=1`**: when memory is freed (during shutdown, process termination, etc.), the kernel automatically overwrites it with zeros.
2. **Shutdown sequence**: filesystems unmount (freeing overlay memory), processes terminate (freeing process memory), kernel structures are freed. All zeroed automatically.
3. **No custom code**: no hooks, no kexec, no kernel patches. It's a standard kernel feature.

**Limitation**: `init_on_free=1` only erases memory when freed. Some reserved kernel memory (kernel text, page tables) may not be wiped. This is the same tradeoff Tails OS makes.

## Security Layers

GyrOS uses defense in depth. Multiple independent layers ensure that no single failure compromises security.

```
Layer 1: Secure Boot + Boot Hardening
  ├── UEFI Secure Boot: shimx64.efi (MS-signed) → grubx64.efi (Canonical) → vmlinuz
  ├── Kernel lockdown (lockdown=integrity)
  ├── RAM-only operation (toram, nopersistent, noswap)
  ├── Memory protections (init_on_free, init_on_alloc, slab_nomerge, randomize_kstack_offset)
  ├── CPU mitigations (pti, spectre_v2, tsx=off, mds, vsyscall=none)
  ├── DMA protection (efi=disable_early_pci_dma)
  ├── debugfs disabled
  └── AppArmor enforced

Layer 2: Kernel Hardening (sysctl)
  ├── Pointer hiding (kptr_restrict=2)
  ├── Debug restriction (dmesg_restrict=1, perf_event_paranoid=3, printk=3)
  ├── Privilege restriction (ptrace_scope=3, unprivileged_bpf_disabled=1)
  ├── Escape prevention (sysrq=0, kexec_load_disabled=1)
  ├── Exploit mitigation (io_uring disabled, userfaultfd restricted, ldisc_autoload=0)
  ├── Core dumps disabled (core_pattern, suid_dumpable, limits.d, coredump.conf)
  └── ASLR enhancement (mmap_rnd_bits=32)

Layer 3: Network Hardening
  ├── Firewall (ufw, default deny inbound)
  ├── SYN flood protection (tcp_syncookies=1)
  ├── Spoofing detection (rp_filter=1, log_martians=1)
  ├── Routing prevention (ip_forward=0, no redirects, no source route)
  └── ICMP hardening (ignore broadcasts, ignore bogus errors)

Layer 4: Filesystem + Module Hardening
  ├── Protected hardlinks/symlinks/fifos/regular
  ├── Disabled unused FS modules (cramfs, freevxfs, jffs2, hfs, hfsplus, udf)
  ├── Disabled network protocol modules (dccp, sctp, rds, tipc)
  ├── Disabled DMA attack modules (firewire-core, firewire-ohci, firewire-sbp2)
  └── Disabled obsolete protocols (n_hdlc, ax25, netrom, rose, can, atm, appletalk)

Layer 5: Service Hardening
  ├── 29 unnecessary services masked (including debug-shell)
  ├── Systemd sandboxing (PrivateTmp, ProtectHome, NoNewPrivileges, etc.)
  └── Minimal package set (--no-install-recommends)

Layer 6: Power Management Lockdown
  ├── Suspend/hibernate blocked at 3 levels (logind, polkit, LXQt)
  └── Screen lock disabled (not useful for RAM-only live system)
```

### Kernel Hardening (sysctl details)

- `kernel.kptr_restrict=2`: hide kernel pointers
- `kernel.dmesg_restrict=1`: restrict dmesg access
- `kernel.unprivileged_bpf_disabled=1`: no unprivileged BPF
- `kernel.perf_event_paranoid=3`: restrict perf
- `kernel.yama.ptrace_scope=3`: no ptrace
- `kernel.sysrq=0`: disable SysRq
- `kernel.kexec_load_disabled=1`: disable kexec loading
- `net.core.bpf_jit_harden=2`: BPF JIT hardening

### Network Hardening (sysctl details)

- `net.ipv4.tcp_syncookies=1`: SYN flood protection
- `net.ipv4.conf.all.log_martians=1`: log spoofed packets
- `net.ipv4.ip_forward=0`: disable IP forwarding
- `net.ipv6.conf.all.forwarding=0`: disable IPv6 forwarding
- ICMP redirects and source routing disabled
- Reverse path filtering enabled

### Filesystem Protections

- `fs.protected_hardlinks=1`, `fs.protected_symlinks=1`
- `fs.protected_fifos=2`, `fs.protected_regular=2`
- `fs.suid_dumpable=0`: prevent setuid core dumps

### Masked Services

These services are masked (cannot even be started manually) to reduce attack surface:

```
casper-md5check.service                 # Unnecessary check for live system
apt-daily.service/timer                 # No package updates on live system
apt-daily-upgrade.service/timer         # No package upgrades
unattended-upgrades.service             # No auto-upgrades
update-notifier.service                 # No update notifications
logrotate.timer                         # No log rotation (RAM-only)
systemd-update-done.service             # No update tracking
packagekit.service                      # No package management GUI
packagekit-offline-update.service       # No offline updates
udisks2.service                         # No disk management (security)
timesyncd.service                       # No time sync
ModemManager.service                    # No modem support
bluetooth.service                       # No bluetooth (attack surface)
cups.service/cups-browsed.service       # No printing
avahi-daemon.service/socket             # No mDNS (attack surface)
```

### Build System Security

- **Input validation**: paths checked for traversal attacks, image names validated, mirror URLs verified, package names validated against regex
- **Safe directory creation**: rejects symlinks, verifies directory after creation
- **Squashfs exclusions**: logs, shell history, SSH host keys, machine-id, and APT caches are excluded from the final image
- **File permissions**: shadow 640, sudoers 440, ping uses `CAP_NET_RAW` instead of setuid
- **SHA256 checksums**: generated for every ISO

## Power Management

### Suspend/Hibernate Blocking

Suspend and hibernate are blocked at three independent layers. If any single layer fails, the other two still prevent memory state from leaking:

```
User attempts suspend/hibernate:

LXQt power menu ──▶ power.conf: only exposes shutdown/reboot/logout
                     (no suspend/hibernate commands defined)

D-Bus request ──▶ polkit 50-gyros-power.rules: return polkit.Result.NO
                   for any suspend/hibernate action

logind ──▶ logind.conf: HandleSuspendKey=ignore
                        HandleHibernateKey=ignore
                        HandleLidSwitch=ignore
```

### Shutdown Flow

```
User clicks "Shutdown" in LXQt
  │
  ▼
power.conf: shutdownCommand=sudo /usr/bin/systemctl poweroff
  │
  ▼
sudoers.d/gyros-power: ALL ALL=(ALL) NOPASSWD: /usr/bin/systemctl poweroff
  │
  ▼
systemctl poweroff → systemd shutdown
  │
  ▼
/usr/lib/systemd/system-shutdown/noprompt-poweroff.sh
  → poweroff -f (bypass casper "remove medium" prompt)
  │
  ▼
Kernel shutdown → init_on_free=1 zeros freed memory → power off
```

## Systemd Service Ordering

```
multi-user.target
  │
  ├── NetworkManager.service
  │     └── gyros-network-setup.service (After=NetworkManager, oneshot)
  │           └── connects disconnected ethernet interfaces
  │
  └── graphical.target
        ├── systemd-user-sessions.service
        │     ├── gyros-user-setup.service (After=user-sessions, Before=sddm)
        │     │     └── adds live user to sudo/power/video/audio/netdev groups
        │     └── sddm-autologin-setup.service (After=user-sessions, Before=sddm)
        │           └── writes SDDM autologin config for detected live user
        └── sddm.service (After=logind)
              └── LXQt session via autologin
```

## Desktop Environment

```
SDDM (display manager)
  │ autologin configured by sddm-autologin-setup.service
  │ detects first user with UID >= 1000 && < 60000 (casper-created user)
  ▼
LXQt Session
  ├── Window Manager: Openbox
  ├── Panel: Bottom, 32px, 24px icons
  │   ├── Main Menu (left)
  │   ├── Quick Launch (left): PCManFM-Qt, QTerminal, LibreWolf
  │   ├── Taskbar (left, grouped, middle-click closes)
  │   ├── System Tray + Status Notifier (right)
  │   ├── Mount plugin (right)
  │   ├── Volume Control (right, click-to-show, middle-click mutes)
  │   ├── Clock (right, HH:mm, short date)
  │   └── Show Desktop (right)
  ├── Theme: Qt Fusion style, Frost LXQt theme, Papirus-Dark icons
  ├── File Manager: PCManFM-Qt
  │   ├── No desktop icons (pcmanfm-qt\desktop=false in session.conf)
  │   ├── RecentFilesNumber=0 (privacy)
  │   ├── NoUsbTrash=true
  │   └── Wallpaper: /usr/share/backgrounds/gyros-wallpaper.png (#1a1a2e fallback)
  └── Power: sudo /usr/bin/systemctl (not D-Bus)
        ├── Shutdown: sudo systemctl poweroff
        ├── Reboot: sudo systemctl reboot
        └── Logout: lxqt-leave --logout (no sudo needed)
```

## Network

```
Boot
  │
  ▼
NetworkManager.service (hardened: PrivateTmp, ProtectHome, MemoryDenyWriteExecute)
  │ managed=true for all interfaces except bridge/tun/veth
  │
  ▼
gyros-network-setup.service (oneshot, after NetworkManager)
  │ waits up to 30s for NM, then connects disconnected ethernet interfaces
  │
  ▼
NetworkManager dispatcher (99-gyros-network)
  │ on connectivity-change: reconnect disconnected interfaces
  │
  ▼
DNS: NM-managed, fallback resolv.conf has 1.1.1.1, 1.0.0.1, 8.8.8.8
```

For enhanced privacy, configure DNS over TLS on your network or use a VPN.

## ISO Image Structure

```
ISO Root (Rock Ridge, GPT+MBR hybrid via xorriso)
├── .disk/
│   └── info                          # "gyros noble - 20260205" (GRUB search target)
├── boot/
│   ├── catalog                       # El Torito boot catalog (auto-generated)
│   └── grub/
│       ├── grub.cfg                  # Main GRUB config (insmod, search, menu entries)
│       ├── grub-embed.cfg            # BIOS bootstrap config (search /.disk/info + chain)
│       ├── loopback.cfg              # ISO-on-disk boot (Ventoy, GRUB loopback mount)
│       ├── bios.img                  # GRUB standalone i386-pc
│       ├── bios_eltorito.img         # cdboot.img + bios.img (El Torito)
│       ├── efiboot.img               # FAT32 ESP image (also appended as GPT partition 2)
│       ├── i386-pc/                  # GRUB modules for BIOS boot
│       └── x86_64-efi/              # GRUB modules for EFI (signed GRUB loads at runtime)
├── casper/
│   ├── vmlinuz                       # Linux kernel
│   ├── initrd                        # Initial ramdisk (casper scripts)
│   ├── filesystem.squashfs           # Root filesystem (compressed)
│   ├── filesystem.manifest           # Package list (dpkg-query output)
│   └── filesystem.size               # Uncompressed size in bytes
└── EFI/
    └── boot/
        ├── bootx64.efi               # shimx64.efi (Microsoft-signed, Secure Boot entry)
        ├── grubx64.efi               # GRUB (Canonical-signed, loaded by shim)
        ├── mmx64.efi                 # MOK Manager (for key enrollment if needed)
        └── grub.cfg                  # Bootstrap config (search /.disk/info + chain to main)

GPT Partition Layout (when dd'd to USB):
  Partition 1: ISO9660 filesystem (all files above)
  Partition 2: EFI System Partition (FAT32, appended via -appended_part_as_gpt)
               Contains: EFI/boot/{bootx64,grubx64,mmx64}.efi + grub.cfg
```

## File Structure

```
GyrOS/
├── build.sh                    # Main ISO builder (debootstrap + mksquashfs + xorriso)
├── scripts/
│   ├── ensure-deps.sh          # Build dependency installer
│   ├── validate.sh             # Pre-build validation
│   └── clean.sh                # Clean build artifacts
├── config/
│   ├── package-lists/          # Package selections (one package per line)
│   │   ├── base.list.chroot    # Core packages (casper, kernel, LXQt desktop)
│   │   └── security.list.chroot # Security tools (AppArmor, rng-tools)
│   └── includes.chroot/        # Files overlaid into the image
│       ├── etc/
│       │   ├── skel/           # Files copied to user home directories
│       │   │   ├── .config/lxqt/    # LXQt configuration
│       │   │   └── verify-gyros.sh  # Verification script
│       │   ├── sysctl.d/       # Kernel hardening parameters
│       │   ├── modprobe.d/     # Module blacklist
│       │   ├── polkit-1/       # Power management policies
│       │   ├── sudoers.d/      # Sudo rules for power management
│       │   ├── NetworkManager/ # Network configuration
│       │   └── systemd/
│       │       ├── system/     # Custom service files
│       │       └── system-preset/ # Service enable/disable presets
│       └── usr/
│           ├── lib/systemd/system-shutdown/  # Shutdown hooks
│           └── local/bin/      # Custom scripts (network, user, autologin)
└── build/                      # Build output (created during build)
    ├── chroot/                 # Ubuntu chroot filesystem
    ├── image/                  # ISO staging directory
    └── gyros-*.iso             # Final ISO image
```

### File Dependency Graph

```
build.sh
  ├── reads: config/package-lists/*.list.chroot
  ├── reads: config/includes.chroot/** (rsync into chroot)
  ├── calls: scripts/ensure-deps.sh
  ├── writes: build/chroot/
  ├── writes: build/image/
  ├── writes: build/*.iso
  ├── writes: .cache/ (base-chroot.tar, grub images, apt cache)
  └── writes: build/build.log

scripts/validate.sh
  ├── reads: config/package-lists/*.list.chroot
  ├── reads: config/includes.chroot/** (checks existence)
  └── checks: build dependencies (commands available)

scripts/clean.sh
  └── removes: build/, .cache/, *.iso, *.img, *.key
```

### Scripts

| Script | Purpose |
|--------|---------|
| `build.sh` | Build the live ISO |
| `scripts/ensure-deps.sh` | Install build dependencies |
| `scripts/validate.sh` | Validate configuration before building |
| `scripts/clean.sh` | Clean build artifacts and caches |

## Testing with QEMU

```bash
# Install QEMU + UEFI firmware
sudo apt install qemu-system-x86 ovmf

# Create USB disk image (one-time setup)
qemu-img create -f raw usb-test.img 2G
sudo dd if=build/gyros-*.iso of=usb-test.img bs=4M status=progress oflag=sync

# BIOS boot
qemu-system-x86_64 \
  -enable-kvm -smp 4 -cpu host -m 4096 \
  -device qemu-xhci,id=xhci \
  -drive if=none,id=usbdrive,file=usb-test.img,format=raw \
  -device usb-storage,id=usb,drive=usbdrive,bus=xhci.0 \
  -serial stdio \
  -monitor unix:/tmp/qemu-monitor.sock,server,nowait \
  -netdev user,id=net0 \
  -device virtio-net,netdev=net0

# UEFI boot (Secure Boot chain: shim → GRUB → kernel)
qemu-system-x86_64 \
  -enable-kvm -smp 4 -cpu host -m 4096 \
  -machine q35,accel=kvm:tcg \
  -bios /usr/share/ovmf/OVMF.fd \
  -device qemu-xhci,id=xhci \
  -drive if=none,id=usbdrive,file=usb-test.img,format=raw \
  -device usb-storage,id=usb,drive=usbdrive,bus=xhci.0 \
  -serial stdio \
  -monitor unix:/tmp/qemu-monitor.sock,server,nowait \
  -netdev user,id=net0 \
  -device virtio-net,netdev=net0
```

Both commands use USB boot (not CD-ROM). The monitor socket allows QEMU control from another terminal.

## Cleaning Build Artifacts

```bash
# Interactive cleanup (prompts for each category)
sudo ./scripts/clean.sh

# Clean everything without prompts
sudo ./scripts/clean.sh --force
```

## Verification

Run the built-in verification script from inside the live image:

```bash
~/verify-gyros.sh
```

It checks:
- RAM-only boot configuration (boot parameters, mounts, swap, persistence)
- Memory erasure configuration (init_on_free, init_on_alloc)
- Memory erasure test (process termination)
- Security features (AppArmor, kernel hardening, lockdown, IOMMU, TSX)
- Exploit mitigations (io_uring, userfaultfd, ldisc_autoload)
- Firewall status (ufw)

### Manual Verification

```bash
# Check boot parameters
cat /proc/cmdline | grep -E "toram|nopersistent|noswap|init_on_free"

# Verify no swap
swapon --show

# Check mounts (should show casper overlay, no persistent partitions)
mount | grep -E "casper|persistent|overlay"

# Test persistence (create file, reboot, verify it's gone)
echo "test" > /tmp/persistence-test.txt
# After reboot, file should not exist
```

## Casper Noprompt

The casper live system normally prompts "Please remove installation medium" on shutdown. GyrOS suppresses this through 3 independent mechanisms:

```
1. casper.service.d/noprompt.conf
   └── Environment="CASPER_NO_PROMPT=1"
   └── Sets env var that casper scripts check

2. tmpfiles.d/casper-noprompt.conf
   └── Creates /run/casper-no-prompt marker file at boot
   └── Casper checks for this file

3. noprompt-poweroff.sh (in system-shutdown/)
   └── Last resort: runs during shutdown sequence
   └── Calls poweroff -f to force immediate poweroff
   └── Bypasses any remaining casper prompts
```

## LibreWolf

LibreWolf is installed via `extrepo` (not a direct APT repo add). The build continues without a browser if the install fails:

```
base.list.chroot includes: extrepo, ca-certificates
  │
  ▼
build.sh Phase 2:
  chroot: extrepo enable librewolf
  │
  ├── Success: apt update → apt install librewolf
  │
  └── Failure: log warning, continue without browser (non-fatal)
```

## Design Rationale

### Why debootstrap instead of live-build?
- Simpler, fewer dependencies, more control over the build process
- live-build adds abstraction layers that complicate debugging
- debootstrap + manual squashfs + xorriso is more transparent

### Why LXQt instead of GNOME/KDE/XFCE?
- Lightweight: minimal RAM usage (critical since squashfs + live overlay both live in RAM)
- Qt-based: consistent toolkit, good look on high-DPI
- Simple configuration via ini files in `/etc/skel/.config/` (easy to overlay)
- `lxqt` metapackage pulls minimal dependencies

### Why sudo systemctl instead of D-Bus for power commands?
- D-Bus polkit interaction has issues with casper-created live sessions
- Session detection can fail for autologin users created at boot
- sudo NOPASSWD is simple, reliable, and auditable
- Safe for RAM-only live system with no persistent data

### Why 3 layers for casper noprompt?
- casper versions across Ubuntu releases check different mechanisms
- Defense in depth: if one mechanism fails, others catch it
- `noprompt-poweroff.sh` is the last-resort nuclear option (force poweroff)

### Why init_on_free instead of a custom wipe script?
- Tails OS approach: proven, well-tested, upstream kernel feature
- No custom kernel patches or kexec required
- Automatically zeros memory as it's freed during any shutdown/restart
- Limitation: some reserved kernel memory not wiped (acceptable tradeoff)
