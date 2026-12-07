#!/usr/bin/env bash
# Compose in a Fedora guest on an x86_64 Linux host.
set -euo pipefail

repo=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)
mode=${1:---gyros}
case "$mode" in
    --stock) result=stock ;;
    --gyros) result=fedora ;;
    --hardened) result=hardened ;;
    *) echo "Usage: $0 [--stock|--gyros|--hardened KERNEL_REPO]" >&2; exit 2 ;;
esac
if [[ $mode == --hardened ]]; then
    if (( $# != 2 )); then
        echo "Usage: $0 --hardened KERNEL_REPO" >&2
        exit 2
    fi
    kernel_repo=$(realpath -e -- "$2")
    if [[ ! -f $kernel_repo/repodata/repomd.xml || ! -f $kernel_repo/secure-boot.der ]]; then
        echo 'Expected a kernel repository built by scripts/build-hardened-kernel.sh.' >&2
        exit 2
    fi
fi

build_dir=${BUILD_DIR:-"$repo/build"}
mkdir -p "$build_dir/vm-cache" "$build_dir/qemu-logs/builder"
build_dir=$(realpath "$build_dir")
work=$(mktemp -d "$build_dir/.builder.XXXXXXXX")
serial_log="$build_dir/qemu-logs/builder/${work##*.}.log"
export_dir=
cleanup() {
    if [[ -s $work/qemu.pid ]]; then
        kill "$(cat "$work/qemu.pid")" 2>/dev/null || true
    fi
    if [[ -n $export_dir ]]; then
        rm -rf -- "$export_dir"
    fi
    if [[ -f $serial_log ]]; then
        printf 'Builder serial log: %s\n' "$serial_log" >&2
    fi
    rm -rf -- "$work"
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

cloud_image=Fedora-Cloud-Base-Generic-45-1.4.x86_64.qcow2
# Fedora 45 signed Cloud CHECKSUM, Fedora key 4F50A6114CD5C6976A7F1179655A4B02F577861E.
cloud_sha256=50bdc5e70f6a24f540932d15411c1c6ae9fcfa40fb990d876d83c5cc823b2ad0
base="$build_dir/vm-cache/$cloud_image"
verify_cloud() {
    printf '%s  %s\n' "$cloud_sha256" "$1" | sha256sum --status -c
}
if [[ ! -f $base ]] || ! verify_cloud "$base"; then
    curl -fL --retry 3 -o "$work/$cloud_image" \
        "https://dl.fedoraproject.org/pub/fedora/linux/releases/45/Cloud/x86_64/images/$cloud_image"
    verify_cloud "$work/$cloud_image"
    mv "$work/$cloud_image" "$base"
fi

ssh-keygen -q -t ed25519 -N '' -f "$work/key"
printf 'instance-id: gyros-builder\n' > "$work/meta-data"
{ printf '#cloud-config\npreserve_hostname: true\nssh_authorized_keys:\n  - '; cat "$work/key.pub"; } > "$work/user-data"
xorriso -as mkisofs -quiet -volid cidata -J -r -o "$work/seed.iso" "$work/user-data" "$work/meta-data"
qemu-img create -f qcow2 -F qcow2 -b "$base" "$work/disk.qcow2" 45G

accel=(-accel "tcg,thread=multi" -cpu max)
if [[ -r /dev/kvm && -w /dev/kvm ]]; then
    accel=(-accel kvm -cpu host)
fi
port=${BUILDER_SSH_PORT:-22245}
qemu-system-x86_64 "${accel[@]}" -smp "${BUILDER_CPUS:-4}" -m "${BUILDER_RAM_MB:-8192}" \
    -display none -daemonize -pidfile "$work/qemu.pid" -serial "file:$serial_log" \
    -drive "file=$work/disk.qcow2,if=virtio" -drive "file=$work/seed.iso,media=cdrom" \
    -nic "user,model=virtio-net-pci,hostfwd=tcp:127.0.0.1:$port-:22"

ssh_args=(-o StrictHostKeyChecking=accept-new -o "UserKnownHostsFile=$work/known_hosts"
    -o ConnectTimeout=3 -o BatchMode=yes -i "$work/key" -p "$port")
guest=fedora@127.0.0.1
for ((attempt = 0; attempt < 90; attempt++)); do
    if ssh "${ssh_args[@]}" "$guest" true 2>/dev/null; then
        break
    fi
    if ! kill -0 "$(cat "$work/qemu.pid")" 2>/dev/null || (( attempt == 89 )); then
        echo 'Fedora builder did not start.' >&2
        exit 1
    fi
    sleep 2
done
ssh "${ssh_args[@]}" "$guest" \
    'sudo cloud-init status --wait && sudo dnf -y upgrade --refresh selinux-policy selinux-policy-targeted && sudo dnf -y install kiwi kiwi-systemdeps distribution-gpg-keys git gnupg2 && sudo setenforce 0'

# Transfer only the files the Fedora build consumes.
tar -C "$repo" --exclude=__pycache__ -cf - build.sh scripts/build-fedora.sh fedora |
    ssh "${ssh_args[@]}" "$guest" 'mkdir gyros && tar -xf - -C gyros'
if [[ $mode == --hardened ]]; then
    (
        cd "$kernel_repo"
        tar -cf - -- repodata secure-boot.der kernel-*.rpm
    ) | ssh "${ssh_args[@]}" "$guest" 'mkdir gyros/kernel-repo && tar -xf - -C gyros/kernel-repo'
    ssh "${ssh_args[@]}" "$guest" 'cd gyros && sudo ./build.sh --hardened kernel-repo'
else
    # mode was selected from the fixed values above.
    # shellcheck disable=SC2029
    ssh "${ssh_args[@]}" "$guest" "cd gyros && sudo ./build.sh $mode"
fi

target="$build_dir/$result"
mkdir -p "$target"
# Extract on the destination filesystem so publishing the directory is a rename.
export_dir=$(mktemp -d "$target/.export.XXXXXXXX")
# shellcheck disable=SC2029
ssh "${ssh_args[@]}" "$guest" "tar -C gyros/build/$result -cf - ." |
    tar -xf - -C "$export_dir"

shopt -s nullglob
builds=("$export_dir"/build.*)
if (( ${#builds[@]} != 1 )) || [[ ! -d ${builds[0]} ]]; then
    echo 'Expected one exported build directory.' >&2
    exit 1
fi
artifacts=${builds[0]}
isos=("$artifacts"/*.iso)
if (( ${#isos[@]} != 1 )) || [[ ! -s ${isos[0]} ]]; then
    echo 'Expected one exported ISO.' >&2
    exit 1
fi
if [[ $mode != --stock ]]; then
    (cd "$artifacts" && sha256sum --check --strict SHA256SUMS)
fi

destination="$target/${artifacts##*/}"
mv -nT -- "$artifacts" "$destination"
if [[ -d $artifacts ]]; then
    printf 'Build destination already exists: %s\n' "$destination" >&2
    exit 1
fi
printf 'Build saved in %s\n' "$destination"
