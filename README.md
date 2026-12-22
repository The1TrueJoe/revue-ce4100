# revue-ce4100

Boot a modern Linux kernel on the Logitech Revue (Intel Atom CE4150, PowerVR
SGX535) so the SGX535 can serve as a live hardware test target for the
cross-platform PowerVR driver developed in `powervr_sgx`.

This repo is board bring-up only: kernel config, initramfs, and the RAM-boot
hand-off. It contains no GPU driver code. The driver lives in `powervr_sgx` and
is dropped in as an in-tree DRM driver at build time.

## The board

| | |
|---|---|
| SoC | Intel Atom CE4150, CE4100 "Sodaville" family, family 6 model 28 |
| Arch | i686. The mainline CE4100 platform (`X86_INTEL_CE`) is `X86_32` only. |
| GPU | PowerVR SGX535, DDK 1.6.16.4117, i386 userspace (runs natively) |
| Stock | Google TV 3.2 (KA2X-20121009), kernel 2.6.35.14, Android/Bionic |
| RAM | 667 MB |
| NIC | Wired Intel CE4100 GbE, PCI `8086:2e6e`, mainline `e1000` (`e1000_ce4100`). Plus onboard Atheros AR9271 USB wifi (`13d3:3327`). |

## Why RAM boot, not flash

CEFDK RSA-verifies the on-flash kernel partition, so a custom kernel cannot be
flashed persistently and no public bypass exists. The way in is to boot the
stock kernel, gain root, and hand off to our kernel in RAM. Flash is never
written, so the box reverts to stock on every reboot. That is fine here: this
is a test target, not a product.

The one gated step is the root, which uses existing public tooling for this
device, not anything written here. See `docs/BRINGUP.md`. Everything above that
step (kernel, initramfs) is ours.

## Target kernel

Linux 7.1.x, i686, matching what `powervr_sgx` builds against. Because the
SGX535 DDK userspace is i386, this board runs the DDK natively with no IA32
compat layer, unlike the EA (x86_64 kernel + 32-bit DDK over compat).

## Layout

| Dir | What |
|---|---|
| `kernel/` | i686 config fragment and build script: CE4100 platform plus the SGX driver's kernel options. |
| `initramfs/` | Minimal RAM root: busybox, eth0 up for a network console (netconsole + dropbear), the DDK userspace, driver load, a GLES smoke test. |
| `boot/` | The RAM-boot hand-off: a freestanding warm-jump module (`ramboot.ko`) for the stock 2.6.35 kernel, built with no kernel source tree. |
| `emu/` | QEMU harness: direct-boot the kernel+initramfs and test the warm-jump without the box. |
| `docs/` | `BRINGUP.md`: the full chain, step by step. |

## Status

The kernel, initramfs and the freestanding `ramboot.ko` build in CI, and the
modern kernel + initramfs boot under QEMU (`emu/`). The warm-jump has not been
run on the real box yet — that needs the one-time root step; a dry-run mode
validates everything on hardware before the first real jump.
