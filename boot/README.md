# boot

The RAM-boot hand-off: how our `bzImage` + initramfs get running from the
rooted stock kernel. The full chain and rationale are in
[`../docs/BRINGUP.md`](../docs/BRINGUP.md).

| Dir | What |
|---|---|
| `ramboot/` | `ramboot.ko`, an out-of-tree module for the stock 2.6.35 i386 kernel that supplies the kexec it was built without. |
| `loader/` | `ramboot-load`, userspace (static i386) that stages the `bzImage`, initramfs and boot params through the module and triggers the jump. |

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

Unverified (cannot run until the box is rooted). `ramboot-load`, the module's
LOAD/staging, and the EXEC finalize (control-page identity map + the jump into
`relocate_kernel_32.S`) are all written, ported from 2.6.35 `machine_kexec_32.c`
and built against the stock config (so the PAE / non-PAE paths match).

Remaining before it can be trusted: build the module against the stock 2.6.35
tree (needs the GTV GPL source), and port `kimage_alloc_page()` so staging pages
are kept clear of the destination ranges. Until then a source page can land on a
destination and corrupt the copy, so first boots are experiments; watch
netconsole.
