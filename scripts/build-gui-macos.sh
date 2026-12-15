#!/bin/sh
set -eu

root=$(CDPATH='' cd -- "$(dirname -- "$0")/.." && pwd)
destination="$root/bin"
gui_only=false
if [ "$#" -ne 0 ]; then
    if [ "$#" -ne 2 ] || [ "$1" != --gui-only ]; then
        echo "Usage: $0 [--gui-only output-directory]" >&2
        exit 2
    fi
    destination=$2
    gui_only=true
fi
mkdir -p "$destination"
destination=$(cd "$destination" && pwd)
prefix=${KEPHAL_FREETYPE_PREFIX:-$(brew --prefix)}
if [ -d "$prefix/lib/pkgconfig" ]; then
    export PKG_CONFIG_PATH="$prefix/lib/pkgconfig${PKG_CONFIG_PATH:+:$PKG_CONFIG_PATH}"
fi
export ZUI_VULKAN_INCLUDE="${ZUI_VULKAN_INCLUDE:-${RYN_VULKAN_INCLUDE:-$(brew --prefix vulkan-headers)/include}}"
molten=${KEPHAL_MOLTENVK_LIBRARY:-$(brew --prefix molten-vk)/lib/libMoltenVK.dylib}
if [ ! -f "$molten" ]; then
    echo "MoltenVK library missing at $molten" >&2
    exit 1
fi

host_arch=$(uname -m)
case "$host_arch" in
    arm64) host_zig_target="aarch64-macos" ;;
    x86_64) host_zig_target="x86_64-macos" ;;
    *) host_zig_target="" ;;
esac

(
    cd "$root/gui"
    if [ "${KEPHAL_GUI_FAST_BUILD:-0}" = "1" ]; then
        set -- build gui -Dfast-build=true --search-prefix "$prefix"
    else
        set -- build gui "-Doptimize=${KEPHAL_OPTIMIZE:-ReleaseFast}" --search-prefix "$prefix"
    fi
    if [ -n "${KEPHAL_ZIG_TARGET:-}" ] && [ "$KEPHAL_ZIG_TARGET" != "$host_zig_target" ]; then
        set -- "$@" "-Dtarget=$KEPHAL_ZIG_TARGET"
    fi
    if [ -n "${KEPHAL_VERSION:-}" ]; then
        ver="${KEPHAL_VERSION#v}"
        ver="${ver#V}"
        set -- "$@" "-Dversion=$ver"
    fi
    "${ZIG:-zig}" "$@"
    cp -f zig-out/bin/kephal-gui "$destination/kephal-gui"
)
cp -f "$molten" "$destination/libMoltenVK.dylib"
chmod u+w "$destination/libMoltenVK.dylib" "$destination/kephal-gui"
install_name_tool -id @executable_path/libMoltenVK.dylib "$destination/libMoltenVK.dylib"
# Homebrew may provide an absolute install name. Resolve the linked loader
# beside the executable in both the developer bin directory and the app bundle.
linked_molten=$(otool -L "$destination/kephal-gui" | awk '$1 ~ /(^|\/)libMoltenVK\.dylib$/ {print $1; exit}')
if [ -n "$linked_molten" ] && [ "$linked_molten" != @executable_path/libMoltenVK.dylib ]; then
    install_name_tool -change "$linked_molten" @executable_path/libMoltenVK.dylib "$destination/kephal-gui"
fi
if [ "${KEPHAL_SKIP_CODESIGN:-0}" != "1" ]; then
    codesign --force --sign - "$destination/libMoltenVK.dylib"
fi
# Bundle non-system dynamic libraries (e.g., Homebrew freetype/harfbuzz and their
# transitive deps) into libs/ with explicit @executable_path/libs/<name> install names
# so Kephal.app is self-contained on any Mac without touching Apple system frameworks.
libs_dir="$destination/libs"
mkdir -p "$libs_dir"
queue_file=$(mktemp "${TMPDIR:-/tmp}/kephal-dylib-queue.XXXXXX")
seen_file=$(mktemp "${TMPDIR:-/tmp}/kephal-dylib-seen.XXXXXX")
trap 'rm -f "$queue_file" "$seen_file"' EXIT
printf '%s\n' "$destination/kephal-gui" > "$queue_file"
while [ -s "$queue_file" ]; do
    current=$(head -n 1 "$queue_file")
    tail -n +2 "$queue_file" > "$queue_file.next" && mv "$queue_file.next" "$queue_file"
    deps=$(otool -L "$current" | tail -n +2 | awk -v pfx="$prefix/" '$1 ~ /^\/(opt\/homebrew|usr\/local)\// || index($1, pfx) == 1 {print $1}' || true)
    for dep in $deps; do
        [ -f "$dep" ] || continue
        base=$(basename "$dep")
        target="$libs_dir/$base"
        if ! grep -Fxq "$base" "$seen_file" 2>/dev/null; then
            printf '%s\n' "$base" >> "$seen_file"
            cp -fL "$dep" "$target"
            chmod u+w "$target"
            install_name_tool -id "@executable_path/libs/$base" "$target"
            printf '%s\n' "$target" >> "$queue_file"
        fi
        install_name_tool -change "$dep" "@executable_path/libs/$base" "$current"
    done
done
if [ "${KEPHAL_SKIP_CODESIGN:-0}" != "1" ]; then
    for bundled in "$libs_dir"/*.dylib; do
        [ -f "$bundled" ] && codesign --force --sign - "$bundled"
    done
fi
# Bundle libghostty-vt.dylib beside kephal-gui: the built-in terminal loads it
# from there. KEPHAL_GHOSTTY_VT_LIB names a local build; else use the pinned
# build (scripts/ghostty-vt.pin) for the target of KEPHAL_ZIG_TARGET or this host.
ghostty_lib="${KEPHAL_GHOSTTY_VT_LIB:-}"
if [ -z "$ghostty_lib" ]; then
    ghostty_lib=$(/bin/sh "$root/scripts/fetch-ghostty-vt.sh")
fi
if [ ! -f "$ghostty_lib" ]; then
    echo "error: libghostty-vt not found at $ghostty_lib" >&2
    exit 1
fi
if [ "$ghostty_lib" != "$destination/libghostty-vt.dylib" ]; then
    cp -f "$ghostty_lib" "$destination/libghostty-vt.dylib"
fi
chmod u+w "$destination/libghostty-vt.dylib"
install_name_tool -id @executable_path/libghostty-vt.dylib "$destination/libghostty-vt.dylib"
if [ "${KEPHAL_SKIP_CODESIGN:-0}" != "1" ]; then
    codesign --force --sign - "$destination/libghostty-vt.dylib"
fi
if [ "${KEPHAL_SKIP_CODESIGN:-0}" != "1" ]; then
    codesign --force --sign - "$destination/kephal-gui"
fi
if [ "$gui_only" = false ]; then
    (
        cd "$root/daemon"
        set -- build "-Doptimize=${KEPHAL_DAEMON_OPTIMIZE:-${KEPHAL_OPTIMIZE:-ReleaseFast}}"
        if [ -n "${KEPHAL_ZIG_TARGET:-}" ] && [ "$KEPHAL_ZIG_TARGET" != "$host_zig_target" ]; then
            set -- "$@" "-Dtarget=$KEPHAL_ZIG_TARGET"
        fi
        if [ -n "${KEPHAL_VERSION:-}" ]; then
            ver="${KEPHAL_VERSION#v}"
            ver="${ver#V}"
            set -- "$@" "-Dversion=$ver"
        fi
        "${ZIG:-zig}" "$@"
        cp -f zig-out/bin/kephal "$destination/kephal"
    )
fi
