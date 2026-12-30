#!/usr/bin/env bash
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
APP_VERSION="${KEPHAL_VERSION:-}"
TARGET_ARCH=""
SKIP_BROWSER_BUNDLE="${KEPHAL_SKIP_BROWSER_BUNDLE:-0}"
OUT_DIR=""

while [[ $# -gt 0 ]]; do
  case "$1" in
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
    --skip-browser-bundle)
      SKIP_BROWSER_BUNDLE=1
      shift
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
Usage: packaging/linux/package-linux-nix.sh [options]

Build Kephal with Nix (flake.nix + packaging/nix/kephal.nix) and export a
prebuilt Nix binary-cache archive (.tar.zst) ready for fast Nix/NixOS install.

Options:
  --version <ver>        Semantic version (defaults to $KEPHAL_VERSION, git tag, or 0.2.0)
  --arch <arch>          Target architecture: amd64 (x86_64) or arm64 (aarch64)
  --out-dir <dir>        Output directory (default: dist)
  --skip-browser-bundle  Build kephal-lite (skip bundling Spotify CEF 158 runtime)
USAGE
      exit 0
      ;;
    *)
      echo "error: unexpected argument: $1" >&2
      exit 1
      ;;
  esac
done

case "$(uname -m)" in
  x86_64|amd64)
    HOST_NIX_ARCH="x86_64"
    HOST_NIX_SYSTEM="x86_64-linux"
    ;;
  aarch64|arm64)
    HOST_NIX_ARCH="aarch64"
    HOST_NIX_SYSTEM="aarch64-linux"
    ;;
  *)
    echo "error: unsupported host architecture $(uname -m)" >&2
    exit 1
    ;;
esac

if [[ -z "$TARGET_ARCH" ]]; then
  NIX_ARCH="$HOST_NIX_ARCH"
else
  case "$TARGET_ARCH" in
    amd64|x86_64) NIX_ARCH="x86_64" ;;
    arm64|aarch64) NIX_ARCH="aarch64" ;;
    *)
      echo "error: unsupported target arch: $TARGET_ARCH (use amd64/x86_64 or arm64/aarch64)" >&2
      exit 1
      ;;
  esac
fi

NIX_SYSTEM="${NIX_ARCH}-linux"
if [[ "$NIX_SYSTEM" != "$HOST_NIX_SYSTEM" ]]; then
  echo "error: Nix Linux packaging must run natively on ${NIX_SYSTEM} (current host: ${HOST_NIX_SYSTEM})" >&2
  exit 1
fi

if ! command -v nix >/dev/null 2>&1; then
  echo "error: nix is required to run packaging/linux/package-linux-nix.sh" >&2
  exit 1
fi
if ! command -v zstd >/dev/null 2>&1; then
  echo "error: zstd is required to compress the Nix release archive" >&2
  exit 1
fi

if [[ -z "$APP_VERSION" ]]; then
  APP_VERSION="$(git -C "$ROOT" describe --tags --exact-match 2>/dev/null || true)"
fi
APP_VERSION="${APP_VERSION#v}"
APP_VERSION="${APP_VERSION#V}"
APP_VERSION="${APP_VERSION:-0.2.0}"
RELEASE_TAG="${KEPHAL_RELEASE_TAG:-v${APP_VERSION}}"

if [[ "$SKIP_BROWSER_BUNDLE" == "1" ]]; then
  NIX_ATTR="kephal-lite"
  ARCHIVE_PREFIX="kephal-lite-nix-linux-${NIX_ARCH}"
else
  NIX_ATTR="kephal"
  ARCHIVE_PREFIX="kephal-nix-linux-${NIX_ARCH}"
fi

