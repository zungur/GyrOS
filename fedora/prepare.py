#!/usr/bin/env python3
"""Prepare a GyrOS build description from the pinned Fedora Xfce recipe."""

import shutil
import sys
import xml.etree.ElementTree as ET
from pathlib import Path


HERE = Path(__file__).resolve().parent


def write_xml(tree, path):
    ET.indent(tree)
    tree.write(path, encoding="utf-8", xml_declaration=True)


def include_gyros(description, kernel_repo):
    recipe = description / "Fedora.kiwi"
    tree = ET.parse(recipe)
    image = tree.getroot()
    image.set("name", "GyrOS")
    image.find("./description/specification").text = "GyrOS RAM-only live system"
    ET.SubElement(image, "include", {"from": "this://./components/gyros.xml"})
    write_xml(tree, recipe)
    component = description / "components/gyros.xml"
    shutil.copyfile(HERE / "gyros.xml", component)
    if kernel_repo is not None:
        gyros = ET.parse(component)
        repository = ET.SubElement(gyros.getroot(), "repository", {
            "type": "rpm-md", "alias": "gyros-kernel", "priority": "1", "profiles": "GyrOS-Live",
        })
        ET.SubElement(repository, "source", {"path": kernel_repo.as_uri()})
        write_xml(gyros, component)
    for name in ("librewolf-repo.sh", "librewolf-signing.asc"):
        shutil.copy(HERE / name, description)


def boot_entry(template, title, hotkey, *args):
    return template.replace(
        'menuentry "Start ${title}"', f'menuentry "{title}" --hotkey={hotkey}'
    ).replace("${boot_options}\n", " ".join(("${boot_options}", *args)) + "\n")


def tune_live_image(description):
    path = description / "components/liveinstall.xml"
    tree = ET.parse(path)
    live = tree.find('./preferences[@arch="x86_64"]/type')
    if live is None or live.get("flags") != "dmsquash" or live.get("filesystem") != "erofs":
        raise ValueError("Review the Fedora live boot configuration before rebasing.")
    args = (HERE / "kernel-args.txt").read_text().split()
    live.set("kernelcmdline", " ".join(args))
    live.set("publisher", "GyrOS")
    live.set("selinux_policy", "targeted")
    packages = tree.find('./packages[@profiles="LiveInstall"]')
    for package in list(packages):
        name = package.get("name", "")
        if name.startswith("anaconda") or name in {"glibc-all-langpacks", "aajohan-comfortaa-fonts"}:
            packages.remove(package)
    write_xml(tree, path)

    path = description / "components/desktops/xfce.xml"
    tree = ET.parse(path)
    packages = tree.find("./packages")
    for collection in packages.findall("namedCollection"):
        packages.remove(collection)
    ET.SubElement(packages, "namedCollection", name="xfce-desktop")
    packages.remove(packages.find('./package[@name="system-config-printer"]'))
    write_xml(tree, path)

    path = description / "components/desktops/common.xml"
    tree = ET.parse(path)
    packages = tree.find("./packages")
    packages.remove(packages.find('./namedCollection[@name="printing"]'))
    packages.remove(packages.find('./package[@name="mediawriter"]'))
    write_xml(tree, path)

    menu = description / "grub-x86.cfg.iso-template"
    template = menu.read_text()
    start = 'menuentry "Start ${title}"'
    end = 'menuentry "Test this media & start ${title}"'
    if any(template.count(marker) != 1 for marker in ('set default="1"', start, end)):
        raise ValueError("Review the Fedora GRUB menu before rebasing.")
    # GRUB rejects the upstream function declarations inside the platform conditional.
    video_function = "\tfunction load_video {\n"
    video_end = "\t}\n\tset basicgfx="
    header, separator, rest = template.partition("\nload_video\n")
    if not separator or header.count(video_function) != 2 or header.count(video_end) != 2:
        raise ValueError("Review the Fedora GRUB graphics setup before rebasing.")
    header = header.replace(video_function, "").replace(video_end, "\tset basicgfx=")
    template = header.replace("\t\tinsmod", "\tinsmod") + "\n" + rest
    normal_entry = template[template.index(start):template.index(end)]
    if normal_entry.count("${boot_options}\n") != 1:
        raise ValueError("Review the Fedora GRUB kernel arguments before rebasing.")
    iommu_args = (HERE / "iommu-args.txt").read_text().split()
    strict_entry = boot_entry(
        normal_entry, "Start ${title} with UEFI memory overwrite and strict IOMMU", "i",
        "gyros.mor=1", "iommu.strict=1", *iommu_args
    )
    lazy_entry = boot_entry(
        normal_entry, "Start ${title} with UEFI memory overwrite and lazy IOMMU", "m",
        "gyros.mor=1", "iommu.strict=0", *iommu_args
    )
    vanilla_entry = boot_entry(normal_entry, "Start ${title} (vanilla)", "b")
    boot_entries = 'if [ "$$grub_platform" == "efi" ]; then\n' + strict_entry + lazy_entry + "fi\n" + vanilla_entry
    template = template.replace(normal_entry, boot_entries)
    menu.write_text(template.replace('set default="1"', 'set default="0"'))


def configure_repositories(description):
    path = description / "repositories/core.xml"
    tree = ET.parse(path)
    for repository in tree.findall("./repository"):
        repository.set("package_gpgcheck", "true")
    write_xml(tree, path)


def install_overlay(description, build_info, hardened):
    root = description / "root"
    shutil.copytree(HERE / "root", root, dirs_exist_ok=True)
    shutil.copyfile(build_info, root / "etc/gyros-build")
    shutil.copyfile(HERE / "iommu-args.txt", root / "etc/gyros-iommu-args")
    if hardened:
        shutil.copyfile(HERE / "hardened-kernel.config", root / "etc/gyros-kernel.config")
    for name in ("gyros-xfce-backdrop.sh", "verify-gyros", "verify-gyros-mor"):
        (root / "usr/local/bin" / name).chmod(0o755)

    upstream_hook = description / "config.sh"
    config, exit_marker = upstream_hook.read_text().rsplit("\nexit 0", maxsplit=1)
    if exit_marker.strip():
        raise ValueError("Review the Fedora configuration hook before rebasing.")
    upstream_hook.write_text(config + "\n" + (HERE / "configure.sh").read_text() + "\nexit 0\n")


def prepare_stock(description):
    path = description / "components/liveinstall.xml"
    tree = ET.parse(path)
    live = tree.find('./preferences[@arch="x86_64"]/type')
    # Fedora 45's mkfs.erofs can fail when packing fragments in the full spin.
    options = live.get("fscreateoptions", "").split()
    live.set("fscreateoptions", " ".join(option for option in options if option != "-Efragments"))
    write_xml(tree, path)


def main():
    if len(sys.argv) == 3 and sys.argv[1] == "--stock":
        prepare_stock(Path(sys.argv[2]))
        return
    if len(sys.argv) not in (3, 4):
        raise SystemExit("Usage: prepare.py DESCRIPTION BUILD_INFO [KERNEL_REPO]")
    description, build_info = (Path(arg).resolve() for arg in sys.argv[1:3])
    kernel_repo = Path(sys.argv[3]).resolve(strict=True) if len(sys.argv) == 4 else None
    include_gyros(description, kernel_repo)
    tune_live_image(description)
    configure_repositories(description)
    install_overlay(description, build_info, hardened=kernel_repo is not None)


if __name__ == "__main__":
    main()
