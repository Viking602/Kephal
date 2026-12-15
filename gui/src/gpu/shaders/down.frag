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
    ivec2 base = p.origin + ivec2(gl_FragCoord.xy) * p.down;
    int d = p.down;

    if (d == 1) {
        if ((p.mode & 1) != 0 && (base.x > p.limit.x || base.y > p.limit.y)) {
            out_color = vec4(0.0);
        } else {
            out_color = texelFetch(src_tex, min(base, p.limit) - p.shift, 0);
        }
        return;
    }

    // Fast hardware bilinear path: each 2x2 block is averaged in 1 TMU fetch
    // whenever the entire d x d footprint lies strictly inside [0..limit].
    if ((p.mode & 1) == 0 && (d & 1) == 0 && base.x >= p.shift.x && base.y >= p.shift.y && base.x + d - 1 <= p.limit.x && base.y + d - 1 <= p.limit.y) {
        vec2 inv_size = 1.0 / vec2(textureSize(src_tex, 0));
        vec2 origin_f = vec2(base - p.shift);
        vec4 sum = vec4(0.0);
        int half_d = d >> 1;
        for (int y = 0; y < half_d; y++) {
            float v = (origin_f.y + float(y * 2) + 1.0) * inv_size.y;
            for (int x = 0; x < half_d; x++) {
                float u = (origin_f.x + float(x * 2) + 1.0) * inv_size.x;
                sum += textureLod(src_tex, vec2(u, v), 0.0);
            }
        }
        out_color = sum * (1.0 / float(half_d * half_d));
        return;
    }

    vec4 sum = vec4(0.0);
    for (int y = 0; y < d; y++) {
        for (int x = 0; x < d; x++) {
            ivec2 pos = base + ivec2(x, y);
            if ((p.mode & 1) != 0 && (pos.x > p.limit.x || pos.y > p.limit.y)) continue;
            sum += texelFetch(src_tex, min(pos, p.limit) - p.shift, 0);
        }
    }
    out_color = sum * (1.0 / float(d * d));
}
