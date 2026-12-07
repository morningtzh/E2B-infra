package api

import (
	"bufio"
	"bytes"
	"context"
	"errors"
	"fmt"
	"strconv"
	"strings"

	"github.com/rs/zerolog"
)

const (
	// e2bRootDir is where the initramfs of an EROFS template mounts the writable
	// disk and the EROFS layers before switching to the overlay root.
	e2bRootDir = "/run/e2b-root"

	// writableDiskMountpoint is the ext4 writable disk of an EROFS template (W0
	// K3/K4). The overlay root's upperdir and workdir live on it, so it is the
	// only persisted filesystem in a filesystem-only snapshot of such a sandbox.
	writableDiskMountpoint = e2bRootDir + "/disk"

	// writableDiskDevice is the block device the initramfs mounts there.
	writableDiskDevice = "/dev/vda"
)

// heldFilesystem is a filesystem opened by a file descriptor, so that freezing
// and thawing act on the same superblock however the path it was opened by
// changes in between.
type heldFilesystem interface {
	Path() string
	Freeze() error
	Thaw() error
	Close() error
}

// freezeTargets identifies what a filesystem-only pause freezes.
type freezeTargets interface {
	// RootIsOverlay reports whether the root this process sees is overlayfs.
	RootIsOverlay() (bool, error)
	// OpenWritableDisk opens the writable disk and verifies it is the ext4 that
	// holds the overlay root's upperdir. Any mismatch is an error.
	OpenWritableDisk() (heldFilesystem, error)
}

func (a *API) targets() freezeTargets {
	if a.freezeTargets == nil {
		return newFreezeTargets()
	}

	return a.freezeTargets
}

// freezeFilesystem freezes the filesystem a filesystem-only pause has to quiesce
// and returns its mountpoint. An ext4 root is frozen by path exactly as before.
// An overlay root has no freeze support (FIFREEZE answers EOPNOTSUPP), so the
// writable disk holding its upperdir is frozen instead, through a descriptor kept
// in a.frozenDisk until thawFilesystem releases it. Callers hold fsFreezeLock.
func (a *API) freezeFilesystem(logger *zerolog.Logger) (string, error) {
	if disk := a.frozenDisk; disk != nil {
		// Frozen earlier by this envd. Holding the descriptor does not mean the
		// filesystem is still frozen (fsfreeze -u in the guest thaws it), so the
		// kernel decides: FIFREEZE again, EBUSY meaning already frozen, as for /.
		if err := disk.Freeze(); err != nil {
			a.frozenDisk = nil
			a.releaseAfterFailedFreeze(logger, disk)

			return disk.Path(), err
		}

		return disk.Path(), nil
	}

	overlay, err := a.targets().RootIsOverlay()
	if err != nil {
		// Without the root's type the rootfs path is what E2B has always frozen;
		// on an overlay root that freeze fails on its own.
		logger.Warn().Err(err).Msg("identify the root filesystem, freezing the rootfs")
	}
	if !overlay {
		return rootfsMountpoint, a.fsFreezer.Freeze(rootfsMountpoint)
	}

	disk, err := a.targets().OpenWritableDisk()
	if err != nil {
		return writableDiskMountpoint, fmt.Errorf("overlay root: %w", err)
	}

	if err := disk.Freeze(); err != nil {
		a.releaseAfterFailedFreeze(logger, disk)

		return disk.Path(), err
	}

	a.frozenDisk = disk

	return disk.Path(), nil
}

// thawFilesystem undoes freezeFilesystem. A disk this envd froze is thawed
// through the descriptor it was frozen by and then released; the target is not
// looked up again. With nothing held, an ext4 root is thawed by path exactly as
// before, and an overlay root's verified writable disk is thawed, which is a
// no-op unless something else froze it. Callers hold fsFreezeLock.
func (a *API) thawFilesystem(logger *zerolog.Logger) (string, error) {
	if disk := a.frozenDisk; disk != nil {
		if err := disk.Thaw(); err != nil {
			// Keep it: a retried /fsthaw must reach the same filesystem.
			return disk.Path(), err
		}
		a.frozenDisk = nil
		closeHeld(logger, disk)

		return disk.Path(), nil
	}

	overlay, err := a.targets().RootIsOverlay()
	if err != nil {
		logger.Warn().Err(err).Msg("identify the root filesystem, thawing the rootfs")
	}
	if !overlay {
		return rootfsMountpoint, a.fsFreezer.Thaw(rootfsMountpoint)
	}

	disk, err := a.targets().OpenWritableDisk()
	if err != nil {
		return writableDiskMountpoint, fmt.Errorf("overlay root: %w", err)
	}
	defer closeHeld(logger, disk)

	return disk.Path(), disk.Thaw()
}

