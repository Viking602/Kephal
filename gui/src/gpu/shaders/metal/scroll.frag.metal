#include <metal_stdlib>
using namespace metal;

constant bool compose [[function_constant(0)]];
struct Vertex { float2 uv [[user(locn0)]]; };

// Issue both reads together on a transparent scroll layer. Waiting for the
// foreground alpha before fetching the background serializes the two reads.
fragment float4 main0(Vertex v [[stage_in]], float4 pos [[position]],
                      texture2d<float> layer [[texture(0)]],
                      texture2d<float> background [[texture(1)]]) {
    uint2 texel = uint2(v.uv * float2(layer.get_width(), layer.get_height()));
    float4 ink = layer.read(texel);
    if (!compose) return ink;
    return ink + background.read(uint2(pos.xy)) * (1.0f - ink.a);
}
