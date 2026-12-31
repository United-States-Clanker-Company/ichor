#include <metal_stdlib>
using namespace metal;

struct ViewportUniform {
    float2 size;
    float2 offset;
};

constant float2 kQuad[4] = { float2(0, 0), float2(1, 0), float2(0, 1), float2(1, 1) };

inline float sdRoundedBox(float2 p, float2 b, float r) {
    float2 q = abs(p) - b + r;
    return min(max(q.x, q.y), 0.0) + length(max(q, 0.0)) - r;
}

// --- 1. Analytical SDF Rounded Rect / Gradient / Border / Soft Shadow ---
struct RectInstance {
    float4 rect;        // x, y, w, h (device px)
    float4 color0;      // RGBA start (or shadow color when flags==2)
    float4 color1;      // RGBA end
    float4 borderColor; // RGBA border
    float4 params;      // x=radius, y=borderWidth, z=shadowBlur, w=flags (0=vertGrad, 1=horizGrad, 2=shadow)
};

struct RectOut {
    float4 pos [[position]];
    float2 localPos;
    float2 size;
    float4 color0;
    float4 color1;
    float4 borderColor;
    float4 params;
};

vertex RectOut ichor_rect_vs(uint vid [[vertex_id]], uint iid [[instance_id]],
                             const device RectInstance* inst [[buffer(0)]],
                             constant ViewportUniform& vp [[buffer(1)]]) {
    RectInstance u = inst[iid];
    float pad = u.params.w > 1.5 ? u.params.z * 2.0 : 0.0;
    float2 origin = u.rect.xy + vp.offset - float2(pad);
    float2 totalSize = u.rect.zw + float2(pad * 2.0);
    float2 corner = kQuad[vid];
    float2 pos = origin + corner * totalSize;
    float2 ndc = (pos / vp.size) * 2.0 - 1.0;
    ndc.y = -ndc.y;
    RectOut o;
    o.pos = float4(ndc, 0.0, 1.0);
    o.localPos = corner * totalSize - float2(pad);
    o.size = u.rect.zw;
    o.color0 = u.color0;
    o.color1 = u.color1;
    o.borderColor = u.borderColor;
    o.params = u.params;
    return o;
}

fragment float4 ichor_rect_fs(RectOut in [[stage_in]]) {
    float r = min(in.params.x, min(in.size.x, in.size.y) * 0.5);
    float bw = in.params.y;
    int mode = int(in.params.w + 0.5);
    if (mode == 2) {
        float blur = max(in.params.z, 1.0);
        float d = sdRoundedBox(in.localPos - in.size * 0.5, in.size * 0.5, r);
        float a = exp(-max(d, 0.0) * max(d, 0.0) / (blur * blur * 0.5)) * smoothstep(blur * 2.0, -1.0, d);
        return float4(in.color0.rgb, in.color0.a * clamp(a, 0.0, 1.0));
    }
    float t = mode == 1
        ? clamp(in.localPos.x / max(in.size.x, 1.0), 0.0, 1.0)
        : clamp(in.localPos.y / max(in.size.y, 1.0), 0.0, 1.0);
    float4 fill = mix(in.color0, in.color1, t);
    if (r <= 0.0 && bw <= 0.0) return fill;
    float d = sdRoundedBox(in.localPos - in.size * 0.5, in.size * 0.5, r);
    float aa = clamp(0.5 - d, 0.0, 1.0);
    if (bw > 0.0) {
        float inner = clamp(0.5 - (d + bw), 0.0, 1.0);
        float4 blended = float4(mix(in.borderColor.rgb, fill.rgb, inner), mix(in.borderColor.a, fill.a, inner));
        if (fill.a < 0.001) {
            return float4(in.borderColor.rgb, in.borderColor.a * aa * (1.0 - inner));
        }
        return float4(blended.rgb, blended.a * aa);
    }
    return float4(fill.rgb, fill.a * aa);
}

// --- 2. R8Unorm Glyph / Coverage Atlas Quad ---
struct GlyphInstance {
    float4 rect;   // x, y, w, h (device px)
    float4 uv;     // u0, v0, u1, v1
    float4 color;  // RGBA
};

struct GlyphOut {
    float4 pos [[position]];
    float2 uv;
    float4 color;
};

vertex GlyphOut ichor_glyph_vs(uint vid [[vertex_id]], uint iid [[instance_id]],
                               const device GlyphInstance* inst [[buffer(0)]],
                               constant ViewportUniform& vp [[buffer(1)]]) {
    GlyphInstance g = inst[iid];
    float2 corner = kQuad[vid];
    float2 pos = g.rect.xy + vp.offset + corner * g.rect.zw;
    float2 ndc = (pos / vp.size) * 2.0 - 1.0;
    ndc.y = -ndc.y;
    GlyphOut o;
    o.pos = float4(ndc, 0.0, 1.0);
    o.uv = mix(g.uv.xy, g.uv.zw, corner);
    o.color = g.color;
    return o;
}

fragment float4 ichor_glyph_fs(GlyphOut in [[stage_in]],
                               texture2d<float> atlas [[texture(0)]],
                               sampler samp [[sampler(0)]]) {
    float cov = atlas.sample(samp, in.uv).r;
    return float4(in.color.rgb, in.color.a * cov);
}

// --- 3. Textured Image / Video Frame Quad with optional rounded-corner AA ---
struct ImageInstance {
    float4 rect;   // x, y, w, h (device px)
    float4 uv;     // u0, v0, u1, v1
    float4 tint;   // RGBA multiplier
    float4 params; // x=cornerRadius, y=premultiplied (1=yes,0=no), z=0, w=0
};

struct ImageOut {
    float4 pos [[position]];
    float2 localPos;
    float2 size;
    float2 uv;
    float4 tint;
    float4 params;
};

vertex ImageOut ichor_image_vs(uint vid [[vertex_id]], uint iid [[instance_id]],
                               const device ImageInstance* inst [[buffer(0)]],
                               constant ViewportUniform& vp [[buffer(1)]]) {
    ImageInstance im = inst[iid];
    float2 corner = kQuad[vid];
    float2 pos = im.rect.xy + vp.offset + corner * im.rect.zw;
    float2 ndc = (pos / vp.size) * 2.0 - 1.0;
    ndc.y = -ndc.y;
    ImageOut o;
    o.pos = float4(ndc, 0.0, 1.0);
    o.localPos = corner * im.rect.zw;
    o.size = im.rect.zw;
    o.uv = mix(im.uv.xy, im.uv.zw, corner);
    o.tint = im.tint;
    o.params = im.params;
    return o;
}

fragment float4 ichor_image_fs(ImageOut in [[stage_in]],
                               texture2d<float> tex [[texture(0)]],
                               sampler samp [[sampler(0)]]) {
    float4 c = tex.sample(samp, in.uv);
    float a = c.a * in.tint.a;
    float3 rgb = in.params.y > 0.5 && c.a > 0.001 ? (c.rgb / c.a) * in.tint.rgb : c.rgb * in.tint.rgb;
    float r = min(in.params.x, min(in.size.x, in.size.y) * 0.5);
    if (r > 0.0) {
        float d = sdRoundedBox(in.localPos - in.size * 0.5, in.size * 0.5, r);
        a *= clamp(0.5 - d, 0.0, 1.0);
    }
    return float4(rgb, a);
}
