package api

import (
	"errors"
	"net/http"
	"net/http/httptest"
	"testing"

	"github.com/stretchr/testify/assert"
	"github.com/stretchr/testify/require"
)

// mountinfoExt4Root is a template booted straight from rootfs.ext4.
const mountinfoExt4Root = `21 1 254:0 / / rw,relatime shared:1 - ext4 /dev/vda rw,discard
22 21 0:5 / /dev rw,nosuid shared:2 - devtmpfs devtmpfs rw,size=1012040k,nr_inodes=253010,mode=755
23 21 0:21 / /run rw,nosuid,nodev shared:3 - tmpfs tmpfs rw,mode=755
`

// mountinfoOverlayRoot is an EROFS template after the initramfs switched to the
// overlay root and moved /run, with the writable disk and one layer under it.
const mountinfoOverlayRoot = `22 1 0:20 / / rw,relatime shared:1 - overlay overlay rw,lowerdir=/run/e2b-root/layer0,upperdir=/run/e2b-root/disk/upper,workdir=/run/e2b-root/disk/work,redirect_dir=on
23 22 0:5 / /dev rw,nosuid shared:2 - devtmpfs devtmpfs rw,size=1012040k,nr_inodes=253010,mode=755
24 22 0:21 / /run rw,nosuid,nodev shared:3 - tmpfs tmpfs rw,mode=755
25 24 254:0 / /run/e2b-root/disk rw,relatime shared:4 - ext4 /dev/vda rw,discard
26 24 259:0 / /run/e2b-root/layer0 ro,relatime shared:5 - erofs /dev/pmem0 ro,dax=always
`

func TestFreezeMountpointFrom(t *testing.T) {
	t.Parallel()

	tests := []struct {
		name      string
		mountinfo string
		want      string
	}{
		{name: "ext4 root", mountinfo: mountinfoExt4Root, want: rootfsMountpoint},
		{name: "overlay root with the writable disk", mountinfo: mountinfoOverlayRoot, want: writableDiskMountpoint},
		{
			name: "overlay root without the writable disk",
			mountinfo: `22 1 0:20 / / rw,relatime - overlay overlay rw,lowerdir=/a,upperdir=/b,workdir=/c
24 22 0:21 / /run rw,nosuid,nodev - tmpfs tmpfs rw,mode=755
`,
			want: rootfsMountpoint,
		},
		{
			name: "ext4 root with something mounted at the disk path",
			mountinfo: mountinfoExt4Root + `30 23 254:16 / /run/e2b-root/disk rw,relatime - ext4 /dev/vdb rw
`,
			want: rootfsMountpoint,
		},
		{
			name: "the last mount stacked on / wins",
			mountinfo: `1 1 0:2 / / rw - rootfs rootfs rw
` + mountinfoOverlayRoot,
			want: writableDiskMountpoint,
		},
		{
			name: "an ext4 mounted over the overlay root wins",
			mountinfo: mountinfoOverlayRoot + `40 22 254:16 / / rw,relatime - ext4 /dev/vdb rw
`,
			want: rootfsMountpoint,
		},
		{
			name: "malformed lines are skipped",
			mountinfo: "garbage\n22 1 0:20 / / rw\n\n" + `22 1 0:20 / / rw,relatime - overlay overlay rw
25 24 254:0 / /run/e2b-root/disk rw,relatime - ext4 /dev/vda rw,discard
`,
			want: writableDiskMountpoint,
		},
		{name: "empty", mountinfo: "", want: rootfsMountpoint},
	}

	for _, tt := range tests {
		t.Run(tt.name, func(t *testing.T) {
			t.Parallel()
			assert.Equal(t, tt.want, freezeMountpointFrom([]byte(tt.mountinfo)))
		})
	}
}

func newAPIWithMountinfo(f *fakeFreezer, mountinfo string, readErr error) *API {
	api := newAPIWithFreezer(f)
	api.readMountinfo = func() ([]byte, error) {
		if readErr != nil {
			return nil, readErr
		}

		return []byte(mountinfo), nil
	}

	return api
}

