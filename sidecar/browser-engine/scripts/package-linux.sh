#!/usr/bin/env bash
# Builds and packages the 100% Pure-Go (CGO_ENABLED=0, ZERO Rust, ZERO C compiler)
# Kephal Browser Engine with Spotify CEF 158.0.6 for Linux.
#
# Usage:
#   sidecar/browser-engine/scripts/package-linux.sh [--arch amd64|arm64] [<out-dir>]
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ENGINE_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"
REPO_DIR="$(cd "$ENGINE_DIR/../.." && pwd)"

ARCH=""
OUT_DIR=""
while [ $# -gt 0 ]; do
  case "$1" in
    --arch) ARCH="$2"; shift 2 ;;
    --arch=*) ARCH="${1#--arch=}"; shift ;;
    *) OUT_DIR="$1"; shift ;;
  esac
done

if [ -z "$ARCH" ]; then
  case "$(uname -m)" in
    x86_64) ARCH="amd64" ;;
    aarch64) ARCH="arm64" ;;
    *) echo "Unsupported Linux arch: $(uname -m)" >&2; exit 1 ;;
  esac
fi

case "$ARCH" in
  amd64|x64|x86_64)
    GO_ARCH="amd64"
    CEF_PLATFORM="linux64"
    CEF_DIR_NAME="cef_linux_x86_64"
    CEF_SHA1="ec558d6b418d5e31c8ee630f53c3983128d1cbe0"
    ;;
  arm64|aarch64)
    GO_ARCH="arm64"
    CEF_PLATFORM="linuxarm64"
    CEF_DIR_NAME="cef_linux_aarch64"
    CEF_SHA1="ba2969fecbb1cd305f5f3d532ee62e703e83c8ce"
    ;;
  *)
    echo "Unsupported arch: $ARCH" >&2
    exit 1
    ;;
esac

OUT_DIR="${OUT_DIR:-$ENGINE_DIR/dist}"
mkdir -p "$OUT_DIR"
OUT_DIR="$(cd "$OUT_DIR" && pwd)"

CEF_FULL_VERSION="158.0.6+g23f1736+chromium-158.0.8127.89"
CHROMIUM_BUILD="158.0.8127.89"
REVISION="$(sed -n 's/^const EngineRevision = \([0-9]*\)/\1/p' "$REPO_DIR/internal/browser/protocol.go")"
VERSION="$CHROMIUM_BUILD.$REVISION"

WORK="$(mktemp -d "$OUT_DIR/.linux.XXXXXX")"
trap 'rm -rf "$WORK"' EXIT
APP="$WORK/Kephal Browser Engine"
mkdir -p "$APP/locales"

cd "$ENGINE_DIR"
CEF_CACHE="${CEF_PATH:-$ENGINE_DIR/.cef-cache}"
CEF_DIR="$CEF_CACHE/$CHROMIUM_BUILD/$CEF_DIR_NAME"
ARCHIVE_NAME="cef_binary_${CEF_FULL_VERSION}_${CEF_PLATFORM}_minimal.tar.bz2"
if [ ! -f "$CEF_DIR/libcef.so" ]; then
  mkdir -p "$CEF_CACHE"
  DOWNLOAD="$CEF_CACHE/$ARCHIVE_NAME"
  if [ ! -f "$DOWNLOAD" ]; then
    URL_NAME="${ARCHIVE_NAME//+/%2B}"
    curl -fsSL --retry 3 -o "$DOWNLOAD.part" "https://cef-builds.spotifycdn.com/$URL_NAME"
    mv -f "$DOWNLOAD.part" "$DOWNLOAD"
  fi
  ACTUAL="$(sha1sum "$DOWNLOAD" | cut -d' ' -f1)"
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
  mv "$ROOT/Resources"/* "$CEF_DIR/"
  for item in CREDITS.html LICENSE.txt; do
    [ -e "$ROOT/$item" ] && mv "$ROOT/$item" "$CEF_DIR/"
  done
  rm -rf "$UNPACK"
fi

CGO_ENABLED=0 GOOS=linux GOARCH="$GO_ARCH" go build -trimpath -ldflags '-s -w' \
  -o "$APP/kephal-browser-engine" ./cmd/kephal-browser-engine

cp -a "$CEF_DIR/libcef.so" "$APP/"
for f in chrome_100_percent.pak chrome_200_percent.pak icudtl.dat resources.pak v8_context_snapshot.bin CREDITS.html LICENSE.txt libvulkan.so.1 libvk_swiftshader.so vk_swiftshader_icd.json; do
  [ -f "$CEF_DIR/$f" ] && install -m644 "$CEF_DIR/$f" "$APP/"
done
if [ -d "$CEF_DIR/locales" ]; then
  cp -a "$CEF_DIR/locales/"*.pak "$APP/locales/" 2>/dev/null || true
fi

TAR_NAME="Kephal-Browser-Engine-$VERSION-linux-$GO_ARCH.tar.gz"
tar -C "$WORK" -czf "$OUT_DIR/$TAR_NAME" "Kephal Browser Engine"
SIZE="$(stat -c %s "$OUT_DIR/$TAR_NAME")"
SHA="$(sha256sum "$OUT_DIR/$TAR_NAME" | cut -d' ' -f1)"
TARGET_KEY="linux-$GO_ARCH"

python3 - "$OUT_DIR/index.json" "$VERSION" "$TARGET_KEY" "$TAR_NAME" "$SHA" "$SIZE" <<'PY'
import json, os, sys
path, version, target, url, sha, size = sys.argv[1:]
data = json.load(open(path)) if os.path.exists(path) else {"version": version, "targets": {}}
data["version"] = version
data["targets"][target] = {"url": url, "sha256": sha, "size": int(size), "format": "tar.gz"}
json.dump(data, open(path, "w"), indent=2)
PY

printf 'Packaged %s (%s bytes) sha256=%s\n' "$OUT_DIR/$TAR_NAME" "$SIZE" "$SHA"
