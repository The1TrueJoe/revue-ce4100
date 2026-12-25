# Booting our kernel from power-on: research and plan

Status: research only. Nothing in this document has been run on the box, and
no step here writes the boot flash. Any flash write needs Joseph's explicit OK
after he has read this plan.

## Summary

- **Booting our kernel straight from power-on, with no handoff, is not
  possible on this box with anything known today.** The SoC's security
  processor verifies CEFDK stage 1. Stage 1 verifies stage 2, and stage 2
  verifies the kernel partition (GTVHacker, DEF CON 20). No public bypass of
  that check exists for the Revue, and Logitech never released an open
  bootloader. GTVHacker's 2011 petition asked for one, but nothing came of it.
- **No serial or network boot menu is known for the Revue.** GTVHacker's
  UART console on the Revue was the Android recovery console at 9600 baud,
  not a bootloader prompt. Our own capture saw nothing from CEFDK on UART0.
  The one CE4100 Google TV with a bootloader prompt was Sony's, and that came
  from Sony's own stage 2 ("NBL"): it was password-locked, and its insecure
  boot options were disabled on production units.
- **"Unsigned kernels" on first-gen Google TV always meant a kexec at boot.**
  On Sony, GTVHacker replaced a binary that early boot runs (`/bin/e2fsck`)
  with a script that loaded a kexec module and jumped to their kernel. That
  is the same shape as our chain: kernel handoff on an owned device, then
  `ramboot.ko`.
