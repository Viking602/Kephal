#!/usr/bin/env bash
# Offline only. Metal builds embed MSL directly and need no shader translation tools.
# clear, down_horizontal, scroll.frag and zoom_* are hand-written Metal stages.
set -euo pipefail
dir="$(cd "$(dirname "$0")/../gui/src/gpu/shaders" && pwd)"
compiler="${SPIRV_CROSS:-spirv-cross}"
mkdir -p "$dir/metal"
for name in vertex fragment pass_vertex fast_ui.vert fast_ui.frag fast_grad fast_shadow \
            glass glass_fast blur_effect blur_effect_fast theme_wave down blur blit scroll.vert; do
    "$compiler" "$dir/$name.spv" --msl --msl-version 20100 --flip-vert-y \
        | sed -e 's/[[:space:]]*$//' -e '${/^$/d;}' > "$dir/metal/$name.metal"
done
