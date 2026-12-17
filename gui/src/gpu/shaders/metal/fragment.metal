#pragma clang diagnostic ignored "-Wmissing-prototypes"
#pragma clang diagnostic ignored "-Wmissing-braces"

#include <metal_stdlib>
#include <simd/simd.h>

using namespace metal;

template<typename T, size_t Num>
struct spvUnsafeArray
{
    T elements[Num ? Num : 1];

    thread T& operator [] (size_t pos) thread
    {
        return elements[pos];
    }
    constexpr const thread T& operator [] (size_t pos) const thread
    {
        return elements[pos];
    }

    device T& operator [] (size_t pos) device
    {
        return elements[pos];
    }
    constexpr const device T& operator [] (size_t pos) const device
    {
        return elements[pos];
    }

    constexpr const constant T& operator [] (size_t pos) const constant
    {
        return elements[pos];
    }

    threadgroup T& operator [] (size_t pos) threadgroup
    {
        return elements[pos];
    }
    constexpr const threadgroup T& operator [] (size_t pos) const threadgroup
    {
        return elements[pos];
    }
};

struct _22
{
    float _m0;
    float _m1;
    float _m2;
    float _m3;
    float _m4;
};

struct _76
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

struct _79
{
    float2 _m0;
    float3 _m1;
    float3 _m2;
    float3 _m3;
    short _m4;
};

constant bool _893_tmp [[function_constant(1)]];
constant bool _893 = is_function_constant_defined(_893_tmp) ? _893_tmp : true;
constant bool _976 = (!_893);
constant bool _1075_tmp [[function_constant(0)]];
constant bool _1075 = is_function_constant_defined(_1075_tmp) ? _1075_tmp : true;
constant bool _1076 = (!_1075);
constant bool _1185 = (!_1075);

struct _2378
{
    float4 _m0[1];
};

struct _3008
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

struct _3010
{
    _3008 _m0[1];
};

constant bool _3077_tmp [[function_constant(2)]];
constant bool _3077 = is_function_constant_defined(_3077_tmp) ? _3077_tmp : true;
constant bool _3080_tmp [[function_constant(3)]];
constant bool _3080 = is_function_constant_defined(_3080_tmp) ? _3080_tmp : true;
constant bool _3081 = (_1075 || _3080);
constant bool _3082_tmp [[function_constant(4)]];
constant bool _3082 = is_function_constant_defined(_3082_tmp) ? _3082_tmp : true;
constant bool _3083 = (_3081 || _3082);
constant bool _3084_tmp [[function_constant(5)]];
constant bool _3084 = is_function_constant_defined(_3084_tmp) ? _3084_tmp : true;
constant bool _3085 = (_3083 || _3084);
constant bool _3086_tmp [[function_constant(6)]];
constant bool _3086 = is_function_constant_defined(_3086_tmp) ? _3086_tmp : true;
constant bool _3087 = (_3085 || _3086);
constant bool _3088_tmp [[function_constant(7)]];
constant bool _3088 = is_function_constant_defined(_3088_tmp) ? _3088_tmp : true;
constant bool _3089 = (_3087 || _3088);
constant bool _3090 = (!_3089);

struct _3142
{
    float4 _m0;
};

struct main0_out
{
    float4 m_3800 [[color(0)]];
};

struct main0_in
{
    float2 m_3051 [[user(locn0)]];
    float3 m_1117 [[user(locn1)]];
    float2 m_3068 [[user(locn2)]];
    uint m_3014 [[user(locn3)]];
};

static inline __attribute__((always_inline))
float4 _127(thread const float4& _126)
{
    return float4(_126.xyz * _126.w, _126.w);
}

static inline __attribute__((always_inline))
_22 _29(thread const float& _24, thread const float& _25, thread const float& _26, thread const float& _27, thread const float& _28)
{
    _22 _299;
    _299._m0 = _24;
    _299._m1 = 1.52866494655609130859375 * _24;
    _299._m3 = fast::clamp((1.52866494655609130859375 - (_27 / fast::max(_24 + _25, 9.9999999747524270787835121154785e-07))) / 0.528665006160736083984375, 0.0, 1.0);
    _299._m4 = fast::clamp((1.52866494655609130859375 - (_28 / fast::max(_24 + _26, 9.9999999747524270787835121154785e-07))) / 0.528665006160736083984375, 0.0, 1.0);
    _299._m2 = _299._m1 + ((_24 - _299._m1) * fast::max(_299._m3, _299._m4));
    return _299;
}

static inline __attribute__((always_inline))
float _36(thread const _22& _33, thread const float& _34, thread const float& _35)
{
    float2 _351 = fast::max(float2(0.0), float2(1.0) - (float2(_34, _35) / float2(_33._m1)));
    float _362 = length(_351);
    float _365 = fast::max(_351.x, _351.y);
    float _374;
    if (_365 > 0.0)
    {
        _374 = fast::min(fast::min(_351.x, _351.y) / _365, 1.0);
    }
    else
    {
        _374 = 0.0;
    }
    float _371 = _374;
    float _387 = ((((((((-0.9260540008544921875) * _371) + 3.1560099124908447265625) * _371) - 3.6412200927734375) * _371) + 1.26803004741668701171875) * _371) + 0.2685309946537017822265625;
    float _405 = (_362 + 1.0) - (1.0 / (1.0 - (((_371 * _371) * fast::min(_362, 1.0)) * _387)));
    float _419 = (length(fast::max(float2(0.0), (_351 * 1.52866494655609130859375) - float2(0.528665006160736083984375))) * 0.6541659832000732421875) + 0.3458339869976043701171875;
    float _430 = (_351.y > _351.x) ? 1.0 : (-1.0);
    float _438 = fast::clamp((0.5 - _430) + (_430 * _371), 0.0, 1.0);
    float _446 = _405 + ((_419 - _405) * _33._m3);
    float _455 = _405 + ((_419 - _405) * _33._m4);
    return fast::min(fast::max(_33._m2 - _34, _33._m2 - _35), 0.0) + (_33._m1 * ((_446 + ((_455 - _446) * _438)) - 1.0));
}

static inline __attribute__((always_inline))
float _59(thread const float2& _55, thread const float4& _56, thread const spvUnsafeArray<_22, 4>& _57, thread bool& _58)
{
    float4 _659 = float4(_55 - _56.xy, (_56.xy + _56.zw) - _55);
    float4 _676 = _659.xzzx;
    float4 _679 = _659.yyww;
    float _682 = fast::max(fast::max(-_659.x, -_659.y), fast::max(-_659.z, -_659.w));
    _58 = false;
    for (int _699 = 0; _699 < 4; _699++)
    {
        bool _710 = _57[_699]._m0 > 0.0;
        bool _720;
        if (_710)
        {
            _720 = _676[_699] < _57[_699]._m1;
        }
        else
        {
            _720 = _710;
        }
        bool _730;
        if (_720)
        {
            _730 = _679[_699] < _57[_699]._m1;
        }
        else
        {
            _730 = _720;
        }
        if (_730)
        {
            _22 _737 = _57[_699];
            float _740 = _676[_699];
            float _743 = _679[_699];
            _682 = fast::max(_682, _36(_737, _740, _743));
            _58 = true;
        }
    }
    return _682;
}

static inline __attribute__((always_inline))
float _46(thread const float2& _44, thread const float4& _45)
{
    float2 _632 = fast::clamp(fast::min(_45.xy + _45.zw, _44 + float2(0.5)) - fast::max(_45.xy, _44 - float2(0.5)), float2(0.0), float2(1.0));
    return _632.x * _632.y;
}

