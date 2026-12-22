# Bring-up: root to RAM boot

How a modern i686 kernel gets running on the Revue. Nothing is flashed. Every
boot starts stock and this sequence is redone, so a failed attempt costs a
reboot, not a brick.

## The chain

1. Boot stock. Google TV 3.2, Linux 2.6.35.14 i386, adb on the LAN.
2. Root. Run the existing public Revue root tool (see "Root") to get uid 0.
3. Allow unsigned modules. The stock kernel enforces module signing; the root
   tool's companion `codesign` turns that off so our module loads.
4. `insmod ramboot.ko`. Our out-of-tree module supplies the kexec this kernel
   was built without (see "Why a module").
5. `ramboot-load`. Userspace stages our `bzImage` + `initramfs.cpio.gz` + boot
   params into RAM through the module, then triggers the jump.
6. The modern kernel runs from RAM. eth0 (e1000) comes up, telnet + netconsole
   are the console, the GPU driver loads. Reboot returns to stock.

## Confirmed on the box (2026-12-22)

- Stock kernel `2.6.35.14-g701bc01`, `#1 SMP PREEMPT`, **i386**
  (`startup_32_smp`, `i386_start_kernel`). 667 MB RAM.
- **No CONFIG_KEXEC**: `sys_kexec_load` and `compat_sys_kexec_load` are the weak
  `-ENOSYS` stub (both resolve to one address, `0x80141420`), and there is no
  `machine_kexec` or `relocate_kernel` symbol. The kernel cannot kexec, so we
  bring our own.
- `/proc/kallsyms` is readable with addresses (no `kptr_restrict`), and
  `kallsyms_lookup_name` is available to modules on 2.6.35, so `ramboot.ko`
  resolves what it needs (`__get_free_pages`, `free_pages`, `machine_shutdown`)
  at load. The stock build is fixed and has no KASLR, so addresses are stable,
  but resolving by name avoids hardcoding them.
- `/dev/mem` is world rw; handy for reading `/proc/iomem` and for inspection,
  not required for the jump.

## Why a module

kexec is two halves: a syscall that stages the new kernel into kernel memory,
and `machine_kexec`, which copies those segments to their final physical homes
from a small identity-mapped control page and jumps. With `CONFIG_KEXEC` off
both halves are gone. `ramboot.ko` reimplements the minimum for this board:

- i386 only, uniprocessor (the CE4150 is one core, so no second-CPU teardown).
- No crashdump, no preserve-context, non-PAE (the stock map is 2-level).
- Loads a plain 32-bit `bzImage`, not a crash kernel.

The machine-dependent core is a faithful port of 2.6.35's
`arch/x86/kernel/machine_kexec_32.c`, and the relocate stub is taken **verbatim**
from that same tree's `relocate_kernel_32.S` (proven code; not reimplemented).
Both need the matching stock kernel source: `2.6.35.14`, from the Google TV GPL
drop (see [[c4-gpl-source]] in project notes). The build points `KSRC` at it.

## ramboot.ko

Char device `/dev/ramboot`. Two ioctls mirroring `sys_kexec_load` /
`reboot(LINUX_REBOOT_CMD_KEXEC)`:

- `RAMBOOT_LOAD`: `{ unsigned long entry; unsigned nr_segments;
  struct ramboot_segment segs[]; }`, where `ramboot_segment` is kexec's
  `{ const void *buf; size_t bufsz; unsigned long mem; size_t memsz; }`. The
  module copies each segment into kernel pages and builds the relocate page
  list (the `IND_DESTINATION` / `IND_SOURCE` / `IND_INDIRECTION` / `IND_DONE`
  words), exactly as `kimage_load_normal_segment` does.
- `RAMBOOT_EXEC`: allocate the control page, copy `relocate_kernel` into it,
  build the identity page tables (`kexec_pgd`/`pmd`/`pte` as `machine_kexec_32`
  does), `local_irq_disable()`, optionally `machine_shutdown()`, then jump into
  `relocate_kernel(page_list, control_page, entry, has_pae=0,
  preserve_context=0)`. It does not return.

## ramboot-load (userspace)

Ports kexec-tools' i386 `bzImage` loader (next commit):

1. Read the `bzImage` setup header (offset `0x1f1`): `setup_sects`,
   `code32_start`, relocatable flags, `init_size`.
2. Lay out segments: protected-mode kernel at `0x100000`; initramfs high (just
   under the top of RAM from `/proc/iomem`); `boot_params` (zero page) and
   cmdline in free pages; a short shim that sets `%esi = boot_params` and jumps
   to the kernel's 32-bit entry (this replaces kexec purgatory, which we do not
   need for a known-good local image).
3. Fill `boot_params`: copy in the setup header, set `type_of_loader`, the
   `CAN_USE_HEAP`/`LOADED_HIGH` loadflags, `cmd_line_ptr`,
   `ramdisk_image`/`ramdisk_size`, and an e820 map built from `/proc/iomem`
   `System RAM` lines.
4. `ioctl(RAMBOOT_LOAD, entry=shim, segs)` then `ioctl(RAMBOOT_EXEC)`.

Default cmdline: `console=ttyS0,115200 console=tty0 earlyprintk=serial
netconsole=@/,@<host-ip>/`. With e1000 up, netconsole and telnet both work once
init runs; serial is harmless if UART1 is dead.

## Root

The root step uses the existing, published root tool for this exact device. No
exploit code lives in this repo; it is a one-time-per-boot action the operator
runs to reach uid 0, after which `codesign` disables module signing so
`ramboot.ko` loads. Nothing is written to flash. The specific tool and
invocation are in the project device notes.

## Status and risks

Unverified end to end: `ramboot.ko` and `ramboot-load` are written against the
confirmed stock kernel but cannot be exercised until the box is rooted. Known
hard spots:

- The relocate jump. A wrong identity map or control-page copy hangs the box
  and needs a power cycle. Build netconsole in and watch it the first time.
- e820. A wrong synthesized map can hide RAM or clobber memory; prefer the real
  map read from `/proc/iomem`.
- Load address. Load the kernel at `0x100000`; the target sets
  `CONFIG_RELOCATABLE`, which tolerates it, but keep `pref_address` in mind.
- Page allocation. ramboot stages into plain `alloc_page()` memory, not yet kept
  out of the destination ranges (the `kimage_alloc_page()` port). A source page
  that lands on a destination corrupts the copy. Harden this before trusting it.
