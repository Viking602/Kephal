#!/bin/sh
set -eu
root=$(CDPATH='' cd -- "$(dirname -- "$0")/.." && pwd)
cd "$root"
prefix=$(brew --prefix)
export RYN_VULKAN_INCLUDE="${RYN_VULKAN_INCLUDE:-$(brew --prefix vulkan-headers)/include}"
(cd internal/zui && zig build -Doptimize=ReleaseSafe --search-prefix "$prefix")
molten=${KEPHAL_MOLTENVK_LIBRARY:-$(brew --prefix molten-vk)/lib/libMoltenVK.dylib}
test -f "$molten" || { echo "MoltenVK library missing at $molten" >&2; exit 1; }
module=$(go list -m -f '{{.Dir}}' github.com/egoist/mygo)
builddir=$(mktemp -d)
trap 'chmod -R u+w "$builddir"; rm -rf "$builddir"' EXIT
cp -R "$module" "$builddir/mygo"
chmod u+w "$builddir/mygo/ui" "$builddir/mygo/ui/gpu_darwin.go"
chmod u+w "$builddir/mygo/internal/gpu/metal"
# Connect continuation frames to the same per-window display rate as MyGo input.
sed '/h.gpu, h.gpuSince = r, time.Now()/a\
    if z, ok := r.(*zuiRenderer); ok { z.refreshRate = h.conn.Surface.RefreshRate; }
' "$module/ui/window.go" > "$builddir/window.go"
mv -f "$builddir/window.go" "$builddir/mygo/ui/window.go"
cp internal/zui/host/metal_pixels.go.in "$builddir/mygo/internal/gpu/metal/zui_pixels_darwin.go"
cp internal/zui/host/damage.go.in "$builddir/mygo/ui/zui_damage_darwin.go"
cp internal/zui/host/renderer.go.in "$builddir/mygo/ui/zui_renderer_darwin.go"
cp internal/zui/host/scene.go.in "$builddir/mygo/ui/zui_scene_darwin.go"
cp internal/zui/host/gpu_darwin.go.in "$builddir/mygo/ui/gpu_darwin.go"
cp go.mod "$builddir/gui.mod"
cp go.sum "$builddir/gui.sum"
go mod edit -modfile "$builddir/gui.mod" -replace "github.com/egoist/mygo=$builddir/mygo"
mkdir -p bin
go build -modfile "$builddir/gui.mod" -o bin/kephal-zui ./cmd/kephal
cp internal/zui/zig-out/lib/libakivli_zui.dylib "$builddir/libakivli_zui.dylib"
mv -f "$builddir/libakivli_zui.dylib" bin/
cp "$molten" "$builddir/libMoltenVK.dylib"
chmod u+w "$builddir/libMoltenVK.dylib"
# zui opens this install name after the host loads the copy beside the executable.
install_name_tool -id libMoltenVK.dylib "$builddir/libMoltenVK.dylib"
codesign --force --sign - "$builddir/libMoltenVK.dylib"
mv -f "$builddir/libMoltenVK.dylib" bin/
