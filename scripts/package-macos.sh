#!/usr/bin/env bash
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
APP_DIR="${1:-$ROOT/bin/Akivili.app}"
[[ "$APP_DIR" == /* ]] || APP_DIR="$PWD/$APP_DIR"
CONTENTS="$APP_DIR/Contents"
MACOS_DIR="$CONTENTS/MacOS"
RES_DIR="$CONTENTS/Resources"
ICNS_SRC="$ROOT/assets/brand/akivili.icns"

if [[ ! -f "$ICNS_SRC" ]]; then
  echo "missing icon: $ICNS_SRC" >&2
  exit 1
fi

mkdir -p "$MACOS_DIR" "$RES_DIR"

(
  cd "$ROOT"
  GOTOOLCHAIN=auto go build -o "$MACOS_DIR/akivli" ./cmd/akivli
)

cp "$ICNS_SRC" "$RES_DIR/akivili.icns"

cat > "$CONTENTS/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
	<key>CFBundleDevelopmentRegion</key>
	<string>en</string>
	<key>CFBundleDisplayName</key>
	<string>Akivili</string>
	<key>CFBundleExecutable</key>
	<string>akivli</string>
	<key>CFBundleIconFile</key>
	<string>akivili.icns</string>
	<key>CFBundleIdentifier</key>
	<string>dev.akivili.desktop</string>
	<key>CFBundleInfoDictionaryVersion</key>
	<string>6.0</string>
	<key>CFBundleName</key>
	<string>Akivili</string>
	<key>CFBundlePackageType</key>
	<string>APPL</string>
	<key>CFBundleShortVersionString</key>
	<string>0.1.0</string>
	<key>CFBundleVersion</key>
	<string>1</string>
	<key>LSMinimumSystemVersion</key>
	<string>13.0</string>
	<key>NSHighResolutionCapable</key>
	<true/>
</dict>
</plist>
PLIST

if command -v codesign >/dev/null 2>&1; then
  codesign --force --deep --sign - "$APP_DIR" >/dev/null 2>&1 || true
fi

# Refresh macOS LaunchServices / Finder icon cache for this bundle.
touch "$APP_DIR"
/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister -f "$APP_DIR" >/dev/null 2>&1 || true

echo "Built $APP_DIR"