static inline __attribute__((always_inline))
float _64(thread const float2& _61, thread const float4& _62, thread const float4& _63)
{
    float _755 = _63.x;
    float _758 = _63.y;
    float _761 = _63.w;
    float _764 = _62.z;
    float _767 = _62.w;
    float _771 = _63.y;
    float _774 = _63.x;
    float _777 = _63.z;
    float _780 = _62.z;
    float _783 = _62.w;
    float _787 = _63.z;
    float _790 = _63.w;
    float _793 = _63.y;
    float _796 = _62.z;
    float _799 = _62.w;
    float _803 = _63.w;
    float _806 = _63.z;
    float _809 = _63.x;
    float _812 = _62.z;
    float _815 = _62.w;
    spvUnsafeArray<_22, 4> _819 = spvUnsafeArray<_22, 4>({ _29(_755, _758, _761, _764, _767), _29(_771, _774, _777, _780, _783), _29(_787, _790, _793, _796, _799), _29(_803, _806, _809, _812, _815) });
    spvUnsafeArray<_22, 4> _754 = _819;
    float2 _822 = _61;
    float4 _824 = _62;
    spvUnsafeArray<_22, 4> _826 = _754;
    bool _828;
    float _829 = _59(_822, _824, _826, _828);
    bool _821 = _828;
    float _820 = _829;
    if (!_821)
    {
        float2 _835 = _61;
        float4 _837 = _62;
        return _46(_835, _837);
    }
    if (abs(_820) > 2.0)
    {
        return float(_820 < 0.0);
    }
    float2 _856 = _61 + float2(0.0625, 0.0);
    float4 _857 = _62;
    spvUnsafeArray<_22, 4> _859 = _754;
    bool _861;
    float _862 = _59(_856, _857, _859, _861);
    bool _855 = _861;
    float _850 = _862;
    float2 _868 = _61 + float2(0.0, 0.0625);
    float4 _869 = _62;
    spvUnsafeArray<_22, 4> _871 = _754;
    bool _873;
    float _874 = _59(_868, _869, _871, _873);
    _855 = _873;
    float _864 = _874;
    return fast::clamp(0.5 - ((_820 * 0.0625) / fast::max(abs(_850 - _820) + abs(_864 - _820), 9.9999999747524270787835121154785e-07)), 0.0, 1.0);
}

static inline __attribute__((always_inline))
float _15(thread const float2& _12, thread const float4& _13, thread const float4& _14)
{
    float2 _220 = _13.zw * 0.5;
    float2 _225 = (_12 - _13.xy) - _220;
    float _238;
    if (_225.x < 0.0)
    {
        float _245;
        if (_225.y < 0.0)
        {
            _245 = _14.x;
        }
        else
        {
            _245 = _14.w;
        }
        _238 = _245;
    }
    else
    {
        float _259;
        if (_225.y < 0.0)
        {
            _259 = _14.y;
        }
        else
        {
            _259 = _14.z;
        }
        _238 = _259;
    }
    float _232 = _238;
    float2 _270 = (abs(_225) - _220) + float2(_232);
    return (length(fast::max(_270, float2(0.0))) + fast::min(fast::max(_270.x, _270.y), 0.0)) - _232;
}

static inline __attribute__((always_inline))
float _20(thread const float& _19)
{
    return fast::clamp(0.5 - _19, 0.0, 1.0);
}

static inline __attribute__((always_inline))
float _69(thread const float2& _66, thread const float4& _67, thread const float4& _68)
{
    bool _901;
    if (_893)
    {
        _901 = any(_68 < float4(0.0));
    }
    else
    {
        _901 = _893;
    }
    if (_901)
    {
        float2 _906 = _66;
        float4 _908 = _67;
        float4 _910 = -_68;
        return _64(_906, _908, _910);
    }
    float2 _913 = (_66 - _67.xy) - (_67.zw * 0.5);
    float _926;
    if (_913.x < 0.0)
    {
        float _932;
        if (_913.y < 0.0)
        {
            _932 = _68.x;
        }
        else
        {
            _932 = _68.w;
        }
        _926 = _932;
    }
    else
    {
        float _945;
        if (_913.y < 0.0)
        {
            _945 = _68.y;
        }
        else
        {
            _945 = _68.z;
        }
        _926 = _945;
    }
    float _922 = _926;
    if (_922 > 0.0)
    {
        float2 _959 = _66;
        float4 _961 = _67;
        float4 _963 = _68;
        float _966 = _15(_959, _961, _963);
        return _20(_966);
    }
    float2 _969 = _66;
    float4 _971 = _67;
    return _46(_969, _971);
}

static inline __attribute__((always_inline))
_79 _82(thread const _76& _81, thread float4& gl_FragCoord, thread float3& _1117)
{
    bool _1084;
    if (!_1076)
    {
        _1084 = _81._m11.w < 0.5;
    }
    else
    {
        _1084 = _1076;
    }
    _79 _1087;
    if (_1084)
    {
        _1087._m0 = gl_FragCoord.xy;
        _1087._m3 = float3(0.0);
        _1087._m2 = float3(0.0);
        _1087._m1 = float3(0.0);
        _1087._m4 = short(false);
        return _1087;
    }
    _1087._m4 = short(any(_81._m13.xy != float2(0.0)));
    float2 _1110;
    if (bool(_1087._m4))
    {
        _1110 = gl_FragCoord.xy;
    }
    else
    {
        _1110 = _1117.xy / float2(_1117.z);
    }
    _1087._m0 = _1110;
    float3 _1127 = _81._m11.xyz;
    float3 _1131 = _81._m12.xyz;
    float3 _1136 = float3(_81._m13.xy, 1.0 - (2.0 * _81._m13.z));
    _1087._m1 = cross(_1131, _1136);
    _1087._m2 = cross(_1136, _1127);
    _1087._m3 = cross(_1127, _1131);
    return _1087;
}

static inline __attribute__((always_inline))
float2 _88(thread const _79& _86, thread const float2& _87)
{
    float3 _1162 = ((_86._m1 * _87.x) + (_86._m2 * _87.y)) + _86._m3;
    return _1162.xy / float2(_1162.z);
}

static inline __attribute__((always_inline))
float _74(thread const float2& _71, thread const float4& _72, thread float4& _73)
{
    bool _984;
    if (!_976)
    {
        _984 = !any(_73 < float4(0.0));
    }
    else
    {
        _984 = _976;
    }
    if (_984)
    {
        float2 _987 = _71;
        float4 _989 = _72;
        float4 _991 = _73;
        return _15(_987, _989, _991);
    }
    _73 = abs(_73);
    float _998 = _73.x;
    float _1001 = _73.y;
    float _1004 = _73.w;
    float _1007 = _72.z;
    float _1010 = _72.w;
    float _1014 = _73.y;
    float _1017 = _73.x;
    float _1020 = _73.z;
    float _1023 = _72.z;
    float _1026 = _72.w;
    float _1030 = _73.z;
    float _1033 = _73.w;
    float _1036 = _73.y;
    float _1039 = _72.z;
    float _1042 = _72.w;
    float _1046 = _73.w;
    float _1049 = _73.z;
    float _1052 = _73.x;
    float _1055 = _72.z;
    float _1058 = _72.w;
    spvUnsafeArray<_22, 4> _1062 = spvUnsafeArray<_22, 4>({ _29(_998, _1001, _1004, _1007, _1010), _29(_1014, _1017, _1020, _1023, _1026), _29(_1030, _1033, _1036, _1039, _1042), _29(_1046, _1049, _1052, _1055, _1058) });
    spvUnsafeArray<_22, 4> _997 = _1062;
    float2 _1064 = _71;
    float4 _1066 = _72;
    spvUnsafeArray<_22, 4> _1068 = _997;
    bool _1070;
    float _1071 = _59(_1064, _1066, _1068, _1070);
    bool _1063 = _1070;
    return _1071;
}

