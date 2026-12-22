# initramfs

The RAM root handed to the kexec'd i686 kernel. Static 32-bit busybox, no
on-flash rootfs. Its job on boot is to get a network console up over the wired
e1000 NIC, then hand off to the GPU bring-up hooks.

| File | What |
|---|---|
| `init` | PID 1. Mounts, loads `/lib/modules/*.ko`, brings up `eth0` (DHCP, static fallback), starts `telnetd`, runs the GPU hooks. |
| `udhcpc.script` | busybox DHCP lease handler. |
| `build-initramfs.sh` | Builds static busybox and packs `initramfs.cpio.gz`. CI or a Linux builder, never the Mac. |

## GPU hooks

`init` runs these if present, so `powervr_sgx` owns GPU bring-up without this
repo knowing driver details:

- `/opt/gpu/load.sh` loads `pvrsrvkm` and uploads the microkernel.
- `/opt/gpu/smoke` a GLES smoke test.

Drop the driver module under `/lib/modules/` (via `MODULES_DIR=`) and the
userspace under `/opt/gpu/` when packing.

## Console

`telnetd` on the LAN is the interactive console for now; netconsole (set on the
kexec command line) carries early kernel log before `init` runs. Swap telnet for
dropbear once bring-up is past the bootstrap stage.
