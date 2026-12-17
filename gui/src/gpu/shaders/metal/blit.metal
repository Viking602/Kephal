#include <metal_stdlib>
#include <simd/simd.h>

using namespace metal;

struct main0_out
{
    float4 m_9 [[color(0)]];
};

fragment main0_out main0(texture2d<float> _13 [[texture(0)]], sampler _13Smplr [[sampler(0)]], float4 gl_FragCoord [[position]])
{
    main0_out out = {};
    out.m_9 = _13.read(uint2(int2(gl_FragCoord.xy)), 0);
    return out;
}
