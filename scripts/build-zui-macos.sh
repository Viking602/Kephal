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
export ZUI_VULKAN_INCLUDE="${ZUI_VULKAN_INCLUDE:-${RYN_VULKAN_INCLUDE:-$(brew --prefix vulkan-headers)/include}}"
molten=${KEPHAL_MOLTENVK_LIBRARY:-$(brew --prefix molten-vk)/lib/libMoltenVK.dylib}
if [ ! -f "$molten" ]; then
    echo "MoltenVK library missing at $molten" >&2
    exit 1
fi
(
    cd "$root/internal/zui"
    set -- build gui -Doptimize=ReleaseSafe --search-prefix "$prefix"
    if [ -n "${KEPHAL_ZIG_TARGET:-}" ]; then set -- "$@" "-Dtarget=$KEPHAL_ZIG_TARGET"; fi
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
codesign --force --sign - "$destination/libMoltenVK.dylib"
codesign --force --sign - "$destination/kephal-gui"
if [ "$gui_only" = false ]; then
    cd "$root"
    go build -trimpath -o "$destination/kephal" ./cmd/kephal
fi
