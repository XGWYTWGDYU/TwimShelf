#include <metal_stdlib>
using namespace metal;

// The media grid (GridRenderer.swift): every tile is a rounded quad with an antialiased edge
// (research/MetalGridZoom), showing its thumbnail plus the app's badges.

// Must match `GridTileInstance` in GridRenderer.swift (stride 64).
struct GridTileInstance {
    float2 origin;      // points
    float  side;        // points
    float  alpha;
    uint   flags;       // bit0 has picture, bit1 video, bit2 selected (veil and check), bit3 favorited,
                        // bit4 selected (a frame, as in the Mac's Photos)
    uint   count;       // media in the post (badge when > 1)
    float2 pad;
    float4 radii;       // tl, tr, br, bl (points)
    float4 placeholder; // colour while the picture is not decoded, sRGB-encoded
};

struct GridUniforms {
    float2 viewSize;    // points
    float  scale;       // pixels per point
    float  pad;
    float4 frame;       // colour of a selected tile's frame on the Mac
};

struct GridVOut {
    float4 position [[position]];
    float2 local;       // points, 0…side
    float  side [[flat]];
    float  alpha [[flat]];
    uint   flags [[flat]];
    uint   count [[flat]];
    float4 radii [[flat]];
    float4 placeholder [[flat]];
};

vertex GridVOut gridTileVertex(uint vid [[vertex_id]],
                               uint iid [[instance_id]],
                               const device GridTileInstance *tiles [[buffer(0)]],
                               constant GridUniforms &u [[buffer(1)]]) {
    const float2 corners[4] = { float2(0, 0), float2(1, 0), float2(0, 1), float2(1, 1) };
    GridTileInstance t = tiles[iid];
    float2 c = corners[vid];
    float pad = 1.0 / u.scale;          // room for the antialiased edge
    float2 local = c * (t.side + 2 * pad) - pad;
    float2 p = t.origin + local;
    GridVOut o;
    o.position = float4(p.x / u.viewSize.x * 2 - 1, 1 - p.y / u.viewSize.y * 2, 0, 1);
    o.local = local;
    o.side = t.side;
    o.alpha = t.alpha;
    o.flags = t.flags;
    o.count = t.count;
    o.radii = t.radii;
    o.placeholder = t.placeholder;
    return o;
}

static float gridRoundedRectSDF(float2 p, float side, float4 r) {
    float2 h = float2(side * 0.5);
    float2 q = p - h;
    float rad = q.x < 0 ? (q.y < 0 ? r.x : r.w) : (q.y < 0 ? r.y : r.z);
    float2 d = abs(q) - h + rad;
    return min(max(d.x, d.y), 0.0) + length(max(d, 0.0)) - rad;
}

static float segmentDistance(float2 p, float2 a, float2 b) {
    float2 pa = p - a, ba = b - a;
    float h = clamp(dot(pa, ba) / dot(ba, ba), 0.0, 1.0);
    return length(pa - ba * h);
}

static float cross2(float2 a, float2 b) { return a.x * b.y - a.y * b.x; }

/// Signed distance (negative inside) to a triangle, by its three edges.
static float triangleSDF(float2 q, float2 a, float2 b, float2 c) {
    float2 v[3] = { a, b, c };
    float o = sign(cross2(b - a, c - a));
    float m = -1e9;
    for (int i = 0; i < 3; i++) {
        float2 e = v[(i + 1) % 3] - v[i];
        m = max(m, -o * cross2(e, q - v[i]) / length(e));
    }
    return m;
}

/// Signed distance (negative inside) to a 5-pointed star centered at the origin, pointing up (+y).
static float star5SDF(float2 p, float r, float rf) {
    const float2 k1 = float2(0.809016994375, -0.587785252292);
    const float2 k2 = float2(-k1.x, k1.y);
    p.x = abs(p.x);
    p -= 2.0 * max(dot(k1, p), 0.0) * k1;
    p -= 2.0 * max(dot(k2, p), 0.0) * k2;
    p.x = abs(p.x);
    p.y -= r;
    float2 ba = rf * float2(-k1.y, k1.x) - float2(0.0, 1.0);
    float h = clamp(dot(p, ba) / dot(ba, ba), 0.0, r);
    return length(p - ba * h) * sign(p.y * ba.x - p.x * ba.y);
}

