//go:build linux

package api

import (
	"fmt"
	"os"
	"path/filepath"
	"strings"
	"testing"

	"github.com/stretchr/testify/assert"
	"github.com/stretchr/testify/require"
	"golang.org/x/sys/unix"
)

// These run the real statx/statfs/stat checks of osFreezeTargets on
// directories the test owns, with a mountinfo file that claims the test
// directory's mount is the overlay root. FIFREEZE itself needs root and a
// dedicated filesystem; internal/services/fsfreeze covers it.

type realTargetsFixture struct {
	dir     string
	mntID   uint64
	dev     uint64 // st_dev of the test directory
	targets osFreezeTargets
}

func newRealTargetsFixture(t *testing.T, upperdir string) realTargetsFixture {
	t.Helper()

	dir := t.TempDir()
	disk := filepath.Join(dir, "disk")
	require.NoError(t, os.MkdirAll(filepath.Join(disk, "upper"), 0o755))
	if upperdir == "" {
		upperdir = filepath.Join(disk, "upper")
	}

	var stx unix.Statx_t
	require.NoError(t, unix.Statx(unix.AT_FDCWD, dir, 0, unix.STATX_MNT_ID, &stx))
	if stx.Mask&unix.STATX_MNT_ID == 0 {
		t.Skip("kernel reports no STATX_MNT_ID")
	}

	var fs unix.Statfs_t
	require.NoError(t, unix.Statfs(disk, &fs))

	mountinfo := filepath.Join(dir, "mountinfo")
	line := fmt.Sprintf("%d 1 0:20 / / rw - overlay overlay rw,lowerdir=/l,upperdir=%s,workdir=/w\n", stx.Mnt_id, upperdir)
	decoy := fmt.Sprintf("%d 1 0:1 / /other rw - ext4 /dev/vdb rw\n", stx.Mnt_id+1000)
	require.NoError(t, os.WriteFile(mountinfo, []byte(decoy+line), 0o644))

	var dst unix.Stat_t
	require.NoError(t, unix.Stat(disk, &dst))

	return realTargetsFixture{dir: dir, mntID: stx.Mnt_id, dev: dst.Dev, targets: osFreezeTargets{
		root: dir, disk: disk, mountinfo: mountinfo, diskMagic: fs.Type,
		// Stands for /dev/vda; tests that get past the device check set it.
		device: filepath.Join(dir, "not-a-device"),
	}}
}

// blockDevice returns a /dev node of a block device whose number is (want) or
// is not (!want) dev, from /sys/dev/block; "" when there is none.
func blockDevice(t *testing.T, dev uint64, want bool) string {
	t.Helper()

	entries, err := os.ReadDir("/sys/dev/block")
	if err != nil {
		return ""
	}
	for _, e := range entries {
		var major, minor uint32
		if _, err := fmt.Sscanf(e.Name(), "%d:%d", &major, &minor); err != nil {
			continue
		}
		if (unix.Mkdev(major, minor) == dev) != want {
			continue
		}
		uevent, err := os.ReadFile(filepath.Join("/sys/dev/block", e.Name(), "uevent"))
		if err != nil {
			continue
		}
		for _, line := range strings.Split(string(uevent), "\n") {
			if name, ok := strings.CutPrefix(line, "DEVNAME="); ok {
				var st unix.Stat_t
				node := "/dev/" + name
				if unix.Stat(node, &st) == nil && st.Mode&unix.S_IFMT == unix.S_IFBLK && (st.Rdev == dev) == want {
					return node
				}
			}
		}
	}

	return ""
}

func TestOSFreezeTargetsAcceptsTheUpperdirFilesystem(t *testing.T) {
	t.Parallel()

	fx := newRealTargetsFixture(t, "")
	fx.targets.device = blockDevice(t, fx.dev, true)
	if fx.targets.device == "" {
		t.Skip("the test directory is not on a block device with a /dev node (tmpfs, btrfs subvolume, container)")
	}
	held, err := fx.targets.OpenWritableDisk()
	require.NoError(t, err)
	assert.Equal(t, fx.targets.disk, held.Path())
	require.NoError(t, held.Close())
}

