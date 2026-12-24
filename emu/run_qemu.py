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
import select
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
    append = a.append or "console=ttyS0,115200 no_timer_check"
    cmd = [
        a.qemu,
        "-M", a.machine,
        "-cpu", a.cpu,
        "-m", str(a.mem),
        "-kernel", a.kernel,
        "-append", append,
        "-no-reboot",
        # Exercise the e1000 path the real box uses (QEMU e1000 = 8086:100e).
        "-netdev", "user,id=n0",
        "-device", "e1000,netdev=n0",
    ]
    if a.initrd:
        cmd += ["-initrd", a.initrd]
    if a.check:
        # QEMU refuses "-nographic -serial stdio" (both claim stdio); use
        # "-display none" with explicit "-serial stdio" instead.
        cmd += ["-display", "none", "-serial", "stdio"]
    else:
        cmd += ["-nographic"]
    return cmd


def run_check(cmd, timeout):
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
    ap.add_argument("--check", action="store_true",
                    help="headless; exit 0 iff the boot marker appears")
    ap.add_argument("--timeout", type=int, default=120)
    a = ap.parse_args()

    a.kernel = a.kernel or default_kernel()
    a.initrd = a.initrd or default_initrd()
    if not a.kernel or not os.path.exists(a.kernel):
        sys.exit(f"kernel bzImage not found (pass --kernel); looked near {ROOT}")
    if a.initrd and not os.path.exists(a.initrd):
        sys.exit(f"initrd not found: {a.initrd}")

    cmd = build_cmd(a)
    if a.check:
        sys.exit(run_check(cmd, a.timeout))
    print("+", " ".join(cmd), flush=True)
    os.execvp(cmd[0], cmd)


if __name__ == "__main__":
    main()
