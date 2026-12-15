#version 450

// Ultra-compact 6-location (22-scalar), zero-SSBO-in-fragment vertex shader for
// uniform-radius plain boxes, uniform-width solid borders, grayscale glyphs/icons,
// and merged {2, 4, 16} batches with branchless scalar rounded-rect SDF.
struct Instance {
    vec4 rect;
    vec4 radii;
    vec4 inner;
    vec4 color;
    vec4 color2;
    vec4 border;
    vec4 grad;
    vec4 uv;
    vec4 clip;
    vec4 clip_radii;
    vec4 params;
    vec4 transform0;
    vec4 transform1;
    vec4 transform2;
};

layout(push_constant) uniform Globals {
    vec4 viewport;
};

layout(std430, set = 0, binding = 0) readonly buffer Instances {
    Instance instances[];
};

layout(location = 0) out vec2 v_uv;
layout(location = 1) flat out vec4 v_rect_ch;  // center.xy, half_size.xy
layout(location = 2) flat out vec4 v_clip_ch;  // clip center.xy, half_size.xy
layout(location = 3) flat out vec4 v_color;    // fill rgb, a (straight)
layout(location = 4) flat out vec4 v_extra;    // glyph: (k, c1, c0, 0) | border: border rgba
layout(location = 5) flat out vec4 v_misc;     // x=radius, y=clip_radius(<0 none), z=bw(<0 glyph, 0 box, >0 border), w=opacity

void main() {
    uint id = uint(gl_InstanceIndex);
    vec4 rect = instances[id].rect;
    vec4 radii = instances[id].radii;
    vec4 color = instances[id].color;
    vec4 params = instances[id].params;
    float clip_mode = instances[id].transform1.w;

    bool is_glyph = params.x > 1.5;
    vec4 box = vec4(rect.xy - vec2(1.0), rect.zw + vec2(2.0));
    vec2 corner = vec2(float(gl_VertexIndex & 1), float((gl_VertexIndex >> 1) & 1));
    vec2 pos = box.xy + corner * box.zw;

    gl_Position = vec4(pos / viewport.xy * 2.0 - 1.0, 0.0, 1.0);

    vec2 half_size = rect.zw * 0.5;
    v_rect_ch = vec4(rect.xy + half_size, half_size);
    v_color = color;

    float clip_rad = -1.0;
    if (clip_mode < 0.5) {
        vec4 clip = instances[id].clip;
        vec2 ch = clip.zw * 0.5;
        v_clip_ch = vec4(clip.xy + ch, ch);
        clip_rad = abs(instances[id].clip_radii.x);
    } else {
        v_clip_ch = vec4(0.0);
    }

    if (is_glyph) {
        vec4 uv = instances[id].uv;
        vec2 t = (pos - rect.xy) / max(rect.zw, vec2(1e-6));
        v_uv = uv.xy + t * (uv.zw - uv.xy);
        vec2 cb = instances[id].inner.xy;
        float k = clamp(3.0 - 4.0 * dot(color.rgb, vec3(0.3, 0.59, 0.11)), 0.0, 1.0) * cb.x + cb.y;
        float f = dot(color.rgb, vec3(0.25, 0.5, 0.25));
        float c1 = radii.x * f + radii.y;
        float c0 = radii.z * f + radii.w;
        v_extra = vec4(k, c1, c0, 0.0);
        v_misc = vec4(0.0, clip_rad, -1.0, params.w);
    } else {
        v_uv = vec2(0.0);
        vec4 bcol = instances[id].border;
        float bw = instances[id].uv.x;
        if (bcol.a > 0.0 && bw > 0.0) {
            v_extra = bcol;
            v_misc = vec4(radii.x, clip_rad, bw, params.w);
        } else {
            v_extra = vec4(0.0);
            v_misc = vec4(radii.x, clip_rad, 0.0, params.w);
        }
    }
}
