# GyrOS

GyrOS is a Fedora 45 Xfce live system for x86-64 PCs. It copies its live filesystem into RAM so you can unplug the boot USB after reaching the desktop. Changes made to the live system disappear when you shut down. GyrOS disables swap and sleep and leaves internal disks unmounted by default.

![GyrOS on Fedora 45 in QEMU showing the Xfce desktop and Gyrfalcon wallpaper](gyros-fedora-xfce.png)

The kernel runs with `init_on_free=1`, which zeros freed pages and heap objects. Data that is still allocated at power-off is outside that guarantee.

## Build the ISO

The ISO is composed on Fedora 45 x86-64. You can build it on an Ubuntu host using the included QEMU wrapper, which sets up and runs the Fedora builder for you.

### Build on Ubuntu using QEMU

From the repository root on an x86-64 Ubuntu host, install the host tools and run the wrapper as your regular user.

```bash
sudo apt update
sudo apt install qemu-system-x86 qemu-utils openssh-client curl xorriso
./scripts/build-in-vm.sh
```

The wrapper downloads and verifies a Fedora 45 cloud image and caches it in `build/vm-cache/`. Each build boots a fresh VM with a temporary writable disk. The wrapper checks the ISO and publishes the completed build under `build/fedora/build.*`. It saves the builder serial log under `build/qemu-logs/builder/` and deletes the writable disk when it exits.

The VM defaults to 8 GiB of RAM. QEMU uses KVM when your account can access `/dev/kvm` and falls back to software emulation otherwise. The same wrapper works on other x86-64 Linux hosts with these tools installed.

### Build directly on Fedora 45

On a disposable Fedora 45 x86-64 builder, install the build tools and run the build from the repository root.

```bash
sudo dnf upgrade --refresh selinux-policy selinux-policy-targeted
sudo dnf install kiwi kiwi-systemdeps distribution-gpg-keys git curl gnupg2
sudo setenforce 0
sudo ./build.sh
```

Each build resolves RPMs from Fedora 45 and its stable updates and installs LibreWolf from the project’s signed RPM repository. LibreWolf defaults include disabled telemetry, HTTPS-Only Mode, and fingerprinting resistance. Its policy installs uBlock Origin when the live session can reach Mozilla Add-ons. Open `about:policies` in LibreWolf to see the active policy.

