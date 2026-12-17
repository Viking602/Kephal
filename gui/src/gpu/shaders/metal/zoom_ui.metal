#include <metal_stdlib>
using namespace metal;

struct Instance {
    float4 rect, radii, inner, color, stops, border, grad, uv;
    float4 clip, clipRadii, params, xformX, xformY, xformZ;
};
struct Vertex {
    float2 local [[user(locn0)]];
    float3 screen [[user(locn1)]];
    float2 uv [[user(locn2)]];
    uint index [[user(locn3)]];
};
struct Stop { float4 color, pos; };

static float distanceToBox(float2 p, float4 rect, float r) {
    float2 extent = rect.zw * 0.5f;
    float2 d = abs((p - rect.xy) - extent) - extent + r;
    return length(max(d, 0.0f)) + min(max(d.x, d.y), 0.0f) - r;
}

// Preserve the general shader's 4x4 coverage. Only corner pixels need all
// sixteen tests. Along a straight edge every row or column is identical.
static float coverage(float2 p, float2 dx, float2 dy, float4 rect, float radius) {
    float2 extent = rect.zw * 0.5f;
    float2 delta = abs((p - rect.xy) - extent) - extent;
    float2 limit = (abs(dx) + abs(dy)) * 0.5f;
    if (any(delta > limit)) return 0;
    if (all(delta < -limit - radius)) return 1;
    const float4 grid = float4(-0.375f, -0.125f, 0.125f, 0.375f);
    if (delta.y < -radius - limit.y && dy.x == 0) {
        float4 x = abs((p.x + dx.x * grid - rect.x) - extent.x);
        return dot(float4(x <= extent.x), float4(0.25f));
    }
    if (delta.x < -radius - limit.x && dx.y == 0) {
        float4 y = abs((p.y + dy.y * grid - rect.y) - extent.y);
        return dot(float4(y <= extent.y), float4(0.25f));
    }
    float n = 0;
    for (int y = 0; y < 4; ++y)
        for (int x = 0; x < 4; ++x)
            n += float(distanceToBox(p + dx * grid[x] + dy * grid[y], rect, radius) <= 0);
    return n * 0.0625f;
}
static float4 premul(float4 c) { return float4(c.rgb * c.a, c.a); }

// Glyph edges can land exactly on a subpixel during a scale animation.
// Keep the general shader's local-space sample order at those boundaries.
static float glyphCoverage(float2 p, float2 dx, float2 dy, float4 rect) {
    float2 halfSize = rect.zw * 0.5f;
    float2 delta = abs((p - rect.xy) - halfSize) - halfSize;
    if (all(delta < -(abs(dx) + abs(dy)))) return 1;
    float total = 0;
    for (int y = 0; y < 4; ++y) {
        for (int x = 0; x < 4; ++x) {
            float2 q = p + dx * (float(x) * 0.25f - 0.375f) + dy * (float(y) * 0.25f - 0.375f);
            total += float(distanceToBox(q, rect, 0.0f) <= 0);
        }
    }
    return total * 0.0625f;
}

static float4 linear(float2 p, float4 axis, const device Stop *stops, uint count) {
    float2 d = axis.zw - axis.xy;
    float t = dot(p - axis.xy, d) / max(dot(d,d), 0.0001f);
    float4 c = premul(stops[0].color);
    float s = stops[0].pos.x;
    if (t <= s) return c;
    for (uint j = 1; j < count; ++j) {
        float next = stops[j].pos.x;
        float4 color = premul(stops[j].color);
        if (t < next) return mix(c, color, saturate((t - s) / max(next - s, 1e-6f)));
        s = next;
        c = color;
    }
    return c;
}

fragment float4 main0(Vertex v [[stage_in]], const device Instance *items [[buffer(0)]],
                      const device Stop *stops [[buffer(1)]],
                      texture2d<float> mask [[texture(0)]], sampler smp [[sampler(0)]]) {
    const device Instance &i = items[v.index];
    float2 p = v.local, dx = dfdx(p), dy = dfdy(p);
    float opacity = i.params.w;
    if (i.xformY.w == 0) {
        float2 screen = v.screen.xy / v.screen.z;
        if (i.clipRadii.x > 0) {
            opacity *= saturate(0.5f - distanceToBox(screen, i.clip, i.clipRadii.x));
        } else {
            float2 overlap = saturate(min(i.clip.xy + i.clip.zw, screen + 0.5f) - max(i.clip.xy, screen - 0.5f));
            opacity *= overlap.x * overlap.y;
        }
    }
    if (opacity <= 0) return 0;
    if (i.params.x == 2) {
        float cov = glyphCoverage(p, dx, dy, i.rect);
        float2 inset = 0.5f / float2(mask.get_width(), mask.get_height());
        float a = mask.sample(smp, clamp(v.uv, i.uv.xy + inset, i.uv.zw - inset), level(0)).r;
        float4 ink = premul(i.color);
        float3 rgb = ink.a > 0 ? ink.rgb / ink.a : float3(0);
        float k = i.inner.x * saturate(3.0f - 4.0f * dot(rgb, float3(0.30f, 0.59f, 0.11f))) + i.inner.y;
        a = a * (k + 1) / (a * k + 1);
        float l = dot(rgb, float3(0.25f, 0.5f, 0.25f));
        float4 g = i.radii;
        a = saturate(a + a * (1 - a) * ((g.x * l + g.y) * a + (g.z * l + g.w)));
        return ink * a * cov * opacity;
    }
    float cov = coverage(p, dx, dy, i.rect, i.radii.x);
    if (cov == 0) return 0;
    float4 c = i.params.z == 4 ? linear(p, i.grad, stops + uint(i.stops.x), uint(i.stops.y)) : premul(i.color);
    c *= cov;
    if (any(i.uv > 0)) {
        float4 inner = float4(i.rect.xy + i.uv.wx, i.rect.zw - i.uv.yz - i.uv.wx);
        float inside = all(inner.zw > 0) ? coverage(p, dx, dy, inner, i.inner.x) : 0;
        float4 edge = premul(i.border) * saturate(cov - inside);
        c = edge + c * (1 - edge.a);
    }
    return c * opacity;
}