- **Recommendation: make the existing chain run itself at every boot without
  touching the boot flash.** Use a small sideloaded Android app with a
  `BOOT_COMPLETED` receiver, plus a host-side power watchdog on the Bench2
  plug. The only thing written is a normal app install in `/data`, which
  uninstall or a factory reset removes. Brick risk is the same as the manual
  chain we already run on every boot. Details are in
  [Recommendation](#recommendation).
- Route (c) as first scoped, a change to `/system` or `init.rc`, is **not**
  recommended. Our kernel-handoff step cannot write NAND (any write after the
  DMA wedges the box), `/system` and `/boot` are kernel-locked read-only, and
  a bad write has no proven recovery.

## 1. The boot chain from power-on

Sources: the GTVHacker DEF CON 20 slides "Hacking the Google TV" (2012), the
exploitee.rs Revue wiki pages, and our own box notes. Items marked
*(pending)* wait on the read-only box answers in [§6](#6-open-questions).

| # | Stage | Lives in | Signature check | Console / menu | Other boot sources |
|---|---|---|---|---|---|
| 0 | CE41xx boot ROM + on-die security processor | mask ROM | Decrypts and verifies CEFDK stage 1 (hardware root of trust, fused) | None known | None known. No published recovery or netboot mode in the CE4100 ROM |
| 1 | Intel CEFDK stage 1 | Raw SLC NAND, `cefdk` partition (mtd1) *(pending)* | Verifies and decrypts stage 2 | None seen on UART0 | None known |
| 2 | Intel CEFDK stage 2 (Logitech uses Intel's stage 2; Sony replaced it with "NBL") | Raw SLC NAND, `cefdk` and/or `cefdk-config` *(pending)* | **Verifies the kernel partition** before jumping | None on UART0: a cold power-on capture at 1 MS/s shows nothing | Recovery kernel (mtd6) through the recovery button. No USB or TFTP boot is known on the Revue |
| 3 | Linux 2.6.35.14 (stock, signed) | `kernel` partition (mtd7, 5 MB) | Enforces signed modules. Marks every partition read-only except `/data` and `/cache` | Kernel cmdline has an empty `console=`, so it prints nothing | None. Built without `CONFIG_KEXEC` |
| 4 | Android 3.2 init + userspace | `boot` (rootfs) and `system` partitions | On Revue, none known at boot. GTVHacker lists the init hash and signed `init.rc` as **Sony-only** steps. The exploitee wiki lists "signed /system, /boot" as hurdles, which may refer to OTA packages *(pending)* | adb over the LAN (uid 2000) once "Remote debugging" is on | Recovery applies only RSA-signed `update.zip` files. Honeycomb removed the manual-update menu |

Flash parts (exploitee wiki): Samsung K9F8G08U0M, 1 GB SLC raw NAND on the
CE4100 NAND controller, holding bootloader, kernel, splash and the OS.
Hynix H27UBG8T2ATR, 4 GB MLC behind a USB mass-storage bridge (`/dev/sda`),
holding `/cache`, `/chrome` and other ext3 data. GTVHacker's "flash sabotage"
tapped that USB link.

Partition names from an earlier `/proc/mtd` read: `mbr, cefdk, redboot,
cefdk-config, splash, fts, recovery, kernel (5 MB), boot (64 MB), system,
data, keystore, bbt`. `redboot` is reported as erased padding and is not in
the verified chain. `androidboot.bootloader=5.303-g49cc594d`.

### What this means

The check that matters is stage 2 verifying stage 3. Stage 0 and stage 1 are
silicon plus a fused key, so nothing in flash we could change gets around
them. A different kernel in mtd7 or mtd6 fails verification. CEFDK then
either refuses to boot or falls back to recovery, and neither runs our code.

## 2. What the public work found

- **GTVHacker, DEF CON 20 (2012).** The slides lay out the chain of trust
  above. For the Revue they show the UART recovery root, a manual-update
  method that skipped signature checks (closed in Honeycomb), the root
  kernel exploit and a module-signing bypass. That is nandpwn and codesign,
  now github.com/djrbliss/revue. The talk advertised "unsigned kernels across
  all x86 devices". The only mechanism shown for that is Sony's: downgrade
  recovery through a USB-update bug, then hijack early boot to insmod a kexec
  module and jump to an unsigned kernel. Revue had no equivalent persistent
  hook, because its root needs the flaky NAND-controller exploit on every
  boot.
- **Sony's NBL prompt.** Mashing Escape on Sony's UART gave `Password:`. NBL
  could load from flash or TFTP, but production units had insecure booting
  disabled and NBL checked signatures the same way normal boot did. GTVHacker
  used TFTP only to boot Sony's own signed recovery with custom kernel
  arguments. Revue uses Intel's stage 2, not NBL, and no prompt has been
  reported for it.
- **"Open bootloader."** GTVHacker petitioned Logitech in December 2011 to
  release one. We found no sign that Logitech ever did.
- **Boxee Box (same SoC family).** Its public notes describe the same model:
  a signed bootloader starts a signed kernel, which RSA-checks its ramdisk.
  Boxee roots also run on top of the stock signed kernel.
- **Control4 EA (CE5300, our openHC work).** There the CEFDK shell, BOOTP
  "C4_COOKIE" recovery and autoscript (MFH type 12) all work because those
  units do not enforce a signed kernel. The CE5300 MFH layout and script item
  may not exist on CE4100 CEFDK 5.303. Only a read-only dump of mtd0, mtd1
  and mtd3 can say.

## 3. Candidate routes

Ratings: **Brick risk** means the box cannot get back to stock without a
programmer. **Recovery** is how we would get it back.

| Route | Writes flash? | Reversible? | Brick risk | Recovery if it goes wrong | Effort | Verdict |
|---|---|---|---|---|---|---|
| a) Bootloader loads an unsigned kernel | Yes (mtd7) | Only by rewriting the original image | **High**: stage 2 rejects it | Raw NAND programmer: TSOP-48 SLC plus the controller's ECC/OOB layout, which we have no dump of | n/a | **Dead.** No bypass exists |
| b) CEFDK console (UART/BOOTP) loads our kernel each boot | No | Yes | None from probing | n/a | Low to probe, unknown after | **Unlikely.** Nothing seen on UART0, Revue has no known prompt, and a prompt on a fused unit would still verify. Worth one cold-boot key-burst probe and an offline look at a CEFDK dump |
| c) Stock init chain runs ramboot (`/system` or `init.rc` edit) | Yes (raw NAND system/boot) | Only by rewriting | **Medium**: a bad write leaves Android unbootable, and Honeycomb recovery has no manual update | Factory reset does not restore `/system`. Programmer needed | High: our root cannot write NAND post-DMA, so it would need a different writer | **No.** Same result as (e2) with real risk |
| d) Spare or recovery partition holds our kernel | Yes (mtd6 or `redboot`) | Only by rewriting | Medium: recovery is lost | Programmer | Medium | **Dead.** CEFDK verifies recovery the same way, and `redboot` is not in the chain |
| e1) Host-side autoboot: a daemon on the Mac or optiplex waits for adb and runs the chain | No | Yes (stop the daemon) | Same as today's manual chain | Power-cycle back to stock | Low: mostly the existing harness | **Use now** as the baseline |
| e2) Boot-time app: a sideloaded APK with `BOOT_COMPLETED` runs the chain on the box | `/data` only (normal app install) | Yes (uninstall or factory reset) | Same as today's manual chain | Kill-switch file, `adb uninstall`, or factory reset | Low to medium | **Recommended** for hands-off |
| e3) Hardware: XDP/JTAG, glitching stage 2's check, swapping the NAND | Varies | Varies | High | Programmer | Very high: Intel XDP needs an ITP probe, and no public glitch exists | No |

