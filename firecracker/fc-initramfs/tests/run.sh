#!/bin/sh
# shellcheck shell=dash
# shellcheck disable=SC2030,SC2031 # each test runs in a subshell on purpose
# shellcheck disable=SC2034 # the overrides are read by the sourced library
#
# Unit tests for src/e2b-init.sh. Devices, /proc/mounts, the overlay module
# parameters and mount(8) are faked under a temp directory; nothing is mounted.
#
#   tests/run.sh                    # with the sh and tools on PATH
#   BUSYBOX=path/to/busybox tests/run.sh
#                                   # under busybox ash with only its applets,
#                                   # the way /init runs
set -u

HERE=$(cd "$(dirname "$0")" && pwd)
LIB=$HERE/../src/e2b-init.sh

if [ -n "${BUSYBOX:-}" ] && [ -z "${E2B_TEST_IN_BUSYBOX:-}" ]; then
	bin=$(mktemp -d)
	for a in $("$BUSYBOX" --list); do ln -s "$BUSYBOX" "$bin/$a"; done
	E2B_TEST_IN_BUSYBOX=1 PATH=$bin exec "$bin/sh" "$0" "$@"
fi

PASS=0
FAILED=0
T=

UUID0=e2b0a2a2-0000-4000-8000-000000000001
UUID1=e2b0a2a2-0000-4000-8000-000000000002

# setup prepares a fresh fake machine and sources the library.
setup() {
	T=$(mktemp -d)
	mkdir -p "$T/dev" "$T/params" "$T/run/e2b-root" "$T/newroot"
	: >"$T/mounts"
	: >"$T/console"
	: >"$T/calls"
	# shellcheck source=../src/e2b-init.sh
	. "$LIB"
	CMDLINE_FILE=$T/cmdline
	MOUNTS_FILE=$T/mounts
	OVERLAY_PARAMS=$T/params
	DEV_DIR=$T/dev
	CONSOLE=$T/console
	SERIAL=$T/no-serial
	ROOT_DIR=$T/run/e2b-root
	NEWROOT=$T/newroot
	WRITABLE_DEV=$T/dev/vda
	DAXCHECK=fake_daxcheck
	REBOOT_CMD="record reboot -f"
	SWITCH_ROOT=fake_switch_root
	FAIL_WAIT=0
	DEVICE_WAIT_TENTHS=1
	# Regular files stand in for block devices.
	is_blockdev() { [ -f "$1" ]; }
	printf 'N\n' >"$T/params/index"
	printf 'N\n' >"$T/params/metacopy"
	printf 'N\n' >"$T/params/redirect_dir"
}

record() { echo "$*" >>"$T/calls"; }

# fake_switch_root stands in for exec switch_root, which would replace the test.
fake_switch_root() {
	record "switch_root $*"
	# 7>&- 8>&- on the call must have closed the output descriptors for it.
	if { true >&7; } 2>/dev/null; then record "fd 7 leaked"; fi
	[ -z "${SWITCH_RETURNS:-}" ] || return 1
	exit 0
}

# le <value> <bytes> writes value as a little-endian integer.
le() {
	local v n
	v=$1 n=$2
	while [ "$n" -gt 0 ]; do
		printf '%b' "\\0$(printf '%o' $((v & 255)))"
		v=$((v >> 8))
		n=$((n - 1))
	done
}

