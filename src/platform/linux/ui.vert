#version 330 core
layout(location=0) in vec4 rect;
layout(location=1) in vec4 crop;
layout(location=2) in vec4 fill;
layout(location=3) in vec4 data;
layout(location=4) in vec4 extra;
uniform vec2 viewport;
out vec2 p;
flat out vec4 bounds, clip, color, params, aux;
void main() {
    vec2 uv = vec2(gl_VertexID & 1, gl_VertexID >> 1);
    float spread = data.x == 1. || data.x == 3. ? 9. : 1.;
    p = clamp(rect.xy-spread + uv*(rect.zw+2.*spread),crop.xy,crop.xy+crop.zw);
    bounds=rect; clip=crop; color=fill; params=data; aux=extra;
    gl_Position=vec4((p/viewport*2.-1.)*vec2(1.,-1.),0.,1.);
}
