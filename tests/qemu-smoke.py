#!/usr/bin/env python3
"""Exercise the release ISO's GRUB entries and live session in QEMU."""

import argparse
import hashlib
import http.server
import json
import os
from pathlib import Path
import shutil
import socket
import string
import subprocess
import tempfile
import threading
import time


HERE = Path(__file__).resolve().parent
OVMF_FIRMWARE = (
    (Path("/usr/share/edk2/ovmf"), "OVMF_CODE.secboot.fd", "OVMF_VARS.secboot.fd"),
    (Path("/usr/share/OVMF"), "OVMF_CODE_4M.secboot.fd", "OVMF_VARS_4M.ms.fd"),
)
# Fedora's 2 MiB OVMF build omits TPM 2 support.
MOR_OVMF_FIRMWARE = (
    (Path("/usr/share/edk2/ovmf"), "OVMF_CODE_4M.secboot.qcow2", "OVMF_VARS_4M.secboot.qcow2"),
    OVMF_FIRMWARE[1],
)
SHIFTED_KEYS = {"|": "backslash", ":": "semicolon", "_": "minus"}
KEYS = {"/": "slash", ".": "dot", "-": "minus", " ": "spc", "'": "apostrophe", "=": "equal", ",": "comma"}
KEYS.update({key: key for key in string.ascii_lowercase + string.digits})
KEYS.update({key.upper(): f"shift-{key}" for key in string.ascii_lowercase})
KEYS.update({key: f"shift-{value}" for key, value in SHIFTED_KEYS.items()})


class QMP:
    def __init__(self, path):
        self.socket = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        self.socket.settimeout(10)
        self.socket.connect(str(path))
        self.stream = self.socket.makefile("rwb")
        self.read()
        self.execute("qmp_capabilities")

    def read(self):
        return json.loads(self.stream.readline())

    def execute(self, name, **arguments):
        request = {"execute": name, "arguments": arguments}
        self.stream.write(json.dumps(request).encode() + b"\n")
        self.stream.flush()
        while True:
            reply = self.read()
            if "error" in reply:
                raise RuntimeError(reply["error"])
            if "return" in reply:
                return reply["return"]

    def key(self, key):
        result = self.execute("human-monitor-command", **{"command-line": f"sendkey {key} 8"})
        if result:
            raise RuntimeError(result)
        time.sleep(0.018)

    def type_text(self, text):
        for character in text:
            self.key(KEYS[character])

    def type_line(self, line):
        self.type_text(line)
        time.sleep(0.35)
        self.key("ret")

    def close(self):
        self.stream.close()
        self.socket.close()


class TestServer(http.server.ThreadingHTTPServer):
    phase = "first"
    unplugged = False

    def __init__(self, firmware, entry, mor):
        super().__init__(("127.0.0.1", 0), Handler)
        self.firmware = firmware
        self.entry = entry
        self.mor = mor

    @property
    def guest_url(self):
        return f"http://10.0.2.2:{self.server_port}"


class Handler(http.server.BaseHTTPRequestHandler):
    def do_GET(self):
        code = 200
        body = b"ok"
        if self.path == "/check.sh":
            server = self.server
            iommu = server.entry if server.mor and server.phase == "first" else "default"
            args = f"{server.guest_url} {server.phase} {server.firmware} {int(server.mor)} {iommu}"
            script = (HERE / "qemu-guest.sh").read_text().splitlines()
            body = (f"set -- {args}\n" + "\n".join(script) + "\n").encode()
        elif self.path != "/unplugged" or not self.server.unplugged:
            code = 404
        self.send_response(code)
        self.send_header("Content-Type", "text/plain")
        self.end_headers()
        self.wfile.write(body)

    def log_message(self, *_):
        pass


def create_test_disk(work):
    disk = work / "disk.img"
    with disk.open("wb") as target:
        target.truncate(40 * 1024 * 1024)
    table = "label: gpt\nstart=2048,size=32768,type=L\nstart=34816,size=32768,type=S\n"
    subprocess.run(["sfdisk", str(disk)], input=table, text=True, check=True, stdout=subprocess.DEVNULL)
    for command, offset in ((["mkfs.ext4", "-q", "-F"], 2048), (["mkswap", "-q"], 34816)):
        with tempfile.NamedTemporaryFile(dir=work) as partition:
            os.ftruncate(partition.fileno(), 16 * 1024 * 1024)
            subprocess.run([*command, partition.name], check=True)
            with disk.open("r+b") as target:
                target.seek(offset * 512)
                shutil.copyfileobj(partition, target)
    return disk


