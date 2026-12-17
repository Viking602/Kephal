#include <metal_stdlib>
using namespace metal;

// Single-encoder 2-stage compute blur with inline frozen + scroll_ring compositing
// and hardware bilinear downsampling. Stage 1 (64x2) runs composite+downsample+H-blur
// with minimal 1.25x halo into a compact scratch texture; Stage 2 (8x32) runs V-blur
// inside the same compute command encoder after a texture memory barrier.
struct Params {
    int2 origin;        // bk.down.origin (screen px)
    int2 src_limit;     // bk.down.limit (inclusive screen px)
    int2 dst_limit;     // bk.blur_h.limit (inclusive output texel)
    int2 h_origin;      // region.horizontal.left, top
    int2 h_end;         // region.horizontal.right, bottom
    int2 out_origin;    // region.output.left, top
    int2 out_end;       // region.output.right, bottom
    int2 view_origin;   // scroll view left, top (screen px)
    int2 view_end;      // scroll view right, bottom (screen px)
    int down;           // 1, 2, 4, or 8
    int radius;         // 1..32
    float sigma;        // > 0
    int ring_y;         // scroll ring vertical offset in scroll texture
    int ring_h;         // scroll texture height (may include slack > view_h)
    int scroll_uniform; // 1 = opaque scroll ring (skip frozen read inside view)
    int has_scroll;     // 1 = sample scroll_tex inside view, 0 = frozen only
};

static inline float4 sampleComposite(int2 pos, texture2d<float> frozen, texture2d<float> scroll_tex, constant Params &p) {
    int2 q = clamp(pos, int2(0), p.src_limit);
    if (p.has_scroll != 0 && q.x >= p.view_origin.x && q.x < p.view_end.x &&
        q.y >= p.view_origin.y && q.y < p.view_end.y) {
        int ry = (q.y - p.view_origin.y) + p.ring_y;
        if (ry >= p.ring_h) ry -= p.ring_h;
        float4 ink = scroll_tex.read(uint2(q.x - p.view_origin.x, ry));
        if (p.scroll_uniform != 0 || ink.a >= 0.9999f) return ink;
        float4 bg = frozen.read(uint2(q));
        return ink + bg * (1.0f - ink.a);
    }
    return frozen.read(uint2(q));
}

static inline float4 sampleBilinearBox(texture2d<float> tex, sampler s, int2 base, int d) {
    const float2 inv = 1.0f / float2(tex.get_width(), tex.get_height());
    if (d == 2) return tex.sample(s, float2(base + 1) * inv, level(0));
    float4 sum = 0;
    for (int y = 1; y < d; y += 2)
        for (int x = 1; x < d; x += 2)
            sum += tex.sample(s, float2(base + int2(x, y)) * inv, level(0));
    return sum * (4.0f / float(d * d));
}

static float4 sampleDown(int2 dpos, texture2d<float> frozen, texture2d<float> scroll_tex, sampler s, constant Params &p) {
    const int d = p.down;
    const int2 base = p.origin + clamp(dpos, int2(0), p.dst_limit) * d;
    if (d == 1) return sampleComposite(base, frozen, scroll_tex, p);

    const bool inside_src = all(base >= int2(0)) && all(base + (d - 1) <= p.src_limit);
    const bool disjoint_scroll = (p.has_scroll == 0) ||
        (base.x + d <= p.view_origin.x || base.x >= p.view_end.x ||
         base.y + d <= p.view_origin.y || base.y >= p.view_end.y);

    if ((d & 1) == 0 && inside_src && disjoint_scroll) {
        return sampleBilinearBox(frozen, s, base, d);
    }

    const bool wholly_scroll = (p.has_scroll != 0) && inside_src &&
        (base.x >= p.view_origin.x && base.x + d <= p.view_end.x &&
         base.y >= p.view_origin.y && base.y + d <= p.view_end.y);
    if ((d & 1) == 0 && wholly_scroll) {
        int ry0 = (base.y - p.view_origin.y) + p.ring_y;
        if (ry0 >= p.ring_h) ry0 -= p.ring_h;
        if (ry0 + d <= p.ring_h) {
            const int2 sbase = int2(base.x - p.view_origin.x, ry0);
            float4 ink = sampleBilinearBox(scroll_tex, s, sbase, d);
            if (p.scroll_uniform != 0 || ink.a >= 0.9999f) return ink;
            float4 bg = sampleBilinearBox(frozen, s, base, d);
            return ink + bg * (1.0f - ink.a);
        }
    }

    float4 sum = 0;
    for (int y = 0; y < d; ++y)
        for (int x = 0; x < d; ++x)
            sum += sampleComposite(base + int2(x, y), frozen, scroll_tex, p);
    return sum / float(d * d);
}

static inline uint packColor(float4 c) {
    return as_type<uint>(uchar4(rint(clamp(c, 0.0f, 1.0f) * 255.0f)));
}

static inline float4 unpackColor(uint c) {
    return float4(as_type<uchar4>(c)) * (1.0f / 255.0f);
}