static inline __attribute__((always_inline))
float _96(thread float2& _91, thread const float4& _92, thread const float4& _93, thread const float& _94, thread const _79& _95, thread float2& _1201, thread float2& _1204)
{
    if (_1185 || (_94 < 0.5))
    {
        float2 _1191 = _91;
        float4 _1193 = _92;
        float4 _1195 = _93;
        return _69(_1191, _1193, _1195);
    }
    float2 _1199 = _1201;
    float2 _1203 = _1204;
    if (bool(_95._m4))
    {
        _79 _1210 = _95;
        float2 _1212 = _95._m0;
        _91 = _88(_1210, _1212);
        _79 _1220 = _95;
        float2 _1222 = _95._m0 + float2(0.5);
        _1199 = _88(_1220, _1222) - _91;
        _79 _1231 = _95;
        float2 _1233 = _95._m0 + float2(0.5, -0.5);
        _1203 = _88(_1231, _1233) - _91;
        float _1237 = fast::max(abs(_1199.x) + abs(_1199.y), abs(_1203.x) + abs(_1203.y)) * 2.0;
        float2 _1255 = _91;
        float4 _1257 = _92;
        float4 _1259 = _93;
        float _1261 = _74(_1255, _1257, _1259);
        float _1254 = _1261;
        if (_1254 < (-_1237))
        {
            return 1.0;
        }
        if (_1254 > _1237)
        {
            return 0.0;
        }
        float _1275 = 0.0;
        for (int _1276 = 0; _1276 < 4; _1276++)
        {
            for (int _1284 = 0; _1284 < 4; _1284++)
            {
                _79 _1308 = _95;
                float2 _1310 = _95._m0 + float2(((float(_1284) + 0.5) / 4.0) - 0.5, ((float(_1276) + 0.5) / 4.0) - 0.5);
                float2 _1292 = _88(_1308, _1310);
                float2 _1312 = _1292;
                float4 _1314 = _92;
                float4 _1316 = _93;
                float _1318 = _74(_1312, _1314, _1316);
                _1275 += float(_1318 <= 0.0);
            }
        }
        return _1275 / 16.0;
    }
    float2 _1331 = (_1199 + _1203) * 0.5;
    float2 _1336 = (_1199 - _1203) * 0.5;
    float _1341 = fast::max(abs(_1331.x) + abs(_1331.y), abs(_1336.x) + abs(_1336.y)) * 2.0;
    float2 _1359 = _91;
    float4 _1361 = _92;
    float4 _1363 = _93;
    float _1365 = _74(_1359, _1361, _1363);
    float _1358 = _1365;
    if (_1358 < (-_1341))
    {
        return 1.0;
    }
    if (_1358 > _1341)
    {
        return 0.0;
    }
    float _1379 = 0.0;
    for (int _1380 = 0; _1380 < 4; _1380++)
    {
        for (int _1388 = 0; _1388 < 4; _1388++)
        {
            float2 _1396 = (_91 + (_1199 * (((float(_1388) + 0.5) / 4.0) - 0.5))) + (_1203 * (((float(_1380) + 0.5) / 4.0) - 0.5));
            float2 _1414 = _1396;
            float4 _1416 = _92;
            float4 _1418 = _93;
            float _1420 = _74(_1414, _1416, _1418);
            _1379 += float(_1420 <= 0.0);
        }
    }
    return _1379 / 16.0;
}

static inline __attribute__((always_inline))
float3 _187(thread const float3& _186)
{
    float3 _2143 = abs(_186);
    return sign(_186) * select((powr(_2143, float3(0.4166666567325592041015625)) * 1.05499994754791259765625) - float3(0.054999999701976776123046875), _2143 * 12.9200000762939453125, _2143 <= float3(0.003130800090730190277099609375));
}

static inline __attribute__((always_inline))
float3 _196(thread const float3& _195)
{
    float3 _2270 = float3((_195.x + (0.3963377773761749267578125 * _195.y)) + (0.21580375730991363525390625 * _195.z), (_195.x - (0.1055613458156585693359375 * _195.y)) - (0.06385417282581329345703125 * _195.z), (_195.x - (0.089484177529811859130859375 * _195.y)) - (1.2914855480194091796875 * _195.z));
    _2270 = (_2270 * _2270) * _2270;
    float3 _2356 = float3(((4.076741695404052734375 * _2270.x) - (3.30771160125732421875 * _2270.y)) + (0.2309699356555938720703125 * _2270.z), (((-1.26843798160552978515625) * _2270.x) + (2.60975742340087890625 * _2270.y)) - (0.341319382190704345703125 * _2270.z), (((-0.0041960864327847957611083984375) * _2270.x) - (0.70341861248016357421875 * _2270.y)) + (1.7076146602630615234375 * _2270.z));
    return _187(_2356);
}

static inline __attribute__((always_inline))
float4 _203(thread const float4& _199, thread const float& _200, thread const bool& _201, thread const bool& _202, const device _2378& _2380)
{
    int _2360 = int(_199.x);
    int _2364 = int(_199.y);
    if (_2364 <= 0)
    {
        return float4(0.0);
    }
    int _2373 = 2 * _2360;
    float4 _2376 = _2380._m0[_2373];
    float4 _2385 = _2380._m0[_2373 + 1];
    if (_200 <= _2385.x)
    {
        float4 _2396 = _2376;
        return _127(_2396);
    }
    _2373 = 2 * ((_2360 + _2364) - 1);
    float4 _2405 = _2380._m0[_2373];
    float4 _2409 = _2380._m0[_2373 + 1];
    if (_200 >= _2409.x)
    {
        float4 _2420 = _2405;
        return _127(_2420);
    }
    float4 _2424 = _2405;
    float4 _2426 = _2409;
    for (int _2428 = 1; _2428 < (_2364 - 1); _2428++)
    {
        _2373 = 2 * (_2360 + _2428);
        float4 _2442 = _2380._m0[_2373];
        float4 _2446 = _2380._m0[_2373 + 1];
        if (_200 < _2446.x)
        {
            _2424 = _2442;
            _2426 = _2446;
            break;
        }
        _2376 = _2442;
        _2385 = _2446;
    }
    float _2464 = fast::clamp((_200 - _2385.x) / fast::max(_2426.x - _2385.x, 9.9999999747524270787835121154785e-07), 0.0, 1.0);
    float _2477 = mix(_2376.w, _2424.w, _2464);
    if (!_201)
    {
        return float4(mix(_2376.xyz * _2376.w, _2424.xyz * _2424.w, float3(_2464)), _2477);
    }
    if (_2477 <= 0.0)
    {
        return float4(0.0);
    }
    float3 _2529 = mix(_2385.yzw * _2376.w, _2426.yzw * _2424.w, float3(_2464)) / float3(_2477);
    float3 _2512 = _196(_2529);
    float3 _2532;
    if (_202)
    {
        _2532 = _2512;
    }
    else
    {
        _2532 = fast::clamp(_2512, float3(0.0), float3(1.0));
    }
    return float4(_2532 * _2477, _2477);
}