def file_hash(path):
    with path.open("rb") as stream:
        return hashlib.file_digest(stream, "sha256").hexdigest()


def secure_boot_firmware(mor):
    for directory, code_name, vars_name in MOR_OVMF_FIRMWARE if mor else OVMF_FIRMWARE:
        code, variables = directory / code_name, directory / vars_name
        if code.is_file() and variables.is_file():
            return code, variables
    feature = " and TPM 2 support" if mor else ""
    raise FileNotFoundError(f"Install OVMF firmware with enrolled Secure Boot keys{feature}.")


def boot(args, work, disk, stick, serial, qmp_path):
    command = [
        "qemu-system-x86_64", "-machine", "q35,smm=on", "-smp", "4", "-m", str(args.ram),
        "-display", "none", "-no-shutdown", "-serial", f"file:{serial}",
        "-qmp", f"unix:{qmp_path},server=on,wait=off",
        "-nic", "user,model=virtio-net-pci",
        "-drive", f"if=none,id=internal,file={disk},format=raw",
        "-device", "virtio-blk-pci,drive=internal",
        "-drive", f"if=none,id=stick,file={stick},format=raw",
        "-device", "qemu-xhci,id=xhci",
        "-device", "usb-storage,bus=xhci.0,drive=stick,id=liveusb,bootindex=1",
    ]
    if args.vnc:
        command += ["-vnc", args.vnc]
    if args.iommu:
        command += ["-device", "intel-iommu"]
    if args.accel == "kvm":
        command += ["-accel", "kvm", "-cpu", "host"]
    else:
        command += ["-accel", "tcg,thread=multi", "-cpu", "max"]
    if args.firmware == "uefi":
        code, template = secure_boot_firmware(args.mor)
        if args.ovmf_vars is not None:
            template = args.ovmf_vars
        variables = work / template.name
        image_format = "qcow2" if code.suffix == ".qcow2" else "raw"
        if not args.mor or not variables.exists():
            shutil.copyfile(template, variables)
        command += [
            "-global", "driver=cfi.pflash01,property=secure,value=on",
            "-drive", f"if=pflash,format={image_format},readonly=on,file={code}",
            "-drive", f"if=pflash,format={image_format},file={variables}",
        ]
    if args.mor:
        command += [
            "-chardev", f"socket,id=chrtpm,path={work / 'tpm.sock'}",
            "-tpmdev", "emulator,id=tpm0,chardev=chrtpm",
            "-device", "tpm-tis,tpmdev=tpm0",
        ]
    return subprocess.Popen(command)


def start_tpm(work):
    socket_path = work / "tpm.sock"
    state = work / "tpm"
    state.mkdir(exist_ok=True)
    socket_path.unlink(missing_ok=True)
    process = subprocess.Popen([
        "swtpm", "socket", "--tpm2", "--tpmstate", f"dir={state}",
        "--ctrl", f"type=unixio,path={socket_path},terminate",
    ])
    deadline = time.monotonic() + 5
    while not socket_path.exists() and time.monotonic() < deadline and process.poll() is None:
        time.sleep(0.05)
    if not socket_path.exists() or process.poll() is not None:
        stop_process(process)
        raise RuntimeError("swtpm did not start")
    return process


def stop_process(process):
    if process.poll() is None:
        process.terminate()
        process.wait(timeout=10)


def launch_guest_test(qmp, url):
    qmp.key("esc")
    qmp.key("alt-f2")
    time.sleep(1.0)
    qmp.type_line(f"xfce4-terminal --hold -x bash -c 'curl -fs {url}/check.sh | bash'")


def require_no_writes(qmp, drive):
    stats = next(item["stats"] for item in qmp.execute("query-blockstats") if item["device"] == drive)
    if stats["wr_operations"] or stats["unmap_operations"]:
        raise RuntimeError(f"Guest wrote to {drive}.")


