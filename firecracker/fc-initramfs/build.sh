#!/usr/bin/env bash
#
# Build the E2B initramfs: a static BusyBox, the /init that assembles the
# overlay root of an EROFS template (W0 K3/K4), and a static daxcheck.
#
# Usage:
#   ./build.sh                                   # host arch
#   TARGET_ARCH=arm64 CC=aarch64-linux-musl-gcc ./build.sh   # CC is required across arches
#   BUSYBOX_BIN=/fc-busybox/1.36.1/amd64/busybox ./build.sh
#   KERNEL_BUILDS=../fc-kernels/builds KERNELS="6.1.158-pmem-erofs" ./build.sh
#
# Output: builds/<arch>/initramfs (gzip'd newc cpio) and initramfs.sha256.
# With KERNEL_BUILDS and KERNELS set, both are also copied to
# $KERNEL_BUILDS/vmlinux-<kernel>/<arch>/, where fc-kernels'
# scripts/upload-to-gcs.sh publishes them beside vmlinux.bin.
#
# The archive is reproducible for a given BusyBox binary and C compiler: file
# order, owners, modes, timestamps (SOURCE_DATE_EPOCH, default 0), inode numbers
# and the gzip header are all fixed.

set -euo pipefail

BUSYBOX_VERSION="${BUSYBOX_VERSION:-1.36.1}"
TARGET_ARCH="${TARGET_ARCH:-$(uname -m)}"
SOURCE_DATE_EPOCH="${SOURCE_DATE_EPOCH:-0}"
BUCKET="${BUCKET:-https://storage.googleapis.com/e2b-artifact-binaries}"

# GO_ARCH names the output directory; ELF_MACHINE is e_machine of its binaries.
goarch_of() {
  case "$1" in
    x86_64|amd64)  echo amd64 ;;
    aarch64|arm64) echo arm64 ;;
    *) return 1 ;;
  esac
}
GO_ARCH="$(goarch_of "$TARGET_ARCH")" || { echo "ERROR: unsupported arch: $TARGET_ARCH" >&2; exit 1; }
HOST_GO_ARCH="$(goarch_of "$(uname -m)")" || HOST_GO_ARCH="unknown"
case "$GO_ARCH" in
  amd64) ELF_MACHINE=62 ;;   # EM_X86_64
  arm64) ELF_MACHINE=183 ;;  # EM_AARCH64
esac

# The published fc-busybox binaries (same pins as embed/compose/scripts/fetch-artifacts.sh).
declare -A BUSYBOX_SHA256=(
  ["1.36.1/amd64"]="d7cce939adb09a41a22a5f846d22ba8d576b38dbb2b46a5c77a3a3e27ec52520"
  ["1.36.1/arm64"]="eddab48ed02fe55034a3f9321c6d4f9db10d699bc92880bd334d94a5c55363e3"
)

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
OUT_DIR="${SCRIPT_DIR}/builds/${GO_ARCH}"
CACHE_DIR="${SCRIPT_DIR}/.cache/busybox/${BUSYBOX_VERSION}/${GO_ARCH}"
WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT

for tool in cpio gzip sha256sum; do
  command -v "$tool" >/dev/null || { echo "ERROR: $tool not found" >&2; exit 1; }
done
cpio --help 2>/dev/null | grep -q -- --reproducible ||
  { echo "ERROR: GNU cpio with --reproducible (2.12 or later) is required" >&2; exit 1; }

# ── Compiler ──────────────────────────────────────────────────────────────────
# musl when available (what fc-busybox links against), else a static glibc build.
# A cross build has no sensible default compiler, so it must name one.
if [ -z "${CC:-}" ]; then
  if [ "$GO_ARCH" != "$HOST_GO_ARCH" ]; then
    echo "ERROR: building for ${GO_ARCH} on ${HOST_GO_ARCH} needs CC set to a cross compiler for ${GO_ARCH} (e.g. CC=aarch64-linux-musl-gcc)" >&2
    exit 1
  fi
  if command -v musl-gcc >/dev/null; then CC=musl-gcc; else CC=gcc; fi
fi

# ── BusyBox ───────────────────────────────────────────────────────────────────
want="${BUSYBOX_SHA256[${BUSYBOX_VERSION}/${GO_ARCH}]:-}"
[ -n "$want" ] || { echo "ERROR: no sha256 pinned for busybox ${BUSYBOX_VERSION}/${GO_ARCH}" >&2; exit 1; }

