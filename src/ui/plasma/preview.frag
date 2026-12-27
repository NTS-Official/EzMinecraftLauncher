#version 330 core

uniform vec2 viewport;
out vec4 color;

// Rounded squares in an isometric projection. Evaluate coverage in physical pixels.
vec3 layer(vec3 background, vec2 p, float y, vec3 base) {
    vec2 v = vec2(p.x, (p.y - y) * 2.0);
    vec2 q = abs(vec2(v.x - v.y, v.x + v.y)) - 0.43;
    float d = length(max(q, 0.0)) + min(max(q.x, q.y), 0.0) - 0.075;
    float aa = max(fwidth(d), 0.0001);
    vec3 surface = base + vec3(0.08 * v.y - 0.04 * v.x);
    surface += 0.16 * (1.0 - smoothstep(0.0, aa * 1.5, abs(d)));
    return mix(background, surface, 1.0 - smoothstep(-aa * 0.5, aa * 0.5, d));
}

void main() {
    vec2 p = (2.0 * gl_FragCoord.xy - viewport) / min(viewport.x, viewport.y);
    vec3 bg = vec3(35, 38, 41) / 255.0;
    bg += vec3(0.01, 0.04, 0.06) * (1.0 - smoothstep(0.0, 0.9, length(p)));
    vec3 c = layer(bg, p, -0.19, vec3(29, 109, 168) / 255.0);
    c = layer(c, p, 0.0, vec3(61, 174, 233) / 255.0);
    c = layer(c, p, 0.19, vec3(90, 232, 205) / 255.0);
    color = vec4(c, 1.0);
}
