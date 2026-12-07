# shellcheck shell=dash
#
# E2B initramfs: assembles the guest root before handing over to the real init.
# Sourced by /init; tests source it directly and override the paths below.
#
# Kernel command line (W0 K4):
#   e2b.root=overlay e2b.layout=1 e2b.layers=layer0:<fs_uuid>[,layer1:<fs_uuid>...]
#       EROFS layers on virtio-pmem, listed bottom -> top, under an overlay whose
#       upper and work directories live on the ext4 writable disk /dev/vda (K3).
#   e2b.root=ext4
#       /dev/vda is the root filesystem itself.
#   init=<path>
#       What to exec in the new root; /sbin/init when absent.
#
# Any failure prints one line
#   E2B_INITRAMFS_ERROR code=<DEVICE_MISSING|UUID_MISMATCH|DAX_OFF|MOUNT_FAILED|LAYOUT_UNKNOWN> detail=<text>
# and runs reboot -f. With the orchestrator's reboot=k the guest reset makes
# Firecracker exit; poweroff -f would leave the guest halted and FC running.

E2B_INITRAMFS_VERSION=1

# Paths. They are plain assignments so the kernel command line, which reaches /init
# as environment variables, cannot redirect them.
CMDLINE_FILE=/proc/cmdline
MOUNTS_FILE=/proc/mounts
OVERLAY_PARAMS=/sys/module/overlay/parameters
DEV_DIR=/dev
CONSOLE=/dev/console
SERIAL=/dev/ttyS0
ROOT_DIR=/run/e2b-root
NEWROOT=/newroot
WRITABLE_DEV=/dev/vda
DAXCHECK=/bin/daxcheck
REBOOT_CMD="reboot -f"
SWITCH_ROOT="exec switch_root"
FAIL_WAIT=5
# Tenths of a second to wait for the block devices to be probed.
DEVICE_WAIT_TENTHS=50

MAX_LAYERS=8
MAX_SYMLINKS=40
# Scripts a #! chain may hold before the ELF that runs it: the kernel's
# exec_binprm (fs/exec.c, Linux 5.1 and later) gives up with ELOOP once it has
# rewritten the program more than 5 times, so init plus 4 levels of script
# interpreters.
MAX_SCRIPTS=5
# Resolved paths already seen in the current #! chain, space-separated.
EXEC_CHAIN=
SUPPORTED_LAYOUTS="1"
# K3 data/ manifest per layout version: space-separated name:path entries, each
# disk/data/<name> bind-mounted at <path> in the new root. Layout v1 has none.
# shellcheck disable=SC2034 # read through eval in bind_data_dirs
DATA_DIRS_1=""

E2B_ROOT=
E2B_LAYOUT=
E2B_LAYERS=
INIT=/sbin/init
# The error line has to reach the serial log the orchestrator keeps. Production
# boots have no console=, so /dev/console is not the UART; write there too unless
# the console already is ttyS0.
SERIAL_ECHO=1
# Descriptors 7 (console) and 8 (UART) once open_outputs has run. Held open, they
# keep working after /dev is moved into the new root.
CONSOLE_FD=
SERIAL_FD=
# The validated e2b.layers, space-separated id:uuid, bottom -> top, and its length.
LAYERS=
LAYER_COUNT=0

# open_outputs opens the console and the UART on descriptors of their own. A
# failed redirection on exec would end the shell, so each is tried in a subshell
# first.
open_outputs() {
	if (exec 7>>"$CONSOLE") 2>/dev/null; then
		exec 7>>"$CONSOLE"
		CONSOLE_FD=7
	fi
	if [ "$SERIAL_ECHO" = 1 ] && [ -c "$SERIAL" ] && (exec 8>>"$SERIAL") 2>/dev/null; then
		exec 8>>"$SERIAL"
		SERIAL_FD=8
	fi
}

