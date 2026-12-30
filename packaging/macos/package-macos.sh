#!/usr/bin/env bash
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
DEV_MODE=0
SHARED_PREVIEW=0
FAST_BUILD=""
CLEAN_CEF=0
BUILD_DMG=1
DMG_OUT=""
APP_DIR=""
TARGET_ARCH="${KEPHAL_ARCH:-}"
APP_VERSION="${KEPHAL_VERSION:-}"

while [[ $# -gt 0 ]]; do
  case "$1" in
    --dev)
      DEV_MODE=1
      shift
      ;;
    --shared|--preview)
      SHARED_PREVIEW=1
      shift
      ;;
    --fast)
      FAST_BUILD=1
      shift
      ;;
    --release)
      FAST_BUILD=0
      shift
      ;;
    --clean-cef)
      CLEAN_CEF=1
      shift
      ;;
    --no-dmg)
      BUILD_DMG=0
      shift
      ;;
    --arch)
      TARGET_ARCH="${2:-}"
      shift 2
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

if [[ -z "$TARGET_ARCH" ]]; then
  case "$(uname -m)" in
    arm64|aarch64) TARGET_ARCH="arm64" ;;
    x86_64|amd64) TARGET_ARCH="amd64" ;;
    *) echo "Unsupported macOS architecture: $(uname -m)" >&2; exit 1 ;;
  esac
fi

case "$TARGET_ARCH" in
  arm64|aarch64)
    TARGET_ARCH="arm64"
    ZIG_ARCH="aarch64"
    CEF_PLATFORM="macosarm64"
    CEF_SHA1="63faae7ccd6a497430c06d26b17c4cac20dca387"
    ;;
  amd64|x86_64)
    TARGET_ARCH="amd64"
    ZIG_ARCH="x86_64"
    CEF_PLATFORM="macosx64"
    CEF_SHA1="49f270a76788af4ff8d5d6de05b1adf22377108c"
    ;;
  *)
    echo "Unsupported macOS architecture: $TARGET_ARCH" >&2
    exit 1
    ;;
esac

HOST_ARCH="$(uname -m)"
HOST_ZIG_TARGET=""
case "$HOST_ARCH" in
  arm64|aarch64) HOST_ZIG_TARGET="aarch64-macos" ;;
  x86_64|amd64) HOST_ZIG_TARGET="x86_64-macos" ;;
esac
ZIG_TARGET="${ZIG_ARCH}-macos"
ZIG_TARGET_FLAGS=()
DAEMON_SDK_FLAGS=()
BROWSER_SDK_FLAGS=()
MACOS_SDK=""
if [[ "$ZIG_TARGET" != "$HOST_ZIG_TARGET" ]]; then
  ZIG_TARGET_FLAGS=("-Dtarget=${ZIG_TARGET}")
  MACOS_SDK="${KEPHAL_MACOS_SDK:-${SDKROOT:-$(xcrun --sdk macosx --show-sdk-path 2>/dev/null || true)}}"
  if [[ -z "$MACOS_SDK" ]]; then
    echo "error: unable to locate macOS SDK for cross-compiling ${ZIG_TARGET}" >&2
    exit 1
  fi
  DAEMON_SDK_FLAGS=("-Dmacos-sdk=${MACOS_SDK}")
  # Both browser executables link libz via shared. A cross-target Zig build
  # needs an explicit search prefix for the SDK's usr/lib/libz.tbd.
  BROWSER_SDK_FLAGS=(--search-prefix "$MACOS_SDK/usr")
fi

if [[ "$DEV_MODE" -eq 1 ]]; then
  BIN_NAME="kephal-dev"
  DISPLAY_NAME="Kephal Dev"
  DMG_PREFIX="Kephal-Dev"
  BUNDLE_ID="dev.kephal.desktop.dev"
  DAEMON_FLAGS=(-Ddev=true)
else
  BIN_NAME="kephal"
  DISPLAY_NAME="Kephal"
  DMG_PREFIX="Kephal"
  BUNDLE_ID="dev.kephal.desktop"
  DAEMON_FLAGS=()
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

if [[ -z "$FAST_BUILD" ]]; then
  if [[ "${KEPHAL_OPTIMIZE:-}" == "ReleaseFast" ]]; then
    FAST_BUILD=0
  elif [[ "$DEV_MODE" -eq 1 || "$SHARED_PREVIEW" -eq 1 ]]; then
    FAST_BUILD=1
  else
    FAST_BUILD=0
  fi
fi

if [[ "$FAST_BUILD" -eq 1 ]]; then
  GUI_FAST_ENV=1
  DAEMON_OPT="${KEPHAL_DAEMON_OPTIMIZE:-ReleaseSmall}"
