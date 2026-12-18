// e2b-seal runs in a dedicated build guest with a quiescent source tree.
package main

import (
	"bufio"
	"bytes"
	"errors"
	"fmt"
	"io/fs"
	"os"
	"strconv"
	"strings"
	"syscall"

	"golang.org/x/sys/unix"
)

// GNU chown -R issues chown even for matching IDs. On Linux that operation
// also drops file capabilities and executable set-ID bits. Let the kernel
// apply those rules rather than emulating them with chmod and removexattr.
func needsChown(mode uint32, different, capabilities bool) bool {
	return different || mode&unix.S_IFMT == unix.S_IFREG && (capabilities || mode&unix.S_ISUID != 0 ||
		mode&unix.S_ISGID != 0 && mode&0010 != 0)
}

func targetMode(mode uint32) (fs.FileMode, bool) {
	if mode&unix.S_IFMT == unix.S_IFLNK {
		return 0, false
	}
	want := fs.FileMode(0777)
	if mode&unix.S_IFMT == unix.S_IFDIR {
		if mode&unix.S_ISGID != 0 {
			want |= os.ModeSetgid
		}
		if mode&unix.S_ISUID != 0 {
			want |= os.ModeSetuid
		}
		return want, mode&01777 != 0777
	}
	return want, mode&07777 != 0777
}

func accountID(root *os.Root, name string) (int, error) {
	f, err := root.OpenFile(name, os.O_RDONLY|unix.O_NONBLOCK, 0)
	if errors.Is(err, fs.ErrNotExist) {
		return -1, nil
	}
	if err != nil {
		return -1, err
	}
	defer f.Close()
	info, err := f.Stat()
	if err != nil {
		return -1, err
	}
	if !info.Mode().IsRegular() {
		return -1, fmt.Errorf("invalid account file %s", name)
	}
	sc := bufio.NewScanner(f)
	for sc.Scan() {
		fields := strings.SplitN(sc.Text(), ":", 4)
		if fields[0] != "user" {
			continue
		}
		if len(fields) == 4 {
			n, err := strconv.ParseUint(fields[2], 10, 32)
			if err == nil && n < 1<<32-1 {
				return int(n), nil
			}
		}
		return -1, fmt.Errorf("invalid user ID in %s", name)
	}
	return -1, sc.Err()
}

func hasCapabilities(root *os.Root, path string) (bool, error) {
	f, err := root.Open(path)
	if err != nil {
		return false, err
	}
	defer f.Close()
	_, err = unix.Fgetxattr(int(f.Fd()), "security.capability", nil)
	if errors.Is(err, unix.ENODATA) || errors.Is(err, unix.ENOTSUP) {
		return false, nil
	}
	return err == nil, err
}

func normalize(dir string) (int, error) {
	root, err := os.OpenRoot(dir)
	if err != nil {
		return 0, err
	}
	defer root.Close()
	uid, err := accountID(root, "etc/passwd")
	if err != nil {
		return 0, err
	}
	gid, err := accountID(root, "etc/group")
	if err != nil {
		return 0, err
	}

	changed := 0
	for _, top := range []string{"home/user", "usr/local", "code"} {
		if top == "home/user" && (uid < 0 || gid < 0) {
			continue
		}
		if _, err := root.Lstat(top); errors.Is(err, fs.ErrNotExist) {
			continue
		} else if err != nil {
			return changed, err
		}
		err := fs.WalkDir(root.FS(), top, func(path string, d fs.DirEntry, err error) error {
			if err != nil {
				return err
			}
			info, err := root.Lstat(path)
			if err != nil {
				return err
			}
			stat := info.Sys().(*syscall.Stat_t)
			if top == "home/user" {
				different := int(stat.Uid) != uid || int(stat.Gid) != gid
				caps := false
				if info.Mode().IsRegular() && !different {
					caps, err = hasCapabilities(root, path)
					if err != nil {
						return err
					}
				}
				if !needsChown(stat.Mode, different, caps) {
					return nil
				}
				err = root.Lchown(path, uid, gid)
			} else {
				want, update := targetMode(stat.Mode)
				if !update {
					return nil
				}
				err = root.Chmod(path, want)
			}
			if err == nil {
				changed++
			}
			return err
		})
		if err != nil {
			return changed, fmt.Errorf("normalize %s: %w", top, err)
		}
	}
	return changed, nil
}

func clean(dir string) error {
	root, err := os.OpenRoot(dir)
	if err != nil {
		return err
	}
	defer root.Close()
	var before unix.Stat_t
	if err := unix.Stat(dir, &before); err != nil {
		return err
	}
	for _, name := range []string{"proc", "sys", "dev", "run"} {
		info, err := root.Lstat(name)
		if errors.Is(err, fs.ErrNotExist) {
			if err := root.Mkdir(name, 0755); err != nil {
				return err
			}
			continue
		}
		if err != nil {
			return err
		}
		if !info.IsDir() {
			return fmt.Errorf("expected directory at %s", name)
		}
		entries, err := fs.ReadDir(root.FS(), name)
		if err != nil {
			return err
		}
		for _, entry := range entries {
			if err := root.RemoveAll(name + "/" + entry.Name()); err != nil {
				return err
			}
		}
	}
	for _, name := range []string{".e2b", "lost+found"} {
		if err := root.RemoveAll(name); err != nil {
			return err
		}
	}
	// Removing build-only entries changes the timestamp copied into both
	// the sealed root and the next writable upper. Keep the source mtime.
	if err := unix.UtimesNanoAt(unix.AT_FDCWD, dir, []unix.Timespec{before.Atim, before.Mtim}, 0); err != nil {
		return err
	}
	const path = "etc/fstab"
	info, err := root.Stat(path)
	if errors.Is(err, fs.ErrNotExist) {
		return nil
	}
	if err != nil {
		return err
	}
	if !info.Mode().IsRegular() {
		return fmt.Errorf("invalid %s", path)
	}
	data, err := root.ReadFile(path)
	if err != nil {
		return err
	}
	var out bytes.Buffer
	for line := range bytes.SplitAfterSeq(data, []byte("\n")) {
		fields := bytes.Fields(line)
		if len(fields) > 1 && fields[0][0] != '#' && string(fields[1]) == "/" {
			continue
		}
		out.Write(line)
	}
	if out.Len() == len(data) {
		return nil
	}
	return root.WriteFile(path, out.Bytes(), 0600)
}
