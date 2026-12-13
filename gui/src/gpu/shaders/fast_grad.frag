#version 450

// Ultra-lean -O linear (params.z == 4) and radial (params.z == 8) sRGB gradient shader
// with branchless scalar rounded-rect SDF and zero 80KB uber-shader overhead.
struct Instance {
    vec4 rect;
    vec4 radii;
    vec4 inner;
    vec4 color;
    vec4 color2;     // x = stops_start, y = stops_len
    vec4 border;
    vec4 grad;       // linear: (x0,y0,x1,y1) | radial: (cx,cy,radius,0)
    vec4 uv;
    vec4 clip;
    vec4 clip_radii;
    vec4 params;     // [0]=0, [1]=0, [2]=4|8, [3]=opacity
    vec4 transform0;
    vec4 transform1; // [3]=clip_mode (0=analytic, 3=none)
    vec4 transform2;
};

struct Stop {
    vec4 color;
    vec4 at_spare;   // x = at
};

layout(std430, set = 0, binding = 0) readonly buffer Instances {
    Instance instances[];
};
layout(std430, set = 0, binding = 4) readonly buffer Stops {
    Stop stops[];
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

vec4 premul(vec4 c) {
    return vec4(c.rgb * c.a, c.a);
}

void main() {
    uint id = v_inst;
    vec4 rect = instances[id].rect;
    float r = instances[id].radii.x;
    vec4 params = instances[id].params;
    vec4 grad = instances[id].grad;
    vec2 stop_span = instances[id].color2.xy;
    float clip_mode = instances[id].transform1.w;

    vec2 p = gl_FragCoord.xy;
    float cov = rectCov(p, rect, r);
    if (cov <= 0.0) {
        out_color = vec4(0.0);
        return;
    }

    float scale = cov * params.w;
    if (clip_mode < 0.5) {
        vec4 clip = instances[id].clip;
        float cr = abs(instances[id].clip_radii.x);
        scale *= rectCov(p, clip, cr);
        if (scale <= 0.0) {
            out_color = vec4(0.0);
            return;
        }
    }

    float t;
    if (params.z < 5.5) {
        vec2 d = grad.zw - grad.xy;
        t = dot(p - grad.xy, d) / max(dot(d, d), 0.0001);
    } else {
        t = length(p - grad.xy) / max(grad.z, 0.0001);
    }

    uint first = uint(stop_span.x);
    uint count = uint(stop_span.y);
    if (count == 0u) {
        out_color = vec4(0.0);
        return;
    }

    Stop s0 = stops[first];
    if (t <= s0.at_spare.x || count == 1u) {
        out_color = premul(s0.color) * scale;
        return;
    }
    Stop s_last = stops[first + count - 1u];
    if (t >= s_last.at_spare.x) {
        out_color = premul(s_last.color) * scale;
        return;
    }

    Stop prev = s0;
    for (uint i = 1u; i < count; i++) {
        Stop cur = stops[first + i];
        if (t < cur.at_spare.x) {
            float u = clamp((t - prev.at_spare.x) / max(cur.at_spare.x - prev.at_spare.x, 1e-6), 0.0, 1.0);
            float a = mix(prev.color.a, cur.color.a, u);
            vec3 rgb = mix(prev.color.rgb * prev.color.a, cur.color.rgb * cur.color.a, u);
            out_color = vec4(rgb, a) * scale;
            return;
        }
        prev = cur;
    }
    out_color = premul(s_last.color) * scale;
}
