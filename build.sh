#!/usr/bin/env bash
# Build a minimal Ubuntu live ISO that boots entirely from RAM with hardening.
# Uses debootstrap + mksquashfs + xorriso (no live-build dependency).
#
# Build modes:
#   FAST=1    - Use cached base chroot + fast compression (for debugging)
#   RELEASE=1 - Full rebuild with maximum compression (for release)
#   (default) - Smart incremental build
#
# Environment variables:
#   FAST=1              - Enable fast debug build mode
#   RELEASE=1           - Force full release build (ignore caches)
#   SKIP_DEPS=1         - Skip dependency check (faster iterations)
#   SQUASHFS_COMP=lz4   - Override squashfs compression (lz4/gzip/xz)
#   PARALLEL=N          - mksquashfs processor count (default: all)
#
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
CONFIG_DIR="${SCRIPT_DIR}/config"

# Utility functions
validate_path() {
  local path="$1"
  local desc="$2"
  if [[ "${path}" != /* ]]; then
    echo "${desc} must be an absolute path: ${path}" >&2
    exit 1
  fi
  if [[ "${path}" =~ \.\. ]]; then
    echo "${desc} contains path traversal: ${path}" >&2
    exit 1
  fi
}

safe_mkdir() {
  local dir="$1"
  if [[ -L "${dir}" ]]; then
    echo "ERROR: ${dir} is a symlink, refusing to create directory" >&2
    exit 1
  fi
  mkdir -p "${dir}" || {
    echo "ERROR: Failed to create directory: ${dir}" >&2
    exit 1
  }
  if [[ ! -d "${dir}" ]]; then
    echo "ERROR: ${dir} is not a directory after creation" >&2
    exit 1
  fi
}

# Input validation functions
validate_image_name() {
  local name="$1"
  if [[ ! "${name}" =~ ^[a-zA-Z0-9][a-zA-Z0-9._-]{0,63}$ ]]; then
    echo "Invalid IMAGE_NAME: must be alphanumeric with dots/hyphens/underscores, max 64 chars" >&2
    exit 1
  fi
}

validate_mirror_url() {
  local url="$1"
  if [[ ! "${url}" =~ ^https?://[a-zA-Z0-9.-]+(/.*)?$ ]]; then
    echo "Invalid MIRROR URL format: ${url}" >&2
    exit 1
  fi
}

validate_arch() {
  local arch="$1"
  local valid_arches=("amd64" "arm64" "armhf" "ppc64el" "riscv64" "s390x")
  local valid=false
  for valid_arch in "${valid_arches[@]}"; do
    if [[ "${arch}" == "${valid_arch}" ]]; then
      valid=true
      break
    fi
  done
  if [[ "${valid}" != "true" ]]; then
    echo "WARNING: Unknown architecture: ${arch}" >&2
    echo "Continuing anyway, but verify this is a supported architecture." >&2
  fi
}

if [[ $EUID -ne 0 ]]; then
  echo "Please run as root (build needs root privileges)." >&2
  exit 1
fi

# Build mode flags
# RELEASE=1 (or --release) is the release-build flag. The Ubuntu series is hardcoded
# to resolute below — do not use RELEASE=noble/resolute to select a suite (legacy clash).
FAST_MODE="${FAST:-0}"
RELEASE_MODE="${RELEASE:-0}"
SKIP_DEPS="${SKIP_DEPS:-0}"

# Detect fast mode from argument for convenience
for arg in "$@"; do
  case "$arg" in
    --fast|-f) FAST_MODE=1 ;;
    --release|-r) RELEASE_MODE=1 ;;
    --skip-deps) SKIP_DEPS=1 ;;
    --help|-h)
      echo "Usage: $0 [OPTIONS]"
      echo ""
      echo "Options:"
      echo "  --fast, -f       Fast debug build (cached chroot + lz4 compression)"
      echo "  --release, -r    Full release build (ignore caches, xz compression)"
      echo "  --skip-deps      Skip dependency check"
      echo "  --help, -h       Show this help"
      echo ""
      echo "Environment variables:"
      echo "  FAST=1           Same as --fast"
      echo "  RELEASE=1        Same as --release"
      echo "  SKIP_DEPS=1      Same as --skip-deps"
      echo "  SQUASHFS_COMP=X  Override compression (lz4/gzip/xz/zstd)"
      echo "  PARALLEL=N       mksquashfs processor count"
      exit 0
      ;;
  esac
done

# Normalize after flags so --release wins, and leftover suite names (RELEASE=noble)
# cannot be treated as a truthy release-build mode.
case "${RELEASE_MODE}" in
  1|true|yes) RELEASE_MODE=1 ;;
  0|false|no|"") RELEASE_MODE=0 ;;
  *)
    echo "[!] Ignoring RELEASE=${RELEASE_MODE} (not a build-mode flag). Ubuntu series is resolute. Use --release or RELEASE=1." >&2
    RELEASE_MODE=0
    ;;
esac

if [[ "${SKIP_DEPS}" != "1" ]]; then
  echo "[+] Ensuring build dependencies are installed"
  "${SCRIPT_DIR}/scripts/ensure-deps.sh"
else
  echo "[+] Skipping dependency check (SKIP_DEPS=1)"
fi

# Configuration
RELEASE="resolute"
ARCH="${ARCH:-$(dpkg --print-architecture 2>/dev/null || echo amd64)}"
IMAGE_NAME="${IMAGE_NAME:-gyros}"
WORKDIR="${WORKDIR:-build}"
MIRROR="${MIRROR:-http://archive.ubuntu.com/ubuntu}"

# Validate configuration inputs
validate_image_name "${IMAGE_NAME}"
validate_mirror_url "${MIRROR}"
validate_arch "${ARCH}"

# Convert WORKDIR to absolute path and validate
if [[ "${WORKDIR}" != /* ]]; then
  WORKDIR="${SCRIPT_DIR}/${WORKDIR}"
fi
validate_path "${WORKDIR}" "WORKDIR"

CHROOT_DIR="${WORKDIR}/chroot"
IMAGE_DIR="${WORKDIR}/image"
ISO_NAME="${IMAGE_NAME}-${RELEASE}-${ARCH}.iso"

# Cache directories (persistent across builds, cleaned separately via clean.sh --cache)
CACHE_DIR="${SCRIPT_DIR}/.cache"
APT_CACHE_DIR="${CACHE_DIR}/apt/archives"
APT_LISTS_CACHE_DIR="${CACHE_DIR}/apt/lists"
DEBOOTSTRAP_CACHE_DIR="${CACHE_DIR}/debootstrap"
BASE_CHROOT_CACHE="${CACHE_DIR}/base-chroot-${RELEASE}-${ARCH}.tar"
GRUB_CACHE_DIR="${CACHE_DIR}/grub"

# Squashfs compression settings
# Fast mode: lz4 is ~10x faster than xz with decent compression
# Release mode: xz with maximum settings for smallest size
# Default: zstd offers better compression than gzip with faster speeds
if [[ -n "${SQUASHFS_COMP:-}" ]]; then
  COMP_TYPE="${SQUASHFS_COMP}"
elif [[ "${FAST_MODE}" == "1" ]]; then
  COMP_TYPE="lz4"
elif [[ "${RELEASE_MODE}" == "1" ]]; then
  COMP_TYPE="xz"
else
  COMP_TYPE="zstd"  # Default: better compression than gzip, faster than xz
fi

# Processor count for mksquashfs
SQUASHFS_PROCS="${PARALLEL:-$(nproc)}"

# Boot parameters for security hardening
BOOT_PARAMS_SAFE="boot=casper username=${IMAGE_NAME} toram nopersistent nopersistence noswap usbcore.autosuspend=-1 modprobe.blacklist=ucsi_acpi apparmor=1 security=apparmor lockdown=integrity slab_nomerge=1 init_on_alloc=1 init_on_free=1 randomize_kstack_offset=on debugfs=off pti=on spectre_v2=on tsx=off mds=full,nosmt mitigations=auto vsyscall=none mce=0 efi=disable_early_pci_dma ---"

# GRUB password protection (optional, rarely needed for portable live systems)
# Set GRUB_PASSWORD environment variable to enable password protection
GRUB_PASSWORD="${GRUB_PASSWORD:-}"
GRUB_PASSWORD_FILE="${GRUB_PASSWORD_FILE:-}"

# Track build time
BUILD_START=$(date +%s)

# Setup logging
BUILD_LOG="${WORKDIR}/build.log"
safe_mkdir "${WORKDIR}"
{
  echo "=== GyrOS Build Log ==="
  echo "Started: $(date)"
  echo "Release: ${RELEASE}"
  echo "Architecture: ${ARCH}"
} > "${BUILD_LOG}"

log() {
  local msg="[$(date '+%Y-%m-%d %H:%M:%S')] $*"
  echo "$msg" | tee -a "${BUILD_LOG}"
}

# Checksum of inputs that affect the base chroot. Overlay edits invalidate the cache.
calc_base_chroot_hash() {
  local overlay="${CONFIG_DIR}/includes.chroot"
  (
    export LC_ALL=C
    local list
    for list in "${CONFIG_DIR}"/package-lists/*.list.chroot; do
      [[ -f "${list}" ]] && cat "${list}"
    done
    printf '%s%s\n' "${RELEASE}" "${ARCH}"
    if [[ -d "${overlay}" ]]; then
      (
        cd "${overlay}"
        find . -type f -print0 | sort -z | xargs -0 -r sha256sum
        find . -type l -print0 | sort -z | while IFS= read -r -d '' link; do
          printf '%s -> %s\n' "${link}" "$(readlink "${link}")"
        done
      )
    fi
  ) | sha256sum | cut -d' ' -f1
}

# Phase timing helper
PHASE_START=0
phase_start() {
  PHASE_START=$(date +%s)
}
phase_end() {
  local phase_end=$(date +%s)
  local duration=$((phase_end - PHASE_START))
  echo "  (completed in ${duration}s)"
}

# Mount chroot filesystems for package installation and configuration
mount_chroot() {
  mount --bind /dev "${CHROOT_DIR}/dev"
  mount --bind /dev/pts "${CHROOT_DIR}/dev/pts"
  mount -t proc proc "${CHROOT_DIR}/proc"
  mount -t sysfs sysfs "${CHROOT_DIR}/sys"
  mount -t tmpfs tmpfs "${CHROOT_DIR}/run"
  # Mount apt caches for persistent caching across builds
  safe_mkdir "${APT_CACHE_DIR}"
  mkdir -p "${CHROOT_DIR}/var/cache/apt/archives"
  mount --bind "${APT_CACHE_DIR}" "${CHROOT_DIR}/var/cache/apt/archives"
  safe_mkdir "${APT_LISTS_CACHE_DIR}"
  mkdir -p "${CHROOT_DIR}/var/lib/apt/lists"
  mount --bind "${APT_LISTS_CACHE_DIR}" "${CHROOT_DIR}/var/lib/apt/lists"
}

# Unmount chroot filesystems (order matters - reverse of mount)
unmount_chroot() {
  umount "${CHROOT_DIR}/var/lib/apt/lists" 2>/dev/null || true
  umount "${CHROOT_DIR}/var/cache/apt/archives" 2>/dev/null || true
  umount "${CHROOT_DIR}/dev/pts" 2>/dev/null || true
  umount "${CHROOT_DIR}/dev" 2>/dev/null || true
  umount "${CHROOT_DIR}/proc" 2>/dev/null || true
  umount "${CHROOT_DIR}/sys" 2>/dev/null || true
  umount "${CHROOT_DIR}/run" 2>/dev/null || true
}

cleanup_mounts() {
  # Clean up chroot mounts (with force for error recovery)
  if [[ -n "${CHROOT_DIR:-}" && -d "${CHROOT_DIR}" ]]; then
    for mp in "${CHROOT_DIR}/var/lib/apt/lists" "${CHROOT_DIR}/var/cache/apt/archives" "${CHROOT_DIR}/dev/pts" "${CHROOT_DIR}/dev" "${CHROOT_DIR}/proc" "${CHROOT_DIR}/sys" "${CHROOT_DIR}/run"; do
      if mountpoint -q "${mp}" 2>/dev/null; then
        umount -lf "${mp}" 2>/dev/null || true
      fi
    done
  fi
}

cleanup() {
  # Clean up mounts
  cleanup_mounts
  
  # Clean up EFI mount if it exists
  if [[ -n "${EFI_MOUNT:-}" && -d "${EFI_MOUNT}" ]]; then
    if mountpoint -q "${EFI_MOUNT}" 2>/dev/null; then
      umount "${EFI_MOUNT}" 2>/dev/null || true
    fi
    rmdir "${EFI_MOUNT}" 2>/dev/null || true
  fi
}

trap cleanup EXIT INT TERM

# Display build mode
if [[ "${FAST_MODE}" == "1" ]]; then
  echo "=============================================="
  echo " FAST DEBUG BUILD MODE"
  echo " - Using cached base chroot if available"
  echo " - Compression: ${COMP_TYPE}"
  echo "=============================================="
elif [[ "${RELEASE_MODE}" == "1" ]]; then
  echo "=============================================="
  echo " RELEASE BUILD MODE"
  echo " - Full rebuild (ignoring caches)"
  echo " - Compression: ${COMP_TYPE}"
  echo "=============================================="
fi

# Clean previous build
log "[+] Preparing build directory: ${WORKDIR}"
cleanup_mounts
rm -rf "${IMAGE_DIR}"
safe_mkdir "${IMAGE_DIR}"

# =============================================================================
# PHASE 1: Bootstrap Ubuntu chroot (with caching)
# =============================================================================

# Calculate hashes for cache validity
CURRENT_BASE_HASH=$(calc_base_chroot_hash)
CACHED_BASE_HASH=""
BASE_CHROOT_HASH_FILE="${CACHE_DIR}/base-chroot-${RELEASE}-${ARCH}.hash"
if [[ -f "${BASE_CHROOT_HASH_FILE}" ]]; then
  CACHED_BASE_HASH=$(cat "${BASE_CHROOT_HASH_FILE}")
fi

USE_CACHED_CHROOT=false
if [[ "${RELEASE_MODE}" != "1" && -f "${BASE_CHROOT_CACHE}" && "${CURRENT_BASE_HASH}" == "${CACHED_BASE_HASH}" ]]; then
  USE_CACHED_CHROOT=true
fi

phase_start
if [[ "${USE_CACHED_CHROOT}" == "true" ]]; then
  log "[+] Phase 1: Restoring cached base chroot (skipping bootstrap + package install)"
  rm -rf "${CHROOT_DIR}"
  safe_mkdir "${CHROOT_DIR}"
  tar -xf "${BASE_CHROOT_CACHE}" -C "${CHROOT_DIR}"
  phase_end
else
  log "[+] Phase 1: Bootstrapping Ubuntu ${RELEASE} (${ARCH})"
  rm -rf "${CHROOT_DIR}"
  safe_mkdir "${CHROOT_DIR}"
  safe_mkdir "${DEBOOTSTRAP_CACHE_DIR}"
  debootstrap --arch="${ARCH}" --variant=minbase --cache-dir="${DEBOOTSTRAP_CACHE_DIR}" "${RELEASE}" "${CHROOT_DIR}" "${MIRROR}"
  phase_end
fi

# =============================================================================
# PHASE 2: Configure and customize chroot
# =============================================================================
phase_start
log "[+] Phase 2: Configuring chroot"

# Mount essential filesystems and apt caches
mount_chroot

# Set up hostname and hosts
echo "${IMAGE_NAME}" > "${CHROOT_DIR}/etc/hostname"
cat > "${CHROOT_DIR}/etc/hosts" << EOF
127.0.0.1 localhost
127.0.1.1 ${IMAGE_NAME}
::1 localhost ip6-localhost ip6-loopback
EOF

# Configure apt sources
rm -f "${CHROOT_DIR}/etc/apt/sources.list"
mkdir -p "${CHROOT_DIR}/etc/apt/sources.list.d"
cat > "${CHROOT_DIR}/etc/apt/sources.list.d/ubuntu.sources" << EOF
Types: deb
URIs: ${MIRROR}
Suites: ${RELEASE} ${RELEASE}-updates ${RELEASE}-security
Components: main restricted universe multiverse
Signed-By: /usr/share/keyrings/ubuntu-archive-keyring.gpg
EOF

# Prevent services from starting during package installation
cat > "${CHROOT_DIR}/usr/sbin/policy-rc.d" << 'EOF'
#!/bin/sh
exit 101
EOF
chmod +x "${CHROOT_DIR}/usr/sbin/policy-rc.d"

# Configure locale and keyboard to avoid interactive prompts
log "[+] Configuring locale and keyboard preseeding..."
cat > "${CHROOT_DIR}/etc/default/locale" << 'EOF'
LANG=en_US.UTF-8
LC_ALL=en_US.UTF-8
EOF

# Preseed debconf for non-interactive package configuration
chroot "${CHROOT_DIR}" bash -c 'cat | debconf-set-selections' << 'EOF'
# Keyboard configuration
keyboard-configuration keyboard-configuration/layoutcode string us
keyboard-configuration keyboard-configuration/layout select English (US)
keyboard-configuration keyboard-configuration/variant select English (US)
keyboard-configuration keyboard-configuration/model select Generic 105-key PC
keyboard-configuration keyboard-configuration/xkb-keymap select us
keyboard-configuration keyboard-configuration/modelcode string pc105
keyboard-configuration keyboard-configuration/variantcode string
keyboard-configuration keyboard-configuration/optionscode string
keyboard-configuration keyboard-configuration/toggle select No toggling
keyboard-configuration keyboard-configuration/switch select No temporary switch
keyboard-configuration keyboard-configuration/altgr select The default for the keyboard layout
keyboard-configuration keyboard-configuration/compose select No compose key
keyboard-configuration keyboard-configuration/ctrl_alt_bksp boolean false
# Console setup
console-setup console-setup/charmap47 select UTF-8
console-setup console-setup/codeset47 select Guess optimal character set
console-setup console-setup/fontface47 select Fixed
console-setup console-setup/fontsize-fb47 select 8x16
console-setup console-setup/fontsize-text47 select 8x16
console-setup console-setup/fontsize string 8x16
# Locales
locales locales/locales_to_be_generated multiselect en_US.UTF-8 UTF-8
locales locales/default_environment_locale select en_US.UTF-8
# Timezone (UTC for portable live system)
tzdata tzdata/Areas select Etc
tzdata tzdata/Zones/Etc select UTC
# Display manager
lightdm shared/default-x-display-manager select lightdm
EOF

# Update and install packages
if [[ "${USE_CACHED_CHROOT}" == "true" ]]; then
  log "[+] Using cached packages, running quick apt update..."
  DEBIAN_FRONTEND=noninteractive chroot "${CHROOT_DIR}" apt-get update
else
  log "[+] Updating package lists and installing packages..."
  DEBIAN_FRONTEND=noninteractive chroot "${CHROOT_DIR}" apt-get update

  # Read package lists and install
  PACKAGES=()
  for list in "${CONFIG_DIR}"/package-lists/*.list.chroot; do
    if [[ -f "${list}" ]]; then
      while IFS= read -r pkg || [[ -n "${pkg}" ]]; do
        pkg=$(echo "${pkg}" | sed 's/#.*//' | tr -d '[:space:]')
        if [[ -n "${pkg}" ]]; then
          if [[ "${pkg}" =~ ^[a-zA-Z0-9][a-zA-Z0-9._+-]*$ ]] && [[ ${#pkg} -le 214 ]]; then
            PACKAGES+=("${pkg}")
          else
            log "[!] WARNING: Invalid package name format or length: ${pkg}"
          fi
        fi
      done < "${list}"
    fi
  done

  if [[ ${#PACKAGES[@]} -gt 0 ]]; then
    # Install kernel separately WITH recommends so apt pulls in
    # linux-modules-extra-<version>-generic (WiFi, ethernet, USB network drivers).
    # The extra modules package is a Recommend (not Depend) of linux-image-*-generic
    # and has no unversioned meta-package, so --no-install-recommends would skip it.
    log "[+] Installing kernel with extra hardware modules..."
    DEBIAN_FRONTEND=noninteractive chroot "${CHROOT_DIR}" apt-get install -y linux-image-generic || {
      INSTALL_EXIT=$?
      log "[!] ERROR: Kernel installation failed with exit code ${INSTALL_EXIT}"
      exit 1
    }

    log "[+] Installing ${#PACKAGES[@]} packages..."
    DEBIAN_FRONTEND=noninteractive chroot "${CHROOT_DIR}" apt-get install -y --no-install-recommends "${PACKAGES[@]}" || {
      INSTALL_EXIT=$?
      log "[!] ERROR: Package installation failed with exit code ${INSTALL_EXIT}"
      exit 1
    }
    log "[+] Package installation completed"
    
    # Install LibreWolf using extrepo (after ca-certificates and extrepo are installed)
    log "[+] Enabling LibreWolf repository via extrepo..."
    if chroot "${CHROOT_DIR}" extrepo enable librewolf 2>/dev/null; then
      log "[+] LibreWolf repository enabled"
      DEBIAN_FRONTEND=noninteractive chroot "${CHROOT_DIR}" apt-get update
      log "[+] Installing LibreWolf..."
      DEBIAN_FRONTEND=noninteractive chroot "${CHROOT_DIR}" apt-get install -y --no-install-recommends librewolf || {
        log "[!] WARNING: LibreWolf installation failed, continuing without it"
      }
    else
      log "[!] WARNING: Failed to enable LibreWolf repository via extrepo"
    fi
  fi

  # Save base chroot cache for future incremental builds. Skip in release mode
  # so CI tag builds do not write a multi-GB tarball beside the live chroot.
  if [[ "${RELEASE_MODE}" == "1" ]]; then
    log "[+] Skipping base chroot cache save (release mode)"
  else
    log "[+] Saving base chroot cache..."
    safe_mkdir "${CACHE_DIR}"
    # Unmount all filesystems before tarring (proc/sys/dev cause permission errors)
    unmount_chroot
    tar -cf "${BASE_CHROOT_CACHE}" -C "${CHROOT_DIR}" .
    echo "${CURRENT_BASE_HASH}" > "${BASE_CHROOT_HASH_FILE}"
    # Remount all filesystems
    mount_chroot
  fi
fi

# Copy overlay files
log "[+] Copying overlay files..."
if [[ -d "${CONFIG_DIR}/includes.chroot" ]]; then
  rsync -a "${CONFIG_DIR}/includes.chroot/" "${CHROOT_DIR}/"
fi

# Set execute permissions on overlay scripts (git doesn't preserve execute bits)
log "[+] Setting execute permissions on overlay scripts..."
chmod +x "${CHROOT_DIR}/usr/local/bin/gyros-user-setup.sh" 2>/dev/null || true
chmod +x "${CHROOT_DIR}/usr/local/bin/gyros-network-setup.sh" 2>/dev/null || true
chmod +x "${CHROOT_DIR}/usr/local/bin/setup-lightdm-autologin.sh" 2>/dev/null || true
chmod +x "${CHROOT_DIR}/usr/local/bin/gyros-xfce-backdrop.sh" 2>/dev/null || true
chmod +x "${CHROOT_DIR}/usr/lib/systemd/system-shutdown/noprompt-poweroff.sh" 2>/dev/null || true
chmod +x "${CHROOT_DIR}/etc/NetworkManager/dispatcher.d/99-gyros-network" 2>/dev/null || true
chmod +x "${CHROOT_DIR}/etc/skel/verify-gyros.sh" 2>/dev/null || true

log "[+] Updating icon caches..."
for theme in Papirus-Dark Papirus Adwaita hicolor; do
  if [[ -d "${CHROOT_DIR}/usr/share/icons/${theme}" ]]; then
    chroot "${CHROOT_DIR}" gtk-update-icon-cache -f "/usr/share/icons/${theme}" 2>/dev/null || true
  fi
done

# Non-prompt shutdown configuration provided by overlay files:
# - config/includes.chroot/etc/systemd/logind.conf
# - config/includes.chroot/usr/lib/systemd/system-shutdown/noprompt-poweroff.sh
# - config/includes.chroot/etc/systemd/system/casper.service.d/noprompt.conf
# - config/includes.chroot/etc/tmpfiles.d/casper-noprompt.conf

# Enable core services
log "[+] Configuring services..."
for svc in NetworkManager.service lightdm.service; do
  chroot "${CHROOT_DIR}" systemctl enable "${svc}" || {
    log "[!] ERROR: Failed to enable ${svc}"
    exit 1
  }
done
chroot "${CHROOT_DIR}" systemctl enable apparmor 2>/dev/null || true
chroot "${CHROOT_DIR}" systemctl enable ufw 2>/dev/null || true

# Configure firewall: default deny inbound, allow outbound
# ufw.conf ships with ENABLED=no — flip to yes so ufw.service activates rules on boot
# Default policies (DROP inbound, ACCEPT outbound) and before.rules (loopback, DHCP,
# established/related, ICMP) are already correct out of the box
if [[ -f "${CHROOT_DIR}/etc/ufw/ufw.conf" ]]; then
  sed -i 's/^ENABLED=no/ENABLED=yes/' "${CHROOT_DIR}/etc/ufw/ufw.conf"
  log "[+] Firewall (ufw) enabled with default-deny inbound"
fi

# Apply systemd presets (enables GyrOS services; overlay has no graphical.target.wants)
# Preset file: config/includes.chroot/etc/systemd/system-preset/99-gyros.preset
log "[+] Applying systemd presets..."
chroot "${CHROOT_DIR}" systemctl daemon-reload 2>/dev/null || true
if ! chroot "${CHROOT_DIR}" systemctl preset-all; then
  log "[!] WARNING: systemctl preset-all failed; will enable GyrOS units explicitly"
fi

GYROS_PRESET_UNITS=(
  gyros-user-setup.service
  gyros-network-setup.service
  lightdm-autologin-setup.service
)
for svc in "${GYROS_PRESET_UNITS[@]}"; do
  if ! chroot "${CHROOT_DIR}" systemctl is-enabled "${svc}" >/dev/null 2>&1; then
    log "[!] ${svc} not enabled by preset-all, enabling explicitly"
    chroot "${CHROOT_DIR}" systemctl enable "${svc}" || {
      log "[!] ERROR: Failed to enable ${svc}"
      exit 1
    }
  fi
  if ! chroot "${CHROOT_DIR}" systemctl is-enabled "${svc}" >/dev/null 2>&1; then
    log "[!] ERROR: ${svc} is not enabled (preset-all/enable failed in chroot)"
    exit 1
  fi
  log "[+] Enabled ${svc}"
done

# Mask services to completely prevent them from starting (more strict than disable)
# These services are security/attack surface concerns for a RAM-only live system
log "[+] Masking unnecessary services..."
SERVICES_TO_MASK=(
  casper-md5check.service
  apt-daily.service apt-daily.timer
  apt-daily-upgrade.service apt-daily-upgrade.timer
  unattended-upgrades.service
  update-notifier.service
  logrotate.timer
  systemd-update-done.service
  packagekit.service packagekit-offline-update.service
  udisks2.service
  timesyncd.service
  ModemManager.service
  bluetooth.service
  cups.service cups-browsed.service
  avahi-daemon.service avahi-daemon.socket
  debug-shell.service
)
for svc in "${SERVICES_TO_MASK[@]}"; do
  chroot "${CHROOT_DIR}" systemctl mask "$svc" 2>/dev/null || true
done

# Systemd service hardening provided by overlay files:
# - config/includes.chroot/etc/systemd/system/NetworkManager.service.d/override.conf
# NetworkManager configuration provided by overlay:
# - config/includes.chroot/etc/NetworkManager/NetworkManager.conf

# Create fallback resolv.conf with public DNS servers
# NetworkManager will overwrite this when it connects, but this ensures DNS works
# Remove symlink first (Ubuntu points resolv.conf at systemd-resolved, which doesn't exist in chroot)
rm -f "${CHROOT_DIR}/etc/resolv.conf"
cat > "${CHROOT_DIR}/etc/resolv.conf" << 'EOF'
# Fallback DNS - NetworkManager will update this on connection
# Cloudflare (primary), Google (fallback)
nameserver 1.1.1.1
nameserver 1.0.0.1
nameserver 8.8.8.8
EOF

# NetworkManager dispatcher script provided by overlay:
# - config/includes.chroot/etc/NetworkManager/dispatcher.d/99-gyros-network

# Network setup service and script are provided by overlay files:
# - config/includes.chroot/etc/systemd/system/gyros-network-setup.service
# - config/includes.chroot/usr/local/bin/gyros-network-setup.sh
# Service is enabled via 99-gyros.preset

# LightDM autologin service provided by overlay files:
# - config/includes.chroot/usr/local/bin/setup-lightdm-autologin.sh
# - config/includes.chroot/etc/systemd/system/lightdm-autologin-setup.service
# Service is enabled via 99-gyros.preset (applied by preset-all above)

# Generate machine-id (will be regenerated on first boot)
rm -f "${CHROOT_DIR}/etc/machine-id"
touch "${CHROOT_DIR}/etc/machine-id"

# Harden file permissions
log "[+] Hardening file permissions..."
# Critical system files
chmod 644 "${CHROOT_DIR}/etc/passwd" 2>/dev/null || true
chmod 640 "${CHROOT_DIR}/etc/shadow" 2>/dev/null || true
chmod 644 "${CHROOT_DIR}/etc/group" 2>/dev/null || true
chmod 440 "${CHROOT_DIR}/etc/sudoers" 2>/dev/null || true
chmod 750 "${CHROOT_DIR}/etc/sudoers.d" 2>/dev/null || true
# Fix ownership (rsync preserves source uid, but sudoers must be root-owned)
chown root:root "${CHROOT_DIR}/etc/sudoers" 2>/dev/null || true
chown root:root "${CHROOT_DIR}/etc/sudoers.d" 2>/dev/null || true
chown -R root:root "${CHROOT_DIR}/etc/sudoers.d/"* 2>/dev/null || true
chmod 440 "${CHROOT_DIR}/etc/sudoers.d/"* 2>/dev/null || true

# Configure ping to work without setuid (use capabilities instead)
log "[+] Configuring ping with CAP_NET_RAW capability..."
if [[ -f "${CHROOT_DIR}/usr/bin/ping" ]]; then
  # Remove setuid if present, then add CAP_NET_RAW capability
  chmod u-s "${CHROOT_DIR}/usr/bin/ping" 2>/dev/null || true
  chroot "${CHROOT_DIR}" setcap cap_net_raw+ep /usr/bin/ping 2>/dev/null || {
    log "[!] WARNING: Could not set CAP_NET_RAW on ping (setcap may not be available)"
  }
fi

# Clean up chroot
log "[+] Cleaning up chroot..."
rm -rf "${CHROOT_DIR}"/var/lib/apt/lists/*
rm -rf "${CHROOT_DIR}"/tmp/*
rm -f "${CHROOT_DIR}/usr/sbin/policy-rc.d"

# Remove unused locales to reduce image size (keep English only)
log "[+] Removing unused locales..."
find "${CHROOT_DIR}/usr/share/locale" -mindepth 1 -maxdepth 1 ! -name 'en*' ! -name 'locale.alias' -exec rm -rf {} + 2>/dev/null || true

# Remove documentation to reduce image size
log "[+] Removing documentation..."
rm -rf "${CHROOT_DIR}/usr/share/doc"/* 2>/dev/null || true
rm -rf "${CHROOT_DIR}/usr/share/man"/* 2>/dev/null || true
rm -rf "${CHROOT_DIR}/usr/share/info"/* 2>/dev/null || true

# Remove other unnecessary files
rm -rf "${CHROOT_DIR}/var/log"/* 2>/dev/null || true
rm -rf "${CHROOT_DIR}/var/cache/apt/archives"/*.deb 2>/dev/null || true

# Unmount before creating squashfs
cleanup_mounts
phase_end

# =============================================================================
# PHASE 3: Create ISO structure
# =============================================================================
phase_start
log "[+] Phase 3: Creating ISO structure"

safe_mkdir "${IMAGE_DIR}/casper"
safe_mkdir "${IMAGE_DIR}/boot/grub"
safe_mkdir "${IMAGE_DIR}/EFI/boot"
safe_mkdir "${IMAGE_DIR}/.disk"

# Copy kernel and initrd
KERNEL=$(ls "${CHROOT_DIR}"/boot/vmlinuz-* 2>/dev/null | sort -V | tail -1)
INITRD=$(ls "${CHROOT_DIR}"/boot/initrd.img-* 2>/dev/null | sort -V | tail -1)

if [[ -z "${KERNEL}" || -z "${INITRD}" ]]; then
  log "[!] ERROR: Kernel or initrd not found in chroot"
  exit 1
fi

cp "${KERNEL}" "${IMAGE_DIR}/casper/vmlinuz"
cp "${INITRD}" "${IMAGE_DIR}/casper/initrd"
log "[+] Copied kernel: $(basename "${KERNEL}")"

# Memory wipe relies on init_on_free=1 kernel parameter which automatically
# zeros memory when freed during orderly shutdown.

# Create filesystem.squashfs with configurable compression
log "[+] Creating squashfs filesystem (compression: ${COMP_TYPE}, processors: ${SQUASHFS_PROCS})..."

# Build compression options based on type
SQUASHFS_COMP_OPTS="-comp ${COMP_TYPE}"
case "${COMP_TYPE}" in
  xz)
    # Maximum compression for releases
    SQUASHFS_COMP_OPTS+=" -b 1M -Xdict-size 100%"
    ;;
  gzip)
    # Good balance of speed and size (legacy option)
    SQUASHFS_COMP_OPTS+=" -b 256K"
    ;;
  zstd)
    # Better compression than gzip, faster than xz (default)
    SQUASHFS_COMP_OPTS+=" -b 256K -Xcompression-level 15"
    ;;
  lz4)
    # Fast compression for debugging
    SQUASHFS_COMP_OPTS+=" -b 256K -Xhc"
    ;;
esac

# Create squashfs
# Note: /lib/modules is NOT excluded, so kernel modules will be included
log "[+] Creating squashfs (kernel modules in /lib/modules will be included)..."
mksquashfs "${CHROOT_DIR}" "${IMAGE_DIR}/casper/filesystem.squashfs" \
  ${SQUASHFS_COMP_OPTS} \
  -processors "${SQUASHFS_PROCS}" \
  -e "${CHROOT_DIR}/boot/*" \
  -e "${CHROOT_DIR}/var/cache/apt/archives/*" \
  -e "${CHROOT_DIR}/var/lib/apt/lists/*" \
  -e "${CHROOT_DIR}/tmp/*" \
  -e "${CHROOT_DIR}/var/log/*" \
  -e "${CHROOT_DIR}/root/.bash_history" \
  -e "${CHROOT_DIR}/root/.*history" \
  -e "${CHROOT_DIR}/home/*/.*history" \
  -e "${CHROOT_DIR}/etc/ssh/ssh_host_*" \
  -e "${CHROOT_DIR}/var/lib/dbus/machine-id" \
  2>&1 | grep -v "^Cannot stat exclude" || { EXIT_CODE=${PIPESTATUS[0]}; [ $EXIT_CODE -ne 0 ] && exit $EXIT_CODE || true; }

# Create filesystem.size
du -sx --block-size=1 "${CHROOT_DIR}" | cut -f1 > "${IMAGE_DIR}/casper/filesystem.size"

# Create filesystem.manifest
chroot "${CHROOT_DIR}" dpkg-query -W --showformat='${Package} ${Version}\n' > "${IMAGE_DIR}/casper/filesystem.manifest" 2>/dev/null || true

# Create .disk/info
echo "${IMAGE_NAME} ${RELEASE} - $(date +%Y%m%d)" > "${IMAGE_DIR}/.disk/info"
phase_end

# =============================================================================
# PHASE 4: Configure GRUB bootloader (with caching)
# =============================================================================
phase_start
log "[+] Phase 4: Configuring GRUB bootloader"

# Create GRUB configuration
# Check for GRUB password (optional - rarely needed for portable live systems)
GRUB_PASSWORD_HASH=""
if [[ -n "${GRUB_PASSWORD_FILE}" && -f "${GRUB_PASSWORD_FILE}" ]]; then
  GRUB_PASSWORD_HASH=$(cat "${GRUB_PASSWORD_FILE}")
  log "[+] GRUB password protection enabled (from file)"
elif [[ -n "${GRUB_PASSWORD}" ]]; then
  GRUB_PASSWORD_HASH="${GRUB_PASSWORD}"
  log "[+] GRUB password protection enabled"
fi

cat > "${IMAGE_DIR}/boot/grub/grub.cfg" << EOF
set timeout=5
set default=0

# Filesystem and partition modules (ensures GRUB can find boot media on any firmware)
insmod part_gpt
insmod part_msdos
insmod fat
insmod iso9660
insmod search_fs_file
insmod search_label

# Graphics
insmod all_video
insmod gfxterm
insmod png

set gfxmode=auto
terminal_output gfxterm || terminal_output console

# Locate the boot media by its .disk/info marker file
search --no-floppy --set=root --file /.disk/info
set prefix=(\$root)/boot/grub
EOF

# Add password protection if configured
if [[ -n "${GRUB_PASSWORD_HASH}" ]]; then
  cat >> "${IMAGE_DIR}/boot/grub/grub.cfg" << EOF

# Password protection - requires authentication to edit boot parameters
set superusers="grub"
password_pbkdf2 grub ${GRUB_PASSWORD_HASH}
EOF
fi

cat >> "${IMAGE_DIR}/boot/grub/grub.cfg" << EOF

menuentry "${IMAGE_NAME} - Secure Live (RAM only)" {
    linux /casper/vmlinuz ${BOOT_PARAMS_SAFE}
    initrd /casper/initrd
}

menuentry "Check disc for defects" {
    linux /casper/vmlinuz boot=casper integrity-check ---
    initrd /casper/initrd
}
EOF

# Include "Boot from first hard disk" option (useful for portable live systems)
cat >> "${IMAGE_DIR}/boot/grub/grub.cfg" << 'EOF'

menuentry "Boot from first hard disk" {
    insmod chain
    if [ "${grub_platform}" = "efi" ]; then
        # EFI: return to firmware boot order (boots next entry, typically installed OS)
        exit
    else
        # BIOS: chainload MBR of first hard disk
        set root=(hd0)
        chainloader +1
    fi
}
EOF

# Create loopback.cfg for ISO-on-disk boot (e.g., Ventoy, GRUB loopback mount)
# Ubuntu standard: enables booting the ISO without dd'ing to USB
cat > "${IMAGE_DIR}/boot/grub/loopback.cfg" << EOF
menuentry "${IMAGE_NAME} - Secure Live (RAM only)" {
    linux /casper/vmlinuz ${BOOT_PARAMS_SAFE} iso-scan/filename=\${iso_path}
    initrd /casper/initrd
}
EOF

# Copy GRUB modules for BIOS
if [[ -d "/usr/lib/grub/i386-pc" ]]; then
  cp -r /usr/lib/grub/i386-pc "${IMAGE_DIR}/boot/grub/"
fi

# Copy GRUB modules for EFI (signed GRUB loads additional modules from $prefix/x86_64-efi/)
if [[ -d "/usr/lib/grub/x86_64-efi" ]]; then
  cp -r /usr/lib/grub/x86_64-efi "${IMAGE_DIR}/boot/grub/"
fi

# Create a bootstrap config that finds the ISO and chains to the real config
# Uses /.disk/info as search target (Ubuntu standard: small marker file, fast & reliable)
cat > "${IMAGE_DIR}/boot/grub/grub-embed.cfg" <<'EOF'
search --no-floppy --set=root --file /.disk/info
set prefix=($root)/boot/grub
configfile $prefix/grub.cfg
EOF

# ── Locate signed Secure Boot binaries ──
# Ubuntu/Debian provide Microsoft-signed shim and Canonical-signed GRUB.
# This is the standard boot chain: UEFI firmware → shim → signed GRUB → grub.cfg
SHIM_EFI=""
for p in \
  /usr/lib/shim/shimx64.efi.signed.latest \
  /usr/lib/shim/shimx64.efi.dualsigned \
  /usr/lib/shim/shimx64.efi.signed; do
  if [[ -f "$p" ]]; then SHIM_EFI="$p"; break; fi
done

GRUB_EFI_SIGNED=""
for p in \
  /usr/lib/grub/x86_64-efi-signed/grubx64.efi.signed; do
  if [[ -f "$p" ]]; then GRUB_EFI_SIGNED="$p"; break; fi
done

# MOK Manager (optional, allows enrolling Machine Owner Keys for custom keys)
MOK_EFI=""
for p in \
  /usr/lib/shim/mmx64.efi.signed \
  /usr/lib/shim/mmx64.efi; do
  if [[ -f "$p" ]]; then MOK_EFI="$p"; break; fi
done

if [[ -z "${SHIM_EFI}" || -z "${GRUB_EFI_SIGNED}" ]]; then
  log "[!] ERROR: Signed Secure Boot binaries not found."
  log "[!]   shim-signed package provides shimx64.efi.signed"
  log "[!]   grub-efi-amd64-signed package provides grubx64.efi.signed"
  log "[!]   Install with: apt install shim-signed grub-efi-amd64-signed"
  exit 1
else
  log "[+] Found signed Secure Boot binaries:"
  log "[+]   shim: ${SHIM_EFI}"
  log "[+]   GRUB: ${GRUB_EFI_SIGNED}"
  [[ -n "${MOK_EFI}" ]] && log "[+]   MOK manager: ${MOK_EFI}"
fi

# Create EFI/boot/grub.cfg bootstrap config
# The signed GRUB from Ubuntu tries $cmdpath/grub.cfg as a fallback when its
# built-in UUID search fails (which it will on live media). This bootstrap
# config searches for the ISO filesystem and chains to the real grub.cfg.
# Uses /.disk/info as search target (Ubuntu standard: small marker file, fast & reliable)
cat > "${IMAGE_DIR}/EFI/boot/grub.cfg" << 'EOFGRUB'
search --no-floppy --set=root --file /.disk/info
set prefix=($root)/boot/grub
configfile $prefix/grub.cfg
EOFGRUB

# Check if we can use cached GRUB images (they rarely change)
safe_mkdir "${GRUB_CACHE_DIR}"
GRUB_ELTORITO_CACHE="${GRUB_CACHE_DIR}/bios_eltorito.img"
GRUB_EFI_CACHE="${GRUB_CACHE_DIR}/efiboot.img"
EFI_IMG="${IMAGE_DIR}/boot/grub/efiboot.img"

# GRUB/shim images only need rebuilding if packages change (rare)
GRUB_VERSION_FILE="${GRUB_CACHE_DIR}/grub-version"
CURRENT_GRUB_VERSION=$(dpkg -l grub-pc-bin grub-efi-amd64-bin shim-signed grub-efi-amd64-signed 2>/dev/null | grep "^ii" | awk '{print $2"-"$3}' | sort | sha256sum | cut -d' ' -f1)
CACHED_GRUB_VERSION=""
[[ -f "${GRUB_VERSION_FILE}" ]] && CACHED_GRUB_VERSION=$(cat "${GRUB_VERSION_FILE}")

if [[ "${RELEASE_MODE}" != "1" && -f "${GRUB_ELTORITO_CACHE}" && -f "${GRUB_EFI_CACHE}" && "${CURRENT_GRUB_VERSION}" == "${CACHED_GRUB_VERSION}" ]]; then
  log "[+] Using cached GRUB images..."
  cp "${GRUB_ELTORITO_CACHE}" "${IMAGE_DIR}/boot/grub/bios_eltorito.img"
  cp "${GRUB_EFI_CACHE}" "${IMAGE_DIR}/boot/grub/efiboot.img"
  # Restore EFI directory from the cached efiboot.img
  EFI_MOUNT=$(mktemp -d)
  mount -o loop,ro "${IMAGE_DIR}/boot/grub/efiboot.img" "${EFI_MOUNT}"
  cp -a "${EFI_MOUNT}/EFI/boot/"* "${IMAGE_DIR}/EFI/boot/"
  umount "${EFI_MOUNT}"
  rmdir "${EFI_MOUNT}"
else
  # ── Create BIOS boot image (unchanged, for legacy BIOS boot) ──
  log "[+] Creating BIOS boot image..."
  grub-mkstandalone \
    --format=i386-pc \
    --output="${IMAGE_DIR}/boot/grub/bios.img" \
    --install-modules="linux normal iso9660 biosdisk memdisk search tar ls configfile" \
    --modules="linux normal iso9660 biosdisk search configfile" \
    --locales="" \
    --fonts="" \
    "boot/grub/grub.cfg=${IMAGE_DIR}/boot/grub/grub-embed.cfg"

  # Combine with cdboot for El Torito
  cat /usr/lib/grub/i386-pc/cdboot.img "${IMAGE_DIR}/boot/grub/bios.img" > "${IMAGE_DIR}/boot/grub/bios_eltorito.img"

  # ── Create EFI boot image with Secure Boot support ──
  log "[+] Creating EFI boot image..."

  # Secure Boot chain: firmware loads shim (bootx64.efi) → shim loads grubx64.efi
  # Size: shim (~1.3MB) + GRUB (~1.8MB) + MOK (~1.2MB) + config + FAT overhead
  EFI_SIZE=8  # MB
  dd if=/dev/zero of="${EFI_IMG}" bs=1M count=${EFI_SIZE} status=none
  mkfs.vfat "${EFI_IMG}" >/dev/null

  EFI_MOUNT=$(mktemp -d)
  mount -o loop "${EFI_IMG}" "${EFI_MOUNT}"
  mkdir -p "${EFI_MOUNT}/EFI/boot"

  # bootx64.efi is the UEFI default path for removable media
  # Shim goes here so the firmware loads it first
  cp "${SHIM_EFI}" "${EFI_MOUNT}/EFI/boot/bootx64.efi"
  # Shim then chainloads grubx64.efi from the same directory
  cp "${GRUB_EFI_SIGNED}" "${EFI_MOUNT}/EFI/boot/grubx64.efi"
  # MOK Manager for key enrollment (optional but useful)
  [[ -n "${MOK_EFI}" ]] && cp "${MOK_EFI}" "${EFI_MOUNT}/EFI/boot/mmx64.efi"
  # Bootstrap grub.cfg in the ESP so signed GRUB can find it via $cmdpath
  cp "${IMAGE_DIR}/EFI/boot/grub.cfg" "${EFI_MOUNT}/EFI/boot/grub.cfg"

  # Also populate the ISO EFI directory with the same signed binaries
  cp "${EFI_MOUNT}/EFI/boot/bootx64.efi" "${IMAGE_DIR}/EFI/boot/"
  cp "${EFI_MOUNT}/EFI/boot/grubx64.efi" "${IMAGE_DIR}/EFI/boot/"
  [[ -n "${MOK_EFI}" ]] && cp "${EFI_MOUNT}/EFI/boot/mmx64.efi" "${IMAGE_DIR}/EFI/boot/"

  umount "${EFI_MOUNT}"
  rmdir "${EFI_MOUNT}"
  log "[+] EFI boot image created with signed Secure Boot chain"

  # Cache the GRUB images for future builds
  log "[+] Caching GRUB images..."
  cp "${IMAGE_DIR}/boot/grub/bios_eltorito.img" "${GRUB_ELTORITO_CACHE}"
  cp "${IMAGE_DIR}/boot/grub/efiboot.img" "${GRUB_EFI_CACHE}"
  echo "${CURRENT_GRUB_VERSION}" > "${GRUB_VERSION_FILE}"
fi

phase_end

# =============================================================================
# PHASE 5: Create ISO
# =============================================================================
phase_start
log "[+] Phase 5: Creating ISO image"

ISO_PATH="${WORKDIR}/${ISO_NAME}"

# Convert volume ID to ISO 9660 compliant format (uppercase, underscores instead of hyphens, max 32 chars)
VOLID=$(echo "${IMAGE_NAME}" | tr '[:lower:]' '[:upper:]' | tr '-' '_' | cut -c1-32)

# Create hybrid ISO with proper BIOS + UEFI/Secure Boot support
# This matches the Ubuntu official ISO structure (per xorriso author Thomas Schmitt).
# Key flags explained:
#   -r                        Rock Ridge extensions (POSIX attrs, long filenames)
#   -partition_offset 16      Sector alignment (avoids ISO9660/MBR overlap)
#   --mbr-force-bootable      Set MBR boot flag (some BIOS firmware requires it)
#   -appended_part_as_gpt     Register appended EFI partition in GPT (CRITICAL for Secure Boot)
#   -iso_mbr_part_type ...    Set ISO MBR partition type to MS basic data GUID (firmware compat)
#   --interval:appended_partition_2  EFI El Torito references appended partition (not ISO file)
#   28732ac11ff8d211ba4b00a0c93ec93b  EFI System Partition GUID (little-endian)
#   a2a0d0ebe5b9334487c068b6b72699c7  Microsoft basic data GUID (little-endian)

xorriso -as mkisofs \
  -r \
  -iso-level 3 \
  -volid "${VOLID}" \
  --grub2-mbr /usr/lib/grub/i386-pc/boot_hybrid.img \
  -partition_offset 16 \
  --mbr-force-bootable \
  -append_partition 2 28732ac11ff8d211ba4b00a0c93ec93b "${EFI_IMG}" \
  -appended_part_as_gpt \
  -iso_mbr_part_type a2a0d0ebe5b9334487c068b6b72699c7 \
  -c /boot.catalog \
  -b /boot/grub/bios_eltorito.img \
    -no-emul-boot \
    -boot-load-size 4 \
    -boot-info-table \
    --grub2-boot-info \
  -eltorito-alt-boot \
    -e '--interval:appended_partition_2:::' \
    -no-emul-boot \
  -output "${ISO_PATH}" \
  "${IMAGE_DIR}"
phase_end

# Generate ISO checksum
log "[+] Generating ISO checksum..."
sha256sum "${ISO_PATH}" > "${ISO_PATH}.sha256"
log "[+] ISO checksum: $(cat "${ISO_PATH}.sha256")"

# =============================================================================
# Complete
# =============================================================================
BUILD_END=$(date +%s)
BUILD_DURATION=$((BUILD_END - BUILD_START))
BUILD_MINS=$((BUILD_DURATION / 60))
BUILD_SECS=$((BUILD_DURATION % 60))
ISO_SIZE=$(du -h "${ISO_PATH}" | cut -f1)

log "[+] Build complete in ${BUILD_MINS}m ${BUILD_SECS}s"
log "[+] ISO: ${ISO_PATH} (${ISO_SIZE})"

# Calculate cache sizes
CACHE_SIZE="N/A"
[[ -d "${CACHE_DIR}" ]] && CACHE_SIZE=$(du -sh "${CACHE_DIR}" 2>/dev/null | cut -f1)

echo ""
echo "=============================================="
echo " Build Complete!"
echo "=============================================="
echo " ISO: ${ISO_PATH}"
echo " Size: ${ISO_SIZE}"
echo " Time: ${BUILD_MINS}m ${BUILD_SECS}s"
echo " Compression: ${COMP_TYPE}"
if [[ "${USE_CACHED_CHROOT}" == "true" ]]; then
  echo " Chroot: CACHED (fast rebuild)"
else
  echo " Chroot: FRESH (cache saved for next build)"
fi
echo " Cache size: ${CACHE_SIZE}"
echo ""
echo " For faster debug builds:"
echo "   sudo ./build.sh --fast"
echo ""
echo " Write to USB:"
echo "   udisksctl unmount -b /dev/sdX1"
echo "   sudo dd if=${ISO_PATH} of=/dev/sdX bs=4M status=progress conv=fsync"
echo ""
echo " Test in QEMU (BIOS):"
echo "   qemu-system-x86_64 -m 4096 -cdrom ${ISO_PATH}"
echo ""
echo " Test in QEMU (UEFI):"
echo "   qemu-system-x86_64 -m 4096 -bios /usr/share/ovmf/OVMF.fd -cdrom ${ISO_PATH}"
echo "=============================================="
