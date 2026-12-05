#!/usr/bin/env bash
# Builds and packages the 100% Pure-Go (CGO_ENABLED=0, ZERO Rust, ZERO C compiler)
# `Kephal Browser Engine.app` with Spotify CEF 158.0.6 for macOS.
#
# Usage:
#   sidecar/browser-engine/scripts/package-macos.sh [--arch arm64|amd64] [<out-dir>]
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ENGINE_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"
REPO_DIR="$(cd "$ENGINE_DIR/../.." && pwd)"

ARCH="arm64"
OUT_DIR=""
while [ $# -gt 0 ]; do
  case "$1" in
    --arch) ARCH="$2"; shift 2 ;;
    --arch=*) ARCH="${1#--arch=}"; shift ;;
    *) OUT_DIR="$1"; shift ;;
  esac
done
OUT_DIR="${OUT_DIR:-$ENGINE_DIR/dist}"
mkdir -p "$OUT_DIR"
OUT_DIR="$(cd "$OUT_DIR" && pwd)"

case "$ARCH" in
  arm64|aarch64)
    GO_ARCH="arm64"
    CEF_PLATFORM="macosarm64"
    CEF_DIR_NAME="cef_macos_aarch64"
    CEF_SHA1="63faae7ccd6a497430c06d26b17c4cac20dca387"
    ;;
  amd64|x64|x86_64)
    GO_ARCH="amd64"
    CEF_PLATFORM="macosx64"
    CEF_DIR_NAME="cef_macos_x86_64"
    CEF_SHA1="49f270a76788af4ff8d5d6de05b1adf22377108c"
    ;;
  *)
    echo "Unsupported macOS arch: $ARCH (use arm64 or amd64)" >&2
    exit 1
    ;;
esac

CEF_FULL_VERSION="158.0.6+g23f1736+chromium-158.0.8127.89"
CHROMIUM_BUILD="158.0.8127.89"
REVISION="$(sed -n 's/^const EngineRevision = \([0-9]*\)/\1/p' "$REPO_DIR/internal/browser/protocol.go")"
VERSION="$CHROMIUM_BUILD.$REVISION"

WORK="$(mktemp -d "$OUT_DIR/.mac.XXXXXX")"
trap 'rm -rf "$WORK"' EXIT
APP="$WORK/Kephal Browser Engine.app"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Frameworks" "$APP/Contents/Resources"

cat > "$APP/Contents/Info.plist" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>CFBundleExecutable</key><string>kephal-browser-engine</string>
  <key>CFBundleIdentifier</key><string>dev.kephal.browser-engine</string>
  <key>CFBundleName</key><string>Kephal Browser Engine</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleVersion</key><string>$VERSION</string>
  <key>LSUIElement</key><true/>
</dict></plist>
EOF

cd "$ENGINE_DIR"
CEF_CACHE="${CEF_PATH:-$ENGINE_DIR/.cef-cache}"
CEF_DIR="$CEF_CACHE/$CHROMIUM_BUILD/$CEF_DIR_NAME"
ARCHIVE_NAME="cef_binary_${CEF_FULL_VERSION}_${CEF_PLATFORM}_minimal.tar.bz2"
if [ ! -d "$CEF_DIR/Chromium Embedded Framework.framework" ]; then
  mkdir -p "$CEF_CACHE"
  DOWNLOAD="$CEF_CACHE/$ARCHIVE_NAME"
  if [ ! -f "$DOWNLOAD" ]; then
    URL_NAME="${ARCHIVE_NAME//+/%2B}"
    curl -fsSL --retry 3 -o "$DOWNLOAD.part" "https://cef-builds.spotifycdn.com/$URL_NAME"
    mv -f "$DOWNLOAD.part" "$DOWNLOAD"
  fi
  ACTUAL="$(shasum -a 1 "$DOWNLOAD" | awk '{print $1}')"
  if [ "$ACTUAL" != "$CEF_SHA1" ]; then
    rm -f "$DOWNLOAD"
    echo "SHA-1 mismatch for $ARCHIVE_NAME: got $ACTUAL, want $CEF_SHA1" >&2
    exit 1
  fi
  UNPACK="$(mktemp -d "$CEF_CACHE/.unpack.XXXXXX")"
  tar -xjf "$DOWNLOAD" -C "$UNPACK"
  ROOT="$UNPACK/${ARCHIVE_NAME%.tar.bz2}"
  mkdir -p "$(dirname "$CEF_DIR")"
  rm -rf "$CEF_DIR"
  mv "$ROOT/Release" "$CEF_DIR"
  for item in CREDITS.html LICENSE.txt; do
    [ -e "$ROOT/$item" ] && mv "$ROOT/$item" "$CEF_DIR/"
  done
  rm -rf "$UNPACK"
fi

CGO_ENABLED=0 GOOS=darwin GOARCH="$GO_ARCH" go build -trimpath -ldflags '-s -w' \
  -o "$APP/Contents/MacOS/kephal-browser-engine" ./cmd/kephal-browser-engine
CGO_ENABLED=0 GOOS=darwin GOARCH="$GO_ARCH" go build -trimpath -ldflags '-s -w' \
  -o "$WORK/kephal-browser-engine-helper" ./cmd/kephal-browser-engine-helper

cp -R "$CEF_DIR/Chromium Embedded Framework.framework" "$APP/Contents/Frameworks/"
for PAIR in ":helper" " (GPU):helper.gpu" " (Renderer):helper.renderer" " (Plugin):helper.plugin" " (Alerts):helper.alerts"; do
  SUFFIX="${PAIR%%:*}"
  ID_SUFFIX="${PAIR##*:}"
  HNAME="Kephal Browser Engine Helper$SUFFIX"
  HAPP="$APP/Contents/Frameworks/$HNAME.app"
  mkdir -p "$HAPP/Contents/MacOS"
  cp "$WORK/kephal-browser-engine-helper" "$HAPP/Contents/MacOS/$HNAME"
  cat > "$HAPP/Contents/Info.plist" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>CFBundleExecutable</key><string>$HNAME</string>
  <key>CFBundleIdentifier</key><string>dev.kephal.browser-engine.$ID_SUFFIX</string>
  <key>CFBundleName</key><string>$HNAME</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>LSUIElement</key><true/>
</dict></plist>
EOF
done

ZIP_NAME="Kephal-Browser-Engine-$VERSION-darwin-$GO_ARCH.zip"
(cd "$WORK" && ditto -c -k --sequesterRsrc --keepParent "Kephal Browser Engine.app" "$OUT_DIR/$ZIP_NAME")
SIZE="$(stat -f%z "$OUT_DIR/$ZIP_NAME")"
SHA="$(shasum -a 256 "$OUT_DIR/$ZIP_NAME" | awk '{print $1}')"
TARGET_KEY="darwin-$GO_ARCH"

python3 - "$OUT_DIR/index.json" "$VERSION" "$TARGET_KEY" "$ZIP_NAME" "$SHA" "$SIZE" <<'PY'
import json, os, sys
path, version, target, url, sha, size = sys.argv[1:]
data = json.load(open(path)) if os.path.exists(path) else {"version": version, "targets": {}}
data["version"] = version
data["targets"][target] = {"url": url, "sha256": sha, "size": int(size), "format": "zip"}
json.dump(data, open(path, "w"), indent=2)
PY

printf 'Packaged %s (%s bytes) sha256=%s\n' "$OUT_DIR/$ZIP_NAME" "$SIZE" "$SHA"
