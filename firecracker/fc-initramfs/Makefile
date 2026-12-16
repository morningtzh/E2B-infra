.PHONY: build
build:
	./build.sh

.PHONY: build-arm64
build-arm64:
	TARGET_ARCH=arm64 ./build.sh

# Runs the /init unit tests under the pinned busybox (downloaded by build.sh into
# .cache/) when it is there, else under the host sh.
BUSYBOX_CACHE := .cache/busybox/1.36.1/amd64/busybox

.PHONY: test
test:
	@if [ -x "$(BUSYBOX_CACHE)" ]; then BUSYBOX="$(CURDIR)/$(BUSYBOX_CACHE)" sh tests/run.sh; else sh tests/run.sh; fi
	sh tests/seal.sh
	./tests/prepare-seal.sh
	./tests/build-checks.sh

.PHONY: seal
seal:
	./build.sh seal