OUT_DIR="${OUT_DIR:-$ROOT/dist}"
[[ "$OUT_DIR" == /* ]] || OUT_DIR="$PWD/$OUT_DIR"
mkdir -p "$OUT_DIR"

url_encode_path() {
  local LC_ALL=C
  local input="$1" out="" i ch
  for ((i = 0; i < ${#input}; i++)); do
    ch="${input:i:1}"
    case "$ch" in
      [a-zA-Z0-9.~_/-]) out+="$ch" ;;
      *) printf -v ch '%%%02X' "'$ch"; out+="$ch" ;;
    esac
  done
  printf '%s' "$out"
}

ENCODED_ROOT="$(url_encode_path "${ROOT}")"
if [[ -d "$ROOT/.git" ]]; then
  FLAKE_URI="git+file://${ENCODED_ROOT}?shallow=1"
else
  FLAKE_URI="path:${ENCODED_ROOT}"
fi

echo "Building Nix package ${NIX_ATTR} (${APP_VERSION}, ${NIX_SYSTEM})..."
STORE_PATH="$(
  nix build \
    --extra-experimental-features 'nix-command flakes' \
    --no-link \
    --print-out-paths \
    --impure \
    --expr "let flake = builtins.getFlake \"${FLAKE_URI}\"; in flake.packages.\"${NIX_SYSTEM}\".${NIX_ATTR}.override { version = \"${APP_VERSION}\"; }"
)"

if [[ -z "$STORE_PATH" || ! -d "$STORE_PATH" ]]; then
  echo "error: nix build did not produce a valid store path" >&2
  exit 1
fi

echo "Built Nix store path: ${STORE_PATH}"

# Verify expected bundle layout and executables inside the built store path.
for req in \
  "bin/kephal" \
  "bin/kephal-gui" \
  "libexec/kephal/kephal" \
  "libexec/kephal/kephal-gui" \
  "libexec/kephal/libghostty-vt.so" \
  "share/applications/kephal.desktop" \
  "share/icons/hicolor/scalable/apps/kephal.svg" \
  "share/icons/hicolor/256x256/apps/kephal.png" \
  "share/licenses/kephal/LICENSE"; do
  if [[ ! -e "${STORE_PATH}/${req}" ]]; then
    echo "error: missing expected file in Nix package: ${STORE_PATH}/${req}" >&2
    exit 1
  fi
done

if [[ "$NIX_ATTR" == "kephal" ]]; then
  for req in \
    "libexec/kephal/Kephal Browser Engine/kephal-browser-engine" \
    "libexec/kephal/Kephal Browser Engine/libcef.so" \
    "libexec/kephal/Kephal Browser Engine/engine.json"; do
    if [[ ! -e "${STORE_PATH}/${req}" ]]; then
      echo "error: missing expected CEF browser file in Nix package: ${STORE_PATH}/${req}" >&2
      exit 1
    fi
  done
fi

echo "Smoke-checking ${STORE_PATH}/bin/kephal..."
VER_OUT="$("${STORE_PATH}/bin/kephal" version)"
echo "kephal version -> ${VER_OUT}"
if ! grep -Fq "$APP_VERSION" <<<"$VER_OUT"; then
  echo "error: expected version '${APP_VERSION}' in kephal version output: ${VER_OUT}" >&2
  exit 1
fi
"${STORE_PATH}/bin/kephal" --help >/dev/null

if command -v desktop-file-validate >/dev/null 2>&1; then
  desktop-file-validate "${STORE_PATH}/share/applications/kephal.desktop"
fi

WORK_DIR="$(mktemp -d "${TMPDIR:-/tmp}/kephal-nix-pkg.XXXXXX")"
trap 'rm -rf "$WORK_DIR"' EXIT

STAGE_DIR="${WORK_DIR}/${ARCHIVE_PREFIX}"
mkdir -p "${STAGE_DIR}/store"

echo "Exporting self-contained Nix binary cache closure (compression=none before zstd archive)..."
ENCODED_STAGE_STORE="$(url_encode_path "${STAGE_DIR}/store")"
nix copy \
  --extra-experimental-features 'nix-command flakes' \
  --no-check-sigs \
  --to "file://${ENCODED_STAGE_STORE}?compression=none" \
  "$STORE_PATH"

printf '%s\n' "$STORE_PATH" > "${STAGE_DIR}/store-path.txt"
printf '%s\n' "$APP_VERSION" > "${STAGE_DIR}/version.txt"

cat > "${STAGE_DIR}/install-nix.sh" <<'INSTALLSH'
#!/usr/bin/env bash
set -euo pipefail

HERE="$(cd "$(dirname "$0")" && pwd)"
STORE_PATH="$(tr -d '\r\n' < "$HERE/store-path.txt")"

url_encode_path() {
  local LC_ALL=C
  local input="$1" out="" i ch
  for ((i = 0; i < ${#input}; i++)); do
    ch="${input:i:1}"
    case "$ch" in
      [a-zA-Z0-9.~_/-]) out+="$ch" ;;
      *) printf -v ch '%%%02X' "'$ch"; out+="$ch" ;;
    esac
  done
  printf '%s' "$out"
}

STORE_URI="file://$(url_encode_path "${HERE}/store")"

if ! command -v nix >/dev/null 2>&1; then
  echo "error: nix is not installed or not on PATH" >&2
  exit 1
fi

if ! nix --extra-experimental-features 'nix-command flakes' path-info "$STORE_PATH" >/dev/null 2>&1; then
  echo "Importing prebuilt Kephal Nix closure into /nix/store..."
  if ! nix --extra-experimental-features 'nix-command flakes' copy \
    --no-check-sigs \
    --from "$STORE_URI" \
    "$STORE_PATH"; then
    cat >&2 <<EOF

Note: Importing an unsigned local Nix cache into a multi-user /nix/store requires
a trusted Nix user or root privileges. Run:

  sudo nix --extra-experimental-features 'nix-command flakes' copy \\
    --no-check-sigs \\
    --from "${STORE_URI}" \\
    "${STORE_PATH}"
  nix --extra-experimental-features 'nix-command flakes' profile install "${STORE_PATH}"
EOF
    exit 1
  fi
fi

echo "Installing ${STORE_PATH} into your Nix profile..."
nix --extra-experimental-features 'nix-command flakes' profile install "$STORE_PATH"
echo "Done. Launch with: kephal"
INSTALLSH
chmod 0755 "${STAGE_DIR}/install-nix.sh"

cat > "${STAGE_DIR}/README.txt" <<README
Kephal ${APP_VERSION} — Self-Contained Prebuilt Nix Linux Package (${NIX_SYSTEM})
=================================================================================

Quick offline install from this prebuilt Nix closure archive (no compilation required):

  ./install-nix.sh

Or build/run directly via Nix Flakes:

  nix run github:Viking602/Kephal/${RELEASE_TAG}
  nix profile install github:Viking602/Kephal/${RELEASE_TAG}
README

OUT_FILE="${OUT_DIR}/${ARCHIVE_PREFIX}.tar.zst"
echo "Compressing ${OUT_FILE}..."
tar -C "$WORK_DIR" -cf - "$ARCHIVE_PREFIX" | zstd -T0 -15 -f -o "$OUT_FILE"

if [[ ! -s "$OUT_FILE" ]]; then
  echo "error: failed to create ${OUT_FILE}" >&2
  exit 1
fi

ls -lh "$OUT_FILE"
sha256sum "$OUT_FILE"
