package main

import (
	"encoding/csv"
	"fmt"
	"os"
	"path/filepath"
	"strconv"
	"strings"
	"testing"
	"time"

	"github.com/stretchr/testify/require"
	"golang.org/x/sys/unix"
)

func write(t *testing.T, file, data string) {
	t.Helper()
	require.NoError(t, os.MkdirAll(filepath.Dir(file), 0755))
	require.NoError(t, os.WriteFile(file, []byte(data), 0600))
}

func TestNormalize(t *testing.T) {
	t.Parallel()
	dir := t.TempDir()
	for name, id := range map[string]int{"passwd": os.Getuid(), "group": os.Getgid()} {
		write(t, dir+"/etc/"+name, fmt.Sprintf("user:x:%d:other\n", id))
	}
	for name, mode := range map[string]os.FileMode{"suid": os.ModeSetuid | 0755, "sgid": os.ModeSetgid | 0755, "plain": 0755} {
		path := dir + "/home/user/" + name
		write(t, path, "")
		require.NoError(t, os.Chmod(path, mode))
	}
	write(t, dir+"/code/file", "")
	write(t, dir+"/usr/local/dir/plain", "")
	require.NoError(t, os.Chmod(dir+"/usr/local/dir", os.ModeSetgid|os.ModeSticky|0750))
	write(t, dir+"/outside", "")
	require.NoError(t, os.Symlink("../outside", dir+"/code/link"))
	changed, err := normalize(dir)
	require.NoError(t, err)
	require.Equal(t, 7, changed)
	for path, want := range map[string]os.FileMode{
		"home/user/suid": 0755, "home/user/sgid": 0755, "home/user/plain": 0755,
		"usr/local/dir": os.ModeSetgid | 0777, "usr/local/dir/plain": 0777, "code/file": 0777, "outside": 0600,
	} {
		info, err := os.Stat(dir + "/" + path)
		require.NoError(t, err)
		require.Equal(t, want, info.Mode()&^os.ModeDir, path)
	}
	changed, err = normalize(dir)
	require.NoError(t, err)
	require.Zero(t, changed)
}

func TestNormalizeMissingUser(t *testing.T) {
	t.Parallel()
	dir := t.TempDir()
	write(t, dir+"/home/user/file", "")
	changed, err := normalize(dir)
	require.NoError(t, err)
	require.Zero(t, changed)
	write(t, dir+"/etc/passwd", "user:x:-1:1001\n")
	_, err = normalize(dir)
	require.Error(t, err)
}

func TestClean(t *testing.T) {
	t.Parallel()
	dir := t.TempDir()
	for _, name := range []string{"proc/a", "dev/a", "sys/a", "run/a", ".e2b", "lost+found/a", "tmp/keep"} {
		write(t, dir+"/"+name, "x")
	}
	write(t, dir+"/etc/fstab", "# root /\n/dev/vda / ext4 defaults 0 1\nUUID=s /srv ext4 ro 0 0")
	stamp := time.Unix(1_600_000_000, 123456789)
	require.NoError(t, os.Chtimes(dir, stamp, stamp))
	require.NoError(t, clean(dir))
	require.NoError(t, clean(dir))
	st, err := os.Stat(dir)
	require.NoError(t, err)
	require.Equal(t, stamp, st.ModTime())
	for _, name := range []string{"proc", "sys", "dev", "run"} {
		entries, err := os.ReadDir(dir + "/" + name)
		require.NoError(t, err)
		require.Empty(t, entries)
	}
	require.NoFileExists(t, dir+"/.e2b")
	require.NoDirExists(t, dir+"/lost+found")
	require.FileExists(t, dir+"/tmp/keep")
	data, err := os.ReadFile(dir + "/etc/fstab")
	require.NoError(t, err)
	require.Equal(t, "# root /\nUUID=s /srv ext4 ro 0 0", string(data))
}
func TestRejectEscapingPaths(t *testing.T) {
	t.Parallel()
	dir := t.TempDir()
	outside := t.TempDir()
	write(t, outside+"/local/test", "x")
	require.NoError(t, os.Symlink(outside, dir+"/usr"))
	_, err := normalize(dir)
	require.Error(t, err)
	require.NoError(t, os.Symlink(outside, dir+"/run"))
	require.Error(t, clean(dir))
	require.FileExists(t, outside+"/local/test")
}

// The X4 guest recorded a 69-entry tree before and after GNU chown and
// chmod. Replay which entries need an operation without requiring root.
func TestX4Selection(t *testing.T) {
	t.Parallel()
	f, err := os.Open("testdata/x4.csv")
	require.NoError(t, err)
	defer f.Close()
	rows, err := csv.NewReader(f).ReadAll()
	require.NoError(t, err)
	require.Len(t, rows, 70)
	for _, r := range rows[1:] {
		mode, err := strconv.ParseUint(r[2], 8, 32)
		require.NoError(t, err)
		mode |= map[string]uint64{"lnk": unix.S_IFLNK, "reg": unix.S_IFREG, "dir": unix.S_IFDIR, "fifo": unix.S_IFIFO, "chr": unix.S_IFCHR}[r[1]]
		var changed bool
		switch strings.Split(r[0], "/")[0] {
		case "home":
			if r[0] != "home" {
				changed = needsChown(uint32(mode), r[3] != "1001" || r[4] != "1001", r[5] == "True")
			}
		case "usr", "code":
			if r[0] != "usr" {
				_, changed = targetMode(uint32(mode))
			}
		}
		require.Equal(t, r[6] == "True", changed, r[0])
	}
}