if [ -z "${BUSYBOX_BIN:-}" ]; then
  BUSYBOX_BIN="${CACHE_DIR}/busybox"
  if [ ! -f "$BUSYBOX_BIN" ] || [ "$(sha256sum "$BUSYBOX_BIN" | cut -d' ' -f1)" != "$want" ]; then
    mkdir -p "$CACHE_DIR"
    echo "Downloading busybox/${BUSYBOX_VERSION}/${GO_ARCH}/busybox"
    curl -fsSL --retry 3 -o "${BUSYBOX_BIN}.tmp" "${BUCKET}/busybox/${BUSYBOX_VERSION}/${GO_ARCH}/busybox"
    mv "${BUSYBOX_BIN}.tmp" "$BUSYBOX_BIN"
  fi
fi
got="$(sha256sum "$BUSYBOX_BIN" | cut -d' ' -f1)"
[ "$got" = "$want" ] || { echo "ERROR: busybox sha256 $got, want $want" >&2; exit 1; }

# ── daxcheck ──────────────────────────────────────────────────────────────────
"$CC" -static -Os -s -Wall -Werror \
  -ffile-prefix-map="${SCRIPT_DIR}=." -Wl,--build-id=none \
  -o "${WORK}/daxcheck" "${SCRIPT_DIR}/src/daxcheck.c"

# Both binaries run in the guest: check they are 64-bit little-endian ELF for
# TARGET_ARCH before they are packed.
check_elf() {
  local f="$1" ident machine
  ident="$(od -An -t x1 -N 6 "$f" | tr -d ' \n')"
  machine="$(od -An -t u2 -j 18 -N 2 "$f" | tr -d ' ')"
  if [ "$ident" != "7f454c460201" ] || [ "$machine" != "$ELF_MACHINE" ]; then
    echo "ERROR: $f is not a 64-bit little-endian ${GO_ARCH} ELF (ident ${ident}, e_machine ${machine}, want ${ELF_MACHINE})" >&2
    exit 1
  fi
}
check_elf "$BUSYBOX_BIN"
check_elf "${WORK}/daxcheck"

# ── Tree ──────────────────────────────────────────────────────────────────────
T="${WORK}/tree"
mkdir -p "$T"/{bin,dev,lib/e2b,newroot,proc,run,sys}
install -m 0755 "$BUSYBOX_BIN" "$T/bin/busybox"
install -m 0755 "${WORK}/daxcheck" "$T/bin/daxcheck"
install -m 0755 "${SCRIPT_DIR}/src/init" "$T/init"
install -m 0644 "${SCRIPT_DIR}/src/e2b-init.sh" "$T/lib/e2b/init.sh"

# Only the applets /init uses get a link, so the tree does not depend on running
# the target binary on this host.
APPLETS="awk cat cut dd find grep head hexdump ls mkdir mount od readlink reboot sed sh sleep switch_root sync tail tr umount wc"
if list="$("$T/bin/busybox" --list 2>/dev/null)"; then
  for a in $APPLETS; do
    echo "$list" | grep -qx "$a" || { echo "ERROR: busybox lacks $a" >&2; exit 1; }
  done
fi
for a in $APPLETS; do
  ln -s busybox "$T/bin/$a"
done

find "$T" -type d -exec chmod 0755 {} +
find "$T" -exec touch -h -d "@${SOURCE_DATE_EPOCH}" {} +

# ── Archive ───────────────────────────────────────────────────────────────────
mkdir -p "$OUT_DIR"
(cd "$T" && find . -mindepth 1 | LC_ALL=C sort |
  cpio --reproducible -o -H newc -R 0:0 --quiet) | gzip -9 -n > "${OUT_DIR}/initramfs.tmp"
mv "${OUT_DIR}/initramfs.tmp" "${OUT_DIR}/initramfs"
(cd "$OUT_DIR" && sha256sum initramfs > initramfs.sha256)

echo "BusyBox: ${BUSYBOX_VERSION} ${got}"
echo "CC:      $("$CC" --version | head -n 1)"
echo "Output:  ${OUT_DIR}/initramfs ($(stat -c%s "${OUT_DIR}/initramfs") bytes)"
echo "sha256:  $(cut -d' ' -f1 "${OUT_DIR}/initramfs.sha256")"

# ── Copy beside the kernels ───────────────────────────────────────────────────
if [ -n "${KERNEL_BUILDS:-}" ] && [ -n "${KERNELS:-}" ]; then
  for k in $KERNELS; do
    dst="${KERNEL_BUILDS}/vmlinux-${k}/${GO_ARCH}"
    [ -f "${dst}/vmlinux.bin" ] || { echo "ERROR: no ${dst}/vmlinux.bin; build kernel ${k} first" >&2; exit 1; }
    install -m 0644 "${OUT_DIR}/initramfs" "${OUT_DIR}/initramfs.sha256" "$dst/"
    echo "Copied:  ${dst}/initramfs"
  done
fi
