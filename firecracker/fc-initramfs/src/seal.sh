# shellcheck shell=dash
# Loaded only in initramfs-seal. The build guest never runs template programs.
SEAL_DIR=/run/e2b-seal
SEAL_UUID=
SEAL_TOKEN=
SEAL_MODE=
SCRATCH=
SOURCE=
FRESH=
WANT_DISK=0

seal_tool() { /bin/e2b-seal "$@"; }
run_mkfs() { /bin/mkfs.erofs -b 4096 -Enoinline_data -U "$SEAL_UUID" "$SCRATCH" "$1"; }

seal_abort() {
	local code
	code=$1
	if [ "${2:-}" = 28 ]; then code=NO_SPACE; fi
	emit "E2B_SEAL_RESULT token=$SEAL_TOKEN code=$code"
	reboot -f
	exit 1
}

# Map validation failures in the shared layer lookup to the seal protocol.
fail() { seal_abort UUID_MISMATCH; }

seal_devices() {
	local dev i marker
	i=0
	while [ "$i" -lt "$DEVICE_WAIT_TENTHS" ]; do
		if is_blockdev "$DEV_DIR/vda" && is_blockdev "$DEV_DIR/vdb"; then
			if [ "$WANT_DISK" = 0 ] || is_blockdev "$DEV_DIR/vdc"; then break; fi
		fi
		sleep 0.1
		i=$((i + 1))
	done
	for dev in "$DEV_DIR"/vd?; do
		is_blockdev "$dev" || continue
		marker=$(dd if="$dev" bs=1 count=40 2>/dev/null) || seal_abort SCRATCH_MISSING
		if [ "$marker" = "E2BSEAL1$SEAL_TOKEN" ]; then
			[ -z "$SCRATCH" ] || seal_abort SCRATCH_MISSING
			SCRATCH=$dev
		elif [ "$marker" = "E2BDISK1$SEAL_TOKEN" ]; then
			[ "$WANT_DISK" = 1 ] && [ -z "$FRESH" ] || seal_abort SCRATCH_MISSING
			FRESH=$dev
		else
			[ -z "$SOURCE" ] || seal_abort SCRATCH_MISSING
			SOURCE=$dev
		fi
	done
	[ "$WANT_DISK" = 0 ] || [ -n "$FRESH" ] || seal_abort SCRATCH_MISSING
	[ -n "$SOURCE" ] && [ -n "$SCRATCH" ] || seal_abort SCRATCH_MISSING
}

seal_delta() {
	local lower merged opts ent dir dev chain list
	merged=$SEAL_DIR/merged
	list=$SEAL_DIR/unxattr.list
	opts=index=off,metacopy=off,redirect_dir=on
	for dir in "$src/upper" "$src/work"; do
		[ -d "$dir" ] && [ ! -L "$dir" ] || seal_abort SOURCE_MOUNT_FAILED
	done
	validate_overlay_params
	wait_for_devices "$LAYER_COUNT"
	for ent in $LAYERS; do
		dir=$ROOT_DIR/${ent%%:*}
		mkdir -p "$dir" || seal_abort SOURCE_MOUNT_FAILED
		dev=$(find_layer_dev "${ent#*:}") || seal_abort UUID_MISMATCH
		mount -t erofs -o ro "$dev" "$dir" || seal_abort SOURCE_MOUNT_FAILED
	done
	chain=$(lowerdir_of)
	lower=$chain
	if [ "$LAYER_COUNT" -gt 1 ]; then
		lower=$SEAL_DIR/lower
		mount -t overlay -o "ro,lowerdir=$chain,$opts" overlay "$lower" || seal_abort SOURCE_MOUNT_FAILED
	fi
	mount -t overlay -o "lowerdir=$chain,upperdir=$src/upper,workdir=$src/work,$opts" overlay "$merged" || seal_abort SOURCE_MOUNT_FAILED
	seal_tool normalize "$merged" || seal_abort DIFF_FAILED "$?"
	seal_tool diff "$merged" "$lower" "$src/upper" "$stage" "$list" || seal_abort DIFF_FAILED "$?"
	umount "$merged" || seal_abort DIFF_FAILED
	if [ "$LAYER_COUNT" -gt 1 ]; then
		umount "$lower" || seal_abort DIFF_FAILED
	fi
	seal_tool unxattr "$list" || seal_abort DIFF_FAILED
}

seal_main() {
	local a src stage size
	set -f
	# shellcheck disable=SC2013
	for a in $(cat "$CMDLINE_FILE"); do
		case "$a" in
		--) break ;;
		e2b.seal=*) SEAL_MODE=${a#*=} ;;
		e2b.seal.disk=1) WANT_DISK=1 ;;
		e2b.seal.uuid=*) SEAL_UUID=${a#*=} ;;
		e2b.seal.token=*) SEAL_TOKEN=${a#*=} ;;
		esac
	done
	set +f
	echo "$SEAL_TOKEN" | grep -Eq '^[0-9a-f]{32}$' || seal_abort SCRATCH_MISSING
	[ "$E2B_ROOT" = seal ] && valid_uuid "$SEAL_UUID" || seal_abort UUID_MISMATCH
	seal_devices
	src=$SEAL_DIR/src
	mkdir -p "$src" "$SEAL_DIR/merged" "$SEAL_DIR/lower" || seal_abort SOURCE_MOUNT_FAILED
	mount -t ext4 -o rw,nodev,nosuid,noexec "$SOURCE" "$src" || seal_abort SOURCE_MOUNT_FAILED
	case "$SEAL_MODE" in
	base)
		[ -z "$E2B_LAYERS" ] || seal_abort UUID_MISMATCH
		seal_tool normalize "$src" || seal_abort DIFF_FAILED "$?"
		seal_tool clean "$src" || seal_abort DIFF_FAILED "$?"
		stage=$src ;;
	delta)
		stage=$src/.e2b-seal-stage
		seal_delta ;;
	*) seal_abort DIFF_FAILED ;;
	esac
	mount -t ext4 -o remount,ro "$SOURCE" "$src" || seal_abort SOURCE_MOUNT_FAILED
	if [ "$WANT_DISK" = 1 ]; then
		mkdir -p "$SEAL_DIR/fresh" || seal_abort SOURCE_MOUNT_FAILED
		mount -t ext4 -o rw,nodev,nosuid,noexec "$FRESH" "$SEAL_DIR/fresh" || seal_abort SOURCE_MOUNT_FAILED
		mkdir "$SEAL_DIR/fresh/upper" "$SEAL_DIR/fresh/work" "$SEAL_DIR/fresh/data" || seal_abort DIFF_FAILED
		seal_tool seed-upper "$stage" "$SEAL_DIR/fresh/upper" || seal_abort DIFF_FAILED "$?"
		umount "$SEAL_DIR/fresh" || seal_abort FLUSH_FAILED
		seal_tool flush "$FRESH" || seal_abort FLUSH_FAILED
	fi
	run_mkfs "$stage" || seal_abort MKFS_FAILED "$?"
	size=$(seal_tool inspect "$SCRATCH" "$SEAL_UUID") || seal_abort MKFS_FAILED
	seal_tool flush "$SCRATCH" || seal_abort FLUSH_FAILED
	emit "E2B_SEAL_RESULT token=$SEAL_TOKEN code=OK bytes=$size"
	reboot -f
	exit 0
}
