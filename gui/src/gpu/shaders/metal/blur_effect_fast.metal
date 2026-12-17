#include <metal_stdlib>
#include <simd/simd.h>

using namespace metal;

struct _96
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

struct _98
{
    _96 _m0[1];
};

struct main0_out
{
    float4 m_176 [[color(0)]];
};

struct main0_in
{
    uint m_104 [[user(locn3)]];
};

fragment main0_out main0(main0_in in [[stage_in]], const device _98& _100 [[buffer(0)]], texture2d<float> _218 [[texture(0)]], texture2d<float> _310 [[texture(1)]], sampler _218Smplr [[sampler(0)]], sampler _310Smplr [[sampler(1)]], float4 gl_FragCoord [[position]])
{
    main0_out out = {};
    do
    {
        float4 _158 = abs(_100._m0[in.m_104]._m1);
        float2 _429 = _100._m0[in.m_104]._m0.zw * 0.5;
        float2 _435 = (gl_FragCoord.xy - _100._m0[in.m_104]._m0.xy) - _429;
        float _629;
        if (_435.x < 0.0)
        {
            float _628;
            if (_435.y < 0.0)
            {
                _628 = _158.x;
            }
            else
            {
                _628 = _158.w;
            }
            _629 = _628;
        }
        else
        {
            float _627;
            if (_435.y < 0.0)
            {
                _627 = _158.y;
            }
            else
            {
                _627 = _158.z;
            }
            _629 = _627;
        }
        float2 _471 = (abs(_435) - _429) + float2(_629);
        float _170 = fast::clamp(0.5 - ((length(fast::max(_471, float2(0.0))) + fast::min(fast::max(_471.x, _471.y), 0.0)) - _629), 0.0, 1.0);
        if (_170 <= 0.0)
        {
            out.m_176 = float4(0.0);
            break;
        }
        float _635;
        if (_100._m0[in.m_104]._m12.w < 0.5)
        {
            float4 _189 = abs(_100._m0[in.m_104]._m9);
            float2 _495 = _100._m0[in.m_104]._m8.zw * 0.5;
            float2 _501 = (gl_FragCoord.xy - _100._m0[in.m_104]._m8.xy) - _495;
            float _632;
            if (_501.x < 0.0)
            {
                float _631;
                if (_501.y < 0.0)
                {
                    _631 = _189.x;
                }
                else
                {
                    _631 = _189.w;
                }
                _632 = _631;
            }
            else
            {
                float _630;
                if (_501.y < 0.0)
                {
                    _630 = _189.y;
                }
                else
                {
                    _630 = _189.z;
                }
                _632 = _630;
            }
            float2 _537 = (abs(_501) - _495) + float2(_632);
            _635 = fast::clamp(0.5 - ((length(fast::max(_537, float2(0.0))) + fast::min(fast::max(_537.x, _537.y), 0.0)) - _632), 0.0, 1.0);
        }
        else
        {
            float _636;
            if (_100._m0[in.m_104]._m12.w < 1.5)
            {
                _636 = _218.sample(_218Smplr, ((gl_FragCoord.xy - _100._m0[in.m_104]._m8.xy) / _100._m0[in.m_104]._m8.zw), level(0.0)).w;
            }
            else
            {
                _636 = 1.0;
            }
            _635 = _636;
        }
        float2 _230 = _100._m0[in.m_104]._m2.zw - _100._m0[in.m_104]._m2.xy;
        float _233 = _230.x;
        float _238 = _230.y;
        float _242 = (_233 * _233) + (_238 * _238);
        float _633;
        if (_242 > 0.0)
        {
            _633 = fast::clamp((((gl_FragCoord.x - _100._m0[in.m_104]._m2.x) * _233) + ((gl_FragCoord.y - _100._m0[in.m_104]._m2.y) * _238)) / fast::max(_242, 9.9999997473787516355514526367188e-05), 0.0, 1.0);
        }
        else
        {
            _633 = 1.0;
        }
        float _303 = ((_170 * _635) * _100._m0[in.m_104]._m10.w) * fast::clamp((((_100._m0[in.m_104]._m3.x * (1.0 - _633)) + (_100._m0[in.m_104]._m3.y * _633)) - _100._m0[in.m_104]._m3.z) / (_100._m0[in.m_104]._m3.w - _100._m0[in.m_104]._m3.z), 0.0, 1.0);
        if (_303 <= 0.0)
        {
            out.m_176 = float4(0.0);
            break;
        }
        float4 _341 = _310.sample(_310Smplr, (fast::clamp((gl_FragCoord.xy - _100._m0[in.m_104]._m7.xy) / float2(_100._m0[in.m_104]._m10.z), float2(0.5), _100._m0[in.m_104]._m7.zw - float2(0.5)) * (float2(1.0) / float2(int2(_310.get_width(), _310.get_height())))), level(0.0));
        float3 _361 = float3(((_341.x * 0.2125999927520751953125) + (_341.y * 0.715200006961822509765625)) + (_341.z * 0.072200000286102294921875));
        float _375 = _341.w;
        float3 _384 = fast::clamp((_361 + ((_341.xyz - _361) * (1.0 + _100._m0[in.m_104]._m4.x))) + float3(_100._m0[in.m_104]._m4.y * _375), float3(0.0), float3(_375));
        float4 _621 = _341;
        _621.x = _384.x;
        _621.y = _384.y;
        _621.z = _384.z;
        out.m_176 = (_621 + ((float4(_100._m0[in.m_104]._m5.xyz, 1.0) - _621) * _100._m0[in.m_104]._m4.z)) * _303;
        break;
    } while(false);
    return out;
}