// Stage 1: Composite + downsample + horizontal 1D Gaussian blur (64x2 threadgroup, 1 KB LDS).
kernel void scroll_down_horiz(constant Params &p [[buffer(0)]],
                              texture2d<float> frozen [[texture(0)]],
                              texture2d<float> scroll_tex [[texture(1)]],
                              texture2d<float, access::write> mid [[texture(2)]],
                              sampler s [[sampler(0)]],
                              uint2 group [[threadgroup_position_in_grid]],
                              uint2 tid [[thread_position_in_threadgroup]]) {
    threadgroup uint row[2][128];

    const int x0 = p.h_origin.x + int(group.x) * 64;
    const int y = p.h_origin.y + int(group.y) * 2 + int(tid.y);
    const int count = min(64, p.h_end.x - x0);
    if (count <= 0) return;

    const int r = p.radius;
    const int need = count + 2 * r;
    if (y < p.h_end.y) {
        for (int i = int(tid.x); i < need; i += 64) {
            row[tid.y][i] = packColor(sampleDown(int2(x0 + i - r, y), frozen, scroll_tex, s, p));
        }
    }

    threadgroup_barrier(mem_flags::mem_threadgroup);

    if (y >= p.h_end.y || int(tid.x) >= count) return;
    const int cx = int(tid.x) + r;
    float4 acc = unpackColor(row[tid.y][cx]);
    float wsum = 1.0f;
    float g0 = 1.0f;
    float g1 = exp(-0.5f / (p.sigma * p.sigma));
    const float g2 = g1 * g1;
    for (int i = 1; i <= r; ++i) {
        g0 *= g1;
        g1 *= g2;
        ushort4 lo = ushort4(as_type<uchar4>(row[tid.y][cx - i]));
        ushort4 hi = ushort4(as_type<uchar4>(row[tid.y][cx + i]));
        acc += float4(lo + hi) * ((1.0f / 255.0f) * g0);
        wsum += 2.0f * g0;
    }
    mid.write(acc / wsum, uint2(x0 + int(tid.x), y));
}

// Stage 2: Vertical 1D Gaussian blur (8x32 threadgroup, 3 KB LDS).
kernel void scroll_blur_v(constant Params &p [[buffer(0)]],
                          texture2d<float> mid [[texture(0)]],
                          texture2d<float, access::write> dst [[texture(1)]],
                          uint2 group [[threadgroup_position_in_grid]],
                          uint2 tid [[thread_position_in_threadgroup]]) {
    threadgroup uint col[96][8];

    const int x = p.out_origin.x + int(group.x) * 8 + int(tid.x);
    const int y0 = p.out_origin.y + int(group.y) * 32;
    const int count = min(32, p.out_end.y - y0);
    if (count <= 0) return;

    const int r = p.radius;
    const int need = count + 2 * r;
    if (x < p.out_end.x) {
        for (int i = int(tid.y); i < need; i += 32) {
            const int sy = clamp(y0 + i - r, 0, p.dst_limit.y);
            col[i][tid.x] = packColor(mid.read(uint2(x, sy)));
        }
    }

    threadgroup_barrier(mem_flags::mem_threadgroup);

    if (x >= p.out_end.x || int(tid.y) >= count) return;
    const int cy = int(tid.y) + r;
    float4 acc = unpackColor(col[cy][tid.x]);
    float wsum = 1.0f;
    float g0 = 1.0f;
    float g1 = exp(-0.5f / (p.sigma * p.sigma));
    const float g2 = g1 * g1;
    for (int i = 1; i <= r; ++i) {
        g0 *= g1;
        g1 *= g2;
        ushort4 lo = ushort4(as_type<uchar4>(col[cy - i][tid.x]));
        ushort4 hi = ushort4(as_type<uchar4>(col[cy + i][tid.x]));
        acc += float4(lo + hi) * ((1.0f / 255.0f) * g0);
        wsum += 2.0f * g0;
    }
    dst.write(acc / wsum, uint2(x, y0 + int(tid.y)));
}

struct GlassInstance {
    float4 rect;
    float4 radii;
    float4 inner;
    float4 color;
    float4 color2;
    float4 border;
    float4 grad;
    float4 uv;
    float4 clip;
    float4 clip_radii;
    float4 params;
    float4 transform0;
    float4 transform1;
    float4 transform2;
};

struct GlassParams {
    GlassInstance inst;
    int4 scissor; // left, top, right, bottom
};

static inline float cornerRadius(float2 p, float4 r) {
    return (p.x < 0.0f) ? ((p.y < 0.0f) ? r.x : r.w) : ((p.y < 0.0f) ? r.y : r.z);
}

