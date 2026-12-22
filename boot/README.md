# boot

The RAM-boot hand-off: how our `bzImage` + initramfs get running from the
rooted stock kernel. The full chain and rationale are in
[`../docs/BRINGUP.md`](../docs/BRINGUP.md).

| File | What |
|---|---|
| `ramboot/ramboot.c` | Freestanding x86-32 warm-jump module for the stock 2.6.35 kernel. Parses the `bzImage`, stages it in RAM, and does the kexec-style relocate the stock kernel was built without. |
| `ramboot/build.sh` | Builds `ramboot.ko` with plain `gcc -m32` — no kernel source tree. Verifies imports + vermagic. |
| `ramboot/ramboot_boot.sh` | Runs on the box: stages `/tmp/ramboot/*` and `insmod`s the module (dry run by default). |

## Prerequisites

- Root on the box (existing public tool) and `codesign` run, so unsigned
  modules load. See [`../docs/BRINGUP.md`](../docs/BRINGUP.md).
- A 32-bit-capable `gcc` to build the module (Ubuntu: `gcc-multilib`). **No
  stock kernel source tree is needed** — the module is freestanding and matches
  the stock kernel only through its hand-crafted `.modinfo` vermagic and
  `struct module` layout (both read out of a stock `.ko`).

## Build

```
sh boot/ramboot/build.sh
```

Not on the Mac — use a Linux builder or the `ramboot` CI job. For a QEMU
stand-in kernel, override the vermagic: `VERMAGIC="2.6.35.x ... " sh boot/ramboot/build.sh`.

## Deploy (on the rooted box)

Stage the artifacts under `/tmp/ramboot/` (over adb/scp), then:

```
sh ramboot_boot.sh          # dry run: stage + validate, return to stock OS
sh ramboot_boot.sh jump     # real warm-jump into the staged kernel
```

The dry run exercises every allocation, the e820 build and the boot_params
setup, then frees and returns without jumping — a safe first test on hardware.

## Status

The module builds in CI and boots the modern kernel+initramfs under QEMU
(`emu/`), but the warm-jump has **not** been run on the real box yet (needs the
one-time root step). Staging pages are kept clear of the destination ranges
(`collides()` / `alloc_clean()`), so the old source-on-destination hazard is
gone. The remaining unknown is the jump itself on real CE4100 silicon: use the
dry run first, then watch netconsole on the real attempt.
