//go:build !linux

package api

import "errors"

// otherFreezeTargets never sees an overlay root: filesystem freezing is Linux-only.
type otherFreezeTargets struct{}

func newFreezeTargets() freezeTargets { return otherFreezeTargets{} }

func (otherFreezeTargets) RootIsOverlay() (bool, error) { return false, nil }

func (otherFreezeTargets) OpenWritableDisk() (heldFilesystem, error) {
	return nil, errors.New("the writable disk exists only on Linux guests")
}
