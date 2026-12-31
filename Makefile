# NixOS has no /bin/bash; take bash from PATH (macOS: /bin/bash 3.2, Ubuntu: /usr/bin/bash).
SHELL := $(shell command -v bash)
UNAME_S := $(shell uname -s)

ifeq ($(UNAME_S),Darwin)
  BREW_PREFIX := $(shell brew --prefix)
  ZIG_FLAGS := --search-prefix "$(BREW_PREFIX)"
else
  ZIG_FLAGS :=
endif

.PHONY: build build-release build-daemon build-browser-engine build-installer build-gui dev-macos shared-macos test test-shared test-tailnet test-daemon test-browser-engine test-installer test-kits test-gui smoke-gui clean

# Default local builds use fast hybrid mode (<30s); pass OPT=ReleaseFast for full LLVM -O3.
OPT ?= fast

# Release version: KEPHAL_VERSION, else the exact git tag, without a leading v.
# Empty means each build.zig keeps its default version.
KEPHAL_VERSION ?= $(shell git describe --tags --exact-match 2>/dev/null)
VERSION := $(patsubst v%,%,$(patsubst V%,%,$(strip $(KEPHAL_VERSION))))
VERSION_FLAG := $(if $(VERSION),-Dversion=$(VERSION))
TEST_TIMEOUT ?= 60s

ifeq ($(OPT),fast)
  DAEMON_OPT := ReleaseSmall
  GUI_BUILD_ENV := KEPHAL_GUI_FAST_BUILD=1
else
  DAEMON_OPT := $(OPT)
  GUI_BUILD_ENV := KEPHAL_OPTIMIZE=$(OPT)
endif

build:
	@set -euo pipefail; \
	mkdir -p bin; \
	$(MAKE) build-daemon OPT="$(OPT)" & p1=$$!; \
	$(MAKE) build-browser-engine & p2=$$!; \
	$(MAKE) build-gui OPT="$(OPT)" & p3=$$!; \
	rc=0; wait $$p1 || rc=1; wait $$p2 || rc=1; wait $$p3 || rc=1; exit $$rc

build-release:
	$(MAKE) build OPT=ReleaseFast

build-daemon:
	mkdir -p bin
	cd daemon && zig build -Doptimize=$(DAEMON_OPT) $(VERSION_FLAG)
	cp -f daemon/zig-out/bin/kephal bin/kephal

build-browser-engine:
	mkdir -p bin
	cd browser-engine && zig build -Doptimize=ReleaseFast $(VERSION_FLAG)
	cp -f browser-engine/zig-out/bin/kephal-browser-engine bin/kephal-browser-engine
	cp -f browser-engine/zig-out/bin/kephal-browser-engine-helper bin/kephal-browser-engine-helper

build-installer:
	mkdir -p bin
	cd installer && zig build -Doptimize=ReleaseFast $(VERSION_FLAG)
	cp -f installer/zig-out/bin/kephal-installer bin/kephal-installer

build-gui:
ifeq ($(UNAME_S),Darwin)
	$(GUI_BUILD_ENV) KEPHAL_VERSION=$(VERSION) /bin/sh scripts/build-gui-macos.sh --gui-only bin
else ifeq ($(UNAME_S),Linux)
	$(GUI_BUILD_ENV) KEPHAL_VERSION=$(VERSION) /bin/sh scripts/build-gui-linux.sh --gui-only bin
else
	@echo "On Windows run: pwsh scripts/build-gui-windows.ps1"
endif

dev-macos:
	bash packaging/macos/package-macos.sh --dev --no-dmg

shared-macos:
	bash packaging/macos/package-macos.sh --shared --no-dmg

test:
	@set -euo pipefail; \
	$(MAKE) test-shared & p1=$$!; \
	$(MAKE) test-daemon & p2=$$!; \
	$(MAKE) test-browser-engine & p3=$$!; \
	$(MAKE) test-installer & p4=$$!; \
	$(MAKE) test-gui & p5=$$!; \
	rc=0; for p in $$p1 $$p2 $$p3 $$p4 $$p5; do wait $$p || rc=1; done; exit $$rc

test-shared:
	cd shared && zig build test test-h3 --test-timeout $(TEST_TIMEOUT)

test-tailnet:
	cd zig-tailnet && zig build test --test-timeout $(TEST_TIMEOUT)

test-daemon: test-tailnet
	cd daemon && zig build test --test-timeout $(TEST_TIMEOUT)

test-browser-engine:
	cd browser-engine && zig build test --test-timeout $(TEST_TIMEOUT)

test-installer:
	cd installer && zig build test --test-timeout $(TEST_TIMEOUT)

# Standalone packages also run through test-core and test-rich in the GUI.
test-kits:
	cd kits/kephal-core && zig build test --test-timeout $(TEST_TIMEOUT) --summary all
	cd kits/kephal-content && zig build test --test-timeout $(TEST_TIMEOUT) --summary all

# Every GUI test module has its own build step (gui/build.zig moduleTestStep).
# They run one after another from one build cache, and a failed module does not
# stop the next one. The rich and desktop tests load libghostty-vt from
# KEPHAL_GHOSTTY_VT_LIB, else the pinned build that scripts/fetch-ghostty-vt.sh
# downloads. The app IPC and desktop tests start the daemon that build-daemon
# stages in bin/.
GUI_TEST_MODULES := gpu core rich app platform workbench settings workspace studio bot ui desktop

test-gui: build-daemon
	@set -uo pipefail; \
	KEPHAL_GHOSTTY_VT_LIB="$${KEPHAL_GHOSTTY_VT_LIB:-$$(/bin/sh scripts/fetch-ghostty-vt.sh)}"; export KEPHAL_GHOSTTY_VT_LIB; \
	failed=""; \
	for m in $(GUI_TEST_MODULES); do \
		echo "==> gui test-$$m"; \
		(cd gui && zig build test-$$m -Ddaemon-exe="$(CURDIR)/bin/kephal" $(ZIG_FLAGS) --test-timeout $(TEST_TIMEOUT)) || failed="$$failed $$m"; \
	done; \
	if [ -n "$$failed" ]; then echo "GUI test modules failed:$$failed"; exit 1; fi; \
	echo "GUI test modules passed: $(GUI_TEST_MODULES)"

smoke-gui:
	cd gui && zig build smoke-test $(ZIG_FLAGS)

clean:
	rm -rf bin dist \
		gui/.zig-cache gui/zig-out \
		kits/kephal-core/.zig-cache kits/kephal-core/zig-out \
		kits/kephal-content/.zig-cache kits/kephal-content/zig-out \
		daemon/.zig-cache daemon/zig-out \
		browser-engine/.zig-cache browser-engine/zig-out \
		installer/.zig-cache installer/zig-out \
		shared/.zig-cache shared/zig-out \
		assets/.zig-cache assets/zig-out \
		third_party/.zig-cache third_party/zig-out
