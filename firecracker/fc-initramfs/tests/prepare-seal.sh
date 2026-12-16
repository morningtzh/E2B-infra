#!/bin/bash
# Fail fast if the sealed image would contain a binary requiring a loader.
set -euo pipefail
cd "$(dirname "$0")/.."
log=$(mktemp)
trap 'rm -f "$log"' EXIT
if MKFS_EROFS_BIN=/bin/bash ./build.sh seal >"$log" 2>&1; then
  exit 1
fi
grep -q 'static mkfs.erofs' "$log"
