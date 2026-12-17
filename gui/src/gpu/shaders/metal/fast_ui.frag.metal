#include <metal_stdlib>
#include <simd/simd.h>

using namespace metal;

struct main0_out
{
    float4 m_182 [[color(0)]];
};

struct main0_in
{
    float2 m_139 [[user(locn0)]];
    float4 m_95 [[user(locn1), flat]];
    float4 m_115 [[user(locn2), flat]];
    float4 m_172 [[user(locn3), flat]];
    float4 m_144 [[user(locn4), flat]];
    float4 m_96 [[user(locn5), flat]];
};

fragment main0_out main0(main0_in in [[stage_in]], texture2d<float> _136 [[texture(0)]], sampler _136Smplr [[sampler(0)]], float4 gl_FragCoord [[position]])
{
    main0_out out = {};
    float _518;
    do
    {
        if (in.m_96.x <= 0.0)
        {
            float2 _339 = fast::clamp(fast::min(in.m_95.xy + in.m_95.zw, gl_FragCoord.xy + float2(0.5)) - fast::max(in.m_95.xy - in.m_95.zw, gl_FragCoord.xy - float2(0.5)), float2(0.0), float2(1.0));
            _518 = _339.x * _339.y;
            break;
        }
        float2 _356 = (abs(gl_FragCoord.xy - in.m_95.xy) - in.m_95.zw) + float2(in.m_96.x);
        _518 = fast::clamp(0.5 - ((length(fast::max(_356, float2(0.0))) + fast::min(fast::max(_356.x, _356.y), 0.0)) - in.m_96.x), 0.0, 1.0);
        break;
    } while(false);
    float _521;
    if (in.m_96.y >= 0.0)
    {
        float _519;
        do
        {
            if (in.m_96.y <= 0.0)
            {
                float2 _404 = fast::clamp(fast::min(in.m_115.xy + in.m_115.zw, gl_FragCoord.xy + float2(0.5)) - fast::max(in.m_115.xy - in.m_115.zw, gl_FragCoord.xy - float2(0.5)), float2(0.0), float2(1.0));
                _519 = _404.x * _404.y;
                break;
            }
            float2 _421 = (abs(gl_FragCoord.xy - in.m_115.xy) - in.m_115.zw) + float2(in.m_96.y);
            _519 = fast::clamp(0.5 - ((length(fast::max(_421, float2(0.0))) + fast::min(fast::max(_421.x, _421.y), 0.0)) - in.m_96.y), 0.0, 1.0);
            break;
        } while(false);
        _521 = in.m_96.w * _519;
    }
    else
    {
        _521 = in.m_96.w;
    }
    if (in.m_96.z < 0.0)
    {
        float4 _141 = _136.sample(_136Smplr, in.m_139, level(0.0));
        float _142 = _141.x;
        float _154 = (_142 * (in.m_144.x + 1.0)) / ((in.m_144.x * _142) + 1.0);
        float _180 = ((in.m_172.w * _518) * fast::clamp(_154 + ((_154 * (1.0 - _154)) * ((in.m_144.y * _154) + in.m_144.z)), 0.0, 1.0)) * _521;
        out.m_182 = float4(in.m_172.xyz * _180, _180);
    }
    else
    {
        if (in.m_96.z > 0.0)
        {
            float2 _207 = in.m_95.zw - float2(in.m_96.z);
            float _210 = _207.x;
            bool _211 = _210 > 0.0;
            bool _217;
            if (_211)
            {
                _217 = _207.y > 0.0;
            }
            else
            {
                _217 = _211;
            }
            float _523;
            if (_217)
            {
                float4 _228 = float4(in.m_95.xy, _210, _207.y);
                float _233 = fast::max(0.0, in.m_96.x - in.m_96.z);
                float _522;
                do
                {
                    if (_233 <= 0.0)
                    {
                        float2 _451 = _228.xy;
                        float2 _453 = _228.zw;
                        float2 _469 = fast::clamp(fast::min(_451 + _453, gl_FragCoord.xy + float2(0.5)) - fast::max(_451 - _453, gl_FragCoord.xy - float2(0.5)), float2(0.0), float2(1.0));
                        _522 = _469.x * _469.y;
                        break;
                    }
                    float2 _486 = (abs(gl_FragCoord.xy - _228.xy) - _228.zw) + float2(_233);
                    _522 = fast::clamp(0.5 - ((length(fast::max(_486, float2(0.0))) + fast::min(fast::max(_486.x, _486.y), 0.0)) - _233), 0.0, 1.0);
                    break;
                } while(false);
                _523 = _522;
            }
            else
            {
                _523 = 0.0;
            }
            float4 _273 = float4(in.m_144.xyz * in.m_144.w, in.m_144.w) * fast::clamp(_518 - _523, 0.0, 1.0);
            out.m_182 = (_273 + ((float4(in.m_172.xyz * in.m_172.w, in.m_172.w) * _518) * (1.0 - _273.w))) * _521;
        }
        else
        {
            float _290 = (in.m_172.w * _518) * _521;
            out.m_182 = float4(in.m_172.xyz * _290, _290);
        }
    }
    return out;
}
