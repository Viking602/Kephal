#include <metal_stdlib>
#include <simd/simd.h>

using namespace metal;

struct _20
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
    float4 m_193 [[color(0)]];
};

fragment main0_out main0(constant _20& _22 [[buffer(0)]], texture2d<float> _51 [[texture(0)]], sampler _51Smplr [[sampler(0)]], float4 gl_FragCoord [[position]])
{
    main0_out out = {};
    do
    {
        int2 _17 = int2(gl_FragCoord.xy);
        bool _34 = (_22._m7 & 1) == 0;
        bool _43;
        if (_34)
        {
            _43 = _22._m6 > 0.0;
        }
        else
        {
            _43 = _34;
        }
        if (_43)
        {
            float2 _55 = float2(int2(_51.get_width(), _51.get_height()));
            float2 _60 = float2(1.0) / _55;
            float2 _65 = float2(0.5) / _55;
            float2 _73 = (float2(_22._m1) + float2(0.5)) * _60;
            float2 _79 = (float2(_17) + float2(0.5)) * _60;
            float2 _86 = float2(_22._m3) * _60;
            float _108 = exp((-0.5) / (_22._m6 * _22._m6));
            float _112 = _108 * _108;
            float4 _487;
            float _488;
            _488 = 1.0;
            _487 = _51.read(uint2(clamp(_17, int2(0), _22._m1)), 0);
            float4 _183;
            float _188;
            float _528;
            float _529;
            int _486 = 1;
            float _489 = _108;
            float _490 = 1.0;
            for (; _486 <= _22._m5; _490 = _529, _489 = _528, _488 = _188, _487 = _183, _486 += 2)
            {
                float _124 = _490 * _489;
                float _127 = _489 * _112;
                float _491;
                if ((_486 + 1) <= _22._m5)
                {
                    float _139 = _124 * _127;
                    _529 = _139;
                    _528 = _127 * _112;
                    _491 = _139;
                }
                else
                {
                    _529 = _124;
                    _528 = _127;
                    _491 = 0.0;
                }
                float _147 = _124 + _491;
                float2 _158 = _86 * (float(_486) + (_491 / _147));
                _183 = _487 + ((_51.sample(_51Smplr, fast::clamp(_79 + _158, _65, _73), level(0.0)) + _51.sample(_51Smplr, fast::clamp(_79 - _158, _65, _73), level(0.0))) * _147);
                _188 = _488 + (2.0 * _147);
            }
            out.m_193 = _487 * (1.0 / _488);
            break;
        }
        bool _206 = _22._m6 > 0.0;
        float _426;
        if (_206)
        {
            _426 = exp((-0.5) / (_22._m6 * _22._m6));
        }
        else
        {
            _426 = 1.0;
        }
        float _225 = _426 * _426;
        bool _230 = !_34;
        bool _261;
        if (_230)
        {
            int _236 = _17.x;
            bool _237 = _236 >= 0;
            bool _244;
            if (_237)
            {
                _244 = _17.y >= 0;
            }
            else
            {
                _244 = _237;
            }
            bool _252;
            if (_244)
            {
                _252 = _236 <= _22._m1.x;
            }
            else
            {
                _252 = _244;
            }
            bool _260;
            if (_252)
            {
                _260 = _17.y <= _22._m1.y;
            }
            else
            {
                _260 = _252;
            }
            _261 = _260;
        }
        else
        {
            _261 = _34;
        }
        float4 _429;
        if (_261)
        {
            _429 = _51.read(uint2(clamp(_17, int2(0), _22._m1)), 0);
        }
        else
        {
            _429 = float4(0.0);
        }
        float4 _428;
        float _435;
        _435 = 1.0;
        _428 = _429;
        float _294;
        float4 _495;
        float _510;
        float _521;
        int _427 = 1;
        float _441 = _426;
        float _447 = 1.0;
        for (; _427 <= _22._m5; _447 = _521, _441 = _510, _435 = _294, _428 = _495, _427++)
        {
            float _454;
            if (_206)
            {
                float _286 = _447 * _441;
                _521 = _286;
                _510 = _441 * _225;
                _454 = _286;
            }
            else
            {
                _521 = _447;
                _510 = _441;
                _454 = 1.0;
            }
            _294 = _435 + (2.0 * _454);
            int2 _301 = _22._m3 * int2(_427);
            int2 _302 = _17 + _301;
            bool _335;
            if (_230)
            {
                int _311 = _302.x;
                bool _312 = _311 >= 0;
                bool _318;
                if (_312)
                {
                    _318 = _302.y >= 0;
                }
                else
                {
                    _318 = _312;
                }
                bool _326;
                if (_318)
                {
                    _326 = _311 <= _22._m1.x;
                }
                else
                {
                    _326 = _318;
                }
                bool _334;
                if (_326)
                {
                    _334 = _302.y <= _22._m1.y;
                }
                else
                {
                    _334 = _326;
                }
                _335 = _334;
            }
            else
            {
                _335 = _34;
            }
            float4 _477;
            if (_335)
            {
                _477 = _428 + (_51.read(uint2(clamp(_302, int2(0), _22._m1)), 0) * _454);
            }
            else
            {
                _477 = _428;
            }
            int2 _356 = _17 - _301;
            bool _389;
            if (_230)
            {
                int _365 = _356.x;
                bool _366 = _365 >= 0;
                bool _372;
                if (_366)
                {
                    _372 = _356.y >= 0;
                }
                else
                {
                    _372 = _366;
                }
                bool _380;
                if (_372)
                {
                    _380 = _365 <= _22._m1.x;
                }
                else
                {
                    _380 = _372;
                }
                bool _388;
                if (_380)
                {
                    _388 = _356.y <= _22._m1.y;
                }
                else
                {
                    _388 = _380;
                }
                _389 = _388;
            }
            else
            {
                _389 = _34;
            }
            if (_389)
            {
                _495 = _477 + (_51.read(uint2(clamp(_356, int2(0), _22._m1)), 0) * _454);
            }
            else
            {
                _495 = _477;
            }
        }
        out.m_193 = _428 * (1.0 / _435);
        break;
    } while(false);
    return out;
}
