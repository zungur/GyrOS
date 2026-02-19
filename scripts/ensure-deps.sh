#!/usr/bin/env bash
# Ensure all build prerequisites are present. Defaults to Ubuntu mirrors.
set -euo pipefail

if [[ $EUID -ne 0 ]]; then
  echo "Please run as root so dependencies can be installed." >&2
  exit 1
fi

if ! command -v apt-get >/dev/null 2>&1; then
  echo "apt-get not found. Use an Ubuntu host or install apt first." >&2
  exit 1
fi

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

detect_host_release() {
  local host_release=""
  if [[ -f /etc/os-release ]]; then
    host_release=$(. /etc/os-release 2>/dev/null && echo "${VERSION_CODENAME:-}")
  fi
  if [[ -z "${host_release}" && -x /usr/bin/lsb_release ]]; then
    host_release=$(lsb_release -cs 2>/dev/null || true)
  fi
  echo "${host_release}"
}

if [[ -z "$(detect_host_release)" ]]; then
  echo "Unable to determine host Ubuntu release (missing /etc/os-release and lsb_release)." >&2
  exit 1
fi
ARCH=${ARCH:-$(dpkg --print-architecture 2>/dev/null || echo amd64)}

REQUIRED_PACKAGES=(
  debootstrap
  squashfs-tools
  xorriso
  grub-efi-${ARCH}-bin
  grub-common
  dosfstools
  mtools
  cpio
  busybox-static
  openssl
  rsync
)

# grub-pc-bin only makes sense on x86
if [[ "${ARCH}" == "amd64" || "${ARCH}" == "i386" ]]; then
  REQUIRED_PACKAGES+=(grub-pc-bin)
fi

# Secure Boot: signed shim and GRUB for UEFI Secure Boot compatibility
# These provide Microsoft-signed shim and Canonical-signed GRUB binaries
if [[ "${ARCH}" == "amd64" ]]; then
  REQUIRED_PACKAGES+=(shim-signed grub-efi-amd64-signed)
elif [[ "${ARCH}" == "arm64" ]]; then
  REQUIRED_PACKAGES+=(shim-signed grub-efi-arm64-signed)
fi

export DEBIAN_FRONTEND=noninteractive

missing=()
for pkg in "${REQUIRED_PACKAGES[@]}"; do
  if ! dpkg -s "${pkg}" >/dev/null 2>&1; then
    missing+=("${pkg}")
  fi
done

if [[ ${#missing[@]} -eq 0 ]]; then
  echo "[+] Dependencies already present."
  exit 0
fi

echo "[+] Installing missing packages: ${missing[*]}"
# Use system repositories for simple, reliable dependency resolution
apt-get update
apt-get install -y --fix-broken "${missing[@]}"

echo "[+] Dependency installation complete."
