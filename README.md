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
| CPU | One core, one thread (no HT; the DT has only `cpu@0`). |
| RAM | 1 GB, of which Linux gets 664 MB. e820 reserves 0x29800000-0x3fffffff, the stock firmware's media carve-out; we leave it alone, so the GPU's memory comes out of the 664 MB. |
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

Linux 7.3.3, i686, the version `powervr_sgx`'s CI builds against. The GPU runs
on `powervr_sgx`, the open driver, not the vendor DDK: `kernel/build.sh` with
`DRIVER=` drops it in as a module with its SGX535 option on (the `build` CI
job does this from powervr_sgx's `core/sgx535/kernel` branch). Linux 4.14.336,
the first kernel to boot on the Revue, is kept as a fallback
(`KVER=4.14.336`); carried patches live in `kernel/patches/<major.minor>/`.

## Layout

| Dir | What |
|---|---|
| `kernel/` | i686 config fragments and build script: CE4100 platform, plus `powervr_sgx.config` when the driver is dropped in. |
| `initramfs/` | Minimal RAM root: busybox, eth0 up for a network console (netconsole + dropbear), `powervr_sgx` as a module loaded by hand, optional GPU hooks. |
| `boot/` | The RAM-boot hand-off: a freestanding warm-jump module (`ramboot.ko`) for the stock 2.6.35 kernel, built with no kernel source tree. |
| `emu/` | QEMU harness: direct-boot the kernel+initramfs and test the warm-jump without the box. |
| `docs/` | `BRINGUP.md`: the full chain, step by step. |

## Status

The kernel, initramfs and the freestanding `ramboot.ko` build in CI, and the
modern kernel + initramfs boot under QEMU (`emu/`). The warm-jump has not been
run on the real box yet — that needs the one-time root step; a dry-run mode
validates everything on hardware before the first real jump.
