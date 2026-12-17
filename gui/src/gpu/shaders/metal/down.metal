#include <metal_stdlib>
#include <simd/simd.h>

using namespace metal;

struct _11
{
    int2 _m0;
    int2 _m1;
    int2 _m2;
    int2 _m3;
    int _m4;
    int _m5;
    float _m6;
    int _m7;
};

struct main0_out
{
    float4 m_70 [[color(0)]];
};

fragment main0_out main0(constant _11& _13 [[buffer(0)]], texture2d<float> _77 [[texture(0)]], sampler _77Smplr [[sampler(0)]], float4 gl_FragCoord [[position]])
{
    main0_out out = {};
    do
    {
        int2 _31 = _13._m0 + (int2(gl_FragCoord.xy) * int2(_13._m4));
        if (_13._m4 == 1)
        {
            bool _46 = (_13._m7 & 1) != 0;
            bool _66;
            if (_46)
            {
                bool _55 = _31.x > _13._m1.x;
                bool _65;
                if (!_55)
                {
                    _65 = _31.y > _13._m1.y;
                }
                else
                {
                    _65 = _55;
                }
                _66 = _65;
            }
            else
            {
                _66 = _46;
            }
            if (_66)
            {
                out.m_70 = float4(0.0);
            }
            else
            {
                out.m_70 = _77.read(uint2((min(_31, _13._m1) - _13._m2)), 0);
            }
            break;
        }
        int _92 = _13._m7 & 1;
        bool _93 = _92 == 0;
        bool _99;
        if (_93)
        {
            _99 = (_13._m4 & 1) == 0;
        }
        else
        {
            _99 = _93;
        }
        bool _107;
        if (_99)
        {
            _107 = _31.x >= _13._m2.x;
        }
        else
        {
            _107 = _99;
        }
        bool _115;
        if (_107)
        {
            _115 = _31.y >= _13._m2.y;
        }
        else
        {
            _115 = _107;
        }
        bool _126;
        if (_115)
        {
            _126 = ((_31.x + _13._m4) - 1) <= _13._m1.x;
        }
        else
        {
            _126 = _115;
        }
        bool _137;
        if (_126)
        {
            _137 = ((_31.y + _13._m4) - 1) <= _13._m1.y;
        }
        else
        {
            _137 = _126;
        }
        if (_137)
        {
            float2 _148 = float2(1.0) / float2(int2(_77.get_width(), _77.get_height()));
            float2 _154 = float2(_31 - _13._m2);
            int _159 = _13._m4 >> 1;
            float4 _321;
            _321 = float4(0.0);
            float4 _324;
            for (int _320 = 0; _320 < _159; _321 = _324, _320++)
            {
                float _180 = ((_154.y + float(_320 * 2)) + 1.0) * _148.y;
                _324 = _321;
                for (int _322 = 0; _322 < _159; )
                {
                    _324 += _77.sample(_77Smplr, float2(((_154.x + float(_322 * 2)) + 1.0) * _148.x, _180), level(0.0));
                    _322++;
                    continue;
                }
            }
            out.m_70 = _321 * (1.0 / float(_159 * _159));
            break;
        }
        float4 _311;
        _311 = float4(0.0);
        float4 _315;
        for (int _310 = 0; _310 < _13._m4; _311 = _315, _310++)
        {
            _315 = _311;
            float4 _328;
            for (int _312 = 0; _312 < _13._m4; _315 = _328, _312++)
            {
                int2 _244 = _31 + int2(_312, _310);
                bool _248 = _92 != 0;
                bool _265;
                if (_248)
                {
                    bool _255 = _244.x > _13._m1.x;
                    bool _264;
                    if (!_255)
                    {
                        _264 = _244.y > _13._m1.y;
                    }
                    else
                    {
                        _264 = _255;
                    }
                    _265 = _264;
                }
                else
                {
                    _265 = _248;
                }
                if (_265)
                {
                    _328 = _315;
                    continue;
                }
                _328 = _315 + _77.read(uint2((min(_244, _13._m1) - _13._m2)), 0);
            }
        }
        out.m_70 = _311 * (1.0 / float(_13._m4 * _13._m4));
        break;
    } while(false);
    return out;
}
