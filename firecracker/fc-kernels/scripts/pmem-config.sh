#!/usr/bin/env bash
# Apply the pmem delta to the matching x86_64 guest config. The envd volume
# client needs NFSv3 even on an overlay root. Check built-ins after Kconfig,
# since an initramfs containing only userspace tools cannot load modules.
set -euo pipefail
required=(
  BLK_DEV_INITRD RD_GZIP VIRTIO_BLK EXT4_FS OVERLAY_FS
  NFS_FS NFS_V3 NFS_V4
  ZONE_DEVICE DAX FS_DAX LIBNVDIMM VIRTIO_PMEM NVDIMM_PFN NVDIMM_DAX
  BLK_DEV_PMEM DEV_DAX
  EROFS_FS EROFS_FS_XATTR EROFS_FS_POSIX_ACL EROFS_FS_SECURITY EROFS_FS_ZIP
)

case "$1" in
  prepare)
    awk -v wanted="${required[*]}" '
      BEGIN {
        n = split(wanted, names)
        for (i = 1; i <= n; i++) required["CONFIG_" names[i]] = 1
      }
      {
        key = $0
        sub(/^# /, "", key)
        sub(/[ =].*$/, "", key)
        if (!(key in required)) print
      }
      END { for (i = 1; i <= n; i++) print "CONFIG_" names[i] "=y" }
    ' "$2" > "$3"
    ;;
  verify)
    for opt in "${required[@]}"; do
      if ! grep -qx "CONFIG_${opt}=y" "$2"; then
        echo "pmem guest requires CONFIG_${opt}=y after olddefconfig" >&2
        exit 1
      fi
    done
    ;;
  *) exit 2 ;;
esac
