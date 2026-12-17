#include <metal_stdlib>
using namespace metal;

// Tight screen-aligned rectangle quad so the Apple Silicon Tiler only bins
// tiles intersecting the dirty box instead of scanning the full 4K/5K screen.
struct Out {
    float4 pos [[position]];
};

vertex Out main0(constant float4 &ndc [[buffer(0)]], uint vid [[vertex_id]]) {
    Out out;
    const float x = (vid & 1u) != 0 ? ndc.z : ndc.x;
    const float y = (vid >> 1u) != 0 ? ndc.w : ndc.y;
    out.pos = float4(x, y, 0.0f, 1.0f);
    return out;
}
