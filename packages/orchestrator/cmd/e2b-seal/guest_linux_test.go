//go:build seal_guest

package main

import (
	"fmt"
	"github.com/stretchr/testify/require"
	"golang.org/x/sys/unix"
	"os"
	"os/exec"
	"path/filepath"
	"testing"
)

// Run on ext4 in the bare-metal test guest. Missing privilege or tools
// must fail this suite instead of silently skipping an acceptance check.
func TestGNUOwnershipEffects(t *testing.T) {
	require.Zero(t, os.Geteuid())
	root := t.TempDir()
	write(t, root+"/etc/passwd", "user:x:1001:1001:user:/home/user:/bin/bash\n")
	write(t, root+"/etc/group", "user:x:1001:\n")
	for _, home := range []string{root + "/home/user", root + "/gnu"} {
		for _, name := range []string{"usersuid", "usersgid", "usercap", "plain"} {
			file := filepath.Join(home, name)
			write(t, file, "data")
			require.NoError(t, os.Chown(file, 1001, 1001))
			require.NoError(t, unix.Chmod(file, 0755|map[string]uint32{"usersuid": 04000, "usersgid": 02000}[name]))
		}
		require.NoError(t, os.Chown(home, 1001, 1001))
		require.NoError(t, exec.Command("setcap", "cap_net_raw+ep", home+"/usercap").Run())
	}
	require.NoError(t, exec.Command("chown", "-R", "1001:1001", root+"/gnu").Run())
	count, err := normalize(root)
	require.NoError(t, err)
	require.Equal(t, 3, count)
	for _, name := range []string{"usersuid", "usersgid", "usercap", "plain"} {
		for _, home := range []string{"gnu", "home/user"} {
			file := filepath.Join(root, home, name)
			var st unix.Stat_t
			require.NoError(t, unix.Stat(file, &st))
			require.Equal(t, "1001:1001 755", fmt.Sprintf("%d:%d %o", st.Uid, st.Gid, st.Mode&07777))
			_, err = xattr(file, "security.capability")
			require.ErrorIs(t, err, unix.ENODATA)
		}
	}
	count, err = normalize(root)
	require.NoError(t, err)
	require.Zero(t, count)
}

func TestWhiteoutAndOpaque(t *testing.T) {
	require.Zero(t, os.Geteuid())
	dir := t.TempDir()
	m, l, u, s := dir+"/merged", dir+"/lower", dir+"/upper", dir+"/stage"
	write(t, l+"/deleted", "old")
	write(t, l+"/replaced/old", "old")
	for _, view := range []string{m, u} {
		write(t, view+"/replaced/new", "new")
	}
	require.NoError(t, unix.Mknod(u+"/deleted", unix.S_IFCHR, 0))
	require.NoError(t, unix.Lsetxattr(u+"/replaced", overlayPrefix+"opaque", []byte("y"), 0))
	require.NoError(t, unix.Lsetxattr(u+"/replaced/new", overlayPrefix+"origin", []byte{1}, 0))
	require.NoError(t, diff(m, l, u, s, dir+"/entries"))
	require.NoError(t, unxattr(dir+"/entries"))
	var st unix.Stat_t
	require.NoError(t, unix.Lstat(s+"/deleted", &st))
	require.Equal(t, uint32(unix.S_IFCHR), st.Mode&unix.S_IFMT)
	require.Zero(t, st.Rdev)
	require.NoFileExists(t, s+"/replaced/old")
	opq, err := opaque(s + "/replaced")
	require.NoError(t, err)
	require.True(t, opq)
	_, err = xattr(s+"/replaced/new", overlayPrefix+"origin")
	require.ErrorIs(t, err, unix.ENODATA)
}