def boot_with_serial_console(qmp, serial, entry_index):
    for _ in range(entry_index):
        qmp.key("down")
    qmp.key("e")
    deadline = time.monotonic() + 15
    while "initrd ($root)" not in serial.read_text(errors="replace"):
        if time.monotonic() >= deadline:
            raise RuntimeError("GRUB did not open the entry editor.")
        time.sleep(0.25)

    # Move past GRUB's setparams line and the blank line to the Linux command.
    qmp.key("down")
    qmp.key("down")
    qmp.key("ctrl-e")
    qmp.type_text(" console=tty0 console=ttyS0,115200n8 loglevel=6 systemd.show_status=yes")
    qmp.key("f10")


def poll_guest(qmp, process, server, serial, timeout, shutdown_timeout, serial_console):
    deadline = time.monotonic() + timeout
    next_launch = time.monotonic() + 28
    menu_entry = None
    if server.firmware == "uefi":
        if server.phase == "reboot" or server.entry == "vanilla":
            menu_entry = "Start GyrOS (vanilla)", "b"
        elif server.entry == "lazy":
            menu_entry = "Start GyrOS with UEFI memory overwrite and lazy IOMMU", "m"
    serial_entry = None
    if serial_console:
        serial_entry = {None: 0, "m": 1, "b": 2}[menu_entry[1] if menu_entry else None]
    graphical_ready = not serial_console
    started = False
    waiting_for_shutdown = False
    while time.monotonic() < deadline:
        output = serial.read_text(errors="replace") if serial.exists() else ""
        if "GYROS QEMU FAIL" in output or "grub_script_yyerror:" in output or "\ngrub> " in output:
            raise RuntimeError(output.strip())
        if "GYROS QEMU READY TO UNPLUG" in output and not server.unplugged:
            started = True
            require_no_writes(qmp, "internal")
            require_no_writes(qmp, "stick")
            qmp.execute("device_del", id="liveusb")
            time.sleep(1)
            server.unplugged = True
        if f"GYROS QEMU PASS {server.phase}" in output:
            started = True
            if not waiting_for_shutdown:
                waiting_for_shutdown = True
                deadline = time.monotonic() + shutdown_timeout
                print(f"Guest passed {server.phase} checks. Waiting up to {shutdown_timeout}s for poweroff.", flush=True)
            if qmp.execute("query-status")["status"] == "shutdown":
                require_no_writes(qmp, "internal")
                if not server.unplugged or server.phase == "reboot":
                    require_no_writes(qmp, "stick")
                qmp.execute("quit")
                process.wait(timeout=15)
                print(output.strip(), flush=True)
                return
        if process.poll() is not None:
            raise RuntimeError(f"QEMU exited before the guest passed. Serial output:\n{output}")
        if serial_entry is not None:
            if "Troubleshooting -->" in output:
                boot_with_serial_console(qmp, serial, serial_entry)
                serial_entry = None
                menu_entry = None
        elif menu_entry:
            title, hotkey = menu_entry
            if title in output:
                qmp.key(hotkey)
                menu_entry = None
                next_launch = time.monotonic() + 25
        elif serial_console and not graphical_ready:
            graphical_ready = any("Reached target" in line and "graphical.target" in line
                                  for line in output.splitlines())
            if graphical_ready:
                next_launch = time.monotonic() + 3
        elif not started and time.monotonic() > next_launch:
            launch_guest_test(qmp, server.guest_url)
            next_launch = time.monotonic() + 14
        time.sleep(1)
    if waiting_for_shutdown:
        raise TimeoutError(f"Guest passed phase {server.phase} but did not power off. Serial output:\n{output}")
    raise TimeoutError(f"Guest did not finish phase {server.phase}. Serial output:\n{output}")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("iso", type=lambda value: Path(value).resolve(strict=True))
    parser.add_argument("--ram", type=int, default=4096, metavar="MIB")
    parser.add_argument("--timeout", type=int, default=270, metavar="SECONDS",
                        help="Time allowed for boot and guest checks in each phase")
    parser.add_argument("--shutdown-timeout", type=int, default=120, metavar="SECONDS",
                        help="Time allowed for poweroff after guest checks pass")
    parser.add_argument("--accel", choices=("auto", "kvm", "tcg"), default="auto",
                        help="Select hardware acceleration or software emulation")
    parser.add_argument("--firmware", choices=("uefi", "bios"), default="uefi")
    parser.add_argument("--serial-console", action="store_true",
                        help="Enable the kernel serial console for a UEFI boot test only")
    entry = parser.add_mutually_exclusive_group()
    entry.add_argument("--mor", dest="entry", action="store_const", const="lazy",
                       help="Test UEFI memory overwrite with lazy IOMMU invalidation")
    entry.add_argument("--strict-iommu", dest="entry", action="store_const", const="strict",
                       help="Test the default UEFI entry with memory overwrite and strict DMA translation")
    entry.add_argument("--vanilla", dest="entry", action="store_const", const="vanilla",
                       help="Test the fallback entry without memory overwrite or forced strict IOMMU")
    parser.add_argument("--iommu", action="store_true", help="Also expose a virtual Intel IOMMU for a vanilla test")
    parser.add_argument("--ovmf-vars", type=Path, help="Use a matching OVMF variable store with a test signing key")
    parser.add_argument("--vnc", help="Optional QEMU VNC display, for example 127.0.0.1:17")
    parser.add_argument("--logs", type=Path, default=Path("build/qemu-logs"))
    args = parser.parse_args()
    kvm_available = os.access("/dev/kvm", os.R_OK | os.W_OK)
    if args.accel == "auto":
        args.accel = "kvm" if kvm_available else "tcg"
    elif args.accel == "kvm" and not kvm_available:
        parser.error("--accel kvm requires access to /dev/kvm")
    if args.serial_console and args.firmware != "uefi":
        parser.error("--serial-console requires UEFI firmware")
    args.entry = args.entry or ("strict" if args.firmware == "uefi" else "vanilla")
    args.mor = args.entry != "vanilla"
    if args.mor and (args.firmware != "uefi" or shutil.which("swtpm") is None):
        parser.error("memory-overwrite entries require UEFI firmware and swtpm")
    if args.ovmf_vars is not None and (args.firmware != "uefi" or not args.ovmf_vars.is_file()):
        parser.error("--ovmf-vars requires UEFI and an existing variable store")
    args.iommu = args.iommu or args.mor
    print(f"QEMU boot test uses {args.accel.upper()} acceleration.", flush=True)
    args.logs.mkdir(parents=True, exist_ok=True)
    run = Path(tempfile.mkdtemp(prefix=f"{args.firmware}-", dir=args.logs))
    with tempfile.TemporaryDirectory(prefix="gyros-qemu-") as temporary:
        work = Path(temporary)
        disk = create_test_disk(work)
        original_hash = file_hash(disk)
        stick = work / "stick.img"
        subprocess.run(["cp", "--reflink=auto", args.iso, stick], check=True)
        with stick.open("r+b") as file:
            file.truncate(stick.stat().st_size + 128 * 1024 * 1024)
        stick_hash = file_hash(stick)
        with TestServer(args.firmware, args.entry, args.mor) as server:
            threading.Thread(target=server.serve_forever, daemon=True).start()
            try:
                for phase in ("first", "reboot"):
                    server.phase = phase
                    serial = run / f"{phase}.serial.log"
                    qmp_path = work / f"{phase}.qmp"
                    tpm = start_tpm(work) if args.mor else None
                    try:
                        process = boot(args, work, disk, stick, serial, qmp_path)
                        try:
                            deadline = time.monotonic() + 20
                            while not qmp_path.exists() and time.monotonic() < deadline and process.poll() is None:
                                time.sleep(0.1)
                            qmp = QMP(qmp_path)
                            try:
                                poll_guest(qmp, process, server, serial, args.timeout,
                                           args.shutdown_timeout, args.serial_console)
                            except (RuntimeError, TimeoutError):
                                if process.poll() is None:
                                    qmp.execute("screendump", filename=str((run / f"{phase}.ppm").resolve()))
                                    with (run / f"{phase}.qmp.json").open("w") as diagnostic:
                                        json.dump({"status": qmp.execute("query-status"),
                                                   "disks": qmp.execute("query-blockstats")}, diagnostic, indent=2)
                                raise
                            finally:
                                qmp.close()
                        finally:
                            stop_process(process)
                    finally:
                        if tpm is not None:
                            stop_process(tpm)
                    if file_hash(disk) != original_hash:
                        raise RuntimeError(f"Internal disk contents changed during {phase}.")
                    if file_hash(stick) != stick_hash:
                        raise RuntimeError(f"USB contents changed during {phase}.")
            finally:
                server.shutdown()
    print(f"PASS {args.firmware} at {args.ram} MiB. Internal disk hash unchanged. Logs: {run}")


if __name__ == "__main__":
    main()