static inline __attribute__((always_inline))
float3 _184(thread const float3& _183)
{
    float3 _2115 = abs(_183);
    return sign(_183) * select(powr((_2115 + float3(0.054999999701976776123046875)) / float3(1.05499994754791259765625), float3(2.400000095367431640625)), _2115 / float3(12.9200000762939453125), _2115 <= float3(0.040449999272823333740234375));
}

static inline __attribute__((always_inline))
float3 _190(thread const float3& _189)
{
    return sign(_189) * powr(abs(_189), float3(0.3333333432674407958984375));
}

static inline __attribute__((always_inline))
float3 _193(thread const float3& _192)
{
    float3 _2176 = _192;
    float3 _2175 = _184(_2176);
    float3 _2223 = float3(((0.4122214615345001220703125 * _2175.x) + (0.536332547664642333984375 * _2175.y)) + (0.0514459945261478424072265625 * _2175.z), ((0.21190349757671356201171875 * _2175.x) + (0.680699527263641357421875 * _2175.y)) + (0.10739696025848388671875 * _2175.z), ((0.0883024632930755615234375 * _2175.x) + (0.28171885013580322265625 * _2175.y)) + (0.629978716373443603515625 * _2175.z));
    float3 _2179 = _190(_2223);
    return float3(((0.2104542553424835205078125 * _2179.x) + (0.793617784976959228515625 * _2179.y)) - (0.004072046838700771331787109375 * _2179.z), ((1.9779984951019287109375 * _2179.x) - (2.428592205047607421875 * _2179.y)) + (0.4505937099456787109375 * _2179.z), ((0.025904037058353424072265625 * _2179.x) + (0.782771766185760498046875 * _2179.y)) - (0.8086757659912109375 * _2179.z));
}

static inline __attribute__((always_inline))
float4 _213(thread const float2& _206, thread const float& _207, thread const float4& _208, thread const float4& _209, thread const float4& _210, thread const float4& _211, thread const bool& _212, const device _2378& _2380)
{
    if (_207 < 0.5)
    {
        float4 _2555 = _209;
        return _127(_2555);
    }
    if (_207 > 3.5)
    {
        float _2575;
        if (_207 < 5.5)
        {
            float2 _2569 = _211.zw - _211.xy;
            _2575 = dot(_206 - _211.xy, _2569) / fast::max(dot(_2569, _2569), 9.9999997473787516355514526367188e-05);
        }
        else
        {
            if (_207 < 7.5)
            {
                float2 _2594 = _206 - _211.xy;
                _2575 = (precise::atan2(_2594.x, -_2594.y) - _211.z) * 0.15915493667125701904296875;
                _2575 -= floor(_2575);
            }
            else
            {
                _2575 = length(_206 - _211.xy) / fast::max(_211.z, 9.9999997473787516355514526367188e-05);
            }
        }
        bool _2629 = (_207 > 4.5) && (_207 < 5.5);
        bool _2639;
        if (!_2629)
        {
            _2639 = (_207 > 6.5) && (_207 < 7.5);
        }
        else
        {
            _2639 = _2629;
        }
        float4 _2644 = _210;
        float _2646 = _2575;
        bool _2648 = _2639 || (_207 > 8.5);
        bool _2649 = _212;
        return _203(_2644, _2646, _2648, _2649, _2380);
    }
    if (_207 < 2.5)
    {
        float2 _2657 = _211.zw - _211.xy;
        float _2663 = fast::clamp(dot(_206 - _211.xy, _2657) / fast::max(dot(_2657, _2657), 9.9999997473787516355514526367188e-05), 0.0, 1.0);
        float _2676 = mix(_209.w, _210.w, _2663);
        if (_207 < 1.5)
        {
            return float4(mix(_209.xyz * _209.w, _210.xyz * _210.w, float3(_2663)), _2676);
        }
        float3 _2707 = _209.xyz;
        float3 _2714 = _210.xyz;
        float3 _2706 = mix(_193(_2707) * _209.w, _193(_2714) * _210.w, float3(_2663));
        if (_2676 <= 0.0)
        {
            return float4(0.0);
        }
        float3 _2734 = _2706 / float3(_2676);
        float3 _2729 = _196(_2734);
        float3 _2737;
        if (_212)
        {
            _2737 = _2729;
        }
        else
        {
            _2737 = fast::clamp(_2729, float3(0.0), float3(1.0));
        }
        return float4(_2737 * _2676, _2676);
    }
    float _2755 = dot(_206 - _208.xy, _211.xy);
    float _2763 = _2755 - (_211.w * floor(_2755 / _211.w));
    float _2787 = fast::min(fast::max(-_2763, _2763 - _211.z), _211.w - _2763);
    float _2774 = _20(_2787);
    float4 _2789 = _209;
    float4 _2794 = _210;
    return (_127(_2789) * _2774) + (_127(_2794) * (1.0 - _2774));
}

static inline __attribute__((always_inline))
float _218(thread const float2& _215, thread const float4& _216, thread const float4& _217)
{
    float2 _2803 = _215 - _216.xy;
    float _2812;
    if (_217.x > 0.0)
    {
        _2812 = _2803.y / _217.x;
    }
    else
    {
        _2812 = 1000000000.0;
    }
    float _2808 = _2812;
    float _2827;
    if (_217.y > 0.0)
    {
        _2827 = (_216.z - _2803.x) / _217.y;
    }
    else
    {
        _2827 = 1000000000.0;
    }
    float _2823 = _2827;
    float _2844;
    if (_217.z > 0.0)
    {
        _2844 = (_216.w - _2803.y) / _217.z;
    }
    else
    {
        _2844 = 1000000000.0;
    }
    float _2840 = _2844;
    float _2861;
    if (_217.w > 0.0)
    {
        _2861 = _2803.x / _217.w;
    }
    else
    {
        _2861 = 1000000000.0;
    }
    float _2857 = _2861;
    float _2884;
    float _2887;
    float _2890;
    if (((_2808 <= _2823) && (_2808 <= _2840)) && (_2808 <= _2857))
    {
        _2884 = _2803.x;
        _2887 = _216.z;
        _2890 = _217.x;
    }
    else
    {
        if ((_2823 <= _2840) && (_2823 <= _2857))
        {
            _2884 = _2803.y;
            _2887 = _216.w;
            _2890 = _217.y;
        }
        else
        {
            if (_2840 <= _2857)
            {
                _2884 = _216.z - _2803.x;
                _2887 = _216.z;
                _2890 = _217.z;
            }
            else
            {
                _2884 = _216.w - _2803.y;
                _2887 = _216.w;
                _2890 = _217.w;
            }
        }
    }
    float _2934 = fast::max(1.0, floor((((_2887 / (3.0 * _2890)) + 1.0) * 0.5) + 0.5));
    float _2944 = 6.0 * _2890;
    _2934 += float((_2934 * _2944) <= _2887);
    _2934 -= float(((_2934 - 1.0) * _2944) > _2887);
    float _2965 = _2887 / ((2.0 * _2934) - 1.0);
    float _2971 = floor(_2884 / _2965);
    float _2976 = _2884 - (_2971 * _2965);
    float _2982 = fast::min(_2976, _2965 - _2976);
    float _2995;
    if ((_2971 - (2.0 * floor(_2971 * 0.5))) < 0.5)
    {
        _2995 = -_2982;
    }
    else
    {
        _2995 = _2982;
    }
    float _3002 = _2995;
    return _20(_3002);
}

