#!/usr/bin/env bash
# Checks of build.sh that need no cross toolchain:
#   - a cross build without CC is refused before anything is downloaded;
#   - a daxcheck of the wrong architecture is refused before it is packed;
#   - two builds of the same inputs are byte-identical.
# The last two need the pinned busybox: BUSYBOX_BIN, or build.sh's cache.
#
#   tests/build-checks.sh
set -uo pipefail

HERE="$(cd "$(dirname "$0")" && pwd)"
BUILD="$HERE/../build.sh"
PASS=0
FAILED=0
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT

ok() { PASS=$((PASS + 1)); echo "ok   $1"; }
not_ok() { FAILED=$((FAILED + 1)); echo "FAIL $1"; sed 's/^/     | /' "$TMP/out"; }

case "$(uname -m)" in
  x86_64) host=amd64 other=arm64 ;;
  aarch64) host=arm64 other=amd64 ;;
  *) echo "unsupported host $(uname -m)"; exit 1 ;;
esac

# 1. Cross build without CC.
if env -u CC TARGET_ARCH="$other" BUCKET=http://127.0.0.1:9/unreachable "$BUILD" >"$TMP/out" 2>&1; then
  not_ok "cross build without CC is refused"
elif grep -q "needs CC set to a cross compiler for $other" "$TMP/out" && ! grep -q Downloading "$TMP/out"; then
  ok "cross build without CC is refused"
else
  not_ok "cross build without CC is refused"
fi

bb="${BUSYBOX_BIN:-$HERE/../.cache/busybox/1.36.1/$host/busybox}"
if [ ! -f "$bb" ]; then
  echo "skip the busybox checks: no $bb (set BUSYBOX_BIN or run build.sh once)"
else
  # 2. A compiler whose output claims the other architecture.
  cat >"$TMP/wrongcc" <<WRAP
#!/bin/sh
gcc "\$@" || exit
while [ \$# -gt 0 ]; do [ "\$1" = -o ] && out=\$2; shift; done
# e_machine of the other architecture: 183 (aarch64) or 62 (x86-64).
if [ "$other" = arm64 ]; then printf '\\267\\000'; else printf '\\076\\000'; fi |
  dd of="\$out" bs=1 seek=18 conv=notrunc 2>/dev/null
WRAP
  chmod +x "$TMP/wrongcc"
  if CC="$TMP/wrongcc" BUSYBOX_BIN="$bb" "$BUILD" >"$TMP/out" 2>&1; then
    not_ok "daxcheck of the wrong architecture is refused"
  elif grep -q "daxcheck is not a 64-bit little-endian $host ELF" "$TMP/out"; then
    ok "daxcheck of the wrong architecture is refused"
  else
    not_ok "daxcheck of the wrong architecture is refused"
  fi

  # 3. Reproducible.
  if BUSYBOX_BIN="$bb" "$BUILD" >"$TMP/out" 2>&1 && cp "$HERE/../builds/$host/initramfs" "$TMP/a" &&
    BUSYBOX_BIN="$bb" "$BUILD" >"$TMP/out" 2>&1 && cmp -s "$TMP/a" "$HERE/../builds/$host/initramfs"; then
    ok "two builds are byte-identical ($(sha256sum "$TMP/a" | cut -c1-16)…)"
  else
    not_ok "two builds are byte-identical"
  fi
fi

echo "$PASS passed, $FAILED failed"
[ "$FAILED" -eq 0 ]
