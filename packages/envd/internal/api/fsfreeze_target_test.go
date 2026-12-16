package api

import (
	"errors"
	"net/http"
	"net/http/httptest"
	"sync"
	"testing"

	"github.com/stretchr/testify/assert"
	"github.com/stretchr/testify/require"
)

// fakeHeld records what was done to one opened filesystem.
type fakeHeld struct {
	mu        sync.Mutex
	path      string
	freezeErr error
	thawErr   error
	freezes   int
	thaws     int
	closed    bool
}

func (h *fakeHeld) Path() string { return h.path }

func (h *fakeHeld) Freeze() error {
	h.mu.Lock()
	defer h.mu.Unlock()
	h.freezes++

	return h.freezeErr
}

func (h *fakeHeld) Thaw() error {
	h.mu.Lock()
	defer h.mu.Unlock()
	if h.thawErr != nil {
		return h.thawErr
	}
	h.thaws++

	return nil
}

func (h *fakeHeld) Close() error {
	h.mu.Lock()
	defer h.mu.Unlock()
	h.closed = true

	return nil
}

// fakeTargets answers the root type and hands out disks in order.
type fakeTargets struct {
	mu         sync.Mutex
	overlay    bool
	overlayErr error
	openErr    error
	disks      []*fakeHeld
	opened     []*fakeHeld
}

func (t *fakeTargets) RootIsOverlay() (bool, error) {
	t.mu.Lock()
	defer t.mu.Unlock()

	return t.overlay, t.overlayErr
}

func (t *fakeTargets) OpenWritableDisk() (heldFilesystem, error) {
	t.mu.Lock()
	defer t.mu.Unlock()
	if t.openErr != nil {
		return nil, t.openErr
	}
	d := &fakeHeld{path: writableDiskMountpoint}
	if len(t.disks) > 0 {
		d, t.disks = t.disks[0], t.disks[1:]
	}
	t.opened = append(t.opened, d)

	return d, nil
}

func (t *fakeTargets) set(fn func(t *fakeTargets)) {
	t.mu.Lock()
	defer t.mu.Unlock()
	fn(t)
}