else
  GUI_FAST_ENV=0
  DAEMON_OPT="${KEPHAL_DAEMON_OPTIMIZE:-${KEPHAL_OPTIMIZE:-ReleaseFast}}"
fi

SIGN_IDENTITY="${KEPHAL_SIGN_IDENTITY:--}"
USE_HARDENED_RUNTIME=0
if [[ "$SIGN_IDENTITY" != "-" ]]; then
  if [[ "${KEPHAL_HARDENED_RUNTIME:-}" == "1" ]] || [[ "$SIGN_IDENTITY" == *"Developer ID Application"* ]]; then
    USE_HARDENED_RUNTIME=1
  fi
fi

if [[ -z "$APP_VERSION" ]]; then
  APP_VERSION="$(git -C "$ROOT" describe --tags --exact-match 2>/dev/null || true)"
fi
APP_VERSION="${APP_VERSION#v}"
APP_VERSION="${APP_VERSION#V}"
APP_VERSION="${APP_VERSION:-0.2.0}"
# scripts/build-gui-*.sh read KEPHAL_VERSION and pass it as -Dversion.
export KEPHAL_VERSION="$APP_VERSION"

mkdir -p "$MACOS_DIR" "$RES_DIR"
rm -f "$MACOS_DIR/kephal-browser-engine"

# 1. Build pure-Zig GUI, Daemon, and Browser Engine IN PARALLEL across CPU cores.
PIDS=()
(
  KEPHAL_ZIG_TARGET="$ZIG_TARGET" \
  KEPHAL_MACOS_SDK="$MACOS_SDK" \
  KEPHAL_GUI_FAST_BUILD="$GUI_FAST_ENV" \
  KEPHAL_SKIP_CODESIGN=1 \
    /bin/sh "$ROOT/scripts/build-gui-macos.sh" --gui-only "$MACOS_DIR"
) &
PIDS+=($!)

(
  cd "$ROOT/daemon"
  "${ZIG:-zig}" build "-Doptimize=${DAEMON_OPT}" "-Dversion=$APP_VERSION" ${DAEMON_FLAGS[@]+"${DAEMON_FLAGS[@]}"} ${ZIG_TARGET_FLAGS[@]+"${ZIG_TARGET_FLAGS[@]}"} ${DAEMON_SDK_FLAGS[@]+"${DAEMON_SDK_FLAGS[@]}"}
  cp -f "zig-out/bin/$BIN_NAME" "$MACOS_DIR/$BIN_NAME"
  chmod 0755 "$MACOS_DIR/$BIN_NAME"
) &
PIDS+=($!)

if [[ "${KEPHAL_SKIP_BROWSER_BUNDLE:-0}" != "1" ]]; then
  (
    cd "$ROOT/browser-engine"
    "${ZIG:-zig}" build -Doptimize=ReleaseFast "-Dversion=$APP_VERSION" ${ZIG_TARGET_FLAGS[@]+"${ZIG_TARGET_FLAGS[@]}"} ${BROWSER_SDK_FLAGS[@]+"${BROWSER_SDK_FLAGS[@]}"}
  ) &
  PIDS+=($!)
fi

BUILD_FAILED=0
for pid in "${PIDS[@]}"; do
  if ! wait "$pid"; then
    BUILD_FAILED=1
  fi
done
if [[ "$BUILD_FAILED" -ne 0 ]]; then
  echo "error: parallel Zig build failed" >&2
  exit 1
fi

