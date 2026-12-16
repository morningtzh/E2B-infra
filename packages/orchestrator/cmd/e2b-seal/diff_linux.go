package main

import (
	"bytes"
	"errors"
	"fmt"
	"io"
	"io/fs"
	"os"
	"path/filepath"
	"strings"

	"golang.org/x/sys/unix"
)

const overlayPrefix = "trusted.overlay."

func xattr(path, name string) ([]byte, error) {
	n, err := unix.Lgetxattr(path, name, nil)
	if err != nil {
		return nil, err
	}
	value := make([]byte, n)
	_, err = unix.Lgetxattr(path, name, value)
	return value, err
}

func attributes(path string) ([]string, error) {
	n, err := unix.Llistxattr(path, nil)
	if err != nil || n == 0 {
		return nil, err
	}
	buf := make([]byte, n)
	_, err = unix.Llistxattr(path, buf)
	if err != nil {
		return nil, err
	}
	return strings.Split(strings.TrimSuffix(string(buf), "\x00"), "\x00"), nil
}

// Apply ownership before mode and ACLs/capabilities. Directory timestamps
// must be restored after the last child (including a whiteout) is created.
func restore(src, dst string, st *unix.Stat_t) error {
	if err := os.Lchown(dst, int(st.Uid), int(st.Gid)); err != nil {
		return err
	}
	if st.Mode&unix.S_IFMT != unix.S_IFLNK {
		if err := unix.Chmod(dst, st.Mode&07777); err != nil {
			return err
		}
	}
	names, err := attributes(src)
	if err != nil {
		return err
	}
	for _, name := range names {
		if strings.HasPrefix(name, overlayPrefix) {
			continue
		}
		value, err := xattr(src, name)
		if err != nil {
			return err
		}
		if err := unix.Lsetxattr(dst, name, value, 0); err != nil {
			return err
		}
	}
	return unix.UtimesNanoAt(unix.AT_FDCWD, dst, []unix.Timespec{st.Atim, st.Mtim}, unix.AT_SYMLINK_NOFOLLOW)
}

// A new overlay takes its root metadata from the new upper directory.
func seedUpper(src, upper string) error {
	var st unix.Stat_t
	for _, path := range []string{upper, src} {
		if err := unix.Lstat(path, &st); err != nil {
			return err
		}
		if st.Mode&unix.S_IFMT != unix.S_IFDIR {
			return fmt.Errorf("%s is not a directory", path)
		}
	}
	entries, err := os.ReadDir(upper)
	if err != nil {
		return err
	}
	if len(entries) > 0 {
		return fmt.Errorf("upper %s is not fresh", upper)
	}
	return restore(src, upper, &st)
}

type inode struct{ dev, ino uint64 }
type delta struct {
	seen  map[inode]string
	links bytes.Buffer
}

func diff(merged, lower, upper, stage, list string) error {
	d := delta{seen: make(map[inode]string)}
	if err := d.directory(merged, lower, upper, stage, ".", false); err != nil {
		return err
	}
	return os.WriteFile(list, d.links.Bytes(), 0600)
}

// The cleanup list is written in the guest's private /run, outside the
// image. NUL separators preserve arbitrary Linux filenames.
func unxattr(list string) error {
	data, err := os.ReadFile(list)
	if err != nil {
		return err
	}
	for path := range bytes.SplitSeq(data, []byte{0}) {
		if len(path) == 0 {
			continue
		}
		names, err := attributes(string(path))
		if err != nil {
			return err
		}
		for _, name := range names {
			if strings.HasPrefix(name, overlayPrefix) {
				if err := unix.Lremovexattr(string(path), name); err != nil {
					return err
				}
			}
		}
	}
	return nil
}

func optionalStat(path string) (*unix.Stat_t, error) {
	if path == "" {
		return nil, nil
	}
	var st unix.Stat_t
	if err := unix.Lstat(path, &st); errors.Is(err, fs.ErrNotExist) {
		return nil, nil
	} else if err != nil {
		return nil, err
	}
	return &st, nil
}

func child(dir, name string) string {
	if dir == "" {
		return ""
	}
	return filepath.Join(dir, name)
}

func opaque(path string) (bool, error) {
	names, err := attributes(path)
	if err != nil {
		return false, err
	}
	for _, name := range names {
		switch name {
		case overlayPrefix + "redirect":
			return true, nil
		case overlayPrefix + "opaque":
			v, err := xattr(path, name)
			if err != nil {
				return false, err
			}
			if string(v) == "y" {
				return true, nil
			}
		}
	}
	return false, nil
}

