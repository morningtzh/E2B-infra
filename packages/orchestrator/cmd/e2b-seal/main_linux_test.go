package main

import (
	"encoding/binary"
	"os"
	"testing"

	"github.com/stretchr/testify/require"
)

func TestInspect(t *testing.T) {
	t.Parallel()
	p := t.TempDir() + "/scratch"
	image := make([]byte, 8192)
	b := image[1024:]
	binary.LittleEndian.PutUint32(b, 0xe0f5e1e2)
	b[12] = 12
	binary.LittleEndian.PutUint32(b[36:], 2)
	copy(b[48:], "0123456789abcdef")
	require.NoError(t, os.WriteFile(p, image, 0600))
	const id = "30313233-3435-3637-3839-616263646566"
	n, err := inspect(p, id)
	require.NoError(t, err)
	require.Equal(t, int64(8192), n)
	for _, i := range []int{0, 12, 36, 48} {
		b[i] ^= 1
		require.NoError(t, os.WriteFile(p, image, 0600))
		_, err = inspect(p, id)
		require.Error(t, err)
		b[i] ^= 1
	}
	require.Error(t, execute([]string{"clean"}))
	require.Error(t, execute([]string{"bogus", p}))
}
