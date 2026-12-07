//go:build linux

package api

import (
	"errors"
	"fmt"
	"os"

	"golang.org/x/sys/unix"

	"github.com/e2b-dev/infra/packages/envd/internal/services/fsfreeze"
)

// osFreezeTargets reads the real root and writable disk. The paths and the
// expected disk filesystem type are fields so tests can point them at
// directories they own.
type osFreezeTargets struct {
	root      string
	disk      string
	mountinfo string
	diskMagic int64
	// device is the writable disk's block device, the one the initramfs mounts
	// (WRITABLE_DEV in fc-initramfs/src/e2b-init.sh). Paths can be covered by
	// another mount; the device number of the filesystem cannot.
	device string
}

func newFreezeTargets() freezeTargets {
	return osFreezeTargets{
		root:      rootfsMountpoint,
		disk:      writableDiskMountpoint,
		mountinfo: "/proc/self/mountinfo",
		diskMagic: unix.EXT4_SUPER_MAGIC,
		device:    writableDiskDevice,
	}
}

// RootIsOverlay asks the kernel for the type of the root this process sees,
// which does not depend on the order of mountinfo lines.
func (t osFreezeTargets) RootIsOverlay() (bool, error) {
	var st unix.Statfs_t
	if err := unix.Statfs(t.root, &st); err != nil {
		return false, fmt.Errorf("statfs %s: %w", t.root, err)
	}

	return st.Type == unix.OVERLAYFS_SUPER_MAGIC, nil
}

// OpenWritableDisk opens the disk, then checks on that descriptor that it is
// ext4, that its st_dev is the block device the initramfs mounted (/dev/vda),
// and that it is the same filesystem as the upperdir of the root overlay, found
// in mountinfo by the root's mount ID. The device check is the one that holds
// when both the disk path and the upperdir path are covered by another ext4.
func (t osFreezeTargets) OpenWritableDisk() (heldFilesystem, error) {
	upper, err := t.rootUpperdir()
	if err != nil {
		return nil, err
	}

	var upperSt unix.Stat_t
	if err := unix.Stat(upper, &upperSt); err != nil {
		return nil, fmt.Errorf("stat overlay upperdir %s: %w", upper, err)
	}

	f, err := os.OpenFile(t.disk, os.O_RDONLY|unix.O_DIRECTORY, 0)
	if err != nil {
		return nil, fmt.Errorf("open writable disk: %w", err)
	}

	if err := t.checkDisk(f, upperSt.Dev, upper); err != nil {
		f.Close()

		return nil, err
	}

	return &openFilesystem{f: f, path: t.disk}, nil
}

func (t osFreezeTargets) checkDisk(f *os.File, upperDev uint64, upper string) error {
	var fs unix.Statfs_t
	if err := unix.Fstatfs(int(f.Fd()), &fs); err != nil {
		return fmt.Errorf("statfs %s: %w", t.disk, err)
	}
	if fs.Type != t.diskMagic {
		return fmt.Errorf("%s: %w: filesystem type %#x, want ext4", t.disk, errNotWritableDisk, fs.Type)
	}

	var st unix.Stat_t
	if err := unix.Fstat(int(f.Fd()), &st); err != nil {
		return fmt.Errorf("stat %s: %w", t.disk, err)
	}
	var dev unix.Stat_t
	if err := unix.Stat(t.device, &dev); err != nil {
		return fmt.Errorf("stat %s: %w", t.device, err)
	}
	if dev.Mode&unix.S_IFMT != unix.S_IFBLK {
		return fmt.Errorf("%s is not a block device", t.device)
	}
	if st.Dev != dev.Rdev {
		return fmt.Errorf("%s: %w: device %d:%d, %s is %d:%d", t.disk, errNotWritableDisk,
			unix.Major(st.Dev), unix.Minor(st.Dev), t.device, unix.Major(dev.Rdev), unix.Minor(dev.Rdev))
	}
	if st.Dev != upperDev {
		return fmt.Errorf("%s: %w: device %d:%d, upperdir %s is on %d:%d", t.disk, errNotWritableDisk,
			unix.Major(st.Dev), unix.Minor(st.Dev), upper, unix.Major(upperDev), unix.Minor(upperDev))
	}

	return nil
}

func (t osFreezeTargets) rootUpperdir() (string, error) {
	var stx unix.Statx_t
	if err := unix.Statx(unix.AT_FDCWD, t.root, 0, unix.STATX_MNT_ID, &stx); err != nil {
		return "", fmt.Errorf("statx %s: %w", t.root, err)
	}
	if stx.Mask&unix.STATX_MNT_ID == 0 {
		return "", errors.New("the kernel reports no mount ID for the root")
	}

	data, err := os.ReadFile(t.mountinfo)
	if err != nil {
		return "", fmt.Errorf("read mountinfo: %w", err)
	}

	return overlayUpperdir(data, stx.Mnt_id)
}

// openFilesystem is a filesystem held by an open directory descriptor.
type openFilesystem struct {
	f    *os.File
	path string
}

func (o *openFilesystem) Path() string { return o.path }

func (o *openFilesystem) Freeze() error {
	if err := fsfreeze.FreezeFile(o.f); err != nil {
		return fmt.Errorf("FIFREEZE %s: %w", o.path, err)
	}

	return nil
}

func (o *openFilesystem) Thaw() error {
	if err := fsfreeze.ThawFile(o.f); err != nil {
		return fmt.Errorf("FITHAW %s: %w", o.path, err)
	}

	return nil
}

func (o *openFilesystem) Close() error { return o.f.Close() }