# mk_elf <path> [interp] writes a 64-bit little-endian x86-64 ELF header with a
# PT_LOAD and, given interp, a PT_INTERP naming it; mode 0755.
mk_elf() {
	local n str
	str=${2:-}
	n=1
	[ -z "$str" ] || n=2
	{
		printf '\177ELF'
		le 2 1; le 1 1; le 1 1; le 0 9          # class, data, version, pad
		le 2 2; le 62 2; le 1 4; le 0 8         # e_type, e_machine, e_version, e_entry
		le 64 8; le 0 8; le 0 4                 # e_phoff, e_shoff, e_flags
		le 64 2; le 56 2; le "$n" 2; le 0 6     # e_ehsize, e_phentsize, e_phnum, e_sh*
		le 1 4; le 5 4; le 0 48                 # PT_LOAD
		if [ -n "$str" ]; then
			le 3 4; le 4 4; le 176 8; le 0 16    # PT_INTERP, p_offset 176
			le $((${#str} + 1)) 8; le 0 16        # p_filesz, p_memsz, p_align
			printf '%s' "$str"; le 0 1
		fi
	} >"$1"
	chmod 0755 "$1"
}

# fake_daxcheck passes unless the probe path contains "nodax".
fake_daxcheck() {
	record "daxcheck $*"
	case "$1" in *nodax*) return 1 ;; esac
	return 0
}

# mount records the call and appends what the kernel would list in /proc/mounts.
# EROFS_OPTS, OVERLAY_OPTS and DISK_OPTS let a test model the kernel dropping an option.
mount() {
	record "mount $*"
	if [ "$1" = --move ]; then
		[ "$1 $2" != "--move /${MOVE_FAIL:-none}" ] || return 1
		# What moving /dev does to the initramfs: /dev/console is gone from
		# the old path, the device itself lives on under the new root.
		[ "$2" != /dev ] || [ ! -e "$T/console" ] || mv "$T/console" "$T/console.moved"
	fi
	local t o src dst
	t='' o='' src='' dst=''
	while [ "$#" -gt 0 ]; do
		case "$1" in
		-t) t=$2; shift 2 ;;
		-o) o=$2; shift 2 ;;
		--bind | --move) shift ;;
		*) if [ -z "$src" ]; then src=$1; else dst=$1; fi; shift ;;
		esac
	done
	case "$t" in
	erofs) o=${EROFS_OPTS:-ro,relatime,dax=always} ;;
	ext4) o=${DISK_OPTS:-rw,relatime,discard} ;;
	overlay) o=${OVERLAY_OPTS:-rw,relatime,lowerdir=x,upperdir=y,workdir=z,redirect_dir=on} ;;
	esac
	[ -n "$t" ] && echo "$src $dst $t $o 0 0" >>"$T/mounts"
	return 0
}

# erofs_image <path> <uuid>: an image whose superblock carries the EROFS magic
# and the UUID, the rest zero.
erofs_image() {
	local hex o b
	hex=$(echo "$2" | tr -d '-')
	{
		head -c 1024 /dev/zero
		printf '\342\341\365\340'
		head -c 44 /dev/zero
		o=1
		while [ "$o" -le 32 ]; do
			b=$(echo "$hex" | cut -c"$o-$((o + 1))")
			printf '%b' "\\0$(printf '%03o' "0x$b")"
			o=$((o + 2))
		done
		head -c 3008 /dev/zero
	} >"$1"
}

# A K3 v1 writable disk and two layers, layer1 probed first.
machine() {
	: >"$T/dev/vda"
	mkdir -p "$ROOT_DIR/disk/upper" "$ROOT_DIR/disk/work" "$ROOT_DIR/disk/data"
	erofs_image "$T/dev/pmem0" "$UUID1"
	erofs_image "$T/dev/pmem1" "$UUID0"
	E2B_ROOT=overlay
	E2B_LAYOUT=1
	E2B_LAYERS=layer0:$UUID0,layer1:$UUID1
}

ok() {
	PASS=$((PASS + 1))
	echo "ok   $1"
}

not_ok() {
	FAILED=$((FAILED + 1))
	echo "FAIL $1: $2"
	[ -n "$T" ] && sed 's/^/     | /' "$T/console" "$T/calls"
}

# expect_fail <name> <code> <command...>: the command reports the code and reboots.
expect_fail() {
	local name code
	name=$1 code=$2
	shift 2
	if ("$@") >/dev/null 2>&1; then
		not_ok "$name" "succeeded, want $code"
		return
	fi
	if ! grep -q "^E2B_INITRAMFS_ERROR code=$code detail=." "$T/console"; then
		not_ok "$name" "no E2B_INITRAMFS_ERROR code=$code line"
		return
	fi
	if ! grep -qx "reboot -f" "$T/calls"; then
		not_ok "$name" "did not run reboot -f"
		return
	fi
	ok "$name"
}

