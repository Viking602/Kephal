#pragma clang diagnostic ignored "-Wmissing-prototypes"

#include <metal_stdlib>
#include <simd/simd.h>

using namespace metal;

struct _8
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

struct _69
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

struct _71
{
    _69 _m0[1];
};

struct _324
{
    float4 _m0;
};

struct main0_out
{
    float2 m_345 [[user(locn0)]];
    float3 m_348 [[user(locn1)]];
    float2 m_350 [[user(locn2)]];
    uint m_373 [[user(locn3)]];
    float4 gl_Position [[position]];
};

static inline __attribute__((always_inline))
float3 _16(thread const _8& _14, thread const float2& _15)
{
    return float3(dot(_14._m11.xyz, float3(_15, 1.0)), dot(_14._m12.xyz, float3(_15, 1.0)), dot(float3(_14._m13.xy, 1.0 - (2.0 * _14._m13.z)), float3(_15, 1.0)));
}

vertex main0_out main0(const device _71& _73 [[buffer(0)]], constant _324& _326 [[buffer(1)]], uint gl_InstanceIndex [[instance_id]], uint gl_VertexIndex [[vertex_id]])
{
    main0_out out = {};
    uint _63 = uint(int(gl_InstanceIndex));
    _8 _68;
    _68._m0 = _73._m0[_63]._m0;
    _68._m1 = _73._m0[_63]._m1;
    _68._m2 = _73._m0[_63]._m2;
    _68._m3 = _73._m0[_63]._m3;
    _68._m4 = _73._m0[_63]._m4;
    _68._m5 = _73._m0[_63]._m5;
    _68._m6 = _73._m0[_63]._m6;
    _68._m7 = _73._m0[_63]._m7;
    _68._m8 = _73._m0[_63]._m8;
    _68._m9 = _73._m0[_63]._m9;
    _68._m10 = _73._m0[_63]._m10;
    _68._m11 = _73._m0[_63]._m11;
    _68._m12 = _73._m0[_63]._m12;
    _68._m13 = _73._m0[_63]._m13;
    uint _117 = uint(int(gl_VertexIndex));
    float2 _121 = float2(float(_117 & 1u), float(_117 >> 1u));
    float4 _130 = _68._m0;
    float _133 = _68._m10.x;
    if ((_133 < 0.5) || (_133 > 5.5))
    {
        _130 = float4(_130.xy - float2(1.0), _130.zw + float2(2.0));
    }
    else
    {
        if (_133 < 1.5)
        {
            float _166 = (3.0 * _68._m10.z) + 1.0;
            _130 = float4(_130.xy - float2(_166), _130.zw + float2(2.0 * _166));
        }
    }
    _8 _197 = _68;
    float2 _199 = _130.xy + (_121 * _130.zw);
    float3 _189 = _16(_197, _199);
    bool _204 = _68._m11.w > 0.5;
    bool _211;
    if (_204)
    {
        _211 = _189.z > 0.0;
    }
    else
    {
        _211 = _204;
    }
    if (_211)
    {
        float2 _214 = _189.xy / float2(_189.z);
        float _221 = (_68._m11.x - (_214.x * _68._m13.x)) / _189.z;
        float _233 = (_68._m11.y - (_214.x * _68._m13.y)) / _189.z;
        float _245 = (_68._m12.x - (_214.y * _68._m13.x)) / _189.z;
        float _257 = (_68._m12.y - (_214.y * _68._m13.y)) / _189.z;
        float2 _269 = float2(abs(_257) + abs(_233), abs(_245) + abs(_221)) / float2(abs((_221 * _257) - (_245 * _233)));
        _130 = float4(_130.xy - _269, _130.zw + (_269 * 2.0));
    }
    float2 _305 = _130.xy + (_121 * _130.zw);
    _8 _313 = _68;
    float2 _315 = _305;
    _189 = _16(_313, _315);
    out.gl_Position = float4(((_189.xy / _326._m0.xy) * 2.0) - float2(_189.z), 0.0, _189.z);
    out.m_345 = _305;
    out.m_348 = _189;
    out.m_350 = _68._m7.xy + (((_305 - _68._m0.xy) / _68._m0.zw) * (_68._m7.zw - _68._m7.xy));
    out.m_373 = _63;
    out.gl_Position.y = -(out.gl_Position.y);    // Invert Y-axis for Metal
    return out;
}
