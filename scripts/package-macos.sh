#!/usr/bin/env bash
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
DEV_MODE=0
if [[ "${1:-}" == "--dev" ]]; then
  DEV_MODE=1
  shift
fi
if [[ "$DEV_MODE" -eq 1 ]]; then
  APP_DIR="${1:-$ROOT/bin/Vortex Dev.app}"
  BIN_NAME="vortex-dev"
  DISPLAY_NAME="Vortex Dev"
  BUNDLE_ID="dev.vortex.desktop.dev"
  BUILD_ARGS=(-tags dev)
else
  APP_DIR="${1:-$ROOT/bin/Vortex.app}"
  BIN_NAME="vortex"
  DISPLAY_NAME="Vortex"
  BUNDLE_ID="dev.vortex.desktop"
  BUILD_ARGS=(-tags mygo_noinspector)
fi
[[ "$APP_DIR" == /* ]] || APP_DIR="$PWD/$APP_DIR"
CONTENTS="$APP_DIR/Contents"
MACOS_DIR="$CONTENTS/MacOS"
RES_DIR="$CONTENTS/Resources"
ICNS_SRC="$ROOT/assets/brand/vortex.icns"

if [[ ! -f "$ICNS_SRC" ]]; then
  echo "missing icon: $ICNS_SRC" >&2
  exit 1
fi

mkdir -p "$MACOS_DIR" "$RES_DIR"

TARGET_ARCH="$(cd "$ROOT" && GOTOOLCHAIN=auto go env GOARCH)"
TARGET_KEY="darwin-${TARGET_ARCH}"

(
  cd "$ROOT"
  GOTOOLCHAIN=auto go build "${BUILD_ARGS[@]}" -o "$MACOS_DIR/$BIN_NAME" ./cmd/vortex
)

# Bundle native libraries declared by MyGo plugins (e.g. libghostty-vt.dylib)
# into Contents/Resources, where mygo.App.Path(mygo.PathResources) resolves them.
sha256_file() {
  shasum -a 256 "$1" | awk '{print tolower($1)}'
}

NATIVE_SPECS="$(
  cd "$ROOT"
  GOTOOLCHAIN=auto GOOS=darwin GOARCH="$TARGET_ARCH" go list -deps -f '{{.Dir}}' ./cmd/vortex \
    | python3 -c '
import json, os, re, sys

target = sys.argv[1]
seen = set()
for raw in sys.stdin:
    d = raw.strip()
    if not d:
        continue
    manifest = os.path.join(d, "mygo-plugin.json")
    if not os.path.isfile(manifest):
        continue
    with open(manifest, "r", encoding="utf-8") as fh:
        data = json.load(fh)
    for lib in data.get("libraries", []):
        lib_id = lib.get("name", "")
        if not lib_id or lib_id in seen:
            continue
        seen.add(lib_id)
        files = lib.get("files", {})
        if target not in files:
            sys.stderr.write(f"missing native library {lib_id} for {target} in {manifest}\n")
            sys.exit(1)
        f = files[target]
        name = f.get("name", "")
        sha = f.get("sha256", "").lower()
        url = f.get("url", "")
        if (
            not name
            or "/" in name
            or "\\" in name
            or name in (".", "..")
            or not re.fullmatch(r"[0-9a-f]{64}", sha)
            or not url
        ):
            sys.stderr.write(f"invalid native library entry {lib_id} in {manifest}\n")
            sys.exit(1)
        print(f"{name}\t{sha}\t{url}")
' "$TARGET_KEY"
)"

if [[ -z "$NATIVE_SPECS" ]]; then
  echo "error: no MyGo native libraries discovered for $TARGET_KEY" >&2
  exit 1
fi

NATIVE_CACHE_ROOT="$HOME/Library/Caches/mygo/natives"
BUNDLED_NATIVES=()
while IFS=$'\t' read -r lib_name lib_sha256 lib_url; do
  [[ -n "$lib_name" ]] || continue
  cache_dir="$NATIVE_CACHE_ROOT/$lib_sha256"
  cache_file="$cache_dir/$lib_name"
  if [[ ! -f "$cache_file" ]] || [[ "$(sha256_file "$cache_file")" != "$lib_sha256" ]]; then
    mkdir -p "$cache_dir"
    tmp_file="$(mktemp "$cache_dir/.${lib_name}.XXXXXX")"
    echo "Downloading $lib_name ($TARGET_KEY)..."
    if ! curl -fsSL --retry 3 --retry-delay 1 -o "$tmp_file" "$lib_url"; then
      rm -f "$tmp_file"
      echo "error: failed to download $lib_name from $lib_url" >&2
      exit 1
    fi
    got_sha="$(sha256_file "$tmp_file")"
    if [[ "$got_sha" != "$lib_sha256" ]]; then
      rm -f "$tmp_file"
      echo "error: SHA-256 mismatch for $lib_name: got $got_sha, want $lib_sha256" >&2
      exit 1
    fi
    chmod 0755 "$tmp_file"
    mv -f "$tmp_file" "$cache_file"
  fi
  dest_file="$RES_DIR/$lib_name"
  cp -f "$cache_file" "$dest_file"
  chmod 0755 "$dest_file"
  xattr -d com.apple.quarantine "$dest_file" >/dev/null 2>&1 || true
  BUNDLED_NATIVES+=("$dest_file")
done <<< "$NATIVE_SPECS"

cp "$ICNS_SRC" "$RES_DIR/vortex.icns"

cat > "$CONTENTS/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
	<key>CFBundleDevelopmentRegion</key>
	<string>en</string>
	<key>CFBundleDisplayName</key>
	<string>${DISPLAY_NAME}</string>
	<key>CFBundleExecutable</key>
	<string>${BIN_NAME}</string>
	<key>CFBundleIconFile</key>
	<string>vortex.icns</string>
	<key>CFBundleIdentifier</key>
	<string>${BUNDLE_ID}</string>
	<key>CFBundleInfoDictionaryVersion</key>
	<string>6.0</string>
	<key>CFBundleName</key>
	<string>${DISPLAY_NAME}</string>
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
  if [[ ${#BUNDLED_NATIVES[@]} -gt 0 ]]; then
    for native_file in "${BUNDLED_NATIVES[@]}"; do
      codesign --force --sign - "$native_file" >/dev/null
    done
  fi
  codesign --force --deep --sign - "$APP_DIR" >/dev/null
fi

# Refresh macOS LaunchServices / Finder icon cache for this bundle.
touch "$APP_DIR"
/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister -f "$APP_DIR" >/dev/null 2>&1 || true

echo "Built $APP_DIR"