# check <name> <command...>: the command succeeds.
check() {
	local name
	name=$1
	shift
	if ("$@"); then ok "$name"; else not_ok "$name" "failed"; fi
}

eq() {
	[ "$1" = "$2" ] && return 0
	echo "     want [$2]" >&2
	echo "     got  [$1]" >&2
	return 1
}

# ── command line ──────────────────────────────────────────────────────────────

t_cmdline_overlay() {
	echo "quiet init=/usr/sbin/init rootflags=discard e2b.root=overlay e2b.layout=1 e2b.layers=layer0:$UUID0,layer1:$UUID1 panic=1" >"$CMDLINE_FILE"
	parse_cmdline
	eq "$E2B_ROOT" overlay && eq "$E2B_LAYOUT" 1 && eq "$E2B_LAYERS" "layer0:$UUID0,layer1:$UUID1" &&
		eq "$INIT" /usr/sbin/init && eq "$SERIAL_ECHO" 1
}

t_cmdline_defaults() {
	echo "console=ttyS0 e2b.root=ext4 -- init=/bin/false e2b.root=overlay" >"$CMDLINE_FILE"
	parse_cmdline
	eq "$E2B_ROOT" ext4 && eq "$INIT" /sbin/init && eq "$E2B_LAYERS" "" && eq "$SERIAL_ECHO" 0
}

t_cmdline_no_glob() {
	: >"$T/dev/pmem7"
	echo "e2b.root=$T/dev/* init=/sbin/init" >"$CMDLINE_FILE"
	parse_cmdline
	eq "$E2B_ROOT" "$T/dev/*"
}

t_lowerdir() {
	E2B_LAYOUT=1 E2B_LAYERS=layer0:$UUID0,layer1:$UUID1,layer2:e2b0a2a2-0000-4000-8000-000000000003
	validate_overlay_params
	eq "$(lowerdir_of)" "$ROOT_DIR/layer2:$ROOT_DIR/layer1:$ROOT_DIR/layer0"
}

t_params_ok() {
	E2B_LAYOUT=1 E2B_LAYERS=layer0:$UUID0,layer1:$UUID1
	validate_overlay_params
}

params() {
	E2B_LAYOUT=$1 E2B_LAYERS=$2
	validate_overlay_params
}

nine_layers() {
	local i l
	l=
	i=1
	while [ "$i" -le 9 ]; do
		l="${l:+$l,}layer$i:e2b0a2a2-0000-4000-8000-00000000000$i"
		i=$((i + 1))
	done
	params 1 "$l"
}

# ── superblock UUID ───────────────────────────────────────────────────────────

t_uuid_read() {
	erofs_image "$T/img" "$UUID1"
	eq "$(erofs_uuid "$T/img")" "$UUID1"
}

t_uuid_bad_magic() {
	erofs_image "$T/img" "$UUID1"
	printf 'xxxx' | dd of="$T/img" bs=1 seek=1024 conv=notrunc 2>/dev/null
	! erofs_uuid "$T/img" >/dev/null
}

t_uuid_short() {
	head -c 1100 /dev/zero >"$T/img"
	! erofs_uuid "$T/img" >/dev/null
}

t_find_by_uuid() {
	machine
	eq "$(find_layer_dev "$UUID0")" "$T/dev/pmem1" && eq "$(find_layer_dev "$UUID1")" "$T/dev/pmem0" &&
		! find_layer_dev e2b0a2a2-0000-4000-8000-0000000000ff >/dev/null
}

dup_uuid() {
	machine
	erofs_image "$T/dev/pmem2" "$UUID0"
	find_layer_dev "$UUID0"
}

# ── option checks ─────────────────────────────────────────────────────────────

t_mount_opts_topmost() {
	echo "/dev/vda $T/x ext4 rw,a 0 0" >>"$MOUNTS_FILE"
	echo "/dev/vdb $T/x ext4 rw,b 0 0" >>"$MOUNTS_FILE"
	eq "$(mount_opts "$T/x" ext4)" rw,b && ! mount_opts "$T/x" erofs >/dev/null
}

