# fc-initramfs

The initramfs that Firecracker boots in front of an EROFS template's root
(E2B read-only layer sharing, W0 contract K3/K4). It holds a static BusyBox,
`/init` (`src/init` plus `src/e2b-init.sh`) and a static `daxcheck`.

`/init` reads `e2b.root`, `e2b.layout`, `e2b.layers` and `init=` from the kernel
command line. In the `overlay` mode it mounts the ext4 writable disk `/dev/vda`
at `/run/e2b-root/disk` with `discard`, finds each EROFS layer among the
`/dev/pmem*` devices by superblock UUID, mounts it `ro,dax=always` at
`/run/e2b-root/<id>` and checks that DAX took (the option in `/proc/mounts`
and `STATX_ATTR_DAX` on one file), mounts the overlay root with
`index=off,metacopy=off,redirect_dir=on`, bind-mounts the layout's `data/`
entries (none in layout 1), and `switch_root`s to `init=` (default
`/sbin/init`). In the `ext4` mode `/dev/vda` is the root. Any failure prints
`E2B_INITRAMFS_ERROR code=<code> detail=<text>` and runs `reboot -f`, which
makes Firecracker exit.

## Build

```sh
./build.sh                                          # host arch
TARGET_ARCH=arm64 CC=aarch64-linux-musl-gcc ./build.sh   # CC is required across arches
BUSYBOX_BIN=/fc-busybox/1.36.1/amd64/busybox ./build.sh
```

Output: `builds/<arch>/initramfs` (gzip'd newc cpio) and `initramfs.sha256`.
BusyBox is the published `busybox/<version>/<arch>/busybox` of
[fc-busybox](../fc-busybox), checked against a pinned sha256. The archive is
byte-for-byte reproducible for the same BusyBox and C compiler.

## Test

```sh
make test     # tests/run.sh under the pinned busybox once build.sh has cached it,
              # then tests/build-checks.sh (cross-build and ELF checks, reproducibility)
```

## Publishing

The initramfs is a runtime dependency of the kernel it ships with, and the
orchestrator looks for it beside the kernel:
`/fc-kernels/<kernel>/<arch>/initramfs`, falling back to
`/fc-kernels/<kernel>/initramfs`. Copy it into the kernel build tree and
publish both together with fc-kernels' uploader:

```sh
KERNEL_BUILDS=../fc-kernels/builds KERNELS="<kernel version>" ./build.sh
../fc-kernels/scripts/upload-to-gcs.sh --builds ../fc-kernels/builds --hash <commit the kernel was built from> --deployment <name>
```

Existing objects are never overwritten, and templates record the initramfs
sha256, so a changed initramfs ships under a new kernel version name.
