//go:build !linux

package fsfreeze

import (
	"errors"
	"os"
)

var errUnsupported = errors.New("filesystem freezing is only supported on Linux")

// FreezeFile is not supported outside Linux.
func FreezeFile(*os.File) error { return errUnsupported }

// ThawFile is not supported outside Linux.
func ThawFile(*os.File) error { return errUnsupported }

// New returns a no-op Freezer on non-Linux platforms; filesystem freezing is a
// Linux-only kernel feature.
func New() Freezer {
	return noopFreezer{}
}

type noopFreezer struct{}

func (noopFreezer) Freeze(string) error { return nil }

func (noopFreezer) Thaw(string) error { return nil }
