#include <metal_stdlib>
#include <simd/simd.h>

using namespace metal;

struct _391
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

struct _393
{
    _391 _m0[1];
};

struct main0_out
{
    float4 m_472 [[color(0)]];
};

struct main0_in
{
    uint m_399 [[user(locn3)]];
};

fragment main0_out main0(main0_in in [[stage_in]], const device _393& _395 [[buffer(0)]], texture2d<float> _513 [[texture(0)]], texture2d<float> _593 [[texture(1)]], sampler _513Smplr [[sampler(0)]], sampler _593Smplr [[sampler(1)]], float4 gl_FragCoord [[position]])
{
    main0_out out = {};
    do
    {
        float4 _453 = abs(_395._m0[in.m_399]._m1);
        float2 _725 = _395._m0[in.m_399]._m0.zw * 0.5;
        float2 _731 = (gl_FragCoord.xy - _395._m0[in.m_399]._m0.xy) - _725;
        float _733 = _731.x;
        bool _734 = _733 < 0.0;
        float _1208;
        if (_734)
        {
            float _1207;
            if (_731.y < 0.0)
            {
                _1207 = _453.x;
            }
            else
            {
                _1207 = _453.w;
            }
            _1208 = _1207;
        }
        else
        {
            float _1206;
            if (_731.y < 0.0)
            {
                _1206 = _453.y;
            }
            else
            {
                _1206 = _453.z;
            }
            _1208 = _1206;
        }
        float2 _762 = abs(_731);
        float2 _767 = (_762 - _725) + float2(_1208);
        float _779 = (length(fast::max(_767, float2(0.0))) + fast::min(fast::max(_767.x, _767.y), 0.0)) - _1208;
        float _466 = fast::clamp(0.5 - _779, 0.0, 1.0);
        if (_466 <= 0.0)
        {
            out.m_472 = float4(0.0);
            break;
        }
        float _1212;
        if (_395._m0[in.m_399]._m12.w < 0.5)
        {
            float4 _485 = abs(_395._m0[in.m_399]._m9);
            float2 _791 = _395._m0[in.m_399]._m8.zw * 0.5;
            float2 _797 = (gl_FragCoord.xy - _395._m0[in.m_399]._m8.xy) - _791;
            float _1211;
            if (_797.x < 0.0)
            {
                float _1210;
                if (_797.y < 0.0)
                {
                    _1210 = _485.x;
                }
                else
                {
                    _1210 = _485.w;
                }
                _1211 = _1210;
            }
            else
            {
                float _1209;
                if (_797.y < 0.0)
                {
                    _1209 = _485.y;
                }
                else
                {
                    _1209 = _485.z;
                }
                _1211 = _1209;
            }
            float2 _833 = (abs(_797) - _791) + float2(_1211);
            _1212 = fast::clamp(0.5 - ((length(fast::max(_833, float2(0.0))) + fast::min(fast::max(_833.x, _833.y), 0.0)) - _1211), 0.0, 1.0);
        }
        else
        {
            float _1213;
            if (_395._m0[in.m_399]._m12.w < 1.5)
            {
                _1213 = _513.sample(_513Smplr, ((gl_FragCoord.xy - _395._m0[in.m_399]._m8.xy) / _395._m0[in.m_399]._m8.zw), level(0.0)).w;
            }
            else
            {
                _1213 = 1.0;
            }
            _1212 = _1213;
        }
        float _524 = (_466 * _1212) * _395._m0[in.m_399]._m10.w;
        if (_524 <= 0.0)
        {
            out.m_472 = float4(0.0);
            break;
        }
        float _533 = fast::max(-_779, 0.0);
        bool _551 = _533 < _395._m0[in.m_399]._m2.x;
        bool _565;
        if (!_551)
        {
            bool _556 = _395._m0[in.m_399]._m2.z > 0.0;
            bool _564;
            if (_556)
            {
                _564 = _533 < (3.0 * _395._m0[in.m_399]._m2.w);
            }
            else
            {
                _564 = _556;
            }
            _565 = _564;
        }
        else
        {
            _565 = _551;
        }
        float2 _1219;
        float2 _1232;
        if (_565)
        {
            float2 _1217;
            do
            {
                float _1216;
                if (_734)
                {
                    float _1215;
                    if (_731.y < 0.0)
                    {
                        _1215 = _453.x;
                    }
                    else
                    {
                        _1215 = _453.w;
                    }
                    _1216 = _1215;
                }
                else
                {
                    float _1214;
                    if (_731.y < 0.0)
                    {
                        _1214 = _453.y;
                    }
                    else
                    {
                        _1214 = _453.z;
                    }
                    _1216 = _1214;
                }
                float2 _914 = _762 - (_725 - float2(fast::min(_1216 * 1.5, fast::min(_725.x, _725.y))));
                float _916 = _914.x;
                bool _917 = _916 > 0.0;
                bool _923;
                if (_917)
                {
                    _923 = _914.y > 0.0;
                }
                else
                {
                    _923 = _917;
                }
                if (_923)
                {
                    float2 _930 = sign(_731) * fast::max(_914, float2(0.0));
                    float _932 = _930.x;
                    float _937 = _930.y;
                    _1217 = _930 / float2(sqrt((_932 * _932) + (_937 * _937)));
                    break;
                }
                if (_916 > _914.y)
                {
                    _1217 = float2(sign(_733), 0.0);
                    break;
                }
                _1217 = float2(0.0, sign(_731.y));
                break;
            } while(false);
            float2 _1222;
            if (_551)
            {
                float _1218;
                do
                {
                    if ((_395._m0[in.m_399]._m2.x <= 0.0) || (_533 >= _395._m0[in.m_399]._m2.x))
                    {
                        _1218 = 0.0;
                        break;
                    }
                    float _992 = 1.0 - (fast::max(_533, 0.0) / _395._m0[in.m_399]._m2.x);
                    float _995 = _992 * _992;
                    float _999 = 1.0 - (_995 * _995);
                    float _1004 = sqrt(_999 * sqrt(_999));
                    float _1007 = _995 * _992;
                    float _1015 = sqrt((_1004 * _1004) + (_1007 * _1007));
                    float _1018 = _1007 / _1015;
                    float _1021 = _1004 / _1015;
                    float _1023 = _1018 * 0.666666686534881591796875;
                    float _1028 = sqrt(1.0 - (0.444444477558135986328125 * (_1018 * _1018)));
                    _1218 = (((_1018 * _1028) - (_1021 * _1023)) / ((_1021 * _1028) + (_1018 * _1023))) * 0.89442718029022216796875;
                    break;
                } while(false);
                _1222 = gl_FragCoord.xy - (_1217 * (_395._m0[in.m_399]._m2.y * _1218));
            }
            else
            {
                _1222 = gl_FragCoord.xy;
            }
            _1232 = _1217;
            _1219 = _1222;
        }
        else
        {
            _1232 = float2(0.0);
            _1219 = gl_FragCoord.xy;
        }
        float4 _624 = _593.sample(_593Smplr, (fast::clamp((_1219 - _395._m0[in.m_399]._m7.xy) / float2(_395._m0[in.m_399]._m10.z), float2(0.5), _395._m0[in.m_399]._m7.zw - float2(0.5)) * (float2(1.0) / float2(int2(_593.get_width(), _593.get_height())))), level(0.0));
        float _1066 = ((_624.x * 0.2125999927520751953125) + (_624.y * 0.715200006961822509765625)) + (_624.z * 0.072200000286102294921875);
        float _1069 = fast::max(1.0 - _1066, 0.0);
        float _1229;
        if (_395._m0[in.m_399]._m4.z == 2.0)
        {
            _1229 = _1069 * _1069;
        }
        else
        {
            float _1228;
            if (_395._m0[in.m_399]._m4.z == 1.0)
            {
                _1228 = _1069;
            }
            else
            {
                _1228 = powr(_1069, _395._m0[in.m_399]._m4.z);
            }
            _1229 = _1228;
        }
        float _1098 = _395._m0[in.m_399]._m4.y - _395._m0[in.m_399]._m4.x;
        float3 _1120 = fast::clamp(float3(_395._m0[in.m_399]._m4.x + (_1098 * (1.0 - _1229))) + ((_624.xyz - float3(_1066)) * (_1098 * _395._m0[in.m_399]._m4.w)), float3(0.0), float3(1.0));
        float3 _641 = _1120 + ((_395._m0[in.m_399]._m3.xyz - _1120) * _395._m0[in.m_399]._m3.w);
        bool _643 = _395._m0[in.m_399]._m2.z > 0.0;
        bool _650;
        if (_643)
        {
            _650 = _533 < (3.0 * _395._m0[in.m_399]._m2.w);
        }
        else
        {
            _650 = _643;
        }
        float3 _1239;
        if (_650)
        {
            float _656 = _533 / _395._m0[in.m_399]._m2.w;
            _1239 = _641 + ((float3(abs((_1232.x * _395._m0[in.m_399]._m5.x) + (_1232.y * _395._m0[in.m_399]._m5.y))) - _641) * (_395._m0[in.m_399]._m2.z * exp((-_656) * _656)));
        }
        else
        {
            _1239 = _641;
        }
        out.m_472 = float4(_1239 * _524, _524);
        break;
    } while(false);
    return out;
}
