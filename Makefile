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

.PHONY: build build-backend build-gui dev-macos test test-backend test-gui smoke-gui clean

build: build-backend build-gui

build-backend:
	mkdir -p bin
	cd backend && GOTOOLCHAIN=auto go build -trimpath -o ../bin/kephal ./cmd/kephal

build-gui:
ifeq ($(UNAME_S),Darwin)
	/bin/sh scripts/build-gui-macos.sh --gui-only bin
else ifeq ($(UNAME_S),Linux)
	/bin/sh scripts/build-gui-linux.sh --gui-only bin
else
	@echo "On Windows run: pwsh scripts/build-gui-windows.ps1"
endif

dev-macos:
	bash packaging/macos/package-macos.sh --dev

test: test-backend test-gui

test-backend:
	cd backend && GOTOOLCHAIN=auto go test ./...

test-gui: build-backend
	cd gui && $(ZIG_ENV) zig build test $(ZIG_FLAGS)

smoke-gui:
	cd gui && $(ZIG_ENV) zig build smoke-test $(ZIG_FLAGS)

clean:
	rm -rf bin dist gui/.zig-cache gui/zig-out
