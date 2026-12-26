# GLES2 sysroot

A Debian trixie i386 root with powervr_sgx's Mesa (the `mesa-sgx` deb,
installed in `/opt/sgx` as the `sgx` glvnd EGL vendor) and the test clients
`sgx_eglinfo`, `sgx_readback_deep`, `sgx_gles2_tri`, `sgx_gles2_fs`, `sgx_hwt530` (in `/usr/local/bin`) and Debian's
`eglinfo`. Docs, locales and apt are stripped. The `sysroot` workflow builds
it as the `sysroot-sgx-i386` artifact; `/etc/sysroot-source.txt` names the
Mesa run it came from.

There is no display on the Revue, so clients run headless (surfaceless or
GBM on the render node). The kernel side needs the powervr_sgx build that
matches the Mesa's uAPI, with the module loaded (`sgx535=1`).

Set the clock first. The Revue's CMOS reads 2064 and Debian i386 still has a
32-bit `time_t`, so chroot programs fail with EOVERFLOW ("Value too large for
defined data type") on any file stamped after 2038: the unpacked tree, and
`/dev/dri` nodes made before the clock was set. Set it before mounting the
tmpfs and before loading powervr_sgx. Nothing writes the CMOS back
(`RTC_SYSTOHC` is off, nothing syncs).

Over the RAM-booted image, from the Mac (dropbear has no scp):

    ssh root@10.0.0.113 "date -u -s @$(date +%s)"
    ssh root@10.0.0.113 'mkdir -p /mnt/sys && mount -t tmpfs -o size=450m tmpfs /mnt/sys'
    ssh root@10.0.0.113 'tar xzf - -C /mnt/sys' < sysroot-sgx-i386.tar.gz
    ssh root@10.0.0.113 'for d in dev dev/pts proc sys; do mount --bind /$d /mnt/sys/$d; done'
    # then load powervr_sgx (sgx535=1) with its firmware in /lib/firmware
    ssh root@10.0.0.113 'chroot /mnt/sys env \
      PATH=/usr/local/bin:/usr/bin:/bin \
      __EGL_VENDOR_LIBRARY_FILENAMES=/etc/glvnd/egl_vendor.d/10_sgx_i386.json \
      EGL_PLATFORM=surfaceless sgx_eglinfo'

`PATH` matters: busybox's default leaves out `/usr/local/bin`.