func TestOSFreezeTargetsRejectsAnUnrelatedFilesystem(t *testing.T) {
	t.Parallel()

	// The overlay's upperdir lives somewhere else (here: procfs) than the
	// directory at the disk path, as with an unrelated ext4 mounted there.
	fx := newRealTargetsFixture(t, "/proc")
	fx.targets.device = blockDevice(t, fx.dev, true)
	if fx.targets.device == "" {
		t.Skip("the test directory is not on a block device with a /dev node")
	}
	_, err := fx.targets.OpenWritableDisk()
	require.ErrorIs(t, err, errNotWritableDisk)
	assert.Contains(t, err.Error(), "upperdir")
}

// The whole disk mountpoint, upper/ included, covered by another ext4: the disk
// path and the upperdir path agree with each other, but neither is the block
// device the initramfs mounted.
func TestOSFreezeTargetsRejectsADiskThatIsNotTheDevice(t *testing.T) {
	t.Parallel()

	fx := newRealTargetsFixture(t, "")
	fx.targets.device = blockDevice(t, fx.dev, false)
	if fx.targets.device == "" {
		t.Skip("no block device other than the test directory's")
	}
	_, err := fx.targets.OpenWritableDisk()
	require.ErrorIs(t, err, errNotWritableDisk)
	assert.Contains(t, err.Error(), fx.targets.device)
}

func TestOSFreezeTargetsRejectsADeviceThatIsNotABlockDevice(t *testing.T) {
	t.Parallel()

	fx := newRealTargetsFixture(t, "")
	require.NoError(t, os.WriteFile(fx.targets.device, nil, 0o644))
	_, err := fx.targets.OpenWritableDisk()
	require.Error(t, err)
	assert.Contains(t, err.Error(), "not a block device")

	fx.targets.device = filepath.Join(fx.dir, "missing-device")
	_, err = fx.targets.OpenWritableDisk()
	require.Error(t, err)
}

func TestOSFreezeTargetsRejectsANonExt4Disk(t *testing.T) {
	t.Parallel()

	fx := newRealTargetsFixture(t, "")
	fx.targets.diskMagic++
	_, err := fx.targets.OpenWritableDisk()
	require.ErrorIs(t, err, errNotWritableDisk)
	assert.Contains(t, err.Error(), "want ext4")
}

func TestOSFreezeTargetsRejectsAMissingDisk(t *testing.T) {
	t.Parallel()

	fx := newRealTargetsFixture(t, "")
	fx.targets.disk = filepath.Join(fx.dir, "missing")
	_, err := fx.targets.OpenWritableDisk()
	require.Error(t, err)
}

func TestOSFreezeTargetsRejectsARootThatIsNotTheOverlay(t *testing.T) {
	t.Parallel()

	fx := newRealTargetsFixture(t, "")
	// The mountinfo has no line for the mount the root is on.
	other := fmt.Sprintf("%d 0 0:1 / / rw - overlay overlay rw,upperdir=/u\n", fx.mntID+1000)
	require.NoError(t, os.WriteFile(fx.targets.mountinfo, []byte(other), 0o644))
	_, err := fx.targets.OpenWritableDisk()
	require.Error(t, err)
	assert.Contains(t, err.Error(), "not in mountinfo")
}

func TestOSFreezeTargetsRootType(t *testing.T) {
	t.Parallel()

	overlay, err := osFreezeTargets{root: "/proc"}.RootIsOverlay()
	require.NoError(t, err)
	assert.False(t, overlay)

	_, err = osFreezeTargets{root: "/does/not/exist"}.RootIsOverlay()
	require.Error(t, err)
}
