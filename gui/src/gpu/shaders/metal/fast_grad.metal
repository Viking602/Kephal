#include <metal_stdlib>
#include <simd/simd.h>

using namespace metal;

struct _112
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

struct _114
{
    _112 _m0[1];
};

struct _257
{
    float4 _m0;
    float4 _m1;
};

struct _259
{
    _257 _m0[1];
};

struct main0_out
{
    float4 m_168 [[color(0)]];
};

struct main0_in
{
    uint m_109 [[user(locn3)]];
};

fragment main0_out main0(main0_in in [[stage_in]], const device _114& _116 [[buffer(0)]], const device _259& _261 [[buffer(1)]], float4 gl_FragCoord [[position]])
{
    main0_out out = {};
    do
    {
        float _632;
        do
        {
            if (((device float*)&_116._m0[in.m_109]._m1)[0u] <= 0.0)
            {
                float2 _435 = fast::clamp(fast::min(_116._m0[in.m_109]._m0.xy + _116._m0[in.m_109]._m0.zw, gl_FragCoord.xy + float2(0.5)) - fast::max(_116._m0[in.m_109]._m0.xy, gl_FragCoord.xy - float2(0.5)), float2(0.0), float2(1.0));
                _632 = _435.x * _435.y;
                break;
            }
            float2 _444 = _116._m0[in.m_109]._m0.zw * 0.5;
            float2 _456 = (abs((gl_FragCoord.xy - _116._m0[in.m_109]._m0.xy) - _444) - _444) + float2(((device float*)&_116._m0[in.m_109]._m1)[0u]);
            _632 = fast::clamp(0.5 - ((length(fast::max(_456, float2(0.0))) + fast::min(fast::max(_456.x, _456.y), 0.0)) - ((device float*)&_116._m0[in.m_109]._m1)[0u]), 0.0, 1.0);
            break;
        } while(false);
        if (_632 <= 0.0)
        {
            out.m_168 = float4(0.0);
            break;
        }
        float _175 = _632 * _116._m0[in.m_109]._m10.w;
        float _642;
        if (((device float*)&_116._m0[in.m_109]._m12)[3u] < 0.5)
        {
            float _190 = abs(((device float*)&_116._m0[in.m_109]._m9)[0u]);
            float _633;
            do
            {
                if (_190 <= 0.0)
                {
                    float2 _498 = fast::clamp(fast::min(_116._m0[in.m_109]._m8.xy + _116._m0[in.m_109]._m8.zw, gl_FragCoord.xy + float2(0.5)) - fast::max(_116._m0[in.m_109]._m8.xy, gl_FragCoord.xy - float2(0.5)), float2(0.0), float2(1.0));
                    _633 = _498.x * _498.y;
                    break;
                }
                float2 _507 = _116._m0[in.m_109]._m8.zw * 0.5;
                float2 _519 = (abs((gl_FragCoord.xy - _116._m0[in.m_109]._m8.xy) - _507) - _507) + float2(_190);
                _633 = fast::clamp(0.5 - ((length(fast::max(_519, float2(0.0))) + fast::min(fast::max(_519.x, _519.y), 0.0)) - _190), 0.0, 1.0);
                break;
            } while(false);
            float _199 = _175 * _633;
            if (_199 <= 0.0)
            {
                out.m_168 = float4(0.0);
                break;
            }
            _642 = _199;
        }
        else
        {
            _642 = _175;
        }
        float _635;
        if (_116._m0[in.m_109]._m10.z < 5.5)
        {
            float2 _217 = _116._m0[in.m_109]._m6.zw - _116._m0[in.m_109]._m6.xy;
            _635 = dot(gl_FragCoord.xy - _116._m0[in.m_109]._m6.xy, _217) / fast::max(dot(_217, _217), 9.9999997473787516355514526367188e-05);
        }
        else
        {
            _635 = length(gl_FragCoord.xy - _116._m0[in.m_109]._m6.xy) / fast::max(_116._m0[in.m_109]._m6.z, 9.9999997473787516355514526367188e-05);
        }
        uint _244 = uint(_116._m0[in.m_109]._m4.x);
        uint _248 = uint(_116._m0[in.m_109]._m4.y);
        if (_248 == 0u)
        {
            out.m_168 = float4(0.0);
            break;
        }
        if ((_635 <= _261._m0[_244]._m1.x) || (_248 == 1u))
        {
            out.m_168 = float4(_261._m0[_244]._m0.xyz * _261._m0[_244]._m0.w, _261._m0[_244]._m0.w) * _642;
            break;
        }
        uint _290 = (_244 + _248) - 1u;
        if (_635 >= _261._m0[_290]._m1.x)
        {
            out.m_168 = float4(_261._m0[_290]._m0.xyz * _261._m0[_290]._m0.w, _261._m0[_290]._m0.w) * _642;
            break;
        }
        float4 _638;
        float4 _639;
        _639 = _261._m0[_244]._m0;
        _638 = _261._m0[_244]._m1;
        float4 _660;
        float4 _662;
        bool _643;
        uint _636 = 1u;
        for (;;)
        {
            if (_636 < _248)
            {
                _660 = _261._m0[_244 + _636]._m0;
                _662 = _261._m0[_244 + _636]._m1;
                if (_635 < _662.x)
                {
                    float _350 = fast::clamp((_635 - _638.x) / fast::max(_662.x - _638.x, 9.9999999747524270787835121154785e-07), 0.0, 1.0);
                    out.m_168 = float4(mix(_639.xyz * _639.w, _660.xyz * _660.w, float3(_350)), mix(_639.w, _660.w, _350)) * _642;
                    _643 = true;
                    break;
                }
                _636++;
                _639 = _660;
                _638 = _662;
                continue;
            }
            else
            {
                _643 = false;
                break;
            }
        }
        if (_643)
        {
            break;
        }
        out.m_168 = float4(_261._m0[_290]._m0.xyz * _261._m0[_290]._m0.w, _261._m0[_290]._m0.w) * _642;
        break;
    } while(false);
    return out;
}