// releaseAfterFailedFreeze thaws the very superblock a freeze was attempted on,
// so a half-finished freeze cannot leave the overlay's upper layer blocked, and
// closes it.
func (a *API) releaseAfterFailedFreeze(logger *zerolog.Logger, disk heldFilesystem) {
	if err := disk.Thaw(); err != nil {
		logger.Error().Err(err).Str("mountpoint", disk.Path()).Msg("thaw after failed freeze")
	}
	closeHeld(logger, disk)
}

// ErrFilesystemFrozen refuses a live upgrade while this envd holds a frozen
// writable disk: the descriptor it would thaw by does not survive the exec.
var ErrFilesystemFrozen = errors.New("the writable disk is frozen; thaw it before upgrading envd")

// HoldFsFreezeForUpgrade takes fsFreezeLock for a live upgrade and refuses it
// while a writable disk this envd froze is still held. On success the lock stays
// held until release, or until the exec replaces the process, so no freeze can
// start during the handover.
func (a *API) HoldFsFreezeForUpgrade(ctx context.Context) (release func(), err error) {
	if err := a.fsFreezeLock.Acquire(ctx, 1); err != nil {
		return nil, fmt.Errorf("acquire the filesystem freeze lock: %w", err)
	}
	if a.frozenDisk != nil {
		a.fsFreezeLock.Release(1)

		return nil, fmt.Errorf("%w (%s)", ErrFilesystemFrozen, a.frozenDisk.Path())
	}

	return func() { a.fsFreezeLock.Release(1) }, nil
}

func closeHeld(logger *zerolog.Logger, disk heldFilesystem) {
	if err := disk.Close(); err != nil {
		logger.Warn().Err(err).Str("mountpoint", disk.Path()).Msg("close frozen filesystem")
	}
}

// overlayUpperdir returns the upperdir of the overlay mount whose mount ID is
// mntID, from the contents of a /proc/<pid>/mountinfo file (see proc(5)). The
// mount is found by ID, so the order of the lines does not matter.
func overlayUpperdir(mountinfo []byte, mntID uint64) (string, error) {
	id := strconv.FormatUint(mntID, 10)

	sc := bufio.NewScanner(bytes.NewReader(mountinfo))
	sc.Buffer(make([]byte, 0, 64*1024), 1024*1024)
	for sc.Scan() {
		fields := strings.Fields(sc.Text())
		if len(fields) < 7 || fields[0] != id {
			continue
		}

		sep := -1
		for i := 6; i < len(fields); i++ {
			if fields[i] == "-" {
				sep = i

				break
			}
		}
		if sep < 0 || sep+3 >= len(fields) {
			return "", fmt.Errorf("mount %s: malformed mountinfo line", id)
		}
		if fstype := fields[sep+1]; fstype != "overlay" {
			return "", fmt.Errorf("mount %s is %s, not overlay", id, fstype)
		}

		for opt := range strings.SplitSeq(fields[sep+3], ",") {
			if v, ok := strings.CutPrefix(opt, "upperdir="); ok {
				return unescapeMountinfo(v), nil
			}
		}

		return "", fmt.Errorf("overlay mount %s has no upperdir", id)
	}
	if err := sc.Err(); err != nil {
		return "", fmt.Errorf("read mountinfo: %w", err)
	}

	return "", fmt.Errorf("mount %s not in mountinfo", id)
}

// unescapeMountinfo decodes the \ooo octal escapes the kernel writes for blanks,
// backslashes, commas and equals signs in mountinfo fields.
func unescapeMountinfo(s string) string {
	if !strings.Contains(s, `\`) {
		return s
	}

	var b strings.Builder
	for i := 0; i < len(s); i++ {
		if s[i] == '\\' && i+4 <= len(s) {
			if v, err := strconv.ParseUint(s[i+1:i+4], 8, 8); err == nil {
				b.WriteByte(byte(v))
				i += 3

				continue
			}
		}
		b.WriteByte(s[i])
	}

	return b.String()
}

var errNotWritableDisk = errors.New("not the overlay root's writable disk")
