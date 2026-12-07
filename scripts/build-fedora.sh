#!/usr/bin/env bash
set -euo pipefail

repo=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)
upstream=https://forge.fedoraproject.org/releng/kiwi-descriptions.git
commit=$(<"$repo/fedora/upstream.commit")
mode=${1:---gyros}
case "$mode" in
    --stock) profile=Xfce-Live; output=stock ;;
    --gyros) profile=GyrOS-Live; output=fedora ;;
    --hardened) profile=GyrOS-Live; output=hardened ;;
    *) echo "Usage: $0 [--stock|--gyros|--hardened KERNEL_REPO]" >&2; exit 2 ;;
esac
kernel_repo=()
if [[ $mode == --hardened ]]; then
    if (( $# != 2 )); then
        echo "Usage: $0 --hardened KERNEL_REPO" >&2
        exit 2
    fi
    kernel_repo=("$(realpath -e -- "$2")")
    if [[ ! -f ${kernel_repo[0]}/repodata/repomd.xml || ! -f ${kernel_repo[0]}/secure-boot.der ]]; then
        echo 'Expected a kernel repository built by scripts/build-hardened-kernel.sh.' >&2
        exit 2
    fi
    shopt -s nullglob
    kernel_rpms=("${kernel_repo[0]}"/kernel-core-*.rpm)
    test "${#kernel_rpms[@]}" -eq 1
fi

# shellcheck source=/dev/null
source /etc/os-release
if [[ $ID != fedora || $VERSION_ID != 45 || $(uname -m) != x86_64 || $EUID != 0 ]]; then
    echo 'Run this build as root on Fedora 45 x86_64.' >&2
    exit 1
fi
for command in git kiwi-ng rpm python3; do
    command -v "$command" >/dev/null || { echo "Missing $command; see README.md." >&2; exit 1; }
done

build_dir=${BUILD_DIR:-"$repo/build"}
mkdir -p "$build_dir"
build_dir=$(realpath "$build_dir")
work=$(mktemp -d "$build_dir/.compose.XXXXXXXX")
trap 'rm -rf -- "$work"' EXIT

git init -q "$work/description"
git -C "$work/description" fetch --depth 1 "$upstream" "$commit"
git -C "$work/description" checkout -q --detach FETCH_HEAD
if [[ $mode != --stock ]]; then
    build_date=$(date -u +%FT%TZ)
    timestamp=$(date -u -d "$build_date" +%Y%m%dT%H%M%SZ)
    variant=
    if [[ $mode == --hardened ]]; then
        variant=-hardened
    fi
    iso="gyros-fedora45-x86_64$variant-$timestamp.iso"
    printf 'image=%s\nbuild_date=%s\nfedora_release=45\nkiwi_recipe=%s\n' \
        "$iso" "$build_date" "$commit" > "$work/build-info.txt"
    if [[ $mode == --hardened ]]; then
        printf 'kernel_profile=hardened\n' >> "$work/build-info.txt"
    fi
    python3 "$repo/fedora/prepare.py" "$work/description" "$work/build-info.txt" "${kernel_repo[@]}"
else
    python3 "$repo/fedora/prepare.py" --stock "$work/description"
fi

(
    cd "$work/description"
    ./kiwi-build --kiwi-file=Fedora.kiwi --image-type=iso \
        --image-profile="$profile" --output-dir="$work/iso"
)
shopt -s nullglob
isos=("$work"/iso-build/*.iso)
if [[ ${#isos[@]} -ne 1 ]]; then
    echo 'Expected one KIWI live ISO.' >&2
    exit 1
fi
artifacts="$work/artifacts"
mkdir "$artifacts"
if [[ $mode == --stock ]]; then
    mv "${isos[0]}" "$artifacts/"
else
    mv "${isos[0]}" "$artifacts/$iso"
    root="$work/iso-build/build/image-root"
    query=(rpm --root "$root" -q --qf '%{NAME}-%{VERSION}-%{RELEASE}.%{ARCH}\n')
    "${query[@]}" -a | LC_ALL=C sort > "$artifacts/rpm-manifest.txt"
    kernel=$("${query[@]}" kernel-core)
    browser=$("${query[@]}" librewolf)
    cp "$work/build-info.txt" "$artifacts/build-info.txt"
    printf 'kernel=%s\nlibrewolf=%s\n' "$kernel" "$browser" >> "$artifacts/build-info.txt"
    release_files=("$iso" rpm-manifest.txt build-info.txt)
    if [[ $mode == --hardened ]]; then
        expected=$(rpm -qp --qf '%{NAME}-%{VERSION}-%{RELEASE}.%{ARCH}\n' "${kernel_rpms[0]}")
        if [[ $kernel != "$expected" ]]; then
            echo "Expected the custom kernel $expected, found $kernel." >&2
            exit 1
        fi
        cp "${kernel_repo[0]}/secure-boot.der" "$artifacts/"
        release_files+=(secure-boot.der)
    fi
    (
        cd "$artifacts"
        sha256sum "${release_files[@]}" > SHA256SUMS
    )
fi

target="$build_dir/$output"
mkdir -p "$target"
destination=$(mktemp -d "$target/build.XXXXXXXX")
mv "$artifacts"/* "$destination/"
chmod 755 "$destination"
printf 'Build saved in %s\n' "$destination"
