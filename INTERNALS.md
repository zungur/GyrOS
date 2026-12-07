# GyrOS internals

## Image composition

```mermaid
flowchart LR
    U["Ubuntu host or GitHub Actions"] --> Q["Disposable Fedora 45 VM"]
    Q --> K["KIWI compose"]
    F["Native Fedora 45 builder"] --> K
    K --> I["GyrOS live ISO"]
```

- [`build-in-vm.sh`](scripts/build-in-vm.sh) checks the cached Fedora Cloud Base image against a pinned SHA-256. Each VM gets a fresh QCOW2 overlay, a cloud-init seed ISO, and a temporary SSH key. The wrapper verifies the GyrOS checksums before moving the export into place. It saves the serial log under `build/qemu-logs/builder/` and removes the VM files.
- [`upstream.commit`](fedora/upstream.commit) pins the Fedora recipe. [`prepare.py`](fedora/prepare.py) applies the GyrOS profile and [`fedora/root`](fedora/root) overlay. `--stock` uses `Xfce-Live` with LZMA compression and disables EROFS fragment packing.
- KIWI labels the image on a permissive SELinux builder. The live system enforces SELinux.
- DNF uses the LibreWolf repository only for `librewolf`. It checks the metadata and RPM signature against [`librewolf-signing.asc`](fedora/librewolf-signing.asc), fingerprint `662E3CDD6FE329002D0CA5BB40339DD82B12EF16`. Update the key after a signing subkey rotation. [LibreWolf signing key](https://librewolf.net/installation/rhel/)
- The standard ISO uses Fedora’s signed kernel. The [optional kernel rebuild](README.md#build-with-the-hardened-kernel) adds [compile-time hardening](fedora/hardened-kernel.config) and uses a caller-supplied Secure Boot key.

## Boot and shutdown

```mermaid
flowchart TB
    subgraph Boot["Firmware and bootloader"]
        direction LR
        U["UEFI<br/>Secure Boot"] --> S["shim"] --> G["Fedora GRUB"]
        B["Legacy BIOS"] --> G
    end
    subgraph Live["Live system"]
        direction LR
        K["Fedora kernel<br/>and Dracut"] --> R["EROFS copied<br/>to tmpfs"] --> X["RAM overlay<br/>and Xfce"]
    end
    Boot --> Live
```

- `rd.live.ram=1` enables the RAM copy. Fedora's livesys creates the live user and configures LightDM autologin.
- GyrOS disables persistence, GPT auto-mounts, swap, zram, sleep, and resume. UDisks hides internal disks and handles external USB storage.
- The [kernel flags](fedora/kernel-args.txt) enable lockdown, memory zeroing, stack-offset randomization, page-table isolation, and early EFI DMA protection. They disable the 32-bit x86 ABI. Fedora enables `CONFIG_INIT_STACK_ALL_ZERO` at build time.
- Both UEFI memory-overwrite entries request [IOMMU translation](fedora/iommu-args.txt). The default invalidates DMA mappings synchronously. The second uses lazy invalidation. Vanilla skips memory overwrite and uses Fedora’s IOMMU defaults. Legacy BIOS defaults to vanilla.
- Firewalld drops unsolicited inbound traffic and allows DHCPv6 client traffic. GyrOS masks Avahi, ModemManager, and `debug-shell`. Chrony and log rotation stay on.
- NetworkManager uses `RestrictNamespaces` and `MemoryDenyWriteExecute`. `NoNewPrivileges=yes` broke startup because SELinux denied the domain transition. [systemd sandbox settings](https://www.freedesktop.org/software/systemd/man/latest/systemd.exec.html)
- `gyros.mor=1` starts `gyros-mor.service` before LightDM. It sets `ClearMemory` and `DisableAutoDetect` through efivarfs, locks the request until reset, and checks the request and lock. Boot proceeds if the service fails. [TCG specification, sections 4.1–4.2](https://trustedcomputinggroup.org/wp-content/uploads/TCG_PlatformResetAttackMitigationSpecification_1.10_published.pdf)

## Testing

- [`qemu-smoke.py`](tests/qemu-smoke.py) checks Secure Boot, wired networking, and the live verifier. It opens Mousepad and LibreWolf after USB removal, checks the internal disk hash, and checks that a home-directory marker disappears on reboot. `--firmware bios` uses SeaBIOS. Logs go to `build/qemu-logs`.
- CI adds a serial console through the GRUB editor for UEFI smoke tests. The runner waits for the graphical target before launching its desktop checks. The ISO retains its normal boot arguments.
- The default test checks strict DMA invalidation with a virtual Intel IOMMU. `--mor` checks lazy invalidation. Both use a software TPM and a shared 4 MiB OVMF variable store. They check that the locked request rejects a clear and that firmware clears the request bit and lock on reboot into vanilla.
- Repeat Secure Boot and USB-removal tests on a physical PC before a public release.

### Validate MOR on physical hardware

1. Record the PC model, firmware version, and TPM state. Boot either entry with UEFI memory overwrite and save the output of `sudo verify-gyros-mor before` outside the session. Expect request `0x11` and lock `0x01`.
2. Reboot into **Start GyrOS (vanilla)**. Run `sudo verify-gyros-mor after`. Expect request bit 0 clear and lock `0x00`. Repeat after a shutdown and power-on. [TianoCore MOR tests](https://uefi-sct-testcasespec.readthedocs.io/en/latest/32_TCG_Platform_Reset_Attack_Mitigation.html)
3. Check the overwrite with vendor tools or a synthetic RAM pattern read at early boot. Use a MOR-off control where the pattern survives the same reset. Record each firmware version and reset type. Firmware can clear the flag while RAM survives. [TianoCore firmware advisory](https://github.com/tianocore-docs/SecurityAdvisory/blob/main/honoring_memory_only_reset_control_and_correct_mor.md)

## Releases and updates

- GitHub Actions uses hosted `ubuntu-26.04`. Builds run on pushes and pull requests to `main`, `v*` tags, the weekly schedule, and manual runs. The builder uses KVM when available. The boot tests run in parallel on the same emulated CPU model.
- The build hands the ISO to the boot jobs as `gyros-boot-candidate`. CI uploads `gyros-fedora45` after all three UEFI entries pass with Secure Boot and vanilla passes on BIOS. It uploads `builder-logs` and one `qemu-logs-*` artifact per profile when logs exist.
- Scheduled runs, pushes of `v*` tags, and default-branch manual runs with `publish` enabled can publish. CI checks and signs `SHA256SUMS` for the ISO, `rpm-manifest.txt`, and `build-info.txt`. The live system records the image name and build date in `/etc/gyros-build`.
- Set the `RELEASE_SIGNING_KEY` secret to the armored OpenPGP private key. Set the `RELEASE_SIGNING_FINGERPRINT` variable to its fingerprint. Share the public key and fingerprint through a trusted channel.
- Rebase before Fedora reaches end of life. Update the recipe pin and builder image, build a stock ISO, and repeat the boot and policy tests.
