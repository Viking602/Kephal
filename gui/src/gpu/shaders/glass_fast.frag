#version 450

// Ultra-lean hardware-bilinear Liquid Glass shader (replaces 4-tap software texelFetch
// and strips dead kTransformed / kContinuous branches for standard non-transformed lenses).
struct Instance {
    vec4 rect;
    vec4 radii;
    vec4 inner;      // bezel, refract, rim_strength, rim_width
    vec4 color;      // tint rgba
    vec4 color2;     // tone: low, high, curve, sat
    vec4 border;     // light_dir.xy, ...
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

vec2 glassNormal(vec2 p, vec4 rect, vec4 radii) {
    vec2 half_size = rect.zw * 0.5;
    vec2 q = p - rect.xy - half_size;
    float r = (q.x < 0.0) ? ((q.y < 0.0) ? radii.x : radii.w) : ((q.y < 0.0) ? radii.y : radii.z);
    float r_exp = min(r * 1.5, min(half_size.x, half_size.y));
    vec2 a = abs(q) - (half_size - vec2(r_exp));
    if (a.x > 0.0 && a.y > 0.0) {
        vec2 m = max(a, vec2(0.0));
        vec2 g = sign(q) * m;
        float len = sqrt(g.x * g.x + g.y * g.y);
        return g / len;
    }
    if (a.x > a.y) {
        return vec2(sign(q.x), 0.0);
    }
    return vec2(0.0, sign(q.y));
}

float snellLens(float t, float bezel) {
    if (bezel <= 0.0 || t >= bezel) return 0.0;
    float u = 1.0 - max(t, 0.0) / bezel;
    float u2 = u * u;
    float v = 1.0 - u2 * u2;
    float a = sqrt(v * sqrt(v));
    float b = u2 * u;
    float n = sqrt(a * a + b * b);
    float s = b / n;
    float c = a / n;
    float st = s / 1.5;
    float ct = sqrt(1.0 - st * st);
    return (s * ct - c * st) / (c * ct + s * st) / 1.118034;
}

vec3 glassTone(vec3 c, vec4 tone) {
    float l = c.r * 0.2126 + c.g * 0.7152 + c.b * 0.0722;
    float inv = max(1.0 - l, 0.0);
    float pw = (tone.z == 2.0) ? (inv * inv) : ((tone.z == 1.0) ? inv : pow(inv, tone.z));
    float t = tone.x + (tone.y - tone.x) * (1.0 - pw);
    float k = (tone.y - tone.x) * tone.w;
    return clamp(vec3(t) + (c - vec3(l)) * k, vec3(0.0), vec3(1.0));
}

void main() {
    Instance inst = instances[v_inst];
    vec2 p = gl_FragCoord.xy;
    vec4 radii = abs(inst.radii);

    float d = sdRoundRect(p, inst.rect, radii);
    float cov = clamp(0.5 - d, 0.0, 1.0);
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
    float final_a = cov * clip_cov * inst.params.w;
    if (final_a <= 0.0) {
        out_color = vec4(0.0);
        return;
    }

    float t = max(-d, 0.0);
    float bezel = inst.inner.x;
    float refract_k = inst.inner.y;
    float rim_strength = inst.inner.z;
    float rim_width = inst.inner.w;

    vec2 sample_pos = p;
    vec2 n = vec2(0.0);
    if (t < bezel || (rim_strength > 0.0 && t < 3.0 * rim_width)) {
        n = glassNormal(p, inst.rect, radii);
        if (t < bezel) {
            sample_pos = p - n * (refract_k * snellLens(t, bezel));
        }
    }

    // 1 hardware bilinear fetch instead of 4 software texelFetch calls.
    vec2 inv_tex = 1.0 / vec2(textureSize(backdrop_tex, 0));
    vec2 bcoord = (sample_pos - inst.uv.xy) / inst.params.z;
    vec2 clamped = clamp(bcoord, vec2(0.5), inst.uv.zw - vec2(0.5));
    vec3 rgb = textureLod(backdrop_tex, clamped * inv_tex, 0.0).rgb;

    rgb = glassTone(rgb, inst.color2);
    rgb = rgb + (inst.color.rgb - rgb) * inst.color.a;

    if (rim_strength > 0.0 && t < 3.0 * rim_width) {
        float u = t / rim_width;
        float rw = rim_strength * exp(-u * u);
        float light = abs(n.x * inst.border.x + n.y * inst.border.y);
        rgb = rgb + (vec3(light) - rgb) * rw;
    }

    out_color = vec4(rgb * final_a, final_a);
}
