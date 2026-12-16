#!/bin/sh
# Exercise both paths without mounting a filesystem or touching a block device.
set -eu
cd "$(dirname "$0")/.."
. ./src/e2b-init.sh
. ./src/seal.sh
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
CMDLINE_FILE=$tmp/cmd
DEV_DIR=$tmp/dev
ROOT_DIR=$tmp/layers
SEAL_DIR=$tmp/seal
WRITABLE_DEV=$DEV_DIR/vda
DEVICE_WAIT_TENTHS=0
mkdir -p "$DEV_DIR" "$SEAL_DIR/src/upper" "$SEAL_DIR/src/work"
touch "$DEV_DIR/vda" "$DEV_DIR/vdb" "$DEV_DIR/pmem0" "$DEV_DIR/pmem1"
uuid=12345678-1234-1234-1234-123456789abc
token=1234567890abcdef1234567890abcdef
printf E2BSEAL1%s "$token" >"$DEV_DIR/vdb"
trace=$tmp/log
is_blockdev() { test -f "$1"; }
erofs_uuid() { case "$1" in *0) echo "$uuid";; *) echo "0${uuid#?}";; esac; }
emit() { echo "$1" >>"$trace"; }
reboot() { echo reboot >>"$trace"; }
mount() { echo "mount $*" >>"$trace"; }
umount() { echo "umount $*" >>"$trace"; }
run_mkfs() { echo "mkfs $*" >>"$trace"; }
seal_tool() {
 echo "$*" >>"$trace"
 [ "$1" != inspect ] || echo 4096
 [ "$1" != "$broken" ]
}
run() {
 echo "e2b.root=seal e2b.seal=$1 e2b.seal.token=$token e2b.seal.uuid=$uuid e2b.layout=1 $2" >"$CMDLINE_FILE"
 rm -rf "$SEAL_DIR/fresh"
 : >"$trace"
 (parse_cmdline; seal_main) || true
 grep -qx reboot "$trace"
}
broken=
run base ""
grep -q "^clean " "$trace"
grep -q "code=OK bytes=4096" "$trace"
layers="e2b.layers=layer0:$uuid,layer1:0${uuid#?}"
run delta "$layers"
grep -q "lowerdir=$ROOT_DIR/layer1:$ROOT_DIR/layer0," "$trace"
awk '/^diff /{d=NR} /^umount /{u=NR} /^unxattr /{x=NR} /remount,ro/{r=NR} /^mkfs /{m=NR} /^flush /{f=NR} /code=OK/{o=NR} END{exit !(d && d<u && u<x && x<r && r<m && m<f && f<o)}' "$trace"
run base "e2b.seal.disk=1"
grep -q "code=SCRATCH_MISSING" "$trace"
printf E2BDISK1%s "$token" >"$DEV_DIR/vdc"
run base "e2b.seal.disk=1"
grep -q "^seed-upper $SEAL_DIR/src $SEAL_DIR/fresh/upper" "$trace"
grep -q "code=OK bytes=4096" "$trace"
run delta "$layers e2b.seal.disk=1"
grep -q "^seed-upper $SEAL_DIR/src/.e2b-seal-stage $SEAL_DIR/fresh/upper" "$trace"
grep -q "code=OK bytes=4096" "$trace"
rm "$DEV_DIR/vdc"
for broken in normalize clean inspect flush; do
 run base ""
 case "$broken" in
  flush) grep -q 'code=FLUSH_FAILED' "$trace" ;;
  inspect) grep -q 'code=MKFS_FAILED' "$trace" ;;
  *) grep -q 'code=DIFF_FAILED' "$trace" ;;
 esac
 if grep -q "code=OK" "$trace"; then exit 1; fi
done
broken=
cp "$DEV_DIR/vdb" "$DEV_DIR/vda"
run base ""
grep -q 'code=SCRATCH_MISSING' "$trace"
if grep -q '^mkfs ' "$trace"; then exit 1; fi
echo 'seal boot protocol passed'
