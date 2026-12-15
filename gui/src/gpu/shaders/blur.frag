#version 450

layout(push_constant) uniform Pass {
    ivec2 origin;
    ivec2 limit;
    ivec2 shift;
    ivec2 dir;
    int down;
    int radius;
    float sigma;
    int mode;
} p;

layout(set = 0, binding = 0) uniform sampler2D src_tex;
layout(location = 0) out vec4 out_color;

void main() {
    ivec2 pos = ivec2(gl_FragCoord.xy);
    int r = p.radius;

    // Fast path: hardware bilinear tap-pairing + incremental Gaussian recurrence
    // (0 exp() and 0 fdiv inside the per-tap loop, ~2x fewer texture fetches).
    if ((p.mode & 1) == 0 && p.sigma > 0.0) {
        vec2 tex_size = vec2(textureSize(src_tex, 0));
        vec2 inv_size = 1.0 / tex_size;
        vec2 min_uv = vec2(0.5) * inv_size;
        vec2 max_uv = (vec2(p.limit) + vec2(0.5)) * inv_size;
        vec2 center_uv = (vec2(pos) + vec2(0.5)) * inv_size;
        vec2 step_uv = vec2(p.dir) * inv_size;

        vec4 sum = texelFetch(src_tex, clamp(pos, ivec2(0), p.limit), 0);
        float wsum = 1.0;

        float g0 = 1.0;
        float g1 = exp(-0.5 / (p.sigma * p.sigma));
        float g2 = g1 * g1;

        for (int i = 1; i <= r; i += 2) {
            g0 *= g1;
            g1 *= g2;
            float w0 = g0;

            float w1 = 0.0;
            if (i + 1 <= r) {
                g0 *= g1;
                g1 *= g2;
                w1 = g0;
            }

            float wp = w0 + w1;
            float off = float(i) + (w1 / wp);
            vec2 delta = step_uv * off;
            vec4 s_pos = textureLod(src_tex, clamp(center_uv + delta, min_uv, max_uv), 0.0);
            vec4 s_neg = textureLod(src_tex, clamp(center_uv - delta, min_uv, max_uv), 0.0);
            sum += (s_pos + s_neg) * wp;
            wsum += 2.0 * wp;
        }
        out_color = sum * (1.0 / wsum);
        return;
    }

    // Exact fallback for mode != 0 (zero-padded boundaries) or box blur (sigma <= 0).
    vec4 sum = vec4(0.0);
    float wsum = 0.0;
    bool use_gauss = p.sigma > 0.0;
    float g0 = 1.0;
    float g1 = use_gauss ? exp(-0.5 / (p.sigma * p.sigma)) : 1.0;
    float g2 = g1 * g1;

    // Center tap (i == 0)
    wsum = 1.0;
    if ((p.mode & 1) == 0 || (pos.x >= 0 && pos.y >= 0 && pos.x <= p.limit.x && pos.y <= p.limit.y)) {
        sum = texelFetch(src_tex, clamp(pos, ivec2(0), p.limit), 0);
    }

    for (int i = 1; i <= r; i++) {
        float w = 1.0;
        if (use_gauss) {
            g0 *= g1;
            g1 *= g2;
            w = g0;
        }
        wsum += 2.0 * w;
        ivec2 q_pos = pos + p.dir * i;
        if ((p.mode & 1) == 0 || (q_pos.x >= 0 && q_pos.y >= 0 && q_pos.x <= p.limit.x && q_pos.y <= p.limit.y)) {
            sum += texelFetch(src_tex, clamp(q_pos, ivec2(0), p.limit), 0) * w;
        }
        ivec2 q_neg = pos - p.dir * i;
        if ((p.mode & 1) == 0 || (q_neg.x >= 0 && q_neg.y >= 0 && q_neg.x <= p.limit.x && q_neg.y <= p.limit.y)) {
            sum += texelFetch(src_tex, clamp(q_neg, ivec2(0), p.limit), 0) * w;
        }
    }
    out_color = sum * (1.0 / wsum);
}