/// Coverage (0…1) of a shape whose signed distance in points is d.
static float cover(float d, float scale) { return clamp(0.5 - d * scale, 0.0, 1.0); }

fragment float4 gridTileFragment(GridVOut in [[stage_in]],
                                 texture2d<float> picture [[texture(0)]],
                                 texture2d<float> digits [[texture(1)]],
                                 constant GridUniforms &u [[buffer(1)]]) {
    constexpr sampler smp(filter::linear, mip_filter::linear, address::clamp_to_edge);
    float d = gridRoundedRectSDF(in.local, in.side, in.radii);
    float coverage = cover(d, u.scale);
    if (coverage <= 0) discard_fragment();
    float s = in.side;
    float2 p = in.local;
    // selected on the Mac, as in Photos: a frame along the tile's edge (blue; grey while the
    // keyboard is elsewhere), a hair of the background, and the whole picture (badges too) stepped back inside it
    bool framed = (in.flags & 16u) != 0u && s >= 24;
    const float frameW = 3.0, gapW = 1.0;
    float inset = framed ? frameW + gapW : 0.0;
    if (framed) p = (p - inset) * s / (s - 2 * inset);
    float3 rgb = (in.flags & 1u) ? picture.sample(smp, clamp(p / s, 0.0, 1.0)).rgb : in.placeholder.rgb;

    // favorited: a white five-pointed star bottom left, on tiles of 40 pt and up
    bool hasStar = (in.flags & 8u) != 0u && s >= 40;
    if (hasStar) {
        float2 sp = float2(p.x - 12.5, (s - 12.5) - p.y);
        float star = star5SDF(sp, 6.5, 0.46);
        rgb = mix(rgb, float3(0), cover(star - 1.0, u.scale * 0.35) * 0.38);
        rgb = mix(rgb, float3(1), cover(star, u.scale));
    }

    // a video: a small play triangle bottom left (shifted right when favorited), on tiles of 40 pt and up
    if ((in.flags & 2u) && s >= 40) {
        float2 q = p - float2(hasStar ? 22.0 : 6.0, s - 18);    // 12×12 box
        float tri = triangleSDF(q, float2(1.5, 0), float2(1.5, 12), float2(12, 6));
        rgb = mix(rgb, float3(0), cover(tri - 1.0, u.scale * 0.35) * 0.35);
        rgb = mix(rgb, float3(1), cover(tri, u.scale));
    }

    // a post of several media: their number bottom right, on tiles of 50 pt and up
    if (in.count > 1 && s >= 50) {
        uint n = in.count;
        uint nd = n < 10 ? 1 : n < 100 ? 2 : n < 1000 ? 3 : 4;
        float dh = 13.0, dw = dh * 0.56;
        float right = (in.flags & 4u) ? 32.0 : 6.0;
        float2 box = float2(p.x - (s - right - dw * float(nd)), p.y - (s - 6 - dh));
        if (box.x >= 0 && box.y >= 0 && box.x < dw * float(nd) && box.y < dh) {
            uint j = uint(box.x / dw);
            uint pw = 1; for (uint k = 0; k + 1 + j < nd; k++) pw *= 10;
            uint digit = (n / pw) % 10;
            float2 g = float2((float(digit) + fract(box.x / dw)) / 10.0, box.y / dh);
            float lod = max(0.0, log2(256.0 / max(dh * u.scale, 1.0)));
            float shadow = digits.sample(smp, g - float2(0.002, -0.03), level(lod)).r;
            float glyph = digits.sample(smp, g, level(lod)).r;
            rgb = mix(rgb, float3(0), shadow * 0.45);
            rgb = mix(rgb, float3(1), glyph);
        }
    }

    // selected: a light veil and a blue check circle bottom right (the number of a post steps aside)
    if (in.flags & 4u) {
        rgb = mix(rgb, float3(1), 0.25);
        float2 cc = float2(s - 16.0);
        float r = length(p - cc);
        rgb = mix(rgb, float3(0), cover(r - 12.5, u.scale * 0.4) * 0.3);
        rgb = mix(rgb, float3(1), cover(r - 11.0, u.scale));
        rgb = mix(rgb, float3(0.0, 0.48, 1.0), cover(r - 9.5, u.scale));
        float tick = min(segmentDistance(p, cc + float2(-4.2, 0.2), cc + float2(-1.2, 3.4)),
                         segmentDistance(p, cc + float2(-1.2, 3.4), cc + float2(4.4, -3.4)));
        rgb = mix(rgb, float3(1), cover(tick - 1.1, u.scale));
    }

    if (framed) {
        // (the inner edge: the tile's outline moved in, its corners rounder by as much less)
        float picture = cover(d + inset, u.scale);
        float frame = coverage * (1.0 - cover(d + frameW, u.scale));
        float3 c = rgb * picture + u.frame.rgb * frame;
        float fa = picture + frame;
        return float4(c * in.alpha, fa * in.alpha);   // premultiplied; the gap stays clear
    }

    float a = coverage * in.alpha;
    return float4(rgb * a, a);   // premultiplied
}