emit() {
	if [ -n "$CONSOLE_FD" ]; then
		echo "$1" >&7 2>/dev/null
	else
		echo "$1" >"$CONSOLE" 2>/dev/null
	fi
	if [ -n "$SERIAL_FD" ]; then
		echo "$1" >&8 2>/dev/null
	elif [ -z "$CONSOLE_FD" ] && [ "$SERIAL_ECHO" = 1 ] && [ -c "$SERIAL" ]; then
		echo "$1" >"$SERIAL" 2>/dev/null
	fi
	return 0
}

log() {
	emit "E2B_INITRAMFS $*"
}

# fail <code> <detail>
fail() {
	emit "E2B_INITRAMFS_ERROR code=$1 detail=$(echo "$2" | tr '\n' ' ')"
	sync
	$REBOOT_CMD
	sleep "$FAIL_WAIT"
	exit 1
}

is_blockdev() {
	[ -b "$1" ]
}

parse_cmdline() {
	local a
	set -f
	# shellcheck disable=SC2013 # the command line is whitespace-separated words
	for a in $(cat "$CMDLINE_FILE"); do
		case "$a" in
		--) break ;;
		e2b.root=*) E2B_ROOT=${a#e2b.root=} ;;
		e2b.layout=*) E2B_LAYOUT=${a#e2b.layout=} ;;
		e2b.layers=*) E2B_LAYERS=${a#e2b.layers=} ;;
		init=*) INIT=${a#init=} ;;
		console=ttyS0*) SERIAL_ECHO=0 ;;
		esac
	done
	set +f
}

valid_uuid() {
	echo "$1" | grep -Eq '^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$'
}

valid_layer_id() {
	echo "$1" | grep -Eq '^[A-Za-z0-9-]+$'
}

# validate_overlay_params checks e2b.layout and e2b.layers before any device is
# touched, and leaves the checked list in LAYERS and LAYER_COUNT. Everything
# after this reads only those two.
validate_overlay_params() {
	local ok l ent id uuid n seen list
	ok=
	for l in $SUPPORTED_LAYOUTS; do
		[ "$E2B_LAYOUT" = "$l" ] && ok=1
	done
	[ -n "$ok" ] || fail LAYOUT_UNKNOWN "e2b.layout=$E2B_LAYOUT"
	[ -n "$E2B_LAYERS" ] || fail LAYOUT_UNKNOWN "e2b.layers is empty"
	# Word splitting would drop empty items silently.
	case ",$E2B_LAYERS," in
	*,,*) fail LAYOUT_UNKNOWN "e2b.layers has an empty item: $E2B_LAYERS" ;;
	esac

	n=0
	seen=" "
	list=
	set -f
	for ent in $(echo "$E2B_LAYERS" | tr ',' ' '); do
		id=${ent%%:*}
		uuid=${ent#*:}
		[ "$id" != "$ent" ] || fail LAYOUT_UNKNOWN "e2b.layers entry $ent has no uuid"
		valid_layer_id "$id" || fail LAYOUT_UNKNOWN "e2b.layers id $id"
		valid_uuid "$uuid" || fail LAYOUT_UNKNOWN "e2b.layers uuid $uuid of $id"
		case "$seen" in
		*" $id "* | *" $uuid "*) fail LAYOUT_UNKNOWN "e2b.layers repeats $ent" ;;
		esac
		seen="$seen$id $uuid "
		list="${list:+$list }$ent"
		n=$((n + 1))
	done
	set +f
	if [ "$n" -lt 1 ] || [ "$n" -gt "$MAX_LAYERS" ]; then
		fail LAYOUT_UNKNOWN "e2b.layers has $n layers, want 1 to $MAX_LAYERS"
	fi
	LAYERS=$list
	LAYER_COUNT=$n
}

