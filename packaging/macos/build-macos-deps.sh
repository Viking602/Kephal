#!/usr/bin/env bash
set -euo pipefail

# Build minimal self-contained macOS GUI dependencies (MoltenVK + Vulkan 1.4
# headers, libpng, FreeType, HarfBuzz) for arm64 or amd64 without depending on
# Homebrew bottles (which are no longer published for x86_64 macOS 15+).

TARGET_ARCH=""
PREFIX=""

while [[ $# -gt 0 ]]; do
  case "$1" in
    --arch)
      TARGET_ARCH="${2:-}"
      shift 2
      ;;
    --prefix)
      PREFIX="${2:-}"
      shift 2
      ;;
    *)
      echo "Usage: $0 --arch <arm64|amd64> --prefix <dir>" >&2
      exit 2
      ;;
  esac
done

if [[ -z "$TARGET_ARCH" || -z "$PREFIX" ]]; then
  echo "Usage: $0 --arch <arm64|amd64> --prefix <dir>" >&2
  exit 2
fi

case "$TARGET_ARCH" in
  arm64|aarch64)
    TARGET_ARCH="arm64"
    MACOS_ARCH="arm64"
    ;;
  amd64|x86_64)
    TARGET_ARCH="amd64"
    MACOS_ARCH="x86_64"
    ;;
  *)
    echo "Unsupported macOS arch: $TARGET_ARCH" >&2
    exit 1
    ;;
esac

MOLTENVK_VER="1.4.2"
LIBPNG_VER="1.6.59"
FREETYPE_VER="2.14.1"
FREETYPE_TAG="VER-2-14-1"
HARFBUZZ_VER="15.2.0"
DEPLOY_TARGET="13.0"

STAMP="macos-${TARGET_ARCH}|mvk=${MOLTENVK_VER}|png=${LIBPNG_VER}|ft=${FREETYPE_VER}|hb=${HARFBUZZ_VER}|osx=${DEPLOY_TARGET}|v1"
mkdir -p "$PREFIX"
PREFIX="$(cd "$PREFIX" && pwd)"
STAMP_FILE="${PREFIX}/.kephal-deps-stamp"

if [[ -f "$STAMP_FILE" \
      && "$(cat "$STAMP_FILE" 2>/dev/null || true)" == "$STAMP" \
      && -f "${PREFIX}/lib/libMoltenVK.dylib" \
      && -f "${PREFIX}/lib/libfreetype.dylib" \
      && -f "${PREFIX}/lib/libharfbuzz.dylib" \
      && -f "${PREFIX}/include/vulkan/vulkan_core.h" ]]; then
  echo "Reusing cached macOS (${TARGET_ARCH}) deps at ${PREFIX}"
  exit 0
fi

WORK="$(mktemp -d "${TMPDIR:-/tmp}/kephal-macos-deps.XXXXXX")"
trap 'rm -rf "$WORK"' EXIT

JOBS="$(sysctl -n hw.ncpu 2>/dev/null || echo 4)"
mkdir -p "${PREFIX}/lib" "${PREFIX}/include"

COMMON_CMAKE_FLAGS=(
  -DCMAKE_BUILD_TYPE=Release
  "-DCMAKE_INSTALL_PREFIX=${PREFIX}"
  "-DCMAKE_PREFIX_PATH=${PREFIX}"
  "-DCMAKE_OSX_ARCHITECTURES=${MACOS_ARCH}"
  "-DCMAKE_OSX_DEPLOYMENT_TARGET=${DEPLOY_TARGET}"
  -DCMAKE_MACOSX_RPATH=OFF
  "-DCMAKE_INSTALL_NAME_DIR=${PREFIX}/lib"
)

echo "==> Fetching Khronos MoltenVK ${MOLTENVK_VER} (${MACOS_ARCH}) + Vulkan 1.4 headers..."
curl -fsSL --retry 3 "https://github.com/KhronosGroup/MoltenVK/releases/download/v${MOLTENVK_VER}/MoltenVK-macos.tar" \
  | tar -x -C "$WORK" MoltenVK/MoltenVK/dynamic/dylib/macOS/libMoltenVK.dylib MoltenVK/MoltenVK/include/vulkan MoltenVK/MoltenVK/include/vk_video
