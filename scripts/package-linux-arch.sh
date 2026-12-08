#!/usr/bin/env bash
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
DEV_MODE=0
SKIP_BROWSER_BUNDLE="${KEPHAL_SKIP_BROWSER_BUNDLE:-0}"
APP_VERSION="${KEPHAL_VERSION:-}"
TARGET_GOARCH=""
PKG_REL="1"
OUT_DIR=""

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
    --pkgrel)
      PKG_REL="${2:-}"
      if [[ -z "$PKG_REL" ]]; then
        echo "error: --pkgrel requires a release number" >&2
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
    -h|--help)
      cat <<'USAGE'
Usage: scripts/package-linux-arch.sh [options]

Build a native Arch Linux / Omarchy pacman installer package (.pkg.tar.zst)
for Kephal with the bundled Spotify CEF 158 browser engine.

Options:
  --version <ver>        Semantic version (defaults to $KEPHAL_VERSION, git tag, or 0.1.0)
  --arch <arch>          Target architecture: amd64 (x86_64) or arm64 (aarch64)
  --pkgrel <n>           Arch package release number (default: 1)
  --out-dir <dir>        Output directory (default: dist)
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

if [[ -z "$TARGET_GOARCH" ]]; then
  case "$(uname -m)" in
    x86_64|amd64) TARGET_GOARCH="amd64" ;;
    aarch64|arm64) TARGET_GOARCH="arm64" ;;
    *)
      echo "error: unsupported host arch $(uname -m); pass --arch amd64 or --arch arm64" >&2
      exit 1
      ;;
  esac
fi

case "$TARGET_GOARCH" in
  amd64|x86_64)
    TARGET_GOARCH="amd64"
    ARCH_TARGET="x86_64"
    CEF_PLATFORM="linux64"
    CEF_SHA1="ec558d6b418d5e31c8ee630f53c3983128d1cbe0"
    ;;
  arm64|aarch64)
    TARGET_GOARCH="arm64"
    ARCH_TARGET="aarch64"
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
  DISPLAY_NAME="Kephal Dev"
  WM_CLASS="kephal-dev"
  BUILD_TAGS="dev"
else
  PKG_NAME="kephal"
  BIN_NAME="kephal"
  DISPLAY_NAME="Kephal"
  WM_CLASS="kephal"
  BUILD_TAGS="mygo_noinspector"
fi

if [[ -z "$APP_VERSION" ]]; then
  APP_VERSION="$(git -C "$ROOT" describe --tags --exact-match 2>/dev/null || true)"
fi
APP_VERSION="${APP_VERSION#v}"
APP_VERSION="${APP_VERSION#V}"
APP_VERSION="${APP_VERSION:-0.1.0}"
# Arch pkgver forbids hyphens; normalize prerelease tags (e.g. 1.0.0-rc.1 -> 1.0.0_rc.1).
ARCH_PKGVER="${APP_VERSION//-/_}"
GIT_COMMIT="$(git -C "$ROOT" rev-parse --short=12 HEAD 2>/dev/null || true)"
BUILD_DATE="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
VERSION_LDFLAGS="-s -w -X kephal/internal/buildinfo.version=${APP_VERSION} -X kephal/internal/buildinfo.gitCommit=${GIT_COMMIT} -X kephal/internal/buildinfo.buildDate=${BUILD_DATE}"

