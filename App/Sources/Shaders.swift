/// Shader source, compiled at runtime with `MTLDevice.makeLibrary(source:)`.
/// Xcode 27's Metal Toolchain is a separate download that is not installed on the build machine, so no
/// precompiled .metallib (see docs/phases/phase-0.md, deviations). Metal caches the compiled result.
let shaderSource = #"""
#include <metal_stdlib>
using namespace metal;

// One instanced draw of textured and solid quads per frame (PLAN 3.4). Must match `Quad` in Renderer.swift.
struct Quad {
    float4 rect;    // x, y, width, height in pixels (y down)
    float4 uv;      // u0, v0, u1, v1
    uint color;     // RGBA8, R in the low byte
    uint kind;      // 0 solid, 1 coverage glyph, 2 color glyph
};

struct VOut {
    float4 position [[position]];
    float2 uv;
    float4 color;
    uint kind [[flat]];
};

vertex VOut quad_vertex(uint vid [[vertex_id]], uint iid [[instance_id]],
                        const device Quad *quads [[buffer(0)]],
                        constant float2 &viewport [[buffer(1)]]) {
    Quad q = quads[iid];
    float2 corner = float2(vid & 1, vid >> 1);
    float2 p = q.rect.xy + corner * q.rect.zw;
    VOut o;
    o.position = float4(p.x / viewport.x * 2.0 - 1.0, 1.0 - p.y / viewport.y * 2.0, 0.0, 1.0);
    o.uv = mix(q.uv.xy, q.uv.zw, corner);
    o.color = unpack_unorm4x8_to_float(q.color);
    o.kind = q.kind;
    return o;
}

// Output is premultiplied alpha.
fragment float4 quad_fragment(VOut in [[stage_in]],
                              texture2d<float> gray [[texture(0)]],
                              texture2d<float> color [[texture(1)]]) {
    constexpr sampler s(filter::nearest, coord::normalized);
    if (in.kind == 1) {
        float a = gray.sample(s, in.uv).r * in.color.a;
        return float4(in.color.rgb * a, a);
    }
    if (in.kind == 2) {
        return color.sample(s, in.uv) * in.color.a;
    }
    return float4(in.color.rgb * in.color.a, in.color.a);
}
"""#
