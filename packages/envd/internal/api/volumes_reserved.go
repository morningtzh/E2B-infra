package api

import (
	"errors"
	"fmt"
	"os"
	"path/filepath"
	"strings"
)

// reservedVolumePath reports whether a volume at path, clean and absolute, would
// cover or replace what the initramfs of an EROFS template mounts under
// e2bRootDir: e2bRootDir itself, anything below it, and its ancestors (/run, /),
// any of which would hide the writable disk and the layers. The filesystem-only
// pause opens the disk by that path. The rule applies to every template.
func reservedVolumePath(path string) bool {
	if path == e2bRootDir || strings.HasPrefix(path, e2bRootDir+"/") {
		return true
	}

	return path == "/" || strings.HasPrefix(e2bRootDir, path+"/")
}

// checkReservedVolumes refuses a volume whose path, as given or with the symlinks
// of its existing prefix resolved, is reserved. It runs before anything is
// unmounted, created or mounted, on both /volumes/mount and /init.
func (a *API) checkReservedVolumes(volumes []VolumeMount) error {
	for _, volume := range volumes {
		if reservedVolumePath(volume.Path) {
			return fmt.Errorf("volume path %q is reserved: %s holds the guest root's disk and layers", volume.Path, e2bRootDir)
		}

		resolved, err := boundedProbe(a.probeTimeout(), func() (string, error) { return followLinks(volume.Path) })
		if err != nil {
			return fmt.Errorf("resolve volume path %q: %w", volume.Path, err)
		}
		if reservedVolumePath(resolved) {
			return fmt.Errorf("volume path %q leads to %q, which is reserved: %s holds the guest root's disk and layers", volume.Path, resolved, e2bRootDir)
		}
	}

	return nil
}

// maxLinkHops bounds followLinks like the kernel's limit on symlinks per lookup.
const maxLinkHops = 40

// followLinks resolves the symlinks along path, including dangling ones, whose
// targets need not exist yet: a mount creates its missing directories, so a link
// to /run/e2b-root/disk is reserved even where that directory is absent. The
// walk stops resolving at the first component that does not exist.
func followLinks(path string) (string, error) {
	resolved := "/"
	rest := strings.Split(strings.TrimPrefix(filepath.Clean(path), "/"), "/")
	for hops := 0; len(rest) > 0; {
		comp := rest[0]
		rest = rest[1:]
		if comp == "" || comp == "." {
			continue
		}
		next := filepath.Join(resolved, comp)
		fi, err := os.Lstat(next)
		if os.IsNotExist(err) {
			// Nothing below a missing component can be a link.
			return filepath.Join(append([]string{next}, rest...)...), nil
		}
		if err != nil {
			return "", err
		}
		if fi.Mode()&os.ModeSymlink == 0 {
			resolved = next

			continue
		}
		if hops++; hops > maxLinkHops {
			return "", errors.New("too many levels of symbolic links")
		}
		target, err := os.Readlink(next)
		if err != nil {
			return "", err
		}
		if !filepath.IsAbs(target) {
			target = filepath.Join(resolved, target)
		}
		rest = append(strings.Split(strings.TrimPrefix(filepath.Clean(target), "/"), "/"), rest...)
		resolved = "/"
	}

	return resolved, nil
}
