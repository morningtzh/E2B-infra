package api

import (
	"bufio"
	"bytes"
	"os"

	"github.com/rs/zerolog"
)

const (
	// e2bRootDir is where the initramfs of an EROFS template mounts the writable
	// disk and the EROFS layers before switching to the overlay root.
	e2bRootDir = "/run/e2b-root"

	// writableDiskMountpoint is where the initramfs of an EROFS template mounts the
	// ext4 writable disk (W0 K3/K4). The overlay root's upperdir and workdir live on
	// it, so it is the only persisted filesystem in a filesystem-only snapshot of
	// such a sandbox.
	writableDiskMountpoint = e2bRootDir + "/disk"

	mountinfoPath = "/proc/self/mountinfo"
)

// freezeMountpoint picks the filesystem a filesystem-only pause freezes. An
// overlay root has no freeze support (FIFREEZE answers EOPNOTSUPP), so when / is
// overlayfs and the writable disk is mounted, the disk's ext4 is frozen instead.
// Anything else, including a mountinfo that cannot be read, keeps the rootfs.
func (a *API) freezeMountpoint(logger *zerolog.Logger) string {
	read := a.readMountinfo
	if read == nil {
		read = func() ([]byte, error) { return os.ReadFile(mountinfoPath) }
	}

	data, err := read()
	if err != nil {
		logger.Warn().Err(err).Msg("read mountinfo, freezing the rootfs")

		return rootfsMountpoint
	}

	return freezeMountpointFrom(data)
}

// freezeMountpointFrom applies the rule of freezeMountpoint to the contents of a
// /proc/<pid>/mountinfo file. When several mounts are stacked on /, the last one
// listed is the one on top, which is the root the process sees.
func freezeMountpointFrom(mountinfo []byte) string {
	var rootFstype string
	hasDisk := false

	sc := bufio.NewScanner(bytes.NewReader(mountinfo))
	for sc.Scan() {
		mountpoint, fstype, ok := parseMountinfoLine(sc.Bytes())
		if !ok {
			continue
		}

		switch mountpoint {
		case rootfsMountpoint:
			rootFstype = fstype
		case writableDiskMountpoint:
			hasDisk = true
		}
	}

	if rootFstype == "overlay" && hasDisk {
		return writableDiskMountpoint
	}

	return rootfsMountpoint
}

// parseMountinfoLine returns the mount point (field 5, still octal-escaped) and the
// filesystem type (the first field after the "-" separator) of a mountinfo line.
// See proc(5).
func parseMountinfoLine(line []byte) (mountpoint, fstype string, ok bool) {
	fields := bytes.Fields(line)
	if len(fields) < 7 {
		return "", "", false
	}

	for i := 6; i < len(fields)-1; i++ {
		if string(fields[i]) == "-" {
			return string(fields[4]), string(fields[i+1]), true
		}
	}

	return "", "", false
}

// thawAfterFailedFreeze thaws the writable disk when freezing it failed, so a
// half-finished freeze cannot leave the overlay root's upper layer blocked. The
// rootfs keeps its original behaviour: a failed freeze of / is reported as is.
func (a *API) thawAfterFailedFreeze(logger *zerolog.Logger, mountpoint string) {
	if mountpoint == rootfsMountpoint {
		return
	}

	if err := a.fsFreezer.Thaw(mountpoint); err != nil {
		logger.Error().Err(err).Str("mountpoint", mountpoint).Msg("thaw after failed freeze")
	}
}
