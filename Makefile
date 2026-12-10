SHELL := /bin/bash
UNAME_S := $(shell uname -s)

ifeq ($(UNAME_S),Darwin)
  BREW_PREFIX := $(shell brew --prefix)
  VULKAN_INC := $(shell brew --prefix vulkan-headers)/include
  ZIG_FLAGS := --search-prefix "$(BREW_PREFIX)"
  ZIG_ENV := ZUI_VULKAN_INCLUDE="$(VULKAN_INC)"
else
  ZIG_FLAGS :=
  ZIG_ENV :=
endif

.PHONY: build build-daemon build-browser-engine build-installer build-gui dev-macos test test-shared test-daemon test-browser-engine test-installer test-gui smoke-gui clean

build: build-daemon build-browser-engine build-gui

build-daemon:
	mkdir -p bin
	cd daemon && zig build -Doptimize=ReleaseFast
	cp -f daemon/zig-out/bin/kephal bin/kephal

build-browser-engine:
	mkdir -p bin
	cd browser-engine && zig build -Doptimize=ReleaseFast
	cp -f browser-engine/zig-out/bin/kephal-browser-engine bin/kephal-browser-engine
	cp -f browser-engine/zig-out/bin/kephal-browser-engine-helper bin/kephal-browser-engine-helper

build-installer:
	mkdir -p bin
	cd installer && zig build -Doptimize=ReleaseFast
	cp -f installer/zig-out/bin/kephal-installer bin/kephal-installer

build-gui:
ifeq ($(UNAME_S),Darwin)
	/bin/sh scripts/build-gui-macos.sh --gui-only bin
else ifeq ($(UNAME_S),Linux)
	/bin/sh scripts/build-gui-linux.sh --gui-only bin
else
	@echo "On Windows run: pwsh scripts/build-gui-windows.ps1"
endif

dev-macos:
	bash packaging/macos/package-macos.sh --dev --no-dmg

test: test-shared test-daemon test-browser-engine test-installer test-gui

test-shared:
	cd shared && zig build test

test-daemon:
	cd daemon && zig build test

test-browser-engine:
	cd browser-engine && zig build test

test-installer:
	cd installer && zig build test

test-gui:
	cd gui && $(ZIG_ENV) zig build view-test -Dview-test=src/core/mod.zig $(ZIG_FLAGS)
	cd gui && $(ZIG_ENV) zig build view-test -Dview-test=src/rich/mod.zig $(ZIG_FLAGS)

smoke-gui:
	cd gui && $(ZIG_ENV) zig build smoke-test $(ZIG_FLAGS)

clean:
	rm -rf bin dist \
		gui/.zig-cache gui/zig-out \
		daemon/.zig-cache daemon/zig-out \
		browser-engine/.zig-cache browser-engine/zig-out \
		installer/.zig-cache installer/zig-out \
		shared/.zig-cache shared/zig-out \
		assets/.zig-cache assets/zig-out \
		third_party/.zig-cache third_party/zig-out
