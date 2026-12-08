package api

import (
	"net/http"
	"os"
	"path/filepath"
	"testing"

	"github.com/rs/zerolog"
	"github.com/stretchr/testify/assert"
	"github.com/stretchr/testify/require"
)

func TestReservedVolumePath(t *testing.T) {
	t.Parallel()

	tests := []struct {
		path     string
		reserved bool
	}{
		{path: "/run/e2b-root", reserved: true},
		{path: "/run/e2b-root/disk", reserved: true},
		{path: "/run/e2b-root/layer0", reserved: true},
		{path: "/run/e2b-root/a/b", reserved: true},
		// Ancestors would cover the whole directory.
		{path: "/run", reserved: true},
		{path: "/", reserved: true},
		// Only a shared prefix.
		{path: "/run/e2b-rootx", reserved: false},
		{path: "/run/e2b-root-data", reserved: false},
		{path: "/ru", reserved: false},
		// Elsewhere under /run is unchanged.
		{path: "/run/data", reserved: false},
		{path: "/run/user/1000/vol", reserved: false},
		{path: "/home/user/data", reserved: false},
	}

	for _, tt := range tests {
		t.Run(tt.path, func(t *testing.T) {
			t.Parallel()
			assert.Equal(t, tt.reserved, reservedVolumePath(tt.path))
		})
	}
}

func TestCheckReservedVolumesResolvesSymlinks(t *testing.T) {
	t.Parallel()

	a, _, root := newNFSTestAPI(t)
	// A link to the reserved directory, and a link to its parent.
	require.NoError(t, os.Symlink(e2bRootDir, filepath.Join(root, "to-root")))
	require.NoError(t, os.Symlink("/run", filepath.Join(root, "to-run")))
	require.NoError(t, os.Symlink("/run/data", filepath.Join(root, "to-run-data")))
	// A relative link through another link.
	require.NoError(t, os.Symlink("to-run/e2b-root", filepath.Join(root, "rel")))
	// A loop is refused as unresolvable, not mounted over.
	require.NoError(t, os.Symlink("loop", filepath.Join(root, "loop")))

	for _, tt := range []struct {
		path   string
		reject bool
	}{
		{path: filepath.Join(root, "to-root"), reject: true},
		{path: filepath.Join(root, "to-root", "disk"), reject: true},
		{path: filepath.Join(root, "to-run"), reject: true},
		{path: filepath.Join(root, "to-run", "e2b-root", "layer0"), reject: true},
		{path: filepath.Join(root, "to-run-data"), reject: false},
		{path: filepath.Join(root, "plain", "dir"), reject: false},
		{path: filepath.Join(root, "rel"), reject: true},
		{path: filepath.Join(root, "loop"), reject: true},
	} {
		err := a.checkReservedVolumes([]VolumeMount{{NfsTarget: "127.0.0.1:/v", Path: tt.path}})
		if tt.reject {
			require.Error(t, err, tt.path)
			assert.Regexp(t, "reserved|symbolic links", err.Error(), tt.path)
		} else {
			assert.NoError(t, err, tt.path)
		}
	}
}

func TestPostVolumesMountRejectsReservedPaths(t *testing.T) {
	t.Parallel()

	for _, path := range []string{"/run/e2b-root/disk", "/run"} {
		t.Run(path, func(t *testing.T) {
			t.Parallel()

			a, fake, _ := newVolumesMountTestAPI(t)
			rec := postVolumesMount(t, a, PostVolumesMountJSONBody{
				LifecycleID:  new("lc-1"),
				VolumeMounts: []VolumeMount{{NfsTarget: "127.0.0.1:/v", Path: path}},
			})
			assert.Equal(t, http.StatusBadRequest, rec.Code)
			assert.Contains(t, rec.Body.String(), "reserved")
			assert.Empty(t, fake.ops, "nothing is unmounted, created or mounted")
		})
	}
}

func TestSetupNFSRejectsReservedPathsBeforeTouchingAnything(t *testing.T) {
	t.Parallel()

	a, fake, root := newNFSTestAPI(t)
	mounts := append(volumes(root, "a"), VolumeMount{NfsTarget: "127.0.0.1:/v", Path: "/run/e2b-root/disk"})

	err := a.setupNFS(t.Context(), zerolog.Nop(), new("lc-1"), mounts)
	require.Error(t, err)
	assert.Contains(t, err.Error(), "reserved")
	assert.Empty(t, fake.ops, "the valid volume is not mounted either")
}

func TestFollowLinksReportsErrorsOtherThanNotExist(t *testing.T) {
	t.Parallel()

	root := t.TempDir()
	file := filepath.Join(root, "file")
	require.NoError(t, os.WriteFile(file, nil, 0o644))

	// A component below a regular file: ENOTDIR, which is not "does not exist".
	_, err := followLinks(filepath.Join(file, "child"))
	require.Error(t, err)
	assert.False(t, os.IsNotExist(err))

	// A missing component still ends the walk without an error.
	got, err := followLinks(filepath.Join(root, "missing", "child"))
	require.NoError(t, err)
	assert.Equal(t, filepath.Join(root, "missing", "child"), got)
}
