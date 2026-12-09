#!/usr/bin/env bash
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
DEV_MODE=0
SKIP_BROWSER_BUNDLE="${KEPHAL_SKIP_BROWSER_BUNDLE:-0}"
APP_VERSION="${KEPHAL_VERSION:-}"
TARGET_GOARCH=""
OUT_DIR=""
APPDIR_OUT=""
KEEP_APPDIR=0

while [[ $# -gt 0 ]]; do
  case "$1" in
    --dev)
      DEV_MODE=1
      shift
      ;;
    --skip-browser-bundle)
      SKIP_BROWSER_BUNDLE=1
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
    --arch)
      TARGET_GOARCH="${2:-}"
      if [[ -z "$TARGET_GOARCH" ]]; then
        echo "error: --arch requires amd64|x86_64|arm64|aarch64" >&2
        exit 1
      fi
      shift 2
      ;;
    --out-dir)
      OUT_DIR="${2:-}"
      if [[ -z "$OUT_DIR" ]]; then
        echo "error: --out-dir requires a directory path" >&2
        exit 1
      fi
      shift 2
      ;;
    --appdir)
      APPDIR_OUT="${2:-}"
      if [[ -z "$APPDIR_OUT" ]]; then
        echo "error: --appdir requires a directory path" >&2
        exit 1
      fi
      shift 2
      ;;
    --keep-appdir)
      KEEP_APPDIR=1
      shift
      ;;
    -h|--help)
      cat <<'USAGE'
Usage: packaging/linux/package-linux.sh [options]

Build a self-contained Linux release archive (.tar.gz) and AppDir-ready layout
bundling the Kephal Go backend (kephal), pure-Zig Vulkan 1.3 Wayland GUI
(kephal-gui), optional libghostty-vt.so, Spotify CEF 158 browser sidecar,
XDG desktop entry, and brand icons.

Options:
  --version <ver>        Semantic version (defaults to $KEPHAL_VERSION, git tag, or 0.1.0)
  --arch <arch>          Target architecture: amd64 (x86_64) or arm64 (aarch64)
  --out-dir <dir>        Output directory (default: dist)
  --appdir <dir>         Copy staged AppDir layout to <dir>
  --keep-appdir          Retain <out-dir>/<pkg>-linux-<arch>.AppDir alongside .tar.gz
  --dev                  Build isolated Kephal Dev edition
  --skip-browser-bundle  Skip bundling Spotify CEF 158 runtime
USAGE
      exit 0
      ;;
    *)
      echo "error: unexpected argument: $1" >&2
      exit 1
      ;;
  esac
done

HOST_ARCH=""
case "$(uname -m)" in
  x86_64|amd64) HOST_ARCH="amd64" ;;
  aarch64|arm64) HOST_ARCH="arm64" ;;
  *) HOST_ARCH="$(uname -m)" ;;
esac

if [[ -z "$TARGET_GOARCH" ]]; then
  TARGET_GOARCH="$HOST_ARCH"
fi

case "$TARGET_GOARCH" in
  amd64|x86_64)
    TARGET_GOARCH="amd64"
    ZIG_TARGET="x86_64-linux-gnu"
    CEF_PLATFORM="linux64"
    CEF_SHA1="ec558d6b418d5e31c8ee630f53c3983128d1cbe0"
    ;;
  arm64|aarch64)
    TARGET_GOARCH="arm64"
    ZIG_TARGET="aarch64-linux-gnu"
    CEF_PLATFORM="linuxarm64"
    CEF_SHA1="ba2969fecbb1cd305f5f3d532ee62e703e83c8ce"
    ;;
  *)
    echo "error: unsupported target arch: $TARGET_GOARCH (use amd64 or arm64)" >&2
    exit 1
    ;;
esac

if [[ "$DEV_MODE" -eq 1 ]]; then
  PKG_NAME="kephal-dev"
  BIN_NAME="kephal-dev"
  GUI_BIN_NAME="kephal-gui-dev"
  GUI_ZIG_STEP="gui-dev"
  DISPLAY_NAME="Kephal Dev"
  WM_CLASS="kephal-dev"
  BUILD_ARGS=(-tags dev)
