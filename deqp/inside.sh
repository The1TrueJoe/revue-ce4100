#!/bin/sh
# Runs inside i386/debian:trixie with /w mounted: dEQP-GLES2 for the sysroot
# through powervr_sgx's mesa/tests/deqp/build-deqp.sh (Mesa CI's CTS release,
# backports and patches, plus powervr_sgx's), compiled natively with Debian's
# gcc against Debian's glvnd libEGL/libGLESv2, the libraries the sysroot has.
set -eu
export DEBIAN_FRONTEND=noninteractive
apt-get update
apt-get install -y --no-install-recommends ca-certificates curl git python3 \
  cmake ninja-build g++ pkgconf xz-utils libegl-dev libgles-dev cargo

S=/w/powervr_sgx
B=/w/build/mesa
W=/w/build/deqp
. "$S/mesa/VERSION"
git config --global --add safe.directory "$S"   # checked out by the runner's user

# Mesa CI's scripts name the CTS release, backports and patches.
mkdir -p "$B"
curl -fL --retry 5 -o "$B/mesa.tar.xz" "$MESA_URL"
echo "$MESA_SHA256  $B/mesa.tar.xz" | sha256sum -c -
tar -xJf "$B/mesa.tar.xz" -C "$B" "mesa-$MESA_VERSION/.gitlab-ci"

# build-deqp.sh wants a Mesa prefix for the GLES headers and sonames: Debian's.
P=$B/i386/install/usr
mkdir -p "$P"
ln -sfn /usr/lib/i386-linux-gnu "$P/lib"
ln -sfn /usr/include "$P/include"

# It cross-compiles with zig; here the host is i386, so stand gcc in for it.
mkdir -p /w/bin
cat > /w/bin/zig <<'EOF'
#!/bin/sh
cmd=$1; shift
[ "${1:-}" = -target ] && shift 2
case $cmd in
cc) exec gcc "$@" ;;
c++) exec g++ "$@" ;;
ar|ranlib) exec "$cmd" "$@" ;;
*) echo "zig shim: $cmd" >&2; exit 1 ;;
esac
EOF
chmod +x /w/bin/zig
export PATH=/w/bin:$PATH

DEQP_WORK=$W SGX_MESA_BUILD=$B DEQP_PART=deqp sh "$S/mesa/tests/deqp/build-deqp.sh" i386

# deqp-runner, if Debian's cargo can build Mesa CI's version (optional).
DEQP_RUNNER_VERSION=$(sed -n 's/^DEQP_RUNNER_VERSION=//p' \
  "$B/mesa-$MESA_VERSION/.gitlab-ci/container/build-deqp-runner.sh")
if git clone --depth 1 --branch "v$DEQP_RUNNER_VERSION" \
     https://gitlab.freedesktop.org/mesa/deqp-runner.git "$W/deqp-runner" &&
   (cd "$W/deqp-runner" && cargo build --release --locked --bin deqp-runner); then
  cp "$W/deqp-runner/target/release/deqp-runner" "$W/out/"
  runner="deqp-runner $DEQP_RUNNER_VERSION"
else
  runner="deqp-runner $DEQP_RUNNER_VERSION: not built (Debian cargo $(cargo --version))"
fi
echo "$runner"

DEQP_GLES_VERSION=$(sed -n 's/^DEQP_GLES_VERSION=//p' \
  "$B/mesa-$MESA_VERSION/.gitlab-ci/container/build-deqp.sh")
{
  echo "dEQP GLES opengl-es-cts-$DEQP_GLES_VERSION (Mesa $MESA_VERSION CI's backports and patches, powervr_sgx $(git -C "$S" rev-parse HEAD))"
  echo "$runner"
  echo "built with Debian trixie i386 gcc, against Debian's glvnd libEGL/libGLESv2"
} > "$W/out/version"

# What it needs from the sysroot must be there.
for f in "$W"/out/deqp-gles2-i386 "$W"/out/deqp-runner; do
  [ -e "$f" ] || continue
  out=$(LD_TRACE_LOADED_OBJECTS=1 /lib/ld-linux.so.2 "$f")
  echo "$f:"; echo "$out"
  case $out in *"not found"*) echo "unresolved in $f" >&2; exit 1 ;; esac
done