Notes on (b): the Revue's UART pads carry the SoC UART at MMIO `0xdffe0200`
(our DIO0 = TX, DIO1 = RX), the same pads GTVHacker labelled "UART1". Stock
programs that UART but never prints to it. A cold-boot probe that only sends
keystrokes is harmless: Enter, Ctrl-C, space, and Escape (Sony's NBL
trigger). If any prompt appears, type nothing else and power-cycle. Then plan
from a CEFDK dump offline.

## Recommendation

**Route e2, with e1 as the fallback while e2 is built.** It is the only
hands-off route that never writes boot flash. Each boot still does the kernel
handoff on an owned device followed by `ramboot.ko`, exactly as today. The
only difference is that nobody has to start it.

### Why this is the safest

- The app writes nothing outside `/data`. Stock Android writes `/data` on
  every boot anyway.
- Bootloader, kernel, recovery, boot and system partitions are never opened
  for writing.
- The brick risk is the one we already accept on every boot: the
  kernel-handoff step and the warm jump. No new risk is added.
- Rebooting from 7.3.3 (`reboot`, `panic=5`, or a plug cycle) lands back in
  stock Android. The app then runs the chain again, so the box behaves as a
  dedicated 7.3.3 machine.

### Steps (all in CI, nothing built on the Mac)

1. **Build `revue-autoboot.apk` in CI.** Settings: `minSdkVersion 13`, one
   `BroadcastReceiver` for `android.intent.action.BOOT_COMPLETED`
   (`RECEIVE_BOOT_COMPLETED` permission), and a `Service` that runs
   `/system/bin/sh /data/local/tmp/ramboot/autoboot.sh` through
   `Runtime.exec`. It ships no native code. The binaries stay where the
   harness already stages them.
2. **`autoboot.sh`** (lives in `/data/local/tmp/ramboot/`, staged once over
   adb):
   - Exit at once if `/data/local/tmp/ramboot/autoboot.off` exists. This is
     the kill switch.
   - Sleep 90 s. That leaves an adb window to create the kill switch, and
     lets Android settle the way the manual chain does today.
   - Run the same command the harness runs now: `nandpwn` with its
     pre-DMA `-m` / `-P` preloads, then `stage.sh`, then `insmod ramboot.ko`.
   - After the DMA, write nothing to `/data` and log only to logcat (RAM).
3. **Make every staged file world-readable** (`chmod 755` for the binaries,
   `644` for data). `/data/local/tmp` is `0771 shell:shell`, so the app's uid
   can open files there but cannot list the directory.
4. **Install from a clean stock boot**, never from a post-handoff root
   shell: `adb install revue-autoboot.apk`. Then launch it once
   (`adb shell am start -n <pkg>/.Main`). Android 3.1 and later keep a new
   app "stopped", and a stopped app gets no `BOOT_COMPLETED` until it has
   been launched once.
5. **Add a host-side power watchdog** (Bench2 plug, in the existing harness):
   - After power-on, wait up to about 4 minutes for SSH on 10.0.0.113 to
     answer with the 7.3.3 host key.
   - If it doesn't answer, cycle the plug.
   - After 3 failed cycles in a row, leave the box on stock and alert. The
     kill switch can then be set over adb.
   - This covers the "needs 2-3 attempts" flakiness without anyone at the
     bench.

### Test first, RAM-only and read-only, in this order