// The top of the page behind a title: the pictures there grow softer and darker towards the edge.

struct VeilUniforms {
    float2 size;        // of the strip, points
    float  radius;      // of the blur at the very top, points
    float  dark;        // how dark it is there
    float2 step;        // one point along or down, as part of the strip
};
struct VeilOut { float4 position [[position]]; float2 uv; };

/// (`cut`: the part of the target's height the strip takes)
vertex VeilOut veilVertex(uint vid [[vertex_id]], constant float &cut [[buffer(0)]]) {
    float2 c = float2(vid & 1, vid >> 1);
    VeilOut o;
    o.position = float4(c.x * 2 - 1, 1 - c.y * 2 * cut, 0, 1);
    o.uv = c;
    return o;
}

/// How soft it is at this height: all at the top, not at all at the lower end.
static float veilAt(float y) { return 1.0 - smoothstep(0.2, 1.0, y); }
/// How dark: a little longer, for the small line under the title.
static float shadeAt(float y) { return 1.0 - smoothstep(0.42, 1.0, y); }

/// One of two passes (across, then down) of a blur whose radius shrinks downwards.
fragment float4 veilBlur(VeilOut in [[stage_in]], texture2d<float> strip [[texture(0)]], constant VeilUniforms &u [[buffer(0)]]) {
    constexpr sampler smp(filter::linear, address::clamp_to_edge);
    float r = u.radius * veilAt(in.uv.y);
    float4 sum = 0; float all = 0;
    for (int i = -12; i <= 12; i++) {
        float x = float(i) / 12.0, w = exp(-4.5 * x * x);
        sum += strip.sample(smp, in.uv + u.step * r * x) * w;
        all += w;
    }
    return sum / all;
}

fragment float4 veilFragment(VeilOut in [[stage_in]], texture2d<float> strip [[texture(0)]], constant VeilUniforms &u [[buffer(0)]]) {
    constexpr sampler smp(filter::linear, address::clamp_to_edge);
    float k = veilAt(in.uv.y);
    // the strip has fewer dots than the page: where it is hardly soft the page itself shows
    float a = smoothstep(0.0, 0.08, k);
    float shade = 1.0 - u.dark * shadeAt(in.uv.y);
    float3 rgb = strip.sample(smp, in.uv).rgb;
    // (over the page: a of the soft picture, and the page itself darkened by the same)
    return float4(rgb * a * shade, 1.0 - (1.0 - a) * shade);
}

// Filmstrips (FilmstripRenderer.swift): the frame round the media of a post, and the tab with their number.

// Must match `StripShape` in FilmstripRenderer.swift (stride 48).
struct StripShape {
    float4 rect;        // x, y, width, height (points)
    float4 color;       // premultiplied
    float  radius;
    float  line;        // of a frame, points
    uint   kind;        // 0 the page's colour under a layout, 1 frame, 2 tab
    uint   info;        // frame: bit0 open on the left, bit1 on the right; tab: the number
};
struct StripUniforms { float2 viewSize; float scale; float alpha; };
struct StripOut {
    float4 position [[position]];
    float2 local;
    float2 size [[flat]];
    float4 color [[flat]];
    float  radius [[flat]];
    float  line [[flat]];
    uint   kind [[flat]];
    uint   info [[flat]];
};

