#version 450

// Ultra-lean hardware-bilinear Backdrop Blur / ScrollEdge shader (1 hardware textureLod
// instead of 4 software texelFetch calls, zero dead kTransformed/kContinuous loops).
struct Instance {
    vec4 rect;
    vec4 radii;
    vec4 inner;      // p0: axis (x0, y0, x1, y1)
    vec4 color;      // p1: edge ramp (start_val, end_val, ramp_lo, ramp_hi)
    vec4 color2;     // p2: (sat_delta, brightness, tint_a, ...)
    vec4 border;     // p3: tint_rgb
    vec4 grad;
    vec4 uv;         // backdrop origin.xy, size.zw
    vec4 clip;
    vec4 clip_radii;
    vec4 params;     // [0]=6, [1]=mask_mode, [2]=down, [3]=opacity
    vec4 transform0;
    vec4 transform1; // [3]=clip_mode (0=analytic, 1=mask, 3=none)
    vec4 transform2;
};

layout(std430, set = 0, binding = 0) readonly buffer Instances {
    Instance instances[];
};
layout(set = 0, binding = 3) uniform sampler2D backdrop_tex;
layout(set = 2, binding = 2) uniform sampler2D clip_mask_tex;

layout(location = 0) in vec2 v_local;
layout(location = 1) in vec2 v_pos;
layout(location = 2) in vec2 v_uv;
layout(location = 3) flat in uint v_inst;

layout(location = 0) out vec4 out_color;

float sdRoundRect(vec2 p, vec4 rect, vec4 radii) {
    vec2 half_size = rect.zw * 0.5;
    vec2 q = p - rect.xy - half_size;
    float r = (q.x < 0.0) ? ((q.y < 0.0) ? radii.x : radii.w) : ((q.y < 0.0) ? radii.y : radii.z);
    vec2 a = abs(q) - half_size + vec2(r);
    return length(max(a, vec2(0.0))) + min(max(a.x, a.y), 0.0) - r;
}

void main() {
    Instance inst = instances[v_inst];
    vec2 p = gl_FragCoord.xy;
    vec4 radii = abs(inst.radii);

    float cov = clamp(0.5 - sdRoundRect(p, inst.rect, radii), 0.0, 1.0);
    if (cov <= 0.0) {
        out_color = vec4(0.0);
        return;
    }

    float clip_cov = 1.0;
    float clip_mode = inst.transform1.w;
    if (clip_mode < 0.5) {
        clip_cov = clamp(0.5 - sdRoundRect(p, inst.clip, abs(inst.clip_radii)), 0.0, 1.0);
    } else if (clip_mode < 1.5) {
        vec2 cuv = (p - inst.clip.xy) / inst.clip.zw;
        clip_cov = textureLod(clip_mask_tex, cuv, 0.0).a;
    }

    vec2 axis = inst.inner.zw - inst.inner.xy;
    float len2 = axis.x * axis.x + axis.y * axis.y;
    float frac = 1.0;
    if (len2 > 0.0) {
        float proj = ((p.x - inst.inner.x) * axis.x + (p.y - inst.inner.y) * axis.y) / max(len2, 0.0001);
        frac = clamp(proj, 0.0, 1.0);
    }
    float edge_val = inst.color.x * (1.0 - frac) + inst.color.y * frac;
    float strength = clamp((edge_val - inst.color.z) / (inst.color.w - inst.color.z), 0.0, 1.0);
    float final_a = cov * clip_cov * inst.params.w * strength;
    if (final_a <= 0.0) {
        out_color = vec4(0.0);
        return;
    }

    // 1 hardware bilinear fetch instead of 4 software texelFetch calls.
    vec2 inv_tex = 1.0 / vec2(textureSize(backdrop_tex, 0));
    vec2 bcoord = (p - inst.uv.xy) / inst.params.z;
    vec2 clamped = clamp(bcoord, vec2(0.5), inst.uv.zw - vec2(0.5));
    vec4 c = textureLod(backdrop_tex, clamped * inv_tex, 0.0);

    float l = c.r * 0.2126 + c.g * 0.7152 + c.b * 0.0722;
    vec3 rgb = vec3(l) + (c.rgb - vec3(l)) * (1.0 + inst.color2.x) + vec3(inst.color2.y * c.a);
    c.rgb = clamp(rgb, vec3(0.0), vec3(c.a));
    c = c + (vec4(inst.border.rgb, 1.0) - c) * inst.color2.z;
    out_color = c * final_a;
}
