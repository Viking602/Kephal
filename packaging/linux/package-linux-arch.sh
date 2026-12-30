#!/usr/bin/env bash
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
DEV_MODE=0
SKIP_BROWSER_BUNDLE="${KEPHAL_SKIP_BROWSER_BUNDLE:-0}"
APP_VERSION="${KEPHAL_VERSION:-}"
TARGET_ARCH=""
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
      TARGET_ARCH="${2:-}"
      if [[ -z "$TARGET_ARCH" ]]; then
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
Usage: packaging/linux/package-linux-arch.sh [options]

Build a native Arch Linux / Omarchy pacman package (.pkg.tar.zst) for Kephal.
The payload is the AppDir from packaging/linux/package-linux.sh: the pure-Zig
daemon (kephal), the Vulkan GUI (kephal-gui), and the CEF 158 browser engine.

Options:
  --version <ver>        Semantic version (defaults to $KEPHAL_VERSION, git tag, or 0.2.0)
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

if [[ -z "$TARGET_ARCH" ]]; then
  case "$(uname -m)" in
    x86_64|amd64) TARGET_ARCH="amd64" ;;
    aarch64|arm64) TARGET_ARCH="arm64" ;;
    *)
      echo "error: unsupported host arch $(uname -m); pass --arch amd64 or --arch arm64" >&2
      exit 1
      ;;
  esac
fi

case "$TARGET_ARCH" in
  amd64|x86_64)
    TARGET_ARCH="amd64"
    ARCH_TARGET="x86_64"
    ;;
  arm64|aarch64)
    TARGET_ARCH="arm64"
    ARCH_TARGET="aarch64"
    ;;
  *)
    echo "error: unsupported target arch: $TARGET_ARCH (use amd64 or arm64)" >&2
    exit 1
    ;;
esac

if [[ "$DEV_MODE" -eq 1 ]]; then
  PKG_NAME="kephal-dev"
  BIN_NAME="kephal-dev"
else
  PKG_NAME="kephal"
  # A commit ID is not ordered relative to stable pacman versions.
  if [[ "${KEPHAL_RELEASE_TAG:-}" == nightly-* ]]; then
    PKG_NAME="kephal-nightly"
  fi
  BIN_NAME="kephal"
fi

if [[ -z "$APP_VERSION" ]]; then
  APP_VERSION="$(git -C "$ROOT" describe --tags --exact-match 2>/dev/null || true)"
fi
APP_VERSION="${APP_VERSION#v}"
APP_VERSION="${APP_VERSION#V}"
APP_VERSION="${APP_VERSION:-0.2.0}"
# Arch pkgver forbids hyphens; normalize prerelease tags (e.g. 1.0.0-rc.1 -> 1.0.0_rc.1).
ARCH_PKGVER="${APP_VERSION//-/_}"

OUT_DIR="${OUT_DIR:-$ROOT/dist}"
[[ "$OUT_DIR" == /* ]] || OUT_DIR="$PWD/$OUT_DIR"
mkdir -p "$OUT_DIR"

WORK_DIR="$(mktemp -d "${TMPDIR:-/tmp}/kephal-arch-pkg.XXXXXX")"
cleanup() {
  rm -rf "$WORK_DIR"
}
trap cleanup EXIT

# 1. Build the AppDir (Zig daemon, Zig GUI, browser engine, CEF runtime, desktop
#    entry, icons, licenses, docs) with the shared Linux packaging script.
APPDIR="$WORK_DIR/appdir"
LINUX_ARGS=(--version "$APP_VERSION" --arch "$TARGET_ARCH" --out-dir "$WORK_DIR/linux-dist" --appdir "$APPDIR")
if [[ "$DEV_MODE" -eq 1 ]]; then
  LINUX_ARGS+=(--dev)
fi
if [[ "$SKIP_BROWSER_BUNDLE" == "1" ]]; then
  LINUX_ARGS+=(--skip-browser-bundle)
fi
bash "$ROOT/packaging/linux/package-linux.sh" "${LINUX_ARGS[@]}"
rm -rf "$WORK_DIR/linux-dist"

if [[ ! -x "$APPDIR/usr/bin/$BIN_NAME" || ! -d "$APPDIR/usr/share" ]]; then
  echo "error: AppDir is incomplete: $APPDIR" >&2
  exit 1
fi

# 2. Generate the install hook, PKGBUILD, and makepkg.conf.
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

# The external desktop driver installer invokes curl. Kephal's own requests
# run through shared.HttpClient. kephal-gui links freetype2 and harfbuzz and
# loads libvulkan, libwayland-client, and libxkbcommon at run time. The other
# entries are the CEF 158 runtime libraries.
cat > "$WORK_DIR/PKGBUILD" <<PKGBUILD
pkgname='${PKG_NAME}'
pkgver='${ARCH_PKGVER}'
pkgrel='${PKG_REL}'
pkgdesc='Multi-agent desktop workspace for Codex, Claude Code, AGY, Pi, DimAgent, and OpenCode'
arch=('${ARCH_TARGET}')
url='https://github.com/Viking602/Kephal'
license=('LicenseRef-MITNC-1.0')
if [[ '${PKG_NAME}' == 'kephal-nightly' ]]; then
  provides=('kephal')
  conflicts=('kephal')
fi
depends=(
  'curl'
  'freetype2'
  'harfbuzz'
  'vulkan-icd-loader'
  'wayland'
  'libxkbcommon'
  'gtk3'
  'cairo'
  'fontconfig'
  'nss'
  'nspr'
  'at-spi2-core'
  'libcups'
  'libdrm'
  'expat'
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
  'libnotify: desktop notifications via notify-send'
)
install='${PKG_NAME}.install'
options=('!strip' '!debug' '!lto')

package() {
  install -dm755 "\$pkgdir/opt/${PKG_NAME}"
  cp -a "\$startdir/appdir/usr/bin/." "\$pkgdir/opt/${PKG_NAME}/"
  chmod 0755 "\$pkgdir/opt/${PKG_NAME}/${BIN_NAME}"

  install -dm755 "\$pkgdir/usr/bin"
  ln -s "/opt/${PKG_NAME}/${BIN_NAME}" "\$pkgdir/usr/bin/${BIN_NAME}"

  install -dm755 "\$pkgdir/usr/share"
  cp -a "\$startdir/appdir/usr/share/." "\$pkgdir/usr/share/"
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

# 3. Build the pacman package with native makepkg (on Omarchy/Arch) or in the
#    official archlinux:base-devel Docker container (e.g. GitHub Actions ubuntu-latest).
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
  # The container script is a file, so no command string needs nested quoting.
  # awk reads the whole file list, so pipefail never sees a SIGPIPE exit (141).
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
