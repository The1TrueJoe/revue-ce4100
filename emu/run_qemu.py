#!/usr/bin/env python3
"""
Direct-boot the modern revue-ce4100 kernel + initramfs under qemu-system-i386.

This validates the kernel config, the initramfs, the e1000 NIC path and the
serial console on an emulated i386 PC, without the warm-jump and without the
real box. (QEMU boots it as a PC, hardware_subarch=0; the CE4100 platform path
itself only runs on real hardware or with a CE4100 DTB -- see test_warmjump.py.)

    python3 emu/run_qemu.py                 # interactive serial console
    python3 emu/run_qemu.py --check         # headless; exit 0 iff boot marker seen

No dependencies beyond python3 and qemu-system-i386.
"""
import argparse
import glob
import os
import re
import select
import socket
import subprocess
import sys
import time

MARKER = "REVUE-CE4100 RAMBOOT USERSPACE OK"
ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))


def first_existing(paths):
    for p in paths:
        hits = sorted(glob.glob(p))
        if hits:
            return hits[0]
    return None


def default_kernel():
    return first_existing([
        os.path.join(ROOT, "bzImage"),
        os.path.join(ROOT, "kernel", "linux-*", "arch", "x86", "boot", "bzImage"),
    ])


def default_initrd():
    return first_existing([
        os.path.join(ROOT, "initramfs", "initramfs.cpio.gz"),
        os.path.join(ROOT, "initramfs.cpio.gz"),
    ])


def build_cmd(a):
    # earlyprintk in the bootloader cmdline also turns on the decompressor's
    # own serial output, so a stall before the kernel proper is visible too.
    append = a.append or "earlyprintk=serial,ttyS0,115200 console=ttyS0,115200 no_timer_check"
    cmd = [
        a.qemu,
        "-M", a.machine,
        "-cpu", a.cpu,
        "-m", str(a.mem),
        "-kernel", a.kernel,
        "-append", append,
        "-no-reboot",
        # The Revue's CMOS clock reads 2064: boot past 2038 like it does.
        "-rtc", f"base={a.rtc_base}",
        # Exercise the e1000 path the real box uses (QEMU e1000 = 8086:100e).
        "-netdev", "user,id=n0",
        "-device", "e1000,netdev=n0",
    ]
    if a.initrd:
        cmd += ["-initrd", a.initrd]
    if a.check:
        # QEMU refuses "-nographic -serial stdio" (both claim stdio); use
        # "-display none" with explicit "-serial stdio" instead.
        cmd += ["-display", "none", "-serial", "stdio",
                "-monitor", f"unix:{a.monitor},server,nowait"]
    else:
        cmd += ["-nographic"]
    return cmd


def monitor_dump(path, commands):
    """Run HMP commands on the QEMU monitor socket; return the raw text."""
    out = b""
    try:
        s = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        s.settimeout(3)
        s.connect(path)
        for c in commands:
            s.sendall(c.encode() + b"\n")
            time.sleep(0.5)
        end = time.time() + 2
        while time.time() < end:
            try:
                chunk = s.recv(65536)
            except socket.timeout:
                break
            if not chunk:
                break
            out += chunk
        s.close()
    except OSError as e:
        return f"[run_qemu] monitor unavailable: {e}"
    return out.decode(errors="replace")


def load_text_symbols(system_map):
    syms = []
    with open(system_map) as f:
        for line in f:
            parts = line.split()
            if len(parts) >= 3 and parts[1] in "tTwW":
                syms.append((int(parts[0], 16), parts[2]))
    syms.sort()
    return syms


def symbol_address(system_map, name):
    with open(system_map) as f:
        for line in f:
            parts = line.split()
            if len(parts) >= 3 and parts[2] == name:
                return int(parts[0], 16)
    return None


# Console state at a stall: the pointer variables, and what they point at.
DUMP_STRUCTS = ["early_serial_console"]
DUMP_POINTERS = ["early_console", "console_drivers"]


def report_console_state(a):
    cmds = []
    ptrs = {}
    for name in DUMP_STRUCTS + DUMP_POINTERS:
        addr = symbol_address(a.system_map, name)
        if addr is not None:
            cmds.append(f"x/16xw 0x{addr:08x}")
            if name in DUMP_POINTERS:
                ptrs[name] = addr
    if not cmds:
        return
    print(f"[run_qemu] console state: {DUMP_STRUCTS + DUMP_POINTERS}", flush=True)
    text = monitor_dump(a.monitor, cmds)
    print(text, flush=True)
    follow = []
    for name, addr in ptrs.items():
        m = re.search(rf"^{addr:08x}:\s+0x([0-9a-f]{{8}})", text, re.M)
        if m and int(m.group(1), 16) >= 0xc0000000:
            follow.append(f"x/16xw 0x{m.group(1)}")
            print(f"[run_qemu] {name} = 0x{m.group(1)}", flush=True)
    if follow:
        print(monitor_dump(a.monitor, follow), flush=True)


