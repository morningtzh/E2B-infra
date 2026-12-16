package layerstore

import (
	"context"
	"crypto/sha256"
	"errors"
	"fmt"
	"io"
	"io/fs"
	"os"
	"path/filepath"
)

// Import publishes a sealed team layer on this node. Keep it separate from
// the read-side interface so runtime-only stores need no write access.
func (s *StaticLayerStore) Import(ctx context.Context, ref LayerRef, src string, h Holder) (Handle, string, error) {
	if err := ctx.Err(); err != nil {
		return Handle{}, "", err
	}
	if err := ref.Validate(); err != nil {
		return Handle{}, "", err
	}
	if ref.Scope == ScopePlatform {
		return Handle{}, "", fmt.Errorf("%w: a build cannot import platform layers", ErrInvalidRef)
	}
	if err := h.Validate(); err != nil {
		return Handle{}, "", err
	}
	dst := s.paths.LocalPath(ref)
	if err := publish(ctx, ref, src, dst); err != nil {
		return Handle{}, "", fmt.Errorf("import layer: %w", err)
	}
	return s.Acquire(ctx, ref, h)
}

func publish(ctx context.Context, ref LayerRef, src, dst string) error {
	dir := filepath.Dir(dst)
	if err := os.MkdirAll(dir, 0755); err != nil {
		return err
	}
	tmp, err := os.CreateTemp(dir, ".seal-*")
	if err != nil {
		return err
	}
	defer os.Remove(tmp.Name())
	if err := verifyCopy(ctx, ref, src, tmp); err != nil {
		tmp.Close()
		return err
	}
	if err := tmp.Chmod(0444); err != nil {
		tmp.Close()
		return err
	}
	if err := errors.Join(tmp.Sync(), tmp.Close()); err != nil {
		return err
	}
	if err := ctx.Err(); err != nil {
		return err
	}
	// Atomic no-replace, including across independent builder processes.
	if err := os.Link(tmp.Name(), dst); errors.Is(err, fs.ErrExist) {
		return verifyCopy(ctx, ref, dst, io.Discard)
	} else if err != nil {
		return err
	}
	return nil
}

func verifyCopy(ctx context.Context, ref LayerRef, path string, dst io.Writer) error {
	st, err := os.Lstat(path)
	if err != nil {
		return err
	}
	if !st.Mode().IsRegular() || st.Size() != ref.Length {
		return fmt.Errorf("%w: invalid layer file or size", ErrLayerCorrupt)
	}
	f, err := os.Open(path)
	if err != nil {
		return err
	}
	defer f.Close()
	hash := sha256.New()
	out := io.MultiWriter(dst, hash)
	buf := make([]byte, 128<<10)
	for {
		if err := ctx.Err(); err != nil {
			return err
		}
		n, err := f.Read(buf)
		if n > 0 {
			if _, e := out.Write(buf[:n]); e != nil {
				return e
			}
		}
		if errors.Is(err, io.EOF) {
			break
		}
		if err != nil {
			return err
		}
	}
	if fmt.Sprintf("%x", hash.Sum(nil)) != ref.Digest {
		return fmt.Errorf("%w: layer digest mismatch", ErrLayerCorrupt)
	}
	return nil
}
