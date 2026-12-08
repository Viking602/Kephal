#!/usr/bin/env bash
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
DEV_MODE=0
BUILD_DMG=1
DMG_OUT=""
APP_DIR=""
APP_VERSION="${KEPHAL_VERSION:-}"

while [[ $# -gt 0 ]]; do
  case "$1" in
    --dev)
      DEV_MODE=1
      shift
      ;;
    --no-dmg)
      BUILD_DMG=0
      shift
      ;;
    --version)
      APP_VERSION="${2:-}"
      if [[ -z "$APP_VERSION" ]]; then
        echo "error: --version requires a semantic version" >&2
        exit 1
      fi
      shift 2
      ;;
    --dmg)
      DMG_OUT="${2:-}"
      if [[ -z "$DMG_OUT" ]]; then
        echo "error: --dmg requires an output path" >&2
        exit 1
      fi
      shift 2
      ;;
    *)
      if [[ -z "$APP_DIR" ]]; then
        APP_DIR="$1"
      else
        echo "error: unexpected argument: $1" >&2
        exit 1
      fi
      shift
      ;;
  esac
done

if [[ "$DEV_MODE" -eq 1 ]]; then
  BIN_NAME="kephal-dev"
  DISPLAY_NAME="Kephal Dev"
  DMG_PREFIX="Kephal-Dev"
  BUNDLE_ID="dev.kephal.desktop.dev"
  BUILD_ARGS=(-tags dev)
else
  BIN_NAME="kephal"
  DISPLAY_NAME="Kephal"
  DMG_PREFIX="Kephal"
  BUNDLE_ID="dev.kephal.desktop"
  BUILD_ARGS=(-tags mygo_noinspector)
