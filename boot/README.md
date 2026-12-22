# boot

The RAM-boot hand-off: how our `bzImage` + initramfs get running from the
rooted stock kernel. The full chain and rationale are in
[`../docs/BRINGUP.md`](../docs/BRINGUP.md).

| Dir | What |
|---|---|
| `ramboot/` | `ramboot.ko`, an out-of-tree module for the stock 2.6.35 i386 kernel that supplies the kexec it was built without. |
| `loader/` | `ramboot-load`, userspace that stages the `bzImage`, initramfs and boot params through the module and triggers the jump. (Next commit.) |

## Prerequisites

- Root on the box (existing public tool) and `codesign` run, so unsigned
  modules load. See `../docs/BRINGUP.md`.
- The **stock kernel source**, `2.6.35.14`, from the Google TV GPL drop
  (project notes `c4-gpl-source`). The module builds against it (`KSRC=`) and
  lifts `relocate_kernel_32.S` from it verbatim.

## Build

```
# cross or native i386, against the stock kernel tree
make -C ramboot KSRC=/path/to/gtv-2.6.35
```

Nothing here is built on the Mac. Use a Linux builder or CI with the stock tree.

## Status

Module skeleton only, unverified (cannot run until the box is rooted). The
machine-dependent core mirrors `machine_kexec_32.c`; the finalize path that
couples to `relocate_kernel_32.S` is marked `TODO` in `ramboot.c`.
