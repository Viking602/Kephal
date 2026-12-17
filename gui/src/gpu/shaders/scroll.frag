#version 450

layout(constant_id = 0) const bool compose = false;
layout(set = 0, binding = 3) uniform sampler2D frozen;
layout(set = 2, binding = 0) uniform sampler2D rows;
layout(location = 0) in vec2 uv;
layout(location = 0) out vec4 out_color;

void main() {
    // Already premultiplied, clipped and snapped to the device pixel grid.
    // Avoid interpolation across the wrap seam.
    vec4 row = texelFetch(rows, ivec2(uv * vec2(textureSize(rows, 0))), 0);
    // When this is the first layer, restore and blend in a single write.
    if (compose && row.a < 1.0)
        row += (1.0 - row.a) * texelFetch(frozen, ivec2(gl_FragCoord.xy), 0);
    out_color = row;
}