GyrOS masks Avahi discovery, WWAN through ModemManager, and the systemd debug shell. It keeps time synchronization and desktop access to external USB drives. [Boot and shutdown details](INTERNALS.md#boot-and-shutdown)

The build places the ISO, package manifest, build metadata, and checksums in `build/fedora/build.*`. Use `--stock` with either build command to compose the original Fedora Xfce profile for comparison.

GitHub Actions runs the same builder VM on hosted Ubuntu 26.04 and uploads the checksummed ISO as the `gyros-fedora45` artifact. Run the boot tests locally. See [Releases and updates](INTERNALS.md#releases-and-updates).

### Build with the hardened kernel

This optional build is for systems where you can enroll a key. It enables CFI, kernel stack erasure, and page-table checks and uses the same boot menu as the standard ISO. For a USB drive you can use on other PCs, use the standard ISO.

On a Fedora 45 x86-64 builder, download a signed Fedora kernel source RPM. Install its build dependencies and the extra tools for Clang, package metadata, and PE signing.

```bash
sudo dnf install rpm-build dnf5-plugins distribution-gpg-keys clang lld llvm sbsigntools createrepo_c
mkdir -p build
dnf download --source --destdir build kernel
sudo dnf builddep build/kernel-*.src.rpm
./scripts/build-hardened-kernel.sh build/kernel-*.src.rpm /path/to/key.pem /path/to/cert.pem build/kernel-repo
sudo ./build.sh --hardened build/kernel-repo
```

To compose on Ubuntu, transfer the generated `build/kernel-repo` directory and run `./scripts/build-in-vm.sh --hardened build/kernel-repo`. The ISO and companion certificate go to `build/hardened/build.*`.

For Secure Boot, enroll the output `secure-boot.der` certificate through Fedora shim on each target PC. Use `sudo mokutil --import secure-boot.der` from a trusted system and confirm the enrollment in MokManager after reboot. Use the same signing key for subsequent builds. The builder includes the public certificate in the build output. [Fedora custom kernel signing](https://docs.fedoraproject.org/en-US/quick-docs/kernel-build-custom/#_secure_boot)

For QEMU, pass a matching TPM-capable OVMF variable store with the certificate enrolled to `tests/qemu-smoke.py --ovmf-vars`. The default UEFI test supplies a virtual TPM and Intel IOMMU.

## Boot and verify

Use the Fedora Media Writer custom image option to write the ISO to a dedicated USB drive. Boot it through the firmware’s USB menu. When the Xfce desktop is ready, you can remove the boot USB. Give the live session at least 4 GiB of RAM.

The standard ISO uses the Fedora Secure Boot chain. It needs no GyrOS certificate on x86-64 PCs that allow USB boot and trust Fedora’s shim. The kernel zero-initializes stack variables, randomizes the stack offset, enables page-table isolation, and blocks 32-bit x86 programs. On UEFI it also requests early PCI DMA protection. [Fedora Secure Boot](https://fedoraproject.org/wiki/Secureboot)

| GRUB entry | Settings |
| --- | --- |
| **Start GyrOS with UEFI memory overwrite and strict IOMMU** | UEFI default. Requests a RAM wipe on the next boot and forces strict DMA isolation on supported hardware. |
| **Start GyrOS with UEFI memory overwrite and lazy IOMMU** | Requests the RAM wipe and enables IOMMU translation with deferred invalidation. Try this if a device fails with strict IOMMU. |
| **Start GyrOS (vanilla)** | Uses Fedora’s IOMMU defaults and skips the RAM-wipe request. Legacy BIOS starts here. All GyrOS base protections apply. |

Open Xfce Terminal and run the runtime checks.

```bash
sudo verify-gyros
```

### Verify UEFI memory overwrite

Both UEFI memory-overwrite entries write a request to firmware storage. Compatible firmware clears RAM early on the next boot, including after a normal shutdown. This can make the next boot slower. The desktop still starts if firmware support is missing. Run this read-only check before rebooting.

```bash
sudo verify-gyros-mor before
```

Save the result outside the live session. Reboot the same PC, select **Start GyrOS (vanilla)**, and check that the request bit and lock have cleared.

```bash
sudo verify-gyros-mor after
```

Both checks read the standard UEFI variables from the current PC. The [hardware test procedure](INTERNALS.md#validate-mor-on-physical-hardware) also covers verifying the overwrite itself.

### Test in QEMU

On a Linux QEMU host with Python 3.11+, e2fsprogs, and fdisk, exercise the boot menu and test USB removal with the finished ISO. For the UEFI memory-overwrite tests, install `swtpm` and TPM-capable 4 MiB OVMF. Use Ubuntu 26.04’s `ovmf` and `swtpm` packages to match CI.

```bash
python3 tests/qemu-smoke.py path/to/gyros-fedora45-x86_64-BUILDTIME.iso
python3 tests/qemu-smoke.py --mor path/to/gyros-fedora45-x86_64-BUILDTIME.iso
python3 tests/qemu-smoke.py --vanilla --iommu path/to/gyros-fedora45-x86_64-BUILDTIME.iso
python3 tests/qemu-smoke.py --firmware bios path/to/gyros-fedora45-x86_64-BUILDTIME.iso
```

## Refresh a boot USB

The kernel and browser on the USB come from the ISO you wrote. Run `cat /etc/gyros-build` in the live session and compare the image name and build date with the latest release’s `build-info.txt`. Back up any work you want to retain to separate storage, then write the newer verified ISO to the boot USB.

Download the GyrOS public release key and compare its fingerprint with the one supplied by the maintainer. Use Sequoia `sq` with RFC 9980 support to verify the ML-DSA-87 + Ed448 signature. Run these commands in the directory with the ISO, manifest, and build metadata.

```bash
sq inspect gyros-release-signing-pqc.asc
sq verify --signer-file gyros-release-signing-pqc.asc \
  --signature-file SHA256SUMS.pqc.asc SHA256SUMS &&
  sha256sum --check --strict SHA256SUMS
```

For v2.0.0, verify `SHA256SUMS.asc` with GnuPG and the original public key from that release.

See [INTERNALS.md](INTERNALS.md) for the live boot and release process.
