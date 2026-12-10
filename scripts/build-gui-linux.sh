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

export ZUI_VULKAN_INCLUDE="${ZUI_VULKAN_INCLUDE:-/usr/include}"
(
    cd "$root/gui"
    set -- build gui -Doptimize=ReleaseSafe
    if [ -n "${KEPHAL_ZIG_TARGET:-}" ]; then
        set -- "$@" "-Dtarget=$KEPHAL_ZIG_TARGET"
    fi
    "${ZIG:-zig}" "$@"
    cp -f zig-out/bin/kephal-gui "$destination/kephal-gui"
)

ghostty_lib="${KEPHAL_GHOSTTY_VT_LIB:-}"
if [ -z "$ghostty_lib" ] && [ -f "$root/bin/libghostty-vt.so" ]; then
    ghostty_lib="$root/bin/libghostty-vt.so"
fi
if [ -n "$ghostty_lib" ] && [ -f "$ghostty_lib" ] && [ "$ghostty_lib" != "$destination/libghostty-vt.so" ]; then
    cp -f "$ghostty_lib" "$destination/libghostty-vt.so"
fi

if [ "$gui_only" = false ]; then
    (
        cd "$root/daemon"
        set -- build -Doptimize=ReleaseFast
        if [ -n "${KEPHAL_ZIG_TARGET:-}" ]; then
            set -- "$@" "-Dtarget=$KEPHAL_ZIG_TARGET"
        fi
        "${ZIG:-zig}" "$@"
        cp -f zig-out/bin/kephal "$destination/kephal"
    )
fi