vertex StripOut stripVertex(uint vid [[vertex_id]], uint iid [[instance_id]],
                            const device StripShape *shapes [[buffer(0)]], constant StripUniforms &u [[buffer(1)]]) {
    StripShape s = shapes[iid];
    float pad = 1.0 / u.scale;
    StripOut o;
    o.local = float2(vid & 1, vid >> 1) * (s.rect.zw + 2 * pad) - pad;
    float2 p = (s.rect.xy + o.local) / u.viewSize;
    o.position = float4(p.x * 2 - 1, 1 - p.y * 2, 0, 1);
    o.size = s.rect.zw;
    o.color = s.color;
    o.radius = s.radius;
    o.line = s.line;
    o.kind = s.kind;
    o.info = s.info;
    return o;
}

static float roundedBox(float2 p, float2 a, float2 b, float r) {
    float2 h = (b - a) * 0.5, d = abs(p - (a + b) * 0.5) - h + r;
    return min(max(d.x, d.y), 0.0) + length(max(d, 0.0)) - r;
}

fragment float4 stripFragment(StripOut in [[stage_in]], texture2d<float> digits [[texture(0)]], constant StripUniforms &u [[buffer(1)]]) {
    constexpr sampler smp(filter::linear, mip_filter::linear, address::clamp_to_edge);
    float2 p = in.local, size = in.size;
    // where a post goes on in another row, the two lines run straight to the end
    float sides = cover(-p.x, u.scale) * cover(p.x - size.x, u.scale);
    if (in.kind == 0) return in.color * sides;
    if (in.kind == 1) {
        float2 a = float2((in.info & 1u) ? -4 * in.radius : 0.0, 0), b = float2(size.x + ((in.info & 2u) ? 4 * in.radius : 0.0), size.y);
        float d = roundedBox(p, a, b, min(in.radius, size.y * 0.5));
        return in.color * (cover(d, u.scale) * (1.0 - cover(d + in.line, u.scale)) * sides);
    }
    // a tab: round on the left, a point on the right
    float H = size.y, point = 0.42 * H;
    float d = roundedBox(p, float2(0), float2(size.x + 2 * in.radius, H), in.radius);
    d = max(d, dot(float2(p.x - size.x, abs(p.y - H * 0.5)), normalize(float2(H * 0.5, point))));
    float a = cover(d, u.scale);
    if (a <= 0) discard_fragment();
    uint n = in.info, nd = 1;
    for (uint k = n; k >= 10; k /= 10) nd++;
    float dh = 0.78 * H, dw = 0.5 * H;
    float2 box = float2(p.x - 0.36 * H, p.y - (H - dh) * 0.5);
    float3 rgb = in.color.rgb;
    if (box.x >= 0 && box.x < dw * float(nd) && box.y >= 0 && box.y < dh) {
        uint j = uint(box.x / dw), pw = 1;
        for (uint k = 0; k + 1 + j < nd; k++) pw *= 10;
        // (the atlas has its digits in cells of 9 to 16)
        float across = (fract(box.x / dw) - 0.5) * dw / (dh * 0.5625) + 0.5;
        if (across > 0 && across < 1) {
            float2 g = float2((float((n / pw) % 10) + across) / 10.0, box.y / dh);
            float lod = max(0.0, log2(256.0 / max(dh * u.scale, 1.0)));
            rgb = mix(rgb, float3(in.color.a), digits.sample(smp, g, level(lod)).r);
        }
    }
    return float4(rgb, in.color.a) * a;
}

/// A whole layout, drawn before, with its alpha.
fragment float4 stripSheet(VeilOut in [[stage_in]], texture2d<float> page [[texture(0)]], constant float &alpha [[buffer(0)]]) {
    constexpr sampler smp(filter::linear, address::clamp_to_edge);
    return page.sample(smp, in.uv) * alpha;
}
