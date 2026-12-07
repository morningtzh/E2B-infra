package api

import "strings"

// underE2BRoot reports whether path, already clean and absolute, is e2bRootDir or
// below it. A volume there would hide the writable disk and the layers of an
// EROFS template's overlay root, and the filesystem-only pause freezes the disk
// by that path. Templates booted straight from ext4 have no such directory, so
// refusing it everywhere costs them nothing.
func underE2BRoot(path string) bool {
	return path == e2bRootDir || strings.HasPrefix(path, e2bRootDir+"/")
}
