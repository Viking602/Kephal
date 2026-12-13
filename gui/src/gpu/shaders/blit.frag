#version 450

layout(set = 0, binding = 0) uniform sampler2D src_tex;
layout(location = 0) out vec4 out_color;

void main() {
    out_color = texelFetch(src_tex, ivec2(gl_FragCoord.xy), 0);
}
