#include <metal_stdlib>
#include <simd/simd.h>

using namespace metal;

struct _134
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

struct _136
{
    _134 _m0[1];
};

struct main0_out
{
    float4 m_210 [[color(0)]];
};

struct main0_in
{
    uint m_131 [[user(locn3)]];
};

fragment main0_out main0(main0_in in [[stage_in]], const device _136& _138 [[buffer(0)]], float4 gl_FragCoord [[position]])
{
    main0_out out = {};
    do
    {
        float _151 = abs(((device float*)&_138._m0[in.m_131]._m1)[0u]);
        float _742;
        if (((device float*)&_138._m0[in.m_131]._m12)[3u] < 0.5)
        {
            float _195 = abs(((device float*)&_138._m0[in.m_131]._m9)[0u]);
            float _721;
            do
            {
                if (_195 <= 0.0)
                {
                    float2 _491 = fast::clamp(fast::min(_138._m0[in.m_131]._m8.xy + _138._m0[in.m_131]._m8.zw, gl_FragCoord.xy + float2(0.5)) - fast::max(_138._m0[in.m_131]._m8.xy, gl_FragCoord.xy - float2(0.5)), float2(0.0), float2(1.0));
                    _721 = _491.x * _491.y;
                    break;
                }
                float2 _500 = _138._m0[in.m_131]._m8.zw * 0.5;
                float2 _512 = (abs((gl_FragCoord.xy - _138._m0[in.m_131]._m8.xy) - _500) - _500) + float2(_195);
                _721 = fast::clamp(0.5 - ((length(fast::max(_512, float2(0.0))) + fast::min(fast::max(_512.x, _512.y), 0.0)) - _195), 0.0, 1.0);
                break;
            } while(false);
            float _204 = _138._m0[in.m_131]._m10.w * _721;
            if (_204 <= 0.0)
            {
                out.m_210 = float4(0.0);
                break;
            }
            _742 = _204;
        }
        else
        {
            _742 = _138._m0[in.m_131]._m10.w;
        }
        bool _217 = _138._m0[in.m_131]._m10.y > 0.5;
        bool _222 = _138._m0[in.m_131]._m7.z > 0.0;
        bool _228;
        if (_222)
        {
            _228 = _138._m0[in.m_131]._m7.w > 0.0;
        }
        else
        {
            _228 = _222;
        }
        float _734;
        if (_228)
        {
            float _236 = abs(((device float*)&_138._m0[in.m_131]._m2)[0u]);
            float _723;
            do
            {
                if (_236 <= 0.0)
                {
                    float2 _554 = fast::clamp(fast::min(_138._m0[in.m_131]._m7.xy + _138._m0[in.m_131]._m7.zw, gl_FragCoord.xy + float2(0.5)) - fast::max(_138._m0[in.m_131]._m7.xy, gl_FragCoord.xy - float2(0.5)), float2(0.0), float2(1.0));
                    _723 = _554.x * _554.y;
                    break;
                }
                float2 _563 = _138._m0[in.m_131]._m7.zw * 0.5;
                float2 _575 = (abs((gl_FragCoord.xy - _138._m0[in.m_131]._m7.xy) - _563) - _563) + float2(_236);
                _723 = fast::clamp(0.5 - ((length(fast::max(_575, float2(0.0))) + fast::min(fast::max(_575.x, _575.y), 0.0)) - _236), 0.0, 1.0);
                break;
            } while(false);
            float _724;
            if (_217)
            {
                _724 = _723;
            }
            else
            {
                _724 = 1.0 - _723;
            }
            if (_724 <= 0.0)
            {
                out.m_210 = float4(0.0);
                break;
            }
            _734 = _724;
        }
        else
        {
            _734 = 1.0;
        }
        float _729;
        if (_138._m0[in.m_131]._m10.z <= 9.9999997473787516355514526367188e-05)
        {
            float _728;
            do
            {
                if (_151 <= 0.0)
                {
                    float2 _617 = fast::clamp(fast::min(_138._m0[in.m_131]._m0.xy + _138._m0[in.m_131]._m0.zw, gl_FragCoord.xy + float2(0.5)) - fast::max(_138._m0[in.m_131]._m0.xy, gl_FragCoord.xy - float2(0.5)), float2(0.0), float2(1.0));
                    _728 = _617.x * _617.y;
                    break;
                }
                float2 _626 = _138._m0[in.m_131]._m0.zw * 0.5;
                float2 _638 = (abs((gl_FragCoord.xy - _138._m0[in.m_131]._m0.xy) - _626) - _626) + float2(_151);
                _728 = fast::clamp(0.5 - ((length(fast::max(_638, float2(0.0))) + fast::min(fast::max(_638.x, _638.y), 0.0)) - _151), 0.0, 1.0);
                break;
            } while(false);
            _729 = _728;
        }
        else
        {
            float2 _279 = _138._m0[in.m_131]._m0.zw * 0.5;
            float2 _286 = gl_FragCoord.xy - (_138._m0[in.m_131]._m0.xy + _279);
            float _292 = _286.y;
            float _294 = _279.y;
            float _295 = _292 - _294;
            float _300 = _292 + _294;
            float _301 = fast::clamp((-3.0) * _138._m0[in.m_131]._m10.z, _295, _300);
            float _320 = fast::clamp(3.0 * _138._m0[in.m_131]._m10.z, _295, _300) - _301;
            float _322 = _320 * 0.25;
            float _327 = _301 + (_320 * 0.125);
            float _331 = 0.707106769084930419921875 / _138._m0[in.m_131]._m10.z;
            float _337 = (-0.5) / (_138._m0[in.m_131]._m10.z * _138._m0[in.m_131]._m10.z);
            float _342 = 0.398942291736602783203125 / _138._m0[in.m_131]._m10.z;
            float _346 = _151 * _151;
            float _726;
            _726 = 0.0;
            int _725 = 0;
            float _727 = _327;
            for (; _725 < 4; )
            {
                float _371 = fast::min((_294 - _151) - abs(_292 - _727), 0.0);
                float _384 = (_279.x - _151) + sqrt(fast::max(0.0, _346 - (_371 * _371)));
                float2 _395 = (float2(_286.x) + float2(-_384, _384)) * _331;
                float2 _662 = sign(_395);
                float2 _664 = abs(_395);
                float2 _678 = float2(1.0) + ((float2(0.2783930003643035888671875) + ((float2(0.23038899898529052734375) + ((_664 * 0.07810799777507781982421875) * _664)) * _664)) * _664);
                float2 _681 = _678 * _678;
                float2 _400 = float2(0.5) + ((_662 - (_662 / (_681 * _681))) * 0.5);
                float _404 = _727 * _727;
                _727 += _322;
                _726 += (((_400.y - _400.x) * (exp(_404 * _337) * _342)) * _322);
                _725++;
                continue;
            }
            _729 = fast::clamp(_726, 0.0, 1.0);
        }
        float _730;
        if (_217)
        {
            _730 = 1.0 - _729;
        }
        else
        {
            _730 = _729;
        }
        float _441 = ((_138._m0[in.m_131]._m3.w * _730) * _734) * _742;
        out.m_210 = float4(_138._m0[in.m_131]._m3.xyz * _441, _441);
        break;
    } while(false);
    return out;
}
