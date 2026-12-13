#version 450

// Ultra-lean -O analytical Gaussian rounded-box shadow shader (outer + inset shadows),
// replacing the 80KB unoptimized uber-shader with a zero-call, unrolled 4-tap quadrature.
struct Instance {
    vec4 rect;
    vec4 radii;
    vec4 inner;
    vec4 color;
    vec4 color2;
    vec4 border;
    vec4 grad;
    vec4 uv;         // cutout rect
    vec4 clip;
    vec4 clip_radii;
    vec4 params;     // [0]=1, [1]=inset(0|1), [2]=sigma, [3]=opacity
    vec4 transform0;
    vec4 transform1; // [3]=clip_mode (0=analytic, 3=none)
    vec4 transform2;
};

layout(std430, set = 0, binding = 0) readonly buffer Instances {
    Instance instances[];
};

layout(location = 0) in vec2 v_local;
layout(location = 1) in vec2 v_pos;
layout(location = 2) in vec2 v_uv;
layout(location = 3) flat in uint v_inst;

layout(location = 0) out vec4 out_color;

float rectCov(vec2 p, vec4 rect, float r) {
    if (r <= 0.0) {
        vec2 c = clamp(min(rect.xy + rect.zw, p + vec2(0.5)) - max(rect.xy, p - vec2(0.5)), vec2(0.0), vec2(1.0));
        return c.x * c.y;
    }
    vec2 half_size = rect.zw * 0.5;
    vec2 a = abs(p - rect.xy - half_size) - half_size + vec2(r);
    return clamp(0.5 - (length(max(a, vec2(0.0))) + min(max(a.x, a.y), 0.0) - r), 0.0, 1.0);
}

vec2 erf2(vec2 x) {
    vec2 s = sign(x);
    vec2 a = abs(x);
    vec2 t = 1.0 + (0.278393 + (0.230389 + 0.078108 * a * a) * a) * a;
    vec2 t2 = t * t;
    return s - s / (t2 * t2);
}

void main() {
    uint id = v_inst;
    vec4 rect = instances[id].rect;
    float r = abs(instances[id].radii.x);
    vec4 color = instances[id].color;
    vec4 cutout = instances[id].uv;
    vec4 params = instances[id].params;
    float clip_mode = instances[id].transform1.w;

    vec2 p = gl_FragCoord.xy;
    float scale = params.w;
    if (clip_mode < 0.5) {
        vec4 clip = instances[id].clip;
        float cr = abs(instances[id].clip_radii.x);
        scale *= rectCov(p, clip, cr);
        if (scale <= 0.0) {
            out_color = vec4(0.0);
            return;
        }
    }

    bool inset = params.y > 0.5;
    float mask = 1.0;
    if (cutout.z > 0.0 && cutout.w > 0.0) {
        float cr = abs(instances[id].inner.x);
        float ccov = rectCov(p, cutout, cr);
        mask = inset ? ccov : (1.0 - ccov);
        if (mask <= 0.0) {
            out_color = vec4(0.0);
            return;
        }
    }

    float sigma = params.z;
    float cov;
    if (sigma <= 0.0001) {
        cov = rectCov(p, rect, r);
    } else {
        vec2 half_size = rect.zw * 0.5;
        vec2 q = p - (rect.xy + half_size);
        float low = clamp(-3.0 * sigma, q.y - half_size.y, q.y + half_size.y);
        float high = clamp(3.0 * sigma, q.y - half_size.y, q.y + half_size.y);
        float step_y = (high - low) * 0.25;
        float y = low + step_y * 0.5;
        float inv_sqrt2_s = 0.70710678 / sigma;
        float inv_2s2 = -0.5 / (sigma * sigma);
        float inv_sqrt2pi_s = 1.0 / (2.50662827 * sigma);
        float r2 = r * r;
        float sum = 0.0;

        for (int i = 0; i < 4; i++) {
            float dy = q.y - y;
            float dy_corner = min(half_size.y - r - abs(dy), 0.0);
            float w = half_size.x - r + sqrt(max(0.0, r2 - dy_corner * dy_corner));
            vec2 e = 0.5 + 0.5 * erf2((vec2(q.x) + vec2(-w, w)) * inv_sqrt2_s);
            float g = exp(y * y * inv_2s2) * inv_sqrt2pi_s;
            sum += (e.y - e.x) * g * step_y;
            y += step_y;
        }
        cov = clamp(sum, 0.0, 1.0);
    }

    if (inset) cov = 1.0 - cov;
    float alpha = color.a * cov * mask * scale;
    out_color = vec4(color.rgb * alpha, alpha);
}
