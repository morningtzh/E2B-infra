package layerstore

import (
	"crypto/sha256"
	"fmt"
	"github.com/stretchr/testify/require"
	"os"
	"path/filepath"
	"testing"
)

func TestStaticImport(t *testing.T) {
	t.Parallel()
	store, paths := newStaticStore(t)
	ref := teamRef()
	data := make([]byte, LayerAlignment)
	src := filepath.Join(t.TempDir(), "layer")
	require.NoError(t, os.WriteFile(src, data, 0600))
	_, _, err := store.Import(t.Context(), ref, src, sandboxHolder())
	require.ErrorIs(t, err, ErrLayerCorrupt)
	ref.Digest = fmt.Sprintf("%x", sha256.Sum256(data))
	h, p, err := store.Import(t.Context(), ref, src, sandboxHolder())
	require.NoError(t, err)
	require.Equal(t, paths.LocalPath(ref), p)
	first, err := os.Stat(p)
	require.NoError(t, err)
	h2, _, err := store.Import(t.Context(), ref, src, sandboxHolder())
	require.NoError(t, err)
	second, err := os.Stat(p)
	require.NoError(t, err)
	require.True(t, os.SameFile(first, second))
	require.Equal(t, 2, store.HolderCount())
	require.NoError(t, store.Release(h))
	require.NoError(t, store.Release(h))
	require.NoError(t, store.Release(h2))
	require.Zero(t, store.HolderCount())
	require.NoError(t, os.Truncate(src, 1))
	_, _, err = store.Import(t.Context(), ref, src, sandboxHolder())
	require.ErrorIs(t, err, ErrLayerCorrupt)
	require.NoError(t, os.WriteFile(src, data, 0600))
	data[0] = 1
	require.NoError(t, os.Chmod(p, 0600))
	require.NoError(t, os.WriteFile(p, data, 0600))
	_, _, err = store.Import(t.Context(), ref, src, sandboxHolder())
	require.ErrorIs(t, err, ErrLayerCorrupt)
	entries, err := os.ReadDir(filepath.Dir(p))
	require.NoError(t, err)
	require.Len(t, entries, 1)
}