func newAPIWithTargets(f *fakeFreezer, targets *fakeTargets) *API {
	api := newAPIWithFreezer(f)
	api.freezeTargets = targets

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

func TestFsfreezeExt4Root(t *testing.T) {
	t.Parallel()

	t.Run("freezes and thaws / by path", func(t *testing.T) {
		t.Parallel()
		f := &fakeFreezer{}
		targets := &fakeTargets{}
		api := newAPIWithTargets(f, targets)

		require.Equal(t, http.StatusNoContent, postFsfreeze(t, api))
		require.Equal(t, http.StatusNoContent, postFsthaw(t, api))
		assert.Equal(t, []string{rootfsMountpoint}, f.frozen)
		assert.Equal(t, []string{rootfsMountpoint}, f.thawed)
		assert.Empty(t, targets.opened, "an ext4 root never opens the writable disk")
	})

	t.Run("an unknown root type keeps /", func(t *testing.T) {
		t.Parallel()
		f := &fakeFreezer{}
		api := newAPIWithTargets(f, &fakeTargets{overlayErr: errors.New("statfs /: io error")})

		require.Equal(t, http.StatusNoContent, postFsfreeze(t, api))
		require.Equal(t, http.StatusNoContent, postFsthaw(t, api))
		assert.Equal(t, []string{rootfsMountpoint}, f.frozen)
		assert.Equal(t, []string{rootfsMountpoint}, f.thawed)
	})

	t.Run("a failed freeze of / is not thawed", func(t *testing.T) {
		t.Parallel()
		f := &fakeFreezer{freezeErr: errors.New("FIFREEZE /: io error")}
		api := newAPIWithTargets(f, &fakeTargets{})

		assert.Equal(t, http.StatusInternalServerError, postFsfreeze(t, api))
		assert.Empty(t, f.thawed)
	})
}

func TestFsfreezeOverlayRoot(t *testing.T) {
	t.Parallel()

	t.Run("freezes and thaws the one opened disk", func(t *testing.T) {
		t.Parallel()
		f := &fakeFreezer{}
		disk := &fakeHeld{path: writableDiskMountpoint}
		targets := &fakeTargets{overlay: true, disks: []*fakeHeld{disk}}
		api := newAPIWithTargets(f, targets)

		require.Equal(t, http.StatusNoContent, postFsfreeze(t, api))
		assert.Equal(t, 1, disk.freezes)
		assert.False(t, disk.closed, "the frozen disk stays open until thawed")

		require.Equal(t, http.StatusNoContent, postFsthaw(t, api))
		assert.Equal(t, 1, disk.thaws)
		assert.True(t, disk.closed)
		assert.Nil(t, api.frozenDisk)
		assert.Len(t, targets.opened, 1, "the thaw does not look the disk up again")
		assert.Empty(t, f.frozen, "/ is never frozen on an overlay root")
		assert.Empty(t, f.thawed)
	})

	// The rollback thaw must reach the filesystem that was frozen even when the
	// layout it was found by is no longer readable or has changed.
	for name, change := range map[string]func(t *fakeTargets){
		"root type unreadable":   func(t *fakeTargets) { t.overlayErr = errors.New("statfs /: io error"); t.overlay = false },
		"root now looks ext4":    func(t *fakeTargets) { t.overlay = false },
		"disk no longer matches": func(t *fakeTargets) { t.openErr = errors.New("not the overlay root's writable disk") },
	} {
		t.Run("rollback thaws the frozen disk when "+name, func(t *testing.T) {
			t.Parallel()
			f := &fakeFreezer{}
			disk := &fakeHeld{path: writableDiskMountpoint}
			targets := &fakeTargets{overlay: true, disks: []*fakeHeld{disk}}
			api := newAPIWithTargets(f, targets)

			require.Equal(t, http.StatusNoContent, postFsfreeze(t, api))
			targets.set(change)

			require.Equal(t, http.StatusNoContent, postFsthaw(t, api))
			assert.Equal(t, 1, disk.thaws)
			assert.Empty(t, f.thawed, "/ is not thawed in place of the disk")
		})
	}

	t.Run("a disk that fails verification is not frozen", func(t *testing.T) {
		t.Parallel()
		f := &fakeFreezer{}
		api := newAPIWithTargets(f, &fakeTargets{overlay: true, openErr: errNotWritableDisk})

		assert.Equal(t, http.StatusInternalServerError, postFsfreeze(t, api))
		assert.Empty(t, f.frozen, "nothing else is frozen instead")
		assert.Nil(t, api.frozenDisk)
	})

	t.Run("a failed freeze thaws and releases the same disk", func(t *testing.T) {
		t.Parallel()
		f := &fakeFreezer{}
		disk := &fakeHeld{path: writableDiskMountpoint, freezeErr: errors.New("FIFREEZE: io error")}
		api := newAPIWithTargets(f, &fakeTargets{overlay: true, disks: []*fakeHeld{disk}})

		assert.Equal(t, http.StatusInternalServerError, postFsfreeze(t, api))
		assert.Equal(t, 1, disk.thaws)
		assert.True(t, disk.closed)
		assert.Nil(t, api.frozenDisk)
		assert.Empty(t, f.thawed)
	})

	t.Run("a failed freeze reports the freeze error when the thaw fails too", func(t *testing.T) {
		t.Parallel()
		disk := &fakeHeld{path: writableDiskMountpoint, freezeErr: errors.New("FIFREEZE: io error"), thawErr: errors.New("FITHAW: io error")}
		api := newAPIWithTargets(&fakeFreezer{}, &fakeTargets{overlay: true, disks: []*fakeHeld{disk}})

		assert.Equal(t, http.StatusInternalServerError, postFsfreeze(t, api))
		assert.True(t, disk.closed)
	})

	t.Run("a failed thaw keeps the disk for the retry", func(t *testing.T) {
		t.Parallel()
		disk := &fakeHeld{path: writableDiskMountpoint}
		targets := &fakeTargets{overlay: true, disks: []*fakeHeld{disk}}
		api := newAPIWithTargets(&fakeFreezer{}, targets)

		require.Equal(t, http.StatusNoContent, postFsfreeze(t, api))
		disk.mu.Lock()
		disk.thawErr = errors.New("FITHAW: io error")
		disk.mu.Unlock()
		assert.Equal(t, http.StatusInternalServerError, postFsthaw(t, api))
		assert.False(t, disk.closed)

		disk.mu.Lock()
		disk.thawErr = nil
		disk.mu.Unlock()
		require.Equal(t, http.StatusNoContent, postFsthaw(t, api))
		assert.Equal(t, 1, disk.thaws)
		assert.True(t, disk.closed)
		assert.Len(t, targets.opened, 1)
	})

	t.Run("a second freeze asks the kernel again on the held disk", func(t *testing.T) {
		t.Parallel()
		disk := &fakeHeld{path: writableDiskMountpoint}
		targets := &fakeTargets{overlay: true, disks: []*fakeHeld{disk}}
		api := newAPIWithTargets(&fakeFreezer{}, targets)

		require.Equal(t, http.StatusNoContent, postFsfreeze(t, api))
		require.Equal(t, http.StatusNoContent, postFsfreeze(t, api))
		assert.Equal(t, 2, disk.freezes, "FIFREEZE runs again; EBUSY is what makes it idempotent")
		assert.Len(t, targets.opened, 1, "the held descriptor is reused, the path is not looked up")
		assert.Same(t, disk, api.frozenDisk)
	})

	t.Run("a failed second freeze thaws and releases the held disk", func(t *testing.T) {
		t.Parallel()
		disk := &fakeHeld{path: writableDiskMountpoint}
		targets := &fakeTargets{overlay: true, disks: []*fakeHeld{disk}}
		api := newAPIWithTargets(&fakeFreezer{}, targets)

		require.Equal(t, http.StatusNoContent, postFsfreeze(t, api))
		disk.mu.Lock()
		disk.freezeErr = errors.New("FIFREEZE: io error")
		disk.mu.Unlock()
		assert.Equal(t, http.StatusInternalServerError, postFsfreeze(t, api))
		assert.Equal(t, 1, disk.thaws)
		assert.True(t, disk.closed)
		assert.Nil(t, api.frozenDisk)
	})

	t.Run("a thaw with nothing held thaws the verified disk", func(t *testing.T) {
		t.Parallel()
		f := &fakeFreezer{}
		disk := &fakeHeld{path: writableDiskMountpoint}
		api := newAPIWithTargets(f, &fakeTargets{overlay: true, disks: []*fakeHeld{disk}})

		require.Equal(t, http.StatusNoContent, postFsthaw(t, api))
		assert.Equal(t, 1, disk.thaws)
		assert.True(t, disk.closed)
		assert.Empty(t, f.thawed)
	})

	t.Run("a thaw with nothing held and no verified disk fails", func(t *testing.T) {
		t.Parallel()
		f := &fakeFreezer{}
		api := newAPIWithTargets(f, &fakeTargets{overlay: true, openErr: errNotWritableDisk})

		assert.Equal(t, http.StatusInternalServerError, postFsthaw(t, api))
		assert.Empty(t, f.thawed)
	})
}

func TestOverlayUpperdir(t *testing.T) {
	t.Parallel()

	const overlayRoot = "22 1 0:20 / / rw,relatime shared:1 - overlay overlay rw,lowerdir=/run/e2b-root/layer0,upperdir=/run/e2b-root/disk/upper,workdir=/run/e2b-root/disk/work,redirect_dir=on\n"
	const disk = "25 24 254:0 / /run/e2b-root/disk rw,relatime shared:4 - ext4 /dev/vda rw,discard\n"
	const shadowingExt4 = "40 22 254:16 / / rw - ext4 /dev/vdb rw\n"

	tests := []struct {
		name      string
		mountinfo string
		id        uint64
		want      string
		wantErr   string
	}{
		{name: "found by mount id", mountinfo: overlayRoot + disk, id: 22, want: "/run/e2b-root/disk/upper"},
		// An ext4 stacked on the overlay is listed first, then the overlay: the
		// visible root is whichever ID statx reports, not the last / line.
		{name: "line order does not matter", mountinfo: shadowingExt4 + overlayRoot + disk, id: 22, want: "/run/e2b-root/disk/upper"},
		{name: "the visible root is ext4", mountinfo: overlayRoot + shadowingExt4 + disk, id: 40, wantErr: "not overlay"},
		{name: "unknown mount id", mountinfo: overlayRoot, id: 99, wantErr: "not in mountinfo"},
		{name: "overlay without upperdir", mountinfo: "22 1 0:20 / / ro - overlay overlay ro,lowerdir=/a:/b\n", id: 22, wantErr: "no upperdir"},
		{name: "octal escapes", mountinfo: `22 1 0:20 / / rw - overlay overlay rw,lowerdir=/a,upperdir=/up\054per\040dir,workdir=/w` + "\n", id: 22, want: "/up,per dir"},
		{name: "malformed line", mountinfo: "22 1 0:20 / / rw shared:1\n", id: 22, wantErr: "malformed"},
	}

	for _, tt := range tests {
		t.Run(tt.name, func(t *testing.T) {
			t.Parallel()

			got, err := overlayUpperdir([]byte(tt.mountinfo), tt.id)
			if tt.wantErr != "" {
				require.Error(t, err)
				assert.Contains(t, err.Error(), tt.wantErr)

				return
			}
			require.NoError(t, err)
			assert.Equal(t, tt.want, got)
		})
	}
}

func TestHoldFsFreezeForUpgrade(t *testing.T) {
	t.Parallel()

	t.Run("refused while a frozen disk is held", func(t *testing.T) {
		t.Parallel()
		disk := &fakeHeld{path: writableDiskMountpoint}
		api := newAPIWithTargets(&fakeFreezer{}, &fakeTargets{overlay: true, disks: []*fakeHeld{disk}})
		require.Equal(t, http.StatusNoContent, postFsfreeze(t, api))

		_, err := api.HoldFsFreezeForUpgrade(t.Context())
		require.ErrorIs(t, err, ErrFilesystemFrozen)
		// The lock was given back: the rollback thaw still runs.
		require.Equal(t, http.StatusNoContent, postFsthaw(t, api))

		release, err := api.HoldFsFreezeForUpgrade(t.Context())
		require.NoError(t, err, "allowed once thawed")
		release()
	})

	t.Run("allowed on an ext4 root, and blocks freezes until released", func(t *testing.T) {
		t.Parallel()
		f := &fakeFreezer{}
		api := newAPIWithTargets(f, &fakeTargets{})

		release, err := api.HoldFsFreezeForUpgrade(t.Context())
		require.NoError(t, err)
		assert.False(t, api.fsFreezeLock.TryAcquire(1), "the freeze lock is held across the handover")
		release()
		require.Equal(t, http.StatusNoContent, postFsfreeze(t, api))
		assert.Equal(t, []string{rootfsMountpoint}, f.frozen)
	})
}