# erofs_uuid <dev> prints the superblock UUID of an EROFS image. The superblock
# starts at byte 1024 with the magic e2e1f5e0 (0xE0F5E1E2 little endian); the UUID
# is 16 bytes at offset 48. busybox hexdump -s seeks, which a pipe does not
# support, so the offset is skipped with tail.
erofs_uuid() {
	local h
	h=$(dd if="$1" bs=4096 count=1 2>/dev/null | tail -c +1025 | head -c 64 | hexdump -v -e '1/1 "%02x"')
	[ "${#h}" -eq 128 ] || return 1
	[ "$(echo "$h" | cut -c1-8)" = e2e1f5e0 ] || return 1
	echo "$(echo "$h" | cut -c97-104)-$(echo "$h" | cut -c105-108)-$(echo "$h" | cut -c109-112)-$(echo "$h" | cut -c113-116)-$(echo "$h" | cut -c117-128)"
}

pmem_count() {
	local p n
	n=0
	for p in "$DEV_DIR"/pmem*; do
		is_blockdev "$p" && n=$((n + 1))
	done
	echo "$n"
}

# wait_for_devices <pmem count>: the writable disk and that many pmem devices.
wait_for_devices() {
	local i
	i=0
	while [ "$i" -lt "$DEVICE_WAIT_TENTHS" ]; do
		is_blockdev "$WRITABLE_DEV" && [ "$(pmem_count)" -ge "$1" ] && return 0
		sleep 0.1
		i=$((i + 1))
	done
	is_blockdev "$WRITABLE_DEV" || fail DEVICE_MISSING "writable disk $WRITABLE_DEV"
	[ "$(pmem_count)" -ge "$1" ] || fail DEVICE_MISSING "$(pmem_count) pmem devices, e2b.layers lists $1"
}

# find_layer_dev <uuid> prints the one pmem device whose EROFS superblock has that
# UUID. /dev/pmemN numbering follows probe order, not the layer order.
find_layer_dev() {
	local p found
	found=
	for p in "$DEV_DIR"/pmem*; do
		is_blockdev "$p" || continue
		[ "$(erofs_uuid "$p")" = "$1" ] || continue
		[ -z "$found" ] || fail UUID_MISMATCH "pmem devices $found and $p both have uuid $1"
		found=$p
	done
	[ -n "$found" ] || return 1
	echo "$found"
}

# mount_opts <mountpoint> <fstype> prints the options of the topmost such mount.
mount_opts() {
	awk -v m="$1" -v t="$2" '$2 == m && $3 == t { o = $4 } END { if (o == "") exit 1; print o }' "$MOUNTS_FILE"
}

has_opt() {
	case ",$1," in
	*",$2,"*) return 0 ;;
	esac
	return 1
}

# ovl_effective <name> <options> prints the value an overlay mount runs with.
# The kernel lists index, metacopy and redirect_dir only when they differ from the
# module defaults, so an absent option means the value in
# /sys/module/overlay/parameters.
ovl_effective() {
	local v
	v=$(echo "$2" | tr ',' '\n' | sed -n "s/^$1=//p" | tail -n 1)
	if [ -n "$v" ]; then
		echo "$v"
		return 0
	fi
	[ -r "$OVERLAY_PARAMS/$1" ] || return 1
	case "$(cat "$OVERLAY_PARAMS/$1")" in
	Y) echo on ;;
	N) echo off ;;
	*) return 1 ;;
	esac
}

# dax_probe <dir> prints a regular file of the layer to statx; nothing when the
# layer holds no regular file (a delta made only of whiteouts and directories).
dax_probe() {
	local f
	for f in usr/lib/systemd/systemd usr/bin/envd bin/busybox usr/bin/busybox; do
		if [ -f "$1/$f" ] && [ ! -L "$1/$f" ]; then
			echo "$1/$f"
			return 0
		fi
	done
	find "$1" -xdev -type f 2>/dev/null | head -n 1
}

