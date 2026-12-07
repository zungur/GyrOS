#!/usr/bin/env bash
set -euo pipefail
umask 077

if (( $# != 4 )); then
    echo "Usage: $0 FEDORA_KERNEL_SRPM SIGNING_KEY_PEM SIGNING_CERT_PEM OUTPUT_DIR" >&2
    exit 2
fi

repo=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)
srpm=$(realpath -e -- "$1")
export GYROS_KERNEL_SIGNING_KEY GYROS_KERNEL_SIGNING_CERT
GYROS_KERNEL_SIGNING_KEY=$(realpath -e -- "$2")
GYROS_KERNEL_SIGNING_CERT=$(realpath -e -- "$3")
parent=$(realpath -e -- "$(dirname -- "$4")")
output="$parent/$(basename -- "$4")"
if [[ -e $output || -L $output ]]; then
    echo "Choose a new output directory: $output" >&2
    exit 1
fi

# shellcheck source=/dev/null
source /etc/os-release
if [[ $ID != fedora || $VERSION_ID != 45 || $(uname -m) != x86_64 ]]; then
    echo 'Use a Fedora 45 x86_64 kernel builder.' >&2
    exit 1
fi

work=$(mktemp -d "$parent/.hardened-kernel.XXXXXXXX")
trap 'rm -rf -- "$work"' EXIT
mkdir "$work/keyring" "$work/repository"
key=/usr/share/distribution-gpg-keys/fedora/RPM-GPG-KEY-fedora-45-primary
rpmkeys --dbpath "$work/keyring" --import "$key"
if ! signature=$(LC_ALL=C rpmkeys --dbpath "$work/keyring" --checksig --verbose "$srpm") ||
    ! grep -Eiq 'signature.*: OK$' <<< "$signature"; then
    printf 'Expected a signed Fedora 45 kernel SRPM.\n%s\n' "$signature" >&2
    exit 1
fi
[[ $(rpm -qp --qf '%{NAME}' "$srpm") == kernel && $(rpm -qp --qf '%{RELEASE}' "$srpm") == *.fc45 ]]

# Check that the signer and certificate match before starting the compile.
openssl pkey -in "$GYROS_KERNEL_SIGNING_KEY" -pubout > "$work/key.pub"
openssl x509 -in "$GYROS_KERNEL_SIGNING_CERT" -pubkey -noout > "$work/cert.pub"
cmp "$work/key.pub" "$work/cert.pub"
openssl x509 -in "$GYROS_KERNEL_SIGNING_CERT" -outform DER -out "$work/repository/secure-boot.der"

rpm -i --define "_topdir $work" "$srpm"
cp "$repo/fedora/hardened-kernel.config" "$work/SOURCES/kernel-local"

# Use Clang when Fedora normalizes the config, then sign the bzImage locally.
python3 - "$work/SPECS/kernel.spec" <<'PY'
import sys
from pathlib import Path

spec = Path(sys.argv[1])
text = spec.read_text()
replacements = {
    "%if %{with clang_lto}\nfor opt in %{clang_make_opts}; do":
        "%if %{with toolchain_clang}\nfor opt in %{clang_make_opts}; do",
    "%pesign -s -i $SignImage -o vmlinuz.signed -a %{secureboot_ca_0} -c %{secureboot_key_0} -n $pesign_name_0":
        'sbsign --key "$GYROS_KERNEL_SIGNING_KEY" --cert "$GYROS_KERNEL_SIGNING_CERT" '
        '--output vmlinuz.signed "$SignImage"',
}
for before, after in replacements.items():
    if text.count(before) != 1:
        raise SystemExit(f"Review Fedora's kernel spec before rebuilding: {before}")
    text = text.replace(before, after)
spec.write_text(text)
PY

rpmbuild -bb "$work/SPECS/kernel.spec" --define "_topdir $work" --define 'buildid .gyros' \
    --with toolchain_clang --with baseonly --without debuginfo --without efiuki \
    --without kmap --without configchecks

shopt -s nullglob
for name in kernel kernel-core kernel-modules-core kernel-modules kernel-modules-extra; do
    packages=("$work"/RPMS/x86_64/"$name"-[0-9]*.rpm)
    if (( ${#packages[@]} != 1 )); then
        echo "Expected one $name RPM." >&2
        exit 1
    fi
    cp "${packages[0]}" "$work/repository/"
done

core=("$work"/repository/kernel-core-*.rpm)
rpm2cpio "${core[0]}" | cpio -i --quiet --to-stdout \
    './lib/modules/*/config' './usr/lib/modules/*/config' > "$work/config"
while IFS= read -r setting; do
    grep -Fxq "$setting" "$work/config" || { echo "Kernel build omitted $setting." >&2; exit 1; }
done < "$repo/fedora/hardened-kernel.config"
createrepo_c "$work/repository"
mv -T -- "$work/repository" "$output"
printf 'Hardened kernel repository saved in %s\n' "$output"
