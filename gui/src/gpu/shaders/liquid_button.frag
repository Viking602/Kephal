#version 450

// Atelier Thin Optical Glass button/pill SDF shader (`params[0] == 7`):
// Harmonizes with Kephal's Atelier Floating Island Workbench (`design.md`):
// - Clean vertical top-lit optical gradient (zero muddy grey 3-band depression)
// - Crisp 1px inner top pure-white specular catchlight + subtle cursor-aimed rim shimmer
// - Whisper-thin bottom inner grounding bevel + crisp 1px architectural hairline border
// - Refined hue-preserving press GLOW (`pow(L, 1/(1+g))/L`) and press-point LIGHT
// Single draw call, transform-invariant local SDF, strictly 0 FPS at rest.
struct Instance {
    vec4 rect;        // (x, y, w, h) in physical pixels
    vec4 radii;       // x=corner_r, y=press_x_local, z=press_y_local, w=light_radius_px
    vec4 inner;       // x=dpi_scale, y=press(0..1), z=mode(0=optical_glass, 1=airy_hybrid), w=bottom_bevel|dark
    vec4 color;       // top body RGBA
    vec4 color2;      // rgb=bottom body RGB, a=rim_strength
    vec4 border;      // 1px architectural outer hairline / focus ring RGBA
    vec4 grad;        // rgb=surface_rgb, a=light_mix(0..1)
    vec4 uv;          // xy=light_dir, z=glow_radius_px, w=glow_amount
    vec4 clip;        // analytic clip rect or mask rect
    vec4 clip_radii;  // analytic clip radii or secondary mask rect
    vec4 params;      // x=7, y=light_alpha, z=border_width_px, w=opacity
    vec4 transform0;  // affine row 0, w=transformed
    vec4 transform1;  // affine row 1, w=clip_mode (0=analytic, 1=mask, 2=rect+mask, 3=none)
    vec4 transform2;  // xyz=0 (used by vertex.spv), w=caustic_strength
};

layout(std430, set = 0, binding = 0) readonly buffer Instances {
    Instance instances[];
};
layout(set = 2, binding = 2) uniform sampler2D clip_mask_tex;

layout(location = 0) in vec2 v_local;
layout(location = 1) in vec3 v_pos;
layout(location = 2) in vec2 v_uv;
layout(location = 3) flat in uint v_inst;

layout(location = 0) out vec4 out_color;

float sdRoundRectBox(vec2 p, vec4 rect, vec4 radii) {
    vec2 half_size = rect.zw * 0.5;
    vec2 q = p - rect.xy - half_size;
    float r = (q.x < 0.0) ? ((q.y < 0.0) ? radii.x : radii.w) : ((q.y < 0.0) ? radii.y : radii.z);
    r = min(r, min(half_size.x, half_size.y));
    vec2 a = abs(q) - half_size + vec2(r);
    return length(max(a, vec2(0.0))) + min(max(a.x, a.y), 0.0) - r;
}

float sdRoundRectLocal(vec2 p, vec2 half_size, float r) {
    vec2 a = abs(p) - half_size + vec2(r);
    return length(max(a, vec2(0.0))) + min(max(a.x, a.y), 0.0) - r;
}

