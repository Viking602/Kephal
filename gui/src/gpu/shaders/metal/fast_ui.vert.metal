#include <metal_stdlib>
#include <simd/simd.h>

using namespace metal;

struct _18
{
    float4 _m0;
    float4 _m1;
    float4 _m2;
    float4 _m3;
    float4 _m4;
    float4 _m5;
    float4 _m6;
    float4 _m7;
    float4 _m8;
    float4 _m9;
    float4 _m10;
    float4 _m11;
    float4 _m12;
    float4 _m13;
};

struct _20
{
    _18 _m0[1];
};

struct _101
{
    float4 _m0;
};

struct main0_out
{
    float2 m_189 [[user(locn0)]];
    float4 m_123 [[user(locn1)]];
    float4 m_151 [[user(locn2)]];
    float4 m_134 [[user(locn3)]];
    float4 m_249 [[user(locn4)]];
    float4 m_254 [[user(locn5)]];
    float4 gl_Position [[position]];
};

vertex main0_out main0(const device _20& _22 [[buffer(0)]], constant _101& _103 [[buffer(1)]], uint gl_InstanceIndex [[instance_id]], uint gl_VertexIndex [[vertex_id]])
{
    main0_out out = {};
    uint _13 = uint(int(gl_InstanceIndex));
    float4 _75 = float4(_22._m0[_13]._m0.xy - float2(1.0), _22._m0[_13]._m0.zw + float2(2.0));
    float2 _94 = _75.xy + (float2(float(int(gl_VertexIndex) & 1), float((int(gl_VertexIndex) >> 1) & 1)) * _75.zw);
    out.gl_Position = float4(((_94 / _103._m0.xy) * 2.0) - float2(1.0), 0.0, 1.0);
    float2 _122 = _22._m0[_13]._m0.zw * 0.5;
    out.m_123 = float4(_22._m0[_13]._m0.xy + _122, _122);
    out.m_134 = _22._m0[_13]._m3;
    float _306;
    if (((device float*)&_22._m0[_13]._m12)[3u] < 0.5)
    {
        float2 _150 = _22._m0[_13]._m8.zw * 0.5;
        out.m_151 = float4(_22._m0[_13]._m8.xy + _150, _150);
        _306 = abs(((device float*)&_22._m0[_13]._m9)[0u]);
    }
    else
    {
        out.m_151 = float4(0.0);
        _306 = -1.0;
    }
    if (_22._m0[_13]._m10.x > 1.5)
    {
        out.m_189 = _22._m0[_13]._m7.xy + (((_94 - _22._m0[_13]._m0.xy) / fast::max(_22._m0[_13]._m0.zw, float2(9.9999999747524270787835121154785e-07))) * (_22._m0[_13]._m7.zw - _22._m0[_13]._m7.xy));
        float _231 = dot(_22._m0[_13]._m3.xyz, float3(0.25, 0.5, 0.25));
        out.m_249 = float4((fast::clamp(3.0 - (4.0 * dot(_22._m0[_13]._m3.xyz, float3(0.300000011920928955078125, 0.589999973773956298828125, 0.10999999940395355224609375))), 0.0, 1.0) * _22._m0[_13]._m2.x) + _22._m0[_13]._m2.y, (_22._m0[_13]._m1.x * _231) + _22._m0[_13]._m1.y, (_22._m0[_13]._m1.z * _231) + _22._m0[_13]._m1.w, 0.0);
        out.m_254 = float4(0.0, _306, -1.0, _22._m0[_13]._m10.w);
    }
    else
    {
        out.m_189 = float2(0.0);
        if ((_22._m0[_13]._m5.w > 0.0) && (((device float*)&_22._m0[_13]._m7)[0u] > 0.0))
        {
            out.m_249 = _22._m0[_13]._m5;
            out.m_254 = float4(_22._m0[_13]._m1.x, _306, ((device float*)&_22._m0[_13]._m7)[0u], _22._m0[_13]._m10.w);
        }
        else
        {
            out.m_249 = float4(0.0);
            out.m_254 = float4(_22._m0[_13]._m1.x, _306, 0.0, _22._m0[_13]._m10.w);
        }
    }
    out.gl_Position.y = -(out.gl_Position.y);    // Invert Y-axis for Metal
    return out;
}