static inline __attribute__((always_inline))
float _41(thread const _22& _39, thread const float& _40)
{
    bool _491 = _40 >= _39._m1;
    bool _498;
    if (!_491)
    {
        _498 = _39._m0 <= 0.0;
    }
    else
    {
        _498 = _491;
    }
    if (_498)
    {
        return 0.0;
    }
    float _507;
    if (_40 < _39._m0)
    {
        _507 = _39._m0 - sqrt(_40 * ((2.0 * _39._m0) - _40));
    }
    else
    {
        _507 = 0.0;
    }
    float _502 = _507;
    float _524 = _39._m1 - sqrt(_40 * ((2.0 * _39._m1) - _40));
    _22 _537 = _39;
    float _539 = _502;
    float _541 = _40;
    float _536 = _36(_537, _539, _541);
    _22 _545 = _39;
    float _547 = _524;
    float _549 = _40;
    float _544 = _36(_545, _547, _549);
    if (_536 <= 0.0)
    {
        return _502;
    }
    if (_544 >= 0.0)
    {
        return _524;
    }
    int _565 = 0;
    for (int _566 = 0; _566 < 5; _566++)
    {
        float _575 = ((_502 * _544) - (_524 * _536)) / (_544 - _536);
        _22 _588 = _39;
        float _590 = _575;
        float _592 = _40;
        float _587 = _36(_588, _590, _592);
        if (_587 > 0.0)
        {
            _502 = _575;
            _536 = _587;
            if (_565 == 1)
            {
                _544 *= 0.5;
            }
            _565 = 1;
        }
        else
        {
            _524 = _575;
            _544 = _587;
            if (_565 == (-1))
            {
                _536 *= 0.5;
            }
            _565 = -1;
        }
    }
    return ((_502 * _544) - (_524 * _536)) / (_544 - _536);
}

static inline __attribute__((always_inline))
float2 _158(thread float2& _157)
{
    float2 _1857 = sign(_157);
    float2 _1860 = abs(_157);
    _157 = float2(1.0) + ((float2(0.2783930003643035888671875) + ((float2(0.23038899898529052734375) + ((_1860 * _1860) * 0.07810799777507781982421875)) * _1860)) * _1860);
    _157 *= _157;
    return _1857 - (_1857 / (_157 * _157));
}

static inline __attribute__((always_inline))
float _173(thread const float& _166, thread const float& _167, thread const float& _168, thread const float& _169, thread const float2& _170, thread const bool& _171, thread const _22& _172)
{
    float _1917;
    if (_171)
    {
        float _1911 = _170.y - abs(_167);
        float _1922;
        if (_1911 < _172._m1)
        {
            _22 _1927 = _172;
            float _1929 = _1911;
            _1922 = _170.x - _41(_1927, _1929);
        }
        else
        {
            _1922 = _170.x;
        }
        _1917 = _1922;
    }
    else
    {
        float _1938 = fast::min((_170.y - _169) - abs(_167), 0.0);
        _1917 = (_170.x - _169) + sqrt(fast::max(0.0, (_169 * _169) - (_1938 * _1938)));
    }
    float2 _1973 = (float2(_166) + float2(-_1917, _1917)) * (0.707106769084930419921875 / _168);
    float2 _1974 = _158(_1973);
    float2 _1961 = float2(0.5) + (_1974 * 0.5);
    return _1961.y - _1961.x;
}

static inline __attribute__((always_inline))
float _163(thread const float& _161, thread const float& _162)
{
    return exp((-(_161 * _161)) / ((2.0 * _162) * _162)) / (2.5066282749176025390625 * _162);
}

static inline __attribute__((always_inline))
float _180(thread float2& _176, thread const float4& _177, thread const float& _178, thread const float4& _179)
{
    float4 _1985 = abs(_179);
    float _1988 = fast::max(fast::max(_1985.x, _1985.y), fast::max(_1985.z, _1985.w));
    bool _2006;
    if (_893)
    {
        _2006 = any(_179 < float4(0.0));
    }
    else
    {
        _2006 = _893;
    }
    bool _2000 = _2006 && (_1988 > 0.0);
    float _2011 = _1988;
    float _2013 = _1988;
    float _2015 = _1988;
    float _2017 = _177.z;
    float _2020 = _177.w;
    _22 _2010 = _29(_2011, _2013, _2015, _2017, _2020);
    float2 _2024 = _177.zw * 0.5;
    _176 -= (_177.xy + _2024);
    float _2034 = _176.y - _2024.y;
    float _2040 = _176.y + _2024.y;
    float _2046 = fast::clamp((-3.0) * _178, _2034, _2040);
    float _2053 = fast::clamp(3.0 * _178, _2034, _2040);
    float _2059 = (_2053 - _2046) / 4.0;
    float _2064 = _2046 + (_2059 * 0.5);
    float _2069 = 0.0;
    for (int _2070 = 0; _2070 < 4; _2070++)
    {
        float _2082 = _176.x;
        float _2085 = _176.y - _2064;
        float _2086 = _178;
        float _2088 = _1988;
        float2 _2090 = _2024;
        bool _2092 = _2000;
        _22 _2094 = _2010;
        float _2097 = _2064;
        float _2099 = _178;
        _2069 += ((_173(_2082, _2085, _2086, _2088, _2090, _2092, _2094) * _163(_2097, _2099)) * _2059);
        _2064 += _2059;
    }
    return _2069;
}

static inline __attribute__((always_inline))
float4 _110(texture2d<float> _106, sampler _106Smplr, thread float2& _107, thread const float4& _108, thread const float& _109)
{
    if (_1075 && (_109 > 0.5))
    {
        float2 _1517 = float2(0.5) / float2(int2(_106.get_width(), _106.get_height()));
        _107 = fast::clamp(_107, _108.xy + _1517, _108.zw - _1517);
    }
    return _106.sample(_106Smplr, _107, level(0.0));
}

static inline __attribute__((always_inline))
float3 _131(thread const float4& _130)
{
    float3 _1643;
    if (_130.w > 0.0)
    {
        _1643 = _130.xyz / float3(_130.w);
    }
    else
    {
        _1643 = float3(0.0);
    }
    return _1643;
}

static inline __attribute__((always_inline))
float _140(thread float& _135, thread const float3& _136, thread const float& _137, thread const float& _138, thread const float4& _139)
{
    float _1656 = (_137 * fast::clamp(3.0 - (4.0 * dot(_136, float3(0.300000011920928955078125, 0.589999973773956298828125, 0.10999999940395355224609375))), 0.0, 1.0)) + _138;
    _135 = (_135 * (_1656 + 1.0)) / ((_135 * _1656) + 1.0);
    float _1680 = dot(_136, float3(0.25, 0.5, 0.25));
    return fast::clamp(_135 + ((_135 * (1.0 - _135)) * ((((_139.x * _1680) + _139.y) * _135) + ((_139.z * _1680) + _139.w))), 0.0, 1.0);
}