t_ovl_effective() {
	eq "$(ovl_effective index rw,lowerdir=a)" off &&
		eq "$(ovl_effective redirect_dir rw,redirect_dir=on)" on &&
		printf 'Y\n' >"$OVERLAY_PARAMS/index" &&
		eq "$(ovl_effective index rw,lowerdir=a)" on &&
		eq "$(ovl_effective index rw,index=off)" off &&
		rm "$OVERLAY_PARAMS/metacopy" && ! ovl_effective metacopy rw >/dev/null
}

# ── whole overlay setup ───────────────────────────────────────────────────────

t_overlay_setup() {
	machine
	setup_overlay_root || return 1
	grep -qx "mount -t ext4 -o discard $T/dev/vda $ROOT_DIR/disk" "$T/calls" &&
		grep -qx "mount -t erofs -o ro,dax=always $T/dev/pmem1 $ROOT_DIR/layer0" "$T/calls" &&
		grep -qx "mount -t erofs -o ro,dax=always $T/dev/pmem0 $ROOT_DIR/layer1" "$T/calls" &&
		grep -qx "mount -t overlay overlay -o lowerdir=$ROOT_DIR/layer1:$ROOT_DIR/layer0,upperdir=$ROOT_DIR/disk/upper,workdir=$ROOT_DIR/disk/work,index=off,metacopy=off,redirect_dir=on $NEWROOT" "$T/calls" &&
		! grep -q noload "$T/calls" &&
		! grep -q -- "--bind" "$T/calls" &&
		! grep -q E2B_INITRAMFS_ERROR "$T/console"
}

t_overlay_probe() {
	machine
	mkdir -p "$ROOT_DIR/layer0/usr/bin"
	: >"$ROOT_DIR/layer0/usr/bin/envd"
	mount_layer layer0 "$UUID0" && grep -qx "daxcheck $ROOT_DIR/layer0/usr/bin/envd" "$T/calls"
}

t_data_binds() {
	machine
	DATA_DIRS_1="docker:/var/lib/docker containerd:/var/lib/containerd"
	mkdir -p "$ROOT_DIR/disk/data/docker"
	bind_data_dirs &&
		grep -qx "mount --bind $ROOT_DIR/disk/data/docker $NEWROOT/var/lib/docker" "$T/calls" &&
		! grep -q containerd "$T/calls"
}

layer_with_probe() {
	machine
	mkdir -p "$ROOT_DIR/layer0/nodax"
	: >"$ROOT_DIR/layer0/nodax/f"
	mount_layer layer0 "$UUID0"
}

no_discard() {
	machine
	DISK_OPTS=rw,relatime
	setup_overlay_root
}

no_dax() {
	machine
	EROFS_OPTS=ro,relatime
	setup_overlay_root
}

index_on() {
	machine
	printf 'Y\n' >"$OVERLAY_PARAMS/index"
	setup_overlay_root
}

missing_dir() {
	machine
	rmdir "$ROOT_DIR/disk/work"
	setup_overlay_root
}

missing_pmem() {
	machine
	rm "$T/dev/pmem1"
	setup_overlay_root
}

missing_disk() {
	machine
	rm "$T/dev/vda"
	setup_overlay_root
}

wrong_uuid() {
	machine
	E2B_LAYERS=layer0:$UUID0,layer1:e2b0a2a2-0000-4000-8000-0000000000ff
	setup_overlay_root
}

unknown_root() {
	E2B_ROOT=btrfs
	setup_root
}

no_root() {
	E2B_ROOT=
	setup_root
}

# ── new root init= checks ──────────────────────────────────────────────────────

newroot_init() {
	mkdir -p "$NEWROOT/sbin" "$NEWROOT/lib/systemd" "$NEWROOT/lib64" "$NEWROOT/bin"
	INIT=/sbin/init
}

t_init_static_elf() {
	newroot_init
	mk_elf "$NEWROOT/lib/systemd/systemd"
	ln -s /lib/systemd/systemd "$NEWROOT/sbin/init"
	check_init
}

