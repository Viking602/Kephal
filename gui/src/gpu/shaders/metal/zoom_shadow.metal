#include <metal_stdlib>
using namespace metal;

// An axis-aligned, uniformly rounded outer shadow. Keep the original
// subpixel sample grid at the cutout edge during a menu's scale animation.
struct Instance {
    float4 rect, radii, inner, color, color2, border, grad, cutout;
    float4 clip, clipRadii, params, xformX, xformY, xformZ;
};
struct Vertex {
    float2 local [[user(locn0)]];
    uint index [[user(locn3)]];
};

static float distanceToBox(float2 p, float4 rect, float radius) {
    float2 extent = rect.zw * 0.5f;
    float2 d = abs((p - rect.xy) - extent) - extent + radius;
    return length(max(d, 0.0f)) + min(max(d.x, d.y), 0.0f) - radius;
}

static float outside(float2 p, float4 rect, float radius) {
    float2 dx = dfdx(p), dy = dfdy(p);
    float margin = abs(dx.x) + abs(dx.y) + abs(dy.x) + abs(dy.y);
    float dist = distanceToBox(p, rect, radius);
    if (dist > margin) return 1;
    if (dist < -margin) return 0;
    float n = 0;
    for (int y = 0; y < 4; ++y)
        for (int x = 0; x < 4; ++x) {
            float2 q = p + dx * (float(x) * 0.25f - 0.375f) + dy * (float(y) * 0.25f - 0.375f);
            n += float(distanceToBox(q, rect, radius) > 0);
        }
    return n * 0.0625f;
}

static float integral(float x, float width, float inverse) {
    float2 t = (float2(x) + float2(-width, width)) * inverse;
    float2 u = abs(t);
    float2 v = 1.0f + (0.278393f + (0.230389f + u * u * 0.078108f) * u) * u;
    v *= v;
    float2 cdf = 0.5f + (sign(t) - sign(t) / (v * v)) * 0.5f;
    return cdf.y - cdf.x;
}

fragment float4 main0(Vertex v [[stage_in]], const device Instance *items [[buffer(0)]]) {
    const device Instance &i = items[v.index];
    float mask = outside(v.local, i.cutout, i.inner.x);
    if (mask == 0) return 0;
    float2 size = i.rect.zw * 0.5f;
    float2 p = v.local - (i.rect.xy + size);
    float sigma = i.params.z, r = i.radii.x;
    float lo = clamp(-3.0f * sigma, p.y - size.y, p.y + size.y);
    float hi = clamp(3.0f * sigma, p.y - size.y, p.y + size.y);
    float step = (hi - lo) * 0.25f, y = lo + step * 0.5f;
    float sum = 0;
    for (int j = 0; j < 4; ++j) {
        float dy = min((size.y - r) - abs(p.y - y), 0.0f);
        float width = size.x - r + sqrt(max(0.0f, r * r - dy * dy));
        float g = exp(-(y * y) / (2.0f * sigma * sigma)) / (2.50662827f * sigma);
        sum += (integral(p.x, width, 0.70710678f / sigma) * g) * step;
        y += step;
    }
    return float4(i.color.rgb * i.color.a, i.color.a) * (sum * mask) * i.params.w;
}