static inline __attribute__((always_inline))
float4 _118(texture2d<float> _113, sampler _113Smplr, thread float2& _114, thread const float4& _115, thread const float& _116, thread const float2& _117)
{
    float2 _1540 = float2(int2(_113.get_width(), _113.get_height()));
    float2 _1545 = fast::min(_115.xy, _115.zw);
    float2 _1551 = fast::max(_115.xy, _115.zw);
    if (_116 > 0.5)
    {
        float2 _1561 = (_114 * _1540) - float2(0.5);
        float2 _1567 = floor(_1561);
        float2 _1570 = fast::clamp((((_1561 - _1567) - float2(0.5)) / fast::clamp(_117 * _1540, float2(9.9999997473787516355514526367188e-06), float2(1.0))) + float2(0.5), float2(0.0), float2(1.0));
        _114 = ((_1567 + _1570) + float2(0.5)) / _1540;
    }
    return _113.sample(_113Smplr, fast::clamp(_114, _1545 + (float2(0.5) / _1540), _1551 - (float2(0.5) / _1540)), level(0.0));
}

static inline __attribute__((always_inline))
float3 _146(thread float& _143, thread float2& _144, thread const float& _145)
{
    float _1712 = float(_145 > 2.5);
    float _1716 = _145 - (3.0 * _1712);
    float2 _1724;
    if (_1716 < 0.5)
    {
        _1724 = float2(0.2989999949932098388671875, 0.114000000059604644775390625);
    }
    else
    {
        _1724 = select(float2(0.2626999914646148681640625, 0.0593000017106533050537109375), float2(0.2125999927520751953125, 0.072200000286102294921875), bool2(_1716 < 1.5));
    }
    float2 _1721 = _1724;
    _144 -= float2(0.501960813999176025390625);
    if (_1712 < 0.5)
    {
        _143 = (_143 - 0.062745101749897003173828125) * 1.16438353061676025390625;
        _144 *= 1.13839280605316162109375;
    }
    float _1758 = _143 + ((2.0 * (1.0 - _1721.x)) * _144.y);
    float _1768 = _143 + ((2.0 * (1.0 - _1721.y)) * _144.x);
    float _1778 = ((_143 - (_1721.x * _1758)) - (_1721.y * _1768)) / ((1.0 - _1721.x) - _1721.y);
    return fast::clamp(float3(_1758, _1778, _1768), float3(0.0), float3(1.0));
}

static inline __attribute__((always_inline))
float4 _123(thread const float4& _121, thread const float4& _122)
{
    return _121 * float4(_122.xyz * _122.w, _122.w);
}

static inline __attribute__((always_inline))
float _100(thread const _76& _99, thread float4& gl_FragCoord, thread float3& _1117, thread float2& _1201, thread float2& _1204, thread float2& _1470, texture2d<float> _1483, sampler _1483Smplr)
{
    if (_99._m12.w > 2.5)
    {
        return 1.0;
    }
    _76 _1441 = _99;
    _79 _1440 = _82(_1441, gl_FragCoord, _1117);
    float2 _1444 = _1440._m0;
    if (_99._m12.w < 0.5)
    {
        float2 _1454 = _1444;
        float4 _1456 = _99._m8;
        float4 _1459 = _99._m9;
        return _69(_1454, _1456, _1459);
    }
    if (_99._m12.w > 1.5)
    {
        float2 _1471 = _1470;
        float4 _1473 = _99._m8;
        float4 _1476 = float4(0.0);
        float _1477 = _99._m11.w;
        _79 _1480 = _1440;
        float _1482 = _96(_1471, _1473, _1476, _1477, _1480, _1201, _1204);
        return _1482 * _1483.sample(_1483Smplr, ((_1444 - _99._m9.xy) / _99._m9.zw), level(0.0)).w;
    }
    return _1483.sample(_1483Smplr, ((_1444 - _99._m8.xy) / _99._m8.zw), level(0.0)).w;
}

static inline __attribute__((always_inline))
float3 _154(thread float3& _149, thread const float3& _150, thread const float& _151, thread const float& _152, thread const float4& _153)
{
    float _1806 = (_151 * fast::clamp(3.0 - (4.0 * dot(_150, float3(0.300000011920928955078125, 0.589999973773956298828125, 0.10999999940395355224609375))), 0.0, 1.0)) + _152;
    _149 = (_149 * (_1806 + 1.0)) / ((_149 * _1806) + float3(1.0));
    return fast::clamp(_149 + ((_149 * (float3(1.0) - _149)) * ((((_150 * _153.x) + float3(_153.y)) * _149) + ((_150 * _153.z) + float3(_153.w)))), float3(0.0), float3(1.0));
}