void main() {
    Instance inst = instances[v_inst];
    vec2 p_screen = gl_FragCoord.xy;

    // 1. Evaluate active clip in screen pixels.
    float clip_cov = 1.0;
    float cm = inst.transform1.w;
    if (cm < 0.5) {
        clip_cov = clamp(0.5 - sdRoundRectBox(p_screen, inst.clip, abs(inst.clip_radii)), 0.0, 1.0);
    } else if (cm < 1.5) {
        vec2 cuv = (p_screen - inst.clip.xy) / max(inst.clip.zw, vec2(1e-4));
        clip_cov = textureLod(clip_mask_tex, cuv, 0.0).a;
    } else if (cm < 2.5) {
        clip_cov = clamp(0.5 - sdRoundRectBox(p_screen, inst.clip, vec4(0.0)), 0.0, 1.0);
        vec2 cuv = (p_screen - inst.clip_radii.xy) / max(inst.clip_radii.zw, vec2(1e-4));
        clip_cov *= textureLod(clip_mask_tex, cuv, 0.0).a;
    }
    if (clip_cov <= 0.0) {
        out_color = vec4(0.0);
        return;
    }

    // 2. Local rounded-rect SDF in physical pixels (transform-invariant via v_local).
    vec2 half_px = max(inst.rect.zw * 0.5, vec2(1.0));
    vec2 center_px = inst.rect.xy + half_px;
    vec2 lp = v_local - center_px;
    float r_px = clamp(abs(inst.radii.x), 0.0, min(half_px.x, half_px.y));
    float dist_px = sdRoundRectLocal(lp, half_px, r_px);

    // Exact isotropic Euclidean pixel width: uniform 1.0px at every corner angle
    // (eliminates fwidth's 1.414x L1 corner blur/thickening and matches fast_ui/fast_shadow).
    vec2 grad_d = vec2(dFdx(dist_px), dFdy(dist_px));
    float px_step = max(length(grad_d), 0.5);
    float mask = clamp(0.5 - dist_px / px_step, 0.0, 1.0);
    if (mask <= 0.0) {
        out_color = vec4(0.0);
        return;
    }

    float dpi = max(inst.inner.x, 0.5);
    float depth_css = max(-dist_px, 0.0) / dpi;
    float press = clamp(inst.inner.y, 0.0, 1.0);
    bool is_clear = inst.inner.z >= 0.5;
    float uRim = inst.color2.a;
    vec2 lightDir = inst.uv.xy;
    float lightMix = clamp(inst.grad.a, 0.0, 1.0);
    float bw_px = inst.params.z;
    float bw_css = bw_px / dpi;

    // Symmetric central-difference outward SDF unit normal (zero top-left/bottom-right bias).
    float e_px = 0.5;
    float d_xp = sdRoundRectLocal(lp + vec2(e_px, 0.0), half_px, r_px);
    float d_xm = sdRoundRectLocal(lp - vec2(e_px, 0.0), half_px, r_px);
    float d_yp = sdRoundRectLocal(lp + vec2(0.0, e_px), half_px, r_px);
    float d_ym = sdRoundRectLocal(lp - vec2(0.0, e_px), half_px, r_px);
    vec2 g_dir = vec2(d_xp - d_xm, d_yp - d_ym);
    float g_len = length(g_dir);
    vec2 dir = (g_len > 1e-5) ? (g_dir / g_len) : vec2(0.0, -1.0);

    float up = clamp(-dir.y, 0.0, 1.0);
    float down = clamp(dir.y, 0.0, 1.0);
    float top_arc = pow(up, 1.85);
    float facing = pow(clamp(dot(dir, lightDir), 0.0, 1.0), 2.2);

    // 3. Clean vertical top-lit optical gradient.
    float v_t = clamp((lp.y / max(half_px.y, 1.0)) * 0.5 + 0.5, 0.0, 1.0);
    vec3 glass = mix(inst.color.rgb, inst.color2.rgb, v_t);
    float body_alpha = clamp(inst.color.a, 0.0, 1.0);

    // Crisp 1px inner specular catchlight sitting cleanly inside the outer hairline border.
    float inset_start = (bw_css > 0.1) ? bw_css : 0.25;
    float inner_line = smoothstep(inset_start - 0.20, inset_start + 0.25, depth_css)
                     * (1.0 - smoothstep(inset_start + 0.45, inset_start + 1.15, depth_css));

    if (is_clear) {
        // Airy hybrid glass (subtle actions, select/search pills):
        // whisper-light top catchlight + delicate cursor-aimed rim sheen.
        if (uRim > 0.001) {
            float spec_dir = mix(top_arc * 0.65, max(top_arc * 0.60, facing * 1.05), lightMix);
            float spec_amt = clamp(inner_line * spec_dir * uRim, 0.0, 0.72);
            glass = mix(glass, vec3(1.0), spec_amt);
            body_alpha = clamp(body_alpha + spec_amt * 0.25, 0.0, 1.0);

            float top_sheen = max(top_arc * 0.45, facing * lightMix) * max(1.0 - depth_css / 5.5, 0.0) * uRim * 0.075;
            glass = mix(glass, vec3(1.0), clamp(top_sheen, 0.0, 0.10));
        }
    } else {
        // Atelier Optical Glass (primary accent, danger, secondary glass):
        // crisp top specular catchlight, subtle interior gloss, and whisper bottom bevel.
        if (uRim > 0.001) {
            float top_sheen = up * max(1.0 - depth_css / 7.5, 0.0) * uRim * 0.11 * (1.0 - 0.5 * press);
            glass = mix(glass, vec3(1.0), clamp(top_sheen, 0.0, 0.16));

            float spec_dir = mix(top_arc * 0.88, max(top_arc * 0.80, facing * 1.12), lightMix);
            float spec_amt = clamp(inner_line * spec_dir * uRim * (1.0 - 0.45 * press), 0.0, 0.92);
            glass = mix(glass, vec3(1.0), spec_amt);
            body_alpha = clamp(body_alpha + spec_amt * 0.35, 0.0, 1.0);
        }

        // Whisper-thin 1px bottom inner grounding edge (zero interior grey smudge).
        float uInner = inst.inner.w;
        if (uInner > 0.0005) {
            float bot_line = inner_line * pow(down, 1.9);
            glass *= 1.0 - bot_line * uInner;
        }

        // Tactile pressed top-edge micro-recess.
        if (press > 0.005) {
            float press_inset = smoothstep(0.0, 2.6, depth_css) * (1.0 - smoothstep(1.2, 4.0, depth_css)) * up * press;
            glass *= 1.0 - press_inset * 0.055;
        }
    }

    // 4. Press GLOW: headroom-safe hue-preserving luminance lift anchored at press point.
    // A hyperbolic highlight shoulder bounded by channel headroom (`0.94 / peak`) prevents
    // saturated primary/danger fills and bright light-mode glass from clipping RGB or blowing out.
    float glow_amt = inst.uv.w;
    if (glow_amt > 0.001) {
        vec2 g_pos = inst.radii.yz;
        float g_rad = max(inst.uv.z, 1.0);
        vec2 gd = (lp - g_pos) / g_rad;
        float glowHere = glow_amt * exp(-dot(gd, gd));
        if (glowHere > 0.002) {
            float glassL = max(dot(glass, vec3(0.2126, 0.7152, 0.0722)), 1e-4);
            float raw_lift = pow(glassL, 1.0 / (1.0 + glowHere)) / glassL;
            float peak = max(max(glass.r, glass.g), glass.b);
            float max_safe = (peak > 1e-4) ? min(1.26, 0.94 / peak) : 1.0;
            float extra = max(raw_lift - 1.0, 0.0);
            float headroom = max(max_safe - 1.0, 0.0);
            float lift = 1.0 + ((headroom > 1e-4) ? (extra * headroom) / (extra + headroom) : 0.0);
            glass *= lift;
            body_alpha = clamp(body_alpha + min(glowHere * 0.05, 0.08), 0.0, 1.0);
        }
    }

    // 5. Press LIGHT: soft internal glass glint anchored at press point (smooth quadratic falloff
    // with highlight-aware damping to keep white labels and bright surfaces crisp).
    float light_a = inst.params.y;
    if (light_a > 0.001) {
        vec2 l_pos = inst.radii.yz;
        float l_rad = max(inst.radii.w, 1.0);
        float lt = max(1.0 - length(lp - l_pos) / l_rad, 0.0);
        float w_amt = light_a * lt * lt;
        if (w_amt > 0.001) {
            float peak = max(max(glass.r, glass.g), glass.b);
            float damp = mix(1.0, 0.45, smoothstep(0.55, 0.92, peak));
            float mix_w = min(w_amt * damp, 0.14);
            glass = mix(glass, vec3(1.0), mix_w);
            body_alpha = clamp(body_alpha + mix_w * 0.18, 0.0, 1.0);
        }
    }

    // 6. Optional subtle warm bottom bounce on colored primary/danger glass.
    float uCaustic = inst.transform2.w;
    if (uCaustic > 0.0005 && down > 0.01) {
        float bounce_band = smoothstep(0.0, 3.0, depth_css) * (1.0 - smoothstep(1.8, 6.0, depth_css));
        glass += vec3(1.0, 0.96, 0.92) * bounce_band * down * uCaustic;
    }

    // 7. Crisp uniform-width architectural hairline border / focus ring (exact 1px AA,
    // matching fast_ui.frag ring_cov = clamp(cov - inner_cov, 0, 1) with Source-Over).
    glass = clamp(glass, 0.0, 1.0);
    float op = clip_cov * inst.params.w;
    vec4 fill_pm = vec4(glass * body_alpha, body_alpha) * mask;
    if (bw_px > 0.0 && inst.border.a > 0.001) {
        float inner_cov = clamp(0.5 - (dist_px + bw_px) / px_step, 0.0, 1.0);
        float ring_cov = clamp(mask - inner_cov, 0.0, 1.0);
        float ba = ring_cov * inst.border.a;
        vec3 b_rgb = inst.border.rgb;
        if (lightMix > 0.005 && bw_css <= 1.25) {
            b_rgb = mix(b_rgb, vec3(1.0), facing * lightMix * 0.16);
        }
        vec4 ring_pm = vec4(b_rgb * ba, ba);
        out_color = (ring_pm + fill_pm * (1.0 - ring_pm.a)) * op;
    } else {
        out_color = fill_pm * op;
    }
}
