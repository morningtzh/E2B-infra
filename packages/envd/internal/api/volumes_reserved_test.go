package api

import (
	"net/http"
	"testing"

	"github.com/stretchr/testify/assert"
	"github.com/stretchr/testify/require"
)

func TestValidateVolumeMountsE2BRoot(t *testing.T) {
	t.Parallel()

	tests := []struct {
		path   string
		reject bool
	}{
		{path: "/run/e2b-root", reject: true},
		{path: "/run/e2b-root/disk", reject: true},
		{path: "/run/e2b-root/layer0", reject: true},
		{path: "/run/e2b-root/a/b", reject: true},
		{path: "/run/e2b-rootx", reject: false},
		{path: "/run/e2b-root-data", reject: false},
		{path: "/run", reject: false},
		{path: "/run/data", reject: false},
		{path: "/run/user/1000/vol", reject: false},
	}

	for _, tt := range tests {
		t.Run(tt.path, func(t *testing.T) {
			t.Parallel()

			err := validateVolumeMounts([]VolumeMount{{NfsTarget: "127.0.0.1:/v", Path: tt.path}})
			if tt.reject {
				require.Error(t, err)
				assert.Contains(t, err.Error(), e2bRootDir)
			} else {
				assert.NoError(t, err)
			}
		})
	}
}

func TestPostVolumesMountRejectsE2BRoot(t *testing.T) {
	t.Parallel()

	a, fake, _ := newVolumesMountTestAPI(t)
	rec := postVolumesMount(t, a, PostVolumesMountJSONBody{
		LifecycleID:  new("lc-1"),
		VolumeMounts: []VolumeMount{{NfsTarget: "127.0.0.1:/v", Path: "/run/e2b-root/disk"}},
	})
	assert.Equal(t, http.StatusBadRequest, rec.Code)
	assert.Contains(t, rec.Body.String(), e2bRootDir)
	assert.Empty(t, fake.mounted)
}