// Stage 3: Compute Liquid Glass lens (exact match to glass_fast.metal), fused into
// the same compute encoder as Stages 1-2 to eliminate a full render pass on dock_lens.
kernel void glass_lens_write(constant GlassParams &gp [[buffer(0)]],
                             texture2d<float> lens [[texture(0)]],
                             texture2d<float, access::write> dst [[texture(1)]],
                             sampler s [[sampler(0)]],
                             uint2 gid [[thread_position_in_grid]]) {
    const int2 pos = int2(gid);
    if (pos.x >= int(dst.get_width()) || pos.y >= int(dst.get_height())) return;
    if (pos.x < gp.scissor.x || pos.y < gp.scissor.y || pos.x >= gp.scissor.z || pos.y >= gp.scissor.w) {
        dst.write(float4(0.0f), gid);
        return;
    }
    const GlassInstance inst = gp.inst;
    const float2 frag = float2(gid) + 0.5f;
    const float4 radii = abs(inst.radii);
    const float2 half_sz = inst.rect.zw * 0.5f;
    const float2 rel = (frag - inst.rect.xy) - half_sz;
    const float rad = cornerRadius(rel, radii);
    const float2 abs_rel = abs(rel);
    const float2 q = (abs_rel - half_sz) + float2(rad);
    const float sdf = (length(fast::max(q, float2(0.0f))) + fast::min(fast::max(q.x, q.y), 0.0f)) - rad;
    const float shape_a = fast::clamp(0.5f - sdf, 0.0f, 1.0f);
    if (shape_a <= 0.0f) {
        dst.write(float4(0.0f), gid);
        return;
    }
    float clip_a = 1.0f;
    if (inst.transform1.w < 0.5f) {
        const float4 cr = abs(inst.clip_radii);
        const float2 ch = inst.clip.zw * 0.5f;
        const float2 crel = (frag - inst.clip.xy) - ch;
        const float crad = cornerRadius(crel, cr);
        const float2 cq = (abs(crel) - ch) + float2(crad);
        clip_a = fast::clamp(0.5f - ((length(fast::max(cq, float2(0.0f))) + fast::min(fast::max(cq.x, cq.y), 0.0f)) - crad), 0.0f, 1.0f);
    }
    const float alpha = (shape_a * clip_a) * inst.params.w;
    if (alpha <= 0.0f) {
        dst.write(float4(0.0f), gid);
        return;
    }
    const float depth = fast::max(-sdf, 0.0f);
    const bool in_refract = depth < inst.inner.x;
    const bool in_spec = (inst.inner.z > 0.0f) && (depth < 3.0f * inst.inner.w);
    float2 normal = float2(0.0f);
    float2 sample_pos = frag;
    if (in_refract || in_spec) {
        const float2 nq = abs_rel - (half_sz - float2(fast::min(rad * 1.5f, fast::min(half_sz.x, half_sz.y))));
        if (nq.x > 0.0f && nq.y > 0.0f) {
            const float2 nv = sign(rel) * fast::max(nq, float2(0.0f));
            normal = nv / float2(sqrt(nv.x * nv.x + nv.y * nv.y));
        } else if (nq.x > nq.y) {
            normal = float2(sign(rel.x), 0.0f);
        } else {
            normal = float2(0.0f, sign(rel.y));
        }
        if (in_refract && inst.inner.x > 0.0f) {
            const float t = 1.0f - (depth / inst.inner.x);
            const float t2 = t * t;
            const float one_m = 1.0f - (t2 * t2);
            const float dy = sqrt(one_m * sqrt(one_m));
            const float dx = t2 * t;
            const float len = sqrt(dy * dy + dx * dx);
            const float st = dx / len;
            const float ct = dy / len;
            const float sr = st * 0.666666686534881591796875f;
            const float cr = sqrt(1.0f - 0.444444477558135986328125f * (st * st));
            const float shift = (((st * cr) - (ct * sr)) / ((ct * cr) + (st * sr))) * 0.89442718029022216796875f;
            sample_pos = frag - (normal * (inst.inner.y * shift));
        }
    }
    const float2 uv = fast::clamp((sample_pos - inst.uv.xy) / float2(inst.params.z), float2(0.5f), inst.uv.zw - float2(0.5f)) *
                      (float2(1.0f) / float2(int2(lens.get_width(), lens.get_height())));
    const float4 bg = lens.sample(s, uv, level(0.0f));
    const float lum = bg.x * 0.2125999927520751953125f + bg.y * 0.715200006961822509765625f + bg.z * 0.072200000286102294921875f;
    const float inv_lum = fast::max(1.0f - lum, 0.0f);
    float gamma_term;
    if (inst.color2.z == 2.0f) {
        gamma_term = inv_lum * inv_lum;
    } else if (inst.color2.z == 1.0f) {
        gamma_term = inv_lum;
    } else {
        gamma_term = powr(inv_lum, inst.color2.z);
    }
    const float span = inst.color2.y - inst.color2.x;
    const float3 toned = fast::clamp(float3(inst.color2.x + span * (1.0f - gamma_term)) + ((bg.xyz - float3(lum)) * (span * inst.color2.w)), float3(0.0f), float3(1.0f));
    float3 rgb = toned + ((inst.color.xyz - toned) * inst.color.w);
    if (in_spec) {
        const float u = depth / inst.inner.w;
        rgb = rgb + ((float3(abs(normal.x * inst.border.x + normal.y * inst.border.y)) - rgb) * (inst.inner.z * exp((-u) * u)));
    }
    dst.write(float4(rgb * alpha, alpha), gid);
}