1. **Read-only box facts** ([§6](#6-open-questions), Set A): confirm
   `/data/local/tmp` permissions, `BOOT_COMPLETED` delivery, and whether a
   watchdog device exists.
2. **No-op app.** `autoboot.sh` only logs `id`, checks it can read each
   staged file, and opens and closes `/dev/devmem` (no mmap) to logcat.
   Reboot and read logcat over adb. This proves the app runs at boot under
   its own uid with the access nandpwn needs. nandpwn has so far only run as
   uid 2000.
3. **Dry run.** `autoboot.sh` runs the handoff with `ramboot.ko dryrun=1`.
   ramboot then stages everything and returns without jumping. Check
   `dmesg` over adb.
4. **Full run.** Turn off the dry run, then reboot through the plug
   watchdog 10 times and record the success rate per attempt.

Each test changes only the app or the script in `/data`, and a reboot always
starts from untouched stock.

### Recovery plan

| Situation | Fix |
|---|---|
| Chain fails and the box freezes | Plug watchdog power-cycles it, and stock boots again |
| Boot loop of failing attempts | Create the kill switch within the 90 s window: `adb shell touch /data/local/tmp/ramboot/autoboot.off`. Or run `adb uninstall <pkg>` |
| adb unreachable (Debugger IP changed) | Set it again on the TV UI during the window, then use the kill switch. As a last resort, factory reset through the recovery button, which wipes `/data` and removes the app and staged files |
| Something wrong in the boot partitions | Cannot be caused by this route: it never opens them for writing |

### Never do

- Enable any mainline raw-NAND driver (for example Denali) under 7.3.3.
  With an on-flash BBT, the mainline bad-block scan writes a new table when
  it doesn't recognise the stock one, which would overwrite the stock `bbt`
  blocks. Its ECC layout would also differ from the stock driver's.
- Use `blockwrite`, or write any raw-NAND partition from a post-handoff
  shell. Post-DMA NAND writes wedge the box, and a half-written partition has
  no proven recovery.
- Put a boot script in `cefdk-config`, or any other image in a verified
  partition, without a full raw NAND dump including OOB and a tested
  programmer recovery first.
- Read SGX registers with devmem.

## 4. What would change this answer

- **A CEFDK prompt on UART0 at cold boot.** Then dump mtd1 and mtd3 and work
  out offline whether its load or boot commands verify signatures on a fused
  unit. If they skip the check for RAM loads, a TFTP-per-boot route (b)
  would beat e2 and still write no flash.
- **An unsigned boot script item in `cefdk-config`** whose commands boot
  without verification, like the EA autoscript. That would allow a
  flash-script route, but only after a full raw dump and a proven programmer
  recovery.
- **A CE4100 hardware watchdog** reachable from stock. Arming it before the
  handoff would replace the plug watchdog.

## 5. Read-only facts we have and still need

Have (box notes, 2026-12-21 to 12-24): stock kernel `2.6.35.14-g701bc01`, no
`CONFIG_KEXEC`, signed modules (gates are `module_check_sig` and
`rsa_verify`), `/dev/devmem` mode `crw-rw-rw-`, `/proc/kallsyms` readable,
"Unknown sources" on, UART0 programmed by stock but silent, and
`androidboot.bootloader=5.303-g49cc594d`.

## 6. Open questions

Waiting on the parent session, which owns the box. All of these reads are
read-only.

- **Set A (stock, uid 2000 adb):**
  - `/proc/mtd`, `/proc/cmdline`, `/proc/partitions`
  - `mount`
  - `/dev/watchdog*`
  - the `init.rc` service and exec lines (any hook that runs from `/data`?)
  - permissions of `/data/local/tmp`
  - `BOOT_COMPLETED` receivers
- **Set B (UART): answered.** An AD2 sampled all pads at 1 MS/s from
  before the Bench2 plug switched on, through Android boot, and decoded at
  115200 and other rates. Nothing appeared on any pad, from CEFDK or the
  kernel. The same pads carry our 7.3.3 earlycon at `0xdffe0200`, so the
  wiring is proven. Still optional: one cold boot with key bursts (Enter,
  Ctrl-C, space, Escape) on DIO1 while capturing DIO0.
- **Set C (needs the kernel handoff and Joseph's OK):** stream mtd0, 1, 2,
  3, 5, 6 and 7 to the Mac with `busybox nc`, never to `/data`. Offline
  analysis then answers whether the CEFDK shell is compiled in, whether
  `cefdk-config` holds a signed script, and what signature format the
  kernel uses.

## Sources

- GTVHacker, "Hacking the Google TV", DEF CON 20 slides (panel PDF on
  media.defcon.org, "DEF CON 20 - Xenofex-Panel-Hacking-the-GoogleTV.pdf"):
  chain of trust, Revue recovery, Sony NBL, Sony kexec boot hijack.
- exploitee.rs wiki: Logitech_Revue_Hardware (NAND parts), Steps_to_get_root
  and Logitech_Revue_Technical (UART pads, 9600 recovery console, recovery
  button), Revue_software_root (signed partitions list), Revue_Root_Notes
  (module signing), About_Sony_Downgrade_+_Rebooter_(Root) and
  Sony_Unsigned_Kernels_(SW_Root).
- blog.exploitee.rs, 2011 petition for an open Revue bootloader.
- github.com/djrbliss/revue README (nandpwn, codesign, blockwrite).
- Our box notes, kept in the bring-up sessions' memory: UART0 at
  `0xdffe0200`, stock kernel facts, the post-DMA write wedge.
