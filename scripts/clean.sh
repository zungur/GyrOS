#!/usr/bin/env bash
# Clean generated ISO artifacts and the Fedora VM cache.
set -euo pipefail

repo=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)
build_dir="$repo/build"
force=false
case "${1:-}" in
    -f|--force) force=true ;;
    -h|--help)
        printf 'Usage: %s [--force]\n\nRemove generated files under the build directory.\n' "$0"
        exit 0 ;;
    '') ;;
    *) printf 'Unknown option: %s\n' "$1" >&2; exit 2 ;;
esac
if (( $# > 1 )); then
    printf 'Expected at most one option.\n' >&2
    exit 2
fi

if [[ ! -d $build_dir ]]; then
    printf 'No build directory at %s\n' "$build_dir"
    exit 0
fi
build_dir=$(realpath -- "$build_dir")
if [[ $build_dir != "$repo/build" ]]; then
    printf 'Refusing to remove %s\n' "$build_dir" >&2
    exit 1
fi

if [[ $force == false ]]; then
    printf 'Remove the build directory %s (including the VM cache and logs)? [y/N] ' "$build_dir"
    read -r answer || exit 0
    [[ $answer == [yY] ]] || exit 0
fi
rm -rf -- "$build_dir"
