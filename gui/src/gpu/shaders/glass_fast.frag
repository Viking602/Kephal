#version 450

// Ultra-lean hardware-bilinear Liquid Glass shader (replaces 4-tap software texelFetch
// and strips dead kTransformed / kContinuous branches for standard non-transformed lenses).
struct Instance {
    vec4 rect;
    vec4 radii;
    vec4 inner;      // bezel, refract, rim_strength, rim_width
    vec4 color;      // tint rgba
    vec4 color2;     // tone: low, high, curve, sat
    vec4 border;     // xy=light_dir, z=crystal_dome (>0.5), w=chromatic_dispersion
    vec4 grad;       // pixels per point, filtered edge mix, unused zw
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
#ifdef KEPHAL_GLASS_TRANSFORMED
    // Negative radii select continuous corners. Match contDist in ca_raster
    // for both the lens and its analytic clip, including tight capsules.
    if (r < 0.0) {
        r = -r;
        vec2 uv = half_size - abs(q);
        float d = -min(uv.x, uv.y);
        float e = 1.528665 * r;
        if (max(uv.x, uv.y) >= e) return d;
        vec2 k = clamp((vec2(1.528665) - half_size / r) / 0.528665, 0.0, 1.0);
        float eff = mix(e, r, max(k.x, k.y));
        vec2 a = max(vec2(0.0), 1.0 - uv / e);
        float l = length(a);
        float rho = min(a.x, a.y) / max(max(a.x, a.y), 1e-6);
        float poly = (((-0.926054 * rho + 3.15601) * rho - 3.64122) * rho + 1.26803) * rho + 0.268531;
        float f1 = (l + 1.0) - 1.0 / (1.0 - rho * rho * min(l, 1.0) * poly);
        float f2 = length(max(vec2(0.0), a * 1.528665 - 0.528665)) * 0.654166 + 0.345834;
        float w = clamp(a.y > a.x ? rho - 0.5 : 1.5 - rho, 0.0, 1.0);
        return max(d, min(eff + d, 0.0) + e * (mix(f1, f2, mix(k.x, k.y, w)) - 1.0));
    }
#endif
    vec2 a = abs(q) - half_size + vec2(r);
    return length(max(a, vec2(0.0))) + min(max(a.x, a.y), 0.0) - r;
}

