#include <metal_stdlib>
#include <simd/simd.h>

using namespace metal;

struct _45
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
    float4 gl_Position [[position]];
};

vertex main0_out main0(uint gl_VertexIndex [[vertex_id]])
{
    main0_out out = {};
    uint _8 = uint(int(gl_VertexIndex));
    float2 _17 = float2(float(_8 & 1u), float(_8 >> 1u));
    out.gl_Position = float4((_17 * 2.0) - float2(1.0), 0.0, 1.0);
    out.gl_Position.y = -(out.gl_Position.y);    // Invert Y-axis for Metal
    return out;
}