lipo -thin "$MACOS_ARCH" \
  "$WORK/MoltenVK/MoltenVK/dynamic/dylib/macOS/libMoltenVK.dylib" \
  -output "${PREFIX}/lib/libMoltenVK.dylib"
chmod 0755 "${PREFIX}/lib/libMoltenVK.dylib"
rm -rf "${PREFIX}/include/vulkan" "${PREFIX}/include/vk_video"
cp -R "$WORK/MoltenVK/MoltenVK/include/vulkan" "${PREFIX}/include/vulkan"
cp -R "$WORK/MoltenVK/MoltenVK/include/vk_video" "${PREFIX}/include/vk_video"
grep -q 'VkPhysicalDeviceSwapchainMaintenance1FeaturesKHR' "${PREFIX}/include/vulkan/vulkan_core.h"

echo "==> Building libpng ${LIBPNG_VER} (${MACOS_ARCH})..."
curl -fsSL --retry 3 "https://github.com/pnggroup/libpng/archive/refs/tags/v${LIBPNG_VER}.tar.gz" \
  | tar -xz -C "$WORK"
cmake -S "$WORK/libpng-${LIBPNG_VER}" -B "$WORK/build-png" \
  "${COMMON_CMAKE_FLAGS[@]}" \
  -DPNG_SHARED=ON \
  -DPNG_STATIC=OFF \
  -DPNG_FRAMEWORK=OFF \
  -DPNG_TESTS=OFF \
  -DPNG_TOOLS=OFF
cmake --build "$WORK/build-png" -j "$JOBS"
cmake --install "$WORK/build-png"

echo "==> Building FreeType ${FREETYPE_VER} (${MACOS_ARCH})..."
curl -fsSL --retry 3 "https://github.com/freetype/freetype/archive/refs/tags/${FREETYPE_TAG}.tar.gz" \
  | tar -xz -C "$WORK"
cmake -S "$WORK/freetype-${FREETYPE_TAG}" -B "$WORK/build-ft" \
  "${COMMON_CMAKE_FLAGS[@]}" \
  -DBUILD_SHARED_LIBS=ON \
  -DFT_DISABLE_HARFBUZZ=ON \
  -DFT_DISABLE_BROTLI=ON \
  -DFT_REQUIRE_ZLIB=ON \
  -DFT_REQUIRE_PNG=ON
cmake --build "$WORK/build-ft" -j "$JOBS"
cmake --install "$WORK/build-ft"

echo "==> Building HarfBuzz ${HARFBUZZ_VER} (${MACOS_ARCH})..."
curl -fsSL --retry 3 "https://github.com/harfbuzz/harfbuzz/releases/download/${HARFBUZZ_VER}/harfbuzz-${HARFBUZZ_VER}.tar.xz" \
  | tar -xJ -C "$WORK"
cmake -S "$WORK/harfbuzz-${HARFBUZZ_VER}" -B "$WORK/build-hb" \
  "${COMMON_CMAKE_FLAGS[@]}" \
  -DBUILD_SHARED_LIBS=ON \
  -DHB_HAVE_FREETYPE=OFF \
  -DHB_HAVE_GLIB=OFF \
  -DHB_HAVE_GOBJECT=OFF \
  -DHB_HAVE_GRAPHITE2=OFF \
  -DHB_HAVE_ICU=OFF \
  -DHB_HAVE_CORETEXT=OFF \
  -DHB_BUILD_SUBSET=OFF \
  -DHB_BUILD_UTILS=OFF \
  -DHB_BUILD_TESTS=OFF
cmake --build "$WORK/build-hb" -j "$JOBS"
cmake --install "$WORK/build-hb"

printf '%s\n' "$STAMP" > "$STAMP_FILE"
echo "Built macOS (${TARGET_ARCH}) deps into ${PREFIX}"
ls -lh "${PREFIX}/lib"/*.dylib