t_init_interp_present() {
	newroot_init
	mk_elf "$NEWROOT/lib/systemd/systemd" /lib64/ld-linux-x86-64.so.2
	mk_elf "$NEWROOT/lib64/ld-linux.so"
	# The interpreter itself is reached through a relative link.
	ln -s ld-linux.so "$NEWROOT/lib64/ld-linux-x86-64.so.2"
	ln -s ../lib/systemd/systemd "$NEWROOT/sbin/init"
	check_init
}

t_init_script() {
	newroot_init
	mk_elf "$NEWROOT/bin/busybox"
	ln -s busybox "$NEWROOT/bin/sh"
	printf '#! /bin/sh -e\necho hi\n' >"$NEWROOT/sbin/init"
	chmod 0755 "$NEWROOT/sbin/init"
	check_init
}

t_resolve_against_newroot() {
	newroot_init
	mk_elf "$NEWROOT/lib/systemd/systemd"
	# Absolute targets resolve inside the new root, and .. stops at its top.
	ln -s /../../lib/systemd/systemd "$NEWROOT/sbin/init"
	eq "$(resolve_in_root /sbin/init)" /lib/systemd/systemd &&
		eq "$(resolve_in_root /sbin/../lib/./systemd//systemd)" /lib/systemd/systemd
}

# script <path> <interpreter>: an executable #! script.
script() {
	printf '#!%s\n' "$2" >"$NEWROOT$1"
	chmod 0755 "$NEWROOT$1"
}

t_init_two_script_levels() {
	newroot_init
	mk_elf "$NEWROOT/bin/busybox"
	script /bin/a /bin/busybox
	script /bin/b /bin/a
	script /sbin/init /bin/b
	check_init
}

# init and 4 interpreter scripts: the most the kernel runs.
t_init_script_chain_at_limit() {
	newroot_init
	mk_elf "$NEWROOT/bin/busybox"
	script /bin/s1 /bin/busybox
	script /bin/s2 /bin/s1
	script /bin/s3 /bin/s2
	script /bin/s4 /bin/s3
	script /sbin/init /bin/s4
	check_init
}

init_script_chain_too_long() {
	newroot_init
	mk_elf "$NEWROOT/bin/busybox"
	script /bin/s1 /bin/busybox
	script /bin/s2 /bin/s1
	script /bin/s3 /bin/s2
	script /bin/s4 /bin/s3
	script /bin/s5 /bin/s4
	script /sbin/init /bin/s5
	switch_to_newroot
}

init_script_loop() {
	newroot_init
	script /bin/a /bin/b
	script /bin/b /bin/a
	script /sbin/init /bin/a
	switch_to_newroot
}

init_dangling() {
	newroot_init
	ln -s /lib/systemd/systemd "$NEWROOT/sbin/init"
	switch_to_newroot
}

init_loop() {
	newroot_init
	ln -s /sbin/init2 "$NEWROOT/sbin/init"
	ln -s /sbin/init "$NEWROOT/sbin/init2"
	switch_to_newroot
}

init_directory() {
	newroot_init
	mkdir -p "$NEWROOT/sbin/init"
	switch_to_newroot
}

init_not_executable() {
	newroot_init
	mk_elf "$NEWROOT/sbin/init"
	chmod 0644 "$NEWROOT/sbin/init"
	switch_to_newroot
}

init_missing_interp() {
	newroot_init
	mk_elf "$NEWROOT/sbin/init" /lib64/ld-linux-x86-64.so.2
	switch_to_newroot
}

init_dangling_interp() {
	newroot_init
	mk_elf "$NEWROOT/sbin/init" /lib64/ld-linux-x86-64.so.2
	ln -s /lib64/gone.so "$NEWROOT/lib64/ld-linux-x86-64.so.2"
	switch_to_newroot
}

init_script_missing_interp() {
	newroot_init
	printf '#!/bin/bash\n' >"$NEWROOT/sbin/init"
	chmod 0755 "$NEWROOT/sbin/init"
	switch_to_newroot
}

init_unknown_format() {
	newroot_init
	printf 'MZ\0\0' >"$NEWROOT/sbin/init"
	chmod 0755 "$NEWROOT/sbin/init"
	switch_to_newroot
}

