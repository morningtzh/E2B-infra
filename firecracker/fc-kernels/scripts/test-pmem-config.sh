#!/usr/bin/env bash
# Exercise the config used by the lab and CI without compiling a kernel.
set -euo pipefail
dir=$(cd "$(dirname "$0")/.." && pwd)
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
base="$dir/configs/x86_64/6.1.158.config"
prepare() { bash "$dir/scripts/pmem-config.sh" prepare "$1" "$work/guest"; }
verify() { bash "$dir/scripts/pmem-config.sh" verify "$work/guest"; }

prepare "$base"
verify
for flag in VIRTIO_MEM SECURITY_LANDLOCK NFS_V3 EROFS_FS_XATTR VIRTIO_PMEM FS_DAX; do
  grep -qx "CONFIG_${flag}=y" "$work/guest"
done
# Simulate olddefconfig dropping a requested option, or selecting a module.
for flag in NFS_V3 VIRTIO_PMEM EROFS_FS_POSIX_ACL; do
  sed -i "s/^CONFIG_${flag}=y$/CONFIG_${flag}=m/" "$work/guest"
  if verify 2>"$work/error"; then exit 1; fi
  grep -q "CONFIG_$flag" "$work/error"
  prepare "$base"
done
sed 's/^CONFIG_NFS_V3=y$/# CONFIG_NFS_V3 is not set/' "$base" >"$work/legacy"
prepare "$work/legacy"
verify
test "$(grep -Ec '^(# )?CONFIG_NFS_V3[ =]' "$work/guest")" -eq 1
echo 'pmem kernel config checks passed'
