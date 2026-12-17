#include <metal_stdlib>
using namespace metal;
fragment float4 main0(constant float4 &color [[buffer(0)]]) { return color; }