# 2. Bundle the pure-Zig CEF 158 browser engine + Spotify CEF framework inside Contents/Helpers
BUNDLED_HELPERS=()
SKIP_CEF_RESIGN=0
if [[ "${KEPHAL_SKIP_BROWSER_BUNDLE:-0}" != "1" ]]; then
  CEF_FULL_VERSION="158.0.6+g23f1736+chromium-158.0.8127.89"
  CHROMIUM_BUILD="158.0.8127.89"
  ENGINE_REV="$(sed -n 's/^pub const engine_revision: u32 = \([0-9]*\);/\1/p' "$ROOT/browser-engine/src/wire.zig")"
  ENGINE_VER="${CHROMIUM_BUILD}.${ENGINE_REV:-1}"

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
  ENGINE_BIN="$ROOT/browser-engine/zig-out/bin/kephal-browser-engine"
  HELPER_BIN="$ROOT/browser-engine/zig-out/bin/kephal-browser-engine-helper"
  ENGINE_SHA="$(shasum -a 256 "$ENGINE_BIN" | awk '{print $1}')"
  HELPER_SHA="$(shasum -a 256 "$HELPER_BIN" | awk '{print $1}')"
  CEF_STAMP="${CEF_FULL_VERSION}|${ENGINE_VER}|${SIGN_IDENTITY}|${USE_HARDENED_RUNTIME}|${ENGINE_SHA}|${HELPER_SHA}"
  STAMP_FILE="$BR_APP/Contents/Resources/.bundle-stamp"

  if [[ "$FAST_BUILD" -eq 1 && "$BUILD_DMG" -eq 0 && "$CLEAN_CEF" -eq 0 \
        && -f "$STAMP_FILE" \
        && "$(cat "$STAMP_FILE" 2>/dev/null || true)" == "$CEF_STAMP" \
        && -f "$BR_APP/Contents/Frameworks/Chromium Embedded Framework.framework/Chromium Embedded Framework" \
        && -f "$BR_APP/Contents/MacOS/kephal-browser-engine" ]]; then
    SKIP_CEF_RESIGN=1
  else
    mkdir -p "$BR_APP/Contents/MacOS" "$BR_APP/Contents/Frameworks" "$BR_APP/Contents/Resources"
    cp -f "$ENGINE_BIN" "$BR_APP/Contents/MacOS/kephal-browser-engine"
    chmod 0755 "$BR_APP/Contents/MacOS/kephal-browser-engine"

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

    rm -rf "$BR_APP/Contents/Frameworks/Chromium Embedded Framework.framework"
    cp -cR "$CEF_FW_CACHE" "$BR_APP/Contents/Frameworks/" 2>/dev/null || cp -R "$CEF_FW_CACHE" "$BR_APP/Contents/Frameworks/"
    for PAIR in ":helper" " (GPU):helper.gpu" " (Renderer):helper.renderer" " (Plugin):helper.plugin" " (Alerts):helper.alerts"; do
      SUFFIX="${PAIR%%:*}"
      ID_SUFFIX="${PAIR##*:}"
      HNAME="Kephal Browser Engine Helper${SUFFIX}"
      HAPP="$BR_APP/Contents/Frameworks/${HNAME}.app"
      mkdir -p "$HAPP/Contents/MacOS"
      cp -f "$HELPER_BIN" "$HAPP/Contents/MacOS/$HNAME"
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
    rm -f "$BR_APP/engine.json"
    cat > "$BR_APP/Contents/Resources/engine.json" <<ENGJSON
{
  "version": "${ENGINE_VER}",
  "cef_version": "${CEF_FULL_VERSION}",
  "cef_rel": "Contents/Frameworks"
}
ENGJSON
    xattr -dr com.apple.quarantine "$BR_APP" >/dev/null 2>&1 || true
    printf '%s\n' "$CEF_STAMP" > "$STAMP_FILE"
  fi
fi

cp -f "$ICNS_SRC" "$RES_DIR/kephal.icns"
cp -f "$ROOT/LICENSE" "$RES_DIR/LICENSE"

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
	<key>NSLocalNetworkUsageDescription</key>
	<string>Find nearby Kephal computers and connect to sessions you authorize.</string>
	<key>NSHighResolutionCapable</key>
	<true/>
</dict>
</plist>
PLIST

mkdir -p "$RES_DIR/zh-Hans.lproj"
cat > "$RES_DIR/zh-Hans.lproj/InfoPlist.strings" <<'STRINGS'
"NSLocalNetworkUsageDescription" = "在局域网中发现运行 Kephal 的电脑，并连接已获授权的会话。";
STRINGS

if command -v codesign >/dev/null 2>&1; then
  SIGN_FLAGS=(--force --sign "$SIGN_IDENTITY")
  if [[ "$SIGN_IDENTITY" != "-" && -n "${KEPHAL_SIGN_KEYCHAIN:-}" ]]; then
    SIGN_FLAGS+=(--keychain "$KEPHAL_SIGN_KEYCHAIN")
  fi
  DMG_SIGN_FLAGS=("${SIGN_FLAGS[@]}" --timestamp)
  if [[ "$USE_HARDENED_RUNTIME" -eq 1 ]]; then
    SIGN_FLAGS+=(--options runtime --timestamp)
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

  for macos_dylib in "$MACOS_DIR"/*.dylib "$MACOS_DIR"/libs/*.dylib; do
    [[ -f "$macos_dylib" ]] && codesign "${SIGN_FLAGS[@]}" "$macos_dylib" >/dev/null
  done
  codesign "${SIGN_FLAGS[@]}" ${MAIN_ENT_FLAGS[@]+"${MAIN_ENT_FLAGS[@]}"} "$MACOS_DIR/kephal-gui" >/dev/null
  if [[ "$SKIP_CEF_RESIGN" -eq 0 && ${#BUNDLED_HELPERS[@]} -gt 0 ]]; then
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

touch "$APP_DIR"
/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister -f "$APP_DIR" >/dev/null 2>&1 || true

echo "Built $APP_DIR"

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
    codesign "${DMG_SIGN_FLAGS[@]}" "$DMG_OUT" >/dev/null
  fi

  echo "Packaged $DMG_OUT"
fi