vec2 glassNormal(vec2 p, vec4 rect, vec4 radii) {
    vec2 half_size = rect.zw * 0.5;
    vec2 q = p - rect.xy - half_size;
    float r = (q.x < 0.0) ? ((q.y < 0.0) ? radii.x : radii.w) : ((q.y < 0.0) ? radii.y : radii.z);
    float r_exp = min(abs(r), min(half_size.x, half_size.y));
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

float domeLens(float t, float bezel) {
    if (bezel <= 0.0 || t >= bezel) return 0.0;
    float x = clamp(t / bezel, 0.0, 1.0);
    return 1.0 - sqrt(x * (2.0 - x));
}

vec3 sampleBackdrop(vec2 pos, vec2 uv_origin, vec2 uv_size, float down, vec2 inv_tex) {
#ifdef KEPHAL_GLASS_TRANSFORMED
    // Refraction is measured on the lens. Project each displaced position
    // back into the screen-space backdrop, including perspective division.
    Instance i = instances[v_inst];
    vec3 q = vec3(pos, 1.0);
    float w = dot(vec3(i.transform2.xy, 1.0 - 2.0 * i.transform2.z), q);
    pos = vec2(dot(i.transform0.xyz, q), dot(i.transform1.xyz, q)) / max(w, 1e-6);
#endif
    vec2 bcoord = (pos - uv_origin) / down;
    vec2 clamped = clamp(bcoord, vec2(0.5), uv_size - vec2(0.5));
    return textureLod(backdrop_tex, clamped * inv_tex, 0.0).rgb;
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
    vec4 radii = inst.radii;

#ifdef KEPHAL_GLASS_TRANSFORMED
    float d = sdRoundRect(v_local, inst.rect, radii);
    float pixel = max(length(vec2(dFdx(d), dFdy(d))), 1e-4);
    float cov = clamp(0.5 - d / pixel, 0.0, 1.0);
#else
    float d = sdRoundRect(p, inst.rect, radii);
    float cov = clamp(0.5 - d, 0.0, 1.0);
#endif
    if (cov <= 0.0) {
        out_color = vec4(0.0);
        return;
    }

    float clip_cov = 1.0;
    float clip_mode = inst.transform1.w;
    if (clip_mode < 0.5) {
        clip_cov = clamp(0.5 - sdRoundRect(p, inst.clip, inst.clip_radii), 0.0, 1.0);
    } else if (clip_mode < 1.5) {
        vec2 cuv = (p - inst.clip.xy) / inst.clip.zw;
        clip_cov = textureLod(clip_mask_tex, cuv, 0.0).a;
    } else if (clip_mode < 2.5) {
        clip_cov = clamp(0.5 - sdRoundRect(p, inst.clip, vec4(0.0)), 0.0, 1.0);
        vec2 cuv = (p - inst.clip_radii.xy) / max(inst.clip_radii.zw, vec2(1e-4));
        clip_cov *= textureLod(clip_mask_tex, cuv, 0.0).a;
    }
    float final_a = cov * clip_cov * inst.params.w;
    if (final_a <= 0.0) {
        out_color = vec4(0.0);
        return;
    }

#ifdef KEPHAL_GLASS_TRANSFORMED
    // Clipping above stays in screen coordinates.
    p = v_local;
#endif
    float t = max(-d, 0.0);
    float bezel = inst.inner.x;
    float refract_k = inst.inner.y;
    float rim_strength = inst.inner.z;
    float rim_width = inst.inner.w;
    float crystal = inst.border.z;
    float disp_k = inst.border.w;

    vec2 inv_tex = 1.0 / vec2(textureSize(backdrop_tex, 0));
    vec2 n = vec2(0.0);
    bool in_refract = (t < bezel && bezel > 0.0 && refract_k > 0.0);
    bool in_rim = (rim_strength > 0.0 && rim_width > 0.0 && t < 3.0 * rim_width);
    if (in_refract || in_rim) {
        n = glassNormal(p, inst.rect, radii);
    }

    vec3 raw_rgb;
    float edge_prof = 0.0;
    if (in_refract) {
        edge_prof = (crystal > 0.5) ? domeLens(t, bezel) : snellLens(t, bezel);
        float base_disp = refract_k * edge_prof;
        // The calibrated spread is confined to the outer half of the dome.
        // Full frost sets it to zero and needs only one filtered sample.
        float delta = disp_k > 0.0 ? refract_k * disp_k * domeLens(t, 0.5 * bezel) : 0.0;
        if (delta > 0.0001) {
            vec3 c0 = sampleBackdrop(p - n * (base_disp + delta),       inst.uv.xy, inst.uv.zw, inst.params.z, inv_tex);
            vec3 c1 = sampleBackdrop(p - n * (base_disp + 0.5 * delta), inst.uv.xy, inst.uv.zw, inst.params.z, inv_tex);
            vec3 c2 = sampleBackdrop(p - n * base_disp,                 inst.uv.xy, inst.uv.zw, inst.params.z, inv_tex);
            vec3 c3 = sampleBackdrop(p - n * (base_disp - 0.5 * delta), inst.uv.xy, inst.uv.zw, inst.params.z, inv_tex);
            vec3 c4 = sampleBackdrop(p - n * (base_disp - delta),       inst.uv.xy, inst.uv.zw, inst.params.z, inv_tex);
            raw_rgb = vec3(
                0.55 * c0.r + 0.45 * c1.r,
                0.25 * c1.g + 0.50 * c2.g + 0.25 * c3.g,
                0.45 * c3.b + 0.55 * c4.b
            );
        } else {
            raw_rgb = sampleBackdrop(p - n * base_disp, inst.uv.xy, inst.uv.zw, inst.params.z, inv_tex);
        }
    } else {
        // 1 hardware bilinear fetch for the planar interior.
        raw_rgb = sampleBackdrop(p, inst.uv.xy, inst.uv.zw, inst.params.z, inv_tex);
    }

    vec3 toned = glassTone(raw_rgb, inst.color2);
    vec3 rgb = toned + (inst.color.rgb - toned) * inst.color.a;

    // The face and the bevel sample the same prefiltered backdrop.
    if (edge_prof > 0.001) rgb = mix(rgb, raw_rgb, inst.grad.y * edge_prof);

    if (in_rim) {
        float u = t / rim_width;
        float rw = rim_strength * exp(-u * u);
        if (crystal > 0.5) {
            float ndl = abs(n.x * inst.border.x + n.y * inst.border.y);
            float spec = 0.54 + 0.46 * pow(ndl, 1.25);
            rgb = rgb + (vec3(1.0) - rgb) * (rw * spec);
        } else {
            float light = abs(n.x * inst.border.x + n.y * inst.border.y);
            rgb = rgb + (vec3(light) - rgb) * rw;
        }
    }

    out_color = vec4(rgb * final_a, final_a);
}
