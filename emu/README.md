# QEMU emulation harness

Test the modern kernel, the initramfs and the warm-jump without the real box,
using `qemu-system-i386`. No dependencies beyond `python3` and QEMU.

## Direct boot (kernel + initramfs smoke test)

Boots the modern bzImage + initramfs as an emulated i386 PC (an e1000 NIC is
wired up, matching the Revue's wired path). QEMU boots it with
`hardware_subarch=0` (PC), so this exercises everything except the CE4100
platform code itself.

```sh
python3 emu/run_qemu.py                 # interactive serial console
python3 emu/run_qemu.py --check         # headless; exit 0 iff the boot marker appears
```

Defaults find `bzImage` and `initramfs/initramfs.cpio.gz` (or the in-tree build
outputs). The boot marker is `REVUE-CE4100 RAMBOOT USERSPACE OK`, printed by
`initramfs/init`. The `qemu` CI job runs `--check` on every push.

## End-to-end warm-jump (stand-in stock -> ramboot.ko -> modern)

`test_warmjump.py` boots a stand-in stock kernel, `insmod`s `ramboot.ko`, and
succeeds iff the *modern* kernel reaches userspace — i.e. the jump worked. It
needs three inputs it does not build:

- `--stock` a 2.6.35.x i386 bzImage that boots under QEMU as a PC. Build a plain
  `linux-2.6.35.14` `i386_defconfig` with a period gcc (~4.x), or use the
  Revue's own kernel dd'd from flash after root.
- `--ramboot` `ramboot.ko` built to match that kernel's vermagic:
  `VERMAGIC="<stock vermagic>" sh boot/ramboot/build.sh`
- `--busybox` a static i686 busybox (from `initramfs/build-initramfs.sh`).

```sh
python3 emu/test_warmjump.py \
    --stock /tmp/standin-2.6.35.14-bzImage \
    --ramboot boot/ramboot/ramboot.ko \
    --busybox initramfs/_root/bin/busybox
```

The real-hardware equivalent of the jump is `boot/ramboot/ramboot_boot.sh`.

## Notes vs real CE4100

QEMU does not model the CE4100's SGX535, media or S/PDIF blocks, and boots as a
PC. It validates the x86 boot path, the kernel config, the initramfs, the
console and the warm-jump relocate. CE4100-specific bring-up (SGX, the device
tree) still has to be proven on the box.