# ── switch ────────────────────────────────────────────────────────────────────

t_switch_ok() {
	newroot_init
	mk_elf "$NEWROOT/sbin/init"
	open_outputs
	(switch_to_newroot) || return 1
	grep -qx "switch_root $NEWROOT /sbin/init" "$T/calls" &&
		grep -qx -- "mount --move /run $NEWROOT/run" "$T/calls" &&
		! grep -q "fd 7 leaked" "$T/calls" &&
		grep -q "^E2B_INITRAMFS switch_root" "$T/console.moved"
}

# After /dev has moved, a failing move must still reach the console through the
# descriptor opened before.
move_fails_after_dev() {
	newroot_init
	mk_elf "$NEWROOT/sbin/init"
	open_outputs
	MOVE_FAIL=proc
	switch_to_newroot
}

t_move_failure_line() {
	(move_fails_after_dev) >/dev/null 2>&1 && return 1
	grep -q "^E2B_INITRAMFS_ERROR code=MOUNT_FAILED detail=move /proc" "$T/console.moved" &&
		grep -qx "reboot -f" "$T/calls"
}

switch_returns() {
	newroot_init
	mk_elf "$NEWROOT/sbin/init"
	open_outputs
	SWITCH_RETURNS=1
	switch_to_newroot
}

t_switch_return_line() {
	(switch_returns) >/dev/null 2>&1 && return 1
	grep -q "^E2B_INITRAMFS_ERROR code=MOUNT_FAILED detail=switch_root .* did not start" "$T/console.moved" &&
		grep -qx "reboot -f" "$T/calls"
}

# ── layer list ────────────────────────────────────────────────────────────────

t_layer_list() {
	E2B_LAYOUT=1 E2B_LAYERS=layer0:$UUID0,layer1:$UUID1
	validate_overlay_params
	eq "$LAYERS" "layer0:$UUID0 layer1:$UUID1" && eq "$LAYER_COUNT" 2
}

no_init() {
	INIT=/sbin/init
	switch_to_newroot
}

relative_init() {
	INIT=sbin/init
	switch_to_newroot
}

