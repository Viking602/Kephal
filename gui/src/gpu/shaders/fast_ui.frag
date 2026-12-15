#version 450

// Ultra-compact 6-location, branchless-SDF, zero-SSBO-in-fragment shader.
layout(set = 0, binding = 1) uniform sampler2D mask_atlas;

layout(location = 0) in vec2 v_uv;
layout(location = 1) flat in vec4 v_rect_ch;
layout(location = 2) flat in vec4 v_clip_ch;
layout(location = 3) flat in vec4 v_color;
layout(location = 4) flat in vec4 v_extra;
layout(location = 5) flat in vec4 v_misc;

layout(location = 0) out vec4 out_color;

float rectCov(vec2 p, vec4 ch, float r) {
    if (r <= 0.0) {
        vec2 lo = ch.xy - ch.zw;
        vec2 hi = ch.xy + ch.zw;
        vec2 c = clamp(min(hi, p + vec2(0.5)) - max(lo, p - vec2(0.5)), vec2(0.0), vec2(1.0));
        return c.x * c.y;
    }
    vec2 a = abs(p - ch.xy) - ch.zw + vec2(r);
    return clamp(0.5 - (length(max(a, vec2(0.0))) + min(max(a.x, a.y), 0.0) - r), 0.0, 1.0);
}

void main() {
    vec2 p = gl_FragCoord.xy;
    float cov = rectCov(p, v_rect_ch, v_misc.x);
    float scale = v_misc.w;
    if (v_misc.y >= 0.0) {
        scale *= rectCov(p, v_clip_ch, v_misc.y);
    }

    if (v_misc.z < 0.0) {
        // Grayscale glyph / icon mask
        float a = textureLod(mask_atlas, v_uv, 0.0).r;
        a = a * (v_extra.x + 1.0) / (v_extra.x * a + 1.0);
        float c = clamp(a + a * (1.0 - a) * (v_extra.y * a + v_extra.z), 0.0, 1.0);
        float alpha = v_color.a * cov * c * scale;
        out_color = vec4(v_color.rgb * alpha, alpha);
    } else if (v_misc.z > 0.0) {
        // Uniform-width solid rounded border (+ optional fill)
        float bw = v_misc.z;
        vec2 in_half = v_rect_ch.zw - vec2(bw);
        float inner_cov = (in_half.x > 0.0 && in_half.y > 0.0)
            ? rectCov(p, vec4(v_rect_ch.xy, in_half), max(0.0, v_misc.x - bw))
            : 0.0;
        float ring_cov = clamp(cov - inner_cov, 0.0, 1.0);
        vec4 fill_pm = vec4(v_color.rgb * v_color.a, v_color.a) * cov;
        vec4 ring_pm = vec4(v_extra.rgb * v_extra.a, v_extra.a) * ring_cov;
        out_color = (ring_pm + fill_pm * (1.0 - ring_pm.a)) * scale;
    } else {
        // Plain solid rounded / sharp box
        float alpha = v_color.a * cov * scale;
        out_color = vec4(v_color.rgb * alpha, alpha);
    }
}
