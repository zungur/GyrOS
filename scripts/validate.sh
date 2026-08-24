#!/usr/bin/env bash
# Validate GyrOS build configuration without requiring root.
# Run this to check for issues before running the full build.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT_DIR="$(cd "${SCRIPT_DIR}/.." && pwd)"
CONFIG_DIR="${ROOT_DIR}/config"

# Colors for output
RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
NC='\033[0m' # No Color

ERRORS=0
WARNINGS=0

error() {
  echo -e "${RED}[ERROR]${NC} $*" >&2
  ERRORS=$((ERRORS + 1))
}

warn() {
  echo -e "${YELLOW}[WARN]${NC} $*" >&2
  WARNINGS=$((WARNINGS + 1))
}

ok() {
  echo -e "${GREEN}[OK]${NC} $*"
}

info() {
  echo -e "[INFO] $*"
}

# =============================================================================
# Validate environment
# =============================================================================
echo "=== GyrOS Build Validation ==="
echo ""

info "Checking build environment..."

# Check if we can detect Ubuntu release
if [[ -f /etc/os-release ]]; then
  . /etc/os-release
  DETECTED_RELEASE="${VERSION_CODENAME:-}"
  if [[ -n "${DETECTED_RELEASE}" ]]; then
    ok "Detected Ubuntu release: ${DETECTED_RELEASE}"
    if [[ "${DETECTED_RELEASE}" != "resolute" ]]; then
      warn "Host VERSION_CODENAME is ${DETECTED_RELEASE}, expected resolute (Ubuntu 26.04)"
    fi
  else
    warn "Could not detect Ubuntu release codename from /etc/os-release"
  fi
else
  warn "/etc/os-release not found - release detection may fail"
fi

# =============================================================================
# Validate package lists
# =============================================================================
echo ""
info "Validating package lists..."

