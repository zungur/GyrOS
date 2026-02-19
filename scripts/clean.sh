#!/usr/bin/env bash
# Clean build artifacts and caches
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT_DIR="$(cd "${SCRIPT_DIR}/.." && pwd)"

# Match build.sh directory structure
BUILD_DIR="${ROOT_DIR}/build"
CACHE_DIR="${ROOT_DIR}/.cache"
CHROOT_DIR="${BUILD_DIR}/chroot"

show_help() {
  cat <<EOF
Usage: $0 [OPTIONS]

Clean build artifacts and caches for GyrOS.

By default, interactively prompts for each category (workdir, cache, ISOs, build artifacts).
Use --force to skip prompts and clean everything.

Options:
  -f, --force        Skip prompts and clean everything
  -h, --help         Show this help message

What gets cleaned:
  - Build directory (build/chroot, build/image)
  - Package cache (.cache/)
  - ISO/image files (*.iso, *.img)
  - Build artifacts (config/includes.binary/)

Examples:
  $0              # Interactive prompts for each category
  $0 --force      # Clean everything without prompts

EOF
}

FORCE=false

while [[ $# -gt 0 ]]; do
  case "$1" in
    -f|--force)
      FORCE=true
      shift
      ;;
    -h|--help)
      show_help
      exit 0
      ;;
    *)
      echo "Unknown option: $1" >&2
      show_help
      exit 1
      ;;
  esac
done

confirm() {
  if [[ "$FORCE" == true ]]; then
    return 0
  fi
  read -p "$1 (y/N): " -n 1 -r
  echo
  [[ $REPLY =~ ^[Yy]$ ]]
}

cd "${ROOT_DIR}"

echo "=== GyrOS Cleanup ==="
echo ""

# Clean build directory (chroot and image directories)
if [[ -d "${BUILD_DIR}" ]]; then
  build_size=$(du -sh "${BUILD_DIR}" 2>/dev/null | cut -f1 || echo "unknown")
  if confirm "Remove build directory (${BUILD_DIR}, ${build_size})?"; then
    # First unmount any leftover mounts from failed builds
    for mp in "${CHROOT_DIR}/var/lib/apt/lists" "${CHROOT_DIR}/var/cache/apt/archives" "${CHROOT_DIR}/dev/pts" "${CHROOT_DIR}/dev" "${CHROOT_DIR}/proc" "${CHROOT_DIR}/sys" "${CHROOT_DIR}/run"; do
      if mountpoint -q "${mp}" 2>/dev/null; then
        echo "[+] Unmounting ${mp}"
        umount -lf "${mp}" 2>/dev/null || true
      fi
    done
    echo "[+] Removing ${BUILD_DIR}"
    rm -rf "${BUILD_DIR}"
  fi
else
  echo "[+] Build directory does not exist"
fi

echo ""

# Clean cache
if [[ -d "${CACHE_DIR}" ]]; then
  cache_size=$(du -sh "${CACHE_DIR}" 2>/dev/null | cut -f1 || echo "unknown")
  if confirm "Remove package cache (${CACHE_DIR}, ${cache_size})?"; then
    echo "[+] Removing ${CACHE_DIR}"
    rm -rf "${CACHE_DIR}"
  fi
else
  echo "[+] Cache does not exist"
fi

echo ""

# Clean ISO files
iso_files=$(find . -maxdepth 2 -type f \( -name "*.iso" -o -name "*.img" \) 2>/dev/null | grep -v "^\./\.git" || true)
if [[ -n "$iso_files" ]]; then
  iso_count=$(echo "$iso_files" | wc -l)
  if confirm "Remove ${iso_count} ISO/image file(s)?"; then
    echo "[+] Removing ISO/image files"
    echo "$iso_files" | while read -r file; do
      if [[ -f "$file" ]]; then
        echo "  Removing: $file"
        rm -f "$file"
      fi
    done
  fi
else
  echo "[+] No ISO/image files found"
fi

echo ""

# Clean build artifacts
INCLUDES_BINARY_DIR="${ROOT_DIR}/config/includes.binary"
if [[ -d "${INCLUDES_BINARY_DIR}" ]]; then
  binary_size=$(du -sh "${INCLUDES_BINARY_DIR}" 2>/dev/null | cut -f1 || echo "unknown")
  if confirm "Remove build artifacts (${INCLUDES_BINARY_DIR}, ${binary_size})?"; then
    echo "[+] Removing ${INCLUDES_BINARY_DIR}"
    rm -rf "${INCLUDES_BINARY_DIR}"
  fi
else
  echo "[+] No build artifacts found"
fi

echo ""
echo "[+] Cleanup complete"