def lookup_symbol(syms, addr):
    if not syms or not syms[0][0] <= addr <= syms[-1][0] + 0x10000:
        return None
    best = None
    for v, name in syms:
        if v > addr:
            break
        best = (v, name)
    return f"{best[1]}+0x{addr - best[0]:x}"


def report_stall(a):
    print("\n[run_qemu] stall diagnostics:", flush=True)
    syms = []
    if a.system_map and os.path.exists(a.system_map):
        syms = load_text_symbols(a.system_map)
    text = monitor_dump(a.monitor, ["info registers", "x/12i $eip", "x/64xw $esp"])
    print(text, flush=True)
    if not syms:
        return
    report_console_state(a)
    m = re.search(r"EIP=([0-9a-fA-F]{8})", text)
    if m:
        eip = int(m.group(1), 16)
        print(f"[run_qemu] EIP 0x{eip:08x} = {lookup_symbol(syms, eip)}", flush=True)
    # Text addresses on the stack: the early exception frame's saved EIP
    # and the return addresses above it.
    for line in text.splitlines():
        m = re.match(r"\s*([0-9a-f]{8}):((?:\s+0x[0-9a-f]{8})+)", line)
        if not m:
            continue
        base = int(m.group(1), 16)
        for i, w in enumerate(m.group(2).split()):
            sym = lookup_symbol(syms, int(w, 16))
            if sym:
                print(f"[run_qemu] stack {base + 4 * i:08x}: {w} = {sym}", flush=True)


def run_check(cmd, timeout, a=None):
    print("+", " ".join(cmd), flush=True)
    p = subprocess.Popen(cmd, stdout=subprocess.PIPE, stderr=subprocess.STDOUT,
                         text=True, bufsize=1)
    deadline = time.time() + timeout
    found = False
    buf = ""
    try:
        while time.time() < deadline:
            r, _, _ = select.select([p.stdout], [], [], 1.0)
            if r:
                chunk = os.read(p.stdout.fileno(), 4096)
                if not chunk:
                    if p.poll() is not None:
                        break
                    continue
                text = chunk.decode(errors="replace")
                sys.stdout.write(text)
                sys.stdout.flush()
                buf += text
                if MARKER in buf:
                    found = True
                    print(f"\n[run_qemu] marker seen: {MARKER!r}", flush=True)
                    break
                # Keep buffer bounded (marker is short)
                if len(buf) > 4 * len(MARKER):
                    buf = buf[-2 * len(MARKER):]
            elif p.poll() is not None:
                break
        else:
            print(f"\n[run_qemu] TIMEOUT after {timeout}s without marker", flush=True)
            if a is not None:
                report_stall(a)
    finally:
        p.terminate()
        try:
            p.wait(timeout=5)
        except subprocess.TimeoutExpired:
            p.kill()
    return 0 if found else 1


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--qemu", default="qemu-system-i386")
    ap.add_argument("--machine", default="pc")
    ap.add_argument("--cpu", default="qemu32,+pae,+nx")
    ap.add_argument("--mem", type=int, default=512)
    ap.add_argument("--kernel", default=None)
    ap.add_argument("--initrd", default=None)
    ap.add_argument("--append", default=None)
    ap.add_argument("--rtc-base", default="2064-03-05T16:00:00",
                    help="QEMU -rtc base (default past 2038, as on the Revue)")
    ap.add_argument("--check", action="store_true",
                    help="headless; exit 0 iff the boot marker appears")
    ap.add_argument("--timeout", type=int, default=120)
    ap.add_argument("--monitor", default="/tmp/run_qemu-monitor.sock",
                    help="HMP monitor socket, used to dump registers on a stall")
    ap.add_argument("--system-map", default=None,
                    help="System.map to resolve the stalled EIP to a symbol")
    a = ap.parse_args()

    a.kernel = a.kernel or default_kernel()
    a.initrd = a.initrd or default_initrd()
    if not a.kernel or not os.path.exists(a.kernel):
        sys.exit(f"kernel bzImage not found (pass --kernel); looked near {ROOT}")
    if a.initrd and not os.path.exists(a.initrd):
        sys.exit(f"initrd not found: {a.initrd}")

    cmd = build_cmd(a)
    if a.check:
        sys.exit(run_check(cmd, a.timeout, a))
    print("+", " ".join(cmd), flush=True)
    os.execvp(cmd[0], cmd)


if __name__ == "__main__":
    main()