fragment main0_out main0(main0_in in [[stage_in]], const device _2378& _2380 [[buffer(0)]], const device _3010& _3012 [[buffer(1)]], constant _3142& _3144 [[buffer(2)]], texture2d<float> _1483 [[texture(0)]], texture2d<float> _3530 [[texture(1)]], texture2d<float> _3565 [[texture(2)]], texture2d<float> _3600 [[texture(3)]], texture2d<float> _3605 [[texture(4)]], sampler _1483Smplr [[sampler(0)]], sampler _3530Smplr [[sampler(1)]], sampler _3565Smplr [[sampler(2)]], sampler _3600Smplr [[sampler(3)]], sampler _3605Smplr [[sampler(4)]], float4 gl_FragCoord [[position]])
{
    main0_out out = {};
    _76 _3007;
    _3007._m0 = _3012._m0[in.m_3014]._m0;
    _3007._m1 = _3012._m0[in.m_3014]._m1;
    _3007._m2 = _3012._m0[in.m_3014]._m2;
    _3007._m3 = _3012._m0[in.m_3014]._m3;
    _3007._m4 = _3012._m0[in.m_3014]._m4;
    _3007._m5 = _3012._m0[in.m_3014]._m5;
    _3007._m6 = _3012._m0[in.m_3014]._m6;
    _3007._m7 = _3012._m0[in.m_3014]._m7;
    _3007._m8 = _3012._m0[in.m_3014]._m8;
    _3007._m9 = _3012._m0[in.m_3014]._m9;
    _3007._m10 = _3012._m0[in.m_3014]._m10;
    _3007._m11 = _3012._m0[in.m_3014]._m11;
    _3007._m12 = _3012._m0[in.m_3014]._m12;
    _3007._m13 = _3012._m0[in.m_3014]._m13;
    float2 _1201 = dfdx(in.m_3051);
    float2 _1204 = dfdy(in.m_3051);
    float2 _1470;
    float2 _3059;
    if (_3007._m11.w < 0.5)
    {
        _3059 = gl_FragCoord.xy;
    }
    else
    {
        _3059 = in.m_3051;
    }
    _1470 = _3059;
    float2 _3067 = fwidth(in.m_3068);
    float2 _3071 = _1470;
    float _3073 = _3007._m10.x;
    float4 _3076 = float4(0.0);
    bool _3117;
    if (_3077)
    {
        bool _3116;
        if (!_3090)
        {
            bool _3095 = _3073 < 0.5;
            bool _3101;
            if (_3095)
            {
                _3101 = _3007._m11.w < 0.5;
            }
            else
            {
                _3101 = _3095;
            }
            bool _3107;
            if (_3101)
            {
                _3107 = _3007._m10.z < 0.5;
            }
            else
            {
                _3107 = _3101;
            }
            bool _3115;
            if (_3107)
            {
                _3115 = !any(_3007._m7 > float4(0.0));
            }
            else
            {
                _3115 = _3107;
            }
            _3116 = _3115;
        }
        else
        {
            _3116 = _3090;
        }
        _3117 = _3116;
    }
    else
    {
        _3117 = _3077;
    }
    if (_3117)
    {
        float4 _3120 = _3007._m3;
        float2 _3124 = _3071;
        float4 _3126 = _3007._m0;
        float4 _3129 = _3007._m1;
        _3076 = _127(_3120) * _69(_3124, _3126, _3129);
    }
    else
    {
        if (_3089)
        {
            _76 _3138 = _3007;
            _79 _3137 = _82(_3138, gl_FragCoord, in.m_1117);
            bool _3141 = _3144._m0.z > 0.5;
            bool _3155;
            if (_1075)
            {
                _3155 = _3007._m11.w > 0.5;
            }
            else
            {
                _3155 = _1075;
            }
            float _3156;
            if (_3155)
            {
                float2 _3159 = _3071;
                float4 _3161 = _3007._m0;
                float4 _3164 = float4(0.0);
                float _3165 = 1.0;
                _79 _3166 = _3137;
                float _3168 = _96(_3159, _3161, _3164, _3165, _3166, _1201, _1204);
                _3156 = _3168;
            }
            else
            {
                _3156 = 1.0;
            }
            float _3149 = _3156;
            if (_3080 && (_3073 < 0.5))
            {
                float2 _3177 = _3071;
                float4 _3179 = _3007._m0;
                float4 _3182 = _3007._m1;
                float _3185 = _3007._m11.w;
                _79 _3188 = _3137;
                float _3190 = _96(_3177, _3179, _3182, _3185, _3188, _1201, _1204);
                float _3176 = _3190;
                bool _3191 = _3007._m10.y > 1.5;
                float2 _3196 = _3071;
                float _3198 = _3007._m10.z;
                float4 _3201 = _3007._m0;
                float4 _3204 = _3007._m3;
                float4 _3207 = _3007._m4;
                float4 _3210 = _3007._m6;
                bool _3213 = _3141;
                float4 _3195 = _213(_3196, _3198, _3201, _3204, _3207, _3210, _3213, _2380);
                float4 _3217;
                if (_3191)
                {
                    float4 _3220 = _3007._m3;
                    _3217 = _127(_3220);
                }
                else
                {
                    _3217 = _3195;
                }
                _3076 = _3217 * _3176;
                float4 _3229 = _3007._m7;
                if (any(_3229 > float4(0.0)))
                {
                    float4 _3237 = float4(_3007._m0.xy + _3229.wx, (_3007._m0.zw - _3229.yz) - _3229.wx);
                    bool _3261 = _3237.z > 0.0;
                    bool _3267;
                    if (_3261)
                    {
                        _3267 = _3237.w > 0.0;
                    }
                    else
                    {
                        _3267 = _3261;
                    }
                    float _3268;
                    if (_3267)
                    {
                        float2 _3271 = _3071;
                        float4 _3273 = _3237;
                        float4 _3275 = _3007._m2;
                        float _3278 = _3007._m11.w;
                        _79 _3281 = _3137;
                        float _3283 = _96(_3271, _3273, _3275, _3278, _3281, _1201, _1204);
                        _3268 = _3283;
                    }
                    else
                    {
                        _3268 = 0.0;
                    }
                    float _3258 = _3268;
                    float _3286 = fast::clamp(_3176 - _3258, 0.0, 1.0);
                    float _3291 = _3007._m10.y - (_3191 ? 2.0 : 0.0);
                    if (_3291 > 0.5)
                    {
                        float2 _3301 = _3071;
                        float4 _3303 = _3007._m0;
                        float4 _3306 = _3229;
                        _3286 *= _218(_3301, _3303, _3306);
                    }
                    float4 _3313;
                    if (_3191)
                    {
                        _3313 = _3195 * float4(_3007._m5.xyz * _3007._m5.w, _3007._m5.w);
                    }
                    else
                    {
                        float4 _3331 = _3007._m5;
                        _3313 = _127(_3331);
                    }
                    float4 _3311 = _3313 * _3286;
                    _3076 = _3311 + (_3076 * (1.0 - _3311.w));
                }
            }
            else
            {
                bool _3348 = _3082 && (_3073 < 1.5);
                bool _3354;
                if (_3348)
                {
                    _3354 = _3007._m10.y > 0.5;
                }
                else
                {
                    _3354 = _3348;
                }
                if (_3354)
                {
                    float _3357 = _3007._m10.z;
                    float _3360 = 0.0;
                    bool _3363 = _3007._m7.z > 0.0;
                    bool _3369;
                    if (_3363)
                    {
                        _3369 = _3007._m7.w > 0.0;
                    }
                    else
                    {
                        _3369 = _3363;
                    }
                    if (_3369)
                    {
                        float _3374;
                        if (_3357 > 0.0)
                        {
                            float2 _3377 = _3071;
                            float4 _3379 = _3007._m7;
                            float _3382 = _3357;
                            float4 _3384 = _3007._m2;
                            float _3387 = _180(_3377, _3379, _3382, _3384);
                            _3374 = _3387;
                        }
                        else
                        {
                            float2 _3389 = _3071;
                            float4 _3391 = _3007._m7;
                            float4 _3394 = _3007._m2;
                            float _3397 = _3007._m11.w;
                            _79 _3400 = _3137;
                            float _3402 = _96(_3389, _3391, _3394, _3397, _3400, _1201, _1204);
                            _3374 = _3402;
                        }
                        _3360 = _3374;
                    }
                    float4 _3404 = _3007._m3;
                    float2 _3408 = _3071;
                    float4 _3410 = _3007._m0;
                    float4 _3413 = _3007._m1;
                    float _3416 = _3007._m11.w;
                    _79 _3419 = _3137;
                    float _3421 = _96(_3408, _3410, _3413, _3416, _3419, _1201, _1204);
                    _3076 = _127(_3404) * (_3421 * (1.0 - _3360));
                }
                else
                {
                    if (_3082 && (_3073 < 1.5))
                    {
                        float _3432 = _3007._m10.z;
                        float _3438;
                        if (_3432 > 0.0)
                        {
                            float2 _3441 = _3071;
                            float4 _3443 = _3007._m0;
                            float _3446 = _3432;
                            float4 _3448 = _3007._m1;
                            float _3451 = _180(_3441, _3443, _3446, _3448);
                            _3438 = _3451;
                        }
                        else
                        {
                            float2 _3453 = _3071;
                            float4 _3455 = _3007._m0;
                            float4 _3458 = _3007._m1;
                            float _3461 = _3007._m11.w;
                            _79 _3464 = _3137;
                            float _3466 = _96(_3453, _3455, _3458, _3461, _3464, _1201, _1204);
                            _3438 = _3466;
                        }
                        float _3435 = _3438;
                        bool _3470 = _3007._m7.z > 0.0;
                        bool _3476;
                        if (_3470)
                        {
                            _3476 = _3007._m7.w > 0.0;
                        }
                        else
                        {
                            _3476 = _3470;
                        }
                        if (_3476)
                        {
                            float2 _3479 = _3071;
                            float4 _3481 = _3007._m7;
                            float4 _3484 = _3007._m2;
                            float _3487 = _3007._m11.w;
                            _79 _3490 = _3137;
                            float _3492 = _96(_3479, _3481, _3484, _3487, _3490, _1201, _1204);
                            _3435 *= (1.0 - _3492);
                        }
                        float4 _3496 = _3007._m3;
                        _3076 = _127(_3496) * _3435;
                    }
                    else
                    {
                        if (_3084 && (_3073 < 2.5))
                        {
                            float2 _3509 = _3071;
                            float _3511 = _3007._m10.z;
                            float4 _3514 = _3007._m0;
                            float4 _3517 = _3007._m3;
                            float4 _3520 = _3007._m4;
                            float4 _3523 = _3007._m6;
                            bool _3526 = _3141;
                            float4 _3508 = _213(_3509, _3511, _3514, _3517, _3520, _3523, _3526, _2380);
                            float2 _3531 = in.m_3068;
                            float4 _3533 = _3007._m7;
                            float _3536 = _3007._m11.w;
                            float4 _3539 = _110(_3530, _3530Smplr, _3531, _3533, _3536);
                            float4 _3540 = _3508;
                            float _3543 = _3539.x;
                            float3 _3545 = _131(_3540);
                            float _3546 = _3007._m2.x;
                            float _3549 = _3007._m2.y;
                            float4 _3552 = _3007._m1;
                            float _3555 = _140(_3543, _3545, _3546, _3549, _3552);
                            _3076 = (_3508 * _3555) * _3149;
                        }
                        else
                        {
                            if (_3088 && (_3073 < 3.5))
                            {
                                float2 _3566 = in.m_3068;
                                float4 _3568 = _3007._m7;
                                float _3571 = _3007._m11.w;
                                float4 _3574 = _110(_3565, _3565Smplr, _3566, _3568, _3571);
                                _3076 = (_3574 * _3007._m3.w) * _3149;
                            }
                            else
                            {
                                if (_3088 && (_3073 < 4.5))
                                {
                                    if (_3007._m10.y > 1.5)
                                    {
                                        float _3591 = _3007._m10.y - 2.0;
                                        float _3595 = float(_3591 > 7.5);
                                        float2 _3599 = float2(int2(_3600.get_width(), _3600.get_height())) / (float2(int2(_3605.get_width(), _3605.get_height())) * 2.0);
                                        float2 _3612 = in.m_3068;
                                        float4 _3614 = _3007._m7;
                                        float _3617 = _3007._m10.z;
                                        float2 _3620 = _3067;
                                        float4 _3622 = _118(_3600, _3600Smplr, _3612, _3614, _3617, _3620);
                                        float2 _3634 = in.m_3068 * _3599;
                                        float4 _3635 = _3007._m7 * _3599.xyxy;
                                        float _3636 = _3007._m10.z;
                                        float2 _3639 = _3067 * _3599;
                                        float4 _3640 = _118(_3605, _3605Smplr, _3634, _3635, _3636, _3639);
                                        float _3646 = _3622.x;
                                        float2 _3648 = _3640.xy;
                                        float _3650 = _3591 - (8.0 * _3595);
                                        float3 _3651 = _146(_3646, _3648, _3650);
                                        _3076 = float4(_3651, 1.0);
                                        if (_3595 > 0.5)
                                        {
                                            float4 _3660 = _3076;
                                            float3 _3665 = float3(dot(_3660.xyz, float3(0.2125999927520751953125, 0.715200006961822509765625, 0.072200000286102294921875)));
                                            _3076.x = _3665.x;
                                            _3076.y = _3665.y;
                                            _3076.z = _3665.z;
                                        }
                                    }
                                    else
                                    {
                                        float2 _3673 = in.m_3068;
                                        float4 _3675 = _3007._m7;
                                        float _3678 = _3007._m10.z;
                                        float2 _3681 = _3067;
                                        float4 _3683 = _118(_3600, _3600Smplr, _3673, _3675, _3678, _3681);
                                        _3076 = _3683;
                                        if (_3007._m10.y > 0.5)
                                        {
                                            float4 _3689 = _3076;
                                            float3 _3692 = float3(dot(_3689.xyz, float3(0.2125999927520751953125, 0.715200006961822509765625, 0.072200000286102294921875)));
                                            _3076.x = _3692.x;
                                            _3076.y = _3692.y;
                                            _3076.z = _3692.z;
                                        }
                                    }
                                    float4 _3699 = _3076;
                                    float4 _3701 = _3007._m3;
                                    float2 _3705 = _3071;
                                    float4 _3707 = _3007._m0;
                                    float4 _3710 = _3007._m1;
                                    float _3713 = _3007._m11.w;
                                    _79 _3716 = _3137;
                                    float _3718 = _96(_3705, _3707, _3710, _3713, _3716, _1201, _1204);
                                    _3076 = _123(_3699, _3701) * _3718;
                                }
                                else
                                {
                                    if (_3086)
                                    {
                                        float2 _3724 = _3071;
                                        float _3726 = _3007._m10.z;
                                        float4 _3729 = _3007._m0;
                                        float4 _3732 = _3007._m3;
                                        float4 _3735 = _3007._m4;
                                        float4 _3738 = _3007._m6;
                                        bool _3741 = _3141;
                                        float4 _3723 = _213(_3724, _3726, _3729, _3732, _3735, _3738, _3741, _2380);
                                        float4 _3745 = _3723;
                                        float3 _3744 = _131(_3745);
                                        bool _3753;
                                        if (_1075)
                                        {
                                            _3753 = _3007._m11.w > 0.5;
                                        }
                                        else
                                        {
                                            _3753 = _1075;
                                        }
                                        if (_3753)
                                        {
                                            float2 _3757 = in.m_3068;
                                            float4 _3759 = _3007._m7;
                                            float _3762 = 1.0;
                                            float4 _3763 = _110(_3565, _3565Smplr, _3757, _3759, _3762);
                                            float3 _3756 = _3763.xyz;
                                            float _3775 = ((_3756.x + _3756.y) + _3756.z) / 3.0;
                                            float3 _3776 = _3744;
                                            float _3778 = _3007._m2.x;
                                            float _3781 = _3007._m2.y;
                                            float4 _3784 = _3007._m1;
                                            float _3787 = _140(_3775, _3776, _3778, _3781, _3784);
                                            _3076 = (_3723 * _3787) * _3149;
                                            _76 _3791 = _3007;
                                            _3076 *= (_100(_3791, gl_FragCoord, in.m_1117, _1201, _1204, _1470, _1483, _1483Smplr) * _3007._m10.w);
                                            out.m_3800 = _3076;
                                            return out;
                                        }
                                        float2 _3804 = in.m_3068;
                                        float4 _3806 = _3007._m7;
                                        float _3809 = _3007._m11.w;
                                        float4 _3812 = _110(_3565, _3565Smplr, _3804, _3806, _3809);
                                        float3 _3813 = _3812.xyz;
                                        float3 _3815 = _3744;
                                        float _3817 = _3007._m2.x;
                                        float _3820 = _3007._m2.y;
                                        float4 _3823 = _3007._m1;
                                        float3 _3826 = _154(_3813, _3815, _3817, _3820, _3823);
                                        float3 _3803 = _3826;
                                        _76 _3832 = _3007;
                                        float3 _3827 = ((_3803 * _3723.w) * _100(_3832, gl_FragCoord, in.m_1117, _1201, _1204, _1470, _1483, _1483Smplr)) * _3007._m10.w;
                                        float _3839 = ((_3827.x + _3827.y) + _3827.z) / 3.0;
                                        out.m_3800 = float4(_3744 * _3839, _3839);
                                        return out;
                                    }
                                }
                            }
                        }
                    }
                }
            }
        }
    }
    _76 _3858 = _3007;
    _3076 *= (_100(_3858, gl_FragCoord, in.m_1117, _1201, _1204, _1470, _1483, _1483Smplr) * _3007._m10.w);
    out.m_3800 = _3076;
    return out;
}