func postFsfreeze(t *testing.T, api *API) int {
	t.Helper()

	req, err := http.NewRequestWithContext(t.Context(), http.MethodPost, "/fsfreeze", http.NoBody)
	require.NoError(t, err)
	rec := httptest.NewRecorder()
	api.PostFsfreeze(rec, req)

	return rec.Code
}

func postFsthaw(t *testing.T, api *API) int {
	t.Helper()

	req, err := http.NewRequestWithContext(t.Context(), http.MethodPost, "/fsthaw", http.NoBody)
	require.NoError(t, err)
	rec := httptest.NewRecorder()
	api.PostFsthaw(rec, req)

	return rec.Code
}

func TestPostFsfreeze_PicksFilesystem(t *testing.T) {
	t.Parallel()

	t.Run("ext4 root freezes and thaws /", func(t *testing.T) {
		t.Parallel()
		f := &fakeFreezer{}
		api := newAPIWithMountinfo(f, mountinfoExt4Root, nil)

		require.Equal(t, http.StatusNoContent, postFsfreeze(t, api))
		require.Equal(t, http.StatusNoContent, postFsthaw(t, api))
		assert.Equal(t, []string{rootfsMountpoint}, f.frozen)
		assert.Equal(t, []string{rootfsMountpoint}, f.thawed)
	})

	t.Run("overlay root freezes and thaws the writable disk", func(t *testing.T) {
		t.Parallel()
		f := &fakeFreezer{}
		api := newAPIWithMountinfo(f, mountinfoOverlayRoot, nil)

		require.Equal(t, http.StatusNoContent, postFsfreeze(t, api))
		require.Equal(t, http.StatusNoContent, postFsthaw(t, api))
		assert.Equal(t, []string{writableDiskMountpoint}, f.frozen)
		assert.Equal(t, []string{writableDiskMountpoint}, f.thawed)
	})

	t.Run("unreadable mountinfo keeps /", func(t *testing.T) {
		t.Parallel()
		f := &fakeFreezer{}
		api := newAPIWithMountinfo(f, "", errors.New("no /proc"))

		require.Equal(t, http.StatusNoContent, postFsfreeze(t, api))
		assert.Equal(t, []string{rootfsMountpoint}, f.frozen)
	})
}

func TestPostFsfreeze_FailedFreeze(t *testing.T) {
	t.Parallel()

	t.Run("overlay root thaws the writable disk", func(t *testing.T) {
		t.Parallel()
		f := &fakeFreezer{freezeErr: errors.New("FIFREEZE /run/e2b-root/disk: io error")}
		api := newAPIWithMountinfo(f, mountinfoOverlayRoot, nil)

		assert.Equal(t, http.StatusInternalServerError, postFsfreeze(t, api))
		assert.Empty(t, f.frozen)
		assert.Equal(t, []string{writableDiskMountpoint}, f.thawed)
	})

	t.Run("overlay root still reports the freeze error when the thaw fails too", func(t *testing.T) {
		t.Parallel()
		f := &fakeFreezer{
			freezeErr: errors.New("FIFREEZE /run/e2b-root/disk: io error"),
			thawErr:   errors.New("FITHAW /run/e2b-root/disk: io error"),
		}
		api := newAPIWithMountinfo(f, mountinfoOverlayRoot, nil)

		assert.Equal(t, http.StatusInternalServerError, postFsfreeze(t, api))
		assert.Empty(t, f.thawed)
	})

	t.Run("ext4 root does not thaw", func(t *testing.T) {
		t.Parallel()
		f := &fakeFreezer{freezeErr: errors.New("FIFREEZE /: io error")}
		api := newAPIWithMountinfo(f, mountinfoExt4Root, nil)

		assert.Equal(t, http.StatusInternalServerError, postFsfreeze(t, api))
		assert.Empty(t, f.frozen)
		assert.Empty(t, f.thawed)
	})
}