# mount_layer <id> <uuid> mounts one layer read-only with DAX and checks DAX took.
mount_layer() {
	local dev mnt opts probe
	dev=$(find_layer_dev "$2") || fail UUID_MISMATCH "$1: no pmem device with erofs uuid $2"
	mnt=$ROOT_DIR/$1
	mkdir -p "$mnt" || fail MOUNT_FAILED "mkdir $mnt"
	mount -t erofs -o ro,dax=always "$dev" "$mnt" || fail MOUNT_FAILED "$1: erofs $dev on $mnt"

	# EROFS mounts without DAX, and drops dax=always from its options, when the
	# device has no DAX support or the block size is not the page size.
	opts=$(mount_opts "$mnt" erofs) || fail MOUNT_FAILED "$1: $mnt missing from mounts"
	has_opt "$opts" ro || fail MOUNT_FAILED "$1: $mnt is not read-only ($opts)"
	has_opt "$opts" dax=always || fail DAX_OFF "$1: $mnt options lack dax=always ($opts)"

	probe=$(dax_probe "$mnt")
	if [ -n "$probe" ]; then
		"$DAXCHECK" "$probe" >"$CONSOLE" 2>&1 || fail DAX_OFF "$1: STATX_ATTR_DAX=0 on $probe"
	else
		log "layer $1 has no regular file to statx"
	fi
	log "layer $1 dev=$dev uuid=$2 mounted ro,dax=always"
}

# lowerdir_of prints the overlay lowerdir: e2b.layers is bottom -> top, lowerdir
# is top -> bottom.
lowerdir_of() {
	local lower ent
	lower=
	for ent in $LAYERS; do
		lower=$ROOT_DIR/${ent%%:*}${lower:+:$lower}
	done
	echo "$lower"
}

mount_writable_disk() {
	local d opts
	mkdir -p "$ROOT_DIR/disk" || fail MOUNT_FAILED "mkdir $ROOT_DIR/disk"
	# discard and no noload: a filesystem-only reboot relies on ext4 replaying the
	# journal at mount time.
	mount -t ext4 -o discard "$WRITABLE_DEV" "$ROOT_DIR/disk" || fail MOUNT_FAILED "ext4 $WRITABLE_DEV on $ROOT_DIR/disk"
	opts=$(mount_opts "$ROOT_DIR/disk" ext4) || fail MOUNT_FAILED "$ROOT_DIR/disk missing from mounts"
	has_opt "$opts" discard || fail MOUNT_FAILED "writable disk mounted without discard ($opts)"
	for d in upper work data; do
		[ -d "$ROOT_DIR/disk/$d" ] || fail LAYOUT_UNKNOWN "writable disk has no $d/ (layout $E2B_LAYOUT)"
	done
}

mount_overlay_root() {
	local o opts v
	o="lowerdir=$(lowerdir_of),upperdir=$ROOT_DIR/disk/upper,workdir=$ROOT_DIR/disk/work,index=off,metacopy=off,redirect_dir=on"
	mount -t overlay overlay -o "$o" "$NEWROOT" || fail MOUNT_FAILED "overlay $o"
	opts=$(mount_opts "$NEWROOT" overlay) || fail MOUNT_FAILED "$NEWROOT missing from mounts"
	for v in index=off metacopy=off redirect_dir=on; do
		[ "$(ovl_effective "${v%%=*}" "$opts")" = "${v#*=}" ] || fail MOUNT_FAILED "overlay does not run with $v ($opts)"
	done
	log "overlay $o"
}

bind_data_dirs() {
	local entries ent name target
	eval "entries=\$DATA_DIRS_$E2B_LAYOUT"
	for ent in $entries; do
		name=${ent%%:*}
		target=${ent#*:}
		[ -d "$ROOT_DIR/disk/data/$name" ] || continue
		mkdir -p "$NEWROOT$target" || fail MOUNT_FAILED "mkdir $target"
		mount --bind "$ROOT_DIR/disk/data/$name" "$NEWROOT$target" || fail MOUNT_FAILED "bind data/$name on $target"
		log "bind data/$name on $target"
	done
}

setup_overlay_root() {
	local ent
	validate_overlay_params
	wait_for_devices "$LAYER_COUNT"
	mount_writable_disk
	for ent in $LAYERS; do
		mount_layer "${ent%%:*}" "${ent#*:}"
	done
	mount_overlay_root
	bind_data_dirs
}

setup_ext4_root() {
	wait_for_devices 0
	mount -t ext4 -o discard "$WRITABLE_DEV" "$NEWROOT" || fail MOUNT_FAILED "ext4 $WRITABLE_DEV on $NEWROOT"
}

setup_root() {
	case "$E2B_ROOT" in
	overlay) setup_overlay_root ;;
	ext4) setup_ext4_root ;;
	*) fail LAYOUT_UNKNOWN "e2b.root=$E2B_ROOT" ;;
	esac
}

