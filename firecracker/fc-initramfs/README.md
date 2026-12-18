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

## Offline sealing experiment (Linux, amd64)

Use a dedicated bare-metal test node with KVM. The lab driver only accepts a
quiescent regular file as input. It copies that disk into a disposable build
directory and boots an isolated guest without a NIC. It never mounts template
data on the host. Leave enough free disk space for the source copy, guest
scratch space, a padded layer and the optional fresh disk.

Build a static erofs-utils 1.7.1 with libtool's `make LDFLAGS=-all-static`.
The default SHA-256 matches the original lab binary. For a separate reviewed
build set `MKFS_EROFS_SHA256` to its pinned digest. From the repository root:

```sh
make -C firecracker/fc-initramfs seal MKFS_EROFS_BIN=/path/to/static/mkfs.erofs
(cd packages/orchestrator && go build -o /path/to/e2b-seal-lab ./cmd/e2b-seal-lab)
```

The runtime image remains `initramfs`. The sealing guest uses `initramfs-seal`.
Given absolute paths for FC, the kernel, the sealing image and the layer store,
run the following on the test node with disposable output paths:

```sh
seal_layer() {
  /path/to/e2b-seal-lab -fc "$FC" -kernel "$KERNEL" -initrd "$SEAL_INITRD" \
    -store "$STORE" -scope "$TEAM" "$@"
}
seal_layer -build "$BASE_ID" -source "$FROZEN_EXT4" -disk base.ext4 > base.json
# Boot the base layer with a copy of base.ext4 and the runtime initramfs.
# After the build steps, supply a consistent offline copy of that writable disk.
seal_layer -build "$STEP_ID" -source "$FROZEN_UPPER" -parent base.json -disk final.ext4 > final.json
```

Each invocation needs a unique build ID. The output JSON is a lab chain in
bottom-to-top order. It includes the local path, EROFS UUID, scope, padded
length and SHA-256 for each layer. Use the runtime initramfs with one read-only
pmem device per entry and matching `e2b.layers=layer0:<uuid>,layer1:<uuid>`.
Use a fresh disk output path. Its virtual length equals the source disk length.
The driver validates existing layers in the same scope, caps the chain at eight
devices and 7522 MiB, and rejects invalid or duplicate result lines. Failed
runs can leave an unreferenced verified layer in the test store.

The lab chain is local to the node. Template-manager still uses its static
input format. This tool does not register a build, take a freeze checkpoint,
upload to object storage or verify a restored production template.

### Bare-metal round trip

On a disposable Linux amd64 node with KVM, a pmem-capable Firecracker,
mkfs.ext4 and disk-backed TMPDIR, export absolute paths for `FC`, `KERNEL`,
`BUSYBOX_BIN` (the pinned static build), `RUNTIME_INITRD` and `SEAL_INITRD`.
From `packages/orchestrator`, run

```sh
go test -p 1 -parallel 1 -count=1 -timeout 12m -tags seal_kvm -v -run '^TestSealKVMRoundtrip$' ./cmd/e2b-seal-lab
```

The test formats a small host-generated ext4 fixture, seals it in a VM, then
boots the resulting layer and fresh disk with the runtime initramfs. Two more
seal/boot cycles exercise one and two parent layers. The guest checks DAX,
removals, directory renames, hard-link splitting on copy-up, symlinks,
root mtime and permissions. The host never mounts guest-generated disks.
This test requires real KVM and runs only with the build tag. It covers
offline disks, leaving orchestrator snapshot and reboot validation separate.