fi
APP_DIR="${APP_DIR:-$ROOT/bin/$DISPLAY_NAME.app}"
[[ "$APP_DIR" == /* ]] || APP_DIR="$PWD/$APP_DIR"
CONTENTS="$APP_DIR/Contents"
MACOS_DIR="$CONTENTS/MacOS"
RES_DIR="$CONTENTS/Resources"
ICNS_SRC="$ROOT/assets/brand/kephal.icns"

if [[ ! -f "$ICNS_SRC" ]]; then
  echo "missing icon: $ICNS_SRC" >&2
  exit 1
fi

mkdir -p "$MACOS_DIR" "$RES_DIR"

TARGET_ARCH="$(cd "$ROOT" && GOTOOLCHAIN=auto go env GOARCH)"
TARGET_KEY="darwin-${TARGET_ARCH}"

if [[ -z "$APP_VERSION" ]]; then
  APP_VERSION="$(git -C "$ROOT" describe --tags --exact-match 2>/dev/null || true)"
fi
APP_VERSION="${APP_VERSION#v}"
APP_VERSION="${APP_VERSION#V}"
APP_VERSION="${APP_VERSION:-0.1.0}"
GIT_COMMIT="$(git -C "$ROOT" rev-parse --short=12 HEAD 2>/dev/null || true)"
BUILD_DATE="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
VERSION_LDFLAGS="-X kephal/internal/buildinfo.version=${APP_VERSION} -X kephal/internal/buildinfo.gitCommit=${GIT_COMMIT} -X kephal/internal/buildinfo.buildDate=${BUILD_DATE}"

(
  cd "$ROOT"
  CGO_ENABLED=0 GOTOOLCHAIN=auto GOOS=darwin GOARCH="$TARGET_ARCH" \
    go build -trimpath "${BUILD_ARGS[@]}" -ldflags "$VERSION_LDFLAGS" -o "$MACOS_DIR/$BIN_NAME" ./cmd/kephal
)

# Bundle the built-in browser runtime (Kephal Browser Engine.app + Spotify CEF 158) inside
# Contents/Helpers so the built-in browser works out of the box immediately after install
# without asking the user to download a browser runtime.
BUNDLED_HELPERS=()
if [[ "${KEPHAL_SKIP_BROWSER_BUNDLE:-0}" != "1" ]]; then
  CEF_FULL_VERSION="158.0.6+g23f1736+chromium-158.0.8127.89"
  CHROMIUM_BUILD="158.0.8127.89"
  ENGINE_REV="$(sed -n 's/^const EngineRevision = \([0-9]*\)/\1/p' "$ROOT/internal/browser/protocol.go")"
  ENGINE_VER="${CHROMIUM_BUILD}.${ENGINE_REV:-1}"
  case "$TARGET_ARCH" in
    arm64)
      CEF_PLATFORM="macosarm64"
      CEF_SHA1="63faae7ccd6a497430c06d26b17c4cac20dca387"
      ;;
    amd64)
      CEF_PLATFORM="macosx64"
      CEF_SHA1="49f270a76788af4ff8d5d6de05b1adf22377108c"
      ;;
    *)
      echo "error: unsupported macOS arch for CEF: $TARGET_ARCH" >&2
      exit 1
      ;;
  esac

  CEF_CACHE_DIR="$HOME/Library/Caches/kephal/cef/${CEF_FULL_VERSION}/${CEF_PLATFORM}"
  CEF_FW_CACHE="$CEF_CACHE_DIR/Chromium Embedded Framework.framework"
  if [[ ! -f "$CEF_FW_CACHE/Chromium Embedded Framework" ]]; then
    mkdir -p "$CEF_CACHE_DIR"
    EXISTING_FW=""
    for cand in \
      "$HOME/.kephal/browser-engine"/*/Kephal\ Browser\ Engine.app/Contents/Frameworks/Chromium\ Embedded\ Framework.framework \
      "$HOME/.kephal/browser-engine"/*/Vortex\ Browser\ Engine.app/Contents/Frameworks/Chromium\ Embedded\ Framework.framework; do
      if [[ -f "$cand/Chromium Embedded Framework" ]]; then
        EXISTING_FW="$cand"
        break
      fi
    done
    if [[ -n "$EXISTING_FW" ]]; then
      echo "Reusing cached CEF framework from $EXISTING_FW..."
      cp -R "$EXISTING_FW" "$CEF_FW_CACHE"
    else
      ARCHIVE_NAME="cef_binary_${CEF_FULL_VERSION}_${CEF_PLATFORM}_minimal.tar.bz2"
      URL_NAME="${ARCHIVE_NAME//+/%2B}"
      TMP_CEF="$(mktemp -d "$CEF_CACHE_DIR/.unpack.XXXXXX")"
      echo "Downloading Spotify CEF ${CEF_FULL_VERSION} (${CEF_PLATFORM})..."
      curl -fsSL --retry 3 --retry-delay 1 -o "$TMP_CEF/$ARCHIVE_NAME" "https://cef-builds.spotifycdn.com/$URL_NAME"
      GOT_SHA1="$(shasum -a 1 "$TMP_CEF/$ARCHIVE_NAME" | awk '{print tolower($1)}')"
      if [[ "$GOT_SHA1" != "$CEF_SHA1" ]]; then
        rm -rf "$TMP_CEF"
        echo "error: CEF SHA-1 mismatch: got $GOT_SHA1, want $CEF_SHA1" >&2
        exit 1
      fi
      tar -xjf "$TMP_CEF/$ARCHIVE_NAME" -C "$TMP_CEF"
      mv "$TMP_CEF/${ARCHIVE_NAME%.tar.bz2}/Release/Chromium Embedded Framework.framework" "$CEF_FW_CACHE"
      rm -rf "$TMP_CEF"
    fi
  fi

  HELPERS_DIR="$CONTENTS/Helpers"
  BR_APP="$HELPERS_DIR/Kephal Browser Engine.app"
  mkdir -p "$BR_APP/Contents/MacOS" "$BR_APP/Contents/Frameworks" "$BR_APP/Contents/Resources"

  TMP_HELPER_BIN="$(mktemp "${TMPDIR:-/tmp}/kephal-browser-helper.XXXXXX")"
  (
    cd "$ROOT/sidecar/browser-engine"
    CGO_ENABLED=0 GOTOOLCHAIN=auto GOOS=darwin GOARCH="$TARGET_ARCH" \
      go build -trimpath -ldflags '-s -w' -o "$BR_APP/Contents/MacOS/kephal-browser-engine" ./cmd/kephal-browser-engine
    CGO_ENABLED=0 GOTOOLCHAIN=auto GOOS=darwin GOARCH="$TARGET_ARCH" \
      go build -trimpath -ldflags '-s -w' -o "$TMP_HELPER_BIN" ./cmd/kephal-browser-engine-helper
  )

  cat > "$BR_APP/Contents/Info.plist" <<BRPLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>CFBundleExecutable</key><string>kephal-browser-engine</string>
  <key>CFBundleIdentifier</key><string>dev.kephal.browser-engine</string>
  <key>CFBundleName</key><string>Kephal Browser Engine</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleVersion</key><string>${ENGINE_VER}</string>
  <key>LSUIElement</key><true/>
</dict></plist>
BRPLIST

  cp -cR "$CEF_FW_CACHE" "$BR_APP/Contents/Frameworks/" 2>/dev/null || cp -R "$CEF_FW_CACHE" "$BR_APP/Contents/Frameworks/"
  for PAIR in ":helper" " (GPU):helper.gpu" " (Renderer):helper.renderer" " (Plugin):helper.plugin" " (Alerts):helper.alerts"; do
    SUFFIX="${PAIR%%:*}"
    ID_SUFFIX="${PAIR##*:}"
    HNAME="Kephal Browser Engine Helper${SUFFIX}"
    HAPP="$BR_APP/Contents/Frameworks/${HNAME}.app"
    mkdir -p "$HAPP/Contents/MacOS"
    cp -f "$TMP_HELPER_BIN" "$HAPP/Contents/MacOS/$HNAME"
    chmod 0755 "$HAPP/Contents/MacOS/$HNAME"
    cat > "$HAPP/Contents/Info.plist" <<HPLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>CFBundleExecutable</key><string>${HNAME}</string>
  <key>CFBundleIdentifier</key><string>dev.kephal.browser-engine.${ID_SUFFIX}</string>
  <key>CFBundleName</key><string>${HNAME}</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>LSUIElement</key><true/>
</dict></plist>
HPLIST
    BUNDLED_HELPERS+=("$HAPP")
  done
  rm -f "$TMP_HELPER_BIN" "$BR_APP/engine.json"
  cat > "$BR_APP/Contents/Resources/engine.json" <<ENGJSON
{
  "version": "${ENGINE_VER}",
  "cef_version": "${CEF_FULL_VERSION}",
  "cef_rel": "Contents/Frameworks"
}
ENGJSON
  xattr -dr com.apple.quarantine "$BR_APP" >/dev/null 2>&1 || true
fi

# Bundle native libraries declared by MyGo plugins
# into Contents/Resources, where mygo.App.Path(mygo.PathResources) resolves them.
sha256_file() {
  shasum -a 256 "$1" | awk '{print tolower($1)}'
}

NATIVE_SPECS="$(
  cd "$ROOT"
  GOTOOLCHAIN=auto GOOS=darwin GOARCH="$TARGET_ARCH" go list -deps -f '{{.Dir}}' ./cmd/kephal \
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

cp "$ICNS_SRC" "$RES_DIR/kephal.icns"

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
	<string>kephal.icns</string>
	<key>CFBundleIdentifier</key>
	<string>${BUNDLE_ID}</string>
	<key>CFBundleInfoDictionaryVersion</key>
	<string>6.0</string>
	<key>CFBundleName</key>
	<string>${DISPLAY_NAME}</string>
	<key>CFBundlePackageType</key>
	<string>APPL</string>
	<key>CFBundleShortVersionString</key>
	<string>${APP_VERSION}</string>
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
  SIGN_IDENTITY="${KEPHAL_SIGN_IDENTITY:--}"
  SIGN_FLAGS=(--force --sign "$SIGN_IDENTITY")
  USE_HARDENED_RUNTIME=0
  if [[ "$SIGN_IDENTITY" != "-" ]]; then
    # Developer ID distribution & notarization require Hardened Runtime + secure timestamp.
    if [[ "${KEPHAL_HARDENED_RUNTIME:-}" == "1" ]] || [[ "$SIGN_IDENTITY" == *"Developer ID Application"* ]]; then
      USE_HARDENED_RUNTIME=1
      SIGN_FLAGS+=(--options runtime --timestamp)
    fi
  fi

  TMP_ENTITLEMENTS_DIR=""
  cleanup_sign_tmp() {
    if [[ -n "$TMP_ENTITLEMENTS_DIR" ]]; then
      rm -rf "$TMP_ENTITLEMENTS_DIR"
    fi
  }
  trap cleanup_sign_tmp EXIT

  MAIN_ENT_FLAGS=()
  HELPER_ENT_FLAGS=()
  if [[ "$USE_HARDENED_RUNTIME" -eq 1 ]]; then
    TMP_ENTITLEMENTS_DIR="$(mktemp -d "${TMPDIR:-/tmp}/kephal-entitlements.XXXXXX")"
    if [[ -n "${KEPHAL_ENTITLEMENTS:-}" ]]; then
      MAIN_ENT_FLAGS=(--entitlements "$KEPHAL_ENTITLEMENTS")
    else
      cat > "$TMP_ENTITLEMENTS_DIR/app.entitlements" <<'ENTPLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>com.apple.security.cs.allow-jit</key><true/>
  <key>com.apple.security.cs.allow-unsigned-executable-memory</key><true/>
  <key>com.apple.security.cs.disable-library-validation</key><true/>
</dict></plist>
ENTPLIST
      MAIN_ENT_FLAGS=(--entitlements "$TMP_ENTITLEMENTS_DIR/app.entitlements")
    fi
    cat > "$TMP_ENTITLEMENTS_DIR/helper.entitlements" <<'HENTPLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>com.apple.security.cs.allow-jit</key><true/>
  <key>com.apple.security.cs.allow-unsigned-executable-memory</key><true/>
  <key>com.apple.security.cs.disable-library-validation</key><true/>
</dict></plist>
HENTPLIST
    HELPER_ENT_FLAGS=(--entitlements "$TMP_ENTITLEMENTS_DIR/helper.entitlements")
  elif [[ -n "${KEPHAL_ENTITLEMENTS:-}" ]]; then
    MAIN_ENT_FLAGS=(--entitlements "$KEPHAL_ENTITLEMENTS")
  fi

  if [[ ${#BUNDLED_NATIVES[@]} -gt 0 ]]; then
    for native_file in "${BUNDLED_NATIVES[@]}"; do
      codesign "${SIGN_FLAGS[@]}" "$native_file" >/dev/null
    done
  fi
  if [[ ${#BUNDLED_HELPERS[@]} -gt 0 ]]; then
    CEF_FW="$CONTENTS/Helpers/Kephal Browser Engine.app/Contents/Frameworks/Chromium Embedded Framework.framework"
    if [[ -d "$CEF_FW" ]]; then
      # Sign every nested Mach-O binary/library inside Chromium Embedded Framework.framework
      # (Libraries/*.dylib, Helpers/chrome_crashpad_handler, etc.) before signing the
      # framework bundle itself, as required by Apple Hardened Runtime & notarization.
      while IFS= read -r -d '' nested_bin; do
        [[ "$nested_bin" == "$CEF_FW/Chromium Embedded Framework" ]] && continue
        if file -b "$nested_bin" | grep -q 'Mach-O'; then
          codesign "${SIGN_FLAGS[@]}" "$nested_bin" >/dev/null
        fi
      done < <(find "$CEF_FW" -type f -print0)
      codesign "${SIGN_FLAGS[@]}" "$CEF_FW" >/dev/null
    fi
    for helper_app in "${BUNDLED_HELPERS[@]}"; do
      codesign "${SIGN_FLAGS[@]}" ${HELPER_ENT_FLAGS[@]+"${HELPER_ENT_FLAGS[@]}"} "$helper_app" >/dev/null
    done
    codesign "${SIGN_FLAGS[@]}" ${HELPER_ENT_FLAGS[@]+"${HELPER_ENT_FLAGS[@]}"} "$CONTENTS/Helpers/Kephal Browser Engine.app" >/dev/null
  fi
  codesign "${SIGN_FLAGS[@]}" ${MAIN_ENT_FLAGS[@]+"${MAIN_ENT_FLAGS[@]}"} "$APP_DIR" >/dev/null
fi

# Refresh macOS LaunchServices / Finder icon cache for this bundle.
touch "$APP_DIR"
/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister -f "$APP_DIR" >/dev/null 2>&1 || true

echo "Built $APP_DIR"

# Package a self-contained macOS .dmg installer containing Kephal.app (with the
# bundled CEF browser engine inside Contents/Helpers) and an /Applications symlink.
if [[ "$BUILD_DMG" -eq 1 ]]; then
  if ! command -v hdiutil >/dev/null 2>&1; then
    echo "error: hdiutil is required to build a macOS .dmg image" >&2
    exit 1
  fi
  if [[ -z "$DMG_OUT" ]]; then
    mkdir -p "$ROOT/dist"
    DMG_OUT="$ROOT/dist/${DMG_PREFIX}-darwin-${TARGET_ARCH}.dmg"
  else
    [[ "$DMG_OUT" == /* ]] || DMG_OUT="$PWD/$DMG_OUT"
    mkdir -p "$(dirname "$DMG_OUT")"
  fi

  DMG_STAGE="$(mktemp -d "${TMPDIR:-/tmp}/kephal-dmg.XXXXXX")"
  cleanup_all_tmp() {
    rm -rf "$DMG_STAGE"
    if [[ -n "${TMP_ENTITLEMENTS_DIR:-}" ]]; then
      rm -rf "$TMP_ENTITLEMENTS_DIR"
    fi
  }
  trap cleanup_all_tmp EXIT

  cp -cR "$APP_DIR" "$DMG_STAGE/$(basename "$APP_DIR")" 2>/dev/null || cp -R "$APP_DIR" "$DMG_STAGE/$(basename "$APP_DIR")"
  ln -s /Applications "$DMG_STAGE/Applications"

  TMP_DMG="${DMG_OUT}.tmp.dmg"
  rm -f "$TMP_DMG" "$DMG_OUT"
  for attempt in 1 2 3; do
    rm -f "$TMP_DMG"
    if hdiutil create \
      -volname "$DISPLAY_NAME" \
      -srcfolder "$DMG_STAGE" \
      -ov \
      -format UDZO \
      -imagekey zlib-level=9 \
      "$TMP_DMG" >/dev/null; then
      break
    fi
    if [[ "$attempt" -eq 3 ]]; then
      echo "error: hdiutil create failed after 3 attempts" >&2
      exit 1
    fi
    echo "hdiutil create failed (attempt ${attempt}/3), retrying..." >&2
    sleep 2
  done
  mv -f "$TMP_DMG" "$DMG_OUT"

  if command -v codesign >/dev/null 2>&1 && [[ "${KEPHAL_SIGN_IDENTITY:-}" != "" ]] && [[ "${KEPHAL_SIGN_IDENTITY:-}" != "-" ]]; then
    codesign --force --sign "$KEPHAL_SIGN_IDENTITY" --timestamp "$DMG_OUT" >/dev/null
  fi

  echo "Packaged $DMG_OUT"
fi
