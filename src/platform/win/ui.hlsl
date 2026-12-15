// All coordinates are physical pixels. The origin changes only for an offscreen layer.
cbuffer Target : register(b0) { float4 viewport; } // xy: origin, zw: 2 / extent
cbuffer CornerClip : register(b1) {
    uint cornerCount;
    float4 corners[15]; // xy: world-space arc center, z: radius
}
Texture2D image : register(t0);
SamplerState linearClamp : register(s0);

struct Quad {
    float4 box : TEXCOORD0;
    float4 shape : TEXCOORD1; // top-left radius, other radii (negative for glow), signed stroke width, AA outset
    float4 top : TEXCOORD2;
    float4 bottom : TEXCOORD3;
    float4 bounds : TEXCOORD4;
    float4 rotation : TEXCOORD5; // cosine, sine, pivot
    float4 uv : TEXCOORD6;
};

struct Fragment {
    float4 position : SV_Position;
    float4 local : TEXCOORD0; // xy: relative to center, zw: half extent
    nointerpolation float4 shape : TEXCOORD1;
    nointerpolation float4 top : TEXCOORD2;
    nointerpolation float4 bottom : TEXCOORD3;
    nointerpolation float4 bounds : TEXCOORD4;
    float2 uv : TEXCOORD5;
};

Fragment vsMain(Quad q, uint id : SV_VertexID) {
    float2 corner = float2(id & 1, id >> 1);
    float2 halfSize = q.box.zw * 0.5;
    float2 local = (corner * 2 - 1) * (halfSize + q.shape.w);
    float2 delta = q.box.xy + halfSize + local - q.rotation.zw;
    float2 pos = q.rotation.zw + delta * q.rotation.x + float2(-delta.y, delta.x) * q.rotation.y;
    float2 projected = (pos - viewport.xy) * viewport.zw - 1;
    Fragment f;
    f.position = float4(projected.x, -projected.y, 0, 1);
    f.local = float4(local, halfSize);
    f.shape = q.shape;
    f.top = q.top;
    f.bottom = q.bottom;
    f.bounds = q.bounds - viewport.xyxy;
    f.uv = q.uv.xy + q.uv.zw * (local / q.box.zw + 0.5);
    return f;
}

float clipCoverage(Fragment f, float coverage) {
    float2 lo = max(f.position.xy - 0.5, f.bounds.xy);
    float2 hi = min(f.position.xy + 0.5, f.bounds.zw);
    float2 span = saturate(hi - lo);
    coverage *= span.x * span.y;
    float2 position = f.position.xy + viewport.xy;
    for (uint i = 0; i < cornerCount && coverage > 0; ++i) {
        float2 delta = corners[i].xy - position;
        // Outside this quadrant, the rectangular bounds already cover the straight edges.
        if (all(delta > 0)) coverage = min(coverage, saturate(0.5 + corners[i].z - length(delta)));
    }
    return coverage;
}

float roundedDistance(float2 delta, float radius) {
    return min(max(delta.x, delta.y), 0) + length(max(delta, 0)) - radius;
}

float shapeCoverage(Fragment f) {
    if (f.shape.z < 0) {
        // Ignore the right/bottom when finding the inset band; they only terminate its ends.
        float d = roundedDistance(f.shape.x - (f.local.xy + f.local.zw), f.shape.x);
        float band = saturate(0.5 - d) - saturate(0.5 - d + f.shape.z);
        float2 ends = saturate(0.5 + f.local.zw - f.local.xy);
        return band * ends.x * ends.y;
    }
    float r = (f.local.x < 0 && f.local.y < 0) ? f.shape.x : f.shape.y;
    r = min(r, min(f.local.z, f.local.w));
    float d = roundedDistance(abs(f.local.xy) - f.local.zw + r, r);
    float coverage = saturate(0.5 - d);
    if (f.shape.z > 0) coverage -= saturate(0.5 - d - f.shape.z);
    return coverage;
}

float4 psGeometry(Fragment f) : SV_Target {
    float4 tint = lerp(f.top, f.bottom, saturate(f.local.y / (2 * f.local.w) + 0.5));
    float coverage;
    if (f.shape.y < 0) {
        // Normalize by the two ellipse radii so the fade reaches zero at the edge.
        coverage = 1 - smoothstep(0, 1, length(f.local.xy / f.local.zw));
    } else {
        coverage = shapeCoverage(f);
    }
    return float4(tint.rgb, 1) * (tint.a * clipCoverage(f, coverage));
}

float4 psTexture(Fragment f) : SV_Target {
    // The logo and opacity layers are premultiplied before interpolation.
    return image.Sample(linearClamp, f.uv) * (f.top.a * clipCoverage(f, shapeCoverage(f)));
}

float4 psGlyph(Fragment f) : SV_Target {
    float mask = image.Sample(linearClamp, f.uv).r;
    return float4(f.top.rgb, 1) * (f.top.a * clipCoverage(f, 1) * mask);
}