OUT_DIR="${OUT_DIR:-$ROOT/dist}"
[[ "$OUT_DIR" == /* ]] || OUT_DIR="$PWD/$OUT_DIR"
mkdir -p "$OUT_DIR"

WORK_DIR="$(mktemp -d "${TMPDIR:-/tmp}/kephal-arch-pkg.XXXXXX")"
cleanup() {
  rm -rf "$WORK_DIR"
}
trap cleanup EXIT

STAGE_DIR="$WORK_DIR/stage"
PAYLOAD_DIR="$STAGE_DIR/payload"
LICENSES_DIR="$STAGE_DIR/licenses"
DOCS_DIR="$STAGE_DIR/docs"
ICONS_DIR="$STAGE_DIR/icons"
mkdir -p "$PAYLOAD_DIR" "$LICENSES_DIR" "$DOCS_DIR" "$ICONS_DIR"

# 1. Build unified pure-Go Linux binary (GUI + in-process daemon + merged CEF 158 browser-engine).
echo "Building ${BIN_NAME} (${APP_VERSION}, linux/${TARGET_GOARCH})..."
(
  cd "$ROOT"
  CGO_ENABLED=0 GOTOOLCHAIN=auto GOOS=linux GOARCH="$TARGET_GOARCH" \
    go build -trimpath -tags "$BUILD_TAGS" -ldflags "$VERSION_LDFLAGS" \
    -o "$PAYLOAD_DIR/$BIN_NAME" ./cmd/kephal
)
chmod 0755 "$PAYLOAD_DIR/$BIN_NAME"

# 2. Bundle Spotify CEF 158 Linux runtime beside the binary inside
#    /opt/<pkgname>/Kephal Browser Engine so the built-in browser works out of
#    the box on Omarchy / Arch Linux without runtime downloads.
if [[ "$SKIP_BROWSER_BUNDLE" != "1" ]]; then
  CEF_FULL_VERSION="158.0.6+g23f1736+chromium-158.0.8127.89"
  CHROMIUM_BUILD="158.0.8127.89"
  ENGINE_REV="$(sed -n 's/^const EngineRevision = \([0-9]*\)/\1/p' "$ROOT/internal/browser/protocol.go")"
  ENGINE_VER="${CHROMIUM_BUILD}.${ENGINE_REV:-1}"

  CEF_SRC_DIR=""
  CEF_CACHE_ROOT="${XDG_CACHE_HOME:-$HOME/.cache}/kephal/cef"
  CEF_UNPACK_CACHE="$CEF_CACHE_ROOT/${CHROMIUM_BUILD}/${CEF_PLATFORM}"

  for cand in \
    "$ROOT/sidecar/browser-engine/.cef-cache/${CHROMIUM_BUILD}/${CEF_PLATFORM}" \
    "$CEF_UNPACK_CACHE" \
    "$HOME/.kephal/browser-engine"/${CHROMIUM_BUILD}*/"Kephal Browser Engine" \
    "$HOME/.kephal/browser-engine"/${CHROMIUM_BUILD}*/"Vortex Browser Engine"; do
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
    GOT_SHA1="$(sha1sum "$ARCHIVE_PATH" | awk '{print tolower($1)}')"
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

  BUNDLE_DIR="$PAYLOAD_DIR/Kephal Browser Engine"
  mkdir -p "$BUNDLE_DIR"
  cp -a "$CEF_SRC_DIR/." "$BUNDLE_DIR/"
  # Drop static build archives and SUID sandbox helper not used in bundled OSR mode.
  find "$BUNDLE_DIR" -maxdepth 1 \( -name '*.a' -o -name '*.lib' -o -name 'chrome-sandbox' \) -delete
  cat > "$BUNDLE_DIR/engine.json" <<ENGJSON
{
  "version": "${ENGINE_VER}",
  "cef_version": "${CEF_FULL_VERSION}",
  "cef_rel": "."
}
ENGJSON
fi

# 3. Collect Go dependency licenses and docs.
echo "Collecting dependency licenses and documentation..."
DEPS_TXT="$LICENSES_DIR/dependencies.txt"
: > "$DEPS_TXT"
(
  cd "$ROOT"
  CGO_ENABLED=0 GOTOOLCHAIN=auto GOOS=linux GOARCH="$TARGET_GOARCH" \
    go list -tags "$BUILD_TAGS" -deps -f '{{with .Module}}{{.Path}}|{{.Version}}|{{.Dir}}{{end}}' ./cmd/kephal \
    | awk 'NF' | sort -u
) | while IFS='|' read -r mod ver dir; do
  [[ -n "$ver" && -d "$dir" ]] || continue
  safe_name="$(printf '%s' "$mod" | sed 's/[^a-zA-Z0-9.-]/_/g')"
  shopt -s nullglob nocasematch
  for lic in "$dir"/*; do
    [[ -f "$lic" ]] || continue
    base="$(basename "$lic")"
    if [[ "$base" =~ ^(licen[cs]e|copying|notice|patents)([._-].*)?$ ]]; then
      cp -f "$lic" "$LICENSES_DIR/${safe_name}-${base}"
    fi
  done
  shopt -u nullglob nocasematch
  echo "$mod $ver" >> "$DEPS_TXT"
done
GO_ROOT="$(cd "$ROOT" && GOTOOLCHAIN=auto go env GOROOT)"
if [[ -f "$GO_ROOT/LICENSE" ]]; then
  cp -f "$GO_ROOT/LICENSE" "$LICENSES_DIR/go-LICENSE"
fi
cp -f "$ROOT/LICENSE" "$STAGE_DIR/LICENSE"
cp -f "$ROOT/README.md" "$DOCS_DIR/README.md"
if [[ -f "$ROOT/docs/acceptance.md" ]]; then
  cp -f "$ROOT/docs/acceptance.md" "$DOCS_DIR/acceptance.md"
fi

# 4. Stage desktop entry and icons for Omarchy / Arch Linux (Hyprland / Walker / Freedesktop).
cp -f "$ROOT/internal/ui/brand/kephal-win-256.png" "$ICONS_DIR/kephal-256.png"
cp -f "$ROOT/internal/ui/brand/kephal-mac-512.png" "$ICONS_DIR/kephal-512.png"
cp -f "$ROOT/assets/brand/mark-color-onlight.svg" "$ICONS_DIR/kephal.svg"

cat > "$STAGE_DIR/${PKG_NAME}.desktop" <<DESKTOP
[Desktop Entry]
Name=${DISPLAY_NAME}
Comment=Multi-agent desktop workspace for Codex, Claude Code, AGY, Pi, and DimAgent
Exec=/usr/bin/${BIN_NAME} %U
Icon=${PKG_NAME}
Terminal=false
Type=Application
Categories=Development;IDE;Utility;
StartupNotify=true
StartupWMClass=${WM_CLASS}
DESKTOP

cat > "$WORK_DIR/${PKG_NAME}.install" <<'INSTALLHOOK'
post_install() {
  if command -v update-desktop-database >/dev/null 2>&1; then
    update-desktop-database -q /usr/share/applications 2>/dev/null || true
  fi
  if command -v gtk-update-icon-cache >/dev/null 2>&1; then
    gtk-update-icon-cache -q -t -f /usr/share/icons/hicolor 2>/dev/null || true
  fi
}

post_upgrade() {
  post_install
}

post_remove() {
  post_install
}
INSTALLHOOK

# 5. Generate Arch Linux / Omarchy PKGBUILD and makepkg.conf.
cat > "$WORK_DIR/PKGBUILD" <<PKGBUILD
pkgname='${PKG_NAME}'
pkgver='${ARCH_PKGVER}'
pkgrel='${PKG_REL}'
pkgdesc='Multi-agent desktop workspace for Codex, Claude Code, AGY, Pi, and DimAgent'
arch=('${ARCH_TARGET}')
url='https://github.com/Viking602/Kephal'
license=('MIT')
depends=(
  'gtk4'
  'gtk3'
  'libepoxy'
  'cairo'
  'fontconfig'
  'harfbuzz'
  'nss'
  'nspr'
  'at-spi2-core'
  'libcups'
  'libdrm'
  'expat'
  'libxkbcommon'
  'libxcomposite'
  'libxdamage'
  'libxfixes'
  'libxrandr'
  'mesa'
  'alsa-lib'
  'pango'
  'dbus'
  'glib2'
  'hicolor-icon-theme'
)
optdepends=(
  'libnotify: desktop notification fallback via notify-send'
  'libsecret: system keyring credential storage'
  'gtk4-layer-shell: Wayland layer-shell overlays on Hyprland/Omarchy'
  'vulkan-icd-loader: Vulkan GPU acceleration'
)
install='${PKG_NAME}.install'
options=('!strip' '!debug' '!lto')

package() {
  install -dm755 "\$pkgdir/opt/${PKG_NAME}"
  cp -a "\$startdir/stage/payload/." "\$pkgdir/opt/${PKG_NAME}/"
  chmod 0755 "\$pkgdir/opt/${PKG_NAME}/${BIN_NAME}"

  install -dm755 "\$pkgdir/usr/bin"
  ln -s "/opt/${PKG_NAME}/${BIN_NAME}" "\$pkgdir/usr/bin/${BIN_NAME}"

  install -Dm644 "\$startdir/stage/${PKG_NAME}.desktop" "\$pkgdir/usr/share/applications/${PKG_NAME}.desktop"
  install -Dm644 "\$startdir/stage/icons/kephal-256.png" "\$pkgdir/usr/share/icons/hicolor/256x256/apps/${PKG_NAME}.png"
  install -Dm644 "\$startdir/stage/icons/kephal-512.png" "\$pkgdir/usr/share/icons/hicolor/512x512/apps/${PKG_NAME}.png"
  install -Dm644 "\$startdir/stage/icons/kephal.svg" "\$pkgdir/usr/share/icons/hicolor/scalable/apps/${PKG_NAME}.svg"

  install -Dm644 "\$startdir/stage/LICENSE" "\$pkgdir/usr/share/licenses/${PKG_NAME}/LICENSE"
  install -dm755 "\$pkgdir/usr/share/licenses/${PKG_NAME}/third-party"
  cp -a "\$startdir/stage/licenses/." "\$pkgdir/usr/share/licenses/${PKG_NAME}/third-party/"

  install -dm755 "\$pkgdir/usr/share/doc/${PKG_NAME}"
  cp -a "\$startdir/stage/docs/." "\$pkgdir/usr/share/doc/${PKG_NAME}/"
}
PKGBUILD

cat > "$WORK_DIR/makepkg.conf" <<MKCONF
source /etc/makepkg.conf
CARCH='${ARCH_TARGET}'
PACKAGER='Kephal <https://github.com/Viking602/Kephal>'
PKGEXT='.pkg.tar.zst'
COMPRESSZST=(zstd -c -T0 -15 -)
MKCONF

PKG_FILE="${PKG_NAME}-${ARCH_PKGVER}-${PKG_REL}-${ARCH_TARGET}.pkg.tar.zst"
chmod -R a+rX "$WORK_DIR"

# 6. Build the authentic pacman package using native makepkg (on Omarchy/Arch)
#    or via official archlinux:base-devel Docker container (e.g. GitHub Actions ubuntu-latest).
echo "Packaging ${PKG_FILE}..."
if command -v makepkg >/dev/null 2>&1; then
  if [[ "$(id -u)" -eq 0 ]]; then
    id -u builder >/dev/null 2>&1 || useradd -m -s /bin/bash builder
    chown -R builder:builder "$WORK_DIR"
    su - builder -c "cd '$WORK_DIR' && makepkg --config '$WORK_DIR/makepkg.conf' -f --nodeps --skipchecksums"
  else
    (cd "$WORK_DIR" && makepkg --config "$WORK_DIR/makepkg.conf" -f --nodeps --skipchecksums)
  fi
  if command -v pacman >/dev/null 2>&1; then
    pacman -Qpi "$WORK_DIR/$PKG_FILE"
  fi
elif command -v docker >/dev/null 2>&1; then
  HOST_UID="$(id -u)"
  HOST_GID="$(id -g)"
  cat > "$WORK_DIR/build-in-arch.sh" <<'ARCHBUILD'
#!/usr/bin/env bash
set -euo pipefail

groupadd -g "${HOST_GID}" -o builder
useradd -m -u "${HOST_UID}" -g "${HOST_GID}" -o -s /bin/bash builder
su - builder -c "cd /work && makepkg --config /work/makepkg.conf -f --nodeps --skipchecksums"
pacman -Qpi "/work/${PKG_FILE}"
PKG_FILES="$(pacman -Qpl "/work/${PKG_FILE}")"
echo "--- Package file count: $(printf '%s\n' "$PKG_FILES" | wc -l) ---"
printf '%s\n' "$PKG_FILES" | awk 'NR<=30'
rm -rf /work/pkg /work/src
ARCHBUILD
  chmod 0755 "$WORK_DIR/build-in-arch.sh"
  docker run --rm \
    -e "HOST_UID=${HOST_UID}" \
    -e "HOST_GID=${HOST_GID}" \
    -e "PKG_FILE=${PKG_FILE}" \
    -v "$WORK_DIR:/work" \
    archlinux:base-devel \
    bash /work/build-in-arch.sh
else
  echo "error: makepkg or docker (with archlinux:base-devel) is required to build an Arch/Omarchy .pkg.tar.zst package" >&2
  exit 1
fi

if [[ ! -f "$WORK_DIR/$PKG_FILE" ]]; then
  echo "error: expected Arch package not produced: $WORK_DIR/$PKG_FILE" >&2
  exit 1
fi

mv -f "$WORK_DIR/$PKG_FILE" "$OUT_DIR/$PKG_FILE"
echo "Packaged $OUT_DIR/$PKG_FILE"
ls -lh "$OUT_DIR/$PKG_FILE"
