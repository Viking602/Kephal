#include <metal_stdlib>
#include <simd/simd.h>

using namespace metal;

struct _14
{
    float4 _m0;
    float4 _m1[6];
    float4 _m2;
    float4 _m3[6];
};

struct _16
{
    _14 _m0[1];
};

struct _57
{
    float4 _m0;
};

struct main0_out
{
    float2 m_77 [[user(locn0)]];
    float4 gl_Position [[position]];
};

vertex main0_out main0(const device _16& _18 [[buffer(0)]], constant _57& _59 [[buffer(1)]], uint gl_InstanceIndex [[instance_id]], uint gl_VertexIndex [[vertex_id]])
{
    main0_out out = {};
    float2 _44 = float2(float(int(gl_VertexIndex) & 1), float((int(gl_VertexIndex) >> 1) & 1));
    out.gl_Position = float4((((_18._m0[int(gl_InstanceIndex)]._m0.xy + (_44 * _18._m0[int(gl_InstanceIndex)]._m0.zw)) / _59._m0.xy) * 2.0) - float2(1.0), 0.0, 1.0);
    out.m_77 = mix(_18._m0[int(gl_InstanceIndex)]._m2.xy, _18._m0[int(gl_InstanceIndex)]._m2.zw, _44);
    out.gl_Position.y = -(out.gl_Position.y);    // Invert Y-axis for Metal
    return out;
}