func (d *delta) directory(m, l, u, s, rel string, whole bool) error {
	var st unix.Stat_t
	if err := unix.Lstat(m, &st); err != nil {
		return err
	}
	if st.Mode&unix.S_IFMT != unix.S_IFDIR {
		return fmt.Errorf("expected directory %s", m)
	}
	if err := os.Mkdir(s, 0700); err != nil {
		return err
	}
	if !whole {
		low, err := optionalStat(l)
		if err != nil {
			return err
		}
		opq, err := opaque(u)
		if err != nil {
			return err
		}
		if opq || low != nil && low.Mode&unix.S_IFMT != unix.S_IFDIR {
			if err := unix.Lsetxattr(s, overlayPrefix+"opaque", []byte("y"), 0); err != nil {
				return err
			}
			whole = true
		} else if low != nil && !transient(rel) {
			if err := whiteouts(m, l, s, rel); err != nil {
				return err
			}
		}
	}
	if !transient(rel) {
		candidates := u
		if whole {
			candidates = m
		}
		entries, err := os.ReadDir(candidates)
		if err != nil {
			return err
		}
		for _, entry := range entries {
			name := entry.Name()
			if rel == "." && name == ".e2b" {
				continue
			}
			path := filepath.Join(rel, name)
			if err := d.visit(child(m, name), child(l, name), child(u, name), child(s, name), path, whole); err != nil {
				return fmt.Errorf("diff %s: %w", path, err)
			}
		}
	}
	return restore(m, s, &st)
}

func transient(rel string) bool {
	return rel == "run" || rel == "dev" || rel == "sys" || rel == "proc"
}

func whiteouts(m, l, s, rel string) error {
	entries, err := os.ReadDir(l)
	if err != nil {
		return err
	}
	for _, entry := range entries {
		name := entry.Name()
		if rel == "." && name == ".e2b" {
			continue
		}
		if _, err := os.Lstat(child(m, name)); errors.Is(err, fs.ErrNotExist) {
			if err := unix.Mknod(child(s, name), unix.S_IFCHR, 0); err != nil {
				return err
			}
		} else if err != nil {
			return err
		}
	}
	return nil
}

func (d *delta) visit(m, l, u, s, rel string, whole bool) error {
	st, err := optionalStat(m)
	if err != nil || st == nil {
		return err
	} // parent already produced the whiteout
	up, err := optionalStat(u)
	if err != nil {
		return err
	}
	if up != nil && up.Mode&unix.S_IFMT == unix.S_IFCHR && up.Rdev == 0 {
		return nil
	}
	typ := st.Mode & unix.S_IFMT
	if up != nil && up.Mode&unix.S_IFMT != typ {
		return fmt.Errorf("upper type mismatch")
	}
	if typ == unix.S_IFDIR {
		if up == nil {
			u = ""
		}
		if whole {
			l = ""
		} // The original lower path can refer to an unrelated subtree after rename.
		return d.directory(m, l, u, s, rel, whole)
	}
	// With index=off a copied-up name and its lower siblings must stay
	// separate. Use the actual upper inode, even when overlay reports origin.
	key := inode{uint64(st.Dev), st.Ino}
	if up != nil {
		key = inode{uint64(up.Dev), up.Ino}
	}
	if first, ok := d.seen[key]; ok {
		return os.Link(first, s)
	}
	if up != nil {
		if err := os.Link(u, s); err != nil {
			return err
		}
		d.links.WriteString(s)
		d.links.WriteByte(0)
	} else {
		if err := copyEntry(m, s, st); err != nil {
			return err
		}
	}
	d.seen[key] = s
	return nil
}

func copyEntry(src, dst string, st *unix.Stat_t) error {
	switch st.Mode & unix.S_IFMT {
	case unix.S_IFREG:
		in, err := os.Open(src)
		if err != nil {
			return err
		}
		defer in.Close()
		out, err := os.OpenFile(dst, os.O_WRONLY|os.O_CREATE|os.O_EXCL, 0600)
		if err != nil {
			return err
		}
		_, err = io.Copy(out, in)
		if err := errors.Join(err, out.Close()); err != nil {
			return err
		}
	case unix.S_IFLNK:
		target, err := os.Readlink(src)
		if err != nil {
			return err
		}
		if err := os.Symlink(target, dst); err != nil {
			return err
		}
	default:
		if err := unix.Mknod(dst, st.Mode, int(st.Rdev)); err != nil {
			return err
		}
	}
	return restore(src, dst, st)
}
