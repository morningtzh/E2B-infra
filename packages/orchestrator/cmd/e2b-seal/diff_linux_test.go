package main

import (
	"os"
	"testing"
	"time"

	"github.com/stretchr/testify/require"
	"golang.org/x/sys/unix"
)

func TestDiff(t *testing.T) {
	t.Parallel()
	dir := t.TempDir()
	m, l, u, s, list := dir+"/merged", dir+"/lower", dir+"/upper", dir+"/stage", dir+"/list"
	write(t, l+"/keep", "same")
	write(t, m+"/keep", "same")
	for _, view := range []string{m, u} {
		write(t, view+"/.e2b", "build")
		write(t, view+"/run/runtime", "tmp")
		write(t, view+"/nested/add", "new")
		require.NoError(t, os.Link(view+"/nested/add", view+"/link\nname"))
		require.NoError(t, os.Symlink("/dest", view+"/sym"))
		require.NoError(t, os.Link(view+"/sym", view+"/sym2"))
		require.NoError(t, unix.Mkfifo(view+"/fifo", 0600))
		require.NoError(t, os.Link(view+"/fifo", view+"/fifo2"))
	}
	stamp := time.Unix(123456789, 123456789)
	for _, path := range []string{m, m + "/nested"} {
		require.NoError(t, os.Chtimes(path, stamp, stamp))
	}
	require.NoError(t, diff(m, l, u, s, list))
	require.NoError(t, unxattr(list))
	for _, name := range []string{"/keep", "/.e2b", "/run/runtime"} {
		require.NoFileExists(t, s+name)
	}
	for _, pair := range [][2]string{{"/link\nname", "/nested/add"}, {"/sym", "/sym2"}, {"/fifo", "/fifo2"}} {
		a, err := os.Lstat(s + pair[0])
		require.NoError(t, err)
		b, err := os.Lstat(s + pair[1])
		require.NoError(t, err)
		require.True(t, os.SameFile(a, b))
	}
	for _, path := range []string{s, s + "/nested"} {
		info, err := os.Stat(path)
		require.NoError(t, err)
		require.Equal(t, stamp.UnixNano(), info.ModTime().UnixNano())
	}
	require.Error(t, diff(m, l, u, s, list))
}

func TestSeedUpper(t *testing.T) {
	t.Parallel()
	layer, upper := t.TempDir(), t.TempDir()
	stamp := time.Unix(1590000000, 123)
	require.NoError(t, os.Chtimes(layer, stamp, stamp))
	require.NoError(t, os.Chmod(layer, 0751))
	require.NoError(t, seedUpper(layer, upper))
	info, err := os.Stat(upper)
	require.NoError(t, err)
	require.Equal(t, stamp.UnixNano(), info.ModTime().UnixNano())
	require.Equal(t, os.FileMode(0751), info.Mode().Perm())
	write(t, upper+"/change", "x")
	require.Error(t, seedUpper(layer, upper))
}

func TestCopyRenamedSubtree(t *testing.T) {
	t.Parallel()
	dir := t.TempDir()
	src, dst := dir+"/source", dir+"/dest"
	write(t, src+"/sub/file", "content")
	require.NoError(t, os.Link(src+"/sub/file", src+"/link"))
	require.NoError(t, os.Symlink("/no-such-path", src+"/sym"))
	require.NoError(t, unix.Setxattr(src+"/sub/file", "user.sample", []byte{0, 1, 2}, 0))
	d := delta{seen: make(map[inode]string)}
	require.NoError(t, d.directory(src, "", "", dst, ".", true))
	a, err := os.Stat(dst + "/sub/file")
	require.NoError(t, err)
	b, err := os.Stat(dst + "/link")
	require.NoError(t, err)
	require.True(t, os.SameFile(a, b))
	value, err := xattr(dst+"/link", "user.sample")
	require.NoError(t, err)
	require.Equal(t, []byte{0, 1, 2}, value)
	target, err := os.Readlink(dst + "/sym")
	require.NoError(t, err)
	require.Equal(t, "/no-such-path", target)
}