t_fail_line() {
	(fail DAX_OFF "layer0: two
lines") >/dev/null 2>&1
	eq "$(cat "$T/console")" "E2B_INITRAMFS_ERROR code=DAX_OFF detail=layer0: two lines " &&
		eq "$(cat "$T/calls")" "reboot -f"
}

t_serial_echo() {
	: >"$T/serial"
	SERIAL=$T/serial
	# A regular file is not a character device, so nothing goes there.
	log hello
	eq "$(cat "$T/console")" "E2B_INITRAMFS hello" && eq "$(cat "$T/serial")" ""
}

run() {
	setup
	"$@"
	rm -rf "$T"
	T=
}

run check "cmdline: overlay parameters and init=" t_cmdline_overlay
run check "cmdline: defaults, console=ttyS0, stops at --" t_cmdline_defaults
run check "cmdline: no globbing" t_cmdline_no_glob
run check "lowerdir is top -> bottom" t_lowerdir
run check "params: valid" t_params_ok
run expect_fail "params: unknown layout" LAYOUT_UNKNOWN params 2 "layer0:$UUID0"
run expect_fail "params: no layout" LAYOUT_UNKNOWN params "" "layer0:$UUID0"
run expect_fail "params: no layers" LAYOUT_UNKNOWN params 1 ""
run expect_fail "params: entry without uuid" LAYOUT_UNKNOWN params 1 "layer0"
run expect_fail "params: uppercase uuid" LAYOUT_UNKNOWN params 1 "layer0:E2B0A2A2-0000-4000-8000-000000000001"
run expect_fail "params: bad id" LAYOUT_UNKNOWN params 1 "layer_0:$UUID0"
run expect_fail "params: repeated uuid" LAYOUT_UNKNOWN params 1 "layer0:$UUID0,layer1:$UUID0"
run expect_fail "params: repeated id" LAYOUT_UNKNOWN params 1 "layer0:$UUID0,layer0:$UUID1"
run expect_fail "params: nine layers" LAYOUT_UNKNOWN nine_layers
run expect_fail "root: unknown e2b.root" LAYOUT_UNKNOWN unknown_root
run expect_fail "root: no e2b.root" LAYOUT_UNKNOWN no_root
run check "uuid: read from the superblock" t_uuid_read
run check "uuid: wrong magic" t_uuid_bad_magic
run check "uuid: image too short" t_uuid_short
run check "uuid: device found by uuid, not by number" t_find_by_uuid
run expect_fail "uuid: two devices with one uuid" UUID_MISMATCH dup_uuid
run check "mounts: topmost entry wins" t_mount_opts_topmost
run check "overlay: effective index/metacopy/redirect_dir" t_ovl_effective
run check "overlay: full setup mounts what K3/K4 say" t_overlay_setup
run check "overlay: statx probe on a known file" t_overlay_probe
run check "data/: manifest entries are bind-mounted" t_data_binds
run expect_fail "dax: statx reports no DAX" DAX_OFF layer_with_probe
run expect_fail "dax: kernel dropped dax=always" DAX_OFF no_dax
run expect_fail "disk: mounted without discard" MOUNT_FAILED no_discard
run expect_fail "overlay: index=on from the module default" MOUNT_FAILED index_on
run expect_fail "disk: no work/" LAYOUT_UNKNOWN missing_dir
run expect_fail "devices: a pmem device is missing" DEVICE_MISSING missing_pmem
run expect_fail "devices: no writable disk" DEVICE_MISSING missing_disk
run expect_fail "devices: no device has the uuid" UUID_MISMATCH wrong_uuid
run expect_fail "params: only a comma" LAYOUT_UNKNOWN params 1 ","
run expect_fail "params: leading comma" LAYOUT_UNKNOWN params 1 ",layer0:$UUID0"
run expect_fail "params: trailing comma" LAYOUT_UNKNOWN params 1 "layer0:$UUID0,"
run expect_fail "params: empty item in the middle" LAYOUT_UNKNOWN params 1 "layer0:$UUID0,,layer1:$UUID1"
run expect_fail "params: glob characters" LAYOUT_UNKNOWN params 1 "*"
run check "params: one checked list for count, mounts and lowerdir" t_layer_list
run check "init: static ELF through an absolute link" t_init_static_elf
run check "init: ELF interpreter present through a relative link" t_init_interp_present
run check "init: #! script with an interpreter in the new root" t_init_script
run check "init: links resolve against the new root" t_resolve_against_newroot
run check "init: two levels of #! scripts" t_init_two_script_levels
run check "init: #! chain at the kernel limit" t_init_script_chain_at_limit
run expect_fail "init: #! chain over the kernel limit" MOUNT_FAILED init_script_chain_too_long
run expect_fail "init: #! chain loops" MOUNT_FAILED init_script_loop
run expect_fail "init: dangling link" MOUNT_FAILED init_dangling
run expect_fail "init: link loop" MOUNT_FAILED init_loop
run expect_fail "init: a directory" MOUNT_FAILED init_directory
run expect_fail "init: not executable" MOUNT_FAILED init_not_executable
run expect_fail "init: ELF interpreter missing" MOUNT_FAILED init_missing_interp
run expect_fail "init: ELF interpreter is a dangling link" MOUNT_FAILED init_dangling_interp
run expect_fail "init: #! interpreter missing" MOUNT_FAILED init_script_missing_interp
run expect_fail "init: neither ELF nor script" MOUNT_FAILED init_unknown_format
run check "switch: moves, closes 7 and 8, execs switch_root" t_switch_ok
run check "switch: a move after /dev still reports on the console" t_move_failure_line
run check "switch: switch_root returning is reported" t_switch_return_line
run expect_fail "switch: no init in the new root" MOUNT_FAILED no_init
run expect_fail "switch: relative init=" MOUNT_FAILED relative_init
run check "fail: one line, then reboot -f" t_fail_line
run check "log: no serial copy when ttyS0 is not a char device" t_serial_echo

echo "$PASS passed, $FAILED failed"
[ "$FAILED" -eq 0 ]
