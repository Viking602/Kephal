#!/usr/bin/env bash
set -euo pipefail

# Compiles the project's GLSL shaders in gui/src/gpu/shaders/ into SPIR-V 1.3
# Linux uses SPIR-V directly. Windows uses the separately generated DXBC shaders.
GLSLANG="${GLSLANG:-$(command -v glslang || command -v glslangValidator)}"
DIR="$(cd "$(dirname "$0")/../gui/src/gpu/shaders" && pwd)"

# Some packaged glslang versions only support -Os and -Od. Run the
# performance passes via SPIRV-Tools when the frontend has no -O.
optimize=(-O)
if ! "$GLSLANG" --help | grep -E '^[[:space:]]+-O[[:space:]]' >/dev/null; then
  optimize=()
fi
compile_spirv() {
  local src="$DIR/$1" out="$DIR/$2"
  shift 2
  "$GLSLANG" -V --target-env vulkan1.1 ${optimize[@]+"${optimize[@]}"} -g0 "$@" "$src" -o "$out"
  if [[ ${#optimize[@]} -eq 0 ]]; then
    "${SPIRV_OPT:-spirv-opt}" --target-env=vulkan1.1 -O "$out" -o "$out"
  fi
}

compile_spirv blit.frag blit.spv
compile_spirv scroll.vert scroll.vert.spv
compile_spirv scroll.frag scroll.frag.spv
compile_spirv down.frag down.spv
compile_spirv blur.frag blur.spv
compile_spirv down.comp down.comp.spv
compile_spirv blur_fused.comp blur_fused.comp.spv
compile_spirv glass_fast.frag glass_fast.spv
# Projected lenses and continuous corners use the same variant on Vulkan and D3D11.
compile_spirv glass_fast.frag glass_transformed.spv -DKEPHAL_GLASS_TRANSFORMED
compile_spirv blur_effect_fast.frag blur_effect_fast.spv
compile_spirv fast_ui.vert fast_ui.vert.spv
compile_spirv fast_ui.frag fast_ui.frag.spv
compile_spirv fast_grad.frag fast_grad.spv
compile_spirv fast_shadow.frag fast_shadow.spv
compile_spirv liquid_button.frag liquid_button.spv

echo "Compiled all GPU shaders into $DIR"
