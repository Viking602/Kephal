#version 450

// One or two integer-aligned rectangles taken from the ring texture.
// Match Instance's std430 layout without loading any styling attributes.
struct Instance {
    vec4 rect;
    vec4 unused0[6];
    vec4 uv;
    vec4 unused1[6];
};
layout(std430, set = 0, binding = 0) readonly buffer Instances {
    Instance instances[];
};
layout(push_constant) uniform Globals {
    vec4 viewport;
};
layout(location = 0) out vec2 uv;

void main() {
    vec4 r = instances[gl_InstanceIndex].rect;
    vec4 src = instances[gl_InstanceIndex].uv;
    vec2 corner = vec2(gl_VertexIndex & 1, (gl_VertexIndex >> 1) & 1);
    gl_Position = vec4((r.xy + corner * r.zw) / viewport.xy * 2.0 - 1.0, 0.0, 1.0);
    uv = mix(src.xy, src.zw, corner);
}
