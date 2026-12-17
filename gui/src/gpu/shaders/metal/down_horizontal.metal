#include <metal_stdlib>
using namespace metal;

// The first 48 bytes match FilterPass. Each group loads two 64-pixel rows
// and their halos once, including for narrow partial backdrop repairs.
struct Params {
    int2 origin, limit, shift, dir;
    int down, radius;
    float sigma;
    int mode;
    int2 last, first, end;
};

static float4 block(texture2d<float> src, sampler s, int2 pos, constant Params &p) {
    const int d = p.down;
    const int2 base = p.origin + clamp(pos, int2(0), p.last) * d;
    if (d == 1) return src.read(uint2(min(base, p.limit) - p.shift));
    if (d == 2 && all(base >= p.shift) && all(base < p.limit)) {
        const float2 inv = 1.0f / float2(src.get_width(), src.get_height());
        return src.sample(s, float2(base - p.shift + 1) * inv, level(0));
    }
    float4 sum = 0;
    if ((d & 1) == 0 && all(base >= p.shift) && all(base + (d - 1) <= p.limit)) {
        const float2 inv = 1.0f / float2(src.get_width(), src.get_height());
        for (int y = 1; y < d; y += 2)
            for (int x = 1; x < d; x += 2)
                sum += src.sample(s, float2(base - p.shift + int2(x, y)) * inv, level(0));
        return sum * (4.0f / float(d*d));
    }
    for (int y = 0; y < d; ++y)
        for (int x = 0; x < d; ++x)
            sum += src.read(uint2(min(base + int2(x, y), p.limit) - p.shift));
    return sum / float(d*d);
}

static float4 unpackColor(uint c) {
    return float4(as_type<uchar4>(c)) * (1.0f / 255.0f);
}

kernel void main0(constant Params &p [[buffer(0)]], texture2d<float> src [[texture(0)]],
                  texture2d<float, access::write> dst [[texture(1)]], sampler s [[sampler(0)]],
                  uint2 group [[threadgroup_position_in_grid]], uint2 tid [[thread_position_in_threadgroup]]) {
    // Match the BGRA8 intermediate. A single word per texel keeps adjacent
    // lanes in different memory banks while reading the overlapping kernels.
    threadgroup uint row[2][128];
    const int2 start = p.first + int2(group) * int2(64, 2) + int2(0, tid.y);
    const int r = p.radius;
    const int count = min(p.end.x - start.x, 64);
    if (start.y < p.end.y) {
        for (int i = int(tid.x); i < count + 2 * r; i += 64) {
            const float4 color = block(src, s, start + int2(i-r, 0), p);
            row[tid.y][i] = as_type<uint>(uchar4(rint(color * 255.0f)));
        }
    }
    threadgroup_barrier(mem_flags::mem_threadgroup);
    if (int(tid.x) >= count || start.y >= p.end.y) return;
    const int center = int(tid.x) + r;
    float4 sum = unpackColor(row[tid.y][center]);
    float total = 1, w = 1;
    float ratio = p.sigma > 0 ? exp(-0.5f / (p.sigma * p.sigma)) : 1.0f;
    const float step = ratio * ratio;
    for (int i = 1; i <= r; ++i) {
        w *= ratio;
        ratio *= step;
        // Symmetric taps have the same weight. Sum the two BGRA8 values
        // losslessly in 16-bit lanes (maximum 510), then normalize once.
        ushort4 lo = ushort4(as_type<uchar4>(row[tid.y][center-i]));
        ushort4 hi = ushort4(as_type<uchar4>(row[tid.y][center+i]));
        sum += float4(lo + hi) * ((1.0f / 255.0f) * w);
        total += 2 * w;
    }
    dst.write(sum / total, uint2(start) + uint2(tid.x, 0));
}
