# GLES2 sysroot

A Debian trixie i386 root with powervr_sgx's Mesa (the `mesa-sgx` deb,
installed in `/opt/sgx` as the `sgx` glvnd EGL vendor) and the test clients
`sgx_eglinfo`, `sgx_readback_deep` (in `/usr/local/bin`) and Debian's
`eglinfo`. Docs, locales and apt are stripped. The `sysroot` workflow builds
it as the `sysroot-sgx-i386` artifact; `/etc/sysroot-source.txt` names the
Mesa run it came from.

There is no display on the Revue, so clients run headless (surfaceless or
GBM on the render node). The kernel side needs the powervr_sgx build that
matches the Mesa's uAPI, with the module loaded (`sgx535=1`).

Over the RAM-booted image, from the Mac (dropbear has no scp):

    ssh root@10.0.0.113 'mkdir -p /mnt/sys && mount -t tmpfs -o size=450m tmpfs /mnt/sys'
    ssh root@10.0.0.113 'tar xzf - -C /mnt/sys' < sysroot-sgx-i386.tar.gz
    ssh root@10.0.0.113 'for d in dev dev/pts proc sys; do mount --bind /$d /mnt/sys/$d; done'
    ssh root@10.0.0.113 'chroot /mnt/sys env \
      __EGL_VENDOR_LIBRARY_FILENAMES=/etc/glvnd/egl_vendor.d/10_sgx_i386.json \
      EGL_PLATFORM=surfaceless sgx_eglinfo'
