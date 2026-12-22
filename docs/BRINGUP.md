# Bring-up: root to RAM boot

How a modern i686 kernel gets running on the Revue. Nothing is flashed. Every
boot starts stock and this sequence is redone, so a failed attempt costs a
reboot, not a brick.

## The chain

1. Boot stock. Google TV 3.2, Linux 2.6.35.14 i386, adb on the LAN.
2. Root. Run the existing public Revue root tool (see "Root") to get uid 0.
3. Allow unsigned modules. The stock kernel enforces module signing; the root
   tool's companion `codesign` turns that off so our module loads.
4. Stage `/tmp/ramboot/` with `vmlinuz` (modern bzImage), `initrd`, `ramboot.ko`
   and optionally `cmdline` / `ce4100.dtb`.
5. `insmod ramboot.ko` (via `ramboot_boot.sh`). The module parses the bzImage,
   stages it in RAM, builds boot_params, and does the warm jump.
6. The modern kernel runs from RAM. eth0 (e1000) comes up, telnet + netconsole
   are the console, the GPU driver loads. Reboot returns to stock.

## Confirmed on the box (2026-12-22)

- Stock kernel `2.6.35.14-g701bc01`, `#1 SMP PREEMPT`, **i386**
  (`startup_32_smp`, `i386_start_kernel`). 667 MB RAM.
- Module ABI, read out of stock `/system/lib/modules/*.ko`:
  vermagic `2.6.35.14-g701bc01 SMP preempt mod_unload ATOM ` (trailing space),
  `sizeof(struct module)` = 0x13c, `.name` @ 0x0c, `.init` @ 0xbc, `.exit` @ 0x12c.
  The module hand-crafts these so stock `insmod` accepts a tree-less build.
- **No CONFIG_KEXEC**: `sys_kexec_load` / `compat_sys_kexec_load` are the weak
  `-ENOSYS` stub (both at `0x80141420`), and there is no `machine_kexec` or
  `relocate_kernel` symbol. The kernel cannot kexec, so we bring our own.
- Exported symbols the module imports (resolved at insmod): `printk`,
  `filp_open`, `filp_close`, `kernel_read`, `__get_free_pages`, `free_pages`.
- `/proc/kallsyms` readable with addresses, `/proc/iomem` readable (the module
  parses it for e820), `/dev/mem` world rw (handy for inspection).

## Why a freestanding module

kexec is two halves: a syscall that stages the new kernel, and `machine_kexec`,
which copies the segments to their physical homes from an identity-mapped
control page and jumps. With `CONFIG_KEXEC` off both are gone, so `ramboot.ko`
does the job itself.

The stock 2.6.35.14 Google TV kernel **source is not available** (the Google
Code GTV mirror only ever held the 2.6.23 tree and is now behind auth; Logitech
dropped the Revue; Intel's CE4100 SDK was OEM-only). So the module is built
**freestanding** — plain `gcc -m32 -mregparm=3 -ffreestanding`, no kernel
headers, no `KSRC`. It needs the kernel only through:

- a handful of stable `EXPORT_SYMBOL()`s (above), resolved by the loader, and
- the exact `.gnu.linkonce.this_module` layout and `.modinfo` vermagic, both
  lifted from a stock `.ko`.

This is the same technique proven on the sibling CE4100 board (the D-Link Boxee
Box warm-jump project); `ramboot.c` is our own implementation for the Revue.

## ramboot.ko

A single module (`init_module` does everything; there is no char device). On
`insmod` it:

1. Reads `/tmp/ramboot/vmlinuz`, validates the bzImage `HdrS` magic, copies the
   setup header into boot_params, and reads the protected-mode payload into
   collision-free pages (`alloc_clean()` keeps them out of the destinations).
2. Reads `/tmp/ramboot/initrd` (optional) the same way.
3. Builds boot_params: `code32_start`, `ramdisk_image`/`size`, `cmd_line_ptr`,
   `type_of_loader`, loadflags, `hardware_subarch = 4` (X86_SUBARCH_CE4100 — the
   modern kernel then selects the CE4100 platform), and an optional `SETUP_DTB`
   pointing at `/tmp/ramboot/ce4100.dtb`.
4. Builds the e820 map from `/tmp/ramboot/e820` if present, else from
   `/proc/iomem`, and guarantees usable RAM below 1 MiB for the modern kernel's
   realmode trampoline.
5. Builds dual-mapped page tables (PAE 2 MiB or non-PAE 4 MiB, chosen at run
   time from CR4.PAE), a flat 4 GiB GDT, and copies the trampoline into staging.
6. If `/tmp/ramboot/dryrun` exists: frees everything and returns `-11` **without
   jumping** (safe hardware test). Otherwise it jumps.

The trampoline (position-independent asm): mask the PICs, switch CR3 to the
dual map, jump to the identity-mapped physical EIP, clear CR0.PG and CR4.PAE,
load the flat GDT, quiesce the LAPIC and re-arm the PIT (so the new kernel's
`check_timer()` sees IRQ0 ticks), copy the kernel to `0x02000000` and the initrd
to `0x04000000`, then enter the Linux 32-bit boot protocol
(`%esi = boot_params`, `%ebp/%edi/%ebx = 0`, `jmp code32_start`).

## Testing in QEMU

`emu/` boots this without the box. `run_qemu.py` direct-boots the modern
kernel+initramfs on `qemu-system-i386` and checks for the boot marker (the
`qemu` CI job runs this on every push). `test_warmjump.py` runs the full jump
against a stand-in stock kernel. See [`../emu/README.md`](../emu/README.md).

## Root

The root step uses the existing, published root tool for this exact device. No
exploit code lives in this repo; it is a one-time-per-boot action the operator
runs to reach uid 0, after which `codesign` disables module signing so
`ramboot.ko` loads. Nothing is written to flash. The specific tool and
invocation are in the project device notes.

## Status and risks

The module builds in CI and the modern kernel+initramfs boot in QEMU. The
warm-jump has **not** been run on real CE4100 silicon yet. Known hard spots:

- The relocate jump. A wrong dual map, GDT or copy hangs the box and needs a
  power cycle. Use the dry run first, then build netconsole in and watch it.
- e820 / low RAM. The modern kernel needs usable RAM < 1 MiB; the module
  synthesizes it if `/proc/iomem` omits it (the CE4100 map can).
- Load address. Kernel at `0x02000000`, initrd at `0x04000000`; the target is
  `CONFIG_RELOCATABLE`. Both regions are 16 MiB — raise the limits if a payload
  grows past that.
- CE4100 platform. QEMU boots as a PC (subarch 0); the CE4100 device tree / SGX
  path only runs on the box (subarch 4) and is still unproven there.
