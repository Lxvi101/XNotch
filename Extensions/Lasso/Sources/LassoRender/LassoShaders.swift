// The Metal shaders, compiled at runtime: the product is a plug-in dylib, and
// SwiftPM doesn't build `.metal` files into one. All shading happens in linear
// light (the textures and drawable are `_srgb`), so glows add up like light.
//
// Struct layouts mirror `RenderTypes.swift`; change both together.

enum LassoShaders {
    static let source = #"""
#include <metal_stdlib>
using namespace metal;

struct Frame {
    float4 view;     // xy: size (points); z: time; w: subtle (0/1)
    float4 card;     // xy: anchor (points); z: scale; w: corner radius (screen points)
    float4 cardFx;   // x: quad margin (points); y: card shadow; z: global alpha; w: flash
    float4 dim;      // x: dim amount; y: vignette; z: lift inside loops; w: settled loops amount
    float4 edge;     // x: glow intensity; y: thickness (points); z: rim line; w: hue phase
    float4 edge2;    // x: blob phase; y: sweep distance (points); z: sweep intensity; w: sweep width
    float4 active;   // xy: newest loop centre; z: reveal radius (< 0: all); w: amount
    float4 glowFx;   // x: additive gain; y: tint gain; z: shadow gain; w: screen corner radius
    float4 ripple[4];  // xy: centre; z: radius; w: amplitude (points)
    float4 rippleW[4]; // x: ring width; y: crest light
};

struct Stroke {
    float4 shape;  // x: band half width; y: core half width; z: halo sigma; w: halo intensity
    float4 hue;    // x: phase; y: palette units per point; z: length; w: closed
    float4 pulse;  // x: position (points); y: strength; z: head size; w: alpha
    float4 fx;     // x: dissolve; y: flash position; z: flash strength; w: seed
    float4 extra;  // x: shadow strength; y: geometry half width for this pass
};

struct RibbonVertex {
    float2 center;
    float2 normal;
    float s;
    float side;
    float width;
    float pad;
};

struct Sprite {
    float4 posSize;  // xy: centre; z: quad radius; w: kind (0 pen tip, 1 sparkle)
    float4 color;    // rgb linear; a: intensity
    float4 params;   // x: core radius / sigma; y: rays / shadow; z: rotation; w: alpha
};

// Cyan, blue, violet, magenta, amber (linear). Walked back and forth so there
// is never a muddy amber-to-cyan seam.
constant float3 kPalette[5] = {
    float3(0.0331, 0.7106, 1.0000),
    float3(0.0470, 0.1873, 1.0000),
    float3(0.3186, 0.1065, 1.0000),
    float3(1.0000, 0.0890, 0.5072),
    float3(1.0000, 0.3672, 0.0470)
};

inline float3 palette(float x) {
    float t = abs(fract(x * 0.5) * 2.0 - 1.0) * 4.0;
    int i = min(int(t), 3);
    float f = t - float(i);
    f = f * f * (3.0 - 2.0 * f);
    return mix(kPalette[i], kPalette[i + 1], f);
}

inline float4 toClip(float2 p, constant Frame& f) {
    float2 scr = f.card.xy + (p - f.card.xy) * f.card.z;
    return float4(scr / f.view.xy * float2(2.0, -2.0) + float2(-1.0, 1.0), 0.0, 1.0);
}

inline float sdRoundRect(float2 p, float2 h, float r) {
    float2 q = abs(p) - h + r;
    return length(max(q, 0.0)) + min(max(q.x, q.y), 0.0) - r;
}

inline float2 roundRectNormal(float2 p, float2 h, float r) {
    float2 q = abs(p) - h + r;
    float2 n = (q.x > 0.0 && q.y > 0.0) ? normalize(q) : (q.x > q.y ? float2(1.0, 0.0) : float2(0.0, 1.0));
    return n * sign(p);
}

/// 0…1 once round the origin, continuous: a cheap stand-in for atan2.
inline float pseudoAngle(float2 p) {
    float s = p.x / (abs(p.x) + abs(p.y) + 1e-6);
    return (p.y >= 0.0 ? 1.0 - s : 3.0 + s) * 0.25;
}

inline float luma(float3 c) { return dot(c, float3(0.2126, 0.7152, 0.0722)); }

inline float max3(float3 v) { return max(v.x, max(v.y, v.z)); }
inline float hash11(float x) { return fract(sin(x * 127.1 + 311.7) * 43758.5453); }
inline float noise1(float x) {
    float i = floor(x);
    float f = fract(x);
    f = f * f * (3.0 - 2.0 * f);
    return mix(hash11(i), hash11(i + 1.0), f);
}

// The composite is specialised per frame state, so the common frame (no
// ripple, no intro sweep, no shrinking card) runs a lean shader.
constant bool kRipples [[function_constant(0)]];
constant bool kSweep [[function_constant(1)]];
constant bool kCard [[function_constant(2)]];

// MARK: Composite: the frozen screen, dimmed and lit, refracted by ripples,
// with the edge glow and the strokes' soft light from the glow buffer.

struct CompOut {
    float4 position [[position]];
    float2 src;
    float2 scr;
};

vertex CompOut compositeVertex(uint vid [[vertex_id]], constant Frame& f [[buffer(0)]]) {
    float2 c = float2(float(vid & 1), float(vid >> 1));
    float m = f.cardFx.x;
    float2 src = mix(float2(-m), f.view.xy + m, c);
    CompOut o;
    o.position = toClip(src, f);
    o.src = src;
    o.scr = f.card.xy + (src - f.card.xy) * f.card.z;
    return o;
}

fragment float4 compositeFragment(CompOut in [[stage_in]],
                                  constant Frame& f [[buffer(0)]],
                                  texture2d<float> shot [[texture(0)]],
                                  texture2d<float> glow [[texture(1)]],
                                  texture2d<float> settledMask [[texture(2)]],
                                  texture2d<float> activeMask [[texture(3)]],
                                  sampler lin [[sampler(0)]]) {
    float2 size = f.view.xy;
    float t = f.view.z;
    float2 p = in.src;
    float2 uv = p / size;
    float alpha = f.cardFx.z;

    // The card the capture becomes on commit: rounded, a hairline of light,
    // a soft shadow. Mip-mapped sampling keeps it from shimmering as it shrinks.
    float inside = 1.0;
    float shadow = 0.0;
    float rim = 0.0;
    float2 dx = float2(0.0), dy = float2(0.0);
    if (kCard) {
        dx = dfdx(uv);
        dy = dfdy(uv);
        float scale = max(f.card.z, 1e-3);
        float sd = sdRoundRect(p - size * 0.5, size * 0.5, f.card.w / scale);
        float aa = max(fwidth(sd), 1e-3);
        inside = saturate(0.5 - sd / aa);
        float blur = 34.0 / scale;
        shadow = f.cardFx.y * (1.0 - smoothstep(-blur * 0.2, blur, sd)) * (1.0 - inside);
        rim = (1.0 - smoothstep(aa * 0.5, aa * 2.0, -sd)) * inside * saturate((1.0 - scale) * 8.0);
        if (inside <= 0.0) return float4(0.0, 0.0, 0.0, shadow * alpha);
    }

    // Refraction: ripples and the intro sweep bend the screenshot along their rings.
    float2 disp = float2(0.0);
    float3 light = float3(0.0);
    if (kRipples) for (int i = 0; i < 4; i++) {
        float4 R = f.ripple[i];
        if (R.w <= 0.0) continue;
        float2 dv = p - R.xy;
        float dist = length(dv);
        float x = (dist - R.z) / f.rippleW[i].x;
        if (abs(x) < 3.0) {
            float2 dir = dv / max(dist, 1e-3);
            float g = exp(-x * x);
            disp += dir * (R.w * x * g * 2.33);
            float crest = f.rippleW[i].y * exp(-x * x * 2.2);
            light += crest * palette(pseudoAngle(dv) * 2.0 + t * 0.6);
        }
    }
    float2 halfSize = size * 0.5;
    float2 pc = p - halfSize;
    float cornerR = f.glowFx.w;
    float de = max(-sdRoundRect(pc, halfSize, cornerR), 0.0);
    float sweep = 0.0;
    if (kSweep && f.edge2.z > 0.0) {
        // A slightly wavy front, so it reads as light rather than a frame.
        float a = pseudoAngle(pc / halfSize) * 6.28318;
        float front = f.edge2.y * (1.0 + 0.12 * sin(a * 3.0 + 1.7) * sin(a * 2.0 - 0.4));
        float x = (de - front) / f.edge2.w;
        if (abs(x) < 3.0) {
            float g = exp(-x * x);
            float2 inward = -roundRectNormal(pc, halfSize, cornerR);
            disp += inward * (x * g * 2.33 * 3.0 * f.edge2.z);
            sweep = g * f.edge2.z;
        }
    }

    float3 c;
    if ((kRipples || kSweep) && (disp.x != 0.0 || disp.y != 0.0)) {
        float2 o = disp / size;
        float2 ca = o * 0.3;
        c.r = shot.sample(lin, uv - o - ca, level(0.0)).r;
        c.g = shot.sample(lin, uv - o, level(0.0)).g;
        c.b = shot.sample(lin, uv - o + ca, level(0.0)).b;
    } else if (kCard) {
        c = shot.sample(lin, uv, gradient2d(dx, dy)).rgb;
    } else {
        // 1:1 with the screen: exact texels, no filtering.
        c = shot.sample(lin, uv, level(0.0)).rgb;
    }
    float3 original = c;

    // Dim with a gentle vignette; loops are lit like a spotlight.
    float2 q = (uv - 0.5) * 2.0;
    float vig = saturate(dot(q, q) * 0.5);
    float lit = 0.0;
    if (f.dim.w > 0.0) lit = settledMask.sample(lin, uv, level(0.0)).r * f.dim.w;
    if (f.active.w > 0.0) {
        float m = activeMask.sample(lin, uv, level(0.0)).r;
        float reveal = 1.0;
        if (f.active.z >= 0.0) {
            float d = distance(p, f.active.xy);
            reveal = 1.0 - smoothstep(f.active.z - 70.0, f.active.z, d);
        }
        lit = max(lit, m * reveal * f.active.w);
    }
    float dimK = f.dim.x * (0.15 + f.dim.y * vig);
    c *= 1.0 - dimK * (1.0 - lit);
    c *= 1.0 + lit * f.dim.z * f.dim.x;

    // Edge glow: a thin bright rim and a broad soft glow with slow drifting
    // blobs. The broad part uses a smooth distance so corners have no crease.
    if (f.edge.x > 0.0 || sweep > 0.0) {
        float thick = f.edge.y;
        if (de < thick * 4.5 + 6.0 || sweep > 0.0) {
            float a = pseudoAngle(pc / halfSize);
            float hueX = a * 2.0 + f.edge.w;
            float3 col = palette(hueX);
            float tau = 6.28318;
            float blob = 0.55 + 0.45 * sin(a * tau * 3.0 + f.edge2.x) * sin(a * tau * 2.0 - f.edge2.x * 0.73 + 1.3);
            float k = thick * 0.6;
            float2 far = size - p;
            float ds = -k * log(exp(-p.x / k) + exp(-far.x / k) + exp(-p.y / k) + exp(-far.y / k) + 1e-20);
            float broad = exp(-pow(max(ds, 0.0) / thick, 1.35)) * f.edge.x * (0.3 + 0.7 * blob);
            float rimLight = exp(-de / 2.2) * f.edge.z * (0.55 + 0.45 * blob);
            light += col * (broad + rimLight);
            light += mix(palette(hueX + 0.6), float3(1.0), 0.15) * sweep * (0.45 + 0.55 * blob);
        }
    }

    // Light from the strokes, the pen and the sparkles (soft, low resolution).
    float4 G = glow.sample(lin, in.scr / size, level(0.0));
    light += G.rgb;
    float shade = G.a;
    float li = max3(light);
    if (li + shade > 2e-3) {
        // Glow adds light on dark backgrounds, but tints (and is shaded) on
        // light ones, where added light would vanish into white.
        float Lp = sqrt(luma(shot.sample(lin, uv, level(5.0)).rgb));
        float3 hue = light / max(li, 1e-4);
        float tint = saturate(li * f.glowFx.y) * Lp;
        c *= mix(float3(1.0), hue, tint);
        c *= 1.0 - saturate(shade * f.glowFx.z) * (0.35 + 0.65 * Lp);
        c += light * f.glowFx.x * (1.0 - 0.72 * Lp);
    }

    if (kCard) {
        // The commit flash: a brief exposure lift, like a shutter.
        c = mix(c, original + (1.0 - original) * 0.35, f.cardFx.w);
        c = mix(c, float3(1.0), rim * 0.55);
    }

    float a = inside * alpha;
    return float4(c * a, a + shadow * (1.0 - inside) * alpha);
}

// MARK: Ribbons

struct RibbonOut {
    float4 position [[position]];
    float2 src;
    float across;
    float s;
    float width;
};

vertex RibbonOut ribbonVertex(uint vid [[vertex_id]],
                              const device RibbonVertex* verts [[buffer(0)]],
                              constant Frame& f [[buffer(1)]],
                              constant Stroke& u [[buffer(2)]]) {
    RibbonVertex v = verts[vid];
    float hw = u.extra.y;
    RibbonOut o;
    float2 p = v.center + v.normal * (v.side * hw);
    o.position = toClip(p, f);
    o.src = p / f.view.xy;
    o.across = v.side * hw;
    o.s = v.s;
    o.width = v.width;
    return o;
}

struct StrokeSample {
    float d;      // distance from the centre line (points), round caps on open ends
    float boost;  // pulse + flash
    float3 hue;
    float alpha;  // with dissolve gaps
    float fade;   // without gaps, for soft light
    float w;
};

inline StrokeSample evalStroke(RibbonOut in, constant Stroke& u) {
    StrokeSample r;
    float L = u.hue.z;
    bool closed = u.hue.w > 0.5;
    float beyond = closed ? 0.0 : max(max(-in.s, in.s - L), 0.0);
    r.d = length(float2(in.across, beyond));
    float s = clamp(in.s, 0.0, L);

    // A comet of light: bright head, fading tail.
    float boost = 0.0;
    if (u.pulse.y > 0.0) {
        float pd = s - u.pulse.x;
        if (closed && L > 0.0) pd -= L * round(pd / L);
        float hs = u.pulse.z;
        float head = exp(-pd * pd / (hs * hs));
        // The tail meets the head smoothly (no step where they join).
        float tail = (pd < 0.0 ? exp(pd / (hs * 3.5)) : head) * 0.35;
        boost += u.pulse.y * (head + tail);
    }
    if (u.fx.z > 0.0) {
        float fd = s - u.fx.y;
        float head = exp(-fd * fd / 1600.0);
        float tail = (fd < 0.0 ? exp(fd / 160.0) : head) * 0.45;
        boost += u.fx.z * (head + tail);
    }
    r.boost = boost;
    r.hue = palette(s * u.hue.y + u.hue.x);

    float a = u.pulse.w;
    r.fade = a * (1.0 - u.fx.x);
    if (u.fx.x > 0.0) {
        float n = noise1(s * 0.11 + u.fx.w * 37.0) * 0.7 + noise1(s * 0.43 + u.fx.w * 11.0) * 0.3;
        a *= smoothstep(u.fx.x - 0.12, u.fx.x + 0.12, n);
    }
    r.alpha = a;
    r.w = in.width;
    return r;
}

fragment float4 ribbonFragment(RibbonOut in [[stage_in]],
                               constant Frame& f [[buffer(0)]],
                               constant Stroke& u [[buffer(1)]],
                               texture2d<float> shot [[texture(0)]],
                               sampler lin [[sampler(0)]]) {
    StrokeSample k = evalStroke(in, u);
    float aa = max(fwidth(k.d), 0.2);
    float b = saturate(k.boost);
    float bandHW = u.shape.x * k.w * (1.0 + 0.3 * b);
    float coreHW = u.shape.y * k.w * (1.0 + 0.9 * b);
    float band = 1.0 - smoothstep(bandHW - aa * 0.6, bandHW + aa * 0.6, k.d);
    float core = 1.0 - smoothstep(coreHW - aa * 0.8, coreHW + aa * 0.8, k.d);
    if (band <= 0.0) return float4(0.0);
    float r = saturate(k.d / max(bandHW, 1e-3));
    // On white pages a pure white core would read as a hollow outline, so
    // there it is a pale tint of the ink instead.
    float Lp = sqrt(luma(shot.sample(lin, in.src, level(5.0)).rgb));
    // A lit glass tube: saturated ink, slightly deeper at its edges, a white-hot core.
    float3 col = k.hue * mix(1.0, 0.62, r * r);
    col = mix(col, float3(1.0), core * mix(0.97, 0.2, Lp));
    col = mix(col, float3(1.0), saturate(k.boost * mix(0.5, 0.3, Lp)) * (1.0 - 0.6 * r));
    float a = band * k.alpha;
    return float4(col * a, a);
}

fragment float4 ribbonGlowFragment(RibbonOut in [[stage_in]],
                                   constant Frame& f [[buffer(0)]],
                                   constant Stroke& u [[buffer(1)]]) {
    StrokeSample k = evalStroke(in, u);
    float b = saturate(k.boost);
    float sigma = u.shape.z * (0.8 + 0.2 * k.w) * (1.0 + 0.45 * b);
    float d2 = k.d * k.d;
    float s2 = 2.0 * sigma * sigma;
    float g = exp(-d2 / s2) * u.shape.w * (1.0 + 0.9 * k.boost);
    g += exp(-d2 / (s2 * 0.12)) * u.shape.w * 0.9 * (1.0 + 0.6 * k.boost);
    float shadeAmt = exp(-d2 / (s2 * 0.3)) * u.extra.x;
    float3 hue = mix(k.hue, float3(1.0), saturate(k.boost * 0.15));
    return float4(hue * g * k.fade, shadeAmt * k.fade);
}

// MARK: Sprites: the pen tip and sparkles

struct SpriteOut {
    float4 position [[position]];
    float2 local;
    float4 color [[flat]];
    float4 params [[flat]];
    float kind [[flat]];
};

vertex SpriteOut spriteVertex(uint vid [[vertex_id]], uint iid [[instance_id]],
                              const device Sprite* sprites [[buffer(0)]],
                              constant Frame& f [[buffer(1)]]) {
    Sprite sp = sprites[iid];
    float2 c = float2(float(vid & 1), float(vid >> 1)) * 2.0 - 1.0;
    SpriteOut o;
    o.position = toClip(sp.posSize.xy + c * sp.posSize.z, f);
    o.local = c * sp.posSize.z;
    o.color = sp.color;
    o.params = sp.params;
    o.kind = sp.posSize.w;
    return o;
}

fragment float4 spriteFragment(SpriteOut in [[stage_in]]) {
    float d = length(in.local);
    float aa = max(fwidth(d), 0.2);
    if (in.kind < 0.5) {
        // Pen tip: white-hot core inside a ring of ink, with a hairline shade so
        // it reads on white.
        float r = in.params.x;
        float core = 1.0 - smoothstep(r - aa, r + aa, d);
        float ringR = r * 1.75;
        float ring = 1.0 - smoothstep(ringR - aa, ringR + aa, d);
        float edge = (1.0 - smoothstep(ringR + 0.6, ringR + 2.2, d)) * (1.0 - ring);
        float3 col = mix(in.color.rgb, float3(1.0), core);
        float a = ring * in.params.w;
        float shade = edge * 0.22 * in.params.w;
        return float4(col * a, a + shade);
    }
    // Sparkle: a soft glint, some with a four-pointed star.
    float r = in.params.x;
    float cs = cos(in.params.z), sn = sin(in.params.z);
    float2 lp = float2(cs * in.local.x - sn * in.local.y, sn * in.local.x + cs * in.local.y);
    float g = exp(-d * d / (r * r));
    float rays = (exp(-abs(lp.x) / (r * 0.22)) * exp(-abs(lp.y) / (r * 2.2)) +
                  exp(-abs(lp.y) / (r * 0.22)) * exp(-abs(lp.x) / (r * 2.2))) * in.params.y;
    float k = in.params.w * in.color.a;
    float3 col = mix(in.color.rgb, float3(1.0), saturate(g) * 0.55);
    float cover = saturate(g * 1.1) * k * 0.85;
    return float4(col * cover + col * rays * k, cover);
}

fragment float4 spriteGlowFragment(SpriteOut in [[stage_in]]) {
    float d = length(in.local);
    float s2 = 2.0 * in.params.x * in.params.x;
    float g = exp(-d * d / s2) * in.color.a;
    float shadeAmt = exp(-d * d / (s2 * 0.35)) * in.params.y;
    return float4(in.color.rgb * g, shadeAmt);
}
"""#
}