else
  PKG_NAME="kephal"
  BIN_NAME="kephal"
  GUI_BIN_NAME="kephal-gui"
  GUI_ZIG_STEP="gui"
  DISPLAY_NAME="Kephal"
  WM_CLASS="kephal"
  BUILD_ARGS=()
fi

if [[ -z "$APP_VERSION" ]]; then
  APP_VERSION="$(git -C "$ROOT" describe --tags --exact-match 2>/dev/null || true)"
fi
APP_VERSION="${APP_VERSION#v}"
APP_VERSION="${APP_VERSION#V}"
APP_VERSION="${APP_VERSION:-0.1.0}"
GIT_COMMIT="$(git -C "$ROOT" rev-parse --short=12 HEAD 2>/dev/null || true)"
BUILD_DATE="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
VERSION_LDFLAGS="-s -w -X kephal/internal/buildinfo.version=${APP_VERSION} -X kephal/internal/buildinfo.gitCommit=${GIT_COMMIT} -X kephal/internal/buildinfo.buildDate=${BUILD_DATE}"

OUT_DIR="${OUT_DIR:-$ROOT/dist}"
[[ "$OUT_DIR" == /* ]] || OUT_DIR="$PWD/$OUT_DIR"
mkdir -p "$OUT_DIR"

WORK_DIR="$(mktemp -d "${TMPDIR:-/tmp}/kephal-linux-pkg.XXXXXX")"
cleanup() {
  rm -rf "$WORK_DIR"
}
trap cleanup EXIT

STAGE_NAME="${PKG_NAME}-linux-${TARGET_GOARCH}"
APPDIR="$WORK_DIR/${STAGE_NAME}"
USR_BIN="$APPDIR/usr/bin"
USR_SHARE="$APPDIR/usr/share"
APPS_DIR="$USR_SHARE/applications"
ICON_SCALABLE_DIR="$USR_SHARE/icons/hicolor/scalable/apps"
ICON_256_DIR="$USR_SHARE/icons/hicolor/256x256/apps"
LICENSES_DIR="$USR_SHARE/licenses/${PKG_NAME}"
DOCS_DIR="$USR_SHARE/doc/${PKG_NAME}"

mkdir -p "$USR_BIN" "$APPS_DIR" "$ICON_SCALABLE_DIR" "$LICENSES_DIR/third-party" "$DOCS_DIR"

# 1. Build pure-Go Linux backend (CLI + daemon + merged CEF 158 browser-engine).
echo "Building ${BIN_NAME} (${APP_VERSION}, linux/${TARGET_GOARCH})..."
(
  cd "$ROOT/backend"
  CGO_ENABLED=0 GOTOOLCHAIN=auto GOOS=linux GOARCH="$TARGET_GOARCH" \
    go build -trimpath ${BUILD_ARGS[@]+"${BUILD_ARGS[@]}"} -ldflags "$VERSION_LDFLAGS" \
    -o "$USR_BIN/$BIN_NAME" ./cmd/kephal
)
chmod 0755 "$USR_BIN/$BIN_NAME"

# 2. Build native Zig Vulkan 1.3 Wayland GUI (kephal-gui / kephal-gui-dev).
echo "Building ${GUI_BIN_NAME} (linux/${TARGET_GOARCH})..."
if [[ -n "${KEPHAL_GUI_BIN:-}" && -f "$KEPHAL_GUI_BIN" ]]; then
  cp -f "$KEPHAL_GUI_BIN" "$USR_BIN/$GUI_BIN_NAME"
elif [[ "$DEV_MODE" -eq 0 ]]; then
  if [[ "$TARGET_GOARCH" != "$HOST_ARCH" ]]; then
    KEPHAL_ZIG_TARGET="$ZIG_TARGET" /bin/sh "$ROOT/scripts/build-gui-linux.sh" --gui-only "$USR_BIN"
  else
    /bin/sh "$ROOT/scripts/build-gui-linux.sh" --gui-only "$USR_BIN"
  fi
else
  (
    cd "$ROOT/gui"
    export ZUI_VULKAN_INCLUDE="${ZUI_VULKAN_INCLUDE:-/usr/include}"
    ZIG_ARGS=(build "$GUI_ZIG_STEP" -Doptimize=ReleaseSafe)
    if [[ "$TARGET_GOARCH" != "$HOST_ARCH" ]]; then
      ZIG_ARGS+=("-Dtarget=$ZIG_TARGET")
    fi
    "${ZIG:-zig}" "${ZIG_ARGS[@]}"
    cp -f "zig-out/bin/$GUI_BIN_NAME" "$USR_BIN/$GUI_BIN_NAME"
  )
fi
chmod 0755 "$USR_BIN/$GUI_BIN_NAME"

# 3. Bundle libghostty-vt.so beside kephal-gui (resolved via $ORIGIN RPATH).
GHOSTTY_LIB="${KEPHAL_GHOSTTY_VT_LIB:-}"
if [[ -z "$GHOSTTY_LIB" && -f "$ROOT/bin/libghostty-vt.so" ]]; then
  GHOSTTY_LIB="$ROOT/bin/libghostty-vt.so"
fi
if [[ -n "$GHOSTTY_LIB" && -f "$GHOSTTY_LIB" ]]; then
  cp -fL "$GHOSTTY_LIB" "$USR_BIN/libghostty-vt.so"
  chmod 0755 "$USR_BIN/libghostty-vt.so"
fi

# 4. Bundle Spotify CEF 158 browser sidecar beside kephal in usr/bin/Kephal Browser Engine.
if [[ "$SKIP_BROWSER_BUNDLE" != "1" ]]; then
  CEF_FULL_VERSION="158.0.6+g23f1736+chromium-158.0.8127.89"
  CHROMIUM_BUILD="158.0.8127.89"
  ENGINE_REV="$(sed -n 's/^const EngineRevision = \([0-9]*\)/\1/p' "$ROOT/backend/internal/browser/protocol.go")"
  ENGINE_VER="${CHROMIUM_BUILD}.${ENGINE_REV:-1}"

  CEF_SRC_DIR=""
  CEF_CACHE_ROOT="${XDG_CACHE_HOME:-$HOME/.cache}/kephal/cef"
  CEF_UNPACK_CACHE="$CEF_CACHE_ROOT/${CHROMIUM_BUILD}/${CEF_PLATFORM}"

  for cand in \
    "$ROOT/sidecar/browser-engine/.cef-cache/${CHROMIUM_BUILD}/${CEF_PLATFORM}" \
    "$CEF_UNPACK_CACHE" \
    "$HOME/.kephal/browser-engine"/${CHROMIUM_BUILD}*/"Kephal Browser Engine"; do
    if [[ -f "$cand/libcef.so" && -f "$cand/resources.pak" && -d "$cand/locales" ]]; then
      CEF_SRC_DIR="$cand"
      echo "Reusing cached Linux CEF 158 runtime from $CEF_SRC_DIR"
      break
    fi
  done

  if [[ -z "$CEF_SRC_DIR" ]]; then
    mkdir -p "$CEF_CACHE_ROOT"
    ARCHIVE_NAME="cef_binary_${CEF_FULL_VERSION}_${CEF_PLATFORM}_minimal.tar.bz2"
    URL_NAME="${ARCHIVE_NAME//+/%2B}"
    ARCHIVE_PATH="$CEF_CACHE_ROOT/$ARCHIVE_NAME"
    if [[ ! -f "$ARCHIVE_PATH" ]]; then
      echo "Downloading Spotify CEF ${CEF_FULL_VERSION} (${CEF_PLATFORM})..."
      curl -fsSL --retry 3 --retry-delay 2 -o "${ARCHIVE_PATH}.part" "https://cef-builds.spotifycdn.com/${URL_NAME}"
      mv -f "${ARCHIVE_PATH}.part" "$ARCHIVE_PATH"
    fi
    if command -v sha1sum >/dev/null 2>&1; then
      GOT_SHA1="$(sha1sum "$ARCHIVE_PATH" | awk '{print tolower($1)}')"
    else
      GOT_SHA1="$(shasum -a 1 "$ARCHIVE_PATH" | awk '{print tolower($1)}')"
    fi
    if [[ "$GOT_SHA1" != "$CEF_SHA1" ]]; then
      rm -f "$ARCHIVE_PATH"
      echo "error: ${ARCHIVE_NAME} SHA-1 mismatch: got ${GOT_SHA1}, expected ${CEF_SHA1}" >&2
      exit 1
    fi
    TMP_UNPACK="$WORK_DIR/cef-unpack"
    mkdir -p "$TMP_UNPACK"
    echo "Extracting ${ARCHIVE_NAME}..."
    tar -xjf "$ARCHIVE_PATH" -C "$TMP_UNPACK"
    EXTRACTED_ROOT="$TMP_UNPACK/${ARCHIVE_NAME%.tar.bz2}"
    rm -rf "$CEF_UNPACK_CACHE"
    mkdir -p "$CEF_UNPACK_CACHE"
    cp -a "$EXTRACTED_ROOT/Release/." "$CEF_UNPACK_CACHE/"
    cp -a "$EXTRACTED_ROOT/Resources/." "$CEF_UNPACK_CACHE/"
    for doc in CREDITS.html LICENSE.txt; do
      if [[ -f "$EXTRACTED_ROOT/$doc" ]]; then
        cp -f "$EXTRACTED_ROOT/$doc" "$CEF_UNPACK_CACHE/"
      fi
    done
    rm -rf "$TMP_UNPACK" "$ARCHIVE_PATH"
    CEF_SRC_DIR="$CEF_UNPACK_CACHE"
  fi

  BUNDLE_DIR="$USR_BIN/Kephal Browser Engine"
  mkdir -p "$BUNDLE_DIR"
  cp -a "$CEF_SRC_DIR/." "$BUNDLE_DIR/"
  # Drop static build archives and SUID sandbox helper not used in OSR mode.
  find "$BUNDLE_DIR" -maxdepth 1 \( -name '*.a' -o -name '*.lib' -o -name 'chrome-sandbox' \) -delete

  echo "Building standalone kephal-browser-engine sidecar (linux/${TARGET_GOARCH})..."
  (
    cd "$ROOT/sidecar/browser-engine"
    CGO_ENABLED=0 GOTOOLCHAIN=auto GOOS=linux GOARCH="$TARGET_GOARCH" \
      go build -trimpath -ldflags '-s -w' \
      -o "$BUNDLE_DIR/kephal-browser-engine" ./cmd/kephal-browser-engine
  )
  chmod 0755 "$BUNDLE_DIR/kephal-browser-engine"

  cat > "$BUNDLE_DIR/engine.json" <<ENGJSON
{
  "version": "${ENGINE_VER}",
  "cef_version": "${CEF_FULL_VERSION}",
  "cef_rel": "."
}
ENGJSON
fi

# 5. Install desktop entry, brand icons, AppRun, and local install helper.
DESKTOP_SRC="$ROOT/packaging/linux/kephal.desktop"
if [[ ! -f "$DESKTOP_SRC" ]]; then
  echo "error: missing desktop entry template: $DESKTOP_SRC" >&2
  exit 1
fi

sed \
  -e "s|^Name=.*|Name=${DISPLAY_NAME}|" \
  -e "s|^Exec=.*|Exec=${BIN_NAME} %U|" \
  -e "s|^Icon=.*|Icon=${PKG_NAME}|" \
  -e "s|^StartupWMClass=.*|StartupWMClass=${WM_CLASS}|" \
  "$DESKTOP_SRC" > "$APPS_DIR/${PKG_NAME}.desktop"
cp -f "$APPS_DIR/${PKG_NAME}.desktop" "$APPDIR/${PKG_NAME}.desktop"

ICON_SVG_SRC="$ROOT/assets/brand/mark-color-ondark.svg"
if [[ ! -f "$ICON_SVG_SRC" ]]; then
  echo "error: missing brand icon: $ICON_SVG_SRC" >&2
  exit 1
fi
cp -f "$ICON_SVG_SRC" "$ICON_SCALABLE_DIR/${PKG_NAME}.svg"
cp -f "$ICON_SVG_SRC" "$APPDIR/${PKG_NAME}.svg"
ln -sf "${PKG_NAME}.svg" "$APPDIR/.DirIcon"

# Generate 256x256 PNG icon when a rasterizer is available (for older icon themes / AppImage).
if command -v rsvg-convert >/dev/null 2>&1; then
  mkdir -p "$ICON_256_DIR"
  rsvg-convert -w 256 -h 256 "$ICON_SVG_SRC" -o "$ICON_256_DIR/${PKG_NAME}.png"
elif command -v magick >/dev/null 2>&1; then
  mkdir -p "$ICON_256_DIR"
  magick -background none -resize 256x256 "$ICON_SVG_SRC" "$ICON_256_DIR/${PKG_NAME}.png"
elif command -v convert >/dev/null 2>&1; then
  mkdir -p "$ICON_256_DIR"
  convert -background none -resize 256x256 "$ICON_SVG_SRC" "$ICON_256_DIR/${PKG_NAME}.png"
fi

cat > "$APPDIR/AppRun" <<APPRUN
#!/usr/bin/env sh
set -eu
HERE="\$(CDPATH='' cd -- "\$(dirname -- "\$0")" && pwd)"
export PATH="\$HERE/usr/bin:\$PATH"
exec "\$HERE/usr/bin/${BIN_NAME}" "\$@"
APPRUN
chmod 0755 "$APPDIR/AppRun"
ln -sf "usr/bin/${BIN_NAME}" "$APPDIR/${BIN_NAME}"

cat > "$APPDIR/install.sh" <<INSTSH
#!/usr/bin/env bash
set -euo pipefail
SRC="\$(cd "\$(dirname "\$0")" && pwd)"
PREFIX="\${KEPHAL_INSTALL_PREFIX:-\$HOME/.local}"
OPT_DIR="\$PREFIX/opt/${PKG_NAME}"
BIN_DIR="\$PREFIX/bin"
APP_DIR="\$PREFIX/share/applications"
ICON_DIR="\$PREFIX/share/icons/hicolor"

mkdir -p "\$OPT_DIR" "\$BIN_DIR" "\$APP_DIR" "\$ICON_DIR/scalable/apps"
rm -rf "\$OPT_DIR"
mkdir -p "\$OPT_DIR"
cp -a "\$SRC/usr/bin/." "\$OPT_DIR/"
ln -sf "\$OPT_DIR/${BIN_NAME}" "\$BIN_DIR/${BIN_NAME}"

sed \
  -e "s|^Exec=.*|Exec=\$BIN_DIR/${BIN_NAME} %U|" \
  "\$SRC/usr/share/applications/${PKG_NAME}.desktop" > "\$APP_DIR/${PKG_NAME}.desktop"
cp -f "\$SRC/usr/share/icons/hicolor/scalable/apps/${PKG_NAME}.svg" "\$ICON_DIR/scalable/apps/${PKG_NAME}.svg"
if [[ -f "\$SRC/usr/share/icons/hicolor/256x256/apps/${PKG_NAME}.png" ]]; then
  mkdir -p "\$ICON_DIR/256x256/apps"
  cp -f "\$SRC/usr/share/icons/hicolor/256x256/apps/${PKG_NAME}.png" "\$ICON_DIR/256x256/apps/${PKG_NAME}.png"
fi

if command -v update-desktop-database >/dev/null 2>&1; then
  update-desktop-database -q "\$APP_DIR" 2>/dev/null || true
fi
if command -v gtk-update-icon-cache >/dev/null 2>&1; then
  gtk-update-icon-cache -q -t -f "\$ICON_DIR" 2>/dev/null || true
fi
echo "Installed ${DISPLAY_NAME} to \$OPT_DIR (launcher: \$BIN_DIR/${BIN_NAME})"
INSTSH
chmod 0755 "$APPDIR/install.sh"

# 6. Collect Go dependency licenses and documentation.
echo "Collecting dependency licenses and documentation..."
DEPS_TXT="$LICENSES_DIR/dependencies.txt"
: > "$DEPS_TXT"
(
  cd "$ROOT/backend"
  CGO_ENABLED=0 GOTOOLCHAIN=auto GOOS=linux GOARCH="$TARGET_GOARCH" \
    go list ${BUILD_ARGS[@]+"${BUILD_ARGS[@]}"} -deps -f '{{with .Module}}{{.Path}}|{{.Version}}|{{.Dir}}{{end}}' ./cmd/kephal \
    | awk 'NF' | sort -u
) | while IFS='|' read -r mod ver dir; do
  [[ -n "$ver" && -d "$dir" ]] || continue
  safe_name="$(printf '%s' "$mod" | sed 's/[^a-zA-Z0-9.-]/_/g')"
  shopt -s nullglob nocasematch
  for lic in "$dir"/*; do
    [[ -f "$lic" ]] || continue
    base="$(basename "$lic")"
    if [[ "$base" =~ ^(licen[cs]e|copying|notice|patents)([._-].*)?$ ]]; then
      cp -f "$lic" "$LICENSES_DIR/third-party/${safe_name}-${base}"
    fi
  done
  shopt -u nullglob nocasematch
  echo "$mod $ver" >> "$DEPS_TXT"
done

GO_ROOT="$(cd "$ROOT/backend" && GOTOOLCHAIN=auto go env GOROOT)"
if [[ -f "$GO_ROOT/LICENSE" ]]; then
  cp -f "$GO_ROOT/LICENSE" "$LICENSES_DIR/third-party/go-LICENSE"
fi
cp -f "$ROOT/LICENSE" "$LICENSES_DIR/LICENSE"
cp -f "$ROOT/LICENSE" "$APPDIR/LICENSE"
cp -f "$ROOT/README.md" "$DOCS_DIR/README.md"
cp -f "$ROOT/README.md" "$APPDIR/README.md"
if [[ -f "$ROOT/docs/acceptance.md" ]]; then
  cp -f "$ROOT/docs/acceptance.md" "$DOCS_DIR/acceptance.md"
fi

# 7. Produce release .tar.gz archive (and optional AppDir copy).
ARCHIVE_OUT="$OUT_DIR/${STAGE_NAME}.tar.gz"
TMP_ARCHIVE="${ARCHIVE_OUT}.tmp"
rm -f "$TMP_ARCHIVE" "$ARCHIVE_OUT"
tar -C "$WORK_DIR" -czf "$TMP_ARCHIVE" "$STAGE_NAME"
mv -f "$TMP_ARCHIVE" "$ARCHIVE_OUT"

if [[ -n "$APPDIR_OUT" ]]; then
  [[ "$APPDIR_OUT" == /* ]] || APPDIR_OUT="$PWD/$APPDIR_OUT"
  rm -rf "$APPDIR_OUT"
  mkdir -p "$(dirname "$APPDIR_OUT")"
  cp -a "$APPDIR" "$APPDIR_OUT"
  echo "Staged AppDir at $APPDIR_OUT"
elif [[ "$KEEP_APPDIR" -eq 1 ]]; then
  DEST_APPDIR="$OUT_DIR/${STAGE_NAME}.AppDir"
  rm -rf "$DEST_APPDIR"
  cp -a "$APPDIR" "$DEST_APPDIR"
  echo "Staged AppDir at $DEST_APPDIR"
fi

echo "Packaged $ARCHIVE_OUT"
ls -lh "$ARCHIVE_OUT"
