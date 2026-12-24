# initramfs

The RAM root handed to the kexec'd i686 kernel. Static 32-bit busybox, no
on-flash rootfs. Its job on boot is to get a network console up over the wired
e1000 NIC, then hand off to the GPU bring-up hooks.

| File | What |
|---|---|
| `init` | PID 1. Mounts, loads `/lib/modules/*.ko`, brings up `eth0` (DHCP, static fallback), starts `telnetd`, runs the GPU hooks. |
| `udhcpc.script` | busybox DHCP lease handler. |
| `ssh/authorized_keys` | Public keys dropbear accepts for root. The CI build adds the repo owner's GitHub keys. |
| `build-initramfs.sh` | Builds static busybox and packs `initramfs.cpio.gz`. CI or a Linux builder, never the Mac. |

## The GPU driver

`powervr_sgx` comes from `kernel/build.sh` run with `DRIVER=` (a powervr_sgx
checkout) and `MODULES_OUT=`; pack with `MODULES_DIR=$MODULES_OUT/lib/modules`
so `modprobe` finds it. `init` never loads it: the SGX535 board plan
(powervr_sgx `docs/porting/cores/sgx535-board-plan.md`) reads the bus first,
then loads it by hand at gate 1.

`init` also runs these if present, for later gates:

- `/opt/gpu/load.sh`: driver load and microkernel set-up.
- `/opt/gpu/smoke`: a GLES smoke test.

## Console

`telnetd` on the LAN is the interactive console for now; netconsole (set on the
kexec command line) carries early kernel log before `init` runs. Swap telnet for
dropbear once bring-up is past the bootstrap stage.