# resolve_in_root <path> prints path as the new root will see it once it is /,
# every symlink followed against the new root, not the initramfs. It fails for a
# missing component, a dangling link or too many links.
resolve_in_root() {
	local p rest comp cand link resolved hops restart
	p=$1
	hops=0
	while :; do
		resolved=
		rest=${p#/}
		restart=
		while [ -n "$rest" ]; do
			comp=${rest%%/*}
			case "$rest" in
			*/*) rest=${rest#*/} ;;
			*) rest= ;;
			esac
			case "$comp" in
			'' | .) continue ;;
			..)
				resolved=${resolved%/*}
				continue
				;;
			esac
			cand=$resolved/$comp
			if [ -L "$NEWROOT$cand" ]; then
				hops=$((hops + 1))
				[ "$hops" -le "$MAX_SYMLINKS" ] || return 1
				link=$(readlink "$NEWROOT$cand") || return 1
				case "$link" in
				/*) p=$link${rest:+/$rest} ;;
				*) p=$resolved/$link${rest:+/$rest} ;;
				esac
				restart=1
				break
			fi
			[ -e "$NEWROOT$cand" ] || return 1
			resolved=$cand
		done
		[ -n "$restart" ] || break
	done
	echo "${resolved:-/}"
}

# u_at <file> <offset> <bytes> prints the little-endian unsigned integer there.
u_at() {
	od -An -t "u$3" -j "$2" -N "$3" "$1" | tr -d ' '
}

# elf_interp <file> prints the PT_INTERP of a 64-bit little-endian ELF, nothing
# for a static one. It returns 2 for other ELF classes, whose interpreter is not
# checked.
elf_interp() {
	local phoff phentsize phnum i off
	[ "$(u_at "$1" 4 1)" = 2 ] && [ "$(u_at "$1" 5 1)" = 1 ] || return 2
	phoff=$(u_at "$1" 32 8) && phentsize=$(u_at "$1" 54 2) && phnum=$(u_at "$1" 56 2) || return 1
	[ -n "$phoff" ] && [ -n "$phentsize" ] && [ -n "$phnum" ] || return 1
	[ "$phnum" -le 256 ] || return 1
	i=0
	while [ "$i" -lt "$phnum" ]; do
		off=$((phoff + i * phentsize))
		if [ "$(u_at "$1" "$off" 4)" = 3 ]; then
			# p_offset at +8, p_filesz at +32; the string ends in a NUL.
			tail -c +$(($(u_at "$1" $((off + 8)) 8) + 1)) "$1" | head -c $(($(u_at "$1" $((off + 32)) 8) - 1))
			return 0
		fi
		i=$((i + 1))
	done
}

# check_exec <name> <path in the new root> <scripts before it> fails unless the kernel can
# start the file: a regular executable that is an ELF whose interpreter exists in
# the new root, or a #! script whose interpreter passes the same check.
check_exec() {
	local f magic interp r rc
	f=$NEWROOT$2
	[ -f "$f" ] || fail MOUNT_FAILED "$1 ($2) is not a regular file in the new root"
	[ -x "$f" ] || fail MOUNT_FAILED "$1 ($2) is not executable"
	magic=$(head -c 4 "$f" | hexdump -v -e '1/1 "%02x"')
	case "$magic" in
	7f454c46)
		rc=0
		interp=$(elf_interp "$f") || rc=$?
		case "$rc" in
		0) ;;
		2)
			log "$1 is not a 64-bit little-endian ELF, interpreter not checked"
			return 0
			;;
		*) fail MOUNT_FAILED "$1 ($2) has unreadable ELF program headers" ;;
		esac
		[ -n "$interp" ] || return 0
		r=$(resolve_in_root "$interp") || fail MOUNT_FAILED "$1 ($2) needs the ELF interpreter $interp, missing in the new root"
		if [ ! -f "$NEWROOT$r" ] || [ ! -x "$NEWROOT$r" ]; then
			fail MOUNT_FAILED "$1 ($2) needs the ELF interpreter $interp, not an executable file in the new root"
		fi
		;;
	2321*)
		interp=$(head -n 1 "$f" | cut -c3- | awk '{ print $1 }')
		case " $EXEC_CHAIN " in
		*" $2 "*) fail MOUNT_FAILED "$1 ($2): the #! chain loops back to $2" ;;
		esac
		EXEC_CHAIN="$EXEC_CHAIN $2"
		[ "$3" -lt "$MAX_SCRIPTS" ] || fail MOUNT_FAILED "$1 ($2): the #! chain has more than $MAX_SCRIPTS scripts"
		case "$interp" in
		/*) ;;
		*) fail MOUNT_FAILED "$1 ($2) has no absolute #! interpreter" ;;
		esac
		r=$(resolve_in_root "$interp") || fail MOUNT_FAILED "$1 ($2) needs the interpreter $interp, missing in the new root"
		check_exec "interpreter $interp of $1" "$r" $(($3 + 1))
		;;
	*) fail MOUNT_FAILED "$1 ($2) is neither an ELF nor a #! script" ;;
	esac
}

# check_init fails unless init= can be executed in the new root. What it cannot
# see, such as a missing shared library or a corrupt ELF, fails after
# switch_root has replaced this shell: PID 1 exits, the kernel panics, and
# panic=1 resets the guest, so Firecracker still exits, without the
# E2B_INITRAMFS_ERROR line.
check_init() {
	local r
	case "$INIT" in
	/*) ;;
	*) fail MOUNT_FAILED "init=$INIT is not an absolute path" ;;
	esac
	r=$(resolve_in_root "$INIT") || fail MOUNT_FAILED "init=$INIT does not resolve in the new root"
	EXEC_CHAIN=
	check_exec "init=$INIT" "$r" 0
}

switch_to_newroot() {
	local m
	check_init
	for m in dev proc sys run; do
		mkdir -p "$NEWROOT/$m" 2>/dev/null
		mount --move "/$m" "$NEWROOT/$m" || fail MOUNT_FAILED "move /$m"
	done
	log "switch_root $NEWROOT $INIT"
	# 7>&- 8>&- keep the two descriptors from leaking into the real init.
	$SWITCH_ROOT "$NEWROOT" "$INIT" 7>&- 8>&-
	# A shell whose exec returns on failure gets here; busybox ash exits instead,
	# which ends PID 1 like the failures check_init cannot see.
	fail MOUNT_FAILED "switch_root $NEWROOT $INIT did not start"
}

main() {
	mkdir -p /proc /sys /dev /run "$NEWROOT"
	mount -t devtmpfs devtmpfs /dev || fail MOUNT_FAILED "devtmpfs on /dev"
	# The cpio carries no /dev/console node, so the kernel could not give /init a
	# console; take it from devtmpfs.
	# A failed redirection would end the shell, so only take it when it is there.
	[ -c /dev/console ] && exec </dev/console >/dev/console 2>&1
	mount -t proc proc /proc || fail MOUNT_FAILED "proc on /proc"
	mount -t sysfs sysfs /sys || fail MOUNT_FAILED "sysfs on /sys"
	mount -t tmpfs -o mode=0755,nosuid,nodev tmpfs /run || fail MOUNT_FAILED "tmpfs on /run"

	parse_cmdline
	open_outputs
	log "v$E2B_INITRAMFS_VERSION root=$E2B_ROOT layout=$E2B_LAYOUT layers=$E2B_LAYERS init=$INIT"

	setup_root
	switch_to_newroot
}
