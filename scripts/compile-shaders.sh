#!/usr/bin/env bash
set -euo pipefail

# Compiles the project's GLSL shaders in gui/src/gpu/shaders/ into SPIR-V 1.3
# Linux uses SPIR-V directly. Windows uses the separately generated DXBC shaders.
GLSLANG="${GLSLANG:-$(command -v glslang || command -v glslangValidator)}"
DIR="$(cd "$(dirname "$0")/../gui/src/gpu/shaders" && pwd)"

"$GLSLANG" -V --target-env vulkan1.1 -O -g0 "$DIR/blit.frag" -o "$DIR/blit.spv"
"$GLSLANG" -V --target-env vulkan1.1 -O -g0 "$DIR/scroll.vert" -o "$DIR/scroll.vert.spv"
"$GLSLANG" -V --target-env vulkan1.1 -O -g0 "$DIR/scroll.frag" -o "$DIR/scroll.frag.spv"
"$GLSLANG" -V --target-env vulkan1.1 -O -g0 "$DIR/down.frag" -o "$DIR/down.spv"
"$GLSLANG" -V --target-env vulkan1.1 -O -g0 "$DIR/blur.frag" -o "$DIR/blur.spv"
"$GLSLANG" -V --target-env vulkan1.1 -O -g0 "$DIR/down.comp" -o "$DIR/down.comp.spv"
"$GLSLANG" -V --target-env vulkan1.1 -O -g0 "$DIR/blur_fused.comp" -o "$DIR/blur_fused.comp.spv"
"$GLSLANG" -V --target-env vulkan1.1 -O -g0 "$DIR/glass_fast.frag" -o "$DIR/glass_fast.spv"
"$GLSLANG" -V --target-env vulkan1.1 -O -g0 "$DIR/blur_effect_fast.frag" -o "$DIR/blur_effect_fast.spv"
"$GLSLANG" -V --target-env vulkan1.1 -O -g0 "$DIR/fast_ui.vert" -o "$DIR/fast_ui.vert.spv"
"$GLSLANG" -V --target-env vulkan1.1 -O -g0 "$DIR/fast_ui.frag" -o "$DIR/fast_ui.frag.spv"
"$GLSLANG" -V --target-env vulkan1.1 -O -g0 "$DIR/fast_grad.frag" -o "$DIR/fast_grad.spv"
"$GLSLANG" -V --target-env vulkan1.1 -O -g0 "$DIR/fast_shadow.frag" -o "$DIR/fast_shadow.spv"
"$GLSLANG" -V --target-env vulkan1.1 -O -g0 "$DIR/liquid_button.frag" -o "$DIR/liquid_button.spv"

echo "Compiled all GPU shaders into $DIR"