PACKAGE_LISTS=("${CONFIG_DIR}"/package-lists/*.list.chroot)
if [[ ${#PACKAGE_LISTS[@]} -eq 0 ]]; then
  error "No package lists found in ${CONFIG_DIR}/package-lists/"
else
  TOTAL_PACKAGES=0
  for list in "${PACKAGE_LISTS[@]}"; do
    if [[ -f "${list}" ]]; then
      list_name=$(basename "${list}")
      pkg_count=0
      line_num=0
      while IFS= read -r line || [[ -n "${line}" ]]; do
        line_num=$((line_num + 1))
        # Strip comments and whitespace
        pkg=$(echo "${line}" | sed 's/#.*//' | tr -d '[:space:]')
        if [[ -n "${pkg}" ]]; then
          # Validate package name format
          if [[ ! "${pkg}" =~ ^[a-zA-Z0-9][a-zA-Z0-9._+-]*$ ]]; then
            error "${list_name}:${line_num}: Invalid package name format: ${pkg}"
          elif [[ ${#pkg} -gt 214 ]]; then
            error "${list_name}:${line_num}: Package name too long: ${pkg}"
          else
            pkg_count=$((pkg_count + 1))
          fi
        fi
      done < "${list}"
      ok "${list_name}: ${pkg_count} packages"
      TOTAL_PACKAGES=$((TOTAL_PACKAGES + pkg_count))
    fi
  done
  info "Total packages to install: ${TOTAL_PACKAGES}"
fi

# =============================================================================
# Validate overlay files
# =============================================================================
echo ""
info "Validating overlay files (config/includes.chroot/)..."

INCLUDES_DIR="${CONFIG_DIR}/includes.chroot"
if [[ ! -d "${INCLUDES_DIR}" ]]; then
  error "Overlay directory not found: ${INCLUDES_DIR}"
else
  # Check for required files
  REQUIRED_FILES=(
    "etc/skel/verify-gyros.sh"
    "etc/sysctl.d/99-gyros.conf"
    "etc/modprobe.d/99-gyros.conf"
    "etc/systemd/logind.conf"
    "etc/systemd/coredump.conf.d/disable.conf"
    "etc/security/limits.d/99-gyros.conf"
    "etc/NetworkManager/NetworkManager.conf"
    "etc/polkit-1/rules.d/50-gyros-power.rules"
    "etc/systemd/system/gyros-network-setup.service"
    "etc/systemd/system/gyros-user-setup.service"
    "etc/systemd/system/lightdm-autologin-setup.service"
    "etc/lightdm/lightdm.conf.d/50-gyros.conf"
    "etc/xdg/xfce4/panel/default.xml"
    "etc/xdg/xfce4/xfconf/xfce-perchannel-xml/xfce4-desktop.xml"
    "etc/xdg/xfce4/xfconf/xfce-perchannel-xml/xfce4-session.xml"
    "etc/xdg/autostart/gyros-xfce-backdrop.desktop"
    "usr/local/bin/gyros-network-setup.sh"
    "usr/local/bin/gyros-user-setup.sh"
    "usr/local/bin/gyros-xfce-backdrop.sh"
    "usr/local/bin/setup-lightdm-autologin.sh"
    "usr/share/backgrounds/gyros-wallpaper.png"
    "usr/share/icons/default/index.theme"
    "etc/systemd/system-preset/99-gyros.preset"
  )
  
  for file in "${REQUIRED_FILES[@]}"; do
    if [[ -f "${INCLUDES_DIR}/${file}" ]]; then
      ok "Found: ${file}"
    else
      error "Missing overlay file: ${file}"
    fi
  done

  PRESET_FILE="${INCLUDES_DIR}/etc/systemd/system-preset/99-gyros.preset"
  if [[ -f "${PRESET_FILE}" ]]; then
    for unit in gyros-user-setup.service gyros-network-setup.service lightdm-autologin-setup.service; do
      if grep -qE "^enable[[:space:]]+${unit}([[:space:]]|#|$)" "${PRESET_FILE}"; then
        ok "Preset enables ${unit}"
      else
        error "99-gyros.preset must contain: enable ${unit}"
      fi
    done
  fi

  if [[ -e "${INCLUDES_DIR}/etc/systemd/system/graphical.target.wants" ]]; then
    error "graphical.target.wants is present; enable GyrOS units via 99-gyros.preset only"
  else
    ok "No graphical.target.wants overlay (preset-only enablement)"
  fi
  
  # Check for executable scripts
  EXEC_SCRIPTS=(
    "usr/lib/systemd/system-shutdown/noprompt-poweroff.sh"
    "usr/local/bin/gyros-network-setup.sh"
    "usr/local/bin/gyros-user-setup.sh"
    "usr/local/bin/gyros-xfce-backdrop.sh"
    "usr/local/bin/setup-lightdm-autologin.sh"
    "etc/NetworkManager/dispatcher.d/99-gyros-network"
    "etc/skel/verify-gyros.sh"
  )
  
  for script in "${EXEC_SCRIPTS[@]}"; do
    if [[ -f "${INCLUDES_DIR}/${script}" ]]; then
      # Note: we can't check +x here since git may not preserve it
      # The build script will set permissions
      ok "Script exists: ${script}"
    fi
  done
  
  # Count total overlay files
  overlay_count=$(find "${INCLUDES_DIR}" -type f 2>/dev/null | wc -l)
  info "Total overlay files: ${overlay_count}"
  info "Base chroot cache hash includes package lists and config/includes.chroot/"

  # Leftover SDDM/LXQt paths from the previous desktop stack
  leftover_count=0
  while IFS= read -r -d '' leftover; do
    leftover_count=$((leftover_count + 1))
    error "Leftover SDDM/LXQt overlay path: ${leftover#${INCLUDES_DIR}/}"
  done < <(find "${INCLUDES_DIR}" \( -iname '*sddm*' -o -iname '*lxqt*' \) -print0 2>/dev/null)
  if [[ "${leftover_count}" -eq 0 ]]; then
    ok "No leftover SDDM/LXQt overlay paths"
  fi

  # Broken overlay symlinks (relative, or absolute paths mapped into the overlay)
  symlink_errors=0
  while IFS= read -r -d '' link; do
    target=$(readlink "${link}")
    rel="${link#${INCLUDES_DIR}/}"
    if [[ "${target}" == "/dev/null" ]]; then
      ok "Mask symlink: ${rel} -> /dev/null"
      continue
    fi
    if [[ "${target}" == /* ]]; then
      overlay_target="${INCLUDES_DIR}${target}"
    else
      overlay_target="$(dirname "${link}")/${target}"
    fi
    if [[ -e "${overlay_target}" || -L "${overlay_target}" ]]; then
      ok "Overlay symlink: ${rel}"
    else
      error "Broken overlay symlink: ${rel} -> ${target}"
      symlink_errors=$((symlink_errors + 1))
    fi
  done < <(find "${INCLUDES_DIR}" -type l -print0 2>/dev/null)
  if [[ "${symlink_errors}" -eq 0 ]]; then
    ok "Overlay symlinks resolve"
  fi
fi

# =============================================================================
# Check build dependencies (without installing)
# =============================================================================
echo ""
info "Checking build dependencies..."

REQUIRED_CMDS=(
  "debootstrap:debootstrap"
  "mksquashfs:squashfs-tools"
  "xorriso:xorriso"
  "grub-mkimage:grub-common"
  "mmd:mtools"
  "rsync:rsync"
)

for cmd_pkg in "${REQUIRED_CMDS[@]}"; do
  cmd="${cmd_pkg%%:*}"
  pkg="${cmd_pkg##*:}"
  if command -v "${cmd}" &>/dev/null; then
    ok "Found: ${cmd}"
  else
    warn "Missing command: ${cmd} (install with: apt install ${pkg})"
  fi
done

# =============================================================================
# Validate GRUB/EFI boot chain prerequisites
# =============================================================================
echo ""
info "Checking GRUB/EFI boot chain..."

ARCH="${ARCH:-$(dpkg --print-architecture 2>/dev/null || echo amd64)}"

# x86_64-efi GRUB modules (required for signed GRUB to load modules at runtime)
if [[ -d "/usr/lib/grub/x86_64-efi" ]]; then
  efi_mod_count=$(find /usr/lib/grub/x86_64-efi -name '*.mod' 2>/dev/null | wc -l)
  ok "Found x86_64-efi GRUB modules (${efi_mod_count} modules)"
else
  warn "Missing /usr/lib/grub/x86_64-efi/ (install: apt install grub-efi-${ARCH}-bin)"
fi

# i386-pc GRUB modules (required for BIOS boot)
if [[ "${ARCH}" == "amd64" ]]; then
  if [[ -d "/usr/lib/grub/i386-pc" ]]; then
    ok "Found i386-pc GRUB modules"
  else
    warn "Missing /usr/lib/grub/i386-pc/ (install: apt install grub-pc-bin)"
  fi
fi

# GRUB hybrid MBR boot image (required for BIOS USB boot)
if [[ -f "/usr/lib/grub/i386-pc/boot_hybrid.img" ]]; then
  ok "Found GRUB hybrid MBR image"
else
  warn "Missing boot_hybrid.img (install: apt install grub-pc-bin)"
fi

# Signed Secure Boot binaries
SHIM_FOUND=0
for p in /usr/lib/shim/shimx64.efi.signed.latest /usr/lib/shim/shimx64.efi.dualsigned /usr/lib/shim/shimx64.efi.signed; do
  if [[ -f "$p" ]]; then
    ok "Found signed shim: $p"
    SHIM_FOUND=1
    break
  fi
done
if [[ "${SHIM_FOUND}" -eq 0 ]]; then
  warn "No signed shim found (install: apt install shim-signed). Secure Boot will not work."
fi

if [[ -f "/usr/lib/grub/x86_64-efi-signed/grubx64.efi.signed" ]]; then
  ok "Found signed GRUB EFI binary"
else
  warn "Missing signed grubx64.efi (install: apt install grub-efi-amd64-signed). Secure Boot will not work."
fi

# =============================================================================
# Validate configuration variables
# =============================================================================
echo ""
info "Checking configuration variables..."

# IMAGE_NAME
IMAGE_NAME="${IMAGE_NAME:-gyros}"
if [[ "${IMAGE_NAME}" =~ ^[a-zA-Z0-9][a-zA-Z0-9._-]{0,63}$ ]]; then
  ok "IMAGE_NAME: ${IMAGE_NAME}"
else
  error "Invalid IMAGE_NAME: ${IMAGE_NAME}"
fi

# MIRROR
MIRROR="${MIRROR:-http://archive.ubuntu.com/ubuntu}"
if [[ "${MIRROR}" =~ ^https?://[a-zA-Z0-9.-]+(/.*)?$ ]]; then
  ok "MIRROR: ${MIRROR}"
else
  error "Invalid MIRROR URL: ${MIRROR}"
fi

# ARCH
ARCH="${ARCH:-$(dpkg --print-architecture 2>/dev/null || echo amd64)}"
ok "ARCH: ${ARCH}"

ok "RELEASE: resolute"

# =============================================================================
# Summary
# =============================================================================
echo ""
echo "========================================"
if [[ ${ERRORS} -eq 0 && ${WARNINGS} -eq 0 ]]; then
  echo -e "${GREEN}Validation passed!${NC}"
  echo "Ready to build with: sudo ./build.sh"
elif [[ ${ERRORS} -eq 0 ]]; then
  echo -e "${YELLOW}Validation passed with ${WARNINGS} warning(s)${NC}"
  echo "Build may succeed but review warnings above."
else
  echo -e "${RED}Validation failed: ${ERRORS} error(s), ${WARNINGS} warning(s)${NC}"
  echo "Fix errors before running build."
  exit 1
fi
echo "========================================"
